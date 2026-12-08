#!/usr/bin/env bash
# Brings a Player Pulse on-premise installation back to a restore point (D-66).
# Usage: ./restore.sh --dump <file> [--restore-point <UTC>] [--yes] [--non-interactive]   bundled database
#        ./restore.sh --pitr-time <UTC> [--yes] [--non-interactive]                       external database, already
#                                                                                         recovered by your provider
#        ./restore.sh --help
#
# A restore:
#   1. checks the install and the arguments (changes nothing) and works out the restore point time
#   2. asks for a confirmation: everything entered after the restore point is lost
#   3. stops the app roles (api connector webhooks worker import whatsapp) and the nightly backup services
#   4. bundled database: drops it and creates it again from the dump, then applies the database roles;
#      external database: nothing, your provider's point-in-time recovery already put it back
#   5. brings the schema to this version (migrate up when the restored database is behind)
#   6. runs the after-restore checks of this version (player-pulse restore)
#   7. starts the CRM and waits until every service is healthy
#   8. checks every app role reports in (player-pulse verify)
#   9. records the restore in .update_log
#  10. prints what to do by hand afterwards
# Never deletes a dump, never writes into backups/, never touches S3 or Valkey.
set -Eeuo pipefail
umask 077
export LC_ALL=C

SCRIPT_BUNDLE_VERSION="1.8.0"
WAIT_TIMEOUT_SECONDS=300
COMPOSE_FILE="docker-compose.on-premise.yml"
UPDATE_LOG=".update_log"
UPDATE_DIR=".update"
PLAN_FILE=".update/plan"
GUIDE_BACKUPS="docs/backups.md"
GUIDE_CHECKS="docs/checks.md"

# the app roles this script stops and checks, when the compose runs them
APP_ROLES="api connector webhooks worker import whatsapp"
# the nightly backup services (profile bundled-db): stopped with the roles, never app roles
BACKUP_SERVICES="backup backup_upload"

DUMP=""
PITR_TIME=""
RESTORE_POINT=""
ASSUME_YES=false
NON_INTERACTIVE=false
SHOW_HELP=false
PROJECT=""
OVERRIDE_ARGS=()
ROLES=()
STOP_EXTRA=()
RUN_LOG=""
TEE_PID=""
# what a stop at this point leaves behind (phase_message): "" nothing changed, stopped, started
PHASE=""
ERR_REPORTED=false
# the command to run again after fixing a failure
RERUN=""
SOURCE=""
DB_AFTER=""
DB_NAME=""
# true once the database was replaced (dump) or the CRM stopped on a recovered one (PITR): every stop after
# that writes the restore line, so update.sh --rollback refuses
DB_TOUCHED=false
RECORDED=false
# the dump's schema version (schema_migrations), read in step 1
DUMP_VERSION=""
# the database as it was before the restore, renamed aside in step 4 and dropped only once a restore finished
KEPT_DB=""
# true when step 1 found the database an earlier, unfinished attempt set aside (check_kept_and_disk)
KEPT_RETRY=false

usage() {
  echo "Player Pulse restore script for bundle ${SCRIPT_BUNDLE_VERSION}"
  echo
  echo "Usage: ./restore.sh --dump <file> [options]       bundled database: restore it from a dump"
  echo "       ./restore.sh --pitr-time <UTC> [options]   external database, already recovered by your"
  echo "                                                   provider's point-in-time recovery"
  echo
  echo "  --dump <file>            a pg_dump -Fc file (backups/pre-update-*.dump or a nightly dump)"
  echo "  --restore-point <UTC>    the time the dump was taken (YYYY-MM-DDTHH:MM:SSZ), when the dump"
  echo "                           doesn't say it"
  echo "  --pitr-time <UTC>        the time your provider recovered the database to (YYYY-MM-DDTHH:MM:SSZ)"
  echo "  --yes                    confirms the restore and starting the CRM after warnings"
  echo "  --non-interactive        never ask; stop where an answer is needed"
  echo
  echo "Everything entered after the restore point is lost. Details: ${GUIDE_BACKUPS}"
}

say() { printf '%s\n' "$@"; }
err() { printf '%s\n' "$@" >&2; }
die() {
  err "$@"
  if [ -n "$KEPT_DB" ]; then
    err "Your database from before the restore is kept, unchanged, as ${KEPT_DB}: ${GUIDE_BACKUPS}, section"
    err "\"Putting the database from before a restore back\", says how to go back to it."
  fi
  [ -z "$RUN_LOG" ] || err "The full output of this run is in ${RUN_LOG}."
  exit 1
}
# A refusal before anything changed.
refuse() { die "$@" "Nothing was changed."; }
# A stop while the CRM is stopped; recorded in .update_log once the database was touched.
die_stopped() {
  [ "$DB_TOUCHED" = false ] || record check-failed
  die "$@" "The CRM is stopped. Fix the cause and run the same command again: ${RERUN}"
}

