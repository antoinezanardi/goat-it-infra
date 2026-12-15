#!/usr/bin/env bash
set -euo pipefail

# CI guard: turns the documented footguns into invariants across Compose, Nginx and the scripts.
# Requires docker compose, jq and awk. Uses the example env files, so it needs no secrets.

# shellcheck source=lib/common.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib/common.sh"
# shellcheck source=lib/images.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib/images.sh"

STATUS=0
fail() {
  echo "::error::$*"
  STATUS=1
}

render() {
  docker compose --env-file "${REPO_ROOT}/env/$1.env.example" -f "${REPO_ROOT}/compose/$1/docker-compose.yml" config --format json
}

for snippet in "${NGINX_SNIPPET_FILES[@]}"; do
  [[ -f "${REPO_ROOT}/nginx/snippets/${snippet}" ]] || fail "missing shared Nginx snippet nginx/snippets/${snippet}"
done

# The test image lives in scripts/lib/images.sh so Renovate can own it while the preset ignores
# tests/. A hardcoded image in tests/run.sh would silently escape the dependency updates, whatever
# the form (named/numeric tag, tag+digest or digest-only).
[[ -n "${TESTS_DEBIAN_IMAGE:-}" ]] || fail "scripts/lib/images.sh must define TESTS_DEBIAN_IMAGE"
# The docker image argument must be the variable itself: a literal image plus a comment that
# mentions TESTS_DEBIAN_IMAGE must not pass.
grep -Eq '^[[:space:]]*"\$[{]TESTS_DEBIAN_IMAGE[}]"[[:space:]]*\\?$' "${REPO_ROOT}/tests/run.sh" \
  || fail "tests/run.sh must pass the TESTS_DEBIAN_IMAGE image argument"
if grep -Eq 'debian[@:]' < <(grep -vE '^[[:space:]]*#' "${REPO_ROOT}/tests/run.sh"); then
  fail "tests/run.sh must not hardcode a Debian image"
fi

