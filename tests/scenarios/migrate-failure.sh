#!/usr/bin/env bash
# migrate-failure (spec 07 §3.5, W2 spec 09): updates from a fresh 1.8.0-test install to test releases whose
# `migrate up` exits 1 (an extra migration with invalid SQL, added only in the harness's copy of the backend, and
# declared in that copy's migration manifest):
#   live           1.8.1-badmig, single-transaction: the binary marks it clean, the old version still serves,
#                  `migrate status` isn't dirty, the message has the re-run line, and that re-run, run as written,
#                  gets to the migrations again (no "stopped halfway")
#   stopped single 1.8.1-badmigsingle, the stop migration itself fails and is single-transaction: marked clean by
#                  the binary, the old roles start again, no restore advice (W01)
#   stopped        1.8.1-badmigstop, the bad file multi-step and stop-the-app: the CRM stays stopped, the
#                  restore point is written after the stop; the printed restore commands, run as written, then
#                  update.sh --rollback --yes, bring it back
#   stopped below  1.8.1-badmigbelow, the bad file below the stop migration: it fails in the live part, so nothing
#                  was stopped, no restore point was taken, and the old version still serves
#   undeclared     1.8.1-badmigundecl, a live failure in a multi-step file: stays dirty, "send this output to support"
#   live part      1.8.1-livepart: the file below the stop migration runs while the API answers, then the stop,
#                  the restore point, the rest; healthy
# Only the multi-step case puts schema_migrations back by hand (test plumbing): every other failure is left clean
# by the binary itself.
set -euo pipefail
# shellcheck source=tests/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib.sh"
scenario_begin migrate-failure

APP_ROLE_LIST=" api connector webhooks worker import whatsapp "

assert_serving() {
  check "1.8.0-test healthy" wait_healthy "$P" 300
  check_eq ".bundle_version" "$(cat "${DIR}/.bundle_version")" "$TEST_VERSION"
  check_eq "api runs ${TEST_VERSION}" "$(service_image "$P" api)" "${BACKEND_REPO}:${TEST_VERSION}"
  check "the API answers" bash -c "curl -s -o /dev/null -w '%{http_code}' -H 'Host: ${CRM_HOST}' http://127.0.0.1:${API_PORT}/api/v1/bootstrap | grep -qv '^000\$'"
}

new_project migrate-failure
start_s3
fresh_install live no
check "1.8.0-test healthy" wait_healthy "$P" 300

step "live: 1.8.1-badmig"
log="${PP_TEST_WORK}/${P}.badmig.log"
if run_update "$DIR" "$log" 1.8.1-badmig --offline "$(bundle_path badmig)" --yes; then
  fail "an update whose migrations fail exited 0" "$log"
fi
check "the message has the re-run line" grep -q 'Re-run the same command' "$log"
check "the message says the old version still serves" grep -q 'old version is still serving' "$log"
# W14: the run's whole output is also in .update/update-<UTC>.log, and the failure names that file
check "the message names the run log" grep -q 'The full output of this run is in .update/update-.*\.log' "$log"
run_log="$(sed -n 's/^The full output of this run is in //; s/\.$//p' "$log" | tail -n1)"
check "the run log holds the migrate step" grep -q 'Running the database migrations' "${DIR}/${run_log}"
assert_serving
check_eq "migrate version = before the update, not dirty" "$(db_version "$DIR")" "${MIGRATION_TOP} f"
check_eq "migrate status: not dirty" "$(migrate_status_field "$DIR" dirty)" "false"
check_eq "migrate status: state current (1.8.0-test's schema)" "$(migrate_status_field "$DIR" state)" "current"
check "no Stopping line (a live update)" bash -c "! grep -q '${ROLE_STOP_LINE}' '$log'"

step "live: the re-run the message asks for"
log="${PP_TEST_WORK}/${P}.badmig.rerun.log"
if run_update "$DIR" "$log" 1.8.1-badmig --offline "$(bundle_path badmig)" --yes; then
  fail "the re-run of an update whose migrations fail exited 0" "$log"
fi
if grep -q 'stopped halfway' "$log"; then
  fail "the re-run stopped on a dirty database instead of retrying the migrations" "$log"
fi
check "the re-run got to the migrations again" grep -q 'Running the database migrations' "$log"
check "the re-run's message says the old version still serves" grep -q 'old version is still serving' "$log"
assert_serving
check_eq "migrate version = before the update, not dirty" "$(db_version "$DIR")" "${MIGRATION_TOP} f"

