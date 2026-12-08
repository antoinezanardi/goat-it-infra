SHELL := /usr/bin/env bash
SHELLCHECK_IMAGE := koalaman/shellcheck:v0.11.0
ACTIONLINT_IMAGE := rhysd/actionlint:1.7.12
GITLEAKS_IMAGE := zricethezav/gitleaks:v8.24.3

.PHONY: help check guards lint nginx test secrets hooks

help: ## List the available targets
	@grep -E '^[a-z-]+:.*##' $(MAKEFILE_LIST) | sed -E 's/:.*## / - /'

check: guards lint nginx test secrets ## Run everything CI runs, locally (needs docker, jq, openssl, python3)

guards: ## Repository guards and Compose validation
	scripts/check-tracked-env-files.sh
	scripts/check-env-examples.sh
	scripts/check-consistency.sh
	python3 scripts/check-workflow-run-expressions.py
	docker compose -f compose/production/docker-compose.yml --env-file env/production.env.example config -q
	docker compose -f compose/preproduction/docker-compose.yml --env-file env/preproduction.env.example config -q

lint: ## ShellCheck and actionlint
	docker run --rm -v "$$PWD:/mnt:ro" -w /mnt $(SHELLCHECK_IMAGE) -x -P SCRIPTDIR scripts/*.sh scripts/lib/*.sh tests/*.sh .githooks/* host/backup/*.sh
	docker run --rm -v "$$PWD:/repo:ro" -w /repo $(ACTIONLINT_IMAGE) -color

nginx: ## Parse the six Nginx vhosts with nginx -t
	scripts/check-nginx.sh

test: ## Script test suite (disposable container)
	tests/run.sh

secrets: ## Scan the working tree and history for secrets
	docker run --rm -v "$$PWD:/repo:ro" $(GITLEAKS_IMAGE) git --redact --no-banner /repo
	docker run --rm -v "$$PWD:/repo:ro" $(GITLEAKS_IMAGE) dir --redact --no-banner /repo

hooks: ## Install the local pre-commit and pre-push guards
	git config core.hooksPath .githooks
	@echo "Hooks installed (core.hooksPath=.githooks)."
