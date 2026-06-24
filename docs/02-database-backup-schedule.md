# Ansible Tower / AAP — Database Backup Schedule

## Daily and Weekly Backup Guide

This document describes the backup strategy, scheduling, retention, and restore procedures for the Ansible Tower PostgreSQL (`awx`) database.

---

## Overview

| Tier | Schedule | Retention | Contents |
|------|----------|-----------|----------|
| **Daily** | Every day 02:00 | 7 days | `awx` database logical dump |
| **Weekly** | Sunday 03:00 | 28 days | `awx` dump + PostgreSQL globals (roles) |

| Item | Value |
|------|-------|
| Script | `scripts/db-backup-schedule.sh` |
| Config | `config/db-backup.conf` |
| Daily path | `/var/backups/ansible-tower-db/daily/` |
| Weekly path | `/var/backups/ansible-tower-db/weekly/` |
| Logs | `/var/log/ansible-tower-db/backup-*.log` |

---

## Prerequisites

- PostgreSQL client tools (`pg_dump`, `pg_restore`, `pg_dumpall`) matching server version
- `awx` user can read the `awx` database
- `postgres` superuser access for weekly globals backup
- Sufficient disk space (estimate: 2–5× database size for weekly tier)

### Install

```bash
sudo mkdir -p /var/backups/ansible-tower-db/{daily,weekly,archive}
sudo mkdir -p /var/log/ansible-tower-db
sudo mkdir -p /opt/ansible-tower-db/scripts /etc/ansible-tower-db

sudo cp scripts/db-backup-schedule.sh /opt/ansible-tower-db/scripts/
sudo cp config/db-backup.conf /etc/ansible-tower-db/db-backup.conf
sudo chmod +x /opt/ansible-tower-db/scripts/db-backup-schedule.sh
```

### Configure credentials

**Option A — Environment (cron-friendly wrapper)**

Create `/etc/ansible-tower-db/backup.env`:

```bash
export PGPASSWORD='<awx-db-password>'
```

Reference in cron (see below).

**Option B — .pgpass file**

```bash
# /var/lib/pgsql/.pgpass  (chmod 600, owner postgres)
localhost:5432:awx:awx:<password>
localhost:5432:*:postgres:<postgres-password>
```

Edit `/etc/ansible-tower-db/db-backup.conf`:

```bash
DB_HOST="localhost"
DB_NAME="awx"
DB_USER="awx"
DAILY_RETENTION_DAYS="7"
WEEKLY_RETENTION_DAYS="28"
ALERT_EMAIL="dba@example.com"
```

---

## Backup Schedule

### Default cron schedule

| Job | Cron | Description |
|-----|------|-------------|
| Daily | `0 2 * * *` | 02:00 every day |
| Weekly | `0 3 * * 0` | 03:00 every Sunday |

### Install cron automatically

```bash
/opt/ansible-tower-db/scripts/db-backup-schedule.sh install-cron \
  --config /etc/ansible-tower-db/db-backup.conf
```

### Manual cron (with credentials file)

```cron
# Ansible Tower DB Backups
0 2 * * *  . /etc/ansible-tower-db/backup.env; /opt/ansible-tower-db/scripts/db-backup-schedule.sh daily --config /etc/ansible-tower-db/db-backup.conf >> /var/log/ansible-tower-db/backup-daily.log 2>&1
0 3 * * 0  . /etc/ansible-tower-db/backup.env; /opt/ansible-tower-db/scripts/db-backup-schedule.sh weekly --config /etc/ansible-tower-db/db-backup.conf >> /var/log/ansible-tower-db/backup-weekly.log 2>&1
```

---

## Manual Backup Execution

### Daily backup

```bash
export PGPASSWORD='<password>'
/opt/ansible-tower-db/scripts/db-backup-schedule.sh daily \
  --config /etc/ansible-tower-db/db-backup.conf
```

Output example:
```
/var/backups/ansible-tower-db/daily/awx_tower_daily_20260624_020001.dump
```

### Weekly backup

```bash
export PGPASSWORD='<password>'
/opt/ansible-tower-db/scripts/db-backup-schedule.sh weekly \
  --config /etc/ansible-tower-db/db-backup.conf
```

