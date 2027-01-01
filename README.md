# Fairlead: free server and remote connection manager for Mac

Fairlead is a free, native Mac app that keeps all your servers in one window: RDP, SSH, SFTP, VNC, Mac
screen sharing, Telnet and web pages. Connections sit in a tree of folders on the left, sessions open in
tabs on the right, and a login set on a folder counts for everything inside. Passwords stay in the macOS
Keychain.

Coming from Windows? Fairlead is also an mRemoteNG alternative for Mac and imports your `confCons.xml`.

**[Download for Mac](../../releases/latest)** · [Website](https://fairlead.wristvault.net/) · [Compare with other tools](https://fairlead.wristvault.net/alternatives.html)

Needs Apple silicon (M1 or later) and macOS 26 or later. Open the `.dmg` and drag Fairlead to Applications.
Apple hasn't notarized the app, so macOS blocks it the first time: open it once, then go to System Settings >
Privacy & Security and click **Open Anyway**. [Step by step, and how to check the download](#install).

![The main window in dark mode: a connection tree, two tabs and a sign-in box](docs/images/main-dark.png)

**This is an early release.** It is tested against [real Windows, macOS and Linux systems](#what-it-was-tested-with)
and against test servers made for this project, but not against many different setups, such as Windows
Server or company domains. Expect rough edges, keep your old tool at hand, and please
[report what doesn't work](../../issues).

Fairlead is free, also at work, and its source code is public. It isn't affiliated with mRemoteNG, FreeRDP or Microsoft.

## Use cases

- **Windows and Linux servers together:** RDP and SSH in tabs, or side by side. [Server manager for Mac](https://fairlead.wristvault.net/server-manager-mac.html)
- **Servers behind a bastion:** every kind of connection can go through SSH jump servers. [SSH and jump hosts](https://fairlead.wristvault.net/ssh-connection-manager-mac.html)
- **Network devices:** SSH, Telnet and the admin pages of routers and firewalls. [For network admins](https://fairlead.wristvault.net/network-admin-mac.html)
- **A homelab:** virtual machines, a NAS and the router in one window, without an account. [Homelab](https://fairlead.wristvault.net/homelab-mac.html)
- **Moving from mRemoteNG:** folders, inheritance and saved passwords come along. [Migration guide](https://fairlead.wristvault.net/mremoteng.html)

It isn't a monitoring tool, and it has no shared team vault.

## What it does

- RDP, SSH, SFTP, VNC, Mac screen sharing (ARD), Telnet and web sessions in tabs, side by side if
  you like
- Folders, favorites, search and quick connect
- Settings can be inherited from the folder, one by one
- Import from mRemoteNG (`confCons.xml`), including passwords. If the file has a master password, you need it
- Passwords in the macOS Keychain
- Connections through other SSH servers, for every kind of connection
- The remote desktop follows the window while you resize it
- A dropped session shows why, and Fairlead tries to bring it back for a minute (you can change that)
- Drop files and folders onto a remote desktop to copy them there, or copy them in Finder and press ⌘V
- SFTP: look through folders, copy files and whole folders both ways, rename and delete
- RDP: a shared text clipboard, plus sound, microphone, printers and smart cards if you turn them on
- Automatic backups of your connection list, with a preview before restoring
- External tools that run before, after or for a connection
- Wake-on-LAN for connections with a MAC address
- Themes, accent colors, fonts and terminal colors, changed while you look at them, in light and dark mode
- A color for each folder, so production never looks like the lab
- Asks before it sends a saved Telnet or web password without encryption
- Tells you when there is a new version. You decide whether to download it, and you can turn this off

| | |
| --- | --- |
| ![The main window in light mode with the activity log open](docs/images/main-light.png) | ![The import window, listing two connections as ready](docs/images/import.png) |
| The activity log, here with a missing external tool | Import shows what it found before it changes anything |
| ![A dialog about an unknown certificate with its fingerprint](docs/images/certificate.png) | ![A red Production folder and a green Lab folder, with a red line above the open session](docs/images/folder-colors.png) |
| An unknown certificate: nothing has been sent yet | A color for each folder |
| ![The Studio beside an SSH session, in a dark theme](docs/images/studio-dark.png) | ![The same window in a light theme](docs/images/studio-light.png) |
| The Studio, here with the Night Watch theme | Copper, a light theme with another font |
| ![A list of files and folders on a server](docs/images/sftp.png) | ![A Linux desktop in a tab, with an open lock and the words: not encrypted](docs/images/vnc.png) |
| SFTP: files and folders on a server | VNC: a real Debian desktop. The open lock says that it isn't encrypted |
| ![A Windows 11 desktop in a tab, with its Settings window open](docs/images/windows.png) | ![A macOS desktop in a tab, with an open lock and the words: not encrypted](docs/images/mac.png) |
| RDP: a real Windows 11 desktop | ARD: a real Mac's screen |
| ![A bar at the top of the window: Fairlead 0.3.0 is available, with the buttons What's New and Download](docs/images/update.png) | ![A question in a web tab: Send the saved password without encryption?](docs/images/plain-password.png) |
| A new version, here a made-up one. The x hides it until the next version | A web page that isn't encrypted wants the saved password |

All pictures show made-up data. They were drawn by the app itself without the see-through glass
effect that macOS adds, so the app looks a little different on your screen.

## Common questions

**Is Fairlead a server manager?** Yes, for connecting to servers and keeping them in order. It doesn't monitor
or configure them.

**Is there a free RDP client for Mac that also does SSH and VNC?** Fairlead does all three in tabs, plus SFTP,
Telnet and web pages.

**Where are passwords stored?** Only in the macOS login keychain, never in Fairlead's own files or backups.

**Does it support RD Gateway, Kerberos or serial ports?** No. See [Known limits](#known-limits) and
[which tool fits instead](https://fairlead.wristvault.net/alternatives.html).

**Does it run on Intel Macs, Windows or Linux?** No.

**Is there an mRemoteNG for Mac?** mRemoteNG itself runs only on Windows. Fairlead is a separate Mac
app that works in a similar way and can import mRemoteNG's connection file.

**Can I bring my mRemoteNG connections to a Mac?** Yes. Choose the import button and open your
`confCons.xml`. Folders, inheritance and saved passwords come along. RDP, SSH, VNC, ARD, Telnet, HTTP
and HTTPS connections are imported; other kinds, such as Rlogin, are skipped. mRemoteNG has no SFTP
connections, so there are none to import.

**Is it free?** Yes, also at work, without limits on folders or connections.

**Is it open source?** Not in the strict sense. The source code is public, and you may read, use, change and
share it. You may not use it for a product that competes with Fairlead, paid or free. See [the licence](#licence).

**Which protocols does it support?** RDP, SSH, SFTP, VNC, Apple Remote Desktop's screen sharing,
Telnet, HTTPS and HTTP, all of them also through SSH jump servers. See [the table below](#kinds-of-connections)
for what each can do.

**Can I open a router's or firewall's web page through SSH?** Yes. Add an HTTPS or HTTP connection and choose
your SSH server under Connect through. The page opens in a tab, and can't get around the SSH server.

**What is new?** Version 0.2.3 has a new licence and opens Fairlead's own website from the update bar. Version
0.2.2 fixed two security problems in web tabs of 0.2.0 and 0.2.1. See
[what's new](https://fairlead.wristvault.net/whats-new.html), with pictures, and [the details](SECURITY.md#fixed-problems).

**What is it written in?** The interface is Swift (SwiftUI and AppKit). The core for connections,
import, checks, VNC and Telnet is Rust. RDP uses FreeRDP, web pages use macOS's WebKit.

## Kinds of connections

| Kind | Encrypted | What works | What doesn't |
| --- | --- | --- | --- |
| RDP | Yes | See above | See [Known limits](#known-limits) |
| SSH | Yes | The `ssh` that comes with macOS, with your keys and settings | |
| SFTP | Yes | Files and folders both ways, through the same `ssh` | Links are skipped inside folders. No editing in place, no dragging out of the window |
| VNC | **No** | Password or none, keyboard, mouse, optional text clipboard, view only | Encrypted variants (VeNCrypt, RealVNC's own), file transfer, changing the remote resolution |
| ARD (Mac) | **No** | Screen sharing with a Mac account's name and password | Apple's own encryption and high performance mode, curtain mode, sending commands or files |
| Telnet | **No** | Types the username, offers a saved password | Rlogin, raw connections, serial ports |
| Web (HTTPS) | Yes | Pages in macOS's WebKit; saved passwords answer the browser's sign-in box | Filling in forms on a page. Cookies are gone when you close the tab |
| Web (HTTP) | **No** | The same | The same |

Connections that aren't encrypted have an open lock in the tree and say so in the tab all the time.
Go through an SSH server near the target ("Connect through") to protect most of the way.

## What it was tested with

Version 0.2.1 ran against this software in virtual machines on the same Mac:

| Kind | Server | What was checked |
| --- | --- | --- |
| SSH | OpenSSH 10.0 | Host key, wrong and right password, 200,000 lines of output, Control-C, a cut connection |
| SFTP | OpenSSH 10.0 | 1,500 small files and 30 MB down, 20 MB up, compared byte for byte, names in other scripts, reconnecting |
| RDP | Windows 11 Pro 26H2, with NLA | Wrong and right password, picture, typing, pasting text from the Mac, a dropped folder and a 25 MB file compared byte for byte, resizing, a cut connection, a changed certificate |
| RDP | xrdp 0.10 | Refused by default because it has no NLA; with the exception: picture, resizing |
| ARD | macOS 27.3 | Wrong and right password, picture, mouse, typing, Command shortcuts, a cut connection |
| VNC | TigerVNC 1.15, x11vnc 0.9 | Password, picture, mouse, typing, a new screen size, reconnecting |
| Telnet | GNU inetutils 2.6 (BusyBox with 0.2.0) | Sign-in, window size, Control-C |
| Web | nginx 1.26 | Own certificate, a changed certificate, sign-in box, HTTP |

The Linux servers ran on Debian 13. Every kind but HTTP also went through OpenSSH as a jump server. The Linux
servers were tested once more with a slow network that loses packets (80 ms, 2%). Everything worked,
but SFTP copies many small files slowly there, about two a second.

Not tested yet: Windows Server, company domains, real switches and other devices.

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
- **SFTP** is checked like SSH. A server can't choose where a file goes on your Mac, and nothing is
  replaced without a question.
- **HTTPS** pages from your server need a certificate that your Mac trusts or that you approved. A
  page can't open other apps, and Fairlead asks before an encrypted page leads to an unencrypted one.
  If such an unencrypted page wants your saved password, Fairlead asks once more.
- **VNC, ARD, Telnet and HTTP aren't encrypted**, and nothing proves who the server is. Before a saved
  password goes out as plain text (Telnet, HTTP), Fairlead asks. The default sign-in from the settings
  never sends its password to these.
- **Imports and backups are not trusted blindly.** Weaker security settings from an mRemoteNG file
  aren't taken over, and settings that can run commands wait for your review.
- **No telemetry and no account.** Apart from the update check below, Fairlead connects only to the
  servers you choose. A web page can load parts from other servers, as in any browser, except behind an
  SSH server.
- **The update check** asks GitHub (`api.github.com`) once a day for the number of the newest version.
  Nothing about you, your Mac or your connections is sent, not even which version you have. GitHub sees
  your IP address, as with any website. Fairlead never downloads or installs an update by itself. To
  turn the check off, open Settings, General. Version 0.2.0 and older had no such check.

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
- xrdp on Linux doesn't offer Network Level Authentication, so Fairlead refuses it until you turn off
  "Require Network Level Authentication" for that connection.
- Accounts that forbid NTLM, such as members of "Protected Users", can't sign in over RDP.
- Files go from the Mac to a remote desktop, not the other way round. The clipboard carries no
  pictures. Files can't be dropped onto SSH sessions; use an SFTP connection.
- Dropping files clicks where you let go and pastes there, so drop them on an open folder or the
  desktop. If the remote computer doesn't allow a shared clipboard, it doesn't work.
- VNC, ARD, SFTP, Telnet and web: see [Kinds of connections](#kinds-of-connections).
- If a Mac shows only black, turn Screen Sharing off and on again in System Settings > General > Sharing
  on that Mac. macOS sends a black picture when it was turned on by a command instead.
- Windows 11 lets in one person at a time. If someone is signed in at the computer itself, Windows asks
  them first, and ends your session if they don't answer.
- A web page behind an SSH server can only load what is on that same server and port. WebRTC, which
  pages use for calls and remote consoles, is off there, because it would go around the SSH server.
- No built-in VPN. An external tool can start one before a connection.
- Version 0.1.2 and older can't open the connection file once 0.2.0 or later has saved it. To be able to
  go back, copy `connections.json` first (see below).
- Updates aren't installed automatically: you download the new version and replace the old one. Version
  0.2.0 and older don't tell you about new versions.

## Where your data is

| What | Where |
| --- | --- |
| Connections, without passwords | `~/Library/Application Support/Fairlead/connections.json` |
| Backups, without passwords | `Backups` next to it, or a folder you choose |
| Your own themes | `themes` in the same folder |
| Servers you trust | `ssh-host-keys.json` and `rdp-certificates.json` (also for web) in the same folder |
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
| `core` | Rust: connection tree, inheritance, checks, saving, backups, import, VNC and Telnet |
| `Sources/FairleadKit` | Swift: Keychain, sessions, tabs, SFTP |
| `Sources/Fairlead` | The app, in SwiftUI and AppKit |
| `Sources/FairleadRDP` | A small C wrapper around FreeRDP, see [docs/rdp.md](docs/rdp.md) |
| `Sources/FairleadAskpass` | Hands passwords to `ssh` |
| `Scripts` | Build, tests, packaging, the website (`build-site.py`, `check-site.py`) and its pictures, a fake RDP server |
| `Tests` | Swift and C tests, fake servers |

`./Scripts/test-app.py` runs the app itself, invisibly, against the fake servers. It is part of `test.sh`.

The import tests use made-up files. To also check files made by mRemoteNG itself, clone mRemoteNG
and run, in `core`:

    MREMOTENG_FILES=<mRemoteNG>/mRemoteNGTests/Resources cargo test --lib opens_files -- --ignored

`./Scripts/release.sh <version>` makes the files for a release. It uploads nothing.

## Contributing

Bug reports and pull requests are welcome, see [CONTRIBUTING.md](CONTRIBUTING.md). Never post
passwords, real server names or a `confCons.xml` file.

## Licence

[PolyForm Shield 1.0.0](LICENSE). In short: use Fairlead for free, also at work, and read, change and share
its code, but don't use it for a product that competes with Fairlead, paid or free. If you pass it on, the licence
and the `Required Notice` line have to come along. The licence itself is what counts, not this summary.

Versions up to 0.2.2 were published under the MIT licence and stay under it.

The app contains FreeRDP, OpenSSL, SwiftTerm, UniFFI and other open source software under their own
licences: [THIRD-PARTY.md](THIRD-PARTY.md).
