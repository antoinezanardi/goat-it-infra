#!/usr/bin/env bash
set -euo pipefail

# CI guard: turns the documented footguns into invariants across Compose, Nginx and the scripts.
# Requires docker compose and jq. Uses the example env files, so it needs no secrets.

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

  # 4. TRUST_PROXY must be the network gateway, or rate limits silently merge all clients.
  trust_proxy="$(jq -r '.services.api.environment.TRUST_PROXY' <<< "${rendered}")"
  gateway="$(jq -r '[.networks[].ipam.config[0].gateway] | first' <<< "${rendered}")"
  [[ "${trust_proxy}" == "${gateway}" ]] || fail "${label}: TRUST_PROXY (${trust_proxy}) != network gateway (${gateway})"

  # 5. Every service has bounded logs and cannot gain privileges.
  unbounded="$(jq -r '.services | to_entries[] | select((.value.logging.options["max-size"] // "") == "" or ((.value.security_opt // []) | index("no-new-privileges:true")) == null) | .key' <<< "${rendered}")"
  [[ -z "${unbounded}" ]] || fail "${label}: missing log limits or no-new-privileges on: ${unbounded}"

  # 6. Every Nginx vhost proxies to the matching Compose port.
  for pair in "${VHOST_API}:${API_PORT}" "${VHOST_WEB_ADMIN}:${WEB_ADMIN_PORT}" "${VHOST_WEB_GAME}:${WEB_GAME_PORT}"; do
    vhost="${pair%%:*}"
    port="${pair##*:}"
    grep -q -F "proxy_pass http://127.0.0.1:${port};" "${REPO_ROOT}/nginx/sites-available/${vhost}" || fail "${label}: nginx/sites-available/${vhost} does not proxy to 127.0.0.1:${port}"
  done
done

# 7. The two environments never share a subnet.
subnets="$(for environment in production preproduction; do
  render "${environment}" | jq -r '.networks[].ipam.config[0].subnet'
done | sort | uniq -d)"
[[ -z "${subnets}" ]] || fail "production and preproduction share the subnet ${subnets}"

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