step "stopped, the stop migration itself fails and is declared single-transaction: 1.8.1-badmigsingle (W01)"
log="${PP_TEST_WORK}/${P}.badmigsingle.log"
if run_update "$DIR" "$log" 1.8.1-badmigsingle --offline "$(bundle_path badmigsingle)" --yes; then
  fail "an update whose migrations fail exited 0" "$log"
fi
check "the roles were stopped for the stop migration" grep -q "$ROLE_STOP_LINE" "$log"
check "the old version is serving again" grep -q 'old version is serving again' "$log"
if grep -q 'To get back to the state before the update' "$log"; then
  fail "the message sends the admin to the restore point although nothing was left behind" "$log"
fi
assert_serving
check_eq "migrate version = before the update, not dirty" "$(db_version "$DIR")" "${MIGRATION_TOP} f"

step "stopped, the bad file declared: 1.8.1-badmigstop"
log="${PP_TEST_WORK}/${P}.badmigstop.log"
# W39: the half dump of a run that was killed is removed when the next restore point is written
mkdir -p "${DIR}/backups"
printf 'half a dump' > "${DIR}/backups/pre-update-killed.dump.partial"
if run_update "$DIR" "$log" 1.8.1-badmigstop --offline "$(bundle_path badmigstop)" --yes; then
  fail "an update whose migrations fail exited 0" "$log"
fi
check "no *.dump.partial is left in backups/ (W39)" test -z "$(find "${DIR}/backups" -name '*.dump.partial')"
check "the restore point itself was written" test -n "$(find "${DIR}/backups" -name 'pre-update-*.dump')"
# the restore point is taken after the app roles stopped, so it holds every write the old version made
stop_line="$(grep -n "$ROLE_STOP_LINE" "$log" | head -n1 | cut -d: -f1)"
dump_line="$(grep -n '^Writing the restore point' "$log" | head -n1 | cut -d: -f1)"
[ -n "$stop_line" ] && [ -n "$dump_line" ] && [ "$stop_line" -lt "$dump_line" ] \
  || fail "the restore point wasn't written after the app roles stopped (stop line '${stop_line}', dump line '${dump_line}')" "$log"
say "ok  the restore point is written after the app roles stopped"
running="$(running_services "$P" | tr '\n' ' ')"
for role in $APP_ROLE_LIST; do
  [[ " $running " != *" $role "* ]] || fail "app role ${role} runs after the failed stopped migrate (running: ${running})"
done
say "ok  the CRM stays stopped"
check_eq ".update_log: result" "$(log_field "$(last_update_log_line "$DIR")" result)" "migrate-failed"

# W07: --rollback with --yes before anything was restored must not start the old version on the dirty database
log_early="${PP_TEST_WORK}/${P}.badmigstop.early-rollback.log"
if run_update "$DIR" "$log_early" --rollback --yes; then
  fail "update.sh --rollback --yes started the old version on a dirty database" "$log_early"
fi
check "the early --rollback names the dirty database" grep -q 'half-migrated' "$log_early"
running="$(running_services "$P" | tr '\n' ' ')"
for role in $APP_ROLE_LIST; do
  [[ " $running " != *" $role "* ]] || fail "app role ${role} runs after a refused --rollback (running: ${running})"
done
say "ok  the early --rollback was refused and the CRM stays stopped"

# W38: the plan of the stopped update names this version, so a re-run re-verifies the stage it left instead of
# downloading again
log_again="${PP_TEST_WORK}/${P}.badmigstop.again.log"
if run_update "$DIR" "$log_again" 1.8.1-badmigstop --offline "$(bundle_path badmigstop)" --yes; then
  fail "the re-run of a stopped update on a half-migrated database exited 0" "$log_again"
fi
check "the re-run reused the verified stage (W38)" grep -q 'Reusing the 1.8.1-badmigstop files an earlier attempt downloaded' "$log_again"
# a damaged stage and a damaged offline file: the fetch fails, and the message knows the CRM may be stopped
stage="${DIR}/.update/1.8.1-badmigstop"
cp -a "$stage" "${stage}.keep"
for f in "$stage"/player-pulse-*.tar.gz; do printf 'x' >> "$f"; done
head -c 4096 "$(bundle_path badmigstop)" > "${PP_TEST_WORK}/${P}.broken-offline.tar"
log_broken="${PP_TEST_WORK}/${P}.badmigstop.broken.log"
if run_update "$DIR" "$log_broken" 1.8.1-badmigstop --offline "${PP_TEST_WORK}/${P}.broken-offline.tar" --yes; then
  fail "an update from a damaged offline bundle exited 0" "$log_broken"
