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
assert_contains "${OUT}" "Every deploy job is gated" "scans without a false positive"

echo "- the deploy gate checker accepts a gated structured deploy job"
cat > "${ROOT}/.github/workflows/structured-good.yml" <<'YAML'
name: StructuredGood
on: workflow_dispatch
jobs:
  deploy:
    if: vars.INFRA_DEPLOY_ENABLED == 'true' && github.ref == 'refs/heads/main'
    runs-on: ubuntu-24.04
    steps:
      - name: Deploy
        uses: ./.github/actions/deploy
        with:
          remote-command: >-
            deploy ${{ github.sha }} production stack --correlation test-1
YAML
run python3 "${CHECKER}" "${ROOT}"
assert_status 0 "${STATUS}" "accepts a gated structured deploy job"
rm "${ROOT}/.github/workflows/structured-good.yml"

echo "- the deploy gate checker rejects an ungated structured deploy job"
cat > "${ROOT}/.github/workflows/structured-bad.yml" <<'YAML'
name: StructuredBad
on: workflow_dispatch
jobs:
  deploy:
    if: github.ref == 'refs/heads/main'
    runs-on: ubuntu-24.04
    steps:
      - name: Deploy
        uses: ./.github/actions/deploy
        with:
          remote-command: deploy aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa production stack --correlation test-1
YAML
run python3 "${CHECKER}" "${ROOT}"
assert_nonzero "${STATUS}" "rejects an ungated structured deploy job"
assert_contains "${OUT}" "deploy job 'deploy' does not gate on" "names the ungated structured job"
rm "${ROOT}/.github/workflows/structured-bad.yml"

echo "- the deploy gate checker rejects an ungated expression-based service deploy"
cat > "${ROOT}/.github/workflows/structured-expression-bad.yml" <<'YAML'
name: StructuredExpressionBad
on: workflow_dispatch
jobs:
  deploy:
    if: github.ref == 'refs/heads/main'
    runs-on: ubuntu-24.04
    steps:
      - name: Deploy
        uses: ./.github/actions/deploy
        with:
          remote-command: deploy ${{ github.sha }} ${{ inputs.environment }} service api v1.0.0 --correlation test-1
YAML
run python3 "${CHECKER}" "${ROOT}"
assert_nonzero "${STATUS}" "rejects an ungated expression-based structured deploy job"
assert_contains "${OUT}" "deploy job 'deploy' does not gate on" "names the expression-based ungated job"
rm "${ROOT}/.github/workflows/structured-expression-bad.yml"

echo "- the deploy gate checker rejects an ungated quoted structured deploy job"
cat > "${ROOT}/.github/workflows/structured-quoted-bad.yml" <<'YAML'
name: StructuredQuotedBad
on: workflow_dispatch
jobs:
  deploy:
    if: github.ref == 'refs/heads/main'
    runs-on: ubuntu-24.04
    steps:
      - name: Deploy
        uses: ./.github/actions/deploy
        with:
          remote-command: "deploy ${{ github.sha }} production stack --correlation test-1"
YAML
run python3 "${CHECKER}" "${ROOT}"
assert_nonzero "${STATUS}" "rejects an ungated quoted structured deploy job"
assert_contains "${OUT}" "deploy job 'deploy' does not gate on" "names the quoted ungated job"
rm "${ROOT}/.github/workflows/structured-quoted-bad.yml"

echo "- the deploy gate checker rejects an ungated folded-and-split structured deploy job"
cat > "${ROOT}/.github/workflows/structured-folded-bad.yml" <<'YAML'
name: StructuredFoldedBad
on: workflow_dispatch
jobs:
  deploy:
    if: github.ref == 'refs/heads/main'
    runs-on: ubuntu-24.04
    steps:
      - name: Deploy
        uses: ./.github/actions/deploy
        with:
          remote-command: >-
            deploy ${{ github.sha }}
            production stack --correlation test-1
YAML
run python3 "${CHECKER}" "${ROOT}"
assert_nonzero "${STATUS}" "rejects an ungated folded-and-split structured deploy job"
assert_contains "${OUT}" "deploy job 'deploy' does not gate on" "names the folded ungated job"
rm "${ROOT}/.github/workflows/structured-folded-bad.yml"

