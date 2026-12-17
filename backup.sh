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
# These are the only copies of sensors.db off the Pi. Each one is a full
# copy, but the newest isn't automatically the best: if sensors.db gets
# corrupted or loses rows, every new snapshot has the same damage. So keep
# a day of hourly snapshots plus one a day for two weeks, to leave time to
# notice a problem and still have a good copy from before it started.
KEEP_HOURLY=24
KEEP_DAILY=14
# Fail fast instead of hanging if the Pi drops off the network mid-run.
# Without these, a dead connection blocks ssh/scp forever — and launchd won't
# start the next hourly run while this one is still "running", so a single
# hang silently stops every backup after it. ConnectTimeout covers an
# unreachable Pi; the ServerAlive pair gives up ~60s after a live connection
# goes dead. A slow-but-alive VACUUM INTO still answers keepalives, so it
# isn't cut short.
SSH_OPTS=(-o ConnectTimeout=15 -o ServerAliveInterval=15 -o ServerAliveCountMax=4)

mkdir -p "$LOCAL_DIR"

# Timestamp each run in the log, so any ssh/scp error output that follows
# can be tied to when it happened.
echo "[$(date -u +%Y-%m-%dT%H:%M:%SZ)] Starting backup"

# Clean up on any exit path, not just the happy one — `set -e` skips the
# rest of the script on failure, so without this a failed scp would leave
# its .partial here and REMOTE_TMP on the Pi forever. Bash runs this on
# errors and on SIGINT/SIGTERM. Its ssh can't reach the Pi if the network
# is what failed, so the sweeps below catch whatever gets left behind.
trap 'rm -f "$LOCAL_PARTIAL"; ssh "${SSH_OPTS[@]}" "$REMOTE_HOST" "rm -f $REMOTE_TMP"' EXIT

# Backstop for a .partial the trap never got to remove (SIGKILL, power
# loss). launchd never overlaps runs, so any .partial here now is stale;
# the hour's margin only matters if a manual run overlaps a scheduled one.
find "$LOCAL_DIR" -name 'sensors-*.db.partial' -mmin +60 -print -delete

# Uses VACUUM INTO (not a raw file copy) since sensors.db runs in WAL mode —
# copying the .db file directly could grab it mid-checkpoint and miss data
# still sitting in the -wal file. VACUUM INTO also compacts the copy, which
# keeps the scp transfer small. First sweeps the Pi's /tmp for snapshots a
# run left behind when it lost the network before the trap could delete
# them, with the same hour's margin as above. `;`, not `&&`, so a failed
# sweep never blocks the backup.
ssh "${SSH_OPTS[@]}" "$REMOTE_HOST" "find /tmp -maxdepth 1 -name 'sensors-snapshot-*.db' -mmin +60 -print -delete; sqlite3 $REMOTE_DB \"VACUUM INTO '$REMOTE_TMP';\""
# scp to a .partial name first and rename into place once complete, so a
# sensors-*.db file here is always a complete snapshot: the pruning below
# and the dashboard (when run locally for development) only look at *.db.
scp "${SSH_OPTS[@]}" "$REMOTE_HOST:$REMOTE_TMP" "$LOCAL_PARTIAL"
mv "$LOCAL_PARTIAL" "$LOCAL_FILE"

echo "Snapshot saved to $LOCAL_FILE"

# Prune to KEEP_HOURLY newest snapshots, plus the newest snapshot from each
# of the KEEP_DAILY most recent days (UTC, from the name) that have one.
# Days are counted from the snapshots present rather than the calendar, so
# a Mac that's been off for weeks doesn't wake up and delete its last daily
# copies. This only runs after the new snapshot has been moved into place
# (`set -e` exits earlier on any failure), so a failed backup never deletes
# a good copy. `ls -1r` sorts by name, newest first.
count=0
days=0
last_day=""
while IFS= read -r snapshot; do
  count=$((count + 1))
  name=$(basename "$snapshot")
  day=${name:8:8} # sensors-YYYYMMDD-HHMMSS.db
  newest_of_day=0
  if [ "$day" != "$last_day" ]; then
    days=$((days + 1))
    last_day=$day
    newest_of_day=1
  fi
  if [ "$count" -le "$KEEP_HOURLY" ]; then
    continue
  fi
  if [ "$newest_of_day" -eq 1 ] && [ "$days" -le "$KEEP_DAILY" ]; then
    continue
  fi
  rm -f "$snapshot"
done < <(ls -1r "$LOCAL_DIR"/sensors-*.db 2>/dev/null)
