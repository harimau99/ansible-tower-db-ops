#!/usr/bin/env bash
#==============================================================================
# Ansible Tower / AAP — PostgreSQL Backup Schedule (Daily & Weekly)
#
# Actions:
#   daily           Run daily logical backup (pg_dump)
#   weekly          Run weekly full backup + globals/roles
#   install-cron    Install cron entries for daily and weekly jobs
#   verify          List backups and test latest restore readiness
#   cleanup         Purge expired backups per retention policy
#
# Usage:
#   ./db-backup-schedule.sh <action> [--config /path/to/conf]
#
# See docs/02-database-backup-schedule.md for full documentation.
#==============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEFAULT_CONFIG="${SCRIPT_DIR}/../config/db-backup.conf"
CONFIG_FILE="${DEFAULT_CONFIG}"
ACTION=""
LOG_FILE=""

#------------------------------------------------------------------------------
# Helpers
#------------------------------------------------------------------------------
log() {
    local level="$1"; shift
    local msg="$*"
    local ts
    ts="$(date '+%Y-%m-%d %H:%M:%S')"
    echo "[${ts}] [${level}] ${msg}" | tee -a "${LOG_FILE:-/dev/null}"
}

die() { log "ERROR" "$*"; exit 1; }

usage() {
    cat <<'EOF'
Ansible Tower DB Backup Script

Usage:
  db-backup-schedule.sh <action> [options]

Actions:
  daily           Execute daily backup (awx database)
  weekly          Execute weekly backup (database + globals)
  install-cron    Install cron jobs for automated scheduling
  verify          Show backup inventory and integrity check
  cleanup         Remove backups older than retention period

Options:
  --config FILE   Configuration file (default: config/db-backup.conf)
  -h, --help      Show this help

Environment:
  PGPASSWORD      Database password for DB_USER (or use ~/.pgpass)

EOF
    exit "${1:-0}"
}

load_config() {
    [[ -f "${CONFIG_FILE}" ]] || die "Config not found: ${CONFIG_FILE}"
    # shellcheck source=/dev/null
    source "${CONFIG_FILE}"
    mkdir -p "${DAILY_DIR}" "${WEEKLY_DIR}" "${ARCHIVE_DIR}" "${LOG_DIR}" 2>/dev/null || true
}

require_cmd() {
    local cmd
    for cmd in "$@"; do
        command -v "${cmd}" >/dev/null 2>&1 || die "Required command not found: ${cmd}"
    done
}

notify() {
    local subject="$1" body="$2" severity="${3:-info}"
    log "INFO" "${subject}: ${body}"

    if [[ "${severity}" == "failure" && "${NOTIFY_ON_FAILURE}" == "true" && -n "${ALERT_EMAIL:-}" ]]; then
        echo "${body}" | mail -s "[Ansible Tower DB] ${subject}" "${ALERT_EMAIL}" 2>/dev/null || true
    fi
    if [[ "${severity}" == "success" && "${NOTIFY_ON_SUCCESS}" == "true" && -n "${ALERT_EMAIL:-}" ]]; then
        echo "${body}" | mail -s "[Ansible Tower DB] ${subject}" "${ALERT_EMAIL}" 2>/dev/null || true
    fi
}

backup_filename() {
    local tier="$1"
    local ts
    ts="$(date '+%Y%m%d_%H%M%S')"
    echo "${BACKUP_PREFIX}_${tier}_${ts}"
}

run_pg_dump() {
    local output="$1"
    local extra_args=("${@:2}")

    "${PG_BIN}/pg_dump" \
        -h "${DB_HOST}" \
        -p "${DB_PORT}" \
        -U "${DB_USER}" \
        -d "${DB_NAME}" \
        -F "${PG_DUMP_FORMAT}" \
        "${extra_args[@]}" \
        -f "${output}"
}

compress_if_needed() {
    local file="$1"
    if [[ "${PG_DUMP_FORMAT}" == "plain" && -f "${file}" ]]; then
        gzip -"${COMPRESS_LEVEL}" -f "${file}"
        echo "${file}.gz"
    else
        echo "${file}"
    fi
}