echo "- the deploy gate checker rejects an ungated indentation-indicator structured deploy job"
cat > "${ROOT}/.github/workflows/structured-indent-bad.yml" <<'YAML'
name: StructuredIndentBad
on: workflow_dispatch
jobs:
  deploy:
    if: github.ref == 'refs/heads/main'
    runs-on: ubuntu-24.04
    steps:
      - name: Deploy
        uses: ./.github/actions/deploy
        with:
          remote-command: >2-
            deploy ${{ github.sha }}
            production stack --correlation test-1
YAML
run python3 "${CHECKER}" "${ROOT}"
assert_nonzero "${STATUS}" "rejects an ungated indentation-indicator structured deploy job"
assert_contains "${OUT}" "deploy job 'deploy' does not gate on" "names the indentation-indicator job"
rm "${ROOT}/.github/workflows/structured-indent-bad.yml"

echo "- the deploy gate checker rejects an ungated quoted-key structured deploy job"
cat > "${ROOT}/.github/workflows/structured-quoted-key-bad.yml" <<'YAML'
name: StructuredQuotedKeyBad
on: workflow_dispatch
jobs:
  deploy:
    if: github.ref == 'refs/heads/main'
    runs-on: ubuntu-24.04
    steps:
      - name: Deploy
        uses: ./.github/actions/deploy
        with:
          "remote-command": >-
            deploy ${{ github.sha }}
            production stack --correlation test-1
YAML
run python3 "${CHECKER}" "${ROOT}"
assert_nonzero "${STATUS}" "rejects an ungated quoted-key structured deploy job"
assert_contains "${OUT}" "deploy job 'deploy' does not gate on" "names the quoted-key job"
rm "${ROOT}/.github/workflows/structured-quoted-key-bad.yml"

echo "- the deploy gate checker rejects an ungated anchored structured deploy job"
cat > "${ROOT}/.github/workflows/structured-anchored-bad.yml" <<'YAML'
name: StructuredAnchoredBad
on: workflow_dispatch
jobs:
  deploy:
    if: github.ref == 'refs/heads/main'
    runs-on: ubuntu-24.04
    steps:
      - name: Deploy
        uses: ./.github/actions/deploy
        with:
          remote-command: &deploy_command >-
            deploy ${{ github.sha }}
            production stack --correlation test-1
YAML
run python3 "${CHECKER}" "${ROOT}"
assert_nonzero "${STATUS}" "rejects an ungated anchored structured deploy job"
assert_contains "${OUT}" "deploy job 'deploy' does not gate on" "names the anchored job"
rm "${ROOT}/.github/workflows/structured-anchored-bad.yml"

echo "- the deploy gate checker fails closed on an uninspectable remote-command form"
cat > "${ROOT}/.github/workflows/structured-uninspectable-bad.yml" <<'YAML'
name: StructuredUninspectableBad
on: workflow_dispatch
jobs:
  deploy:
    if: github.ref == 'refs/heads/main'
    runs-on: ubuntu-24.04
    steps:
      - name: Deploy
        uses: ./.github/actions/deploy
        with:
          remote-command: "deploy ${{ github.sha }} production stack
            --correlation test-1"
YAML
run python3 "${CHECKER}" "${ROOT}"
assert_nonzero "${STATUS}" "fails closed on an uninspectable remote-command form"
assert_contains "${OUT}" "remote-command form this checker cannot inspect" "explains the unsupported form"
rm "${ROOT}/.github/workflows/structured-uninspectable-bad.yml"

echo "- the deploy gate checker accepts a gated quoted structured deploy job"
cat > "${ROOT}/.github/workflows/structured-quoted-good.yml" <<'YAML'
name: StructuredQuotedGood
on: workflow_dispatch
jobs:
  deploy:
    if: vars.INFRA_DEPLOY_ENABLED == 'true' && github.ref == 'refs/heads/main'
    runs-on: ubuntu-24.04
    steps:
      - name: Deploy
        uses: ./.github/actions/deploy
        with:
          remote-command: "deploy ${{ github.sha }} production stack --correlation test-1"
YAML
run python3 "${CHECKER}" "${ROOT}"
assert_status 0 "${STATUS}" "accepts a gated quoted structured deploy job"
rm "${ROOT}/.github/workflows/structured-quoted-good.yml"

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

