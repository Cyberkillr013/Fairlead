# Fairlead

A native macOS remote connection manager for RDP and SSH, with an mRemoteNG-style workflow.

**Status: milestones 1 to 8 of 9.** RDP and SSH work, with tunnels, import from mRemoteNG, backups and
external tools. The security review (milestone 9) is in progress. Not tried against a real Windows server yet.

## Build

Needs an Apple silicon Mac with macOS 26 or later, Apple's Command Line Tools, [Rust](https://rustup.rs) and
[CMake](https://cmake.org). Xcode is not required. The first build downloads OpenSSL and FreeRDP and checks their hashes.

    ./Scripts/test.sh
    ./Scripts/bundle.sh
    open dist/Fairlead.app

The app is signed for this Mac only. Other Macs need a Developer ID signature.

## Layout

- `core`: Rust core with the connection tree, inheritance, validation and safe saving
- `Sources/FairleadKit`: Keychain, library and tab logic
- `Sources/Fairlead`: the SwiftUI and AppKit app
- `Sources/FairleadRDP`: a small C wrapper around FreeRDP, see `docs/rdp.md`
- `Sources/FairleadAskpass`: hands passwords to ssh
- `Scripts`: builds, tests, packaging and a fake RDP server
- `Tests/FakeSSHServer`: a fake SSH server

## Checking the import against mRemoteNG

The import tests use fake files. To also check files made by mRemoteNG itself, clone mRemoteNG and run, in `core`:

    MREMOTENG_FILES=<mRemoteNG>/mRemoteNGTests/Resources cargo test --lib opens_files -- --ignored

## Where your data is

- Connections: `~/Library/Application Support/Fairlead/connections.json`, readable only by you. It never contains passwords.
- Backups: a `Backups` folder next to it, or one you choose. No passwords in there either.
- Passwords: the login keychain, one entry per item. A deleted item's entry goes when no backup needs it any more.

- `ssh-host-keys.json`, `rdp-certificates.json`: the servers you trust. If one can't be read, nothing connects.
- `external-tools.json`, and `activity.log` if you turn that on.

## Known limits

- RD Gateway, Remote Credential Guard, Kerberos sign-in and farms behind a connection broker aren't supported.
  Connections that ask for one of these are refused rather than made in a weaker way.
- VNC, SFTP and web connections aren't supported.
- Files in Application Support aren't encrypted: they list servers and usernames, never passwords.

## Rules

- No real hosts, passwords, keys or `confCons.xml` files in this repository. Tests use reserved example addresses only.
- No telemetry.