for environment in production preproduction; do
  load_environment "${environment}"
  rendered="$(render "${environment}")"
  label="${environment}"

  # 1. Published ports are loopback only; MongoDB publishes nothing.
  exposed="$(jq -r '.services | to_entries[] | .key as $s | (.value.ports // [])[] | select(.host_ip != "127.0.0.1") | "\($s):\(.published)"' <<< "${rendered}")"
  [[ -z "${exposed}" ]] || fail "${label}: ports not bound to 127.0.0.1: ${exposed}"
  [[ "$(jq '(.services.mongodb.ports // []) | length' <<< "${rendered}")" == "0" ]] || fail "${label}: mongodb must not publish ports"

  # 2. No privilege escalation or host access hidden in a Compose change.
  risky="$(jq -r '.services | to_entries[] | select(.value.privileged == true or .value.network_mode == "host" or .value.pid == "host" or .value.ipc == "host" or ((.value.cap_add // []) | length) > 0 or ((.value.volumes // []) | map(select(.type == "bind" and (.source == "/" or .source == "/var/run/docker.sock" or .source == "/run/docker.sock"))) | length) > 0) | .key' <<< "${rendered}")"
  [[ -z "${risky}" ]] || fail "${label}: privileged settings or host mounts on: ${risky}"

  # 3. Compose matches the single source of truth in scripts/lib/common.sh.
  [[ "$(jq -r '.services.api.ports[0].published' <<< "${rendered}")" == "${API_PORT}" ]] || fail "${label}: api port differs from scripts/lib/common.sh"
  [[ "$(jq -r '.services["web-admin"].ports[0].published' <<< "${rendered}")" == "${WEB_ADMIN_PORT}" ]] || fail "${label}: web-admin port differs from scripts/lib/common.sh"
  [[ "$(jq -r '.services["web-game"].ports[0].published' <<< "${rendered}")" == "${WEB_GAME_PORT}" ]] || fail "${label}: web-game port differs from scripts/lib/common.sh"
  [[ "$(jq -r '.services.mongodb.container_name' <<< "${rendered}")" == "${MONGO_CONTAINER}" ]] || fail "${label}: mongodb container name differs from scripts/lib/common.sh"
  [[ "$(jq -r '.services.api.container_name' <<< "${rendered}")" == "${API_CONTAINER}" ]] || fail "${label}: api container name differs from scripts/lib/common.sh"
  [[ "$(jq -r '.services["web-admin"].container_name' <<< "${rendered}")" == "${WEB_ADMIN_CONTAINER}" ]] || fail "${label}: web-admin container name differs from scripts/lib/common.sh"
  [[ "$(jq -r '.services["web-game"].container_name' <<< "${rendered}")" == "${WEB_GAME_CONTAINER}" ]] || fail "${label}: web-game container name differs from scripts/lib/common.sh"
  [[ "$(jq -r '.name' <<< "${rendered}")" == "${PROJECT_NAME}" ]] || fail "${label}: Compose project name differs from scripts/lib/common.sh"

  # 3b. Every per-environment vhost is part of the managed Nginx file list.
  for vhost in "${VHOST_API}" "${VHOST_WEB_ADMIN}" "${VHOST_WEB_GAME}"; do
    [[ " ${NGINX_VHOST_FILES[*]} " == *" ${vhost} "* ]] || fail "${label}: ${vhost} is not in NGINX_VHOST_FILES"
  done

  # 3c. The edge and backend networks match scripts/lib/common.sh, and the services are attached
  # exactly where they belong: web apps on the edge only, MongoDB on the internal backend only.
  [[ "$(jq -r '.networks.edge.name // empty' <<< "${rendered}")" == "${EDGE_NETWORK_NAME}" ]] \
    || fail "${label}: edge network name differs from scripts/lib/common.sh"
  [[ "$(jq -r '.networks.edge.driver // empty' <<< "${rendered}")" == "bridge" ]] \
    || fail "${label}: edge network must use the bridge driver"
  [[ "$(jq -r '.networks.edge.ipam.config[0].subnet // empty' <<< "${rendered}")" == "${EDGE_SUBNET}" ]] \
    || fail "${label}: edge subnet differs from scripts/lib/common.sh"
  [[ "$(jq -r '.networks.edge.ipam.config[0].gateway // empty' <<< "${rendered}")" == "${EDGE_GATEWAY}" ]] \
    || fail "${label}: edge gateway differs from scripts/lib/common.sh"
  [[ "$(jq -r '.networks.backend.name // empty' <<< "${rendered}")" == "${BACKEND_NETWORK_NAME}" ]] \
    || fail "${label}: backend network name differs from scripts/lib/common.sh"
  [[ "$(jq -r '.networks.backend.driver // empty' <<< "${rendered}")" == "bridge" ]] \
    || fail "${label}: backend network must use the bridge driver"
  [[ "$(jq -r '.networks.backend.internal // false' <<< "${rendered}")" == "true" ]] \
    || fail "${label}: backend network must be internal"
  [[ "$(jq -r '.networks.backend.ipam.config[0].subnet // empty' <<< "${rendered}")" == "${BACKEND_SUBNET}" ]] \
    || fail "${label}: backend subnet differs from scripts/lib/common.sh"
  [[ "$(jq -r '.networks.backend.ipam.config[0].gateway // empty' <<< "${rendered}")" == "${BACKEND_GATEWAY}" ]] \
    || fail "${label}: backend gateway differs from scripts/lib/common.sh"

  api_networks="$(jq -r '.services.api.networks | keys | sort | join(",")' <<< "${rendered}")"
  [[ "${api_networks}" == "backend,edge" ]] \
    || fail "${label}: api must be attached to the edge and backend networks (found: ${api_networks})"
  for service in web-admin web-game; do
    service_networks="$(jq -r --arg service "${service}" '.services[$service].networks | keys | sort | join(",")' <<< "${rendered}")"
    [[ "${service_networks}" == "edge" ]] \
      || fail "${label}: ${service} must be attached to the edge network only (found: ${service_networks})"
  done
  mongo_networks="$(jq -r '.services.mongodb.networks | keys | sort | join(",")' <<< "${rendered}")"
  [[ "${mongo_networks}" == "backend" ]] \
    || fail "${label}: mongodb must be attached to the backend network only (found: ${mongo_networks})"

  # 4. TRUST_PROXY must be the edge network gateway: that is the peer the host Nginx reaches
  # through the published port. The internal backend gateway must never be trusted.
  trust_proxy="$(jq -r '.services.api.environment.TRUST_PROXY' <<< "${rendered}")"
  [[ "${trust_proxy}" == "${EDGE_GATEWAY}" ]] \
    || fail "${label}: TRUST_PROXY (${trust_proxy}) != edge gateway (${EDGE_GATEWAY})"
  [[ "${trust_proxy}" != "${BACKEND_GATEWAY}" ]] \
    || fail "${label}: TRUST_PROXY must not trust the internal backend gateway"

  # 5. Every service has bounded logs, cannot gain privileges and declares the runtime profile.
  profile_missing="$(jq -r '
    .services | to_entries[] |
    select(
      ((.value.logging.options["max-size"] // "") == "") or
      (((.value.security_opt // []) | index("no-new-privileges:true")) == null) or
      ((((.value.mem_limit // "0") | tonumber) <= 0)) or
      (((.value.cpus // 0) | tonumber) <= 0) or
      (((.value.pids_limit // 0) | tonumber) <= 0) or
      ((.value.init // false) != true) or
      ((.value.stop_grace_period // "") == "")
    ) | .key' <<< "${rendered}")"
  [[ -z "${profile_missing}" ]] || fail "${label}: missing log limits, no-new-privileges, memory/cpu/pid limits, init or stop grace period on: ${profile_missing}"

  # 5b. Application containers are unprivileged, read-only and only have a bounded /tmp tmpfs.
  # Compose stores tmpfs.mode as the decimal value of the octal mode: 0o1777 == 1023.
  app_profile="$(jq -r '
    .services | to_entries[] | select(.key != "mongodb") |
    select(
      (.value.read_only != true) or
      (.value.user != "1000:1000") or
      (((.value.cap_drop // []) | index("ALL")) == null) or
      (((.value.cap_add // []) | length) > 0) or
      (([.value.volumes[]? | select(.type != "tmpfs" or .target != "/tmp")] | length) > 0) or
      (([.value.volumes[]? | select(.type == "tmpfs" and .target == "/tmp" and .tmpfs.mode == 1023 and ((.tmpfs.size // "0") | tonumber) > 0)] | length) != 1)
    ) | .key' <<< "${rendered}")"
  [[ -z "${app_profile}" ]] || fail "${label}: app containers must be read-only, user 1000:1000, cap_drop ALL, without bind/named volumes and with one sized /tmp tmpfs (mode 0o1777): ${app_profile}"

  # 5c. MongoDB starts unprivileged, needs no capability and only mounts its named data volume.
  mongo_profile="$(jq -r '
    .services.mongodb |
    select(
      (.user != "999:999") or
      (.environment.HOME != "/tmp") or
      (((.cap_drop // []) | index("ALL")) == null) or
      (((.cap_add // []) | length) > 0) or
      (([.volumes[]? | select(.type == "bind")] | length) > 0) or
      (([.volumes[]? | select(.type == "volume" and .target == "/data/db")] | length) != 1) or
      (([.command[]? | select(. == "--wiredTigerCacheSizeGB")] | length) != 1) or
      (([.command[]? | select(. == "0.6")] | length) != 1) or
      (([.command[]? | select(. == "--auth")] | length) != 1)
    ) | "mongodb"' <<< "${rendered}")"
  [[ -z "${mongo_profile}" ]] || fail "${label}: mongodb must run as 999:999 with HOME=/tmp, cap_drop ALL, without cap_add or bind mounts, and with --wiredTigerCacheSizeGB 0.6 --auth"

  # 5c-bis. MongoDB authenticates with the root credentials delivered through two environment-backed
  # secret files owned by uid/gid 999 (mode 0400), referenced through the image's _FILE variables.
  mongo_auth_profile="$(jq -r --arg service "mongodb" '
    . as $root |
    .services.mongodb as $mongo |
    (($mongo.healthcheck.test // []) | join(" ")) as $healthcheck |
    $mongo |
    select(
      (($root.secrets.mongodb_root_username.environment // "") != "MONGODB_ROOT_USERNAME") or
      (($root.secrets.mongodb_root_password.environment // "") != "MONGODB_ROOT_PASSWORD") or
      (([$root.secrets | keys[]] | sort) != ["mongodb_root_password", "mongodb_root_username"]) or
      (.environment.MONGO_INITDB_ROOT_USERNAME_FILE // "") != "/run/secrets/mongodb_root_username" or
      (.environment.MONGO_INITDB_ROOT_PASSWORD_FILE // "") != "/run/secrets/mongodb_root_password" or
      (.environment | has("MONGO_INITDB_ROOT_USERNAME") or has("MONGO_INITDB_ROOT_PASSWORD") or has("MONGODB_ROOT_USERNAME") or has("MONGODB_ROOT_PASSWORD") or has("MONGODB_USERNAME") or has("MONGODB_PASSWORD")) or
      (([.secrets[]? | select(.source == "mongodb_root_username" and .target == "mongodb_root_username" and .uid == "999" and .gid == "999" and .mode == "0400")] | length) != 1) or
      (([.secrets[]? | select(.source == "mongodb_root_password" and .target == "mongodb_root_password" and .uid == "999" and .gid == "999" and .mode == "0400")] | length) != 1) or
      (([.secrets[]?] | length) != 2) or
      (($healthcheck | contains("/run/secrets/mongodb_root_username")) | not) or
      (($healthcheck | contains("/run/secrets/mongodb_root_password")) | not)
    ) | $service' <<< "${rendered}")"
  [[ -z "${mongo_auth_profile}" ]] || fail "${label}: mongodb must use its root credentials through the two environment secrets, _FILE variables, uid/gid 999 and mode 0400, without plaintext root or application credentials"

  other_secrets_services="$(jq -r '.services | to_entries[] | select(.key != "mongodb" and ((.value.secrets // []) | length) > 0) | .key' <<< "${rendered}")"
  [[ -z "${other_secrets_services}" ]] || fail "${label}: only mongodb may mount secrets (found: ${other_secrets_services})"

  # 5c-ter. The API receives the least-privilege application credentials; the web containers never do.
  api_mongo_credentials="$(jq -r '.services.api.environment | select((.MONGODB_USERNAME // "") != "" and (.MONGODB_PASSWORD // "") != "") | "ok"' <<< "${rendered}")"
  [[ "${api_mongo_credentials}" == "ok" ]] || fail "${label}: api must receive MONGODB_USERNAME and MONGODB_PASSWORD"
  api_root_credentials="$(jq -r '.services.api.environment | to_entries[] | select(.key | test("^MONGODB_ROOT_")) | .key' <<< "${rendered}")"
  [[ -z "${api_root_credentials}" ]] || fail "${label}: api must not receive MongoDB root credentials (found: ${api_root_credentials})"
  for service in web-admin web-game; do
    web_mongo_credentials="$(jq -r --arg service "${service}" '.services[$service].environment | to_entries[] | select(.key | test("^MONGODB_")) | .key' <<< "${rendered}")"
    [[ -z "${web_mongo_credentials}" ]] || fail "${label}: ${service} must not receive MongoDB credentials (found: ${web_mongo_credentials})"
  done

  # 5d. The API has an explicit heap cap and the environment's public CORS origin (never "*").
  api_profile="$(jq -r --arg cors "${CORS_ORIGIN}" '
    .services.api |
    select(
      ((((.environment.NODE_OPTIONS // "") | split(" ")) | index("--max-old-space-size=768")) == null) or
      (.environment.CORS_ORIGIN != $cors)
    ) | "api"' <<< "${rendered}")"
  [[ -z "${api_profile}" ]] || fail "${label}: api needs NODE_OPTIONS=--max-old-space-size=768 and CORS_ORIGIN=${CORS_ORIGIN}"

  # 5e. Production must never fall back to a mutable or literal tag. Each service's own image line
  # is checked, so a token left in a comment or on another line cannot satisfy the guard.
  if [[ "${environment}" == "production" ]]; then
    production_compose="${REPO_ROOT}/compose/production/docker-compose.yml"
    for pair in "api:API_TAG" "web-admin:WEB_ADMIN_TAG" "web-game:WEB_GAME_TAG"; do
      service="${pair%%:*}"
      tag_key="${pair##*:}"
      image_line="$(awk -v svc="  ${service}:" '
        $0 == svc { inside = 1; next }
        inside && /^  [A-Za-z0-9_-]+:/ { inside = 0 }
        inside && /^    image:/ { sub(/[[:space:]]#.*/, ""); print; exit }
      ' "${production_compose}")"
      [[ -n "${image_line}" ]] || fail "${label}: missing image line for ${service}"
      [[ "${image_line}" == *"\${${tag_key}:?"* ]] \
        || fail "${label}: ${tag_key} must be required with \${${tag_key}:?} on the ${service} image"
      [[ "${image_line}" != *":latest"* && "${image_line}" != *":-latest"* ]] \
        || fail "${label}: ${service} images must not use latest"
    done
  fi

  # 6. Every Nginx vhost proxies to the matching Compose port.
  for pair in "${VHOST_API}:${API_PORT}" "${VHOST_WEB_ADMIN}:${WEB_ADMIN_PORT}" "${VHOST_WEB_GAME}:${WEB_GAME_PORT}"; do
    vhost="${pair%%:*}"
    port="${pair##*:}"
    grep -q -F "proxy_pass http://127.0.0.1:${port};" "${REPO_ROOT}/nginx/sites-available/${vhost}" || fail "${label}: nginx/sites-available/${vhost} does not proxy to 127.0.0.1:${port}"
  done
done

# 7. The two environments never share or overlap a subnet, including their internal backend.
environment_subnets=()
while IFS= read -r subnet; do
  [[ -n "${subnet}" ]] && environment_subnets+=("${subnet}")
done < <(for environment in production preproduction; do
  render "${environment}" | jq -r '.networks | to_entries[] | .value.ipam.config[0].subnet'
done)
if ! python3 -c '
import ipaddress
import sys

networks = [ipaddress.ip_network(subnet, strict=False) for subnet in sys.argv[1:]]
for index, first in enumerate(networks):
    for second in networks[index + 1:]:
        if first.overlaps(second):
            print(f"{first} overlaps {second}")
            sys.exit(1)
' "${environment_subnets[@]}"; then
  fail "production and preproduction subnets overlap"
fi

# 8. Both environments pin the same MongoDB image: a patch release moves both stacks together.
mongo_pins="$(for environment in production preproduction; do
  render "${environment}" | jq -r '.services.mongodb.image'
done | sort -u)"
[[ "$(wc -l <<< "${mongo_pins}")" -eq 1 ]] \
  || fail "production and preproduction pin different MongoDB images: ${mongo_pins//$'\n'/ }"
[[ -n "${mongo_pins}" && "${mongo_pins}" == *"@sha256:"* ]] \
  || fail "MongoDB image must be pinned by tag and digest: ${mongo_pins:-<empty>}"

# 9. The Gitleaks CLI pin, its CI pin and the image tag must stay identical: Renovate can advance
# one without the other, and the pre-commit fallback would then differ from CI.
image_tag="${GITLEAKS_IMAGE#*:}"
image_tag="${image_tag%%@*}"
[[ "${image_tag}" == "v${GITLEAKS_VERSION}" ]] \
  || fail "scripts/lib/images.sh: GITLEAKS_IMAGE tag ${image_tag} != v${GITLEAKS_VERSION}"
ci_gitleaks_version="$(sed -n 's/^[[:space:]]*GITLEAKS_VERSION:[[:space:]]*"\([^"]*\)".*$/\1/p' "${REPO_ROOT}/.github/workflows/validate.yml")"
[[ "${ci_gitleaks_version}" == "${GITLEAKS_VERSION}" ]] \
  || fail ".github/workflows/validate.yml: GITLEAKS_VERSION '${ci_gitleaks_version}' != '${GITLEAKS_VERSION}'"

[[ "${STATUS}" -ne 0 ]] || echo "Compose, Nginx, script constants and pinned tools are consistent."
exit "${STATUS}"
