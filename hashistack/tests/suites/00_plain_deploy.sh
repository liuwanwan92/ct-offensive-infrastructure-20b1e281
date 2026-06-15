#!/usr/bin/env bash
# ============================================================================
# 00_plain_deploy.sh — Fresh plain Consul deployment verification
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
source "$TESTS_DIR/config/env.part1_plain"

suite_begin "00_plain_deploy"

# --- Phase 0: Pre-flight cleanup ---
describe "Pre-flight: no stale containers or data"
    docker_kill_all $CONTAINERS_SERVER $CONTAINERS_CLIENT
    docker_clean_data "$CONSUL_DATA_DIR"
    local server_count
    server_count=$(docker_container_count "server" "consul_server")
    assert_equals "0" "$server_count" "No consul_server container remains"
done_test

# --- Phase 1: Deploy server ---
describe "Server: run.sh completes"
    local exit_code=0
    docker_run_script "server" "$CONSUL_SERVER_DIR" >/dev/null 2>&1 || exit_code=$?
    assert_equals "0" "$exit_code" "Server run.sh exits 0"
done_test

describe "Server: Consul container is running"
    if docker_wait_running "server" "consul_server" "$TIMEOUT_CONTAINER_START"; then
        _record_pass "consul_server container is running"
    else
        _record_fail "consul_server container is running" "container not in running state"
    fi
done_test

describe "Server: Consul is listening on port $CONSUL_HTTP_PORT"
    local start_time elapsed is_open="CLOSED"
    start_time=$(date +%s)
    while true; do
        elapsed=$(( $(date +%s) - start_time ))
        [ "$elapsed" -ge "$TIMEOUT_CONSUL_READY" ] && break
        is_open=$(port_check "server" "127.0.0.1" "$CONSUL_HTTP_PORT")
        [ "$is_open" = "OPEN" ] && break
        sleep "$POLL_INTERVAL"
    done
    if [ "$is_open" = "OPEN" ]; then
        _record_pass "Consul HTTP port $CONSUL_HTTP_PORT is open (${elapsed}s)"
    else
        _record_fail "Consul HTTP port $CONSUL_HTTP_PORT is open" "timed out after ${TIMEOUT_CONSUL_READY}s"
    fi
done_test

describe "Server: Consul has elected a leader"
    local start_time elapsed has_leader="false"
    start_time=$(date +%s)
    while true; do
        elapsed=$(( $(date +%s) - start_time ))
        [ "$elapsed" -ge "$TIMEOUT_LEADER_ELECT" ] && break
        local leader
        leader=$(http_get "server" "$(consul_url)/v1/status/leader" "X-Consul-Token: ${ACL_MASTER_TOKEN}" 2>/dev/null || echo "")
        if [ -n "$leader" ] && [ "$leader" != '""' ] && [ "$leader" != "null" ]; then
            has_leader="true"
            break
        fi
        sleep "$POLL_INTERVAL"
    done
    if [ "$has_leader" = "true" ]; then
        _record_pass "Consul leader elected (${elapsed}s)"
    else
        _record_fail "Consul leader elected" "no leader after ${TIMEOUT_LEADER_ELECT}s"
    fi
done_test

# --- Phase 2: Deploy client ---
describe "Client: deployment completes"
    local exit_code=0
    if [ -f "$CONSUL_CLIENT_DIR/run.sh" ]; then
        docker_run_script "client" "$CONSUL_CLIENT_DIR" >/dev/null 2>&1 || exit_code=$?
    else
        docker_compose_up "client" "$CONSUL_CLIENT_DIR" >/dev/null 2>&1 || exit_code=$?
    fi
    assert_equals "0" "$exit_code" "Client deployment exits 0"
done_test

describe "Client: Consul container is running"
    if docker_wait_running "client" "consul_client" "$TIMEOUT_CONTAINER_START"; then
        _record_pass "consul_client container is running"
    else
        _record_fail "consul_client container is running" "container not in running state"
    fi
done_test

describe "Client: Consul is listening on port $CONSUL_HTTP_PORT"
    local start_time elapsed is_open="CLOSED"
    start_time=$(date +%s)
    while true; do
        elapsed=$(( $(date +%s) - start_time ))
        [ "$elapsed" -ge "$TIMEOUT_CONSUL_READY" ] && break
        is_open=$(port_check "client" "127.0.0.1" "$CONSUL_HTTP_PORT")
        [ "$is_open" = "OPEN" ] && break
        sleep "$POLL_INTERVAL"
    done
    if [ "$is_open" = "OPEN" ]; then
        _record_pass "Client Consul HTTP port open (${elapsed}s)"
    else
        _record_fail "Client Consul HTTP port open" "timed out after ${TIMEOUT_CONSUL_READY}s"
    fi
done_test

