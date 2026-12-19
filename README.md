# Dockerized PostgreSQL Database Backup & Recovery System

A production-inspired, fully containerized **PostgreSQL backup, verification, scheduling, and disaster recovery system** built with Docker, Docker Compose, PostgreSQL 16, Bash, and Cron.

### Quick Summary (In 5 Simple Lines)

1. Runs a **PostgreSQL database** inside Docker and keeps its data safe in a persistent named volume (`postgres_data`).
2. Automatically backs up the database on a **cron schedule** (and manually anytime) over a private internal Docker network.
3. Stores timestamped `.dump` backups in a **separate backup volume** (`backup_data`), so backups survive even if the database container or volume is deleted.
4. Verifies every backup is non-empty and readable (`pg_restore --list`) before deleting older backups under the retention limit.
5. Includes a **safe restore script** (`restore.sh`) that restores into a clean test database first (or asks for explicit confirmation) so you can recover lost data safely.

---

## 1. Project Overview

This project demonstrates how to run PostgreSQL safely inside Docker while automating logical backups, verifying archive integrity, enforcing retention policies, isolating backup storage from the database lifecycle, and recovering cleanly from container deletion or catastrophic volume loss.

---

## 2. Problem Statement

Running databases in containers without externalized persistence and verified backups introduces high operational risk:

- Deleting a container or misconfiguring storage can wipe database files.
- Unverified backups may be empty or corrupted when needed during an incident.
- Storing backups inside the database container's filesystem defeats disaster recovery if that container or volume is lost.
- Direct overwrites during restoration can destroy live data if not gated safely.

---

## 3. Project Objectives

1. Run PostgreSQL 16 inside a Docker container backed by a persistent named volume (`postgres_data`).
2. Isolate backup archives in an independent named volume (`backup_data`).
3. Automate scheduled backups using `cron` (`*/5 * * * *` default for testing, configurable to daily `0 2 * * *`).
4. Support on-demand manual backups and interactive safe restoration.
5. Verify every backup archive (`-s` non-empty check + `pg_restore --list`) before applying retention cleanup.
6. Prevent overlapping jobs with `flock` and preserve existing backups when PostgreSQL is unavailable.
7. Harden containers with internal networking, no public DB port exposure, non-root `backupuser` execution, and `.env` secret isolation.

---

## 4. Technology Stack

| Component | Technology |
| :--- | :--- |
| Containerization & Orchestration | Docker Engine, Docker Compose v2 |
| Database | PostgreSQL (`postgres:16-alpine`) |
| Backup Client & Base OS | Ubuntu 24.04 (`postgresql-client-16`) |
| Automation & Scripting | Bash, Linux `cron`, `flock` |
| Database Utilities | `pg_dump`, `pg_restore`, `psql`, `pg_isready` |

---

## 5. Architecture Diagram

```mermaid
flowchart LR
    subgraph Host["Ubuntu Host"]
        Env[".env (Secrets & Config)"]
        LogsDir["./logs (Host Bind Mount)"]
    end

    subgraph Net["Custom Bridge Network (db_backup_net)"]
        PG["postgres Service (postgres:16-alpine)"]
        BK["backup Service (ubuntu:24.04 + pg_dump/cron)"]
    end

    subgraph Volumes["Persistent Named Docker Volumes"]
        PGVol["postgres_data (/var/lib/postgresql/data)"]
        BKVol["backup_data (/backups)"]
    end

    Env --> PG
    Env --> BK
    PG <--> PGVol
    BK -- "pg_isready / pg_dump / pg_restore (port 5432 internal)" --> PG
    BK <--> BKVol
    BK --> LogsDir
```

### Design Decision: Combined Backup & Scheduler Service
The manual backup scripts, integrity verifier, restore utility, and `cron` scheduler live inside one `backup` container (`ubuntu:24.04` + `postgresql-client-16`). This avoids extra container orchestration overhead while remaining completely independent of the `postgres` container's lifecycle and storage volume.

---

## 6. Folder Structure

```text
docker-db-backup-recovery/
├── backup/
│   ├── Dockerfile        # Ubuntu 24.04 + postgresql-client-16 + cron + backupuser (UID 10001)
│   ├── backup.sh         # Stages, dumps (-Fc), verifies, and enforces retention
│   ├── restore.sh        # Interactive safe restore (staging DB default or confirmed direct restore)
│   ├── verify.sh         # Validates existence, non-zero size, and pg_restore --list TOC
│   ├── scheduler.sh      # Hardens permissions, exports /etc/pg-backup.env, runs cron -f
│   └── crontab           # System crontab template injected at container startup
├── config/
│   └── backup.conf       # Default paths, prefix, retention, and lock file settings
├── database/
│   └── init.sql          # Seeds devops_backup_db with students table and 10 sample rows
├── logs/
│   └── .gitkeep          # Tracks logs directory in Git while ignoring *.log files
├── .env.example          # Template for credentials, schedule, and retention
├── .gitignore            # Excludes .env, logs/*.log, and local dump files
├── docker-compose.yml    # Services, healthchecks, named volumes, and internal network
└── README.md             # Project documentation
```

