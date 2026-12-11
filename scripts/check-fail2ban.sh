#!/usr/bin/env bash
set -euo pipefail

# shellcheck source=lib/images.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib/images.sh"

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"

# Debian 12 ships fail2ban 1.0.2, the version running on the VPS. `fail2ban-regex` exits 0 even
# when nothing matches, so the summary line is asserted explicitly.
docker run --rm \
  -v "${ROOT}:/repo:ro" \
  "${FAIL2BAN_IMAGE}" \
  bash -c '
    set -euo pipefail
    # Keep the package postinst from starting a service that has no systemd in this container.
    printf "#!/bin/sh\nexit 101\n" > /usr/sbin/policy-rc.d
    chmod +x /usr/sbin/policy-rc.d
    apt-get update -qq
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends fail2ban

    version="$(fail2ban-regex -V 2>&1)"
    printf "%s\n" "${version}"
    grep -Fq "1.0.2" <<< "${version}"

    output="$(fail2ban-regex /repo/tests/fixtures/fail2ban/nginx-admin-auth.txt /repo/host/fail2ban/filter.d/nginx-admin-auth.conf)"
    printf "%s\n" "${output}"
    grep -Fq "Lines: 5 lines, 0 ignored, 4 matched, 1 missed" <<< "${output}"

    # The anchored client field must win over the client-like text the Referer tail can carry.
    expected_hosts="192.0.2.1
198.51.100.7
192.0.2.2
198.51.100.20"
    hosts="$(fail2ban-regex -o ip /repo/tests/fixtures/fail2ban/nginx-admin-auth.txt /repo/host/fail2ban/filter.d/nginx-admin-auth.conf)"
    if [[ "${hosts}" != "${expected_hosts}" ]]; then
      printf "Unexpected extracted hosts:\n%s\n" "${hosts}" >&2
      exit 1
    fi
  '
