# Bundle test harness

One command proves the bundle's scripts end to end on real containers: install, update from 1.7.0, rollback,
automatic rollback, failed migrations, restore, the nightly backup, offline install, dead server and monitoring. No
real licence, provider
account or GitHub release is needed. Nothing in `tests/` ships: `release/package.sh` leaves it out of the archive.

## Running

On a developer machine (macOS, or any host that isn't Linux):

```bash
tests/in-dind.sh all                 # or one or more scenario names
```

`in-dind.sh` starts a privileged `docker:29.8.2-dind` container with its own Docker daemon, mounts this
repository and the backend checkout read-only, installs the test tools in it, and runs `tests/run.sh` there.
Your own containers, images and the player-pulse dev stack are never touched. With
`PP_TEST_DIND_VOLUME=<volume>` the inner Docker's data and the build are kept in that volume, so a re-run reuses
the images while they are current (see `PP_TEST_WORK` below); remove the volume with `docker volume rm <volume>`
when done. The inner daemon listens on its unix socket only, never on TCP.

On a Linux Docker host (the W4 CI runner):

```bash
tests/run.sh all
```

It needs `docker` (Engine 24+, Compose 2.20+), `git`, `curl`, `jq`, `openssl`, GNU `tar`, `sha256sum`,
`unzip` and `timeout`. Every image it tags carries the label `pp-test.harness=1`: it refuses to tag over an image
of the same name without that label, and `offline-install` removes only labelled images. `in-dind.sh` brings all
of it.

Every scenario prints `PASS <name>` or `FAIL <name>` (with the failing command's output), the run prints its
wall time and ends with `ALL PASS`, or exits 1.

| Env | Default | |
|---|---|---|
| `BACKEND_DIR` | `../player-pulse` | the backend checkout the images are built from |
| `BACKEND_REF` | `dev` | the backend commit of the `1.8.0-test` image |
| `BACKEND_LEGACY_REF` | `origin/release/1.6.0` | the commit of the 1.7-era backend image |
| `PP_TEST_WORK` | a new temp dir | keep the work directory here. A re-run reuses its images only while they are current: built from the same `BACKEND_REF` and `BACKEND_LEGACY_REF` commits, a licence valid for more than a day, every backend image still on this Docker; otherwise it rebuilds them. The bundles (`install.sh`, `update.sh`, the compose file from the working tree) are rebuilt on every run |
| `PP_TEST_SKIP_BUILD` | `0` | `1`: never rebuild the images; stop with the reason when the ones in `PP_TEST_WORK` aren't current |

## What is built (`build-images.sh`)

- A throwaway licence keypair (`cmd/license keygen`, run in the backend Dockerfile's own `deps` stage) and a
  30-day licence. Kept in the run's work directory only (0600), never printed, passed to the scripts only
  through `install.sh --secrets-file` (a 0600 file) or `.env`, never on a command line.
- The backend image from `BACKEND_REF` (`git archive`, no worktree), built with the test public key, tagged
  `…/player-pulse-backend-on-premise:1.8.0-test`.
- The 1.7-era backend from `BACKEND_LEGACY_REF`, tagged `…:1.6.0`, the tag the 1.7.0 compose runs.
- `1.8.1-next`: the 1.8.0-test backend under another tag, a healthy later version for a second update.
- Later test releases. The image declares which migrations stop the app and which are single-transaction
  (`database/migrations/manifest.go`, read by `player-pulse migrate status`), so each is its own build of a copy of
  the backend source with extra migrations (extra1 = the highest migration + 1, extra2 = + 2):
  - `1.8.1-live`: extra1 valid, single-transaction (a live update that migrates);
  - `1.8.1-livepart`: extra1 valid and slow (4 s), extra2 valid and a stop migration (the live part, then the stop);
  - `1.8.1-managed`: extra1 valid and a stop migration, healthy, and a `roles.sql` that differs from the installed
    one (the managed-database update in `dead-server`, the stopped rollback in `rollback`).
- Failure-injection backends, test only:
  - `1.8.1-broken` (1.8.0-test's migrations) / `-brokenstop` (as `-managed`): `player-pulse healthcheck` always fails;
  - `1.8.1-silent`: every container healthy, but `worker` only sleeps, so `player-pulse verify` fails it;
  - `1.8.1-badmig` (single-transaction), `-badmigundecl` (multi-step), `-badmigstop` (multi-step, stop),
    `-badmigsingle` (single-transaction, stop): extra1 with invalid SQL;
  - `1.8.1-badmigbelow`: an invalid extra1 below a valid stop migration extra2 (it fails in the live part).
- The public frontend 1.6.0 and super-admin 1.3.0 images per test version, and the third-party images from
  `third-party.lock` (upstream, by digest) under the names the compose file uses: each a one-line `FROM` build
  with the harness label, never a bare retag.
- Test bundles from a copy of the working tree (tracked files, uncommitted edits included) with the versions set:
  - `release/package.sh 1.8.0-test --offline`, the full offline bundle;
  - thin variants whose `images.tar` holds only their own product images, for the stopped-mode and failure
    cases. The rest is already on the test Docker.
  - Every archive carries the harness's own `images.lock`, which `package.sh` writes from the images on this Docker
    (the image ID of each); `install.sh` and `update.sh` check the loaded images against it.

Test-only images, pinned in `lib.sh` and `in-dind.sh`: `rustfs/rustfs:1.0.7` (S3), `curlimages/curl:8.23.0`,
`docker:29.8.2-dind`, and `postgres:18-alpine` / `redis:8-alpine` for the 1.7.0 install.

## Scenarios

| Scenario | Proves |
|---|---|
| `fresh-install` | `install.sh --non-interactive --env-copied` with every flag, bundled DB and Valkey, monitoring on: every service healthy; super admin login (`X-App-Version: 1.8.0-test`); app containers read-only, user `10001:10001`, memory-limited, `/tmp` as specified, 100 MB in api's `/tmp` without an OOM kill; the ops port unpublished; `.env` 0600 with no empty generated key; `render-nginx.sh`; the summary's first-tenant step; SCRAM roles and `pp_monitor`; a second `apply-roles.sh` keeps the roles, `pg_monitor` membership and logins and prints no password; `--resume` with an 11-character `BOOTSTRAP_SUPER_ADMIN_PASSWORD` is refused naming the rule, not the value; no password in the output or the logs; no `.env` without `--env-copied`. W2: the install output has the doctor report before "Updating the database schema" (`WARN PP-MIG-002`, no FAIL) and `player-pulse verify` (0 problems) after "Starting services"; `doctor --json` on the running install has no problem, every `PP-KEY` / `PP-MIG` check ok and no secret value of `.env` or the secrets file; the codes of `doctor --list --json` are exactly the `### PP-…` headings of `docs/checks.md`. A second install whose `S3_BUCKET` doesn't exist stops at doctor (`FAIL PP-S3-001`, "Nothing was started"): no `schema_migrations`, no app container |
| `monitoring` | Spec 05 §5: Grafana health, every alert rule provisioned, an `up` series for the 6 roles plus node and postgres, the api's access lines in VictoriaLogs, `ProcessDown` firing within 3 minutes of stopping `worker`, Grafana's phone-home settings off and no `grafana.com` in its log, `GF_SMTP_*` for `MAIL_PROVIDER=smtp`, and two more installs with `MAIL_PROVIDER=mailgun` (`--alert-smtp=skip`: Grafana SMTP off; `--alert-smtp-*`: Grafana uses them). W2 (D-71): every metric name `rules.yml` or a dashboard uses (the extraction of `monitoring/tools/check.sh` step 4) is in VictoriaMetrics after a 404 and a failed login, except the first-use names listed in `FIRST_USE_ONLY` with their reasons, which are only printed; Grafana lists the four app dashboards |
| `offline-install` | `install.sh --offline` with the bundle's images removed first: no pull (Docker's event log), every image loaded, `RELEASE_CHECK=off`; then `images.lock` has a line per image, and an install whose lock names another ID for an image, or has no line for it, is refused naming the image with no container created (W18). W2: the same doctor, verify, safe-to-paste and docs-codes checks as `fresh-install` |
| `upgrade-from-1.7` | A 1.7.0 install (v1.7.0 files, adapters `voiso,mailgun`, a tenant, 3 transactions) updated by 1.8's `update.sh 1.8.0-test --offline`. The image's stop migration (from `migrate status`) makes every update from 1.7.0 a stopped one; the files below it run first while 1.7.0 serves (the live part: 1.7.0 up and the API answering). Stopped (every app role) and stopped (`connector`, `MIGRATE_STOP_ROLES`): 1.8.0-test's doctor before anything stops (no FAIL line, a WARN answered by `--yes`), `player-pulse verify` after the switch with 0 problems, healthy, migrations at the top, the tenant and the 3 transactions kept (ids and every column), the restore-point dump readable, the `.update_log` line, adapter profiles gone, `WEBHOOKS_PORT` = the old Mailgun port, `redis_data` gone, the old Voiso port answering on `webhooks`, the 1.6.0 image kept; exactly the stop list down during the migrate step, and in the `connector` variant the API answering. After each update: `.env` and `.env.pre-1.8.0-test` 0600, `DB_MONITOR_PASSWORD` and `GRAFANA_ADMIN_PASSWORD` generated, `pp_monitor` with a SCRAM verifier in `pg_monitor`, `backups/` 0700 and the dump 0600 (`--yes` still takes the dump). Stopped-all starts with two old dumps and ends with a second update (`1.8.1-next`, doctor and verify again): 2 dumps kept, the postgres, redis, 1.6.0 backend and frontend images that neither version uses removed. `--own-snapshot` on a fresh `backups/`: no dump, exit 0. Without `--env-copied` a non-interactive update stops after `.env` got its new keys (`.env.pre-1.8.0-test` is the old file) and leaves the running 1.7.0 untouched. `MIGRATE_STOP_ROLES="no_such_role"` and an override that fits only 1.8 stop with nothing changed. The hand-off is checked statically (`grep -qx` + `bash -n`) |
| `rollback` | `update.sh --rollback --yes` right after each 1.7.0 → 1.8.0-test update (stopped-all, stopped-connector): 1.7.0 healthy, its `migrations` not run, `.env` and `.bundle_version` restored, no `player-pulse verify` (1.7.0 has no `tools`); the DB at the stop migration − 1, not dirty; tenants and transactions made before and after the update kept, the table converted back; a second rollback refused. On a fresh 1.8.0-test install: `1.8.1-managed` (a stop migration) → `--rollback` migrates down and runs 1.8.0-test's verify with 0 problems; `1.8.1-live` (no stop) → `--rollback` keeps the database ahead ("The database stays as it is"), skips verify, `result=ok` |
| `auto-rollback` | On a fresh 1.8.0-test install. `1.8.1-broken` (healthcheck always fails): live rolls back by itself ("rolled back", `.update_log`), 1.8.0-test verified. `1.8.1-silent` (healthy containers, `worker` silent): verify fails `PP-VER-001` ("Not every role reports"), which drives the same automatic rollback. `1.8.1-brokenstop`: stopped doesn't roll back (`mode=stopped result=unhealthy`, both ways back printed), and `--rollback` brings 1.8.0-test back. A missing S3 bucket: the update to `1.8.1-live` stops at its doctor (`FAIL PP-S3-001`, "The running version was not touched", no migration, no `.update_log` line); with the bucket back the same update passes |
| `migrate-failure` | Spec 07 §3.5 and W2 spec 09, from a fresh 1.8.0-test install: a failing single-transaction file (`1.8.1-badmig`) is marked clean by the binary, the old version serves, `migrate status` not dirty, and the printed re-run gets to the migrations again; a failing single-transaction stop migration (`-badmigsingle`) restarts the old roles with no restore advice; a failing multi-step stop migration (`-badmigstop`): the CRM stays stopped, the printed restore commands, run as written, and `--rollback` bring it back; a bad file below the stop migration (`-badmigbelow`) fails in the live part with nothing stopped and no restore point; a multi-step live failure (`-badmigundecl`) stays dirty with "send this output to support"; the lock and a running migrate container are refused; `1.8.1-livepart` runs the live part while the API answers, then the stop, the restore point and the rest. Only the multi-step case puts `schema_migrations` back by hand |
| `restore` | `./restore.sh` on a bundled install with tenant A, a `pg_dump -Fc` in `backups/`, then tenant B. Refused with exit 1, "Nothing was changed." and tenant B kept: `--pitr-time` on a bundled install, `--non-interactive` without `--yes`, a `*.partial` dump, `.update/plan` present. `--dump backups/manual.dump --yes --non-interactive`: tenant A there, tenant B gone, healthy, `WARN PP-RST-001` and `player-pulse verify` (0 problems) in the output, one `.update_log` line `action=restore … result=ok`. After an update to `1.8.1-live` the same dump restores: the schema is behind, `restore.sh` migrates it up to extra1, `migrate status` current, healthy |
| `backup` | The nightly backup on a bundled install with monitoring: before the first run `worker` exposes `pp_backup_nightly_enabled 1` and no backup timestamp, and the `BackupDumpTooOld` expression returns no series. At `BACKUP_TIME_UTC` (set 2 minutes ahead) `backup` writes the dump and `backup_upload` uploads it: a `backup_runs` row with result ok and a size, the object under `backups/db/` in the harness S3, the spool empty; both backup timestamps within 10 minutes of now (after a `worker` restart) and the expression still empty; the downloaded object restores with `./restore.sh --dump`. `BACKUP_NIGHTLY=false`: both services log "nightly backup is off", no dump at the set time, the gate 0. `update.sh` to `1.8.1-live` stops both before the migrations and runs `backup_upload` on the new image afterwards. A `*.dump.partial` in the spool is removed when `backup` starts and never uploaded |
| `dead-server` | An install against an external Postgres with TLS (self-signed CA, `verify-full`): no `backup` / `backup_upload` service, `BACKUP_NIGHTLY=false`. The project destroyed: a bundle newer than the database (a stop migration pending) is refused untouched; `install.sh --existing-env --env-copied` sets it up again: healthy, the tenant there, `.env` unchanged apart from `TRUSTED_PROXIES`, the time printed; `./restore.sh --pitr-time <now>` runs the external-database flow (exit 0, verify, `action=restore source=pitr`). Then on that managed database: `update.sh` to `1.8.1-managed` (changed `roles.sql`, one stop migration) asks the PITR question, prints the UTC recovery time, writes no dump, applies the roles as the admin user over TLS, migrates, ends `Update to … complete` with exit 0 and `result=ok`; `update.sh --rollback --yes` migrates down and brings `1.8.0-test` back; an update with GitHub unreachable fails fast (W43). A database updated by `1.8.1-live` is refused by `install.sh --existing-env` with 1.8.0-test ("newer than"), no app container. Bundled database: an install with a tenant, its dump and `.env` kept, the server destroyed; `--existing-env` without `--restore-dump` is refused before any container; with `--restore-dump` it comes back through `restore.sh`: healthy, the tenant there, the old super admin logs in, no `initial-admin-password`, the time printed |

## Cleanup guarantee

Every scenario works in its own directory and compose project `pp-test-<scenario>-<pid>`, and its `EXIT` trap
removes that project's containers, volumes and networks (by the `com.docker.compose.project` and
`pp-test.project` labels only) and its directory, pass or fail. After the scenarios, `run.sh` fails the run
if anything labelled with a `pp-test-*` project is left, and removes its temp work directory. `in-dind.sh` then
removes the whole dind container and its data volume. Images built by the harness carry the label
`pp-test.harness=1`.

## Notes

- Preflight accepts only amd64. On an arm64 host the harness builds its images natively and puts a
  test-only `uname` on `PATH` that answers `x86_64` to `uname -m`; the frontends (amd64-only) run emulated.
- Super admins always get the email step-up at login. The harness's SMTP host is unreachable on purpose, so
  the one-time code is read from the pending login the API stores in Valkey / Redis.
- RustFS and the external Postgres run on the host network and listen only on the default bridge's gateway
  (Postgres also on loopback), never on the host's other interfaces: `install.sh` and `update.sh` run compose
  without override files, so the stack joins no extra network.
- Not covered here: CI wiring and the OS matrix (W4, Manual VM checks), realistic data volumes (W4), the online
  download path from GitHub (W4, against a real pre-release).
- Installs use a bare `--mail-sender` address: Grafana refuses `Name <addr>` as `GF_SMTP_FROM_ADDRESS` and
  restarts in a loop (a product issue, recorded in spec 07's notes).
- A `PP_TEST_DIND_VOLUME` made before the harness labelled the images it tags holds unlabelled images under
  the real names, and the build refuses them: remove that volume once.
