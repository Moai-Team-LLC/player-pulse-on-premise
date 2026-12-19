#!/usr/bin/env bash
# Updates an existing Player Pulse on-premise installation to a bundle version, or goes one step back.
# Usage: ./update.sh <version> [--yes] [--non-interactive] [--own-snapshot] [--env-copied] [--offline <file>]
#        ./update.sh --rollback [--yes] [--non-interactive]
#        ./update.sh --check
#        ./update.sh --help
#
# An update (D-62):
#   1. checks Docker, .env and the version (changes nothing)
#   2. downloads the release archive and its SHA256SUMS (or unpacks the offline bundle) into .update/<version>/
#      and checks the checksums
#   3. hands off to that release's own update.sh when it is a different one
#   4. reads the release manifest (release.env) and plans the update
#   5. checks free disk space
#   6. adds new keys to .env (a copy is kept as .env.pre-<version>)
#   7. pulls (or loads) the new images while the old version keeps serving, then the new version's doctor checks
#      the settings and services (player-pulse doctor), and the database state and the migration plan are read
#      from the new image (player-pulse migrate status)
#   8. updates the database roles
#   9. asks about the restore point (managed database: PITR or a snapshot; bundled: your own snapshot or the dump)
#  10. runs the database migrations as their own step. Live: the restore point is taken, then the migrations run
#      while the old version serves. Stopped (the new image declares a pending migration that needs the app
#      stopped): the files below the first stop migration run while the old version serves, then the app stops,
#      the restore point is taken (so it holds every write) and the rest run
#  11. switches to the new files and starts the new version
#  12. checks every service runs the new version: player-pulse verify checks every role reports the new version
#      and the workers are alive
#  13. when something isn't healthy or verify fails: after a live update the previous version is rolled back
#      automatically (and verified, when it is 1.8.0 or newer); after a stopped update nothing is rolled back
#      and the two ways back are printed
#  14. records the update, runs the one-time steps and removes images neither version uses
# Nothing the running version uses changes before step 8.
set -Eeuo pipefail
umask 077
export LC_ALL=C

SCRIPT_BUNDLE_VERSION="1.8.0"
MIN_COMPOSE_VERSION="2.20"
MIN_DOCKER_MAJOR=24
WAIT_TIMEOUT_SECONDS=300
MIN_FREE_KB=$((5 * 1024 * 1024))

REPO="Moai-Team-LLC/player-pulse-on-premise"
DEFAULT_REGISTRY="ghcr.io/moai-team-llc"
COMPOSE_FILE="docker-compose.on-premise.yml"
RELEASE_FILE="release.env"
BUNDLE_VERSION_FILE=".bundle_version"
VERSION_HISTORY_FILE=".version_history"
UPDATE_LOG=".update_log"
UPDATE_DIR=".update"
# curl never waits forever on a server that accepts nothing (a firewall that drops packets) or stalls mid-download
CURL_CONNECT_OPTS=(--connect-timeout 15)
CURL_DOWNLOAD_OPTS=(--connect-timeout 15 --speed-limit 1024 --speed-time 60)
# the previous version's files, for --rollback; its .bundle_version names that version. Built in
# .update/previous.new and swapped in whole, so a stop never leaves it half-written.
PREVIOUS_DIR=".update/previous"
PREVIOUS_NEW_DIR=".update/previous.new"
# the plan of the update in progress (one line of key=value pairs), saved before the migrate step and removed
# when the update ends, so a re-run continues it instead of planning again from a database it already changed
PLAN_FILE=".update/plan"
# postgres/ as installed, kept when step 8 writes the new release's files there, until the switch moves it
# into .update/previous/
INSTALLED_POSTGRES_DIR=".update/installed-postgres"
ROLES_COMPOSE_FILE=".update-roles-compose.yml"
BACKUP_DIR="backups"
ENV_COPY_FILE=".env_copy_confirmed"
# written when sync_env generates a new secret: the .env copy kept off this server doesn't have it yet. Removed
# once the admin confirms a copy (step_1_8_0_env_copy) or has been told at the end of the update.
ENV_STALE_FILE=".update/env-copy-stale"
ADMIN_PASSWORD_FILE="initial-admin-password"

GUIDE_PROXY="docs/setup-guide.md, section \"Setting Up Your Reverse Proxy\""
GUIDE_BACKUPS="docs/backups.md"

# the .env keys that say which database to use: a rollback keeps them from the current .env, because a
# provider's point-in-time recovery restores into a new database that the admin points .env at
DB_CONNECTION_KEYS="DB_HOST DB_PORT DB_NAME DB_SSLMODE DB_CA_CERT"

# services that are not app roles: the stop list of a stopped update never includes them
NOT_APP_ROLES=" postgres redis valkey frontend superadmin migrations migrate tools backup backup_upload victoriametrics victorialogs grafana fluentbit node_exporter postgres_exporter "
# the nightly backup of the bundled database (1.8.0+): stopped before the migrations, see stop_backup
BACKUP_SERVICES="backup backup_upload"
# the ones stop_backup stopped, started again by start_backup_again
BACKUP_STOPPED=()

NON_INTERACTIVE=false
ASSUME_YES=false
OWN_SNAPSHOT=false
ENV_COPIED=false
OFFLINE_FILE=""
VERSION=""
MODE="update"
PROJECT=""
STAGE=""
RESTORE_POINT=""
# the log of this run (start_run_log) and the tee process that writes it
RUN_LOG=""
TEE_PID=""
# the migration plan from the staged image (migrate_status): DB version, dirty, newest version it knows, state,
# first stop-the-app migration (0 = none), the notes of every pending one ("Migration N <note>." lines) and the
# union of their roles (space-separated; empty = every app role)
MS_DB=""
MS_DIRTY=""
MS_LATEST=""
MS_STATE=""
MS_STOP_FROM=0
MS_STOP_NOTES=""
MS_STOP_ROLES=""
# the result of the last migrate_up: exit code, state (empty when its output didn't parse), version after,
# versions it marked clean and retried (space-separated), its one-line error
MU_RC=0
MU_STATE=""
MU_AFTER=""
MU_CLEANED=""
MU_ERROR=""
# what a stop at this point leaves behind (phase_message): the phase, the installed version, the stopped roles
PHASE=""
UPD_FROM=""
STOP_LIST_TEXT=""
ROLLBACK_CURRENT=""
ERR_REPORTED=false
# the dump being written (backups/*.dump.partial, PII), removed at exit if the run stops before it is finished
DUMP_PARTIAL=""
OVERRIDE_ARGS=()
ARGS=()

usage() {
  echo "Player Pulse update script for bundle ${SCRIPT_BUNDLE_VERSION}"
  echo
  echo "Usage: ./update.sh <version> [options]   update to <version> (X.Y.Z, X.Y.Z-rc.N, X.Y.Z-dev.N)"
  echo "       ./update.sh --rollback [--yes]     go one step back, to the version before the last update"
  echo "       ./update.sh --check                see if a newer version is available"
  echo
  echo "  --yes              confirms the questions about the restore point, stopping the app for a"
  echo "                     database change, and --rollback"
  echo "  --non-interactive  never ask; stop with instructions where an answer is needed"
  echo "  --own-snapshot     you took your own snapshot of this server's disk: skip the database dump"
  echo "  --env-copied       you copied .env off this server (asked once, on installs from before 1.8.0)"
  echo "  --offline <file>   update from the offline bundle (player-pulse-<version>-offline.tar);"
  echo "                     no GitHub or registry access needed"
  echo
  echo "Example: ./update.sh ${SCRIPT_BUNDLE_VERSION}"
}

say() { printf '%s\n' "$@"; }
err() { printf '%s\n' "$@" >&2; }
die() {
  err "$@"
  [ -z "$RUN_LOG" ] || err "The full output of this run is in ${RUN_LOG}."
  exit 1
}

interactive() { [ "$NON_INTERACTIVE" = false ] && [ -t 0 ]; }

# Asks question $1; --yes answers it. On "no", or without a terminal and --yes, prints why and the next step
# ($2: what changed so far, e.g. "Nothing was changed.") and exits.
confirm_or_stop() {
  local question="$1" changed="$2" answer
  [ "$ASSUME_YES" = true ] && return 0
  if ! interactive; then
    die "Re-run with --yes to answer this question. ${changed}"
  fi
  if ! read -r -p "${question} [y/N] " answer || [[ ! "$answer" =~ ^(y|Y|yes|Yes)$ ]]; then
    die "Stopped. ${changed}"
  fi
}

# Succeeds when $1 is X.Y.Z with an optional semver pre-release (X.Y.Z-rc.N, X.Y.Z-dev.N).
valid_version() {
  [[ "$1" =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(-[0-9A-Za-z-]+(\.[0-9A-Za-z-]+)*)?$ ]]
}

