#!/usr/bin/env bash
set -euo pipefail

# =============================================================================
# restore.sh - Safe, interactive PostgreSQL database restoration utility
# Usage:
#   ./restore.sh
#   ./restore.sh /backups/backup_YYYY-MM-DD_HHMMSS.dump
# =============================================================================

# Drop root privileges automatically if invoked directly via docker compose exec
if [[ "$(id -u)" -eq 0 ]] && id -u backupuser >/dev/null 2>&1; then
    exec runuser -p -u backupuser -- "$0" "$@"
fi

CONFIG_FILE="/app/config/backup.conf"
if [[ -f "$CONFIG_FILE" ]]; then
    # shellcheck source=/dev/null
    source "$CONFIG_FILE"
fi

BACKUP_DIR="${BACKUP_DIR:-/backups}"
LOG_DIR="${LOG_DIR:-/var/log/backup}"
RESTORE_LOG_FILE="${LOG_DIR}/restore.log"
BACKUP_PREFIX="${BACKUP_PREFIX:-backup}"
PGHOST="${PGHOST:-postgres}"
PGPORT="${PGPORT:-5432}"
PGUSER="${PGUSER:-${POSTGRES_USER:-}}"
PGDATABASE="${PGDATABASE:-${POSTGRES_DB:-}}"

mkdir -p "$LOG_DIR"

log_msg() {
    local level="$1"
    local message="$2"
    local timestamp
    timestamp="$(date '+%Y-%m-%d %H:%M:%S')"
    echo "[$timestamp] [$level] $message" | tee -a "$RESTORE_LOG_FILE"
}

if [[ -z "${PGUSER}" || -z "${POSTGRES_PASSWORD:-}" || -z "${PGDATABASE}" ]]; then
    log_msg "ERROR" "Missing required database credentials (POSTGRES_USER, POSTGRES_PASSWORD, POSTGRES_DB)."
    exit 1
fi

export PGPASSWORD="$POSTGRES_PASSWORD"
trap 'unset PGPASSWORD' EXIT

# -----------------------------------------------------------------------------
# 1. Discover and select a backup archive (sorted newest first via find)
# -----------------------------------------------------------------------------
mapfile -t BACKUP_FILES < <(
    find "$BACKUP_DIR" -maxdepth 1 -type f -name "${BACKUP_PREFIX}_*.dump" -printf '%T@ %p\n' 2>/dev/null \
        | sort -rn \
        | cut -d' ' -f2-
)

