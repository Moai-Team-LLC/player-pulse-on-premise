#!/usr/bin/env bash
# monitoring: a fresh install with monitoring on, then the assertions of spec 05 §5: Grafana health, every
# alert rule provisioned, an `up` series per role plus node and postgres, the api's access lines in
# VictoriaLogs, ProcessDown firing after `worker` stops, and no grafana.com traffic settings.
set -euo pipefail
# shellcheck source=tests/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib.sh"
scenario_begin monitoring

new_project monitoring
start_s3
fresh_install live yes
check "all containers healthy" wait_healthy "$P" 300

GRAFANA="http://127.0.0.1:${GRAFANA_PORT}/grafana"
GRAFANA_PW="$(env_value GRAFANA_ADMIN_PASSWORD "${DIR}/.env")"

# Grafana API as admin; the password goes through curl's config on stdin, not argv.
grafana_api() {
  printf 'user = "admin:%s"\n' "$GRAFANA_PW" | curl -sS -K - "${GRAFANA}$1"
}

# A query against a service on the project's internal network, through the pinned curl image.
internal_get() {
  docker run --rm --label "pp-test.project=${P}" --network "${P}_internal" "$CURL_IMAGE" -sS -G "$1" "${@:2}"
}

step "Grafana health (up to 180 s: grafana has no healthcheck, and its first start migrates its own DB)"
for _ in $(seq 1 60); do
  curl -sS "${GRAFANA}/api/health" 2>/dev/null | jq -e '.database == "ok"' >/dev/null 2>&1 && break
  sleep 3
done
check "/grafana/api/health is ok" bash -c "curl -sS '${GRAFANA}/api/health' | jq -e '.database == \"ok\"'"

step "alert rules provisioned"
expected="$( {
  sed -nE 's/^[[:space:]]*- alert:[[:space:]]*([A-Za-z0-9_]+).*/\1/p' "${DIR}/monitoring/alerts/rules.yml"
  sed -nE 's/^[[:space:]]*title:[[:space:]]*([A-Za-z0-9_]+).*/\1/p' "${DIR}/monitoring/grafana/provisioning/alerting/log-rules.yaml"
} | sort -u)"
listed="$(grafana_api /api/v1/provisioning/alert-rules | jq -r '.[].title' | sort -u)"
absent_rules="$(comm -23 <(printf '%s\n' "$expected") <(printf '%s\n' "$listed"))"
check_eq "every rule of rules.yml and log-rules.yaml is listed ($(wc -l <<<"$expected") rules)" "$absent_rules" ""

step "VictoriaMetrics: up series for the 6 roles, node and postgres (up to 120 s)"
want="node pp-api pp-connector pp-import pp-webhooks pp-whatsapp pp-worker postgres"
got=""
for _ in $(seq 1 40); do
  got="$(internal_get 'http://victoriametrics:8428/api/v1/query' --data-urlencode 'query=up' 2>/dev/null \
    | jq -r '.data.result[].metric.job' 2>/dev/null | sort -u | tr '\n' ' ' || true)"
  ok=true
  for j in $want; do
    [[ " $got " == *" $j "* ]] || ok=false
  done
  [ "$ok" = true ] && break
  sleep 3
done
for j in $want; do
  [[ " $got " == *" $j "* ]] || fail "no up series for job ${j} (jobs seen: ${got})"
done
say "ok  up series for: ${want}"

step "VictoriaLogs: the api's access lines"
for _ in 1 2 3; do
  curl -s -o /dev/null -H "Host: ${CRM_HOST}" "http://127.0.0.1:${API_PORT}/api/v1/bootstrap" || true
done
lines=0
for _ in $(seq 1 30); do
  lines="$(internal_get 'http://victorialogs:9428/select/logsql/query' --data-urlencode 'query=service:api "http request"' \
    --data-urlencode 'limit=5' 2>/dev/null | grep -c '"service":"api"' || true)"
  [ "${lines:-0}" -gt 0 ] && break
  sleep 3
done
check "VictoriaLogs returns http request lines of service api" test "${lines:-0}" -gt 0

step "Grafana: no grafana.com traffic"
gid="$(container_of "$P" grafana)"
genv="$(docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$gid")"
for kv in GF_ANALYTICS_REPORTING_ENABLED=false GF_ANALYTICS_CHECK_FOR_UPDATES=false GF_ANALYTICS_CHECK_FOR_PLUGIN_UPDATES=false \
  GF_NEWS_NEWS_FEED_ENABLED=false GF_PLUGINS_PREINSTALL_DISABLED=true GF_PLUGINS_PUBLIC_KEY_RETRIEVAL_DISABLED=true \
  GF_PLUGINS_PLUGIN_ADMIN_ENABLED=false GF_SECURITY_DISABLE_GRAVATAR=true GF_SNAPSHOTS_EXTERNAL_ENABLED=false \
  GF_GRAFANA_COM_URL=http://127.0.0.1:1; do
  grep -qx -- "$kv" <<<"$genv" || fail "grafana runs without ${kv}"
done
say "ok  grafana's phone-home settings are off"
if docker logs "$gid" 2>&1 | grep -qi 'grafana\.com'; then
  docker logs "$gid" 2>&1 | grep -i 'grafana\.com' | head -n 5 >&2
  fail "grafana's log mentions grafana.com"
fi
say "ok  grafana's log has no grafana.com request"

