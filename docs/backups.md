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
| S: the bundled database                                       | up to a day: everything since the last nightly dump (less with disk snapshots) | about 30 minutes, more for a big database |
| M: an external Postgres with point-in-time recovery           | up to 5 minutes                                   | about an hour                   |
| L: an external Postgres with a standby and point-in-time recovery, 2+ app servers | seconds                       | minutes, when a server is lost  |

Bad data (a wrong import, a mistaken mass change) is undone with
point-in-time recovery to just before it, on an external Postgres, or with
the last nightly dump before it, on the bundled database.

## External Postgres

Backups are your provider's job (or your DBA's). In the provider's console,
turn on **automated backups** and **point-in-time recovery** (PITR), and check
how long backups are kept. There is no nightly backup service with an
external Postgres: `.env` has `BACKUP_NIGHTLY=false`.

Before an update's migrations, `update.sh` asks you to confirm that PITR is
on (or that you took a snapshot), then prints the exact UTC time just before
the migrations. The same time is in `.update_log`, as `restore=` on the line
of that update.

## Bundled database

The bundled database keeps one copy of the data, on one disk. Three things
protect it:

- **The nightly backup** (below): a dump every night into your S3 bucket,
  14 days kept. On by default.
- **Before every update**, `update.sh` writes a dump of the database to
  `backups/`: `pre-update-<from>-to-<to>-<time>.dump`, readable only by you.
  The two newest are kept. If you took your own snapshot of the disk,
  `update.sh --own-snapshot` skips it (on a 1.7.x server, the first update to
  1.8.0 accepts that flag only after you put the 1.8.0 `update.sh` in place;
  see "Updating from 1.7.x to 1.8.0" in the [setup guide](setup-guide.md)).
- **Snapshots of the server's disk**, if your cloud provider or hypervisor
  offers them: they bring back the whole server at once.

For production, move to an external Postgres (below).

A dump holds players' personal data. If you copy one off the server, keep it
encrypted and apart from `.env`. A dump never holds `.env`: keep that copy
apart, as above.

### Nightly backup

Two services of the bundled database do it:

- `backup` dumps the database once a day at `BACKUP_TIME_UTC` (03:00 UTC by
  default) into a Docker volume on this server;
- `backup_upload` sends the finished dump to your bucket (`S3_BUCKET`), under
  `backups/db/<UTC time>-<version>.dump`, then deletes it from the server.
  Dumps there older than 14 days are deleted after each good upload.

It is on by default (`BACKUP_NIGHTLY=true`, or no such line, in `.env`). The
CRM keeps serving while the dump runs.

**Disk:** while a dump is written and uploaded, the server needs free disk
for one dump (usually much smaller than the database). `backup` checks the
free space against the database size first and skips the night, with an
error in its log, when it doesn't fit. Your bucket holds about 14 dumps.

#### Turn it off

If you take your own backups, set this in `.env`:

```
BACKUP_NIGHTLY=false
```

then apply it:

```bash
docker compose -f docker-compose.on-premise.yml up -d
```

Both services then stay idle. The `worker` service reports the backup as
off, so the `BackupDumpTooOld` alert stops.

#### Change the time

Set `BACKUP_TIME_UTC=HH:MM` (UTC, a quiet hour) in `.env`, then run the same
`up -d` command. A night missed while the server was off is not made up: the
next dump runs at the next set time.

#### Check it

The day after an install or a change, read the upload's log:

```bash
docker compose -f docker-compose.on-premise.yml logs --tail 20 backup_upload
```

It shows the object stored and the old dumps deleted. With monitoring on,
the dashboard **App: Platform** has the panel "Nightly backup" with the hours
since the last good dump. Errors of the dump itself are in
`docker compose -f docker-compose.on-premise.yml logs --tail 20 backup`.

#### When it alerts

