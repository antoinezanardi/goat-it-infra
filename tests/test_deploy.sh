#!/usr/bin/env bash
# shellcheck disable=SC2030,SC2031  # rotation and common.sh probes run in subshells on purpose
# shellcheck source=lib.sh
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

new_sandbox
STACK="${REPO}/scripts/deploy-stack.sh"
SERVICE="${REPO}/scripts/deploy-service.sh"

# The backup stamp has one-second resolution and the deploy tests run several backups in a row.
# Use an incrementing clock for the stamp so a collision test cannot make a deploy flaky.
cat > "${SANDBOX}/bin/date" <<'FAKE'
#!/usr/bin/env bash
if [[ "$*" == "-u +%Y%m%dT%H%M%SZ" ]]; then
  counter="${SANDBOX}/date.count"
  n=0
  [[ -f "${counter}" ]] && n="$(cat "${counter}")"
  n=$((n + 1))
  echo "${n}" > "${counter}"
  printf '20260101T%06dZ\n' "${n}"
else
  /bin/date "$@"
fi
FAKE
chmod +x "${SANDBOX}/bin/date"

# Delegating stat: one case makes `file_mode` fail for the secrets directory, everything else is
# real, so the other deploy checks keep reading their metadata.
cat > "${SANDBOX}/bin/stat" <<'FAKE'
#!/usr/bin/env bash
if [[ -n "${FAKE_STAT_UNREADABLE_DIR:-}" && "${!#}" == "${FAKE_STAT_UNREADABLE_DIR}" ]]; then
  exit 1
fi
exec /usr/bin/stat "$@"
FAKE
chmod +x "${SANDBOX}/bin/stat"

echo "- secret file guards"
run "${STACK}" production
assert_nonzero "${STATUS}" "refuses a missing secrets file"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "REJECTED env=production reason=insecure-secrets file=production.env detail=missing-or-unreadable" "audits a missing secrets file"
write_secrets production 644
run "${STACK}" production
assert_nonzero "${STATUS}" "refuses a world-readable secrets file"
assert_contains "${OUT}" "expected 600" "explains how to fix the mode"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "REJECTED env=production reason=insecure-secrets file=production.env detail=mode" "audits an insecure mode"
write_secrets production 600
sed -i 's/^ADMIN_API_KEY=.*/ADMIN_API_KEY=replace-with-admin-api-key/' "${GOAT_IT_SECRETS_DIR}/production.env"
run "${STACK}" production
assert_nonzero "${STATUS}" "refuses placeholder values"
assert_contains "${OUT}" "ADMIN_API_KEY" "names the offending variable"
assert_not_contains "${OUT}" "replace-with-admin-api-key" "never prints the secret value"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "REJECTED env=production reason=placeholder keys=ADMIN_API_KEY" "audits a placeholder without its value"
write_secrets production 600
sed -i 's/^API_TAG=.*/API_TAG=v0.0.0/' "${GOAT_IT_SECRETS_DIR}/production.env"
run "${STACK}" production
assert_nonzero "${STATUS}" "refuses the v0.0.0 placeholder tag"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "REJECTED env=production reason=placeholder keys=API_TAG" "audits the placeholder tag"
write_secrets production 600
sed -i 's/^API_TAG=.*/API_TAG=v0.0.01/' "${GOAT_IT_SECRETS_DIR}/production.env"
run "${STACK}" production
assert_status 0 "${STATUS}" "does not treat v0.0.01 as the v0.0.0 placeholder"
write_secrets production 600
chmod 777 "${GOAT_IT_SECRETS_DIR}"
run "${STACK}" production
assert_nonzero "${STATUS}" "refuses a group/other-writable secrets directory"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "REJECTED env=production reason=insecure-secrets file=production.env detail=directory-mode" "audits an unsafe secrets directory"
chmod 700 "${GOAT_IT_SECRETS_DIR}"
FAKE_STAT_UNREADABLE_DIR="${GOAT_IT_SECRETS_DIR}" run "${STACK}" production
assert_nonzero "${STATUS}" "refuses a secrets directory whose mode cannot be read"
assert_contains "${OUT}" "not usable as a secret file (directory-mode-unreadable)" "explains the unreadable directory mode"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "REJECTED env=production reason=insecure-secrets file=production.env detail=directory-mode-unreadable" "audits an unreadable directory mode"

echo "- API key and CORS validation"
write_secrets production 600
sed -i "s/^GAME_API_KEY=.*/GAME_API_KEY=$(printf 'x%.0s' {1..30})a/" "${GOAT_IT_SECRETS_DIR}/production.env"
run "${STACK}" production
assert_nonzero "${STATUS}" "refuses identical admin and game keys"
assert_contains "${OUT}" "must differ" "explains that the keys must differ"
assert_not_contains "${OUT}" "$(printf 'x%.0s' {1..30})a" "never prints the shared key"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "REJECTED env=production reason=equal-api-keys keys=ADMIN_API_KEY,GAME_API_KEY" "audits equal keys without their values"

write_secrets production 600
sed -i "s/^API_KEY_HMAC_SECRET=.*/API_KEY_HMAC_SECRET=$(printf 'x%.0s' {1..31})/" "${GOAT_IT_SECRETS_DIR}/production.env"
run "${STACK}" production
assert_nonzero "${STATUS}" "refuses a short HMAC secret"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "REJECTED env=production reason=weak-api-key key=API_KEY_HMAC_SECRET" "audits a short HMAC secret"

write_secrets production 600
sed -i "s/^ADMIN_API_KEY=.*/ADMIN_API_KEY=$(printf 'x%.0s' {1..23})/" "${GOAT_IT_SECRETS_DIR}/production.env"
run "${STACK}" production
assert_nonzero "${STATUS}" "refuses a short admin key"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "REJECTED env=production reason=weak-api-key key=ADMIN_API_KEY" "audits a short admin key"

write_secrets production 600
sed -i "s/^GAME_API_KEY=.*/GAME_API_KEY=$(printf 'y%.0s' {1..23})/" "${GOAT_IT_SECRETS_DIR}/production.env"
run "${STACK}" production
assert_nonzero "${STATUS}" "refuses a short game key"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "REJECTED env=production reason=weak-api-key key=GAME_API_KEY" "audits a short game key"

for empty_form in 'ADMIN_API_KEY=' 'ADMIN_API_KEY=""' "ADMIN_API_KEY=''" 'export ADMIN_API_KEY=' 'ADMIN_API_KEY= # comment'; do
  write_secrets production 600
  sed -i "s|^ADMIN_API_KEY=.*|${empty_form}|" "${GOAT_IT_SECRETS_DIR}/production.env"
  # Only the record from this attempt may satisfy the assertion below.
  : > "${GOAT_IT_STATE_DIR}/deploy-history.log"
  run "${STACK}" production
  assert_nonzero "${STATUS}" "refuses ${empty_form}"
  assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "REJECTED env=production reason=empty-value keys=ADMIN_API_KEY" "audits ${empty_form} as an empty value"
done

write_secrets production 600
prefix="$(printf 'p%.0s' {1..28})"
sed -i "s|^ADMIN_API_KEY=.*|ADMIN_API_KEY=\"${prefix} # admin\"|" "${GOAT_IT_SECRETS_DIR}/production.env"
sed -i "s|^GAME_API_KEY=.*|GAME_API_KEY=\"${prefix} # game\"|" "${GOAT_IT_SECRETS_DIR}/production.env"
run "${STACK}" production
assert_status 0 "${STATUS}" "keeps a quoted # inside an API key"

