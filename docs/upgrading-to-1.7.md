# Upgrading from bundles before 1.7.0

This page moves an installation of bundle 1.0–1.6 to bundle **1.7.0**. It's a
one-time move. After it, updates are `./update.sh <version>` again, as in
section 10 of the [setup guide](setup-guide.md).

> **Use the new `update.sh` for this move (step 3), not your current one, and
> don't run `git pull` first.** Step 3 explains why.

What changes:

- The app connects to the database with its own limited roles instead of the
  database superuser.
- The app's ports (CRM, super admin, API, connector, adapters) stop listening
  on public interfaces. They listen only on `127.0.0.1`, or on a private IP
  you choose.
- The bundled MinIO containers are removed. Your files must be in your own S3
  bucket first (step 1).
- Each container gets only the settings it needs, and the database and Redis
  have no route to the internet.
- The database and Redis keep running in the bundled containers, now behind
  the `bundled-db` and `bundled-redis` profiles. The bundled database is meant
  for evaluation (no backups, no high availability): once 1.7.0 works, move
  to a managed Postgres, see step 9.

If a newer version than 1.7.0 is listed on the
[releases page](https://github.com/Moai-Team-LLC/player-pulse-on-premise/releases),
use it in place of `1.7.0` in every command below.

Run every command on the server, in the Player Pulse folder (the one with
`.env`), unless a step says otherwise.

---

## 1. Before you start

- **A maintenance window of about 15 minutes.** The CRM is down for 1–2
  minutes of it, while the services restart.
- **Access to your reverse proxy config** (nginx, Caddy, a load balancer).
  Open it now and look at where it sends traffic (`proxy_pass` in nginx):
  - `127.0.0.1:<port>`: nothing to change.
  - `localhost:<port>`: change it to `127.0.0.1:<port>` now, and reload the
    proxy. `localhost` can resolve to `::1`, and 1.7.0 listens on IPv4 only.
  - this server's **public** IP, with the proxy **on this server**: change it
    to `127.0.0.1:<port>` now, and reload the proxy. Your current version
    listens on `127.0.0.1` too, so the site keeps working, and nothing
    breaks during the update.
  - the proxy is **on another machine**: note this server's **private** IP
    (`ip -4 addr`). The update asks for it. If the proxy connects to this
    server's public IP today, point it at the private IP now, and reload the
    proxy. Your current version listens on every interface, so the private
    IP already works, and nothing breaks during the update.
- **Your files in your own S3 bucket.** Check with
  `grep '^S3_ENDPOINT=' .env`. If it prints `http://minio:9000` (the default
  before 1.7.0), the files are still in the bundled MinIO container, and
  `update.sh` stops. Create a bucket (setup guide, "Preparing Object
  Storage"), copy the files into it while MinIO still runs (for example with
  [rclone](https://rclone.org/)), and point the `S3_*` values in `.env` at
  it. Contact us if you'd like help.
- **Docker Compose 2.20 or newer.** Check with `docker compose version`.
- **python3 on the server.** The update uses it to set the passwords of the
  new database roles. Check with `python3 --version`; if it's missing,
  install it from your package manager (`sudo apt install python3`).
- **A way to take a snapshot of this server's disk**, in your cloud provider's
  console (or your virtualisation platform). The database runs on this
  server, and the snapshot you take right before the update is your way back
  (step 8). The update asks you to confirm it.

## 2. Check your version

```bash
cat .bundle_version
```

- The file exists: this installation is already on 1.7.0 or newer, so this
  page isn't for it. Update as usual (setup guide, section 10).
- `No such file or directory`: an installation before 1.7.0. Find its
  version:

  ```bash
  grep -o 'backend-on-premise:[0-9.]*' docker-compose.on-premise.yml | head -n1
  ```

  | It prints                  | Bundle  | Next                                     |
  | -------------------------- | ------- | ---------------------------------------- |
  | `backend-on-premise:1.5.0` | 1.6.0   | step 3                                   |
  | `backend-on-premise:1.4.0` | 1.5.0   | step 3                                   |
  | anything older             | < 1.5.0 | first move to 1.6.0 (below), then step 3 |

  For an installation older than 1.5.0, move to 1.6.0 first, with the 1.6.0
  update script (older scripts miss fixes this hop needs):

  ```bash
  curl -fsSL https://raw.githubusercontent.com/Moai-Team-LLC/player-pulse-on-premise/v1.6.0/update.sh -o update.sh
  chmod +x update.sh
  ./update.sh 1.6.0
  ```

  Check that the CRM works, then come back to step 3.

## 3. Get the new update script

**Don't run your current `update.sh` for this move.** It would download the
1.7.0 compose file without setting up the database roles, and the CRM would
go down. **Don't run `git pull` either**: it would replace
`docker-compose.on-premise.yml` before the update runs, so the update
couldn't see your current setup or keep its compose file as your way back.

Download only the new `update.sh`. It downloads the compose file, the
database role files (`postgres/`) and `.env.example` itself.

```bash
curl -fsSL https://raw.githubusercontent.com/Moai-Team-LLC/player-pulse-on-premise/v1.7.0/update.sh -o update.sh
chmod +x update.sh
./update.sh --help
```

The first line must say `Player Pulse update script for bundle 1.7.0`.

In a git clone, `git status` now lists `update.sh` as modified. That's
expected. Leave it as it is.

The guide pages the script mentions (`docs/...`) are on GitHub, under the
`v1.7.0` tag.

## 4. Run the update

```bash
./update.sh 1.7.0
```

What it asks and prints, in order:

1. **`Is your reverse proxy (nginx, Caddy, ...) on this server? [y/n]`**
   - `y`: the app listens on `127.0.0.1` (`BIND_ADDRESS=127.0.0.1` in `.env`).
   - `n`: it asks for **this server's private IP**, the one the proxy connects
     to, and checks that this server has it. The app listens on that IP only.

   Nothing has changed yet. Ctrl-C here stops cleanly.

2. **A box that starts with `This update moves your installation off the setup
of bundles before 1.7.0`**, then `Continue? [y/n]`. Answer `y`.
3. **`The new version's migrations change the database, ...`**, then
   `Is the snapshot taken? [y/n]`. Take a snapshot of this server's disk now, in your provider's
   console, and wait until it's complete. Then answer `y`. This snapshot is
   your way back (step 8).
4. `Fetching compose file for bundle 1.7.0...`, `Downloaded successfully.`
5. `Backed up current compose file to docker-compose.on-premise.yml.bak.`,
   `Moved the old version history to .version_history.pre-1.7` (when there is
   one) and `Kept the old compose file as
docker-compose.on-premise.yml.pre-1.7`. They're kept for the way back.
6. `Replaced docker-compose.on-premise.yml with bundle 1.7.0.` and
   `Added BIND_ADDRESS=... to .env.`
7. `Added new config to .env:` followed by a list: the passwords of the new
   database roles (generated), the managed database and Redis settings
   (`DB_HOST`, `REDIS_HOST`, ..., left blank: blank means the bundled
   containers), and `ALLOW_PRIVATE_WEBHOOK_URLS=true` (lets the bonus webhook
   reach a game platform on your private network). There's nothing for you
   to fill in.
8. `Added bundled-db bundled-redis to COMPOSE_PROFILES in .env`: the database
   and Redis keep running in the bundled containers, with your data.
9. `Pulling new images...`: a few minutes, depending on your connection. The
   CRM is still running.
10. `Updating database roles...`: creates the roles and gives them your
    tables. The CRM is still running. If this step fails with a lock timeout
    (`canceling statement due to lock timeout`) because the database is busy,
    re-run the same `./update.sh 1.7.0`: nothing is half-applied.
11. `Restarting services and waiting until they're healthy (up to 5
minutes)...`: the downtime starts here. Database migrations run, the
    MinIO containers are removed.
12. `Update to 1.7.0 complete. All services are healthy.` and a list of
    `Next steps`, which the steps below cover.

If it stops earlier, the message says what happened, whether anything was
changed, and the command to run next. Until item 11, the running version
isn't touched.

## 5. Check

- Log in to the CRM through your domain with your usual account.
- Open a page with a logo or an uploaded file. It loads from your S3 bucket.
- On the server, every service shows `running`, most with `(healthy)`, and
  `migrations` shows `exited (0)`:

  ```bash
  docker compose -f docker-compose.on-premise.yml ps -a
  ```

- From **another** machine, the app ports no longer answer (replace the IP
  with your server's public IP):

  ```bash
  nc -zv -w3 <server-ip> 3000 3001 8000-8005 9000 9001 5432 6379   # should all fail
  nc -zv -w3 <server-ip> 80 443                                    # should connect
  ```

  "Connection refused" and "timed out" both mean closed. On macOS, add `-G 3`.

If the site doesn't load but the services are healthy, your proxy still points
at the public IP: step 6.

## 6. Point your reverse proxy at the new address

If you changed the proxy in step 1, only the firewall item for a proxy on
another machine is left.

- **Proxy on this server**, pointing at the server's public IP: change every
  `proxy_pass http://<public-ip>:<port>` to `proxy_pass http://127.0.0.1:<port>`,
  then `sudo nginx -t && sudo systemctl reload nginx`.
- **Proxy on another machine**: if it still connects to this server's public
  IP, point it at the private IP you gave in step 4, and reload it. In your
  cloud firewall or network, allow the app ports on that IP only from the
  proxy.
  Docker opens published ports past `ufw`/`firewalld` on this server, so a
  host firewall alone doesn't protect them. Setup guide, section 6 "Reverse
  proxy on another machine", has the details (`TRUSTED_PROXIES` too).

Then repeat the checks in step 5.

## 7. Clean up, once everything works

Wait until you're sure you won't go back to your previous version (a week or
two of normal use).
Nothing here is needed for the CRM to work, and the scripts never delete it
for you.

1. The MinIO data volume. Its name starts with your Compose project name,
   usually this folder's name:

   ```bash
   docker volume ls --filter name=minio_data
   docker volume rm <the name it shows, e.g. player-pulse-on-premise_minio_data>
   ```

2. The MinIO images:

   ```bash
   docker image ls | grep -i minio
   docker image rm <each image it shows, e.g. bitnamilegacy/minio:latest>
   ```

3. The files kept for the way back:

   ```bash
   rm -f docker-compose.on-premise.yml.pre-1.7 docker-compose.on-premise.yml.bak .version_history.pre-1.7
   ```

4. The disk snapshot taken before the update, in your provider's console.

There's no old Docker network to remove: 1.7.0 keeps using it.

If `.env` still has a value in `BOOTSTRAP_SUPER_ADMIN_PASSWORD=`, empty it
(keep the line). It was only used on the very first start.

## 8. If something goes wrong

You can retry `./update.sh 1.7.0` after fixing what it reported. The setup
guide's section 11 lists the common stops. A retry asks to confirm the
snapshot again: answer `y`, the snapshot from your first run is still your
way back.

If it failed at item 11 (services not healthy), the database is already on
1.7.0, and your previous version can't start on it. Either fix the cause and
retry, or go back as below.

To go back to your previous version, restore the disk snapshot taken in step
4, in your provider's console. **Everything written to the CRM after the
update is lost.** The files in your S3 bucket aren't touched by the update or
by this restore. Files uploaded after the update stay in the bucket, unused.

The snapshot brings back the database and this folder as they were before the
update. If your snapshot covered only the disk with Docker's data, and not
this folder, also put the previous compose file, update script and version
history back:

```bash
docker compose -f docker-compose.on-premise.yml stop
cp docker-compose.on-premise.yml.pre-1.7 docker-compose.on-premise.yml
curl -fsSL https://raw.githubusercontent.com/Moai-Team-LLC/player-pulse-on-premise/v<your previous version>/update.sh -o update.sh
chmod +x update.sh
rm -f .bundle_version .version_history
if [ -f .version_history.pre-1.7 ]; then mv .version_history.pre-1.7 .version_history; fi
docker compose -f docker-compose.on-premise.yml up -d --remove-orphans
```

The previous version publishes its ports on every interface again (3000,
3001, 8000–8005, and MinIO's 9000 and 9001). Until you move to 1.7.0 again,
block them in your cloud firewall, allowing only 22, 80 and 443.

If you're unsure at any point, stop and contact us (setup guide, section 12).

## 9. Moving to a managed database

After the update, the CRM still runs on the bundled Postgres container. It's
meant for evaluation: it has no backups and no high availability. Once 1.7.0
works, move the data to a managed Postgres. Plan a maintenance window: the
CRM is down while the data is copied, which takes longer the bigger the
database is. Redis can stay in its bundled container.

The commands use the default `DB_USER` and `DB_NAME` (`player_pulse`); if
`.env` has other values, use those.

1. **Prepare the managed database**, Postgres 17 or newer, as in the setup
   guide, "Preparing a managed database": create the database as the
   provider's admin user, allow this server's IP, turn on automated backups.
   Put the provider's CA certificate into `certs/`, for example
   `certs/db-ca.crt`, readable by the containers:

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

3. **Dump the database** into two files. The `whatsapp` schema (the WhatsApp
   adapter's linked numbers) belongs to its own role, so it's copied
   separately. With it, linked WhatsApp numbers stay linked.

   ```bash
   mkdir -m 700 db-move
   docker compose -f docker-compose.on-premise.yml exec -T postgres pg_dump -U player_pulse -d player_pulse -Fc --no-owner --no-acl --exclude-schema=whatsapp > db-move/main.dump
   docker compose -f docker-compose.on-premise.yml exec -T postgres pg_dump -U player_pulse -d player_pulse -Fc --no-owner --no-acl --schema=whatsapp > db-move/whatsapp.dump
   ```

   The files hold players' personal data: the folder is readable only by your
   user.

4. **Point `.env` at the managed database.** Fill in these lines (the update
   added them, blank):

   ```
   DB_HOST=<host from your provider>
   DB_PORT=<port from your provider>
   DB_SSLMODE=verify-full
   DB_CA_CERT=certs/db-ca.crt
   DB_ADMIN_USER=<the provider's admin user that created the database>
   ```

   Leave `DB_USER` and `DB_PASSWORD` as they are for now.

5. **Create the app's roles on the managed database.** It asks for the admin
   user's password (or reads it from `PGPASSWORD`) and doesn't store it:

   ```bash
   ./postgres/apply-roles.sh docker-compose.on-premise.yml
   ```

   It ends with `Roles applied to player_pulse.`

6. **Restore the two files** into the managed database, as the app's roles.
   Set `DB` to your values first; with `DB_CA_CERT=system`, use
   `sslrootcert=system`:

   ```bash
   DB="host=<DB_HOST> port=<DB_PORT> dbname=player_pulse sslmode=verify-full sslrootcert=/certs/db-ca.crt"

   PGPASSWORD="$(grep '^DB_OWNER_PASSWORD=' .env | cut -d= -f2-)" \
     docker run --rm -i -e PGPASSWORD -v "$PWD/certs:/certs:ro" postgres:18-alpine \
     pg_restore --no-owner --no-acl --role=pp_owner --exit-on-error -d "$DB user=pp_owner" < db-move/main.dump

   PGPASSWORD="$(grep '^DB_WHATSAPP_PASSWORD=' .env | cut -d= -f2-)" \
     docker run --rm -i -e PGPASSWORD -v "$PWD/certs:/certs:ro" postgres:18-alpine \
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
     docker run --rm -i -e PGPASSWORD -v "$PWD/certs:/certs:ro" postgres:18-alpine \
     vacuumdb --analyze-only --schema=public -d "$DB user=pp_owner"
   ```

8. **Switch the app over.** Stop the bundled database, remove `bundled-db`
   from `COMPOSE_PROFILES` in `.env` (keep the other entries, e.g.
   `COMPOSE_PROFILES=bundled-redis,mailgun`), and start:

   ```bash
   docker compose -f docker-compose.on-premise.yml stop postgres
   docker compose -f docker-compose.on-premise.yml up -d --wait --remove-orphans
   ```

9. **Check** as in step 5: log in, open a few players, and check that every
   service is healthy.

Until you delete it, the bundled database is your way back: stop the app,
empty `DB_HOST` and the other lines from item 4, add `bundled-db` back to
`COMPOSE_PROFILES`, and start again. Everything written after the move is
then lost.

**Once you're sure** (a week or two of normal use), delete the bundled
database and the dump files. Both hold players' personal data:

```bash
docker compose -f docker-compose.on-premise.yml rm -f postgres
docker volume ls --filter name=postgres_data
docker volume rm <the name it shows, e.g. player-pulse-on-premise_postgres_data>
rm -r db-move
```

Then empty `DB_USER=` and `DB_PASSWORD=` in `.env` (keep the lines).
