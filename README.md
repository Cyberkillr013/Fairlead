# Fairlead: RDP and SSH connection manager for Mac

Fairlead is a free, open source remote connection manager for macOS. It keeps your remote desktop
(RDP) and SSH connections in one window and is made for people who used mRemoteNG on Windows and
moved to a Mac: a tree of folders and connections on the left, sessions in tabs on the right, and
settings that connections take over from their folder. It imports your mRemoteNG `confCons.xml`.

[Download for Mac](../../releases/latest) · [Website](https://cyberkillr013.github.io/Fairlead/)

![The main window in dark mode: a connection tree, two tabs and a sign-in box](docs/images/main-dark.png)

**This is a first release.** The RDP and SSH parts are tested against test servers made for this
project, not yet widely against real Windows servers. Expect rough edges, keep your old tool at
hand, and please [report what doesn't work](../../issues).

Fairlead is free and open source. It isn't affiliated with mRemoteNG, FreeRDP or Microsoft.

## What it does

- RDP and SSH sessions in tabs, side by side if you like
- Folders, favorites, search and quick connect
- Settings can be inherited from the folder, one by one
- Import from mRemoteNG (`confCons.xml`), including passwords. If the file has a master password, you need it
- Passwords in the macOS Keychain
- Connections through other SSH servers, also for RDP
- The remote desktop follows the window while you resize it
- A dropped session shows why, and Fairlead tries to bring it back for a minute (you can change that)
- Drop files and folders onto a remote desktop to copy them there, or copy them in Finder and press ⌘V
- RDP: a shared text clipboard, plus sound, microphone, printers and smart cards if you turn them on
- Automatic backups of your connection list, with a preview before restoring
- External tools that run before, after or for a connection
- Light and dark mode

| | |
| --- | --- |
| ![The main window in light mode with the activity log open](docs/images/main-light.png) | ![The import window, listing two connections as ready](docs/images/import.png) |
| The activity log, here with a missing external tool | Import shows what it found before it changes anything |
| ![A dialog about an unknown certificate with its fingerprint](docs/images/certificate.png) | |
| An unknown certificate: nothing has been sent yet | |

All pictures show made-up data. They were drawn by the app itself without the see-through glass
effect that macOS adds, so the app looks a little different on your screen.

## Common questions

**Is there an mRemoteNG for Mac?** mRemoteNG itself runs only on Windows. Fairlead is a separate Mac
app that works in a similar way and can import mRemoteNG's connection file.

**Can I bring my mRemoteNG connections to a Mac?** Yes. Choose the import button and open your
`confCons.xml`. Folders, inheritance and saved passwords come along. RDP and SSH connections work;
other kinds are not supported.

**Is it free?** Yes, without limits on folders or connections, under the MIT licence.

**Which protocols does it support?** RDP and SSH, also through SSH jump servers. No VNC, SFTP or
Telnet.

**What is it written in?** The interface is Swift (SwiftUI and AppKit), the core for connections,
import and checks is Rust, and RDP uses FreeRDP.

## What you need

- A Mac with Apple silicon (M1 or later)
- macOS 26 or later

## Install

1. Download `Fairlead-<version>.dmg` and `SHA256SUMS` from the [Releases page](../../releases).
2. Check the download (see below).
3. Open the `.dmg` file and drag Fairlead to Applications.

There is also a `.zip` with the same app.

### Check the download

In Terminal, go to the folder with both files and run:

    cd ~/Downloads
    shasum -a 256 --ignore-missing -c SHA256SUMS

It must say `OK` after the file name. If it doesn't, delete the file and don't open it. This shows
that the file is the one from the Releases page. It can't tell you whether to trust the people who
made it.

### The first start

Fairlead isn't signed with a paid Apple developer account and Apple hasn't checked it
("notarised"), so macOS blocks it the first time. If you trust this download:

1. Open Fairlead from Applications. macOS says that it can't check the app. Close the message
   without moving the app to the Trash.
2. Open System Settings > Privacy & Security and scroll down to Security.
3. Next to the message about Fairlead, click **Open Anyway**. The button is there for about an hour
   after your attempt.
4. Confirm with your password or Touch ID.

You do this once per version. Leave Gatekeeper, the macOS feature behind this, turned on. If you'd
rather not make the exception, build the app yourself (below).

macOS also asks whether Fairlead may find devices on your local network. It needs that for servers
on your own network. After an update, macOS may ask again whether Fairlead may use its passwords in
the Keychain, because each version has a different signature.

## Security in plain words

- **Passwords** are only in your login keychain, which macOS encrypts. They're never in Fairlead's
  own files or backups. They stay on this Mac and don't go to iCloud.
- **Servers must prove who they are.** Fairlead shows an unknown server's fingerprint and asks you
  before it sends a name or password. If a known server suddenly shows another certificate or key,
  the connection is blocked.
- **RDP** needs Network Level Authentication and TLS 1.2 or later. You can allow less for a single
  old server; the tree marks it with a warning sign.
- **SSH** uses the `ssh` that comes with macOS, with your keys and `~/.ssh/config`. That file can't
  turn off Fairlead's check of the server.
- **Imports and backups are not trusted blindly.** Weaker security settings from an mRemoteNG file
  aren't taken over, and settings that can run commands wait for your review.
- **No telemetry, no account, no update check.** Fairlead connects only to the servers you choose.

Things you should know:

- Fairlead's own files aren't encrypted. They contain server names and usernames, but no passwords.
- The text clipboard is shared with a remote desktop by default. When you click or type in one, it
  gets the text you copied last, unless a password manager marked it as secret. You can turn this
  off for a connection or a whole folder.
- Files leave your Mac only when you drop or paste them. The remote computer can then read exactly
  those until the copy is done. Links inside a folder are left out, hidden
  files are sent.
- A server certificate that your Mac already trusts is accepted without a question, also one that
  your company installed.
- Someone who controls your unlocked Mac account can use what you can use.
- Fairlead doesn't run in Apple's app sandbox.

How to report a security problem: [SECURITY.md](SECURITY.md).

## Known limits

- RD Gateway, Remote Credential Guard, Kerberos sign-in and server farms behind a connection broker
  aren't supported. Fairlead refuses such connections rather than making them in a weaker way.
- Accounts that forbid NTLM, such as members of "Protected Users", can't sign in over RDP.
- Files go from the Mac to a remote desktop, not the other way round. The clipboard carries no
  pictures. Files can't be dropped onto SSH sessions yet.
- Dropping files clicks where you let go and pastes there, so drop them on an open folder or the
  desktop. If the remote computer doesn't allow a shared clipboard, it doesn't work.
- No VNC, SFTP, Telnet or web connections.
- No automatic updates. Look at the Releases page now and then.

## Where your data is

| What | Where |
| --- | --- |
| Connections, without passwords | `~/Library/Application Support/Fairlead/connections.json` |
| Backups, without passwords | `Backups` next to it, or a folder you choose |
| Servers you trust | `ssh-host-keys.json` and `rdp-certificates.json` in the same folder |
| External tools, and the activity log if you turn on its file | `external-tools.json`, `activity.log` in the same folder |
| Passwords | Login keychain, entries named "Fairlead connection password" |
| App settings | `~/Library/Preferences/local.fairlead.Fairlead.plist` |

## Uninstall

1. Quit Fairlead and move it from Applications to the Trash.
2. In Finder, choose Go > Go to Folder, open `~/Library/Application Support` and move the
   `Fairlead` folder to the Trash. **This removes your connections and backups.** If you chose
   another backup folder, remove that too.
3. Open Keychain Access, search for "Fairlead" and delete the entries named "Fairlead connection
   password".
4. To remove the app's settings, run `defaults delete local.fairlead.Fairlead` in Terminal.
5. macOS may keep a folder named `local.fairlead.Fairlead.savedState` in
   `~/Library/Saved Application State`. You can delete it.

## Build it yourself

You need an Apple silicon Mac with macOS 26 or later, Apple's Command Line Tools
(`xcode-select --install`), [Rust](https://rustup.rs) and [CMake](https://cmake.org). Xcode isn't
required. The first build downloads OpenSSL, FreeRDP, SwiftTerm and Rust packages. The versions are
pinned, and the script checks the hashes of OpenSSL and FreeRDP.

    ./Scripts/test.sh
    ./Scripts/bundle.sh
    open dist/Fairlead.app

| Folder | What is in it |
| --- | --- |
| `core` | Rust: connection tree, inheritance, checks, saving, backups, import |
| `Sources/FairleadKit` | Swift: Keychain, sessions, tabs |
| `Sources/Fairlead` | The app, in SwiftUI and AppKit |
| `Sources/FairleadRDP` | A small C wrapper around FreeRDP, see [docs/rdp.md](docs/rdp.md) |
| `Sources/FairleadAskpass` | Hands passwords to `ssh` |
| `Scripts` | Build, tests, packaging, a fake RDP server |
| `Tests` | Swift and C tests, a fake SSH server |

The import tests use made-up files. To also check files made by mRemoteNG itself, clone mRemoteNG
and run, in `core`:

    MREMOTENG_FILES=<mRemoteNG>/mRemoteNGTests/Resources cargo test --lib opens_files -- --ignored

`./Scripts/release.sh <version>` makes the files for a release. It uploads nothing.

## Contributing

Bug reports and pull requests are welcome, see [CONTRIBUTING.md](CONTRIBUTING.md). Never post
passwords, real server names or a `confCons.xml` file.

## Licence

[MIT](LICENSE). The app contains FreeRDP, OpenSSL, SwiftTerm, UniFFI and other open source software
under their own licences: [THIRD-PARTY.md](THIRD-PARTY.md).
