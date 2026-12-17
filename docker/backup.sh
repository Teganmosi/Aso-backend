#!/bin/sh
# Aso backups: database + uploaded photos, encrypted and de-duplicated with restic.
#
#   aso-backup loop      nightly at 02:00 Lagos time (the container's default)
#   aso-backup run       back up now
#   aso-backup verify    restore the newest backup into a throwaway Postgres in this
#                        container and count rows. Never touches the live database.
#   aso-backup list      show the backups that exist
#   aso-backup fetch     decrypt the newest backup (or: fetch <id>) into /backups/restored
#
# Copies go to the aso_backups volume, and also off the server when
# BACKUP_OFFSITE_REPOSITORY is set. BACKUP_PASSWORD encrypts every copy: without it
# no backup can be opened, so it must also be kept somewhere other than the server.
#
# Every delete below uses a literal path on purpose, never a variable.
set -u
umask 077

export TZ=WAT-1
export RESTIC_PASSWORD="${BACKUP_PASSWORD:-}"
export AWS_ACCESS_KEY_ID="${BACKUP_OFFSITE_KEY_ID:-}"
export AWS_SECRET_ACCESS_KEY="${BACKUP_OFFSITE_KEY_SECRET:-}"
export RESTIC_CACHE_DIR=/backups/cache
export PGHOST="${DB_HOST:-aso_postgres}" PGPORT="${DB_PORT:-5432}" PGDATABASE="${DB_NAME:-aso_db}"
export PGUSER="${DB_USER:-aso_admin}" PGPASSWORD="${DB_PASSWORD:-}" PGCONNECT_TIMEOUT=15

LOCAL=/backups/restic
OFFSITE="${BACKUP_OFFSITE_REPOSITORY:-}"
DUMP=/backups/work/aso_db.dump
OK_FILE=/backups/last_success
MEDIA=/media_data

log() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*"; }
fail() { log "ERROR: $*"; echo "$*" > /tmp/backup_error; return 1; }

# send_mail <subject> <body>. A mail problem never fails a backup.
send_mail() {
  if [ -z "${EMAIL_HOST:-}" ] || [ -z "${BACKUP_ALERT_EMAIL:-}" ]; then
    log "Email not configured; not sent: $1"; return 0
  fi
  from_addr=$(printf '%s' "${DEFAULT_FROM_EMAIL:-}" | sed -E 's/.*<([^>]+)>.*/\1/')
  {
    printf 'From: %s\r\nTo: %s\r\nSubject: %s\r\nDate: %s\r\n' \
      "${DEFAULT_FROM_EMAIL:-$from_addr}" "$BACKUP_ALERT_EMAIL" "$1" "$(date -R)"
    printf 'Content-Type: text/plain; charset=utf-8\r\n\r\n%s\r\n' "$2"
  } > /tmp/mail.txt
  tls=""; [ "${EMAIL_USE_TLS:-True}" = "True" ] && tls="--ssl-reqd"
  # Credentials go through stdin so they never show in the process list.
  auth=""
  [ -n "${EMAIL_HOST_USER:-}" ] && auth="user = \"${EMAIL_HOST_USER}:${EMAIL_HOST_PASSWORD:-}\""
  # shellcheck disable=SC2086
  if printf '%s\n' "$auth" | curl -sS -m 60 $tls -K - --url "smtp://${EMAIL_HOST}:${EMAIL_PORT:-587}" \
      --mail-from "$from_addr" --mail-rcpt "$BACKUP_ALERT_EMAIL" -T /tmp/mail.txt; then
    log "Email sent: $1"
  else
    log "Email failed: $1"
  fi
}

require_password() {
  [ -n "$RESTIC_PASSWORD" ] || fail "BACKUP_PASSWORD is not set, so nothing is being backed up."
}

# Create the repository only when it truly does not exist (exit code 10). A wrong
# password or a network problem must never lead to a fresh, empty repository.
ensure_repo() {
  restic -r "$1" cat config >/dev/null 2>/tmp/repo_err; rc=$?
  case $rc in
    0) return 0 ;;
    10) log "Creating backup repository: $2"
        restic -r "$1" init >/dev/null || fail "Could not create the $2 repository." ;;
    *) fail "Could not open the $2 repository: $(grep -m 1 Fatal /tmp/repo_err || tail -n 1 /tmp/repo_err)" ;;
  esac
}

save_to() {
  ensure_repo "$1" "$2" || return 1
  restic -r "$1" unlock >/dev/null 2>&1
  restic -r "$1" backup --quiet --host aso --tag nightly "$DUMP" "$MEDIA" \
    || { fail "Saving to the $2 repository failed."; return 1; }
  restic -r "$1" forget --quiet --host aso --group-by host \
    --keep-daily 7 --keep-weekly 4 --keep-monthly 3 --prune \
    || log "WARNING: could not tidy old $2 backups."
  log "Saved: $2"
}

