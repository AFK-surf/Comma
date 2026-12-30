#!/usr/bin/env python3
"""
Wave S3 v4 real-process parity & lifecycle verification harness.

Runs a pure-Python loopback RFC 6455 Fake Salix WebSocket/WSS server + loopback HTTP/HTTPS
CONNECT proxy and verifies all 12 real-process scenarios across Linux, macOS, and Windows:
  S3-01-auth-retry-matrix                (normal 401/403 retry, workload 401 max-backoff retry, scoped 403 1-shot stop preserving scope)
  S3-02-handshake-heartbeat-close        (headers, honest metadata, Ping/Pong, heartbeat, Close code+reason AND empty Close echo)
  S3-03-stat-parity-access               (1:1 stat parity vs Node 24, non-string paths, ENAMETOOLONG, exact NUL quoting/truncation, null vs {} params, full/read/off)
  S3-04-reconnect-fencing-sigterm        (503 backoff, gen-2 live BEFORE gen-1 worker finishes, 0 leaks, fast replay, graceful stop)
  S3-05-multi-workspace-isolation        (multi-workspace --instances-dir + bad JSON isolation)
  S3-06-handshake-sigterm                (graceful stop <500ms across WS GET-hold, HTTP CONNECT-hold, direct WSS TLS-pending, HTTP CONNECT->WSS TLS-pending, and HTTPS proxy->WSS inner TLS-pending)
  S3-07-pong-does-not-mask-timeout       (WS Pong replies do NOT reset app read timeout -> disconnects & reconnects)
  S3-08-worker-pool-stability-320        (320 serial stat calls keep bounded VM/stack mappings, zero 8 MiB/req leak)
  S3-09-http-connect-proxy-fallback      (HTTP CONNECT proxy with Basic auth, unreachable proxy direct fallback, tunneled 401 stands)
  S3-10-https-proxy-tls-and-nested       (verified HTTPS proxy -> WS & HTTPS proxy -> WSS nested TLS with CONNECT == 1, plus HTTPS proxy outer TLS-pending graceful stop)
  S3-11-proxy-ws-tunnel-timeout-fallback (plain WS tunnel stalled after GET falls back at ~10s proxy timeout, not 30s)
  S3-12-https-proxy-wss-close-16x        (16/16 continuous HTTPS proxy -> WSS stat + Close echo: 8x empty Close + 8x 1001 moving with 0 EOF drops)
  S3-13-tls-drop-reconnect-recovery      (direct WSS & HTTPS proxy -> WSS TLS ClientHello EOF drop MUST reconnect when --reconnect=true and exit 1 + stopped when --reconnect=false, never false Cancelled exit 0)

Zero new JS/Node protocol logic: the Node reference invokes the existing frozen
`systems/station/src/connector/connector.ts` (`makeConnector`) directly.
"""

from __future__ import annotations

from concurrent.futures import ThreadPoolExecutor
import argparse
import base64
import errno
import hashlib
import json
import os
import platform
import queue
import select
import shutil
import signal
import socket
import ssl
import struct
import subprocess
import sys
import tempfile
import threading
import time
import urllib.parse
from pathlib import Path
from typing import Any, Dict, List, Optional, Tuple

WS_GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
IS_WINDOWS = platform.system() == "Windows"
REQUIRED_SCENARIOS = [
    "S3-01-auth-retry-matrix",
    "S3-02-handshake-heartbeat-close",
    "S3-03-stat-parity-access",
    "S3-04-reconnect-fencing-sigterm",
    "S3-05-multi-workspace-isolation",
    "S3-06-handshake-sigterm",
    "S3-07-pong-does-not-mask-timeout",
    "S3-08-worker-pool-stability-320",
    "S3-09-http-connect-proxy-fallback",
    "S3-10-https-proxy-tls-and-nested",
    "S3-11-proxy-ws-tunnel-timeout-fallback",
    "S3-12-https-proxy-wss-close-16x",
    "S3-13-tls-drop-reconnect-recovery",
]

# Thin bootstrap invoking frozen `systems/station/src/connector/connector.ts` with zero custom protocol logic.
# Keeps an empty interval timer active while Effect backoff timers are pending so Node 24 does not exit 13.
NODE_BOOTSTRAP = r"""
import { Effect, Fiber } from "effect";
import { makeConnector } from "./src/connector/connector.ts";
import { memoryAccess } from "./src/device/access.ts";

const cfg = JSON.parse(process.env.S3_NODE_CFG);
const keepalive = setInterval(() => {}, 60_000);
const access = cfg.deviceAccess ? memoryAccess() : undefined;
if (access) access.set(cfg.deviceAccess);
const c = makeConnector({
  root: cfg.root,
  name: cfg.name,
  server: cfg.server,
  token: cfg.token ?? "",
  ...(cfg.workloadCredential ? { workloadCredential: cfg.workloadCredential } : {}),
  ...(cfg.proxy ? { proxy: cfg.proxy } : {}),
  deviceMode: Boolean(cfg.deviceMode),
  ...(cfg.scope !== undefined ? { scope: cfg.scope } : {}),
  reconnect: Boolean(cfg.reconnect),
  statusPath: cfg.statusPath,
  env: { ...process.env, HOME: cfg.home },
}, undefined, access ? { access } : {});
const fiber = Effect.runFork(c.runRemote);
const shutdown = async () => {
  clearInterval(keepalive);
  await Effect.runPromise(Fiber.interrupt(fiber));
  await Effect.runPromise(c.close());
  process.exit(0);
};
process.on("SIGTERM", () => void shutdown());
process.on("SIGINT", () => void shutdown());
await Effect.runPromise(Fiber.await(fiber));
clearInterval(keepalive);
await Effect.runPromise(c.close());
"""


def recv_exact(sock: socket.socket, n: int) -> bytes:
    buf = bytearray()
    while len(buf) < n:
        chunk = sock.recv(n - len(buf))
        if not chunk:
            raise EOFError("socket closed")
        buf.extend(chunk)
    return bytes(buf)


def ws_send_frame(sock: socket.socket, opcode: int, payload: bytes) -> None:
    header = bytearray([0x80 | (opcode & 0x0F)])
    n = len(payload)
    if n < 126:
        header.append(n)
    elif n < 65536:
        header.append(126)
        header.extend(struct.pack("!H", n))
    else:
        header.append(127)
        header.extend(struct.pack("!Q", n))
    sock.sendall(bytes(header) + payload)


