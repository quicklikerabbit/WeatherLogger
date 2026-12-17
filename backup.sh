#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"

REMOTE_HOST="pi-logger"
REMOTE_DB="\$HOME/weather/sensors.db"
STAMP=$(date -u +%Y%m%d-%H%M%S)
REMOTE_TMP="/tmp/sensors-snapshot-$STAMP.db"
LOCAL_DIR="dashboard/backups"
LOCAL_FILE="$LOCAL_DIR/sensors-$STAMP.db"
LOCAL_PARTIAL="$LOCAL_FILE.partial"
# Each snapshot is a full copy of sensors.db, so the newest one already
# contains everything the older ones do — no need to keep history around.
KEEP_COUNT=2
# Fail fast instead of hanging if the Pi drops off the network mid-run.
# Without these, a dead connection blocks ssh/scp forever — and launchd won't
# start the next hourly run while this one is still "running", so a single
# hang silently stops every backup after it. ConnectTimeout covers an
# unreachable Pi; the ServerAlive pair gives up ~60s after a live connection
# goes dead. A slow-but-alive VACUUM INTO still answers keepalives, so it
# isn't cut short.
SSH_OPTS=(-o ConnectTimeout=15 -o ServerAliveInterval=15 -o ServerAliveCountMax=4)

mkdir -p "$LOCAL_DIR"

# A run killed mid-scp leaves its .partial behind, and nothing else ever
# removes it. launchd never overlaps runs, so anything older than an hour
# can't belong to a transfer still in progress.
find "$LOCAL_DIR" -name 'sensors-*.db.partial' -mmin +60 -delete

# Timestamp each run in the log, so any ssh/scp error output that follows
# can be tied to when it happened.
echo "[$(date -u +%Y-%m-%dT%H:%M:%SZ)] Starting backup"

# Clean up the remote snapshot on any exit path, not just the happy one —
# without this, a failed scp leaves REMOTE_TMP behind on the Pi forever
# since `set -e` skips the rest of the script.
trap 'ssh "${SSH_OPTS[@]}" "$REMOTE_HOST" "rm -f $REMOTE_TMP"' EXIT

# Uses VACUUM INTO (not a raw file copy) since sensors.db runs in WAL mode —
# copying the .db file directly could grab it mid-checkpoint and miss data
# still sitting in the -wal file. VACUUM INTO also compacts the copy, which
# keeps the scp transfer small.
ssh "${SSH_OPTS[@]}" "$REMOTE_HOST" "sqlite3 $REMOTE_DB \"VACUUM INTO '$REMOTE_TMP';\""
# scp to a .partial name first and rename into place once complete, so the
# dashboard server (which globs for *.db) never picks up a half-written file.
scp "${SSH_OPTS[@]}" "$REMOTE_HOST:$REMOTE_TMP" "$LOCAL_PARTIAL"
mv "$LOCAL_PARTIAL" "$LOCAL_FILE"

echo "Snapshot saved to $LOCAL_FILE"

# Keep only the KEEP_COUNT most recent snapshots — otherwise every run's
# .db file sits in $LOCAL_DIR forever, and the dashboard server rescans
# the whole directory on every request. This only runs after the new
# snapshot has been moved into place (`set -e` exits earlier on any
# failure), so a failed backup never deletes the last good copy.
count=0
while IFS= read -r old_snapshot; do
  count=$((count + 1))
  if [ "$count" -gt "$KEEP_COUNT" ]; then
    rm -f "$old_snapshot"
  fi
done < <(ls -1t "$LOCAL_DIR"/sensors-*.db 2>/dev/null)
