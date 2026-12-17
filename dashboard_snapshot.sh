#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"

# Runs on the Pi (weather-dashboard-snapshot.timer). Takes a snapshot of
# sensors.db for the dashboard to read, so its queries never touch the
# database logger.py is writing to. The dashboard server picks up the
# newest *.db in dashboard/backups/ on its next request.

DB="sensors.db"
DIR="dashboard/backups"
STAMP=$(date -u +%Y%m%d-%H%M%S)
FILE="$DIR/sensors-$STAMP.db"
PARTIAL="$FILE.partial"
# The server keeps the newest one open; one spare is enough.
KEEP_COUNT=2

mkdir -p "$DIR"
trap 'rm -f "$PARTIAL"' EXIT

# VACUUM INTO, not a file copy, for the same reason as backup.sh: sensors.db
# is in WAL mode, so a raw copy can miss data still in the -wal file. Written
# to a .partial name and renamed once complete, so the server (which only
# looks at *.db) never opens a half-written snapshot.
sqlite3 "$DB" "VACUUM INTO '$PARTIAL';"
mv "$PARTIAL" "$FILE"

count=0
while IFS= read -r old_snapshot; do
  count=$((count + 1))
  if [ "$count" -gt "$KEEP_COUNT" ]; then
    rm -f "$old_snapshot"
  fi
done < <(ls -1t "$DIR"/sensors-*.db 2>/dev/null)
