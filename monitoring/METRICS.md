# Metrics reference

The metrics that the monitoring profile's dashboards (`monitoring/grafana/dashboards/`) and alert rules
(`monitoring/alerts/rules.yml`) use in 1.8.0, with their labels. Use it when you build your own panels or point your
own Prometheus or VictoriaMetrics at the install (`monitoring/victoriametrics/scrape.yml` shows the targets).

`monitoring/tools/check.sh` fails when a dashboard or a rule uses a metric that is not listed here. Only metrics that
exist are listed.

Every sample also carries the labels the scrape adds: `job`, `instance`. The app roles also get `role`.

## Targets

| job | what | address (inside the compose network) |
|---|---|---|
| `pp-api`, `pp-connector`, `pp-webhooks`, `pp-worker`, `pp-import`, `pp-whatsapp` | one app role each | `<service>:8090/metrics` (the ops port, never published) |
| `node` | node_exporter | `node_exporter:9100` |
| `postgres` | postgres_exporter, connected as `pp_monitor` | `postgres_exporter:9187` |
| `victoriametrics`, `victorialogs`, `grafana` | the monitoring services themselves | their own ports |

`up{job, instance, role}` is 1 when the last scrape worked. A role that stopped disappears from service discovery, so
its `up` series ends instead of turning 0 (the rule `ProcessDown` covers both).

## App roles (`pp-*` jobs)

Every role serves the same families: `pp_build_info`, the Go runtime and the process collectors.

| Metric | Labels | Meaning |
|---|---|---|
| `pp_build_info` | `role`, `version` | Always 1. The version is the binary's version. |
| `go_goroutines` | | Goroutines now. |
| `go_threads` | | OS threads created by the Go runtime. |
| `go_memstats_heap_alloc_bytes` | | Heap bytes allocated and in use. |
| `go_memstats_heap_inuse_bytes` | | Heap bytes in spans in use. |
| `go_memstats_next_gc_bytes` | | Heap size at which the next GC starts. |
| `go_gc_duration_seconds_sum`, `go_gc_duration_seconds_count` | | Total GC pause seconds and the number of GC cycles. |
| `go_gc_gomemlimit_bytes` | | The Go memory limit (`GOMEMLIMIT`). The app sets it to 90% of the container's memory limit. It reads about 9.2e18 when no limit is set. |
| `process_resident_memory_bytes` | | Resident memory of the process. |
| `process_cpu_seconds_total` | | CPU seconds used. Use `rate()` for cores in use. |
| `process_open_fds` | | Open file descriptors. |
| `process_max_fds` | | The descriptor limit. |
| `process_start_time_seconds` | | Start time of the process (unix seconds). It changes on every restart. |

Dependency: `go_gc_gomemlimit_bytes` comes from the Go collector of the app's metrics registry (w1-runtime registers the
collector with the runtime metrics that include it). `MemoryNearLimit` and the "Resident memory and limit" panel need it.

## Host (`node` job, node_exporter)

| Metric | Labels | Meaning |
|---|---|---|
| `node_cpu_seconds_total` | `cpu`, `mode` | CPU seconds by mode. |
| `node_memory_MemTotal_bytes` | | Host memory. |
| `node_memory_MemAvailable_bytes` | | Memory available without swapping. |
| `node_memory_SwapTotal_bytes`, `node_memory_SwapFree_bytes` | | Swap size and free swap. |
| `node_filesystem_size_bytes`, `node_filesystem_avail_bytes` | `device`, `fstype`, `mountpoint` | Size and available bytes of each mounted filesystem. |
| `node_network_receive_bytes_total`, `node_network_transmit_bytes_total` | `device` | Bytes received and sent per interface. |
| `node_timex_offset_seconds` | | Clock offset from the time source, in seconds. |

## Postgres (`postgres` job, postgres_exporter)

| Metric | Labels | Meaning |
|---|---|---|
| `pg_up` | | 1 when the exporter can query the database as `pp_monitor`. |
| `pg_stat_activity_count` | `datname`, `state`, and more | Backends by database and state. Always sum it (`sum by (state)`). |
| `pg_settings_max_connections` | | The `max_connections` setting. |
| `pg_database_size_bytes` | `datname` | Size of each database. |
| `pg_stat_database_numbackends` | `datid`, `datname` | Backends connected to each database. |
| `pg_stat_database_xact_commit`, `pg_stat_database_xact_rollback` | `datid`, `datname` | Committed and rolled-back transactions (counters). |
| `pg_stat_database_deadlocks` | `datid`, `datname` | Deadlocks detected (counter). |
| `pg_stat_database_blks_hit`, `pg_stat_database_blks_read` | `datid`, `datname` | Buffer cache hits and disk block reads (counters). |

## Coming in 1.8.0, wave 2

Application metrics (HTTP per route, queues, providers, WhatsApp, licence, dumps, partitions) arrive with the wave 2
metrics track, with their dashboards and rules. They are listed here when they exist.
