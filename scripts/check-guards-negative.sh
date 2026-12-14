#!/usr/bin/env bash
# shellcheck disable=SC2016  # literal ${...} strings are Compose interpolation, not shell expansion
set -euo pipefail

# Negative tests for the repository guards. Each case mutates a temporary copy and proves the
# matching guard fails for the right reason; a guard that stops catching its invariant is a bug.
# Needs docker compose and jq, so it runs in the local gate and in the validate-compose CI job.

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "${TMP}"' EXIT

STATUS=0
FAILURES=0
OUT=""
ok() { echo "ok - $1"; }
fail() {
  echo "::error::$*"
  FAILURES=$((FAILURES + 1))
}

# Copies only the files the guards read, so a guard cannot accidentally use the real repository.
make_tree() { # destination
  local dest="$1"
  mkdir -p "${dest}/scripts/lib" "${dest}/compose/production" "${dest}/compose/preproduction" \
    "${dest}/env" "${dest}/nginx/sites-available" "${dest}/nginx/snippets" "${dest}/.github/workflows" \
    "${dest}/tests"
  cp "${ROOT}"/scripts/check-consistency.sh "${ROOT}"/scripts/check-env-examples.sh "${dest}/scripts/"
  cp "${ROOT}"/scripts/lib/common.sh "${ROOT}"/scripts/lib/images.sh "${dest}/scripts/lib/"
  cp "${ROOT}/tests/run.sh" "${dest}/tests/"
  cp "${ROOT}"/compose/production/docker-compose.yml "${dest}/compose/production/"
  cp "${ROOT}"/compose/preproduction/docker-compose.yml "${dest}/compose/preproduction/"
  cp "${ROOT}"/env/*.env.example "${dest}/env/"
  cp "${ROOT}"/nginx/sites-available/* "${dest}/nginx/sites-available/"
  cp "${ROOT}"/nginx/snippets/* "${dest}/nginx/snippets/"
  cp "${ROOT}/.github/workflows/validate.yml" "${dest}/.github/workflows/"
}

# Literal replacements without sed -i, so the test works on both GNU and BSD userlands.
replace_literal() { # file old new
  local file="$1" old="$2" new="$3" tmp
  tmp="$(mktemp "${TMP}/mutate.XXXXXX")"
  awk -v old="${old}" -v new="${new}" '
    { pos = index($0, old); if (pos) { $0 = substr($0, 1, pos - 1) new substr($0, pos + length(old)) } print }
  ' "${file}" > "${tmp}"
  mv "${tmp}" "${file}"
}

replace_literal_all() { # file old new
  local file="$1" old="$2" new="$3" tmp
  tmp="$(mktemp "${TMP}/mutate.XXXXXX")"
  awk -v old="${old}" -v new="${new}" '
    {
      while ((pos = index($0, old)) > 0) { $0 = substr($0, 1, pos - 1) new substr($0, pos + length(old)) }
      print
    }
  ' "${file}" > "${tmp}"
  mv "${tmp}" "${file}"
}

replace_first_line() { # file old new
  local file="$1" old="$2" new="$3" tmp
  tmp="$(mktemp "${TMP}/mutate.XXXXXX")"
  awk -v old="${old}" -v new="${new}" '
    BEGIN { done = 0 }
    !done && index($0, old) { pos = index($0, old); $0 = substr($0, 1, pos - 1) new substr($0, pos + length(old)); done = 1 }
    { print }
  ' "${file}" > "${tmp}"
  mv "${tmp}" "${file}"
}

insert_after_service() { # file service line
  local file="$1" service="$2" line="$3" tmp
  tmp="$(mktemp "${TMP}/mutate.XXXXXX")"
  awk -v svc="${service}" -v line="${line}" '
    $0 == "  " svc ":" { print; print line; next }
    { print }
  ' "${file}" > "${tmp}"
  mv "${tmp}" "${file}"
}

insert_after_line() { # file needle line
  local file="$1" needle="$2" line="$3" tmp
  tmp="$(mktemp "${TMP}/mutate.XXXXXX")"
  awk -v needle="${needle}" -v line="${line}" '
    { print }
    index($0, needle) { print line }
  ' "${file}" > "${tmp}"
  mv "${tmp}" "${file}"
}

replace_service_network() { # file service replacement
  local file="$1" service="$2" replacement="$3" tmp
  tmp="$(mktemp "${TMP}/mutate.XXXXXX")"
  awk -v svc="${service}" -v repl="${replacement}" '
    $0 ~ /^  [A-Za-z0-9_-]+:/ { inside = ($0 == "  " svc ":"); in_networks = 0 }
    inside && $0 ~ /^    networks:$/ { in_networks = 1; print; next }
    in_networks && $0 ~ /^      - / { print "      - " repl; in_networks = 0; next }
    { print }
  ' "${file}" > "${tmp}"
  mv "${tmp}" "${file}"
}

run_guard() { # tree script
  set +e
  OUT="$("${TMP}/$1/scripts/$2" 2>&1)"
  STATUS=$?
  set -e
}

expect_success() { # description tree script
  run_guard "$2" "$3"
  if (( STATUS == 0 )); then
    ok "$1"
  else
    fail "$1: guard failed unexpectedly"
    printf '%s\n' "${OUT}" >&2
  fi
}

expect_failure() { # description needle tree script
  local needle="$2"
  run_guard "$3" "$4"
  if (( STATUS == 0 )); then
    fail "$1: guard unexpectedly passed"
  elif [[ "${OUT}" != *"${needle}"* ]]; then
    fail "$1: guard failed without '${needle}'"
    printf '%s\n' "${OUT}" >&2
  else
    ok "$1"
  fi
}

# Replaces `    key: value` inside one service block.
replace_service_key() { # file service key replacement
  local file="$1" service="$2" key="$3" replacement="$4" tmp
  tmp="$(mktemp "${TMP}/mutate.XXXXXX")"
  awk -v svc="${service}" -v key="${key}" -v repl="${replacement}" '
    $0 ~ "^  " svc ":" { inside = 1 }
    inside && $0 ~ "^  [A-Za-z0-9_-]+:" && $0 !~ "^  " svc ":" { inside = 0 }
    inside && $0 ~ ("^    " key ":") { print "    " key ": " repl; next }
    { print }
  ' "${file}" > "${tmp}"
  mv "${tmp}" "${file}"
}

case_tree() { # name
  mkdir -p "${TMP}/$1"
  cp -a "${TMP}/base/." "${TMP}/$1/"
}

make_tree "${TMP}/base"

echo "- positive controls"
case_tree positive
expect_success "consistency guard accepts a clean tree" positive check-consistency.sh
expect_success "env-example guard accepts a clean tree" positive check-env-examples.sh

echo "- strict runtime profile"
case_tree no-mem
replace_service_key "${TMP}/no-mem/compose/production/docker-compose.yml" api mem_limit 0
expect_failure "consistency guard rejects a missing memory limit" "memory/cpu/pid limits" no-mem check-consistency.sh

case_tree not-read-only
replace_service_key "${TMP}/not-read-only/compose/preproduction/docker-compose.yml" web-admin read_only false
expect_failure "consistency guard rejects a writable app root" "read-only" not-read-only check-consistency.sh

case_tree heap-7680
replace_literal "${TMP}/heap-7680/compose/production/docker-compose.yml" '--max-old-space-size=768' '--max-old-space-size=7680'
expect_failure "consistency guard rejects a different heap cap" "NODE_OPTIONS=--max-old-space-size=768" heap-7680 check-consistency.sh

case_tree no-init
replace_service_key "${TMP}/no-init/compose/production/docker-compose.yml" web-game init false
expect_failure "consistency guard rejects a missing init" "init" no-init check-consistency.sh

case_tree not-tmpfs
replace_literal_all "${TMP}/not-tmpfs/compose/production/docker-compose.yml" 'target: /tmp' 'target: /var/tmp'
expect_failure "consistency guard rejects a non-tmpfs app volume" "one sized /tmp tmpfs" not-tmpfs check-consistency.sh

case_tree tmpfs-mode
replace_literal "${TMP}/tmpfs-mode/compose/production/docker-compose.yml" '          mode: 0o1777' '          mode: 1777'
expect_failure "consistency guard rejects a decimal tmpfs mode" "one sized /tmp tmpfs" tmpfs-mode check-consistency.sh

case_tree cap-add
replace_first_line "${TMP}/cap-add/compose/production/docker-compose.yml" '      - ALL' '      - CHOWN'
expect_failure "consistency guard rejects a capability on an app" "cap_drop ALL" cap-add check-consistency.sh

case_tree public-port
replace_literal "${TMP}/public-port/compose/production/docker-compose.yml" '"127.0.0.1:9696:9696"' '"0.0.0.0:9696:9696"'
expect_failure "consistency guard rejects a public port" "ports not bound to 127.0.0.1" public-port check-consistency.sh

case_tree privileged
insert_after_service "${TMP}/privileged/compose/production/docker-compose.yml" api '    privileged: true'
expect_failure "consistency guard rejects a privileged service" "privileged settings" privileged check-consistency.sh

echo "- network segmentation"
case_tree backend-not-internal
replace_literal "${TMP}/backend-not-internal/compose/production/docker-compose.yml" '    internal: true' '    internal: false'
expect_failure "consistency guard rejects a backend with a default route" "backend network must be internal" backend-not-internal check-consistency.sh

case_tree web-admin-on-backend
replace_service_network "${TMP}/web-admin-on-backend/compose/production/docker-compose.yml" web-admin backend
expect_failure "consistency guard rejects a web app on the backend" "web-admin must be attached to the edge network only" web-admin-on-backend check-consistency.sh

case_tree mongodb-on-edge
replace_service_network "${TMP}/mongodb-on-edge/compose/production/docker-compose.yml" mongodb edge
expect_failure "consistency guard rejects MongoDB on the edge" "mongodb must be attached to the backend network only" mongodb-on-edge check-consistency.sh

case_tree backend-trust-proxy
replace_literal "${TMP}/backend-trust-proxy/compose/production/docker-compose.yml" 'TRUST_PROXY: "172.21.0.1"' 'TRUST_PROXY: "172.23.0.1"'
expect_failure "consistency guard rejects the backend gateway in TRUST_PROXY" "TRUST_PROXY (172.23.0.1) != edge gateway (172.21.0.1)" backend-trust-proxy check-consistency.sh

case_tree edge-subnet
replace_literal "${TMP}/edge-subnet/compose/production/docker-compose.yml" 'subnet: 172.21.0.0/16' 'subnet: 172.25.0.0/16'
expect_failure "consistency guard rejects a drifted edge subnet" "edge subnet differs from scripts/lib/common.sh" edge-subnet check-consistency.sh

echo "- MongoDB and CORS"
case_tree mongo-root
replace_literal "${TMP}/mongo-root/compose/production/docker-compose.yml" 'user: "999:999"' 'user: "0:0"'
expect_failure "consistency guard rejects a root MongoDB" "mongodb must run as 999:999" mongo-root check-consistency.sh

case_tree mongo-home
replace_literal "${TMP}/mongo-home/compose/production/docker-compose.yml" '      HOME: "/tmp"' '      HOME: "/data/db"'
expect_failure "consistency guard rejects a healthcheck HOME inside the data volume" "HOME=/tmp" mongo-home check-consistency.sh

case_tree mongo-cache
replace_literal "${TMP}/mongo-cache/compose/production/docker-compose.yml" '--wiredTigerCacheSizeGB' '--cache-disabled'
expect_failure "consistency guard rejects a missing WiredTiger cache cap" "wiredTigerCacheSizeGB" mongo-cache check-consistency.sh

case_tree mongo-no-auth
replace_literal "${TMP}/mongo-no-auth/compose/production/docker-compose.yml" '"--wiredTigerCacheSizeGB", "0.6", "--auth"' '"--wiredTigerCacheSizeGB", "0.6"'
expect_failure "consistency guard rejects MongoDB without --auth" "--auth" mongo-no-auth check-consistency.sh

case_tree mongo-plaintext-root
replace_first_line "${TMP}/mongo-plaintext-root/compose/production/docker-compose.yml" \
  'MONGO_INITDB_ROOT_USERNAME_FILE: "/run/secrets/mongodb_root_username"' \
  'MONGO_INITDB_ROOT_USERNAME: "root"'
expect_failure "consistency guard rejects plaintext MongoDB root credentials" "without plaintext root or application credentials" mongo-plaintext-root check-consistency.sh

case_tree mongo-plaintext-service-root
insert_after_line "${TMP}/mongo-plaintext-service-root/compose/production/docker-compose.yml" \
  'HOME: "/tmp"' '      MONGODB_ROOT_PASSWORD: "plain"'
expect_failure "consistency guard rejects a plaintext root credential on the MongoDB service" "without plaintext root or application credentials" mongo-plaintext-service-root check-consistency.sh

case_tree mongo-application-credentials
insert_after_line "${TMP}/mongo-application-credentials/compose/production/docker-compose.yml" \
  'HOME: "/tmp"' '      MONGODB_USERNAME: "goat-it-app"'
expect_failure "consistency guard rejects application credentials on the MongoDB service" "without plaintext root or application credentials" mongo-application-credentials check-consistency.sh

case_tree mongo-secret-mode
replace_first_line "${TMP}/mongo-secret-mode/compose/production/docker-compose.yml" '        mode: 0400' '        mode: 0444'
expect_failure "consistency guard rejects a readable MongoDB secret" "uid/gid 999 and mode 0400" mongo-secret-mode check-consistency.sh

case_tree mongo-secret-uid
replace_first_line "${TMP}/mongo-secret-uid/compose/production/docker-compose.yml" '        uid: "999"' '        uid: "0"'
expect_failure "consistency guard rejects a root-owned MongoDB secret" "uid/gid 999 and mode 0400" mongo-secret-uid check-consistency.sh

case_tree api-missing-mongo-password
replace_first_line "${TMP}/api-missing-mongo-password/compose/production/docker-compose.yml" \
  '      MONGODB_PASSWORD: "${MONGODB_PASSWORD:?MONGODB_PASSWORD is required}"' \
  '      MONGODB_PASSWORD: ""'
expect_failure "consistency guard rejects an API without MongoDB credentials" "api must receive MONGODB_USERNAME and MONGODB_PASSWORD" api-missing-mongo-password check-consistency.sh

case_tree api-root-credentials
insert_after_line "${TMP}/api-root-credentials/compose/production/docker-compose.yml" \
  'MONGODB_PASSWORD: "${MONGODB_PASSWORD:?MONGODB_PASSWORD is required}"' \
  '      MONGODB_ROOT_PASSWORD: "plain"'
expect_failure "consistency guard rejects root credentials on the API" "api must not receive MongoDB root credentials" api-root-credentials check-consistency.sh

case_tree web-admin-mongo-credentials
insert_after_line "${TMP}/web-admin-mongo-credentials/compose/production/docker-compose.yml" \
  'NUXT_GOAT_IT_API_BASE_URL: "http://goat-it-api-production:9696"' \
  '      MONGODB_USERNAME: "goat-it-app"'
expect_failure "consistency guard rejects MongoDB credentials on web-admin" "web-admin must not receive MongoDB credentials" web-admin-mongo-credentials check-consistency.sh

case_tree wildcard-cors
replace_literal "${TMP}/wildcard-cors/compose/production/docker-compose.yml" \
  'CORS_ORIGIN: "${CORS_ORIGIN:?CORS_ORIGIN is required}"' 'CORS_ORIGIN: "*"'
expect_failure "consistency guard rejects wildcard CORS" "CORS_ORIGIN=https://goat-it.fr" wildcard-cors check-consistency.sh

case_tree latest-tag
replace_literal "${TMP}/latest-tag/compose/production/docker-compose.yml" \
  'antoinezanardi/goat-it-api:${API_TAG:?API_TAG is required}' 'antoinezanardi/goat-it-api:${API_TAG:-latest}'
expect_failure "consistency guard rejects a latest fallback" "API_TAG must be required" latest-tag check-consistency.sh

case_tree commented-tag
printf '\n# ${API_TAG:-latest}\n' >> "${TMP}/commented-tag/compose/production/docker-compose.yml"
expect_success "consistency guard ignores a commented tag fallback" commented-tag check-consistency.sh

case_tree latest-inline-comment
replace_literal "${TMP}/latest-inline-comment/compose/production/docker-compose.yml" \
  'image: "antoinezanardi/goat-it-web-admin:${WEB_ADMIN_TAG:?WEB_ADMIN_TAG is required}"' \
  'image: "antoinezanardi/goat-it-web-admin:latest" # ${WEB_ADMIN_TAG:?WEB_ADMIN_TAG is required}'
expect_failure "consistency guard reads the image line, not an inline comment" "WEB_ADMIN_TAG must be required" latest-inline-comment check-consistency.sh

case_tree hardcoded-test-image
replace_literal "${TMP}/hardcoded-test-image/tests/run.sh" '"${TESTS_DEBIAN_IMAGE}"' \
  '"debian:12@sha256:1d04200c2ece1d4d75a2a6f8e11ebce7d86a2ae28b34bb2c9cbb3ee9f4953e75"'
printf '\n# TESTS_DEBIAN_IMAGE stays documented\n' >> "${TMP}/hardcoded-test-image/tests/run.sh"
expect_failure "consistency guard rejects a numeric hardcoded Debian image" "must not hardcode a Debian image" hardcoded-test-image check-consistency.sh

case_tree hardcoded-test-image-digest
replace_literal "${TMP}/hardcoded-test-image-digest/tests/run.sh" '"${TESTS_DEBIAN_IMAGE}"' \
  '"debian@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"'
printf '\n# TESTS_DEBIAN_IMAGE stays documented\n' >> "${TMP}/hardcoded-test-image-digest/tests/run.sh"
expect_failure "consistency guard rejects a digest-only hardcoded Debian image" "must not hardcode a Debian image" hardcoded-test-image-digest check-consistency.sh

case_tree hardcoded-test-image-other
replace_literal "${TMP}/hardcoded-test-image-other/tests/run.sh" '"${TESTS_DEBIAN_IMAGE}"' \
  '"ubuntu:24.04"'
printf '\n# TESTS_DEBIAN_IMAGE stays documented\n' >> "${TMP}/hardcoded-test-image-other/tests/run.sh"
expect_failure "consistency guard rejects a hardcoded image behind a TESTS_DEBIAN_IMAGE comment" "must pass the TESTS_DEBIAN_IMAGE image argument" hardcoded-test-image-other check-consistency.sh

echo "- env-example guard"
case_tree env-comment
printf '\n# ${COMMENTED_VARIABLE:?}\n' >> "${TMP}/env-comment/compose/preproduction/docker-compose.yml"
expect_success "env-example guard ignores commented variables" env-comment check-env-examples.sh

case_tree env-braced
replace_literal "${TMP}/env-braced/compose/production/docker-compose.yml" \
  'CORS_ORIGIN: "${CORS_ORIGIN:?CORS_ORIGIN is required}"' 'CORS_ORIGIN: "${CORS_ORIGIN}"'
expect_success "env-example guard recognises \${VAR}" env-braced check-env-examples.sh

case_tree env-alternate
replace_literal "${TMP}/env-alternate/compose/production/docker-compose.yml" \
  'CORS_ORIGIN: "${CORS_ORIGIN:?CORS_ORIGIN is required}"' 'CORS_ORIGIN: "${CORS_ORIGIN:+https://example.invalid}"'
expect_success "env-example guard recognises \${VAR:+...}" env-alternate check-env-examples.sh

case_tree env-missing
printf '\nx-probe: "${UNKNOWN_VARIABLE}"\n' >> "${TMP}/env-missing/compose/preproduction/docker-compose.yml"
expect_failure "env-example guard rejects an undocumented variable" "Variables differ from those required" env-missing check-env-examples.sh

case_tree env-missing-mongodb-password
replace_first_line "${TMP}/env-missing-mongodb-password/env/production.env.example" 'MONGODB_PASSWORD=CHANGE_ME' ''
expect_failure "env-example guard rejects a missing MongoDB password variable" "Variables differ from those required" env-missing-mongodb-password check-env-examples.sh

case_tree env-secret-environment
printf '\nsecrets:\n  extra_secret:\n    environment: UNDOCUMENTED_SECRET\n' >> "${TMP}/env-secret-environment/compose/production/docker-compose.yml"
expect_failure "env-example guard recognises a secret environment variable" "Variables differ from those required" env-secret-environment check-env-examples.sh

if (( FAILURES != 0 )); then
  echo "Negative guard tests failed." >&2
  exit 1
fi
echo "All negative guard tests passed."