fi
check "the failure says the earlier attempt is unfinished (W38)" grep -q 'An earlier attempt left this update unfinished: .* stopped for it' "$log_broken"
if grep -q 'Nothing was changed' "$log_broken"; then
  fail "the failure says nothing was changed while the CRM is stopped" "$log_broken"
fi
check "the plan is kept" test -s "${DIR}/.update/plan"
rm -rf "$stage"
mv "${stage}.keep" "$stage"
mapfile -t restore_cmds < <(sed -n '/To get back to the state before the update/,/update.sh --rollback/p' "$log" \
  | sed -nE 's/^[[:space:]]+(docker compose .*)$/\1/p')
[ "${#restore_cmds[@]}" -ge 3 ] || fail "the message has no restore commands to run" "$log"
for c in "${restore_cmds[@]}"; do
  say "restore: ${c}"
  (cd "$DIR" && bash -c "$c") >>"${log}.restore" 2>&1 || fail "the printed restore command failed: ${c}" "${log}.restore"
done
log2="${PP_TEST_WORK}/${P}.badmigstop.rollback.log"
run_update "$DIR" "$log2" --rollback --yes || fail "update.sh --rollback after the restore failed" "$log2"
assert_serving
check_eq "migrate version = before the update, not dirty" "$(db_version "$DIR")" "${MIGRATION_TOP} f"
# W42: the stage was kept for the down files; the finished --rollback removes it
check "the finished --rollback removed the stage" test ! -e "$stage"

step "stopped, the bad file below the stop migration: 1.8.1-badmigbelow (fails in the live part)"
log="${PP_TEST_WORK}/${P}.badmigbelow.log"
running_before="$(running_services "$P" | sort | tr '\n' ' ')"
dumps_before="$(find "${DIR}/backups" -name 'pre-update-*.dump' 2>/dev/null | wc -l | tr -d ' ')"
if run_update "$DIR" "$log" 1.8.1-badmigbelow --offline "$(bundle_path badmigbelow)" --yes; then
  fail "an update whose migrations fail exited 0" "$log"
fi
check "the failure is in the live part" grep -q "^Running the database migrations below $((MIGRATION_TOP + 2)) while ${TEST_VERSION} keeps serving" "$log"
check "the message says the old version still serves and nothing was stopped" grep -q 'old version is still serving; nothing was stopped' "$log"
check "nothing was stopped" bash -c "! grep -q '${ROLE_STOP_LINE}' '$log'"
check "no restore point was written" bash -c "! grep -q '^Writing the restore point' '$log'"
check_eq "no new dump in backups/" "$(find "${DIR}/backups" -name 'pre-update-*.dump' 2>/dev/null | wc -l | tr -d ' ')" "$dumps_before"
assert_serving
check_eq "the services running = before the update" "$(running_services "$P" | sort | tr '\n' ' ')" "$running_before"
check_eq "migrate version = before the update, not dirty" "$(db_version "$DIR")" "${MIGRATION_TOP} f"

step "live, the bad file multi-step: 1.8.1-badmigundecl (W06)"
log="${PP_TEST_WORK}/${P}.badmigundecl.log"
if run_update "$DIR" "$log" 1.8.1-badmigundecl --offline "$(bundle_path badmigundecl)" --yes; then
  fail "an update whose migrations fail exited 0" "$log"
fi
check "the message says the database stays half-migrated" grep -q "The database stays marked half-migrated (version $((MIGRATION_TOP + 1)), dirty)" "$log"
check "the message says to send the output to support" grep -qi 'send this output to support' "$log"
check "the message says the old version still serves" grep -q 'old version is still serving' "$log"
assert_serving
check_eq "the database stays dirty at the bad migration" "$(db_version "$DIR")" "$((MIGRATION_TOP + 1)) t"
# test plumbing: put the database back so a later case starts clean
db_sql "$DIR" "UPDATE schema_migrations SET version = ${MIGRATION_TOP}, dirty = false" >/dev/null
check_eq "migrate version reset" "$(db_version "$DIR")" "${MIGRATION_TOP} f"

step "a second update.sh while one holds the lock is refused, and changes nothing (W11)"
# test plumbing: the earlier failed runs of 1.8.1-badmig left their stage; only a stage made by the refused run counts
rm -rf "${DIR}/.update/1.8.1-badmig"
(cd "$DIR" && exec flock .update/lock sleep 31) &
sleep 2
log="${PP_TEST_WORK}/${P}.lock.log"
if run_update "$DIR" "$log" 1.8.1-badmig --offline "$(bundle_path badmig)" --yes; then
  fail "a second update.sh ran while the lock was held" "$log"
