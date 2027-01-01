"""The guides and comparisons on the website. build-site.py turns them into pages.

Facts about Fairlead must match the README. Facts about other programs come from the
page linked next to them, checked on the day in CHECKED.
"""
SITE = "https://fairlead.wristvault.net/"
REPO = "https://github.com/Cyberkillr013/Fairlead"
LICENSE = "https://polyformproject.org/licenses/shield/1.0.0"
CHECKED = "January 2027"

NXT = '<a href="https://github.com/cremenescu/mRemoteNXT">mRemoteNXT</a>'
MOS = '<a href="https://github.com/b0tk/mRemoteMOS">mremoteMOS</a>'
MYX = '<a href="https://github.com/adramelech/MyXterm">MyXterm</a>'
ROYAL = '<a href="https://www.royalapps.com/ts/mac/features">Royal TSX</a>'
RDM = '<a href="https://devolutions.net/remote-desktop-manager/">Devolutions RDM</a>'
WINAPP = '<a href="https://learn.microsoft.com/en-us/windows-app/get-started-connect-devices-desktops-apps">Windows App</a>'
TERMIUS = '<a href="https://termius.com/pricing">Termius</a>'
REMMINA = '<a href="https://remmina.org/">Remmina</a>'

def table(name, head, lines):
    """The first cell of each line names it. Wide tables scroll by themselves."""
    top = "".join(f'<th scope="col">{h}</th>' for h in head)
    body = "\n".join("<tr>" + f'<th scope="row">{l[0]}</th>' + "".join(f"<td>{c}</td>" for c in l[1:]) + "</tr>" for l in lines)
    wide = ' class="wide"' if len(head) > 4 else ""
    return (f'<div style="overflow-x:auto" role="region" aria-label="{name}" tabindex="0"><table{wide}><thead><tr>{top}</tr></thead><tbody>\n{body}</tbody></table></div>')

def pane(id, title, inner):
    return f'<section class="pane" id="{id}"><h2>{title}</h2>\n{inner}</section>'

def ul(*items):
    return "<ul>" + "\n".join(f"<li>{i}</li>" for i in items) + "</ul>"

def ol(*items):
    return "<ol>" + "\n".join(f"<li>{i}</li>" for i in items) + "</ol>"

EARLY = ("Fairlead is an early release that Apple hasn't notarized, so macOS blocks the first start until you allow it. "
         "Test it on a lab machine first. It hasn't been tested with Windows Server, company domains or real switches yet.")

