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
**License** ("Licence" in section 9 of the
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

Problem when: your proxy sends `X-Forwarded-For`, but `TRUSTED_PROXIES`
doesn't include the proxy's address. `update.sh` stops before it changes
anything until it is fixed; `install.sh` finishes the install, shows the
problem in its last check and exits 1.

Warning when: the CRM sees a private address and no `X-Forwarded-For`. That
is usually your proxy or a Docker address; it can also be users reaching the
CRM from private addresses with no proxy in front.

What it means: every user appears to come from one address. The email code
for logins from new IPs and the pause after failed passwords stop working,
rate limits are shared by everyone, and the audit log records the wrong IP.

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

## System page (SYS)

The super admin panel's **System** page shows these lines. `doctor` doesn't
run them, and `doctor --list` only names them. The page also shows codes from
the sections above (VER, MIG, LIC, KEY, NET).

### PP-SYS-001

**Memory**

Warning when: a process uses more than 90 % of its memory limit.

What it means: a process at its limit is stopped and restarted.

What to do: raise the limit of the service the detail names (its
`<SERVICE>_MEM_LIMIT` key in `.env`, see
[Memory limits](sizing.md#memory-limits)), or run another copy of it, then
run `docker compose -f docker-compose.on-premise.yml up -d`.

### PP-SYS-002

**Job queues**

Warning when: the oldest waiting job has waited more than 1 hour in the bulk
queue, or more than 30 minutes in the maintenance or sweeps queue. Problem
when: more than 5 minutes in the interactive queue.

What it means: the worker is stopped, overloaded, or stuck on a slow
provider. Jobs users wait for (sending, calls) are late.

What to do: check that the worker runs and read its log:
`docker compose -f docker-compose.on-premise.yml logs --tail 200 worker`
(see [Background jobs](monitoring.md#background-jobs)).

### PP-SYS-003

**Failed jobs, 24 h**

Warning when: more than 5 jobs of one kind gave up in the last 24 hours.

What it means: the work those jobs did (a message, a sync with a provider)
didn't happen.

What to do: search the worker's log for the job kind the detail names: it
usually names a provider that refused or didn't answer. Check that channel's
settings.

### PP-SYS-004

**Periodic jobs**

Warning when: a periodic job's last good run is older than twice its
interval.

What it means: the work that job does on a schedule (reconciliations,
partitions, the release check) has stopped.

What to do: check that the worker runs and search its log for the job the
detail names: a late job is often one that fails on every run. With
monitoring on, the same thing fires the alert `PeriodicJobsLate` (see
[Background jobs](monitoring.md#background-jobs)).

### PP-SYS-005

**WhatsApp numbers**

Warning when: a connected number is held by no running process. Problem
when: there are 2 or more numbers and more than half of them are
disconnected.

What it means: messages to and from those numbers don't flow.

What to do: check that the `whatsapp` service runs and read its log:
`docker compose -f docker-compose.on-premise.yml logs --tail 200 whatsapp`.
Numbers that stay disconnected are linked again by their users in their
WhatsApp settings (see [WhatsApp](monitoring.md#whatsapp)).

### PP-SYS-006

**Month partitions**

Warning when: a table has partitions for less than 2 months ahead, or rows in
its default partition. Problem when: next month has no partition.

What it means: the worker creates the next months' partitions twice a day.
Rows in a default partition mean a month was missing; no write failed.

What to do: check that the worker runs and read its log (see
[Partitions](monitoring.md#partitions)).

### PP-SYS-007

**Nightly dump**

Problem when: there is no good nightly dump from the last 26 hours. A fresh
install has none until its first night.

What it means: a restore would lose more than a day of data.

What to do: read the logs of the dump and its upload, and check that the
storage bucket accepts uploads (see [Check it](backups.md#check-it)). "Off"
means `BACKUP_NIGHTLY=false` in `.env`, which is normal when you run your own
database and make your own backups.

### PP-SYS-008

**Last restore point**

Information only: when the data of the last restore point is from, and its
size. `update.sh` makes a restore point before every update.
`update.sh --own-snapshot` adds none (the line keeps the last one, or stays
empty), and with your own database the line stays empty.

What to do: nothing. See [Backups and restore](backups.md).

### PP-SYS-009

**New version**

Warning when: a critical release newer than the one running is out.

What it means: the release fixes something that shouldn't wait.

What to do: read its release notes and update at the next chance with
`update.sh` (see [Updating](setup-guide.md#10-updating)). The check is off
when `RELEASE_CHECK_URL` in `.env` is empty, so a server without internet
access never turns yellow.

### PP-SYS-010

**Integrations**

Warning when: a channel's last failed request is newer than its last
successful one.

What it means: the channel doesn't work right now: messages, calls or syncs
through it fail.

What to do: open the channel the detail names in the project's integrations,
read its last requests, and check its settings with the provider.

## Bridge conformance (CNF)

`player-pulse conformance sms|telephony` prints these for whoever builds a
bridge: an SMS or telephony service the CRM talks to through the bridge
contract. A client's admin never sees them on a running CRM. The contract is
on your integrations domain at `/docs/bridge-sms` and `/docs/bridge-telephony`.
Codes 1xx are SMS only, 2xx telephony only, the others both.

The kit sends real messages and makes real calls to the number given with
`--to`; `--skip-live` runs only the checks that reach no person.

### PP-CNF-001

**Bridge capabilities answer with the right contract and version**

Problem when: `GET /v1/capabilities` fails, or names another contract or
version.

What to do: answer it with the contract name, version `1.0` (SMS) or
`1.0-beta` (telephony) and the capabilities you offer. A `401` means the
bridge and the kit use different secrets. Contract: `GET /v1/capabilities`.

### PP-CNF-002

**A wrong signature is refused**

Problem when: the bridge accepts a request signed with a wrong secret.

What to do: check `X-Bridge-Signature` on every request against your signing
secret and answer `401` when no `v1` value matches. Contract: "Signature,
both ways".

### PP-CNF-003

**An old signature is refused**

Problem when: the bridge accepts a signature more than 5 minutes old.

What to do: answer `401` when the signature's `t` is more than 5 minutes away
from your clock, and keep your clock in sync (NTP). Contract: "Signature, both
ways".

### PP-CNF-004

**Unknown request fields are accepted**

Problem when: the bridge refuses a request with a field it doesn't know.

What to do: ignore request fields you don't know: the CRM adds optional
fields inside `v1` without notice. Contract: "Versions".

### PP-CNF-005

**Two signatures during a secret rotation are accepted**

Problem when: the bridge refuses a request that carries two `v1` values, one
of them right.

What to do: read every `v1` value of `X-Bridge-Signature`; one match is
enough. Contract: "Signature, both ways".

### PP-CNF-006

**Answers and events match the contract's schemas**

Problem when: an answer or an event doesn't match the contract's schema.

What to do: fix the fields the detail names so they match the contract's
OpenAPI file.

### PP-CNF-007

**Errors carry a contract code; a wrong recipient is a 4xx**

Problem when: an error has no code from the contract's list, or a recipient
you can't reach gets a `5xx`.

What to do: answer errors as `{"error": {"code": …}}` with a code from the
contract's list, and refuse a recipient you can't reach with a `4xx`, never a
`5xx`. Contract: "Answers".

### PP-CNF-008

**Answers come within 10 seconds**

Problem when: an answer takes more than 10 seconds. Warning when: more than
3 seconds.

What to do: answer as soon as the request is taken over and report what
happens next as events. The CRM gives up after 10 seconds. Contract: "Time
limit".

### PP-CNF-101

**A message is taken over with 202 and a message_id**

Problem when: `POST /v1/messages` doesn't answer `202` with a `message_id`.

What to do: answer `202` with your `message_id` as soon as the message is
taken over. Contract: `POST /v1/messages`.

### PP-CNF-102

**The same message again is sent once**

Problem when: the same reference with the same body sends a second message,
or gets another answer.

What to do: remember each reference for at least 24 hours: the same
reference with the same body gets the same answer and no second message.
Contract: "Idempotency".

### PP-CNF-103

**The same reference with another text is refused**

Problem when: a known reference with another body is accepted.

What to do: answer `409` with code `idempotency_conflict`, and send nothing.
Contract: "Idempotency".

### PP-CNF-104

**A message can be looked up by its reference**

Problem when: `GET /v1/messages/{reference}` doesn't find a message the
bridge took over, or finds one it never got.

What to do: answer it for every message you took over, for at least 7 days,
and `404 not_found` for one you never got. Contract: "Idempotency".

### PP-CNF-105

**A delivered or failed event arrives**

Problem when: no `message.delivered` or `message.failed` event arrives for
the test message.

What to do: post `message.delivered` or `message.failed` with the CRM's
reference to the webhook URL when the provider reports the final status.
Contract: "Events to the CRM".

### PP-CNF-106

**The declared balance answers**

Problem when: the bridge declares `balance` and `GET /v1/balance` fails.
Skipped when your bridge doesn't declare it.

What to do: answer `GET /v1/balance`, or take `balance` out of your
capabilities.

### PP-CNF-201

**Agents and numbers lists name the agent and number**

Problem when: `GET /v1/agents` doesn't list the agent given with `--agent`,
or `GET /v1/numbers` the number given with `--from`. Skipped when your
bridge declares neither `agents` nor `numbers` (`numbers` is checked only
with `--from`).

What to do: list them, or take the capability out. Contract: "Capabilities".

### PP-CNF-202

**A call is taken over with 202 and a call_id**

Problem when: `POST /v1/calls` doesn't answer `202` with a `call_id`.

What to do: answer `202` with your `call_id` as soon as the call is ordered.
Contract: `POST /v1/calls`.

### PP-CNF-203

**The same call again is made once**

Problem when: the same reference with the same body makes a second call, or
gets another `call_id`.

What to do: remember each reference for at least 24 hours: the same
reference with the same body gets the same `call_id` and no second call.
Contract: "Idempotency".

### PP-CNF-204

**An unknown agent is refused**

Problem when: a call for an `agent_id` that isn't one of yours is accepted.

What to do: answer `422` with code `agent_unknown`.

### PP-CNF-205

**Call events carry times, outcome and talk seconds that fit**

Problem when: `call.answered` or `call.ended` is missing, or its times,
outcome and `talk_seconds` don't fit together. Warning when: nobody answered
the test call; answer it to check the talk times.

What to do: send `call.answered` and `call.ended` with `started_at`,
`answered_at`, `ended_at`, the outcome, and `talk_seconds` that match the
times. Contract: "Call events".

### PP-CNF-206

**Hang up ends the call**

Problem when: `POST /v1/calls/hangup` doesn't end the call. Skipped when
your bridge doesn't declare `hangup`.

What to do: end the call and send `call.ended` with `ended_by` `agent` or
`system`. Contract: "Capabilities".

### PP-CNF-207

**A call lookup matches its events**

Problem when: `GET /v1/calls/{reference}` gives another state, outcome or
talk seconds than the call's events. Warning when: the lookup works, but
no `call.ended` came to compare it with. Skipped when your bridge doesn't
declare `call_lookup`.

What to do: answer it with the same state, outcome and talk seconds as the
call's events. Contract: "Capabilities".

### PP-CNF-208

**The recording link downloads**

Problem when: the link of `recording.ready` doesn't download, or isn't audio
the CRM takes. Skipped when your bridge doesn't declare `recordings`, or
when the first test call wasn't answered.

What to do: send `recording.ready` with an `https` link on port 443 that
works for at least 24 hours and gives mp3, wav, ogg or m4a audio under
200 MB. Contract: "Recordings".

### PP-CNF-301

**Events are signed**

Problem when: an event's `X-Bridge-Signature` doesn't match its body.

What to do: sign every event over the exact body you send, with the
channel's signing secret. Contract: "Signature, both ways".

### PP-CNF-302

**An event that wasn't accepted is sent again**

Problem when: an event the kit refused isn't sent again within 5 minutes.

What to do: retry every event that didn't get `200`, with growing pauses,
for 24 hours; the first retry within 5 minutes. Contract: "Events to
the CRM".

### PP-CNF-303

**Event ids are unique, repeats are identical**

Problem when: one event id arrives with different bodies.

What to do: give every event its own id, and send a retried event with the
same id and the same body.