# assert_grafana_env <description> <project> <KEY=value>...: the grafana container of <project> runs with every
# KEY=value. A failure names the key only: GF_SMTP_PASSWORD's value never reaches the output.
assert_grafana_env() {
  local what="$1" project="$2" id env kv
  shift 2
  id="$(container_of "$project" grafana)"
  [ -n "$id" ] || fail "${what}: no grafana container in ${project}"
  env="$(docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$id")"
  for kv in "$@"; do
    grep -qxF -- "$kv" <<<"$env" || fail "${what}: grafana runs without ${kv%%=*} set as expected"
  done
  say "ok  ${what}"
}

step "alert email: MAIL_PROVIDER=smtp reuses SMTP_* (GF_SMTP_*)"
check_eq "ALERT_SMTP_ENABLED in .env" "$(env_value ALERT_SMTP_ENABLED "${DIR}/.env")" "true"
check_eq "ALERT_SMTP_HOST in .env stays empty (SMTP_* are reused)" "$(env_value ALERT_SMTP_HOST "${DIR}/.env")" ""
assert_grafana_env "grafana's GF_SMTP_* come from SMTP_*" "$P" \
  "GF_SMTP_ENABLED=true" "GF_SMTP_HOST=${GW}:1" "GF_SMTP_USER=pp-test" \
  "GF_SMTP_FROM_ADDRESS=noreply@${CRM_HOST}" "GF_SMTP_PASSWORD=$(env_value SMTP_PASSWORD "$INSTALL_SECRETS")"

step "ProcessDown fires within 3 minutes of stopping worker"
check "stop worker" pp_compose "$DIR" stop worker
t0="$SECONDS"
state=""
while (( SECONDS - t0 < 240 )); do
  state="$(grafana_api /api/prometheus/grafana/api/v1/alerts 2>/dev/null \
    | jq -r '[.data.alerts[]? | select(.labels.alertname == "ProcessDown") | .state] | join(",")' 2>/dev/null || true)"
  [[ "$state" == *Alerting* || "$state" == *firing* ]] && break
  sleep 10
done
took=$((SECONDS - t0))
[[ "$state" == *Alerting* || "$state" == *firing* ]] || fail "ProcessDown didn't fire within 240 s (state: ${state:-none})"
check "ProcessDown fired within 180 s (took ${took} s)" test "$took" -le 180
check "grafana not OOM-killed" test "$(docker inspect -f '{{.State.OOMKilled}} {{.RestartCount}}' "$gid")" = "false 0"

# Two more installs, with MAIL_PROVIDER=mailgun (the app only needs the key's presence to start; nothing is
# sent). The first project goes away first: the next installs use the same host ports. Settings only, no delivery.
MAILGUN_FLAGS=(--mail-provider=mailgun --mailgun-domain=mg.pp-test.invalid --mailgun-region=us)
MAILGUN_SECRETS="MAILGUN_API_KEY=key-pp-test-unreachable"

step "alert email: MAIL_PROVIDER=mailgun with --alert-smtp=skip turns Grafana's SMTP off"
cleanup_project "$P"
new_project monitoring-mg-skip
start_s3
INSTALL_EXTRA_SECRETS="$MAILGUN_SECRETS" fresh_install live yes "${MAILGUN_FLAGS[@]}" --alert-smtp=skip
check_eq "ALERT_SMTP_ENABLED in .env" "$(env_value ALERT_SMTP_ENABLED "${DIR}/.env")" "false"
for key in ALERT_SMTP_HOST ALERT_SMTP_PORT ALERT_SMTP_USER ALERT_SMTP_PASSWORD; do
  check_eq "${key} in .env is empty" "$(env_value "$key" "${DIR}/.env")" ""
done
assert_grafana_env "GF_SMTP_ENABLED=false" "$P" "GF_SMTP_ENABLED=false"
check "the summary warns that email alerts are off" grep -q 'email alerts are off' "$INSTALL_LOG"

step "alert email: MAIL_PROVIDER=mailgun with --alert-smtp-* set feeds Grafana's SMTP from them"
cleanup_project "$P"
new_project monitoring-mg-smtp
start_s3
alert_password="pp-test-alert-smtp-pw"
INSTALL_EXTRA_SECRETS="${MAILGUN_SECRETS}"$'\n'"ALERT_SMTP_PASSWORD=${alert_password}" \
  fresh_install live yes "${MAILGUN_FLAGS[@]}" \
  --alert-smtp-host=smtp.mg.pp-test.invalid --alert-smtp-port=2525 --alert-smtp-user=postmaster@mg.pp-test.invalid
check_eq "ALERT_SMTP_ENABLED in .env" "$(env_value ALERT_SMTP_ENABLED "${DIR}/.env")" "true"
check_eq "ALERT_SMTP_HOST in .env" "$(env_value ALERT_SMTP_HOST "${DIR}/.env")" "smtp.mg.pp-test.invalid"
check_eq "ALERT_SMTP_PORT in .env" "$(env_value ALERT_SMTP_PORT "${DIR}/.env")" "2525"
check_eq "--alert-smtp-password reached .env through --secrets-file" "$(env_value ALERT_SMTP_PASSWORD "${DIR}/.env")" "$alert_password"
assert_grafana_env "grafana's GF_SMTP_* come from ALERT_SMTP_*" "$P" \
  "GF_SMTP_ENABLED=true" "GF_SMTP_HOST=smtp.mg.pp-test.invalid:2525" "GF_SMTP_USER=postmaster@mg.pp-test.invalid" \
  "GF_SMTP_PASSWORD=${alert_password}"
if grep -qF -- "$alert_password" "$INSTALL_LOG"; then
  fail "the alert SMTP password appears in the install output"
fi
say "ok  the alert SMTP password is not in the install output"

scenario_end
