# Ansible Tower / AAP — Database Operations

Bash scripts and runbooks for **PostgreSQL replication** (master → replica with manual swing) and **scheduled backups** (daily and weekly) used by Ansible Tower / Ansible Automation Platform.

## Contents

| Path | Description |
|------|-------------|
| `scripts/db-replication-master-to-replica.sh` | Replication setup, monitoring, and manual failover |
| `scripts/db-backup-schedule.sh` | Daily and weekly logical backups |
| `config/db-replication.conf` | Replication and swing settings |
| `config/db-backup.conf` | Backup paths, retention, and schedule |
| `docs/01-database-replication-swing-manual.md` | Full replication and swing runbook |
| `docs/02-database-backup-schedule.md` | Backup schedule, restore, and troubleshooting |

---

## Before Production Use

Complete all four steps below before running these scripts against a live Ansible Tower environment.

### 1. Edit configuration files

Update both config files with values that match your environment. Do not use the example hostnames or IPs as-is.

#### `config/db-replication.conf`

| Variable | What to set |
|----------|-------------|
| `MASTER_HOST` / `MASTER_IP` | Primary database hostname and IP |
| `REPLICA_HOST` / `REPLICA_IP` | Standby database hostname and IP |
| `TOWER_HOSTS` | Comma-separated list of all Tower/AAP nodes |
| `TOWER_DB_CONFIG` | Path to Tower DB config (default: `/etc/tower/conf.d/postgres.py`) |
| `PG_DATA_DIR` / `REPLICA_DATA_DIR` | PostgreSQL data directory on each host |
| `PG_SERVICE` | Systemd service name (e.g. `postgresql-14`) |
| `REPLICATION_SLOT_NAME` | Unique slot name per replication pair |
| `ALERT_EMAIL` | Contact for replication alerts (optional) |

```bash
cp config/db-replication.conf config/db-replication.conf.local
# Edit config/db-replication.conf.local with your values
vim config/db-replication.conf.local
```

#### `config/db-backup.conf`

| Variable | What to set |
|----------|-------------|
| `DB_HOST` / `DB_PORT` | Database endpoint Tower uses |
| `DB_NAME` / `DB_USER` | Usually `awx` / `awx` |
| `BACKUP_ROOT` | Root path with enough free disk space |
| `DAILY_RETENTION_DAYS` | How long to keep daily dumps (default: 7) |
| `WEEKLY_RETENTION_DAYS` | How long to keep weekly dumps (default: 28) |
| `DAILY_CRON` / `WEEKLY_CRON` | Schedule if using `install-cron` |
| `ALERT_EMAIL` | Contact for backup failure alerts |

```bash
cp config/db-backup.conf config/db-backup.conf.local
# Edit config/db-backup.conf.local with your values
vim config/db-backup.conf.local
```

Leave `REPLICATION_PASSWORD` empty in the config file — supply it at runtime (see step 3).

---

### 2. Copy configs to target servers

Install scripts and configs on every host that will run them.

**Database master and replica hosts**

```bash
sudo mkdir -p /opt/ansible-tower-db/scripts
sudo mkdir -p /etc/ansible-tower-db
sudo mkdir -p /var/log/ansible-tower-db

sudo cp scripts/db-replication-master-to-replica.sh /opt/ansible-tower-db/scripts/
sudo cp scripts/db-backup-schedule.sh /opt/ansible-tower-db/scripts/
sudo cp config/db-replication.conf /etc/ansible-tower-db/db-replication.conf
sudo cp config/db-backup.conf /etc/ansible-tower-db/db-backup.conf

sudo chmod +x /opt/ansible-tower-db/scripts/*.sh
sudo chmod 640 /etc/ansible-tower-db/*.conf
sudo chown root:root /etc/ansible-tower-db/*.conf
```

**Backup storage directories** (on the host that runs backups — typically the DB primary):

```bash
sudo mkdir -p /var/backups/ansible-tower-db/{daily,weekly,archive}
sudo chown root:root /var/backups/ansible-tower-db
```

**Tower nodes** do not need the scripts unless you run `reconfigure-tower` from a jump host. That action SSHs into each Tower node listed in `TOWER_HOSTS`.

Always pass the production config path when running scripts:

