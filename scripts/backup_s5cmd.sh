#!/bin/bash
# Pre-update full volume backup to R2 via s5cmd (credentialed multipart upload).
# Usage: backup_s5cmd.sh <presigned-put-url|unused, kept for arg parity with backup.sh> <r2-bucket> <r2-key>
# Requires AWS_ACCESS_KEY_ID / AWS_SECRET_ACCESS_KEY / R2_ENDPOINT in the environment.
# Output on success: BACKUP_FULL_OK|<timestamp>|<encryption_key>|<size>

set -e

# Safety net: if this script is killed/interrupted (deploy, crashed worker,
# dropped SSH session, etc.) after n8n was stopped but before it was started
# back up, restart it on exit instead of leaving the customer's instance down
# until someone notices. No-op if n8n was never stopped, or already restarted.
# Also removes the backup tarball on any exit path - the happy-path rm further
# down already does this, but an abnormal termination (the exact case this
# trap exists for) skips straight past it, orphaning a multi-GB file in /tmp
# that eventually fills the disk and takes n8n down with a SQLITE_IOERR.
N8N_DOWN=0
BACKUP_FILE=""
COMPACT_TMP=""
# Overridable only so the flow can be tested off a real server.
COMPOSE_DIR="${N8N_COMPOSE_DIR:-/opt/n8n}"
TRAP_LOG="$COMPOSE_DIR/backups/backup_trap.log"
# Time limit per step in seconds, so a stuck step can't keep n8n down forever.
STOP_LIMIT="${STOP_LIMIT:-120}"
START_LIMIT="${START_LIMIT:-120}"
COMPACT_LIMIT="${COMPACT_LIMIT:-480}"
SNAPSHOT_LIMIT="${SNAPSHOT_LIMIT:-1200}"
UPLOAD_LIMIT="${UPLOAD_LIMIT:-600}"
RETRY_DELAY="${RETRY_DELAY:-10}"

# retry <attempts> <seconds-per-attempt> <label> <command...>
retry() {
  local attempts=$1 limit=$2 label=$3 i
  shift 3
  for i in $(seq 1 "$attempts"); do
    timeout -k 10 "$limit" "$@" && return 0
    echo "$label: attempt $i/$attempts failed"
    [ "$i" -lt "$attempts" ] && sleep "$RETRY_DELAY"
  done
  return 1
}

n8n_running() {
  timeout 30 docker compose -f "$COMPOSE_FILE" ps --status running --services 2>/dev/null | grep -qx n8n
}

# Start n8n and make sure it is really running. Falls back to `up` (never
# pulling: that would silently upgrade n8n) if plain `start` doesn't work.
start_n8n() {
  local i
  for i in 1 2 3; do
    timeout -k 10 "$START_LIMIT" docker compose -f "$COMPOSE_FILE" start $N8N_SERVICES 2>&1 || true
    if n8n_running; then N8N_DOWN=0; return 0; fi
    echo "Start n8n: attempt $i/3 failed"
    sleep "$RETRY_DELAY"
  done
  timeout -k 10 "$START_LIMIT" docker compose -f "$COMPOSE_FILE" up -d --pull never $N8N_SERVICES 2>&1 || true
  if n8n_running; then N8N_DOWN=0; return 0; fi
  return 1
}

stop_n8n() {
  [ "$N8N_DOWN" = "1" ] && return 0
  echo "Stopping n8n for backup..."
  N8N_DOWN=1
  if ! retry 2 "$STOP_LIMIT" "Stop n8n" docker compose -f "$COMPOSE_FILE" stop $N8N_SERVICES 2>&1; then
    start_n8n
    echo "BACKUP_ERROR|could not stop n8n"
    exit 1
  fi
}

restore_n8n_on_exit() {
  # A dropped SSH session (the exact case this exists for) leaves stdout/stderr
  # as a broken pipe. Under `set -e`, writing to it would abort this handler
  # before it ever restarts n8n - so disable -e here and log to a local file
  # instead of the (possibly-dead) SSH stdout/stderr.
  set +e
  [ -n "$BACKUP_FILE" ] && rm -f "$BACKUP_FILE" 2>/dev/null
  [ -n "$COMPACT_TMP" ] && rm -f "$COMPACT_TMP" "$COMPACT_TMP"-* 2>/dev/null
  if [ "$N8N_DOWN" = "1" ]; then
    mkdir -p "$(dirname "$TRAP_LOG")" >/dev/null 2>&1
    echo "$(date -u +%FT%TZ) Script exiting while n8n was stopped - restarting as a safety net..." >> "$TRAP_LOG" 2>/dev/null
    start_n8n >> "$TRAP_LOG" 2>&1 || echo "$(date -u +%FT%TZ) n8n did NOT start - needs manual attention" >> "$TRAP_LOG"
    N8N_DOWN=0
  fi
}
# EXIT alone does not fire on an untrapped signal - bash applies the kernel's
# default disposition (immediate termination) and never reaches the trap. HUP
# in particular is exactly what a dropped SSH session delivers, so it must be
# trapped explicitly, not just EXIT.
trap restore_n8n_on_exit EXIT
trap 'restore_n8n_on_exit; exit 1' HUP TERM INT

