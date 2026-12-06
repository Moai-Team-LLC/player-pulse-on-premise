#!/usr/bin/env bash
# dead-server: an install against an external Postgres with TLS (self-signed CA, verify-full), a tenant, the
# .env saved; then the whole project is destroyed (containers, volumes, networks, files; the DB and the S3
# bucket stay) and install.sh --existing-env=<saved> --env-copied sets it up again. Healthy, the tenant is
# there, no secret in .env changed (diff against the saved file, TRUSTED_PROXIES aside), the time is printed.
set -euo pipefail
# shellcheck source=tests/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib.sh"
scenario_begin dead-server

new_project dead-server
start_s3
bundle="$(bundle_path live)"
SAVED="${PP_TEST_WORK}/${P}-saved"
mkdir -p "$SAVED"
chmod 700 "$SAVED"
PROJECTS+=("${P}-saved") # removed with the scenario (cleanup_project of a name with no containers)

step "external Postgres with TLS on ${GW}:${EXT_PG_PORT}"
certs="${SAVED}/pki"
mkdir -p "$certs"
(
  cd "$certs"
  openssl req -x509 -newkey rsa:2048 -nodes -keyout ca.key -out ca.crt -days 2 -subj "/CN=pp-test CA"
  openssl req -newkey rsa:2048 -nodes -keyout server.key -out server.csr -subj "/CN=${GW}"
  printf 'subjectAltName=IP:%s,DNS:localhost\n' "$GW" >ext.cnf
  openssl x509 -req -in server.csr -CA ca.crt -CAkey ca.key -CAcreateserial -out server.crt -days 2 -extfile ext.cnf
) >"${SAVED}/openssl.log" 2>&1 || fail "openssl failed" "${SAVED}/openssl.log"
chmod 644 "${certs}/ca.crt" "${certs}/server.crt"
chmod 600 "${certs}/server.key"
pg_tag="$(awk '$1 == "postgres" { print $3 }' "${REPO_DIR}/third-party.lock")"
EXT_PG_CONTAINER="${P}-extpg"

# host network, but listening only on the bridge gateway the stack uses and on loopback (pg_isready, psql)
POSTGRES_PASSWORD="$EXT_PG_PASSWORD" docker run -d --name "$EXT_PG_CONTAINER" --label "pp-test.project=${P}" --network host \
  -e POSTGRES_PASSWORD -e POSTGRES_DB=player_pulse -v "${certs}:/certs:ro" --entrypoint sh \
  "${IMAGE_PREFIX}/third-party/postgres:${pg_tag}" -c \
  'cp /certs/server.crt /certs/server.key /tmp/ && chown postgres /tmp/server.crt /tmp/server.key && chmod 600 /tmp/server.key && exec docker-entrypoint.sh postgres -p '"${EXT_PG_PORT}"' -c listen_addresses='"${GW}"',127.0.0.1 -c ssl=on -c ssl_cert_file=/tmp/server.crt -c ssl_key_file=/tmp/server.key' \
  >/dev/null
ready=false
for _ in $(seq 1 60); do
  if docker exec "$EXT_PG_CONTAINER" pg_isready -q -h 127.0.0.1 -p "$EXT_PG_PORT" >/dev/null 2>&1; then
    ready=true
    break
  fi
  sleep 2
done
[ "$ready" = true ] || { docker logs --tail 30 "$EXT_PG_CONTAINER" >&2; fail "the external Postgres didn't start"; }
say "ok  external Postgres is up"

step "install against it"
export PGPASSWORD="$EXT_PG_PASSWORD"
fresh_install live no --database=managed --db-host="$GW" --db-port="$EXT_PG_PORT" --db-name=player_pulse \
  --db-admin-user=postgres --db-ca-cert="${certs}/ca.crt"
check "healthy" wait_healthy "$P" 300
check_eq "DB_SSLMODE" "$(env_value DB_SSLMODE "${DIR}/.env")" "verify-full"
check "super admin login" sa_login "$DIR" "${DIR}/initial-admin-password"
check "create tenant pp-test-before" create_tenant pp-test-before
check_eq "the tenant is in the external DB" "$(tenant_count "$DIR" pp-test-before)" "1"
cp -p "${DIR}/.env" "${SAVED}/env"
cp -p "${DIR}/initial-admin-password" "${SAVED}/initial-admin-password"
ca_rel="$(env_value DB_CA_CERT "${DIR}/.env")"