if [[ ${#BACKUP_FILES[@]} -eq 0 ]]; then
    log_msg "ERROR" "No backup files found in ${BACKUP_DIR}."
    exit 1
fi

SELECTED_BACKUP=""

if [[ $# -ge 1 && -n "${1:-}" ]]; then
    if [[ -f "$1" ]]; then
        SELECTED_BACKUP="$1"
    elif [[ -f "${BACKUP_DIR}/$1" ]]; then
        SELECTED_BACKUP="${BACKUP_DIR}/$1"
    else
        log_msg "ERROR" "Specified backup file does not exist: $1"
        exit 1
    fi
else
    echo "======================================================================"
    echo " Available PostgreSQL Backups in ${BACKUP_DIR} (newest first)"
    echo "======================================================================"
    for idx in "${!BACKUP_FILES[@]}"; do
        file="${BACKUP_FILES[$idx]}"
        size="$(du -h "$file" | cut -f1)"
        mtime="$(date -r "$file" '+%Y-%m-%d %H:%M:%S')"
        printf "  [%d] %s  (size: %s, modified: %s)\n" "$((idx + 1))" "$(basename "$file")" "$size" "$mtime"
    done
    echo "======================================================================"
    read -r -p "Select backup number [1-${#BACKUP_FILES[@]}] (or 'q' to cancel): " selection

    if [[ "$selection" =~ ^[Qq]$ ]]; then
        echo "Restore cancelled by user."
        exit 0
    fi

    if ! [[ "$selection" =~ ^[0-9]+$ ]] || (( selection < 1 || selection > ${#BACKUP_FILES[@]} )); then
        log_msg "ERROR" "Invalid selection: '$selection'."
        exit 1
    fi

    SELECTED_BACKUP="${BACKUP_FILES[$((selection - 1))]}"
fi

# -----------------------------------------------------------------------------
# 2. Check existence and validate backup archive
# -----------------------------------------------------------------------------
if [[ ! -f "$SELECTED_BACKUP" ]]; then
    log_msg "ERROR" "Selected backup file does not exist: $SELECTED_BACKUP"
    exit 1
fi

log_msg "INFO" "Validating selected backup archive as user '$(id -un)': $SELECTED_BACKUP"
if ! /app/verify.sh "$SELECTED_BACKUP"; then
    log_msg "ERROR" "Backup validation failed. Aborting restore."
    exit 1
fi

# -----------------------------------------------------------------------------
# 3. Check PostgreSQL connectivity
# -----------------------------------------------------------------------------
if ! pg_isready -h "$PGHOST" -p "$PGPORT" -U "$PGUSER" -d postgres >/dev/null 2>&1; then
    log_msg "ERROR" "PostgreSQL server at ${PGHOST}:${PGPORT} is unreachable. Aborting restore."
    exit 1
fi

# -----------------------------------------------------------------------------
# 4. Choose safe restore target database
# -----------------------------------------------------------------------------
DEFAULT_STAGING_DB="${PGDATABASE}_restored"
echo ""
echo "Choose restoration mode:"
echo "  [1] SAFE MODE (Recommended): Restore into a separate clean database (default: ${DEFAULT_STAGING_DB})"
echo "  [2] DIRECT MODE: Restore into primary database (${PGDATABASE}) [requires explicit confirmation if data exists]"
read -r -p "Enter mode [1 or 2] (default 1): " restore_mode
restore_mode="${restore_mode:-1}"

USE_CLEAN_FLAGS="false"
TARGET_DB=""

case "$restore_mode" in
    1)
        read -r -p "Enter target clean database name [${DEFAULT_STAGING_DB}]: " custom_db
        TARGET_DB="${custom_db:-$DEFAULT_STAGING_DB}"

        if ! [[ "$TARGET_DB" =~ ^[a-zA-Z_][a-zA-Z0-9_]*$ ]]; then
            log_msg "ERROR" "Invalid database name '$TARGET_DB'. Use only letters, numbers, and underscores."
            exit 1
        fi

        if [[ "$TARGET_DB" == "$PGDATABASE" ]]; then
            log_msg "ERROR" "Safe mode cannot target primary database '$PGDATABASE'. Choose a separate database name or Mode 2."
            exit 1
        fi

        DB_EXISTS="$(psql -h "$PGHOST" -p "$PGPORT" -U "$PGUSER" -d postgres -tAc \
            "SELECT 1 FROM pg_database WHERE datname = '${TARGET_DB}';")"

        if [[ "$DB_EXISTS" == "1" ]]; then
            echo ""
            echo "WARNING: Target staging database '${TARGET_DB}' already exists."
            read -r -p "Type 'RECREATE ${TARGET_DB}' to drop and recreate ONLY '${TARGET_DB}' (primary '${PGDATABASE}' is untouched): " confirm_recreate
            if [[ "$confirm_recreate" != "RECREATE ${TARGET_DB}" ]]; then
                log_msg "WARN" "Restore aborted by user; staging database '${TARGET_DB}' was not modified."
                exit 0
            fi
            psql -h "$PGHOST" -p "$PGPORT" -U "$PGUSER" -d postgres -v ON_ERROR_STOP=1 -c \
                "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname = '${TARGET_DB}' AND pid <> pg_backend_pid();" >/dev/null
            psql -h "$PGHOST" -p "$PGPORT" -U "$PGUSER" -d postgres -v ON_ERROR_STOP=1 -c \
                "DROP DATABASE \"${TARGET_DB}\";" >/dev/null
        fi

        psql -h "$PGHOST" -p "$PGPORT" -U "$PGUSER" -d postgres -v ON_ERROR_STOP=1 -c \
            "CREATE DATABASE \"${TARGET_DB}\";" >/dev/null
        log_msg "INFO" "Created clean staging database '${TARGET_DB}'."
        ;;
    2)
        TARGET_DB="$PGDATABASE"
        DB_EXISTS="$(psql -h "$PGHOST" -p "$PGPORT" -U "$PGUSER" -d postgres -tAc \
            "SELECT 1 FROM pg_database WHERE datname = '${TARGET_DB}';")"

        if [[ "$DB_EXISTS" != "1" ]]; then
            read -r -p "Database '${TARGET_DB}' does not exist. Create it and restore? [yes/no]: " create_ans
            if [[ "$create_ans" != "yes" ]]; then
                log_msg "WARN" "Restore cancelled by user."
                exit 0
            fi
            psql -h "$PGHOST" -p "$PGPORT" -U "$PGUSER" -d postgres -v ON_ERROR_STOP=1 -c \
                "CREATE DATABASE \"${TARGET_DB}\";" >/dev/null
        else
            TABLE_COUNT="$(psql -h "$PGHOST" -p "$PGPORT" -U "$PGUSER" -d "$TARGET_DB" -tAc \
                "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema = 'public';")"
            if (( TABLE_COUNT > 0 )); then
                echo ""
                echo "DANGER: Primary database '${TARGET_DB}' currently contains ${TABLE_COUNT} table(s) in schema 'public'."
                echo "Restoring with --clean --if-exists will overwrite existing tables and records."
                read -r -p "Type 'RESTORE ${TARGET_DB}' to confirm overwriting existing data: " confirm_overwrite
                if [[ "$confirm_overwrite" != "RESTORE ${TARGET_DB}" ]]; then
                    log_msg "WARN" "Restore aborted by user; existing database '${TARGET_DB}' was not modified."
                    exit 0
                fi
                USE_CLEAN_FLAGS="true"
            else
                read -r -p "Database '${TARGET_DB}' is empty. Proceed with restore? [yes/no]: " empty_ans
                if [[ "$empty_ans" != "yes" ]]; then
                    log_msg "WARN" "Restore cancelled by user."
                    exit 0
                fi
            fi
        fi
        ;;
    *)
        log_msg "ERROR" "Invalid restore mode '$restore_mode'."
        exit 1
        ;;
esac

# -----------------------------------------------------------------------------
# 5. Execute pg_restore
# -----------------------------------------------------------------------------
log_msg "INFO" "Restoring '${SELECTED_BACKUP}' into database '${TARGET_DB}'..."

PG_RESTORE_ARGS=(
    --host="$PGHOST"
    --port="$PGPORT"
    --username="$PGUSER"
    --dbname="$TARGET_DB"
    --no-owner
    --no-privileges
    --exit-on-error
)

if [[ "$USE_CLEAN_FLAGS" == "true" ]]; then
    PG_RESTORE_ARGS+=(--clean --if-exists)
fi

if ! pg_restore "${PG_RESTORE_ARGS[@]}" "$SELECTED_BACKUP" 2>>"$RESTORE_LOG_FILE"; then
    log_msg "ERROR" "pg_restore failed while restoring '${SELECTED_BACKUP}' into '${TARGET_DB}'. Check ${RESTORE_LOG_FILE}."
    exit 1
fi

log_msg "INFO" "pg_restore completed successfully into '${TARGET_DB}'."

# -----------------------------------------------------------------------------
# 6. Verify restored tables and records
# -----------------------------------------------------------------------------
echo ""
echo "======================================================================"
echo " Verification Summary for '${TARGET_DB}'"
echo "======================================================================"
psql -h "$PGHOST" -p "$PGPORT" -U "$PGUSER" -d "$TARGET_DB" -c "\dt"

STUDENTS_EXISTS="$(psql -h "$PGHOST" -p "$PGPORT" -U "$PGUSER" -d "$TARGET_DB" -tAc \
    "SELECT to_regclass('public.students') IS NOT NULL;")"

if [[ "$STUDENTS_EXISTS" == "t" ]]; then
    ROW_COUNT="$(psql -h "$PGHOST" -p "$PGPORT" -U "$PGUSER" -d "$TARGET_DB" -tAc \
        "SELECT COUNT(*) FROM students;")"
    log_msg "INFO" "Verified restored 'students' table in '${TARGET_DB}': ${ROW_COUNT} record(s)."
    psql -h "$PGHOST" -p "$PGPORT" -U "$PGUSER" -d "$TARGET_DB" -c \
        "SELECT id, name, email, department FROM students ORDER BY id LIMIT 20;"
else
    log_msg "INFO" "Restored database '${TARGET_DB}' verified (custom tables listed above)."
fi

if [[ "$restore_mode" == "1" ]]; then
    echo ""
    echo "----------------------------------------------------------------------"
    echo " SAFE SWITCHOVER GUIDE (Next Step After Validating '${TARGET_DB}')"
    echo "----------------------------------------------------------------------"
    echo " Because '${PGDATABASE}' was left untouched, inspect '${TARGET_DB}' first."
    echo " When ready to cut over during a maintenance window:"
    echo "   1. Stop application writes to '${PGDATABASE}'."
    echo "   2. Terminate active sessions & rename databases inside PostgreSQL:"
    echo "      ALTER DATABASE \"${PGDATABASE}\" RENAME TO \"${PGDATABASE}_old\";"
    echo "      ALTER DATABASE \"${TARGET_DB}\" RENAME TO \"${PGDATABASE}\";"
    echo "   3. Verify the application, then drop '${PGDATABASE}_old' once confident."
    echo "----------------------------------------------------------------------"
fi

exit 0
