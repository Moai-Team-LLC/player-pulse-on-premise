#!/usr/bin/env bash
# Tests the nginx config: renders proxy/nginx.conf.template from proxy/test/fixture-env, runs it in an
# nginx container in front of one stub upstream per port, and checks where each hostname and path lands.
# Usage: bash proxy/test/run.sh
#
# Needs docker and jq. Starts only throwaway containers and one network, all labelled pp-proxy-test,
# and removes them on exit. Prints PASS/FAIL per assertion; exits 1 when any assertion fails.
set -euo pipefail

# test-only image, never shipped
NGINX_IMAGE="nginx:1.28.3-alpine"
LABEL="pp-proxy-test"
RUN_ID="pp-proxy-test-$$"
NETWORK="$RUN_ID"

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROXY_DIR="$(dirname "$TEST_DIR")"
RENDER="$PROXY_DIR/render-nginx.sh"
FIXTURE="$TEST_DIR/fixture-env"

STUBS="frontend api connector webhooks superadmin grafana"

for tool in docker jq; do
  command -v "$tool" >/dev/null || { echo "Error: $tool is not installed; nothing was started. Install it, then rerun bash proxy/test/run.sh" >&2; exit 1; }
done

TMP="$(mktemp -d)"
cleanup() {
  local id
  while read -r id; do
    [ -z "$id" ] || docker rm -f "$id" >/dev/null 2>&1 || true
  done < <(docker ps -aq --filter "label=$LABEL=$RUN_ID")
  docker network rm "$NETWORK" >/dev/null 2>&1 || true
  rm -rf "$TMP"
}
trap cleanup EXIT

FAILED=0
pass() { echo "PASS $1"; }
fail() { echo "FAIL $1${2:+ — $2}"; FAILED=$((FAILED + 1)); }

# Host port of each stub, as in fixture-env.
stub_port() {
  case "$1" in
    api) echo 8000 ;;
    connector) echo 8001 ;;
    webhooks) echo 8002 ;;
    frontend) echo 3000 ;;
    superadmin) echo 3001 ;;
    grafana) echo 3002 ;;
  esac
}

# Points every proxy_pass of a rendered config at the stubs: 127.0.0.1:<port> → <stub>:80.
point_at_stubs() {
  local src="$1" dst="$2" args=() name
  for name in $STUBS; do
    args+=(-e "s/127\\.0\\.0\\.1:$(stub_port "$name");/$name:80;/")
  done
  sed "${args[@]}" "$src" > "$dst"
}

# A stub answers "200 <name> …" on every path, 502 on /fail502 and 404 on /notfound.
# The body echoes the upgrade and X-Forwarded-Host headers it received, for the header assertions.
start_stub() {
  local name="$1"
  cat > "$TMP/stub-$name.conf" <<EOF
server {
    listen 80 default_server;
    default_type text/plain;
    location = /fail502 { return 502 "$name fail502\n"; }
    location = /notfound { return 404 "$name notfound\n"; }
    location / { return 200 "$name upgrade=\$http_upgrade connection=\$http_connection xfh=\$http_x_forwarded_host\n"; }
}
EOF
  # nginx runs as a daemon beside a placeholder PID 1, so stub_down/stub_up stop and start the upstream
  # while the container and its address stay: the proxy then sees "connection refused" at once, as it
  # does from a stopped role's published port, instead of waiting on a vanished address.
  docker create --name "$RUN_ID-$name" --label "$LABEL=$RUN_ID" --network "$NETWORK" --network-alias "$name" \
    "$NGINX_IMAGE" sh -c 'nginx && exec tail -f /dev/null' >/dev/null
  docker cp "$TMP/stub-$name.conf" "$RUN_ID-$name:/etc/nginx/conf.d/default.conf" >/dev/null
  docker start "$RUN_ID-$name" >/dev/null
  wait_for_stub "$name" up
}

# wait_for_stub <name> up|down
wait_for_stub() {
  local name="$1" want="$2" up
  for _ in $(seq 1 50); do
    up=down
    if docker exec "$RUN_ID-$name" curl -sf -o /dev/null http://127.0.0.1/ 2>/dev/null; then
      up=up
    fi
    [ "$up" != "$want" ] || return 0
    sleep 0.2
  done
  echo "Error: stub $name never went $want" >&2
  return 1
}

