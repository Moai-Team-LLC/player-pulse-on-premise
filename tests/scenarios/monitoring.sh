#!/usr/bin/env bash
# monitoring: a fresh install with monitoring on, then the assertions of spec 05 §5: Grafana health, every
# alert rule provisioned, `up == 1` per role plus node and postgres, the api's access lines in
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

step "Grafana health (its healthcheck, and the sender form: the install passed \"Name <addr>\")"
check "grafana has a healthcheck and is healthy" test "$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{end}}' "$(container_of "$P" grafana)")" = "healthy"
check "/grafana/api/health is ok" bash -c "curl -sS '${GRAFANA}/api/health' | jq -e '.database == \"ok\"'"
check_eq "ALERT_SMTP_FROM in .env is the bare address" "$(env_value ALERT_SMTP_FROM "${DIR}/.env")" "noreply@${CRM_HOST}"
check_eq "grafana's GF_SMTP_FROM_ADDRESS is the bare address" \
  "$(docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$(container_of "$P" grafana)" | sed -n 's/^GF_SMTP_FROM_ADDRESS=//p')" "noreply@${CRM_HOST}"

step "alert rules provisioned"
expected="$( {
  sed -nE 's/^[[:space:]]*- alert:[[:space:]]*([A-Za-z0-9_]+).*/\1/p' "${DIR}/monitoring/alerts/rules.yml"
  sed -nE 's/^[[:space:]]*title:[[:space:]]*([A-Za-z0-9_]+).*/\1/p' "${DIR}/monitoring/grafana/provisioning/alerting/log-rules.yaml"
} | sort -u)"
listed="$(grafana_api /api/v1/provisioning/alert-rules | jq -r '.[].title' | sort -u)"
absent_rules="$(comm -23 <(printf '%s\n' "$expected") <(printf '%s\n' "$listed"))"
check_eq "every rule of rules.yml and log-rules.yaml is listed ($(wc -l <<<"$expected") rules)" "$absent_rules" ""

step "runbooks: every docker compose command names the compose file (W17)"
if grep -nE 'docker compose ([^-]|$)' "${DIR}/monitoring/alerts/rules.yml" "${DIR}/monitoring/grafana/provisioning/alerting/log-rules.yaml" \
  "${DIR}/monitoring/grafana/provisioning/alerting/rules.generated.yaml"; then
  fail "an alert runbook has a 'docker compose' command without -f docker-compose.on-premise.yml (it fails in the install directory)"
fi
say "ok  no runbook runs docker compose without -f"

step "VictoriaMetrics: up == 1 for the 6 roles, node and postgres (up to 120 s)"
want="node pp-api pp-connector pp-import pp-webhooks pp-whatsapp pp-worker postgres"
got=""
for _ in $(seq 1 40); do
  # `up == 1` drops series whose value is 0: a refused scrape still produces `up 0`, which must not pass.
  got="$(internal_get 'http://victoriametrics:8428/api/v1/query' --data-urlencode 'query=up == 1' 2>/dev/null \
    | jq -r '.data.result[].metric.job' 2>/dev/null | sort -u | tr '\n' ' ' || true)"
  ok=true
  for j in $want; do
    [[ " $got " == *" $j "* ]] || ok=false
  done
  [ "$ok" = true ] && break
  sleep 3
done
for j in $want; do
  [[ " $got " == *" $j "* ]] || fail "job ${j} has no series with up == 1 (jobs up: ${got})"
done
say "ok  up == 1 for: ${want}"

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
# every container (victoriametrics, victorialogs, fluentbit and the exporters have no healthcheck): W21
assert_no_restarts "$P"

scenario_end