With monitoring on, the critical alert `BackupDumpTooOld` fires when the last
good dump is older than 26 hours, or when nightly runs exist and none
succeeded. A fresh install gets no alert until 26 hours pass without any run.
Read both logs above: the usual causes are a full disk (free some space),
wrong `S3_*` settings or a bucket that refuses writes (the doctor's
[PP-S3-001](checks.md#pp-s3-001)).

#### Who can read the dumps

Anyone with access to the bucket can download them. Keep the bucket private
and its keys limited to it ("Preparing Object Storage" in the
[setup guide](setup-guide.md#preparing-object-storage)). The players'
personal data fields stay encrypted in a dump with `PII_MASTER_KEY`, which no
dump holds. The rest is readable: amounts, notes, history, and the session
keys of the linked WhatsApp numbers. Someone with a dump can act as those
numbers until they are unlinked. If a dump leaks, unlink every WhatsApp number
on the phone (Linked devices) and link it again in the CRM.

The same S3 keys (`S3_ACCESS_KEY_ID`, `S3_SECRET_ACCESS_KEY`) are in `.env`
and in every app container, and they can also delete or overwrite the dumps.
So a leak of `.env`, or an attacker on the server, could remove your only
copy off the server. Protect the dumps on the bucket's side:

- turn on **versioning** for the bucket, so a deleted or overwritten dump can
  still be recovered for a while (keep old versions for at least 14 days);
- or, where your provider offers it, **object lock** (retention) on the
  `backups/db/` prefix, so a dump can't be deleted before its retention ends;
- or copy the dumps on to a second bucket or account whose keys aren't on
  this server (your provider's replication, or `rclone sync` from elsewhere).

#### Get a dump back

Download the dump you need from `backups/db/` in your bucket, with your
storage provider's console or any S3 client (`aws s3 cp`, `s3cmd`,
`rclone`), and copy it to the server. Then restore it with `restore.sh`
(below).

## Restore

Every way back ends the same: the CRM starts on the restored data, and
everything entered after the restore point is lost. `restore.sh` does the
steps in order and stops with the next command when one fails.

### With restore.sh (bundled database)

From a nightly dump or a pre-update dump, on the version that is installed:

```bash
./restore.sh --dump backups/pre-update-1.7.0-to-1.8.0-20270115T020000Z.dump
```

(Use your own file: one from `backups/`, or a nightly dump you downloaded.)
It reads the time the dump was taken from the file, shows it and asks before
it changes anything (`--yes` skips the question). Then it:

1. stops the CRM's services and the nightly backup;
2. sets the current database aside (renamed `<DB_NAME>_pre_restore`) and
   creates the database again from the dump;
3. applies the database roles;
4. brings the database up to the installed version, when the dump is older
   (the migrations run as in an update);
5. runs the after-restore checks (`player-pulse restore`, [codes](checks.md#after-a-restore-rst));
6. starts the CRM and checks every service reports in (`player-pulse verify`);
7. records the restore in `.update_log` and prints what to do by hand
   ("After a restore", below).

Everything entered after the dump was taken is lost. The CRM is stopped from
step 1 to step 6: minutes for a database of a few GB, longer for a big one.
Use a dump of the installed version or an older one. Before it changes
anything, `restore.sh` reads the dump's schema version and refuses a dump
from a newer version (install the version the data came from, then restore)
and a dump taken during a failed migration (use an older one). This holds
after a live rollback too: the nightly dumps taken while the database was
newer are refused until you run the update again; the restore point from
before that update is accepted.

The restore needs free disk for a second copy of the database: the database
from before the restore is kept, unchanged, until the restore finished, and
dropped then. `restore.sh` checks the free space before it changes anything
and refuses when it is short. If a step fails, the old database is still
there; run the same command again once fixed, or put it back (below).

#### Putting the database from before a restore back

When a restore failed and you want the old data back instead, with the CRM
stopped (`<DB_USER>` and `<DB_NAME>` from `.env`):

```bash
C="docker compose -f docker-compose.on-premise.yml"
$C exec -T postgres dropdb --force --if-exists -U <DB_USER> <DB_NAME>
$C exec -T postgres psql -U <DB_USER> -d postgres -c 'ALTER DATABASE "<DB_NAME>_pre_restore" RENAME TO "<DB_NAME>"'
$C exec -T postgres psql -U <DB_USER> -d postgres -c 'ALTER DATABASE "<DB_NAME>" WITH ALLOW_CONNECTIONS true'
$C up -d --wait
```

After `restore.sh`, `update.sh --rollback` is refused: the previous version
isn't the one the restored data belongs to. Update again instead.

### From a pre-update dump (bundled database)

To go back to the version that ran **before** an update, with its pre-update
dump. A pre-update dump goes back together with the version it was taken on:
the `<from>` in its file name. `update.sh` prints these steps itself when an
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
   prints, not a plain `docker compose -f docker-compose.on-premise.yml up -d`:
   see "Rolling back" in the [setup guide](setup-guide.md).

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
   - on the installed version (bad data): run `restore.sh` with the time you
     recovered to. It checks the recovered database, brings it up to this
     version if it is older, runs the after-restore checks and starts the
     CRM, as in "With restore.sh" above:

     ```bash
     ./restore.sh --pitr-time 2027-01-15T09:30:00Z
     ```

Everything written after the restore time is lost.

### From a disk snapshot (bundled database)

Restore the snapshot of the server's disk with your cloud provider or
hypervisor. It brings the server back as it was, the installed version
included, so `restore.sh` isn't needed. Check that everything runs, then run
the doctor ([Check codes](checks.md)):

```bash
docker compose -f docker-compose.on-premise.yml ps -a
docker compose -f docker-compose.on-premise.yml run --rm tools ./player-pulse doctor --roles api,connector,webhooks,worker,import
```

### Dead server (external Postgres)

When the server is lost and the database is an external Postgres, set up a
new server with your saved `.env`:

```bash
./install.sh --existing-env=/root/saved.env
```

The steps are in "Dead server" in section 4 of the
[setup guide](setup-guide.md#dead-server-a-new-server-for-an-existing-install).
The installer reads the database's state first and changes nothing when it
doesn't fit: a database with no schema (the wrong database), a migration that
stopped halfway, a database newer than the bundle, or a bundle newer than the
old server whose update needs the app stopped (install the old server's
version, then update).

### Dead server (bundled database)

When the server is lost with the bundled database on its disk, set up a new
server from the latest dump and the saved `.env`. The target is 30 minutes.

1. Download the latest nightly dump from `backups/db/` in your bucket (see
   "Get a dump back" above), or take the newest pre-update dump you kept.
2. Prepare the new server as in sections 2 and 3 of the
   [setup guide](setup-guide.md), with the **same version** the old server
   ran. To move to a newer version, finish these steps first, then run
   `./update.sh <version>`: the update adds the `.env` keys a newer release
   needs and runs its one-time steps, and the installer doesn't. Copy the saved
   `.env` and the dump to it, for example to `/root/saved.env` and
   `/root/pp-20270115T030000Z-1.8.0.dump`, readable only by you.
3. Run the installer with both:

   ```bash
   ./install.sh --existing-env=/root/saved.env --restore-dump=/root/pp-20270115T030000Z-1.8.0.dump
   ```

   It sets up the server from the saved `.env` and restores the dump with
   `./restore.sh`, then prints the time the data goes back to.
4. Point DNS (or your reverse proxy) at the new server and set up the reverse
   proxy as in section 6 of the setup guide.

If the restore step fails, fix the cause it prints and retry the restore
alone:

```bash
./restore.sh --dump /root/pp-20270115T030000Z-1.8.0.dump
```

Never `./install.sh --resume` once the restore was reached: it refuses.
`./install.sh --resume --restore-dump=<file>` is only for an install that
failed before the restore step.

### After a restore

`restore.sh` prints these; do them once the CRM runs:

- **Erasures:** player data erased after the restore point is back. Erase it
  again by hand ([PP-RST-001](checks.md#pp-rst-001) says how to find it).
  This stays manual until a later version keeps a log of erasures.
- **WhatsApp:** numbers linked at the restore point may need linking again
  by their owners ([PP-RST-002](checks.md#pp-rst-002)).
- **Files:** files deleted from storage in the last 35 days are still in the
  bucket, so the restored data finds them. Nothing to do.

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
   in `.env`, empty), and turn off the nightly backup of the bundled
   database:

   ```
   DB_HOST=<host from your provider>
   DB_PORT=<port from your provider>
   DB_SSLMODE=verify-full
   DB_CA_CERT=certs/db-ca.crt
   DB_ADMIN_USER=<the provider's admin user that created the database>
   BACKUP_NIGHTLY=false
   ```

   Leave `DB_USER` and `DB_PASSWORD` as they are for now.

5. **Create the app's roles on the external database.** It asks for the admin
   user's password (or reads it from `PGPASSWORD`) and doesn't store it. An
   admin user that can't grant `pg_monitor` gets a warning, not an error (see
   "Preparing a managed database" in the setup guide):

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

8. **Switch the app over.** Stop the bundled database and its backup
   services, remove `bundled-db` from `COMPOSE_PROFILES` in `.env` (keep the
   other entries, e.g. `COMPOSE_PROFILES=bundled-redis,monitoring`), and
   start:

   ```bash
   docker compose -f docker-compose.on-premise.yml stop postgres backup backup_upload
   docker compose -f docker-compose.on-premise.yml up -d --wait --remove-orphans
   ```

9. **Check:** log in, open a few players (their names show, so the keys
   work), open a WhatsApp chat, and check that every service is healthy with
   `docker compose -f docker-compose.on-premise.yml ps`.

Until you delete it, the bundled database is your way back: stop the app,
empty `DB_HOST` and the other lines from item 4, set `BACKUP_NIGHTLY=true`,
add `bundled-db` back to `COMPOSE_PROFILES`, and start again. Everything
written after the move is then lost.

**Once you're sure** (a week or two of normal use), delete the bundled
database and the dump files. Both hold players' personal data:

```bash
docker compose -f docker-compose.on-premise.yml --profile bundled-db rm -f postgres
docker volume ls --filter name=postgres_data
docker volume rm <the name it shows, e.g. player-pulse_postgres_data>
rm -r db-move
```

Then empty `DB_USER=` and `DB_PASSWORD=` in `.env` (keep the lines). The
pre-update dumps in `backups/` and the nightly dumps under `backups/db/` in
your bucket belong to the bundled database too: delete them as well.

## Rehearse a restore twice a year

A backup you've never restored is a hope. Twice a year, restore into an
**isolated environment** and check it works:

- [ ] A separate VM and a separate database, with **no outbound access** to
      your mail, SMS, telephony and WhatsApp providers or your game platform,
      so the copy never contacts a player or pushes anything.
- [ ] Your real backups: a PITR restore into a new instance (external
      Postgres), or the latest nightly dump or a pre-update dump (bundled
      database).
- [ ] A **copy** of your saved `.env` for the rehearsal, never the original.
      In the copy only: for an external Postgres, point `DB_HOST` and
      `DB_PORT` (and `DB_CA_CERT`) at the restored database; for the bundled
      database, keep `DB_HOST` empty. In both, give the `S3_*` settings a copy of the bucket
      with its own key (the install's checks write and delete a test object,
      so a read-only key stops them), and set `BACKUP_NIGHTLY=false`. The
      saved `.env`
      names your production database and bucket: an install started from it
      unchanged runs its migrations against production, starts a second set
      of workers on live data, and uploads its own nightly dumps among yours.
- [ ] Check from the VM that the production database is **not** reachable
      (for example `nc -zv <production DB_HOST> 5432` fails).
- [ ] The install set up from that copy, of the same version: with
      `./install.sh --existing-env=<the copy>` for an external database, or
      `./install.sh --existing-env=<the copy> --restore-dump=<the dump>` for
      the bundled database (it runs `restore.sh`).
- [ ] The installer (and `restore.sh`, bundled database) ended with every
      service reporting in, and the doctor
      shows no problem ([Check codes](checks.md)).
- [ ] Log in, open a few players: names and phone numbers show, so the keys
      in the saved `.env` match the data.
- [ ] Open a few uploaded files (logos, an import report): the bucket is
      reachable and the files are there.
- [ ] Write down how long it took, against your RTO.
- [ ] Delete the environment afterwards: it holds players' personal data.