interactive() { [ "$NON_INTERACTIVE" = false ] && [ -t 0 ]; }

utc_now() { date -u +%Y-%m-%dT%H:%M:%SZ; }

# Succeeds when $1 is YYYY-MM-DDTHH:MM:SSZ and a real time.
valid_utc() {
  [[ "$1" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]] && date -u -d "$1" > /dev/null 2>&1
}

# Prints KEY's value from .env, without a trailing comment or surrounding quotes. Never echoed for secrets.
env_value() {
  grep "^$1=" .env 2>/dev/null | tail -n1 | cut -d= -f2- | sed -e 's/[[:space:]]#.*//' -e 's/[[:space:]]*$//' -e 's/^"\(.*\)"$/\1/' -e "s/^'\(.*\)'$/\1/" || true
}

# Every compose call names the project and the install directory, like update.sh; a *.override.yml in the
# install directory is added.
compose_cur() {
  docker compose -p "$PROJECT" --project-directory . --env-file .env -f "$COMPOSE_FILE" \
    ${OVERRIDE_ARGS[@]+"${OVERRIDE_ARGS[@]}"} "$@"
}

# The command a person types to reach this install's containers.
compose_hint() {
  local hint="docker compose -f ${COMPOSE_FILE}" f
  for f in ${OVERRIDE_ARGS[@]+"${OVERRIDE_ARGS[@]}"}; do
    [ "$f" = "-f" ] || hint="${hint} -f ${f}"
  done
  echo "$hint"
}

# Project name as compose derives it: COMPOSE_PROJECT_NAME from .env, or the directory name.
project_name() {
  local name
  name="$(env_value COMPOSE_PROJECT_NAME)"
  if [ -z "$name" ]; then
    name="$(basename "$PWD" | tr '[:upper:]' '[:lower:]' | tr -cd 'a-z0-9_-' | sed 's/^[^a-z0-9]*//')"
  fi
  echo "$name"
}

# Names every service that isn't running healthy and prints the command that shows its logs (from update.sh).
report_stuck_services() {
  local service state health exit_code ids stuck=()
  ids="$(compose_cur ps -a -q 2>/dev/null || true)"
  [ -n "$ids" ] || return 0
  while read -r service state health exit_code; do
    if [ "$service" = "migrations" ] || [ "$service" = "migrate" ]; then
      [ "$state" = "exited" ] && [ "$exit_code" = "0" ] && continue
    else
      [ "$state" = "running" ] && { [ "$health" = "-" ] || [ "$health" = "healthy" ]; } && continue
    fi
    stuck+=("$service")
    if [ "$state" = "running" ]; then
      err "  - ${service}: ${health}"
    elif [ "$state" = "created" ]; then
      err "  - ${service}: not started"
    else
      err "  - ${service}: ${state} (exit code ${exit_code})"
    fi
  done < <(
    # shellcheck disable=SC2086
    docker inspect -f '{{index .Config.Labels "com.docker.compose.service"}} {{.State.Status}} {{if .State.Health}}{{.State.Health.Status}}{{else}}-{{end}} {{.State.ExitCode}}' $ids 2>/dev/null || true
  )
  if [ ${#stuck[@]} -gt 0 ]; then
    err "See what went wrong with:"
    for service in "${stuck[@]}"; do
      err "  $(compose_hint) logs --tail 50 ${service}"
    done
    return 1
  fi
}

# Prints field $1 (a number, true/false or a plain word) of the one-line JSON $2.
json_field() {
  sed -nE "s/.*\"$1\":(\"([a-z_]*)\"|([0-9]+|true|false)).*/\2\3/p" <<< "$2" | tail -n1
}

# Prints the last line of $1 that is a JSON object.
json_line() {
  printf '%s\n' "$1" | grep '^{' | tail -n1 || true
}

# ── Run log, errors ─────────────────────────────────────────────────────────────────────────────────────────

phase_message() {
  case "$PHASE" in
    stopped) err "The CRM is stopped. Fix the cause and run the same command again: ${RERUN}" ;;
    started) err "The database is restored and the CRM was started. See ${GUIDE_BACKUPS}, section Restore." ;;
    *) err "Nothing was changed." ;;
  esac
}

on_error() {
  # only the script itself reports, once: not a command substitution or a subshell
  if [ "$BASH_SUBSHELL" -ne 0 ] || [ "$ERR_REPORTED" = true ]; then
    return 0
  fi
  ERR_REPORTED=true
  [ "$DB_TOUCHED" = false ] || record check-failed || true
  err ""
  err "Stopped on an unexpected error (restore.sh line $1, see above)."
  phase_message
  [ -z "$RUN_LOG" ] || err "The full output of this run is in ${RUN_LOG}."
}

