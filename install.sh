#!/usr/bin/env bash
# First-time setup for a Player Pulse on-premise installation.
# Run from the extracted release archive (alongside docker-compose.on-premise.yml).
#
# If a first-time install fails partway through, don't re-run this script
# plain — .env already exists and secrets shouldn't be regenerated.
# Instead run: ./install.sh --resume
#
# Dead server: ./install.sh --existing-env=<saved .env> sets up a new server from the old one's saved .env.
# With an external database the data stays there and this server connects to it. With the bundled database
# the data was on the dead server's disk: pass the latest dump you kept with --restore-dump=<dump>, and
# ./restore.sh puts it into the new database.
set -euo pipefail
umask 077

CALLER_DIR="$PWD"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

BUNDLE_VERSION="1.8.0"
COMPOSE_FILE="docker-compose.on-premise.yml"
DEFAULT_REGISTRY="ghcr.io/moai-team-llc"
# the in-app release check's source (the compose default and .env.example name the same URL)
RELEASE_CHECK_URL_DEFAULT="https://docs.playerpulse.tech/releases.json"
ENV_FILE=".env"
ENV_CONFIRMED_FILE=".env_copy_confirmed"
INSTALL_MODE_FILE=".install_mode"   # "dead-server" after an --existing-env copy
ADMIN_PASSWORD_FILE="initial-admin-password"
MIN_COMPOSE_VERSION="2.20"
DB_CA_FILE="certs/db-ca.crt"
REDIS_CA_FILE="certs/redis-ca.crt"
STARTED_AT="$SECONDS"

# Temp files and the extracted offline bundle, removed on exit.
MIGRATE_LOG=""
TOOL_STDERR=""
OFFLINE_DIR=""
# Everything the installer prints also goes to install.log (appended on --resume), so an SSH session that
# drops doesn't take the record with it. start_install_log sets these.
INSTALL_LOG=""
INSTALL_TEE_PID=""
cleanup() {
  local rc=$?
  [ -n "$MIGRATE_LOG" ] && rm -f "$MIGRATE_LOG"
  [ -n "$TOOL_STDERR" ] && rm -f "$TOOL_STDERR"
  [ -n "$OFFLINE_DIR" ] && [ -d "$OFFLINE_DIR" ] && rm -rf "$OFFLINE_DIR"
  if [ "$rc" -ne 0 ] && [ -n "$INSTALL_LOG" ]; then
    echo "The full output of this run is in ${PWD}/${INSTALL_LOG}." >&2
  fi
  if [ -n "$INSTALL_TEE_PID" ]; then
    exec >&- 2>&-
    wait "$INSTALL_TEE_PID" 2> /dev/null || true
  fi
  return 0
}

start_install_log() {
  local tee_opts=(-a)
  INSTALL_LOG="install.log"
  # GNU tee keeps writing the file when the terminal goes away (the default is to stop on that error)
  if tee --output-error=warn-nopipe /dev/null < /dev/null > /dev/null 2>&1; then
    tee_opts+=(--output-error=warn-nopipe)
  fi
  exec > >(tee "${tee_opts[@]}" "$INSTALL_LOG") 2>&1
  INSTALL_TEE_PID=$!
}
trap cleanup EXIT

# Copies the CA certificate file $1 to $2 (inside certs/), readable by the containers.
# Fails when $1 isn't a readable PEM certificate.
install_ca_file() {
  local source="${1/#\~/$HOME}" target="$2"
  [[ "$source" == /* ]] || source="${CALLER_DIR}/${source}"
  if [ ! -r "$source" ] || ! grep -q 'BEGIN CERTIFICATE' "$source"; then
    echo "${source} isn't a readable PEM certificate file. Nothing was written." >&2
    return 1
  fi
  mkdir -p certs
  chmod 755 certs
  cp "$source" "$target"
  chmod 644 "$target"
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

# The value of KEY $1 in env file $2 (default .env), without an inline comment or surrounding quotes.
env_value() {
  local file="${2:-$ENV_FILE}"
  [ -f "$file" ] || return 0
  grep "^$1=" "$file" | tail -n1 | cut -d= -f2- | sed -e 's/[[:space:]]#.*//' -e 's/[[:space:]]*$//' -e 's/^"\(.*\)"$/\1/' -e "s/^'\(.*\)'$/\1/" || true
}

# Fails when env file $1 turns the nightly backup on (BACKUP_NIGHTLY true or unset) with a BACKUP_TIME_UTC that
# isn't HH:MM: the backup service would exit on it and restart forever (backup/dump.sh makes the same check).
backup_time_ok() {
  local nightly time
  nightly="$(env_value BACKUP_NIGHTLY "$1")"
  time="$(env_value BACKUP_TIME_UTC "$1")"
  [ "${nightly:-true}" = true ] || return 0
  [ -n "$time" ] || return 0
  [[ "$time" =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]]
}

# Succeeds when .env is an offline install's: RELEASE_CHECK_URL is there and empty (the release check is off).
# A missing key isn't: compose then uses its default URL.
offline_env() {
  [ -f "$ENV_FILE" ] && grep -q '^RELEASE_CHECK_URL=' "$ENV_FILE" && [ -z "$(env_value RELEASE_CHECK_URL)" ]
}

# Sets KEY $1 to the (non-secret) value $2 in .env: replaces its line, or appends one.
set_env_key() {
  if grep -q "^$1=" "$ENV_FILE"; then
    sed -i "s#^$1=.*#$1=$2#" "$ENV_FILE"
  else
    printf '%s=%s\n' "$1" "$2" >> "$ENV_FILE"
  fi
}

# Names every service that isn't running healthy and prints the command that shows its logs.
report_stuck_services() {
  local service state health exit_code ids stuck=()
  ids="$(docker compose -f "$COMPOSE_FILE" ps -a -q 2>/dev/null || true)"
  if [ -z "$ids" ]; then
    echo "  (no containers found; see the docker compose error above)" >&2
    return 0
  fi
  while read -r service state health exit_code; do
    [ "$state" = "running" ] && { [ "$health" = "-" ] || [ "$health" = "healthy" ]; } && continue
    stuck+=("$service")
    if [ "$state" = "running" ]; then
      echo "  - ${service}: ${health}" >&2
    elif [ "$state" = "created" ] && [ "$exit_code" = "0" ]; then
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
      echo "  docker compose -f ${COMPOSE_FILE} logs --tail 50 ${service}" >&2
    done
  fi
}

# The app roles the compose runs (with the profiles in .env), comma-separated, for --roles.
# Without an argument every app role; with "no-whatsapp" all but whatsapp.
app_roles_csv() {
  local service roles=()
  while IFS= read -r service; do
    case "$service" in
      api | connector | webhooks | worker | import) roles+=("$service") ;;
      whatsapp) [ "${1:-}" = no-whatsapp ] || roles+=("$service") ;;
    esac
  done < <(docker compose -f "$COMPOSE_FILE" config --services 2>/dev/null || true)
  local IFS=,
  echo "${roles[*]}"
}

# run_in_service <service> <args>: runs ./player-pulse <args> in that service. stdout is the human report: on the
# screen and in install.log. stderr (JSON log lines, and the tool's or Docker Compose's own error messages) goes to
# install.log; on an exit code other than 0 or 3 its last 20 lines are also printed, so a stop always shows its
# reason. Returns the tool's exit code.
run_in_service() {
  local service="$1" rc=0
  shift
  TOOL_STDERR="$(mktemp)"
  docker compose -f "$COMPOSE_FILE" run --rm --no-deps -T "$service" ./player-pulse "$@" < /dev/null 2> "$TOOL_STDERR" || rc=$?
  cat "$TOOL_STDERR" >> "${INSTALL_LOG:-/dev/null}"
  if [ "$rc" -ne 0 ] && [ "$rc" -ne 3 ] && [ -s "$TOOL_STDERR" ]; then
    echo "The last lines the ${service} service printed on stderr:" >&2
    tail -n 20 "$TOOL_STDERR" >&2
  fi
  rm -f "$TOOL_STDERR"
  TOOL_STDERR=""
  return "$rc"
}

# Runs ./player-pulse <args> in the tools service (see run_in_service).
run_tool() {
  run_in_service tools "$@"
}

# run_doctor <areas>: doctor in tools for every app role but whatsapp, and, when whatsapp runs, doctor --only CFG in
# the whatsapp service itself (its own env holds its database password; tools never does). Returns the worse exit
# code: any code other than 0/1/3, else 1, else 3, else 0.
run_doctor() {
  local rc=0 wa_rc=0
  run_tool doctor --roles "$(app_roles_csv no-whatsapp)" --only "$1" || rc=$?
  if [[ ",$(app_roles_csv)," == *",whatsapp,"* ]]; then
    run_in_service whatsapp doctor --only CFG --roles whatsapp || wa_rc=$?
  fi
  local code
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

# tool_rc_or_stop <rc> <what> <next>: the exit-code rules of the subcommands. 0 and 3 return (3: the report above
# already shows the warnings; the caller decides whether to ask); 1 stops with what found and the next command; any
# other code is a bug in this script.
tool_rc_or_stop() {
  case "$1" in
    0 | 3) return 0 ;;
    1)
      echo "$2 found a problem (above). $3" >&2
      exit 1
      ;;
    *)
      echo "install.sh called the tool wrongly (exit $1): send this output to support. $3" >&2
      exit 1
      ;;
  esac
}

print_usage() {
  cat <<'USAGE'
Usage: ./install.sh [flags]

Runs interactively by default, prompting for anything not passed as a flag.
Pass all required flags plus --non-interactive --env-copied to run without questions.

  --domain=...                   Domain for the main CRM (staff; may be VPN-only)
  --super-admin-domain=...       Domain for the super admin panel and Grafana (internal only)
  --integrations-domain=...      Domain for integrations: the Connector API and provider
                                 webhooks (public, or allow-listed)
  --license=...                  License key (provided at contract signing)

  --mail-provider=mailgun|smtp   Which mail provider to use

  --mailgun-domain=...           Mailgun domain
  --mailgun-api-key=...          Mailgun API key
  --mailgun-region=us|eu         Mailgun account region — check your Mailgun dashboard

  --smtp-host=...                SMTP server host
  --smtp-port=...                SMTP server port (defaults to 587 if left blank interactively)
  --smtp-username=...            SMTP username
  --smtp-password=...            SMTP password

  --mail-sender=...              Sender email, e.g. "Your Company <noreply@yourcompany.com>"
  --cors-origins=...             Optional, derived from the CRM and super admin domains if omitted
  --super-admin-email=...        Email for the initial super admin account

  --s3-endpoint=...              S3 API endpoint without the bucket, e.g. https://fra1.digitaloceanspaces.com
  --s3-region=...                S3 region, e.g. fra1 (Spaces), eu-central-1 (AWS), auto (R2)
  --s3-bucket=...                S3 bucket name (create it first, keep it private)
  --s3-access-key=...            S3 access key for that bucket
  --s3-secret-key=...            S3 secret key for that bucket

  --database=managed|bundled     Your managed Postgres 17+ (default), or the bundled
                                 container for pilots and evaluation
  --db-host=...                  Managed: database host
  --db-port=...                  Managed: database port
  --db-name=...                  Database name (defaults to player_pulse). Managed: create
                                 it first as the admin user below
  --db-admin-user=...            Managed: the provider's admin user that created the database
                                 (doadmin, postgres, ...). Its password is asked once, or read
                                 from PGPASSWORD, and never stored
  --db-ca-cert=...               Managed: path to the provider's CA certificate file, or
                                 "system" when its certificate chains to a public CA

  --redis=bundled|managed        The bundled Valkey (default), or your own Redis / Valkey
  --redis-host=...               Your own: Redis / Valkey host
  --redis-port=...               Your own: Redis / Valkey port
  --redis-username=...           Your own: username, if your provider uses one
  --redis-password=...           Your own: password
  --redis-tls=true|false         Your own: connect over TLS (defaults to true)
  --redis-ca-cert=...            Your own, with TLS: path to the provider's CA certificate
                                 file; leave out when its certificate chains to a public CA

  --monitoring=yes|no            Metrics, logs, Grafana and alerts (defaults to yes)
  --alert-email=...              Where alerts are emailed (defaults to the super admin email)
  --watchdog-url=...             Optional: an external URL Grafana pings while alerting works
  --alert-smtp-host=...          MAIL_PROVIDER=mailgun with monitoring: the Mailgun SMTP host
                                 (defaults to smtp.mailgun.org)
  --alert-smtp-port=...          ... its port (defaults to 587)
  --alert-smtp-user=...          ... the Mailgun SMTP login of your domain
  --alert-smtp-password=...      ... its password
  --alert-smtp=skip              No alert email: alerts show only in Grafana

  --api-port=...                 Host port for the API (defaults to 8000)
  --connector-port=...           Host port for the connector (defaults to 8001)
  --webhooks-port=...            Host port for the webhooks service (defaults to 8002)
  --frontend-port=...            Host port for the CRM frontend (defaults to 3000)
  --superadmin-port=...          Host port for the super admin panel (defaults to 3001)
  --grafana-port=...             Host port for Grafana (defaults to 3002)
  --registry=...                 Optional: your own registry mirror that holds the same
                                 repositories and tags (defaults to ghcr.io/moai-team-llc)

  --offline=<file>               Install from the offline bundle (player-pulse-<version>-offline.tar):
                                 its images are loaded instead of pulled
  --existing-env=<path>          Dead server: set up this new server from the saved .env of the
                                 old one. No prompts, and no secret is generated or changed.
                                 External Postgres: the data stays there. Bundled database:
                                 add --restore-dump
  --restore-dump=<file>          Dead server on the bundled database, with --existing-env (or
                                 --resume of such an install): the latest dump you kept (a
                                 backups/pre-update-*.dump or a nightly dump), restored by
                                 ./restore.sh. A failed restore is retried with
                                 ./restore.sh --dump <file>, not --resume
  --secrets-file=<path>          Read the secret values from this file (mode 0600, KEY=value lines)
                                 instead of their flags, which every user on the server can see
                                 in the process list. Keys: LICENSE_KEY, MAILGUN_API_KEY,
                                 SMTP_PASSWORD, S3_SECRET_KEY, REDIS_PASSWORD, ALERT_SMTP_PASSWORD
  --env-copied                  Confirms that .env is copied off this server (for runs
                                 without questions)
  --non-interactive              Never ask; a missing value stops the install
  --resume                       Reuse an existing .env instead of generating a new one
                                 (use this to retry after a failed first-time install)

  --help, -h                     Show this message and exit
USAGE
}

