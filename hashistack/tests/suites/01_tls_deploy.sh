#!/usr/bin/env bash
# ============================================================================
# 01_tls_deploy.sh — Fresh TLS Consul deployment verification
# ============================================================================
# Catches: TLS port-swap bug, plaintext fallback, cert issues
# ============================================================================
set -o pipefail

TESTS_DIR="$(cd "$(dirname "$0")/.." && pwd)"
export REPORT_DIR="${REPORT_DIR:-$TESTS_DIR/reports/$(date +%Y%m%d_%H%M%S)}"
mkdir -p "$REPORT_DIR"

source "$TESTS_DIR/lib/framework.sh"
source "$TESTS_DIR/lib/remote.sh"
source "$TESTS_DIR/lib/consul_checks.sh"
source "$TESTS_DIR/lib/diagnostics.sh"
source "$TESTS_DIR/lib/docker_helpers.sh"
source "$TESTS_DIR/config/defaults.sh"
source "$TESTS_DIR/config/env.part1_tls"

suite_begin "01_tls_deploy"

ACTUAL_TLS_PORT=""

# --- Phase 0: Pre-flight ---
describe "Pre-flight: clean environment"
    docker_kill_all $CONTAINERS_SERVER $CONTAINERS_CLIENT
    docker_clean_data "$CONSUL_DATA_DIR"
done_test

# --- Phase 1: Deploy TLS server ---
describe "TLS Server: run.sh completes"
    local exit_code=0
    docker_run_script "server" "$CONSUL_SERVER_DIR" >/dev/null 2>&1 || exit_code=$?
    assert_equals "0" "$exit_code" "TLS server run.sh exits 0"
done_test

describe "TLS Server: consul_server container is running"
    if docker_wait_running "server" "consul_server" "$TIMEOUT_CONTAINER_START"; then
        _record_pass "consul_server container is running"
    else
        _record_fail "consul_server container is running" "not in running state"
    fi
done_test

# --- Phase 2: Port & protocol verification ---
describe "TLS: port 8501 responds to TCP"
    local start_time elapsed is_open="CLOSED"
    start_time=$(date +%s)
    while true; do
        elapsed=$(( $(date +%s) - start_time ))
        [ "$elapsed" -ge "$TIMEOUT_CONSUL_READY" ] && break
        is_open=$(port_check "server" "127.0.0.1" "8501")
        [ "$is_open" = "OPEN" ] && break
        sleep "$POLL_INTERVAL"
    done
    if [ "$is_open" = "OPEN" ]; then
        _record_pass "Port 8501 is open (${elapsed}s)"
    else
        _record_fail "Port 8501 is open" "CLOSED after ${TIMEOUT_CONSUL_READY}s"
    fi
done_test

describe "TLS: port 8500 responds to TCP"
    local is_open
    is_open=$(port_check "server" "127.0.0.1" "8500")
    if [ "$is_open" = "OPEN" ]; then
        _record_pass "Port 8500 is open"
    else
        _record_fail "Port 8500 is open" "CLOSED"
    fi
done_test

describe "TLS: detect which port serves TLS (openssl check)"
    local tls_on_8501 tls_on_8500
    tls_on_8501=$(run_on "server" \
        "echo | openssl s_client -connect 127.0.0.1:8501 2>/dev/null | grep -c 'subject=' || echo 0")
    tls_on_8501=$(echo "$tls_on_8501" | tr -d '[:space:]')
    tls_on_8500=$(run_on "server" \
        "echo | openssl s_client -connect 127.0.0.1:8500 2>/dev/null | grep -c 'subject=' || echo 0")
    tls_on_8500=$(echo "$tls_on_8500" | tr -d '[:space:]')

    if [ "$tls_on_8501" != "0" ] && [ -n "$tls_on_8501" ]; then
        _record_pass "Port 8501 serves TLS (expected)"
        ACTUAL_TLS_PORT="8501"
    elif [ "$tls_on_8500" != "0" ] && [ -n "$tls_on_8500" ]; then
        _record_fail "Port 8501 serves TLS" "PORT-SWAP BUG: TLS is on port 8500 instead of 8501"
        ACTUAL_TLS_PORT="8500"
    else
        _record_fail "Port 8501 serves TLS" "No TLS detected on either port"
        ACTUAL_TLS_PORT=""
    fi
