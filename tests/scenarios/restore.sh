#!/usr/bin/env bash
# restore: ./restore.sh on a bundled install (on-prem spec 04, D-66). A fresh 1.8.0-test install with tenant A, a
# pg_dump -Fc of its database in backups/ (the command update.sh's restore point runs), then tenant B.
#   refusals    --pitr-time on a bundled install, --non-interactive without --yes, a *.partial dump, an update in
#               progress (.update/plan): each exits 1 with "Nothing was changed.", tenant B still there
#   restore     --dump backups/manual.dump --yes --non-interactive: tenant A there, tenant B gone, healthy, the
#               after-restore report (PP-RST-001) and player-pulse verify in the output, one .update_log line
#               action=restore … result=ok
#   behind      after an update to 1.8.1-live (one extra migration) the same dump restores: the schema is behind, so
#               restore.sh migrates it up to extra1; healthy
# The external-database restore (--pitr-time) runs in the dead-server scenario.
set -euo pipefail
# shellcheck source=tests/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib.sh"
scenario_begin restore

new_project restore
start_s3
fresh_install live no
check "all containers healthy" wait_healthy "$P" 300
check "super admin login" sa_login "$DIR" "${DIR}/initial-admin-password"
check "create tenant pp-test-a" create_tenant pp-test-a

step "a restore point: pg_dump -Fc of the bundled database into backups/manual.dump"
mkdir -p "${DIR}/backups"
chmod 700 "${DIR}/backups"
pp_compose "$DIR" exec -T postgres pg_dump -Fc -U "$(env_value DB_USER "${DIR}/.env")" "$(env_value DB_NAME "${DIR}/.env")" \
  >"${DIR}/backups/manual.dump" 2>"${PP_TEST_WORK}/${P}.pg_dump.err" || fail "pg_dump failed" "${PP_TEST_WORK}/${P}.pg_dump.err"
check "the dump is not empty" test -s "${DIR}/backups/manual.dump"
check "create tenant pp-test-b (after the dump)" create_tenant pp-test-b

# restore_run <log> <restore.sh args...>: ./restore.sh in the install directory, no terminal; returns its exit code.
restore_run() {
  local log="$1"
  shift
  (cd "$DIR" && ./restore.sh "$@" </dev/null) >"$log" 2>&1
}

# The action=restore lines of .update_log (0 when the file isn't there yet).
restore_lines() {
  [ -f "${DIR}/.update_log" ] || { echo 0; return 0; }
  grep -c 'action=restore' "${DIR}/.update_log" || true
}

# assert_refused <description> <restore.sh args...>: exit 1, "Nothing was changed.", tenant B still there.
assert_refused() {
  local desc="$1" log="${PP_TEST_WORK}/${P}.refused.log" rc=0
  shift
  restore_run "$log" "$@" || rc=$?
  [ "$rc" = 1 ] || fail "${desc}: restore.sh exited ${rc}, expected 1" "$log"
  check "${desc}: exit 1 and 'Nothing was changed.'" grep -q 'Nothing was changed\.' "$log"
  check_eq "${desc}: tenant pp-test-b still there" "$(tenant_count "$DIR" pp-test-b)" "1"
}

step "refusals: nothing changes"
assert_refused "--pitr-time on a bundled install" --pitr-time "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --yes --non-interactive
assert_refused "--non-interactive without --yes" --dump backups/manual.dump --non-interactive
: >"${DIR}/backups/manual.dump.partial"
assert_refused "a .partial dump" --dump backups/manual.dump.partial --yes --non-interactive
rm -f "${DIR}/backups/manual.dump.partial"
mkdir -p "${DIR}/.update"
: >"${DIR}/.update/plan"
assert_refused "an update in progress (.update/plan)" --dump backups/manual.dump --yes --non-interactive
rm -f "${DIR}/.update/plan"
# a <DB_NAME>_pre_restore left by a restore that finished (its drop failed) is a stale copy, not an unfinished
# attempt: the live database must never be dropped for it
stale="$(env_value DB_NAME "${DIR}/.env")_pre_restore"
db_sql "$DIR" "CREATE DATABASE \"${stale}\"" >/dev/null
assert_refused "a stale ${stale} from a finished restore" --dump backups/manual.dump --yes --non-interactive
check "the message names the stale copy and the dropdb command" grep -q "dropdb --force .* ${stale}" "${PP_TEST_WORK}/${P}.refused.log"
db_sql "$DIR" "DROP DATABASE \"${stale}\"" >/dev/null
check_eq "no restore line in .update_log after the refusals" "$(restore_lines)" "0"
check "still healthy" wait_healthy "$P" 60