on_signal() {
  trap - INT TERM HUP ERR
  [ "$DB_TOUCHED" = false ] || record check-failed || true
  err ""
  err "Interrupted."
  phase_message
  [ -z "$RUN_LOG" ] || err "The full output of this run is in ${RUN_LOG}."
  exit 130
}

# Everything this run prints also goes to .update/restore-<UTC>.log (like update.sh's run log). The 10 newest
# restore logs are kept.
start_run_log() {
  local old tee_opts=(-a)
  RUN_LOG="${UPDATE_DIR}/restore-$(date -u +%Y%m%dT%H%M%SZ).log"
  if tee --output-error=warn-nopipe /dev/null < /dev/null > /dev/null 2>&1; then
    tee_opts+=(--output-error=warn-nopipe)
  fi
  exec > >(tee "${tee_opts[@]}" "$RUN_LOG") 2>&1
  TEE_PID=$!
  # shellcheck disable=SC2012
  ls -1t "$UPDATE_DIR"/restore-*.log 2> /dev/null | tail -n +11 | while IFS= read -r old; do
    rm -f -- "$old"
  done || true
}

on_exit() {
  if [ -n "$TEE_PID" ]; then
    exec >&- 2>&-
    wait "$TEE_PID" 2> /dev/null || true
  fi
}

# The same lock as update.sh's (.update/lock): an update and a restore never run at the same time.
acquire_run_lock() {
  [ "${PP_UPDATE_LOCKED:-}" != 1 ] || return 0
  if ! command -v flock > /dev/null 2>&1; then
    err "Warning: flock isn't installed, so nothing stops update.sh or restore.sh from running at the same time."
    return 0
  fi
  exec 9> "${UPDATE_DIR}/lock"
  if ! flock -n 9; then
    refuse "Another update.sh or restore.sh is already running in ${PWD} (it holds ${UPDATE_DIR}/lock)." \
      "Wait for it to finish; its output is in the terminal it was started in."
  fi
  export PP_UPDATE_LOCKED=1
}

# ── Steps ───────────────────────────────────────────────────────────────────────────────────────────────────

# Starts the bundled database container when it isn't running; never recreates a running one (a drifted
# config would otherwise restart the database under a running CRM).
start_postgres() {
  compose_cur up -d --no-recreate --wait --wait-timeout 120 postgres
}

# Step 1, dump: checks that the dump is a pg_dump custom-format archive of this install's database (DB_NAME),
# before anything changes; sets RESTORE_POINT from its "Archive created at" line when --restore-point is absent.
check_dump() {
  local list rc=0 dump_db line
  say "Starting the database container, if it isn't running, to read the dump..."
  start_postgres || refuse "The database container doesn't start (above)."
  list="$(compose_cur exec -T postgres pg_restore --list < "$DUMP" 2>&1)" || rc=$?
  if [ "$rc" -ne 0 ]; then
    err "pg_restore --list failed (exit code ${rc}):"
    printf '%s\n' "$list" | tail -n 5 >&2
    refuse "${DUMP} is not a pg_dump custom-format archive (a .sql, gzipped, truncated or wrong file)." \
      "Use a dump written by update.sh or the nightly backup (pg_dump -Fc)."
  fi
  # the header line reads ";     dbname: <name>" (PostgreSQL 18)
  dump_db="$(sed -n 's/^;[[:space:]]*[Dd]bname:[[:space:]]*//p' <<< "$list" | head -n1 | sed 's/[[:space:]]*$//')"
  if [ -z "$dump_db" ]; then
    refuse "Can't read the database name from ${DUMP} (no dbname line in pg_restore --list)."
  fi
  if [ "$dump_db" != "$DB_NAME" ]; then
    refuse "The dump holds the database ${dump_db}, but this install uses DB_NAME=${DB_NAME} (.env)." \
      "Use a dump of this install, or contact support."
  fi
  check_dump_schema
  check_kept_and_disk
  [ -z "$RESTORE_POINT" ] || return 0
  line="$(sed -n 's/^;[[:space:]]*Archive created at //p' <<< "$list" | head -n1)"
  [ -z "$line" ] || RESTORE_POINT="$(date -u -d "$line" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || true)"
  [ -n "$RESTORE_POINT" ] || refuse "The dump is a valid archive, but its creation time can't be read:" \
    "pass --restore-point <UTC time of the dump>."
}

