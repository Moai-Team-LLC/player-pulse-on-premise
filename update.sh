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
#   7. pulls (or loads) the new images while the old version keeps serving, and reads the database version
#   8. updates the database roles
#   9. takes a restore point (bundled database: a pg_dump into backups/)
#  10. runs the database migrations as their own step: while the old version serves ("live"), or with the app
#      stopped when the release declares a migration that needs it ("stopped")
#  11. switches to the new files and starts the new version
#  12. checks every service is healthy; after a live update, a new version that isn't healthy is rolled back
#  14. records the update, runs the one-time steps and removes images neither version uses
# Nothing the running version uses changes before step 8.
set -euo pipefail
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
PREVIOUS_DIR=".update/previous"
# postgres/ as installed, kept when step 8 writes the new release's files there, until the switch moves it
# into .update/previous/
INSTALLED_POSTGRES_DIR=".update/installed-postgres"
ROLES_COMPOSE_FILE=".update-roles-compose.yml"
BACKUP_DIR="backups"
ENV_COPY_FILE=".env_copy_confirmed"
ADMIN_PASSWORD_FILE="initial-admin-password"

GUIDE_PROXY="docs/setup-guide.md, section \"Setting Up Your Reverse Proxy\""
GUIDE_BACKUPS="docs/backups.md"

# services that are not app roles: the stop list of a stopped update never includes them
NOT_APP_ROLES=" postgres redis valkey frontend superadmin migrations migrate victoriametrics victorialogs grafana fluentbit node_exporter postgres_exporter "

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

