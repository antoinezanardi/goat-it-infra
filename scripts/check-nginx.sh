#!/usr/bin/env bash
set -euo pipefail

# CI guard: really parses the six vhosts with `nginx -t` in a throwaway container.
# The vhost files have no .conf suffix, so they are copied with one: mounting them directly into
# conf.d/ would make Nginx ignore them and the test would pass with zero vhosts loaded.
# Dummy TLS material stands in for /etc/letsencrypt, which stays on the VPS.
# Keep the Nginx version close to the one on the VPS (`nginx -v`).

readonly NGINX_IMAGE="nginx:1.22.1-alpine@sha256:8745c93f1a1c33a8ec8c82707b9bb1c8fe9ebf2b5d82e9480e78625d809855a1"

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT

shopt -s nullglob
vhosts=("${ROOT}"/nginx/sites-available/*)
[[ "${#vhosts[@]}" -gt 0 ]] || { echo "::error::No vhosts found in nginx/sites-available" >&2; exit 1; }
EXPECTED=$(( ${#vhosts[@]} * 2 ))

mkdir -p "${WORK}/letsencrypt/live/goat-it.fr"
openssl req -x509 -nodes -newkey rsa:2048 -days 1 -subj "/CN=goat-it.fr" \
  -keyout "${WORK}/letsencrypt/live/goat-it.fr/privkey.pem" \
  -out "${WORK}/letsencrypt/live/goat-it.fr/fullchain.pem" 2> /dev/null
: > "${WORK}/letsencrypt/options-ssl-nginx.conf"
openssl dhparam -dsaparam -out "${WORK}/letsencrypt/ssl-dhparams.pem" 2048 2> /dev/null
# shellcheck disable=SC2016  # the $ signs are literal htpasswd syntax
printf 'admin:$apr1$test$test\n' > "${WORK}/htpasswd"

docker run --rm \
  -e "EXPECTED_SERVER_NAMES=${EXPECTED}" \
  -v "${ROOT}/nginx/sites-available:/vhosts:ro" \
  -v "${WORK}/letsencrypt:/etc/letsencrypt:ro" \
  -v "${WORK}/htpasswd:/etc/nginx/.htpasswd_admin:ro" \
  "${NGINX_IMAGE}" \
  sh -c '
    set -e
    rm -f /etc/nginx/conf.d/default.conf
    for vhost in /vhosts/*; do cp "$vhost" "/etc/nginx/conf.d/$(basename "$vhost").conf"; done
    nginx -t
    loaded=$(nginx -T 2>/dev/null | grep -c "^[[:space:]]*server_name")
    if [ "$loaded" -ne "$EXPECTED_SERVER_NAMES" ]; then
      echo "::error::nginx loaded $loaded server_name directives, expected $EXPECTED_SERVER_NAMES" >&2
      exit 1
    fi
    echo "nginx parsed $loaded server_name directives from the vhosts"
  '
