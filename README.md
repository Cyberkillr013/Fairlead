# Fairlead

A native macOS remote connection manager for RDP and SSH, with an mRemoteNG-style workflow.

**Status: milestone 1 of 9.** The window, tree, properties, tabs and split work with fake data.
Nothing connects to a server yet, and changes are not saved.

## Build

Needs an Apple silicon Mac with macOS 26 or later and Apple's Command Line Tools. Xcode is not required.

    swift test
    ./Scripts/bundle.sh
    open dist/Fairlead.app

## Layout

- `Sources/FairleadModel`: tree, inheritance, search, tabs and quick connect parsing
- `Sources/Fairlead`: the SwiftUI and AppKit app
- `Scripts`: packaging and icon

## Rules

- No real hosts, passwords, keys or `confCons.xml` files in this repository. Tests use reserved example addresses only.
- No telemetry.
