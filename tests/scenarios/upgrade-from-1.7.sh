#!/usr/bin/env bash
# upgrade-from-1.7: a 1.7.0 install (v1.7.0 files, fixture .env, the 1.6.0 backend, adapters voiso and mailgun,
# a tenant) updated by 1.8's update.sh 1.8.0-test --offline. The stop migrations come from the image (`migrate
# status`): 49 always stops the app, so every update from 1.7.0 is a stopped one; the files below 49 run first
# while 1.7.0 serves (the live part). Variants, each on a fresh 1.7.0 install:
#   stopped-all        MIGRATE_STOP_ROLES="" (every app role stops). Also starts with two old dumps in backups/
#                      and ends with a second update to 1.8.1-next: the dump rotation keeps 2, the images neither
#                      version uses go
#   stopped-connector  MIGRATE_STOP_ROLES="connector" (the operator override)
#   badroles           MIGRATE_STOP_ROLES="no_such_role": stops before anything changes
#   own-snapshot       --own-snapshot on a fresh backups/: no dump, exit 0 (the rotation finds none)
#   no-env-copied      update.sh without --env-copied: stops after .env got its new keys; the running 1.7.0 is untouched
#   override-new-only  an override that fits only 1.8: refused before anything changes
# Every update runs 1.8.0-test's doctor before it stops anything and player-pulse verify after the switch.
# Three transactions are written on 1.7.0; after the update they are intact (ids and every column, which covers
# migration 49's up conversion).
set -euo pipefail
# shellcheck source=tests/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib.sh"
scenario_begin upgrade-from-1.7

# The live part: the files below the stop migration ran while 1.7.0 served, every 1.7.0 service up and the API
# answering. The watch can miss a short live part between two polls; the output line is always there.
assert_live_part() {
  local s
  check "the output has the live part below ${STOP_FROM}" grep -q "^Running the database migrations below ${STOP_FROM} while ${LEGACY_VERSION} keeps serving" "$UPD_LOG"
  assert_before "$UPD_LOG" "^Running the database migrations below ${STOP_FROM}" '^Stopping '
  if [ "$LIVE_SEEN" = true ]; then
    for s in $LEGACY_SERVICES; do
      [[ " $LIVE_RUNNING " == *" $s "* ]] || fail "${s} wasn't running during the live part (running: ${LIVE_RUNNING})"
    done
    say "ok  every 1.7.0 service kept running during the live part"
    check_eq "the API answered during the live part" "$LIVE_API" "200"
  else
    say "note: the live part finished between two polls; nothing to watch"
  fi
}

