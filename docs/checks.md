# Check codes

[Русская версия](checks.ru.md)

Every check the CRM's own tools run has a code, such as `PP-DB-003`. This
page says, for each code, what it means and what to do. The commands run in
the install directory (the folder with `.env`).

## Running the checks

`player-pulse doctor` checks that the CRM can run on this server with these
settings: the settings of each service, the database, the migrations,
Valkey, the file storage, the clock, the licence, the encryption keys and
the network. It changes nothing. Run it at any time:

```bash
docker compose -f docker-compose.on-premise.yml run --rm tools ./player-pulse doctor --roles api,connector,webhooks,worker,import
```

The WhatsApp service's settings are checked in that service itself, because
only it holds its database password:

```bash
docker compose -f docker-compose.on-premise.yml run --rm --no-deps whatsapp ./player-pulse doctor --only CFG --roles whatsapp
```

Options:

- `--only DB,MIG` runs only the areas named (the area is the middle part of
  the code: `CFG`, `DB`, `MIG`, `KV`, `S3`, `TIME`, `LIC`, `KEY`, `NET`).
- `--json` prints the same report as JSON, for your own tools.
- `--list` prints every code with its title, without checking anything.

`install.sh` and `update.sh` run `doctor` themselves, and `player-pulse
verify` (after the CRM starts) and `player-pulse restore` (after a restore,
see [Backups and restore](backups.md)) print codes from the same list.

## What the report says

One line per check:

| Status | Meaning                                                                 |
| ------ | ----------------------------------------------------------------------- |
| `OK`   | the check passed                                                        |
| `WARN` | a warning: the CRM works, but something needs your attention            |
| `FAIL` | a problem: the CRM can't work, or data is at risk                       |
| `SKIP` | not checked: it doesn't apply here, or an earlier check failed first    |

Under a `WARN` or `FAIL` line, the report prints a hint and a link to the
code on this page. The last line counts the warnings and problems.

The exit code says the same in one number: `0` everything passed, `1` at
least one problem, `2` the command was called wrongly (an unknown option),
`3` warnings only.

The report holds no secret and no player data: paste it into a support
ticket as it is.

## Settings (CFG)

### PP-CFG-001

**Settings of each service**

Problem when: a setting a service needs is missing or has a value it can't
use.

What it means: a service would refuse to start, or start and fail, with
these settings. The detail names the service and the setting.

What to do: fix the setting in `.env` (the comments in `.env.example` say
what each one takes), then run the doctor again. For a WhatsApp setting, run
the second command of "Running the checks" above.

### PP-CFG-002

**Secret files**

Problem when: a secret given as a file (`<KEY>_FILE`) can't be read, is
empty, or is set both as a file and as the setting itself.

What it means: the service can't read that secret.

What to do: set each secret once, either as the setting or as a file path.
Make sure the file exists, isn't empty, and is readable by the containers
(files in `certs/` need `chmod 644`).

## Database (DB)

### PP-DB-001

**Database reachable**

Problem when: the database doesn't accept the connection or doesn't answer a
query.

What it means: nothing in the CRM works without the database.

What to do: bundled database: check that it runs with
`docker compose -f docker-compose.on-premise.yml ps postgres`. External
database: check `DB_HOST`, `DB_PORT`, `DB_NAME`, `DB_SSLMODE` and
`DB_CA_CERT` in `.env` against your provider, and that its firewall allows
this server's IP. A `password authentication failed` in the detail: run
`./postgres/apply-roles.sh docker-compose.on-premise.yml`, which sets the
database's passwords to match `.env`.

### PP-DB-002

**PostgreSQL version**

Warning when: the database runs PostgreSQL older than 17.

What it means: this version of the CRM is tested on PostgreSQL 17 and newer
only.