# Succeeds when version $1 is lower than version $2, in semver order: a pre-release sorts before its release,
# and -dev.N before -rc.N.
version_lt() {
  local a="$1" b="$2" a_pre="" b_pre="" a1 a2 a3 b1 b2 b3 i x y
  local -a ap bp
  [[ "$a" == *-* ]] && a_pre="${a#*-}"
  [[ "$b" == *-* ]] && b_pre="${b#*-}"
  IFS=. read -r a1 a2 a3 <<< "${a%%-*}"
  IFS=. read -r b1 b2 b3 <<< "${b%%-*}"
  if (( a1 != b1 )); then return $(( a1 < b1 ? 0 : 1 )); fi
  if (( a2 != b2 )); then return $(( a2 < b2 ? 0 : 1 )); fi
  if (( a3 != b3 )); then return $(( a3 < b3 ? 0 : 1 )); fi
  [ -n "$a_pre" ] || return 1
  [ -n "$b_pre" ] || return 0
  IFS=. read -r -a ap <<< "$a_pre"
  IFS=. read -r -a bp <<< "$b_pre"
  for (( i = 0; i < ${#ap[@]} && i < ${#bp[@]}; i++ )); do
    x="${ap[i]}"
    y="${bp[i]}"
    [ "$x" = "$y" ] && continue
    if [[ "$x" =~ ^[0-9]+$ && "$y" =~ ^[0-9]+$ ]]; then
      return $(( 10#$x < 10#$y ? 0 : 1 ))
    fi
    [[ "$x" =~ ^[0-9]+$ ]] && return 0
    [[ "$y" =~ ^[0-9]+$ ]] && return 1
    [[ "$x" < "$y" ]] && return 0
    return 1
  done
  (( ${#ap[@]} < ${#bp[@]} ))
}

installed_version() {
  if [ -s "$BUNDLE_VERSION_FILE" ]; then
    head -n1 "$BUNDLE_VERSION_FILE" | tr -d '[:space:]'
  fi
}

# Prints KEY's value from .env (or the env file $2), without a trailing comment or surrounding quotes.
env_value() {
  grep "^$1=" "${2:-.env}" 2>/dev/null | tail -n1 | cut -d= -f2- | sed -e 's/[[:space:]]#.*//' -e 's/[[:space:]]*$//' -e 's/^"\(.*\)"$/\1/' -e "s/^'\(.*\)'$/\1/" || true
}

# Sets KEY=VALUE in .env (replacing every KEY= line, or appending one). Only for values that aren't secrets.
set_env_value() {
  local key="$1" value="$2" tmp
  tmp="$(mktemp ./.env.XXXXXX)"
  if grep -q "^${key}=" .env; then
    awk -v k="$key" -v v="$value" 'index($0, k "=") == 1 { print k "=" v; next } { print }' .env > "$tmp"
  else
    cat .env > "$tmp"
    [ -z "$(tail -c1 "$tmp")" ] || echo >> "$tmp"
    echo "${key}=${value}" >> "$tmp"
  fi
  chmod 600 "$tmp"
  mv "$tmp" .env
}

# Prints KEY's value from a release manifest file $1 (never sourced).
manifest_value() {
  sed -n "s/^$2=//p" "$1" | tail -n1 | tr -d '"'
}

# Every compose call names the project and the install directory, so the staged compose file of the new
# version (in .update/<version>/bundle/) and the previous one (in .update/previous/) act on the same project,
# .env and relative paths as the installed one. A *.override.yml in the install directory is added to all.
compose_with() {
  local file="$1"
  shift
  docker compose -p "$PROJECT" --project-directory . --env-file .env -f "$file" \
    ${OVERRIDE_ARGS[@]+"${OVERRIDE_ARGS[@]}"} "$@"
}
compose_cur() { compose_with "$COMPOSE_FILE" "$@"; }
compose_staged() { compose_with "${STAGE}/bundle/${COMPOSE_FILE}" "$@"; }
compose_prev() { compose_with "${PREVIOUS_DIR}/${COMPOSE_FILE}" "$@"; }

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

compose_version_ok() {
  local version major minor min_major min_minor
  version="$(docker compose version --short 2>/dev/null || true)"
  version="${version#v}"
  IFS=. read -r major minor _ <<< "$version"
  IFS=. read -r min_major min_minor <<< "$MIN_COMPOSE_VERSION"
  [[ "$major" =~ ^[0-9]+$ && "$minor" =~ ^[0-9]+$ ]] || return 1
  (( major > min_major || (major == min_major && minor >= min_minor) ))
}

docker_version_ok() {
  local version
  version="$(docker version -f '{{.Server.Version}}' 2>/dev/null || true)"
  [[ "${version%%.*}" =~ ^[0-9]+$ ]] || return 1
  (( ${version%%.*} >= MIN_DOCKER_MAJOR ))
}

bundled_db() { [ -z "$(env_value DB_HOST)" ]; }

# Succeeds when COMPOSE_PROFILES in .env has profile $1.
profile_active() { [[ ",$(env_value COMPOSE_PROFILES | tr -d ' ')," == *",$1,"* ]]; }

# Names every service of the compose function $1 that isn't running healthy (one-off migration containers:
# that didn't exit 0) and prints the command that shows its logs.
report_stuck_services() {
  local compose="$1" service state health exit_code ids stuck=()
  ids="$("$compose" ps -a -q 2>/dev/null || true)"
  [ -n "$ids" ] || return 0
  while read -r service state health exit_code; do
    if [ "$service" = "migrations" ] || [ "$service" = "migrate" ]; then
      [ "$state" = "exited" ] && [ "$exit_code" = "0" ] && continue
    else
      [ "$state" = "running" ] && { [ "$health" = "-" ] || [ "$health" = "healthy" ]; } && continue
    fi
    stuck+=("$service")
    if [ "$state" = "running" ]; then
      err "  - ${service}: ${health}"
    elif [ "$state" = "created" ]; then
      err "  - ${service}: not started"
    else
      err "  - ${service}: ${state} (exit code ${exit_code})"
    fi
  done < <(
    # shellcheck disable=SC2086
    docker inspect -f '{{index .Config.Labels "com.docker.compose.service"}} {{.State.Status}} {{if .State.Health}}{{.State.Health.Status}}{{else}}-{{end}} {{.State.ExitCode}}' $ids 2>/dev/null || true
  )
  if [ ${#stuck[@]} -gt 0 ]; then
    err "See what went wrong with:"
    for service in "${stuck[@]}"; do
      err "  $(compose_hint) logs --tail 50 ${service}"
    done
    return 1
  fi
}

# Prints the services of compose function $1 for the active profiles that are app roles.
app_roles_of() {
  local service
  while IFS= read -r service; do
    [ -n "$service" ] || continue
    [[ "$NOT_APP_ROLES" == *" ${service} "* ]] && continue
    echo "$service"
  done < <("$1" config --services)
}

# Sets stop_list and stop_roles_log (update()'s locals) from the space-separated roles $1, the ones of them the
# running version has active; empty $1 = every app role ("all"). Uses update()'s all_services and
# active_services. Returns 1 after printing why when a role isn't a service of the running version.
set_stop_list() {
  local role
  stop_list=()
  if [ -z "${1// /}" ]; then
    while IFS= read -r role; do stop_list+=("$role"); done < <(app_roles_of compose_cur)
    stop_roles_log="all"
    return 0
  fi
  for role in $1; do
    if [[ "$all_services" != *" ${role} "* ]]; then
      err "This release can't update from ${UPD_FROM} automatically (it stops '${role}', which ${UPD_FROM} doesn't have)."
      return 1
    fi
    if [[ "$active_services" == *" ${role} "* ]]; then
      stop_list+=("$role")
    fi
  done
  stop_roles_log="$(echo "$1" | tr -s ' ' ',' | sed -E 's/^,//; s/,$//')"
}

# Prints the services of compose function $1 for the active profiles, without its migration service.
services_without_migrations() {
  "$1" config --services | grep -vxE 'migrations|migrate' || true
}

# Prints "<version> <dirty>" from `migrate version` run with compose function $1 (its migrate image).
db_version() {
  local out line version dirty
  if ! out="$("$1" run --rm --no-deps -T migrate ./player-pulse migrate version 2>&1)"; then
    err "Reading the database version failed:"
    printf '%s\n' "$out" | tail -n 20 >&2
    return 1
  fi
  line="$(printf '%s\n' "$out" | grep '"msg":"current version"' | tail -n1 || true)"
  version="$(sed -nE 's/.*"version":([0-9]+).*/\1/p' <<< "$line")"
  dirty="$(sed -nE 's/.*"dirty":(true|false).*/\1/p' <<< "$line")"
  if [ -z "$version" ] || [ -z "$dirty" ]; then
    err "Couldn't read the database version from:"
    printf '%s\n' "$out" | tail -n 20 >&2
    return 1
  fi
  echo "$version $dirty"
}

# Prints the JSON string value of key $2 in the one-line JSON $1 (escapes for ", \ and <, >, & undone), or
# nothing. A key name can't match inside a string value: its quotes are escaped there.
json_string() {
  sed -nE "s/.*\"$2\":\"(([^\"\\\\]|\\\\.)*)\".*/\\1/p" <<< "$1" |
    sed -e 's/\\u003c/</g' -e 's/\\u003e/>/g' -e 's/\\u0026/\&/g' -e 's/\\"/"/g' -e 's/\\\\/\\/g'
}

# Prints the whole-number value of key $2 in the one-line JSON $1, or nothing.
json_number() {
  sed -nE "s/.*\"$2\":([0-9]+)[,}].*/\\1/p" <<< "$1"
}

# Reads the database state and the migration plan with `migrate status --json` of compose function $1 (its
# migrate image, 1.8.0 or newer) and sets MS_*. stdout is one JSON line (Go's json.Marshal, fixed keys); stderr
# (JSON logs) goes to the run log, and to the screen on a failure. Returns 1 after printing why when the command
# fails or a field is missing.
migrate_status() {
  local out json rc=0 errlog="${STAGE}/migrate-status.log" entries="" entry first=false ok=true role roles all=false
  local version note
  out="$("$1" run --rm --no-deps -T migrate ./player-pulse migrate status --json 2> "$errlog" < /dev/null)" || rc=$?
  json="$(printf '%s\n' "$out" | grep -E '^\{' | tail -n1 || true)"
  MS_DB="$(json_number "$json" db_version)"
  MS_DIRTY="$(sed -nE 's/.*"dirty":(true|false)[,}].*/\1/p' <<< "$json")"
  MS_LATEST="$(json_number "$json" binary_latest)"
  MS_STATE="$(json_string "$json" state)"
  MS_STOP_FROM="$(json_number "$json" stop_from)"
  MS_STOP_FROM="${MS_STOP_FROM:-0}"
  MS_STOP_NOTES=""
  MS_STOP_ROLES=""
  if (( MS_STOP_FROM > 0 )); then
    # every pending stop migration: {"version":N,"roles":[...],"note":"..."}. The roles to stop are the union of
    # their roles (one with [] = every app role): migrate up runs all of them, the later ones included.
    entries="$(grep -oE '\{"version":[0-9]+,"roles":(\[[^]]*\]|null),"note":"([^"\\]|\\.)*"\}' <<< "$json" || true)"
    while IFS= read -r entry; do
      [ -n "$entry" ] || continue
      version="$(json_number "$entry" version)"
      [ "$version" != "$MS_STOP_FROM" ] || first=true
      note="$(json_string "$entry" note)"
      [ -z "$note" ] || MS_STOP_NOTES+="${MS_STOP_NOTES:+$'\n'}Migration ${version} ${note}."
      roles="$(sed -nE 's/.*"roles":\[([^]]*)\].*/\1/p' <<< "$entry" | tr -d '"' | tr ',' ' ')"
      [ -n "${roles// /}" ] || all=true
      for role in $roles; do
        [[ "$role" =~ ^[a-z0-9_-]+$ ]] || ok=false
        [[ " ${MS_STOP_ROLES} " == *" ${role} "* ]] || MS_STOP_ROLES+="${MS_STOP_ROLES:+ }${role}"
      done
    done <<< "$entries"
    [ "$first" = true ] || ok=false
    [ "$all" = false ] || MS_STOP_ROLES=""
  fi
  if [ "$rc" -ne 0 ] || [ -z "$MS_DB" ] || [ -z "$MS_DIRTY" ] || [ -z "$MS_LATEST" ] ||
    [[ " empty behind current ahead dirty " != *" ${MS_STATE:-x} "* ]] || [ "$ok" = false ]; then
    tail -n 20 "$errlog" >&2 2>/dev/null || true
    if [ "$rc" -ne 0 ]; then
      err "Reading the database state with the new image failed (player-pulse migrate status, exit ${rc}):"
    else
      err "Couldn't read the database state from the output of player-pulse migrate status:"
    fi
    printf '%s\n' "$out" | tail -n 20 >&2
    [ "$rc" -eq 0 ] || [ "$rc" -eq 1 ] || err "This script called the tool wrongly: send this output to support."
    return 1
  fi
  [ -z "$RUN_LOG" ] || cat "$errlog" >> "$RUN_LOG" 2>/dev/null || true
}

# Runs `migrate up [--to $1] --json` with the staged image and sets MU_*. A migration that runs for minutes must
# not die with the terminal: HUP is ignored while it runs (the compose client and everything it starts inherit
# that), its logs (stderr) go to ${STAGE}/migrate.log and are printed when it ends, and the result (stdout, one
# JSON line) to ${STAGE}/migrate.json. Output that doesn't parse counts as a failure (MU_RC 1, MU_STATE empty).
# So does an `after` below $2, the version the database was at before this step: migrate up reports 0 when it
# fails before it reads the version (connect, ping), which says nothing about the database.
migrate_up() {
  local args=(./player-pulse migrate up) json floor="${2:-0}"
  [ -z "$1" ] || args+=(--to "$1")
  args+=(--json)
  trap '' HUP
  MU_RC=0
  compose_staged run --rm --no-deps -T migrate "${args[@]}" > "${STAGE}/migrate.json" 2> "${STAGE}/migrate.log" < /dev/null || MU_RC=$?
  trap on_signal HUP
  cat "${STAGE}/migrate.log" || true
  json="$(grep -E '^\{' "${STAGE}/migrate.json" | tail -n1 || true)"
  MU_STATE="$(json_string "$json" state)"
  MU_AFTER="$(json_number "$json" after)"
  MU_CLEANED="$(sed -nE 's/.*"cleaned":\[([0-9,]*)\].*/\1/p' <<< "$json" | tr ',' ' ')"
  MU_ERROR="$(json_string "$json" error)"
  if [[ " current ahead partial dirty failed " != *" ${MU_STATE:-x} "* ]] || [ -z "$MU_AFTER" ]; then
    MU_STATE=""
    MU_AFTER=""
    err "Couldn't read the result of player-pulse migrate up (exit ${MU_RC}). Its output:"
    tail -n 20 "${STAGE}/migrate.json" >&2 || true
    [ "$MU_RC" -eq 0 ] || [ "$MU_RC" -eq 1 ] || err "This script called the tool wrongly: send this output to support."
    [ "$MU_RC" -ne 0 ] || MU_RC=1
  elif (( MU_AFTER < floor )); then
    err "player-pulse migrate up (exit ${MU_RC}) reported version ${MU_AFTER}, below the version the database was at (${floor}): the state of the database is unknown."
    MU_STATE=""
    MU_AFTER=""
    [ "$MU_RC" -ne 0 ] || MU_RC=1
  fi
}

# Prints the app roles of compose function $1 comma-separated, for --roles; with $2 = no-whatsapp all but
# whatsapp.
app_roles_csv() {
  if [ "${2:-}" = no-whatsapp ]; then
    app_roles_of "$1" | grep -vx whatsapp | paste -sd, - || true
  else
    app_roles_of "$1" | paste -sd, - || true
  fi
}

# Prints the .env key that holds the copies of app role $1 (api → API_COPIES).
copies_key() { echo "$(tr '[:lower:]' '[:upper:]' <<< "$1")_COPIES"; }

# Prints the copies of app role $1 from .env as written there; unset or empty is compose's default, 1.
copies_of() {
  local value
  value="$(env_value "$(copies_key "$1")")"
  echo "${value:-1}"
}

# Prints the .env keys of the host ports app role $1 publishes, one per copy each.
role_port_keys() {
  case "$1" in
    api) echo "API_PORT" ;;
    connector) echo "CONNECTOR_PORT" ;;
    webhooks) echo "WEBHOOKS_PORT ADAPTER_VOISO_PORT ADAPTER_SMS_RETAIL_PORT ADAPTER_INTERCOM_PORT" ;;
    *) ;;
  esac
}

# Prints "FIRST LAST", the host ports .env key $1 holds: one port, or a range A-B. Unset or empty is the compose
# default $2, one port. Prints nothing when the value is neither, or not within 1-65535, low to high.
port_span() {
  local value first last
  value="$(env_value "$1")"
  value="${value:-$2}"
  if [[ "$value" =~ ^[0-9]{1,5}$ ]]; then
    first=$((10#$value)); last=$first
  elif [[ "$value" =~ ^([0-9]{1,5})-([0-9]{1,5})$ ]]; then
    first=$((10#${BASH_REMATCH[1]})); last=$((10#${BASH_REMATCH[2]}))
  else
    return 0
  fi
  if [ "$first" -ge 1 ] && [ "$last" -le 65535 ] && [ "$first" -le "$last" ]; then
    echo "$first $last"
  fi
  return 0
}

# Prints the compose default of host port key $1.
port_default() {
  case "$1" in
    API_PORT) echo 8000 ;;
    CONNECTOR_PORT) echo 8001 ;;
    WEBHOOKS_PORT) echo 8002 ;;
    ADAPTER_VOISO_PORT) echo 8003 ;;
    ADAPTER_SMS_RETAIL_PORT) echo 8004 ;;
    ADAPTER_INTERCOM_PORT) echo 8005 ;;
    FRONTEND_PORT) echo 3000 ;;
    SUPERADMIN_PORT) echo 3001 ;;
    GRAFANA_PORT) echo 3002 ;;
    *) ;;
  esac
}

# The app roles that have a <ROLE>_COPIES key in .env (Settled 1).
COPIES_ROLES="api connector webhooks worker import whatsapp"

# Step 6, once the new keys are in .env and before the images: every <ROLE>_COPIES is a whole number from 1 to
# 20 without a leading zero (preflight.sh's rule), each port key of an app role the new version starts holds
# exactly as many ports as copies (a spare port of a range stays free for any local user, and the proxy sends
# requests to it), and no two port keys share a port. Any of these would fail the new version at the switch,
# with the old one already stopped, or put a port with no copy behind it into the proxy. Dies once, naming every
# bad key. Without an unfinished plan it also drops the unpacked stage, as the other stops of step 5 do: the
# re-run unpacks it again, and the free-space check of an offline bundle must not count it as used.
check_copies() {
  local role key copies value services state span first last width want highest start suggest shown i j floor=0
  local -a problems=() pkeys=() pfrom=() pto=() pwant=() pshown=() pcopies=()
  local fresh=false
  state="$(plan_state_text)"
  if [ -z "$state" ]; then
    fresh=true
    state="The running version was not touched (new keys in .env don't affect it)."
  fi
  # The copies first, from the fixed list: compose refuses to read its file with one of these wrong (even for a
  # role whose profile is off), so the services can't be listed until they are fixed.
  for role in $COPIES_ROLES; do
    copies="$(copies_of "$role")"
    { [[ "$copies" =~ ^[1-9][0-9]?$ ]] && [ "$copies" -le 20 ]; } ||
      problems+=("$(copies_key "$role")=${copies} is not a number of copies of ${role}: a whole number from 1 to 20, no leading zero.")
  done
  if [ ${#problems[@]} -eq 0 ]; then
    services="$(compose_staged config --services)" ||
      die "Reading the services of ${VERSION} with this .env failed (see the error above)." "$state" \
        "Fix .env, then re-run the same command."
    # Every host port key of a service the new version starts, with the number of ports it must hold: one per
    # copy for an app role, one for the frontend, the super admin panel and Grafana.
    while IFS= read -r role; do
      [ -n "$role" ] || continue
      case "$role" in
        frontend) key="FRONTEND_PORT" ;;
        superadmin) key="SUPERADMIN_PORT" ;;
        grafana) key="GRAFANA_PORT" ;;
        *)
          [[ "$NOT_APP_ROLES" == *" ${role} "* ]] && continue
          key=""
          ;;
      esac
      if [ -n "$key" ]; then
        copies=1
      else
        copies="$(copies_of "$role")"
      fi
      for key in ${key:-$(role_port_keys "$role")}; do
        value="$(env_value "$key")"
        shown="${key}=${value}"
        [ -n "$value" ] || shown="${key} (not set: the default $(port_default "$key"))"
        span="$(port_span "$key" "$(port_default "$key")")"
        if [ -z "$span" ]; then
          problems+=("${shown} is not a port or a range of ports (like 8100-8101), from 1 to 65535, low to high.")
          continue
        fi
        pkeys+=("$key"); pfrom+=("${span% *}"); pto+=("${span#* }"); pwant+=("$copies"); pshown+=("$shown")
        case "$role" in
          frontend|superadmin|grafana) pcopies+=("") ;;
          *) pcopies+=("$(copies_key "$role")") ;;
        esac
      done
    done <<< "$services"
    # One port per copy, exactly: a spare port of the range stays free for any local user, and the proxy sends
    # requests to every port of it. A longer range shrinks to its first ports (no new overlap); a shorter one
    # moves past the highest port any other key uses.
    for ((i = 0; i < ${#pkeys[@]}; i++)); do
      first="${pfrom[i]}"; last="${pto[i]}"; want="${pwant[i]}"
      width=$((last - first + 1))
      [ "$width" -ne "$want" ] || continue
      if [ "$width" -gt "$want" ]; then
        suggest="$first"
        [ "$want" -eq 1 ] || suggest="${first}-$((first + want - 1))"
      else
        # past the ranges suggested for the keys before it too, so applying all of them leaves no overlap
        highest="$floor"
        for ((j = 0; j < ${#pkeys[@]}; j++)); do
          if [ "$j" -ne "$i" ] && [ "${pto[j]}" -gt "$highest" ]; then highest="${pto[j]}"; fi
        done
        start=$((highest + 1))
        suggest=""
        if [ $((start + want - 1)) -le 65535 ]; then
          floor=$((start + want - 1))
          suggest="$start"
          [ "$want" -eq 1 ] || suggest="${start}-$((start + want - 1))"
        fi
      fi
      if [ -z "${pcopies[i]}" ]; then
        problems+=("${pshown[i]} is a range of ${width} ports, but ${pkeys[i]} takes one port. Set ${pkeys[i]}=${suggest}.")
      elif [ "$width" -gt "$want" ]; then
        problems+=("${pshown[i]} holds ${width} ports, but ${pcopies[i]}=${want} binds exactly ${want}: a port of the range with no copy behind it stays free for any local user, and the proxy sends requests to it. Set ${pkeys[i]}=${suggest}, or raise ${pcopies[i]}.")
      else
        problems+=("${pshown[i]} is too few ports for ${pcopies[i]}=${want}: each copy needs its own host port. Set ${pkeys[i]}=${suggest:-<${want} free ports>} (ports no other key uses), or lower ${pcopies[i]}.")
      fi
    done
    for ((i = 0; i < ${#pkeys[@]}; i++)); do
      for ((j = i + 1; j < ${#pkeys[@]}; j++)); do
        if [ "${pfrom[i]}" -le "${pto[j]}" ] && [ "${pfrom[j]}" -le "${pto[i]}" ]; then
          problems+=("${pshown[i]} and ${pshown[j]} share ports: every port must be different.")
        fi
      done
    done
  fi
  [ ${#problems[@]} -eq 0 ] && return 0
  err "${VERSION} can't start with this .env:"
  for value in "${problems[@]}"; do
    err "  - ${value}"
  done
  # Nothing changed yet: put the .env from before this run back and drop the copy, so the re-run (after the fix)
  # takes a fresh .env.pre-<version> and a later rollback doesn't bring the bad values back.
  if [ "$fresh" = true ] && [ -f ".env.pre-${VERSION}" ]; then
    if cp -p ".env.pre-${VERSION}" .env; then
      rm -f ".env.pre-${VERSION}"
    else
      err "Could not put the .env from before this run back; it is in .env.pre-${VERSION} (cp -p .env.pre-${VERSION} .env)."
    fi
  fi
  # No plan: nothing of this update is kept, so drop the unpacked stage too (the re-run unpacks it again).
  if [ "$fresh" = true ] && [ -n "$STAGE" ]; then
    rm -rf "$STAGE"
  fi
  die "$state" "Fix .env, then re-run the same command."
}

# Step 12: fails after naming each app role of the installed compose file with fewer healthy containers than
# its copies ("api: 1 of 2 copies is healthy"). $1: the container ids of `compose ps -q`, one per line.
copies_healthy() {
  local ids="$1" states="" role want have rc=0
  if [ -n "$ids" ]; then
    # shellcheck disable=SC2086
    states="$(docker inspect -f '{{index .Config.Labels "com.docker.compose.service"}} {{.State.Status}} {{if .State.Health}}{{.State.Health.Status}}{{else}}-{{end}}' $ids 2>/dev/null || true)"
  fi
  while IFS= read -r role; do
    [ -n "$role" ] || continue
    want="$(copies_of "$role")"
    # a continued switch skips check_copies: a value compose rejects never got this far, so count one
    [[ "$want" =~ ^[0-9]+$ ]] || want=1
    have="$(awk -v r="$role" '$1 == r && $2 == "running" && ($3 == "healthy" || $3 == "-") { n++ } END { print n + 0 }' <<< "$states")"
    if (( have < want )); then
      err "${role}: ${have} of ${want} copies $([ "$have" = 1 ] && echo is || echo are) healthy"
      rc=1
    fi
  done < <(app_roles_of compose_cur)
  return "$rc"
}

# Step 14: tells the new version about the restore point $1, when it is a dump this update wrote, so the System
# page lists it (contract 6). Its start time comes from the file name, its size from the file: a continued update
# needs nothing in its plan. Any failure, an image without the subcommand included, is one warning.
record_restore_point() {
  local file="$1" stamp started size
  [[ "$file" == "${BACKUP_DIR}/pre-update-"*.dump ]] && [ -f "$file" ] || return 0
  stamp="${file%.dump}"
  stamp="${stamp##*-}"
  size="$(wc -c < "$file" | tr -d '[:space:]' || true)"
  # the size first: each =~ overwrites BASH_REMATCH
  if [[ "$size" =~ ^[0-9]+$ ]] && [[ "$stamp" =~ ^([0-9]{4})([0-9]{2})([0-9]{2})T([0-9]{2})([0-9]{2})([0-9]{2})Z$ ]]; then
    started="${BASH_REMATCH[1]}-${BASH_REMATCH[2]}-${BASH_REMATCH[3]}T${BASH_REMATCH[4]}:${BASH_REMATCH[5]}:${BASH_REMATCH[6]}Z"
    if run_tool compose_cur backup record --kind pre_update --started-at "$started" --size-bytes "$size"; then
      return 0
    fi
  fi
  err "Warning: the restore point ${file} is there, but the System page won't show it."
  err "  The dump is usable for a restore as is. To list it on the System page later, run:"
  err "  $(compose_hint) run --rm tools ./player-pulse backup record --kind pre_update --started-at ${started:-<time>} --size-bytes ${size:-<bytes>}"
}

# run_in_service <compose fn> <service> <args…>: runs ./player-pulse <args> in that service of compose function
# $1. stdout is the human report: on the screen and, through the tee, in the run log. stderr (JSON log lines, and
# Docker Compose's own messages) goes to the run log only; on an exit code other than 0 or 3 its last 20 lines are
# printed too, so a stop always shows its reason. Returns the tool's exit code; bash never parses the report.
run_in_service() {
  local compose="$1" service="$2" rc=0 errlog
  shift 2
  errlog="$(mktemp)"
  "$compose" run --rm --no-deps -T "$service" ./player-pulse "$@" 2> "$errlog" < /dev/null || rc=$?
  [ -z "$RUN_LOG" ] || cat "$errlog" >> "$RUN_LOG" 2>/dev/null || true
  if [ "$rc" -ne 0 ] && [ "$rc" -ne 3 ] && [ -s "$errlog" ]; then
    err "The last lines the ${service} service printed on stderr:"
    tail -n 20 "$errlog" >&2 || true
  fi
  rm -f "$errlog"
  return "$rc"
}

# run_tool <compose fn> <args…>: ./player-pulse <args> in the tools service of compose function $1 (see
# run_in_service).
run_tool() {
  run_in_service "$1" tools "${@:2}"
}

# run_doctor <compose fn> <areas>: doctor in tools for every app role but whatsapp, and, when whatsapp is an app
# role, doctor --only CFG in the whatsapp service itself (its own env holds its database password; tools never
# does; index Settled 12). Returns the worse exit code: any code other than 0/1/3, else 1, else 3, else 0.
run_doctor() {
  local rc=0 wa_rc=0 code
  run_tool "$1" doctor --roles "$(app_roles_csv "$1" no-whatsapp)" --only "$2" || rc=$?
  if [[ ",$(app_roles_csv "$1")," == *",whatsapp,"* ]]; then
    run_in_service "$1" whatsapp doctor --only CFG --roles whatsapp || wa_rc=$?
  fi
  for code in "$rc" "$wa_rc"; do
    case "$code" in
      0 | 1 | 3) ;;
      *) return "$code" ;;
    esac
  done
  if [ "$rc" -eq 1 ] || [ "$wa_rc" -eq 1 ]; then
    return 1
  fi
  if [ "$rc" -eq 3 ] || [ "$wa_rc" -eq 3 ]; then
    return 3
  fi
  return 0
}

# After a rollback to version $1: player-pulse verify with that version's compose (now the installed one), when
# it has the tools service (1.8.0 or newer; 1.7.0 has none and keeps the health wait only). Its tools image is
# that version's, so verify's default target is that version. No --since: a copy start_previous didn't recreate
# started before the rollback and still counts, and PP-VER-002 already fails any copy that reports another
# version. A rollback usually leaves the database ahead of $1 (a live rollback keeps it as it is), and verify's
# PP-VER-003 fails a schema that isn't exactly at the binary's latest migration: verify runs only when that
# version's `migrate status` says current, otherwise the health wait decides. Returns 1 after printing why.
verify_rolled_back() {
  local rc=0 services json state
  services="$(compose_cur --profile tools config --services 2>/dev/null || true)"
  grep -qx tools <<< "$services" || return 0
  json="$(compose_cur run --rm --no-deps -T migrate ./player-pulse migrate status --json 2>> "${RUN_LOG:-/dev/null}" < /dev/null |
    grep -E '^\{' | tail -n1 || true)"
  state="$(json_string "$json" state)"
  if [ "$state" != "current" ]; then
    say "Skipping player-pulse verify: the database isn't exactly at the schema of $1 (state: ${state:-unknown};"
    say "a rollback can keep newer migrations), and verify fails any other schema. The health wait passed."
    return 0
  fi
  say "Checking that every role runs $1 (player-pulse verify)..."
  run_tool compose_cur verify --roles "$(app_roles_csv compose_cur)" || rc=$?
  case "$rc" in
    0 | 3) return 0 ;;
    1) err "Not every role reports $1 (see the verify report above)." ;;
    *) err "update.sh called verify wrongly (exit ${rc}): send this output to support." ;;
  esac
  return 1
}

utc_now() { date -u +%Y-%m-%dT%H:%M:%SZ; }

# Prints field $2 of an .update_log line $1 (key=value pairs).
log_field() {
  sed -nE "s/.* $2=([^ ]*).*/\1/p" <<< " $1"
}

# The commands that bring back the restore point $1 (a dump path, or a PITR time), printed on a failure that
# leaves the database in between two versions.
print_restore_steps() {
  local restore="$1" roles db_user db_name
  err ""
  err "To get back to the state before the update:"
  if [[ "$restore" == "${BACKUP_DIR}/"* ]]; then
    roles="$(app_roles_of compose_cur 2>/dev/null | tr '\n' ' ' || true)"
    db_user="$(env_value DB_USER)"
    db_name="$(env_value DB_NAME)"
    # the database is dropped and created again from the dump: a restore over it would keep the tables and
    # columns the new migrations added, and a later update would fail on them
    err "  1. Stop the app and replace the database with the restore point taken before the migrations:"
    err "     $(compose_hint) stop ${roles}"
    err "     $(compose_hint) exec -T postgres dropdb --force -U ${db_user} ${db_name}"
    err "     $(compose_hint) exec -T postgres pg_restore --create -U ${db_user} -d postgres < ${restore}"
  elif [ "$restore" = "own-snapshot" ]; then
    err "  1. Restore the snapshot of this server's disk you took before the update."
  else
    err "  1. Restore the database with your provider's point-in-time recovery to ${restore} (UTC)."
    err "     If the provider restores into a new database, point DB_HOST (and DB_PORT, DB_CA_CERT) in .env"
    err "     at it: the rollback keeps the database settings of .env."
  fi
  err "  2. Then run: ./update.sh --rollback"
  err "  Details: ${GUIDE_BACKUPS}"
}

# ── Saved plan ──────────────────────────────────────────────────────────────────────────────────────────────

# Prints field $1 of the saved plan.
plan_field() {
  [ -f "$PLAN_FILE" ] || return 0
  log_field "$(head -n1 "$PLAN_FILE")" "$1"
}

# Saves the plan: phase (migrate | switch), from, to, mode, db_before, db_after, stop_from, stop_roles,
# migrate_s, restore.
write_plan() {
  printf 'phase=%s from=%s to=%s mode=%s db_before=%s db_after=%s stop_from=%s stop_roles=%s migrate_s=%s restore=%s\n' \
    "$@" > "${PLAN_FILE}.tmp"
  mv "${PLAN_FILE}.tmp" "$PLAN_FILE"
}

# Prints what an earlier, unfinished attempt of the update to $VERSION left behind, from the saved plan; prints
# nothing when there is no such plan (then nothing was changed).
plan_state_text() {
  local roles
  [ -f "$PLAN_FILE" ] && [ "$(plan_field to)" = "$VERSION" ] || return 0
  if [ "$(plan_field phase)" = "switch" ]; then
    printf 'An earlier attempt left this update unfinished: the database is already updated, the switch to %s is not done.' "$VERSION"
  elif [ "$(plan_field mode)" = "stopped" ]; then
    roles="$(plan_field stop_roles)"
    [ "$roles" != "all" ] || roles="the CRM"
    printf 'An earlier attempt left this update unfinished: %s stopped for it, and the database may be partly migrated.' "${roles//,/, }"
  else
    printf 'An earlier attempt left this update unfinished: %s keeps serving, and the database may be partly migrated.' "$(plan_field from)"
  fi
}

# Succeeds when .update/previous/ holds the files of version $1.
previous_holds() {
  [ -s "${PREVIOUS_DIR}/${BUNDLE_VERSION_FILE}" ] &&
    [ "$(head -n1 "${PREVIOUS_DIR}/${BUNDLE_VERSION_FILE}" | tr -d '[:space:]')" = "$1" ]
}

# Records the update from $1 to $VERSION: .version_history gets $1 first when its last line isn't $1 (an
# install never updated before has no history), then $VERSION; .bundle_version gets $VERSION.
record_version() {
  local from="$1" last=""
  if [ -s "$VERSION_HISTORY_FILE" ]; then
    [ -z "$(tail -c1 "$VERSION_HISTORY_FILE")" ] || echo >> "$VERSION_HISTORY_FILE"
    last="$(tail -n1 "$VERSION_HISTORY_FILE" | tr -d '[:space:]')"
  fi
  [ "$last" = "$from" ] || echo "$from" >> "$VERSION_HISTORY_FILE"
  echo "$VERSION" >> "$VERSION_HISTORY_FILE"
  echo "$VERSION" > "$BUNDLE_VERSION_FILE"
}

# Prints KEY=value for every database connection key whose value in .env differs from the one in env file $1.
db_connection_changes() {
  local key
  for key in $DB_CONNECTION_KEYS; do
    [ "$(env_value "$key")" = "$(env_value "$key" "$1")" ] || echo "${key}=$(env_value "$key")"
  done
}

# Says which database the previous version starts against once .env is restored from env file $1.
say_rollback_database() {
  local changes host
  changes="$(db_connection_changes "$1")"
  host="$(env_value DB_HOST)"
  if [ -n "$host" ]; then
    say "The previous version starts against the database at DB_HOST=${host} (DB_PORT=$(env_value DB_PORT))."
  else
    say "The previous version starts against the bundled database container."
  fi
  if [ -n "$changes" ]; then
    say "These database settings of .env differ from the .env saved before the update; they are kept:"
    say "  ${changes//$'\n'/, }"
  fi
}

# Puts env file $1 (the .env saved before the update) back as .env, keeping the database connection settings
# of the current .env.
restore_env_from() {
  local pre="$1" changes line tmp
  changes="$(db_connection_changes "$pre")"
  tmp="$(mktemp ./.env.XXXXXX)"
  cat "$pre" > "$tmp"
  chmod 600 "$tmp"
  mv "$tmp" .env
  while IFS= read -r line; do
    if [ -n "$line" ]; then
      set_env_value "${line%%=*}" "${line#*=}"
    fi
  done <<< "$changes"
}

# Rotates the restore points: keeps the 2 newest pre-update dumps and the one named $1 (the one the last
# update's log line names). Runs only after a successful update, so a failed or interrupted attempt never
# removes the dump taken before its first try.
rotate_dumps() {
  local keep="$1" old
  # shellcheck disable=SC2012
  # no dump at all (managed database, first --own-snapshot update) makes ls fail: pipefail must not stop the update
  ls -1t "$BACKUP_DIR"/pre-update-*.dump 2>/dev/null | tail -n +3 | while IFS= read -r old; do
    [ "$old" = "$keep" ] || rm -f -- "$old"
  done || true
}

# Prints the commands that finish putting the previous version back by hand; $1 is the version being left.
print_manual_rollback() {
  local services
  services="$(services_without_migrations compose_prev 2>/dev/null | tr '\n' ' ' || true)"
  err "Finish it by hand, in ${PWD}:"
  err "  cp -Rp ${PREVIOUS_DIR}/. ."
  err "  cp -p .env.pre-$1 .env    (if that file is still there)"
  err "  $(compose_hint) up -d --no-deps --wait --remove-orphans ${services}"
}

# What a stop at the current phase (unexpected error or Ctrl-C) leaves behind, and the next command.
phase_message() {
  local state
  case "$PHASE" in
    plan)
      [ -z "$STAGE" ] || rm -rf "$STAGE"
      err "Nothing was changed. Re-run: ./update.sh ${VERSION}"
      ;;
    env|images|restore)
      err "The running version was not touched (new keys in .env don't affect it; the old .env is in .env.pre-${VERSION})."
      err "Re-run: ./update.sh ${VERSION}"
      ;;
    roles)
      err "The database roles may be partly updated; roles are only added, so ${UPD_FROM} keeps working."
      err "Re-run: ./update.sh ${VERSION}"
      ;;
    stopping)
      err "Some of ${STOP_LIST_TEXT} may be stopped; the database was not changed by this run."
      err "Re-run ./update.sh ${VERSION}, or start them again with: $(compose_hint) up -d --no-deps ${STOP_LIST_TEXT}"
      ;;
    migrate-live)
      err "${UPD_FROM} keeps serving. The database may be partly migrated; ${UPD_FROM} runs on that."
      err "If a migrate container is still running (docker ps), let it finish. Then re-run: ./update.sh ${VERSION}"
      ;;
    migrate-stopped)
      err "${STOP_LIST_TEXT} are stopped, and the database may be partly migrated. The plan of this update is"
      err "saved in ${PLAN_FILE}. If a migrate container is still running (docker ps), let it finish."
      err "Then re-run ./update.sh ${VERSION}: it continues this update."
      err "The restore point taken before the migrations: ${RESTORE_POINT:-none}"
      ;;
    switch)
      err "The switch to ${VERSION} was interrupted. The database is already updated; the files of ${UPD_FROM} are"
      err "kept in ${PREVIOUS_DIR}/. Re-run ./update.sh ${VERSION}: it continues the switch."
      ;;
    autorollback)
      err "The automatic rollback to ${UPD_FROM} was interrupted."
      print_manual_rollback "$VERSION"
      ;;
    post)
      err "${VERSION} is installed and running; only a clean-up step after the update failed. Nothing needs to be rolled back."
      ;;
    rollback-db)
      err "The rollback stopped while the database was being rolled back; ${STOP_LIST_TEXT} are stopped."
      err "Re-run ./update.sh --rollback, or use the restore point:"
      print_restore_steps "$RESTORE_POINT"
      ;;
    rollback-files)
      err "The rollback stopped while the files of the previous version were being put back."
      print_manual_rollback "$ROLLBACK_CURRENT"
      ;;
    *)
      state="$(plan_state_text)"
      if [ -n "$state" ]; then
        err "$state" "The plan of this update is saved in ${PLAN_FILE}. Re-run: ./update.sh ${VERSION}"
      else
        err "Nothing was changed."
      fi
      ;;
  esac
  backup_note
}