# The checks after a successful update ($1 = live|stopped, $2 = own-snapshot when the update had --own-snapshot).
assert_upgraded() {
  local mode="$1" own="${2:-}" line restore pg wh status role added_line copy_line doctor
  [ "$UPD_RC" = 0 ] || fail "update.sh exited ${UPD_RC}" "$UPD_LOG"
  say "ok  update.sh exited 0"
  # doctor of 1.8.0-test before anything stopped, verify after the switch (spec 06)
  assert_doctor_then_verify "$UPD_LOG" "$TEST_VERSION"
  # PP-KEY: 1.7.0's database has no key canaries yet (migration 46), so the checks skip or warn, never fail.
  # A warning makes doctor exit 3; --yes answers it and the update goes on.
  doctor="$(log_section "$UPD_LOG" 'Checking the settings and services with' '^Stopping ')"
  grep -qE '^(OK|WARN|SKIP) +PP-KEY-001 ' <<<"$doctor" || fail "the doctor report has no PP-KEY-001 line" "$UPD_LOG"
  if grep -qE '^WARN +PP-' <<<"$doctor"; then
    say "ok  doctor warned ($(grep -cE '^WARN +PP-' <<<"$doctor") lines, exit 3); --yes went on: $(grep -E '^WARN +PP-' <<<"$doctor" | awk '{ print $2 }' | paste -sd' ' -)"
  else
    say "ok  doctor found nothing to warn about (exit 0)"
  fi
  check "healthy after the update" wait_healthy "$P" 300
  check "player-pulse verify on the updated install exits 0" tools_run "$DIR" verify --roles api,connector,webhooks,worker,import,whatsapp
  check_eq "migrate version = the backend's highest migration, not dirty" "$(db_version "$DIR")" "${MIGRATION_TOP} f"
  check_eq "the tenant made on 1.7.0 still exists" "$(tenant_count "$DIR" pp-test-before)" "1"
  check_eq "the 3 transactions made on 1.7.0 are intact (count, ids, every column)" "$(tx_state "$DIR")" "$TX_BEFORE"
  if [ "$mode" = stopped ]; then
    check_eq ".update_log: stop_from = the image's first stop migration" "$(log_field "$(last_update_log_line "$DIR")" stop_from)" "$STOP_FROM"
  fi
  if [ "$mode" = stopped ] && [ "$STOP_FROM" = 49 ]; then
    check_eq "migration 49 converted transactions to a partitioned table" "$(tx_relkind "$DIR")" "p"
  fi
  line="$(last_update_log_line "$DIR")"
  check_eq ".update_log: the line's keys (its shape is unchanged)" "$(log_keys "$line")" "$UPDATE_LOG_KEYS"
  check_eq ".update_log: to" "$(log_field "$line" to)" "$TEST_VERSION"
  check_eq ".update_log: from" "$(log_field "$line" from)" "$LEGACY_VERSION"
  check_eq ".update_log: mode" "$(log_field "$line" mode)" "$mode"
  check_eq ".update_log: result" "$(log_field "$line" result)" "ok"
  restore="$(log_field "$line" restore)"
  pg="$(container_of "$P" postgres)"
  # W05: the .env copy is confirmed after sync_env wrote the new generated keys, so the copy holds them
  added_line="$(grep -n '^Added new config to .env' "$UPD_LOG" | head -n1 | cut -d: -f1)"
  copy_line="$(grep -n 'holds the encryption keys' "$UPD_LOG" | head -n1 | cut -d: -f1)"
  [ -n "$added_line" ] && [ -n "$copy_line" ] && [ "$added_line" -lt "$copy_line" ] \
    || fail "the .env copy question didn't come after the new keys were added (added line '${added_line}', copy line '${copy_line}')" "$UPD_LOG"
  say "ok  the .env copy is asked after the new keys are in .env"
  check "DB_MONITOR_PASSWORD was added to .env" test -n "$(env_value DB_MONITOR_PASSWORD "${DIR}/.env")"
  check "GRAFANA_ADMIN_PASSWORD was added to .env" test -n "$(env_value GRAFANA_ADMIN_PASSWORD "${DIR}/.env")"
  # W28: DOCKER_ROOT_DIR comes from docker, not from .env.example's default
  check_eq "DOCKER_ROOT_DIR = docker's data directory" "$(env_value DOCKER_ROOT_DIR "${DIR}/.env")" "$(docker info -f '{{.DockerRootDir}}')"
  check "the output says DOCKER_ROOT_DIR was set" grep -q '^ *Set DOCKER_ROOT_DIR=' "$UPD_LOG"
  # W30: the project name compose already uses (the install dir's name) is written to .env
  check_eq "COMPOSE_PROJECT_NAME = the project" "$(env_value COMPOSE_PROJECT_NAME "${DIR}/.env")" "$P"
  # W29: 1.7's DB_MAX_CONNS=10 is dropped (the fixture .env has it), the old .env keeps it
  check "DB_MAX_CONNS=10 was removed from .env" bash -c "! grep -q '^DB_MAX_CONNS=' '${DIR}/.env'"
  check ".env.pre-${TEST_VERSION} still has DB_MAX_CONNS" grep -q '^DB_MAX_CONNS=10$' "${DIR}/.env.pre-${TEST_VERSION}"
  check "no stale-copy box after a copy confirmed in this run" test ! -e "${DIR}/.update/env-copy-stale"
  # the 1.8.0 files and notes an update from 1.7 brings (audit A1, A8)
  check "restore.sh was installed and is executable" test -x "${DIR}/restore.sh"
  check "restore.sh is 1.8.0's" grep -q '^SCRIPT_BUNDLE_VERSION="' "${DIR}/restore.sh"
  check "the output has the licence note" grep -q '^The licence now lives in the database' "$UPD_LOG"
  if [ -z "$(env_value DB_HOST "${DIR}/.env")" ]; then
    check "BACKUP_NIGHTLY isn't written on a bundled database (on by default)" bash -c "! grep -q '^BACKUP_NIGHTLY=' '${DIR}/.env'"
    check "the output has the nightly backup note" grep -q '^The bundled database is now backed up every night' "$UPD_LOG"
  else
    check_eq "BACKUP_NIGHTLY=false on an external database" "$(env_value BACKUP_NIGHTLY "${DIR}/.env")" "false"
  fi
  if env_value COMPOSE_PROFILES "${DIR}/.env" | tr ',' '\n' | grep -qx monitoring && [ -z "$(env_value WATCHDOG_URL "${DIR}/.env")" ]; then
    check "the output warns about the missing watchdog" grep -q '^Monitoring has no watchdog' "$UPD_LOG"
  fi
  if [ "$own" = own-snapshot ]; then
    check_eq ".update_log: restore (--own-snapshot skips the dump)" "$restore" "own-snapshot"
    check "the output says the dump was skipped" grep -q 'Skipping the database dump' "$UPD_LOG"
    check_eq "no dump in backups/" "$(find "${DIR}/backups" -name '*.dump' 2>/dev/null | wc -l | tr -d ' ')" "0"
  else
    # --yes answers the questions; it doesn't skip the dump
    check "the restore point ${restore} exists" test -s "${DIR}/${restore}"
    check "pg_restore --list reads the restore point" bash -c "docker exec -i '$pg' pg_restore --list < '${DIR}/${restore}' >/dev/null"
    check_eq "backups/ mode" "$(stat -c '%a' "${DIR}/backups")" "700"
    check_eq "the restore point's mode" "$(stat -c '%a' "${DIR}/${restore}")" "600"
  fi
  check_eq ".env mode" "$(stat -c '%a' "${DIR}/.env")" "600"
  check_eq ".env.pre-${TEST_VERSION} mode" "$(stat -c '%a' "${DIR}/.env.pre-${TEST_VERSION}")" "600"
  for role in DB_MONITOR_PASSWORD GRAFANA_ADMIN_PASSWORD; do
    check "${role} was generated" test -n "$(env_value "$role" "${DIR}/.env")"
  done
  check_eq "pp_monitor has a SCRAM-SHA-256 verifier" "$(db_sql "$DIR" "SELECT left(rolpassword, 14) FROM pg_authid WHERE rolname = 'pp_monitor'")" 'SCRAM-SHA-256$'
  check_eq "pp_monitor is a member of pg_monitor" "$(db_sql "$DIR" "SELECT pg_has_role('pp_monitor', 'pg_monitor', 'MEMBER')")" "t"
  check_eq "COMPOSE_PROFILES without adapter names" "$(env_value COMPOSE_PROFILES "${DIR}/.env" | tr ',' '\n' | grep -cxE 'voiso|mailgun|sms-retail|intercom|whatsapp' || true)" "0"
  check_eq "WEBHOOKS_PORT = the old ADAPTER_MAILGUN_PORT" "$(env_value WEBHOOKS_PORT "${DIR}/.env")" "$LEGACY_MAILGUN_PORT"
  check_eq "the old redis_data volume is gone" \
    "$(docker volume ls -q --filter "label=com.docker.compose.project=${P}" --filter "label=com.docker.compose.volume=redis_data")" ""
  wh="$(container_of "$P" webhooks)"
  check "webhooks publishes the old voiso port ${LEGACY_VOISO_PORT}" bash -c "docker port '$wh' 8002 | grep -q ':${LEGACY_VOISO_PORT}\$'"
  # The webhooks process answers an unknown token with a 4xx (400 or 401, by body); any 4xx through the old
  # port, which maps to the webhooks container (checked above), shows it reaches 1.8, not "connection refused".
  status="$(curl -s -o /dev/null -w '%{http_code}' -X POST -H 'Content-Type: application/json' --data '{}' \
    "http://127.0.0.1:${LEGACY_VOISO_PORT}/webhooks/voiso/pp-test-unknown-token" || true)"
  [[ "$status" == 4?? ]] || fail "old webhook port ${LEGACY_VOISO_PORT}: expected a 4xx from webhooks, got ${status}"
  say "ok  old webhook port ${LEGACY_VOISO_PORT} answers ${status} (webhooks rejects the unknown token)"
  check "the 1.7.0 backend image ${BACKEND_REPO}:${LEGACY_BACKEND_TAG} is kept" docker image inspect "${BACKEND_REPO}:${LEGACY_BACKEND_TAG}"
  for role in api connector webhooks worker import whatsapp; do
    check_eq "${role} runs ${TEST_VERSION}" "$(service_image "$P" "$role")" "${BACKEND_REPO}:${TEST_VERSION}"
  done
}

