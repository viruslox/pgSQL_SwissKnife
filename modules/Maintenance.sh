#!/bin/bash

# PostgreSQL SwissKnife -> Maintenance Task

REQUIRE_CONFIG=true
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"
load_config

DEAD_TUPLE_RATIO="${DEAD_TUPLE_RATIO:-0.1}"
MIN_DEAD_TUPLES="${MIN_DEAD_TUPLES:-50}"

if [[ ! "$DEAD_TUPLE_RATIO" =~ ^[0-9]+(\.[0-9]+)?$ ]]; then
    echo "[ERR]: Invalid DEAD_TUPLE_RATIO '$DEAD_TUPLE_RATIO'. Must be a non-negative number." >&2
    exit 1
fi
if [[ ! "$MIN_DEAD_TUPLES" =~ ^[0-9]+$ ]]; then
    echo "[ERR]: Invalid MIN_DEAD_TUPLES '$MIN_DEAD_TUPLES'. Must be a non-negative integer." >&2
    exit 1
fi
MIN_DEAD_TUPLES=$((10#$MIN_DEAD_TUPLES))

# Profile Selection (before tool resolution so profile-specific PG bin path is honored)
select_profile "Select Instance for Maintenance" || exit 1
if declare -F apply_profile_bin_path >/dev/null; then
    apply_profile_bin_path "$IDX"
fi

require_tools psql vacuumdb || exit 1

# Connection Setup
setup_connection

echo "Starting Maintenance: ${PROFILES_NAME[$IDX]}"
echo "Host: $DB_HOST | User: $DB_USER | Date: $(date)"

# Get list of all connectable non-template databases
DB_LIST="$(get_database_list)" || exit 1

MAINT_FAILED=0

while IFS= read -r DB; do
    [[ -z "$DB" ]] && continue
    echo "---------------------------------------------------"
    echo "[DB]: $DB"

    # 1. Missing Primary Keys Check (all user schemas, matched within the same schema)
    ERR_FILE="$(mktemp)"
    MISSING_PK=$("$BIN_PSQL" -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" -d "$DB" -t -A -c "
        SELECT t.table_schema || '.' || t.table_name
        FROM information_schema.tables t
        WHERE t.table_schema NOT IN ('pg_catalog', 'information_schema')
          AND t.table_type = 'BASE TABLE'
          AND NOT EXISTS (
              SELECT 1
              FROM information_schema.table_constraints c
              WHERE c.table_catalog = t.table_catalog
                AND c.table_schema = t.table_schema
                AND c.table_name = t.table_name
                AND c.constraint_type = 'PRIMARY KEY'
          )
        ORDER BY t.table_schema, t.table_name;" 2>"$ERR_FILE")
    PK_STATUS=$?
    PK_ERR="$(cat "$ERR_FILE")"
    rm -f "$ERR_FILE"

    if [[ $PK_STATUS -ne 0 ]]; then
        echo "[ERR]: Failed to check missing Primary Keys on '$DB': $PK_ERR" >&2
        MAINT_FAILED=1
    elif [[ -n "$MISSING_PK" ]]; then
        echo "[WARN]: Tables missing Primary Key:"
        echo "$MISSING_PK" | awk '{print "  - " $0}'
    else
        echo "[OK]: All user tables have PKs."
    fi

    # 2. Dead Tuples & Vacuum (schema-qualified, includes tables with 0 live tuples, requires minimum dead tuples)
    ERR_FILE="$(mktemp)"
    NEED_VACUUM=$("$BIN_PSQL" -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" -d "$DB" -t -A -c "
        SELECT quote_ident(schemaname) || '.' || quote_ident(relname)
        FROM pg_stat_user_tables
        WHERE (n_live_tup + n_dead_tup) > 0
          AND n_dead_tup >= $MIN_DEAD_TUPLES
          AND (n_dead_tup::float / (n_live_tup + n_dead_tup)::float) > $DEAD_TUPLE_RATIO;" 2>"$ERR_FILE")
    VAC_Q_STATUS=$?
    VAC_Q_ERR="$(cat "$ERR_FILE")"
    rm -f "$ERR_FILE"

    if [[ $VAC_Q_STATUS -ne 0 ]]; then
        echo "[ERR]: Failed to query dead tuple stats on '$DB': $VAC_Q_ERR" >&2
        MAINT_FAILED=1
    elif [[ -n "$NEED_VACUUM" ]]; then
        echo "[INFO]: Dead tuple threshold exceeded. Running VACUUM ANALYZE..."
        VACUUM_ARGS=()
        VACUUM_NAMES=()
        while IFS= read -r TBL; do
            [[ -z "$TBL" ]] && continue
            VACUUM_ARGS+=("-t" "$TBL")
            VACUUM_NAMES+=("$TBL")
        done <<< "$NEED_VACUUM"

        echo -n "  > Vacuuming tables: ${VACUUM_NAMES[*]} ... "
        if "$BIN_VACUUMDB" -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" -d "$DB" "${VACUUM_ARGS[@]}" -z; then
            echo "Done."
        else
            echo "FAILED." >&2
            MAINT_FAILED=1
        fi
    else
        echo "[OK]: No tables exceed dead tuple ratio ($DEAD_TUPLE_RATIO, min dead tuples: $MIN_DEAD_TUPLES)."
    fi
done <<< "$DB_LIST"

echo ""
if [[ "$MAINT_FAILED" -ne 0 ]]; then
    echo "[ERR]: Maintenance completed with errors." >&2
    exit 1
fi

echo "Maintenance complete."
exit 0
