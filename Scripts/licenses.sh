#!/bin/bash
# Collects the licence texts of everything that is linked into the app.
# Usage: licenses.sh <new folder>     Run after the libraries and the app were built.
#
# Uses only what the build already downloaded, no network. Stops if something has a
# licence that nobody has looked at yet, or if a text is missing. See THIRD-PARTY.md.
set -euo pipefail
[ $# -eq 1 ] || { echo "Usage: licenses.sh <new folder>" >&2; exit 2; }
out="$1"
cd "$(dirname "$0")/.."
export PATH="$HOME/.cargo/bin:$PATH"

[ ! -e "$out" ] || { echo "$out already exists" >&2; exit 1; }
mkdir -p "$out"
cp LICENSE "$out/Fairlead.txt"
cp THIRD-PARTY.md "$out/THIRD-PARTY.md"
cp Generated/rdp/licenses/{OpenSSL,FreeRDP,FreeRDP-notices}.txt "$out/"
cp .build/checkouts/SwiftTerm/LICENSE "$out/SwiftTerm.txt"
cp Resources/Licenses/MPL-2.0.txt "$out/UniFFI-MPL-2.0.txt"

# Rust's own list for its standard library, which is linked in too.
rust_notices="$(rustc --print sysroot)/share/doc/rust/COPYRIGHT-library.html"
[ -f "$rust_notices" ] || { echo "Missing $rust_notices (use Rust from rustup)" >&2; exit 1; }
cp "$rust_notices" "$out/Rust-standard-library.html"

# Every crate in the static library. Procedural macros run at build time only.
crates="$(cd core && cargo tree --locked --offline --target aarch64-apple-darwin \
    -e normal,no-proc-macro --prefix none -f '{p}|{l}|{r}')"
CRATES="$crates" /usr/bin/python3 -I - "${CARGO_HOME:-$HOME/.cargo}" "$out/Rust-crates.txt" <<'PYTHON'
import glob, os, re, sys

cargo_home, out = sys.argv[1:]
crates = {}
for line in os.environ["CRATES"].splitlines():
    package, licence, home = line.replace(" (*)", "").split("|")
    name, version = package.split()[:2]
    if name != "fairlead-core":
        crates[name, version.lstrip("v")] = (licence, home)

def fail(text):
    sys.exit(f"licenses.sh: {text}")

parts = ["Rust packages linked into Fairlead. Where a package offers a choice that includes the "
         "MIT licence, Fairlead uses it under the MIT licence.\n"]
for (name, version), (licence, home) in sorted(crates.items()):
    found = glob.glob(f"{glob.escape(cargo_home)}/registry/src/*/{name}-{version}")
    if not found:
        fail(f"no source for {name} {version}")
    folder = found[0]
    files = sorted(f for f in os.listdir(folder) if re.match(r"(?i)(licen[cs]e|copying|copyright|notice|unlicense)", f)
                   and os.path.isfile(os.path.join(folder, f)))
    choices = [c.strip() for c in re.split(r" OR |/", licence)]
    if "MIT" in choices:
        wanted = [f for f in files if "MIT" in f.upper()] or [f for f in files if f.upper().startswith("LICEN")]
        wanted += [f for f in files if re.match(r"(?i)(copyright|notice)", f)]
    elif licence == "Apache-2.0":
        wanted = files
    elif licence == "MPL-2.0" and name.startswith("uniffi"):
        wanted = None  # ships without a text; see UniFFI-MPL-2.0.txt
    else:
        fail(f"{name} {version} has the licence '{licence}': check it and extend this script")
    if wanted == []:
        fail(f"{name} {version} has no licence text")
    parts.append(f"{'=' * 72}\n{name} {version}   ({licence})\n{home}\n{'=' * 72}\n")
    if wanted is None:
        parts.append(f"Unmodified. Source code: https://crates.io/crates/{name}/{version}\n"
                     "Licence text: UniFFI-MPL-2.0.txt\n")
    for f in wanted or []:
        parts.append(open(os.path.join(folder, f), encoding="utf-8").read().strip("\n") + "\n")
open(out, "w", encoding="utf-8").write("\n".join(parts))
print(f"Licence texts for {len(crates)} Rust packages")
PYTHON
chmod -R u+w,go+r "$out"