on_error() {
  # only the script itself reports, once: not a command substitution or a subshell
  if [ "$BASH_SUBSHELL" -ne 0 ] || [ "$ERR_REPORTED" = true ]; then
    return 0
  fi
  ERR_REPORTED=true
  err ""
  err "Stopped on an unexpected error (update.sh line $1, see above)."
  phase_message
  [ -z "$RUN_LOG" ] || err "The full output of this run is in ${RUN_LOG}."
}

on_signal() {
  trap - INT TERM HUP ERR
  err ""
  err "Interrupted."
  phase_message
  [ -z "$RUN_LOG" ] || err "The full output of this run is in ${RUN_LOG}."
  exit 130
}

# Everything this run prints also goes to .update/update-<UTC>.log, so an SSH session that drops (or a
# scrolled-away terminal) doesn't take the record of what the run did with it. A run handed over from another
# update.sh keeps writing to the log of the first one (PP_UPDATE_RUN_LOG). The 10 newest logs are kept.
start_run_log() {
  local old tee_opts=(-a)
  if [ -n "${PP_UPDATE_RUN_LOG:-}" ]; then
    RUN_LOG="$PP_UPDATE_RUN_LOG"
    return 0
  fi
  RUN_LOG="${UPDATE_DIR}/update-$(date -u +%Y%m%dT%H%M%SZ).log"
  export PP_UPDATE_RUN_LOG="$RUN_LOG"
  # GNU tee keeps writing the file when the terminal goes away (the default is to stop on that error)
  if tee --output-error=warn-nopipe /dev/null < /dev/null > /dev/null 2>&1; then
    tee_opts+=(--output-error=warn-nopipe)
  fi
  exec > >(tee "${tee_opts[@]}" "$RUN_LOG") 2>&1
  TEE_PID=$!
  # shellcheck disable=SC2012
  ls -1t "$UPDATE_DIR"/update-*.log 2> /dev/null | tail -n +11 | while IFS= read -r old; do
    rm -f -- "$old"
  done || true
}

# At exit: removes the temporary roles compose file, then closes the output so the log is complete before the
# shell prompt comes back.
on_exit() {
  rm -f "$ROLES_COMPOSE_FILE"
  [ -z "$DUMP_PARTIAL" ] || rm -f -- "$DUMP_PARTIAL"
  if [ -n "$TEE_PID" ]; then
    exec >&- 2>&-
    wait "$TEE_PID" 2> /dev/null || true
  fi
}

# ── One-time steps (D-62) ──────────────────────────────────────────────────────────────────────────────────
# Each is named step_<version>_<name>, says which version added it and its phase (pre: before the images are
# pulled, switch: at the switch, post: after a healthy switch), and checks the state it changes, so a re-run
# is safe. Each is removed in the first minor released 12 months after the version that added it (D-59).

# Added in 1.8.0, phase pre: the one webhooks service takes over the Mailgun adapter's host port, so a 1.7
# reverse proxy config keeps working unchanged.
step_1_8_0_webhooks_port() {
  local mailgun_port
  grep -q '^WEBHOOKS_PORT=' .env && return 0
  mailgun_port="$(env_value ADAPTER_MAILGUN_PORT)"
  [ -n "$mailgun_port" ] || return 0
  set_env_value WEBHOOKS_PORT "$mailgun_port"
  say "Set WEBHOOKS_PORT=${mailgun_port} in .env (the old Mailgun adapter port), so your reverse proxy config keeps working."
}

# Added in 1.8.0, phase pre: Grafana refuses "Name <addr>" as its sender and restarts forever, so an install
# whose MAIL_SENDER_EMAIL has a display name gets the bare address in ALERT_SMTP_FROM (install.sh does the same).
step_1_8_0_alert_from() {
  local sender
  [ -z "$(env_value ALERT_SMTP_FROM)" ] || return 0
  sender="$(env_value MAIL_SENDER_EMAIL)"
  if [[ "$sender" =~ \<([^\<\>]+)\>[[:space:]]*$ ]]; then
    set_env_value ALERT_SMTP_FROM "${BASH_REMATCH[1]}"
    say "Set ALERT_SMTP_FROM=${BASH_REMATCH[1]} in .env: Grafana needs the sender as a bare address."
  fi
}

# Added in 1.8.0, phase pre (D-66): .env holds the keys without which player data can't be decrypted; it
# must exist somewhere other than this server.
step_1_8_0_env_copy() {
  local answer
  [ -e "$ENV_COPY_FILE" ] && return 0
  say "########################################################################"
  say "# .env holds the encryption keys of your players' data. Without it, the"
  say "# data in the database and in backups can't be decrypted, and nobody,"
  say "# not even support, can recover them. Copy .env off this server to a"
  say "# safe place (a password manager or a secrets vault) before you go on."
  say "########################################################################"
  if [ "$ENV_COPIED" = false ]; then
    if ! interactive; then
      if [ -n "${PP_UPDATE_HANDED_OFF:-}" ]; then
        # the installed update.sh is the older one that handed over: it rejects --env-copied before it hands off
        err "Copy .env off this server. The update.sh installed here is ${PP_UPDATE_HANDED_OFF}'s and doesn't know --env-copied,"
        err "so put this release's script in place first: cp -p ${STAGE}/bundle/update.sh update.sh"
        die "Then re-run with --env-copied: ./update.sh ${VERSION} --env-copied (plus the flags you used). The running version was not touched."
      fi
      die "Copy .env off this server, then re-run with --env-copied. The running version was not touched."
    fi
    if ! read -r -p "Type \"copied\" once .env is copied off this server: " answer || [ "$answer" != "copied" ]; then
      die "Stopped. Copy .env off this server, then re-run the same command. The running version was not touched."
    fi
  fi
  date -u +%Y-%m-%d > "$ENV_COPY_FILE"
  rm -f "$ENV_STALE_FILE"
}

