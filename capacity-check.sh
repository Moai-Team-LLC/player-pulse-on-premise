#!/usr/bin/env bash
# Checks on a STAGING install whether the server is big enough for size S, M or L (docs/sizing.md): staff working,
# the Connector pushing and an import, all at once, against the Sample Casino tenant (player-pulse sample-data).
# Usage: ./capacity-check.sh --size S|M|L --base-url <URL> --logins-file <file> --connector-key-file <file>
#                            [--minutes 10] [--connector-url <URL>] [--host-header <domain>] [--yes]
#        ./capacity-check.sh --help
#
# A check:
#   1. checks the install, the sample data, the settings, the logins and the Connector key (sends no load, changes no
#      setting) and stops on the first problem
#   2. says what it will do and asks
#   3. runs k6 (the scripts in load/) in a container and reads CPU and memory of every container every 10 seconds
#   4. prints the report and saves it as capacity-report-<UTC time>.txt: numbers only, no address, email, key or id
# Exit code: 0 pass, 1 fail, 2 the check couldn't run or was stopped.
# Secrets stay in 0600 files in .capacity-check/, removed at the end: never in an argument, the output or the report.
set -Eeuo pipefail
umask 077
export LC_ALL=C

COMPOSE_FILE="docker-compose.on-premise.yml"
DEFAULT_REGISTRY="ghcr.io/moai-team-llc"
WORK_DIR=".capacity-check"
SAMPLE_EVERY_SECONDS=10
# the CRM's login token lives 15 minutes and k6 logs in once (load/common.js)
MAX_MINUTES=14
STARTING_WAIT_S=60
# what load/connector.js and load/import.js send
PUSH_EVERY_SECONDS=10
PUSH_PLAYERS=200
PUSH_TRANSACTIONS=500
IMPORT_ROWS=20000
REQUESTS="list card timeline transactions leads audit phone_lookup connector_players connector_transactions"

SIZE=""
STAFF=""
# the memory limit of the k6 container, by size (set in main): S 512, M 1024, L 2048 MB
K6_MEM_MB=""
MINUTES=10
BASE_URL=""
CONNECTOR_URL=""
HOST_HEADER=""
LOGINS_FILE=""
KEY_FILE=""
ASSUME_YES=false

PROJECT=""
OVERRIDE_ARGS=()
VERSION=""
K6_IMAGE=""
K6_NAME=""
# the absolute work directory, set once this run owns it
WORK=""
EVENTS_PID=""
# true from the moment k6 starts
LOAD_STARTED=false
K6_CODE=""
INTERRUPTED=false
TENANT_ID=""
PROJECT_ID=""
RUN_ID=""
SAMPLE_PLAYERS=""
HTTP_STATUS=""
HTTP_ERROR=""

usage() {
  echo "Checks on a staging install whether the server is big enough for a size."
  echo
  echo "Usage: ./capacity-check.sh --size S|M|L --base-url <URL> --logins-file <file> --connector-key-file <file> [options]"
  echo
  echo "  --size S|M|L                 50, 200 or 500 staff working at once"
  echo "  --base-url <URL>             the Sample Casino tenant's address, e.g. https://sample.crm.example.com"
  echo "  --logins-file <file>         one \"<email> <password>\" per line, the Admin first; mode 0600"
  echo "  --connector-key-file <file>  a Connector API key of the Sample Casino project; mode 0600"
  echo "  --minutes <n>                how long, 1 to ${MAX_MINUTES} (default 10)"
  echo "  --connector-url <URL>        the Connector API (default https://<INTEGRATIONS_DOMAIN> from .env)"
  echo "  --host-header <domain>       the tenant's domain, for a --base-url that skips the proxy"
  echo "                               (http://127.0.0.1:<API_PORT>)"
  echo "  --yes                        don't ask before the load starts"
  echo
  echo "Staging only: it needs a non-production licence and finished sample data (docs/sample-data.md)."
  echo "Exit code: 0 pass, 1 fail, 2 the check couldn't run or was stopped."
}

say() { printf '%s\n' "$@"; }
err() { printf '%s\n' "$@" >&2; }
die() {
  err "$@"
  exit 2
}
# A stop before any load.
refuse() { die "$@" "No load was sent and no setting was changed."; }
# A stop after the load began.
no_result() {
  die "There is no result. No setting was changed; the load may have added rows, to Sample Casino only." \
    "Run the same command again. The added rows go when you remove the sample data:" \
    "  $(compose_hint) run --rm tools ./player-pulse sample-data --remove"
}

# Prints KEY's value from .env, without a trailing comment or surrounding quotes. Never echoed for secrets.
env_value() {
  grep "^$1=" .env 2>/dev/null | tail -n1 | cut -d= -f2- | sed -e 's/[[:space:]]#.*//' -e 's/[[:space:]]*$//' -e 's/^"\(.*\)"$/\1/' -e "s/^'\(.*\)'$/\1/" || true
}

# Every compose call names the project and the install directory, like update.sh and restore.sh.
compose_cur() {
  docker compose -p "$PROJECT" --project-directory . --env-file .env -f "$COMPOSE_FILE" \
    ${OVERRIDE_ARGS[@]+"${OVERRIDE_ARGS[@]}"} "$@"
}

# The command a person types to reach this install's containers.
compose_hint() {
  local hint="docker compose -f ${COMPOSE_FILE}" f
  for f in ${OVERRIDE_ARGS[@]+"${OVERRIDE_ARGS[@]}"}; do
    [ "$f" = "-f" ] || hint="${hint} -f ${f}"
  done
  echo "$hint"
}

# Project name as compose derives it: COMPOSE_PROJECT_NAME from .env, or the directory name.
project_name() {
  local name
  name="$(env_value COMPOSE_PROJECT_NAME)"
  if [ -z "$name" ]; then
    name="$(basename "$PWD" | tr '[:upper:]' '[:lower:]' | tr -cd 'a-z0-9_-' | sed 's/^[^a-z0-9]*//')"
  fi
  echo "$name"
}

# The first number field $1 of the JSON $2.
json_number() { grep -oE "\"$1\": *[0-9]+" <<< "$2" | sed -n '1s/.*[^0-9]//p' || true; }
# The first text field $1 (letters and _ only) of the JSON $2.
json_word() { grep -oE "\"$1\": *\"[a-z_]+\"" <<< "$2" | sed -n '1s/.*"\([a-z_]*\)"$/\1/p' || true; }
# $1 as the inside of a JSON string.
json_escape() {
  local s="$1"
  s="${s//\\/\\\\}"
  s="${s//\"/\\\"}"
  printf '%s' "${s//$'\t'/\\t}"
}

