#!/usr/bin/env bash
set -euo pipefail

# shellcheck source=lib/common.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib/common.sh"

# CI guard: checks the repository-owned edge policy, then really parses the six vhosts and their
# shared snippets with `nginx -t` in a throwaway container. The vhost files have no .conf suffix,
# so they are copied with one: mounting them directly into conf.d/ would make Nginx ignore them and
# the test would pass with zero vhosts loaded. Dummy TLS material stands in for /etc/letsencrypt,
# which stays on the VPS. Keep the Nginx version close to the one on the VPS (`nginx -v`).

readonly NGINX_IMAGE="nginx:1.31.10-alpine@sha256:7fc0fb4af7bf006aeb31aea88069976060f8f0a0a86b667126742cc17f4e31ae"

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT

"${ROOT}/scripts/check-nginx-security.sh"

shopt -s nullglob
vhosts=("${ROOT}"/nginx/sites-available/*)
if [[ "${#vhosts[@]}" -ne "${#NGINX_VHOST_FILES[@]}" ]]; then
  echo "::error::nginx/sites-available contains ${#vhosts[@]} files, expected ${#NGINX_VHOST_FILES[@]}" >&2
  exit 1
fi

mkdir -p "${WORK}/letsencrypt/live/goat-it.fr"
openssl req -x509 -nodes -newkey rsa:2048 -days 1 -subj "/CN=goat-it.fr" \
  -keyout "${WORK}/letsencrypt/live/goat-it.fr/privkey.pem" \
  -out "${WORK}/letsencrypt/live/goat-it.fr/fullchain.pem" 2> /dev/null
# shellcheck disable=SC2016  # the $ signs are literal htpasswd syntax
printf 'admin:$apr1$test$test\n' > "${WORK}/htpasswd"

docker run --rm \
  -v "${ROOT}/nginx/sites-available:/vhosts:ro" \
  -v "${ROOT}/nginx/snippets:/etc/nginx/snippets:ro" \
  -v "${WORK}/letsencrypt:/etc/letsencrypt:ro" \
  -v "${WORK}/htpasswd:/etc/nginx/.htpasswd_admin:ro" \
  "${NGINX_IMAGE}" \
  sh -c '
    set -e
    rm -f /etc/nginx/conf.d/default.conf
    for vhost in /vhosts/*; do cp "$vhost" "/etc/nginx/conf.d/$(basename "$vhost").conf"; done
    nginx -t
    extract_server_names() {
      grep -hE "^[[:space:]]*server_name[[:space:]]" "$@" |
        sed -E "s/^[[:space:]]*server_name[[:space:]]+//; s/;[[:space:]]*$//" |
        tr " " "\n" |
        sed "/^$/d"
    }
    expected="$(extract_server_names /vhosts/* | sort -u)"
    loaded="$(nginx -T 2>/dev/null | extract_server_names | sort -u)"
    if [ "$expected" != "$loaded" ]; then
      echo "::error::the loaded server_name set differs from nginx/sites-available" >&2
      echo "expected:" >&2
      printf "%s\n" "$expected" >&2
      echo "loaded:" >&2
      printf "%s\n" "$loaded" >&2
      exit 1
    fi
    count="$(printf "%s\n" "$loaded" | awk "NF { count++ } END { print count + 0 }")"
    echo "nginx parsed $count server names from the vhosts"
  '
