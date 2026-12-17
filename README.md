# WeatherLogger

A small MQTT-based data logger for a home weather station running on a
Raspberry Pi. Sensors (an Ecowitt gateway and its sensors, Environment
Canada's public data, and a fake publisher for testing) publish readings
over MQTT; a logger process subscribes and writes them into SQLite, and a
web dashboard on the Pi charts them.

## How it fits together

- **Mosquitto** — MQTT broker, runs on the Pi.
- **`logger.py`** — subscribes to `sensors/+/reading` and `sensors/+/status`,
  writes readings into `sensors.db`. Runs on the Pi, connects to the
  broker at `localhost`.
- **`fake_publisher.py`** — simulates a few sensors (temperature, humidity,
  pressure, wind speed, PM2.5/PM10) with drifting values, for testing the
  logger without real hardware. Can run on any machine on the same network
  as the Pi (see `BROKER_HOST` below). The dashboard hides its `fake-*`
  devices.
- **`ec_publisher.py`** — polls Environment Canada's MSC Datamart hourly
  for Victoria's current conditions, forecast, and Air Quality Health
  Index, and republishes them as device `ec-victoria`. Real, externally-sourced
  data (as opposed to the fake publisher's simulated values) that gives a
  city-wide baseline to compare the local Ecowitt sensors against.
- **`ecowitt_publisher.py`** — bridges the Ecowitt GW3000B gateway onto
  the topic scheme. The gateway publishes its own uploads to
  `ecowitt/<MAC>` on the Pi's broker (configured in its web UI under
  Weather Services → Customized → MQTT), but in Ecowitt's format: a
  URL-encoded form string in imperial units, covering every sensor paired
  with it. The bridge splits that into one JSON reading per physical
  sensor, in metric units, and republishes each under its own device ID:
  `gw3000b` (the gateway's built-in indoor temperature, humidity and
  pressure), and `wn31-ch1` and `wn31-ch2` (WN31 temperature/humidity
  sensors on channels 1 and 2, each with a `battery_low` flag: 0 = OK,
  1 = low). Pairing another sensor means adding it to `DEVICES` there.
- **`schema.sql`** — SQLite schema (`readings`, `forecast_periods`, `aqhi`,
  `deployments` tables).
- **`timeutils.py`** — the shared `utc_now_iso()` timestamp helper every
  publisher and the logger use, so they agree on one string form.
- **`dashboard/`** — the web dashboard: an Express API (`server/`) and a
  React client (`client/`), served together by one Node process on the Pi.
  It reads hourly snapshots of `sensors.db` (taken by
  `dashboard_snapshot.sh`), never the live database. See
  [Dashboard (Pi)](#dashboard-pi).
- **`backup.sh`** — pulls an hourly snapshot of `sensors.db` off the Pi to
  a Mac. See [Backups (Mac)](#backups-mac).
- **`sync.sh`** — rsyncs the Python side of the project to the Pi, and
  **`deploy_dashboard.sh`** builds and ships the dashboard (see Deploying
  below).

Readings are deduplicated on `(device_id, metric, recorded_at)` via a
unique index, since the logger uses QoS 1 with a persistent MQTT session
and can receive the same message more than once after a reconnect.
`forecast_periods` and `aqhi` are deduplicated the same way, on their own
natural keys — see the comments in `schema.sql`.

### Topic scheme

Every publisher — real or fake — publishes under `sensors/<device-id>/<kind>`:

- `sensors/<device-id>/reading` — scalar metrics as a flat JSON object
  (`{"ts": ..., "temperature": ..., ...}`), stored one row per metric in
  `readings`.
- `sensors/<device-id>/status` — `online`/`offline`, retained, backed by
  a Last Will and Testament.
- `sensors/<device-id>/forecast` — multi-day weather forecast periods
  (EC only, so far), stored in `forecast_periods`.
- `sensors/<device-id>/aqhi` — Air Quality Health Index observation and
  forecast (EC only, so far), stored in `aqhi`.

EC is just another device (`ec-victoria`) publishing on this same scheme,
not a separate topic branch — `logger.py` doesn't know or care whether a
reading came from real hardware or from Environment Canada.

## Setup

On both the Pi and any machine that'll run `fake_publisher.py`:

```bash
python3 -m venv venv
source venv/bin/activate
pip install paho-mqtt
```

On the Pi, Mosquitto needs to accept connections from other devices on
the network (not just `localhost`). Check `/etc/mosquitto/conf.d/`:

```
listener 1883
allow_anonymous true
```

Create the database from the schema (on the Pi, once):

```bash
sqlite3 ~/weather/sensors.db < schema.sql
```

### Migrating an existing database

`schema.sql` is the full schema, for a fresh database only — running it
again against a database that already has tables will error on the ones
that already exist. If you already have a `sensors.db` and the schema has
grown since it was created, apply each numbered file under `migrations/`
that you haven't already run, in order:

```bash
sqlite3 ~/weather/sensors.db < migrations/0001_forecast_and_aqhi.sql          # on the Pi
ssh <hostname> 'sqlite3 ~/weather/sensors.db' < migrations/0001_forecast_and_aqhi.sql   # from elsewhere
```

Each migration file is additive and self-contained (new tables/indexes
only), safe to run once. There's no tracking table recording which ones
have already run — for a project this size that's more machinery than
it's worth — so just remember to run new ones once, in order, when you
pull an update that adds one.

## Running

On the Pi:

```bash
python logger.py
```

From another machine (or the Pi itself), to publish fake readings:

```bash
BROKER_HOST=<pi-ip> python fake_publisher.py
```

`BROKER_HOST` defaults to `localhost`, for running the publisher directly
on the Pi.

To publish real Environment Canada data for Victoria (no config needed —
site/station codes are hardcoded in `ec_publisher.py`, found via EC's own
site list and region directory listings):

```bash
BROKER_HOST=<pi-ip> python ec_publisher.py
```

It polls once immediately on startup, then hourly on the clock (with a
5-minute delay past the hour, since MSC's bulletins land a minute or two
after). To bridge the GW3000B gateway (it must already be publishing to this
broker — see `ecowitt_publisher.py`'s docstring):

```bash
BROKER_HOST=<pi-ip> python ecowitt_publisher.py
```

Each bridged device is marked `offline` once three uploads' worth of time
passes without a reading from it, not just when the bridge itself stops —
the gateway can drop off Wi-Fi while the bridge stays connected, and a
single sensor (e.g. a WN31 with a dead battery) can drop out while the
gateway keeps uploading.

`fake_publisher.py`, `ec_publisher.py` and `ecowitt_publisher.py` can run
at the same time — they're different device IDs and don't conflict.

## Tests

`tests/` covers the message-handling and parsing logic that's easy to get
subtly wrong: `logger.py`'s payload validation and dedup behaviour per
message kind, `ec_publisher.py`'s citypage XML parsing and AQHI timestamp
normalization, `ecowitt_publisher.py`'s upload translation and offline
detection, and `timeutils.py`. It's stdlib `unittest`, no extra
dependency beyond what Setup already installs. Run everything from the
project root:

```bash
python -m unittest discover -s tests
```

`tests/` is dev-only — no MQTT broker or network access needed to run it
— and is deliberately excluded from `sync.sh` so it never gets pushed to
the Pi.

For end-to-end confidence beyond the unit tests, `tests/integration_check.py`
spins up a real (ephemeral, localhost-only) mosquitto broker and runs the
actual `fake_publisher.py` and `logger.py` code against it over real MQTT,
then checks the readings landed in a scratch database. It needs a
`mosquitto` binary on the machine (`brew install mosquitto` /
`apt install mosquitto`) and isn't picked up by `unittest discover`, so run
it by hand:

```bash
python tests/integration_check.py
```

## Deploying

To push the project to the Pi, run `sync.sh`. It rsyncs the working tree
(minus `.git`, `tests/`, `dashboard/` and anything gitignored) to
`~/weather/` on a host named `pi-logger` in your SSH config. The dashboard
is deployed separately, with `deploy_dashboard.sh` (see
[Dashboard (Pi)](#dashboard-pi)):

```bash
./sync.sh
```

Restart `logger.py` and the publishers on the Pi afterwards to pick up
the change — the persistent MQTT session means `logger.py` won't miss
anything published while it was down. If they run as systemd services
(see below), restart with:

```bash
ssh pi-logger 'sudo systemctl restart weather-logger weather-ec-publisher weather-ecowitt-bridge'
```

### Running on boot

`systemd/` holds unit files that start `logger.py`, `ec_publisher.py` and `ecowitt_publisher.py`
automatically when the Pi boots, and restart them automatically if they
crash or the Pi loses power and comes back — no manual intervention
needed. `weather-ec-publisher.service` and `weather-ecowitt-bridge.service` order themselves after
`weather-logger.service` so the logger comes up first, though MQTT's
persistent sessions mean strict ordering isn't required for correctness.

One-time setup on the Pi, after the first `sync.sh`:

```bash
ssh pi-logger
sudo cp ~/weather/systemd/weather-logger.service ~/weather/systemd/weather-ec-publisher.service ~/weather/systemd/weather-ecowitt-bridge.service /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now weather-logger weather-ec-publisher weather-ecowitt-bridge
```

Check status/logs with `systemctl status weather-logger` or
`journalctl -u weather-logger -f` (swap in `weather-ec-publisher` or `weather-ecowitt-bridge` for the
EC side). If you edit any unit file in `systemd/`, re-copy it to
`/etc/systemd/system/` and run `sudo systemctl daemon-reload` before the
change takes effect.

## Dashboard (Pi)

The dashboard (API and client, one Node server) runs on the Pi as
`weather-dashboard.service`, on port 4000 to the whole network:
`http://pi-logger.local:4000`.

It never reads the live `sensors.db`. `weather-dashboard-snapshot.timer`
runs `dashboard_snapshot.sh` every hour at half past (and a minute after
boot), which copies `sensors.db` with `VACUUM INTO` into
`~/weather/dashboard/backups/`, keeping the two newest. The server reads
the newest snapshot there and picks up a new one on its next request, so
the dashboard is at most an hour behind. It's offset from the Mac's
hourly `backup.sh`, which takes its own copy on the Pi at the top of the
hour. To change how often, edit `OnCalendar=` in the `.timer` file.

The Pi only gets the built output, so it never needs the TypeScript/Vite
toolchain. `deploy_dashboard.sh` builds the client and server on the Mac,
rsyncs each `dist/` plus the server's package files to the Pi, runs
`npm ci --omit=dev` there (runtime dependencies only, under the Pi's
[npm install rules](#npm-install-rules)), and restarts the service:

```bash
./deploy_dashboard.sh
```

### One-time setup on the Pi

The dashboard needs Node 22 or newer (for `better-sqlite3`), newer than
Debian's own `nodejs` package, so Node comes from NodeSource's apt repo,
pinned so Debian's older package never wins:

```bash
ssh pi-logger
curl -fsSL https://deb.nodesource.com/gpgkey/nodesource-repo.gpg.key | sudo gpg --dearmor -o /usr/share/keyrings/nodesource.gpg
echo "deb [signed-by=/usr/share/keyrings/nodesource.gpg] https://deb.nodesource.com/node_24.x nodistro main" | sudo tee /etc/apt/sources.list.d/nodesource.list
printf "Package: nodejs\nPin: origin deb.nodesource.com\nPin-Priority: 600\n" | sudo tee /etc/apt/preferences.d/nodejs
sudo apt-get update && sudo apt-get install nodejs
```

Then set up the [npm install rules](#npm-install-rules) in
`/usr/etc/npmrc` before the first deploy. From the Mac, run `sync.sh` (for
the snapshot script and unit files) and `deploy_dashboard.sh` once, then
on the Pi:

```bash
sudo cp ~/weather/systemd/weather-dashboard.service ~/weather/systemd/weather-dashboard-snapshot.service ~/weather/systemd/weather-dashboard-snapshot.timer /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now weather-dashboard-snapshot.timer weather-dashboard
```

Logs: `journalctl -u weather-dashboard -f`, or
`journalctl -u weather-dashboard-snapshot` for the snapshots.

## Backups (Mac)

Off-Pi backups live on a Mac on the same network. `launchd/` holds a
launchd agent for that Mac: `com.weatherlogger.backup` runs `backup.sh`
at the top of every hour (once on wake, if the Mac was asleep), pulling a
snapshot into `dashboard/backups/`. It keeps the 24 newest plus the
newest from each of the last 14 days, so a problem in `sensors.db` that
takes a while to notice still leaves a good copy from before it (set by
`KEEP_HOURLY` and `KEEP_DAILY` at the top of `backup.sh`). Those
snapshots are also what the dashboard reads when you run it locally for
development (`npm start` in `dashboard/`).

The job needs SSH to `pi-logger` that works with nobody there to type a
passphrase. The Mac's key (`~/.ssh/id_ed25519`) has one, so it has to be
saved in the login Keychain. `~/.ssh/config` has `UseKeychain yes`, so ssh
then unlocks the key by itself, including after a reboot. Save it once, in
Terminal **on the Mac's own desktop** (in person or via Screen Sharing):

```bash
ssh-add --apple-use-keychain ~/.ssh/id_ed25519
```

Running that over SSH (including VS Code Remote-SSH) doesn't work: it
loads the key into the forwarded agent of whatever machine you connected
from, which the backup job can't see, and can't write to the Mac's
Keychain. If the log shows `Permission denied (publickey)` after a reboot,
this is why.

The plist is a template. `launchd/install.sh` fills in this repo's path
and the log directory, then installs and starts the agent. One-time setup:

```bash
./launchd/install.sh
```

Logs are in `~/Library/Logs/WeatherLogger/`.

## npm install rules

On both the Mac and the Pi, npm is configured so that:

- no package version published less than 7 days ago gets installed
  (`min-release-age=7`). Malicious releases tend to get caught and pulled
  within days.
- no package's install scripts run at all (`ignore-scripts=true`): not the
  ones a package declares (`preinstall`, `install`, `postinstall`), and
  not the `node-gyp rebuild` build npm runs by itself for any package
  that ships C++ build files (`binding.gyp`).

```
min-release-age=7
strict-allow-scripts=true
ignore-scripts=true
```

`strict-allow-scripts` alone isn't enough. It's meant to fail any install
that needs an install script not approved in `allowScripts` in
`package.json`, and it does catch declared scripts, but not npm's implicit
`node-gyp` builds: as of npm 11.21, npm ran `better-sqlite3`'s build with
no approval and only warned afterwards. `ignore-scripts` is checked right
before any script runs, so it catches both. `strict-allow-scripts` stays on
as a second layer, and `allowScripts` is now just a record of what's been
reviewed. To run a package's scripts deliberately, after reviewing them:

```bash
npm rebuild <pkg> --ignore-scripts=false
```

On the Mac these live in `~/.npmrc`; on the Pi, in npm's global config,
`/usr/etc/npmrc`, so they also apply under `sudo`. `min-release-age` and
`strict-allow-scripts` need npm 11.19 or newer: older versions don't
recognize them and silently ignore them. Node on the Mac is installed only
through nvm (Node 24, npm 11.21), and on the Pi from NodeSource (same
versions).

Nothing in this project needs its install scripts. `better-sqlite3`
ships prebuilt binaries for each platform inside the package and loads
those, so skipping its build changes nothing, on either machine.
`npm install-scripts ls` lists which installed packages have install
scripts, implicit builds included; the lockfile's `"hasInstallScript"`
flags miss the implicit ones.
