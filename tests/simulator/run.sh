#!/bin/bash
# Build TouchHarness for the iPad simulator, run it and leave report.txt and screenshots in $1.
set -euo pipefail
cd "$(dirname "$0")/../.."
OUT="$(mkdir -p "${1:-build/touch-harness}" && cd "${1:-build/touch-harness}" && pwd)"
APP="$OUT/TouchHarness.app"
SDK="$(xcrun --sdk iphonesimulator --show-sdk-path)"
ARCH="$(uname -m)"
rm -rf "$APP" && mkdir -p "$APP"

build() {
    xcrun clang -g -O1 -fobjc-arc -fmodules-cache-path="$OUT/modules" -target "$ARCH-apple-ios16.0-simulator" -isysroot "$SDK" \
        -Wall -Wextra -Wno-unused-function -Wno-deprecated-declarations -Wno-objc-method-access -Wno-undeclared-selector \
        -Wno-arc-performSelector-leaks -Wno-unguarded-availability -Wno-unguarded-availability-new \
        -Wno-incomplete-implementation -Wno-protocol -Wno-objc-protocol-method-implementation -Wno-unused-variable \
        -Werror=implicit-function-declaration -Werror=incompatible-pointer-types \
        -Iruntime/common -Iruntime/appkit -Iruntime/steam \
        tests/simulator/TouchHarness.m runtime/appkit/WindowViewHost.m runtime/appkit/GameBridge.m runtime/appkit/TesterLink.m \
        runtime/appkit/EventCompat.m runtime/appkit/AppKitMisc.m runtime/appkit/ScreenCompat.m runtime/appkit/AppLifecycle.m \
        -framework UIKit -framework Foundation -framework QuartzCore -framework GameController -framework CoreGraphics \
        -framework Metal -framework CoreImage -framework ImageIO -framework Security -framework AudioToolbox -framework AVFoundation \
        -framework ReplayKit -framework CoreMedia -framework CoreVideo \
        -Wl,-alias,_OBJC_CLASS_\$_AoeNSColor,_OBJC_CLASS_\$_NSColor -Wl,-alias,_OBJC_METACLASS_\$_AoeNSColor,_OBJC_METACLASS_\$_NSColor \
        -o "$APP/TouchHarness"
}

boot() {
    local id
    id="$(xcrun simctl list devices available -j | python3 -c '
import json, sys
d = json.load(sys.stdin)["devices"]
best = [(k, x["name"], x["udid"]) for k, v in d.items() if "iOS" in k for x in v if "iPad Pro 13" in x["name"]]
best = best or [(k, x["name"], x["udid"]) for k, v in d.items() if "iOS" in k for x in v if "iPad" in x["name"]]
print(sorted(best)[-1][2])')"
    echo "$id" > "$OUT/device"
    xcrun simctl boot "$id" 2>/dev/null || true
    xcrun simctl bootstatus "$id" > "$OUT/boot.log" 2>&1
}

cat > "$APP/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>org.example.touchharness</string>
<key>CFBundleExecutable</key><string>TouchHarness</string>
<key>CFBundleName</key><string>TouchHarness</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleVersion</key><string>1</string>
<key>CFBundleShortVersionString</key><string>1.0</string>
<key>MinimumOSVersion</key><string>16.0</string>
<key>UIDeviceFamily</key><array><integer>2</integer></array>
<key>UILaunchScreen</key><dict/>
<key>UIRequiresFullScreen</key><true/>
<key>UISupportedInterfaceOrientations</key><array><string>UIInterfaceOrientationLandscapeLeft</string><string>UIInterfaceOrientationLandscapeRight</string></array>
</dict></plist>
EOF

boot & BOOT=$!
build
echo "built after ${SECONDS}s"
wait $BOOT
echo "simulator ready after ${SECONDS}s"
ID="$(cat "$OUT/device")"
codesign -s - --force "$APP" 2>/dev/null
xcrun simctl install "$ID" "$APP"
echo "installed after ${SECONDS}s"
rm -f "$OUT/report.txt"
SIMCTL_CHILD_HARNESS_OUT="$OUT" xcrun simctl launch --console-pty --terminate-running-process "$ID" org.example.touchharness > "$OUT/console.log" 2>&1 &
for _ in $(seq 420); do [ -f "$OUT/report.txt" ] && break; kill -0 $! 2>/dev/null || break; sleep 1; done
if [ ! -f "$OUT/report.txt" ]; then
    echo "no report"; tail -80 "$OUT/console.log"
    xcrun simctl io "$ID" screenshot "$OUT/stuck.png" 2>/dev/null || true
    sample TouchHarness 1 -file "$OUT/sample.txt" > /dev/null 2>&1 && head -120 "$OUT/sample.txt" || true
    find ~/Library/Logs/DiagnosticReports -name 'TouchHarness*' -mmin -10 -exec head -c 9000 {} \; || true
    exit 1
fi
echo "finished after ${SECONDS}s"
cat "$OUT/report.txt"
rm -rf "$OUT/modules"
grep -q ' 0 failed$' "$OUT/report.txt"
