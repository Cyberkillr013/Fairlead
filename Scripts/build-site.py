#!/usr/bin/env python3
"""Writes the website's pages into docs/. Edit the text here, not in docs/*.html.

Usage: Scripts/build-site.py
"""
import html, json, pathlib, re

SITE = "https://fairlead.wristvault.net/"
REPO = "https://github.com/Cyberkillr013/Fairlead"
VERSION, DATE = "0.2.3", "2027-01-01"
LICENSE = "https://polyformproject.org/licenses/shield/1.0.0"
DMG = f"{REPO}/releases/download/v{VERSION}/Fairlead-{VERSION}.dmg"
# The day a page last changed in a way that readers notice, if that was after the release.
CHANGED = {}
OUT = pathlib.Path(__file__).resolve().parent.parent / "docs"

def icon(paths, size=17):
    return (f'<svg width="{size}" height="{size}" viewBox="0 0 20 20" fill="none" stroke="currentColor" stroke-width="1.6" '
            f'stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">{paths}</svg>')

SCREEN = icon('<rect x="2" y="3.5" width="16" height="10.5" rx="1.8"></rect><path d="M7 17h6M10 14v3"></path>')
FOLDER = icon('<path d="M2 6.2V15a1.8 1.8 0 0 0 1.8 1.8h12.4A1.8 1.8 0 0 0 18 15V7.6a1.8 1.8 0 0 0-1.8-1.8H10L8.2 3.7H3.8A1.8 1.8 0 0 0 2 5.5z"></path>')
SHIELD = icon('<path d="M10 2l6.5 2.4v5c0 4-2.700 7-6.500 8.600C6.200 16.400 3.500 13.400 3.500 9.400v-5z"></path>')
SWAP = icon('<path d="M3 7h13l-3.500-3.500M17 13H4l3.500 3.500"></path>')
DOWN = icon('<path d="M10 3v10M5.800 9l4.200 4.200L14.200 9M3.500 17h13"></path>')
NEW = icon('<path d="M10 2.500l2 5.500 5.500 2-5.500 2-2 5.500-2-5.500-5.500-2 5.500-2z"></path>')
HELP = icon('<circle cx="10" cy="10" r="7.800"></circle><path d="M7.700 7.800a2.300 2.300 0 1 1 3.300 2.100c-.7.4-1 .8-1 1.600M10 14.200v.1"></path>')

# file, tab, icon, title, description, sections in the tree
PAGES = [
    ("index", "Overview", SCREEN, "Fairlead: Free mRemoteNG Alternative for Mac (RDP & SSH)",
     "Fairlead is a free mRemoteNG alternative for macOS. Manage RDP, SSH, VNC and SFTP in tabs, import confCons.xml, and store passwords in Keychain.", []),
    ("features", "Features", FOLDER, "Features: RDP, SSH, VNC, SFTP and more on a Mac | Fairlead",
     "RDP, SSH, VNC, SFTP, Telnet and web pages in tabs, automatic reconnect, folders with inherited settings, themes and SSH jump servers.",
     [("sessions", "Sessions"), ("kinds", "Kinds of connections"), ("web", "Web pages"), ("files", "Files and clipboard"), ("folders", "Folders and settings"), ("look", "Themes and colors"), ("extras", "Extras")]),
    ("whats-new", "What's new", NEW, "What's new in Fairlead 0.2.3: a new licence",
     "Fairlead 0.2.3 has a new licence: still free, also at work, with public source code. Version 0.2.2 fixed two security problems in web tabs.",
     [("v023", "0.2.3"), ("v022", "0.2.2"), ("v021", "0.2.1"), ("v020", "0.2.0"), ("v012", "0.1.2"), ("v011", "0.1.1"), ("v010", "0.1.0")]),
    ("security", "Security", SHIELD, "Security: how Fairlead treats passwords and servers",
     "Passwords only in the macOS Keychain, unknown servers shown before sign-in, changed certificates and SSH keys blocked. Also lists fixed security problems.",
     [("servers", "Checking servers"), ("passwords", "Passwords"), ("fixed", "Fixed problems"), ("know", "Good to know")]),
    ("mremoteng", "From mRemoteNG", SWAP, "mRemoteNG on a Mac: import confCons.xml into Fairlead",
     "mRemoteNG runs only on Windows. Fairlead is a separate Mac app that imports its confCons.xml: folders, inheritance and passwords included.",
     [("steps", "How to import"), ("what", "What comes along")]),
    ("download", "Download", DOWN, "Download Fairlead for Mac (Apple silicon, macOS 26)",
     "Download the free Mac app, check it, and get past the first start. Needs Apple silicon and macOS 26 or later.",
     [("start", "The first start"), ("check", "Check the file")]),
    ("help", "Help", HELP, "Questions and known limits | Fairlead for Mac",
     "Answers about price, protocols, passwords and supported Macs, what Fairlead can't do yet, and how to report a problem.",
     [("faq", "Questions"), ("limits", "Known limits"), ("report", "Report a problem")]),
]

