#!/bin/bash

# tests/test_performance_injection.sh
# Verifies Performance.sh does not interpolate DB_NAME into SQL strings (uses current_database())

set -e

REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"

TEST_DIR="$(mktemp -d)"
trap 'rm -rf "$TEST_DIR"' EXIT

# Copy modules to isolated test workspace (never touch real repo config)
mkdir -p "$TEST_DIR/modules" "$TEST_DIR/config"
cp -r "$REPO_DIR/modules/"* "$TEST_DIR/modules/"

# Mock Bin Directory
MOCK_BIN_DIR="$TEST_DIR/bin"
mkdir -p "$MOCK_BIN_DIR"
export PATH="$MOCK_BIN_DIR:$PATH"

# Create isolated Config File
cat << 'EOF' > "$TEST_DIR/config/pgSQL_SwissKnife.conf"
PROFILES_NAME=("test_instance")
PROFILES_HOST=("localhost")
PROFILES_PORT=("5432")
PROFILES_ADMIN=("postgres")
PROFILES_DATA_DIR=("")
PROFILES_PSQL_VERS=("")
EOF

# Create Mock psql that logs -d and -c separately
LOG_FILE="$TEST_DIR/psql_args.log"
cat << EOF > "$MOCK_BIN_DIR/psql"
#!/bin/bash
printf '%s\n' "\$@" > "$LOG_FILE"
echo "Hit Ratio: 99%"
echo "---SEPARATOR---"
echo "Active: 1 / Max: 100"
echo "---SEPARATOR---"
echo "123 | user | 00:00:02 | SELECT 1"
echo "---SEPARATOR---"
echo "10 MB"
exit 0
EOF
chmod +x "$MOCK_BIN_DIR/psql"

# Run Performance.sh with SQL injection payload as DB_NAME
export TARGET_PROFILE_IDX=0
PAYLOAD="malicious'; DROP TABLE users; --"
export TARGET_DB_NAME="$PAYLOAD"

bash "$TEST_DIR/modules/Performance.sh" > /dev/null

# Extract the SQL query passed to -c
SQL_QUERY="$(awk 'found { print; exit } $0 == "-c" { found=1 }' "$LOG_FILE")"
# Actually -c value is multi-line, so grab everything after the "-c" line
SQL_QUERY="$(awk 'found { print } $0 == "-c" { found=1 }' "$LOG_FILE")"

# Check 1: Payload MUST NOT appear inside the SQL query
if [[ "$SQL_QUERY" == *"$PAYLOAD"* ]]; then
    echo "FAIL: Payload found directly in SQL string (SQL Injection vulnerable)."
    exit 1
fi

# Check 2: Query MUST use current_database() safely
if [[ "$SQL_QUERY" != *"pg_database_size(current_database())"* ]]; then
    echo "FAIL: Query does not use pg_database_size(current_database())."
    exit 1
fi

# Check 3: Payload is only passed as the -d connection parameter
if ! grep -Fxq -- "$PAYLOAD" "$LOG_FILE"; then
    echo "FAIL: Target database name was not passed to psql -d."
    exit 1
fi

echo "PASS: Performance.sh is safe against DB_NAME SQL injection."
exit 0
