#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
image="${PROXY_TEST_IMAGE:-corplink-3proxy-test:$$}"
if [ -z "${PROXY_TEST_IMAGE:-}" ]; then
    trap 'docker image rm "$image" >/dev/null 2>&1 || true' EXIT
    docker build -t "$image" "$repo_root"
fi

docker run --rm -i --network none --user nobody --entrypoint /bin/sh "$image" -ec '
    test ! -x /usr/local/bin/socks5
    test -z "$(command -v privoxy)"
    /opt/3proxy/3proxy /etc/3proxy/3proxy.cfg &
    exec python3 -
' <<'PY'
import http.client
import http.server
import socket
import struct
import threading
import time


class Echo(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(200)
        self.end_headers()
        blocked = {"forwarded", "via", "x-real-ip", "client-ip", "true-client-ip",
                   "x-client-ip", "x-cluster-client-ip", "x-proxy-id", "x-bluecoat-via"}
        for name in self.headers.keys():
            if name.lower() in blocked or name.lower().startswith("x-forwarded-"):
                self.wfile.write(b"proxy headers reached origin")
                return
        if self.headers.get("Authorization") != "Bearer test":
            self.wfile.write(b"authorization header missing")
            return
        if self.headers.get("Cookie") != "synthetic=1":
            self.wfile.write(b"cookie header missing")
            return
        self.wfile.write(b"proxy-ready")

    def log_message(self, *args):
        pass


def connect(port):
    for attempt in range(4):
        try:
            return socket.create_connection(("127.0.0.1", port), timeout=4)
        except ConnectionRefusedError:
            if attempt == 3:
                raise
            time.sleep(1)


def check_http(peer, request, expected_body=None):
    peer.sendall(request.encode("ascii"))
    response = http.client.HTTPResponse(peer)
    try:
        response.begin()
        if response.status != 200:
            raise RuntimeError(f"Unexpected HTTP status: {response.status}")
        if expected_body is not None and response.read() != expected_body:
            raise RuntimeError("Unexpected response body through proxy")
    finally:
        response.close()


with http.server.HTTPServer(("127.0.0.1", 0), Echo) as origin:
    threading.Thread(target=origin.serve_forever, daemon=True).start()
    host = f"127.0.0.1:{origin.server_port}"
    proxy_port = 8888
    request = (f"GET / HTTP/1.1\r\nHost: {host}\r\nConnection: close\r\n"
               "Authorization: Bearer test\r\nCookie: synthetic=1\r\n\r\n")
    with connect(proxy_port) as peer:
        headers = ("Forwarded: for=192.0.2.1\r\nfOrWaRdEd: for=192.0.2.2\r\n"
                   "Via: synthetic\r\nX-Forwarded-For: 192.0.2.3\r\n"
                   "X-Forwarded-Proto: http\r\nX-Real-IP: 192.0.2.4\r\n"
                   "Client-IP: 192.0.2.5\r\nTrue-Client-IP: 192.0.2.6\r\n"
                   "X-Client-IP: 192.0.2.7\r\nX-Cluster-Client-IP: 192.0.2.8\r\n"
                   "X-Proxy-ID: synthetic\r\nX-BlueCoat-Via: synthetic\r\n")
        proxied = request.replace("GET / ", f"GET http://{host}/ ")
        check_http(peer, proxied.replace("Authorization:", headers + "Authorization:"), b"proxy-ready")
    with connect(proxy_port) as peer:
        check_http(peer, f"CONNECT {host} HTTP/1.1\r\nHost: {host}\r\n\r\n")
        check_http(peer, request, b"proxy-ready")
    with connect(proxy_port) as peer, peer.makefile("rb") as reply:
        peer.sendall(b"\x05\x01\x00")
        if reply.read(2) != b"\x05\x00":
            raise RuntimeError("SOCKS5 negotiation failed")
        peer.sendall(b"\x05\x01\x00\x01" + socket.inet_aton("127.0.0.1")
                     + struct.pack("!H", origin.server_port))
        header = reply.read(4)
        if len(header) != 4 or header[:3] != b"\x05\x00\x00":
            raise RuntimeError(f"SOCKS5 CONNECT failed: {header!r}")
        address_length = {1: 4, 4: 16}.get(header[3])
        if address_length is None:
            raise RuntimeError(f"Unexpected SOCKS5 address type: {header[3]}")
        reply.read(address_length + 2)
        check_http(peer, request, b"proxy-ready")
    print("HTTP, CONNECT and SOCKS5: OK")
PY