# --- Phase 3: Cluster formation ---
describe "Cluster: both nodes are members (expected >= 2)"
    local start_time elapsed member_ok="false"
    start_time=$(date +%s)
    while true; do
        elapsed=$(( $(date +%s) - start_time ))
        [ "$elapsed" -ge "$TIMEOUT_CLUSTER_JOIN" ] && break
        local result count
        result=$(http_get "server" "$(consul_url)/v1/agent/members" "X-Consul-Token: ${ACL_MASTER_TOKEN}" 2>/dev/null || echo "[]")
        count=$(echo "$result" | jq 'length' 2>/dev/null || echo "0")
        [ "$count" -ge 2 ] 2>/dev/null && member_ok="true" && break
        sleep "$POLL_INTERVAL"
    done
    if [ "$member_ok" = "true" ]; then
        _record_pass "Cluster has >=2 members (${elapsed}s)"
    else
        _record_fail "Cluster has >=2 members" "timed out after ${TIMEOUT_CLUSTER_JOIN}s"
    fi
done_test

describe "Cluster: client IP visible in server's member list"
    local result
    result=$(http_get "server" "$(consul_url)/v1/agent/members" "X-Consul-Token: ${ACL_MASTER_TOKEN}" 2>/dev/null || echo "[]")
    assert_contains "$result" "$CONSUL_CLIENT_IP" "Client IP $CONSUL_CLIENT_IP in member list"
done_test

# --- Phase 4: ACL tokens ---
describe "ACL: master token is valid"
    local status
    status=$(http_status "server" "$(consul_url)/v1/acl/list" "X-Consul-Token: ${ACL_MASTER_TOKEN}")
    assert_equals "200" "$status" "Master token valid (HTTP $status)"
done_test

describe "ACL: agent token is valid"
    local status
    status=$(http_status "server" "$(consul_url)/v1/acl/list" "X-Consul-Token: ${ACL_AGENT_TOKEN}")
    assert_equals "200" "$status" "Agent token valid (HTTP $status)"
done_test

describe "ACL: registrator token is valid"
    local status
    status=$(http_status "server" "$(consul_url)/v1/acl/list" "X-Consul-Token: ${ACL_REGISTRATOR_TOKEN}")
    assert_equals "200" "$status" "Registrator token valid (HTTP $status)"
done_test

describe "ACL: anonymous write is denied"
    local status
    status=$(run_on "server" \
        "curl -s -o /dev/null -w '%{http_code}' --max-time $TIMEOUT_HTTP_CHECK \
         -X PUT -d '{\"Name\":\"test-should-fail\"}' \
         '$(consul_url)/v1/acl/create' 2>/dev/null || echo '000'")
    status=$(echo "$status" | tr -d "'\"")
    if [ "$status" = "403" ] || [ "$status" = "401" ]; then
        _record_pass "Anonymous write denied (HTTP $status)"
    else
        _record_fail "Anonymous write denied" "HTTP $status (expected 403/401)"
    fi
done_test

# --- Phase 5: Service catalog ---
describe "Catalog: consul service is registered"
    local result count
    result=$(http_get "server" "$(consul_url)/v1/catalog/service/consul" "X-Consul-Token: ${ACL_MASTER_TOKEN}" 2>/dev/null || echo "[]")
    count=$(echo "$result" | jq 'length' 2>/dev/null || echo "0")
    if [ "$count" -gt 0 ] 2>/dev/null; then
        _record_pass "Service 'consul' in catalog (count=$count)"
    else
        _record_fail "Service 'consul' in catalog" "count=$count"
    fi
done_test

# --- Phase 6: DNS resolution ---
describe "DNS: consul.service.consul resolves"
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
        _record_fail "DNS resolves consul.service.consul" "timed out after ${TIMEOUT_DNS_PROPAGATION}s"
    fi
done_test

# --- Phase 7: Health ---
describe "Health: serfHealth passing on server node"
    local result
    result=$(http_get "server" "$(consul_url)/v1/health/node/TESTING-NODE1" "X-Consul-Token: ${ACL_MASTER_TOKEN}" 2>/dev/null || echo "[]")
    local serf_status
    serf_status=$(echo "$result" | jq -r '[.[] | select(.CheckID=="serfHealth")] | .[0].Status // "unknown"' 2>/dev/null || echo "unknown")
    if [ "$serf_status" = "passing" ]; then
        _record_pass "serfHealth passing on TESTING-NODE1"
    else
        _record_fail "serfHealth passing on TESTING-NODE1" "status=$serf_status"
    fi
done_test

describe "Health: Registrator container is running"
    if docker_is_running "server" "registrator"; then
        _record_pass "Registrator container running on server"
    else
        _record_fail "Registrator container running on server" "not running"
    fi
done_test

suite_end
