#!/bin/bash
# Builds dist/Fairlead.app. Needs Apple's Command Line Tools, Rust and CMake.
# Scripts/release.sh sets FAIRLEAD_VERSION and FAIRLEAD_BUILD; otherwise Info.plist's are used.
set -euo pipefail
cd "$(dirname "$0")/.."

./Scripts/build-core.sh
./Scripts/build-rdp.sh
./Scripts/note-libraries.sh
# Source paths end up in the program; replace this Mac's folders with a neutral name.
swift build -c release --product Fairlead -debug-info-format none \
    -Xswiftc -file-prefix-map -Xswiftc "$PWD=/fairlead" -Xcc "-ffile-prefix-map=$PWD=/fairlead"
bin="$(swift build -c release --show-bin-path)"
app="dist/Fairlead.app"

mkdir -p dist build
swift Scripts/make-icon.swift build/AppIcon.iconset
iconutil -c icns build/AppIcon.iconset -o build/AppIcon.icns

rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$bin/Fairlead" "$bin/fairlead-askpass" "$app/Contents/MacOS/"
# Debug information and local symbol names: not needed to run, and full of paths.
strip -S -x "$app/Contents/MacOS/Fairlead" "$app/Contents/MacOS/fairlead-askpass"
cp Resources/Info.plist "$app/Contents/Info.plist"
[ -z "${FAIRLEAD_VERSION:-}" ] || plutil -replace CFBundleShortVersionString -string "$FAIRLEAD_VERSION" "$app/Contents/Info.plist"
[ -z "${FAIRLEAD_BUILD:-}" ] || plutil -replace CFBundleVersion -string "$FAIRLEAD_BUILD" "$app/Contents/Info.plist"
cp build/AppIcon.icns "$app/Contents/Resources/AppIcon.icns"
./Scripts/licenses.sh "$app/Contents/Resources/Licenses"

# Ad-hoc signature with the hardened runtime. Distribution needs a Developer ID.
codesign --force --options runtime --sign - "$app/Contents/MacOS/fairlead-askpass"
# The entitlement lets macOS ask for the microphone; it doesn't grant it.
codesign --force --options runtime --entitlements Resources/Fairlead.entitlements --sign - "$app"
codesign --verify --strict "$app"
echo "Built $app"
