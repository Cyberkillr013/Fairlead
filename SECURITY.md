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
- Memory errors in Fairlead's RDP code, or a way a server can misuse FreeRDP through it
- A release that differs from its published SHA-256 sum

Report problems in FreeRDP, OpenSSL, SwiftTerm or macOS's `ssh` to those projects. Do tell us if
Fairlead ships an affected version.

## Known trade-offs

These are decisions or limits we know about, not new findings:

- Releases are signed ad hoc and not notarised. The SHA-256 sums show that a download is complete
  and unchanged compared with the Releases page, not who made it.
- Fairlead doesn't run in Apple's app sandbox: it starts `ssh` and the external tools you set up.
- The connection list, trusted servers and backups aren't encrypted. They contain server names and
  usernames, but no passwords.
- Passwords are in the login keychain. The newer data protection keychain needs an Apple developer
  account. Anyone who controls your unlocked Mac account can get at what you can.
- RDP signs in with NTLM, because Kerberos isn't built in.
- You can lower the security of a single connection for old servers. The tree marks it.
- While a session is open, parts of a password can be in the app's memory. Fairlead wipes the
  copies it knows about.
