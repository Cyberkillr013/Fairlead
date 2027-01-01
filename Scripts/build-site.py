#!/usr/bin/env python3
"""Writes the website's pages into docs/. Edit the text here, not in docs/*.html.

The guides and comparisons are in site_guides.py. llms-full.txt is made from the finished pages.

Usage: Scripts/build-site.py
"""
import html, json, pathlib, re, sys
from html.parser import HTMLParser

sys.dont_write_bytecode = True
from site_guides import GUIDES, table, ul

SITE = "https://fairlead.wristvault.net/"
REPO = "https://github.com/Cyberkillr013/Fairlead"
VERSION, DATE = "0.2.3", "2027-01-01"
LICENSE = "https://polyformproject.org/licenses/shield/1.0.0"
DMG = f"{REPO}/releases/download/v{VERSION}/Fairlead-{VERSION}.dmg"
# The day a page last changed in a way that readers notice, if that was after the release.
CHANGED = {}
# Lets Bing and others take a new address right away (indexnow.org). Public on purpose: it must be on the site.
INDEXNOW = "3f0c9a5be1d84a7296c4e85d17b06fa2"
ROBOTS = "index,follow,max-image-preview:large,max-snippet:-1,max-video-preview:-1"
# Search engines and assistants that may read everything. The rule for * says the same; some look for their own name.
CRAWLERS = ["Googlebot", "Bingbot", "Applebot", "DuckDuckBot", "GPTBot", "OAI-SearchBot", "ChatGPT-User", "ClaudeBot", "Claude-User", "Claude-SearchBot", "PerplexityBot", "Perplexity-User"]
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
    ("index", "Overview", SCREEN, "Fairlead: Mac Server Manager & Free mRemoteNG Alternative",
     "Fairlead is a free, native server and connection manager for Mac: RDP, SSH, VNC, SFTP and Telnet in tabs, Keychain passwords and mRemoteNG import.", []),
    ("features", "Features", FOLDER, "Features: RDP, SSH, VNC, SFTP and more on a Mac | Fairlead",
     "RDP, SSH, VNC, SFTP, Telnet and web pages in tabs, automatic reconnect, folders with inherited settings, themes and SSH jump servers.",
     [("sessions", "Sessions"), ("kinds", "Kinds of connections"), ("web", "Web pages"), ("files", "Files and clipboard"), ("folders", "Folders and settings"), ("look", "Themes and colors"), ("extras", "Extras")]),
    ("whats-new", "What's new", NEW, "What's new in Fairlead 0.2.3: a new licence",
     "Fairlead 0.2.3 has a new licence: still free, also at work, with public source code. Version 0.2.2 fixed two security problems in web tabs.",
     [("v023", "0.2.3"), ("v022", "0.2.2"), ("v021", "0.2.1"), ("v020", "0.2.0"), ("v012", "0.1.2"), ("v011", "0.1.1"), ("v010", "0.1.0")]),
    ("security", "Security", SHIELD, "Security: how Fairlead treats passwords and servers",
     "Passwords only in the macOS Keychain, unknown servers shown before sign-in, changed certificates and SSH keys blocked. Also lists fixed security problems.",
     [("servers", "Checking servers"), ("passwords", "Passwords"), ("fixed", "Fixed problems"), ("know", "Good to know"), ("faq", "Questions")]),
    ("mremoteng", "From mRemoteNG", SWAP, "mRemoteNG on a Mac: import confCons.xml into Fairlead",
     "mRemoteNG runs only on Windows. Fairlead is a separate Mac app that imports its confCons.xml: folders, inheritance and passwords included.",
     [("steps", "How to import"), ("what", "What comes along"), ("faq", "Questions")]),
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
    ("server-manager", "Is Fairlead a server manager for Mac?",
     "<p>Yes, for connecting to servers. Fairlead keeps Windows, Linux and Mac servers in folders and opens their sessions in tabs. It doesn't monitor servers, install updates on them or manage their users.</p>\n"
     '<p><a href="server-manager-mac.html">What Fairlead does as a server manager</a>.</p>'),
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
    ("use-at-work", "Can I use Fairlead at work?",
     "<p>Yes, for free and without a license per person. The PolyForm Shield license forbids only one thing that matters here: using Fairlead's code for a product that competes with it. Connecting to your company's servers is fine.</p>"),
    ("password-storage", "Where does Fairlead store passwords?",
     "<p>Fairlead stores connection passwords in the macOS login keychain. Passwords are not written to Fairlead's connection files or backups and are not synchronized to iCloud. "
     "Connection files still contain server names and usernames, so they should be protected as sensitive inventory information.</p>"),
    ("requirements", "Which Macs can run Fairlead?",
     f"<p>Fairlead {VERSION} requires macOS 26 or later and an Apple silicon Mac with an M1 or newer processor. It does not support Intel Macs, Windows, or Linux.</p>"),
    ("protocols", "Which protocols and enterprise RDP features does Fairlead support?",
     "<p>Fairlead supports RDP, SSH, SFTP, VNC, Apple Remote Desktop screen sharing, Telnet, HTTPS and HTTP, all of them also through SSH jump servers. "
     "It does not currently support encrypted VNC variants, Rlogin, serial ports, RD Gateway, Remote Credential Guard, Kerberos sign-in, or server farms behind a connection broker. "
     "These limits should be checked before migrating a production environment.</p>"),
    ("rd-gateway", "Does Fairlead support RD Gateway, Kerberos or a connection broker?",
     "<p>No. Fairlead has no RD Gateway, Kerberos sign-in, Remote Credential Guard or connection broker support, and refuses such connections. Microsoft's Windows App is free and supports RD Gateway and Remote Desktop Services.</p>"),
    ("team-vault", "Can a team share one vault of connections?",
     "<p>No. Fairlead is made for one person. Connections are in a local file and passwords in that person's Keychain. For a shared vault, look at Devolutions RDM or Royal TSX.</p>"),
    ("serial-rlogin", "Does Fairlead support serial console cables or Rlogin?",
     "<p>No, neither. On a Mac, mremoteMOS, MyXterm and SecureCRT support serial connections.</p>"),
    ("files-back", "Can I drag files from a Windows session back to my Mac?",
     "<p>No. Over RDP, files go from the Mac to the remote computer only. To copy in both directions, use an SFTP connection, if the computer has an SSH server.</p>"),
    ("remote-support", "Is Fairlead a remote support tool like TeamViewer or AnyDesk?",
     "<p>No. Fairlead connects to computers that your Mac can reach over your network, a VPN or an SSH server. It has no relay service and no program to install on the other computer.</p>"),
    ("first-start", "Why does macOS block Fairlead the first time?",
     "<p>Apple hasn't notarized Fairlead, so macOS asks you to decide. Open the app once and close the warning. Then open System Settings, Privacy &amp; Security, and click Open Anyway. You do this once per version.</p>\n"
     '<p><a href="download.html#start">The first start, step by step</a>.</p>'),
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
    ("black-mac", "Why do I see only a black screen?",
     "<p>If it is another Mac's screen: on that Mac, open System Settings, General, Sharing, and turn Screen Sharing off and on again. macOS sends a black picture when Screen Sharing was turned on by a command instead of there.</p>\n"
     "<p>If it is a Windows desktop over RDP: update Fairlead. In version 0.2.0 and older, the desktop could sit in a corner of a black picture until you resized the window.</p>"),
    ("windows-signed-out", "Why does Windows 11 end my RDP session after 30 seconds?",
     "<p>If it ends after about half a minute, someone else is probably signed in. Windows 11 lets in one person at a time. If someone is signed in at the computer itself, Windows asks them first, and ends your session if they don't answer within those 30 seconds. Sign them out, or connect with the same account.</p>"),
    ("ip-address", "Can I use an IP address instead of a name?",
     "<p>Yes. Fill in a name, an IP address, or both. With both, Fairlead connects to the address and shows the name.</p>"),
    ("updates", "How do updates work?",
     "<p>Once a day, Fairlead asks GitHub for the number of the newest version. If there is a newer one, a bar at the top of the window says so. You download it and replace the old app; nothing installs by itself. "
     "You can also choose Check for Updates in the Fairlead menu, or turn the daily check off in Settings, General.</p>\n"
     f'<p>Version 0.2.0 and older can\'t tell you about new versions. If you have one of these, <a href="download.html">update once by hand</a>.</p>'),
    ("update-privacy", "What does the update check send?",
     "<p>Only the question for the newest version. Nothing about you, your Mac or your connections is sent, not even which version you have. GitHub sees your IP address, as with any website.</p>"),
]

