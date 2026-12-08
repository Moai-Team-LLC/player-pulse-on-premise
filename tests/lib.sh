# shellcheck shell=bash
# shellcheck disable=SC2034  # sourced: the scenarios use these names
# Helpers for the bundle test harness, sourced by run.sh, build-images.sh and every scenario.
# Test-only: nothing here ships in the release archive (release/package.sh leaves tests/ out).
#
# Every scenario works in its own directory under $PP_TEST_WORK, in its own compose project
# (pp-test-<scenario>-<pid>), and removes its containers, volumes, networks and directory on exit,
# pass or fail. Containers the harness starts itself (RustFS, the external Postgres, curl) carry the
# label pp-test.project=<project>; compose's own carry com.docker.compose.project=<project>.

# ── Pinned test-only images (never shipped) ──────────────────────────────────
RUSTFS_IMAGE="rustfs/rustfs:1.0.7"
CURL_IMAGE="curlimages/curl:8.23.0"
# the 1.7.0 bundle's upstream images (its compose names them), pulled for the 1.7.0 fixture install
LEGACY_UPSTREAM_IMAGES=("postgres:18-alpine" "redis:8-alpine")
# the public frontends the test images are made from (index §5: frontends use the public 1.6.0 images)
FRONTEND_SOURCE_IMAGE="ghcr.io/moai-team-llc/player-pulse-frontend-on-premise:1.6.0"
SUPERADMIN_SOURCE_IMAGE="ghcr.io/moai-team-llc/player-pulse-super-admin-on-premise:1.3.0"

# ── Names and versions ───────────────────────────────────────────────────────
IMAGE_PREFIX="ghcr.io/moai-team-llc"
BACKEND_REPO="${IMAGE_PREFIX}/player-pulse-backend-on-premise"
FRONTEND_REPO="${IMAGE_PREFIX}/player-pulse-frontend-on-premise"
SUPERADMIN_REPO="${IMAGE_PREFIX}/player-pulse-super-admin-on-premise"
TEST_VERSION="1.8.0-test"
LEGACY_VERSION="1.7.0"
# the backend tag the 1.7.0 compose runs; the harness builds it from the 1.6.0 release branch
LEGACY_BACKEND_TAG="1.6.0"
HARNESS_LABEL="pp-test.harness=1"
# update.sh's line for stopping app roles ("Stopping api worker ... for the database update...", "Stopping api..."),
# not the nightly backup's ("Stopping the nightly backup (backup backup_upload) ..."), which a live update prints too
ROLE_STOP_LINE='^Stopping [^(]*$'

# Hostnames (index §5 / spec 07 §3.3) and the ports every scenario uses (one scenario runs at a time).
CRM_HOST="crm.test"
INT_HOST="int.test"
ADMIN_HOST="admin.test"
SUPER_ADMIN_EMAIL="admin@crm.test"
API_PORT=18000
CONNECTOR_PORT=18001
WEBHOOKS_PORT=18002
FRONTEND_PORT=13000
SUPERADMIN_PORT=13001
GRAFANA_PORT=13002
# the 1.7.0 fixture's adapter ports: WEBHOOKS_PORT must take ADAPTER_MAILGUN_PORT's value on the update
LEGACY_MAILGUN_PORT=18012
LEGACY_VOISO_PORT=18003
LEGACY_SMS_RETAIL_PORT=18004
LEGACY_INTERCOM_PORT=18005
S3_PORT=19000
EXT_PG_PORT=15432
S3_REGION="us-east-1"
S3_ACCESS_KEY="pptestaccess"
APP_ROLES=(api connector webhooks worker import whatsapp)

HARNESS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "${HARNESS_DIR}/.." && pwd)"
BUILD_DIR="${PP_TEST_WORK:-}/build"
BUNDLE_DIR="${PP_TEST_WORK:-}/bundles"

# ── Output and assertions ────────────────────────────────────────────────────
say() { printf '  %s\n' "$*"; }
step() { printf '\n== %s\n' "$*"; }

# Stops the scenario: prints what failed, and the last lines of a log file when one is given.
fail() {
  local msg="$1" log="${2:-}"
  printf '\nFAIL: %s\n' "$msg" >&2
  if [ -n "$log" ] && [ -s "$log" ]; then
    echo "--- error lines of ${log}:" >&2
    grep -nE 'unhealthy|[Ee]rror|exited|[Nn]ot healthy|failed|refused' "$log" | tail -n 25 >&2 || true
    echo "--- last lines of ${log} (compose progress lines left out):" >&2
    grep -vE '^ *Container .* (Waiting|Healthy|Starting|Started|Running|Stopping|Stopped|Created|Creating|Recreate|Recreated|Removing|Removed) *$' "$log" | tail -n 60 >&2 || true
    echo "---" >&2
  fi
  exit 1
}

# check <description> <command...>: runs the command; on failure prints its output and stops the scenario.
check() {
  local desc="$1" out
  shift
  out="$(mktemp "${PP_TEST_WORK}/check.XXXXXX")"
  if "$@" >"$out" 2>&1; then
    say "ok  ${desc}"
    rm -f "$out"
    return 0
  fi
  fail "${desc} (command: $*)" "$out"
}

# check_eq <description> <actual> <expected>
check_eq() {
  if [ "$2" = "$3" ]; then
    say "ok  $1"
  else
    fail "$1: expected '$3', got '$2'"
  fi
}

# run_logged <log> <command...>: runs a command with its output in a log; returns its exit code.
run_logged() {
  local log="$1"
  shift
  "$@" >"$log" 2>&1
}

# The value of KEY $1 in env file $2, like install.sh reads it (no inline comment, no quotes).
env_value() {
  [ -f "$2" ] || return 0
  grep "^$1=" "$2" | tail -n1 | cut -d= -f2- | sed -e 's/[[:space:]]#.*//' -e 's/[[:space:]]*$//' \
    -e 's/^"\(.*\)"$/\1/' -e "s/^'\(.*\)'$/\1/" || true
}

# Field $2 of an .update_log line $1 (key=value pairs).
log_field() {
  sed -nE "s/.* $2=([^ ]*).*/\1/p" <<<" $1"
}

# The keys of an .update_log line $1, in order, space-separated (its shape, without the values).
log_keys() {
  tr ' ' '\n' <<<"$1" | sed -nE 's/^([a-z_]+)=.*/\1/p' | paste -sd' ' -
}

# assert_before <log> <first> <second>: the first line matching <first> (grep basic regex) comes before the first
# line matching <second> in <log>; both must be there.
assert_before() {
  local log="$1" a b
  a="$(grep -n -m1 -e "$2" "$log" | cut -d: -f1 || true)"
  b="$(grep -n -m1 -e "$3" "$log" | cut -d: -f1 || true)"
  [ -n "$a" ] && [ -n "$b" ] && [ "$a" -lt "$b" ] \
    || fail "in ${log}, '$2' (line ${a:-missing}) doesn't come before '$3' (line ${b:-missing})" "$log"
  say "ok  '$2' comes before '$3'"
}

# The lines of <log> from the first match of <start> to the next match of <end> (sed address regexes).
log_section() {
  sed -n "/$2/,/$3/p" "$1"
}

need_tools() {
  local t missing=()
  for t in "$@"; do
    command -v "$t" >/dev/null 2>&1 || missing+=("$t")
  done
  [ "${#missing[@]}" -eq 0 ] || fail "missing tools on this host: ${missing[*]} (tests/in-dind.sh brings them)"
}