# id, question, answer as HTML. The ids are public addresses (help.html#...), so keep them.
FAQ = [
    ("what-is-fairlead", "What is Fairlead?",
     "<p>Fairlead is a free remote connection manager for macOS, with public source code. It organizes RDP, SSH, SFTP, VNC, Telnet and web sessions in folders and tabs, stores passwords in macOS Keychain, "
     "and imports mRemoteNG confCons.xml files. The native interface uses SwiftUI and AppKit, with a Rust core and FreeRDP.</p>"),
    ("mremoteng-for-mac", "Is there an mRemoteNG for Mac?",
     "<p>No, mRemoteNG itself runs only on Windows. Fairlead is a separate Mac app that works in a similar way: a tree of folders and connections, sessions in tabs, and settings inherited from folders. "
     "It imports mRemoteNG's confCons.xml, but isn't affiliated with mRemoteNG.</p>"),
    ("mremoteng-alternative", "What is a good mRemoteNG alternative for Mac?",
     "<p>Fairlead is designed for Mac users who want a free mRemoteNG alternative for RDP, SSH, VNC, SFTP, Telnet and web pages. It imports confCons.xml, preserves folders and saved passwords, "
     "and supports inherited folder credentials. Royal TSX or Devolutions RDM may be a better fit when you need even more protocols or shared team vaults; "
     "Windows App focuses on RDP and Microsoft cloud desktops.</p>"),
    ("confcons-import", "Can Fairlead import confCons.xml with saved passwords?",
     "<p>Yes. Fairlead previews an mRemoteNG confCons.xml file before importing its folders, inherited settings, saved passwords, and RDP, SSH, VNC, ARD, Telnet and web connections. "
     "If the file has a master password, you must provide it. Imported passwords are stored in macOS Keychain. "
     "Unsupported connection types and weaker security settings are identified during import.</p>\n"
     '<p><a href="mremoteng.html">See the complete mRemoteNG migration guide</a>.</p>'),
    ("free-open-source", "Is Fairlead free and open source?",
     "<p>It is free, also at work, without limits on folders or connections. It requires no account and contains no telemetry. "
     "It isn't open source in the strict sense, but the source code is public on GitHub.</p>\n"
     f'<p>You may read, use, change and share the code under the <a href="{LICENSE}">PolyForm Shield license</a>. You may not use it for a product that competes with Fairlead, paid or free. '
     "Versions up to 0.2.2 were published under the MIT license and stay under it.</p>"),
    ("password-storage", "Where does Fairlead store passwords?",
     "<p>Fairlead stores connection passwords in the macOS login keychain. Passwords are not written to Fairlead's connection files or backups and are not synchronized to iCloud. "
     "Connection files still contain server names and usernames, so they should be protected as sensitive inventory information.</p>"),
    ("requirements", "Which Macs can run Fairlead?",
     f"<p>Fairlead {VERSION} requires macOS 26 or later and an Apple silicon Mac with an M1 or newer processor. It does not support Intel Macs, Windows, or Linux.</p>"),
    ("protocols", "Which protocols and enterprise RDP features does Fairlead support?",
     "<p>Fairlead supports RDP, SSH, SFTP, VNC, Apple Remote Desktop screen sharing, Telnet, HTTPS and HTTP, all of them also through SSH jump servers. "
     "It does not currently support encrypted VNC variants, Rlogin, serial ports, RD Gateway, Remote Credential Guard, Kerberos sign-in, or server farms behind a connection broker. "
     "These limits should be checked before migrating a production environment.</p>"),
    ("production-readiness", "Is Fairlead ready for production use?",
     f"<p>Fairlead {VERSION} is an early release. It was tested against Windows 11, macOS 27 and Linux servers, but not across many real-world configurations, such as Windows Server or company domains. Test it against non-production servers first and keep your "
     "existing client available. The app is also unsigned with a paid Apple Developer certificate and is not notarized, so macOS requires an explicit Open Anyway exception during installation.</p>"),
    ("encryption", "Are VNC, Telnet and web connections encrypted?",
     "<p>HTTPS is. VNC, Mac screen sharing (ARD), Telnet and HTTP are not, because these protocols have no encryption that Fairlead supports. Fairlead marks them with an open lock and asks before it "
     "sends a saved Telnet or HTTP password. Since version 0.2.2 it also asks when an HTTPS connection leads to an unencrypted page that wants the password. "
     "To protect most of the way, go through an SSH server near the target.</p>"),
    ("web-through-ssh", "Can I open the web page of a router or firewall through SSH?",
     "<p>Yes. Add an HTTPS or HTTP connection and choose your SSH server under Connect through. The page then opens in a tab and loads through that server. "
     "It can only load what is on the same server and port, and WebRTC is off, so nothing goes around the SSH server. Remote consoles that need WebRTC don't work there.</p>"),
    ("security-fixes", "Which versions have known security problems?",
     '<p>Versions 0.2.0 and 0.2.1 have two problems in web tabs, both fixed in 0.2.2. An unencrypted page on an HTTPS connection could get a saved password without a question, '
     'and a hostile page opened through SSH could connect directly with WebRTC. If you open web pages in Fairlead, update. <a href="security.html#fixed">More about both</a>.</p>'),
    ("downgrade", "Can I go back to an older version of Fairlead?",
     "<p>Version 0.1.2 and older can't open your connection list once version 0.2.0 or later has saved it. To be able to go back, copy "
     "~/Library/Application Support/Fairlead/connections.json before you update.</p>"),
    ("black-mac", "Why does a Mac show only a black picture?",
     "<p>On that Mac, open System Settings, General, Sharing, and turn Screen Sharing off and on again. macOS sends a black picture when Screen Sharing was turned on by a command instead of there.</p>"),
    ("windows-signed-out", "Why does Windows 11 end my session after half a minute?",
     "<p>Windows 11 lets in one person at a time. If someone is signed in at the computer itself, Windows asks them first, and ends your session if they don't answer. Sign them out, or connect with the same account.</p>"),
    ("ip-address", "Can I use an IP address instead of a name?",
     "<p>Yes. Fill in a name, an IP address, or both. With both, Fairlead connects to the address and shows the name.</p>"),
    ("updates", "How do updates work?",
     "<p>Once a day, Fairlead asks GitHub for the number of the newest version. If there is a newer one, a bar at the top of the window says so. You download it and replace the old app; nothing installs by itself. "
     "You can also choose Check for Updates in the Fairlead menu, or turn the daily check off in Settings, General.</p>\n"
     f'<p>Version 0.2.0 and older can\'t tell you about new versions. If you have one of these, <a href="download.html">update once by hand</a>.</p>'),
    ("update-privacy", "What does the update check send?",
     "<p>Only the question for the newest version. Nothing about you, your Mac or your connections is sent, not even which version you have. GitHub sees your IP address, as with any website.</p>"),
]

WINDOWS = ('<div class="w" style="left:7%;top:10%;width:46%;height:56%"><i style="width:62%"></i><i style="width:78%"></i><i style="width:50%"></i><i style="width:70%"></i></div>'
           '<div class="w" style="left:43%;top:25%;width:48%;height:55%"><i style="width:44%"></i><i style="width:80%"></i><i style="width:66%"></i></div>'
           '<div class="task"><i></i><i></i><i></i><i></i></div>')

def desk(inner="", cls="", label=""):
    return f'<div class="desk {cls}" role="img" aria-label="{label}">{WINDOWS}{inner}</div>'

LOST = desk('<div class="card"><b>Disconnected</b>The connection was lost.<br><strong>Trying again for 47 seconds</strong><div class="pills"><span>Stop</span><span>Try Now</span></div></div>',
            "blur", "The last screen of a remote desktop, blurred, with a card: Disconnected, trying again for 47 seconds")
DROP = desk('<div class="drop"></div><div class="hint">Drop to copy to fs02</div><div class="sent"><u></u>Sending report.pdf 64%</div>',
            "", "A file being dropped onto a remote desktop, with a progress bar")

def rows(title, pairs):
    return f'<div class="sheet"><b class="t">{title}</b>' + "".join(f'<div class="row"><span>{a}</span><span>{b}</span></div>' for a, b in pairs) + "</div>"

IMPORT = rows("Import from mRemoteNG", [("Production / dc01", '<span class="ok">Ready</span>'), ("Production / web-01", '<span class="ok">Ready</span>'),
                                        ("Lab / legacy-hmi", '<span class="warn">NLA was off, now required</span>'), ("Lab / switch-3", '<span class="ok">Ready</span>'), ("Lab / old-unix", "Rlogin isn't supported yet")])

def shot(name, height, alt):
    """A picture of the app from Scripts/screenshots.py."""
    return f'<img class="shot" src="images/{name}.png" width="1600" height="{height}" loading="lazy" alt="{alt}">'

def at_once(picture):
    """For one at the top of a page, which should be there right away."""
    return picture.replace('loading="lazy"', 'fetchpriority="high"')

STUDIO_DARK = shot("studio-dark", 1000, "Fairlead in the dark Night Watch theme, with an SSH session and the Studio open beside it")
STUDIO_LIGHT = shot("studio-light", 1000, "The same window in the light Copper theme, with a serif font and a light terminal")
FOLDER_COLORS = shot("folder-colors", 1105, "A red Production folder and a green Lab folder. The open session has a red line above it")

TERMS = f'<p class="note">Free, also at work · Public source code · No account · No telemetry · Version {VERSION}</p>'

# Where mRemoteNG's source has the password it uses when you set none.
MREMOTENG_DEFAULT = "https://github.com/mRemoteNG/mRemoteNG/blob/develop/mRemoteNG/Tree/Root/RootNodeInfo.cs"

WINDOWS_11 = shot("windows", 1000, "A real Windows 11 desktop over RDP in a Fairlead tab, with its Settings window open")
MAC = shot("mac", 1000, "A real macOS desktop over screen sharing in a Fairlead tab. An open lock says that the connection isn't encrypted")
PLAIN = shot("plain-password", 1000, "A question in a Fairlead web tab: Send the saved password without encryption?")
UPDATE = shot("update", 1000, "A bar at the top of the Fairlead window says that a new version is available, with the buttons What's New and Download")
SFTP = shot("sftp", 1000, "Files and folders on a server in a Fairlead tab, with buttons to upload and download")
VNC = shot("vnc", 1000, "A Debian Linux desktop over VNC in a Fairlead tab. An open lock says that the connection isn't encrypted")

