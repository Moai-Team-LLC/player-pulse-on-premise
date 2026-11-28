#!/usr/bin/env bash
# First-time setup for a Player Pulse on-premise installation.
# Run from inside the player-pulse-on-premise directory (alongside docker-compose.on-premise.yml).
#
# If pull/start fails partway through a first-time install, don't re-run this
# script plain — .env already exists and secrets shouldn't be regenerated.
# Instead run: ./install.sh --resume
set -euo pipefail
umask 077

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

BUNDLE_VERSION="1.7.0"
COMPOSE_FILE="docker-compose.on-premise.yml"
ENV_FILE=".env"
ADMIN_PASSWORD_FILE="initial-admin-password"
MIN_COMPOSE_VERSION="2.20"
DB_CA_FILE="certs/db-ca.crt"
REDIS_CA_FILE="certs/redis-ca.crt"

# Copies the CA certificate file $1 to $2 (inside certs/), readable by the containers.
# Fails when $1 isn't a readable PEM certificate.
install_ca_file() {
  local source="${1/#\~/$HOME}" target="$2"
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

# Names every service that isn't running healthy (or, for migrations, didn't exit 0)
# and prints the command that shows its logs.
report_stuck_services() {
  local service state health exit_code ids stuck=()
  ids="$(docker compose -f "$COMPOSE_FILE" ps -a -q 2>/dev/null || true)"
  if [ -z "$ids" ]; then
    echo "  (no containers found; see the docker compose error above)" >&2
    return 0
  fi
  while read -r service state health exit_code; do
    if [ "$service" = "migrations" ]; then
      [ "$state" = "exited" ] && [ "$exit_code" = "0" ] && continue
    else
      [ "$state" = "running" ] && { [ "$health" = "-" ] || [ "$health" = "healthy" ]; } && continue
    fi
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

print_usage() {
  cat <<'USAGE'
Usage: ./install.sh [flags]

Runs interactively by default, prompting for anything not passed as a flag.
Pass all required flags to run fully non-interactively.

  --domain=...                   Domain for the main CRM
  --super-admin-domain=...       Domain for the super admin panel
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
  --cors-origins=...             Optional, derived from the two domains above if omitted
  --super-admin-email=...        Email for the initial super admin account

  --s3-endpoint=...              S3 API endpoint without the bucket, e.g. https://fra1.digitaloceanspaces.com
  --s3-region=...                S3 region, e.g. fra1 (Spaces), eu-central-1 (AWS), auto (R2)
  --s3-bucket=...                S3 bucket name (create it first, keep it private)
  --s3-access-key=...            S3 access key for that bucket
  --s3-secret-key=...            S3 secret key for that bucket

  --database=managed|bundled     Your managed Postgres 17+ (default), or the bundled
                                 container for evaluation (no backups, no high availability)
  --db-host=...                  Managed: database host
  --db-port=...                  Managed: database port
  --db-name=...                  Database name (defaults to player_pulse). Managed: create
                                 it first as the admin user below
  --db-admin-user=...            Managed: the provider's admin user that created the database
                                 (doadmin, postgres, ...). Its password is asked once, or read
                                 from PGPASSWORD, and never stored
  --db-ca-cert=...               Managed: path to the provider's CA certificate file, or
                                 "system" when its certificate chains to a public CA

  --redis=bundled|managed        The bundled Redis container (default), or your managed
                                 Redis or Valkey
  --redis-host=...               Managed: Redis host
  --redis-port=...               Managed: Redis port
  --redis-username=...           Managed: Redis username, if your provider uses one
  --redis-password=...           Managed: Redis password
  --redis-tls=true|false         Managed: connect over TLS (defaults to true)
  --redis-ca-cert=...            Managed, with TLS: path to the provider's CA certificate
                                 file; leave out when its certificate chains to a public CA

  --adapters=...                 Optional, comma-separated. Leave empty to run with none —
                                 you can add adapters later by editing COMPOSE_PROFILES in
                                 .env and running docker compose up -d.

  --api-port=...                 Host port for the API (defaults to 8000 if left blank interactively)
  --connector-port=...           Host port for the connector (defaults to 8001)
  --frontend-port=...            Host port for the CRM frontend (defaults to 3000)
  --superadmin-port=...          Host port for the super admin panel (defaults to 3001)
  --adapter-mailgun-port=...     Host port for the mailgun adapter (defaults to 8002)
  --adapter-voiso-port=...       Host port for the voiso adapter (defaults to 8003)
  --adapter-sms-retail-port=...  Host port for the sms-retail adapter (defaults to 8004)
  --adapter-intercom-port=...    Host port for the intercom adapter (defaults to 8005)

  --resume                       Reuse an existing .env instead of generating a new one
                                 (use this to retry after a failed first-time install)

  --help, -h                     Show this message and exit
USAGE
}

# ── Flag parsing ──────────────────────────────────────────────────────────────
BASE_DOMAIN=""
SUPER_ADMIN_DOMAIN=""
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
ADAPTER_PROFILES=""
API_PORT=""
CONNECTOR_PORT=""
FRONTEND_PORT=""
SUPERADMIN_PORT=""
ADAPTER_MAILGUN_PORT=""
ADAPTER_VOISO_PORT=""
ADAPTER_SMS_RETAIL_PORT=""
ADAPTER_INTERCOM_PORT=""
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
RESUME=false

for arg in "$@"; do
  case "$arg" in
    --domain=*) BASE_DOMAIN="${arg#*=}" ;;
    --super-admin-domain=*) SUPER_ADMIN_DOMAIN="${arg#*=}" ;;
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
    --adapters=*) ADAPTER_PROFILES="${arg#*=}" ;;
    --api-port=*) API_PORT="${arg#*=}" ;;
    --connector-port=*) CONNECTOR_PORT="${arg#*=}" ;;
    --frontend-port=*) FRONTEND_PORT="${arg#*=}" ;;
    --superadmin-port=*) SUPERADMIN_PORT="${arg#*=}" ;;
    --adapter-mailgun-port=*) ADAPTER_MAILGUN_PORT="${arg#*=}" ;;
    --adapter-voiso-port=*) ADAPTER_VOISO_PORT="${arg#*=}" ;;
    --adapter-sms-retail-port=*) ADAPTER_SMS_RETAIL_PORT="${arg#*=}" ;;
    --adapter-intercom-port=*) ADAPTER_INTERCOM_PORT="${arg#*=}" ;;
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
    --resume) RESUME=true ;;
    --help|-h)
      print_usage
      exit 0
      ;;
    *)
      echo "Unknown argument: $arg" >&2
      exit 1
      ;;
  esac
