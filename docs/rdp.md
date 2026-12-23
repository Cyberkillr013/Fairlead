# RDP

`Sources/FairleadRDP` is a small C interface to FreeRDP 3. The app sees only
`include/fairlead_rdp.h`; its comments are the reference for each call.

## Building

    Scripts/build-rdp.sh   # OpenSSL and FreeRDP into Generated/rdp (git-ignored), about a minute
    Scripts/test-rdp.sh    # fake server and real login tests on 127.0.0.1

Versions and SHA-256 hashes are pinned at the top of `build-rdp.sh`. To update, change both,
and compare the hash with the publisher's `.sha256` file. After an update, read the changes to
`tls_verify_certificate` (libfreerdp/crypto/tls.c) and `nego.c` before trusting the tests.

Set `FAIRLEAD_RDP_BUILD_DIR` to choose the build folder (no spaces) and `FAIRLEAD_RDP_JOBS`
to limit parallel jobs.

## Security rules and what enforces them

| Rule | How |
| --- | --- |
| Our callback decides on every certificate | `ExternalCertificateManagement` on, `VerifyX509Certificate` = ours |
| Nothing is remembered | FreeRDP's store is bypassed; its config folder points into `/var/empty` |
| No name or password before the certificate is accepted | FreeRDP is given them in the certificate callback |
| Network Level Authentication required | `NlaSecurity` on, `TlsSecurity` only with `allow_no_nla` |
| RDP without TLS is impossible | `RdpSecurity` off; the certificate callback and `post_connect` check again |
| TLS 1.2 or newer | `TLSMinVersion`, `TlsSecLevel` 2; lowered only by `allow_tls10` |
| No redirect to another computer | `Redirect` callback refuses |
| Environment, plugins and shell commands have no effect | header forced into every file by `build-rdp.sh` |

Redirects are refused because the first server can name the next computer's certificate, and
FreeRDP then accepts that one without asking. Farms behind a connection broker therefore do not
work yet.

A certificate without flags is not "trusted": whether a known authority issued it is not checked.
Compare it with the one saved for the host.
