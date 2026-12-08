#!/bin/sh
# Uploads the nightly dump to the install's S3 bucket (D-66), run by the compose service `backup_upload` (backend
# image, busybox sh). Every 60 s it looks for the newest finished dump the backup service left in the backup_spool
# volume (/tmp/pp-*.dump, never a .partial) and pipes it, followed by the end line PLAYER-PULSE-DUMP-END, into
# player-pulse backup upload, which stores it under backups/db/, deletes dumps older than 14 days and records the
# run in backup_runs. BACKUP_NIGHTLY other than true: idle.
# Logs one JSON line per event on stdout; the command's own report (stdout) and JSON logs (stderr) go to the
# container log as they are.
set -eu

SPOOL=/tmp
CHECK_EVERY=60
RETRY_AFTER=900

# log LEVEL MESSAGE: one JSON line, the shape the app's own logs have
log() {
  msg="$(printf '%s' "$2" | sed 's/\\/\\\\/g; s/"/\\"/g')"
  printf '{"time":"%s","level":"%s","service":"backup_upload","msg":"%s"}\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$1" "$msg"
}

if [ "${BACKUP_NIGHTLY:-true}" != "true" ]; then
  log INFO "nightly backup is off (BACKUP_NIGHTLY=false)"
  while :; do sleep 86400; done
fi

# a dump the command refused as a wrong call (exit 2 or another code): not sent again, only a newer one
given_up=""
while :; do
  newest=""
  for f in "$SPOOL"/pp-*.dump; do
    [ -e "$f" ] && newest="$f"
  done
  if [ -z "$newest" ] || [ "$newest" = "$given_up" ]; then
    sleep "$CHECK_EVERY"
    continue
  fi

  log INFO "uploading $(basename "$newest") ($(wc -c < "$newest" | tr -d ' ') bytes)"
  rc=0
  # the end line only after the whole file: && (not set -e, which an || list switches off) keeps a failed cat
  # from sending it, and the command stores nothing without it
  { cat "$newest" && printf 'PLAYER-PULSE-DUMP-END\n'; } | ./player-pulse backup upload || rc=$?
  case "$rc" in
    0)
      rm -f "$newest"
      log INFO "uploaded $(basename "$newest")"
      ;;
    3)
      rm -f "$newest"
      log WARN "uploaded $(basename "$newest") with warnings (above)"
      ;;
    1)
      log ERROR "upload of $(basename "$newest") failed (above), next try in 15 minutes"
      sleep "$RETRY_AFTER"
      ;;
    *)
      log ERROR "backup upload was called wrongly (exit ${rc}): send this log to support; $(basename "$newest") is kept and not sent again"
      given_up="$newest"
      ;;
  esac
done
