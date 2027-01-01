#!/bin/bash
# Builds everything for a release into dist/: a zip, a disk image and their SHA-256 sums.
# Usage: release.sh <version>      for example: release.sh 0.1.0
#
# Uploads nothing. Stops on uncommitted changes, failing tests, a bad signature, or if the
# app contains the name or home folder of the person who builds it.
set -euo pipefail
cd "$(dirname "$0")/.."

version="${1:-}"
[[ $# -eq 1 && "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "Usage: release.sh <version>, such as 0.1.0" >&2; exit 2; }
if [ -n "$(git status --porcelain)" ]; then
	echo "Commit or remove these changes first:" >&2
	git status --short >&2
	exit 1
fi
commit="$(git rev-parse HEAD)"

./Scripts/test.sh
# The public history starts at 0.2.3, which was build 105. Build numbers must keep going up.
FAIRLEAD_VERSION="$version" FAIRLEAD_BUILD="$((104 + $(git rev-list --count HEAD)))" ./Scripts/bundle.sh
if [ "$(git rev-parse HEAD)" != "$commit" ] || [ -n "$(git status --porcelain)" ]; then
	echo "The source changed while building; start again" >&2
	exit 1
fi

# check_app <Fairlead.app>: signature, version and nothing personal in any file
check_app() {
	local app="$1" file failed=0 signature
	codesign --verify --strict --deep --verbose=1 "$app"
	codesign --verify --strict "$app/Contents/MacOS/fairlead-askpass"
	signature="$(codesign --display --verbose=2 "$app" 2>&1)"
	[[ "$signature" == *flags=*runtime* ]] || { echo "No hardened runtime: $app" >&2; return 1; }
	[ "$(plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist")" = "$version" ] || { echo "Wrong version in $app" >&2; return 1; }
	while IFS= read -r -d '' file; do
		# The name counts as a whole word, the home folder anywhere.
		if { strings -a - "$file"; printf '%s\n' "$file" | sed "s|^.*/Fairlead.app/||"; } > "$temp/strings" &&
			{ grep -iwF -m3 -e "$(id -un)" "$temp/strings" || grep -F -m3 -e "$HOME" "$temp/strings"; } >&2; then
			echo "^ personal text in ${file##*/Fairlead.app/}" >&2
			failed=1
		fi
	done < <(find "$app" -type f -print0)
	return "$failed"
}

temp="$(mktemp -d "${TMPDIR:-/tmp}/fairlead-release.XXXXXX")"
mounted=""
trap '[ -z "$mounted" ] || hdiutil detach -quiet "$mounted" || hdiutil detach -force "$mounted" || true' EXIT

app=dist/Fairlead.app
zip="Fairlead-$version.zip"
dmg="Fairlead-$version.dmg"
check_app "$app"

rm -f "dist/$zip" "dist/$dmg" dist/SHA256SUMS
# Without extended attributes: macOS adds its own to every file, and other unzip programs
# would unpack them as extra files that break the signature.
ditto -c -k --norsrc --noextattr --keepParent "$app" "dist/$zip"
mkdir "$temp/dmg" "$temp/unzipped" "$temp/mount"
ditto "$app" "$temp/dmg/Fairlead.app"
ln -s /Applications "$temp/dmg/Applications"
hdiutil create -quiet -volname "Fairlead $version" -srcfolder "$temp/dmg" -fs HFS+ -format UDZO "dist/$dmg"

echo "Checking the app inside the zip"
ditto -x -k "dist/$zip" "$temp/unzipped"
check_app "$temp/unzipped/Fairlead.app"
echo "Checking the app inside the disk image"
mounted="$temp/mount"
hdiutil attach -quiet -readonly -nobrowse -noautoopen -mountpoint "$mounted" "dist/$dmg"
check_app "$mounted/Fairlead.app"
hdiutil detach -quiet "$mounted"
mounted=""

(cd dist && shasum -a 256 "$zip" "$dmg" > SHA256SUMS && shasum -a 256 -c SHA256SUMS)
cat <<TEXT

Release $version of commit $commit is ready. Upload these three files:
  dist/$dmg
  dist/$zip
  dist/SHA256SUMS

Run Scripts/check-public.sh before pushing anything. Then, if the tag v$version doesn't exist yet:
  git tag v$version $commit && git push origin v$version
  gh release create v$version --verify-tag --title "Fairlead $version" dist/$dmg dist/$zip dist/SHA256SUMS
TEXT
