#!/usr/bin/env python3
"""Tests the app's own sessions against fake servers on 127.0.0.1.

Usage: Scripts/test-app.py [--app <program>] [--keep <folder>] [part...]     parts: telnet, web, sftp, vnc (default: all)

Run Scripts/test.sh or "swift build" first. Starts the debug build in its snapshot mode, which
stays invisible and never touches your connections, settings or Keychain. The parts run at the
same time. --app tests another copy, such as one in an app bundle, where macOS applies more rules.
With --keep, the pictures of the windows stay in that folder.
"""
import os, pathlib, shutil, socket, subprocess, sys, tempfile, threading

ROOT = pathlib.Path(__file__).resolve().parent.parent
SERVERS = ROOT / "Tests/FakeServers"
PASSWORD = "Fake-Passw0rd"

def own_address():
    """This Mac's address in its network, which macOS might treat differently. Nothing is sent."""
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as probe:
        try:
            probe.connect(("192.0.2.1", 9))
            return probe.getsockname()[0]
        except OSError:
            return "192.0.2.10"

OWN_ADDRESS = own_address()
FAKE_SSH = ROOT / "Tests/FakeSSHServer/target/debug/fake-ssh-server"

def files(folder):
    """An SSH server with some files, and the folder on this Mac that the test copies to."""
    for name in ("there", "here"):
        shutil.rmtree(folder / name, ignore_errors=True)
    (folder / "there/a folder").mkdir(parents=True)
    (folder / "here").mkdir()
    (folder / "there/a folder/inside.txt").write_text("inside")
    (folder / "there/notes.txt").write_text("fake notes")
    (folder / "there/shortcut").symlink_to("a folder")
    (folder / "here/up.txt").write_text("from the Mac")
    return [FAKE_SSH, folder / "key", PASSWORD, "jump", folder / "there"]

APP = ROOT / ".build/debug/Fairlead"

PARTS = {
    "sftp": files,
    "vnc": lambda folder: [sys.executable, SERVERS / "vnc.py", PASSWORD],
    "telnet": lambda folder: [sys.executable, SERVERS / "telnet.py", PASSWORD],
    "web": lambda folder: [sys.executable, SERVERS / "web.py", PASSWORD, folder],
}

def no_web_leaks(server, jump):
    """What must be true of the servers' logs, whatever the app says."""
    far = [l for l in server if " /far " in l]
    if not far or not any(l.startswith("forward 127.0.0.1:") for l in jump):
        yield "nothing came through SSH"
    if not all(any(l.startswith(f"forward {host}:9443") for l in jump) for host in ("far.corp.example", OWN_ADDRESS)):
        yield "not every address goes through SSH"
    if any("/leak" in l or l.startswith("udp") for l in server):
        yield "a page got around the tunnel"
    if any("fake=1" in l and " /cookie " not in l for l in server if "/plain" not in l):
        yield "a cookie outlived its tab"
    before = server[:next((i for i, l in enumerate(server) if "/private" in l and "tester:" in l), None)]
    if any("tester" in l for l in before):
        yield "a password was sent too early"
    sent = next((i for i, l in enumerate(server) if l == "mark sending unencrypted"), None)
    if sent is None or any(l.startswith("bare") and "tester" in l for l in server[:sent]):
        yield "a password was sent unencrypted without a question"
    if not any(l.startswith("bare /private [tester:") for l in server[sent or 0:]):
        yield "the unencrypted page didn't get the password after the question"

def vnc_input(server, jump):
    keys = [l for l in server if l.startswith("key ")]
    wanted = ["ff0d down", "ff0d up", "61 down", "61 up", "e9 down", "e9 up",            # Return, a, é
              "ffe3 down", "63 down", "63 up", "ffe3 up",                                 # copy is Control-C
              "ffe9 down", "63 down", "63 up", "ffe9 up",                                 # and Command-C on a Mac
              "ffe9 down", "ffe9 up", "77 down", "77 up"]                                 # Command doesn't stay down in another app
    if keys != ["key " + k for k in wanted]:
        yield f"the wrong keys arrived: {keys}"
    if [l for l in server if l.startswith("buttons")] != ["buttons 1 at 300,200", "buttons 0 at 300,200"]:
        yield "the wrong clicks arrived"
    if any(l.startswith("text") for l in server):
        yield "the clipboard was sent although it's turned off"
    if [l for l in server if l.startswith("chose")].count("chose 30") != 1 or "unknown" in "".join(server):
        yield "the wrong sign-in or messages"

CHECKS = {"web": no_web_leaks, "vnc": vnc_input}

class Server:
    """A program that prints its port first and takes commands on its input."""
    def __init__(self, command):
        self.process = subprocess.Popen(command, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        self.port = self.process.stdout.readline().strip()
        self.log = []
        self.port2 = self.process.stdout.readline().strip() if str(command[1]).endswith(("web.py", "vnc.py")) else ""
        threading.Thread(target=lambda: self.log.extend(self.process.stdout), daemon=True).start()

    def tell(self, command):
        self.process.stdin.write(command + "\n")
        self.process.stdin.flush()

def run(part, folder):
    folder.mkdir(parents=True, exist_ok=True)
    key = folder / "key"
    key.unlink(missing_ok=True)
    subprocess.run(["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-C", "fake", "-f", key], check=True)
    jump = Server([FAKE_SSH, key, PASSWORD, "jump"])
    server = Server(PARTS[part](folder))
    lines = []
    try:
        environment = os.environ | {"SNAPSHOT_NET": part, "SNAPSHOT_NET_PORT": server.port, "SNAPSHOT_SSH_PORT": jump.port, "SNAPSHOT_NET_PORT2": server.port2, "SNAPSHOT_OWN_ADDRESS": OWN_ADDRESS}
        app = subprocess.Popen([APP, "--snapshot", folder], env=environment, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        limit = threading.Timer(300, app.kill)
        limit.start()
        for line in app.stdout:
            if line.startswith("SERVER: "):
                server.tell(line.removeprefix("SERVER: ").strip())
            else:
                lines.append(line.rstrip())
        app.wait()
        limit.cancel()
    finally:
        server.process.kill()
        jump.process.kill()
    lines += [f"FAILED: {problem}" for problem in CHECKS.get(part, lambda *_: [])([l.rstrip() for l in server.log], [l.rstrip() for l in jump.log])]
    good = app.returncode == 0 and "DONE" in lines and not any(l.startswith("FAILED") for l in lines)
    return good, lines, server.log + ["-- and the SSH server:"] + jump.log

def main():
    global APP
    arguments = sys.argv[1:]
    if arguments[:1] == ["--app"]:
        APP, arguments = pathlib.Path(arguments[1]).resolve(), arguments[2:]
    with tempfile.TemporaryDirectory(prefix="fairlead-app-tests-") as temp:
        folder = pathlib.Path(temp)
        if arguments[:1] == ["--keep"]:
            folder, arguments = pathlib.Path(arguments[1]).resolve(), arguments[2:]
        parts, results = arguments or list(PARTS), {}
        threads = [threading.Thread(target=lambda p=p: results.__setitem__(p, run(p, folder / p))) for p in parts]
        for t in threads: t.start()
        for t in threads: t.join()
    for part in parts:
        good, lines, log = results.get(part, (False, ["FAILED: the test itself"], []))
        print(f"== {part}", *lines, sep="\n")
        if not good:
            print("-- the server saw:", *(l.rstrip() for l in log[-40:]), sep="\n")
    if not all(results.get(p, (False,))[0] for p in parts):
        sys.exit("App tests FAILED")
    print("App tests passed")

if __name__ == "__main__":
    main()
