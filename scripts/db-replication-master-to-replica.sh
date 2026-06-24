#!/usr/bin/env bash
#==============================================================================
# Ansible Tower / AAP — PostgreSQL Master-to-Replica Replication
#
# Actions:
#   setup-master    Configure primary for streaming replication
#   setup-replica   Bootstrap standby from base backup
#   status          Check replication lag and slot health
#   promote         Promote replica to primary (manual swing step)
#   reconfigure-tower Point Tower nodes at new primary (manual swing step)
#   swing           Full manual failover orchestration (promote + reconfigure)
#
# Usage:
#   ./db-replication-master-to-replica.sh <action> [--config /path/to/conf]
#
# See docs/01-database-replication-swing-manual.md for full runbook.
#==============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEFAULT_CONFIG="${SCRIPT_DIR}/../config/db-replication.conf"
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
Ansible Tower DB Replication Script

Usage:
  db-replication-master-to-replica.sh <action> [options]

Actions:
  setup-master      Configure PostgreSQL primary for replication
  setup-replica     Initialize standby server from primary
  status            Show replication status on master and replica
  promote           Promote standby to primary (destructive — read docs first)
  reconfigure-tower Update Tower DB connection on all Tower nodes
  swing             Execute promote + reconfigure-tower (manual failover)

Options:
  --config FILE     Configuration file (default: config/db-replication.conf)
  -h, --help        Show this help

Environment:
  REPLICATION_PASSWORD   Required for setup-master / setup-replica
  PGPASSWORD             Password for DB superuser operations

EOF
    exit "${1:-0}"
}

load_config() {
    [[ -f "${CONFIG_FILE}" ]] || die "Config not found: ${CONFIG_FILE}"
    # shellcheck source=/dev/null
    source "${CONFIG_FILE}"
    LOG_FILE="${LOG_FILE:-/var/log/ansible-tower-db/replication.log}"
    mkdir -p "$(dirname "${LOG_FILE}")" 2>/dev/null || true
}

require_root() {
    [[ "${EUID}" -eq 0 ]] || die "This action requires root privileges."
}

require_cmd() {
    local cmd
    for cmd in "$@"; do
        command -v "${cmd}" >/dev/null 2>&1 || die "Required command not found: ${cmd}"
    done
}

psql_master() {
    "${PG_BIN}/psql" -h "${MASTER_HOST}" -p "${MASTER_PORT}" -U postgres -v ON_ERROR_STOP=1 "$@"
}

psql_local() {
    sudo -u postgres "${PG_BIN}/psql" -v ON_ERROR_STOP=1 "$@"
}

preflight() {
    require_cmd "${PG_BIN}/psql" "${PG_BIN}/pg_basebackup" systemctl
    [[ -n "${REPLICATION_PASSWORD:-}" ]] || die "Set REPLICATION_PASSWORD environment variable."
}

#------------------------------------------------------------------------------
# setup-master: Configure primary PostgreSQL
#------------------------------------------------------------------------------
action_setup_master() {
    require_root
    preflight
    log "INFO" "Configuring master ${MASTER_HOST} for streaming replication..."

    psql_master <<SQL
DO \$\$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = '${REPLICATION_USER}') THEN
        CREATE ROLE ${REPLICATION_USER} WITH REPLICATION LOGIN PASSWORD '${REPLICATION_PASSWORD}';
    ELSE
        ALTER ROLE ${REPLICATION_USER} WITH PASSWORD '${REPLICATION_PASSWORD}';
    END IF;
END
\$\$;

