# Player Pulse — On-Premise Installation Guide

This guide walks you through installing Player Pulse on your own server, from a
bare Linux machine to a fully running, publicly accessible CRM.

---

## 1. Overview

Player Pulse runs as a set of Docker containers on your server:

| Service             | What it does                                                                                                                              |
| ------------------- | ----------------------------------------------------------------------------------------------------------------------------------------- |
| `api`               | Main CRM backend                                                                                                                          |
| `connector`         | API for your game platform / integrations to push player data in                                                                          |
| `frontend`          | The CRM web interface your team uses                                                                                                      |
| `superadmin`        | Admin panel for managing tenants and users                                                                                                |
| `outbox_worker`     | Background worker for async email/event delivery                                                                                          |
| `import_worker`     | Background worker that runs player and lead imports from CSV / Excel files                                                                |
| `postgres`, `redis` | Bundled database and cache — the database is for evaluation only; use a managed Postgres for real data, see "Database" in section 2       |
| adapters            | Optional integrations (email, telephony, SMS, chat ...) — each only runs if you activate it; see section 4 for what's currently available |

Uploaded files (logos, email images, import files and reports, call recordings) are
stored in **your own S3-compatible bucket** — AWS S3, DigitalOcean Spaces,
Cloudflare R2, Backblaze B2, Wasabi, or any other provider that speaks the S3
API. See "Preparing Object Storage" in section 2.

Everything ships as public, pre-built Docker images — no credentials needed
to pull them. The one thing that gates access is your **license key**,
provided when your contract is signed.

All services listen only on `BIND_ADDRESS` (`127.0.0.1` by default), so nothing but your reverse proxy
(section 6) can reach them. From the internet, your server only needs to
accept SSH, HTTP and HTTPS (section 7).

---

## 2. Prerequisites

- A Linux server (Ubuntu/Debian recommended) with root or sudo access
- **Docker** and **Docker Compose 2.20 or newer** installed (`docker compose version`)
- `openssl`, `curl` and `python3` installed (used by the install script)
- Three domains (or subdomains) pointed at your server's IP:
  - One for the main CRM (e.g. `crm.yourcompany.com`)
  - One for the super admin panel (e.g. `admin.yourcompany.com`)
  - One for the connector API, if you'll integrate external systems (e.g. `connector.yourcompany.com`)
- Your **license key** (sent to you separately, at contract signing)
- A way to send email — either a Mailgun account, or SMTP credentials from any provider (your own mail server, Amazon
  SES, SendGrid, Postmark, etc.)
