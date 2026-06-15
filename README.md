# Offensive Infrastructure

This repository hosts the supporting code for the "[Offensive Infrastructure with Modern Technologies](https://www.marcolancini.it/offensive-infrastructure/)" blog series.

Refer to the README files contained in each folder for more information.


## Regression Testing

The [`hashistack/tests/`](hashistack/tests/README.md) directory contains an automated shell-based regression test suite that validates deployments end-to-end:

```bash
cd hashistack/tests && make test-all
```

Covers: plain deployment, TLS deployment, idempotent re-runs, and dirty state recovery.
