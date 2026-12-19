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
its `up` series ends instead of turning 0 (the rule `ProcessDown` covers both). With `<ROLE>_COPIES` above 1, a role has
one `up` series per copy, told apart by `instance` (the copy's address); the rule `CopyMissing` compares their number
with an hour ago.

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

## App metrics (`pp-*` jobs)

Every app series carries `role`; no series carries a tenant, project, user or player id.

How to use them:
- Labels come only from the small fixed sets written below. A value outside its set is recorded as `other`.
  Pre-initialised = every child exists at 0 from process start, so `absent()` is never needed for it.
- Counters reset on restart: use `rate()` / `increase()`. For a counter whose children appear on first use (not
  pre-initialised), alert on `sum(x) - sum(x offset 10m) > 0`.
- Several copies of a role each expose their own series: `sum` the counters; use `max` / `min` for gauges that describe
  shared state (queues, partitions, licence, last dump, Valkey, WhatsApp accounts).
- "Last completed" gauges hold the time of the last run in this process and stay 0 until the first one, so a restart
  needs no `process_start_time_seconds` guard: filter with `> 0`, then compare with `time()`.
- "Absent by design" = no series while there is no value. Rules on such a gauge use `time() - x > threshold`, never
  `absent()` on its own; where a missing value must alert, the rule is gated by a 0/1 series and bounded by a process
  uptime (`BackupDumpTooOld`).

### Every role

| Metric | Type | Labels | Meaning |
|---|---|---|---|
| `pp_panics_total` | counter | `goroutine` (static guard names, loop names, `http`; `http` pre-initialised) | Panics recovered and logged as `"panic recovered"`. |
| `pp_loop_running` | gauge | `loop` (the role's loop names; pre-initialised) | 1 while the loop runs; 0 while it waits to restart after a panic or after it ended. |
| `pp_loop_last_pass_timestamp_seconds` | gauge | `loop` | Unix time of the loop's last finished pass; 0 until the first one. Only pass-based loops set it (import). |
| `pp_db_pool_max_conns` | gauge | | Pool size (`DB_MAX_CONNS`). |
| `pp_db_pool_conns` | gauge | `state` = `acquired`, `idle`, `constructing` | Connections by state. |
| `pp_db_pool_acquires_total` | counter | | Connections acquired. |
| `pp_db_pool_empty_acquires_total` | counter | | Acquires that had to wait for a free connection. |
| `pp_db_pool_acquire_seconds_total` | counter | | Total time spent acquiring. |
| `pp_db_pool_canceled_acquires_total` | counter | | Acquires canceled by their context. |
| `pp_db_slow_queries_total` | counter | | Queries over the slow-query threshold (each also logged at WARN `"slow query"` with the repository method name, never SQL text or parameters). |
| `pp_licence_expiry_timestamp_seconds` | gauge | | Licence expiry as unix time; days left = `(x - time()) / 86400`. Absent by design when the licence has no expiry. |
| `pp_licence_stage` | gauge | `stage` = `valid`, `warning`, `grace`, `restricted` (pre-initialised) | 1 for the current stage, 0 for the others; `restricted` blocks outbound actions only (sends, calls, bonus grants, campaigns). |
| `pp_s3_requests_total` | counter | `operation` = `PutObject`, `GetObject`, `CopyObject`, `DeleteObject`, `DeleteObjects`, `ListObjectsV2`, `CreateBucket`, `HeadObject`, `other` (`other` not pre-initialised); `result` = `ok`, `not_found`, `error` (pre-initialised) | S3 calls by outcome. `backup upload` runs as a one-off command with no scrape, so its calls don't appear. |

Roles without S3 (`connector`) have no `pp_s3_*` series.

### `api`, `connector`, `webhooks` (HTTP)

| Metric | Type | Labels | Meaning |
|---|---|---|---|
| `pp_http_requests_total` | counter | `route` (route template, or `unmatched`), `method`, `status_class` = `2xx`, `3xx`, `4xx`, `5xx` (2xx/4xx/5xx pre-initialised per route) | Requests answered. |
| `pp_http_request_duration_seconds` | histogram | `route`, `method` | Time to the final status; buckets 0.025, 0.05, 0.1, 0.25, 0.5, 1, 2.5, 5, 10, 30 s. Series: `pp_http_request_duration_seconds_bucket` (+ `le`), `pp_http_request_duration_seconds_sum`, `pp_http_request_duration_seconds_count`. |
| `pp_http_error_responses_total` | counter | `code` (the error envelope's `code`) | Error responses by code; Connector rejections = `role="connector"`, codes other than `internal_error` / `database_timeout`. |
| `pp_rate_limited_total` | counter | `limiter` = `ip`, `webhook_ip`, `public_ip`, `user`, `project`, `login_ip`, `refresh_session`, `refresh_ip`, `password_user` (pre-initialised per role's limiters) | 429s the CRM's own limiters answered; Connector 429s = `limiter="project"`. |
| `pp_rate_limiter_errors_total` | counter | `limiter` | Valkey errors in a limiter (the request was let through). |
| `pp_realtime_connections` | gauge | | Open websockets (`api` only). |
| `pp_connector_items_total` | counter | `operation` = `players`, `wallets`, `metrics_financial`, `metrics_betting`, `transactions`, `bonus_catalog`; `result` = `accepted`, `skipped`, `failed` (pre-initialised) | Items in bulk Connector pushes (`connector` only); single pushes are in `pp_http_requests_total`. |
| `pp_webhooks_received_total` | counter | `adapter` (adapter types with webhooks), `result` = `ok`, `bad_token`, `bad_signature`, `bad_body`, `rate_limited`, `error` (pre-initialised) | Provider webhooks by outcome (`webhooks` only). |
| `pp_email_events_total` | counter | `adapter` = `mailgun`; `event` = `delivered`, `failed` (permanent bounce), `complained` (pre-initialised) | Email delivery events; bounce rate = `failed / (delivered + failed)`. |
| `pp_logins_total` | counter | `subject` = `user`, `super_admin`; `result` = `ok`, `bad_credentials`, `paused`, `busy`, `error` (pre-initialised) | Password logins by outcome (`api` only). |
| `pp_login_codes_total` | counter | `result` = `ok`, `wrong`, `expired`, `too_many`, `error` (pre-initialised) | Login step-up code checks. |

"Silence" rules: no Connector pushes = `sum(increase(pp_http_requests_total{role="connector",
method=~"POST|PUT|PATCH",status_class="2xx"}[N])) == 0`; no provider webhooks = `sum by (adapter)
(increase(pp_webhooks_received_total{result="ok"}[N])) == 0`. The bundled rules alert only when the series grew in the
day before.

### `worker`

| Metric | Type | Labels | Meaning |
|---|---|---|---|
| `pp_river_jobs` | gauge | `queue` = `interactive`, `grants`, `bulk`, `maintenance`, `sweeps`; `state` = `available`, `scheduled`, `retryable`, `running` (pre-initialised) | Jobs per queue and state, all queues; `worker` only. |
| `pp_river_oldest_available_job_age_seconds` | gauge | `queue` (as above, pre-initialised) | Age of the oldest `available` job; 0 when none; `worker` only. |
| `pp_river_job_results_total` | counter | `kind` (the job kinds this role works), `result` = `completed`, `failed`, `retried`, `snoozed`, `cancelled` (pre-initialised) | Finished job attempts by kind; `failed` = discarded after the last attempt. |
| `pp_river_job_last_completed_timestamp_seconds` | gauge | `kind` (pre-initialised at 0) | Last completion of the kind in this process. |
| `pp_river_sweep_last_completed_timestamp_seconds` | gauge | `sweep` (the periodic sweep names, e.g. `partition`; pre-initialised at 0) | Last completed run of each periodic sweep in this process. |
| `pp_partitions_months_ahead` | gauge | `table` = `transactions`, `audit_logs` | Months of partitions after the current month; -1 when the current month has none. |
| `pp_key_canary_ok` | gauge | `key` = `pii`, `adapter_credentials` | 1 when every stored canary of that key still verifies, 0 when one doesn't; re-checked every 5 min. No series for a key with no canary yet, or while the check can't read the database. |
| `pp_backup_nightly_enabled` | gauge | | 1 when `BACKUP_NIGHTLY` is `true` in `worker`'s environment, else 0. Always present; gates `BackupDumpTooOld`. |
| `pp_backup_last_dump_timestamp_seconds` | gauge | | Time of the last successful nightly dump. Absent by design until the first good run (always with an external Postgres). |
| `pp_backup_last_run_timestamp_seconds` | gauge | | Time of the last nightly run of any result. Absent by design before the first run. Newer than the last dump = the last run failed. |
| `pp_provider_http_requests_total` | counter | `adapter` (adapter types), `status` = `2xx`, `3xx`, `4xx`, `429`, `5xx`, `error` (pre-initialised) | Outbound provider HTTP calls; `429` = the provider rate-limited the CRM; `error` = no response. Also in `api` (synchronous calls). |
| `pp_provider_sends_total` | counter | `adapter` (adapter types except the simulators, plus `system_mail`), `result` = `ok`, `failed`, `uncertain` (pre-initialised) | Provider send attempts by outcome; `uncertain` = the request left, no answer came. |
| `pp_provider_limiter_waits_total` | counter | `adapter` | Jobs the provider rate limiter snoozed. |
| `pp_provider_limiter_wait_seconds_total` | counter | `adapter` | Total snooze the limiter gave. |
| `pp_valkey_up` | gauge | | 1 when the last Valkey INFO answered. |
| `pp_valkey_used_memory_bytes` | gauge | | Valkey `used_memory`. |
| `pp_valkey_maxmemory_bytes` | gauge | | Valkey `maxmemory` (0 = no limit). |
| `pp_valkey_evicted_keys_total` | counter | | Valkey `evicted_keys` (resets when Valkey restarts). |
| `pp_tls_cert_expiry_timestamp_seconds` | gauge | `host_kind` = `base`, `super_admin`, `integrations`, `tenant_custom` | Leaf certificate expiry; for `tenant_custom` the earliest among tenants' custom domains. Refreshed every 6 h. |
| `pp_tls_check_ok` | gauge | `host_kind` | 0 when a host of that kind failed to dial or verify at the last check. |

The periodic sweeps run in `worker`, whichever process leads, so the sweep series live in `worker`.

### `import`

| Metric | Type | Labels | Meaning |
|---|---|---|---|
| `pp_import_jobs_running` | gauge | | Import jobs this process runs now. |
| `pp_import_jobs_finished_total` | counter | `result` = `done`, `failed`, `canceled`, `released`, `lease_lost` (pre-initialised) | Job runs by outcome (`released` = paused, shutdown or retry). |
| `pp_import_rows_total` | counter | `result` = `created`, `updated`, `unchanged`, `skipped`, `failed` (pre-initialised) | Rows after each committed chunk. |

Loops: `pp_loop_running{loop="import_worker|import_subscriber|import_purge_sweeper"}`; last pass for `import_worker` and
`import_purge_sweeper`.

### `whatsapp`

Several copies run side by side and each number is held by one of them. "Across copies" says how to combine their series.

| Metric | Type | Labels | Meaning | Across copies |
|---|---|---|---|---|
| `pp_whatsapp_sessions` | gauge | `state` = `connected`, `disconnected` (pre-initialised) | Sessions this process holds. | sum |
| `pp_whatsapp_accounts` | gauge | `status` = `linking`, `connected`, `link_failed`, `logged_out`, `banned`, `replaced`, `unlinked`, `connection_problem` (pre-initialised) | Accounts in the database by status, all tenants summed. | max |
| `pp_whatsapp_held_accounts` | gauge | | Numbers this process holds; numbers kept without a client after a failed connect are not counted. | sum |
| `pp_whatsapp_max_accounts` | gauge | | How many numbers this process may hold (`WHATSAPP_MAX_ACCOUNTS`). | sum |
| `pp_whatsapp_unowned_accounts` | gauge | | Numbers that should be connected and that no process holds. | max |
| `pp_whatsapp_commands` | gauge | `state` = `pending`, `running` (pre-initialised) | Unfinished commands (sends, edits, unlinks and so on) in the database. | max |
| `pp_whatsapp_oldest_command_age_seconds` | gauge | | How long the oldest due command has waited; 0 when none is due. | max |
| `pp_whatsapp_command_results_total` | counter | `kind` = the `whatsapp.*` command kinds, `result` = `done`, `failed`, `retried`, `waiting_licence`, `expired`, `unknown` (pre-initialised) | Finished command attempts; `retried` and `waiting_licence` run again, `unknown` = a send that may or may not have arrived. | sum |
| `pp_whatsapp_claims_total` | counter | `result` = `connected`, `parked`, `released`, `no_place` (pre-initialised) | Free numbers this process took, by what became of them; `parked` = kept without a client, `no_place` = taken only to mark that no process has room. | sum |
| `pp_whatsapp_disconnects_total` | counter | | Disconnected events. | sum |
| `pp_whatsapp_reconnects_total` | counter | | Connected events that ended a disconnect. | sum |
| `pp_whatsapp_status_changes_total` | counter | `status` (as above) | Status changes stored, e.g. `logged_out` = needs re-link. | sum |
| `pp_whatsapp_sends_total` | counter | `result` = `ok`, `failed` (pre-initialised) | Message send attempts (edits and deletes not counted). | sum |

The four gauges read from the database (`pp_whatsapp_accounts`, `pp_whatsapp_unowned_accounts`, `pp_whatsapp_commands`,
`pp_whatsapp_oldest_command_age_seconds`) are read together at most every 15 s; when that read fails, all four are
missing from the scrape.

The WhatsApp session store's database pool (`db_name="whatsmeow"`), the standard Go `database/sql` collector:

| Metric | Type | Meaning |
|---|---|---|
| `go_sql_max_open_connections` | gauge | Maximum open connections. |
| `go_sql_open_connections` | gauge | Open connections, in use and idle. |
| `go_sql_in_use_connections` | gauge | Connections in use. |
| `go_sql_idle_connections` | gauge | Idle connections. |
| `go_sql_wait_count_total` | counter | Connections waited for. |
| `go_sql_wait_duration_seconds_total` | counter | Total time blocked waiting for a connection. |
| `go_sql_max_idle_closed_total` | counter | Connections closed because of the idle limit. |
| `go_sql_max_idle_time_closed_total` | counter | Connections closed because of the idle time limit. |
| `go_sql_max_lifetime_closed_total` | counter | Connections closed because of the lifetime limit. |
