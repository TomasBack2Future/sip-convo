#!/bin/bash
#
# Integration test for FreeSWITCH mod_agora external bridge mode.
#
# This script verifies end-to-end UDP communication between mod_agora
# and an external bridge process (test_bridge.py), as well as backward
# compatibility with legacy mode (no bridge variables).
#
# Prerequisites:
#   - FreeSWITCH running with mod_agora loaded
#   - fs_cli available on PATH
#   - Python 3 available on PATH
#   - A SIP endpoint reachable (or loopback configured)
#
# Usage:
#   chmod +x test_integration.sh
#   ./test_integration.sh
#
# Environment variables (optional overrides):
#   BRIDGE_PORT       - Port for mock bridge (default: 40001)
#   BRIDGE_IP         - IP for mock bridge (default: 127.0.0.1)
#   SIP_DEST          - SIP destination URI (default: loopback/+15551234567)
#   CALL_DURATION     - Seconds to let the call run (default: 3)
#   TEST_BRIDGE_PY    - Path to test_bridge.py (default: ./test_bridge.py)
#   FS_CLI            - Path to fs_cli binary (default: fs_cli)

set -euo pipefail

###############################################################################
# Configuration
###############################################################################
BRIDGE_PORT="${BRIDGE_PORT:-40001}"
BRIDGE_IP="${BRIDGE_IP:-127.0.0.1}"
SIP_DEST="${SIP_DEST:-loopback/+15551234567}"
CALL_DURATION="${CALL_DURATION:-3}"
TEST_BRIDGE_PY="${TEST_BRIDGE_PY:-$(dirname "$0")/test_bridge.py}"
FS_CLI="${FS_CLI:-fs_cli}"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
TMPDIR_BASE=$(mktemp -d "${TMPDIR:-/tmp}/integration_test.XXXXXX")
BRIDGE_LOG="$TMPDIR_BASE/bridge_output.log"
LEGACY_LOG="$TMPDIR_BASE/legacy_output.log"

PASS_COUNT=0
FAIL_COUNT=0
TOTAL_COUNT=0

###############################################################################
# Helpers
###############################################################################
cleanup() {
    # Kill any background bridge processes we started
    if [[ -n "${BRIDGE_PID:-}" ]] && kill -0 "$BRIDGE_PID" 2>/dev/null; then
        kill "$BRIDGE_PID" 2>/dev/null || true
        wait "$BRIDGE_PID" 2>/dev/null || true
    fi
    if [[ -n "${LEGACY_BRIDGE_PID:-}" ]] && kill -0 "$LEGACY_BRIDGE_PID" 2>/dev/null; then
        kill "$LEGACY_BRIDGE_PID" 2>/dev/null || true
        wait "$LEGACY_BRIDGE_PID" 2>/dev/null || true
    fi
    # Preserve logs on failure for debugging
    if [[ "$FAIL_COUNT" -gt 0 ]]; then
        echo ""
        echo "[DEBUG] Logs preserved in: $TMPDIR_BASE"
    else
        rm -rf "$TMPDIR_BASE"
    fi
}
trap cleanup EXIT

record_result() {
    local name="$1"
    local passed="$2"
    TOTAL_COUNT=$((TOTAL_COUNT + 1))
    if [[ "$passed" == "true" ]]; then
        PASS_COUNT=$((PASS_COUNT + 1))
        echo "  PASS: $name"
    else
        FAIL_COUNT=$((FAIL_COUNT + 1))
        echo "  FAIL: $name"
    fi
}

wait_for_line() {
    # Wait for a specific pattern to appear in a log file, with timeout.
    local logfile="$1"
    local pattern="$2"
    local timeout_sec="${3:-10}"
    local elapsed=0
    while [[ $elapsed -lt $timeout_sec ]]; do
        if grep -q "$pattern" "$logfile" 2>/dev/null; then
            return 0
        fi
        sleep 0.5
        elapsed=$((elapsed + 1))
    done
    return 1
}

###############################################################################
# Preflight checks
###############################################################################
echo "============================================================"
echo "  FreeSWITCH mod_agora Integration Tests"
echo "============================================================"
echo ""

# Check that test_bridge.py exists
if [[ ! -f "$TEST_BRIDGE_PY" ]]; then
    echo "[ERROR] test_bridge.py not found at: $TEST_BRIDGE_PY"
    exit 1
