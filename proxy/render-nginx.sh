#!/usr/bin/env bash
# Writes proxy/player-pulse.nginx.conf, the nginx config for the three hostnames, from .env.
# Usage: ./proxy/render-nginx.sh [--tenant-domain=<host>]... [--redirect-from=<host>]...
#                                [--env-file=<path>] [--output=<path>]
#        ./proxy/render-nginx.sh --help
#
# Run it from the install directory (or anywhere: paths are relative to the install directory).
# Reads only .env and proxy/nginx.conf.template, writes only the output file. Safe to re-run.
set -euo pipefail

usage() {
  cat <<'EOF'
Usage: ./proxy/render-nginx.sh [options]

Writes proxy/player-pulse.nginx.conf from .env and proxy/nginx.conf.template.

Hostnames come from .env: BASE_DOMAIN (CRM), INTEGRATIONS_DOMAIN (Connector API and
webhooks) and SUPER_ADMIN_DOMAIN (super admin panel and Grafana).

Options:
  --tenant-domain=<host>   serve a further tenant's domain from the CRM block (repeatable)
  --redirect-from=<host>   answer 301 from <host> to https://<BASE_DOMAIN>, for a tenant
                           moved onto the main domain (repeatable)
  --env-file=<path>        read this file instead of .env
  --output=<path>          write here instead of proxy/player-pulse.nginx.conf
  --help                   show this help
EOF
}

PROXY_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INSTALL_DIR="$(dirname "$PROXY_DIR")"
TEMPLATE="$PROXY_DIR/nginx.conf.template"
ENV_FILE="$INSTALL_DIR/.env"
OUTPUT="$PROXY_DIR/player-pulse.nginx.conf"
TENANT_DOMAINS=()
REDIRECT_FROM=()
ARGS="$*"

fail() {
  echo "Error: $1" >&2
  echo "Nothing was written." >&2
  [ -z "${2:-}" ] || echo "Next: $2" >&2
  exit 1
}

for arg in "$@"; do
  case "$arg" in
    --tenant-domain=*) TENANT_DOMAINS+=("${arg#*=}") ;;
    --redirect-from=*) REDIRECT_FROM+=("${arg#*=}") ;;
    --env-file=*) ENV_FILE="${arg#*=}" ;;
    --output=*) OUTPUT="${arg#*=}" ;;
    --help|-h) usage; exit 0 ;;
    *) fail "unknown option '$arg'." "./proxy/render-nginx.sh --help" ;;
  esac
done

[ -f "$ENV_FILE" ] || fail "$ENV_FILE not found." "run ./install.sh first, or pass --env-file=<path>"
[ -f "$TEMPLATE" ] || fail "$TEMPLATE not found." "restore it from the release archive"

# Same parsing as update.sh: last assignment wins, inline comments and quotes are stripped.
env_value() {
  grep "^$1=" "$ENV_FILE" | tail -n1 | cut -d= -f2- | sed -e 's/[[:space:]]#.*//' -e 's/[[:space:]]*$//' -e 's/^"\(.*\)"$/\1/' -e "s/^'\(.*\)'$/\1/" || true
}

valid_host() {
  [[ "$1" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]]
}

# A hostname from .env: required, and only letters, digits, dots and dashes.
host_from_env() {
  local key="$1" value
  value="$(env_value "$key")"
  [ -n "$value" ] || fail "$key is empty in $ENV_FILE; the nginx config needs that hostname." "set $key in .env, then rerun ./proxy/render-nginx.sh"
  valid_host "$value" || fail "$key='$value' in $ENV_FILE is not a hostname (letters, digits, dots, dashes; no scheme, port or path)." "fix $key in .env, then rerun ./proxy/render-nginx.sh"
  printf '%s' "$value"
}

# A host port from .env, with the compose file's default when unset.
port_from_env() {
  local key="$1" default="$2" value
  value="$(env_value "$key")"
  value="${value:-$default}"
  [[ "$value" =~ ^[0-9]+$ ]] && [ "$value" -ge 1 ] && [ "$value" -le 65535 ] || fail "$key='$value' in $ENV_FILE is not a port number." "fix $key in .env, then rerun ./proxy/render-nginx.sh"
  printf '%s' "$value"
}

