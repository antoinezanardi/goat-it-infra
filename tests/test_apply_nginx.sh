#!/usr/bin/env bash
# shellcheck source=lib.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

SCRIPT="${REPO}/scripts/apply-nginx.sh"
AVAILABLE=/etc/nginx/sites-available
ENABLED=/etc/nginx/sites-enabled
SNIPPETS=/etc/nginx/snippets
SNIPPET_NAMES=(goat-it-tls.conf goat-it-security-headers.conf goat-it-proxy.conf)
mkdir -p "${AVAILABLE}" "${ENABLED}" /fake /var/backups

cat > /fake/nginx <<'FAKE'
#!/bin/sh
echo "nginx $*" >> /fake/calls
if [ "$1" = "-t" ] && [ -e /fake/fail ]; then echo "nginx: [emerg] simulated syntax error"; exit 1; fi
if [ "$1" = "-t" ] && [ -e /fake/fail-first ]; then
  rm -f /fake/fail-first
  echo "nginx: [emerg] simulated first-test failure"
  exit 1
fi
exit 0
FAKE
cat > /fake/systemctl <<'FAKE'
#!/bin/sh
echo "systemctl $*" >> /fake/calls
FAKE
chmod +x /fake/nginx /fake/systemctl
export GOAT_IT_TESTING=1 NGINX_BIN=/fake/nginx SYSTEMCTL_BIN=/fake/systemctl

