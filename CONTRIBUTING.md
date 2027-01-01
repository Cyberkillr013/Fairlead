# Contributing

Thank you for helping. Small, focused pull requests are easiest to review. For a larger change,
please open an issue first.

1. Set up the tools listed under "Build it yourself" in the README.
2. Make your change, with a test if it changes behaviour.
3. Run `./Scripts/test.sh`. The Keychain test writes one fake entry and removes it again. To leave
   it out, set `FAIRLEAD_SKIP_KEYCHAIN_TEST=1`.
4. Run `./Scripts/check-public.sh`. It looks for secrets and personal paths in the files and in the
   whole history.

## Rules

- No real server names, addresses, passwords, keys or `confCons.xml` files, not even in old commits.
  Use names ending in `.example`, `127.0.0.1`, the addresses from RFC 5737 (such as `192.0.2.1`) and
  passwords that contain the word `fake`.
- No code from mRemoteNG or other GPL projects.
- No telemetry. The update check stays the only time that Fairlead contacts a server the user didn't choose.
- Nothing may lower a connection's security without the user seeing it.
- A new dependency needs a good reason and a licence that `Scripts/licenses.sh` accepts.

By contributing you agree that your work is published under Fairlead's licence,
[PolyForm Shield 1.0.0](LICENSE).

Report security problems privately, see [SECURITY.md](SECURITY.md).