# ── Flag parsing ──────────────────────────────────────────────────────────────
BASE_DOMAIN=""
SUPER_ADMIN_DOMAIN=""
INTEGRATIONS_DOMAIN=""
LICENSE_KEY=""
MAIL_PROVIDER=""
MAILGUN_DOMAIN=""
MAILGUN_API_KEY=""
MAILGUN_REGION=""
SMTP_HOST=""
SMTP_PORT=""
SMTP_USERNAME=""
SMTP_PASSWORD=""
MAIL_SENDER_EMAIL=""
CORS_ORIGINS=""
BOOTSTRAP_SUPER_ADMIN_EMAIL=""
S3_ENDPOINT=""
S3_REGION=""
S3_BUCKET=""
S3_ACCESS_KEY=""
S3_SECRET_KEY=""
API_PORT=""
CONNECTOR_PORT=""
WEBHOOKS_PORT=""
FRONTEND_PORT=""
SUPERADMIN_PORT=""
GRAFANA_PORT=""
REGISTRY=""
DATABASE_MODE=""
DB_HOST=""
DB_PORT=""
DB_NAME=""
DB_ADMIN_USER=""
DB_CA_CERT_SOURCE=""
REDIS_MODE=""
REDIS_HOST=""
REDIS_PORT=""
REDIS_USERNAME=""
REDIS_PASSWORD=""
REDIS_TLS=""
REDIS_CA_CERT_SOURCE=""
MONITORING=""
ALERT_EMAIL=""
WATCHDOG_URL=""
ALERT_SMTP_MODE=""
ALERT_SMTP_HOST=""
ALERT_SMTP_PORT=""
ALERT_SMTP_USER=""
ALERT_SMTP_PASSWORD=""
ALERT_SMTP_FROM=""
OFFLINE_FILE=""
EXISTING_ENV=""
RESTORE_DUMP=""
SECRETS_FILE=""
ENV_COPIED=false
NON_INTERACTIVE=false
RESUME=false

for arg in "$@"; do
  case "$arg" in
    --domain=*) BASE_DOMAIN="${arg#*=}" ;;
    --super-admin-domain=*) SUPER_ADMIN_DOMAIN="${arg#*=}" ;;
    --integrations-domain=*) INTEGRATIONS_DOMAIN="${arg#*=}" ;;
    --license=*) LICENSE_KEY="${arg#*=}" ;;
    --mail-provider=*) MAIL_PROVIDER="${arg#*=}" ;;
    --mailgun-domain=*) MAILGUN_DOMAIN="${arg#*=}" ;;
    --mailgun-api-key=*) MAILGUN_API_KEY="${arg#*=}" ;;
    --mailgun-region=*) MAILGUN_REGION="${arg#*=}" ;;
    --smtp-host=*) SMTP_HOST="${arg#*=}" ;;
    --smtp-port=*) SMTP_PORT="${arg#*=}" ;;
    --smtp-username=*) SMTP_USERNAME="${arg#*=}" ;;
    --smtp-password=*) SMTP_PASSWORD="${arg#*=}" ;;
    --mail-sender=*) MAIL_SENDER_EMAIL="${arg#*=}" ;;
    --cors-origins=*) CORS_ORIGINS="${arg#*=}" ;;
    --super-admin-email=*) BOOTSTRAP_SUPER_ADMIN_EMAIL="${arg#*=}" ;;
    --s3-endpoint=*) S3_ENDPOINT="${arg#*=}" ;;
    --s3-region=*) S3_REGION="${arg#*=}" ;;
    --s3-bucket=*) S3_BUCKET="${arg#*=}" ;;
    --s3-access-key=*) S3_ACCESS_KEY="${arg#*=}" ;;
    --s3-secret-key=*) S3_SECRET_KEY="${arg#*=}" ;;
    --api-port=*) API_PORT="${arg#*=}" ;;
    --connector-port=*) CONNECTOR_PORT="${arg#*=}" ;;
    --webhooks-port=*) WEBHOOKS_PORT="${arg#*=}" ;;
    --frontend-port=*) FRONTEND_PORT="${arg#*=}" ;;
    --superadmin-port=*) SUPERADMIN_PORT="${arg#*=}" ;;
    --grafana-port=*) GRAFANA_PORT="${arg#*=}" ;;
    --registry=*) REGISTRY="${arg#*=}" ;;
    --database=*) DATABASE_MODE="${arg#*=}" ;;
    --db-host=*) DB_HOST="${arg#*=}" ;;
    --db-port=*) DB_PORT="${arg#*=}" ;;
    --db-name=*) DB_NAME="${arg#*=}" ;;
    --db-admin-user=*) DB_ADMIN_USER="${arg#*=}" ;;
    --db-ca-cert=*) DB_CA_CERT_SOURCE="${arg#*=}" ;;
    --redis=*) REDIS_MODE="${arg#*=}" ;;
    --redis-host=*) REDIS_HOST="${arg#*=}" ;;
    --redis-port=*) REDIS_PORT="${arg#*=}" ;;
    --redis-username=*) REDIS_USERNAME="${arg#*=}" ;;
    --redis-password=*) REDIS_PASSWORD="${arg#*=}" ;;
    --redis-tls=*) REDIS_TLS="${arg#*=}" ;;
    --redis-ca-cert=*) REDIS_CA_CERT_SOURCE="${arg#*=}" ;;
    --monitoring=*) MONITORING="${arg#*=}" ;;
    --alert-email=*) ALERT_EMAIL="${arg#*=}" ;;
    --watchdog-url=*) WATCHDOG_URL="${arg#*=}" ;;
    --alert-smtp=*) ALERT_SMTP_MODE="${arg#*=}" ;;
    --alert-smtp-host=*) ALERT_SMTP_HOST="${arg#*=}" ;;
    --alert-smtp-port=*) ALERT_SMTP_PORT="${arg#*=}" ;;
    --alert-smtp-user=*) ALERT_SMTP_USER="${arg#*=}" ;;
    --alert-smtp-password=*) ALERT_SMTP_PASSWORD="${arg#*=}" ;;
    --offline=*) OFFLINE_FILE="${arg#*=}" ;;
    --existing-env=*) EXISTING_ENV="${arg#*=}" ;;
    --restore-dump=*) RESTORE_DUMP="${arg#*=}" ;;
    --secrets-file=*) SECRETS_FILE="${arg#*=}" ;;
    --env-copied) ENV_COPIED=true ;;
    --non-interactive) NON_INTERACTIVE=true ;;
    --resume) RESUME=true ;;
    --help|-h)
      print_usage
      exit 0
      ;;
    *)
      # the flag name only: a mistyped secret flag (--smtp-pasword=<secret>) must not print its value
      echo "Unknown argument: ${arg%%=*}" >&2
      echo "Nothing was changed. See ./install.sh --help (adapters need no flags since 1.8.0: they all run in the app)." >&2
      exit 1
      ;;
  esac
done

