#!/bin/bash
# Tests the RDP wrapper against a fake server on 127.0.0.1. Needs Scripts/build-rdp.sh first.
# Usage: test-rdp.sh [rdp_tests | rdp_session_tests | rdp_resize_tests | rdp_file_tests]
# RDP_SANITIZER=thread looks for data races instead of memory errors.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
rdp="$root/Generated/rdp"
[ -f "$rdp/stamp" ] || { echo "Run Scripts/build-rdp.sh first" >&2; exit 1; }

# Fresh temporary folder for the programs and an empty home for each. macOS cleans it up.
temp="$(mktemp -d "${TMPDIR:-/tmp}/fairlead-rdp-tests.XXXXXX")"

build() { # build <name> [more source files]
	local name="$1"
	shift
	clang -std=c11 -g -O1 -Wall -Wextra -Werror -Wno-unused-function -fsanitize="${RDP_SANITIZER:-address,undefined}" \
		-arch arm64 -mmacosx-version-min=26.0 -DSIZE_REPEAT_MS=900 -DSIZE_OVERTAKE_MS=400 \
		-I "$root/Sources/FairleadRDP/include" \
		-isystem "$rdp/include/freerdp3" -isystem "$rdp/include/winpr3" \
		-isystem "$rdp/include" \
		"$root/Sources/FairleadRDP/fairlead_rdp.c" "$root/Tests/RDP/$name.c" "$@" \
		-L "$rdp/lib" -lfreerdp-client3 -lfreerdp3 -lwinpr3 -lssl -lcrypto -lcups \
		-framework Foundation -framework CoreServices -framework IOKit \
		-framework CoreAudio -framework AudioToolbox -framework AVFoundation \
		-framework VideoToolbox -framework CoreMedia -framework CoreVideo \
		-o "$temp/$name"
}
build rdp_tests &
build rdp_session_tests "$root/Tests/RDP/fake_rdp_server.c"
build rdp_resize_tests "$root/Tests/RDP/fake_rdp_server.c"
wait $!
build rdp_file_tests "$root/Tests/RDP/fake_rdp_server.c"

# The header must also work from Swift, through the module map.
echo 'import FairleadRDP
let text = String(cString: fairlead_rdp_error_text(FAIRLEAD_RDP_ERROR_TIMEOUT))
var options = fairlead_rdp_options()
options.allow_no_nla = false' > "$temp/check.swift"
swiftc -typecheck -module-cache-path "$temp/modules" -I "$root/Sources/FairleadRDP/include" "$temp/check.swift"

# The suites are independent: each has its own server, port and home folder.
suites="${1:-rdp_tests rdp_session_tests rdp_resize_tests rdp_file_tests}"
run() { # run <name>
	mkdir "$temp/home-$1"
	local failed=0
	RDP_TEST_HOME="$temp/home-$1" "$temp/$1" > "$temp/$1.log" 2> "$temp/$1.err" || failed=1
	if [ -s "$temp/$1.err" ]; then
		echo "FAIL: something was written to stderr (it must stay silent):" >> "$temp/$1.log"
		head -60 "$temp/$1.err" >> "$temp/$1.log"
		failed=1
	fi
	return "$failed"
}
pids=""
for name in $suites; do
	run "$name" &
	pids="$pids $!"
done
result=0
for pid in $pids; do wait "$pid" || result=1; done
for name in $suites; do
	echo "== $name"
	cat "$temp/$name.log"
done
[ "$result" -eq 0 ] && echo "RDP tests passed"
exit "$result"