write_secrets production 600
# The literal ${...} must reach the env file so validate_api_keys can refuse it.
# shellcheck disable=SC2016
sed -i 's|^ADMIN_API_KEY=.*|ADMIN_API_KEY=${GAME_API_KEY:-abcdefghijklmnopqrstuvwxyz}|' "${GOAT_IT_SECRETS_DIR}/production.env"
run "${STACK}" production
assert_nonzero "${STATUS}" "refuses an interpolated API key"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "REJECTED env=production reason=api-key-not-literal key=ADMIN_API_KEY" "audits an interpolated key by name"
assert_not_contains "${OUT}" "abcdefghijklmnopqrstuvwxyz" "never prints the rejected expression"

write_secrets production 600
sed -i 's/^ADMIN_API_KEY=.*/ADMIN_API_KEY="CHANGE_ME"/' "${GOAT_IT_SECRETS_DIR}/production.env"
run "${STACK}" production
assert_nonzero "${STATUS}" "refuses a quoted placeholder"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "REJECTED env=production reason=placeholder keys=ADMIN_API_KEY" "audits a quoted placeholder"

write_secrets production 600
sed -i 's|^CORS_ORIGIN=.*|CORS_ORIGIN=*|' "${GOAT_IT_SECRETS_DIR}/production.env"
run "${STACK}" production
assert_nonzero "${STATUS}" "refuses a wildcard CORS origin"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "REJECTED env=production reason=invalid-cors-origin key=CORS_ORIGIN" "audits a wildcard CORS origin without its value"

write_secrets production 600
sed -i 's|^CORS_ORIGIN=.*|CORS_ORIGIN=https://staging.goat-it.fr|' "${GOAT_IT_SECRETS_DIR}/production.env"
run "${STACK}" production
assert_nonzero "${STATUS}" "refuses another environment's CORS origin"
assert_contains "${OUT}" "https://goat-it.fr" "names the expected production origin"
assert_not_contains "${OUT}" "https://staging.goat-it.fr" "never prints the rejected CORS origin"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "REJECTED env=production reason=invalid-cors-origin key=CORS_ORIGIN" "audits a cross-environment CORS origin"
run "${SERVICE}" production web-admin
assert_nonzero "${STATUS}" "the service deploy also refuses another environment's CORS origin"
write_secrets production 600

echo "- MongoDB credential validation"
write_secrets production 600
sed -i "s/^MONGODB_ROOT_PASSWORD=.*/MONGODB_ROOT_PASSWORD=$(printf 'r%.0s' {1..31})/" "${GOAT_IT_SECRETS_DIR}/production.env"
run "${STACK}" production
assert_nonzero "${STATUS}" "refuses a short MongoDB root password"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "REJECTED env=production reason=weak-mongodb-credential key=MONGODB_ROOT_PASSWORD" "audits a short MongoDB root password by name"
assert_not_contains "${OUT}" "$(printf 'r%.0s' {1..31})" "never prints the MongoDB password"

write_secrets production 600
sed -i "s/^MONGODB_PASSWORD=.*/MONGODB_PASSWORD=$(printf 'x%.0s' {1..40})/" "${GOAT_IT_SECRETS_DIR}/production.env"
run "${STACK}" production
assert_nonzero "${STATUS}" "refuses equal root and application MongoDB passwords"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "REJECTED env=production reason=equal-mongodb-passwords keys=MONGODB_ROOT_PASSWORD,MONGODB_PASSWORD" "audits equal MongoDB passwords without values"

write_secrets production 600
sed -i "s/^MONGODB_USERNAME=.*/MONGODB_USERNAME=goat-it-root/" "${GOAT_IT_SECRETS_DIR}/production.env"
run "${STACK}" production
assert_nonzero "${STATUS}" "refuses equal root and application MongoDB usernames"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "REJECTED env=production reason=equal-mongodb-users keys=MONGODB_ROOT_USERNAME,MONGODB_USERNAME" "audits equal MongoDB usernames"

write_secrets production 600
# shellcheck disable=SC2016
sed -i 's|^MONGODB_PASSWORD=.*|MONGODB_PASSWORD=${MONGODB_ROOT_PASSWORD:-abcdefghijklmnopqrstuvwxyz}|' "${GOAT_IT_SECRETS_DIR}/production.env"
run "${STACK}" production
assert_nonzero "${STATUS}" "refuses an interpolated MongoDB password"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "REJECTED env=production reason=mongodb-credential-not-literal key=MONGODB_PASSWORD" "audits an interpolated MongoDB password by name"
assert_not_contains "${OUT}" "abcdefghijklmnopqrstuvwxyz" "never prints the rejected MongoDB password expression"

write_secrets production 600
sed -i "s/^MONGODB_USERNAME=.*/MONGODB_USERNAME=bad user/" "${GOAT_IT_SECRETS_DIR}/production.env"
run "${STACK}" production
assert_nonzero "${STATUS}" "refuses an invalid MongoDB username"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "REJECTED env=production reason=invalid-mongodb-username key=MONGODB_USERNAME" "audits an invalid MongoDB username without its value"
assert_not_contains "${OUT}" "bad user" "never prints the invalid MongoDB username"

write_secrets production 600
sed -i 's/^MONGODB_ROOT_USERNAME=.*/MONGODB_ROOT_USERNAME=CHANGE_ME/' "${GOAT_IT_SECRETS_DIR}/production.env"
run "${STACK}" production
assert_nonzero "${STATUS}" "refuses a MongoDB username placeholder"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "REJECTED env=production reason=placeholder keys=MONGODB_ROOT_USERNAME" "audits a MongoDB placeholder by name"
run "${SERVICE}" production web-admin
assert_nonzero "${STATUS}" "the service deploy also validates MongoDB credentials"
write_secrets production 600

echo "- argument validation"
run "${STACK}"
assert_status 2 "${STATUS}" "deploy-stack requires an environment"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "REJECTED env=unknown reason=invalid-arguments" "audits missing arguments"
run "${STACK}" staging
assert_status 2 "${STATUS}" "deploy-stack rejects an unknown environment"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "REJECTED env=unknown reason=invalid-environment" "audits an unknown environment"
run "${SERVICE}" production mongodb
assert_status 2 "${STATUS}" "deploy-service rejects an unsupported service"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "REJECTED env=production reason=invalid-service" "audits an unsupported service"
run "${SERVICE}" production api 'bad tag;rm'
assert_status 2 "${STATUS}" "deploy-service rejects an unsafe tag"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "REJECTED env=production reason=invalid-tag service=api" "audits an unsafe tag without its value"

echo "- production tag policy"
rm -f "${GOAT_IT_STATE_DIR}/production.images.env"
run "${SERVICE}" production api develop
assert_status 2 "${STATUS}" "rejects develop for production"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "REJECTED env=production reason=production-tag-policy" "audits a non-semver production tag"
run "${SERVICE}" production api latest
assert_status 2 "${STATUS}" "rejects latest for production"
sed -i 's/^API_TAG=.*/API_TAG=latest/' "${GOAT_IT_SECRETS_DIR}/production.env"
run "${STACK}" production
assert_nonzero "${STATUS}" "rejects latest in the production secrets file"
assert_contains "${OUT}" "vX.Y.Z" "explains the production tag policy"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "REJECTED env=production reason=production-tag-policy service=api" "audits the effective production tag refusal"
write_secrets production 600