def questions(faq):
    return '<div class="q">' + "".join(f'<h3 id="{i}">{html.escape(q, False)}</h3>\n{a}\n' for i, q, a in faq) + "</div>"

MREMOTENG_FAQ = [
    ("import-passwords", "What happens to saved mRemoteNG passwords when I import them?",
     "<p>Fairlead decrypts them and saves them in the macOS login keychain. They are not written to Fairlead's own connection file or backups. The original confCons.xml stays as it is, so delete the copy on your Mac afterwards.</p>"),
    ("import-master", "Can I import a file that has a master password?",
     "<p>Yes, if you know the master password. Fairlead asks for it when you open the file. Without it, nobody can read the saved passwords.</p>"),
    ("import-skipped", "Which mRemoteNG connections are skipped?",
     "<p>Rlogin and other kinds that Fairlead doesn't support, and connections without a valid address. The preview lists each one with the reason before anything is imported.</p>"),
    ("import-back", "Can I keep using the same file on Windows and Mac?",
     "<p>Not with Fairlead. It imports confCons.xml once and then keeps its own list, so later changes don't go back. mRemoteNXT opens and saves the file itself and fits better if you work on both systems.</p>"),
    ("import-default-password", "Why is mRemoteNG's default password a risk?",
     f'<p>If you never set a master password, mRemoteNG encrypts the file with a default password that is <a href="https://github.com/mRemoteNG/mRemoteNG/blob/develop/mRemoteNG/Tree/Root/RootNodeInfo.cs">public in its source code</a>. Anyone who gets the file can read the passwords in it.</p>'),
]
SECURITY_FAQ = [
    ("keychain-or-file", "Why does Fairlead use the Keychain and not an encrypted file?",
     "<p>An encrypted file needs a password or key that the app has to get from somewhere. macOS already protects the login keychain and unlocks it when you sign in. So Fairlead stores passwords there and keeps none in its own files.</p>"),
    ("no-master-password", "Why is there no master password?",
     "<p>Because your Mac account does that job. The login keychain is unlocked with it, and Fairlead has no second vault to lock. Use a strong account password, and lock the screen when you leave.</p>"),
    ("mremoteng-default", "Is mRemoteNG's default password a security risk?",
     f'<p>Yes, if you never set a master password. mRemoteNG then uses <a href="https://github.com/mRemoteNG/mRemoteNG/blob/develop/mRemoteNG/Tree/Root/RootNodeInfo.cs">a default password from its public source code</a>, so anyone with your confCons.xml can read the passwords in it.</p>'),
    ("read-the-code", "Can I read Fairlead's source code?",
     f'<p>Yes, all of it is <a href="{REPO}">on GitHub</a>, and you can build the app yourself. The license is PolyForm Shield 1.0.0, which isn\'t an open source license in the strict sense: it forbids products that compete with Fairlead.</p>'),
    ("what-is-sent", "What does Fairlead send over the internet?",
     "<p>One question a day to GitHub, for the number of the newest version. It contains nothing about you, your Mac or your connections, not even your version. GitHub sees your IP address. Everything else goes to the servers you choose, and you can turn the question off.</p>"),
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

CARDS = [
    ("server-manager-mac", "All servers in one app", "Windows, Linux and Mac servers in folders, with one login for a whole group."),
    ("ssh-connection-manager-mac", "SSH and jump hosts", "Tabs, SFTP and servers behind a bastion, without typing ssh -J."),
    ("rdp-client-mac", "Windows desktops over RDP", "What works, what doesn't, and how to connect to Windows 11."),
    ("network-admin-mac", "Routers, switches, firewalls", "SSH, Telnet and admin pages through an SSH server."),
    ("homelab-mac", "A homelab", "Proxmox guests, a NAS, Linux machines and the router in one window."),
    ("termius-remmina-mac", "Coming from Termius or Remmina", "What Fairlead adds on a Mac, and what it lacks."),
]
GUIDE_CARDS = "".join(f'<div><h3><a href="{f}.html">{t}</a></h3><p>{d}</p></div>' for f, t, d in CARDS)

BODY = {}
BODY["index"] = f'''
<section class="pane"><div class="two"><div>
<h1>Free server and remote connection manager for Mac</h1>
<p class="lead">Fairlead is a free remote connection manager for macOS. It keeps RDP, SSH, VNC, SFTP, Telnet and web sessions in folders and tabs, with passwords in the macOS Keychain. Coming from Windows? It is also an mRemoteNG alternative that imports confCons.xml.</p>
<p class="note">Native app for Apple silicon with a Rust core. Version {VERSION} requires macOS 26 or later.</p>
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
<section class="pane"><h2>VNC, SFTP, Telnet and web pages too</h2>
<p>They open in the same tabs, tested against real Linux servers. This is a Debian desktop over VNC.</p>
{VNC}</section>
<section class="pane"><h2>Latest version: {VERSION}</h2>
<p>It has a new license: still free, also at work, with public source code. Version 0.2.2 fixed two security problems in web tabs, so update if you have 0.2.0 or 0.2.1. Since 0.2.1, a bar at the top also tells you when there is a new version.</p>
<p><a href="whats-new.html">See what's new, with pictures</a></p></section>
<section class="pane"><h2>Customize themes, fonts, and terminal colors in Studio</h2>
<p>Change themes, fonts, accent, terminal and folder colors while you look at them, right beside your sessions.</p>
{STUDIO_DARK}</section>
<section class="pane" id="compare"><h2 id="compare-title">Compare Fairlead with other Mac remote connection managers</h2>
<p>Fairlead is designed for individual developers and sysadmins who want a free Mac app for RDP, SSH and other common protocols, especially when moving from mRemoteNG. Other tools may be a better fit for Microsoft cloud desktops, large protocol catalogs, or shared team vaults.</p>
<div style="overflow-x:auto" role="region" aria-labelledby="compare-title" tabindex="0"><table><thead><tr><th>Product</th><th>Cost and license</th><th>RDP and SSH</th><th>mRemoteNG migration</th><th>Best fit</th></tr></thead><tbody>
<tr><th scope="row">Fairlead</th><td>Free; public source code, PolyForm Shield</td><td>Both, in tabs and split views, plus VNC, ARD, SFTP, Telnet, and web</td><td>confCons.xml import with folders, inheritance, and saved passwords moved to Keychain</td><td>Native workflows on Apple silicon, with passwords in Keychain</td></tr>
<tr><th scope="row">MyXterm</th><td>Free; Apache 2.0 open source</td><td>Both, plus VNC, Telnet, SFTP, FTP, S3, and serial</td><td>Lists mRemoteNG among its imports</td><td>The same app on Mac, Windows, and Linux; RD Gateway</td></tr>
<tr><th scope="row">mRemoteNXT</th><td>Free; GPL open source; beta</td><td>Both, plus VNC, Telnet, SFTP, and web</td><td>Opens and saves confCons.xml directly, with folders, inheritance, and encrypted passwords</td><td>Using one mRemoteNG file on both Windows and Mac</td></tr>
<tr><th scope="row">mremoteMOS</th><td>Free; Apache 2.0 open source</td><td>SSH in tabs; RDP through separately installed FreeRDP or Windows App; plus VNC, Telnet, and serial</td><td>Opens confCons.xml directly, with inheritance and master passwords, and saves it for Windows</td><td>Older Cisco equipment and serial consoles; interface in Spanish</td></tr>
<tr><th scope="row"><a href="royal-tsx-alternative.html">Royal TSX</a></th><td>Free edition with 2 open connections; paid editions; proprietary</td><td>Both, plus other connection types</td><td>mRemoteNG document import supported</td><td>Broad multi-protocol and credential management</td></tr>
<tr><th scope="row"><a href="windows-app-alternative.html">Windows App</a></th><td>Free; proprietary</td><td>RDP and Microsoft cloud desktops; no general SSH manager</td><td>No documented confCons.xml import</td><td>Remote PCs, Remote Desktop Services, Windows 365, and Azure Virtual Desktop</td></tr>
<tr><th scope="row"><a href="devolutions-rdm-alternative.html">Devolutions RDM</a></th><td>Free individual edition; paid team products; proprietary</td><td>Both, plus a large protocol catalog</td><td>Vendor documents mRemoteNG connection-file import</td><td>Broad protocol support, shared vaults, and team administration</td></tr>
</tbody></table></div>
<p style="margin-top:16px"><a href="alternatives.html">The full comparison, with Termius, Remmina and mRemoteNG</a></p>
<p>Sources: <a href="https://github.com/adramelech/MyXterm">MyXterm</a>, <a href="https://github.com/cremenescu/mRemoteNXT">mRemoteNXT</a>, <a href="https://github.com/b0tk/mRemoteMOS">mremoteMOS</a>, <a href="https://www.royalapps.com/ts/mac/features">Royal TSX</a> (<a href="https://www.royalapps.com/blog/royal-tsx-3-2-release">mRemoteNG import</a>), <a href="https://learn.microsoft.com/en-us/windows-app/get-started-connect-devices-desktops-apps">Microsoft Windows App</a>, and <a href="https://devolutions.net/compare/remote-desktop-manager-vs-mremoteng/">Devolutions RDM</a>.</p>
<p class="note">Comparison based on vendor and project documentation checked in January 2027. Features, editions, and pricing can change.</p></section>
<section class="pane" id="guides"><h2>Guides for your kind of work</h2><div class="cols">{GUIDE_CARDS}</div></section>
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
<h3>Goes through jump servers</h3><p>Reach a server through one or more SSH servers, for every kind of connection. Each one is checked and signed in to separately. <a href="ssh-connection-manager-mac.html#jump">How to set up a jump host</a></p></div></div></section>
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
<p class="note" style="margin-top:18px">ARD: another Mac's screen.</p>
<p>More detail: <a href="rdp-client-mac.html">RDP on a Mac</a>, <a href="ssh-connection-manager-mac.html">SSH and SFTP</a>, and <a href="network-admin-mac.html">Telnet and device web pages</a>.</p></section>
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
<p>There's no limit on folders or connections. <a href="server-manager-mac.html#folders">How folders share a login</a>. Search finds a server by name or address, and favorites keep the ones you use most together.</p></div></div></section>
<section class="pane" id="look"><h2>Themes and colors</h2>
<p>Click the paintbrush to open the Studio next to your sessions. Pick one of eight themes, or set the accent color, fonts and terminal colors yourself.</p>
{STUDIO_LIGHT}
<div class="two" style="margin-top:36px"><div><h3>A color for each folder</h3><p>It shows in the tree, on the tab and above the session, so production never looks like the lab.</p></div><div>{FOLDER_COLORS}</div></div></section>
<section class="pane" id="extras"><h2>Also included</h2><div class="cols">
<div><h3>Automatic backups</h3><p>Copies of your connection list, without passwords. A preview shows what changes before you restore one.</p></div>
<div><h3>External tools</h3><p>Run a program before, after or for a connection, such as starting a VPN.</p></div>
<div><h3>Sound, microphone, printers</h3><p>Also smart cards. Each is off until you turn it on for a connection or folder.</p></div>
<div><h3>Quick connect</h3><p>Type an IP address or name and press Return, without saving anything.</p></div>
<div><h3>Wake-on-LAN</h3><p>Add a MAC address to a connection and wake that computer from its menu.</p></div>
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
<p>Found a security problem? <a href="{REPO}/security">Report it privately on GitHub</a>.</p></section>
<section class="pane" id="faq"><h2>Questions about security</h2>{questions(SECURITY_FAQ)}</section>'''

# The same steps are on the page and in its structured data.
IMPORT_STEPS = [
    ("Find confCons.xml on Windows", "Close mRemoteNG. The file is usually in <code>%AppData%\\mRemoteNG</code>. Paste that into the address bar of File Explorer."),
    ("Copy the file to your Mac", "Use a USB stick or a network share you trust. The file holds your passwords, so don't send it by email or chat."),
    ("Open it in Fairlead", "Click the import button and choose the file. If it has a master password, Fairlead asks for it."),
    ("Look through the preview", "You see each connection, what would change, and what is skipped, such as Rlogin. Nothing has been saved yet."),
    ("Confirm the import", "Folders and inherited settings are kept. The passwords go to the macOS Keychain."),
    ("Test, then delete the copy", "Open a few connections and check that the login from the folder arrives. Then delete confCons.xml from your Mac, because it still holds your passwords."),
]
BODY["mremoteng"] = f'''
<section class="pane" id="steps"><div class="two"><div><h1>Move your mRemoteNG connections to a Mac</h1>
<p class="lead">Fairlead is a free Mac app that imports mRemoteNG's confCons.xml with folders, inheritance and saved passwords. mRemoteNG itself runs only on Windows. Fairlead works in a similar way, with a tree and tabs. It needs macOS 26 or later and Apple silicon (M1 or later).</p></div><div>{IMPORT}</div></div>
<h2 style="margin-top:36px">How to import confCons.xml</h2>
<ol>{"".join(f"<li><strong>{n}.</strong> {t}</li>" for n, t in IMPORT_STEPS)}</ol>
<p class="note">If you never set a master password, anyone with the file can read its passwords, because mRemoteNG then uses <a href="{MREMOTENG_DEFAULT}">a default password that's public in its source code</a>.</p></section>
<section class="pane" id="what"><h2>What comes along</h2>{table("mRemoteNG import", ["In mRemoteNG", "Imported?", "In Fairlead"], [
    ("Folders and inheritance", "Yes", "Kept, setting by setting"),
    ("Saved passwords", "Yes", "Moved to the macOS Keychain"),
    ("RDP", "Yes", "Network Level Authentication is turned on if it was off. A connection that uses an RD Gateway won't open"),
    ("SSH", "Yes", "SSH 1 becomes SSH 2, because SSH 1 is broken"),
    ("VNC and ARD", "Yes", "Marked as not encrypted"),
    ("Telnet, HTTP", "Yes", "Marked as not encrypted. Asks before it sends a saved password"),
    ("HTTPS", "Yes", "Opens in a tab, with a certificate check"),
    ("Weaker security settings", "No", "You can allow an exception yourself"),
    ("Commands and external tools", "Off at first", "They stay off until you've checked them"),
    ("Rlogin and other kinds", "No", "Skipped, with the reason in the preview"),
    ("SFTP", "Nothing to import", "mRemoteNG has no SFTP connections. Add them in Fairlead")])}
<p class="note" style="margin-top:16px">Fairlead isn't affiliated with mRemoteNG.</p></section>
<section class="pane" id="after"><h2>After the move</h2>{ul(
    'Put the login on a folder if it was saved on every connection. <a href="server-manager-mac.html#folders">How folders share a login</a>.',
    'Make Production red and the lab green. <a href="features.html#look">Colors for folders</a>.',
    'Add SFTP connections for your Linux servers. <a href="ssh-connection-manager-mac.html#sftp">SFTP next to the shell</a>.',
    'Not sure yet? <a href="alternatives.html">Compare other mRemoteNG alternatives for Mac</a>, such as mRemoteNXT, which keeps using confCons.xml itself.')}</section>
<section class="pane" id="faq"><h2>Questions about the import</h2>{questions(MREMOTENG_FAQ)}</section>'''

BODY["download"] = f'''
<section class="pane"><div class="two"><div><h1>Download Fairlead {VERSION} for Mac</h1><p class="lead">Fairlead is free, also at work. It needs a Mac with Apple silicon (M1 or later) and macOS 26 or later. There is no version for Intel Macs, Windows or Linux.</p>
<div class="go"><a class="btn" href="{DMG}">{DOWN}Download the .dmg</a><a class="btn calm" href="{REPO}/releases/latest">All files</a></div>
<p>Open the file and drag Fairlead to Applications.</p><p class="note">Early release. Keep your old tool at hand, and tell us what doesn't work.</p></div>
<div>{rows("Fairlead", [("Version", VERSION), ("Size", "8 MB"), ("Needs", "macOS 26, M1 or later"), ("Price", "Free"), ("Licence", "PolyForm Shield")])}</div></div></section>
<section class="pane" id="start"><h2>macOS blocks it the first time</h2><p>Apple hasn't checked ("notarised") this app, so macOS asks you to decide. If you trust the download:</p>
<ol><li>Open Fairlead. Close the warning without moving the app to the Trash.</li><li>Open System Settings, then Privacy &amp; Security, and scroll down to Security.</li><li>Click <strong>Open Anyway</strong> next to Fairlead.</li><li>Confirm with your password or Touch ID.</li></ol>
<p class="note">Once per version. Leave Gatekeeper, the macOS feature behind this, turned on.</p></section>
<section class="pane" id="check"><h2>Check the file</h2><ol><li>Download <code>SHA256SUMS</code> from <a href="{REPO}/releases/latest">the same release</a> into your Downloads folder.</li><li>Open Terminal and run the two lines below.</li><li>It must say OK after the file name. If it doesn't, delete the file and don't open it.</li></ol>
<pre>cd ~/Downloads
shasum -a 256 --ignore-missing -c SHA256SUMS</pre><p>You can also <a href="{REPO}#build-it-yourself">build it yourself</a>.</p></section>'''

BODY["help"] = f'''
<section class="pane" id="questions"><h1>Questions and answers</h1>
<p class="lead">What Fairlead is and does, <a href="#limits">what it can't do yet</a>, and <a href="#report">how to report a problem</a>.</p></section>
<section class="pane" id="faq"><h2>Fairlead FAQ</h2><p>Answers apply to Fairlead {VERSION}.</p>
{questions(FAQ)}</section>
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
<div class="go"><a class="btn" href="index.html">Go to the overview</a><a class="btn calm" href="help.html">Questions and answers</a></div>
<p>Or look at <a href="server-manager-mac.html">what Fairlead does</a>, <a href="mremoteng.html">how to move from mRemoteNG</a> or <a href="download.html">the download</a>.</p></section>'''

BY_FILE = {g["file"]: g for g in GUIDES}

def guide(g):
    """One guide or comparison: trail, answer, sections, questions, links."""
    up = BY_FILE.get(g["parent"])
    trail = '<a href="index.html">Home</a> › ' + (f'<a href="{up["file"]}.html">{up["tab"]}</a> › ' if up else "") + f'<span aria-current="page">{g["tab"]}</span>'
    links = {"mremoteng": "Move from mRemoteNG to a Mac", "security": "How Fairlead treats passwords and servers", "features": "All features", "help": "Questions and known limits", "download": "Download Fairlead for Mac"}
    more = ul(*(f'<a href="{f}.html">{BY_FILE[f]["h1"] if f in BY_FILE else links[f]}</a>' for f in g["related"]))
    return f'''
<section class="pane"><nav class="trail" aria-label="Breadcrumb">{trail}</nav><h1>{g["h1"]}</h1>
<p class="lead">{g["lead"]}</p>
<div class="go"><a class="btn" href="download.html">{DOWN}Download Fairlead</a><a class="btn calm" href="{REPO}">View source on GitHub</a></div>
{TERMS}</section>
{g["body"](lambda name: SHOTS[name])}
<section class="pane" id="faq"><h2>Questions and answers</h2>{questions(g["faq"])}</section>
<section class="pane" id="more"><h2>Read next</h2>{more}
<div class="go"><a class="btn" href="download.html">{DOWN}Download Fairlead</a><a class="btn calm" href="{REPO}">View source on GitHub</a></div>
<p class="note">Not notarized by Apple: <a href="download.html#start">how the first start works</a>.</p></section>'''

SHOTS = {"folder-colors": FOLDER_COLORS, "studio-dark": STUDIO_DARK, "sftp": SFTP, "windows": WINDOWS_11, "vnc": VNC, "plain-password": PLAIN,
         "main-dark": shot("main-dark", 900, "Fairlead in dark mode: a tree of connections, two tabs and a sign-in box"),
         "main-light": shot("main-light", 900, "Fairlead in light mode with the activity log open")}
for g in GUIDES:
    BODY[g["file"]] = guide(g)

WALL = ('<svg class="wall" viewBox="0 0 1600 1000" preserveAspectRatio="xMidYMid slice" aria-hidden="true"><defs><linearGradient id="sky" x1="0" y1="0" x2="0" y2="1">'
        '<stop offset="0" style="stop-color:var(--sky1)"></stop><stop offset=".62" style="stop-color:var(--sky2)"></stop></linearGradient></defs><rect width="1600" height="1000" fill="url(#sky)"></rect>'
        '<circle cx="1190" cy="430" r="74" style="fill:var(--sun)"></circle><path d="M0 560C220 430 380 470 560 540S900 430 1120 500s330-60 480-10v510H0z" style="fill:var(--h1)"></path>'
        '<path d="M0 660c190-90 400-60 620 0s420-90 620-50 260 30 360-10v400H0z" style="fill:var(--h2)"></path><path d="M0 760c260-60 480 30 760 10s520-70 840-20v250H0z" style="fill:var(--h3)"></path>'
        '<path d="M0 860c300-40 520 24 820 8s500-40 780-6v138H0z" style="fill:var(--sea)"></path></svg>')

def column(title, links):
    return f'<div><b>{title}</b>' + "".join(f'<a href="{h}">{t}</a>' for h, t in links) + "</div>"

FOOT = ('<nav class="pane links" aria-label="All pages">'
        + column("Fairlead", [(p[0] + ".html", p[1]) for p in PAGES])
        + column("Guides", [(g["file"] + ".html", g["tab"]) for g in GUIDES if "server-manager-mac" in (g["file"], g["parent"])])
        + column("Compare", [(g["file"] + ".html", g["tab"]) for g in GUIDES if "alternatives" in (g["file"], g["parent"])])
        + column("More", [(REPO, "Source on GitHub"), (REPO + "/issues", "Report a problem"), ("llms.txt", "Summary for AI assistants")]) + "</nav>")

def shell(page):
    """Everything inside <body>: the app's window around a page."""
    tree = "".join(f'<a href="{f}.html"{" class=on aria-current=page" if f == page else ""}>{i}{t}</a>'.replace("class=on aria-current=page", 'class="on" aria-current="page"')
                   + ("".join(f'<a class="sub" href="{"" if f == page else f + ".html"}#{s}">{n}</a>' for s, n in subs) if f == page else "")
                   for f, t, i, _, _, subs in PAGES)
    here = BY_FILE.get(page)
    for top in (g for g in GUIDES if not g["parent"]):
        on = ' class="on" aria-current="page"'
        tree += f'<a href="{top["file"]}.html"{on if top["file"] == page else ""}>{SCREEN if top["file"] != "alternatives" else SWAP}{top["tab"]}</a>'
        if here and top["file"] in (page, here["parent"]):
            tree += "".join(f'<a class="sub{" on" if g["file"] == page else ""}"{" aria-current=" + chr(34) + "page" + chr(34) if g["file"] == page else ""} href="{g["file"]}.html">{g["tab"]}</a>' for g in GUIDES if g["parent"] == top["file"])
    tabs = "".join(f'<a href="{f}.html"' + (' class="on" aria-current="page"' if f == page else "") + f'>{i}{t}</a>' for f, t, i, *_ in PAGES)
    get = "" if page == "download" else f'<a class="btn" href="download.html">Download</a>'
    return f'''{WALL}
<div class="win"><aside class="side"><div class="lights" aria-hidden="true"><i></i><i></i><i></i></div>
<nav class="tree" aria-label="Contents">{tree}</nav>
<div class="props"><b><img src="images/icon.png" alt="" width="34" height="34">Fairlead</b><dl><dt>Version</dt><dd>{VERSION}</dd><dt>Price</dt><dd>Free</dd><dt>Licence</dt><dd>PolyForm Shield</dd><dt>Needs</dt><dd>macOS 26, M1 or later</dd></dl></div></aside>
<div class="body"><header class="bar"><nav class="tabs" aria-label="Pages">{tabs}</nav>{get}</header>
<main>{BODY[page]}</main>
{FOOT}
<footer class="foot"><p>Free, with public source code. <a href="{REPO}/blob/main/LICENSE">Licence</a></p><p>Not affiliated with mRemoteNG, FreeRDP or Microsoft.</p><p><a href="{REPO}">GitHub</a></p></footer></div></div>'''

# The picture that stands for each page in link previews and search results: name, height, words.
PICTURES = {
    "main-light": ("main-light", 900, "Fairlead in light mode with the activity log open"),
    "features": ("main-dark", 900, "Fairlead with a tree of connections, two tabs and a sign-in box"),
    "whats-new": ("update", 1000, "A bar at the top of the Fairlead window says that a new version is available"),
    "security": ("plain-password", 1000, "Fairlead asks before it sends a saved password without encryption"),
    "mremoteng": ("main-dark", 900, "Fairlead with a tree of connections, two tabs and a sign-in box"),
    "download": ("studio-dark", 1000, "Fairlead with an SSH session and the theme Studio open"),
    "help": ("studio-dark", 1000, "Fairlead with an SSH session and the theme Studio open"),
}
for name, words in [("main-dark", "Fairlead with a tree of connections, two tabs and a sign-in box"), ("folder-colors", "A red Production folder and a green Lab folder in Fairlead"),
                    ("studio-dark", "Fairlead with an SSH session and the theme Studio open"), ("windows", "A Windows 11 desktop over RDP in a Fairlead tab"), ("plain-password", "Fairlead asks before it sends a saved password without encryption"),
                    ("vnc", "A Debian Linux desktop over VNC in a Fairlead tab"), ("sftp", "Files and folders on a server in a Fairlead tab")]:
    PICTURES[name] = (name, {"main-dark": 900, "folder-colors": 1105}.get(name, 1000), words)
for g in GUIDES:
    PICTURES[g["file"]] = PICTURES[g["picture"]]
FAQS = {"help": FAQ, "security": SECURITY_FAQ, "mremoteng": MREMOTENG_FAQ, **{g["file"]: g["faq"] for g in GUIDES}}

def plain(answer):
    return " ".join(html.unescape(re.sub(r"<[^>]+>", "", answer)).split())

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
        g = BY_FILE.get(page)
        up = BY_FILE.get(g["parent"]) if g else None
        trail = [("Home", SITE)] + ([(up["tab"], SITE + up["file"] + ".html")] if up else []) + [(g["tab"] if g else next(p[1] for p in PAGES if p[0] == page), url)]
        this["breadcrumb"] = {"@type": "BreadcrumbList", "itemListElement": [{"@type": "ListItem", "position": n, "name": t, "item": u} for n, (t, u) in enumerate(trail, 1)]}
    if page in FAQS:
        # From the same list as the visible questions, so the two can't differ.
        this["@type"] = "FAQPage" if page == "help" else ["WebPage", "FAQPage"]
        this["mainEntity"] = [{"@type": "Question", "name": q, "url": f"{url}#{i}", "acceptedAnswer": {"@type": "Answer", "text": plain(a)}} for i, q, a in FAQS[page]]
    if page == "mremoteng":
        graph.append({"@type": "HowTo", "@id": url + "#howto", "name": "How to import confCons.xml", "description": "Move mRemoteNG connections from Windows into Fairlead on a Mac.",
                      "step": [{"@type": "HowToStep", "position": n, "name": name, "text": plain(t), "url": url + "#steps"} for n, (name, t) in enumerate(IMPORT_STEPS, 1)]})
    return {"@context": "https://schema.org", "@graph": graph + [about]}

def software():
    return {
            "@type": "SoftwareApplication", "@id": SITE + "#software", "name": "Fairlead", "alternateName": "Fairlead for macOS",
            "url": SITE, "mainEntityOfPage": {"@id": SITE + "#page"},
            "description": "Fairlead is a free, native server and remote connection manager for macOS and an mRemoteNG alternative, with public source code. It manages tabbed RDP, SSH, VNC, SFTP, Telnet and web sessions, imports confCons.xml files, and stores passwords in macOS Keychain. "
                           "It has a native SwiftUI and AppKit interface, a Rust core, and uses FreeRDP.",
            "applicationCategory": "DeveloperApplication", "applicationSubCategory": "Server and Remote Connection Manager",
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
            "keywords": ["server manager for Mac", "macOS remote connection manager", "mRemoteNG alternative for Mac", "macOS RDP client", "SSH connection manager", "VNC client for Mac", "SFTP client for Mac", "Telnet client for Mac", "SSH jump host manager", "Apple silicon remote desktop"],
            "screenshot": [{"@type": "ImageObject", "url": f"{SITE}images/{n}.png", "width": 1600, "height": 1000, "caption": c} for n, c in [
                ("studio-dark", "Fairlead with an SSH session and the theme Studio open"), ("windows", "A Windows 11 desktop over RDP in a tab"), ("mac", "Another Mac's screen in a tab"),
                ("vnc", "A Debian Linux desktop over VNC in a tab"), ("sftp", "Files and folders on a server over SFTP"), ("plain-password", "Fairlead asks before it sends a saved password without encryption")]],
            "sameAs": [REPO]}

def social(page, title, desc, url):
    """What a link to the page looks like in chats and on social sites. The homepage has its own words and picture."""
    if page != "index":
        name, height, words = PICTURES[page]
        return f'''<meta name="robots" content="{ROBOTS}">
<meta property="og:type" content="website">
<meta property="og:site_name" content="Fairlead">
<meta property="og:title" content="{html.escape(title)}">
<meta property="og:description" content="{html.escape(desc)}">
<meta property="og:url" content="{url}">
<meta property="og:image" content="{SITE}images/{name}.png">
<meta property="og:image:width" content="1600">
<meta property="og:image:height" content="{height}">
<meta property="og:image:alt" content="{html.escape(words)}">
<meta name="twitter:card" content="summary_large_image">
<meta name="twitter:title" content="{html.escape(title)}">
<meta name="twitter:description" content="{html.escape(desc)}">
<meta name="twitter:image" content="{SITE}images/{name}.png">
<meta name="twitter:image:alt" content="{html.escape(words)}">'''
    title, picture, alt = "Fairlead: Free Server Manager for Mac and mRemoteNG Alternative", SITE + "images/fairlead-social.png", "Fairlead for macOS showing tabbed RDP and SSH sessions"
    return f'''<meta name="robots" content="{ROBOTS}">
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

class Words(HTMLParser):
    """Turns the text of a page into Markdown, for llms-full.txt."""
    def __init__(self, page):
        super().__init__()
        self.page, self.out, self.skip, self.cells, self.lists, self.href, self.pre = page, [], 0, None, [], None, False

    def handle_starttag(self, tag, attrs):
        a = dict(attrs)
        if self.skip:
            self.skip += tag not in ("img", "br", "input")
        elif tag in ("svg", "nav", "script") or a.get("role") == "img" or a.get("class") in ("go", "stat", "sheet"):
            self.skip = 1
        elif tag in ("h1", "h2", "h3"):
            self.out.append("\n\n" + "#" * (int(tag[1]) + 1) + " ")
        elif tag == "p" and self.cells is None:
            self.out.append("\n\n")
        elif tag in ("ol", "ul"):
            self.lists.append([tag, 0])
            self.out.append("\n")
        elif tag == "li":
            self.lists[-1][1] += 1
            self.out.append("\n" + (f"{self.lists[-1][1]}. " if self.lists[-1][0] == "ol" else "- "))
        elif tag == "thead":
            self.out.append("\n")
        elif tag == "tr":
            self.cells = 0
            self.out.append("\n|")
        elif tag in ("th", "td"):
            self.cells += 1
            self.out.append(" ")
        elif tag == "pre":
            self.pre = True
            self.out.append("\n\n```\n")
        elif tag == "code" and not self.pre:
            self.out.append("`")
        elif tag == "strong":
            self.out.append("**")
        elif tag == "a":
            h = a["href"]
            self.href = h if "://" in h else SITE + (self.page + h if h.startswith("#") else h).replace("index.html", "")
            self.out.append("[")

    def handle_endtag(self, tag):
        if self.skip:
            self.skip -= 1
        elif tag in ("th", "td"):
            self.out.append(" |")
        elif tag == "tr":
            self.row, self.cells = self.cells, None
        elif tag == "thead":
            self.out.append("\n|" + " --- |" * self.row)
        elif tag in ("ol", "ul"):
            self.lists.pop()
        elif tag == "pre":
            self.pre = False
            self.out.append("\n```")
        elif tag == "code" and not self.pre:
            self.out.append("`")
        elif tag == "strong":
            self.out.append("**")
        elif tag == "a":
            self.out.append(f"]({self.href})")

    def handle_data(self, data):
        if not self.skip:
            self.out.append(data if self.pre else re.sub(r"\s+", " ", data))

def words(page, title, url):
    parser = Words("" if page == "index" else page + ".html")
    parser.feed(BODY[page])
    text = re.sub(r"[ \t]+\n", "\n", "".join(parser.out))
    return f"# {title}\n\nSource: {url}\n" + re.sub(r"\n{3,}", "\n\n", text).rstrip() + "\n"

def main():
    everything = PAGES + [(g["file"], g["tab"], "", g["title"], g["desc"], []) for g in GUIDES]
    full = []
    for page, _, _, title, desc, _ in everything:
        url = SITE + ("" if page == "index" else page + ".html")
        full.append(words(page, title, url))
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
<script>{{const t=document.querySelector('.tabs'),o=t.querySelector('.on');if(o)t.scrollLeft=o.offsetLeft-t.offsetLeft-(t.clientWidth-o.offsetWidth)/2}}</script>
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
    (OUT / "robots.txt").write_text("User-agent: *\nAllow: /\n\n" + "".join(f"User-agent: {c}\n" for c in CRAWLERS) + f"Allow: /\n\nSitemap: {SITE}sitemap.xml\n")
    (OUT / f"{INDEXNOW}.txt").write_text(INDEXNOW)
    (OUT / "llms-full.txt").write_text(f"""# Fairlead: the whole website as text

> Fairlead is a free, native macOS remote connection and server manager for RDP, SSH, VNC, Mac screen sharing (ARD), SFTP, Telnet and web pages. It also imports mRemoteNG's confCons.xml. It needs macOS 26 or later and Apple silicon (M1 or later).

Version {VERSION}, {DATE}. Short summary: {SITE}llms.txt. Made from the pages of {SITE}, in the same order.

""" + "\n---\n\n".join(full))
    urls = "".join(f"  <url><loc>{SITE}{'' if p[0] == 'index' else p[0] + '.html'}</loc><lastmod>{max(DATE, CHANGED.get(p[0], DATE))}</lastmod></url>\n" for p in everything)
    (OUT / "sitemap.xml").write_text(f'<?xml version="1.0" encoding="UTF-8"?>\n<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">\n{urls}</urlset>\n')

if __name__ == "__main__":
    main()
