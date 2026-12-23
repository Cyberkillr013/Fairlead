#!/bin/bash
# Tests the RDP wrapper against a fake server on 127.0.0.1. Needs Scripts/build-rdp.sh first.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
rdp="$root/Generated/rdp"
[ -f "$rdp/stamp" ] || { echo "Run Scripts/build-rdp.sh first" >&2; exit 1; }

# Fresh temporary folder for the programs and an empty home for each. macOS cleans it up.
temp="$(mktemp -d "${TMPDIR:-/tmp}/fairlead-rdp-tests.XXXXXX")"

build() { # build <name>
	clang -std=c11 -g -O1 -Wall -Wextra -Werror -fsanitize=address,undefined \
		-arch arm64 -mmacosx-version-min=26.0 \
		-I "$root/Sources/FairleadRDP/include" \
		-isystem "$rdp/include/freerdp3" -isystem "$rdp/include/winpr3" \
		-isystem "$rdp/include" \
		"$root/Sources/FairleadRDP/fairlead_rdp.c" "$root/Tests/RDP/$1.c" \
		-L "$rdp/lib" -lfreerdp-client3 -lfreerdp3 -lwinpr3 -lssl -lcrypto -lcups \
		-framework Foundation -framework CoreServices -framework IOKit \
		-framework CoreAudio -framework AudioToolbox -framework AVFoundation \
		-framework VideoToolbox -framework CoreMedia -framework CoreVideo \
		-o "$temp/$1"
}
build rdp_tests &
build rdp_session_tests
wait $!

# The header must also work from Swift, through the module map.
echo 'import FairleadRDP
let text = String(cString: fairlead_rdp_error_text(FAIRLEAD_RDP_ERROR_TIMEOUT))
var options = fairlead_rdp_options()
options.allow_no_nla = false' > "$temp/check.swift"
swiftc -typecheck -module-cache-path "$temp/modules" -I "$root/Sources/FairleadRDP/include" "$temp/check.swift"

result=0
for name in rdp_tests rdp_session_tests; do
	mkdir "$temp/home-$name"
	echo "== $name"
	RDP_TEST_HOME="$temp/home-$name" "$temp/$name" 2>"$temp/stderr" || result=1
	if [ -s "$temp/stderr" ]; then
		echo "FAIL: something was written to stderr (it must stay silent):"
		head -60 "$temp/stderr"
		result=1
	fi
done
[ "$result" -eq 0 ] && echo "RDP tests passed"
exit "$result"
