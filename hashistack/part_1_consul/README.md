# Offensive Infrastructure: Introduction to Consul

This folders contains code related to [Part 1](https://www.marcolancini.it/2018/blog-offensive-infrastructure-consul/) of the [Offensive Infrastructure with Modern Technologies](https://www.marcolancini.it/offensive-infrastructure/) Series.

| Setup               | Description |
| ----                | ----------- |
| `consul_setup`      | Multi Node Deployment of Consul      |
| `consul_setup_tls`  | Hardened Deployment with ACLs, Gossip Encryption, and RPC Encrpytion with TLS    |

## Regression validation

Read-only, mode-aware health checks for both deployments (leader/members/ACL, and
TLS enforcement for the hardened variant) live in [`../tests/`](../tests/):

```sh
hashistack/tests/ $ bash validate_consul.sh --mode plain --host <ip> --expect-nodes 2
hashistack/tests/ $ bash validate_consul.sh --mode tls   --host <ip> --expect-nodes 2 --cert-dir <ssl-dir>
```
