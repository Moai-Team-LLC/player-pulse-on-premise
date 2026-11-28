#!/usr/bin/env bash
# Applies postgres/roles.sql to this stack's database:
#   DB_HOST unset  the stack's postgres container, as the superuser through its socket
#   DB_HOST set    a managed database over TLS (sslmode=verify-full, CA file in DB_CA_CERT, or
#                  "system" for a provider whose certificate chains to a public CA), as
#                  DB_ADMIN_USER. Its password comes from PGPASSWORD when set, otherwise from
#                  a hidden prompt, and is never stored
# Role passwords from .env are sent as SCRAM-SHA-256 verifiers, so no plain password reaches
# a command line, the output or the server log. Safe to re-run.
#
# Usage, from the stack directory: ./postgres/apply-roles.sh <compose file>
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."

COMPOSE_FILE="${1:?usage: ./postgres/apply-roles.sh <compose file>}"

DB_USER_VALUE="$(grep '^DB_USER=' .env | tail -n1 | cut -d= -f2- | sed -e 's/[[:space:]]#.*//' -e 's/[[:space:]]*$//' -e 's/^"\(.*\)"$/\1/' -e "s/^'\(.*\)'$/\1/" || true)"
DB_NAME_VALUE="$(grep '^DB_NAME=' .env | tail -n1 | cut -d= -f2- | sed -e 's/[[:space:]]#.*//' -e 's/[[:space:]]*$//' -e 's/^"\(.*\)"$/\1/' -e "s/^'\(.*\)'$/\1/" || true)"
DB_HOST_VALUE="$(grep '^DB_HOST=' .env | tail -n1 | cut -d= -f2- | sed -e 's/[[:space:]]#.*//' -e 's/[[:space:]]*$//' -e 's/^"\(.*\)"$/\1/' -e "s/^'\(.*\)'$/\1/" || true)"
DB_PORT_VALUE="$(grep '^DB_PORT=' .env | tail -n1 | cut -d= -f2- | sed -e 's/[[:space:]]#.*//' -e 's/[[:space:]]*$//' -e 's/^"\(.*\)"$/\1/' -e "s/^'\(.*\)'$/\1/" || true)"
DB_CA_CERT_VALUE="$(grep '^DB_CA_CERT=' .env | tail -n1 | cut -d= -f2- | sed -e 's/[[:space:]]#.*//' -e 's/[[:space:]]*$//' -e 's/^"\(.*\)"$/\1/' -e "s/^'\(.*\)'$/\1/" || true)"
DB_ADMIN_USER_VALUE="$(grep '^DB_ADMIN_USER=' .env | tail -n1 | cut -d= -f2- | sed -e 's/[[:space:]]#.*//' -e 's/[[:space:]]*$//' -e 's/^"\(.*\)"$/\1/' -e "s/^'\(.*\)'$/\1/" || true)"
DB_OWNER_PASSWORD="$(grep '^DB_OWNER_PASSWORD=' .env | tail -n1 | cut -d= -f2- | sed -e 's/[[:space:]]#.*//' -e 's/[[:space:]]*$//' -e 's/^"\(.*\)"$/\1/' -e "s/^'\(.*\)'$/\1/" || true)"
DB_APP_PASSWORD="$(grep '^DB_APP_PASSWORD=' .env | tail -n1 | cut -d= -f2- | sed -e 's/[[:space:]]#.*//' -e 's/[[:space:]]*$//' -e 's/^"\(.*\)"$/\1/' -e "s/^'\(.*\)'$/\1/" || true)"
DB_WHATSAPP_PASSWORD="$(grep '^DB_WHATSAPP_PASSWORD=' .env | tail -n1 | cut -d= -f2- | sed -e 's/[[:space:]]#.*//' -e 's/[[:space:]]*$//' -e 's/^"\(.*\)"$/\1/' -e "s/^'\(.*\)'$/\1/" || true)"