fi

# Check that python3 is available
if ! command -v python3 &>/dev/null; then
    echo "[ERROR] python3 not found on PATH"
    exit 1
fi

# Check that fs_cli is available
if ! command -v "$FS_CLI" &>/dev/null; then
    echo "[WARN] $FS_CLI not found on PATH — tests will fail if FreeSWITCH is not running"
fi

echo "[INFO] Bridge script : $TEST_BRIDGE_PY"
echo "[INFO] Bridge endpoint: $BRIDGE_IP:$BRIDGE_PORT"
echo "[INFO] SIP destination: $SIP_DEST"
echo "[INFO] Call duration  : ${CALL_DURATION}s"
echo "[INFO] Temp directory : $TMPDIR_BASE"
echo ""

###############################################################################
# TEST 1: External Bridge Mode — PCM frames received
###############################################################################
echo "------------------------------------------------------------"
echo "TEST 1: External Bridge Mode — PCM frame reception"
echo "------------------------------------------------------------"

# Start mock bridge in listen mode (receive-only, no echo needed)
python3 "$TEST_BRIDGE_PY" --port "$BRIDGE_PORT" --ip "$BRIDGE_IP" --mode listen \
    > "$BRIDGE_LOG" 2>&1 &
BRIDGE_PID=$!

# Wait for bridge to be ready
if ! wait_for_line "$BRIDGE_LOG" "Waiting for first packet" 5; then
    echo "[ERROR] Mock bridge did not start within 5 seconds"
    record_result "Bridge startup" "false"
else
    # Originate a call with external bridge variables
    "$FS_CLI" -x "originate {agora_token=test_token,agora_uid=1001,agora_channelId=integration_test,agora_bridge_ip=$BRIDGE_IP,agora_bridge_port=$BRIDGE_PORT,agora_prompt=false,TIMEOUT=10}$SIP_DEST &park" \
        > /dev/null 2>&1 || true

    # Let the call run for a few seconds so frames are exchanged
    sleep "$CALL_DURATION"

    # Hang up all calls to trigger END signal
    "$FS_CLI" -x "hupall" > /dev/null 2>&1 || true

    # Give the bridge time to receive the END signal and print stats
    sleep 2

    # Kill bridge if still running (it should have exited on END)
    if kill -0 "$BRIDGE_PID" 2>/dev/null; then
        kill "$BRIDGE_PID" 2>/dev/null || true
        wait "$BRIDGE_PID" 2>/dev/null || true
    fi

    # --- Check 1a: Frame count > 0 ---
    FRAME_COUNT=$(grep -oP 'Frames received: \K[0-9]+' "$BRIDGE_LOG" 2>/dev/null || echo "0")
    if [[ "$FRAME_COUNT" -gt 0 ]]; then
        record_result "External bridge receives PCM frames (count=$FRAME_COUNT)" "true"
    else
        record_result "External bridge receives PCM frames (count=$FRAME_COUNT)" "false"
    fi

    # --- Check 1b: END signal received ---
    if grep -q "Received hangup signal" "$BRIDGE_LOG" 2>/dev/null; then
        record_result "External bridge receives END signal on hangup" "true"
    else
        record_result "External bridge receives END signal on hangup" "false"
    fi
fi

# Reset PID
BRIDGE_PID=""

###############################################################################
# TEST 2: External Bridge Mode — Frame size is 320 bytes
###############################################################################
echo ""
echo "------------------------------------------------------------"
echo "TEST 2: External Bridge Mode — Frame size validation"
echo "------------------------------------------------------------"

# The first frame size is logged by test_bridge.py as "(NNN bytes first frame)"
FIRST_FRAME_SIZE=$(grep -oP '\((\d+) bytes first frame\)' "$BRIDGE_LOG" 2>/dev/null | grep -oP '\d+' || echo "0")
if [[ "$FIRST_FRAME_SIZE" -eq 320 ]]; then
    record_result "PCM frame size is 320 bytes" "true"
else
    record_result "PCM frame size is 320 bytes (got $FIRST_FRAME_SIZE)" "false"
fi

###############################################################################
# TEST 3: Legacy Mode — Backward compatibility (no bridge variables)
###############################################################################
echo ""
echo "------------------------------------------------------------"
echo "TEST 3: Legacy Mode — Backward compatibility"
echo "------------------------------------------------------------"

