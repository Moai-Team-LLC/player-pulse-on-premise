# Monitoring

[Русская версия](monitoring.ru.md)

The bundle has an optional `monitoring` profile: metrics, logs, dashboards
and alerts, all on your server. Grafana is the one screen for them. Nothing
leaves your server: Grafana's usage reporting, update checks, news feed and
plugin downloads are all off.

## What it runs

| Component           | What it does                                                                  | Memory limit |
| ------------------- | ----------------------------------------------------------------------------- | -----------: |
| `victoriametrics`   | stores the metrics; keeps **30 days**                                          |         512m |
| `victorialogs`      | stores the container logs; keeps **14 days**                                   |         512m |
| `grafana`           | dashboards, alert rules and notifications                                     |         512m |
| `fluentbit`         | reads the containers' logs into VictoriaLogs                                  |          96m |
| `node_exporter`     | the host: CPU, memory, swap, disks, clock                                     |          48m |
| `postgres_exporter` | the database (bundled or external), as the read-only role `pp_monitor`         |          64m |

About **1.7 GB of memory** together (the limits; each is a `.env` key, see
[Sizing](sizing.md)), plus disk for 30 days of metrics and 14 days of logs in
Docker's data directory.

Fluent Bit runs as root: Docker's log files are readable only by root. It
reads them read-only, with no Linux capabilities, and only this install's
containers. `docker compose -f docker-compose.on-premise.yml logs` keeps
working as before.

