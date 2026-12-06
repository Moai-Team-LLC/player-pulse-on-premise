#!/usr/bin/env bash
# auto-rollback: a fresh 1.8.0-test install updated to a test release whose backend never turns healthy
# (`player-pulse healthcheck` always fails; migrate works and adds one valid migration).
#   live    (1.8.1-broken, MIGRATE_STOP_APP=""): exit 1, 1.8.0-test healthy again, "rolled back" in the
#           message and in .update_log
#   stopped (1.8.1-brokenstop, the extra migration declared): exit 1, no automatic rollback, .update_log says
#           mode=stopped result=unhealthy, the message shows both ways back; then update.sh --rollback --yes
#           brings 1.8.0-test back with the database one step down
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
check "1.8.0-test healthy again" wait_healthy "$P" 300
# W42: the stage of the rolled-back update (images.tar on an offline one) is removed
check "no stage of 1.8.1-broken left" test ! -e "${DIR}/.update/1.8.1-broken"
check_eq ".bundle_version" "$(cat "${DIR}/.bundle_version")" "$TEST_VERSION"
check_eq "api runs ${TEST_VERSION}" "$(service_image "$P" api)" "${BACKEND_REPO}:${TEST_VERSION}"
check "the rolled-back api still gets the override" bash -c "docker exec '$(container_of "$P" api)' env | grep -qx 'PP_TEST_OVERRIDE=1'"
rm -f "${DIR}/docker-compose.pp-test.override.yml"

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

scenario_end
