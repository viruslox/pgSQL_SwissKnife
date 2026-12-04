#!/bin/bash

# PostgreSQL SwissKnife -> Backup Strategy

REQUIRE_CONFIG=true
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"
load_config

DEFAULT_RETENTION_DAYS="${RETENTION_DAYS:-30}"
DEFAULT_MIN_COPIES="${MIN_COPIES:-5}"

if [[ ! "$DEFAULT_RETENTION_DAYS" =~ ^[0-9]+$ ]]; then
    echo "[ERR]: Invalid RETENTION_DAYS '$DEFAULT_RETENTION_DAYS'. Must be a non-negative integer." >&2
    exit 1
fi
if [[ ! "$DEFAULT_MIN_COPIES" =~ ^[0-9]+$ ]]; then
    echo "[ERR]: Invalid MIN_COPIES '$DEFAULT_MIN_COPIES'. Must be a non-negative integer." >&2
    exit 1
fi
DEFAULT_RETENTION_DAYS=$((10#$DEFAULT_RETENTION_DAYS))
DEFAULT_MIN_COPIES=$((10#$DEFAULT_MIN_COPIES))

# Profile Selection (before tool resolution so profile-specific PG bin path is honored)
select_profile "Select Instance for Backup" || exit 1
if declare -F apply_profile_bin_path >/dev/null; then
    apply_profile_bin_path "$IDX"
fi

require_tools psql pg_dump xargs || exit 1
resolve_tool gzip || true

PROFILE_NAME="${PROFILES_NAME[$IDX]}"
SAFE_NAME="$(printf '%s' "$PROFILE_NAME" | tr -cd '[:alnum:]')"

if [[ -z "$SAFE_NAME" ]]; then
    echo "[ERR]: Invalid profile name '$PROFILE_NAME'. Resulted in empty safe name." >&2
    exit 1
fi

setup_connection

# Directory Setup: Use a subfolder for this specific profile
if [[ -z "${SUITE_DIR:-}" ]]; then
    echo "[ERR]: SUITE_DIR is not set." >&2
    exit 1
fi

# Resolve SUITE_DIR to absolute path safely
ABS_SUITE_DIR="$(cd "${SUITE_DIR}" 2>/dev/null && pwd)"
if [[ -z "$ABS_SUITE_DIR" ]]; then
    echo "[ERR]: Could not resolve SUITE_DIR ('$SUITE_DIR') to an absolute path." >&2
    exit 1
fi

# Ensure all created directories and files (dumps, logs) have restricted permissions
umask 077

BACKUP_ROOT="${ABS_SUITE_DIR}/backups"
BACKUP_DIR="${BACKUP_ROOT}/${SAFE_NAME}"
LOGS_DIR="${ABS_SUITE_DIR}/logs"
mkdir -p "$BACKUP_DIR" "$LOGS_DIR"

TIMESTAMP="$(date +%Y%m%d_%H%M%S)"

echo "=== Starting Backup Strategy: $PROFILE_NAME ==="
echo "Target Dir: $BACKUP_DIR"

# --- Database Discovery ---
DB_LIST="$(get_database_list)" || exit 1

export ABS_SUITE_DIR LOGS_DIR SAFE_NAME TIMESTAMP BACKUP_DIR BIN_GZIP BIN_PG_DUMP DB_HOST DB_PORT DB_USER PGPASSWORD

safe_db_filename() {
    local DB="$1"
    local SAFE_DB
    SAFE_DB="$(printf '%s' "$DB" | tr -cd '[:alnum:]_-')"
    if [[ -z "$SAFE_DB" ]]; then
        SAFE_DB="db_$(printf '%s' "$DB" | cksum | awk '{print $1}')"
    elif [[ "$SAFE_DB" != "$DB" ]]; then
        SAFE_DB="${SAFE_DB}_$(printf '%s' "$DB" | cksum | awk '{print $1}')"
    fi
    printf '%s' "$SAFE_DB"
}
export -f safe_db_filename

perform_backup() {
    local DB="$1"
    [[ -z "$DB" ]] && return 0

    local SAFE_DB
    SAFE_DB="$(safe_db_filename "$DB")"

    local LOG_FILE="${LOGS_DIR}/${SAFE_NAME}_${TIMESTAMP}_${SAFE_DB}.log"
    local MSG="[INFO]: Dumping '$DB'... "
    local DUMP_FILE=""
    local DUMP_STATUS=0

    umask 077
    if [[ -n "${BIN_GZIP:-}" && -x "$BIN_GZIP" ]]; then
        DUMP_FILE="${BACKUP_DIR}/${TIMESTAMP}_${SAFE_DB}.sql.gz"
        "$BIN_PG_DUMP" -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" -d "$DB" -Fp -C 2> "$LOG_FILE" | "$BIN_GZIP" > "$DUMP_FILE"
        local P_STATUS=("${PIPESTATUS[@]}")
        if [[ ${P_STATUS[0]} -eq 0 && ${P_STATUS[1]} -eq 0 ]]; then
            DUMP_STATUS=0
        else
            DUMP_STATUS=1
        fi
    else
        DUMP_FILE="${BACKUP_DIR}/${TIMESTAMP}_${SAFE_DB}.sql"
        "$BIN_PG_DUMP" -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" -d "$DB" -Fp -C > "$DUMP_FILE" 2> "$LOG_FILE"
        DUMP_STATUS=$?
    fi

    if [[ $DUMP_STATUS -eq 0 ]]; then
        MSG+="Success."
        rm -f "$LOG_FILE"
        echo "$MSG"
        return 0
    else
        # Remove empty/corrupt dump file so it does not pollute retention counts
        rm -f "$DUMP_FILE"
        MSG+="FAILED. Check ${LOG_FILE}"
        echo "$MSG" >&2
        return 1
    fi
}
export -f perform_backup

# Run backups in parallel (capped by default to avoid overloading PG server; override with BACKUP_JOBS)
if [[ -n "${BACKUP_JOBS:-}" ]]; then
    if [[ ! "$BACKUP_JOBS" =~ ^[1-9][0-9]*$ ]]; then
        echo "[ERR]: Invalid BACKUP_JOBS '$BACKUP_JOBS'. Must be a positive integer." >&2
        exit 1
    fi
    JOBS="$BACKUP_JOBS"
else
    CPU_COUNT="$(nproc 2>/dev/null || echo 4)"
    JOBS=$(( CPU_COUNT > 4 ? 4 : CPU_COUNT ))
fi

BACKUP_FAILED=0
if ! printf '%s\n' "$DB_LIST" | xargs -r -d '\n' -P "$JOBS" -I {} bash -c 'perform_backup "$@"' _ {}; then
    BACKUP_FAILED=1
fi

echo "--- Checking Retention Policy (Per-Database) ---"

# Exact timestamp globs (YYYYMMDD_HHMM and YYYYMMDD_HHMMSS) prevent suffix collisions (e.g. 'app' matching 'my_app')
TS_MIN='[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]_[0-9][0-9][0-9][0-9]'
TS_SEC="${TS_MIN}[0-9][0-9]"

# Per-database retention: always keep at least DEFAULT_MIN_COPIES newest valid backups per DB,
# and among older copies delete only those older than DEFAULT_RETENTION_DAYS.
while IFS= read -r DB; do
    [[ -z "$DB" ]] && continue
    SAFE_DB="$(safe_db_filename "$DB")"

    mapfile -t DB_FILES < <(
        find "$BACKUP_DIR" -maxdepth 1 -type f \( \
            -name "${TS_MIN}_${SAFE_DB}.sql" -o \
            -name "${TS_MIN}_${SAFE_DB}.sql.gz" -o \
            -name "${TS_SEC}_${SAFE_DB}.sql" -o \
            -name "${TS_SEC}_${SAFE_DB}.sql.gz" \
        \) -printf '%T@ %p\n' 2>/dev/null \
            | sort -rn \
            | cut -d' ' -f2-
    )

    TOTAL_FILES=${#DB_FILES[@]}
    if [[ "$TOTAL_FILES" -le "$DEFAULT_MIN_COPIES" ]]; then
        echo "[SKIP]: '$DB' backups ($TOTAL_FILES) <= Min Limit ($DEFAULT_MIN_COPIES). No deletion."
        continue
    fi

    echo "[INFO]: '$DB' backups ($TOTAL_FILES) > Min ($DEFAULT_MIN_COPIES). Checking expiration (>${DEFAULT_RETENTION_DAYS}d)..."
    CLEANED_COUNT=0
    for ((i = DEFAULT_MIN_COPIES; i < TOTAL_FILES; i++)); do
        CANDIDATE="${DB_FILES[$i]}"
        if [[ -n "$(find "$CANDIDATE" -maxdepth 0 -mtime +"$DEFAULT_RETENTION_DAYS" -print 2>/dev/null)" ]]; then
            if rm -f "$CANDIDATE"; then
                CLEANED_COUNT=$((CLEANED_COUNT + 1))
            fi
        fi
    done

    if [[ "$CLEANED_COUNT" -gt 0 ]]; then
        echo "[INFO]: Deleted $CLEANED_COUNT expired backup(s) for '$DB'."
    else
        echo "[INFO]: No expired backups found for '$DB'."
    fi
done <<< "$DB_LIST"

if [[ "$BACKUP_FAILED" -ne 0 ]]; then
    echo "[ERR]: Backup procedure finished with one or more failures." >&2
    exit 1
fi

echo "=== Backup Procedure Complete ==="
exit 0