# ── Secrets of this run ──────────────────────────────────────────────────────
# The throwaway licence, the S3 secret and the external DB password live in $BUILD_DIR/secrets.env
# (0600), made by build-images.sh. They are never printed; scripts get them through install.sh --secrets-file or .env, never argv.
load_secrets() {
  [ -f "${BUILD_DIR}/secrets.env" ] || fail "${BUILD_DIR}/secrets.env is missing: run tests/build-images.sh first"
  LICENSE_KEY="$(env_value LICENSE_KEY "${BUILD_DIR}/secrets.env")"
  S3_SECRET_KEY="$(env_value S3_SECRET_KEY "${BUILD_DIR}/secrets.env")"
  EXT_PG_PASSWORD="$(env_value EXT_PG_PASSWORD "${BUILD_DIR}/secrets.env")"
  [ -n "$LICENSE_KEY" ] && [ -n "$S3_SECRET_KEY" ] && [ -n "$EXT_PG_PASSWORD" ] || fail "${BUILD_DIR}/secrets.env is incomplete"
  MIGRATION_TOP="$(env_value MIGRATION_TOP "${BUILD_DIR}/facts.env")"
  STOP_FROM="$(env_value STOP_FROM "${BUILD_DIR}/facts.env")"
  [ -n "$MIGRATION_TOP" ] && [ -n "$STOP_FROM" ] || fail "${BUILD_DIR}/facts.env is incomplete"
}

# The address of this Docker host that containers on any compose network reach: the default bridge's
# gateway. Test containers started with --network host (RustFS, the external Postgres) listen on it.
host_gateway() {
  docker network inspect bridge -f '{{range .IPAM.Config}}{{.Gateway}}{{end}}' | head -n1
}

# ── Scenario lifecycle ───────────────────────────────────────────────────────
PROJECTS=()

# Removes everything of compose project $1: containers, volumes, networks (both labels), and its directory.
cleanup_project() {
  local p="$1" ids
  ids="$(docker ps -aq --filter "label=com.docker.compose.project=${p}"; docker ps -aq --filter "label=pp-test.project=${p}")"
  # shellcheck disable=SC2086
  [ -z "$ids" ] || docker rm -f -v $ids >/dev/null 2>&1 || true
  ids="$(docker volume ls -q --filter "label=com.docker.compose.project=${p}"; docker volume ls -q --filter "label=pp-test.project=${p}")"
  # shellcheck disable=SC2086
  [ -z "$ids" ] || docker volume rm -f $ids >/dev/null 2>&1 || true
  ids="$(docker network ls -q --filter "label=com.docker.compose.project=${p}"; docker network ls -q --filter "label=pp-test.project=${p}")"
  # shellcheck disable=SC2086
  [ -z "$ids" ] || docker network rm $ids >/dev/null 2>&1 || true
  [ -z "${PP_TEST_WORK:-}" ] || rm -rf "${PP_TEST_WORK:?}/${p}"
}

cleanup_all_projects() {
  local rc=$? p
  for p in ${PROJECTS[@]+"${PROJECTS[@]}"}; do
    [ "$rc" = 0 ] || dump_unhealthy "$p"
    cleanup_project "$p"
  done
}

# On a failed scenario: the last log lines of every container of project $1 that isn't running healthy.
dump_unhealthy() {
  local id state
  for id in $(docker ps -aq --filter "label=com.docker.compose.project=$1"); do
    state="$(docker inspect -f '{{index .Config.Labels "com.docker.compose.service"}} {{.State.Status}} {{if .State.Health}}{{.State.Health.Status}}{{else}}-{{end}} {{.State.ExitCode}}' "$id" 2>/dev/null || true)"
    case "$state" in
      *" running healthy "* | *" running - "* | *" exited "*" 0") continue ;;
    esac
    echo "--- $1 ${state}: error lines, then the last log lines" >&2
    docker logs --tail 300 "$id" 2>&1 | grep -iE 'error|fatal|eror|panic|denied' | tail -n 10 | cut -c1-400 >&2 || true
    echo "..." >&2
    docker logs --tail 15 "$id" 2>&1 | cut -c1-400 >&2 || true
  done
}

# new_project <name>: a project name and directory for this scenario (or one variant of it); prints the name.
# The directory name is the compose project name, as install.sh and update.sh derive it.
new_project() {
  local p="pp-test-$1-$$"
  PROJECTS+=("$p")
  cleanup_project "$p"
  mkdir -p "${PP_TEST_WORK}/${p}"
  P="$p"
  DIR="${PP_TEST_WORK}/${p}"
}

scenario_begin() {
  [ -n "${PP_TEST_WORK:-}" ] && [ -d "$PP_TEST_WORK" ] || fail "PP_TEST_WORK is not set: run scenarios through tests/run.sh"
  SCENARIO="$1"
  trap cleanup_all_projects EXIT
  load_secrets
  GW="$(host_gateway)"
  [ -n "$GW" ] || fail "can't read the default bridge gateway (docker network inspect bridge)"
  SCENARIO_STARTED="$SECONDS"
  printf '\n######## scenario %s\n' "$SCENARIO"
}

scenario_end() {
  say "scenario ${SCENARIO} took $(( SECONDS - SCENARIO_STARTED )) s"
}

# ── Compose and containers of an install ─────────────────────────────────────
# pp_compose <dir> <args...>: docker compose in install directory <dir>, as the scripts call it.
pp_compose() {
  local dir="$1"
  shift
  (cd "$dir" && docker compose -f docker-compose.on-premise.yml "$@")
}

# tools_run <dir> <args...>: ./player-pulse <args> in the tools service of install <dir>, as the scripts run it.
tools_run() {
  local dir="$1"
  shift
  pp_compose "$dir" run --rm --no-deps -T tools ./player-pulse "$@" </dev/null
}

# migrate_status_field <dir> <field>: a field of `player-pulse migrate status --json` (the migrate service, as
# update.sh reads it) of install <dir>.
migrate_status_field() {
  pp_compose "$1" run --rm --no-deps -T migrate ./player-pulse migrate status --json </dev/null 2>/dev/null \
    | grep -E '^\{' | tail -n1 | jq -r --arg f "$2" '.[$f] | tostring'
}

# The roles the tools service checks: every app role but whatsapp (tools carries no WhatsApp keys; the scripts
# check whatsapp's settings in the whatsapp service itself, index Settled 12).
TOOLS_ROLES="api,connector,webhooks,worker,import"

# internal_get <url> [curl args...]: a GET against a service on project $P's internal network, through the pinned
# curl image (the ops ports and VictoriaMetrics are never published).
internal_get() {
  docker run --rm --label "pp-test.project=${P}" --network "${P}_internal" "$CURL_IMAGE" -sS -G "$1" "${@:2}"
}

# vm_query <PromQL>: the JSON answer of VictoriaMetrics' instant query in project $P (POST: a long query fits).
vm_query() {
  docker run --rm --label "pp-test.project=${P}" --network "${P}_internal" "$CURL_IMAGE" -sS \
    --data-urlencode "query=$1" 'http://victoriametrics:8428/api/v1/query'
}

# worker_metrics: what worker's /metrics answers now in project $P (the scrape VictoriaMetrics reads).
worker_metrics() {
  internal_get 'http://worker:8090/metrics'
}

