#!/usr/bin/env bash
# Checks whether this server is ready to run Player Pulse on-premise.
#
# Every check always runs, regardless of earlier results — you always see the
# full picture in one pass, not just the first thing that's wrong. Read-only,
# no side effects, safe to run repeatedly, and does not require Docker to
# already be working (that's one of the things it checks). Run this standalone,
# any time — days before you actually install, or right before.
#
# Usage:
#   ./preflight.sh
#   ./preflight.sh --domain=crm.client.com --super-admin-domain=admin.client.com --integrations-domain=int.client.com
#   ./preflight.sh --offline          (an install from the offline bundle: no registry check)
#
# Values: flag (if given) > the env file (.env, or --env-file=<path>, if it exists) >
# documented default.
#
# Exit code: 0 if no critical issues were found, 1 if any were. Warnings never
# affect the exit code.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR" || exit 1

ENV_FILE=".env"
COMPOSE_FILE="docker-compose.on-premise.yml"
MIN_DOCKER_MAJOR=24
# warnings below these: size S (docs/sizing.md)
MIN_MEMORY_KB=7500000   # an 8 GB server reports a little less than 8 GiB in /proc/meminfo
MIN_DISK_GB=40

print_usage() {
  cat <<'USAGE'
Usage: ./preflight.sh [flags]

  --domain=...                   Check DNS for the main CRM domain
  --super-admin-domain=...       Check DNS for the super admin domain
  --integrations-domain=...      Check DNS for the integrations domain (connector + webhooks)
  --db-host=... --db-port=...    Check that your managed database is reachable
  --redis-host=... --redis-port=...
                                 Check that your own Redis / Valkey is reachable
  --registry=...                 Image registry to check (defaults to ghcr.io/moai-team-llc)
  --offline                      Installing from the offline bundle: skip the registry check
  --monitoring=yes|no            Whether the monitoring profile runs (defaults to yes, or
                                 COMPOSE_PROFILES in an existing .env)
  --env-file=...                 Read values from this file instead of .env

  --api-port=...                 Host port or range to check for the API (defaults to 8000)
  --connector-port=...           Host port or range to check for the connector (defaults to 8001)
  --webhooks-port=...            Host port or range to check for the webhooks service (defaults to 8002)
  --frontend-port=...            Host port to check for the frontend (defaults to 3000)
  --superadmin-port=...          Host port to check for the super admin panel (defaults to 3001)
  --grafana-port=...             Host port to check for Grafana (defaults to 3002; monitoring only)

  --help, -h                     Show this message and exit

A port is one number (8000) or a range (8100-8101). <ROLE>_COPIES in the env file
(API_COPIES and so on, 1 to 20, default 1) sets how many copies of a role run: the
API, connector and webhooks ports (the old adapter ports too, with WEBHOOKS_COPIES)
then need a range with at least one port per copy.
USAGE
}

DOMAIN=""
SUPER_ADMIN_DOMAIN=""
INTEGRATIONS_DOMAIN=""
DB_HOST_VALUE="" DB_PORT_VALUE="" REDIS_HOST_VALUE="" REDIS_PORT_VALUE=""
REGISTRY_VALUE=""
OFFLINE=false
MONITORING=""
API_PORT="" CONNECTOR_PORT="" WEBHOOKS_PORT="" FRONTEND_PORT="" SUPERADMIN_PORT="" GRAFANA_PORT=""
# shellcheck disable=SC2034  # read through "${!name}" in the port loops
ADAPTER_VOISO_PORT="" ADAPTER_SMS_RETAIL_PORT="" ADAPTER_INTERCOM_PORT=""

