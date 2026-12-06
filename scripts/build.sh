#!/bin/bash
# Builds Stoplight.app and installs it to ~/Applications.
set -euo pipefail
cd "$(dirname "$0")/.."

swift build -c release
app=build/Stoplight.app
rm -rf "$app"
mkdir -p "$app/Contents/MacOS"
cp .build/release/Stoplight "$app/Contents/MacOS/Stoplight"

cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key><string>io.thornlabs.stoplight</string>
    <key>CFBundleName</key><string>Stoplight</string>
    <key>CFBundleExecutable</key><string>Stoplight</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>1.0</string>
    <key>CFBundleVersion</key><string>1</string>
    <key>LSMinimumSystemVersion</key><string>14.0</string>
    <key>LSUIElement</key><true/>
    <key>NSAppleEventsUsageDescription</key>
    <string>Stoplight brings the Terminal tab of the session you click to the front.</string>
</dict>
</plist>
PLIST

# Signed with a real development identity when there is one, not ad hoc: macOS
# keys the "control Terminal" permission to the signature, and an ad hoc
# signature changes every build, which would re-ask for permission after each
# rebuild. STOPLIGHT_SIGN_IDENTITY picks one when the keychain holds several.
identity="${STOPLIGHT_SIGN_IDENTITY:-$(security find-identity -v -p codesigning | awk -F'"' '/Apple Development/ { print $2; exit }')}"
if [[ -z "$identity" ]]; then
  echo "no Apple Development identity found: signing ad hoc (macOS will re-ask for Terminal control after each rebuild)"
  identity=-
fi
codesign --force --sign "$identity" "$app"

mkdir -p ~/Applications
pkill -x Stoplight || true
rm -rf ~/Applications/Stoplight.app
cp -R "$app" ~/Applications/Stoplight.app
echo "installed ~/Applications/Stoplight.app"

# The hook runs from outside ~/Documents: background launches (a launchd
# job, say) can be refused Documents access by macOS privacy rules.
mkdir -p ~/.claude/stoplight
cp hook/stoplight-hook.sh ~/.claude/stoplight/stoplight-hook.sh
cp hook/stoplight-statusline.sh ~/.claude/stoplight/stoplight-statusline.sh
chmod +x ~/.claude/stoplight/stoplight-hook.sh ~/.claude/stoplight/stoplight-statusline.sh
echo "installed ~/.claude/stoplight/stoplight-hook.sh and stoplight-statusline.sh"