# ── stopped, every app role (and what the live variant checked until the image declared the stop migrations) ──
step "variant stopped-all"
keep_legacy_images
LEGACY_SEED_DUMPS=true legacy_upgrade upgrade-stopped-all stopped-all
assert_live_part
[ "$MIGRATE_SEEN" = true ] || fail "the migrate step was never seen running" "$UPD_LOG"
for s in $LEGACY_SERVICES; do
  if [[ " $LEGACY_ROLES " == *" $s "* ]]; then
    [[ " $RUNNING_DURING " != *" $s "* ]] || fail "stopped update: app role ${s} was running during the migrate step"
  else
    [[ " $RUNNING_DURING " == *" $s "* ]] || fail "stopped update: ${s} (not an app role) was down during the migrate step"
  fi
done
say "ok  during the migrate step exactly the app roles (${LEGACY_ROLES}) were down"
assert_upgraded stopped
# The rotation after a successful update: the 2 newest dumps stay (this update's and the newer old one).
check "the oldest of the 3 dumps was rotated away" test ! -e "${DIR}/backups/pre-update-1.5.0-to-1.6.0-20200101T000000Z.dump"
check_eq "2 dumps kept" "$(find "${DIR}/backups" -name 'pre-update-*.dump' | wc -l | tr -d ' ')" "2"