fi
check "the message says another update.sh is running" grep -q 'Another update.sh is already running' "$log"
check "the second run left no stage" test ! -e "${DIR}/.update/1.8.1-badmig"
pkill -f 'sleep 31' || true
wait || true
assert_serving

step "a running migrate container of the project is refused (W11)"
pg_tag="$(awk '$1 == "postgres" { print $3 }' "${REPO_DIR}/third-party.lock")"
docker run -d --rm --name "${P}-fake-migrate" --label "pp-test.project=${P}" \
  --label "com.docker.compose.project=${P}" --label "com.docker.compose.service=migrate" --label "com.docker.compose.oneoff=True" \
  --entrypoint sleep "${IMAGE_PREFIX}/third-party/postgres:${pg_tag}" 120 >/dev/null
log="${PP_TEST_WORK}/${P}.running-migrate.log"
if run_update "$DIR" "$log" 1.8.1-badmig --offline "$(bundle_path badmig)" --yes; then
  fail "update.sh ran while a migrate container was running" "$log"
fi
docker rm -f "${P}-fake-migrate" >/dev/null
check "the message says a migration is still running" grep -q 'migration of this install is still running' "$log"
check "the refused run left no stage" test ! -e "${DIR}/.update/1.8.1-badmig"
check_eq "migrate version unchanged" "$(db_version "$DIR")" "${MIGRATION_TOP} f"

step "stopped with a live part: 1.8.1-livepart (extra1 while the API answers, then the stop for extra2)"
extra1=$((MIGRATION_TOP + 1))
extra2=$((MIGRATION_TOP + 2))
check "super admin login (to call the API during the live part)" sa_login "$DIR" "${DIR}/initial-admin-password"
log="${PP_TEST_WORK}/${P}.livepart.log"
run_update_watched "$DIR" "$log" 1.8.1-livepart --offline "$(bundle_path livepart)" --yes
[ "$UPD_RC" = 0 ] || fail "the update to 1.8.1-livepart exited ${UPD_RC}" "$log"
say "ok  update.sh 1.8.1-livepart exited 0"
check "the output has the live part below ${extra2}" grep -q "^Running the database migrations below ${extra2} while ${TEST_VERSION} keeps serving" "$log"
check "the live part ran up to ${extra1}" grep -q "^The migrations up to ${extra1} ran in " "$log"
assert_before "$log" '^The migrations up to ' "$ROLE_STOP_LINE"
assert_before "$log" "$ROLE_STOP_LINE" '^Writing the restore point'
assert_before "$log" '^Writing the restore point' "^Running the database migrations of 1.8.1-livepart"
[ "$LIVE_SEEN" = true ] || fail "the live part was never seen running" "$log"
for role in $APP_ROLE_LIST; do
  [[ " $LIVE_RUNNING " == *" $role "* ]] || fail "app role ${role} wasn't running during the live part (running: ${LIVE_RUNNING})"
done
say "ok  every app role kept running during the live part"
check_eq "the API answered during the live part" "$LIVE_API" "200"
if [ "$MIGRATE_SEEN" = true ]; then
  for role in $APP_ROLE_LIST; do
    [[ " $RUNNING_DURING " != *" $role "* ]] || fail "app role ${role} was running during the stopped migrate step (running: ${RUNNING_DURING})"
  done
  say "ok  every app role was stopped during the migrate step"
else
  say "note: the stopped migrate step finished between two polls; nothing to watch"
fi
line="$(last_update_log_line "$DIR")"
check_eq ".update_log: mode" "$(log_field "$line" mode)" "stopped"
check_eq ".update_log: result" "$(log_field "$line" result)" "ok"
check_eq ".update_log: stop_from" "$(log_field "$line" stop_from)" "$extra2"
check_eq ".update_log: db_before (after the live part)" "$(log_field "$line" db_before)" "$extra1"
check_eq ".update_log: db_after" "$(log_field "$line" db_after)" "$extra2"
check "the restore point exists" test -s "${DIR}/$(log_field "$line" restore)"
check "1.8.1-livepart healthy" wait_healthy "$P" 300
check_eq "migrate version = extra2, not dirty" "$(db_version "$DIR")" "${extra2} f"
check_eq "api runs 1.8.1-livepart" "$(service_image "$P" api)" "${BACKEND_REPO}:1.8.1-livepart"

scenario_end
