#!/usr/bin/env bash
# dead-server: an install against an external Postgres with TLS (self-signed CA, verify-full), a tenant, the
# .env saved; then the whole project is destroyed (containers, volumes, networks, files; the DB and the S3
# bucket stay) and install.sh --existing-env=<saved> --env-copied sets it up again. Healthy, the tenant is
# there, no secret in .env changed (diff against the saved file, TRUSTED_PROXIES aside), the time is printed.
# Then, on the same managed database, update.sh to a release that changes roles.sql and has a stop migration
# (PITR question and UTC target, no dump, roles as the admin user over TLS, migrate over verify-full, exit 0)
# and update.sh --rollback (migrate down). Audit W24.
# W2 (on-prem spec 10): the external-DB install has no backup service and BACKUP_NIGHTLY=false; ./restore.sh
# --pitr-time <now> runs on the rebuilt install (the flow only); a database updated by 1.8.1-live is refused by
# install.sh --existing-env with 1.8.0-test ("newer than"). Then a bundled-database server dies: install.sh
# --existing-env without --restore-dump is refused before any container, with the kept dump it comes back through
# restore.sh with the tenant and the old super admin.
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
# the nightly backup is for the bundled database only (D-77, spec 13 §3.7): no service, and the alert gate off
services="$(pp_compose "$DIR" config --services)"
check "config --services lists neither backup nor backup_upload" bash -c "! grep -qxE 'backup|backup_upload' <<<'${services}'"
check_eq "BACKUP_NIGHTLY in .env" "$(env_value BACKUP_NIGHTLY "${DIR}/.env")" "false"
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

