#!/usr/bin/env bash
# ============================================================================
# 03_dirty_state_recovery.sh — Recover from dirty/corrupt state
# ============================================================================
# Sub-scenarios: A) Orphaned containers, B) Stale data, C) ACL persistence,
#                D) Port conflicts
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

suite_begin "03_dirty_state_recovery"

# ===========================================================================
# Scenario A: Orphaned containers
# ===========================================================================

describe "Dirty-A: setup — start server then crash it"
    docker_kill_all $CONTAINERS_SERVER $CONTAINERS_CLIENT
    docker_clean_data "$CONSUL_DATA_DIR"
    docker_compose_up "server" "$CONSUL_SERVER_DIR" >/dev/null 2>&1
    sleep 3
    run_on "server" "docker kill consul_server 2>/dev/null" >/dev/null 2>&1 || true
    local status
    status=$(run_on "server" \
        "docker inspect --format '{{.State.Status}}' consul_server 2>/dev/null || echo 'not_found'")
    if [ "$status" = "exited" ] || [ "$status" = "dead" ]; then
        _record_pass "Orphaned container created (status=$status)"
    else
        _record_fail "Orphaned container setup" "unexpected status=$status"
    fi
done_test

describe "Dirty-A: run.sh recovers from orphaned container"
    local exit_code=0
    docker_run_script "server" "$CONSUL_SERVER_DIR" >/dev/null 2>&1 || exit_code=$?
    if [ "$exit_code" -eq 0 ]; then
        _record_pass "Server run.sh exits 0 after orphan recovery"
    else
        _record_fail "Server run.sh exits 0 after orphan recovery" "exit_code=$exit_code"
    fi
    local running
    running=$(run_on "server" \
        "docker inspect --format '{{.State.Running}}' consul_server 2>/dev/null || echo false")
    if [ "$running" = "true" ]; then
        _record_pass "consul_server running after recovery"
    else
        _record_fail "consul_server running after recovery" "running=$running"
    fi
done_test

describe "Dirty-A: leader elected after orphan recovery"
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
        _record_pass "Leader elected after orphan recovery (${elapsed}s)"
    else
        _record_fail "Leader elected after orphan recovery" "no leader"
    fi
done_test

describe "Dirty-A: full cluster forms after orphan recovery"
    if [ -f "$CONSUL_CLIENT_DIR/run.sh" ]; then
        docker_run_script "client" "$CONSUL_CLIENT_DIR" >/dev/null 2>&1
    else
        docker_compose_up "client" "$CONSUL_CLIENT_DIR" >/dev/null 2>&1
    fi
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
        _record_pass "Full cluster after orphan recovery (${elapsed}s)"
    else
        _record_fail "Full cluster after orphan recovery" "timed out"
    fi
done_test

# ===========================================================================
# Scenario B: Stale data directory
# ===========================================================================

describe "Dirty-B: setup — leave stale data directory"
    docker_kill_all $CONTAINERS_SERVER $CONTAINERS_CLIENT
    run_on "server" "mkdir -p ${CONSUL_DATA_DIR}/raft 2>/dev/null" >/dev/null 2>&1 || true
    run_on "server" "echo 'corrupt_data' > ${CONSUL_DATA_DIR}/raft/peers.json 2>/dev/null" >/dev/null 2>&1 || true
    run_on "server" "echo 'stale' > ${CONSUL_DATA_DIR}/stale_marker.txt 2>/dev/null" >/dev/null 2>&1 || true
    local has_stale
    has_stale=$(run_on "server" "test -f ${CONSUL_DATA_DIR}/raft/peers.json && echo YES || echo NO" 2>/dev/null)
    if [ "$has_stale" = "YES" ]; then
        _record_pass "Stale data directory prepared"
    else
        _record_fail "Stale data directory prepared" "could not create stale files"
    fi
done_test

describe "Dirty-B: deployment with stale data directory"
    local exit_code=0
    docker_run_script "server" "$CONSUL_SERVER_DIR" >/dev/null 2>&1 || exit_code=$?
    if [ "$exit_code" -eq 0 ]; then
        _record_pass "Server starts despite stale data dir (exit=0)"
    else
        _record_fail "Server starts despite stale data dir" "exit_code=$exit_code"
    fi
done_test

describe "Dirty-B: Consul responsive after stale data recovery"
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
        _record_pass "Consul responsive after stale data recovery (${elapsed}s)"
    else
        _record_fail "Consul responsive after stale data recovery" "port CLOSED"
    fi
done_test

describe "Dirty-B: leader elected after stale data recovery"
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
        _record_pass "Leader elected after stale data recovery (${elapsed}s)"
    else
        _record_fail "Leader elected after stale data recovery" "no leader"
    fi
done_test

# ===========================================================================
# Scenario C: ACL tokens persist
# ===========================================================================

describe "Dirty-C: setup — ACL state persists, containers removed"
    docker_kill_all $CONTAINERS_SERVER $CONTAINERS_CLIENT
    local count
    count=$(docker_container_count "server" "consul_server")
    assert_equals "0" "$count" "No consul_server after cleanup"
done_test

describe "Dirty-C: re-deploy with existing ACL state"
    local exit_code=0
    docker_run_script "server" "$CONSUL_SERVER_DIR" >/dev/null 2>&1 || exit_code=$?
    assert_equals "0" "$exit_code" "Server run.sh exits 0 with existing ACL state"