#------------------------------------------------------------------------------
# daily backup
#------------------------------------------------------------------------------
action_daily() {
    LOG_FILE="${DAILY_LOG}"
    log "INFO" "Starting daily backup of ${DB_NAME}@${DB_HOST}"

    local base dest final
    base="$(backup_filename daily)"
    dest="${DAILY_DIR}/${base}"

    if [[ "${PG_DUMP_FORMAT}" == "custom" ]]; then
        dest="${dest}.dump"
    elif [[ "${PG_DUMP_FORMAT}" == "plain" ]]; then
        dest="${dest}.sql"
    else
        dest="${dest}.dir"
    fi

    if run_pg_dump "${dest}"; then
        final="$(compress_if_needed "${dest}")"
        local size
        size="$(du -h "${final}" | awk '{print $1}')"
        log "INFO" "Daily backup completed: ${final} (${size})"
        notify "Daily Backup Success" "File: ${final} Size: ${size}" "success"
    else
        notify "Daily Backup FAILED" "Check ${LOG_FILE}" "failure"
        die "Daily backup failed."
    fi

    action_cleanup silent
}

#------------------------------------------------------------------------------
# weekly backup
#------------------------------------------------------------------------------
action_weekly() {
    LOG_FILE="${WEEKLY_LOG}"
    log "INFO" "Starting weekly backup of ${DB_NAME}@${DB_HOST}"

    local base dest final globals
    base="$(backup_filename weekly)"
    dest="${WEEKLY_DIR}/${base}"

    if [[ "${PG_DUMP_FORMAT}" == "custom" ]]; then
        dest="${dest}.dump"
    elif [[ "${PG_DUMP_FORMAT}" == "plain" ]]; then
        dest="${dest}.sql"
    else
        dest="${dest}.dir"
    fi

    if ! run_pg_dump "${dest}"; then
        notify "Weekly Backup FAILED" "Database dump failed. See ${LOG_FILE}" "failure"
        die "Weekly database dump failed."
    fi
    final="$(compress_if_needed "${dest}")"

    if [[ "${INCLUDE_GLOBALS}" == "true" ]]; then
        globals="${WEEKLY_DIR}/${base}_globals.sql"
        "${PG_BIN}/pg_dumpall" -h "${DB_HOST}" -p "${DB_PORT}" -U postgres --globals-only -f "${globals}" \
            || log "WARN" "Globals backup failed — roles may need manual export."
        gzip -f "${globals}" 2>/dev/null || true
        log "INFO" "Globals backup: ${globals}.gz"
    fi

    # Manifest for restore reference
    local manifest="${WEEKLY_DIR}/${base}_manifest.txt"
    {
        echo "backup_type=weekly"
        echo "timestamp=$(date -Iseconds)"
        echo "database=${DB_NAME}"
        echo "host=${DB_HOST}"
        echo "format=${PG_DUMP_FORMAT}"
        echo "dump_file=${final}"
        echo "pg_version=$("${PG_BIN}/psql" -h "${DB_HOST}" -p "${DB_PORT}" -U "${DB_USER}" -d "${DB_NAME}" -tAc 'SHOW server_version;' 2>/dev/null || echo unknown)"
    } > "${manifest}"

    local size
    size="$(du -h "${final}" | awk '{print $1}')"
    log "INFO" "Weekly backup completed: ${final} (${size})"
    notify "Weekly Backup Success" "File: ${final} Size: ${size}" "success"

    action_cleanup silent
}

