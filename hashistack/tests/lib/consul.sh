# shellcheck shell=bash
# =============================================================================
# lib/consul.sh - mode-aware Consul validation.
#
# The plain and TLS deployments expose Consul DIFFERENTLY:
#   plain : HTTP API on 8500
#   tls   : HTTP API on 8501, HTTPS on 8500 with verify_incoming=true (mTLS)
# A naive `nc 8500` / `curl http://host:8500` therefore "succeeds" against the
# TLS deployment at the TCP level while the real API moved and demands a client
# cert -- a false-positive health check. Every check here is mode-aware and
# operates at the application layer (leader elected, members alive, ACL usable),
# and the TLS path additionally proves that TLS is genuinely enforced.
#
# Depends on lib/common.sh being sourced first.
# =============================================================================

# Resolved endpoint state (populated by consul_resolve_mode).
CONSUL_MODE=""
CONSUL_SCHEME=""
CONSUL_API_PORT=""
CONSUL_HTTP_PORT=""
CONSUL_HTTPS_PORT=""
CONSUL_VERIFY_INCOMING="false"
CONSUL_CERT_DIR=""
CONSUL_LEADER=""
CONSUL_CURL_TLS_ARGS=()

# ---- config-file parsing (jq, else grep) ------------------------------------
_consul_cfg_num() {
    local f="$1" key="$2"
    [ -n "$f" ] && [ -f "$f" ] || return 0
    if have_cmd jq; then
        jq -r --arg k "$key" '(.ports[$k] // empty)' "$f" 2>/dev/null
        return 0
    fi
    grep -o "\"${key}\"[[:space:]]*:[[:space:]]*[0-9]\+" "$f" 2>/dev/null \
        | grep -o '[0-9]\+' | tail -1 || true   # absent value is not an error (survive pipefail+errexit)
}

_consul_cfg_bool() {
    local f="$1" key="$2"
    [ -n "$f" ] && [ -f "$f" ] || return 0
    if have_cmd jq; then
        jq -r --arg k "$key" '(.[$k] // empty)' "$f" 2>/dev/null
        return 0
    fi
    grep -o "\"${key}\"[[:space:]]*:[[:space:]]*\(true\|false\)" "$f" 2>/dev/null \
        | grep -o 'true\|false' | tail -1 || true   # absent value is not an error (survive pipefail+errexit)
}

# ---- endpoint resolution ----------------------------------------------------
consul_resolve_mode() {
    # consul_resolve_mode <plain|tls> [server-local.json] [client-ssl-dir]
    local mode="$1" local_json="${2:-}" cert_dir="${3:-}"
    CONSUL_MODE="$mode"
    CONSUL_CERT_DIR="$cert_dir"
    CONSUL_CURL_TLS_ARGS=()
    case "$mode" in
        plain)
            CONSUL_SCHEME="http"
            CONSUL_HTTP_PORT="${PART1_PLAIN_HTTP_PORT:-}"
            [ -z "$CONSUL_HTTP_PORT" ] && CONSUL_HTTP_PORT="$(_consul_cfg_num "$local_json" http)"
            [ -z "$CONSUL_HTTP_PORT" ] && CONSUL_HTTP_PORT="8500"
            CONSUL_HTTPS_PORT=""
            CONSUL_API_PORT="$CONSUL_HTTP_PORT"
            CONSUL_VERIFY_INCOMING="false"
            ;;
        tls)
            CONSUL_HTTP_PORT="${PART1_TLS_HTTP_PORT:-}"
            [ -z "$CONSUL_HTTP_PORT" ] && CONSUL_HTTP_PORT="$(_consul_cfg_num "$local_json" http)"
            [ -z "$CONSUL_HTTP_PORT" ] && CONSUL_HTTP_PORT="8501"
            CONSUL_HTTPS_PORT="${PART1_TLS_HTTPS_PORT:-}"
            [ -z "$CONSUL_HTTPS_PORT" ] && CONSUL_HTTPS_PORT="$(_consul_cfg_num "$local_json" https)"
            [ -z "$CONSUL_HTTPS_PORT" ] && CONSUL_HTTPS_PORT="8500"
            CONSUL_SCHEME="https"
            CONSUL_API_PORT="$CONSUL_HTTPS_PORT"
            local vi; vi="$(_consul_cfg_bool "$local_json" verify_incoming)"
            CONSUL_VERIFY_INCOMING="${vi:-true}"
            if [ -n "$cert_dir" ]; then
                CONSUL_CURL_TLS_ARGS=( --cacert "${cert_dir}/consul-ca.pem" \
                                       --cert "${cert_dir}/client.pem" \
                                       --key "${cert_dir}/client-key.pem" )
            fi
            ;;
        *) die "$EXIT_FAIL" "unknown consul mode: ${mode} (expected plain|tls)" ;;
    esac
}