# Step 1, dump: reads the dump's schema version and refuses, before anything changes, a dump this version can't
# run on: no schema, taken during a failed migration, or from a newer version. A schema newer than this version
# knows is accepted when the current database is at least as new: that is the state after a live rollback, which
# this version runs on (the newer migrations are expand-only).
check_dump_schema() {
  local data line dirty out rc=0 latest live state
  data="$(compose_cur exec -T postgres pg_restore --data-only --table=schema_migrations -f - < "$DUMP" 2>&1)" \
    || refuse "Reading the schema version from ${DUMP} failed:" "$(printf '%s\n' "$data" | tail -n 5)"
  # the table's COPY block: one "<version><TAB><t|f>" line
  line="$(awk '/^COPY [^ ]*schema_migrations /{ getline; print; exit }' <<< "$data")"
  DUMP_VERSION="${line%%$'\t'*}"
  dirty="${line##*$'\t'}"
  [[ "$DUMP_VERSION" =~ ^[0-9]+$ ]] || refuse "${DUMP} holds no Player Pulse schema version (schema_migrations is missing or empty)." \
    "Use a dump of this install, or contact support."
  [ "$dirty" = f ] || refuse "The dump was taken during a failed migration (schema ${DUMP_VERSION}, dirty)." \
    "Use an older dump, or contact support."

  say "Reading the schema version this version expects..."
  out="$(compose_cur run --rm --no-deps -T migrate ./player-pulse migrate status --json < /dev/null 2>> "$RUN_LOG")" || rc=$?
  line="$(json_line "$out")"
  latest="$(json_field binary_latest "$line")"
  live="$(json_field db_version "$line")"
  state="$(json_field state "$line")"
  if [ "$rc" -ne 0 ] || ! [[ "$latest" =~ ^[0-9]+$ && "$live" =~ ^[0-9]+$ ]] || [ -z "$state" ]; then
    err "Reading the schema version failed (exit code ${rc}). The last lines it printed:"
    printf '%s\n' "$out" | tail -n 20 >&2
    refuse "The logs of that command are in the run log."
  fi
  if (( DUMP_VERSION > latest )); then
    if [ "$state" = ahead ] && (( DUMP_VERSION <= live )); then
      say "The dump's schema ${DUMP_VERSION} is newer than this version's ${latest}, as the current database's is"
      say "(${live}, after a live rollback): this version runs on it."
    else
      refuse "The dump is from a newer version (schema ${DUMP_VERSION}, this version expects ${latest})." \
        "Install the version it came from, then restore."
    fi
  fi
}

# Step 1, dump: decides what step 4 does with a database left aside by an earlier run, and checks the disk has
# room for the restored database next to the one set aside. Both refuse before anything changes.
# A leftover <DB_NAME>_pre_restore is an earlier attempt's only when the last .update_log line is a restore that
# didn't end ok: then DB_NAME holds that attempt's half restore and is replaced (KEPT_RETRY). Otherwise it is a
# stale copy whose drop failed after a finished restore, and DB_NAME holds the live data: refuse.
check_kept_and_disk() {
  local kept="${DB_NAME:0:50}_pre_restore" last db_user free_kb live_kb kept_kb dump_kb need_kb have_kb
  db_user="$(env_value DB_USER)"
  if db_exists "$kept"; then
    last="$(tail -n1 "$UPDATE_LOG" 2>/dev/null || true)"
    if [[ "$last" == *" action=restore "* && "$last" != *" result=ok" ]]; then
      KEPT_RETRY=true
      say "An earlier restore attempt didn't finish; the database from before it is kept as ${kept} and stays."
    else
      refuse "A database ${kept} from an earlier restore is still there, and that restore finished: it is an old" \
        "copy. Remove it first, then run the same command again:" \
        "  $(compose_hint) exec -T postgres dropdb --force -U ${db_user} ${kept}"
    fi
  fi

  # sizes in KB; the restored database is estimated as the bigger of the database it replaces and 3 times the
  # compressed dump (pg_dump -Fc compresses about 3 to 10 times)
  live_kb="$(pg_sql "SELECT coalesce(max(pg_database_size(datname)), 0) / 1024 FROM pg_database WHERE datname = '${DB_NAME}'")"
  kept_kb=0
  [ "$KEPT_RETRY" = false ] || kept_kb="$(pg_sql "SELECT pg_database_size('${kept}') / 1024")"
  dump_kb="$(( $(wc -c < "$DUMP") / 1024 ))"
  free_kb="$(compose_cur exec -T postgres df -Pk /var/lib/postgresql | awk 'NR == 2 { print $4 }')"
  if ! [[ "$live_kb" =~ ^[0-9]+$ && "$kept_kb" =~ ^[0-9]+$ && "$free_kb" =~ ^[0-9]+$ ]]; then
    refuse "Can't read the database size or the free disk space of the database container (above)."
  fi
  need_kb=$(( dump_kb * 3 ))
  if [ "$KEPT_RETRY" = true ]; then
    # DB_NAME (the earlier attempt's half restore) is dropped first: its space comes back
    if (( kept_kb > need_kb )); then need_kb=$kept_kb; fi
    have_kb=$(( free_kb + live_kb ))
  else
    if (( live_kb > need_kb )); then need_kb=$live_kb; fi
    have_kb=$free_kb
  fi
  need_kb=$(( need_kb + 1024 * 1024 ))
  if (( have_kb < need_kb )); then
    refuse "Not enough free disk for the restore: it needs about $(( need_kb / 1024 )) MB (the restored database next to" \
      "the one kept until the restore finished, plus 1 GB), the database's disk has $(( have_kb / 1024 )) MB." \
      "Free some space (old dumps in backups/, docker image prune), then run the same command again."
  fi
}