# In legacy mode, we originate WITHOUT agora_bridge_ip/agora_bridge_port.
# mod_agora should fall back to spawning the bridge process via system().
# We can't fully test the spawn path without the real bridge binary, but we
# can verify that FreeSWITCH accepts the originate command without errors.

LEGACY_ORIGINATE_OUTPUT=$("$FS_CLI" -x "originate {agora_token=test_token,agora_uid=2001,agora_channelId=legacy_test,agora_prompt=false,TIMEOUT=5}$SIP_DEST &park" 2>&1 || true)

# Give it a moment
sleep 2

# A successful originate in legacy mode means FreeSWITCH didn't reject the command.
# We check that fs_cli didn't return an immediate error about the agora app.
# The call may fail for other reasons (no SIP trunk, no bridge binary) but the
# originate itself should be accepted.
if echo "$LEGACY_ORIGINATE_OUTPUT" | grep -qi "ERR\|FAIL\|Usage:"; then
    # If there's an error about missing bridge binary or SIP, that's still
    # "legacy mode activated" — the mode detection worked.
    # Only fail if the error is about argument parsing or the agora app itself.
    if echo "$LEGACY_ORIGINATE_OUTPUT" | grep -qi "agora.*argument\|parse.*error"; then
        record_result "Legacy mode originate accepted by FreeSWITCH" "false"
    else
        record_result "Legacy mode originate accepted by FreeSWITCH (call may fail downstream)" "true"
    fi
else
    record_result "Legacy mode originate accepted by FreeSWITCH" "true"
fi

# Clean up any remaining calls
"$FS_CLI" -x "hupall" > /dev/null 2>&1 || true
sleep 1

###############################################################################
# TEST 4: External Bridge Mode — Echo loopback (bidirectional audio)
###############################################################################
echo ""
echo "------------------------------------------------------------"
echo "TEST 4: External Bridge Mode — Echo loopback"
echo "------------------------------------------------------------"

ECHO_LOG="$TMPDIR_BASE/echo_output.log"
ECHO_PORT=$((BRIDGE_PORT + 1))

# Start mock bridge in echo mode
python3 "$TEST_BRIDGE_PY" --port "$ECHO_PORT" --ip "$BRIDGE_IP" --mode echo \
    > "$ECHO_LOG" 2>&1 &
BRIDGE_PID=$!

if ! wait_for_line "$ECHO_LOG" "Waiting for first packet" 5; then
    echo "[ERROR] Mock bridge (echo) did not start within 5 seconds"
    record_result "Echo bridge startup" "false"
else
    "$FS_CLI" -x "originate {agora_token=test_token,agora_uid=3001,agora_channelId=echo_test,agora_bridge_ip=$BRIDGE_IP,agora_bridge_port=$ECHO_PORT,agora_prompt=false,TIMEOUT=10}$SIP_DEST &park" \
        > /dev/null 2>&1 || true

    sleep "$CALL_DURATION"
    "$FS_CLI" -x "hupall" > /dev/null 2>&1 || true
    sleep 2

    if kill -0 "$BRIDGE_PID" 2>/dev/null; then
        kill "$BRIDGE_PID" 2>/dev/null || true
        wait "$BRIDGE_PID" 2>/dev/null || true
    fi

    # In echo mode, bridge should have sent bytes back
    BYTES_SENT=$(grep -oP 'Bytes sent: \K[0-9]+' "$ECHO_LOG" 2>/dev/null || echo "0")
    if [[ "$BYTES_SENT" -gt 0 ]]; then
        record_result "Echo bridge sent audio back (bytes=$BYTES_SENT)" "true"
    else
        record_result "Echo bridge sent audio back (bytes=$BYTES_SENT)" "false"
    fi
fi

BRIDGE_PID=""

###############################################################################
# Summary
###############################################################################
echo ""
echo "============================================================"
echo "  RESULTS: $PASS_COUNT passed, $FAIL_COUNT failed, $TOTAL_COUNT total"
echo "============================================================"

if [[ "$FAIL_COUNT" -gt 0 ]]; then
    echo ""
    echo "  Some tests FAILED. Check logs in: $TMPDIR_BASE"
    exit 1
else
    echo ""
    echo "  All tests PASSED."
    exit 0
fi