# Added in 1.8.0, phase switch: the adapters and WhatsApp became roles that always run, so their names leave
# COMPOSE_PROFILES.
step_1_8_0_profiles() {
  local profiles kept=() removed=() p
  local -a list
  grep -q '^COMPOSE_PROFILES=' .env || return 0
  profiles="$(env_value COMPOSE_PROFILES | tr -d ' ')"
  IFS=, read -r -a list <<< "$profiles"
  for p in ${list[@]+"${list[@]}"}; do
    [ -n "$p" ] || continue
    case "$p" in
      mailgun|voiso|sms-retail|intercom|whatsapp) removed+=("$p") ;;
      *) kept+=("$p") ;;
    esac
  done
  [ ${#removed[@]} -gt 0 ] || return 0
  set_env_value COMPOSE_PROFILES "$(IFS=,; echo "${kept[*]-}")"
  say "Removed ${removed[*]} from COMPOSE_PROFILES in .env: every integration now runs in the webhooks, worker and whatsapp services."
}

# Added in 1.8.0, phase post (D-64): Valkey replaced the bundled Redis with an empty volume of its own; the
# old Redis volume held only caches.
step_1_8_0_redis_volume() {
  local container health volume
  profile_active bundled-redis || return 0
  container="$(compose_cur ps -q valkey 2>/dev/null || true)"
  [ -n "$container" ] || return 0
  health="$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{end}}' "$container" 2>/dev/null || true)"
  [ "$health" = "healthy" ] || return 0
  volume="$(docker volume ls -q --filter "label=com.docker.compose.project=${PROJECT}" --filter "label=com.docker.compose.volume=redis_data" 2>/dev/null | head -n1 || true)"
  [ -n "$volume" ] || return 0
  if docker volume rm "$volume" > /dev/null; then
    say "The old Redis data (caches) was removed; Valkey started empty."
  else
    err "Warning: couldn't remove the old Redis volume ${volume}; remove it later with: docker volume rm ${volume}"
  fi
}

# Added in 1.8.0, phase post: the 1.7 upgrade pages are gone from the bundle (D-78).
step_1_8_0_obsolete_docs() {
  rm -f docs/upgrading-to-1.7.md docs/upgrading-to-1.7.ru.md
}

# Added in 1.8.0, phase post: the licence moved into the database; 1.8.0 copies LICENSE_KEY from .env on its
# first start only. Print only, on an update from a version before 1.8.0 (update()'s from).
step_1_8_0_licence_note() {
  # 1.8.0-0 sorts before every 1.8.0 pre-release: any 1.7 install, never a 1.8.0-rc
  version_lt "$from" "1.8.0-0" || return 0
  say "The licence now lives in the database: 1.8.0 copied LICENSE_KEY from .env on its first start. Renew or replace it in the super admin panel (Licence); editing .env no longer changes it."
}

run_pre_steps() {
  step_1_8_0_env_copy
}

# Added in 1.8.0, phase pre: Fluent Bit reads container logs from DOCKER_ROOT_DIR. sync_env would add the
# default /var/lib/docker, which is an empty directory on a server with another data-root, so the key gets this
# server's value from docker (install.sh does the same).
step_1_8_0_docker_root() {
  local root
  grep -q '^DOCKER_ROOT_DIR=' .env && return 0
  root="$(docker info -f '{{.DockerRootDir}}' 2>/dev/null || true)"
  [ -n "$root" ] || return 0
  set_env_value DOCKER_ROOT_DIR "$root"
  say "Set DOCKER_ROOT_DIR=${root} in .env (Docker's data directory, where Fluent Bit reads the container logs)."
}

# Added in 1.8.0, phase pre: 1.7's install.sh wrote DB_MAX_CONNS=10, one pool size for every service. 1.8 sizes
# the pool per role (api 10, connector 5, webhooks 4, ...) and the connection budget in the docs assumes those, so
# the 1.7 default is dropped. Another value was set by the admin on purpose and stays (it still overrides every
# role); only a 1.7 install is touched, so a deliberate 10 on a 1.8 install survives later updates.
step_1_8_0_db_max_conns() {
  local installed tmp
  installed="$(installed_version)"
  [ -n "$installed" ] && version_lt "$installed" "1.8.0" || return 0
  [ "$(env_value DB_MAX_CONNS)" = "10" ] || return 0
  tmp="$(mktemp ./.env.XXXXXX)"
  grep -v '^DB_MAX_CONNS=' .env > "$tmp" || true
  chmod 600 "$tmp"
  mv "$tmp" .env
  say "Removed DB_MAX_CONNS=10 from .env (the 1.7 default): each service now has its own pool size, see the connection table in the setup guide."
}

# Added in 1.8.0, phase pre: Fluent Bit's log filter reads COMPOSE_PROJECT_NAME from .env, and with it unset it
# would ship every container on the host. The name compose already derives from this directory is written down
# (the project doesn't change).
step_1_8_0_project_name() {
  [ -z "$(env_value COMPOSE_PROJECT_NAME)" ] || return 0
  set_env_value COMPOSE_PROJECT_NAME "$(project_name)"
  say "Set COMPOSE_PROJECT_NAME=$(project_name) in .env (the project name compose already uses), so the monitoring log filter knows it."
}

# Added in 1.8.0, phase pre (before the switch, so the new worker reads it): an install on its own Postgres has no
# backup service, so BACKUP_NIGHTLY=false keeps worker's pp_backup_nightly_enabled at 0 and the last-dump alert
# quiet. A value the admin set stays.
step_1_8_0_backup_setting() {
  [ -n "$(env_value DB_HOST)" ] || return 0
  grep -q '^BACKUP_NIGHTLY=' .env && return 0
  set_env_value BACKUP_NIGHTLY false
  say "Set BACKUP_NIGHTLY=false in .env: your own Postgres has no nightly backup, so no backup alert fires."
}

# Added in 1.8.0, phase post: the bundled database gets the nightly backup by default. Print only, on an update
# from a version before 1.8.0 (update()'s from) with the bundled database and no BACKUP_NIGHTLY in .env.
step_1_8_0_backup_note() {
  version_lt "$from" "1.8.0-0" || return 0
  profile_active bundled-db || return 0
  grep -q '^BACKUP_NIGHTLY=' .env && return 0
  say "The bundled database is now backed up every night at 03:00 UTC to your S3 bucket (docs/backups.md, Nightly backup). Set BACKUP_NIGHTLY=false in .env if you take your own backups."
}

run_pre_env_steps() {
  step_1_8_0_project_name
  step_1_8_0_webhooks_port
  step_1_8_0_alert_from
  step_1_8_0_docker_root
  step_1_8_0_db_max_conns
  step_1_8_0_backup_setting
}

run_switch_steps() {
  step_1_8_0_profiles
}

run_post_steps() {
  step_1_8_0_redis_volume
  step_1_8_0_obsolete_docs
  step_1_8_0_licence_note
  step_1_8_0_backup_note
}

# ── --check ─────────────────────────────────────────────────────────────────────────────────────────────────
# Read-only: the installed version and the latest release (GitHub's "latest" never is a pre-release).
check_for_update() {
  local current latest
  current="$(installed_version)"
  latest="$(curl -sf "${CURL_CONNECT_OPTS[@]}" --max-time 15 "https://api.github.com/repos/${REPO}/releases/latest" 2>/dev/null | grep '"tag_name"' | head -n1 | sed -E 's/.*"tag_name": *"v?([^"]+)".*/\1/' || true)"
  if [ -z "$latest" ] || ! valid_version "$latest"; then
    die "Could not reach GitHub to check the latest release (gave up after 15 s). Nothing was changed." \
      "Check that this server may reach api.github.com (firewall, proxy). Without internet, watch the releases from another machine and update with --offline."
  fi
  if [ -z "$current" ]; then
    say "Can't tell which bundle is installed: there is no ${BUNDLE_VERSION_FILE}. The latest release is ${latest}."
  else
    say "Currently installed: ${current}"
    if version_lt "$current" "$latest"; then
      say "A newer version is available: ${latest}"
      say "Run: ./update.sh ${latest}"
    else
      say "You're up to date."
    fi
  fi
  say "Follow new releases: GitHub -> Watch -> Custom -> Releases on https://github.com/${REPO}"
  exit 0
}

# ── Disk space ──────────────────────────────────────────────────────────────────────────────────────────────

# Prints the free KB on the disk that holds path $1.
avail_kb_of() { df -Pk "$1" 2>/dev/null | awk 'NR == 2 { print $4 }' || true; }

# Prints the name of the disk (file system) that holds path $1: two paths on one disk share their free space.
fs_of() { df -Pk "$1" 2>/dev/null | awk 'NR == 2 { print $1 }' || true; }

# The offline bundle is unpacked into the install dir, and its images.tar alone is about the size of the file:
# stop before the extraction fills the disk (a full root disk breaks sshd and journald, not just this update).
check_offline_space() {
  local size_kb avail need_kb state
  size_kb=$(( $(wc -c < "$OFFLINE_FILE") / 1024 ))
  need_kb=$(( size_kb * 11 / 10 + 102400 ))
  avail="$(avail_kb_of .)"
  if [[ "$avail" =~ ^[0-9]+$ ]] && (( avail < need_kb )); then
    state="$(plan_state_text)"
    die "Not enough free disk space in ${PWD} to unpack the offline bundle: $(( avail / 1024 )) MB free, $(( need_kb / 1024 )) MB needed." \
      "Free some space (the bundle is unpacked into ${UPDATE_DIR}/), then re-run the same command. ${state:-Nothing was changed.}"
  fi
}

# ── Step 2: fetch and verify ────────────────────────────────────────────────────────────────────────────────

# Succeeds when SHA256SUMS in the stage directory has a line for file $1 and that file matches it.
check_sum() {
  local name="$1" line
  line="$(awk -v f="$name" '$2 == f || $2 == "*" f' "${STAGE}/SHA256SUMS" | head -n1)"
  [ -n "$line" ] || { err "SHA256SUMS has no line for ${name}."; return 1; }
  (cd "$STAGE" && printf '%s\n' "$line" | sha256sum -c --quiet -)
}

verify_stage() {
  local archive="player-pulse-${VERSION}.tar.gz"
  check_sum "$archive" || return 1
  if [ -n "$OFFLINE_FILE" ]; then
    check_sum images.tar || return 1
  fi
}

fetch_stage() {
  local archive="player-pulse-${VERSION}.tar.gz" base="https://github.com/${REPO}/releases/download/v${VERSION}" sub
  rm -rf "$STAGE"
  mkdir -p "$STAGE"
  if [ -n "$OFFLINE_FILE" ]; then
    say "Unpacking the offline bundle ${OFFLINE_FILE}..."
    tar -xf "$OFFLINE_FILE" -C "$STAGE" || return 1
    # a bundle packed with a top directory: use its content
    if [ ! -e "${STAGE}/SHA256SUMS" ]; then
      sub="$(find "$STAGE" -mindepth 1 -maxdepth 1 -type d | head -n1)"
      [ -n "$sub" ] && [ -e "${sub}/SHA256SUMS" ] || { err "The offline bundle has no SHA256SUMS."; return 1; }
      mv "$sub"/* "$STAGE"/ || return 1
      rmdir "$sub" 2>/dev/null || true
    fi
    [ -e "${STAGE}/${archive}" ] || { err "The offline bundle has no ${archive}: it isn't the bundle of ${VERSION}."; return 1; }
  else
    say "Downloading the ${VERSION} release archive..."
    curl -fsSL --retry 3 "${CURL_DOWNLOAD_OPTS[@]}" -o "${STAGE}/${archive}" "${base}/${archive}" || { err "Download of ${base}/${archive} failed."; return 1; }
    curl -fsSL --retry 3 "${CURL_DOWNLOAD_OPTS[@]}" -o "${STAGE}/SHA256SUMS" "${base}/SHA256SUMS" || { err "Download of ${base}/SHA256SUMS failed."; return 1; }
  fi
  say "Checking checksums..."
  verify_stage || return 1
  mkdir -p "${STAGE}/bundle"
  tar -xpzf "${STAGE}/${archive}" -C "${STAGE}/bundle" --strip-components=1 --no-same-owner || return 1
}

# Checks the extracted bundle is the release asked for.
check_bundle() {
  local manifest="${STAGE}/bundle/${RELEASE_FILE}" v
  [ -f "$manifest" ] && [ -f "${STAGE}/bundle/${COMPOSE_FILE}" ] && [ -f "${STAGE}/bundle/update.sh" ] || {
    err "The ${VERSION} archive is missing ${RELEASE_FILE}, ${COMPOSE_FILE} or update.sh."
    return 1
  }
  v="$(manifest_value "$manifest" BUNDLE_VERSION)"
  [ "$v" = "$VERSION" ] || { err "The archive says it is bundle '${v}', not ${VERSION}."; return 1; }
}

# ── Step 3: hand-off ────────────────────────────────────────────────────────────────────────────────────────
# Runs the target release's own update.sh from the verified archive, so its steps run, including ones this
# script doesn't know.
hand_off_if_needed() {
  local staged="${STAGE}/bundle/update.sh" staged_version
  [ -z "${PP_UPDATE_HANDED_OFF:-}" ] || return 0
  staged_version="$(sed -n 's/^SCRIPT_BUNDLE_VERSION="\(.*\)"$/\1/p' "$staged" | head -n1)"
  [ "$staged_version" != "$SCRIPT_BUNDLE_VERSION" ] || return 0
  if ! bash -n "$staged" 2>/dev/null; then
    rm -rf "$STAGE"
    die "The update.sh in the ${VERSION} archive is damaged. Nothing was changed."
  fi
  say "Bundle ${VERSION} brings its own update.sh (${staged_version}); handing over to it."
  say
  exec env PP_UPDATE_HANDED_OFF="$SCRIPT_BUNDLE_VERSION" PP_INSTALL_DIR="$PWD" bash "$staged" "${ARGS[@]}"
}

# ── Step 6: .env ────────────────────────────────────────────────────────────────────────────────────────────
# Adds the keys of the new release's .env.example that .env lacks: a literal default, a fresh random value for
# "generated by install.sh", blank for "optional". Any other missing key stops the update with the list.
sync_env() {
  local example="${STAGE}/bundle/.env.example" line key rest value k
  local missing_manual=() added=()
  if [ ! -f "$example" ]; then
    err "Warning: the ${VERSION} archive has no .env.example; skipping the .env check."
    return 0
  fi
  say "Checking for new config introduced in bundle ${VERSION}..."
  [ -z "$(tail -c1 .env)" ] || echo >> .env
  # An update with --offline (or of an install with RELEASE_CHECK=off, which nothing reads from 1.8 on) gets
  # RELEASE_CHECK_URL empty, not the docs URL of .env.example: no released 1.7 has either marker, and an update
  # must not turn on the daily outbound check on a server that has no internet.
  if { [ -n "$OFFLINE_FILE" ] || [ "$(env_value RELEASE_CHECK)" = off ]; } && ! grep -q '^RELEASE_CHECK_URL=' .env; then
    echo "RELEASE_CHECK_URL=" >> .env
    added+=("RELEASE_CHECK_URL (empty: this install is offline)")
  fi
  while IFS= read -r line; do
    [[ -z "$line" || "$line" =~ ^[[:space:]]*# ]] && continue
    [[ "$line" =~ ^([A-Z0-9_]+)= ]] || continue
    key="${BASH_REMATCH[1]}"
    grep -q "^${key}=" .env && continue
    rest="${line#*=}"
    value="$(printf '%s' "${rest%%#*}" | sed -e 's/[[:space:]]*$//')"
    if [[ "$rest" == *"generated by install.sh"* ]]; then
      echo "${key}=$(openssl rand -hex 32)" >> .env
      added+=("${key} (generated)")
      : > "$ENV_STALE_FILE"
    elif [[ -n "$value" ]]; then
      echo "${key}=${value}" >> .env
      added+=("${key} (default: ${value})")
    elif [[ "$rest" == *"optional"* ]]; then
      echo "${key}=" >> .env
      added+=("${key} (optional, left blank)")
    else
      missing_manual+=("$key")
    fi
  done < "$example"
  if [ ${#added[@]} -gt 0 ]; then
    say "Added new config to .env:"
    for k in "${added[@]}"; do
      say "  - ${k}"
    done
  else
    say "No new config needed."
  fi
  if [ ${#missing_manual[@]} -gt 0 ]; then
    err ""
    err "Bundle ${VERSION} needs new config only you can provide:"
    for k in "${missing_manual[@]}"; do
      err "  - ${k}"
    done
    die "Add these to .env, then re-run: ./update.sh ${VERSION}" \
      "The running version was not touched (new keys in .env don't affect it; the old .env is in .env.pre-${VERSION})."
  fi
}

# ── Step 9: restore point ───────────────────────────────────────────────────────────────────────────────────
# The questions about the restore point, asked before anything is stopped: a managed database needs the
# PITR / snapshot confirmation, a bundled one may be the admin's own snapshot (sets OWN_SNAPSHOT).
ask_restore_point() {
  local answer
  if ! bundled_db; then
    say "Your database is managed by your provider. Before the migrations change it, make sure you can get"
    say "back: point-in-time recovery (PITR) is on, or you took a snapshot now."
    confirm_or_stop "Is point-in-time recovery on, or a snapshot taken now?" \
      "The running version was not touched; re-run the same command once PITR or a snapshot is ready."
    return 0
  fi
  if [ "$OWN_SNAPSHOT" = false ] && interactive; then
    say "A restore point (a dump of the database) is written to ${BACKUP_DIR}/ now."
    read -r -p "Press Enter to take it, or type \"own snapshot\" if you took your own snapshot of this server's disk: " answer || answer=""
    [ "$answer" != "own snapshot" ] || OWN_SNAPSHOT=true
  fi
}

# Step 9, after ask_restore_point. In stopped mode the app roles are already stopped, so the restore point
# holds every write the old version made. Sets RESTORE_POINT: the dump path, "own-snapshot", or (managed
# database) the UTC time to recover to. Returns 1 after printing why when the dump failed.
write_restore_point() {
  local from="$1" file tmp
  RESTORE_POINT=""
  if ! bundled_db; then
    RESTORE_POINT="$(utc_now)"
    return 0
  fi
  if [ "$OWN_SNAPSHOT" = true ]; then
    say "Skipping the database dump: you took your own snapshot."
    RESTORE_POINT="own-snapshot"
    return 0
  fi
  mkdir -p "$BACKUP_DIR"
  chmod 700 "$BACKUP_DIR"
  # a run that was killed (SIGKILL, power loss) can't clean up after itself: its half dump (PII) goes now. No
  # other update.sh runs: this one holds the run lock.
  rm -f -- "${BACKUP_DIR}"/*.dump.partial
  file="${BACKUP_DIR}/pre-update-${from}-to-${VERSION}-$(date -u +%Y%m%dT%H%M%SZ).dump"
  tmp="${file}.partial"
  say "Writing the restore point ${file}..."
  DUMP_PARTIAL="$tmp"
  if ! compose_cur exec -T postgres pg_dump -Fc -U "$(env_value DB_USER)" "$(env_value DB_NAME)" > "$tmp"; then
    DUMP_PARTIAL=""
    rm -f "$tmp"
    err "Writing the restore point failed (see the error above)."
    err "Check free disk space and: $(compose_hint) logs --tail 50 postgres"
    return 1
  fi
  chmod 600 "$tmp"
  mv "$tmp" "$file"
  DUMP_PARTIAL=""
  # older dumps are rotated only after a successful update (rotate_dumps)
  RESTORE_POINT="$file"
}

# ── Rollback ────────────────────────────────────────────────────────────────────────────────────────────────
# Puts the previous version's files (its .bundle_version included) and .env (saved before the update to $1,
# with the database settings of the current .env) back in place.
put_back_previous() {
  local current="$1" item
  for item in "$PREVIOUS_DIR"/* "$PREVIOUS_DIR"/.[!.]*; do
    [ -e "$item" ] || continue
    if [ -d "$item" ]; then
      mkdir -p "$(basename "$item")"
      cp -Rp "$item"/. "$(basename "$item")"/
    else
      cp -p "$item" .
    fi
  done
  # a version from before restore.sh (1.7) gets none: the newer one calls subcommands that version lacks
  [ -f "${PREVIOUS_DIR}/restore.sh" ] || rm -f restore.sh
  # the capacity check belongs to its version too (it reads that version's third-party.lock and load/): a
  # version from before it (1.7) gets neither
  [ -f "${PREVIOUS_DIR}/capacity-check.sh" ] || rm -f capacity-check.sh
  [ -d "${PREVIOUS_DIR}/load" ] || rm -rf load
  if [ -f ".env.pre-${current}" ]; then
    restore_env_from ".env.pre-${current}"
    rm -f ".env.pre-${current}"
  fi
}

# Starts the installed (previous) version's services without its migration step: a 1.7 compose's migrations
# service would fail on the newer database.
start_previous() {
  local item services=()
  while IFS= read -r item; do
    [ -n "$item" ] && services+=("$item")
  done < <(services_without_migrations compose_cur)
  if [ ${#services[@]} -eq 0 ]; then
    err "The previous compose file lists no services to start."
    return 1
  fi
  say "Starting the previous version and waiting until it's healthy..."
  compose_cur up -d --no-deps --wait --wait-timeout "$WAIT_TIMEOUT_SECONDS" --remove-orphans "${services[@]}"
}

# The running version's nightly backup services (bundled database, 1.8.0+) stop before the first migration: a
# running pg_dump holds locks a migration waits for. Every path that leaves the running version serving starts
# them again (start_backup_again); the switch's up -d starts the new version's. --rollback stops them before the
# down migrations too; its up of the previous version starts them. $1: the command to re-run (default: the update).
stop_backup() {
  local rerun="${1:-./update.sh ${VERSION}}" services service
  BACKUP_STOPPED=()
  services="$(compose_cur config --services 2>/dev/null || true)"
  for service in $BACKUP_SERVICES; do
    if grep -qx "$service" <<< "$services"; then
      BACKUP_STOPPED+=("$service")
    fi
  done
  [ ${#BACKUP_STOPPED[@]} -gt 0 ] || return 0
  say "Stopping the nightly backup (${BACKUP_STOPPED[*]}) for the database update..."
  if ! compose_cur stop "${BACKUP_STOPPED[@]}"; then
    start_backup_again
    die "Stopping the nightly backup failed (see the error above). The running version was not touched." \
      "Re-run: ${rerun}"
  fi
}

start_backup_again() {
  [ ${#BACKUP_STOPPED[@]} -gt 0 ] || return 0
  if ! compose_cur up -d --no-deps "${BACKUP_STOPPED[@]}"; then
    err "Warning: the nightly backup didn't start again; start it with: $(compose_hint) up -d --no-deps ${BACKUP_STOPPED[*]}"
    return 0
  fi
  BACKUP_STOPPED=()
}

# Fails when the nightly backup is on (BACKUP_NIGHTLY true or unset) and BACKUP_TIME_UTC is set but not HH:MM,
# the check backup/dump.sh makes at its start.
backup_time_ok() {
  local nightly time
  nightly="$(env_value BACKUP_NIGHTLY)"
  time="$(env_value BACKUP_TIME_UTC)"
  [ "${nightly:-true}" = true ] || return 0
  [ -n "$time" ] || return 0
  [[ "$time" =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]]
}

# On a stop that leaves the nightly backup stopped: says so, and how it starts again. With
# restart: unless-stopped it stays stopped across reboots until something starts it.
backup_note() {
  [ ${#BACKUP_STOPPED[@]} -gt 0 ] || return 0
  err "The nightly backup (${BACKUP_STOPPED[*]}) is stopped too. The next run of update.sh (or --rollback) starts it"
  err "with the version it leaves running; to start it by hand: $(compose_hint) up -d --no-deps ${BACKUP_STOPPED[*]}"
}

# After version $1 runs again on a database that has migrations of the newer version: the installed compose file
# (1.7's) runs a `migrations` service before the app, which fails on that database ("no migration found for
# version N") and starts nothing, so a plain `up -d` is no longer safe until the next update.
warn_plain_up() {
  local services
  # read the whole list first: under pipefail, `compose ... | grep -q` fails when grep exits on the first match
  # (migrations comes first) and compose dies of SIGPIPE writing the rest
  services="$(compose_cur config --services 2>/dev/null)" || return 0
  grep -qx migrations <<< "$services" || return 0
  say ""
  say "Note: the database has migrations that ${1} doesn't know. Until you update again, a plain"
  say "\"docker compose up -d\" fails: it runs the migrations service of ${1}, which stops on them, and the"
  say "app services don't start. To start or restart them use:"
  say "  $(rollback_command_hint)"
}

rollback_command_hint() {
  local item services=()
  while IFS= read -r item; do
    [ -n "$item" ] && services+=("$item")
  done < <(services_without_migrations compose_cur 2>/dev/null)
  echo "$(compose_hint) up -d --no-deps --wait --remove-orphans ${services[*]}"
}

# The database part of --rollback after a stopped update. Runs inside rollback() (its locals: stop_roles,
# stop_from, db_before, restore, roles, db_after). Stops the update's roles, reads the migration version with
# the migrate service of compose function $1 (the image that holds the down files), runs the down steps back to
# stop_from - 1 when the database is past it, and checks the result ($2: the version going back to). On any
# failure the roles stay stopped and the restore steps are printed.
rollback_db_down() {
  local migrate_compose="$1" target="$2" version_line n dirty k role
  roles=()
  if [ "$stop_roles" = "all" ]; then
    while IFS= read -r role; do roles+=("$role"); done < <(app_roles_of compose_cur)
  else
    IFS=, read -r -a roles <<< "$stop_roles"
  fi
  [ ${#roles[@]} -gt 0 ] || die "No app role to stop found. Nothing was changed; contact support."
  STOP_LIST_TEXT="${roles[*]}"
  PHASE="rollback-db"
  # a nightly pg_dump holds locks the down migrations wait for (index Settled 24)
  stop_backup "./update.sh --rollback"
  say "Stopping ${roles[*]}..."
  compose_cur stop "${roles[@]}"
  if ! version_line="$(db_version "$migrate_compose")"; then
    print_restore_steps "$restore"
    backup_note
    die "Nothing was rolled back; ${roles[*]} stay stopped."
  fi
  read -r n dirty <<< "$version_line"
  if [ "$dirty" = "true" ]; then
    err "The database is in a half-migrated (dirty) state at version ${n}."
    print_restore_steps "$restore"
    backup_note
    die "Nothing was rolled back; ${roles[*]} stay stopped."
  fi
  if (( n <= stop_from - 1 )); then
    # the restore point was restored (or an earlier --rollback already ran the down step)
    say "The database is at version ${n}, below ${stop_from}: no database change to roll back."
  else
    # One file at a time, reading the version after each: the numbers have gaps (a number another track
    # reserved), so "n - target" steps would roll back past the target. k bounds the loop: never more steps
    # than versions between the two.
    say "Rolling back the database migrations from ${n} to $(( stop_from - 1 ))..."
    k=$(( n - (stop_from - 1) ))
    while (( n > stop_from - 1 && k > 0 )); do
      k=$(( k - 1 ))
      if ! "$migrate_compose" run --rm --no-deps -T migrate ./player-pulse migrate down --steps 1; then
        err "Rolling back the database migrations failed (see above)."
        print_restore_steps "$restore"
        backup_note
        die "${roles[*]} stay stopped."
      fi
      version_line="$(db_version "$migrate_compose")" || break
      read -r n dirty <<< "$version_line"
      [ "$dirty" = "false" ] || break
    done
    if ! version_line="$(db_version "$migrate_compose")"; then
      print_restore_steps "$restore"
      backup_note
      die "${roles[*]} stay stopped."
    fi
    read -r n dirty <<< "$version_line"
  fi
  if [ "$dirty" != "false" ] || (( n > stop_from - 1 )) || { [[ "$db_before" =~ ^[0-9]+$ ]] && (( n < db_before )); }; then
    err "The database is at version ${n} (dirty: ${dirty}); ${target} needs a version from ${db_before:-?} to $(( stop_from - 1 )), not dirty."
    print_restore_steps "$restore"
    backup_note
    die "${roles[*]} stay stopped."
  fi
  db_after="$n"
}

rollback() {
  local last current history_count mode result to from stop_roles stop_from migrate_s restore target
  local version_line n dirty k db_after="-" roles=() role db_before check_out
  current="$(installed_version)"
  ROLLBACK_CURRENT="$current"
  last="$(tail -n1 "$UPDATE_LOG" 2>/dev/null || true)"
  [ -n "$last" ] || die "No update recorded in ${UPDATE_LOG}, so there is nothing to roll back. Nothing was changed."
  [ -z "$(log_field "$last" action)" ] || die "The last entry in ${UPDATE_LOG} is a rollback: --rollback goes one step back only. Nothing was changed."
  mode="$(log_field "$last" mode)"
  result="$(log_field "$last" result)"
  from="$(log_field "$last" from)"
  to="$(log_field "$last" to)"
  stop_roles="$(log_field "$last" stop_roles)"
  stop_from="$(log_field "$last" stop_from)"
  migrate_s="$(log_field "$last" migrate_s)"
  restore="$(log_field "$last" restore)"
  db_before="$(log_field "$last" db_before)"
  RESTORE_POINT="$restore"

  # A stopped update whose migrate step failed never switched: the installed version is still the old one,
  # and the admin restored the restore point. Only its stopped services start again.
  if [ "$result" = "migrate-failed" ]; then
    [ "$from" = "$current" ] || die "The last update in ${UPDATE_LOG} doesn't match the installed version ${current}. Nothing was changed."
    say "The update to ${to} stopped halfway through the database migrations."
    say "Only go on once the restore point is restored (see ${GUIDE_BACKUPS}): ${restore}"
    if [ -f ".env.pre-${to}" ]; then
      say_rollback_database ".env.pre-${to}"
    fi
    confirm_or_stop "Is the restore point restored? Start ${current} again?" "Nothing was changed."
    # Whatever was answered, read the database: ${current} must not start on a database that is dirty or past
    # the stop migration (its writes would fail or land in the wrong shape). The staged ${to} image holds the
    # down files and the migrate service the installed 1.7 compose lacks.
    STAGE="${UPDATE_DIR}/${to}"
    [ -f "${STAGE}/bundle/${COMPOSE_FILE}" ] || die "The staged files of ${to} (${STAGE}/) are gone, so the database version can't be checked. Nothing was changed." \
      "Contact support before starting ${current} again."
    [[ "$stop_from" =~ ^[0-9]+$ && "$stop_roles" =~ ^[a-z0-9_,-]+$ ]] || die "The last line of ${UPDATE_LOG} has no stop_from or stop_roles. Nothing was changed; contact support."
    say "Checking the database version..."
    rollback_db_down compose_staged "$current"
    roles=()
    PHASE=""
    if [ -f ".env.pre-${to}" ]; then
      restore_env_from ".env.pre-${to}"
      rm -f ".env.pre-${to}"
    fi
    rm -f "$PLAN_FILE"
    while IFS= read -r role; do
      [ -n "$role" ] && roles+=("$role")
    done < <(services_without_migrations compose_cur)
    [ ${#roles[@]} -gt 0 ] || die "The compose file lists no services to start. Contact support."
    if ! compose_cur up -d --no-deps --wait --wait-timeout "$WAIT_TIMEOUT_SECONDS" --remove-orphans "${roles[@]}" ||
      ! verify_rolled_back "$current"; then
      echo "time=$(utc_now) action=rollback from=${to} to=${current} mode=${mode} result=unhealthy db_after=${db_after}" >> "$UPDATE_LOG"
      err "${current} didn't come up healthy:"
      report_stuck_services compose_cur || true
      die "Start it again once fixed: $(rollback_command_hint)"
    fi
    echo "time=$(utc_now) action=rollback from=${to} to=${current} mode=${mode} result=ok db_after=${db_after}" >> "$UPDATE_LOG"
    [ -z "$to" ] || rm -rf "${UPDATE_DIR:?}/${to}"
    say "${current} is running again."
    exit 0
  fi

  [ "$to" = "$current" ] || die "The last update in ${UPDATE_LOG} isn't the update to the installed version ${current}: --rollback goes one step back only. Nothing was changed."
  [ -f "${PREVIOUS_DIR}/${COMPOSE_FILE}" ] || die "${PREVIOUS_DIR}/ has no compose file of the previous version. Nothing was changed."
  history_count="$(wc -l < "$VERSION_HISTORY_FILE" 2>/dev/null | tr -d ' ' || echo 0)"
  [ "${history_count:-0}" -ge 2 ] || die "No previous version recorded in ${VERSION_HISTORY_FILE}. Nothing was changed."
  target="$(tail -n2 "$VERSION_HISTORY_FILE" | head -n1)"
  [ "$target" = "$from" ] || die "${VERSION_HISTORY_FILE} says the previous version is ${target}, ${UPDATE_LOG} says ${from}. Nothing was changed; contact support."
  [ -f ".env.pre-${current}" ] || die "The .env saved before the update (.env.pre-${current}) is missing. Nothing was changed; contact support."
  if [ "$mode" = "stopped" ] && ! [[ "$stop_from" =~ ^[0-9]+$ && "$stop_roles" =~ ^[a-z0-9_,-]+$ ]]; then
    die "The last line of ${UPDATE_LOG} has no stop_from or stop_roles. Nothing was changed; contact support."
  fi

  # An override written for ${current}'s services breaks every compose call of ${target}: with no service list
  # the rollback would start nothing. Check before anything is stopped.
  if [ ${#OVERRIDE_ARGS[@]} -gt 0 ] && ! check_out="$(compose_prev --profile '*' config -q 2>&1)"; then
    err "$check_out"
    die "Your ${OVERRIDE_ARGS[1]} doesn't fit the services of ${target} (see the error above), so ${target} can't be started with it." \
      "Move it out of this directory for the rollback (it is added to every compose call), then re-run: ./update.sh --rollback" \
      "Nothing was changed."
  fi

  say "Rolling back from ${current} to ${target}."
  if [ "$mode" = "stopped" ]; then
    if [ "$stop_roles" = "all" ]; then
      say "The database changes of ${current} that needed the CRM stopped are rolled back: the CRM stops again"
    else
      say "The database changes of ${current} that needed ${stop_roles//,/, } stopped are rolled back: they stop again"
    fi
    say "for about ${migrate_s:-?} seconds. Data in tables or columns that ${current} added is lost; the rest is kept as"
    say "the ${current} release notes describe."
  else
    say "The database stays as it is; ${target} runs on it. Nothing entered since the update is lost."
  fi
  say_rollback_database ".env.pre-${current}"
  confirm_or_stop "Roll back to ${target}?" "Nothing was changed."

  if [ "$mode" = "stopped" ]; then
    rollback_db_down compose_cur "$target"
  fi

  PHASE="rollback-files"
  put_back_previous "$current"
  echo "$target" > "$BUNDLE_VERSION_FILE"
  sed -i.bak '$d' "$VERSION_HISTORY_FILE" && rm -f "${VERSION_HISTORY_FILE}.bak"
  rm -f "$PLAN_FILE"
  PHASE=""
  if ! start_previous || ! verify_rolled_back "$target"; then
    echo "time=$(utc_now) action=rollback from=${current} to=${target} mode=${mode} result=unhealthy db_after=${db_after}" >> "$UPDATE_LOG"
    err "${target} didn't come up healthy:"
    report_stuck_services compose_cur || true
    die "The files and .env of ${target} are back in place. Start it again once fixed:" "  $(rollback_command_hint)"
  fi
  echo "time=$(utc_now) action=rollback from=${current} to=${target} mode=${mode} result=ok db_after=${db_after}" >> "$UPDATE_LOG"
  [ -z "$current" ] || rm -rf "${UPDATE_DIR:?}/${current}"
  say
  say "Rolled back to ${target}. All services are healthy."
  warn_plain_up "$target"
  exit 0
}

# images.tar holds the images under their ghcr.io names. With REGISTRY set to a mirror in .env the compose file
# asks for the mirror's names, which compose would pull (and fail, on a server with no access): tag every loaded
# image with the mirror's name too.
tag_loaded_images() {
  local registry refs ref
  registry="$(env_value REGISTRY)"
  registry="${registry%/}"
  { [ -n "$registry" ] && [ "$registry" != "$DEFAULT_REGISTRY" ]; } || return 0
  say "Tagging the loaded images for your registry ${registry}..."
  refs="$(REGISTRY="$DEFAULT_REGISTRY" compose_staged --profile '*' config --images)" || return 1
  while IFS= read -r ref; do
    [[ "$ref" == "${DEFAULT_REGISTRY}/"* ]] || continue
    docker image inspect "$ref" > /dev/null 2>&1 || continue
    docker tag "$ref" "${registry}/${ref#"${DEFAULT_REGISTRY}"/}" || return 1
  done <<< "$refs"
}

# The lock holds config digests. `docker image inspect` gives that as the ID only with Docker's classic image store;
# with the containerd store (the default of new Docker installs) the ID is another digest, and `docker save` names the
# config digest in both. The save reads the whole image, so it runs only when the plain ID doesn't match.
image_config_id() {
  { docker save "$1" 2> /dev/null | tar -xOf - manifest.json 2> /dev/null || true; } \
    | sed -nE 's/.*"Config":"(blobs\/sha256\/)?([0-9a-f]{64})(\.json)?".*/sha256:\2/p'
}

# Succeeds when every image the staged compose file asks for under the profile flags "$@" is on this Docker with the
# image ID images.lock (in the release archive, written by release/package.sh) has for it. The lock names the
# ghcr.io images; with a REGISTRY mirror the same IDs are looked up under the mirror's names. Prints each bad image.
verify_images() {
  local lock="${STAGE}/bundle/images.lock" registry refs ref locked_ref want got bad=0
  if [ ! -f "$lock" ]; then
    err "The ${VERSION} archive has no images.lock, so its images can't be checked."
    return 1
  fi
  registry="$(env_value REGISTRY)"
  registry="${registry%/}"
  refs="$(compose_staged "$@" config --images | sort -u)" || { err "Listing the images of ${VERSION} failed."; return 1; }
  while IFS= read -r ref; do
    [ -n "$ref" ] || continue
    locked_ref="$ref"
    if [ -n "$registry" ] && [ "$registry" != "$DEFAULT_REGISTRY" ] && [[ "$ref" == "${registry}/"* ]]; then
      locked_ref="${DEFAULT_REGISTRY}/${ref#"${registry}/"}"
    fi
    want="$(awk -v r="$locked_ref" '$1 == r { print $2; exit }' "$lock")"
    if [ -z "$want" ]; then
      err "Image ${ref}: images.lock has no line for it."
      bad=1
      continue
    fi
    if ! got="$(docker image inspect -f '{{.Id}}' "$ref" 2>/dev/null)"; then
      err "Image ${ref}: not on this server."
      bad=1
    elif [ "$got" != "$want" ] && [ "$(image_config_id "$ref")" != "$want" ]; then
      err "Image ${ref}: its ID ${got} is not the one images.lock names for ${VERSION} (${want})."
      bad=1
    fi
  done <<< "$refs"
  [ "$bad" -eq 0 ]
}

# verify_images for what this run pulled or loaded: an offline bundle loads every profile's images, a pull covers
# the profiles in use and migrate.
verify_staged_images() {
  local args=() p
  if [ -n "$OFFLINE_FILE" ]; then
    args=(--profile '*')
  else
    for p in $(env_value COMPOSE_PROFILES | tr ',' ' ') migrate; do
      args+=(--profile "$p")
    done
  fi
  verify_images "${args[@]}"
}

# ── Image cleanup (D-68) ────────────────────────────────────────────────────────────────────────────────────
# Removes our images (${REGISTRY}/player-pulse-*, ${REGISTRY}/third-party/*) that neither the current nor the
# previous compose file uses, and the upstream images of 1.7 when nothing uses them. Never touches other images.
clean_images() {
  local keep keep_prev="" registry ref
  registry="$(env_value REGISTRY)"
  registry="${registry:-$DEFAULT_REGISTRY}"
  # either listing failing (an override that fits one version only, say) means "remove nothing": the images of
  # the version that couldn't be listed may be the ones a rollback needs
  if ! keep="$(compose_cur --profile '*' config --images 2>/dev/null)" || [ -z "$keep" ]; then
    err "Warning: couldn't list the images in use; no image was removed."
    return 0
  fi
  if [ -f "${PREVIOUS_DIR}/${COMPOSE_FILE}" ]; then
    if ! keep_prev="$(compose_prev --profile '*' config --images 2>/dev/null)" || [ -z "$keep_prev" ]; then
      err "Warning: couldn't list the images of the previous version; no image was removed."
      return 0
    fi
    keep="${keep}"$'\n'"${keep_prev}"
  fi
  while IFS= read -r ref; do
    case "$ref" in
      "${registry}/player-pulse-"*|"${registry}/third-party/"*) ;;
      # an offline bundle loads the ghcr.io names even when REGISTRY is a mirror (tag_loaded_images)
      "${DEFAULT_REGISTRY}/player-pulse-"*|"${DEFAULT_REGISTRY}/third-party/"*) ;;
      *) continue ;;
    esac
    [[ "$ref" == *":<none>" ]] && continue
    grep -qxF "$ref" <<< "$keep" && continue
    docker image rm "$ref" > /dev/null 2>&1 || err "Warning: couldn't remove the unused image ${ref}."
  done < <(docker image ls --format '{{.Repository}}:{{.Tag}}')
  for ref in postgres:18-alpine redis:8-alpine; do
    grep -qxF "$ref" <<< "$keep" && continue
    docker image inspect "$ref" > /dev/null 2>&1 || continue
    [ -z "$(docker ps -a -q --filter "ancestor=${ref}")" ] || continue
    docker image rm "$ref" > /dev/null 2>&1 || err "Warning: couldn't remove the unused image ${ref}."
  done
}

