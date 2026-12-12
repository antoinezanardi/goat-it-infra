#!/usr/bin/env bash
set -euo pipefail

# shellcheck source=lib/images.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib/images.sh"

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"

# The same pinned image is used by CI. Keep actionlint's version aligned with
# `.github/workflows/validate.yml` and Renovate.
if [[ -t 1 ]]; then
  docker run --rm -v "${ROOT}:/repo:ro" -w /repo "${ACTIONLINT_IMAGE}" -color
else
  docker run --rm -v "${ROOT}:/repo:ro" -w /repo "${ACTIONLINT_IMAGE}"
fi
