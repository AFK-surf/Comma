#!/usr/bin/env python3
"""Wave S4b real-process Salix WSS parity test: exec + 5 managed process methods.

Drives BOTH the real Node 24 Station (`systems/station/src/connector/connector.ts`) and the real
Pion binary (`host_main connect`) against a local verified-TLS WSS Salix mock across:
  1. S4b-01-exec-basic-env-cwd      : exec stdout/stderr/exit_code, host+overlay env, working_dir, errors, shell
  2. S4b-02-exec-timeout-truncation : exec timeout (group kill + exact payload) & 64 KiB truncation boundaries
  3. S4b-03-process-lifecycle-io    : process_start/list/write/tail/stop, root_grants, base env filtering, IEEE-754 Double offsets, post-exit tail, restart
  4. S4b-04-process-ring-and-exit   : 2 MiB ring buffer wraparound (`truncated: true`), exit 0 vs non-zero exit 7, auto `proc-...` name
  5. S4b-05-scope-and-cleanup       : off/read/nondev-scoped rejection across all 6 methods, live device_access downgrade kill, shutdown orphan-free cleanup
  6. S4b-06-host-main-run-instances : `host_main run` multi-instance supervisor exec + process_start/list/stop, hot instances/*.json downgrade kill, and instance removal cleanup

Every scenario is isolated in try/except so the full matrix ALWAYS executes to completion and reports
all failed scenarios with actual Node vs Pion replies before returning non-zero.
"""

from __future__ import annotations

import argparse
import base64
import csv
import hashlib
import importlib.util
import io
import json
import math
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
from pathlib import Path
from typing import Any, Callable, Dict, List, Optional, Tuple

WS_GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
IS_WINDOWS = platform.system() == "Windows"
MAX_OUTPUT_BYTES = 64 * 1024
MAX_PROCESS_BYTES = 2 * 1024 * 1024

REQUIRED_SCENARIOS = [
    "S4b-01-exec-basic-env-cwd",
    "S4b-02-exec-timeout-truncation",
    "S4b-03-process-lifecycle-io",
    "S4b-04-process-ring-and-exit",
    "S4b-05-scope-and-cleanup",
    "S4b-06-host-main-run-instances",
]

EXPECTED_14_METHODS = frozenset({
    "stat",
    "read",
    "write",
    "delete",
    "list",
    "glob",
    "grep",
    "device_access",
    "exec",
    "process_start",
    "process_list",
    "process_write",
    "process_tail",
    "process_stop",
})

