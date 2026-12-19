# Sizing

[Русская версия](sizing.ru.md)

How big the servers for Player Pulse should be. These are **starting points**:
we revise them from measurements on our staging and from the monitoring of
real installs. Watch your own install's memory, CPU and disk in Grafana
([Monitoring](monitoring.md)) and adjust. To test a server before go-live, run
the [capacity check](capacity-check.md) on a staging install of the same size.

All sizes assume the support matrix in the
[setup guide](setup-guide.md#2-support-matrix-and-prerequisites).

## Sizes

| Size | For                                          | App server                                              | Postgres                                                  |
| ---- | -------------------------------------------- | ------------------------------------------------------- | --------------------------------------------------------- |
| S    | a pilot, up to 50 staff                      | 1 VM: 4 vCPU, 8 GB RAM                                  | 2 vCPU, 4–8 GB RAM                                        |
| M    | up to 200 staff, up to 200 WhatsApp numbers  | 1 VM: 8 vCPU, 16 GB RAM                                 | 4 vCPU, 16 GB RAM                                         |
| L    | more                                         | 2 or more app VMs behind your own load balancer         | 8 vCPU, 32 GB RAM, plus a read replica for reports        |

- **Disk:** at least 40 GB free for Docker's data directory on size S
  (`docker info -f '{{.DockerRootDir}}'`, usually `/var/lib/docker`). It holds
  the images of two versions, container logs, the monitoring data and, on the
  bundled database, the database itself. The pre-update dumps (`backups/`) and
  an offline bundle's files (`.update/`) are in the **install directory**
  (for example `/opt/player-pulse`), which can be another disk. An update
  checks both: 5 GB free in Docker's data directory, and 1.2 times the size of
  a bundled database in the install directory for its restore point (the sum
  on one disk). From an offline bundle it first checks the install directory
  has room for the unpacked file.
- **The bundled Postgres** runs on the app VM, so a size S pilot on one VM
  needs the app server and the Postgres column together. For production, use
  an external Postgres ([Backups and restore](backups.md)).
- `preflight.sh` warns below 8 GB of memory and 40 GB of free disk.
- The monitoring profile's alert thresholds are tuned for size S.

## Memory limits

Every container has a memory limit. A container that runs out of memory is
restarted. Each limit is a `.env` key; the defaults:

| Service               | Default | `.env` key                     |
| --------------------- | ------: | ------------------------------ |
| `api`                 |    512m | `API_MEM_LIMIT`                |
| `connector`           |    512m | `CONNECTOR_MEM_LIMIT`          |
| `webhooks`            |    256m | `WEBHOOKS_MEM_LIMIT`           |
| `worker`              |    512m | `WORKER_MEM_LIMIT`             |
| `import`              |      1g | `IMPORT_MEM_LIMIT`             |
| `whatsapp`            |      1g | `WHATSAPP_MEM_LIMIT`           |
| `migrate`             |    256m | `MIGRATE_MEM_LIMIT`            |
| `frontend`            |     64m | `FRONTEND_MEM_LIMIT`           |
| `superadmin`          |     64m | `SUPERADMIN_MEM_LIMIT`         |
| `postgres` (bundled)  |      2g | `POSTGRES_MEM_LIMIT`           |
| `valkey` (bundled)    |    512m | `VALKEY_MEM_LIMIT`             |
| `victoriametrics`     |    512m | `VICTORIAMETRICS_MEM_LIMIT`    |
| `victorialogs`        |    512m | `VICTORIALOGS_MEM_LIMIT`       |
| `grafana`             |    512m | `GRAFANA_MEM_LIMIT`            |
| `fluentbit`           |     96m | `FLUENTBIT_MEM_LIMIT`          |
| `node_exporter`       |     48m | `NODE_EXPORTER_MEM_LIMIT`      |
| `postgres_exporter`   |     64m | `POSTGRES_EXPORTER_MEM_LIMIT`  |

The last six are the monitoring profile: about 1.7 GB together.

A limit is **per container**. A service running several copies
(`<ROLE>_COPIES`, "Running more than one copy" in the
[setup guide](setup-guide.md#running-more-than-one-copy)) can use its limit ×
its copies: two copies of `whatsapp` take up to 2 GB. Add this up yourself
for the memory of the server: `preflight.sh` still checks only the 8 GB.

To change a limit, add the key to `.env` (the commented lines in
`.env.example` show them all), then restart that service:

```bash
docker compose -f docker-compose.on-premise.yml up -d api
```

Never set `GOMEMLIMIT`: the app derives it from the container's limit (90% of
it).

`connector` works on at most 4 batch requests at once (`RATE_LIMIT_BULK_MAX`);
more get `429` with `Retry-After: 1`. Each batch of 10,000 players in work
takes about 80 MB, so 4 fit in the default 512m (about 350 MB measured). If you
raise `RATE_LIMIT_BULK_MAX`, raise `CONNECTOR_MEM_LIMIT` by about 100m for each
extra batch. Four imports of 200,000 rows at once, one of them XLSX, peaked at
about 280 MB, well inside the default 1g of `import`.

A container killed for memory restarts by itself. How to spot it:
"Troubleshooting" in the [setup guide](setup-guide.md#11-troubleshooting).
With monitoring on, the `MemoryNearLimit` alert warns before it happens.

## WhatsApp numbers

One `whatsapp` process holds up to `WHATSAPP_MAX_ACCOUNTS` linked numbers, 100
by default. **100 is our estimate for the 1 GB memory limit, not a
measurement.** Watch the process's memory and adjust the number, or raise
`WHATSAPP_MEM_LIMIT`.

Several `whatsapp` processes share the numbers: each number is held by one of
them, and when a process stops, the others take its numbers as far as they
have places.

- **For failover without waiting:** numbers ≤ limit × (processes − 1). Example:
  200 numbers with the default limit need 3 processes (2 can hold them, the
  third is the reserve).
- **With fewer processes,** the numbers without a place come back when the
  stopped process restarts, usually within a minute.
- **With no place left,** linking a new number fails with "no capacity"
  (`no_capacity`).

Every `whatsapp` process also needs its own database connections: see
"Connection budget" in the
[setup guide](setup-guide.md#2-support-matrix-and-prerequisites).
