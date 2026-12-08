#!/usr/bin/env bash
# backup: the nightly backup of the bundled database (on-prem spec 13, D-66, Settled 22-25). A fresh 1.8.0-test
# install with monitoring and tenant A; BACKUP_TIME_UTC set to two minutes from now (UTC).
#   0. before the run: worker exposes pp_backup_nightly_enabled 1 and neither backup timestamp; the BackupDumpTooOld
#      expression of rules.yml returns no series (U3b)
#   1. the dump runs at the set time, backup_upload uploads it: a backup_runs row with result ok and a size, the
#      object in the harness S3 under backups/db/, nothing left in the spool
#   2. worker exposes both backup timestamps, within 10 minutes of now (after a worker restart, so its 5-minute
#      cache is fresh); the expression still returns no series. Before the restore: the restored database is
#      older than the backup_runs row of this run
#   3. the uploaded object, downloaded, restores with ./restore.sh --dump: tenant A there
#   4. BACKUP_NIGHTLY=false: both services log "nightly backup is off", no dump at the set time, worker exposes 0
#   5. update.sh to 1.8.1-live stops both services before the migrations; afterwards both run, backup_upload on
#      1.8.1-live
#   6. a cut-off dump (*.dump.partial) in the spool is removed when backup starts and never uploaded
# The external-database case (no backup service, BACKUP_NIGHTLY=false) runs in the dead-server scenario.
set -euo pipefail
# shellcheck source=tests/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib.sh"
scenario_begin backup

new_project backup
start_s3
fresh_install live yes
check "all containers healthy" wait_healthy "$P" 300
check "super admin login" sa_login "$DIR" "${DIR}/initial-admin-password"
check "create tenant pp-test-a" create_tenant pp-test-a
check_eq "BACKUP_NIGHTLY in .env" "$(env_value BACKUP_NIGHTLY "${DIR}/.env")" "true"
services_now="$(running_services "$P")"
check "backup runs" grep -qx backup <<<"$services_now"
check "backup_upload runs" grep -qx backup_upload <<<"$services_now"

# set_env_key <KEY> <value>: sets KEY in the install's .env (replaces the line, or appends one).
set_env_key() {
  if grep -q "^$1=" "${DIR}/.env"; then
    sed -i "s|^$1=.*|$1=$2|" "${DIR}/.env"
  else
    printf '%s=%s\n' "$1" "$2" >>"${DIR}/.env"
  fi
}

# s3_get <path after the bucket>: a signed GET to the harness S3 (RustFS), body on stdout. The keys go to the curl
# container by name from a one-command environment, as start_s3 passes them.
s3_get() {
  S3_ACCESS_KEY="$S3_ACCESS_KEY" S3_SECRET_KEY="$S3_SECRET_KEY" docker run --rm --label "pp-test.project=${P}" --network host \
    -e S3_ACCESS_KEY -e S3_SECRET_KEY "$CURL_IMAGE" \
    sh -c 'curl -sS -f --aws-sigv4 "aws:amz:$1:s3" --user "$S3_ACCESS_KEY:$S3_SECRET_KEY" "$2"' sh "$S3_REGION" "http://${GW}:${S3_PORT}/pp-test/$1"
}

# The BackupDumpTooOld expression of the install's rules.yml (its `expr: |` block).
backup_alert_expr() {
  awk '
    /- alert: BackupDumpTooOld[[:space:]]*$/ { f = 1; next }
    f && /^[[:space:]]*- alert:/ { exit }
    f && /^[[:space:]]*expr:/ { ind = match($0, /[^[:space:]]/); inb = 1; next }
    f && inb { if (match($0, /[^[:space:]]/) > ind) { print; next } exit }
  ' "${DIR}/monitoring/alerts/rules.yml"
}

# metric_value <metrics text> <name>: the value of the first sample of <name>, labels or not (the app adds
# role="..."), as an integer, or nothing.
metric_value() {
  LC_ALL=C awk -v n="$2" '{ m = $1; sub(/\{.*/, "", m) } m == n { printf "%d\n", $2 + 0; exit }' <<<"$1"
}

# wait_for <seconds> <description> <command...>: retries the command every 5 s until it succeeds.
wait_for() {
  local timeout="$1" desc="$2" t0="$SECONDS"
  shift 2
  until "$@" >/dev/null 2>&1; do
    (( SECONDS - t0 < timeout )) || fail "${desc}: not within ${timeout} s"
    sleep 5
  done
  say "ok  ${desc} (after $((SECONDS - t0)) s)"
}

