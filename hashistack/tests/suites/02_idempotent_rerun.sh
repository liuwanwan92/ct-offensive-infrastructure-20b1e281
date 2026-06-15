#!/usr/bin/env bash
# ============================================================================
# 02_idempotent_rerun.sh — Re-run deployment without state corruption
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

suite_begin "02_idempotent_rerun"

# --- First deployment (baseline) ---
describe "1st deploy: clean start"
    docker_kill_all $CONTAINERS_SERVER $CONTAINERS_CLIENT
    docker_clean_data "$CONSUL_DATA_DIR"
    docker_run_script "server" "$CONSUL_SERVER_DIR" >/dev/null 2>&1
    if [ -f "$CONSUL_CLIENT_DIR/run.sh" ]; then
        docker_run_script "client" "$CONSUL_CLIENT_DIR" >/dev/null 2>&1
    else
        docker_compose_up "client" "$CONSUL_CLIENT_DIR" >/dev/null 2>&1
    fi
done_test

describe "1st deploy: cluster forms (baseline)"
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
        _record_pass "Baseline cluster formed (${elapsed}s)"
    else
        _record_fail "Baseline cluster formed" "timed out"
    fi
done_test

describe "1st deploy: ACL tokens valid (baseline)"
    local status_m status_a status_r
    status_m=$(http_status "server" "$(consul_url)/v1/acl/list" "X-Consul-Token: ${ACL_MASTER_TOKEN}")
    status_a=$(http_status "server" "$(consul_url)/v1/acl/list" "X-Consul-Token: ${ACL_AGENT_TOKEN}")
    status_r=$(http_status "server" "$(consul_url)/v1/acl/list" "X-Consul-Token: ${ACL_REGISTRATOR_TOKEN}")
    assert_equals "200" "$status_m" "Master token valid (baseline)"
    assert_equals "200" "$status_a" "Agent token valid (baseline)"
    assert_equals "200" "$status_r" "Registrator token valid (baseline)"
done_test

# --- Capture state ---
describe "Snapshot: record pre-rerun state"
    local pre_leader
    pre_leader=$(http_get "server" "$(consul_url)/v1/status/leader" "X-Consul-Token: ${ACL_MASTER_TOKEN}" 2>/dev/null || echo "")
    if [ -n "$pre_leader" ] && [ "$pre_leader" != '""' ]; then
        _record_pass "Pre-rerun state captured (leader=$pre_leader)"
    else
        _record_fail "Pre-rerun state captured" "could not get leader"
    fi
    collect_quick_snapshot "pre_rerun"
done_test

# --- Second deployment (idempotency test) ---
describe "Re-run: server run.sh completes"
    local exit_code=0
    docker_run_script "server" "$CONSUL_SERVER_DIR" >/dev/null 2>&1 || exit_code=$?
    if [ "$exit_code" -eq 0 ]; then
        _record_pass "Server run.sh exits 0 on re-run"
    else
        _record_fail "Server run.sh exits 0 on re-run" "exit_code=$exit_code"
    fi
done_test

describe "Re-run: client deployment completes"
    local exit_code=0
    if [ -f "$CONSUL_CLIENT_DIR/run.sh" ]; then
        docker_run_script "client" "$CONSUL_CLIENT_DIR" >/dev/null 2>&1 || exit_code=$?
    else
        docker_compose_up "client" "$CONSUL_CLIENT_DIR" >/dev/null 2>&1 || exit_code=$?
    fi
    if [ "$exit_code" -eq 0 ]; then
        _record_pass "Client deployment exits 0 on re-run"
    else
        _record_fail "Client deployment exits 0 on re-run" "exit_code=$exit_code"
    fi
done_test

describe "Re-run: no duplicate containers"
    local consul_count registrator_count
    consul_count=$(docker_container_count "server" "consul_server")
    registrator_count=$(docker_container_count "server" "registrator")
    assert_equals "1" "$consul_count" "Exactly 1 consul_server container"
    if [ "$registrator_count" -le 1 ] 2>/dev/null; then
        _record_pass "At most 1 registrator on server (count=$registrator_count)"
    else
        _record_fail "At most 1 registrator on server" "count=$registrator_count"
    fi
done_test

