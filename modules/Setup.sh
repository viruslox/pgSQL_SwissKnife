#!/bin/bash

# PostgreSQL SwissKnife
# Use: Setup instances, databases, and users based on stored profiles.

source "$(dirname "${BASH_SOURCE[0]}")/common.sh"

BACKUP_DIR="${SUITE_DIR}/backups/purged_$(date +%F)"

# Track started databases for cleanup
STARTED_DBS=()

check_and_start_local_db() {
    # Expects IDX to be set
    local DATA_DIR="${PROFILES_DATA_DIR[$IDX]:-}"
    if [[ -z "$DATA_DIR" ]]; then
        return 0
    fi

    # Check if running
    get_bin_path "$IDX" "pg_ctl" || return 0
    local CUR_PG_CTL="$RET_VAL"
    if [[ ! -x "$CUR_PG_CTL" ]]; then
        # Can't check or start
        return 0
    fi

    if "$CUR_PG_CTL" status -D "$DATA_DIR" >/dev/null 2>&1; then
        # Already running
        return 0
    fi

    echo "[NOTICE]: Local database at '$DATA_DIR' is NOT running."
    read -r -p "Do you want to start it temporarily? [y/N]: " START_OPT
    if [[ ! "$START_OPT" =~ ^[Yy]$ ]]; then
        return 1
    fi

    echo "[INFO]: Starting database..."
    local SAFE_PROFILE
    SAFE_PROFILE="$(sanitize_profile_name "${PROFILES_NAME[$IDX]}")"
    SAFE_PROFILE="${SAFE_PROFILE:-profile_${IDX}}"
    local LOG_DIR="${SUITE_DIR}/logs/${SAFE_PROFILE}"
    mkdir -p "$LOG_DIR"

    if "$CUR_PG_CTL" start -D "$DATA_DIR" -l "$LOG_DIR/startup.log"; then
        echo "[SUCCESS]: Database started."
        STARTED_DBS+=("$CUR_PG_CTL|$DATA_DIR")
        sleep 2
    else
        echo "[ERR]: Failed to start database. Check log:" >&2
        if [[ -f "$LOG_DIR/startup.log" ]]; then
            cat "$LOG_DIR/startup.log" >&2
        else
            echo "Log file not found at $LOG_DIR/startup.log" >&2
        fi
        return 1
    fi
    return 0
}