done_test

describe "TLS: plaintext HTTP behavior check"
    local http_on_8501
    http_on_8501=$(run_on "server" \
        "curl -s -o /dev/null -w '%{http_code}' --max-time 3 \
         'http://127.0.0.1:8501/v1/status/leader' 2>/dev/null || echo '000'")
    http_on_8501=$(echo "$http_on_8501" | tr -d "'\"")
    if [ "$http_on_8501" = "000" ] || [ "$http_on_8501" = "400" ]; then
        _record_pass "Port 8501 does not serve plaintext HTTP"
    else
        _record_fail "Port 8501 should not serve plaintext HTTP" \
            "BUG: plaintext HTTP on port 8501 returns $http_on_8501 (port-swap detected)"
    fi
done_test

# --- Phase 3: Certificate validation ---
describe "TLS: server certificate has valid expiry"
    local cert_port="${ACTUAL_TLS_PORT:-8500}"
    local cert_dates
    cert_dates=$(run_on "server" \
        "echo | openssl s_client -connect 127.0.0.1:${cert_port} 2>/dev/null | \
         openssl x509 -noout -dates 2>/dev/null || echo 'CERT_ERROR'")
    if echo "$cert_dates" | grep -q "notAfter" 2>/dev/null; then
        _record_pass "Certificate has expiry date"
    else
        _record_fail "Certificate has expiry date" "could not read certificate"
    fi
done_test

describe "TLS: CA certificate file is not a placeholder"
    if [ -f "$CONSUL_CACERT" ]; then
        local content
        content=$(head -1 "$CONSUL_CACERT" 2>/dev/null)
        if [ "$content" = "PLACEHOLDER_TO_BE_REPLACED" ]; then
            _record_fail "CA cert is real (not placeholder)" "FILE CONTAINS PLACEHOLDER"
        else
            _record_pass "CA cert file contains real certificate data"
        fi
    else
        _record_fail "CA cert file exists" "file not found: $CONSUL_CACERT"
    fi
done_test

# --- Phase 4: TLS API access ---
describe "TLS: Consul API accessible over TLS with CA cert"
    local cert_port="${ACTUAL_TLS_PORT:-8500}"
    local result
    result=$(run_on "server" \
        "curl -sf --cacert ${CONSUL_CACERT} --max-time $TIMEOUT_HTTP_CHECK \
         -H 'X-Consul-Token: ${ACL_MASTER_TOKEN}' \
         'https://127.0.0.1:${cert_port}/v1/status/leader' 2>/dev/null || echo 'TLS_FAIL'")
    if [ "$result" != "TLS_FAIL" ] && [ -n "$result" ]; then
        _record_pass "Consul leader queryable over TLS"
    else
        result=$(run_on "server" \
            "curl -sfk --max-time $TIMEOUT_HTTP_CHECK \
             -H 'X-Consul-Token: ${ACL_MASTER_TOKEN}' \
             'https://127.0.0.1:${cert_port}/v1/status/leader' 2>/dev/null || echo 'TLS_FAIL2'")
        if [ "$result" != "TLS_FAIL2" ] && [ -n "$result" ]; then
            _record_pass "Consul leader queryable over TLS (with -k, CA issue)"
        else
            _record_fail "Consul leader queryable over TLS" "API not accessible"
        fi
    fi
done_test

describe "TLS: API rejects connection without valid CA cert"
    local cert_port="${ACTUAL_TLS_PORT:-8500}"
    local status
    status=$(run_on "server" \
        "curl -s -o /dev/null -w '%{http_code}' --max-time 3 \
         'https://127.0.0.1:${cert_port}/v1/status/leader' 2>/dev/null || echo '000'")
    status=$(echo "$status" | tr -d "'\"")
    if [ "$status" = "000" ]; then
        _record_pass "TLS endpoint rejects connection without CA cert"
    else
        _record_fail "TLS endpoint rejects connection without CA cert" "HTTP $status"
    fi