# --secrets-file: the secret values by name from a file only its owner reads, so they never sit on the
# command line, where every user of the server sees them (ps). A value there replaces its flag's.
if [ -n "$SECRETS_FILE" ]; then
  SECRETS_FILE="${SECRETS_FILE/#\~/$HOME}"
  [[ "$SECRETS_FILE" == /* ]] || SECRETS_FILE="${CALLER_DIR}/${SECRETS_FILE}"
  if [ ! -f "$SECRETS_FILE" ] || [ ! -r "$SECRETS_FILE" ]; then
    echo "--secrets-file: ${SECRETS_FILE} isn't a readable file. Nothing was changed." >&2
    exit 1
  fi
  if (( 8#$(stat -c %a "$SECRETS_FILE") & 8#077 )); then
    echo "--secrets-file: other users can read ${SECRETS_FILE}. Nothing was changed. Run: chmod 600 ${SECRETS_FILE}" >&2
    exit 1
  fi
  secrets_line_no=0
  while IFS= read -r secrets_line || [ -n "$secrets_line" ]; do
    secrets_line_no=$(( secrets_line_no + 1 ))
    secrets_line="${secrets_line%$'\r'}"
    case "$secrets_line" in
      '' | '#'*) continue ;;
      LICENSE_KEY=* | MAILGUN_API_KEY=* | SMTP_PASSWORD=* | S3_SECRET_KEY=* | REDIS_PASSWORD=* | ALERT_SMTP_PASSWORD=*)
        printf -v "${secrets_line%%=*}" '%s' "${secrets_line#*=}"
        ;;
      *)
        # the line itself may be a secret: never print it
        echo "--secrets-file: line ${secrets_line_no} of ${SECRETS_FILE} isn't KEY=value with one of the keys in ./install.sh --help. Nothing was changed." >&2
        exit 1
        ;;
    esac
  done < "$SECRETS_FILE"
  unset secrets_line secrets_line_no
fi

# No terminal to ask on: the same as --non-interactive.
[ -t 0 ] || NON_INTERACTIVE=true

MODE=new
if [ -n "$EXISTING_ENV" ]; then
  MODE=dead-server
  EXISTING_ENV="${EXISTING_ENV/#\~/$HOME}"
  [[ "$EXISTING_ENV" == /* ]] || EXISTING_ENV="${CALLER_DIR}/${EXISTING_ENV}"
fi
if [ "$RESUME" = true ]; then
  if [ "$MODE" = dead-server ]; then
    echo "--resume and --existing-env don't go together. Nothing was changed." >&2
    echo "After a failed --existing-env run, .env is in place: retry with ./install.sh --resume" >&2
    exit 1
  fi
  MODE=resume
fi
# Dead-server behaviour (steps 2, 10, 12, 13, 15) also holds when a failed --existing-env run is
# resumed: the copy step records it in INSTALL_MODE_FILE.
DEAD_SERVER=false
if [ "$MODE" = dead-server ]; then
  DEAD_SERVER=true
elif [ "$MODE" = resume ] && [ "$(cat "$INSTALL_MODE_FILE" 2>/dev/null || true)" = dead-server ]; then
  DEAD_SERVER=true
fi
# --restore-dump: checked here, before anything changes; made absolute, as this script has cd'd to its directory.
if [ -n "$RESTORE_DUMP" ]; then
  if [ "$DEAD_SERVER" != true ]; then
    echo "--restore-dump works only with --existing-env. Nothing was changed." >&2
    exit 1
  fi
  RESTORE_DUMP="${RESTORE_DUMP/#\~/$HOME}"
  [[ "$RESTORE_DUMP" == /* ]] || RESTORE_DUMP="${CALLER_DIR}/${RESTORE_DUMP}"
  if [[ "$RESTORE_DUMP" == *.partial ]]; then
    echo "${RESTORE_DUMP} is an unfinished dump (.partial): use a finished one. Nothing was changed." >&2
    exit 1
  fi
  if [ ! -f "$RESTORE_DUMP" ] || [ ! -r "$RESTORE_DUMP" ]; then
    echo "--restore-dump: ${RESTORE_DUMP} isn't a readable file. Nothing was changed." >&2
    exit 1
  fi
fi
if [ -n "$MONITORING" ] && [[ ! "$MONITORING" =~ ^(yes|no)$ ]]; then
  echo "--monitoring must be yes or no, got '${MONITORING}'. Nothing was changed." >&2
  exit 1
fi
if [ -n "$ALERT_SMTP_MODE" ] && [ "$ALERT_SMTP_MODE" != skip ]; then
  echo "--alert-smtp accepts only skip, got '${ALERT_SMTP_MODE}'. Nothing was changed." >&2
  exit 1
fi
if [ -n "$OFFLINE_FILE" ]; then
  OFFLINE_FILE="${OFFLINE_FILE/#\~/$HOME}"
  [[ "$OFFLINE_FILE" == /* ]] || OFFLINE_FILE="${CALLER_DIR}/${OFFLINE_FILE}"
  if [ ! -r "$OFFLINE_FILE" ]; then
    echo "The offline bundle ${OFFLINE_FILE} isn't a readable file. Nothing was changed." >&2
    exit 1
  fi
fi

# ── Checks of the existing .env, before any step ─────────────────────────────
if [ "$MODE" = resume ]; then
  if [ ! -f "$ENV_FILE" ]; then
    echo "$ENV_FILE not found — nothing to resume. Nothing was changed." >&2
    echo "Run ./install.sh without --resume for a first-time setup." >&2
    exit 1
  fi
  # w1-auth's rule for the bootstrap super admin: 12 characters to 72 bytes. The common-password
  # blocklist is the backend's: a listed password fails at the migrate step with its message.
  bootstrap_password="$(env_value BOOTSTRAP_SUPER_ADMIN_PASSWORD)"
  if [ -n "$bootstrap_password" ]; then
    bootstrap_bytes="$(LC_ALL=C; printf '%s' "${#bootstrap_password}")"
    if [ "${#bootstrap_password}" -lt 12 ] || [ "$bootstrap_bytes" -gt 72 ]; then
      echo "BOOTSTRAP_SUPER_ADMIN_PASSWORD in ${ENV_FILE} must be 12 characters to 72 bytes long. Nothing was changed." >&2
      echo "Set a longer one (or a shorter one, if it is over 72 bytes), then run ./install.sh --resume" >&2
      exit 1
    fi
  fi
  unset bootstrap_password bootstrap_bytes
  if ! backup_time_ok "$ENV_FILE"; then
    echo "BACKUP_TIME_UTC=$(env_value BACKUP_TIME_UTC) in ${ENV_FILE} is not a time HH:MM (UTC, 00:00 to 23:59). Nothing was changed." >&2
    echo "Fix it (or set BACKUP_NIGHTLY=false), then run ./install.sh --resume" >&2
    exit 1
  fi
fi

if [ "$MODE" = dead-server ]; then
  if [ -f "$ENV_FILE" ]; then
    echo "${ENV_FILE} already exists in ${SCRIPT_DIR}: --existing-env sets up a new server only. Nothing was changed." >&2
    echo "To finish an earlier --existing-env run here, use ./install.sh --resume" >&2
    exit 1
  fi
  if [ ! -r "$EXISTING_ENV" ]; then
    echo "${EXISTING_ENV} isn't a readable file. Nothing was changed." >&2
    exit 1
  fi
  # Keys every 1.8 .env has. A file saved before 1.8 lacks them: its server never ran 1.8.
  missing_keys=()
  for key in DB_MONITOR_PASSWORD INTEGRATIONS_DOMAIN GRAFANA_ADMIN_PASSWORD; do
    [ -n "$(env_value "$key" "$EXISTING_ENV")" ] || missing_keys+=("$key")
  done
  if [ "${#missing_keys[@]}" -gt 0 ]; then
    echo "${EXISTING_ENV} lacks ${missing_keys[*]}: it was saved from a server older than ${BUNDLE_VERSION}," >&2
    echo "or before the update that added these keys wrote them (a copy taken at the start of an update misses them). Nothing was changed." >&2
    echo "--existing-env takes the .env of a server that ran ${BUNDLE_VERSION}. For an older one, add to the saved file:" >&2
    echo "  DB_MONITOR_PASSWORD and GRAFANA_ADMIN_PASSWORD: KEY=<value from: openssl rand -hex 32>" >&2
    echo "  INTEGRATIONS_DOMAIN: the integrations hostname (see .env.example)" >&2
    echo "and remove DB_MAX_CONNS and the adapter profiles (mailgun, voiso, sms-retail, intercom, whatsapp) from COMPOSE_PROFILES." >&2
    exit 1
  fi
  unset missing_keys key
  if ! backup_time_ok "$EXISTING_ENV"; then
    echo "BACKUP_TIME_UTC=$(env_value BACKUP_TIME_UTC "$EXISTING_ENV") in ${EXISTING_ENV} is not a time HH:MM (UTC, 00:00 to 23:59). Nothing was changed." >&2
    echo "Fix it in that file (or set BACKUP_NIGHTLY=false), then run the same command again." >&2
    exit 1
  fi
fi

# A dead server on the bundled database: the data was on the old server's disk, so it comes from a dump, through
# ./restore.sh (step 11). The dump's path isn't stored: a --resume passes it again.
DEAD_SERVER_BUNDLED=false
if [ "$DEAD_SERVER" = true ]; then
  if [ "$MODE" = resume ]; then
    saved_env="$ENV_FILE"
    rerun_cmd="./install.sh --resume --restore-dump=<dump>"
  else
    saved_env="$EXISTING_ENV"
    rerun_cmd="./install.sh --existing-env=${EXISTING_ENV} --restore-dump=<dump>"
  fi
  saved_db_host="$(env_value DB_HOST "$saved_env")"
  if [ -z "$saved_db_host" ]; then
    # .bundle_version is written just before restore.sh runs (step 11), and nothing after a finished restore stops
    # the install. So here restore.sh failed: it may have dropped the database, and a resume would fail at the roles
    # (step 8) or the doctor (8b) before reaching it again. restore.sh alone finishes the install.
    if [ "$MODE" = resume ] && [ -f .bundle_version ]; then
      echo "This install already reached the restore (./restore.sh); --resume can't repeat it. Nothing was changed." >&2
      echo "Fix the cause of the restore failure, then run: ./restore.sh --dump ${RESTORE_DUMP:-<dump>}" >&2
      exit 1
    fi
    if [ -z "$RESTORE_DUMP" ]; then
      echo "${saved_env} has no DB_HOST: that install used the bundled database. Pass the latest dump you kept:" >&2
      echo "  ${rerun_cmd} (docs/backups.md, Dead server). Nothing was changed." >&2
      exit 1
    fi
    DEAD_SERVER_BUNDLED=true
  elif [ -n "$RESTORE_DUMP" ]; then
    echo "--restore-dump is for a bundled database; this .env uses DB_HOST=${saved_db_host}, whose data stays where it is. Nothing was changed." >&2
    exit 1
  fi
  unset saved_env rerun_cmd saved_db_host
fi

start_install_log

# ── 1. Prerequisites ──────────────────────────────────────────────────────────
# New install: whatever was already given via flags (empty is fine — preflight falls back to
# documented defaults). Resume: preflight reads the real values from .env. Dead server: the
# saved .env, before it is copied here.
echo "Checking prerequisites..."
echo

preflight_args=()
[ -n "$OFFLINE_FILE" ] && preflight_args+=(--offline)
case "$MODE" in
  new)
    preflight_args+=(
      --domain="$BASE_DOMAIN"
      --super-admin-domain="$SUPER_ADMIN_DOMAIN"
      --integrations-domain="$INTEGRATIONS_DOMAIN"
      --db-host="$DB_HOST"
      --db-port="$DB_PORT"
      --redis-host="$REDIS_HOST"
      --redis-port="$REDIS_PORT"
      --registry="$REGISTRY"
      --monitoring="$MONITORING"
      --api-port="$API_PORT"
      --connector-port="$CONNECTOR_PORT"
      --webhooks-port="$WEBHOOKS_PORT"
      --frontend-port="$FRONTEND_PORT"
      --superadmin-port="$SUPERADMIN_PORT"
      --grafana-port="$GRAFANA_PORT"
    )
    ;;
  dead-server) preflight_args+=(--env-file="$EXISTING_ENV") ;;
  resume)
    # An offline install has no registry to check; step 6 uses the images already loaded.
    if [ -z "$OFFLINE_FILE" ] && offline_env; then
      preflight_args+=(--offline)
    fi
    ;;
esac

if ! ./preflight.sh ${preflight_args[@]+"${preflight_args[@]}"}; then
  echo >&2
  echo "Preflight found critical issues — nothing was changed. Fix them, then re-run ./install.sh with the same flags." >&2
  exit 1
fi

if ! compose_version_ok; then
  echo >&2
  echo "Docker Compose ${MIN_COMPOSE_VERSION} or newer is needed (found: $(docker compose version --short 2>/dev/null || echo none))." >&2
  echo "Nothing was changed. Upgrade the docker-compose-plugin package, then re-run ./install.sh." >&2
  exit 1
fi

echo
echo "Prerequisites OK."
echo

# ── 2. The .env copy confirmation can't be asked without a terminal ──────────
# Only a resumed install counts an existing confirmation: a new one writes a new .env.
if [ "$DEAD_SERVER" != true ] && [ "$NON_INTERACTIVE" = true ] && [ "$ENV_COPIED" != true ] \
  && { [ "$MODE" = new ] || [ ! -f "$ENV_CONFIRMED_FILE" ]; }; then
  echo "A run without questions needs --env-copied: the install ends by confirming that .env," >&2
  echo "which holds every key and password, is copied off this server. Nothing was changed." >&2
  echo "Re-run with --env-copied, and copy .env off this server right after the install." >&2
  exit 1
fi

# ── Offline bundle: extract and check it before anything changes ─────────────
if [ -n "$OFFLINE_FILE" ]; then
  echo "Checking the offline bundle..."
  OFFLINE_DIR="$(mktemp -d "${SCRIPT_DIR}/.offline.XXXXXX")"
  if ! tar -xf "$OFFLINE_FILE" -C "$OFFLINE_DIR"; then
    echo "Couldn't extract ${OFFLINE_FILE} (damaged, or disk full?). Nothing was changed." >&2
    exit 1
  fi
  sums_file="$(find "$OFFLINE_DIR" -maxdepth 2 -name SHA256SUMS -type f | head -n1)"
  if [ -z "$sums_file" ] || [ ! -f "$(dirname "$sums_file")/images.tar" ]; then
    echo "${OFFLINE_FILE} isn't an offline bundle: it has no SHA256SUMS and images.tar. Nothing was changed." >&2
    echo "Use player-pulse-${BUNDLE_VERSION}-offline.tar from the release page." >&2
    exit 1
  fi
  OFFLINE_DIR_CONTENT="$(dirname "$sums_file")"
  if ! grep -qE "[ *]images\.tar$" "$sums_file" || ! grep -qE "[ *]player-pulse-${BUNDLE_VERSION//./\\.}\.tar\.gz$" "$sums_file"; then
    echo "${OFFLINE_FILE} is not the offline bundle of ${BUNDLE_VERSION} (its SHA256SUMS names other files). Nothing was changed." >&2
    echo "Use player-pulse-${BUNDLE_VERSION}-offline.tar, the same version as these install files." >&2
    exit 1
  fi
  if ! (cd "$OFFLINE_DIR_CONTENT" && sha256sum -c --quiet SHA256SUMS); then
    echo "The offline bundle failed its checksums (see above): the file is damaged or not the original. Nothing was changed." >&2
    echo "Download it again and compare it with SHA256SUMS-offline from the release page." >&2
    exit 1
  fi
  echo "Offline bundle OK."
  echo
fi

if [ "$MODE" = resume ]; then
  # ── Resume: reuse the existing .env, skip prompts and secret generation ─────
  echo "Resuming with existing $ENV_FILE (no secrets regenerated)..."
  echo
elif [ "$MODE" = dead-server ]; then
  # ── Dead server: the saved .env, unchanged ──────────────────────────────────
  cp "$EXISTING_ENV" "$ENV_FILE"
  chmod 600 "$ENV_FILE"
  # Recorded now, so ./install.sh --resume after a later failure keeps dead-server behaviour.
  echo dead-server > "$INSTALL_MODE_FILE"
  printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "installed from the saved copy (--existing-env)" > "$ENV_CONFIRMED_FILE"
  echo "${ENV_FILE} copied from ${EXISTING_ENV} (readable only by you); no secret was generated or changed."
  # Docker's data directory is this host's: monitoring reads container logs from it.
  old_docker_root="$(env_value DOCKER_ROOT_DIR)"
  new_docker_root="$(docker info -f '{{.DockerRootDir}}' 2>/dev/null || true)"
  if [ -n "$new_docker_root" ] && [ "$old_docker_root" != "$new_docker_root" ]; then
    set_env_key DOCKER_ROOT_DIR "$new_docker_root"
    echo "DOCKER_ROOT_DIR changed from ${old_docker_root:-<unset>} (the old server's) to ${new_docker_root} (this server's)."
  fi
  unset old_docker_root new_docker_root
  echo
else
  # ── 3. Interactive prompts (skipped if already set via flag) ─────────────────
  prompt() {
    local var_name="$1" prompt_text="$2" current_value="${!1}" input=""
    if [ -z "$current_value" ] && [ "$NON_INTERACTIVE" != true ]; then
      read -r -p "$prompt_text: " input || true
      eval "$var_name=\"\$input\""
    fi
  }

  prompt_with_default() {
    local var_name="$1" prompt_text="$2" default_value="$3" current_value="${!1}" input=""
    if [ -z "$current_value" ]; then
      if [ "$NON_INTERACTIVE" != true ]; then
        read -r -p "$prompt_text [$default_value]: " input || true
      fi
      eval "$var_name=\"\${input:-$default_value}\""
    fi
  }

  # Like prompt, but the typed value isn't shown on screen.
  prompt_secret() {
    local var_name="$1" prompt_text="$2" current_value="${!1}" input=""
    if [ -z "$current_value" ] && [ "$NON_INTERACTIVE" != true ]; then
      read -r -s -p "$prompt_text (input hidden): " input || true
      echo
      eval "$var_name=\"\$input\""
    fi
  }

  echo "Three hostnames, one per audience:"
  echo "  CRM           your staff (may be VPN-only)"
  echo "  integrations  the game platform's Connector API and provider webhooks (public, or allow-listed)"
  echo "  admin         the super admin panel and Grafana (internal only)"
  prompt BASE_DOMAIN "Domain for the main CRM (e.g. crm.client.com)"
  prompt INTEGRATIONS_DOMAIN "Domain for integrations (e.g. int.client.com)"
  prompt SUPER_ADMIN_DOMAIN "Domain for the super admin panel (e.g. admin.client.com)"
  prompt_secret LICENSE_KEY "License key (provided at contract signing)"

  prompt MAIL_PROVIDER "Mail provider (mailgun or smtp)"
  case "$MAIL_PROVIDER" in
    mailgun)
      prompt MAILGUN_DOMAIN "Mailgun domain"
      prompt_secret MAILGUN_API_KEY "Mailgun API key"
      prompt MAILGUN_REGION "Mailgun region (us or eu — check your Mailgun dashboard)"
      ;;
    smtp)
      prompt SMTP_HOST "SMTP host (e.g. smtp.yourprovider.com)"
      prompt_with_default SMTP_PORT "SMTP port" 587
      prompt SMTP_USERNAME "SMTP username"
      prompt_secret SMTP_PASSWORD "SMTP password"
      ;;
    *)
      echo "MAIL_PROVIDER must be 'mailgun' or 'smtp', got: '$MAIL_PROVIDER'. Nothing was changed." >&2
      exit 1
      ;;
  esac

  prompt MAIL_SENDER_EMAIL "Sender email address for password reset emails"
  prompt BOOTSTRAP_SUPER_ADMIN_EMAIL "Email address for the initial super admin account"

  echo
  echo "File storage — any S3-compatible provider (AWS S3, DigitalOcean Spaces,"
  echo "Cloudflare R2, Backblaze B2, ...). Create a private bucket and an access"
  echo "key for it first — see 'Object Storage' in the setup guide."
  prompt S3_ENDPOINT "S3 endpoint, without the bucket (e.g. https://fra1.digitaloceanspaces.com)"
  prompt S3_REGION "S3 region (e.g. fra1 for Spaces, eu-central-1 for AWS, auto for R2)"
  prompt S3_BUCKET "S3 bucket name"
  prompt S3_ACCESS_KEY "S3 access key"
  prompt_secret S3_SECRET_KEY "S3 secret key"

  echo
  echo "Database — your managed Postgres 17+ (DigitalOcean, AWS RDS, Google Cloud SQL,"
  echo "Azure, ...), which keeps the backups, or the bundled container for pilots and"
  echo "evaluation. See 'Database' in the setup guide."
  prompt_with_default DATABASE_MODE "Database (managed or bundled)" managed
  if [ "$DATABASE_MODE" = "managed" ]; then
    echo "Create the database first, as the provider's admin user, and allow this server's"
    echo "IP in the provider's firewall (trusted sources)."
    prompt DB_HOST "Database host"
    prompt DB_PORT "Database port"
    prompt_with_default DB_NAME "Database name" player_pulse
    prompt DB_ADMIN_USER "Admin user that created it (e.g. doadmin, postgres)"
    prompt DB_CA_CERT_SOURCE "Path to the provider's CA certificate file, or 'system' for a public CA"
  fi
  DB_NAME="${DB_NAME:-player_pulse}"

  echo
  echo "Redis — the bundled Valkey (it keeps rate limits and caches), or your own"
  echo "Redis / Valkey."
  prompt_with_default REDIS_MODE "Bundled Valkey, or your own Redis / Valkey (bundled or managed)" bundled
  if [ "$REDIS_MODE" = "managed" ]; then
    prompt REDIS_HOST "Redis / Valkey host"
    prompt REDIS_PORT "Redis / Valkey port"
    prompt REDIS_USERNAME "Redis / Valkey username (blank if your provider uses none)"
    prompt_secret REDIS_PASSWORD "Redis / Valkey password"
    prompt_with_default REDIS_TLS "Connect over TLS (true or false)" true
    if [ "$REDIS_TLS" = "true" ]; then
      prompt REDIS_CA_CERT_SOURCE "Path to the provider's CA certificate file (blank for a public CA)"
    fi
  fi

  echo
  echo "Monitoring — metrics, logs, Grafana and alerts, on this server (about 1.7 GB of memory)."
  if [ -z "$MONITORING" ]; then
    MONITORING=yes
    if [ "$NON_INTERACTIVE" != true ]; then
      read -r -p "Turn on monitoring? [Y/n]: " input || true
      [[ "${input:-}" =~ ^[Nn]([Oo])?$ ]] && MONITORING=no
    fi
  fi
  ALERT_SMTP_ENABLED=""
  if [ "$MONITORING" = yes ]; then
    prompt_with_default ALERT_EMAIL "Email for alerts" "$BOOTSTRAP_SUPER_ADMIN_EMAIL"
    if [ -z "$WATCHDOG_URL" ] && [ "$NON_INTERACTIVE" != true ]; then
      read -r -p "Watchdog URL Grafana pings while alerting works (optional, Enter to skip): " WATCHDOG_URL || true
    fi
    # Grafana sends alert email only over SMTP.
    if [ "$MAIL_PROVIDER" = smtp ]; then
      # Grafana reuses SMTP_*; ALERT_SMTP_* stay empty.
      ALERT_SMTP_ENABLED=true
      ALERT_SMTP_HOST="" ALERT_SMTP_PORT="" ALERT_SMTP_USER="" ALERT_SMTP_PASSWORD=""
    elif [ "$ALERT_SMTP_MODE" = skip ]; then
      ALERT_SMTP_ENABLED=false
    else
      if [ -z "$ALERT_SMTP_USER$ALERT_SMTP_PASSWORD$ALERT_SMTP_HOST" ] && [ "$NON_INTERACTIVE" != true ]; then
        echo
        echo "Grafana sends alert emails over SMTP. Enter the Mailgun SMTP login of ${MAILGUN_DOMAIN}"
        echo "(Mailgun → Sending → Domain settings → SMTP credentials), or press Enter to skip."
        read -r -p "Mailgun SMTP login (e.g. postmaster@${MAILGUN_DOMAIN}): " ALERT_SMTP_USER || true
        if [ -n "$ALERT_SMTP_USER" ]; then
          prompt_with_default ALERT_SMTP_HOST "Mailgun SMTP host" smtp.mailgun.org
          prompt_with_default ALERT_SMTP_PORT "Mailgun SMTP port" 587
          prompt_secret ALERT_SMTP_PASSWORD "Mailgun SMTP password"
        fi
      fi
      if [ -z "$ALERT_SMTP_USER$ALERT_SMTP_PASSWORD$ALERT_SMTP_HOST" ]; then
        ALERT_SMTP_ENABLED=false
      else
        ALERT_SMTP_ENABLED=true
        ALERT_SMTP_HOST="${ALERT_SMTP_HOST:-smtp.mailgun.org}"
        ALERT_SMTP_PORT="${ALERT_SMTP_PORT:-587}"
      fi
    fi
    if [ "$ALERT_SMTP_ENABLED" = false ]; then
      ALERT_SMTP_HOST="" ALERT_SMTP_PORT="" ALERT_SMTP_USER="" ALERT_SMTP_PASSWORD=""
    fi
  fi

  echo
  echo "Host ports — press Enter to accept the default, or enter a different"
  echo "port if one of these is already taken on your server."
  prompt_with_default API_PORT "API port" 8000
  prompt_with_default CONNECTOR_PORT "Connector port" 8001
  prompt_with_default WEBHOOKS_PORT "Webhooks port" 8002
  prompt_with_default FRONTEND_PORT "Frontend port" 3000
  prompt_with_default SUPERADMIN_PORT "Super admin port" 3001
  if [ "$MONITORING" = yes ]; then
    prompt_with_default GRAFANA_PORT "Grafana port" 3002
  else
    GRAFANA_PORT="${GRAFANA_PORT:-3002}"
  fi
  # the 1.7 webhook ports the webhooks service still publishes (compose defaults)
  # shellcheck disable=SC2034  # read through "${!name}" in the port checks below
  ADAPTER_VOISO_PORT=8003 ADAPTER_SMS_RETAIL_PORT=8004 ADAPTER_INTERCOM_PORT=8005

  # Every port must be a number and unique, Grafana's too when monitoring is off: turning it on
  # later then can't collide.
  port_names=(API_PORT CONNECTOR_PORT WEBHOOKS_PORT FRONTEND_PORT SUPERADMIN_PORT GRAFANA_PORT ADAPTER_VOISO_PORT ADAPTER_SMS_RETAIL_PORT ADAPTER_INTERCOM_PORT)
  for name in "${port_names[@]}"; do
    if ! [[ "${!name}" =~ ^[0-9]+$ ]] || [ "${!name}" -lt 1 ] || [ "${!name}" -gt 65535 ]; then
      echo "${name} must be a port number (1-65535), got '${!name}'. Nothing was changed." >&2
      exit 1
    fi
  done
  for ((i = 0; i < ${#port_names[@]}; i++)); do
    for ((j = i + 1; j < ${#port_names[@]}; j++)); do
      name_i="${port_names[i]}"
      name_j="${port_names[j]}"
      if [ "${!name_i}" = "${!name_j}" ]; then
        echo "Port conflict: $name_i and $name_j are both set to ${!name_i}. Nothing was changed." >&2
        echo "Every port must be different (8003-8005 stay with the webhooks service for 1.7 proxy" >&2
        echo "configs) — pick a different value for one of them." >&2
        exit 1
      fi
    done
  done

  if [ -z "$CORS_ORIGINS" ]; then
    CORS_ORIGINS="https://${BASE_DOMAIN},https://${SUPER_ADMIN_DOMAIN}"
    echo "CORS_ORIGINS derived as: $CORS_ORIGINS"
  fi

  # ── Validate required fields ────────────────────────────────────────────────
  missing=()
  [ -z "$BASE_DOMAIN" ] && missing+=("--domain (BASE_DOMAIN)")
  [ -z "$SUPER_ADMIN_DOMAIN" ] && missing+=("--super-admin-domain (SUPER_ADMIN_DOMAIN)")
  [ -z "$INTEGRATIONS_DOMAIN" ] && missing+=("--integrations-domain (INTEGRATIONS_DOMAIN)")
  [ -z "$LICENSE_KEY" ] && missing+=("--license (LICENSE_KEY)")
  [ -z "$MAIL_PROVIDER" ] && missing+=("--mail-provider (MAIL_PROVIDER, mailgun or smtp)")
  if [ "$MAIL_PROVIDER" = "mailgun" ]; then
    [ -z "$MAILGUN_DOMAIN" ] && missing+=("--mailgun-domain (MAILGUN_DOMAIN)")
    [ -z "$MAILGUN_API_KEY" ] && missing+=("--mailgun-api-key (MAILGUN_API_KEY)")
    [ -z "$MAILGUN_REGION" ] && missing+=("--mailgun-region (MAILGUN_REGION, us or eu)")
  elif [ "$MAIL_PROVIDER" = "smtp" ]; then
    [ -z "$SMTP_HOST" ] && missing+=("--smtp-host (SMTP_HOST)")
    [ -z "$SMTP_PORT" ] && missing+=("--smtp-port (SMTP_PORT)")
    [ -z "$SMTP_USERNAME" ] && missing+=("--smtp-username (SMTP_USERNAME)")
    [ -z "$SMTP_PASSWORD" ] && missing+=("--smtp-password (SMTP_PASSWORD)")
  fi
  [ -z "$MAIL_SENDER_EMAIL" ] && missing+=("--mail-sender (MAIL_SENDER_EMAIL)")
  [ -z "$BOOTSTRAP_SUPER_ADMIN_EMAIL" ] && missing+=("--super-admin-email (BOOTSTRAP_SUPER_ADMIN_EMAIL)")
  [ -z "$S3_ENDPOINT" ] && missing+=("--s3-endpoint (S3_ENDPOINT)")
  [ -z "$S3_REGION" ] && missing+=("--s3-region (S3_REGION)")
  [ -z "$S3_BUCKET" ] && missing+=("--s3-bucket (S3_BUCKET)")
  [ -z "$S3_ACCESS_KEY" ] && missing+=("--s3-access-key (S3_ACCESS_KEY)")
  [ -z "$S3_SECRET_KEY" ] && missing+=("--s3-secret-key (S3_SECRET_KEY)")
  case "$DATABASE_MODE" in
    managed)
      [ -z "$DB_HOST" ] && missing+=("--db-host (DB_HOST)")
      [[ "$DB_PORT" =~ ^[0-9]+$ ]] || missing+=("--db-port (DB_PORT, a port number, got '${DB_PORT}')")
      [ -z "$DB_ADMIN_USER" ] && missing+=("--db-admin-user (DB_ADMIN_USER)")
      [ -z "$DB_CA_CERT_SOURCE" ] && missing+=("--db-ca-cert (the CA certificate file, or system)")
      ;;
    bundled) ;;
    *) missing+=("--database (managed or bundled, got '${DATABASE_MODE}')") ;;
  esac
  case "$REDIS_MODE" in
    managed)
      [ -z "$REDIS_HOST" ] && missing+=("--redis-host (REDIS_HOST)")
      [[ "$REDIS_PORT" =~ ^[0-9]+$ ]] || missing+=("--redis-port (REDIS_PORT, a port number, got '${REDIS_PORT}')")
      [ -z "$REDIS_PASSWORD" ] && missing+=("--redis-password (REDIS_PASSWORD)")
      REDIS_TLS="${REDIS_TLS:-true}"
      [[ "$REDIS_TLS" =~ ^(true|false)$ ]] || missing+=("--redis-tls (true or false, got '${REDIS_TLS}')")
      ;;
    bundled) ;;
    *) missing+=("--redis (bundled or managed, got '${REDIS_MODE}')") ;;
  esac
  if [ "$MONITORING" = yes ] && [ "$ALERT_SMTP_ENABLED" = true ] && [ "$MAIL_PROVIDER" = mailgun ]; then
    [ -z "$ALERT_SMTP_USER" ] && missing+=("--alert-smtp-user (the Mailgun SMTP login), or --alert-smtp=skip")
    [ -z "$ALERT_SMTP_PASSWORD" ] && missing+=("--alert-smtp-password (the Mailgun SMTP password), or --alert-smtp=skip")
    [[ "$ALERT_SMTP_PORT" =~ ^[0-9]+$ ]] || missing+=("--alert-smtp-port (a port number, got '${ALERT_SMTP_PORT}')")
  fi

  if [ ${#missing[@]} -gt 0 ]; then
    echo "Missing required value(s), nothing was changed:" >&2
    for m in "${missing[@]}"; do
      echo "  - $m" >&2
    done
    exit 1
  fi

  if [[ ! "$S3_ENDPOINT" =~ ^https?://[^/]+/?$ ]]; then
    echo "S3_ENDPOINT must be just the provider's endpoint, starting with https://" >&2
    echo "and without the bucket name or a path, e.g. https://fra1.digitaloceanspaces.com" >&2
    echo "Got: '$S3_ENDPOINT'. Nothing was changed." >&2
    exit 1
  fi
  S3_ENDPOINT="${S3_ENDPOINT%/}"

  if [ -f "$ENV_FILE" ]; then
    echo "$ENV_FILE already exists — refusing to overwrite. Nothing was changed." >&2
    echo "If a previous install failed after this point, run: ./install.sh --resume" >&2
    echo "Otherwise, remove $ENV_FILE first if you want to start over." >&2
    exit 1
  fi

  # ── 4. Secrets ──────────────────────────────────────────────────────────────
  echo
  echo "Generating secrets..."

  DB_USER=""
  DB_PASSWORD=""
  DB_SSLMODE=""
  DB_CA_CERT=""
  if [ "$DATABASE_MODE" = "bundled" ]; then
    DB_USER="player_pulse"
    DB_PASSWORD="$(openssl rand -hex 32)"
    DB_HOST=""
    DB_PORT=""
    DB_ADMIN_USER=""
  else
    DB_SSLMODE="verify-full"
  fi
  DB_OWNER_PASSWORD="$(openssl rand -hex 32)"
  DB_APP_PASSWORD="$(openssl rand -hex 32)"
  DB_WHATSAPP_PASSWORD="$(openssl rand -hex 32)"
  DB_MONITOR_PASSWORD="$(openssl rand -hex 32)"
  GRAFANA_ADMIN_PASSWORD="$(openssl rand -hex 32)"
  REDIS_CA_CERT=""
  if [ "$REDIS_MODE" = "bundled" ]; then
    REDIS_PASSWORD="$(openssl rand -hex 32)"
    REDIS_HOST=""
    REDIS_PORT=""
    REDIS_USERNAME=""
    REDIS_TLS=""
  fi
  PROFILES=""
  if [ "$DATABASE_MODE" = "bundled" ]; then
    PROFILES="bundled-db"
  fi
  if [ "$REDIS_MODE" = "bundled" ]; then
    PROFILES="${PROFILES:+${PROFILES},}bundled-redis"
  fi
  if [ "$MONITORING" = yes ]; then
    PROFILES="${PROFILES:+${PROFILES},}monitoring"
  fi
  SIGNING_KEY="$(openssl rand -hex 32)"
  MAIL_SIGNING_KEY="$(openssl rand -hex 32)"
  PII_MASTER_KEY="$(openssl rand -hex 32)"
  ADAPTER_CREDENTIALS_MASTER_KEY="$(openssl rand -hex 32)"
  # 64 hex characters: within w1-auth's 12-character-to-72-byte rule, and not a common password
  BOOTSTRAP_SUPER_ADMIN_PASSWORD="$(openssl rand -hex 32)"
  DOCKER_ROOT_DIR="$(docker info -f '{{.DockerRootDir}}' 2>/dev/null || true)"
  DOCKER_ROOT_DIR="${DOCKER_ROOT_DIR:-/var/lib/docker}"
  # The project name compose derives from this directory, written down: Fluent Bit ships only this project's
  # container logs and gets the name from COMPOSE_PROJECT_NAME (update.sh writes it for upgraded installs).
  COMPOSE_PROJECT_NAME="$(basename "$SCRIPT_DIR" | tr '[:upper:]' '[:lower:]' | tr -cd 'a-z0-9_-' | sed 's/^[^a-z0-9]*//')"

  echo "Secrets generated."
  echo

  # ── 5. Write .env ───────────────────────────────────────────────────────────
  if [ "$DATABASE_MODE" = "managed" ]; then
    if [ "$DB_CA_CERT_SOURCE" = "system" ]; then
      DB_CA_CERT="system"
    else
      install_ca_file "$DB_CA_CERT_SOURCE" "$DB_CA_FILE" || exit 1
      DB_CA_CERT="$DB_CA_FILE"
    fi
  fi
  if [ "$REDIS_MODE" = "managed" ] && [ "$REDIS_TLS" = "true" ] && [ -n "$REDIS_CA_CERT_SOURCE" ]; then
    install_ca_file "$REDIS_CA_CERT_SOURCE" "$REDIS_CA_FILE" || exit 1
    REDIS_CA_CERT="$REDIS_CA_FILE"
  fi

  # Optional blocks: written only when they apply.
  REGISTRY_BLOCK=""
  if [ -n "$REGISTRY" ]; then
    REGISTRY_BLOCK="# Your registry mirror (same repositories and tags as ghcr.io/moai-team-llc)
REGISTRY=${REGISTRY}
"
  fi
  MONITORING_BLOCK=""
  if [ "$MONITORING" = yes ]; then
    # Grafana refuses "Name <addr>" as its sender and restarts forever: give it the bare address
    ALERT_SMTP_FROM="$MAIL_SENDER_EMAIL"
    if [[ "$MAIL_SENDER_EMAIL" =~ \<([^\<\>]+)\>[[:space:]]*$ ]]; then
      ALERT_SMTP_FROM="${BASH_REMATCH[1]}"
    fi
    MONITORING_BLOCK="# Grafana at https://${SUPER_ADMIN_DOMAIN}/grafana/ (user admin). Alert email: ALERT_SMTP_ENABLED;
# empty ALERT_SMTP_* reuse SMTP_*. See .env.example.
GRAFANA_PORT=${GRAFANA_PORT}
ALERT_EMAIL=${ALERT_EMAIL}
ALERT_SMTP_ENABLED=${ALERT_SMTP_ENABLED}
ALERT_SMTP_HOST=${ALERT_SMTP_HOST}
ALERT_SMTP_PORT=${ALERT_SMTP_PORT}
ALERT_SMTP_USER=${ALERT_SMTP_USER}
ALERT_SMTP_PASSWORD=${ALERT_SMTP_PASSWORD}
ALERT_SMTP_FROM=${ALERT_SMTP_FROM}
WATCHDOG_URL=${WATCHDOG_URL}
"
  fi
  # the nightly backup runs only with the bundled database; false on your own Postgres keeps the backup alert off
  if [ -z "$DB_HOST" ]; then
    BACKUP_BLOCK="# Each night the backup service dumps the bundled database and uploads it to your S3 bucket (S3_BUCKET); dumps
# older than 14 days are deleted there. On by default. Set false if you take your own backups.
BACKUP_NIGHTLY=true
# Time of the dump, UTC, HH:MM. Pick a quiet hour.
BACKUP_TIME_UTC=03:00"
  else
    BACKUP_BLOCK="# Your own Postgres: no backup service; keeps the backup alert off. Back it up with your provider.
BACKUP_NIGHTLY=false"
  fi
  if [ -n "$OFFLINE_FILE" ]; then
    RELEASE_CHECK_BLOCK="# Installed from the offline bundle: no in-app check for new releases (empty turns it off)
RELEASE_CHECK_URL="
  else
    RELEASE_CHECK_BLOCK="# Where the in-app check for new releases looks. Empty turns the check off.
RELEASE_CHECK_URL=${RELEASE_CHECK_URL_DEFAULT}"
  fi

  cat > "$ENV_FILE" <<EOF
LICENSE_KEY=${LICENSE_KEY}

${REGISTRY_BLOCK}# 127.0.0.1 = reachable only from this server (your reverse proxy). See .env.example before changing.
BIND_ADDRESS=127.0.0.1
API_PORT=${API_PORT}
CONNECTOR_PORT=${CONNECTOR_PORT}
WEBHOOKS_PORT=${WEBHOOKS_PORT}
FRONTEND_PORT=${FRONTEND_PORT}
SUPERADMIN_PORT=${SUPERADMIN_PORT}

COMPOSE_PROFILES=${PROFILES}
ALLOW_PRIVATE_WEBHOOK_URLS=true

APP_PRODUCTION=true
LOGIN_VERIFICATION_ENABLED=true
BASE_DOMAIN=${BASE_DOMAIN}
SUPER_ADMIN_DOMAIN=${SUPER_ADMIN_DOMAIN}
INTEGRATIONS_DOMAIN=${INTEGRATIONS_DOMAIN}

CORS_ORIGINS=${CORS_ORIGINS}
CORS_HEADERS=Origin,Content-Type,Accept,Authorization
CORS_METHODS=GET,POST,PUT,PATCH,DELETE,OPTIONS

SERVER_READ_TIMEOUT=30s
SERVER_WRITE_TIMEOUT=30s
SERVER_IDLE_TIMEOUT=60s

# Filled in by install.sh with the Docker network gateway. 127.0.0.1 does NOT work here.
TRUSTED_PROXIES=

# Empty DB_HOST = the bundled Postgres container (profile bundled-db). See .env.example.
DB_HOST=${DB_HOST}
DB_PORT=${DB_PORT}
DB_NAME=${DB_NAME}
DB_SSLMODE=${DB_SSLMODE}
DB_CA_CERT=${DB_CA_CERT}
DB_ADMIN_USER=${DB_ADMIN_USER}
DB_USER=${DB_USER}
DB_PASSWORD=${DB_PASSWORD}
DB_OWNER_PASSWORD=${DB_OWNER_PASSWORD}
DB_APP_PASSWORD=${DB_APP_PASSWORD}
DB_WHATSAPP_PASSWORD=${DB_WHATSAPP_PASSWORD}
DB_MONITOR_PASSWORD=${DB_MONITOR_PASSWORD}
DB_MIN_CONNS=2
DB_MAX_CONN_LIFETIME=1h
DB_MAX_CONN_IDLE_TIME=30m

# Empty REDIS_HOST = the bundled Valkey container (profile bundled-redis). See .env.example.
REDIS_HOST=${REDIS_HOST}
REDIS_PORT=${REDIS_PORT}
REDIS_USERNAME=${REDIS_USERNAME}
REDIS_PASSWORD=${REDIS_PASSWORD}
REDIS_TLS=${REDIS_TLS}
REDIS_CA_CERT=${REDIS_CA_CERT}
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

SIGNING_KEY=${SIGNING_KEY}
ACCESS_TOKEN_EXPIRATION_DURATION=15m
REFRESH_TOKEN_EXPIRATION_DURATION=168h

BOOTSTRAP_SUPER_ADMIN_EMAIL=${BOOTSTRAP_SUPER_ADMIN_EMAIL}
BOOTSTRAP_SUPER_ADMIN_PASSWORD=${BOOTSTRAP_SUPER_ADMIN_PASSWORD}

PII_MASTER_KEY=${PII_MASTER_KEY}

ADAPTER_CREDENTIALS_MASTER_KEY=${ADAPTER_CREDENTIALS_MASTER_KEY}

S3_ENDPOINT=${S3_ENDPOINT}
S3_REGION=${S3_REGION}
S3_BUCKET=${S3_BUCKET}
S3_ACCESS_KEY=${S3_ACCESS_KEY}
S3_SECRET_KEY=${S3_SECRET_KEY}

${BACKUP_BLOCK}

MAIL_PROVIDER=${MAIL_PROVIDER}
MAIL_SENDER_EMAIL=${MAIL_SENDER_EMAIL}
MAIL_SIGNING_KEY=${MAIL_SIGNING_KEY}
MAIL_RESET_EXPIRATION_DURATION=4h

MAILGUN_DOMAIN=${MAILGUN_DOMAIN}
MAILGUN_API_KEY=${MAILGUN_API_KEY}
MAILGUN_REGION=${MAILGUN_REGION}

SMTP_HOST=${SMTP_HOST}
SMTP_PORT=${SMTP_PORT}
SMTP_USERNAME=${SMTP_USERNAME}
SMTP_PASSWORD=${SMTP_PASSWORD}

RATE_LIMIT_IP_MAX=10
RATE_LIMIT_IP_WINDOW=1m
RATE_LIMIT_USER_MAX=300
RATE_LIMIT_USER_WINDOW=1m
RATE_LIMIT_PROJECT_MAX=1000
RATE_LIMIT_PROJECT_WINDOW=1m

# Monitoring passwords are generated even with monitoring off, so turning it on needs no new secret.
GRAFANA_ADMIN_PASSWORD=${GRAFANA_ADMIN_PASSWORD}
${MONITORING_BLOCK}
# Docker's data directory, for reading container logs (monitoring)
DOCKER_ROOT_DIR=${DOCKER_ROOT_DIR}
# The compose project name (the install directory's name), for the monitoring log filter
COMPOSE_PROJECT_NAME=${COMPOSE_PROJECT_NAME}
${RELEASE_CHECK_BLOCK}
EOF

  # A confirmation (or mode) left by an earlier install is about another .env: the new one must be copied too.
  rm -f "$ENV_CONFIRMED_FILE" "$INSTALL_MODE_FILE"
  echo ".env written (readable only by you)."
  echo
fi

# ── The install's values, from .env (every mode) ─────────────────────────────
BASE_DOMAIN="$(env_value BASE_DOMAIN)"
SUPER_ADMIN_DOMAIN="$(env_value SUPER_ADMIN_DOMAIN)"
INTEGRATIONS_DOMAIN="$(env_value INTEGRATIONS_DOMAIN)"
BOOTSTRAP_SUPER_ADMIN_EMAIL="$(env_value BOOTSTRAP_SUPER_ADMIN_EMAIL)"
DATABASE_MODE=bundled
[ -n "$(env_value DB_HOST)" ] && DATABASE_MODE=managed
REDIS_MODE=bundled
[ -n "$(env_value REDIS_HOST)" ] && REDIS_MODE=managed
MONITORING=no
[[ ",$(env_value COMPOSE_PROFILES)," == *",monitoring,"* ]] && MONITORING=yes
ALERT_SMTP_ENABLED="$(env_value ALERT_SMTP_ENABLED)"
if [ -n "$OFFLINE_FILE" ] && ! offline_env; then
  set_env_key RELEASE_CHECK_URL ""
fi

mkdir -p certs
chmod 755 certs

# ── 6. Images ─────────────────────────────────────────────────────────────────
# The lock holds config digests. `docker image inspect` gives that as the ID only with Docker's classic image store;
# with the containerd store (the default of new Docker installs) the ID is another digest, and `docker save` names the
# config digest in both. The save reads the whole image, so it runs only when the plain ID doesn't match.
image_config_id() {
  { docker save "$1" 2> /dev/null | tar -xOf - manifest.json 2> /dev/null || true; } \
    | sed -nE 's/.*"Config":"(blobs\/sha256\/)?([0-9a-f]{64})(\.json)?".*/sha256:\2/p'
}

# verify_images [compose profile flags]: every image those profiles ask for must be on this Docker with the image ID
# images.lock (from the release archive, written by release/package.sh) has for it. The lock names the ghcr.io
# images; with a REGISTRY mirror the same IDs are looked up under the mirror's names. Prints each bad image and
# returns 1 when the lock is missing, an image has no line, is missing or is a different image.
verify_images() {
  local lock="${SCRIPT_DIR}/images.lock" registry refs ref locked_ref want got bad=0
  if [ ! -f "$lock" ]; then
    echo "images.lock is missing from ${SCRIPT_DIR}, so the images can't be checked. Nothing was started." >&2
    echo "Use the release archive of ${BUNDLE_VERSION} (or its offline bundle), not a copy of the repository." >&2
    return 1
  fi
  registry="$(env_value REGISTRY)"
  registry="${registry%/}"
  if ! refs="$(docker compose -f "$COMPOSE_FILE" "$@" config --images | sort -u)"; then
    echo "Listing the images failed — see the error above." >&2
    return 1
  fi
  while IFS= read -r ref; do
    [ -n "$ref" ] || continue
    locked_ref="$ref"
    if [ -n "$registry" ] && [ "$registry" != "$DEFAULT_REGISTRY" ] && [[ "$ref" == "${registry}/"* ]]; then
      locked_ref="${DEFAULT_REGISTRY}/${ref#"${registry}/"}"
    fi
    want="$(awk -v r="$locked_ref" '$1 == r { print $2; exit }' "$lock")"
    if [ -z "$want" ]; then
      echo "Image ${ref}: images.lock has no line for it." >&2
      bad=1
      continue
    fi
    if ! got="$(docker image inspect -f '{{.Id}}' "$ref" 2>/dev/null)"; then
      echo "Image ${ref}: not on this server." >&2
      bad=1
    elif [ "$got" != "$want" ] && [ "$(image_config_id "$ref")" != "$want" ]; then
      echo "Image ${ref}: its ID ${got} is not the one images.lock names for this release (${want})." >&2
      bad=1
    fi
  done <<< "$refs"
  [ "$bad" -eq 0 ]
}

# Every profile in COMPOSE_PROFILES (compose reads .env), plus the migrate service.
if [ -n "$OFFLINE_FILE" ]; then
  echo "Loading the images from the offline bundle (a few minutes)..."
  if ! docker load -i "${OFFLINE_DIR_CONTENT}/images.tar"; then
    echo "Loading the images failed — see the error above (disk full?). ${ENV_FILE} is kept." >&2
    echo "Once fixed, retry without regenerating secrets: ./install.sh --resume --offline=${OFFLINE_FILE}" >&2
    exit 1
  fi
  # images.tar holds the images under their ghcr.io names; with a REGISTRY mirror the compose file asks for the
  # mirror's names, which would be pulled (and fail on a server with no access). Tag the loaded ones to match.
  REGISTRY_VALUE="$(env_value REGISTRY)"
  REGISTRY_VALUE="${REGISTRY_VALUE%/}"
  if [ -n "$REGISTRY_VALUE" ] && [ "$REGISTRY_VALUE" != "$DEFAULT_REGISTRY" ]; then
    echo "Tagging the loaded images for your registry ${REGISTRY_VALUE}..."
    if ! DEFAULT_REFS="$(REGISTRY="$DEFAULT_REGISTRY" docker compose -f "$COMPOSE_FILE" --profile '*' config --images)"; then
      echo "Listing the images failed — see the error above. ${ENV_FILE} is kept." >&2
      echo "Once fixed, retry without regenerating secrets: ./install.sh --resume --offline=${OFFLINE_FILE}" >&2
      exit 1
    fi
    while IFS= read -r ref; do
      [[ "$ref" == "${DEFAULT_REGISTRY}/"* ]] || continue
      docker image inspect "$ref" > /dev/null 2>&1 || continue
      docker tag "$ref" "${REGISTRY_VALUE}/${ref#"${DEFAULT_REGISTRY}"/}"
    done <<< "$DEFAULT_REFS"
  fi
  rm -rf "$OFFLINE_DIR"
  OFFLINE_DIR=""
elif offline_env && [ "$MODE" = resume ]; then
  echo "Offline install: using the images already loaded (pass --offline=<file> to load them again)."
else
  echo "Pulling images..."
  if ! docker compose -f "$COMPOSE_FILE" pull || ! docker compose -f "$COMPOSE_FILE" pull migrate; then
    echo "Pulling the images failed — see the error above. ${ENV_FILE} is kept." >&2
    echo "Check the registry access (or install from the offline bundle with --offline=<file>)." >&2
    echo "Once fixed, retry without regenerating secrets: ./install.sh --resume" >&2
    exit 1
  fi
fi

# What was pulled or loaded must be what this release was built with, before anything starts. A bundle loads every
# profile's images; a pull (or the images of an earlier offline install) covers the profiles in use and migrate.
VERIFY_PROFILES=()
if [ -n "$OFFLINE_FILE" ]; then
  VERIFY_PROFILES=(--profile '*')
else
  for p in $(env_value COMPOSE_PROFILES | tr ',' ' ') migrate; do
    VERIFY_PROFILES+=(--profile "$p")
  done
fi
echo "Checking the images against images.lock..."
if ! verify_images "${VERIFY_PROFILES[@]}"; then
  echo "The images are not the ones this release was built with. Nothing was started; no container, volume or data was changed (${ENV_FILE} is kept)." >&2
  if [ -n "$OFFLINE_FILE" ]; then
    echo "Download the offline bundle again from the release page, then re-run: ./install.sh --resume --offline=${OFFLINE_FILE}" >&2
  else
    echo "Pull the images again (a mirror: copy them again from ghcr.io), then re-run: ./install.sh --resume" >&2
  fi
  exit 1
fi
echo "Images OK."

# ── 7. Frontend and bundled containers ────────────────────────────────────────
# A reverse proxy on this server reaches the containers through the Docker network gateway, so
# that's the address the app must trust for X-Forwarded-For. The network only exists once
# something on it is started, so start the bundled postgres and valkey (if used) and frontend
# first (frontend is on the published-ports network), read the gateway, then start the app.
echo "Starting the frontend and the bundled containers..."
# Containers read these as other users (Grafana uid 472, Postgres, Fluent Bit and VictoriaMetrics as root without
# DAC_OVERRIDE; backup and backup_upload as uid 10001). An archive extracted under a hardened umask (027, CIS)
# leaves them unreadable to those users.
chmod -R a+rX monitoring proxy postgres backup
chmod 755 backup postgres postgres/apply-roles.sh && chmod 644 postgres/pg_hba.conf postgres/roles.sql
START_SERVICES=(frontend)
if [ "$DATABASE_MODE" = "bundled" ]; then
  START_SERVICES+=(postgres)
fi
if [ "$REDIS_MODE" = "bundled" ]; then
  START_SERVICES+=(valkey)
fi
if ! docker compose -f "$COMPOSE_FILE" up -d "${START_SERVICES[@]}"; then
  echo "Starting ${START_SERVICES[*]} failed — see the error above. ${ENV_FILE} is kept." >&2
  echo "Once fixed, retry without regenerating secrets: ./install.sh --resume" >&2
  exit 1
fi

if [ "$DATABASE_MODE" = "bundled" ]; then
  # Waiting on 127.0.0.1 skips the temporary socket-only server Postgres runs while
  # initialising a new volume.
  echo "Waiting for the database..."
  DB_READY=false
  for _ in $(seq 1 60); do
    if docker compose -f "$COMPOSE_FILE" exec -T postgres pg_isready -q -h 127.0.0.1 >/dev/null 2>&1; then
      DB_READY=true
      break
    fi
    sleep 2
  done
  if [ "$DB_READY" != true ]; then
    echo "The database did not start in time." >&2
    echo "Check logs with: docker compose -f ${COMPOSE_FILE} logs postgres" >&2
    echo "Once fixed, retry without regenerating secrets: ./install.sh --resume" >&2
    exit 1
  fi
fi

# ── 7b. Dead server: the database must not be ahead of, or behind a stop migration of, this bundle ──────────
# The external database is the old server's production data, and this installer takes no restore point and
# records no PITR time. So it only installs the version the old server ran. A pending migration that needs the
# app stopped (stop_from in migrate status) means a newer version: that one is installed through ./update.sh,
# which asks for the restore point and stops the app.
# A bundled dead server skips this: its new database stays empty until restore.sh (step 11).
if [ "$DEAD_SERVER" = true ] && [ "$DEAD_SERVER_BUNDLED" != true ]; then
  echo "Reading the database version..."
  # migrate status --json: one compact JSON line on stdout, read by sed; stderr (JSON logs) kept for the failure
  # text and install.log, never parsed.
  MIGRATE_LOG="$(mktemp)"
  MS_RC=0
  MS_OUT="$(docker compose -f "$COMPOSE_FILE" run --rm -T --no-deps migrate ./player-pulse migrate status --json < /dev/null 2> "$MIGRATE_LOG")" || MS_RC=$?
  MS_LINE="$(printf '%s\n' "$MS_OUT" | grep '^{' | tail -n1 || true)"
  MS_DB="$(sed -nE 's/.*"db_version":([0-9]+).*/\1/p' <<< "$MS_LINE")"
  MS_DIRTY="$(sed -nE 's/.*"dirty":(true|false).*/\1/p' <<< "$MS_LINE")"
  MS_STATE="$(sed -nE 's/.*"state":"([a-z]+)".*/\1/p' <<< "$MS_LINE")"
  MS_STOP_FROM="$(sed -nE 's/.*"stop_from":([0-9]+).*/\1/p' <<< "$MS_LINE")"
  if [ "$MS_RC" -ne 0 ] || [ -z "$MS_DB" ] || [ -z "$MS_DIRTY" ] || [ -z "$MS_STATE" ] || [ -z "$MS_STOP_FROM" ]; then
    echo "Reading the database version failed (exit ${MS_RC}):" >&2
    printf '%s\n' "$MS_OUT" | tail -n 20 >&2
    tail -n 20 "$MIGRATE_LOG" >&2
    echo "Nothing was changed on the database." >&2
    echo "Check DB_HOST, DB_PORT and the firewall of the database, then retry: ./install.sh --resume" >&2
    exit 1
  fi
  cat "$MIGRATE_LOG" >> "${INSTALL_LOG:-/dev/null}"
  rm -f "$MIGRATE_LOG"
  MIGRATE_LOG=""
  case "$MS_STATE" in
    dirty)
      echo "A database migration stopped halfway on this database (version ${MS_DB}, dirty). Nothing was changed on it." >&2
      echo "Don't continue on this server: get the database back to a restore point (docs/backups.md), or contact support." >&2
      exit 1
      ;;
    ahead)
      echo "This database is newer than ${BUNDLE_VERSION}. Nothing was changed on it. Install the version the old server ran with --existing-env." >&2
      exit 1
      ;;
    empty)
      echo "This database has no schema: it isn't the old server's database. Nothing was changed on it." >&2
      echo "Check DB_HOST, DB_PORT and DB_NAME in ${ENV_FILE} (the saved copy), then retry: ./install.sh --resume" >&2
      exit 1
      ;;
    current | behind) ;;
    *)
      echo "migrate status reported an unknown state '${MS_STATE}'. Nothing was changed on the database." >&2
      echo "install.sh called the tool wrongly: send this output to support." >&2
      exit 1
      ;;
  esac
  if (( MS_STOP_FROM > 0 )); then
    echo "This database is at migration ${MS_DB}, and ${BUNDLE_VERSION} has a migration (${MS_STOP_FROM}) that needs the app stopped." >&2
    echo "${BUNDLE_VERSION} is newer than the version the old server ran. Nothing was changed on the database." >&2
    echo "Install the version the old server ran with --existing-env, then run ./update.sh ${BUNDLE_VERSION}:" >&2
    echo "it asks for a restore point, saves the recovery time and stops the app for that migration." >&2
    exit 1
  fi
  echo "The database is at migration ${MS_DB}."
  unset MS_RC MS_OUT MS_LINE MS_DB MS_DIRTY MS_STATE MS_STOP_FROM