# shellcheck disable=SC2034  # the port vars set below are dereferenced indirectly via "${!name}" in the port-checking loops further down
for arg in "$@"; do
  case "$arg" in
    --domain=*) DOMAIN="${arg#*=}" ;;
    --super-admin-domain=*) SUPER_ADMIN_DOMAIN="${arg#*=}" ;;
    --integrations-domain=*) INTEGRATIONS_DOMAIN="${arg#*=}" ;;
    --db-host=*) DB_HOST_VALUE="${arg#*=}" ;;
    --db-port=*) DB_PORT_VALUE="${arg#*=}" ;;
    --redis-host=*) REDIS_HOST_VALUE="${arg#*=}" ;;
    --redis-port=*) REDIS_PORT_VALUE="${arg#*=}" ;;
    --registry=*) REGISTRY_VALUE="${arg#*=}" ;;
    --offline) OFFLINE=true ;;
    --monitoring=*) MONITORING="${arg#*=}" ;;
    --env-file=*) ENV_FILE="${arg#*=}" ;;
    --api-port=*) API_PORT="${arg#*=}" ;;
    --connector-port=*) CONNECTOR_PORT="${arg#*=}" ;;
    --webhooks-port=*) WEBHOOKS_PORT="${arg#*=}" ;;
    --frontend-port=*) FRONTEND_PORT="${arg#*=}" ;;
    --superadmin-port=*) SUPERADMIN_PORT="${arg#*=}" ;;
    --grafana-port=*) GRAFANA_PORT="${arg#*=}" ;;
    --help|-h) print_usage; exit 0 ;;
    *) echo "Unknown argument: $arg" >&2; exit 1 ;;
  esac
done

# ── Resolve values: flag > env file > documented default ──────────────────
env_value() {
  [ -f "$ENV_FILE" ] && grep "^$1=" "$ENV_FILE" 2>/dev/null | tail -n1 | cut -d= -f2- | sed -e 's/[[:space:]]#.*//' -e 's/[[:space:]]*$//' -e 's/^"\(.*\)"$/\1/' -e "s/^'\(.*\)'$/\1/"
}

# Succeeds when host $1 accepts a TCP connection on port $2 within 5 seconds.
tcp_reachable() {
  # shellcheck disable=SC2016
  if command -v timeout >/dev/null 2>&1; then
    timeout 5 bash -c '(exec 3<>"/dev/tcp/$0/$1") 2>/dev/null' "$1" "$2"
  else
    bash -c '(exec 3<>"/dev/tcp/$0/$1") 2>/dev/null' "$1" "$2"
  fi
}

# Prints the HTTP status of URL $1, or 000 when it can't be reached.
#   curl prints 000 itself when it fails, so its exit status is ignored here.
http_status() {
  local status
  status="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 10 "$1" 2>/dev/null)" || true
  echo "${status:-000}"
}

resolve() {
  local var_name="$1" default_value="$2" current="${!1}" from_env
  if [ -n "$current" ]; then return; fi
  # shellcheck disable=SC2034  # from_env is referenced inside the eval string below, which shellcheck can't trace
  from_env="$(env_value "$var_name")"
  eval "$var_name=\"\${from_env:-$default_value}\""
}

resolve API_PORT 8000
resolve CONNECTOR_PORT 8001
resolve WEBHOOKS_PORT 8002
resolve FRONTEND_PORT 3000
resolve SUPERADMIN_PORT 3001
resolve GRAFANA_PORT 3002
# the 1.7 webhook ports, still published by the webhooks service (compose defaults)
resolve ADAPTER_VOISO_PORT 8003
resolve ADAPTER_SMS_RETAIL_PORT 8004
resolve ADAPTER_INTERCOM_PORT 8005

if [ -z "$DOMAIN" ]; then DOMAIN="$(env_value BASE_DOMAIN)"; fi
if [ -z "$SUPER_ADMIN_DOMAIN" ]; then SUPER_ADMIN_DOMAIN="$(env_value SUPER_ADMIN_DOMAIN)"; fi
if [ -z "$INTEGRATIONS_DOMAIN" ]; then INTEGRATIONS_DOMAIN="$(env_value INTEGRATIONS_DOMAIN)"; fi
if [ -z "$REGISTRY_VALUE" ]; then REGISTRY_VALUE="$(env_value REGISTRY)"; fi
REGISTRY_VALUE="${REGISTRY_VALUE:-ghcr.io/moai-team-llc}"
if [ -z "$MONITORING" ]; then
  if [ -f "$ENV_FILE" ]; then
    if [[ ",$(env_value COMPOSE_PROFILES)," == *",monitoring,"* ]]; then MONITORING=yes; else MONITORING=no; fi
  else
    MONITORING=yes
  fi
fi

# ── Result tracking — every check runs no matter what came before ──────────
CRITICAL_FAILS=()
WARNINGS=()

