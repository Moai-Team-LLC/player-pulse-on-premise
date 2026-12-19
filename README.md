# Player Pulse on-premise

Everything needed to run the Player Pulse VIP CRM on your own server: a Docker Compose file and the scripts that
install, check and update it. The application itself ships as public, pre-built Docker images.

## What you need

- A Linux x86_64 server (tested on Ubuntu 22.04 / 24.04, Debian 12, Rocky / AlmaLinux 9) with Docker Engine 24+,
  Docker Compose 2.20+, curl, openssl, tar and sha256sum
- Your license key (sent at contract signing)
- An external Postgres 17 or newer (managed by your cloud provider, or your own), which keeps your backups. For pilots
  and evaluation, the bundled Postgres container works too: one copy of the data, on one disk
- Three hostnames (CRM, integrations, admin) and a reverse proxy with TLS in front of them; an nginx config ships in
  `proxy/`
- An S3-compatible bucket for uploaded files, and Mailgun or SMTP for email

Valkey runs in a bundled container by default; your own Redis 7.2+ or Valkey works too. The full support matrix is
in the [setup guide](docs/setup-guide.md#2-support-matrix-and-prerequisites); server sizes in
[Sizing](docs/sizing.md); a pilot within an hour in the [pilot checklist](docs/pilot-checklist.md).

## Install

Download the release archive and its checksum from the
[releases page](https://github.com/Moai-Team-LLC/player-pulse-on-premise/releases), check it, extract it into the
install directory and run the installer:

```bash
VERSION=1.8.0
curl -fLO "https://github.com/Moai-Team-LLC/player-pulse-on-premise/releases/download/v${VERSION}/player-pulse-${VERSION}.tar.gz"
curl -fLO "https://github.com/Moai-Team-LLC/player-pulse-on-premise/releases/download/v${VERSION}/SHA256SUMS"
sha256sum -c --ignore-missing SHA256SUMS
sudo mkdir -p /opt/player-pulse && sudo chown "$USER" /opt/player-pulse
tar -xzf "player-pulse-${VERSION}.tar.gz" --strip-components=1 -C /opt/player-pulse
cd /opt/player-pulse
./install.sh
```

`install.sh` checks the server first and stops before changing anything if it isn't ready. Then follow the
[setup guide](docs/setup-guide.md) from section 5: post-install steps, reverse proxy and firewall. No internet on the
server? Use the offline bundle: [Distribution](docs/distribution.md#offline-installs-and-updates).

## Update

```bash
./update.sh --check      # read-only: installed version and the latest release
./update.sh <version>    # restore point, migrate, switch; a live update rolls back by itself if unhealthy, a stopped one asks you to run --rollback
./update.sh --rollback   # one step back
```

See [Updating](docs/setup-guide.md#10-updating). To hear about new versions: GitHub → Watch → Custom → Releases.
What changed in each version: [CHANGELOG.md](CHANGELOG.md) and the
[releases](https://github.com/Moai-Team-LLC/player-pulse-on-premise/releases).

## What's in the bundle

| File                            | What it is                                                                     |
| ------------------------------- | ------------------------------------------------------------------------------ |
| `docker-compose.on-premise.yml` | The services and the image versions of this bundle                             |
| `.env.example`                  | Every setting, with comments; `install.sh` writes your `.env` from it          |
| `release.env`                   | The release manifest `update.sh` reads (the versions it updates from)          |
| `install.sh`                    | First-time setup: writes `.env`, creates the database roles, migrates, starts  |
| `update.sh`                     | Moves an installation to another bundle version, or one step back              |
| `restore.sh`                    | Brings an installation back to a restore point: a dump of the bundled database, or your provider's point-in-time recovery |
| `preflight.sh`                  | Read-only server checks, also run by `install.sh`                              |
| `capacity-check.sh`, `load/`    | On a staging install: tests whether the server is big enough for your team ([capacity check](docs/capacity-check.md)) |
| `postgres/`                     | Database roles and access rules, applied by the scripts above                  |
| `backup/`                       | The two loop scripts of the nightly backup of the bundled database (dump and upload) |
| `proxy/`                        | The nginx config for the three hostnames (`render-nginx.sh`), Caddy and Traefik examples |
| `monitoring/`                   | The monitoring profile: scrape config, Fluent Bit, Grafana dashboards and alert rules |
| `docs/`                         | [Setup guide](docs/setup-guide.md), [sizing](docs/sizing.md), [pilot checklist](docs/pilot-checklist.md), [backups and restore](docs/backups.md), [monitoring](docs/monitoring.md), [distribution](docs/distribution.md), [check codes](docs/checks.md), [sample data for staging](docs/sample-data.md), [capacity check](docs/capacity-check.md). In Russian: [setup guide](docs/setup-guide.ru.md), [sizing](docs/sizing.ru.md), [pilot checklist](docs/pilot-checklist.ru.md), [backups and restore](docs/backups.ru.md), [monitoring](docs/monitoring.ru.md), [distribution](docs/distribution.ru.md), [check codes](docs/checks.ru.md), [sample data for staging](docs/sample-data.ru.md), [capacity check](docs/capacity-check.ru.md) |
| `THIRD_PARTY.md`                | The open-source images the bundle runs, their licences and sources             |
| `third-party.lock`              | The exact digests of those images                                              |
| `CHANGELOG.md`                  | What changed in each version, with the upgrade notes                           |
| `certs/`                        | Created by the scripts: your database and Redis CA certificates                |

## Support

Contact details were provided at contract signing; see [Support](docs/setup-guide.md#12-support). Your data stays
on your server: never send database dumps, `.env`, or logs and screenshots with player data.
