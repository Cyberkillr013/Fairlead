#!/bin/bash
# Builds the Rust core and generates its Swift bindings into Generated/.
set -euo pipefail
cd "$(dirname "$0")/.."
export PATH="$HOME/.cargo/bin:$PATH"
export MACOSX_DEPLOYMENT_TARGET=26.0
export CARGO_TARGET_DIR="$PWD/core/target"

(cd core && cargo build --release --locked --lib)
lib="core/target/release/libfairlead_core.a"
(cd core && cargo run --quiet --locked --features bindgen --bin uniffi-bindgen -- \
    generate --library "../$lib" --language swift --no-format --out-dir ../build/bindings)

mkdir -p Generated/FairleadCore Generated/FairleadCoreFFI/include Generated/lib
# Copy only what changed, so Swift doesn't rebuild for nothing.
put() { cmp -s "$1" "$2" || cp "$1" "$2"; }
put build/bindings/fairlead_core.swift Generated/FairleadCore/fairlead_core.swift
put build/bindings/fairlead_coreFFI.h Generated/FairleadCoreFFI/include/fairlead_coreFFI.h
put build/bindings/fairlead_coreFFI.modulemap Generated/FairleadCoreFFI/include/module.modulemap
[ -f Generated/FairleadCoreFFI/empty.c ] || : > Generated/FairleadCoreFFI/empty.c
put "$lib" Generated/lib/libfairlead_core.a
