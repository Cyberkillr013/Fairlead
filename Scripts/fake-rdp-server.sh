#!/bin/bash
# A fake RDP server on 127.0.0.1 to try the app against. For testing only, never shipped.
# Usage: fake-rdp-server.sh <port-file>
#
# Prints address, user, password and the SHA-256 of its two certificates, then every login,
# key, mouse event, size change and clipboard text. It shows a plain made-up desktop
# (Tests/RDP/test_desktop.h; Scripts/check-rdp-picture.sh compares a picture with it), and a
# click leaves a small blue square. Ctrl+V while files are on offer fetches them all, writes
# nothing to disk, and prints for each "file <path> <bytes> <sha256>" ("file <path> FAILED",
# "folder <path>"), then "files done". Runs until interrupted. Type commands on its input:
#   cert 1 | cert 2    certificate for the next connections
#   drop               reset the connection, as if the network failed
#   logoff | takeover  end the session properly
#   redirect           try to send the client to another computer (must be refused)
#   copy <text>        put text on the server's clipboard
#   paste              fetch the files on offer, like Ctrl+V
#   part <KB>          size of one request for a part of a file (256)
#   delay <ms>         time until a size request is answered (0)
#   paint <ms>         time to fill the desktop after a new size (150)
#   ignore <n>         drop the next n size requests
#   size <w> <h>       change the desktop size unasked, any size
#   display on|off     display control, for the next connections (on)
#   graphics on|off    graphics pipeline as on Windows, for the next connections (on)
#   quit
set -euo pipefail
[ $# -eq 1 ] || { sed -n '2,25p' "$0" | cut -c3-; exit 2; }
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
