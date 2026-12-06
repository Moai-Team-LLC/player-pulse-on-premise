# Backups and restore

[Русская версия](backups.ru.md)

What to back up, how to get back, and how to move from the bundled database
to an external Postgres. The commands run in the install directory (the
folder with `.env`), and use the default `DB_USER` and `DB_NAME`
(`player_pulse`): if `.env` has other values, use those.

## What a full backup is

A full backup is three things, **kept apart** from each other:

1. **The database.** It is the truth: players, conversations, settings,
   history.
2. **The files in your S3 bucket:** logos, email images, imports and reports,
   call recordings. Your storage provider keeps them durable.
3. **`.env`.** It holds the keys that decrypt the players' personal data and
   the integration credentials. Without it, a database backup can't be read:
   not by you, not by us.

The keys are never in a database dump or in the bucket. Keep `.env` in a
password manager or a secrets vault, never next to the dumps or in the
bucket. `install.sh` (and the first update to 1.8.0) asks you to confirm
that a copy of `.env` is off the server.

## How much you can lose, how long it takes

| Setup                                                         | Data you can lose (RPO)                           | Time to get back (RTO)          |
| ------------------------------------------------------------- | ------------------------------------------------- | ------------------------------- |
| S: the bundled database                                       | everything since your last disk snapshot or pre-update dump | hours                  |
| M: an external Postgres with point-in-time recovery           | up to 5 minutes                                   | about an hour                   |
| L: an external Postgres with a standby and point-in-time recovery, 2+ app servers | seconds                       | minutes, when a server is lost  |

Bad data (a wrong import, a mistaken mass change) is undone with
point-in-time recovery to just before it, on an external Postgres.

## External Postgres

Backups are your provider's job (or your DBA's). In the provider's console,
turn on **automated backups** and **point-in-time recovery** (PITR), and check
how long backups are kept.

Before an update's migrations, `update.sh` asks you to confirm that PITR is
on (or that you took a snapshot), then prints the exact UTC time just before
the migrations. The same time is in `.update_log`, as `restore=` on the line
of that update.

## Bundled database

The bundled database keeps one copy of the data, on one disk.

