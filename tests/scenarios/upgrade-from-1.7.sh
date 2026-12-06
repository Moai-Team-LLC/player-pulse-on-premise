#!/usr/bin/env bash
# upgrade-from-1.7: a 1.7.0 install (v1.7.0 files, fixture .env, the 1.6.0 backend, adapters voiso and mailgun,
# a tenant) updated by 1.8's update.sh 1.8.0-test --offline. Variants, each on a fresh 1.7.0 install:
#   live               MIGRATE_STOP_APP=""
#   stopped-all        MIGRATE_STOP_APP=<stop migration>, MIGRATE_STOP_ROLES=""         (every app role stops)
#   stopped-connector  MIGRATE_STOP_APP=<stop migration>, MIGRATE_STOP_ROLES="connector"
#   badroles           MIGRATE_STOP_ROLES="no_such_role": stops before anything changes
# Three transactions are written on 1.7.0; after the update they are intact (ids and every column, which covers
# migration 49's up conversion when the backend has it).
set -euo pipefail
# shellcheck source=tests/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib.sh"
scenario_begin upgrade-from-1.7

# The checks after a successful update ($1 = live|stopped).
assert_upgraded() {
  local mode="$1" line restore pg wh status added_line copy_line
  [ "$UPD_RC" = 0 ] || fail "update.sh exited ${UPD_RC}" "$UPD_LOG"
  say "ok  update.sh exited 0"
  check "healthy after the update" wait_healthy "$P" 300
  check_eq "migrate version = the backend's highest migration, not dirty" "$(db_version "$DIR")" "${MIGRATION_TOP} f"
  check_eq "the tenant made on 1.7.0 still exists" "$(tenant_count "$DIR" pp-test-before)" "1"
  check_eq "the 3 transactions made on 1.7.0 are intact (count, ids, every column)" "$(tx_state "$DIR")" "$TX_BEFORE"
  if [ "$mode" = stopped ] && [ "$STOP_FROM" = 49 ]; then
    check_eq "migration 49 converted transactions to a partitioned table" "$(tx_relkind "$DIR")" "p"
  fi
  line="$(last_update_log_line "$DIR")"
  check_eq ".update_log: to" "$(log_field "$line" to)" "$TEST_VERSION"
  check_eq ".update_log: from" "$(log_field "$line" from)" "$LEGACY_VERSION"
  check_eq ".update_log: mode" "$(log_field "$line" mode)" "$mode"
  check_eq ".update_log: result" "$(log_field "$line" result)" "ok"
  restore="$(log_field "$line" restore)"
  check "the restore point ${restore} exists" test -s "${DIR}/${restore}"
  pg="$(container_of "$P" postgres)"
  check "pg_restore --list reads the restore point" bash -c "docker exec -i '$pg' pg_restore --list < '${DIR}/${restore}' >/dev/null"
  # W05: the .env copy is confirmed after sync_env wrote the new generated keys, so the copy holds them
  added_line="$(grep -n '^Added new config to .env' "$UPD_LOG" | head -n1 | cut -d: -f1)"
  copy_line="$(grep -n 'holds the encryption keys' "$UPD_LOG" | head -n1 | cut -d: -f1)"
  [ -n "$added_line" ] && [ -n "$copy_line" ] && [ "$added_line" -lt "$copy_line" ] \
    || fail "the .env copy question didn't come after the new keys were added (added line '${added_line}', copy line '${copy_line}')" "$UPD_LOG"
  say "ok  the .env copy is asked after the new keys are in .env"
  check "DB_MONITOR_PASSWORD was added to .env" test -n "$(env_value DB_MONITOR_PASSWORD "${DIR}/.env")"
  check "GRAFANA_ADMIN_PASSWORD was added to .env" test -n "$(env_value GRAFANA_ADMIN_PASSWORD "${DIR}/.env")"
  check "no stale-copy box after a copy confirmed in this run" test ! -e "${DIR}/.update/env-copy-stale"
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

# ── live ──
step "variant live"
legacy_upgrade upgrade-live live
if [ "$MIGRATE_SEEN" = true ]; then
  for s in $LEGACY_SERVICES; do
    [[ " $RUNNING_DURING " == *" $s "* ]] || fail "live update: ${s} wasn't running during the migrate step (running: ${RUNNING_DURING})"
  done
  say "ok  every 1.7.0 service kept running during the migrate step"
  check_eq "the API answered during the migrate step" "$API_DURING" "200"
else
  say "note: the live migrate step finished between two polls; nothing to watch"
fi
assert_upgraded live
cleanup_project "$P"

# ── stopped, every app role ──
step "variant stopped-all"
legacy_upgrade upgrade-stopped-all stopped-all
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
cleanup_project "$P"

# ── stopped, connector only ──
step "variant stopped-connector"
legacy_upgrade upgrade-stopped-connector stopped-connector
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
check_eq ".env unchanged" "$(sha256sum "${DIR}/.env" | cut -d' ' -f1)" "$ENV_SUM_BEFORE"
check_eq "transactions unchanged" "$(tx_state "$DIR")" "$TX_BEFORE"
check_eq ".bundle_version unchanged" "$(cat "${DIR}/.bundle_version")" "$LEGACY_VERSION"
check "docker-compose.on-premise.yml is still 1.7.0's" bash -c "cd '$REPO_DIR' && git show 'v${LEGACY_VERSION}:docker-compose.on-premise.yml' | cmp -s - '${DIR}/docker-compose.on-premise.yml'"
check_eq "the same services run" "$(running_services "$P" | tr '\n' ' ')" "$LEGACY_SERVICES"
check "no staged release left" test ! -e "${DIR}/.update/${TEST_VERSION}"
check "no .update_log line" test ! -s "${DIR}/.update_log"
check "1.7.0 still healthy" wait_healthy "$P" 60
cleanup_project "$P"

scenario_end
