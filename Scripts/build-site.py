#!/usr/bin/env python3
"""Writes the website's pages into docs/. Edit the text here, not in docs/*.html.

Usage: Scripts/build-site.py
"""
import html, json, pathlib

SITE = "https://cyberkillr013.github.io/Fairlead/"
REPO = "https://github.com/Cyberkillr013/Fairlead"
VERSION, DATE = "0.1.0", "2026-12-23"
DMG = f"{REPO}/releases/download/v{VERSION}/Fairlead-{VERSION}.dmg"
OUT = pathlib.Path(__file__).resolve().parent.parent / "docs"

def icon(paths, size=17):
    return (f'<svg width="{size}" height="{size}" viewBox="0 0 20 20" fill="none" stroke="currentColor" stroke-width="1.6" '
            f'stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">{paths}</svg>')

SCREEN = icon('<rect x="2" y="3.5" width="16" height="10.5" rx="1.8"></rect><path d="M7 17h6M10 14v3"></path>')
FOLDER = icon('<path d="M2 6.2V15a1.8 1.8 0 0 0 1.8 1.8h12.4A1.8 1.8 0 0 0 18 15V7.6a1.8 1.8 0 0 0-1.8-1.8H10L8.2 3.7H3.8A1.8 1.8 0 0 0 2 5.5z"></path>')
SHIELD = icon('<path d="M10 2l6.5 2.4v5c0 4-2.700 7-6.500 8.600C6.200 16.400 3.500 13.400 3.500 9.400v-5z"></path>')
SWAP = icon('<path d="M3 7h13l-3.500-3.500M17 13H4l3.500 3.500"></path>')
DOWN = icon('<path d="M10 3v10M5.800 9l4.200 4.200L14.200 9M3.500 17h13"></path>')
HELP = icon('<circle cx="10" cy="10" r="7.800"></circle><path d="M7.700 7.800a2.300 2.300 0 1 1 3.300 2.100c-.7.4-1 .8-1 1.600M10 14.200v.1"></path>')

# file, tab, icon, title, description, sections in the tree
PAGES = [
    ("index", "Overview", SCREEN, "Fairlead: RDP and SSH connection manager for Mac",
     "Free, open source remote connection manager for macOS. RDP and SSH in one window, with folders, tabs, Keychain passwords and mRemoteNG import.", []),
    ("features", "Features", FOLDER, "Features: RDP and SSH sessions on a Mac | Fairlead",
     "Tabs, live resizing, automatic reconnect, folders with inherited settings, SSH jump servers and dropping files onto a remote desktop.",
     [("sessions", "Sessions"), ("files", "Files and clipboard"), ("folders", "Folders and settings"), ("extras", "Extras")]),
    ("security", "Security", SHIELD, "Security: how Fairlead treats passwords and servers",
     "Passwords only in the macOS Keychain, unknown servers shown before sign-in, changed certificates and SSH keys blocked. No telemetry.",
     [("servers", "Checking servers"), ("passwords", "Passwords"), ("know", "Good to know")]),
    ("mremoteng", "From mRemoteNG", SWAP, "mRemoteNG on a Mac: import confCons.xml into Fairlead",
     "mRemoteNG runs only on Windows. Fairlead is a separate Mac app that imports its confCons.xml: folders, inheritance and passwords included.",
     [("steps", "How to import"), ("what", "What comes along")]),
    ("download", "Download", DOWN, "Download Fairlead for Mac (Apple silicon, macOS 26)",
     "Download the free Mac app, check it, and get past the first start. Needs Apple silicon and macOS 26 or later.",
     [("start", "The first start"), ("check", "Check the file")]),
    ("help", "Help", HELP, "Questions and known limits | Fairlead for Mac",
     "Answers about price, protocols, passwords and supported Macs, what Fairlead can't do yet, and how to report a problem.",
     [("questions", "Questions"), ("limits", "Known limits"), ("report", "Report a problem")]),
]

FAQ = [
    ("Is there an mRemoteNG for Mac?", "mRemoteNG itself runs only on Windows. Fairlead is a separate Mac app that works in a similar way and can import mRemoteNG's connection file."),
    ("Is Fairlead free?", "Yes. It is open source under the MIT licence, without limits on folders or connections, and without an account."),
    ("Which protocols does it support?", "RDP and SSH, also through SSH jump servers. VNC, SFTP, Telnet and web connections are not supported."),
    ("Which Macs does it run on?", "Macs with Apple silicon (M1 or later) and macOS 26 or later."),
    ("Where are my passwords?", "Only in the macOS Keychain, which macOS encrypts. They are never in Fairlead's own files or backups."),
    ("Can I use an IP address instead of a name?", "Yes. Fill in a name, an IP address, or both. With both, Fairlead connects to the address and shows the name."),
    ("How do updates work?", "There is no automatic update. Look at the Releases page on GitHub now and then."),
    ("What is it written in?", "The interface is Swift, the core for connections, import and checks is Rust, and RDP uses FreeRDP."),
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
                                        ("Lab / legacy-hmi", '<span class="warn">NLA was off, now required</span>'), ("Lab / switch-3", "Telnet isn't supported yet")])

