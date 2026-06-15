# HashiStack Regression Test Suite

Automated shell-based regression tests for the [Offensive Infrastructure](https://www.marcolancini.it/offensive-infrastructure/) HashiStack deployments.

## What This Tests

Beyond "is the process running?", this suite verifies:

- **Cluster formation**: Consul members joined, leader elected, Raft peers correct
- **ACL tokens**: Master, agent, and registrator tokens valid; anonymous write denied
- **Service catalog**: Services registered with correct health status
- **DNS resolution**: dnsmasq forwarding `.consul` queries correctly
- **TLS correctness**: Certificate validity, CA chain, no plaintext fallback, port config
- **Idempotency**: Re-running deployment scripts does not corrupt state or duplicate tokens
- **Dirty state recovery**: Orphaned containers, stale data, port conflicts handled gracefully

## Quick Start

```bash
cd hashistack/tests
make test-all
# Or directly:
bash run_tests.sh
```

## Test Suites

| Suite | Description | Key Checks |
|-------|-------------|------------|
| `00_plain_deploy` | Fresh plain Consul deployment | Container running, leader elected, cluster joined (2 members), ACL tokens valid, DNS resolves |
| `01_tls_deploy` | Fresh TLS Consul deployment | TLS handshake on correct port, cert validity, CA chain, plaintext disabled, encrypted join |
| `02_idempotent_rerun` | Re-run without state corruption | No duplicate containers, ACL tokens not duplicated, cluster re-forms, services re-register |
| `03_dirty_state_recovery` | Recover from dirty/corrupt state | Orphaned containers recovered, stale data handled, port conflicts detected, full recovery |

## Running Individual Suites

```bash
make test-plain          # or: bash run_tests.sh 00
make test-tls            # or: bash run_tests.sh 01_tls
make test-idempotent     # or: bash run_tests.sh 02
make test-dirty          # or: bash run_tests.sh 03
```

## Execution Modes

| Mode | Description | Use Case |
|------|-------------|----------|
| `local` | Commands run directly on this machine | Docker-based deployments (Part 1) |
| `ssh` | Commands run via SSH to remote hosts | Vagrant VMs (Part 2) or remote servers |
| `vagrant` | Commands run via `vagrant ssh` | Vagrant VMs with automatic SSH config |

```bash
make test-vagrant                    # All suites via Vagrant
bash run_tests.sh "" ssh             # All suites via SSH
```

## Configuration

Environment configs in `config/`:

| File | Description |
|------|-------------|
| `defaults.sh` | Shared timeouts, polling intervals, ACL tokens |
| `env.part1_plain` | Part 1 plain Consul: IPs, ports, paths |
| `env.part1_tls` | Part 1 TLS Consul: IPs, ports, certificate paths |
| `env.part2_hashistack` | Part 2 Vagrant: VM IPs, all service ports |

Override via environment variables:
```bash
export CONSUL_SERVER_IP="192.168.1.100"
export TIMEOUT_CLUSTER_JOIN=120
bash run_tests.sh
```

## Diagnostic Output

On failure, diagnostics are automatically saved to `reports/`:
- Container status (`docker ps -a`)
- Consul server/client logs (last 50 lines)
- Consul members, leader, and agent self API responses
- Port scan (8500, 8501, 8600, 8200, 4646, 4647, 80, 8081)
- dnsmasq status, Consul data directory, network interfaces

## Fixture Scripts

```bash
bash fixtures/cleanup_containers.sh all     # Force-clean all containers and data
bash fixtures/seed_dirty_state.sh orphan    # Create orphaned container
bash fixtures/seed_dirty_state.sh stale_data # Leave stale data directory
bash fixtures/seed_dirty_state.sh port_block # Block Consul port
```

## Known Issues Detected

1. **TLS port swap** (`consul_setup_tls/.../local.json`): `"ports": {"http": 8501, "https": 8500}` puts plaintext on 8501 and TLS on 8500. The `01_tls_deploy` suite catches this.

2. **No cluster-join verification**: `run.sh` scripts exit after ACL token creation without verifying the client joined. The `00_plain_deploy` suite checks member count.

3. **Silent ACL token failure**: `run.sh` has no `set -e`, so ACL create errors on re-run are silently ignored. The `02_idempotent_rerun` suite validates tokens are valid and not duplicated.

## Directory Structure

```
hashistack/tests/
├── run_tests.sh              # Main orchestrator
├── Makefile                  # Convenience targets
├── README.md                 # This file
├── lib/
│   ├── framework.sh          # Test framework (assertions, reporting)
│   ├── remote.sh             # Local/SSH/Vagrant execution layer
│   ├── consul_checks.sh      # Consul verification functions
│   ├── vault_checks.sh       # Vault verification functions
│   ├── nomad_checks.sh       # Nomad verification functions
│   ├── traefik_checks.sh     # Traefik verification functions
│   ├── diagnostics.sh        # Failure diagnostic collection
│   └── docker_helpers.sh     # Container lifecycle helpers
├── config/
│   ├── defaults.sh           # Shared timeouts and constants
│   ├── env.part1_plain       # Part 1 plain config
│   ├── env.part1_tls         # Part 1 TLS config
│   └── env.part2_hashistack  # Part 2 Vagrant config
├── suites/
│   ├── 00_plain_deploy.sh    # Fresh plain deployment
│   ├── 01_tls_deploy.sh      # Fresh TLS deployment
│   ├── 02_idempotent_rerun.sh # Re-run idempotency
│   └── 03_dirty_state_recovery.sh # Dirty state recovery
├── fixtures/
│   ├── cleanup_containers.sh # Force cleanup
│   └── seed_dirty_state.sh   # Inject dirty states
└── reports/                  # Test reports (gitignored)
```

## Requirements

- Bash 4+
- `jq` (JSON parsing)
- `curl` (HTTP checks)
- `openssl` (TLS certificate checks)
- `dig` (DNS checks, from `dnsutils`)
- `docker` and `docker-compose` (container management)
- SSH client (for remote execution modes)