echo "- deploy-stack"
: > "${FAKE_DOCKER_LOG}"
run "${STACK}" production
assert_status 0 "${STATUS}" "deploys with valid secrets"
LOG="$(cat "${FAKE_DOCKER_LOG}")"
assert_contains "${LOG}" "up -d --remove-orphans" "runs compose up"
assert_before "docker network ls" "up -d --remove-orphans" "runs the subnet preflight before the stack"
assert_contains "${LOG}" "--wait --wait-timeout 180" "waits for container healthchecks"
assert_not_contains "${LOG}" " pull " "does not pull by default"
assert_not_contains "${LOG}" " down" "never runs compose down"
assert_contains "${LOG}" "migrate-mongo status" "runs the migration status preview"
assert_contains "${LOG}" "migrate-mongo up" "applies migrations"
assert_contains "${LOG}" "configs/migrations/migrate-mongo.config.mjs" "uses the migration config"
assert_before "mongodump" "run --rm --no-deps api" "backs up before migrating"
assert_before "run --rm --no-deps api" "up -d --remove-orphans" "migrates before recreating the stack"
: > "${FAKE_DOCKER_LOG}"
run "${STACK}" --pull production
assert_contains "$(cat "${FAKE_DOCKER_LOG}")" "pull api web-admin web-game" "--pull pulls only the three app images (never mongodb)"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "deploy-stack ok env=production" "writes an audit trail"
if grep -qE 'service=mongodb image=mongo:[^ ]+@sha256:[0-9a-f]+@sha256:' "${GOAT_IT_STATE_DIR}/deploy-history.log"; then
  ko "does not append a second digest to a pinned MongoDB image"
else
  ok "does not append a second digest to a pinned MongoDB image"
fi

echo "- a legacy MongoDB network is reattached before backups and migrations"
: > "${FAKE_DOCKER_LOG}"
: > "${GOAT_IT_STATE_DIR}/deploy-history.log"
FAKE_MONGO_NETWORKS='{"goat-it-network-production":{}}' run "${STACK}" production
assert_status 0 "${STATUS}" "deploys after reattaching MongoDB"
assert_contains "$(cat "${FAKE_DOCKER_LOG}")" "up -d --no-deps --wait --wait-timeout 120 mongodb" "recreates MongoDB alone on the new network"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "network-migration mongodb env=production target=goat-it-production-backend" "audits the network migration"
assert_before "mongodump" "up -d --no-deps" "backs up before reattaching MongoDB"
assert_before "up -d --no-deps" "run --rm --no-deps api" "reattaches MongoDB before migrating"

echo "- a failed MongoDB reattachment stops before the migration"
: > "${FAKE_DOCKER_LOG}"
: > "${GOAT_IT_STATE_DIR}/deploy-history.log"
FAKE_MONGO_NETWORKS='{"goat-it-network-production":{}}' \
  FAKE_DOCKER_FAIL_ON="up -d --no-deps --wait --wait-timeout 120 mongodb" \
  run "${STACK}" production
assert_nonzero "${STATUS}" "stops when MongoDB cannot be reattached"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "network-migration FAILED env=production target=goat-it-production-backend" "audits the failed reattachment"
assert_not_contains "$(cat "${FAKE_DOCKER_LOG}")" "run --rm --no-deps api" "does not start the migration container"

echo "- MongoDB authentication is enabled after the verified backup"
rm -f "${SANDBOX}/mongo-auth-enabled"
: > "${FAKE_DOCKER_LOG}"
: > "${GOAT_IT_STATE_DIR}/deploy-history.log"
write_secrets production 600
FAKE_MONGO_AUTH_DISABLED=1 run "${STACK}" production
assert_status 0 "${STATUS}" "deploys after enabling MongoDB authentication"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "auth-migration mongodb env=production target=scram" "audits the authentication migration"
assert_before "mongodump" "up -d --no-deps" "backs up before enabling authentication"
assert_before "up -d --no-deps" "run --rm --no-deps api" "enables authentication before migrating"
assert_contains "$(cat "${FAKE_DOCKER_LOG}")" "up -d --no-deps --wait --wait-timeout 120 mongodb" "recreates MongoDB alone with --auth"
assert_contains "$(cat "${FAKE_DOCKER_LOG}")" "mongodump --db goat-it" "dumps the legacy instance without credentials"
LEGACY_DUMP_INVOCATION="$(grep -F 'mongodump --db goat-it' "${FAKE_DOCKER_LOG}" | tail -n 1)"
assert_not_contains "${LEGACY_DUMP_INVOCATION}" "-e MONGODB_ROOT_PASSWORD" "does not pass root credentials to the legacy dump"

echo "- an authentication migration refuses when the users are missing"
rm -f "${SANDBOX}/mongo-auth-enabled"
: > "${FAKE_DOCKER_LOG}"
: > "${GOAT_IT_STATE_DIR}/deploy-history.log"
FAKE_MONGO_AUTH_DISABLED=1 FAKE_MONGODB_USERS_MISSING=1 run "${STACK}" production
assert_nonzero "${STATUS}" "refuses to enable authentication without the configured users"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "auth-migration refused env=production reason=users-missing" "audits the missing users refusal"
assert_not_contains "$(cat "${FAKE_DOCKER_LOG}")" "mongodump" "does not back up before refusing the user check"
assert_not_contains "$(cat "${FAKE_DOCKER_LOG}")" "up -d --no-deps" "does not recreate MongoDB without users"

echo "- an authentication migration refuses mismatched credentials"
rm -f "${SANDBOX}/mongo-auth-enabled"
: > "${FAKE_DOCKER_LOG}"
: > "${GOAT_IT_STATE_DIR}/deploy-history.log"
FAKE_MONGO_AUTH_DISABLED=1 FAKE_MONGODB_USERS_ROOT_PASSWORD_MISMATCH=1 run "${STACK}" production
assert_nonzero "${STATUS}" "refuses when the root password does not match"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "auth-migration refused env=production reason=credentials-mismatch" "audits the credential mismatch refusal"
assert_not_contains "$(cat "${FAKE_DOCKER_LOG}")" "mongodump" "does not back up before refusing mismatched credentials"
assert_not_contains "$(cat "${FAKE_DOCKER_LOG}")" "up -d --no-deps" "does not recreate MongoDB with mismatched credentials"
rm -f "${SANDBOX}/mongo-auth-enabled"
: > "${FAKE_DOCKER_LOG}"
: > "${GOAT_IT_STATE_DIR}/deploy-history.log"
FAKE_MONGO_AUTH_DISABLED=1 FAKE_MONGODB_USERS_APP_PASSWORD_MISMATCH=1 run "${STACK}" production
assert_nonzero "${STATUS}" "refuses when the application password does not match"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "auth-migration refused env=production reason=credentials-mismatch" "audits the application credential mismatch refusal"
assert_not_contains "$(cat "${FAKE_DOCKER_LOG}")" "mongodump" "does not back up before refusing the app credential mismatch"
assert_not_contains "$(cat "${FAKE_DOCKER_LOG}")" "up -d --no-deps" "does not recreate MongoDB with app credential mismatch"

