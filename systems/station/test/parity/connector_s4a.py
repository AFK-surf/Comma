#!/usr/bin/env python3
"""Wave S4a real-process Salix WSS parity test: core filesystem (6 methods) + device_access + scope gate.

Drives BOTH the real Node 24 Station (`systems/station/src/connector/connector.ts`) and the real
Pion binary (`host_main connect`) against a local verified-TLS WSS Salix mock across:
  1. S4a-01-read-parity         : read (full, offset/limit, CRLF, lossy UTF-8, >10 MiB cap, EISDIR/ENOENT/ENOTDIR/NUL)
  2. S4a-02-write-parity        : write (nested mkdir, overwrite, append, empty, >10 MiB cap, EISDIR, EACCES, NUL)
  3. S4a-03-delete-parity       : delete (file, empty dir, non-empty ENOTEMPTY, recursive tree, recursive missing, symlinks)
  4. S4a-04-list-parity         : list (root/subdir, sorted fields, follows valid symlink, skips broken symlink, ENOTDIR/ENOENT)
  5. S4a-05-glob-parity         : glob (wildcards, classes, escapes, displayPath, symlinked dir, missing/NUL, 1000/1005 cap)
  6. S4a-06-grep-parity         : grep (literal, regex, glob filter, CRLF, empty pattern, invalid regex, 1000 cap, FIFO skip)
  7. S4a-07-scope-matrix-parity : off / read / full / non-device local_file_read matrix across all 8 methods + exec + unknown
  8. S4a-08-device-access-live  : live WSS device_access transitions (3-state + allow_operations + metadata + status + config.json restart)

Every scenario is isolated in try/except so the full matrix ALWAYS executes to completion and reports
all failed scenarios with actual Node vs Pion replies before returning non-zero.
"""

from __future__ import annotations

import argparse
import base64
import hashlib
import json
import os
import platform
import queue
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
import traceback
import urllib.parse
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from typing import Any, Callable, Dict, List, Optional, Tuple

WS_GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
IS_WINDOWS = platform.system() == "Windows"
MAX_FILE_BYTES = 10 * 1024 * 1024
_SESSION_SEQ_LOCK = threading.Lock()
_SESSION_SEQ = 0


def _next_session_id() -> int:
    global _SESSION_SEQ
    with _SESSION_SEQ_LOCK:
        _SESSION_SEQ += 1
        return _SESSION_SEQ

REQUIRED_SCENARIOS = [
    "S4a-01-read-parity",
    "S4a-02-write-parity",
    "S4a-03-delete-parity",
    "S4a-04-list-parity",
    "S4a-05-glob-parity",
    "S4a-06-grep-parity",
    "S4a-07-scope-matrix-parity",
    "S4a-08-device-access-live",
]

