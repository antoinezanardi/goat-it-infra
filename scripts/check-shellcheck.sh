#!/usr/bin/env bash
set -euo pipefail

# shellcheck source=lib/images.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib/images.sh"

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"

# Same image, flags and file list as CI. Do not add files here without updating the CI job: both
# call this script.
docker run --rm \
  -v "${ROOT}:/repo:ro" \
  -w /repo \
  "${SHELLCHECK_IMAGE}" \
  -x -P SCRIPTDIR scripts/*.sh scripts/lib/*.sh tests/*.sh .githooks/* host/backup/*.sh host/docker/*.sh
