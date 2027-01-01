# RDP

`Sources/FairleadRDP` is a small C interface to FreeRDP 3. The app sees only
`include/fairlead_rdp.h`; its comments are the reference for each call.

## Building

    Scripts/build-rdp.sh   # OpenSSL and FreeRDP into Generated/rdp (git-ignored), about a minute
    Scripts/test-rdp.sh    # fake server and real login tests on 127.0.0.1
    RDP_SANITIZER=thread Scripts/test-rdp.sh rdp_file_tests   # looks for data races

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
| TLS 1.2 or newer | `TLSMinVersion`, `TlsSecLevel` 2; lowered by `allow_tls10`, raised by `require_tls13` |
| Restricted admin is never dropped silently | FreeRDP refuses servers that do not confirm it; sends empty credentials |
| A tunnel is never bypassed | `TCPConnect` is ours and uses `connect_path` for every attempt |
| The clipboard carries text, and files only to the server, when asked for | `ClipboardFeatureMask` without files from the server; size limits in the wrapper |
| The server reads only files on offer, inside their announced size | `answer_file_request`; see "Files for the server" |
| No redirect to another computer | `Redirect` callback refuses |
| Environment, plugins and shell commands have no effect | header forced into every file by `build-rdp.sh` |

Redirects are refused because the first server can name the next computer's certificate, and
FreeRDP then accepts that one without asking. Farms behind a connection broker therefore do not
work yet.

A certificate without flags is not "trusted": whether a known authority issued it is not checked.
Compare it with the one saved for the host.

## How a session ends

`CONNECTION_LOST` means the network or the server vanished: connecting again, with a new object,
makes sense. `ENDED_BY_SERVER` means the server said goodbye (signed out, idle, taken over,
restarting): it does not. A dead network is noticed after about ten seconds.

## Following the window size

`fairlead_rdp_request_size` can be called on every step of a window drag. The wrapper sends at most
one request every 250 ms (FreeRDP's own clients wait 200 to 500 ms). While the size keeps changing,
it also waits for the last answer (up to 1 s) and for that size's complete picture (up to 500 ms),
so that a slow server gets one finished now and then. A size that has stood still for 100 ms does
not wait for these. A request without an answer is repeated after 3 s, three times in all.

The server answers in one of two ways, and the app sees no difference: it resets the graphics
pipeline (current Windows), or it deactivates and reactivates the session. In the second case,
input is kept back until the session is active again.

After `resize()` the picture starts out black. `frame.complete` tells when all of it has been
painted once.

## Files for the server

`fairlead_rdp_offer_files` puts files on the server's clipboard (MS-RDPECLIP, `FileGroupDescriptorW`
and `FileContents`). The server gets names, sizes and times, and then asks for parts by index and
offset. `read_file` is called on a thread of its own, one call at a time.

- **Who may read what.** Only the current offer, only after the server has accepted it. Each request
  is checked when it arrives, before every megabyte that is read, and once more before its answer
  is sent. Anything else gets a failure as its answer. A file that became shorter fails too.
- **Locks.** We announce clipboard locks, because then a server labels its requests, but a lock keeps
  nothing alive. It only records which offer the label stands for. A copy that is still running
  from an older offer therefore fails, instead of going on with the bytes of a newer file. The price:
  copying something else, on either side, ends a copy that is under way.
- **Limits.** 10000 files; 8 MB in one request (more is refused, because a shorter answer could
  pass for the end of the file); 256 waiting file requests and 16 waiting requests for clipboard
  data. A server that goes beyond the last two is disconnected, and so is one that asks for a file
  when none was ever offered. One answer is read ahead while another is being sent, and the next is
  handed to FreeRDP only when it has nothing left to send.
- **Slow networks.** FreeRDP sends an answer in one go. A server that asks for megabytes at a time
  over a slow line holds up the picture for as long as each answer takes.

## Limits on what a server may do

A desktop of size 0, of more than 8192 on a side, or of more than 8192 x 4320 pixels ends the
connection with `PICTURE_REFUSED`, before memory is allocated for it. So does a graphics pipeline
that keeps more than 425 MB of surfaces or 134 MB of cache, or that sends something FreeRDP
cannot make sense of. Other channel messages are limited to 16 MB.

## Not possible yet

- **Remote credential guard** needs Kerberos, which is not compiled in. There is no option for it.
- **Kerberos sign-in** for the same reason; NTLM is used. Accounts that forbid NTLM, such as
  members of "Protected Users", cannot sign in.
- **RD Gateway**. FreeRDP asks our certificate callback about the gateway too, with
  `VERIFY_CERT_FLAG_GATEWAY`, so the same rules look feasible: a flag that tells `decide()` it is
  the gateway, a second set of credentials handed over only after the gateway's certificate is
  accepted, `GatewayUseSameCredentials` off, and the old RPC transport off. It stays refused until
  there is a gateway to test against.
- **Connection brokers**, because redirects are refused (see above).
- **Idle limit**: FreeRDP has none for clients. The app can count input itself.
- **Files from the server, pictures and HTML** on the clipboard. Text is fetched as soon as the server offers it.

## Trying the app without a server

    Scripts/fake-rdp-server.sh /tmp/port

prints an address, a fake user and password, and everything the app does. See the comment at its
top for the commands it takes.
`Scripts/check-rdp-picture.sh` compares a PNG of the remote desktop with what the server drew.