# ── Stop and clean up ───────────────────────────────────────────────────────────────────────────────────────

# shellcheck disable=SC2329  # called by the trap
on_exit() {
  trap '' INT TERM HUP
  [ -z "$EVENTS_PID" ] || kill "$EVENTS_PID" 2> /dev/null || true
  [ -z "$K6_NAME" ] || docker rm -f "$K6_NAME" > /dev/null 2>&1 || true
  [ -z "$WORK" ] || rm -rf -- "$WORK"
}

# Before the load: stops. During it: run_load sees the flag, stops k6 and an incomplete report follows.
# shellcheck disable=SC2329  # called by the trap
on_signal() {
  INTERRUPTED=true
  if [ "$LOAD_STARTED" = false ]; then
    err ""
    refuse "Interrupted."
  fi
}

# The terminal is gone (a dropped SSH session): a write to it would fail and the ERR trap would end the script before the
# report. So nothing is written to it from here on; the report goes to its file, and docs/capacity-check.md says tmux.
# shellcheck disable=SC2329  # called by the trap
on_hangup() {
  exec > /dev/null 2>&1
  on_signal
}

# shellcheck disable=SC2329  # called by the trap
on_error() {
  [ "$BASH_SUBSHELL" -eq 0 ] || return 0
  trap - ERR
  err "" "Stopped on an unexpected error (capacity-check.sh line $1, see above)."
  if [ "$LOAD_STARTED" = true ]; then
    no_result
  fi
  refuse "Run the same command again."
}

# ── Checks before any load ──────────────────────────────────────────────────────────────────────────────────

# $1 = the option's name, $2 = its file
check_secret_file() {
  local mode
  [ -f "$2" ] && [ -r "$2" ] || refuse "Can't read the file given with $1. Check its path and owner."
  mode="$(stat -c %a -- "$2")"
  [ "$mode" = 600 ] || refuse "The file given with $1 has mode ${mode}: other users may read it. Run: chmod 600 <the file>"
  [ -s "$2" ] || refuse "The file given with $1 is empty."
}

# An address without a path, user or query. http:// only for the run without the proxy, on this server.
# $1 = the option's name, $2 = the value
check_url() {
  [[ "$2" =~ ^(https?)://([A-Za-z0-9.-]+)(:[0-9]+)?$ ]] || refuse "$1 must look like https://crm.example.com, without a path."
  if [ "${BASH_REMATCH[1]}" = http ] && [ "${BASH_REMATCH[2]}" != 127.0.0.1 ] && [ "${BASH_REMATCH[2]}" != localhost ]; then
    refuse "$1 uses http:// with another host: the passwords or the key would travel unencrypted." \
      "Use https://, or http://127.0.0.1:<port> for the run without the proxy."
  fi
}

check_install() {
  local override_file tool
  [ -f .env ] && [ -f "$COMPOSE_FILE" ] \
    || refuse "This isn't an install directory: .env or ${COMPOSE_FILE} is missing in ${PWD}."
  [ -f load/capacity.js ] && [ -f third-party.lock ] \
    || refuse "load/ or third-party.lock is missing next to this script: copy both from the release archive of your version."
  for tool in curl awk; do
    command -v "$tool" > /dev/null 2>&1 || refuse "${tool} isn't installed. Install it with your package manager."
  done
  docker info > /dev/null 2>&1 || refuse "Docker doesn't answer. Check it with: docker info (you may need sudo)."
  docker compose version > /dev/null 2>&1 || refuse "Docker Compose isn't available: install Docker with the compose plugin."
  PROJECT="$(project_name)"
  [ -n "$PROJECT" ] || refuse "Can't work out the compose project name: set COMPOSE_PROJECT_NAME in .env."
  override_file="$(find . -maxdepth 1 -name '*.override.yml' -print -quit)"
  [ -z "$override_file" ] || OVERRIDE_ARGS=(-f "$override_file")
}

# One check at a time, and a place for the secrets that a killed run leaves where the next one finds it.
take_work_dir() {
  K6_NAME="${PROJECT}-capacity-check"
  if ! mkdir "$WORK_DIR" 2> /dev/null; then
    local name="$K6_NAME"
    # not ours: on_exit must leave the other run's container alone
    K6_NAME=""
    refuse "${PWD}/${WORK_DIR} can't be created or already exists: another check is running, or one was killed." \
      "If none is running: docker rm -f ${name}; rm -rf ${WORK_DIR}"
  fi
  WORK="${PWD}/${WORK_DIR}"
  mkdir "${WORK}/secrets"
}

# Ids of the install's service containers, also the stopped ones, without `compose run` ones.
service_containers() {
  docker ps -a -q --no-trunc --filter "label=com.docker.compose.project=${PROJECT}" --filter "label=com.docker.compose.oneoff=False"
}

# "<id> <service>-<number> <restarts> <oom killed> <started at> <state> <health>" per container.
# .ID, not .Id: with .Id docker falls back to the raw JSON, where a container without a healthcheck fails the template.
container_states() {
  local ids
  ids="$(service_containers)"
  [ -n "$ids" ] || return 0
  # shellcheck disable=SC2086
  docker inspect -f '{{.ID}} {{index .Config.Labels "com.docker.compose.service"}}-{{index .Config.Labels "com.docker.compose.container-number"}} {{.RestartCount}} {{.State.OOMKilled}} {{.State.StartedAt}} {{.State.Status}} {{if .State.Health}}{{.State.Health.Status}}{{else}}-{{end}}' $ids 2> /dev/null || true
}

check_services() {
  local services service name state health bad seen lines waited=0 only_starting api image
  services="$(compose_cur config --services 2> /dev/null)" \
    || refuse "Docker Compose can't read this install. See why with: $(compose_hint) config -q"
  # right after `up -d api` the health state is `starting` for up to 40 s: wait up to 60 s while that is the only problem
  while true; do
    bad=()
    lines=()
    seen=" "
    only_starting=true
    while read -r _ name _ _ _ state health; do
      service="${name%-*}"
      case "$service" in migrate|migrations) continue ;; esac
      seen="${seen}${service} "
      if [ "$state" != running ] || { [ "$health" != healthy ] && [ "$health" != - ]; }; then
        bad+=("$service")
        lines+=("  - ${name}: ${state}$([ "$health" = - ] || echo ", ${health}")")
        { [ "$state" = running ] && [ "$health" = starting ]; } || only_starting=false
      fi
    done < <(container_states)
    for service in $services; do
      if [[ "$seen" != *" ${service} "* ]]; then
        bad+=("$service")
        lines+=("  - ${service}: not started")
        only_starting=false
      fi
    done
    [ ${#bad[@]} -gt 0 ] || break
    if [ "$only_starting" = true ] && [ "$waited" -lt "$STARTING_WAIT_S" ]; then
      [ "$waited" -gt 0 ] || say "Waiting up to ${STARTING_WAIT_S} s for ${bad[*]} to finish starting..."
      sleep 2
      waited=$((waited + 2))
      continue
    fi
    err "${lines[@]}"
    refuse "Not every service is healthy (above). Start them with: $(compose_hint) up -d" \
      "See what went wrong with: $(compose_hint) logs --tail 50 ${bad[0]}"
  done

  api="$(compose_cur ps -q api | sed -n 1p)"
  image="$(docker inspect -f '{{.Config.Image}}' "$api")"
  VERSION="${image##*:}"
  [[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+[0-9A-Za-z.-]*$ ]] || VERSION="unknown"
}

check_sample_data() {
  local json status hint
  hint="$(compose_hint) run --rm tools ./player-pulse sample-data"
  json="$(compose_cur run --rm --no-deps -T tools ./player-pulse sample-data --status --json < /dev/null 2> /dev/null)" \
    || refuse "Can't read the state of the sample data. See why with: ${hint} --status"
  status="$(json_word status "$json")"
  RUN_ID="$(json_number id "$json")"
  TENANT_ID="$(json_number tenant_id "$json")"
  PROJECT_ID="$(json_number project_id "$json")"
  SAMPLE_PLAYERS="$(json_number sample_players "$json")"
  case "$status" in
    done) ;;
    '') refuse "This install has no sample data, and the check runs only on it. Generate it first: docs/sample-data.md" ;;
    *) refuse "The sample data isn't finished (${status}). Watch it with: ${hint} --status" ;;
  esac
  if [ -z "$RUN_ID" ] || [ -z "$TENANT_ID" ] || [ -z "$PROJECT_ID" ] || [ "${SAMPLE_PLAYERS:-0}" -eq 0 ]; then
    refuse "The Sample Casino tenant is gone or empty. Generate the sample data again: docs/sample-data.md"
  fi
}