#------------------------------------------------------------------------------
# install-cron
#------------------------------------------------------------------------------
action_install_cron() {
    require_cmd crontab
    local script_path="${SCRIPT_DIR}/db-backup-schedule.sh"
    local conf_path="${CONFIG_FILE}"
    [[ -x "${script_path}" ]] || chmod +x "${script_path}"

    local cron_daily="${DAILY_CRON} ${script_path} daily --config ${conf_path} >> ${DAILY_LOG} 2>&1"
    local cron_weekly="${WEEKLY_CRON} ${script_path} weekly --config ${conf_path} >> ${WEEKLY_LOG} 2>&1"

    local tmp existing
    tmp="$(mktemp)"
    crontab -l 2>/dev/null | grep -v "db-backup-schedule.sh" > "${tmp}" || true
    echo "${cron_daily}" >> "${tmp}"
    echo "${cron_weekly}" >> "${tmp}"
    crontab "${tmp}"
    rm -f "${tmp}"

    log "INFO" "Cron jobs installed:"
    log "INFO" "  Daily:  ${cron_daily}"
    log "INFO" "  Weekly: ${cron_weekly}"
}

#------------------------------------------------------------------------------
# verify backups
#------------------------------------------------------------------------------
action_verify() {
    LOG_FILE="${DAILY_LOG}"
    log "INFO" "=== Backup inventory ==="
    log "INFO" "Daily backups (${DAILY_DIR}):"
    ls -lh "${DAILY_DIR}" 2>/dev/null | tail -n +2 | tee -a "${LOG_FILE}" || log "WARN" "No daily backups."

    log "INFO" "Weekly backups (${WEEKLY_DIR}):"
    ls -lh "${WEEKLY_DIR}" 2>/dev/null | tail -n +2 | tee -a "${LOG_FILE}" || log "WARN" "No weekly backups."

    local latest
    latest="$(find "${WEEKLY_DIR}" "${DAILY_DIR}" -type f \( -name '*.dump' -o -name '*.sql.gz' -o -name '*.dump.gz' \) -printf '%T@ %p\n' 2>/dev/null | sort -rn | head -1 | cut -d' ' -f2-)"
    if [[ -n "${latest}" ]]; then
        log "INFO" "Latest backup: ${latest}"
        if [[ "${latest}" == *.dump ]]; then
            "${PG_BIN}/pg_restore" -l "${latest}" >/dev/null 2>&1 \
                && log "INFO" "Integrity check: OK (pg_restore -l)" \
                || log "WARN" "Integrity check failed for ${latest}"
        fi
    else
        log "WARN" "No backups found to verify."
    fi
}

#------------------------------------------------------------------------------
# cleanup old backups
#------------------------------------------------------------------------------
action_cleanup() {
    local silent="${1:-}"
    [[ "${silent}" == "silent" ]] || LOG_FILE="${DAILY_LOG}"

    log "INFO" "Purging daily backups older than ${DAILY_RETENTION_DAYS} days..."
    find "${DAILY_DIR}" -type f -mtime "+${DAILY_RETENTION_DAYS}" -delete 2>/dev/null || true

    log "INFO" "Purging weekly backups older than ${WEEKLY_RETENTION_DAYS} days..."
    find "${WEEKLY_DIR}" -type f -mtime "+${WEEKLY_RETENTION_DAYS}" -delete 2>/dev/null || true

    log "INFO" "Cleanup complete."
}

#------------------------------------------------------------------------------
# Main
#------------------------------------------------------------------------------
parse_args() {
    [[ $# -ge 1 ]] || usage 1
    ACTION="$1"; shift

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --config) CONFIG_FILE="$2"; shift 2 ;;
            -h|--help) usage 0 ;;
            *) die "Unknown option: $1" ;;
        esac
    done
}

main() {
    parse_args "$@"
    case "${ACTION}" in
        -h|--help|help) usage 0 ;;
    esac
    load_config
    require_cmd "${PG_BIN}/pg_dump" "${PG_BIN}/pg_restore" find

    case "${ACTION}" in
        daily)        action_daily ;;
        weekly)       action_weekly ;;
        install-cron) action_install_cron ;;
        verify)       action_verify ;;
        cleanup)      action_cleanup ;;
        -h|--help|help) usage 0 ;;
        *)            die "Unknown action: ${ACTION}. Use --help." ;;
    esac
}

main "$@"