cleanup_started_dbs() {
    if [[ ${#STARTED_DBS[@]} -eq 0 ]]; then
        return
    fi

    # Skip interactive prompt if stdin is not a terminal, but warn user
    if [[ ! -t 0 ]]; then
        echo "[NOTICE]: ${#STARTED_DBS[@]} local database(s) started by this session were left running (non-interactive shell)." >&2
        return
    fi

    echo ""
    echo "--- Cleanup ---"
    local ITEM PG_CTL_PATH DATA_DIR STOP_OPT
    for ITEM in "${STARTED_DBS[@]}"; do
        IFS='|' read -r PG_CTL_PATH DATA_DIR <<< "$ITEM"
        if ! "$PG_CTL_PATH" status -D "$DATA_DIR" >/dev/null 2>&1; then
            continue
        fi
        echo "Local database at '$DATA_DIR' is still running (started by this session)."
        read -r -p "Do you want to stop it? [y/N]: " STOP_OPT
        if [[ "$STOP_OPT" =~ ^[Yy]$ ]]; then
            echo "[INFO]: Stopping database..."
            "$PG_CTL_PATH" stop -D "$DATA_DIR" -m fast
        fi
    done
}

trap cleanup_started_dbs EXIT

# Escape a string safely for inclusion inside double quotes in a Bash file
escape_bash_dq() {
    local s="$1"
    s="${s//\\/\\\\}"
    s="${s//\"/\\\"}"
    s="${s//\$/\\\$}"
    s="${s//\`/\\\`}"
    printf '%s' "$s"
}

# Safely update or append key = value in postgresql.conf without sed delimiter/metacharacter hazards
update_postgres_conf() {
    local CONF="$1"
    local KEY="$2"
    local VAL="$3"
    local TMP_FILE
    TMP_FILE="$(mktemp)"

    if KEY="$KEY" VAL="$VAL" awk '
        BEGIN {
            k = ENVIRON["KEY"]
            v = ENVIRON["VAL"]
            replaced = 0
        }
        {
            line = $0
            sub(/^[[:space:]]+/, "", line)
            eq = index(line, "=")
            if (eq > 0) {
                lhs = substr(line, 1, eq - 1)
                sub(/[[:space:]]+$/, "", lhs)
                if (lhs == k) {
                    print k " = " v
                    replaced = 1
                    next
                }
            }
            print
        }
        END {
            if (!replaced) {
                print k " = " v
            }
        }
    ' "$CONF" > "$TMP_FILE"; then
        mv "$TMP_FILE" "$CONF"
    else
        rm -f "$TMP_FILE"
        return 1
    fi
}

save_config() {
    mkdir -p "$(dirname "$CONFIG_FILE")"
    local TMP_CONF
    TMP_CONF="$(mktemp "$(dirname "$CONFIG_FILE")/.pgSQL_SwissKnife.conf.XXXXXX")"
    (
        umask 077
        {
            echo "# PostgreSQL Profiles - Generated on $(date)"
            echo "# Do not edit manually unless you respect bash array syntax."

            if [[ -n "${CUSTOM_ENV_PATH:-}" ]]; then
                echo ""
                echo "CUSTOM_ENV_PATH=\"$(escape_bash_dq "$CUSTOM_ENV_PATH")\""
                echo "export PATH=\"\$CUSTOM_ENV_PATH:\$PATH\""
                echo ""
            fi

            local i
            for i in "${!PROFILES_NAME[@]}"; do
                echo "PROFILES_NAME[$i]=\"$(escape_bash_dq "${PROFILES_NAME[$i]}")\""
                echo "PROFILES_HOST[$i]=\"$(escape_bash_dq "${PROFILES_HOST[$i]:-}")\""
                echo "PROFILES_PORT[$i]=\"$(escape_bash_dq "${PROFILES_PORT[$i]:-}")\""
                echo "PROFILES_ADMIN[$i]=\"$(escape_bash_dq "${PROFILES_ADMIN[$i]:-}")\""
                echo "PROFILES_DATA_DIR[$i]=\"$(escape_bash_dq "${PROFILES_DATA_DIR[$i]:-}")\""
                echo "PROFILES_PSQL_VERS[$i]=\"$(escape_bash_dq "${PROFILES_PSQL_VERS[$i]:-}")\""
                echo ""
            done
        } > "$TMP_CONF"
    )
    chmod 600 "$TMP_CONF"
    mv "$TMP_CONF" "$CONFIG_FILE"
    echo "[SUCCESS]: Configuration saved to $CONFIG_FILE"
}

get_bin_path() {
    local P_IDX="$1"
    local BIN_NAME="$2"
    local BASE_PATH="${PROFILES_PSQL_VERS[$P_IDX]:-}"
    RET_VAL=""

    if [[ -n "$BASE_PATH" && -x "$BASE_PATH/$BIN_NAME" ]]; then
        RET_VAL="$BASE_PATH/$BIN_NAME"
        return 0
    fi

    # Fallback 1: Check Global PATH
    local FOUND=""
    FOUND="$(command -v "$BIN_NAME" 2>/dev/null || true)"
    if [[ -n "$FOUND" && -x "$FOUND" ]]; then
        RET_VAL="$FOUND"
        return 0
    fi

    # Fallback 2: Check relative to global BIN_PSQL (if set)
    if [[ -n "${BIN_PSQL:-}" ]]; then
        local DIR
        DIR="$(dirname "$BIN_PSQL")"
        if [[ -x "$DIR/$BIN_NAME" ]]; then
            RET_VAL="$DIR/$BIN_NAME"
            return 0
        fi
        # Fallback 3: Resolve symlink of BIN_PSQL if it's a symlink
        if [[ -L "$BIN_PSQL" ]]; then
            local REAL_PSQL REAL_DIR
            REAL_PSQL="$(readlink -f "$BIN_PSQL")"
            REAL_DIR="$(dirname "$REAL_PSQL")"
            if [[ -x "$REAL_DIR/$BIN_NAME" ]]; then
                RET_VAL="$REAL_DIR/$BIN_NAME"
                return 0
            fi
        fi
    fi

    # Fallback 4: Interactive Search
    >&2 echo "[WARN]: '$BIN_NAME' not found for profile '${PROFILES_NAME[$P_IDX]:-}'."
    >&2 echo "Searching system for '$BIN_NAME'..."

    local FOUND_BINS=()
    mapfile -t FOUND_BINS < <(find_tool_candidates "$BIN_NAME")

    local SELECTED_BIN=""

    if [[ ${#FOUND_BINS[@]} -eq 0 ]]; then
        >&2 echo "[ERR]: '$BIN_NAME' not found anywhere."
        return 1
    elif [[ ${#FOUND_BINS[@]} -eq 1 ]]; then
        SELECTED_BIN="${FOUND_BINS[0]}"
        >&2 echo "Found: $SELECTED_BIN"
    else
        >&2 echo "Multiple '$BIN_NAME' versions found:"
        local i
        for i in "${!FOUND_BINS[@]}"; do
            >&2 echo "  $i) ${FOUND_BINS[$i]}"
        done

        >&2 echo -n "Select Version Index: "
        local SEL_IDX
        read -r SEL_IDX
        if [[ ! "$SEL_IDX" =~ ^[0-9]+$ ]]; then
            >&2 echo "[ERR]: Invalid selection."
            return 1
        fi
        SEL_IDX=$((10#$SEL_IDX))
        if [[ -z "${FOUND_BINS[$SEL_IDX]:-}" ]]; then
            >&2 echo "[ERR]: Invalid selection."
            return 1
        fi
        SELECTED_BIN="${FOUND_BINS[$SEL_IDX]}"
    fi

    if [[ -x "$SELECTED_BIN" ]]; then
        local BIN_DIR
        BIN_DIR="$(dirname "$SELECTED_BIN")"

        >&2 echo "[INFO]: Updating profile '${PROFILES_NAME[$P_IDX]:-}' with path: $BIN_DIR"
        PROFILES_PSQL_VERS[$P_IDX]="$BIN_DIR"

        # Save config but silence stdout
        save_config > /dev/null

        # Update PATH
        export PATH="$BIN_DIR:$PATH"

        RET_VAL="$SELECTED_BIN"
        return 0
    fi
    return 1
}

get_admin_creds() {
    # Handles logic for Peer Auth vs Password Auth
    echo "[AUTH] Enter password for admin user '${PROFILES_ADMIN[$IDX]}':"
    echo "       (Press Enter if using Peer Auth / OS User)"
    IFS= read -rs DB_PASS

    if [[ -z "$DB_PASS" ]]; then
        unset PGPASSWORD
    else
        export PGPASSWORD="$DB_PASS"
    fi
    echo ""
}

update_conffile() {
    echo "--- Configuration Editor ---"
    if [[ ${#PROFILES_NAME[@]} -eq 0 ]]; then
        echo "No existing profiles."
    else
        echo "Existing profiles (${#PROFILES_NAME[@]}):"
        local i
        for i in "${!PROFILES_NAME[@]}"; do
            echo "  $i) ${PROFILES_NAME[$i]} [${PROFILES_HOST[$i]:-}:${PROFILES_PORT[$i]:-}]"
        done
    fi

    read -r -p "Enter Profile Index to edit, 'n' for new, 'd' to delete, or 'q' to cancel: " CHOICE

    if [[ -z "$CHOICE" || "$CHOICE" == "q" || "$CHOICE" == "Q" ]]; then
        echo "[INFO]: Cancelled."
        return 0
    fi

    if [[ "$CHOICE" == "d" || "$CHOICE" == "D" ]]; then
        if [[ ${#PROFILES_NAME[@]} -eq 0 ]]; then
            echo "[ERR]: No profiles to delete." >&2
            return 1
        fi
        read -r -p "Enter Profile Index to delete: " DEL_IDX
        if [[ ! "$DEL_IDX" =~ ^[0-9]+$ ]]; then
            echo "[ERR]: Invalid profile index." >&2
            return 1
        fi
        DEL_IDX=$((10#$DEL_IDX))
        if [[ -z "${PROFILES_NAME[$DEL_IDX]:-}" ]]; then
            echo "[ERR]: Profile index $DEL_IDX does not exist." >&2
            return 1
        fi
        read -r -p "Confirm deletion of '${PROFILES_NAME[$DEL_IDX]}'? [y/N]: " CONFIRM_DEL
        if [[ "$CONFIRM_DEL" =~ ^[Yy]$ ]]; then
            unset 'PROFILES_NAME[DEL_IDX]' 'PROFILES_HOST[DEL_IDX]' 'PROFILES_PORT[DEL_IDX]' \
                  'PROFILES_ADMIN[DEL_IDX]' 'PROFILES_DATA_DIR[DEL_IDX]' 'PROFILES_PSQL_VERS[DEL_IDX]'
            save_config
        else
            echo "[INFO]: Deletion cancelled."
        fi
        return 0
    fi

    if [[ "$CHOICE" == "n" || "$CHOICE" == "N" ]]; then
        # Compute next free index safely even for sparse arrays
        local MAX_IDX=-1
        local k
        for k in "${!PROFILES_NAME[@]}"; do
            if (( k > MAX_IDX )); then
                MAX_IDX=$k
            fi
        done
        IDX=$((MAX_IDX + 1))
    elif [[ "$CHOICE" =~ ^[0-9]+$ ]]; then
        IDX=$((10#$CHOICE))
        if [[ -z "${PROFILES_NAME[$IDX]:-}" ]]; then
            echo "[ERR]: Profile index $IDX does not exist. Use 'n' to create a new one." >&2
            return 1
        fi
    else
        echo "[ERR]: Invalid selection '$CHOICE'." >&2
        return 1
    fi

    echo "Editing Profile [$IDX] (Enter to keep current value, '-' to clear optional fields)..."

    local CUR_NAME="${PROFILES_NAME[$IDX]:-}"
    local CUR_HOST="${PROFILES_HOST[$IDX]:-localhost}"
    local CUR_PORT="${PROFILES_PORT[$IDX]:-5432}"
    local CUR_ADMIN="${PROFILES_ADMIN[$IDX]:-$(id -un)}"
    local CUR_DATA="${PROFILES_DATA_DIR[$IDX]:-}"
    local CUR_VERS="${PROFILES_PSQL_VERS[$IDX]:-}"
    local VAL

    read -r -p "Profile Name [${CUR_NAME}]: " VAL
    VAL="${VAL:-$CUR_NAME}"
    local NEW_SAFE_NAME
    NEW_SAFE_NAME="$(sanitize_profile_name "$VAL")"
    if [[ -z "$VAL" || -z "$NEW_SAFE_NAME" ]]; then
        echo "[ERR]: Profile name must contain at least one alphanumeric character." >&2
        return 1
    fi
    # Reject sanitized-name collisions with other profiles (backup dir / systemd unit name)
    local other_i
    for other_i in "${!PROFILES_NAME[@]}"; do
        if [[ "$other_i" != "$IDX" && "$(sanitize_profile_name "${PROFILES_NAME[$other_i]}")" == "$NEW_SAFE_NAME" ]]; then
            echo "[ERR]: Profile name '$VAL' collides with existing profile '${PROFILES_NAME[$other_i]}' (sanitized: '$NEW_SAFE_NAME')." >&2
            return 1
        fi
    done
    local NEW_NAME="$VAL"

    read -r -p "DB Host/IP [${CUR_HOST}]: " VAL
    local NEW_HOST="${VAL:-$CUR_HOST}"
    if [[ -z "$NEW_HOST" ]]; then
        echo "[ERR]: Host cannot be empty." >&2
        return 1
    fi

    read -r -p "DB Port [${CUR_PORT}]: " VAL
    local NEW_PORT="${VAL:-$CUR_PORT}"
    if [[ ! "$NEW_PORT" =~ ^[0-9]+$ ]] || (( 10#$NEW_PORT < 1 || 10#$NEW_PORT > 65535 )); then
        echo "[ERR]: Invalid port '$NEW_PORT'. Must be between 1 and 65535." >&2
        return 1
    fi
    NEW_PORT=$((10#$NEW_PORT))

    read -r -p "Admin Username [${CUR_ADMIN}]: " VAL
    local NEW_ADMIN="${VAL:-$CUR_ADMIN}"
    if [[ -z "$NEW_ADMIN" ]]; then
        echo "[ERR]: Admin username cannot be empty." >&2
        return 1
    fi

    read -r -p "Data Dir (Local only, '-' to clear) [${CUR_DATA}]: " VAL
    local NEW_DATA="$CUR_DATA"
    if [[ "$VAL" == "-" ]]; then
        NEW_DATA=""
    elif [[ -n "$VAL" ]]; then
        NEW_DATA="$VAL"
    fi

    read -r -p "PostgreSQL Bin Path (optional, '-' to clear) [${CUR_VERS}]: " VAL
    local NEW_VERS="$CUR_VERS"
    if [[ "$VAL" == "-" ]]; then
        NEW_VERS=""
    elif [[ -n "$VAL" ]]; then
        NEW_VERS="$VAL"
    fi

    PROFILES_NAME[$IDX]="$NEW_NAME"
    PROFILES_HOST[$IDX]="$NEW_HOST"
    PROFILES_PORT[$IDX]="$NEW_PORT"
    PROFILES_ADMIN[$IDX]="$NEW_ADMIN"
    PROFILES_DATA_DIR[$IDX]="$NEW_DATA"
    PROFILES_PSQL_VERS[$IDX]="$NEW_VERS"

    save_config
}

self_update() {
    echo "--- Self Update ---"

    if ! command -v git >/dev/null 2>&1; then
        echo "[ERR]: 'git' is not installed. Please install git." >&2
        return 1
    fi

    if [[ ! -d "${SUITE_DIR}/.git" ]]; then
        echo "[ERR]: Not a git repository (${SUITE_DIR}). Cannot auto-update." >&2
        return 1
    fi

    echo "[INFO]: Pulling latest changes from remote..."
    if git -C "$SUITE_DIR" pull; then
        echo "[SUCCESS]: Updated successfully. Please restart the script."
        exit 0
    else
        echo "[FAIL]: Update failed." >&2
        return 1
    fi
}

create_instance() {
    echo "--- Create Local Instance (initdb) ---"
    select_profile "Available Profiles:" || return 1

    get_bin_path "$IDX" "initdb" || {
        echo "[ERR]: 'initdb' not found for this profile." >&2
        return 1
    }
    local CUR_INITDB="$RET_VAL"

    if [[ ! -x "$CUR_INITDB" ]]; then
        echo "[ERR]: 'initdb' not found for this profile." >&2
        return 1
    fi

    local TARGET_DIR="${PROFILES_DATA_DIR[$IDX]:-}"

    if [[ -z "$TARGET_DIR" ]]; then
        echo "[ERR]: No Data Directory defined for this profile." >&2
        return 1
    fi

    if [[ -d "$TARGET_DIR" ]]; then
        if [[ -n "$(ls -A "$TARGET_DIR")" ]]; then
            echo "[WARN]: Target directory '$TARGET_DIR' exists and is not empty."
            echo "1) Backup (tar.gz) and Recreate"
            echo "2) DELETE (rm -rf) and Recreate"
            echo "3) Cancel"
            local ACT
            read -r -p "Select: " ACT

            case "$ACT" in
                1)
                    (umask 077 && mkdir -p "$BACKUP_DIR")
                    local BAK_FILE="$BACKUP_DIR/raw_backup_$(date +%Y%m%d_%H%M%S).tar.gz"
                    echo "[INFO]: Archiving to $BAK_FILE..."
                    if ! (umask 077 && tar -czf "$BAK_FILE" -C "$TARGET_DIR" .); then
                        echo "[ERR]: Backup archive failed. Aborting purge to prevent data loss." >&2
                        rm -f "$BAK_FILE"
                        return 1
                    fi
                    find "$TARGET_DIR" -mindepth 1 -delete
                    ;;
                2)
                    echo "[INFO]: Purging directory..."
                    find "$TARGET_DIR" -mindepth 1 -delete
                    ;;
                *) return 0 ;;
            esac
        fi
    else
        mkdir -p "$TARGET_DIR"
    fi

    echo "[INFO]: Initializing database in $TARGET_DIR..."
    local INITDB_ARGS=(-D "$TARGET_DIR" --auth-local=peer --auth-host=scram-sha-256)
    if [[ -n "${PROFILES_ADMIN[$IDX]:-}" ]]; then
        INITDB_ARGS+=(-U "${PROFILES_ADMIN[$IDX]}")
    fi

    if "$CUR_INITDB" "${INITDB_ARGS[@]}"; then
        echo "[SUCCESS]: Instance initialized."

        # Configuration Setup
        local CONF_FILE="$TARGET_DIR/postgresql.conf"
        cp "$CONF_FILE" "${CONF_FILE}.backup"

        # Clean up comments and empty lines
        local TMP_CONF
        TMP_CONF="$(mktemp)"
        awk '!/^[[:space:]]*#/ && !/^[[:space:]]*$/' "$CONF_FILE" > "$TMP_CONF" && mv "$TMP_CONF" "$CONF_FILE"

        # Apply custom settings (Idempotent)
        update_postgres_conf "$CONF_FILE" "port" "${PROFILES_PORT[$IDX]}"
        update_postgres_conf "$CONF_FILE" "unix_socket_directories" "'$TARGET_DIR'"
        update_postgres_conf "$CONF_FILE" "logging_collector" "on"

        local SAFE_PROFILE
        SAFE_PROFILE="$(sanitize_profile_name "${PROFILES_NAME[$IDX]}")"
        SAFE_PROFILE="${SAFE_PROFILE:-profile_${IDX}}"
        local LOG_DIR="${SUITE_DIR}/logs/${SAFE_PROFILE}"
        mkdir -p "$LOG_DIR"
        update_postgres_conf "$CONF_FILE" "log_directory" "'$LOG_DIR'"
        update_postgres_conf "$CONF_FILE" "log_filename" "'postgresql-%Y-%m-%d_%H%M%S.log'"

        local PG_CTL_HINT
        PG_CTL_HINT="$(dirname "$CUR_INITDB")/pg_ctl"
        echo "To start: \"$PG_CTL_HINT\" -D \"$TARGET_DIR\" start"
    else
        echo "[FAIL]: initdb failed." >&2
        return 1
    fi
}

create_database() {
    echo "--- Create Database ---"
    select_profile "Available Profiles:" || return 1
    check_and_start_local_db || return 1
    get_admin_creds

    get_bin_path "$IDX" "psql" || {
        echo "[ERR]: 'psql' not found for this profile." >&2
        return 1
    }
    local CUR_PSQL="$RET_VAL"
    get_bin_path "$IDX" "pg_dump" || true
    local CUR_PG_DUMP="$RET_VAL"
    get_bin_path "$IDX" "createdb" || true
    local CUR_CREATEDB="$RET_VAL"

    DB_HOST="${PROFILES_HOST[$IDX]}"
    resolve_socket_host "$IDX"

    local TGT_DB SAFE_DB
    read -r -p "Enter Target Database Name: " TGT_DB

    # Sanitize Database Name
    SAFE_DB="$(sanitize_pg_ident "$TGT_DB")"
    if [[ "$SAFE_DB" != "$TGT_DB" ]]; then
        echo "[WARN]: Sanitized database name from '$TGT_DB' to '$SAFE_DB'"
        TGT_DB="$SAFE_DB"
    fi
    if [[ -z "$TGT_DB" ]]; then
        echo "[ERR]: Database name cannot be empty." >&2
        return 1
    fi

    # Check existence
    local EXISTS
    if ! EXISTS=$("$CUR_PSQL" -h "$DB_HOST" -p "${PROFILES_PORT[$IDX]}" -U "${PROFILES_ADMIN[$IDX]}" -d postgres -tAc "SELECT 1 FROM pg_database WHERE datname='$TGT_DB'"); then
        echo "[ERR]: Failed to query PostgreSQL server. Check connection/credentials." >&2
        return 1
    fi

    if [[ "$EXISTS" == "1" ]]; then
        echo "[WARN]: Database '$TGT_DB' already exists."
        echo "1) Dump and Recreate"
        echo "2) Drop and Recreate"
        echo "3) Skip"
        local ACT
        read -r -p "Select: " ACT

        case "$ACT" in
            1)
                if [[ ! -x "$CUR_PG_DUMP" ]]; then
                    echo "[ERR]: 'pg_dump' not found. Aborting to prevent data loss." >&2
                    return 1
                fi
                (umask 077 && mkdir -p "$BACKUP_DIR")
                local DUMP_FILE="$BACKUP_DIR/${TGT_DB}_pre_drop_$(date +%Y%m%d_%H%M%S).sql"
                echo "[INFO]: Dumping to $DUMP_FILE..."
                if ! (umask 077 && "$CUR_PG_DUMP" -h "$DB_HOST" -p "${PROFILES_PORT[$IDX]}" -U "${PROFILES_ADMIN[$IDX]}" "$TGT_DB" > "$DUMP_FILE"); then
                    echo "[ERR]: Dump failed. Aborting DROP DATABASE to prevent data loss." >&2
                    rm -f "$DUMP_FILE"
                    return 1
                fi
                ;& # Fallthrough to drop only after successful dump
            2)
                echo "[INFO]: Dropping database..."
                if ! "$CUR_PSQL" -h "$DB_HOST" -p "${PROFILES_PORT[$IDX]}" -U "${PROFILES_ADMIN[$IDX]}" -d postgres -c "DROP DATABASE \"$TGT_DB\";"; then
                    echo "[ERR]: Failed to drop database '$TGT_DB'." >&2
                    return 1
                fi
                ;;
            *) return 0 ;;
        esac
    fi

    echo "[INFO]: Creating database '$TGT_DB'..."
    if [[ -x "$CUR_CREATEDB" ]]; then
        "$CUR_CREATEDB" -h "$DB_HOST" -p "${PROFILES_PORT[$IDX]}" -U "${PROFILES_ADMIN[$IDX]}" "$TGT_DB"
    else
        "$CUR_PSQL" -h "$DB_HOST" -p "${PROFILES_PORT[$IDX]}" -U "${PROFILES_ADMIN[$IDX]}" -d postgres -c "CREATE DATABASE \"$TGT_DB\";"
    fi
}

create_user() {
    echo "--- Create / Update User ---"
    select_profile "Available Profiles:" || return 1
    check_and_start_local_db || return 1
    get_admin_creds

    get_bin_path "$IDX" "psql" || {
        echo "[ERR]: 'psql' not found for this profile." >&2
        return 1
    }
    local CUR_PSQL="$RET_VAL"

    DB_HOST="${PROFILES_HOST[$IDX]}"
    resolve_socket_host "$IDX"

    local TGT_USER SAFE_USER
    read -r -p "Enter Username to create/update: " TGT_USER

    # Sanitize Username
    SAFE_USER="$(sanitize_pg_ident "$TGT_USER")"
    if [[ "$SAFE_USER" != "$TGT_USER" ]]; then
        echo "[WARN]: Sanitized username from '$TGT_USER' to '$SAFE_USER'"
        TGT_USER="$SAFE_USER"
    fi
    if [[ -z "$TGT_USER" ]]; then
        echo "[ERR]: Username cannot be empty." >&2
        return 1
    fi

    local TGT_PASS
    IFS= read -rs -p "Enter Password for $TGT_USER: " TGT_PASS
    echo ""
    if [[ -z "$TGT_PASS" ]]; then
        echo "[ERR]: Password cannot be empty." >&2
        return 1
    fi

    local GRANT_OPT TGT_DB_GRANT="" GRANT_LEVEL="1"
    read -r -p "Do you want to grant access to a specific database? [y/N]: " GRANT_OPT

    if [[ "$GRANT_OPT" =~ ^[Yy]$ ]]; then
        # Temporarily set environment variables for get_database_list
        BIN_PSQL="$CUR_PSQL"
        DB_PORT="${PROFILES_PORT[$IDX]}"
        DB_USER="${PROFILES_ADMIN[$IDX]}"

        echo "Fetching database list..."
        local DB_LIST
        if DB_LIST="$(get_database_list)"; then
            echo "Available Databases:"
            echo "$DB_LIST"
        fi

        read -r -p "Enter Database to grant access to: " TGT_DB_GRANT
        if [[ -n "$TGT_DB_GRANT" ]]; then
            echo "Access level:"
            echo "  1) Read-Write (CONNECT, public USAGE+CREATE, CRUD on existing & future tables) [default]"
            echo "  2) Read-Only  (CONNECT, public USAGE, SELECT on existing & future tables)"
            echo "  3) Full       (ALL PRIVILEGES on database, schema public, existing & future objects)"
            read -r -p "Select access level [1]: " GRANT_LEVEL || true
            GRANT_LEVEL="${GRANT_LEVEL:-1}"
        fi
    fi

    # Escape Password (single quotes -> doubled single quotes for SQL string literal)
    local SQ="'"
    local ESCAPED_PASS="${TGT_PASS//"$SQ"/"$SQ$SQ"}"

    # Check existence
    local USER_EXISTS
    if ! USER_EXISTS=$("$CUR_PSQL" -h "$DB_HOST" -p "${PROFILES_PORT[$IDX]}" -U "${PROFILES_ADMIN[$IDX]}" -d postgres -tAc "SELECT 1 FROM pg_roles WHERE rolname='$TGT_USER'"); then
        echo "[ERR]: Failed to query PostgreSQL roles. Check connection/credentials." >&2
        return 1
    fi

    # Pass SQL via stdin so the password does not appear in process command line (ps aux)
    if [[ "$USER_EXISTS" == "1" ]]; then
        echo "[INFO]: User '$TGT_USER' exists. Updating password..."
        if ! printf "ALTER USER \"%s\" WITH PASSWORD '%s';\n" "$TGT_USER" "$ESCAPED_PASS" \
            | "$CUR_PSQL" -v ON_ERROR_STOP=1 -h "$DB_HOST" -p "${PROFILES_PORT[$IDX]}" -U "${PROFILES_ADMIN[$IDX]}" -d postgres; then
            echo "[ERR]: Failed to update password for '$TGT_USER'." >&2
            return 1
        fi
    else
        echo "[INFO]: Creating new user '$TGT_USER'..."
        if ! printf "CREATE USER \"%s\" WITH PASSWORD '%s';\n" "$TGT_USER" "$ESCAPED_PASS" \
            | "$CUR_PSQL" -v ON_ERROR_STOP=1 -h "$DB_HOST" -p "${PROFILES_PORT[$IDX]}" -U "${PROFILES_ADMIN[$IDX]}" -d postgres; then
            echo "[ERR]: Failed to create user '$TGT_USER'." >&2
            return 1
        fi
    fi

    # Grants
    if [[ -n "$TGT_DB_GRANT" ]]; then
        local SAFE_DB_GRANT
        SAFE_DB_GRANT="$(sanitize_pg_ident "$TGT_DB_GRANT")"
        if [[ "$SAFE_DB_GRANT" != "$TGT_DB_GRANT" ]]; then
            echo "[WARN]: Sanitized grant database name to '$SAFE_DB_GRANT'"
            TGT_DB_GRANT="$SAFE_DB_GRANT"
        fi
        if [[ -z "$TGT_DB_GRANT" ]]; then
            echo "[ERR]: Grant database name is empty after sanitization. Skipping grants." >&2
            return 1
        fi

        local GRANT_SQL=""
        case "$GRANT_LEVEL" in
            2)
                GRANT_SQL="
GRANT CONNECT ON DATABASE \"${TGT_DB_GRANT}\" TO \"${TGT_USER}\";
GRANT USAGE ON SCHEMA public TO \"${TGT_USER}\";
GRANT SELECT ON ALL TABLES IN SCHEMA public TO \"${TGT_USER}\";
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT SELECT ON TABLES TO \"${TGT_USER}\";
"
                ;;
            3)
                GRANT_SQL="
GRANT ALL PRIVILEGES ON DATABASE \"${TGT_DB_GRANT}\" TO \"${TGT_USER}\";
GRANT ALL ON SCHEMA public TO \"${TGT_USER}\";
GRANT ALL PRIVILEGES ON ALL TABLES IN SCHEMA public TO \"${TGT_USER}\";
GRANT ALL PRIVILEGES ON ALL SEQUENCES IN SCHEMA public TO \"${TGT_USER}\";
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL PRIVILEGES ON TABLES TO \"${TGT_USER}\";
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL PRIVILEGES ON SEQUENCES TO \"${TGT_USER}\";
"
                ;;
            *)
                GRANT_SQL="
GRANT CONNECT, TEMP ON DATABASE \"${TGT_DB_GRANT}\" TO \"${TGT_USER}\";
GRANT USAGE, CREATE ON SCHEMA public TO \"${TGT_USER}\";
GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA public TO \"${TGT_USER}\";
GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA public TO \"${TGT_USER}\";
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT SELECT, INSERT, UPDATE, DELETE ON TABLES TO \"${TGT_USER}\";
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT USAGE, SELECT ON SEQUENCES TO \"${TGT_USER}\";
"
                ;;
        esac

        echo "[INFO]: Granting privileges on $TGT_DB_GRANT..."
        "$CUR_PSQL" -v ON_ERROR_STOP=1 -h "$DB_HOST" -p "${PROFILES_PORT[$IDX]}" -U "${PROFILES_ADMIN[$IDX]}" -d "$TGT_DB_GRANT" \
            -c "$GRANT_SQL"
    fi
}

# MAIN
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    migrate_legacy_config
    load_config

    # Check psql binary
    BIN_PSQL="$(command -v psql 2>/dev/null || true)"

    if [[ ! -x "$BIN_PSQL" ]]; then
        echo "Searching for 'psql' binaries..."
        mapfile -t FOUND_PSQLS < <(find_tool_candidates psql)

        if [[ ${#FOUND_PSQLS[@]} -eq 0 ]]; then
            echo "[ERR]: 'psql' binary not found. Install postgresql:" >&2
            echo "  apt install postgresql" >&2
            echo "# If you prefer to set up the service on your own:" >&2
            echo "  systemctl stop postgresql && systemctl disable postgresql && systemctl mask postgresql" >&2
            exit 1
        elif [[ ${#FOUND_PSQLS[@]} -eq 1 ]]; then
            BIN_PSQL="${FOUND_PSQLS[0]}"
            echo "Found one PostgreSQL version: $BIN_PSQL"
        else
            echo "Multiple PostgreSQL versions found:"
            for i in "${!FOUND_PSQLS[@]}"; do
                echo "  $i) ${FOUND_PSQLS[$i]}"
            done
            read -r -p "Select Version Index: " PSQL_IDX
            if [[ ! "$PSQL_IDX" =~ ^[0-9]+$ ]]; then
                echo "[ERR]: Invalid selection." >&2
                exit 1
            fi
            PSQL_IDX=$((10#$PSQL_IDX))
            if [[ -z "${FOUND_PSQLS[$PSQL_IDX]:-}" ]]; then
                echo "[ERR]: Invalid selection." >&2
                exit 1
            fi
            BIN_PSQL="${FOUND_PSQLS[$PSQL_IDX]}"
        fi

        if [[ -x "$BIN_PSQL" ]]; then
            PSQL_DIR="$(dirname "$BIN_PSQL")"
            CUSTOM_ENV_PATH="$PSQL_DIR"
            export PATH="$CUSTOM_ENV_PATH:$PATH"
            echo "[INFO]: Using PostgreSQL from $PSQL_DIR"
            save_config
        fi
    elif [[ -z "${CUSTOM_ENV_PATH:-}" ]]; then
        PSQL_DIR="$(dirname "$BIN_PSQL")"
        if [[ "$PSQL_DIR" != "/usr/bin" && "$PSQL_DIR" != "/bin" && "$PSQL_DIR" != "/usr/local/bin" ]]; then
            CUSTOM_ENV_PATH="$PSQL_DIR"
            export PATH="$CUSTOM_ENV_PATH:$PATH"
        fi
    fi

    while true; do
        echo ""
        echo "=== PostgreSQL Setup Tool ==="
        echo "1) Configure profiles (Edit/Add/Delete)"
        echo "2) Create local service instance (initdb)"
        echo "3) Create database (Dump/Drop/Create)"
        echo "4) Create/Update DB user"
        echo "5) Self Update (git pull)"
        echo "6) Exit"
        read -r -p "Select: " OPT

        case "$OPT" in
            1) update_conffile ;;
            2) create_instance ;;
            3) create_database ;;
            4) create_user ;;
            5) self_update ;;
            6) echo "Exiting."; exit 0 ;;
            *) echo "[ERR]: Invalid option." >&2 ;;
        esac
    done
fi
