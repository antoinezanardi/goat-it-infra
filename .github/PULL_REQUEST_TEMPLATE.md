## 🔗 Related issue(s)

<!-- Related to #___ or Closes #___ (if any). -->

## 🌟 Description of changes

<!-- Please provide a brief description of the changes introduced by this pull request. -->

## 📔 Notes for reviewers (optional)

<!-- Anything specific reviewers should focus on? -->

## ✅ Checklist

- [ ] `make check` passes locally.
- [ ] No secret value, key, dump, real env file, host address or resolved `docker compose config`
      output is added.
- [ ] I reviewed changes to `scripts/`, `.github/`, `compose/` and `nginx/` as security-sensitive.
- [ ] Compose changes: the rendered configuration was reviewed and verified on preproduction first.
- [ ] Nginx changes: `sudo ./scripts/apply-nginx.sh --dry-run` was reviewed.
- [ ] Documentation updated (`README.md`, `docs/runbook.md`, `scripts/README.md`) when behavior
      changes.
- [ ] This pull request does **not** touch the VPS by itself; VPS-touching steps stay in the phase
      checklist.
- [ ] I read the [contributing guide](https://github.com/antoinezanardi/goat-it-infra/blob/main/.github/CONTRIBUTING.md)
      and the [Code of Conduct](https://github.com/antoinezanardi/goat-it-infra/blob/main/CODE_OF_CONDUCT.md).

Thank you for your contribution! ❤️
