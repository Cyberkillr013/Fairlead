# Security

## Report a problem

Please don't open a public issue. On this repository's page, open the **Security** tab and choose
**Report a vulnerability**. Only the maintainers can see such a report.

Tell us the version, what happens, and how to repeat it with made-up data. Leave out passwords,
real server names, private keys and `confCons.xml` files.

Fairlead is made by volunteers in their spare time, so we can't promise a response time. Only the
newest release gets fixes.

## What counts

- A password that ends up anywhere other than the Keychain or the server it's meant for
- A connection that goes ahead although the server's certificate or key is unknown or has changed
- A security setting that is weaker than the app shows
- An imported file, a backup or a server that makes Fairlead run a command you didn't approve
- A connection without encryption that Fairlead doesn't mark as such, or a plain-text password sent
  without asking
- A tunnelled connection that reaches its server any other way than through the SSH servers it's set to
- A server that writes files on the Mac outside the folder chosen for a download
- Memory errors in Fairlead's RDP code, or a way a server can misuse FreeRDP through it
- A release that differs from its published SHA-256 sum

Report problems in FreeRDP, OpenSSL, SwiftTerm or macOS's `ssh` to those projects. Do tell us if
Fairlead ships an affected version.

## Fixed problems

- **0.2.2, web tabs, in 0.2.0 and 0.2.1:** after you chose to go on to an unencrypted page in the tab of
  an HTTPS connection, that page could get the saved password, also the default sign-in's, without the
  question that belongs before it. To misuse it, someone had to be able to read or change the network traffic.
- **0.2.2, web tabs, in 0.2.0 and 0.2.1:** a hostile page opened through an SSH server could connect
  directly to other computers with WebRTC, and so show your public address or send data past the tunnel.
  It couldn't get at saved passwords.

## Known trade-offs

These are decisions or limits we know about, not new findings:

- Releases are signed ad hoc and not notarised. The SHA-256 sums show that a download is complete
  and unchanged compared with the Releases page, not who made it.
- Fairlead doesn't run in Apple's app sandbox: it starts `ssh` and the external tools you set up.
- The connection list, trusted servers and backups aren't encrypted. They contain server names and
  usernames, but no passwords.
- Passwords are in the login keychain. The newer data protection keychain needs an Apple developer
  account. Anyone who controls your unlocked Mac account can get at what you can.
- VNC, ARD, Telnet and HTTP aren't encrypted, and their servers don't prove who they are. VNC passwords
  are only protected by an old method that someone who listens can break. The app says so in the tree
  and in the session.
- While a web page is open through SSH, a proxy listens on 127.0.0.1. It wants a password that only
  exists in memory and leads to that one server. WebRTC is turned off there with a switch that WebKit
  has but doesn't document. If a macOS version lacks it, such pages open in Lockdown Mode instead.
- Once a day, unless you turn it off, Fairlead asks `api.github.com` for the number of the newest version.
  It takes nothing but that number from the answer, and the buttons lead to fixed addresses. It downloads
  and installs nothing. GitHub sees your IP address.
- RDP signs in with NTLM, because Kerberos isn't built in.
- You can lower the security of a single connection for old servers. The tree marks it.
- While a session is open, parts of a password can be in the app's memory. Fairlead wipes the
  copies it knows about.
