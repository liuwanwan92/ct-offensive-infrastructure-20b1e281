#!/usr/bin/env bash
# ============================================================================
# consul_checks.sh — Consul-specific verification functions
# ============================================================================
# Prerequisites: source framework.sh, remote.sh, defaults.sh
# ============================================================================

# --- Process / Port Level ---

consul_is_listening() {
    local target="${1:-server}" port="${2:-$CONSUL_HTTP_PORT}"
    local result
    result=$(port_check "$target" "127.0.0.1" "$port")
    if [ "$result" = "OPEN" ]; then
        _record_pass "Consul listening on port $port ($target)"
    else
        _record_fail "Consul listening on port $port ($target)" "port is CLOSED"
    fi
}

consul_process_running() {
    local target="${1:-server}" container="${2:-consul_server}"
    local status
    status=$(run_on "$target" "docker inspect --format '{{.State.Running}}' $container 2>/dev/null || echo false")
    if [ "$status" = "true" ]; then
        _record_pass "Consul process running ($container on $target)"
    else
        _record_fail "Consul process running ($container on $target)" "container not running (status=$status)"
    fi
}

# --- Agent / Member Level ---

consul_has_leader() {
    local target="${1:-server}"
    local leader
    leader=$(http_get "$target" "$(consul_url)/v1/status/leader" "X-Consul-Token: ${ACL_MASTER_TOKEN}" 2>/dev/null || echo "")
    if [ -n "$leader" ] && [ "$leader" != '""' ] && [ "$leader" != "null" ]; then
        _record_pass "Consul has an elected leader ($leader)"
    else
        _record_fail "Consul has an elected leader" "leader response empty or null"
    fi
}

consul_member_count() {
    local target="${1:-server}" expected="${2:-2}"
    local result
    result=$(http_get "$target" "$(consul_url)/v1/agent/members" "X-Consul-Token: ${ACL_MASTER_TOKEN}" 2>/dev/null || echo "[]")
    local actual
    actual=$(echo "$result" | jq 'length' 2>/dev/null || echo "0")
    if [ "$actual" -eq "$expected" ] 2>/dev/null; then
        _record_pass "Consul cluster has $expected members"
    else
        _record_fail "Consul cluster has $expected members" "actual=$actual"
    fi
}

consul_member_list_contains_ip() {
    local target="${1:-server}" ip="$2"
    local result
    result=$(http_get "$target" "$(consul_url)/v1/agent/members" "X-Consul-Token: ${ACL_MASTER_TOKEN}" 2>/dev/null || echo "[]")
    if echo "$result" | grep -qF "$ip" 2>/dev/null; then
        _record_pass "IP $ip found in member list"
    else
        _record_fail "IP $ip found in member list" "IP not found in response"
    fi
}

consul_peers_count() {
    local target="${1:-server}" expected="${2:-1}"
    local result
    result=$(http_get "$target" "$(consul_url)/v1/status/peers" "X-Consul-Token: ${ACL_MASTER_TOKEN}" 2>/dev/null || echo "[]")
    local actual
    actual=$(echo "$result" | jq 'length' 2>/dev/null || echo "0")
    if [ "$actual" -eq "$expected" ] 2>/dev/null; then
        _record_pass "Consul has $expected Raft peer(s)"
    else
        _record_fail "Consul has $expected Raft peer(s)" "actual=$actual"
    fi
}

# --- Service Catalog ---

consul_service_registered() {
    local target="${1:-server}" service_name="$2"
    local result
    result=$(http_get "$target" "$(consul_url)/v1/catalog/service/${service_name}" "X-Consul-Token: ${ACL_MASTER_TOKEN}" 2>/dev/null || echo "[]")
    local count
    count=$(echo "$result" | jq 'length' 2>/dev/null || echo "0")
    if [ "$count" -gt 0 ] 2>/dev/null; then
        _record_pass "Service '$service_name' registered in catalog (count=$count)"
    else
        _record_fail "Service '$service_name' registered in catalog" "not found (count=$count)"
    fi
}

consul_service_has_healthy_instances() {
    local target="${1:-server}" service_name="$2"
    local result
    result=$(http_get "$target" "$(consul_url)/v1/health/service/${service_name}?passing" "X-Consul-Token: ${ACL_MASTER_TOKEN}" 2>/dev/null || echo "[]")
    local count
    count=$(echo "$result" | jq 'length' 2>/dev/null || echo "0")
    if [ "$count" -gt 0 ] 2>/dev/null; then
        _record_pass "Service '$service_name' has $count healthy instance(s)"
    else
        _record_fail "Service '$service_name' has healthy instances" "no passing instances"
    fi
}

# --- Health Checks ---