fi

# ── 8. Database roles ─────────────────────────────────────────────────────────
# The app never connects as the database superuser or the provider's admin:
# postgres/roles.sql creates pp_owner (runs migrations), pp_app (used by the services, data
# access only), pp_whatsapp and pp_monitor, and gives our tables to pp_owner, before any
# service starts. Managed: as DB_ADMIN_USER, whose password is asked here (or read from
# PGPASSWORD) and never stored.
echo "Setting up database roles..."
if ! ./postgres/apply-roles.sh "$COMPOSE_FILE"; then
  echo "Setting up database roles failed — see the error above." >&2
  echo "A missing *_PASSWORD in ${ENV_FILE} can be added as KEY=<value from: openssl rand -hex 32>." >&2
  echo "Once fixed, retry without regenerating secrets: ./install.sh --resume" >&2
  exit 1
fi

# ── 8b. Settings and services, before the schema is touched ───────────────────
# NET is left out: no app answers yet. On a new database doctor warns (exit 3) about the empty schema and the key
# check values; on a dead server a warning is about real data, so it asks. A bundled dead server's database is
# still the new, empty one here (the dump comes in step 11): as a new install.
echo "Checking the settings and services (player-pulse doctor)..."
DOCTOR_RC=0
run_doctor CFG,DB,MIG,KV,S3,TIME,LIC,KEY || DOCTOR_RC=$?
tool_rc_or_stop "$DOCTOR_RC" "player-pulse doctor" \
  "Nothing was started. ${ENV_FILE} and the database roles are kept. Fix the problem, then: ./install.sh --resume"
