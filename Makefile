SHELL := /usr/bin/env bash
SHELLCHECK_IMAGE := koalaman/shellcheck:v0.12.0@sha256:58f379f5dc85dd049c9795f66706745f7cf9c8638f5149f4a5b87c0d42de4149
ACTIONLINT_IMAGE := rhysd/actionlint:1.7.12@sha256:b1934ee5f1c509618f2508e6eb47ee0d3520686341fec936f3b79331f9315667
GITLEAKS_IMAGE := zricethezav/gitleaks:v8.30.1@sha256:c00b6bd0aeb3071cbcb79009cb16a60dd9e0a7c60e2be9ab65d25e6bc8abbb7f

.PHONY: help check guards lint nginx test secrets hooks

help: ## List the available targets
	@grep -E '^[a-z-]+:.*##' $(MAKEFILE_LIST) | sed -E 's/:.*## / - /'

check: guards lint nginx test secrets ## Run everything CI runs, locally (needs docker, jq, openssl, python3)

guards: ## Repository guards and Compose validation
	scripts/check-tracked-env-files.sh
	scripts/check-env-examples.sh
	scripts/check-consistency.sh
	python3 scripts/check-workflow-run-expressions.py
	python3 scripts/check-workflow-deploy-guards.py
	docker compose -f compose/production/docker-compose.yml --env-file env/production.env.example config -q
	docker compose -f compose/preproduction/docker-compose.yml --env-file env/preproduction.env.example config -q

lint: ## ShellCheck and actionlint
	docker run --rm -v "$$PWD:/mnt:ro" -w /mnt $(SHELLCHECK_IMAGE) -x -P SCRIPTDIR scripts/*.sh scripts/lib/*.sh tests/*.sh .githooks/* host/backup/*.sh host/docker/*.sh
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
