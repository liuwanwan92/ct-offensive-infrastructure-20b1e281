#!/usr/bin/env bash
# ============================================================================
# vault_checks.sh — HashiCorp Vault verification functions
# ============================================================================
# Prerequisites: source framework.sh, remote.sh, defaults.sh
# ============================================================================

vault_is_listening() {
    local target="${1:-server}" port="${2:-${VAULT_PORT:-8200}}"
    local result
    result=$(port_check "$target" "127.0.0.1" "$port")
    if [ "$result" = "OPEN" ]; then
        _record_pass "Vault listening on port $port ($target)"
    else
        _record_fail "Vault listening on port $port ($target)" "port is CLOSED"
    fi
}

vault_api_accessible() {
    local target="${1:-server}" port="${VAULT_PORT:-8200}"
    local status
    status=$(run_on "$target" \
        "curl -s -o /dev/null -w '%{http_code}' --max-time $TIMEOUT_HTTP_CHECK \
         'http://127.0.0.1:${port}/v1/sys/health' 2>/dev/null || echo '000'")
    status=$(echo "$status" | tr -d "'\"")
    if [ "$status" -ge 200 ] 2>/dev/null && [ "$status" -lt 600 ] 2>/dev/null; then
        _record_pass "Vault API accessible (HTTP $status)"
    else
        _record_fail "Vault API accessible" "HTTP $status"
    fi
}

vault_seal_status() {
    local target="${1:-server}" expected_sealed="${2:-false}"
    local port="${VAULT_PORT:-8200}"
    local result
    result=$(run_on "$target" \
        "curl -sf --max-time $TIMEOUT_HTTP_CHECK \
         'http://127.0.0.1:${port}/v1/sys/seal-status' 2>/dev/null || echo '{}'")
    local initialized sealed
    initialized=$(echo "$result" | jq -r '.initialized // "unknown"' 2>/dev/null || echo "unknown")
    sealed=$(echo "$result" | jq -r '.sealed // "unknown"' 2>/dev/null || echo "unknown")
    if [ "$initialized" = "true" ]; then
        _record_pass "Vault is initialized"
    else
        _record_fail "Vault is initialized" "initialized=$initialized"
    fi
    if [ "$sealed" = "$expected_sealed" ]; then
        _record_pass "Vault sealed=$expected_sealed"
    else
        _record_fail "Vault sealed=$expected_sealed" "sealed=$sealed"
    fi
}

vault_version_reported() {
    local target="${1:-server}" port="${VAULT_PORT:-8200}"
    local result
    result=$(run_on "$target" \
        "curl -sf --max-time $TIMEOUT_HTTP_CHECK \
         'http://127.0.0.1:${port}/v1/sys/seal-status' 2>/dev/null || echo '{}'")
    local version
    version=$(echo "$result" | jq -r '.version // "unknown"' 2>/dev/null || echo "unknown")
    if [ "$version" != "unknown" ] && [ "$version" != "null" ] && [ -n "$version" ]; then
        _record_pass "Vault version: $version"
    else
        _record_fail "Vault version reported" "version=$version"
    fi
}
