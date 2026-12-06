# Sizing

[Русская версия](sizing.ru.md)

How big the servers for Player Pulse should be. These are **starting points**:
we revise them from measurements on our staging and from the monitoring of
real installs. Watch your own install's memory, CPU and disk in Grafana
([Monitoring](monitoring.md)) and adjust.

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
| `grafana`             |    256m | `GRAFANA_MEM_LIMIT`            |
| `fluentbit`           |     96m | `FLUENTBIT_MEM_LIMIT`          |
| `node_exporter`       |     48m | `NODE_EXPORTER_MEM_LIMIT`      |
| `postgres_exporter`   |     64m | `POSTGRES_EXPORTER_MEM_LIMIT`  |

The last six are the monitoring profile: about 1.5 GB together.

To change a limit, add the key to `.env` (the commented lines in
`.env.example` show them all), then restart that service:

```bash
docker compose -f docker-compose.on-premise.yml up -d api
```

Never set `GOMEMLIMIT`: the app derives it from the container's limit (90% of
it).

A container killed for memory restarts by itself. How to spot it:
"Troubleshooting" in the [setup guide](setup-guide.md#11-troubleshooting).
With monitoring on, the `MemoryNearLimit` alert warns before it happens.