BODY = {}
BODY["index"] = f'''
<section class="pane"><div class="two"><div>
<h1>All your servers in one Mac window</h1>
<p class="lead">Fairlead is a free, open source connection manager for remote desktops (RDP) and SSH. It's made for people who used mRemoteNG on Windows and moved to a Mac.</p>
<div class="go"><a class="btn" href="download.html">{DOWN}Download for Mac</a><a class="btn calm" href="{REPO}">Source on GitHub</a></div>
<p class="note">Needs Apple silicon and macOS 26. This is a first release: RDP isn't widely tested against real Windows servers yet.</p>
</div><div>{desk("", "", "A remote desktop with two windows, in a Fairlead tab")}<div class="stat">Connected, encrypted, certificate trusted</div></div></div></section>
<section class="pane"><div class="two"><div>{LOST}</div><div><h2>A dropped connection comes back by itself</h2>
<p>Your last screen stays, blurred, with the reason on top. Fairlead keeps trying for a minute and shows how long is left. You can change that time or stop it.</p></div></div></section>
<section class="pane"><div class="two"><div><h2>Bring your mRemoteNG file</h2>
<p>Open <code>confCons.xml</code> and see what it holds before anything changes. Folders, inheritance and saved passwords come along.</p>
<p><a href="mremoteng.html">How to switch from mRemoteNG</a></p></div><div>{IMPORT}</div></div></section>
<section class="pane"><h2>Built like a Mac app</h2><div class="cols">
<div><h3>Resizes with the window</h3><p>Drag the corner and the remote desktop follows while you drag.</p></div>
<div><h3>Drop files on the desktop</h3><p>Drag a file or folder from Finder onto a remote desktop to copy it there.</p></div>
<div><h3>Folders pass on settings</h3><p>Set a username once on a folder. Every connection in it takes it over, unless it has its own.</p></div>
<div><h3>Passwords in the Keychain</h3><p>Never in a file, a backup or a log. <a href="security.html">More about security</a></p></div>
</div></section>'''

BODY["features"] = f'''
<section class="pane" id="sessions"><h1>Sessions in tabs or side by side</h1>
<p class="lead">Open as many RDP and SSH sessions as you need, and split the window to see two at once.</p><div class="two" style="margin-top:28px"><div>{LOST}</div><div>
<h3>Reconnects for a minute</h3><p>A dropped session says why and tries again, with a countdown. It never repeats a wrong password over and over, because that could lock your account.</p>
<h3>Resizes live</h3><p>The remote desktop changes size while you drag the window. Servers that can't do that get a scaled picture.</p>
<h3>Goes through jump servers</h3><p>Reach a server through one or more SSH servers, for RDP too. Each one is checked and signed in to separately.</p></div></div></section>
<section class="pane" id="files"><div class="two"><div><h2>Drop a file where it should go</h2>
<p>Drag files or folders from Finder onto an open folder or the desktop of the remote computer. Copying in Finder and pressing Command-V works too.</p>
<p>Text copies both ways. Files go from your Mac to the server, not back, and not to SSH sessions yet.</p></div><div>{DROP}</div></div></section>
<section class="pane" id="folders"><div class="two"><div>{rows("app03", [("Name", "app03"), ("IP or host", "192.0.2.33"), ("Username", "app-deploy, from Production"), ("Password", "Saved in Keychain"), ("Resolution", "Fit to window")])}</div>
<div><h2>Set it once, on the folder</h2><p>Username, password, resolution, clipboard and more can come from the folder above. Each setting can be inherited or set on its own.</p>
<p>There's no limit on folders or connections. Search finds a server by name or address, and favorites keep the ones you use most together.</p></div></div></section>
<section class="pane" id="extras"><h2>Also included</h2><div class="cols">
<div><h3>Automatic backups</h3><p>Copies of your connection list, without passwords. A preview shows what changes before you restore one.</p></div>
<div><h3>External tools</h3><p>Run a program before, after or for a connection, such as starting a VPN.</p></div>
<div><h3>Sound, microphone, printers</h3><p>Also smart cards. Each is off until you turn it on for a connection or folder.</p></div>
<div><h3>Quick connect</h3><p>Type an IP address or name and press Return, without saving anything.</p></div>
<div><h3>Activity log</h3><p>Shows what connected, failed or dropped, and when.</p></div>
<div><h3>Light and dark</h3><p>Follows your Mac, with a frosted window you can tint.</p></div></div></section>'''

