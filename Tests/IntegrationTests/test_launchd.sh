#!/bin/sh
set -e

#
# test_launchd.sh
#
# Full integration test for the orchestrator daemon via launchd.
# This script must be run with sudo because it interacts with launchd.
#
# Usage: sudo ./Tests/IntegrationTests/test_launchd.sh
#

# --- Test Setup ---

# Ensure we're running as root
if [ "$(id -u)" -ne 0 ]; then
    echo "Error: This script must be run with sudo." >&2
    exit 1
fi

echo "--- Building orchestrator CLI ---"
# Build in release mode to get a stable binary path
swift build -c release

# Get absolute path to the built executable
ORCHESTRATOR_EXEC=$(realpath ./.build/release/orchestrator)

# Create temporary directories for the test run
TEST_DIR=$(mktemp -d)
SITES_ROOT="$TEST_DIR/sites"
TOOLING_ROOT="$TEST_DIR/tooling"
LOG_DIR="$TEST_DIR/logs"
STATE_DB="$TEST_DIR/state.db"
PLIST_PATH="$TEST_DIR/com.mac9sb.orchestrator.test.plist"
PLIST_LABEL="com.mac9sb.orchestrator.test"
CLOUDFLARED_CONFIG="$TEST_DIR/config.yml"

mkdir -p "$SITES_ROOT"
mkdir -p "$TOOLING_ROOT"
mkdir -p "$LOG_DIR"
touch "$STATE_DB"

# Create a dummy cloudflared config template
cat <<EOF > "$CLOUDFLARED_CONFIG"
# primary-domain: test.local
tunnel: test-tunnel
credentials-file: {{HOME}}/.cloudflared/test.json
ingress:
  - hostname: test.local
    service: http://localhost:80
  - service: http_status:404
EOF

# On exit, unload the service and clean up
cleanup() {
    echo ""
    echo "--- Cleaning up ---"
    # Unload the service if it's loaded
    if launchctl list | grep -q "$PLIST_LABEL"; then
        echo "Unloading launchd service..."
        launchctl unload "$PLIST_PATH" || true
    fi
    # Remove all temporary files
    rm -rf "$TEST_DIR"
    echo "Cleanup complete."
}
# trap cleanup EXIT

# --- Create Test Plist ---

echo "--- Generating temporary launchd plist ---"
cat <<EOF > "$PLIST_PATH"
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>$PLIST_LABEL</string>
    <key>ProgramArguments</key>
    <array>
        <string>$ORCHESTRATOR_EXEC</string>
        <string>daemon</string>
        <string>--sites-root</string>
        <string>$SITES_ROOT</string>
        <string>--tooling-root</string>
        <string>$TOOLING_ROOT</string>
        <string>--state-db</string>
        <string>$STATE_DB</string>
        <string>--log-dir</string>
        <string>$LOG_DIR</string>
        <string>--primary-domain</string>
        <string>test.local</string>
        <string>--cloudflared-config</string>
        <string>$CLOUDFLARED_CONFIG</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <true/>
    <key>StandardOutPath</key>
    <string>$LOG_DIR/orchestrator-stdout.log</string>
    <key>StandardErrorPath</key>
    <string>$LOG_DIR/orchestrator-stderr.log</string>
</dict>
</plist>
EOF

echo "Plist created at $PLIST_PATH"

# --- Run Test ---

echo "--- Loading launchd service ---"
launchctl unload "$PLIST_PATH" 2>/dev/null || true # Ensure it's not already loaded
launchctl load "$PLIST_PATH"

# Wait a moment for the service to start
sleep 2

# Verify the service is running
if ! launchctl list | grep -q "$PLIST_LABEL"; then
    echo "Error: launchd service is not running." >&2
    echo "--- Stderr Log ---" >&2
    cat "$LOG_DIR/orchestrator-stderr.log" >&2
    exit 1
fi
echo "launchd service is running."

echo "--- Triggering file change by adding a new site ---"
mkdir -p "$SITES_ROOT/test-site.com/.output"
cat <<EOF > "$SITES_ROOT/test-site.com/Package.swift"
// swift-tools-version: 5.9
import PackageDescription
let package = Package(name: "TestSite")
EOF
echo "Created dummy site 'test-site.com'."

echo "--- Waiting for log to show config generation ---"
ATTEMPTS=0
MAX_ATTEMPTS=12
CONFIG_UPDATED=0

while [ $ATTEMPTS -lt $MAX_ATTEMPTS ]; do
    # Find the log file for today. There should only be one.
    LOG_FILE=$(find "$LOG_DIR" -name "orchestrator-*.log" -print -quit)

    if [ -n "$LOG_FILE" ] && grep -q "generateApacheConfig" "$LOG_FILE"; then
        echo "Config generation detected in log!"
        CONFIG_UPDATED=1
        break
    fi
    ATTEMPTS=$((ATTEMPTS + 1))
    echo "Waiting... (attempt $ATTEMPTS/$MAX_ATTEMPTS)"
    sleep 1
done

if [ $CONFIG_UPDATED -eq 0 ]; then
    echo "Error: Timed out waiting for config generation." >&2
    LOG_FILE=$(find "$LOG_DIR" -name "orchestrator-*.log" -print -quit)
    if [ -n "$LOG_FILE" ]; then
        echo "\n--- Orchestrator Log ---" >&2
        tail -n 50 "$LOG_FILE" >&2
    else
        echo "No log file found." >&2
    fi
    exit 1
fi

# --- Test Passed ---

echo "--- Launchd Integration Test Passed! ---"
exit 0
