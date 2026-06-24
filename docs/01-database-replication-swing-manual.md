# Ansible Tower / AAP — Database Replication (Master → Replica)

## Manual Swing Runbook

This document describes how to configure PostgreSQL streaming replication for the Ansible Tower (`awx`) database and how to perform a **manual swing** (failover) from the primary to the standby.

---

## Architecture

```
┌─────────────────┐         WAL stream          ┌─────────────────┐
│  Tower DB       │  ─────────────────────────► │  Tower DB       │
│  MASTER         │   replication slot          │  REPLICA        │
│  (Primary)      │                             │  (Standby)      │
└────────┬────────┘                             └────────┬────────┘
         │                                               │
         └─────────────── Ansible Tower nodes ───────────┘
                    (connect via postgres.py config)
```

| Component | Default |
|-----------|---------|
| Database | PostgreSQL 14+ |
| DB name | `awx` |
| DB user | `awx` |
| Replication user | `replicator` |
| Config file | `config/db-replication.conf` |
| Script | `scripts/db-replication-master-to-replica.sh` |

---

## Prerequisites

- RHEL/CentOS 8+ or equivalent with PostgreSQL 14 (`postgresql-14`)
- Root or sudo on master, replica, and Tower nodes
- Network: replica → master on TCP **5432**
- Ansible Tower stopped or in maintenance during swing (recommended)
- Passwords stored securely (Ansible Vault, `PGPASSFILE`, or environment variables)

### Install script on all DB hosts

```bash
sudo mkdir -p /opt/ansible-tower-db/{scripts,config,logs}
sudo cp scripts/db-replication-master-to-replica.sh /opt/ansible-tower-db/scripts/
sudo cp config/db-replication.conf /etc/ansible-tower-db/db-replication.conf
sudo chmod +x /opt/ansible-tower-db/scripts/db-replication-master-to-replica.sh
```

Edit `/etc/ansible-tower-db/db-replication.conf` with your hostnames, IPs, and paths.

---

## Phase 1 — Initial Replication Setup

### Step 1: Configure Master (Primary)

On the **master** database server:

```bash
export REPLICATION_PASSWORD='<strong-password>'
export PGPASSWORD='<postgres-superuser-password>'

/opt/ansible-tower-db/scripts/db-replication-master-to-replica.sh setup-master \
  --config /etc/ansible-tower-db/db-replication.conf
```

**What this does:**
- Creates replication role `replicator`
- Creates physical replication slot `tower_replica_slot`
- Sets `wal_level`, `max_wal_senders`, `max_replication_slots`
- Adds `pg_hba.conf` entry for replica IP

### Step 2: Configure Replica (Standby)

On the **replica** database server:

```bash
export REPLICATION_PASSWORD='<strong-password>'

/opt/ansible-tower-db/scripts/db-replication-master-to-replica.sh setup-replica \
  --config /etc/ansible-tower-db/db-replication.conf
```

**What this does:**
- Stops PostgreSQL
- Runs `pg_basebackup` from master with replication slot
- Creates `standby.signal` and `primary_conninfo`
- Starts PostgreSQL in recovery mode

### Step 3: Verify Replication

From either host:

```bash
/opt/ansible-tower-db/scripts/db-replication-master-to-replica.sh status \
  --config /etc/ansible-tower-db/db-replication.conf
```

**Expected results:**
- `pg_stat_replication` shows replica IP with `state = streaming`
- `pg_is_in_recovery()` on replica returns `true`
- Replication lag (`replay_lag_bytes`) is near zero under normal load

---

## Phase 2 — Ongoing Monitoring

Run daily or add to cron:

```bash
0 */4 * * * /opt/ansible-tower-db/scripts/db-replication-master-to-replica.sh status \
  --config /etc/ansible-tower-db/db-replication.conf >> /var/log/ansible-tower-db/replication.log 2>&1
```

| Check | Command | Healthy |
|-------|---------|---------|
| Streaming | `SELECT state FROM pg_stat_replication;` | `streaming` |
| Slot active | `SELECT active FROM pg_replication_slots;` | `t` |
| Replica recovery | `SELECT pg_is_in_recovery();` | `t` |
| Lag | `pg_wal_lsn_diff(sent_lsn, replay_lsn)` | < 16 MB typical |