# E2E_BYPASS_TOKEN in .env, and the same one in every running api container.
check_settings() {
  local token running id
  if [ "$(env_value DEMO_MODE)" = true ]; then
    refuse "DEMO_MODE=true refuses uploads, so the import can't run. Set DEMO_MODE=false in .env, then run:" \
      "  $(compose_hint) up -d api connector worker"
  fi
  token="$(env_value E2E_BYPASS_TOKEN)"
  if [ -z "$token" ]; then
    # shellcheck disable=SC2016
    refuse "E2E_BYPASS_TOKEN isn't set, so the API's rate limits would stop the load. Set it for the time of the check:" \
      '  printf '\''\nE2E_BYPASS_TOKEN=%s\n'\'' "$(openssl rand -hex 32)" >> .env' \
      "  $(compose_hint) up -d api"
  fi
  [[ "$token" =~ ^[[:graph:]]+$ ]] || refuse "E2E_BYPASS_TOKEN in .env holds a space or a control character. Use: openssl rand -hex 32"
  for id in $(compose_cur ps -q api); do
    running="$(docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$id" | sed -n 's/^E2E_BYPASS_TOKEN=//p')"
    [ "$running" = "$token" ] || refuse "api runs without the E2E_BYPASS_TOKEN of .env. Restart it with:" "  $(compose_hint) up -d api"
  done
  printf '%s' "$token" > "${WORK}/secrets/bypass_token"
}

# http <GET|POST> <URL> <headers file>: the answer goes to resp.body and resp.headers, its status to HTTP_STATUS
# (000 = no answer, HTTP_ERROR says why; curl's own message would print the address). POST sends req.body.
http() {
  local rc=0 args=(-q -sS --noproxy '*' --connect-timeout 10 --max-time 30 -X "$1" -H "@$3")
  [ "$1" != POST ] || args+=(-H 'Content-Type: application/json' --data-binary "@${WORK}/req.body")
  : > "${WORK}/resp.body"
  : > "${WORK}/resp.headers"
  HTTP_STATUS="$(curl "${args[@]}" -D "${WORK}/resp.headers" -o "${WORK}/resp.body" -w '%{http_code}' "$2" 2> /dev/null)" || rc=$?
  case "$rc" in
    0) HTTP_ERROR="" ;;
    6) HTTP_ERROR="the name doesn't resolve" ;;
    7) HTTP_ERROR="the connection was refused" ;;
    28) HTTP_ERROR="no answer in time" ;;
    35 | 51 | 58 | 60) HTTP_ERROR="the TLS certificate isn't accepted" ;;
    *) HTTP_ERROR="curl error ${rc}" ;;
  esac
  [ "$rc" -eq 0 ] || HTTP_STATUS=000
}

