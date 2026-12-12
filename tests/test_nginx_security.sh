#!/usr/bin/env bash
# shellcheck source=lib.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

new_sandbox
CHECKER="${REPO}/scripts/check-nginx-security.sh"
ROOT="${SANDBOX}/repo"
mkdir -p "${ROOT}"

reset_nginx() {
  rm -rf "${ROOT:?}/nginx"
  cp -a "${REPO}/nginx" "${ROOT}/nginx"
}

run_checker() {
  run "${CHECKER}" --root "${ROOT}"
}

echo "- good fixture"
reset_nginx
run_checker
assert_status 0 "${STATUS}" "accepts the repository edge policy"
assert_contains "${OUT}" "Nginx edge policy is consistent" "prints the success line"

echo "- a vhost without the TLS snippet is rejected"
reset_nginx
sed -i '\|include /etc/nginx/snippets/goat-it-tls.conf;|d' "${ROOT}/nginx/sites-available/api.goat-it.fr"
run_checker
assert_nonzero "${STATUS}" "rejects a missing TLS include"
assert_contains "${OUT}" "TLS snippet include" "names the missing include"

echo "- a commented-out include does not satisfy the guard"
reset_nginx
sed -i 's|^    include /etc/nginx/snippets/goat-it-tls.conf;|    # include /etc/nginx/snippets/goat-it-tls.conf;|' \
  "${ROOT}/nginx/sites-available/api.goat-it.fr"
run_checker
assert_nonzero "${STATUS}" "rejects a commented include"
assert_contains "${OUT}" "TLS snippet include" "does not count a commented include"

echo "- a comment mentioning add_header is ignored"
reset_nginx
sed -i 's|^    server_tokens off;|    # add_header X-Comment test;\n    server_tokens off;|' \
  "${ROOT}/nginx/sites-available/api.goat-it.fr"
run_checker
assert_status 0 "${STATUS}" "ignores add_header inside a comment"

echo "- a legacy protocol is rejected"
reset_nginx
printf 'ssl_protocols TLSv1.1 TLSv1.2;\n' >> "${ROOT}/nginx/snippets/goat-it-tls.conf"
run_checker
assert_nonzero "${STATUS}" "rejects TLS 1.1"
assert_contains "${OUT}" "ssl_protocols must be exactly" "explains the protocol policy"

echo "- an add_header in a location is rejected"
reset_nginx
sed -i '0,/location \/ {/s//location \/ {\n        add_header X-Test test;/' \
  "${ROOT}/nginx/sites-available/goat-it.fr"
run_checker
assert_nonzero "${STATUS}" "rejects a location-level add_header"
assert_contains "${OUT}" "vhosts must not define add_header" "explains the header inheritance"

echo "- a directive newer than the host nginx is rejected"
reset_nginx
sed -i 's/^    server_tokens off;$/    server_tokens off;\n    add_header_inherit on;/' \
  "${ROOT}/nginx/sites-available/admin.goat-it.fr"
run_checker
assert_nonzero "${STATUS}" "rejects add_header_inherit"
assert_contains "${OUT}" "not available on the host nginx 1.22.1" "names the host version"

echo "- the deprecated listen http2 parameter is rejected"
reset_nginx
sed -i 's/^    listen 443 ssl;$/    listen 443 ssl http2;/' "${ROOT}/nginx/sites-available/staging.goat-it.fr"
run_checker
assert_nonzero "${STATUS}" "rejects listen http2"
assert_contains "${OUT}" "listen ... http2 parameter is deprecated" "explains the replacement"

echo "- spoofable X-Forwarded-For is rejected"
reset_nginx
sed -i "s/X-Forwarded-For \$remote_addr;/X-Forwarded-For \$proxy_add_x_forwarded_for;/" \
  "${ROOT}/nginx/sites-available/staging.goat-it.fr"
run_checker
assert_nonzero "${STATUS}" "rejects the client-supplied forwarded chain"
assert_contains "${OUT}" "client-supplied X-Forwarded-For" "explains the overwrite rule"

echo "- an unpinned upstream Host is rejected"
reset_nginx
sed -i "s/proxy_set_header Host api.goat-it.fr;/proxy_set_header Host \$host;/" \
  "${ROOT}/nginx/sites-available/api.goat-it.fr"
run_checker
assert_nonzero "${STATUS}" "rejects Host \$host"
assert_contains "${OUT}" "upstream Host must be pinned" "explains the Host rule"

echo "- the API body limit is required"
reset_nginx
sed -i '/client_max_body_size 512k;/d' "${ROOT}/nginx/sites-available/api.goat-it.fr"
run_checker
assert_nonzero "${STATUS}" "rejects a missing API body limit"
assert_contains "${OUT}" "API body limit" "names the body limit"

echo "- HSTS must include subdomains"
reset_nginx
sed -i 's/max-age=63072000; includeSubDomains/max-age=63072000/' \
  "${ROOT}/nginx/snippets/goat-it-security-headers.conf"
run_checker
assert_nonzero "${STATUS}" "rejects HSTS without includeSubDomains"
assert_contains "${OUT}" "HSTS policy" "names the HSTS rule"