# The external-database restore flow (on-prem spec 04): the provider's PITR is not run here, so the data stays as it
# is; restore.sh stops the roles, reads the schema, runs the after-restore checks, starts and verifies.
step "./restore.sh --pitr-time <now> on the external Postgres (the flow only)"
log="${PP_TEST_WORK}/${P}.restore-pitr.log"
(cd "$DIR" && ./restore.sh --pitr-time "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --yes --non-interactive </dev/null) >"$log" 2>&1 \
  || fail "restore.sh --pitr-time failed" "$log"
say "ok  restore.sh --pitr-time exited 0"
check "healthy after the restore" wait_healthy "$P" 300
check "player-pulse verify ran" grep -q '^player-pulse verify, version ' "$log"
check ".update_log: action=restore source=pitr result=ok" bash -c "tail -n1 '${DIR}/.update_log' | grep -qE 'action=restore source=pitr .*result=ok\$'"
check_eq "the tenant made before is still there" "$(tenant_count "$DIR" pp-test-before)" "1"

# The managed-database update path (audit W24): the same install, now updated to 1.8.1-managed, a healthy
# release whose roles.sql differs and whose one extra migration is its stop migration. Against a managed
# database update.sh has no dump to take: it asks for PITR or a snapshot, prints the recovery time, applies
# the roles as DB_ADMIN_USER over TLS, migrates and migrates down over verify-full.
step "update.sh against the external Postgres: a stopped update to 1.8.1-managed"
extra1=$((MIGRATION_TOP + 1))
log="${PP_TEST_WORK}/${P}.managed.log"
# the admin password reaches update.sh through the environment only (a non-interactive run needs it for the roles)
if ! PGPASSWORD="$EXT_PG_PASSWORD" run_update "$DIR" "$log" 1.8.1-managed --offline "$(bundle_path managed)" --yes; then
  fail "update.sh against the managed Postgres failed" "$log"
fi
say "ok  update.sh exited 0"
check "healthy after the update" wait_healthy "$P" 300
check "the PITR question was asked" grep -q 'point-in-time recovery (PITR) is on, or you took a snapshot' "$log"
check "the PITR target is printed in UTC" grep -qE '^ *#   [0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z \(UTC\)$' "$log"
check "the roles were applied (roles.sql changed)" grep -q 'Updating database roles' "$log"
check "the database was migrated" grep -q 'Database updated in' "$log"
check "the run ended with its closing line (a managed update has no dump to rotate)" grep -q 'Update to 1.8.1-managed complete' "$log"
check_eq "the admin password is not in the output" "$(grep -cFf <(printf '%s\n' "$EXT_PG_PASSWORD") "$log" || true)" "0"
check_eq "no restore point file: backups/ is empty or absent" "$(find "${DIR}/backups" -mindepth 1 2>/dev/null | wc -l | tr -d ' ')" "0"
line="$(last_update_log_line "$DIR")"
check_eq ".update_log: from" "$(log_field "$line" from)" "$TEST_VERSION"
check_eq ".update_log: to" "$(log_field "$line" to)" "1.8.1-managed"
check_eq ".update_log: mode" "$(log_field "$line" mode)" "stopped"
check_eq ".update_log: result" "$(log_field "$line" result)" "ok"
restore="$(log_field "$line" restore)"
[[ "$restore" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]] || fail ".update_log: restore is '${restore}', expected a UTC time"
say "ok  .update_log: restore is the UTC time ${restore}"
check "the PITR target in the output is that time" grep -qF "#   ${restore} (UTC)" "$log"
check_eq "migrate version = the extra migration, not dirty" "$(db_version "$DIR")" "${extra1} f"
check_eq ".bundle_version" "$(cat "${DIR}/.bundle_version")" "1.8.1-managed"
check_eq "the tenant made before is there" "$(tenant_count "$DIR" pp-test-before)" "1"
check_eq "DB_SSLMODE is still verify-full" "$(env_value DB_SSLMODE "${DIR}/.env")" "verify-full"

step "update.sh --rollback against the external Postgres"
log="${PP_TEST_WORK}/${P}.managed.rollback.log"
run_update "$DIR" "$log" --rollback --yes || fail "update.sh --rollback against the managed Postgres failed" "$log"
say "ok  update.sh --rollback --yes exited 0"
check "the output names the managed database" grep -q "starts against the database at DB_HOST=${GW}" "$log"
check "${TEST_VERSION} healthy again" wait_healthy "$P" 300
check_eq ".bundle_version" "$(cat "${DIR}/.bundle_version")" "$TEST_VERSION"
check_eq "migrate version = stop migration - 1, not dirty" "$(db_version "$DIR")" "$((extra1 - 1)) f"
check_eq "the tenant made before is still there" "$(tenant_count "$DIR" pp-test-before)" "1"
check_eq "api runs ${TEST_VERSION}" "$(service_image "$P" api)" "${BACKEND_REPO}:${TEST_VERSION}"
line="$(last_update_log_line "$DIR")"
check_eq ".update_log: action" "$(log_field "$line" action)" "rollback"
check_eq ".update_log: result" "$(log_field "$line" result)" "ok"
check "super admin login after the rollback" sa_login "$DIR" "${SAVED}/initial-admin-password"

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

# W43: a GitHub that accepts nothing (a firewall that drops packets) must not hang update.sh. A curl stand-in that
# fails and records its arguments shows the timeouts update.sh passes, and the failure says what to check.
step "update.sh --check and a download with GitHub unreachable (W43)"
shim="${SAVED}/curl-shim"
mkdir -p "$shim"
printf '#!/bin/sh\necho "$*" >> "%s/curl.args"\nexit 28\n' "$shim" >"${shim}/curl"
chmod +x "${shim}/curl"
log="${PP_TEST_WORK}/${P}.check-dead.log"
if (cd "$DIR" && PATH="${shim}:${PATH}" ./update.sh --check) >"$log" 2>&1; then
  fail "update.sh --check exited 0 with GitHub unreachable" "$log"
fi
check "--check passes --connect-timeout 15 and --max-time 15 to curl" grep -qE -- '--connect-timeout 15 --max-time 15' "${shim}/curl.args"
check "--check names the firewall or proxy and --offline" bash -c "grep -q 'firewall' '$log' && grep -q -- '--offline' '$log'"
: >"${shim}/curl.args"
log="${PP_TEST_WORK}/${P}.download-dead.log"
if (cd "$DIR" && PATH="${shim}:${PATH}" ./update.sh 1.8.9-unreachable --yes --non-interactive) >"$log" 2>&1; then
  fail "update.sh downloaded 1.8.9-unreachable with GitHub unreachable" "$log"
fi
check "the download passes a connect timeout and a stall limit" grep -qE -- '--connect-timeout 15 --speed-limit 1024 --speed-time 60' "${shim}/curl.args"
check "the failure names the firewall or proxy and --offline" bash -c "grep -q 'firewall' '$log' && grep -q -- '--offline' '$log'"
check "1.8.1-next still healthy" wait_healthy "$P" 60

# destroy_server: the project's containers, volumes and networks go, and its install directory; the harness's own
# containers (RustFS, the external Postgres: label pp-test.project) stay.
destroy_server() {
  local kind ids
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
}

# assert_no_app_container: no app role of project $P has a container (install.sh may have started the frontend
# and the cache before it stopped; no app role).
assert_no_app_container() {
  local role
  for role in "${APP_ROLES[@]}"; do
    [ -z "$(docker ps -aq --filter "label=com.docker.compose.project=${P}" --filter "label=com.docker.compose.service=${role}" --filter "label=com.docker.compose.oneoff=False")" ] \
      || fail "an ${role} container exists after the refused install"
  done
  say "ok  no app container"
}

step "a database ahead of the bundle: updated by 1.8.1-live, then install.sh --existing-env with ${TEST_VERSION}"
export PGPASSWORD="$EXT_PG_PASSWORD"
# 1.8.1-live sorts before 1.8.1-next (pre-release order), so update.sh refuses it from 1.8.1-next: back one step
# to ${TEST_VERSION} first (the last .update_log line is the update to 1.8.1-next)
log="${PP_TEST_WORK}/${P}.next.rollback.log"
run_update "$DIR" "$log" --rollback --yes || fail "update.sh --rollback from 1.8.1-next failed" "$log"
check_eq ".bundle_version after the rollback" "$(cat "${DIR}/.bundle_version")" "$TEST_VERSION"
log="${PP_TEST_WORK}/${P}.update-live.log"
run_update "$DIR" "$log" 1.8.1-live --offline "$(bundle_path nextlive)" --yes || fail "the update to 1.8.1-live failed" "$log"
check_eq "migrate version = extra1" "$(db_version "$DIR")" "$((MIGRATION_TOP + 1)) f"
cp -p "${DIR}/.env" "${SAVED}/env-live"
destroy_server
extract_bundle "$bundle" "$DIR"
mkdir -p "${DIR}/certs"
cp "${certs}/ca.crt" "${DIR}/${ca_rel}"
chmod 644 "${DIR}/${ca_rel}"
log="${PP_TEST_WORK}/${P}.dead-server-ahead.log"
rc=0
run_logged "$log" "${DIR}/install.sh" --existing-env="${SAVED}/env-live" --env-copied --non-interactive --offline="$bundle" || rc=$?
unset PGPASSWORD
[ "$rc" = 1 ] || fail "install.sh --existing-env of ${TEST_VERSION} on a newer database exited ${rc}, expected 1" "$log"
say "ok  install.sh exited 1"
check "the message says the database is newer than ${TEST_VERSION}" grep -q "This database is newer than ${TEST_VERSION}" "$log"
check_eq "the database is untouched" "$(db_version "$DIR")" "$((MIGRATION_TOP + 1)) f"
assert_no_app_container

# A bundled-database server dies (on-prem spec 07): its dump and its .env were kept off the server. The project goes
# first: the next install publishes the same host ports. Everything of the server goes, the dump and .env stay.
step "dead server on a bundled database: install, a tenant, a dump; the server dies"
cleanup_project "$P"
new_project dead-server-bundled
start_s3
fresh_install live no
check "healthy" wait_healthy "$P" 300
check "super admin login" sa_login "$DIR" "${DIR}/initial-admin-password"
check "create tenant pp-test-bundled" create_tenant pp-test-bundled
KEPT="${PP_TEST_WORK}/${P}-kept"
mkdir -p "$KEPT"
chmod 700 "$KEPT"
PROJECTS+=("${P}-kept")
pp_compose "$DIR" exec -T postgres pg_dump -Fc -U "$(env_value DB_USER "${DIR}/.env")" "$(env_value DB_NAME "${DIR}/.env")" \
  >"${KEPT}/kept.dump" 2>"${KEPT}/pg_dump.err" || fail "pg_dump failed" "${KEPT}/pg_dump.err"
check "the dump is not empty" test -s "${KEPT}/kept.dump"
cp -p "${DIR}/.env" "${KEPT}/env"
cp -p "${DIR}/initial-admin-password" "${KEPT}/initial-admin-password"
destroy_server
check_eq "no container of the project left" "$(docker ps -aq --filter "label=com.docker.compose.project=${P}")" ""

step "install.sh --existing-env without --restore-dump on a bundled database: refused, nothing started"
extract_bundle "$bundle" "$DIR"
log="${PP_TEST_WORK}/${P}.dead-server-nodump.log"
rc=0
run_logged "$log" "${DIR}/install.sh" --existing-env="${KEPT}/env" --env-copied --non-interactive --offline="$bundle" || rc=$?
[ "$rc" = 1 ] || fail "install.sh --existing-env of a bundled database without a dump exited ${rc}, expected 1" "$log"
say "ok  install.sh exited 1"
check "the message says the old install used the bundled database" grep -q 'has no DB_HOST: that install used the bundled database' "$log"
check "the message names --restore-dump" grep -q -- '--restore-dump' "$log"
check_eq "no container of the compose project" "$(docker ps -aq --filter "label=com.docker.compose.project=${P}")" ""
rm -rf "$DIR"

step "install.sh --existing-env --restore-dump on the new server"
extract_bundle "$bundle" "$DIR"
log="${PP_TEST_WORK}/${P}.dead-server-bundled.log"
t0="$SECONDS"
run_logged "$log" "${DIR}/install.sh" --existing-env="${KEPT}/env" --restore-dump="${KEPT}/kept.dump" --env-copied --non-interactive \
  --offline="$bundle" || fail "install.sh --existing-env --restore-dump failed" "$log"
say "the bundled dead-server install took $((SECONDS - t0)) s"
check "healthy" wait_healthy "$P" 300
check "the elapsed time is printed" grep -qE '^Took [0-9]+m [0-9]+s\.$' "$log"
check_eq "the tenant made before is there" "$(tenant_count "$DIR" pp-test-bundled)" "1"
check "no initial-admin-password (the old super admin stays)" test ! -e "${DIR}/initial-admin-password"
check "the old super admin logs in" sa_login "$DIR" "${KEPT}/initial-admin-password"
check_eq ".update_log: the restore line" "$(log_field "$(last_update_log_line "$DIR")" action) $(log_field "$(last_update_log_line "$DIR")" result)" "restore ok"

scenario_end