stub_down() {
  docker exec "$RUN_ID-$1" nginx -s stop >/dev/null 2>&1
  wait_for_stub "$1" down
}

stub_up() {
  docker exec "$RUN_ID-$1" nginx >/dev/null 2>&1
  wait_for_stub "$1" up
}

# Starts a proxy container named $1 with config $2 as its only conf.d file.
start_proxy() {
  local name="$1" conf="$2"
  docker create --name "$RUN_ID-$name" --label "$LABEL=$RUN_ID" --network "$NETWORK" "$NGINX_IMAGE" >/dev/null
  docker cp "$conf" "$RUN_ID-$name:/etc/nginx/conf.d/default.conf" >/dev/null
  docker start "$RUN_ID-$name" >/dev/null
  for _ in $(seq 1 50); do
    if docker exec "$RUN_ID-$name" curl -s -o /dev/null http://127.0.0.1/ 2>/dev/null; then
      return 0
    fi
    sleep 0.2
  done
  docker logs "$RUN_ID-$name" >&2 || true
  return 1
}

# nginx -t on a config, in a container on the stubs' network (proxy_pass hosts must resolve).
nginx_test() {
  local conf="$1" name
  name="$RUN_ID-t$RANDOM"
  docker create --name "$name" --label "$LABEL=$RUN_ID" --network "$NETWORK" "$NGINX_IMAGE" nginx -t >/dev/null
  docker cp "$conf" "$name:/etc/nginx/conf.d/default.conf" >/dev/null
  docker start -a "$name" >"$TMP/nginx-t.log" 2>&1
}

# fetch <proxy> <host> <path> [curl args…] → STATUS, HEADERS, BODY
fetch() {
  local proxy="$1" host="$2" path="$3" raw
  shift 3
  raw="$(docker exec "$RUN_ID-$proxy" curl -s -i --max-time 30 -H "Host: $host" "$@" "http://127.0.0.1$path" | tr -d '\r')" || raw=""
  STATUS="$(printf '%s\n' "$raw" | head -n1 | awk '{print $2}')"
  HEADERS="$(printf '%s\n' "$raw" | sed '/^$/q')"
  BODY="$(printf '%s\n' "$raw" | sed '1,/^$/d')"
}

header() {
  { printf '%s\n' "$HEADERS" | grep -i "^$1:" || true; } | head -n1 | cut -d: -f2- | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//'
}

# <host><path> reaches stub <name> with 200.
expect_stub() {
  local host="$1" path="$2" name="$3" got
  fetch proxy "$host" "$path"
  got="$(printf '%s\n' "$BODY" | head -n1 | awk '{print $1}')"
  if [ "$STATUS" = 200 ] && [ "$got" = "$name" ]; then
    pass "$host$path → $name"
  else
    fail "$host$path → $name" "got status '${STATUS}' from '${got}'"
  fi
}

# <host><path> answers the retryable JSON 503.
expect_unavailable() {
  local host="$1" path="$2" why="$3" ctype retry
  fetch proxy "$host" "$path"
  ctype="$(header Content-Type)"
  retry="$(header Retry-After)"
  if [ "$STATUS" = 503 ] && [ "$retry" = 120 ] && [ "$ctype" = application/json ] \
    && printf '%s' "$BODY" | jq -e '.code == "service_unavailable" and (.message | length > 0)' >/dev/null 2>&1; then
    pass "$host$path → 503 service_unavailable, Retry-After 120 ($why)"
  else
    fail "$host$path → 503 service_unavailable, Retry-After 120 ($why)" "got status '$STATUS', Retry-After '$retry', Content-Type '$ctype', body '$BODY'"
  fi
}

# ── Render ────────────────────────────────────────────────────────────────────
if bash "$RENDER" --env-file="$FIXTURE" --output="$TMP/rendered.conf" >/dev/null; then
  pass "render from fixture-env"
else
  fail "render from fixture-env"
  exit 1
fi
point_at_stubs "$TMP/rendered.conf" "$TMP/proxy.conf"
if grep -q '127\.0\.0\.1' "$TMP/proxy.conf"; then
  fail "every proxy_pass points at a stub" "$(grep -n '127\.0\.0\.1' "$TMP/proxy.conf")"
else
  pass "every proxy_pass points at a stub"
fi

