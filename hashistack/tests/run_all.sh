#!/usr/bin/env bash
# =============================================================================
# run_all.sh - top-level orchestrator for the HashiStack regression suite.
#
# Runs the in-scope stages and aggregates one classified verdict. Each stage is
# a self-contained script that already emits its own classified exit code; this
# wrapper records a per-stage line and rolls the codes up (most-specific wins),
# reusing the summary/verdict machinery in lib/common.sh.
#
# Stages (in order):
#   1. selftest                 pure-logic lib tests (no infra)        [always; gate]
#   2. part_1 plain             scenario_plain.sh                      [unless --no-part1]
#   3. part_1 tls               scenario_tls.sh                        [unless --no-part1]
#   4. part_1 idempotency       scenario_idempotency.sh (plain)        [only with --full]
#   5. part_1 retry             scenario_retry.sh (plain)              [only with --full]
#   6. part_2 hashistack        validate_hashistack.sh                 [unless --no-part2]
#
# Flags:
#   --validate-only   do not deploy; run part_1 validators against a live stack
#                     and skip the deploy-driving idempotency/retry stages
#   --full            also run the heavy multi-deploy idempotency + retry stages
#   --no-part1        skip the part_1 Consul stages
#   --no-part2        skip the part_2 HashiStack validation
#   --selftest-only   run only the pure-logic selftest (CI-friendly)
#   --strict          pass --strict through to part_2 (sealed Vault => fail)
#   -h | --help       this help
# =============================================================================
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
. "${SCRIPT_DIR}/lib/common.sh"
# shellcheck source=/dev/null
[ -f "${SCRIPT_DIR}/config.env" ] && . "${SCRIPT_DIR}/config.env"

VALIDATE_ONLY=0 FULL=0 DO_PART1=1 DO_PART2=1 SELFTEST_ONLY=0 STRICT=0
while [ "$#" -gt 0 ]; do
    case "$1" in
        --validate-only) VALIDATE_ONLY=1 ;;
        --full)          FULL=1 ;;
        --no-part1)      DO_PART1=0 ;;
        --no-part2)      DO_PART2=0 ;;
        --selftest-only) SELFTEST_ONLY=1 ;;
        --strict)        STRICT=1 ;;
        -h|--help)       sed -n '2,33p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) die "$EXIT_FAIL" "unknown argument: $1 (see --help)" ;;
    esac
    shift
done

# Run a stage script; record a PASS/FAIL line carrying its classified exit code.
run_stage() {
    local label="$1" script="$2"; shift 2
    if [ ! -x "$script" ] && [ ! -f "$script" ]; then
        record_result "$label" FAIL "stage script missing: ${script}" "$EXIT_FAIL"
        return 1
    fi
    log_step "STAGE: ${label}"
    local rc=0
    bash "$script" "$@" || rc=$?
    if [ "$rc" -eq 0 ]; then
        record_result "$label" PASS "exit 0 (OK)"
    else
        record_result "$label" FAIL "exit ${rc} ($(classify_name "$rc"))" "$rc"
    fi
    return "$rc"
}

# 1. Selftest is the gate: if the lib logic is broken, stop here.
log_step "===== regression suite: starting ====="
st_rc=0
bash "${SCRIPT_DIR}/selftest.sh" || st_rc=$?
if [ "$st_rc" -ne 0 ]; then
    record_result "selftest" FAIL "pure-logic selftest failed (exit ${st_rc}); aborting" "$EXIT_FAIL"
    finish
fi
record_result "selftest" PASS "pure-logic lib tests passed"

if [ "$SELFTEST_ONLY" -eq 1 ]; then
    finish
fi

# scenario flag passthrough
SCEN_ARGS=()
[ "$VALIDATE_ONLY" -eq 1 ] && SCEN_ARGS+=( --validate-only )

# 2-3. part_1 Consul (plain + TLS).
if [ "$DO_PART1" -eq 1 ]; then
    run_stage "part1-plain" "${SCRIPT_DIR}/scenarios/scenario_plain.sh" "${SCEN_ARGS[@]+"${SCEN_ARGS[@]}"}" || true
    run_stage "part1-tls"   "${SCRIPT_DIR}/scenarios/scenario_tls.sh"   "${SCEN_ARGS[@]+"${SCEN_ARGS[@]}"}" || true
    # 4-5. Heavy multi-deploy stages only on --full (and only when actually deploying).
    if [ "$FULL" -eq 1 ] && [ "$VALIDATE_ONLY" -eq 0 ]; then
        run_stage "part1-idempotency" "${SCRIPT_DIR}/scenarios/scenario_idempotency.sh" --mode plain || true
        run_stage "part1-retry"       "${SCRIPT_DIR}/scenarios/scenario_retry.sh"       --mode plain || true
    elif [ "$FULL" -eq 1 ]; then
        log_info "(skipping idempotency/retry: they drive deploys and --validate-only was set)"
    fi
else
    log_info "(skipping part_1: --no-part1)"
fi

# 6. part_2 HashiStack validation (read-only).
if [ "$DO_PART2" -eq 1 ]; then
    P2_ARGS=()
    [ "$STRICT" -eq 1 ] && P2_ARGS+=( --strict )
    run_stage "part2-hashistack" "${SCRIPT_DIR}/validate_hashistack.sh" "${P2_ARGS[@]+"${P2_ARGS[@]}"}" || true
else
    log_info "(skipping part_2: --no-part2)"
fi

finish
