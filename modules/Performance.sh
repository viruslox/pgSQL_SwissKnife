#!/bin/bash

# PostgreSQL SwissKnife -> Performance Monitor

# --- Execution Helper ---
run_query() {
    local query="$1"
    shift
    if ! "$BIN_PSQL" -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" -d "$DB_NAME" -t -A "$@" -c "$query"; then
        echo "[FAIL]: Query failed. Check connection or permissions." >&2
        exit 1
    fi
}

# Helper to trim leading/trailing newlines
clean() {
    local var="$1"
    while [[ "$var" == $'\n'* ]]; do var="${var#$'\n'}"; done
    while [[ "$var" == *$'\n' ]]; do var="${var%$'\n'}"; done
    [[ -n "$var" ]] && printf "%s\n" "$var"
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    REQUIRE_CONFIG=true
    source "$(dirname "${BASH_SOURCE[0]}")/common.sh"
    load_config

    # Profile Selection (before tool resolution so profile-specific PG bin path is honored)
    select_profile "Select Target Instance" || exit 1
    if declare -F apply_profile_bin_path >/dev/null; then
        apply_profile_bin_path "$IDX"
    fi

    require_tools psql || exit 1

    # Connection Setup
    setup_connection

    if [[ -n "${TARGET_DB_NAME:-}" ]]; then
        DB_NAME="$TARGET_DB_NAME"
    elif [[ -t 0 || -z "${TARGET_PROFILE_IDX:-}" ]]; then
        echo -n "Target Database Name [default: postgres]: "
        read -r DB_NAME
        DB_NAME="${DB_NAME:-postgres}"
    else
        DB_NAME="postgres"
    fi

    echo "Performance audit: ${PROFILES_NAME[$IDX]} ($DB_NAME)"
    echo "Time: $(date +%Y-%m-%dT%H:%M:%S)"

    # Consolidated Query Execution
    FULL_QUERY="
    SELECT
      CASE
        WHEN COALESCE(sum(heap_blks_hit), 0) + COALESCE(sum(heap_blks_read), 0)
           + COALESCE(sum(idx_blks_hit), 0) + COALESCE(sum(idx_blks_read), 0) = 0
        THEN 'Hit Ratio: N/A (no user table/index I/O yet)'
        ELSE 'Hit Ratio: ' || ROUND(
          (COALESCE(sum(heap_blks_hit), 0) + COALESCE(sum(idx_blks_hit), 0))::numeric
          / (COALESCE(sum(heap_blks_hit), 0) + COALESCE(sum(heap_blks_read), 0)
           + COALESCE(sum(idx_blks_hit), 0) + COALESCE(sum(idx_blks_read), 0)) * 100, 2
        ) || '%'
      END
    FROM pg_statio_user_tables;
    SELECT '---SEPARATOR---';
    SELECT 'Active: ' || count(*) FILTER (WHERE state = 'active' AND pid <> pg_backend_pid())
        || ' | Total: ' || count(*)
        || ' / Max: ' || current_setting('max_connections')
    FROM pg_stat_activity;
    SELECT '---SEPARATOR---';
    SELECT pid || ' | ' || usename || ' | ' || (now() - query_start)::text || ' | '
        || regexp_replace(left(query, 80), E'[\\n\\r]+', ' ', 'g')
    FROM pg_stat_activity
    WHERE state = 'active'
      AND datname = current_database()
      AND pid <> pg_backend_pid()
      AND (now() - query_start) > interval '1 second';
    SELECT '---SEPARATOR---';
    SELECT pg_size_pretty(pg_database_size(current_database()));
    "

    if ! RAW_OUTPUT="$(run_query "$FULL_QUERY")"; then
        [[ -n "$RAW_OUTPUT" ]] && echo "$RAW_OUTPUT" >&2
        exit 1
    fi

    # Parse Output (use SECTION_IDX to avoid clobbering profile IDX)
    METRIC1=""
    METRIC2=""
    METRIC3=""
    METRIC4=""
    SECTION_IDX=1

    while IFS= read -r line; do
        if [[ "$line" == "---SEPARATOR---" ]]; then
            ((SECTION_IDX++))
        else
            case "$SECTION_IDX" in
                1) METRIC1="${METRIC1}${METRIC1:+$'\n'}${line}" ;;
                2) METRIC2="${METRIC2}${METRIC2:+$'\n'}${line}" ;;
                3) METRIC3="${METRIC3}${METRIC3:+$'\n'}${line}" ;;
                4) METRIC4="${METRIC4}${METRIC4:+$'\n'}${line}" ;;
            esac
        fi
    done <<< "$RAW_OUTPUT"

    # 1. Cache Hit Ratio
    echo ""
    echo "[METRIC]: Cache Hit Ratio (Target: >99%)"
    clean "$METRIC1" || true

    # 2. Active Connections
    echo ""
    echo "[METRIC]: Active Connections (Cluster-wide)"
    clean "$METRIC2" || true

    # 3. Slow Queries (>1 second)
    echo ""
    echo "[METRIC]: Slow Queries (> 1s in $DB_NAME)"
    SLOW_Q="$(clean "$METRIC3" || true)"

    if [[ -z "$SLOW_Q" ]]; then
        echo "[OK]: No slow queries detected."
    else
        echo "PID | User | Duration | Query Snippet"
        echo "$SLOW_Q"
    fi

    # 4. DB Size
    echo ""
    echo "[METRIC]: Database Size"
    clean "$METRIC4" || true

    echo ""
    echo "Performance audit complete"
    exit 0
fi