# psql as the database owner on the maintenance database; $1 = one SQL statement. Prints the rows, tuples only.
pg_sql() {
  compose_cur exec -T postgres psql -X -q -v ON_ERROR_STOP=1 -At -U "$(env_value DB_USER)" -d postgres -c "$1"
}

db_exists() {
  [ "$(pg_sql "SELECT 1 FROM pg_database WHERE datname = '$1'")" = 1 ]
}

# Renames database $1 to $2, after closing its connections (the monitoring exporter may hold some).
rename_db() {
  local i
  pg_sql "ALTER DATABASE \"$1\" WITH ALLOW_CONNECTIONS false" || return 1
  for i in 1 2 3 4 5; do
    pg_sql "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname = '$1' AND pid <> pg_backend_pid()" > /dev/null || true
    if pg_sql "ALTER DATABASE \"$1\" RENAME TO \"$2\"" 2> /dev/null; then
      return 0
    fi
    sleep "$i"
  done
  pg_sql "ALTER DATABASE \"$1\" RENAME TO \"$2\""
}

# After a finished restore: the database set aside in step 4 isn't needed any more. A failed drop only warns.
drop_kept_db() {
  local kept="$KEPT_DB"
  [ -n "$kept" ] || return 0
  KEPT_DB=""
  if pg_sql "DROP DATABASE IF EXISTS \"${kept}\" WITH (FORCE)"; then
    say "Removed ${kept}, the database from before the restore."
  else
    err "Warning: removing ${kept}, the database from before the restore, failed (above). It only takes disk space:"
    err "  $(compose_hint) exec -T postgres dropdb --force -U $(env_value DB_USER) ${kept}"
  fi
}

# Appends the restore to .update_log, once per run; $1 = ok | unhealthy | check-failed | not-started.
# Any line with action=restore makes update.sh --rollback refuse, so it is written on every stop after the
# database was touched.
record() {
  [ "$RECORDED" = false ] || return 0
  RECORDED=true
  echo "time=$(utc_now) action=restore source=${SOURCE} restore_point=${RESTORE_POINT} db_after=${DB_AFTER:-unknown} result=$1" >> "$UPDATE_LOG"
}

# Step 10: what the admin does by hand.
print_after() {
  say ""
  say "After the restore:"
  say "  - Re-apply the player erasures made after ${RESTORE_POINT} by hand (PP-RST-001, ${GUIDE_CHECKS}#pp-rst-001)."
  say "  - Ask the owners of the WhatsApp numbers listed above to link them again if they show"
  say "    \"connection problem\" or \"logged out\"."
  say "  - Files deleted from storage within the last 35 days are still there; nothing to do for them."
}

# Step 4, bundled database: set the current database aside (renamed, never dropped here) and create it again
# from the dump, so tables a later migration added don't survive; then the roles' grants and default privileges
# for the restored tables. The database set aside is dropped once the restore finished (drop_kept_db).
restore_dump() {
  local db_user kept="${DB_NAME:0:50}_pre_restore"
  db_user="$(env_value DB_USER)"
  say "Replacing the database ${DB_NAME} with ${DUMP}..."
  DB_TOUCHED=true
  if [ "$KEPT_RETRY" = true ]; then
    # an earlier attempt already set the database aside: what DB_NAME holds now is that attempt's restore
    # (check_kept_and_disk decided it from .update_log; a stale copy was refused there)
    KEPT_DB="$kept"
    say "The database from before the first restore attempt is kept as ${kept}; replacing ${DB_NAME} again."
    compose_cur exec -T postgres dropdb --force --if-exists -U "$db_user" "$DB_NAME" \
      || die_stopped "Removing the earlier attempt's database ${DB_NAME} failed (above)."
  elif db_exists "$DB_NAME"; then
    say "Setting the current database aside as ${kept} until the restore is finished..."
    rename_db "$DB_NAME" "$kept" \
      || die_stopped "Setting the current database aside failed (above); it was not changed. If it now refuses" \
        "connections: $(compose_hint) exec -T postgres psql -U ${db_user} -d postgres -c 'ALTER DATABASE \"${DB_NAME}\" WITH ALLOW_CONNECTIONS true'"
    KEPT_DB="$kept"
  fi
  if ! compose_cur exec -T postgres pg_restore --create -U "$db_user" -d postgres < "$DUMP"; then
    record check-failed
    die "Restoring the dump failed (above). The CRM is stopped." \
      "Fix the cause (free disk space: the restore needs room for a second copy of the database) and run the" \
      "same command again: ${RERUN}"
  fi
  say "Applying the database roles..."
  if ! ./postgres/apply-roles.sh "$COMPOSE_FILE"; then
    die_stopped "Applying the database roles to the restored database failed (above)."
  fi
}