BODY["security"] = f'''
<section class="pane" id="servers"><div class="two"><div><h1>It checks the server first</h1>
<p class="lead">An unknown server shows its fingerprint before Fairlead sends your name or password. You decide.</p>
<p>If a server you know suddenly shows another certificate or SSH key, the connection is blocked and you see both.</p></div>
<div>{rows("Do you trust this server?", [("Server", "192.0.2.33"), ("Issued to", "CN=app03"), ("Why it asks", '<span class="warn">Your Mac doesn&#39;t know who issued it</span>'), ("SHA-256", '<span class="mono">53 19 6A 82 EC E5 12 45 08 BA E8 82 74 1C 6C 53</span>')])}</div></div></section>
<section class="pane" id="passwords"><h2>Passwords stay in the Keychain</h2><div class="cols">
<div><h3>Not in files</h3><p>The connection list and its backups contain no passwords. macOS encrypts the Keychain and it stays on this Mac.</p></div>
<div><h3>Strict by default</h3><p>RDP needs Network Level Authentication and TLS 1.2 or later. Exceptions are per connection and marked in the tree.</p></div>
<div><h3>Imports aren't trusted</h3><p>Settings from a file that can run commands stay off until you've looked at them.</p></div>
<div><h3>No telemetry</h3><p>No account and no update check. Fairlead connects only to the servers you choose.</p></div></div></section>
<section class="pane" id="know"><h2>Good to know</h2><ul>
<li>Server names and usernames are stored unencrypted on your Mac.</li>
<li>The text clipboard is shared with a remote desktop when you click or type in it. You can turn that off for a connection or a folder. Text that a password manager marked as secret isn't shared.</li>
<li>A certificate that your Mac already trusts, also one from your company, is accepted without a question.</li>
<li>Fairlead isn't notarised by Apple and doesn't run in Apple's app sandbox.</li>
<li>Someone who controls your unlocked Mac account can use what you can use.</li></ul>
<p>Found a security problem? <a href="{REPO}/security">Report it privately on GitHub</a>.</p></section>'''

BODY["mremoteng"] = f'''
<section class="pane" id="steps"><div class="two"><div><h1>From mRemoteNG to your Mac</h1>
<p class="lead">mRemoteNG runs only on Windows. Fairlead is a separate Mac app that works in a similar way and reads its file.</p>
<ol><li>On Windows, find <code>confCons.xml</code>. It's usually in <code>%AppData%\\mRemoteNG</code>.</li><li>Copy it to your Mac.</li><li>In Fairlead, click the import button and open the file.</li><li>Look through the list and confirm.</li></ol>
<p class="note">If the file has a master password, Fairlead asks for it. Delete the copy afterwards: it still holds your passwords.</p></div><div>{IMPORT}</div></div></section>
<section class="pane" id="what"><h2>What comes along</h2><div style="overflow-x:auto"><table><thead><tr><th>In mRemoteNG</th><th>In Fairlead</th></tr></thead><tbody>
<tr><td>Folders and inheritance</td><td>Kept, setting by setting</td></tr><tr><td>RDP and SSH connections</td><td>Ready to use</td></tr><tr><td>Saved passwords</td><td>Moved to the macOS Keychain</td></tr>
<tr><td>Weaker security settings</td><td>Not taken over. You can allow an exception yourself</td></tr><tr><td>Commands and external tools</td><td>Off until you've checked them</td></tr><tr><td>VNC, Telnet and other kinds</td><td>Not supported</td></tr></tbody></table></div>
<p class="note" style="margin-top:16px">Fairlead isn't affiliated with mRemoteNG.</p></section>'''

BODY["download"] = f'''
<section class="pane"><div class="two"><div><h1>Get Fairlead {VERSION}</h1><p class="lead">Free, for Macs with Apple silicon and macOS 26 or later.</p>
<div class="go"><a class="btn" href="{DMG}">{DOWN}Download the .dmg</a><a class="btn calm" href="{REPO}/releases/latest">All files</a></div>
<p>Open the file and drag Fairlead to Applications.</p><p class="note">First release. Keep your old tool at hand, and tell us what doesn't work.</p></div>
<div>{rows("Fairlead", [("Version", VERSION), ("Size", "7 MB"), ("Needs", "macOS 26, M1 or later"), ("Price", "Free"), ("Licence", "MIT")])}</div></div></section>
<section class="pane" id="start"><h2>macOS blocks it the first time</h2><p>Apple hasn't checked ("notarised") this app, so macOS asks you to decide. If you trust the download:</p>
<ol><li>Open Fairlead. Close the warning without moving the app to the Trash.</li><li>Open System Settings, then Privacy &amp; Security, and scroll down to Security.</li><li>Click <strong>Open Anyway</strong> next to Fairlead.</li><li>Confirm with your password or Touch ID.</li></ol>
<p class="note">Once per version. Leave Gatekeeper, the macOS feature behind this, turned on.</p></section>
<section class="pane" id="check"><h2>Check the file</h2><p>Download <code>SHA256SUMS</code> from the same release and run this in Terminal. It must say OK.</p>
<pre>cd ~/Downloads
shasum -a 256 --ignore-missing -c SHA256SUMS</pre><p>You can also <a href="{REPO}#build-it-yourself">build it yourself</a>.</p></section>'''

