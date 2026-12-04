#!/bin/bash

# tests/verify_security.sh
# End-to-end security & data-integrity verification against the REAL modules

set -e

REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
TEST_DIR="$(mktemp -d)"
trap 'rm -rf "$TEST_DIR"' EXIT

# Prepare isolated suite copy
mkdir -p "$TEST_DIR/suite/modules" "$TEST_DIR/suite/config" "$TEST_DIR/bin"
cp -r "$REPO_DIR/modules/"* "$TEST_DIR/suite/modules/"
chmod +x "$TEST_DIR/suite/modules/"*.sh

export PATH="$TEST_DIR/bin:$PATH"

get_perms() {
    if stat -c "%a" "$1" >/dev/null 2>&1; then
        stat -c "%a" "$1"
    else
        stat -f "%Lp" "$1"
    fi
}

# 1. Verify Setup.sh save_config permissions (600)
verify_setup_save_config() {
    echo "Verifying Setup.sh save_config..."
    export SUITE_DIR="$TEST_DIR/suite"
    export CONFIG_FILE="$TEST_DIR/suite/config/pgSQL_SwissKnife.conf"
    source "$TEST_DIR/suite/modules/Setup.sh"

    PROFILES_NAME=("Prod/Evil")
    PROFILES_HOST=("localhost")
    PROFILES_PORT=("5432")
    PROFILES_ADMIN=("postgres")
    PROFILES_DATA_DIR=("")
    PROFILES_PSQL_VERS=("")

    save_config > /dev/null

    local perms
    perms="$(get_perms "$CONFIG_FILE")"
    if [[ "$perms" != "600" ]]; then
        echo "[FAIL]: CONFIG_FILE created with $perms (expected 600)"
        exit 1
    fi
    echo "[PASS]: Setup.sh CONFIG_FILE created with 600"
}

# 2. Verify REAL Security.sh: 600 perms, sanitized filename, no passwd hash leak, pg_stat_ssl, fails on conn error
verify_security_module() {
    echo "Verifying Security.sh..."
    local PSQL_LOG="$TEST_DIR/sec_psql.log"
    local FAIL_FLAG="$TEST_DIR/sec_fail"

    cat << EOF > "$TEST_DIR/bin/psql"
#!/bin/bash
echo "\$*" >> "$PSQL_LOG"
if [[ -f "$FAIL_FLAG" ]]; then
    echo "psql: error: connection refused" >&2
    exit 2
fi
if [[ "\$*" == *"SELECT rolsuper FROM pg_roles"* ]]; then
    echo "t"
    exit 0
fi
if [[ "\$*" == *"pg_stat_ssl"* ]]; then
    echo "true"
    exit 0
fi
if [[ "\$*" == *"rolpassword IS NULL"* || "\$*" == *"LIKE 'md5%'"* || "\$*" == *"pg_hba_file_rules"* ]]; then
    exit 0
fi
echo "mock_result"
exit 0
EOF
    chmod +x "$TEST_DIR/bin/psql"

    # Case A: Connection failure MUST fail with non-zero exit and create NO report
    touch "$FAIL_FLAG"
    if TARGET_PROFILE_IDX=0 bash "$TEST_DIR/suite/modules/Security.sh" >/dev/null 2>&1; then
        echo "[FAIL]: Security.sh should have exited non-zero on connection failure"
        exit 1
    fi
    rm -f "$FAIL_FLAG"
    if [[ -n "$(find "$TEST_DIR/suite/audits" -name "Audit_*.txt" 2>/dev/null)" ]]; then
        echo "[FAIL]: Security.sh created a report despite connection failure"
        exit 1
    fi

    # Case B: Successful run with unsafe profile name "Prod/Evil"
    : > "$PSQL_LOG"
    TARGET_PROFILE_IDX=0 bash "$TEST_DIR/suite/modules/Security.sh" >/dev/null

    local REPORT
    REPORT="$(find "$TEST_DIR/suite/audits" -maxdepth 1 -name "Audit_ProdEvil_*.txt" | head -n 1)"
    if [[ -z "$REPORT" || ! -f "$REPORT" ]]; then
        echo "[FAIL]: Sanitized audit report not found in audits/"
        ls -la "$TEST_DIR/suite/audits"
        exit 1
    fi

    local perms
    perms="$(get_perms "$REPORT")"
    if [[ "$perms" != "600" ]]; then
        echo "[FAIL]: Audit report perms $perms (expected 600)"
        exit 1
    fi

    # Ensure raw password hashes are NOT selected, pg_shadow.usecreaterole is NOT used, and ssl_is_used() is NOT called
    if grep -qE "usecreaterole|rolcanlogin,[[:space:]]*rolpassword[[:space:]]+FROM" "$PSQL_LOG"; then
        echo "[FAIL]: Security.sh uses invalid usecreaterole or selects raw password hashes!"
        exit 1
    fi
    if grep -q "ssl_is_used" "$PSQL_LOG"; then
        echo "[FAIL]: Security.sh still calls optional ssl_is_used() instead of pg_stat_ssl!"
        exit 1
    fi
    if ! grep -q "pg_stat_ssl" "$PSQL_LOG"; then
        echo "[FAIL]: Security.sh did not query pg_stat_ssl!"
        exit 1
    fi
    if ! grep -q "pg_hba_file_rules" "$PSQL_LOG"; then
        echo "[FAIL]: Security.sh did not check pg_hba_file_rules for trust rules!"
        exit 1
    fi
    echo "[PASS]: Security.sh verified (600 perms, sanitized path, no hash leak, pg_stat_ssl, pg_hba_file_rules, error propagation)"
}

