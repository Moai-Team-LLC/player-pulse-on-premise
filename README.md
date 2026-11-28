# Player Pulse on-premise

Everything needed to run the Player Pulse VIP CRM on your own server: a Docker Compose file and the scripts that
install, check and update it. The application itself ships as public, pre-built Docker images.

## What you need

- A Linux server with Docker, Docker Compose 2.20 or newer, curl, openssl and python3
- Your license key (sent at contract signing)
- A managed Postgres 17 or newer (DigitalOcean, AWS RDS, Google Cloud SQL, Azure, ...), which keeps your backups.
  For evaluation only, the bundled Postgres container works too: it has no backups and no high availability
- Domains for the CRM and the super admin panel, and a reverse proxy with TLS in front of them
- An S3-compatible bucket for uploaded files, and Mailgun or SMTP for email

Redis runs in a bundled container by default; a managed Redis or Valkey works too. The full list is in
[Prerequisites](docs/setup-guide.md#2-prerequisites).

## Install

```bash
git clone https://github.com/Moai-Team-LLC/player-pulse-on-premise.git
cd player-pulse-on-premise
./preflight.sh           # optional: read-only server checks, install.sh runs them too
./install.sh
```

`install.sh` asks for your managed database (or the bundled one), then everything else, and stops before changing
anything if the server isn't ready. Then follow the [setup guide](docs/setup-guide.md) from section 5: post-install
steps, reverse proxy and firewall.

## Update

```bash
./update.sh --check      # read-only: installed version and the latest release
./update.sh <version>    # asks you to confirm a database snapshot, then updates
```

See [Updating](docs/setup-guide.md#10-updating). On a bundle older than 1.7.0? Follow
[Upgrading to 1.7](docs/upgrading-to-1.7.md) once instead.

What changed in each version: [releases](https://github.com/Moai-Team-LLC/player-pulse-on-premise/releases).

## What's in this repository

| File                            | What it is                                                      |
| ------------------------------- | --------------------------------------------------------------- |
| `docker-compose.on-premise.yml` | The services and the image versions of this bundle              |
| `install.sh`                    | First-time setup: writes `.env`, creates the database roles     |
| `update.sh`                     | Moves an installation to another bundle version                 |
| `preflight.sh`                  | Read-only server checks, also run by `install.sh`               |
| `postgres/`                     | Database roles and access rules, applied by the scripts above   |
| `certs/`                        | Created by the scripts: your database and Redis CA certificates |
| `docs/`                         | Setup guide and the upgrade page for older bundles, EN and RU   |

## Support

Contact details were provided at contract signing; see [Support](docs/setup-guide.md#12-support). Your data stays
on your server: never send database dumps, `.env`, or logs and screenshots with player data.
