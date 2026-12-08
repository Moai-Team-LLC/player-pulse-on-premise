#!/usr/bin/env bash
# auto-rollback: a fresh 1.8.0-test install updated to test releases that never work:
#   live    (1.8.1-broken, `player-pulse healthcheck` always fails, the migrations of 1.8.0-test): exit 1,
#           1.8.0-test healthy again and verified, "rolled back" in the message and in .update_log
#   silent  (1.8.1-silent: every container healthy, but worker only sleeps): player-pulse verify fails
#           (PP-VER-001, exit 1), which drives the same automatic rollback
#   stopped (1.8.1-brokenstop, its extra migration declared stop-the-app): exit 1, no automatic rollback,
#           .update_log says mode=stopped result=unhealthy, the message shows both ways back; then
#           update.sh --rollback --yes brings 1.8.0-test back with the database one step down
#   doctor  S3_BUCKET set to a bucket that doesn't exist: the update to 1.8.1-live stops at 1.8.1-live's doctor
#           (PP-S3-001) with the running version untouched; with the bucket fixed the same update passes
set -euo pipefail
# shellcheck source=tests/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib.sh"
scenario_begin auto-rollback

new_project auto-rollback
start_s3
fresh_install live no
check "1.8.0-test healthy" wait_healthy "$P" 300

step "live: update to 1.8.1-broken"
# W12: an override that fits both versions is added to every compose call, the automatic rollback's too
printf 'services:\n  api:\n    environment:\n      PP_TEST_OVERRIDE: "1"\n' >"${DIR}/docker-compose.pp-test.override.yml"
log="${PP_TEST_WORK}/${P}.broken.log"
if run_update "$DIR" "$log" 1.8.1-broken --offline "$(bundle_path broken)" --yes; then
  fail "the update to a never-healthy release exited 0" "$log"
fi
say "ok  update.sh exited non-zero"
check "the message says rolled back" grep -q 'rolled back' "$log"
line="$(last_update_log_line "$DIR")"
check_eq ".update_log: action" "$(log_field "$line" action)" "rollback"
check_eq ".update_log: from" "$(log_field "$line" from)" "1.8.1-broken"
check_eq ".update_log: to" "$(log_field "$line" to)" "$TEST_VERSION"
check_eq ".update_log: result" "$(log_field "$line" result)" "ok"
check "the line before records the unhealthy update" bash -c "tail -n2 '${DIR}/.update_log' | head -n1 | grep -q 'to=1.8.1-broken mode=live result=unhealthy'"
# the rolled-back version is verified (same migrations, so its schema is current)
assert_before "$log" "^Rolling back to ${TEST_VERSION} automatically" "^Checking that every role runs ${TEST_VERSION} (player-pulse verify)"
check "1.8.0-test healthy again" wait_healthy "$P" 300
# W42: the stage of the rolled-back update (images.tar on an offline one) is removed
check "no stage of 1.8.1-broken left" test ! -e "${DIR}/.update/1.8.1-broken"
check_eq ".bundle_version" "$(cat "${DIR}/.bundle_version")" "$TEST_VERSION"
check_eq "api runs ${TEST_VERSION}" "$(service_image "$P" api)" "${BACKEND_REPO}:${TEST_VERSION}"
check "the rolled-back api still gets the override" bash -c "docker exec '$(container_of "$P" api)' env | grep -qx 'PP_TEST_OVERRIDE=1'"
rm -f "${DIR}/docker-compose.pp-test.override.yml"

step "live: update to 1.8.1-silent (healthy containers, worker silent): verify fails"
log="${PP_TEST_WORK}/${P}.silent.log"
if run_update "$DIR" "$log" 1.8.1-silent --offline "$(bundle_path silent)" --yes; then
  fail "the update to a release whose worker never works exited 0" "$log"
fi
say "ok  update.sh exited non-zero"
check "the containers came up healthy (no 'Not healthy' before verify)" grep -q '^Checking that every role runs 1.8.1-silent (player-pulse verify)' "$log"
check "verify fails PP-VER-001" grep -qE '^FAIL +PP-VER-001 ' "$log"
check "the message says not every role reports 1.8.1-silent" grep -q 'Not every role reports 1.8.1-silent' "$log"
check "the message says rolled back" grep -q 'rolled back' "$log"
line="$(last_update_log_line "$DIR")"
check_eq ".update_log: action" "$(log_field "$line" action)" "rollback"
check_eq ".update_log: from" "$(log_field "$line" from)" "1.8.1-silent"
check_eq ".update_log: result" "$(log_field "$line" result)" "ok"
check "the line before records the unhealthy update" bash -c "tail -n2 '${DIR}/.update_log' | head -n1 | grep -q 'to=1.8.1-silent mode=live result=unhealthy'"
check "1.8.0-test healthy again" wait_healthy "$P" 300
check_eq ".bundle_version" "$(cat "${DIR}/.bundle_version")" "$TEST_VERSION"
for role in api worker; do
  check_eq "${role} runs ${TEST_VERSION}" "$(service_image "$P" "$role")" "${BACKEND_REPO}:${TEST_VERSION}"
