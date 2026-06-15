#!/usr/bin/env bash
# ============================================================================
# traefik_checks.sh — Traefik reverse proxy verification functions
# ============================================================================
# Prerequisites: source framework.sh, remote.sh, defaults.sh
# ============================================================================

traefik_is_listening() {
    local target="${1:-server}" port="${2:-${TRAEFIK_HTTP_PORT:-80}}"
    local result
    result=$(port_check "$target" "127.0.0.1" "$port")
    if [ "$result" = "OPEN" ]; then
        _record_pass "Traefik listening on port $port ($target)"
    else
        _record_fail "Traefik listening on port $port ($target)" "port is CLOSED"
    fi
}

traefik_dashboard_accessible() {
    local target="${1:-server}" port="${TRAEFIK_DASH_PORT:-8081}"
    local status
    status=$(run_on "$target" \
        "curl -s -o /dev/null -w '%{http_code}' --max-time $TIMEOUT_HTTP_CHECK \
         'http://127.0.0.1:${port}/' 2>/dev/null || echo '000'")
    status=$(echo "$status" | tr -d "'\"")
    if [ "$status" = "200" ] || [ "$status" = "301" ] || [ "$status" = "302" ]; then
        _record_pass "Traefik dashboard accessible (HTTP $status)"
    else
        _record_fail "Traefik dashboard accessible" "HTTP $status"
    fi
}

traefik_api_accessible() {
    local target="${1:-server}" port="${TRAEFIK_DASH_PORT:-8081}"
    local status
    status=$(run_on "$target" \
        "curl -s -o /dev/null -w '%{http_code}' --max-time $TIMEOUT_HTTP_CHECK \
         'http://127.0.0.1:${port}/api/providers' 2>/dev/null || echo '000'")
    status=$(echo "$status" | tr -d "'\"")
    if [ "$status" = "200" ]; then
        _record_pass "Traefik API accessible (HTTP $status)"
    else
        _record_fail "Traefik API accessible" "HTTP $status"
    fi
}

traefik_backend_exists() {
    local target="${1:-server}" backend_name="$2" port="${TRAEFIK_DASH_PORT:-8081}"
    local result
    result=$(run_on "$target" \
        "curl -sf --max-time $TIMEOUT_HTTP_CHECK \
         'http://127.0.0.1:${port}/api/providers' 2>/dev/null || echo ''")
    if echo "$result" | grep -qF "$backend_name" 2>/dev/null; then
        _record_pass "Traefik knows backend '$backend_name'"
    else
        _record_fail "Traefik knows backend '$backend_name'" "not found in providers"
    fi
}

traefik_proxying_traffic() {
    local target="${1:-server}" port="${TRAEFIK_HTTP_PORT:-80}"
    local status
    status=$(run_on "$target" \
        "curl -s -o /dev/null -w '%{http_code}' --max-time $TIMEOUT_HTTP_CHECK \
         'http://127.0.0.1:${port}/' 2>/dev/null || echo '000'")
    status=$(echo "$status" | tr -d "'\"")
    if [ "$status" != "000" ] && [ "$status" -ge 200 ] 2>/dev/null; then
        _record_pass "Traefik proxying traffic (HTTP $status)"
    else
        _record_fail "Traefik proxying traffic" "HTTP $status"
    fi
}
