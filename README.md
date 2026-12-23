# Fairlead

A native macOS remote connection manager for RDP and SSH, with an mRemoteNG-style workflow.

**Status: milestone 4 of 9.** Connections and folders can be added, edited, moved, searched and saved,
with passwords in the Keychain and automatic backups. mRemoteNG files can be imported. Nothing connects to a server yet: sessions are demos.

## Build

Needs an Apple silicon Mac with macOS 26 or later and Apple's Command Line Tools and
[Rust](https://rustup.rs). Xcode is not required.

    ./Scripts/test.sh
    ./Scripts/bundle.sh
    open dist/Fairlead.app

## Layout

- `core`: Rust core with the connection tree, inheritance, validation and safe saving
- `Sources/FairleadKit`: Keychain, library and tab logic
- `Sources/Fairlead`: the SwiftUI and AppKit app
- `Scripts`: packaging and icon

## Checking the import against mRemoteNG

The import tests use fake files. To also check files made by mRemoteNG itself, clone mRemoteNG and run, in `core`:

    MREMOTENG_FILES=<mRemoteNG>/mRemoteNGTests/Resources cargo test --lib opens_files -- --ignored

## Where your data is

- Connections: `~/Library/Application Support/Fairlead/connections.json`, readable only by you. It never contains passwords.
- Backups: a `Backups` folder next to it, or one you choose. No passwords in there either.
- Passwords: the login keychain, one entry per item. A deleted item's entry goes when no backup needs it any more.

## Rules

- No real hosts, passwords, keys or `confCons.xml` files in this repository. Tests use reserved example addresses only.
- No telemetry.