pass() { echo "  ✅ $1"; }
warn() { echo "  ⚠️  $1"; WARNINGS+=("$1"); }
fail() { echo "  ❌ $1"; CRITICAL_FAILS+=("$1"); }

echo "Player Pulse — preflight check"
echo "==============================="

case "$MONITORING" in
  yes|no) ;;
  *) fail "--monitoring must be yes or no, got '$MONITORING'" ;;
esac

# ── Operating system ─────────────────────────────────────────────────────────
echo
echo "Operating system"
if [ -r /etc/os-release ]; then
  os_id="$(sed -n 's/^ID=//p' /etc/os-release | tr -d "\"'" | head -n1)"
  os_version="$(sed -n 's/^VERSION_ID=//p' /etc/os-release | tr -d "\"'" | head -n1)"
  case "${os_id} ${os_version}" in
    "ubuntu 22.04"|"ubuntu 24.04"|"debian 12"|"rocky 9"|"rocky 9."*|"almalinux 9"|"almalinux 9."*)
      pass "OS: ${os_id} ${os_version} (tested)" ;;
    *) warn "OS: ${os_id:-unknown} ${os_version} is not in the tested list (Ubuntu 22.04 / 24.04, Debian 12, Rocky / AlmaLinux 9); it should work" ;;
  esac
else
  warn "Could not read /etc/os-release — not in the tested list (Ubuntu 22.04 / 24.04, Debian 12, Rocky / AlmaLinux 9); it should work on a Linux with Docker"
fi

# ── Docker ───────────────────────────────────────────────────────────────────
echo
echo "Docker"
DOCKER_INSTALLED=false
if command -v docker >/dev/null 2>&1; then
  DOCKER_INSTALLED=true
  pass "Docker is installed"
else
  fail "Docker is not installed — see https://docs.docker.com/engine/install/"
fi

DOCKER_UP=false
if [ "$DOCKER_INSTALLED" = true ] && docker info >/dev/null 2>&1; then
  DOCKER_UP=true
  pass "Docker daemon is running and reachable"
elif [ "$DOCKER_INSTALLED" = true ]; then
  if getent group docker >/dev/null 2>&1 && ! id -nG "$(id -un)" 2>/dev/null | grep -qw docker; then
    fail "Docker daemon not reachable — your user isn't in the 'docker' group. Run: sudo usermod -aG docker \$USER, then log out and back in"
  else
    fail "Docker daemon not reachable — is it running? Try: sudo systemctl start docker"
  fi
else
  fail "Docker daemon check skipped — Docker isn't installed"
fi

if [ "$DOCKER_UP" = true ]; then
  engine_version="$(docker version -f '{{.Server.Version}}' 2>/dev/null || true)"
  engine_major="${engine_version%%.*}"
  if [[ "$engine_major" =~ ^[0-9]+$ ]] && [ "$engine_major" -ge "$MIN_DOCKER_MAJOR" ]; then
    pass "Docker Engine ${engine_version}"
  else
    fail "Docker Engine ${MIN_DOCKER_MAJOR} or newer is needed (found: ${engine_version:-unknown}) — upgrade docker-ce from Docker's own repository"
  fi
fi

if [ "$DOCKER_UP" = true ] && docker compose version >/dev/null 2>&1; then
  pass "Docker Compose v2 is available"
else
  fail "Docker Compose v2 plugin not found (the legacy standalone docker-compose doesn't count) — see https://docs.docker.com/compose/install/"
fi

# ── Tools ────────────────────────────────────────────────────────────────────
echo
echo "Tools"
for tool in openssl curl tar sha256sum; do
  if command -v "$tool" >/dev/null 2>&1; then pass "$tool is installed"; else fail "$tool is not installed"; fi
done

# ── Architecture ─────────────────────────────────────────────────────────────
echo
echo "Architecture"
arch="$(uname -m)"
case "$arch" in
  x86_64|amd64) pass "Architecture is amd64 ($arch)" ;;
  *) fail "Architecture is $arch — Player Pulse images are currently published for amd64 only; this server cannot run them" ;;
esac

# ── Registry connectivity ───────────────────────────────────────────────────
echo
echo "Registry connectivity"
registry_host="${REGISTRY_VALUE%%/*}"
if [ "$OFFLINE" = true ]; then
  echo "  (skipped — installing from the offline bundle)"