---

## Phase 3 — Manual Swing (Failover)

Use this procedure when the **primary fails** or during **planned maintenance**.

### Pre-Swing Checklist

- [ ] Identify incident: master down or planned maintenance window
- [ ] Notify stakeholders — Tower will be briefly unavailable
- [ ] Confirm replica is caught up (`status` shows minimal lag)
- [ ] Optional: run weekly backup on replica before promote
- [ ] Document current master hostname/IP for rebuild

### Swing Procedure

#### Option A — Full automated swing (interactive)

On the **replica** server:

```bash
/opt/ansible-tower-db/scripts/db-replication-master-to-replica.sh swing \
  --config /etc/ansible-tower-db/db-replication.conf
```

You will be prompted to confirm writes are stopped on the old master.

#### Option B — Step-by-step (recommended for production)

**Step 1 — Stop writes on old master**

```bash
# On old master (if reachable)
systemctl stop ansible-tower.service   # or awx.service on AAP 2.x
systemctl stop postgresql-14          # optional — only if master is healthy but switching
```

**Step 2 — Promote replica**

```bash
# On replica
/opt/ansible-tower-db/scripts/db-replication-master-to-replica.sh promote \
  --config /etc/ansible-tower-db/db-replication.conf
```

Verify promotion:

```bash
sudo -u postgres psql -c "SELECT pg_is_in_recovery();"
# Expected: f (false)
```

**Step 3 — Reconfigure Ansible Tower nodes**

```bash
# From replica or jump host
/opt/ansible-tower-db/scripts/db-replication-master-to-replica.sh reconfigure-tower \
  --config /etc/ansible-tower-db/db-replication.conf
```

This updates `/etc/tower/conf.d/postgres.py` on each Tower node and restarts services.

**Step 4 — Verify Tower**

- Log in to Tower UI
- Run a test job template
- Check `/var/log/tower/` for database connection errors

**Step 5 — Rebuild old master as new replica**

After old master hardware/OS is restored:

1. Update `db-replication.conf`: swap `MASTER_*` and `REPLICA_*` values
2. On new primary (former replica): run `setup-master`
3. On old master (now standby): run `setup-replica`

---

## Rollback (If Swing Fails)

If promotion succeeded but Tower cannot connect:

1. Restore `postgres.py` from backup on Tower nodes:
   ```bash
   cp /etc/tower/conf.d/postgres.py.bak.<timestamp> /etc/tower/conf.d/postgres.py
   systemctl restart ansible-tower.service
   ```
2. If old master is still intact and was not promoted, re-start it as primary
3. Re-run `setup-replica` on the standby to resync from scratch if needed

---

## Troubleshooting

| Symptom | Cause | Fix |
|---------|-------|-----|
| `pg_basebackup` auth failed | Wrong password or pg_hba | Check `REPLICATION_PASSWORD`, pg_hba entry |
| No streaming on master | Firewall or wrong IP | Open 5432, verify `REPLICA_IP` |
| Slot inactive | Replica down | Start replica PostgreSQL service |
| Tower 500 after swing | Wrong HOST in postgres.py | Verify config, restart Tower |
| High WAL retention | Inactive slot | Drop/recreate slot after replica rebuild |

---

## Security Notes

- Never commit `REPLICATION_PASSWORD` to git — use Ansible Vault or `/root/.pgpass` (mode 600)
- Restrict replication pg_hba to replica IP `/32` only
- Use TLS for replication in production (`hostssl` in pg_hba)
- Audit swing events in `/var/log/ansible-tower-db/replication.log`

---

## Quick Reference

```bash
# Setup
./db-replication-master-to-replica.sh setup-master
./db-replication-master-to-replica.sh setup-replica

# Monitor
./db-replication-master-to-replica.sh status

# Failover
./db-replication-master-to-replica.sh promote
./db-replication-master-to-replica.sh reconfigure-tower
# or
./db-replication-master-to-replica.sh swing
```