# grep reads a here-string, not a pipe: with pipefail, grep -q leaving early would SIGPIPE the producer (exit 141)
# and turn a match into a miss.
service_log_has() { grep -q -- "$2" <<<"$(pp_compose "$DIR" logs --no-color "$1" 2>/dev/null)"; }
# worker_says <name> <value>: worker's /metrics has a sample of <name> with this value; worker_has <name>: it has a
# sample of <name>
worker_says() { [ "$(metric_value "$(worker_metrics 2>/dev/null)" "$1")" = "$2" ]; }
worker_has() { grep -qE -- "^$1( |\{)" <<<"$(worker_metrics 2>/dev/null)"; }
vm_has() { vm_query "$1" 2>/dev/null | jq -e '.data.result | length > 0' >/dev/null 2>&1; }
# vm_empty <PromQL>: VictoriaMetrics answers the query with success and no series (an error answer fails, printed).
vm_empty() {
  local answer
  answer="$(vm_query "$1")" || return 1
  jq -e '.status == "success" and (.data.result | length) == 0' <<<"$answer" >/dev/null && return 0
  jq -r '"status: \(.status // "-"), error: \(.error // "-"), series: \(.data.result // [] | length)"' <<<"$answer" 2>/dev/null || printf '%s\n' "$answer"
  return 1
}
runs_count() { db_sql "$DIR" "SELECT count(*) FROM backup_runs"; }

EXPR="$(backup_alert_expr)"
[ -n "$EXPR" ] || fail "no BackupDumpTooOld expression in ${DIR}/monitoring/alerts/rules.yml"

step "0. before the first run: the gate is 1, no backup timestamp, the alert expression is empty"
if ! (wait_for 120 "worker exposes pp_backup_nightly_enabled 1" worker_says pp_backup_nightly_enabled 1); then
  say "worker /metrics now: the pp_backup lines and the first lines"
  worker_metrics 2>&1 | grep -E 'pp_backup' || true
  worker_metrics 2>&1 | head -5 || true
  fail "worker exposes pp_backup_nightly_enabled 1: not within 120 s"
fi
metrics="$(worker_metrics)"
if grep -E '^pp_backup_last_(dump|run)_timestamp_seconds' <<<"$metrics"; then
  fail "worker exposes a backup timestamp before any run"
fi
say "ok  worker exposes neither backup timestamp"
wait_for 120 "VictoriaMetrics has pp_backup_nightly_enabled" vm_has 'pp_backup_nightly_enabled'
check "BackupDumpTooOld expression: a successful query with no series" vm_empty "$EXPR"

