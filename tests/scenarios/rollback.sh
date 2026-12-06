#!/usr/bin/env bash
# rollback: right after a 1.7.0 → 1.8.0-test update (live, stopped with every app role, stopped with connector),
# update.sh --rollback --yes brings 1.7.0 back:
#   - the 1.7.0 services healthy, its `migrations` service not run, .env restored (adapter profiles back),
#     .bundle_version = 1.7.0;
#   - live: migrate version unchanged by the rollback;
#   - stopped: migrate version = stop migration - 1, not dirty; the tenant made on 1.7.0 and the one made on
#     1.8.0-test after the update are both still there;
#   - both: the 3 transactions written on 1.7.0 and the 2 written on 1.8.0-test are all still there, same ids and
#     columns (stopped: converted back to the plain 1.7 table);
#   - a second --rollback is refused.
set -euo pipefail
# shellcheck source=tests/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib.sh"
scenario_begin rollback

# rollback_variant <variant> <bundle label> <live|stopped>
rollback_variant() {
  local variant="$1" label="$2" mode="$3" before since started log hint_cmd txs
  step "variant ${variant}"
  legacy_upgrade "rollback-${variant}" "$label"
  [ "$UPD_RC" = 0 ] || fail "update.sh exited ${UPD_RC}" "$UPD_LOG"
  check "1.8.0-test healthy" wait_healthy "$P" 300
  check "1.8.0-test: super admin login" sa_login "$DIR" -env
  check "1.8.0-test: create tenant pp-test-after" create_tenant pp-test-after
  # a transaction pushed after the update must survive the rollback (spec 07; migration 49's down conversion)
  check "1.8.0-test: write 2 transactions" seed_transactions "$DIR" after 2 '1 minute'
  txs="$(tx_state "$DIR")"
  check_eq "1.8.0-test: 5 transactions (3 from 1.7.0, 2 new)" "${txs%% *}" "5"
  before="$(db_version "$DIR")"

  if [ "$mode" = live ]; then
    # W12: an override written for 1.8.0-test's services (webhooks doesn't exist in 1.7.0) is refused before
    # anything is stopped or changed, not read as "no services to start" halfway through
    printf 'services:\n  webhooks:\n    environment:\n      PP_TEST_OVERRIDE: "1"\n' >"${DIR}/docker-compose.pp-test.override.yml"
    if run_update "$DIR" "${PP_TEST_WORK}/${P}.rollback-override.log" --rollback --yes; then
      fail "--rollback went on with an override that doesn't fit 1.7.0" "${PP_TEST_WORK}/${P}.rollback-override.log"
    fi
    check "the message names the override" grep -q "doesn't fit the services of ${LEGACY_VERSION}" "${PP_TEST_WORK}/${P}.rollback-override.log"
    check_eq ".bundle_version unchanged by the refused rollback" "$(cat "${DIR}/.bundle_version")" "$TEST_VERSION"
    check "1.8.0-test still healthy" wait_healthy "$P" 60
    rm -f "${DIR}/docker-compose.pp-test.override.yml"
  fi

  log="${PP_TEST_WORK}/${P}.rollback.log"
  since="$(date +%s)"
  if ! run_update "$DIR" "$log" --rollback --yes; then
    fail "update.sh --rollback failed" "$log"
  fi
  say "ok  update.sh --rollback --yes exited 0"
  check "1.7.0 healthy again" wait_healthy "$P" 300
  check "no stage of ${TEST_VERSION} left after the rollback" test ! -e "${DIR}/.update/${TEST_VERSION}"
  started="$(docker events --since "$since" --until "$(($(date +%s) + 1))" --filter "label=com.docker.compose.project=${P}" \
    --filter event=start --format '{{index .Actor.Attributes "com.docker.compose.service"}}' | sort -u | tr '\n' ' ')"
  [[ " $started " != *" migrations "* ]] || fail "the rollback ran 1.7.0's migrations service (started: ${started})"
  say "ok  1.7.0's migrations service was not run (started: ${started})"
  # W08: 1.7.0's compose runs its `migrations` service on a plain `up -d`, which fails on the newer database.
  # The rollback says so and prints the command that works.
  check "the rollback warns about a plain up -d" grep -q 'Until you update again' "$log"
  if pp_compose "$DIR" up -d >"${log}.plainup" 2>&1; then
    fail "a plain 'docker compose up -d' succeeded on 1.7.0 over the newer database (the warning would be wrong)" "${log}.plainup"
  fi
  say "ok  a plain 'docker compose up -d' fails, as the rollback said"
  # the failed plain up left the exited migrations container; wait_healthy would count it against the printed command
  pp_compose "$DIR" rm -f migrations >/dev/null 2>&1 || true
  hint_cmd="$(sed -nE 's/^  (docker compose .*--no-deps .*)$/\1/p' "$log" | tail -n1)"
  [ -n "$hint_cmd" ] || fail "the rollback printed no up -d --no-deps command" "$log"
  (cd "$DIR" && bash -c "$hint_cmd") >"${log}.hintup" 2>&1 || fail "the printed command failed: ${hint_cmd}" "${log}.hintup"
  check "1.7.0 healthy after the printed command" wait_healthy "$P" 300
  check_eq ".bundle_version" "$(cat "${DIR}/.bundle_version")" "$LEGACY_VERSION"
  check_eq ".env restored: adapter profiles back" \
    "$(env_value COMPOSE_PROFILES "${DIR}/.env" | tr ',' '\n' | grep -xE 'voiso|mailgun' | sort | tr '\n' ' ')" "mailgun voiso "
  for role in api connector; do
    check_eq "${role} runs the 1.7.0 backend" "$(service_image "$P" "$role")" "${BACKEND_REPO}:${LEGACY_BACKEND_TAG}"
  done
  if [ "$mode" = live ]; then
    check_eq "migrate version unchanged by the rollback" "$(db_version "$DIR")" "$before"
  else
    check_eq "migrate version = stop migration - 1, not dirty" "$(db_version "$DIR")" "$((STOP_FROM - 1)) f"
    check_eq "tenant pp-test-before kept" "$(tenant_count "$DIR" pp-test-before)" "1"
    check_eq "tenant pp-test-after (made on 1.8.0-test) kept" "$(tenant_count "$DIR" pp-test-after)" "1"
  fi
  check_eq "transactions kept by the rollback (count, ids, every column)" "$(tx_state "$DIR")" "$txs"
  if [ "$mode" = stopped ]; then
    check_eq "transactions is the plain 1.7 table again" "$(tx_relkind "$DIR")" "r"
  fi
  if run_update "$DIR" "${log}.2" --rollback --yes; then
    fail "a second --rollback was accepted" "${log}.2"
  fi
  say "ok  a second --rollback is refused"
  check "1.7.0 still healthy" wait_healthy "$P" 60
  cleanup_project "$P"
}

rollback_variant live live live
rollback_variant stopped-all stopped-all stopped
rollback_variant stopped-connector stopped-connector stopped

scenario_end