consul_describe_endpoint() {
    log_step "Consul endpoint (mode=${CONSUL_MODE}): ${CONSUL_SCHEME}://<host>:${CONSUL_API_PORT}  http=${CONSUL_HTTP_PORT} https=${CONSUL_HTTPS_PORT:-none} verify_incoming=${CONSUL_VERIFY_INCOMING}"
    if [ "${#CONSUL_CURL_TLS_ARGS[@]}" -gt 0 ]; then
        log_info "client TLS material: ${CONSUL_CERT_DIR}"
    fi
}

# ---- low-level request helpers ----------------------------------------------
consul_get() {
    # consul_get <host> <path> [extra curl args...]  (uses resolved scheme/port/TLS)
    local host="$1" path="$2"; shift 2
    local url="${CONSUL_SCHEME}://${host}:${CONSUL_API_PORT}${path}"
    # Build the arg list defensively: never expand a possibly-empty array under
    # `set -u` (fails on bash < 4.4, e.g. the Ubuntu Trusty Vagrant boxes).
    local args=( -H "X-Consul-Token: ${PART1_CONSUL_TOKEN:-}" )
    [ "${#CONSUL_CURL_TLS_ARGS[@]}" -gt 0 ] && args+=( "${CONSUL_CURL_TLS_ARGS[@]}" )
    args+=( "$@" )
    http_request "$url" "${args[@]}"
}

# ---- application-layer checks ------------------------------------------------
_consul_leader_ready() {
    local host="$1"
    consul_get "$host" /v1/status/leader || return 1
    [ "$HTTP_CODE" = "200" ] || return 1
    local v; v="$(strip_json_string "$HTTP_BODY")"
    [ -n "$v" ] || return 1
    case "$v" in *:*) CONSUL_LEADER="$v"; return 0 ;; *) return 1 ;; esac
}

consul_check_leader() {
    local host="$1"; local name="leader@${host}"
    if wait_until "Consul leader on ${host}" "${RETRIES:-20}" "${WAIT_SECONDS:-3}" \
            -- _consul_leader_ready "$host"; then
        record_result "$name" PASS "leader=${CONSUL_LEADER}"
        return 0
    fi
    # Distinguish "can't reach it" from "reachable but no leader yet".
    if ! consul_get "$host" /v1/status/leader; then
        record_result "$name" FAIL \
            "API unreachable at ${CONSUL_SCHEME}://${host}:${CONSUL_API_PORT} (${HTTP_ERR:-transport error})" \
            "$EXIT_UNREACHABLE"
    else
        record_result "$name" FAIL \
            "no leader elected (HTTP ${HTTP_CODE}, body='${HTTP_BODY}') -- cluster still starting" \
            "$EXIT_STILL_STARTING"
    fi
    return 1
}

consul_check_members() {
    # consul_check_members <host> <expected-alive>
    local host="$1" expect="$2"; local name="members@${host}"
    local i=1 alive=0 total=0 problems="" got=0
    while [ "$i" -le "${RETRIES:-20}" ]; do
        if consul_get "$host" /v1/agent/members && [ "$HTTP_CODE" = "200" ]; then
            got=1
            alive="$(members_alive_count "$HTTP_BODY")"
            total="$(members_total_count "$HTTP_BODY")"
            problems="$(members_problem_list "$HTTP_BODY")"
            if [ "${alive:-0}" -ge "$expect" ]; then
                record_result "$name" PASS "${alive}/${expect} members alive (total ${total})"
                return 0
            fi
        fi
        log_info "waiting for members to converge on ${host} (have ${alive}/${expect}, attempt ${i}/${RETRIES:-20})..."
        sleep "${WAIT_SECONDS:-3}"
        i=$((i + 1))
    done
    if [ "$got" -eq 0 ]; then
        record_result "$name" FAIL \
            "members API never returned 200 (last HTTP ${HTTP_CODE}; ${HTTP_ERR:-})" "$EXIT_UNREACHABLE"
    elif [ "${alive:-0}" -gt 0 ]; then
        record_result "$name" FAIL \
            "only ${alive}/${expect} members alive (total ${total}); not-alive: ${problems:-none}" \
            "$EXIT_PARTIAL_JOIN"
    else
        record_result "$name" FAIL "0/${expect} members alive -- cluster not formed" "$EXIT_STILL_STARTING"
    fi
    return 1
}

consul_check_acl() {
    local host="$1"; local name="acl@${host}"
    if ! consul_get "$host" /v1/catalog/nodes; then
        record_result "$name" WARN "could not probe ACL (transport error: ${HTTP_ERR:-})"
        return 0
    fi
    case "$HTTP_CODE" in
        200) record_result "$name" PASS "token accepted (catalog readable) -- ACL bootstrapped"; return 0 ;;
        403) record_result "$name" FAIL \
                "token rejected (HTTP 403) -- ACL not bootstrapped or anonymous policy missing" "$EXIT_ACL"
             return 1 ;;
        *)   record_result "$name" WARN "unexpected HTTP ${HTTP_CODE} probing ACL"; return 0 ;;
    esac
}