# assert_no_secret_in <file> <env file>...: <file> holds no value of a secret key (a password, secret, key, token or
# connection string, 8 characters or more) of any of the env files. Fails naming the keys, never the values; the
# values reach grep through a pattern file, not argv.
assert_no_secret_in() {
  local file="$1" envf key value leaked=()
  shift
  for envf in "$@"; do
    while IFS= read -r key; do
      value="$(env_value "$key" "$envf")"
      [ "${#value}" -ge 8 ] || continue
      if grep -qFf <(printf '%s\n' "$value") "$file"; then
        leaked+=("$key")
      fi
    done < <(grep -oE '^[A-Z0-9_]+=' "$envf" | tr -d = | grep -E 'PASSWORD|SECRET|_KEY$|TOKEN|_DATABASE$' | grep -vx S3_ACCESS_KEY | sort -u || true)
  done
  [ "${#leaked[@]}" -eq 0 ] || fail "$(basename "$file") holds the value of: ${leaked[*]}"
  say "ok  $(basename "$file") holds no secret value of the install"
}

# assert_install_doctor_verify <install log>: a new install ran doctor before the migrations (PP-MIG-002 a warning
# on the empty schema, PP-KEY-001 not a problem: before the first start no check value is stored, or the table
# isn't there yet), and player-pulse verify after the start (no problem).
assert_install_doctor_verify() {
  local log="$1" pre
  check "the doctor report is in the install log" grep -q '^player-pulse doctor, version ' "$log"
  assert_before "$log" '^player-pulse doctor, version ' 'Updating the database schema'
  pre="$(sed -n '1,/Updating the database schema/p' "$log")"
  check "before the migrations: PP-MIG-002 is a warning (fresh database)" grep -qE '^WARN +PP-MIG-002 ' <<<"$pre"
  check "before the migrations: PP-KEY-001 is reported" grep -qE '^(WARN|SKIP|OK) +PP-KEY-001 ' <<<"$pre"
  if grep -E '^FAIL +PP-' <<<"$pre"; then
    fail "the doctor before the migrations has a FAIL line, yet the install went on" "$log"
  fi
  say "ok  the doctor before the migrations has no FAIL line"
  assert_before "$log" 'Starting services' '^player-pulse verify, version '
  check "verify after the start: no problem" bash -c "sed -n '/^player-pulse verify, version /,/^Result: /p' '$log' | grep -qE '^Result: [0-9]+ warnings, 0 problems'"
}

# assert_doctor_after_install <dir>: on the running install, `doctor --json` finds no problem, the KEY and MIG checks
# are ok, and the report is safe to paste (no secret value of .env or the install's secrets file, D-67); the codes of
# `doctor --list --json` are exactly the `### PP-…` headings of docs/checks.md.
assert_doctor_after_install() {
  local dir="$1" out="${PP_TEST_WORK}/${P}.doctor.json" list="${PP_TEST_WORK}/${P}.doctor-list" docs="${PP_TEST_WORK}/${P}.docs-codes" missing extra
  tools_run "$dir" doctor --json --roles "$TOOLS_ROLES" >"$out" 2>"${out}.stderr" || true
  check "doctor --json: result is not problem" jq -e '.result != "problem"' "$out"
  check "doctor --json: every PP-KEY and PP-MIG check is ok" jq -e '[.checks[] | select(.code | test("^PP-(KEY|MIG)-")) | .status] | length > 0 and all(. == "ok")' "$out"
  assert_no_secret_in "$out" "${dir}/.env" "$INSTALL_SECRETS"
  tools_run "$dir" doctor --list --json 2>/dev/null | jq -r '.[].code' | sort -u >"$list"
  [ -s "$list" ] || fail "doctor --list --json printed no code"
  sed -nE 's/^### (PP-[A-Z0-9]+-[0-9]+).*/\1/p' "${dir}/docs/checks.md" | sort -u >"$docs"
  missing="$(comm -23 "$list" "$docs" | paste -sd' ' -)"
  extra="$(comm -13 "$list" "$docs" | paste -sd' ' -)"
  check_eq "codes of doctor --list without a ### heading in docs/checks.md" "$missing" ""
  check_eq "### PP-… headings in docs/checks.md that doctor --list doesn't know" "$extra" ""
  say "ok  docs/checks.md has the $(wc -l <"$list" | tr -d ' ') codes of doctor --list"
}

# The container id of service $2 in project $1 (running or not), or nothing.
container_of() {
  docker ps -aq --filter "label=com.docker.compose.project=$1" --filter "label=com.docker.compose.service=$2" | head -n1
}

# The services of project $1 with a running container, one per line, sorted (one-off run containers left out).
running_services() {
  docker ps --filter "label=com.docker.compose.project=$1" --format '{{.Label "com.docker.compose.service"}} {{.Label "com.docker.compose.oneoff"}}' \
    | awk '$2 != "True" { print $1 }' | sort -u
}

# wait_healthy <project> [timeout s]: every container of the project is running and healthy (or has no
# healthcheck); one-shot containers that exited 0 count as done. Prints the stuck ones on timeout.
wait_healthy() {
  local p="$1" timeout="${2:-300}" start="$SECONDS" ids line bad
  while true; do
    ids="$(docker ps -aq --filter "label=com.docker.compose.project=${p}" --filter "label=com.docker.compose.oneoff=False")"
    bad=""
    if [ -z "$ids" ]; then
      bad="no containers"
    else
      # shellcheck disable=SC2086
      while read -r line; do
        set -- $line
        case "$2" in
          running) [ "$3" = "-" ] || [ "$3" = "healthy" ] || bad="${bad} $1:$3" ;;
          exited) [ "$4" = "0" ] || bad="${bad} $1:exited($4)" ;;
          *) bad="${bad} $1:$2" ;;
        esac
      done < <(docker inspect -f '{{index .Config.Labels "com.docker.compose.service"}} {{.State.Status}} {{if .State.Health}}{{.State.Health.Status}}{{else}}-{{end}} {{.State.ExitCode}}' $ids)
    fi
    [ -z "$bad" ] && return 0
    if (( SECONDS - start > timeout )); then
      echo "not healthy after ${timeout} s:${bad}" >&2
      return 1
    fi
    sleep 3
  done
}

# assert_no_restarts <project>: no container of the project was OOM-killed or restarted by its restart policy.
# wait_healthy passes a container that has no healthcheck (victoriametrics, victorialogs, fluentbit,
# node_exporter, postgres_exporter) as soon as it is `running`, which a crash loop is for part of every cycle;
# this catches the loop afterwards. Call it at the end of a scenario that has no restart on purpose.
assert_no_restarts() {
  local p="$1" ids line bad=""
  ids="$(docker ps -aq --filter "label=com.docker.compose.project=${p}" --filter "label=com.docker.compose.oneoff=False")"
  [ -n "$ids" ] || fail "no containers in project ${p}"
  # shellcheck disable=SC2086
  while read -r line; do
    set -- $line
    [ "$2" = "false" ] && [ "$3" = "0" ] || bad="${bad} $1(oom=$2,restarts=$3)"
  done < <(docker inspect -f '{{index .Config.Labels "com.docker.compose.service"}} {{.State.OOMKilled}} {{.RestartCount}}' $ids)
  [ -z "$bad" ] || fail "containers OOM-killed or restarted:${bad}"
  say "ok  no container of ${p} was OOM-killed or restarted"
}