BODY = {}
BODY["index"] = f'''
<section class="pane"><div class="two"><div>
<h1>A free mRemoteNG alternative for macOS</h1>
<p class="lead">Fairlead is a free remote connection manager for macOS, built for developers and sysadmins moving from mRemoteNG. Manage RDP, SSH, VNC, SFTP, Telnet and web sessions in tabs, import confCons.xml with folders and saved passwords, and keep credentials in macOS Keychain.</p>
<p class="note">Native Apple silicon app with a Rust core. Version {VERSION} requires macOS 26 or later.</p>
<div class="go"><a class="btn" href="download.html">{DOWN}Download Fairlead for Apple silicon</a><a class="btn calm" href="mremoteng.html">Migrate from mRemoteNG</a><a class="btn calm" href="{REPO}">View source on GitHub</a></div>
{TERMS}
</div><div>{desk("", "", "A remote desktop with two windows, in a Fairlead tab")}<div class="stat">Connected, encrypted, certificate trusted</div></div></div></section>
<section class="pane"><h2>Manage RDP and SSH sessions in one native Mac app</h2><div class="cols" style="grid-template-columns:repeat(auto-fit,minmax(min(100%,340px),1fr))">
<div><h3>Tabbed RDP and SSH sessions</h3><p>All your servers in one window, organized in folders. VNC, Mac screen sharing, SFTP, Telnet and web pages open in tabs too. <a href="features.html#kinds">See every kind</a></p></div>
<div><h3>Inherited folder credentials and settings</h3><p>Set a username, password or resolution once on a folder, and the connections inside inherit it. Each setting can also be set on its own.</p></div>
<div><h3>macOS Keychain password storage</h3><p>Passwords are stored in your login keychain, never in Fairlead's own files or backups. <a href="security.html">More about security</a></p></div>
<div><h3>Drag files from Finder to Windows desktops</h3><p>Drop files or folders onto a remote desktop to copy them there. Copying goes from your Mac to the server, not back.</p></div>
</div></section>
<section class="pane"><div class="two"><div><h2>Import mRemoteNG confCons.xml into your Mac</h2>
<p>Open <code>confCons.xml</code> and see what it holds before anything changes. Folders, inheritance and saved passwords come along, and the passwords move to the macOS Keychain.</p>
<p><a href="mremoteng.html">How to migrate from mRemoteNG</a></p></div><div>{IMPORT}</div></div></section>
<section class="pane" id="trust"><h2>A Rust core and no built-in password</h2><div class="cols" style="grid-template-columns:repeat(auto-fit,minmax(min(100%,340px),1fr))">
<div><h3>Core written in Rust</h3><p>Your connection list, the mRemoteNG import, VNC, Telnet and the server checks run in Rust, a language that prevents many common memory bugs. RDP uses FreeRDP, which is written in C.</p></div>
<div><h3>No built-in password</h3><p>The macOS Keychain protects your passwords, so Fairlead needs no key of its own. mRemoteNG uses <a href="{MREMOTENG_DEFAULT}">a default password that's public in its source code</a>, unless you set a master password.</p></div>
<div><h3>Checks the server first</h3><p>You see an unknown server's fingerprint before your name or password is sent. If a known server's certificate or key changes, the connection is blocked.</p></div>
<div><h3>Open to inspection</h3><p>All the code is on <a href="{REPO}">GitHub</a>. Fairlead has no telemetry. It connects to the servers you choose, and once a day asks GitHub for the newest version, unless you turn that off.</p></div>
</div></section>
<section class="pane"><div class="two"><div>{LOST}</div><div><h2>Automatic reconnect with a visible countdown</h2>
<p>When a connection drops, your last screen stays, blurred, with the reason on top. Fairlead keeps trying for a minute and shows how long is left. You can change that time or stop it.</p></div></div></section>
<section class="pane"><h2>Windows 11 in a tab</h2>
<p>A real Windows 11 desktop over RDP. It follows your window as you resize it, and you can drop files onto it. <a href="whats-new.html#tested">See what was tested</a></p>
{WINDOWS_11}</section>
<section class="pane"><h2>New: VNC, SFTP, Telnet and web pages</h2>
<p>Five more kinds of connections open in the same tabs, tested against real Linux servers. This is a Debian desktop over VNC.</p>
{VNC}</section>
<section class="pane"><h2>Latest version: {VERSION}</h2>
<p>It fixes two security problems in web tabs: Fairlead now asks before any unencrypted page gets your saved password, and a web page opened through SSH can't get around the SSH server any more. Since 0.2.1, a bar at the top also tells you when there is a new version.</p>
<p><a href="whats-new.html">See what's new, with pictures</a></p></section>
<section class="pane"><h2>Customize themes, fonts, and terminal colors in Studio</h2>
<p>Change themes, fonts, accent, terminal and folder colors while you look at them, right beside your sessions.</p>
{STUDIO_DARK}</section>
<section class="pane" id="compare"><h2 id="compare-title">Compare Fairlead with other Mac remote connection managers</h2>
<p>Fairlead is designed for individual developers and sysadmins who want a free Mac app for RDP, SSH and other common protocols, especially when moving from mRemoteNG. Other tools may be a better fit for Microsoft cloud desktops, large protocol catalogs, or shared team vaults.</p>
<div style="overflow-x:auto" role="region" aria-labelledby="compare-title" tabindex="0"><table><thead><tr><th>Product</th><th>Cost and license</th><th>RDP and SSH</th><th>mRemoteNG migration</th><th>Best fit</th></tr></thead><tbody>
<tr><th scope="row">Fairlead</th><td>Free; public source code, PolyForm Shield</td><td>Both, in tabs and split views, plus VNC, ARD, SFTP, Telnet, and web</td><td>confCons.xml import with folders, inheritance, and saved passwords moved to Keychain</td><td>Native workflows on Apple silicon, with passwords in Keychain</td></tr>
<tr><th scope="row">mRemoteNXT</th><td>Free; GPL open source; beta</td><td>Both, plus VNC, Telnet, SFTP, and web</td><td>Opens and saves confCons.xml directly, with folders, inheritance, and encrypted passwords</td><td>Using one mRemoteNG file on both Windows and Mac</td></tr>
<tr><th scope="row">mremoteMOS</th><td>Free; Apache 2.0 open source</td><td>SSH in tabs; RDP through separately installed FreeRDP or Windows App; plus VNC, Telnet, and serial</td><td>Opens confCons.xml directly, with inheritance and master passwords, and saves it for Windows</td><td>Older Cisco equipment and serial consoles; interface in Spanish</td></tr>
<tr><th scope="row">Royal TSX</th><td>Free edition with usage limits; paid editions; proprietary</td><td>Both, plus other connection types</td><td>mRemoteNG document import supported</td><td>Broad multi-protocol and credential management</td></tr>
<tr><th scope="row">Windows App</th><td>Free; proprietary</td><td>RDP and Microsoft cloud desktops; no general SSH manager</td><td>No documented confCons.xml import</td><td>Remote PCs, Remote Desktop Services, Windows 365, and Azure Virtual Desktop</td></tr>
<tr><th scope="row">Devolutions RDM</th><td>Free individual edition; paid team products; proprietary</td><td>Both, plus a large protocol catalog</td><td>Vendor documents mRemoteNG connection-file import</td><td>Broad protocol support, shared vaults, and team administration</td></tr>
</tbody></table></div>
<p style="margin-top:16px">Sources: <a href="https://github.com/cremenescu/mRemoteNXT">mRemoteNXT</a>, <a href="https://github.com/b0tk/mRemoteMOS">mremoteMOS</a>, <a href="https://www.royalapps.com/ts/mac/features">Royal TSX</a> (<a href="https://www.royalapps.com/blog/royal-tsx-3-2-release">mRemoteNG import</a>), <a href="https://learn.microsoft.com/en-us/windows-app/get-started-connect-devices-desktops-apps">Microsoft Windows App</a>, and <a href="https://devolutions.net/compare/remote-desktop-manager-vs-mremoteng/">Devolutions RDM</a>.</p>
<p class="note">Comparison based on vendor and project documentation checked in December 2026. Features, editions, and pricing can change.</p></section>
<section class="pane"><h2>Download Fairlead {VERSION} for Apple silicon</h2>
<p>For Macs with an M1 or later and macOS 26 or later. Apple hasn't notarized this app, so macOS asks you to allow it the first time. <a href="download.html#start">How the first start works</a></p>
<div class="go"><a class="btn" href="download.html">{DOWN}Download Fairlead for Apple silicon</a></div>
{TERMS}</section>
<section class="pane"><div class="two"><div><h2>It's an early release</h2>
<p>This is version {VERSION}. I use it for my own work environment and it works great so far. It was also tested against Windows 11, macOS and real Linux servers, but not on many different setups, so try it on a lab machine first.</p>
<p>I built it with AI help.</p></div>
<div><h2>What's missing for your workflow?</h2>
<p>Tell me what you'd need, or what doesn't work. Never post passwords or real server names.</p>
<div class="go"><a class="btn" href="{REPO}/issues">Tell me on GitHub</a></div></div></div></section>'''