# Every /api/v1/ws location has read and send timeouts ≥ 75 s (two blocks: CRM and admin).
if awk '
  /location = \/api\/v1\/ws \{/ { inws = 1; n++; r = 0; s = 0; next }
  inws && /proxy_read_timeout/ { v = $2; gsub(/[^0-9]/, "", v); if (v + 0 >= 75) r = 1 }
  inws && /proxy_send_timeout/ { v = $2; gsub(/[^0-9]/, "", v); if (v + 0 >= 75) s = 1 }
  inws && /^[ \t]*\}/ { if (!(r && s)) bad++; inws = 0 }
  END { exit !(n == 2 && bad == 0) }
' "$TMP/rendered.conf"; then
  pass "proxy_read_timeout and proxy_send_timeout ≥ 75s in both /api/v1/ws locations"
else
  fail "proxy_read_timeout and proxy_send_timeout ≥ 75s in both /api/v1/ws locations"
fi

# The printed steps keep the installed config before the copy and say how to put it back when nginx -t or certbot fails.
bash "$RENDER" --env-file="$FIXTURE" --output="$TMP/steps.conf" > "$TMP/steps.out"
if grep -q 'cp -p /etc/nginx/conf.d/player-pulse.conf /etc/nginx/conf.d/player-pulse.conf.bak' "$TMP/steps.out" \
  && grep -q 'cp -p /etc/nginx/conf.d/player-pulse.conf.bak /etc/nginx/conf.d/player-pulse.conf && sudo nginx -t' "$TMP/steps.out" \
  && [ "$(grep -n 'conf.bak' "$TMP/steps.out" | head -n1 | cut -d: -f1)" -lt "$(grep -n '1\. sudo cp' "$TMP/steps.out" | cut -d: -f1)" ]; then
  pass "printed steps back up the installed config and say how to restore it"
else
  fail "printed steps back up the installed config and say how to restore it" "$(cat "$TMP/steps.out")"
fi

# Monitoring off: no /grafana/ location.
sed 's/^COMPOSE_PROFILES=.*/COMPOSE_PROFILES=bundled-db,bundled-redis/' "$FIXTURE" > "$TMP/no-monitoring.env"
bash "$RENDER" --env-file="$TMP/no-monitoring.env" --output="$TMP/no-monitoring.conf" >/dev/null
if grep -q '/grafana/' "$TMP/no-monitoring.conf"; then
  fail "monitoring off → no /grafana/ location"
else
  pass "monitoring off → no /grafana/ location"
fi

# Missing INTEGRATIONS_DOMAIN: exit 1 naming the key, nothing written.
grep -v '^INTEGRATIONS_DOMAIN=' "$FIXTURE" > "$TMP/no-integrations.env"
rc=0
bash "$RENDER" --env-file="$TMP/no-integrations.env" --output="$TMP/no-integrations.conf" >/dev/null 2>"$TMP/no-integrations.err" || rc=$?
if [ "$rc" = 1 ] && grep -q 'INTEGRATIONS_DOMAIN' "$TMP/no-integrations.err" && [ ! -e "$TMP/no-integrations.conf" ]; then
  pass "missing INTEGRATIONS_DOMAIN → exit 1 naming the key, nothing written"
else
  fail "missing INTEGRATIONS_DOMAIN → exit 1 naming the key, nothing written" "exit $rc: $(cat "$TMP/no-integrations.err")"
fi

# ── Containers ────────────────────────────────────────────────────────────────
docker network create --label "$LABEL=$RUN_ID" "$NETWORK" >/dev/null
for name in $STUBS; do
  start_stub "$name"
done

if nginx_test "$TMP/proxy.conf"; then
  pass "nginx -t (monitoring on)"
else
  fail "nginx -t (monitoring on)" "$(cat "$TMP/nginx-t.log")"
fi
point_at_stubs "$TMP/no-monitoring.conf" "$TMP/no-monitoring-proxy.conf"
if nginx_test "$TMP/no-monitoring-proxy.conf"; then
  pass "nginx -t (monitoring off)"
else
  fail "nginx -t (monitoring off)" "$(cat "$TMP/nginx-t.log")"
fi

if ! start_proxy proxy "$TMP/proxy.conf"; then
  fail "proxy starts with the rendered config"
  exit 1
fi