# Runs SQL $2 against the install in directory $1 and prints the result (unaligned, tuples only).
# Bundled DB: through the project's postgres container. Managed: through $EXT_PG_CONTAINER.
db_sql() {
  local dir="$1" sql="$2" env_file="$1/.env" pg
  if [ -z "$(env_value DB_HOST "$env_file")" ]; then
    pg="$(container_of "$(basename "$dir")" postgres)"
    [ -n "$pg" ] || { echo "no postgres container in $(basename "$dir")" >&2; return 1; }
    docker exec "$pg" psql -X -q -tA -U "$(env_value DB_USER "$env_file")" -d "$(env_value DB_NAME "$env_file")" -c "$sql"
  else
    docker exec "$EXT_PG_CONTAINER" psql -X -q -tA -p "$EXT_PG_PORT" -U postgres -d "$(env_value DB_NAME "$env_file")" -c "$sql"
  fi
}

# db_role_login <dir> <role> <password key>: succeeds when <role> logs in over TCP (scram-sha-256) with the password
# the install's .env holds under <password key>. The password reaches psql through the environment, never argv.
db_role_login() {
  local dir="$1" role="$2" key="$3" env_file="$1/.env" pg pw
  [ -z "$(env_value DB_HOST "$env_file")" ] || { echo "db_role_login is for the bundled database" >&2; return 1; }
  pg="$(container_of "$(basename "$dir")" postgres)"
  [ -n "$pg" ] || { echo "no postgres container in $(basename "$dir")" >&2; return 1; }
  pw="$(env_value "$key" "$env_file")"
  [ -n "$pw" ] || { echo "no ${key} in ${env_file}" >&2; return 1; }
  PGPASSWORD="$pw" docker exec -e PGPASSWORD "$pg" psql -X -q -tA -h 127.0.0.1 -U "$role" -d "$(env_value DB_NAME "$env_file")" -c 'SELECT 1'
}

# "<version> <t|f>" of the install's schema_migrations.
db_version() {
  db_sql "$1" "SELECT version || ' ' || dirty::text FROM schema_migrations" | sed -e 's/ true$/ t/' -e 's/ false$/ f/'
}

tenant_count() {
  db_sql "$1" "SELECT count(*) FROM tenants WHERE name = '$2'"
}

# seed_transactions <dir> <tag> <count> <step>: inserts <count> transactions (external ids <tag>-1..<count>) for
# the player pp-test-player of the project pp-test-tx (both made on the first call, under the tenant
# pp-test-before). Transaction n is created n*<step> ago (an interval such as '40 days'), so the rows land in
# different months; the amounts have 18 decimals, one currency is longer than 3 characters. Works on the 1.7 table
# and on the partitioned one (same columns).
seed_transactions() {
  local dir="$1" tag="$2" count="$3" step="$4"
  db_sql "$dir" "
    INSERT INTO projects (tenant_id, name, primary_geo)
    SELECT t.id, 'pp-test-tx', 'CIS' FROM tenants t
    WHERE t.name = 'pp-test-before' AND NOT EXISTS (SELECT 1 FROM projects WHERE name = 'pp-test-tx');
    INSERT INTO players (project_id, external_id)
    SELECT p.id, 'pp-test-player' FROM projects p
    WHERE p.name = 'pp-test-tx' AND NOT EXISTS (SELECT 1 FROM players WHERE project_id = p.id AND external_id = 'pp-test-player');
    INSERT INTO transactions (player_id, project_id, external_transaction_id, type, amount, currency, provider, payment_method, status, created_at)
    SELECT pl.id, pl.project_id, '${tag}-' || g, 1 + g % 2, g * 12.345678901234567891,
           CASE WHEN g % 2 = 0 THEN 'USDT' ELSE 'USD' END, 'pp-test-provider', 'card', 1 + g % 3, now() - g * interval '${step}'
    FROM players pl, generate_series(1, ${count}) AS g
    WHERE pl.external_id = 'pp-test-player';" >/dev/null
}

# tx_state <dir>: "<count> <md5>" of every transaction (ids and all columns, in id order), to compare before and
# after a conversion of the table.
tx_state() {
  db_sql "$1" "SELECT count(*) || ' ' || coalesce(md5(string_agg(concat_ws('|', id, player_id, project_id, external_transaction_id, type, amount,
    currency, provider, payment_method, status, provider_error_code, provider_error_message, created_at, updated_at, synced_at), ';' ORDER BY id)), '-')
    FROM transactions"
}

# tx_relkind <dir>: p when transactions is partitioned (1.8's table), r when it is the plain 1.7 table.
tx_relkind() {
  db_sql "$1" "SELECT relkind FROM pg_class WHERE oid = 'transactions'::regclass"
}

# ── Super admin API ──────────────────────────────────────────────────────────
# sa_login <dir> <password file|-env>: logs the super admin in through the api port with Host: admin.test
# and sets SA_COOKIE (a Cookie header value) and SA_VERSION (X-App-Version of the verify response).
# Super admins always get the email step-up (w1-auth). The harness mail goes to an unreachable host, so
# the one-time code is read from the pending login the api stored in Valkey / Redis before sending.
sa_login() {
  local dir="$1" pw_source="$2" p hdr body code_status cache cli key payload token code
  p="$(basename "$dir")"
  hdr="${PP_TEST_WORK}/${p}.login.hdr"
  body="${PP_TEST_WORK}/${p}.login.body"
  SA_COOKIE=""
  SA_VERSION=""
  if [ "$pw_source" = "-env" ]; then
    env_value BOOTSTRAP_SUPER_ADMIN_PASSWORD "${dir}/.env"
  else
    head -n1 "$pw_source"
  fi | jq -Rc --arg e "$SUPER_ADMIN_EMAIL" '{email: $e, password: ., remember_me: false}' \
    | curl -sS -o "$body" -D "$hdr" -w '%{http_code}' -H "Host: ${ADMIN_HOST}" -H 'Content-Type: application/json' \
      --data-binary @- "http://127.0.0.1:${API_PORT}/api/v1/auth/login" >"${hdr}.status" || true
  code_status="$(cat "${hdr}.status")"
  SA_COOKIE="$(cookie_header "$hdr")"
  SA_VERSION="$(header_value "$hdr" X-App-Version)"
  if [ -n "$SA_COOKIE" ]; then
    return 0
  fi
  # step-up: the pending login holds the code (the code email itself fails on purpose)
  cache="$(container_of "$p" valkey)"
  cli=valkey-cli
  if [ -z "$cache" ]; then
    cache="$(container_of "$p" redis)"
    cli=redis-cli
  fi
  [ -n "$cache" ] || { echo "login answered ${code_status} without a session, and there is no bundled cache to read the code from" >&2; return 1; }
  token=""
  code=""
  for _ in 1 2 3 4 5; do
    while read -r key; do
      [ -n "$key" ] || continue
      payload="$(docker exec "$cache" "$cli" --no-auth-warning GET "$key" 2>/dev/null || true)"
      if [ "$(jq -r '.email // empty' <<<"$payload" 2>/dev/null)" = "$SUPER_ADMIN_EMAIL" ]; then
        token="${key#pending_login:}"
        code="$(jq -r '.code' <<<"$payload")"
        break
      fi
    done < <(docker exec "$cache" "$cli" --no-auth-warning --scan --pattern 'pending_login:*' 2>/dev/null || true)
    [ -n "$token" ] && break
    sleep 1
  done
  [ -n "$token" ] && [ -n "$code" ] || { echo "login answered ${code_status}; no pending login for ${SUPER_ADMIN_EMAIL} in ${cli}" >&2; cat "$body" >&2; return 1; }
  jq -nc --arg t "$token" --arg c "$code" '{pending_token: $t, code: $c}' \
    | curl -sS -o "$body" -D "$hdr" -w '%{http_code}' -H "Host: ${ADMIN_HOST}" -H 'Content-Type: application/json' \
      --data-binary @- "http://127.0.0.1:${API_PORT}/api/v1/auth/verify-login" >"${hdr}.status" || true
  code_status="$(cat "${hdr}.status")"
  SA_COOKIE="$(cookie_header "$hdr")"
  SA_VERSION="$(header_value "$hdr" X-App-Version)"
  [ "$code_status" = "200" ] && [ -n "$SA_COOKIE" ] || { echo "verify-login answered ${code_status}:" >&2; cat "$body" >&2; return 1; }
}