# 3. Verify REAL Backup.sh: 600 perms, deletes failed dump, exits non-zero on failure, safe per-DB retention
verify_backup_module() {
    echo "Verifying Backup.sh..."
    local DUMP_FAIL="$TEST_DIR/dump_fail"

    cat << 'EOF' > "$TEST_DIR/bin/psql"
#!/bin/bash
if [[ "$*" == *"SELECT datname FROM pg_database"* ]]; then
    echo "db1"
    exit 0
fi
exit 0
EOF
    cat << EOF > "$TEST_DIR/bin/pg_dump"
#!/bin/bash
if [[ -f "$DUMP_FAIL" ]]; then
    echo "simulated pg_dump error" >&2
    exit 1
fi
echo "VALID DUMP"
exit 0
EOF
    cat << 'EOF' > "$TEST_DIR/bin/gzip"
#!/bin/bash
cat
exit 0
EOF
    chmod +x "$TEST_DIR/bin/psql" "$TEST_DIR/bin/pg_dump" "$TEST_DIR/bin/gzip"

    # Case A: Failed pg_dump MUST exit non-zero and NOT leave empty dump file
    touch "$DUMP_FAIL"
    if TARGET_PROFILE_IDX=0 bash "$TEST_DIR/suite/modules/Backup.sh" >/dev/null 2>&1; then
        echo "[FAIL]: Backup.sh exited 0 despite pg_dump failure!"
        exit 1
    fi
    rm -f "$DUMP_FAIL"
    local LEFTOVER
    LEFTOVER="$(find "$TEST_DIR/suite/backups/ProdEvil" -type f -name "*.sql*" 2>/dev/null | wc -l)"
    if [[ "$LEFTOVER" -ne 0 ]]; then
        echo "[FAIL]: Backup.sh left $LEFTOVER corrupt/empty dump file(s) after failure!"
        exit 1
    fi

    # Case B: Per-DB retention keeps at least MIN_COPIES=2 even when all older files are >30 days old
    mkdir -p "$TEST_DIR/suite/backups/ProdEvil"
    touch -d "40 days ago" "$TEST_DIR/suite/backups/ProdEvil/20200101_0100_db1.sql.gz"
    touch -d "39 days ago" "$TEST_DIR/suite/backups/ProdEvil/20200102_0100_db1.sql.gz"
    touch -d "38 days ago" "$TEST_DIR/suite/backups/ProdEvil/20200103_0100_db1.sql.gz"
    # Unrelated DB files, INCLUDING suffix-colliding name 'my_db1' (must NOT match 'db1'!)
    touch -d "40 days ago" "$TEST_DIR/suite/backups/ProdEvil/20200101_0100_otherdb.sql.gz"
    touch -d "40 days ago" "$TEST_DIR/suite/backups/ProdEvil/20200101_0100_my_db1.sql.gz"

    TARGET_PROFILE_IDX=0 MIN_COPIES=2 RETENTION_DAYS=30 bash "$TEST_DIR/suite/modules/Backup.sh" >/dev/null

    local DB1_COUNT
    DB1_COUNT="$(find "$TEST_DIR/suite/backups/ProdEvil" -type f -name "[0-9]*_db1.sql.gz" | grep -v "my_db1" | wc -l)"
    if [[ "$DB1_COUNT" -ne 2 ]]; then
        echo "[FAIL]: Expected exactly 2 retained copies for db1, got $DB1_COUNT"
        ls -la "$TEST_DIR/suite/backups/ProdEvil"
        exit 1
    fi
    if [[ ! -f "$TEST_DIR/suite/backups/ProdEvil/20200101_0100_otherdb.sql.gz" ]]; then
        echo "[FAIL]: Unrelated database backup was deleted!"
        exit 1
    fi
    if [[ ! -f "$TEST_DIR/suite/backups/ProdEvil/20200101_0100_my_db1.sql.gz" ]]; then
        echo "[FAIL]: Suffix-colliding database backup (my_db1) was erroneously deleted by db1 retention!"
        exit 1
    fi

    local NEWEST_DUMP perms
    NEWEST_DUMP="$(find "$TEST_DIR/suite/backups/ProdEvil" -type f -name "*_db1.sql.gz" | sort | tail -n 1)"
    perms="$(get_perms "$NEWEST_DUMP")"
    if [[ "$perms" != "600" ]]; then
        echo "[FAIL]: Backup dump perms $perms (expected 600)"
        exit 1
    fi
    echo "[PASS]: Backup.sh verified (600 perms, failure cleanup & exit code, per-DB retention)"
}

verify_setup_save_config
verify_security_module
verify_backup_module

echo "All security verifications passed!"