done

# ── Prerequisites ─────────────────────────────────────────────────────────────
# Forwards whatever was already given via flags (empty is fine — preflight
# falls back to an existing .env, then documented defaults, for anything not
# passed here). On --resume this means preflight checks the real values
# already on disk, not just bare defaults.
echo "Checking prerequisites..."
echo

if ! ./preflight.sh \
  --domain="$BASE_DOMAIN" \
  --super-admin-domain="$SUPER_ADMIN_DOMAIN" \
  --adapters="$ADAPTER_PROFILES" \
  --db-host="$DB_HOST" \
  --db-port="$DB_PORT" \
  --redis-host="$REDIS_HOST" \
  --redis-port="$REDIS_PORT" \
  --api-port="$API_PORT" \
  --connector-port="$CONNECTOR_PORT" \
  --frontend-port="$FRONTEND_PORT" \
  --superadmin-port="$SUPERADMIN_PORT" \
  --adapter-mailgun-port="$ADAPTER_MAILGUN_PORT" \
  --adapter-voiso-port="$ADAPTER_VOISO_PORT" \
  --adapter-sms-retail-port="$ADAPTER_SMS_RETAIL_PORT" \
  --adapter-intercom-port="$ADAPTER_INTERCOM_PORT"
then
  echo >&2
  echo "Preflight found critical issues — fix them, then re-run ./install.sh." >&2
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

if [ "$RESUME" = true ]; then
  # ── Resume: reuse an existing .env, skip prompts and secret generation ──────
  if [ ! -f "$ENV_FILE" ]; then
    echo "$ENV_FILE not found — nothing to resume. Run install.sh without --resume for a first-time setup." >&2
    exit 1
  fi

  echo "Resuming with existing $ENV_FILE (no secrets regenerated)..."
  BASE_DOMAIN="$(grep '^BASE_DOMAIN=' "$ENV_FILE" | cut -d= -f2-)"
  SUPER_ADMIN_DOMAIN="$(grep '^SUPER_ADMIN_DOMAIN=' "$ENV_FILE" | cut -d= -f2-)"
  BOOTSTRAP_SUPER_ADMIN_EMAIL="$(grep '^BOOTSTRAP_SUPER_ADMIN_EMAIL=' "$ENV_FILE" | cut -d= -f2-)"
  DATABASE_MODE="bundled"
  if [ -n "$(grep '^DB_HOST=' "$ENV_FILE" | tail -n1 | cut -d= -f2- | sed -e 's/[[:space:]]#.*//' -e 's/[[:space:]]*$//' || true)" ]; then
    DATABASE_MODE="managed"
  fi
  REDIS_MODE="bundled"
  if [ -n "$(grep '^REDIS_HOST=' "$ENV_FILE" | tail -n1 | cut -d= -f2- | sed -e 's/[[:space:]]#.*//' -e 's/[[:space:]]*$//' || true)" ]; then
    REDIS_MODE="managed"
  fi
  echo