echo "- the deploy gate checker accepts quoted and anchored gated job headers"
cat > "${ROOT}/.github/workflows/quoted-good.yml" <<'YAML'
name: QuotedGood
on: workflow_dispatch
jobs:
  "deploy": &deploy_job
    if: github.ref == 'refs/heads/main' && (vars.INFRA_DEPLOY_ENABLED == 'true')
    runs-on: ubuntu-24.04
    steps:
      - name: Deploy
        run: scripts/deploy-broker.sh aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa production stack
YAML
run python3 "${CHECKER}" "${ROOT}"
assert_status 0 "${STATUS}" "accepts a quoted and anchored gated job"
rm "${ROOT}/.github/workflows/quoted-good.yml"

echo "- the deploy gate checker rejects a quoted job key that has no gate"
cat > "${ROOT}/.github/workflows/quoted-bad.yml" <<'YAML'
name: QuotedBad
on: workflow_dispatch
jobs:
  "deploy":
    if: github.ref == 'refs/heads/main'
    runs-on: ubuntu-24.04
    steps:
      - name: Deploy
        run: scripts/deploy-broker.sh aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa production stack
YAML
run python3 "${CHECKER}" "${ROOT}"
assert_nonzero "${STATUS}" "rejects an ungated quoted job key"
assert_contains "${OUT}" "deploy job 'deploy' does not gate on" "names the quoted job"
rm "${ROOT}/.github/workflows/quoted-bad.yml"

echo "- the deploy gate checker rejects an anchored job header"
cat > "${ROOT}/.github/workflows/anchored-bad.yml" <<'YAML'
name: AnchoredBad
on: workflow_dispatch
jobs:
  deploy: &deploy_job
    if: github.ref == 'refs/heads/main'
    runs-on: ubuntu-24.04
    steps:
      - name: Deploy
        run: scripts/deploy-broker.sh aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa production stack
YAML
run python3 "${CHECKER}" "${ROOT}"
assert_nonzero "${STATUS}" "rejects an ungated anchored job header"
assert_contains "${OUT}" "deploy job 'deploy' does not gate on" "names the anchored job"
rm "${ROOT}/.github/workflows/anchored-bad.yml"

echo "- the deploy gate checker requires the kill switch to be necessary"
cat > "${ROOT}/.github/workflows/or-bad.yml" <<'YAML'
name: OrBad
on: workflow_dispatch
jobs:
  deploy:
    if: vars.INFRA_DEPLOY_ENABLED == 'true' || github.ref == 'refs/heads/main'
    runs-on: ubuntu-24.04
    steps:
      - name: Deploy
        run: scripts/deploy-broker.sh aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa production stack
YAML
run python3 "${CHECKER}" "${ROOT}"
assert_nonzero "${STATUS}" "rejects a kill switch behind an OR"
assert_contains "${OUT}" "does not gate on" "reports the OR gate"
rm "${ROOT}/.github/workflows/or-bad.yml"

# shellcheck disable=SC2016  # the $ signs are the literal GitHub Actions expression syntax
echo '- the deploy gate checker accepts a ${{ }} wrapped gate'
cat > "${ROOT}/.github/workflows/expression-good.yml" <<'YAML'
name: ExpressionGood
on: workflow_dispatch
jobs:
  deploy:
    if: ${{ vars.INFRA_DEPLOY_ENABLED == 'true' && github.ref == 'refs/heads/main' }}
    runs-on: ubuntu-24.04
    steps:
      - name: Deploy
        run: scripts/deploy-broker.sh aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa production stack
YAML
run python3 "${CHECKER}" "${ROOT}"
assert_status 0 "${STATUS}" "accepts an expression-wrapped gate"
rm "${ROOT}/.github/workflows/expression-good.yml"

