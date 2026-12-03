#!/bin/bash

# tests/test_create_database.sh

set -e

SETUP_SH="$(dirname "$0")/../modules/Setup.sh"
source "$SETUP_SH"

TEST_DIR="$(mktemp -d)"
trap 'rm -rf "$TEST_DIR"' EXIT

BACKUP_DIR="$TEST_DIR/backups"
MOCK_BIN_DIR="$TEST_DIR/bin"
mkdir -p "$MOCK_BIN_DIR"

PSQL_LOG="$TEST_DIR/psql.log"
CREATEDB_LOG="$TEST_DIR/createdb.log"
PG_DUMP_LOG="$TEST_DIR/pg_dump.log"
PG_DUMP_FAIL_FLAG="$TEST_DIR/pg_dump_fail"

# Mock pg_ctl (simulate running instance)
cat << 'EOF' > "$MOCK_BIN_DIR/pg_ctl"
#!/bin/bash
exit 0
EOF
chmod +x "$MOCK_BIN_DIR/pg_ctl"

# Mock psql
cat << EOF > "$MOCK_BIN_DIR/psql"
#!/bin/bash
echo "\$@" >> "$PSQL_LOG"

if [[ "\$*" == *"SELECT 1 FROM pg_database"* ]]; then
    if [[ "\$*" == *"datname='existing_db'"* ]]; then
        echo "1"
    else
        echo ""
    fi
    exit 0
fi
exit 0
EOF
chmod +x "$MOCK_BIN_DIR/psql"

# Mock createdb
cat << EOF > "$MOCK_BIN_DIR/createdb"
#!/bin/bash
echo "\$@" >> "$CREATEDB_LOG"
exit 0
EOF
chmod +x "$MOCK_BIN_DIR/createdb"

# Mock pg_dump (fails if PG_DUMP_FAIL_FLAG exists)
cat << EOF > "$MOCK_BIN_DIR/pg_dump"
#!/bin/bash
echo "\$@" >> "$PG_DUMP_LOG"
if [[ -f "$PG_DUMP_FAIL_FLAG" ]]; then
    echo "pg_dump simulated error" >&2
    exit 1
fi
echo "-- SQL DUMP"
exit 0
EOF
chmod +x "$MOCK_BIN_DIR/pg_dump"

export PATH="$MOCK_BIN_DIR:$PATH"

DATA_DIR="$TEST_DIR/data"
mkdir -p "$DATA_DIR"
PROFILES_NAME=("TestProfile")
PROFILES_HOST=("localhost")
PROFILES_PORT=("5432")
PROFILES_ADMIN=("postgres")
PROFILES_DATA_DIR=("$DATA_DIR")
PROFILES_PSQL_VERS=("$MOCK_BIN_DIR")
TARGET_PROFILE_IDX=0

run_test_case() {
    local CASE_NAME="$1"
    local INPUTS="$2"

    echo "--------------------------------"
    echo "Running Case: $CASE_NAME"

    : > "$PSQL_LOG"
    : > "$CREATEDB_LOG"
    : > "$PG_DUMP_LOG"

    set +e
    echo -e "$INPUTS" | create_database
    LAST_RET=$?
    set -e
}

# Case 1: Create New Database
run_test_case "New Database" "\nnew_db"
grep -q "new_db" "$CREATEDB_LOG" || { echo "FAILED: createdb not called for new_db"; exit 1; }
if grep -q "DROP DATABASE" "$PSQL_LOG"; then
    echo "FAILED: unexpected DROP DATABASE."
    exit 1
fi

# Case 2: Existing Database - Skip (Option 3)
run_test_case "Existing Database - Skip" "\nexisting_db\n3"
if grep -q "existing_db" "$CREATEDB_LOG" || grep -q "DROP DATABASE" "$PSQL_LOG"; then
    echo "FAILED: database should have been skipped."
    exit 1
fi

# Case 3: Existing Database - Drop and Recreate (Option 2)
run_test_case "Existing Database - Drop" "\nexisting_db\n2"
grep -q 'DROP DATABASE "existing_db"' "$PSQL_LOG" || { echo "FAILED: DROP DATABASE not called"; exit 1; }
grep -q "existing_db" "$CREATEDB_LOG" || { echo "FAILED: createdb not called after drop"; exit 1; }

# Case 4: Existing Database - Dump Fails -> MUST NOT DROP (Data Loss Prevention)
touch "$PG_DUMP_FAIL_FLAG"
run_test_case "Existing Database - Dump Fails (No Drop)" "\nexisting_db\n1"
rm -f "$PG_DUMP_FAIL_FLAG"
if [[ "$LAST_RET" -eq 0 ]]; then
    echo "FAILED: create_database should have failed when pg_dump failed."
    exit 1
fi
if grep -q "DROP DATABASE" "$PSQL_LOG"; then
    echo "FAILED: DROP DATABASE was called despite pg_dump failing!"
    exit 1
fi
echo "SUCCESS: Failed dump aborted DROP DATABASE."

# Case 5: Fallback to psql (createdb missing)
rm "$MOCK_BIN_DIR/createdb"
# Ensure fallback search doesn't pick host createdb by masking PATH for this case
OLD_PATH="$PATH"
export PATH="$MOCK_BIN_DIR:/usr/bin:/bin"
# Point profile directly and disable find_tool_candidates for createdb
find_tool_candidates() { :; }
# Also override command -v check by making createdb non-executable only if host has it
if command -v createdb >/dev/null 2>&1; then
    # Mock get_bin_path to return empty for createdb
    orig_get_bin_path="$(declare -f get_bin_path)"
    get_bin_path() {
        if [[ "$2" == "createdb" ]]; then
            RET_VAL=""
            return 1
        fi
        eval "${orig_get_bin_path/get_bin_path/__orig_get_bin_path}"
        __orig_get_bin_path "$@"
    }
fi
run_test_case "Fallback to psql" "\npsql_db"
export PATH="$OLD_PATH"
grep -q 'CREATE DATABASE "psql_db"' "$PSQL_LOG" || { echo "FAILED: psql CREATE DATABASE not called"; cat "$PSQL_LOG"; exit 1; }
echo "SUCCESS: Fallback to psql worked."

echo "--------------------------------"
echo "ALL TESTS PASSED"
exit 0
