#!/bin/bash
# Looks for things that must not become public, in all tracked files and in every commit of
# every branch: private keys, tokens, passwords, connection files, the name, home folder and
# e-mail of the person who runs it, temporary paths, and files over 5 MB.
#
# Usage: check-public.sh [revision...]     default: all branches and tags (not stashes)
# Prints every finding and exits with 1 if there is one. Fake test values must look fake:
# "fake" in the value, *.example names, 127.0.0.1 or the RFC 5737 addresses, or be in
# Tests/Fixtures/fake-*.xml. A line that is fine for another reason can carry the words
# "check-public: ok" and why.
set -euo pipefail
cd "$(dirname "$0")/.."
exec /usr/bin/python3 -I - "$@" <<'PYTHON'
import collections, os, pwd, re, subprocess, sys

LIMIT = 5 * 1024 * 1024
revisions = sys.argv[1:] or ["--branches", "--tags", "--remotes", "HEAD"]

def git(*args, data=None):
    return subprocess.run(["git", *args], input=data, stdout=subprocess.PIPE, check=True).stdout

me = pwd.getpwuid(os.getuid())
personal = {me.pw_name, me.pw_dir, me.pw_gecos}
for key in ("user.name", "user.email"):
    value = subprocess.run(["git", "config", key], stdout=subprocess.PIPE, text=True).stdout.strip()
    personal.add(value)
    if "@" in value:
        personal.add(value.split("@")[0])
# Account names of build machines say nothing about anybody.
personal = sorted(p for p in personal if len(p) > 2 and p not in ("runner", "root", "admin"))

word = lambda text: re.compile(rb"(?<![A-Za-z0-9])" + re.escape(text.encode()) + rb"(?![A-Za-z0-9])", re.I)
RULES = [("personal: " + p, word(p)) for p in personal] + [
    ("private key", re.compile(rb"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----\s*\S{16}")),
    ("token", re.compile(rb"\b(?:gh[pousr]_[A-Za-z0-9]{30,}|github_pat_\w{40,}|glpat-[\w-]{20,}|(?:AKIA|ASIA)[A-Z0-9]{16}|"
                         rb"xox[abprs]-[\w-]{10,}|sk-[A-Za-z0-9_-]{24,}|AIza[\w-]{35}|npm_[A-Za-z0-9]{36}|"
                         rb"eyJ[\w-]{10,}\.eyJ[\w-]{10,}\.[\w-]{10,})")),
    ("home folder", re.compile(rb"/(?:Users|home)/(?!Shared\b|runner\b|you\b|name\b|<)[A-Za-z][\w.-]+/")),
    ("temporary path", re.compile(rb"/private/(?:tmp/\w|var/folders/)|/var/folders/\w\w/|scratch[-]workspaces|scratch[p]ad/")),
    ("address", re.compile(rb"(?<![\d.])(?:10\.\d{1,3}|192\.168|172\.(?:1[6-9]|2\d|3[01]))\.\d{1,3}\.\d{1,3}(?![\d.])")),
]
EMAIL = re.compile(rb"[\w.+-]+@[\w-]+(?:\.[\w-]+)*\.[A-Za-z]{2,}\b")
FINE_EMAIL = re.compile(rb"@(?:[\w.-]+\.)?(?:example|invalid|test|localhost|example\.(?:com|org|net))$|^noreply@|@users\.noreply\.github\.com$|^git@"
                        rb"|^[\w.-]+@(?:openssh\.com|libssh\.org)$", re.I)   # names of SSH algorithms
# password = "value", <Password="value", --password value
PASSWORD = re.compile(rb"""(?:password|passwd|passphrase|secret|api_?key|token)\w*["']?\s*(?:=|:|=>)\s*["']([^"'\s]{6,})["']""", re.I)
FINE_PASSWORD = re.compile(rb"fake|wrong|example|test|dummy|[{(\\$<%]|^(?:password|question|answer)$", re.I)
# Hand-written files, encrypted with mRemoteNG's public default password.
FIXTURE = re.compile(r"Tests/Fixtures/fake-[\w-]+\.xml")
FILES = re.compile(r"(?i)confcons|\.(?:pem|key|p12|pfx|cer|crt|keychain(?:-db)?|rdp|ovpn|kdbx)$|(?:^|/)(?:id_(?:rsa|ed25519|ecdsa)[^/]*|known_hosts[^/]*|\.env(?:\..*)?|\.netrc|\.DS_Store)$")

