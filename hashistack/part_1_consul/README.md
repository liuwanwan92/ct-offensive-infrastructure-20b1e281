# Offensive Infrastructure: Introduction to Consul

This folders contains code related to [Part 1](https://www.marcolancini.it/2018/blog-offensive-infrastructure-consul/) of the [Offensive Infrastructure with Modern Technologies](https://www.marcolancini.it/offensive-infrastructure/) Series.

| Setup               | Description |
| ----                | ----------- |
| `consul_setup`      | Multi Node Deployment of Consul      |
| `consul_setup_tls`  | Hardened Deployment with ACLs, Gossip Encryption, and RPC Encrpytion with TLS    |


## Regression Testing

Automated tests are available in [`../tests/`](../tests/README.md):

```bash
cd ../tests
make test-plain      # Verify plain deployment
make test-tls        # Verify TLS deployment
make test-idempotent # Verify re-run safety
make test-dirty      # Verify dirty state recovery
```
