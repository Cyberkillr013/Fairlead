#!/usr/bin/env python3
"""A fake VNC server on 127.0.0.1 for tests: vnc.py <password>

Prints the port of a usual VNC server, then the one of a "Mac" on the next line, which wants
Apple's sign-in as "tester". Then it prints what it notices: sign-ins, keys, clicks and text.
Shows a made-up desktop in several encodings; a click leaves a blue square.

Written apart from the client and with openssl's ciphers, so that both can't share a mistake.
Commands on its input: "drop" resets all connections, "size <w> <h>" changes the desktop,
"copy <text>" puts text on its clipboard. It ends with its input."""
import hashlib, os, random, socket, struct, subprocess, sys, threading, zlib

PASSWORD = sys.argv[1]
# RFC 2409, group 2.
PRIME = int("FFFFFFFFFFFFFFFFC90FDAA22168C234C4C6628B80DC1CD129024E088A67CC74020BBEA63B139B22514A08798E3404DDEF9519B3CD3A431B"
            "302B0A6DF25F14374FE1356D6D51C245E485B576625E7EC6F44C42E9A637ED6B0BFF5CB6F406B7EDEE386BFB5A899FA5AE9F24117C4B1FE6"
            "49286651ECE65381FFFFFFFFFFFFFFFF", 16)
RAW, COPY, HEXTILE, ZRLE, CURSOR, SIZE = 0, 1, 5, 16, -239, -223
BACK, BAR, WINDOW, SQUARE = 0x2F6F6B, 0x16302F, 0xF2EFE6, 0x2050E0
clients = []

def say(text):
    print(text, flush=True)

def cipher(name, key, data, *more):
    return subprocess.run(["/usr/bin/openssl", "enc", name, "-nopad", "-K", key.hex(), *more], input=data, stdout=subprocess.PIPE, check=True).stdout