BODY["features"] = f'''
<section class="pane" id="sessions"><h1>Sessions in tabs or side by side</h1>
<p class="lead">Open as many sessions as you need, of any kind, and split the window to see two at once.</p><div class="two" style="margin-top:28px"><div>{LOST}</div><div>
<h3>Reconnects for a minute</h3><p>A dropped session says why and tries again, with a countdown. It never repeats a wrong password over and over, because that could lock your account.</p>
<h3>Resizes live</h3><p>The remote desktop changes size while you drag the window. Servers that can't do that get a scaled picture.</p>
<h3>Goes through jump servers</h3><p>Reach a server through one or more SSH servers, for every kind of connection. Each one is checked and signed in to separately.</p></div></div></section>
<section class="pane" id="kinds"><h2>Eight kinds of connections</h2><div style="overflow-x:auto"><table><thead><tr><th>Kind</th><th>Encrypted</th><th>What you can do</th></tr></thead><tbody>
<tr><th scope="row">RDP</th><td>Yes</td><td>Windows desktops, with live resizing, file drops, sound and printers</td></tr>
<tr><th scope="row">SSH</th><td>Yes</td><td>A terminal, with your keys and your own SSH settings</td></tr>
<tr><th scope="row">SFTP</th><td>Yes</td><td>Browse, upload, download, rename and delete, including whole folders</td></tr>
<tr><th scope="row">Web (HTTPS)</th><td>Yes</td><td>The admin pages of routers, firewalls and other devices, in a tab</td></tr>
<tr><th scope="row">VNC</th><td>No</td><td>See and control another screen, or only watch it</td></tr>
<tr><th scope="row">ARD</th><td>No</td><td>See and control another Mac, with its account name and password</td></tr>
<tr><th scope="row">Telnet</th><td>No</td><td>Old switches and routers. Asks before it sends a saved password</td></tr>
<tr><th scope="row">Web (HTTP)</th><td>No</td><td>Pages of devices without HTTPS</td></tr></tbody></table></div>
<p style="margin-top:16px">Connections that aren't encrypted have an open lock in the tree and say so in the tab. Going through an SSH server protects most of the way.</p>{SFTP}
<p class="note" style="margin-top:18px">SFTP: files and folders on a server.</p>{MAC}
<p class="note" style="margin-top:18px">ARD: another Mac's screen.</p></section>
<section class="pane" id="web"><h2>Web pages of routers and firewalls</h2>
<p>Open an admin page in a tab, next to the sessions it belongs to. Your saved password answers the browser's sign-in box, and cookies are gone when you close the tab.</p>
<div class="cols"><div><h3>The same certificate check</h3><p>An unknown certificate shows its fingerprint first. If a known one changes, the page is blocked.</p></div>
<div><h3>Through SSH</h3><p>Reach a page that only your server can see. It loads through the SSH server and can't get around it.</p></div>
<div><h3>Asks before plain text</h3><p>If a page isn't encrypted, Fairlead asks before it opens it from an HTTPS page, and again before it sends your password.</p></div></div></section>
<section class="pane" id="files"><div class="two"><div><h2>Drop a file where it should go</h2>
<p>Drag files or folders from Finder onto an open folder or the desktop of the remote computer. Copying in Finder and pressing Command-V works too.</p>
<p>Text copies both ways. With RDP, files go from your Mac to the server, not back. Use an SFTP connection to copy both ways.</p></div><div>{DROP}</div></div></section>
<section class="pane" id="folders"><div class="two"><div>{rows("app03", [("Name", "app03"), ("IP or host", "192.0.2.33"), ("Username", "app-deploy, from Production"), ("Password", "Saved in Keychain"), ("Resolution", "Fit to window")])}</div>
<div><h2>Set it once, on the folder</h2><p>Username, password, resolution, clipboard and more can come from the folder above. Each setting can be inherited or set on its own.</p>
<p>There's no limit on folders or connections. Search finds a server by name or address, and favorites keep the ones you use most together.</p></div></div></section>
<section class="pane" id="look"><h2>Themes and colors</h2>
<p>Click the paintbrush to open the Studio next to your sessions. Pick one of eight themes, or set the accent color, fonts and terminal colors yourself.</p>
{STUDIO_LIGHT}
<div class="two" style="margin-top:36px"><div><h3>A color for each folder</h3><p>It shows in the tree, on the tab and above the session, so production never looks like the lab.</p></div><div>{FOLDER_COLORS}</div></div></section>
<section class="pane" id="extras"><h2>Also included</h2><div class="cols">
<div><h3>Automatic backups</h3><p>Copies of your connection list, without passwords. A preview shows what changes before you restore one.</p></div>
<div><h3>External tools</h3><p>Run a program before, after or for a connection, such as starting a VPN.</p></div>
<div><h3>Sound, microphone, printers</h3><p>Also smart cards. Each is off until you turn it on for a connection or folder.</p></div>
<div><h3>Quick connect</h3><p>Type an IP address or name and press Return, without saving anything.</p></div>
<div><h3>Activity log</h3><p>Shows what connected, failed or dropped, and when.</p></div>
<div><h3>Light and dark</h3><p>Follows your Mac, with a frosted window you can tint.</p></div>
<div><h3>News about updates</h3><p>A bar at the top says when there is a new version. Nothing installs by itself, and you can turn it off.</p></div></div></section>'''

