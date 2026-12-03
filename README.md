# PostgreSQL SwissKnife

A comprehensive Bash suite for managing PostgreSQL instances.
Designed for **User-Space** usage (no root) and **Systemd** automation.

## Features

* **Multi-Profile Management**: Manage local or remote instances (including per-profile PostgreSQL binary paths) via a centralized interface.
* **Zero-Root Architecture**: Runs entirely as a standard user (supports `systemd --user`).
* **Automated Backups**: Parallel dumps, optional `gzip` compression, and safe per-database retention policies.
* **Maintenance**: Auto-detection of missing Primary Keys and Bloat (`VACUUM ANALYZE`).
* **Security Audits**: Checks superusers, NULL passwords, SSL status, and critical server settings (without leaking password hashes).
* **Performance Monitor**: Real-time snapshot of Cache Hit Ratio (heap + index), Active Connections, Slow Queries, and DB Size.
* **Systemd Integration**: Schedule automated backups and maintenance with `OnCalendar` validation.

## Installation

1.  Clone the repository:
    ```bash
    git clone https://github.com/viruslox/pgSQL_SwissKnife.git
    cd pgSQL_SwissKnife
    ```

2.  Run the main menu to set up a profile:
    ```bash
    ./pgSQL_SwissKnife.sh
    ```
    Select **1. Setup & Profile Management** to add connection details or initialize a new local instance.

## Usage

### Main Menu
The primary entry point is `pgSQL_SwissKnife.sh`:

```bash
./pgSQL_SwissKnife.sh
```

From here, you can access all modules:
*   **Setup & Profile Management**: Configure profiles (edit/add/delete), initialize local instances, create databases and users.
*   **Backup Strategy**: Run parallel backups with per-database retention (`RETENTION_DAYS`, default `30`; `MIN_COPIES`, default `5`).
*   **Maintenance Tasks**: Run missing-PK and dead-tuple `VACUUM ANALYZE` checks (`DEAD_TUPLE_RATIO`, default `0.1`).
*   **Performance Monitor**: View live metrics for a target database (`TARGET_DB_NAME` for automation).
*   **Security Audit**: Generate `0600` security audit reports.
*   **Systemd Integration**: Schedule automated tasks.

### Updating
To update the tool to the latest version:

```bash
./pgSQL_SwissKnife.sh update
```

### Automation (Systemd & Non-Interactive Mode)
To schedule Backups or Maintenance automatically:

1.  Launch the main menu: `./pgSQL_SwissKnife.sh`
2.  Select **6. Systemd Integration**.
3.  Choose a profile and configure the schedule (e.g., `daily`, `weekly`).
4.  For remote or password-authenticated profiles, configure `~/.pgpass` (`chmod 600 ~/.pgpass`) so unattended jobs can authenticate without a prompt.
5.  Verify active timers:
    ```bash
    systemctl --user list-timers
    ```

Modules can also be run non-interactively by setting `TARGET_PROFILE_IDX`:
```bash
TARGET_PROFILE_IDX=0 ./modules/Backup.sh
TARGET_PROFILE_IDX=0 ./modules/Maintenance.sh
TARGET_PROFILE_IDX=0 TARGET_DB_NAME=mydb ./modules/Performance.sh
```

## Running Tests
```bash
./tests/run_tests.sh
```

## Requirements
*   `bash` (4.0+)
*   `postgresql-client` (`psql`, `pg_dump`, `vacuumdb`, `createdb`)
*   `postgresql` server binaries (`initdb`, `pg_ctl`) — only required for local instance management in `Setup.sh`
*   Standard utilities: `awk`, `find`, `xargs`, `tar`, `gzip` (optional, for compressed backups), `git` (for self-update)
*   `systemd` (for automation features)

## Directory Structure
*   `~/.config/systemd/user/`: Systemd user service and timer files.
*   `config/`: Configuration files (`pgSQL_SwissKnife.conf`, created after setup).
*   `backups/`: Backup destination (organized by sanitized profile name).
*   `logs/`: Application and PostgreSQL startup logs.
*   `audits/`: Security audit reports.