# Prints KEY's value from .env, without a trailing comment or surrounding quotes.
env_value() {
  grep "^$1=" .env | tail -n1 | cut -d= -f2- | sed -e 's/[[:space:]]#.*//' -e 's/[[:space:]]*$//' -e 's/^"\(.*\)"$/\1/' -e "s/^'\(.*\)'$/\1/" || true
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

utc_now() { date -u +%Y-%m-%dT%H:%M:%SZ; }

# Prints field $2 of an .update_log line $1 (key=value pairs).
log_field() {
  sed -nE "s/.* $2=([^ ]*).*/\1/p" <<< " $1"
}

# The commands that bring back the restore point $1 (a dump path, or a PITR time), printed on a failure that
# leaves the database in between two versions.
print_restore_steps() {
  local restore="$1"
  err ""
  err "To get back to the state before the update:"
  if [[ "$restore" == "${BACKUP_DIR}/"* ]]; then
    err "  1. Restore the restore point taken before the migrations:"
    err "     $(compose_hint) exec -T postgres pg_restore --clean --if-exists -U $(env_value DB_USER) -d $(env_value DB_NAME) < ${restore}"
  elif [ "$restore" = "own-snapshot" ]; then
    err "  1. Restore the snapshot of this server's disk you took before the update."
  else
    err "  1. Restore the database with your provider's point-in-time recovery to ${restore} (UTC)"
    err "     (if the provider restores into a new database, point DB_HOST in .env at it)."
  fi
  err "  2. Then run: ./update.sh --rollback"
  err "  Details: ${GUIDE_BACKUPS}"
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
      die "Copy .env off this server, then re-run with --env-copied. Nothing was changed."
    fi
    if ! read -r -p "Type \"copied\" once .env is copied off this server: " answer || [ "$answer" != "copied" ]; then
      die "Stopped. Copy .env off this server, then re-run the same command. Nothing was changed."
    fi
  fi
  date -u +%Y-%m-%d > "$ENV_COPY_FILE"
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
  volume="$(docker volume ls -q --filter "label=com.docker.compose.project=${PROJECT}" --filter "label=com.docker.compose.volume=redis_data" | head -n1)"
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

run_pre_steps() {
  step_1_8_0_env_copy
}

run_pre_env_steps() {
  step_1_8_0_webhooks_port
}

run_switch_steps() {
  step_1_8_0_profiles
}

run_post_steps() {
  step_1_8_0_redis_volume
  step_1_8_0_obsolete_docs
}

# ── --check ─────────────────────────────────────────────────────────────────────────────────────────────────
# Read-only: the installed version and the latest release (GitHub's "latest" never is a pre-release).
check_for_update() {
  local current latest
  current="$(installed_version)"
  latest="$(curl -sf "https://api.github.com/repos/${REPO}/releases/latest" 2>/dev/null | grep '"tag_name"' | head -n1 | sed -E 's/.*"tag_name": *"v?([^"]+)".*/\1/' || true)"
  if [ -z "$latest" ] || ! valid_version "$latest"; then
    die "Could not reach GitHub to check the latest release. Nothing was changed."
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
    curl -fsSL --retry 3 -o "${STAGE}/${archive}" "${base}/${archive}" || { err "Download of ${base}/${archive} failed."; return 1; }
    curl -fsSL --retry 3 -o "${STAGE}/SHA256SUMS" "${base}/SHA256SUMS" || { err "Download of ${base}/SHA256SUMS failed."; return 1; }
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
# Sets RESTORE_POINT: the dump path, "own-snapshot", or (managed database) empty until step 10 saves the time.
take_restore_point() {
  local from="$1" answer file tmp old
  RESTORE_POINT=""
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
  if [ "$OWN_SNAPSHOT" = true ]; then
    say "Skipping the database dump: you took your own snapshot."
    RESTORE_POINT="own-snapshot"
    return 0
  fi
  mkdir -p "$BACKUP_DIR"
  chmod 700 "$BACKUP_DIR"
  file="${BACKUP_DIR}/pre-update-${from}-to-${VERSION}-$(date -u +%Y%m%dT%H%M%SZ).dump"
  tmp="${file}.partial"
  say "Writing the restore point ${file}..."
  if ! compose_cur exec -T postgres pg_dump -Fc -U "$(env_value DB_USER)" "$(env_value DB_NAME)" > "$tmp"; then
    rm -f "$tmp"
    die "Writing the restore point failed (see the error above). The running version was not touched." \
      "Check free disk space and: $(compose_hint) logs --tail 50 postgres" \
      "Then re-run: ./update.sh ${VERSION}"
  fi
  chmod 600 "$tmp"
  mv "$tmp" "$file"
  # keep the 2 newest pre-update dumps
  # shellcheck disable=SC2012
  ls -1t "$BACKUP_DIR"/pre-update-*.dump 2>/dev/null | tail -n +3 | while IFS= read -r old; do
    rm -f -- "$old"
  done
  RESTORE_POINT="$file"
}

# ── Rollback ────────────────────────────────────────────────────────────────────────────────────────────────
# Puts the previous version's files and .env (saved before the update to $1) back and starts its services
# without its migration step: a 1.7 compose's migrations service would fail on the newer database.
restore_previous_version() {
  local current="$1" item services=()
  if [ -f ".env.pre-${current}" ]; then
    mv ".env.pre-${current}" .env
    chmod 600 .env
  fi
  for item in "$PREVIOUS_DIR"/* "$PREVIOUS_DIR"/.[!.]*; do
    [ -e "$item" ] || continue
    if [ -d "$item" ]; then
      mkdir -p "$(basename "$item")"
      cp -Rp "$item"/. "$(basename "$item")"/
    else
      cp -p "$item" .
    fi
  done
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

rollback_command_hint() {
  local item services=()
  while IFS= read -r item; do
    [ -n "$item" ] && services+=("$item")
  done < <(services_without_migrations compose_cur 2>/dev/null)
  echo "$(compose_hint) up -d --no-deps --wait --remove-orphans ${services[*]}"
}

rollback() {
  local last current history_count mode result to from stop_roles stop_from migrate_s restore target
  local version_line n dirty k db_after="-" roles=() role
  current="$(installed_version)"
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

  # A stopped update whose migrate step failed never switched: the installed version is still the old one,
  # and the admin restored the restore point. Only its stopped services start again.
  if [ "$result" = "migrate-failed" ]; then
    [ "$from" = "$current" ] || die "The last update in ${UPDATE_LOG} doesn't match the installed version ${current}. Nothing was changed."
    say "The update to ${to} stopped halfway through the database migrations."
    say "Only go on once the restore point is restored (see ${GUIDE_BACKUPS}): ${restore}"
    confirm_or_stop "Is the restore point restored? Start ${current} again?" "Nothing was changed."
    if [ -f ".env.pre-${to}" ]; then
      mv ".env.pre-${to}" .env
      chmod 600 .env
    fi
    while IFS= read -r role; do
      [ -n "$role" ] && roles+=("$role")
    done < <(services_without_migrations compose_cur)
    [ ${#roles[@]} -gt 0 ] || die "The compose file lists no services to start. Contact support."
    if ! compose_cur up -d --no-deps --wait --wait-timeout "$WAIT_TIMEOUT_SECONDS" --remove-orphans "${roles[@]}"; then
      echo "time=$(utc_now) action=rollback from=${to} to=${current} mode=${mode} result=unhealthy db_after=-" >> "$UPDATE_LOG"
      err "${current} didn't come up healthy:"
      report_stuck_services compose_cur || true
      die "Start it again once fixed: $(rollback_command_hint)"
    fi
    echo "time=$(utc_now) action=rollback from=${to} to=${current} mode=${mode} result=ok db_after=-" >> "$UPDATE_LOG"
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
  confirm_or_stop "Roll back to ${target}?" "Nothing was changed."

  if [ "$mode" = "stopped" ]; then
    if [ "$stop_roles" = "all" ]; then
      while IFS= read -r role; do roles+=("$role"); done < <(app_roles_of compose_cur)
    else
      IFS=, read -r -a roles <<< "$stop_roles"
    fi
    [ ${#roles[@]} -gt 0 ] || die "No app role to stop found. Nothing was changed; contact support."
    say "Stopping ${roles[*]}..."
    compose_cur stop "${roles[@]}"
    if ! version_line="$(db_version compose_cur)"; then
      print_restore_steps "$restore"
      die "Nothing was rolled back; ${roles[*]} stay stopped."
    fi
    read -r n dirty <<< "$version_line"
    if [ "$dirty" = "true" ]; then
      err "The database is in a half-migrated (dirty) state at version ${n}."
      print_restore_steps "$restore"
      die "Nothing was rolled back; ${roles[*]} stay stopped."
    fi
    k=$(( n - (stop_from - 1) ))
    if (( k >= 1 )); then
      say "Rolling back ${k} database migration(s), from ${n} to $(( stop_from - 1 ))..."
      if ! compose_cur run --rm --no-deps -T migrate ./player-pulse migrate down --steps "$k"; then
        err "Rolling back the database migrations failed (see above)."
        print_restore_steps "$restore"
        die "${roles[*]} stay stopped."
      fi
    fi
    if ! version_line="$(db_version compose_cur)"; then
      print_restore_steps "$restore"
      die "${roles[*]} stay stopped."
    fi
    read -r n dirty <<< "$version_line"
    if [ "$n" != "$(( stop_from - 1 ))" ] || [ "$dirty" != "false" ]; then
      err "After the rollback the database is at version ${n} (dirty: ${dirty}), expected $(( stop_from - 1 ))."
      print_restore_steps "$restore"
      die "${roles[*]} stay stopped."
    fi
    db_after="$n"
  fi

  sed -i.bak '$d' "$VERSION_HISTORY_FILE" && rm -f "${VERSION_HISTORY_FILE}.bak"
  echo "$target" > "$BUNDLE_VERSION_FILE"
  if ! restore_previous_version "$current"; then
    echo "time=$(utc_now) action=rollback from=${current} to=${target} mode=${mode} result=unhealthy db_after=${db_after}" >> "$UPDATE_LOG"
    err "${target} didn't come up healthy:"
    report_stuck_services compose_cur || true
    die "The files and .env of ${target} are back in place. Start it again once fixed:" "  $(rollback_command_hint)"
  fi
  echo "time=$(utc_now) action=rollback from=${current} to=${target} mode=${mode} result=ok db_after=${db_after}" >> "$UPDATE_LOG"
  say
  say "Rolled back to ${target}. All services are healthy."
  exit 0
}

# ── Image cleanup (D-68) ────────────────────────────────────────────────────────────────────────────────────
# Removes our images (${REGISTRY}/player-pulse-*, ${REGISTRY}/third-party/*) that neither the current nor the
# previous compose file uses, and the upstream images of 1.7 when nothing uses them. Never touches other images.
clean_images() {
  local keep registry ref
  registry="$(env_value REGISTRY)"
  registry="${registry:-$DEFAULT_REGISTRY}"
  keep="$(
    compose_cur --profile '*' config --images 2>/dev/null || true
    if [ -f "${PREVIOUS_DIR}/${COMPOSE_FILE}" ]; then
      compose_prev --profile '*' config --images 2>/dev/null || true
    fi
  )"
  if [ -z "$keep" ]; then
    err "Warning: couldn't list the images in use; no image was removed."
    return 0
  fi
  while IFS= read -r ref; do
    case "$ref" in
      "${registry}/player-pulse-"*|"${registry}/third-party/"*) ;;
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
  local from manifest upgrade_from_min stop_app stop_roles_declared stop_app_note n role
  local all_services active_services stop_list=() stop_roles_log="-" managed_roles_changed=false
  local root avail_kb need_kb db_bytes version_line db_before dirty update_mode="live" stop_from="-"
  local restore pitr_time="" t0 t1 migrate_s db_after="-" p profile_args=() result f item
  local old_image ok installed_roles stuck_out

  from="$(installed_version)"
  [ -n "$from" ] || die "Can't tell which bundle is installed: ${BUNDLE_VERSION_FILE} is missing. Nothing was changed; contact support."
  if [ "$from" = "$VERSION" ]; then
    say "Bundle ${VERSION} is already installed."
    exit 0
  fi
  if version_lt "$VERSION" "$from"; then
    die "Bundle ${VERSION} is older than the installed ${from}. To go back one step use: ./update.sh --rollback" "Nothing was changed."
  fi

  # 2. fetch and verify (a run handed over from another update.sh reuses its verified download)
  if [ -n "${PP_INSTALL_DIR:-}" ] && [ -d "${STAGE}/bundle" ]; then
    if ! verify_stage || ! check_bundle; then
      rm -rf "$STAGE"
      die "The downloaded ${VERSION} files don't match their checksums any more. Nothing was changed." "Re-run: ./update.sh ${VERSION}"
    fi
  elif ! fetch_stage || ! check_bundle; then
    rm -rf "$STAGE"
    if [ -n "$OFFLINE_FILE" ]; then
      die "The offline bundle couldn't be read or doesn't match its checksums. Nothing was changed." \
        "Download player-pulse-${VERSION}-offline.tar again from https://github.com/${REPO}/releases/tag/v${VERSION}"
    fi
    die "Downloading or checking release v${VERSION} failed. Nothing was changed." \
      "Check that v${VERSION} exists at https://github.com/${REPO}/releases, then re-run: ./update.sh ${VERSION}"
  fi

  # 3. hand-off
  hand_off_if_needed

  # 4. plan
  manifest="${STAGE}/bundle/${RELEASE_FILE}"
  upgrade_from_min="$(manifest_value "$manifest" UPGRADE_FROM_MIN)"
  stop_app="$(manifest_value "$manifest" MIGRATE_STOP_APP)"
  stop_roles_declared="$(manifest_value "$manifest" MIGRATE_STOP_ROLES)"
  stop_app_note="$(manifest_value "$manifest" MIGRATE_STOP_APP_NOTE)"
  if [ -n "$upgrade_from_min" ] && version_lt "$from" "$upgrade_from_min"; then
    rm -rf "$STAGE"
    die "Bundle ${VERSION} updates installs from ${upgrade_from_min} or newer; this one is ${from}." \
      "Update to ${upgrade_from_min} first: ./update.sh ${upgrade_from_min}, then to ${VERSION}. Nothing was changed."
  fi
  for n in $stop_app; do
    if ! [[ "$n" =~ ^(0|[1-9][0-9]*)$ ]]; then
      rm -rf "$STAGE"
      die "Broken release manifest: MIGRATE_STOP_APP holds '${n}'. Nothing was changed; contact support."
    fi
  done
  all_services=" $(compose_cur --profile '*' config --services | tr '\n' ' ') "
  active_services=" $(compose_cur config --services | tr '\n' ' ') "
  if [ -n "$stop_roles_declared" ]; then
    for role in $stop_roles_declared; do
      if [[ "$all_services" != *" ${role} "* ]]; then
        rm -rf "$STAGE"
        die "This release can't update from ${from} automatically (it stops '${role}', which ${from} doesn't have)." \
          "Nothing was changed; contact support."
      fi
      [[ "$active_services" == *" ${role} "* ]] && stop_list+=("$role")
    done
    stop_roles_log="$(echo "$stop_roles_declared" | tr -s ' ' ',')"
  else
    while IFS= read -r role; do stop_list+=("$role"); done < <(app_roles_of compose_cur)
    stop_roles_log="all"
  fi
  installed_roles="postgres/roles.sql"
  [ ! -f "${INSTALLED_POSTGRES_DIR}/roles.sql" ] || installed_roles="${INSTALLED_POSTGRES_DIR}/roles.sql"
  if ! bundled_db && ! cmp -s "${STAGE}/bundle/postgres/roles.sql" "$installed_roles"; then
    managed_roles_changed=true
    if [ -z "${PGPASSWORD:-}" ] && ! interactive; then
      rm -rf "$STAGE"
      die "Bundle ${VERSION} changes the database roles, which needs the password of DB_ADMIN_USER." \
        "Run it on a terminal, or pass the password in PGPASSWORD. Nothing was changed."
    fi
  fi

  # 5. prechecks
  root="$(docker info -f '{{.DockerRootDir}}' 2>/dev/null || true)"
  need_kb="$MIN_FREE_KB"
  if bundled_db; then
    db_bytes="$(compose_cur exec -T postgres psql -At -U "$(env_value DB_USER)" -d "$(env_value DB_NAME)" -c 'select pg_database_size(current_database())' 2>/dev/null | tr -d '[:space:]' || true)"
    if [[ "$db_bytes" =~ ^[0-9]+$ ]]; then
      need_kb=$(( need_kb + db_bytes * 12 / 10 / 1024 ))
    else
      err "Warning: couldn't read the database size; checking for ${MIN_FREE_KB} KB free only."
    fi
  fi
  avail_kb="$(df -Pk "${root:-/}" 2>/dev/null | awk 'NR == 2 { print $4 }' || true)"
  if [[ "$avail_kb" =~ ^[0-9]+$ ]] && (( avail_kb < need_kb )); then
    rm -rf "$STAGE"
    die "Not enough free disk space in ${root:-/}: $(( avail_kb / 1024 )) MB free, $(( need_kb / 1024 )) MB needed (images and the restore point)." \
      "Free some space (docker image prune removes unused images), then re-run: ./update.sh ${VERSION}. Nothing was changed."
  fi
  if ! stuck_out="$(report_stuck_services compose_cur 2>&1)"; then
    err "Warning: not every service of ${from} is healthy right now:" "$stuck_out" ""
  fi

  # 6. .env
  run_pre_steps
  if [ ! -e ".env.pre-${VERSION}" ]; then
    cp -p .env ".env.pre-${VERSION}"
    chmod 600 ".env.pre-${VERSION}"
  fi
  run_pre_env_steps
  sync_env
  say

  # 7. images
  if [ -n "$OFFLINE_FILE" ]; then
    say "Loading the images of ${VERSION} from the offline bundle..."
    if ! docker load -i "${STAGE}/images.tar"; then
      die "Loading the images failed (see the error above). The running version was not touched." "Re-run the same command."
    fi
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

  if ! version_line="$(db_version compose_staged)"; then
    die "The running version was not touched. Send this output to support."
  fi
  read -r db_before dirty <<< "$version_line"
  if [ "$dirty" = "true" ]; then
    die "A database migration stopped halfway (version ${db_before}, dirty). The running version was not touched." \
      "Send this output to support."
  fi
  for n in $stop_app; do
    if (( n > db_before )); then
      update_mode="stopped"
      if [ "$stop_from" = "-" ] || (( n < stop_from )); then
        stop_from="$n"
      fi
    fi
  done
  if [ "$update_mode" = "stopped" ]; then
    if [ ${#stop_list[@]} -eq 0 ]; then
      die "This update needs the app stopped, but no app role to stop was found. The running version was not touched." \
        "Contact support."
    fi
    say
    if [ -z "$stop_roles_declared" ]; then
      say "This update stops the CRM while the database is updated."
      [ -z "$stop_app_note" ] || say "$stop_app_note"
      say "Staff can't work and integrations get errors until the new version is up."
    else
      say "This update stops ${stop_list[*]} while the database is updated."
      [ -z "$stop_app_note" ] || say "$stop_app_note"
      say "Everything else keeps serving."
      for role in "${stop_list[@]}"; do
        say "  - ${role}: $(role_impact "$role")"
      done
    fi
    say "Going back later rolls these database changes back the same way (another stop of about the same length)."
    if [ -z "$stop_roles_declared" ]; then
      confirm_or_stop "Stop the CRM and continue?" "Nothing was stopped; the running version was not touched."
    else
      confirm_or_stop "Stop ${stop_list[*]} and continue?" "Nothing was stopped; the running version was not touched."
    fi
  else
    stop_roles_log="-"
  fi

  # 8. database roles, with the new release's files and the new image (its scram-verifier). The installed
  # postgres/ is kept in .update/ first; the switch moves it into .update/previous/.
  if [ ! -d "$INSTALLED_POSTGRES_DIR" ] && [ -d postgres ]; then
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

  # 9. restore point
  take_restore_point "$from"
  restore="$RESTORE_POINT"

  # 10. migrations
  if ! bundled_db; then
    pitr_time="$(utc_now)"
    restore="$pitr_time"
    say "########################################################################"
    say "# Point-in-time recovery target, just before the migrations:"
    say "#   ${pitr_time} (UTC)"
    say "########################################################################"
  fi
  if [ "$update_mode" = "stopped" ]; then
    say "Stopping ${stop_list[*]} for the database update..."
    compose_cur stop "${stop_list[@]}"
  fi
  if [ "$update_mode" = "live" ]; then
    say "Running the database migrations of ${VERSION} while ${from} keeps serving..."
  else
    say "Running the database migrations of ${VERSION}..."
  fi
  t0="$(date +%s)"
  if ! compose_staged run --rm --no-deps -T migrate 2>&1 | tee "${STAGE}/migrate.log"; then
    t1="$(date +%s)"
    migrate_s=$(( t1 - t0 ))
    err ""
    err "The database migrations of ${VERSION} failed. Last lines:"
    tail -n 30 "${STAGE}/migrate.log" >&2
    if [ "$update_mode" = "live" ]; then
      die "The old version is still serving; nothing was switched." \
        "Re-run the same command, or send this output to support."
    fi
    if version_line="$(db_version compose_staged)"; then
      read -r n dirty <<< "$version_line"
      if [ "$dirty" = "false" ] && (( n < stop_from )); then
        compose_cur up -d --no-deps "${stop_list[@]}" || true
        die "The old version is serving again; nothing was switched. Send this output to support."
      fi
      db_after="$n"
    fi
    echo "time=$(utc_now) from=${from} to=${VERSION} mode=${update_mode} result=migrate-failed db_before=${db_before} db_after=${db_after} stop_from=${stop_from} stop_roles=${stop_roles_log} migrate_s=${migrate_s} restore=${restore}" >> "$UPDATE_LOG"
    err "The database is between two versions; ${stop_list[*]} stay stopped."
    print_restore_steps "$restore"
    exit 1
  fi
  t1="$(date +%s)"
  migrate_s=$(( t1 - t0 ))
  if version_line="$(db_version compose_staged)"; then
    read -r db_after _ <<< "$version_line"
  fi
  say "Database updated in ${migrate_s} s."

  # 11. switch
  say "Switching to ${VERSION}..."
  rm -rf "$PREVIOUS_DIR"
  mkdir -p "$PREVIOUS_DIR"
  cp -p "$COMPOSE_FILE" "$PREVIOUS_DIR"/
  [ ! -f "$RELEASE_FILE" ] || cp -p "$RELEASE_FILE" "$PREVIOUS_DIR"/
  if [ -d "$INSTALLED_POSTGRES_DIR" ]; then
    mv "$INSTALLED_POSTGRES_DIR" "${PREVIOUS_DIR}/postgres"
  fi
  [ ! -d docs ] || cp -Rp docs "${PREVIOUS_DIR}/docs"
  for f in "$COMPOSE_FILE" install.sh preflight.sh "$RELEASE_FILE" .env.example README.md CHANGELOG.md THIRD_PARTY.md third-party.lock; do
    [ ! -f "${STAGE}/bundle/${f}" ] || cp -p "${STAGE}/bundle/${f}" "$f"
  done
  for item in docs proxy monitoring postgres; do
    if [ -d "${STAGE}/bundle/${item}" ]; then
      mkdir -p "$item"
      cp -Rp "${STAGE}/bundle/${item}"/. "$item"/
    fi
  done
  cp -p "${STAGE}/bundle/update.sh" ./.update.sh.new
  mv ./.update.sh.new update.sh
  run_switch_steps
  mkdir -p certs
  chmod 755 certs
  say "Starting ${VERSION} and waiting until it's healthy (up to $(( WAIT_TIMEOUT_SECONDS / 60 )) minutes)..."
  ok=true
  compose_cur up -d --wait --wait-timeout "$WAIT_TIMEOUT_SECONDS" --remove-orphans || ok=false

  # 12. post-checks
  if [ "$ok" = true ]; then
    while IFS= read -r item; do
      [ -n "$item" ] || continue
      old_image="$(docker inspect -f '{{.Config.Image}}' "$item" 2>/dev/null || true)"
      if [[ "$old_image" == *"/player-pulse-"* && "${old_image##*:}" != "$VERSION" ]]; then
        err "A service still runs ${old_image}."
        ok=false
      fi
    done < <(compose_cur ps -q 2>/dev/null || true)
  fi

  # 13. not healthy
  if [ "$ok" = false ]; then
    err ""
    err "${VERSION} didn't come up healthy. Not healthy:"
    report_stuck_services compose_cur || true
    if [ "$update_mode" = "live" ]; then
      echo "time=$(utc_now) from=${from} to=${VERSION} mode=live result=unhealthy db_before=${db_before} db_after=${db_after} stop_from=- stop_roles=- migrate_s=${migrate_s} restore=${restore}" >> "$UPDATE_LOG"
      err "Rolling back to ${from} automatically..."
      if restore_previous_version "$VERSION"; then
        echo "time=$(utc_now) action=rollback from=${VERSION} to=${from} mode=live result=ok db_after=-" >> "$UPDATE_LOG"
        die "Updated to ${VERSION} but it didn't come up healthy; rolled back to ${from}. Nothing was lost." \
          "Send the output above (and the logs of the services named) to support."
      fi
      echo "time=$(utc_now) action=rollback from=${VERSION} to=${from} mode=live result=unhealthy db_after=-" >> "$UPDATE_LOG"
      err "The rollback to ${from} didn't come up healthy either:"
      report_stuck_services compose_cur || true
      die "The files and .env of ${from} are back in place. Start it again once fixed:" "  $(rollback_command_hint)"
    fi
    echo "$VERSION" >> "$VERSION_HISTORY_FILE"
    echo "$VERSION" > "$BUNDLE_VERSION_FILE"
    echo "time=$(utc_now) from=${from} to=${VERSION} mode=stopped result=unhealthy db_before=${db_before} db_after=${db_after} stop_from=${stop_from} stop_roles=${stop_roles_log} migrate_s=${migrate_s} restore=${restore}" >> "$UPDATE_LOG"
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
  echo "$VERSION" >> "$VERSION_HISTORY_FILE"
  echo "$VERSION" > "$BUNDLE_VERSION_FILE"
  result="ok"
  echo "time=$(utc_now) from=${from} to=${VERSION} mode=${update_mode} result=${result} db_before=${db_before} db_after=${db_after} stop_from=${stop_from} stop_roles=${stop_roles_log} migrate_s=${migrate_s} restore=${restore}" >> "$UPDATE_LOG"
  run_post_steps
  # .env copies of earlier updates hold the same secrets; only the one a --rollback needs stays
  for f in .env.pre-*; do
    [ ! -f "$f" ] || [ "$f" = ".env.pre-${VERSION}" ] || rm -f -- "$f"
  done
  say "Removing images neither ${VERSION} nor ${from} uses..."
  clean_images
  rm -rf "$STAGE"

  say
  say "Update to ${VERSION} complete. All services are healthy."
  say "See what's new: https://github.com/${REPO}/releases/tag/v${VERSION}"
  # 1.8.0-0 sorts before every 1.8.0 pre-release: any 1.7 install, never a 1.8.0-rc
  if version_lt "$from" "1.8.0-0"; then
    say "Everyone logs in once more: sessions moved to the database."
  fi
  if grep -qE "^BIND_ADDRESS=[\"']?0\.0\.0\.0[\"']?([[:space:]]|$)" .env; then
    err ""
    err "Warning: BIND_ADDRESS=0.0.0.0 in .env publishes the app's ports on every network interface,"
    err "so they can be reached around your reverse proxy. Set it to 127.0.0.1 (proxy on this server)"
    err "or this server's private IP; see ${GUIDE_PROXY}."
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
  trap 'rm -f "$ROLES_COMPOSE_FILE"' EXIT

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