BODY["help"] = f'''
<section class="pane" id="questions"><h1>Questions and answers</h1><dl class="q">{"".join(f"<dt>{html.escape(q, False)}</dt><dd>{html.escape(a, False)}</dd>" for q, a in FAQ)}</dl></section>
<section class="pane" id="limits"><h2>What it can't do yet</h2><ul>
<li>RD Gateway, Remote Credential Guard, Kerberos sign-in and server farms behind a connection broker. Fairlead refuses these rather than connecting in a weaker way.</li>
<li>Accounts that forbid NTLM, such as members of "Protected Users", can't sign in over RDP.</li>
<li>Copying files from a server to the Mac, or dropping files onto an SSH session.</li><li>VNC, SFTP, Telnet and web connections.</li></ul></section>
<section class="pane" id="report"><h2>Something doesn't work?</h2><p>Tell us what you did, what happened and which version you have. Never post passwords, real server names or your <code>confCons.xml</code>.</p>
<div class="go"><a class="btn" href="{REPO}/issues">Report a problem</a><a class="btn calm" href="{REPO}/security">Report a security problem</a></div></section>'''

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
<div class="props"><b><img src="images/icon.png" alt="" width="34" height="34">Fairlead</b><dl><dt>Version</dt><dd>{VERSION}</dd><dt>Price</dt><dd>Free</dd><dt>Licence</dt><dd>MIT</dd><dt>Needs</dt><dd>macOS 26, M1 or later</dd></dl></div></aside>
<div class="body"><header class="bar"><nav class="tabs" aria-label="Pages">{tabs}</nav>{get}</header>
<main>{BODY[page]}</main>
<footer class="foot"><p>Open source under the MIT licence.</p><p>Not affiliated with mRemoteNG, FreeRDP or Microsoft.</p><p><a href="{REPO}">GitHub</a></p></footer></div></div>'''

def structured(page, url, desc):
    if page == "help":
        return {"@context": "https://schema.org", "@type": "FAQPage", "mainEntity": [{"@type": "Question", "name": q, "acceptedAnswer": {"@type": "Answer", "text": a}} for q, a in FAQ]}
    app = {"@context": "https://schema.org", "@type": "SoftwareApplication", "name": "Fairlead", "description": PAGES[0][4], "url": SITE, "downloadUrl": DMG, "softwareVersion": VERSION,
           "datePublished": DATE, "operatingSystem": "macOS 26 or later", "processorRequirements": "Apple silicon", "applicationCategory": "UtilitiesApplication",
           "license": "https://opensource.org/license/mit", "isAccessibleForFree": True, "offers": {"@type": "Offer", "price": "0", "priceCurrency": "USD"},
           "screenshot": SITE + "images/main-dark.png", "sameAs": [REPO]}
    return app if page in ("index", "download") else {"@context": "https://schema.org", "@type": "WebPage", "name": page, "description": desc, "url": url, "isPartOf": {"@type": "WebSite", "name": "Fairlead", "url": SITE}}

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
<link rel="alternate" type="text/plain" href="llms.txt" title="Summary for AI assistants">
<meta property="og:type" content="website">
<meta property="og:site_name" content="Fairlead">
<meta property="og:title" content="{html.escape(title)}">
<meta property="og:description" content="{html.escape(desc)}">
<meta property="og:url" content="{url}">
<meta property="og:image" content="{SITE}images/main-dark.png">
<meta name="twitter:card" content="summary_large_image">
<script type="application/ld+json">{json.dumps(structured(page, url, desc))}</script>
</head>
<body>
{body}
<script>{{const t=document.querySelector('.tabs'),o=t.querySelector('.on');t.scrollLeft=o.offsetLeft-t.offsetLeft-(t.clientWidth-o.offsetWidth)/2}}</script>
</body>
</html>
''')
    urls = "".join(f"  <url><loc>{SITE}{'' if p[0] == 'index' else p[0] + '.html'}</loc><lastmod>{DATE}</lastmod></url>\n" for p in PAGES)
    (OUT / "sitemap.xml").write_text(f'<?xml version="1.0" encoding="UTF-8"?>\n<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">\n{urls}</urlset>\n')

if __name__ == "__main__":
    main()
