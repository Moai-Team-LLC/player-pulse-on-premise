#!/bin/sh
# Nightly dump of the bundled database (D-66), run by the compose service `backup` (postgres image, busybox sh).
# Once a day at BACKUP_TIME_UTC it writes pg_dump -Fc into the backup_spool volume (/tmp) as
# pp-<UTC time>.dump.partial and renames it to pp-<UTC time>.dump only when pg_dump exits 0; the backup_upload
# service sends the finished file to S3 (backup/upload.sh). pg_dump connects as DB_USER through the postgres socket
# (pg_hba: local trust), so no password reaches this container. BACKUP_NIGHTLY other than true: idle.
# Logs one JSON line per event on stdout; never the dump's contents nor any .env value but BACKUP_TIME_UTC.
set -eu

SPOOL=/tmp
SOCKET_DIR=/var/run/postgresql

# log LEVEL MESSAGE: one JSON line, the shape the app's own logs have
log() {
  msg="$(printf '%s' "$2" | sed 's/\\/\\\\/g; s/"/\\"/g')"
  printf '{"time":"%s","level":"%s","service":"backup","msg":"%s"}\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$1" "$msg"
}

sleep_forever() {
  while :; do sleep 86400; done
}

# seconds from now until the next $1 (HH:MM, UTC): today's, or tomorrow's when it has passed
seconds_until() {
  now="$(date -u +%s)"
  at="$(date -u -d "$(date -u +%Y-%m-%d) $1" +%s)"
  if [ "$at" -le "$now" ]; then
    at=$(( at + 86400 ))
  fi
  echo $(( at - now ))
}

# KB free in the spool
spool_free_kb() {
  df -Pk "$SPOOL" | awk 'NR == 2 { print $4 }'
}

dump_once() {
  for f in "$SPOOL"/pp-*.dump; do
    [ -e "$f" ] || continue
    log WARN "the dump $(basename "$f") was never uploaded (see the backup_upload log); deleted, so the spool holds one dump at most"
    rm -f "$f"
  done

  # the same measure as update.sh's restore point: a -Fc dump is usually much smaller than the database
  db_bytes="$(psql -X -h "$SOCKET_DIR" -U "$DB_USER" -d "$DB_NAME" -tAc 'select pg_database_size(current_database())')" || {
    log ERROR "skipped: the database size can't be read (psql error above); next try at ${BACKUP_TIME_UTC} UTC"
    return 0
  }
  free_kb="$(spool_free_kb)"
  case "$db_bytes" in '' | *[!0-9]*) db_bytes=x ;; esac
  case "$free_kb" in '' | *[!0-9]*) free_kb=x ;; esac
  if [ "$db_bytes" = x ] || [ "$free_kb" = x ]; then
    log ERROR "skipped: the database size or the free disk space can't be read; next try at ${BACKUP_TIME_UTC} UTC"
    return 0
  fi
  if [ $(( free_kb * 1024 )) -lt "$db_bytes" ]; then
    log ERROR "skipped: $(( free_kb * 1024 )) bytes free, about ${db_bytes} needed (the database size); free disk space on the server, next try at ${BACKUP_TIME_UTC} UTC"
    return 0
  fi

  name="pp-$(date -u +%Y%m%dT%H%M%SZ).dump"
  t0="$(date -u +%s)"
  rc=0
  pg_dump -Fc -h "$SOCKET_DIR" -U "$DB_USER" -f "${SPOOL}/${name}.partial" "$DB_NAME" || rc=$?
  t1="$(date -u +%s)"
  if [ "$rc" -ne 0 ]; then
    rm -f "${SPOOL}/${name}.partial"
    log ERROR "pg_dump failed (exit ${rc}, above); no dump tonight, next try at ${BACKUP_TIME_UTC} UTC"
    return 0
  fi
  mv "${SPOOL}/${name}.partial" "${SPOOL}/${name}"
  size="$(wc -c < "${SPOOL}/${name}" | tr -d ' ')"
  log INFO "dump ${name} written: ${size} bytes in $(( t1 - t0 )) s"
}

# a dump cut by a stop or a crash
rm -f "$SPOOL"/*.partial

BACKUP_NIGHTLY="${BACKUP_NIGHTLY:-true}"
BACKUP_TIME_UTC="${BACKUP_TIME_UTC:-03:00}"

if [ "$BACKUP_NIGHTLY" != "true" ]; then
  log INFO "nightly backup is off (BACKUP_NIGHTLY=false)"
  sleep_forever
fi

case "$BACKUP_TIME_UTC" in
  [01][0-9]:[0-5][0-9] | 2[0-3]:[0-5][0-9]) ;;
  *)
    log ERROR "BACKUP_TIME_UTC=${BACKUP_TIME_UTC} in .env is not a time HH:MM (UTC, 00:00 to 23:59); fix it, then: docker compose -f docker-compose.on-premise.yml up -d backup"
    exit 1
    ;;
esac

log INFO "nightly backup is on: a dump every day at ${BACKUP_TIME_UTC} UTC"
while :; do
  sleep "$(seconds_until "$BACKUP_TIME_UTC")"
  dump_once
done