NODE_BOOTSTRAP = r"""
import { Effect, Fiber } from "effect";
import { makeConnector } from "./src/connector/connector.ts";
import { computerAccess, memoryAccess } from "./src/device/access.ts";
import { ConfigFile } from "./src/ops/config.ts";

const cfg = JSON.parse(process.env.S4A_NODE_CFG);
const keepalive = setInterval(() => {}, 60_000);
let access;
if (cfg.stationDataDir) {
  access = computerAccess(new ConfigFile(cfg.stationDataDir));
} else if (cfg.deviceAccess) {
  access = memoryAccess();
  access.set(cfg.deviceAccess);
}
const c = makeConnector({
  root: cfg.root,
  name: cfg.name,
  server: cfg.server,
  token: cfg.token ?? "",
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
    def __init__(self, conn_index: int, sock: socket.socket, path: str, headers: Dict[str, str]) -> None:
        self.conn_index = conn_index
        self.sock = sock
        self.path = path
        self.headers = headers
        self.query = urllib.parse.parse_qs(urllib.parse.urlsplit(path).query, keep_blank_values=True)
        self.inbox: "queue.Queue[Tuple[str, Any]]" = queue.Queue()
        self.closed = threading.Event()
        self._send_lock = threading.Lock()
        self._reader = threading.Thread(target=self._read_loop, daemon=True)
        self._reader.start()

    def _read_loop(self) -> None:
        try:
            while not self.closed.is_set():
                op, payload = ws_read_frame(self.sock)
                if op == 1:
                    self.inbox.put(("text", payload.decode("utf-8")))
                elif op == 2:
                    self.inbox.put(("binary", payload))
                elif op == 9:
                    with self._send_lock:
                        ws_send_frame(self.sock, 10, payload)
                elif op == 10:
                    pass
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

    def recv_json(self, timeout: float = 15.0, skip_types: Tuple[str, ...] = ()) -> Dict[str, Any]:
        deadline = time.monotonic() + timeout
        while True:
            rem = deadline - time.monotonic()
            if rem <= 0:
                raise TimeoutError("timed out waiting for JSON message")
            kind, payload = self.inbox.get(timeout=rem)
            if kind == "text":
                obj = json.loads(payload)
                if obj.get("type") == "request" and obj.get("method") == "task.hello":
                    self.send_json({"id": obj["id"], "type": "response", "result": {"ok": True}})
                    continue
                if obj.get("type") in skip_types:
                    continue
                return obj
            if kind in ("close", "eof"):
                raise EOFError(f"connection ended while waiting for JSON: {kind} {payload}")

    def request(
        self,
        req_id: str,
        method: str,
        params: Optional[Dict[str, Any]] = None,
        timeout: float = 15.0,
        collect_metadata: bool = False,
    ) -> Tuple[Dict[str, Any], List[Dict[str, Any]]]:
        req: Dict[str, Any] = {"type": "request", "id": req_id, "method": method}
        if params is not None:
            req["params"] = params
        self.send_json(req)
        metas: List[Dict[str, Any]] = []
        deadline = time.monotonic() + timeout
        while True:
            rem = deadline - time.monotonic()
            if rem <= 0:
                raise TimeoutError(f"timed out waiting for reply to {req_id} ({method})")
            msg = self.recv_json(timeout=rem)
            if msg.get("type") == "metadata":
                if collect_metadata:
                    metas.append(msg)
                continue
            if msg.get("id") != req_id:
                raise AssertionError(f"reply id mismatch: expected {req_id}, got {msg}")
            return msg, metas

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


def generate_localhost_tls_material(tmp_dir: Path) -> Tuple[Path, ssl.SSLContext]:
    tls_dir = tmp_dir / "tls"
    tls_dir.mkdir(parents=True, exist_ok=True)
    ca_key = tls_dir / "ca.key"
    ca_crt = tls_dir / "ca.crt"
    srv_key = tls_dir / "srv.key"
    srv_csr = tls_dir / "srv.csr"
    srv_crt = tls_dir / "srv.crt"
    srv_ext = tls_dir / "srv.ext"
    srv_ext.write_text(
        "basicConstraints=CA:FALSE\n"
        "keyUsage=critical,digitalSignature,keyEncipherment\n"
        "extendedKeyUsage=serverAuth\n"
        "subjectAltName=DNS:localhost,IP:127.0.0.1\n",
        encoding="utf-8",
    )
    subprocess.run(
        [
            "openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes",
            "-keyout", str(ca_key), "-out", str(ca_crt),
            "-days", "1", "-subj", "/CN=s4a-loopback-ca",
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


class TempCaTrust:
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


class FakeSalixServer:
    def __init__(self, ssl_ctx: Optional[ssl.SSLContext] = None) -> None:
        self.ssl_ctx = ssl_ctx
        self.sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        self.sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        self.sock.bind(("127.0.0.1", 0))
        self.sock.listen(16)
        self.port = self.sock.getsockname()[1]
        self.url = f"https://localhost:{self.port}" if ssl_ctx else f"http://127.0.0.1:{self.port}"
        self.accepted: "queue.Queue[FakeSalixConn]" = queue.Queue()
        self._conns: List[FakeSalixConn] = []
        self._stop = threading.Event()
        self._lock = threading.Lock()
        self._thread = threading.Thread(target=self._accept_loop, daemon=True)
        self._thread.start()

    def _accept_loop(self) -> None:
        self.sock.settimeout(0.2)
        idx = 0
        while not self._stop.is_set():
            try:
                client, _ = self.sock.accept()
            except socket.timeout:
                continue
            except OSError:
                break
            idx += 1
            threading.Thread(target=self._handle_client, args=(idx, client), daemon=True).start()

    def _handle_client(self, idx: int, client: socket.socket) -> None:
        try:
            client.settimeout(8.0)
            if self.ssl_ctx is not None:
                client = self.ssl_ctx.wrap_socket(client, server_side=True)
            raw = bytearray()
            while b"\r\n\r\n" not in raw:
                chunk = client.recv(4096)
                if not chunk:
                    client.close()
                    return
                raw.extend(chunk)
            head_bytes = bytes(raw[: raw.index(b"\r\n\r\n")])
            lines = head_bytes.decode("utf-8", errors="replace").split("\r\n")
            req_parts = lines[0].split(" ")
            path = req_parts[1] if len(req_parts) >= 2 else "/"
            headers: Dict[str, str] = {}
            for line in lines[1:]:
                if ":" in line:
                    k, v = line.split(":", 1)
                    headers[k.strip().lower()] = v.strip()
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
        try:
            self.sock.close()
        except OSError:
            pass
        with self._lock:
            for c in self._conns:
                c.drop()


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


def wait_status(path: Path, predicate: Callable[[Dict[str, Any]], bool], timeout: float = 8.0) -> Dict[str, Any]:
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


def start_pion(
    host_bin: str,
    server_url: str,
    root: str,
    status_path: Path,
    extra_args: List[str],
    tls_env: Dict[str, str],
) -> subprocess.Popen:
    cmd = [
        host_bin,
        "connect",
        "--server", server_url,
        "--connector-token", "tok-s4a",
        "--name", "s4a-pion",
        "--root", root,
        "--status-file", str(status_path),
        "--reconnect=false",
    ] + extra_args
    env = os.environ.copy()
    env.update(tls_env)
    kwargs: Dict[str, Any] = {"env": env, "stdout": subprocess.PIPE, "stderr": subprocess.PIPE, "text": True}
    if IS_WINDOWS:
        kwargs["creationflags"] = subprocess.CREATE_NEW_PROCESS_GROUP
    return subprocess.Popen(cmd, **kwargs)


def start_node(
    node_bin: str,
    repo_root: Path,
    cfg: Dict[str, Any],
    tls_env: Dict[str, str],
) -> subprocess.Popen:
    env = os.environ.copy()
    env.update(tls_env)
    env["S4A_NODE_CFG"] = json.dumps(cfg)
    cmd = [node_bin, "--input-type=module", "-e", NODE_BOOTSTRAP]
    return subprocess.Popen(
        cmd,
        cwd=str(repo_root / "systems" / "station"),
        env=env,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )


class DualSession:
    """Manages paired Pion (+ optional Node) live WSS connector instances on separate identical roots."""

    def __init__(
        self,
        host_bin: str,
        node_bin: str,
        repo_root: Path,
        run_node: bool,
        tls_ctx: ssl.SSLContext,
        tls_env_pion: Dict[str, str],
        tls_env_node: Dict[str, str],
        tmp_dir: Path,
        pion_root: Path,
        node_root: Optional[Path],
        device_mode: bool = True,
        access: str = "full",
        scope: str = "",
        pion_extra_args: Optional[List[str]] = None,
        node_station_data_dir: Optional[Path] = None,
        owner_user_id: str = "usr_s4a_owner",
    ) -> None:
        session_id = _next_session_id()
        self.srv_pion = FakeSalixServer(ssl_ctx=tls_ctx)
        self.st_pion = tmp_dir / f"pion-{session_id}.status.json"
        p_args = list(pion_extra_args or [])
        if device_mode:
            if "--device" not in p_args and "--access" not in p_args:
                p_args.extend(["--device", "--access", access])
        elif scope:
            p_args.extend(["--scope", scope])
        self.proc_pion = start_pion(host_bin, self.srv_pion.url, str(pion_root), self.st_pion, p_args, tls_env_pion)
        self.conn_pion = self.srv_pion.wait_conn(timeout=10.0)
        self.init_meta_pion = self.conn_pion.recv_json(timeout=5.0)
        self.conn_pion.send_json({
            "type": "connected",
            "connector_run_id": "run-s4a-pion",
            "device_id": "dev-s4a-pion",
            "connector_id": "conn-s4a-pion",
            "owner_user_id": owner_user_id,
            "connection_generation": 1,
            "binary_streams": True,
        })

        self.srv_node: Optional[FakeSalixServer] = None
        self.proc_node: Optional[subprocess.Popen] = None
        self.conn_node: Optional[FakeSalixConn] = None
        self.init_meta_node: Optional[Dict[str, Any]] = None
        self.st_node: Optional[Path] = None
        if run_node and node_root is not None:
            self.srv_node = FakeSalixServer(ssl_ctx=tls_ctx)
            self.st_node = tmp_dir / f"node-{session_id}.status.json"
            node_cfg: Dict[str, Any] = {
                "root": str(node_root),
                "name": "s4a-node",
                "server": self.srv_node.url,
                "token": "tok-s4a",
                "deviceMode": device_mode,
                "scope": scope if not device_mode else ("" if access == "full" else "local_file_read"),
                "reconnect": False,
                "statusPath": str(self.st_node),
                "home": str(tmp_dir / f"home-node-{session_id}"),
            }
            if node_station_data_dir is not None:
                node_cfg["stationDataDir"] = str(node_station_data_dir)
            elif device_mode:
                node_cfg["deviceAccess"] = access
            self.proc_node = start_node(node_bin, repo_root, node_cfg, tls_env_node)
            self.conn_node = self.srv_node.wait_conn(timeout=12.0)
            self.init_meta_node = self.conn_node.recv_json(timeout=5.0)
            self.conn_node.send_json({
                "type": "connected",
                "connector_run_id": "run-s4a-node",
                "device_id": "dev-s4a-node",
                "connector_id": "conn-s4a-node",
                "owner_user_id": owner_user_id,
                "connection_generation": 1,
                "binary_streams": True,
            })

    def call_both(
        self,
        req_id: str,
        method: str,
        params: Optional[Dict[str, Any]] = None,
        collect_metadata: bool = False,
    ) -> Tuple[Dict[str, Any], List[Dict[str, Any]], Optional[Dict[str, Any]], List[Dict[str, Any]]]:
        p_rep, p_meta = self.conn_pion.request(req_id, method, params, collect_metadata=collect_metadata)
        n_rep: Optional[Dict[str, Any]] = None
        n_meta: List[Dict[str, Any]] = []
        if self.conn_node is not None:
            n_rep, n_meta = self.conn_node.request(req_id, method, params, collect_metadata=collect_metadata)
        return p_rep, p_meta, n_rep, n_meta

    def close(self) -> None:
        terminate_proc(self.proc_pion)
        self.srv_pion.close()
        if self.proc_node is not None:
            terminate_proc(self.proc_node)
        if self.srv_node is not None:
            self.srv_node.close()


def assert_error_parity(label: str, p_rep: Dict[str, Any], n_rep: Optional[Dict[str, Any]], expected_substrings: Tuple[str, ...] = ()) -> None:
    if p_rep.get("type") != "error":
        raise AssertionError(f"{label}: expected Pion error, got pion={p_rep!r} node={n_rep!r}")
    p_err = str(p_rep.get("error", ""))
    for sub in expected_substrings:
        if sub not in p_err:
            raise AssertionError(f"{label}: expected {sub!r} in Pion error, got pion={p_err!r} node={n_rep!r}")
    if n_rep is None:
        return
    if n_rep.get("type") != "error":
        raise AssertionError(f"{label}: type mismatch: pion={p_rep!r} node={n_rep!r}")
    n_err = str(n_rep.get("error", ""))
    if "without null bytes" in n_err:
        # Normalize root path difference when comparing NUL errors
        if "without null bytes" not in p_err:
            raise AssertionError(f"{label}: NUL error mismatch: node={n_err!r} pion={p_err!r}")
    for code in (
        "ENOENT",
        "EACCES",
        "ENOTDIR",
        "EISDIR",
        "ENOTEMPTY",
        "EEXIST",
        "ELOOP",
        "ENAMETOOLONG",
        "content exceeds 10MB cap",
        "not permitted for a local_file_read station",
        "access is one of off, read, full",
        "access (off, read or full) or allow_operations (a boolean) is required",
        "restart this station with --device to manage its access",
        "Invalid regular expression",
        "unknown method",
    ):
        if code in n_err and code not in p_err:
            raise AssertionError(f"{label}: error token {code!r} missing in Pion: node={n_err!r} pion={p_err!r}")


def assert_response_parity(
    label: str,
    p_rep: Dict[str, Any],
    n_rep: Optional[Dict[str, Any]],
    ignore_mtime: bool = False,
) -> Dict[str, Any]:
    if p_rep.get("type") != "response":
        raise AssertionError(f"{label}: expected Pion response, got pion={p_rep!r} node={n_rep!r}")
    p_res = p_rep.get("result")
    if n_rep is not None:
        if n_rep.get("type") != "response":
            raise AssertionError(f"{label}: type mismatch: pion={p_rep!r} node={n_rep!r}")
        n_res = n_rep.get("result")
        if ignore_mtime and isinstance(p_res, dict) and isinstance(n_res, dict) and "entries" in p_res and "entries" in n_res:
            def strip_mtime(entries: List[Dict[str, Any]]) -> List[Dict[str, Any]]:
                out = []
                for e in entries:
                    c = dict(e)
                    m = c.pop("modified_at", None)
                    if not isinstance(m, int) or m <= 0:
                        raise AssertionError(f"{label}: invalid modified_at in entry {e!r}")
                    out.append(c)
                return out
            if strip_mtime(p_res["entries"]) != strip_mtime(n_res["entries"]):
                raise AssertionError(f"{label}: list entries mismatch:\n  pion={p_res}\n  node={n_res}")
        else:
            if p_res != n_res:
                raise AssertionError(f"{label}: result mismatch:\n  pion={p_res!r}\n  node={n_res!r}")
    return p_res  # type: ignore[return-value]


def make_paired_roots(base: Path, name: str, builder: Callable[[Path], None]) -> Tuple[Path, Path]:
    p_root = base / f"{name}-pion"
    n_root = base / f"{name}-node"
    p_root.mkdir(parents=True, exist_ok=True)
    n_root.mkdir(parents=True, exist_ok=True)
    builder(p_root)
    builder(n_root)
    return p_root, n_root


def run_all_scenarios(
    host_bin: str,
    node_bin: str,
    repo_root: Path,
    run_node: bool,
) -> Dict[str, Any]:
    tmp = Path(tempfile.mkdtemp(prefix="s4a-parity-"))
    ca_crt, tls_ctx = generate_localhost_tls_material(tmp)
    report: Dict[str, Any] = {
        "host_bin": host_bin,
        "node_bin": node_bin,
        "node_version": subprocess.check_output([node_bin, "--version"], text=True).strip() if run_node else "skipped",
        "scenarios": {},
        "failures": [],
        "total_scenarios": len(REQUIRED_SCENARIOS),
        "passed_scenarios": 0,
        "failed_scenarios": 0,
        "skipped_scenarios": 0,
    }

    with TempCaTrust(ca_crt) as ca_trust:
        tls_env_pion = dict(ca_trust.env)
        tls_env_node = {"NODE_EXTRA_CA_CERTS": str(ca_crt)}

        pending: List[Tuple[str, Callable[[], Dict[str, Any]]]] = []

        def exec_scenario(name: str, fn: Callable[[], Dict[str, Any]]) -> None:
            pending.append((name, fn))

        def run_one(name: str, fn: Callable[[], Dict[str, Any]]) -> Tuple[bool, Dict[str, Any]]:
            t0 = time.monotonic()
            try:
                details = fn()
                return True, {
                    "passed": True,
                    "duration_ms": round((time.monotonic() - t0) * 1000.0, 1),
                    **details,
                }
            except Exception as exc:
                tb = traceback.format_exc()
                return False, {
                    "scenario": name,
                    "passed": False,
                    "duration_ms": round((time.monotonic() - t0) * 1000.0, 1),
                    "error": f"{type(exc).__name__}: {exc}",
                    "traceback": tb,
                }

        # ------------------------------------------------------------------
        # S4a-01: read parity (including Astra R1 32-bit overflow & wraparound boundaries)
        # ------------------------------------------------------------------
        def scenario_read() -> Dict[str, Any]:
            def build(r: Path) -> None:
                (r / "lines.txt").write_bytes(b"first\nsecond\r\nthird\nfourth")
                (r / "abc.txt").write_bytes(b"A\nB\nC\n")
                (r / "empty.txt").write_bytes(b"")
                (r / "42").write_bytes(b"numeric-path")
                (r / "lossy.bin").write_bytes(b"ok-\xff\xfe-end")
                (r / "big.bin").write_bytes(b"A" * (MAX_FILE_BYTES + 128))
                (r / "subdir").mkdir()

            p_root, n_root = make_paired_roots(tmp, "s01-read", build)
            sess = DualSession(host_bin, node_bin, repo_root, run_node, tls_ctx, tls_env_pion, tls_env_node, tmp, p_root, n_root)
            try:
                # Every case carries an explicit independent expected value so `--no-node` CI
                # (Linux/macOS/Windows) verifies exact payload values, not just response type.
                ok_cases: List[Tuple[str, Dict[str, Any], Dict[str, Any]]] = [
                    ("r-full", {"path": "lines.txt"}, {"content": "first\nsecond\r\nthird\nfourth", "size": 26, "truncated": False}),
                    ("r-empty", {"path": "empty.txt"}, {"content": "", "size": 0, "truncated": False}),
                    ("r-off-lim", {"path": "lines.txt", "offset": 1, "limit": 2}, {"content": "second\r\nthird\n", "size": 26, "truncated": False}),
                    ("r-off-only", {"path": "lines.txt", "offset": 2}, {"content": "third\nfourth", "size": 26, "truncated": False}),
                    ("r-lim-only", {"path": "lines.txt", "limit": 1}, {"content": "first\n", "size": 26, "truncated": False}),
                    ("r-past-eof", {"path": "lines.txt", "offset": 99, "limit": 5}, {"content": "", "size": 26, "truncated": False}),
                    ("r-neg-off", {"path": "lines.txt", "offset": -1, "limit": 2}, {"content": "", "size": 26, "truncated": False}),
                    ("r-int-path", {"path": 42}, {"content": "numeric-path", "size": 12, "truncated": False}),
                    ("r-lossy", {"path": "lossy.bin"}, {"content": "ok-\ufffd\ufffd-end", "size": 9, "truncated": False}),
                    # Astra R1 P1 regressions + large-integer / float / fallback boundaries:
                    ("r-astra-i32-overflow", {"path": "abc.txt", "offset": 1, "limit": 2147483647}, {"content": "B\nC\n", "size": 6, "truncated": False}),
                    ("r-astra-u32-wrap", {"path": "abc.txt", "offset": 4294967296}, {"content": "", "size": 6, "truncated": False}),
                    ("r-u32-wrap-plus1", {"path": "abc.txt", "offset": 4294967297}, {"content": "", "size": 6, "truncated": False}),
                    ("r-max-safe-int", {"path": "abc.txt", "offset": 9007199254740991}, {"content": "", "size": 6, "truncated": False}),
                    ("r-huge-float-off", {"path": "abc.txt", "offset": 1e20}, {"content": "", "size": 6, "truncated": False}),
                    ("r-huge-float-lim", {"path": "abc.txt", "offset": 1, "limit": 1e20}, {"content": "B\nC\n", "size": 6, "truncated": False}),
                    ("r-neg-2p32-pos-lim", {"path": "abc.txt", "offset": -4294967296, "limit": 4294967298}, {"content": "A\nB\n", "size": 6, "truncated": False}),
                    ("r-neg-2p32-small-lim", {"path": "abc.txt", "offset": -4294967296, "limit": 2}, {"content": "", "size": 6, "truncated": False}),
                    ("r-neg2-lim1", {"path": "abc.txt", "offset": -2, "limit": 1}, {"content": "B\n", "size": 6, "truncated": False}),
                    ("r-neg1-lim5", {"path": "abc.txt", "offset": -1, "limit": 5}, {"content": "C\n", "size": 6, "truncated": False}),
                    ("r-frac-pos", {"path": "abc.txt", "offset": 1.9, "limit": 1.9}, {"content": "B\n", "size": 6, "truncated": False}),
                    ("r-frac-sub1", {"path": "abc.txt", "offset": 0.9, "limit": 0.9}, {"content": "A\nB\nC\n", "size": 6, "truncated": False}),
                    ("r-str-offset", {"path": "abc.txt", "offset": "1", "limit": 1}, {"content": "A\n", "size": 6, "truncated": False}),
                    ("r-bool-offset", {"path": "abc.txt", "offset": True, "limit": 1}, {"content": "A\n", "size": 6, "truncated": False}),
                    ("r-i64-max", {"path": "abc.txt", "offset": 9223372036854775807}, {"content": "", "size": 6, "truncated": False}),
                    ("r-i64-min-pos-lim", {"path": "abc.txt", "offset": -9223372036854775808, "limit": 9223372036854775807}, {"content": "", "size": 6, "truncated": False}),
                ]
                for cid, params, expected in ok_cases:
                    pr, _, nr, _ = sess.call_both(cid, "read", params)
                    res = assert_response_parity(cid, pr, nr)
                    assert res == expected, f"{cid}: expected {expected!r}, got {res!r}"

                # >10 MiB truncation (check size == 10MiB, truncated == True, content length)
                pr_big, _, nr_big, _ = sess.call_both("r-big", "read", {"path": "big.bin"})
                res_big = assert_response_parity("r-big", pr_big, nr_big)
                assert res_big["size"] == MAX_FILE_BYTES and res_big["truncated"] is True and len(res_big["content"]) == MAX_FILE_BYTES, (
                    f"r-big mismatch: size={res_big.get('size')} truncated={res_big.get('truncated')} content_len={len(res_big.get('content', ''))}"
                )

                # Error cases
                err_cases = [
                    ("r-dir", {"path": "subdir"}, ("EISDIR",)),
                    ("r-miss", {"path": "missing.txt"}, ("ENOENT",)),
                    ("r-notdir", {"path": "lines.txt/child"}, ("ENOTDIR",)),
                    ("r-nul", {"path": "bad\x00file"}, ("without null bytes",)),
                ]
                for cid, params, subs in err_cases:
                    pr, _, nr, _ = sess.call_both(cid, "read", params)
                    assert_error_parity(cid, pr, nr, subs)
                return {"cases": len(ok_cases) + 1 + len(err_cases)}
            finally:
                sess.close()

        exec_scenario("S4a-01-read-parity", scenario_read)

        # ------------------------------------------------------------------
        # S4a-02: write parity
        # ------------------------------------------------------------------
        def scenario_write() -> Dict[str, Any]:
            can_eacces = (not IS_WINDOWS) and (os.geteuid() != 0 if hasattr(os, "geteuid") else False)
            ro_dirs: List[Path] = []

            def build(r: Path) -> None:
                (r / "existing_dir").mkdir()
                if can_eacces:
                    ro = r / "readonly_dir"
                    ro.mkdir()
                    os.chmod(ro, 0o555)
                    ro_dirs.append(ro)

            p_root, n_root = make_paired_roots(tmp, "s02-write", build)
            sess = DualSession(host_bin, node_bin, repo_root, run_node, tls_ctx, tls_env_pion, tls_env_node, tmp, p_root, n_root)
            try:
                cases: List[Tuple[str, Dict[str, Any], Dict[str, Any]]] = [
                    ("w-nested", {"path": "deep/a/b/file.txt", "content": "hello\n"}, {"size": 6}),
                    ("w-overwrite", {"path": "deep/a/b/file.txt", "content": "replaced"}, {"size": 8}),
                    ("w-append", {"path": "deep/a/b/file.txt", "content": "+tail", "mode": "append"}, {"size": 5}),
                    ("w-empty", {"path": "empty.txt", "content": ""}, {"size": 0}),
                    ("w-nonstring", {"path": "num.txt", "content": 12345}, {"size": 5}),
                ]
                for cid, params, expected in cases:
                    pr, _, nr, _ = sess.call_both(cid, "write", params)
                    res = assert_response_parity(cid, pr, nr)
                    assert res == expected, f"{cid}: expected {expected!r}, got {res!r}"

                assert (p_root / "deep/a/b/file.txt").read_text(encoding="utf-8") == "replaced+tail"
                assert (p_root / "empty.txt").read_bytes() == b""
                assert (p_root / "num.txt").read_text(encoding="utf-8") == "12345"
                if run_node:
                    assert (n_root / "deep/a/b/file.txt").read_text(encoding="utf-8") == "replaced+tail"

                # >10 MiB cap
                pr_cap, _, nr_cap, _ = sess.call_both("w-cap", "write", {"path": "huge.txt", "content": "X" * (MAX_FILE_BYTES + 1)})
                assert_error_parity("w-cap", pr_cap, nr_cap, ("content exceeds 10MB cap",))
                assert not (p_root / "huge.txt").exists()

                # EISDIR
                pr_dir, _, nr_dir, _ = sess.call_both("w-dir", "write", {"path": "existing_dir", "content": "x"})
                assert_error_parity("w-dir", pr_dir, nr_dir, ("EISDIR",))

                # NUL
                pr_nul, _, nr_nul, _ = sess.call_both("w-nul", "write", {"path": "bad\x00name", "content": "x"})
                assert_error_parity("w-nul", pr_nul, nr_nul, ("without null bytes",))

                # EACCES
                if can_eacces:
                    pr_ro, _, nr_ro, _ = sess.call_both("w-ro", "write", {"path": "readonly_dir/denied.txt", "content": "x"})
                    assert_error_parity("w-ro", pr_ro, nr_ro, ("EACCES",))

                return {"cases": len(cases) + 3 + (1 if can_eacces else 0)}
            finally:
                sess.close()
                for d in ro_dirs:
                    try:
                        os.chmod(d, 0o755)
                    except OSError:
                        pass

        exec_scenario("S4a-02-write-parity", scenario_write)

        # ------------------------------------------------------------------
        # S4a-03: delete parity
        # ------------------------------------------------------------------
        def scenario_delete() -> Dict[str, Any]:
            has_symlinks = True

            def build(r: Path) -> None:
                nonlocal has_symlinks
                (r / "file.txt").write_text("bye", encoding="utf-8")
                (r / "empty_dir").mkdir()
                (r / "nonempty").mkdir()
                (r / "nonempty" / "child.txt").write_text("keep", encoding="utf-8")
                (r / "tree" / "a" / "b").mkdir(parents=True)
                (r / "tree" / "a" / "b" / "leaf.txt").write_text("leaf", encoding="utf-8")
                (r / "target.txt").write_text("target-stays", encoding="utf-8")
                try:
                    os.symlink("target.txt", r / "link_to_target")
                    os.symlink("no-such-target", r / "broken_link")
                except OSError:
                    has_symlinks = False

            p_root, n_root = make_paired_roots(tmp, "s03-del", build)
            sess = DualSession(host_bin, node_bin, repo_root, run_node, tls_ctx, tls_env_pion, tls_env_node, tmp, p_root, n_root)
            try:
                pr, _, nr, _ = sess.call_both("d-file", "delete", {"path": "file.txt"})
                assert assert_response_parity("d-file", pr, nr) == {"deleted": True}
                assert not (p_root / "file.txt").exists()

                pr, _, nr, _ = sess.call_both("d-empty-dir", "delete", {"path": "empty_dir", "recursive": False})
                assert assert_response_parity("d-empty-dir", pr, nr) == {"deleted": True}
                assert not (p_root / "empty_dir").exists()

                pr, _, nr, _ = sess.call_both("d-nonempty", "delete", {"path": "nonempty", "recursive": False})
                assert_error_parity("d-nonempty", pr, nr, ("ENOTEMPTY",))
                assert (p_root / "nonempty" / "child.txt").exists()

                pr, _, nr, _ = sess.call_both("d-tree-rec", "delete", {"path": "tree", "recursive": True})
                assert assert_response_parity("d-tree-rec", pr, nr) == {"deleted": True}
                assert not (p_root / "tree").exists()

                pr, _, nr, _ = sess.call_both("d-miss-rec", "delete", {"path": "no-such-dir", "recursive": True})
                assert assert_response_parity("d-miss-rec", pr, nr) == {"deleted": True}

                pr, _, nr, _ = sess.call_both("d-miss-nonrec", "delete", {"path": "no-such-file", "recursive": False})
                assert_error_parity("d-miss-nonrec", pr, nr, ("ENOENT",))

                if has_symlinks:
                    pr, _, nr, _ = sess.call_both("d-sym", "delete", {"path": "link_to_target"})
                    assert assert_response_parity("d-sym", pr, nr) == {"deleted": True}
                    assert not (p_root / "link_to_target").is_symlink() and (p_root / "target.txt").exists()

                    pr, _, nr, _ = sess.call_both("d-broken", "delete", {"path": "broken_link"})
                    assert_error_parity("d-broken", pr, nr, ("ENOENT",))

                return {"has_symlinks": has_symlinks}
            finally:
                sess.close()

        exec_scenario("S4a-03-delete-parity", scenario_delete)

        # ------------------------------------------------------------------
        # S4a-04: list parity
        # ------------------------------------------------------------------
        def scenario_list() -> Dict[str, Any]:
            has_symlinks = True

            def build(r: Path) -> None:
                nonlocal has_symlinks
                (r / "z.txt").write_bytes(b"123")
                (r / "a.txt").write_bytes(b"12345")
                (r / "dir_b").mkdir()
                (r / "dir_b" / "inner.txt").write_bytes(b"in")
                try:
                    os.symlink("a.txt", r / "link_file")
                    os.symlink("dir_b", r / "link_dir")
                    os.symlink("missing_dest", r / "broken_link")
                except OSError:
                    has_symlinks = False

            p_root, n_root = make_paired_roots(tmp, "s04-list", build)
            sess = DualSession(host_bin, node_bin, repo_root, run_node, tls_ctx, tls_env_pion, tls_env_node, tmp, p_root, n_root)
            try:
                expected_root_names = ["a.txt", "dir_b", "link_dir", "link_file", "z.txt"] if has_symlinks else ["a.txt", "dir_b", "z.txt"]
                for cid, params in [
                    ("l-default", {}),
                    ("l-empty", {"path": ""}),
                    ("l-extra-bigint", {"path": "", "limit": 4294967296, "offset": 4294967296}),
                    ("l-sub", {"path": "dir_b"}),
                ]:
                    pr, _, nr, _ = sess.call_both(cid, "list", params)
                    res = assert_response_parity(cid, pr, nr, ignore_mtime=True)
                    entries = res["entries"]
                    names = [e["name"] for e in entries]
                    assert names == sorted(names), f"list not sorted: {names}"
                    assert "broken_link" not in names, f"broken symlink must be skipped: {names}"
                    for e in entries:
                        assert isinstance(e.get("modified_at"), int) and e["modified_at"] > 0, f"{cid}: bad mtime {e!r}"
                    by_name = {e["name"]: e for e in entries}
                    if cid == "l-sub":
                        assert names == ["inner.txt"], f"{cid}: expected ['inner.txt'], got {names}"
                        assert by_name["inner.txt"]["kind"] == "file" and by_name["inner.txt"]["size"] == 2, by_name["inner.txt"]
                    else:
                        assert names == expected_root_names, f"{cid}: expected {expected_root_names}, got {names}"
                        assert by_name["a.txt"]["kind"] == "file" and by_name["a.txt"]["size"] == 5, by_name["a.txt"]
                        assert by_name["z.txt"]["kind"] == "file" and by_name["z.txt"]["size"] == 3, by_name["z.txt"]
                        assert by_name["dir_b"]["kind"] == "dir", by_name["dir_b"]
                        if has_symlinks:
                            assert by_name["link_file"]["kind"] == "file" and by_name["link_file"]["size"] == 5
                            assert by_name["link_dir"]["kind"] == "dir"

                pr, _, nr, _ = sess.call_both("l-file", "list", {"path": "a.txt"})
                assert_error_parity("l-file", pr, nr, ("ENOTDIR",))

                pr, _, nr, _ = sess.call_both("l-miss", "list", {"path": "missing_dir"})
                assert_error_parity("l-miss", pr, nr, ("ENOENT",))

                return {"has_symlinks": has_symlinks}
            finally:
                sess.close()

        exec_scenario("S4a-04-list-parity", scenario_list)

        # ------------------------------------------------------------------
        # S4a-05: glob parity
        # ------------------------------------------------------------------
        def scenario_glob() -> Dict[str, Any]:
            def build(r: Path) -> None:
                (r / "alpha.txt").write_text("a", encoding="utf-8")
                (r / "beta.log").write_text("b", encoding="utf-8")
                (r / "sub").mkdir()
                (r / "sub" / "gamma.txt").write_text("g", encoding="utf-8")
                (r / "sub" / "1.log").write_text("1", encoding="utf-8")
                (r / "sub" / "nested").mkdir()
                (r / "sub" / "nested" / "deep.txt").write_text("d", encoding="utf-8")
                (r / "ext").mkdir()
                (r / "ext" / "hidden.txt").write_text("h", encoding="utf-8")
                try:
                    os.symlink(str(r / "ext"), r / "sub" / "sym_dir")
                except OSError:
                    pass
                # 1000-file and 1005-file truncation subdirs
                d1000 = r / "exact1000"
                d1000.mkdir()
                for i in range(1000):
                    (d1000 / f"f{i:04d}.dat").write_bytes(b"")
                d1005 = r / "over1005"
                d1005.mkdir()
                for i in range(1005):
                    (d1005 / f"f{i:04d}.dat").write_bytes(b"")

            p_root, n_root = make_paired_roots(tmp, "s05-glob", build)
            sess = DualSession(host_bin, node_bin, repo_root, run_node, tls_ctx, tls_env_pion, tls_env_node, tmp, p_root, n_root)
            try:
                # Independent expected values so `--no-node` CI validates exact glob matches on all 3 OSes.
                expected_glob: Dict[str, Dict[str, Any]] = {
                    "g-star-txt": {
                        "matches": ["/alpha.txt", "/ext/hidden.txt", "/sub/gamma.txt", "/sub/nested/deep.txt"],
                        "truncated": False,
                    },
                    "g-sub-log": {"matches": ["/sub/1.log"], "truncated": False},
                    "g-qmark": {"matches": ["/sub/1.log"], "truncated": False},
                    "g-class": {"matches": ["/alpha.txt", "/beta.log"], "truncated": False},
                    "g-neg-class": {"matches": ["/sub/gamma.txt", "/sub/nested/deep.txt"], "truncated": False},
                    "g-dblstar": {"matches": ["/ext/hidden.txt", "/sub/gamma.txt"], "truncated": False},
                    "g-extra-bigint": {"matches": ["/sub/1.log"], "truncated": False},
                    "g-missing": {"matches": [], "truncated": False},
                    "g-nul": {"matches": [], "truncated": False},
                }
                cases = [
                    ("g-star-txt", {"pattern": "*.txt"}),
                    ("g-sub-log", {"pattern": "sub/*.log"}),
                    ("g-qmark", {"pattern": "?.log"}),
                    ("g-class", {"pattern": "[a-b]*"}),
                    ("g-neg-class", {"path": "sub", "pattern": "[^0-9]*.txt"}),
                    ("g-dblstar", {"pattern": "**/*.txt"}),
                    ("g-extra-bigint", {"pattern": "sub/*.log", "limit": 4294967296}),
                    ("g-missing", {"path": "no-such-dir", "pattern": "*"}),
                    ("g-nul", {"path": "bad\x00dir", "pattern": "*"}),
                    ("g-exact-1000", {"path": "exact1000", "pattern": "*.dat"}),
                    ("g-over-1005", {"path": "over1005", "pattern": "*.dat"}),
                ]
                for cid, params in cases:
                    pr, _, nr, _ = sess.call_both(cid, "glob", params)
                    res = assert_response_parity(cid, pr, nr)
                    if cid in expected_glob:
                        assert res == expected_glob[cid], f"{cid}: expected {expected_glob[cid]!r}, got {res!r}"
                    elif cid == "g-exact-1000":
                        assert len(res["matches"]) == 1000 and res["truncated"] is False, (len(res["matches"]), res["truncated"])
                        assert res["matches"][0] == "/exact1000/f0000.dat" and res["matches"][-1] == "/exact1000/f0999.dat"
                    elif cid == "g-over-1005":
                        assert len(res["matches"]) == 1000 and res["truncated"] is True, (len(res["matches"]), res["truncated"])
                        assert res["matches"][0] == "/over1005/f0000.dat" and res["matches"][-1] == "/over1005/f0999.dat"
                return {"cases": len(cases)}
            finally:
                sess.close()

        exec_scenario("S4a-05-glob-parity", scenario_glob)

        # ------------------------------------------------------------------
        # S4a-06: grep parity
        # ------------------------------------------------------------------
        def scenario_grep() -> Dict[str, Any]:
            def build(r: Path) -> None:
                (r / "a.txt").write_bytes(b"foo123\r\nbar\r\nbaz\n")
                (r / "b.log").write_bytes(b"foo999\nother\n")
                (r / "sub").mkdir()
                (r / "sub" / "c.txt").write_bytes(b"match-here\n")
                (r / "many").mkdir()
                (r / "many" / "hits.txt").write_bytes(("hit\n" * 1005).encode("ascii"))
                if not IS_WINDOWS and hasattr(os, "mkfifo"):
                    try:
                        os.mkfifo(r / "skip.fifo", 0o600)
                    except OSError:
                        pass

            p_root, n_root = make_paired_roots(tmp, "s06-grep", build)
            sess = DualSession(host_bin, node_bin, repo_root, run_node, tls_ctx, tls_env_pion, tls_env_node, tmp, p_root, n_root)
            try:
                expected_grep: Dict[str, Dict[str, Any]] = {
                    "gr-lit": {"matches": [{"path": "/a.txt", "line": 2, "text": "bar"}], "truncated": False},
                    "gr-regex": {
                        "matches": [
                            {"path": "/a.txt", "line": 1, "text": "foo123"},
                            {"path": "/b.log", "line": 1, "text": "foo999"},
                        ],
                        "truncated": False,
                    },
                    "gr-glob": {"matches": [{"path": "/a.txt", "line": 1, "text": "foo123"}], "truncated": False},
                    "gr-extra-bigint": {"matches": [{"path": "/a.txt", "line": 1, "text": "foo123"}], "truncated": False},
                    "gr-empty": {"matches": [{"path": "/sub/c.txt", "line": 1, "text": "match-here"}], "truncated": False},
                    "gr-missing": {"matches": [], "truncated": False},
                    "gr-nul": {"matches": [], "truncated": False},
                }
                ok_cases = [
                    ("gr-lit", {"pattern": "bar"}),
                    ("gr-regex", {"pattern": r"^foo\d+$"}),
                    ("gr-glob", {"pattern": r"^foo\d+$", "glob": "*.txt"}),
                    ("gr-extra-bigint", {"pattern": r"^foo\d+$", "glob": "*.txt", "limit": 4294967296, "max_matches": 2147483647}),
                    ("gr-empty", {"path": "sub", "pattern": ""}),
                    ("gr-missing", {"path": "nope", "pattern": "x"}),
                    ("gr-nul", {"path": "bad\x00dir", "pattern": "x"}),
                    ("gr-cap", {"path": "many", "pattern": "hit"}),
                ]
                for cid, params in ok_cases:
                    pr, _, nr, _ = sess.call_both(cid, "grep", params)
                    res = assert_response_parity(cid, pr, nr)
                    if cid in expected_grep:
                        assert res == expected_grep[cid], f"{cid}: expected {expected_grep[cid]!r}, got {res!r}"
                    elif cid == "gr-cap":
                        assert len(res["matches"]) == 1000 and res["truncated"] is True, (len(res["matches"]), res["truncated"])
                        assert res["matches"][0] == {"path": "/many/hits.txt", "line": 1, "text": "hit"}
                        assert res["matches"][-1] == {"path": "/many/hits.txt", "line": 1000, "text": "hit"}

                pr_bad, _, nr_bad, _ = sess.call_both("gr-bad-re", "grep", {"pattern": "[unclosed"})
                assert_error_parity("gr-bad-re", pr_bad, nr_bad, ("Invalid regular expression",))
                return {"cases": len(ok_cases) + 1}
            finally:
                sess.close()

        exec_scenario("S4a-06-grep-parity", scenario_grep)

        # ------------------------------------------------------------------
        # S4a-07: scope rejection matrix parity (off / read / full / non-device local_file_read)
        # ------------------------------------------------------------------
        def scenario_scope_matrix() -> Dict[str, Any]:
            def build(r: Path) -> None:
                (r / "seed.txt").write_text("hello scope\n", encoding="utf-8")

            modes = [
                ("device-off", True, "off", ""),
                ("device-read", True, "read", ""),
                ("device-full", True, "full", ""),
                ("nondev-scoped", False, "read", "local_file_read"),
            ]
            matrix_checked = 0
            for label, dev_mode, acc, scope_val in modes:
                p_root, n_root = make_paired_roots(tmp, f"s07-{label}", build)
                sess = DualSession(
                    host_bin, node_bin, repo_root, run_node, tls_ctx, tls_env_pion, tls_env_node,
                    tmp, p_root, n_root, device_mode=dev_mode, access=acc, scope=scope_val,
                )
                try:
                    probes: List[Tuple[str, str, Dict[str, Any], bool]] = [
                        ("stat", "stat", {"path": "seed.txt"}, dev_mode and acc in ("read", "full")),
                        ("read", "read", {"path": "seed.txt"}, dev_mode and acc in ("read", "full")),
                        ("list", "list", {"path": "."}, dev_mode and acc in ("read", "full")),
                        ("glob", "glob", {"pattern": "*.txt"}, dev_mode and acc == "full"),
                        ("grep", "grep", {"pattern": "scope"}, dev_mode and acc == "full"),
                        ("write", "write", {"path": "mut.txt", "content": "ok"}, dev_mode and acc == "full"),
                        ("delete", "delete", {"path": "mut.txt"}, dev_mode and acc == "full"),
                        ("bogus", "bogus_method", {}, False),
                    ]
                    for tag, method, params, expect_ok in probes:
                        cid = f"m-{label}-{tag}"
                        pr, _, nr, _ = sess.call_both(cid, method, params)
                        if expect_ok:
                            assert_response_parity(cid, pr, nr, ignore_mtime=(method in ("list", "stat")))
                        else:
                            subs = ("unknown method",) if (method == "bogus_method" and dev_mode and acc == "full") else ("not permitted for a local_file_read station",)
                            assert_error_parity(cid, pr, nr, subs)
                        matrix_checked += 1

                    # exec must be refused by scope in off/read/nondev-scoped, and succeed in full (Wave S4b).
                    pr_e, _, nr_e, _ = sess.call_both(f"m-{label}-exec", "exec", {"command": "true"})
                    if not (dev_mode and acc == "full"):
                        assert_error_parity(f"m-{label}-exec", pr_e, nr_e, ("not permitted for a local_file_read station",))
                    else:
                        res_e = assert_response_parity(f"m-{label}-exec", pr_e, nr_e)
                        assert res_e.get("exit_code") == 0 and res_e.get("status") == "completed", res_e
                    matrix_checked += 1

                    # Unimplemented method remains honestly reported in full mode.
                    if dev_mode and acc == "full":
                        pr_u, _, _, _ = sess.call_both(f"m-{label}-unimpl", "archive_export", {"operation": "op-1", "transfers": []})
                        assert pr_u.get("type") == "error" and "not implemented" in str(pr_u.get("error", "")), pr_u
                        matrix_checked += 1
                finally:
                    sess.close()
            return {"matrix_checks": matrix_checked}

        exec_scenario("S4a-07-scope-matrix-parity", scenario_scope_matrix)

        # ------------------------------------------------------------------
        # S4a-08: live device_access RPC transitions + metadata + status + config.json restart
        # ------------------------------------------------------------------
        def scenario_device_access_live() -> Dict[str, Any]:
            def build(r: Path) -> None:
                (r / "note.txt").write_text("access-check\n", encoding="utf-8")

            p_root, n_root = make_paired_roots(tmp, "s08-live", build)
            p_data = tmp / "s08-pion-data"
            n_data = tmp / "s08-node-data"
            p_data.mkdir()
            n_data.mkdir()
            seed_cfg = json.dumps({"language": "en", "tools": {"access": "off", "computer": True, "keep_me": 42}}) + "\n"
            (p_data / "config.json").write_text(seed_cfg, encoding="utf-8")
            (n_data / "config.json").write_text(seed_cfg, encoding="utf-8")

            sess = DualSession(
                host_bin, node_bin, repo_root, run_node, tls_ctx, tls_env_pion, tls_env_node,
                tmp, p_root, n_root, device_mode=True, access="off",
                pion_extra_args=["--device", "--data", str(p_data)],
                node_station_data_dir=n_data,
                owner_user_id="usr_s4a_persist",
            )
            try:
                # Starts at off -> read refused
                pr, _, nr, _ = sess.call_both("da-01-read-off", "read", {"path": "note.txt"})
                assert_error_parity("da-01-read-off", pr, nr, ("not permitted for a local_file_read station",))

                # Legacy allow_operations=false keeps off -> off
                pr, pm, nr, nm = sess.call_both("da-02-keep-off", "device_access", {"allow_operations": False}, collect_metadata=True)
                assert_response_parity("da-02-keep-off", pr, nr)
                assert pr["result"] == {"access": "off", "allows_operations": False}
                assert len(pm) >= 1 and pm[-1]["capabilities"]["access"] == "off" and pm[-1]["capabilities"]["scope"] == "local_file_read"

                # Transition off -> read
                pr, pm, nr, nm = sess.call_both("da-03-to-read", "device_access", {"access": "read"}, collect_metadata=True)
                assert_response_parity("da-03-to-read", pr, nr)
                assert pr["result"] == {"access": "read", "allows_operations": False}
                assert len(pm) >= 1 and pm[-1]["capabilities"]["access"] == "read" and pm[-1]["capabilities"]["scope"] == "local_file_read"

                # Immediately takes effect: read/stat/list allowed, write/glob refused
                pr, _, nr, _ = sess.call_both("da-04-read-ok", "read", {"path": "note.txt"})
                assert_response_parity("da-04-read-ok", pr, nr)
                pr, _, nr, _ = sess.call_both("da-05-write-denied", "write", {"path": "x.txt", "content": "no"})
                assert_error_parity("da-05-write-denied", pr, nr, ("not permitted for a local_file_read station",))
                pr, _, nr, _ = sess.call_both("da-06-glob-denied", "glob", {"pattern": "*.txt"})
                assert_error_parity("da-06-glob-denied", pr, nr, ("not permitted for a local_file_read station",))

                # Legacy allow_operations=true -> full
                pr, pm, nr, nm = sess.call_both("da-07-to-full", "device_access", {"allow_operations": True}, collect_metadata=True)
                assert_response_parity("da-07-to-full", pr, nr)
                assert pr["result"] == {"access": "full", "allows_operations": True}
                assert len(pm) >= 1 and pm[-1]["capabilities"]["access"] == "full" and pm[-1]["capabilities"]["scope"] == ""
                st_full = wait_status(sess.st_pion, lambda s: s.get("scope") == "", timeout=5.0)
                assert st_full["scope"] == ""

                # Immediately takes effect: write/glob/delete allowed
                pr, _, nr, _ = sess.call_both("da-08-write-ok", "write", {"path": "x.txt", "content": "yes"})
                assert_response_parity("da-08-write-ok", pr, nr)
                pr, _, nr, _ = sess.call_both("da-09-glob-ok", "glob", {"pattern": "*.txt"})
                assert_response_parity("da-09-glob-ok", pr, nr)
                pr, _, nr, _ = sess.call_both("da-10-del-ok", "delete", {"path": "x.txt"})
                assert_response_parity("da-10-del-ok", pr, nr)

                # Legacy allow_operations=false from full -> read (NOT off)
                pr, pm, nr, nm = sess.call_both("da-11-drop-read", "device_access", {"allow_operations": False}, collect_metadata=True)
                assert_response_parity("da-11-drop-read", pr, nr)
                assert pr["result"] == {"access": "read", "allows_operations": False}
                assert len(pm) >= 1 and pm[-1]["capabilities"]["access"] == "read" and pm[-1]["capabilities"]["scope"] == "local_file_read"
                pr, _, nr, _ = sess.call_both("da-12-write-redeny", "write", {"path": "y.txt", "content": "no"})
                assert_error_parity("da-12-write-redeny", pr, nr, ("not permitted for a local_file_read station",))
                pr, _, nr, _ = sess.call_both("da-13-read-still-ok", "read", {"path": "note.txt"})
                assert_response_parity("da-13-read-still-ok", pr, nr)

                # Invalid requests refused without mutating live access
                pr, _, nr, _ = sess.call_both("da-14-invalid-val", "device_access", {"access": "all"})
                assert_error_parity("da-14-invalid-val", pr, nr, ("access is one of off, read, full",))
                pr, _, nr, _ = sess.call_both("da-15-missing", "device_access", {})
                assert_error_parity("da-15-missing", pr, nr, ("access (off, read or full) or allow_operations (a boolean) is required",))

                # Leave persisted state at full for restart check
                pr, _, nr, _ = sess.call_both("da-16-final-full", "device_access", {"access": "full"})
                assert_response_parity("da-16-final-full", pr, nr)
            finally:
                sess.close()

            # Verify config.json persisted tools.access, tools.computer, tools.owner, and preserved unrelated fields
            p_cfg = json.loads((p_data / "config.json").read_text(encoding="utf-8"))
            assert p_cfg.get("language") == "en", p_cfg
            assert p_cfg["tools"]["keep_me"] == 42, p_cfg
            assert p_cfg["tools"]["computer"] is True, p_cfg
            assert p_cfg["tools"]["access"] == "full", p_cfg
            assert p_cfg["tools"]["owner"] == "usr_s4a_persist", p_cfg
            if run_node:
                n_cfg = json.loads((n_data / "config.json").read_text(encoding="utf-8"))
                assert n_cfg["tools"]["access"] == "full" and n_cfg["tools"]["owner"] == "usr_s4a_persist", n_cfg

            # Restart with --scope local_file_read: must inherit persisted "full" from config.json!
            sess2 = DualSession(
                host_bin, node_bin, repo_root, run_node, tls_ctx, tls_env_pion, tls_env_node,
                tmp, p_root, n_root, device_mode=True, access="read",
                pion_extra_args=["--device", "--scope", "local_file_read", "--data", str(p_data)],
                node_station_data_dir=n_data,
            )
            try:
                assert sess2.init_meta_pion["capabilities"]["access"] == "full", sess2.init_meta_pion
                assert sess2.init_meta_pion["capabilities"]["scope"] == "", sess2.init_meta_pion
                pr, _, nr, _ = sess2.call_both("da-17-after-restart-write", "write", {"path": "after.txt", "content": "persisted"})
                assert_response_parity("da-17-after-restart-write", pr, nr)
            finally:
                sess2.close()

            # Non-device connector refuses device_access with exact message
            sess3 = DualSession(
                host_bin, node_bin, repo_root, run_node, tls_ctx, tls_env_pion, tls_env_node,
                tmp, p_root, n_root, device_mode=False, scope="",
            )
            try:
                pr, _, nr, _ = sess3.call_both("da-18-non-device", "device_access", {"access": "read"})
                assert_error_parity("da-18-non-device", pr, nr, ("restart this station with --device to manage its access",))
            finally:
                sess3.close()

            return {"persisted_tools": p_cfg["tools"]}

        exec_scenario("S4a-08-device-access-live", scenario_device_access_live)

        results: Dict[str, Tuple[bool, Dict[str, Any]]] = {}
        with ThreadPoolExecutor(max_workers=2 if IS_WINDOWS else 4) as pool:
            futures = {name: pool.submit(run_one, name, fn) for name, fn in pending}
            for name, fut in futures.items():
                results[name] = fut.result()

        for name in REQUIRED_SCENARIOS:
            ok, info = results[name]
            report["scenarios"][name] = info
            if ok:
                report["passed_scenarios"] += 1
            else:
                report["failures"].append(info)
                report["failed_scenarios"] += 1

    shutil.rmtree(tmp, ignore_errors=True)
    report["passed"] = (
        report["failed_scenarios"] == 0
        and report["skipped_scenarios"] == 0
        and report["passed_scenarios"] == len(REQUIRED_SCENARIOS)
    )
    return report


def main() -> int:
    parser = argparse.ArgumentParser(description="Wave S4a real-process WSS filesystem + scope parity test")
    parser.add_argument("--host-bin", required=True, help="Path to compiled Pion host_main binary")
    parser.add_argument("--node-bin", default=os.environ.get("COMMA_STATION_NODE", "node"), help="Path to pinned Node 24 binary")
    parser.add_argument("--repo-root", default=str(Path(__file__).resolve().parents[4]), help="Path to Cue repository root")
    parser.add_argument("--report", default="", help="Optional JSON report output path")
    parser.add_argument("--no-node", action="store_true", help="Skip Node reference comparison (CI sparse checkout)")
    args = parser.parse_args()

    repo_root = Path(args.repo_root).resolve()
    run_node = not args.no_node
    if run_node:
        ver = subprocess.check_output([args.node_bin, "--version"], text=True).strip()
        if not ver.startswith("v24."):
            raise SystemExit(f"expected Node v24.x, got {ver}")

    report = run_all_scenarios(args.host_bin, args.node_bin, repo_root, run_node)
    text = json.dumps(report, indent=2) + "\n"
    if args.report:
        Path(args.report).parent.mkdir(parents=True, exist_ok=True)
        Path(args.report).write_text(text, encoding="utf-8")
    print(text, end="")

    if not report["passed"]:
        print(
            f"\nSUMMARY: {report['passed_scenarios']}/{report['total_scenarios']} passed, "
            f"{report['failed_scenarios']} failed, {report['skipped_scenarios']} skipped",
            file=sys.stderr,
        )
        for fail in report["failures"]:
            print(f"FAILED [{fail['scenario']}]: {fail['error']}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