if [ "$DOCTOR_RC" -eq 3 ]; then
  if [ "$DEAD_SERVER" != true ] || [ "$DEAD_SERVER_BUNDLED" = true ]; then
    echo "Warnings on a new database are expected: the schema is empty and the key check value is written on the first start."
  elif [ "$NON_INTERACTIVE" != true ]; then
    read -r -p "Continue? [Y/n]: " answer || answer=n
    if [[ "$answer" =~ ^[Nn] ]]; then
      echo "Stopped at your answer. Nothing was started. ${ENV_FILE} and the database roles are kept; nothing was changed on the database." >&2
      echo "Once the warnings above are handled, run: ./install.sh --resume" >&2
      exit 1
    fi
  fi
fi

# ── 9. Migrations, as their own step ──────────────────────────────────────────
# migrate up, then the super admin bootstrap (only while there is no super admin). A bundled dead server skips it:
# on the still empty database it would bootstrap a new super admin; restore.sh migrates the restored one if behind.
if [ "$DEAD_SERVER_BUNDLED" != true ]; then
  echo "Updating the database schema..."
  MIGRATE_LOG="$(mktemp)"
  if ! docker compose -f "$COMPOSE_FILE" run --rm -T --no-deps migrate < /dev/null > "$MIGRATE_LOG" 2>&1; then
    echo "The database migrations failed. Their last lines:" >&2
    tail -n 30 "$MIGRATE_LOG" >&2
    echo "No app service was started. ${ENV_FILE} and the database are kept." >&2
    echo "Once fixed, retry without regenerating secrets: ./install.sh --resume" >&2
    exit 1
  fi
  rm -f "$MIGRATE_LOG"
  MIGRATE_LOG=""
  echo "Database schema up to date."