step "1. the dump at BACKUP_TIME_UTC, then the upload"
at="$(date -u -d '+2 minutes' +%H:%M)"
set_env_key BACKUP_TIME_UTC "$at"
up_log="${PP_TEST_WORK}/${P}.up.log"
run_logged "$up_log" pp_compose "$DIR" up -d backup || fail "up -d backup failed" "$up_log"
wait_for 60 "backup logs the time ${at} UTC" service_log_has backup "a dump every day at ${at} UTC"
wait_for 420 "backup wrote the dump" service_log_has backup '"msg":"dump pp-[0-9TZ]*\.dump written'
wait_for 180 "backup_upload uploaded it" service_log_has backup_upload '"msg":"uploaded pp-'
run="$(db_sql "$DIR" "SELECT result || ' ' || size_bytes || ' ' || coalesce(object_key, '-') FROM backup_runs ORDER BY id DESC LIMIT 1")"
read -r run_result run_size run_key <<<"$run"
check_eq "backup_runs: the newest row's result (1 = ok)" "$run_result" "1"
check "backup_runs: size > 0 (${run_size:-none})" test "${run_size:-0}" -gt 0
[[ "$run_key" == backups/db/*.dump ]] || fail "backup_runs: object_key is '${run_key}', expected backups/db/<time>-<version>.dump"
say "ok  backup_runs: object_key ${run_key}"
listing="${PP_TEST_WORK}/${P}.s3-list.xml"
s3_get '?list-type=2&prefix=backups/db/' >"$listing" || fail "listing backups/db/ in the harness S3 failed"
check "the object is listed in the harness S3 under backups/db/" grep -qF "<Key>${run_key}</Key>" "$listing"
spool="$(pp_compose "$DIR" exec -T backup_upload ls -A /tmp)" || fail "can't list the backup spool (exec in backup_upload failed)"
if grep -E 'pp-.*\.dump|\.partial$' <<<"$spool"; then
  fail "the spool still holds a dump after the upload"
fi
say "ok  the spool holds no pp-*.dump and no .partial"

step "2. worker exposes both backup timestamps (worker restarted: its 5-minute cache is fresh)"
check "restart worker" pp_compose "$DIR" restart worker
check "all containers healthy" wait_healthy "$P" 300
wait_for 60 "worker exposes pp_backup_last_dump_timestamp_seconds" worker_has pp_backup_last_dump_timestamp_seconds
metrics="$(worker_metrics)"
now="$(date -u +%s)"
for name in pp_backup_last_dump_timestamp_seconds pp_backup_last_run_timestamp_seconds; do
  v="$(metric_value "$metrics" "$name")"
  [ -n "$v" ] || fail "worker doesn't expose ${name}"
  (( now - v <= 600 && v - now <= 60 )) || fail "${name} is ${v}, more than 10 minutes from now (${now})"
  say "ok  ${name} is $((now - v)) s ago"
done
wait_for 120 "VictoriaMetrics has pp_backup_last_dump_timestamp_seconds" vm_has 'pp_backup_last_dump_timestamp_seconds'
check "BackupDumpTooOld expression: a successful query with no series" vm_empty "$EXPR"

step "3. the uploaded object restores with ./restore.sh --dump"
mkdir -p "${DIR}/backups"
chmod 700 "${DIR}/backups"
s3_get "$run_key" >"${DIR}/backups/nightly.dump" || fail "downloading ${run_key} from the harness S3 failed"
check "the downloaded dump is ${run_size} bytes" test "$(wc -c <"${DIR}/backups/nightly.dump" | tr -d ' ')" = "$run_size"
log="${PP_TEST_WORK}/${P}.restore.log"
(cd "$DIR" && ./restore.sh --dump backups/nightly.dump --yes --non-interactive </dev/null) >"$log" 2>&1 \
  || fail "restore.sh of the nightly dump failed" "$log"
say "ok  restore.sh exited 0"
check "all containers healthy" wait_healthy "$P" 300
check_eq "tenant pp-test-a is there" "$(tenant_count "$DIR" pp-test-a)" "1"

step "4. BACKUP_NIGHTLY=false: both services idle, no dump at the set time, the gate is 0"
check "worker exposed pp_backup_nightly_enabled 1 before the change" worker_says pp_backup_nightly_enabled 1
rows_before="$(runs_count)"
off_set="$(date -u +%s)"
at="$(date -u -d '+1 minute' +%H:%M)"
set_env_key BACKUP_TIME_UTC "$at"
set_env_key BACKUP_NIGHTLY false
run_logged "$up_log" pp_compose "$DIR" up -d || fail "up -d failed" "$up_log"
check "all containers healthy" wait_healthy "$P" 300
wait_for 60 "backup logs that the nightly backup is off" service_log_has backup 'nightly backup is off'
wait_for 60 "backup_upload logs that the nightly backup is off" service_log_has backup_upload 'nightly backup is off'
wait_for 120 "worker exposes pp_backup_nightly_enabled 0" worker_says pp_backup_nightly_enabled 0
# past the set minute, plus one upload check of backup_upload
wait_s=$(( off_set + 60 + 75 - $(date -u +%s) ))
if [ "$wait_s" -gt 0 ]; then
  say "waiting ${wait_s} s past ${at} UTC"
  sleep "$wait_s"
fi
check_eq "backup_runs rows after ${at} UTC" "$(runs_count)" "$rows_before"
if service_log_has backup '"msg":"dump pp-'; then
  fail "backup dumped with BACKUP_NIGHTLY=false"
fi
say "ok  no dump with BACKUP_NIGHTLY=false"

step "5. update.sh to 1.8.1-live stops both services before the migrations"
log="${PP_TEST_WORK}/${P}.update-live.log"
run_update "$DIR" "$log" 1.8.1-live --offline "$(bundle_path nextlive)" --yes || fail "the update to 1.8.1-live failed" "$log"
check "the update stopped backup and backup_upload" grep -q 'Stopping the nightly backup (backup backup_upload)' "$log"
assert_before "$log" 'Stopping the nightly backup' 'Running the database migrations'
check "all containers healthy" wait_healthy "$P" 300
services_now="$(running_services "$P")"
check "backup runs after the update" grep -qx backup <<<"$services_now"
check "backup_upload runs after the update" grep -qx backup_upload <<<"$services_now"
check_eq "backup_upload runs 1.8.1-live" "$(service_image "$P" backup_upload)" "${BACKEND_REPO}:1.8.1-live"

step "6. a cut-off dump in the spool is removed and never uploaded"
set_env_key BACKUP_NIGHTLY true
set_env_key BACKUP_TIME_UTC "$(date -u -d '+12 hours' +%H:%M)"
run_logged "$up_log" pp_compose "$DIR" up -d || fail "up -d failed" "$up_log"
check "all containers healthy" wait_healthy "$P" 300
wait_for 60 "backup is on again" service_log_has backup '"msg":"nightly backup is on'
rows_before="$(runs_count)"
partial="pp-20200101T000000Z.dump.partial"
check "put ${partial} into the spool" pp_compose "$DIR" exec -T backup_upload sh -c ": > /tmp/${partial}"
check "the file is in the spool" pp_compose "$DIR" exec -T backup_upload sh -c "test -e /tmp/${partial}"
check "restart backup" pp_compose "$DIR" restart backup
wait_for 60 "backup removed ${partial}" pp_compose "$DIR" exec -T backup_upload sh -c "test ! -e /tmp/${partial}"
say "waiting 70 s: one upload check of backup_upload"
sleep 70
if service_log_has backup_upload 'pp-20200101T000000Z'; then
  fail "backup_upload picked up the cut-off dump"
fi
say "ok  backup_upload never touched the cut-off dump"
check_eq "backup_runs rows" "$(runs_count)" "$rows_before"

scenario_end
