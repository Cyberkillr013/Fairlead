# Third-party software

Fairlead's own code is under the PolyForm Shield licence (see `LICENSE`). Versions up to 0.2.2 were
published under the MIT licence and stay under it. The app also contains the software below, which keeps
its own licences: Fairlead's licence doesn't limit what you may do with it. Everything is linked
statically and used without changes to its source code.

| Software | Version | Licence | Source |
| --- | --- | --- | --- |
| FreeRDP and WinPR | see `Scripts/build-rdp.sh` | Apache-2.0, a few files with their own notices | https://github.com/FreeRDP/FreeRDP |
| OpenSSL | see `Scripts/build-rdp.sh` | Apache-2.0 | https://github.com/openssl/openssl |
| SwiftTerm | see `Package.resolved` | MIT | https://github.com/migueldeicaza/SwiftTerm |
| UniFFI | see `core/Cargo.lock` | MPL-2.0 | https://github.com/mozilla/uniffi-rs |
| Other Rust packages | see `core/Cargo.lock` | MIT, or a choice that includes MIT; `flagset` is Apache-2.0 | https://crates.io |
| Rust standard library | the Rust version used to build | MIT or Apache-2.0, parts under other permissive licences | https://github.com/rust-lang/rust |

The full texts are in the app: right-click Fairlead, choose Show Package Contents, then open
`Contents/Resources/Licenses`. `Scripts/licenses.sh` collects them for every build. It stops
if a new Rust package brings a licence that nobody has checked yet.

## Do these licences fit together?

Yes. MIT and Apache-2.0 allow distribution inside an app under another licence, such as PolyForm Shield,
as long as their texts and notices come along, which they do. Those parts keep their own licence.

UniFFI's MPL-2.0 covers UniFFI's own files only. It allows linking them into an app under another
licence, if the people who get the app can also get those files' source code. Fairlead uses them
unmodified: the exact versions are named in `Licenses/Rust-crates.txt` with a link to each source.
Whoever changes UniFFI's files must publish those changes under the MPL.

Nothing under the GPL or LGPL is linked in.

## Fetched, but not part of the app

- `swift-argument-parser`, `swift-png` and `h`: SwiftTerm lists them for its other tools and other
  systems. They aren't linked into Fairlead.
- Rust's procedural macros, the UniFFI binding generator and the test tools: used while building.

## mRemoteNG

mRemoteNG is under the GPL. Fairlead reads its `confCons.xml` file format and contains none of its
code. Fairlead isn't affiliated with mRemoteNG, FreeRDP or Microsoft.