# Logs every account in; the first one, the Admin, proves the tenant and the licence.
check_logins() {
  local line email password token total n=0 base="${WORK}/headers" admin="${WORK}/headers.admin" body
  tr -d '\r' < "$LOGINS_FILE" | grep -v '^[[:space:]]*$' > "${WORK}/secrets/logins" || refuse "The logins file holds no login."
  total="$(wc -l < "${WORK}/secrets/logins" | tr -d '[:space:]')"
  {
    [ -z "$HOST_HEADER" ] || printf 'Host: %s\n' "$HOST_HEADER"
    printf 'X-E2E-Bypass: %s\n' "$(env_value E2E_BYPASS_TOKEN)"
  } > "$base"

  while IFS= read -r line || [ -n "$line" ]; do
    n=$((n + 1))
    email="${line%% *}"
    password="${line#* }"
    if [ "$email" = "$line" ] || [[ "$email" != ?*@?* ]] || [ -z "$password" ]; then
      refuse "Login ${n} of ${total} in the logins file isn't \"<email> <password>\"."
    fi
    printf '{"email":"%s","password":"%s"}' "$(json_escape "$email")" "$(json_escape "$password")" > "${WORK}/req.body"
    http POST "${BASE_URL}/api/v1/auth/login" "$base"
    body="$(tr -d '\0' < "${WORK}/resp.body")"
    # 500: the code's email can't be sent, as on a staging without a mail server
    if grep -qE '"verification_required": *true' <<< "$body" \
      || { [ "$HTTP_STATUS" = 500 ] && [ "$(env_value LOGIN_VERIFICATION_ENABLED)" != false ]; }; then
      refuse "Login ${n} of ${total}: the CRM asks for the emailed code. For the time of the check, on staging only, set" \
        "LOGIN_VERIFICATION_ENABLED=false in .env, then run:" "  $(compose_hint) up -d api"
    fi
    case "$HTTP_STATUS" in
      200) ;;
      000) refuse "The CRM can't be reached at --base-url: ${HTTP_ERROR}. Check the address, its DNS record and the proxy." ;;
      401) refuse "Login ${n} of ${total} was refused: a wrong email or password, or the address belongs to another tenant." \
        "--base-url must be the Sample Casino tenant's domain. Check the line in the logins file and try it in the browser." ;;
      404) refuse "No tenant answers at this address. --base-url must be the Sample Casino tenant's domain (or pass it in --host-header)." ;;
      *) refuse "Login ${n} of ${total} answered ${HTTP_STATUS}. See why with: $(compose_hint) logs --tail 50 api" ;;
    esac
    token="$(tr -d '\r' < "${WORK}/resp.headers" | sed -n 's/^[Ss]et-[Cc]ookie: *access_token=\([^;]*\).*/\1/p' | sed -n 1p)"
    [ -n "$token" ] || refuse "Login ${n} of ${total} got no session. Is --base-url the CRM's address?"
    [ "$n" -eq 1 ] || continue
    { cat "$base"; printf 'Cookie: access_token=%s\n' "$token"; } > "$admin"
    check_tenant "$admin"
  done < "${WORK}/secrets/logins"
}

check_tenant() {
  local body
  http GET "${BASE_URL}/api/v1/users/me" "$1"
  body="$(tr -d '\0' < "${WORK}/resp.body")"
  [ "$HTTP_STATUS" = 200 ] || refuse "The first login's profile answered ${HTTP_STATUS}. See why with: $(compose_hint) logs --tail 50 api"
  [ "$(json_number tenant_id "$body")" = "$TENANT_ID" ] \
    || refuse "The address doesn't serve the Sample Casino tenant: the load must never reach another one." \
      "Pass that tenant's domain in --base-url (or --host-header) and its logins."
  [ "$(json_number role "$body")" = 4 ] \
    || refuse "The first login isn't an Admin, and the import needs one. Put the Sample Casino tenant's Admin on the first line."

  http GET "${BASE_URL}/api/v1/license/status" "$1"
  body="$(tr -d '\0' < "${WORK}/resp.body")"
  [ "$HTTP_STATUS" = 200 ] || refuse "The licence state answered ${HTTP_STATUS}. See why with: $(compose_hint) logs --tail 50 api"
  [ "$(json_word usage "$body")" = non_production ] \
    || refuse "This install doesn't run under a non-production licence. The check is for a staging install only."
}

# The CRM says whose key it is: the Admin, whose tenant check_tenant proved, lists the project's keys by their first 16
# characters. Then a read of a generated player shows that the key is live and --connector-url is the Connector API. The
# read alone proves no owner: sample data in another tenant can have a player with the same external id.
check_connector_key() {
  local key body prefix
  key="$(tr -d '[:space:]' < "$KEY_FILE")"
  [[ "$key" =~ ^[A-Za-z0-9_-]{17,}$ ]] || refuse "The Connector key file doesn't hold one key."

  http GET "${BASE_URL}/api/v1/projects/${PROJECT_ID}/connector-keys" "${WORK}/headers.admin"
  body="$(tr -d '\0' < "${WORK}/resp.body")"
  [ "$HTTP_STATUS" = 200 ] || refuse "The project's list of Connector keys answered ${HTTP_STATUS}. See why with: $(compose_hint) logs --tail 50 api"
  # compared inside bash: a grep argument would show a part of the key in ps
  prefix="\"key_prefix\": *\"${key:0:16}\""
  [[ "$body" =~ $prefix ]] \
    || refuse "The Connector key doesn't belong to the Sample Casino project: the pushes must never reach another tenant." \
      "Create a key in the CRM, in the integration settings of that project, and put it in the key file."

  printf '%s' "$key" > "${WORK}/secrets/connector_key"
  printf 'Authorization: Bearer %s\n' "$key" > "${WORK}/headers.connector"
  http GET "${CONNECTOR_URL}/v1/players/sample-${RUN_ID}-001" "${WORK}/headers.connector"
  case "$HTTP_STATUS" in
    200) ;;
    000) refuse "The Connector API can't be reached: ${HTTP_ERROR}. Check INTEGRATIONS_DOMAIN in .env, or pass --connector-url." ;;
    401) refuse "The Connector API refused the key: it's mistyped or revoked, or --connector-url is of another install." \
      "Create one in the CRM, in the integration settings of the Sample Casino project." ;;
    404) refuse "The Connector API doesn't know the sample players. Is --connector-url the Connector API of this install?" ;;
    *) refuse "The Connector API answered ${HTTP_STATUS}. See why with: $(compose_hint) logs --tail 50 connector" ;;
  esac
}

# The config digest of a local image. `docker image inspect` gives it as the ID only with Docker's classic image store;
# with the containerd store (the default of new installs) the ID is another digest. `docker save` names it in both.
image_config_id() {
  { docker save "$1" 2> /dev/null | tar -xOf - manifest.json 2> /dev/null || true; } \
    | sed -nE 's/.*"Config":"(blobs\/sha256\/)?([0-9a-f]{64})(\.json)?".*/sha256:\2/p'
}