elif command -v curl >/dev/null 2>&1; then
  status="$(http_status "https://${registry_host}/v2/")"
  if [ "$status" != "000" ]; then
    pass "${registry_host} is reachable (HTTP $status)"
  else
    fail "${registry_host} is not reachable — image pulls will fail. Check outbound firewall rules (port 443 to ${registry_host}), or install from the offline bundle (--offline)"
  fi
else
  fail "Registry connectivity check skipped — curl isn't installed"
fi

# ── Disk space ───────────────────────────────────────────────────────────────
# Images of two versions, container logs (50 MB × 5 per container), monitoring data and the bundled
# Postgres live in Docker's data directory, which is often on another disk than this folder.
echo
echo "Disk space"
docker_root=""
if [ "$DOCKER_UP" = true ]; then
  docker_root="$(docker info --format '{{.DockerRootDir}}' 2>/dev/null || true)"
fi
disk_path="${docker_root:-.}"
avail_kb="$(df -Pk "$disk_path" 2>/dev/null | awk 'NR==2 {print $4}')"
if [ -n "${avail_kb:-}" ]; then
  avail_gb=$(( avail_kb / 1024 / 1024 ))
  if [ "$avail_gb" -lt "$MIN_DISK_GB" ]; then
    warn "Only ${avail_gb}GB free for Docker data ($disk_path) — images of two versions, logs, monitoring data and pre-update dumps add up. ${MIN_DISK_GB}GB+ recommended (size S, docs/sizing.md)"
  else
    pass "Disk space for Docker data ($disk_path): ${avail_gb}GB free"
  fi
else
  warn "Could not determine free disk space for $disk_path"
fi

# ── Memory ───────────────────────────────────────────────────────────────────
echo
echo "Memory"
if [ -r /proc/meminfo ]; then
  mem_kb="$(awk '/MemTotal/ {print $2}' /proc/meminfo)"
  mem_gb=$(( (mem_kb + 524288) / 1048576 ))
  if [ "$mem_kb" -lt "$MIN_MEMORY_KB" ]; then
    warn "Only about ${mem_gb}GB total memory — 8GB+ recommended (size S, docs/sizing.md)"
  else
    pass "Memory: about ${mem_gb}GB total"
  fi
else
  warn "Could not determine total memory (not on Linux, or /proc/meminfo unavailable)"
fi

# ── DNS ──────────────────────────────────────────────────────────────────────
echo
echo "DNS"
check_dns() {
  local domain="$1" label="$2"
  [ -z "$domain" ] && return
  if command -v getent >/dev/null 2>&1 && getent hosts "$domain" >/dev/null 2>&1; then
    pass "$label ($domain) resolves"
  elif command -v host >/dev/null 2>&1 && host "$domain" >/dev/null 2>&1; then
    pass "$label ($domain) resolves"
  else
    warn "$label ($domain) does not resolve yet — fine if you haven't pointed DNS at this server yet"
  fi
}
if [ -n "$DOMAIN" ] || [ -n "$SUPER_ADMIN_DOMAIN" ] || [ -n "$INTEGRATIONS_DOMAIN" ]; then
  check_dns "$DOMAIN" "Main CRM domain"
  check_dns "$SUPER_ADMIN_DOMAIN" "Super admin domain"
  check_dns "$INTEGRATIONS_DOMAIN" "Integrations domain"
else
  echo "  (skipped — no domain known; pass --domain=... to check)"
fi

# ── Network exposure ─────────────────────────────────────────────────────────
echo
echo "Network exposure"
BIND_ADDRESS="$(env_value BIND_ADDRESS)"
BIND_ADDRESS="${BIND_ADDRESS:-127.0.0.1}"
case "$BIND_ADDRESS" in
  127.0.0.1) pass "App ports listen on 127.0.0.1 only — reachable just through your reverse proxy" ;;
  0.0.0.0|::) warn "BIND_ADDRESS=$BIND_ADDRESS publishes every app port to the internet, past ufw/firewalld — use 127.0.0.1, or this server's private IP for a reverse proxy on another machine" ;;
  *)
    # An address from another server (a saved .env) makes every container fail to start.
    if command -v ip >/dev/null 2>&1 && ! ip -o addr show 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | grep -qxF "$BIND_ADDRESS"; then
      fail "BIND_ADDRESS=$BIND_ADDRESS is not an address of this server — the containers can't start on it. Set BIND_ADDRESS in ${ENV_FILE} to 127.0.0.1, or to this server's private IP (ip -o addr)"
    else
      warn "App ports listen on $BIND_ADDRESS — Docker opens them past ufw/firewalld, so make sure only your reverse proxy can reach that address"
    fi
    ;;