`postgres_exporter` connects with the same `DB_SSLMODE` and `DB_CA_CERT` as the
app. `DB_CA_CERT=system` (the provider's certificate chains to a public CA)
works there too, but only with `DB_SSLMODE=verify-full`: the exporter refuses
`sslrootcert=system` with any weaker mode and shows no database metrics.

## Turning it on or off

**On by default at install.** `install.sh` asks "Turn on monitoring?
[Y/n]"; `--monitoring=no` skips it. An install updated from 1.7 has it off
until you turn it on.

To turn it on later:

1. Add `monitoring` to `COMPOSE_PROFILES` in `.env`, keeping the other
   entries, e.g. `COMPOSE_PROFILES=bundled-redis,monitoring`.
2. Set `ALERT_EMAIL` in `.env` to the address that gets the alerts, and the
   alert email settings (below).
3. Check `DOCKER_ROOT_DIR` in `.env` against
   `docker info -f '{{.DockerRootDir}}'`: Fluent Bit reads the logs from there.
4. Start it:

   ```bash
   docker compose -f docker-compose.on-premise.yml up -d
   ```

5. Render the nginx config again, so the admin hostname serves `/grafana/`,
   and install it (section 6 of the [setup guide](setup-guide.md#6-setting-up-your-reverse-proxy)):

   ```bash
   ./proxy/render-nginx.sh
   ```

   Pass the same options as last time (`--tenant-domain=` …), and run the
   three steps of section 6 after it, `certbot` included. If nginx still runs
   the config you wrote for 1.7, do
   [First rendered config on an install updated from 1.7](setup-guide.md#first-rendered-config-on-an-install-updated-from-17)
   instead.

To turn it off, remove `monitoring` from `COMPOSE_PROFILES`, then remove its
containers (their data volumes stay, for when you turn it on again):

```bash
docker compose -f docker-compose.on-premise.yml --profile monitoring rm -sf victoriametrics victorialogs grafana fluentbit node_exporter postgres_exporter
./proxy/render-nginx.sh
```

## Grafana

Grafana is at `https://<SUPER_ADMIN_DOMAIN>/grafana/`, on the admin
hostname, which should be internal only. Log in as `admin` with the password
in `.env`, `GRAFANA_ADMIN_PASSWORD`.

## Alerts

### Alert email

Grafana sends alert email over SMTP to `ALERT_EMAIL` (`install.sh` asks for
it; the default is the super admin's email), from `MAIL_SENDER_EMAIL`.

- **`MAIL_PROVIDER=smtp`:** Grafana reuses the install's `SMTP_*` settings.
  Nothing else to set.
- **`MAIL_PROVIDER=mailgun`:** the app sends through Mailgun's API, which
  Grafana can't use. Give it the SMTP login of the same Mailgun domain
  (Mailgun → Sending → Domain settings → SMTP credentials): `install.sh` asks
  for it, and writes `ALERT_SMTP_*`.
- **Skipped:** `ALERT_SMTP_ENABLED=false`; alerts show only in Grafana, and
  the installer warns about it.

To turn alert email on later, set these in `.env` (for SMTP installs, only
the first two lines):

```
ALERT_EMAIL=ops@yourcompany.com
ALERT_SMTP_ENABLED=true
ALERT_SMTP_HOST=smtp.mailgun.org
ALERT_SMTP_PORT=587
ALERT_SMTP_USER=postmaster@mg.yourcompany.com
ALERT_SMTP_PASSWORD=<the Mailgun SMTP password>
```

Empty `ALERT_SMTP_*` values fall back to `SMTP_*`. Then restart Grafana:

```bash
docker compose -f docker-compose.on-premise.yml up -d grafana
```

Critical alerts repeat every 4 hours while they last, warnings every 24
hours.

Grafana can also notify Slack, Microsoft Teams, Telegram, PagerDuty and other
channels. The alert routing is part of the bundle's files, which updates
replace, so contact us if you need alerts sent somewhere other than email.

### Watchdog

The alerts can only reach you while the monitoring stack works. The
**watchdog** catches the case where it doesn't: an alert that always fires
sends a ping every 5 minutes to `WATCHDOG_URL`, a dead man's switch service
you choose (healthchecks.io or similar). When the pings stop, that service
alerts you on its own channels.

It's off by default, and **recommended**. Create a check with a 5-minute
period at your service, then set its URL in `.env` and restart Grafana:

```
WATCHDOG_URL=https://hc-ping.com/<your check's id>
```

```bash
docker compose -f docker-compose.on-premise.yml up -d grafana
```

The ping is an HTTP `POST` with the fixed body `{"watchdog": "ok"}`: nothing
about your install is sent.

While monitoring is on, `install.sh` (in its summary) and `update.sh` (at the
end of every update) remind you of what is missing:

- "Monitoring has no watchdog: nothing tells you if the monitoring stack
  itself stops." when `WATCHDOG_URL` is empty;
- that email alerts are off, and alerts show only in Grafana, when
  `ALERT_SMTP_ENABLED` isn't `true` ("Alert email" above).

### What the alerts cover

The thresholds are tuned for size S ([Sizing](sizing.md)). Every alert says
what to do in its description. The first table covers the server and the
services; the sections after it cover the CRM's own work, from the metrics
the app services serve.

| Alert             | Severity | Fires when                                                                    |
| ----------------- | -------- | ----------------------------------------------------------------------------- |
| `ProcessDown`     | critical | an app service (`api`, `connector`, `webhooks`, `worker`, `import`, `whatsapp`) isn't running or answering for a minute |
| `CopyMissing`     | warning  | an app service runs fewer copies than it did an hour ago, for 5 minutes (`<ROLE>_COPIES`, [setup guide](setup-guide.md#running-more-than-one-copy)). After you lower `<ROLE>_COPIES` on purpose it clears within the hour. It also clears after an hour if the copy is still gone, and a copy that never started after you raised `<ROLE>_COPIES` doesn't fire it: compare `docker compose -f docker-compose.on-premise.yml ps` with `<ROLE>_COPIES` even after it resolves |
| `RestartLoop`     | critical | a service restarted more than 3 times in 15 minutes                            |
| `DatabaseDown`    | critical | the database doesn't answer the monitoring user                                |
| `DiskAlmostFull`  | critical | a disk is more than 90% full                                                   |
| `DiskFilling`     | warning  | a disk is more than 80% full for 30 minutes                                    |
| `MemoryNearLimit` | warning  | a service uses more than 90% of its memory limit for 15 minutes                |
| `SwapInUse`       | warning  | the host has used more than 256 MB of swap for 30 minutes                      |
| `ClockSkew`       | warning  | the host clock is off by more than 0.5 seconds                                 |
| `VersionsDiffer`  | warning  | the services run more than one version for 15 minutes (an unfinished update)   |
| `DBConnectionsHigh` | warning | database connections are above 80% of `max_connections`                       |
| `ErrorRateHigh`   | critical | a service logged more than 20 ERROR lines in 5 minutes                         |
| `PanicLogged`     | critical | a service recovered from a crash (panic) in the last 5 minutes                 |
| `Watchdog`        | —        | always: the watchdog ping (above)                                              |

### Requests and the Connector

| Alert                  | Severity | Fires when                                                              |
| ---------------------- | -------- | ----------------------------------------------------------------------- |
| `ApiErrorRateHigh`     | critical | more than 5% of API requests end in a server error                      |
| `ApiLatencyHigh`       | warning  | 95% of API requests take more than 1 second                             |
| `RouteSlowRequests`    | warning  | over 10% of one route's requests take more than 2.5 seconds (50+ requests in 30 minutes; the websocket and file downloads not counted) |
| `ConnectorSlowRequests` | warning | over 10% of one Connector route's requests take more than 5 seconds (50+ requests in 30 minutes) |
| `ConnectorRejections`  | warning  | more than 20% of the Connector requests are rejected                     |
| `ConnectorItemsFailed` | warning  | more than 5% of the items in Connector bulk pushes fail                  |
| `ConnectorSilent`      | warning  | no Connector data has arrived for 6 hours                                |
| `FailedLoginSpike`     | warning  | many failed logins in 10 minutes                                         |

The dashboard **App: HTTP and Connector** shows which routes fail or are
slow, and the error codes the Connector answers.

### Background jobs

The `worker` service carries out the CRM's background jobs in five queues:
`interactive` (what users start: sends, calls), `grants` (bonus grants),
`bulk` (campaigns and big batches), `maintenance` and `sweeps` (periodic
jobs). `import` runs the imports. The queue metrics and the dashboard
**App: Jobs and queues** cover all five queues; only `interactive`, `bulk` and
`maintenance` have a queue alert. A failed bonus grant shows in the job
results of `worker` (kind `platform.bonus_grant.send`, result `failed`), and
a growing `grants` backlog shows only on the dashboard. WhatsApp
work doesn't go through these queues: see [WhatsApp](#whatsapp).

| Alert                   | Severity | Fires when                                                             |
| ----------------------- | -------- | ---------------------------------------------------------------------- |
| `InteractiveQueueStuck` | critical | a job has waited more than 5 minutes in the `interactive` queue         |
| `BulkQueueSlow`         | warning  | a job has waited more than an hour in the `bulk` queue                  |
| `MaintenanceQueueSlow`  | warning  | a job has waited more than 30 minutes in the `maintenance` queue        |
| `JobsFailing`           | warning  | more than 5 jobs of one kind failed for good in 30 minutes              |
| `PeriodicJobsLate`      | warning  | a periodic job has not completed for twice its interval                 |
| `LoopNotRunning`        | warning  | a loop of a service is not running                                      |
| `ImportWorkerStalled`   | warning  | the import service has not finished a pass in 15 minutes                |
| `ImportJobsFailing`     | warning  | an import failed or lost its lease in the last hour                     |

The dashboard **App: Jobs and queues** shows the backlog per queue and the
results per job kind. To change how many jobs run at once, see "Background
jobs" in section 2 of the [setup guide](setup-guide.md#background-jobs).

### Providers and webhooks

| Alert                    | Severity | Fires when                                                            |
| ------------------------ | -------- | --------------------------------------------------------------------- |
| `ProviderSendsFailing`   | warning  | more than 20% of one provider's sends fail                            |
| `ProviderSendsUncertain` | warning  | a send got no answer: it may or may not have arrived                  |
| `ProviderRateLimited`    | warning  | a provider rate-limited the CRM more than 10 times in 15 minutes      |
| `WebhooksSilent`         | warning  | no webhook from a provider has arrived for 6 hours                    |
| `WebhookAuthFailures`    | warning  | more than 20 webhooks of a provider failed authentication in 15 minutes |
| `EmailBounceRateHigh`    | warning  | more than 5% of emails bounced in the last hour                       |
| `EmailComplaints`        | warning  | a recipient marked an email as spam in the last day                   |

A provider's send limit is set per integration in the CRM (the rate limit
per second in the integration's settings), not in `.env`: lower it there when
`ProviderRateLimited` fires. The dashboard **App: Providers and WhatsApp**
shows the sends and webhooks per provider.

### WhatsApp

| Alert                      | Severity | Fires when                                                          |
| -------------------------- | -------- | ------------------------------------------------------------------- |
| `WhatsAppManyDisconnected` | critical | more than half of the WhatsApp sessions are disconnected            |
| `WhatsAppQueueStuck`       | warning  | a WhatsApp command has waited more than 5 minutes                   |
| `WhatsAppNoCapacity`       | warning  | a WhatsApp number has had no process to hold it for 10 minutes      |
| `WhatsAppCommandsFailing`  | warning  | more than 5 commands of one kind failed for good in 30 minutes      |
| `WhatsAppNeedsRelink`      | warning  | a WhatsApp number is logged out or banned                           |

Several copies of `whatsapp` can run side by side; each number is held by one
of them, and only that copy does the number's work: sends, edits, unlinks (its
"commands"). A command that waits too long expires: a message is not sent
later than an hour after it was written.

One copy holds at most `WHATSAPP_MAX_ACCOUNTS` numbers. When
`WhatsAppNoCapacity` fires, there are more numbers than places: start another
`whatsapp` copy or raise the limit (see [sizing](sizing.md)). The numbers
without a place show a connection problem in the CRM and connect by themselves
when a place is free. The dashboard **App: Providers and WhatsApp** shows the
numbers held and the places per copy, the numbers without a process, and the
commands waiting and their results.

### Licence

| Alert                | Severity | Fires when                                                                |
| -------------------- | -------- | ------------------------------------------------------------------------- |
| `LicenceRestricted`  | critical | the grace period is over: sending, calls, bonus grants and campaigns are paused |
| `LicenceGrace`       | critical | the licence has expired and runs in its 14-day grace period               |
| `LicenceExpiresSoon` | warning  | the licence expires within 30 days                                        |

Paste a renewed key in the super admin panel, page **License**: see
"Licence" in section 9 of the [setup guide](setup-guide.md#licence).

### Keys

| Alert             | Severity | Fires when                                                                   |
| ----------------- | -------- | ---------------------------------------------------------------------------- |
| `KeyCanaryFailed` | critical | an encryption key in `.env` does not match the data in the database          |

Stop the app services at once, so nothing is written with the wrong key,
then follow [PP-KEY-001](checks.md#pp-key-001):

```bash
docker compose -f docker-compose.on-premise.yml stop api connector webhooks worker import whatsapp
```

### Partitions

| Alert                  | Severity | Fires when                                                             |
| ---------------------- | -------- | ---------------------------------------------------------------------- |
| `PartitionMissing`     | critical | a table has no partition for next month                                |
| `PartitionsRunningLow` | warning  | a table has partitions for less than 2 months ahead                    |

The partitions are created by a periodic job of `worker`: its log says why it
didn't. No write fails while a partition is missing: the row goes to the
table's default partition, and the same job moves it into its month's partition
once it creates that partition. Data the Connector sends for months older than
the partitions (a history backfill) takes the same path: the job creates those
months and moves the rows.

### Platform services

| Alert               | Severity | Fires when                                                                 |
| ------------------- | -------- | -------------------------------------------------------------------------- |
| `ValkeyDown`        | critical | Valkey does not answer                                                     |
| `DBPoolBusy`        | warning  | a service uses more than 90% of its database connections                   |
| `SlowQueries`       | warning  | a service ran more than 20 slow queries in 15 minutes                      |
| `StorageErrors`     | warning  | a service got more than 5 storage (S3) errors on one operation in 15 minutes |
| `ValkeyMemoryHigh`  | warning  | Valkey uses more than 90% of its memory limit                              |
| `ValkeyEvicting`    | warning  | Valkey is out of memory and evicts keys                                    |
| `RateLimiterErrors` | warning  | a rate limiter cannot reach Valkey (requests pass unlimited meanwhile)     |
| `PanicsRecovered`   | warning  | a service recovered from a panic                                           |

A query is slow above `DB_SLOW_QUERY_THRESHOLD` (500 ms by default): the log
line names the query, never its data. `SlowQueries` stays quiet
for 20 minutes after a service starts. The dashboard **App: Platform** shows
the database pool, slow queries, storage calls and Valkey.

### Certificates

`worker` checks the certificates of the CRM's hostnames every 6 hours.

| Alert                    | Severity | Fires when                                                          |
| ------------------------ | -------- | ------------------------------------------------------------------- |
| `TLSCertExpiresVerySoon` | critical | a certificate expires in less than 3 days                           |
| `TLSCertExpiresSoon`     | warning  | a certificate expires in less than 14 days                          |
| `TLSCheckFailing`        | warning  | a hostname fails the TLS check                                      |

### Backups

Bundled database only.

| Alert              | Severity | Fires when                                                              |
| ------------------ | -------- | ----------------------------------------------------------------------- |
| `BackupDumpTooOld` | critical | no good nightly dump in the last 26 hours, or no run has succeeded yet  |

It stays quiet with `BACKUP_NIGHTLY=false` and on a fresh install until 26
hours pass. What to do: "Nightly backup" in
[Backups and restore](backups.md#nightly-backup).

### Silencing alerts for a stopped update

A stopped update ([Live and stopped updates](setup-guide.md#live-and-stopped-updates))
stops the app services on purpose, so `ProcessDown` fires for each of them and
sends one critical email per service. To avoid the noise, silence it before
you start `update.sh`:

1. In Grafana, open **Alerting → Silences → Add silence**.
2. Set the duration to your update window plus about 15 minutes.
3. Add the matcher `alertname` `=` `ProcessDown` and save.

The silence ends by itself. Silence only `ProcessDown`: `RestartLoop`,
`DatabaseDown` and the others still tell you if something else goes wrong
during the window. If the update fails and you stay stopped past the window,
the alert comes back, which is what you want.

## Dashboards

In Grafana, folder **Player Pulse**:

| Dashboard   | Shows                                                                                         |
| ----------- | --------------------------------------------------------------------------------------------- |
| Overview    | services up, database, versions running, fullest disk, host memory, DB connections, ERROR lines |
| Processes   | per service and copy: memory against its limit, Go heap, goroutines, garbage collection, CPU, open files |
| Host        | CPU, memory, swap, disks, network, clock offset                                                |
| Postgres    | connections by state, database size, transactions per second, cache hit ratio, deadlocks       |
| Logs        | ERROR lines per service, the top ERROR and WARN messages, the latest lines, one request's lines |
| App: HTTP and Connector | requests by status, server errors per route, latency, rate limits, websockets, Connector pushes and rejections, logins |
| App: Jobs and queues | jobs per queue and state, the oldest waiting job, failures per kind, periodic jobs, loops, partitions ahead, imports |
| App: Providers and WhatsApp | provider calls and sends per provider, rate-limit waits, webhooks, email events, WhatsApp sessions and accounts |
| App: Platform | database pool and slow queries, storage calls, Valkey, certificates, licence stage and days left, key check, nightly backup |

### Finding a user's error reference

When the CRM shows a user an error, it carries a short reference: the
request id. To see what happened:

1. Open the **Logs** dashboard.
2. Paste the reference into the **Request id** box at the top.
3. The panel "One request" lists every log line of that request, from every
   service.

Log lines carry no player personal data. Read them before you share any with
support.

## Your own monitoring

If you run your own monitoring (Prometheus, VictoriaMetrics, Grafana, a log
platform), use the same files instead of, or next to, the profile:

- **Metrics:** each app service serves `/metrics` on its ops port **8090**,
  on the Compose network `<project>_internal` (the project is the install
  directory's name). The port is never published and must never go through
  your reverse proxy. Scrape it from a container on that network;
  `monitoring/victoriametrics/scrape.yml` shows the targets.
  `monitoring/METRICS.md` lists every metric and its labels; its section
  "App metrics" covers the CRM's own (`pp_*`) metrics and how to aggregate
  them. Give every app target a `role` label with the service name (`api`,
  `worker`, ...), as the shipped scrape config does: the rules and
  dashboards group by it. When you query `pg_stat_activity_count`, aggregate
  it: its labels are many.
- **Logs:** every service writes JSON lines to its standard output. Collect
  the containers' logs (Docker's `json-file` driver, 50 MB × 5 files per
  container).
- **Alerts:** load `monitoring/alerts/rules.yml` (Prometheus rule format)
  into your Prometheus or vmalert: the server rules and the CRM's own rules
  (group `player-pulse-app`). `ErrorRateHigh` and `PanicLogged` are
  log-based and live in Grafana's format
  (`monitoring/grafana/provisioning/alerting/log-rules.yaml`): rebuild them in
  your log platform.
- **Dashboards:** import `monitoring/grafana/dashboards/*.json` into your
  Grafana, with a Prometheus-compatible data source (and the VictoriaLogs
  plugin for the Logs dashboard), the four `app-*.json` ones included.

For `postgres_exporter` of your own, use the `pp_monitor` role and
`DB_MONITOR_PASSWORD` from `.env`: it can read server statistics, and no data.