NODE_BOOTSTRAP = r"""
import { Effect, Fiber } from "effect";
import { makeConnector } from "./src/connector/connector.ts";
import { computerAccess, memoryAccess } from "./src/device/access.ts";
import { ConfigFile } from "./src/ops/config.ts";

const cfg = JSON.parse(process.env.S4B_NODE_CFG);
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
  env: { ...process.env, HOME: cfg.home, ...(cfg.hostEnv ?? {}) },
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

    def recv_json(self, timeout: float = 20.0, skip_types: Tuple[str, ...] = ()) -> Dict[str, Any]:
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
        timeout: float = 20.0,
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

    @property
    def bearer_token(self) -> str:
        auth = self.headers.get("authorization", "")
        if auth.lower().startswith("bearer "):
            return auth[7:].strip()
        return auth

    def send_close(self, code: int = 1000, reason: str = "") -> None:
        payload = struct.pack("!H", code) + reason.encode("utf-8")
        try:
            with self._send_lock:
                ws_send_frame(self.sock, 8, payload)
        except OSError:
            pass

    def wait_closed(self, timeout: float = 8.0) -> Tuple[str, Any]:
        deadline = time.monotonic() + timeout
        while True:
            rem = deadline - time.monotonic()
            if rem <= 0:
                raise TimeoutError(f"connection {self.conn_index} did not close within {timeout}s")
            try:
                kind, payload = self.inbox.get(timeout=min(0.2, rem))
            except queue.Empty:
                if self.closed.is_set():
                    return ("closed", b"")
                continue
            if kind in ("close", "eof"):
                return (kind, payload)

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
        "subjectAltName=DNS:localhost,IP:127.0.0.1,IP:::1\n",
        encoding="utf-8",
    )
    subprocess.run(
        [
            "openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes",
            "-keyout", str(ca_key), "-out", str(ca_crt),
            "-days", "1", "-subj", "/CN=s4b-loopback-ca",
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
        self.sock6: Optional[socket.socket] = None
        # Also bind IPv6 ::1 on the same port (IPV6_V6ONLY=1) so Windows `localhost`
        # resolves and connects immediately without a 2.0s IPv6->IPv4 fallback stall.
        if socket.has_ipv6:
            try:
                s6 = socket.socket(socket.AF_INET6, socket.SOCK_STREAM)
                s6.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
                if hasattr(socket, "IPV6_V6ONLY"):
                    s6.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 1)
                s6.bind(("::1", self.port))
                s6.listen(16)
                self.sock6 = s6
            except OSError:
                try:
                    s6.close()  # type: ignore[possibly-undefined]
                except Exception:
                    pass
                self.sock6 = None
        self.url = f"https://localhost:{self.port}" if ssl_ctx else f"http://127.0.0.1:{self.port}"
        self.accepted: "queue.Queue[FakeSalixConn]" = queue.Queue()
        self._conns: List[FakeSalixConn] = []
        self._stop = threading.Event()
        self._lock = threading.Lock()
        self._gate_lock = threading.Lock()
        self._token_gates: Dict[str, Tuple[threading.Event, threading.Event]] = {}
        self._all_release_events: List[threading.Event] = []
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
            auth = headers.get("authorization", "")
            tok = auth[7:].strip() if auth.lower().startswith("bearer ") else auth
            gate: Optional[Tuple[threading.Event, threading.Event]] = None
            with self._gate_lock:
                gate = self._token_gates.pop(tok, None)
            if gate is not None:
                entered_ev, release_ev = gate
                entered_ev.set()
                release_ev.wait(timeout=15.0)
                if self._stop.is_set():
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

    def hold_next_handshake_for_token(self, token: str) -> Tuple[threading.Event, threading.Event]:
        entered_ev = threading.Event()
        release_ev = threading.Event()
        with self._gate_lock:
            self._token_gates[token] = (entered_ev, release_ev)
            self._all_release_events.append(release_ev)
        return entered_ev, release_ev

    def wait_conn(self, timeout: float = 10.0) -> FakeSalixConn:
        return self.accepted.get(timeout=timeout)

    def close(self) -> None:
        self._stop.set()
        with self._gate_lock:
            for ev in self._all_release_events:
                ev.set()
            self._token_gates.clear()
            self._all_release_events.clear()
        for s in (self.sock, self.sock6):
            if s is not None:
                try:
                    s.close()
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


def terminate_proc(proc: subprocess.Popen, timeout: float = 8.0) -> int:
    if proc.poll() is None:
        send_graceful_stop(proc)
    try:
        return proc.wait(timeout=timeout)
    except subprocess.TimeoutExpired:
        proc.kill()
        return proc.wait(timeout=2.0)


class PidProbeError(RuntimeError):
    """Raised when querying OS process liveness fails (must fail closed, never report dead)."""


def parse_tasklist_csv_has_pid(stdout: str, pid: int) -> bool:
    """Parse `tasklist /FI "PID eq <pid>" /FO CSV /NH` output and match column 2 integer PID exactly."""
    if pid <= 0:
        return False
    for row in csv.reader(io.StringIO(stdout)):
        if len(row) >= 2:
            try:
                if int(row[1].strip()) == pid:
                    return True
            except ValueError:
                continue
    return False


def interpret_tasklist_result(returncode: int, stdout: str, stderr: str, pid: int) -> bool:
    """Interpret Windows `tasklist` output fail-closed: non-zero rc or empty stdout raises PidProbeError."""
    if returncode != 0 or stdout.strip() == "":
        raise PidProbeError(
            f"tasklist probe failed for pid {pid}: rc={returncode} stdout={stdout!r} stderr={stderr!r}"
        )
    return parse_tasklist_csv_has_pid(stdout, pid)


def describe_pid_diagnostics(pid: int) -> str:
    if IS_WINDOWS:
        res = subprocess.run(
            ["tasklist", "/FI", f"PID eq {pid}", "/V", "/FO", "CSV"],
            capture_output=True,
            text=True,
        )
        return (res.stdout or res.stderr).strip()
    res = subprocess.run(
        ["ps", "-p", str(pid), "-o", "pid,ppid,stat,command"],
        capture_output=True,
        text=True,
    )
    return (res.stdout or res.stderr).strip()


def is_pid_alive(pid: int, timeout: Optional[float] = None) -> bool:
    if pid <= 0:
        return False
    sub_timeout = None if timeout is None else max(0.01, timeout)
    if IS_WINDOWS:
        try:
            res = subprocess.run(
                ["tasklist", "/FI", f"PID eq {pid}", "/FO", "CSV", "/NH"],
                capture_output=True,
                text=True,
                timeout=sub_timeout,
            )
        except subprocess.TimeoutExpired as exc:
            raise PidProbeError(f"pid probe timed out for pid {pid}") from exc
        return interpret_tasklist_result(res.returncode, res.stdout, res.stderr, pid)
    try:
        os.kill(pid, 0)
        # Check if zombie via ps
        ps = subprocess.run(
            ["ps", "-o", "stat=", "-p", str(pid)],
            capture_output=True,
            text=True,
            timeout=sub_timeout,
        )
        stat = ps.stdout.strip()
        if not stat or stat.startswith("Z"):
            return False
        return True
    except subprocess.TimeoutExpired as exc:
        raise PidProbeError(f"pid probe timed out for pid {pid}") from exc
    except ProcessLookupError:
        return False
    except PermissionError:
        return True


def wait_pid_dead(
    pid: int,
    timeout: float = 5.0,
    probe_fn: Optional[Callable[..., bool]] = None,
) -> bool:
    deadline = time.monotonic() + timeout
    last_probe_err: Optional[PidProbeError] = None
    while True:
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            break
        try:
            if probe_fn is None:
                alive = is_pid_alive(pid, timeout=remaining)
            else:
                alive = probe_fn(pid)
        except PidProbeError as exc:
            last_probe_err = exc
        else:
            if time.monotonic() > deadline:
                break
            last_probe_err = None
            if not alive:
                return True
        sleep_s = min(0.05, deadline - time.monotonic())
        if sleep_s > 0:
            time.sleep(sleep_s)
    if last_probe_err is not None:
        raise last_probe_err
    return False


def start_pion(
    host_bin: str,
    server_url: str,
    root: str,
    status_path: Path,
    extra_args: List[str],
    extra_env: Dict[str, str],
) -> subprocess.Popen:
    cmd = [
        host_bin,
        "connect",
        "--server", server_url,
        "--connector-token", "tok-s4b",
        "--name", "s4b-pion",
        "--root", root,
        "--status-file", str(status_path),
        "--reconnect=false",
    ] + extra_args
    env = os.environ.copy()
    env.update(extra_env)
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
    env["S4B_NODE_CFG"] = json.dumps(cfg)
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
        extra_host_env: Optional[Dict[str, str]] = None,
    ) -> None:
        self.srv_pion = FakeSalixServer(ssl_ctx=tls_ctx)
        self.st_pion = tmp_dir / f"pion-{id(self)}.status.json"
        p_args: List[str] = []
        if device_mode:
            p_args.extend(["--device", "--access", access])
        elif scope:
            p_args.extend(["--scope", scope])
        p_env = dict(tls_env_pion)
        if extra_host_env:
            p_env.update(extra_host_env)
        self.proc_pion = start_pion(host_bin, self.srv_pion.url, str(pion_root), self.st_pion, p_args, p_env)
        self.conn_pion = self.srv_pion.wait_conn(timeout=10.0)
        self.init_meta_pion = self.conn_pion.recv_json(timeout=5.0)
        self.conn_pion.send_json({
            "type": "connected",
            "connector_run_id": "run-s4b-pion",
            "device_id": "dev-s4b-pion",
            "connector_id": "conn-s4b-pion",
            "owner_user_id": "usr_s4b_owner",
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
            self.st_node = tmp_dir / f"node-{id(self)}.status.json"
            node_cfg: Dict[str, Any] = {
                "root": str(node_root),
                "name": "s4b-node",
                "server": self.srv_node.url,
                "token": "tok-s4b",
                "deviceMode": device_mode,
                "scope": scope if not device_mode else ("" if access == "full" else "local_file_read"),
                "reconnect": False,
                "statusPath": str(self.st_node),
                "home": str(tmp_dir / f"home-node-{id(self)}"),
                "hostEnv": extra_host_env or {},
            }
            if device_mode:
                node_cfg["deviceAccess"] = access
            self.proc_node = start_node(node_bin, repo_root, node_cfg, tls_env_node)
            self.conn_node = self.srv_node.wait_conn(timeout=12.0)
            self.init_meta_node = self.conn_node.recv_json(timeout=5.0)
            self.conn_node.send_json({
                "type": "connected",
                "connector_run_id": "run-s4b-node",
                "device_id": "dev-s4b-node",
                "connector_id": "conn-s4b-node",
                "owner_user_id": "usr_s4b_owner",
                "connection_generation": 1,
                "binary_streams": True,
            })

    def call_both(
        self,
        req_id: str,
        method: str,
        params: Optional[Dict[str, Any]] = None,
        collect_metadata: bool = False,
        timeout: float = 20.0,
    ) -> Tuple[Dict[str, Any], List[Dict[str, Any]], Optional[Dict[str, Any]], List[Dict[str, Any]]]:
        p_rep, p_meta = self.conn_pion.request(req_id, method, params, timeout=timeout, collect_metadata=collect_metadata)
        n_rep: Optional[Dict[str, Any]] = None
        n_meta: List[Dict[str, Any]] = []
        if self.conn_node is not None:
            n_rep, n_meta = self.conn_node.request(req_id, method, params, timeout=timeout, collect_metadata=collect_metadata)
        return p_rep, p_meta, n_rep, n_meta

    def close(self) -> int:
        rc = terminate_proc(self.proc_pion)
        self.srv_pion.close()
        if self.proc_node is not None:
            terminate_proc(self.proc_node)
        if self.srv_node is not None:
            self.srv_node.close()
        return rc


def assert_error_parity(
    label: str,
    p_rep: Dict[str, Any],
    n_rep: Optional[Dict[str, Any]],
    expected_substrings: Tuple[str, ...] = (),
) -> None:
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
    for token in (
        "'command' is required",
        "'shell' is sh or powershell",
        "PowerShell is not on this device",
        "'process_name' is required",
        "'stream' must be stdout or stderr",
        "is already running",
        "outside root_grants",
        "not found",
        "is not running",
        "not permitted for a local_file_read station",
        "ENOENT",
    ):
        if token in n_err and token not in p_err:
            raise AssertionError(f"{label}: error token {token!r} missing in Pion: node={n_err!r} pion={p_err!r}")


def strip_dynamic_proc_fields(obj: Any) -> Any:
    """Normalize dynamic fields (`pid`, `started_at`) when comparing Pion vs Node process summaries."""
    if isinstance(obj, dict):
        out: Dict[str, Any] = {}
        for k, v in obj.items():
            if k in ("pid", "started_at"):
                assert isinstance(v, int) and v > 0, f"invalid {k}: {v!r}"
                out[k] = "<dynamic-int>"
            else:
                out[k] = strip_dynamic_proc_fields(v)
        return out
    if isinstance(obj, list):
        return [strip_dynamic_proc_fields(x) for x in obj]
    return obj


def assert_response_parity(
    label: str,
    p_rep: Dict[str, Any],
    n_rep: Optional[Dict[str, Any]],
    normalize_proc: bool = False,
) -> Dict[str, Any]:
    if p_rep.get("type") != "response":
        raise AssertionError(f"{label}: expected Pion response, got pion={p_rep!r} node={n_rep!r}")
    p_res = p_rep.get("result")
    if n_rep is not None:
        if n_rep.get("type") != "response":
            raise AssertionError(f"{label}: type mismatch: pion={p_rep!r} node={n_rep!r}")
        n_res = n_rep.get("result")
        if normalize_proc:
            p_norm = strip_dynamic_proc_fields(p_res)
            n_norm = strip_dynamic_proc_fields(n_res)
            if p_norm != n_norm:
                raise AssertionError(f"{label}: normalized mismatch:\n  pion={p_res!r}\n  node={n_res!r}")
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


def sh_quote(s: str) -> str:
    return "'" + s.replace("'", "'\"'\"'") + "'"


def py_cmd_for_sh(code: str) -> str:
    """Build a POSIX sh command invoking the current Python interpreter cleanly on Linux/macOS/Windows Git Bash."""
    py = sys.executable.replace("\\", "/")
    return f"{sh_quote(py)} -c {sh_quote(code)}"


def collect_tail_until(
    conn: FakeSalixConn,
    proc_name: str,
    needle: str,
    stream: str = "stdout",
    req_prefix: str = "tail",
    max_rounds: int = 8,
) -> Tuple[str, int, Dict[str, Any]]:
    combined = ""
    offset = 0
    last_res: Dict[str, Any] = {}
    normalized_needle = needle.replace("\r\n", "\n")
    for i in range(max_rounds):
        rep, _ = conn.request(
            f"{req_prefix}-{i}",
            "process_tail",
            {"process_name": proc_name, "stream": stream, "from_offset": offset, "wait_seconds": 2},
        )
        if rep.get("type") != "response":
            raise AssertionError(f"{req_prefix}-{i}: tail failed: {rep!r}")
        last_res = rep["result"]
        combined += str(last_res.get("data", ""))
        offset = int(last_res.get("next_offset", offset))
        if normalized_needle in combined.replace("\r\n", "\n"):
            break
    return combined, offset, last_res


def wait_proc_finished(
    conn: FakeSalixConn,
    proc_name: str,
    req_prefix: str = "wait-fin",
    timeout: float = 20.0,
) -> Dict[str, Any]:
    """Wait until `proc_name` exits using a monotonic deadline on quiet `stderr`."""
    deadline = time.monotonic() + timeout
    offset = 0
    round_idx = 0
    last_res: Dict[str, Any] = {}
    while True:
        rem = deadline - time.monotonic()
        if rem <= 0:
            raise AssertionError(
                f"process {proc_name} did not finish within {timeout}s (rounds={round_idx}, last={last_res!r})"
            )
        wait_sec = max(1, min(2, int(math.ceil(rem))))
        rep, _ = conn.request(
            f"{req_prefix}-{round_idx}",
            "process_tail",
            {
                "process_name": proc_name,
                "stream": "stderr",
                "from_offset": offset,
                "wait_seconds": wait_sec,
            },
            timeout=max(5.0, wait_sec + 5.0),
        )
        assert rep.get("type") == "response", rep
        last_res = rep["result"]
        offset = int(last_res.get("next_offset", offset))
        if last_res.get("status") in ("exited", "failed"):
            if time.monotonic() > deadline:
                raise AssertionError(
                    f"process {proc_name} finished after {timeout}s deadline (rounds={round_idx}, last={last_res!r})"
                )
            return last_res
        round_idx += 1


def run_helper_self_tests() -> None:
    """Pure unit checks for Windows PID CSV matching, fail-closed probe errors, and parity normalization."""
    # 1. Exact CSV PID matching rejects substrings and "INFO: No tasks..." lines
    sample_csv = '"python.exe","4684","Console","1","12,345 K"\r\n'
    no_tasks = "INFO: No tasks are running which match the specified criteria.\r\n"
    assert parse_tasklist_csv_has_pid(sample_csv, 4684) is True
    assert parse_tasklist_csv_has_pid(sample_csv, 468) is False
    assert parse_tasklist_csv_has_pid(sample_csv, 684) is False
    assert parse_tasklist_csv_has_pid(sample_csv, 46840) is False
    assert parse_tasklist_csv_has_pid(no_tasks, 4684) is False

    # 2. Fail-closed tasklist interpretation: rc!=0 or empty stdout raises PidProbeError and never lets wait_pid_dead return True
    assert interpret_tasklist_result(0, sample_csv, "", 4684) is True
    assert interpret_tasklist_result(0, no_tasks, "", 4684) is False
    for bad_rc, bad_out, bad_err in ((1, sample_csv, "access denied"), (1, "", "boom"), (0, "", ""), (0, "  \r\n", "")):
        raised = False
        try:
            interpret_tasklist_result(bad_rc, bad_out, bad_err, 4684)
        except PidProbeError:
            raised = True
        assert raised, f"expected PidProbeError for rc={bad_rc} out={bad_out!r}"

    for bad_probe in (
        lambda p: interpret_tasklist_result(1, "", "probe failed", p),
        lambda p: interpret_tasklist_result(0, "   \r\n", "", p),
    ):
        raised = False
        try:
            res_dead = wait_pid_dead(4684, timeout=0.08, probe_fn=bad_probe)
            raise AssertionError(f"wait_pid_dead falsely returned {res_dead!r} on probe error")
        except PidProbeError:
            raised = True
        assert raised, "wait_pid_dead must raise PidProbeError when probe keeps failing"

    # Transient probe error recovers cleanly once probe succeeds and reports dead
    attempts = {"n": 0}
    def transient_probe(p: int) -> bool:
        attempts["n"] += 1
        if attempts["n"] <= 2:
            return interpret_tasklist_result(1, "", "transient", p)
        return interpret_tasklist_result(0, no_tasks, "", p)
    assert wait_pid_dead(4684, timeout=0.5, probe_fn=transient_probe) is True
    assert attempts["n"] == 3, attempts

    # 2a. 80ms budget: two pre-deadline PidProbeErrors, post-deadline call would return False -> must raise PidProbeError without post-deadline probe
    t_start = time.monotonic()
    post_deadline_called = {"v": False}
    err_calls = {"n": 0}
    def post_deadline_probe(p: int) -> bool:
        elapsed = time.monotonic() - t_start
        if elapsed > 0.08:
            post_deadline_called["v"] = True
            return False
        err_calls["n"] += 1
        if err_calls["n"] <= 2:
            raise PidProbeError(f"pre-deadline probe error #{err_calls['n']} for {p}")
        time.sleep(max(0.0, 0.085 - elapsed))
        raise PidProbeError("final pre-deadline error")
    raised = False
    try:
        res_dead = wait_pid_dead(4684, timeout=0.08, probe_fn=post_deadline_probe)
        raise AssertionError(f"wait_pid_dead falsely returned {res_dead!r}")
    except PidProbeError:
        raised = True
    assert raised, "wait_pid_dead must raise PidProbeError after pre-deadline probe errors"
    assert not post_deadline_called["v"], "wait_pid_dead must never invoke probe_fn after deadline"

    # 2b. 80ms budget: single probe blocks 120ms across deadline then returns False -> must return False
    slow_calls = {"n": 0}
    def slow_dead_probe(_p: int) -> bool:
        slow_calls["n"] += 1
        time.sleep(0.12)
        return False
    assert wait_pid_dead(4684, timeout=0.08, probe_fn=slow_dead_probe) is False, (
        "wait_pid_dead must reject False returned after deadline"
    )
    assert slow_calls["n"] == 1, slow_calls

    # 2c. subprocess.TimeoutExpired during is_pid_alive fails closed with PidProbeError
    orig_run = subprocess.run
    def timeout_run(*args: Any, **kwargs: Any) -> Any:
        cmd = args[0] if args else kwargs.get("args", ["probe"])
        raise subprocess.TimeoutExpired(cmd=cmd, timeout=kwargs.get("timeout", 0.05))
    subprocess.run = timeout_run  # type: ignore[assignment]
    try:
        raised = False
        try:
            is_pid_alive(os.getpid(), timeout=0.05)
        except PidProbeError:
            raised = True
        assert raised, "is_pid_alive must convert subprocess.TimeoutExpired into PidProbeError"
    finally:
        subprocess.run = orig_run  # type: ignore[assignment]

    # 3. normalize_proc=True accepts differing pid/started_at while rejecting differing exit_code
    p_ok = {
        "type": "response",
        "result": {"process_name": "echo-main", "status": "failed", "exit_code": 1, "pid": 1111, "started_at": 1700000000100},
    }
    n_ok = {
        "type": "response",
        "result": {"process_name": "echo-main", "status": "failed", "exit_code": 1, "pid": 2222, "started_at": 1700000000999},
    }
    assert_response_parity("self-test-norm-ok", p_ok, n_ok, normalize_proc=True)

    n_bad_exit = {
        "type": "response",
        "result": {"process_name": "echo-main", "status": "failed", "exit_code": 7, "pid": 2222, "started_at": 1700000000999},
    }
    threw = False
    try:
        assert_response_parity("self-test-norm-bad-exit", p_ok, n_bad_exit, normalize_proc=True)
    except AssertionError:
        threw = True
    assert threw, "normalize_proc=True must fail when exit_code differs"


def run_all_scenarios(
    host_bin: str,
    node_bin: str,
    repo_root: Path,
    run_node: bool,
) -> Dict[str, Any]:
    suite_t0 = time.monotonic()
    tmp = Path(tempfile.mkdtemp(prefix="s4b-parity-"))
    ca_crt, tls_ctx = generate_localhost_tls_material(tmp)
    report: Dict[str, Any] = {
        "host_bin": host_bin,
        "node_bin": node_bin,
        "node_version": subprocess.check_output([node_bin, "--version"], text=True).strip() if run_node else "skipped",
        "platform": platform.system(),
        "helper_self_tests_passed": True,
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

        def exec_scenario(name: str, fn: Callable[[], Dict[str, Any]]) -> None:
            t0 = time.monotonic()
            try:
                details = fn()
                report["scenarios"][name] = {
                    "passed": True,
                    "duration_ms": round((time.monotonic() - t0) * 1000.0, 1),
                    **details,
                }
                report["passed_scenarios"] += 1
            except Exception as exc:
                tb = traceback.format_exc()
                err_info = {
                    "scenario": name,
                    "passed": False,
                    "duration_ms": round((time.monotonic() - t0) * 1000.0, 1),
                    "error": f"{type(exc).__name__}: {exc}",
                    "traceback": tb,
                }
                report["scenarios"][name] = err_info
                report["failures"].append(err_info)
                report["failed_scenarios"] += 1

        # ------------------------------------------------------------------
        # S4b-01: exec basic, env inheritance + overlay, working_dir, errors, shell
        # ------------------------------------------------------------------
        def scenario_exec_basic() -> Dict[str, Any]:
            def build(r: Path) -> None:
                (r / "sub").mkdir()

            p_root, n_root = make_paired_roots(tmp, "s01-exec", build)
            sess = DualSession(
                host_bin, node_bin, repo_root, run_node, tls_ctx, tls_env_pion, tls_env_node,
                tmp, p_root, n_root, extra_host_env={"S4B_HOST_INHERITED": "host-ok"},
            )
            try:
                # Basic stdout + stderr + host env + caller env overlay + working_dir
                pr, _, nr, _ = sess.call_both(
                    "ex-01",
                    "exec",
                    {
                        "command": "printf 'out:%s:%s:%s:%s' \"$S4B_HOST_INHERITED\" \"$S4B_CALLER\" \"$S4B_NUM\" \"$S4B_BOOL\"; printf 'err:%s' \"$(basename \"$(pwd)\")\" >&2",
                        "working_dir": "sub",
                        "env": {"S4B_CALLER": "val", "S4B_NUM": 99, "S4B_BOOL": True},
                    },
                )
                res = assert_response_parity("ex-01", pr, nr)
                assert res == {
                    "exit_code": 0,
                    "stdout": "out:host-ok:val:99:true",
                    "stderr": "err:sub",
                    "truncated": False,
                    "status": "completed",
                }, res

                # Explicit sh + non-zero exit code
                pr, _, nr, _ = sess.call_both("ex-02-nz", "exec", {"command": "printf fail >&2; exit 7", "shell": "sh"})
                res = assert_response_parity("ex-02-nz", pr, nr)
                assert res == {
                    "exit_code": 7,
                    "stdout": "",
                    "stderr": "fail",
                    "truncated": False,
                    "status": "completed",
                }, res

                # Error cases: missing command, unsupported shell, missing working_dir
                pr, _, nr, _ = sess.call_both("ex-03-missing-cmd", "exec", {})
                assert_error_parity("ex-03-missing-cmd", pr, nr, ("'command' is required",))

                pr, _, nr, _ = sess.call_both("ex-04-bad-shell", "exec", {"command": "echo hi", "shell": "zsh"})
                assert_error_parity("ex-04-bad-shell", pr, nr, ("'shell' is sh or powershell",))

                pr, _, nr, _ = sess.call_both("ex-05-missing-cwd", "exec", {"command": "echo hi", "working_dir": "no-such-dir-s4b"})
                assert_error_parity("ex-05-missing-cwd", pr, nr, ("ENOENT",))

                # PowerShell check: executes on Windows (or if pwsh exists), else returns exact error
                if IS_WINDOWS:
                    pr, _, nr, _ = sess.call_both("ex-06-ps", "exec", {"command": "Write-Output 'ps-s4b-ok'", "shell": "powershell"})
                    res_ps = assert_response_parity("ex-06-ps", pr, nr)
                    assert res_ps["exit_code"] == 0 and "ps-s4b-ok" in res_ps["stdout"] and res_ps["status"] == "completed", res_ps
                elif shutil.which("pwsh") is None:
                    pr, _, nr, _ = sess.call_both("ex-06-nops", "exec", {"command": "Write-Output hi", "shell": "powershell"})
                    assert_error_parity("ex-06-nops", pr, nr, ("PowerShell is not on this device",))

                return {"cases": 6}
            finally:
                sess.close()

        exec_scenario("S4b-01-exec-basic-env-cwd", scenario_exec_basic)

        # ------------------------------------------------------------------
        # S4b-02: exec timeout (group kill + exact payload) & 64 KiB truncation boundaries
        # ------------------------------------------------------------------
        def scenario_exec_timeout_truncation() -> Dict[str, Any]:
            p_root, n_root = make_paired_roots(tmp, "s02-exec-tt", lambda _r: None)
            sess = DualSession(host_bin, node_bin, repo_root, run_node, tls_ctx, tls_env_pion, tls_env_node, tmp, p_root, n_root)
            try:
                # Truncation boundaries: 65535 (false), 65536 (true), 70000 (capped 65536, true), stderr 70000 (capped 65536, true)
                for cid, code, exp_out_len, exp_err_len, exp_trunc in [
                    ("tr-65535", "import sys; sys.stdout.write('A'*65535)", 65535, 0, False),
                    ("tr-65536", "import sys; sys.stdout.write('B'*65536)", 65536, 0, True),
                    ("tr-70000", "import sys; sys.stdout.write('C'*70000)", 65536, 0, True),
                    ("tr-stderr", "import sys; sys.stdout.write('0123456789'); sys.stderr.write('E'*70000)", 10, 65536, True),
                ]:
                    pr, _, nr, _ = sess.call_both(cid, "exec", {"command": py_cmd_for_sh(code)})
                    res = assert_response_parity(cid, pr, nr)
                    assert res["exit_code"] == 0 and res["status"] == "completed", res
                    assert len(res["stdout"]) == exp_out_len, (cid, len(res["stdout"]), exp_out_len)
                    assert len(res["stderr"]) == exp_err_len, (cid, len(res["stderr"]), exp_err_len)
                    assert res["truncated"] is exp_trunc, (cid, res["truncated"], exp_trunc)

                # Timeout: child atomically writes its PID to child.pid then sleeps 20s; unconditionally assert child is killed!
                sleep_code = (
                    "import os, time\n"
                    "with open('child.pid.tmp', 'w') as f:\n"
                    "    f.write(str(os.getpid()))\n"
                    "    f.flush()\n"
                    "os.replace('child.pid.tmp', 'child.pid')\n"
                    "time.sleep(20)"
                )
                pr, _, nr, _ = sess.call_both("to-2s", "exec", {"command": py_cmd_for_sh(sleep_code), "timeout": 2})
                res_to = assert_response_parity("to-2s", pr, nr)
                assert res_to == {
                    "exit_code": -1,
                    "stdout": "",
                    "stderr": "timed out after 2s",
                    "truncated": False,
                    "status": "timeout",
                }, res_to

                pid_file = p_root / "child.pid"
                assert pid_file.exists(), f"exec timeout child did not write {pid_file} before 2s timeout"
                raw_pid = pid_file.read_text(encoding="utf-8").strip()
                assert raw_pid.isdigit() and int(raw_pid) > 0, f"invalid child.pid contents: {raw_pid!r}"
                cpid = int(raw_pid)
                assert wait_pid_dead(cpid, timeout=4.0), (
                    f"exec timeout leaked child pid {cpid}; diag={describe_pid_diagnostics(cpid)!r}"
                )

                return {"cases": 5}
            finally:
                sess.close()

        exec_scenario("S4b-02-exec-timeout-truncation", scenario_exec_timeout_truncation)

        # ------------------------------------------------------------------
        # S4b-03: process_start / list / write / tail / stop full lifecycle & parity
        # ------------------------------------------------------------------
        def scenario_process_lifecycle() -> Dict[str, Any]:
            def build(r: Path) -> None:
                (r / "granted").mkdir()
                (r / "other").mkdir()

            p_root, n_root = make_paired_roots(tmp, "s03-proc", build)
            sess = DualSession(
                host_bin, node_bin, repo_root, run_node, tls_ctx, tls_env_pion, tls_env_node,
                tmp, p_root, n_root,
                extra_host_env={"S4B_SECRET_FILTERED": "must-not-leak"},
            )
            try:
                echo_script = (
                    "import os, sys\n"
                    "print('ready:' + os.environ.get('S4B_PROC_ENV','') + ':' + os.environ.get('S4B_SECRET_FILTERED',''), flush=True)\n"
                    "print('stderr-ready', file=sys.stderr, flush=True)\n"
                    "for line in sys.stdin:\n"
                    "    print('echo:' + line.rstrip('\\r\\n'), flush=True)\n"
                )
                # 1. Start inside granted dir
                start_params = {
                    "process_name": "echo-main",
                    "command": sys.executable,
                    "args": ["-u", "-c", echo_script],
                    "working_dir": "granted",
                    "enforce_root": True,
                    "root_grants": ["granted"],
                    "env": {"S4B_PROC_ENV": "custom42"},
                }
                pr, _, nr, _ = sess.call_both("ps-01-start", "process_start", start_params)
                res_s = assert_response_parity("ps-01-start", pr, nr, normalize_proc=True)
                assert res_s["process_name"] == "echo-main" and res_s["status"] == "running", res_s
                assert isinstance(res_s.get("pid"), int) and res_s["pid"] > 0, res_s
                assert isinstance(res_s.get("started_at"), int) and res_s["started_at"] > 0, res_s
                assert "exit_code" not in res_s and "error" not in res_s, res_s

                # 2. Duplicate running rejected
                pr, _, nr, _ = sess.call_both("ps-02-dup", "process_start", {"process_name": "echo-main", "command": sys.executable, "args": ["-c", "pass"]})
                assert_error_parity("ps-02-dup", pr, nr, ("is already running",))

                # 3. Working dir outside root_grants rejected
                pr, _, nr, _ = sess.call_both(
                    "ps-03-outside",
                    "process_start",
                    {
                        "process_name": "bad-grant",
                        "command": sys.executable,
                        "args": ["-c", "pass"],
                        "working_dir": "other",
                        "enforce_root": True,
                        "root_grants": ["granted"],
                    },
                )
                assert_error_parity("ps-03-outside", pr, nr, ("outside root_grants",))

                # 4. Missing command rejected
                pr, _, nr, _ = sess.call_both("ps-04-nocmd", "process_start", {"process_name": "nocmd"})
                assert_error_parity("ps-04-nocmd", pr, nr, ("'command' is required",))

                # 5. process_list shows echo-main running
                pr, _, nr, _ = sess.call_both("pl-01", "process_list", {})
                res_l = assert_response_parity("pl-01", pr, nr, normalize_proc=True)
                assert len(res_l["processes"]) == 1 and res_l["processes"][0]["process_name"] == "echo-main", res_l

                # 6. process_write with append_newline, empty data, unknown process
                pr, _, nr, _ = sess.call_both("pw-01", "process_write", {"process_name": "echo-main", "data": "ping-s4b", "append_newline": True})
                assert assert_response_parity("pw-01", pr, nr) == {"bytes_written": 9}

                pr, _, nr, _ = sess.call_both("pw-02-empty", "process_write", {"process_name": "echo-main", "data": ""})
                assert assert_response_parity("pw-02-empty", pr, nr) == {"bytes_written": 0}

                pr, _, nr, _ = sess.call_both("pw-03-unknown", "process_write", {"process_name": "no-such-proc", "data": "x"})
                assert_error_parity("pw-03-unknown", pr, nr, ("not found",))

                # 7. process_tail stdout & stderr + verify env filtering (S4B_SECRET_FILTERED is empty!)
                p_out, p_off, _ = collect_tail_until(sess.conn_pion, "echo-main", "echo:ping-s4b\n", "stdout", "pt-p-out")
                assert "ready:custom42:" in p_out and "must-not-leak" not in p_out and "echo:ping-s4b\n" in p_out.replace("\r\n", "\n"), repr(p_out)
                p_err, _, _ = collect_tail_until(sess.conn_pion, "echo-main", "stderr-ready\n", "stderr", "pt-p-err")
                assert "stderr-ready\n" in p_err.replace("\r\n", "\n"), repr(p_err)
                if sess.conn_node is not None:
                    n_out, n_off, _ = collect_tail_until(sess.conn_node, "echo-main", "echo:ping-s4b\n", "stdout", "pt-n-out")
                    assert "ready:custom42:" in n_out and "must-not-leak" not in n_out and "echo:ping-s4b\n" in n_out.replace("\r\n", "\n"), repr(n_out)
                    assert p_out.replace("\r\n", "\n") == n_out.replace("\r\n", "\n"), (p_out, n_out)

                # 8. process_tail IEEE-754 Double boundary offsets & max_bytes / tail_bytes / bad stream
                for cid, params in [
                    ("pt-u32", {"process_name": "echo-main", "from_offset": 4294967296}),
                    ("pt-1e20", {"process_name": "echo-main", "from_offset": 1e20}),
                    ("pt-neg", {"process_name": "echo-main", "from_offset": -5, "max_bytes": 5}),
                    ("pt-slice", {"process_name": "echo-main", "from_offset": 0, "max_bytes": 5}),
                    ("pt-tail6", {"process_name": "echo-main", "tail_bytes": 6}),
                ]:
                    pr, _, nr, _ = sess.call_both(cid, "process_tail", params)
                    res_t = assert_response_parity(cid, pr, nr, normalize_proc=True)
                    if cid in ("pt-u32", "pt-1e20"):
                        assert res_t["data"] == "" and res_t["truncated"] is False and res_t["offset"] == res_t["next_offset"] == p_off, res_t
                    elif cid == "pt-neg":
                        assert res_t["offset"] == 0 and res_t["next_offset"] == 5 and res_t["truncated"] is True and res_t["data"] == "ready", res_t
                    elif cid == "pt-slice":
                        assert res_t["offset"] == 0 and res_t["next_offset"] == 5 and res_t["truncated"] is False and res_t["data"] == "ready", res_t
                    elif cid == "pt-tail6":
                        assert len(res_t["data"]) == 6 and res_t["truncated"] is False and res_t["next_offset"] == p_off, res_t

                pr, _, nr, _ = sess.call_both("pt-bad-stream", "process_tail", {"process_name": "echo-main", "stream": "stdlog"})
                assert_error_parity("pt-bad-stream", pr, nr, ("'stream' must be stdout or stderr",))

                pr, _, nr, _ = sess.call_both("pt-unknown", "process_tail", {"process_name": "missing-proc"})
                assert_error_parity("pt-unknown", pr, nr, ("not found",))

                # 9. process_stop + idempotent second stop + unknown stop
                pr, _, nr, _ = sess.call_both("pst-01", "process_stop", {"process_name": "echo-main"})
                res_st1 = assert_response_parity("pst-01", pr, nr, normalize_proc=True)
                assert res_st1["status"] in ("exited", "failed") and isinstance(res_st1.get("exit_code"), int), res_st1

                pr, _, nr, _ = sess.call_both("pst-02-idem", "process_stop", {"process_name": "echo-main"})
                res_st2 = assert_response_parity("pst-02-idem", pr, nr, normalize_proc=True)
                assert res_st2 == res_st1, (res_st1, res_st2)

                pr, _, nr, _ = sess.call_both("pst-03-unknown", "process_stop", {"process_name": "missing-proc"})
                assert_error_parity("pst-03-unknown", pr, nr, ("not found",))

                # 10. process_write on stopped process refused
                pr, _, nr, _ = sess.call_both("pw-04-stopped", "process_write", {"process_name": "echo-main", "data": "x"})
                assert_error_parity("pw-04-stopped", pr, nr, ("is not running",))

                # 11. Post-exit process_tail readback from offset 0 still works
                pr, _, nr, _ = sess.call_both("pt-post-exit", "process_tail", {"process_name": "echo-main", "from_offset": 0})
                res_post = assert_response_parity("pt-post-exit", pr, nr, normalize_proc=True)
                assert "echo:ping-s4b" in res_post["data"], res_post

                # 12. Re-starting same process_name after exit succeeds
                pr, _, nr, _ = sess.call_both(
                    "ps-05-restart",
                    "process_start",
                    {"process_name": "echo-main", "command": sys.executable, "args": ["-c", "print('restarted', flush=True)"]},
                )
                assert_response_parity("ps-05-restart", pr, nr, normalize_proc=True)
                p_re, _, _ = collect_tail_until(sess.conn_pion, "echo-main", "restarted\n", "stdout", "pt-re")
                assert "restarted\n" in p_re.replace("\r\n", "\n"), repr(p_re)

                return {"checks": 12}
            finally:
                sess.close()

        exec_scenario("S4b-03-process-lifecycle-io", scenario_process_lifecycle)

        # ------------------------------------------------------------------
        # S4b-04: 2 MiB ring wraparound, exit 0 vs exit 7, auto-generated process_name, sorted list
        # ------------------------------------------------------------------
        def scenario_process_ring_and_exit() -> Dict[str, Any]:
            p_root, n_root = make_paired_roots(tmp, "s04-ring", lambda _r: None)
            sess = DualSession(host_bin, node_bin, repo_root, run_node, tls_ctx, tls_env_pion, tls_env_node, tmp, p_root, n_root)
            try:
                # 1. Process writing 2.2 MiB + tail marker "ZZZZZZZZZZZZZZZZ" then exiting 0
                big_len = MAX_PROCESS_BYTES + 200_000
                big_script = f"import sys; sys.stdout.buffer.write(b'A'*{big_len} + b'Z'*16); sys.stdout.buffer.flush()"
                pr, _, nr, _ = sess.call_both(
                    "rg-01-start",
                    "process_start",
                    {"process_name": "b-ring", "command": sys.executable, "args": ["-c", big_script]},
                )
                assert_response_parity("rg-01-start", pr, nr, normalize_proc=True)

                p_fin = wait_proc_finished(sess.conn_pion, "b-ring", "rg-wait-p")
                assert p_fin["status"] == "exited" and p_fin["exit_code"] == 0 and "error" not in p_fin, p_fin
                if sess.conn_node is not None:
                    n_fin = wait_proc_finished(sess.conn_node, "b-ring", "rg-wait-n")
                    assert n_fin["status"] == "exited" and n_fin["exit_code"] == 0, n_fin

                # Reading from offset 0 must report truncated=True and offset == 200016
                pr, _, nr, _ = sess.call_both("rg-02-from0", "process_tail", {"process_name": "b-ring", "from_offset": 0, "max_bytes": 16})
                res_f0 = assert_response_parity("rg-02-from0", pr, nr, normalize_proc=True)
                assert res_f0["truncated"] is True and res_f0["offset"] == 200_016 and res_f0["next_offset"] == 200_032 and res_f0["data"] == "A" * 16, res_f0

                # tail_bytes=16 reads exact end marker without truncated=True
                pr, _, nr, _ = sess.call_both("rg-03-tail16", "process_tail", {"process_name": "b-ring", "tail_bytes": 16})
                res_t16 = assert_response_parity("rg-03-tail16", pr, nr, normalize_proc=True)
                assert res_t16["truncated"] is False and res_t16["data"] == "Z" * 16 and res_t16["next_offset"] == 2_297_168, res_t16

                # 2. Non-zero exit 7 -> status="failed", exit_code=7, error="exit status 7"
                pr, _, nr, _ = sess.call_both(
                    "nz-01-start",
                    "process_start",
                    {"process_name": "a-fail7", "command": sys.executable, "args": ["-c", "import sys; sys.exit(7)"]},
                )
                assert_response_parity("nz-01-start", pr, nr, normalize_proc=True)
                p_f7 = wait_proc_finished(sess.conn_pion, "a-fail7", "nz-wait-p")
                assert p_f7["status"] == "failed" and p_f7["exit_code"] == 7 and p_f7.get("error") == "exit status 7", p_f7
                if sess.conn_node is not None:
                    n_f7 = wait_proc_finished(sess.conn_node, "a-fail7", "nz-wait-n")
                    assert strip_dynamic_proc_fields(p_f7) == strip_dynamic_proc_fields(n_f7), (p_f7, n_f7)

                # 3. process_list is lexicographically sorted: ["a-fail7", "b-ring"]
                pr, _, nr, _ = sess.call_both("pl-sorted", "process_list", {})
                res_ls = assert_response_parity("pl-sorted", pr, nr, normalize_proc=True)
                names = [p["process_name"] for p in res_ls["processes"]]
                assert names == ["a-fail7", "b-ring"], names

                # 4. Omitted process_name auto-generates "proc-<base36>"
                pr, _, nr, _ = sess.call_both(
                    "auto-01",
                    "process_start",
                    {"command": sys.executable, "args": ["-c", "pass"]},
                )
                assert pr.get("type") == "response", pr
                auto_name = pr["result"]["process_name"]
                assert auto_name.startswith("proc-") and len(auto_name) > 5, pr["result"]
                if nr is not None:
                    assert nr.get("type") == "response" and nr["result"]["process_name"].startswith("proc-"), nr

                return {
                    "ring_offset": res_f0["offset"],
                    "ring_next_offset": res_t16["next_offset"],
                    "fail7_exit_code": p_f7["exit_code"],
                    "auto_name": auto_name,
                }
            finally:
                sess.close()

        exec_scenario("S4b-04-process-ring-and-exit", scenario_process_ring_and_exit)

        # ------------------------------------------------------------------
        # S4b-05: scope matrix refusal, live device_access downgrade kill, shutdown orphan cleanup
        # ------------------------------------------------------------------
        def scenario_scope_and_cleanup() -> Dict[str, Any]:
            # Part A: Scope matrix refuses all 6 methods in off, read, and non-device local_file_read
            modes = [
                ("device-off", True, "off", ""),
                ("device-read", True, "read", ""),
                ("nondev-scoped", False, "read", "local_file_read"),
            ]
            refused_count = 0
            for label, dev_mode, acc, scope_val in modes:
                p_root, n_root = make_paired_roots(tmp, f"s05-{label}", lambda _r: None)
                sess = DualSession(
                    host_bin, node_bin, repo_root, run_node, tls_ctx, tls_env_pion, tls_env_node,
                    tmp, p_root, n_root, device_mode=dev_mode, access=acc, scope=scope_val,
                )
                try:
                    assert sess.init_meta_pion["capabilities"]["persistent_processes"] is False, sess.init_meta_pion
                    for method, params in [
                        ("exec", {"command": "echo hi"}),
                        ("process_start", {"command": sys.executable, "args": ["-c", "pass"]}),
                        ("process_list", {}),
                        ("process_write", {"process_name": "x", "data": "a"}),
                        ("process_tail", {"process_name": "x"}),
                        ("process_stop", {"process_name": "x"}),
                    ]:
                        pr, _, nr, _ = sess.call_both(f"{label}-{method}", method, params)
                        assert_error_parity(f"{label}-{method}", pr, nr, ("not permitted for a local_file_read station",))
                        refused_count += 1
                finally:
                    sess.close()

            # Part B: Full mode metadata + live device_access downgrade (full -> read) kills running child
            p_root, n_root = make_paired_roots(tmp, "s05-downgrade", lambda _r: None)
            sess = DualSession(host_bin, node_bin, repo_root, run_node, tls_ctx, tls_env_pion, tls_env_node, tmp, p_root, n_root)
            try:
                caps = sess.init_meta_pion["capabilities"]
                assert caps["persistent_processes"] is True, caps
                impl = caps["implemented_methods"]
                assert EXPECTED_14_METHODS.issubset(set(impl)) and len(set(impl)) == len(impl), impl

                pr, _, nr, _ = sess.call_both(
                    "dg-start",
                    "process_start",
                    {"process_name": "dg-sleeper", "command": sys.executable, "args": ["-c", "import time; time.sleep(30)"]},
                )
                res_dg = assert_response_parity("dg-start", pr, nr, normalize_proc=True)
                dg_pid = int(res_dg["pid"])
                assert is_pid_alive(dg_pid), f"expected dg-sleeper pid {dg_pid} alive"

                pr, pm, nr, _ = sess.call_both("dg-drop", "device_access", {"access": "read"}, collect_metadata=True)
                assert_response_parity("dg-drop", pr, nr)
                assert len(pm) >= 1 and pm[-1]["capabilities"]["persistent_processes"] is False, pm
                assert wait_pid_dead(dg_pid, timeout=5.0), (
                    f"device_access downgrade leaked pid {dg_pid}; diag={describe_pid_diagnostics(dg_pid)!r}"
                )
            finally:
                sess.close()

            # Part C: Graceful shutdown terminates all running managed processes (zero orphans)
            p_root2, n_root2 = make_paired_roots(tmp, "s05-shutdown", lambda _r: None)
            sess2 = DualSession(host_bin, node_bin, repo_root, run_node, tls_ctx, tls_env_pion, tls_env_node, tmp, p_root2, n_root2)
            shut_pid = 0
            try:
                pr, _, nr, _ = sess2.call_both(
                    "sh-start",
                    "process_start",
                    {"process_name": "sh-sleeper", "command": sys.executable, "args": ["-c", "import time; time.sleep(30)"]},
                )
                res_sh = assert_response_parity("sh-start", pr, nr, normalize_proc=True)
                shut_pid = int(res_sh["pid"])
                assert is_pid_alive(shut_pid), f"expected sh-sleeper pid {shut_pid} alive"
            finally:
                rc_shut = sess2.close()
            assert rc_shut == 0, f"expected clean exit 0 on graceful stop, got {rc_shut}"
            assert wait_pid_dead(shut_pid, timeout=5.0), (
                f"connector shutdown leaked managed process pid {shut_pid}; diag={describe_pid_diagnostics(shut_pid)!r}"
            )

            return {"scope_refusals": refused_count, "downgrade_killed_pid": dg_pid, "shutdown_killed_pid": shut_pid}

        exec_scenario("S4b-05-scope-and-cleanup", scenario_scope_and_cleanup)

        # ------------------------------------------------------------------
        # S4b-06: `host_main run` multi-instance supervisor exec + process_start/list/stop,
        #         hot `instances/*.json` scope downgrade kill, instance removal cleanup,
        #         two-device-instance dial-window sibling downgrade kill,
        #         non-device `scope="", access="read"` reconnect preservation, and
        #         `reconnect=false` fast cancellation of long `exec` + managed process
        # ------------------------------------------------------------------
        def scenario_host_main_run_instances() -> Dict[str, Any]:
            s3b_path = Path(__file__).resolve().with_name("connector_s3b_instances.py")
            spec = importlib.util.spec_from_file_location("connector_s3b_instances_mod", s3b_path)
            assert spec is not None and spec.loader is not None, f"cannot load {s3b_path}"
            s3b = importlib.util.module_from_spec(spec)
            spec.loader.exec_module(s3b)

            def wait_metadata_scope(conn: FakeSalixConn, want_scope: str, want_pp: bool, timeout: float = 8.0) -> Dict[str, Any]:
                deadline = time.monotonic() + timeout
                while True:
                    rem = deadline - time.monotonic()
                    if rem <= 0:
                        raise AssertionError(f"timed out waiting for metadata scope={want_scope!r} persistent_processes={want_pp}")
                    msg = conn.recv_json(timeout=rem, skip_types=("heartbeat",))
                    if msg.get("type") == "metadata":
                        caps = msg.get("capabilities", {})
                        if caps.get("scope") == want_scope and caps.get("persistent_processes") is want_pp:
                            return msg

            def accept_by_tokens(server: FakeSalixServer, tokens: set[str], timeout: float = 10.0) -> Dict[str, FakeSalixConn]:
                got: Dict[str, FakeSalixConn] = {}
                deadline = time.monotonic() + timeout
                while len(got) < len(tokens):
                    rem = deadline - time.monotonic()
                    if rem <= 0:
                        raise TimeoutError(f"timed out waiting for tokens {sorted(tokens - set(got))}; got={sorted(got)}")
                    c = server.wait_conn(timeout=rem)
                    tok = c.bearer_token
                    assert tok in tokens and tok not in got, f"unexpected connection token={tok!r}; want={sorted(tokens)}"
                    got[tok] = c
                return got

            run_tmp = tmp / "s06-host-main-run"
            data_dir = run_tmp / "data"
            app_dir = run_tmp / "app"
            ws_root = run_tmp / "ws_root"
            idx_root = run_tmp / "index"
            ws_root.mkdir(parents=True, exist_ok=True)
            idx_root.mkdir(parents=True, exist_ok=True)

            srv: Optional[FakeSalixServer] = None
            pion_run: Optional[Any] = None
            try:
                srv = FakeSalixServer(ssl_ctx=tls_ctx)
                pion_run = s3b.PionRunHarness(host_bin, data_dir, app_dir, rescan_ms=60)
                saved_env = {k: os.environ.get(k) for k in tls_env_pion}
                try:
                    os.environ.update(tls_env_pion)
                    pion_run.start()
                finally:
                    for k, old_v in saved_env.items():
                        if old_v is None:
                            os.environ.pop(k, None)
                        else:
                            os.environ[k] = old_v

                inst_dir = data_dir / "connector" / "instances"
                inst_file = inst_dir / "ws_s4b.json"
                cfg_full = s3b.build_desktop_instance_json(
                    "ws-s4b", srv.url, "tok-s4b-run", str(ws_root), str(idx_root), scope="", device=True
                )
                s3b.write_atomic_json(inst_file, cfg_full)

                conn = srv.wait_conn(timeout=10.0)
                assert conn.bearer_token == "tok-s4b-run", conn.bearer_token
                init_meta = conn.recv_json(timeout=5.0)
                caps = init_meta["capabilities"]
                assert caps["persistent_processes"] is True, caps
                impl = caps["implemented_methods"]
                assert EXPECTED_14_METHODS.issubset(set(impl)) and len(set(impl)) == len(impl), caps
                conn.send_json({
                    "type": "connected",
                    "connector_run_id": "run-s4b-06",
                    "device_id": "dev-s4b-06",
                    "connector_id": "conn-s4b-06",
                    "owner_user_id": "usr_s4b_owner",
                    "connection_generation": 1,
                    "binary_streams": True,
                })

                # 1. exec over `host_main run` supervised instance
                rep_ex, _ = conn.request("run-ex-01", "exec", {"command": "printf 'run-s4b-ok'"})
                assert rep_ex.get("type") == "response" and rep_ex["result"] == {
                    "exit_code": 0,
                    "stdout": "run-s4b-ok",
                    "stderr": "",
                    "truncated": False,
                    "status": "completed",
                }, rep_ex

                # 2. process_start -> process_list -> process_stop
                rep_ps, _ = conn.request(
                    "run-ps-01",
                    "process_start",
                    {"process_name": "run-p1", "command": sys.executable, "args": ["-c", "import time; time.sleep(30)"]},
                )
                assert rep_ps.get("type") == "response" and rep_ps["result"]["status"] == "running", rep_ps
                p1_pid = int(rep_ps["result"]["pid"])
                assert is_pid_alive(p1_pid), f"expected run-p1 pid {p1_pid} alive"

                rep_pl, _ = conn.request("run-pl-01", "process_list", {})
                assert rep_pl.get("type") == "response" and any(
                    p["process_name"] == "run-p1" and p["status"] == "running" for p in rep_pl["result"]["processes"]
                ), rep_pl

                rep_st, _ = conn.request("run-st-01", "process_stop", {"process_name": "run-p1"})
                assert rep_st.get("type") == "response" and rep_st["result"]["status"] in ("exited", "failed"), rep_st
                assert wait_pid_dead(p1_pid, timeout=4.0), (
                    f"host_main run process_stop leaked pid {p1_pid}; diag={describe_pid_diagnostics(p1_pid)!r}"
                )

                # 3. Hot-reload `instances/ws_s4b.json` downgrade (`"" -> "local_file_read"`) kills background child
                rep_dg, _ = conn.request(
                    "run-dg-start",
                    "process_start",
                    {"process_name": "run-dg", "command": sys.executable, "args": ["-c", "import time; time.sleep(30)"]},
                )
                assert rep_dg.get("type") == "response" and rep_dg["result"]["status"] == "running", rep_dg
                dg_pid = int(rep_dg["result"]["pid"])
                assert is_pid_alive(dg_pid), f"expected run-dg pid {dg_pid} alive"

                cfg_read = s3b.build_desktop_instance_json(
                    "ws-s4b", srv.url, "tok-s4b-run", str(ws_root), str(idx_root), scope="local_file_read", device=True
                )
                s3b.write_atomic_json(inst_file, cfg_read)
                wait_metadata_scope(conn, "local_file_read", False, timeout=8.0)
                assert wait_pid_dead(dg_pid, timeout=4.0), (
                    f"instances/*.json hot downgrade leaked pid {dg_pid}; diag={describe_pid_diagnostics(dg_pid)!r}"
                )
                rep_refused, _ = conn.request("run-dg-exec", "exec", {"command": "echo nope"})
                assert rep_refused.get("type") == "error" and "not permitted for a local_file_read station" in str(rep_refused.get("error", "")), rep_refused

                # 4. Upgrade back to full, start sleeper, then DELETE `instances/ws_s4b.json`:
                #    verify conn closes, child is killed, AND `host_main run` supervisor remains healthy.
                s3b.write_atomic_json(inst_file, cfg_full)
                wait_metadata_scope(conn, "", True, timeout=8.0)
                rep_rm, _ = conn.request(
                    "run-rm-start",
                    "process_start",
                    {"process_name": "run-rm", "command": sys.executable, "args": ["-c", "import time; time.sleep(30)"]},
                )
                assert rep_rm.get("type") == "response" and rep_rm["result"]["status"] == "running", rep_rm
                rm_pid = int(rep_rm["result"]["pid"])
                assert is_pid_alive(rm_pid), f"expected run-rm pid {rm_pid} alive"

                inst_file.unlink()
                conn.wait_closed(timeout=8.0)
                assert wait_pid_dead(rm_pid, timeout=5.0), (
                    f"instances/*.json removal leaked pid {rm_pid}; diag={describe_pid_diagnostics(rm_pid)!r}"
                )
                assert pion_run.proc is not None and pion_run.proc.poll() is None, (
                    f"host_main run exited unexpectedly after instance delete: rc={pion_run.proc.returncode if pion_run.proc else None}"
                )
                hz_code, _ = s3b.http_get_healthz(pion_run.admin_port)
                assert hz_code == 200, f"expected healthz 200 after instance delete, got {hz_code}"

                # 5. Two `device=true` instances (A & B): B starts managed process, disconnects, and while B is
                #    mid-dial A downgrades shared device access to `read`. When B's dial completes, B MUST publish
                #    initial metadata `access="read"` AND immediately kill its pre-reconnect managed process.
                inst_a = inst_dir / "ws_dev_a.json"
                inst_b = inst_dir / "ws_dev_b.json"
                s3b.write_atomic_json(
                    inst_a,
                    s3b.build_desktop_instance_json(
                        "ws-dev-a", srv.url, "tok-dev-a", str(ws_root), str(idx_root), scope="", device=True
                    ),
                )
                s3b.write_atomic_json(
                    inst_b,
                    s3b.build_desktop_instance_json(
                        "ws-dev-b", srv.url, "tok-dev-b", str(ws_root), str(idx_root), scope="", device=True
                    ),
                )
                ab_conns = accept_by_tokens(srv, {"tok-dev-a", "tok-dev-b"}, timeout=10.0)
                conn_a = ab_conns["tok-dev-a"]
                conn_b = ab_conns["tok-dev-b"]
                for label, c, rid in (("A", conn_a, "run-dev-a"), ("B", conn_b, "run-dev-b")):
                    m = c.recv_json(timeout=5.0)
                    assert m.get("type") == "metadata" and m["capabilities"]["persistent_processes"] is True, (label, m)
                    c.send_json({
                        "type": "connected",
                        "connector_run_id": rid,
                        "device_id": "dev-s4b-06",
                        "connector_id": f"conn-{label}",
                        "owner_user_id": "usr_s4b_owner",
                        "connection_generation": 1,
                        "binary_streams": True,
                    })

                rep_b_ps, _ = conn_b.request(
                    "devb-ps-01",
                    "process_start",
                    {"process_name": "b-dial-sleeper", "command": sys.executable, "args": ["-c", "import time; time.sleep(30)"]},
                )
                assert rep_b_ps.get("type") == "response" and rep_b_ps["result"]["status"] == "running", rep_b_ps
                b_dial_pid = int(rep_b_ps["result"]["pid"])
                assert is_pid_alive(b_dial_pid), f"expected b-dial-sleeper pid {b_dial_pid} alive"

                b_dial_entered, b_dial_release = srv.hold_next_handshake_for_token("tok-dev-b")
                conn_b.drop()
                assert b_dial_entered.wait(timeout=8.0), "instance B did not enter reconnect dial window within 8s"

                rep_a_dg, a_metas = conn_a.request(
                    "deva-dg-read", "device_access", {"access": "read"}, collect_metadata=True
                )
                assert rep_a_dg.get("type") == "response" and rep_a_dg["result"] == {
                    "access": "read",
                    "allows_operations": False,
                }, rep_a_dg
                assert len(a_metas) >= 1 and a_metas[-1]["capabilities"].get("access") == "read", a_metas

                b_dial_release.set()
                conn_b2 = srv.wait_conn(timeout=10.0)
                assert conn_b2.bearer_token == "tok-dev-b", conn_b2.bearer_token
                b2_meta = conn_b2.recv_json(timeout=5.0)
                assert b2_meta.get("type") == "metadata", b2_meta
                assert b2_meta["capabilities"].get("access") == "read", b2_meta
                assert b2_meta["capabilities"].get("scope") == "local_file_read", b2_meta
                assert b2_meta["capabilities"].get("persistent_processes") is False, b2_meta
                assert wait_pid_dead(b_dial_pid, timeout=5.0), (
                    f"dial-window sibling downgrade leaked instance B pid {b_dial_pid}; "
                    f"diag={describe_pid_diagnostics(b_dial_pid)!r}"
                )

                inst_a.unlink()
                inst_b.unlink()
                conn_a.wait_closed(timeout=8.0)
                conn_b2.wait_closed(timeout=8.0)

                # 6. Non-device `device=false, scope="", access="read"` reconnect control:
                #    managed process MUST survive normal reconnect and `persistent_processes` stays True.
                inst_nd = inst_dir / "ws_nondev.json"
                nd_doc = json.loads(
                    s3b.build_desktop_instance_json(
                        "ws-nondev", srv.url, "tok-nondev", str(ws_root), str(idx_root), scope="", device=False
                    )
                )
                nd_doc["connector"]["access"] = "read"
                s3b.write_atomic_json(inst_nd, json.dumps(nd_doc, separators=(",", ":")))

                conn_nd1 = srv.wait_conn(timeout=10.0)
                assert conn_nd1.bearer_token == "tok-nondev", conn_nd1.bearer_token
                nd1_meta = conn_nd1.recv_json(timeout=5.0)
                assert nd1_meta["capabilities"]["scope"] == "" and nd1_meta["capabilities"]["persistent_processes"] is True, nd1_meta
                nd1_impl = nd1_meta["capabilities"]["implemented_methods"]
                assert EXPECTED_14_METHODS.issubset(set(nd1_impl)) and len(set(nd1_impl)) == len(nd1_impl), nd1_meta
                conn_nd1.send_json({
                    "type": "connected",
                    "connector_run_id": "run-nd-1",
                    "device_id": "dev-s4b-06",
                    "connector_id": "conn-nd",
                    "owner_user_id": "usr_s4b_owner",
                    "connection_generation": 1,
                    "binary_streams": True,
                })

                rep_nd_ps, _ = conn_nd1.request(
                    "nd-ps-01",
                    "process_start",
                    {"process_name": "nd-persist", "command": sys.executable, "args": ["-c", "import time; time.sleep(30)"]},
                )
                assert rep_nd_ps.get("type") == "response" and rep_nd_ps["result"]["status"] == "running", rep_nd_ps
                nd_pid = int(rep_nd_ps["result"]["pid"])
                assert is_pid_alive(nd_pid), f"expected nd-persist pid {nd_pid} alive"

                conn_nd1.drop()
                conn_nd2 = srv.wait_conn(timeout=10.0)
                assert conn_nd2.bearer_token == "tok-nondev", conn_nd2.bearer_token
                nd2_meta = conn_nd2.recv_json(timeout=5.0)
                assert nd2_meta["capabilities"]["scope"] == "" and nd2_meta["capabilities"]["persistent_processes"] is True, nd2_meta
                conn_nd2.send_json({
                    "type": "connected",
                    "connector_run_id": "run-nd-2",
                    "device_id": "dev-s4b-06",
                    "connector_id": "conn-nd",
                    "owner_user_id": "usr_s4b_owner",
                    "connection_generation": 2,
                    "binary_streams": True,
                })

                rep_nd_pl, _ = conn_nd2.request("nd-pl-02", "process_list", {})
                assert rep_nd_pl.get("type") == "response" and any(
                    p["process_name"] == "nd-persist" and p["status"] == "running" and int(p["pid"]) == nd_pid
                    for p in rep_nd_pl["result"]["processes"]
                ), rep_nd_pl
                assert is_pid_alive(nd_pid), f"non-device reconnect unexpectedly killed pid {nd_pid}"

                inst_nd.unlink()
                conn_nd2.wait_closed(timeout=8.0)
                assert wait_pid_dead(nd_pid, timeout=5.0), (
                    f"non-device instance removal leaked pid {nd_pid}; diag={describe_pid_diagnostics(nd_pid)!r}"
                )

                # 7. `reconnect=false` instance with simultaneous long `exec` (30s) + managed process (30s):
                #    when peer closes, BOTH children MUST be terminated within seconds (not blocked 30s)
                #    AND status file writes `state="stopped"` AFTER cleanup while preserving disconnect error.
                inst_nr = inst_dir / "ws_noreconn.json"
                nr_status_path = inst_dir / "ws_noreconn.json.status.json"
                nr_doc = json.loads(
                    s3b.build_desktop_instance_json(
                        "ws-noreconn", srv.url, "tok-noreconn", str(ws_root), str(idx_root), scope="", device=False
                    )
                )
                nr_doc["connector"]["reconnect"] = False
                s3b.write_atomic_json(inst_nr, json.dumps(nr_doc, separators=(",", ":")))

                conn_nr = srv.wait_conn(timeout=10.0)
                assert conn_nr.bearer_token == "tok-noreconn", conn_nr.bearer_token
                nr_meta = conn_nr.recv_json(timeout=5.0)
                assert nr_meta["capabilities"]["persistent_processes"] is True, nr_meta
                conn_nr.send_json({
                    "type": "connected",
                    "connector_run_id": "run-noreconn-01",
                    "device_id": "dev-s4b-06",
                    "connector_id": "conn-noreconn",
                    "owner_user_id": "usr_s4b_owner",
                    "connection_generation": 1,
                    "binary_streams": True,
                })
                s3b.wait_status(
                    nr_status_path,
                    lambda s: s.get("state") == "connected" and s.get("connector_run_id") == "run-noreconn-01",
                    timeout=8.0,
                )

                rep_nr_ps, _ = conn_nr.request(
                    "nr-ps-01",
                    "process_start",
                    {"process_name": "nr-sleeper", "command": sys.executable, "args": ["-c", "import time; time.sleep(30)"]},
                )
                assert rep_nr_ps.get("type") == "response" and rep_nr_ps["result"]["status"] == "running", rep_nr_ps
                nr_proc_pid = int(rep_nr_ps["result"]["pid"])
                assert is_pid_alive(nr_proc_pid), f"expected nr-sleeper pid {nr_proc_pid} alive"

                nr_exec_pid_file = ws_root / "nr_exec.pid"
                nr_exec_code = (
                    "import os, time\n"
                    "with open('nr_exec.pid.tmp', 'w') as f:\n"
                    "    f.write(str(os.getpid()))\n"
                    "    f.flush()\n"
                    "os.replace('nr_exec.pid.tmp', 'nr_exec.pid')\n"
                    "time.sleep(30)"
                )
                conn_nr.send_json({
                    "type": "request",
                    "id": "nr-long-exec",
                    "method": "exec",
                    "params": {"command": py_cmd_for_sh(nr_exec_code), "timeout": 30},
                })
                pid_deadline = time.monotonic() + 8.0
                while not nr_exec_pid_file.exists():
                    if time.monotonic() >= pid_deadline:
                        raise AssertionError(f"long exec did not write {nr_exec_pid_file} within 8s")
                    time.sleep(0.03)
                raw_nr_exec_pid = nr_exec_pid_file.read_text(encoding="utf-8").strip()
                assert raw_nr_exec_pid.isdigit() and int(raw_nr_exec_pid) > 0, raw_nr_exec_pid
                nr_exec_pid = int(raw_nr_exec_pid)
                assert is_pid_alive(nr_exec_pid), f"expected nr_exec_pid {nr_exec_pid} alive"

                t_nr_close = time.monotonic()
                conn_nr.send_close(1000, "peer-shutdown")
                conn_nr.wait_closed(timeout=4.0)
                conn_nr.drop()

                nr_final_st = s3b.wait_status(
                    nr_status_path,
                    lambda s: s.get("state") == "stopped",
                    timeout=8.0,
                )
                nr_stop_elapsed_ms = round((time.monotonic() - t_nr_close) * 1000.0, 1)
                assert nr_stop_elapsed_ms < 8000.0, f"reconnect=false stop took too long: {nr_stop_elapsed_ms}ms"
                assert nr_final_st.get("connector_run_id") == "run-noreconn-01", nr_final_st
                assert bool(nr_final_st.get("last_error_class")), nr_final_st
                assert bool(nr_final_st.get("last_error_message")), nr_final_st
                assert wait_pid_dead(nr_exec_pid, timeout=2.0), (
                    f"reconnect=false exit leaked long exec pid {nr_exec_pid}; diag={describe_pid_diagnostics(nr_exec_pid)!r}"
                )
                assert wait_pid_dead(nr_proc_pid, timeout=2.0), (
                    f"reconnect=false exit leaked managed process pid {nr_proc_pid}; diag={describe_pid_diagnostics(nr_proc_pid)!r}"
                )
                inst_nr.unlink()

                # Final supervisor health check + explicit graceful stop returning exit code 0
                assert pion_run.proc is not None and pion_run.proc.poll() is None, (
                    f"host_main run exited before graceful stop: rc={pion_run.proc.returncode if pion_run.proc else None}"
                )
                hz_code_final, _ = s3b.http_get_healthz(pion_run.admin_port)
                assert hz_code_final == 200, f"expected final healthz 200, got {hz_code_final}"
                rc_run = pion_run.stop_with_op("stop", timeout=8.0)
                assert rc_run == 0, f"expected host_main run graceful stop rc=0, got {rc_run}"

                return {
                    "stopped_pid": p1_pid,
                    "hot_downgrade_killed_pid": dg_pid,
                    "instance_remove_killed_pid": rm_pid,
                    "dial_window_downgrade_killed_pid": b_dial_pid,
                    "nondev_reconnect_preserved_pid": nd_pid,
                    "noreconn_exec_killed_pid": nr_exec_pid,
                    "noreconn_proc_killed_pid": nr_proc_pid,
                    "noreconn_stop_ms": nr_stop_elapsed_ms,
                    "graceful_stop_rc": rc_run,
                }
            finally:
                cleanup_errs: List[Exception] = []
                if pion_run is not None:
                    try:
                        pion_run.close()
                    except Exception as exc:
                        cleanup_errs.append(exc)
                if srv is not None:
                    try:
                        srv.close()
                    except Exception as exc:
                        cleanup_errs.append(exc)
                if cleanup_errs and sys.exc_info()[0] is None:
                    raise cleanup_errs[0]

        exec_scenario("S4b-06-host-main-run-instances", scenario_host_main_run_instances)

    shutil.rmtree(tmp, ignore_errors=True)
    report["duration_ms"] = round((time.monotonic() - suite_t0) * 1000.0, 1)
    report["passed"] = (
        report["failed_scenarios"] == 0
        and report["skipped_scenarios"] == 0
        and report["passed_scenarios"] == len(REQUIRED_SCENARIOS)
    )
    return report


def main() -> int:
    parser = argparse.ArgumentParser(description="Wave S4b real-process WSS exec + managed process parity test")
    parser.add_argument("--host-bin", required=True, help="Path to compiled Pion host_main binary")
    parser.add_argument("--node-bin", default=os.environ.get("COMMA_STATION_NODE", "node"), help="Path to pinned Node 24 binary")
    parser.add_argument("--repo-root", default=str(Path(__file__).resolve().parents[4]), help="Path to Cue repository root")
    parser.add_argument("--report", default="", help="Optional JSON report output path")
    parser.add_argument("--no-node", action="store_true", help="Skip Node reference comparison (CI sparse checkout)")
    args = parser.parse_args()

    run_helper_self_tests()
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
