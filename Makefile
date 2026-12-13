SHELL := /usr/bin/env bash

.PHONY: help check guards lint nginx dns test fail2ban secrets hooks

help: ## List the available targets
	@set -euo pipefail; grep -E '^[a-z-]+:.*##' $(MAKEFILE_LIST) | sed -E 's/:.*## / - /'

check: guards lint nginx test fail2ban secrets ## Run the local gate (guards, lint, nginx, tests, fail2ban, secrets)

guards: ## Repository guards and Compose validation
	set -euo pipefail; scripts/check-tracked-env-files.sh
	set -euo pipefail; scripts/check-env-examples.sh
	set -euo pipefail; scripts/check-consistency.sh
	set -euo pipefail; scripts/check-guards-negative.sh
	set -euo pipefail; python3 scripts/check-workflow-run-expressions.py
	set -euo pipefail; python3 scripts/check-workflow-deploy-guards.py
	set -euo pipefail; python3 scripts/check-agent-permissions.py
	set -euo pipefail; docker compose -f compose/production/docker-compose.yml --env-file env/production.env.example config -q
	set -euo pipefail; docker compose -f compose/preproduction/docker-compose.yml --env-file env/preproduction.env.example config -q

lint: ## ShellCheck and actionlint, with the versions CI uses
	set -euo pipefail; scripts/check-shellcheck.sh
	set -euo pipefail; scripts/check-actionlint.sh

nginx: ## Check the edge policy and parse the Nginx vhosts and snippets
	set -euo pipefail; scripts/check-nginx.sh

dns: ## Verify the public DNS records (read-only, network access required)
	set -euo pipefail; scripts/check-dns.sh

test: ## Script test suite (disposable container)
	set -euo pipefail; tests/run.sh

fail2ban: ## Validate the nginx admin filter with the host fail2ban version
	set -euo pipefail; scripts/check-fail2ban.sh

secrets: ## Scan the working tree and history for secrets
	set -euo pipefail; scripts/check-secrets.sh

hooks: ## Install the local pre-commit and pre-push guards
	set -euo pipefail; git config core.hooksPath .githooks
	set -euo pipefail; echo "Hooks installed (core.hooksPath=.githooks)."
