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
| `grafana`           | dashboards, alert rules and notifications                                     |         256m |
| `fluentbit`         | reads the containers' logs into VictoriaLogs                                  |          96m |
| `node_exporter`     | the host: CPU, memory, swap, disks, clock                                     |          48m |
| `postgres_exporter` | the database (bundled or external), as the read-only role `pp_monitor`         |          64m |

About **1.5 GB of memory** together (the limits; each is a `.env` key, see
[Sizing](sizing.md)), plus disk for 30 days of metrics and 14 days of logs in
Docker's data directory.

Fluent Bit runs as root: Docker's log files are readable only by root. It
reads them read-only, with no Linux capabilities, and only this install's
containers. `docker compose logs` keeps working as before.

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

### What the alerts cover

The thresholds are tuned for size S ([Sizing](sizing.md)). Every alert says
what to do in its description.

| Alert             | Severity | Fires when                                                                    |
| ----------------- | -------- | ----------------------------------------------------------------------------- |
| `ProcessDown`     | critical | an app service (`api`, `connector`, `webhooks`, `worker`, `import`, `whatsapp`) isn't running or answering for a minute |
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
| Processes   | per service: memory against its limit, Go heap, goroutines, garbage collection, CPU, open files |
| Host        | CPU, memory, swap, disks, network, clock offset                                                |
| Postgres    | connections by state, database size, transactions per second, cache hit ratio, deadlocks       |
| Logs        | ERROR lines per service, the top ERROR and WARN messages, the latest lines, one request's lines |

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
  `monitoring/METRICS.md` lists every metric and its labels. When you query
  `pg_stat_activity_count`, aggregate it: its labels are many.
- **Logs:** every service writes JSON lines to its standard output. Collect
  the containers' logs (Docker's `json-file` driver, 50 MB × 5 files per
  container).
- **Alerts:** load `monitoring/alerts/rules.yml` (Prometheus rule format)
  into your Prometheus or vmalert. `ErrorRateHigh` and `PanicLogged` are
  log-based and live in Grafana's format
  (`monitoring/grafana/provisioning/alerting/log-rules.yaml`): rebuild them in
  your log platform.
- **Dashboards:** import `monitoring/grafana/dashboards/*.json` into your
  Grafana, with a Prometheus-compatible data source (and the VictoriaLogs
  plugin for the Logs dashboard).

For `postgres_exporter` of your own, use the `pp_monitor` role and
`DB_MONITOR_PASSWORD` from `.env`: it can read server statistics, and no data.
