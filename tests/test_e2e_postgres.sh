#!/bin/bash

# tests/test_e2e_postgres.sh
# End-to-end integration test against a real throwaway PostgreSQL instance.
# Gracefully skips if PostgreSQL server binaries (initdb/pg_ctl) are not installed.

set -e

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# Locate PostgreSQL server binaries
PG_BIN_DIR=""
if command -v initdb >/dev/null 2>&1 && command -v pg_ctl >/dev/null 2>&1 && command -v psql >/dev/null 2>&1; then
    PG_BIN_DIR="$(dirname "$(command -v initdb)")"
else
    for d in /usr/lib/postgresql/*/bin /usr/pgsql-*/bin; do
        if [[ -x "$d/initdb" && -x "$d/pg_ctl" && -x "$d/psql" ]]; then
            PG_BIN_DIR="$d"
        fi
    done
fi

if [[ -z "$PG_BIN_DIR" ]]; then
    echo "[SKIP]: PostgreSQL server binaries (initdb/pg_ctl) not installed; skipping E2E test."
    exit 0
fi

# initdb cannot run as root
if [[ $EUID -eq 0 ]]; then
    echo "[SKIP]: Running as root; skipping real PostgreSQL E2E test."
    exit 0
fi

echo "Running real PostgreSQL E2E test using binaries in $PG_BIN_DIR..."

TEST_DIR="$(mktemp -d)"
PG_PORT=$((54300 + ($$ % 500)))
PG_ADMIN="$(id -un)"

cleanup() {
    if [[ -d "$TEST_DIR/data" && -f "$TEST_DIR/data/postmaster.pid" ]]; then
        "$PG_BIN_DIR/pg_ctl" -D "$TEST_DIR/data" -m immediate stop >/dev/null 2>&1 || true
    fi
    rm -rf "$TEST_DIR"
}
trap cleanup EXIT

mkdir -p "$TEST_DIR/config"
cp -r "$REPO_DIR/modules" "$TEST_DIR/"

export SUITE_DIR="$TEST_DIR"
export CONFIG_FILE="$TEST_DIR/config/pgSQL_SwissKnife.conf"

# 1. Test Setup.sh: create_instance + save_config
(
    source "$TEST_DIR/modules/Setup.sh"
    PROFILES_NAME=("e2e_profile")
    PROFILES_HOST=("localhost")
    PROFILES_PORT=("$PG_PORT")
    PROFILES_ADMIN=("$PG_ADMIN")
    PROFILES_DATA_DIR=("$TEST_DIR/data")
    PROFILES_PSQL_VERS=("$PG_BIN_DIR")
    save_config >/dev/null

    TARGET_PROFILE_IDX=0
    create_instance </dev/null >/dev/null
)

if [[ ! -f "$TEST_DIR/data/postgresql.conf" ]]; then
    echo "FAILED: create_instance did not initialize postgresql.conf"
    exit 1
fi
if [[ -d "$TEST_DIR/data/var" || -d "$TEST_DIR/data/run" || -d "$TEST_DIR/data/tmp" ]]; then
    echo "FAILED: create_instance created dead var/run/tmp directories"
    exit 1
fi

# Start the real PostgreSQL server
"$PG_BIN_DIR/pg_ctl" -D "$TEST_DIR/data" -l "$TEST_DIR/pg_server.log" -w start >/dev/null
echo "PASS: Real PostgreSQL instance initialized and started on port $PG_PORT"

# 2. Test Setup.sh: create_database (new + dump & recreate)
(
    source "$TEST_DIR/modules/Setup.sh"
    load_config
    BACKUP_DIR="$TEST_DIR/purged"
    TARGET_PROFILE_IDX=0

    printf '\napp\n' | create_database >/dev/null
    printf '\napp\n1\n' | create_database >/dev/null
    printf '\nmy_app\n' | create_database >/dev/null
)

if [[ -z "$(find "$TEST_DIR/purged" -name "app_pre_drop_*.sql")" ]]; then
    echo "FAILED: Dump before drop was not created in create_database"
    exit 1
fi
echo "PASS: create_database (new + dump & recreate) verified"

# Create a non-connectable DB and test tables for Maintenance / Grants
PSQL_ADMIN=("$PG_BIN_DIR/psql" -h "$TEST_DIR/data" -p "$PG_PORT" -U "$PG_ADMIN" -X -q -v ON_ERROR_STOP=1)
"${PSQL_ADMIN[@]}" -d postgres -c "CREATE DATABASE noconn" -c "ALTER DATABASE noconn ALLOW_CONNECTIONS false"
"${PSQL_ADMIN[@]}" -d app \
    -c "CREATE TABLE public.existing_tbl(id int PRIMARY KEY)" \
    -c "INSERT INTO public.existing_tbl VALUES (1)" \
    -c "CREATE TABLE public.nopk(x int)" \
    -c "CREATE SCHEMA s2" \
    -c "CREATE TABLE s2.nopk(x int PRIMARY KEY)" \
    -c 'CREATE TABLE s2."MixedCase"(id int PRIMARY KEY)' \
    -c 'INSERT INTO s2."MixedCase" SELECT generate_series(1, 500)' \
    -c 'DELETE FROM s2."MixedCase" WHERE id <= 400'
"${PSQL_ADMIN[@]}" -d app -c "SELECT pg_stat_force_next_flush()" >/dev/null 2>&1 || true
sleep 1

# 3. Test Setup.sh: create_user with single quote & backslash in password + Read-Write grants
TEST_PASS="p'w\\secret"
(
    source "$TEST_DIR/modules/Setup.sh"
    load_config
    TARGET_PROFILE_IDX=0
    printf '\nAppUser\n%s\ny\napp\n1\n' "$TEST_PASS" | create_user >/dev/null
)

