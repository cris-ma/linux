#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0
#
# Functional smoke/regression test suite for the SCMI Telemetry ioctl ABI.
# This intentionally drives the ABI only through the stlm helper so it can be
# copied to a target together with stlm and run against a real SCMI server.

set -u

SELF_DIR=${BASH_SOURCE[0]%/*}
[[ $SELF_DIR == "${BASH_SOURCE[0]}" ]] && SELF_DIR=.
STLM=${STLM:-"$SELF_DIR/stlm"}
DEV=${DEV:-/dev/scmi/tlm_0}
STRICT_DATA=0
DO_RESET=0
VERBOSE=0

ABI_FEAT_RESET=$((1 << 0))
ABI_FEAT_EVENT=$((1 << 1))
ABI_FEAT_UUID_LIST=$((1 << 2))
ABI_FEAT_BATCH_STATE=$((1 << 3))
ABI_FEAT_BATCHED_CFG=$((1 << 4))
ABI_FEAT_DE_TRACKING=$((1 << 5))
ABI_FEAT_GROUPS=$((1 << 6))
ABI_FEAT_SINGLE_SAMPLE=$((1 << 7))

SCMI_FEAT_RESET=$((1 << 0))
SCMI_FEAT_SINGLE_SAMPLE=$((1 << 1))
SCMI_FEAT_GROUP_CONFIG=$((1 << 2))
SCMI_FEAT_UPDATE_NOTIFICATION=$((1 << 3))

tests_run=0
tests_pass=0
tests_fail=0
tests_skip=0
tests_warn=0
current_test=
restore_needed=0
restoring=0

abi_features=0
scmi_features=0
num_des=0
num_groups=0
num_intervals=0
num_shmtis=0
orig_tlm_enable=
orig_interval_secs=
orig_interval_exp=
orig_all_des_enable=
orig_all_des_t_enable=
uuid_count=0

declare -a de_ids=()
declare -A de_enable=()
declare -A de_t_enable=()
declare -A de_sid=()
declare -A de_offs=()
declare -A de_uuid=()
declare -a group_ids=()
declare -A group_enable=()
declare -A group_t_enable=()
declare -A group_secs=()
declare -A group_exp=()
declare -a group_query_ids=()
declare -A group_des_count=()
declare -A group_intrv_count=()
declare -A shmti_val=()
declare -A shmti_ts=()
declare -A read_val=()
declare -A read_ts=()
declare -a read_ids=()

usage()
{
	cat <<EOF
Usage: $0 [OPTIONS]

Run SCMI Telemetry ioctl functional tests through the stlm helper.

Options:
  -i, --instance <path>  SCMI telemetry chardev. Default: $DEV
  -s, --stlm <path>      stlm helper path. Default: $STLM
      --strict-data      Kept for compatibility; data mismatches always fail
                         when ioctl and SHMTI timestamps match.
      --reset            Exercise reset if advertised by ABI/SCMI features.
  -v, --verbose          Print stlm command output.
  -h, --help             Show this help.

The test changes telemetry, DE and group configuration while running and
restores the original state before exit.
EOF
}

log()
{
	printf '%s\n' "$*"
}

verbose()
{
	if ((VERBOSE)); then
		printf '%s\n' "$*"
	fi
}

pass()
{
	tests_pass=$((tests_pass + 1))
	log "ok $tests_run - $current_test"
}

fail()
{
	tests_fail=$((tests_fail + 1))
	log "not ok $tests_run - $current_test: $*"
}

skip()
{
	tests_skip=$((tests_skip + 1))
	log "ok $tests_run - $current_test # SKIP $*"
}

warn()
{
	tests_warn=$((tests_warn + 1))
	log "# WARN: $*"
}

begin_test()
{
	current_test=$1
	tests_run=$((tests_run + 1))
	log "# $current_test"
}

run_stlm()
{
	local out rc

	out=$("$STLM" -i "$DEV" "$@" 2>&1)
	rc=$?
	verbose "$ $STLM -i $DEV $*"
	verbose "$out"
	STLM_OUT=$out
	return "$rc"
}

run_stlm_allow_h()
{
	local out rc

	out=$("$STLM" "$@" 2>&1)
	rc=$?
	verbose "$ $STLM $*"
	verbose "$out"
	STLM_OUT=$out
	return "$rc"
}

has_abi_feature()
{
	local bit=$1

	((abi_features & bit))
}

has_scmi_feature()
{
	local bit=$1

	((scmi_features & bit))
}

norm_hex()
{
	local val=${1#0x}

	val=${val#0X}
	printf '%016X' "$((16#$val))"
}

norm_id()
{
	local val=${1#0x}

	val=${val#0X}
	printf '0x%08x' "$((16#$val))"
}

dec_to_hex()
{
	local val=$1

	while [[ $val == 0* && ${#val} -gt 1 ]]; do
		val=${val#0}
	done

	printf '%016X' "$((10#$val))"
}

is_eopnotsupp()
{
	[[ $1 == *"Operation not supported"* ||
	   $1 == *"EOPNOTSUPP"* ||
	   $1 == *"not supported"* ]]
}

expect_eopnotsupp()
{
	if run_stlm "$@"; then
		fail "'stlm $*' unexpectedly succeeded"
		return 1
	fi

	if is_eopnotsupp "$STLM_OUT"; then
		pass
		return 0
	fi

	fail "'stlm $*' failed, but not with EOPNOTSUPP"
	return 1
}

expect_monitor_eopnotsupp()
{
	local tmp pid waited=0 done=0 line out=

	tmp="${TMPDIR:-/tmp}/stlm-monitor-neg.$$"
	: > "$tmp"
	"$STLM" -i "$DEV" monitor >"$tmp" 2>&1 &
	pid=$!

	while ((waited < 50)); do
		if ! kill -0 "$pid" 2>/dev/null; then
			done=1
			break
		fi
		sleep 0.1
		waited=$((waited + 1))
	done

	if ((done == 0)); then
		kill -INT "$pid" 2>/dev/null
	fi
	wait "$pid" 2>/dev/null

	while IFS= read -r line; do
		out+="$line"$'\n'
	done < "$tmp"
	rm -f "$tmp"

	verbose "$out"
	if ((done == 0)); then
		fail "'stlm monitor' unexpectedly kept running"
	elif is_eopnotsupp "$out"; then
		pass
	else
		fail "'stlm monitor' failed, but not with EOPNOTSUPP"
	fi
}

parse_info()
{
	local line

	abi_features=0
	scmi_features=0
	num_des=0
	num_groups=0
	num_intervals=0
	num_shmtis=0
	orig_tlm_enable=
	orig_interval_secs=
	orig_interval_exp=

	while IFS= read -r line; do
		case "$line" in
		"+ ABI Features:"*)
			[[ $line =~ 0x([0-9A-Fa-f]+) ]] && abi_features=$((16#${BASH_REMATCH[1]}))
			;;
		"+ SCMI Features:"*)
			[[ $line =~ 0x([0-9A-Fa-f]+) ]] && scmi_features=$((16#${BASH_REMATCH[1]}))
			;;
		"+ DEs#:"*)
			[[ $line =~ \+\ DEs#:\ ([0-9]+) ]] && num_des=${BASH_REMATCH[1]}
			;;
		"+ GRPS#:"*)
			[[ $line =~ \+\ GRPS#:\ ([0-9]+) ]] && num_groups=${BASH_REMATCH[1]}
			;;
		"+ INTRV#:"*)
			[[ $line =~ \+\ INTRV#:\ ([0-9]+) ]] && num_intervals=${BASH_REMATCH[1]}
			;;
		"+ SHMTIS#:"*)
			[[ $line =~ \+\ SHMTIS#:\ ([0-9]+) ]] && num_shmtis=${BASH_REMATCH[1]}
			;;
		"+ TLM_ENABLED:"*)
			[[ $line =~ \+\ TLM_ENABLED:\ ([0-9]+) ]] && orig_tlm_enable=${BASH_REMATCH[1]}
			;;
		"+ CURRENT_UPDATE_INTERVAL:"*)
			if [[ $line =~ \+\ CURRENT_UPDATE_INTERVAL:\ ([0-9]+),(-?[0-9]+) ]]; then
				orig_interval_secs=${BASH_REMATCH[1]}
				orig_interval_exp=${BASH_REMATCH[2]}
			fi
			;;
		esac
	done <<< "$1"
}

parse_de_cfg()
{
	local line id

	de_ids=()
	de_enable=()
	de_t_enable=()
	de_sid=()
	de_offs=()
	de_uuid=()

	while IFS= read -r line; do
		if [[ $line =~ DE:(0x[0-9A-Fa-f]+)[[:space:]]+ON:([0-9]+)[[:space:]]+T_ON:([0-9]+)[[:space:]]+SID:([0-9]+)[[:space:]]+OFFS:(0x[0-9A-Fa-f]+) ]]; then
			id=$(norm_id "${BASH_REMATCH[1]}")
			de_ids+=("$id")
			de_enable[$id]=${BASH_REMATCH[2]}
			de_t_enable[$id]=${BASH_REMATCH[3]}
			de_sid[$id]=${BASH_REMATCH[4]}
			de_offs[$id]=${BASH_REMATCH[5]}
			if [[ $line =~ UUID:[[:space:]]*([0-9A-Fa-f-]+) ]]; then
				de_uuid[$id]=${BASH_REMATCH[1]}
			else
				de_uuid[$id]=""
			fi
		fi
	done <<< "$1"
}

parse_de_info_ids()
{
	local line id

	de_ids=()
	while IFS= read -r line; do
		if [[ $line =~ \[(0x[0-9A-Fa-f]+)\]\[ ]]; then
			id=$(norm_id "${BASH_REMATCH[1]}")
			de_ids+=("$id")
		fi
	done <<< "$1"
}

parse_all_des_cfg()
{
	local line=$1

	orig_all_des_enable=
	orig_all_des_t_enable=
	if [[ $line =~ ALL\ DEs\ ON:([0-9]+)[[:space:]]+T_ON:([0-9]+) ]]; then
		orig_all_des_enable=${BASH_REMATCH[1]}
		orig_all_des_t_enable=${BASH_REMATCH[2]}
		return 0
	fi

	return 1
}

parse_group_cfg()
{
	local line id

	group_ids=()
	group_enable=()
	group_t_enable=()
	group_secs=()
	group_exp=()

	while IFS= read -r line; do
		if [[ $line =~ GROUP:(0x[0-9A-Fa-f]+)[[:space:]]+ON:([0-9]+)[[:space:]]+T_ON:([0-9]+)[[:space:]]+INTRV:([0-9]+),(-?[0-9]+) ]]; then
			id=${BASH_REMATCH[1]}
			group_ids+=("$id")
			group_enable[$id]=${BASH_REMATCH[2]}
			group_t_enable[$id]=${BASH_REMATCH[3]}
			group_secs[$id]=${BASH_REMATCH[4]}
			group_exp[$id]=${BASH_REMATCH[5]}
		fi
	done <<< "$1"
}

parse_group_query_ids()
{
	local line id

	group_query_ids=()
	group_des_count=()
	group_intrv_count=()
	while IFS= read -r line; do
		if [[ $line =~ GRP_ID:([0-9]+)[[:space:]]+DES#:([0-9]+)[[:space:]]+INTRVS#:([0-9]+) ]]; then
			id=${BASH_REMATCH[1]}
			group_query_ids+=("$id")
			group_des_count[$id]=${BASH_REMATCH[2]}
			group_intrv_count[$id]=${BASH_REMATCH[3]}
		fi
	done <<< "$1"
}

parse_uuid_count()
{
	local line

	uuid_count=0
	while IFS= read -r line; do
		if [[ $line =~ NUM_UUIDS:[[:space:]]*([0-9]+) ]]; then
			uuid_count=${BASH_REMATCH[1]}
			return 0
		fi
	done <<< "$1"

	return 1
}

enabled_de_count()
{
	local id count=0 known=0

	for id in "${de_ids[@]}"; do
		if [[ ${de_enable[$id]+set} ]]; then
			known=1
		fi
		if [[ ${de_enable[$id]:-0} == 1 ]]; then
			count=$((count + 1))
		fi
	done

	if ((known == 0)); then
		printf 'unknown'
		return 0
	fi

	printf '%u' "$count"
}

log_boot_config()
{
	local id count

	count=$(enabled_de_count)
	log "# BOOT-ON telemetry: enabled=${orig_tlm_enable:-unknown} update=${orig_interval_secs:-?},${orig_interval_exp:-?}"
	log "# BOOT-ON DE config: enabled=$count/${#de_ids[@]}"

	if ((VERBOSE)); then
		for id in "${de_ids[@]}"; do
			log "#   $id on=${de_enable[$id]:-?} ts=${de_t_enable[$id]:-?} sid=${de_sid[$id]:-?} offs=${de_offs[$id]:-?} uuid=${de_uuid[$id]:-}"
		done
	fi
}

cfg_word()
{
	if (($1)); then
		printf 'on'
	else
		printf 'off'
	fi
}

restore_state()
{
	local id cfg

	((restore_needed)) || return 0
	restoring=1

	for id in "${de_ids[@]}"; do
		[[ -n ${de_enable[$id]+set} ]] || continue
		cfg="$(cfg_word "${de_enable[$id]}"):$(cfg_word "${de_t_enable[$id]}")"
		run_stlm cfg de "$id" "$cfg" >/dev/null || warn "failed to restore DE $id"
	done

	if [[ -n ${orig_all_des_enable:-} && -n ${orig_all_des_t_enable:-} ]]; then
		cfg="$(cfg_word "$orig_all_des_enable"):$(cfg_word "$orig_all_des_t_enable")"
		run_stlm cfg all_des "$cfg" >/dev/null || warn "failed to restore aggregate DE config"
	fi

	for id in "${group_ids[@]}"; do
		cfg="$(cfg_word "${group_enable[$id]}"):$(cfg_word "${group_t_enable[$id]}"):${group_secs[$id]}"
		if [[ ${group_exp[$id]} == "-3" ]]; then
			run_stlm cfg group "$id" "$cfg" >/dev/null || warn "failed to restore group $id"
		fi
	done

	if [[ ${orig_interval_exp:-} == "-3" && -n ${orig_interval_secs:-} ]]; then
		run_stlm cfg update "$orig_interval_secs" >/dev/null || warn "failed to restore update interval"
	fi

	if [[ -n ${orig_tlm_enable:-} ]]; then
		run_stlm cfg tlm "$(cfg_word "$orig_tlm_enable")" >/dev/null || warn "failed to restore telemetry enable"
	fi

	restoring=0
}

die()
{
	log "Bail out! $*"
	exit 1
}

print_resource_summary()
{
	local id enabled_count

	enabled_count=$(enabled_de_count)
	log "# resource summary:"
	log "#   UUIDs: $uuid_count"
	log "#   SHMTIs: $num_shmtis"
	log "#   DEs: ${#de_ids[@]}/$num_des enumerated, boot-on enabled=$enabled_count"
	log "#   GROUPs: ${#group_query_ids[@]}/$num_groups enumerated"
	log "#   Global update intervals: $num_intervals"

	if ((${#group_query_ids[@]})); then
		log "#   Group update intervals:"
		for id in "${group_query_ids[@]}"; do
			log "#     group=$id DEs=${group_des_count[$id]:-?} intervals=${group_intrv_count[$id]:-?}"
		done
	fi

	if ((VERBOSE)); then
		log "# verbose DE summary:"
		for id in "${de_ids[@]}"; do
			log "#   $id enabled=${de_enable[$id]:-?} ts=${de_t_enable[$id]:-?} sid=${de_sid[$id]:-?} offset=${de_offs[$id]:-?} uuid=${de_uuid[$id]:-}"
		done
	fi
}

finish()
{
	local rc=0

	restore_state
	print_resource_summary
	log "1..$tests_run"
	log "# pass $tests_pass"
	log "# skip $tests_skip"
	log "# warn $tests_warn"
	log "# fail $tests_fail"

	if ((tests_fail)); then
		rc=1
	fi

	exit "$rc"
}

trap finish EXIT

parse_args()
{
	while (($#)); do
		case "$1" in
		-i|--instance)
			shift || die "missing instance path"
			DEV=$1
			;;
		-s|--stlm)
			shift || die "missing stlm path"
			STLM=$1
			;;
		--strict-data)
			STRICT_DATA=1
			;;
		--reset)
			DO_RESET=1
			;;
		-v|--verbose)
			VERBOSE=1
			;;
		-h|--help)
			trap - EXIT
			usage
			exit 0
			;;
		*)
			die "unknown option: $1"
			;;
		esac
		shift
	done
}

collect_initial_state()
{
	begin_test "discover ABI and initial configuration"
	if ! run_stlm info; then
		fail "stlm info failed"
		return
	fi

	parse_info "$STLM_OUT"
	if ((num_des == 0)); then
		fail "no Data Events reported"
		return
	fi
	if [[ -z ${orig_tlm_enable:-} ]]; then
		fail "failed to parse telemetry state"
		return
	fi

	pass

	begin_test "enumerate DE information"
	if ! run_stlm des info; then
		fail "stlm des info failed"
		return
	fi
	parse_de_info_ids "$STLM_OUT"
	if ((${#de_ids[@]} == 0)); then
		fail "no DE info entries parsed"
		return
	fi
	pass

	begin_test "discover DE configuration"
	if ! has_abi_feature "$ABI_FEAT_BATCHED_CFG"; then
		expect_eopnotsupp cfg de

		if run_stlm cfg all_des && parse_all_des_cfg "$STLM_OUT"; then
			:
		fi
		restore_needed=1
		log_boot_config
		return
	fi

	if ! run_stlm cfg de; then
		fail "stlm cfg de failed"
		return
	fi
	parse_de_cfg "$STLM_OUT"
	if ((${#de_ids[@]} == 0)); then
		fail "no DE configuration entries parsed"
		return
	fi

	if run_stlm cfg all_des && parse_all_des_cfg "$STLM_OUT"; then
		:
	fi

	if has_abi_feature "$ABI_FEAT_GROUPS" && ((num_groups > 0)); then
		if run_stlm cfg group; then
			parse_group_cfg "$STLM_OUT"
		else
			warn "failed to capture group configuration for restore"
		fi
		if run_stlm groups; then
			parse_group_query_ids "$STLM_OUT"
		fi
	fi

	restore_needed=1
	log_boot_config
	pass
}

test_help()
{
	begin_test "stlm help documents expected commands"
	run_stlm_allow_h -h
	if [[ $STLM_OUT == *"info"* && $STLM_OUT == *"cfg"* &&
	      $STLM_OUT == *"single"* && $STLM_OUT == *"bulk"* &&
	      $STLM_OUT == *"batch"* && $STLM_OUT == *"reset"* ]]; then
		pass
	else
		fail "help output is missing expected commands"
	fi
}

test_query_and_enumeration()
{
	begin_test "query ioctl resource bounds"
	if run_stlm query; then
		pass
	elif is_eopnotsupp "$STLM_OUT"; then
		pass
	else
		fail "stlm query failed"
	fi

	begin_test "enumerate SHMTI mappings"
	if ((num_shmtis == 0)); then
		skip "no SHMTI advertised"
	elif run_stlm shmti check; then
		pass
	else
		fail "SHMTI mmap sanity check failed"
	fi

	begin_test "enumerate UUIDs when supported"
	if ! has_abi_feature "$ABI_FEAT_UUID_LIST"; then
		expect_eopnotsupp uuids
	elif run_stlm uuids; then
		parse_uuid_count "$STLM_OUT"
		pass
	else
		fail "UUID list failed"
	fi

	begin_test "enumerate groups when supported"
	if ! has_abi_feature "$ABI_FEAT_GROUPS"; then
		expect_eopnotsupp cfg group 0
	elif ((num_groups == 0)); then
		skip "no groups advertised"
	elif run_stlm groups; then
		parse_group_query_ids "$STLM_OUT"
		pass
	else
		fail "groups command failed"
	fi
}

verify_tlm_enable()
{
	local want=$1 got=

	if ! run_stlm info; then
		return 1
	fi
	while IFS= read -r line; do
		if [[ $line =~ \+\ TLM_ENABLED:\ ([0-9]+) ]]; then
			got=${BASH_REMATCH[1]}
			break
		fi
	done <<< "$STLM_OUT"

	[[ $got == "$want" ]]
}

verify_all_des()
{
	local want_e=$1 want_t=$2 got_e= got_t=

	if ! run_stlm cfg all_des; then
		return 1
	fi
	if [[ $STLM_OUT =~ ALL\ DEs\ ON:([0-9]+)[[:space:]]+T_ON:([0-9]+) ]]; then
		got_e=${BASH_REMATCH[1]}
		got_t=${BASH_REMATCH[2]}
	fi

	[[ $got_e == "$want_e" && $got_t == "$want_t" ]]
}

verify_de_cfg()
{
	local id=$1 want_e=$2 want_t=$3 got_e= got_t=

	if ! run_stlm cfg de "$id"; then
		return 1
	fi
	if [[ $STLM_OUT =~ ON:([0-9]+)[[:space:]]+T_ON:([0-9]+) ]]; then
		got_e=${BASH_REMATCH[1]}
		got_t=${BASH_REMATCH[2]}
	fi

	[[ $got_e == "$want_e" && $got_t == "$want_t" ]]
}

verify_group_cfg()
{
	local id=$1 want_e=$2 want_t=$3 want_secs=$4 got_e= got_t= got_secs=

	if ! run_stlm cfg group "$id"; then
		return 1
	fi
	if [[ $STLM_OUT =~ ON:([0-9]+)[[:space:]]+T_ON:([0-9]+)[[:space:]]+INTRV:([0-9]+),-3 ]]; then
		got_e=${BASH_REMATCH[1]}
		got_t=${BASH_REMATCH[2]}
		got_secs=${BASH_REMATCH[3]}
	fi

	[[ $got_e == "$want_e" && $got_t == "$want_t" && $got_secs == "$want_secs" ]]
}

test_configuration_changes()
{
	local id cfg new_e new_t grp new_secs

	begin_test "set and verify telemetry enable"
	if ! run_stlm cfg tlm off || ! verify_tlm_enable 0; then
		fail "failed to disable telemetry"
		return
	fi
	if ! run_stlm cfg tlm on || ! verify_tlm_enable 1; then
		fail "failed to enable telemetry"
		return
	fi
	pass

	begin_test "set and verify aggregate DE configuration"
	if ! run_stlm cfg all_des off:off || ! verify_all_des 0 0; then
		fail "failed to apply all_des off:off"
		return
	fi
	if ! run_stlm cfg all_des on:on || ! verify_all_des 1 1; then
		fail "failed to apply all_des on:on"
		return
	fi
	pass

	begin_test "set and verify single DE configuration"
	id=${de_ids[0]}
	if ! has_abi_feature "$ABI_FEAT_BATCHED_CFG"; then
		expect_eopnotsupp cfg de "$id" on:on
	else
		if ! run_stlm cfg de "$id" off:off || ! verify_de_cfg "$id" 0 0; then
			fail "failed to apply cfg de $id off:off"
			return
		fi
		if ! run_stlm cfg de "$id" on:on || ! verify_de_cfg "$id" 1 1; then
			fail "failed to apply cfg de $id on:on"
			return
		fi
		cfg="$(cfg_word "${de_enable[$id]}"):$(cfg_word "${de_t_enable[$id]}")"
		run_stlm cfg de "$id" "$cfg" >/dev/null
		pass
	fi

	begin_test "set and verify group configuration"
	if ! has_abi_feature "$ABI_FEAT_GROUPS"; then
		expect_eopnotsupp cfg group 0
	elif ! has_scmi_feature "$SCMI_FEAT_GROUP_CONFIG"; then
		if ((${#group_query_ids[@]} == 0)); then
			skip "no group id available for unsupported group config check"
		else
			expect_eopnotsupp cfg group "${group_query_ids[0]}"
		fi
	elif ((${#group_ids[@]} == 0)); then
		skip "no group configuration captured"
	else
		grp=${group_ids[0]}
		if [[ ${group_exp[$grp]} != "-3" ]]; then
			skip "stlm group update setter can only restore millisecond intervals"
		else
			new_e=$((1 - ${group_enable[$grp]}))
			new_t=$((1 - ${group_t_enable[$grp]}))
			new_secs=${group_secs[$grp]}
			cfg="$(cfg_word "$new_e"):$(cfg_word "$new_t"):$new_secs"
			if run_stlm cfg group "$grp" "$cfg" &&
			   verify_group_cfg "$grp" "$new_e" "$new_t" "$new_secs"; then
				pass
			else
				fail "failed to apply cfg group $grp $cfg"
			fi
		fi
	fi
}

parse_shmti_decode()
{
	local line id val ts

	shmti_val=()
	shmti_ts=()
	while IFS= read -r line; do
		[[ $line == *" DATA "* ]] || continue
		[[ $line == *"<invalid/unused>"* ]] && continue
		if [[ $line =~ id=(0x[0-9A-Fa-f]+)[[:space:]]+val=0x([0-9A-Fa-f]+).*ts=([0-9]+)[[:space:]]+\(0x([0-9A-Fa-f]+) ]]; then
			id=$(norm_id "${BASH_REMATCH[1]}")
			val=$(norm_hex "${BASH_REMATCH[2]}")
			ts=$(norm_hex "${BASH_REMATCH[4]}")
			shmti_val[$id]=$val
			shmti_ts[$id]=$ts
		elif [[ $line =~ id=(0x[0-9A-Fa-f]+)[[:space:]]+val=0x([0-9A-Fa-f]+).*ts=0x([0-9A-Fa-f]+) ]]; then
			id=$(norm_id "${BASH_REMATCH[1]}")
			val=$(norm_hex "${BASH_REMATCH[2]}")
			ts=$(norm_hex "${BASH_REMATCH[3]}")
			shmti_val[$id]=$val
			shmti_ts[$id]=$ts
		elif [[ $line =~ id=(0x[0-9A-Fa-f]+)[[:space:]]+val=0x([0-9A-Fa-f]+).*ts=none ]]; then
			id=$(norm_id "${BASH_REMATCH[1]}")
			val=$(norm_hex "${BASH_REMATCH[2]}")
			shmti_val[$id]=$val
			shmti_ts[$id]=0000000000000000
		fi
	done <<< "$1"
}

parse_read_output()
{
	local line id ts_dec val ts_hex status

	read_val=()
	read_ts=()
	while IFS= read -r line; do
		if [[ $line =~ ^(0x[0-9A-Fa-f]+)[[:space:]]+([0-9]+)[[:space:]]+([0-9A-Fa-f]+)$ ]]; then
			id=$(norm_id "${BASH_REMATCH[1]}")
			ts_dec=${BASH_REMATCH[2]}
			val=$(norm_hex "${BASH_REMATCH[3]}")
		elif [[ $line =~ STATUS\[(-?[0-9]+)\][[:space:]]+=\>[[:space:]]+(0x[0-9A-Fa-f]+)[[:space:]]+([0-9]+)[[:space:]]+([0-9A-Fa-f]+) ]]; then
			status=${BASH_REMATCH[1]}
			((status == 0)) || continue
			id=$(norm_id "${BASH_REMATCH[2]}")
			ts_dec=${BASH_REMATCH[3]}
			val=$(norm_hex "${BASH_REMATCH[4]}")
		else
			continue
		fi

		ts_hex=$(dec_to_hex "$ts_dec")
		read_val[$id]=$val
		read_ts[$id]=$ts_hex
	done <<< "$1"
}

parse_single_de_read()
{
	local line id ts_dec val tail

	id=$(norm_id "$1")
	read_val=()
	read_ts=()
	while IFS= read -r line; do
		[[ $line == *"-->>"* && $line == *"TS:"* ]] || continue

		tail=${line#*TS:}
		if [[ $tail =~ [^0-9]*([0-9]+)[^0-9A-Fa-f]+([0-9A-Fa-f]+) ]]; then
			ts_dec=${BASH_REMATCH[1]}
			val=$(norm_hex "${BASH_REMATCH[2]}")
			read_ts[$id]=$(dec_to_hex "$ts_dec")
			read_val[$id]=$val
			return 0
		fi
	done <<< "$STLM_OUT"

	return 1
}

dump_effective_data()
{
	local id

	((VERBOSE)) || return 0

	verbose "# effective ioctl reads:"
	for id in "${!read_val[@]}"; do
		verbose "#   $id val=0x${read_val[$id]} ts=0x${read_ts[$id]}"
	done

	verbose "# effective SHMTI decoded DATA:"
	for id in "${!shmti_val[@]}"; do
		verbose "#   $id val=0x${shmti_val[$id]} ts=0x${shmti_ts[$id]}"
	done
}

compare_reads_to_shmti()
{
	local id stale=0 checked=0 missing=0 val_mismatch=0

	dump_effective_data

	for id in "${!read_val[@]}"; do
		checked=$((checked + 1))
		if [[ -z ${shmti_val[$id]+set} ]]; then
			missing=$((missing + 1))
			log "# INFO: read DE $id is not present as valid SHMTI DATA"
			continue
		fi
		if [[ ${read_ts[$id]} != "${shmti_ts[$id]}" ]]; then
			stale=$((stale + 1))
			log "# INFO: DE $id skipped value check due to timestamp mismatch ioctl=${read_ts[$id]} SHMTI=${shmti_ts[$id]}"
			continue
		fi
		if [[ ${read_val[$id]} != "${shmti_val[$id]}" ]]; then
			val_mismatch=$((val_mismatch + 1))
			fail "DE $id DATA mismatch at TS=${read_ts[$id]} ioctl=${read_val[$id]} SHMTI=${shmti_val[$id]}"
		fi
	done

	if ((checked == 0)); then
		fail "no read samples parsed"
		return 1
	fi

	if ((missing)); then
		log "# INFO: $missing read samples had no decoded SHMTI DATA entry"
	fi

	if ((stale)); then
		log "# INFO: $stale read samples skipped because timestamps differed"
	fi

	if ((val_mismatch)); then
		return 1
	fi

	return 0
}

refresh_shmti_snapshot()
{
	if ((num_shmtis == 0)); then
		return 1
	fi
	if ! run_stlm shmti decode; then
		return 1
	fi
	parse_shmti_decode "$STLM_OUT"
	((${#shmti_val[@]} > 0))
}

enable_reads()
{
	run_stlm cfg tlm on >/dev/null || return 1
	run_stlm cfg all_des on:on >/dev/null || return 1
	return 0
}

select_read_ids()
{
	local mode=$1 id

	read_ids=()
	case "$mode" in
	boot-on)
		for id in "${de_ids[@]}"; do
			if [[ ${de_enable[$id]+set} && ${de_enable[$id]} == 1 ]]; then
				read_ids+=("$id")
			fi
		done

		if ((${#read_ids[@]} == 0)); then
			for id in "${!shmti_val[@]}"; do
				read_ids+=("$id")
			done
			if ((${#read_ids[@]})); then
				log "# INFO: boot-on enabled DEs inferred from SHMTI DATA"
			fi
		fi
		;;
	all-enabled)
		for id in "${de_ids[@]}"; do
			read_ids+=("$id")
		done
		;;
	esac
}

test_reads()
{
	local mode=$1 enable_all=${2:-0}
	local id batch_args=() max_batch=8 i phase_ready=0

	begin_test "$mode: decode SHMTI DATA lines"
	if ((num_shmtis == 0)); then
		skip "no SHMTI advertised"
	elif ((enable_all)) && ! enable_reads; then
		fail "failed to enable telemetry and all DEs"
	elif refresh_shmti_snapshot; then
		phase_ready=1
		pass
	else
		fail "failed to decode valid SHMTI DATA"
	fi

	if ((phase_ready)); then
		select_read_ids "$mode"
	else
		read_ids=()
	fi

	begin_test "$mode: DE_READ matches SHMTI coverage"
	if ((num_shmtis == 0)); then
		skip "no SHMTI advertised"
	elif ((${#read_ids[@]} == 0)); then
		skip "no enabled/readable DEs"
	else
		id=${read_ids[0]}
		if run_stlm des data "$id" &&
		   parse_single_de_read "$id" &&
		   refresh_shmti_snapshot &&
		   compare_reads_to_shmti; then
			pass
		else
			fail "DE_READ path failed"
		fi
	fi

	begin_test "$mode: BULK_READ matches SHMTI coverage"
	if ((num_shmtis == 0)); then
		skip "no SHMTI advertised"
	elif ((${#read_ids[@]} == 0)); then
		skip "no enabled/readable DEs"
	elif run_stlm bulk &&
	     parse_read_output "$STLM_OUT" &&
	     refresh_shmti_snapshot &&
	     compare_reads_to_shmti; then
		pass
	else
		fail "BULK_READ path failed"
	fi

	begin_test "$mode: SINGLE_READ matches SHMTI coverage when supported"
	if ! has_abi_feature "$ABI_FEAT_SINGLE_SAMPLE"; then
		expect_eopnotsupp single
	elif ! has_scmi_feature "$SCMI_FEAT_SINGLE_SAMPLE"; then
		expect_eopnotsupp single
	elif ((num_shmtis == 0)); then
		skip "no SHMTI advertised"
	elif ((${#read_ids[@]} == 0)); then
		skip "no enabled/readable DEs"
	elif run_stlm single &&
	     parse_read_output "$STLM_OUT" &&
	     refresh_shmti_snapshot &&
	     compare_reads_to_shmti; then
		pass
	else
		fail "SINGLE_READ path failed"
	fi

	begin_test "$mode: BATCH_READ matches SHMTI coverage"
	if ((num_shmtis == 0)); then
		skip "no SHMTI advertised"
	elif ((${#read_ids[@]} == 0)); then
		skip "no enabled/readable DEs"
	else
		for ((i = 0; i < ${#read_ids[@]} && i < max_batch; i++)); do
			batch_args+=("${read_ids[$i]}")
		done
		if run_stlm batch "${batch_args[@]}" &&
		   parse_read_output "$STLM_OUT" &&
		   refresh_shmti_snapshot &&
		   compare_reads_to_shmti; then
			pass
		else
			fail "BATCH_READ path failed"
		fi
	fi
}

test_event_subscription()
{
	local tmp pid waited=0 ok=0 line

	begin_test "event subscription command when supported"
	if ! has_abi_feature "$ABI_FEAT_EVENT"; then
		expect_monitor_eopnotsupp
	elif ! has_scmi_feature "$SCMI_FEAT_UPDATE_NOTIFICATION"; then
		expect_monitor_eopnotsupp
	else
		tmp="${TMPDIR:-/tmp}/stlm-monitor.$$"
		: > "$tmp"
		"$STLM" -i "$DEV" monitor >"$tmp" 2>&1 &
		pid=$!

		while ((waited < 50)); do
			while IFS= read -r line; do
				if [[ $line == *"Waiting for events"* ]]; then
					ok=1
					break
				fi
			done < "$tmp"
			((ok)) && break
			if ! kill -0 "$pid" 2>/dev/null; then
				break
			fi
			sleep 0.1
			waited=$((waited + 1))
		done

		kill -INT "$pid" 2>/dev/null
		wait "$pid" 2>/dev/null
		if ((VERBOSE)); then
			while IFS= read -r line; do
				verbose "$line"
			done < "$tmp"
		fi
		rm -f "$tmp"

		if ((ok)); then
			pass
		else
			fail "monitor did not complete event subscription"
		fi
	fi
}

test_reset()
{
	begin_test "reset command when requested and supported"
	if ! has_abi_feature "$ABI_FEAT_RESET"; then
		expect_eopnotsupp reset
	elif ! has_scmi_feature "$SCMI_FEAT_RESET"; then
		expect_eopnotsupp reset
	elif ((DO_RESET == 0)); then
		skip "reset not requested"
	elif run_stlm reset; then
		pass
	else
		fail "reset command failed"
	fi
}

main()
{
	parse_args "$@"

	[[ -x $STLM ]] || die "stlm helper is not executable: $STLM"

	test_help
	collect_initial_state
	test_query_and_enumeration
	test_reads boot-on 0
	test_reads all-enabled 1
	test_configuration_changes
	test_event_subscription
	test_reset
}

main "$@"
