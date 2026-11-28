#!/usr/bin/env bash
# Updates an existing Player Pulse on-premise installation to a specific bundle version.
# Usage: ./update.sh <version> [--yes] [--non-interactive]
#        ./update.sh --rollback [--yes] [--non-interactive]
#        ./update.sh --check
#        ./update.sh --help
#
# Downloads that release's compose file (the version manifest for the bundle), asks you to
# confirm a database snapshot, replaces the local compose file, pulls new images, and restarts.
# Migrations run automatically on startup via the migrations service in the compose file.
set -euo pipefail
umask 077

SCRIPT_BUNDLE_VERSION="1.7.0"
MIN_TARGET_VERSION="1.7.0"
MIN_COMPOSE_VERSION="2.20"
WAIT_TIMEOUT_SECONDS=300

REPO="Moai-Team-LLC/player-pulse-on-premise"
COMPOSE_FILE="docker-compose.on-premise.yml"
BACKUP_FILE="docker-compose.on-premise.yml.bak"
OLD_COMPOSE_FILE="docker-compose.on-premise.yml.pre-1.7"
BUNDLE_VERSION_FILE=".bundle_version"
VERSION_HISTORY_FILE=".version_history"
OLD_VERSION_HISTORY_FILE=".version_history.pre-1.7"
ADMIN_PASSWORD_FILE="initial-admin-password"

GUIDE_UPGRADE="docs/upgrading-to-1.7.md"
GUIDE_PROXY="docs/setup-guide.md, section 6 \"Setting Up Your Reverse Proxy\""
GUIDE_FIREWALL="docs/setup-guide.md, section 7 \"Firewall and Server Hardening\""
GUIDE_RESTORE="docs/setup-guide.md, section 10 \"Updating\""

NON_INTERACTIVE=false
ASSUME_YES=false
NEW_BIND_ADDRESS=""

usage() {
  echo "Player Pulse update script for bundle ${SCRIPT_BUNDLE_VERSION}"
  echo
  echo "Usage: ./update.sh <version> [--yes] [--non-interactive]"
  echo "       ./update.sh --rollback   (go back to the last known-good version)"
  echo "       ./update.sh --check      (see if a newer version is available)"
  echo
  echo "  --yes              don't ask: confirms the database snapshot is taken, and continues"
  echo "                     a move off a bundle before ${MIN_TARGET_VERSION} or a --rollback"
  echo "  --non-interactive  never ask; stop with instructions where an answer is needed"
  echo
  echo "Example: ./update.sh ${SCRIPT_BUNDLE_VERSION}"
}

# Succeeds when version $1 is lower than version $2 (both X.Y.Z).
version_lt() {
  local a1 a2 a3 b1 b2 b3
  IFS=. read -r a1 a2 a3 <<< "$1"
  IFS=. read -r b1 b2 b3 <<< "$2"
  if (( a1 != b1 )); then
    return $(( a1 < b1 ? 0 : 1 ))
  fi
  if (( a2 != b2 )); then
    return $(( a2 < b2 ? 0 : 1 ))
  fi
  return $(( a3 < b3 ? 0 : 1 ))
}

# Prints the installed bundle version from .bundle_version, or nothing for an install from a bundle
# before 1.7.0, which didn't record it.
installed_version() {
  if [ -s "$BUNDLE_VERSION_FILE" ]; then
    head -n1 "$BUNDLE_VERSION_FILE" | tr -d '[:space:]'
  fi
}

