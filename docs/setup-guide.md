# Player Pulse — On-Premise Installation Guide

[Русская версия](setup-guide.ru.md)

This guide walks you through installing Player Pulse on your own server, from a
bare Linux machine to a fully running, publicly accessible CRM, and through
updating it later.

Other pages:

- [Sizing](sizing.md): how big the servers should be
- [Pilot checklist](pilot-checklist.md): a pilot install within an hour
- [Backups and restore](backups.md): what to back up, how to restore, moving to an external Postgres
- [Monitoring](monitoring.md): metrics, logs, Grafana and alerts
- [Distribution](distribution.md): registry mirrors, offline installs, verifying a release

---

## 1. Overview

Player Pulse runs as a set of Docker containers on your server. The backend is
one image that runs in several roles:

| Service      | What it does                                                                                                     |
| ------------ | ---------------------------------------------------------------------------------------------------------------- |
| `api`        | Main CRM backend, used by the CRM and the super admin panel                                                      |
| `connector`  | The Connector API your game platform pushes player data into                                                     |
| `webhooks`   | Receives provider webhooks (email delivery, SMS, calls, chats) for every integration                             |
| `worker`     | Background jobs: outgoing email, SMS and events, bonus grants, campaigns, periodic jobs                          |
| `import`     | Player and lead imports from CSV / Excel files                                                                   |
| `whatsapp`   | WhatsApp chats with players and leads                                                                            |
| `migrate`    | Database migrations. It doesn't run all the time: `install.sh` and `update.sh` run it as a step of their own      |
| `tools`      | The checks and one-off commands (`player-pulse doctor`, `verify`, `restore`, `sample-data`). Like `migrate`, it runs only when called (profile `tools`) |
| `frontend`   | The CRM web interface your team uses                                                                             |
| `superadmin` | The super admin panel: tenants, projects, users                                                                  |
| `postgres`   | Bundled database (profile `bundled-db`): for pilots and evaluation; production uses an external Postgres          |
| `backup`, `backup_upload` | Bundled database only: the nightly dump into your S3 bucket (`BACKUP_NIGHTLY`, `BACKUP_TIME_UTC`; see [Backups and restore](backups.md#nightly-backup)) |
| `valkey`     | Bundled cache (profile `bundled-redis`): rate limits and caches, fine for production                             |
| monitoring   | Optional (profile `monitoring`, on by default): metrics, logs, Grafana and alerts; see [Monitoring](monitoring.md) |

**Integrations need no containers.** Email, telephony, SMS, chat and WhatsApp
all run inside the services above. You configure each integration per
project, inside the CRM (project settings), once you're logged in. There is
nothing to activate on the server.

**Three hostnames, one per audience:**

| Hostname     | `.env` key            | Who uses it                                          | Reach                         |
| ------------ | --------------------- | ---------------------------------------------------- | ----------------------------- |
| CRM          | `BASE_DOMAIN`         | your staff                                           | may be VPN-only               |
| integrations | `INTEGRATIONS_DOMAIN` | your game platform (Connector API), provider webhooks | public, or allow-listed       |
| admin        | `SUPER_ADMIN_DOMAIN`  | the super admin panel and Grafana                    | internal only                 |

Uploaded files (logos, email images, import files and reports, call
recordings) are stored in **your own S3-compatible bucket**. See "Preparing
Object Storage" in section 2.

Everything ships as public, pre-built Docker images: no credentials are
needed to pull them. The one thing that gates access is your **license key**,
provided when your contract is signed. The scripts never collect or upload
anything from your server.

All services listen only on `BIND_ADDRESS` (`127.0.0.1` by default), so
nothing but your reverse proxy (section 6) can reach them. From the internet,
your server only needs to accept SSH, HTTP and HTTPS (section 7).

---

## 2. Support Matrix and Prerequisites

### Support matrix

| Area            | Supported                                                                                                                                                                  |
| --------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Operating system | Linux x86_64. Tested on Ubuntu 22.04 and 24.04, Debian 12, Rocky Linux 9 and AlmaLinux 9. Other Linux distributions with Docker should work                               |
| CPU             | x86_64 (amd64). arm64 on request                                                                                                                                             |
| Containers      | Docker Engine 24 or newer with Docker Compose 2.20 or newer. Podman isn't supported                                                                                         |
| Database        | Postgres 17 or newer. Production: an external Postgres (a cloud provider's managed Postgres, or your own run by your DBA). The bundled Postgres: pilots and evaluation only |
| Cache           | The bundled Valkey (default, fine for production), or your own Redis 7.2+ / Valkey                                                                                          |
| File storage    | Any S3-compatible storage. Tested on DigitalOcean Spaces and RustFS; AWS S3 and other S3-compatible services should work but aren't tested. None is bundled                |
| Browsers        | Current Chrome, Edge, Firefox and Safari                                                                                                                                     |
| Tools on the server | `curl`, `openssl`, `tar` and `sha256sum`. Python is no longer needed                                                                                                     |

How big the servers should be: [Sizing](sizing.md). For a pilot on one VM:
[Pilot checklist](pilot-checklist.md).

**Database connections: direct or session mode only.** Connect the app to
Postgres directly, or through a pooler in **session** mode. Transaction-mode
poolers (PgBouncer with `pool_mode=transaction`, a provider's "transaction"
pool) aren't supported: the app caches prepared statements, and sets its
per-role timeouts (`DB_STATEMENT_TIMEOUT`, `DB_LOCK_TIMEOUT`,
`DB_IDLE_IN_TRANSACTION_TIMEOUT`) as connection startup parameters. Neither
works through a transaction-mode pooler.

### What you need

- A Linux server matching the matrix above, with root or sudo access
- `docker compose version` showing 2.20 or newer
- Three hostnames pointed at your server's IP (or at your reverse proxy),
  one per audience (section 1), for example:
  - `crm.yourcompany.com` for the CRM
  - `int.yourcompany.com` for integrations
  - `admin.yourcompany.com` for the super admin panel and Grafana
- Your **license key** (sent to you separately, at contract signing)
- A way to send email: a Mailgun account, or SMTP credentials from any
  provider (your own mail server, Amazon SES, SendGrid, Postmark, ...)
- An **S3-compatible bucket** and an access key for it (below)
- An **external Postgres 17 or newer** for production (below)
- An **encrypted disk** on the server (encryption at rest; your cloud
  provider's disk encryption counts)

You do **not** need a GitHub account, token or any other credentials to
download the release or pull the images.

You don't need any integration's credentials (Mailgun for player
communication, telephony, SMS, chat, WhatsApp) to install. They're entered
later, per project, inside the CRM's project settings.

### Preparing Object Storage

Do this before running the installer: it asks for these values.

1. **Create a bucket** with your provider. Keep it **private**: no public
   access, no public listing, no CDN. Player Pulse serves uploaded images
   itself at `https://<your CRM domain>/api/v1/public/files/...`, so the bucket
   never needs to be reachable from the internet.
2. **Create an access key limited to that one bucket**, with read, write,
   delete and list permissions. Don't use an account-wide or admin key: if the
   key ever leaks, it should only expose this bucket.
3. **Note down five values:**

   | Value      | Example                                                                     |
   | ---------- | --------------------------------------------------------------------------- |
   | Endpoint   | `https://fra1.digitaloceanspaces.com`, `https://s3.eu-central-1.amazonaws.com` |
   | Region     | `fra1` (Spaces), `eu-central-1` (AWS)                                       |
   | Bucket     | `player-pulse-files`                                                        |
   | Access key | from step 2                                                                 |
   | Secret key | from step 2                                                                 |

   The endpoint is the provider's API address only, **without** the bucket
   name in it.

#### Self-hosted storage

If files must stay on your own servers, run an S3-compatible server yourself.
We suggest [RustFS](https://rustfs.com/), which we test against:

- give it its own disk, or its own server, with backups of that disk;
- pin an exact version and update it deliberately, as you would the database;
- you run it: Player Pulse doesn't bundle, start or update it.

Then create the bucket and the access key as above, and use its address as
the endpoint.

### Database

Player Pulse needs **Postgres 17 or newer**. For production, use an
**external Postgres**: a managed Postgres from a cloud provider
(DigitalOcean, AWS RDS, Google Cloud SQL, Azure Database for PostgreSQL
Flexible Server, ...) or your own, run by your DBA. It takes care of backups,
point-in-time recovery and high availability.

The bundle also contains a Postgres container (the `bundled-db` profile). It's
meant **for pilots and evaluation**: one copy of the data, on one disk, with
no point-in-time recovery and no high availability. To move a bundled
installation to an external Postgres later, see
[Moving from the bundled database to an external Postgres](backups.md#moving-from-the-bundled-database-to-an-external-postgres).

#### Preparing a managed database

Do this before running the installer: it asks for these values.

1. **Create the database** (e.g. `player_pulse`) as the provider's admin user
   (see the table below). That user must own the database. For example, in
   `psql` connected as the admin user: `CREATE DATABASE player_pulse;`
2. **Allow this server's IP** in the provider's firewall ("trusted sources",
   "authorized networks", or similar).
3. **Download the provider's CA certificate** to this server (see the table).
   The app connects over TLS and checks the server's certificate against it
   (`DB_SSLMODE=verify-full`).
4. **Turn on automated backups and point-in-time recovery**, if they aren't
   on by default.

| Provider                | Admin user (`DB_ADMIN_USER`)             | Default port | CA certificate                                                |
| ----------------------- | ---------------------------------------- | -----------: | ------------------------------------------------------------- |
| DigitalOcean            | `doadmin`                                |        25060 | "Download CA certificate" in the cluster's connection details |
| AWS RDS                 | the master user you set for the instance |         5432 | AWS's global bundle, `global-bundle.pem`                      |
| Google Cloud SQL        | `postgres`                               |         5432 | the instance's server CA, `server-ca.pem`                     |
| Azure (Flexible Server) | the server admin you set for the server  |         5432 | chains to public CAs: use `system` instead of a file          |

The installer copies the CA file to `certs/db-ca.crt` (a Redis CA to
`certs/redis-ca.crt`) and writes `DB_CA_CERT=certs/db-ca.crt` into `.env`.
`certs/` is mounted read-only into the containers at the same relative path,
so the same value works on the server and inside them. When the provider's
certificate chains to a public CA, use `system` instead of a file.

The admin user's password is asked once while the installer sets up the
database roles (or read from the `PGPASSWORD` environment variable), and is
never stored. The app itself never connects as the admin user, only as its
own roles (see "Database access" in section 7). Setting up the roles checks
that the server runs Postgres 17 or newer and that the `pg_trgm` and
`btree_gist` extensions are available, and stops with a clear message if not.

Setting up the roles also grants the built-in `pg_monitor` role to
`pp_monitor`, the read-only role of the monitoring profile, when the admin
user may grant it (AWS RDS, Google Cloud SQL and Azure allow it). When it
can't, as on DigitalOcean, the step prints the warning
`... can't grant pg_monitor to pp_monitor` and goes on: monitoring works, and
the database dashboard only misses other sessions' queries and some
server-wide statistics.

The database settings in `.env` (`install.sh` writes them for you):

| Key                      | External database                                   | Bundled database          |
| ------------------------ | --------------------------------------------------- | ------------------------- |
| `DB_HOST`, `DB_PORT`     | from your provider                                  | empty                     |
| `DB_NAME`                | the database you created                            | `player_pulse`            |
| `DB_SSLMODE`             | `verify-full`                                       | empty                     |
| `DB_CA_CERT`             | `certs/<file>`, or `system` for a public CA         | empty                     |
| `DB_ADMIN_USER`          | the provider's admin user that created the database | empty                     |
| `DB_USER`, `DB_PASSWORD` | empty                                               | the container's superuser |

An empty `DB_HOST` means the bundled container: `COMPOSE_PROFILES` then
includes `bundled-db`.

#### Valkey (or your own Redis)

Valkey holds only rate limits and caches, and saves them to disk
(append-only file). Nothing in it needs a backup. The bundled Valkey
container (the `bundled-redis` profile) is the default and **fine for
production**.

Your own Redis 7.2+ or Valkey is optional (`--redis=managed`). Allow this
server's IP in its firewall, then give the installer its host, port, username
(only if your provider uses one), password and TLS setting. In `.env` these
are `REDIS_HOST`, `REDIS_PORT`, `REDIS_USERNAME`, `REDIS_PASSWORD`,
`REDIS_TLS` (`true` for a managed one) and `REDIS_CA_CERT` (`certs/<file>`, or
empty when the provider's certificate chains to a public CA). An empty
`REDIS_HOST` means the bundled container: `COMPOSE_PROFILES` then includes
`bundled-redis`.

#### Connection budget

Every app service keeps its own pool of database connections. The defaults:

| Service     | Up to |
| ----------- | ----: |
| `api`       |    10 |
| `connector` |     5 |
| `webhooks`  |     4 |
| `worker`    |    20 |
| `import`    |     6 |
| `whatsapp`  |    10, plus 2 fixed, plus up to 10 for its session store (`WHATSAPP_DB_MAX_CONNS`), **per process** |

The 2 fixed connections of `whatsapp` hold the locks on its numbers and listen
for new work. They are outside the pool: `DB_MAX_CONNS` doesn't change them.

With one process of each service that is **67 connections at most**: 55 in the
pools, 2 fixed and 10 for the session store. Each further copy of a service
adds its pool again; a further `whatsapp` copy adds 22.

`migrate` and `tools` connect briefly during an install, an update or a
check, `backup_upload` once a night, and the monitoring profile's
`postgres_exporter` holds a few connections as `pp_monitor`.

**A pool is per copy.** A service running several copies (`<ROLE>_COPIES`,
"Running more than one copy" in section 4) opens one pool in each copy:
two copies of `worker` hold up to 40. `whatsapp` holds its 2 fixed
connections and its session store in each copy too.

Each service's pool has its own key in `.env`, listed commented out with its
default in `.env.example`:

| Service     | Key                         | Default |
| ----------- | --------------------------- | ------: |
| `api`       | `API_DB_MAX_CONNS`          |      10 |
| `connector` | `CONNECTOR_DB_MAX_CONNS`    |       5 |
| `webhooks`  | `WEBHOOKS_DB_MAX_CONNS`     |       4 |
| `worker`    | `WORKER_DB_MAX_CONNS`       |      20 |
| `import`    | `IMPORT_DB_MAX_CONNS`       |       6 |
| `whatsapp`  | `WHATSAPP_APP_DB_MAX_CONNS` |      10 |

`WHATSAPP_DB_MAX_CONNS` (default 10) is the session store's pool of
`whatsapp`, on top of `WHATSAPP_APP_DB_MAX_CONNS`.

The sum to check: for every service, its copies × its pool; for `whatsapp`,
its copies × (pool + 2 + `WHATSAPP_DB_MAX_CONNS`); plus 5 spare for
`migrate`, `tools`, `backup_upload` and `postgres_exporter`. Keep it
**below your database's connection limit**, with room left for your own
admin sessions. Managed plans often have small limits: check yours. With
one copy of each service and the defaults, that is 67 + 5 = 72. Two copies
of `api` and `worker` add 30: 102.

To change a pool, add its key to `.env`, check the sum, then run
`docker compose -f docker-compose.on-premise.yml up -d`. `DB_MAX_CONNS` in
`.env` sets the pool size of **every** service whose own
`<ROLE>_DB_MAX_CONNS` isn't set; set it only to lower the total. Version 1.7 wrote
`DB_MAX_CONNS=10` into `.env`; the 1.8.0 update removes that line so the
defaults above apply (any other value you set stays). The bundled database
allows `PG_MAX_CONNECTIONS` connections (150 by default).

#### Background jobs

`worker` runs the CRM's background jobs from queues in the database: sends,
calls, bonus grants, campaigns and periodic jobs. `whatsapp` works its own
queue, which has no settings here. The defaults fit size S and M; change
them only when the dashboard **App: Jobs and queues** shows jobs waiting
while the database has room ([Monitoring](monitoring.md#background-jobs)). The keys are listed,
commented out with their defaults, in `.env.example`; `.env` doesn't have
them until you add them:

| Key                              | Default | What it sets                                                           |
| -------------------------------- | ------: | ---------------------------------------------------------------------- |
| `RIVER_INTERACTIVE_WORKERS`      |      20 | jobs at once that users start: sends, calls                            |
| `RIVER_GRANT_WORKERS`            |      20 | bonus grants at once                                                   |
| `RIVER_BULK_WORKERS`             |      10 | campaign and batch jobs at once                                        |
| `RIVER_MAINTENANCE_WORKERS`      |      12 | maintenance jobs at once                                               |
| `RIVER_SWEEP_WORKERS`            |       4 | periodic jobs at once                                                  |
| `RIVER_COMPLETED_RETENTION`      |    336h | how long finished jobs are kept (14 days)                              |
| `RIVER_FAILED_RETENTION`         |   2160h | how long failed or cancelled jobs are kept (90 days)                   |
| `RIVER_POLL_ONLY`                |   false | leave `false` (below)                                                  |

To change one, add `KEY=value` to `.env` and run
`docker compose -f docker-compose.on-premise.yml up -d`.

More jobs at once need more database connections. Give them to `worker`
with its own key (`WORKER_DB_MAX_CONNS`, table above), not with
`DB_MAX_CONNS`, which sets the pool of every service whose own key isn't
set. Check the
sum from "Connection budget" (copies × pool) against the database's limit;
on the bundled database, raise `PG_MAX_CONNECTIONS` first.

Leave `RIVER_POLL_ONLY` at `false`. On a supported connection (direct or
session mode, see "Database connections" in the support matrix above) the
database tells `worker` and `whatsapp` about new work at once. With `true`
they find it by polling instead, about a second later.

**Provider send limits are not in `.env`.** Each integration has its own
rate limit per second, set in the CRM on the integration's settings
(project settings). Set it to what your provider allows.

---

## 3. Getting the Files

Install from the release archive of a version, published on the
[releases page](https://github.com/Moai-Team-LLC/player-pulse-on-premise/releases).
The repository itself is for reading the scripts; a `git clone` is no longer
the way to install.

Set the version you're installing, then download the archive and its
checksum file:

```bash
VERSION=1.8.0
curl -fLO "https://github.com/Moai-Team-LLC/player-pulse-on-premise/releases/download/v${VERSION}/player-pulse-${VERSION}.tar.gz"
curl -fLO "https://github.com/Moai-Team-LLC/player-pulse-on-premise/releases/download/v${VERSION}/SHA256SUMS"
```

Check the archive against the checksum:

```bash
sha256sum -c --ignore-missing SHA256SUMS
```

It must print `player-pulse-<version>.tar.gz: OK`. Anything else means the
download is damaged: download it again.

Optionally, check that the files were built by our release workflow with
`cosign`: see [Verifying a release](distribution.md#verifying-a-release).

Extract it into the **install directory**, for example `/opt/player-pulse`.
`.env` and everything the scripts create live there, and updates happen in
place, so pick its final place now and keep it: the folder name is also the
Docker Compose project name.

```bash
sudo mkdir -p /opt/player-pulse && sudo chown "$USER" /opt/player-pulse
tar -xzf "player-pulse-${VERSION}.tar.gz" --strip-components=1 -C /opt/player-pulse
cd /opt/player-pulse
```

**No internet on the server?** Use the offline bundle instead: see
"Offline install" in section 4.

---

## 4. Running the Installer

### Checking Readiness First (Optional)

`install.sh` runs this automatically as its first step, but you can also run
it on its own, any time, even days before you're ready to install:

```bash
./preflight.sh --domain=crm.yourcompany.com --integrations-domain=int.yourcompany.com --super-admin-domain=admin.yourcompany.com
```

It checks:

- the operating system against the support matrix, the CPU architecture,
  Docker Engine and the Compose plugin, and the tools (`openssl`, `curl`,
  `tar`, `sha256sum`);
- that the image registry is reachable (skipped with `--offline`);
- free disk space where Docker keeps its data (40 GB recommended) and memory
  (8 GB recommended);
- DNS for the hostnames you pass, and whether a host firewall is on;
- that WhatsApp (`web.whatsapp.com` on 443) is reachable;
- port conflicts, and whether `BIND_ADDRESS` exposes the app ports;
- leftover containers from an earlier attempt;
- with `--db-host=` / `--redis-host=`, or once `.env` exists, that an external
  database and Redis are reachable, and their TLS settings;
- once `.env` exists, that your S3 endpoint and your Mailgun or SMTP server
  are reachable.

It prints every issue it finds in one pass rather than stopping at the first.
It's read-only: nothing it does changes your system. If you already know
your custom ports, pass them the same way you would to `install.sh`:

```bash
./preflight.sh --api-port=8080 --grafana-port=3012
```

It exits 0 if nothing is blocking, 1 if something critical needs fixing first
(warnings never block).

### Running the Installer

Run the installer from the extracted folder and answer the prompts:

```bash
./install.sh
```

You'll be asked for:

| Prompt                                                                   | What to enter                                                                                                  |
| ------------------------------------------------------------------------ | -------------------------------------------------------------------------------------------------------------- |
| Domain for the main CRM                                                  | e.g. `crm.yourcompany.com`                                                                                     |
| Domain for integrations                                                  | e.g. `int.yourcompany.com`: the Connector API and provider webhooks                                            |
| Domain for the super admin panel                                         | e.g. `admin.yourcompany.com`: also serves Grafana                                                              |
| License key                                                              | Provided at contract signing (input is hidden). Read on the first start, then kept in the database: renew it later in the super admin panel (section 9, "Licence") |
| Mail provider                                                            | `mailgun` or `smtp`                                                                                            |
| _(if mailgun)_ Mailgun domain, API key, region                           | From your Mailgun dashboard: region is `us` or `eu`                                                            |
| _(if smtp)_ SMTP host, port, username, password                          | From your mail provider                                                                                        |
| Sender email address                                                     | The "from" address of password-reset and invite emails                                                         |
| Email for the initial super admin account                                | This becomes your first login                                                                                  |
| S3 endpoint, region, bucket, access/secret key                           | The five values from "Preparing Object Storage" in section 2                                                   |
| Database                                                                 | `managed` (default) for your external Postgres, or `bundled` for pilots and evaluation                         |
| _(if managed)_ host, port, name, admin user                              | From your provider: see "Preparing a managed database" in section 2                                            |
| _(if managed)_ CA certificate                                            | Path to the CA file you downloaded, or `system` when the certificate chains to a public CA                     |
| _(if managed)_ admin user's password                                     | Asked once while the database roles are set up (input hidden), never stored                                    |
| Redis                                                                    | `bundled` (default: the bundled Valkey, fine for production) or `managed` for your own Redis / Valkey          |
| _(if managed Redis)_ host, port, username, password, TLS, CA certificate | From your provider; the CA file is optional (blank for a public CA)                                            |
| Turn on monitoring? `[Y/n]`                                              | Enter for yes: metrics, logs, Grafana and alerts on this server (about 1.7 GB of memory). See [Monitoring](monitoring.md) |
| _(monitoring)_ Email for alerts                                          | Where alerts are emailed; Enter takes the super admin email                                                    |
| _(monitoring)_ Watchdog URL                                              | Optional: see "Watchdog" in [Monitoring](monitoring.md). Enter to skip                                         |
| _(monitoring, mailgun)_ Mailgun SMTP login                               | Grafana sends alert email over SMTP only: the SMTP login of your Mailgun domain, then its host, port and password. Enter skips: email alerts stay off |
| Host ports                                                               | Press Enter to accept the defaults shown, or enter a different port if one conflicts (see "Ports" below)        |

With `MAIL_PROVIDER=smtp`, alert email reuses the install's SMTP settings and
asks nothing more.

Secret values (license key, API keys, passwords, S3 secret key) aren't shown
on screen as you type them.

### Ports

Each service listens on a host port on `BIND_ADDRESS` (`127.0.0.1` by
default): reachable from the server itself (your reverse proxy), never
directly from the internet. Press Enter during the prompts to accept a
default, or override any of them (via the prompt, or the matching flag) if it
conflicts with something already running on your server.

| Service     | Default | Flag                |
| ----------- | ------: | ------------------- |
| API         |    8000 | `--api-port=`       |
| Connector   |    8001 | `--connector-port=` |
| Webhooks    |    8002 | `--webhooks-port=`  |
| Frontend    |    3000 | `--frontend-port=`  |
| Super admin |    3001 | `--superadmin-port=` |
| Grafana     |    3002 | `--grafana-port=`   |

Ports 8003, 8004 and 8005 are taken too: the `webhooks` service also answers
on them, so a reverse proxy set up for 1.7 keeps working (section 6). They
are settings in `.env` with no flag: `ADAPTER_VOISO_PORT`,
`ADAPTER_SMS_RETAIL_PORT` and `ADAPTER_INTERCOM_PORT`. Every port must be
unique; `install.sh` checks this and refuses to continue if two collide.

The installer starts one copy of each service, so each key holds one port.
`API_PORT`, `CONNECTOR_PORT`, `WEBHOOKS_PORT` and the three old webhook
ports also take a **range** (`API_PORT=8100-8101`): one port per copy of the
service, for when it runs more than one copy (next section). A range holds
exactly as many ports as the service has copies: a port of it with no copy
behind it stays free, and any local user of the server could bind it and
answer a share of your requests. The ports of a range are free ports no other
key uses. `FRONTEND_PORT`, `SUPERADMIN_PORT`
and `GRAFANA_PORT` always hold one port.

### Running more than one copy

Each app service (`api`, `connector`, `webhooks`, `worker`, `import`,
`whatsapp`) can run several copies on the server, set with a key in `.env`:
`API_COPIES`, `CONNECTOR_COPIES`, `WEBHOOKS_COPIES`, `WORKER_COPIES`,
`IMPORT_COPIES`, `WHATSAPP_COPIES` (1 to 20; 1 when the key isn't there).

**What it helps with:**

- load: more requests, jobs, imports or WhatsApp numbers than one copy
  handles;
- one process crashing: the other copies keep working while Docker restarts
  it, and your reverse proxy sends requests to the copies that answer.

**What it doesn't help with:**

- the server itself: all copies run on the same server, so a dead server
  stops them all ("Dead server" below);
- updates: an update restarts all copies of a service together, a few
  seconds of downtime as with one copy.

**What each copy costs:** its memory limit ([Sizing](sizing.md#memory-limits):
limit × copies) and its database pool (section 2, "Connection budget":
copies × pool). Check both before you raise a count.

**Steps.** In the install directory:

1. Set the copies in `.env` and give each HTTP service with more than one
   copy a range of exactly that many ports. With more than one copy of
   `webhooks`, the three old webhook ports need a range too. For example, two
   copies of `api`, `webhooks` and `worker`:

   ```bash
   API_COPIES=2
   API_PORT=8100-8101
   WEBHOOKS_COPIES=2
   WEBHOOKS_PORT=8120-8121
   ADAPTER_VOISO_PORT=8140-8141
   ADAPTER_SMS_RETAIL_PORT=8142-8143
   ADAPTER_INTERCOM_PORT=8144-8145
   WORKER_COPIES=2
   ```

   **A proxy still pointing at the 1.7 webhook ports (8002-8005) must move
   first.** This example no longer publishes those ports, so such a proxy
   gets "connection refused" for every webhook URL. Before `WEBHOOKS_COPIES`
   goes above 1, switch the proxy to the rendered config
   (`./proxy/render-nginx.sh`, step 4) or to the new ranges.

2. Check the values:

   ```bash
   ./preflight.sh
   ```

   It fails on a count that isn't 1 to 20 (written without a leading zero), a
   range with more or fewer ports than copies and ranges that overlap, and
   says what to set. Fix every failed
   (❌) line under **Copies** and **Ports** before you go on. On an install
   from the offline bundle, run `./preflight.sh --offline`: without it the
   registry check fails. On a running install, the warnings that a port the
   CRM itself already holds is in use, and that containers were found, are
   expected.

3. Start the copies, then see that each one is up (`healthy`):

   ```bash
   docker compose -f docker-compose.on-premise.yml up -d
   docker compose -f docker-compose.on-premise.yml ps
   ```

4. If a port of `api`, `connector` or `webhooks` changed, render the proxy
   config again and run the three steps after it (section 6, "nginx"):

   ```bash
   ./proxy/render-nginx.sh
   ```

   Run it with the same options as last time (`--tenant-domain`,
   `--redirect-from` and the rest): use the command line it printed on its
   previous run. Options aren't remembered, and a host you don't pass again
   is dropped from the config (section 6, "Re-running the script").

   The rendered config sends requests to every port of a range. With your own
   proxy, list every port of the range there: `proxy/Caddyfile.example` and
   `proxy/traefik.example.yml` show how. A proxy set up for 1.7 that still
   points at one of the old webhook ports stops reaching webhooks once that
   port is no longer published.

To go back to one copy, set the count to 1 (or remove the key), and the
range back to one port if you like, then repeat steps 2–4.

`./update.sh` keeps your copies. It checks the counts, the width of each range
and overlaps (the same rules as `./preflight.sh`) before it changes anything,
and an update counts as healthy only when every copy of
every service is. `./update.sh --rollback` does not: it puts back the `.env`
from before the update, so copies and ranges you set since go back to their
old values (see [Rolling back](#rolling-back)).

**WhatsApp numbers.** One `whatsapp` copy holds up to
`WHATSAPP_MAX_ACCOUNTS` numbers (100 by default; 100 is an estimate for its
1 GB memory limit, not a measurement). With `WHATSAPP_COPIES` above 1 the
copies share the numbers and take over a stopped copy's numbers as far as
they have places: how many copies you need for that is in
[Sizing](sizing.md#whatsapp-numbers).

### Providers in your own network

By default a channel can't use an address in your private network (10/8,
172.16/12, 192.168/16). For a provider that runs there:

- `ALLOW_PRIVATE_CHANNEL_URLS=true` in `.env` lets SMTP, Custom HTTP
  providers, bridges and call recordings use addresses in your private
  network. It is `false` after an install. With `true`, a project admin can
  point a channel at **any** address in that network: set it only if you
  trust your project admins with that. The CRM's own Docker networks and the
  host's gateway address are inside those ranges too, so an SMTP channel
  (any port) can reach the CRM's database, cache, ops ports and Grafana, and
  an https channel on 443 can reach the host's nginx.
- `ALLOW_PRIVATE_WEBHOOK_URLS` is only for the platform webhook. It stays as
  it is (`true` by default).
- Loopback (`127.0.0.1`, `localhost`) and link-local addresses are always
  blocked, so a provider on the same server needs the server's network
  address. Everything except SMTP must be `https` on port 443, with a
  certificate the CRM trusts.

After changing either key, run
`docker compose -f docker-compose.on-premise.yml up -d`.

**A certificate from your own CA.** If the provider's certificate comes from
your company's own certificate authority, give the CRM that CA's file (PEM).
Several CAs go into one file. In the install directory:

```bash
cp /root/your-ca.pem certs/private-ca.crt
chmod 644 certs/private-ca.crt
```

(`/root/your-ca.pem` stands for wherever your CA file is.) Then set
`SSL_CERT_FILE=certs/private-ca.crt` in `.env` and start again:

```bash
docker compose -f docker-compose.on-premise.yml up -d
```

The public CAs stay trusted. `DB_CA_CERT` and `REDIS_CA_CERT` are separate
and don't change. A wrong path or file gives **no error at start**: the CRM
then just doesn't trust your CA. Send a test message through the channel
afterwards; a certificate error there means the file or the path is wrong.

### What the installer does

1. Runs `./preflight.sh` with the values you passed, and stops before
   changing anything if something critical is wrong
2. Generates every internal secret (database role passwords, signing keys,
   encryption keys, the Grafana admin password)
3. Writes `.env`, readable only by your user, and copies the CA certificate
   files into `certs/`
4. Pulls the Docker images (or loads them from the offline bundle)
5. Sets up the database roles (see "Database access" in section 7). On an
   external database, this is where it asks for the admin user's password
6. Runs the checks (`player-pulse doctor`) on the settings, the database,
   Valkey, the storage and the keys, before any migration. A problem stops
   the install here. Warnings are expected on a new database (no schema yet,
   no keys stored yet) and it goes on
7. Runs the database migrations, as a step of their own, and creates the
   super admin
8. Sets `TRUSTED_PROXIES` for you (section 6), then starts every service and
   waits until every service reports healthy (up to 5 minutes)
9. Checks that every service reports in on this version (`player-pulse
   verify`), and runs the doctor once more on every area: the summary says
   whether it passed
10. Moves the initial super admin password out of `.env` into the file
    `initial-admin-password`, readable only by you (section 5)
11. Asks you to **copy `.env` off this server** and to type `copied` once
    it's done (section 5)
12. Records the bundle version in `.bundle_version`, and prints your login,
    the ports, the nightly backup (bundled database) and the next steps

If it fails partway through, **don't re-run it from scratch**: your secrets
are already generated and saved. Run `./install.sh --resume` instead, which
picks up where it left off without regenerating anything.

The checks print one line per check with a code, such as `PP-DB-003`: what
each code means and what to do is in [Check codes](checks.md). When a check
gives a warning where the installer can ask (a dead-server install, below),
it shows the report and asks "Continue? [Y/n]": the warnings don't stop the
CRM from working, but read them first. `--non-interactive` goes on.

### Flags

Every prompt has a flag. Pass the values as flags and the script won't ask
for them. The full reference (also shown by `./install.sh --help`):

```
Usage: ./install.sh [flags]

Runs interactively by default, prompting for anything not passed as a flag.
Pass all required flags plus --non-interactive --env-copied to run without questions.

  --domain=...                   Domain for the main CRM (staff; may be VPN-only)
  --super-admin-domain=...       Domain for the super admin panel and Grafana (internal only)
  --integrations-domain=...      Domain for integrations: the Connector API and provider
                                 webhooks (public, or allow-listed)
  --license=...                  License key (provided at contract signing)

  --mail-provider=mailgun|smtp   Which mail provider to use

  --mailgun-domain=...           Mailgun domain
  --mailgun-api-key=...          Mailgun API key
  --mailgun-region=us|eu         Mailgun account region — check your Mailgun dashboard

  --smtp-host=...                SMTP server host
  --smtp-port=...                SMTP server port (defaults to 587 if left blank interactively)
  --smtp-username=...            SMTP username
  --smtp-password=...            SMTP password

  --mail-sender=...              Sender email, e.g. "Your Company <noreply@yourcompany.com>"
  --cors-origins=...             Optional, derived from the CRM and super admin domains if omitted
  --super-admin-email=...        Email for the initial super admin account

  --s3-endpoint=...              S3 API endpoint without the bucket, e.g. https://fra1.digitaloceanspaces.com
  --s3-region=...                S3 region, e.g. fra1 (Spaces), eu-central-1 (AWS), auto (R2)
  --s3-bucket=...                S3 bucket name (create it first, keep it private)
  --s3-access-key=...            S3 access key for that bucket
  --s3-secret-key=...            S3 secret key for that bucket

  --database=managed|bundled     Your managed Postgres 17+ (default), or the bundled
                                 container for pilots and evaluation
  --db-host=...                  Managed: database host
  --db-port=...                  Managed: database port
  --db-name=...                  Database name (defaults to player_pulse). Managed: create
                                 it first as the admin user below
  --db-admin-user=...            Managed: the provider's admin user that created the database
                                 (doadmin, postgres, ...). Its password is asked once, or read
                                 from PGPASSWORD, and never stored
  --db-ca-cert=...               Managed: path to the provider's CA certificate file, or
                                 "system" when its certificate chains to a public CA

  --redis=bundled|managed        The bundled Valkey (default), or your own Redis / Valkey
  --redis-host=...               Your own: Redis / Valkey host
  --redis-port=...               Your own: Redis / Valkey port
  --redis-username=...           Your own: username, if your provider uses one
  --redis-password=...           Your own: password
  --redis-tls=true|false         Your own: connect over TLS (defaults to true)
  --redis-ca-cert=...            Your own, with TLS: path to the provider's CA certificate
                                 file; leave out when its certificate chains to a public CA

  --monitoring=yes|no            Metrics, logs, Grafana and alerts (defaults to yes)
  --alert-email=...              Where alerts are emailed (defaults to the super admin email)
  --watchdog-url=...             Optional: an external URL Grafana pings while alerting works
  --alert-smtp-host=...          MAIL_PROVIDER=mailgun with monitoring: the Mailgun SMTP host
                                 (defaults to smtp.mailgun.org)
  --alert-smtp-port=...          ... its port (defaults to 587)
  --alert-smtp-user=...          ... the Mailgun SMTP login of your domain
  --alert-smtp-password=...      ... its password
  --alert-smtp=skip              No alert email: alerts show only in Grafana

  --api-port=...                 Host port for the API (defaults to 8000)
  --connector-port=...           Host port for the connector (defaults to 8001)
  --webhooks-port=...            Host port for the webhooks service (defaults to 8002)
  --frontend-port=...            Host port for the CRM frontend (defaults to 3000)
  --superadmin-port=...          Host port for the super admin panel (defaults to 3001)
  --grafana-port=...             Host port for Grafana (defaults to 3002)
  --registry=...                 Optional: your own registry mirror that holds the same
                                 repositories and tags (defaults to ghcr.io/moai-team-llc)

  --offline=<file>               Install from the offline bundle (player-pulse-<version>-offline.tar):
                                 its images are loaded instead of pulled
  --existing-env=<path>          Dead server: set up this new server from the saved .env of the
                                 old one. No prompts, and no secret is generated or changed.
                                 External Postgres: the data stays there. Bundled database:
                                 add --restore-dump
  --restore-dump=<file>          Dead server on the bundled database, with --existing-env (or
                                 --resume of such an install): the latest dump you kept (a
                                 backups/pre-update-*.dump or a nightly dump), restored by
                                 ./restore.sh. A failed restore is retried with
                                 ./restore.sh --dump <file>, not --resume
  --secrets-file=<path>          Read the secret values from this file (mode 0600, KEY=value lines)
                                 instead of their flags, which every user on the server can see
                                 in the process list. Keys: LICENSE_KEY, MAILGUN_API_KEY,
                                 SMTP_PASSWORD, S3_SECRET_KEY, REDIS_PASSWORD, ALERT_SMTP_PASSWORD
  --env-copied                   Confirms that .env is copied off this server (for runs
                                 without questions)
  --non-interactive              Never ask; a missing value stops the install
  --resume                       Reuse an existing .env instead of generating a new one
                                 (use this to retry after a failed first-time install)

  --help, -h                     Show this message and exit
```

`--registry` is for a registry mirror of your own: see
[Distribution](distribution.md#images-and-registry-mirrors).

`--mail-sender` may carry a display name (`"Your Company <noreply@yourcompany.com>"`).
Grafana's alert email accepts only a bare address, so the installer writes the
part inside `<...>` to `ALERT_SMTP_FROM` in `.env` and Grafana uses that.

Example, fully non-interactive. The secrets go in a file that only you can read,
not on the command line (a flag value shows in `ps` to every user on the
server while the installer runs, and stays in your shell history and CI logs):

```bash
(umask 077; cat > ./install-secrets) <<'EOF'
LICENSE_KEY=<your-license>
SMTP_PASSWORD=...
S3_SECRET_KEY=...
EOF
./install.sh --non-interactive --env-copied --secrets-file=./install-secrets \
  --domain=crm.yourcompany.com --integrations-domain=int.yourcompany.com \
  --super-admin-domain=admin.yourcompany.com \
  --mail-provider=smtp --smtp-host=... --smtp-port=587 \
  --smtp-username=... --mail-sender="Your Company <noreply@yourcompany.com>" \
  --super-admin-email=you@yourcompany.com \
  --s3-endpoint=https://fra1.digitaloceanspaces.com --s3-region=fra1 --s3-bucket=player-pulse-files \
  --s3-access-key=... \
  --database=managed --db-host=... --db-port=25060 --db-name=player_pulse \
  --db-admin-user=doadmin --db-ca-cert=./ca-certificate.crt --redis=bundled \
  --monitoring=yes --alert-email=ops@yourcompany.com
```

In a run without questions (`--non-interactive`, or no terminal), prompts
take their default or stay empty, and a missing required value stops the
install before anything changes. `--env-copied` is required there, because
the installer can't ask you to confirm the `.env` copy: copy `.env` off the
server right after the install (section 5).

The external database's admin password is still needed while the roles are
set up. For a run with no prompts at all, put it into `PGPASSWORD` first,
without it showing on screen or in your history:

```bash
read -rs PGPASSWORD && export PGPASSWORD
```

The secret flags (`--license`, `--smtp-password`, `--mailgun-api-key`,
`--s3-secret-key`, `--redis-password`, `--alert-smtp-password`) work, but their
values are visible in `ps` to every local user while the installer runs and end
up in your shell history. Use `--secrets-file`, which takes the same values from
a file (mode 0600, one `KEY=value` per line), or leave them out of an
interactive run and type them at the prompts. Delete the secrets file once the
install has finished.

### Offline install

"Offline" means the server can't reach GitHub, ghcr.io or Docker Hub. Your
own providers (database, S3, mail, the game platform, WhatsApp) must still be
reachable.

On a machine with internet, download the offline bundle of the version and
its checksum file from the release page, check it, and copy both to the
server:

```bash
VERSION=1.8.0
curl -fLO "https://github.com/Moai-Team-LLC/player-pulse-on-premise/releases/download/v${VERSION}/player-pulse-${VERSION}-offline.tar"
curl -fLO "https://github.com/Moai-Team-LLC/player-pulse-on-premise/releases/download/v${VERSION}/SHA256SUMS-offline"
sha256sum -c SHA256SUMS-offline
```

The offline bundle holds the release archive, every image of every profile
(`images.tar`) and a `SHA256SUMS` for both. On the server, take the archive
out of it, extract it, and install with `--offline`:

```bash
VERSION=1.8.0
cd /root
tar -xf "player-pulse-${VERSION}-offline.tar" "player-pulse-${VERSION}.tar.gz"
sudo mkdir -p /opt/player-pulse && sudo chown "$USER" /opt/player-pulse
tar -xzf "player-pulse-${VERSION}.tar.gz" --strip-components=1 -C /opt/player-pulse
cd /opt/player-pulse
./install.sh --offline="/root/player-pulse-${VERSION}-offline.tar"
```

(`/root` stands for wherever you copied the offline bundle.)

The installer checks every checksum in the bundle and that it is the bundle
of its own version, then loads the images instead of pulling them. It also
writes `RELEASE_CHECK_URL=` (empty) into `.env`: the CRM's daily check for
new releases stays off ([Distribution](distribution.md#offline-installs-and-updates)),
and an empty `RELEASE_CHECK_URL` is how `install.sh --resume` knows the
install is offline. To retry a failed offline install,
run `./install.sh --resume` (the images already loaded are used), or
`./install.sh --resume --offline=<file>` to load them again.

More on offline installs and updates: [Distribution](distribution.md#offline-installs-and-updates).

### Dead server: a new server for an existing install

When the server is lost, set up a new server with the `.env` you saved
(section 5). No prompt, and no secret is generated or changed. Two cases:

- **External Postgres** (`DB_HOST` set in the saved `.env`): the database and
  the S3 files are the existing ones; the steps below.
- **Bundled database:** its data was on the lost disk. The new server is set
  up from the saved `.env` and the latest dump (a nightly dump from your
  bucket, or a pre-update dump you kept), restored by `./restore.sh`. Add
  `--restore-dump=<dump>` to the command in step 3. The full steps:
  [Dead server (bundled database)](backups.md#dead-server-bundled-database).

1. Prepare the new server as in sections 2 and 3, with the **same version**
   the old server ran. To move to a newer version, install that same version
   first, then run `./update.sh <version>`: the update takes a restore point
   or asks for your point-in-time recovery, and this installer doesn't. (It
   refuses a bundle whose database migrations need the app stopped on a
   database that hasn't had them yet.) Allow the new server's IP in the
   database's and Redis provider's firewall.
2. Copy the saved `.env` to the new server (for example to `/root/saved.env`,
   readable only by you), and the CA certificate files it names into
   `certs/` of the extracted folder:

   ```bash
   mkdir -p certs && cp /root/saved-certs/db-ca.crt certs/ && chmod 644 certs/db-ca.crt
   ```

3. Run the installer with the saved file:

   ```bash
   ./install.sh --existing-env=/root/saved.env
   ```

   Add `--offline=<file>` for a server without internet.

The installer checks the saved file first: it must come from a server that
ran 1.8.0 or newer, and a saved file without `DB_HOST` (the bundled
database) needs `--restore-dump`. On an external database it reads the
database's state (`player-pulse migrate status`) and changes nothing when the
database has no schema, a migration stopped halfway, or the database is
newer than this bundle. It runs the doctor before it starts anything; on
warnings it shows them and asks whether to continue. It sets
`TRUSTED_PROXIES` and `DOCKER_ROOT_DIR` to this server's values when they
were the old server's, and prints what it changed. Then point DNS (or your
reverse proxy) at the new server, and set up the reverse proxy as in
section 6.

A server you can bring back from a snapshot of its disk needs none of this:
see [Backups and restore](backups.md).

### When the installer is done

It ends with the next steps:

1. the reverse proxy and certificates (section 6);
2. a firewall (section 7);
3. creating your tenant in the super admin panel. For a single-tenant
   install, set the tenant's domain to the CRM hostname (`BASE_DOMAIN`), and
   no further DNS or proxy work is needed for it (section 9).

---

## 5. Critical Post-Install Steps

The installer prints these at the end. Don't skip them.

### Keep a copy of `.env` off the server

`.env` holds every secret of your installation, including `PII_MASTER_KEY`,
which encrypts all player personal data, and the key that encrypts the
integration credentials stored per project. **If `.env` is lost, that data
can't be recovered: not by you, not by us.** Database backups don't contain
it.

That's why the installer stops at the end and asks you to copy `.env` off
this server (a password manager, a secrets vault, anywhere durable and
private), and to type `copied` once it's done. Keep the copy apart from your
database backups. It's what you need to set up a new server if this one is
lost (section 4, "Dead server").

### Change the initial super admin password

The installer prints the super admin's email, but not the password. The
password is in the file `initial-admin-password` in the install directory,
readable only by you:

```bash
sudo cat initial-admin-password
```

Log in with it (section 8), change the password immediately, then delete the
file:

```bash
rm initial-admin-password
```

Until you do, `update.sh` reminds you of the file after every update.

The installer has already emptied `BOOTSTRAP_SUPER_ADMIN_PASSWORD=` in
`.env`. Keep that line, empty: if it's removed completely, `update.sh` treats
it as a new setting and writes a fresh random value back.

### Backups

On an external database, make sure automated backups and point-in-time
recovery are on in your provider's console. On the bundled database, the
nightly backup uploads a dump to your S3 bucket every night (on by default):
check its log the day after the install, as the installer's summary shows.
What a full backup is, and how to restore: [Backups and restore](backups.md).

---

## 6. Setting Up Your Reverse Proxy

The reverse proxy is **yours**: Player Pulse doesn't run one for you. Without
it, your hostnames don't reach the containers, and you don't have HTTPS. The
bundle ships an nginx config for the three hostnames, tested in our CI, and
examples for Caddy and Traefik.

### nginx

`./proxy/render-nginx.sh` writes the config from `.env` (hostnames, ports,
`BIND_ADDRESS`, whether monitoring is on) into
`proxy/player-pulse.nginx.conf`:

```bash
./proxy/render-nginx.sh
```

It prints the next steps. Run them on the nginx host, one right after
another:

```bash
sudo cp proxy/player-pulse.nginx.conf /etc/nginx/conf.d/player-pulse.conf
sudo nginx -t && sudo systemctl reload nginx
sudo certbot --nginx --redirect --keep-until-expiring -d crm.yourcompany.com -d int.yourcompany.com -d admin.yourcompany.com
```

[certbot](https://certbot.eff.org/) gets a certificate for all three
hostnames, and `--redirect` sends every plain-HTTP request to HTTPS. Use the
exact `certbot` line the script printed: it names your hostnames.

What the config routes:

| Hostname     | Path          | Goes to                                                   |
| ------------ | ------------- | --------------------------------------------------------- |
| CRM          | `/`           | the CRM frontend                                          |
| CRM          | `/api/v1`     | the API (`/api/v1/ws`, the realtime websocket, included)  |
| CRM          | `/webhooks/`  | the webhooks service: old webhook URLs, see below         |
| integrations | `/webhooks/`  | the webhooks service                                      |
| integrations | `/`           | the Connector API                                         |
| admin        | `/`           | the super admin panel                                     |
| admin        | `/api/v1`     | the API                                                   |
| admin        | `/grafana/`   | Grafana (only when monitoring is on)                      |

While the Connector API or the webhooks service is down (during an update
that stops the CRM, for example), the integrations hostname answers `503`
with `Retry-After: 120`, so your game platform and the providers retry.

**Re-running the script.** Run it again after changing hostnames, ports or
copies (`<ROLE>_COPIES`, section 4) in `.env`, or after turning monitoring
on or off, then repeat the three steps above. With a port range, the config
sends requests to every port of it; a request that can't reach one copy
goes to the next. Two things to know:

- Copying the new file over drops the HTTPS lines certbot added; the
  `certbot` step puts them back. Run the three steps together.
- Options such as `--tenant-domain` are not remembered: a host you don't pass
  again is dropped from the config. The script prints the command line to
  keep for the next run.

**The admin hostname is internal only.** It serves the super admin panel and
Grafana. Allow only your office or VPN ranges in its `server` block (the
rendered file has the lines, commented out):

```nginx
    allow 10.0.0.0/8;
    deny all;
```

**This restricts the admin panel, not the super admin API.** The allow-list
guards only the admin hostname. The CRM hostname (`BASE_DOMAIN`) proxies the
whole `/api/v1`, and in this version a super admin can still sign in and use
the API through it when no tenant has that domain (a multi-tenant install, or
a fresh one before the first tenant's domain is `BASE_DOMAIN`). A new login
location still needs the emailed step-up code, but the network restriction
doesn't apply. If the CRM hostname is reachable from places the admin
hostname isn't, treat the super admin password and the step-up mailbox as
exposed to them, and use a strong, unique password. A later release will
refuse super admin sign-in and tokens on any hostname but
`SUPER_ADMIN_DOMAIN`.

Once HTTPS works, you can also uncomment the `Strict-Transport-Security`
line in each `server` block.

**Writing your own nginx config.** Start from the rendered file. If you
write a `location` by hand, give it all five `proxy_set_header` lines of the
shipped config. nginx doesn't inherit them into a `location` that sets any of
its own, and missing `Host` breaks tenant routing in a way that looks like a
random 404. Missing `X-Forwarded-Host $host` lets a client-sent header through,
which can get a request past the admin hostname's allow-list.

```nginx
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
        proxy_set_header X-Forwarded-Host $host;
```

Use `127.0.0.1` in `proxy_pass`, not `localhost`: `localhost` can resolve to
the IPv6 address `::1` first, where nothing is listening.

**Websockets through your own proxy.** The server pings every 25 seconds. A
proxy in front of `/api/v1/ws` needs read and send timeouts of at least
75 seconds (nginx: `proxy_read_timeout 75s; proxy_send_timeout 75s;`) and the
`Upgrade` / `Connection` headers, as in the shipped config. With the default
60 seconds, the realtime connection drops every minute.

### Caddy and Traefik

`proxy/Caddyfile.example` and `proxy/traefik.example.yml` route the same
paths. They're examples: replace the hostnames and ports with yours from
`.env`. We test only the nginx config.

The Caddy example answers the retryable `503` with `Retry-After: 120` on
`/webhooks/` of both the integrations and the CRM hostname, as nginx does.
The Traefik example answers `502` instead (see the comment at the top of the
file): use nginx or Caddy if your platform needs the `503`.

### Old webhook URLs

Before 1.8.0, provider webhooks went to `/webhooks/<type>` on the CRM
hostname, each to its own adapter port. From 1.8.0, the integrations hostname
serves them, and the webhook URLs the CRM shows in the integration settings
use it.

The old URLs keep working **until the first release after 2027-12-31**:

- the rendered nginx config also routes `/webhooks/` on the CRM hostname;
- the `webhooks` service also answers on the old ports 8003, 8004 and 8005,
  and an update from 1.7 sets `WEBHOOKS_PORT` to the old Mailgun port, so a
  1.7 nginx config keeps working unchanged after the update.

Before then, move your providers to the integrations hostname:

1. Set `INTEGRATIONS_DOMAIN` in `.env` (an update from 1.7 leaves it empty)
   and point its DNS at the server. If you had a hostname for the Connector
   API, you can use that one: the Connector API keeps its address.
2. Start the services again, so the CRM shows the new webhook URLs:

   ```bash
   docker compose -f docker-compose.on-premise.yml up -d
   ```

3. Render and install the nginx config: the first time on an install
   updated from 1.7, follow
   [First rendered config on an install updated from 1.7](#first-rendered-config-on-an-install-updated-from-17)
   below.
4. In each provider's dashboard, change the webhook URL to the one the CRM
   now shows: the same path, on the integrations hostname. If the
   integrations hostname is new, also give your game platform the new
   Connector API address.

### First rendered config on an install updated from 1.7

On 1.7 you wrote the nginx config yourself. The first time you replace it
with the rendered one:

1. Set `INTEGRATIONS_DOMAIN` in `.env` and point its DNS at the server, as
   in step 1 of [Old webhook URLs](#old-webhook-urls). An update from 1.7
   leaves it empty, and `render-nginx.sh` refuses to run while it is. Then
   start the services again
   (`docker compose -f docker-compose.on-premise.yml up -d`).
2. Render the config with **every tenant domain your old config served**.
   Before 1.8.0 each tenant is on a domain of its own (section 9). Pass
   `--tenant-domain=` for a tenant that keeps its domain, or
   `--redirect-from=` for one you're moving onto the CRM hostname
   (section 9, "Moving a single-tenant install onto the main domain"). A
   domain you leave out is not served, and that tenant's staff can't sign in.

   ```bash
   ./proxy/render-nginx.sh --tenant-domain=royal.yourcompany.com
   ```

3. Take the old site file out of nginx, keeping a copy. Otherwise nginx sees
   the CRM, admin and Connector hostnames twice: it warns about a
   "conflicting server name", serves only the first block, and certbot may
   edit the wrong one. nginx keeps serving the old config until the reload
   in the next step.

   ```bash
   sudo mv /etc/nginx/conf.d/<your old file>.conf /root/player-pulse-1.7.nginx.conf.bak
   ```

   (If it's a link in `sites-enabled/`, remove the link instead.)
4. Run the three steps of [nginx](#nginx) above, `certbot` included: the
   line the script printed names every hostname, the tenant domains too.

### `TRUSTED_PROXIES`

`TRUSTED_PROXIES` tells the app which address your reverse proxy connects
from, so login checks, rate limits and audit logs see your users' real IPs
instead of the proxy's.

**`install.sh` sets it for you**, to the Docker network's gateway address
(something like `172.18.0.1/32`). A reverse proxy on the same server reaches
the containers through that gateway, so this is the right value: you don't
need to do anything.

`127.0.0.1` does **not** work here, even though nginx connects to
`127.0.0.1:<port>`: inside the containers, those connections arrive from the
gateway address, not from `127.0.0.1`.

To check the value, or to set it by hand:

```bash
docker inspect -f '{{range .NetworkSettings.Networks}}{{.Gateway}}{{end}}' \
  "$(docker compose -f docker-compose.on-premise.yml ps -q frontend)"
```

Put that address into `.env` as `TRUSTED_PROXIES=<the-gateway-ip>/32`, then:

```bash
docker compose -f docker-compose.on-premise.yml up -d --force-recreate
```

### Reverse proxy on another machine

If your reverse proxy or load balancer runs on a different machine:

1. Set `BIND_ADDRESS` in `.env` to **this** server's private IP (e.g.
   `10.0.0.5`), never `0.0.0.0`.
2. Set `TRUSTED_PROXIES` to the reverse proxy machine's IP, e.g.
   `10.0.0.2/32`.
3. Make sure only the reverse proxy can reach the app ports on that address,
   by a private network or by a cloud firewall rule. Docker opens published
   ports past `ufw`/`firewalld` rules on the server itself (section 7), so a
   host firewall alone does **not** protect them.
4. Run `docker compose -f docker-compose.on-premise.yml up -d --force-recreate`.
5. Run `./proxy/render-nginx.sh` again: it then sends the traffic to
   `BIND_ADDRESS` instead of `127.0.0.1`. Copy the file to the proxy machine.

---

## 7. Firewall and Server Hardening

From the internet, the server needs to accept only **SSH (22), HTTP (80) and
HTTPS (443)**. The app ports already listen only on `BIND_ADDRESS`
(`127.0.0.1` by default), so they're not reachable from outside even without
a firewall: that includes the old webhook ports 8003–8005 and Grafana's port
(`GRAFANA_PORT`, 3002 by default), which you reach through the admin
hostname. A firewall also covers anything else that ends up running on the
server.

With `ufw` (Ubuntu/Debian):

```bash
sudo ufw default deny incoming
sudo ufw default allow outgoing
sudo ufw allow OpenSSH
sudo ufw allow 80/tcp
sudo ufw allow 443/tcp
sudo ufw enable
sudo ufw status verbose
```

Allow SSH **before** running `ufw enable`, or you'll lock yourself out. If
your cloud provider offers a firewall (AWS security groups, DigitalOcean
Cloud Firewall, Hetzner Firewall, ...), set the same three rules there too.

**Docker and `ufw`:** ports Docker publishes skip `ufw`'s rules entirely.
That's why every service is bound to `BIND_ADDRESS` from `.env`: `127.0.0.1`
when your reverse proxy is on this server, or this server's private IP when
it's on another machine (section 6). Never set it to `0.0.0.0`: that
publishes the ports on every interface, and `update.sh` warns about it. If
you ever add a `ports:` entry of your own (in an override file, for example),
always prefix it with `127.0.0.1:`.

To check from **another** machine that only the expected ports are open
(replace the IP with your server's):

```bash
nc -zv -w3 <server-ip> 22 80 443        # should connect
nc -zv -w3 <server-ip> 3000-3002 8000-8005 5432 6379   # should all fail
```

"Connection refused" and "timed out" both mean closed. On macOS, add `-G 3`,
otherwise each closed port can take over a minute to time out.

Also recommended:

- **SSH keys only.** Once your key works, set `PasswordAuthentication no` in
  `/etc/ssh/sshd_config` and run `sudo systemctl reload ssh`.
- **Automatic security updates.** On Ubuntu/Debian:
  `sudo apt install unattended-upgrades && sudo dpkg-reconfigure -plow unattended-upgrades`.
- **Keep `.env` private.** `install.sh` creates it readable only by your
  user: don't loosen that, and don't copy it anywhere world-readable.

The app services run as a non-root user on a read-only file system, with no
Linux capabilities. Every container has a memory limit ([Sizing](sizing.md)),
and its logs rotate at 50 MB × 5 files.

Every service except these seven runs on a read-only file system: `frontend`
and `superadmin` (nginx writes its cache and pid file), `postgres`, `valkey`,
`victoriametrics`, `victorialogs` and `grafana` (they write their data). The
CI lint check in `.github/workflows/lint.yml` fails if any other service loses
`read_only` or its memory limit.

### Database access

The application never connects to Postgres as the database superuser or as
your provider's admin user. `install.sh` creates separate roles with
`postgres/roles.sql`, and `update.sh` keeps them up to date:

| Role                                    | Can                                                                                | Used by                                                                                         |
| --------------------------------------- | ---------------------------------------------------------------------------------- | ----------------------------------------------------------------------------------------------- |
| `DB_ADMIN_USER` (external database)     | your provider's admin user: creates and updates the roles below                    | `postgres/apply-roles.sh`, when `install.sh` / `update.sh` run it; its password is never stored |
| `DB_USER` (bundled database, superuser) | everything, but only from inside the `postgres` container, never over the network  | you, for admin work                                                                             |
| `pp_owner`                              | owns the application's tables                                                      | the `migrate` step                                                                              |
| `pp_app`                                | read and write data; can't drop or change tables                                   | the app services                                                                                |
| `pp_whatsapp`                           | its own `whatsapp` schema only                                                     | the `whatsapp` service                                                                          |
| `pp_monitor`                            | read server statistics (`pg_monitor`, where it can be granted); no access to data  | `postgres_exporter` (monitoring profile)                                                        |

So an SQL injection in the application can't be used to read the database's
password hashes, run commands on the server or drop tables. `roles.sql`
stops with an error if any `pp_*` role has `SUPERUSER`, `CREATEROLE`,
`CREATEDB`, `REPLICATION` or `BYPASSRLS`. The role passwords are sent to the
database only as SCRAM verifiers, computed by the app's own image, never as
plain text.

Each container also gets only the settings it reads from `.env`, not the whole
file: only `postgres` gets the superuser password, only `migrate` gets
`pp_owner`'s, and only `whatsapp` gets `pp_whatsapp`'s. The bundled database
and Valkey sit on a network with no route to the internet.

On an external database, open an SQL console with your provider's tools, or
with `psql` as the admin user from an address its firewall allows. On the
bundled database, open one as the superuser:

```bash
docker compose -f docker-compose.on-premise.yml exec postgres psql -U player_pulse -d player_pulse
```

(`DB_USER` and `DB_NAME` from `.env`, `player_pulse` by default.) The bundled
database publishes no port, so a database GUI on your computer can't reach
it, not even through an SSH tunnel. Use the console above.

To change one of the role passwords, edit it in `.env`, then run
`./postgres/apply-roles.sh docker-compose.on-premise.yml` (on an external
database it asks for the admin user's password) and
`docker compose -f docker-compose.on-premise.yml up -d`.

---

## 8. First Login

Go to your admin hostname (e.g. `https://admin.yourcompany.com`) and log in
with the email the installer printed and the password from
`initial-admin-password` (section 5).

**First login from any new location triggers a step-up verification code**
sent to your email: this is expected security behavior, not an error. Enter
the 6-digit code when prompted.

---

## 9. Creating Tenants and Users

Each "tenant" in Player Pulse is one company with its own isolated player
data; inside it, each brand is a project. An operator with several brands
gets one tenant with one project per brand, so one VIP team works across
brands. An agency gets a tenant of its own plus a tenant per casino.

### After a fresh install

A new install has no tenant. Create it in the super admin panel
(`https://<SUPER_ADMIN_DOMAIN>`):

1. Create the tenant: its name, its projects and settings, within your
   licence ("Licence" below).
2. **Single-tenant install:** set the tenant's domain to your CRM hostname
   (`BASE_DOMAIN`, e.g. `crm.yourcompany.com`). That's all: the rendered nginx
   config already serves it, so no tenant DNS record, certificate or proxy
   block is needed.
3. Invite the tenant's first Admin user by email. That person accepts the
   invite (link sent to their email), sets a password, and logs in at the
   tenant's domain. From there, they manage their own team, branding and
   everything else themselves.

### More tenants

Every further tenant needs its own subdomain (e.g.
`royal.yourcompany.com`), pointed at your server, and a certificate. Render
the nginx config with every tenant domain (keep the full command line for the
next run), then install it as in section 6:

```bash
./proxy/render-nginx.sh --tenant-domain=royal.yourcompany.com --tenant-domain=lucky.yourcompany.com
```

### Moving a single-tenant install onto the main domain

Installs set up before 1.8.0 have their tenant on a domain of its own.
`update.sh` never changes that: the tenant keeps its domain until you choose
to move it. To move it onto the CRM hostname:

1. In the super admin panel, open the tenant and set its custom domain to
   `BASE_DOMAIN`.
2. Right away, render the nginx config with a redirect from the old tenant
   domain (and `--tenant-domain=` for any other tenant that keeps its own
   domain), and install it with all three steps:

   ```bash
   ./proxy/render-nginx.sh --redirect-from=royal.yourcompany.com
   sudo cp proxy/player-pulse.nginx.conf /etc/nginx/conf.d/player-pulse.conf
   sudo nginx -t && sudo systemctl reload nginx
   ```

   If nginx still runs the config you wrote for 1.7, this is its first
   rendered config: do
   [First rendered config on an install updated from 1.7](#first-rendered-config-on-an-install-updated-from-17)
   instead, with the `--redirect-from=` above.
3. Run the `certbot` line the script printed, every time: the copy in step 2
   drops the HTTPS lines certbot added, and this line puts them back for
   every hostname and adds the old tenant domain. Until it runs, every
   hostname is on plain HTTP.
4. Tell your staff the new address. They sign in once more there: sign-ins
   belong to a hostname.

The old address stops opening the tenant at step 1, because the app finds a
tenant by its domain only. That's why steps 1 and 2 go together. The redirect
answers the old host with a `301` to `https://<BASE_DOMAIN>` with the same
path, so bookmarks keep working. Keep the old host's DNS record and
certificate for as long as the redirect is useful.

You (the installation owner) only do this once per tenant. Day-to-day
management is self-service for that tenant's own Admin.

### Licence

The licence key you gave the installer (`LICENSE_KEY`) is read on the first
start only, then kept in the database. From then on, the licence lives in
the super admin panel, page **License**: its state, expiry date, the tenants
it allows and the ones in use, and where the key came from. Editing
`LICENSE_KEY` in `.env` later changes nothing.

**To renew or replace it**, paste the new key on that page and click
**Save key**. It applies within a minute, with no restart.

**What happens as it expires:**

- **30 days before:** a banner in the super admin panel, and for the
  tenants' Admins, says when it expires.
- **Expired:** 14 days of grace. Everything works; a banner for everyone says
  when the grace period ends.
- **After the grace period** (restricted): outbound actions pause. Sending
  email, SMS, chat and WhatsApp messages, calls, bonus grants and dialer
  campaigns are refused; the CRM answers them with the error
  `license_restricted`. Viewing, notes, statuses, assignments and imports
  keep working. Nothing is deleted, and the CRM keeps running. Paste a new
  key and everything resumes within a minute.

The same holds with no valid key at all (missing, or not one of ours):
outbound actions pause until you enter one. With monitoring on, the alerts
`LicenceExpiresSoon`, `LicenceGrace` and `LicenceRestricted` tell you
([Monitoring](monitoring.md#licence)), and the doctor shows the state as
[PP-LIC-001](checks.md#pp-lic-001).

---

## 10. Updating

Install every new version on a staging install first, then on production in
your own change window. To hear about new versions: on
[GitHub](https://github.com/Moai-Team-LLC/player-pulse-on-premise), choose
**Watch → Custom → Releases**. Read a release's **Upgrade notes** before
updating.

To see whether a newer version exists (read-only):

```bash
./update.sh --check
```

To update:

```bash
./update.sh <version>
```

For example `./update.sh 1.8.0`. The first line it prints is the bundle
version of the script itself (`./update.sh --help` shows it too). The
installed version is in `.bundle_version`.

### What an update does

1. Checks Docker, `.env` and the version you asked for; nothing changes yet.
2. Downloads that version's release archive and `SHA256SUMS` from the release
   page, checks the checksum, and extracts it into `.update/<version>/`.
3. When the archive brings a newer `update.sh`, hands over to it, so every
   release's own update steps run. You don't need to get a new `update.sh`
   yourself.
4. Reads the release's `release.env`: the versions it updates from.
5. Checks free disk space.
6. Adds the release's new settings to `.env` (a copy is kept as
   `.env.pre-<version>`).
7. Pulls the new images while the old version keeps serving.
8. Runs the new version's checks (`player-pulse doctor`) against your
   settings and database, and reads from the new image which migrations are
   pending: the plan, live or stopped (below). A problem stops the update
   here, with the old version untouched.
9. Brings the database roles up to date.
10. Takes a **restore point** (below).
11. Runs the database migrations as a step of their own.
12. Switches to the new files and starts the new version.
13. Waits until every service reports healthy (up to 5 minutes), then checks
    that every service reports in on the new version (`player-pulse verify`).
14. Records the update, runs the release's one-time steps, and removes the
    images neither the new nor the previous version uses.

If anything fails up to step 10, the running version is untouched. Every
message says what happened, whether anything changed, and the command to run
next. A re-run of the same `./update.sh <version>` continues an update that
was interrupted.

**Run it inside `tmux` or `screen`.** A migration can take many minutes, and a
dropped SSH session would otherwise end the run in the middle of an update.
The script ignores a hang-up while the migration itself runs, but not at the
other steps. Everything a run prints is also written to
`.update/update-<UTC time>.log` (the last 10 are kept), and every failure
message names that file. Only one `update.sh` runs at a time: a second one is
refused while the first holds `.update/lock`, or while a migration container
is still running.

### Live and stopped updates

- **Live (most updates):** the migrations run while the CRM keeps serving;
  the switch to the new version is the only interruption.
- **Stopped:** a version can have migrations that need the CRM stopped, for
  example one that converts a big table. The new image declares them itself
  (`player-pulse migrate status` lists them), and `update.sh` reads them from
  there. When your update crosses one, the script says so, with the time
  estimate the image gives, and asks before it goes on. The migrations below
  the first stop migration run first, while the old version keeps serving;
  then it stops the CRM for the rest and starts the new version. Staff can't
  work meanwhile; your game platform and the providers get `503` with
  `Retry-After` through the shipped proxy config, and retry.

**Plan a window for a stopped update**, and read the release's Upgrade notes
first: they say whether it stops the CRM, and for how long.

The update to 1.8.0 is a stopped one. From 1.7.x its stopped part covers
migration 49 and everything after it: the transactions table conversion, the
new job queue tables, moving the events still waiting in the old queue to the
new one, and the smaller changes that follow. Rolling it back goes down to migration 48 first, with the CRM stopped
again.

**Warnings from the checks.** The new version's checks run in step 8. On
warnings only, an interactive run shows the report and asks "Continue the
update to <version>? [Y/n]"; `--yes` and runs without a terminal go on. The
warnings say what needs your attention, not that the update will fail: look
the codes up in [Check codes](checks.md). A problem stops the update before
anything changes.

### Restore point

Right before the migrations, `update.sh` makes sure there's a way back:

- **Bundled database:** it writes a dump to `backups/`
  (`pre-update-<from>-to-<to>-<time>.dump`, readable only by you). The two
  newest are kept. If you took your own snapshot of the server's disk (a very
  big database), type `own snapshot` at the question, or pass
  `--own-snapshot`, and it skips the dump.
- **External database:** it asks you to confirm that point-in-time recovery
  is on, or that you took a snapshot now. It then prints and saves the exact
  UTC time just before the migrations: the point-in-time recovery target.

How to restore either: [Backups and restore](backups.md).

### Options

- `--yes` answers yes to the questions: the restore point confirmation, the
  stopped-update question and `--rollback`'s question.
- `--non-interactive` never asks. Where an answer is needed, it stops before
  changing anything and prints which flag to pass or what to add. When a
  release changes the roles of an external database, it needs `PGPASSWORD`
  set (the `DB_ADMIN_USER` password), or it stops the same way.
- `--own-snapshot`: you took your own snapshot of the server's disk; no dump.
- `--env-copied`: confirms the `.env` copy (asked once, on installs from
  before 1.8.0).
- `--offline <file>`: update from the offline bundle (below).

`update.sh` needs Docker Engine 24 and Docker Compose 2.20 or newer, and says
so before changing anything.

**New configuration is handled automatically.** If a release adds something
new to `.env`, `update.sh` fills it in: a fresh secret or the default,
whichever applies. If a new setting needs a value only you can provide, it
prints which keys to add to `.env` and exits without restarting anything. Add
them, then re-run the same `./update.sh <version>` command.

### If the new version isn't healthy

The new version counts as healthy when every service reports healthy and
`player-pulse verify` finds every service running the new version on a
database at that version (codes `PP-VER-*` in [Check codes](checks.md)).

- **After a live update**, `update.sh` rolls back to the previous version by
  itself: the database stays as it is, the previous version runs on it, and
  nothing is lost.
- **After a stopped update**, it doesn't roll back by itself. It prints the
  two ways back, and you pick one:
  - `./update.sh --rollback`, which rolls the database changes back with their
    down steps and starts the previous version (the CRM stops again for about
    as long as the update did);
  - the restore point (see [Backups and restore](backups.md)).

### Rolling back

```bash
./update.sh --rollback
```

goes **one step back**: to the version that ran before your most recent
update. It asks first (`--yes` skips the question).

- **After a live update**, the database stays as it is, and the previous
  version runs on it. Nothing entered since the update is lost.
- **After a stopped update**, the declared migrations are rolled back first:
  the CRM stops again for about as long as the update took, and data in
  features new in that release is lost.

The rollback keeps the database settings of your current `.env` (`DB_HOST`,
`DB_PORT`, `DB_NAME`, `DB_SSLMODE`, `DB_CA_CERT`), so a database restored
into a new instance stays in use. It says which database the previous version
starts against before it asks.

Apart from those database settings, `--rollback` puts back the whole `.env`
from before the update. Every key you changed since (copies, port ranges,
tuning, anything else) goes back to its old value too, and a key the old
version doesn't use is gone. If you raised copies or ranges after the update,
the proxy config you rendered then now points at ports that nothing
publishes: after the rollback, check `.env`, then run `./proxy/render-nginx.sh`
again (with the same options as last time, section 6, "Re-running the
script") and the steps after it.

A second `--rollback` in a row is refused: update again, then roll back.

**After a rollback to 1.7.x, don't run a plain `docker compose -f docker-compose.on-premise.yml up -d`.** The
1.7 compose file runs its `migrations` service before the app services, and
on the newer database that service fails ("no migration found for version
N"), so nothing is started. The same holds when an update failed and left
1.7.x serving on a database that already has some of the new migrations.
`update.sh` prints the command that works; it is the one the rollback itself
used:

```bash
docker compose -f docker-compose.on-premise.yml up -d --no-deps --wait --remove-orphans <services>
```

(`<services>` is every service of the 1.7 compose except `migrations`; the
message names them.) Use it after every `.env` change until you update
again.

### Version jumps

Each release names the oldest version it updates from directly
(`UPGRADE_FROM_MIN` in its `release.env`), covering about 12 months of
releases. For 1.8.0 that's 1.7.0. On an older install, `update.sh` names the
version to update to first, and changes nothing.

### Offline updates

Download the version's offline bundle as in "Offline install" (section 4),
copy it to the server, then:

```bash
./update.sh 1.9.0 --offline /root/player-pulse-1.9.0-offline.tar
```

The update checks the bundle's checksums and loads the images from it instead
of pulling them.

**From 1.7.x**, whose `update.sh` doesn't know `--offline`: take `update.sh`
out of the 1.8.0 archive into the install directory first, then run it:

```bash
tar -xf player-pulse-1.8.0-offline.tar player-pulse-1.8.0.tar.gz
tar -xzf player-pulse-1.8.0.tar.gz --strip-components=1 -C /opt/player-pulse player-pulse-1.8.0/update.sh
cd /opt/player-pulse
./update.sh 1.8.0 --offline /root/player-pulse-1.8.0-offline.tar
```

(`/opt/player-pulse` stands for your install directory.)

### Images

After a successful update, `update.sh` removes the images of our registry
that neither the new nor the previous version uses. The previous version's
images stay, so `--rollback` works without a download. Other images on the
server are never touched.

### Update history

- `.update_log` has one line per update and rollback: the time (UTC), from
  and to, live or stopped, the result, the database version before and after,
  how long the migrations took, and the restore point.
- `.version_history` lists the versions in order; `.bundle_version` holds the
  installed one.
- `.update/previous/` holds the previous version's files, for `--rollback`.

Every successful update prints a link to the release notes of that version.

### Updating from 1.7.x to 1.8.0

The update from 1.7.x runs as above. It also:

- asks you once to confirm that `.env` is copied off the server (section 5;
  `--env-copied` in a run without questions);
- stops the CRM for a short time (a stopped update): usually a few minutes,
  longer with a lot of data. Plan a 30-minute window. All data is kept, and
  you can go back to the previous version if needed (first delete any SMTP,
  Custom HTTP and bridge channels: the rollback stops on them). With a 1.7 proxy config
  the Connector API answers `502` meanwhile, not `503`: your game platform
  must send those pushes again;
- removes the integration names (`mailgun`, `voiso`, `sms-retail`,
  `intercom`, `whatsapp`) from `COMPOSE_PROFILES`: every integration now runs
  in the app's own services;
- sets `WEBHOOKS_PORT` to the old Mailgun port, so your reverse proxy config
  keeps working (section 6, "Old webhook URLs"). To move to the rendered
  nginx config later, see
  [First rendered config on an install updated from 1.7](#first-rendered-config-on-an-install-updated-from-17);
- replaces the bundled Redis with Valkey, which starts empty; the old Redis
  data (caches only) is removed after a healthy start;
- on an external database, asks for the `DB_ADMIN_USER` password, because the
  roles change (the new `pp_monitor`; see "Preparing a managed database" in
  section 2);
- moves the licence into the database: 1.8.0 reads `LICENSE_KEY` on its first
  start, and from then on you renew it in the super admin panel (section 9,
  "Licence");
- starts the nightly backup of a bundled database (03:00 UTC, into your S3
  bucket; [Backups and restore](backups.md#nightly-backup)), or writes
  `BACKUP_NIGHTLY=false` into `.env` on an external database.

**Flags on the first run.** The `update.sh` installed on a 1.7.x server knows
only `--yes` and `--non-interactive`. It stops with "Unknown option" on
`--env-copied`, `--own-snapshot` or `--offline` *before* it hands over to the
1.8.0 script, and changes nothing. So:

- an interactive first run takes no extra flags: `./update.sh 1.8.0`. The
  1.8.0 script then asks for the `.env` copy and the restore point (answer
  `own snapshot` there instead of passing `--own-snapshot`);
- for a run without questions, or to use `--env-copied`, `--own-snapshot` or
  `--offline`, put the 1.8.0 `update.sh` in place first, then run it with the
  flags (this is what "Offline updates" above does for `--offline`):

  ```bash
  cd /opt/player-pulse
  curl -fsSLO https://github.com/Moai-Team-LLC/player-pulse-on-premise/releases/download/v1.8.0/player-pulse-1.8.0.tar.gz
  tar -xzf player-pulse-1.8.0.tar.gz --strip-components=1 player-pulse-1.8.0/update.sh
  ./update.sh 1.8.0 --yes --non-interactive --env-copied
  ```

  (`/opt/player-pulse` stands for your install directory.) A first run that
  stops asking for `--env-copied` prints the `cp` command that puts the
  script in place.

After the update, the 1.8.0 `update.sh` is the installed one, and every flag
works.

Everyone signs in once more after this update: sessions moved to the
database. Monitoring stays off on an updated install until you turn it on:
see [Monitoring](monitoring.md).

---

## 11. Troubleshooting

**`install.sh` stops immediately with "Preflight found critical issues"**
Not a bug: `install.sh` runs `./preflight.sh` before touching anything, and
stops if something would guarantee failure (Docker not running, wrong CPU
architecture, a port conflict, etc). Run `./preflight.sh` on its own to see
the full list, fix it, then re-run `./install.sh` with the same flags.

**Install or update says a service isn't healthy**
`install.sh` and `update.sh` wait up to 5 minutes for every service, then
name the ones that aren't healthy and print a `logs` command for each. Run
those. To see the state of everything:

```bash
docker compose -f docker-compose.on-premise.yml ps -a
```

The status column shows `(healthy)`, `(unhealthy)` or `(health: starting)`
for each service. Common causes: a database connection issue, a wrong
setting, or a port conflict with something else already running on the
server. The doctor names the setting or the check that fails: see
[Check codes](checks.md).

**A container restarts and `docker inspect` says it was killed for memory**
Check with (replace `api` with the service):

```bash
docker inspect -f '{{.State.OOMKilled}}' "$(docker compose -f docker-compose.on-premise.yml ps -q api)"
```

`true` means it used up its memory limit. It restarts by itself. If it
happens again, raise that service's limit in `.env`, for example
`API_MEM_LIMIT=1g` (the keys and defaults are in [Sizing](sizing.md)), then
run `docker compose -f docker-compose.on-premise.yml up -d api`. Never set
`GOMEMLIMIT`: the app derives it from the limit.

**The CRM's live updates drop about every minute**
A proxy in front of `/api/v1/ws` closes the idle websocket. Set its read and
send timeouts on `/api/v1/ws` to 75 seconds or more (section 6,
"Websockets through your own proxy"). The shipped nginx config already does.

**An update stopped at the database migrations**
Read the last lines it printed:

- "The old version is still serving; nothing was switched": a live update.
  The CRM runs as before. Re-run the same command, or send the output to
  support.
- "The database is between two versions; ... stay stopped": a stopped update.
  The CRM stays stopped. Follow the restore steps it printed (also in
  [Backups and restore](backups.md)), then run `./update.sh --rollback`; or
  send the output to support first.

**After the 1.8.0 update, everyone was logged out**
Expected, once: sessions moved from Redis to the database, and the bundled
Valkey started empty. Everyone signs in again.

**`update.sh` stops with "Downloading or checking release v... failed"**
That version isn't released, or this server can't reach GitHub. Nothing was
changed. Check the version on the
[releases page](https://github.com/Moai-Team-LLC/player-pulse-on-premise/releases)
and that the server reaches `github.com` and GitHub's download hosts
(`*.githubusercontent.com`) on 443. Without internet, use the offline bundle
(section 10, "Offline updates").

**Uploading a logo, an email image or an import file fails**
Almost always the S3 settings. Check the `S3_*` values in `.env` against
"Preparing Object Storage" in section 2: endpoint without the bucket name,
correct region, and an access key that can read, write, delete and list
that bucket. The exact error is in:

```bash
docker compose -f docker-compose.on-premise.yml logs api import
```

After fixing `.env`, run `docker compose -f docker-compose.on-premise.yml up -d --force-recreate`.

**A specific domain returns 404 or routes to the wrong page**
Almost always a reverse proxy misconfiguration: check that every `location`
block has its own five `proxy_set_header` lines (section 6), or use the
rendered config.

**Login checks and audit logs show `172.x.x.x` instead of your users' IPs**
`TRUSTED_PROXIES` is empty or wrong: see "`TRUSTED_PROXIES`" in section 6.

**A provider's webhooks don't arrive**
Check that the provider has the webhook URL the CRM shows in the project's
integration settings, that the integrations hostname resolves and has a
certificate, and that your proxy sends `/webhooks/` on it to the webhooks
port (section 6). If the integrations hostname is allow-listed, allow that
provider's addresses.

**`update.sh` stops with "Bundle X needs new config only you can provide"**
Not an error: the update introduced a setting only you can supply. Add the
listed keys to `.env` with a real value, then re-run the same
`./update.sh <version>` command. The running version wasn't touched.

**Preflight says "Database ... is not reachable" (or "Redis / Valkey ... is not reachable")**
Check `DB_HOST` / `DB_PORT` (or `REDIS_HOST` / `REDIS_PORT`) in `.env`
against your provider's connection details, and that the provider's firewall
("trusted sources") allows this server's IP.

**`update.sh` stops with "Bundle X changes the database roles, which needs the password of DB_ADMIN_USER"**
The release changed `postgres/roles.sql`, and the run had no terminal to ask
for the admin user's password. Run the same command on a terminal, or put the
password into `PGPASSWORD` first (section 4 shows how). Nothing was changed.

**`install.sh` or `update.sh` stops with "Setting up / Updating database roles failed"**
The error above that line says why. `Missing in .env: ...` means a role
password is missing: add it as `KEY=<value>` with a value from
`openssl rand -hex 32`, then re-run. `canceling statement due to lock
timeout` means something held a table lock for a few seconds; nothing was
changed, just re-run. During an update the running version isn't touched.
On an external database, also check:

- `Postgres 17 or newer is required`: upgrade the database server.
- `the extensions pg_trgm and btree_gist must be available`: your provider
  doesn't offer one of them on this server.
- `database ... must be owned by ...`: the database wasn't created by
  `DB_ADMIN_USER`. Create it as that user, or change its owner to it.
- `WARNING: ... can't grant pg_monitor to pp_monitor`: not an error; the
  install goes on. The admin user can't grant the monitoring role, so the
  database dashboard misses other sessions' queries and some server-wide
  statistics. If your provider has a role with the `ADMIN` option on
  `pg_monitor`, grant it to `pp_monitor` as that role.
- `password authentication failed` or a certificate error: the admin
  password, `DB_ADMIN_USER` or `DB_CA_CERT` is wrong (see "Database" in
  section 2).
- `CA certificate not readable`: the file in `DB_CA_CERT` is missing or not
  readable: `chmod 644 certs/db-ca.crt`.
- `run this as a superuser or as a role with CREATEROLE`: `DB_ADMIN_USER`
  isn't the provider's admin user.
- `role ... exists but ... has no ADMIN option on it`: the app's roles were
  created by another admin user. Set `DB_ADMIN_USER` to that user.
- `... must each be at least 16 characters`: a role password in `.env` is too
  short. Replace it with a value from `openssl rand -hex 32`.
- `No terminal to ask for the ... password`: run the script on a terminal, or
  pass the admin password in `PGPASSWORD`.

**Services log `too many clients already`**
The services together open more database connections than the database
allows. See "Connection budget" in section 2.

**Services log `password authentication failed for user "pp_app"` (or `pp_owner`, `pp_monitor`)**
The password in `.env` and the one in the database differ, usually after
editing `.env` by hand. Run `./postgres/apply-roles.sh docker-compose.on-premise.yml`
(it sets the database to match `.env`), then
`docker compose -f docker-compose.on-premise.yml up -d`.

**A licence banner, or sends and calls refused with `license_restricted`**
The licence has a fixed term. 30 days before it ends a banner says so; after
it ends, everything keeps working for a 14-day grace period. After that the
CRM is restricted: it keeps running, viewing, notes, statuses and imports
keep working, but sending, calls, bonus grants and campaigns pause and
answer `license_restricted`. Ask us for a renewal, then paste the new key in
the super admin panel, page **License** (section 9, "Licence"). It applies
within a minute, with no restart. Editing `LICENSE_KEY` in `.env` doesn't
help: it is read on the first start only.

**The doctor, `install.sh` or `update.sh` prints a check code such as `PP-DB-003`**
Each code has its own entry, with what to do, in [Check codes](checks.md).

---

## 12. Support

Contact us directly for help with your installation, to report an issue, or
to request a new license or version. Your support contact details were
provided at contract signing.

When you contact us, send:

- the installed version (`cat .bundle_version`);
- the error reference shown on the screen, if the CRM showed one. With
  monitoring on, the Logs dashboard finds the log lines of that reference
  (see [Monitoring](monitoring.md)); paste the lines you choose, after
  reading them;
- what you ran, what you expected, and the error message;
- for an update problem, the last lines of `.update_log` and the script's
  output.

Your data stays on your server, so don't share:

- database dumps or backups
- `.env` or `initial-admin-password`
- logs or screenshots that show players' personal data (names, emails,
  phone numbers)

The scripts never collect or upload anything from your server.
