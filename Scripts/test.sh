#!/bin/bash
# Runs every test. The Keychain test uses a throwaway entry and a fake password;
# FAIRLEAD_SKIP_KEYCHAIN_TEST=1 leaves it out, for build machines without a keychain.
set -euo pipefail
cd "$(dirname "$0")/.."
export PATH="$HOME/.cargo/bin:$PATH"
./Scripts/build-core.sh
./Scripts/build-rdp.sh
./Scripts/note-libraries.sh
(cd core && cargo fmt --check && cargo clippy --locked --all-targets -- -D warnings && cargo test --locked) &
core=$!
# The SSH tests sign in to this local server.
(cd Tests/FakeSSHServer && cargo build --quiet --locked)
./Scripts/test-rdp.sh &
rdp=$!
if [ "${FAIRLEAD_SKIP_KEYCHAIN_TEST:-0}" = 1 ]; then swift test --skip KeychainTests; else swift test; fi
wait "$rdp"
wait "$core"
echo "All tests passed"