step "./restore.sh --dump backups/manual.dump --yes --non-interactive"
log="${PP_TEST_WORK}/${P}.restore.log"
restore_run "$log" --dump backups/manual.dump --yes --non-interactive || fail "restore.sh failed" "$log"
say "ok  restore.sh exited 0"
check "all containers healthy" wait_healthy "$P" 300
check_eq "tenant pp-test-a (before the dump) is there" "$(tenant_count "$DIR" pp-test-a)" "1"
check_eq "tenant pp-test-b (after the dump) is gone" "$(tenant_count "$DIR" pp-test-b)" "0"
check "the after-restore report warns PP-RST-001 (erasures to re-apply)" grep -qE '^WARN +PP-RST-001 ' "$log"
check "player-pulse verify ran" grep -q '^player-pulse verify, version ' "$log"
check "verify: no problem" bash -c "sed -n '/^player-pulse verify, version /,/^Result: /p' '$log' | grep -qE '^Result: [0-9]+ warnings, 0 problems'"
check_eq ".update_log: restore lines" "$(restore_lines)" "1"
check ".update_log: the restore line says result=ok" bash -c "grep 'action=restore' '${DIR}/.update_log' | grep -q ' result=ok\$'"
check_eq ".update_log: source" "$(log_field "$(grep 'action=restore' "${DIR}/.update_log")" source)" "manual.dump"
check_eq "migrate version = the top, not dirty" "$(db_version "$DIR")" "${MIGRATION_TOP} f"
check "super admin login after the restore" sa_login "$DIR" "${DIR}/initial-admin-password"
# audit A2: the database was set aside, not dropped, and removed only once the restore finished
check "the database was set aside before the dump went in" grep -q '^Setting the current database aside as ' "$log"
check "the database set aside was removed after the restore" grep -q '^Removed .*_pre_restore, the database from before the restore' "$log"
check_eq "no *_pre_restore database is left" "$(db_sql "$DIR" "SELECT count(*) FROM pg_database WHERE datname LIKE '%\\_pre\\_restore'")" "0"

step "an older schema: update to 1.8.1-live (one extra migration), then restore the same dump"
extra1=$((MIGRATION_TOP + 1))
log="${PP_TEST_WORK}/${P}.update-live.log"
run_update "$DIR" "$log" 1.8.1-live --offline "$(bundle_path nextlive)" --yes || fail "the update to 1.8.1-live failed" "$log"
check_eq "migrate version = extra1 after the update" "$(db_version "$DIR")" "${extra1} f"
log="${PP_TEST_WORK}/${P}.restore-behind.log"
restore_run "$log" --dump backups/manual.dump --yes --non-interactive || fail "restore.sh of an older schema failed" "$log"
say "ok  restore.sh exited 0"
check "the schema was behind and was migrated up" grep -q "The schema is at version ${MIGRATION_TOP}, this version expects ${extra1}: running the migrations" "$log"
check_eq "migrate status: state" "$(migrate_status_field "$DIR" state)" "current"
check_eq "migrate status: db_version" "$(migrate_status_field "$DIR" db_version)" "$extra1"
check "all containers healthy" wait_healthy "$P" 300
check_eq "api runs 1.8.1-live" "$(service_image "$P" api)" "${BACKEND_REPO}:1.8.1-live"
check_eq "tenant pp-test-a is there" "$(tenant_count "$DIR" pp-test-a)" "1"
check_eq ".update_log: the last line is a restore with result=ok" \
  "$(log_field "$(last_update_log_line "$DIR")" action) $(log_field "$(last_update_log_line "$DIR")" result)" "restore ok"
assert_no_restarts "$P"

scenario_end