# The image's tag and digest are the ones of third-party.lock. An image already on the server runs only when it is
# that one: it was pulled by the locked digest (its RepoDigests say so), or its config digest is the one load/k6.id names
# for linux/amd64 (a docker load keeps that one, not the locked digest). Any other image under the tag gets the logins, the
# Connector key and the bypass token, so it is replaced by a pull by digest or refused.
check_k6_image() {
  local tag digest repo registry want_id="" id
  registry="$(env_value REGISTRY)"
  repo="${registry:-$DEFAULT_REGISTRY}/third-party/k6"
  tag="$(awk '$1 == "k6" { print $3 }' third-party.lock)"
  digest="$(awk '$1 == "k6" { sub(/.*@/, "", $2); print $2 }' third-party.lock)"
  [ -n "$tag" ] && [ -n "$digest" ] || refuse "third-party.lock has no k6 line: copy the file again from the release archive."
  [ ! -f load/k6.id ] || want_id="$(awk '$1 ~ /^sha256:[0-9a-f]{64}$/ { print $1; exit }' load/k6.id)"
  [ -n "$want_id" ] || refuse "load/k6.id is missing or has no image ID: copy the folder load/ again from the release archive."
  K6_IMAGE="${repo}:${tag}"
  if id="$(docker image inspect -f '{{.Id}}' "$K6_IMAGE" 2> /dev/null)"; then
    if [ "$id" = "$want_id" ] \
      || docker image inspect -f '{{range .RepoDigests}}{{println .}}{{end}}' "$K6_IMAGE" 2> /dev/null | grep -q "@${digest}\$" \
      || [ "$(image_config_id "$K6_IMAGE")" = "$want_id" ]; then
      return 0
    fi
    say "The image ${K6_IMAGE} on this server isn't the one third-party.lock names: replacing it."
  else
    say "Downloading the load tool (k6 ${tag})..."
  fi
  if ! docker pull -q "${repo}@${digest}" > /dev/null 2>&1 || ! docker tag "${repo}@${digest}" "$K6_IMAGE"; then
    refuse "The image ${K6_IMAGE} (${digest}) can't be downloaded, or an image under that name isn't the one third-party.lock names. See why with: docker pull ${repo}@${digest}" \
      "Without internet here, run on a computer that has it (Docker 28 or newer):" \
      "  docker pull --platform linux/amd64 ${repo}@${digest} && docker tag ${repo}@${digest} ${K6_IMAGE} && docker save --platform linux/amd64 -o k6.tar ${K6_IMAGE}" \
      "then copy k6.tar to this server and run: docker load -i k6.tar"
  fi
}

# k6 runs on this server and is limited to K6_MEM_MB: refuse when less than that is free, or the host could kill a CRM
# container for k6's sake and the report would blame the container's own limit.
check_memory() {
  local available_kb
  [ -r /proc/meminfo ] || return 0
  available_kb="$(awk '$1 == "MemAvailable:" { print $2 }' /proc/meminfo)"
  [[ "$available_kb" =~ ^[0-9]+$ ]] || return 0
  if [ $((available_kb / 1024)) -lt "$K6_MEM_MB" ]; then
    refuse "Only $((available_kb / 1024)) MB of memory is free here, and the load tool of size ${SIZE} may take ${K6_MEM_MB} MB." \
      "A server that full could kill a CRM container, and the report would blame it. See what takes the memory with: free -m" \
      "Stop what you can, or run a smaller size, then run the same command again."
  fi
}

confirm() {
  local pushes=$((MINUTES * 60 / PUSH_EVERY_SECONDS)) answer
  say "" "The check will, for ${MINUTES} min, against the Sample Casino tenant only:" \
    "  - work as ${STAFF} staff at once (size ${SIZE})" \
    "  - push about $((pushes * PUSH_PLAYERS)) players and $((pushes * PUSH_TRANSACTIONS)) transactions through the Connector" \
    "  - import ${IMPORT_ROWS} players from a file" \
    "The CRM will be slow meanwhile. The new rows stay until you remove the sample data."
  [ "$ASSUME_YES" = false ] || return 0
  [ -t 0 ] || refuse "Not started: add --yes to run without the question."
  if ! read -r -p "Start? [y/N] " answer || ! [[ "$answer" =~ ^([yY]|[yY][eE][sS])$ ]]; then
    refuse "Not started."
  fi
}

# ── The run ─────────────────────────────────────────────────────────────────────────────────────────────────

# k6 in the background; "<sample> <container id> <cpu %> <memory> / <limit>" lines in samples meanwhile.
run_load() {
  local seconds=$((MINUTES * 60)) sample=0 begin next minute=0 wait_pid host_args=()
  [ -z "$HOST_HEADER" ] || host_args=(-e "HOST=${HOST_HEADER}")
  container_states > "${WORK}/before"
  : > "${WORK}/samples"
  # a container that restarts after running out of memory loses its OOMKilled flag: the events keep it
  docker events --filter event=oom --filter "label=com.docker.compose.project=${PROJECT}" --format '{{.Actor.ID}}' \
    > "${WORK}/oom" 2> /dev/null &
  EVENTS_PID=$!

  LOAD_STARTED=true
  # the host's network: 127.0.0.1 works in --base-url, and the CRM sees the address the logins were checked from.
  # NO_PROXY: a `proxies` section in ~/.docker/config.json would otherwise send the load through that proxy
  docker run -d --name "$K6_NAME" --network host --user "$(id -u):$(id -g)" --read-only --tmpfs /tmp \
    --memory "${K6_MEM_MB}m" --memory-swap "${K6_MEM_MB}m" \
    --cap-drop ALL --security-opt no-new-privileges:true --log-driver json-file \
    -v "${PWD}/load:/load:ro" -v "${WORK}/secrets:/secrets:ro" \
    -e "NO_PROXY=*" -e "no_proxy=*" \
    -e "BASE_URL=${BASE_URL}" -e "CONNECTOR_URL=${CONNECTOR_URL}" -e "PROJECT=${PROJECT_ID}" \
    -e "STAFF=${STAFF}" -e "DURATION_S=${seconds}" ${host_args[@]+"${host_args[@]}"} \
    "$K6_IMAGE" run --quiet --no-usage-report /load/capacity.js > /dev/null \
    || { LOAD_STARTED=false; refuse "Docker couldn't start the load tool (above)."; }

  say "" "Running for ${MINUTES} min. Ctrl+C stops it."
  begin=$SECONDS
  next=$SECONDS
  while [ "$INTERRUPTED" = false ] && [ "$(docker inspect -f '{{.State.Running}}' "$K6_NAME" 2> /dev/null || true)" = true ]; do
    sample=$((sample + 1))
    { docker stats --no-stream --no-trunc --format '{{.ID}} {{.CPUPerc}} {{.MemUsage}}' 2> /dev/null || true; } \
      | sed "s/^/${sample} /" >> "${WORK}/samples"
    if [ $(((SECONDS - begin) / 60)) -gt "$minute" ] && [ "$minute" -lt $((MINUTES - 1)) ]; then
      minute=$(((SECONDS - begin) / 60))
      say "  ${minute} of ${MINUTES} min"
    fi
    next=$((next + SAMPLE_EVERY_SECONDS))
    while [ "$INTERRUPTED" = false ] && [ "$SECONDS" -lt "$next" ]; do
      # in the background, so a signal doesn't wait for it
      sleep 1 &
      wait_pid=$!
      wait "$wait_pid" || true
    done
  done

  if [ "$INTERRUPTED" = true ]; then
    say "" "Stopping the load..."
    docker stop -t 30 "$K6_NAME" > /dev/null 2>&1 || true
  fi
  K6_CODE="$(docker inspect -f '{{.State.ExitCode}}' "$K6_NAME" 2> /dev/null || echo unknown)"
  docker logs "$K6_NAME" > "${WORK}/k6.out" 2> "${WORK}/k6.err" || true
  container_states > "${WORK}/after"
  kill "$EVENTS_PID" 2> /dev/null || true
  EVENTS_PID=""
}

