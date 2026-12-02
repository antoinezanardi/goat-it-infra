#!/usr/bin/env bash
set -euo pipefail

ENVIRONMENT="${1:-}"
if [[ -z "$ENVIRONMENT" ]]; then
  echo "Usage: $0 <production|preproduction>" >&2
  exit 2
fi
if [[ $# -gt 1 ]]; then
  echo "Usage: $0 <production|preproduction>" >&2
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
    echo "Usage: $0 <production|preproduction>" >&2
    exit 2
    ;;
esac

readonly DATABASE="goat-it"
BACKUP_ROOT="${GOAT_IT_BACKUP_DIR:-/home/debian/backups/goat-it}"
readonly BACKUP_ROOT
RETENTION_DAYS="${GOAT_IT_BACKUP_RETENTION_DAYS:-14}"
readonly RETENTION_DAYS
DEST_DIR="$BACKUP_ROOT/$ENVIRONMENT"
readonly DEST_DIR
STAMP="$(date -u +%Y%m%dT%H%M%SZ)"
readonly STAMP
DEST_FILE="$DEST_DIR/goat-it-$STAMP.archive.gz"
readonly DEST_FILE
TMP_FILE="/tmp/goat-it-$STAMP.archive.gz"
readonly TMP_FILE

mkdir -p "$DEST_DIR"

cleanup() {
  docker exec "$CONTAINER" rm -f "$TMP_FILE" >/dev/null 2>&1 || true
}
trap cleanup EXIT

echo "Dumping '$DATABASE' from $CONTAINER..."
docker exec "$CONTAINER" mongodump --db "$DATABASE" --archive="$TMP_FILE" --gzip
docker cp "$CONTAINER:$TMP_FILE" "$DEST_FILE"

if [[ ! -s "$DEST_FILE" ]]; then
  echo "Backup file is empty: $DEST_FILE" >&2
  rm -f "$DEST_FILE"
  exit 1
fi

find "$DEST_DIR" -type f -name 'goat-it-*.archive.gz' -mtime +"$RETENTION_DAYS" -delete

echo "Backup written: $DEST_FILE"
du -h "$DEST_FILE"