SELECT pg_create_physical_replication_slot('${REPLICATION_SLOT_NAME}')
WHERE NOT EXISTS (
    SELECT 1 FROM pg_replication_slots WHERE slot_name = '${REPLICATION_SLOT_NAME}'
);
SQL

    local pg_hba="${PG_DATA_DIR}/pg_hba.conf"
    local postgresql_conf="${PG_DATA_DIR}/postgresql.conf"

    [[ -f "${pg_hba}" ]] || die "pg_hba.conf not found at ${pg_hba}"

    if ! grep -q "host replication ${REPLICATION_USER} ${REPLICA_IP}/32" "${pg_hba}"; then
        echo "host replication ${REPLICATION_USER} ${REPLICA_IP}/32 scram-sha-256" >> "${pg_hba}"
        log "INFO" "Added replication entry to pg_hba.conf for ${REPLICA_IP}"
    fi

    configure_postgresql_param "${postgresql_conf}" "wal_level" "${WAL_LEVEL}"
    configure_postgresql_param "${postgresql_conf}" "max_wal_senders" "${MAX_WAL_SENDERS}"
    configure_postgresql_param "${postgresql_conf}" "max_replication_slots" "${MAX_REPLICATION_SLOTS}"
    configure_postgresql_param "${postgresql_conf}" "hot_standby" "${HOT_STANDBY}"

    systemctl reload "${PG_SERVICE}" || systemctl restart "${PG_SERVICE}"
    log "INFO" "Master configuration complete. Proceed with setup-replica on standby host."
}

configure_postgresql_param() {
    local conf="$1" key="$2" value="$3"
    if grep -qE "^#?${key}\s*=" "${conf}"; then
        sed -i "s/^#?${key}\s*=.*/${key} = '${value}'/" "${conf}"
    else
        echo "${key} = '${value}'" >> "${conf}"
    fi
}

#------------------------------------------------------------------------------
# setup-replica: Base backup + standby.signal
#------------------------------------------------------------------------------
action_setup_replica() {
    require_root
    preflight
    log "INFO" "Initializing replica from master ${MASTER_HOST}..."

    systemctl stop "${PG_SERVICE}" || true

    if [[ -d "${REPLICA_DATA_DIR}" && "$(ls -A "${REPLICA_DATA_DIR}" 2>/dev/null)" ]]; then
        local backup_dir="${REPLICA_DATA_DIR}.bak.$(date +%Y%m%d%H%M%S)"
        log "WARN" "Existing data dir found. Moving to ${backup_dir}"
        mv "${REPLICA_DATA_DIR}" "${backup_dir}"
    fi

    mkdir -p "${REPLICA_DATA_DIR}"
    chown postgres:postgres "${REPLICA_DATA_DIR}"

    sudo -u postgres PGPASSWORD="${REPLICATION_PASSWORD}" \
        "${PG_BIN}/pg_basebackup" \
            -h "${MASTER_HOST}" \
            -p "${MASTER_PORT}" \
            -U "${REPLICATION_USER}" \
            -D "${REPLICA_DATA_DIR}" \
            -Fp -Xs -P -R \
            -S "${REPLICATION_SLOT_NAME}"

    # Ensure primary_conninfo uses replication slot
    local standby_conf="${REPLICA_DATA_DIR}/postgresql.auto.conf"
    if [[ -f "${standby_conf}" ]]; then
        if ! grep -q "primary_slot_name" "${standby_conf}"; then
            echo "primary_slot_name = '${REPLICATION_SLOT_NAME}'" >> "${standby_conf}"
        fi
    fi

    touch "${REPLICA_DATA_DIR}/standby.signal"
    chown -R postgres:postgres "${REPLICA_DATA_DIR}"

    systemctl start "${PG_SERVICE}"
    log "INFO" "Replica started. Run 'status' to verify streaming replication."
}

#------------------------------------------------------------------------------
# status: Replication health
#------------------------------------------------------------------------------
action_status() {
    load_config
    log "INFO" "=== Master replication status (${MASTER_HOST}) ==="

    psql_master -c "
        SELECT client_addr, state, sync_state,
               pg_wal_lsn_diff(sent_lsn, replay_lsn) AS replay_lag_bytes
        FROM pg_stat_replication;
    " 2>/dev/null || log "WARN" "Cannot query master — check connectivity."

    psql_master -c "
        SELECT slot_name, active, restart_lsn,
               pg_wal_lsn_diff(pg_current_wal_lsn(), restart_lsn) AS retained_bytes
        FROM pg_replication_slots
        WHERE slot_name = '${REPLICATION_SLOT_NAME}';
    " 2>/dev/null || true

    log "INFO" "=== Replica recovery status (${REPLICA_HOST}) ==="
    ssh -o ConnectTimeout=5 "root@${REPLICA_HOST}" \
        "sudo -u postgres ${PG_BIN}/psql -c \"SELECT pg_is_in_recovery(), now() - pg_last_xact_replay_timestamp() AS replay_delay;\"" \
        2>/dev/null || log "WARN" "Cannot query replica — run locally on replica if needed."
}