# ── a second update: dump rotation again, and the images neither version uses are removed ──
step "variant stopped-all: a second update to 1.8.1-next (live: no migration pending)"
log2="${PP_TEST_WORK}/${P}.update2.log"
run_update "$DIR" "$log2" 1.8.1-next --offline "$(bundle_path next)" --yes || fail "the second update.sh failed" "$log2"
say "ok  update.sh 1.8.1-next --yes exited 0"
assert_doctor_then_verify "$log2" 1.8.1-next
line="$(last_update_log_line "$DIR")"
check_eq ".update_log: to" "$(log_field "$line" to)" "1.8.1-next"
check_eq ".update_log: from" "$(log_field "$line" from)" "$TEST_VERSION"
check_eq ".update_log: mode" "$(log_field "$line" mode)" "live"
check_eq ".update_log: result" "$(log_field "$line" result)" "ok"
check "healthy after the second update" wait_healthy "$P" 300
check_eq "2 dumps kept after the second update" "$(find "${DIR}/backups" -name 'pre-update-*.dump' | wc -l | tr -d ' ')" "2"
check "the newest dump (this update's) is kept" test -s "${DIR}/$(log_field "$line" restore)"
while read -r ref; do
  check "the unused image ${ref} was removed" bash -c "! docker image inspect '$ref' >/dev/null 2>&1"
done < <(legacy_image_refs)
check "the previous version's backend image is kept" docker image inspect "${BACKEND_REPO}:${TEST_VERSION}"
check "the new version's backend image is kept" docker image inspect "${BACKEND_REPO}:1.8.1-next"
restore_legacy_images
cleanup_project "$P"

# ── stopped, connector only ──
step "variant stopped-connector"
legacy_upgrade upgrade-stopped-connector stopped-connector
assert_live_part
[ "$MIGRATE_SEEN" = true ] || fail "the migrate step was never seen running" "$UPD_LOG"
for s in $LEGACY_SERVICES; do
  if [ "$s" = connector ]; then
    [[ " $RUNNING_DURING " != *" connector "* ]] || fail "connector was running during the migrate step"
  else
    [[ " $RUNNING_DURING " == *" $s "* ]] || fail "${s} was down during the migrate step (only connector should be)"
  fi
done
say "ok  during the migrate step only connector was down"
check_eq "a super admin API call answered during the migrate step" "$API_DURING" "200"
assert_upgraded stopped
cleanup_project "$P"