# ---- TLS-specific checks ----------------------------------------------------
consul_tls_handshake_verify() {
    local host="$1"; local name="tls-cert@${host}"
    require_cmd openssl
    local ca="${CONSUL_CERT_DIR}/consul-ca.pem"
    local cert="${CONSUL_CERT_DIR}/client.pem"
    local key="${CONSUL_CERT_DIR}/client-key.pem"
    if [ ! -f "$ca" ]; then
        record_result "$name" WARN "CA not found at ${ca}; skipping chain verify"
        return 0
    fi
    local out
    out="$(printf '' | openssl s_client -connect "${host}:${CONSUL_HTTPS_PORT}" \
            -CAfile "$ca" -cert "$cert" -key "$key" 2>/dev/null)"
    if printf '%s' "$out" | grep -q "Verify return code: 0 (ok)"; then
        record_result "$name" PASS "server cert chains to CA; handshake verified on :${CONSUL_HTTPS_PORT}"
        return 0
    fi
    local code; code="$(printf '%s' "$out" | grep -o 'Verify return code: .*' | head -1)"
    record_result "$name" FAIL \
        "TLS chain verify failed on :${CONSUL_HTTPS_PORT} (${code:-no handshake})" "$EXIT_TLS_MISCONFIG"
    return 1
}

consul_false_positive_guard() {
    # TLS mode only: a naive PLAIN-HTTP probe to the HTTPS port must NOT look
    # healthy. If it returns a leader, TLS is not really on and any port/HTTP
    # healthcheck would falsely pass.
    local host="$1"; local name="fp-guard@${host}" port="${CONSUL_HTTPS_PORT}"
    if http_request "http://${host}:${port}/v1/status/leader" && [ "$HTTP_CODE" = "200" ]; then
        local v; v="$(strip_json_string "$HTTP_BODY")"
        case "$v" in
            *:*) record_result "$name" FAIL \
                    "plain HTTP to :${port} returned a leader (${v}) -- TLS NOT enforced; a port/HTTP healthcheck would FALSELY pass" \
                    "$EXIT_TLS_MISCONFIG"
                 return 1 ;;
        esac
    fi
    record_result "$name" PASS \
        "plain HTTP to :${port} correctly rejected (HTTP '${HTTP_CODE}') -- naive checks won't false-positive"
    if tcp_reachable "$host" "$port"; then
        log_info "(note) TCP :${port} is open but speaks TLS; this suite uses application-layer mutual-TLS checks, not port-open."
    fi
    return 0
}

consul_assert_mutual_tls() {
    local host="$1"; local name="mutual-tls@${host}"
    if [ "${CONSUL_VERIFY_INCOMING}" != "true" ]; then
        record_result "$name" WARN "verify_incoming not enabled in config; mutual TLS not expected"
        return 0
    fi
    local ca="${CONSUL_CERT_DIR}/consul-ca.pem"
    # Request WITHOUT a client certificate: the server must reject it.
    if http_request "https://${host}:${CONSUL_HTTPS_PORT}/v1/status/leader" --cacert "$ca" \
            && [ "$HTTP_CODE" = "200" ]; then
        record_result "$name" FAIL \
            "server accepted a request with NO client cert though verify_incoming=true -- mutual TLS not enforced" \
            "$EXIT_TLS_MISCONFIG"
        return 1
    fi
    record_result "$name" PASS "request without client cert was rejected -- mutual TLS enforced"
    return 0
}

# ---- diagnostics ------------------------------------------------------------
consul_dump_diagnostics() {
    local host="$1" client_host="${2:-}"
    diag_open "Consul ${CONSUL_MODE} @ ${host}"
    diag_kv "endpoint" "${CONSUL_SCHEME}://${host}:${CONSUL_API_PORT}"
    diag_kv "http/https ports" "${CONSUL_HTTP_PORT} / ${CONSUL_HTTPS_PORT:-none}"
    if consul_get "$host" /v1/status/leader; then
        diag_kv "leader" "$(strip_json_string "$HTTP_BODY") (HTTP ${HTTP_CODE})"
    else
        diag_kv "leader" "UNREACHABLE (${HTTP_ERR:-})"
    fi
    if consul_get "$host" /v1/agent/members && [ "$HTTP_CODE" = "200" ]; then
        diag_line "members:"
        while IFS=$'\t' read -r mname maddr mstat; do
            [ -n "$mname" ] && diag_line "  - ${mname} ${maddr} $(member_status_word "$mstat")"
        done <<EOF
$(parse_members "$HTTP_BODY")
EOF
    else
        diag_line "members: <unavailable HTTP ${HTTP_CODE}>"
    fi
    if ssh_enabled; then
        diag_line "remote state on ${host}:"
        diag_remote_state "$host" | while IFS= read -r l; do diag_line "  $l"; done
        if [ -n "$client_host" ]; then
            diag_line "remote state on ${client_host}:"
            diag_remote_state "$client_host" | while IFS= read -r l; do diag_line "  $l"; done
        fi
    else
        diag_line "remote diagnostics disabled (set SSH_USER in config.env for docker/data-dir capture)"
    fi
    diag_close
}
