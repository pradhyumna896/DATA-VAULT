#!/usr/bin/env bash
set -euo pipefail

# =============================================================================
# verify.sh - Validate a PostgreSQL custom-format backup archive
# Usage: ./verify.sh /backups/backup_YYYY-MM-DD_HHMMSS.dump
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

LOG_DIR="${LOG_DIR:-/var/log/backup}"
LOG_FILE="${LOG_FILE:-${LOG_DIR}/backup.log}"
mkdir -p "$LOG_DIR"

log_msg() {
    local level="$1"
    local message="$2"
    local timestamp
    timestamp="$(date '+%Y-%m-%d %H:%M:%S')"
    echo "[$timestamp] [$level] $message" | tee -a "$LOG_FILE"
}

if [[ $# -lt 1 || -z "${1:-}" ]]; then
    log_msg "ERROR" "verify.sh requires a backup file path. Usage: $0 <backup_file>"
    exit 1
fi

BACKUP_FILE="$1"

# 1. Check file exists and is a regular file
if [[ ! -f "$BACKUP_FILE" ]]; then
    log_msg "ERROR" "Verification failed: file does not exist -> $BACKUP_FILE"
    exit 1
fi

# 2. Check file is non-empty (> 0 bytes)
if [[ ! -s "$BACKUP_FILE" ]]; then
    log_msg "ERROR" "Verification failed: backup file is empty (0 bytes) -> $BACKUP_FILE"
    exit 1
fi

FILE_SIZE_BYTES="$(wc -c < "$BACKUP_FILE" | tr -d ' ')"

# 3. Validate PostgreSQL custom archive readability using pg_restore --list
TOC_OUTPUT=""
if ! TOC_OUTPUT="$(pg_restore --list "$BACKUP_FILE" 2>&1)"; then
    log_msg "ERROR" "Verification failed: pg_restore --list could not read archive -> $BACKUP_FILE | Details: $TOC_OUTPUT"
    exit 1
fi

TOC_ENTRIES="$(printf '%s\n' "$TOC_OUTPUT" | grep -cvE '^[[:space:]]*(;|$)' || true)"
if (( TOC_ENTRIES == 0 )); then
    log_msg "ERROR" "Verification failed: archive TOC has 0 entries -> $BACKUP_FILE"
    exit 1
fi

log_msg "INFO" "Verification PASSED: $BACKUP_FILE (size=${FILE_SIZE_BYTES} bytes, toc_entries=${TOC_ENTRIES}, runner=$(id -un))"
exit 0