# Step 5: brings the schema to this version.
migrate_schema() {
  local out rc=0 line state db_version latest dirty after error
  say "Reading the schema version of the restored database..."
  out="$(compose_cur run --rm --no-deps -T migrate ./player-pulse migrate status --json < /dev/null 2>> "$RUN_LOG")" || rc=$?
  line="$(json_line "$out")"
  state="$(json_field state "$line")"
  db_version="$(json_field db_version "$line")"
  latest="$(json_field binary_latest "$line")"
  dirty="$(json_field dirty "$line")"
  if [ "$rc" -ne 0 ] || [ -z "$state" ] || [ -z "$db_version" ] || [ -z "$latest" ] || [ -z "$dirty" ]; then
    err "Reading the schema version failed (exit code ${rc}). The last lines it printed:"
    printf '%s\n' "$out" | tail -n 20 >&2
    die_stopped "The logs of that command are in the run log."
  fi
  DB_AFTER="$db_version"
  case "$state" in
    current)
      say "The schema is at version ${db_version}, the one this version expects."
      ;;
    dirty)
      die_stopped "The restored database was taken during a failed migration (version ${db_version}, dirty). Use an older dump, or contact support."
      ;;
    ahead)
      # a dump from a newer version was refused in step 1; here it is the state after a live rollback (expand-only
      # migrations this version runs on), or a recovered external database: the checks and verify below decide
      say "The schema is at version ${db_version}, newer than this version's ${latest} (the state after a live"
      say "rollback): this version runs on it; the checks below confirm it."
      ;;
    empty)
      die_stopped "The restored database has no schema: it doesn't hold a Player Pulse database. Check the dump or the recovered database."
      ;;
    behind)
      say "The schema is at version ${db_version}, this version expects ${latest}: running the migrations..."
      rc=0
      out="$(compose_cur run --rm --no-deps -T migrate ./player-pulse migrate up --json < /dev/null 2>> "$RUN_LOG")" || rc=$?
      line="$(json_line "$out")"
      state="$(json_field state "$line")"
      after="$(json_field after "$line")"
      error="$(sed -nE 's/.*"error":"(.*)"\}$/\1/p' <<< "$line")"
      if [ -z "$state" ] || [ -z "$after" ]; then
        err "The migrations ended with exit code ${rc} and an outcome that can't be read. The last lines they printed:"
        printf '%s\n' "$out" | tail -n 20 >&2
        die_stopped "The logs of that command are in the run log."
      fi
      DB_AFTER="$after"
      if [ "$rc" -ne 0 ]; then
        die_stopped "The migrations failed at schema ${after} (${state}): ${error:-see the run log}"
      fi
      say "The schema is at version ${after}."
      ;;
    *)
      die_stopped "The schema state '${state}' is not one this script knows. Send this output to support."
      ;;
  esac
}

# Step 6: the after-restore checks of this version.
run_restore_checks() {
  local rc=0 answer
  say ""
  say "Running the after-restore checks..."
  compose_cur run --rm --no-deps -T tools ./player-pulse restore --restore-point "$RESTORE_POINT" < /dev/null 2>> "$RUN_LOG" || rc=$?
  case "$rc" in
    0) ;;
    1)
      record check-failed
      die "A check failed (above). The CRM stays stopped. Fix it and run the same command again: ${RERUN}"
      ;;
    3)
      say "" "The report above shows warnings: PP-RST-001 lists erasures to re-apply by hand, PP-RST-002 the WhatsApp"
      say "numbers to check after the start."
      if [ "$ASSUME_YES" = false ] && interactive; then
        if ! read -r -p "Start the CRM? [Y/n] " answer || [[ "$answer" =~ ^(n|N|no|No)$ ]]; then
          record not-started
          print_after
          die "Stopped. The database is restored; the CRM is stopped." \
            "Start it with: $(compose_hint) up -d --wait"
        fi
      fi
      ;;
    *)
      die_stopped "This script called the tool wrongly (exit code ${rc}): send this output to support."
      ;;
  esac
}