done_test

describe "Dirty-C: ACL tokens functional after dirty restart"
    local start_time elapsed is_open="CLOSED"
    start_time=$(date +%s)
    while true; do
        elapsed=$(( $(date +%s) - start_time ))
        [ "$elapsed" -ge "$TIMEOUT_CONSUL_READY" ] && break
        is_open=$(port_check "server" "127.0.0.1" "$CONSUL_HTTP_PORT")
        [ "$is_open" = "OPEN" ] && break
        sleep "$POLL_INTERVAL"
    done
    local status_m status_a
    status_m=$(http_status "server" "$(consul_url)/v1/acl/list" "X-Consul-Token: ${ACL_MASTER_TOKEN}")
    status_a=$(http_status "server" "$(consul_url)/v1/acl/list" "X-Consul-Token: ${ACL_AGENT_TOKEN}")
    if [ "$status_m" = "200" ]; then
        _record_pass "Master token works after dirty restart"
    else
        _record_fail "Master token works after dirty restart" "HTTP $status_m"
    fi
    if [ "$status_a" = "200" ]; then
        _record_pass "Agent token works after dirty restart"
    else
        _record_fail "Agent token works after dirty restart" "HTTP $status_a"
    fi
done_test

describe "Dirty-C: no duplicate ACL tokens"
    local tokens
    tokens=$(http_get "server" "$(consul_url)/v1/acl/list" "X-Consul-Token: ${ACL_MASTER_TOKEN}" 2>/dev/null || echo "[]")
    local agent_count
    agent_count=$(echo "$tokens" | jq "[.[] | select(.ID==\"$ACL_AGENT_TOKEN\")] | length" 2>/dev/null || echo "0")
    if [ "$agent_count" -le 1 ] 2>/dev/null; then
        _record_pass "Agent token not duplicated (count=$agent_count)"
    else
        _record_fail "Agent token not duplicated" "count=$agent_count"
    fi
done_test

# ===========================================================================
# Scenario D: Port conflict
# ===========================================================================

describe "Dirty-D: setup — create port conflict"
    docker_kill_all $CONTAINERS_SERVER $CONTAINERS_CLIENT
    docker_clean_data "$CONSUL_DATA_DIR"
    run_on "server" \
        "python3 -c 'import socket,time; s=socket.socket(); s.setsockopt(socket.SOL_SOCKET,socket.SO_REUSEADDR,1); s.bind((\"0.0.0.0\",${CONSUL_HTTP_PORT})); s.listen(1); time.sleep(120)' &" \
        >/dev/null 2>&1 || true
    sleep 2
    local is_open
    is_open=$(port_check "server" "127.0.0.1" "$CONSUL_HTTP_PORT")
    if [ "$is_open" = "OPEN" ]; then
        _record_pass "Port $CONSUL_HTTP_PORT is occupied (blocker active)"
    else
        _record_fail "Port $CONSUL_HTTP_PORT is occupied" "blocker may have failed"
    fi
done_test

describe "Dirty-D: deployment does NOT report success with port conflict"
    docker_compose_up "server" "$CONSUL_SERVER_DIR" >/dev/null 2>&1
    sleep 5
    local consul_status
    consul_status=$(run_on "server" \
        "curl -sf --max-time 2 -H 'X-Consul-Token: ${ACL_MASTER_TOKEN}' \
         '$(consul_url)/v1/status/leader' 2>/dev/null && echo CONSUL_OK || echo CONSUL_FAIL")
    if [ "$consul_status" = "CONSUL_FAIL" ]; then
        _record_pass "Port conflict correctly prevents Consul API"
    else
        _record_fail "Port conflict correctly prevents Consul API" \
            "Consul API responded — blocker may have failed"
    fi
done_test

describe "Dirty-D: cleanup and successful recovery"
    run_on "server" "pkill -f 'socket.*${CONSUL_HTTP_PORT}' 2>/dev/null; fuser -k ${CONSUL_HTTP_PORT}/tcp 2>/dev/null" \
        >/dev/null 2>&1 || true
    sleep 2
    docker_kill_all $CONTAINERS_SERVER $CONTAINERS_CLIENT
    docker_clean_data "$CONSUL_DATA_DIR"
    docker_run_script "server" "$CONSUL_SERVER_DIR" >/dev/null 2>&1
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
        _record_pass "Recovery after port conflict (${elapsed}s)"
    else
        _record_fail "Recovery after port conflict" "no leader after cleanup"
    fi
done_test

describe "Dirty-D: full cluster after port conflict recovery"
    if [ -f "$CONSUL_CLIENT_DIR/run.sh" ]; then
        docker_run_script "client" "$CONSUL_CLIENT_DIR" >/dev/null 2>&1
    else
        docker_compose_up "client" "$CONSUL_CLIENT_DIR" >/dev/null 2>&1
    fi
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
        _record_pass "Full cluster after port conflict recovery (${elapsed}s)"
    else
        _record_fail "Full cluster after port conflict recovery" "timed out"
    fi
done_test

# --- Final cleanup ---
describe "Cleanup: remove all test containers and data"
    docker_kill_all $CONTAINERS_SERVER $CONTAINERS_CLIENT
    docker_clean_data "$CONSUL_DATA_DIR"
    _record_pass "Test environment cleaned"
done_test

suite_end
