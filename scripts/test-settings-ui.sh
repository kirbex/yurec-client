#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
contents="$scratch/Test.noindex/UITest.app/Contents"
mkdir -p "$contents/MacOS" "$contents/Resources" "$scratch/samples"
cp -R YurecClient/en.lproj YurecClient/ru.lproj "$contents/Resources/"
cat > "$contents/Info.plist" <<'XML'
<?xml version="1.0" encoding="UTF-8"?><plist version="1.0">
<dict>
<key>CFBundleExecutable</key><string>UITest</string>
<key>CFBundleIdentifier</key><string>org.example.YurecSettingsTests</string>
<key>CFBundleDevelopmentRegion</key><string>en</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>LSUIElement</key><true/>
</dict></plist>
XML
xcrun swiftc -target "$(uname -m)-apple-macos13.0" -whole-module-optimization -parse-as-library \
    -module-cache-path "${SWIFT_MODULE_CACHE_PATH:-$scratch/cache}" \
    -framework SwiftUI -framework AppKit -framework IOKit -framework SystemConfiguration \
    -framework ServiceManagement YurecClient/Managers/*.swift YurecClient/Helpers/*.swift \
    YurecClient/UI/*.swift YurecClient/UI/Settings/*.swift Tests/SettingsUITests.swift \
    -o "$contents/MacOS/UITest"
for lang in ru en; do
    "$contents/MacOS/UITest" "$scratch/samples" "$lang" -AppleLanguages "($lang)"
done