echo "- an authentication migration fails closed when credentials cannot be verified"
rm -f "${SANDBOX}/mongo-auth-enabled"
: > "${FAKE_DOCKER_LOG}"
: > "${GOAT_IT_STATE_DIR}/deploy-history.log"
FAKE_MONGO_AUTH_DISABLED=1 FAKE_MONGODB_USERS_UNVERIFIED=1 run "${STACK}" production
assert_nonzero "${STATUS}" "refuses when credentials cannot be verified"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "auth-migration refused env=production reason=users-unverified" "audits the unverified credentials refusal"
assert_not_contains "$(cat "${FAKE_DOCKER_LOG}")" "mongodump" "does not back up before refusing unverified credentials"
assert_not_contains "$(cat "${FAKE_DOCKER_LOG}")" "up -d --no-deps" "does not recreate MongoDB with unverified credentials"

echo "- a failed authentication migration stops before the migration"
rm -f "${SANDBOX}/mongo-auth-enabled"
: > "${FAKE_DOCKER_LOG}"
: > "${GOAT_IT_STATE_DIR}/deploy-history.log"
FAKE_MONGO_AUTH_DISABLED=1 \
  FAKE_DOCKER_FAIL_ON="up -d --no-deps --wait --wait-timeout 120 mongodb" \
  run "${STACK}" production
assert_nonzero "${STATUS}" "stops when MongoDB cannot be recreated with --auth"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "auth-migration FAILED env=production target=scram" "audits the failed authentication migration"
assert_not_contains "$(cat "${FAKE_DOCKER_LOG}")" "run --rm --no-deps api" "does not start the migration container after a failed recreation"

echo "- tag state: a service deploy survives a later config deploy"
: > "${FAKE_DOCKER_LOG}"
run "${SERVICE}" production api v1.2.3
assert_status 0 "${STATUS}" "deploys one service with an explicit tag"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/production.images.env")" "API_TAG=v1.2.3" "records the deployed tag"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/production.images.env")" "API_DIGEST=sha256:$(printf 'a%.0s' {1..64})" "records the deployed digest"
assert_contains "$(cat "${FAKE_DOCKER_LOG}")" "run --rm --no-deps api" "runs migrations for an API service deploy"
assert_before "run --rm --no-deps api" "up -d --no-deps" "migrates before recreating the API"
: > "${FAKE_DOCKER_LOG}"
run "${STACK}" production
LOG="$(cat "${FAKE_DOCKER_LOG}")"
assert_contains "${LOG}" "--env-file ${GOAT_IT_STATE_DIR}/production.images.env" "config deploy loads the recorded tags"
run "${SERVICE}" production api v1.2.4
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/production.images.env")" "API_TAG=v1.2.4" "a newer tag replaces the old one"
assert_not_contains "$(cat "${GOAT_IT_STATE_DIR}/production.images.env")" "v1.2.3" "no stale tag is left behind"
run "${SERVICE}" production api
assert_status 0 "${STATUS}" "deploys without an explicit tag"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/production.images.env")" "API_TAG=v1.2.4" "records the effective tag without an argument"
# An inherited tag must not override the recorded state when no explicit tag is passed.
API_TAG=v9.9.9
export API_TAG
run "${SERVICE}" production api
unset API_TAG
assert_status 0 "${STATUS}" "deploys with an inherited tag and no argument"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/production.images.env")" "API_TAG=v1.2.4" "an inherited tag does not override the recorded state"

echo "- recorded digests block a moved production image"
sed -i 's/^API_DIGEST=.*/API_DIGEST=sha256:deadbeef/' "${GOAT_IT_STATE_DIR}/production.images.env"
run "${STACK}" production
assert_nonzero "${STATUS}" "refuses a digest mismatch in production"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "image-digest refused env=production service=api" "audits the refused digest"
GOAT_IT_ALLOW_IMAGE_DRIFT=1 run "${STACK}" production
assert_status 0 "${STATUS}" "allows a deliberate image move with the override"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "image-digest allowed env=production service=api" "audits the override"
run "${SERVICE}" production api
assert_status 0 "${STATUS}" "restores the recorded digest with a service deploy"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/production.images.env")" "API_DIGEST=sha256:$(printf 'a%.0s' {1..64})" "a healthy service deploy records the current digest"

echo "- an unresolved production digest stops the deploy before recreating"
: > "${FAKE_DOCKER_LOG}"
FAKE_DOCKER_IMAGE_INSPECT_FAIL=1 run "${SERVICE}" production api v1.2.5
assert_nonzero "${STATUS}" "refuses a production deploy without a resolved digest"
assert_not_contains "$(cat "${FAKE_DOCKER_LOG}")" "up -d --no-deps" "does not recreate without a digest"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "REJECTED env=production reason=digest-unresolved service=api" "audits the unresolved digest"
assert_not_contains "$(cat "${GOAT_IT_STATE_DIR}/production.images.env")" "v1.2.5" "does not record an unresolved tag"

echo "- migrations are API-only"
: > "${FAKE_DOCKER_LOG}"
run "${SERVICE}" production web-admin
assert_status 0 "${STATUS}" "deploys web-admin without migrations"
assert_not_contains "$(cat "${FAKE_DOCKER_LOG}")" "migrate-mongo" "does not run migrations for web-admin"

echo "- migration failures stop the deploy"
: > "${FAKE_DOCKER_LOG}"
FAKE_DOCKER_FAIL_ON="run --rm --no-deps api" run "${STACK}" production
assert_nonzero "${STATUS}" "fails when the stack migration fails"
assert_not_contains "$(cat "${FAKE_DOCKER_LOG}")" "up -d --remove-orphans" "does not recreate the stack after a failed migration"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "migrate FAILED" "audits a failed migration"
: > "${FAKE_DOCKER_LOG}"
FAKE_DOCKER_FAIL_ON="run --rm --no-deps api" run "${SERVICE}" production api v7.7.7
assert_nonzero "${STATUS}" "fails when an API service migration fails"
assert_not_contains "$(cat "${GOAT_IT_STATE_DIR}/production.images.env")" "v7.7.7" "does not record a tag after a failed migration"
assert_not_contains "$(cat "${FAKE_DOCKER_LOG}")" "up -d --no-deps" "does not recreate the API after a failed migration"

echo "- failed deployments do not change recorded state"
FAKE_DOCKER_FAIL_ON="up -d --no-deps" run "${SERVICE}" production api v9.9.9
assert_nonzero "${STATUS}" "propagates a compose failure"
assert_not_contains "$(cat "${GOAT_IT_STATE_DIR}/production.images.env")" "v9.9.9" "does not record a tag that failed to deploy"
FAKE_CURL_FAIL=1 run "${SERVICE}" production api v8.8.8
assert_nonzero "${STATUS}" "fails when the health check fails"
assert_not_contains "$(cat "${GOAT_IT_STATE_DIR}/production.images.env")" "v8.8.8" "does not record a tag that is unhealthy"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "deploy-service FAILED" "audits the failure"

