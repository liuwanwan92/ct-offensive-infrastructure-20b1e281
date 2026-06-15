#!/usr/bin/env bash
# =============================================================================
# validate_hashistack.sh - black-box, read-only validation of the part_2 stack.
#
# Validates an ALREADY-DEPLOYED HashiStack (Consul + Vault + Nomad + Traefik).
# It never drives the deploy and never unseals Vault (that lab step is manual):
# it only probes application-layer health and reports a classified verdict.
#
# Node IPs and expected counts are AUTO-DERIVED from the Ansible inventory
# (playbooks/inventory/hosts) unless overridden in config.env, so the suite
# tracks the real topology instead of hard-coding addresses.
#
# Subsystems & default ports:
#   Consul   :8500  - leader elected + N members alive
#   Vault    :8200  - seal-status (sealed = WARN by default; --strict = FAIL)
#   Nomad    :4646  - leader elected + N nodes ready
#   Traefik  :8081  - /ping returns 200
#
# Usage:
#   validate_hashistack.sh [--inventory <hosts>] [--strict-vault] [--strict]
#                          [--consul-host H] [--vault-host H]
#                          [--nomad-host H] [--traefik-host H]
#
# Exit code uses the classified taxonomy from lib/common.sh.
# Depends on: lib/common.sh, lib/ssh.sh.
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
STACK_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"   # hashistack/

# shellcheck source=lib/common.sh
. "${SCRIPT_DIR}/lib/common.sh"
# shellcheck source=lib/ssh.sh
. "${SCRIPT_DIR}/lib/ssh.sh"
# shellcheck source=/dev/null
[ -f "${SCRIPT_DIR}/config.env" ] && . "${SCRIPT_DIR}/config.env"

usage() { sed -n '2,34p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; }

INVENTORY=""; STRICT_VAULT=0; STRICT=0
CONSUL_HOST=""; VAULT_HOST=""; NOMAD_HOST=""; TRAEFIK_HOST=""
while [ "$#" -gt 0 ]; do
    case "$1" in
        --inventory)    INVENTORY="${2:-}"; shift 2 ;;
        --consul-host)  CONSUL_HOST="${2:-}"; shift 2 ;;
        --vault-host)   VAULT_HOST="${2:-}"; shift 2 ;;
        --nomad-host)   NOMAD_HOST="${2:-}"; shift 2 ;;
        --traefik-host) TRAEFIK_HOST="${2:-}"; shift 2 ;;
        --strict-vault) STRICT_VAULT=1; shift ;;
        --strict)       STRICT=1; STRICT_VAULT=1; shift ;;
        -h|--help)      usage; exit 0 ;;
        *) die "$EXIT_FAIL" "unknown argument: $1 (see --help)" ;;
    esac
done

[ -n "$INVENTORY" ] || INVENTORY="${STACK_DIR}/part_2_hashistack/playbooks/inventory/hosts"

# Ports (standard defaults; overridable via env for non-standard deploys).
CONSUL_PORT="${PART2_CONSUL_PORT:-8500}"
VAULT_PORT="${PART2_VAULT_PORT:-8200}"
NOMAD_PORT="${PART2_NOMAD_PORT:-4646}"
TRAEFIK_PORT="${PART2_TRAEFIK_PORT:-8081}"

[ "${PART2_STRICT_VAULT:-false}" = "true" ] && STRICT_VAULT=1

