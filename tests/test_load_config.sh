#!/bin/bash

# tests/test_load_config.sh

set -e

TEST_SUITE_DIR="$(mktemp -d)"
trap 'rm -rf "$TEST_SUITE_DIR"' EXIT

# Respect pre-set SUITE_DIR and CONFIG_FILE without touching repo
export SUITE_DIR="$TEST_SUITE_DIR"
CUSTOM_CFG="${TEST_SUITE_DIR}/custom.conf"
export CONFIG_FILE="$CUSTOM_CFG"

COMMON_SH="$(dirname "$0")/../modules/common.sh"
source "$COMMON_SH"

# 1. Verify CONFIG_FILE from environment was NOT overwritten by common.sh
if [[ "$CONFIG_FILE" != "$CUSTOM_CFG" ]]; then
    echo "FAILED: common.sh overwrote CONFIG_FILE from environment (got '$CONFIG_FILE')"
    exit 1
fi
echo "Success: common.sh respects pre-set CONFIG_FILE."

echo "--- Testing load_config error handling ---"

# 2. Missing config file with REQUIRE_CONFIG=true
CONFIG_FILE="${TEST_SUITE_DIR}/non_existent_config"
REQUIRE_CONFIG=true

ERROR_MSG_FILE="$(mktemp)"
set +e
(load_config > "$ERROR_MSG_FILE" 2>&1)
EXIT_CODE=$?
set -e

if [[ $EXIT_CODE -ne 1 ]]; then
    echo "FAILED: expected exit code 1, got $EXIT_CODE"
    rm -f "$ERROR_MSG_FILE"
    exit 1
fi

if ! grep -q "\[ERR\]: Configuration file not found. Run Setup.sh." "$ERROR_MSG_FILE"; then
    echo "FAILED: expected error message not found"
    cat "$ERROR_MSG_FILE"
    rm -f "$ERROR_MSG_FILE"
    exit 1
fi
rm -f "$ERROR_MSG_FILE"
echo "Success: load_config correctly exited with 1 and printed error message."

# 3. Missing config file with REQUIRE_CONFIG=false
REQUIRE_CONFIG=false
(load_config)
echo "Success: load_config correctly exited with 0 when config is not required."

# 4. Config file exists & preserves sparse array indices
CONFIG_FILE="${TEST_SUITE_DIR}/valid.conf"
cat << 'EOF' > "$CONFIG_FILE"
TEST_VAR='loaded'
PROFILES_NAME[0]="First"
PROFILES_NAME[2]="Third"
EOF
REQUIRE_CONFIG=true

unset PROFILES_NAME
load_config

if [[ "$TEST_VAR" != "loaded" ]]; then
    echo "FAILED: config file was not sourced correctly"
    exit 1
fi
if [[ "${PROFILES_NAME[2]}" != "Third" || -n "${PROFILES_NAME[1]:-}" ]]; then
    echo "FAILED: load_config did not preserve sparse array indices!"
    exit 1
fi
echo "Success: load_config correctly sourced config and preserved sparse indices."

echo "All load_config tests passed!"