# k6's own reason, without the addresses its log holds. $1 = only the lines that start with it (load/import.js: "import: ")
k6_reason() {
  local text secret
  # without the script's own stack trace, which follows a literal \n
  text="$(sed -n 's/.*level=error msg="//p' "${WORK}/k6.err" | sed -e 's/\\n.*//' -e 's/" *[a-z]*=.*//' -e 's/"$//' \
    | { grep -F -- "${1:-}" || true; } | tail -n 3)"
  for secret in "$BASE_URL" "$CONNECTOR_URL" "${BASE_URL#*://}" "${CONNECTOR_URL#*://}" "${HOST_HEADER:-$BASE_URL}"; do
    text="${text//"$secret"/<address>}"
  done
  [ -n "$text" ] || text="(k6 gave no reason)"
  printf '%s\n' "$text"
}

# Stops when k6 ended in a way that gives no result (load/capacity.js names the codes).
check_k6_code() {
  [ "$INTERRUPTED" = false ] || return 0
  case "$K6_CODE" in
    0 | 99)
      if ! grep -q '^failed_result ' "${WORK}/k6.out"; then
        err "The load tool printed no numbers."
        no_result
      fi
      ;;
    # setupTimeout in load/common.js: setup only logs in and reads
    100)
      refuse "The logins took more than 3 minutes, so the load didn't start. See why with:" \
        "  $(compose_hint) logs --tail 50 api" \
        "Check that the server isn't busy with something else (top), then run the same command again."
      ;;
    107)
      err "The load tool stopped while logging in:"
      k6_reason >&2
      refuse "Every login must work in the browser and see the players of the Sample Casino project." \
        "A status or an answer of 0 means the container can't connect: behind a private certificate use" \
        "--base-url http://127.0.0.1:<API_PORT>, --host-header <the tenant's domain> and --connector-url http://127.0.0.1:<CONNECTOR_PORT>."
      ;;
    *)
      err "The load tool stopped with exit code ${K6_CODE}:"
      k6_reason >&2
      [ "$K6_CODE" != 137 ] || err "It was killed: it took more than its ${K6_MEM_MB} MB, or the server is out of memory. Check with: free -m"
      no_result
      ;;
  esac
}

# ── The report ──────────────────────────────────────────────────────────────────────────────────────────────

# "<name> <restarts> <killed for memory: yes|no>" per container that didn't live through the run. A restart shows in
# RestartCount, a container started by hand or made again only in its start time or its id.
list_restarts() {
  awk -v oom_file="${WORK}/oom" -v after_file="${WORK}/after" '
    BEGIN {
      while ((getline line < oom_file) > 0) oom[line] = 1
      while ((getline line < after_file) > 0) {
        split(line, f, " ")
        restarts[f[1]] = f[3]; killed[f[1]] = f[4]; started[f[1]] = f[5]; state[f[1]] = f[6]
      }
    }
    {
      memory = ($1 in oom) || (killed[$1] == "true" && $4 != "true")
      n = restarts[$1] - $3
      changed = !($1 in state) || state[$1] != "running" || started[$1] != $5
      if (n < 1 && changed) n = 1
      if (n > 0 || memory) print $2, (n > 0 ? n : 0), (memory ? "yes" : "no")
    }' "${WORK}/before"
}

# "<name> <peak CPU %> <peak memory MB> <limit MB>" per container of the install and k6, then "total <peak CPU % of all>".
list_peaks() {
  awk -v k6="$1" '
    function mb(s,  n) {
      n = s + 0
      if (s ~ /[Gg]i?B$/) return n * 1024
      if (s ~ /[Mm]i?B$/) return n
      if (s ~ /[Kk]i?B$/) return n / 1024
      return n / 1048576
    }
    FNR == NR { name[$1] = $2; order[++count] = $1; next }
    {
      cpu = $3 + 0
      total[$1] += cpu
      if (cpu > peak[$2]) peak[$2] = cpu
      if (mb($4) > memory[$2]) memory[$2] = mb($4)
      if (mb($6) > 0) limit[$2] = mb($6)
    }
    END {
      name[k6] = "k6"; order[++count] = k6
      for (i = 1; i <= count; i++) {
        id = order[i]
        printf "%s %.0f %.0f %.0f\n", name[id], peak[id], memory[id], limit[id]
      }
      for (s in total) if (total[s] > all) all = total[s]
      printf "total %.0f\n", all
    }' "${WORK}/before" "${WORK}/samples"
}

# The report holds no name of the client's: a container of a service that isn't in the bundle's compose file (one the
# override adds) is "other-1", "other-2"... in peaks and restarts. ${WORK}/names holds "<real name> <name shown>" for the screen.
hide_other_services() {
  local file
  docker compose -p "$PROJECT" --project-directory . --env-file .env -f "$COMPOSE_FILE" --profile '*' config --services \
    > "${WORK}/bundle" 2> /dev/null || true
  # an empty first file would make awk read peaks as the list
  [ -s "${WORK}/bundle" ] || echo - > "${WORK}/bundle"
  awk 'NR == FNR { known[$1] = 1; next }
    { service = $1; sub(/-[0-9]+$/, "", service)
      if ($1 == "total" || $1 == "k6" || service in known) print $1, $1; else print $1, "other-" ++k }' "${WORK}/bundle" "${WORK}/peaks" > "${WORK}/names"
  for file in peaks restarts; do
    awk 'NR == FNR { shown[$1] = $2; next } { if ($1 in shown) $1 = shown[$1]; print }' "${WORK}/names" "${WORK}/${file}" > "${WORK}/${file}.shown"
    mv "${WORK}/${file}.shown" "${WORK}/${file}"
  done
}

