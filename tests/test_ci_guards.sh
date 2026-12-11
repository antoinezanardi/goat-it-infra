#!/usr/bin/env bash
# shellcheck source=lib.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

new_sandbox
CHECKER="${REPO}/scripts/check-workflow-deploy-guards.py"
ROOT="${SANDBOX}/guards"
mkdir -p "${ROOT}/.github/workflows"

cat > "${ROOT}/.github/workflows/good.yml" <<'YAML'
name: Good
on: workflow_dispatch
jobs:
  deploy:
    if: vars.INFRA_DEPLOY_ENABLED == 'true' && github.ref == 'refs/heads/main'
    runs-on: ubuntu-24.04
    steps:
      - name: Deploy
        run: scripts/deploy-broker.sh aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa production stack
YAML

cat > "${ROOT}/.github/workflows/audit.yml" <<'YAML'
name: Audit
on: schedule
jobs:
  audit:
    if: github.ref == 'refs/heads/main'
    runs-on: ubuntu-24.04
    environment: production
    steps:
      - name: Audit
        run: scripts/operations-audit.sh
YAML

echo "- the deploy gate checker accepts a gated broker job"
run python3 "${CHECKER}" "${ROOT}"
assert_status 0 "${STATUS}" "accepts a gated deploy job"

echo "- the deploy gate checker accepts a read-only job without the broker"
assert_contains "${OUT}" "Every deploy-broker job is gated" "scans without a false positive"

echo "- the deploy gate checker rejects an ungated broker job"
cat > "${ROOT}/.github/workflows/bad.yml" <<'YAML'
name: Bad
on: workflow_dispatch
jobs:
  deploy: # trailing comment on the job key
    if: github.ref == 'refs/heads/main'
    runs-on: ubuntu-24.04
    steps:
      - name: Deploy
        run: scripts/deploy-broker.sh aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa production stack
YAML
run python3 "${CHECKER}" "${ROOT}"
assert_nonzero "${STATUS}" "rejects an ungated deploy job"
assert_contains "${OUT}" "deploy job 'deploy' does not gate on" "names the offending job"
rm "${ROOT}/.github/workflows/bad.yml"

echo "- the checker tolerates a different legal job indentation"
cat > "${ROOT}/.github/workflows/indented-good.yml" <<'YAML'
name: Indented
on: workflow_dispatch
jobs:
# a column-0 comment is legal between jobs
    deploy:
        # and a comment inside the job
        if: vars.INFRA_DEPLOY_ENABLED == 'true'
        runs-on: ubuntu-24.04
        steps:
            - name: Deploy
              run: scripts/deploy-broker.sh aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa production stack
YAML
run python3 "${CHECKER}" "${ROOT}"
assert_status 0 "${STATUS}" "accepts an indented gated job"
cat > "${ROOT}/.github/workflows/indented-bad.yml" <<'YAML'
name: IndentedBad
on: workflow_dispatch
jobs:
    deploy: # trailing comment on the job key
        if: github.ref == 'refs/heads/main'
        runs-on: ubuntu-24.04
        steps:
            - name: Deploy
              run: scripts/deploy-broker.sh aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa production stack
YAML
run python3 "${CHECKER}" "${ROOT}"
assert_nonzero "${STATUS}" "rejects an indented ungated job"
assert_contains "${OUT}" "deploy job 'deploy' does not gate on" "names the indented offending job"
rm "${ROOT}/.github/workflows/indented-good.yml" "${ROOT}/.github/workflows/indented-bad.yml"

echo "- the checker fails closed on an unsupported jobs layout"
cat > "${ROOT}/.github/workflows/flow.yml" <<'YAML'
name: Flow
on: workflow_dispatch
jobs: {deploy: {runs-on: ubuntu-24.04, steps: [{run: scripts/deploy-broker.sh aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa production stack}]}}
YAML
run python3 "${CHECKER}" "${ROOT}"
assert_nonzero "${STATUS}" "rejects a flow-style jobs block"
assert_contains "${OUT}" "unsupported jobs layout" "explains the unsupported layout"
rm "${ROOT}/.github/workflows/flow.yml"

echo "- the checked-in workflows satisfy the deploy gate"
run python3 "${CHECKER}"
assert_status 0 "${STATUS}" "the repository workflows pass the guard"

finish_tests
