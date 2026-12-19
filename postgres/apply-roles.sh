#!/usr/bin/env bash
# Applies postgres/roles.sql (the one next to this script) to this stack's database:
#   DB_HOST unset  the stack's postgres container, as the superuser through its socket
#   DB_HOST set    a managed database over TLS (sslmode=verify-full, CA file in DB_CA_CERT, or
#                  "system" for a provider whose certificate chains to a public CA), as
#                  DB_ADMIN_USER. Its password comes from PGPASSWORD when set, otherwise from
#                  a hidden prompt, and is never stored
# Role passwords from .env are sent as SCRAM-SHA-256 verifiers, so no plain password reaches
# a command line, the output or the server log. The verifiers come from the app image
# (player-pulse scram-verifier, run through the compose file's migrate service): pass the
# compose file whose image has that subcommand. Safe to re-run.
#
# Usage, from the install directory: ./postgres/apply-roles.sh <compose file>
# The install directory (where .env lives) is this script's parent directory, or PP_INSTALL_DIR
# when set (update.sh runs the staged copy of this script from .update/<version>/).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROLES_FILE="${SCRIPT_DIR}/roles.sql"
cd "${PP_INSTALL_DIR:-${SCRIPT_DIR}/..}"

COMPOSE_FILE="${1:?usage: ./postgres/apply-roles.sh <compose file>}"

if [ ! -f .env ]; then
  echo "No .env in $PWD. Nothing was changed in the database. Run this from the install directory." >&2
  exit 1
fi
if [ ! -f "$COMPOSE_FILE" ]; then
  echo "Compose file not found: ${COMPOSE_FILE}. Nothing was changed in the database." >&2
  exit 1
fi

# The value of KEY in .env, without an inline comment or surrounding quotes.
env_value() {
  grep "^$1=" .env | tail -n1 | cut -d= -f2- | sed -e 's/[[:space:]]#.*//' -e 's/[[:space:]]*$//' -e 's/^"\(.*\)"$/\1/' -e "s/^'\(.*\)'$/\1/" || true
}

# Every compose call reads this install's .env and project, also for a compose file in another
# directory (update.sh's staged file).
compose() {
  docker compose --project-directory . --env-file .env -f "$COMPOSE_FILE" "$@"
}

DB_USER_VALUE="$(env_value DB_USER)"
DB_NAME_VALUE="$(env_value DB_NAME)"
DB_HOST_VALUE="$(env_value DB_HOST)"
DB_PORT_VALUE="$(env_value DB_PORT)"
DB_CA_CERT_VALUE="$(env_value DB_CA_CERT)"
DB_ADMIN_USER_VALUE="$(env_value DB_ADMIN_USER)"
REGISTRY_VALUE="$(env_value REGISTRY)"
DB_OWNER_PASSWORD="$(env_value DB_OWNER_PASSWORD)"
DB_APP_PASSWORD="$(env_value DB_APP_PASSWORD)"
DB_WHATSAPP_PASSWORD="$(env_value DB_WHATSAPP_PASSWORD)"
DB_MONITOR_PASSWORD="$(env_value DB_MONITOR_PASSWORD)"

PASSWORD_KEYS=(DB_OWNER_PASSWORD DB_APP_PASSWORD DB_WHATSAPP_PASSWORD DB_MONITOR_PASSWORD)

missing=()
[ -z "$DB_NAME_VALUE" ] && missing+=(DB_NAME)
for key in "${PASSWORD_KEYS[@]}"; do
  [ -z "${!key}" ] && missing+=("$key")
done
if [ -n "$DB_HOST_VALUE" ]; then
  [ -z "$DB_PORT_VALUE" ] && missing+=(DB_PORT)
  [ -z "$DB_CA_CERT_VALUE" ] && missing+=(DB_CA_CERT)
  [ -z "$DB_ADMIN_USER_VALUE" ] && missing+=(DB_ADMIN_USER)
else
  [ -z "$DB_USER_VALUE" ] && missing+=(DB_USER)
