#!/usr/bin/env python3
"""A misbehaving SFTP server on its own input and output for tests: sftp.py <trick>"""
import os, struct, sys

def out(kind, body):
    os.write(1, struct.pack(">IB", len(body) + 1, kind) + body)

def text(value):
    return struct.pack(">I", len(value)) + value

def packet():
    head = b""
    while len(head) < 4:
        more = os.read(0, 4 - len(head))
        if not more:
            sys.exit(0)
        head += more
    body = b""
    while len(body) < struct.unpack(">I", head)[0]:
        body += os.read(0, 65536)
    return body

trick = sys.argv[1]
packet()
if trick == "banner":        # as from a login script that prints something
    os.write(1, b"Welcome to fake.example, have a nice day\n")
    os.read(0, 1)
out(2, struct.pack(">I", 3))
FOLDER, FILE = 0o040755, 0o100644
listed = False
while True:
    request = packet()
    kind, number = request[0], request[1:5]
    if trick == "endless" and kind == 12:
        out(104, number + struct.pack(">I", 0))                       # a list without names, again and again
    elif trick == "huge":
        os.write(1, struct.pack(">I", 0xFFFFFFF0) + b"\x68")
    elif trick == "short" and kind == 12:
        out(104, number + struct.pack(">I", 1000) + text(b"a"))       # promises more than it sends
    elif trick == "stranger":
        out(101, struct.pack(">II", 999999, 0))                       # answers what nobody asked
    elif kind == 16:
        out(104, number + struct.pack(">I", 1) + text(b"/home") + text(b"") + struct.pack(">I", 0))
    elif kind == 11:
        listed = False
        out(102, number + text(b"h"))
    elif kind == 3:
        out(102, number + text(b"f"))
    elif kind == 5:                                                    # one byte at a time, then the end
        offset = struct.unpack(">Q", request[10:18])[0]
        if offset >= 10:
            out(101, number + struct.pack(">I", 1))
        else:
            out(103, number + text(b"0123456789"[offset:offset + 1]))
    elif kind == 12 and not listed:
        listed = True
        names = [b"../../escape", b"..", b"good.txt", b"/etc/passwd", b"line\nbreak\x1b[31m", b"\xff\xfe"]
        out(104, number + struct.pack(">I", len(names)) + b"".join(
            text(n) + text(b"") + struct.pack(">II", 4, FILE) for n in names))
    elif kind == 12:
        out(101, number + struct.pack(">I", 1))
    else:
        out(101, number + struct.pack(">I", 0))
