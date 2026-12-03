#!/bin/bash

# PostgreSQL SwissKnife -> Systemd Installer

# Quote a systemd ExecStart/WorkingDirectory path only if it contains whitespace or quotes
systemd_quote_path() {
    local P="$1"
    if [[ "$P" =~ [[:space:]\"] ]]; then
        P="${P//\\/\\\\}"
        P="${P//\"/\\\"}"
        printf '"%s"' "$P"
    else
        printf '%s' "$P"
    fi
}

create_unit() {
    local TYPE="$1"      # "backup" or "maint"
    local SCRIPT="$2"
    local SCHEDULE="$3"
    local DESC="$4"

    # Reject newlines to prevent systemd directive injection
    if [[ "$SCHEDULE" == *$'\n'* || "$DESC" == *$'\n'* || "$PROFILE_NAME" == *$'\n'* ]]; then
        echo "[ERR]: Invalid multiline value in unit parameters." >&2
        return 1
    fi

    # Validate OnCalendar expression when systemd-analyze is available
    if command -v systemd-analyze >/dev/null 2>&1; then
        if ! systemd-analyze calendar "$SCHEDULE" >/dev/null 2>&1; then
            echo "[ERR]: Invalid systemd OnCalendar schedule: '$SCHEDULE'" >&2
            return 1
        fi
    fi

    if [[ -z "${SAFE_NAME:-}" ]]; then
        echo "[ERR]: SAFE_NAME is empty. Cannot create systemd unit." >&2
        return 1
    fi

    SERVICE_NAME="pg_${TYPE}_${SAFE_NAME}"
    mkdir -p "$SYSTEMD_USER_DIR"

    echo "[INFO]: Configuring $SERVICE_NAME..."

    local QUOTED_WORKDIR QUOTED_EXEC
    QUOTED_WORKDIR="$(systemd_quote_path "${SUITE_DIR}/modules")"
    QUOTED_EXEC="$(systemd_quote_path "${SUITE_DIR}/modules/${SCRIPT}")"

    # Service Unit
    (umask 077 && cat > "${SYSTEMD_USER_DIR}/${SERVICE_NAME}.service") <<EOF
[Unit]
Description=$DESC (${PROFILE_NAME})

[Service]
Type=oneshot
WorkingDirectory=${QUOTED_WORKDIR}
ExecStart=${QUOTED_EXEC}
Environment="CONFIG_FILE=${CONFIG_FILE}"
Environment="TARGET_PROFILE_IDX=${IDX}"

StandardOutput=journal
StandardError=journal
EOF

    # Timer Unit
    (umask 077 && cat > "${SYSTEMD_USER_DIR}/${SERVICE_NAME}.timer") <<EOF
[Unit]
Description=Timer for $SERVICE_NAME

[Timer]
OnCalendar=$SCHEDULE
Persistent=true

[Install]
WantedBy=timers.target
EOF

    # Reload and Enable
    if ! systemctl --user daemon-reload; then
        echo "[ERR]: Failed to reload systemd user daemon." >&2
        return 1
    fi
    if ! systemctl --user enable --now "${SERVICE_NAME}.timer"; then
        echo "[ERR]: Failed to enable timer '${SERVICE_NAME}.timer'." >&2
        return 1
    fi

    echo "[SUCCESS]: ${SERVICE_NAME} active. Schedule: $SCHEDULE"
    return 0
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    # Sanity Check
    if [[ $EUID -eq 0 ]]; then
        echo "[ERR]: Do NOT run this as root. Run as the service user." >&2
        exit 1
    fi

    # Systemd Requirements
    export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"

    # Environment
    USER_HOME="${HOME}"
    REQUIRE_CONFIG=true
    source "$(dirname "${BASH_SOURCE[0]}")/common.sh"
    load_config
    SYSTEMD_USER_DIR="${USER_HOME}/.config/systemd/user"

    require_tools systemctl || exit 1

    # Checking Lingering
    CURRENT_USER="$(id -un)"
    if command -v loginctl >/dev/null 2>&1; then
        LINGER_STATUS="$(loginctl show-user "$CURRENT_USER" --property=Linger 2>/dev/null || true)"
        if [[ "$LINGER_STATUS" == "Linger=no" ]]; then
            echo "[INFO]: Enabling lingering for user ${CURRENT_USER}..."
            if loginctl enable-linger "$CURRENT_USER"; then
                echo "[SUCCESS]: Lingering enabled."
            else
                echo "[WARN]: Could not enable lingering. Timers may stop on logout."
                echo "       Ask admin to run: loginctl enable-linger ${CURRENT_USER}"
            fi
        fi
    else
        echo "[WARN]: 'loginctl' not found. Cannot check lingering status."
    fi

    select_profile "Select Profile" || exit 1

    PROFILE_NAME="${PROFILES_NAME[$IDX]}"
    SAFE_NAME="$(sanitize_profile_name "$PROFILE_NAME")"
    if [[ -z "$SAFE_NAME" ]]; then
        echo "[ERR]: Invalid profile name '$PROFILE_NAME'. Resulted in empty safe name." >&2
        exit 1
    fi

    # Remind user about ~/.pgpass when using non-local / password-based profiles
    PROFILE_HOST="${PROFILES_HOST[$IDX]:-}"
    PROFILE_DATA="${PROFILES_DATA_DIR[$IDX]:-}"
    if [[ -z "$PROFILE_DATA" || ( "$PROFILE_HOST" != "localhost" && "$PROFILE_HOST" != "127.0.0.1" && "$PROFILE_HOST" != "::1" ) ]]; then
        echo "[NOTICE]: Profile '$PROFILE_NAME' uses TCP authentication ($PROFILE_HOST)."
        echo "          Ensure ~/.pgpass (chmod 600) is configured for unattended systemd runs."
    fi

    UNIT_FAILED=0

    # Backup Configuration
    echo ""
    read -r -p "Enable automated BACKUPS for '$PROFILE_NAME'? [y/N]: " DO_BACKUP
    if [[ "$DO_BACKUP" =~ ^[Yy]$ ]]; then
        read -r -p "  Enter Schedule [daily]: " SCHED
        SCHED="${SCHED:-daily}"
        create_unit "backup" "Backup.sh" "$SCHED" "PostgreSQL Backup Strategy" || UNIT_FAILED=1
    fi

    # Maintenance Configuration
    echo ""
    read -r -p "Enable automated MAINTENANCE for '$PROFILE_NAME'? [y/N]: " DO_MAINT
    if [[ "$DO_MAINT" =~ ^[Yy]$ ]]; then
        read -r -p "  Enter Schedule [weekly]: " SCHED
        SCHED="${SCHED:-weekly}"
        create_unit "maint" "Maintenance.sh" "$SCHED" "PostgreSQL Maintenance Tasks" || UNIT_FAILED=1
    fi

    if [[ "$UNIT_FAILED" -ne 0 ]]; then
        echo "[ERR]: One or more systemd units failed to configure." >&2
        exit 1
    fi

    echo ""
    echo "[DONE]: User-level Systemd setup complete."
    echo "        Check status: systemctl --user list-timers"
    echo "        Check logs:   journalctl --user -u pg_backup_${SAFE_NAME}"
    exit 0
fi
