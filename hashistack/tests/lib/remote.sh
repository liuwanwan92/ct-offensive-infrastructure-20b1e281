#!/usr/bin/env bash
# ============================================================================
# remote.sh — Unified execution layer for local/ssh/vagrant modes
# ============================================================================
# Provides: run_on(target, cmd), http_get(target, url, headers)
# Supports three EXEC_MODE values:
#   local   — eval commands directly on this machine
#   ssh     — SSH to target IP
#   vagrant — vagrant ssh into named VM
# ============================================================================

# --- SSH options ---
SSH_USER="${SSH_USER:-vagrant}"
SSH_OPTS="${SSH_OPTS:--o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=5 -o LogLevel=ERROR}"

# ============================================================================
# run_on — Execute a command on the target node
# ============================================================================
run_on() {
    local target="$1"; shift
    local cmd="$*"

    case "${EXEC_MODE:-local}" in
        local)
            eval "$cmd"
            ;;
        ssh)
            local ip
            ip=$(_resolve_target_ip "$target")
            # shellcheck disable=SC2086
            ssh $SSH_OPTS "${SSH_USER}@${ip}" "$cmd"
            ;;
        vagrant)
            local vm_name
            vm_name=$(_resolve_target_vm "$target")
            if [ -n "${VAGRANT_DIR:-}" ]; then
                (cd "$VAGRANT_DIR" && vagrant ssh "$vm_name" -c "$cmd" 2>/dev/null)
            else
                vagrant ssh "$vm_name" -c "$cmd" 2>/dev/null
            fi
            ;;
        *)
            echo "ERROR: unknown EXEC_MODE '${EXEC_MODE}'" >&2
            return 2
            ;;
    esac
}

# ============================================================================
# http_get — Perform an HTTP request from the target node
# ============================================================================
http_get() {
    local target="$1" url="$2" extra_headers="${3:-}"
    local curl_cmd="curl -sf --max-time ${TIMEOUT_HTTP_CHECK:-5}"

    if [ -n "$extra_headers" ]; then
        curl_cmd="$curl_cmd -H '$extra_headers'"
    fi

    if [[ "$url" == https://* ]]; then
        if [ -n "${CONSUL_CACERT:-}" ] && [ -f "${CONSUL_CACERT:-/nonexistent}" ]; then
            curl_cmd="$curl_cmd --cacert $CONSUL_CACERT"
            if [ -n "${CONSUL_CLIENT_CERT:-}" ] && [ -f "${CONSUL_CLIENT_CERT:-/nonexistent}" ]; then
                curl_cmd="$curl_cmd --cert $CONSUL_CLIENT_CERT --key ${CONSUL_CLIENT_KEY:-}"
            fi
        else
            curl_cmd="$curl_cmd -k"
        fi
    fi

    curl_cmd="$curl_cmd '$url'"
    run_on "$target" "$curl_cmd"
}

# ============================================================================
# http_status — Get HTTP status code from target node
# ============================================================================
http_status() {
    local target="$1" url="$2" extra_headers="${3:-}"
    local curl_cmd="curl -s -o /dev/null -w '%{http_code}' --max-time ${TIMEOUT_HTTP_CHECK:-5}"

    if [ -n "$extra_headers" ]; then
        curl_cmd="$curl_cmd -H '$extra_headers'"
    fi

    if [[ "$url" == https://* ]]; then
        if [ -n "${CONSUL_CACERT:-}" ] && [ -f "${CONSUL_CACERT:-/nonexistent}" ]; then
            curl_cmd="$curl_cmd --cacert $CONSUL_CACERT"
            if [ -n "${CONSUL_CLIENT_CERT:-}" ] && [ -f "${CONSUL_CLIENT_CERT:-/nonexistent}" ]; then
                curl_cmd="$curl_cmd --cert $CONSUL_CLIENT_CERT --key ${CONSUL_CLIENT_KEY:-}"
            fi
        else
            curl_cmd="$curl_cmd -k"
        fi
    fi

    curl_cmd="$curl_cmd '$url'"
    local result
    result=$(run_on "$target" "$curl_cmd" 2>/dev/null || echo "000")
    echo "$result" | tr -d "'\""
}

# ============================================================================
# port_check — Check if a port is open on the target node
# ============================================================================
port_check() {
    local target="$1" host="$2" port="$3" timeout="${4:-3}"
    run_on "$target" \
        "bash -c 'echo >/dev/tcp/$host/$port 2>/dev/null && echo OPEN || echo CLOSED'" 2>/dev/null \
        || echo "CLOSED"
}

# ============================================================================
# Internal: resolve target name to IP address
# ============================================================================
_resolve_target_ip() {
    local target="$1"
    case "$target" in
        server|server01|node-1)  echo "${CONSUL_SERVER_IP:-127.0.0.1}" ;;
        client|server02|node-2)  echo "${CONSUL_CLIENT_IP:-127.0.0.1}" ;;
        *)                       echo "$target" ;;
    esac
}

# ============================================================================
# Internal: resolve target name to Vagrant VM name
# ============================================================================
_resolve_target_vm() {
    local target="$1"
    case "$target" in
        server|server01|node-1)  echo "node-1" ;;
        client|server02|node-2)  echo "node-2" ;;
        *)                       echo "$target" ;;
    esac
}

# ============================================================================
# Convenience: get the Consul base URL for the current config
# ============================================================================
consul_url() {
    local target="${1:-server}"
    local scheme="${CONSUL_SCHEME:-http}"
    local port="${CONSUL_HTTP_PORT:-8500}"
    echo "${scheme}://127.0.0.1:${port}"
}