done

step "stopped: update to 1.8.1-brokenstop"
log="${PP_TEST_WORK}/${P}.brokenstop.log"
if run_update "$DIR" "$log" 1.8.1-brokenstop --offline "$(bundle_path brokenstop)" --yes; then
  fail "the update to a never-healthy release exited 0" "$log"
fi
say "ok  update.sh exited non-zero"
line="$(last_update_log_line "$DIR")"
check_eq ".update_log: mode" "$(log_field "$line" mode)" "stopped"
check_eq ".update_log: result" "$(log_field "$line" result)" "unhealthy"
check "no automatic rollback" bash -c "! grep -q 'rolled back to' '$log'"
check "the message shows --rollback" grep -q -- 'update.sh --rollback' "$log"
check "the message shows the restore point" grep -q 'backups/' "$log"
check "no stage of 1.8.1-brokenstop left" test ! -e "${DIR}/.update/1.8.1-brokenstop"
check_eq "api runs 1.8.1-brokenstop (not rolled back)" "$(service_image "$P" api)" "${BACKEND_REPO}:1.8.1-brokenstop"

step "stopped: update.sh --rollback --yes"
log="${PP_TEST_WORK}/${P}.rollback.log"
run_update "$DIR" "$log" --rollback --yes || fail "update.sh --rollback failed" "$log"
check "1.8.0-test healthy again" wait_healthy "$P" 300
check_eq ".bundle_version" "$(cat "${DIR}/.bundle_version")" "$TEST_VERSION"
check_eq "migrate version back below the stop migration, not dirty" "$(db_version "$DIR")" "${MIGRATION_TOP} f"
check_eq "api runs ${TEST_VERSION}" "$(service_image "$P" api)" "${BACKEND_REPO}:${TEST_VERSION}"

step "doctor finds a problem: S3_BUCKET names a bucket that doesn't exist"
bucket="$(env_value S3_BUCKET "${DIR}/.env")"
[ -n "$bucket" ] || fail "no S3_BUCKET in ${DIR}/.env"
sed -i "s/^S3_BUCKET=.*/S3_BUCKET=pp-test-no-such-bucket/" "${DIR}/.env"
log_lines="$(wc -l <"${DIR}/.update_log")"
log="${PP_TEST_WORK}/${P}.doctor-fail.log"
if run_update "$DIR" "$log" 1.8.1-live --offline "$(bundle_path nextlive)" --yes; then
  fail "the update went on although 1.8.1-live's doctor found a missing bucket" "$log"
fi
say "ok  update.sh exited non-zero"
check "doctor fails PP-S3-001" grep -qE '^FAIL +PP-S3-001 ' "$log"
check "the message says the running version was not touched" grep -q 'The running version was not touched' "$log"
check "no migration ran" bash -c "! grep -q 'Running the database migrations' '$log'"
check_eq "migrate version unchanged, not dirty" "$(db_version "$DIR")" "${MIGRATION_TOP} f"
check_eq ".bundle_version unchanged" "$(cat "${DIR}/.bundle_version")" "$TEST_VERSION"
check_eq "no .update_log line" "$(wc -l <"${DIR}/.update_log")" "$log_lines"
check "1.8.0-test still healthy" wait_healthy "$P" 60
check_eq "api runs ${TEST_VERSION}" "$(service_image "$P" api)" "${BACKEND_REPO}:${TEST_VERSION}"
check "the API answers" bash -c "curl -s -o /dev/null -w '%{http_code}' -H 'Host: ${CRM_HOST}' http://127.0.0.1:${API_PORT}/api/v1/bootstrap | grep -qv '^000\$'"

step "the bucket fixed: the same update passes"
sed -i "s/^S3_BUCKET=.*/S3_BUCKET=${bucket}/" "${DIR}/.env"
log="${PP_TEST_WORK}/${P}.doctor-fixed.log"
run_update "$DIR" "$log" 1.8.1-live --offline "$(bundle_path nextlive)" --yes || fail "the update to 1.8.1-live failed with the bucket fixed" "$log"
say "ok  update.sh 1.8.1-live exited 0"
assert_doctor_then_verify "$log" 1.8.1-live
line="$(last_update_log_line "$DIR")"
check_eq ".update_log: to" "$(log_field "$line" to)" "1.8.1-live"
check_eq ".update_log: mode" "$(log_field "$line" mode)" "live"
check_eq ".update_log: result" "$(log_field "$line" result)" "ok"
check "1.8.1-live healthy" wait_healthy "$P" 300
check_eq "migrate version = extra1, not dirty" "$(db_version "$DIR")" "$((MIGRATION_TOP + 1)) f"
check_eq "api runs 1.8.1-live" "$(service_image "$P" api)" "${BACKEND_REPO}:1.8.1-live"

scenario_end
