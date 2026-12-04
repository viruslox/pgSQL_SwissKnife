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
IS_SUPER=$("$BIN_PSQL" -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" -d postgres -t -A -c "SELECT rolsuper FROM pg_roles WHERE rolname = current_user;" 2>"$ERR_FILE")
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
        echo "[PRIVILEGE]: Connected as STANDARD user. Some checks (pg_authid, pg_hba_file_rules) will be skipped."
    fi
    echo ""

    # 2. Version & SSL (uses built-in pg_stat_ssl; Unix socket connections never use TLS)
    echo "--- Server Information ---"
    "$BIN_PSQL" -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" -d postgres -c "SELECT version();" || AUDIT_FAILED=1
    if [[ "$DB_HOST" == /* ]]; then
        echo "SSL Active: N/A (local Unix socket connection)"
    else
        SSL_STATUS="$("$BIN_PSQL" -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" -d postgres -t -A -c "SELECT COALESCE((SELECT ssl::text FROM pg_stat_ssl WHERE pid = pg_backend_pid()), 'unknown');" 2>/dev/null || echo "unknown")"
        echo "SSL Active: ${SSL_STATUS}"
    fi
    echo ""

    # 3. Critical Settings
    echo "--- Critical Settings (pg_settings) ---"
    "$BIN_PSQL" -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" -d postgres -c "
        SELECT name, setting, source
        FROM pg_settings
        WHERE name IN ('listen_addresses', 'port', 'max_connections', 'log_connections', 'password_encryption', 'ssl');" || AUDIT_FAILED=1
    echo ""

    # 4. Superuser List (uses pg_authid/pg_roles; NEVER exports password hashes)
    echo "--- List of Superusers (High Risk) ---"
    if [[ "$IS_SUPER" == "t" ]]; then
        "$BIN_PSQL" -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" -d postgres -c "
            SELECT rolname, rolcreatedb, rolcreaterole, rolcanlogin, (rolpassword IS NOT NULL) AS has_password
            FROM pg_authid
            WHERE rolsuper = true;" || AUDIT_FAILED=1
    else
        echo "[WARN]: Cannot read pg_authid (Permission Denied). Listing from pg_roles:"
        "$BIN_PSQL" -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" -d postgres -c "
            SELECT rolname, rolsuper, rolcreatedb, rolcreaterole, rolcanlogin
            FROM pg_roles
            WHERE rolsuper = true;" || AUDIT_FAILED=1
    fi
    echo ""

    # 5. Password Posture (NULL & legacy MD5 hashes - Superuser Only)
    echo "--- Login Roles Password Posture ---"
    if [[ "$IS_SUPER" == "t" ]]; then
        if NULL_PASS="$("$BIN_PSQL" -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" -d postgres -t -A -c "SELECT rolname FROM pg_authid WHERE rolcanlogin = true AND rolpassword IS NULL;")"; then
            if [[ -z "$NULL_PASS" ]]; then
                echo "[PASS]: All login roles have a password hash set."
            else
                echo "[INFO]: Login roles with NULL password (normal for local peer auth; cannot authenticate via password):"
                echo "$NULL_PASS"
            fi
        else
            echo "[ERR]: Failed to query pg_authid for null passwords."
            AUDIT_FAILED=1
        fi

        if MD5_ROLES="$("$BIN_PSQL" -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" -d postgres -t -A -c "SELECT rolname FROM pg_authid WHERE rolcanlogin = true AND rolpassword LIKE 'md5%';")"; then
            if [[ -z "$MD5_ROLES" ]]; then
                echo "[PASS]: No login roles using legacy MD5 password hashes."
            else
                echo "[WARN]: Login roles still using legacy MD5 hashes (migrate to scram-sha-256):"
                echo "$MD5_ROLES"
            fi
        else
            echo "[ERR]: Failed to query pg_authid for MD5 hashes."
            AUDIT_FAILED=1
        fi
    else
        echo "[SKIP]: Requires Superuser privileges."
    fi
    echo ""

    # 6. Trust Rules in pg_hba.conf (Superuser Only)
    echo "--- pg_hba.conf 'trust' Authentication Rules ---"
    if [[ "$IS_SUPER" == "t" ]]; then
        if TRUST_RULES="$("$BIN_PSQL" -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" -d postgres -t -A -c "
            SELECT line_number || ': ' || type || ' db=' || array_to_string(database, ',') || ' user=' || array_to_string(user_name, ',') || ' addr=' || COALESCE(address, 'local')
            FROM pg_hba_file_rules
            WHERE auth_method = 'trust';")"; then
            if [[ -z "$TRUST_RULES" ]]; then
                echo "[PASS]: No 'trust' authentication rules found in pg_hba.conf."
            else
                echo "[WARN]: The following pg_hba.conf rules allow passwordless 'trust' authentication:"
                echo "$TRUST_RULES"
            fi
        else
            echo "[ERR]: Failed to query pg_hba_file_rules."
            AUDIT_FAILED=1
        fi
    else
        echo "[SKIP]: Requires Superuser privileges."
    fi
    echo ""

    # 7. Database List & Owner
    echo "--- Databases & Owners ---"
    "$BIN_PSQL" -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" -d postgres -c "
        SELECT datname, pg_catalog.pg_get_userbyid(datdba) AS owner, pg_encoding_to_char(encoding) AS encoding, datallowconn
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