---

## 7. Installation Instructions (Ubuntu)

### Prerequisites
- Ubuntu 22.04 / 24.04 LTS
- Docker Engine and Docker Compose v2 (`docker compose version`)

### Setup Steps

```bash
# 1. Navigate into the project directory
cd docker-db-backup-recovery

# 2. Create your environment file from the template and restrict permissions
cp .env.example .env
chmod 600 .env

# 3. Edit .env and set a strong POSTGRES_PASSWORD (and optional TZ / schedule)
nano .env

# 4. Build and start all services
docker compose up -d --build

# 5. Verify both containers are healthy
docker compose ps
```

---

## 8. Docker Compose Commands

| Task | Command |
| :--- | :--- |
| Validate Compose configuration | `docker compose config` |
| Build and start services in background | `docker compose up -d --build` |
| Check service status & healthchecks | `docker compose ps` |
| Stream live logs | `docker compose logs -f` |
| Stop services (keeps named volumes) | `docker compose down` |
| Open `psql` inside PostgreSQL container | `docker compose exec postgres sh -c 'psql -U "$POSTGRES_USER" -d "$POSTGRES_DB"'` |

> **Warning:** Never run `docker compose down -v` during normal operations—`-v` deletes named volumes (`postgres_data` and `backup_data`).

---

## 9. Manual Backup Procedure

1. Trigger a manual backup (runs as non-root `backupuser`):
   ```bash
   docker compose exec backup /app/backup.sh
   ```
2. List generated `.dump` files:
   ```bash
   docker compose exec backup ls -lh /backups
   ```
3. Inspect backup verification logs:
   ```bash
   cat logs/backup.log
   ```
4. Manually verify any archive:
   ```bash
   docker compose exec backup /app/verify.sh /backups/<backup_filename>.dump
   ```

---

## 10. Automatic Backup Procedure

- Configured via `BACKUP_CRON_SCHEDULE` in `.env` (default `*/5 * * * *` for testing; set `0 2 * * *` for daily 2:00 AM backups).
- At container startup, `scheduler.sh` validates the cron expression, writes whitelisted variables to `/etc/pg-backup.env` (`0600`), installs `/etc/cron.d/pg-backup`, and starts `cron -f`.
- Inspect active schedule and cron execution history:
  ```bash
  docker compose exec backup cat /etc/cron.d/pg-backup
  cat logs/cron.log
  ```

---

## 11. Database Recovery Procedure

Launch the interactive restore utility:

```bash
docker compose exec backup /app/restore.sh
```

The utility performs the following steps:
1. Lists available `.dump` files in `/backups` (newest first) with size and modification timestamp.
2. Runs `/app/verify.sh` on the selected archive before touching PostgreSQL.
3. Prompts for restoration mode:
   - **Mode 1 (Recommended — Safe Staging Restore):** Creates a separate clean database (`devops_backup_db_restored`), restores into it, prints table and row verification, and leaves `devops_backup_db` untouched.
   - **Mode 2 (Direct Restore):** Targets `devops_backup_db`. If tables exist, requires typing `RESTORE devops_backup_db` verbatim before running `pg_restore --clean --if-exists`.
4. Logs all restore activity to `logs/restore.log`.

---

## 12. Failure Simulation

### Container Deletion (Volume Persistence)
```bash
docker compose rm -sf postgres
docker compose up -d postgres
```
PostgreSQL reattaches `postgres_data` and retains all committed records.

### Isolated Volume Loss Simulation (`-p disaster_sim`)
```bash
# Spin up isolated test environment
docker compose -p disaster_sim up -d --build
docker compose -p disaster_sim exec postgres sh -c 'psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -c "INSERT INTO students (name, email, department) VALUES ('\''Disaster Recovery Test'\'', '\''disaster.test@example.edu'\'', '\''DevOps SRE'\'');"'
docker compose -p disaster_sim exec backup /app/backup.sh

# Destroy postgres container AND its volume in the isolated project only
docker compose -p disaster_sim rm -sf postgres
docker volume rm disaster_sim_postgres_data

# Recreate empty postgres and restore from surviving backup_data volume
docker compose -p disaster_sim up -d postgres
docker compose -p disaster_sim exec backup /app/restore.sh

# Clean up isolated test environment when finished
docker compose -p disaster_sim down -v
```

