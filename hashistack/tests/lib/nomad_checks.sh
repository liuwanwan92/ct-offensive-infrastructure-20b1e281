#!/usr/bin/env bash
# ============================================================================
# nomad_checks.sh — HashiCorp Nomad verification functions
# ============================================================================
# Prerequisites: source framework.sh, remote.sh, defaults.sh
# ============================================================================

nomad_is_listening() {
    local target="${1:-server}" port="${2:-${NOMAD_HTTP_PORT:-4646}}"
    local result
    result=$(port_check "$target" "127.0.0.1" "$port")
    if [ "$result" = "OPEN" ]; then
        _record_pass "Nomad listening on port $port ($target)"
    else
        _record_fail "Nomad listening on port $port ($target)" "port is CLOSED"
    fi
}

nomad_api_accessible() {
    local target="${1:-server}" port="${NOMAD_HTTP_PORT:-4646}"
    local status
    status=$(run_on "$target" \
        "curl -s -o /dev/null -w '%{http_code}' --max-time $TIMEOUT_HTTP_CHECK \
         'http://127.0.0.1:${port}/v1/status/leader' 2>/dev/null || echo '000'")
    status=$(echo "$status" | tr -d "'\"")
    if [ "$status" = "200" ] || [ "$status" = "500" ]; then
        _record_pass "Nomad API accessible (HTTP $status)"
    else
        _record_fail "Nomad API accessible" "HTTP $status"
    fi
}

nomad_has_leader() {
    local target="${1:-server}" port="${NOMAD_HTTP_PORT:-4646}"
    local leader
    leader=$(run_on "$target" \
        "curl -sf --max-time $TIMEOUT_HTTP_CHECK \
         'http://127.0.0.1:${port}/v1/status/leader' 2>/dev/null || echo ''")
    leader=$(echo "$leader" | tr -d '"')
    if [ -n "$leader" ] && [ "$leader" != "" ]; then
        _record_pass "Nomad has leader: $leader"
    else
        _record_fail "Nomad has leader" "no leader elected"
    fi
}

nomad_node_ready() {
    local target="${1:-server}" port="${NOMAD_HTTP_PORT:-4646}"
    local result
    result=$(run_on "$target" \
        "curl -sf --max-time $TIMEOUT_HTTP_CHECK \
         'http://127.0.0.1:${port}/v1/nodes' 2>/dev/null || echo '[]'")
    local ready_count
    ready_count=$(echo "$result" | jq '[.[] | select(.Status=="ready")] | length' 2>/dev/null || echo "0")
    if [ "$ready_count" -gt 0 ] 2>/dev/null; then
        _record_pass "Nomad has $ready_count ready node(s)"
    else
        _record_fail "Nomad has ready nodes" "ready_count=$ready_count"
    fi
}

nomad_server_count() {
    local target="${1:-server}" expected="${2:-1}" port="${NOMAD_HTTP_PORT:-4646}"
    local result
    result=$(run_on "$target" \
        "curl -sf --max-time $TIMEOUT_HTTP_CHECK \
         'http://127.0.0.1:${port}/v1/agent/members' 2>/dev/null || echo '{}'")
    local count
    count=$(echo "$result" | jq '[.Members[] | select(.Status==1)] | length' 2>/dev/null || echo "0")
    if [ "$count" -eq "$expected" ] 2>/dev/null; then
        _record_pass "Nomad has $expected alive server(s)"
    else
        _record_fail "Nomad has $expected alive server(s)" "actual=$count"
    fi
}

nomad_job_running() {
    local target="${1:-server}" job_name="$2" port="${NOMAD_HTTP_PORT:-4646}"
    local result
    result=$(run_on "$target" \
        "curl -sf --max-time $TIMEOUT_HTTP_CHECK \
         'http://127.0.0.1:${port}/v1/job/${job_name}' 2>/dev/null || echo '{}'")
    local status
    status=$(echo "$result" | jq -r '.Status // "unknown"' 2>/dev/null || echo "unknown")
    if [ "$status" = "running" ]; then
        _record_pass "Nomad job '$job_name' is running"
    else
        _record_fail "Nomad job '$job_name' is running" "status=$status"
    fi
}