class Client:
    def __init__(self, connection, mac):
        self.connection, self.mac = connection, mac
        self.width, self.height, self.squares = 800, 500, []
        self.zip, self.wants, self.new_size, self.lock = zlib.compressobj(), False, False, threading.RLock()

    def read(self, count):
        data = b""
        while len(data) < count:
            more = self.connection.recv(count - len(data))
            if not more:
                raise EOFError
            data += more
        return data

    def send(self, *parts):
        with self.lock:
            self.connection.sendall(b"".join(parts))

    def sign_in(self):
        self.send(b"RFB 003.889\n" if self.mac else b"RFB 003.008\n")
        say("version " + self.read(12).decode().strip())
        if self.mac:
            self.send(bytes([3, 30, 33, 2]))
            say(f"chose {self.read(1)[0]}")
            secret = random.getrandbits(1000)
            self.send(struct.pack(">HH", 2, 128), PRIME.to_bytes(128, "big"), pow(2, secret, PRIME).to_bytes(128, "big"))
            sealed, theirs = self.read(128), int.from_bytes(self.read(128), "big")
            plain = cipher("-aes-128-ecb", hashlib.md5(pow(theirs, secret, PRIME).to_bytes(128, "big")).digest(), sealed, "-d")
            user, given = plain[:64].split(b"\0")[0].decode(), plain[64:].split(b"\0")[0].decode()
            good = (user, given) == ("tester", PASSWORD)
        else:
            self.send(bytes([1, 2]))
            say(f"chose {self.read(1)[0]}")
            challenge = os.urandom(16)
            self.send(challenge)
            key = bytes(int(f"{b:08b}"[::-1], 2) for b in PASSWORD.encode()[:8].ljust(8, b"\0"))
            good = self.read(16) == cipher("-des-ecb", key, challenge)
        say("sign-in " + ("good" if good else "bad"))
        if good:
            self.send(bytes(4))
        else:
            self.send(struct.pack(">II", 1, 19), b"Authentication fail")
        return good

    def color(self, x, y):
        if any(l <= x < l + 20 and t <= y < t + 20 for l, t in self.squares):
            return SQUARE
        if y < 24:
            return BAR
        return WINDOW if 120 <= x < 560 and 90 <= y < 380 else BACK

    def head(self, x, y, w, h, kind):
        return struct.pack(">HHHHi", x, y, w, h, kind)

    def zrle(self, x, y, w, h):
        tiles = b""
        for top in range(y, y + h, 64):
            for left in range(x, x + w, 64):
                cells = [self.color(i, j) for j in range(top, min(top + 64, y + h)) for i in range(left, min(left + 64, x + w))]
                palette = sorted(set(cells))
                small = lambda c: struct.pack("<I", c)[:3]
                if len(palette) == 1:
                    tiles += b"\1" + small(palette[0])
                    continue
                tiles += bytes([128 + len(palette)]) + b"".join(map(small, palette))
                at = 0
                while at < len(cells):
                    end = at
                    while end < len(cells) and cells[end] == cells[at]:
                        end += 1
                    index, run = palette.index(cells[at]), end - at - 1
                    tiles += bytes([index]) if run == 0 else bytes([index | 128]) + b"\xff" * (run // 255) + bytes([run % 255])
                    at = end
        packed = self.zip.compress(tiles) + self.zip.flush(zlib.Z_SYNC_FLUSH)
        return self.head(x, y, w, h, ZRLE) + struct.pack(">I", len(packed)) + packed

    def raw(self, x, y, w, h):
        return self.head(x, y, w, h, RAW) + b"".join(struct.pack("<I", self.color(i, j)) for j in range(y, y + h) for i in range(x, x + w))

    def hextile(self, x, y, w, h):
        return self.head(x, y, w, h, HEXTILE) + b"".join(
            bytes([1]) + b"".join(struct.pack("<I", self.color(i, j)) for j in range(top, min(top + 16, y + h)) for i in range(left, min(left + 16, x + w)))
            for top in range(y, y + h, 16) for left in range(x, x + w, 16))

    def update(self, whole):
        with self.lock:
            self.wants = False
            if self.new_size:
                self.new_size = False
                return self.send(b"\0\0\0\1", self.head(0, 0, self.width, self.height, SIZE))
            if whole:
                arrow = b"".join(struct.pack("<I", 0) for _ in range(64)), bytes(0xFF >> (7 - i) << (7 - i) & 0xFF for i in range(8))
                self.send(b"\0\0\0\4", self.zrle(0, 0, self.width, self.height - 40), self.raw(0, self.height - 40, self.width, 20),
                          self.hextile(0, self.height - 20, self.width, 20), self.head(0, 0, 8, 8, CURSOR), *arrow)
            else:
                left, top = self.squares[-1]
                self.send(b"\0\0\0\1", self.zrle(left, top, min(20, self.width - left), min(20, self.height - top)))

    def run(self):
        if not self.sign_in():
            return
        say(f"shared {self.read(1)[0]}")
        self.send(struct.pack(">HH", self.width, self.height), bytes(16), struct.pack(">I", 12), b"fake-desktop")
        buttons = 0
        while True:
            kind = self.read(1)[0]
            if kind == 0:
                self.read(19)
            elif kind == 2:
                self.read(struct.unpack(">xH", self.read(3))[0] * 4)
            elif kind == 3:
                if self.read(9)[0] == 0 or self.new_size:
                    self.update(not self.new_size)
                else:
                    self.wants = True
            elif kind == 4:
                down, key = struct.unpack(">BxxI", self.read(7))
                say(f"key {key:x} {'down' if down else 'up'}")
            elif kind == 5:
                now, x, y = struct.unpack(">BHH", self.read(5))
                if now != buttons:
                    say(f"buttons {now} at {x},{y}")
                    if now & 1 and x < self.width and y < self.height:
                        self.squares.append((x, y))
                        if self.wants:
                            self.update(False)
                buttons = now
            elif kind == 6:
                say("text " + self.read(struct.unpack(">xxxI", self.read(7))[0]).decode("latin-1"))
            else:
                say(f"unknown message {kind}")
                return

def serve(connection, mac):
    client = Client(connection, mac)
    clients.append(client)
    say("connection")
    try:
        client.run()
    except (EOFError, OSError):
        pass
    clients.remove(client)
    try:
        connection.close()
    except OSError:
        pass
    say("gone")

def listen(mac):
    listener = socket.create_server(("127.0.0.1", 0))
    say(listener.getsockname()[1])
    def accept():
        while True:
            threading.Thread(target=serve, args=(listener.accept()[0], mac), daemon=True).start()
    threading.Thread(target=accept, daemon=True).start()

listen(False)
listen(True)
for line in sys.stdin:
    command, *words = line.split()
    for client in list(clients):
        if command == "drop":
            client.connection.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
            client.connection.shutdown(socket.SHUT_RDWR)
        elif command == "size":
            with client.lock:
                client.width, client.height, client.new_size = int(words[0]), int(words[1]), True
                if client.wants:
                    client.update(False)
        elif command == "copy":
            text = " ".join(words).encode("latin-1")
            client.send(b"\3\0\0\0", struct.pack(">I", len(text)), text)
os._exit(0)
