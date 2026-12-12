#!/usr/bin/env bash
set -euo pipefail

# shellcheck source=lib/images.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib/images.sh"

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"

# The same gitleaks version is used by the pre-commit hook and CI.
docker run --rm -v "${ROOT}:/repo:ro" "${GITLEAKS_IMAGE}" git --redact --no-banner /repo
docker run --rm -v "${ROOT}:/repo:ro" "${GITLEAKS_IMAGE}" dir --redact --no-banner /repo
