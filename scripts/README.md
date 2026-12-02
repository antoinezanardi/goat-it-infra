# Scripts

All scripts assume the server layout described in the [repository README](../README.md).

| Script | Purpose |
|---|---|
| `apply-nginx.sh` | Install the six Goat It vhosts, validate with `nginx -t`, reload and roll back on failure |
| `backup-mongodb.sh` | Dump one environment's `goat-it` database to a gzip archive and prune old archives |
| `restore-mongodb.sh` | Restore an archive into a scratch database; refuses to target the live `goat-it` database |
| `deploy-stack.sh` | Apply a Compose configuration without pulling images or recreating unchanged containers |
| `deploy-service.sh` | Pull and recreate one application service with an optional image tag |
| `health-check.sh` | Check the loopback health endpoints for one environment or one service |
| `sync-checkout.sh` | Fetch and hard-reset the server checkout to `origin/main` |
| `check-tracked-env-files.sh` | CI guard: only `*.env.example` files may be tracked under `env/` |
| `check-workflow-run-expressions.py` | CI guard: no `${{ }}` expressions inside workflow `run:` bodies |

## Common commands

```bash
./scripts/deploy-stack.sh preproduction
./scripts/deploy-service.sh production api 1.2.3
./scripts/health-check.sh production
sudo ./scripts/apply-nginx.sh --dry-run
sudo ./scripts/apply-nginx.sh
./scripts/backup-mongodb.sh production
```

`deploy-stack.sh` is for configuration changes. `deploy-service.sh` is for application image
updates. Keeping them separate prevents an application release from recreating the whole stack.
