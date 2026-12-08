#!/usr/bin/env bash
# monitoring: a fresh install with monitoring on, then the assertions of spec 05 §5: Grafana health, every
# alert rule provisioned, `up == 1` per role plus node and postgres, the api's access lines in
# VictoriaLogs, ProcessDown firing after `worker` stops, and no grafana.com traffic settings. W2 (on-prem spec 10):
# every metric a rule or a dashboard uses is in a real scrape (FIRST_USE_ONLY aside), and Grafana lists the four
# app dashboards.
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

# D-71, on-prem half: check.sh proves METRICS.md lists every metric a rule or a dashboard uses; this proves a real
# scrape of the running bundle has it. Names allowed to be absent: each appears only on first use and nothing in
# this scenario makes it (metrics_reference.md has no "pre-initialised" note for it). A listed name that does
# appear is fine; keep the list short.
FIRST_USE_ONLY=(
  pp_provider_limiter_waits_total        # no provider send waits for the limiter here
  pp_provider_limiter_wait_seconds_total # the same
  pp_rate_limiter_errors_total           # Valkey never fails here
  pp_whatsapp_status_changes_total       # no WhatsApp account changes status here
  pp_tls_cert_expiry_timestamp_seconds   # the test hostnames serve no certificate, so no expiry is read
  pp_tls_check_ok                        # the same: no host here is dialled, so no check result exists
  pp_backup_last_dump_timestamp_seconds  # no nightly dump runs here; the backup scenario proves both
  pp_backup_last_run_timestamp_seconds
)

# The expr of every rule in a rules.yml: inline, or the indented lines of a `|` / `>` block (no YAML parser here).
rule_exprs() {
  awk '
    /^[[:space:]]*expr:/ {
      ind = match($0, /[^[:space:]]/)
      rest = $0
      sub(/^[[:space:]]*expr:[[:space:]]*/, "", rest)
      if (rest ~ /^[|>][-+]?[[:space:]]*$/) { inblock = 1 } else { print rest; inblock = 0 }
      next
    }
    inblock {
      if ($0 ~ /^[[:space:]]*$/) next
      if (match($0, /[^[:space:]]/) > ind) { print; next }
      inblock = 0
    }
  ' "$1"
}

step "every metric a rule or a dashboard uses is in a real scrape (up to 150 s)"
# the same extraction as monitoring/tools/check.sh step 4: quoted strings out, then the metric-like identifiers
used="$( {
  jq -r '.. | objects | (.expr?, .definition?) | strings' "${DIR}"/monitoring/grafana/dashboards/*.json
  rule_exprs "${DIR}/monitoring/alerts/rules.yml"
} | sed -E 's/"[^"]*"//g' | grep -oE '[a-zA-Z_:][a-zA-Z0-9_:]*' \
  | grep -E '^(up|pp_.*|go_.*|process_.*|node_.*|pg_.*)$' | sort -u || true)"
[ -n "$used" ] || fail "no metric name found in rules.yml or the dashboards"
say "$(wc -l <<<"$used" | tr -d ' ') metric names used by rules.yml and the dashboards"
# the series that appear on first use and that the harness can make: an error envelope, a failed login
curl -s -o /dev/null -H "Host: ${CRM_HOST}" "http://127.0.0.1:${API_PORT}/api/v1/no-such-route" || true
jq -nc --arg e "$SUPER_ADMIN_EMAIL" '{email: $e, password: "pp-test-wrong-password", remember_me: false}' \
  | curl -s -o /dev/null -H "Host: ${ADMIN_HOST}" -H 'Content-Type: application/json' --data-binary @- \
    "http://127.0.0.1:${API_PORT}/api/v1/auth/login" || true
first_use="$(printf '%s\n' "${FIRST_USE_ONLY[@]}" | sort -u)"
names_re="$(paste -sd'|' <<<"$used")"
absent=""
missing=""
t0="$SECONDS"
while true; do
  present="$(vm_query "count by (__name__) ({__name__=~\"${names_re}\"})" 2>/dev/null \
    | jq -r '.data.result[].metric.__name__' 2>/dev/null | sort -u || true)"
  absent="$(comm -23 <(printf '%s\n' "$used") <(printf '%s\n' "$present"))"
  missing="$(comm -23 <(printf '%s\n' "$absent") <(printf '%s\n' "$first_use") | paste -sd' ' -)"
  if [ -z "$missing" ] || (( SECONDS - t0 >= 150 )); then
    break
  fi
  sleep 10
done
while read -r n; do
  [ -z "$n" ] || say "    ${n}: not in this scrape (first use)"
done < <(comm -12 <(printf '%s\n' "$absent") <(printf '%s\n' "$first_use"))
[ -z "$missing" ] || fail "used by a rule or dashboard but in no scrape: ${missing}. Fix the name in rules.yml / the dashboard (see metrics_reference.md) or add it to FIRST_USE_ONLY with the reason."
say "ok  every used metric outside FIRST_USE_ONLY is in the scrape"

step "Grafana lists the four app dashboards (spec 08)"
want_titles="$(jq -r '.title' "${DIR}"/monitoring/grafana/dashboards/app-*.json | sort -u)"
check_eq "app dashboards in the bundle" "$(wc -l <<<"$want_titles" | tr -d ' ')" "4"
listed_titles="$(grafana_api '/api/search?type=dash-db&limit=5000' | jq -r '.[].title' | sort -u)"
check_eq "app dashboards Grafana doesn't list" "$(comm -23 <(printf '%s\n' "$want_titles") <(printf '%s\n' "$listed_titles") | paste -sd',' -)" ""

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
# every container (victoriametrics, victorialogs, fluentbit and the exporters have no healthcheck): W21
assert_no_restarts "$P"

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
