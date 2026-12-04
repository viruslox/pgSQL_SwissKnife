#!/bin/bash

# tests/test_create_user.sh

set -e

SETUP_SH="$(dirname "$0")/../modules/Setup.sh"
source "$SETUP_SH"

assert_grep() {
    local pattern="$1"
    local file="$2"
    local message="$3"
    if ! grep -q "$pattern" "$file"; then
        echo "FAILED: $message"
        echo "File content:"
        cat "$file"
        exit 1
    fi
}

assert_no_grep() {
    local pattern="$1"
    local file="$2"
    local message="$3"
    if grep -q "$pattern" "$file"; then
        echo "FAILED: $message"
        echo "File content:"
        cat "$file"
        exit 1
    fi
}

TEST_DIR="$(mktemp -d)"
trap 'rm -rf "$TEST_DIR"' EXIT

MOCK_BIN_DIR="$TEST_DIR/bin"
mkdir -p "$MOCK_BIN_DIR"
export PATH="$MOCK_BIN_DIR:$PATH"

MOCK_LOG="$TEST_DIR/psql_calls.log"
MOCK_USER_EXISTS="$TEST_DIR/user_exists"

# Mock pg_ctl (simulate running instance)
cat << 'EOF' > "$MOCK_BIN_DIR/pg_ctl"
#!/bin/bash
exit 0
EOF
chmod +x "$MOCK_BIN_DIR/pg_ctl"

# Mock psql (logs argv AND stdin when -c is not supplied)
cat << EOF > "$MOCK_BIN_DIR/psql"
#!/bin/bash
ARGS=("\$@")
echo "CALLED: psql \${ARGS[*]}" >> "$MOCK_LOG"
echo "ENV: PGPASSWORD=\$PGPASSWORD" >> "$MOCK_LOG"

HAS_C=false
for a in "\${ARGS[@]}"; do
    if [[ "\$a" == "-c" || "\$a" == "-tAc" ]]; then
        HAS_C=true
    fi
done

if [[ "\$HAS_C" == "false" ]]; then
    STDIN_DATA="\$(cat)"
    echo "STDIN: \$STDIN_DATA" >> "$MOCK_LOG"
fi

if [[ "\${ARGS[*]}" == *"SELECT 1 FROM pg_roles"* ]]; then
    if [[ -f "$MOCK_USER_EXISTS" ]]; then
        echo "1"
    else
        echo ""
    fi
fi

if [[ "\${ARGS[*]}" == *"SELECT datname FROM pg_database"* ]]; then
    echo "testdb"
    echo "otherdb"
fi
exit 0
EOF
chmod +x "$MOCK_BIN_DIR/psql"

DATA_DIR="$TEST_DIR/data"
mkdir -p "$DATA_DIR"
PROFILES_NAME=("TestProfile")
PROFILES_HOST=("localhost")
PROFILES_PORT=("5432")
PROFILES_ADMIN=("postgres")
PROFILES_DATA_DIR=("$DATA_DIR")
PROFILES_PSQL_VERS=("$MOCK_BIN_DIR")

TARGET_PROFILE_IDX=0

echo "--- Test Case 1: Create New User (with single quote in password + Read-Write grant) ---"
rm -f "$MOCK_LOG" "$MOCK_USER_EXISTS"

(
    echo "adminpass"
    echo "newuser"
    echo "new'userpass"
    echo "y"
    echo "testdb"
    echo "1"
) | create_user

# Password SQL must be passed via STDIN with doubled single quote, never in CLI argv (ps aux safety)
assert_grep 'STDIN: CREATE USER "newuser" WITH PASSWORD '\''new'\'''\''userpass'\'';' "$MOCK_LOG" "CREATE USER with escaped quote not passed via stdin"
assert_no_grep "CALLED:.*userpass" "$MOCK_LOG" "Password leaked into psql argv!"
assert_grep 'GRANT CONNECT, TEMP ON DATABASE "testdb" TO "newuser";' "$MOCK_LOG" "GRANT CONNECT not called correctly"
assert_grep 'ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT SELECT, INSERT, UPDATE, DELETE ON TABLES TO "newuser";' "$MOCK_LOG" "ALTER DEFAULT PRIVILEGES not called"
assert_grep "ENV: PGPASSWORD=adminpass" "$MOCK_LOG" "PGPASSWORD not set correctly"

echo "SUCCESS: Test Case 1 Passed."

echo "--- Test Case 2: Update Existing User ---"
rm -f "$MOCK_LOG"
touch "$MOCK_USER_EXISTS"

(
    echo "adminpass"
    echo "existinguser"
    echo "updatedpass"
    echo "n"
) | create_user

assert_grep 'STDIN: ALTER USER "existinguser" WITH PASSWORD '\''updatedpass'\'';' "$MOCK_LOG" "ALTER USER not passed via stdin"
assert_no_grep "CALLED:.*updatedpass" "$MOCK_LOG" "Password leaked into psql argv!"
assert_no_grep "CREATE USER" "$MOCK_LOG" "CREATE USER should not be called"
assert_no_grep "GRANT ALL PRIVILEGES" "$MOCK_LOG" "GRANT should not be called"
assert_grep "ENV: PGPASSWORD=adminpass" "$MOCK_LOG" "PGPASSWORD not set correctly"

echo "SUCCESS: Test Case 2 Passed."
echo "All create_user tests passed."
