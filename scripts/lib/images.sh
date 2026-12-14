#!/usr/bin/env bash
# shellcheck disable=SC2034  # consumed by the scripts that source this file
# Pinned tool images shared by the local gate, CI and the git hooks.
#
# Renovate updates the tags, digests and versions. Keep this file, `scripts/check-nginx.sh` and
# `.github/workflows/validate.yml` in sync: the local gate and CI must run the same tools.
readonly SHELLCHECK_IMAGE="koalaman/shellcheck:v0.12.0@sha256:58f379f5dc85dd049c9795f66706745f7cf9c8638f5149f4a5b87c0d42de4149"
readonly ACTIONLINT_IMAGE="rhysd/actionlint:1.7.12@sha256:b1934ee5f1c509618f2508e6eb47ee0d3520686341fec936f3b79331f9315667"
readonly GITLEAKS_VERSION="8.30.1"
readonly GITLEAKS_IMAGE="zricethezav/gitleaks:v8.30.1@sha256:c00b6bd0aeb3071cbcb79009cb16a60dd9e0a7c60e2be9ab65d25e6bc8abbb7f"
# Debian 12 ships fail2ban 1.0.2, the version running on the VPS.
readonly FAIL2BAN_IMAGE="debian:12@sha256:1d04200c2ece1d4d75a2a6f8e11ebce7d86a2ae28b34bb2c9cbb3ee9f4953e75"
# The test suite runs on the same Debian 12 image as the fail2ban check.
readonly TESTS_DEBIAN_IMAGE="${FAIL2BAN_IMAGE}"