consul_node_health() {
    local target="${1:-server}" node_name="$2"
    local result
    result=$(http_get "$target" "$(consul_url)/v1/health/node/${node_name}" "X-Consul-Token: ${ACL_MASTER_TOKEN}" 2>/dev/null || echo "[]")
    if [ "$result" != "[]" ] && [ -n "$result" ]; then
        _record_pass "Node '$node_name' has health check entries"
    else
        _record_fail "Node '$node_name' has health check entries" "empty or failed"
    fi
}

consul_serf_health_passing() {
    local target="${1:-server}" node_name="$2"
    local result
    result=$(http_get "$target" "$(consul_url)/v1/health/node/${node_name}" "X-Consul-Token: ${ACL_MASTER_TOKEN}" 2>/dev/null || echo "[]")
    local serf_status
    serf_status=$(echo "$result" | jq -r '[.[] | select(.CheckID=="serfHealth")] | .[0].Status // "unknown"' 2>/dev/null || echo "unknown")
    if [ "$serf_status" = "passing" ]; then
        _record_pass "Node '$node_name' serfHealth is passing"
    else
        _record_fail "Node '$node_name' serfHealth is passing" "status=$serf_status"
    fi
}

# --- ACL Tokens ---

consul_acl_token_valid() {
    local target="${1:-server}" token="$2" token_name="$3"
    local status
    status=$(http_status "$target" "$(consul_url)/v1/acl/list" "X-Consul-Token: $token")
    if [ "$status" = "200" ]; then
        _record_pass "ACL token '$token_name' is valid (HTTP $status)"
    else
        _record_fail "ACL token '$token_name' is valid" "HTTP $status"
    fi
}

consul_acl_deny_anonymous_write() {
    local target="${1:-server}"
    local status
    status=$(run_on "$target" \
        "curl -s -o /dev/null -w '%{http_code}' --max-time $TIMEOUT_HTTP_CHECK \
         -X PUT -d '{\"Name\":\"test-should-fail\"}' \
         '$(consul_url)/v1/acl/create' 2>/dev/null || echo '000'")
    status=$(echo "$status" | tr -d "'\"")
    if [ "$status" = "403" ] || [ "$status" = "401" ]; then
        _record_pass "Anonymous ACL write correctly denied (HTTP $status)"
    else
        _record_fail "Anonymous ACL write correctly denied" "HTTP $status (expected 403/401)"
    fi
}

consul_acl_token_count() {
    local target="${1:-server}" token_id="$2" expected_count="$3" token_name="$4"
    local result
    result=$(http_get "$target" "$(consul_url)/v1/acl/list" "X-Consul-Token: ${ACL_MASTER_TOKEN}" 2>/dev/null || echo "[]")
    local actual
    actual=$(echo "$result" | jq "[.[] | select(.ID==\"$token_id\")] | length" 2>/dev/null || echo "0")
    if [ "$actual" -eq "$expected_count" ] 2>/dev/null; then
        _record_pass "Token '$token_name' exists exactly $expected_count time(s)"
    else
        _record_fail "Token '$token_name' exists exactly $expected_count time(s)" "actual=$actual"
    fi
}

# --- DNS Resolution ---

consul_dns_resolves() {
    local target="${1:-server}" query="$2" expected_ip="$3"
    local port="${CONSUL_DNS_PORT:-8600}"
    local result
    result=$(run_on "$target" "dig +short @127.0.0.1 -p $port $query 2>/dev/null || echo ''")
    if echo "$result" | grep -qF "$expected_ip" 2>/dev/null; then
        _record_pass "DNS '$query' resolves to $expected_ip"
    else
        _record_fail "DNS '$query' resolves to $expected_ip" "got: $(echo "$result" | head -c 100)"
    fi
}

consul_dns_service_resolves() {
    local target="${1:-server}" service="$2"
    local port="${CONSUL_DNS_PORT:-8600}"
    local result
    result=$(run_on "$target" "dig +short @127.0.0.1 -p $port ${service}.service.consul ANY 2>/dev/null || echo ''")
    if [ -n "$result" ] && [ "$result" != "" ]; then
        _record_pass "DNS resolves ${service}.service.consul"
    else
        _record_fail "DNS resolves ${service}.service.consul" "no records returned"
    fi
}

# --- Gossip Encryption ---

consul_gossip_encryption_active() {
    local target="${1:-server}"
    local result
    result=$(http_get "$target" "$(consul_url)/v1/agent/self" "X-Consul-Token: ${ACL_MASTER_TOKEN}" 2>/dev/null || echo "{}")
    local gossip_enabled
    gossip_enabled=$(echo "$result" | jq -r '.DebugConfig.GossipEncryptionEnabled // .Config.GossipEncryption // "unknown"' 2>/dev/null || echo "unknown")
    if [ "$gossip_enabled" = "true" ]; then
        _record_pass "Gossip encryption is enabled"
    else
        _record_fail "Gossip encryption is enabled" "GossipEncryption=$gossip_enabled"
    fi
}
