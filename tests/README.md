# Bundle test harness

One command proves the bundle's scripts end to end on real containers: install, update from 1.7.0, rollback,
automatic rollback, failed migrations, offline install, dead server and monitoring. No real licence, provider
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
- Failure-injection backends, test only:
  - `1.8.1-broken` / `-brokenstop`: `player-pulse healthcheck` always fails, plus one valid extra migration;
  - `1.8.1-badmig` / `-badmigstop`: an extra migration with invalid SQL;
  - `1.8.1-badmigbelow`: an invalid migration below a valid one;
  - `1.8.1-managed`: healthy, the extra valid migration of `-brokenstop` declared as its stop migration, and a
    `roles.sql` that differs from the installed one (the managed-database update in `dead-server`).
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
| `fresh-install` | `install.sh --non-interactive --env-copied` with every flag, bundled DB and Valkey, monitoring on: every service healthy; super admin login (`X-App-Version: 1.8.0-test`); app containers read-only, user `10001:10001`, memory-limited, `/tmp` as specified, 100 MB in api's `/tmp` without an OOM kill; the ops port unpublished; `.env` 0600 with no empty generated key; `render-nginx.sh`; the summary's first-tenant step; SCRAM roles and `pp_monitor`; a second `apply-roles.sh` keeps the roles, `pg_monitor` membership and logins and prints no password; `--resume` with an 11-character `BOOTSTRAP_SUPER_ADMIN_PASSWORD` is refused naming the rule, not the value; no password in the output or the logs; no `.env` without `--env-copied` |
| `monitoring` | Spec 05 §5: Grafana health, every alert rule provisioned, an `up` series for the 6 roles plus node and postgres, the api's access lines in VictoriaLogs, `ProcessDown` firing within 3 minutes of stopping `worker`, Grafana's phone-home settings off and no `grafana.com` in its log, `GF_SMTP_*` for `MAIL_PROVIDER=smtp`, and two more installs with `MAIL_PROVIDER=mailgun` (`--alert-smtp=skip`: Grafana SMTP off; `--alert-smtp-*`: Grafana uses them) |
| `offline-install` | `install.sh --offline` with the bundle's images removed first: no pull (Docker's event log), every image loaded, `RELEASE_CHECK=off`; then `images.lock` has a line per image, and an install whose lock names another ID for an image, or has no line for it, is refused naming the image with no container created (W18) |
| `upgrade-from-1.7` | A 1.7.0 install (v1.7.0 files, adapters `voiso,mailgun`, a tenant) updated by 1.8's `update.sh 1.8.0-test --offline`. Live, stopped (every app role) and stopped (`connector`): healthy, migrations at the top, the tenant kept, the restore-point dump readable, the `.update_log` line, adapter profiles gone, `WEBHOOKS_PORT` = the old Mailgun port, `redis_data` gone, the old Voiso port answering on `webhooks`, the 1.6.0 image kept. Stopped: exactly the stop list down during the migrate step, and in the `connector` variant the API answering. After each update: `.env` and `.env.pre-1.8.0-test` 0600, `DB_MONITOR_PASSWORD` and `GRAFANA_ADMIN_PASSWORD` generated, `pp_monitor` with a SCRAM verifier in `pg_monitor`, `backups/` 0700 and the dump 0600 (`--yes` still takes the dump). The live variant starts with two old dumps and ends with a second update (`1.8.1-next`): 2 dumps kept, the postgres, redis, 1.6.0 backend and frontend images that neither version uses removed. `--own-snapshot` on a fresh `backups/`: no dump, exit 0. Without `--env-copied` a non-interactive update stops after `.env` got its new keys (`.env.pre-1.8.0-test` is the old file) and leaves the running 1.7.0 untouched. `MIGRATE_STOP_ROLES="no_such_role"` stops with nothing changed. The hand-off is checked statically (`grep -qx` + `bash -n`) |
| `rollback` | `update.sh --rollback --yes` right after each upgrade variant: 1.7.0 healthy, its `migrations` not run, `.env` and `.bundle_version` restored; live: the DB version unchanged; stopped: the DB at the stop migration − 1, not dirty, tenants made before and after the update kept; a second rollback refused |
| `auto-rollback` | An update to a backend that never turns healthy: live rolls back by itself ("rolled back", `.update_log`); stopped doesn't (`mode=stopped result=unhealthy`, both ways back printed), and `--rollback` brings 1.8.0-test back |
| `migrate-failure` | Spec 07 §3.5: a failing `migrate up` leaves the old version serving and the database clean (live, with the re-run line; that re-run, run as written, retries the migrations); in stopped mode the printed restore commands, run as written, and `--rollback` bring it back; a bad file below the declared one restarts the old version. The harness never edits `schema_migrations` |
| `dead-server` | An install against an external Postgres with TLS (self-signed CA, `verify-full`), then the project destroyed and set up again with `install.sh --existing-env --env-copied`: healthy, the tenant there, `.env` unchanged apart from `TRUSTED_PROXIES`, the time printed. Then on that managed database: `update.sh` to `1.8.1-managed` (changed `roles.sql`, one stop migration) asks the PITR question, prints the UTC recovery time, writes no dump, applies the roles as the admin user over TLS, migrates, ends `Update to … complete` with exit 0 and `result=ok`; `update.sh --rollback --yes` migrates down and brings `1.8.0-test` back |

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
