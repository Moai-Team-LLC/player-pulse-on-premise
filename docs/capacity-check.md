# Capacity check

[Русская версия](capacity-check.ru.md)

Is the server big enough for your team? `capacity-check.sh` answers that on
your own **staging** install: it works like 50, 200 or 500 staff at once,
pushes data through the Connector API, imports a file meanwhile, and ends
with a pass or fail report.

**Staging only.** It needs a non-production licence and works only in the
Sample Casino tenant with its made-up players ([Sample data](sample-data.md)).
It refuses to start anywhere else, and no real player is touched. The CRM is
slow while it runs: tell the people who use that staging.

## When to run it

- **Before go-live**, on a staging server with the same CPU, memory, disk and
  database as the planned production server. The result says nothing about a
  server of another size.
- **After a big update**, or before your team grows to the next size.

## What it needs

- A running staging install, every service healthy, with `curl` and `awk` on
  the server. Run every command below in the install directory (the folder
  with `.env`).
- **Finished sample data**, of the size closest to your own number of players
  ([Sample data](sample-data.md)). With few players the check passes too
  easily.
- `capacity-check.sh` and the folder `load/`. A new install has them, and
  every update brings the ones of the new version.
- The load tool, k6: the script downloads its image on the first run. Without
  internet on the server, see
  [A server without internet](#a-server-without-internet).

## Prepare

1. **The logins.** Create the Sample Casino tenant's Admin, if it has none
   yet (the end of "Generate" in [Sample data](sample-data.md#generate)).
   Then make a file only you can read:

   ```bash
   install -m 600 /dev/null logins
   ```

   Open it in an editor and write one `<email> <password>` per line: the
   Admin **first**, then the demo team's logins that `sample-data` printed.
   One login is enough, but several are closer to a real day.

2. **The Connector key.** Log in to the Sample Casino tenant as that Admin,
   create a Connector API key in the project's integration settings, and put
   it in a second file the same way:

   ```bash
   install -m 600 /dev/null connector-key
   ```

3. **Two settings, for the time of the check.** The first lets the load past
   the API's rate limits, the second turns off the emailed login code, which
   the check can't read. Never set either in production.

   ```bash
   printf '\nE2E_BYPASS_TOKEN=%s\n' "$(openssl rand -hex 32)" >> .env
   sed -i 's/^LOGIN_VERIFICATION_ENABLED=.*/LOGIN_VERIFICATION_ENABLED=false/' .env
   docker compose -f docker-compose.on-premise.yml up -d api
   ```

   The script waits up to 60 seconds for `api` to finish starting, so you can
   run it right away.

   **With several app VMs** behind a load balancer (size L in
   [Sizing](sizing.md#sizes)), put these two settings, with the same token, on
   **every** app VM, and restart `api` on each. The script checks and reports
   only the VM where it runs: the container table and the restarts cover
   that VM alone, so look at the others yourself.

## Run it

The check runs for 10 to 14 minutes. Start it inside `tmux` or `screen`: when
an SSH session drops, a run in a plain terminal stops and leaves only an
incomplete report.

```bash
./capacity-check.sh --size S --base-url https://sample.crm.yourcompany.com --logins-file logins --connector-key-file connector-key
```

`--base-url` is the Sample Casino tenant's address. The sizes are those of
[Sizing](sizing.md): `S` is 50 staff at once, `M` 200, `L` 500.

The script first checks the install, the sample data, the logins and the key.
A problem stops it before any load, with the command that fixes it. Then it
says what it will do and asks. The load runs for 10 minutes. Ctrl+C stops it;
the report is then marked as incomplete.

The load tool runs on the same server, so it takes CPU and memory from the
result. It is limited to 512 MB (size `S`), 1 GB (`M`) or 2 GB (`L`), and the
script refuses to start when less memory than that is free. Its share is the
`k6` row of the container table; when `k6` used the most CPU, the advice says
so, and that share is the test, not the CRM.

| Option                  | What it does                                                                 |
| ----------------------- | ---------------------------------------------------------------------------- |
| `--minutes 5`           | how long the load runs, 1 to 14 (default 10)                                 |
| `--connector-url <URL>` | the Connector API's address (default `https://` and `INTEGRATIONS_DOMAIN`)   |
| `--host-header <domain>` | the tenant's domain, when `--base-url` skips the proxy                      |
| `--yes`                 | don't ask before the load starts                                             |

**Without the proxy**, for example when its certificate comes from your own
CA, run it against the ports on the server itself (`API_PORT` and
`CONNECTOR_PORT` in `.env`, 8000 and 8001 by default). `http://` is accepted
only for `127.0.0.1` and `localhost`: any other address must be `https://`,
because the passwords and the key would travel unencrypted:

```bash
./capacity-check.sh --size S --base-url http://127.0.0.1:8000 --host-header sample.crm.yourcompany.com --connector-url http://127.0.0.1:8001 --logins-file logins --connector-key-file connector-key
```

## Read the report

The report is on the screen and in `capacity-report-<UTC time>.txt`, in the
install directory. It holds numbers only, no address, email, key or player:
you can send it to us. A service that isn't in our compose file (one your own
override file adds) shows as `other-1`, `other-2`. The command that reads the
logs, with the real names, is on the screen only.

| Part               | What it says                                                                                     |
| ------------------ | ------------------------------------------------------------------------------------------------ |
| The requests       | `p95`: 95 of 100 requests were at least this fast, in milliseconds; its limit; the share that failed |
| Import             | how long 20,000 rows took. Still running at the end isn't a failure. A failed import names the step and the status, like `import: the upload answered 413` |
| The containers     | the highest CPU and memory of each during the run. 100% CPU is one full CPU                      |
| Restarts           | containers that restarted or ran out of memory: there must be none                               |
| `RESULT`, last line | `PASS`, `FAIL` with what to raise first, or `INCOMPLETE` after Ctrl+C                           |

The limits:

| Request                                     | p95 at most |
| ------------------------------------------- | ----------: |
| Player list, player card, timeline          |      500 ms |
| Search by phone                             |      800 ms |
| A Connector batch (players or transactions) |         2 s |
| Failed requests, of each kind and of all    | less than 1% |

Transactions, leads and the audit log are measured without a limit.

The exit code is 0 for a pass, 1 for a fail, and 2 when the check couldn't run
or was stopped.

## What to raise first

Change one thing, then run the same check again.

| The report says                               | Do this                                                                                          |
| --------------------------------------------- | ------------------------------------------------------------------------------------------------ |
| a service's memory limit ran out or was nearly full | raise the `.env` key it names ([Memory limits](sizing.md#memory-limits)), then `up -d` that service |
| the server's CPUs were full                   | a server with more CPUs: the next size in [Sizing](sizing.md#sizes)                              |
| the database, and the CPUs weren't full       | a faster disk, or an external Postgres of the size in [Sizing](sizing.md#sizes)                  |
| a service restarted, the import or requests failed | nothing yet: find the reason in the logs with the command it prints                         |

## Clean up

1. Empty the token and turn the emailed login code back on:

   ```bash
   sed -i 's/^E2E_BYPASS_TOKEN=.*/E2E_BYPASS_TOKEN=/' .env
   sed -i 's/^LOGIN_VERIFICATION_ENABLED=.*/LOGIN_VERIFICATION_ENABLED=true/' .env
   docker compose -f docker-compose.on-premise.yml up -d api
   ```

2. Delete the two files, and revoke the Connector key: in the CRM, in the
   integration settings of the Sample Casino project. The key stays valid
   after its file is gone, and it can write to the project, also when you keep
   the sample data for the next check.

   ```bash
   rm -f logins connector-key
   ```

3. Every run adds players and transactions to Sample Casino. They go together
   with the sample data, when you don't need it any more:

   ```bash
   docker compose -f docker-compose.on-premise.yml run --rm tools ./player-pulse sample-data --remove
   ```

## A server without internet

The offline bundle doesn't hold the load tool. On a computer with internet
and Docker, save its image to a file:

```bash
docker pull --platform linux/amd64 ghcr.io/moai-team-llc/third-party/k6@sha256:d41bb79cd8de5a7ad619b53570e3712633e8bff0937010a5c6c57a4747e7a276 && docker tag ghcr.io/moai-team-llc/third-party/k6@sha256:d41bb79cd8de5a7ad619b53570e3712633e8bff0937010a5c6c57a4747e7a276 ghcr.io/moai-team-llc/third-party/k6:2.4.0 && docker save --platform linux/amd64 -o k6.tar ghcr.io/moai-team-llc/third-party/k6:2.4.0
```

`docker save --platform` needs Docker 28 or newer on that computer. The image is
pulled by its digest, so it can only be the one the release names.
The script checks it again before the run: an image on the server that isn't
that one is not used. It is replaced by a download when it can, and the check
stops with the commands above when it can't.

Copy `k6.tar` to the staging server and load it there:

```bash
docker load -i k6.tar
```

With your own `REGISTRY` in `.env` ([Distribution](distribution.md)), the
script looks for the image under that registry's name. If your mirror holds
`third-party/k6`, the script pulls it from there and you need none of this
section. If not, give the loaded image that name too, with your `REGISTRY`
value in place of the example:

```bash
docker tag ghcr.io/moai-team-llc/third-party/k6:2.4.0 registry.yourcompany.com/player-pulse/third-party/k6:2.4.0
```

The version and the digest are the ones in the `k6` line of `third-party.lock`. An update
removes the image: load it, and tag it, again before the next check.
