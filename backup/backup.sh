#!/usr/bin/env bash
set -euo pipefail

# =============================================================================
# backup.sh - Perform logical PostgreSQL backup, verify it, and enforce retention
# Usage: ./backup.sh
# =============================================================================

# Drop root privileges automatically if invoked directly via docker compose exec
if [[ "$(id -u)" -eq 0 ]] && id -u backupuser >/dev/null 2>&1; then
    exec runuser -p -u backupuser -- "$0" "$@"
fi

umask 0027

CONFIG_FILE="/app/config/backup.conf"
if [[ -f "$CONFIG_FILE" ]]; then
    # shellcheck source=/dev/null
    source "$CONFIG_FILE"
fi

BACKUP_DIR="${BACKUP_DIR:-/backups}"
LOG_DIR="${LOG_DIR:-/var/log/backup}"
LOG_FILE="${LOG_FILE:-${LOG_DIR}/backup.log}"
BACKUP_PREFIX="${BACKUP_PREFIX:-backup}"
BACKUP_RETENTION_COUNT="${BACKUP_RETENTION_COUNT:-7}"
PGHOST="${PGHOST:-postgres}"
PGPORT="${PGPORT:-5432}"
PGUSER="${PGUSER:-${POSTGRES_USER:-}}"
PGDATABASE="${PGDATABASE:-${POSTGRES_DB:-}}"
LOCK_FILE="${LOCK_FILE:-/tmp/pg_backup.lock}"

mkdir -p "$BACKUP_DIR" "$LOG_DIR"

log_msg() {
    local level="$1"
    local message="$2"
    local timestamp
    timestamp="$(date '+%Y-%m-%d %H:%M:%S')"
    echo "[$timestamp] [$level] $message" | tee -a "$LOG_FILE"
}

# Validate required environment variables
if [[ -z "${PGUSER}" || -z "${POSTGRES_PASSWORD:-}" || -z "${PGDATABASE}" ]]; then
    log_msg "ERROR" "Missing required database credentials (POSTGRES_USER, POSTGRES_PASSWORD, POSTGRES_DB)."
    exit 1
fi

# Validate retention setting is a positive integer (>= 1)
if ! [[ "$BACKUP_RETENTION_COUNT" =~ ^[1-9][0-9]*$ ]]; then
    log_msg "ERROR" "Invalid BACKUP_RETENTION_COUNT='${BACKUP_RETENTION_COUNT}'. Must be a positive integer >= 1."
    exit 1
fi

# Prevent overlapping backup runs using flock
exec 9>"$LOCK_FILE"
if ! flock -n 9; then
    log_msg "WARN" "Another backup job is already running (lock: $LOCK_FILE). Skipping this run."
    exit 0
fi

export PGPASSWORD="$POSTGRES_PASSWORD"
TIMESTAMP="$(date '+%Y-%m-%d_%H%M%S')"
BACKUP_FILENAME="${BACKUP_PREFIX}_${TIMESTAMP}.dump"
TARGET_FILE="${BACKUP_DIR}/${BACKUP_FILENAME}"
TEMP_FILE="${TARGET_FILE}.tmp"

cleanup() {
    unset PGPASSWORD
    rm -f "$TEMP_FILE"
}
trap cleanup EXIT

log_msg "INFO" "Starting backup as user '$(id -un)' for database '${PGDATABASE}' on '${PGHOST}:${PGPORT}'..."

# 1. Check PostgreSQL availability before running pg_dump
if ! pg_isready -h "$PGHOST" -p "$PGPORT" -U "$PGUSER" -d "$PGDATABASE" >/dev/null 2>&1; then
    log_msg "ERROR" "PostgreSQL at ${PGHOST}:${PGPORT} is unreachable or not ready. Aborting backup without modifying existing backups."
    exit 1
fi

# 2. Run pg_dump in PostgreSQL custom archive format (-Fc) to a temporary staging file
if ! pg_dump \
    --host="$PGHOST" \
    --port="$PGPORT" \
    --username="$PGUSER" \
    --dbname="$PGDATABASE" \
    --format=custom \
    --compress=6 \
    --no-owner \
    --no-privileges \
    --file="$TEMP_FILE" 2>>"$LOG_FILE"; then
    log_msg "ERROR" "pg_dump failed for database '${PGDATABASE}'. Existing backups were preserved."
    exit 1
fi

# 3. Promote staging file to final timestamped filename and verify integrity
mv "$TEMP_FILE" "$TARGET_FILE"
chmod 0640 "$TARGET_FILE"

if ! /app/verify.sh "$TARGET_FILE"; then
    rm -f "$TARGET_FILE"
    log_msg "ERROR" "Newly created backup failed verification and was removed: $TARGET_FILE. Previous valid backups were preserved."
    exit 1
fi

log_msg "INFO" "Backup created and verified successfully: $TARGET_FILE"

# 4. Enforce backup retention policy ONLY after the new backup succeeds and verifies
mapfile -t ALL_BACKUPS < <(
    find "$BACKUP_DIR" -maxdepth 1 -type f -name "${BACKUP_PREFIX}_*.dump" -printf '%T@ %p\n' \
        | sort -rn \
        | cut -d' ' -f2-
)
TOTAL_BACKUPS="${#ALL_BACKUPS[@]}"

if (( TOTAL_BACKUPS > BACKUP_RETENTION_COUNT )); then
    log_msg "INFO" "Retention policy active: keeping latest ${BACKUP_RETENTION_COUNT} of ${TOTAL_BACKUPS} backups."
    for (( i = BACKUP_RETENTION_COUNT; i < TOTAL_BACKUPS; i++ )); do
        OLD_FILE="${ALL_BACKUPS[$i]}"
        rm -f "$OLD_FILE"
        log_msg "INFO" "Retention cleanup removed old backup: $OLD_FILE"
    done
else
    log_msg "INFO" "Retention check complete: ${TOTAL_BACKUPS}/${BACKUP_RETENTION_COUNT} backups retained."
fi

exit 0
