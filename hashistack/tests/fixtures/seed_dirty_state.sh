#!/usr/bin/env bash
# ============================================================================
# seed_dirty_state.sh — Inject known-bad state for testing recovery
# ============================================================================
# Usage:
#   bash fixtures/seed_dirty_state.sh orphan
#   bash fixtures/seed_dirty_state.sh stale_data
#   bash fixtures/seed_dirty_state.sh port_block
#   bash fixtures/seed_dirty_state.sh all
# ============================================================================

set -euo pipefail

TESTS_DIR="$(cd "$(dirname "$0")/.." && pwd)"
source "$TESTS_DIR/lib/remote.sh"
source "$TESTS_DIR/lib/docker_helpers.sh"
source "$TESTS_DIR/config/defaults.sh"
source "$TESTS_DIR/config/env.part1_plain"

ACTION="${1:-all}"

seed_orphan() {
    echo "=== Seeding orphaned containers ==="
    docker_kill_all $CONTAINERS_SERVER $CONTAINERS_CLIENT
    docker_clean_data "$CONSUL_DATA_DIR"
    docker_compose_up "server" "$CONSUL_SERVER_DIR"
    sleep 3
    run_on "server" "docker kill consul_server 2>/dev/null" || true
    echo "Orphaned container created: consul_server is stopped but exists"
}

seed_stale_data() {
    echo "=== Seeding stale data directory ==="
    docker_kill_all $CONTAINERS_SERVER $CONTAINERS_CLIENT
    run_on "server" "mkdir -p ${CONSUL_DATA_DIR}/raft" || true
    run_on "server" "echo 'corrupt_data_placeholder' > ${CONSUL_DATA_DIR}/raft/peers.json" || true
    run_on "server" "echo 'stale_marker_$(date +%s)' > ${CONSUL_DATA_DIR}/stale_marker.txt" || true
    echo "Stale data directory seeded at: $CONSUL_DATA_DIR"
}

seed_port_block() {
    echo "=== Blocking Consul port $CONSUL_HTTP_PORT ==="
    docker_kill_all $CONTAINERS_SERVER $CONTAINERS_CLIENT
    run_on "server" \
        "python3 -c 'import socket,time; s=socket.socket(); s.setsockopt(socket.SOL_SOCKET,socket.SO_REUSEADDR,1); s.bind((\"0.0.0.0\",${CONSUL_HTTP_PORT})); s.listen(1); time.sleep(300)' &" \
        2>/dev/null || true
    sleep 2
    local is_open
    is_open=$(port_check "server" "127.0.0.1" "$CONSUL_HTTP_PORT")
    if [ "$is_open" = "OPEN" ]; then
        echo "Port $CONSUL_HTTP_PORT is now blocked"
    else
        echo "WARNING: Port blocking may have failed"
    fi
}

case "$ACTION" in
    orphan)      seed_orphan ;;
    stale_data)  seed_stale_data ;;
    port_block)  seed_port_block ;;
    all)
        seed_orphan
        echo ""
        echo "Note: 'all' applies orphan scenario (others conflict)"
        ;;
    *)
        echo "Usage: $0 [orphan|stale_data|port_block|all]"
        exit 1
        ;;
esac