# The order is the order in menus. "parent" is the page one step up.
GUIDES = [
dict(file="server-manager-mac", tab="Server manager for Mac", parent=None, picture="folder-colors",
  title="Server Manager for Mac: RDP, SSH and VNC in One App | Fairlead",
  desc="Keep every server in one Mac app. Fairlead is a free server connection manager for RDP, SSH, VNC, SFTP and Telnet, with folders, tabs and Keychain passwords.",
  h1="A free server manager for Mac",
  lead="Fairlead is a free server connection manager for Mac. It keeps your Windows, Linux and Mac servers in one tree of folders and opens RDP, SSH, VNC, SFTP, Telnet and web sessions in tabs. Passwords stay in the macOS Keychain. Fairlead needs macOS 26 or later and Apple silicon (M1 or later).",
  body=lambda shot: pane("tasks", "What a server manager has to do, and how Fairlead does it",
    "<p>Most people who look for a server manager want the same few things: find a server quickly, sign in without typing a password, and not mix up production and the lab.</p>" +
    table("Server management tasks in Fairlead", ["Task", "In Fairlead"], [
      ("Keep all servers in one place", "A tree of folders on the left, sessions in tabs on the right. No limit on folders or connections"),
      ("Manage Windows and Linux together", "RDP and SSH side by side in one window, plus VNC, Mac screen sharing (ARD), SFTP, Telnet, HTTPS and HTTP"),
      ("Share a login across many servers", "Set the username and password once on a folder. Every connection inside takes them over"),
      ("Make one exception", "Each setting can be inherited or set on its own, one by one"),
      ("Keep passwords safe", "Only in the macOS login keychain, never in Fairlead's own files or backups"),
      ("Reach servers behind a bastion", "Connect through one or more SSH servers, for every kind of connection"),
      ("Tell production from the lab", "A color for each folder, shown in the tree, on the tab and above the session"),
      ("Open a one-off address", "Quick connect: type a name or IP address and press Return. Nothing is saved"),
      ("Survive a dropped connection", "Fairlead tries again for a minute, which you can change, and shows a countdown"),
      ("Undo a mistake", "Automatic backups of the connection list, with a preview before you restore one")]))
  + pane("folders", "Set a login once for a whole group of servers",
    "<p>Put servers that belong together in a folder and fill in the username, password, resolution or jump server there. New connections in that folder need only a name or address. "
    "If one server is different, switch off inheritance for that single setting and the rest still comes from the folder.</p>"
    "<p>Folders can sit inside folders, so a Production folder can hold one for Windows and one for Linux, each with its own login. Search finds a server by name or address, and favorites keep the ones you use most together.</p>" + shot("folder-colors"))
  + pane("windows-linux", "Windows desktops and Linux servers in the same window",
    '<p>A Windows desktop opens over RDP in one tab and a Linux shell over SSH in the next. You can split the window to see two sessions at once. Files go to a Linux server over SFTP, in both directions, and from Finder onto a Windows desktop by dropping them there.</p>'
    '<p>More about each kind: <a href="rdp-client-mac.html">RDP on a Mac</a>, <a href="ssh-connection-manager-mac.html">SSH connections and jump hosts</a>, and <a href="network-admin-mac.html">Telnet and the admin pages of network devices</a>.</p>')
  + pane("local", "No account, no cloud, no subscription",
    "<p>Your server list is a file on your Mac. Fairlead has no account, no telemetry and no sync. Once a day it asks GitHub for the number of the newest version, and you can turn that off. "
    "It is free, also at work, without a paid edition. The interface is built with SwiftUI and AppKit for Apple silicon, not with Electron and not through Rosetta.</p>"
    "<p>The list does contain server names and usernames, unencrypted. Treat it like any other inventory of your network.</p>")
  + pane("limits", "When to choose something else",
    "<p>Fairlead connects you to servers. It doesn't watch them or change them for you.</p>" + ul(
      "<strong>Monitoring, alerts or patching:</strong> use a monitoring or RMM product. Fairlead shows no CPU load, uptime or disk space.",
      f'<strong>A shared vault for a team:</strong> {RDM} has shared vaults and user roles in its paid Team edition. Fairlead is made for one person. <a href="devolutions-rdm-alternative.html">Compare the two</a>.',
      f'<strong>RD Gateway, Kerberos sign-in or a connection broker:</strong> Fairlead supports none of these. Look at {WINAPP} or {RDM}.',
      f"<strong>An Intel Mac, Windows or Linux:</strong> Fairlead runs on none of them. {MYX} is free and runs on all three systems.",
      EARLY)),
  faq=[
    ("best-server-manager", "What is the best free server manager for Mac?",
     '<p>It depends on your servers. Fairlead is a good fit if you have an Apple silicon Mac and want RDP, SSH, VNC, SFTP and Telnet in one native app with Keychain passwords. MyXterm also runs on Windows and Linux and supports RD Gateway. Devolutions RDM Solo covers the most protocols. <a href="alternatives.html">The full comparison</a> lists the differences.</p>'),
    ("dozens-of-servers", "How do I manage dozens of Windows and Linux servers from a MacBook?",
     "<p>Sort them into folders by customer, site or purpose, and put the shared username and password on the folder. In Fairlead each connection then needs only a name or address. Search finds a server as you type, and each session opens in its own tab.</p>"),
    ("save-logins", "How do I save server logins securely on a Mac?",
     "<p>Use an app that stores them in the macOS Keychain, which macOS encrypts. Fairlead saves every connection password there and never in its own files or backups. Passwords stay on that Mac and aren't synchronized to iCloud.</p>"),
    ("rdm-solo", "Is there a simpler alternative to Devolutions Remote Desktop Manager for one person?",
     "<p>Yes. Fairlead is a smaller app for one person on a Mac: folders, tabs, eight kinds of connections and Keychain passwords. Devolutions RDM Solo is also free and supports far more protocols, but is a bigger program to learn.</p>"),
    ("monitoring", "Does Fairlead monitor servers?",
     "<p>No. Fairlead opens and organizes remote sessions. It has no monitoring, alerts, patching or automatic configuration, so use it next to your monitoring tool.</p>")],
  related=["ssh-connection-manager-mac", "rdp-client-mac", "homelab-mac", "network-admin-mac", "alternatives"]),

dict(file="ssh-connection-manager-mac", tab="SSH connections", parent="server-manager-mac", picture="studio-dark",
  title="SSH Connection Manager for Mac with Tabs, SFTP, Jump Hosts",
  desc="Organize SSH servers on a Mac in folders and tabs. Fairlead adds Keychain passwords, an SFTP file browser and jump hosts for SSH, RDP, VNC and web pages.",
  h1="An SSH connection manager for Mac",
  lead="Fairlead is a free SSH connection manager for Mac with a tree of hosts, tabs, Keychain passwords, SFTP and jump servers. It uses the ssh that comes with macOS, with your own keys and settings, and opens RDP and VNC in the same window. It needs macOS 26 and Apple silicon.",
  body=lambda shot: pane("what", "What it adds to ssh in Terminal",
    "<p>Terminal and <code>~/.ssh/config</code> work well for a handful of hosts. A connection manager helps when there are many, when several share a login, or when some of them aren't SSH at all.</p>" +
    table("SSH features", ["You want to", "In Fairlead"], [
      ("Find a host", "A tree with folders, favorites and search by name or address"),
      ("Use your keys", "Works with the macOS <code>ssh</code>, your keys and <code>~/.ssh/config</code>"),
      ("Save a password", "In the macOS Keychain, on the connection or on its folder"),
      ("Copy files", "An SFTP connection: upload, download, rename and delete, including whole folders"),
      ("Go through a bastion", "Choose an SSH server under Connect through. Several in a row work too"),
      ("Know the server is real", "An unknown host key shows its fingerprint before you sign in. A changed key blocks the connection"),
      ("Connect once", "Quick connect accepts <code>host</code> or <code>user@host</code> and saves nothing"),
      ("Start something first", "An external tool can run before, after or for a connection, such as a VPN")]) + shot("studio-dark"))
  + pane("jump", "Jump hosts without typing ssh -J",
    "<p>In Terminal, <code>ssh -J bastion server</code> reaches one SSH server behind another. For a Windows desktop or a web page behind the same bastion you would also need a port forward, and a free local port for each.</p>"
    "<p>In Fairlead, a jump host is a setting. To reach a server behind a bastion:</p>" + ol(
      "Add the bastion as an SSH connection and check that it works.",
      "Add the server behind it, with the address that the bastion would use.",
      "Under Connect through, choose the bastion. Set it on a folder to use it for everything inside.",
      "Open the connection. Fairlead checks and signs in to each server separately.")
    + '<p>This works for every kind of connection: SSH, SFTP, RDP, VNC, Mac screen sharing, Telnet, HTTPS and HTTP. It is also the way to <a href="network-admin-mac.html#web">open a router\'s admin page through SSH</a>.</p>')
  + pane("sftp", "SFTP next to the shell",
    "<p>Add an SFTP connection for the same server to browse its files in a tab. Files and whole folders copy both ways, and Fairlead asks before it replaces anything. If the connection drops, it comes back to the same folder.</p>"
    "<p>Files can't be dropped onto an SSH terminal, files can't be edited in place, and links inside folders are skipped. On a slow network that loses packets, many small files copy slowly.</p>" + shot("sftp"))
  + pane("limits", "When a terminal or another client is better",
    table("SSH tools compared", ["Tool", "Choose it when"], [
      ("Terminal or iTerm2", "You only use SSH, have few hosts, or live in scripts and <code>tmux</code>. Both are full terminal programs"),
      (TERMIUS, "You want the same hosts on your phone, Windows and Linux. Sync is part of the paid Pro plan. It has no RDP or VNC in its list of protocols"),
      ('<a href="https://www.vandyke.com/products/securecrt/index.html">SecureCRT</a>', "You need serial ports, many terminal emulations or Python scripts inside the terminal. It is a paid program"),
      (MYX, "You want deeper terminal features, or the same free app on Windows and Linux"),
      ("Fairlead", "You have RDP, VNC or web pages next to SSH, want folder settings that connections inherit, and use one Apple silicon Mac")])
    + f'<p class="note" style="margin-top:16px">Checked in {CHECKED}. Fairlead has no serial ports, no Rlogin and no sync between devices. {EARLY}</p>'),
  faq=[
    ("best-ssh", "What is a good free SSH client for Mac that also does RDP, VNC and SFTP?",
     '<p>Fairlead opens SSH, RDP, VNC and SFTP in tabs of one window and is free, also at work. It needs an Apple silicon Mac with macOS 26 or later. MyXterm is another free app that covers these protocols and also runs on Windows and Linux.</p>'),
    ("jump-host", "How do I use an SSH jump host on a Mac without ssh -J?",
     "<p>In Fairlead, add the jump host as an SSH connection, then choose it under Connect through on the server behind it. Fairlead opens the route for you. You can set it on a folder, and use several jump servers in a row.</p>"),
    ("rdp-through-ssh", "Can I use a bastion for RDP, VNC or web pages, and not only for SSH?",
     "<p>Yes. In Fairlead, RDP, VNC, Mac screen sharing, SFTP, Telnet, HTTPS and HTTP connections can all go through an SSH server. You don't have to set up local port forwarding yourself.</p>"),
    ("ssh-keys", "Does Fairlead use my SSH keys and ~/.ssh/config?",
     "<p>Yes. Fairlead runs the ssh that comes with macOS, with your keys and your settings. The config file can't turn off Fairlead's check of the server's host key.</p>"),
    ("host-key", "What happens if a server's SSH key changes?",
     "<p>Fairlead blocks the connection and shows you both keys. That can mean the server was reinstalled, or that someone is in between. Nothing is sent until you have decided.</p>"),
    ("securecrt", "Is Fairlead a SecureCRT alternative for Mac?",
     "<p>Only in part. Fairlead organizes SSH and Telnet sessions with other kinds of connections, but it isn't a scriptable terminal emulator and has no serial ports. If you depend on those, stay with SecureCRT.</p>")],
  related=["server-manager-mac", "network-admin-mac", "rdp-client-mac", "termius-remmina-mac", "security"]),

dict(file="rdp-client-mac", tab="RDP on a Mac", parent="server-manager-mac", picture="windows",
  title="Free RDP Client for Mac with Tabs and Folders | Fairlead",
  desc="Fairlead is a free RDP client for Mac: Windows desktops in tabs, folders with shared logins, Keychain passwords, file drops, live resizing and SSH jump hosts.",
  h1="A free RDP client for Mac, with tabs",
  lead="Fairlead is a free RDP client and connection manager for Mac. It opens several Windows desktops in tabs, saves passwords in the macOS Keychain, resizes with the window and reconnects after a drop. SSH and VNC open in the same app. Fairlead needs macOS 26 or later and Apple silicon (M1 or later).",
  body=lambda shot: pane("windows", "Several Windows computers at once",
    "<p>Each desktop opens in its own tab, or two side by side. The remote desktop changes its size while you drag the window, and servers that can't do that get a scaled picture. "
    "There is no limit on saved connections or open tabs, and no paid edition.</p>"
    '<p>RDP is built on FreeRDP, the open source library that other remote desktop programs use too. Fairlead puts a native Mac interface around it, so you don\'t need Homebrew or the command line.</p>' + shot("windows"))
  + pane("support", "What works over RDP, and what doesn't",
    table("RDP features in Fairlead", ["Feature", "Supported?", "Notes"], [
      ("Network Level Authentication (NLA)", "Yes", "Required by default, together with TLS 1.2 or later. Tested with Windows 11 Pro"),
      ("Live resizing", "Yes", "Follows the window"),
      ("Text clipboard", "Yes", "Both ways. Can be turned off. Pictures aren't copied"),
      ("Files from Mac to Windows", "Yes", "Drop them from Finder, or copy them and press ⌘V"),
      ("Files from Windows to Mac", "No", 'Use an <a href="ssh-connection-manager-mac.html#sftp">SFTP connection</a> if the computer has an SSH server'),
      ("Sound, microphone, printers, smart cards", "Yes", "Each is off until you turn it on for a connection or folder"),
      ("Through an SSH jump host", "Yes", "One or several SSH servers"),
      ("RD Gateway", "No", "Use Windows App"),
      ("Kerberos sign-in", "No", 'Accounts that forbid NTLM, such as members of "Protected Users", can\'t sign in'),
      ("Remote Credential Guard", "No", ""),
      ("Connection broker, Remote Desktop Services farms", "No", "Use Windows App"),
      ("Azure Virtual Desktop, Windows 365", "No", "Use Windows App")])
    + '<p style="margin-top:16px">Where something isn\'t supported, Fairlead refuses the connection instead of making it in a weaker way.</p>')
  + pane("nla", "Connect from a Mac to Windows 11",
    ol("On the Windows computer, open Settings, System, Remote Desktop, and turn it on. This needs Windows 11 Pro, Enterprise or Education.",
       "In Fairlead, add an RDP connection with the computer's name or IP address.",
       "Fill in the Windows username and password. The password goes to the Keychain.",
       "Open the connection. The first time, Fairlead shows the computer's certificate fingerprint before it sends anything. Compare it if you can, then trust it.")
    + '<p>NLA stays on, so Windows checks who you are before it shows a desktop. Windows 11 lets in one person at a time: if someone is signed in at the computer itself, <a href="help.html#windows-signed-out">your session can end after 30 seconds</a>.</p>')
  + pane("reconnect", "When the connection drops",
    "<p>Your last screen stays, blurred, with the reason on top. Fairlead tries again for a minute and counts down. You can change that time, stop it, or try at once. It never repeats a wrong password over and over, because that could lock your account.</p>")
  + pane("limits", "When to choose something else",
    f'<p>{WINAPP} from Microsoft is free and the better choice for Azure Virtual Desktop, Windows 365, RD Gateway and Remote Desktop Services. <a href="windows-app-alternative.html">See how the two compare</a>. '
    f'{MYX} supports RD Gateway and more than one monitor, and {RDM} covers company setups.</p><p>{EARLY}</p>'),
  faq=[
    ("best-rdp", "What is the best free RDP client for Mac?",
     "<p>For Microsoft cloud desktops and RD Gateway, it is Microsoft's own Windows App. If you connect straight to Windows computers and also use SSH or VNC, Fairlead keeps all of them in one window, with folders and shared logins. Both are free.</p>"),
    ("rdp-keychain", "Which Mac RDP client saves passwords in the macOS Keychain?",
     "<p>Fairlead does. It stores each RDP password in your login keychain and never in its own connection files or backups. You can save a password on a folder, and the connections inside use it.</p>"),
    ("rdp-files", "How do I copy files from a Mac to a Windows desktop over RDP?",
     "<p>Drag files or folders from Finder onto an open folder or the desktop in the Fairlead tab. You can also copy them in Finder and press Command-V in the session. This goes from the Mac to Windows only, not back.</p>"),
    ("rdp-sound", "How do I get sound, a microphone, printers or smart cards over RDP on a Mac?",
     "<p>In Fairlead, turn them on in the settings of the connection or its folder. Each one is off by default, so a server gets access only to what you choose.</p>"),
    ("rdp-black", "Why is my RDP screen black on a Mac?",
     '<p>In Fairlead 0.2.0 and older, a Windows desktop could sit in a corner of a black picture until you resized the window. Version 0.2.1 fixed that, so update first. If the black picture is another Mac\'s screen, <a href="help.html#black-mac">turn Screen Sharing off and on again there</a>.</p>'),
    ("freerdp-gui", "Is there a native Mac app for FreeRDP?",
     "<p>Yes, Fairlead is one. It has FreeRDP built in and shows its sessions in a native SwiftUI and AppKit window. FreeRDP itself is a library with command-line clients. mRemoteNXT and Royal TSX also use it for RDP.</p>")],
  related=["windows-app-alternative", "server-manager-mac", "ssh-connection-manager-mac", "mremoteng", "help"]),

dict(file="network-admin-mac", tab="Network admins", parent="server-manager-mac", picture="plain-password",
  title="SSH, Telnet and Router Web Pages on a Mac | Fairlead",
  desc="For network admins on a Mac: SSH, Telnet and SFTP in tabs, and the web pages of routers and firewalls through an SSH jump host. Free, with Keychain passwords.",
  h1="Manage network devices from a Mac",
  lead="Fairlead is a free Mac app that puts SSH, Telnet, SFTP and the web pages of routers and firewalls in tabs of one window. All of them can go through an SSH jump host, without port forwarding by hand. Fairlead has no serial console. It needs macOS 26 and Apple silicon (M1 or later).",
  body=lambda shot: pane("web", "Open a router's web page through an SSH jump host",
    "<p>The admin page of a firewall is often reachable only from inside. Normally you would forward a local port with <code>ssh -L</code> and open <code>https://localhost:8443</code>, with a certificate warning each time. In Fairlead:</p>" + ol(
      "Add the jump host as an SSH connection.",
      "Add an HTTPS connection with the device's own address, such as <code>192.0.2.1</code>.",
      "Under Connect through, choose the jump host.",
      "Open it. The page loads in a tab, through the SSH server. An unknown certificate shows its fingerprint first.")
    + "<p>Fairlead remembers the certificate you trusted. If it changes later, the page is blocked. Your saved password answers the browser's sign-in box, but Fairlead doesn't fill in forms on a page.</p>"
    "<p>Behind an SSH server, a page can load only what is on the same server and port, and WebRTC is off. That keeps the page from going around the tunnel. It also means that remote consoles that need WebRTC don't work there.</p>")
  + pane("telnet", "Telnet on a modern Mac",
    "<p>macOS no longer comes with a <code>telnet</code> command. Fairlead has its own Telnet client, written in Rust, for old switches and routers that speak nothing else. It types your username and offers the saved password.</p>"
    "<p><strong>Telnet and HTTP aren't encrypted.</strong> Anyone on the way can read what you type, including passwords. Fairlead marks these connections with an open lock and asks before it sends a saved password. "
    "Going through an SSH server close to the device protects most of the way, but not the last part.</p>" + shot("plain-password"))
  + pane("protocols", "What fits which device",
    table("Network device access in Fairlead", ["You need", "Use", "Encrypted", "Through a jump host"], [
      ("A command line on newer devices", "SSH", "Yes", "Yes"),
      ("A command line on old devices", "Telnet", "No", "Yes"),
      ("The admin page of a firewall or router", "HTTPS", "Yes", "Yes"),
      ("A page without HTTPS", "HTTP", "No", "Yes"),
      ("Files on a device or server with SFTP", "SFTP", "Yes", "Yes"),
      ("A management PC with Windows", "RDP", "Yes", "Yes"),
      ("A serial console cable", "Not supported", "", "")]))
  + pane("order", "Hundreds of devices without hundreds of passwords",
    "<p>Make a folder for each site and set the username, password and jump host there. Every device inside takes them over. Give production a red folder and the lab a green one: the color shows in the tree, on the tab and as a line above the session, so you see where you are before you type.</p>" + shot("folder-colors"))
  + pane("limits", "When to choose something else",
    ul("<strong>Serial console cables:</strong> Fairlead can't open serial ports. " + MOS + ", " + MYX + ' and <a href="https://www.vandyke.com/products/securecrt/index.html">SecureCRT</a> can.',
       f"<strong>Old Cisco devices with outdated SSH:</strong> {MOS} has a setting for their old encryption and can send commands after sign-in. Its interface is in Spanish.",
       "<strong>Configuration backups or changes on many devices:</strong> use an automation tool such as Ansible.",
       "<strong>Rlogin and raw connections:</strong> not supported.",
       "<strong>Proven on real hardware:</strong> Telnet was tested against GNU inetutils and web pages against nginx, both on Linux. Real switches and firewalls haven't been tested yet, so try one that doesn't matter first.")
    + "<p>Fairlead is an early release that Apple hasn't notarized, so macOS blocks the first start until you allow it.</p>"),
  faq=[
    ("router-through-ssh", "How do I open a router's admin page through an SSH tunnel on a Mac?",
     "<p>In Fairlead, add an HTTPS connection with the router's address and choose your SSH server under Connect through. The page opens in a tab and loads through that server. You don't need ssh -L or a browser proxy.</p>"),
    ("telnet-mac", "How do I use Telnet on macOS now that the command is gone?",
     "<p>Install an app with its own Telnet client. Fairlead has one and opens Telnet sessions in tabs next to SSH. Telnet sends everything unencrypted, so use SSH where the device allows it, or go through an SSH server near the device.</p>"),
    ("serial", "Can Fairlead use a USB serial console cable?",
     "<p>No. Fairlead has no serial port support. mremoteMOS, MyXterm and SecureCRT support serial connections on a Mac.</p>"),
    ("wrong-device", "How do I avoid typing a command on the wrong device?",
     "<p>Give each folder a color, such as red for production and green for the lab. Fairlead shows it in the tree, on the tab and as a line above the open session.</p>"),
    ("self-signed", "What does Fairlead do with a self-signed certificate?",
     "<p>It shows the certificate's fingerprint and asks you before it loads the page or sends a password. Once you trust it, Fairlead remembers it, and blocks the page if the certificate changes.</p>")],
  related=["ssh-connection-manager-mac", "server-manager-mac", "security", "homelab-mac", "features"]),

dict(file="homelab-mac", tab="Homelab", parent="server-manager-mac", picture="vnc",
  title="Manage a Homelab from a Mac: RDP, SSH, VNC | Fairlead",
  desc="Keep your homelab in one free Mac app: Proxmox guests, Linux machines, a NAS and the router's web page in tabs, with Keychain passwords and no cloud account.",
  h1="Your whole homelab in one Mac window",
  lead="Fairlead is a free Mac app for a homelab. It opens Linux machines over SSH, virtual machines over RDP or VNC, NAS files over SFTP and web pages in tabs of one window. There is no account and no cloud. Fairlead needs macOS 26 or later and a Mac with M1 or later.",
  body=lambda shot: pane("map", "What to use for what",
    table("Homelab devices and connections", ["In your homelab", "Connect with", "Notes"], [
      ("Linux server or Raspberry Pi", "SSH, and SFTP for files", "With your keys from <code>~/.ssh</code>"),
      ("Windows virtual machine", "RDP", "Tested with Windows 11 Pro"),
      ("Linux desktop", "VNC, or RDP with xrdp", "VNC isn't encrypted. xrdp has no Network Level Authentication, so you must allow that for the connection"),
      ("Another Mac, such as a Mac mini", "ARD (screen sharing)", "Sign in with that Mac's account. Not encrypted"),
      ("Proxmox or ESXi web interface", "HTTPS", "You sign in on the page yourself"),
      ("NAS", "HTTPS for settings, SFTP for files", "If SFTP is turned on there"),
      ("Router, switch or access point", "HTTPS, SSH or Telnet", "Telnet and HTTP ask before sending a saved password")]) + shot("vnc"))
  + pane("proxmox", "Proxmox and other hypervisors",
    "<p>Fairlead connects to the virtual machines themselves and can show the hypervisor's web page in a tab. It doesn't talk to the Proxmox or ESXi interface for programs, so it can't list, start or stop virtual machines. Add each machine you use as a connection.</p>"
    f"<p>If you want that list in your app, {MYX} and {ROYAL} have Proxmox features. Consoles on a web page that need WebRTC don't work when the page is opened through an SSH server.</p>")
  + pane("setup", "A setup that stays tidy",
    ol("Make one folder for the homelab and set the username you use everywhere. Each connection inside takes it over.",
       "Add the machines. You can give each a name and an IP address, so it works without local DNS.",
       "Pick a folder color, so you never mix up the lab and the servers from work.",
       "For access from outside, use your VPN, or go through one SSH server at home under Connect through.",
       "Add the MAC address of machines that sleep. You can then wake them from the menu of the connection.",
       "Leave automatic backups on. They hold the connection list without passwords."))
  + pane("private", "Nothing leaves your Mac",
    '<p>Your list of machines is a local file and the passwords are in the macOS Keychain. There is no telemetry, and the daily question for a new version can be turned off. <a href="security.html">More about security</a></p>')
  + pane("limits", "When to choose something else",
    ul("<strong>From your phone or Windows PC:</strong> Fairlead runs only on Apple silicon Macs and doesn't sync.",
       "<strong>Over the internet without a VPN:</strong> Fairlead has no relay service. The machine must be reachable over your network, a VPN or an SSH server.",
       "<strong>Dashboards and uptime:</strong> Fairlead doesn't monitor anything.",
       f"<strong>An older Mac:</strong> {MYX} also has a version for Intel Macs.")
    + "<p>Fairlead is an early release that Apple hasn't notarized. macOS blocks the first start until you allow it.</p>"),
  faq=[
    ("homelab-app", "What is a good Mac app to manage a homelab?",
     "<p>Fairlead suits a mixed homelab on an Apple silicon Mac, because SSH, RDP, VNC, SFTP and web pages open in one window and it costs nothing. Choose MyXterm or Royal TSX instead if you want to start and stop Proxmox machines from the app.</p>"),
    ("proxmox-mac", "Can I manage Proxmox with Fairlead?",
     "<p>Partly. Fairlead opens the Proxmox web page in a tab and connects to the guests over SSH, RDP or VNC. It doesn't use the Proxmox API, so it can't list, start or stop machines itself.</p>"),
    ("homelab-cloud", "Does Fairlead need a cloud account?",
     "<p>No. Fairlead works without an account and never uploads your server list. Connections are saved in a local file and passwords in the macOS Keychain.</p>"),
    ("wake", "Can Fairlead wake a sleeping computer?",
     "<p>Yes. Add the computer's MAC address to its connection, then choose Wake from the connection's menu. This sends a Wake-on-LAN packet, which works on the local network if the computer allows it.</p>"),
    ("away", "Can I reach my homelab when I'm away from home?",
     "<p>Yes, if your Mac can reach it. Use a VPN, or one SSH server at home that Fairlead connects through. Fairlead has no relay service like TeamViewer or AnyDesk.</p>")],
  related=["server-manager-mac", "ssh-connection-manager-mac", "rdp-client-mac", "network-admin-mac", "download"]),

dict(file="alternatives", tab="Compare alternatives", parent=None, picture="main-dark",
  title="Remote Connection Managers for Mac Compared (2027) | Fairlead",
  desc="An honest comparison of mRemoteNG alternatives and server managers for Mac: Fairlead, MyXterm, mRemoteNXT, Royal TSX, Devolutions RDM, Windows App and Termius.",
  h1="Remote connection managers for Mac, compared",
  lead="Fairlead is a free connection manager for Apple silicon Macs with RDP, SSH, VNC, SFTP and mRemoteNG import. It isn't the right choice for everyone. MyXterm runs on more systems, mRemoteNXT keeps using the mRemoteNG file, Devolutions RDM suits teams, and Windows App suits Microsoft cloud desktops. Fairlead's own maker wrote this page.",
  body=lambda shot: pane("table", "The comparison",
    table("Connection managers for Mac", ["Program", "Cost and license", "Runs on a Mac as", "Protocols", "Jump hosts", "Passwords", "Shared team vault", "Best for"], [
      ("Fairlead", f'Free, also at work. Public source code under <a href="{LICENSE}">PolyForm Shield</a>, which isn\'t open source in the strict sense', "Native app, macOS 26, Apple silicon only. Not notarized", "RDP, SSH, SFTP, VNC, ARD, Telnet, HTTPS, HTTP", "SSH, for every kind", "macOS Keychain", "No", "One person with Windows, Linux and network devices"),
      (MYX, "Free, open source (Apache 2.0)", "App for Apple silicon and Intel, also Windows and Linux. Notarized", "SSH, SFTP, FTP, S3, RDP, VNC, Telnet, serial", "SSH, and RD Gateway for RDP", "System keychain", "No", "SSH work on several systems, RD Gateway, Proxmox"),
      (NXT, "Free, open source (GPL), beta", "Native app, macOS 26, Apple silicon. Notarized", "SSH, RDP, VNC, Telnet, SFTP, HTTP, HTTPS", "SSH through SSH, and RD Gateway settings", "In confCons.xml, encrypted, or 1Password", "No", "One mRemoteNG file on Windows and Mac"),
      (MOS, "Free, open source (Apache 2.0)", "App for Intel, runs through Rosetta. macOS 14. Not notarized", "SSH, Telnet, Rlogin, serial, web. RDP and VNC through other programs", "See its documentation", "In confCons.xml, encrypted", "No", "Old Cisco devices and serial consoles, in Spanish"),
      (ROYAL, "Free edition: 2 open connections, 1 open document. Paid editions. Proprietary", "Native app", "RDP, SSH, Telnet, VNC, ARD, FTP, SFTP, S3, web, TeamViewer, hypervisors", "SSH (Secure Gateway) and RD Gateway", "In an encrypted document, or 1Password, LastPass, KeePass", "Shared documents", "Professionals who want one polished tool for many systems"),
      (RDM, "Solo edition free, also at work. Team edition paid. Proprietary", "App for macOS, also Windows, Linux, iOS, Android", "More than 150, says the maker", "Devolutions Gateway and others", "In its own encrypted vault", "Yes, in the Team edition", "Companies, teams and audits"),
      (WINAPP, "Free, proprietary", "Native app from Microsoft", "RDP, Azure Virtual Desktop, Windows 365, Remote Desktop Services", "RD Gateway, no SSH", "Saved by the app", "No", "Microsoft cloud desktops and company Windows computers"),
      (TERMIUS, "Free Starter plan, paid plans with sync and team vaults. Proprietary", "App for macOS, Windows, Linux, iOS, Android", "SSH, SFTP, Telnet, Mosh, serial, depending on the plan", "SSH", "Local vault, or cloud vault in paid plans", "Yes, in the Team plan", "SSH on a computer and a phone"),
      (REMMINA, "Free, open source (GPL)", "Made for Linux. No Mac download on its website", "RDP, VNC, SSH, SPICE, X2Go, web", "SSH", "Linux keyring", "No", "Linux desktops"),
      ('<a href="https://mremoteng.org/">mRemoteNG</a>', "Free, open source (GPL)", "Doesn't run on a Mac. Windows only", "RDP, VNC, SSH, Telnet, HTTP, HTTPS and more", "SSH and RD Gateway", "In confCons.xml, encrypted", "No", "Windows computers")])
    + f'<p class="note" style="margin-top:16px">From the makers\' own pages, linked in the table, checked in {CHECKED}. Features, editions and prices change. Something wrong? <a href="{REPO}/issues">Tell us</a>.</p>')
  + pane("pick", "Which one to pick",
    ul('<strong>You come from mRemoteNG and stay on the Mac:</strong> Fairlead <a href="mremoteng.html">imports confCons.xml</a> and moves the passwords to the Keychain.',
       f"<strong>You switch between Windows and Mac:</strong> {NXT} opens and saves the mRemoteNG file itself, so both computers can use it. {MYX} runs on both.",
       f'<strong>You share servers with a team:</strong> {RDM} or {ROYAL}. See <a href="devolutions-rdm-alternative.html">Fairlead and Devolutions RDM</a> and <a href="royal-tsx-alternative.html">Fairlead and Royal TSX</a>.',
       '<strong>You use Azure Virtual Desktop, Windows 365 or RD Gateway:</strong> Windows App. See <a href="windows-app-alternative.html">what each can do</a>.',
       '<strong>You only need SSH, also on a phone:</strong> Termius. See <a href="termius-remmina-mac.html">Termius and Remmina on a Mac</a>.',
       "<strong>You have an Intel Mac:</strong> not Fairlead and not mRemoteNXT. MyXterm has an Intel version."))
  + pane("nxt", "Fairlead or mRemoteNXT?",
    "<p>Both are free, native, and need macOS 26 and Apple silicon. They treat the mRemoteNG file differently. mRemoteNXT keeps working in <code>confCons.xml</code>, so Windows and Mac can share it, and it is notarized by Apple. "
    "Fairlead reads the file once and then keeps its own list, with the passwords in the macOS Keychain instead of a file.</p>"
    "<p>mRemoteNXT supports RD Gateway settings and 1Password. In Fairlead, every kind of connection can go through SSH servers, and Mac screen sharing has its own kind. mRemoteNXT is open source under the GPL. Fairlead's code is public, but its license forbids competing products.</p>")
  + pane("mos", "Fairlead or mremoteMOS?",
    "<p>mremoteMOS supports serial ports, Rlogin and the old encryption of Cisco devices, and saves files that mRemoteNG on Windows can open. For RDP it needs FreeRDP from Homebrew or hands over to Windows App, and VNC opens in the Mac's Screen Sharing. Its interface is in Spanish and it is built for Intel.</p>"
    "<p>Fairlead shows RDP and VNC in its own tabs, runs natively on Apple silicon and is in English. It has no serial ports.</p>"),
  faq=[
    ("best-2027", "What are the best free remote connection managers for Mac in 2027?",
     "<p>Look at Fairlead, MyXterm and mRemoteNXT for RDP, SSH and VNC in one free app, at Devolutions RDM Solo for the most protocols, and at Windows App for Microsoft desktops. The best one depends on your Mac, your servers and whether you work alone.</p>"),
    ("official-mremoteng", "Is there an official mRemoteNG for Mac?",
     "<p>No. mRemoteNG runs only on Windows. Fairlead, mRemoteNXT, mremoteMOS and MyXterm are separate projects that can read its confCons.xml on a Mac. None of them is made by the mRemoteNG team.</p>"),
    ("native", "Which remote connection managers for Mac are native and not built with Electron?",
     "<p>Fairlead uses SwiftUI and AppKit. mRemoteNXT and mremoteMOS are also written in Swift. Of these, Fairlead and mRemoteNXT run natively on Apple silicon, while mremoteMOS 1.0.0 is built for Intel and runs through Rosetta.</p>"),
    ("jump-desktop", "Is Fairlead an alternative to Jump Desktop?",
     "<p>Only inside your own network or VPN. Jump Desktop is a service for reaching computers from anywhere. Fairlead has no relay service and connects straight to servers that your Mac can reach, or through your own SSH servers.</p>"),
    ("open-source-pick", "Which of these are open source?",
     "<p>MyXterm, mRemoteNXT, mremoteMOS, Remmina and mRemoteNG are open source. Fairlead's source code is public under the PolyForm Shield license, which isn't an open source license in the strict sense. The others are proprietary.</p>")],
  related=["royal-tsx-alternative", "devolutions-rdm-alternative", "windows-app-alternative", "termius-remmina-mac", "mremoteng"]),

dict(file="royal-tsx-alternative", tab="Royal TSX", parent="alternatives", picture="main-dark",
  title="Free Royal TSX Alternative for Mac: How Fairlead Compares",
  desc="Royal TSX's free edition allows two open connections. Fairlead is a free alternative for Mac without that limit. See what each does better, and who should stay.",
  h1="A free Royal TSX alternative for Mac",
  lead="Fairlead is a free alternative to Royal TSX for one person on an Apple silicon Mac. It has no limit on open connections, while the free edition of Royal TSX allows two at a time. Royal TSX offers more protocols, team sharing and mobile apps. Fairlead needs macOS 26 or later.",
  body=lambda shot: pane("table", "Side by side",
    table("Fairlead and Royal TSX", ["", "Fairlead", "Royal TSX"], [
      ("Cost", "Free, also at work", "Free edition, or a paid license from €65 for Windows and macOS"),
      ("Limits when free", "None on folders, connections or open sessions", "2 open connections, 1 open document, one user. Stored items aren't limited"),
      ("Source code", "Public, PolyForm Shield license", "Proprietary"),
      ("RDP", "Yes, with FreeRDP. No RD Gateway", "Yes, with FreeRDP and RD Gateway support"),
      ("SSH and Telnet", "Yes", "Yes, based on iTerm2"),
      ("VNC and Apple Remote Desktop", "Yes", "Yes"),
      ("Files", "SFTP", "FTP, SFTP, SCP and S3"),
      ("Hypervisors, PowerShell, Windows services", "No", "Yes"),
      ("Jump hosts", "SSH servers, for every kind of connection", "Secure Gateway over SSH, for many kinds"),
      ("Passwords", "macOS Keychain", "Encrypted document, 1Password, LastPass or KeePass"),
      ("Sharing with a team", "No", "Yes, shared documents"),
      ("Other systems", "None", "Windows, iOS and Android"),
      ("mRemoteNG import", "Yes, with saved passwords", 'Yes, <a href="https://www.royalapps.com/blog/royal-tsx-3-2-release">since version 3.2</a>')])
    + f'<p class="note" style="margin-top:16px">Royal TSX facts are from its <a href="https://www.royalapps.com/ts/mac/features">feature</a> and <a href="https://www.royalapps.com/ts/mac/buy">price</a> pages, checked in {CHECKED}. Prices are without tax and can differ by country.</p>')
  + pane("switch", "When Fairlead is the better fit",
    "<p>The two-connection limit matters as soon as you compare two servers and need a third. If that is the only reason you would pay, try Fairlead first.</p>" + ul(
      "You work alone, on one Apple silicon Mac.",
      "RDP, SSH, VNC, SFTP, Telnet and web pages cover what you do.",
      "You want passwords in the macOS Keychain and not in a document.",
      "You want to read the source code of a tool that holds your logins.",
      "You want folders that hand down a username, a password or a jump server, one setting at a time. Royal TSX also passes credentials down from folders."))
  + pane("stay", "When to stay with Royal TSX",
    "<p>Royal TSX has been around for many years and does much more. Stay with it if one of these is true:</p>" + ul(
      "You share connections with colleagues, or keep documents on a network drive.",
      "You need RD Gateway, hypervisor management, command tasks or AppleScript.",
      "You use the same documents on Windows, an iPhone or an Android phone.",
      "You want a company behind the product, with paid support.",
      "You need a finished product today. " + EARLY))
  + pane("move", "How to move your connections",
    '<p>Fairlead can\'t open Royal TSX documents. Its import reads <a href="mremoteng.html">mRemoteNG\'s confCons.xml</a> only. If your list started in mRemoteNG and you still have that file, import it. Otherwise add your servers by hand: make a folder, set the login there, and each connection needs only a name or address.</p>'
    "<p>You can keep both apps installed and move one folder at a time.</p>" + shot("main-dark")),
  faq=[
    ("royal-free-limit", "What are the limits of the free Royal TSX edition?",
     f"<p>Its website lists two open connections, one open document and a single user. Stored items are unlimited, and there is no time limit. This was checked in {CHECKED}.</p>"),
    ("royal-free-alternative", "Is there a free Royal TSX alternative without a connection limit?",
     "<p>Yes. Fairlead is free, also at work, and doesn't limit open or saved connections. It needs an Apple silicon Mac with macOS 26 or later. MyXterm and mRemoteNXT are other free choices.</p>"),
    ("royal-import", "Can Fairlead import a Royal TSX document?",
     "<p>No. Fairlead imports mRemoteNG's confCons.xml files only. Connections from Royal TSX have to be added again.</p>"),
    ("royal-team", "Is Fairlead good for a team that uses Royal TSX?",
     "<p>No. Fairlead is made for one person and has no shared documents or team vault. Teams should stay with Royal TSX or look at Devolutions RDM.</p>")],
  related=["alternatives", "devolutions-rdm-alternative", "rdp-client-mac", "server-manager-mac", "download"]),

dict(file="devolutions-rdm-alternative", tab="Devolutions RDM", parent="alternatives", picture="main-light",
  title="Devolutions RDM Alternative for Mac, for One Person | Fairlead",
  desc="Fairlead is a small, free alternative to Devolutions Remote Desktop Manager for one Mac user. See when RDM is the better choice: teams, vaults and RD Gateway.",
  h1="A lighter alternative to Devolutions RDM on a Mac",
  lead="Fairlead is a small, free alternative to Devolutions Remote Desktop Manager for one person on an Apple silicon Mac. It covers RDP, SSH, VNC, SFTP, Telnet and web pages, with passwords in the macOS Keychain. Devolutions RDM is the better choice for teams, shared vaults, RD Gateway or rare protocols.",
  body=lambda shot: pane("table", "Side by side",
    table("Fairlead and Devolutions RDM", ["", "Fairlead", "Devolutions RDM"], [
      ("Cost", "Free, also at work", "Solo edition free, also for commercial use. Team edition paid"),
      ("Made for", "One person", "One person (Solo) or a company (Team)"),
      ("Runs on", "Macs with Apple silicon and macOS 26 or later", "macOS, Windows, Linux, iOS and Android"),
      ("Protocols", "Eight: RDP, SSH, SFTP, VNC, ARD, Telnet, HTTPS, HTTP", "More than 150, says the maker"),
      ("Passwords", "macOS Keychain", "Encrypted vault, with a password generator"),
      ("Logins from the folder", "Yes, and most other settings too", "Yes, password inheritance"),
      ("Shared vaults, roles, audit trail", "No", "Yes, in the Team edition"),
      ("Cloud consoles and VPN management", "No. An external tool can start a VPN", "Yes"),
      ("Import", "mRemoteNG", "Many programs, CSV and Active Directory"),
      ("Source code", "Public, PolyForm Shield license", "Proprietary")])
    + f'<p class="note" style="margin-top:16px">Devolutions facts are from its <a href="https://devolutions.net/remote-desktop-manager/">product page</a> and its <a href="https://devolutions.net/remote-desktop-manager/compare/">list of editions</a>, checked in {CHECKED}.</p>')
  + pane("honest", "Price isn't the difference",
    "<p>Devolutions RDM Solo is free too, also at work. So the question isn't what it costs, but how much program you want. RDM is a platform for credentials, remote access and company rules, with matching menus and settings. Fairlead is one window with a tree and tabs.</p>"
    "<p>That makes Fairlead quicker to learn, and it makes RDM more capable. If you have ever needed a protocol that isn't in Fairlead's list, RDM probably has it.</p>" + shot("main-light"))
  + pane("fits", "When Fairlead fits better",
    ul("You work alone and want to be connected five minutes after installing.",
       "You'd rather have the macOS Keychain look after passwords than another vault with its own password.",
       "You want an app with no account, no workspace to set up and no connection to a cloud.",
       "You want to reach RDP, VNC and web pages through your own SSH jump hosts, without a gateway product.",
       "You come from mRemoteNG and want the same tree, inheritance and tabs."))
  + pane("stay", "When Devolutions RDM is better",
    ul("<strong>Teams:</strong> shared vaults, roles, and a record of who connected where.",
       "<strong>Company Windows networks:</strong> Fairlead supports no RD Gateway, Kerberos sign-in, Remote Credential Guard or connection broker.",
       "<strong>Several devices:</strong> RDM has apps for five systems. Fairlead has one.",
       "<strong>Large lists from elsewhere:</strong> RDM imports from CSV files, Active Directory and many other programs.",
       "<strong>Production use today:</strong> " + EARLY))
  + pane("move", "Trying it next to RDM",
    "<p>Fairlead can't read RDM's data. Start with one folder of servers you use every day: set the login on the folder, add the names or addresses, and choose a jump host if you need one. Nothing in RDM changes, so you can go back at any time.</p>"),
  faq=[
    ("rdm-free", "Is Devolutions Remote Desktop Manager free?",
     f"<p>Its Solo edition is, including for commercial use, says Devolutions. Shared vaults, roles and audit trails are in the paid Team edition. This was checked in {CHECKED}.</p>"),
    ("rdm-vs-fairlead", "What does Fairlead do better than Devolutions RDM?",
     "<p>It is smaller. Fairlead has one window, no account and no vault to set up, and it stores passwords in the macOS Keychain. It was made for the Mac only. Devolutions RDM does far more, also on other systems.</p>"),
    ("rdm-vault", "Can a team share one vault of connections in Fairlead?",
     "<p>No. Fairlead keeps connections in a local file and passwords in one person's Keychain. For a shared vault, use the Team edition of Devolutions RDM or shared documents in Royal TSX.</p>"),
    ("rdm-import", "Can Fairlead import from Devolutions RDM?",
     "<p>No. Fairlead imports only mRemoteNG's confCons.xml. Other connections have to be added by hand.</p>")],
  related=["alternatives", "royal-tsx-alternative", "server-manager-mac", "security", "download"]),

dict(file="windows-app-alternative", tab="Windows App", parent="alternatives", picture="windows",
  title="Windows App (Microsoft Remote Desktop) Alternative for Mac",
  desc="Windows App replaced Microsoft Remote Desktop on the Mac. Fairlead is a free alternative that adds SSH, VNC, SFTP and folders. See where Windows App still wins.",
  h1="A Windows App alternative that also does SSH",
  lead="Fairlead is a free alternative to Microsoft's Windows App, formerly Microsoft Remote Desktop, for people who also need SSH, VNC, SFTP or Telnet on a Mac. Windows App stays the better choice for Azure Virtual Desktop, Windows 365, Remote Desktop Services and RD Gateway. Fairlead needs macOS 26 and Apple silicon.",
  body=lambda shot: pane("table", "Side by side",
    table("Fairlead and Windows App", ["", "Fairlead", "Windows App"], [
      ("Cost", "Free", "Free"),
      ("Made by", "An independent developer, with public source code", "Microsoft, proprietary"),
      ("Remote PCs over RDP", "Yes", "Yes"),
      ("Azure Virtual Desktop, Windows 365, Dev Box", "No", "Yes"),
      ("Remote Desktop Services and RD Gateway", "No", "Yes"),
      ("SSH, SFTP, VNC, Telnet", "Yes", "No"),
      ("Another Mac's screen", "Yes, over ARD", "No"),
      ("Web pages of routers and firewalls", "Yes, also through SSH", "No"),
      ("Through an SSH jump host", "Yes", "No"),
      ("Folders that pass on settings", "Yes", "Not mentioned on the pages below"),
      ("Camera in the session", "No", "Yes"),
      ("Mac folders as drives in Windows", "No. Drop files from Finder instead", "Yes"),
      ("Sound, microphone, printers, smart cards", "Yes, off until you turn them on", "Yes"),
      ("Import from mRemoteNG", "Yes", "Not mentioned on the pages below"),
      ("Oldest macOS", "macOS 26, Apple silicon only", "macOS 12 or 14, depending on the service")])
    + f'<p class="note" style="margin-top:16px">Windows App facts are from Microsoft\'s <a href="https://learn.microsoft.com/en-us/windows-app/get-started-connect-devices-desktops-apps">start page</a>, <a href="https://learn.microsoft.com/en-us/windows-app/compare-platforms-features">feature list</a> and <a href="https://learn.microsoft.com/en-us/windows-app/whats-new">release notes</a>, checked in {CHECKED}.</p>')
  + pane("fits", "When Fairlead fits better",
    "<p>Windows App does one thing: Windows desktops. If your day also has Linux servers, a NAS, switches or another Mac, you end up with a second and a third program. Fairlead keeps them together.</p>" + ul(
      "You move between RDP and SSH all day and want both in tabs, or side by side.",
      "You have many computers with the same login and want to set it once, on a folder.",
      "Your Windows computers are behind an SSH server, not an RD Gateway.",
      "You want production and lab in different colors.",
      "You want to drop a file from Finder onto the Windows desktop.") + shot("windows"))
  + pane("stay", "When to stay with Windows App",
    ul("Your company uses Azure Virtual Desktop, Windows 365 or published apps.",
       "You connect through an RD Gateway or to a farm with a connection broker.",
       "You sign in with Kerberos, or your account is in \"Protected Users\".",
       "You need your camera, or your Mac's folders as drives in Windows.",
       "You want the official client, with support from Microsoft.",
       EARLY)
    + "<p>Many people will want both. They don't get in each other's way.</p>")
  + pane("move", "Move your PCs to Fairlead",
    ol("In Fairlead, make a folder for your Windows computers.",
       "Set the username and password on the folder, if the computers share them.",
       "Add an RDP connection for each PC, with its name or IP address.",
       "Open one and compare the certificate fingerprint before you trust it.")
    + '<p>Fairlead requires Network Level Authentication by default, and was tested with Windows 11 Pro. <a href="rdp-client-mac.html#support">See every RDP feature</a>.</p>'),
  faq=[
    ("mrd-name", "What happened to Microsoft Remote Desktop for Mac?",
     "<p>Microsoft renamed it Windows App. It still connects to remote PCs, and also to Azure Virtual Desktop, Windows 365 and Remote Desktop Services. It is free.</p>"),
    ("winapp-ssh", "Can Windows App connect over SSH or VNC?",
     "<p>No. Windows App is for Windows desktops and apps over RDP. Fairlead opens RDP, SSH, VNC, SFTP and Telnet in the same window.</p>"),
    ("rd-gateway", "Does Fairlead support RD Gateway?",
     "<p>No. Fairlead has no RD Gateway, connection broker, Kerberos sign-in or Remote Credential Guard. Use Windows App, or reach the computer through an SSH server.</p>"),
    ("drives", "Can I use my Mac's folders inside Windows with Fairlead?",
     "<p>Not as a drive. You can drop files and folders from Finder onto the remote desktop, or copy them and press Command-V. Files go from the Mac to Windows only.</p>")],
  related=["rdp-client-mac", "alternatives", "server-manager-mac", "help", "download"]),

dict(file="termius-remmina-mac", tab="Termius and Remmina", parent="alternatives", picture="sftp",
  title="Termius and Remmina Alternatives for Mac with RDP and VNC",
  desc="Termius has no RDP or VNC, and Remmina is made for Linux. Fairlead is a free Mac app with SSH, SFTP, RDP and VNC in tabs. See which of the three fits you.",
  h1="Termius and Remmina alternatives for Mac",
  lead="Fairlead is a free Mac app that opens SSH, SFTP, RDP and VNC in tabs. Termius is an SSH client without RDP or VNC that syncs across devices in paid plans. Remmina covers similar protocols but is made for Linux. Fairlead needs macOS 26 or later and Apple silicon (M1 or later).",
  body=lambda shot: pane("table", "The three side by side",
    table("Fairlead, Termius and Remmina", ["", "Fairlead", "Termius", "Remmina"], [
      ("Runs on", "macOS, Apple silicon only", "macOS, Windows, Linux, iOS, Android", "Linux. No Mac download on its website"),
      ("Cost", "Free, also at work", "Free Starter plan, paid Pro and Team plans", "Free"),
      ("License", "Public source code, PolyForm Shield", "Proprietary", "Open source, GPL"),
      ("SSH and SFTP", "Yes", "Yes", "Yes"),
      ("RDP", "Yes", "Not in its list", "Yes"),
      ("VNC", "Yes", "Not in its list", "Yes"),
      ("Telnet", "Yes", "Yes, depending on the plan", "Not in its main list"),
      ("Sync between devices", "No", "Yes, from the Pro plan", "No"),
      ("Shared team vault", "No", "Yes, from the Team plan", "No"),
      ("Passwords", "macOS Keychain", "Its own vault, local or in the cloud", "Linux keyring")])
    + f'<p class="note" style="margin-top:16px">From the <a href="https://termius.com/pricing">Termius plans</a>, <a href="https://remmina.org/">Remmina\'s website</a> and its <a href="https://remmina.org/how-to-install-remmina/">installation page</a>, checked in {CHECKED}.</p>')
  + pane("termius", "Coming from Termius",
    "<p>Termius is a polished SSH client. What it doesn't do is show a desktop: for a Windows server or a Linux desktop you need a second program. Fairlead has both kinds in one tree, and a Windows desktop can go through the same SSH server as your shells.</p>"
    "<p>You give something up. Fairlead has no phone app, no sync, no snippets, no Mosh and no command suggestions. Hosts can't be imported from Termius, so you add them again.</p>"
    "<p><strong>Stay with Termius</strong> if you work from a phone or tablet, on several systems, or share hosts with a team. <strong>Try Fairlead</strong> if you work on one Mac, need RDP or VNC too, and would like passwords in the Keychain and not in a vendor's vault.</p>" + shot("sftp"))
  + pane("remmina", "Looking for Remmina on a Mac",
    "<p>Remmina is a well-known remote desktop client for Linux, built with GTK. Its website has instructions for Linux distributions, Flatpak and Snap, but no Mac app.</p>"
    "<p>Fairlead feels familiar in some ways. Both use FreeRDP for RDP, and both keep RDP, VNC and SSH in one window with tabs. On the Mac, Fairlead has native menus and windows, the Keychain instead of the Linux keyring, and files that you drop from Finder.</p>"
    "<p>Fairlead can't open Remmina's connection files. It also lacks SPICE and X2Go. If you need those, or an app for Linux too, keep Remmina there. "
    f"{MYX} says that it can import from Remmina and runs on both systems.</p>")
  + pane("start", "Set up your hosts in Fairlead",
    ol("Make a folder for each group of hosts and set the username there.",
       "Add SSH connections. Your keys and <code>~/.ssh/config</code> work as in Terminal.",
       "Add RDP and VNC connections to the same folders.",
       "If the hosts are behind a bastion, set it once on the folder, under Connect through."))
  + pane("limits", "Good to know before you switch",
    f'<p>{EARLY} VNC isn\'t encrypted, and Fairlead marks it with an open lock. Send it <a href="ssh-connection-manager-mac.html#jump">through an SSH server</a> to protect most of the way.</p>'),
  faq=[
    ("remmina-mac", "Is Remmina available for Mac?",
     "<p>Not as a Mac app from the project. Remmina's website offers it for Linux distributions, Flatpak and Snap. On a Mac, Fairlead, MyXterm and Royal TSX cover RDP, VNC and SSH in one window.</p>"),
    ("termius-rdp", "Does Termius support RDP or VNC?",
     f"<p>Its list of protocols names SSH, SFTP, Telnet, Mosh and serial, but not RDP or VNC. This was checked in {CHECKED}. Fairlead opens SSH, RDP and VNC in the same window.</p>"),
    ("termius-free", "Is there a free Termius alternative for Mac without a subscription?",
     "<p>Yes. Fairlead is free, also at work, and has no paid edition. It has SSH, SFTP, folders and jump hosts, plus RDP and VNC, but no sync and no phone app. Termius also has a free plan for SSH and SFTP.</p>"),
    ("sync", "Can Fairlead sync servers between two Macs?",
     "<p>No. Fairlead has no sync, and passwords stay in the Keychain of one Mac. If you need the same hosts on several devices, Termius is a better fit.</p>")],
  related=["ssh-connection-manager-mac", "alternatives", "rdp-client-mac", "homelab-mac", "download"]),
]