fi

# ── 10. TRUSTED_PROXIES ───────────────────────────────────────────────────────
GATEWAY="$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.Gateway}}{{end}}' "$(docker compose -f "$COMPOSE_FILE" ps -q frontend)" 2>/dev/null || true)"
TRUSTED_PROXIES_VALUE="$(env_value TRUSTED_PROXIES)"
if [ -z "$TRUSTED_PROXIES_VALUE" ]; then
  if [ -n "$GATEWAY" ]; then
    set_env_key TRUSTED_PROXIES "${GATEWAY}/32"
    echo "TRUSTED_PROXIES set to ${GATEWAY}/32 (the Docker network gateway a reverse proxy on this server connects through)."
  else
    echo "Warning: could not detect the Docker network gateway — set TRUSTED_PROXIES by hand, see the setup guide." >&2
  fi
elif [ "$DEAD_SERVER" = true ] && [ -n "$GATEWAY" ] && [ "$TRUSTED_PROXIES_VALUE" != "${GATEWAY}/32" ] \
  && [[ "$TRUSTED_PROXIES_VALUE" =~ ^(172\.(1[6-9]|2[0-9]|3[01])|192\.168)\.[0-9]+\.1/32$ ]]; then
  # The old server's Docker gateway: this server's differs.
  set_env_key TRUSTED_PROXIES "${GATEWAY}/32"
  echo "TRUSTED_PROXIES changed from ${TRUSTED_PROXIES_VALUE} (the old server's Docker gateway) to ${GATEWAY}/32 (this server's)."