# A stuck earlier run must not be joined by a second one.
mkdir -p "$COMPOSE_DIR/backups"
if command -v flock >/dev/null 2>&1; then
  exec 9>"$COMPOSE_DIR/backups/backup.lock"
  if ! flock -n 9; then
    echo "BACKUP_ERROR|another backup is still running"
    exit 1
  fi
fi

R2_BUCKET="$2"
R2_KEY="$3"
if [ -z "$R2_BUCKET" ] || [ -z "$R2_KEY" ]; then
  echo "BACKUP_ERROR|missing r2 bucket or key argument"
  exit 1
fi
if [ -z "$AWS_ACCESS_KEY_ID" ] || [ -z "$AWS_SECRET_ACCESS_KEY" ] || [ -z "$R2_ENDPOINT" ]; then
  echo "BACKUP_ERROR|missing R2 credentials or endpoint in environment"
  exit 1
fi
if ! command -v s5cmd >/dev/null 2>&1; then
  echo "s5cmd not found, installing..."
  S5CMD_VERSION="2.3.0"
  S5CMD_DEB="s5cmd_${S5CMD_VERSION}_linux_amd64.deb"
  S5CMD_SHA256="81d02a17a13797dc5949adb99734ad4217d005638a7827f36d435945527b2e69"
  TMP_DEB="/tmp/${S5CMD_DEB}"
  if ! curl -sL --max-time 120 --retry 2 -o "$TMP_DEB" \
      "https://github.com/peak/s5cmd/releases/download/v${S5CMD_VERSION}/${S5CMD_DEB}"; then
    echo "BACKUP_ERROR|failed to download s5cmd"
    exit 1
  fi
  if ! echo "${S5CMD_SHA256}  ${TMP_DEB}" | sha256sum -c - >/dev/null 2>&1; then
    rm -f "$TMP_DEB"
    echo "BACKUP_ERROR|s5cmd checksum verification failed"
    exit 1
  fi
  if ! dpkg -i "$TMP_DEB" >/dev/null 2>&1; then
    rm -f "$TMP_DEB"
    echo "BACKUP_ERROR|s5cmd install failed"
    exit 1
  fi
  rm -f "$TMP_DEB"
  echo "s5cmd installed"
fi

if [ -f "$COMPOSE_DIR/.queue_mode" ]; then
  COMPOSE_FILE="$COMPOSE_DIR/n8n-queue/docker-compose.yml"
  ENV_FILE="$COMPOSE_DIR/n8n-queue/.env"
  N8N_SERVICES="n8n n8n-worker"
else
  COMPOSE_FILE="$COMPOSE_DIR/docker-compose.yml"
  ENV_FILE="$COMPOSE_DIR/.env"
  N8N_SERVICES="n8n"
fi

TIMESTAMP=$(date +%Y-%m-%d_%H-%M-%S)
BACKUP_FILE="/tmp/n8n_update_backup_${TIMESTAMP}.tar.gz"
VOLUME_NAME="n8n_n8n_data"
VOLUME_PATH="${N8N_VOLUME_PATH:-/var/lib/docker/volumes/${VOLUME_NAME}/_data}"

# Read encryption key
ENCRYPTION_KEY=$(grep '^ENCRYPTION_KEY=' "$ENV_FILE" 2>/dev/null | cut -d= -f2- | tr -d '[:space:]')
if [ -z "$ENCRYPTION_KEY" ]; then
  echo "BACKUP_ERROR|could not read ENCRYPTION_KEY from $ENV_FILE"
  exit 1
fi

# Get current version BEFORE stopping
VERSION=$(timeout 60 docker compose -f "$COMPOSE_FILE" exec -T n8n n8n --version 2>/dev/null || echo "unknown")
echo "$VERSION" > "$COMPOSE_DIR/backups/last_update_version.txt"