echo "- the deploy gate checker fails closed on an unbalanced condition"
cat > "${ROOT}/.github/workflows/unbalanced-bad.yml" <<'YAML'
name: UnbalancedBad
on: workflow_dispatch
jobs:
  deploy:
    if: (vars.INFRA_DEPLOY_ENABLED == 'true'
    runs-on: ubuntu-24.04
    steps:
      - name: Deploy
        run: scripts/deploy-broker.sh aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa production stack
YAML
run python3 "${CHECKER}" "${ROOT}"
assert_nonzero "${STATUS}" "rejects an unbalanced parenthesis"
assert_contains "${OUT}" "does not gate on" "reports the unbalanced condition"
rm "${ROOT}/.github/workflows/unbalanced-bad.yml"

echo "- the deploy gate checker fails closed on an unterminated quote"
cat > "${ROOT}/.github/workflows/quote-bad.yml" <<'YAML'
name: QuoteBad
on: workflow_dispatch
jobs:
  deploy:
    if: vars.INFRA_DEPLOY_ENABLED == 'true
    runs-on: ubuntu-24.04
    steps:
      - name: Deploy
        run: scripts/deploy-broker.sh aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa production stack
YAML
run python3 "${CHECKER}" "${ROOT}"
assert_nonzero "${STATUS}" "rejects an unterminated quote"
assert_contains "${OUT}" "does not gate on" "reports the unterminated condition"
rm "${ROOT}/.github/workflows/quote-bad.yml"

echo "- the deploy gate checker fails closed on an unsupported job header"
cat > "${ROOT}/.github/workflows/flow-job.yml" <<'YAML'
name: FlowJob
on: workflow_dispatch
jobs:
  deploy: {runs-on: ubuntu-24.04, steps: [{run: "scripts/deploy-broker.sh aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa production stack"}]}
YAML
run python3 "${CHECKER}" "${ROOT}"
assert_nonzero "${STATUS}" "rejects a flow-style job definition"
assert_contains "${OUT}" "unsupported job header" "explains the unsupported job header"
rm "${ROOT}/.github/workflows/flow-job.yml"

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

echo "- the read-only agent permissions match the canonical deny list"
AGENT_GUARD="${REPO}/scripts/check-agent-permissions.py"
AGENT_ROOT="${SANDBOX}/agents"
mkdir -p "${AGENT_ROOT}/.opencode/agents" "${AGENT_ROOT}/scripts/lib"
cp "${REPO}/.opencode/agents/"*.md "${AGENT_ROOT}/.opencode/agents/"
cp "${REPO}/scripts/lib/agent-deny-list.txt" "${AGENT_ROOT}/scripts/lib/"
run python3 "${AGENT_GUARD}" "${AGENT_ROOT}"
assert_status 0 "${STATUS}" "accepts the checked-in read-only agent permissions"
python3 - "${AGENT_ROOT}/.opencode/agents/receiving-code-review.md" <<'PY'
import sys
from pathlib import Path
path = Path(sys.argv[1])
lines = path.read_text().splitlines()
output = []
index = 0
while index < len(lines):
    if (
        lines[index].strip() == "- action: shell"
        and index + 2 < len(lines)
        and "git *--output*" in lines[index + 1]
        and lines[index + 2].strip() == "effect: deny"
    ):
        index += 3
        continue
    output.append(lines[index])
    index += 1
path.write_text("\n".join(output) + "\n")
PY
run python3 "${AGENT_GUARD}" "${AGENT_ROOT}"
assert_nonzero "${STATUS}" "rejects an agent that drops a canonical deny"
assert_contains "${OUT}" "receiving-code-review.md: missing permission rule action=shell resource=git *--output* effect=deny" "names the dropped rule"

echo "- the read-only agent guard rejects an allow reordered after a canonical deny"
REORDER_ROOT="${SANDBOX}/agents-reordered"
mkdir -p "${REORDER_ROOT}/.opencode/agents" "${REORDER_ROOT}/scripts/lib"
cp "${REPO}/.opencode/agents/"*.md "${REORDER_ROOT}/.opencode/agents/"
cp "${REPO}/scripts/lib/agent-deny-list.txt" "${REORDER_ROOT}/scripts/lib/"
python3 - "${REORDER_ROOT}/.opencode/agents/receiving-code-review.md" <<'PY'
import sys
from pathlib import Path

path = Path(sys.argv[1])
lines = path.read_text().splitlines()
start = next(index for index, line in enumerate(lines) if 'resource: "git diff*"' in line)
block = lines[start - 1 : start + 2]
del lines[start - 1 : start + 2]
target = next(index for index, line in enumerate(lines) if 'resource: "git *--output*"' in line)
lines[target + 2 : target + 2] = block
path.write_text("\n".join(lines) + "\n")
PY
run python3 "${AGENT_GUARD}" "${REORDER_ROOT}"
assert_nonzero "${STATUS}" "rejects an allow after a canonical deny"
assert_contains "${OUT}" "overlaps the canonical deny" "names the overlapping allow"

finish_tests