# The host ports of a role with copies: KEY holds one port (8100) or a range (8100-8101) with exactly
# as many ports as COPIES_KEY (default 1). Prints every port of the range, space-separated: Docker
# publishes each copy on any free port of the range, so the upstream lists them all. A range wider than
# the copies would list a port nothing is bound to, free for any local user to take.
ports_from_env() {
  local key="$1" default="$2" copies_key="$3" value copies first last port ports=""
  value="$(env_value "$key")"
  value="${value:-$default}"
  copies="$(env_value "$copies_key")"
  copies="${copies:-1}"
  { [[ "$copies" =~ ^[1-9][0-9]?$ ]] && [ "$copies" -le 20 ]; } || fail "$copies_key='$copies' in $ENV_FILE is not a number of copies (a whole number from 1 to 20, no leading zero)." "fix $copies_key in .env, then rerun ./proxy/render-nginx.sh"
  if [[ "$value" =~ ^([0-9]+)-([0-9]+)$ ]]; then
    first=$((10#${BASH_REMATCH[1]}))
    last=$((10#${BASH_REMATCH[2]}))
  elif [[ "$value" =~ ^[0-9]+$ ]]; then
    first=$((10#$value))
    last=$first
  else
    fail "$key='$value' in $ENV_FILE is not a port or a port range (8100 or 8100-8101)." "fix $key in .env, then rerun ./proxy/render-nginx.sh"
  fi
  [ "$first" -ge 1 ] && [ "$last" -le 65535 ] && [ "$first" -le "$last" ] || fail "$key='$value' in $ENV_FILE is not a port range: ports go from 1 to 65535, the lower port first (8100-8101)." "fix $key in .env, then rerun ./proxy/render-nginx.sh"
  [ $((last - first + 1)) -eq "$copies" ] || fail "$key='$value' in $ENV_FILE has $((last - first + 1)) port(s) for $copies_key=$copies copies; each copy needs its own host port, and a port of the range with no copy behind it stays free for any local user." "give $key a range of exactly $copies port(s) (e.g. $first-$((first + copies - 1))), or change $copies_key, then rerun ./proxy/render-nginx.sh"
  for ((port = first; port <= last; port++)); do
    ports+="${ports:+ }$port"
  done
  printf '%s' "$ports"
}

# Writes the line once per port, with the placeholder replaced by that port.
expand_ports() {
  local line="$1" placeholder="$2" ports="$3" port out=""
  for port in $ports; do
    out+="${line//$placeholder/$port}"$'\n'
  done
  printf '%s' "$out"
}

crm_domain="$(host_from_env BASE_DOMAIN)"
integrations_domain="$(host_from_env INTEGRATIONS_DOMAIN)"
admin_domain="$(host_from_env SUPER_ADMIN_DOMAIN)"

for host in ${TENANT_DOMAINS[@]+"${TENANT_DOMAINS[@]}"} ${REDIRECT_FROM[@]+"${REDIRECT_FROM[@]}"}; do
  valid_host "$host" || fail "'$host' is not a hostname (letters, digits, dots, dashes)." "fix the --tenant-domain / --redirect-from value"
done

# nginx keeps only the first server block for a repeated hostname and just warns, so refuse it here.
seen=" "
for host in "$crm_domain" "$integrations_domain" "$admin_domain" ${TENANT_DOMAINS[@]+"${TENANT_DOMAINS[@]}"} ${REDIRECT_FROM[@]+"${REDIRECT_FROM[@]}"}; do
  lower="$(printf '%s' "$host" | tr '[:upper:]' '[:lower:]')"
  [[ "$seen" != *" $lower "* ]] || fail "'$host' is used twice among BASE_DOMAIN, INTEGRATIONS_DOMAIN, SUPER_ADMIN_DOMAIN, --tenant-domain and --redirect-from; nginx would serve only one of them." "give each a distinct hostname, then rerun ./proxy/render-nginx.sh"
  seen+="$lower "
done

api_ports="$(ports_from_env API_PORT 8000 API_COPIES)"
connector_ports="$(ports_from_env CONNECTOR_PORT 8001 CONNECTOR_COPIES)"
webhooks_ports="$(ports_from_env WEBHOOKS_PORT 8002 WEBHOOKS_COPIES)"
frontend_port="$(port_from_env FRONTEND_PORT 3000)"
superadmin_port="$(port_from_env SUPERADMIN_PORT 3001)"
grafana_port="$(port_from_env GRAFANA_PORT 3002)"

# The ports listen on BIND_ADDRESS. 127.0.0.1 (the default) means nginx runs on this server;
# any other address means nginx runs on another machine and reaches them there.
upstream_host="$(env_value BIND_ADDRESS)"
case "$upstream_host" in
  ""|0.0.0.0|::|"[::]") upstream_host="127.0.0.1" ;;
esac
if [[ "$upstream_host" == *:* && "$upstream_host" != \[* ]]; then
  upstream_host="[$upstream_host]"
fi
[[ "$upstream_host" =~ ^[][A-Za-z0-9.:-]+$ ]] || fail "BIND_ADDRESS='$upstream_host' in $ENV_FILE is not an address." "fix BIND_ADDRESS in .env, then rerun ./proxy/render-nginx.sh"

monitoring=false
if [[ ",$(env_value COMPOSE_PROFILES | tr -d '[:space:]')," == *",monitoring,"* ]]; then
  monitoring=true
fi

tenant_domains="${TENANT_DOMAINS[*]:-}"

rendered=""
in_monitoring=false
while IFS= read -r line || [ -n "$line" ]; do
  case "$line" in
    "#@monitoring-begin") in_monitoring=true; continue ;;
    "#@monitoring-end") in_monitoring=false; continue ;;
  esac
  if [ "$in_monitoring" = true ] && [ "$monitoring" = false ]; then
    continue
  fi
  line="${line//@CRM_DOMAIN@/$crm_domain}"
  line="${line// @TENANT_DOMAINS@/${tenant_domains:+ $tenant_domains}}"
  line="${line//@INTEGRATIONS_DOMAIN@/$integrations_domain}"
  line="${line//@ADMIN_DOMAIN@/$admin_domain}"
  line="${line//@UPSTREAM_HOST@/$upstream_host}"
  line="${line//@FRONTEND_PORT@/$frontend_port}"
  line="${line//@SUPERADMIN_PORT@/$superadmin_port}"
  line="${line//@GRAFANA_PORT@/$grafana_port}"
  # An upstream's server line, once per port of the role's range.
  case "$line" in
    *@API_PORT@*) rendered+="$(expand_ports "$line" @API_PORT@ "$api_ports")"$'\n' ;;
    *@CONNECTOR_PORT@*) rendered+="$(expand_ports "$line" @CONNECTOR_PORT@ "$connector_ports")"$'\n' ;;
    *@WEBHOOKS_PORT@*) rendered+="$(expand_ports "$line" @WEBHOOKS_PORT@ "$webhooks_ports")"$'\n' ;;
    *) rendered+="$line"$'\n' ;;
  esac