# Steps 7 and 8: start, wait for healthy, verify.
start_and_verify() {
  local t0 rc=0 roles_csv
  t0="$(utc_now)"
  say ""
  say "Starting the CRM..."
  if ! compose_cur up -d --wait --wait-timeout "$WAIT_TIMEOUT_SECONDS"; then
    PHASE="started"
    err "Not every service is healthy after ${WAIT_TIMEOUT_SECONDS} s:"
    report_stuck_services || true
    record unhealthy
    print_after
    die "The CRM is not healthy. Nothing was rolled back: the database is restored." \
      "Fix the services above, then check with: $(compose_hint) ps"
  fi
  PHASE="started"
  roles_csv="$(IFS=,; echo "${ROLES[*]}")"
  say ""
  say "Checking every app role reports in..."
  compose_cur run --rm --no-deps -T tools ./player-pulse verify --roles "$roles_csv" --since "$t0" < /dev/null 2>> "$RUN_LOG" || rc=$?
  case "$rc" in
    0|3) ;;
    1)
      record unhealthy
      print_after
      die "The CRM started, but not every role reports in (above)." \
        "The database is restored and the CRM runs; nothing was rolled back." \
        "See a role's logs with: $(compose_hint) logs --tail 50 <role>" \
        "then check again with: $(compose_hint) run --rm --no-deps -T tools ./player-pulse verify --roles ${roles_csv}"
      ;;
    *)
      record unhealthy
      print_after
      die "This script called the tool wrongly (exit code ${rc}): send this output to support." \
        "The database is restored and the CRM runs; nothing was rolled back." \
        "Check the roles with: $(compose_hint) run --rm --no-deps -T tools ./player-pulse verify --roles ${roles_csv}"
      ;;
  esac
}