echo "- every header needs always"
reset_nginx
sed -i '/X-Frame-Options/ s/ always;/;/' "${ROOT}/nginx/snippets/goat-it-security-headers.conf"
run_checker
assert_nonzero "${STATUS}" "rejects a header without always"
assert_contains "${OUT}" "always parameter" "explains the always rule"

echo "- ssl_dhparam is rejected"
reset_nginx
printf 'ssl_dhparam /etc/letsencrypt/ssl-dhparams.pem;\n' >> "${ROOT}/nginx/snippets/goat-it-tls.conf"
run_checker
assert_nonzero "${STATUS}" "rejects ssl_dhparam"
assert_contains "${OUT}" "DHE parameters must not be required" "explains the ECDHE-only profile"

echo "- the wrong 443 default is rejected"
reset_nginx
sed -i 's/^    listen 443 ssl default_server;$/    listen 443 ssl;/' "${ROOT}/nginx/sites-available/goat-it.fr"
sed -i 's/^    listen 443 ssl;$/    listen 443 ssl default_server;/' \
  "${ROOT}/nginx/sites-available/admin.goat-it.fr"
run_checker
assert_nonzero "${STATUS}" "rejects a default on the admin vhost"
assert_contains "${OUT}" "explicit 443 default" "names the default server rule"

echo "- a missing CSP variable is rejected"
reset_nginx
sed -i "/set \$goat_it_csp/d" "${ROOT}/nginx/sites-available/goat-it.fr"
run_checker
assert_nonzero "${STATUS}" "rejects a missing CSP variable"
assert_contains "${OUT}" "CSP variable" "names the missing variable"

echo "- a missing Permissions-Policy variable is rejected"
reset_nginx
sed -i "/set \$goat_it_permissions_policy/d" "${ROOT}/nginx/sites-available/goat-it.fr"
run_checker
assert_nonzero "${STATUS}" "rejects a missing Permissions-Policy variable"
assert_contains "${OUT}" "Permissions-Policy variable" "names the missing policy"

echo "- a first-position DHE cipher is rejected"
reset_nginx
sed -i 's|^ssl_ciphers ECDHE|ssl_ciphers DHE-RSA-AES128-GCM-SHA256:ECDHE|' \
  "${ROOT}/nginx/snippets/goat-it-tls.conf"
run_checker
assert_nonzero "${STATUS}" "rejects a DHE cipher in the first position"
assert_contains "${OUT}" "must not contain DHE suites" "explains the ECDHE-only cipher list"

echo "- a renamed X-Frame-Options header is rejected"
reset_nginx
sed -i 's/X-Frame-Options "DENY"/X-Unrelated "DENY"/' \
  "${ROOT}/nginx/snippets/goat-it-security-headers.conf"
run_checker
assert_nonzero "${STATUS}" "rejects a renamed X-Frame-Options header"
assert_contains "${OUT}" "X-Frame-Options policy" "names the missing header"

echo "- a changed X-Content-Type-Options value is rejected"
reset_nginx
sed -i 's/X-Content-Type-Options "nosniff"/X-Content-Type-Options "sniff"/' \
  "${ROOT}/nginx/snippets/goat-it-security-headers.conf"
run_checker
assert_nonzero "${STATUS}" "rejects a changed X-Content-Type-Options value"
assert_contains "${OUT}" "X-Content-Type-Options policy" "names the changed header value"

echo "- a snippet directive newer than the host nginx is rejected"
reset_nginx
printf 'ssl_certificate_cache max=1000;\n' >> "${ROOT}/nginx/snippets/goat-it-tls.conf"
run_checker
assert_nonzero "${STATUS}" "rejects a snippet directive the host cannot load"
assert_contains "${OUT}" "not available on the host nginx 1.22.1" "names the host version"

echo "- a proxy snippet directive newer than the host nginx is rejected"
reset_nginx
printf 'proxy_pass_trailers on;\n' >> "${ROOT}/nginx/snippets/goat-it-proxy.conf"
run_checker
assert_nonzero "${STATUS}" "rejects a proxy snippet directive the host cannot load"
assert_contains "${OUT}" "not available on the host nginx 1.22.1" "names the host version"

echo "- a comment mentioning a rejected directive is ignored"
reset_nginx
printf '\n# listen 443 ssl http2; is deprecated\n' >> "${ROOT}/nginx/sites-available/goat-it.fr"
run_checker
assert_status 0 "${STATUS}" "ignores a rejected directive inside a comment"

echo "- a quoted first-position DHE cipher is rejected"
reset_nginx
sed -i 's|^ssl_ciphers \(.*\);$|ssl_ciphers "DHE-RSA-AES128-GCM-SHA256:\1";|' \
  "${ROOT}/nginx/snippets/goat-it-tls.conf"
run_checker
assert_nonzero "${STATUS}" "rejects a quoted first-position DHE cipher"
assert_contains "${OUT}" "must not contain DHE suites" "explains the ECDHE-only cipher list"

finish_tests