# ── Routes ────────────────────────────────────────────────────────────────────
expect_stub crm.test / frontend
expect_stub crm.test /api/v1/x api
expect_stub crm.test /webhooks/voiso/t webhooks
expect_stub int.test /v1/players connector
expect_stub int.test /webhooks/mailgun/t webhooks
expect_stub admin.test / superadmin
expect_stub admin.test /api/v1/x api
expect_stub admin.test /grafana/ grafana
# integrations never routes the staff API; the CRM hostname never serves Grafana
expect_stub int.test /api/v1/x connector
expect_stub crm.test /grafana/ frontend
# Grafana's unauthenticated metrics endpoint is not served through the admin hostname
fetch proxy admin.test /grafana/metrics
if [ "$STATUS" = 403 ]; then
  pass "admin.test/grafana/metrics → 403"
else
  fail "admin.test/grafana/metrics → 403" "got status '$STATUS', body '$BODY'"
fi

# Websocket upgrade reaches api with the upgrade headers.
fetch proxy crm.test /api/v1/ws -H 'Upgrade: websocket' -H 'Connection: Upgrade'
if [ "$STATUS" = 200 ] && printf '%s' "$BODY" | grep -qi '^api upgrade=websocket connection=upgrade xfh=crm\.test$'; then
  pass "crm.test/api/v1/ws with Upgrade: websocket → api with the upgrade headers"
else
  fail "crm.test/api/v1/ws with Upgrade: websocket → api with the upgrade headers" "got status '$STATUS', body '$BODY'"
fi

# A client-sent X-Forwarded-Host is overwritten with the requested host, so a CRM request can't pass as admin.
fetch proxy crm.test /api/v1/x -H 'X-Forwarded-Host: admin.test'
if [ "$STATUS" = 200 ] && printf '%s' "$BODY" | grep -q '^api .* xfh=crm\.test$'; then
  pass "crm.test/api/v1/x with X-Forwarded-Host: admin.test → api sees crm.test"
else
  fail "crm.test/api/v1/x with X-Forwarded-Host: admin.test → api sees crm.test" "got status '$STATUS', body '$BODY'"
fi

# ── Retryable 503 on the integrations hostname ───────────────────────────────
expect_unavailable int.test /fail502 "upstream answers 502"
fetch proxy int.test /notfound
if [ "$STATUS" = 404 ] && [ "$(printf '%s\n' "$BODY" | head -n1)" = "connector notfound" ]; then
  pass "int.test/notfound → 404 from the stub, unchanged"
else
  fail "int.test/notfound → 404 from the stub, unchanged" "got status '$STATUS', body '$BODY'"
fi

stub_down connector
expect_unavailable int.test /v1/players "connector stopped"
stub_down webhooks
expect_unavailable int.test /webhooks/mailgun/t "webhooks stopped"
expect_unavailable crm.test /webhooks/voiso/t "webhooks stopped, old URL"
stub_down api
fetch proxy crm.test /api/v1/x
if [ "$STATUS" = 502 ]; then
  pass "crm.test/api/v1/x with api stopped → 502 (only integrations traffic is rewritten)"
else
  fail "crm.test/api/v1/x with api stopped → 502 (only integrations traffic is rewritten)" "got status '$STATUS'"
fi

# Stubs back: the proxy reaches them again with no reload.
for name in connector webhooks api; do
  stub_up "$name"
done
expect_stub int.test /v1/players connector
expect_stub int.test /webhooks/mailgun/t webhooks
expect_stub crm.test /api/v1/x api

# ── Redirect from an old tenant hostname ─────────────────────────────────────
bash "$RENDER" --env-file="$FIXTURE" --output="$TMP/redirect.conf" --redirect-from=old.test >/dev/null
point_at_stubs "$TMP/redirect.conf" "$TMP/redirect-proxy.conf"
if start_proxy redirect "$TMP/redirect-proxy.conf"; then
  fetch redirect old.test '/players/7?x=1'
  location="$(header Location)"
  if [ "$STATUS" = 301 ] && [ "$location" = 'https://crm.test/players/7?x=1' ]; then
    pass "old.test/players/7?x=1 → 301 https://crm.test/players/7?x=1"
  else
    fail "old.test/players/7?x=1 → 301 https://crm.test/players/7?x=1" "got status '$STATUS', Location '$location'"
  fi
else
  fail "proxy starts with the --redirect-from config"
fi

echo
if [ "$FAILED" -gt 0 ]; then
  echo "$FAILED assertion(s) failed"
  exit 1
fi
echo "ALL PASS"
