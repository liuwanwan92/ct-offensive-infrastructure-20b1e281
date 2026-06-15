#!/usr/bin/env bash
# =============================================================================
# scenarios/scenario_plain.sh - deploy the PLAIN Consul stack, then validate.
#
# Thin orchestration wrapper (runs on a docker host): brings up the plain
# consul_setup server via its own run.sh (which also bootstraps the ACL tokens)
# and the client via docker-compose, then hands off to the black-box
# validate_consul.sh in --mode plain. Exits with the validator's classified
# code so automation can branch on the kind of failure.
#
# Flags:
#   --validate-only   skip the deploy; just run the plain validator
#   -h | --help       this help
# Honours config.env (PART1_SERVER_HOST / PART1_CLIENT_HOST / PART1_EXPECT_NODES).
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

PLAIN_DIR="${STACK_DIR}/part_1_consul/consul_setup"
SERVER_DIR="${PLAIN_DIR}/consul_server"
CLIENT_DIR="${PLAIN_DIR}/consul_client"

# Resolve a working compose invocation (v1 binary or v2 plugin).
compose() {
    if have_cmd docker-compose; then docker-compose "$@";
    elif docker compose version >/dev/null 2>&1; then docker compose "$@";
    else die "$EXIT_FAIL" "neither 'docker-compose' nor 'docker compose' is available"; fi
}

deploy() {
    require_cmd docker
    [ -f "${SERVER_DIR}/run.sh" ] || die "$EXIT_FAIL" "missing ${SERVER_DIR}/run.sh"
    log_step "PLAIN: bringing up Consul server via run.sh (${SERVER_DIR})"
    ( cd "$SERVER_DIR" && bash run.sh )
    if [ -f "${CLIENT_DIR}/docker-compose.yml" ]; then
        log_step "PLAIN: bringing up Consul client (${CLIENT_DIR})"
        ( cd "$CLIENT_DIR" && compose up -d )
    else
        log_warn "no client docker-compose.yml; deploying server only"
    fi
}

[ "$VALIDATE_ONLY" -eq 1 ] || deploy

log_step "PLAIN: validating with validate_consul.sh --mode plain"
rc=0
"${TESTS_DIR}/validate_consul.sh" --mode plain \
    --host "${PART1_SERVER_HOST:-10.10.100.11}" \
    --client-host "${PART1_CLIENT_HOST:-10.10.100.12}" \
    --expect-nodes "${PART1_EXPECT_NODES:-2}" || rc=$?
exit "$rc"