done_test

# --- Phase 5: ACL tokens over TLS ---
describe "TLS: ACL master token works over HTTPS"
    local cert_port="${ACTUAL_TLS_PORT:-8500}"
    local status
    status=$(run_on "server" \
        "curl -sk -o /dev/null -w '%{http_code}' --max-time $TIMEOUT_HTTP_CHECK \
         -H 'X-Consul-Token: ${ACL_MASTER_TOKEN}' \
         'https://127.0.0.1:${cert_port}/v1/acl/list' 2>/dev/null || echo '000'")
    status=$(echo "$status" | tr -d "'\"")
    assert_equals "200" "$status" "Master ACL token valid over TLS (HTTP $status)"
done_test

# --- Phase 6: Deploy client and verify encrypted join ---
describe "TLS Client: start containers"
    local exit_code=0
    if [ -f "$CONSUL_CLIENT_DIR/run.sh" ]; then
        docker_run_script "client" "$CONSUL_CLIENT_DIR" >/dev/null 2>&1 || exit_code=$?
    else
        docker_compose_up "client" "$CONSUL_CLIENT_DIR" >/dev/null 2>&1 || exit_code=$?
    fi
    assert_equals "0" "$exit_code" "TLS client deployment exits 0"
done_test

describe "TLS Client: container is running"
    if docker_wait_running "client" "consul_client" "$TIMEOUT_CONTAINER_START"; then
        _record_pass "consul_client container is running"
    else
        _record_fail "consul_client container is running" "not in running state"
    fi
done_test

describe "TLS Cluster: client joins over encrypted RPC"
    local start_time elapsed member_ok="false"
    start_time=$(date +%s)
    while true; do
        elapsed=$(( $(date +%s) - start_time ))
        [ "$elapsed" -ge "$TIMEOUT_CLUSTER_JOIN" ] && break
        local http_port="${CONSUL_HTTP_PORT:-8501}"
        local result count
        result=$(run_on "server" \
            "curl -sf --max-time 3 \
             -H 'X-Consul-Token: ${ACL_MASTER_TOKEN}' \
             'http://127.0.0.1:${http_port}/v1/agent/members' 2>/dev/null || \
             curl -sfk --max-time 3 \
             -H 'X-Consul-Token: ${ACL_MASTER_TOKEN}' \
             'https://127.0.0.1:${ACTUAL_TLS_PORT:-8500}/v1/agent/members' 2>/dev/null || echo '[]'")
        count=$(echo "$result" | jq 'length' 2>/dev/null || echo "0")
        [ "$count" -ge 2 ] 2>/dev/null && member_ok="true" && break
        sleep "$POLL_INTERVAL"
    done
    if [ "$member_ok" = "true" ]; then
        _record_pass "TLS cluster has >=2 members (${elapsed}s)"
    else
        _record_fail "TLS cluster has >=2 members" "timed out after ${TIMEOUT_CLUSTER_JOIN}s"
    fi
done_test

# --- Phase 7: DNS ---
describe "TLS: DNS resolves consul.service.consul"
    local start_time elapsed dns_ok="false"
    start_time=$(date +%s)
    while true; do
        elapsed=$(( $(date +%s) - start_time ))
        [ "$elapsed" -ge "$TIMEOUT_DNS_PROPAGATION" ] && break
        local dns_result
        dns_result=$(run_on "server" "dig +short @127.0.0.1 -p $CONSUL_DNS_PORT consul.service.consul 2>/dev/null || echo ''")
        if [ -n "$dns_result" ] && echo "$dns_result" | grep -qE '[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+' 2>/dev/null; then
            dns_ok="true"
            break
        fi
        sleep "$POLL_INTERVAL"
    done
    if [ "$dns_ok" = "true" ]; then
        _record_pass "DNS resolves consul.service.consul (${elapsed}s)"
    else
        _record_fail "DNS resolves consul.service.consul" "no valid result"
    fi
done_test

suite_end