# Prints the command that reads the logs of what advice() named, with the real service names. For the screen only.
print_logs_command() {
  local word real services="" words=()
  [ -s "${WORK}/logs_for" ] || return 0
  read -ra words < "${WORK}/logs_for"
  for word in "${words[@]}"; do
    real="$(awk -v w="$word" '$2 == w { print $1; exit }' "${WORK}/names")"
    [ -z "$real" ] || word="${real%-*}"
    services="${services} ${word}"
  done
  say "" "To find out why, read the logs: $(compose_hint) logs --tail 200${services}"
}

# What to raise first, the surest sign first. $1 = import state, $2 = CPUs, $3 = bundled | external
# The names of what to look into go to ${WORK}/logs_for: the report has no command, the screen has it.
advice() {
  local state="$1" cpus="$2" database="$3" name full busiest total slow
  : > "${WORK}/logs_for"
  name="$(awk '$3 == "yes" { print $1; exit }' "${WORK}/restarts")"
  if [ -n "$name" ]; then
    name="${name%-*}"
    if [ "$name" = other ]; then
      echo "raise first: the memory limit of ${name}, it ran out"
    else
      echo "raise first: the memory limit of ${name} ($(tr '[:lower:]' '[:upper:]' <<< "$name")_MEM_LIMIT in .env), it ran out"
    fi
    return
  fi
  name="$(awk 'NR == 1 { print $1 }' "${WORK}/restarts")"
  if [ -n "$name" ]; then
    echo "$name" > "${WORK}/logs_for"
    echo "raise nothing yet: ${name} restarted, find out why first (read its logs, the command is on the screen)"
    return
  fi
  # only the services that serve the load: a nearly full Grafana or backup container isn't why a run was slow
  full="$(awk '$4 > 0 && $3 >= 0.9 * $4 { sub(/-[0-9]+$/, "", $1); if ($1 ~ /^(api|connector|worker|import|postgres|valkey)$/) { print $1; exit } }' "${WORK}/peaks")"
  if [ -n "$full" ]; then
    echo "raise first: the memory limit of ${full} ($(tr '[:lower:]' '[:upper:]' <<< "$full")_MEM_LIMIT in .env), it was nearly full"
    return
  fi
  total="$(awk '$1 == "total" { print $2 }' "${WORK}/peaks")"
  busiest="$(awk '$1 != "total" && $2 > max { max = $2; name = $1 } END { print name }' "${WORK}/peaks")"
  if [ "$total" -ge $((cpus * 85)) ]; then
    if [ "$busiest" = k6 ]; then
      echo "raise first: the server's CPUs (${cpus} now), they were full; k6, the load tool itself, used the most: that share is the test, not the CRM"
    else
      echo "raise first: the server's CPUs (${cpus} now), they were full; ${busiest} used the most"
    fi
    return
  fi
  slow="$(awk '$1 ~ /_p95_ms$/ { n = $1; sub(/_p95_ms$/, "", n); p95[n] = $2 }
    $1 ~ /_limit_ms$/ { n = $1; sub(/_limit_ms$/, "", n); if (p95[n] + 0 > $2 + 0) print n }' "${WORK}/k6.out")"
  if [ -n "$slow" ] && [ "$database" = external ]; then
    echo "raise first: the database server, the CPUs here weren't full (check its CPU and disk in your provider's console)"
  elif [ -n "$slow" ]; then
    echo "raise first: the database, the CPUs weren't full (a faster disk, or an external database)"
  elif [ "$state" != finished ] && [ "$state" != running ]; then
    echo "import api" > "${WORK}/logs_for"
    echo "raise nothing yet: the import failed, find out why first (read the logs of import and api, the command is on the screen)"
  else
    echo "api connector" > "${WORK}/logs_for"
    echo "raise nothing yet: the answers were fast but some failed, find out why first (read the logs of api and connector, the command is on the screen)"
  fi
}

# Prints the report; its last line is the RESULT. Numbers only: no address, email, key, project or player name or id.
write_report() {
  local cpus memory database=external rows="" name value n killed cpu used limit pass=true state request
  declare -A k6=()
  while read -r name value; do
    [ -z "$name" ] || k6["$name"]="$value"
  done < "${WORK}/k6.out"
  read -r cpus memory <<< "$(docker info -f '{{.NCPU}} {{.MemTotal}}')"
  if [ -z "$(env_value DB_HOST)" ]; then
    database=bundled
    # the planner's estimate: counting millions of rows would take minutes
    rows="$(compose_cur exec -T postgres psql -X -At -U "$(env_value DB_USER)" -d "$(env_value DB_NAME)" \
      -c "select sum(greatest(reltuples, 0))::bigint from pg_class where relkind = 'r'" < /dev/null 2> /dev/null | tr -d '[:space:]' || true)"
  fi

  say "Player Pulse capacity check" ""
  printf '%-22s %s\n' "Version" "$VERSION" "Size" "${SIZE} (${STAFF} staff)" "Minutes" "$MINUTES" "Finished (UTC)" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    "CPUs" "$cpus" "Memory, MB" "$((memory / 1048576))" "Database" "$database" \
    "Rows in the database" "${rows:+about }${rows:-not read}" "Sample players before" "$SAMPLE_PLAYERS"

  say ""
  printf '%-24s %9s %9s %9s  %s\n' Request "p95, ms" "limit, ms" "failed, %" result
  for request in $REQUESTS; do
    printf '%-24s %9s %9s %9s  %s\n' "$request" "${k6[${request}_p95_ms]:--}" "${k6[${request}_limit_ms]:--}" \
      "${k6[${request}_failed_percent]:--}" "${k6[${request}_result]:--}"
    [ "${k6[${request}_result]:-OK}" = OK ] || pass=false
  done
  printf '%-24s %9s %9s %9s  %s\n' "all requests" - - "${k6[failed_percent]:--}" "${k6[failed_result]:--}"
  say "(failed requests must stay under ${k6[failed_limit_percent]:-1}%, of each request and of all)"
  [ "${k6[failed_result]:-FAIL}" = OK ] || pass=false
  # the limits and this table must agree
  [ "$K6_CODE" = 0 ] || pass=false

  state="${k6[import_state]:-not_started}"
  say ""
  case "$state" in
    finished) say "Import of ${k6[import_rows]} rows: finished in ${k6[import_seconds]} s" ;;
    running) say "Import of ${k6[import_rows]} rows: still running at the end (no limit, not a failure)" ;;
    *)
      say "Import: ${state/_/ }  FAIL"
      # load/import.js: "import: the upload answered 413", a step and a number only
      [ "$state" != failed ] || say "  $(k6_reason 'import: ')"
      pass=false
      ;;
  esac

  say ""
  printf '%-24s %14s %16s %16s\n' Container "peak CPU, %" "peak memory, MB" "memory limit, MB"
  while read -r name cpu used limit; do
    [ "$name" = total ] || printf '%-24s %14s %16s %16s\n' "$name" "$cpu" "$used" "$limit"
  done < "${WORK}/peaks"
  say "(100% is one CPU; k6 is the load itself; all containers together: $(awk '$1 == "total" { print $2 }' "${WORK}/peaks")% of $((cpus * 100))%)"

  say ""
  if [ -s "${WORK}/restarts" ]; then
    pass=false
    while read -r name n killed; do
      [ "$n" -eq 0 ] || say "Restarts: ${name}, ${n}  FAIL"
      [ "$killed" = no ] || say "Ran out of memory: ${name}  FAIL"
    done < "${WORK}/restarts"
  else
    say "Restarts: none"
  fi

  say ""
  if [ "$INTERRUPTED" = true ]; then
    say "RESULT: INCOMPLETE, stopped before the end: the numbers above prove nothing"
  elif [ "$pass" = true ]; then
    say "RESULT: PASS"
  else
    say "RESULT: FAIL, $(advice "$state" "$cpus" "$database")"
  fi
}