# The Cookie header for the access_token in a response header file (Set-Cookie may be Secure, which curl
# would hold back over http, so the value is sent by hand).
cookie_header() {
  local v
  v="$(grep -i '^set-cookie: access_token=' "$1" | head -n1 | sed -E 's/^[^=]*: access_token=([^;[:space:]]*).*/\1/I' || true)"
  [ -z "$v" ] || printf 'access_token=%s' "$v"
}

header_value() {
  grep -i "^$2:" "$1" | head -n1 | cut -d: -f2- | tr -d '\r' | sed 's/^[[:space:]]*//' || true
}

# sa_api <method> <path> [json body]: a super admin API call; prints the HTTP status, the body goes to $SA_BODY.
sa_api() {
  local method="$1" path="$2" data="${3:-}"
  SA_BODY="${PP_TEST_WORK}/sa_api.body"
  if [ -n "$data" ]; then
    curl -sS -o "$SA_BODY" -w '%{http_code}' -X "$method" -H "Host: ${ADMIN_HOST}" -H "Cookie: ${SA_COOKIE}" \
      -H 'Content-Type: application/json' --data-binary "$data" "http://127.0.0.1:${API_PORT}${path}" || true
  else
    curl -sS -o "$SA_BODY" -w '%{http_code}' -X "$method" -H "Host: ${ADMIN_HOST}" -H "Cookie: ${SA_COOKIE}" \
      "http://127.0.0.1:${API_PORT}${path}" || true
  fi
}

create_tenant() {
  local status
  status="$(sa_api POST /api/v1/tenants "$(jq -nc --arg n "$1" '{name: $n, type: 1}')")"
  case "$status" in
    200 | 201) return 0 ;;
    *) echo "POST /api/v1/tenants answered ${status}:" >&2; cat "$SA_BODY" >&2; return 1 ;;
  esac
}

# ── Test services ────────────────────────────────────────────────────────────
# RustFS on the host network with a bucket, for project $P, listening only on the default bridge's gateway
# ($GW:$S3_PORT, never the host's other interfaces). The stack reaches it there: install.sh and update.sh run
# compose without override files, so no extra network.
# The keys go to the containers by name from a one-command environment, never exported into the harness's
# shell: compose prefers the shell over .env, and install.sh resets its own S3_* variables to "" (an exported
# empty S3_ACCESS_KEY would then reach every container instead of .env's value).
start_s3() {
  local status
  RUSTFS_SECRET_KEY="$S3_SECRET_KEY" docker run -d --name "${P}-rustfs" --label "pp-test.project=${P}" --network host \
    -e RUSTFS_ACCESS_KEY="$S3_ACCESS_KEY" -e RUSTFS_SECRET_KEY -e RUSTFS_ADDRESS="${GW}:${S3_PORT}" \
    -e RUSTFS_CONSOLE_ENABLE=false -e RUSTFS_VOLUMES=/data \
    "$RUSTFS_IMAGE" >/dev/null || fail "starting ${RUSTFS_IMAGE} failed"
  for _ in $(seq 1 30); do
    status="$(S3_ACCESS_KEY="$S3_ACCESS_KEY" S3_SECRET_KEY="$S3_SECRET_KEY" docker run --rm --label "pp-test.project=${P}" --network host -e S3_ACCESS_KEY -e S3_SECRET_KEY "$CURL_IMAGE" \
      sh -c "curl -s -o /dev/null -w '%{http_code}' -X PUT --aws-sigv4 'aws:amz:${S3_REGION}:s3' --user \"\$S3_ACCESS_KEY:\$S3_SECRET_KEY\" http://${GW}:${S3_PORT}/pp-test" 2>/dev/null || true)"
    case "$status" in
      200 | 409) say "S3 bucket pp-test ready on ${GW}:${S3_PORT}"; return 0 ;;
    esac
    sleep 2
  done
  fail "RustFS didn't create the bucket (last HTTP status: ${status:-none})"
}

# ── Bundles and installs ─────────────────────────────────────────────────────
# bundle_path <label>: the offline bundle file of a test bundle built by build-images.sh.
bundle_path() {
  local f
  f="$(find "${BUNDLE_DIR}/$1" -maxdepth 1 -name 'player-pulse-*-offline.tar' | head -n1)"
  [ -n "$f" ] || fail "no offline bundle '$1' in ${BUNDLE_DIR}: run tests/build-images.sh"
  printf '%s' "$f"
}

# extract_bundle <offline tar> <dir>: the release archive from the offline bundle, unpacked into <dir>.
extract_bundle() {
  local tarfile="$1" dir="$2" tmp archive
  tmp="$(mktemp -d "${PP_TEST_WORK}/extract.XXXXXX")"
  archive="$(tar -tf "$tarfile" | grep -E '^player-pulse-.*\.tar\.gz$' | head -n1)"
  tar -xf "$tarfile" -C "$tmp" "$archive"
  # under umask 077 and without the archive's modes, as a hardened host's admin extracts it (W16): install.sh
  # must make monitoring/, proxy/, postgres/ and backup/ readable for the containers
  (umask 077 && tar -xzf "$tmp/$archive" -C "$tmp" --no-same-permissions)
  rm -f "${tmp:?}/${archive}"
  # the archive's top directory becomes the install directory (its name is the compose project)
  rm -rf "$dir"
  mv "$tmp"/player-pulse-* "$dir"
  rm -rf "$tmp"
}