Output files:
- `awx_tower_weekly_<timestamp>.dump` — full database
- `awx_tower_weekly_<timestamp>_globals.sql.gz` — roles and globals
- `awx_tower_weekly_<timestamp>_manifest.txt` — restore metadata

### Verify backups

```bash
/opt/ansible-tower-db/scripts/db-backup-schedule.sh verify \
  --config /etc/ansible-tower-db/db-backup.conf
```

### Cleanup expired backups

```bash
/opt/ansible-tower-db/scripts/db-backup-schedule.sh cleanup \
  --config /etc/ansible-tower-db/db-backup.conf
```

Cleanup runs automatically after each daily/weekly job.

---

## Restore Procedures

### Pre-restore checklist

- [ ] Stop Ansible Tower: `systemctl stop ansible-tower.service`
- [ ] Confirm backup file integrity: `pg_restore -l <file.dump>`
- [ ] Take a snapshot of current DB if possible
- [ ] Schedule maintenance window (restore duration ≈ dump size / disk speed)

### Restore from daily/weekly dump (custom format)

```bash
# Stop Tower
systemctl stop ansible-tower.service

# Drop and recreate database (as postgres superuser)
sudo -u postgres psql <<SQL
SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname = 'awx';
DROP DATABASE IF EXISTS awx;
CREATE DATABASE awx OWNER awx;
SQL

# Restore globals first (weekly backups only)
gunzip -c /var/backups/ansible-tower-db/weekly/awx_tower_weekly_*_globals.sql.gz \
  | sudo -u postgres psql

# Restore database
sudo -u postgres pg_restore \
  -d awx \
  --no-owner --role=awx \
  /var/backups/ansible-tower-db/weekly/awx_tower_weekly_20260624_030001.dump

# Start Tower
systemctl start ansible-tower.service
```

### Restore to alternate host (disaster recovery)

1. Install PostgreSQL 14+ and create `awx` user/database
2. Copy backup files to target host
3. Run restore commands above
4. Update Tower `postgres.py` with new DB host
5. Restart Tower and verify UI

### Point-in-time recovery (PITR)

These scripts provide **logical** backups. For PITR, enable WAL archiving separately:

```ini
# postgresql.conf
archive_mode = on
archive_command = 'cp %p /var/lib/pgsql/wal_archive/%f'
```

---

## Monitoring and Alerts

### Log locations

| Log | Path |
|-----|------|
| Daily | `/var/log/ansible-tower-db/backup-daily.log` |
| Weekly | `/var/log/ansible-tower-db/backup-weekly.log` |

### Failure notifications

Set in `db-backup.conf`:

```bash
ALERT_EMAIL="dba@example.com"
NOTIFY_ON_FAILURE="true"
```

### Health checks (add to cron)

```bash
# Weekly verify every Monday 06:00
0 6 * * 1 /opt/ansible-tower-db/scripts/db-backup-schedule.sh verify \
  --config /etc/ansible-tower-db/db-backup.conf
```

---

## Retention Policy

| Tier | Default retention | Config variable |
|------|-------------------|-----------------|
| Daily | 7 days | `DAILY_RETENTION_DAYS` |
| Weekly | 28 days (4 weeks) | `WEEKLY_RETENTION_DAYS` |

To archive long-term copies, copy weekly dumps to off-site storage before cleanup:

```bash
rsync -av /var/backups/ansible-tower-db/weekly/ backup-server:/archives/ansible-tower/
```

---

## Troubleshooting

| Issue | Resolution |
|-------|------------|
| `pg_dump: authentication failed` | Check `PGPASSWORD` or `.pgpass` permissions (600) |
| Backup file 0 bytes | Disk full or permission denied — check `df -h` and log |
| `pg_restore -l` fails | Dump corrupted — use previous weekly backup |
| Cron silent failure | Check `/var/log/cron` and backup log files |
| Globals restore errors | Restore globals before database; use `postgres` user |

---

## Quick Reference

```bash
# Run backups
./db-backup-schedule.sh daily
./db-backup-schedule.sh weekly

# Schedule
./db-backup-schedule.sh install-cron

# Maintain
./db-backup-schedule.sh verify
./db-backup-schedule.sh cleanup
```

---

## Integration with Replication Swing

Before a manual database swing (failover), the replication script can trigger a weekly backup automatically when `BACKUP_BEFORE_SWING=true` in `db-replication.conf`. Ensure both configs use consistent paths and credentials.