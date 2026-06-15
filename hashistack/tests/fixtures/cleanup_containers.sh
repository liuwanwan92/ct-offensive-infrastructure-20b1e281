#!/usr/bin/env bash
# ============================================================================
# cleanup_containers.sh — Force-remove all known containers and volumes
# ============================================================================
# Usage: bash fixtures/cleanup_containers.sh [part1_plain|part1_tls|all]
# ============================================================================

set -euo pipefail

TESTS_DIR="$(cd "$(dirname "$0")/.." && pwd)"
source "$TESTS_DIR/lib/remote.sh"
source "$TESTS_DIR/lib/docker_helpers.sh"
source "$TESTS_DIR/config/defaults.sh"

TARGET="${1:-all}"

case "$TARGET" in
    part1_plain)
        source "$TESTS_DIR/config/env.part1_plain"
        docker_kill_all $CONTAINERS_SERVER $CONTAINERS_CLIENT
        docker_clean_data "$CONSUL_DATA_DIR"
        echo "Cleaned Part 1 plain containers and data"
        ;;
    part1_tls)
        source "$TESTS_DIR/config/env.part1_tls"
        docker_kill_all $CONTAINERS_SERVER $CONTAINERS_CLIENT
        docker_clean_data "$CONSUL_DATA_DIR"
        echo "Cleaned Part 1 TLS containers and data"
        ;;
    all)
        source "$TESTS_DIR/config/env.part1_plain"
        docker_kill_all $CONTAINERS_SERVER $CONTAINERS_CLIENT
        docker_clean_data "$CONSUL_DATA_DIR"
        source "$TESTS_DIR/config/env.part1_tls"
        docker_kill_all $CONTAINERS_SERVER $CONTAINERS_CLIENT
        docker_clean_data "$CONSUL_DATA_DIR"
        echo "Cleaned all containers and data"
        ;;
    *)
        echo "Usage: $0 [part1_plain|part1_tls|all]"
        exit 1
        ;;
esac
