# shellcheck shell=bash
# =============================================================================
# lib/ssh.sh - optional best-effort remote diagnostics.
#
# When a check fails and SSH_USER is configured, the suite SSHes to a node to
# capture docker / data-dir state for the diagnostics block. Entirely optional:
# with SSH_USER empty (the default) every function is a quiet no-op.
#
# Depends on lib/common.sh being sourced first.
# =============================================================================

ssh_enabled() { [ -n "${SSH_USER:-}" ]; }

ssh_exec() {
    # ssh_exec <host> <single-remote-command-string>
    local host="$1"; shift
    ssh_enabled || return 0
    have_cmd ssh || { log_warn "SSH diagnostics requested but 'ssh' not found"; return 0; }
    # shellcheck disable=SC2206  # SSH_OPTS is intentionally word-split into flags
    local opts=( ${SSH_OPTS:-} )
    local key=()
    [ -n "${SSH_KEY:-}" ] && key=( -i "$SSH_KEY" )
    local cmd=( ssh )
    [ "${#opts[@]}" -gt 0 ] && cmd+=( "${opts[@]}" )
    [ "${#key[@]}" -gt 0 ] && cmd+=( "${key[@]}" )
    # shellcheck disable=SC2029  # remote command is a fixed literal; client-side expansion is intended
    cmd+=( "${SSH_USER}@${host}" "$@" )
    "${cmd[@]}" 2>/dev/null
}

diag_remote_state() {
    # Print docker containers, the persistent data dir, node-id, and raft state.
    # The data dir is the host bind-mount from the compose files (/docker/data/consul).
    local host="$1"
    ssh_exec "$host" '
        echo "docker containers:";
        docker ps --format "  {{.Names}}\t{{.Status}}" 2>/dev/null || echo "  (docker unavailable)";
        echo "data-dir /docker/data/consul:";
        ls -la /docker/data/consul 2>/dev/null | sed "s/^/  /" || echo "  (absent)";
        echo "node-id:";
        cat /docker/data/consul/node-id 2>/dev/null | sed "s/^/  /" || echo "  (none)";
        echo "raft:";
        ls /docker/data/consul/raft 2>/dev/null | sed "s/^/  /" || echo "  (none)"
    '
}
