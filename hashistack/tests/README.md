# HashiStack regression validation suite

Read-only, pure-bash validation for the `part_1_consul` and `part_2_hashistack`
deployments in this repo. It answers one question the bare deploy can't: **is the
stack actually usable**, not merely "did a container start / is a port open".

## Why this exists

- **Plain and TLS expose Consul differently.** `consul_setup` serves the HTTP API
  on `8500`; `consul_setup_tls` moves HTTP to `8501` and makes `8500` **HTTPS with
  `verify_incoming=true`** (mutual TLS). So a naive `nc 8500` / `curl http://host:8500`
  "succeeds" at the TCP level against the TLS stack while the real API has moved and
  demands a client cert -- a textbook **false-positive health check**. Every check
  here is mode-aware and runs at the application layer.
- **Dirty state on re-run.** The Consul data dir (`/docker/data/consul`) is a host
  bind-mount that persists across `docker-compose down`; leftovers from a failed run
  skew the next one. The idempotency scenario watches for this.
- **Failures gave no signal.** Instead of a bare `1`, every run ends with a
  **classified exit code** plus a diagnostics block.

The suite **detects and flags** existing deploy bugs (e.g. the TLS *client*
`local.json` is missing the `cert_file`/`verify_*` block the server requires) but
never modifies the deployment.

## Layout

```
tests/
  README.md                 # this file
  config.env.example        # copy to config.env (gitignored) to override defaults
  lib/
    common.sh               # logging, HTTP wrapper, JSON/member parsing, exit-code taxonomy
    consul.sh               # mode-aware endpoint resolution + Consul application checks
    ssh.sh                  # optional remote diagnostics (docker ps / data-dir / raft)
  validate_consul.sh        # black-box part_1 validator (--mode plain|tls)
  validate_hashistack.sh    # black-box part_2 validator (Consul/Vault/Nomad/Traefik)
  scenarios/
    scenario_plain.sh       # deploy plain Consul, then validate
    scenario_tls.sh         # deploy TLS Consul, then validate (mutual-TLS + FP guard)
    scenario_idempotency.sh # deploy twice; assert single leader, no orphan/dirty state
    scenario_retry.sh       # inject a break, re-run, assert heal or precise diagnosis
  run_all.sh                # orchestrator: aggregate one classified verdict
  selftest.sh               # pure-logic tests against fixtures/ (no infra; CI gate)
  fixtures/                 # canned API responses for selftest
```

Three layers, increasing infrastructure requirements:

1. **`lib/` + `selftest.sh`** -- pure logic. No cluster, no docker, no network.
2. **validators** (`validate_consul.sh`, `validate_hashistack.sh`) -- black-box,
   read-only; need only network reach (and, for TLS, the client certs).
3. **scenarios + `run_all.sh`** -- drive the existing `run.sh`/Vagrant deploy; run on
   a host with docker/vagrant.

## Quick start

```sh
# 1. Pure-logic gate -- runs anywhere, needs nothing:
bash selftest.sh

# 2. Validate an already-deployed Consul (black-box):
bash validate_consul.sh --mode plain --host <ip> --expect-nodes 2
bash validate_consul.sh --mode tls   --host <ip> --expect-nodes 2 --cert-dir <ssl-dir>

# 3. Validate the part_2 HashiStack (read-only; derives IPs from the inventory):
bash validate_hashistack.sh                # sealed Vault -> WARN
bash validate_hashistack.sh --strict-vault # sealed Vault -> FAIL

# 4. Everything, aggregated:
bash run_all.sh --selftest-only            # CI-friendly: just the logic gate
bash run_all.sh --validate-only            # validate live stacks, don't deploy
bash run_all.sh --full                     # also run idempotency + retry (drives deploys)
```

`validate_consul.sh --help` / `validate_hashistack.sh --help` / `run_all.sh --help`
print full flag lists.

## Exit-code taxonomy

Every entry script exits with a classified code (from `lib/common.sh`) so automation
can branch on the *kind* of failure. When several checks fail, the most-specific
(highest-priority) code wins.

| Code | Name                   | Meaning |
| ---- | ---------------------- | ------- |
| 0    | `OK`                   | all checks passed |
| 1    | `FAIL`                 | generic / unclassified failure |
| 10   | `PARTIAL_JOIN`         | leader exists but fewer members alive than expected |
| 11   | `STILL_STARTING`       | no leader yet / cluster still converging |
| 12   | `DIRTY_STATE`          | leftover containers / data from a previous run |
| 13   | `TLS_MISCONFIG`        | false-positive guard tripped / mutual TLS not enforced |
| 14   | `UNREACHABLE`          | host/port not reachable at all |
| 15   | `ACL_NOT_BOOTSTRAPPED` | token rejected (ACL system not bootstrapped) |

## Configuration

Defaults are auto-derived from the deployment so the suite never drifts:
ports / `verify_incoming` from each stack's `config/local.json`, node IPs from
`part_2_hashistack/playbooks/inventory/hosts`, ACL token from `consul_setup*/.env`.

To override, copy the example and edit:

```sh
cp config.env.example config.env   # config.env is gitignored
```

Notable knobs: `PART1_SERVER_HOST` / `PART1_CLIENT_HOST`, `PART1_EXPECT_NODES`,
`PART1_CONSUL_TOKEN`, port overrides, `PART2_STRICT_VAULT`, `WAIT_SECONDS`/`RETRIES`,
and `SSH_USER`/`SSH_KEY` to enable remote diagnostics on failure.

## Dependencies

- **Required:** `bash`, `curl`. `openssl` is required only for the TLS chain check.
- **Optional:** `jq` then `python3` are used for structured JSON parsing, with a
  `grep`/`awk` fallback if neither is present. No hard dependency on `jq` or `nc`.

## Continuous integration

`.github/workflows/regression-lint.yml` runs the static + pure-logic gate on every
push / PR: `shellcheck` over `tests/`, `bash -n` over the tests scripts and the deploy
`run.sh` files, and `selftest.sh`. The end-to-end scenarios stay manual because they
need docker/vagrant.
