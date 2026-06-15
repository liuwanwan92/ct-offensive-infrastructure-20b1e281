#!/usr/bin/env bash
# =============================================================================
# scenarios/scenario_retry.sh - inject a controlled break, re-deploy, assess.
#
# Simulates the "deploy half-failed, operator re-runs run.sh" path. It deploys
# cleanly, injects a controlled fault, then re-deploys via the sibling scenario
# and asserts EITHER full recovery OR a precise, classified diagnosis (never a
# bare exit 1).
#
# Fault modes (--break, or BREAK_MODE env):
#   stop-client    stop the consul_client container (a half-joined cluster)   [default]
#   remove-server  docker rm -f the consul_server container (crash + residue)
#   none           no fault; behaves like a plain re-run
#
# Usage: scenario_retry.sh [--mode plain|tls] [--break stop-client|remove-server|none]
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
BREAK_MODE="${BREAK_MODE:-stop-client}"
while [ "$#" -gt 0 ]; do
    case "$1" in
        --mode)  MODE="${2:-plain}"; shift 2 ;;
        --break) BREAK_MODE="${2:-stop-client}"; shift 2 ;;
        -h|--help) sed -n '2,20p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) die "$EXIT_FAIL" "unknown argument: $1 (see --help)" ;;
    esac
done
case "$MODE" in plain|tls) ;; *) die "$EXIT_FAIL" "--mode must be plain|tls" ;; esac
case "$BREAK_MODE" in stop-client|remove-server|none) ;; *) die "$EXIT_FAIL" "--break must be stop-client|remove-server|none" ;; esac

SIBLING="${SCEN_DIR}/scenario_${MODE}.sh"
[ -f "$SIBLING" ] || die "$EXIT_FAIL" "missing sibling scenario: ${SIBLING}"
HOST="${PART1_SERVER_HOST:-10.10.100.11}"

case "$MODE" in
    plain) CFG="${STACK_DIR}/part_1_consul/consul_setup/consul_server/config/local.json"; CDIR="" ;;
    tls)   CFG="${STACK_DIR}/part_1_consul/consul_setup_tls/consul_server/config/local.json"
           CDIR="${PART1_TLS_CERT_DIR:-${STACK_DIR}/part_1_consul/consul_setup_tls/consul_client/config/ssl}" ;;
esac
consul_resolve_mode "$MODE" "$CFG" "$CDIR"

inject_break() {
    case "$BREAK_MODE" in
        none) log_info "no fault injected (--break none)"; return 0 ;;
    esac
    if ! have_cmd docker; then
        record_result "inject-break" WARN "docker not available; cannot inject '${BREAK_MODE}' fault"
        return 0
    fi
    case "$BREAK_MODE" in
        stop-client)
            log_step "INJECT: stopping consul_client container"
            if docker stop consul_client >/dev/null 2>&1; then
                record_result "inject-break" PASS "stopped consul_client (half-joined cluster)"
            else
                record_result "inject-break" WARN "consul_client container not found to stop"
            fi
            ;;
        remove-server)
            log_step "INJECT: removing consul_server container (crash + residue)"
            if docker rm -f consul_server >/dev/null 2>&1; then
                record_result "inject-break" PASS "removed consul_server (leftover data-dir remains)"
            else
                record_result "inject-break" WARN "consul_server container not found to remove"
            fi
            ;;
    esac
}

run_deploy() { local rc=0; "$SIBLING" || rc=$?; return "$rc"; }

log_step "RETRY (${MODE}): initial clean deploy"
rc_initial=0; run_deploy || rc_initial=$?
log_info "initial deploy classified exit=${rc_initial}"

inject_break

log_step "RETRY (${MODE}): re-deploy to attempt recovery"
rc_heal=0; run_deploy || rc_heal=$?

if [ "$rc_heal" -eq 0 ]; then
    record_result "retry-recovery" PASS "cluster recovered after '${BREAK_MODE}' fault and re-deploy"
else
    record_result "retry-recovery" FAIL \
        "did NOT auto-heal after '${BREAK_MODE}' (classified exit ${rc_heal}: $(classify_name "$rc_heal")) -- see diagnosis above" \
        "$rc_heal"
fi

[ "$FINAL_CODE" -ne "$EXIT_OK" ] && consul_dump_diagnostics "$HOST" "${PART1_CLIENT_HOST:-}"
finish