restore() {
  local services service db_host

  # 3.2 refusals: nothing changes before the confirmation
  if [ ! -f .env ] || [ ! -f "$COMPOSE_FILE" ]; then
    refuse "This isn't an install directory: .env or ${COMPOSE_FILE} is missing in ${PWD}."
  fi
  docker compose version > /dev/null 2>&1 || refuse "Docker Compose isn't available: install Docker with the compose plugin."
  PROJECT="$(project_name)"
  [ -n "$PROJECT" ] || refuse "Can't work out the compose project name: set COMPOSE_PROJECT_NAME in .env."
  local override_file
  override_file="$(find . -maxdepth 1 -name '*.override.yml' -print -quit)"
  if [ -n "$override_file" ]; then
    say "Using the override file ${override_file}."
    OVERRIDE_ARGS=(-f "$override_file")
  fi
  if ! compose_cur --profile tools config --services 2>/dev/null | grep -qx tools; then
    refuse "This install runs a version before 1.8.0; follow ${GUIDE_BACKUPS}, section Restore."
  fi
  [ ! -f "$PLAN_FILE" ] || refuse "An update is in progress. Follow the steps it printed, or run ./update.sh --rollback."
  mkdir -p "$UPDATE_DIR"
  chmod 700 "$UPDATE_DIR"
  acquire_run_lock
  start_run_log
  trap on_exit EXIT
  trap 'on_error $LINENO' ERR
  trap on_signal INT TERM HUP

  db_host="$(env_value DB_HOST)"
  DB_NAME="$(env_value DB_NAME)"
  [ -n "$DB_NAME" ] || refuse "DB_NAME is not set in .env."
  if [ -n "$DUMP" ] && [ -n "$db_host" ]; then
    refuse "This install uses an external database (DB_HOST=${db_host}): --dump is for the bundled database." \
      "Recover it with your provider's point-in-time recovery, then run: ./restore.sh --pitr-time <UTC>"
  fi
  if [ -n "$PITR_TIME" ] && [ -z "$db_host" ]; then
    refuse "This install uses the bundled database: --pitr-time is for an external one." \
      "Restore it from a dump: ./restore.sh --dump <file>"
  fi

  services="$(compose_cur config --services)"
  for service in $APP_ROLES; do
    if grep -qx "$service" <<< "$services"; then
      ROLES+=("$service")
    fi
  done
  # the nightly backup (bundled database only): stopped with the roles, so no dump runs on a half-restored
  # database; step 7's up starts it again. A dump already in its spool is the database before the restore and is
  # uploaded as it is.
  for service in $BACKUP_SERVICES; do
    if grep -qx "$service" <<< "$services"; then
      STOP_EXTRA+=("$service")
    fi
  done

  # 1. restore point time
  if [ -n "$DUMP" ]; then
    SOURCE="$(basename "$DUMP")"
    check_dump
  else
    SOURCE="pitr"
    RESTORE_POINT="$PITR_TIME"
  fi

  # 2. confirm
  say ""
  if [ -n "$DUMP" ]; then
    say "Restoring: replaces the database ${DB_NAME} of project ${PROJECT} with the dump ${DUMP}"
  else
    say "Restoring: the database ${DB_NAME} of project ${PROJECT}, DB_HOST=${db_host} (recovered by your provider)"
  fi
  say "Restore point: ${RESTORE_POINT} (UTC)"
  say "Everything entered after that time is lost. The CRM is stopped until the restore is finished."
  if [ "$ASSUME_YES" = false ]; then
    interactive || refuse "Re-run with --yes to confirm the restore."
    local answer
    if ! read -r -p "Type restore to go on: " answer || [ "$answer" != "restore" ]; then
      refuse "Stopped."
    fi
  fi

  # 3. stop
  PHASE="stopped"
  if [ -n "$DUMP" ]; then
    start_postgres || die_stopped "The database container doesn't start (above)."
  else
    DB_TOUCHED=true
  fi
  if [ $(( ${#ROLES[@]} + ${#STOP_EXTRA[@]} )) -gt 0 ]; then
    say "" "Stopping ${ROLES[*]} ${STOP_EXTRA[*]}..."
    compose_cur stop ${ROLES[@]+"${ROLES[@]}"} ${STOP_EXTRA[@]+"${STOP_EXTRA[@]}"}
  fi

  # 4. database
  if [ -n "$DUMP" ]; then
    restore_dump
  fi

  # 5. schema, 6. checks
  migrate_schema
  run_restore_checks

  # 7. start, 8. verify, 9. record, 10. after
  start_and_verify
  record ok
  drop_kept_db
  say "" "The restore is finished: the database is back at ${RESTORE_POINT} (schema ${DB_AFTER}) and the CRM runs."
  print_after
}

main() {
  local arg
  for arg in "$@"; do
    RERUN="${RERUN:+${RERUN} }${arg}"
  done
  RERUN="./restore.sh${RERUN:+ ${RERUN}}"

  while [ $# -gt 0 ]; do
    case "$1" in
      --help|-h) SHOW_HELP=true ;;
      --yes) ASSUME_YES=true ;;
      --non-interactive) NON_INTERACTIVE=true ;;
      --dump|--pitr-time|--restore-point)
        [ $# -ge 2 ] && [ -n "$2" ] || refuse "$1 needs a value."
        case "$1" in
          --dump) DUMP="$2" ;;
          --pitr-time) PITR_TIME="$2" ;;
          --restore-point) RESTORE_POINT="$2" ;;
        esac
        shift
        ;;
      -*)
        # only the flag's name: a --flag=value may carry something that must not be printed
        err "Unknown option: ${1%%=*}. Nothing was changed."
        err "See ./restore.sh --help"
        exit 1
        ;;
      *)
        err "Unexpected argument (not an option). Nothing was changed."
        err "See ./restore.sh --help"
        exit 1
        ;;
    esac
    shift
  done

  if [ "$SHOW_HELP" = true ]; then
    usage
    exit 0
  fi

  if [ -z "$DUMP" ] && [ -z "$PITR_TIME" ]; then
    usage >&2
    exit 1
  fi
  [ -z "$DUMP" ] || [ -z "$PITR_TIME" ] || refuse "Pass either --dump (bundled database) or --pitr-time (external database), not both."
  [ -z "$RESTORE_POINT" ] || [ -n "$DUMP" ] || refuse "--restore-point goes with --dump; with --pitr-time the restore point is that time."
  if [ -n "$PITR_TIME" ] && ! valid_utc "$PITR_TIME"; then
    refuse "--pitr-time must be a UTC time like 2026-12-08T03:00:00Z."
  fi
  if [ -n "$RESTORE_POINT" ] && ! valid_utc "$RESTORE_POINT"; then
    refuse "--restore-point must be a UTC time like 2026-12-08T03:00:00Z."
  fi
  if [ -n "$DUMP" ]; then
    [[ "$DUMP" != *.partial ]] || refuse "${DUMP} is an unfinished dump (.partial): use a finished one."
    [ -f "$DUMP" ] && [ -r "$DUMP" ] || refuse "Can't read the dump ${DUMP}: it must be a readable file."
    DUMP="$(cd "$(dirname "$DUMP")" && pwd)/$(basename "$DUMP")"
  fi

  if [ -n "${PP_INSTALL_DIR:-}" ]; then
    cd "$PP_INSTALL_DIR" || refuse "Can't enter the install directory ${PP_INSTALL_DIR}."
  else
    cd "$(dirname "${BASH_SOURCE[0]}")" || exit 1
  fi

  say "Player Pulse restore script for bundle ${SCRIPT_BUNDLE_VERSION}"
  say
  restore
}

main "$@"
