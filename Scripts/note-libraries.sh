#!/bin/bash
# SwiftPM doesn't notice when a prebuilt library changes and would keep the old one in
# the app. A source file with the libraries' hashes makes it link again.
set -euo pipefail
cd "$(dirname "$0")/.."
file=Generated/FairleadCoreFFI/empty.c
[ -d "$(dirname "$file")" ] || exit 0
name="fairlead_libraries_$(find Generated/lib Generated/rdp/lib -name '*.a' -print0 2>/dev/null | sort -z | xargs -0 shasum -a 256 | shasum -a 256 | cut -c1-32)"
text="const char fairlead_libraries[] = \"$name\";"
[ "$(cat "$file" 2>/dev/null || true)" = "$text" ] || printf '%s\n' "$text" > "$file"