step "the server dies: project containers, volumes, networks and files go"
for kind in container volume network; do
  case "$kind" in
    container) ids="$(docker ps -aq --filter "label=com.docker.compose.project=${P}")" ;;
    volume) ids="$(docker volume ls -q --filter "label=com.docker.compose.project=${P}")" ;;
    network) ids="$(docker network ls -q --filter "label=com.docker.compose.project=${P}")" ;;
  esac
  # shellcheck disable=SC2086
  [ -z "$ids" ] || case "$kind" in
    container) docker rm -f -v $ids >/dev/null ;;
    volume) docker volume rm -f $ids >/dev/null ;;
    network) docker network rm $ids >/dev/null ;;
  esac
done
rm -rf "$DIR"
check_eq "no container of the project left" "$(docker ps -aq --filter "label=com.docker.compose.project=${P}")" ""

step "a newer bundle that needs a stop migration is refused, the database untouched (W09)"
newer="$(bundle_path brokenstop)"
extract_bundle "$newer" "$DIR"
mkdir -p "${DIR}/certs"
cp "${certs}/ca.crt" "${DIR}/${ca_rel}"
chmod 644 "${DIR}/${ca_rel}"
log_newer="${PP_TEST_WORK}/${P}.dead-server-newer.log"
if run_logged "$log_newer" "${DIR}/install.sh" --existing-env="${SAVED}/env" --env-copied --non-interactive --offline="$newer"; then
  fail "install.sh --existing-env installed a bundle newer than the database" "$log_newer"
fi
check "the message says to install the old version first" grep -q 'Install the version the old server ran' "$log_newer"
check_eq "the database is untouched" "$(db_version "$DIR")" "${MIGRATION_TOP} f"
for kind in container network; do
  case "$kind" in
    container) ids="$(docker ps -aq --filter "label=com.docker.compose.project=${P}")" ;;
    network) ids="$(docker network ls -q --filter "label=com.docker.compose.project=${P}")" ;;
  esac
  # shellcheck disable=SC2086
  [ -z "$ids" ] || if [ "$kind" = container ]; then docker rm -f -v $ids >/dev/null; else docker network rm $ids >/dev/null; fi
done
rm -rf "$DIR"

step "install.sh --existing-env on the new server"
extract_bundle "$bundle" "$DIR"
mkdir -p "${DIR}/certs"
cp "${certs}/ca.crt" "${DIR}/${ca_rel}"
chmod 644 "${DIR}/${ca_rel}"
log="${PP_TEST_WORK}/${P}.dead-server.log"
run_logged "$log" "${DIR}/install.sh" --existing-env="${SAVED}/env" --env-copied --non-interactive --offline="$bundle" \
  || fail "install.sh --existing-env failed" "$log"
unset PGPASSWORD
check "healthy" wait_healthy "$P" 300
check_eq "the tenant made before is there" "$(tenant_count "$DIR" pp-test-before)" "1"
check "the elapsed time is printed" grep -qE '^Took [0-9]+m [0-9]+s\.$' "$log"
changed="$(diff <(grep -v '^TRUSTED_PROXIES=' "${SAVED}/env") <(grep -v '^TRUSTED_PROXIES=' "${DIR}/.env") | grep -E '^[<>]' | cut -c3- | cut -d= -f1 | sort -u | tr '\n' ' ' || true)"
check_eq "keys of .env changed against the saved copy (TRUSTED_PROXIES aside)" "$changed" ""
check "super admin login on the new server" sa_login "$DIR" "${SAVED}/initial-admin-password"

# An update on a managed database writes no dump: rotate_dumps found nothing and used to end the update with
# exit 1 (W02), after the new version was already running.
step "update.sh on the external Postgres (no dump, a PITR time)"
export PGPASSWORD="$EXT_PG_PASSWORD"
log="${PP_TEST_WORK}/${P}.managed-update.log"
run_update "$DIR" "$log" 1.8.1-next --offline "$(bundle_path next)" --yes || fail "update.sh on a managed database failed (exit code != 0)" "$log"
unset PGPASSWORD
check "the update ran to its end" grep -q 'Update to 1.8.1-next complete' "$log"
check "no dump was written" test -z "$(ls "${DIR}/backups" 2>/dev/null || true)"
pitr="$(log_field "$(last_update_log_line "$DIR")" restore)"
[[ "$pitr" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]+Z$ ]] || fail ".update_log: restore is '${pitr}', not a UTC time" "$log"
say "ok  the PITR time is in .update_log (${pitr})"
check "1.8.1-next healthy" wait_healthy "$P" 300
check_eq "api runs 1.8.1-next" "$(service_image "$P" api)" "${BACKEND_REPO}:1.8.1-next"

scenario_end