missing=()
[ -z "$DB_NAME_VALUE" ] && missing+=(DB_NAME)
[ -z "$DB_OWNER_PASSWORD" ] && missing+=(DB_OWNER_PASSWORD)
[ -z "$DB_APP_PASSWORD" ] && missing+=(DB_APP_PASSWORD)
[ -z "$DB_WHATSAPP_PASSWORD" ] && missing+=(DB_WHATSAPP_PASSWORD)
if [ -n "$DB_HOST_VALUE" ]; then
  [ -z "$DB_PORT_VALUE" ] && missing+=(DB_PORT)
  [ -z "$DB_CA_CERT_VALUE" ] && missing+=(DB_CA_CERT)
  [ -z "$DB_ADMIN_USER_VALUE" ] && missing+=(DB_ADMIN_USER)
else
  [ -z "$DB_USER_VALUE" ] && missing+=(DB_USER)
fi
if [ ${#missing[@]} -gt 0 ]; then
  echo "Missing in .env: ${missing[*]}" >&2
  exit 1
fi

command -v python3 > /dev/null || { echo "python3 is needed to hash the role passwords" >&2; exit 1; }

# RFC 5802 / RFC 7677 verifier, the format Postgres stores: SCRAM-SHA-256$<iterations>:<salt>$<StoredKey>:<ServerKey>.
# The password comes in through the environment (PW), never argv. ASCII only, so SASLprep leaves it unchanged.
scram_verifier() {
  # shellcheck disable=SC2016
  PW="$1" python3 -I -c '
import base64, hashlib, hmac, os, sys
pw = os.environ["PW"]
if len(pw) < 16 or not pw.isascii() or not pw.isprintable():
    sys.exit("role passwords must be at least 16 printable ASCII characters")
salt = os.urandom(16)
iterations = 4096
salted = hashlib.pbkdf2_hmac("sha256", pw.encode(), salt, iterations)
client_key = hmac.new(salted, b"Client Key", "sha256").digest()
server_key = hmac.new(salted, b"Server Key", "sha256").digest()
b64 = lambda raw: base64.b64encode(raw).decode()
print(f"SCRAM-SHA-256${iterations}:{b64(salt)}${b64(hashlib.sha256(client_key).digest())}:{b64(server_key)}")
'
}

DB_OWNER_PASSWORD="$(scram_verifier "$DB_OWNER_PASSWORD")"
DB_APP_PASSWORD="$(scram_verifier "$DB_APP_PASSWORD")"
DB_WHATSAPP_PASSWORD="$(scram_verifier "$DB_WHATSAPP_PASSWORD")"
export DB_OWNER_PASSWORD DB_APP_PASSWORD DB_WHATSAPP_PASSWORD

if [ -n "$DB_HOST_VALUE" ]; then
  ca_mount=()
  sslrootcert="system"
  if [ "$DB_CA_CERT_VALUE" != "system" ]; then
    [ -r "$DB_CA_CERT_VALUE" ] || { echo "CA certificate not readable: $DB_CA_CERT_VALUE" >&2; exit 1; }
    ca_path="$DB_CA_CERT_VALUE"
    [[ "$ca_path" == /* ]] || ca_path="$PWD/$ca_path"
    ca_mount=(-v "$ca_path:/ca.crt:ro")
    sslrootcert="/ca.crt"
  fi
  if [ -z "${PGPASSWORD:-}" ]; then
    [ -t 0 ] || { echo "No terminal to ask for the ${DB_ADMIN_USER_VALUE} password: run on a terminal, or set PGPASSWORD" >&2; exit 1; }
    read -rs -p "${DB_ADMIN_USER_VALUE} password: " PGPASSWORD
    echo
  fi
  export PGPASSWORD
  docker run --rm -i \
    -e PGPASSWORD -e DB_OWNER_PASSWORD -e DB_APP_PASSWORD -e DB_WHATSAPP_PASSWORD \
    ${ca_mount[@]+"${ca_mount[@]}"} \
    postgres:18-alpine \
    psql -X -q "host=$DB_HOST_VALUE port=$DB_PORT_VALUE user=$DB_ADMIN_USER_VALUE dbname=$DB_NAME_VALUE sslmode=verify-full sslrootcert=$sslrootcert" \
    < postgres/roles.sql
else
  docker compose -f "$COMPOSE_FILE" exec -T \
    -e DB_OWNER_PASSWORD -e DB_APP_PASSWORD -e DB_WHATSAPP_PASSWORD \
    postgres psql -X -q -U "$DB_USER_VALUE" -d "$DB_NAME_VALUE" < postgres/roles.sql
fi

echo "Roles applied to ${DB_NAME_VALUE}."
