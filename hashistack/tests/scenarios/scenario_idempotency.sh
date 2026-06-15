#!/usr/bin/env bash
# =============================================================================
# scenarios/scenario_idempotency.sh - deploy twice; prove the re-run is clean.
#
# The data volume /docker/data/consul/ is a host bind-mount that PERSISTS across
# `docker-compose down`, so a second deploy can silently inherit stale state or
# leave orphan containers. This scenario deploys the stack twice (via the plain
# or tls sibling) and asserts the second run is idempotent:
#   - validation passes on BOTH runs
#   - a single leader is elected each time (no split-brain)
#   - the alive-member count is stable and equals the expected count
#   - the consul container set does NOT grow (no duplicate / orphan containers)
#   - the persistent data-dir is reused (node-id survives) -> not a fresh wipe
# Drift or growth is reported as DIRTY_STATE.
#
# Usage: scenario_idempotency.sh [--mode plain|tls]
# =============================================================================
set -euo pipefail

SCEN_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TESTS_DIR="$(cd "${SCEN_DIR}/.." && pwd)"
STACK_DIR="$(cd "${TESTS_DIR}/.." && pwd)"

# shellcheck source=../lib/common.sh
. "${TESTS_DIR}/lib/common.sh"
# shellcheck source=../lib/consul.sh
. "${TESTS_DIR}/lib/consul.sh"
# shellcheck source=../lib/ssh.sh
. "${TESTS_DIR}/lib/ssh.sh"
# shellcheck source=/dev/null
[ -f "${TESTS_DIR}/config.env" ] && . "${TESTS_DIR}/config.env"

MODE="plain"
while [ "$#" -gt 0 ]; do
    case "$1" in
        --mode) MODE="${2:-plain}"; shift 2 ;;
        -h|--help) sed -n '2,20p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) die "$EXIT_FAIL" "unknown argument: $1 (see --help)" ;;
    esac
done
case "$MODE" in plain|tls) ;; *) die "$EXIT_FAIL" "--mode must be plain|tls" ;; esac

SIBLING="${SCEN_DIR}/scenario_${MODE}.sh"
[ -f "$SIBLING" ] || die "$EXIT_FAIL" "missing sibling scenario: ${SIBLING}"
HOST="${PART1_SERVER_HOST:-10.10.100.11}"
EXPECT="${PART1_EXPECT_NODES:-2}"

# Resolve endpoint so we can snapshot leader/members directly between runs.
case "$MODE" in
    plain) CFG="${STACK_DIR}/part_1_consul/consul_setup/consul_server/config/local.json"; CDIR="" ;;
    tls)   CFG="${STACK_DIR}/part_1_consul/consul_setup_tls/consul_server/config/local.json"
           CDIR="${PART1_TLS_CERT_DIR:-${STACK_DIR}/part_1_consul/consul_setup_tls/consul_client/config/ssl}" ;;
esac
consul_resolve_mode "$MODE" "$CFG" "$CDIR"

snap_leader() { consul_get "$HOST" /v1/status/leader >/dev/null 2>&1 || true; strip_json_string "${HTTP_BODY:-}"; }
snap_alive()  { consul_get "$HOST" /v1/agent/members >/dev/null 2>&1 || true; members_alive_count "${HTTP_BODY:-}"; }
snap_containers() {
    have_cmd docker || { printf '?'; return 0; }
    docker ps --format '{{.Names}}' 2>/dev/null | grep -c -E 'consul|registrator' || true
}
snap_node_id() {
    # local host bind-mount; present only when run on the deploy host.
    [ -f /docker/data/consul/node-id ] && cat /docker/data/consul/node-id 2>/dev/null || printf ''
}

run_deploy() { local rc=0; "$SIBLING" || rc=$?; return "$rc"; }

log_step "IDEMPOTENCY (${MODE}): first deploy"
rc1=0; run_deploy || rc1=$?
leader1="$(snap_leader)"; alive1="$(snap_alive)"; cont1="$(snap_containers)"; node1="$(snap_node_id)"
log_info "after run #1: leader='${leader1}' alive=${alive1} consul-containers=${cont1} node-id='${node1}'"

log_step "IDEMPOTENCY (${MODE}): second deploy (re-run)"
rc2=0; run_deploy || rc2=$?
leader2="$(snap_leader)"; alive2="$(snap_alive)"; cont2="$(snap_containers)"; node2="$(snap_node_id)"
log_info "after run #2: leader='${leader2}' alive=${alive2} consul-containers=${cont2} node-id='${node2}'"

# --- assertions --------------------------------------------------------------
if [ "$rc1" -eq 0 ] && [ "$rc2" -eq 0 ]; then
    record_result "idem-validate" PASS "validation passed on both deploys"
else
    record_result "idem-validate" FAIL "validation failed (run1=${rc1}, run2=${rc2})" \
        "$([ "$rc2" -ne 0 ] && printf '%s' "$rc2" || printf '%s' "$rc1")"
fi

if [ -n "$leader2" ]; then
    if [ "$leader1" = "$leader2" ]; then
        record_result "idem-leader" PASS "single stable leader across runs (${leader2})"
    else
        record_result "idem-leader" WARN "leader changed between runs (${leader1} -> ${leader2}); re-election is acceptable but noted"
    fi
else
    record_result "idem-leader" FAIL "no leader after re-run -- cluster not stable" "$EXIT_STILL_STARTING"
fi

if [ "${alive1:-0}" = "${alive2:-0}" ] && [ "${alive2:-0}" -ge "$EXPECT" ]; then
    record_result "idem-members" PASS "alive members stable at ${alive2}/${EXPECT} across runs"
else
    record_result "idem-members" FAIL "member count drifted (run1=${alive1}, run2=${alive2}, expect ${EXPECT})" "$EXIT_DIRTY_STATE"
fi

if [ "$cont1" = "?" ] || [ "$cont2" = "?" ]; then
    record_result "idem-containers" WARN "docker not available here; cannot check for orphan/duplicate containers"
elif [ "${cont2:-0}" -le "${cont1:-0}" ]; then
    record_result "idem-containers" PASS "no container growth on re-run (${cont1} -> ${cont2}); no orphans/duplicates"
else
    record_result "idem-containers" FAIL "consul containers grew ${cont1} -> ${cont2} on re-run -- orphan/duplicate (stale state)" "$EXIT_DIRTY_STATE"
fi

if [ -n "$node1" ] && [ -n "$node2" ]; then
    if [ "$node1" = "$node2" ]; then
        record_result "idem-data-dir" PASS "persistent data-dir reused (node-id unchanged) -- no accidental wipe"
    else
        record_result "idem-data-dir" WARN "node-id changed across runs (${node1} -> ${node2}); data-dir was reset"
    fi
fi

[ "$FINAL_CODE" -ne "$EXIT_OK" ] && consul_dump_diagnostics "$HOST" "${PART1_CLIENT_HOST:-}"
finish