fi

# ── 11. Start ─────────────────────────────────────────────────────────────────
RESTORED_AT=""
if [ "$DEAD_SERVER_BUNDLED" = true ]; then
  # restore.sh stops, restores the dump, applies the roles again, migrates if behind, runs the restore checks,
  # starts and runs verify. .bundle_version first, so an install finished by hand with ./restore.sh (below) has it.
  echo "$BUNDLE_VERSION" > .bundle_version || true
  echo "Restoring the database from ${RESTORE_DUMP} (./restore.sh)..."
  if ! PP_INSTALL_DIR="$SCRIPT_DIR" ./restore.sh --dump "$RESTORE_DUMP" --yes --non-interactive < /dev/null; then
    echo >&2
    echo "Restoring the dump failed (above). The files and .env of this install are in place." >&2
    echo "Fix the cause, then run: ./restore.sh --dump ${RESTORE_DUMP}" >&2
    exit 1
  fi
  # The restore point restore.sh recorded: the dump's time.
  RESTORED_AT="$(sed -nE 's/.* action=restore .*restore_point=([^ ]*) .*result=ok$/\1/p' .update_log 2>/dev/null | tail -n1 || true)"
else
  echo "Starting services and waiting until they're healthy (up to 5 minutes)..."
  if ! docker compose -f "$COMPOSE_FILE" up -d --wait --wait-timeout 300; then
    echo >&2
    echo "The services didn't all start healthy (waited up to 5 minutes). Not healthy:" >&2
    report_stuck_services
    echo "The database and ${ENV_FILE} are kept; nothing was deleted." >&2
    echo "Once fixed, retry without regenerating secrets: ./install.sh --resume" >&2
    exit 1
  fi

  echo "All services are healthy."

  # ── 11b. Every role runs this version, then every check ─────────────────────
  echo "Checking that every role runs ${BUNDLE_VERSION} (player-pulse verify)..."
  VERIFY_RC=0
  run_tool verify --roles "$(app_roles_csv)" || VERIFY_RC=$?
  tool_rc_or_stop "$VERIFY_RC" "player-pulse verify" \
    "The services started but not every role reports this version. The database and ${ENV_FILE} are kept; nothing was deleted. Once fixed, retry without regenerating secrets: ./install.sh --resume"