# --- Post-rerun cluster verification ---
describe "Re-run: cluster re-forms"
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
        _record_pass "Cluster re-formed after re-run (${elapsed}s)"
    else
        _record_fail "Cluster re-formed after re-run" "timed out"
    fi
done_test

describe "Re-run: leader is re-elected"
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
        _record_pass "Leader re-elected after re-run (${elapsed}s)"
    else
        _record_fail "Leader re-elected after re-run" "no leader"
    fi
done_test

# --- Post-rerun ACL verification ---
describe "Re-run: ACL tokens still valid"
    local status_m status_a status_r
    status_m=$(http_status "server" "$(consul_url)/v1/acl/list" "X-Consul-Token: ${ACL_MASTER_TOKEN}")
    status_a=$(http_status "server" "$(consul_url)/v1/acl/list" "X-Consul-Token: ${ACL_AGENT_TOKEN}")
    status_r=$(http_status "server" "$(consul_url)/v1/acl/list" "X-Consul-Token: ${ACL_REGISTRATOR_TOKEN}")
    assert_equals "200" "$status_m" "Master token valid (after re-run)"
    assert_equals "200" "$status_a" "Agent token valid (after re-run)"
    assert_equals "200" "$status_r" "Registrator token valid (after re-run)"
done_test

describe "Re-run: ACL tokens not duplicated"
    local tokens
    tokens=$(http_get "server" "$(consul_url)/v1/acl/list" "X-Consul-Token: ${ACL_MASTER_TOKEN}" 2>/dev/null || echo "[]")
    local agent_count registrator_count
    agent_count=$(echo "$tokens" | jq "[.[] | select(.ID==\"$ACL_AGENT_TOKEN\")] | length" 2>/dev/null || echo "0")
    registrator_count=$(echo "$tokens" | jq "[.[] | select(.ID==\"$ACL_REGISTRATOR_TOKEN\")] | length" 2>/dev/null || echo "0")
    if [ "$agent_count" -eq 1 ] 2>/dev/null; then
        _record_pass "Agent token exists exactly once"
    else
        _record_fail "Agent token exists exactly once" "count=$agent_count (duplicates from re-run)"
    fi
    if [ "$registrator_count" -eq 1 ] 2>/dev/null; then
        _record_pass "Registrator token exists exactly once"
    else
        _record_fail "Registrator token exists exactly once" "count=$registrator_count"
    fi
done_test

# --- Post-rerun services and DNS ---
describe "Re-run: services re-register"
    local result count
    result=$(http_get "server" "$(consul_url)/v1/catalog/service/consul" "X-Consul-Token: ${ACL_MASTER_TOKEN}" 2>/dev/null || echo "[]")
    count=$(echo "$result" | jq 'length' 2>/dev/null || echo "0")
    if [ "$count" -gt 0 ] 2>/dev/null; then
        _record_pass "Service 'consul' in catalog after re-run (count=$count)"
    else
        _record_fail "Service 'consul' in catalog after re-run" "count=$count"
    fi
done_test

describe "Re-run: DNS still resolves"
    local dns_result
    dns_result=$(run_on "server" "dig +short @127.0.0.1 -p $CONSUL_DNS_PORT consul.service.consul 2>/dev/null || echo ''")
    if [ -n "$dns_result" ] && echo "$dns_result" | grep -qE '[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+' 2>/dev/null; then
        _record_pass "DNS still resolves after re-run"
    else
        _record_fail "DNS still resolves after re-run" "result: '$dns_result'"
    fi
done_test

# --- Third run (stress) ---
describe "3rd run: survives another re-run"
    local exit_code=0
    docker_run_script "server" "$CONSUL_SERVER_DIR" >/dev/null 2>&1 || exit_code=$?
    if [ "$exit_code" -eq 0 ]; then
        _record_pass "Server run.sh exits 0 on 3rd run"
    else
        _record_fail "Server run.sh exits 0 on 3rd run" "exit_code=$exit_code"
    fi
done_test

describe "3rd run: cluster still healthy"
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
        _record_pass "Cluster healthy after 3rd run (${elapsed}s)"
    else
        _record_fail "Cluster healthy after 3rd run" "timed out"
    fi
done_test

suite_end
