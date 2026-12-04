#!/bin/bash

# Common initialization for PostgreSQL SwissKnife modules

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SUITE_DIR="${SUITE_DIR:-$(cd "${SCRIPT_DIR}/.." && pwd)}"
CONFIG_FILE="${CONFIG_FILE:-${SUITE_DIR}/config/pgSQL_SwissKnife.conf}"

# Ensure essential directories exist with restricted permissions
init_suite() {
    (
        umask 077
        mkdir -p "${SUITE_DIR}/config"
        mkdir -p "${SUITE_DIR}/logs"
        mkdir -p "${SUITE_DIR}/backups"
        mkdir -p "${SUITE_DIR}/audits"
    )
}

# Migrate legacy config (called primarily by Setup.sh)
migrate_legacy_config() {
    if [[ -f "$CONFIG_FILE" ]]; then
        return 0
    fi

    local LEGACY_CANDIDATES=(
        "${HOME}/PostgreSQL_SwissKnife.conf"
        "${HOME}/pgSQL_SwissKnife.conf"
        "${SUITE_DIR}/config/PostgreSQL_SwissKnife.conf"
    )
    local LEGACY_CONFIG
    for LEGACY_CONFIG in "${LEGACY_CANDIDATES[@]}"; do
        if [[ -f "$LEGACY_CONFIG" && "$LEGACY_CONFIG" != "$CONFIG_FILE" ]]; then
            echo "[INFO]: Migrating configuration from $LEGACY_CONFIG to $CONFIG_FILE"
            mkdir -p "$(dirname "$CONFIG_FILE")"
            mv "$LEGACY_CONFIG" "$CONFIG_FILE"
            chmod 600 "$CONFIG_FILE" 2>/dev/null || true
            return 0
        fi
    done
}

# Load Configuration
load_config() {
    init_suite

    if [[ -f "$CONFIG_FILE" ]]; then
        # shellcheck source=/dev/null
        source "$CONFIG_FILE"
    elif [[ "${REQUIRE_CONFIG:-false}" == "true" ]]; then
        echo "[ERR]: Configuration file not found. Run Setup.sh." >&2
        exit 1
    fi

    # Apply Custom Path if Configured (avoid duplicate entries)
    if [[ -n "${CUSTOM_ENV_PATH:-}" ]]; then
        case ":$PATH:" in
            *":${CUSTOM_ENV_PATH}:"*) ;;
            *) export PATH="${CUSTOM_ENV_PATH}:$PATH" ;;
        esac
    fi

    # Ensure profile arrays exist without re-indexing sparse arrays
    declare -p PROFILES_NAME >/dev/null 2>&1 || PROFILES_NAME=()
    declare -p PROFILES_HOST >/dev/null 2>&1 || PROFILES_HOST=()
    declare -p PROFILES_PORT >/dev/null 2>&1 || PROFILES_PORT=()
    declare -p PROFILES_ADMIN >/dev/null 2>&1 || PROFILES_ADMIN=()
    declare -p PROFILES_DATA_DIR >/dev/null 2>&1 || PROFILES_DATA_DIR=()
    declare -p PROFILES_PSQL_VERS >/dev/null 2>&1 || PROFILES_PSQL_VERS=()
}

# Prepend profile-specific PostgreSQL bin path (if configured) to PATH
apply_profile_bin_path() {
    local P_IDX="${1:-${IDX:-}}"
    if [[ -z "$P_IDX" ]]; then
        return 0
    fi
    local P_PATH="${PROFILES_PSQL_VERS[$P_IDX]:-}"
    if [[ -z "$P_PATH" ]]; then
        return 0
    fi

    local RESOLVED_DIR=""
    if [[ -d "$P_PATH" ]]; then
        RESOLVED_DIR="$P_PATH"
    elif [[ -f "$P_PATH" ]]; then
        RESOLVED_DIR="$(dirname "$P_PATH")"
    elif [[ "$P_PATH" =~ ^[0-9]+(\.[0-9]+)?$ ]]; then
        if [[ -d "/usr/lib/postgresql/${P_PATH}/bin" ]]; then
            RESOLVED_DIR="/usr/lib/postgresql/${P_PATH}/bin"
        elif [[ -d "/usr/pgsql-${P_PATH}/bin" ]]; then
            RESOLVED_DIR="/usr/pgsql-${P_PATH}/bin"
        fi
    fi

    if [[ -n "$RESOLVED_DIR" ]]; then
        case ":$PATH:" in
            "${RESOLVED_DIR}:"*) ;;
            *) export PATH="${RESOLVED_DIR}:$PATH" ;;
        esac
    fi
}

