#!/bin/bash
# Builds the Rust core and generates its Swift bindings into Generated/.
set -euo pipefail
cd "$(dirname "$0")/.."
export PATH="$HOME/.cargo/bin:$PATH"
export MACOSX_DEPLOYMENT_TARGET=26.0
export CARGO_TARGET_DIR="$PWD/core/target"

# Panic messages contain source paths; keep the user's own folders out of them.
# (The encoded form, separated by 0x1f, allows spaces in paths.)
(cd core && CARGO_ENCODED_RUSTFLAGS="$(printf -- '--remap-path-prefix=%s\x1f--remap-path-prefix=%s\x1f--remap-path-prefix=%s' \
    "$HOME=/home" "${CARGO_HOME:-$HOME/.cargo}=/cargo" "$(dirname "$PWD")=/fairlead")" \
    cargo build --release --locked --lib)
lib="core/target/release/libfairlead_core.a"
(cd core && cargo run --quiet --locked --features bindgen --bin uniffi-bindgen -- \
    generate --library "../$lib" --language swift --no-format --out-dir ../build/bindings)

mkdir -p Generated/FairleadCore Generated/FairleadCoreFFI/include Generated/lib
# Copy only what changed, so Swift doesn't rebuild for nothing.
put() { cmp -s "$1" "$2" || cp "$1" "$2"; }
put build/bindings/fairlead_core.swift Generated/FairleadCore/fairlead_core.swift
put build/bindings/fairlead_coreFFI.h Generated/FairleadCoreFFI/include/fairlead_coreFFI.h
put build/bindings/fairlead_coreFFI.modulemap Generated/FairleadCoreFFI/include/module.modulemap
put "$lib" Generated/lib/libfairlead_core.a
./Scripts/note-libraries.sh