# ── One run at a time ───────────────────────────────────────────────────────────────────────────────────────

# An exclusive lock on .update/lock for the whole run (update and --rollback). A second run during a long
# migrate would delete the first run's stage, read the migration in progress as a failure and print the restore
# steps. A hand-off from another update.sh of this kind inherits the lock (PP_UPDATE_LOCKED, file descriptor 9).
acquire_run_lock() {
  [ "${PP_UPDATE_LOCKED:-}" != 1 ] || return 0
  if ! command -v flock > /dev/null 2>&1; then
    err "Warning: flock isn't installed, so nothing stops a second update.sh from running at the same time."
    return 0
  fi
  exec 9> "${UPDATE_DIR}/lock"
  if ! flock -n 9; then
    die "Another update.sh is already running in ${PWD} (it holds ${UPDATE_DIR}/lock). Nothing was changed." \
      "Wait for it to finish; its output is in the terminal it was started in."
  fi
  export PP_UPDATE_LOCKED=1
}

# A migrate container of this project that is still running (an update whose terminal was lost) is a migration
# in progress, not a failed one: refuse before anything reads the dirty mark or deletes the stage.
refuse_while_migrating() {
  local ids
  ids="$(docker ps -q --filter "label=com.docker.compose.project=${PROJECT}" --filter "label=com.docker.compose.service=migrate" 2>/dev/null || true)"
  [ -z "$ids" ] || die "A database migration of this install is still running (container ${ids%%$'\n'*}). Nothing was changed." \
    "Let it finish (docker logs -f ${ids%%$'\n'*}), then re-run the same command."
}

