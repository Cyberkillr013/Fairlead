#!/bin/bash
# A fake RDP server on 127.0.0.1 to try the app against. For testing only, never shipped.
# Usage: fake-rdp-server.sh <port-file>
#
# Prints address, user, password and the SHA-256 of its two certificates, then every login,
# key, mouse event, size change and clipboard text. The picture is colour bars with a white F;
# a click leaves a red square. Runs until interrupted. Type commands on its input:
#   cert 1 | cert 2    certificate for the next connections
#   drop               reset the connection, as if the network failed
#   logoff | takeover  end the session properly
#   redirect           try to send the client to another computer (must be refused)
#   copy <text>        put text on the server's clipboard
#   quit
set -euo pipefail
[ $# -eq 1 ] || { sed -n '2,14p' "$0" | cut -c3-; exit 2; }
root="$(cd "$(dirname "$0")/.." && pwd)"
rdp="$root/Generated/rdp"
[ -f "$rdp/stamp" ] || { echo "Run Scripts/build-rdp.sh first" >&2; exit 1; }
temp="$(mktemp -d "${TMPDIR:-/tmp}/fairlead-fake-rdp.XXXXXX")"

clang -std=c11 -g -O1 -Wall -Wextra -Werror -arch arm64 -mmacosx-version-min=26.0 \
	-isystem "$rdp/include/freerdp3" -isystem "$rdp/include/winpr3" -isystem "$rdp/include" \
	"$root/Tests/RDP/fake_rdp_server.c" "$root/Tests/RDP/fake_rdp_server_main.c" \
	-L "$rdp/lib" -lfreerdp3 -lwinpr3 -lssl -lcrypto \
	-framework Foundation -framework CoreServices -framework IOKit \
	-framework VideoToolbox -framework CoreMedia -framework CoreVideo \
	-o "$temp/fake_rdp_server"
exec "$temp/fake_rdp_server" "$1" "$temp"
