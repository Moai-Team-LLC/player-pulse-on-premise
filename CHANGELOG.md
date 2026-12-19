# Changelog

What changed in each bundle version. Anything an operator must know or do when updating is under
`### Upgrade notes` at the end of the version. Cutting a release: rename `## [Unreleased]` to
`## [X.Y.Z] - YYYY-MM-DD` and start a new empty `## [Unreleased]`; the release workflow publishes that section as the
release notes. Versions up to 1.7.0 predate this file: see the
[releases page](https://github.com/Moai-Team-LLC/player-pulse-on-premise/releases).

## [Unreleased]

## [1.8.0] - 2026-12-22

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
- `update.sh` tells the CRM about the restore point it made, so the System page shows the pre-update dump; if that
  fails, the update prints a warning and carries on (the dump is still in `backups/`)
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
- Several copies of a service on one server: `API_COPIES`, `CONNECTOR_COPIES`, `WEBHOOKS_COPIES`, `WORKER_COPIES`,
  `IMPORT_COPIES`, `WHATSAPP_COPIES` (default 1). `API_PORT`, `CONNECTOR_PORT`, `WEBHOOKS_PORT` and the old webhook
  ports `ADAPTER_VOISO_PORT`, `ADAPTER_SMS_RETAIL_PORT`, `ADAPTER_INTERCOM_PORT` take a range (`8100-8101`) exactly
  as wide as the copies, one port per copy. `preflight.sh` and `update.sh` check the same rule before anything
  changes (a count from 1 to 20, a range exactly as wide as the count, no two keys sharing a port), an update waits for
  every copy, and `proxy/render-nginx.sh` sends requests to every port of a range. The `CopyMissing` alert fires
  when a service runs fewer copies than an hour before (setup guide, section 4, "Running more than one copy")
- A database pool per service: `API_DB_MAX_CONNS`, `CONNECTOR_DB_MAX_CONNS`, `WEBHOOKS_DB_MAX_CONNS`,
  `WORKER_DB_MAX_CONNS`, `IMPORT_DB_MAX_CONNS`, `WHATSAPP_APP_DB_MAX_CONNS`, per copy; `DB_MAX_CONNS` still sets
  every service whose own `<ROLE>_DB_MAX_CONNS` isn't set (setup guide, section 2, "Connection budget")
- `ALLOW_PRIVATE_CHANNEL_URLS` (default `false`): SMTP, Custom HTTP providers, bridges and call recordings may use
  addresses in your private network. `SSL_CERT_FILE`: a CA file (PEM) in `certs/` for providers whose certificate
  comes from your own CA; the public CAs stay trusted (setup guide, section 4, "Providers in your own network")
- `RELEASE_CHECK_URL`: where the CRM looks for new releases, one plain GET a day from `worker` with nothing about
  the install in it; empty turns the check off. It replaces `RELEASE_CHECK`: an offline install writes it empty,
  and an update with `--offline` adds it empty (so does one of an install with `RELEASE_CHECK=off`)
  (`docs/distribution.md`)
- `capacity-check.sh`: tests on a staging install whether the server is big enough for size S, M or L (`docs/capacity-check.md`)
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

What's new for the people who use the CRM:
[What's new in 1.8.0](https://github.com/Moai-Team-LLC/player-pulse-on-premise/blob/main/docs/whats-new-1.8.md).

Updating from 1.7.x (`./update.sh 1.8.0`); the details are in the setup guide, "Updating from 1.7.x to 1.8.0".

**The update stops the CRM for a short time.** Usually a few minutes, longer with a lot of data. Plan a 30-minute
window. All data is kept, and you can go back to the previous version if needed.

**Before**

1. Update your staging install first.
2. Check the server: Docker Engine 24 and Docker Compose 2.20 or newer, `tar` and `sha256sum`, 5 GB free in Docker's
   data directory. On the bundled database also leave 1.2 times its size free in the install directory.
3. Check that email from the CRM arrives. After the update everyone signs in again and needs a code sent by email.
4. Copy `.env` off the server; the update asks you to confirm it.
5. External database: turn on point-in-time recovery or take a snapshot, and have the `DB_ADMIN_USER` password ready. A
   warning that it can't grant `pg_monitor` (DigitalOcean) is fine: the update goes on.
6. In the super admin panel, check the tenants' custom domains. Each one must be a plain hostname, and none may be the
   CRM's own main domain or the super admin domain.
7. A `*.override.yml` written for 1.7 stops the update before it changes anything: adapt it to the 1.8 services, or move
   it out of the install directory.
8. Tell the team that runs your game platform:
   - during the stop, the Connector API answers `502` with a 1.7 proxy config (`503` with the new one), and a push that
     got either must be sent again;
   - a player's `birth_date` in Connector API answers is now a date (`1990-01-15`), not a timestamp.

**During**

1. Run `./update.sh 1.8.0` inside `tmux` or `screen`. It checks everything first; a problem stops it there, with 1.7
   still running.
2. It asks before it stops the CRM. Staff can't work until it finishes.
3. If it's interrupted, run the same command again: it continues.

Without internet on the server, put the 1.8.0 `update.sh` in place first (setup guide, "Offline updates").

**After**

1. Sign in, open a player, and send one email or SMS.
2. Nothing in your proxy has to change today. To use the new channel types (SMTP, Custom HTTP, bridges), move webhooks to
   the integrations hostname (setup guide, "Old webhook URLs"). Do it before 2027-12-31 in any case: the old webhook URLs
   stop working in the first release after that date.
3. From now on, renew the licence in the super admin panel, not in `.env`. Your current key keeps working.
4. Monitoring stays off until you turn it on (`docs/monitoring.md`).
5. Dialing campaigns need setup in Voiso: the webhook must also send `dialer.call.*` and `dialer.numbers.deactivated`, and
   the contact center needs the "contact local time" feature. Start with a small campaign.

**Going back**

`./update.sh --rollback` returns to 1.7 and stops the CRM again for a short time. Players, transactions and messages
stay; data of the new features, such as campaigns and call notes, is lost, and everyone signs in again. First delete any
SMTP, Custom HTTP and bridge channels, because 1.7 can't use them and the rollback stops on them.