done < "$TEMPLATE"

if [[ "$rendered" =~ @[A-Z_]+@ ]]; then
  fail "the template has a placeholder this script doesn't fill: ${BASH_REMATCH[0]}." "restore proxy/nginx.conf.template from the release archive"
fi

for host in ${REDIRECT_FROM[@]+"${REDIRECT_FROM[@]}"}; do
  rendered+="
# ── Old tenant hostname, moved onto the main domain ─────────────────────────
server {
    listen 80;
    server_name $host;
    server_tokens off;
    return 301 https://$crm_domain\$request_uri;
}
"
done

tmp="$(mktemp "${OUTPUT}.XXXXXX")" || fail "can't create a file next to $OUTPUT." "check that you can write to $(dirname "$OUTPUT")"
trap 'rm -f "$tmp"' EXIT
printf '%s' "$rendered" > "$tmp"
chmod 0644 "$tmp"
mv -f "$tmp" "$OUTPUT"
trap - EXIT

all_hosts="$crm_domain $integrations_domain $admin_domain${tenant_domains:+ $tenant_domains}"
cat <<EOF
Wrote $OUTPUT
  CRM:          $crm_domain${tenant_domains:+ (+ $tenant_domains)}
  Integrations: $integrations_domain
  Admin:        $admin_domain$([ "$monitoring" = true ] && printf ' (with /grafana/)')
  Upstream:     $upstream_host

Next steps on the nginx host, one right after another (step 1 drops the HTTPS lines certbot added
on an earlier run, step 3 puts them back):
  Before step 1, keep the current config (skip it on a first install, when there is none yet):
     sudo cp -p /etc/nginx/conf.d/player-pulse.conf /etc/nginx/conf.d/player-pulse.conf.bak
  1. sudo cp $OUTPUT /etc/nginx/conf.d/player-pulse.conf
  2. sudo nginx -t && sudo systemctl reload nginx
  3. sudo certbot --nginx --redirect --keep-until-expiring$(for h in $all_hosts ${REDIRECT_FROM[@]+"${REDIRECT_FROM[@]}"}; do printf ' -d %s' "$h"; done)
If step 2 or 3 fails, HTTPS stays down until you put the old config back:
     sudo cp -p /etc/nginx/conf.d/player-pulse.conf.bak /etc/nginx/conf.d/player-pulse.conf && sudo nginx -t && sudo systemctl reload nginx
The admin hostname should be internal only: see the allow/deny lines in its server block.
Keep this command for the next run: hosts not passed again are dropped from the config.
  ./proxy/render-nginx.sh${ARGS:+ $ARGS}
EOF