# ── a stop role the running compose doesn't have ──
step "variant badroles"
legacy_upgrade upgrade-badroles badroles
[ "$UPD_RC" != 0 ] || fail "update.sh accepted MIGRATE_STOP_ROLES=no_such_role" "$UPD_LOG"
check "the message names no_such_role" grep -q no_such_role "$UPD_LOG"
check_eq "migrate step never ran" "$MIGRATE_SEEN" "false"
check_eq "no live part ran" "$LIVE_SEEN" "false"
check "no migration ran (no migrate line in the output)" bash -c "! grep -q 'Running the database migrations' '$UPD_LOG'"
check_eq ".env unchanged" "$(sha256sum "${DIR}/.env" | cut -d' ' -f1)" "$ENV_SUM_BEFORE"
check_eq "transactions unchanged" "$(tx_state "$DIR")" "$TX_BEFORE"
check_eq ".bundle_version unchanged" "$(cat "${DIR}/.bundle_version")" "$LEGACY_VERSION"
check "docker-compose.on-premise.yml is still 1.7.0's" bash -c "cd '$REPO_DIR' && git show 'v${LEGACY_VERSION}:docker-compose.on-premise.yml' | cmp -s - '${DIR}/docker-compose.on-premise.yml'"
check_eq "the same services run" "$(running_services "$P" | tr '\n' ' ')" "$LEGACY_SERVICES"
check "no staged release left" test ! -e "${DIR}/.update/${TEST_VERSION}"
check "no .update_log line" test ! -s "${DIR}/.update_log"
check "1.7.0 still healthy" wait_healthy "$P" 60
cleanup_project "$P"

# ── --own-snapshot on a fresh backups/: no dump file, so the rotation finds none and the update still exits 0 ──
step "variant own-snapshot"
legacy_upgrade upgrade-own-snapshot live --own-snapshot
assert_upgraded stopped own-snapshot
cleanup_project "$P"

# ── no --env-copied: a non-interactive update stops before touching the running version ──
step "variant no-env-copied"
legacy_prepare upgrade-no-env-copied live
log="${PP_TEST_WORK}/${P}.update.log"
if run_update "$DIR" "$log" "$TEST_VERSION" --offline "$(bundle_path live)" --yes; then
  fail "update.sh without --env-copied succeeded" "$log"
fi
check "the message names --env-copied" grep -q -- '--env-copied' "$log"
check "the message says the running version was not touched" grep -q 'The running version was not touched' "$log"
# W05: the copy question comes after sync_env, so .env got the new keys, and .env.pre-<version> holds the old one
check_eq ".env.pre-${TEST_VERSION} is the old .env" "$(sha256sum "${DIR}/.env.pre-${TEST_VERSION}" | cut -d' ' -f1)" "$ENV_SUM_BEFORE"
check "the new keys are in .env (the copy question comes after them)" test -n "$(env_value DB_MONITOR_PASSWORD "${DIR}/.env")"
check_eq ".bundle_version unchanged" "$(cat "${DIR}/.bundle_version")" "$LEGACY_VERSION"
check "docker-compose.on-premise.yml is still 1.7.0's" bash -c "cd '$REPO_DIR' && git show 'v${LEGACY_VERSION}:docker-compose.on-premise.yml' | cmp -s - '${DIR}/docker-compose.on-premise.yml'"
check_eq "the same services run" "$(running_services "$P" | tr '\n' ' ')" "$LEGACY_SERVICES"
check "no restore point taken" test ! -e "${DIR}/backups"
check "no .update_log line" test ! -s "${DIR}/.update_log"
check "1.7.0 still healthy" wait_healthy "$P" 60
cleanup_project "$P"

# ── W12: an override that fits only the new version (webhooks doesn't exist in 1.7.0) is refused before anything
# changes: a rollback to 1.7.0 would start no services with it ──
step "variant override-new-only"
legacy_prepare upgrade-override-new-only live
printf 'services:\n  webhooks:\n    environment:\n      PP_TEST_OVERRIDE: "1"\n' >"${DIR}/docker-compose.pp-test.override.yml"
log="${PP_TEST_WORK}/${P}.update.log"
if run_update "$DIR" "$log" "$TEST_VERSION" --offline "$(bundle_path live)" --yes --env-copied; then
  fail "update.sh went on with an override that doesn't fit the running 1.7.0" "$log"
fi
check "the message names the running version" grep -q "services of the running version" "$log"
check "the message says nothing was changed" grep -q "Nothing was changed" "$log"
check_eq ".bundle_version unchanged" "$(cat "${DIR}/.bundle_version")" "$LEGACY_VERSION"
check "no .update_log line" test ! -s "${DIR}/.update_log"
rm -f "${DIR}/docker-compose.pp-test.override.yml"
check_eq "the same services run" "$(running_services "$P" | tr '\n' ' ')" "$LEGACY_SERVICES"
check "1.7.0 still healthy" wait_healthy "$P" 60
cleanup_project "$P"

scenario_end
