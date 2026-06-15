#!/usr/bin/env bash
# =============================================================================
# validate_consul.sh - black-box, read-only Consul readiness validator.
#
# Mode-aware: the plain and TLS deployments expose Consul on different ports
# (plain: HTTP 8500; tls: HTTP 8501, HTTPS 8500 with verify_incoming=true), so a
# naive "is :8500 open?" check false-positives against the TLS stack. Every
# assertion here works at the application layer (leader elected, members alive,
# ACL usable) and, in TLS mode, additionally proves TLS is genuinely enforced.
#
# Runs from anywhere (CI-friendly): it only needs network reach to the host and,
# for TLS, the client certificate material. Ports / verify_incoming / cert paths
# are AUTO-DERIVED from the stack's own config/local.json unless overridden.
#
# Usage:
#   validate_consul.sh --mode plain|tls --host <ip> [options]
#
# Options:
#   --mode plain|tls        (required) which deployment to validate
#   --host <ip>             Consul server host (default: PART1_SERVER_HOST)
#   --expect-nodes <n>      expected alive members (default: PART1_EXPECT_NODES or 2)
#   --client-host <ip>      client/agent host, for diagnostics only
#   --cert-dir <dir>        TLS client material (consul-ca.pem/client.pem/client-key.pem);
#                           default derives from the repo's consul_setup_tls tree
#   --config-json <file>    server local.json to derive ports/verify_incoming from
#   --strict                treat WARN results as a non-zero verdict
#   -h | --help             this help
#
# Exit code is the classified taxonomy from lib/common.sh (OK=0, PARTIAL_JOIN=10,
# STILL_STARTING=11, TLS_MISCONFIG=13, UNREACHABLE=14, ACL=15, generic FAIL=1).
# Depends on: lib/common.sh, lib/consul.sh, lib/ssh.sh.
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
STACK_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"   # hashistack/

# shellcheck source=lib/common.sh
. "${SCRIPT_DIR}/lib/common.sh"
# shellcheck source=lib/consul.sh
. "${SCRIPT_DIR}/lib/consul.sh"
# shellcheck source=lib/ssh.sh
. "${SCRIPT_DIR}/lib/ssh.sh"

# Optional central config (gitignored): tokens / port overrides / ssh / timeouts.
# shellcheck source=/dev/null
[ -f "${SCRIPT_DIR}/config.env" ] && . "${SCRIPT_DIR}/config.env"

usage() { sed -n '2,40p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; }

MODE=""; HOST=""; EXPECT=""; CERT_DIR=""; CLIENT_HOST=""; CONFIG_JSON=""; STRICT=0
while [ "$#" -gt 0 ]; do
    case "$1" in
        --mode)         MODE="${2:-}"; shift 2 ;;
        --host)         HOST="${2:-}"; shift 2 ;;
        --expect-nodes) EXPECT="${2:-}"; shift 2 ;;
        --client-host)  CLIENT_HOST="${2:-}"; shift 2 ;;
        --cert-dir)     CERT_DIR="${2:-}"; shift 2 ;;
        --config-json)  CONFIG_JSON="${2:-}"; shift 2 ;;
        --strict)       STRICT=1; shift ;;
        -h|--help)      usage; exit 0 ;;
        *) die "$EXIT_FAIL" "unknown argument: $1 (see --help)" ;;
    esac
done

[ -n "$MODE" ] || die "$EXIT_FAIL" "--mode plain|tls is required (see --help)"
case "$MODE" in plain|tls) ;; *) die "$EXIT_FAIL" "--mode must be 'plain' or 'tls', got '${MODE}'" ;; esac

# Fall back to config.env-provided defaults where the flag was omitted.
[ -z "$HOST" ]        && HOST="${PART1_SERVER_HOST:-}"
[ -n "$HOST" ]        || die "$EXIT_FAIL" "no host given (--host or PART1_SERVER_HOST in config.env)"
[ -z "$EXPECT" ]      && EXPECT="${PART1_EXPECT_NODES:-2}"
[ -z "$CLIENT_HOST" ] && CLIENT_HOST="${PART1_CLIENT_HOST:-}"

# Derive the server config.json (for port / verify_incoming detection) from the
# repo when not supplied, so the suite tracks the real deployment.
if [ -z "$CONFIG_JSON" ]; then
    case "$MODE" in
        plain) CONFIG_JSON="${STACK_DIR}/part_1_consul/consul_setup/consul_server/config/local.json" ;;
        tls)   CONFIG_JSON="${STACK_DIR}/part_1_consul/consul_setup_tls/consul_server/config/local.json" ;;
    esac
fi
# Derive the client TLS material directory for mutual-TLS probes (TLS mode only).
if [ "$MODE" = "tls" ] && [ -z "$CERT_DIR" ]; then
    CERT_DIR="${PART1_TLS_CERT_DIR:-${STACK_DIR}/part_1_consul/consul_setup_tls/consul_client/config/ssl}"
fi

# Static, read-only lint of the TLS *client* config. The shipped deploy has the
# client local.json missing the ca_file/cert_file/key_file/verify_* block that
# the server requires, so the agent cannot speak mutual TLS and never joins.
# We only FLAG this (never edit the deploy); the runtime symptom is PARTIAL_JOIN.
_lint_client_tls_config() {
    local cj="${STACK_DIR}/part_1_consul/consul_setup_tls/consul_client/config/local.json"
    local name="client-tls-config"
    [ -f "$cj" ] || return 0   # no local checkout to inspect; skip silently
    if grep -q '"cert_file"' "$cj" && grep -q '"verify_incoming"' "$cj"; then
        record_result "$name" PASS "client local.json carries the TLS block (cert_file/verify_incoming)"
        return 0
    fi
    record_result "$name" WARN \
        "client local.json is missing the TLS block (cert_file/key_file/verify_*) the server requires -- the agent cannot complete mutual TLS and will not join; expect PARTIAL_JOIN. (config bug; not auto-fixed)"
    return 0
}

log_step "validate_consul: mode=${MODE} host=${HOST} expect-nodes=${EXPECT}"
consul_resolve_mode "$MODE" "$CONFIG_JSON" "$CERT_DIR"
consul_describe_endpoint

# Core application-layer readiness (run all; never abort early so diagnostics see
# the full picture). record_result inside each updates the classified verdict.
consul_check_leader  "$HOST"          || true
consul_check_members "$HOST" "$EXPECT" || true
consul_check_acl     "$HOST"          || true

# TLS-only assertions: prove TLS is real, mutual TLS enforced, no false positive.
if [ "$MODE" = "tls" ]; then
    _lint_client_tls_config
    consul_false_positive_guard "$HOST" || true
    consul_assert_mutual_tls    "$HOST" || true
    consul_tls_handshake_verify "$HOST" || true
fi

# --strict: a clean run with warnings should still report non-zero.
if [ "$STRICT" -eq 1 ] && [ "$WARN_COUNT" -gt 0 ] && [ "$FINAL_CODE" -eq "$EXIT_OK" ]; then
    log_warn "--strict: ${WARN_COUNT} warning(s) present -> reporting non-zero verdict"
    set_final_code "$EXIT_FAIL"
fi

# Diagnose only on failure: prints endpoint, raw leader, member table, and (when
# SSH_USER is set) remote docker / data-dir / raft state for the host(s).
if [ "$FINAL_CODE" -ne "$EXIT_OK" ]; then
    consul_dump_diagnostics "$HOST" "$CLIENT_HOST"
fi

finish
