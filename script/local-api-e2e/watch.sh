#!/usr/bin/env bash
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$root"

./script/ensure_ghostty_artifacts.sh
swift build --product awesomux-agent
AWESOMUX_PANE_IO_E2E=1 swift build --product local-api-e2e
./script/build_amx.sh

bin="$root/.build/debug"
# Keep the fixture HOME short enough for the OpenSSH control socket.
artifacts="$(mktemp -d /tmp/amx.XXXXXX)"
bundle="$artifacts/Watch E2E.app/Contents"
mkdir -p "$artifacts/home/Library/Application Support" "$bundle/MacOS"
ln "$bin/local-api-e2e" "$bundle/MacOS/local-api-e2e"
ln -s "$root/.build/amx/amx" "$bundle/MacOS/amx-pinned"
# Ghostty launches through macOS login, which resets HOME and SHELL.
cat > "$bundle/MacOS/amx" <<'EOF'
#!/bin/sh
export HOME="${CFFIXED_USER_HOME:?}" SHELL=/bin/sh
exec "${0%/*}/amx-pinned" "$@"
EOF
chmod +x "$bundle/MacOS/amx"
ln -s "$bin/Sparkle.framework" "$bundle/MacOS/Sparkle.framework"
testing="$(xcrun --sdk macosx --show-sdk-platform-path)/Developer/Library/Frameworks/Testing.framework"
ln -s "$testing" "$bundle/MacOS/Testing.framework"
profile_id="$(uuidgen | tr -d '-' | tr '[:upper:]' '[:lower:]' | cut -c1-12)"
cat > "$bundle/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>com.interactivebuffoonery.awesomux.dev.$profile_id</string>
<key>CFBundleExecutable</key><string>local-api-e2e</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>LSBackgroundOnly</key><true/>
</dict></plist>
EOF

cleanup() {
    local status=$?
    local daemon_dir socket
    if [[ -f "$artifacts/daemon-directory" ]]; then
        daemon_dir="$(cat "$artifacts/daemon-directory")"
        for socket in "$daemon_dir"/*; do
            if [[ -S "$socket" ]]; then
                ZMX_DIR="$daemon_dir" "$bundle/MacOS/amx-pinned" kill "${socket##*/}" || true
            fi
        done
        if [[ -d "$daemon_dir/logs" ]]; then
            cp -R "$daemon_dir/logs" "$artifacts/daemon-logs" || true
        fi
        trash "$daemon_dir" || true
    fi
    return "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
echo "Watch artifacts: $artifacts"
HOME="$artifacts/home" CFFIXED_USER_HOME="$artifacts/home" XDG_CONFIG_HOME="$artifacts" SHELL=/bin/sh \
    "$bundle/MacOS/local-api-e2e" --watch "$bin/awesomux-agent" "$artifacts"
