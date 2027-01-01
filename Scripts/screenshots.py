#!/usr/bin/env python3
"""Draws the website's pictures of the app into docs/images, with made-up data only.

Usage: Scripts/screenshots.py [--vnc <port>]     Run Scripts/test.sh first: it builds what this needs.

Starts the debug build in its snapshot mode, which never touches your connections, settings
or Keychain, and signs it in to fake SSH servers on 127.0.0.1. For a new feature, add its
picture to drawForWebsite in Sources/Fairlead/DebugSnapshot.swift.

vnc.png is only drawn with --vnc: the port on 127.0.0.1 of a real VNC server, such as TigerVNC
in a container, with a made-up desktop and the password "Fake-Passw0rd". windows.png and mac.png
show real systems in virtual machines and were made by hand.
"""
import os, pathlib, subprocess, sys, tempfile, time

ROOT = pathlib.Path(__file__).resolve().parent.parent
WIDTH = 1600
PASSWORD = "Fake-Passw0rd"
# Made-up files for the SFTP picture: name, size in bytes, days old.
FILES = [("backups/", 0, 1), ("projects/", 0, 3), ("reports/", 0, 9), ("backup-2026-12.tar.gz", 48_300_000, 1), ("inventory.csv", 18_400, 4),
         ("network-plan.pdf", 2_150_000, 12), ("notes.txt", 1_240, 2), ("welcome.html", 6_800, 30)]

def make_files(folder):
    now = time.time()
    for name, size, days in FILES:
        path = folder / name
        if name.endswith("/"):
            path.mkdir()
        else:
            with open(path, "wb") as f:
                f.truncate(size)
        path.chmod(0o755 if path.is_dir() else 0o644)
        os.utime(path, (now - days * 86_400,) * 2)

def main():
    vnc = sys.argv[2] if sys.argv[1:2] == ["--vnc"] and len(sys.argv) == 3 else None
    if len(sys.argv) > 1 and not vnc:
        sys.exit(__doc__)
    with tempfile.TemporaryDirectory(prefix="fairlead-screenshots-") as temp:
        temp = pathlib.Path(temp)
        shared, pictures = temp / "files", temp / "pictures"
        shared.mkdir()
        pictures.mkdir()
        make_files(shared)
        subprocess.run(["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-C", "fake", "-f", temp / "key"], check=True)
        servers = [subprocess.Popen([ROOT / "Tests/FakeSSHServer/target/debug/fake-ssh-server", temp / "key", PASSWORD, *more],
                                    stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True) for more in ([], ["jump", shared])]
        servers.append(subprocess.Popen([sys.executable, ROOT / "Tests/FakeServers/web.py", PASSWORD, temp],
                                        stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True))
        try:
            ports = [s.stdout.readline().strip() for s in servers]
            environment = os.environ | {"SNAPSHOT_WEBSITE": "1", "SNAPSHOT_SSH_PORT": ports[0], "SNAPSHOT_SFTP_PORT": ports[1], "SNAPSHOT_WEB_PORT": ports[2]}
            if vnc:
                environment["SNAPSHOT_VNC_PORT"] = vnc
            run = subprocess.run([ROOT / ".build/debug/Fairlead", "--snapshot", pictures], env=environment, stdout=subprocess.PIPE, text=True, timeout=120)
        finally:
            for s in servers:
                s.terminate()
        print(run.stdout, end="")
        if run.returncode or "FAILED" in run.stdout or "still connected" not in run.stdout:
            sys.exit("The pictures were not made")
        for picture in sorted(pictures.glob("*.png")):
            if picture.stem == "empty":
                continue
            subprocess.run(["sips", "--resampleWidth", str(WIDTH), picture, "--out", ROOT / "docs/images" / picture.name], check=True, stdout=subprocess.DEVNULL)
            print("docs/images/" + picture.name)

if __name__ == "__main__":
    main()