# The flags of a non-interactive install of this harness, for project $P (monitoring yes|no in $1).
# --mail-sender is the documented "Name <addr>" form: install.sh gives grafana the bare address (ALERT_SMTP_FROM).
# The secret values go in a 0600 file (--secrets-file), never on install.sh's command line.
# INSTALL_EXTRA_SECRETS (KEY=value lines, set by a scenario before fresh_install) goes in that file too.
install_flags() {
  INSTALL_SECRETS="${PP_TEST_WORK}/${P}.install-secrets"
  (
    umask 077
    printf 'LICENSE_KEY=%s\nSMTP_PASSWORD=%s\nS3_SECRET_KEY=%s\n' "$LICENSE_KEY" pp-test-smtp-unreachable "$S3_SECRET_KEY" >"$INSTALL_SECRETS"
    [ -z "${INSTALL_EXTRA_SECRETS:-}" ] || printf '%s\n' "$INSTALL_EXTRA_SECRETS" >>"$INSTALL_SECRETS"
  )
  INSTALL_FLAGS=(
    --non-interactive --env-copied
    --domain="$CRM_HOST" --super-admin-domain="$ADMIN_HOST" --integrations-domain="$INT_HOST"
    --secrets-file="$INSTALL_SECRETS"
    --mail-provider=smtp --smtp-host="$GW" --smtp-port=1 --smtp-username=pp-test
    --mail-sender="Player Pulse <noreply@${CRM_HOST}>" --super-admin-email="$SUPER_ADMIN_EMAIL"
    --s3-endpoint="http://${GW}:${S3_PORT}" --s3-region="$S3_REGION" --s3-bucket=pp-test
    --s3-access-key="$S3_ACCESS_KEY"
    --redis=bundled --monitoring="$1" --alert-email="alerts@${CRM_HOST}"
    --api-port="$API_PORT" --connector-port="$CONNECTOR_PORT" --webhooks-port="$WEBHOOKS_PORT"
    --frontend-port="$FRONTEND_PORT" --superadmin-port="$SUPERADMIN_PORT" --grafana-port="$GRAFANA_PORT"
  )
}

# fresh_install <bundle label> <monitoring yes|no> [extra install.sh flags...]: extracts the bundle into
# $DIR and runs install.sh --offline with the bundled DB and Valkey. Output in $DIR.install.log.
fresh_install() {
  local label="$1" monitoring="$2" bundle
  shift 2
  bundle="$(bundle_path "$label")"
  extract_bundle "$bundle" "$DIR"
  install_flags "$monitoring"
  INSTALL_LOG="${PP_TEST_WORK}/${P}.install.log"
  say "install.sh (${label}, monitoring=${monitoring}) in ${DIR}"
  run_logged "$INSTALL_LOG" "${DIR}/install.sh" "${INSTALL_FLAGS[@]}" --database=bundled --offline="$bundle" "$@" \
    || fail "install.sh failed" "$INSTALL_LOG"
}

# install_legacy: a 1.7.0 install the way a client has it, in $DIR: the v1.7.0 files, a fixture .env
# (the 1.7.0 install.sh's keys), bundled DB and Redis, adapters voiso and mailgun, the 1.6.0 backend
# built by the harness (tagged with the real 1.7.0 tag, so no override file is needed).
install_legacy() {
  local log="${PP_TEST_WORK}/${P}.legacy.log" pg
  (cd "$REPO_DIR" && git archive "v${LEGACY_VERSION}") | tar -x -C "$DIR"
  write_legacy_env "${DIR}/.env"
  mkdir -p "${DIR}/certs"
  chmod 755 "${DIR}/certs" "${DIR}/postgres"
  chmod 644 "${DIR}/postgres/pg_hba.conf" "${DIR}/postgres/roles.sql"
  echo "$LEGACY_VERSION" >"${DIR}/.bundle_version"
  say "1.7.0 fixture install in ${DIR}"
  run_logged "$log" pp_compose "$DIR" up -d --pull never postgres redis frontend || fail "1.7.0: starting postgres/redis failed" "$log"
  pg="$(container_of "$P" postgres)"
  for _ in $(seq 1 60); do
    docker exec "$pg" pg_isready -q -h 127.0.0.1 >/dev/null 2>&1 && break
    sleep 2
  done
  # 1.7.0's apply-roles.sh hashes with python3, which the harness host doesn't have; roles.sql also
  # takes plain passwords (Postgres hashes them), passed by name through the environment.
  (
    export DB_OWNER_PASSWORD DB_APP_PASSWORD DB_WHATSAPP_PASSWORD
    DB_OWNER_PASSWORD="$(env_value DB_OWNER_PASSWORD "${DIR}/.env")"
    DB_APP_PASSWORD="$(env_value DB_APP_PASSWORD "${DIR}/.env")"
    DB_WHATSAPP_PASSWORD="$(env_value DB_WHATSAPP_PASSWORD "${DIR}/.env")"
    pp_compose "$DIR" exec -T -e DB_OWNER_PASSWORD -e DB_APP_PASSWORD -e DB_WHATSAPP_PASSWORD postgres \
      psql -X -q -U "$(env_value DB_USER "${DIR}/.env")" -d "$(env_value DB_NAME "${DIR}/.env")" <"${DIR}/postgres/roles.sql"
  ) >>"$log" 2>&1 || fail "1.7.0: roles.sql failed" "$log"
  run_logged "$log" pp_compose "$DIR" up -d --pull never || fail "1.7.0: up failed" "$log"
  wait_healthy "$P" 300 >>"$log" 2>&1 || fail "1.7.0 install isn't healthy" "$log"
  say "1.7.0 is up"
}

# The .env a 1.7.0 install.sh writes (v1.7.0 install.sh:611-719), with this harness's values.
rand_hex() { openssl rand -hex 32; }
write_legacy_env() {
  local f="$1"
  (
    umask 077
    cat >"$f" <<EOF
LICENSE_KEY=${LICENSE_KEY}
BIND_ADDRESS=127.0.0.1
API_PORT=${API_PORT}
CONNECTOR_PORT=${CONNECTOR_PORT}
FRONTEND_PORT=${FRONTEND_PORT}
SUPERADMIN_PORT=${SUPERADMIN_PORT}
ADAPTER_MAILGUN_PORT=${LEGACY_MAILGUN_PORT}
ADAPTER_VOISO_PORT=${LEGACY_VOISO_PORT}
ADAPTER_SMS_RETAIL_PORT=${LEGACY_SMS_RETAIL_PORT}
ADAPTER_INTERCOM_PORT=${LEGACY_INTERCOM_PORT}
COMPOSE_PROFILES=voiso,mailgun,bundled-db,bundled-redis
ALLOW_PRIVATE_WEBHOOK_URLS=true
APP_PRODUCTION=true
LOGIN_VERIFICATION_ENABLED=true
BASE_DOMAIN=${CRM_HOST}
SUPER_ADMIN_DOMAIN=${ADMIN_HOST}
CORS_ORIGINS=https://${CRM_HOST},https://${ADMIN_HOST}
CORS_HEADERS=Origin,Content-Type,Accept,Authorization
CORS_METHODS=GET,POST,PUT,PATCH,DELETE,OPTIONS
SERVER_READ_TIMEOUT=30s
SERVER_WRITE_TIMEOUT=30s
SERVER_IDLE_TIMEOUT=60s
TRUSTED_PROXIES=
DB_HOST=
DB_PORT=
DB_NAME=player_pulse
DB_SSLMODE=disable
DB_CA_CERT=
DB_ADMIN_USER=
DB_USER=postgres
DB_PASSWORD=$(rand_hex)
DB_OWNER_PASSWORD=$(rand_hex)
DB_APP_PASSWORD=$(rand_hex)
DB_WHATSAPP_PASSWORD=$(rand_hex)
DB_MAX_CONNS=10
DB_MIN_CONNS=2
DB_MAX_CONN_LIFETIME=1h
DB_MAX_CONN_IDLE_TIME=30m
REDIS_HOST=
REDIS_PORT=
REDIS_USERNAME=
REDIS_PASSWORD=$(rand_hex)
REDIS_TLS=false
REDIS_CA_CERT=
REDIS_MAX_MEMORY=256mb
REDIS_DB=0
REDIS_MAX_RETRIES=3
REDIS_MIN_RETRY_BACKOFF=8ms
REDIS_MAX_RETRY_BACKOFF=512ms
REDIS_DIAL_TIMEOUT=5s
REDIS_READ_TIMEOUT=3s
REDIS_WRITE_TIMEOUT=3s
REDIS_POOL_SIZE=10
REDIS_MIN_IDLE_CONNS=2
REDIS_MAX_CONN_AGE=1h
REDIS_POOL_TIMEOUT=4s
REDIS_IDLE_TIMEOUT=5m
SIGNING_KEY=$(rand_hex)
ACCESS_TOKEN_EXPIRATION_DURATION=15m
REFRESH_TOKEN_EXPIRATION_DURATION=168h
BOOTSTRAP_SUPER_ADMIN_EMAIL=${SUPER_ADMIN_EMAIL}
BOOTSTRAP_SUPER_ADMIN_PASSWORD=$(rand_hex)
PII_MASTER_KEY=$(rand_hex)
ADAPTER_CREDENTIALS_MASTER_KEY=$(rand_hex)
S3_ENDPOINT=http://${GW}:${S3_PORT}
S3_REGION=${S3_REGION}
S3_BUCKET=pp-test
S3_ACCESS_KEY=${S3_ACCESS_KEY}
S3_SECRET_KEY=${S3_SECRET_KEY}
MAIL_PROVIDER=smtp
MAIL_SENDER_EMAIL=noreply@${CRM_HOST}
MAIL_SIGNING_KEY=$(rand_hex)
MAIL_RESET_EXPIRATION_DURATION=4h
MAILGUN_DOMAIN=
MAILGUN_API_KEY=
MAILGUN_REGION=
SMTP_HOST=${GW}
SMTP_PORT=1
SMTP_USERNAME=pp-test
SMTP_PASSWORD=pp-test-smtp-unreachable
RATE_LIMIT_IP_MAX=10
RATE_LIMIT_IP_WINDOW=1m
RATE_LIMIT_USER_MAX=300
RATE_LIMIT_USER_WINDOW=1m
RATE_LIMIT_PROJECT_MAX=1000
RATE_LIMIT_PROJECT_WINDOW=1m
EOF
  )
}

