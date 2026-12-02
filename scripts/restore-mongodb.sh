#!/usr/bin/env bash
set -euo pipefail

ENVIRONMENT="${1:-}"
BACKUP_FILE="${2:-}"
TARGET_DB="${3:-goat-it-restore}"

if [[ -z "$ENVIRONMENT" || -z "$BACKUP_FILE" ]]; then
  echo "Usage: $0 <production|preproduction> <backup-file> [target-database]" >&2
  exit 2
fi
if [[ $# -gt 3 ]]; then
  echo "Usage: $0 <production|preproduction> <backup-file> [target-database]" >&2
  exit 2
fi

case "$ENVIRONMENT" in
  production)
    CONTAINER="goat-it-mongodb-production"
    ;;
  preproduction)
    CONTAINER="goat-it-mongodb-preproduction"
    ;;
  *)
    echo "Usage: $0 <production|preproduction> <backup-file> [target-database]" >&2
    exit 2
    ;;
esac

if [[ ! -f "$BACKUP_FILE" || ! -r "$BACKUP_FILE" ]]; then
  echo "Backup file is missing or unreadable: $BACKUP_FILE" >&2
  exit 1
fi

if [[ ! "$TARGET_DB" =~ ^[A-Za-z0-9_-]+$ ]]; then
  echo "Invalid target database name: $TARGET_DB" >&2
  exit 2
fi

if [[ "$TARGET_DB" == "goat-it" ]]; then
  echo "Refusing to restore over the live database by default." >&2
  echo "Restore into a scratch database, verify it, then perform a live restore manually." >&2
  exit 1
fi

STAMP="$(date -u +%Y%m%dT%H%M%SZ)"
readonly STAMP
TMP_FILE="/tmp/goat-it-restore-$STAMP.archive.gz"
readonly TMP_FILE

cleanup() {
  docker exec "$CONTAINER" rm -f "$TMP_FILE" >/dev/null 2>&1 || true
}
trap cleanup EXIT

echo "Restoring $BACKUP_FILE into database '$TARGET_DB' on $CONTAINER..."
docker cp "$BACKUP_FILE" "$CONTAINER:$TMP_FILE"
docker exec "$CONTAINER" mongorestore \
  --archive="$TMP_FILE" \
  --gzip \
  --drop \
  --nsFrom="goat-it.*" \
  --nsTo="$TARGET_DB.*"

echo "Restore finished. Verify with:"
echo "  docker exec $CONTAINER mongosh $TARGET_DB --quiet --eval 'db.getCollectionNames()'"
