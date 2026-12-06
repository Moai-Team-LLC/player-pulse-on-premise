#!/usr/bin/env bash
# fresh-install: install.sh --non-interactive --env-copied with every flag, bundled DB, bundled Valkey and
# monitoring on, from the 1.8.0-test offline bundle (spec 07 §3.4).
set -euo pipefail
# shellcheck source=tests/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib.sh"
scenario_begin fresh-install

new_project fresh
start_s3

step "a run without --env-copied stops before writing .env"
nocopy="${PP_TEST_WORK}/${P}-nocopy"
extract_bundle "$(bundle_path live)" "$nocopy"
install_flags yes
args=()
for f in "${INSTALL_FLAGS[@]}"; do
  [ "$f" = --env-copied ] || args+=("$f")
done
if "${nocopy}/install.sh" "${args[@]}" --database=bundled --offline="$(bundle_path live)" >"${nocopy}.log" 2>&1; then
  fail "install.sh without --env-copied succeeded" "${nocopy}.log"
fi
check "no .env written" test ! -e "${nocopy}/.env"
check "the message names --env-copied" grep -q -- '--env-copied' "${nocopy}.log"
rm -rf "$nocopy" "${nocopy}.log"

step "install"
fresh_install live yes

# the archive was extracted under umask 077 (extract_bundle): install.sh must open these to the containers (W16)
for f in monitoring/victoriametrics/scrape.yml monitoring/grafana/provisioning/alerting/policies.yaml monitoring/fluent-bit/fluent-bit.yaml \
  proxy/nginx.conf.template postgres/roles.sql; do
  (( 8#$(stat -c %a "${DIR}/${f}") & 8#004 )) || fail "${f} isn't readable by other users after the install (mode $(stat -c %a "${DIR}/${f}"))"
done
say "ok  monitoring/, proxy/ and postgres/ files are readable by the containers"

step "no secret on install.sh's command line (--secrets-file)"
argv=" ${INSTALL_FLAGS[*]} "
for secret_name in LICENSE_KEY S3_SECRET_KEY SMTP_PASSWORD; do
  secret_value="$(env_value "$secret_name" "$INSTALL_SECRETS")"
  [ -n "$secret_value" ] || fail "${INSTALL_SECRETS} has no ${secret_name}"
  [[ "$argv" != *"$secret_value"* ]] || fail "${secret_name}'s value is on install.sh's command line"
  [ "$(env_value "$secret_name" "${DIR}/.env")" = "$secret_value" ] || fail "${secret_name} in .env isn't the --secrets-file value"
done
unset argv secret_value
say "ok  the licence and passwords reached .env through --secrets-file only"

step "every service healthy"
check "all containers healthy" wait_healthy "$P" 300

step "super admin login through api with Host: ${ADMIN_HOST}"
check "login (step-up code read from Valkey) answers 200 with a session" sa_login "$DIR" "${DIR}/initial-admin-password"
check_eq "X-App-Version" "$SA_VERSION" "$TEST_VERSION"
check_eq "GET /api/v1/tenants as super admin" "$(sa_api GET /api/v1/tenants)" "200"

step "app containers: read-only, user 10001, memory limit, /tmp, no ops port"
for role in api connector webhooks worker import whatsapp; do
  id="$(container_of "$P" "$role")"
  [ -n "$id" ] || fail "no ${role} container"
  check_eq "${role}: ReadonlyRootfs" "$(docker inspect -f '{{.HostConfig.ReadonlyRootfs}}' "$id")" "true"
  check_eq "${role}: user" "$(docker inspect -f '{{.Config.User}}' "$id")" "10001:10001"
  mem="$(docker inspect -f '{{.HostConfig.Memory}}' "$id")"
  check "${role}: memory limit set (${mem})" test "$mem" -gt 0
  case "$role" in
    connector | webhooks | worker)
      check_eq "${role}: /tmp tmpfs" "$(docker inspect -f '{{index .HostConfig.Tmpfs "/tmp"}}' "$id")" "size=64m"
      ;;
    *)
      check_eq "${role}: /tmp volume" "$(docker inspect -f '{{range .Mounts}}{{if eq .Destination "/tmp"}}{{.Type}}{{end}}{{end}}' "$id")" "volume"
      ;;
  esac
  if docker port "$id" 2>/dev/null | grep -q '^8090/'; then
    fail "${role} publishes the ops port 8090"
  fi
  say "ok  ${role}: ops port 8090 not published"