# Starts a history of bundle versions. The 1.x scripts wrote an image tag on the first line and bundle
# versions after it, so on a 1.x install (no .bundle_version) that file is kept aside as
# .version_history.pre-1.7, once, and the new history starts with the current bundle version.
start_version_history() {
  local current="$1"
  if [ ! -e "$BUNDLE_VERSION_FILE" ] && [ -f "$VERSION_HISTORY_FILE" ] && [ ! -e "$OLD_VERSION_HISTORY_FILE" ]; then
    mv "$VERSION_HISTORY_FILE" "$OLD_VERSION_HISTORY_FILE"
    echo "Moved the old version history to ${OLD_VERSION_HISTORY_FILE}; ${VERSION_HISTORY_FILE} now lists bundle versions."
  fi
  if [ ! -f "$VERSION_HISTORY_FILE" ] && [[ "$current" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "$current" > "$VERSION_HISTORY_FILE"
  fi
}

# Decides BIND_ADDRESS for an .env without one (every 1.x install) and leaves the answer in NEW_BIND_ADDRESS
# for main to write once the update starts changing things. Asks on a terminal; with --non-interactive or no
# terminal it fails and prints the lines to add. An existing BIND_ADDRESS=0.0.0.0 only gets a warning.
check_bind_address() {
  local env_file="$1" answer address
  NEW_BIND_ADDRESS=""
  if grep -q '^BIND_ADDRESS=' "$env_file"; then
    if grep -qE "^BIND_ADDRESS=[\"']?0\.0\.0\.0[\"']?([[:space:]]|$)" "$env_file"; then
      echo "Warning: BIND_ADDRESS=0.0.0.0 in ${env_file} publishes the app's ports on every network interface," >&2
      echo "so they can be reached around your reverse proxy. Set it to 127.0.0.1 (proxy on this server)" >&2
      echo "or this server's private IP — see ${GUIDE_PROXY}." >&2
      echo >&2
    fi
    return 0
  fi

  if [ "$NON_INTERACTIVE" = true ] || [ ! -t 0 ]; then
    echo "${env_file} has no BIND_ADDRESS. From this version the app's ports listen only on that address," >&2
    echo "not on every interface. Add one of these lines to ${env_file}:" >&2
    echo >&2
    echo "  BIND_ADDRESS=127.0.0.1                        # your reverse proxy runs on this server" >&2
    echo "  BIND_ADDRESS=<this server's private IP>       # your reverse proxy runs on another machine" >&2
    echo >&2
    echo "Then re-run the same ./update.sh command. Nothing was changed." >&2
    return 1
  fi

  echo "From this version the app's ports (CRM, super admin, API) listen only on one address instead of"
  echo "every network interface, so the internet can reach them only through your reverse proxy."
  while true; do
    if ! read -r -p "Is your reverse proxy (nginx, Caddy, ...) on this server? [y/n] " answer; then
      echo >&2
      echo "No answer. Nothing was changed." >&2
      return 1
    fi
    case "$answer" in
      y|Y|yes|Yes)
        NEW_BIND_ADDRESS="127.0.0.1"
        return 0
        ;;
      n|N|no|No)
        break
        ;;
    esac
  done

  while true; do
    if ! read -r -p "This server's private IP, the one your reverse proxy connects to: " address; then
      echo >&2
      echo "No answer. Nothing was changed." >&2
      return 1
    fi
    if [[ ! "$address" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || [ "$address" = "0.0.0.0" ]; then
      echo "That isn't a single IPv4 address like 10.0.0.5."
      continue
    fi
    if ! ip -4 -o addr show | awk '{print $4}' | cut -d/ -f1 | grep -qxF "$address"; then
      echo "${address} isn't assigned to this server. See this server's addresses with: ip -4 addr"
      continue
    fi
    NEW_BIND_ADDRESS="$address"
    return 0
  done
}

# Succeeds when the compose file in use has no database roles yet (a 1.x install: superuser login, MinIO,
# ports on every interface).
is_pre_roles_install() {
  [ -f "$COMPOSE_FILE" ] && ! grep -q 'hba_file' "$COMPOSE_FILE"
}

# Explains what the move off 1.x changes and asks to continue. --yes skips the question;
# --non-interactive or no terminal without --yes stops.
confirm_move_from_1x() {
  local answer
  echo "########################################################################"
  echo "# This update moves your installation off the setup of bundles before ${MIN_TARGET_VERSION}:"
  echo "#  - the app connects to the database with its own limited roles"
  echo "#    instead of the database superuser"
  echo "#  - the app's ports stop listening on public interfaces"
  echo "#  - the bundled MinIO containers are removed (your files stay in S3)"
  echo "# Upgrade guide: ${GUIDE_UPGRADE}"
  echo "########################################################################"
  if [ "$ASSUME_YES" = true ]; then
    return 0
  fi
  if [ "$NON_INTERACTIVE" = true ] || [ ! -t 0 ]; then
    echo "Re-run with --yes to continue without this question. Nothing was changed." >&2
    return 1
  fi
  if ! read -r -p "Continue? [y/n] " answer || [[ ! "$answer" =~ ^(y|Y|yes|Yes)$ ]]; then
    echo "Stopped. Nothing was changed." >&2
    return 1
  fi
}

# Warns that a rollback to $1 can't undo the database changes of the version it leaves and asks to
# continue. --yes skips the question; --non-interactive or no terminal without --yes stops.
confirm_rollback() {
  local version="$1" answer
  echo "A rollback switches the app back to ${version}, but it can't undo the database changes of the"
  echo "version you're leaving. If that version changed the database (most releases do), ${version} won't"
  echo "start on it. Then restore the database snapshot taken before that update — see ${GUIDE_RESTORE}."
  if [ "$ASSUME_YES" = true ]; then
    return 0
  fi
  if [ "$NON_INTERACTIVE" = true ] || [ ! -t 0 ]; then
    echo "Re-run with --yes to roll back anyway. Nothing was changed." >&2
    return 1
  fi
  if ! read -r -p "Roll back anyway? [y/n] " answer || [[ ! "$answer" =~ ^(y|Y|yes|Yes)$ ]]; then
    echo "Stopped. Nothing was changed." >&2
    return 1
  fi
}

# Asks to confirm a database snapshot taken right before this update: --rollback can't undo the new
# version's migrations. --yes confirms; --non-interactive or no terminal without --yes stops.
confirm_snapshot() {
  local answer
  echo "The new version's migrations change the database, and --rollback can't undo them."
  echo "Take a snapshot of the database now: your provider's backup or snapshot for a managed"
  echo "database, a snapshot of this server's disk for the bundled one. See ${GUIDE_RESTORE}."
  if [ "$ASSUME_YES" = true ]; then
    return 0
  fi
  if [ "$NON_INTERACTIVE" = true ] || [ ! -t 0 ]; then
    echo "Re-run with --yes once the snapshot is taken. Nothing was changed." >&2
    return 1
  fi
  if ! read -r -p "Is the snapshot taken? [y/n] " answer || [[ ! "$answer" =~ ^(y|Y|yes|Yes)$ ]]; then
    echo "Stopped. Nothing was changed." >&2
    return 1
  fi
}

# Prints KEY's value from .env, without a trailing comment or surrounding quotes.
env_value() {
  grep "^$1=" .env | tail -n1 | cut -d= -f2- | sed -e 's/[[:space:]]#.*//' -e 's/[[:space:]]*$//' -e 's/^"\(.*\)"$/\1/' -e "s/^'\(.*\)'$/\1/" || true
}

# Adds bundled-db / bundled-redis to COMPOSE_PROFILES in .env when DB_HOST / REDIS_HOST are empty,
# so an installation on the bundled containers keeps them (they're profiles from bundle 1.7.0).
ensure_bundled_profiles() {
  local profiles added=()
  profiles="$(env_value COMPOSE_PROFILES)"
  if [ -z "$(env_value DB_HOST)" ] && [[ ",${profiles}," != *",bundled-db,"* ]]; then
    profiles="${profiles:+${profiles},}bundled-db"
    added+=(bundled-db)
  fi
  if [ -z "$(env_value REDIS_HOST)" ] && [[ ",${profiles}," != *",bundled-redis,"* ]]; then
    profiles="${profiles:+${profiles},}bundled-redis"
    added+=(bundled-redis)
  fi
  [ ${#added[@]} -gt 0 ] || return 0
  if grep -q '^COMPOSE_PROFILES=' .env; then
    sed -i.bak "s/^COMPOSE_PROFILES=.*/COMPOSE_PROFILES=${profiles}/" .env && rm -f .env.bak
  else
    echo "COMPOSE_PROFILES=${profiles}" >> .env
  fi
  echo "Added ${added[*]} to COMPOSE_PROFILES in .env (the bundled containers this installation runs on)."
}

# Moves the downloaded file $2 over $3 when it's bundle $1's update.sh and parses as bash.
# Otherwise leaves $3 untouched and fails.
replace_script() {
  local version="$1" downloaded="$2" target="$3"
  if ! grep -qx "SCRIPT_BUNDLE_VERSION=\"${version}\"" "$downloaded"; then
    echo "The downloaded update.sh isn't the one for bundle ${version}. Nothing was changed." >&2
    return 1
  fi
  if ! bash -n "$downloaded" 2>/dev/null; then
    echo "The downloaded update.sh for bundle ${version} is damaged. Nothing was changed." >&2
    return 1
  fi
  chmod 755 "$downloaded"
  mv "$downloaded" "$target"
}

# Replaces this script with bundle $1's own update.sh and runs it with the remaining arguments, so the
# steps of the release being installed always run, including ones this script doesn't know.
hand_off_to_target_script() {
  local version="$1" self script_tmp
  shift
  self="$(basename "${BASH_SOURCE[0]}")"
  echo "Bundle ${version} is newer than this script. Getting its update.sh..."
  script_tmp="$(mktemp "./.${self}.XXXXXX")"
  if ! curl -sfL "https://raw.githubusercontent.com/${REPO}/v${version}/update.sh" -o "$script_tmp"; then
    rm -f "$script_tmp"
    echo "Failed to download update.sh for release v${version}." >&2
    echo "Check that v${version} exists at: https://github.com/${REPO}/releases" >&2
    echo "Nothing was changed." >&2
    exit 1
  fi
  if ! replace_script "$version" "$script_tmp" "$self"; then
    rm -f "$script_tmp"
    exit 1
  fi
  echo "Replaced ${self} with the one from bundle ${version}."
  echo
  PP_UPDATE_HANDED_OFF="$SCRIPT_BUNDLE_VERSION" exec "./${self}" "$@"
}

# Succeeds when the Docker Compose plugin is at least MIN_COMPOSE_VERSION.
compose_version_ok() {
  local version major minor min_major min_minor
  version="$(docker compose version --short 2>/dev/null || true)"
  version="${version#v}"
  IFS=. read -r major minor _ <<< "$version"
  IFS=. read -r min_major min_minor <<< "$MIN_COMPOSE_VERSION"
  [[ "$major" =~ ^[0-9]+$ && "$minor" =~ ^[0-9]+$ ]] || return 1
  (( major > min_major || (major == min_major && minor >= min_minor) ))
}

# Names every service that isn't running healthy (or, for migrations, didn't exit 0)
# and prints the command that shows its logs.
report_stuck_services() {
  local service state health exit_code ids stuck=()
  ids="$(docker compose "${COMPOSE_ARGS[@]}" ps -a -q 2>/dev/null || true)"
  [ -n "$ids" ] || return 0
  while read -r service state health exit_code; do
    if [ "$service" = "migrations" ]; then
      [ "$state" = "exited" ] && [ "$exit_code" = "0" ] && continue
    else
      [ "$state" = "running" ] && { [ "$health" = "-" ] || [ "$health" = "healthy" ]; } && continue
    fi
    stuck+=("$service")
    if [ "$state" = "running" ]; then
      echo "  - ${service}: ${health}" >&2
    elif [ "$state" = "created" ]; then
      echo "  - ${service}: not started (waits for a service above)" >&2
    else
      echo "  - ${service}: ${state} (exit code ${exit_code})" >&2
    fi
  done < <(
    # shellcheck disable=SC2086
    docker inspect -f '{{index .Config.Labels "com.docker.compose.service"}} {{.State.Status}} {{if .State.Health}}{{.State.Health.Status}}{{else}}-{{end}} {{.State.ExitCode}}' $ids 2>/dev/null || true
  )
  if [ ${#stuck[@]} -gt 0 ]; then
    echo "See what went wrong with:" >&2
    for service in "${stuck[@]}"; do
      echo "  docker compose ${COMPOSE_ARGS[*]} logs --tail 50 ${service}" >&2
    done
  fi
}

# Read-only: reports the installed bundle version and whether a newer release exists.
check_for_update() {
  local current latest
  current="$(installed_version)"

  latest="$(curl -sf "https://api.github.com/repos/${REPO}/releases/latest" 2>/dev/null | grep '"tag_name"' | head -n1 | sed -E 's/.*"tag_name": *"v?([^"]+)".*/\1/' || true)"
  if [ -z "$latest" ]; then
    echo "Could not reach GitHub to check the latest release." >&2
    exit 1
  fi

  if [ -z "$current" ]; then
    echo "Can't tell which bundle is installed: there is no ${BUNDLE_VERSION_FILE} (bundles before 1.7.0"
    echo "didn't write one). The latest release is ${latest}: ./update.sh ${latest}"
    exit 0
  fi

  echo "Currently installed: ${current}"
  if [ "$latest" = "$current" ]; then
    echo "You're up to date."
  else
    echo "A newer version is available: ${latest}"
    echo "Run: ./update.sh ${latest}"
  fi
  exit 0
}

main() {
  local mode="update" version="" arg
  for arg in "$@"; do
    case "$arg" in
      --help|-h) mode="help" ;;
      --check) mode="check" ;;
      --rollback) mode="rollback" ;;
      --yes) ASSUME_YES=true ;;
      --non-interactive) NON_INTERACTIVE=true ;;
      -*)
        echo "Unknown option: ${arg}. Nothing was changed." >&2
        echo >&2
        usage >&2
        exit 1
        ;;
      *) version="$arg" ;;
    esac
  done

  if [ "$mode" = "help" ]; then
    usage
    exit 0
  fi

  cd "$(dirname "${BASH_SOURCE[0]}")" || exit 1

  if [ "$mode" = "check" ]; then
    check_for_update
  fi

  echo "Player Pulse update script for bundle ${SCRIPT_BUNDLE_VERSION}"
  echo

  if ! compose_version_ok; then
    echo "Docker Compose ${MIN_COMPOSE_VERSION} or newer is needed (found: $(docker compose version --short 2>/dev/null || echo none))." >&2
    echo "Upgrade it (https://docs.docker.com/compose/install/linux/), then re-run. Nothing was changed." >&2
    exit 1
  fi

  if [ ! -f ".env" ]; then
    echo ".env not found — this doesn't look like an existing installation." >&2
    echo "Run ./install.sh first to set up a new installation. Nothing was changed." >&2
    exit 1
  fi

  # ── --rollback: pop the current version, redeploy whatever's now on top ────
  local entry_count=""
  if [ "$mode" = "rollback" ]; then
    if [ -f "$VERSION_HISTORY_FILE" ]; then
      entry_count="$(wc -l < "$VERSION_HISTORY_FILE" | tr -d ' ')"
    fi
    if [ -z "$entry_count" ] || [ "$entry_count" -lt 2 ]; then
      echo "No previous version recorded to roll back to. Nothing was changed." >&2
      exit 1
    fi
    version="$(tail -n2 "$VERSION_HISTORY_FILE" | head -n1)"
    echo "Rolling back to the last known-good version: ${version}"
  fi

  if [ -z "$version" ]; then
    usage >&2
    exit 1
  fi

  if [[ ! "$version" =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ ]]; then
    echo "Not a valid version: '${version}' — expected something like ${SCRIPT_BUNDLE_VERSION}. Nothing was changed." >&2
    exit 1
  fi

  if version_lt "$version" "$MIN_TARGET_VERSION"; then
    echo "Bundle ${version} is older than ${MIN_TARGET_VERSION} (database superuser login, bundled MinIO). This" >&2
    echo "update.sh installs ${MIN_TARGET_VERSION} or newer only." >&2
    echo "To go back to a bundle before ${MIN_TARGET_VERSION}, restore the database snapshot taken before the update and the" >&2
    echo "old compose file (${OLD_COMPOSE_FILE}) — see ${GUIDE_RESTORE}. Nothing was changed." >&2
    exit 1
  fi

  local newer_target=false
  if version_lt "$SCRIPT_BUNDLE_VERSION" "$version"; then
    newer_target=true
  fi
  if [ "$mode" = "update" ] && [ "$newer_target" = true ] && [ -z "${PP_UPDATE_HANDED_OFF:-}" ]; then
    hand_off_to_target_script "$version" "$@"
  fi

  if [ "$mode" = "rollback" ]; then
    confirm_rollback "$version" || exit 1
  fi

  # ── Bundled MinIO is gone — stop before changing anything if files still live there ──
  if grep -qE '^S3_ENDPOINT=https?://minio([:/]|$)' .env; then
    echo "This installation stores its files in the bundled MinIO container," >&2
    echo "which Player Pulse no longer ships (MinIO stopped publishing maintained images)." >&2
    echo "Updating now would cut the app off from those files." >&2
    echo >&2
    echo "Move the files to your own S3-compatible storage first and point the S3_* values" >&2
    echo "in .env at it — see 'Troubleshooting' in docs/setup-guide.md, or contact support." >&2
    echo "Nothing was changed." >&2
    exit 1
  fi

  check_bind_address .env || exit 1

  local pre_roles=false
  if is_pre_roles_install; then
    pre_roles=true
    confirm_move_from_1x || exit 1
  fi

  if [ "$mode" = "update" ]; then
    confirm_snapshot || exit 1
  fi

  local tag="v${version}"
  local download_url="https://github.com/${REPO}/releases/download/${tag}/${COMPOSE_FILE}"

  echo "Fetching compose file for bundle ${version}..."
  local tmp_file
  tmp_file="$(mktemp)"

  if ! curl -sfL "$download_url" -o "$tmp_file"; then
    echo "Failed to download ${COMPOSE_FILE} for release ${tag}." >&2
    echo "Check that ${tag} exists at: https://github.com/${REPO}/releases" >&2
    echo "Nothing was changed." >&2
    rm -f "$tmp_file"
    exit 1
  fi

  echo "Downloaded successfully."

  # ── Database roles files — bundles that run the app on its own DB roles ship them ──
  # Fetched now, while nothing has changed yet, so a failed download stops cleanly.
  local db_roles=false roles_tmp="" hba_tmp="" apply_tmp=""
  if grep -q 'hba_file' "$tmp_file"; then
    db_roles=true
    # An older update.sh that started this bundle without the files leaves Docker's own
    # root-owned, empty postgres/ directory behind, which we can't write into.
    if [ -e postgres ] && { [ ! -d postgres ] || [ ! -w postgres ] || [ -d postgres/pg_hba.conf ]; }; then
      rm -f "$tmp_file"
      echo "postgres/ in this directory isn't a writable folder of database config files —" >&2
      echo "usually Docker created it when an older update.sh started this version." >&2
      echo "Remove it (sudo rm -r postgres), then re-run: ./update.sh ${version}. Nothing was changed." >&2
      exit 1
    fi
    roles_tmp="$(mktemp)"
    hba_tmp="$(mktemp)"
    apply_tmp="$(mktemp)"
    if ! curl -sfL "https://raw.githubusercontent.com/${REPO}/${tag}/postgres/roles.sql" -o "$roles_tmp" \
      || ! curl -sfL "https://raw.githubusercontent.com/${REPO}/${tag}/postgres/pg_hba.conf" -o "$hba_tmp" \
      || ! curl -sfL "https://raw.githubusercontent.com/${REPO}/${tag}/postgres/apply-roles.sh" -o "$apply_tmp"; then
      rm -f "$tmp_file" "$roles_tmp" "$hba_tmp" "$apply_tmp"
      echo "Failed to download the database role files for release ${tag}. Nothing was changed." >&2
      exit 1
    fi
  fi

  # A managed database gets roles.sql again only when the release changed it: that run asks for the
  # provider admin's password, which a non-interactive update can't give unless PGPASSWORD is set.
  local managed_db=false apply_roles=false
  if [ -n "$(env_value DB_HOST)" ]; then
    managed_db=true
  fi
  if [ "$db_roles" = true ]; then
    if [ "$managed_db" = false ] || ! cmp -s "$roles_tmp" postgres/roles.sql; then
      apply_roles=true
    fi
  fi
  local admin_password_unavailable=false
  if [ "$managed_db" = true ] && [ "$apply_roles" = true ] && [ -z "${PGPASSWORD:-}" ] && { [ "$NON_INTERACTIVE" = true ] || [ ! -t 0 ]; }; then
    admin_password_unavailable=true
  fi
  if [ "$admin_password_unavailable" = true ]; then
    rm -f "$tmp_file" "$roles_tmp" "$hba_tmp" "$apply_tmp"
    echo "Bundle ${version} changes the database roles, which needs the password of DB_ADMIN_USER." >&2
    echo "Run it on a terminal, or pass the password in PGPASSWORD. Nothing was changed." >&2
    exit 1
  fi

  local old_version
  old_version="$(installed_version)"
  start_version_history "$old_version"

  if [ "$pre_roles" = true ] && [ ! -e "$OLD_COMPOSE_FILE" ]; then
    cp "$COMPOSE_FILE" "$OLD_COMPOSE_FILE"
    echo "Kept the old compose file as ${OLD_COMPOSE_FILE}, the way back to it with the database snapshot."
  fi
  local first_update_since_1x=false
  if [ -e "$OLD_COMPOSE_FILE" ] && [ ! -e "$BUNDLE_VERSION_FILE" ]; then
    first_update_since_1x=true
  fi

  # A re-run after a failed update must not overwrite the backup with the file it already downloaded.
  if [ -f "$COMPOSE_FILE" ] && ! cmp -s "$COMPOSE_FILE" "$tmp_file"; then
    cp "$COMPOSE_FILE" "$BACKUP_FILE"
    echo "Backed up current compose file to ${BACKUP_FILE}."
  fi

  mv "$tmp_file" "$COMPOSE_FILE"
  echo "Replaced ${COMPOSE_FILE} with bundle ${version}."
  echo

  # Appending below must start on a new line.
  [ -z "$(tail -c1 .env)" ] || echo >> .env

  if [ -n "$NEW_BIND_ADDRESS" ]; then
    echo "BIND_ADDRESS=${NEW_BIND_ADDRESS}" >> .env
    echo "Added BIND_ADDRESS=${NEW_BIND_ADDRESS} to .env."
    echo
  fi

  # ── Sync new required config into .env ──────────────────────────────────────
  # Bundles can introduce new env vars (e.g. a new adapter). Fetch that bundle's
  # .env.example and add anything missing from the local .env: vars with a literal
  # default get that default, vars marked "generated by install.sh" get a fresh
  # random value, vars marked "optional" get added blank, anything else needs a
  # real value from the client — we stop and ask rather than start containers
  # that are guaranteed to crash-loop.
  echo "Checking for new config introduced in bundle ${version}..."
  local env_example_url="https://raw.githubusercontent.com/${REPO}/${tag}/.env.example"
  local env_example_tmp line key rest value k
  env_example_tmp="$(mktemp)"

  if curl -sfL "$env_example_url" -o "$env_example_tmp"; then
    local missing_manual=() added=()

    while IFS= read -r line; do
      [[ -z "$line" || "$line" =~ ^[[:space:]]*# ]] && continue
      [[ "$line" =~ ^([A-Z0-9_]+)= ]] || continue
      key="${BASH_REMATCH[1]}"

      grep -q "^${key}=" ".env" 2>/dev/null && continue

      rest="${line#*=}"
      value="$(echo -n "${rest%%#*}" | sed -e 's/[[:space:]]*$//')"

      if [[ "$rest" == *"generated by install.sh"* ]]; then
        echo "${key}=$(openssl rand -hex 32)" >> ".env"
        added+=("$key (generated)")
      elif [[ -n "$value" ]]; then
        echo "${key}=${value}" >> ".env"
        added+=("$key (default: ${value})")
      elif [[ "$rest" == *"optional"* ]]; then
        echo "${key}=" >> ".env"
        added+=("$key (optional, left blank)")
      else
        missing_manual+=("$key")
      fi
    done < "$env_example_tmp"
    rm -f "$env_example_tmp"

    if [ ${#added[@]} -gt 0 ]; then
      echo "Added new config to .env:"
      for k in "${added[@]}"; do
        echo "  - $k"
      done
    else
      echo "No new config needed."
    fi

    if [ ${#missing_manual[@]} -gt 0 ]; then
      echo
      echo "Bundle ${version} requires new config you need to provide manually:" >&2
      for k in "${missing_manual[@]}"; do
        echo "  - $k" >&2
      done
      echo
      echo "Add these to .env, then re-run: ./update.sh ${version}" >&2
      exit 1
    fi
  else
    echo "Warning: could not fetch .env.example for ${tag} — skipping config sync." >&2
    echo "If containers fail to start, check the release notes for new required .env variables." >&2
    rm -f "$env_example_tmp"
  fi
  echo

  ensure_bundled_profiles
  mkdir -p certs
  chmod 755 certs

  # Include a private adapter override file automatically if one exists in this directory.
  COMPOSE_ARGS=(-f "$COMPOSE_FILE")
  local override_file
  override_file="$(find . -maxdepth 1 -name '*.override.yml' -print -quit)"
  if [ -n "$override_file" ]; then
    echo "Found private adapter override: ${override_file}"
    COMPOSE_ARGS+=(-f "$override_file")
  fi

  echo "Pulling new images..."
  if ! docker compose "${COMPOSE_ARGS[@]}" pull; then
    echo "Pulling the images for ${version} failed — see the error above. The running version was not touched." >&2
    echo "To go back to the previous compose file: mv ${BACKUP_FILE} ${COMPOSE_FILE}" >&2
    echo "Once fixed, re-run: ./update.sh ${version}" >&2
    exit 1
  fi

  # ── Database roles ────────────────────────────────────────────────────────────
  # Creates or updates pp_owner / pp_app / pp_whatsapp and gives our tables to
  # pp_owner, on the database that's still running, before the new version starts
  # with them. Safe to repeat on every update.
  if [ "$db_roles" = true ]; then
    mkdir -p postgres
    mv "$roles_tmp" postgres/roles.sql
    mv "$hba_tmp" postgres/pg_hba.conf
    mv "$apply_tmp" postgres/apply-roles.sh
    chmod 755 postgres postgres/apply-roles.sh && chmod 644 postgres/roles.sql postgres/pg_hba.conf
  fi
  if [ "$apply_roles" = true ]; then
    echo "Updating database roles..."
    if ! ./postgres/apply-roles.sh "$COMPOSE_FILE"; then
      echo "Updating database roles failed — see the error above. The running version was not touched." >&2
      echo "A missing *_PASSWORD in .env can be added as KEY=<value from: openssl rand -hex 32>." >&2
      echo "To go back to the previous compose file: mv ${BACKUP_FILE} ${COMPOSE_FILE}" >&2
      echo "Once fixed, re-run: ./update.sh ${version}" >&2
      exit 1
    fi
  fi

  # ── Restart and wait for the healthchecks ────────────────────────────────────
  echo "Restarting services and waiting until they're healthy (up to $((WAIT_TIMEOUT_SECONDS / 60)) minutes)..."
  if ! docker compose "${COMPOSE_ARGS[@]}" up -d --wait --wait-timeout "$WAIT_TIMEOUT_SECONDS" --remove-orphans; then
    echo >&2
    echo "Update to ${version} finished, but not every service became healthy. Not healthy:" >&2
    report_stuck_services
    echo "The database migrations of ${version} may already have run, so the previous version usually can't" >&2
    echo "start on this database. Going back means restoring the database snapshot first, then the" >&2
    echo "previous version — see ${GUIDE_RESTORE}." >&2
    exit 1
  fi

  if [ "$mode" = "rollback" ]; then
    sed -i.bak '$d' "$VERSION_HISTORY_FILE" && rm -f "${VERSION_HISTORY_FILE}.bak"
  else
    echo "$version" >> "$VERSION_HISTORY_FILE"
  fi
  echo "$version" > "$BUNDLE_VERSION_FILE"

  echo
  echo "Update to ${version} complete. All services are healthy."
  echo "See what's new: https://github.com/${REPO}/releases/tag/${tag}"

  local followups=()
  if [ -n "$NEW_BIND_ADDRESS" ]; then
    followups+=("Point your reverse proxy at ${NEW_BIND_ADDRESS} instead of the public address (${GUIDE_PROXY}).")
    if [ "$NEW_BIND_ADDRESS" != "127.0.0.1" ]; then
      followups+=("In the firewall, allow the CRM, super admin and API ports (FRONTEND_PORT, SUPERADMIN_PORT, API_PORT in .env) only from your reverse proxy (${GUIDE_FIREWALL}).")
    fi
  fi
  if [ "$first_update_since_1x" = true ]; then
    followups+=("The MinIO containers were removed. Once everything works, delete the minio_data volume and the MinIO images with the commands in ${GUIDE_UPGRADE}.")
  fi
  if [ -f "$ADMIN_PASSWORD_FILE" ]; then
    followups+=("${ADMIN_PASSWORD_FILE} still holds the initial admin password. Change that password, then delete the file.")
  fi
  if [ ${#followups[@]} -gt 0 ]; then
    echo
    echo "Next steps:"
    for k in "${followups[@]}"; do
      echo "  - ${k}"
    done
  fi
}

main "$@"
