#!/usr/bin/env bash
set -euo pipefail

# Repository guard for the Nginx edge policy. It checks the source files only (no nginx, no Docker)
# so it can run in the local gate, CI and the Bash test suite. scripts/check-nginx.sh runs it before
# parsing the vhosts with the pinned nginx image.
#
# Usage: scripts/check-nginx-security.sh [--root <directory>]
# The optional root is for tests; it must contain nginx/sites-available and nginx/snippets.

# shellcheck source=lib/common.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib/common.sh"

ROOT="${REPO_ROOT}"
if [[ "${1:-}" == "--root" ]]; then
  [[ $# -eq 2 ]] || { echo "Usage: $0 [--root <directory>]" >&2; exit 2; }
  ROOT="$2"
elif [[ $# -gt 0 ]]; then
  echo "Usage: $0 [--root <directory>]" >&2
  exit 2
fi

VHOST_DIR="${ROOT}/nginx/sites-available"
SNIPPET_DIR="${ROOT}/nginx/snippets"
readonly VHOST_DIR SNIPPET_DIR

STATUS=0
fail() { # display-path message
  echo "::error file=${1}::${2}" >&2
  STATUS=1
}

count_directive() { # file fixed-pattern (comments excluded)
  local count
  count="$(grep -vE '^[[:space:]]*#' "$1" 2>/dev/null | grep -cF -- "$2" || true)"
  printf '%s' "${count:-0}"
}

require_directive_count() { # display-path file fixed-pattern expected description
  local display="$1" file="$2" pattern="$3" expected="$4" description="$5" actual
  actual="$(count_directive "${file}" "${pattern}")"
  if [[ "${actual}" != "${expected}" ]]; then
    fail "${display}" "${description}: expected ${expected} occurrence(s) of '${pattern}', found ${actual}"
  fi
}

require_absent_directive() { # display-path file fixed-pattern description
  local display="$1" file="$2" pattern="$3" description="$4"
  if grep -qF -- "${pattern}" < <(grep -vE '^[[:space:]]*#' "${file}" 2>/dev/null); then
    fail "${display}" "${description} (found '${pattern}')"
  fi
}

require_no_ere() { # display-path file extended-regex description
  local display="$1" file="$2" pattern="$3" description="$4"
  if grep -Eq -- "${pattern}" < <(grep -vE '^[[:space:]]*#' "${file}" 2>/dev/null); then
    fail "${display}" "${description}"
  fi
}

# The host runs nginx 1.22.1; the CI image runs 1.31.10. Reject directives that only the CI image
# accepts, in the vhosts and in the snippets: a snippet is installed on every apply.
require_host_compatible() { # display-path file
  local display="$1" file="$2"
  require_no_ere "${display}" "${file}" \
    '^[[:space:]]*(add_header_inherit|add_trailer_inherit|ssl_certificate_cache|ssl_key_log|ssl_certificate_compression|ssl_ech_file)[[:space:]]' \
    "directive not available on the host nginx 1.22.1"
  require_no_ere "${display}" "${file}" \
    '^[[:space:]]*proxy_(pass_trailers|ssl_key_log|ssl_certificate_cache|allow_upstream|bind_dynamic|request_dynamic|socket_rcvbuf|socket_sndbuf)[[:space:]]' \
    "directive not available on the host nginx 1.22.1"
  require_no_ere "${display}" "${file}" '^[[:space:]]*http2[[:space:]]' "the http2 directive needs nginx 1.25.1"
  require_no_ere "${display}" "${file}" 'listen[^;]*[[:space:]]http2([[:space:];]|$)' "the listen ... http2 parameter is deprecated"
}

# The managed file lists are the source of truth; an extra file is unmanaged drift.
found_vhosts="$(find "${VHOST_DIR}" -maxdepth 1 -type f -print | sed 's|.*/||' | sort)"
expected_vhosts="$(printf '%s\n' "${NGINX_VHOST_FILES[@]}" | sort)"
if [[ "${found_vhosts}" != "${expected_vhosts}" ]]; then
  fail "nginx/sites-available" "managed vhost set differs from NGINX_VHOST_FILES"
fi

found_snippets="$(find "${SNIPPET_DIR}" -maxdepth 1 -type f -print | sed 's|.*/||' | sort)"
expected_snippets="$(printf '%s\n' "${NGINX_SNIPPET_FILES[@]}" | sort)"
if [[ "${found_snippets}" != "${expected_snippets}" ]]; then
  fail "nginx/snippets" "managed snippet set differs from NGINX_SNIPPET_FILES"
fi

tls_snippet="nginx/snippets/goat-it-tls.conf"
headers_snippet="nginx/snippets/goat-it-security-headers.conf"
proxy_snippet="nginx/snippets/goat-it-proxy.conf"
tls_file="${SNIPPET_DIR}/goat-it-tls.conf"
headers_file="${SNIPPET_DIR}/goat-it-security-headers.conf"
proxy_file="${SNIPPET_DIR}/goat-it-proxy.conf"

# TLS policy: TLS 1.2/1.3 only, ECDSA-capable ECDHE suites, no DHE/dhparam, no OCSP.
protocols="$(sed -n 's/^[[:space:]]*ssl_protocols[[:space:]][[:space:]]*\([^;]*\);.*$/\1/p' "${tls_file}")"
if [[ "${protocols}" != "TLSv1.2 TLSv1.3" ]]; then
  fail "${tls_snippet}" "ssl_protocols must be exactly 'TLSv1.2 TLSv1.3' (found '${protocols}')"
fi
require_directive_count "${tls_snippet}" "${tls_file}" "ssl_protocols" 1 "TLS policy"
require_directive_count "${tls_snippet}" "${tls_file}" "ssl_ciphers" 1 "TLS policy"
require_directive_count "${tls_snippet}" "${tls_file}" "ECDHE-ECDSA-AES128-GCM-SHA256" 1 "ECDSA cipher suite"
require_directive_count "${tls_snippet}" "${tls_file}" "ssl_prefer_server_ciphers off;" 1 "TLS preference"
require_directive_count "${tls_snippet}" "${tls_file}" "ssl_ecdh_curve X25519:prime256v1:secp384r1;" 1 "TLS curve"
require_directive_count "${tls_snippet}" "${tls_file}" "ssl_session_timeout 1d;" 1 "TLS session timeout"
require_directive_count "${tls_snippet}" "${tls_file}" "ssl_session_cache shared:goat_it_ssl:10m;" 1 "TLS session cache"
require_directive_count "${tls_snippet}" "${tls_file}" "ssl_session_tickets off;" 1 "TLS session tickets"
require_absent_directive "${tls_snippet}" "${tls_file}" "ssl_dhparam" "DHE parameters must not be required"
require_absent_directive "${tls_snippet}" "${tls_file}" "ssl_stapling" "OCSP stapling must stay disabled"
if grep -Eq '(^|[^[:alpha:]])DHE-' < <(grep -vE '^[[:space:]]*#' "${tls_file}"); then
  fail "${tls_snippet}" "the cipher list must not contain DHE suites"
fi

# Security headers: six headers, every one with always, HSTS without preload.
require_directive_count "${headers_snippet}" "${headers_file}" "add_header" 6 "header count"
if grep -Evq '[[:space:]]always;$' < <(grep -E '^[[:space:]]*add_header[[:space:]]' "${headers_file}"); then
  fail "${headers_snippet}" "every add_header must use the always parameter"
fi
require_directive_count "${headers_snippet}" "${headers_file}" \
  'add_header Strict-Transport-Security "max-age=63072000; includeSubDomains" always;' 1 "HSTS policy"
require_absent_directive "${headers_snippet}" "${headers_file}" "preload" "HSTS preload must stay off"
require_directive_count "${headers_snippet}" "${headers_file}" \
  'add_header X-Content-Type-Options "nosniff" always;' 1 "X-Content-Type-Options policy"
require_directive_count "${headers_snippet}" "${headers_file}" \
  'add_header X-Frame-Options "DENY" always;' 1 "X-Frame-Options policy"
require_directive_count "${headers_snippet}" "${headers_file}" \
  "add_header Referrer-Policy \$goat_it_referrer_policy always;" 1 "Referrer-Policy variable"
require_directive_count "${headers_snippet}" "${headers_file}" \
  "add_header Permissions-Policy \$goat_it_permissions_policy always;" 1 "Permissions-Policy variable"
require_directive_count "${headers_snippet}" "${headers_file}" \
  "add_header Content-Security-Policy \$goat_it_csp always;" 1 "CSP variable"

# Proxy policy: explicit HTTP/1.1, bounded timeouts, nginx-owned headers, app CSP untouched.
require_directive_count "${proxy_snippet}" "${proxy_file}" "proxy_connect_timeout 5s;" 1 "proxy connect timeout"
require_directive_count "${proxy_snippet}" "${proxy_file}" "proxy_send_timeout 60s;" 1 "proxy send timeout"
require_directive_count "${proxy_snippet}" "${proxy_file}" "proxy_read_timeout 65s;" 1 "proxy read timeout"
require_directive_count "${proxy_snippet}" "${proxy_file}" "proxy_http_version 1.1;" 1 "proxy HTTP version"
require_directive_count "${proxy_snippet}" "${proxy_file}" 'proxy_set_header Connection "";' 1 "proxy connection header"
require_directive_count "${proxy_snippet}" "${proxy_file}" "proxy_hide_header" 5 "hidden upstream headers"
for header in Strict-Transport-Security X-Content-Type-Options X-Frame-Options Referrer-Policy Permissions-Policy; do
  require_directive_count "${proxy_snippet}" "${proxy_file}" "proxy_hide_header ${header};" 1 "hidden upstream ${header}"
done
require_absent_directive "${proxy_snippet}" "${proxy_file}" "proxy_hide_header Content-Security-Policy;" "the application CSP must pass through"

for snippet in "${NGINX_SNIPPET_FILES[@]}"; do
  require_host_compatible "nginx/snippets/${snippet}" "${SNIPPET_DIR}/${snippet}"
done

default_count=0
for vhost in "${NGINX_VHOST_FILES[@]}"; do
  display="nginx/sites-available/${vhost}"
  file="${VHOST_DIR}/${vhost}"

  require_directive_count "${display}" "${file}" "server_tokens off;" 2 "server_tokens"
  require_directive_count "${display}" "${file}" "include /etc/nginx/snippets/goat-it-tls.conf;" 1 "TLS snippet include"
  require_directive_count "${display}" "${file}" "include /etc/nginx/snippets/goat-it-security-headers.conf;" 1 "security header include"
  require_directive_count "${display}" "${file}" "include /etc/nginx/snippets/goat-it-proxy.conf;" 1 "proxy snippet include"
  require_directive_count "${display}" "${file}" "server_name ${vhost} www.${vhost};" 2 "server names"
  require_directive_count "${display}" "${file}" "listen 443 ssl" 1 "HTTPS listener"
  require_directive_count "${display}" "${file}" "listen 80;" 1 "HTTP listener"
  require_directive_count "${display}" "${file}" "ssl_certificate /etc/letsencrypt/live/goat-it.fr/fullchain.pem;" 1 "certificate"
  require_directive_count "${display}" "${file}" "ssl_certificate_key /etc/letsencrypt/live/goat-it.fr/privkey.pem;" 1 "private key"
  require_directive_count "${display}" "${file}" "proxy_set_header Host ${vhost};" 1 "canonical upstream Host"
  require_directive_count "${display}" "${file}" "proxy_set_header X-Forwarded-For \$remote_addr;" 1 "forwarded-for overwrite"
  require_directive_count "${display}" "${file}" "set \$goat_it_csp " 1 "CSP variable"
  require_directive_count "${display}" "${file}" "set \$goat_it_referrer_policy " 1 "Referrer-Policy variable"
  require_directive_count "${display}" "${file}" "set \$goat_it_permissions_policy " 1 "Permissions-Policy variable"

  if [[ "${vhost}" == api.* ]]; then
    require_directive_count "${display}" "${file}" "set \$goat_it_referrer_policy \"no-referrer\";" 1 "API Referrer-Policy"
    require_directive_count "${display}" "${file}" "set \$goat_it_permissions_policy \"camera=(), microphone=(), geolocation=(), payment=(), usb=()\";" 1 "API Permissions-Policy"
  elif [[ "${vhost}" == admin.* ]]; then
    require_directive_count "${display}" "${file}" "set \$goat_it_referrer_policy \"strict-origin-when-cross-origin\";" 1 "admin Referrer-Policy"
    require_directive_count "${display}" "${file}" "set \$goat_it_permissions_policy \"camera=(), microphone=(), geolocation=()\";" 1 "admin Permissions-Policy"
  else
    require_directive_count "${display}" "${file}" "set \$goat_it_referrer_policy \"strict-origin-when-cross-origin\";" 1 "web Referrer-Policy"
    require_directive_count "${display}" "${file}" "set \$goat_it_permissions_policy \"camera=(), microphone=(), geolocation=(), fullscreen=(), display-capture=()\";" 1 "web Permissions-Policy"
  fi
  if [[ "${vhost}" == admin.* ]]; then
    require_directive_count "${display}" "${file}" "set \$goat_it_csp \"frame-ancestors 'none'; object-src 'none'; base-uri 'self'\";" 1 "admin CSP"
  else
    require_directive_count "${display}" "${file}" "set \$goat_it_csp \"\";" 1 "application CSP ownership"
  fi

  if [[ "${vhost}" == api.* ]]; then
    require_directive_count "${display}" "${file}" "client_max_body_size 512k;" 1 "API body limit"
  else
    require_directive_count "${display}" "${file}" "client_max_body_size 1m;" 1 "web body limit"
  fi

  # add_header at server scope only: any occurrence here drops the shared header list on 1.22.1.
  require_absent_directive "${display}" "${file}" "add_header" "vhosts must not define add_header"
  require_absent_directive "${display}" "${file}" "proxy_add_x_forwarded_for" "client-supplied X-Forwarded-For must not be trusted"
  require_absent_directive "${display}" "${file}" "proxy_set_header Host \$host;" "the upstream Host must be pinned"
  require_absent_directive "${display}" "${file}" "options-ssl-nginx.conf" "the Certbot TLS include must be removed"
  require_absent_directive "${display}" "${file}" "ssl-dhparams.pem" "the Certbot DH parameters must be removed"
  require_absent_directive "${display}" "${file}" "ssl_protocols" "TLS protocols belong to the shared snippet"
  require_absent_directive "${display}" "${file}" "ssl_ciphers" "TLS ciphers belong to the shared snippet"
  require_absent_directive "${display}" "${file}" "ssl_session_" "TLS sessions belong to the shared snippet"
  require_host_compatible "${display}" "${file}"

  # The security and TLS includes must be at server scope, before the first location block.
  security_line="$( (grep -nE '^[[:space:]]*include /etc/nginx/snippets/goat-it-security-headers.conf;' "${file}" | head -n 1 | cut -d: -f1) || true)"
  tls_line="$( (grep -nE '^[[:space:]]*include /etc/nginx/snippets/goat-it-tls.conf;' "${file}" | head -n 1 | cut -d: -f1) || true)"
  first_location="$( (grep -nE '^[[:space:]]*location / \{' "${file}" | head -n 1 | cut -d: -f1) || true)"
  if [[ -z "${security_line}" || -z "${tls_line}" || -z "${first_location}" ]] ||
    (( security_line >= first_location || tls_line >= first_location )); then
    fail "${display}" "the TLS and security snippets must be included at server scope"
  fi

  # The proxy snippet must be inside location /: its proxy_set_header lines accumulate with the
  # vhost's own proxy_set_header lines only on the same level.
  if ! awk '
    /^[[:space:]]*location \/ \{/ { in_location = 1; next }
    in_location && /^[[:space:]]*include \/etc\/nginx\/snippets\/goat-it-proxy.conf;/ { found = 1; exit }
    in_location && /^    }/ { in_location = 0 }
    END { exit !found }
  ' "${file}"; then
    fail "${display}" "the proxy snippet must be included inside location /"
  fi

  count="$(count_directive "${file}" "default_server")"
  default_count=$((default_count + count))
done

if [[ "${default_count}" != "1" ]]; then
  fail "nginx/sites-available" "exactly one managed 443 default_server is required (found ${default_count})"
fi
require_directive_count "nginx/sites-available/goat-it.fr" "${VHOST_DIR}/goat-it.fr" "listen 443 ssl default_server;" 1 "explicit 443 default"
require_absent_directive "nginx/sites-available/admin.goat-it.fr" "${VHOST_DIR}/admin.goat-it.fr" "default_server" "admin is not the default server"

if (( STATUS != 0 )); then
  exit 1
fi
echo "Nginx edge policy is consistent."