done

step "100 MB written to /tmp in api, no OOM kill"
api_id="$(container_of "$P" api)"
restarts_before="$(docker inspect -f '{{.RestartCount}}' "$api_id")"
check "dd 100 MB into /tmp" pp_compose "$DIR" exec -T api dd if=/dev/zero of=/tmp/pp-test.bin bs=1M count=100
check_eq "api not OOM-killed" "$(docker inspect -f '{{.State.OOMKilled}}' "$api_id")" "false"
check_eq "api not restarted" "$(docker inspect -f '{{.RestartCount}}' "$api_id")" "$restarts_before"
check_eq "api still running" "$(docker inspect -f '{{.State.Status}}' "$api_id")" "running"
pp_compose "$DIR" exec -T api rm -f /tmp/pp-test.bin

step ".env"
check_eq ".env mode" "$(stat -c '%a' "${DIR}/.env")" "600"
empty=()
while read -r key; do
  [ "$key" = BOOTSTRAP_SUPER_ADMIN_PASSWORD ] && continue # moved to initial-admin-password (03 step 12)
  [ -n "$(env_value "$key" "${DIR}/.env")" ] || empty+=("$key")
done < <(grep -E '^[A-Z_]+=.*#.*generated' "${DIR}/.env.example" | cut -d= -f1)
check_eq "no empty generated key in .env" "${empty[*]:-}" ""
check "initial-admin-password is 0600" test "$(stat -c '%a' "${DIR}/initial-admin-password")" = 600

step "proxy/render-nginx.sh"
check "render-nginx.sh runs" bash -c "cd '$DIR' && ./proxy/render-nginx.sh"
check "proxy/player-pulse.nginx.conf written" test -s "${DIR}/proxy/player-pulse.nginx.conf"
check "the config names the three hostnames" bash -c "grep -q '${CRM_HOST}' '${DIR}/proxy/player-pulse.nginx.conf' && grep -q '${INT_HOST}' '${DIR}/proxy/player-pulse.nginx.conf' && grep -q '${ADMIN_HOST}' '${DIR}/proxy/player-pulse.nginx.conf'"

step "summary"
check "the summary prints the first-tenant step" grep -q "Create your tenant in the super admin panel (https://${ADMIN_HOST})" "$INSTALL_LOG"
check "the summary names the main domain for a single tenant" grep -q "set its domain to ${CRM_HOST}" "$INSTALL_LOG"
check "the summary prints .bundle_version's version" grep -q "Installation complete (bundle ${TEST_VERSION})" "$INSTALL_LOG"
check_eq ".bundle_version" "$(cat "${DIR}/.bundle_version")" "$TEST_VERSION"

step "roles: SCRAM verifiers, pp_monitor, no password in the output or the logs"
for role in pp_owner pp_app pp_whatsapp pp_monitor; do
  check_eq "${role} has a SCRAM-SHA-256 verifier" "$(db_sql "$DIR" "SELECT left(rolpassword, 14) FROM pg_authid WHERE rolname = '${role}'")" 'SCRAM-SHA-256$'
done
check_eq "pp_monitor is a member of pg_monitor" "$(db_sql "$DIR" "SELECT pg_has_role('pp_monitor', 'pg_monitor', 'MEMBER')")" "t"
check "apply-roles.sh again is a no-op that succeeds" bash -c "cd '$DIR' && ./postgres/apply-roles.sh docker-compose.on-premise.yml"
pp_compose "$DIR" logs --no-color >"${PP_TEST_WORK}/${P}.compose.log" 2>&1 || true
for key in DB_OWNER_PASSWORD DB_APP_PASSWORD DB_WHATSAPP_PASSWORD DB_MONITOR_PASSWORD; do
  value="$(env_value "$key" "${DIR}/.env")"
  if grep -qF -- "$value" "$INSTALL_LOG" "${PP_TEST_WORK}/${P}.compose.log"; then
    fail "${key}'s value appears in the install output or docker compose logs"
  fi
done
say "ok  no role password in the install output or docker compose logs"

step "no container restarted or OOM-killed, the monitoring ones included (W21)"
assert_no_restarts "$P"

scenario_end