# Verify the created user can actually log in via TCP scram-sha-256, read existing_tbl, and create a new table
CNT="$(PGPASSWORD="$TEST_PASS" "$PG_BIN_DIR/psql" -h 127.0.0.1 -p "$PG_PORT" -U AppUser -d app -XtAc "SELECT count(*) FROM public.existing_tbl")"
if [[ "$CNT" != "1" ]]; then
    echo "FAILED: AppUser could not authenticate with quote/backslash password or read existing_tbl (got '$CNT')"
    exit 1
fi
PGPASSWORD="$TEST_PASS" "$PG_BIN_DIR/psql" -h 127.0.0.1 -p "$PG_PORT" -U AppUser -d app -Xq -v ON_ERROR_STOP=1 -c "CREATE TABLE public.user_tbl(id int PRIMARY KEY)"
echo "PASS: create_user password escaping (p'w\\secret) and Read-Write grants verified via real TCP login"

# 4. Test Backup.sh: skips noconn DB, succeeds with exit 0, and retention for 'app' does NOT delete 'my_app'
mkdir -p "$TEST_DIR/backups/e2eprofile"
touch -d "45 days ago" "$TEST_DIR/backups/e2eprofile/20200101_0100_my_app.sql.gz"
touch -d "44 days ago" "$TEST_DIR/backups/e2eprofile/20200102_0100_my_app.sql.gz"
touch -d "50 days ago" "$TEST_DIR/backups/e2eprofile/20200101_0100_app.sql.gz"
touch -d "49 days ago" "$TEST_DIR/backups/e2eprofile/20200102_0100_app.sql.gz"

TARGET_PROFILE_IDX=0 MIN_COPIES=2 RETENTION_DAYS=30 bash "$TEST_DIR/modules/Backup.sh" </dev/null >/dev/null

# Verify 'app' has 2 files (newest + 20200102) and 'my_app' kept its 2 copies (not wiped by 'app'!)
APP_FILES="$(find "$TEST_DIR/backups/e2eprofile" -maxdepth 1 -type f -name "[0-9]*_app.sql*" | grep -v "_my_app" | wc -l)"
MYAPP_FILES="$(find "$TEST_DIR/backups/e2eprofile" -maxdepth 1 -type f -name "[0-9]*_my_app.sql*" | wc -l)"
if [[ "$APP_FILES" -ne 2 || "$MYAPP_FILES" -ne 2 ]]; then
    echo "FAILED: Retention count mismatch (app=$APP_FILES, my_app=$MYAPP_FILES; expected 2 each)"
    ls -la "$TEST_DIR/backups/e2eprofile"
    exit 1
fi
echo "PASS: Backup.sh verified (skipped noconn DB, zero collision between app and my_app)"

# 5. Test Maintenance.sh: detects public.nopk (not masked by s2.nopk), vacuums s2."MixedCase", skips noconn
MAINT_OUT="$(TARGET_PROFILE_IDX=0 MIN_DEAD_TUPLES=50 bash "$TEST_DIR/modules/Maintenance.sh" </dev/null 2>&1)"
if [[ "$MAINT_OUT" != *"public.nopk"* ]]; then
    echo "FAILED: Maintenance.sh did not detect public.nopk"
    echo "$MAINT_OUT"
    exit 1
fi
if [[ "$MAINT_OUT" != *'s2."MixedCase"'* ]]; then
    echo "FAILED: Maintenance.sh did not vacuum s2.\"MixedCase\""
    echo "$MAINT_OUT"
    exit 1
fi
echo "PASS: Maintenance.sh verified (schema-aware PK check + quoted schema VACUUM + skips noconn)"

# 6. Test Performance.sh
PERF_OUT="$(TARGET_PROFILE_IDX=0 TARGET_DB_NAME=app bash "$TEST_DIR/modules/Performance.sh" </dev/null 2>&1)"
if [[ "$PERF_OUT" != *"Hit Ratio:"* || "$PERF_OUT" != *"| Total:"* ]]; then
    echo "FAILED: Performance.sh output missing expected metrics"
    echo "$PERF_OUT"
    exit 1
fi
echo "PASS: Performance.sh verified"

# 7. Test Security.sh (MUST exit 0 — no pg_shadow.usecreaterole error!)
TARGET_PROFILE_IDX=0 bash "$TEST_DIR/modules/Security.sh" </dev/null >/dev/null
REPORT="$(find "$TEST_DIR/audits" -maxdepth 1 -name "Audit_e2eprofile_*.txt" | head -n 1)"
if [[ -z "$REPORT" || ! -f "$REPORT" ]]; then
    echo "FAILED: Security.sh did not generate audit report"
    exit 1
fi
if grep -q "ERROR:" "$REPORT"; then
    echo "FAILED: Security.sh report contains SQL errors:"
    cat "$REPORT"
    exit 1
fi
if ! grep -Fq "SSL Active: N/A (local Unix socket connection)" "$REPORT"; then
    echo "FAILED: Security.sh did not report Unix socket SSL status clearly"
    cat "$REPORT"
    exit 1
fi
if ! grep -Fq "pg_hba.conf 'trust' Authentication Rules" "$REPORT"; then
    echo "FAILED: Security.sh did not include pg_hba.conf trust check"
    cat "$REPORT"
    exit 1
fi
echo "PASS: Security.sh verified against real PostgreSQL with zero SQL errors"

echo "ALL REAL POSTGRESQL E2E TESTS PASSED!"
exit 0