reset_host() {
  rm -rf "${AVAILABLE:?}"/* "${ENABLED:?}"/* "${SNIPPETS:?}" /fake/calls /fake/fail /fake/fail-first /var/backups/goat-it-nginx
}

echo "- first install"
reset_host
run "${SCRIPT}"
assert_status 0 "${STATUS}" "installs the six vhosts"
for vhost in goat-it.fr staging.goat-it.fr admin.goat-it.fr admin.staging.goat-it.fr api.goat-it.fr api.staging.goat-it.fr; do
  assert_symlink "${ENABLED}/${vhost}" "enabled symlink for ${vhost}"
done
for snippet in "${SNIPPET_NAMES[@]}"; do
  assert_file "${SNIPPETS}/${snippet}" "installs shared snippet ${snippet}"
done
assert_contains "$(cat /fake/calls)" "systemctl reload nginx" "reloads nginx after a passing test"

echo "- idempotence and dry-run"
rm -f /fake/calls
run "${SCRIPT}"
assert_contains "${OUT}" "already up to date" "second run changes nothing"
assert_no_file /fake/calls "second run neither tests nor reloads"
run "${SCRIPT}" --dry-run
assert_status 0 "${STATUS}" "dry-run exits 0 when there is no difference"
echo "OLD" > "${AVAILABLE}/api.goat-it.fr"
run "${SCRIPT}" --dry-run
assert_status 1 "${STATUS}" "dry-run exits 1 when files differ (like diff)"

echo "- staged apply with --only"
reset_host
run "${SCRIPT}" --only admin.staging.goat-it.fr
assert_status 0 "${STATUS}" "installs only the selected vhost"
assert_symlink "${ENABLED}/admin.staging.goat-it.fr" "enables the selected vhost"
assert_no_file "${AVAILABLE}/admin.goat-it.fr" "does not install the other vhosts"
assert_no_file "${ENABLED}/goat-it.fr" "does not enable the other vhosts"
for snippet in "${SNIPPET_NAMES[@]}"; do
  assert_file "${SNIPPETS}/${snippet}" "always installs shared snippet ${snippet} with --only"
done
run "${SCRIPT}" --only unknown.vhost
assert_status 2 "${STATUS}" "rejects an unknown vhost"
assert_contains "${OUT}" "Unknown vhost: unknown.vhost" "names the unknown vhost"
echo "OLD" > "${AVAILABLE}/admin.goat-it.fr"
run "${SCRIPT}" --dry-run --only admin.goat-it.fr
assert_status 1 "${STATUS}" "dry-run with --only reports a selected difference"

echo "- a failed --only apply restores only the selected vhost"
reset_host
echo "OLD-CONTENT" > "${AVAILABLE}/admin.goat-it.fr"
ln -s "${AVAILABLE}/admin.goat-it.fr" "${ENABLED}/admin.goat-it.fr"
touch /fake/fail
run "${SCRIPT}" --only admin.goat-it.fr
assert_nonzero "${STATUS}" "reports the failure"
assert_status "OLD-CONTENT" "$(cat "${AVAILABLE}/admin.goat-it.fr")" "restores the selected vhost"
assert_no_file "${AVAILABLE}/admin.staging.goat-it.fr" "leaves other vhosts untouched"
assert_no_file "${SNIPPETS}/goat-it-tls.conf" "removes snippets that did not exist before"
rm -f /fake/fail

echo "- nginx backup retention"
reset_host
mkdir -p /var/backups/goat-it-nginx
for i in $(seq -w 1 12); do
  mkdir -p "/var/backups/goat-it-nginx/20260101T0000${i}Z"
done
run "${SCRIPT}"
assert_status 0 "${STATUS}" "applies with old snapshots present"
COUNT="$(find /var/backups/goat-it-nginx -mindepth 1 -maxdepth 1 -type d | wc -l | tr -d ' ')"
assert_status 10 "${COUNT}" "keeps the ten newest snapshots"

echo "- failed nginx -t restores the previous state (regression test)"
reset_host
echo "OLD-CONTENT" > "${AVAILABLE}/api.goat-it.fr"
chmod 600 "${AVAILABLE}/api.goat-it.fr"
ln -s "${AVAILABLE}/api.goat-it.fr" "${ENABLED}/api.goat-it.fr"
touch /fake/fail
run "${SCRIPT}"
assert_nonzero "${STATUS}" "reports the failure"
assert_contains "${OUT}" "restoring previous files" "announces the rollback"
assert_status "OLD-CONTENT" "$(cat "${AVAILABLE}/api.goat-it.fr")" "restores the previous vhost content"
assert_status "600" "$(stat -c '%a' "${AVAILABLE}/api.goat-it.fr")" "restores the previous vhost mode"
assert_no_file "${AVAILABLE}/goat-it.fr" "removes vhosts that did not exist before"
assert_no_file "${ENABLED}/goat-it.fr" "removes symlinks that did not exist before"
assert_symlink "${ENABLED}/api.goat-it.fr" "keeps the previous symlink"
assert_no_file "${SNIPPETS}/goat-it-tls.conf" "removes snippets that did not exist before"
assert_not_contains "$(cat /fake/calls)" "systemctl reload nginx" "does not reload when the restored config still fails nginx -t"

echo "- a failed apply reloads when the restored config passes nginx -t"
reset_host
echo "OLD-CONTENT" > "${AVAILABLE}/api.goat-it.fr"
ln -s "${AVAILABLE}/api.goat-it.fr" "${ENABLED}/api.goat-it.fr"
touch /fake/fail-first
run "${SCRIPT}"
assert_nonzero "${STATUS}" "reports the failure"
assert_contains "${OUT}" "restoring previous files" "announces the rollback"
assert_status "OLD-CONTENT" "$(cat "${AVAILABLE}/api.goat-it.fr")" "restores the previous vhost content"
assert_contains "$(cat /fake/calls)" "systemctl reload nginx" "reloads after a passing restore"
rm -f /fake/fail-first

echo "- safety refusals"
reset_host
echo "regular file" > "${ENABLED}/api.goat-it.fr"
run "${SCRIPT}"
assert_nonzero "${STATUS}" "refuses to replace a non-symlink in sites-enabled"
assert_contains "${OUT}" "Refusing to replace non-symlink" "explains why"
reset_host
unset GOAT_IT_TESTING
run "${SCRIPT}"
assert_contains "${OUT}" "/usr/sbin/nginx" "ignores NGINX_BIN overrides outside the test suite"

finish_tests
