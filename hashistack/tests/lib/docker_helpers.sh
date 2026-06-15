#!/usr/bin/env bash
# ============================================================================
# docker_helpers.sh — Container lifecycle management for test setup/teardown
# ============================================================================
# Prerequisites: source remote.sh
# ============================================================================

docker_kill_all() {
    local containers="$*"
    local targets=("server")
    if [ "${CONSUL_CLIENT_IP:-}" != "${CONSUL_SERVER_IP:-}" ] && [ -n "${CONSUL_CLIENT_IP:-}" ]; then
        targets+=("client")
    fi
    for target in "${targets[@]}"; do
        for c in $containers; do
            run_on "$target" "docker stop $c 2>/dev/null; docker rm -f $c 2>/dev/null" >/dev/null 2>&1 || true
        done
    done
}

docker_kill_on() {
    local target="$1"; shift
    local containers="$*"
    for c in $containers; do
        run_on "$target" "docker stop $c 2>/dev/null; docker rm -f $c 2>/dev/null" >/dev/null 2>&1 || true
    done
}

docker_clean_data() {
    local data_dir="${1:-$CONSUL_DATA_DIR}"
    local targets=("server")
    if [ "${CONSUL_CLIENT_IP:-}" != "${CONSUL_SERVER_IP:-}" ] && [ -n "${CONSUL_CLIENT_IP:-}" ]; then
        targets+=("client")
    fi
    for target in "${targets[@]}"; do
        run_on "$target" "rm -rf ${data_dir:?}/* 2>/dev/null" >/dev/null 2>&1 || true
    done
}

docker_clean_volumes() {
    local target="${1:-server}" volumes="$2"
    for v in $volumes; do
        run_on "$target" "docker volume rm $v 2>/dev/null" >/dev/null 2>&1 || true
    done
}

docker_wait_running() {
    local target="$1" container="$2" timeout="${3:-$TIMEOUT_CONTAINER_START}"
    local start_time elapsed
    start_time=$(date +%s)
    while true; do
        elapsed=$(( $(date +%s) - start_time ))
        [ "$elapsed" -ge "$timeout" ] && return 1
        local running
        running=$(run_on "$target" "docker inspect --format '{{.State.Running}}' $container 2>/dev/null || echo false")
        [ "$running" = "true" ] && return 0
        sleep 1
    done
}

docker_is_running() {
    local target="$1" container="$2"
    local running
    running=$(run_on "$target" "docker inspect --format '{{.State.Running}}' $container 2>/dev/null || echo false")
    [ "$running" = "true" ]
}

docker_container_count() {
    local target="$1" name_filter="$2"
    local count
    count=$(run_on "$target" "docker ps --filter name=$name_filter --format '{{.Names}}' 2>/dev/null | wc -l")
    echo "$count" | tr -d '[:space:]'
}

docker_compose_up() {
    local target="$1" compose_dir="$2"
    run_on "$target" "cd '$compose_dir' && docker-compose up -d 2>&1"
}

docker_compose_down() {
    local target="$1" compose_dir="$2"
    run_on "$target" "cd '$compose_dir' && docker-compose down 2>&1"
}

docker_run_script() {
    local target="$1" script_dir="$2"
    run_on "$target" "cd '$script_dir' && bash run.sh 2>&1"
}

docker_logs() {
    local target="$1" container="$2" lines="${3:-30}"
    run_on "$target" "docker logs --tail $lines $container 2>&1" 2>/dev/null || echo "(no logs)"
}

docker_exit_code() {
    local target="$1" container="$2"
    run_on "$target" "docker inspect --format '{{.State.ExitCode}}' $container 2>/dev/null || echo '-1'"
}
