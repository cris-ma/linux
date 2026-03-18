// SPDX-License-Identifier: GPL-2.0
/*
 * System Control and Management Interface (SCMI) Telemetry Protocol
 *
 * Copyright (C) 2026 ARM Ltd.
 */

#include <linux/bitfield.h>
#include <linux/device.h>
#include <linux/module.h>
#include <linux/slab.h>
#include <linux/uuid.h>

#include "protocols.h"
#include "notify.h"

/* Updated only after ALL the mandatory features for that version are merged */
#define SCMI_PROTOCOL_SUPPORTED_VERSION		0x10000

#define SCMI_TLM_DE_IMPL_NUM_DWORDS	4

/* An enum listing the protocol specific commands definitions */
enum scmi_telemetry_protocol_cmd {
	TELEMETRY_LIST_SHMTI = 0x3,
	TELEMETRY_DE_DESCRIPTION = 0x4,
	TELEMETRY_LIST_UPDATE_INTERVALS = 0x5,
	TELEMETRY_DE_CONFIGURE = 0x6,
	TELEMETRY_DE_ENABLED_LIST = 0x7,
	TELEMETRY_CONFIG_SET = 0x8,
	TELEMETRY_READING_COMPLETE = TELEMETRY_CONFIG_SET,
	TELEMETRY_CONFIG_GET = 0x9,
	TELEMETRY_RESET = 0xA,
};

struct scmi_msg_resp_tlm_prot_attrs {
	__le32 de_num;
	__le32 groups_num;
	__le32 de_implem_rev_dword[SCMI_TLM_DE_IMPL_NUM_DWORDS];
	__le32 attributes_1;
#define SUPPORTS_CONTINUOS_UPDATE(a)	(le32_get_bits((a)->attributes_1, BIT(30)))
#define SUPPORTS_RESET(a)		(le32_get_bits((a)->attributes_1, BIT(17)))
#define SUPPORTS_FC(a)			(le32_get_bits((a)->attributes_1, BIT(16)))
#define GET_ATTRS_NUM_SHMTI(a)		(le32_get_bits((a)->attributes_1, GENMASK(15, 0)))
	__le32 default_blk_ts_rate;
};

struct telemetry_info {
	unsigned int num_shmti;
	unsigned int default_blk_ts_rate;
	const struct scmi_protocol_handle *ph;
	struct scmi_telemetry_info info;
};

static inline void
scmi_telemetry_proto_attr_process(struct telemetry_info *ti,
				  struct scmi_msg_resp_tlm_prot_attrs *resp)
{
	__be32 de_impl_version[SCMI_TLM_DE_IMPL_NUM_DWORDS];

	ti->info.base.num_des = le32_to_cpu(resp->de_num);
	for (int i = 0; i < SCMI_TLM_DE_IMPL_NUM_DWORDS; i++)
		de_impl_version[i] =
			cpu_to_be32(le32_to_cpu(resp->de_implem_rev_dword[i]));
	import_uuid(&ti->info.base.primary_revision, (const __u8 *)&de_impl_version);

	ti->info.continuous_update_support = SUPPORTS_CONTINUOS_UPDATE(resp);
	ti->info.reset_support = SUPPORTS_RESET(resp);
	ti->info.fc_support = SUPPORTS_FC(resp);
	ti->num_shmti = GET_ATTRS_NUM_SHMTI(resp);
	ti->default_blk_ts_rate = le32_to_cpu(resp->default_blk_ts_rate);
}

static int
scmi_telemetry_protocol_attributes_get(struct telemetry_info *ti)
{
	const struct scmi_protocol_handle *ph = ti->ph;
	struct scmi_xfer *t;
	int ret;

	ret = ph->xops->xfer_get_init(ph, PROTOCOL_ATTRIBUTES, 0,
				      sizeof(struct scmi_msg_resp_tlm_prot_attrs), &t);
	if (ret)
		return ret;

	ret = ph->xops->do_xfer(ph, t);
	if (!ret)
		scmi_telemetry_proto_attr_process(ti, t->rx.buf);

	ph->xops->xfer_put(ph, t);

	return ret;
}

static const struct scmi_telemetry_info *
scmi_telemetry_info_get(const struct scmi_protocol_handle *ph)
{
	struct telemetry_info *ti = ph->get_priv(ph);

	return &ti->info;
}

static const struct scmi_telemetry_proto_ops tlm_proto_ops = {
	.info_get = scmi_telemetry_info_get,
};

static int scmi_telemetry_protocol_init(const struct scmi_protocol_handle *ph)
{
	struct device *dev = ph->dev;
	struct telemetry_info *ti;
	int ret;

	dev_dbg(dev, "Telemetry Version %d.%d\n",
		PROTOCOL_REV_MAJOR(ph->version), PROTOCOL_REV_MINOR(ph->version));

	ti = devm_kzalloc(dev, sizeof(*ti), GFP_KERNEL);
	if (!ti)
		return -ENOMEM;

	ti->ph = ph;

	ret = scmi_telemetry_protocol_attributes_get(ti);
	if (ret) {
		dev_err(dev, FW_BUG "Cannot retrieve protocol attributes. Abort.\n");
		return ret;
	}

	ti->info.base.version = ph->version;

	return ph->set_priv(ph, ti);
}

static const struct scmi_protocol scmi_telemetry = {
	.id = SCMI_PROTOCOL_TELEMETRY,
	.owner = THIS_MODULE,
	.instance_init = &scmi_telemetry_protocol_init,
	.ops = &tlm_proto_ops,
	.supported_version = SCMI_PROTOCOL_SUPPORTED_VERSION,
};

DEFINE_SCMI_PROTOCOL_REGISTER_UNREGISTER(telemetry, scmi_telemetry)