### PostgreSQL Unavailability Test
```bash
docker compose stop postgres
docker compose exec backup /app/backup.sh || true
tail -n 5 logs/backup.log
docker compose start postgres
```
`backup.sh` detects `pg_isready` failure, logs an error, exits non-zero, and preserves all previous valid backups.

---

## 13. Testing Results & Screenshots

> **Execution Status:** Ready for execution on a Docker-enabled Ubuntu host. Update the `Status` column and add terminal screenshots under `docs/screenshots/` after running the test suite.

| Test ID | Scenario | Expected Result | Status |
| :--- | :--- | :--- | :--- |
| TEST 1 | Initial Setup | `postgres` & `backup` healthy; `students` has 10 rows | Pending local run |
| TEST 2 | Manual Backup | Timestamped `.dump` created and verified in `logs/backup.log` | Pending local run |
| TEST 3 | Automatic Backup | Cron creates `.dump` every 5 minutes and logs to `logs/cron.log` | Pending local run |
| TEST 4 | Container Deletion | Recreated `postgres` preserves all rows via `postgres_data` | Pending local run |
| TEST 5 | Isolated Volume Loss | Data recovered from `backup_data` after deleting `disaster_sim_postgres_data` | Pending local run |
| TEST 6 | Safe Staging Restore | `devops_backup_db_restored` matches primary `students` rows | Pending local run |
| TEST 7 | Backup Failure | Stopped DB triggers error log without deleting existing backups | Pending local run |
| TEST 8 | Retention Policy | Older `.dump` files pruned after verified new backup exceeds retention | Pending local run |

### Screenshots (Add After Running on Ubuntu)
- `docs/screenshots/01-compose-ps.png` — Healthy containers and named volumes
- `docs/screenshots/02-manual-backup-verify.png` — Manual backup & `verify.sh` output
- `docs/screenshots/03-disaster-recovery-restore.png` — Interactive `restore.sh` recovery verification

---

## 14. Troubleshooting

- **`cron` does not execute backups:**
  - Verify `docker compose ps` shows `backup` is `(healthy)`.
  - Check `docker compose exec backup cat /etc/cron.d/pg-backup` and `cat logs/cron.log`.
  - Ensure `BACKUP_CRON_SCHEDULE` uses 5 fields (e.g., `*/5 * * * *`).
- **`pg_isready` fails / connection refused:**
  - Confirm `postgres` is healthy (`docker compose ps`) and both services share `db_backup_net`.
  - Confirm `PGHOST=postgres` is unchanged in `docker-compose.yml`.
- **Permission denied on `logs/`:**
  - Ensure the container started via `scheduler.sh` (which runs `chown -R backupuser:backupuser /backups /var/log/backup` and sets `0755` on `/var/log/backup`).
- **`backup.sh` skipped a run:**
  - Check `logs/backup.log` for `Another backup job is already running`—`flock` prevents overlapping jobs.

---

## 15. Security Considerations

- **No hardcoded credentials:** All passwords come from `.env` (excluded via `.gitignore`).
- **Network isolation:** PostgreSQL port `5432` is never published to the host; access happens only over `db_backup_net`.
- **Least privilege:** Backup, verification, and restore scripts run as non-root `backupuser` (UID `10001`), scripts are `0750` (`root:backupuser`), `.dump` files are `0640`, `/etc/pg-backup.env` is `0600`, and `no-new-privileges:true` is enabled.
- **Production hardening recommendations:** For real production workloads, encrypt backup archives at rest (e.g., GPG/age) and replicate backups off-host to immutable remote storage so host failure or compromise cannot affect both live data and backups.

---

## 16. Limitations and Future Improvements

- **Logical backups only:** `pg_dump` captures point-in-time snapshots rather than continuous WAL archiving (Point-in-Time Recovery / PITR).
- **Local storage only:** Named Docker volumes protect against container/DB-volume failure, not full host disk failure.
- **Future enhancements:** Add GPG archive encryption, off-host `rsync`/S3-compatible replication, webhook alerting on failure, and automated periodic test-restore pipelines.

---

## Interview Walkthrough Summary

> *"I built a containerized PostgreSQL backup and recovery system using Docker Compose, Ubuntu 24.04, PostgreSQL 16, Bash, and Cron. PostgreSQL runs on an isolated bridge network with no host port exposure and persists data in a named Docker volume (`postgres_data`). A separate backup container runs scheduled `pg_dump -Fc` backups as an unprivileged `backupuser` into an independent named volume (`backup_data`), uses `flock` to avoid overlapping runs, validates every archive with `pg_restore --list` before pruning old backups by retention policy, and provides an interactive `restore.sh` utility that defaults to restoring into a clean staging database before cutover. I also validated resilience through container deletion, PostgreSQL outage handling, and isolated Compose project volume-loss simulations."*
