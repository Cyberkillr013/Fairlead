#!/usr/bin/env python3
"""A fake web server on 127.0.0.1 for tests: web.py <password> <folder>

Prints the port for HTTPS (with a certificate that it makes in the folder), then the one for
HTTP on the next line, then each request with the sign-in it brought. The HTTPS port also takes
HTTP, which shows up as "bare", as someone on the way could arrange. Whatever arrives there over
UDP shows up as "udp". "/private" lets "tester"
in with that password. Commands on its input: "cert" uses another certificate from now on,
"mark ..." only shows up between the requests.
It ends with its input."""
import base64, http.server, os, pathlib, socket, ssl, subprocess, sys, threading

PASSWORD, FOLDER = sys.argv[1], pathlib.Path(sys.argv[2])
PAGE = """<!doctype html><title>Fake %s</title><body style="font: 16px sans-serif; margin: 40px">
<h1>%s</h1><p>A made-up page for tests.</p><a href="/two">Second page</a>"""

def say(text):
    print(text, flush=True)

class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def do_GET(self):
        login = self.headers.get("Authorization", "")
        if login.startswith("Basic "):
            login = base64.b64decode(login[6:]).decode()
        name = self.server.name if self.server.name == "http" or isinstance(self.connection, ssl.SSLSocket) else "bare"
        say(f"{name} {self.path} [{login}] {self.headers.get('Host')} cookie={self.headers.get('Cookie', '')}")
        status, headers, body = 200, {}, PAGE % (self.path, "Fake page " + self.path)
        if self.path == "/private" and login != "tester:" + PASSWORD:
            status, headers, body = 401, {"WWW-Authenticate": 'Basic realm="Fake"'}, "sign in first"
        elif self.path == "/down":
            status, headers, body = 302, {"Location": f"http://127.0.0.1:{plain.server_port}/plain"}, ""
        elif self.path == "/bare":
            status, headers, body = 302, {"Location": f"http://127.0.0.1:{secure.server_port}/private"}, ""
        elif self.path == "/app":
            status, headers, body = 302, {"Location": "facetime://fake@corp.example"}, ""
        elif self.path == "/cookie":
            headers = {"Set-Cookie": "fake=1; Max-Age=100000; Path=/"}
        data = body.encode()
        self.send_response(status)
        for name, value in {"Content-Type": "text/html", "Content-Length": str(len(data)), **headers}.items():
            self.send_header(name, value)
        self.end_headers()
        self.wfile.write(data)

    def log_message(self, *_):
        pass

class Server(http.server.ThreadingHTTPServer):
    daemon_threads = True

    def finish_request(self, request, address):
        if self.name == "https" and request.recv(1, socket.MSG_PEEK) == b"\x16":   # how TLS begins
            request = context().wrap_socket(request, server_side=True)
        super().finish_request(request, address)

    def handle_error(self, *_):
        say(f"{self.name} broken")   # such as a client that refused the certificate

certificate = 0
making = threading.Lock()   # connections come in on other threads and must not find half a file

def context():
    with making:
        made = FOLDER / f"web-{certificate}.pem"
        if not made.exists():
            subprocess.run(["/usr/bin/openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "30", "-subj", f"/CN=fake-{certificate}.example",
                            "-keyout", made, "-out", str(made) + ".crt"], check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            with open(made, "a") as file:
                file.write(open(str(made) + ".crt").read())
        result = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        result.load_cert_chain(made)
        return result

secure, plain = Server(("127.0.0.1", 0), Handler), Server(("127.0.0.1", 0), Handler)
secure.name, plain.name = "https", "http"
context()
say(secure.server_port)
say(plain.server_port)
def listen():
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as udp:
        udp.bind(("127.0.0.1", secure.server_port))
        while True:
            say(f"udp {len(udp.recv(4096))} bytes")

threading.Thread(target=listen, daemon=True).start()
for server in (secure, plain):
    threading.Thread(target=server.serve_forever, daemon=True).start()
for command in sys.stdin:
    if command.strip() == "cert":
        certificate += 1
        context()
        say("another certificate")
    elif command.startswith("mark "):
        say(command.strip())
os._exit(0)