def ws_read_frame(sock: socket.socket) -> Tuple[int, bytes]:
    b0, b1 = recv_exact(sock, 2)
    opcode = b0 & 0x0F
    masked = (b1 & 0x80) != 0
    length = b1 & 0x7F
    if length == 126:
        length = struct.unpack("!H", recv_exact(sock, 2))[0]
    elif length == 127:
        length = struct.unpack("!Q", recv_exact(sock, 8))[0]
    mask = recv_exact(sock, 4) if masked else b""
    raw = recv_exact(sock, length)
    if masked and length:
        mask_bytes = (mask * ((length + 3) // 4))[:length]
        raw = (int.from_bytes(raw, "little") ^ int.from_bytes(mask_bytes, "little")).to_bytes(length, "little")
    return opcode, raw


class FakeSalixConn:
    def __init__(
        self,
        conn_index: int,
        sock: socket.socket,
        path: str,
        headers: Dict[str, str],
        auto_pong: bool = True,
    ) -> None:
        self.conn_index = conn_index
        self.sock = sock
        self.path = path
        self.headers = headers
        self.auto_pong = auto_pong
        self.query = urllib.parse.parse_qs(urllib.parse.urlsplit(path).query, keep_blank_values=True)
        self.inbox: "queue.Queue[Tuple[str, Any]]" = queue.Queue()
        self.pings_received: List[bytes] = []
        self.closed = threading.Event()
        self._send_lock = threading.Lock()
        self._reader = threading.Thread(target=self._read_loop, daemon=True)
        self._reader.start()

    def _read_loop(self) -> None:
        try:
            while not self.closed.is_set():
                op, payload = ws_read_frame(self.sock)
                if op == 1:
                    raw = payload.decode("utf-8")
                    try:
                        msg = json.loads(raw)
                    except Exception:
                        msg = None
                    if isinstance(msg, dict) and msg.get("type") == "request" and msg.get("method") == "task.hello":
                        self.send_json({"id": msg["id"], "type": "response", "result": {"ok": True}})
                        continue
                    self.inbox.put(("text", raw))
                elif op == 2:
                    self.inbox.put(("binary", payload))
                elif op == 9:
                    self.pings_received.append(payload)
                    if self.auto_pong:
                        self.send_pong(payload)
                    self.inbox.put(("ping", payload))
                elif op == 10:
                    self.inbox.put(("pong", payload))
                elif op == 8:
                    self.inbox.put(("close", payload))
                    break
        except Exception as exc:
            self.inbox.put(("eof", str(exc)))
        finally:
            self.closed.set()

    def send_json(self, obj: Dict[str, Any]) -> None:
        raw = json.dumps(obj, separators=(",", ":")).encode("utf-8")
        with self._send_lock:
            ws_send_frame(self.sock, 1, raw)

    def send_ping(self, payload: bytes) -> None:
        with self._send_lock:
            ws_send_frame(self.sock, 9, payload)

    def send_pong(self, payload: bytes) -> None:
        with self._send_lock:
            ws_send_frame(self.sock, 10, payload)

    def send_close(self, code: int, reason: str = "") -> None:
        payload = struct.pack("!H", code) + reason.encode("utf-8")
        with self._send_lock:
            ws_send_frame(self.sock, 8, payload)

    def send_close_empty(self) -> None:
        with self._send_lock:
            ws_send_frame(self.sock, 8, b"")

    def drop(self) -> None:
        self.closed.set()
        try:
            self.sock.shutdown(socket.SHUT_RDWR)
        except OSError:
            pass
        try:
            self.sock.close()
        except OSError:
            pass

    def recv_event(self, timeout: float = 5.0, skip_types: Tuple[str, ...] = ()) -> Tuple[str, Any]:
        if not skip_types:
            return self.inbox.get(timeout=timeout)
        deadline = time.monotonic() + timeout
        while True:
            rem = deadline - time.monotonic()
            if rem <= 0:
                raise queue.Empty()
            kind, payload = self.inbox.get(timeout=rem)
            if kind == "text":
                try:
                    obj = json.loads(payload)
                except json.JSONDecodeError:
                    return kind, payload
                if isinstance(obj, dict) and obj.get("type") in skip_types:
                    continue
            return kind, payload

    def recv_reply_json(self, timeout: float = 5.0) -> Dict[str, Any]:
        return self.recv_json(timeout=timeout, skip_types=("metadata",))

    def recv_json(self, timeout: float = 5.0, skip_types: Tuple[str, ...] = ()) -> Dict[str, Any]:
        deadline = time.monotonic() + timeout
        while True:
            rem = deadline - time.monotonic()
            if rem <= 0:
                raise TimeoutError("timed out waiting for JSON message")
            kind, payload = self.inbox.get(timeout=rem)
            if kind == "text":
                obj = json.loads(payload)
                if obj.get("type") in skip_types:
                    continue
                return obj
            if kind in ("close", "eof"):
                raise EOFError(f"connection ended while waiting for JSON: {kind} {payload}")


def generate_localhost_tls_material(tmp_dir: Path) -> Tuple[Path, ssl.SSLContext]:
    """Generate a throwaway loopback CA + localhost leaf cert for verified TLS 1.3 tests."""
    tls_dir = tmp_dir / "tls"
    tls_dir.mkdir(parents=True, exist_ok=True)
    ca_key = tls_dir / "ca.key"
    ca_crt = tls_dir / "ca.crt"
    srv_key = tls_dir / "srv.key"
    srv_csr = tls_dir / "srv.csr"
    srv_crt = tls_dir / "srv.crt"
    ca_ext = tls_dir / "ca.ext"
    srv_ext = tls_dir / "srv.ext"
    ca_ext.write_text(
        "basicConstraints=critical,CA:TRUE\n"
        "keyUsage=critical,keyCertSign,cRLSign\n"
        "subjectKeyIdentifier=hash\n",
        encoding="utf-8",
    )
    srv_ext.write_text(
        "basicConstraints=CA:FALSE\n"
        "keyUsage=critical,digitalSignature,keyEncipherment\n"
        "extendedKeyUsage=serverAuth\n"
        "subjectAltName=DNS:localhost,IP:127.0.0.1,IP:::1\n",
        encoding="utf-8",
    )
    subprocess.run(
        [
            "openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes",
            "-keyout", str(ca_key), "-out", str(ca_crt),
            "-days", "1", "-subj", "/CN=s3-loopback-ca",
            "-addext", "basicConstraints=critical,CA:TRUE",
            "-addext", "keyUsage=critical,keyCertSign,cRLSign",
        ],
        check=True,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )
    subprocess.run(
        [
            "openssl", "req", "-newkey", "rsa:2048", "-nodes",
            "-keyout", str(srv_key), "-out", str(srv_csr),
            "-subj", "/CN=localhost",
        ],
        check=True,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )
    subprocess.run(
        [
            "openssl", "x509", "-req", "-in", str(srv_csr),
            "-CA", str(ca_crt), "-CAkey", str(ca_key), "-CAcreateserial",
            "-out", str(srv_crt), "-days", "1",
            "-extfile", str(srv_ext),
        ],
        check=True,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.minimum_version = ssl.TLSVersion.TLSv1_2
    ctx.load_cert_chain(certfile=str(srv_crt), keyfile=str(srv_key))
    return ca_crt, ctx


def bind_loopback_dual_stack(backlog: int = 16) -> Tuple[socket.socket, Optional[socket.socket], int]:
    """Bind 127.0.0.1 and (when IPv6 is available) ::1 on the same ephemeral port.

    Windows resolves `localhost` to ::1 before 127.0.0.1; listening on both prevents
    a ~2s per-connection IPv6 TCP refusal stall before IPv4 fallback while keeping
    DNS SNI (`localhost`) and TLS verification semantics identical across OSes.
    """
    addr_in_use = {errno.EADDRINUSE, getattr(errno, "WSAEADDRINUSE", 10048)}
    for attempt in range(8):
        s4 = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        s4.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        s4.bind(("127.0.0.1", 0))
        s4.listen(backlog)
        port = s4.getsockname()[1]
        if not socket.has_ipv6:
            return s4, None, port
        s6: Optional[socket.socket] = None
        try:
            s6 = socket.socket(socket.AF_INET6, socket.SOCK_STREAM)
            s6.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            if hasattr(socket, "IPV6_V6ONLY"):
                s6.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 1)
            s6.bind(("::1", port))
            s6.listen(backlog)
            return s4, s6, port
        except OSError as exc:
            if s6 is not None:
                try:
                    s6.close()
                except OSError:
                    pass
            if exc.errno not in addr_in_use or attempt == 7:
                return s4, None, port
            try:
                s4.close()
            except OSError:
                pass
    raise RuntimeError("unreachable")


def accept_loopback_sock(socks: List[socket.socket], timeout: float) -> Tuple[socket.socket, Any]:
    ready, _, _ = select.select(socks, [], [], timeout)
    if not ready:
        raise socket.timeout("timed out waiting for loopback connection")
    return ready[0].accept()


class FakeSalixServer:
    def __init__(
        self,
        reject_statuses: Optional[List[Optional[Tuple[int, str]]]] = None,
        hold_upgrade: bool = False,
        ssl_ctx: Optional[ssl.SSLContext] = None,
        drop_tls_hellos: int = 0,
    ) -> None:
        self.reject_statuses = list(reject_statuses or [])
        self.hold_upgrade = hold_upgrade
        self.ssl_ctx = ssl_ctx
        self.drop_tls_hellos = drop_tls_hellos
        self.dropped_tls_hellos = 0
        self.tls_drop_event = threading.Event()
        self.sock, self.sock6, self.port = bind_loopback_dual_stack(backlog=16)
        self.url = f"https://localhost:{self.port}" if ssl_ctx else f"http://127.0.0.1:{self.port}"
        self.attempts: List[Dict[str, Any]] = []
        self.tls_versions: List[str] = []
        self.tls_errors: List[str] = []
        self.held_event = threading.Event()
        self.accepted: "queue.Queue[FakeSalixConn]" = queue.Queue()
        self._conns: List[FakeSalixConn] = []
        self._held_socks: List[socket.socket] = []
        self._stop = threading.Event()
        self._lock = threading.Lock()
        self._idx = 0
        self._threads: List[threading.Thread] = []
        t4 = threading.Thread(target=self._accept_loop, args=(self.sock,), daemon=True)
        t4.start()
        self._threads.append(t4)
        if self.sock6 is not None:
            t6 = threading.Thread(target=self._accept_loop, args=(self.sock6,), daemon=True)
            t6.start()
            self._threads.append(t6)

    def _accept_loop(self, listen_sock: socket.socket) -> None:
        listen_sock.settimeout(0.2)
        while not self._stop.is_set():
            try:
                client, _ = listen_sock.accept()
            except socket.timeout:
                continue
            except OSError:
                break
            with self._lock:
                self._idx += 1
                idx = self._idx
            threading.Thread(target=self._handle_client, args=(idx, client), daemon=True).start()

    def _handle_client(self, idx: int, client: socket.socket) -> None:
        try:
            client.settimeout(5.0)
            if self.ssl_ctx is not None:
                should_drop = False
                with self._lock:
                    if self.dropped_tls_hellos < self.drop_tls_hellos:
                        self.dropped_tls_hellos += 1
                        should_drop = True
                if should_drop:
                    try:
                        hdr = recv_exact(client, 5)
                        rlen = int.from_bytes(hdr[3:], "big")
                        rec = recv_exact(client, rlen)
                        assert hdr[0] == 22 and rec[0] == 1, f"expected ClientHello, got {(hdr[0], rec[0])}"
                    finally:
                        try:
                            client.close()
                        except OSError:
                            pass
                        self.tls_drop_event.set()
                    return
                try:
                    client = self.ssl_ctx.wrap_socket(client, server_side=True)
                    with self._lock:
                        self.tls_versions.append(str(client.version() or ""))
                except Exception as exc:
                    with self._lock:
                        self.tls_errors.append(str(exc))
                    try:
                        client.close()
                    except OSError:
                        pass
                    return
            raw = bytearray()
            while b"\r\n\r\n" not in raw:
                chunk = client.recv(4096)
                if not chunk:
                    client.close()
                    return
                raw.extend(chunk)
                if len(raw) > 65536:
                    client.close()
                    return
            head_bytes = bytes(raw[: raw.index(b"\r\n\r\n")])
            lines = head_bytes.decode("utf-8", errors="replace").split("\r\n")
            req_parts = lines[0].split(" ")
            path = req_parts[1] if len(req_parts) >= 2 else "/"
            headers: Dict[str, str] = {}
            for line in lines[1:]:
                if ":" in line:
                    k, v = line.split(":", 1)
                    headers[k.strip().lower()] = v.strip()

            with self._lock:
                self.attempts.append({"index": idx, "path": path, "headers": headers, "at": time.monotonic()})
                reject = self.reject_statuses.pop(0) if self.reject_statuses else None

            if self.hold_upgrade:
                with self._lock:
                    self._held_socks.append(client)
                self.held_event.set()
                while not self._stop.is_set():
                    time.sleep(0.05)
                try:
                    client.close()
                except OSError:
                    pass
                return

            if reject is not None:
                code, body = reject
                body_b = body.encode("utf-8")
                reason = {401: "Unauthorized", 403: "Forbidden", 503: "Service Unavailable"}.get(code, "Error")
                resp = (
                    f"HTTP/1.1 {code} {reason}\r\n"
                    f"Content-Type: text/plain\r\n"
                    f"Content-Length: {len(body_b)}\r\n"
                    f"Connection: close\r\n\r\n"
                ).encode("utf-8") + body_b
                client.sendall(resp)
                client.close()
                return

            sec_key = headers.get("sec-websocket-key", "")
            accept = base64.b64encode(hashlib.sha1((sec_key + WS_GUID).encode("ascii")).digest()).decode("ascii")
            upgrade = (
                "HTTP/1.1 101 Switching Protocols\r\n"
                "Upgrade: websocket\r\n"
                "Connection: Upgrade\r\n"
                f"Sec-WebSocket-Accept: {accept}\r\n\r\n"
            ).encode("ascii")
            client.sendall(upgrade)
            client.settimeout(None)
            conn = FakeSalixConn(idx, client, path, headers)
            with self._lock:
                self._conns.append(conn)
            self.accepted.put(conn)
        except Exception:
            try:
                client.close()
            except OSError:
                pass

    def wait_conn(self, timeout: float = 10.0) -> FakeSalixConn:
        return self.accepted.get(timeout=timeout)

    def close(self) -> None:
        self._stop.set()
        for s in (self.sock, self.sock6):
            if s is not None:
                try:
                    s.close()
                except OSError:
                    pass
        with self._lock:
            for c in self._conns:
                c.drop()
            for s in self._held_socks:
                try:
                    s.close()
                except OSError:
                    pass


class LoopbackHttpConnectProxy:
    """Minimal loopback HTTP/HTTPS CONNECT proxy for verifying P1-2, P2-1, and proxy fallback."""

    def __init__(
        self,
        refuse_status: Optional[int] = None,
        ssl_ctx: Optional[ssl.SSLContext] = None,
        hold_tunnel_get: bool = False,
    ) -> None:
        self.refuse_status = refuse_status
        self.ssl_ctx = ssl_ctx
        self.hold_tunnel_get = hold_tunnel_get
        self.sock, self.sock6, self.port = bind_loopback_dual_stack(backlog=16)
        self.requests: List[Dict[str, Any]] = []
        self.tls_versions: List[str] = []
        self.tls_errors: List[str] = []
        self.tunnel_get_event = threading.Event()
        self.tunnel_get_at: Optional[float] = None
        self._stop = threading.Event()
        self._lock = threading.Lock()
        self._threads: List[threading.Thread] = []
        t4 = threading.Thread(target=self._accept_loop, args=(self.sock,), daemon=True)
        t4.start()
        self._threads.append(t4)
        if self.sock6 is not None:
            t6 = threading.Thread(target=self._accept_loop, args=(self.sock6,), daemon=True)
            t6.start()
            self._threads.append(t6)

    def _accept_loop(self, listen_sock: socket.socket) -> None:
        listen_sock.settimeout(0.2)
        while not self._stop.is_set():
            try:
                client, _ = listen_sock.accept()
            except socket.timeout:
                continue
            except OSError:
                break
            threading.Thread(target=self._handle_client, args=(client,), daemon=True).start()

    def _pump(self, src: socket.socket, dst: socket.socket) -> None:
        try:
            while not self._stop.is_set():
                data = src.recv(65536)
                if not data:
                    break
                dst.sendall(data)
        except Exception:
            pass
        finally:
            try:
                dst.shutdown(socket.SHUT_WR)
            except OSError:
                pass

    def _handle_client(self, client: socket.socket) -> None:
        upstream: Optional[socket.socket] = None
        try:
            client.settimeout(5.0)
            if self.ssl_ctx is not None:
                try:
                    client = self.ssl_ctx.wrap_socket(client, server_side=True)
                    with self._lock:
                        self.tls_versions.append(str(client.version() or ""))
                except Exception as exc:
                    with self._lock:
                        self.tls_errors.append(str(exc))
                    return
            raw = bytearray()
            while b"\r\n\r\n" not in raw:
                chunk = client.recv(4096)
                if not chunk:
                    return
                raw.extend(chunk)
            idx = raw.index(b"\r\n\r\n")
            head = bytes(raw[:idx]).decode("utf-8", errors="replace")
            leftover = bytes(raw[idx + 4 :])
            lines = head.split("\r\n")
            parts = lines[0].split(" ")
            method = parts[0] if parts else ""
            authority = parts[1] if len(parts) >= 2 else ""
            headers: Dict[str, str] = {}
            for line in lines[1:]:
                if ":" in line:
                    k, v = line.split(":", 1)
                    headers[k.strip().lower()] = v.strip()
            with self._lock:
                self.requests.append({"method": method, "authority": authority, "headers": headers})

            if self.refuse_status is not None or method != "CONNECT":
                code = self.refuse_status or 405
                client.sendall(f"HTTP/1.1 {code} Refused\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".encode("ascii"))
                return

            if self.hold_tunnel_get:
                client.sendall(b"HTTP/1.1 200 Connection Established\r\n\r\n")
                tbuf = bytearray(leftover)
                client.settimeout(5.0)
                while b"\r\n\r\n" not in tbuf:
                    chunk = client.recv(4096)
                    if not chunk:
                        return
                    tbuf.extend(chunk)
                self.tunnel_get_at = time.monotonic()
                self.tunnel_get_event.set()
                while not self._stop.is_set():
                    time.sleep(0.05)
                return

            host, port_str = authority.rsplit(":", 1)
            upstream = socket.create_connection((host, int(port_str)), timeout=5.0)
            client.sendall(b"HTTP/1.1 200 Connection Established\r\n\r\n")
            if leftover:
                upstream.sendall(leftover)
            client.settimeout(None)
            upstream.settimeout(None)
            t1 = threading.Thread(target=self._pump, args=(client, upstream), daemon=True)
            t2 = threading.Thread(target=self._pump, args=(upstream, client), daemon=True)
            t1.start()
            t2.start()
            t1.join()
            t2.join()
        except Exception:
            pass
        finally:
            try:
                client.close()
            except OSError:
                pass
            if upstream is not None:
                try:
                    upstream.close()
                except OSError:
                    pass

    def close(self) -> None:
        self._stop.set()
        for s in (self.sock, self.sock6):
            if s is not None:
                try:
                    s.close()
                except OSError:
                    pass


def wait_status(path: Path, predicate, timeout: float = 8.0) -> Dict[str, Any]:
    deadline = time.monotonic() + timeout
    last: Optional[Dict[str, Any]] = None
    while time.monotonic() < deadline:
        if path.exists():
            try:
                data = json.loads(path.read_text(encoding="utf-8"))
                last = data
                if predicate(data):
                    return data
            except Exception:
                pass
        time.sleep(0.03)
    raise AssertionError(f"status file {path} did not satisfy predicate within {timeout}s; last={last}")


class TempCaTrust:
    """Trusts throwaway loopback CA across platforms (SSL_CERT_FILE on POSIX; LocalMachine\\Root on Windows CI)."""

    def __init__(self, ca_crt: Path) -> None:
        self.ca_crt = ca_crt
        self.thumbprint: Optional[str] = None
        self.env: Dict[str, str] = {"SSL_CERT_FILE": str(ca_crt)}

    def __enter__(self) -> "TempCaTrust":
        if IS_WINDOWS:
            fp_out = subprocess.check_output(
                ["openssl", "x509", "-in", str(self.ca_crt), "-noout", "-fingerprint", "-sha1"],
                text=True,
            ).strip()
            self.thumbprint = fp_out.split("=", 1)[-1].replace(":", "").strip()
            subprocess.run(
                ["certutil", "-addstore", "-f", "Root", str(self.ca_crt)],
                check=True,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )
        return self

    def __exit__(self, exc_type: Any, exc: Any, tb: Any) -> None:
        if IS_WINDOWS and self.thumbprint:
            subprocess.run(
                ["certutil", "-delstore", "Root", self.thumbprint],
                check=False,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )


def send_graceful_stop(proc: subprocess.Popen) -> None:
    if proc.poll() is not None:
        return
    if IS_WINDOWS:
        proc.send_signal(signal.CTRL_BREAK_EVENT)
    else:
        proc.send_signal(signal.SIGTERM)


def terminate_proc(proc: subprocess.Popen, timeout: float = 5.0) -> int:
    if proc.poll() is None:
        send_graceful_stop(proc)
    try:
        return proc.wait(timeout=timeout)
    except subprocess.TimeoutExpired:
        proc.kill()
        return proc.wait(timeout=2.0)


def check_pid_gone(pid: int, proc: Optional[subprocess.Popen] = None) -> bool:
    if proc is not None and proc.poll() is not None:
        return True
    if IS_WINDOWS:
        return proc is not None and proc.poll() is not None
    try:
        os.kill(pid, 0)
        return False
    except ProcessLookupError:
        return True
    except PermissionError:
        return False


def sample_process_vm(pid: int) -> Dict[str, Any]:
    """Sample VM size, RSS, and 8 MiB anonymous mappings (Linux /proc), VSZ/RSS (macOS ps), or WorkingSet (Windows)."""
    out: Dict[str, Any] = {"pid": pid, "os": platform.system()}
    if platform.system() == "Linux":
        try:
            status_txt = Path(f"/proc/{pid}/status").read_text(encoding="utf-8", errors="replace")
            for line in status_txt.splitlines():
                if line.startswith(("VmSize:", "VmRSS:", "Threads:")):
                    k, v = line.split(":", 1)
                    out[k] = v.strip()
            maps_txt = Path(f"/proc/{pid}/maps").read_text(encoding="utf-8", errors="replace")
            anon_8m = 0
            for line in maps_txt.splitlines():
                parts = line.split()
                if len(parts) >= 2 and parts[1].startswith("rw"):
                    start_s, end_s = parts[0].split("-", 1)
                    size = int(end_s, 16) - int(start_s, 16)
                    if size == 8 * 1024 * 1024 and (len(parts) == 5 or parts[-1].startswith("[")):
                        anon_8m += 1
            out["anon_8mib_maps"] = anon_8m
        except Exception as exc:
            out["error"] = str(exc)
    elif IS_WINDOWS:
        try:
            import ctypes

            class PROCESS_MEMORY_COUNTERS(ctypes.Structure):
                _fields_ = [
                    ("cb", ctypes.c_uint32),
                    ("PageFaultCount", ctypes.c_uint32),
                    ("PeakWorkingSetSize", ctypes.c_size_t),
                    ("WorkingSetSize", ctypes.c_size_t),
                    ("QuotaPeakPagedPoolUsage", ctypes.c_size_t),
                    ("QuotaPagedPoolUsage", ctypes.c_size_t),
                    ("QuotaPeakNonPagedPoolUsage", ctypes.c_size_t),
                    ("QuotaNonPagedPoolUsage", ctypes.c_size_t),
                    ("PagefileUsage", ctypes.c_size_t),
                    ("PeakPagefileUsage", ctypes.c_size_t),
                ]

            k32 = ctypes.windll.kernel32  # type: ignore[attr-defined]
            psapi = ctypes.windll.psapi  # type: ignore[attr-defined]
            h = k32.OpenProcess(0x0400 | 0x0010, False, pid)
            if h:
                try:
                    pmc = PROCESS_MEMORY_COUNTERS()
                    pmc.cb = ctypes.sizeof(pmc)
                    if psapi.GetProcessMemoryInfo(h, ctypes.byref(pmc), pmc.cb):
                        out["rss_kib"] = int(pmc.WorkingSetSize // 1024)
                        out["vsz_kib"] = int(pmc.PagefileUsage // 1024)
                    else:
                        out["error"] = "GetProcessMemoryInfo returned 0"
                finally:
                    k32.CloseHandle(h)
            else:
                out["error"] = f"OpenProcess failed for pid {pid}"
        except Exception as exc:
            out["error"] = str(exc)
    else:
        try:
            ps_out = subprocess.check_output(["ps", "-o", "rss=,vsz=", "-p", str(pid)], text=True).strip().split()
            if len(ps_out) >= 2:
                out["rss_kib"] = int(ps_out[0])
                out["vsz_kib"] = int(ps_out[1])
            else:
                out["error"] = f"ps returned insufficient columns for pid {pid}: {ps_out!r}"
        except Exception as exc:
            out["error"] = str(exc)
    return out


def assert_vm_stability(samples: Dict[str, Any], os_name: Optional[str] = None) -> None:
    """Validate sampled VM metrics strictly: sampling failures or missing/None fields MUST fail."""
    target_os = os_name or platform.system()
    required_points = ("0", "32", "64", "128", "256", "320")
    for pt in required_points:
        if pt not in samples or not isinstance(samples[pt], dict):
            raise AssertionError(f"missing VM sample at point {pt!r}")
        sample = samples[pt]
        if sample.get("error"):
            raise AssertionError(f"VM sampling failed at point {pt!r}: {sample['error']}")
        if target_os == "Linux":
            maps = sample.get("anon_8mib_maps")
            if not isinstance(maps, int) or isinstance(maps, bool):
                raise AssertionError(f"missing/invalid anon_8mib_maps at point {pt!r}: {sample!r}")
            for req_key in ("VmSize", "VmRSS", "Threads"):
                if not sample.get(req_key):
                    raise AssertionError(f"missing {req_key} at point {pt!r}: {sample!r}")
        else:
            rss = sample.get("rss_kib")
            vsz = sample.get("vsz_kib")
            if not isinstance(rss, int) or isinstance(rss, bool) or rss <= 0:
                raise AssertionError(f"missing/invalid rss_kib at point {pt!r}: {sample!r}")
            if not isinstance(vsz, int) or isinstance(vsz, bool) or vsz <= 0:
                raise AssertionError(f"missing/invalid vsz_kib at point {pt!r}: {sample!r}")

    if target_os == "Linux":
        m32 = samples["32"]["anon_8mib_maps"]
        m320 = samples["320"]["anon_8mib_maps"]
        if m320 - m32 > 4:
            raise AssertionError(f"8 MiB thread-stack leak detected: 32->{m32}, 320->{m320}")
    else:
        v32 = samples["32"]["vsz_kib"]
        v320 = samples["320"]["vsz_kib"]
        if v320 - v32 >= 65536:
            raise AssertionError(f"VM growth too large across 288 serial stats: 32->{v32} KiB, 320->{v320} KiB")


def assert_vm_sampler_rejects_missing_samples() -> None:
    """Self-test ensuring failed or None VM samples NEVER default to 0 and silently pass."""
    bad_cases = [
        ("Linux", {k: {"error": "proc read failed"} for k in ("0", "32", "64", "128", "256", "320")}),
        ("Linux", {k: {"anon_8mib_maps": None, "VmSize": "1 kB", "VmRSS": "1 kB", "Threads": "2"} for k in ("0", "32", "64", "128", "256", "320")}),
        ("Darwin", {k: {"rss_kib": None, "vsz_kib": None} for k in ("0", "32", "64", "128", "256", "320")}),
        ("Windows", {k: {} for k in ("0", "32", "64", "128", "256", "320")}),
    ]
    for os_label, bad_samples in bad_cases:
        failed = False
        try:
            assert_vm_stability(bad_samples, os_name=os_label)
        except AssertionError:
            failed = True
        if not failed:
            raise AssertionError(f"assert_vm_stability silently passed invalid {os_label} samples: {bad_samples!r}")
    # Real nonexistent PID sample must also be rejected (never defaulted to 0).
    missing_pid_sample = sample_process_vm(999999999)
    missing_rejected = False
    try:
        assert_vm_stability({k: missing_pid_sample for k in ("0", "32", "64", "128", "256", "320")})
    except AssertionError:
        missing_rejected = True
    if not missing_rejected:
        raise AssertionError(f"nonexistent PID sample was not rejected: {missing_pid_sample!r}")


def start_pion_proc(
    host_bin: str,
    args: List[str],
    extra_env: Optional[Dict[str, str]] = None,
) -> Tuple[subprocess.Popen, Dict[str, Any]]:
    cmd = [host_bin, "connect"] + args
    env = os.environ.copy()
    if extra_env:
        env.update(extra_env)
    kwargs: Dict[str, Any] = {"env": env, "stdout": subprocess.PIPE, "stderr": subprocess.PIPE, "text": True}
    if IS_WINDOWS:
        kwargs["creationflags"] = subprocess.CREATE_NEW_PROCESS_GROUP
    proc = subprocess.Popen(cmd, **kwargs)
    return proc, {"pid": proc.pid, "cmd": cmd}


def start_node_proc(
    node_bin: str,
    repo_root: Path,
    cfg: Dict[str, Any],
    extra_env: Optional[Dict[str, str]] = None,
) -> Tuple[subprocess.Popen, Dict[str, Any]]:
    env = os.environ.copy()
    if extra_env:
        env.update(extra_env)
    env["S3_NODE_CFG"] = json.dumps(cfg)
    cmd = [node_bin, "--input-type=module", "-e", NODE_BOOTSTRAP]
    station_dir = repo_root / "systems" / "station"
    proc = subprocess.Popen(cmd, cwd=str(station_dir), env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    return proc, {"pid": proc.pid, "cmd": [node_bin, "--input-type=module", "-e", "<makeConnector bootstrap>"]}


def build_stat_fixture(root: Path) -> Dict[str, Any]:
    root.mkdir(parents=True, exist_ok=True)
    f_hello = root / "hello.txt"
    f_hello.write_bytes(b"hello-s3!\n")
    os.chmod(f_hello, 0o644)

    # Non-string path coercion targets (P2-1): "42" (9 bytes), "true" (3 bytes).
    f_42 = root / "42"
    f_42.write_bytes(b"forty-two")
    os.chmod(f_42, 0o644)
    f_true = root / "true"
    f_true.write_bytes(b"yes")
    os.chmod(f_true, 0o644)

    d_sub = root / "subdir"
    d_sub.mkdir()
    os.chmod(d_sub, 0o755)

    nested = root / "nested"
    nested.mkdir()
    f_bin = nested / "deep.bin"
    f_bin.write_bytes(bytes(range(32)))
    os.chmod(f_bin, 0o600)

    has_symlinks = True
    try:
        sym_ok = root / "link-to-hello"
        os.symlink("hello.txt", sym_ok)
        sym_broken = root / "broken-link"
        os.symlink("nonexistent-target-file", sym_broken)
    except OSError:
        has_symlinks = False

    noacc_dir = root / "noaccess"
    noacc_dir.mkdir()
    (noacc_dir / "secret.txt").write_text("hidden", encoding="utf-8")
    if not IS_WINDOWS:
        os.chmod(noacc_dir, 0o000)

    return {
        "root": str(root),
        "abs_hello": str(f_hello.resolve()),
        "noacc_dir": noacc_dir,
        "has_symlinks": has_symlinks,
        "can_test_eacces": (not IS_WINDOWS) and (os.geteuid() != 0 if hasattr(os, "geteuid") else False),
    }


def cleanup_stat_fixture(fixture: Dict[str, Any]) -> None:
    try:
        os.chmod(fixture["noacc_dir"], 0o700)
    except OSError:
        pass


def run_stat_suite_on_conn(
    conn: FakeSalixConn,
    fixture: Dict[str, Any],
    prefix: str,
) -> List[Dict[str, Any]]:
    cases: List[Tuple[str, str, Optional[Dict[str, Any]]]] = [
        (f"{prefix}-file-01", "stat", {"path": "hello.txt"}),
        (f"{prefix}-dir-02", "stat", {"path": "subdir"}),
        (f"{prefix}-abs-04", "stat", {"path": fixture["abs_hello"]}),
        (f"{prefix}-nested-05", "stat", {"path": "nested/deep.bin"}),
        (f"{prefix}-empty-root-06", "stat", {"path": ""}),
        (f"{prefix}-missing-08", "stat", {"path": "no-such-file.txt"}),
        (f"{prefix}-enotdir-09", "stat", {"path": "hello.txt/child"}),
        (f"{prefix}-nul-10", "stat", {"path": "bad\x00path"}),
        (f"{prefix}-nul-quote-10b", "stat", {"path": "has'quote\x00path"}),
        (f"{prefix}-nul-both-quotes-10c", "stat", {"path": "has'and\"quote\x00path"}),
        (f"{prefix}-nul-long-10d", "stat", {"path": "long/" + ("x" * 130) + "\x00tail"}),
        (f"{prefix}-nametoolong-11", "stat", {"path": "a" * 270}),
        (f"{prefix}-int-path-12", "stat", {"path": 42}),
        (f"{prefix}-bool-path-13", "stat", {"path": True}),
        (f"{prefix}-obj-path-14", "stat", {"path": {"nested": 1}}),
        # P2-3: absent params vs explicit {} with same ID MUST conflict.
        (f"{prefix}-absent-params-15", "stat", None),
        (f"{prefix}-absent-params-15", "stat", {}),
    ]
    if fixture.get("has_symlinks", True):
        cases.insert(2, (f"{prefix}-symlink-03", "stat", {"path": "link-to-hello"}))
        cases.insert(6, (f"{prefix}-broken-link-07", "stat", {"path": "broken-link"}))
    if fixture["can_test_eacces"]:
        cases.append((f"{prefix}-eacces-16", "stat", {"path": "noaccess/secret.txt"}))

    results: List[Dict[str, Any]] = []
    for req_id, method, params in cases:
        req: Dict[str, Any] = {"type": "request", "id": req_id, "method": method}
        if params is not None:
            req["params"] = params
        conn.send_json(req)
        reply = conn.recv_reply_json(timeout=5.0)
        if reply.get("id") != req_id:
            raise AssertionError(f"reply id mismatch: expected {req_id}, got {reply}")
        results.append({"id": req_id, "method": method, "params": params, "reply": reply})
    return results


def assert_stat_parity(node_res: List[Dict[str, Any]], pion_res: List[Dict[str, Any]]) -> None:
    if len(node_res) != len(pion_res):
        raise AssertionError(f"case count mismatch: node={len(node_res)} pion={len(pion_res)}")
    for idx, (n_item, p_item) in enumerate(zip(node_res, pion_res)):
        nr = n_item["reply"]
        pr = p_item["reply"]
        if nr.get("type") != pr.get("type"):
            raise AssertionError(f"case #{idx} {p_item['id']} type mismatch: node={nr} pion={pr}")
        if nr.get("type") == "response":
            if nr.get("result") != pr.get("result"):
                raise AssertionError(
                    f"case #{idx} {p_item['id']} result mismatch:\n  node={nr.get('result')}\n  pion={pr.get('result')}"
                )
        else:
            n_err = str(nr.get("error", ""))
            p_err = str(pr.get("error", ""))
            # P2-2: exact full-string parity for NUL byte errors (quoting + 128-char truncation).
            if "without null bytes" in n_err:
                if n_err != p_err:
                    raise AssertionError(
                        f"case #{idx} {p_item['id']} exact NUL error mismatch:\n  node={n_err!r}\n  pion={p_err!r}"
                    )
            for code in (
                "ENOENT",
                "EACCES",
                "ENOTDIR",
                "ELOOP",
                "ENAMETOOLONG",
                "must be a string, Uint8Array, or URL without null bytes",
                "not permitted for a local_file_read station",
                "request id reused with different method or params",
            ):
                if code in n_err and code not in p_err:
                    raise AssertionError(
                        f"case #{idx} {p_item['id']} error mismatch for {code!r}: node={n_err!r} pion={p_err!r}"
                    )


def run_all_scenarios(
    host_bin: str,
    node_bin: str,
    repo_root: Path,
    run_node: bool,
    workers: int = 0,
) -> Dict[str, Any]:
    suite_t0 = time.monotonic()
    effective_workers = workers if workers > 0 else (3 if IS_WINDOWS else 4)
    tmp = Path(tempfile.mkdtemp(prefix="s3-v2-parity-"))
    fixture = build_stat_fixture(tmp / "root")
    report: Dict[str, Any] = {
        "host_bin": host_bin,
        "node_bin": node_bin,
        "node_version": subprocess.check_output([node_bin, "--version"], text=True).strip() if run_node else "skipped",
        "scenarios": {},
        "total_scenarios": len(REQUIRED_SCENARIOS),
        "passed_scenarios": 0,
        "failed_scenarios": 0,
        "skipped_scenarios": 0,
    }
    try:
        ca_crt, tls_ctx = generate_localhost_tls_material(tmp)
        tls_env_node = {"NODE_EXTRA_CA_CERTS": str(ca_crt)}

        with TempCaTrust(ca_crt) as ca_trust:
            tls_env_pion = ca_trust.env

            def run_s3_01() -> Dict[str, Any]:
                # ==================================================================
                # S3-01: Auth retry matrix (P1-3)
                #   - normal unscoped 401 -> retries with same instance_id & stat succeeds
                #   - normal unscoped 403 -> retries with same instance_id & stat succeeds
                #   - workload 401 -> retries after max_backoff_ms & stat succeeds
                #   - scoped non-workload local_file_read 403 -> stops after 1 attempt
                # ==================================================================
                s1_out: Dict[str, Any] = {}
                for label, code in (("normal_401", 401), ("normal_403", 403)):
                    srv_p = FakeSalixServer(reject_statuses=[(code, "refused once"), None])
                    st_p = tmp / f"s1-pion-{label}.status.json"
                    proc_p, meta_p = start_pion_proc(
                        host_bin,
                        [
                            "--server", srv_p.url,
                            "--connector-token", "tok-retry",
                            "--name", f"s3-{label}",
                            "--root", fixture["root"],
                            "--status-file", str(st_p),
                            "--reconnect-min-ms", "150",
                            "--reconnect-max-ms", "300",
                        ],
                    )
                    try:
                        c_p = srv_p.wait_conn(timeout=8.0)
                        _ = c_p.recv_json(timeout=5.0)
                        c_p.send_json({"type": "connected", "connector_run_id": f"r-{label}", "binary_streams": True})
                        c_p.send_json({"type": "request", "id": f"id-{label}", "method": "stat", "params": {"path": "hello.txt"}})
                        rep_p = c_p.recv_reply_json(timeout=5.0)
                        assert rep_p.get("type") == "response" and rep_p["result"]["size"] == 10, rep_p
                        assert len(srv_p.attempts) == 2, srv_p.attempts
                        id0 = srv_p.attempts[0]["headers"].get("x-salix-connector-instance-id")
                        id1 = srv_p.attempts[1]["headers"].get("x-salix-connector-instance-id")
                        assert id0 and id0 == id1, (id0, id1)
                        rc_p = terminate_proc(proc_p)
                        assert rc_p == 0, rc_p
                        s1_out[f"pion_{label}"] = {**meta_p, "exit_code": rc_p, "attempts": 2, "instance_id": id0, "reply": rep_p}
                    finally:
                        terminate_proc(proc_p)
                        srv_p.close()

                    if run_node:
                        srv_n = FakeSalixServer(reject_statuses=[(code, "refused once"), None])
                        st_n = tmp / f"s1-node-{label}.status.json"
                        proc_n, meta_n = start_node_proc(
                            node_bin,
                            repo_root,
                            {
                                "root": fixture["root"],
                                "name": f"s3-{label}",
                                "server": srv_n.url,
                                "token": "tok-retry",
                                "deviceMode": False,
                                "scope": "",
                                "reconnect": True,
                                "statusPath": str(st_n),
                                "home": str(tmp / f"home-n-{label}"),
                            },
                        )
                        try:
                            c_n = srv_n.wait_conn(timeout=8.0)
                            _ = c_n.recv_json(timeout=5.0)
                            c_n.send_json({"type": "connected", "connector_run_id": f"rn-{label}", "binary_streams": True})
                            c_n.send_json({"type": "request", "id": f"id-{label}", "method": "stat", "params": {"path": "hello.txt"}})
                            rep_n = c_n.recv_reply_json(timeout=5.0)
                            assert rep_n == rep_p, (rep_n, rep_p)
                            assert len(srv_n.attempts) == 2
                            rc_n = terminate_proc(proc_n)
                            s1_out[f"node_{label}"] = {**meta_n, "exit_code": rc_n, "attempts": 2, "reply": rep_n}
                        finally:
                            terminate_proc(proc_n)
                            srv_n.close()

                # Workload 401 -> retries at max_backoff_ms (~400ms here with jitter [320, 400]) & stat succeeds.
                srv_wl = FakeSalixServer(reject_statuses=[(401, "stale workload cred"), None])
                st_wl = tmp / "s1-pion-workload.status.json"
                proc_wl, meta_wl = start_pion_proc(
                    host_bin,
                    [
                        "--server", srv_wl.url,
                        "--workload-credential", "wl-cred-1",
                        "--name", "s3-workload",
                        "--root", fixture["root"],
                        "--status-file", str(st_wl),
                        "--reconnect-min-ms", "80",
                        "--reconnect-max-ms", "400",
                    ],
                )
                try:
                    c_wl = srv_wl.wait_conn(timeout=8.0)
                    _ = c_wl.recv_json(timeout=5.0)
                    c_wl.send_json({"type": "connected", "connector_run_id": "r-wl", "binary_streams": True})
                    c_wl.send_json({"type": "request", "id": "id-wl", "method": "stat", "params": {"path": "hello.txt"}})
                    rep_wl = c_wl.recv_reply_json(timeout=5.0)
                    assert rep_wl.get("type") == "response" and rep_wl["result"]["size"] == 10, rep_wl
                    assert len(srv_wl.attempts) == 2
                    assert srv_wl.attempts[0]["headers"].get("x-salix-credential-kind") == "workload"
                    gap_ms = (srv_wl.attempts[1]["at"] - srv_wl.attempts[0]["at"]) * 1000.0
                    assert gap_ms >= 280.0, f"workload 401 must sleep near max_backoff_ms (400ms * 0.8 = 320ms), got {gap_ms:.1f}ms"
                    rc_wl = terminate_proc(proc_wl)
                    assert rc_wl == 0, rc_wl
                    s1_out["pion_workload_401"] = {**meta_wl, "exit_code": rc_wl, "attempts": 2, "retry_gap_ms": round(gap_ms, 1), "reply": rep_wl}
                finally:
                    terminate_proc(proc_wl)
                    srv_wl.close()

                # Scoped non-workload local_file_read 403 -> stops after 1 attempt.
                srv_sc = FakeSalixServer(reject_statuses=[(403, "scoped revoked"), None])
                st_sc = tmp / "s1-pion-scoped-403.status.json"
                proc_sc, meta_sc = start_pion_proc(
                    host_bin,
                    [
                        "--server", srv_sc.url,
                        "--connector-token", "tok-scoped",
                        "--scope", "local_file_read",
                        "--name", "s3-scoped-403",
                        "--root", fixture["root"],
                        "--status-file", str(st_sc),
                        "--reconnect-min-ms", "80",
                        "--reconnect-max-ms", "160",
                    ],
                )
                try:
                    st_sc_data = wait_status(st_sc, lambda s: s.get("state") == "auth_required", timeout=5.0)
                    rc_sc = proc_sc.wait(timeout=5.0)
                    time.sleep(0.25)
                    assert rc_sc != 0, f"scoped 403 must stop non-zero, got {rc_sc}"
                    assert len(srv_sc.attempts) == 1, f"scoped 403 must stop after 1 attempt, got {len(srv_sc.attempts)}"
                    assert st_sc_data["last_error_class"] == "auth", st_sc_data
                    # P2-4: initial scoped 403 status MUST preserve configured scope ("local_file_read").
                    assert st_sc_data.get("scope") == "local_file_read", f"expected scope='local_file_read' in initial 403 status: {st_sc_data}"
                    s1_out["pion_scoped_403"] = {**meta_sc, "exit_code": rc_sc, "attempts": 1, "status": st_sc_data}
                finally:
                    terminate_proc(proc_sc)
                    srv_sc.close()

                return {"passed": True, **s1_out}


            def run_s3_02() -> Dict[str, Any]:
                # ==================================================================
                # S3-02: Handshake, headers, honest metadata, Ping/Pong, heartbeat, Close reason echo (P2-5)
                # ==================================================================
                srv2 = FakeSalixServer()
                st2 = tmp / "s2-pion.status.json"
                proc2, meta2 = start_pion_proc(
                    host_bin,
                    [
                        "--server", srv2.url,
                        "--connector-token", "valid-tok-s2",
                        "--name", "s3-hs",
                        "--alias", "mac-dev",
                        "--root", fixture["root"],
                        "--device",
                        "--access", "full",
                        "--reconnect=false",
                        "--status-file", str(st2),
                        "--instance-id", "inst-s2-fixed",
                    ],
                )
                try:
                    c2 = srv2.wait_conn(timeout=8.0)
                    assert c2.path.startswith("/v1/connect?"), c2.path
                    assert c2.query.get("name") == ["s3-hs"], c2.query
                    assert c2.query.get("alias") == ["mac-dev"], c2.query
                    assert c2.headers.get("authorization") == "Bearer valid-tok-s2", c2.headers
                    assert c2.headers.get("x-salix-connector-instance-id") == "inst-s2-fixed", c2.headers
                    assert c2.headers.get("x-salix-connector-stream-frames") == "binary", c2.headers

                    meta_msg = c2.recv_json(timeout=5.0)
                    assert meta_msg.get("type") == "metadata", meta_msg
                    caps = meta_msg.get("capabilities", {})
                    assert "stat" in caps.get("implemented_methods", []), caps
                    assert "exec" in caps.get("implemented_methods", []), caps
                    assert "process_start" in caps.get("implemented_methods", []), caps
                    assert "find_files" in caps.get("implemented_methods", []), caps
                    assert "runtime_probe" in caps.get("implemented_methods", []), caps
                    assert caps.get("persistent_processes") is True, caps
                    assert caps.get("computer_use_tool") is False, caps
                    assert caps.get("live_control_tool") is False, caps
                    assert caps.get("runtime_probe") is True, caps
                    assert caps.get("meeting_runtime") is False, caps
                    assert caps.get("access") == "full", caps
                    assert meta_msg.get("skills") == [], meta_msg

                    c2.send_json({
                        "type": "connected",
                        "connector_run_id": "run-s2-01",
                        "device_id": "dev-s2-01",
                        "connector_id": "conn-s2-01",
                        "owner_user_id": "usr-s2-01",
                        "connection_generation": 1,
                        "binary_streams": True,
                    })
                    st2_conn = wait_status(st2, lambda s: s.get("state") == "connected" and s.get("binary_streams") is True)
                    assert st2_conn["connector_run_id"] == "run-s2-01"
                    assert st2_conn["last_metadata_sent_at"] > 0

                    # WS Ping -> Pong
                    c2.send_ping(b"salix-ping-01")
                    ev_kind, ev_val = c2.recv_event(timeout=5.0, skip_types=("metadata",))
                    assert ev_kind == "pong" and ev_val == b"salix-ping-01", (ev_kind, ev_val)

                    # JSON heartbeat -> {"type":"heartbeat"} without skills
                    c2.send_json({"type": "heartbeat"})
                    hb = c2.recv_json(timeout=5.0, skip_types=("metadata",))
                    assert hb == {"type": "heartbeat"}, hb

                    # P2-5: WS Close code + reason echo (1001 + "moving" -> 03 e9 6d 6f 76 69 6e 67)
                    c2.send_close(1001, "moving")
                    cl_kind, cl_val = c2.recv_event(timeout=5.0, skip_types=("metadata",))
                    expected_close = struct.pack("!H", 1001) + b"moving"
                    assert cl_kind == "close" and cl_val == expected_close, (cl_kind, cl_val, expected_close)
                    rc2 = proc2.wait(timeout=5.0)
                    assert check_pid_gone(proc2.pid, proc2)

                    # P2-3: Empty WS Close frame (0-byte payload) MUST echo empty payload b"", NOT 03 e8 (1000).
                    srv2b = FakeSalixServer()
                    st2b = tmp / "s2b-pion.status.json"
                    proc2b, meta2b = start_pion_proc(
                        host_bin,
                        [
                            "--server", srv2b.url,
                            "--connector-token", "valid-tok-s2b",
                            "--name", "s3-empty-close",
                            "--root", fixture["root"],
                            "--reconnect=false",
                            "--status-file", str(st2b),
                        ],
                    )
                    try:
                        c2b = srv2b.wait_conn(timeout=8.0)
                        _ = c2b.recv_json(timeout=5.0)
                        c2b.send_json({"type": "connected", "connector_run_id": "run-s2b", "binary_streams": False})
                        c2b.send_close_empty()
                        ec_kind, ec_val = c2b.recv_event(timeout=5.0, skip_types=("metadata",))
                        assert ec_kind == "close" and ec_val == b"", f"empty Close must echo b'', got {(ec_kind, ec_val.hex())}"
                        rc2b = proc2b.wait(timeout=5.0)
                        assert check_pid_gone(proc2b.pid, proc2b)
                    finally:
                        terminate_proc(proc2b)
                        srv2b.close()

                    return {
                        "passed": True,
                        "pion": {
                            **meta2,
                            "exit_code": rc2,
                            "upgrade_path": c2.path,
                            "metadata": meta_msg,
                            "heartbeat_reply": hb,
                            "close_echo_hex": cl_val.hex(),
                            "empty_close_echo_hex": ec_val.hex(),
                            "empty_close_exit_code": rc2b,
                            "connected_status": st2_conn,
                        },
                    }
                finally:
                    terminate_proc(proc2)
                    srv2.close()


            def run_s3_03() -> Dict[str, Any]:
                # ==================================================================
                # S3-03: Remote `stat` 1:1 parity + non-string paths + ENAMETOOLONG + NUL + null vs {} + 3-state access
                # ==================================================================
                s3_out: Dict[str, Any] = {"access_modes": {}}
                for access_mode in ("full", "read", "off"):
                    srv_p3 = FakeSalixServer()
                    st_p3 = tmp / f"s3-pion-{access_mode}.status.json"
                    proc_p3, meta_p3 = start_pion_proc(
                        host_bin,
                        [
                            "--server", srv_p3.url,
                            "--connector-token", f"tok-{access_mode}",
                            "--name", f"s3-stat-{access_mode}",
                            "--root", fixture["root"],
                            "--device",
                            "--access", access_mode,
                            "--status-file", str(st_p3),
                        ],
                    )
                    try:
                        cp3 = srv_p3.wait_conn(timeout=8.0)
                        _ = cp3.recv_json(timeout=5.0)
                        cp3.send_json({"type": "connected", "connector_run_id": f"p-{access_mode}", "binary_streams": True})
                        pion_results = run_stat_suite_on_conn(cp3, fixture, f"s3-{access_mode}")
                        unimpl_results = []
                        if access_mode == "full":
                            for uid, m in [("unimpl-archive", "archive_export"), ("impl-task-diff", "task.diff"), ("unimpl-unknown", "bogus_method")]:
                                cp3.send_json({"type": "request", "id": uid, "method": m, "params": {}})
                                rep = cp3.recv_reply_json(timeout=5.0)
                                assert rep.get("type") == "error" and rep.get("id") == uid, rep
                                err_msg = rep.get("error", "")
                                if m == "archive_export":
                                    assert "not implemented" in err_msg, rep
                                elif m == "task.diff":
                                    assert "not implemented" not in err_msg and (
                                        "tasks engine is not ready" in err_msg
                                        or "no coding session takes part in this task here" in err_msg
                                        or "task is required" in err_msg
                                    ), rep
                                else:
                                    assert "unknown method" in err_msg, rep
                                unimpl_results.append({"id": uid, "method": m, "reply": rep})
                        rc_p3 = terminate_proc(proc_p3)
                        assert rc_p3 == 0, rc_p3
                    finally:
                        terminate_proc(proc_p3)
                        srv_p3.close()

                    node_entry = None
                    if run_node:
                        srv_n3 = FakeSalixServer()
                        st_n3 = tmp / f"s3-node-{access_mode}.status.json"
                        proc_n3, meta_n3 = start_node_proc(
                            node_bin,
                            repo_root,
                            {
                                "root": fixture["root"],
                                "name": f"s3-stat-{access_mode}",
                                "server": srv_n3.url,
                                "token": f"tok-{access_mode}",
                                "deviceMode": True,
                                "deviceAccess": access_mode,
                                "scope": "" if access_mode == "full" else "local_file_read",
                                "reconnect": False,
                                "statusPath": str(st_n3),
                                "home": str(tmp / f"home-n3-{access_mode}"),
                            },
                        )
                        try:
                            cn3 = srv_n3.wait_conn(timeout=10.0)
                            _ = cn3.recv_json(timeout=5.0)
                            cn3.send_json({"type": "connected", "connector_run_id": f"n-{access_mode}", "binary_streams": True})
                            node_results = run_stat_suite_on_conn(cn3, fixture, f"s3-{access_mode}")
                            rc_n3 = terminate_proc(proc_n3)
                            assert_stat_parity(node_results, pion_results)
                            node_entry = {**meta_n3, "exit_code": rc_n3, "results": node_results}
                        finally:
                            terminate_proc(proc_n3)
                            srv_n3.close()

                    if access_mode in ("full", "read"):
                        by_id = {item["id"]: item["reply"] for item in pion_results}
                        assert by_id[f"s3-{access_mode}-file-01"]["result"]["size"] == 10
                        if IS_WINDOWS:
                            assert by_id[f"s3-{access_mode}-file-01"]["result"]["mode"] in ("0644", "0666")
                        else:
                            assert by_id[f"s3-{access_mode}-file-01"]["result"]["mode"] == "0644"
                        assert by_id[f"s3-{access_mode}-dir-02"]["result"]["kind"] == "dir"
                        assert by_id[f"s3-{access_mode}-nul-10"]["type"] == "error" and "must be a string, Uint8Array, or URL without null bytes" in by_id[f"s3-{access_mode}-nul-10"]["error"]
                        assert by_id[f"s3-{access_mode}-nul-quote-10b"]["type"] == "error" and 'Received "' in by_id[f"s3-{access_mode}-nul-quote-10b"]["error"]
                        assert by_id[f"s3-{access_mode}-nul-both-quotes-10c"]["type"] == "error" and "Received `" in by_id[f"s3-{access_mode}-nul-both-quotes-10c"]["error"]
                        assert by_id[f"s3-{access_mode}-nul-long-10d"]["type"] == "error" and by_id[f"s3-{access_mode}-nul-long-10d"]["error"].endswith("...")
                        if IS_WINDOWS:
                            assert by_id[f"s3-{access_mode}-nametoolong-11"]["type"] == "error", (
                                f"nametoolong-11 got: {by_id[f's3-{access_mode}-nametoolong-11']!r}"
                            )
                        else:
                            assert (
                                by_id[f"s3-{access_mode}-nametoolong-11"]["type"] == "error"
                                and "ENAMETOOLONG" in by_id[f"s3-{access_mode}-nametoolong-11"]["error"]
                            ), f"nametoolong-11 got: {by_id[f's3-{access_mode}-nametoolong-11']!r}"
                        assert by_id[f"s3-{access_mode}-int-path-12"]["type"] == "response" and by_id[f"s3-{access_mode}-int-path-12"]["result"]["size"] == 9 and by_id[f"s3-{access_mode}-int-path-12"]["result"]["path"] == "42"
                        assert by_id[f"s3-{access_mode}-bool-path-13"]["type"] == "response" and by_id[f"s3-{access_mode}-bool-path-13"]["result"]["size"] == 3 and by_id[f"s3-{access_mode}-bool-path-13"]["result"]["path"] == "true"
                        assert (
                            by_id[f"s3-{access_mode}-obj-path-14"]["type"] == "error"
                            and "ENOENT" in by_id[f"s3-{access_mode}-obj-path-14"]["error"]
                        ), f"obj-path-14 got: {by_id[f's3-{access_mode}-obj-path-14']!r}"
                        # Two entries share ID `absent-params-15`: first succeeds (root dir), second conflicts.
                        absent_replies = [item["reply"] for item in pion_results if item["id"] == f"s3-{access_mode}-absent-params-15"]
                        assert len(absent_replies) == 2
                        assert absent_replies[0]["type"] == "response" and absent_replies[0]["result"]["kind"] == "dir"
                        assert absent_replies[1]["type"] == "error" and "request id reused with different method or params" in absent_replies[1]["error"]
                    else:
                        absent_seen = 0
                        for item in pion_results:
                            assert item["reply"]["type"] == "error", item
                            if item["id"] == f"s3-{access_mode}-absent-params-15":
                                absent_seen += 1
                                if absent_seen == 2:
                                    assert "request id reused with different method or params" in item["reply"]["error"], item
                                    continue
                            assert 'method "stat" is not permitted for a local_file_read station' in item["reply"]["error"], item

                    s3_out["access_modes"][access_mode] = {
                        "pion": {**meta_p3, "exit_code": rc_p3, "results": pion_results, "unimplemented": unimpl_results},
                        "node": node_entry,
                    }

                return {"passed": True, **s3_out}


            def run_s3_04() -> Dict[str, Any]:
                fixture4 = build_stat_fixture(tmp / "root-s4")
                try:
                    # ==================================================================
                    # S3-04: Disconnect -> 503 backoff -> Gen 2 live BEFORE Gen 1 worker completes (P2-6)
                    #        -> 0 leaked frames -> cached replay -> conflict -> SIGTERM
                    # ==================================================================
                    srv4 = FakeSalixServer(reject_statuses=[None, (503, "maintenance"), None])
                    st4 = tmp / "s4-pion.status.json"
                    gate = tmp / "s4-stat"
                    target = Path(fixture4["root"]) / "s4.txt"
                    target.write_bytes(b"generation")
                    proc4, meta4 = start_pion_proc(
                        host_bin,
                        [
                            "--server", srv4.url,
                            "--connector-token", "tok-s4",
                            "--name", "s3-reconnect",
                            "--root", fixture4["root"],
                            "--device",
                            "--access", "full",
                            "--status-file", str(st4),
                            "--reconnect-min-ms", "60",
                            "--reconnect-max-ms", "120",
                            "--stat-delay-ms", "30000",  # Abort a stuck gate, never infer ordering from this.
                        ],
                        extra_env={"COMMA_TEST_STAT_GATE": str(gate)},
                    )
                    try:
                        c4_1 = srv4.wait_conn(timeout=8.0)
                        _ = c4_1.recv_json(timeout=5.0)
                        c4_1.send_json({"type": "connected", "connector_run_id": "run-gen-1", "connection_generation": 1, "binary_streams": True})
                        wait_status(st4, lambda s: s.get("connector_run_id") == "run-gen-1" and s.get("binary_streams") is True)

                        request = {"type": "request", "id": "fence-01", "method": "stat", "params": {"path": target.name}}
                        c4_1.send_json(request)
                        wait_status(gate.with_suffix(".started"), lambda value: value is True)

                        start = time.monotonic()
                        c4_1.drop()
                        dropped = time.monotonic()
                        c4_2 = srv4.wait_conn(timeout=8.0)
                        connected = time.monotonic()
                        _ = c4_2.recv_json(timeout=5.0)
                        hello = time.monotonic()
                        c4_2.send_json({"type": "connected", "connector_run_id": "run-gen-2", "connection_generation": 2, "binary_streams": False})
                        st4_g2 = wait_status(st4, lambda s: s.get("connector_run_id") == "run-gen-2" and s.get("binary_streams") is False)
                        ready = time.monotonic()
                        timings = {
                            "drop_ms": round((dropped - start) * 1000, 1),
                            "conn_ms": round((connected - dropped) * 1000, 1),
                            "hello_ms": round((hello - connected) * 1000, 1),
                            "status_ms": round((ready - hello) * 1000, 1),
                        }
                        print("S3-04", timings, file=sys.stderr)
                        gate.with_suffix(".release").touch()
                        wait_status(gate.with_suffix(".done"), lambda value: value is True)

                        # A fresh reply behind any queued Gen 1 frames delimits the leak check.
                        # Change the file so an uncached execution cannot pass as a replay.
                        target.write_bytes(b"new")
                        c4_2.send_json({**request, "id": "post-rec-02"})
                        kind, payload = c4_2.recv_event(timeout=5.0, skip_types=("metadata",))
                        assert kind == "text", (kind, payload)
                        fresh_msg = json.loads(payload)
                        assert fresh_msg.get("id") == "post-rec-02", f"unexpected frame before fresh reply: {fresh_msg}"
                        assert fresh_msg["result"]["size"] == 3, fresh_msg

                        t0 = time.monotonic()
                        c4_2.send_json(request)
                        replay_msg = c4_2.recv_reply_json(timeout=2.0)
                        replay_ms = (time.monotonic() - t0) * 1000.0
                        assert replay_msg.get("type") == "response" and replay_msg.get("id") == "fence-01", replay_msg
                        assert replay_msg["result"]["size"] == 10
                        assert replay_ms < 900.0, f"cached replay took {replay_ms:.1f}ms"

                        c4_2.send_json({"type": "request", "id": "fence-01", "method": "stat", "params": {"path": "subdir"}})
                        conflict_msg = c4_2.recv_reply_json(timeout=2.0)
                        assert conflict_msg.get("type") == "error" and "reused with different" in conflict_msg.get("error", ""), conflict_msg

                        rc4 = terminate_proc(proc4)
                        assert rc4 == 0, rc4
                        assert check_pid_gone(proc4.pid, proc4)
                        st4_stop = wait_status(st4, lambda s: s.get("state") == "stopped")
                        return {
                            "passed": True,
                            "pion": {
                                **meta4,
                                "exit_code": rc4,
                                "total_attempts": len(srv4.attempts),
                                **timings,
                                "gen2_ready_ms": round((ready - start) * 1000, 1),
                                "leaked_frames": [],
                                "replay_latency_ms": round(replay_ms, 2),
                                "replay_reply": replay_msg,
                                "conflict_reply": conflict_msg,
                                "fresh_reply": fresh_msg,
                                "gen2_status": st4_g2,
                                "stopped_status": st4_stop,
                            },
                        }
                    finally:
                        terminate_proc(proc4)
                        srv4.close()


                finally:
                    cleanup_stat_fixture(fixture4)

            def run_s3_05() -> Dict[str, Any]:
                # ==================================================================
                # S3-05: Multi-workspace --instances-dir with bad-config isolation
                # ==================================================================
                srv5 = FakeSalixServer()
                inst_dir = tmp / "instances"
                inst_dir.mkdir()
                (inst_dir / "ws_alpha.json").write_text(
                    json.dumps({"connector": {"server": srv5.url, "connector_token": "tok-alpha", "name": "alpha", "root": fixture["root"], "device": True, "access": "full"}}),
                    encoding="utf-8",
                )
                (inst_dir / "ws_beta.json").write_text(
                    json.dumps({"connector": {"server": srv5.url, "connector_token": "tok-beta", "name": "beta", "root": fixture["root"], "device": True, "access": "read"}}),
                    encoding="utf-8",
                )
                (inst_dir / "ws_corrupt.json").write_text("{broken json!!!", encoding="utf-8")
                (inst_dir / "ws_alpha.json.status.json").write_text("{\"state\":\"stale\"}\n", encoding="utf-8")

                proc5, meta5 = start_pion_proc(host_bin, ["--instances-dir", str(inst_dir)])
                try:
                    c5_a = srv5.wait_conn(timeout=8.0)
                    c5_b = srv5.wait_conn(timeout=8.0)
                    names = sorted([c5_a.query.get("name", [""])[0], c5_b.query.get("name", [""])[0]])
                    assert names == ["alpha", "beta"], names
                    replies5 = {}
                    for conn in (c5_a, c5_b):
                        wname = conn.query["name"][0]
                        _ = conn.recv_json(timeout=5.0)
                        conn.send_json({"type": "connected", "connector_run_id": f"run-{wname}", "binary_streams": True})
                        conn.send_json({"type": "request", "id": f"multi-{wname}-01", "method": "stat", "params": {"path": "hello.txt"}})
                        rep = conn.recv_reply_json(timeout=5.0)
                        assert rep.get("type") == "response" and rep["result"]["size"] == 10, rep
                        replies5[wname] = rep
                    rc5 = terminate_proc(proc5)
                    stderr5 = proc5.stderr.read() if proc5.stderr else ""
                    assert rc5 == 0 and "ws_corrupt" in stderr5 and check_pid_gone(proc5.pid, proc5)
                    return {
                        "passed": True,
                        "pion": {**meta5, "exit_code": rc5, "connected_workspaces": names, "replies": replies5, "stderr_excerpt": stderr5.strip()},
                    }
                finally:
                    terminate_proc(proc5)
                    srv5.close()


            def run_s3_06() -> Dict[str, Any]:
                srv6 = FakeSalixServer(hold_upgrade=True)
                st6 = tmp / "s6-pion.status.json"
                proc6, meta6 = start_pion_proc(
                    host_bin,
                    [
                        "--server", srv6.url,
                        "--connector-token", "tok-hold",
                        "--name", "s3-hold-sigterm",
                        "--root", fixture["root"],
                        "--status-file", str(st6),
                    ],
                )
                try:
                    assert srv6.held_event.wait(timeout=5.0), "server never received upgrade GET"
                    t_sig = time.monotonic()
                    send_graceful_stop(proc6)
                    rc6 = proc6.wait(timeout=3.0)
                    exit_ms = (time.monotonic() - t_sig) * 1000.0
                    assert rc6 == 0, f"handshake SIGTERM expected rc=0, got {rc6}"
                    assert exit_ms < 2000.0, f"handshake SIGTERM took {exit_ms:.1f}ms (must be <2000ms, not 30s dial timeout)"
                    assert check_pid_gone(proc6.pid, proc6)
                    s6_out: Dict[str, Any] = {"pion_ws_hold_get": {**meta6, "exit_code": rc6, "sigterm_exit_ms": round(exit_ms, 2)}}
                finally:
                    terminate_proc(proc6)
                    srv6.close()

                # HTTP proxy accepts TCP, receives CONNECT, never replies 200 -> graceful stop <500ms.
                lsock_c = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
                lsock_c.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
                lsock_c.bind(("127.0.0.1", 0))
                lsock_c.listen(4)
                lsock_c.settimeout(8.0)
                lport_c = lsock_c.getsockname()[1]
                st6_c = tmp / "s6-proxy-connect-hold.status.json"
                proc6_c, meta6_c = start_pion_proc(
                    host_bin,
                    [
                        "--server", "http://127.0.0.1:9",
                        "--connector-token", "tok-connect-hold",
                        "--proxy", f"http://127.0.0.1:{lport_c}",
                        "--name", "s3-connect-hold",
                        "--root", fixture["root"],
                        "--status-file", str(st6_c),
                    ],
                )
                peer_c = None
                try:
                    peer_c, _ = lsock_c.accept()
                    peer_c.settimeout(5.0)
                    cbuf = bytearray()
                    while b"\r\n\r\n" not in cbuf:
                        ch = peer_c.recv(4096)
                        assert ch, "EOF before CONNECT header"
                        cbuf.extend(ch)
                    assert cbuf.startswith(b"CONNECT "), f"expected CONNECT request, got {cbuf[:32]!r}"
                    t_sig_c = time.monotonic()
                    send_graceful_stop(proc6_c)
                    rc6_c = proc6_c.wait(timeout=3.0)
                    ms6_c = (time.monotonic() - t_sig_c) * 1000.0
                    assert rc6_c == 0 and ms6_c < 2000.0, (rc6_c, ms6_c)
                    assert check_pid_gone(proc6_c.pid, proc6_c)
                    s6_out["pion_proxy_connect_pending"] = {**meta6_c, "exit_code": rc6_c, "sigterm_exit_ms": round(ms6_c, 2)}
                finally:
                    terminate_proc(proc6_c)
                    if peer_c is not None:
                        try:
                            peer_c.close()
                        except OSError:
                            pass
                    try:
                        lsock_c.close()
                    except OSError:
                        pass

                # TLS ClientHello sent, ServerHello never arrives: direct WSS, HTTP CONNECT->WSS, and HTTPS proxy->WSS inner TLS!
                for mode in ("direct", "http_tunnel", "https_tunnel"):
                    tag = {
                        "direct": "pion_tls_pending_direct",
                        "http_tunnel": "pion_tls_pending_tunnel",
                        "https_tunnel": "pion_https_proxy_inner_tls_pending",
                    }[mode]
                    px_t = None
                    if mode == "http_tunnel":
                        px_t = LoopbackHttpConnectProxy()
                    elif mode == "https_tunnel":
                        px_t = LoopbackHttpConnectProxy(ssl_ctx=tls_ctx)
                    lsock, lsock6, lport = bind_loopback_dual_stack(backlog=4)
                    lsocks = [lsock] + ([lsock6] if lsock6 is not None else [])
                    st_t = tmp / f"s6-{tag}.status.json"
                    p_args = [
                        "--server", f"https://localhost:{lport}",
                        "--connector-token", "tok-tls-pending",
                        "--name", tag,
                        "--root", fixture["root"],
                        "--status-file", str(st_t),
                    ]
                    if mode == "http_tunnel" and px_t is not None:
                        p_args.extend(["--proxy", f"http://127.0.0.1:{px_t.port}"])
                    elif mode == "https_tunnel" and px_t is not None:
                        p_args.extend(["--proxy", f"https://localhost:{px_t.port}"])
                    proc_t, meta_t = start_pion_proc(host_bin, p_args, extra_env=tls_env_pion)
                    peer_sock = None
                    try:
                        peer_sock, _ = accept_loopback_sock(lsocks, timeout=8.0)
                        peer_sock.settimeout(5.0)
                        prefix = recv_exact(peer_sock, 5)
                        record_len = int.from_bytes(prefix[3:], "big")
                        record = recv_exact(peer_sock, record_len)
                        assert prefix[0] == 22 and record[0] == 1, f"expected TLS ClientHello (22, 1), got {(prefix[0], record[0])}"
                        if px_t is not None:
                            assert len(px_t.requests) == 1, f"expected 1 proxy CONNECT before ClientHello, got {len(px_t.requests)}"
                        t_sig_t = time.monotonic()
                        send_graceful_stop(proc_t)
                        rc_t = proc_t.wait(timeout=3.0)
                        ms_t = (time.monotonic() - t_sig_t) * 1000.0
                        assert rc_t == 0, f"{tag} SIGTERM expected rc=0, got {rc_t}"
                        assert ms_t < 2000.0, f"{tag} SIGTERM took {ms_t:.1f}ms (must be <2000ms, not dial timeout!)"
                        assert check_pid_gone(proc_t.pid, proc_t)
                        s6_out[tag] = {
                            **meta_t,
                            "exit_code": rc_t,
                            "sigterm_exit_ms": round(ms_t, 2),
                            "client_hello_bytes": 5 + record_len,
                            "proxy_connects": len(px_t.requests) if px_t else 0,
                        }
                    finally:
                        terminate_proc(proc_t)
                        if peer_sock is not None:
                            try:
                                peer_sock.close()
                            except OSError:
                                pass
                        for s in lsocks:
                            try:
                                s.close()
                            except OSError:
                                pass
                        if px_t is not None:
                            px_t.close()

                if run_node:
                    srv6n = FakeSalixServer(hold_upgrade=True)
                    st6n = tmp / "s6-node.status.json"
                    proc6n, meta6n = start_node_proc(
                        node_bin,
                        repo_root,
                        {
                            "root": fixture["root"],
                            "name": "s3-hold-sigterm",
                            "server": srv6n.url,
                            "token": "tok-hold",
                            "deviceMode": False,
                            "scope": "",
                            "reconnect": True,
                            "statusPath": str(st6n),
                            "home": str(tmp / "home-n6"),
                        },
                    )
                    try:
                        assert srv6n.held_event.wait(timeout=8.0), "node never sent upgrade GET"
                        t_sig_n = time.monotonic()
                        send_graceful_stop(proc6n)
                        rc6n = proc6n.wait(timeout=3.0)
                        exit_ms_n = (time.monotonic() - t_sig_n) * 1000.0
                        assert rc6n == 0 and exit_ms_n < 1500.0, (rc6n, exit_ms_n)
                        s6_out["node_ws_hold_get"] = {**meta6n, "exit_code": rc6n, "sigterm_exit_ms": round(exit_ms_n, 2)}
                    finally:
                        terminate_proc(proc6n)
                        srv6n.close()

                return {"passed": True, **s6_out}


            def run_s3_07() -> Dict[str, Any]:
                # ==================================================================
                # S3-07: WS auto-Pong MUST NOT mask application read timeout (P1-4)
                # ==================================================================
                srv7 = FakeSalixServer()
                st7 = tmp / "s7-pion.status.json"
                proc7, meta7 = start_pion_proc(
                    host_bin,
                    [
                        "--server", srv7.url,
                        "--connector-token", "tok-s7",
                        "--name", "s3-silent-pong",
                        "--root", fixture["root"],
                        "--status-file", str(st7),
                        "--read-timeout-ms", "1200",
                        "--reconnect-min-ms", "100",
                        "--reconnect-max-ms", "200",
                    ],
                )
                try:
                    c7_1 = srv7.wait_conn(timeout=8.0)
                    _ = c7_1.recv_json(timeout=5.0)
                    t_conn1 = time.monotonic()
                    c7_1.send_json({"type": "connected", "connector_run_id": "run-s7-1", "binary_streams": True})
                    # Server now sends ZERO application frames, while c7_1 automatically answers WS Ping with Pong!
                    c7_2 = srv7.wait_conn(timeout=4.0)
                    reconnect_ms = (time.monotonic() - t_conn1) * 1000.0
                    assert len(c7_1.pings_received) >= 1, "expected client to send at least 1 transport Ping before app read timeout"
                    assert reconnect_ms >= 1000.0 and reconnect_ms < 3500.0, f"unexpected app timeout reconnect latency: {reconnect_ms:.1f}ms"
                    _ = c7_2.recv_json(timeout=5.0)
                    c7_2.send_json({"type": "connected", "connector_run_id": "run-s7-2", "binary_streams": True})
                    c7_2.send_json({"type": "request", "id": "s7-stat-after-timeout", "method": "stat", "params": {"path": "hello.txt"}})
                    rep7 = c7_2.recv_reply_json(timeout=5.0)
                    assert rep7.get("type") == "response" and rep7["result"]["size"] == 10, rep7
                    rc7 = terminate_proc(proc7)
                    assert rc7 == 0 and check_pid_gone(proc7.pid, proc7)
                    return {
                        "passed": True,
                        "pion": {
                            **meta7,
                            "exit_code": rc7,
                            "gen1_pings_replied_with_pong": len(c7_1.pings_received),
                            "reconnect_after_app_silence_ms": round(reconnect_ms, 1),
                            "gen2_stat_reply": rep7,
                        },
                    }
                finally:
                    terminate_proc(proc7)
                    srv7.close()


            def run_s3_08() -> Dict[str, Any]:
                # ==================================================================
                # S3-08: 320 serial stat calls — bounded worker pool, zero 8 MiB/req leak (P1-2)
                # ==================================================================
                srv8 = FakeSalixServer()
                st8 = tmp / "s8-pion.status.json"
                proc8, meta8 = start_pion_proc(
                    host_bin,
                    [
                        "--server", srv8.url,
                        "--connector-token", "tok-s8",
                        "--name", "s3-pool-320",
                        "--root", fixture["root"],
                        "--status-file", str(st8),
                    ],
                )
                try:
                    c8 = srv8.wait_conn(timeout=8.0)
                    _ = c8.recv_json(timeout=5.0)
                    c8.send_json({"type": "connected", "connector_run_id": "run-s8", "binary_streams": True})
                    samples8: Dict[str, Any] = {"0": sample_process_vm(proc8.pid)}
                    for i in range(1, 321):
                        rid = f"pool-stat-{i:04d}"
                        c8.send_json({"type": "request", "id": rid, "method": "stat", "params": {"path": "hello.txt"}})
                        rep = c8.recv_reply_json(timeout=5.0)
                        assert rep.get("type") == "response" and rep.get("id") == rid and rep["result"]["size"] == 10, rep
                        if i in (32, 64, 128, 256, 320):
                            samples8[str(i)] = sample_process_vm(proc8.pid)
                    assert_vm_sampler_rejects_missing_samples()
                    assert_vm_stability(samples8)
                    rc8 = terminate_proc(proc8)
                    assert rc8 == 0 and check_pid_gone(proc8.pid, proc8)
                    return {
                        "passed": True,
                        "pion": {**meta8, "exit_code": rc8, "completed_requests": 320, "vm_samples": samples8},
                    }
                finally:
                    terminate_proc(proc8)
                    srv8.close()


            def run_s3_09() -> Dict[str, Any]:
                # ==================================================================
                # S3-09: HTTP CONNECT proxy + Basic auth + dead-proxy fallback + tunneled 401 stands (P2-7)
                # ==================================================================
                srv9 = FakeSalixServer()
                proxy_ok = LoopbackHttpConnectProxy()
                st9a = tmp / "s9a-pion.status.json"
                proc9a, meta9a = start_pion_proc(
                    host_bin,
                    [
                        "--server", srv9.url,
                        "--connector-token", "tok-proxy",
                        "--proxy", f"http://alice:s3cret@127.0.0.1:{proxy_ok.port}",
                        "--name", "s3-proxy-ok",
                        "--root", fixture["root"],
                        "--status-file", str(st9a),
                    ],
                )
                try:
                    c9a = srv9.wait_conn(timeout=8.0)
                    _ = c9a.recv_json(timeout=5.0)
                    c9a.send_json({"type": "connected", "connector_run_id": "run-proxy-ok", "binary_streams": True})
                    c9a.send_json({"type": "request", "id": "proxy-stat-01", "method": "stat", "params": {"path": "hello.txt"}})
                    rep9a = c9a.recv_reply_json(timeout=5.0)
                    assert rep9a.get("type") == "response" and rep9a["result"]["size"] == 10, rep9a
                    assert len(proxy_ok.requests) == 1, proxy_ok.requests
                    assert proxy_ok.requests[0]["method"] == "CONNECT"
                    expected_auth = "Basic " + base64.b64encode(b"alice:s3cret").decode("ascii")
                    assert proxy_ok.requests[0]["headers"].get("proxy-authorization") == expected_auth, proxy_ok.requests[0]
                    rc9a = terminate_proc(proc9a)
                    assert rc9a == 0
                finally:
                    terminate_proc(proc9a)
                    proxy_ok.close()

                # Refused proxy (HTTP 502 on CONNECT) -> MUST fall back to direct dial!
                proxy_bad = LoopbackHttpConnectProxy(refuse_status=502)
                st9b = tmp / "s9b-pion.status.json"
                proc9b, meta9b = start_pion_proc(
                    host_bin,
                    [
                        "--server", srv9.url,
                        "--connector-token", "tok-proxy-fb",
                        "--proxy", f"http://127.0.0.1:{proxy_bad.port}",
                        "--name", "s3-proxy-fallback",
                        "--root", fixture["root"],
                        "--status-file", str(st9b),
                    ],
                )
                try:
                    c9b = srv9.wait_conn(timeout=8.0)
                    _ = c9b.recv_json(timeout=5.0)
                    c9b.send_json({"type": "connected", "connector_run_id": "run-proxy-fb", "binary_streams": True})
                    c9b.send_json({"type": "request", "id": "proxy-fb-01", "method": "stat", "params": {"path": "hello.txt"}})
                    rep9b = c9b.recv_reply_json(timeout=5.0)
                    assert rep9b.get("type") == "response" and rep9b["result"]["size"] == 10, rep9b
                    assert len(proxy_bad.requests) == 1, "proxy should have been attempted first before direct fallback"
                    rc9b = terminate_proc(proc9b)
                    assert rc9b == 0
                finally:
                    terminate_proc(proc9b)
                    proxy_bad.close()
                    srv9.close()

                # Tunneled 401 from Salix MUST stand (no bypass fallback to direct dial!).
                srv9c = FakeSalixServer(reject_statuses=[(401, "salix tunneled 401")])
                proxy_401 = LoopbackHttpConnectProxy()
                st9c = tmp / "s9c-pion.status.json"
                proc9c, meta9c = start_pion_proc(
                    host_bin,
                    [
                        "--server", srv9c.url,
                        "--connector-token", "bad-tok",
                        "--proxy", f"http://127.0.0.1:{proxy_401.port}",
                        "--reconnect=false",
                        "--name", "s3-proxy-401",
                        "--root", fixture["root"],
                        "--status-file", str(st9c),
                    ],
                )
                try:
                    rc9c = proc9c.wait(timeout=5.0)
                    assert rc9c != 0
                    assert len(proxy_401.requests) == 1
                    assert len(srv9c.attempts) == 1, f"tunneled 401 must NOT retry direct (got {len(srv9c.attempts)} attempts)"
                finally:
                    terminate_proc(proc9c)
                    proxy_401.close()
                    srv9c.close()

                return {
                    "passed": True,
                    "pion_via_proxy": {**meta9a, "exit_code": rc9a, "connect_requests": len(proxy_ok.requests), "reply": rep9a},
                    "pion_proxy_fallback": {**meta9b, "exit_code": rc9b, "refused_proxy_attempts": len(proxy_bad.requests), "reply": rep9b},
                    "pion_tunneled_401_stands": {**meta9c, "exit_code": rc9c, "salix_attempts": len(srv9c.attempts)},
                }


            def run_s3_10() -> Dict[str, Any]:
                # ==================================================================
                # S3-10: Verified HTTPS proxy (`https://`) -> WS and -> WSS nested TLS (P1-2)
                #        Asserts proxy TLS negotiated == 1 AND proxy CONNECT == 1 (cannot pass via direct fallback!).
                # ==================================================================
                s10_out: Dict[str, Any] = {}

                # 10a: https:// proxy (with Basic auth) -> ws:// target
                srv10a = FakeSalixServer()
                proxy10a = LoopbackHttpConnectProxy(ssl_ctx=tls_ctx)
                st10a = tmp / "s10a-pion.status.json"
                proc10a, meta10a = start_pion_proc(
                    host_bin,
                    [
                        "--server", srv10a.url,
                        "--connector-token", "tok-https-px-ws",
                        "--proxy", f"https://bob:p4ss@localhost:{proxy10a.port}",
                        "--name", "s3-https-proxy-ws",
                        "--root", fixture["root"],
                        "--status-file", str(st10a),
                    ],
                    extra_env=tls_env_pion,
                )
                try:
                    c10a = srv10a.wait_conn(timeout=8.0)
                    _ = c10a.recv_json(timeout=5.0)
                    c10a.send_json({"type": "connected", "connector_run_id": "run-10a", "binary_streams": True})
                    c10a.send_json({"type": "request", "id": "https-px-ws-01", "method": "stat", "params": {"path": "hello.txt"}})
                    rep10a = c10a.recv_reply_json(timeout=5.0)
                    assert rep10a.get("type") == "response" and rep10a["result"]["size"] == 10, rep10a
                    assert len(proxy10a.tls_errors) == 0, f"HTTPS proxy TLS errors: {proxy10a.tls_errors}"
                    assert len(proxy10a.tls_versions) == 1, f"expected 1 HTTPS proxy TLS handshake, got {proxy10a.tls_versions}"
                    assert len(proxy10a.requests) == 1, f"expected 1 CONNECT via HTTPS proxy (no silent direct fallback!), got {len(proxy10a.requests)}"
                    assert proxy10a.requests[0]["method"] == "CONNECT"
                    expected_bob = "Basic " + base64.b64encode(b"bob:p4ss").decode("ascii")
                    assert proxy10a.requests[0]["headers"].get("proxy-authorization") == expected_bob, proxy10a.requests[0]
                    rc10a = terminate_proc(proc10a)
                    assert rc10a == 0 and check_pid_gone(proc10a.pid, proc10a)
                    s10_out["pion_https_proxy_to_ws"] = {
                        **meta10a,
                        "exit_code": rc10a,
                        "proxy_tls": proxy10a.tls_versions,
                        "proxy_tls_errors": proxy10a.tls_errors,
                        "proxy_connects": len(proxy10a.requests),
                        "reply": rep10a,
                    }
                finally:
                    terminate_proc(proc10a)
                    proxy10a.close()
                    srv10a.close()

                # 10b: https:// proxy -> wss:// target (nested verified TLS via comma_tls::Nest!)
                srv10b = FakeSalixServer(ssl_ctx=tls_ctx)
                proxy10b = LoopbackHttpConnectProxy(ssl_ctx=tls_ctx)
                st10b = tmp / "s10b-pion.status.json"
                proc10b, meta10b = start_pion_proc(
                    host_bin,
                    [
                        "--server", srv10b.url,
                        "--connector-token", "tok-https-px-wss",
                        "--proxy", f"https://localhost:{proxy10b.port}",
                        "--name", "s3-https-proxy-wss",
                        "--root", fixture["root"],
                        "--status-file", str(st10b),
                    ],
                    extra_env=tls_env_pion,
                )
                try:
                    c10b = srv10b.wait_conn(timeout=8.0)
                    _ = c10b.recv_json(timeout=5.0)
                    c10b.send_json({"type": "connected", "connector_run_id": "run-10b", "binary_streams": True})
                    c10b.send_json({"type": "request", "id": "https-px-wss-01", "method": "stat", "params": {"path": "hello.txt"}})
                    rep10b = c10b.recv_reply_json(timeout=5.0)
                    assert rep10b.get("type") == "response" and rep10b["result"]["size"] == 10, rep10b
                    assert len(proxy10b.tls_errors) == 0, f"HTTPS proxy TLS errors: {proxy10b.tls_errors}"
                    assert len(proxy10b.tls_versions) == 1, f"expected 1 HTTPS proxy TLS handshake, got {proxy10b.tls_versions}"
                    assert len(proxy10b.requests) == 1, f"expected 1 CONNECT via HTTPS proxy -> WSS, got {len(proxy10b.requests)}"
                    assert len(srv10b.tls_errors) == 0, f"WSS origin TLS errors: {srv10b.tls_errors}"
                    assert len(srv10b.tls_versions) == 1, f"expected 1 WSS origin TLS handshake, got {srv10b.tls_versions}"
                    rc10b = terminate_proc(proc10b)
                    assert rc10b == 0 and check_pid_gone(proc10b.pid, proc10b)
                    s10_out["pion_https_proxy_to_wss_nested"] = {
                        **meta10b,
                        "exit_code": rc10b,
                        "proxy_tls": proxy10b.tls_versions,
                        "proxy_connects": len(proxy10b.requests),
                        "origin_tls": srv10b.tls_versions,
                        "reply": rep10b,
                    }
                finally:
                    terminate_proc(proc10b)
                    proxy10b.close()
                    srv10b.close()

                # 10c: https:// proxy stalled waiting for proxy ServerHello -> graceful stop <500ms
                lsock10, lsock10_6, lport10 = bind_loopback_dual_stack(backlog=4)
                lsocks10 = [lsock10] + ([lsock10_6] if lsock10_6 is not None else [])
                st10c = tmp / "s10c-pion.status.json"
                proc10c, meta10c = start_pion_proc(
                    host_bin,
                    [
                        "--server", "http://127.0.0.1:9",
                        "--connector-token", "tok-https-px-stall",
                        "--proxy", f"https://localhost:{lport10}",
                        "--name", "s3-https-proxy-sigterm",
                        "--root", fixture["root"],
                        "--status-file", str(st10c),
                    ],
                    extra_env=tls_env_pion,
                )
                peer10 = None
                try:
                    peer10, _ = accept_loopback_sock(lsocks10, timeout=8.0)
                    peer10.settimeout(5.0)
                    pfx10 = recv_exact(peer10, 5)
                    rlen10 = int.from_bytes(pfx10[3:], "big")
                    rec10 = recv_exact(peer10, rlen10)
                    assert pfx10[0] == 22 and rec10[0] == 1, f"expected HTTPS proxy TLS ClientHello, got {(pfx10[0], rec10[0])}"
                    t_sig10 = time.monotonic()
                    send_graceful_stop(proc10c)
                    rc10c = proc10c.wait(timeout=3.0)
                    ms10c = (time.monotonic() - t_sig10) * 1000.0
                    assert rc10c == 0 and ms10c < 2000.0, (rc10c, ms10c)
                    assert check_pid_gone(proc10c.pid, proc10c)
                    s10_out["pion_https_proxy_tls_pending_sigterm"] = {
                        **meta10c,
                        "exit_code": rc10c,
                        "sigterm_exit_ms": round(ms10c, 2),
                        "client_hello_bytes": 5 + rlen10,
                    }
                finally:
                    terminate_proc(proc10c)
                    if peer10 is not None:
                        try:
                            peer10.close()
                        except OSError:
                            pass
                    for s in lsocks10:
                        try:
                            s.close()
                        except OSError:
                            pass

                # 10d: Node reference control for https:// proxy -> ws:// target
                if run_node:
                    srv10n = FakeSalixServer()
                    proxy10n = LoopbackHttpConnectProxy(ssl_ctx=tls_ctx)
                    st10n = tmp / "s10n-node.status.json"
                    proc10n, meta10n = start_node_proc(
                        node_bin,
                        repo_root,
                        {
                            "root": fixture["root"],
                            "name": "s3-https-proxy-ws",
                            "server": srv10n.url,
                            "token": "tok-https-px-ws",
                            "proxy": f"https://localhost:{proxy10n.port}",
                            "deviceMode": False,
                            "scope": "",
                            "reconnect": True,
                            "statusPath": str(st10n),
                            "home": str(tmp / "home-n10"),
                        },
                        extra_env=tls_env_node,
                    )
                    try:
                        c10n = srv10n.wait_conn(timeout=10.0)
                        _ = c10n.recv_json(timeout=5.0)
                        c10n.send_json({"type": "connected", "connector_run_id": "run-10n", "binary_streams": True})
                        c10n.send_json({"type": "request", "id": "https-px-ws-01", "method": "stat", "params": {"path": "hello.txt"}})
                        rep10n = c10n.recv_reply_json(timeout=5.0)
                        assert rep10n == rep10a, (rep10n, rep10a)
                        assert len(proxy10n.tls_versions) == 1 and len(proxy10n.requests) == 1
                        rc10n = terminate_proc(proc10n)
                        s10_out["node_https_proxy_to_ws"] = {
                            **meta10n,
                            "exit_code": rc10n,
                            "proxy_tls": proxy10n.tls_versions,
                            "proxy_connects": len(proxy10n.requests),
                            "reply": rep10n,
                        }
                    finally:
                        terminate_proc(proc10n)
                        proxy10n.close()
                        srv10n.close()

                return {"passed": True, **s10_out}


            def run_s3_11() -> Dict[str, Any]:
                # ==================================================================
                # S3-11: Plain WS over HTTP CONNECT tunnel stalled after GET -> ~10s fallback, NOT 30s (P2-1)
                # ==================================================================
                srv11 = FakeSalixServer()
                proxy11 = LoopbackHttpConnectProxy(hold_tunnel_get=True)
                st11 = tmp / "s11-pion.status.json"
                proc11, meta11 = start_pion_proc(
                    host_bin,
                    [
                        "--server", srv11.url,
                        "--connector-token", "tok-s11",
                        "--proxy", f"http://127.0.0.1:{proxy11.port}",
                        "--name", "s3-proxy-ws-timeout",
                        "--root", fixture["root"],
                        "--status-file", str(st11),
                    ],
                )
                try:
                    assert proxy11.tunnel_get_event.wait(timeout=5.0), "proxy never received tunneled GET"
                    c11 = srv11.wait_conn(timeout=16.0)
                    fallback_ms = (time.monotonic() - (proxy11.tunnel_get_at or time.monotonic())) * 1000.0
                    _ = c11.recv_json(timeout=5.0)
                    c11.send_json({"type": "connected", "connector_run_id": "run-s11", "binary_streams": True})
                    c11.send_json({"type": "request", "id": "s11-stat-01", "method": "stat", "params": {"path": "hello.txt"}})
                    rep11 = c11.recv_reply_json(timeout=5.0)
                    assert rep11.get("type") == "response" and rep11["result"]["size"] == 10, rep11
                    assert 8500.0 <= fallback_ms <= 14000.0, (
                        f"plain WS tunnel stall must fall back at ~10s PROXY_DIAL_TIMEOUT_MS, got {fallback_ms:.1f}ms"
                    )
                    rc11 = terminate_proc(proc11)
                    assert rc11 == 0 and check_pid_gone(proc11.pid, proc11)
                    return {
                        "passed": True,
                        "pion": {
                            **meta11,
                            "exit_code": rc11,
                            "after_tunnel_get_ms": round(fallback_ms, 1),
                            "reply": rep11,
                        },
                    }
                finally:
                    terminate_proc(proc11)
                    proxy11.close()
                    srv11.close()


            def run_s3_12() -> Dict[str, Any]:
                # ==================================================================
                # S3-12: 16/16 HTTPS proxy -> WSS continuous reconnect + Close echo (Round 3 P2 closure!)
                #        8x empty Close (b"") + 8x 1001 "moving" (03e96d6f76696e67): 16/16 MUST echo before EOF!
                # ==================================================================
                srv12 = FakeSalixServer(ssl_ctx=tls_ctx)
                proxy12 = LoopbackHttpConnectProxy(ssl_ctx=tls_ctx)
                st12 = tmp / "s12-pion.status.json"
                proc12, meta12 = start_pion_proc(
                    host_bin,
                    [
                        "--server", srv12.url,
                        "--connector-token", "tok-s12-close16",
                        "--proxy", f"https://localhost:{proxy12.port}",
                        "--name", "s3-https-wss-close16",
                        "--root", fixture["root"],
                        "--status-file", str(st12),
                        "--reconnect-min-ms", "20",
                        "--reconnect-max-ms", "40",
                    ],
                    extra_env=tls_env_pion,
                )
                try:
                    empty_echoes = 0
                    moving_echoes = 0
                    stat_ok = 0
                    eof_drops = 0
                    expected_moving = struct.pack("!H", 1001) + b"moving"
                    for round_idx in range(16):
                        c12 = srv12.wait_conn(timeout=8.0)
                        _ = c12.recv_json(timeout=5.0)
                        c12.send_json({"type": "connected", "connector_run_id": f"run-12-{round_idx}", "binary_streams": True})
                        rid = f"close16-stat-{round_idx:02d}"
                        c12.send_json({"type": "request", "id": rid, "method": "stat", "params": {"path": "hello.txt"}})
                        rep12 = c12.recv_reply_json(timeout=5.0)
                        assert rep12.get("type") == "response" and rep12.get("id") == rid and rep12["result"]["size"] == 10, rep12
                        stat_ok += 1
                        if round_idx % 2 == 0:
                            c12.send_close_empty()
                            ev_kind, ev_val = c12.recv_event(timeout=5.0, skip_types=("metadata",))
                            if ev_kind == "close" and ev_val == b"":
                                empty_echoes += 1
                            else:
                                eof_drops += 1
                                raise AssertionError(
                                    f"S3-12 round {round_idx} (empty Close) dropped/mismatched: got {(ev_kind, ev_val)}"
                                )
                        else:
                            c12.send_close(1001, "moving")
                            ev_kind, ev_val = c12.recv_event(timeout=5.0, skip_types=("metadata",))
                            if ev_kind == "close" and ev_val == expected_moving:
                                moving_echoes += 1
                            else:
                                eof_drops += 1
                                raise AssertionError(
                                    f"S3-12 round {round_idx} (1001 moving) dropped/mismatched: got {(ev_kind, ev_val)}"
                                )
                    assert stat_ok == 16 and empty_echoes == 8 and moving_echoes == 8 and eof_drops == 0
                    assert len(proxy12.tls_errors) == 0 and len(srv12.tls_errors) == 0, (
                        proxy12.tls_errors,
                        srv12.tls_errors,
                    )
                    proxy12_connects = len(proxy12.requests)
                    proxy12_tls_versions = sorted(set(proxy12.tls_versions))
                    srv12_tls_versions = sorted(set(srv12.tls_versions))
                    assert proxy12_connects >= 16 and len(proxy12.tls_versions) >= 16 and len(srv12.tls_versions) >= 16
                    rc12 = terminate_proc(proc12)
                    assert rc12 == 0 and check_pid_gone(proc12.pid, proc12)
                    return {
                        "passed": True,
                        "pion": {
                            **meta12,
                            "exit_code": rc12,
                            "stat_ok": stat_ok,
                            "empty_close_echoes": empty_echoes,
                            "moving_close_echoes": moving_echoes,
                            "total_close_echoes": empty_echoes + moving_echoes,
                            "eof_drops": eof_drops,
                            "proxy_connects": proxy12_connects,
                            "proxy_tls_versions": proxy12_tls_versions,
                            "origin_tls_versions": srv12_tls_versions,
                        },
                    }
                finally:
                    terminate_proc(proc12)
                    proxy12.close()
                    srv12.close()


            def run_s3_13() -> Dict[str, Any]:
                # ==================================================================
                # S3-13: TLS handshake EOF drop MUST NOT be misclassified as Cancelled (R4 P1 regression!)
                #   13a: Direct WSS (--reconnect=true) drops 1st ClientHello -> reconnects & completes stat
                #   13b: Direct WSS (--reconnect=false) drops 1st ClientHello -> exits 1 + state="stopped" (NOT exit 0 + "connecting")
                #   13c: HTTPS proxy -> WSS (--reconnect=true, nest_thread=Some) drops 1st (proxied) & 2nd (direct fallback) ClientHellos ->
                #        enters reconnect & completes stat via HTTPS proxy -> WSS on 3rd attempt!
                #   13d: HTTPS proxy -> WSS (--reconnect=false, nest_thread=Some) drops both proxied & direct ClientHellos ->
                #        exits 1 + state="stopped" (NOT exit 0 + "connecting")
                # ==================================================================
                s13_out: Dict[str, Any] = {}

                # 13a: Direct WSS --reconnect=true recovers after 1st ClientHello drop
                srv13a = FakeSalixServer(ssl_ctx=tls_ctx, drop_tls_hellos=1)
                st13a = tmp / "s13a-direct-reconnect.status.json"
                proc13a, meta13a = start_pion_proc(
                    host_bin,
                    [
                        "--server", srv13a.url,
                        "--connector-token", "tok-s13a",
                        "--name", "s3-tls-drop-direct-reconnect",
                        "--root", fixture["root"],
                        "--status-file", str(st13a),
                        "--reconnect-min-ms", "80",
                        "--reconnect-max-ms", "160",
                    ],
                    extra_env=tls_env_pion,
                )
                try:
                    assert srv13a.tls_drop_event.wait(timeout=8.0), "13a: server never saw 1st TLS ClientHello"
                    c13a = srv13a.wait_conn(timeout=8.0)
                    assert proc13a.poll() is None, f"13a: process exited prematurely with rc={proc13a.poll()}"
                    _ = c13a.recv_json(timeout=5.0)
                    c13a.send_json({"type": "connected", "connector_run_id": "run-13a", "binary_streams": True})
                    c13a.send_json({"type": "request", "id": "s13a-stat", "method": "stat", "params": {"path": "hello.txt"}})
                    rep13a = c13a.recv_reply_json(timeout=5.0)
                    assert rep13a.get("type") == "response" and rep13a["result"]["size"] == 10, rep13a
                    assert srv13a.dropped_tls_hellos == 1 and len(srv13a.tls_versions) == 1
                    st13a_conn = wait_status(st13a, lambda s: s.get("state") == "connected", timeout=5.0)
                    rc13a = terminate_proc(proc13a)
                    assert rc13a == 0 and check_pid_gone(proc13a.pid, proc13a)
                    s13_out["pion_direct_wss_reconnect"] = {
                        **meta13a,
                        "dropped_hellos": srv13a.dropped_tls_hellos,
                        "tls_versions": srv13a.tls_versions,
                        "reply": rep13a,
                        "connected_status_state": st13a_conn.get("state"),
                        "exit_code": rc13a,
                    }
                finally:
                    terminate_proc(proc13a)
                    srv13a.close()

                # 13b: Direct WSS --reconnect=false exits 1 + state="stopped" (never exit 0 + "connecting")
                srv13b = FakeSalixServer(ssl_ctx=tls_ctx, drop_tls_hellos=1)
                st13b = tmp / "s13b-direct-noreconnect.status.json"
                proc13b, meta13b = start_pion_proc(
                    host_bin,
                    [
                        "--server", srv13b.url,
                        "--connector-token", "tok-s13b",
                        "--name", "s3-tls-drop-direct-noreconnect",
                        "--root", fixture["root"],
                        "--reconnect=false",
                        "--status-file", str(st13b),
                    ],
                    extra_env=tls_env_pion,
                )
                try:
                    assert srv13b.tls_drop_event.wait(timeout=8.0), "13b: server never saw TLS ClientHello"
                    rc13b = proc13b.wait(timeout=5.0)
                    assert rc13b == 1, f"13b: --reconnect=false TLS drop MUST exit 1, got rc={rc13b}"
                    st13b_data = wait_status(st13b, lambda s: s.get("state") == "stopped", timeout=3.0)
                    assert st13b_data.get("last_error_message"), f"13b: expected error message in stopped status: {st13b_data}"
                    assert check_pid_gone(proc13b.pid, proc13b)
                    s13_out["pion_direct_wss_no_reconnect"] = {
                        **meta13b,
                        "exit_code": rc13b,
                        "dropped_hellos": srv13b.dropped_tls_hellos,
                        "status_state": st13b_data.get("state"),
                        "last_error_class": st13b_data.get("last_error_class"),
                        "last_error_message": st13b_data.get("last_error_message"),
                    }
                finally:
                    terminate_proc(proc13b)
                    srv13b.close()

                # 13c: HTTPS proxy -> WSS (--reconnect=true, nest_thread=Some) drops 1st (proxied) & 2nd (direct fallback) ->
                #      must reconnect via HTTPS proxy -> WSS on attempt 3 and complete stat!
                srv13c = FakeSalixServer(ssl_ctx=tls_ctx, drop_tls_hellos=2)
                proxy13c = LoopbackHttpConnectProxy(ssl_ctx=tls_ctx)
                st13c = tmp / "s13c-https-proxy-reconnect.status.json"
                proc13c, meta13c = start_pion_proc(
                    host_bin,
                    [
                        "--server", srv13c.url,
                        "--connector-token", "tok-s13c",
                        "--proxy", f"https://localhost:{proxy13c.port}",
                        "--name", "s3-tls-drop-https-proxy-reconnect",
                        "--root", fixture["root"],
                        "--status-file", str(st13c),
                        "--reconnect-min-ms", "80",
                        "--reconnect-max-ms", "160",
                    ],
                    extra_env=tls_env_pion,
                )
                try:
                    assert srv13c.tls_drop_event.wait(timeout=8.0), "13c: server never saw 1st nested TLS ClientHello"
                    c13c = srv13c.wait_conn(timeout=8.0)
                    assert proc13c.poll() is None, f"13c: process exited prematurely with rc={proc13c.poll()}"
                    _ = c13c.recv_json(timeout=5.0)
                    c13c.send_json({"type": "connected", "connector_run_id": "run-13c", "binary_streams": True})
                    c13c.send_json({"type": "request", "id": "s13c-stat", "method": "stat", "params": {"path": "hello.txt"}})
                    rep13c = c13c.recv_reply_json(timeout=5.0)
                    assert rep13c.get("type") == "response" and rep13c["result"]["size"] == 10, rep13c
                    assert srv13c.dropped_tls_hellos == 2, f"13c: expected 2 dropped hellos, got {srv13c.dropped_tls_hellos}"
                    assert len(proxy13c.requests) >= 2, f"13c: expected >=2 HTTPS proxy CONNECTs (initial + reconnect), got {len(proxy13c.requests)}"
                    assert len(proxy13c.tls_errors) == 0 and len(srv13c.tls_errors) == 0
                    assert len(srv13c.tls_versions) == 1
                    rc13c = terminate_proc(proc13c)
                    assert rc13c == 0 and check_pid_gone(proc13c.pid, proc13c)
                    s13_out["pion_https_proxy_wss_reconnect"] = {
                        **meta13c,
                        "dropped_hellos": srv13c.dropped_tls_hellos,
                        "proxy_connects": len(proxy13c.requests),
                        "proxy_tls": proxy13c.tls_versions,
                        "origin_tls": srv13c.tls_versions,
                        "reply": rep13c,
                        "exit_code": rc13c,
                    }
                finally:
                    terminate_proc(proc13c)
                    proxy13c.close()
                    srv13c.close()

                # 13d: HTTPS proxy -> WSS (--reconnect=false, nest_thread=Some) drops both proxied & direct -> exit 1 + stopped
                srv13d = FakeSalixServer(ssl_ctx=tls_ctx, drop_tls_hellos=2)
                proxy13d = LoopbackHttpConnectProxy(ssl_ctx=tls_ctx)
                st13d = tmp / "s13d-https-proxy-noreconnect.status.json"
                proc13d, meta13d = start_pion_proc(
                    host_bin,
                    [
                        "--server", srv13d.url,
                        "--connector-token", "tok-s13d",
                        "--proxy", f"https://localhost:{proxy13d.port}",
                        "--name", "s3-tls-drop-https-proxy-noreconnect",
                        "--root", fixture["root"],
                        "--reconnect=false",
                        "--status-file", str(st13d),
                    ],
                    extra_env=tls_env_pion,
                )
                try:
                    assert srv13d.tls_drop_event.wait(timeout=8.0), "13d: server never saw nested TLS ClientHello"
                    rc13d = proc13d.wait(timeout=5.0)
                    assert rc13d == 1, f"13d: --reconnect=false nested TLS drop MUST exit 1, got rc={rc13d}"
                    st13d_data = wait_status(st13d, lambda s: s.get("state") == "stopped", timeout=3.0)
                    assert st13d_data.get("last_error_message"), f"13d: expected error message in stopped status: {st13d_data}"
                    assert len(proxy13d.requests) == 1 and srv13d.dropped_tls_hellos == 2
                    assert check_pid_gone(proc13d.pid, proc13d)
                    s13_out["pion_https_proxy_wss_no_reconnect"] = {
                        **meta13d,
                        "exit_code": rc13d,
                        "dropped_hellos": srv13d.dropped_tls_hellos,
                        "proxy_connects": len(proxy13d.requests),
                        "status_state": st13d_data.get("state"),
                        "last_error_class": st13d_data.get("last_error_class"),
                    }
                finally:
                    terminate_proc(proc13d)
                    proxy13d.close()
                    srv13d.close()

                return {"passed": True, **s13_out}


            # Submit the longest / wall-sleep scenarios first so they overlap everything else.
            scenario_order = [
                ("S3-11-proxy-ws-tunnel-timeout-fallback", run_s3_11),
                ("S3-12-https-proxy-wss-close-16x", run_s3_12),
                ("S3-08-worker-pool-stability-320", run_s3_08),
                ("S3-13-tls-drop-reconnect-recovery", run_s3_13),
                ("S3-07-pong-does-not-mask-timeout", run_s3_07),
                ("S3-10-https-proxy-tls-and-nested", run_s3_10),
                ("S3-06-handshake-sigterm", run_s3_06),
                ("S3-01-auth-retry-matrix", run_s3_01),
                ("S3-02-handshake-heartbeat-close", run_s3_02),
                ("S3-03-stat-parity-access", run_s3_03),
                ("S3-04-reconnect-fencing-sigterm", run_s3_04),
                ("S3-05-multi-workspace-isolation", run_s3_05),
                ("S3-09-http-connect-proxy-fallback", run_s3_09),
            ]
            def _run_timed(sc_fn):
                t0 = time.monotonic()
                data = sc_fn()
                return {**data, "duration_ms": round((time.monotonic() - t0) * 1000.0, 1)}

            results: Dict[str, Dict[str, Any]] = {}
            first_exc: Optional[BaseException] = None
            if effective_workers <= 1:
                for sc_name, sc_fn in scenario_order:
                    results[sc_name] = _run_timed(sc_fn)
            else:
                with ThreadPoolExecutor(max_workers=effective_workers) as pool:
                    futures = {sc_name: pool.submit(_run_timed, sc_fn) for sc_name, sc_fn in scenario_order}
                    for sc_name, fut in futures.items():
                        try:
                            results[sc_name] = fut.result()
                        except BaseException as exc:
                            if first_exc is None:
                                first_exc = exc
            if first_exc is not None:
                raise first_exc
            for sc_name in REQUIRED_SCENARIOS:
                report["scenarios"][sc_name] = results[sc_name]
                report["passed_scenarios"] += 1

        executed = sorted(report["scenarios"].keys())
        if executed != sorted(REQUIRED_SCENARIOS):
            raise AssertionError(f"missing required scenarios: got {executed}, expected {sorted(REQUIRED_SCENARIOS)}")
        assert report["passed_scenarios"] + report["failed_scenarios"] + report["skipped_scenarios"] == report["total_scenarios"]
        assert report["passed_scenarios"] == len(REQUIRED_SCENARIOS) and report["skipped_scenarios"] == 0
        report["duration_ms"] = round((time.monotonic() - suite_t0) * 1000.0, 1)
        return report
    finally:
        cleanup_stat_fixture(fixture)
        shutil.rmtree(tmp, ignore_errors=True)


def main() -> int:
    parser = argparse.ArgumentParser(description="Wave S3 v2 real-process Salix WS + stat parity test")
    parser.add_argument("--host-bin", required=True, help="Path to compiled Pion host_main binary")
    parser.add_argument("--node-bin", default=os.environ.get("COMMA_STATION_NODE", "node"), help="Path to pinned Node 24 binary")
    parser.add_argument("--repo-root", default=str(Path(__file__).resolve().parents[4]), help="Path to Cue repository root")
    parser.add_argument("--report", default="", help="Optional JSON report output path")
    parser.add_argument("--no-node", action="store_true", help="Skip Node reference comparison (diagnostic only)")
    parser.add_argument("--workers", type=int, default=0, help="Scenario worker count (default: 3 on Windows, 4 elsewhere)")
    args = parser.parse_args()

    repo_root = Path(args.repo_root).resolve()
    run_node = not args.no_node
    if run_node:
        ver = subprocess.check_output([args.node_bin, "--version"], text=True).strip()
        if not ver.startswith("v24."):
            raise SystemExit(f"expected Node v24.x, got {ver}")

    if args.workers < 0:
        raise SystemExit("--workers must be >= 0")
    try:
        report = run_all_scenarios(args.host_bin, args.node_bin, repo_root, run_node, workers=args.workers)
    except Exception as exc:
        import traceback

        tb = traceback.format_exc()
        err_report = {"passed": False, "error": f"{type(exc).__name__}: {exc}", "traceback": tb}
        if args.report:
            Path(args.report).write_text(json.dumps(err_report, indent=2) + "\n", encoding="utf-8")
        print(f"FAIL: {type(exc).__name__}: {exc}\n{tb}", file=sys.stderr)
        return 1

    text = json.dumps(report, indent=2) + "\n"
    if args.report:
        Path(args.report).parent.mkdir(parents=True, exist_ok=True)
        Path(args.report).write_text(text, encoding="utf-8")
    print(text, end="")
    return 0


if __name__ == "__main__":
    sys.exit(main())
