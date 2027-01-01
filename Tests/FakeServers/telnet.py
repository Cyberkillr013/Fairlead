#!/usr/bin/env python3
"""A fake Telnet server on 127.0.0.1 for tests: telnet.py <password>

Prints its port, then what it notices. Lets "tester" in with that password. Commands on its
input: "drop" resets all connections as if the network failed. It ends with its input."""
import os, socket, struct, sys, threading

IAC, DONT, DO, WONT, WILL, SB, SE = 255, 254, 253, 252, 251, 250, 240
ECHO, TYPE, SIZE = 1, 24, 31
clients = set()

def say(text):
    print(text, flush=True)

class Client:
    def __init__(self, connection):
        self.connection, self.pending, self.sub = connection, b"", None

    def send(self, *parts):
        self.connection.sendall(b"".join(p if isinstance(p, bytes) else bytes(p) for p in parts))

    def byte(self):
        while not self.pending:
            self.pending = self.connection.recv(4096)
            if not self.pending:
                raise EOFError
        first, self.pending = self.pending[0], self.pending[1:]
        return first

    def key(self):
        """The next typed byte. Handles the options in between."""
        while True:
            b = self.byte()
            if b != IAC:
                return b
            command = self.byte()
            if command == IAC:
                return IAC
            if command == SB:
                data = bytearray()
                while True:
                    b = self.byte()
                    if b == IAC and (b := self.byte()) == SE:
                        break
                    data.append(b)
                if data[0] == SIZE:
                    say("size %d %d" % struct.unpack(">HH", bytes(data[1:5])))
                elif data[0] == TYPE:
                    say("terminal " + bytes(data[2:]).decode())
            elif command in (WILL, WONT, DO, DONT):
                option = self.byte()
                if (command, option) == (WILL, TYPE):
                    self.send([IAC, SB, TYPE, 1, IAC, SE])

    def line(self, echo):
        out = bytearray()
        while (b := self.key()) != 13:
            if b in (0, 10):
                continue
            out.append(b)
            if echo:
                self.send([b])
        self.send(b"\r\n")
        return out.decode("utf-8", "replace")

    def run(self, password):
        self.send([IAC, WILL, ECHO, IAC, WILL, 3, IAC, DO, SIZE, IAC, DO, TYPE], b"\r\nFAKE TELNET SERVER\r\n")
        for _ in range(3):
            self.send(b"login: ")
            user = self.line(True)
            self.send(b"Password: ")
            given = self.line(False)
            say(f"received {user} {given}")
            if (user, given) == ("tester", password):
                break
            self.send(b"Login incorrect\r\n")
        else:
            return
        self.send(b"\x1b]52;c;RkFLRS1DTElQQk9BUkQ=\x07WELCOME\r\n$ ")
        while (text := self.line(True)) != "exit":
            self.send(b"you said: " + text.encode() + b"\r\n$ ")

def serve(connection, password):
    clients.add(connection)
    say("connection")
    try:
        Client(connection).run(password)
    except (EOFError, OSError):
        pass
    clients.discard(connection)
    connection.close()
    say("gone")

def main():
    listener = socket.create_server(("127.0.0.1", 0))
    say(listener.getsockname()[1])
    def accept():
        while True:
            threading.Thread(target=serve, args=(listener.accept()[0], sys.argv[1]), daemon=True).start()
    threading.Thread(target=accept, daemon=True).start()
    for command in sys.stdin:
        if command.strip() == "drop":
            for connection in list(clients):
                connection.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
                fd = connection.detach()
                clients.discard(connection)
                os.close(fd)
    os._exit(0)

if __name__ == "__main__":
    main()
