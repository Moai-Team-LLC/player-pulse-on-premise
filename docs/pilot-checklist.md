# Pilot checklist

[Русская версия](pilot-checklist.ru.md)

A pilot runs Player Pulse on your own infrastructure, with your real
integrations and data, which never leave you. The goal: a pilot running on
one VM within an hour. Have everything below ready **before** the install
call.

## Before the call

- [ ] **A VM of size S** ([Sizing](sizing.md)): 4 vCPU, 8 GB RAM, 40 GB free
      disk for Docker, on a system from the support matrix (Ubuntu 22.04 /
      24.04, Debian 12, Rocky Linux 9 or AlmaLinux 9, x86_64), with root or
      sudo access and an encrypted disk.
- [ ] **Docker installed:** Docker Engine 24 or newer with Docker Compose
      2.20 or newer (`docker compose version`), plus `curl`, `openssl`,
      `tar` and `sha256sum`.
- [ ] **DNS for three hostnames** pointed at the VM: the CRM, integrations,
      and admin (for example `crm.`, `int.` and `admin.yourcompany.com`).
      See "Overview" in the [setup guide](setup-guide.md#1-overview).
- [ ] **Ports 80 and 443** reachable for certbot, and SSH for you.
- [ ] **A private S3 bucket and an access key** limited to it (endpoint,
      region, bucket, access key, secret key). See "Preparing Object Storage"
      in the [setup guide](setup-guide.md#preparing-object-storage).
- [ ] **A mail account:** a Mailgun domain and API key, or SMTP credentials,
      and the sender address. With Mailgun, also the domain's SMTP login, for
      alert email.
- [ ] **The time-limited licence key** we sent you.
- [ ] **The email address** of the first super admin.
- [ ] Optional: an external Postgres 17+ prepared as in "Preparing a managed
      database" in the [setup guide](setup-guide.md#preparing-a-managed-database).
- [ ] Optional: `./preflight.sh` run on the VM a day before, from the
      extracted archive (it changes nothing).

## The database for a pilot

A pilot may use the **bundled Postgres** (`--database=bundled`). Know the
risk: it keeps **one copy of the data, on one disk**, with no point-in-time
recovery. If that disk is lost, the data is lost, apart from what a snapshot
of the disk holds. Take snapshots of the VM's disk while the pilot runs.

Use an external Postgres from the start if the pilot holds data you can't
afford to lose.

## The one-hour flow

1. **Get the archive** (section 3 of the [setup guide](setup-guide.md#3-getting-the-files)):

   ```bash
   VERSION=1.8.0
   curl -fLO "https://github.com/Moai-Team-LLC/player-pulse-on-premise/releases/download/v${VERSION}/player-pulse-${VERSION}.tar.gz"
   curl -fLO "https://github.com/Moai-Team-LLC/player-pulse-on-premise/releases/download/v${VERSION}/SHA256SUMS"
   sha256sum -c --ignore-missing SHA256SUMS
   sudo mkdir -p /opt/player-pulse && sudo chown "$USER" /opt/player-pulse
   tar -xzf "player-pulse-${VERSION}.tar.gz" --strip-components=1 -C /opt/player-pulse
   cd /opt/player-pulse
   ```

2. **Install** and answer the prompts (section 4). For a pilot on the
   bundled database, answer `bundled` at the database question. At the end,
   copy `.env` off the VM and type `copied`.

   ```bash
   ./install.sh
   ```

3. **Reverse proxy** (section 6): render the nginx config and install it.

   ```bash
   ./proxy/render-nginx.sh
   sudo cp proxy/player-pulse.nginx.conf /etc/nginx/conf.d/player-pulse.conf
   sudo nginx -t && sudo systemctl reload nginx
   ```

4. **Certificates:** run the `certbot` line `render-nginx.sh` printed.
5. **First login** at `https://<admin hostname>` with the password from
   `initial-admin-password` (section 8). Create the tenant, and set its domain
   to the CRM hostname (section 9).
6. **Firewall** (section 7): only SSH, 80 and 443 from the internet.

## Moving a pilot to production

A pilot on the bundled Postgres moves to an external Postgres before it
becomes production: see
[Moving from the bundled database to an external Postgres](backups.md#moving-from-the-bundled-database-to-an-external-postgres).
Before that, test on a staging install whether the server you plan is big
enough: [Capacity check](capacity-check.md).
Then replace the time-limited licence key with your production key: paste it
in the super admin panel, page **License**, and click **Save key**. No
restart is needed. Editing `LICENSE_KEY` in `.env` changes nothing
([Licence](setup-guide.md#licence)).