#------------------------------------------------------------------------------
# promote: Manual failover — promote replica
#------------------------------------------------------------------------------
action_promote() {
    require_root
    log "WARN" "PROMOTING replica ${REPLICA_HOST} to primary. This is irreversible without rebuild."

    if [[ "${BACKUP_BEFORE_SWING}" == "true" ]]; then
        log "INFO" "Taking pre-swing backup on replica..."
        local backup_script="${SCRIPT_DIR}/db-backup-schedule.sh"
        if [[ -x "${backup_script}" ]]; then
            "${backup_script}" weekly --config "${SCRIPT_DIR}/../config/db-backup.conf" || \
                log "WARN" "Pre-swing backup failed — continue only if acceptable."
        fi
    fi

    systemctl stop "${PG_SERVICE}"
    sudo -u postgres "${PG_BIN}/pg_ctl" -D "${REPLICA_DATA_DIR}" promote
    rm -f "${REPLICA_DATA_DIR}/standby.signal"
    systemctl start "${PG_SERVICE}"

    log "INFO" "Replica promoted. Verify: sudo -u postgres psql -c \"SELECT pg_is_in_recovery();\" (expect false)"
    log "INFO" "Next: run reconfigure-tower or full swing, then rebuild old master as new replica."
}

#------------------------------------------------------------------------------
# reconfigure-tower: Point Tower at new DB primary
#------------------------------------------------------------------------------
action_reconfigure_tower() {
    load_config
    local new_primary="${REPLICA_HOST}"
    log "INFO" "Reconfiguring Ansible Tower nodes to use DB host: ${new_primary}"

    IFS=',' read -ra TOWER_NODES <<< "${TOWER_HOSTS}"
    for node in "${TOWER_NODES[@]}"; do
        node="$(echo "${node}" | xargs)"
        [[ -n "${node}" ]] || continue
        log "INFO" "Updating ${node}..."

        ssh -o ConnectTimeout=10 "root@${node}" bash -s <<REMOTE
set -euo pipefail
CONF="${TOWER_DB_CONFIG}"
cp -a "\${CONF}" "\${CONF}.bak.\$(date +%Y%m%d%H%M%S)"
sed -i "s/'HOST':.*/'HOST': '${new_primary}',/" "\${CONF}"
sed -i "s/\"HOST\":.*/\"HOST\": \"${new_primary}\",/" "\${CONF}"
systemctl restart ansible-tower.service 2>/dev/null || systemctl restart awx.service 2>/dev/null || true
REMOTE
        log "INFO" "Tower node ${node} restarted."
    done

    log "INFO" "Verify Tower UI and job execution against new primary."
}

#------------------------------------------------------------------------------
# swing: Full manual failover workflow
#------------------------------------------------------------------------------
action_swing() {
    log "WARN" "=== MANUAL SWING: Master -> Replica failover ==="
    log "WARN" "Ensure application traffic to OLD master is stopped before continuing."

    read -r -p "Stop writes on old master and confirm [yes/N]: " confirm
    [[ "${confirm}" == "yes" ]] || die "Swing aborted by operator."

    action_promote
    action_reconfigure_tower

    log "INFO" "=== Swing complete ==="
    log "INFO" "Post-swing tasks:"
    log "INFO" "  1. Verify Tower UI login and job templates"
    log "INFO" "  2. Rebuild former master as replica (setup-replica on old master)"
    log "INFO" "  3. Update DNS/VIP if used for DB endpoint"
    log "INFO" "  4. Update config: swap MASTER_* and REPLICA_* host values"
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

    case "${ACTION}" in
        setup-master)      action_setup_master ;;
        setup-replica)     action_setup_replica ;;
        status)            action_status ;;
        promote)           action_promote ;;
        reconfigure-tower) action_reconfigure_tower ;;
        swing)             action_swing ;;
        -h|--help|help)    usage 0 ;;
        *)                 die "Unknown action: ${ACTION}. Use --help." ;;
    esac
}

main "$@"