# ── Update ──────────────────────────────────────────────────────────────────────────────────────────────────

# Prints the stopped-mode impact line for a role.
role_impact() {
  case "$1" in
    api) echo "staff can't use the CRM or the super admin panel until the new version is up" ;;
    connector) echo "the game platform's pushes get errors until the new version is up" ;;
    webhooks) echo "provider webhooks (email, SMS, calls, chats) get errors until the new version is up" ;;
    worker) echo "outgoing messages and background jobs wait until the new version is up" ;;
    import) echo "file imports wait until the new version is up" ;;
    whatsapp) echo "WhatsApp messages wait until the new version is up" ;;
    *) echo "$1 is unavailable" ;;
  esac
}

update() {
  local from manifest upgrade_from_min stop_roles_declared stop_roles_src n role
  local all_services active_services stop_list=() stop_roles_log="-" managed_roles_changed=false
  local root avail_kb need_kb dump_kb here_need_kb db_bytes db_before db_now update_mode="live" stop_from="-"
  local restore="" t0 t1 migrate_s="-" db_after="-" p profile_args=() installed_roles stuck_out live_part=false
  local db_text="The database was not changed."
  local plan_from plan_to plan_mode plan_phase plan_stop_from plan_roles continuing=false check_out state
  local doctor_rc doctor_areas answer

  from="$(installed_version)"
  [ -n "$from" ] || die "Can't tell which bundle is installed: ${BUNDLE_VERSION_FILE} is missing. Nothing was changed; contact support."
  UPD_FROM="$from"
  if [ "$from" = "$VERSION" ]; then
    [ "$(plan_field to)" != "$VERSION" ] || rm -f "$PLAN_FILE"
    say "Bundle ${VERSION} is already installed."
    exit 0
  fi
  if version_lt "$VERSION" "$from"; then
    die "Bundle ${VERSION} is older than the installed ${from}. To go back one step use: ./update.sh --rollback" "Nothing was changed."
  fi

  # the plan an earlier, unfinished attempt saved; one from another installed version is stale
  if [ -f "$PLAN_FILE" ] && [ "$(plan_field from)" != "$from" ]; then
    rm -f "$PLAN_FILE"
  fi
  plan_from="$(plan_field from)"
  plan_to="$(plan_field to)"
  plan_mode="$(plan_field mode)"
  plan_phase="$(plan_field phase)"
  plan_stop_from="$(plan_field stop_from)"
  plan_roles="$(plan_field stop_roles)"
  [ "$plan_roles" != "all" ] || plan_roles="the CRM"
  if [ -n "$plan_from" ] && [ "$plan_to" != "$VERSION" ] && { [ "$plan_phase" = "switch" ] || [ "$plan_mode" = "stopped" ]; }; then
    die "The update to ${plan_to} is unfinished: it stopped during the $([ "$plan_phase" = "switch" ] && echo switch || echo "database migrations, with ${plan_roles//,/, } stopped")." \
      "Finish it first: ./update.sh ${plan_to}. Nothing was changed."
  fi

  # 2. fetch and verify (a run handed over from another update.sh reuses its verified download)
  if [ -n "${PP_INSTALL_DIR:-}" ] && [ -d "${STAGE}/bundle" ]; then
    if ! verify_stage || ! check_bundle; then
      rm -rf "$STAGE"
      die "The downloaded ${VERSION} files don't match their checksums any more. Nothing was changed." "Re-run: ./update.sh ${VERSION}"
    fi
  elif [ "$plan_to" = "$VERSION" ] && [ -d "${STAGE}/bundle" ] && verify_stage > /dev/null 2>&1 && check_bundle > /dev/null 2>&1; then
    # an earlier attempt of this update got this far: its stage is still intact, no need to download again
    say "Reusing the ${VERSION} files an earlier attempt downloaded: their checksums match."
  elif { [ -z "$OFFLINE_FILE" ] || check_offline_space; } && { ! fetch_stage || ! check_bundle; }; then
    rm -rf "$STAGE"
    state="$(plan_state_text)"
    if [ -n "$OFFLINE_FILE" ]; then
      die "The offline bundle couldn't be unpacked or doesn't match its checksums: the file is damaged, or the disk in ${PWD} is full ($(df -Pk . 2>/dev/null | awk 'NR == 2 { print int($4 / 1024) }') MB free). ${state:-Nothing was changed.}" \
        "Check with: df -h . ; if there is room, download player-pulse-${VERSION}-offline.tar again from https://github.com/${REPO}/releases/tag/v${VERSION}"
    fi
    die "Downloading or checking release v${VERSION} failed. ${state:-Nothing was changed.}" \
      "Check that v${VERSION} exists at https://github.com/${REPO}/releases and that this server may reach github.com (firewall, proxy), then re-run: ./update.sh ${VERSION}" \
      "Without internet: download player-pulse-${VERSION}-offline.tar on another machine and run: ./update.sh ${VERSION} --offline <file>"
  fi

  # 3. hand-off
  hand_off_if_needed

  # an earlier attempt that stopped during the switch: the database is updated, so only the switch runs again
  if [ "$plan_to" = "$VERSION" ] && [ "$plan_phase" = "switch" ]; then
    say "Continuing the interrupted switch to ${VERSION}: the database is already updated."
    update_mode="$(plan_field mode)"
    db_before="$(plan_field db_before)"
    db_after="$(plan_field db_after)"
    stop_from="$(plan_field stop_from)"
    stop_roles_log="$(plan_field stop_roles)"
    migrate_s="$(plan_field migrate_s)"
    restore="$(plan_field restore)"
    RESTORE_POINT="$restore"
    if [ -n "$OFFLINE_FILE" ] && ! docker load -i "${STAGE}/images.tar"; then
      die "Loading the images failed (see the error above). The switch to ${VERSION} is unfinished." "Re-run the same command."
    fi
    [ -z "$OFFLINE_FILE" ] || tag_loaded_images || die "Tagging the loaded images failed (see the error above). The switch to ${VERSION} is unfinished." "Re-run the same command."
    verify_staged_images || die "The images of ${VERSION} are not the ones its release was built with (see above). The switch to ${VERSION} is unfinished; nothing was started." \
      "Download the release again and re-run the same command."
    finish_update continued
    return 0
  fi

  # 4. plan
  PHASE="plan"
  manifest="${STAGE}/bundle/${RELEASE_FILE}"
  upgrade_from_min="$(manifest_value "$manifest" UPGRADE_FROM_MIN)"
  # which migrations need the app stopped comes from the new image after the pull (migrate status); release.env
  # may only override the roles to stop for them
  stop_roles_declared="$(manifest_value "$manifest" MIGRATE_STOP_ROLES)"
  if [ -n "$upgrade_from_min" ] && version_lt "$from" "$upgrade_from_min"; then
    rm -rf "$STAGE"
    die "Bundle ${VERSION} updates installs from ${upgrade_from_min} or newer; this one is ${from}." \
      "Update to ${upgrade_from_min} first: ./update.sh ${upgrade_from_min}, then to ${VERSION}. Nothing was changed."
  fi
  if ! all_services="$(compose_cur --profile '*' config --services)" || ! active_services="$(compose_cur config --services)"; then
    rm -rf "$STAGE"
    die "Reading the services of the running version failed (see the error above). Nothing was changed." \
      "Check it with: $(compose_hint) config -q, then re-run: ./update.sh ${VERSION}"
  fi
  all_services=" $(tr '\n' ' ' <<< "$all_services") "
  active_services=" $(tr '\n' ' ' <<< "$active_services") "
  if [ -n "$stop_roles_declared" ] && ! set_stop_list "$stop_roles_declared"; then
    rm -rf "$STAGE"
    die "Nothing was changed; contact support."
  fi
  # the installed version's roles.sql: kept in .update/ once step 8 has written the new files into postgres/
  installed_roles="postgres/roles.sql"
  if previous_holds "$from" && [ -f "${PREVIOUS_DIR}/postgres/roles.sql" ]; then
    installed_roles="${PREVIOUS_DIR}/postgres/roles.sql"
  elif [ -f "${INSTALLED_POSTGRES_DIR}/roles.sql" ]; then
    installed_roles="${INSTALLED_POSTGRES_DIR}/roles.sql"
  fi
  if ! bundled_db && ! cmp -s "${STAGE}/bundle/postgres/roles.sql" "$installed_roles"; then
    managed_roles_changed=true
    if [ -z "${PGPASSWORD:-}" ] && ! interactive; then
      rm -rf "$STAGE"
      die "Bundle ${VERSION} changes the database roles, which needs the password of DB_ADMIN_USER." \
        "Run it on a terminal, or pass the password in PGPASSWORD. Nothing was changed."
    fi
  fi

  # 5. prechecks
  # Two places fill up: Docker's root dir (the new images, 5 GB) and the install dir (the restore point dump,
  # 1.2 x the database; the offline bundle was unpacked here already). They are often different disks; on one
  # disk the needs add up.
  root="$(docker info -f '{{.DockerRootDir}}' 2>/dev/null || true)"
  root="${root:-/}"
  dump_kb=0
  if bundled_db && [ "$OWN_SNAPSHOT" = false ]; then
    db_bytes="$(compose_cur exec -T postgres psql -At -U "$(env_value DB_USER)" -d "$(env_value DB_NAME)" -c 'select pg_database_size(current_database())' 2>/dev/null | tr -d '[:space:]' || true)"
    if [[ "$db_bytes" =~ ^[0-9]+$ ]]; then
      dump_kb=$(( db_bytes * 12 / 10 / 1024 ))
    else
      err "Warning: couldn't read the database size; checking for ${MIN_FREE_KB} KB free only."
    fi
  fi
  need_kb="$MIN_FREE_KB"
  here_need_kb="$dump_kb"
  if [ "$(fs_of "$root")" = "$(fs_of .)" ]; then
    need_kb=$(( need_kb + dump_kb ))
    here_need_kb=0
  fi
  avail_kb="$(avail_kb_of "$root")"
  if [[ "$avail_kb" =~ ^[0-9]+$ ]] && (( avail_kb < need_kb )); then
    rm -rf "$STAGE"
    die "Not enough free disk space in ${root}: $(( avail_kb / 1024 )) MB free, $(( need_kb / 1024 )) MB needed (images$([ "$here_need_kb" -gt 0 ] || echo ' and the restore point'))." \
      "Free some space (docker image prune removes unused images), then re-run: ./update.sh ${VERSION}. Nothing was changed."
  fi
  if (( here_need_kb > 0 )); then
    avail_kb="$(avail_kb_of .)"
    if [[ "$avail_kb" =~ ^[0-9]+$ ]] && (( avail_kb < here_need_kb )); then
      rm -rf "$STAGE"
      die "Not enough free disk space in ${PWD}: $(( avail_kb / 1024 )) MB free, $(( here_need_kb / 1024 )) MB needed for the restore point in ${BACKUP_DIR}/." \
        "Free some space, or take your own snapshot and pass --own-snapshot, then re-run: ./update.sh ${VERSION}. Nothing was changed."
    fi
  fi
  if ! stuck_out="$(report_stuck_services compose_cur 2>&1)"; then
    err "Warning: not every service of ${from} is healthy right now:" "$stuck_out" ""
  fi
  # the backup service exits on a bad time and restarts forever; caught here, before anything changes
  if bundled_db && ! backup_time_ok; then
    rm -rf "$STAGE"
    die "BACKUP_TIME_UTC=$(env_value BACKUP_TIME_UTC) in .env is not a time HH:MM (UTC, 00:00 to 23:59). Nothing was changed." \
      "Fix it (or set BACKUP_NIGHTLY=false), then re-run: ./update.sh ${VERSION}"
  fi

  # 6. .env. The copy-off-this-server question comes after sync_env: the keys it generates (DB_MONITOR_PASSWORD,
  # GRAFANA_ADMIN_PASSWORD, ...) must be in the copy the admin confirms.
  PHASE="env"
  if [ ! -e ".env.pre-${VERSION}" ]; then
    cp -p .env ".env.pre-${VERSION}"
    chmod 600 ".env.pre-${VERSION}"
  fi
  run_pre_env_steps
  sync_env
  run_pre_steps
  check_copies
  say

  # A *.override.yml is added to every compose call of the new version too: one written for the services of
  # the running version (1.7's adapter_* services) would break every call, and one that pins our images to
  # another tag would fail the check after the switch.
  # It must fit the running version too (with the .env as sync_env and the pre-steps left it): the automatic
  # rollback and --rollback start that version's compose file with it, and one that fits only the new version
  # would start no services there (step 5 read the running services with the old .env).
  if [ ${#OVERRIDE_ARGS[@]} -gt 0 ] && ! check_out="$(compose_cur --profile '*' config -q 2>&1)"; then
    if docker compose -p "$PROJECT" --project-directory . --env-file .env -f "$COMPOSE_FILE" --profile '*' config -q > /dev/null 2>&1; then
      err "$check_out"
      die "Your ${OVERRIDE_ARGS[1]} doesn't fit the services of the running version ${from} (see the error above), so a rollback to ${from} couldn't start it." \
        "It is added to every compose call of both versions, so it has to fit ${from} and ${VERSION}. Split it: keep what fits both in ${OVERRIDE_ARGS[1]}, move the rest out of this directory until the update is done and the rollback window has passed, then re-run: ./update.sh ${VERSION}" \
        "The running version was not touched (new keys in .env don't affect it)."
    fi
  fi
  if [ ${#OVERRIDE_ARGS[@]} -gt 0 ]; then
    if ! check_out="$(compose_staged --profile '*' config -q 2>&1)"; then
      if docker compose -p "$PROJECT" --project-directory . --env-file .env -f "${STAGE}/bundle/${COMPOSE_FILE}" --profile '*' config -q > /dev/null 2>&1; then
        err "$check_out"
        die "Your ${OVERRIDE_ARGS[1]} doesn't fit the services of ${VERSION} (see the error above)." \
          "Change it for ${VERSION}, or move it out of this directory, then re-run: ./update.sh ${VERSION}" \
          "The running version was not touched (new keys in .env don't affect it)."
      fi
    else
      while IFS= read -r p; do
        if [[ "$p" == *"/player-pulse-"* && "${p##*:}" != "$VERSION" ]]; then
          die "Your ${OVERRIDE_ARGS[1]} sets the image ${p}; ${VERSION} needs its own images, so the update would fail its check." \
            "Remove that image: line from ${OVERRIDE_ARGS[1]}, then re-run: ./update.sh ${VERSION}" \
            "The running version was not touched (new keys in .env don't affect it)."
        fi
      done < <(compose_staged --profile '*' config --images 2>/dev/null || true)
    fi
  fi

  # 7. images
  PHASE="images"
  if [ -n "$OFFLINE_FILE" ]; then
    say "Loading the images of ${VERSION} from the offline bundle..."
    if ! docker load -i "${STAGE}/images.tar"; then
      die "Loading the images failed (see the error above). The running version was not touched." "Re-run the same command."
    fi
    tag_loaded_images || die "Tagging the loaded images failed (see the error above). The running version was not touched." "Re-run the same command."
  else
    for p in $(env_value COMPOSE_PROFILES | tr ',' ' '); do
      profile_args+=(--profile "$p")
    done
    profile_args+=(--profile migrate)
    say "Pulling the images of ${VERSION} (the running version keeps serving)..."
    if ! compose_staged "${profile_args[@]}" pull; then
      die "Pulling the images failed (see the error above). The running version was not touched." "Re-run the same command."
    fi
  fi
  # before anything is stopped or started: the running version still serves
  say "Checking the images against images.lock..."
  if ! verify_staged_images; then
    rm -rf "$STAGE"
    die "The images of ${VERSION} are not the ones its release was built with (see above). Nothing was changed; the running version was not touched." \
      "Download the release again and re-run: ./update.sh ${VERSION}"
  fi

  # the new image's doctor, while the old version still serves (index Settled 15): the installed version may have
  # none. MIG is left out (migrate status below reads the schema and decides; a pending migration would make every
  # update warn). A run that continues a saved plan skips it: the first attempt ran it, and roles may be stopped.
  if [ -z "$plan_mode" ]; then
    say "Checking the settings and services with ${VERSION} (player-pulse doctor)..."
    doctor_rc=0
    doctor_areas="CFG,DB,KV,S3,TIME,LIC,KEY,NET"
    # An update from 1.7 runs the bundled Redis, not Valkey: the new image's cache check has nothing to reach until
    # the switch starts Valkey (verify checks it after the start).
    if profile_active bundled-redis && [ -z "$(compose_cur ps -q valkey 2>/dev/null || true)" ]; then
      doctor_areas="CFG,DB,S3,TIME,LIC,KEY,NET"
    fi
    run_doctor compose_staged "$doctor_areas" || doctor_rc=$?
    case "$doctor_rc" in
      0) ;;
      3)
        # the report above shows the warnings; --yes and a run without a terminal continue
        if [ "$ASSUME_YES" = false ] && interactive; then
          read -r -p "Continue the update to ${VERSION}? [Y/n] " answer || answer=n
          if [[ "$answer" =~ ^[Nn] ]]; then
            die "Stopped. Nothing was changed; the running version was not touched."
          fi
        fi
        ;;
      1)
        # the stage stays: a re-run reuses the pulled images and the checked files
        die "The checks of ${VERSION} found a problem (above). The running version was not touched." \
          "Fix it, then re-run: ./update.sh ${VERSION}"
        ;;
      *)
        die "update.sh called doctor wrongly (exit ${doctor_rc}). Nothing was changed; send this output to support."
        ;;
    esac
  fi

  # the database state and the migration plan, from the new image (migrate status)
  if ! migrate_status compose_staged; then
    if [ "$plan_mode" = "stopped" ]; then
      die "An earlier attempt of this update stopped ${plan_roles//,/, }; they may still be stopped." \
        "Re-run the same command once the database is reachable, or send this output to support."
    fi
    die "The running version was not touched. Send this output to support."
  fi
  db_now="$MS_DB"
  if [ "$MS_STATE" = "ahead" ]; then
    die "The database is newer than ${VERSION} (version ${MS_DB}; ${VERSION} knows up to ${MS_LATEST}). Nothing was changed." \
      "An update can't go onto a newer database. To go back one step use: ./update.sh --rollback"
  fi
  # An installed version always has a schema: an empty database is a failed restore or a wrong DB_NAME, and
  # migrating it would build a fresh CRM and, once healthy, rotate a real restore point away.
  if [ "$MS_STATE" = "empty" ]; then
    if [ "$plan_mode" = "stopped" ]; then
      err "An earlier attempt of this update stopped ${plan_roles//,/, }; they may still be stopped."
    fi
    die "The database has no Player Pulse schema, but ${from} is installed. Nothing was changed." \
      "Check DB_NAME in .env, or finish the restore first (./restore.sh, ${GUIDE_BACKUPS}), then re-run: ./update.sh ${VERSION}"
  fi
  # A version found dirty here is never marked clean (migrate up runs without --clean-dirty): the earlier run may
  # have been killed after the database committed the file but before it wrote the clean mark (W02), and forcing
  # the version back would run the file twice. Only a failure migrate up itself just saw is marked clean by it.
  if [ "$MS_DIRTY" = "true" ]; then
    if [ "$plan_mode" = "stopped" ]; then
      # the earlier attempt's migrate step failed or was cut off: record it, so --rollback can start the
      # installed version once the restore point is restored
      echo "time=$(utc_now) from=${from} to=${VERSION} mode=stopped result=migrate-failed db_before=$(plan_field db_before) db_after=${db_now} stop_from=${plan_stop_from} stop_roles=$(plan_field stop_roles) migrate_s=- restore=$(plan_field restore)" >> "$UPDATE_LOG"
      err "A database migration of the earlier attempt of this update stopped halfway (version ${db_now}, dirty)."
      err "${plan_roles//,/, } stay stopped."
      print_restore_steps "$(plan_field restore)"
      exit 1
    fi
    die "A database migration stopped halfway (version ${db_now}, dirty). The running version was not touched." \
      "Send this output to support."
  fi
  # state behind: the plan below; current: nothing to apply, migrate up still runs (a no-op for the
  # schema; it bootstraps the super admin and backfills the default email templates, as every update did)
  db_before="$db_now"
  if (( MS_STOP_FROM > 0 )); then
    update_mode="stopped"
    stop_from="$MS_STOP_FROM"
  fi
  # an earlier attempt of this update already ran migrations past its stop migration with the app stopped:
  # continue that attempt (its mode, starting version, roles and restore point), never plan it again as live
  if [ "$plan_mode" = "stopped" ] && [[ "$plan_stop_from" =~ ^[0-9]+$ ]] && (( db_now >= plan_stop_from )); then
    continuing=true
    update_mode="stopped"
    stop_from="$plan_stop_from"
    db_before="$(plan_field db_before)"
    restore="$(plan_field restore)"
  fi
  if [ "$update_mode" = "stopped" ]; then
    # the roles to stop: release.env's override (set in step 4), else the ones the earlier attempt stopped, else
    # the image's roles for its pending stop migrations (empty = every app role). A continued attempt with stop
    # migrations still pending stops their roles too.
    if [ -z "$stop_roles_declared" ]; then
      stop_roles_src="$MS_STOP_ROLES"
      if [ "$continuing" = true ]; then
        stop_roles_src="$(plan_field stop_roles)"
        [ "$stop_roles_src" != "all" ] || stop_roles_src=""
        stop_roles_src="${stop_roles_src//,/ }"
        if [ -n "$stop_roles_src" ] && (( MS_STOP_FROM > 0 )); then
          if [ -z "$MS_STOP_ROLES" ]; then
            stop_roles_src=""
          else
            for role in $MS_STOP_ROLES; do
              [[ " ${stop_roles_src} " == *" ${role} "* ]] || stop_roles_src+=" ${role}"
            done
          fi
        fi
      fi
      if ! set_stop_list "$stop_roles_src"; then
        [ "$continuing" = false ] || die "Nothing more was changed; contact support."
        die "The running version was not touched. Contact support."
      fi
    fi
    if [ ${#stop_list[@]} -eq 0 ]; then
      die "This update needs the app stopped, but no app role to stop was found. The running version was not touched." \
        "Contact support."
    fi
    STOP_LIST_TEXT="${stop_list[*]}"
    say
  fi
  if [ "$continuing" = true ]; then
    say "An earlier attempt of this update already changed the database with ${plan_roles//,/, } stopped"
    say "(from version ${db_before}; it is at ${db_now} now). This run continues it: ${stop_list[*]} stay stopped,"
    say "the rest of the migrations run, and ${VERSION} starts. The restore point of that attempt: ${restore:-none}"
    confirm_or_stop "Continue the update to ${VERSION}?" "Nothing more was changed; ${stop_list[*]} may still be stopped."
  elif [ "$update_mode" = "stopped" ]; then
    if [ "$stop_roles_log" = "all" ]; then
      say "This update stops the CRM while the database is updated."
      [ -z "$MS_STOP_NOTES" ] || say "$MS_STOP_NOTES"
      say "Staff can't work and integrations get errors until the new version is up."
    else
      say "This update stops ${stop_list[*]} while the database is updated."
      [ -z "$MS_STOP_NOTES" ] || say "$MS_STOP_NOTES"
      say "Everything else keeps serving."
      for role in "${stop_list[@]}"; do
        say "  - ${role}: $(role_impact "$role")"
      done
    fi
    say "Going back later rolls these database changes back the same way (another stop of about the same length)."
    if [ "$stop_roles_log" = "all" ]; then
      confirm_or_stop "Stop the CRM and continue?" "Nothing was stopped; the running version was not touched."
    else
      confirm_or_stop "Stop ${stop_list[*]} and continue?" "Nothing was stopped; the running version was not touched."
    fi
  else
    stop_roles_log="-"
  fi

  # 8. database roles, with the new release's files and the new image (its scram-verifier). The installed
  # postgres/ is kept in .update/ first (unless .update/previous/ already holds the installed version's files);
  # the switch copies it into .update/previous/.
  PHASE="roles"
  if ! previous_holds "$from" && [ ! -d "$INSTALLED_POSTGRES_DIR" ] && [ -d postgres ]; then
    cp -Rp postgres "$INSTALLED_POSTGRES_DIR"
  fi
  mkdir -p postgres
  cp -Rp "${STAGE}/bundle/postgres"/. postgres/
  chmod 755 postgres
  if bundled_db || [ "$managed_roles_changed" = true ]; then
    say "Updating database roles..."
    cp -p "${STAGE}/bundle/${COMPOSE_FILE}" "$ROLES_COMPOSE_FILE"
    if ! COMPOSE_PROJECT_NAME="$PROJECT" ./postgres/apply-roles.sh "$ROLES_COMPOSE_FILE"; then
      rm -f "$ROLES_COMPOSE_FILE"
      die "Updating database roles failed (see the error above). The running version was not touched." \
        "A missing *_PASSWORD in .env can be added as KEY=<value from: openssl rand -hex 32>." \
        "Once fixed, re-run: ./update.sh ${VERSION}"
    fi
    rm -f "$ROLES_COMPOSE_FILE"
  fi

  # 9. restore point: the questions now. The dump itself is written in step 10, after a stopped update has
  # stopped the app roles: a dump taken while they still wrote would lose those writes on a restore. An attempt
  # that continues an earlier one keeps that attempt's restore point: the database is already past the stop
  # migration, so a dump now isn't the state before the update.
  PHASE="restore"
  if [ "$continuing" = true ]; then
    say "Keeping the restore point of the earlier attempt: ${restore:-none}"
    if [[ "$restore" == "${BACKUP_DIR}/"* ]] && [ ! -f "$restore" ]; then
      err "Warning: ${restore} is gone; the way back is ./update.sh --rollback (the down steps)."
    fi
    RESTORE_POINT="$restore"
  else
    ask_restore_point
  fi

  # the nightly backup stops before the first migration of either mode (the live part below included)
  stop_backup

  # 10. A stopped update first runs the files below its first stop migration while the old version still serves
  # (index Settled 11): they are expand-only, and migrate up marks a failed single-transaction file clean itself.
  # No plan is saved yet: a stop in this part leaves the old version serving, and a re-run plans again.
  if [ "$update_mode" = "stopped" ] && [ "$continuing" = false ] && (( stop_from - 1 > db_before )); then
    PHASE="migrate-live"
    live_part=true
    say "Running the database migrations below ${stop_from} while ${from} keeps serving..."
    t0="$(date +%s)"
    migrate_up "$(( stop_from - 1 ))" "$db_before"
    t1="$(date +%s)"
    if [ "$MU_RC" -ne 0 ]; then
      err ""
      err "The database migrations of ${VERSION} below ${stop_from} failed."
      [ -z "$MU_ERROR" ] || say "$MU_ERROR"
      err "Last lines:"
      tail -n 30 "${STAGE}/migrate.log" >&2 || true
      if [ "$plan_mode" = "stopped" ] && [ "$MU_STATE" = "failed" ]; then
        # an earlier attempt may have left the roles stopped: the database is one the old version runs on
        compose_cur up -d --no-deps "${stop_list[@]}" || true
      fi
      start_backup_again
      rm -f "$PLAN_FILE"
      if [ "$MU_STATE" = "failed" ]; then
        (( MU_AFTER <= db_before )) || warn_plain_up "$from"
        die "The old version is still serving; nothing was stopped or switched." \
          "Re-run the same command, or send this output to support."
      fi
      if [ "$MU_STATE" = "dirty" ]; then
        die "A migration below ${stop_from} stopped halfway (version ${MU_AFTER}, dirty). The old version is still serving; nothing was stopped. No restore point was taken yet." \
          "Send this output to support."
      fi
      die "The old version is still serving; nothing was stopped. No restore point was taken yet." \
        "Send this output to support."
    fi
    say "The migrations up to ${MU_AFTER} ran in $(( t1 - t0 )) s; ${from} keeps serving."
    db_text="The migrations up to ${MU_AFTER} already ran; ${from} works with them."
    db_before="$MU_AFTER"
  fi

  # Then: stop (stopped mode), restore point, migrations. The plan is saved first, so a re-run after a stop from
  # here on continues this update.
  write_plan migrate "$from" "$VERSION" "$update_mode" "$db_before" "-" "$stop_from" "$stop_roles_log" "-" "${restore:--}"
  if [ "$update_mode" = "stopped" ]; then
    PHASE="stopping"
    say "Stopping ${stop_list[*]} for the database update..."
    if ! compose_cur stop "${stop_list[@]}"; then
      if [ "$continuing" = true ]; then
        backup_note
        die "Stopping ${stop_list[*]} failed (see the error above). Re-run the same command."
      fi
      compose_cur up -d --no-deps "${stop_list[@]}" || true
      start_backup_again
      rm -f "$PLAN_FILE"
      [ "$live_part" = false ] || warn_plain_up "$from"
      die "Stopping ${stop_list[*]} failed (see the error above); they were started again. ${db_text}" \
        "Re-run the same command."
    fi
  fi
  if [ "$continuing" = false ]; then
    if ! write_restore_point "$from"; then
      start_backup_again
      if [ "$update_mode" = "stopped" ]; then
        compose_cur up -d --no-deps "${stop_list[@]}" || true
        rm -f "$PLAN_FILE"
        [ "$live_part" = false ] || warn_plain_up "$from"
        die "${stop_list[*]} were started again. ${db_text}" "Re-run: ./update.sh ${VERSION}"
      fi
      die "The running version was not touched." "Re-run: ./update.sh ${VERSION}"
    fi
    restore="$RESTORE_POINT"
    write_plan migrate "$from" "$VERSION" "$update_mode" "$db_before" "-" "$stop_from" "$stop_roles_log" "-" "$restore"
  fi
  if ! bundled_db; then
    say "########################################################################"
    say "# Point-in-time recovery target, just before the migrations:"
    say "#   ${restore} (UTC)"
    say "########################################################################"
  fi
  if [ "$update_mode" = "live" ]; then
    PHASE="migrate-live"
    say "Running the database migrations of ${VERSION} while ${from} keeps serving..."
  else
    PHASE="migrate-stopped"
    say "Running the database migrations of ${VERSION}..."
  fi
  t0="$(date +%s)"
  # the version the database is at now: db_before, or the later db_now of an attempt this run continues
  n="$db_now"
  if [[ "$db_before" =~ ^[0-9]+$ ]] && (( db_before > db_now )); then
    n="$db_before"
  fi
  migrate_up "" "$n"
  t1="$(date +%s)"
  migrate_s=$(( t1 - t0 ))
  if [ "$MU_RC" -ne 0 ]; then
    err ""
    err "The database migrations of ${VERSION} failed."
    # one line, never a secret (the binary redacts it); not written to .update_log
    [ -z "$MU_ERROR" ] || say "$MU_ERROR"
    err "Last lines:"
    tail -n 30 "${STAGE}/migrate.log" >&2 || true
    if [ "$MU_STATE" = "current" ]; then
      # every migration ran; only the setup after them (super admin, default email templates) failed
      err "The database has every migration of ${VERSION} (version ${MU_AFTER}); only the setup after the migrations failed (see the error above)."
      if [ "$update_mode" = "live" ]; then
        start_backup_again
        rm -f "$PLAN_FILE"
        (( MU_AFTER <= db_before )) || warn_plain_up "$from"
        die "The old version is still serving; nothing was switched." "Re-run: ./update.sh ${VERSION}"
      fi
      db_after="$MU_AFTER"
      echo "time=$(utc_now) from=${from} to=${VERSION} mode=${update_mode} result=migrate-failed db_before=${db_before} db_after=${db_after} stop_from=${stop_from} stop_roles=${stop_roles_log} migrate_s=${migrate_s} restore=${restore}" >> "$UPDATE_LOG"
      err "${stop_list[*]} stay stopped. Re-run ./update.sh ${VERSION}: it continues this update."
      backup_note
      err "Or go back instead:"
      print_restore_steps "$restore"
      exit 1
    fi
    if [ "$update_mode" = "live" ]; then
      start_backup_again
      rm -f "$PLAN_FILE"
      if [ "$MU_STATE" = "failed" ]; then
        (( MU_AFTER <= db_before )) || warn_plain_up "$from"
        die "The old version is still serving; nothing was switched." \
          "Re-run the same command, or send this output to support."
      fi
      if [ "$MU_STATE" = "dirty" ]; then
        die "The old version is still serving; nothing was switched. The database stays marked half-migrated (version ${MU_AFTER}, dirty)." \
          "Send this output to support."
      fi
      die "The old version is still serving; nothing was switched. The state of the database is unknown (see above)." \
        "Send this output to support."
    fi
    # A failure below the stop migration that left nothing behind (migrate up marked a failed single-transaction
    # file clean, the stop migration itself included) leaves a database the old version runs on: start it again.
    # A database at the stop migration or past it, dirty, or unknown keeps the roles stopped: only the restore
    # point (taken with them stopped, so it holds every write) or --rollback brings it back. A continued attempt
    # is past the stop migration already: it never starts the old roles.
    if [ "$continuing" = false ] && [ "$MU_STATE" = "failed" ] && (( MU_AFTER >= db_before && MU_AFTER < stop_from )); then
      compose_cur up -d --no-deps "${stop_list[@]}" || true
      start_backup_again
      rm -f "$PLAN_FILE"
      warn_plain_up "$from"
      die "The old version is serving again; nothing was switched." \
        "Re-run the same command, or send this output to support."
    fi
    db_after="${MU_AFTER:--}"
    echo "time=$(utc_now) from=${from} to=${VERSION} mode=${update_mode} result=migrate-failed db_before=${db_before} db_after=${db_after} stop_from=${stop_from} stop_roles=${stop_roles_log} migrate_s=${migrate_s} restore=${restore}" >> "$UPDATE_LOG"
    err "The database is between two versions; ${stop_list[*]} stay stopped."
    backup_note
    print_restore_steps "$restore"
    exit 1
  fi
  db_after="$MU_AFTER"
  say "Database updated in ${migrate_s} s."
  for n in $MU_CLEANED; do
    say "Migration ${n} failed earlier and left nothing; it ran again."
  done

  finish_update
}

# Steps 11-14: the switch, the checks after it, and recording the update. Runs inside update() (its locals:
# from, update_mode, db_before, db_after, stop_from, stop_roles_log, migrate_s, restore), also when a re-run
# continues an interrupted switch ($1 = continued).
finish_update() {
  local f item ok old_image rc ids since=()

  # 11. switch. The plan says so first: a re-run after a stop from here on only continues the switch.
  PHASE="switch"
  write_plan switch "$from" "$VERSION" "$update_mode" "$db_before" "$db_after" "$stop_from" "$stop_roles_log" "$migrate_s" "$restore"
  say "Switching to ${VERSION}..."
  # .update/previous/ gets the installed version's files, unless an earlier attempt already put them there
  # (the install directory may hold some files of ${VERSION} by now). Built aside and swapped in whole.
  if ! previous_holds "$from"; then
    rm -rf "$PREVIOUS_NEW_DIR"
    mkdir -p "$PREVIOUS_NEW_DIR"
    cp -p "$COMPOSE_FILE" "$PREVIOUS_NEW_DIR"/
    [ ! -f "$RELEASE_FILE" ] || cp -p "$RELEASE_FILE" "$PREVIOUS_NEW_DIR"/
    [ ! -d "$INSTALLED_POSTGRES_DIR" ] || cp -Rp "$INSTALLED_POSTGRES_DIR" "${PREVIOUS_NEW_DIR}/postgres"
    [ ! -d docs ] || cp -Rp docs "${PREVIOUS_NEW_DIR}/docs"
    [ ! -d backup ] || cp -Rp backup "${PREVIOUS_NEW_DIR}/backup"
    # restore.sh belongs to its version (it calls that version's subcommands): a rollback puts the old one
    # back, or removes it when the old version had none (put_back_previous)
    [ ! -f restore.sh ] || cp -p restore.sh "${PREVIOUS_NEW_DIR}/"
    [ ! -f capacity-check.sh ] || cp -p capacity-check.sh "${PREVIOUS_NEW_DIR}/"
    [ ! -d load ] || cp -Rp load "${PREVIOUS_NEW_DIR}/load"
    echo "$from" > "${PREVIOUS_NEW_DIR}/${BUNDLE_VERSION_FILE}"
    rm -rf "$PREVIOUS_DIR"
    mv "$PREVIOUS_NEW_DIR" "$PREVIOUS_DIR"
  fi
  rm -rf "$INSTALLED_POSTGRES_DIR"
  for f in "$COMPOSE_FILE" install.sh preflight.sh restore.sh capacity-check.sh "$RELEASE_FILE" .env.example README.md CHANGELOG.md THIRD_PARTY.md third-party.lock; do
    [ ! -f "${STAGE}/bundle/${f}" ] || cp -p "${STAGE}/bundle/${f}" "$f"
  done
  for item in docs proxy monitoring postgres backup load; do
    if [ -d "${STAGE}/bundle/${item}" ]; then
      mkdir -p "$item"
      # a running Grafana executes its plugin binaries (monitoring/grafana/plugins): writing over one fails with
      # "Text file busy", so each file the new bundle brings is unlinked first; the process keeps the old inode
      (cd "${STAGE}/bundle/${item}" && find . -type f) | while IFS= read -r f; do rm -f "${item}/${f}"; done
      cp -Rp "${STAGE}/bundle/${item}"/. "$item"/
    fi
  done
  # the backup services run as uid 10001 and read backup/*.sh through a read-only mount: an archive unpacked
  # under a hardened umask (027, 077) leaves them unreadable
  if [ -d backup ]; then
    chmod 755 backup
    chmod -R a+rX backup
  fi
  cp -p "${STAGE}/bundle/update.sh" ./.update.sh.new
  mv ./.update.sh.new update.sh
  run_switch_steps
  mkdir -p certs
  chmod 755 certs
  say "Starting ${VERSION} and waiting until it's healthy (up to $(( WAIT_TIMEOUT_SECONDS / 60 )) minutes)..."
  ok=true
  # verify counts only the copies started since the switch. Not on a continued switch: the copies the first
  # attempt already recreated are left running by this up and started before it. PP-VER-002 still fails any
  # copy that reports another version.
  [ "${1:-}" = continued ] || since=(--since "$(utc_now)")
  compose_cur up -d --wait --wait-timeout "$WAIT_TIMEOUT_SECONDS" --remove-orphans || ok=false
  # that up started the new version's backup services; the auto rollback's start_previous starts the old ones
  BACKUP_STOPPED=()

  # 12. post-checks: the image label and every copy of each role healthy (cheap, before verify's wait), then
  # player-pulse verify of the new compose (every role reports ${VERSION} with a copy started since the switch,
  # the workers are alive; it needs one live copy per role, so the copies are counted here)
  if [ "$ok" = true ]; then
    ids="$(compose_cur ps -q 2>/dev/null || true)"
    while IFS= read -r item; do
      [ -n "$item" ] || continue
      old_image="$(docker inspect -f '{{.Config.Image}}' "$item" 2>/dev/null || true)"
      if [[ "$old_image" == *"/player-pulse-"* && "${old_image##*:}" != "$VERSION" ]]; then
        err "A service still runs ${old_image}."
        ok=false
      fi
    done <<< "$ids"
    copies_healthy "$ids" || ok=false
  fi
  if [ "$ok" = true ]; then
    say "Checking that every role runs ${VERSION} (player-pulse verify)..."
    rc=0
    run_tool compose_cur verify "${since[@]}" --roles "$(app_roles_csv compose_cur)" || rc=$?
    case "$rc" in
      # 3: verify has no warning codes today; a future one is shown, not fatal
      0 | 3) ;;
      1)
        err "Not every role reports ${VERSION} (see the verify report above)."
        ok=false
        ;;
      *)
        err "Not every role reports ${VERSION}: update.sh called verify wrongly (exit ${rc}); send this output to support."
        ok=false
        ;;
    esac
  fi

  # 13. not healthy
  if [ "$ok" = false ]; then
    err ""
    err "${VERSION} didn't come up healthy. Not healthy:"
    report_stuck_services compose_cur || true
    if [ "$update_mode" = "live" ]; then
      echo "time=$(utc_now) from=${from} to=${VERSION} mode=live result=unhealthy db_before=${db_before} db_after=${db_after} stop_from=- stop_roles=- migrate_s=${migrate_s} restore=${restore}" >> "$UPDATE_LOG"
      err "Rolling back to ${from} automatically..."
      PHASE="autorollback"
      put_back_previous "$VERSION"
      rm -f "$PLAN_FILE"
      PHASE=""
      # the update is over: its stage (with images.tar on an offline update) is dead weight
      rm -rf "$STAGE"
      if start_previous && verify_rolled_back "$from"; then
        echo "time=$(utc_now) action=rollback from=${VERSION} to=${from} mode=live result=ok db_after=-" >> "$UPDATE_LOG"
        warn_plain_up "$from"
        die "Updated to ${VERSION} but it didn't come up healthy; rolled back to ${from}. Nothing was lost." \
          "Send the output above (and the logs of the services named) to support."
      fi
      echo "time=$(utc_now) action=rollback from=${VERSION} to=${from} mode=live result=unhealthy db_after=-" >> "$UPDATE_LOG"
      err "The rollback to ${from} didn't come up healthy either:"
      report_stuck_services compose_cur || true
      die "The files and .env of ${from} are back in place. Start it again once fixed:" "  $(rollback_command_hint)"
    fi
    # stopped: never rolled back automatically (index §5), whatever an earlier attempt planned
    record_version "$from"
    echo "time=$(utc_now) from=${from} to=${VERSION} mode=stopped result=unhealthy db_before=${db_before} db_after=${db_after} stop_from=${stop_from} stop_roles=${stop_roles_log} migrate_s=${migrate_s} restore=${restore}" >> "$UPDATE_LOG"
    rm -f "$PLAN_FILE"
    PHASE=""
    # --rollback works from the installed files and .update/previous/, not from the stage
    rm -rf "$STAGE"
    err ""
    err "This update changed the database with the app stopped, so it isn't rolled back automatically."
    err "Two ways back:"
    err "  - ./update.sh --rollback: rolls the database changes back with their down steps and starts ${from}"
    err "    (the app stops again for about ${migrate_s} s)"
    err "  - the restore point:"
    print_restore_steps "$restore"
    exit 1
  fi

  # 14. done
  record_version "$from"
  echo "time=$(utc_now) from=${from} to=${VERSION} mode=${update_mode} result=ok db_before=${db_before} db_after=${db_after} stop_from=${stop_from} stop_roles=${stop_roles_log} migrate_s=${migrate_s} restore=${restore}" >> "$UPDATE_LOG"
  rm -f "$PLAN_FILE"
  PHASE="post"
  run_post_steps
  # .env copies of earlier updates hold the same secrets; only the one a --rollback needs stays
  for f in .env.pre-*; do
    [ ! -f "$f" ] || [ "$f" = ".env.pre-${VERSION}" ] || rm -f -- "$f"
  done
  rotate_dumps "$restore"
  record_restore_point "$restore"
  say "Removing images neither ${VERSION} nor ${from} uses..."
  clean_images
  rm -rf "$STAGE"
  PHASE=""

  say
  say "Update to ${VERSION} complete. All services are healthy."
  say "See what's new: https://github.com/${REPO}/releases/tag/v${VERSION}"
  # 1.8.0-0 sorts before every 1.8.0 pre-release: any 1.7 install, never a 1.8.0-rc
  if version_lt "$from" "1.8.0-0"; then
    say "Everyone logs in once more: sessions moved to the database."
  fi
  if profile_active monitoring; then
    if [ "$(env_value ALERT_SMTP_ENABLED)" != true ]; then
      err ""
      err "Monitoring is on but email alerts are off: alerts show only in Grafana. Set ALERT_SMTP_* in .env (docs/monitoring.md)."
    fi
    if [ -z "$(env_value WATCHDOG_URL)" ]; then
      err ""
      err "Monitoring has no watchdog: nothing tells you if the monitoring stack itself stops. Set WATCHDOG_URL in .env (docs/monitoring.md)."
    fi
  fi
  if grep -qE "^BIND_ADDRESS=[\"']?0\.0\.0\.0[\"']?([[:space:]]|$)" .env; then
    err ""
    err "Warning: BIND_ADDRESS=0.0.0.0 in .env publishes the app's ports on every network interface,"
    err "so they can be reached around your reverse proxy. Set it to 127.0.0.1 (proxy on this server)"
    err "or this server's private IP; see ${GUIDE_PROXY}."
  fi
  if [ -f "$ENV_STALE_FILE" ]; then
    say
    say "########################################################################"
    say "# This update added new generated secrets to .env. The copy of .env you"
    say "# kept off this server doesn't have them: copy .env off this server again."
    say "########################################################################"
    rm -f "$ENV_STALE_FILE"
  fi
  if [ -f "$ADMIN_PASSWORD_FILE" ]; then
    say
    say "Next step: ${ADMIN_PASSWORD_FILE} still holds the initial admin password. Change that password, then delete the file."
  fi
}