print_cleanup() {
  say "" "When you are done with the checks:" \
    "  1. empty the test setting and restart api:" \
    "       sed -i 's/^E2E_BYPASS_TOKEN=.*/E2E_BYPASS_TOKEN=/' .env" \
    "       $(compose_hint) up -d api" \
    "     (if you set LOGIN_VERIFICATION_ENABLED=false for the check, set it back to true before the restart)" \
    "  2. delete the logins file and the Connector key file, and revoke the Connector key in the integration settings of" \
    "     the Sample Casino project (the key stays valid after the file is gone)" \
    "  3. remove the sample data and the rows this check added, when you don't need them any more:" \
    "       $(compose_hint) run --rm tools ./player-pulse sample-data --remove"
}

main() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --help|-h) usage; exit 0 ;;
      --yes) ASSUME_YES=true ;;
      --size|--minutes|--base-url|--connector-url|--host-header|--logins-file|--connector-key-file)
        [ $# -ge 2 ] && [ -n "$2" ] || refuse "$1 needs a value. See ./capacity-check.sh --help"
        case "$1" in
          --size) SIZE="$2" ;;
          --minutes) MINUTES="$2" ;;
          --base-url) BASE_URL="${2%/}" ;;
          --connector-url) CONNECTOR_URL="${2%/}" ;;
          --host-header) HOST_HEADER="$2" ;;
          --logins-file) LOGINS_FILE="$2" ;;
          --connector-key-file) KEY_FILE="$2" ;;
        esac
        shift
        ;;
      # only the flag's name: the value may be something that must not be printed
      -*) refuse "Unknown option: ${1%%=*}. See ./capacity-check.sh --help" ;;
      *) refuse "Unexpected argument (not an option). See ./capacity-check.sh --help" ;;
    esac
    shift
  done
  if [ -z "$SIZE" ] || [ -z "$BASE_URL" ] || [ -z "$LOGINS_FILE" ] || [ -z "$KEY_FILE" ]; then
    usage >&2
    refuse "" "--size, --base-url, --logins-file and --connector-key-file are needed."
  fi
  case "$SIZE" in
    S) STAFF=50 K6_MEM_MB=512 ;;
    M) STAFF=200 K6_MEM_MB=1024 ;;
    L) STAFF=500 K6_MEM_MB=2048 ;;
    *) refuse "--size must be S, M or L." ;;
  esac
  if ! [[ "$MINUTES" =~ ^[1-9][0-9]?$ ]] || [ "$MINUTES" -gt "$MAX_MINUTES" ]; then
    refuse "--minutes must be 1 to ${MAX_MINUTES}: a login lives 15 minutes."
  fi
  check_url --base-url "$BASE_URL"
  [ -z "$HOST_HEADER" ] || [[ "$HOST_HEADER" =~ ^[A-Za-z0-9.-]+(:[0-9]+)?$ ]] || refuse "--host-header must be a domain like sample.crm.example.com."
  # relative to where the command was typed, before the cd below
  [[ "$LOGINS_FILE" = /* ]] || LOGINS_FILE="${PWD}/${LOGINS_FILE}"
  [[ "$KEY_FILE" = /* ]] || KEY_FILE="${PWD}/${KEY_FILE}"
  check_secret_file --logins-file "$LOGINS_FILE"
  check_secret_file --connector-key-file "$KEY_FILE"

  cd "$(dirname "${BASH_SOURCE[0]}")" || exit 2
  trap on_exit EXIT
  trap on_signal INT TERM
  trap on_hangup HUP
  trap 'on_error "$LINENO"' ERR

  say "Checking the install, the sample data, the logins and the Connector key..."
  check_install
  if [ -z "$CONNECTOR_URL" ]; then
    CONNECTOR_URL="$(env_value INTEGRATIONS_DOMAIN)"
    [ -n "$CONNECTOR_URL" ] || refuse "INTEGRATIONS_DOMAIN isn't set in .env: pass the Connector API's address in --connector-url."
    CONNECTOR_URL="https://${CONNECTOR_URL}"
  fi
  check_url --connector-url "$CONNECTOR_URL"
  take_work_dir
  check_services
  check_sample_data
  check_settings
  check_logins
  check_connector_key
  check_k6_image
  check_memory
  confirm

  local report
  run_load
  check_k6_code
  list_restarts > "${WORK}/restarts"
  list_peaks "$(docker inspect -f '{{.ID}}' "$K6_NAME")" > "${WORK}/peaks"
  hide_other_services
  report="capacity-report-$(date -u +%Y%m%dT%H%M%SZ).txt"
  write_report > "$report"
  say ""
  cat "$report"
  print_logs_command
  say "" "Saved as ${PWD}/${report}. It holds numbers only: you can send it to us."
  if [ "$INTERRUPTED" = true ]; then
    say "The report is incomplete: the check was stopped. An import that was running goes on in the background."
  fi
  print_cleanup
  case "$(tail -n 1 "$report")" in
    "RESULT: PASS") exit 0 ;;
    "RESULT: FAIL"*) exit 1 ;;
    *) exit 2 ;;
  esac
}

main "$@"