run_backup() {
  require_password || return 1
  mkdir -p /backups/work
  log "Backup started"
  [ -d "$MEDIA" ] || { fail "The photos folder is not mounted."; return 1; }
  pg_dump -Fc -Z 0 --no-owner --no-acl -f "$DUMP" 2>/tmp/dump_err \
    || { fail "Database dump failed: $(tail -n 1 /tmp/dump_err)"; return 1; }
  tables=$(pg_restore --list "$DUMP" | grep -c 'TABLE DATA')
  [ "$tables" -ge 10 ] || { fail "The database dump holds only $tables tables, so it was not trusted."; return 1; }

  result=0
  save_to "$LOCAL" "on-server" || result=1
  if [ -n "$OFFSITE" ]; then save_to "$OFFSITE" "off-site" || result=1; fi
  SUMMARY="Database: $tables tables, $(du -h "$DUMP" | cut -f1). Photos: $(find "$MEDIA" -type f | wc -l) files, $(du -sh "$MEDIA" | cut -f1)."
  if [ -n "$OFFSITE" ]; then SUMMARY="$SUMMARY Off-site copy: yes."
  else SUMMARY="$SUMMARY Off-site copy: NO. If the server is lost, these backups are lost with it."; fi
  rm -f /backups/work/aso_db.dump   # the unencrypted copy
  [ $result -eq 0 ] || return 1
  date +%s > "$OK_FILE"
  log "Backup finished. $SUMMARY"
}

source_repo() { if [ -n "$OFFSITE" ]; then echo "$OFFSITE"; else echo "$LOCAL"; fi; }

# Runs a command as the postgres user without the live database's connection settings.
as_postgres() { su postgres -c "unset PGHOST PGPORT PGDATABASE PGUSER PGPASSWORD; cd /tmp/verify; $1"; }

# Prove the newest backup opens and loads, using a temporary Postgres with no network port.
verify_backup() {
  require_password || return 1
  rm -rf /tmp/verify
  mkdir -p /tmp/verify/files /tmp/verify/sock
  log "Restore test started"
  restic -r "$(source_repo)" restore latest --host aso --target /tmp/verify/files --quiet \
    || { fail "Restore test: the newest backup could not be opened."; rm -rf /tmp/verify; return 1; }
  chown -R postgres /tmp/verify
  as_postgres "initdb -D pg -U postgres --auth=trust >/dev/null &&
    pg_ctl -D pg -s -w -l pg.log -o \"-c listen_addresses='' -c unix_socket_directories=/tmp/verify/sock -c shared_buffers=32MB\" start &&
    createdb -h /tmp/verify/sock -U postgres check_db &&
    pg_restore -h /tmp/verify/sock -U postgres -d check_db --no-owner --no-acl --exit-on-error files$DUMP"
  rc=$?
  applied=0
  if [ $rc -eq 0 ]; then
    query="psql -h /tmp/verify/sock -U postgres -d check_db -Atc"
    applied=$(as_postgres "$query 'select count(*) from django_migrations'")
    n=$(as_postgres "$query \"select count(*) from information_schema.tables where table_schema='public'\"")
    photos=$(find "/tmp/verify/files$MEDIA" -type f | wc -l)
    VERIFIED="Restore test passed: $n tables and $photos photo files were restored from the newest backup."
  fi
  as_postgres "pg_ctl -D pg -s -m immediate stop" 2>/dev/null
  rm -rf /tmp/verify
  if [ $rc -ne 0 ] || [ "${applied:-0}" -lt 1 ]; then
    fail "Restore test failed: the newest backup did not load."; return 1
  fi
  log "$VERIFIED"
}

fetch_backup() {
  require_password || return 1
  rm -rf /backups/restored
  mkdir -p /backups/restored
  restic -r "$(source_repo)" restore "$1" --host aso --target /backups/restored || return 1
  log "Database file: /backups/restored$DUMP"
  log "Photos:        /backups/restored$MEDIA"
  log "These are not encrypted. Delete /backups/restored when you are finished."
}

seconds_until_2am() {
  now=$(( $(date +%s) + 3600 ))          # Lagos is UTC+1 all year
  left=$(( 7200 - now % 86400 ))
  [ $left -le 0 ] && left=$(( left + 86400 ))
  echo $left
}

nap() { sleep "$1" & wait $!; }

loop() {
  trap 'exit 0' TERM INT
  last=$(cat "$OK_FILE" 2>/dev/null || echo 0)
  # After a restart, wait for the schedule if a backup was made in the last 20 hours.
  if [ $(( $(date +%s) - last )) -lt 72000 ]; then
    log "A recent backup exists; the next one is at 02:00."
    nap "$(seconds_until_2am)"
  fi
  while true; do
    last=$(cat "$OK_FILE" 2>/dev/null || echo 0)
    if run_backup; then
      # Prove it works on the first ever backup, then every Sunday.
      if [ "$last" = 0 ] || [ "$(date +%u)" = 7 ]; then
        if verify_backup; then
          send_mail "Aso backups are working" "$SUMMARY

$VERIFIED"
        else
          send_mail "ACTION NEEDED: Aso backup restore test failed" "$(cat /tmp/backup_error)"
        fi
      fi
      nap "$(seconds_until_2am)"
    else
      when="none yet"; [ "$last" = 0 ] || when=$(date -d "@$last")
      send_mail "ACTION NEEDED: Aso backup failed" "$(cat /tmp/backup_error)

It will try again in 6 hours. Last good backup: $when."
      nap 21600
    fi
  done
}

case "${1:-loop}" in
  loop) loop ;;
  run) run_backup ;;
  verify) verify_backup ;;
  fetch) fetch_backup "${2:-latest}" ;;
  list)
    require_password || exit 1
    restic -r "$LOCAL" snapshots --compact
    [ -z "$OFFSITE" ] || restic -r "$OFFSITE" snapshots --compact ;;
  *) echo "Usage: aso-backup loop|run|verify|list|fetch [id]"; exit 2 ;;
esac