echo "- automatic rollback after a failed gate"
: > "${GOAT_IT_STATE_DIR}/deploy-history.log"
: > "${FAKE_DOCKER_LOG}"
rm -f "${SANDBOX}/curl.count" "${SANDBOX}/docker-fail-once"
FAKE_DOCKER_FAIL_ON="__never__" FAKE_CURL_FAIL=0 FAKE_CURL_FAIL_FIRST_N=10 FAKE_MIGRATION_PENDING=0 \
  run "${SERVICE}" production api v10.0.0
assert_nonzero "${STATUS}" "fails the deploy after the gate"
assert_status 2 "$(grep -c 'up -d --no-deps' "${FAKE_DOCKER_LOG}")" "recreates the failed service and then rolls back"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "rollback start env=production service=api" "audits the rollback start"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "rollback ok env=production service=api" "audits the successful rollback"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "@sha256:" "records digest-pinned references"
assert_not_contains "$(cat "${GOAT_IT_STATE_DIR}/production.images.env" 2>/dev/null)" "v10.0.0" "does not record the failed tag"

echo "- a failed rollback is loud and leaves the state alone"
: > "${GOAT_IT_STATE_DIR}/deploy-history.log"
: > "${FAKE_DOCKER_LOG}"
rm -f "${SANDBOX}/curl.count"
FAKE_DOCKER_FAIL_ON="__never__" FAKE_CURL_FAIL=1 FAKE_CURL_FAIL_FIRST_N=0 FAKE_MIGRATION_PENDING=0 \
  run "${SERVICE}" production api v11.0.0
assert_nonzero "${STATUS}" "fails when the rollback also fails"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "rollback FAILED env=production service=api" "audits the failed rollback"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "reason=health" "records the rollback failure reason"
assert_not_contains "$(cat "${GOAT_IT_STATE_DIR}/production.images.env" 2>/dev/null)" "v11.0.0" "does not record the failed tag after a failed rollback"

echo "- failures before recreate never roll back"
: > "${GOAT_IT_STATE_DIR}/deploy-history.log"
: > "${FAKE_DOCKER_LOG}"
FAKE_DOCKER_FAIL_ON="pull api" FAKE_CURL_FAIL=0 FAKE_CURL_FAIL_FIRST_N=0 FAKE_MIGRATION_PENDING=0 \
  run "${SERVICE}" production api v12.0.0
assert_nonzero "${STATUS}" "fails when the image pull fails"
assert_not_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "rollback" "does not roll back when nothing was recreated"
assert_status 0 "$(grep -c 'up -d --no-deps' "${FAKE_DOCKER_LOG}")" "does not recreate the service"

echo "- API rollback is skipped after a migration"
: > "${GOAT_IT_STATE_DIR}/deploy-history.log"
: > "${FAKE_DOCKER_LOG}"
rm -f "${SANDBOX}/curl.count"
FAKE_DOCKER_FAIL_ON="__never__" FAKE_CURL_FAIL=1 FAKE_CURL_FAIL_FIRST_N=0 FAKE_MIGRATION_PENDING=1 \
  run "${SERVICE}" production api v13.0.0
assert_nonzero "${STATUS}" "fails the deploy after a migration"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "rollback skipped env=production service=api reason=migrations-applied applied=1" "skips the API rollback after a migration"
assert_not_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "rollback start" "does not start a rollback after a migration"
assert_status 1 "$(grep -c 'up -d --no-deps' "${FAKE_DOCKER_LOG}")" "does not recreate the API after a migration"
assert_not_contains "$(cat "${GOAT_IT_STATE_DIR}/production.images.env" 2>/dev/null)" "v13.0.0" "does not record the failed tag after a migration"

echo "- rollback covers web-admin"
: > "${GOAT_IT_STATE_DIR}/deploy-history.log"
: > "${FAKE_DOCKER_LOG}"
rm -f "${SANDBOX}/curl.count"
FAKE_DOCKER_FAIL_ON="__never__" FAKE_CURL_FAIL=0 FAKE_CURL_FAIL_FIRST_N=10 FAKE_MIGRATION_PENDING=0 \
  run "${SERVICE}" production web-admin v2.0.0
assert_nonzero "${STATUS}" "fails a web-admin deploy after the gate"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "rollback ok env=production service=web-admin" "rolls back web-admin"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "previous=antoinezanardi/goat-it-web-admin:v1.0.0@sha256:" "pins the web-admin digest"
assert_not_contains "$(cat "${GOAT_IT_STATE_DIR}/production.images.env")" "v2.0.0" "does not record the failed web-admin tag"

echo "- MongoDB image change guard"
rm -f "${GOAT_IT_STATE_DIR}/production.images.env"
write_secrets production 600
run "${STACK}" production
assert_status 0 "${STATUS}" "accepts an unchanged MongoDB image"
# Same tag with a different digest: a moved tag must still count as a change.
CHANGED_MONGO="mongo:9.0.9@sha256:$(printf 'f%.0s' {1..64})"
: > "${FAKE_DOCKER_LOG}"
FAKE_COMPOSE_MONGO_IMAGE="${CHANGED_MONGO}" run "${STACK}" --pull production
assert_nonzero "${STATUS}" "refuses an unplanned MongoDB image change"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "mongodb-change refused env=production" "audits the refused MongoDB change"
assert_not_contains "$(cat "${FAKE_DOCKER_LOG}")" "pull api web-admin web-game" "does not pull before the MongoDB check"
assert_not_contains "$(cat "${FAKE_DOCKER_LOG}")" "mongodump" "does not back up before the MongoDB check"
assert_not_contains "$(cat "${FAKE_DOCKER_LOG}")" "run --rm --no-deps api" "does not migrate before the MongoDB check"
assert_not_contains "$(cat "${FAKE_DOCKER_LOG}")" "up -d --remove-orphans" "does not recreate the stack after a refused MongoDB change"
FAKE_COMPOSE_MONGO_IMAGE="${CHANGED_MONGO}" GOAT_IT_ALLOW_MONGODB_CHANGE=1 run "${STACK}" production
assert_status 0 "${STATUS}" "allows a planned MongoDB image change with the override"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "mongodb-change allowed env=production" "audits the MongoDB override"

echo "- MongoDB absent starts MongoDB alone, then backs up and migrates before the stack"
rm -f "${SANDBOX}/mongo-started"
: > "${GOAT_IT_STATE_DIR}/deploy-history.log"
: > "${FAKE_DOCKER_LOG}"
FAKE_NO_MONGO_CONTAINER=1 run "${STACK}" production
assert_status 0 "${STATUS}" "reaches the health gate on a fresh host"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "mongodb-change skipped env=production reason=no-mongodb-container" "audits the absent MongoDB container"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "migrate skipped env=production reason=no-mongodb-container" "audits the first-boot probe"
assert_contains "$(cat "${FAKE_DOCKER_LOG}")" "up -d --no-deps --wait --wait-timeout 120 mongodb" "starts MongoDB alone first"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "mongodb-app-user env=production action=created" "provisions the application user on first boot"
assert_before "up -d --no-deps" "mongodump" "starts MongoDB before the first backup"
assert_before "mongodump" "run --rm --no-deps api" "backs up before migrating"
assert_before "run --rm --no-deps api" "up -d --remove-orphans" "migrates before the full stack"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "migrate ok env=production" "applies the initial migrations"
assert_contains "$(cat "${FAKE_DOCKER_LOG}")" "migrate-mongo up" "runs migrate-mongo up"

