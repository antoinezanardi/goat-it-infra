#!/usr/bin/env bash
set -euo pipefail

# Runs the whole suite inside a disposable Debian container (it needs root and a fake /etc/nginx,
# and must never touch the host). Usage: tests/run.sh
ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"

if [[ "${GOAT_IT_TESTS_IN_CONTAINER:-0}" != "1" ]]; then
  command -v docker > /dev/null || { echo "docker is required to run the tests" >&2; exit 1; }
  exec docker run --rm \
    -v "${ROOT}:/repo:ro" \
    -e GOAT_IT_TESTS_IN_CONTAINER=1 \
    debian:stable \
    bash -c 'apt-get update -qq > /dev/null && apt-get install -y -qq --no-install-recommends git ca-certificates jq > /dev/null && bash /repo/tests/run.sh'
fi

FAILED=0
for test_file in "${ROOT}"/tests/test_*.sh; do
  echo "== $(basename "${test_file}")"
  bash "${test_file}" || FAILED=1
done

if [[ "${FAILED}" -ne 0 ]]; then
  echo "TESTS FAILED" >&2
  exit 1
fi
echo "ALL TESTS PASSED"
