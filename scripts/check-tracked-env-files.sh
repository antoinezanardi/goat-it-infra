#!/usr/bin/env bash
set -euo pipefail

# CI guard: fail when a tracked file looks like it carries secrets or data.
# Only env/*.env.example files (checked separately for secret placeholders and the public CORS
# origin) may be tracked.

STATUS=0

fail() {
  echo "::error file=$1::$2"
  STATUS=1
}

while IFS= read -r file; do
  base="${file##*/}"

  if [[ "${file}" =~ ^env/ ]]; then
    [[ "${file}" =~ ^env/[^/]+\.env\.example$ ]] || fail "${file}" "Only env/*.env.example files may be tracked under env/."
    continue
  fi

  if [[ "${base}" =~ (^|\.)env(\.|$) ]]; then
    case "${base}" in
      *.example | .env.test) ;;
      *) fail "${file}" "Tracked environment files are forbidden." ;;
    esac
  fi

  case "${base}" in
    .htpasswd* | htpasswd*) fail "${file}" "Password files must never be tracked." ;;
    id_rsa* | id_dsa* | id_ecdsa* | id_ed25519* | *.pem | *.key | *.p12 | *.pfx) fail "${file}" "Key material must never be tracked." ;;
    *.sql | *.dump | *.bson | *.archive.gz | *.tar.gz | *.tgz | *.zip) fail "${file}" "Dumps and archives must never be tracked." ;;
    *.bak | *.orig | *.tfstate | *.tfstate.*) fail "${file}" "Backup and state files must never be tracked." ;;
    credentials*.json | *service-account*.json) fail "${file}" "Credential files must never be tracked." ;;
  esac
done < <(git ls-files)

exit "${STATUS}"