fi

# A problem here doesn't stop the install: the CRM runs, and the admin must still see the summary and the admin
# password note. The script exits 1 at the very end.
echo "Checking the settings and services again (player-pulse doctor)..."
DOCTOR_RC=0
run_doctor CFG,DB,MIG,KV,S3,TIME,LIC,KEY,NET || DOCTOR_RC=$?
case "$DOCTOR_RC" in
  0)
    DOCTOR_RESULT="all passed"
    echo "All checks passed."
    ;;
  3) DOCTOR_RESULT="warnings (above)" ;;
  1)
    DOCTOR_RESULT="a problem (above)"
    echo "The CRM is running, but a check found a problem (above)." >&2
    ;;
  *)
    DOCTOR_RESULT="a problem (above)"
    echo "install.sh called the tool wrongly (exit ${DOCTOR_RC}): send this output to support." >&2
    ;;
esac

# ── 12. Initial admin password ────────────────────────────────────────────────
# The super admin now exists, so the bootstrap password moves from .env to its own file. The
# key stays in .env with an empty value: update.sh fills in missing keys marked "generated"
# with a new random value. Bootstrap only runs while super_admins is empty, so the empty value
# is never read. migrate ran with run --rm, so no container keeps the password. A dead-server
# install changes no secret in .env.
if [ "$DEAD_SERVER" != true ]; then
  BOOTSTRAP_PASSWORD_VALUE="$(env_value BOOTSTRAP_SUPER_ADMIN_PASSWORD)"
  if [ -n "$BOOTSTRAP_PASSWORD_VALUE" ]; then
    if ! { printf '%s\n' "$BOOTSTRAP_PASSWORD_VALUE" > "$ADMIN_PASSWORD_FILE" && chmod 600 "$ADMIN_PASSWORD_FILE"; }; then
      echo "The stack is running, but the initial admin password couldn't be written to ${ADMIN_PASSWORD_FILE}" >&2
      echo "(disk full or read-only?). It's still in ${ENV_FILE}; nothing else changed." >&2
      echo "Once fixed, finish with: ./install.sh --resume" >&2
      exit 1
    fi
    if ! sed -i 's/^BOOTSTRAP_SUPER_ADMIN_PASSWORD=.*/BOOTSTRAP_SUPER_ADMIN_PASSWORD=/' "$ENV_FILE"; then
      echo "The stack is running and the initial admin password is in ${ADMIN_PASSWORD_FILE}, but it" >&2
      echo "couldn't be removed from ${ENV_FILE}. Once fixed, finish with: ./install.sh --resume" >&2
      exit 1
    fi
  fi
  unset BOOTSTRAP_PASSWORD_VALUE
fi

# ── 13. .env copy confirmation ────────────────────────────────────────────────
# A dead-server install starts from the saved copy, so it is confirmed by definition.
CONFIRMED_HOW=""
if [ -f "$ENV_CONFIRMED_FILE" ]; then
  CONFIRMED_HOW="kept"
elif [ "$DEAD_SERVER" = true ]; then
  CONFIRMED_HOW="installed from the saved copy (--existing-env)"
elif [ "$ENV_COPIED" = true ]; then
  CONFIRMED_HOW="--env-copied"
else
  echo
  echo "########################################################################"
  echo "# Copy ${ENV_FILE} off this server now"
  echo "########################################################################"
  echo "${SCRIPT_DIR}/${ENV_FILE} holds PII_MASTER_KEY, ADAPTER_CREDENTIALS_MASTER_KEY and every"
  echo "password. Without it nobody, us included, can decrypt player data. Copy it off this"
  echo "server now (password manager or vault), and keep it apart from database backups."
  echo
  while true; do
    if ! read -r -p 'Type "copied" once it is copied: ' answer; then
      echo >&2
      echo "The install is running; confirm with ./install.sh --resume" >&2
      exit 1
    fi
    if [[ "$answer" =~ ^[Cc][Oo][Pp][Ii][Ee][Dd]$ ]]; then
      break
    fi
  done
  CONFIRMED_HOW="typed copied"
fi

# ── 14. Records ───────────────────────────────────────────────────────────────
if [ "$CONFIRMED_HOW" != kept ]; then
  if ! printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$CONFIRMED_HOW" > "$ENV_CONFIRMED_FILE"; then
    echo "Warning: couldn't write ${ENV_CONFIRMED_FILE}; update.sh will ask for the .env copy once more." >&2
  fi
fi
if ! echo "$BUNDLE_VERSION" > .bundle_version; then
  echo "Warning: couldn't write .bundle_version, which update.sh reads to know the installed bundle." >&2
  echo "Create it by hand: echo ${BUNDLE_VERSION} > .bundle_version" >&2
fi

# ── 15. Summary ───────────────────────────────────────────────────────────────
BIND_ADDRESS_VALUE="$(env_value BIND_ADDRESS)"
BIND_ADDRESS_VALUE="${BIND_ADDRESS_VALUE:-127.0.0.1}"
API_PORT_VALUE="$(env_value API_PORT)"
CONNECTOR_PORT_VALUE="$(env_value CONNECTOR_PORT)"
WEBHOOKS_PORT_VALUE="$(env_value WEBHOOKS_PORT)"
FRONTEND_PORT_VALUE="$(env_value FRONTEND_PORT)"
SUPERADMIN_PORT_VALUE="$(env_value SUPERADMIN_PORT)"
GRAFANA_PORT_VALUE="$(env_value GRAFANA_PORT)"
ELAPSED=$(( SECONDS - STARTED_AT ))

echo
echo "########################################################################"
echo "# Installation complete (bundle ${BUNDLE_VERSION})"
echo "########################################################################"
echo
if [ "$DEAD_SERVER_BUNDLED" = true ]; then
  echo "Restored from $(basename "$RESTORE_DUMP") (data up to ${RESTORED_AT:-the time the dump was taken})."
  echo "After the restore:"
  echo "  - Re-apply the player erasures made after that time by hand (PP-RST-001, docs/checks.md#pp-rst-001)."
  echo "  - Ask the owners of the WhatsApp numbers listed above to link them again if they show"
  echo "    \"connection problem\" or \"logged out\"."
  echo "Point DNS or your reverse proxy at this server."
  echo "Took $(( ELAPSED / 60 ))m $(( ELAPSED % 60 ))s."
  echo
elif [ "$DEAD_SERVER" = true ]; then
  echo "This install runs bundle ${BUNDLE_VERSION}; it must be the version the old server ran. For a newer one, run ./update.sh <version> now."
  echo "The database and files are the existing ones. Point DNS or your reverse proxy at this server."
  echo "Took $(( ELAPSED / 60 ))m $(( ELAPSED % 60 ))s."
  echo
fi
echo "The services listen on ${BIND_ADDRESS_VALUE} only, ports:"
echo "  CRM ${FRONTEND_PORT_VALUE:-3000}, API ${API_PORT_VALUE:-8000}, connector ${CONNECTOR_PORT_VALUE:-8001},"
echo "  webhooks ${WEBHOOKS_PORT_VALUE:-8002}, super admin ${SUPERADMIN_PORT_VALUE:-3001}$([ "$MONITORING" = yes ] && echo ", Grafana ${GRAFANA_PORT_VALUE:-3002}")"
echo "They're reachable from the internet only through your reverse proxy."
echo
echo "Three hostnames, each for its audience:"
echo "  ${BASE_DOMAIN}  CRM: your staff; may be VPN-only"
echo "  ${INTEGRATIONS_DOMAIN:-<INTEGRATIONS_DOMAIN not set>}  integrations: the Connector API and /webhooks/; public or allow-listed"
echo "  ${SUPER_ADMIN_DOMAIN}  admin: the super admin panel and Grafana; internal only"
echo
if [ "$DEAD_SERVER" != true ]; then
  echo "First login, once the reverse proxy is ready: https://${SUPER_ADMIN_DOMAIN}"
  echo "  Email:    ${BOOTSTRAP_SUPER_ADMIN_EMAIL}"
  if [ -f "$ADMIN_PASSWORD_FILE" ]; then
    echo "  Password: run  sudo cat ${SCRIPT_DIR}/${ADMIN_PASSWORD_FILE}"
    echo "  Change the password after logging in, then delete that file:"
    echo "    rm ${SCRIPT_DIR}/${ADMIN_PASSWORD_FILE}"
  fi
  echo
fi
if [ "$MONITORING" = yes ]; then
  echo "Grafana: https://${SUPER_ADMIN_DOMAIN}/grafana/ (user admin, password GRAFANA_ADMIN_PASSWORD in ${ENV_FILE})."
  echo "The alert rules are tuned for size S (docs/sizing.md)."
  if [ "$ALERT_SMTP_ENABLED" != true ]; then
    echo "WARNING: email alerts are off; alerts show only in Grafana. Set ALERT_SMTP_ENABLED=true (and ALERT_SMTP_* for Mailgun) in .env, then run:"
    echo "  docker compose -f ${COMPOSE_FILE} up -d grafana"
  fi
  if [ -z "$(env_value WATCHDOG_URL)" ]; then
    echo "Monitoring has no watchdog: nothing tells you if the monitoring stack itself stops. Set WATCHDOG_URL in .env (docs/monitoring.md)."
  fi
  echo
fi
echo "Checks (player-pulse doctor): ${DOCTOR_RESULT}"
if [ "$DOCTOR_RC" -ne 0 ]; then
  echo "  The PP-NET checks warn until the reverse proxy is set up: expected."
fi
echo "  To run the checks again, for example after you set up the reverse proxy (PP-NET checks):"
echo "    docker compose -f ${COMPOSE_FILE} run --rm tools ./player-pulse doctor --roles $(app_roles_csv no-whatsapp)"
if [[ ",$(app_roles_csv)," == *",whatsapp,"* ]]; then
  echo "  For the WhatsApp settings:"
  echo "    docker compose -f ${COMPOSE_FILE} run --rm --no-deps whatsapp ./player-pulse doctor --only CFG --roles whatsapp"
fi
echo
echo "The licence key is stored in the database on the first start. Renew it later in the super admin"
echo "panel (Licence), not in .env."
echo
if [ "$DATABASE_MODE" = "bundled" ]; then
  echo "The database runs in the bundled container: for pilots and evaluation. Production moves"
  echo "to an external Postgres — docs/backups.md."
  BACKUP_NIGHTLY_VALUE="$(env_value BACKUP_NIGHTLY)"
  if [ "${BACKUP_NIGHTLY_VALUE:-true}" = true ]; then
    BACKUP_TIME_VALUE="$(env_value BACKUP_TIME_UTC)"
    echo "Nightly backup: on, ${BACKUP_TIME_VALUE:-03:00} UTC, into your S3 bucket. Check it the day after:"
    echo "  docker compose -f ${COMPOSE_FILE} logs --tail 20 backup_upload"
  else
    echo "Nightly backup: off (BACKUP_NIGHTLY=${BACKUP_NIGHTLY_VALUE} in ${ENV_FILE}); back the database up yourself (docs/backups.md)."
  fi
else
  echo "Turn on automated backups and point-in-time recovery in your database provider,"
  echo "if they aren't on by default."
  echo "Backups of your own Postgres are yours (docs/backups.md)."
fi
echo
echo "Next steps (details in docs/setup-guide.md):"
echo "  - Write your nginx config: ./proxy/render-nginx.sh"
echo "  - Get certificates for the three hostnames (certbot): ${BASE_DOMAIN}, ${INTEGRATIONS_DOMAIN:-<integrations>}, ${SUPER_ADMIN_DOMAIN}"
echo "  - Turn on a firewall that allows only SSH, 80 and 443 from the internet"
if [ "$DEAD_SERVER" != true ]; then
  echo "  - Create your tenant in the super admin panel (https://${SUPER_ADMIN_DOMAIN})."
  echo "    For a single-tenant install, set its domain to ${BASE_DOMAIN}: no tenant DNS or proxy block"
  echo "    is needed for it; more tenants need their own subdomain."
fi
# The doctor after the start found a problem (step 11b): the CRM runs, but the install isn't clean.
case "$DOCTOR_RC" in
  0 | 3) ;;
  *)
    echo >&2
    echo "The install finished, but player-pulse doctor found a problem (Checks, above). The CRM is running; nothing was deleted." >&2
    echo "Fix it, then check again with the doctor command above." >&2
    exit 1
    ;;
esac