echo "- a retry provisions a missing application user before migrating"
: > "${FAKE_DOCKER_LOG}"
: > "${GOAT_IT_STATE_DIR}/deploy-history.log"
FAKE_MONGODB_APP_USER_MISSING=1 run "${STACK}" production
assert_status 0 "${STATUS}" "deploys when the application user is missing on an authenticated MongoDB"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "mongodb-app-user env=production action=created" "provisions the missing application user before migrating"
assert_before "createUser" "mongodump" "provisions the application user before the backup"
assert_before "createUser" "run --rm --no-deps api" "provisions the application user before migrating"
: > "${GOAT_IT_STATE_DIR}/deploy-history.log"
run "${STACK}" production
assert_status 0 "${STATUS}" "deploys with an existing application user"
assert_not_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "mongodb-app-user" "leaves an existing application user untouched"

echo "- a failed first backup stops the first boot"
rm -f "${SANDBOX}/mongo-started"
: > "${GOAT_IT_STATE_DIR}/deploy-history.log"
: > "${FAKE_DOCKER_LOG}"
FAKE_NO_MONGO_CONTAINER=1 FAKE_MONGODUMP_MODE=corrupt run "${STACK}" production
assert_nonzero "${STATUS}" "stops when the first backup is corrupt"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "migrate FAILED env=production" "audits the failed first backup"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "step=backup" "names the backup step"
assert_not_contains "$(cat "${FAKE_DOCKER_LOG}")" "up -d --remove-orphans" "does not start the full stack"
rm -f "${SANDBOX}/mongo-started"

echo "- an API service deploy refuses a first boot"
rm -f "${SANDBOX}/mongo-started"
: > "${GOAT_IT_STATE_DIR}/deploy-history.log"
: > "${FAKE_DOCKER_LOG}"
FAKE_NO_MONGO_CONTAINER=1 run "${SERVICE}" production api v1.2.6
assert_nonzero "${STATUS}" "refuses an API deploy without MongoDB"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "migrate refused env=production reason=no-mongodb-container" "audits the refused first boot"
assert_not_contains "$(cat "${FAKE_DOCKER_LOG}")" "up -d --no-deps" "does not recreate the API"
assert_not_contains "$(cat "${FAKE_DOCKER_LOG}")" "migrate-mongo" "does not migrate without MongoDB"
rm -f "${SANDBOX}/mongo-started"

echo "- a service deploy refuses the legacy network layout"
: > "${FAKE_DOCKER_LOG}"
: > "${GOAT_IT_STATE_DIR}/deploy-history.log"
FAKE_API_NETWORKS='{"goat-it-network-production":{}}' run "${SERVICE}" production api v1.2.6
assert_nonzero "${STATUS}" "refuses a service deploy before the stack applies the network split"
assert_contains "${OUT}" "run deploy-stack.sh" "tells the operator to apply the stack layout"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "network-layout refused env=production reason=legacy-api-network" "audits the network-layout refusal"
assert_not_contains "$(cat "${FAKE_DOCKER_LOG}")" "up -d --no-deps" "does not recreate a service on the new networks"

echo "- an unreadable API layout fails closed"
: > "${FAKE_DOCKER_LOG}"
: > "${GOAT_IT_STATE_DIR}/deploy-history.log"
FAKE_API_INSPECT_FAIL=1 FAKE_DOCKER_PS_NAMES=goat-it-api-production run "${SERVICE}" production api v1.2.6
assert_nonzero "${STATUS}" "refuses a service deploy it cannot verify"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "network-layout refused env=production reason=api-inspect-failed" "audits the failed API inspection"
assert_not_contains "$(cat "${FAKE_DOCKER_LOG}")" "pull" "refuses before pulling"
assert_not_contains "$(cat "${FAKE_DOCKER_LOG}")" "up -d --no-deps" "does not recreate a service it cannot verify"

echo "- a service deploy refuses an absent API container"
: > "${FAKE_DOCKER_LOG}"
: > "${GOAT_IT_STATE_DIR}/deploy-history.log"
FAKE_API_INSPECT_FAIL=1 FAKE_DOCKER_PS_NAMES="" run "${SERVICE}" production api v1.2.6
assert_nonzero "${STATUS}" "refuses a service deploy without an API container"
assert_contains "${OUT}" "run deploy-stack.sh" "tells the operator to apply the stack layout"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "network-layout refused env=production reason=api-container-absent" "audits the absent API container"
assert_not_contains "$(cat "${FAKE_DOCKER_LOG}")" "pull" "refuses before pulling"
assert_not_contains "$(cat "${FAKE_DOCKER_LOG}")" "up -d --no-deps" "does not recreate a service without an API"

echo "- an unreadable Docker refuses the layout check"
: > "${GOAT_IT_STATE_DIR}/deploy-history.log"
FAKE_API_INSPECT_FAIL=1 FAKE_DOCKER_PS_FAIL=1 run "${SERVICE}" production api v1.2.6
assert_nonzero "${STATUS}" "refuses a service deploy when Docker cannot be queried"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "network-layout refused env=production reason=docker-unavailable" "audits the unreadable Docker"

echo "- an unreadable authentication state fails closed"
: > "${GOAT_IT_STATE_DIR}/deploy-history.log"
: > "${FAKE_DOCKER_LOG}"
FAKE_MONGO_AUTH_INSPECT_FAIL=1 run "${STACK}" production
assert_nonzero "${STATUS}" "refuses a deploy that cannot read the MongoDB authentication state"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "migrate FAILED env=production" "audits the auth-inspect failure"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "step=auth-inspect" "names the auth-inspect step"
assert_not_contains "$(cat "${FAKE_DOCKER_LOG}")" "mongodump" "does not back up after an unreadable auth state"
: > "${GOAT_IT_STATE_DIR}/deploy-history.log"
FAKE_MONGO_AUTH_INSPECT_FAIL=1 run "${SERVICE}" production api v1.2.6
assert_nonzero "${STATUS}" "refuses a service deploy that cannot read the MongoDB authentication state"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "migrate FAILED env=production" "audits the service auth-inspect failure"
assert_not_contains "$(cat "${FAKE_DOCKER_LOG}")" "up -d --no-deps" "does not recreate the API after an unreadable auth state"

echo "- MongoDB inspect failures fail closed"
: > "${GOAT_IT_STATE_DIR}/deploy-history.log"
FAKE_MONGO_INSPECT_FAIL=1 run "${STACK}" production
assert_nonzero "${STATUS}" "refuses a deploy it cannot verify"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "mongodb-change refused env=production reason=inspect-failed" "audits the failed MongoDB inspection"
: > "${GOAT_IT_STATE_DIR}/deploy-history.log"
FAKE_MONGO_INSPECT_FAIL=1 FAKE_DOCKER_PS_FAIL=1 run "${STACK}" production
assert_nonzero "${STATUS}" "refuses when Docker cannot be queried"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "mongodb-change refused env=production reason=docker-unavailable" "audits an unavailable Docker daemon"

echo "- the MongoDB guard is environment-independent"
write_secrets preproduction 600
FAKE_COMPOSE_MONGO_IMAGE="${CHANGED_MONGO}" run "${STACK}" preproduction
assert_nonzero "${STATUS}" "refuses an unplanned MongoDB change in preproduction"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "mongodb-change refused env=preproduction" "audits the preproduction MongoDB refusal"

