#!/bin/bash

# PostgreSQL SwissKnife -> Security Audit

REQUIRE_CONFIG=true
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"
load_config

AUDIT_BASE_DIR="${SUITE_DIR}/audits"

# Profile Selection (before tool resolution so profile-specific PG bin path is honored)
select_profile "--- Select Instance for Audit ---" || exit 1
if declare -F apply_profile_bin_path >/dev/null; then
    apply_profile_bin_path "$IDX"
fi

require_tools psql || exit 1

PROFILE_NAME="${PROFILES_NAME[$IDX]}"
SAFE_NAME="$(sanitize_profile_name "$PROFILE_NAME")"
if [[ -z "$SAFE_NAME" ]]; then
    echo "[ERR]: Invalid profile name '$PROFILE_NAME'. Resulted in empty safe name." >&2
    exit 1
fi

setup_connection

# Verify connectivity & superuser privilege BEFORE creating the report file
ERR_FILE="$(mktemp)"
IS_SUPER=$("$BIN_PSQL" -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" -d postgres -t -A -c "SELECT usesuper FROM pg_user WHERE usename = current_user;" 2>"$ERR_FILE")
CONN_STATUS=$?
CONN_ERR="$(cat "$ERR_FILE")"
rm -f "$ERR_FILE"

if [[ $CONN_STATUS -ne 0 ]]; then
    echo "[ERR]: Unable to connect to PostgreSQL ($DB_HOST:$DB_PORT as $DB_USER)." >&2
    if [[ -n "$CONN_ERR" ]]; then
        echo "[ERR]: $CONN_ERR" >&2
    fi
    exit 1
fi

umask 077
mkdir -p "$AUDIT_BASE_DIR"
REPORT_FILE="${AUDIT_BASE_DIR}/Audit_${SAFE_NAME}_$(date +%Y%m%d_%H%M).txt"

echo "[INFO]: Starting audit for $PROFILE_NAME..."
echo "[INFO]: Generating report at $REPORT_FILE"

AUDIT_FAILED=0

{
    echo "========================================================"
    echo " PostgreSQL Security Audit Report"
    echo "========================================================"
    echo "Target:  $PROFILE_NAME"
    echo "Host:    $DB_HOST:$DB_PORT"
    echo "User:    $DB_USER"
    echo "Date:    $(date)"
    echo "========================================================"
    echo ""

    # 1. Superuser Check
    if [[ "$IS_SUPER" == "t" ]]; then
        echo "[PRIVILEGE]: Connected as SUPERUSER. Full audit enabled."
    else
        echo "[PRIVILEGE]: Connected as STANDARD user. Some checks (pg_shadow) will be skipped."
    fi
    echo ""

    # 2. Version & SSL (uses built-in pg_stat_ssl instead of optional sslinfo extension)
    echo "--- Server Information ---"
    "$BIN_PSQL" -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" -d postgres -c "SELECT version();" || AUDIT_FAILED=1
    SSL_STATUS="$("$BIN_PSQL" -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" -d postgres -t -A -c "SELECT COALESCE((SELECT ssl::text FROM pg_stat_ssl WHERE pid = pg_backend_pid()), 'unknown');" 2>/dev/null || echo "unknown")"
    echo "SSL Active: ${SSL_STATUS}"
    echo ""

    # 3. Critical Settings
    echo "--- Critical Settings (pg_settings) ---"
    "$BIN_PSQL" -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" -d postgres -c "
        SELECT name, setting, source
        FROM pg_settings
        WHERE name IN ('listen_addresses', 'port', 'max_connections', 'log_connections', 'password_encryption', 'ssl');" || AUDIT_FAILED=1
    echo ""

    # 4. Superuser List (NEVER export password hashes into audit reports)
    echo "--- List of Superusers (High Risk) ---"
    if [[ "$IS_SUPER" == "t" ]]; then
        "$BIN_PSQL" -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" -d postgres -c "
            SELECT usename, usecreatedb, usecreaterole, (passwd IS NOT NULL) AS has_password
            FROM pg_shadow
            WHERE usesuper = true;" || AUDIT_FAILED=1
    else
        echo "[WARN]: Cannot read pg_shadow (Permission Denied). Listing from pg_user:"
        "$BIN_PSQL" -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" -d postgres -c "
            SELECT usename, usesuper
            FROM pg_user
            WHERE usesuper = true;" || AUDIT_FAILED=1
    fi
    echo ""

    # 5. Empty Passwords (Superuser Only)
    echo "--- Users with NULL Passwords ---"
    if [[ "$IS_SUPER" == "t" ]]; then
        if NULL_PASS="$("$BIN_PSQL" -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" -d postgres -t -A -c "SELECT usename FROM pg_shadow WHERE passwd IS NULL;")"; then
            if [[ -z "$NULL_PASS" ]]; then
                echo "[PASS]: No users found with null passwords."
            else
                echo "[FAIL]: The following users have NO password:"
                echo "$NULL_PASS"
            fi
        else
            echo "[ERR]: Failed to query pg_shadow for null passwords."
            AUDIT_FAILED=1
        fi
    else
        echo "[SKIP]: Requires Superuser privileges."
    fi
    echo ""

    # 6. Database List & Owner
    echo "--- Databases & Owners ---"
    "$BIN_PSQL" -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" -d postgres -c "
        SELECT datname, pg_catalog.pg_get_userbyid(datdba) AS owner, pg_encoding_to_char(encoding) AS encoding
        FROM pg_database
        WHERE datistemplate = false;" || AUDIT_FAILED=1
    echo ""

} > "$REPORT_FILE" 2>&1

if [[ "$AUDIT_FAILED" -ne 0 ]]; then
    echo "[WARN]: Audit completed with errors. Check $REPORT_FILE" >&2
    exit 1
fi

echo "[SUCCESS]: Audit Complete. Report saved to $REPORT_FILE"
exit 0