# ---- inventory parsing ------------------------------------------------------
# Resolve a host NAME to its ansible_host IP (the IP lives on the top-of-file
# declaration lines, not inside the [group] sections).
_inv_ip_for_name() {
    local file="$1" name="$2"
    [ -f "$file" ] || return 0
    awk -v n="$name" '
        $1==n { for (i=1;i<=NF;i++) if ($i ~ /^ansible_host=/) { sub(/^ansible_host=/,"",$i); print $i; exit } }
    ' "$file"
}
# First member host name listed under [group].
_inv_first_in_group() {
    local file="$1" group="$2"
    [ -f "$file" ] || return 0
    awk -v g="[$group]" '
        $0==g { ing=1; next } /^\[/ { ing=0 }
        ing && NF>0 && $1 !~ /^#/ { print $1; exit }
    ' "$file"
}
# Count member hosts under [group].
_inv_count_group() {
    local file="$1" group="$2"
    [ -f "$file" ] || { printf '0'; return 0; }
    awk -v g="[$group]" '
        $0==g { ing=1; next } /^\[/ { ing=0 }
        ing && NF>0 && $1 !~ /^#/ { c++ } END { print c+0 }
    ' "$file"
}
# group -> first host name -> IP, in one step.
_inv_ip_for_group() {
    local file="$1" group="$2" h
    h="$(_inv_first_in_group "$file" "$group")"
    [ -n "$h" ] || return 0
    _inv_ip_for_name "$file" "$h"
}

# Derive any host not explicitly provided / not set in config.env.
[ -z "$CONSUL_HOST" ]  && CONSUL_HOST="${PART2_CONSUL_HOST:-$(_inv_ip_for_group "$INVENTORY" consul_instances)}"
[ -z "$VAULT_HOST" ]   && VAULT_HOST="${PART2_VAULT_HOST:-$(_inv_ip_for_group "$INVENTORY" vault_instances)}"
[ -z "$NOMAD_HOST" ]   && NOMAD_HOST="${PART2_NOMAD_HOST:-$(_inv_ip_for_group "$INVENTORY" nomad_instances)}"
[ -z "$TRAEFIK_HOST" ] && TRAEFIK_HOST="${PART2_TRAEFIK_HOST:-$(_inv_ip_for_group "$INVENTORY" traefik_instances)}"

EXPECT_CONSUL="${PART2_EXPECT_CONSUL_NODES:-}"
[ -z "$EXPECT_CONSUL" ] && EXPECT_CONSUL="$(_inv_count_group "$INVENTORY" consul_instances)"
[ "${EXPECT_CONSUL:-0}" -gt 0 ] 2>/dev/null || EXPECT_CONSUL=2
EXPECT_NOMAD="${PART2_EXPECT_NOMAD_NODES:-}"
[ -z "$EXPECT_NOMAD" ] && EXPECT_NOMAD="$(_inv_count_group "$INVENTORY" docker_instances)"
[ "${EXPECT_NOMAD:-0}" -gt 0 ] 2>/dev/null || EXPECT_NOMAD=2

# ---- subsystem checks (Vault/Nomad JSON parsing lives in lib/common.sh) -----
LAST_CONSUL="" LAST_VAULT="" LAST_NOMAD="" LAST_TRAEFIK=""

_consul_args() {
    # Emit a token header only if a part_2 token is configured.
    [ -n "${PART2_CONSUL_TOKEN:-}" ] && printf '%s\0%s\0' "-H" "X-Consul-Token: ${PART2_CONSUL_TOKEN}"
}

check_consul() {
    local name="consul" base="http://${CONSUL_HOST}:${CONSUL_PORT}"
    [ -n "$CONSUL_HOST" ] || { record_result "$name" FAIL "no Consul host (inventory empty?)" "$EXIT_UNREACHABLE"; return 1; }
    local args=(); local a
    while IFS= read -r -d '' a; do args+=("$a"); done < <(_consul_args)
    # leader (poll: cluster convergence is asynchronous)
    local ok=1 i=1 leader=""
    while [ "$i" -le "${RETRIES:-20}" ]; do
        if http_request "${base}/v1/status/leader" "${args[@]+"${args[@]}"}" && [ "$HTTP_CODE" = "200" ]; then
            leader="$(strip_json_string "$HTTP_BODY")"
            case "$leader" in *:*) break ;; esac
        fi
        LAST_CONSUL="HTTP ${HTTP_CODE} ${HTTP_ERR:-}"
        sleep "${WAIT_SECONDS:-3}"; i=$((i + 1))
    done
    if [ -n "$leader" ]; then
        record_result "consul-leader" PASS "leader=${leader}"
    else
        if [ "$HTTP_CODE" = "000" ] || [ -z "$HTTP_CODE" ]; then
            record_result "consul-leader" FAIL "API unreachable at ${base} (${HTTP_ERR:-transport error})" "$EXIT_UNREACHABLE"
        else
            record_result "consul-leader" FAIL "no leader (HTTP ${HTTP_CODE})" "$EXIT_STILL_STARTING"
        fi
        ok=0
    fi
    # members
    if http_request "${base}/v1/agent/members" "${args[@]+"${args[@]}"}" && [ "$HTTP_CODE" = "200" ]; then
        local alive total
        alive="$(members_alive_count "$HTTP_BODY")"; total="$(members_total_count "$HTTP_BODY")"
        if [ "${alive:-0}" -ge "$EXPECT_CONSUL" ]; then
            record_result "consul-members" PASS "${alive}/${EXPECT_CONSUL} alive (total ${total})"
        else
            record_result "consul-members" FAIL "only ${alive}/${EXPECT_CONSUL} members alive (total ${total})" "$EXIT_PARTIAL_JOIN"
            ok=0
        fi
    else
        record_result "consul-members" FAIL "members API not 200 (HTTP ${HTTP_CODE}; ${HTTP_ERR:-})" "$EXIT_UNREACHABLE"
        ok=0
    fi
    return "$ok"
}

check_vault() {
    local name="vault" base="http://${VAULT_HOST}:${VAULT_PORT}"
    [ -n "$VAULT_HOST" ] || { record_result "$name" FAIL "no Vault host (inventory empty?)" "$EXIT_UNREACHABLE"; return 1; }
    if ! http_request "${base}/v1/sys/seal-status"; then
        LAST_VAULT="${HTTP_ERR:-transport error}"
        record_result "vault-seal" FAIL "seal-status unreachable at ${base} (${HTTP_ERR:-transport error})" "$EXIT_UNREACHABLE"
        return 1
    fi
    LAST_VAULT="HTTP ${HTTP_CODE}"
    local sealed; sealed="$(vault_sealed_state "$HTTP_BODY")"
    case "$sealed" in
        false) record_result "vault-seal" PASS "Vault is unsealed (HTTP ${HTTP_CODE})" ;;
        true)
            if [ "$STRICT_VAULT" -eq 1 ]; then
                record_result "vault-seal" FAIL "Vault is SEALED (strict mode); unseal required" "$EXIT_FAIL"
                return 1
            fi
            record_result "vault-seal" WARN "Vault is SEALED -- manual unseal required in this lab (use --strict-vault to fail)"
            ;;
        *) record_result "vault-seal" WARN "could not determine seal state (HTTP ${HTTP_CODE}, body='${HTTP_BODY}')" ;;
    esac
    # Health is advisory: 200 active, 429 standby, 503 sealed, 501 not-init.
    if http_request "${base}/v1/sys/health"; then
        record_result "vault-health" PASS "sys/health HTTP ${HTTP_CODE} (200=active 429=standby 503=sealed)"
    fi
    return 0
}