# Sanitize a string for safe use in filenames / unit names
sanitize_profile_name() {
    printf '%s' "$1" | tr -cd '[:alnum:]'
}

# Sanitize a PostgreSQL identifier (database / role name)
sanitize_pg_ident() {
    printf '%s' "$1" | tr -cd '[:alnum:]_-'
}

# Finds tool candidates in well-known PostgreSQL and binary directories
find_tool_candidates() {
    local TOOL_NAME="$1"
    local SEARCH_DIRS=()
    local DIR

    # Expand well-known PostgreSQL and user binary directories (nullglob-safe)
    local CANDIDATE_PATTERNS=(
        /usr/lib/postgresql/*/bin
        /usr/pgsql-*/bin
        /opt/postgresql/*/bin
        /opt/pgsql/bin
        /opt/homebrew/opt/postgresql*/bin
        /usr/local/opt/postgresql*/bin
        /usr/local/pgsql/bin
        /usr/local/bin
        /usr/bin
        "${HOME}/.local/bin"
        "${HOME}/bin"
    )

    for DIR in "${CANDIDATE_PATTERNS[@]}"; do
        if [[ -d "$DIR" ]]; then
            SEARCH_DIRS+=("$DIR")
        fi
    done

    if [[ ${#SEARCH_DIRS[@]} -eq 0 ]]; then
        return 0
    fi

    find "${SEARCH_DIRS[@]}" -maxdepth 1 -name "$TOOL_NAME" \( -type f -o -type l \) -executable 2>/dev/null | sort -u -rV
}

# Resolves a tool and sets a global variable BIN_<NAME>
# Usage: resolve_tool <binary_name>
# Returns: 0 if found, 1 if not found.
resolve_tool() {
    local TOOL_NAME="$1"
    local VAR_NAME="BIN_$(printf '%s' "$TOOL_NAME" | tr '[:lower:]-' '[:upper:]_' | tr -cd '[:alnum:]_')"

    # 1. Check current PATH (using POSIX command -v, excluding shell functions/builtins via -x)
    local TOOL_PATH=""
    TOOL_PATH="$(command -v "$TOOL_NAME" 2>/dev/null || true)"

    if [[ -n "$TOOL_PATH" && -x "$TOOL_PATH" ]]; then
        printf -v "$VAR_NAME" "%s" "$TOOL_PATH"
        return 0
    fi

    # 2. Search well-known locations
    local CANDIDATES=()
    mapfile -t CANDIDATES < <(find_tool_candidates "$TOOL_NAME")

    if [[ ${#CANDIDATES[@]} -gt 0 && -x "${CANDIDATES[0]}" ]]; then
        TOOL_PATH="${CANDIDATES[0]}"
        printf -v "$VAR_NAME" "%s" "$TOOL_PATH"
        return 0
    fi

    # Unset the variable if not found, to avoid stale values
    unset "$VAR_NAME"
    return 1
}

# Requires a single tool. Returns 1 if not found.
# Usage: require_tool <binary_name>
require_tool() {
    local TOOL_NAME="$1"
    if ! resolve_tool "$TOOL_NAME"; then
        echo "[ERR]: '$TOOL_NAME' binary not found. Please install it." >&2
        return 1
    fi
    return 0
}

# Requires multiple tools.
# Usage: require_tools <binary1> [binary2] ...
require_tools() {
    local FAILED=0
    local TOOL
    for TOOL in "$@"; do
        require_tool "$TOOL" || FAILED=1
    done
    return "$FAILED"
}

select_profile() {
    local PROMPT_TEXT="${1:-Select Instance}"

    if [[ -n "${TARGET_PROFILE_IDX:-}" ]]; then
        IDX="$TARGET_PROFILE_IDX"
        echo "[INFO]: Running in AUTOMATION mode for profile index: $IDX"
    else
        if [[ ${#PROFILES_NAME[@]} -eq 0 ]]; then
            echo "[ERR]: No profiles configured." >&2
            return 1
        fi

        echo "$PROMPT_TEXT"
        local i
        for i in "${!PROFILES_NAME[@]}"; do
            echo "  $i) ${PROFILES_NAME[$i]} [Host: ${PROFILES_HOST[$i]}]"
        done
        read -r -p "Select Profile Index: " IDX
    fi

    # Validate numeric input
    if [[ ! "$IDX" =~ ^[0-9]+$ ]]; then
        echo "[ERR]: Invalid profile index. Must be a number." >&2
        return 1
    fi

    # Force base-10 interpretation to prevent octal errors (e.g., 08, 09)
    IDX=$((10#$IDX))

    if [[ -z "${PROFILES_NAME[$IDX]:-}" ]]; then
        echo "[ERR]: Invalid profile index." >&2
        return 1
    fi
    return 0
}

# Resolve DB_HOST to local Unix socket directory when using Peer Auth
resolve_socket_host() {
    local P_IDX="${1:-$IDX}"
    local DATA_DIR="${PROFILES_DATA_DIR[$P_IDX]:-}"
    if [[ -z "${PGPASSWORD:-}" && -n "$DATA_DIR" ]]; then
        if [[ "$DB_HOST" == "localhost" || "$DB_HOST" == "127.0.0.1" || "$DB_HOST" == "::1" ]]; then
            local SOCKET_DIR="$DATA_DIR"
            # If postmaster.pid is readable, line 5 contains the real unix_socket_directories path
            if [[ -r "${DATA_DIR}/postmaster.pid" ]]; then
                local PID_SOCK
                PID_SOCK="$(sed -n '5p' "${DATA_DIR}/postmaster.pid" 2>/dev/null || true)"
                if [[ -n "$PID_SOCK" && -d "$PID_SOCK" ]]; then
                    SOCKET_DIR="$PID_SOCK"
                fi
            fi
            DB_HOST="$SOCKET_DIR"
            echo "[INFO]: Switching to Socket Connection for Peer Auth: $DB_HOST"
        fi
    fi
}

setup_connection() {
    DB_HOST="${PROFILES_HOST[$IDX]}"
    DB_PORT="${PROFILES_PORT[$IDX]}"
    DB_USER="${PROFILES_ADMIN[$IDX]}"

    # Auth Handling (Interactive)
    if [[ ( -t 0 || -n "${TEST_INTERACTIVE:-}" ) && -z "${TARGET_PROFILE_IDX:-}" ]]; then
        echo -n "Password for $DB_USER (Enter for Peer/.pgpass): "
        IFS= read -rs DB_PASS
        echo ""
        if [[ -n "$DB_PASS" ]]; then
            export PGPASSWORD="$DB_PASS"
        else
            unset PGPASSWORD
        fi
    fi

    resolve_socket_host "$IDX"
}

get_database_list() {
    # Fetches list of all connectable non-template databases
    # Requires variables: BIN_PSQL, DB_HOST, DB_PORT, DB_USER
    local LIST ERR_OUT ERR_FILE STATUS
    ERR_FILE="$(mktemp)"
    LIST=$("$BIN_PSQL" -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" -d postgres -t -A -c "SELECT datname FROM pg_database WHERE datistemplate = false AND datallowconn = true;" 2>"$ERR_FILE")
    STATUS=$?
    ERR_OUT="$(cat "$ERR_FILE")"
    rm -f "$ERR_FILE"

    if [[ $STATUS -ne 0 || -z "$LIST" ]]; then
        echo "[ERR]: Unable to retrieve database list. Check connection/auth." >&2
        if [[ -n "$ERR_OUT" ]]; then
            echo "[ERR]: $ERR_OUT" >&2
        fi
        return 1
    fi
    printf '%s\n' "$LIST"
}