# The update.sh of a test bundle, copied into install directory $2: a 1.7.0 update.sh has no --offline,
# so an offline 1.7 → 1.8 update starts with the new script (spec 02 §8 note for 08).
copy_bundle_update_sh() {
  local tarfile="$1" dir="$2" archive top
  archive="$(tar -tf "$tarfile" | grep -E '^player-pulse-.*\.tar\.gz$' | head -n1)"
  top="${archive%.tar.gz}"
  tar -xOf "$tarfile" "$archive" | tar -xzOf - "${top}/update.sh" >"${dir}/update.sh"
  chmod 755 "${dir}/update.sh"
}

# run_update <dir> <log> <args...>: ./update.sh in <dir>, non-interactive; returns its exit code.
run_update() {
  local dir="$1" log="$2"
  shift 2
  (cd "$dir" && ./update.sh "$@" --non-interactive) >"$log" 2>&1
}

last_update_log_line() {
  tail -n1 "$1/.update_log" 2>/dev/null || true
}

# The image (repo:tag) of service $2's container in project $1.
service_image() {
  local id
  id="$(container_of "$1" "$2")"
  [ -n "$id" ] && docker inspect -f '{{.Config.Image}}' "$id"
}

# ── 1.7.0 → 1.8.0-test ───────────────────────────────────────────────────────
# The 1.7.0 compose's services that are not app roles: they stay up during a stopped migrate step.
LEGACY_NOT_APP=" postgres redis frontend superadmin migrations "

# The images a 1.7.0 install runs (the 1.7.0 compose's refs). A second update removes them (they belong to
# neither of its two versions), and later installs start with --pull never: keep_legacy_images puts a second
# tag on each, restore_legacy_images puts the removed names back.
legacy_image_refs() {
  printf '%s\n' "${LEGACY_UPSTREAM_IMAGES[@]}" "${BACKEND_REPO}:${LEGACY_BACKEND_TAG}" "$FRONTEND_SOURCE_IMAGE" "$SUPERADMIN_SOURCE_IMAGE"
}
keep_legacy_images() {
  local ref
  while read -r ref; do
    docker tag "$ref" "pp-test-keep:${ref//[\/:]/_}"
  done < <(legacy_image_refs)
}
restore_legacy_images() {
  local ref
  while read -r ref; do
    docker image inspect "$ref" >/dev/null 2>&1 || docker tag "pp-test-keep:${ref//[\/:]/_}" "$ref"
  done < <(legacy_image_refs)
}

# legacy_prepare <variant> <bundle label>: a new project pp-test-<variant>-<pid> with a 1.7.0 install, a super
# admin session and a tenant "pp-test-before", and the bundle's update.sh copied in. Sets LEGACY_ROLES (the
# 1.7.0 app roles), LEGACY_SERVICES (every 1.7.0 service running) and ENV_SUM_BEFORE. The install gets 3
# transactions on 1.7.0 (seed_transactions); TX_BEFORE is their tx_state. With
# LEGACY_SEED_DUMPS=true, backups/ gets two old pre-update dumps (to see the rotation keep only 2).
legacy_prepare() {
  local variant="$1" label="$2" bundle
  new_project "$variant"
  start_s3
  install_legacy
  check "1.7.0: super admin login" sa_login "$DIR" -env
  check "1.7.0: create tenant pp-test-before" create_tenant pp-test-before
  check "1.7.0: write 3 transactions" seed_transactions "$DIR" before 3 '40 days'
  TX_BEFORE="$(tx_state "$DIR")"
  check_eq "1.7.0: 3 transactions in the table" "${TX_BEFORE%% *}" "3"
  bundle="$(bundle_path "$label")"
  copy_bundle_update_sh "$bundle" "$DIR"
  # the 1.7.0 hand-off's own checks on the fetched script (1.7.0 update.sh:252-264)
  check "hand-off: update.sh carries SCRIPT_BUNDLE_VERSION=\"${TEST_VERSION}\"" grep -qx "SCRIPT_BUNDLE_VERSION=\"${TEST_VERSION}\"" "${DIR}/update.sh"
  check "hand-off: bash -n update.sh" bash -n "${DIR}/update.sh"
  LEGACY_ROLES="$(legacy_app_roles "$DIR" | tr '\n' ' ')"
  LEGACY_SERVICES="$(running_services "$P" | tr '\n' ' ')"
  ENV_SUM_BEFORE="$(sha256sum "${DIR}/.env" | cut -d' ' -f1)"
  if [ "${LEGACY_SEED_DUMPS:-false}" = true ]; then
    mkdir -p "${DIR}/backups"
    chmod 700 "${DIR}/backups"
    : >"${DIR}/backups/pre-update-1.5.0-to-1.6.0-20200101T000000Z.dump"
    touch -t 202001010000 "${DIR}/backups/pre-update-1.5.0-to-1.6.0-20200101T000000Z.dump"
    : >"${DIR}/backups/pre-update-1.6.0-to-1.7.0-20200102T000000Z.dump"
    touch -t 202001020000 "${DIR}/backups/pre-update-1.6.0-to-1.7.0-20200102T000000Z.dump"
  fi
}

