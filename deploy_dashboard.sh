#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"

# Builds the dashboard here and ships only what it needs at runtime to
# ~/weather/dashboard/ on the Pi: the built server and client, plus the
# server's package files so its dependencies can be installed there.
# Building on the Pi would mean installing the whole Vite/TypeScript
# toolchain on it. node_modules isn't copied either: the Mac's includes
# dev dependencies, and npm ci on the Pi installs exactly the lockfile's
# runtime dependencies, under the Pi's own npm rules (see README).

REMOTE_HOST="pi-logger"

(cd dashboard/client && npm run build)
(cd dashboard/server && npm run build)

# Each dist/ is synced to its own explicit target, so --delete can only
# prune inside it, never dashboard/backups/ (the Pi's snapshots) or
# server/node_modules/.
ssh "$REMOTE_HOST" 'mkdir -p ~/weather/dashboard/client/dist ~/weather/dashboard/server/dist'
rsync -av --delete dashboard/client/dist/ "$REMOTE_HOST":weather/dashboard/client/dist/
rsync -av --delete dashboard/server/dist/ "$REMOTE_HOST":weather/dashboard/server/dist/
rsync -av dashboard/server/package.json dashboard/server/package-lock.json "$REMOTE_HOST":weather/dashboard/server/

ssh "$REMOTE_HOST" 'cd ~/weather/dashboard/server && npm ci --omit=dev && sudo systemctl restart weather-dashboard'