check_nomad() {
    local name="nomad" base="http://${NOMAD_HOST}:${NOMAD_PORT}"
    [ -n "$NOMAD_HOST" ] || { record_result "$name" FAIL "no Nomad host (inventory empty?)" "$EXIT_UNREACHABLE"; return 1; }
    local ok=1 leader=""
    if http_request "${base}/v1/status/leader" && [ "$HTTP_CODE" = "200" ]; then
        leader="$(strip_json_string "$HTTP_BODY")"
    fi
    LAST_NOMAD="HTTP ${HTTP_CODE} ${HTTP_ERR:-}"
    if [ -n "$leader" ]; then
        record_result "nomad-leader" PASS "leader=${leader}"
    elif [ "$HTTP_CODE" = "000" ] || [ -z "$HTTP_CODE" ]; then
        record_result "nomad-leader" FAIL "API unreachable at ${base} (${HTTP_ERR:-transport error})" "$EXIT_UNREACHABLE"; ok=0
    else
        record_result "nomad-leader" FAIL "no leader (HTTP ${HTTP_CODE})" "$EXIT_STILL_STARTING"; ok=0
    fi
    if http_request "${base}/v1/nodes" && [ "$HTTP_CODE" = "200" ]; then
        local ready; ready="$(nomad_ready_count "$HTTP_BODY")"
        if [ "${ready:-0}" -ge "$EXPECT_NOMAD" ]; then
            record_result "nomad-nodes" PASS "${ready}/${EXPECT_NOMAD} nodes ready"
        else
            record_result "nomad-nodes" FAIL "only ${ready}/${EXPECT_NOMAD} nodes ready" "$EXIT_PARTIAL_JOIN"; ok=0
        fi
    else
        record_result "nomad-nodes" WARN "nodes API not 200 (HTTP ${HTTP_CODE}); ACL may gate it"
    fi
    return "$ok"
}

