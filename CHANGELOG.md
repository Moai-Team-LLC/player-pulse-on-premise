# Changelog

What changed in each bundle version. Anything an operator must know or do when updating is under
`### Upgrade notes` at the end of the version. Cutting a release: rename `## [Unreleased]` to
`## [X.Y.Z] - YYYY-MM-DD` and start a new empty `## [Unreleased]`; the release workflow publishes that section as the
release notes. Versions up to 1.7.0 predate this file: see the
[releases page](https://github.com/Moai-Team-LLC/player-pulse-on-premise/releases).

## [Unreleased]

### Added

- Release archives: every version is published as `player-pulse-<version>.tar.gz` with `SHA256SUMS`; install and
  update from it, never from a branch. Files are signed with cosign keyless, and each of our images comes with an
  SPDX SBOM on the release page (`docs/distribution.md`)
- An offline bundle per release, `player-pulse-<version>-offline.tar` (the archive plus every image), for servers
  without access to GitHub or the registries: `install.sh --offline=<file>` and `update.sh <version> --offline <file>`
- Third-party images (Postgres, Valkey, the monitoring components) are mirrored by digest into
  `ghcr.io/moai-team-llc/third-party/`, scanned with Trivy and signed; `THIRD_PARTY.md` lists their versions,
  licences and sources, `third-party.lock` their digests
- `images.lock` in every archive (image ID per image): `install.sh` and `update.sh` check every pulled or loaded
  image against it before anything starts, so a tag that was moved after the release is refused, naming the image
  (`docs/distribution.md`)
- `REGISTRY` in `.env` (`install.sh --registry=`): pull every image through your own registry mirror
- Optional `monitoring` profile, on by default at install (`--monitoring=no` to skip): VictoriaMetrics (30 days),
  VictoriaLogs (14 days), Grafana under the admin hostname at `/grafana/`, Fluent Bit, node_exporter and
  postgres_exporter. Dashboards (Overview, Processes, Host, Postgres, Logs) and alert rules by email, with an
  optional watchdog ping (`WATCHDOG_URL`). Alert rules, dashboards and a metrics reference also ship as files for
  your own monitoring (`docs/monitoring.md`)
- The database role `pp_monitor` (the built-in `pg_monitor` only, no access to data) for the monitoring profile
- Three hostnames by audience: CRM (staff), integrations (`INTEGRATIONS_DOMAIN`: the Connector API and provider
  webhooks) and admin (super admin panel and Grafana, internal only). `proxy/render-nginx.sh` writes a tested nginx
  config for them from `.env`, with `--tenant-domain` and `--redirect-from`; Caddy and Traefik examples in `proxy/`
- During an update that stops the app, the integrations hostname answers `503` with `Retry-After`, so the platform
  and the providers retry
- `update.sh`: a restore point before the migrations (a dump of the bundled database into `backups/`, or the
  point-in-time recovery time of an external one, kept in `.update_log`); migrations as a step of their own, live
  while the old version serves or stopped when a release declares it; automatic rollback when a live update comes up
  unhealthy; `--rollback` one step back, including the database changes of a stopped update; `--own-snapshot`,
  `--env-copied`, `--offline`; removal of images neither the current nor the previous version uses; `.update_log`
- `install.sh`: the integrations hostname, monitoring and alert email questions, the migrations as a step of their
  own, a required confirmation that `.env` is copied off the server, `--offline`, `--existing-env` to set up a new
  server for an existing install (dead server), `--non-interactive`
- Dead server on the bundled database: `install.sh --existing-env=<saved .env> --restore-dump=<dump>` sets up a new
  server from the saved `.env` and the latest dump, through `restore.sh` (`docs/backups.md`)
- Checks: the compose service `tools` runs `player-pulse doctor` (settings, database, migrations, Valkey, storage,
  clock, licence, keys, network) and `player-pulse verify` (every service reports in on the new version).
  `install.sh` runs the doctor before the migrations and after the first start, then verify; `update.sh` runs the new
  version's doctor after the pull, before anything changes, and verify after the switch: a live update that fails it
  rolls back by itself. Every check has a code with what to do in `docs/checks.md`
- `restore.sh`: brings an install back to a restore point, from a dump of the bundled database (`--dump`) or after
  your provider's point-in-time recovery (`--pitr-time`): stops the CRM, restores, migrates when the data is older,
  runs the after-restore checks, starts and verifies (`docs/backups.md`)
- Nightly backup of the bundled database, on by default: the services `backup` (a `pg_dump` at `BACKUP_TIME_UTC`,
  03:00 UTC by default) and `backup_upload` (into your S3 bucket under `backups/db/`, 14 days kept). Turn it off with
  `BACKUP_NIGHTLY=false`; absent with an external Postgres (`docs/backups.md`)
- Background job settings, listed commented out with their defaults in `.env.example`: `RIVER_*_WORKERS` per queue,
  `RIVER_POLL_ONLY`, `RIVER_COMPLETED_RETENTION`, `RIVER_FAILED_RETENTION` (setup guide, section 2); and
  `DB_SLOW_QUERY_THRESHOLD` (500 ms)
- Monitoring: alert rules for the CRM's own work (requests and the Connector, background jobs, providers and
  webhooks, WhatsApp, licence, keys, partitions, platform services, certificates, the nightly backup's last dump) and
  four dashboards (App: HTTP and Connector, App: Jobs and queues, App: Providers and WhatsApp, App: Platform); the
  app metrics in `monitoring/METRICS.md` (`docs/monitoring.md`)
- Memory limits for every container, each overridable in `.env` (`<SERVICE>_MEM_LIMIT`, `docs/sizing.md`)
- Docs: support matrix, sizing, pilot checklist, backups and restore, monitoring, distribution, check codes, sample
  data for staging (`player-pulse sample-data` and the message simulators, non-production licence only)

### Changed

- The backend runs as one image in roles: `api`, `connector`, `webhooks`, `worker`, `import`, `whatsapp`, and
  `migrate` as an update step. Every integration (email, telephony, SMS, chat, WhatsApp) runs in these services: no
  container to activate any more, and no adapter profiles or ports at install
- Provider webhooks are served by the `webhooks` service on the integrations hostname, and the webhook URLs shown in
  the CRM use it
- The bundled Redis is replaced by Valkey 9.2 (same `bundled-redis` profile); sessions moved to the database
- The database migrations no longer run when the stack starts: `install.sh` and `update.sh` run them as their own step
- The app services run read-only, with no Linux capabilities, as a non-root user; container logs rotate at
  50 MB × 5
- Images are pulled through the `REGISTRY` setting, `ghcr.io/moai-team-llc` by default
- The role passwords' SCRAM verifiers are computed by the app's own image: Python is no longer needed on the server;
  `tar` and `sha256sum` are
- `preflight.sh` checks the support matrix, size S memory and disk, the three hostnames, and the offline mode
- The migration plan comes from the image: `update.sh` reads the pending, stop-the-app and single-transaction
  migrations with `player-pulse migrate status`. Migrations below the first stop migration run while the old version
  serves; a failed single-transaction migration is cleaned by the binary itself
- The licence lives in the database: `LICENSE_KEY` is read on the first start only, then the key is renewed in the
  super admin panel (Licence), with no restart. After the grace period the CRM is restricted instead of stopping:
  sends, calls, bonus grants and campaigns pause, everything else keeps working
- Background jobs run on database queues (River): the outbox's events still waiting are moved into them during the
  1.8.0 update. Default database pools: `worker` 20, `whatsapp` 10

### Removed

- The pre-1.7 update path and its upgrade page, and the code for the object storage container bundles before 1.7
  shipped. `update.sh` updates from 1.7.0 or newer
- The adapter containers and their compose profiles; the `install.sh` adapter and adapter-port questions and flags
- The real-IP check by API log lines in the setup guide: access log lines carry no IP
- `MIGRATE_STOP_APP`, `MIGRATE_SINGLE_TX` and `MIGRATE_STOP_APP_NOTE` from `release.env` (the image declares them),
  and the `lint.yml` step that compared stop migrations with the previous release
- `OUTBOX_RETENTION`: finished jobs are kept by `RIVER_COMPLETED_RETENTION` and `RIVER_FAILED_RETENTION`

### Upgrade notes

Updating from 1.7.x to 1.8.0 (`./update.sh 1.8.0`):

- **Plan a window: the update stops the CRM.** 1.7.x → 1.8.0 stops the CRM while migration 49 converts the
  transactions table: about <measured> s per million transactions. Plan a window; staff can't work, and the
  Connector API and webhooks answer 503 with `Retry-After` through the shipped proxy config, so the platform retries.
  Rolling back to 1.7 converts the table back: a second stop of about the same length; every transaction pushed
  after the update is kept.
- **Everyone signs in once more** after the update: sessions move from Redis to the database, and the bundled Valkey
  starts empty. The old Redis data (caches only) is removed after a healthy start.
- **Copy `.env` off the server.** The update asks once to confirm it (`--env-copied` in a run without questions).
- **External database:** the database roles change (the new `pp_monitor`), so the update asks for the
  `DB_ADMIN_USER` password (or reads `PGPASSWORD`). That user must be able to grant the built-in `pg_monitor` role;
  if it can't, the update stops before changing anything and says so.
- **Proxy: nothing required now.** Your 1.7 proxy config keeps working: `WEBHOOKS_PORT` takes the old Mailgun port,
  and the `webhooks` service also answers on the old ports 8003–8005. Move the webhooks to the integrations hostname
  before 2027-12-31 (setup guide, section 6, "Old webhook URLs"): the old URLs stop working in the first release
  after that date.
- **Adapters need no activation any more.** The update removes `mailgun`, `voiso`, `sms-retail`, `intercom` and
  `whatsapp` from `COMPOSE_PROFILES`; every integration runs in the app's services.
- A `*.override.yml` written for the 1.7 services stops the update before it changes anything: adapt it to the 1.8
  services, or move it out of the install directory.
- Monitoring stays off on an updated install: turn it on as in `docs/monitoring.md`.
- An offline update from 1.7.x needs the 1.8.0 `update.sh` first (setup guide, section 10, "Offline updates").