What to do: upgrade the database server at your next maintenance window
(your provider's console for an external database).

### PP-DB-003

**App database user can read and write every table**

Problem when: the app's database user (`pp_app`) lacks read or write rights
on a table.

What it means: the CRM fails on that table. It usually happens after a
table was created by hand or a restore was done as another user.

What to do: apply the database roles again; they grant the rights on every
table:

```bash
./postgres/apply-roles.sh docker-compose.on-premise.yml
```

On an external database it asks for the `DB_ADMIN_USER` password. Then run
the doctor again.

### PP-DB-004

**App database user has no more rights than it needs**

Warning when: the app's database user is a superuser, can create roles or
databases, can create objects in the `public` schema, or owns tables.

What it means: the CRM works, but a flaw in it could do more damage than it
should. Only the migration user (`pp_owner`) should own tables.

What to do: remove the extra rights named in the detail (as your
database's admin user), then apply the roles again with
`./postgres/apply-roles.sh docker-compose.on-premise.yml`.

## Migrations (MIG)

### PP-MIG-001

**Database migrations finished cleanly**

Problem when: a database migration stopped halfway and left the database
marked "dirty".

What it means: the database is between two states. The CRM must not run on
it until it is fixed.

What to do: if an update stopped, follow what `update.sh` printed: re-run
the same `./update.sh <version>`, or go back to the restore point as in
[Restore](backups.md#restore). If it happens again, send the report and the
update's log (`.update/update-<time>.log`) to support.

### PP-MIG-002

**Database schema matches this version**

Warning when: the database has no schema yet, is behind this version, or is
ahead of it.

What it means: a fresh database before its first migrations, or a database
waiting for an update's migrations: both are expected while `install.sh` or
`update.sh` runs. Ahead is expected right after a rollback, when the
previous version runs on the newer database.

What to do: outside an install or an update, run the update to the version
this database needs (`./update.sh <version>`). If a restore brought back a
database newer than the installed version, install the version the data
came from.

## Valkey (KV)

### PP-KV-001

**Valkey/Redis reachable**

Problem when: Valkey (or your Redis) doesn't answer.

What it means: logins, rate limits and live updates don't work.

What to do: bundled Valkey: `docker compose -f docker-compose.on-premise.yml ps valkey`
and `docker compose -f docker-compose.on-premise.yml logs --tail 100 valkey`.
Your own Redis: check `REDIS_HOST`, `REDIS_PORT`, `REDIS_PASSWORD`,
`REDIS_TLS` and `REDIS_CA_CERT` in `.env`, and its firewall.

### PP-KV-002

**Valkey/Redis version**

Warning when: your own Redis is older than 7.2.

What it means: this version of the CRM is tested on Valkey and on Redis 7.2
or newer.

What to do: upgrade it, or move to Valkey, at your next maintenance window.

## Storage (S3)

### PP-S3-001

**File storage writable**

Problem when: writing or deleting a test object in your bucket fails.

What it means: uploads (logos, email images, imports, call recordings) and
the nightly backup fail.

What to do: check `S3_ENDPOINT` (without the bucket name), `S3_REGION`,
`S3_BUCKET`, `S3_ACCESS_KEY` and `S3_SECRET_KEY` in `.env`, that the bucket
exists, and that the key can read, write, delete and list it ("Preparing
Object Storage" in the [setup guide](setup-guide.md#preparing-object-storage)).

## Clock (TIME)

### PP-TIME-001

**Server clock matches the database clock**

Warning when: this server's clock and the database's differ by more than 5
seconds. Problem when: by more than 2 minutes.

What it means: login codes, signed links and the checks that a service is
alive depend on the clock.

What to do: turn on time sync (NTP) on this server (`timedatectl status`,
chrony or systemd-timesyncd) and on the database server.

## Licence (LIC)

### PP-LIC-001

**Licence**

Warning when: the licence expires in 30 days or less, or has expired and is
in its 14-day grace period. Problem when: the grace period is over
(restricted), or there is no valid licence key.

What it means: while restricted, outbound actions are paused (sending,
calls, bonus grants, campaigns); viewing, notes, statuses and imports keep
working.

What to do: paste the new licence key in the super admin panel, page
**Licence** ("Licence" in section 9 of the
[setup guide](setup-guide.md#licence)). It applies within a minute, with no
restart. Ask us for a renewal before the licence expires.

## Keys (KEY)

### PP-KEY-001

**Player data encryption key matches the database**

Warning when: no check value is stored yet (a new database, before the CRM's
first start). Problem when: `PII_MASTER_KEY` in `.env` (or one of its older
versions) isn't the key this database was encrypted with.

What it means: with the wrong key, the CRM can't read the players' personal
data, and would write new data that the right key can't read.

What to do: **never start the CRM with this key.** Put back the `.env` you
copied off the server when it was installed (section 5 of the
[setup guide](setup-guide.md)), or the one that belongs to this database,
then run the doctor again. A warning on a new install goes away after the
first start.

### PP-KEY-002

**Integration credentials encryption key matches the database**

Warning when: no check value is stored yet. Problem when: the key in `.env`
that encrypts the integration credentials isn't the one this database was
encrypted with.

What it means: the CRM can't read the providers' credentials stored per
project, so no email, SMS, call or WhatsApp message goes out.

What to do: the same as [PP-KEY-001](#pp-key-001): never start the CRM with
this key; put back the `.env` that belongs to this database.

## Network (NET)

### PP-NET-001

**Public CRM address reachable from this server**

Warning when: this server can't open the CRM's public address, or gets a
certificate error.

What it means: often only that this server can't reach its own public
address (a firewall or split DNS); then nothing is wrong for your users. It
can also mean a missing DNS record or an expired certificate.

What to do: open the CRM address in a browser. Check the DNS record, the
certificate and the reverse proxy (section 6 of the
[setup guide](setup-guide.md#6-setting-up-your-reverse-proxy)).

### PP-NET-002

**CRM sees the real client IP**

Warning when: the CRM sees the address of your proxy, or a Docker address,
instead of the client's.

What it means: login checks, rate limits and the audit log record the wrong
IP.

What to do: set `TRUSTED_PROXIES` in `.env` to the address your proxy
connects from, and make sure the proxy forwards the client IP: see
[`TRUSTED_PROXIES`](setup-guide.md#trusted_proxies) in the setup guide.
Then run `docker compose -f docker-compose.on-premise.yml up -d`.

## After an update (VER)

`player-pulse verify` runs these after the CRM starts: `install.sh` after the
first start, `update.sh` after the switch to the new version, `restore.sh`
after a restore. A problem after a live update makes `update.sh` roll back by
itself.

### PP-VER-001

**Every expected service is running**

Problem when: a service has not reported in within the wait (each running
service reports every 10 seconds).

What it means: the service didn't start, or keeps restarting.

What to do: `docker compose -f docker-compose.on-premise.yml ps -a`, then
`docker compose -f docker-compose.on-premise.yml logs --tail 100 <service>`
for the service the detail names.

### PP-VER-002

**Every running copy runs the target version**

Problem when: a copy of a service reports another version.

What it means: an old container still runs next to the new ones.

What to do: `docker compose -f docker-compose.on-premise.yml up -d` starts
the copies again on the installed version. If it stays, send the report to
support.

### PP-VER-003

**Database schema at this version and clean**

Problem when: the database is behind, ahead of, or not cleanly at this
version.

What it means: the migrations of this version didn't all run.

What to do: see [PP-MIG-001](#pp-mig-001) and [PP-MIG-002](#pp-mig-002).

## After a restore (RST)

`player-pulse restore` runs these after a restore, before the CRM starts
(`restore.sh` runs it for you).

### PP-RST-001

**Erasures made after the restore point re-applied**

Warning when: always, in this version: it keeps no log of erasures yet.

What it means: a player's or lead's data erased after the restore point is
back in the restored database.

What to do: erase it again by hand. As a tenant Admin, open the CRM's audit
log and look for entries with the action `whatsapp.data.erased` dated after
the restore point (the time the restore printed); erase the WhatsApp data of
the same player or lead again. Also repeat any erasure request you carried
out in that time outside the CRM.

### PP-RST-002

**WhatsApp numbers to check after start**

Warning when: WhatsApp numbers were connected at the restore point.

What it means: their sessions may not survive the restore.

What to do: after the CRM starts, open the WhatsApp accounts in the CRM. The
numbers the detail names that show "connection problem" or "logged out" need
linking again by their owners.