esac

if grep -qs '^ENABLED=yes' /etc/ufw/ufw.conf; then
  pass "Host firewall (ufw) is enabled"
elif command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet firewalld 2>/dev/null; then
  pass "Host firewall (firewalld) is running"
else
  warn "No host firewall found (ufw or firewalld) — fine if your cloud provider's firewall allows only SSH, 80 and 443; otherwise see 'Firewall' in the setup guide"
fi

# ── WhatsApp ─────────────────────────────────────────────────────────────────
# The whatsapp service always runs.
echo
echo "WhatsApp"
if command -v curl >/dev/null 2>&1 && [ "$(http_status https://web.whatsapp.com/)" != "000" ]; then
  pass "WhatsApp is reachable (web.whatsapp.com on 443)"
else
  warn "WhatsApp is not reachable (web.whatsapp.com on 443) — the whatsapp service needs outbound HTTPS to WhatsApp, directly or through WHATSAPP_PROXY_URL, to connect a number"
fi

# ── Database and Redis ───────────────────────────────────────────────────────
# Managed ones only: their address and port (flag > env file), and the TLS settings in an
# existing env file. The roles setup (postgres/apply-roles.sh) checks the login, the Postgres
# version and the extensions.
echo
echo "Database and Redis / Valkey"
DB_HOST_VALUE="${DB_HOST_VALUE:-$(env_value DB_HOST)}"
DB_PORT_VALUE="${DB_PORT_VALUE:-$(env_value DB_PORT)}"
DB_PORT_VALUE="${DB_PORT_VALUE:-5432}"
if [ -n "$DB_HOST_VALUE" ]; then
  if [ -n "$(env_value DB_HOST)" ]; then
    DB_CA_CERT_VALUE="$(env_value DB_CA_CERT)"
    if [ "$(env_value DB_SSLMODE)" != "verify-full" ]; then
      fail "DB_SSLMODE must be verify-full for a managed database (DB_HOST is set)"
    fi
    if [ -z "$(env_value DB_ADMIN_USER)" ]; then
      fail "DB_ADMIN_USER is empty — set it to your provider's admin user that created the database (DB_NAME)"
    fi
    if [ "$DB_CA_CERT_VALUE" = "system" ]; then
      pass "Database certificate is checked against the public CAs (DB_CA_CERT=system)"
    elif [[ "$DB_CA_CERT_VALUE" == certs/* ]] && [ -r "$DB_CA_CERT_VALUE" ]; then
      pass "Database CA certificate: $DB_CA_CERT_VALUE"
    else
      fail "DB_CA_CERT must be a readable file in certs/ (certs/<file>) or system, got '${DB_CA_CERT_VALUE}' — on a new server, copy the CA file from your saved files into ${SCRIPT_DIR}/certs/"
    fi
  fi
  if [[ "$DB_PORT_VALUE" =~ ^[0-9]+$ ]] && tcp_reachable "$DB_HOST_VALUE" "$DB_PORT_VALUE"; then
    pass "Database ${DB_HOST_VALUE}:${DB_PORT_VALUE} is reachable"
  else
    fail "Database ${DB_HOST_VALUE}:${DB_PORT_VALUE} is not reachable — check DB_HOST / DB_PORT and that your provider's firewall (trusted sources) allows this server"
  fi
else
  echo "  (database: the bundled container, or no .env yet)"
fi
REDIS_HOST_VALUE="${REDIS_HOST_VALUE:-$(env_value REDIS_HOST)}"
REDIS_PORT_VALUE="${REDIS_PORT_VALUE:-$(env_value REDIS_PORT)}"
REDIS_PORT_VALUE="${REDIS_PORT_VALUE:-6379}"
if [ -n "$REDIS_HOST_VALUE" ]; then
  if [ -n "$(env_value REDIS_HOST)" ]; then
    REDIS_CA_CERT_VALUE="$(env_value REDIS_CA_CERT)"
    if [ "$(env_value REDIS_TLS)" != "true" ]; then
      warn "REDIS_TLS isn't true — the connection to your Redis / Valkey isn't encrypted"
    fi
    if [ -n "$REDIS_CA_CERT_VALUE" ] && { [[ "$REDIS_CA_CERT_VALUE" != certs/* ]] || [ ! -r "$REDIS_CA_CERT_VALUE" ]; }; then
      fail "REDIS_CA_CERT must be a readable file in certs/ (certs/<file>), got '${REDIS_CA_CERT_VALUE}' — on a new server, copy the CA file from your saved files into ${SCRIPT_DIR}/certs/"
    fi
  fi
  if [[ "$REDIS_PORT_VALUE" =~ ^[0-9]+$ ]] && tcp_reachable "$REDIS_HOST_VALUE" "$REDIS_PORT_VALUE"; then
    pass "Redis / Valkey ${REDIS_HOST_VALUE}:${REDIS_PORT_VALUE} is reachable"
  else
    fail "Redis / Valkey ${REDIS_HOST_VALUE}:${REDIS_PORT_VALUE} is not reachable — check REDIS_HOST / REDIS_PORT and your provider's firewall"
  fi
else
  echo "  (Redis / Valkey: the bundled Valkey container, or no .env yet)"
fi

# ── File storage and email ───────────────────────────────────────────────────
echo
echo "File storage and email"
S3_ENDPOINT_VALUE="$(env_value S3_ENDPOINT)"
if [ -n "$S3_ENDPOINT_VALUE" ] && command -v curl >/dev/null 2>&1; then
  if [ "$(http_status "$S3_ENDPOINT_VALUE")" != "000" ]; then
    pass "S3 endpoint $S3_ENDPOINT_VALUE is reachable"
  else
    warn "S3 endpoint $S3_ENDPOINT_VALUE is not reachable — uploads and imports will fail"
  fi
else
  echo "  (S3: no S3_ENDPOINT in an existing .env yet)"
fi
case "$(env_value MAIL_PROVIDER)" in
  mailgun)
    mailgun_host="api.mailgun.net"
    [ "$(env_value MAILGUN_REGION)" = "eu" ] && mailgun_host="api.eu.mailgun.net"
    if command -v curl >/dev/null 2>&1 && [ "$(http_status "https://${mailgun_host}/")" != "000" ]; then
      pass "Mailgun ($mailgun_host) is reachable"
    else
      warn "Mailgun ($mailgun_host) is not reachable — no email will be sent"
    fi
    ;;
  smtp)
    SMTP_HOST_VALUE="$(env_value SMTP_HOST)"
    SMTP_PORT_VALUE="$(env_value SMTP_PORT)"
    if [[ "${SMTP_PORT_VALUE:-587}" =~ ^[0-9]+$ ]] && [ -n "$SMTP_HOST_VALUE" ] && tcp_reachable "$SMTP_HOST_VALUE" "${SMTP_PORT_VALUE:-587}"; then
      pass "SMTP ${SMTP_HOST_VALUE}:${SMTP_PORT_VALUE:-587} is reachable"
    else
      warn "SMTP ${SMTP_HOST_VALUE:-?}:${SMTP_PORT_VALUE:-587} is not reachable — no email will be sent (many clouds block outbound 25 and 587)"
    fi
    ;;
  *) echo "  (email: no MAIL_PROVIDER in an existing .env yet)" ;;
esac

# ── Previous install artifacts ──────────────────────────────────────────────
echo
echo "Previous install attempts"
if [ "$DOCKER_UP" = true ] && [ -f "$COMPOSE_FILE" ]; then
  existing="$(docker compose -f "$COMPOSE_FILE" ps -a --format '{{.Name}}' 2>/dev/null || true)"
  if [ -n "$existing" ]; then
    warn "Found containers from a previous attempt: $(echo "$existing" | tr '\n' ' ')— docker compose up -d will reuse/recreate these, fine for a legitimate retry, but worth knowing if this should be a fresh install"
  else
    pass "No leftover containers from a previous attempt"
  fi
else
  echo "  (skipped — Docker not reachable, or $COMPOSE_FILE not found here)"
fi

# ── Copies ───────────────────────────────────────────────────────────────────
# <ROLE>_COPIES (compose deploy.replicas) come from the env file only; no flags.
echo
echo "Copies"

copies_names=(API_COPIES CONNECTOR_COPIES WEBHOOKS_COPIES WORKER_COPIES IMPORT_COPIES WHATSAPP_COPIES)

# Prints the copies key $1 sets in the env file: 1 when it's unset or empty (compose's default), the raw value otherwise.
copies_raw() {
  local value
  value="$(env_value "$1")"
  echo "${value:-1}"
}

# Succeeds when $1 is a whole number from 1 to 20, written without a leading zero (update.sh and compose read it
# the same way: 08 is refused there).
copies_valid() {
  [[ "$1" =~ ^[1-9][0-9]?$ ]] && [ "$1" -le 20 ]
}

# Prints the copies key $1 asks for, or 1 when it isn't valid (that's reported under Copies).
copies_of() {
  local value
  value="$(copies_raw "$1")"
  if copies_valid "$value"; then echo "$((10#$value))"; else echo 1; fi
}

copies_bad=false
copies_summary=""
for name in "${copies_names[@]}"; do
  value="$(copies_raw "$name")"
  if copies_valid "$value"; then
    copies_summary+="${copies_summary:+, }${name}=$((10#$value))"
  else
    fail "$name=$value in $ENV_FILE is not a whole number from 1 to 20 (no leading zero) — set it to how many copies of the role should run (1 by default)"
    copies_bad=true
  fi
done
if [ "$copies_bad" = false ]; then
  pass "Copies per role: $copies_summary"
fi

# ── Ports ────────────────────────────────────────────────────────────────────
echo
echo "Ports"

port_names=(API_PORT CONNECTOR_PORT WEBHOOKS_PORT FRONTEND_PORT SUPERADMIN_PORT)
port_labels=("API" "Connector" "Webhooks" "Frontend" "Super admin")
if [ "$MONITORING" = yes ]; then
  port_names+=(GRAFANA_PORT); port_labels+=("Grafana")
fi
port_names+=(ADAPTER_VOISO_PORT ADAPTER_SMS_RETAIL_PORT ADAPTER_INTERCOM_PORT)
port_labels+=("Old voiso webhook" "Old sms-retail webhook" "Old intercom webhook")

# Prints the copies key port key $1 follows: one host port per copy. Empty: the role runs one copy, one port.
copies_key_of_port() {
  case "$1" in
    API_PORT) echo API_COPIES ;;
    CONNECTOR_PORT) echo CONNECTOR_COPIES ;;
    WEBHOOKS_PORT|ADAPTER_*) echo WEBHOOKS_COPIES ;;
  esac
}

# Sets $suggested to a range of $2 free ports for port key $1: it starts past the highest port any other port key
# uses and past the ranges suggested before it, so none of them meet. Empty when the range wouldn't fit below 65535.
suggested="" suggested_high=0
suggest_range() {
  local skip="$1" want="$2" other highest="$suggested_high" start last
  suggested=""
  for other in "${port_names[@]}"; do
    [ "$other" != "$skip" ] || continue
    if [[ "${!other}" =~ ^([0-9]{1,5})(-([0-9]{1,5}))?$ ]]; then
      last=$((10#${BASH_REMATCH[3]:-${BASH_REMATCH[1]}}))
      [ "$last" -le "$highest" ] || highest=$last
    fi
  done
  start=$((highest + 1))
  [ $((start + want - 1)) -le 65535 ] || return 0
  suggested_high=$((start + want - 1))
  if [ "$want" -eq 1 ]; then suggested="$start"; else suggested="${start}-${suggested_high}"; fi
}

# Validity, counts and overlaps — critical: these are deterministic config bugs,
# not time-sensitive external state, so they're worth failing hard on.
# port_from[i] / port_to[i]: the range of port_names[i], empty when it isn't one.
invalid_found=false
port_from=() port_to=()
for i in "${!port_names[@]}"; do
  name="${port_names[i]}"; value="${!name}"
  port_from[i]=""; port_to[i]=""
  if ! [[ "$value" =~ ^([0-9]{1,5})(-([0-9]{1,5}))?$ ]]; then
    fail "$name=$value is not a port number (8000) or a range (8100-8101)"
    invalid_found=true
    continue
  fi
  from="$((10#${BASH_REMATCH[1]}))"
  to="$((10#${BASH_REMATCH[3]:-${BASH_REMATCH[1]}}))"
  if [ "$from" -lt 1 ] || [ "$to" -gt 65535 ]; then
    fail "$name=$value is outside 1-65535 — pick ports in that range"
    invalid_found=true
    continue
  fi
  if [ "$from" -gt "$to" ]; then
    fail "$name=$value starts above its end — write the range low to high: $name=$to-$from"
    invalid_found=true
    continue
  fi
  port_from[i]="$from"; port_to[i]="$to"
  copies_key="$(copies_key_of_port "$name")"
  if [ -z "$copies_key" ]; then
    if [ "$from" -ne "$to" ]; then
      fail "$name=$value is a range, but the ${port_labels[i]} runs one copy and takes one port — set $name=$from"
      invalid_found=true
    fi
    continue
  fi
  copies="$(copies_of "$copies_key")"
  count=$((to - from + 1))
  if [ "$count" -lt "$copies" ]; then
    suggest_range "$name" "$copies"
    fail "$name=$value holds $count port(s), but $copies_key=$copies needs one per copy — set $name=${suggested:-<$copies free ports, like 8100-$((8100 + copies - 1))>} (ports no other key uses), or lower $copies_key"
    invalid_found=true
  elif [ "$count" -gt "$copies" ]; then
    # the range keeps its first ports, so the shorter one can't meet a port another key uses
    if [ "$copies" -eq 1 ]; then suggested="$from"; else suggested="$from-$((from + copies - 1))"; fi
    fail "$name=$value holds $count port(s), but $copies_key=$copies binds exactly $copies — set $name=$suggested, or raise $copies_key. A port of the range with no copy behind it stays free for any local user, and the proxy would send requests to it"
    invalid_found=true
  fi
done

conflict_found=false
for ((i = 0; i < ${#port_names[@]}; i++)); do
  [ -n "${port_from[i]}" ] || continue
  for ((j = i + 1; j < ${#port_names[@]}; j++)); do
    [ -n "${port_from[j]}" ] || continue
    if [ "${port_from[i]}" -le "${port_to[j]}" ] && [ "${port_from[j]}" -le "${port_to[i]}" ]; then
      name_i="${port_names[i]}"; name_j="${port_names[j]}"
      fail "${port_labels[i]} ($name_i=${!name_i}) and ${port_labels[j]} ($name_j=${!name_j}) share ports — every port must be different"
      conflict_found=true
    fi
  done
done
if [ "$invalid_found" = false ] && [ "$conflict_found" = false ]; then
  pass "No port conflicts among ${#port_names[@]} checked port settings"
fi

# Freeness, port by port — warning only: this is a point-in-time snapshot of the
# host, not a property of the configuration itself, so it can't be a hard blocker.
TIMEOUT_BIN=""
command -v timeout >/dev/null 2>&1 && TIMEOUT_BIN="timeout 1"
for i in "${!port_names[@]}"; do
  [ -n "${port_from[i]}" ] || continue
  label="${port_labels[i]}"
  for ((port = port_from[i]; port <= port_to[i]; port++)); do
    if $TIMEOUT_BIN bash -c "(exec 3<>/dev/tcp/127.0.0.1/$port) 2>/dev/null"; then
      warn "$label port $port appears to already be in use on this host"
    else
      pass "$label port $port is free"
    fi
  done
done

# ── Summary ──────────────────────────────────────────────────────────────────
echo
echo "==============================="
if [ ${#CRITICAL_FAILS[@]} -eq 0 ] && [ ${#WARNINGS[@]} -eq 0 ]; then
  echo "All checks passed. This server is ready."
elif [ ${#CRITICAL_FAILS[@]} -eq 0 ]; then
  echo "No critical issues. ${#WARNINGS[@]} warning(s) above — worth a look, but you can proceed."
else
  echo "${#CRITICAL_FAILS[@]} critical issue(s) — fix these before running install.sh:"
  for f in "${CRITICAL_FAILS[@]}"; do
    echo "  ❌ $f"
  done
  if [ ${#WARNINGS[@]} -gt 0 ]; then
    echo
    echo "${#WARNINGS[@]} warning(s) also found — see above."
  fi
fi
echo

[ ${#CRITICAL_FAILS[@]} -eq 0 ]
