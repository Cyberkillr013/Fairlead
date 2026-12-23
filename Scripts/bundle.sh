#!/bin/bash
# Builds dist/Fairlead.app. Needs Apple's Command Line Tools and Rust.
set -euo pipefail
cd "$(dirname "$0")/.."

./Scripts/build-core.sh
./Scripts/build-rdp.sh
./Scripts/note-libraries.sh
swift build -c release --product Fairlead
bin="$(swift build -c release --show-bin-path)"
app="dist/Fairlead.app"

mkdir -p dist build
swift Scripts/make-icon.swift build/AppIcon.iconset
iconutil -c icns build/AppIcon.iconset -o build/AppIcon.icns

rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$bin/Fairlead" "$bin/fairlead-askpass" "$app/Contents/MacOS/"
cp Resources/Info.plist "$app/Contents/Info.plist"
cp build/AppIcon.icns "$app/Contents/Resources/AppIcon.icns"
cp -R Generated/rdp/licenses "$app/Contents/Resources/Licenses"

# Ad-hoc signature with the hardened runtime. Distribution needs a Developer ID.
codesign --force --options runtime --sign - "$app/Contents/MacOS/fairlead-askpass"
# The entitlement lets macOS ask for the microphone; it doesn't grant it.
codesign --force --options runtime --entitlements Resources/Fairlead.entitlements --sign - "$app"
codesign --verify --strict "$app"
echo "Built $app"