echo "- a rollback is itself rollback-able"
: > "${GOAT_IT_STATE_DIR}/deploy-history.log"
: > "${FAKE_DOCKER_LOG}"
rm -f "${SANDBOX}/curl.count" "${SANDBOX}/running-api"
FAKE_TRACK_IMAGES=1 FAKE_DOCKER_FAIL_ON="__never__" FAKE_CURL_FAIL=0 FAKE_CURL_FAIL_FIRST_N=10 FAKE_MIGRATION_PENDING=0 \
  run "${SERVICE}" production api v14.0.0
assert_nonzero "${STATUS}" "fails the first deploy after the gate"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "rollback ok env=production service=api" "performs the first rollback"
: > "${FAKE_DOCKER_LOG}"
rm -f "${SANDBOX}/curl.count"
FAKE_TRACK_IMAGES=1 FAKE_DOCKER_FAIL_ON="__never__" FAKE_CURL_FAIL=0 FAKE_CURL_FAIL_FIRST_N=10 FAKE_MIGRATION_PENDING=0 \
  run "${SERVICE}" production api v14.0.1
assert_nonzero "${STATUS}" "fails the second deploy after the gate"
assert_status 2 "$(grep -c 'rollback ok env=production service=api' "${GOAT_IT_STATE_DIR}/deploy-history.log")" "performs a second rollback from a digest-pinned previous image"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "previous=antoinezanardi/goat-it-api:v1.0.0@sha256:" "parses the digest-pinned rollback reference"

echo "- an unparseable migration status is named"
: > "${GOAT_IT_STATE_DIR}/deploy-history.log"
FAKE_MIGRATION_STATUS_MALFORMED=1 FAKE_CURL_FAIL=1 FAKE_CURL_FAIL_FIRST_N=0 \
  run "${SERVICE}" production api v15.0.0
assert_nonzero "${STATUS}" "fails the deploy after an unparseable migration status"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "rollback skipped env=production service=api reason=migrations-status-unknown applied=-1" "names the unknown migration status"

echo "- deploy wait timeout"
GOAT_IT_DEPLOY_WAIT_TIMEOUT=0 run "${SERVICE}" production api
assert_status 2 "${STATUS}" "rejects a non-positive deploy wait timeout"
: > "${FAKE_DOCKER_LOG}"
FAKE_DOCKER_FAIL_ON="__never__" FAKE_CURL_FAIL=0 FAKE_CURL_FAIL_FIRST_N=0 FAKE_MIGRATION_PENDING=0 \
  GOAT_IT_DEPLOY_WAIT_TIMEOUT=42 run "${SERVICE}" production web-game
assert_status 0 "${STATUS}" "accepts a custom deploy wait timeout"
assert_contains "$(cat "${FAKE_DOCKER_LOG}")" "--wait-timeout 42" "passes the custom wait timeout to Compose"

echo "- concurrency lock"
( exec 9> "${GOAT_IT_STATE_DIR}/deploy.lock"; flock 9; sleep 5 ) &
HOLDER=$!
sleep 1
GOAT_IT_DEPLOY_LOCK_TIMEOUT=1 run "${STACK}" production
assert_nonzero "${STATUS}" "times out while another deployment holds the lock"
assert_contains "${OUT}" "Timed out after 1s" "explains the lock timeout"
assert_contains "$(cat "${GOAT_IT_STATE_DIR}/deploy-history.log")" "lock timeout context=deploy-stack" "audits the lock timeout"
kill "${HOLDER}" 2> /dev/null || true

echo "- the migration backup lock does not release the deploy lock"
BACKUP_LOCK_DIR="${GOAT_IT_BACKUP_DIR}/production"
(
  # shellcheck source=../scripts/lib/common.sh
  source "${REPO}/scripts/lib/common.sh"
  load_environment production
  exec 9> "${GOAT_IT_STATE_DIR}/deploy.lock"
  flock 9
  acquire_backup_lock
  sleep 3
) &
HOLDER=$!
sleep 1
flock -n "${GOAT_IT_STATE_DIR}/deploy.lock" true
assert_nonzero "$?" "keeps the deploy lock held while the backup lock is taken"
flock -n "${BACKUP_LOCK_DIR}/.backup.lock" true
assert_nonzero "$?" "holds the backup lock around the migration window"
kill "${HOLDER}" 2> /dev/null || true
wait "${HOLDER}" 2> /dev/null || true

echo "- the migration holds and releases the backup lock"
BACKUP_LOCK_DIR="${GOAT_IT_BACKUP_DIR}/production"
mkdir -p "${BACKUP_LOCK_DIR}"
: > "${FAKE_DOCKER_LOG}"
FAKE_CHECK_BACKUP_LOCK="${BACKUP_LOCK_DIR}/.backup.lock" run "${SERVICE}" production api v1.2.6
assert_status 0 "${STATUS}" "completes a service deploy with the migration lock"
assert_contains "$(cat "${FAKE_DOCKER_LOG}")" "backup-lock-held" "holds the backup lock during migrate-mongo up"
flock -n "${BACKUP_LOCK_DIR}/.backup.lock" true
assert_status 0 "$?" "releases the backup lock after the migration"

echo "- the backup lock wait times out"
BACKUP_LOCK_DIR="${GOAT_IT_BACKUP_DIR}/production"
mkdir -p "${BACKUP_LOCK_DIR}"
( exec 9> "${BACKUP_LOCK_DIR}/.backup.lock"; flock 9; sleep 3 ) &
HOLDER=$!
sleep 1
(
  # shellcheck source=../scripts/lib/common.sh
  source "${REPO}/scripts/lib/common.sh"
  load_environment production
  GOAT_IT_DEPLOY_LOCK_TIMEOUT=1 acquire_backup_lock
)
assert_nonzero "$?" "times out while another process holds the backup lock"
kill "${HOLDER}" 2> /dev/null || true
wait "${HOLDER}" 2> /dev/null || true

echo "- env-file values follow Compose comment and quote rules"
clean_env_value() {
  (
    # shellcheck source=../scripts/lib/common.sh
    source "${REPO}/scripts/lib/common.sh"
    env_value_clean "$1"
  )
}
assert_status "A # B" "$(clean_env_value '"A # B"')" "keeps a # inside double quotes"
assert_status "A # B" "$(clean_env_value "'A # B'")" "keeps a # inside single quotes"
assert_status "A" "$(clean_env_value '"A" # comment')" "drops a comment after the closing quote"
assert_status "A#B" "$(clean_env_value 'A#B')" "keeps a # without a preceding space"
assert_status "A" "$(clean_env_value 'A # comment')" "drops an unquoted inline comment"
assert_status "A" "$(clean_env_value '  A  ')" "trims surrounding spaces"
assert_status 'abc\"def' "$(clean_env_value '"abc\"def"')" "keeps an escaped double quote inside a quoted value"
assert_status "Let\\'s go" "$(clean_env_value "'Let\\'s go'")" "keeps an escaped single quote inside a quoted value"