BODY["whats-new"] = f'''
<section class="pane" id="v023"><h1>What's new in 0.2.3</h1>
<p class="lead">A small update with a new licence. Fairlead stays free, also at work, and its source code stays public.</p>
{at_once(UPDATE)}
<p class="note" style="margin:18px 0 28px">The picture shows a made-up version.</p>
<div class="cols"><div><h3>A new licence</h3><p>Fairlead is now under <a href="{LICENSE}">PolyForm Shield</a> instead of MIT. You may use, read, change and share it. You may not use it for a product that competes with Fairlead, paid or free.</p></div>
<div><h3>Older versions stay MIT</h3><p>Versions up to 0.2.2 were published under the MIT licence. That doesn't change.</p></div>
<div><h3>Fairlead's own address</h3><p>What's New and Download in the update bar now open fairlead.wristvault.net directly.</p></div></div></section>
<section class="pane"><h2>How to update</h2><p>Versions 0.2.1 and 0.2.2 tell you by themselves. Version 0.2.0 and older can't, so download this one yourself. Coming from 0.1.2? <a href="#before">Read this first</a>.</p>
<div class="go"><a class="btn" href="download.html">{DOWN}Get {VERSION}</a><a class="btn calm" href="{REPO}/releases">All releases</a></div></section>
<section class="pane" id="v022"><h2>0.2.2: two security fixes for web tabs</h2><p class="note">31 December 2026</p>
<p class="lead">If you open web pages in Fairlead and have 0.2.0 or 0.2.1, please update.</p>
{PLAIN}
<div class="cols"><div><h3>Asks before every unencrypted password</h3><p>On an HTTPS connection, an unencrypted page could get your saved password without a question, if you had chosen to go on to such a page. Now Fairlead looks at the page itself, and always asks.</p></div>
<div><h3>No way around the SSH server</h3><p>A hostile web page opened through SSH could connect directly to other computers with WebRTC. That could show your public address. WebRTC is now off in those tabs.</p></div>
<div><h3>Nothing selected at launch</h3><p>Quick connect no longer takes the keyboard when Fairlead opens, so a reopened session gets what you type.</p></div></div></section>
<section class="pane"><h2>Which versions are affected</h2><p>Both problems are in 0.2.0 and 0.2.1, the first versions with web tabs. They came up in a security review of all of Fairlead's code. Nobody has reported that they were used.</p>
<p><a href="{REPO}/blob/main/SECURITY.md#fixed-problems">The details</a></p></section>
<section class="pane" id="v021"><h2>0.2.1: real Windows, a real Mac and news about updates</h2><p class="note">31 December 2026</p>
<p class="lead">Tested with real Windows and a real Mac, and it tells you when there is a new version.</p>
{WINDOWS_11}
<div class="cols"><div><h3>Windows fits right away</h3><p>After signing in with a saved password, a Windows desktop could sit in a corner of a black picture until you resized the window. That's fixed.</p></div>
<div><h3>News about updates</h3><p>A bar at the top says that there is a newer version. Click Download, or the x to hide it until the next one.</p></div>
<div><h3>No more stuck keys</h3><p>When you switched to another app with Command-Tab, a remote computer could think that Command was still down, so a W closed its window. The same could happen with Control, Option and Shift.</p></div>
<div><h3>A complete activity log</h3><p>Things that happened quickly, such as trusting a server, could be missing from the log.</p></div>
<div><h3>Nothing left of web pages</h3><p>A web page opened through SSH left a small file with the server's address on your Mac. That's fixed, and old ones are deleted.</p></div>
<div><h3>SFTP comes back</h3><p>If the connection drops again while it is coming back, Fairlead keeps trying. A server without SFTP always gets the right message.</p></div>
<div><h3>VoiceOver</h3><p>VoiceOver can now switch "Inherit" on and off when you edit a connection.</p></div></div></section>
<section class="pane" id="tested"><h2>Tested with real Windows and a real Mac</h2>
<p>This version ran against Windows 11 Pro, macOS 27 and six servers on Linux: signing in, typing, copying, resizing, cut connections and changed certificates. It also ran over a slow network that loses packets. Not tested yet: Windows Server and company domains.</p>
<p><a href="{REPO}#what-it-was-tested-with">What was tested, in detail</a></p>
{MAC}
<p class="note" style="margin-top:18px">A real Mac's screen in a tab. If a Mac shows only black, <a href="help.html#black-mac">turn Screen Sharing off and on again</a> in its System Settings.</p></section>
<section class="pane" id="update-check">{UPDATE}
<p class="note" style="margin:18px 0 28px">The new bar at the top. The picture shows a made-up version.</p><div class="two"><div><h2>What the update check does</h2><p>Until now, Fairlead never looked for updates. From this version on, it asks GitHub once a day for the number of the newest version.</p>
<p>Nothing about you, your Mac or your connections is sent. GitHub sees your IP address, as with any website. You can turn it off in Settings, General.</p></div>
<div><h2>You decide</h2><p>Nothing installs by itself. You download the new version and replace the old one.</p></div></div></section>
<section class="pane" id="v020"><h2>0.2.0: five more kinds of connections</h2><p class="note">31 December 2026</p>
<p class="lead">Fairlead now opens VNC, Mac screen sharing, SFTP, Telnet and web pages, next to RDP and SSH and in the same tabs.</p>
{VNC}
<div class="cols"><div><h3>VNC</h3><p>See and control another screen, or only watch it. The picture above is a real Debian desktop.</p></div>
<div><h3>Mac screen sharing</h3><p>Sign in to another Mac with its account name and password.</p></div>
<div><h3>SFTP</h3><p>Browse a server's files and copy whole folders both ways. Fairlead asks before it replaces anything.</p></div>
<div><h3>Telnet</h3><p>For old switches and routers. Types your username, and asks before it sends the password.</p></div>
<div><h3>Web pages</h3><p>Admin pages of routers and firewalls in a tab, with the same certificate check as RDP.</p></div>
<div><h3>Through SSH, too</h3><p>Every kind can go through your SSH jump servers.</p></div></div></section>
<section class="pane"><h2>Files on a server</h2><p>Drop files into the window to upload them. A dropped connection comes back to the same folder.</p>{SFTP}</section>
<section class="pane"><div class="two"><div><h2>Tested against real servers</h2><p>This version ran against OpenSSH, xrdp, TigerVNC, x11vnc, two Telnet servers and nginx on Linux. That turned up two Telnet bugs, both fixed: a stray character after signing in, and another one after Control-C.</p>
<p><a href="{REPO}#what-it-was-tested-with">What was tested, in detail</a></p></div>
<div id="before"><h2>Before you update from 0.1.2</h2><p>Version 0.1.2 can't open your connection list once 0.2.0 has saved it. To be able to go back, first copy <code>connections.json</code> from <code>~/Library/Application Support/Fairlead</code>.</p>
<p>VNC, Mac screen sharing, Telnet and HTTP aren't encrypted. Fairlead marks them with an open lock.</p></div></div></section>
<section class="pane" id="v012"><h2>0.1.2: the Studio</h2><p class="note">30 December 2026</p>
<p class="lead">Fairlead can now look the way you like. Everything is in the new Studio, a panel beside your sessions, and you see each change right away.</p>
{STUDIO_DARK}
<div class="cols"><div><h3>Eight themes</h3><p>Each one has a light and a dark side and brings its own terminal colors.</p></div>
<div><h3>Your own colors and fonts</h3><p>Change the accent color, the app's font and text size, and the terminal's colors and font.</p></div>
<div><h3>Undo</h3><p>Take back any change, or go back to the standard look with one click.</p></div>
<div><h3>Save and share</h3><p>Save your theme, and import or export it as a small file that holds only colors.</p></div>
<div><h3>Always readable</h3><p>Fairlead adjusts colors that would be hard to read.</p></div>
<div><h3>Safe questions stay the same</h3><p>Questions about passwords and trust look the same in every theme.</p></div></div></section>
<section class="pane"><h2>Light, dark, or both</h2><p>Themes follow your Mac's light and dark mode, or stay the way you set them.</p>{STUDIO_LIGHT}</section>
<section class="pane"><h2>A color for each folder</h2><p>Make production red and the lab green. The color shows in the tree, on the tab and above the session, so you always see where you are.</p>{FOLDER_COLORS}
<p class="note" style="margin-top:18px">All pictures show made-up servers. On your Mac the window also has a see-through glass effect.</p></section>
<section class="pane" id="v011"><h2>0.1.1</h2><p class="note">23 December 2026</p><p>A new app icon: a locked window wired to your servers.</p></section>
<section class="pane" id="v010"><h2>0.1.0</h2><p class="note">23 December 2026</p><p>The first release: RDP and SSH in tabs, folders with inherited settings, mRemoteNG import, passwords in the Keychain, automatic reconnect and backups.</p></section>'''

