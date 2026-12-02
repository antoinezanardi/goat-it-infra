## What and why

<!-- One or two sentences. Link the phase issue (#2-#7) if relevant. -->

## Checklist

- [ ] `make check` passes locally
- [ ] No secret value, key, dump or real env file is added (the hooks and CI check this too)
- [ ] Compose changes: rendered config reviewed, verified on preproduction first
- [ ] Nginx changes: `sudo ./scripts/apply-nginx.sh --dry-run` reviewed
- [ ] Docs updated (README, runbook, scripts README) when behavior changes
- [ ] This PR does **not** touch the VPS by itself (VPS-touching steps stay in the phase checklists)