- An **S3-compatible bucket** and an access key for it — see below
- A **managed Postgres 17 or newer** (recommended) — see "Database" below
- An **encrypted disk** on the server (encryption at rest; your cloud
  provider's disk encryption counts)

You do **not** need any GitHub account, token, or credentials of any kind to
pull the Docker images or clone this repository — everything is public.

You do **not** need credentials for any optional adapter (Mailgun for player
communication, Voiso, SMS-RETAIL, Intercom for chat, etc.) to install. Activating an adapter
just starts its container; the actual account credentials for that
integration are entered later, per project, inside the CRM's project
settings once you're logged in — see section 4.

### Preparing Object Storage

Do this before running the installer — it asks for these values.

1. **Create a bucket** with your provider. Keep it **private**: no public
   access, no public listing, no CDN. Player Pulse serves uploaded images
   itself at `https://<your CRM domain>/api/v1/public/files/...`, so the bucket
   never needs to be reachable from the internet.
2. **Create an access key limited to that one bucket**, with read, write,
   delete and list permissions. Don't use an account-wide or admin key — if the
   key ever leaks, it should only expose this bucket.
3. **Note down five values:**

   | Value      | Example                                                                                                                         |
   | ---------- | ------------------------------------------------------------------------------------------------------------------------------- |
   | Endpoint   | `https://fra1.digitaloceanspaces.com`, `https://s3.eu-central-1.amazonaws.com`, `https://<account-id>.r2.cloudflarestorage.com` |
   | Region     | `fra1` (Spaces), `eu-central-1` (AWS), `auto` (R2)                                                                              |
   | Bucket     | `player-pulse-files`                                                                                                            |
   | Access key | from step 2                                                                                                                     |
   | Secret key | from step 2                                                                                                                     |

   The endpoint is the provider's API address only — **without** the bucket
   name in it.

### Database

Player Pulse needs **Postgres 17 or newer**. We recommend a **managed
Postgres** from a cloud provider — DigitalOcean, AWS RDS, Google Cloud SQL,
Azure Database for PostgreSQL (Flexible Server), or any other. The provider
takes care of backups, point-in-time recovery and high availability.

The bundle also contains a Postgres container (the `bundled-db` profile). It's
meant **for evaluation only**: it has no backups and no high availability.
Don't keep real player data in it. To move a bundled installation to a
managed database later, see
[Moving to a managed database](upgrading-to-1.7.md#9-moving-to-a-managed-database).

#### Preparing a managed database

Do this before running the installer — it asks for these values.

1. **Create the database** (e.g. `player_pulse`) as the provider's admin user
   — see the table below. That user must own the database. For example, in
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
| Azure (Flexible Server) | the server admin you set for the server  |         5432 | chains to public CAs — use `system` instead of a file         |

The installer copies the CA file to `certs/db-ca.crt` (a Redis CA to
`certs/redis-ca.crt`) and writes `DB_CA_CERT=certs/db-ca.crt` into `.env`. `certs/` is mounted read-only into the
containers at the same relative path, so the same value works on the server
and inside them. When the provider's certificate chains to a public CA, use
`system` instead of a file.

The admin user's password is asked once while the installer sets up the
database roles (or read from the `PGPASSWORD` environment variable), and is
never stored. The app itself never connects as the admin user, only as its
own roles — see "Database access" in section 7. Setting up the roles checks
that the server runs Postgres 17 or newer and that the `pg_trgm` and
`btree_gist` extensions are available, and stops with a clear message if not.

The database settings in `.env` (`install.sh` writes them for you):

| Key                      | Managed database                                    | Bundled database          |
| ------------------------ | --------------------------------------------------- | ------------------------- |
| `DB_HOST`, `DB_PORT`     | from your provider                                  | empty                     |
| `DB_NAME`                | the database you created                            | `player_pulse`            |
| `DB_SSLMODE`             | `verify-full`                                       | empty                     |
| `DB_CA_CERT`             | `certs/<file>`, or `system` for a public CA         | empty                     |
| `DB_ADMIN_USER`          | the provider's admin user that created the database | empty                     |
| `DB_USER`, `DB_PASSWORD` | empty                                               | the container's superuser |

An empty `DB_HOST` means the bundled container: `COMPOSE_PROFILES` then
includes `bundled-db`.

#### Redis

Redis holds only sessions, rate limits and caches, and saves them to disk
(append-only file). The bundled Redis container (the `bundled-redis` profile)
is the default and **fine for production**.

A managed Redis or Valkey is optional (`--redis=managed`). Allow this
server's IP in its firewall, then give the installer its host, port, username
(only if your provider uses one), password and TLS setting. In `.env` these
are `REDIS_HOST`, `REDIS_PORT`, `REDIS_USERNAME`, `REDIS_PASSWORD`,
`REDIS_TLS` (`true` for a managed one) and `REDIS_CA_CERT` (`certs/<file>`, or
empty when the provider's certificate chains to a public CA). An empty
`REDIS_HOST` means the bundled container: `COMPOSE_PROFILES` then includes
`bundled-redis`.

#### Connection budget

Every Go service keeps its own pool of database connections:

- up to `DB_MAX_CONNS` (default 10; `import_worker` always uses 6), of which
  `DB_MIN_CONNS` (default 2) stay open even when idle
- `adapter_whatsapp` adds a second pool for its session store, up to
  `WHATSAPP_DB_MAX_CONNS` (default 10)
- `migrations` connects briefly each time the stack starts

Add these up for the services you run
(`docker compose -f docker-compose.on-premise.yml ps` lists them) and keep the
total **below your database's connection limit**, with room left for your own
admin sessions.
Managed plans often have small limits — check yours. If the total is too
high, lower `DB_MAX_CONNS` in `.env` and run
`docker compose -f docker-compose.on-premise.yml up -d`. The bundled database
allows `PG_MAX_CONNECTIONS` connections (150 by default).

Connect the app to the database directly, or through a pooler in **session**
mode. Don't put a **transaction**-mode pooler (such as PgBouncer in
transaction mode) in front of it: the app relies on session features that
don't work through it.

---

## 3. Getting the Files

```bash
git clone https://github.com/Moai-Team-LLC/player-pulse-on-premise.git
cd player-pulse-on-premise
chmod +x install.sh update.sh preflight.sh
```

---

## 4. Running the Installer

### Checking Readiness First (Optional)

`install.sh` runs this automatically as its first step, but you can also run
it standalone, any time — even days before you're ready to install:

```bash
./preflight.sh
```

It checks Docker, required tools, architecture, registry connectivity, free
disk space where Docker keeps its data, memory, DNS (if you pass
`--domain=`/`--super-admin-domain=`), whether a host firewall is on, the
adapter names (and, with `whatsapp`, that `web.whatsapp.com` is reachable on
443), port availability/conflicts, whether `BIND_ADDRESS` exposes the app
ports, and leftover containers from an earlier attempt. With
`--db-host=`/`--redis-host=`, or once `.env` exists, it also checks that a
managed database and Redis are reachable. Once `.env` exists, it checks that
`DB_SSLMODE` is `verify-full`, `DB_CA_CERT` is a file in `certs/` or `system`,
`DB_ADMIN_USER` is set, a managed Redis has `REDIS_TLS=true` and a readable
`REDIS_CA_CERT`, and that your S3 endpoint and Mailgun or SMTP server are
reachable. It prints every issue it finds in one pass rather than
stopping at the first. It's read-only; nothing it does changes your system.
If you already know which adapters and custom ports you'll use, pass them the
same way you would to `install.sh` so it checks the right ports:

```bash
./preflight.sh --adapters=mailgun,voiso --api-port=8080
```

Exits 0 if nothing is blocking, 1 if something critical needs fixing first
(warnings never block).

### Running the Installer

Run the installer and answer the prompts:

```bash
./install.sh
```

You'll be asked for:

| Prompt                                                                   | What to enter                                                                                                 |
| ------------------------------------------------------------------------ | ------------------------------------------------------------------------------------------------------------- |
| Domain for the main CRM                                                  | e.g. `crm.yourcompany.com`                                                                                    |
| Domain for the super admin panel                                         | e.g. `admin.yourcompany.com`                                                                                  |
| License key                                                              | Provided at contract signing (input is hidden)                                                                |
| Mail provider                                                            | `mailgun` or `smtp`                                                                                           |
| _(if mailgun)_ Mailgun domain, API key, region                           | From your Mailgun dashboard — region is `us` or `eu`, check which your Mailgun account uses                   |
| _(if smtp)_ SMTP host, port, username, password                          | From your mail provider                                                                                       |
| Sender email address                                                     | What "from" address password-reset/invite emails should use                                                   |
| Email for the initial super admin account                                | This becomes your first login                                                                                 |
| S3 endpoint, region, bucket, access/secret key                           | The five values from "Preparing Object Storage" in section 2                                                  |
| Database                                                                 | `managed` (default) for your managed Postgres, or `bundled` for evaluation only — see "Database" in section 2 |
| _(if managed)_ host, port, name, admin user                              | From your provider — see "Preparing a managed database" in section 2                                          |
| _(if managed)_ CA certificate                                            | Path to the CA file you downloaded, or `system` when the certificate chains to a public CA                    |
| _(if managed)_ admin user's password                                     | Asked once while the database roles are set up (input hidden), never stored                                   |
| Redis                                                                    | `bundled` (default, fine for production) or `managed` — see "Redis" in section 2                              |
| _(if managed Redis)_ host, port, username, password, TLS, CA certificate | From your provider; the CA file is optional (blank for a public CA)                                           |
| Adapters to activate now (optional)                                      | Comma-separated, e.g. `mailgun,voiso`. Leave blank to start with none — see "Adapters" below                  |
| Host ports (optional)                                                    | Press Enter to accept the defaults shown, or enter a different port if one conflicts — see "Ports" below      |

Secret values (license key, API keys, passwords, S3 secret key) aren't shown
on screen as you type them.

### Adapters

Adapters are optional integrations — each one is its own container that only
runs if you activate it. Currently available:

| Adapter      | What it's for                           |
| ------------ | --------------------------------------- |
| `mailgun`    | Sending player-facing email             |
| `voiso`      | Telephony (click-to-call, call logging) |
| `sms-retail` | SMS messaging                           |
| `intercom`   | Live chat                               |
| `whatsapp`   | WhatsApp chats with players and leads   |

**`whatsapp`** has no port and no webhook, so it needs nothing in your
reverse proxy. It connects out to WhatsApp itself. Managers link their
WhatsApp numbers inside the CRM by scanning a QR code. Pick it during the
install, or turn it on later by adding `whatsapp` to `COMPOSE_PROFILES`, as
below.

You don't need to decide everything up front — activating an adapter is a
one-line edit to `.env` at any time, no reinstall needed:

```
COMPOSE_PROFILES=mailgun,voiso
```

Then:

```bash
docker compose -f docker-compose.on-premise.yml up -d
```

The newly-activated adapter's container starts; everything else is
untouched. Once running, configure that integration's actual account
credentials inside the CRM — Project Settings → Adapter Credentials.

### Ports

Each service listens on a host port on `BIND_ADDRESS` (`127.0.0.1` by default) — reachable from the
server itself (your reverse proxy), never directly from the internet.
Defaults are shown below. Press Enter during the interactive prompts to
accept a default, or override any of them (via the prompt, or the matching
flag) if it conflicts with something already running on your server.

| Service            | Default | Flag                         |
| ------------------ | ------: | ---------------------------- |
| API                |    8000 | `--api-port=`                |
| Connector          |    8001 | `--connector-port=`          |
| Frontend           |    3000 | `--frontend-port=`           |
| Super admin        |    3001 | `--superadmin-port=`         |
| Mailgun adapter    |    8002 | `--adapter-mailgun-port=`    |
| Voiso adapter      |    8003 | `--adapter-voiso-port=`      |
| SMS-RETAIL adapter |    8004 | `--adapter-sms-retail-port=` |
| Intercom adapter   |    8005 | `--adapter-intercom-port=`   |

Every port must be unique — even for an adapter you haven't activated yet,
since its port is still reserved in `.env` for whenever you do activate it.
`install.sh` validates this and refuses to continue if two ports collide.

The script then:

1. Generates all internal secrets (database role passwords, signing keys, encryption keys) automatically
2. Writes `.env`, readable only by your user, and copies the CA certificate
   files into `certs/`
3. Pulls the Docker images
4. Sets up the database roles (see "Database access" in section 7) — on a
   managed database, this is where it asks for the admin user's password
5. Sets `TRUSTED_PROXIES` for you (see section 6), then starts every service
6. Waits until every service reports healthy (up to 5 minutes)
7. Moves the initial super admin password out of `.env` into the file
   `initial-admin-password`, readable only by you (see section 5)
8. Records the bundle version in `.bundle_version`
9. Prints your login email and next steps

If it fails partway through, **don't re-run it from scratch** — your secrets
are already generated and saved. Run `./install.sh --resume` instead, which
picks up where it left off without regenerating anything.

Automated / scripted install (skip all prompts) is also supported — pass any
of the values as flags instead and the script won't ask for them. Full
reference (also available any time via `./install.sh --help`):

```
Usage: ./install.sh [flags]

Runs interactively by default, prompting for anything not passed as a flag.
Pass all required flags to run fully non-interactively.

  --domain=...                   Domain for the main CRM
  --super-admin-domain=...       Domain for the super admin panel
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
  --cors-origins=...             Optional, derived from the two domains above if omitted
  --super-admin-email=...        Email for the initial super admin account

  --s3-endpoint=...              S3 API endpoint without the bucket, e.g. https://fra1.digitaloceanspaces.com
  --s3-region=...                S3 region, e.g. fra1 (Spaces), eu-central-1 (AWS), auto (R2)
  --s3-bucket=...                S3 bucket name (create it first, keep it private)
  --s3-access-key=...            S3 access key for that bucket
  --s3-secret-key=...            S3 secret key for that bucket

  --database=managed|bundled     Your managed Postgres 17+ (default), or the bundled
                                 container for evaluation (no backups, no high availability)
  --db-host=...                  Managed: database host
  --db-port=...                  Managed: database port
  --db-name=...                  Database name (defaults to player_pulse). Managed: create
                                 it first as the admin user below
  --db-admin-user=...            Managed: the provider's admin user that created the database
                                 (doadmin, postgres, ...). Its password is asked once, or read
                                 from PGPASSWORD, and never stored
  --db-ca-cert=...               Managed: path to the provider's CA certificate file, or
                                 "system" when its certificate chains to a public CA

  --redis=bundled|managed        The bundled Redis container (default), or your managed
                                 Redis or Valkey
  --redis-host=...               Managed: Redis host
  --redis-port=...               Managed: Redis port
  --redis-username=...           Managed: Redis username, if your provider uses one
  --redis-password=...           Managed: Redis password
  --redis-tls=true|false         Managed: connect over TLS (defaults to true)
  --redis-ca-cert=...            Managed, with TLS: path to the provider's CA certificate
                                 file; leave out when its certificate chains to a public CA

  --adapters=...                 Optional, comma-separated. Leave empty to run with none —
                                 you can add adapters later by editing COMPOSE_PROFILES in
                                 .env and running docker compose up -d.

  --api-port=...                 Host port for the API (defaults to 8000 if left blank interactively)
  --connector-port=...           Host port for the connector (defaults to 8001)
  --frontend-port=...            Host port for the CRM frontend (defaults to 3000)
  --superadmin-port=...          Host port for the super admin panel (defaults to 3001)
  --adapter-mailgun-port=...     Host port for the mailgun adapter (defaults to 8002)
  --adapter-voiso-port=...       Host port for the voiso adapter (defaults to 8003)
  --adapter-sms-retail-port=...  Host port for the sms-retail adapter (defaults to 8004)
  --adapter-intercom-port=...    Host port for the intercom adapter (defaults to 8005)

  --resume                       Reuse an existing .env instead of generating a new one
                                 (use this to retry after a failed first-time install)

  --help, -h                     Show this message and exit
```

`install.sh` runs `./preflight.sh` before any of this, forwarding whatever
flags you passed — see "Checking Readiness First" above.

Example, fully non-interactive:

```bash
./install.sh --domain=crm.yourcompany.com --super-admin-domain=admin.yourcompany.com \
  --license=<your-license> --mail-provider=smtp --smtp-host=... --smtp-port=587 \
  --smtp-username=... --smtp-password=... --mail-sender="Your Company <noreply@yourcompany.com>" \
  --super-admin-email=you@yourcompany.com \
  --s3-endpoint=https://fra1.digitaloceanspaces.com --s3-region=fra1 --s3-bucket=player-pulse-files \
  --s3-access-key=... --s3-secret-key=... \
  --database=managed --db-host=... --db-port=25060 --db-name=player_pulse \
  --db-admin-user=doadmin --db-ca-cert=./ca-certificate.crt --redis=bundled \
  --adapters=mailgun,voiso --api-port=8000 --connector-port=8001 --frontend-port=3000 \
  --superadmin-port=3001 --adapter-mailgun-port=8002 --adapter-voiso-port=8003
```

Ports and Redis without a flag are asked on a terminal, with the defaults
shown above.

The managed database's admin password is still asked while the roles are set
up. For a run with no prompts at all, put it into `PGPASSWORD` first, without
it showing on screen or in your history:

```bash
read -rs PGPASSWORD && export PGPASSWORD
```

Values passed as flags end up in your shell history. If that matters on your
server, leave the secret flags out and type those values at the prompts
instead.

---

## 5. Critical Post-Install Steps

The installer prints these at the end — don't skip them.

### Back up your PII encryption key immediately

`PII_MASTER_KEY` in `.env` encrypts all player personal data. **If it's lost,
that data cannot be recovered — not by you, not by us.** The installer
doesn't print it. Back up `.env` (below) right now, and you have it.

### Back up your `.env` file

It contains every secret your installation uses, `PII_MASTER_KEY` included.
Keep a copy somewhere safe and outside the server itself (a password
manager, a vault, anywhere durable).

### Turn on database backups

On a managed database, make sure automated backups and point-in-time
recovery are on in your provider's console — see "Backups" in section 7.
The bundled database has no backups; it's for evaluation only.

### Change the initial super admin password

The installer prints the super admin's email, but not the password. The
password is in the file `initial-admin-password` in this folder, readable
only by you:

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
`.env`. On an installation older than 1.7.0, empty it yourself once you've
changed the password, and keep the line: if it's removed completely,
`update.sh` treats it as a new setting and writes a fresh random value back.

---

## 6. Setting Up Your Reverse Proxy

This is **your responsibility** — Player Pulse doesn't include or manage a
reverse proxy for you. Without it, your domains won't reach the running
containers, and you won't have HTTPS.

Below is a working `nginx` configuration. The one detail that matters most:
**every `location` block needs its own `proxy_set_header` lines** — nginx
does not inherit them between sibling locations, and missing them is the
single most common cause of a broken installation (it breaks tenant/domain
routing in a way that looks like a random 404).

Use `127.0.0.1` in `proxy_pass`, not `localhost` — `localhost` can resolve
to the IPv6 address `::1` first, where nothing is listening.

**The app and the API share one site.** The CRM and the super admin panel
call the API at `/api/v1` on their own domain, in the browser. So every
domain that serves the CRM or the super admin panel needs both locations
below: `/` to the frontend port and `/api/v1` to the API port. Don't put the
API on a domain of its own. The same goes for each tenant domain (section 9):
give it the CRM's two locations, for example by adding it to the CRM
block's `server_name`.

```nginx
server {
    listen 80;
    server_name crm.yourcompany.com;

    location / {
        proxy_pass http://127.0.0.1:3000;
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
    }

    location /api/v1 {
        client_max_body_size 75M;
        proxy_pass http://127.0.0.1:8000;
        proxy_http_version 1.1;
        proxy_set_header Upgrade $http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
    }

    # Only needed for adapters you've activated (section 4) — each routes to
    # its own container's port. Harmless to leave in for an adapter you
    # haven't activated; it just never receives traffic since you won't have
    # given that webhook URL to the vendor.
    location /webhooks/mailgun {
        proxy_pass http://127.0.0.1:8002;
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
    }

    location /webhooks/voiso {
        proxy_pass http://127.0.0.1:8003;
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
    }

    location /webhooks/sms-retail {
        proxy_pass http://127.0.0.1:8004;
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
    }

    location /webhooks/intercom {
        proxy_pass http://127.0.0.1:8005;
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
    }
}

server {
    listen 80;
    server_name admin.yourcompany.com;

    location / {
        proxy_pass http://127.0.0.1:3001;
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
    }

    location /api/v1 {
        client_max_body_size 75M;
        proxy_pass http://127.0.0.1:8000;
        proxy_http_version 1.1;
        proxy_set_header Upgrade $http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
    }
}

server {
    listen 80;
    server_name connector.yourcompany.com;

    location / {
        client_max_body_size 75M;
        proxy_pass http://127.0.0.1:8001;
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
    }
}
```

Adjust the `proxy_pass` ports if you changed `API_PORT`/`FRONTEND_PORT`/
`SUPERADMIN_PORT`/`CONNECTOR_PORT` from the defaults in your `.env`.

**For HTTPS**, the simplest path is [certbot](https://certbot.eff.org/) with
the nginx plugin. `--redirect` makes every plain-HTTP request jump to HTTPS:

```bash
sudo certbot --nginx --redirect -d crm.yourcompany.com -d admin.yourcompany.com -d connector.yourcompany.com
```

Once HTTPS works for all domains, two optional lines in each `server` block
that certbot gave `listen 443 ssl` make it a little stricter:

```nginx
    add_header Strict-Transport-Security "max-age=31536000" always;  # browsers stop trying plain HTTP
    server_tokens off;                                               # don't advertise the nginx version
```

Then `sudo nginx -t && sudo systemctl reload nginx`.

### `TRUSTED_PROXIES`

`TRUSTED_PROXIES` tells the app which address your reverse proxy connects
from, so login checks, rate limits and audit logs see your users' real IPs
instead of the proxy's.

**`install.sh` sets it for you**, to the Docker network's gateway address
(something like `172.18.0.1/32`). A reverse proxy on the same server reaches
the containers through that gateway, so this is the right value — you don't
need to do anything.

`127.0.0.1` does **not** work here, even though nginx connects to
`127.0.0.1:<port>`: inside the containers, those connections arrive from the
gateway address, not from `127.0.0.1`.

To check the value, or set it by hand on an older installation:

```bash
docker inspect -f '{{range .NetworkSettings.Networks}}{{.Gateway}}{{end}}' \
  "$(docker compose -f docker-compose.on-premise.yml ps -q frontend)"
```

Put that address into `.env` as `TRUSTED_PROXIES=<the-gateway-ip>/32`, then:

```bash
docker compose -f docker-compose.on-premise.yml up -d --force-recreate
```

To confirm it works, log in through your domain and look at the latest API
log lines — they should show your own public IP, not `172.x.x.x`:

```bash
docker compose -f docker-compose.on-premise.yml logs --tail 5 api
```

### Reverse proxy on another machine

If your reverse proxy or load balancer runs on a different machine:

1. Set `BIND_ADDRESS` in `.env` to **this** server's private IP (e.g.
   `10.0.0.5`) — never `0.0.0.0`.
2. Set `TRUSTED_PROXIES` to the reverse proxy machine's IP, e.g.
   `10.0.0.2/32`.
3. Make sure only the reverse proxy can reach the app ports on that address —
   by a private network, or by a cloud firewall rule. Docker opens published
   ports past `ufw`/`firewalld` rules on the server itself (section 7), so a
   host firewall alone does **not** protect them.
4. Run `docker compose -f docker-compose.on-premise.yml up -d --force-recreate`.

---

## 7. Firewall and Server Hardening

From the internet, the server needs to accept only **SSH (22), HTTP (80) and
HTTPS (443)**. The app ports already listen only on `BIND_ADDRESS` (`127.0.0.1` by default), so they're
not reachable from outside even without a firewall — but a firewall also
covers anything else that ends up running on the server.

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

**Docker and `ufw`:** ports Docker publishes skip `ufw`'s rules entirely. That's
why every service is bound to `BIND_ADDRESS` from `.env`: `127.0.0.1` when
your reverse proxy is on this server, or this server's private IP when it's
on another machine (section 6). Never set it to `0.0.0.0`: that publishes the
ports on every interface, and `update.sh` warns about it. If you ever add a
`ports:` entry of your own (in an override file, for example), always prefix
it with `127.0.0.1:`.

To check from **another** machine that only the expected ports are open
(replace the IP with your server's):

```bash
nc -zv -w3 <server-ip> 22 80 443        # should connect
nc -zv -w3 <server-ip> 3000 3001 8000-8005 5432 6379   # should all fail
```

"Connection refused" and "timed out" both mean closed. On macOS, add `-G 3`
— otherwise each closed port can take over a minute to time out.

Also recommended:

- **SSH keys only.** Once your key works, set `PasswordAuthentication no` in
  `/etc/ssh/sshd_config` and run `sudo systemctl reload ssh`.
- **Automatic security updates.** On Ubuntu/Debian:
  `sudo apt install unattended-upgrades && sudo dpkg-reconfigure -plow unattended-upgrades`.
- **Keep `.env` private.** `install.sh` creates it readable only by your user —
  don't loosen that, and don't copy it anywhere world-readable.

### Database access

The application never connects to Postgres as the database superuser or as
your provider's admin user. `install.sh` creates separate roles with
`postgres/roles.sql`, and `update.sh` keeps them up to date:

| Role                                    | Can                                                                                | Used by                                                                                         |
| --------------------------------------- | ---------------------------------------------------------------------------------- | ----------------------------------------------------------------------------------------------- |
| `DB_ADMIN_USER` (managed database)      | your provider's admin user — creates and updates the roles below                   | `postgres/apply-roles.sh`, when `install.sh` / `update.sh` run it; its password is never stored |
| `DB_USER` (bundled database, superuser) | everything — but only from inside the `postgres` container, never over the network | you, for admin work                                                                             |
| `pp_owner`                              | owns the application's tables                                                      | database migrations                                                                             |
| `pp_app`                                | read and write data — can't drop or change tables                                  | all application services                                                                        |
| `pp_whatsapp`                           | its own `whatsapp` schema only                                                     | the WhatsApp adapter                                                                            |

So an SQL injection in the application can't be used to read the database's
password hashes, run commands on the server or drop tables. `roles.sql`
stops with an error if any `pp_*` role has `SUPERUSER`, `CREATEROLE`,
`CREATEDB`, `REPLICATION` or `BYPASSRLS`. The role passwords are sent to the
database only as SCRAM verifiers (hashed with `python3`), never as plain text.

Each container also gets only the settings it reads from `.env`, not the whole
file: only `postgres` gets the superuser password, only the migrations get
`pp_owner`'s, and only the WhatsApp adapter gets `pp_whatsapp`'s. The bundled
database and Redis sit on a network with no route to the internet.

On a managed database, open an SQL console with your provider's tools, or
with `psql` as the admin user from an address its firewall allows. On the
bundled database, open one as the superuser:

```bash
docker compose -f docker-compose.on-premise.yml exec postgres psql -U player_pulse -d player_pulse
```

(`DB_USER` and `DB_NAME` from `.env`, `player_pulse` by default.) The bundled
database publishes no port, so a database GUI on your computer can't reach
it, not even through an SSH tunnel. Use the console above.

To change one of the role passwords, edit it in `.env`, then run
`./postgres/apply-roles.sh docker-compose.on-premise.yml` (on a managed
database it asks for the admin user's password) and
`docker compose -f docker-compose.on-premise.yml up -d`.

### Backups

Backing up the database is your database provider's job. In your provider's
console, turn on **automated backups** and **point-in-time recovery** (if
they aren't on by default), and check how long backups are kept. To restore,
use your provider's restore — see section 10 for the steps around it.

**The bundled database has no backups.** It's for evaluation only. The only
way back is a snapshot of the server's disk, which `update.sh` asks you to
take before every update (section 10).

Backups of the database don't contain `.env` — keep your own copy of it
(section 5). Your uploaded files live in your S3 bucket, outside the
database.

---

## 8. First Login

Go to your super admin domain (e.g. `https://admin.yourcompany.com`) and log
in with the email the installer printed and the password from
`initial-admin-password` (section 5).

**First login from any new location triggers a step-up verification code**
sent to your email — this is expected security behavior, not an error. Enter
the 6-digit code when prompted.

---

## 9. Creating Tenants and Users

Each "tenant" in Player Pulse represents one brand/operation with its own
isolated player data. From the super admin panel:

1. Create a tenant — give it a name and a domain (a subdomain of your own
   domain works fine, e.g. `royal.yourcompany.com`, as long as it also points
   at your server and has a matching nginx block).
2. Invite the tenant's first Admin user by email.
3. That person accepts the invite (link sent to their email), sets a
   password, and logs in at the tenant's own domain — from there, they
   manage their own team, branding, and everything else themselves.

You (the installation owner) only need to do this once per tenant — day-to-day
management from then on is fully self-service for that tenant's own Admin.

---

## 10. Updating

**Installed with a bundle before 1.7.0 (1.0–1.6)?** The first update to 1.7.0
or newer is a one-time move with its own page:
[Upgrading to 1.7](upgrading-to-1.7.md). Follow it instead of this
section, once.

When a new version is released, update with:

```bash
./update.sh <version>
```

For example:

```bash
./update.sh 1.7.0
```

The first line it prints is the bundle version of the script itself
(`./update.sh --help` shows it too). The installed bundle version is in the
file `.bundle_version`.

You don't need to get a new `update.sh` yourself. When the version you ask
for is newer than the script, it downloads that version's `update.sh`,
checks that it's the right one, replaces itself with it and continues, so
every release's own update steps run. If the download fails, it stops
before changing anything.

This:

1. Asks about `BIND_ADDRESS` if `.env` has none (only installations from
   before 1.7.0): is your reverse proxy on this server? Yes means
   `127.0.0.1`; no means it asks for this server's private IP (section 6)
2. **Asks you to confirm that a database snapshot was taken** (see "Take a
   snapshot first" below) — if you answer no, it stops before changing
   anything
3. Downloads the new version's compose file
4. Backs up your current compose file, then replaces it
5. Adds new settings to `.env` (see below) and, for an installation on the
   bundled containers, adds `bundled-db` / `bundled-redis` to
   `COMPOSE_PROFILES` if they're missing
6. Pulls the new images and brings the database roles up to date (see
   "Database access" in section 7), while the old version keeps running. On
   a managed database, it does this only when the release changed
   `postgres/roles.sql`, and then asks for the `DB_ADMIN_USER` password (or
   reads it from `PGPASSWORD`)
7. Restarts everything and waits until every service reports healthy (up to
   5 minutes); database migrations for the new version run automatically on
   startup
8. Records the new version in `.bundle_version` and prints the next steps,
   if any

Options:

- `--yes` confirms the database snapshot, for scripted runs. It also answers
  the one-time "move off bundles before 1.7.0" question and the `--rollback`
  question with yes.
- `--non-interactive` never asks. Where an answer is needed (the snapshot
  without `--yes`, a missing `BIND_ADDRESS`, the one-time move off bundles
  before 1.7.0), it
  stops before changing anything and prints what to add or which flag to
  pass. When a release changes the roles of a managed database, it needs
  `PGPASSWORD` set, or it stops the same way.

`update.sh` needs Docker Compose 2.20 or newer and says so before changing
anything.

**Take a snapshot first.** A new version's database migrations can't be
undone by `--rollback`, so right before updating, take a snapshot of the
database:

- **Managed database:** a backup or snapshot in your provider's console.
- **Bundled database:** a snapshot of the server's disk (from your cloud
  provider or hypervisor) — the disk that holds Docker's data directory.

Your uploaded files live in your S3 bucket and aren't touched by updates.

**New configuration is handled automatically.** If a release adds something
new to `.env` (a new adapter's port, for example), `update.sh` fills it in
for you — generating a fresh secret or using a sensible default, whichever
applies. You don't need to track what changed between versions yourself.

The only time it stops and asks is when a new setting genuinely needs a
value only you can provide (e.g. a new integration's account details). In
that case it prints exactly which value(s) to add to `.env` and exits
without restarting your containers — add them, then re-run the same
`./update.sh <version>` command.

**Checking for updates**: `./update.sh --check` is read-only — it prints
your currently installed version and tells you whether a newer one is
available, without changing anything.

**Rollback**: `./update.sh --rollback` goes back to the last version that
was running before your most recent successful update. It tracks this in a
small `.version_history` file kept alongside `.env`, so you don't need to
remember version numbers yourself. Running it twice in a row keeps
continuing further back through your update history, rather than bouncing
between the same two versions. If there's nothing to roll back to (a fresh
install that's never been updated, or this file is missing), it says so
plainly and doesn't touch your running containers — you can still update or
roll back to any specific version manually with `./update.sh <version>`.

`update.sh` installs 1.7.0 or newer only, so it refuses to roll back to an
older bundle. The way back to one is the snapshot taken before the move plus
the kept compose file (`docker-compose.on-premise.yml.pre-1.7`): see "If
something goes wrong" in [Upgrading to 1.7](upgrading-to-1.7.md#8-if-something-goes-wrong).

Rollback switches the application back, but it doesn't undo database
changes the newer version made. Most releases change the database, and the
older version then can't start on it: its `migrations` service stops with
`no migration found for version ...` and nothing else starts. So
`--rollback` warns and asks first (`--yes` skips the question). If the update
you're undoing changed the database, restore the snapshot taken before it
first, as below, and contact us first if you're unsure.

**Managed database:**

1. Stop the application:
   `docker compose -f docker-compose.on-premise.yml stop`
2. Restore the snapshot in your provider's console. If the provider restores
   it as a new database server with its own address, put that into `.env`
   (`DB_HOST`, `DB_PORT`, and `DB_CA_CERT` if its CA certificate is
   different) and allow this server's IP in its firewall.
3. Go back to the version the snapshot came from: `./update.sh --rollback`,
   and answer y to its question.

**Bundled database:** restore the snapshot of the server's disk. That brings
the server back as it was before the update, the previous version included;
check with `docker compose -f docker-compose.on-premise.yml ps -a`. If the
snapshot covered only the disk with Docker's data, run `./update.sh --rollback`
as well.

To restore a managed database's snapshot without a version change, do steps
1–2, then `docker compose -f docker-compose.on-premise.yml up -d` instead of
step 3. Everything written after the snapshot was taken is lost.

Every successful update or rollback also prints a link to that version's
release notes, so you can see what changed.

---

## 11. Troubleshooting

**`install.sh` stops immediately with "Preflight found critical issues"**
Not a bug — `install.sh` runs `./preflight.sh` automatically before touching
anything, and stops if something would guarantee failure (Docker not
running, wrong CPU architecture, a port conflict, etc). Run `./preflight.sh`
on its own to see the full list of what's wrong, fix it, then re-run
`./install.sh`.

**Install or update says a service isn't healthy**
`install.sh` and `update.sh` wait up to 5 minutes for every service, then
name the ones that aren't healthy and print a `logs` command for each. Run
those. To see the state of everything:

```bash
docker compose -f docker-compose.on-premise.yml ps -a
```

The status column shows `(healthy)`, `(unhealthy)` or `(health: starting)`
for each service with a healthcheck. `migrations` runs once and should show
`exited (0)`; any other exit code means the migrations failed, and its logs
say why:

```bash
docker compose -f docker-compose.on-premise.yml logs migrations api
```

Common causes: wrong license key, database connection issue, or a port
conflict with something else already running on the server.

**An update says `Failed to download docker-compose.on-premise.yml`**
That version isn't released, or this server can't reach GitHub. Nothing was
changed. Check the version on the
[releases page](https://github.com/Moai-Team-LLC/player-pulse-on-premise/releases)
and that the server reaches `github.com` and `raw.githubusercontent.com` on 443.

**Uploading a logo, an email image or an import file fails**
Almost always the S3 settings. Check the `S3_*` values in `.env` against
"Preparing Object Storage" in section 2: endpoint without the bucket name,
correct region, and an access key that can read, write, delete and list
that bucket. The exact error is in:

```bash
docker compose -f docker-compose.on-premise.yml logs api import_worker
```

After fixing `.env`, run `docker compose -f docker-compose.on-premise.yml up -d --force-recreate`.

**A specific domain returns 404 or routes to the wrong page**
Almost always a reverse proxy misconfiguration — double check every
`location` block has its own `proxy_set_header` lines (see section 6).

**Logs and login checks show `172.x.x.x` instead of your users' IPs**
`TRUSTED_PROXIES` is empty or wrong — see "`TRUSTED_PROXIES`" in section 6.

**`update.sh` stops with "Bundle X requires new config you need to provide manually"**
Not an error — this update introduced a setting only you can supply (see
section 10). Add the listed key(s) to `.env` with a real value, then re-run
the same `./update.sh <version>` command. Nothing was restarted yet, so
there's nothing to roll back.

**Preflight says "Database ... is not reachable" (or "Redis ... is not reachable")**
Check `DB_HOST` / `DB_PORT` (or `REDIS_HOST` / `REDIS_PORT`) in `.env`
against your provider's connection details, and that the provider's firewall
("trusted sources") allows this server's IP.

**`update.sh` stops with "Bundle X changes the database roles, which needs the password of DB_ADMIN_USER"**
The release changed `postgres/roles.sql`, and the run had no terminal to ask
for the admin user's password. Run the same command on a terminal, or put
the password into `PGPASSWORD` first (section 4 shows how). Nothing was
changed.

**`install.sh` or `update.sh` stops with "Setting up / Updating database roles failed"**
The error above that line says why. `Missing in .env: ...` means a role
password is missing — add it as `KEY=<value>` with a value from
`openssl rand -hex 32`, then re-run. `canceling statement due to lock
timeout` means something held a table lock for a few seconds; nothing was
changed, just re-run. During an update the running version isn't touched.
On a managed database, also check:

- `Postgres 17 or newer is required` — upgrade the database server.
- `the extensions pg_trgm and btree_gist must be available` — your provider
  doesn't offer one of them on this server.
- `database ... must be owned by ...` — the database wasn't created by
  `DB_ADMIN_USER`. Create it as that user, or change its owner to it.
- `password authentication failed` or a certificate error — the admin
  password, `DB_ADMIN_USER` or `DB_CA_CERT` is wrong (see "Database" in
  section 2).
- `CA certificate not readable` — the file in `DB_CA_CERT` is missing or not
  readable: `chmod 644 certs/db-ca.crt`.
- `run this as a superuser or as a role with CREATEROLE` — `DB_ADMIN_USER`
  isn't the provider's admin user.
- `role ... exists but ... has no ADMIN option on it` — the app's roles were
  created by another admin user. Set `DB_ADMIN_USER` to that user.
- `... must each be at least 16 characters` — a role password in `.env` is
  too short. Replace it with a value from `openssl rand -hex 32`.
- `No terminal to ask for the ... password` — run the script on a terminal,
  or pass the admin password in `PGPASSWORD`.

**`update.sh` stops with "postgres/ in this directory isn't a writable folder"**
An older `update.sh` started a newer version, and Docker created an empty
`postgres/` folder owned by root. Remove it (`sudo rm -r postgres`) and re-run
the same `./update.sh <version>`. Nothing was changed.

**An update says `Failed to download update.sh for release v...`**
As with `docker-compose.on-premise.yml`: the version isn't released, or
the server can't reach `raw.githubusercontent.com`. Nothing was changed.

**Services log `too many clients already`**
The services together open more database connections than the database
allows. See "Connection budget" in section 2.

**Services log `password authentication failed for user "pp_app"` (or `pp_owner`)**
The password in `.env` and the one in the database differ, usually after
editing `.env` by hand. Run `./postgres/apply-roles.sh docker-compose.on-premise.yml`
(it sets the database to match `.env`), then
`docker compose -f docker-compose.on-premise.yml up -d`.

**`update.sh` stops saying your files are in the bundled MinIO container**
Older versions shipped a MinIO container for file storage; current versions
use your own S3 bucket instead. Create a bucket as described in "Preparing
Object Storage" (section 2), copy your existing files into it (for example
with [rclone](https://rclone.org/) — contact us if you'd like help), point
the `S3_*` values in `.env` at it, then re-run the update. Nothing was
changed.

**An activated adapter isn't receiving anything from the vendor (e.g. no delivery-status webhooks)**
Check that your reverse proxy actually routes that adapter's `/webhooks/...`
path to its container's port (section 6), and that you've given the vendor
the correct public URL for it.

**A log line like `[license] WARNING: license expired - N day(s) left in grace period, renew immediately`**
This is expected, not a bug. Your license has a fixed term; once it expires,
the app keeps running for a 14-day grace period so you have time to renew,
logging this warning daily. Contact us to renew before the grace period
ends — after that, the app will refuse to start
(`license expired and grace period has ended`) until a new license key is
in place.

---

## 12. Support

Contact us directly for help with your installation, to report an issue, or
to request a new license/version. Your support contact details were provided
at contract signing.

When you contact us, describe the problem in your own words: what you ran,
what you expected, and the error message. Paste only the lines you choose,
after reading them. Your data stays on your server, so don't share:

- database dumps or backups
- `.env` or `initial-admin-password`
- logs or screenshots that show players' personal data (names, emails,
  phone numbers)

The scripts never collect or upload anything from your server.