BODY["security"] = f'''
<section class="pane" id="servers"><div class="two"><div><h1>It checks the server first</h1>
<p class="lead">An unknown server shows its fingerprint before Fairlead sends your name or password. You decide.</p>
<p>If a server you know suddenly shows another certificate or SSH key, the connection is blocked and you see both.</p></div>
<div>{rows("Do you trust this server?", [("Server", "192.0.2.33"), ("Issued to", "CN=app03"), ("Why it asks", '<span class="warn">Your Mac doesn&#39;t know who issued it</span>'), ("SHA-256", '<span class="mono">53 19 6A 82 EC E5 12 45 08 BA E8 82 74 1C 6C 53</span>')])}</div></div></section>
<section class="pane" id="passwords"><h2>Passwords stay in the Keychain</h2><div class="cols">
<div><h3>Not in files</h3><p>The connection list and its backups contain no passwords. macOS encrypts the Keychain and it stays on this Mac.</p></div>
<div><h3>No built-in password</h3><p>The Keychain protects your passwords, so Fairlead needs no key of its own. It only knows mRemoteNG's public default password, to read files you import.</p></div>
<div><h3>Core written in Rust</h3><p>The import, the connection list, VNC, Telnet and the server checks run in Rust, with its unsafe features blocked. RDP uses FreeRDP, which is written in C.</p></div>
<div><h3>Strict by default</h3><p>RDP needs Network Level Authentication and TLS 1.2 or later. Exceptions are per connection and marked in the tree.</p></div>
<div><h3>Imports aren't trusted</h3><p>Settings from a file that can run commands stay off until you've looked at them.</p></div>
<div><h3>No telemetry</h3><p>No account and no usage data. Apart from the update check, Fairlead connects only to the servers you choose.</p></div>
<div><h3>A small update check</h3><p>Once a day, Fairlead asks GitHub for the number of the newest version. It sends nothing about you, your Mac or your connections, and installs nothing. GitHub sees your IP address. You can turn it off in Settings, General.</p></div></div></section>
<section class="pane" id="fixed"><h2>Fixed security problems</h2>
<p>Both were in web tabs, in versions 0.2.0 and 0.2.1, and are fixed in 0.2.2. They came up in a security review of the code. Nobody has reported that they were used.</p>
<div class="cols"><div><h3>A password without a question</h3><p>After you chose to go on from an HTTPS connection to an unencrypted page, that page could get your saved password. To misuse it, someone had to be able to read or change the network traffic.</p></div>
<div><h3>A way around the SSH server</h3><p>A hostile page opened through SSH could connect directly to other computers with WebRTC, and so show your public address or send data past the tunnel. It couldn't get at saved passwords.</p></div></div>
{PLAIN}
<p class="note" style="margin-top:18px">Fairlead now asks this every time an unencrypted page wants your saved password.</p></section>
<section class="pane" id="know"><h2>Good to know</h2><ul>
<li>VNC, Mac screen sharing (ARD), Telnet and HTTP aren't encrypted, and nothing proves who the server is. They have an open lock in the tree, and the tab says so all the time. Fairlead asks before it sends a saved Telnet or HTTP password.</li>
<li>A web page can load parts from other servers, as in any browser, except behind an SSH server. WebRTC, which pages use for calls and remote consoles, is off there.</li>
<li>If an unencrypted page on an HTTPS connection wants your saved password, Fairlead asks first.</li>
<li>Server names and usernames are stored unencrypted on your Mac.</li>
<li>The text clipboard is shared with a remote desktop when you click or type in it. You can turn that off for a connection or a folder. Text that a password manager marked as secret isn't shared.</li>
<li>A certificate that your Mac already trusts, also one from your company, is accepted without a question.</li>
<li>Fairlead isn't notarised by Apple and doesn't run in Apple's app sandbox.</li>
<li>Someone who controls your unlocked Mac account can use what you can use.</li></ul>
<p>Found a security problem? <a href="{REPO}/security">Report it privately on GitHub</a>.</p></section>'''

BODY["mremoteng"] = f'''
<section class="pane" id="steps"><div class="two"><div><h1>Move your mRemoteNG connections to a Mac</h1>
<p class="lead">mRemoteNG runs only on Windows. Fairlead is a separate Mac app that works in a similar way and reads its file.</p>
<ol><li>On Windows, find <code>confCons.xml</code>. It's usually in <code>%AppData%\\mRemoteNG</code>.</li><li>Copy it to your Mac.</li><li>In Fairlead, click the import button and open the file.</li><li>Look through the list and confirm.</li></ol>
<p class="note">If the file has a master password, Fairlead asks for it. Delete the copy afterwards: it still holds your passwords. If you never set a master password, anyone with the file can read them, because mRemoteNG then uses <a href="{MREMOTENG_DEFAULT}">a default password that's public in its source code</a>.</p></div><div>{IMPORT}</div></div></section>
<section class="pane" id="what"><h2>What comes along</h2><div style="overflow-x:auto"><table><thead><tr><th>In mRemoteNG</th><th>In Fairlead</th></tr></thead><tbody>
<tr><td>Folders and inheritance</td><td>Kept, setting by setting</td></tr><tr><td>RDP, SSH, VNC, ARD, Telnet, HTTP and HTTPS connections</td><td>Ready to use</td></tr><tr><td>Saved passwords</td><td>Moved to the macOS Keychain</td></tr>
<tr><td>Weaker security settings</td><td>Not taken over. You can allow an exception yourself</td></tr><tr><td>Commands and external tools</td><td>Off until you've checked them</td></tr><tr><td>Other kinds, such as Rlogin</td><td>Not supported</td></tr></tbody></table></div>
<p class="note" style="margin-top:16px">Fairlead isn't affiliated with mRemoteNG.</p></section>'''