- **Before every update**, `update.sh` writes a dump of the database to
  `backups/`: `pre-update-<from>-to-<to>-<time>.dump`, readable only by you.
  The two newest are kept. This is the only automatic dump in this version.
  If you took your own snapshot of the disk, `update.sh --own-snapshot` skips
  it (on a 1.7.x server, the first update to 1.8.0 accepts that flag only
  after you put the 1.8.0 `update.sh` in place; see "Updating from 1.7.x to
  1.8.0" in the [setup guide](setup-guide.md)).
- **Take snapshots of the server's disk** with your cloud provider or
  hypervisor, daily, kept for at least a week. They cover the time between
  updates.
- For production, move to an external Postgres (below).

A dump holds players' personal data. If you copy one off the server, keep it
encrypted and apart from `.env`.

## Restore

### From a pre-update dump (bundled database)

A pre-update dump goes back together with the version it was taken on: the
`<from>` in its file name. `update.sh` prints these steps itself when an
update leaves the database between two versions.

1. Stop the app services. Use the `stop` line `update.sh` printed: it names
   the services of the version that is installed, which after a stopped
   update is still the old one (1.7's services have other names than
   1.8's). If you don't have that line, this stops every service except the
   database, whatever the installed version:

   ```bash
   docker compose -f docker-compose.on-premise.yml config --services | grep -vxE 'postgres|migrations|migrate' | xargs docker compose -f docker-compose.on-premise.yml stop
   ```

2. Replace the database with the dump. The database is dropped and created
   again from the dump: a restore over it would keep the tables and columns
   the newer version added.

   ```bash
   docker compose -f docker-compose.on-premise.yml exec -T postgres dropdb --force -U player_pulse player_pulse
   docker compose -f docker-compose.on-premise.yml exec -T postgres pg_restore --create -U player_pulse -d postgres < backups/pre-update-1.7.0-to-1.8.0-20270115T020000Z.dump
   ```

   (Use your own file name from `backups/`.)

3. Go back to the version the dump was taken on:

   ```bash
   ./update.sh --rollback
   ```

   It sees that the database is already back, puts the previous version's
   files and `.env` back, and starts it.

   If the installed version **is** the dump's version (an update that stopped
   during its migrations, before the switch), `./update.sh --rollback` asks
   whether the restore is done and starts that version again. Before it
   starts anything it reads the database version, and it refuses (the app
   services stay stopped) when the database is half-migrated or still has
   the stop migration applied: restore the dump first.

   On a 1.7.x install, start it afterwards with the command `update.sh`
   prints, not a plain `docker compose up -d`: see "Rolling back" in the
   [setup guide](setup-guide.md).

### Point-in-time recovery (external Postgres)

1. Stop the app services:

   ```bash
   docker compose -f docker-compose.on-premise.yml stop
   ```

2. In the provider's console, restore the database to the time you need: for
   an update, the UTC time `update.sh` printed (`restore=` in `.update_log`).
3. Most providers restore into a **new** database server with its own
   address. Put it into `.env`: `DB_HOST`, `DB_PORT`, and `DB_CA_CERT` if its
   CA certificate is different (copy the file into `certs/`, `chmod 644`).
   Allow this server's IP in its firewall.
4. Start:
   - going back to the version before an update: `./update.sh --rollback`. It
     keeps the database settings of your current `.env`, and says which
     database it starts against before it asks;
   - same version (bad data): `docker compose -f docker-compose.on-premise.yml up -d`.

Everything written after the restore time is lost.

### From a disk snapshot (bundled database)

Restore the snapshot of the server's disk with your cloud provider or
hypervisor. It brings the server back as it was, the installed version
included. Check with:

```bash
docker compose -f docker-compose.on-premise.yml ps -a
```

### Dead server (external Postgres)

When the server is lost and the database is an external Postgres, set up a
new server with your saved `.env`:

```bash
./install.sh --existing-env=/root/saved.env
```

The steps are in "Dead server" in section 4 of the
[setup guide](setup-guide.md#dead-server-a-new-server-for-an-existing-install).
A bundled database is lost with its server's disk: restore a snapshot of that
disk instead.

## Moving from the bundled database to an external Postgres

A pilot, or an install that started on the bundled database, moves its data
to an external Postgres before it becomes production. Plan a maintenance
window: the CRM is down while the data is copied, which takes longer the
bigger the database is. Valkey can stay in its bundled container.

1. **Prepare the external database**, Postgres 17 or newer, as in
   "Preparing a managed database" in the
   [setup guide](setup-guide.md#preparing-a-managed-database): create the
   database as the provider's admin user, allow this server's IP, turn on
   automated backups and PITR. Put the provider's CA certificate into
   `certs/`, for example `certs/db-ca.crt`, readable by the containers:

   ```bash
   chmod 644 certs/db-ca.crt
   ```

   Skip the CA file when the provider's certificate chains to a public CA
   (Azure): use `system` below instead.

2. **Stop the app, keep the bundled database running:**

   ```bash
   docker compose -f docker-compose.on-premise.yml stop
   docker compose -f docker-compose.on-premise.yml up -d --wait postgres
   ```

3. **Dump the database** into two files. The `whatsapp` schema (the linked
   WhatsApp numbers) belongs to its own role, so it's copied separately. With
   it, linked WhatsApp numbers stay linked.

   ```bash
   mkdir -m 700 db-move
   docker compose -f docker-compose.on-premise.yml exec -T postgres pg_dump -U player_pulse -d player_pulse -Fc --no-owner --no-acl --exclude-schema=whatsapp > db-move/main.dump
   docker compose -f docker-compose.on-premise.yml exec -T postgres pg_dump -U player_pulse -d player_pulse -Fc --no-owner --no-acl --schema=whatsapp > db-move/whatsapp.dump
   ```

   The files hold players' personal data: the folder is readable only by your
   user.

4. **Point `.env` at the external database.** Fill in these lines (they're
   in `.env`, empty):

   ```
   DB_HOST=<host from your provider>
   DB_PORT=<port from your provider>
   DB_SSLMODE=verify-full
   DB_CA_CERT=certs/db-ca.crt
   DB_ADMIN_USER=<the provider's admin user that created the database>
   ```

   Leave `DB_USER` and `DB_PASSWORD` as they are for now.

5. **Create the app's roles on the external database.** It asks for the admin
   user's password (or reads it from `PGPASSWORD`) and doesn't store it. The
   admin user must be able to grant `pg_monitor` (see "Preparing a managed
   database" in the setup guide):

   ```bash
   ./postgres/apply-roles.sh docker-compose.on-premise.yml
   ```

   It ends with `Roles applied to player_pulse.`

6. **Restore the two files** into the external database, as the app's roles,
   with the bundle's own Postgres image. Set `DB` to your values first; with
   `DB_CA_CERT=system`, use `sslrootcert=system`:

   ```bash
   PG_IMAGE="$(docker inspect -f '{{.Config.Image}}' "$(docker compose -f docker-compose.on-premise.yml ps -q postgres)")"
   DB="host=<DB_HOST> port=<DB_PORT> dbname=player_pulse sslmode=verify-full sslrootcert=/certs/db-ca.crt"

   PGPASSWORD="$(grep '^DB_OWNER_PASSWORD=' .env | cut -d= -f2-)" \
     docker run --rm -i -e PGPASSWORD -v "$PWD/certs:/certs:ro" "$PG_IMAGE" \
     pg_restore --no-owner --no-acl --role=pp_owner --exit-on-error -d "$DB user=pp_owner" < db-move/main.dump

   PGPASSWORD="$(grep '^DB_WHATSAPP_PASSWORD=' .env | cut -d= -f2-)" \
     docker run --rm -i -e PGPASSWORD -v "$PWD/certs:/certs:ro" "$PG_IMAGE" \
     pg_restore --no-owner --no-acl --role=pp_whatsapp --schema=whatsapp --exit-on-error -d "$DB user=pp_whatsapp" < db-move/whatsapp.dump
   ```

   If a `pg_restore` stops with an error, fix the cause, drop and create the
   database again as the admin user, and repeat from item 5.

7. **Run the roles script once more**, so the app's roles get the restored
   tables, then refresh the planner statistics (lists are slow for a while
   without them):

   ```bash
   ./postgres/apply-roles.sh docker-compose.on-premise.yml

   PGPASSWORD="$(grep '^DB_OWNER_PASSWORD=' .env | cut -d= -f2-)" \
     docker run --rm -i -e PGPASSWORD -v "$PWD/certs:/certs:ro" "$PG_IMAGE" \
     vacuumdb --analyze-only --schema=public -d "$DB user=pp_owner"
   ```

8. **Switch the app over.** Stop the bundled database, remove `bundled-db`
   from `COMPOSE_PROFILES` in `.env` (keep the other entries, e.g.
   `COMPOSE_PROFILES=bundled-redis,monitoring`), and start:

   ```bash
   docker compose -f docker-compose.on-premise.yml stop postgres
   docker compose -f docker-compose.on-premise.yml up -d --wait --remove-orphans
   ```

9. **Check:** log in, open a few players (their names show, so the keys
   work), open a WhatsApp chat, and check that every service is healthy with
   `docker compose -f docker-compose.on-premise.yml ps`.

Until you delete it, the bundled database is your way back: stop the app,
empty `DB_HOST` and the other lines from item 4, add `bundled-db` back to
`COMPOSE_PROFILES`, and start again. Everything written after the move is
then lost.

**Once you're sure** (a week or two of normal use), delete the bundled
database and the dump files. Both hold players' personal data:

```bash
docker compose -f docker-compose.on-premise.yml --profile bundled-db rm -f postgres
docker volume ls --filter name=postgres_data
docker volume rm <the name it shows, e.g. player-pulse_postgres_data>
rm -r db-move
```

Then empty `DB_USER=` and `DB_PASSWORD=` in `.env` (keep the lines). The
pre-update dumps in `backups/` belong to the bundled database too: delete them
as well.

## Rehearse a restore twice a year

A backup you've never restored is a hope. Twice a year, restore into an
**isolated environment** and check it works:

- [ ] A separate VM and a separate database, with **no outbound access** to
      your mail, SMS, telephony and WhatsApp providers or your game platform,
      so the copy never contacts a player or pushes anything.
- [ ] The database restored from your real backups: a PITR restore into a new
      instance, or a disk snapshot / pre-update dump.
- [ ] A **copy** of your saved `.env` for the rehearsal, never the original.
      In the copy only, point `DB_HOST` and `DB_PORT` (and `DB_CA_CERT`) at
      the restored database, and give the `S3_*` settings a read-only key or
      a copy of the bucket. The saved `.env` names your production database
      and bucket: an install started from it unchanged runs its migrations
      against production and starts a second set of workers on live data.
- [ ] Check from the VM that the production database is **not** reachable
      (for example `nc -zv <production DB_HOST> 5432` fails).
- [ ] The install set up from that copy
      (`./install.sh --existing-env=<the copy>` for an external database), of
      the same version.
- [ ] Log in, open a few players: names and phone numbers show, so the keys
      in the saved `.env` match the data.
- [ ] Open a few uploaded files (logos, an import report): the bucket is
      reachable and the files are there.
- [ ] Write down how long it took, against your RTO.
- [ ] Delete the environment afterwards: it holds players' personal data.