fi
if [ ${#missing[@]} -gt 0 ]; then
  echo "Missing in .env: ${missing[*]}. Nothing was changed in the database." >&2
  exit 1
fi

# At least 16 printable ASCII characters (so SASLprep leaves the password unchanged).
password_ok() {
  local LC_ALL=C
  [ "${#1}" -ge 16 ] && [[ "$1" =~ ^[[:print:]]+$ ]]
}
for key in "${PASSWORD_KEYS[@]}"; do
  if ! password_ok "${!key}"; then
    echo "${key} in .env must be at least 16 printable ASCII characters. Nothing was changed in the database." >&2
    echo "Set it to a new value (openssl rand -hex 32), then run this again." >&2
    exit 1
  fi
done

# The verifier for the password on stdin, from the app image: stdin only, never argv. The output
# is captured, never printed; anything but one SCRAM-SHA-256 line stops the script.
# Its log (stderr) goes to a temp file, shown on failure; it never holds the password or the verifier.
scram_log="$(mktemp)"
trap 'rm -f "$scram_log"' EXIT
scram_verifier() {
  local verifier
  verifier="$(printf '%s' "$1" | compose run --rm -T --no-deps migrate ./player-pulse scram-verifier 2>"$scram_log")" || verifier=""
  if [[ "$verifier" != 'SCRAM-SHA-256$'* || "$verifier" == *$'\n'* ]]; then
    return 1
  fi
  printf '%s' "$verifier"
}

echo "Hashing the role passwords..."
for key in "${PASSWORD_KEYS[@]}"; do
  if ! verifier="$(scram_verifier "${!key}")"; then
    echo "Could not hash the password in ${key} with the migrate image of ${COMPOSE_FILE}; nothing was changed in the database." >&2
    if [ -s "$scram_log" ]; then
      echo "Its last messages:" >&2
      tail -n 5 "$scram_log" >&2
    fi
    echo "Check that the image is present (docker compose -f ${COMPOSE_FILE} pull migrate), then run this again." >&2
    exit 1
  fi
  printf -v "$key" '%s' "$verifier"
done
unset verifier
export DB_OWNER_PASSWORD DB_APP_PASSWORD DB_WHATSAPP_PASSWORD DB_MONITOR_PASSWORD

if [ -n "$DB_HOST_VALUE" ]; then
  # The bundled postgres image of this compose file, from the client's registry: one source for the tag.
  postgres_tag="$(sed -n 's#^[[:space:]]*image:.*/third-party/postgres:\([^[:space:]"]*\).*#\1#p' "$COMPOSE_FILE" | head -n1)"
  if [ -z "$postgres_tag" ]; then
    echo "No third-party/postgres image line in ${COMPOSE_FILE}. Nothing was changed in the database." >&2
    exit 1
  fi
  psql_image="${REGISTRY_VALUE:-ghcr.io/moai-team-llc}/third-party/postgres:${postgres_tag}"
  ca_mount=()
  sslrootcert="system"
  if [ "$DB_CA_CERT_VALUE" != "system" ]; then
    [ -r "$DB_CA_CERT_VALUE" ] || { echo "CA certificate not readable: ${DB_CA_CERT_VALUE}. Nothing was changed in the database." >&2; exit 1; }
    ca_path="$DB_CA_CERT_VALUE"
    [[ "$ca_path" == /* ]] || ca_path="$PWD/$ca_path"
    ca_mount=(-v "$ca_path:/ca.crt:ro")
    sslrootcert="/ca.crt"
  fi
  if [ -z "${PGPASSWORD:-}" ]; then
    [ -t 0 ] || { echo "No terminal to ask for the ${DB_ADMIN_USER_VALUE} password: run on a terminal, or set PGPASSWORD. Nothing was changed in the database." >&2; exit 1; }
    read -rs -p "${DB_ADMIN_USER_VALUE} password: " PGPASSWORD
    echo
  fi
  export PGPASSWORD
  docker run --rm -i \
    -e PGPASSWORD -e DB_OWNER_PASSWORD -e DB_APP_PASSWORD -e DB_WHATSAPP_PASSWORD -e DB_MONITOR_PASSWORD \
    ${ca_mount[@]+"${ca_mount[@]}"} \
    "$psql_image" \
    psql -X -q "host=$DB_HOST_VALUE port=$DB_PORT_VALUE user=$DB_ADMIN_USER_VALUE dbname=$DB_NAME_VALUE sslmode=verify-full sslrootcert=$sslrootcert" \
    < "$ROLES_FILE"
else
  compose exec -T \
    -e DB_OWNER_PASSWORD -e DB_APP_PASSWORD -e DB_WHATSAPP_PASSWORD -e DB_MONITOR_PASSWORD \
    postgres psql -X -q -U "$DB_USER_VALUE" -d "$DB_NAME_VALUE" < "$ROLES_FILE"
fi

echo "Roles applied to ${DB_NAME_VALUE}."