BODY["download"] = f'''
<section class="pane"><div class="two"><div><h1>Download Fairlead {VERSION} for Mac</h1><p class="lead">Free, for Macs with Apple silicon and macOS 26 or later.</p>
<div class="go"><a class="btn" href="{DMG}">{DOWN}Download the .dmg</a><a class="btn calm" href="{REPO}/releases/latest">All files</a></div>
<p>Open the file and drag Fairlead to Applications.</p><p class="note">Early release. Keep your old tool at hand, and tell us what doesn't work.</p></div>
<div>{rows("Fairlead", [("Version", VERSION), ("Size", "8 MB"), ("Needs", "macOS 26, M1 or later"), ("Price", "Free"), ("Licence", "PolyForm Shield")])}</div></div></section>
<section class="pane" id="start"><h2>macOS blocks it the first time</h2><p>Apple hasn't checked ("notarised") this app, so macOS asks you to decide. If you trust the download:</p>
<ol><li>Open Fairlead. Close the warning without moving the app to the Trash.</li><li>Open System Settings, then Privacy &amp; Security, and scroll down to Security.</li><li>Click <strong>Open Anyway</strong> next to Fairlead.</li><li>Confirm with your password or Touch ID.</li></ol>
<p class="note">Once per version. Leave Gatekeeper, the macOS feature behind this, turned on.</p></section>
<section class="pane" id="check"><h2>Check the file</h2><p>Download <code>SHA256SUMS</code> from the same release and run this in Terminal. It must say OK.</p>
<pre>cd ~/Downloads
shasum -a 256 --ignore-missing -c SHA256SUMS</pre><p>You can also <a href="{REPO}#build-it-yourself">build it yourself</a>.</p></section>'''

BODY["help"] = f'''
<section class="pane" id="questions"><h1>Questions and answers</h1>
<p class="lead">What Fairlead is and does, <a href="#limits">what it can't do yet</a>, and <a href="#report">how to report a problem</a>.</p></section>
<section class="pane" id="faq"><h2>Fairlead FAQ</h2><p>Answers apply to Fairlead {VERSION}.</p>
<div class="q">{"".join(f'<h3 id="{i}">{html.escape(q, False)}</h3>{chr(10)}{a}{chr(10)}' for i, q, a in FAQ)}</div></section>
<section class="pane" id="limits"><h2>What it can't do yet</h2><ul>
<li>RD Gateway, Remote Credential Guard, Kerberos sign-in and server farms behind a connection broker. Fairlead refuses these rather than connecting in a weaker way.</li>
<li>Accounts that forbid NTLM, such as members of "Protected Users", can't sign in over RDP.</li>
<li>Copying files from a remote desktop to the Mac, or dropping files onto an SSH session. Use an SFTP connection for that.</li>
<li>Encrypted VNC, such as VeNCrypt or RealVNC's own, and Apple's encrypted screen sharing.</li>
<li>Rlogin, raw connections and serial ports. Filling in sign-in forms on web pages.</li>
<li>xrdp on Linux has no Network Level Authentication, so Fairlead refuses it until you allow that for the connection.</li></ul></section>
<section class="pane" id="report"><h2>Something doesn't work?</h2><p>Tell us what you did, what happened and which version you have. Never post passwords, real server names or your <code>confCons.xml</code>.</p>
<div class="go"><a class="btn" href="{REPO}/issues">Report a problem</a><a class="btn calm" href="{REPO}/security">Report a security problem</a></div></section>'''

BODY["404"] = f'''
<section class="pane"><h1>This page doesn't exist</h1><p class="lead">The address may be old or mistyped.</p>
<div class="go"><a class="btn" href="index.html">Go to the overview</a><a class="btn calm" href="help.html">Questions and answers</a></div></section>'''

WALL = ('<svg class="wall" viewBox="0 0 1600 1000" preserveAspectRatio="xMidYMid slice" aria-hidden="true"><defs><linearGradient id="sky" x1="0" y1="0" x2="0" y2="1">'
        '<stop offset="0" style="stop-color:var(--sky1)"></stop><stop offset=".62" style="stop-color:var(--sky2)"></stop></linearGradient></defs><rect width="1600" height="1000" fill="url(#sky)"></rect>'
        '<circle cx="1190" cy="430" r="74" style="fill:var(--sun)"></circle><path d="M0 560C220 430 380 470 560 540S900 430 1120 500s330-60 480-10v510H0z" style="fill:var(--h1)"></path>'
        '<path d="M0 660c190-90 400-60 620 0s420-90 620-50 260 30 360-10v400H0z" style="fill:var(--h2)"></path><path d="M0 760c260-60 480 30 760 10s520-70 840-20v250H0z" style="fill:var(--h3)"></path>'
        '<path d="M0 860c300-40 520 24 820 8s500-40 780-6v138H0z" style="fill:var(--sea)"></path></svg>')

def shell(page):
    """Everything inside <body>: the app's window around a page."""
    tree = "".join(f'<a href="{f}.html"{" class=on aria-current=page" if f == page else ""}>{i}{t}</a>'.replace("class=on aria-current=page", 'class="on" aria-current="page"')
                   + ("".join(f'<a class="sub" href="{"" if f == page else f + ".html"}#{s}">{n}</a>' for s, n in subs) if f == page else "")
                   for f, t, i, _, _, subs in PAGES)
    tabs = "".join(f'<a href="{f}.html"' + (' class="on" aria-current="page"' if f == page else "") + f'>{i}{t}</a>' for f, t, i, *_ in PAGES)
    get = "" if page == "download" else f'<a class="btn" href="download.html">Download</a>'
    return f'''{WALL}
<div class="win"><aside class="side"><div class="lights" aria-hidden="true"><i></i><i></i><i></i></div>
<nav class="tree" aria-label="Contents">{tree}</nav>
<div class="props"><b><img src="images/icon.png" alt="" width="34" height="34">Fairlead</b><dl><dt>Version</dt><dd>{VERSION}</dd><dt>Price</dt><dd>Free</dd><dt>Licence</dt><dd>PolyForm Shield</dd><dt>Needs</dt><dd>macOS 26, M1 or later</dd></dl></div></aside>
<div class="body"><header class="bar"><nav class="tabs" aria-label="Pages">{tabs}</nav>{get}</header>
<main>{BODY[page]}</main>
<footer class="foot"><p>Free, with public source code. <a href="{REPO}/blob/main/LICENSE">Licence</a></p><p>Not affiliated with mRemoteNG, FreeRDP or Microsoft.</p><p><a href="{REPO}">GitHub</a></p></footer></div></div>'''

# The picture that stands for each page in link previews and search results: name, height, words.
PICTURES = {
    "features": ("main-dark", 900, "Fairlead with a tree of connections, two tabs and a sign-in box"),
    "whats-new": ("update", 1000, "A bar at the top of the Fairlead window says that a new version is available"),
    "security": ("plain-password", 1000, "Fairlead asks before it sends a saved password without encryption"),
    "mremoteng": ("main-dark", 900, "Fairlead with a tree of connections, two tabs and a sign-in box"),
    "download": ("studio-dark", 1000, "Fairlead with an SSH session and the theme Studio open"),
    "help": ("studio-dark", 1000, "Fairlead with an SSH session and the theme Studio open"),
}
WEBSITE = {"@type": "WebSite", "@id": SITE + "#website", "name": "Fairlead", "alternateName": "Fairlead for macOS", "url": SITE, "inLanguage": "en"}

def structured(page, title, url, desc):
    """What the page is, for search engines. Everything in it is also on the page."""
    about = software() if page == "index" else {"@type": "SoftwareApplication", "@id": SITE + "#software", "name": "Fairlead", "url": SITE}
    this = {"@type": "WebPage", "@id": url + "#page", "name": title, "description": desc, "url": url, "inLanguage": "en",
            "dateModified": max(DATE, CHANGED.get(page, DATE)), "isPartOf": {"@id": SITE + "#website"}, "about": {"@id": SITE + "#software"}}
    graph = [WEBSITE, this]
    if page != "index":
        name, height, words = PICTURES[page]
        this["primaryImageOfPage"] = {"@type": "ImageObject", "url": f"{SITE}images/{name}.png", "width": 1600, "height": height, "caption": words}
        this["breadcrumb"] = {"@type": "BreadcrumbList", "itemListElement": [
            {"@type": "ListItem", "position": 1, "name": "Fairlead", "item": SITE},
            {"@type": "ListItem", "position": 2, "name": next(p[1] for p in PAGES if p[0] == page), "item": url}]}
    if page == "help":
        # From the same list as the visible questions, so the two can't differ.
        text = lambda answer: html.unescape(re.sub(r"<[^>]+>", "", answer)).replace("\n", " ")
        this["@type"] = "FAQPage"
        this["mainEntity"] = [{"@type": "Question", "name": q, "url": f"{url}#{i}", "acceptedAnswer": {"@type": "Answer", "text": text(a)}} for i, q, a in FAQ]
    return {"@context": "https://schema.org", "@graph": graph + [about]}

