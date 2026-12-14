#!/bin/bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
swift build -c release
BIN="$(swift build -c release --show-bin-path)"
APP="$ROOT/.build/MLPerf Runner.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN/MLPerfRunner" "$APP/Contents/MacOS/MLPerfRunner.next"
mv -f "$APP/Contents/MacOS/MLPerfRunner.next" "$APP/Contents/MacOS/MLPerfRunner"
cp -R "$BIN/MLPerfRunner_MLPerfRunner.bundle" "$APP/Contents/Resources/"
cp "$ROOT/Sources/MLPerfRunner/Resources/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>MLPerfRunner</string>
<key>CFBundleIdentifier</key><string>org.mlperf.runner.prototype</string>
<key>CFBundleName</key><string>MLPerf Runner</string>
<key>CFBundleDisplayName</key><string>MLPerf Runner</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleIconFile</key><string>AppIcon.icns</string>
<key>CFBundleShortVersionString</key><string>0.1.0</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST
/usr/libexec/PlistBuddy -c "Add :MLPerfRuntimeDirectory string $ROOT/.runtime/mlperf-2.5/macos" "$APP/Contents/Info.plist"
codesign --force --sign - "$APP"
printf 'Built %s\n' "$APP"
if [[ "${1:-}" == "--open" ]]; then
    open "$APP"
fi