# run_update_watched <dir> <log> <update.sh args...>: ./update.sh <args> --non-interactive in <dir> (project $P),
# output in <log>, with its two migrate steps watched while it runs. A stopped update first runs the files below
# its first stop migration while the old version serves (the live part: "Running the database migrations below N
# while … keeps serving", `migrate up --to N-1 --json`, ended by "The migrations up to N ran in"), then the
# migrate step proper ("Running the database migrations of", `migrate up --json`, ended by "Database updated in").
# A fast migrate container can come and go between two `docker ps` polls, so the log lines count too. Sets:
#   LIVE_SEEN=true|false, LIVE_RUNNING (services running during the live part), LIVE_API (GET /api/v1/tenants)
#   MIGRATE_SEEN=true|false, RUNNING_DURING, API_DURING: the same for the migrate step proper
#   UPD_RC: update.sh's exit code
# The API status needs a super admin session (SA_COOKIE, from sa_login).
run_update_watched() {
  local dir="$1" log="$2" pid cmd id now
  shift 2
  MIGRATE_SEEN=false
  RUNNING_DURING=""
  API_DURING=""
  LIVE_SEEN=false
  LIVE_RUNNING=""
  LIVE_API=""
  (cd "$dir" && ./update.sh "$@" --non-interactive) >"$log" 2>&1 &
  pid=$!
  while kill -0 "$pid" 2>/dev/null; do
    if [ "$LIVE_SEEN" = false ] && grep -q 'Running the database migrations below .* keeps serving' "$log" \
      && ! grep -q 'The migrations up to .* ran in' "$log"; then
      now="$(running_services "$P" | grep -vx migrate | tr '\n' ' ' || true)"
      LIVE_API="$(sa_api GET /api/v1/tenants)"
      LIVE_RUNNING="$now"
      grep -q 'The migrations up to .* ran in' "$log" || LIVE_SEEN=true
    fi
    if [ "$MIGRATE_SEEN" = false ] && grep -q 'Running the database migrations of ' "$log" \
      && ! grep -q 'Database updated in' "$log"; then
      now="$(running_services "$P" | grep -vx migrate | tr '\n' ' ' || true)"
      API_DURING="$(sa_api GET /api/v1/tenants)"
      RUNNING_DURING="$now"
      grep -q 'Database updated in' "$log" || MIGRATE_SEEN=true
    fi
    for id in $(docker ps -q --filter "label=com.docker.compose.project=${P}" --filter "label=com.docker.compose.service=migrate"); do
      cmd="$(docker inspect -f '{{join .Config.Cmd " "}}' "$id" 2>/dev/null || true)"
      case "$cmd" in
        "./player-pulse migrate up --to "*)
          if [ "$LIVE_SEEN" = false ]; then
            LIVE_RUNNING="$(running_services "$P" | grep -vx migrate | tr '\n' ' ' || true)"
            LIVE_API="$(sa_api GET /api/v1/tenants)"
            LIVE_SEEN=true
          fi
          ;;
        "./player-pulse migrate up --json")
          if [ "$MIGRATE_SEEN" = false ]; then
            RUNNING_DURING="$(running_services "$P" | grep -vx migrate | tr '\n' ' ' || true)"
            API_DURING="$(sa_api GET /api/v1/tenants)"
            MIGRATE_SEEN=true
          fi
          ;;
      esac
    done
    capture_restarts "$P" "${log}.restarts"
    sleep 0.2
  done
  UPD_RC=0
  wait "$pid" || UPD_RC=$?
  if [ "$UPD_RC" != 0 ] && [ -s "${log}.restarts" ]; then
    cat "${log}.restarts" >>"$log"
  fi
}

# legacy_upgrade <variant> <bundle label> [update.sh flags...]: legacy_prepare, then 1.8's update.sh
# <TEST_VERSION> --offline <bundle> --yes --env-copied (plus the extra flags), watched by run_update_watched (its
# LIVE_* / MIGRATE_SEEN / RUNNING_DURING / API_DURING). Sets UPD_RC and UPD_LOG, besides what legacy_prepare sets.
legacy_upgrade() {
  local variant="$1" label="$2" bundle
  shift 2
  legacy_prepare "$variant" "$label"
  bundle="$(bundle_path "$label")"
  UPD_LOG="${PP_TEST_WORK}/${P}.update.log"
  say "update.sh ${TEST_VERSION} --offline (${label}) $*"
  run_update_watched "$DIR" "$UPD_LOG" "$TEST_VERSION" --offline "$bundle" --yes --env-copied "$@"
}

# assert_doctor_then_verify <log> <version>: the update in <log> ran <version>'s doctor before it changed anything
# (its report before the first "Stopping " line, or before the migrations when nothing stopped) with no problem,
# and player-pulse verify after the switch with exit 0 (its report after "Switching to", no problem).
assert_doctor_then_verify() {
  local log="$1" v="$2" first_change
  check "the doctor report of ${v} is in the output" grep -q "^player-pulse doctor, version " "$log"
  if grep -q '^Stopping ' "$log"; then
    first_change='^Stopping '
  else
    first_change='^Running the database migrations'
  fi
  assert_before "$log" '^player-pulse doctor, version ' "$first_change"
  assert_before "$log" "Checking the settings and services with ${v} (player-pulse doctor)" '^player-pulse doctor, version '
  # both reports (tools, and the whatsapp service's CFG check) come before the first change
  if log_section "$log" 'Checking the settings and services with' "$first_change" | grep -E '^FAIL +PP-'; then
    fail "the doctor report has a FAIL line, yet the update went on" "$log"
  fi
  say "ok  the doctor reports have no FAIL line"
  assert_before "$log" "^Switching to ${v}" '^player-pulse verify, version '
  check "verify after the switch: no problem" bash -c "sed -n '/^player-pulse verify, version /,/^Result: /p' '$log' | grep -qE '^Result: [0-9]+ warnings, 0 problems'"
  check "no 'Not every role reports' line" bash -c "! grep -q 'Not every role reports' '$log'"
}

# The keys of every update line of .update_log (unchanged in 1.8).
UPDATE_LOG_KEYS="time from to mode result db_before db_after stop_from stop_roles migrate_s restore"

# Appends the logs of every container of project $1 that restarted (once per container) to file $2: an
# automatic rollback replaces those containers, and their logs with them.
capture_restarts() {
  local id line
  for id in $(docker ps -aq --filter "label=com.docker.compose.project=$1" 2>/dev/null); do
    line="$(docker inspect -f '{{.RestartCount}} {{.Name}}' "$id" 2>/dev/null || true)"
    [ -n "$line" ] && [ "${line%% *}" != 0 ] || continue
    grep -qxF "$id" "$2.seen" 2>/dev/null && continue
    echo "$id" >>"$2.seen"
    {
      echo "--- restarted container ${line#* }: last log lines"
      docker logs --tail 20 "$id" 2>&1 | cut -c1-400
    } >>"$2"
  done
}

# The 1.7.0 app roles of an install's active profiles (the services a stopped update stops by default).
legacy_app_roles() {
  pp_compose "$1" config --services | while read -r s; do
    [[ "$LEGACY_NOT_APP" == *" $s "* ]] || echo "$s"
  done | sort -u
}