def software():
    return {
            "@type": "SoftwareApplication", "@id": SITE + "#software", "name": "Fairlead", "alternateName": "Fairlead for macOS",
            "url": SITE, "mainEntityOfPage": {"@id": SITE + "#page"},
            "description": "Fairlead is a free mRemoteNG alternative for macOS, with public source code. It manages tabbed RDP, SSH, VNC, SFTP, Telnet and web sessions, imports confCons.xml files, and stores passwords in macOS Keychain. "
                           "It has a native SwiftUI and AppKit interface, a Rust core, and uses FreeRDP.",
            "applicationCategory": "DeveloperApplication", "applicationSubCategory": "Remote Desktop and SSH Connection Manager",
            "operatingSystem": "macOS 26 or later", "processorRequirements": "Apple silicon (M1 or later)", "availableOnDevice": "Mac",
            "softwareVersion": VERSION, "datePublished": DATE, "dateModified": DATE, "inLanguage": "en",
            "license": LICENSE, "isAccessibleForFree": True, "downloadUrl": DMG, "installUrl": DMG,
            "releaseNotes": SITE + "whats-new.html", "softwareHelp": SITE + "help.html",
            "author": {"@type": "Person", "name": "cyberkillr013", "url": "https://github.com/Cyberkillr013"},
            "offers": {"@type": "Offer", "price": 0, "priceCurrency": "USD", "url": SITE + "download.html"},
            "featureList": ["Tabbed RDP and SSH sessions", "VNC and Mac screen sharing", "SFTP file browser with uploads and downloads", "Telnet, HTTPS and HTTP sessions", "Admin pages of routers and firewalls in a tab, also through SSH", "Asks before it sends a saved Telnet or web password without encryption", "mRemoteNG confCons.xml import with folders and saved passwords", "macOS Keychain credential storage",
                            "Inherited folder credentials and settings", "SSH jump server support for every kind of connection", "Finder-to-RDP drag-and-drop file transfers",
                            "Automatic reconnect with blurred screen and countdown", "Live theme, font, terminal color, and folder color customization",
                            "Automatic connection-list backups", "Tells you about new versions", "No account or telemetry"],
            "keywords": ["mRemoteNG alternative for Mac", "macOS remote connection manager", "RDP manager macOS", "SSH connection manager", "VNC client for Mac", "SFTP client for Mac", "Apple silicon remote desktop"],
            "screenshot": [{"@type": "ImageObject", "url": f"{SITE}images/{n}.png", "width": 1600, "height": 1000, "caption": c} for n, c in [
                ("studio-dark", "Fairlead with an SSH session and the theme Studio open"), ("windows", "A Windows 11 desktop over RDP in a tab"), ("mac", "Another Mac's screen in a tab"),
                ("vnc", "A Debian Linux desktop over VNC in a tab"), ("sftp", "Files and folders on a server over SFTP"), ("plain-password", "Fairlead asks before it sends a saved password without encryption")]],
            "sameAs": [REPO]}

def social(page, title, desc, url):
    """What a link to the page looks like in chats and on social sites. The homepage has its own words and picture."""
    if page != "index":
        name, height, words = PICTURES[page]
        return f'''<meta name="robots" content="index,follow,max-image-preview:large">
<meta property="og:type" content="website">
<meta property="og:site_name" content="Fairlead">
<meta property="og:title" content="{html.escape(title)}">
<meta property="og:description" content="{html.escape(desc)}">
<meta property="og:url" content="{url}">
<meta property="og:image" content="{SITE}images/{name}.png">
<meta property="og:image:width" content="1600">
<meta property="og:image:height" content="{height}">
<meta property="og:image:alt" content="{html.escape(words)}">
<meta name="twitter:card" content="summary_large_image">'''
    title, picture, alt = "Fairlead — Free mRemoteNG Alternative for Mac", SITE + "images/fairlead-social.png", "Fairlead for macOS showing tabbed RDP and SSH sessions"
    return f'''<meta name="robots" content="index,follow,max-image-preview:large">
<meta property="og:type" content="website">
<meta property="og:site_name" content="Fairlead">
<meta property="og:locale" content="en_US">
<meta property="og:title" content="{title}">
<meta property="og:description" content="Tabbed RDP, SSH, VNC and SFTP, confCons.xml import, macOS Keychain credentials, and inherited folder settings. Free and native, with public source code.">
<meta property="og:url" content="{url}">
<meta property="og:image" content="{picture}">
<meta property="og:image:type" content="image/png">
<meta property="og:image:width" content="1200">
<meta property="og:image:height" content="630">
<meta property="og:image:alt" content="{alt}">
<meta name="twitter:card" content="summary_large_image">
<meta name="twitter:title" content="{title}">
<meta name="twitter:description" content="Native RDP, SSH, VNC and SFTP connection management for macOS, with mRemoteNG import and Keychain passwords.">
<meta name="twitter:image" content="{picture}">
<meta name="twitter:image:alt" content="{alt}">'''

def main():
    for page, _, _, title, desc, _ in PAGES:
        url = SITE + ("" if page == "index" else page + ".html")
        body = shell(page).replace('href="index.html"', 'href="./"')
        (OUT / f"{page}.html").write_text(f'''<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>{html.escape(title)}</title>
<meta name="description" content="{html.escape(desc)}">
<link rel="canonical" href="{url}">
<link rel="stylesheet" href="site.css">
<link rel="icon" type="image/png" href="images/icon.png">
<link rel="describedby" href="llms.txt">
{social(page, title, desc, url)}
<script type="application/ld+json">{json.dumps(structured(page, title, url, desc), ensure_ascii=False)}</script>
</head>
<body>
{body}
<script>{{const t=document.querySelector('.tabs'),o=t.querySelector('.on');t.scrollLeft=o.offsetLeft-t.offsetLeft-(t.clientWidth-o.offsetWidth)/2}}</script>
</body>
</html>
''')
    missing = shell("404").replace('href="index.html"', 'href="./"')
    # Addresses that don't exist can be at any depth, so links start at the top.
    (OUT / "404.html").write_text(f'''<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<base href="/">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="robots" content="noindex">
<title>Page not found | Fairlead</title>
<link rel="stylesheet" href="site.css">
<link rel="icon" type="image/png" href="images/icon.png">
</head>
<body>
{missing}
</body>
</html>
''')
    (OUT / "robots.txt").write_text(f"User-agent: *\nAllow: /\n\nSitemap: {SITE}sitemap.xml\n")
    urls = "".join(f"  <url><loc>{SITE}{'' if p[0] == 'index' else p[0] + '.html'}</loc><lastmod>{max(DATE, CHANGED.get(p[0], DATE))}</lastmod></url>\n" for p in PAGES)
    (OUT / "sitemap.xml").write_text(f'<?xml version="1.0" encoding="UTF-8"?>\n<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">\n{urls}</urlset>\n')

if __name__ == "__main__":
    main()