```bash
--config /etc/ansible-tower-db/db-replication.conf
--config /etc/ansible-tower-db/db-backup.conf
```

---

### 3. Set passwords securely

Never store plaintext passwords in config files or commit them to version control.

#### Replication password

Required for `setup-master` and `setup-replica`:

```bash
export REPLICATION_PASSWORD='<strong-replication-password>'
```

#### Database passwords

Required for backup and master setup operations:

```bash
export PGPASSWORD='<awx-or-postgres-password>'
```

#### Recommended: credentials file for cron

Create a root-only env file on the backup host:

```bash
sudo tee /etc/ansible-tower-db/backup.env <<'EOF'
export PGPASSWORD='<awx-db-password>'
export REPLICATION_PASSWORD='<replication-password>'
EOF
sudo chmod 600 /etc/ansible-tower-db/backup.env
sudo chown root:root /etc/ansible-tower-db/backup.env
```

Reference it in cron (see `docs/02-database-backup-schedule.md`):

```cron
0 2 * * *  . /etc/ansible-tower-db/backup.env; /opt/ansible-tower-db/scripts/db-backup-schedule.sh daily --config /etc/ansible-tower-db/db-backup.conf
```

#### Alternative: `.pgpass` file

```bash
# /var/lib/pgsql/.pgpass  (mode 600, owner postgres)
localhost:5432:awx:awx:<awx-password>
localhost:5432:*:postgres:<postgres-password>
tower-db-master.example.com:5432:awx:awx:<awx-password>
```

For Ansible-managed environments, store secrets in **Ansible Vault** and deploy the env file or `.pgpass` via playbook — not in this repository.

---

### 4. Adjust PostgreSQL version and paths

Scripts default to **PostgreSQL 14** on RHEL/CentOS layout. If your Tower database uses a different version or install path, update **both** config files:

```bash
# Example for PostgreSQL 15
PG_VERSION="15"
PG_BIN="/usr/pgsql-${PG_VERSION}/bin"
PG_SERVICE="postgresql-${PG_VERSION}"
```

| PG version | Typical `PG_BIN` | Typical `PG_SERVICE` |
|------------|------------------|----------------------|
| 13 | `/usr/pgsql-13/bin` | `postgresql-13` |
| 14 | `/usr/pgsql-14/bin` | `postgresql-14` |
| 15 | `/usr/pgsql-15/bin` | `postgresql-15` |
| 16 | `/usr/pgsql-16/bin` | `postgresql-16` |

Confirm binaries exist before going live:

```bash
ls -l /usr/pgsql-14/bin/{psql,pg_dump,pg_basebackup,pg_restore}
systemctl status postgresql-14
```

If PostgreSQL was installed from a different source (e.g. Debian/Ubuntu packages), also update:

- `PG_DATA_DIR` — e.g. `/var/lib/postgresql/14/main` (Debian) vs `/var/lib/pgsql/data` (RHEL)
- `PG_BIN` — e.g. `/usr/bin` on Debian when not using PGDG sub-packages

The `pg_dump` / `pg_restore` client version must match or exceed the server version.

---

## Quick start (after steps 1–4)

```bash
# Replication
export REPLICATION_PASSWORD='<password>'
export PGPASSWORD='<postgres-password>'
/opt/ansible-tower-db/scripts/db-replication-master-to-replica.sh setup-master --config /etc/ansible-tower-db/db-replication.conf
/opt/ansible-tower-db/scripts/db-replication-master-to-replica.sh setup-replica  --config /etc/ansible-tower-db/db-replication.conf
/opt/ansible-tower-db/scripts/db-replication-master-to-replica.sh status        --config /etc/ansible-tower-db/db-replication.conf

# Backups
export PGPASSWORD='<password>'
/opt/ansible-tower-db/scripts/db-backup-schedule.sh daily        --config /etc/ansible-tower-db/db-backup.conf
/opt/ansible-tower-db/scripts/db-backup-schedule.sh weekly       --config /etc/ansible-tower-db/db-backup.conf
/opt/ansible-tower-db/scripts/db-backup-schedule.sh install-cron --config /etc/ansible-tower-db/db-backup.conf
```

## Further reading

- [Replication and manual swing runbook](docs/01-database-replication-swing-manual.md)
- [Backup schedule and restore guide](docs/02-database-backup-schedule.md)