#!/bin/bash
# Compares a PNG of the remote desktop with what Scripts/fake-rdp-server.sh draws at that size.
# Usage: check-rdp-picture.sh <png>
# Prints "<width>x<height>: <n> wrong pixels"; exit code 1 if n > 0, 2 if it cannot be read.
# Clicks leave a mark, and each marked pixel counts as wrong.
set -euo pipefail
[ $# -eq 1 ] || { sed -n '2,5p' "$0" | cut -c3-; exit 2; }
root="$(cd "$(dirname "$0")/.." && pwd)"
temp="$(mktemp -d "${TMPDIR:-/tmp}/fairlead-check-picture.XXXXXX")"
clang -std=c11 -O2 -Wall -Wextra -Werror "$root/Tests/RDP/check_picture.c" \
	-framework CoreGraphics -framework ImageIO -framework CoreFoundation -o "$temp/check"
exec "$temp/check" "$1"