else
  # ── Interactive prompts (skipped if already set via flag) ────────────────────
  prompt() {
    local var_name="$1" prompt_text="$2" current_value="${!1}" input=""
    if [ -z "$current_value" ]; then
      read -r -p "$prompt_text: " input || true
      eval "$var_name=\"\$input\""
    fi
  }

  prompt_with_default() {
    local var_name="$1" prompt_text="$2" default_value="$3" current_value="${!1}" input=""
    if [ -z "$current_value" ]; then
      read -r -p "$prompt_text [$default_value]: " input || true
      eval "$var_name=\"\${input:-$default_value}\""
    fi
  }

  # Like prompt, but the typed value isn't shown on screen.
  prompt_secret() {
    local var_name="$1" prompt_text="$2" current_value="${!1}" input=""
    if [ -z "$current_value" ]; then
      read -r -s -p "$prompt_text (input hidden): " input || true
      echo
      eval "$var_name=\"\$input\""
    fi
  }

  prompt BASE_DOMAIN "Domain for the main CRM (e.g. crm.client.com)"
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
      if [ -z "$SMTP_PORT" ]; then
        read -r -p "SMTP port [587]: " input || true
        SMTP_PORT="${input:-587}"
      fi
      prompt SMTP_USERNAME "SMTP username"
      prompt_secret SMTP_PASSWORD "SMTP password"
      ;;
    *)
      echo "MAIL_PROVIDER must be 'mailgun' or 'smtp', got: '$MAIL_PROVIDER'" >&2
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
  echo "Azure, ...), which keeps the backups, or the bundled container for evaluation"
  echo "(no backups, no high availability). See 'Database' in the setup guide."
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
  echo "Redis — the bundled container (it keeps sessions, rate limits and caches), or"
  echo "your managed Redis or Valkey."
  prompt_with_default REDIS_MODE "Redis (bundled or managed)" bundled
  if [ "$REDIS_MODE" = "managed" ]; then
    prompt REDIS_HOST "Redis host"
    prompt REDIS_PORT "Redis port"
    prompt REDIS_USERNAME "Redis username (blank if your provider uses none)"
    prompt_secret REDIS_PASSWORD "Redis password"
    prompt_with_default REDIS_TLS "Connect over TLS (true or false)" true
    if [ "$REDIS_TLS" = "true" ]; then
      prompt REDIS_CA_CERT_SOURCE "Path to the provider's CA certificate file (blank for a public CA)"
    fi
  fi

  if [ -z "$ADAPTER_PROFILES" ]; then
    echo
    echo "Adapters are optional — you can skip this and add one later by editing"
    echo "COMPOSE_PROFILES in .env and running docker compose up -d."
    echo "Available: mailgun, voiso, sms-retail, intercom, whatsapp"
    read -r -p "Adapters to activate now (comma-separated, or blank to skip): " ADAPTER_PROFILES || true
  fi

  if [ -n "$ADAPTER_PROFILES" ]; then
    IFS=',' read -ra profiles <<< "$ADAPTER_PROFILES"
    for p in "${profiles[@]}"; do
      case "$p" in
        mailgun|voiso|sms-retail|intercom|whatsapp) ;;
        *)
          echo "Unknown adapter: '$p' — must be one of: mailgun, voiso, sms-retail, intercom, whatsapp" >&2
          exit 1
          ;;
      esac
    done
  fi

  echo
  echo "Host ports — press Enter to accept the default, or enter a different"
  echo "port if one of these is already taken on your server."
  prompt_with_default API_PORT "API port" 8000
  prompt_with_default CONNECTOR_PORT "Connector port" 8001
  prompt_with_default FRONTEND_PORT "Frontend port" 3000
  prompt_with_default SUPERADMIN_PORT "Super admin port" 3001
  if [[ ",$ADAPTER_PROFILES," == *",mailgun,"* ]]; then
    prompt_with_default ADAPTER_MAILGUN_PORT "Mailgun adapter port" 8002
  else
    ADAPTER_MAILGUN_PORT="${ADAPTER_MAILGUN_PORT:-8002}"
  fi
  if [[ ",$ADAPTER_PROFILES," == *",voiso,"* ]]; then
    prompt_with_default ADAPTER_VOISO_PORT "Voiso adapter port" 8003
  else
    ADAPTER_VOISO_PORT="${ADAPTER_VOISO_PORT:-8003}"
  fi
  if [[ ",$ADAPTER_PROFILES," == *",sms-retail,"* ]]; then
    prompt_with_default ADAPTER_SMS_RETAIL_PORT "SMS-RETAIL adapter port" 8004
  else
    ADAPTER_SMS_RETAIL_PORT="${ADAPTER_SMS_RETAIL_PORT:-8004}"
  fi
  if [[ ",$ADAPTER_PROFILES," == *",intercom,"* ]]; then
    prompt_with_default ADAPTER_INTERCOM_PORT "Intercom adapter port" 8005
  else
    ADAPTER_INTERCOM_PORT="${ADAPTER_INTERCOM_PORT:-8005}"
  fi

  # Every port must be unique, even across adapters you haven't activated yet
  # — otherwise activating one later, with a port that collides with something
  # already running, fails with a confusing Docker bind error at that point
  # instead of here, where it's easy to fix.
  port_names=(API_PORT CONNECTOR_PORT FRONTEND_PORT SUPERADMIN_PORT ADAPTER_MAILGUN_PORT ADAPTER_VOISO_PORT ADAPTER_SMS_RETAIL_PORT ADAPTER_INTERCOM_PORT)
  for ((i = 0; i < ${#port_names[@]}; i++)); do
    for ((j = i + 1; j < ${#port_names[@]}; j++)); do
      name_i="${port_names[i]}"
      name_j="${port_names[j]}"
      if [ "${!name_i}" = "${!name_j}" ]; then
        echo "Port conflict: $name_i and $name_j are both set to ${!name_i}." >&2
        echo "Every port must be different, even for an adapter you haven't" >&2
        echo "activated yet — pick a different value for one of them." >&2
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

  if [ ${#missing[@]} -gt 0 ]; then
    echo "Missing required value(s):" >&2
    for m in "${missing[@]}"; do
      echo "  - $m" >&2
    done
    exit 1
  fi

  if [[ ! "$S3_ENDPOINT" =~ ^https?://[^/]+/?$ ]]; then
    echo "S3_ENDPOINT must be just the provider's endpoint, starting with https://" >&2
    echo "and without the bucket name or a path, e.g. https://fra1.digitaloceanspaces.com" >&2
    echo "Got: '$S3_ENDPOINT'" >&2
    exit 1
  fi
  S3_ENDPOINT="${S3_ENDPOINT%/}"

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
  REDIS_CA_CERT=""
  if [ "$REDIS_MODE" = "bundled" ]; then
    REDIS_PASSWORD="$(openssl rand -hex 32)"
    REDIS_HOST=""
    REDIS_PORT=""
    REDIS_USERNAME=""
    REDIS_TLS=""
  fi
  PROFILES="$ADAPTER_PROFILES"
  if [ "$DATABASE_MODE" = "bundled" ]; then
    PROFILES="${PROFILES:+${PROFILES},}bundled-db"
  fi
  if [ "$REDIS_MODE" = "bundled" ]; then
    PROFILES="${PROFILES:+${PROFILES},}bundled-redis"
  fi
  SIGNING_KEY="$(openssl rand -hex 32)"
  MAIL_SIGNING_KEY="$(openssl rand -hex 32)"
  PII_MASTER_KEY="$(openssl rand -hex 32)"
  ADAPTER_CREDENTIALS_MASTER_KEY="$(openssl rand -hex 32)"
  BOOTSTRAP_SUPER_ADMIN_PASSWORD="$(openssl rand -hex 32)"

  echo "Secrets generated."
  echo

  # ── Write .env ────────────────────────────────────────────────────────────────
  if [ -f "$ENV_FILE" ]; then
    echo "$ENV_FILE already exists — refusing to overwrite." >&2
    echo "If a previous install failed after this point, run: ./install.sh --resume" >&2
    echo "Otherwise, remove $ENV_FILE first if you want to start over." >&2
    exit 1
  fi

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

  cat > "$ENV_FILE" <<EOF
LICENSE_KEY=${LICENSE_KEY}

# 127.0.0.1 = reachable only from this server (your reverse proxy). See .env.example before changing.
BIND_ADDRESS=127.0.0.1
API_PORT=${API_PORT}
CONNECTOR_PORT=${CONNECTOR_PORT}
FRONTEND_PORT=${FRONTEND_PORT}
SUPERADMIN_PORT=${SUPERADMIN_PORT}
ADAPTER_MAILGUN_PORT=${ADAPTER_MAILGUN_PORT}
ADAPTER_VOISO_PORT=${ADAPTER_VOISO_PORT}
ADAPTER_SMS_RETAIL_PORT=${ADAPTER_SMS_RETAIL_PORT}
ADAPTER_INTERCOM_PORT=${ADAPTER_INTERCOM_PORT}

COMPOSE_PROFILES=${PROFILES}
ALLOW_PRIVATE_WEBHOOK_URLS=true

APP_PRODUCTION=true
LOGIN_VERIFICATION_ENABLED=true
BASE_DOMAIN=${BASE_DOMAIN}
SUPER_ADMIN_DOMAIN=${SUPER_ADMIN_DOMAIN}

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
DB_MAX_CONNS=10
DB_MIN_CONNS=2
DB_MAX_CONN_LIFETIME=1h
DB_MAX_CONN_IDLE_TIME=30m

# Empty REDIS_HOST = the bundled Redis container (profile bundled-redis). See .env.example.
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
EOF

  echo ".env written (readable only by you)."
  echo
fi

mkdir -p certs
chmod 755 certs

# ── Pull images and start ─────────────────────────────────────────────────────
echo "Pulling images..."
docker compose -f "$COMPOSE_FILE" pull

# ── TRUSTED_PROXIES ───────────────────────────────────────────────────────────
# A reverse proxy on this server reaches the containers through the Docker
# network gateway, so that's the address the app must trust for X-Forwarded-For.
# The network only exists once something on it is started, so start the bundled
# postgres and redis (if used) and frontend first (frontend is the one on the
# published-ports network), read the gateway, then start the app with the final .env.
echo "Starting the frontend and the bundled containers..."
chmod 755 postgres postgres/apply-roles.sh && chmod 644 postgres/pg_hba.conf postgres/roles.sql
START_SERVICES=(frontend)
if [ "$DATABASE_MODE" = "bundled" ]; then
  START_SERVICES+=(postgres)
fi
if [ "$REDIS_MODE" = "bundled" ]; then
  START_SERVICES+=(redis)
fi
docker compose -f "$COMPOSE_FILE" up -d "${START_SERVICES[@]}"

# ── Database roles ────────────────────────────────────────────────────────────
# The app never connects as the database superuser or the provider's admin:
# postgres/roles.sql creates pp_owner (runs migrations), pp_app (used by the
# services, data access only) and pp_whatsapp, and gives our tables to pp_owner,
# before any service starts. Bundled: through the socket inside the container;
# waiting on 127.0.0.1 skips the temporary socket-only server Postgres runs while
# initialising a new volume. Managed: over TLS as DB_ADMIN_USER, whose password
# is asked here (or read from PGPASSWORD) and never stored.
if [ "$DATABASE_MODE" = "bundled" ]; then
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

echo "Setting up database roles..."
if ! ./postgres/apply-roles.sh "$COMPOSE_FILE"; then
  echo "Setting up database roles failed — see the error above." >&2
  echo "A missing *_PASSWORD in ${ENV_FILE} can be added as KEY=<value from: openssl rand -hex 32>." >&2
  echo "Once fixed, retry without regenerating secrets: ./install.sh --resume" >&2
  exit 1
fi

TRUSTED_PROXIES_VALUE="$(grep '^TRUSTED_PROXIES=' "$ENV_FILE" | cut -d= -f2- || true)"
if [ -z "$TRUSTED_PROXIES_VALUE" ]; then
  GATEWAY="$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.Gateway}}{{end}}' "$(docker compose -f "$COMPOSE_FILE" ps -q frontend)" 2>/dev/null || true)"
  if [ -n "$GATEWAY" ]; then
    sed -i "s#^TRUSTED_PROXIES=.*#TRUSTED_PROXIES=${GATEWAY}/32#" "$ENV_FILE"
    echo "TRUSTED_PROXIES set to ${GATEWAY}/32 (the Docker network gateway a reverse proxy on this server connects through)."
  else
    echo "Warning: could not detect the Docker network gateway — set TRUSTED_PROXIES by hand, see the setup guide." >&2
  fi
fi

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

# ── Initial admin password ────────────────────────────────────────────────────
# The super admin now exists, so the bootstrap password moves from .env to its own
# file and the migrations container is recreated without it. The key stays in .env
# with an empty value: update.sh fills in missing keys marked "generated" with a
# new random value. Bootstrap only runs while super_admins is empty, so the empty
# value is never read.
BOOTSTRAP_PASSWORD_VALUE="$(grep '^BOOTSTRAP_SUPER_ADMIN_PASSWORD=' "$ENV_FILE" | cut -d= -f2- || true)"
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
  if ! docker compose -f "$COMPOSE_FILE" up -d migrations; then
    echo "Warning: the initial admin password was moved to ${ADMIN_PASSWORD_FILE}, but the migrations" >&2
    echo "container couldn't be recreated without it, so it still holds the password in its settings." >&2
    echo "The rest of the install is fine. Retry with: docker compose -f ${COMPOSE_FILE} up -d migrations" >&2
  fi
fi
unset BOOTSTRAP_PASSWORD_VALUE

if ! echo "$BUNDLE_VERSION" > .bundle_version; then
  echo "Warning: couldn't write .bundle_version, which update.sh reads to know the installed bundle." >&2
  echo "Create it by hand: echo ${BUNDLE_VERSION} > .bundle_version" >&2
fi

# ── Summary ───────────────────────────────────────────────────────────────────
BIND_ADDRESS_VALUE="$(grep '^BIND_ADDRESS=' "$ENV_FILE" | cut -d= -f2- || true)"
BIND_ADDRESS_VALUE="${BIND_ADDRESS_VALUE:-127.0.0.1}"
API_PORT_VALUE="$(grep '^API_PORT=' "$ENV_FILE" | cut -d= -f2-)"
FRONTEND_PORT_VALUE="$(grep '^FRONTEND_PORT=' "$ENV_FILE" | cut -d= -f2-)"
SUPERADMIN_PORT_VALUE="$(grep '^SUPERADMIN_PORT=' "$ENV_FILE" | cut -d= -f2-)"

echo
echo "########################################################################"
echo "# Installation complete (bundle ${BUNDLE_VERSION})"
echo "########################################################################"
echo
echo "The services listen on ${BIND_ADDRESS_VALUE} only, ports:"
echo "  CRM ${FRONTEND_PORT_VALUE:-3000}, super admin ${SUPERADMIN_PORT_VALUE:-3001}, API ${API_PORT_VALUE}"
echo "They're reachable from the internet only through your reverse proxy (setup guide, section 6)."
echo
echo "First login, once the reverse proxy is ready: https://${SUPER_ADMIN_DOMAIN}"
echo "  Email:    ${BOOTSTRAP_SUPER_ADMIN_EMAIL}"
if [ -f "$ADMIN_PASSWORD_FILE" ]; then
  echo "  Password: run  sudo cat ${SCRIPT_DIR}/${ADMIN_PASSWORD_FILE}"
  echo "  Change the password after logging in, then delete that file:"
  echo "    rm ${SCRIPT_DIR}/${ADMIN_PASSWORD_FILE}"
fi
echo
echo "Back up ${ENV_FILE} now, somewhere safe outside this server (password manager, vault)."
echo "It holds PII_MASTER_KEY: without it, player data can't be decrypted, not by you"
echo "and not by us. Setup guide, section 5."
echo
if [ "$DATABASE_MODE" = "bundled" ]; then
  echo "The database runs in the bundled container: it has no backups and is meant for"
  echo "evaluation. For real data, move to a managed Postgres (setup guide, 'Database')."
else
  echo "Turn on automated backups and point-in-time recovery in your database provider,"
  echo "if they aren't on by default."
fi
echo
echo "Next steps (details in docs/setup-guide.md):"
echo "  - Set up your reverse proxy with HTTPS for ${BASE_DOMAIN} and ${SUPER_ADMIN_DOMAIN} (section 6)"
echo "  - Turn on a firewall that allows only SSH, 80 and 443 from the internet (section 7)"
echo "  - Point DNS for each tenant's subdomain of ${BASE_DOMAIN} at your reverse proxy (section 9)"