# Compact (SQLite only, if worth it and it fits), then check the backup will fit
# - and only stop n8n when there is something to do. If a check itself fails,
# carry on with the backup as before.
SPACE_TOOL="$(dirname "$0")/compact_db.py"
DB_FILE="$VOLUME_PATH/database.sqlite"
if command -v python3 >/dev/null 2>&1; then
  DUMP_BYTES=0
  if [ -f "$COMPOSE_DIR/.queue_mode" ]; then
    # Queue mode uses PostgreSQL: nothing to compact, but the dump needs room.
    DUMP_BYTES=$(timeout 60 docker compose -f "$COMPOSE_FILE" exec -T postgres psql -U n8n -d n8n -tAc "select pg_database_size('n8n')" </dev/null 2>/dev/null | tr -d '[:space:]' || true)
    [[ "$DUMP_BYTES" =~ ^[0-9]+$ ]] || DUMP_BYTES=0
  elif [ -f "$DB_FILE" ]; then
    PLAN=$(timeout 60 python3 "$SPACE_TOOL" plan "$DB_FILE" 2>&1 || echo "PLAN|no|check failed")
    echo "$PLAN"
    case "$PLAN" in
      *"PLAN|yes|"*)
        stop_n8n
        COMPACT_TMP="$DB_FILE.compact"
        timeout -k 10 "$COMPACT_LIMIT" python3 "$SPACE_TOOL" compact "$DB_FILE" 2>&1 || echo "COMPACT|failed or timed out (original database kept)"
        rm -f "$COMPACT_TMP" "$COMPACT_TMP"-*
        ;;
    esac
  fi

  SPACE=$(timeout 120 python3 "$SPACE_TOOL" space "$DB_FILE" "$DUMP_BYTES" 2>&1 || echo "SPACE|unknown")
  echo "$SPACE"
  case "$SPACE" in
    *"SPACE|short|"*)
      if [ "$N8N_DOWN" = "1" ] && ! start_n8n; then
        echo "BACKUP_ERROR|n8n did not start - needs manual attention"
        exit 1
      fi
      # Exit 0 so this line reaches the control-plane intact; without
      # BACKUP_FULL_OK it still counts as a failed backup.
      echo "BACKUP_ERROR|NO_SPACE|${SPACE##*SPACE|short|}"
      exit 0
      ;;
  esac
fi

stop_n8n

# Embed version + encryption key into volume so rollback can restore both correctly
echo "$VERSION" > "$VOLUME_PATH/.backup_n8n_version" 2>/dev/null || true
echo "$ENCRYPTION_KEY" > "$VOLUME_PATH/.backup_encryption_key" 2>/dev/null || true

# Queue mode: dump PostgreSQL database into the volume before tarring
if [ -f "$COMPOSE_DIR/.queue_mode" ]; then
  echo "Dumping PostgreSQL database..."
  if ! timeout -k 10 600 docker compose -f "$COMPOSE_FILE" exec -T postgres pg_dump -U n8n -d n8n > "$VOLUME_PATH/.queue_pg_dump.sql" 2>/dev/null || ! grep -q "PostgreSQL database dump complete" "$VOLUME_PATH/.queue_pg_dump.sql"; then
    rm -f "$VOLUME_PATH/.queue_pg_dump.sql"
    echo "Starting n8n..."
    start_n8n
    echo "BACKUP_ERROR|pg_dump failed or produced a truncated dump"
    exit 1
  fi
fi

# No retry here: it would double the downtime. The control-plane tries again at
# the next hourly tick of the night window.
echo "Creating volume snapshot..."
# pigz uses every CPU core: same size as gzip, about 3x faster than the gzip
# inside an alpine container. n8n is down for as long as this takes.
GZIP_TOOL=$(command -v pigz || echo gzip)
SNAPSHOT_OK=1
timeout -k 10 "$SNAPSHOT_LIMIT" bash -c 'set -o pipefail; tar --numeric-owner -C "$1" -cf - . | "$2" > "$3"' \
  _ "$VOLUME_PATH" "$GZIP_TOOL" "$BACKUP_FILE" || SNAPSHOT_OK=0

echo "Starting n8n..."
if ! start_n8n; then
  echo "BACKUP_ERROR|n8n did not start after the snapshot - needs manual attention"
  exit 1
fi
if [ "$SNAPSHOT_OK" != "1" ]; then
  echo "BACKUP_ERROR|snapshot failed or timed out (n8n restarted)"
  exit 1
fi

FILESIZE=$(du -sh "$BACKUP_FILE" | cut -f1)
echo "Backup size: $FILESIZE"

echo "Uploading to R2 via s5cmd..."
if ! retry 3 "$UPLOAD_LIMIT" "Upload" s5cmd --endpoint-url "$R2_ENDPOINT" cp "$BACKUP_FILE" "s3://${R2_BUCKET}/${R2_KEY}"; then
  rm -f "$BACKUP_FILE"
  echo "BACKUP_ERROR|s5cmd upload failed"
  exit 1
fi

rm -f "$BACKUP_FILE"
echo "BACKUP_FULL_OK|${TIMESTAMP}|${ENCRYPTION_KEY}|${FILESIZE}"
