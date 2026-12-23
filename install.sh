#!/bin/zsh
# Builds T3 Quick Send.app into ~/Applications and starts it at login.
set -euo pipefail

here=${0:A:h}
app="$HOME/Applications/T3 Quick Send.app"
config="$HOME/Library/Application Support/T3 Quick Send/config.json"
if [[ ! -f "$config" ]]; then
  mkdir -p "${config:h}"
  cp "$here/config.example.json" "$config"
  echo "Created $config from config.example.json; edit it, then run ./install.sh again."
fi
label=$(plutil -extract bundleId raw "$config" 2>/dev/null || echo com.example.t3-quick-send)
plist="$HOME/Library/LaunchAgents/$label.plist"

# The build id on every log line and event: the commit, marked when the tree has changes.
build=$(git -C "$here" rev-parse --short HEAD 2>/dev/null || echo unknown)
git -C "$here" diff --quiet HEAD 2>/dev/null || build="$build+changes"
mkdir -p "$app/Contents/MacOS" "${plist:h}" "$HOME/Library/Logs"
swiftc -O "$here"/Sources/*.swift -o "$app/Contents/MacOS/t3-quick-send"
cat > "$app/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>$label</string>
  <key>CFBundleName</key><string>Quick Send</string>
  <key>CFBundleDisplayName</key><string>Quick Send</string>
  <key>CFBundleExecutable</key><string>t3-quick-send</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleVersion</key><string>$build</string>
  <key>LSUIElement</key><true/>
  <key>NSMicrophoneUsageDescription</key><string>Records voice messages when you press Control+Space.</string>
</dict></plist>
EOF
# A stable signing identity keeps any macOS permission grant across rebuilds.
identity=$(security find-identity -v -p codesigning | awk -F'"' '/Apple Development/ {print $2; exit}')
codesign --force --sign "${identity:--}" "$app"

cat > "$plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>$label</string>
  <key>ProgramArguments</key><array><string>$app/Contents/MacOS/t3-quick-send</string></array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><dict><key>SuccessfulExit</key><false/></dict>
  <key>ThrottleInterval</key><integer>30</integer>
  <key>StandardErrorPath</key><string>$HOME/Library/Logs/t3-quick-send.log</string>
</dict></plist>
EOF
launchctl bootout "gui/$(id -u)/$label" 2>/dev/null || true
while launchctl print "gui/$(id -u)/$label" >/dev/null 2>&1; do sleep 0.2; done  # bootout is async
launchctl bootstrap "gui/$(id -u)" "$plist"
echo "Installed. Log: ~/Library/Logs/t3-quick-send.log"