echo "- the env file is the only source of environment values"
compose_argv() { # [tag variable exported by an explicit service deploy] [env file]
  (
    ADMIN_API_KEY=short CORS_ORIGIN='*' API_TAG=v9.9.9
    export ADMIN_API_KEY CORS_ORIGIN API_TAG
    # shellcheck source=../scripts/lib/common.sh
    source "${REPO}/scripts/lib/common.sh"
    load_environment production
    if [[ -n "${2:-}" ]]; then
      ENV_FILE="$2"
    fi
    build_compose_command "${1:-}"
    printf '%s\n' "${COMPOSE[*]}"
  )
}
assert_contains "$(compose_argv)" "-u ADMIN_API_KEY" "unsets an inherited admin key before Compose"
assert_contains "$(compose_argv)" "-u CORS_ORIGIN" "unsets an inherited CORS origin before Compose"
assert_contains "$(compose_argv)" "-u API_TAG" "unsets an inherited tag so the state file wins"
assert_contains "$(compose_argv '' "${GOAT_IT_SECRETS_DIR}/production.env")" "-u MONGODB_PASSWORD" "unsets an inherited MongoDB password before Compose"
assert_not_contains "$(compose_argv API_TAG)" "-u API_TAG" "keeps the tag exported by an explicit service deploy"
assert_contains "$(compose_argv API_TAG)" "-u WEB_ADMIN_TAG" "still unsets the other tag variables"
printf 'CORS_ORIGIN=https://goat-it.fr\nADMIN_API_KEY=short' > "${SANDBOX}/no-newline.env"
assert_contains "$(compose_argv '' "${SANDBOX}/no-newline.env")" "-u ADMIN_API_KEY" "clears the last key of an env file without a final newline"

echo "- deploy-stack wait timeout"
GOAT_IT_DEPLOY_WAIT_TIMEOUT=0 run "${STACK}" production
assert_status 2 "${STATUS}" "rejects a non-positive stack wait timeout"
: > "${FAKE_DOCKER_LOG}"
GOAT_IT_DEPLOY_WAIT_TIMEOUT=42 run "${STACK}" production
assert_status 0 "${STATUS}" "accepts a custom stack wait timeout"
assert_contains "$(cat "${FAKE_DOCKER_LOG}")" "--wait-timeout 42" "passes the stack wait timeout to Compose"

echo "- path overrides"
GOAT_IT_ALLOW_PATH_OVERRIDES=0 run "${STACK}" production
assert_nonzero "${STATUS}" "refuses a state path override without the flag"
assert_contains "${OUT}" "GOAT_IT_STATE_DIR is not allowed here" "names the refused override"

echo "- deploy history rotation"
rotation_state="${SANDBOX}/rotation-state"
mkdir -m 700 "${rotation_state}"
(
  export GOAT_IT_STATE_DIR="${rotation_state}"
  export GOAT_IT_AUDIT_LOG_MAX_BYTES=512
  # shellcheck source=../scripts/lib/common.sh
  source "${REPO}/scripts/lib/common.sh"
  for ((i = 0; i < 40; i++)); do
    audit "rotation line ${i}"
  done
  audit $'injected\nforged line'
  audit_tail 2
)
assert_file "${rotation_state}/deploy-history.log.1" "rotates the deploy history"
assert_file "${rotation_state}/deploy-history.log.2" "keeps more than one generation"
assert_contains "$(cat "${rotation_state}/deploy-history.log")" "injected forged line" "replaces a newline in an audit value"
if grep -q '^forged line' "${rotation_state}/deploy-history.log"; then
  ko "a newline cannot forge a second audit line"
else
  ok "a newline cannot forge a second audit line"
fi

echo "- deploy history rotation rechecks the size under the lock"
recheck_state="${SANDBOX}/rotation-recheck"
mkdir -m 700 "${recheck_state}"
(
  export GOAT_IT_STATE_DIR="${recheck_state}"
  export GOAT_IT_AUDIT_LOG_MAX_BYTES=1
  # shellcheck source=../scripts/lib/common.sh
  source "${REPO}/scripts/lib/common.sh"
  printf 'stale size line\n' > "${recheck_state}/deploy-history.log"
  # file_size runs inside a command substitution, so a shell variable counter would reset in each
  # subshell; a marker file makes the first (stale) call return an oversized value and the second
  # (under the rotation lock) the real one.
  size_marker="${recheck_state}/size-calls"
  file_size() {
    if [[ -e "${size_marker}" ]]; then
      printf '0'
    else
      : > "${size_marker}"
      printf '1'
    fi
  }
  rotate_audit_log "${recheck_state}/deploy-history.log"
)
assert_no_file "${recheck_state}/deploy-history.log.1" "skips a rotation based on a stale pre-lock size"

echo "- audit tail tolerates a missing current log"
tail_state="${SANDBOX}/tail-state"
mkdir -m 700 "${tail_state}"
printf 'previous rotation line\n' > "${tail_state}/deploy-history.log.1"
tail_output="$(
  set -o pipefail
  export GOAT_IT_STATE_DIR="${tail_state}"
  # shellcheck source=../scripts/lib/common.sh
  source "${REPO}/scripts/lib/common.sh"
  audit_tail 5
)" && tail_status=0 || tail_status=$?
assert_status 0 "${tail_status}" "audit_tail succeeds while the current log is absent"
assert_contains "${tail_output}" "previous rotation line" "reads the previous rotation"

echo "- image reference parsing"
image_repo_port="$(
  # shellcheck source=../scripts/lib/common.sh
  source "${REPO}/scripts/lib/common.sh"
  repo_from_image 'registry:5000/repo:tag'
)"
image_repo_plain="$(
  source "${REPO}/scripts/lib/common.sh"
  repo_from_image 'repo:tag'
)"
image_repo_digest="$(
  source "${REPO}/scripts/lib/common.sh"
  repo_from_image 'registry:5000/repo@sha256:abc'
)"
image_tag="$(
  source "${REPO}/scripts/lib/common.sh"
  image_tag_from_reference 'registry:5000/repo:tag'
)"
assert_status "registry:5000/repo" "${image_repo_port}" "keeps a registry port when stripping the tag"
assert_status "repo" "${image_repo_plain}" "strips a plain tag"
assert_status "registry:5000/repo" "${image_repo_digest}" "strips a digest without a tag"
assert_status "tag" "${image_tag}" "reads the tag after a registry port"
if (
  # shellcheck source=../scripts/lib/common.sh
  source "${REPO}/scripts/lib/common.sh"
  image_tag_from_reference 'registry:5000/repo'
) > /dev/null; then
  ko "does not read a registry port as a tag"
else
  ok "does not read a registry port as a tag"
fi

echo "- health-check retry validation"
GOAT_IT_HEALTH_RETRY_DELAY=abc run "${REPO}/scripts/health-check.sh" production
assert_status 2 "${STATUS}" "rejects a non-numeric health retry delay"
assert_contains "${OUT}" "GOAT_IT_HEALTH_RETRY_DELAY must be a non-negative integer" "explains the health retry delay"

echo "- secret-file parent chain"
parent_root="${SANDBOX}/secret-parent"
mkdir -m 777 "${parent_root}"
mkdir -m 700 "${parent_root}/child"
: > "${parent_root}/child/production.env"
chmod 600 "${parent_root}/child/production.env"
problem="$(
  # shellcheck source=../scripts/lib/common.sh
  source "${REPO}/scripts/lib/common.sh"
  secret_file_problem "${parent_root}/child/production.env" "${parent_root}" || true
)"
assert_contains "${problem}" "directory-mode=777" "checks the parent directories for group/other write"

finish_tests