findings = collections.OrderedDict()   # (what, path, text) -> places

def report(what, path, text, place):
    findings.setdefault((what, path, text), []).append(place)

def scan(data, path, place):
    if len(data) > LIMIT:
        report("over 5 MB", path, f"{len(data)} bytes", place)
    for name, rule in (r for r in RULES if r[0] == "private key"):    # goes over several lines
        if rule.search(data):
            report(name, path, "", place)
    for number, line in enumerate(data.split(b"\n"), 1):
        if b"check-public: ok" in line:
            continue
        def found(what, match):
            start = max(0, match.start() - 40)
            report(what, path, line[start:match.end() + 40].decode("utf-8", "replace").strip()[:160], f"{place}:{number}")
        for name, rule in RULES:
            if match := rule.search(line):
                found(name, match)
        for match in EMAIL.finditer(line):
            if not FINE_EMAIL.search(match.group()):
                found("e-mail address", match)
        for match in PASSWORD.finditer(line):
            if not FIXTURE.fullmatch(path) and not FINE_PASSWORD.search(match.group(1)):
                found("password?", match)

def names(path, place):
    if FILES.search(path) and not FIXTURE.fullmatch(path):
        report("file that must stay private", path, "", place)

# 1. The files as they are now, including changes that aren't committed.
tracked = [p for p in git("ls-files", "-z").decode().split("\0") if p]
for path in tracked:
    names(path, "now")
    if os.path.islink(path):
        scan(os.readlink(path).encode(), path, "now")
    elif os.path.isfile(path):
        scan(open(path, "rb").read(), path, "now")

# 2. Every version of every file that any commit ever had.
objects = {}
for line in git("rev-list", "--objects", *revisions).decode("utf-8", "replace").splitlines():
    sha, _, path = line.partition(" ")
    if path:
        objects[sha] = path
types = git("cat-file", "--batch-check=%(objectname) %(objecttype)", data="\n".join(objects).encode()).decode().split("\n")
blobs = [t.split()[0] for t in types if t.endswith(" blob")]
for sha in blobs:
    names(objects[sha], "history")
    scan(git("cat-file", "blob", sha), objects[sha], f"blob {sha[:10]}")
# File names that shared a blob with another name.
for path in set(git("log", "--format=", "--name-only", "-z", *revisions).decode("utf-8", "replace").replace("\n", "\0").split("\0")):
    if path:
        names(path, "history")

# 3. Commit messages, authors and tags.
commits = git("rev-list", *revisions).decode().split()
for sha in commits:
    who = git("show", "-s", "--format=%an <%ae>%n%cn <%ce>", sha)
    for line in set(who.split(b"\n")):
        address = re.search(rb"<(.*)>", line)
        if address and (not FINE_EMAIL.search(address.group(1)) or any(word(p).search(line) for p in personal)):
            report("commit author", "(commits)", line.decode("utf-8", "replace"), sha[:10])
    scan(git("show", "-s", "--format=%B", sha), "(commit message)", sha[:10])
for ref in git("for-each-ref", "--format=%(refname:short)", "refs/tags").decode().split():
    scan(git("tag", "-l", "--format=%(taggername) %(taggeremail) %(contents)", ref), "(tag)", ref)

for (what, path, text), places in findings.items():
    more = f" and {len(places) - 1} more" if len(places) > 1 else ""
    print(f"{what}: {path}  [{places[0]}{more}]" + (f"\n    {text}" if text else ""))
print(f"\nLooked at {len(tracked)} files, {len(blobs)} older versions and {len(commits)} commits: "
      + (f"{len(findings)} findings" if findings else "nothing found"))
sys.exit(1 if findings else 0)
PYTHON