main() {
  local override_file
  while [ $# -gt 0 ]; do
    case "$1" in
      --help|-h) MODE="help" ;;
      --check) MODE="check" ;;
      --rollback) MODE="rollback" ;;
      --yes) ASSUME_YES=true ;;
      --non-interactive) NON_INTERACTIVE=true ;;
      --own-snapshot) OWN_SNAPSHOT=true ;;
      --env-copied) ENV_COPIED=true ;;
      --offline=*) OFFLINE_FILE="${1#--offline=}" ;;
      --offline)
        [ $# -ge 2 ] || die "--offline needs the offline bundle file. Nothing was changed."
        OFFLINE_FILE="$2"
        shift
        ;;
      -*)
        err "Unknown option: $1. Nothing was changed."
        err ""
        usage >&2
        exit 1
        ;;
      *) VERSION="$1" ;;
    esac
    shift
  done

  if [ "$MODE" = "help" ]; then
    usage
    exit 0
  fi

  if [ -n "$OFFLINE_FILE" ]; then
    [ -f "$OFFLINE_FILE" ] && [ -r "$OFFLINE_FILE" ] || die "Can't read the offline bundle ${OFFLINE_FILE}. Nothing was changed."
    OFFLINE_FILE="$(cd "$(dirname "$OFFLINE_FILE")" && pwd)/$(basename "$OFFLINE_FILE")"
  fi

  # the arguments again, with the offline file as an absolute path, for a hand-off
  ARGS=()
  [ -z "$VERSION" ] || ARGS+=("$VERSION")
  [ "$ASSUME_YES" = false ] || ARGS+=(--yes)
  [ "$NON_INTERACTIVE" = false ] || ARGS+=(--non-interactive)
  [ "$OWN_SNAPSHOT" = false ] || ARGS+=(--own-snapshot)
  [ "$ENV_COPIED" = false ] || ARGS+=(--env-copied)
  [ -z "$OFFLINE_FILE" ] || ARGS+=(--offline "$OFFLINE_FILE")

  if [ -n "${PP_INSTALL_DIR:-}" ]; then
    cd "$PP_INSTALL_DIR" || die "Can't enter the install directory ${PP_INSTALL_DIR}. Nothing was changed."
  else
    cd "$(dirname "${BASH_SOURCE[0]}")" || exit 1
  fi

  if [ "$MODE" = "check" ]; then
    check_for_update
  fi

  say "Player Pulse update script for bundle ${SCRIPT_BUNDLE_VERSION}"
  say

  # 1. checks
  if ! compose_version_ok; then
    die "Docker Compose ${MIN_COMPOSE_VERSION} or newer is needed (found: $(docker compose version --short 2>/dev/null || echo none))." \
      "Upgrade it (https://docs.docker.com/compose/install/linux/), then re-run. Nothing was changed."
  fi
  if ! docker_version_ok; then
    die "Docker Engine ${MIN_DOCKER_MAJOR} or newer is needed (found: $(docker version -f '{{.Server.Version}}' 2>/dev/null || echo none))." \
      "Upgrade it (https://docs.docker.com/engine/install/), then re-run. Nothing was changed."
  fi
  if [ ! -f .env ]; then
    die ".env not found: this doesn't look like an existing installation." \
      "Run ./install.sh to set up a new installation. Nothing was changed."
  fi
  PROJECT="$(project_name)"
  [ -n "$PROJECT" ] || die "Can't work out the compose project name: set COMPOSE_PROJECT_NAME in .env. Nothing was changed."
  override_file="$(find . -maxdepth 1 -name '*.override.yml' -print -quit)"
  if [ -n "$override_file" ]; then
    say "Using the override file ${override_file}."
    OVERRIDE_ARGS=(-f "$override_file")
  fi
  mkdir -p "$UPDATE_DIR"
  chmod 700 "$UPDATE_DIR"
  acquire_run_lock
  start_run_log
  trap on_exit EXIT
  # an unexpected failure (set -e) or Ctrl-C / a dropped SSH session says what it left behind and what to run
  trap 'on_error $LINENO' ERR
  trap on_signal INT TERM HUP

  refuse_while_migrating

  if [ "$MODE" = "rollback" ]; then
    rollback
  fi

  if [ -z "$VERSION" ]; then
    usage >&2
    exit 1
  fi
  if ! valid_version "$VERSION"; then
    die "Not a valid version: '${VERSION}', expected something like ${SCRIPT_BUNDLE_VERSION}. Nothing was changed."
  fi
  STAGE="${UPDATE_DIR}/${VERSION}"
  update
}

main "$@"