check_traefik() {
    local name="traefik" base="http://${TRAEFIK_HOST}:${TRAEFIK_PORT}"
    [ -n "$TRAEFIK_HOST" ] || { record_result "$name" WARN "no Traefik host in inventory; skipping"; return 0; }
    if http_request "${base}/ping" && [ "$HTTP_CODE" = "200" ]; then
        record_result "traefik-ping" PASS "/ping returned 200 on ${base}"
        return 0
    fi
    LAST_TRAEFIK="HTTP ${HTTP_CODE} ${HTTP_ERR:-}"
    if [ "$HTTP_CODE" = "000" ] || [ -z "$HTTP_CODE" ]; then
        record_result "traefik-ping" FAIL "/ping unreachable at ${base} (${HTTP_ERR:-transport error})" "$EXIT_UNREACHABLE"
    else
        record_result "traefik-ping" FAIL "/ping returned HTTP ${HTTP_CODE} (expected 200)" "$EXIT_FAIL"
    fi
    return 1
}

_diag() {
    diag_open "HashiStack part_2"
    diag_kv "consul"  "${CONSUL_HOST}:${CONSUL_PORT} (${LAST_CONSUL:-n/a})"
    diag_kv "vault"   "${VAULT_HOST}:${VAULT_PORT} (${LAST_VAULT:-n/a})"
    diag_kv "nomad"   "${NOMAD_HOST}:${NOMAD_PORT} (${LAST_NOMAD:-n/a})"
    diag_kv "traefik" "${TRAEFIK_HOST}:${TRAEFIK_PORT} (${LAST_TRAEFIK:-n/a})"
    diag_kv "expected" "consul=${EXPECT_CONSUL} nomad=${EXPECT_NOMAD}"
    if ssh_enabled; then
        diag_line "remote state on ${CONSUL_HOST}:"
        diag_remote_state "$CONSUL_HOST" | while IFS= read -r l; do diag_line "  $l"; done
    else
        diag_line "remote diagnostics disabled (set SSH_USER in config.env)"
    fi
    diag_close
}

log_step "validate_hashistack: inventory=${INVENTORY}"
log_info "consul=${CONSUL_HOST}:${CONSUL_PORT} vault=${VAULT_HOST}:${VAULT_PORT} nomad=${NOMAD_HOST}:${NOMAD_PORT} traefik=${TRAEFIK_HOST}:${TRAEFIK_PORT}"
log_info "expected: consul=${EXPECT_CONSUL} nodes, nomad=${EXPECT_NOMAD} nodes; vault strict=${STRICT_VAULT}"

check_consul  || true
check_vault   || true
check_nomad   || true
check_traefik || true

if [ "$STRICT" -eq 1 ] && [ "$WARN_COUNT" -gt 0 ] && [ "$FINAL_CODE" -eq "$EXIT_OK" ]; then
    log_warn "--strict: ${WARN_COUNT} warning(s) present -> reporting non-zero verdict"
    set_final_code "$EXIT_FAIL"
fi

[ "$FINAL_CODE" -ne "$EXIT_OK" ] && _diag

finish
