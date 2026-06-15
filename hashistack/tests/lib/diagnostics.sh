#!/usr/bin/env bash
# ============================================================================
# diagnostics.sh — Automatic diagnostic data collection on test failure
# ============================================================================
# Prerequisites: source framework.sh, remote.sh, defaults.sh
# ============================================================================

collect_diagnostics() {
    local test_name="${1:-unknown_test}"
    local safe_name
    safe_name=$(echo "$test_name" | tr ' ' '_' | tr -cd '[:alnum:]_-')
    local report_dir="${REPORT_DIR:-.}"
    local diag_file="${report_dir}/diag_${safe_name}_$(date +%s).txt"

    mkdir -p "$report_dir"

    {
        echo "========================================================================"
        echo " DIAGNOSTIC DUMP: $test_name"
        echo " Timestamp: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
        echo " Target: ${TEST_TARGET:-unknown}"
        echo " Exec Mode: ${EXEC_MODE:-local}"
        echo "========================================================================"
        echo ""

        echo "--- [1] Container Status (server) ---"
        run_on "server" "docker ps -a --format 'table {{.Names}}\t{{.Status}}\t{{.Ports}}'" 2>/dev/null \
            || echo "(docker ps failed on server)"
        echo ""

        echo "--- [1b] Container Status (client) ---"
        run_on "client" "docker ps -a --format 'table {{.Names}}\t{{.Status}}\t{{.Ports}}'" 2>/dev/null \
            || echo "(docker ps failed on client)"
        echo ""

        echo "--- [2] Consul Server Logs (last 50 lines) ---"
        run_on "server" "docker logs --tail 50 consul_server 2>&1" 2>/dev/null \
            || echo "(no consul_server logs available)"
        echo ""

        echo "--- [3] Consul Client Logs (last 50 lines) ---"
        run_on "client" "docker logs --tail 50 consul_client 2>&1" 2>/dev/null \
            || echo "(no consul_client logs available)"
        echo ""

        echo "--- [4] Consul Members ---"
        http_get "server" "$(consul_url)/v1/agent/members" "X-Consul-Token: ${ACL_MASTER_TOKEN}" 2>/dev/null \
            || echo "(members query failed)"
        echo ""

        echo "--- [5] Consul Leader ---"
        http_get "server" "$(consul_url)/v1/status/leader" "X-Consul-Token: ${ACL_MASTER_TOKEN}" 2>/dev/null \
            || echo "(leader query failed)"
        echo ""

        echo "--- [6] Consul Agent Self ---"
        http_get "server" "$(consul_url)/v1/agent/self" "X-Consul-Token: ${ACL_MASTER_TOKEN}" 2>/dev/null \
            || echo "(self query failed)"
        echo ""

        echo "--- [7] Port Scan (server) ---"
        for port in 8500 8501 8600 8200 4646 4647 80 8081 8300 8301 8302; do
            local status
            status=$(port_check "server" "127.0.0.1" "$port" 2)
            printf "  Port %-5d: %s\n" "$port" "$status"
        done
        echo ""

        echo "--- [8] dnsmasq Status ---"
        run_on "server" "systemctl status dnsmasq 2>/dev/null || service dnsmasq status 2>/dev/null || echo 'dnsmasq not found'" 2>/dev/null
        echo ""

        echo "--- [9] Consul Data Directory ---"
        run_on "server" "ls -la ${CONSUL_DATA_DIR}/ 2>/dev/null && du -sh ${CONSUL_DATA_DIR}/ 2>/dev/null || echo 'data dir not found'" 2>/dev/null
        echo ""

        echo "--- [10] Network Interfaces (server) ---"
        run_on "server" "ip -4 addr show 2>/dev/null || ifconfig 2>/dev/null" 2>/dev/null \
            || echo "(network info unavailable)"
        echo ""

        echo "--- [11] Docker Networks ---"
        run_on "server" "docker network ls 2>/dev/null" 2>/dev/null || echo "(docker network ls failed)"
        echo ""

        # Part 2 specific diagnostics
        if [ "${TEST_TARGET:-}" = "part2_hashistack" ]; then
            echo "--- [12] Vault Seal Status ---"
            http_get "server" "http://127.0.0.1:${VAULT_PORT:-8200}/v1/sys/seal-status" 2>/dev/null || echo "(vault query failed)"
            echo ""
            echo "--- [13] Nomad Agent Members ---"
            http_get "server" "http://127.0.0.1:${NOMAD_HTTP_PORT:-4646}/v1/agent/members" 2>/dev/null || echo "(nomad query failed)"
            echo ""
            echo "--- [14] Nomad Node Status ---"
            http_get "server" "http://127.0.0.1:${NOMAD_HTTP_PORT:-4646}/v1/nodes" 2>/dev/null || echo "(nomad nodes query failed)"
            echo ""
            echo "--- [15] Systemd Service Status ---"
            for svc in consul vault nomad traefik dnsmasq; do
                echo "  -- $svc --"
                run_on "server" "systemctl status $svc --no-pager 2>/dev/null || echo '$svc: not found'" 2>/dev/null
            done
            echo ""
            echo "--- [16] Journalctl (last 30 lines per service) ---"
            for svc in consul vault nomad traefik; do
                echo "  -- $svc --"
                run_on "server" "journalctl -u $svc --no-pager -n 30 2>/dev/null || echo 'no journal for $svc'" 2>/dev/null
            done
            echo ""
        fi

        echo "--- [17] Registrator Logs (server, last 30 lines) ---"
        run_on "server" "docker logs --tail 30 registrator 2>&1" 2>/dev/null || echo "(no registrator logs)"
        echo ""

        echo "========================================================================"
        echo " END DIAGNOSTIC DUMP"
        echo "========================================================================"

    } > "$diag_file" 2>&1

    printf "  ${_FW_YELLOW}DIAG${_FW_NC} Diagnostics written to: %s\n" "$diag_file"
}

collect_quick_snapshot() {
    local label="${1:-snapshot}"
    local report_dir="${REPORT_DIR:-.}"
    local snap_file="${report_dir}/snap_${label}_$(date +%s).txt"
    mkdir -p "$report_dir"
    {
        echo "--- Quick Snapshot: $label at $(date -u +%Y-%m-%dT%H:%M:%SZ) ---"
        echo "Leader: $(http_get "server" "$(consul_url)/v1/status/leader" "X-Consul-Token: ${ACL_MASTER_TOKEN}" 2>/dev/null || echo 'FAILED')"
        echo "Members: $(http_get "server" "$(consul_url)/v1/agent/members" "X-Consul-Token: ${ACL_MASTER_TOKEN}" 2>/dev/null | jq 'length' 2>/dev/null || echo 'FAILED')"
        echo "Containers (server): $(run_on "server" "docker ps --format '{{.Names}}'" 2>/dev/null | tr '\n' ' ' || echo 'FAILED')"
        echo "Containers (client): $(run_on "client" "docker ps --format '{{.Names}}'" 2>/dev/null | tr '\n' ' ' || echo 'FAILED')"
    } > "$snap_file" 2>&1
    printf "  ${_FW_CYAN}SNAP${_FW_NC} Snapshot: %s\n" "$snap_file"
}
