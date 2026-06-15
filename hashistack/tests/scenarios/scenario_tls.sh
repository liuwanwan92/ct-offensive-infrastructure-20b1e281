#!/usr/bin/env bash
# =============================================================================
# scenarios/scenario_tls.sh - deploy the TLS Consul stack, then validate.
#
# Thin orchestration wrapper (runs on a docker host): brings up the
# consul_setup_tls server via its run.sh and the client via docker-compose,
# then runs validate_consul.sh in --mode tls. The TLS validator additionally
# proves TLS is genuinely enforced: it runs the false-positive guard (a plain
# HTTP probe to the HTTPS port must NOT look healthy) and asserts mutual TLS.
#
# Flags:
#   --validate-only   skip the deploy; just run the TLS validator
#   -h | --help       this help
# Honours config.env (PART1_* and PART1_TLS_CERT_DIR).
# =============================================================================
set -euo pipefail

SCEN_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TESTS_DIR="$(cd "${SCEN_DIR}/.." && pwd)"
STACK_DIR="$(cd "${TESTS_DIR}/.." && pwd)"   # hashistack/

# shellcheck source=../lib/common.sh
. "${TESTS_DIR}/lib/common.sh"
# shellcheck source=/dev/null
[ -f "${TESTS_DIR}/config.env" ] && . "${TESTS_DIR}/config.env"

VALIDATE_ONLY=0
case "${1:-}" in
    --validate-only) VALIDATE_ONLY=1 ;;
    -h|--help) sed -n '2,18p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
    "") ;;
    *) die "$EXIT_FAIL" "unknown argument: ${1} (see --help)" ;;
esac

TLS_DIR="${STACK_DIR}/part_1_consul/consul_setup_tls"
SERVER_DIR="${TLS_DIR}/consul_server"
CLIENT_DIR="${TLS_DIR}/consul_client"
CERT_DIR="${PART1_TLS_CERT_DIR:-${CLIENT_DIR}/config/ssl}"

compose() {
    if have_cmd docker-compose; then docker-compose "$@";
    elif docker compose version >/dev/null 2>&1; then docker compose "$@";
    else die "$EXIT_FAIL" "neither 'docker-compose' nor 'docker compose' is available"; fi
}

deploy() {
    require_cmd docker
    [ -f "${SERVER_DIR}/run.sh" ] || die "$EXIT_FAIL" "missing ${SERVER_DIR}/run.sh"
    log_step "TLS: bringing up Consul server via run.sh (${SERVER_DIR})"
    ( cd "$SERVER_DIR" && bash run.sh )
    if [ -f "${CLIENT_DIR}/docker-compose.yml" ]; then
        log_step "TLS: bringing up Consul client (${CLIENT_DIR})"
        ( cd "$CLIENT_DIR" && compose up -d )
    else
        log_warn "no client docker-compose.yml; deploying server only"
    fi
}

[ "$VALIDATE_ONLY" -eq 1 ] || deploy

log_step "TLS: validating with validate_consul.sh --mode tls (cert-dir=${CERT_DIR})"
rc=0
"${TESTS_DIR}/validate_consul.sh" --mode tls \
    --host "${PART1_SERVER_HOST:-10.10.100.11}" \
    --client-host "${PART1_CLIENT_HOST:-10.10.100.12}" \
    --expect-nodes "${PART1_EXPECT_NODES:-2}" \
    --cert-dir "$CERT_DIR" || rc=$?
exit "$rc"
