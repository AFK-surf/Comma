#!/usr/bin/env python3
"""
Wave S3b real-process parity & lifecycle verification harness (`host_main run` multi-instance supervisor).

Simulates desktop `connector_runtime.pion` atomically writing `<data>/connector/instances/<id>.json`
and verifies real `comma-station-pion run` (via real POSIX `--launcher-fds 3,4,5` or Windows
`--launcher-pipe` control transport) against real Node Station (`connectorInstances` + `makeConnector`)
across all 6 scenarios:
  S3B-01-single-instance-boot-status-stat
  S3B-02-multi-workspace-parallel-3
  S3B-03-bad-json-and-delete-isolation
  S3B-04-inplace-hot-update-proxy-token-scope
  S3B-05-restart-on-server-or-name-change
  S3B-06-stop-and-handover-graceful-shutdown

Hard contract: every scenario runs inside isolated error capture so ALL 6 scenarios execute
and emit full results + actual wire/status payloads at the end (never aborting on first failure).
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
REQUIRED_SCENARIOS = [
    "S3B-01-single-instance-boot-status-stat",
    "S3B-02-multi-workspace-parallel-3",
    "S3B-03-bad-json-and-delete-isolation",
    "S3B-04-inplace-hot-update-proxy-token-scope",
    "S3B-05-restart-on-server-or-name-change",
    "S3B-06-stop-and-handover-graceful-shutdown",
    "S3B-07-combined-token-scope-proxy-redial",
    "S3B-08-run-s4a-device-access-and-fs",
    "S3B-09-multi-device-shared-access",
    "S3B-10-concurrent-read-off-convergence",
    "S3B-11-readonly-config-preserves-scope-and-token",
]

# Thin bootstrap invoking frozen `systems/station/src/connector/service.ts` (`connectorInstances`)
# + `systems/station/src/connector/connector.ts` (`makeConnector`) with zero custom protocol logic.
NODE_INSTANCES_BOOTSTRAP = r"""
import { Effect, Exit, Scope } from "effect";
import { makeConnector } from "./src/connector/connector.ts";
import { connectorInstances } from "./src/connector/service.ts";
import { computerAccess, memoryAccess } from "./src/device/access.ts";
import { ConfigFile } from "./src/ops/config.ts";

const cfg = JSON.parse(process.env.S3B_NODE_CFG);
const keepalive = setInterval(() => {}, 60_000);
const scope = await Effect.runPromise(Scope.make());
const access = cfg.stationDataDir ? computerAccess(new ConfigFile(cfg.stationDataDir)) : memoryAccess();

await Effect.runPromise(
  Scope.provide(scope)(
    connectorInstances(cfg.instancesDir, { ...process.env, HOME: cfg.home }, (nextCfg) =>
      Effect.gen(function* () {
        const connector = yield* Effect.acquireRelease(
          Effect.sync(() =>
            makeConnector(
              { ...nextCfg, env: { ...process.env, HOME: cfg.home } },
              undefined,
              nextCfg.deviceMode ? { access } : {},
            ),
          ),
          (c) => c.close(),
        );
        yield* Effect.forkScoped(connector.runRemote.pipe(Effect.ignore));
        return connector;
      }),
    ),
  ),
);

process.stdout.write(JSON.stringify({ ready: true }) + "\n");

const shutdown = async () => {
  clearInterval(keepalive);
  await Effect.runPromise(Scope.close(scope, Exit.void));
  process.exit(0);
};
process.on("SIGTERM", () => void shutdown());
process.on("SIGINT", () => void shutdown());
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
        self.close_frames: List[bytes] = []
        self._send_lock = threading.Lock()
        self._reader = threading.Thread(target=self._read_loop, daemon=True)
        self._reader.start()

    @property
    def bearer_token(self) -> str:
        auth = self.headers.get("authorization", "")
        if auth.lower().startswith("bearer "):
            return auth[7:].strip()
        return auth

    def _read_loop(self) -> None:
        try:
            while not self.closed.is_set():
                op, payload = ws_read_frame(self.sock)
                if op == 1:
                    self.inbox.put(("text", payload.decode("utf-8")))
                elif op == 2:
                    self.inbox.put(("binary", payload))
                elif op == 9:
                    self.send_pong(payload)
                elif op == 10:
                    self.inbox.put(("pong", payload))
                elif op == 8:
                    self.close_frames.append(payload)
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

    def send_pong(self, payload: bytes) -> None:
        with self._send_lock:
            ws_send_frame(self.sock, 10, payload)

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

    def recv_json(self, timeout: float = 8.0, skip_types: Tuple[str, ...] = ()) -> Dict[str, Any]:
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
                raise EOFError(f"connection ended while waiting for JSON: {kind} {payload!r}")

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
                    return ("closed", self.close_frames[-1] if self.close_frames else b"")
                continue
            if kind in ("close", "eof"):
                return (kind, payload)


class FakeSalixServer:
    def __init__(self) -> None:
        self.sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        self.sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        self.sock.bind(("127.0.0.1", 0))
        self.sock.listen(32)
        self.port = self.sock.getsockname()[1]
        self.url = f"http://127.0.0.1:{self.port}"
        self.attempts: List[Dict[str, Any]] = []
        self.accepted: "queue.Queue[FakeSalixConn]" = queue.Queue()
        self._conns: List[FakeSalixConn] = []
        self._stop = threading.Event()
        self._lock = threading.Lock()
        self._thread = threading.Thread(target=self._accept_loop, daemon=True)
        self._thread.start()

    @property
    def connection_count(self) -> int:
        with self._lock:
            return len(self.attempts)

    def _accept_loop(self) -> None:
        self.sock.settimeout(0.15)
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
            client.settimeout(5.0)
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
                self.attempts.append({"index": idx, "path": path, "headers": headers})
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


class LoopbackHttpConnectProxy:
    def __init__(self) -> None:
        self.sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        self.sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        self.sock.bind(("127.0.0.1", 0))
        self.sock.listen(16)
        self.port = self.sock.getsockname()[1]
        self.url = f"http://127.0.0.1:{self.port}"
        self.requests: List[Dict[str, Any]] = []
        self._stop = threading.Event()
        self._lock = threading.Lock()
        self._thread = threading.Thread(target=self._accept_loop, daemon=True)
        self._thread.start()

    def _accept_loop(self) -> None:
        self.sock.settimeout(0.15)
        while not self._stop.is_set():
            try:
                client, _ = self.sock.accept()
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
            raw = bytearray()
            while b"\r\n\r\n" not in raw:
                chunk = client.recv(4096)
                if not chunk:
                    return
                raw.extend(chunk)
            idx = raw.index(b"\r\n\r\n")
            head = bytes(raw[:idx]).decode("utf-8", errors="replace")
            leftover = bytes(raw[idx + 4 :])
            parts = head.split("\r\n")[0].split(" ")
            method = parts[0] if parts else ""
            authority = parts[1] if len(parts) >= 2 else ""
            with self._lock:
                self.requests.append({"method": method, "authority": authority})
            if method != "CONNECT":
                client.sendall(b"HTTP/1.1 405 Method Not Allowed\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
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
        try:
            self.sock.close()
        except OSError:
            pass


def write_atomic_json(path: Path, text: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.parent / f".{path.name}.{os.getpid()}.{time.monotonic_ns()}.tmp"
    tmp.write_bytes(text.encode("utf-8"))
    for attempt in range(20):
        try:
            os.replace(tmp, path)
            return
        except PermissionError:
            if attempt == 19:
                raise
            time.sleep(0.02)


def build_desktop_instance_json(
    workspace_id: str,
    server: str,
    token: str,
    root: str,
    index_root: str,
    *,
    name: str = "desktop-mac",
    alias: str = "desk",
    scope: str = "",
    device: bool = True,
    proxy: Optional[str] = None,
    env: Optional[Dict[str, str]] = None,
    bin_dir: str = "",
    system_info_interval: Optional[int] = None,
    workspace_archive_idle: Optional[int] = None,
    workspace_archive_restore_timeout: Optional[int] = None,
) -> str:
    """Matches `clients/pion/packages/comma_desktop/src/connector_runtime.pion:build_instance_config_json`."""
    conn: Dict[str, Any] = {
        "alias": alias,
        "connector_token": token,
        "name": name,
        "reconnect": True,
        "root": root,
        "scope": scope,
        "device": device,
        "device_state_root": str(Path(index_root).parent / f"state-{workspace_id}"),
        "workspace_id": workspace_id,
        "server": server,
    }
    if proxy:
        conn["proxy"] = proxy
    if system_info_interval is not None:
        conn["systemInfoInterval"] = system_info_interval
    if workspace_archive_idle is not None:
        conn["workspaceArchiveIdle"] = workspace_archive_idle
    if workspace_archive_restore_timeout is not None:
        conn["workspaceArchiveRestoreTimeout"] = workspace_archive_restore_timeout

    electron: Dict[str, Any] = {
        "local_file_index_root": index_root,
        "env": env or {},
    }
    if bin_dir:
        electron["bin_dir"] = bin_dir
    return json.dumps(
        {
            "comma": {"workspace_id": workspace_id},
            "connector": conn,
            "electron": electron,
        },
        separators=(",", ":"),
    )


def wait_status(path: Path, predicate: Callable[[Dict[str, Any]], bool], timeout: float = 10.0) -> Dict[str, Any]:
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
    raise AssertionError(f"status {path} did not satisfy predicate within {timeout}s; last={last}")


def http_get_healthz(port: int, timeout: float = 5.0) -> Tuple[int, str]:
    with socket.create_connection(("127.0.0.1", port), timeout=timeout) as s:
        s.settimeout(timeout)
        req = f"GET /healthz HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nConnection: close\r\n\r\n".encode("ascii")
        s.sendall(req)
        chunks = bytearray()
        while True:
            part = s.recv(4096)
            if not part:
                break
            chunks.extend(part)
    text = chunks.decode("utf-8", errors="replace")
    head, _, body = text.partition("\r\n\r\n")
    first = head.split("\r\n")[0]
    parts = first.split(" ")
    code = int(parts[1]) if len(parts) >= 2 and parts[1].isdigit() else 0
    return code, body


def check_pid_gone(pid: int, proc: subprocess.Popen) -> bool:
    if proc.poll() is not None:
        return True
    if IS_WINDOWS:
        return False
    try:
        os.kill(pid, 0)
        return False
    except ProcessLookupError:
        return True
    except PermissionError:
        return False


class PionRunHarness:
    """Starts real `comma-station-pion run` with real launcher control transport on POSIX and Windows."""

    _pipe_seq = 0

    def __init__(self, host_bin: str, data_dir: Path, app_dir: Path, rescan_ms: int = 80) -> None:
        self.host_bin = host_bin
        self.data_dir = data_dir
        self.app_dir = app_dir
        self.rescan_ms = rescan_ms
        self.data_dir.mkdir(parents=True, exist_ok=True)
        self.app_dir.mkdir(parents=True, exist_ok=True)
        self.proc: Optional[subprocess.Popen] = None
        self.admin_port: int = 0
        self.mcp_port: int = 0
        self.ready_lines: List[Dict[str, Any]] = []
        self._ctrl_sock: Optional[socket.socket] = None
        self._mcp_sock: Optional[socket.socket] = None
        self._admin_sock: Optional[socket.socket] = None
        self._win_pipe_handle: Any = None
        self._buf = bytearray()

    def start(self) -> None:
        env = os.environ.copy()
        env["COMMA_STATION_INSTANCE_RESCAN_MS"] = str(self.rescan_ms)
        env["COMMA_STATION_CONNECTOR_MIN_BACKOFF_MS"] = "80"
        env["COMMA_STATION_CONNECTOR_MAX_BACKOFF_MS"] = "250"
        if IS_WINDOWS:
            self._start_windows(env)
        else:
            self._start_posix(env)

        # Expect exact 3 launcher protocol lines: ready, serving admin, serving mcp.
        for _ in range(3):
            msg = self._recv_ctrl_json(timeout=8.0)
            self.ready_lines.append(msg)
            if msg.get("serving") == "admin":
                self.admin_port = int(msg["port"])
            elif msg.get("serving") == "mcp":
                self.mcp_port = int(msg["port"])
        if self.admin_port <= 0:
            raise AssertionError(f"host_main run did not report admin port: {self.ready_lines}")

    def _start_posix(self, env: Dict[str, str]) -> None:
        mcp = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        mcp.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        mcp.bind(("127.0.0.1", 0))
        mcp.listen(16)
        admin = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        admin.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        admin.bind(("127.0.0.1", 0))
        admin.listen(16)
        ctrl_parent, ctrl_child = socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM)

        self._mcp_sock = mcp
        self._admin_sock = admin
        self._ctrl_sock = ctrl_parent

        import fcntl

        # Dup onto high CLOEXEC fds (>= 20) so preexec_fn can dup2 cleanly to exact 3, 4, 5
        # without clobbering Python's own fds; PEP 446 keeps all other Python fds CLOEXEC.
        fd_mcp = fcntl.fcntl(mcp.fileno(), fcntl.F_DUPFD_CLOEXEC, 20)
        fd_admin = fcntl.fcntl(admin.fileno(), fcntl.F_DUPFD_CLOEXEC, 21)
        fd_ctrl = fcntl.fcntl(ctrl_child.fileno(), fcntl.F_DUPFD_CLOEXEC, 22)
        ctrl_child.close()

        def _setup_fds() -> None:
            os.dup2(fd_mcp, 3)
            os.dup2(fd_admin, 4)
            os.dup2(fd_ctrl, 5)

        cmd = [
            self.host_bin,
            "run",
            "--app",
            str(self.app_dir),
            "--data",
            str(self.data_dir),
            "--launcher-fds",
            "3,4,5",
            "--instance-rescan-ms",
            str(self.rescan_ms),
        ]
        try:
            self.proc = subprocess.Popen(
                cmd,
                env=env,
                stdin=subprocess.DEVNULL,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
                close_fds=False,
                preexec_fn=_setup_fds,
            )
        finally:
            for fd in (fd_mcp, fd_admin, fd_ctrl):
                try:
                    os.close(fd)
                except OSError:
                    pass

    def _init_win_k32(self) -> Any:
        import ctypes
        from ctypes import wintypes

        k32 = ctypes.windll.kernel32  # type: ignore[attr-defined]
        k32.CreateNamedPipeW.argtypes = [
            wintypes.LPCWSTR,
            wintypes.DWORD,
            wintypes.DWORD,
            wintypes.DWORD,
            wintypes.DWORD,
            wintypes.DWORD,
            wintypes.DWORD,
            wintypes.LPVOID,
        ]
        k32.CreateNamedPipeW.restype = wintypes.HANDLE
        k32.ConnectNamedPipe.argtypes = [wintypes.HANDLE, wintypes.LPVOID]
        k32.ConnectNamedPipe.restype = wintypes.BOOL
        k32.PeekNamedPipe.argtypes = [
            wintypes.HANDLE,
            wintypes.LPVOID,
            wintypes.DWORD,
            ctypes.POINTER(wintypes.DWORD),
            ctypes.POINTER(wintypes.DWORD),
            ctypes.POINTER(wintypes.DWORD),
        ]
        k32.PeekNamedPipe.restype = wintypes.BOOL
        k32.ReadFile.argtypes = [
            wintypes.HANDLE,
            wintypes.LPVOID,
            wintypes.DWORD,
            ctypes.POINTER(wintypes.DWORD),
            wintypes.LPVOID,
        ]
        k32.ReadFile.restype = wintypes.BOOL
        k32.WriteFile.argtypes = [
            wintypes.HANDLE,
            wintypes.LPCVOID,
            wintypes.DWORD,
            ctypes.POINTER(wintypes.DWORD),
            wintypes.LPVOID,
        ]
        k32.WriteFile.restype = wintypes.BOOL
        k32.CloseHandle.argtypes = [wintypes.HANDLE]
        k32.CloseHandle.restype = wintypes.BOOL
        return k32

    def _start_windows(self, env: Dict[str, str]) -> None:
        import ctypes
        from ctypes import wintypes

        k32 = self._init_win_k32()
        PionRunHarness._pipe_seq += 1
        pipe_name = f"\\\\.\\pipe\\comma-station-launcher-s3b-{os.getpid()}-{PionRunHarness._pipe_seq}"
        PIPE_ACCESS_DUPLEX = 0x00000003
        PIPE_TYPE_BYTE = 0x00000000
        PIPE_NOWAIT = 0x00000001
        INVALID_HANDLE_VALUE = wintypes.HANDLE(-1).value
        h = k32.CreateNamedPipeW(
            pipe_name,
            PIPE_ACCESS_DUPLEX,
            PIPE_TYPE_BYTE | PIPE_NOWAIT,
            1,
            65536,
            65536,
            5000,
            None,
        )
        if h == INVALID_HANDLE_VALUE or not h:
            raise OSError(f"CreateNamedPipeW failed for {pipe_name}: {ctypes.GetLastError()}")
        self._win_pipe_handle = h

        cmd = [
            self.host_bin,
            "run",
            "--app",
            str(self.app_dir),
            "--data",
            str(self.data_dir),
            "--launcher-pipe",
            pipe_name,
            "--launcher-ports",
            "0,0",
            "--instance-rescan-ms",
            str(self.rescan_ms),
        ]
        self.proc = subprocess.Popen(
            cmd,
            env=env,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            creationflags=subprocess.CREATE_NEW_PROCESS_GROUP,
        )
        deadline = time.monotonic() + 10.0
        ERROR_PIPE_CONNECTED = 535
        ERROR_PIPE_LISTENING = 536
        while True:
            if k32.ConnectNamedPipe(h, None):
                break
            err = ctypes.GetLastError()
            if err == ERROR_PIPE_CONNECTED:
                break
            if err == ERROR_PIPE_LISTENING:
                if self.proc.poll() is not None:
                    out_s, err_s = self.proc.communicate(timeout=2.0)
                    raise RuntimeError(
                        f"host_main exited before connecting to pipe (rc={self.proc.returncode}): stdout={out_s!r} stderr={err_s!r}"
                    )
                if time.monotonic() >= deadline:
                    raise TimeoutError(f"timed out waiting for host_main to connect to {pipe_name}")
                time.sleep(0.01)
                continue
            raise OSError(f"ConnectNamedPipe failed: {err}")

    def _recv_ctrl_line(self, timeout: float = 8.0) -> str:
        deadline = time.monotonic() + timeout
        while True:
            nl = self._buf.find(b"\n")
            if nl >= 0:
                line = bytes(self._buf[:nl]).decode("utf-8")
                del self._buf[: nl + 1]
                return line
            rem = deadline - time.monotonic()
            if rem <= 0:
                raise TimeoutError("timed out reading launcher control line")
            if IS_WINDOWS:
                import ctypes
                from ctypes import wintypes

                k32 = self._init_win_k32()
                avail = wintypes.DWORD(0)
                if not k32.PeekNamedPipe(self._win_pipe_handle, None, 0, None, ctypes.byref(avail), None):
                    raise EOFError("control named pipe closed")
                if avail.value == 0:
                    time.sleep(0.01)
                    continue
                buf = ctypes.create_string_buffer(min(4096, avail.value))
                read_n = wintypes.DWORD(0)
                if not k32.ReadFile(self._win_pipe_handle, buf, len(buf), ctypes.byref(read_n), None) or read_n.value == 0:
                    raise EOFError("control named pipe EOF")
                self._buf.extend(buf.raw[: read_n.value])
            else:
                assert self._ctrl_sock is not None
                self._ctrl_sock.settimeout(rem)
                chunk = self._ctrl_sock.recv(4096)
                if not chunk:
                    raise EOFError("control socket closed")
                self._buf.extend(chunk)

    def _recv_ctrl_json(self, timeout: float = 8.0) -> Dict[str, Any]:
        return json.loads(self._recv_ctrl_line(timeout=timeout))

    def send_op(self, op: str) -> None:
        raw = (json.dumps({"op": op}, separators=(",", ":")) + "\n").encode("utf-8")
        if IS_WINDOWS:
            import ctypes
            from ctypes import wintypes

            k32 = self._init_win_k32()
            written = wintypes.DWORD(0)
            if not k32.WriteFile(self._win_pipe_handle, raw, len(raw), ctypes.byref(written), None):
                raise OSError(f"WriteFile to control pipe failed: {ctypes.GetLastError()}")
        else:
            assert self._ctrl_sock is not None
            self._ctrl_sock.sendall(raw)

    def send_drain(self, timeout: float = 5.0) -> Dict[str, Any]:
        self.send_op("drain")
        return self._recv_ctrl_json(timeout=timeout)

    def stop_with_op(self, op: str = "stop", timeout: float = 6.0) -> int:
        if self.proc is None:
            return 0
        if self.proc.poll() is None:
            try:
                self.send_op(op)
            except Exception:
                pass
        try:
            rc = self.proc.wait(timeout=timeout)
        except subprocess.TimeoutExpired:
            self.proc.kill()
            rc = self.proc.wait(timeout=2.0)
        self.close()
        return rc

    def close(self) -> None:
        if self.proc is not None and self.proc.poll() is None:
            try:
                self.send_op("stop")
                self.proc.wait(timeout=3.0)
            except Exception:
                self.proc.kill()
                try:
                    self.proc.wait(timeout=2.0)
                except Exception:
                    pass
        for s in (self._ctrl_sock, self._mcp_sock, self._admin_sock):
            if s is not None:
                try:
                    s.close()
                except OSError:
                    pass
        self._ctrl_sock = None
        self._mcp_sock = None
        self._admin_sock = None
        if IS_WINDOWS and self._win_pipe_handle:
            k32 = self._init_win_k32()
            k32.CloseHandle(self._win_pipe_handle)
            self._win_pipe_handle = None


class NodeInstancesHarness:
    """Starts real Node `connectorInstances` + `makeConnector` for Node ↔ Pion parity."""

    def __init__(
        self,
        node_bin: str,
        repo_root: Path,
        instances_dir: Path,
        home_dir: Path,
        mesh_native: str,
        station_data_dir: Optional[Path] = None,
    ) -> None:
        self.node_bin = node_bin
        self.repo_root = repo_root
        self.instances_dir = instances_dir
        self.home_dir = home_dir
        self.mesh_native = mesh_native
        self.station_data_dir = station_data_dir
        self.proc: Optional[subprocess.Popen] = None

    def start(self) -> None:
        env = os.environ.copy()
        if self.mesh_native:
            env["COMMA_STATION_MESH_NATIVE"] = self.mesh_native
        payload: Dict[str, Any] = {"instancesDir": str(self.instances_dir), "home": str(self.home_dir)}
        if self.station_data_dir is not None:
            payload["stationDataDir"] = str(self.station_data_dir)
        env["S3B_NODE_CFG"] = json.dumps(payload)
        station_dir = self.repo_root / "systems" / "station"
        self.proc = subprocess.Popen(
            [self.node_bin, "--input-type=module", "-e", NODE_INSTANCES_BOOTSTRAP],
            cwd=str(station_dir),
            env=env,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        assert self.proc.stdout is not None
        line = self.proc.stdout.readline()
        if not line:
            err = self.proc.stderr.read() if self.proc.stderr else ""
            raise RuntimeError(f"Node connectorInstances failed to boot: {err}")
        ready = json.loads(line)
        if not ready.get("ready"):
            raise RuntimeError(f"unexpected Node ready payload: {ready}")

    def stop(self, timeout: float = 6.0) -> int:
        if self.proc is None:
            return 0
        if self.proc.poll() is None:
            if IS_WINDOWS:
                self.proc.terminate()
            else:
                self.proc.send_signal(signal.SIGTERM)
        try:
            return self.proc.wait(timeout=timeout)
        except subprocess.TimeoutExpired:
            self.proc.kill()
            return self.proc.wait(timeout=2.0)


def handshake_and_stat(
    conn: FakeSalixConn,
    run_id: str,
    stat_path: str,
    *,
    credential_renewal: bool = True,
) -> Tuple[Dict[str, Any], Dict[str, Any]]:
    meta = conn.recv_json(timeout=8.0)
    if meta.get("type") != "metadata":
        raise AssertionError(f"expected initial metadata frame, got: {meta}")
    conn.send_json(
        {
            "type": "connected",
            "connector_run_id": run_id,
            "device_id": f"dev-{run_id}",
            "connector_id": f"conn-{run_id}",
            "binary_streams": True,
            "credential_renewal": credential_renewal,
        }
    )
    conn.send_json({"type": "request", "id": f"stat-{run_id}", "method": "stat", "params": {"path": stat_path}})
    rep = conn.recv_json(timeout=8.0, skip_types=("metadata", "heartbeat"))
    return meta, rep


def resolve_mesh_native(node_bin: str, repo_root: Path) -> str:
    existing = os.environ.get("COMMA_STATION_MESH_NATIVE", "").strip()
    if existing and Path(existing).exists():
        return existing
    station_dir = repo_root / "systems" / "station"
    out = subprocess.check_output([node_bin, "scripts/native.ts", "file", "mesh"], cwd=str(station_dir), text=True).strip()
    return out.splitlines()[-1].strip()


# --- Individual scenario runners (each captures full evidence & runs for Pion and optionally Node) ---


def run_s3b_01(host_bin: str, node_bin: str, repo_root: Path, run_node: bool, mesh_native: str) -> Dict[str, Any]:
    out: Dict[str, Any] = {}
    engines = [("pion", True)] + ([("node", False)] if run_node else [])
    for eng, is_pion in engines:
        tmp = Path(tempfile.mkdtemp(prefix=f"s3b-01-{eng}-"))
        srv = FakeSalixServer()
        pion: Optional[PionRunHarness] = None
        node_h: Optional[NodeInstancesHarness] = None
        try:
            data = tmp / "data"
            app = tmp / "app"
            ws_root = tmp / "ws_root"
            idx_root = tmp / "index"
            ws_root.mkdir(parents=True, exist_ok=True)
            idx_root.mkdir(parents=True, exist_ok=True)
            (ws_root / "hello.txt").write_bytes(b"hello-s3b!\n")

            inst_dir = data / "connector" / "instances"
            if is_pion:
                pion = PionRunHarness(host_bin, data, app, rescan_ms=60)
                pion.start()
                assert inst_dir.is_dir(), f"host_main run did not auto-create {inst_dir}"
                hz_code, hz_body = http_get_healthz(pion.admin_port)
                assert hz_code == 200, f"/healthz failed: {hz_code} {hz_body}"
            else:
                node_h = NodeInstancesHarness(node_bin, repo_root, inst_dir, tmp / "home", mesh_native)
                node_h.start()

            # Decoys that MUST be ignored (directory named *.json, .tmp file, status sidecar).
            (inst_dir / "dir_decoy.json").mkdir(exist_ok=True)
            (inst_dir / "ws_single.json.tmp").write_bytes(b'{"connector":{"server":"http://127.0.0.1:9","connector_token":"x"}}')

            # Stale status from a hypothetical earlier generation MUST be replaced (not reused).
            st_path = inst_dir / "ws_single.json.status.json"
            write_atomic_json(
                st_path,
                json.dumps({"state": "connected", "connector_run_id": "stale-gen-0", "scope": "local_file_read", "updated_at": 1}),
            )

            cfg_json = build_desktop_instance_json("ws-single", srv.url, "tok-s3b-01", str(ws_root), str(idx_root))
            write_atomic_json(inst_dir / "ws_single.json", cfg_json)

            conn = srv.wait_conn(timeout=10.0)
            assert conn.bearer_token == "tok-s3b-01", f"unexpected token: {conn.bearer_token}"
            meta, rep = handshake_and_stat(conn, "run-s3b-01", "hello.txt")
            assert rep.get("type") == "response", f"stat failed: {rep}"
            assert rep["result"]["kind"] == "file" and rep["result"]["size"] == 11, rep

            st = wait_status(
                st_path,
                lambda s: s.get("state") == "connected" and s.get("connector_run_id") == "run-s3b-01" and s.get("scope") == "",
                timeout=8.0,
            )
            assert st.get("connector_run_id") != "stale-gen-0", st
            assert int(st.get("last_metadata_sent_at", 0)) > 0, st
            assert srv.connection_count == 1, f"decoys should not dial; count={srv.connection_count}"

            entry: Dict[str, Any] = {
                "connection_count": srv.connection_count,
                "metadata_scope": meta.get("capabilities", {}).get("scope"),
                "stat_reply": rep,
                "status": st,
            }
            if pion is not None:
                hz2_code, _ = http_get_healthz(pion.admin_port)
                assert hz2_code == 200
                entry["healthz_code"] = hz2_code
                entry["exit_code"] = pion.stop_with_op("stop")
                assert entry["exit_code"] == 0
            if node_h is not None:
                entry["exit_code"] = node_h.stop()
                assert entry["exit_code"] == 0
            out[eng] = entry
        finally:
            if pion is not None:
                pion.close()
            if node_h is not None:
                node_h.stop()
            srv.close()
            shutil.rmtree(tmp, ignore_errors=True)

    if run_node:
        assert out["pion"]["stat_reply"]["result"]["kind"] == out["node"]["stat_reply"]["result"]["kind"]
        assert out["pion"]["stat_reply"]["result"]["size"] == out["node"]["stat_reply"]["result"]["size"]
        assert out["pion"]["status"]["state"] == out["node"]["status"]["state"] == "connected"
        assert out["pion"]["status"]["scope"] == out["node"]["status"]["scope"] == ""
    return out


def run_s3b_02(host_bin: str, node_bin: str, repo_root: Path, run_node: bool, mesh_native: str) -> Dict[str, Any]:
    out: Dict[str, Any] = {}
    engines = [("pion", True)] + ([("node", False)] if run_node else [])
    workspaces = [
        ("ws_alpha", "tok-alpha", "alpha.txt", b"aaaaa"),
        ("ws_beta", "tok-beta", "beta.txt", b"bbbbbbbbbb"),
        ("ws_gamma", "tok-gamma", "gamma.txt", b"ccccccccccccccc"),
    ]
    for eng, is_pion in engines:
        tmp = Path(tempfile.mkdtemp(prefix=f"s3b-02-{eng}-"))
        srv = FakeSalixServer()
        pion: Optional[PionRunHarness] = None
        node_h: Optional[NodeInstancesHarness] = None
        try:
            data = tmp / "data"
            inst_dir = data / "connector" / "instances"
            idx_root = tmp / "index"
            idx_root.mkdir(parents=True, exist_ok=True)
            if is_pion:
                pion = PionRunHarness(host_bin, data, tmp / "app", rescan_ms=60)
                pion.start()
            else:
                node_h = NodeInstancesHarness(node_bin, repo_root, inst_dir, tmp / "home", mesh_native)
                node_h.start()

            for ws_id, tok, fname, body in workspaces:
                wroot = tmp / ws_id
                wroot.mkdir(parents=True, exist_ok=True)
                (wroot / fname).write_bytes(body)
                write_atomic_json(
                    inst_dir / f"{ws_id}.json",
                    build_desktop_instance_json(ws_id, srv.url, tok, str(wroot), str(idx_root), name=f"box-{ws_id}"),
                )

            conns_by_token: Dict[str, FakeSalixConn] = {}
            for _ in range(3):
                c = srv.wait_conn(timeout=10.0)
                conns_by_token[c.bearer_token] = c

            assert sorted(conns_by_token.keys()) == sorted(tok for _, tok, _, _ in workspaces), list(conns_by_token.keys())

            results: Dict[str, Any] = {}
            for ws_id, tok, fname, body in workspaces:
                c = conns_by_token[tok]
                run_id = f"run-{ws_id}"
                _, rep = handshake_and_stat(c, run_id, fname)
                assert rep.get("type") == "response" and rep["result"]["size"] == len(body), rep
                st = wait_status(
                    inst_dir / f"{ws_id}.json.status.json",
                    lambda s, rid=run_id: s.get("state") == "connected" and s.get("connector_run_id") == rid,
                    timeout=8.0,
                )
                results[ws_id] = {"stat_reply": rep, "status": st}

            rc = pion.stop_with_op("stop") if pion is not None else node_h.stop()  # type: ignore[union-attr]
            assert rc == 0
            out[eng] = {"connection_count": srv.connection_count, "workspaces": results, "exit_code": rc}
        finally:
            if pion is not None:
                pion.close()
            if node_h is not None:
                node_h.stop()
            srv.close()
            shutil.rmtree(tmp, ignore_errors=True)

    if run_node:
        for ws_id, _, _, body in workspaces:
            assert out["pion"]["workspaces"][ws_id]["stat_reply"]["result"]["size"] == len(body)
            assert out["node"]["workspaces"][ws_id]["stat_reply"]["result"]["size"] == len(body)
    return out


def run_s3b_03(host_bin: str, node_bin: str, repo_root: Path, run_node: bool, mesh_native: str) -> Dict[str, Any]:
    out: Dict[str, Any] = {}
    engines = [("pion", True)] + ([("node", False)] if run_node else [])
    for eng, is_pion in engines:
        tmp = Path(tempfile.mkdtemp(prefix=f"s3b-03-{eng}-"))
        srv = FakeSalixServer()
        pion: Optional[PionRunHarness] = None
        node_h: Optional[NodeInstancesHarness] = None
        try:
            data = tmp / "data"
            inst_dir = data / "connector" / "instances"
            idx_root = tmp / "index"
            ws_root = tmp / "ws_root"
            ws_root.mkdir(parents=True, exist_ok=True)
            idx_root.mkdir(parents=True, exist_ok=True)
            (ws_root / "alive.txt").write_bytes(b"still-up")

            if is_pion:
                pion = PionRunHarness(host_bin, data, tmp / "app", rescan_ms=60)
                pion.start()
            else:
                node_h = NodeInstancesHarness(node_bin, repo_root, inst_dir, tmp / "home", mesh_native)
                node_h.start()

            for ws_id, tok in (("ws_keep", "tok-keep"), ("ws_corrupt", "tok-corrupt"), ("ws_delete", "tok-delete")):
                write_atomic_json(
                    inst_dir / f"{ws_id}.json",
                    build_desktop_instance_json(ws_id, srv.url, tok, str(ws_root), str(idx_root)),
                )

            # Also write a permanently invalid (missing token) config file: must never connect.
            write_atomic_json(inst_dir / "ws_notoken.json", json.dumps({"connector": {"server": srv.url}}))

            conns: Dict[str, FakeSalixConn] = {}
            for _ in range(3):
                c = srv.wait_conn(timeout=10.0)
                conns[c.bearer_token] = c
                handshake_and_stat(c, f"run-{c.bearer_token}", "alive.txt")

            wait_status(inst_dir / "ws_keep.json.status.json", lambda s: s.get("state") == "connected", timeout=8.0)

            # Corrupt ws_corrupt.json AND delete ws_delete.json.
            write_atomic_json(inst_dir / "ws_corrupt.json", "{not-valid-json")
            (inst_dir / "ws_delete.json").unlink()

            corrupt_end = conns["tok-corrupt"].wait_closed(timeout=8.0)
            delete_end = conns["tok-delete"].wait_closed(timeout=8.0)

            # ws_keep MUST remain connected on its original socket and answer fresh stat.
            assert not conns["tok-keep"].closed.is_set(), "ws_keep disconnected when sibling failed/deleted"
            conns["tok-keep"].send_json({"type": "request", "id": "stat-keep-after", "method": "stat", "params": {"path": "alive.txt"}})
            keep_rep = conns["tok-keep"].recv_json(timeout=8.0, skip_types=("metadata", "heartbeat"))
            assert keep_rep.get("type") == "response" and keep_rep["result"]["size"] == 8, keep_rep
            assert srv.connection_count == 3, f"expected exact 3 total connections, got {srv.connection_count}"

            entry: Dict[str, Any] = {
                "corrupt_closed_event": corrupt_end[0],
                "delete_closed_event": delete_end[0],
                "keep_stat_after": keep_rep,
                "connection_count": srv.connection_count,
            }
            if pion is not None:
                corrupt_st = wait_status(inst_dir / "ws_corrupt.json.status.json", lambda s: s.get("state") != "connected", timeout=8.0)
                entry["corrupt_status_after"] = corrupt_st
                hz_code, _ = http_get_healthz(pion.admin_port)
                assert hz_code == 200
                entry["healthz_code"] = hz_code
                entry["exit_code"] = pion.stop_with_op("stop")
                assert entry["exit_code"] == 0
            if node_h is not None:
                entry["exit_code"] = node_h.stop()
                assert entry["exit_code"] == 0
            out[eng] = entry
        finally:
            if pion is not None:
                pion.close()
            if node_h is not None:
                node_h.stop()
            srv.close()
            shutil.rmtree(tmp, ignore_errors=True)
    return out


def run_s3b_04(host_bin: str, node_bin: str, repo_root: Path, run_node: bool, mesh_native: str) -> Dict[str, Any]:
    out: Dict[str, Any] = {}
    engines = [("pion", True)] + ([("node", False)] if run_node else [])
    for eng, is_pion in engines:
        tmp = Path(tempfile.mkdtemp(prefix=f"s3b-04-{eng}-"))
        srv = FakeSalixServer()
        proxy = LoopbackHttpConnectProxy()
        pion: Optional[PionRunHarness] = None
        node_h: Optional[NodeInstancesHarness] = None
        try:
            data = tmp / "data"
            inst_dir = data / "connector" / "instances"
            idx_root = tmp / "index"
            ws_root = tmp / "ws_root"
            ws_root.mkdir(parents=True, exist_ok=True)
            idx_root.mkdir(parents=True, exist_ok=True)
            (ws_root / "hot.txt").write_bytes(b"hot-reload")

            if is_pion:
                pion = PionRunHarness(host_bin, data, tmp / "app", rescan_ms=60)
                pion.start()
            else:
                node_h = NodeInstancesHarness(node_bin, repo_root, inst_dir, tmp / "home", mesh_native)
                node_h.start()

            cfg_path = inst_dir / "ws_hot.json"
            st_path = inst_dir / "ws_hot.json.status.json"

            # Initial connect (full scope, tok-v1, direct).
            write_atomic_json(
                cfg_path,
                build_desktop_instance_json(
                    "ws-hot",
                    srv.url,
                    "tok-v1",
                    str(ws_root),
                    str(idx_root),
                    scope="",
                    device=True,
                    env={"K": "1"},
                    bin_dir=str(tmp / "bin1"),
                    system_info_interval=300,
                    workspace_archive_idle=86400,
                    workspace_archive_restore_timeout=600,
                ),
            )
            c1 = srv.wait_conn(timeout=10.0)
            assert c1.bearer_token == "tok-v1"
            _, rep_init = handshake_and_stat(c1, "run-hot-1", "hot.txt", credential_renewal=True)
            assert rep_init.get("type") == "response" and rep_init["result"]["size"] == 10, rep_init
            wait_status(st_path, lambda s: s.get("state") == "connected" and s.get("scope") == "", timeout=8.0)

            # 4a: Ignored fields only (`env`, `bin_dir`, `systemInfoInterval`, `workspaceArchiveIdle`, `workspaceArchiveRestoreTimeout`).
            write_atomic_json(
                cfg_path,
                build_desktop_instance_json(
                    "ws-hot",
                    srv.url,
                    "tok-v1",
                    str(ws_root),
                    str(idx_root),
                    scope="",
                    device=True,
                    env={"K": "2", "EXTRA": "yes"},
                    bin_dir=str(tmp / "bin2"),
                    system_info_interval=999,
                    workspace_archive_idle=12345,
                    workspace_archive_restore_timeout=99,
                ),
            )
            time.sleep(0.35)
            assert srv.connection_count == 1 and not c1.closed.is_set(), f"ignored fields caused reconnect: count={srv.connection_count}"

            # 4b: Proxy-only change -> MUST NOT disconnect current connection; proxy saved for next dial.
            write_atomic_json(
                cfg_path,
                build_desktop_instance_json(
                    "ws-hot",
                    srv.url,
                    "tok-v1",
                    str(ws_root),
                    str(idx_root),
                    scope="",
                    device=True,
                    proxy=proxy.url,
                ),
            )
            time.sleep(0.35)
            assert srv.connection_count == 1 and not c1.closed.is_set(), f"proxy-only change caused reconnect: count={srv.connection_count}"
            assert len(proxy.requests) == 0, f"proxy should not be dialed while live conn stays up: {proxy.requests}"

            # 4c: Token-only change -> in-place `connector_credential_renew` over live WS, zero reconnect.
            write_atomic_json(
                cfg_path,
                build_desktop_instance_json(
                    "ws-hot",
                    srv.url,
                    "tok-v2",
                    str(ws_root),
                    str(idx_root),
                    scope="",
                    device=True,
                    proxy=proxy.url,
                ),
            )
            renew_req = c1.recv_json(timeout=8.0, skip_types=("heartbeat", "metadata"))
            assert renew_req.get("type") == "request" and renew_req.get("method") == "connector_credential_renew", renew_req
            assert renew_req.get("params", {}).get("token") == "tok-v2", renew_req
            c1.send_json({"id": renew_req["id"], "type": "response", "result": {"ok": True}})
            time.sleep(0.25)
            assert srv.connection_count == 1 and not c1.closed.is_set(), f"in-place token renewal reconnected: count={srv.connection_count}"

            # 4d: Scope-only change (`""` -> `"local_file_read"` -> `""`) -> live metadata + status ack, zero reconnect.
            write_atomic_json(
                cfg_path,
                build_desktop_instance_json(
                    "ws-hot",
                    srv.url,
                    "tok-v2",
                    str(ws_root),
                    str(idx_root),
                    scope="local_file_read",
                    device=True,
                    proxy=proxy.url,
                ),
            )
            deadline_m1 = time.monotonic() + 8.0
            meta_read: Dict[str, Any] = {}
            while True:
                rem = deadline_m1 - time.monotonic()
                if rem <= 0:
                    raise AssertionError(f"timed out waiting for scope=local_file_read metadata; last={meta_read}")
                m = c1.recv_json(timeout=rem, skip_types=("heartbeat",))
                if m.get("type") == "metadata" and m.get("capabilities", {}).get("scope") == "local_file_read":
                    meta_read = m
                    break
            assert meta_read.get("type") == "metadata", meta_read
            assert meta_read.get("capabilities", {}).get("scope") == "local_file_read", meta_read
            st_read = wait_status(
                st_path,
                lambda s: s.get("state") == "connected" and s.get("scope") == "local_file_read",
                timeout=8.0,
            )
            assert srv.connection_count == 1 and not c1.closed.is_set(), f"scope->read caused reconnect: count={srv.connection_count}"

            write_atomic_json(
                cfg_path,
                build_desktop_instance_json(
                    "ws-hot",
                    srv.url,
                    "tok-v2",
                    str(ws_root),
                    str(idx_root),
                    scope="",
                    device=True,
                    proxy=proxy.url,
                ),
            )
            deadline_m2 = time.monotonic() + 8.0
            meta_full: Dict[str, Any] = {}
            while True:
                rem = deadline_m2 - time.monotonic()
                if rem <= 0:
                    raise AssertionError(f"timed out waiting for scope='' metadata; last={meta_full}")
                m = c1.recv_json(timeout=rem, skip_types=("heartbeat",))
                if m.get("type") == "metadata" and m.get("capabilities", {}).get("scope") == "":
                    meta_full = m
                    break
            assert meta_full.get("type") == "metadata", meta_full
            assert meta_full.get("capabilities", {}).get("scope") == "", meta_full
            st_full = wait_status(
                st_path,
                lambda s: s.get("state") == "connected" and s.get("scope") == "",
                timeout=8.0,
            )
            assert srv.connection_count == 1 and not c1.closed.is_set(), f"scope->full caused reconnect: count={srv.connection_count}"

            # 4e: Token-only change where server refuses `connector_credential_renew` -> MUST fall back to redial
            #     with `tok-v3` AND use the in-place updated `proxy` from 4b on the new dial!
            write_atomic_json(
                cfg_path,
                build_desktop_instance_json(
                    "ws-hot",
                    srv.url,
                    "tok-v3",
                    str(ws_root),
                    str(idx_root),
                    scope="",
                    device=True,
                    proxy=proxy.url,
                ),
            )
            renew_req2 = c1.recv_json(timeout=8.0, skip_types=("heartbeat", "metadata"))
            assert renew_req2.get("method") == "connector_credential_renew" and renew_req2["params"]["token"] == "tok-v3", renew_req2
            c1.send_json({"id": renew_req2["id"], "type": "error", "error": "renewal_refused"})

            c2 = srv.wait_conn(timeout=10.0)
            assert c2.bearer_token == "tok-v3", f"expected tok-v3 on fallback redial, got {c2.bearer_token}"
            assert len(proxy.requests) >= 1, f"fallback redial did not use in-place updated proxy: {proxy.requests}"
            _, rep_after = handshake_and_stat(c2, "run-hot-2", "hot.txt", credential_renewal=True)
            assert rep_after.get("type") == "response" and rep_after["result"]["size"] == 10, rep_after

            rc = pion.stop_with_op("stop") if pion is not None else node_h.stop()  # type: ignore[union-attr]
            assert rc == 0
            out[eng] = {
                "conn_count_before_fallback": 1,
                "conn_count_after_fallback": srv.connection_count,
                "renew_req": renew_req,
                "meta_read_scope": meta_read.get("capabilities", {}).get("scope"),
                "meta_full_scope": meta_full.get("capabilities", {}).get("scope"),
                "status_read": st_read,
                "status_full": st_full,
                "proxy_connects_on_fallback": len(proxy.requests),
                "fallback_token": c2.bearer_token,
                "stat_after_fallback": rep_after,
                "exit_code": rc,
            }
        finally:
            if pion is not None:
                pion.close()
            if node_h is not None:
                node_h.stop()
            proxy.close()
            srv.close()
            shutil.rmtree(tmp, ignore_errors=True)

    if run_node:
        assert out["pion"]["conn_count_before_fallback"] == out["node"]["conn_count_before_fallback"] == 1
        assert out["pion"]["meta_read_scope"] == out["node"]["meta_read_scope"] == "local_file_read"
        assert out["pion"]["meta_full_scope"] == out["node"]["meta_full_scope"] == ""
        assert out["pion"]["fallback_token"] == out["node"]["fallback_token"] == "tok-v3"
        assert out["pion"]["proxy_connects_on_fallback"] >= 1 and out["node"]["proxy_connects_on_fallback"] >= 1
    return out


def run_s3b_05(host_bin: str, node_bin: str, repo_root: Path, run_node: bool, mesh_native: str) -> Dict[str, Any]:
    out: Dict[str, Any] = {}
    engines = [("pion", True)] + ([("node", False)] if run_node else [])
    for eng, is_pion in engines:
        tmp = Path(tempfile.mkdtemp(prefix=f"s3b-05-{eng}-"))
        srv_a = FakeSalixServer()
        srv_b = FakeSalixServer()
        pion: Optional[PionRunHarness] = None
        node_h: Optional[NodeInstancesHarness] = None
        try:
            data = tmp / "data"
            inst_dir = data / "connector" / "instances"
            idx_root = tmp / "index"
            ws_root = tmp / "ws_root"
            ws_root.mkdir(parents=True, exist_ok=True)
            idx_root.mkdir(parents=True, exist_ok=True)
            (ws_root / "restart.txt").write_bytes(b"restarted")

            if is_pion:
                pion = PionRunHarness(host_bin, data, tmp / "app", rescan_ms=60)
                pion.start()
            else:
                node_h = NodeInstancesHarness(node_bin, repo_root, inst_dir, tmp / "home", mesh_native)
                node_h.start()

            cfg_path = inst_dir / "ws_restart.json"
            st_path = inst_dir / "ws_restart.json.status.json"

            write_atomic_json(
                cfg_path,
                build_desktop_instance_json("ws-restart", srv_a.url, "tok-r1", str(ws_root), str(idx_root), name="box-alpha"),
            )
            c1 = srv_a.wait_conn(timeout=10.0)
            assert c1.query.get("name") == ["box-alpha"], c1.query
            handshake_and_stat(c1, "run-A1", "restart.txt")
            wait_status(st_path, lambda s: s.get("state") == "connected" and s.get("connector_run_id") == "run-A1", timeout=8.0)

            # 5a: Change `name` -> MUST stop old connection and start new connection with `name=box-beta`.
            write_atomic_json(
                cfg_path,
                build_desktop_instance_json("ws-restart", srv_a.url, "tok-r1", str(ws_root), str(idx_root), name="box-beta"),
            )
            c1_end = c1.wait_closed(timeout=8.0)
            c2 = srv_a.wait_conn(timeout=10.0)
            assert c2.query.get("name") == ["box-beta"], c2.query
            # Before `connected` is sent on c2, status MUST NOT falsely claim connected to run-A1.
            pre_st = wait_status(st_path, lambda s: s.get("state") != "connected", timeout=2.0)
            assert pre_st.get("state") != "connected", f"restarted instance reused stale connected status: {pre_st}"
            _, rep2 = handshake_and_stat(c2, "run-A2", "restart.txt")
            assert rep2.get("type") == "response" and rep2["result"]["size"] == 9, rep2
            st_a2 = wait_status(st_path, lambda s: s.get("state") == "connected" and s.get("connector_run_id") == "run-A2", timeout=8.0)

            # 5b: Change `server` -> MUST stop connection on srv_a and connect to srv_b.
            write_atomic_json(
                cfg_path,
                build_desktop_instance_json("ws-restart", srv_b.url, "tok-r1", str(ws_root), str(idx_root), name="box-beta"),
            )
            c2_end = c2.wait_closed(timeout=8.0)
            c3 = srv_b.wait_conn(timeout=10.0)
            pre_st_b = wait_status(st_path, lambda s: s.get("state") != "connected", timeout=2.0)
            assert pre_st_b.get("state") != "connected", f"server-switched instance reused stale connected status: {pre_st_b}"
            _, rep3 = handshake_and_stat(c3, "run-B1", "restart.txt")
            assert rep3.get("type") == "response" and rep3["result"]["size"] == 9, rep3
            st_b1 = wait_status(
                st_path,
                lambda s: s.get("state") == "connected" and s.get("connector_run_id") == "run-B1" and s.get("server") == srv_b.url,
                timeout=8.0,
            )

            rc = pion.stop_with_op("stop") if pion is not None else node_h.stop()  # type: ignore[union-attr]
            assert rc == 0
            out[eng] = {
                "c1_close_event": c1_end[0],
                "c2_name": c2.query.get("name"),
                "pre_connected_state_after_name_change": pre_st.get("state"),
                "status_a2": st_a2,
                "c2_close_event": c2_end[0],
                "pre_connected_state_after_server_change": pre_st_b.get("state"),
                "status_b1": st_b1,
                "srv_a_connections": srv_a.connection_count,
                "srv_b_connections": srv_b.connection_count,
                "exit_code": rc,
            }
        finally:
            if pion is not None:
                pion.close()
            if node_h is not None:
                node_h.stop()
            srv_a.close()
            srv_b.close()
            shutil.rmtree(tmp, ignore_errors=True)

    if run_node:
        assert out["pion"]["srv_a_connections"] == out["node"]["srv_a_connections"] == 2
        assert out["pion"]["srv_b_connections"] == out["node"]["srv_b_connections"] == 1
    return out


def run_s3b_06(host_bin: str, node_bin: str, repo_root: Path, run_node: bool, mesh_native: str) -> Dict[str, Any]:
    out: Dict[str, Any] = {}
    for op in ("stop", "handover"):
        tmp = Path(tempfile.mkdtemp(prefix=f"s3b-06-pion-{op}-"))
        srv = FakeSalixServer()
        pion: Optional[PionRunHarness] = None
        try:
            data = tmp / "data"
            inst_dir = data / "connector" / "instances"
            idx_root = tmp / "index"
            ws_root = tmp / "ws_root"
            ws_root.mkdir(parents=True, exist_ok=True)
            idx_root.mkdir(parents=True, exist_ok=True)
            (ws_root / "grace.txt").write_bytes(b"bye")

            pion = PionRunHarness(host_bin, data, tmp / "app", rescan_ms=60)
            pion.start()

            for ws_id, tok in ((f"ws_{op}_1", f"tok-{op}-1"), (f"ws_{op}_2", f"tok-{op}-2")):
                write_atomic_json(
                    inst_dir / f"{ws_id}.json",
                    build_desktop_instance_json(ws_id, srv.url, tok, str(ws_root), str(idx_root)),
                )

            c1 = srv.wait_conn(timeout=10.0)
            c2 = srv.wait_conn(timeout=10.0)
            handshake_and_stat(c1, f"run-{op}-1", "grace.txt")
            handshake_and_stat(c2, f"run-{op}-2", "grace.txt")

            hz_before, _ = http_get_healthz(pion.admin_port)
            assert hz_before == 200, f"/healthz failed before {op}: {hz_before}"

            drained_reply: Optional[Dict[str, Any]] = None
            if op == "stop":
                drained_reply = pion.send_drain(timeout=5.0)
                assert drained_reply == {"drained": "idle"}, drained_reply
                hz_after_drain, _ = http_get_healthz(pion.admin_port)
                assert hz_after_drain == 200

            assert pion.proc is not None
            pid = pion.proc.pid
            t0 = time.monotonic()
            rc = pion.stop_with_op(op, timeout=6.0)
            elapsed_ms = int((time.monotonic() - t0) * 1000)

            end1 = c1.wait_closed(timeout=5.0)
            end2 = c2.wait_closed(timeout=5.0)
            assert rc == 0, f"host_main run exited with {rc} on {op}"
            assert check_pid_gone(pid, pion.proc), f"PID {pid} still alive after {op}"
            # Verify graceful RFC 6455 Close frame (code 1000) was flushed on BOTH active instances.
            assert end1[0] == "close" and len(end1[1]) >= 2 and struct.unpack("!H", end1[1][:2])[0] == 1000, f"c1 close={end1!r}"
            assert end2[0] == "close" and len(end2[1]) >= 2 and struct.unpack("!H", end2[1][:2])[0] == 1000, f"c2 close={end2!r}"

            out[f"pion_{op}"] = {
                "healthz_before": hz_before,
                "drained_reply": drained_reply,
                "c1_close_code": struct.unpack("!H", end1[1][:2])[0],
                "c2_close_code": struct.unpack("!H", end2[1][:2])[0],
                "elapsed_ms": elapsed_ms,
                "exit_code": rc,
            }
        finally:
            if pion is not None:
                pion.close()
            srv.close()
            shutil.rmtree(tmp, ignore_errors=True)

    if run_node:
        tmp = Path(tempfile.mkdtemp(prefix="s3b-06-node-"))
        srv = FakeSalixServer()
        node_h: Optional[NodeInstancesHarness] = None
        try:
            inst_dir = tmp / "data" / "connector" / "instances"
            idx_root = tmp / "index"
            ws_root = tmp / "ws_root"
            ws_root.mkdir(parents=True, exist_ok=True)
            idx_root.mkdir(parents=True, exist_ok=True)
            (ws_root / "grace.txt").write_bytes(b"bye")
            node_h = NodeInstancesHarness(node_bin, repo_root, inst_dir, tmp / "home", mesh_native)
            node_h.start()
            for ws_id, tok in (("ws_n1", "tok-n1"), ("ws_n2", "tok-n2")):
                write_atomic_json(
                    inst_dir / f"{ws_id}.json",
                    build_desktop_instance_json(ws_id, srv.url, tok, str(ws_root), str(idx_root)),
                )
            c1 = srv.wait_conn(timeout=10.0)
            c2 = srv.wait_conn(timeout=10.0)
            handshake_and_stat(c1, "run-n1", "grace.txt")
            handshake_and_stat(c2, "run-n2", "grace.txt")
            rc_n = node_h.stop(timeout=6.0)
            e1 = c1.wait_closed(timeout=5.0)
            e2 = c2.wait_closed(timeout=5.0)
            assert rc_n == 0
            out["node_stop"] = {"c1_end": e1[0], "c2_end": e2[0], "exit_code": rc_n}
        finally:
            if node_h is not None:
                node_h.stop()
            srv.close()
            shutil.rmtree(tmp, ignore_errors=True)

    return out


def run_s3b_07(host_bin: str, node_bin: str, repo_root: Path, run_node: bool, mesh_native: str) -> Dict[str, Any]:
    """Astra R1 P1 regression: atomic same-batch `token + scope + proxy` updates must preserve
    tightened `scope` and updated `proxy` across credential-renewal redials (both when
    `credential_renewal=False` and when peer drops socket right after `connector_credential_renew`)."""
    out: Dict[str, Any] = {}
    engines = [("pion", True)] + ([("node", False)] if run_node else [])
    for eng, is_pion in engines:
        tmp = Path(tempfile.mkdtemp(prefix=f"s3b-07-{eng}-"))
        srv = FakeSalixServer()
        proxy = LoopbackHttpConnectProxy()
        pion: Optional[PionRunHarness] = None
        node_h: Optional[NodeInstancesHarness] = None
        try:
            data = tmp / "data"
            inst_dir = data / "connector" / "instances"
            idx_root = tmp / "index"
            ws_root = tmp / "ws_root"
            ws_root.mkdir(parents=True, exist_ok=True)
            idx_root.mkdir(parents=True, exist_ok=True)
            (ws_root / "combo.txt").write_bytes(b"combo-ok!")

            if is_pion:
                pion = PionRunHarness(host_bin, data, tmp / "app", rescan_ms=60)
                pion.start()
            else:
                node_h = NodeInstancesHarness(node_bin, repo_root, inst_dir, tmp / "home", mesh_native)
                node_h.start()

            cfg_path = inst_dir / "ws_combo.json"
            st_path = inst_dir / "ws_combo.json.status.json"

            # 7a: Connect with `device=True`, `token="tok-one"`, `scope=""`, direct, server `credential_renewal=False`.
            write_atomic_json(
                cfg_path,
                build_desktop_instance_json(
                    "ws-combo",
                    srv.url,
                    "tok-one",
                    str(ws_root),
                    str(idx_root),
                    scope="",
                    device=True,
                ),
            )
            c1 = srv.wait_conn(timeout=10.0)
            assert c1.bearer_token == "tok-one", c1.bearer_token
            meta1, rep1 = handshake_and_stat(c1, "run-combo-1", "combo.txt", credential_renewal=False)
            assert meta1.get("capabilities", {}).get("scope") == "", meta1
            assert rep1.get("type") == "response" and rep1["result"]["size"] == 9, rep1
            wait_status(st_path, lambda s: s.get("state") == "connected" and s.get("scope") == "", timeout=8.0)

            # Atomically replace same file with `token="tok-two"` + tightened `scope="local_file_read"` + `proxy=proxy.url`.
            write_atomic_json(
                cfg_path,
                build_desktop_instance_json(
                    "ws-combo",
                    srv.url,
                    "tok-two",
                    str(ws_root),
                    str(idx_root),
                    scope="local_file_read",
                    device=True,
                    proxy=proxy.url,
                ),
            )
            c2 = srv.wait_conn(timeout=10.0)
            assert c2.bearer_token == "tok-two", f"expected tok-two on redial, got {c2.bearer_token}"
            assert c2.query.get("scope") == ["local_file_read"], f"redial query lost scope: {c2.query}"
            assert len(proxy.requests) >= 1, f"redial lost same-batch proxy: {proxy.requests}"
            meta2, rep2 = handshake_and_stat(c2, "run-combo-2", "combo.txt", credential_renewal=True)
            assert meta2.get("capabilities", {}).get("scope") == "local_file_read", f"redial metadata lost scope: {meta2}"
            assert rep2.get("type") == "response" and rep2["result"]["size"] == 9, rep2
            st2 = wait_status(
                st_path,
                lambda s: s.get("state") == "connected"
                and s.get("connector_run_id") == "run-combo-2"
                and s.get("scope") == "local_file_read",
                timeout=8.0,
            )

            # 7b: Now on `credential_renewal=True`, atomically replace with `token="tok-three"` + widened `scope=""`,
            #     and drop socket immediately after receiving `connector_credential_renew` -> reconnect MUST carry
            #     both `tok-three` AND `scope=""`.
            write_atomic_json(
                cfg_path,
                build_desktop_instance_json(
                    "ws-combo",
                    srv.url,
                    "tok-three",
                    str(ws_root),
                    str(idx_root),
                    scope="",
                    device=True,
                    proxy=proxy.url,
                ),
            )
            renew_req = c2.recv_json(timeout=8.0, skip_types=("heartbeat", "metadata"))
            assert renew_req.get("method") == "connector_credential_renew" and renew_req["params"]["token"] == "tok-three", renew_req
            c2.drop()

            c3 = srv.wait_conn(timeout=10.0)
            assert c3.bearer_token == "tok-three", f"expected tok-three after drop, got {c3.bearer_token}"
            assert c3.query.get("scope") == [""], f"reconnect query lost widened scope: {c3.query}"
            meta3, rep3 = handshake_and_stat(c3, "run-combo-3", "combo.txt", credential_renewal=True)
            assert meta3.get("capabilities", {}).get("scope") == "", f"reconnect metadata lost widened scope: {meta3}"
            assert rep3.get("type") == "response" and rep3["result"]["size"] == 9, rep3
            st3 = wait_status(
                st_path,
                lambda s: s.get("state") == "connected"
                and s.get("connector_run_id") == "run-combo-3"
                and s.get("scope") == "",
                timeout=8.0,
            )

            rc = pion.stop_with_op("stop") if pion is not None else node_h.stop()  # type: ignore[union-attr]
            assert rc == 0
            out[eng] = {
                "c2_token": c2.bearer_token,
                "c2_query_scope": c2.query.get("scope"),
                "c2_metadata_scope": meta2.get("capabilities", {}).get("scope"),
                "c2_status_scope": st2.get("scope"),
                "proxy_connects": len(proxy.requests),
                "c3_token": c3.bearer_token,
                "c3_query_scope": c3.query.get("scope"),
                "c3_metadata_scope": meta3.get("capabilities", {}).get("scope"),
                "c3_status_scope": st3.get("scope"),
                "exit_code": rc,
            }
        finally:
            if pion is not None:
                pion.close()
            if node_h is not None:
                node_h.stop()
            proxy.close()
            srv.close()
            shutil.rmtree(tmp, ignore_errors=True)

    if run_node:
        assert out["pion"]["c2_token"] == out["node"]["c2_token"] == "tok-two"
        assert out["pion"]["c2_metadata_scope"] == out["node"]["c2_metadata_scope"] == "local_file_read"
        assert out["pion"]["c2_status_scope"] == out["node"]["c2_status_scope"] == "local_file_read"
        assert out["pion"]["proxy_connects"] >= 1 and out["node"]["proxy_connects"] >= 1
        assert out["pion"]["c3_token"] == out["node"]["c3_token"] == "tok-three"
        assert out["pion"]["c3_metadata_scope"] == out["node"]["c3_metadata_scope"] == ""
        assert out["pion"]["c3_status_scope"] == out["node"]["c3_status_scope"] == ""
    return out


def rpc_call_ordered(
    conn: FakeSalixConn,
    req_id: str,
    method: str,
    params: Dict[str, Any],
    timeout: float = 8.0,
) -> Tuple[List[Dict[str, Any]], Dict[str, Any]]:
    """Send an RPC request and collect every `metadata` frame arriving strictly BEFORE the reply."""
    conn.send_json({"id": req_id, "type": "request", "method": method, "params": params})
    metas: List[Dict[str, Any]] = []
    deadline = time.monotonic() + timeout
    while True:
        rem = deadline - time.monotonic()
        if rem <= 0:
            raise TimeoutError(f"timed out waiting for reply {req_id} ({method}); metas={metas!r}")
        msg = conn.recv_json(timeout=rem, skip_types=("heartbeat",))
        if msg.get("type") == "metadata":
            metas.append(msg)
            continue
        if msg.get("id") == req_id and msg.get("type") in ("response", "error"):
            return metas, msg


def run_s3b_08(host_bin: str, node_bin: str, repo_root: Path, run_node: bool, mesh_native: str) -> Dict[str, Any]:
    """Wave S3b × S4a end-to-end integration on `host_main run`:
    1. `<data>/connector/instances/a.json` boots inheriting persisted `tools.access="off"` from `<data>/config.json`;
    2. Live `device_access` RPC (`off -> read -> full -> read -> full`) emits updated `metadata` strictly BEFORE
       the `response` frame, updates `<data>/config.json` (`tools.access`, `tools.computer`, `tools.owner`) and
       `<id>.json.status.json`, and immediately gates `stat` / `read` / `write` on the same live connection;
    3. Token-only disk hot-update on `a.json` preserves runtime RPC-set `device_access` without clobbering it;
    4. Full process restart of `host_main run` inherits persisted `tools.access="full"` from `<data>/config.json`."""
    out: Dict[str, Any] = {}
    engines = [("pion", True)] + ([("node", False)] if run_node else [])
    for eng, is_pion in engines:
        tmp = Path(tempfile.mkdtemp(prefix=f"s3b-08-{eng}-"))
        srv = FakeSalixServer()
        pion: Optional[PionRunHarness] = None
        node_h: Optional[NodeInstancesHarness] = None
        try:
            data = tmp / "data"
            inst_dir = data / "connector" / "instances"
            idx_root = tmp / "index"
            ws_root = tmp / "ws_root"
            data.mkdir(parents=True, exist_ok=True)
            ws_root.mkdir(parents=True, exist_ok=True)
            idx_root.mkdir(parents=True, exist_ok=True)
            (ws_root / "seed.txt").write_bytes(b"hello-s4a\n")

            # Seed <data>/config.json with persisted settled access="off" + unrelated fields to preserve.
            station_cfg_path = data / "config.json"
            station_cfg_path.write_bytes(
                (json.dumps({"language": "en", "tools": {"access": "off", "computer": True, "keep_me": 7}}) + "\n").encode("utf-8")
            )

            if is_pion:
                pion = PionRunHarness(host_bin, data, tmp / "app", rescan_ms=60)
                pion.start()
            else:
                node_h = NodeInstancesHarness(
                    node_bin, repo_root, inst_dir, tmp / "home", mesh_native, station_data_dir=data
                )
                node_h.start()

            cfg_path = inst_dir / "a.json"
            st_path = inst_dir / "a.json.status.json"
            write_atomic_json(
                cfg_path,
                build_desktop_instance_json(
                    "ws-s4a",
                    srv.url,
                    "tok-s4a-1",
                    str(ws_root),
                    str(idx_root),
                    scope="",
                    device=True,
                ),
            )
            c1 = srv.wait_conn(timeout=10.0)
            init_meta = c1.recv_json(timeout=8.0, skip_types=("heartbeat",))
            assert init_meta.get("type") == "metadata", init_meta
            assert init_meta["capabilities"].get("access") == "off", init_meta
            assert init_meta["capabilities"].get("scope") == "local_file_read", init_meta

            c1.send_json(
                {
                    "type": "connected",
                    "connector_run_id": "run-s3b08-1",
                    "device_id": "dev-s3b08-1",
                    "connector_id": "conn-s3b08-1",
                    "owner_user_id": "usr_s3b08_owner",
                    "connection_generation": 1,
                    "binary_streams": True,
                    "credential_renewal": True,
                }
            )
            wait_status(
                st_path,
                lambda s: s.get("state") == "connected" and s.get("scope") == "local_file_read",
                timeout=8.0,
            )

            # 1) While access=="off", both stat and read MUST be rejected by S4a scope gate.
            _, rep_stat_off = rpc_call_ordered(c1, "s8-stat-off", "stat", {"path": "seed.txt"})
            assert rep_stat_off.get("type") == "error" and "not permitted for a local_file_read station" in str(
                rep_stat_off.get("error", "")
            ), rep_stat_off
            _, rep_read_off = rpc_call_ordered(c1, "s8-read-off", "read", {"path": "seed.txt"})
            assert rep_read_off.get("type") == "error" and "not permitted for a local_file_read station" in str(
                rep_read_off.get("error", "")
            ), rep_read_off

            # 1b) Same-value device_access {allow_operations: false} while already "off" (keep-off)
            #     MUST still emit EXACTLY 1 metadata(off) strictly BEFORE the response.
            metas_keep_off, rep_keep_off = rpc_call_ordered(
                c1, "s8-da-keep-off", "device_access", {"allow_operations": False}
            )
            assert rep_keep_off.get("type") == "response" and rep_keep_off.get("result") == {
                "access": "off",
                "allows_operations": False,
            }, rep_keep_off
            assert len(metas_keep_off) == 1, (
                f"expected exactly 1 metadata before same-value device_access(keep-off) reply, got {metas_keep_off!r}"
            )
            assert metas_keep_off[0]["capabilities"].get("access") == "off", metas_keep_off[0]
            assert metas_keep_off[0]["capabilities"].get("scope") == "local_file_read", metas_keep_off[0]

            # 2) device_access -> "read": MUST receive updated metadata STRICTLY BEFORE ok response!
            metas_read, rep_da_read = rpc_call_ordered(c1, "s8-da-read", "device_access", {"access": "read"})
            assert rep_da_read.get("type") == "response" and rep_da_read.get("result") == {
                "access": "read",
                "allows_operations": False,
            }, rep_da_read
            assert len(metas_read) >= 1, f"expected metadata before device_access(read) reply, got {metas_read!r}"
            assert metas_read[-1]["capabilities"].get("access") == "read", metas_read[-1]
            assert metas_read[-1]["capabilities"].get("scope") == "local_file_read", metas_read[-1]

            persisted_read = json.loads(station_cfg_path.read_text(encoding="utf-8"))
            assert persisted_read.get("language") == "en", persisted_read
            assert persisted_read["tools"].get("keep_me") == 7, persisted_read
            assert persisted_read["tools"].get("computer") is True, persisted_read
            assert persisted_read["tools"].get("access") == "read", persisted_read
            assert persisted_read["tools"].get("owner") == "usr_s3b08_owner", persisted_read

            # Immediately after read switch: stat & read succeed, write still denied.
            _, rep_stat_read = rpc_call_ordered(c1, "s8-stat-read", "stat", {"path": "seed.txt"})
            assert rep_stat_read.get("type") == "response" and rep_stat_read["result"]["size"] == 10, rep_stat_read
            _, rep_read_ok = rpc_call_ordered(c1, "s8-read-ok", "read", {"path": "seed.txt"})
            assert rep_read_ok.get("type") == "response" and rep_read_ok["result"]["content"] == "hello-s4a\n", rep_read_ok
            _, rep_write_denied = rpc_call_ordered(c1, "s8-write-denied", "write", {"path": "out.txt", "content": "no"})
            assert rep_write_denied.get("type") == "error" and "not permitted for a local_file_read station" in str(
                rep_write_denied.get("error", "")
            ), rep_write_denied

            # 3) device_access -> "full": MUST receive updated metadata STRICTLY BEFORE ok response!
            metas_full, rep_da_full = rpc_call_ordered(c1, "s8-da-full", "device_access", {"access": "full"})
            assert rep_da_full.get("type") == "response" and rep_da_full.get("result") == {
                "access": "full",
                "allows_operations": True,
            }, rep_da_full
            assert len(metas_full) >= 1, f"expected metadata before device_access(full) reply, got {metas_full!r}"
            assert metas_full[-1]["capabilities"].get("access") == "full", metas_full[-1]
            assert metas_full[-1]["capabilities"].get("scope") == "", metas_full[-1]
            wait_status(st_path, lambda s: s.get("state") == "connected" and s.get("scope") == "", timeout=8.0)

            persisted_full = json.loads(station_cfg_path.read_text(encoding="utf-8"))
            assert persisted_full["tools"].get("access") == "full", persisted_full

            # Immediately after full switch: ALL 8/8 S4a methods (write, read, stat, list, glob, grep, delete,
            # plus device_access above) succeed on the SAME live `host_main run` connection!
            _, rep_write_ok = rpc_call_ordered(
                c1, "s8-write-ok", "write", {"path": "out.txt", "content": "written-via-run\n"}
            )
            assert rep_write_ok.get("type") == "response" and rep_write_ok["result"] == {"size": 16}, rep_write_ok
            _, rep_read_out = rpc_call_ordered(c1, "s8-read-out", "read", {"path": "out.txt"})
            assert rep_read_out.get("type") == "response" and rep_read_out["result"]["content"] == "written-via-run\n", rep_read_out
            _, rep_stat_out = rpc_call_ordered(c1, "s8-stat-out", "stat", {"path": "out.txt"})
            assert rep_stat_out.get("type") == "response" and rep_stat_out["result"]["size"] == 16, rep_stat_out
            _, rep_list_ok = rpc_call_ordered(c1, "s8-list-ok", "list", {"path": "."})
            assert rep_list_ok.get("type") == "response", rep_list_ok
            listed_names = sorted(e["name"] for e in rep_list_ok["result"]["entries"])
            assert listed_names == ["out.txt", "seed.txt"], listed_names
            _, rep_glob_ok = rpc_call_ordered(c1, "s8-glob-ok", "glob", {"pattern": "*.txt"})
            assert rep_glob_ok.get("type") == "response", rep_glob_ok
            glob_files = sorted(rep_glob_ok["result"]["matches"])
            assert glob_files == ["/out.txt", "/seed.txt"], glob_files
            _, rep_grep_ok = rpc_call_ordered(c1, "s8-grep-ok", "grep", {"pattern": "written-via-run"})
            assert rep_grep_ok.get("type") == "response", rep_grep_ok
            grep_matches = rep_grep_ok["result"]["matches"]
            assert len(grep_matches) == 1 and grep_matches[0]["path"] == "/out.txt" and grep_matches[0]["line"] == 1, grep_matches
            _, rep_del_ok = rpc_call_ordered(c1, "s8-del-ok", "delete", {"path": "out.txt"})
            assert rep_del_ok.get("type") == "response" and rep_del_ok["result"] == {"deleted": True}, rep_del_ok
            _, rep_stat_gone = rpc_call_ordered(c1, "s8-stat-gone", "stat", {"path": "out.txt"})
            assert rep_stat_gone.get("type") == "error" and "ENOENT" in str(rep_stat_gone.get("error", "")), rep_stat_gone

            # 4) Drop to "read" via RPC, then do a token-only disk rewrite of a.json (scope still "" on disk):
            #    MUST renew token in-place WITHOUT clobbering runtime device_access="read" back to "full"!
            metas_drop, rep_da_drop = rpc_call_ordered(c1, "s8-da-drop", "device_access", {"allow_operations": False})
            assert rep_da_drop.get("type") == "response" and rep_da_drop.get("result") == {
                "access": "read",
                "allows_operations": False,
            }, rep_da_drop
            assert len(metas_drop) >= 1 and metas_drop[-1]["capabilities"].get("access") == "read", metas_drop

            write_atomic_json(
                cfg_path,
                build_desktop_instance_json(
                    "ws-s4a",
                    srv.url,
                    "tok-s4a-2",
                    str(ws_root),
                    str(idx_root),
                    scope="",
                    device=True,
                ),
            )
            renew_req = c1.recv_json(timeout=8.0, skip_types=("heartbeat", "metadata"))
            assert renew_req.get("method") == "connector_credential_renew" and renew_req["params"]["token"] == "tok-s4a-2", renew_req
            c1.send_json({"id": renew_req["id"], "type": "response", "result": {"ok": True}})

            _, rep_write_still_denied = rpc_call_ordered(
                c1, "s8-write-still-denied", "write", {"path": "blocked.txt", "content": "nope"}
            )
            assert rep_write_still_denied.get("type") == "error" and "not permitted for a local_file_read station" in str(
                rep_write_still_denied.get("error", "")
            ), rep_write_still_denied

            # 5) Switch back to "full", stop cleanly, change a.json scope to "local_file_read", and restart:
            #    fresh boot MUST inherit persisted tools.access="full" from <data>/config.json!
            _, rep_da_final = rpc_call_ordered(c1, "s8-da-final-full", "device_access", {"access": "full"})
            assert rep_da_final.get("type") == "response" and rep_da_final["result"]["access"] == "full", rep_da_final

            healthz_before = 200
            if pion is not None:
                healthz_before, hz_body = http_get_healthz(pion.admin_port)
                assert healthz_before == 200, f"/healthz failed: {healthz_before} {hz_body}"
                rc1 = pion.stop_with_op("stop")
                pion = None
            else:
                assert node_h is not None
                rc1 = node_h.stop()
                node_h = None
            assert rc1 == 0, f"stop1 rc={rc1}"

            write_atomic_json(
                cfg_path,
                build_desktop_instance_json(
                    "ws-s4a",
                    srv.url,
                    "tok-s4a-2",
                    str(ws_root),
                    str(idx_root),
                    scope="local_file_read",
                    device=True,
                ),
            )
            if is_pion:
                pion = PionRunHarness(host_bin, data, tmp / "app", rescan_ms=60)
                pion.start()
            else:
                node_h = NodeInstancesHarness(
                    node_bin, repo_root, inst_dir, tmp / "home", mesh_native, station_data_dir=data
                )
                node_h.start()

            c2 = srv.wait_conn(timeout=10.0)
            restart_meta = c2.recv_json(timeout=8.0, skip_types=("heartbeat",))
            assert restart_meta.get("type") == "metadata", restart_meta
            assert restart_meta["capabilities"].get("access") == "full", restart_meta
            assert restart_meta["capabilities"].get("scope") == "", restart_meta
            c2.send_json(
                {
                    "type": "connected",
                    "connector_run_id": "run-s3b08-2",
                    "device_id": "dev-s3b08-1",
                    "connector_id": "conn-s3b08-1",
                    "owner_user_id": "usr_s3b08_owner",
                    "connection_generation": 2,
                    "binary_streams": True,
                    "credential_renewal": True,
                }
            )
            _, rep_restart_write = rpc_call_ordered(
                c2, "s8-restart-write", "write", {"path": "after_restart.txt", "content": "ok"}
            )
            assert rep_restart_write.get("type") == "response" and rep_restart_write["result"] == {"size": 2}, rep_restart_write

            rc2 = pion.stop_with_op("stop") if pion is not None else node_h.stop()  # type: ignore[union-attr]
            assert rc2 == 0, f"stop2 rc={rc2}"
            out[eng] = {
                "init_access": init_meta["capabilities"].get("access"),
                "read_meta_before_reply": len(metas_read),
                "full_meta_before_reply": len(metas_full),
                "write_result": rep_write_ok["result"],
                "read_out_content": rep_read_out["result"]["content"],
                "stat_out_size": rep_stat_out["result"]["size"],
                "list_names": listed_names,
                "glob_files": glob_files,
                "grep_matches": grep_matches,
                "delete_result": rep_del_ok["result"],
                "post_delete_stat_error": rep_stat_gone["error"],
                "token_renew_kept_read_denied": True,
                "persisted_tools": persisted_read["tools"],
                "restart_access": restart_meta["capabilities"].get("access"),
                "restart_write_result": rep_restart_write["result"],
                "healthz_before": healthz_before,
                "exit_codes": [rc1, rc2],
            }
        finally:
            if pion is not None:
                pion.close()
            if node_h is not None:
                node_h.stop()
            srv.close()
            shutil.rmtree(tmp, ignore_errors=True)

    if run_node:
        assert out["pion"]["init_access"] == out["node"]["init_access"] == "off"
        assert out["pion"]["write_result"] == out["node"]["write_result"] == {"size": 16}
        assert out["pion"]["read_out_content"] == out["node"]["read_out_content"] == "written-via-run\n"
        assert out["pion"]["stat_out_size"] == out["node"]["stat_out_size"] == 16
        assert out["pion"]["restart_access"] == out["node"]["restart_access"] == "full"
        assert out["pion"]["restart_write_result"] == out["node"]["restart_write_result"] == {"size": 2}
    return out


def wait_metadata_matching(
    conn: FakeSalixConn,
    pred: Callable[[Dict[str, Any]], bool],
    timeout: float = 8.0,
) -> Dict[str, Any]:
    """Wait for a `metadata` frame on `conn` matching `pred`."""
    deadline = time.monotonic() + timeout
    seen: List[Dict[str, Any]] = []
    while True:
        rem = deadline - time.monotonic()
        if rem <= 0:
            raise TimeoutError(f"timed out waiting for matching metadata; seen={seen!r}")
        msg = conn.recv_json(timeout=rem, skip_types=("heartbeat",))
        if msg.get("type") == "metadata":
            seen.append(msg)
            if pred(msg):
                return msg


def run_s3b_09(host_bin: str, node_bin: str, repo_root: Path, run_node: bool, mesh_native: str) -> Dict[str, Any]:
    """Astra R2 P1 regression: multiple online `device=true` instances sharing one `<data>` MUST
    share a single machine-wide access level, broadcast `metadata` + update `*.status.json` + enforce
    new access live on ALL sibling device connections without duplicate sends, while keeping
    `device=false` instances completely isolated."""
    out: Dict[str, Any] = {}
    engines = [("pion", True)] + ([("node", False)] if run_node else [])
    for eng, is_pion in engines:
        tmp = Path(tempfile.mkdtemp(prefix=f"s3b-09-{eng}-"))
        srv_a = FakeSalixServer()
        srv_b = FakeSalixServer()
        srv_c = FakeSalixServer()
        pion: Optional[PionRunHarness] = None
        node_h: Optional[NodeInstancesHarness] = None
        try:
            data = tmp / "data"
            inst_dir = data / "connector" / "instances"
            idx_root = tmp / "index"
            root_a = tmp / "ws_a"
            root_b = tmp / "ws_b"
            root_c = tmp / "ws_c"
            for d in (data, idx_root, root_a, root_b, root_c):
                d.mkdir(parents=True, exist_ok=True)
            (root_a / "a.txt").write_bytes(b"file-a\n")
            (root_b / "b.txt").write_bytes(b"file-b!\n")
            (root_c / "c.txt").write_bytes(b"file-c!!\n")

            # Seed <data>/config.json with tools={access:'full', computer:true, other:11}.
            station_cfg_path = data / "config.json"
            station_cfg_path.write_bytes(
                (json.dumps({"tools": {"access": "full", "computer": True, "other": 11}}) + "\n").encode("utf-8")
            )

            if is_pion:
                pion = PionRunHarness(host_bin, data, tmp / "app", rescan_ms=60)
                pion.start()
            else:
                node_h = NodeInstancesHarness(
                    node_bin, repo_root, inst_dir, tmp / "home", mesh_native, station_data_dir=data
                )
                node_h.start()

            st_a = inst_dir / "a.json.status.json"
            st_b = inst_dir / "b.json.status.json"
            st_c = inst_dir / "c.json.status.json"
            write_atomic_json(
                inst_dir / "a.json",
                build_desktop_instance_json("ws-a", srv_a.url, "tok-a", str(root_a), str(idx_root), scope="", device=True),
            )
            write_atomic_json(
                inst_dir / "b.json",
                build_desktop_instance_json("ws-b", srv_b.url, "tok-b", str(root_b), str(idx_root), scope="", device=True),
            )
            write_atomic_json(
                inst_dir / "c.json",
                build_desktop_instance_json("ws-c", srv_c.url, "tok-c", str(root_c), str(idx_root), scope="", device=False),
            )

            ca = srv_a.wait_conn(timeout=10.0)
            cb = srv_b.wait_conn(timeout=10.0)
            cc = srv_c.wait_conn(timeout=10.0)

            for conn, tag, exp_dev in ((ca, "a", True), (cb, "b", True), (cc, "c", False)):
                meta = conn.recv_json(timeout=8.0, skip_types=("heartbeat",))
                assert meta.get("type") == "metadata", meta
                assert meta["capabilities"].get("scope") == "", meta
                if exp_dev:
                    assert meta["capabilities"].get("access") == "full", meta
                conn.send_json(
                    {
                        "type": "connected",
                        "connector_run_id": f"run-s3b09-{tag}",
                        "device_id": f"dev-s3b09-{tag}",
                        "connector_id": f"conn-s3b09-{tag}",
                        "owner_user_id": "usr_shared_owner",
                        "connection_generation": 1,
                        "binary_streams": True,
                        "credential_renewal": True,
                    }
                )

            wait_status(st_a, lambda s: s.get("state") == "connected" and s.get("scope") == "", timeout=8.0)
            wait_status(st_b, lambda s: s.get("state") == "connected" and s.get("scope") == "", timeout=8.0)
            wait_status(st_c, lambda s: s.get("state") == "connected" and s.get("scope") == "", timeout=8.0)

            # 1) Call device_access({access: 'read'}) ONLY on A -> A gets metadata(read) strictly before response,
            #    B ALSO receives metadata(read), b.status.json updates to local_file_read, B denies write & allows stat,
            #    C (device=false) remains unaffected, and config.json persists access='read' + preserves other=11.
            metas_a_read, rep_a_read = rpc_call_ordered(ca, "s9-a-read", "device_access", {"access": "read"})
            assert rep_a_read.get("type") == "response" and rep_a_read.get("result") == {
                "access": "read",
                "allows_operations": False,
            }, rep_a_read
            assert len(metas_a_read) >= 1, f"expected metadata before A device_access(read) reply, got {metas_a_read!r}"
            assert metas_a_read[-1]["capabilities"].get("access") == "read", metas_a_read[-1]
            assert metas_a_read[-1]["capabilities"].get("scope") == "local_file_read", metas_a_read[-1]

            # Read-only stat on A still succeeds under read access (duplicate metadata frames are allowed, matching Node).
            metas_a_after, rep_a_stat = rpc_call_ordered(ca, "s9-a-stat-check", "stat", {"path": "a.txt"})
            assert rep_a_stat.get("type") == "response" and rep_a_stat["result"]["size"] == 7, rep_a_stat
            for m in metas_a_after:
                assert m["capabilities"].get("access") == "read", m
                assert m["capabilities"].get("scope") == "local_file_read", m

            # B MUST receive metadata(read) & update b.status.json to local_file_read!
            meta_b_read = wait_metadata_matching(
                cb,
                lambda m: m.get("capabilities", {}).get("access") == "read"
                and m.get("capabilities", {}).get("scope") == "local_file_read",
                timeout=8.0,
            )
            wait_status(st_a, lambda s: s.get("state") == "connected" and s.get("scope") == "local_file_read", timeout=8.0)
            wait_status(st_b, lambda s: s.get("state") == "connected" and s.get("scope") == "local_file_read", timeout=8.0)

            # B denies write, allows stat; C (non-device) still allows write and keeps scope=="".
            _, rep_b_write_denied = rpc_call_ordered(cb, "s9-b-write-denied", "write", {"path": "b_out.txt", "content": "no"})
            assert rep_b_write_denied.get("type") == "error" and "not permitted for a local_file_read station" in str(
                rep_b_write_denied.get("error", "")
            ), rep_b_write_denied
            _, rep_b_stat_ok = rpc_call_ordered(cb, "s9-b-stat-ok", "stat", {"path": "b.txt"})
            assert rep_b_stat_ok.get("type") == "response" and rep_b_stat_ok["result"]["size"] == 8, rep_b_stat_ok

            _, rep_c_write_ok = rpc_call_ordered(cc, "s9-c-write-ok", "write", {"path": "c_out.txt", "content": "ok-c\n"})
            assert rep_c_write_ok.get("type") == "response" and rep_c_write_ok["result"] == {"size": 5}, rep_c_write_ok
            st_c_now = json.loads(st_c.read_text(encoding="utf-8"))
            assert st_c_now.get("scope") == "", st_c_now

            cfg_after_read = json.loads(station_cfg_path.read_text(encoding="utf-8"))
            assert cfg_after_read["tools"].get("other") == 11, cfg_after_read
            assert cfg_after_read["tools"].get("computer") is True, cfg_after_read
            assert cfg_after_read["tools"].get("access") == "read", cfg_after_read

            # 2) Transition read -> off on B (conn_scope stays "local_file_read" while access changes!):
            #    A MUST still receive metadata(off) and reject stat; C stays unaffected.
            metas_b_off, rep_b_off = rpc_call_ordered(cb, "s9-b-off", "device_access", {"access": "off"})
            assert rep_b_off.get("type") == "response" and rep_b_off.get("result") == {
                "access": "off",
                "allows_operations": False,
            }, rep_b_off
            assert len(metas_b_off) >= 1 and metas_b_off[-1]["capabilities"].get("access") == "off", metas_b_off
            meta_a_off = wait_metadata_matching(
                ca,
                lambda m: m.get("capabilities", {}).get("access") == "off"
                and m.get("capabilities", {}).get("scope") == "local_file_read",
                timeout=8.0,
            )
            _, rep_a_stat_off = rpc_call_ordered(ca, "s9-a-stat-off", "stat", {"path": "a.txt"})
            assert rep_a_stat_off.get("type") == "error" and "not permitted for a local_file_read station" in str(
                rep_a_stat_off.get("error", "")
            ), rep_a_stat_off
            _, rep_c_stat_ok = rpc_call_ordered(cc, "s9-c-stat-ok", "stat", {"path": "c.txt"})
            assert rep_c_stat_ok.get("type") == "response" and rep_c_stat_ok["result"]["size"] == 9, rep_c_stat_ok

            # 3) Call device_access({access: 'full'}) on B -> A receives metadata(full), a.status.json returns
            #    to scope=="", and write on A succeeds again!
            metas_b_full, rep_b_full = rpc_call_ordered(cb, "s9-b-full", "device_access", {"access": "full"})
            assert rep_b_full.get("type") == "response" and rep_b_full.get("result") == {
                "access": "full",
                "allows_operations": True,
            }, rep_b_full
            assert len(metas_b_full) >= 1 and metas_b_full[-1]["capabilities"].get("access") == "full", metas_b_full

            meta_a_full = wait_metadata_matching(
                ca,
                lambda m: m.get("capabilities", {}).get("access") == "full"
                and m.get("capabilities", {}).get("scope") == "",
                timeout=8.0,
            )
            wait_status(st_a, lambda s: s.get("state") == "connected" and s.get("scope") == "", timeout=8.0)
            wait_status(st_b, lambda s: s.get("state") == "connected" and s.get("scope") == "", timeout=8.0)

            _, rep_a_write_ok = rpc_call_ordered(ca, "s9-a-write-ok", "write", {"path": "a_restored.txt", "content": "back\n"})
            assert rep_a_write_ok.get("type") == "response" and rep_a_write_ok["result"] == {"size": 5}, rep_a_write_ok

            cfg_after_full = json.loads(station_cfg_path.read_text(encoding="utf-8"))
            assert cfg_after_full["tools"].get("other") == 11, cfg_after_full
            assert cfg_after_full["tools"].get("access") == "full", cfg_after_full

            rc = pion.stop_with_op("stop") if pion is not None else node_h.stop()  # type: ignore[union-attr]
            assert rc == 0, f"stop rc={rc}"
            out[eng] = {
                "a_read_meta_count": len(metas_a_read),
                "b_read_meta_access": meta_b_read["capabilities"].get("access"),
                "a_off_meta_access": meta_a_off["capabilities"].get("access"),
                "a_full_meta_access": meta_a_full["capabilities"].get("access"),
                "b_stat_under_read": rep_b_stat_ok["result"]["size"],
                "c_write_under_read": rep_c_write_ok["result"],
                "a_write_after_b_full": rep_a_write_ok["result"],
                "persisted_other": cfg_after_full["tools"].get("other"),
                "persisted_final_access": cfg_after_full["tools"].get("access"),
                "exit_code": rc,
            }
        finally:
            if pion is not None:
                pion.close()
            if node_h is not None:
                node_h.stop()
            srv_a.close()
            srv_b.close()
            srv_c.close()
            shutil.rmtree(tmp, ignore_errors=True)

    if run_node:
        assert out["pion"]["b_read_meta_access"] == out["node"]["b_read_meta_access"] == "read"
        assert out["pion"]["a_off_meta_access"] == out["node"]["a_off_meta_access"] == "off"
        assert out["pion"]["a_full_meta_access"] == out["node"]["a_full_meta_access"] == "full"
        assert out["pion"]["c_write_under_read"] == out["node"]["c_write_under_read"] == {"size": 5}
        assert out["pion"]["a_write_after_b_full"] == out["node"]["a_write_after_b_full"] == {"size": 5}
        assert out["pion"]["persisted_other"] == out["node"]["persisted_other"] == 11
    return out


def wait_reply_and_collect_metas(
    conn: FakeSalixConn,
    req_id: str,
    timeout: float = 8.0,
) -> Tuple[List[Dict[str, Any]], Dict[str, Any]]:
    """Wait for reply `req_id` on `conn` (request already sent), returning all `metadata` frames seen first."""
    metas: List[Dict[str, Any]] = []
    deadline = time.monotonic() + timeout
    while True:
        rem = deadline - time.monotonic()
        if rem <= 0:
            raise TimeoutError(f"timed out waiting for reply {req_id}; metas={metas!r}")
        msg = conn.recv_json(timeout=rem, skip_types=("heartbeat",))
        if msg.get("type") == "metadata":
            metas.append(msg)
            continue
        if msg.get("id") == req_id and msg.get("type") in ("response", "error"):
            return metas, msg


def drain_metadata_until_converged(
    conn: FakeSalixConn,
    seen_metas: List[Dict[str, Any]],
    expected_access: str,
    expected_scope: str,
    timeout: float = 4.0,
    settle_sec: float = 0.08,
) -> List[Dict[str, Any]]:
    """Wait until the LAST wire `metadata` frame on `conn` matches `(expected_access, expected_scope)`,
    then wait `settle_sec` to ensure no stale trailing metadata overwrites convergence."""
    metas = list(seen_metas)
    deadline = time.monotonic() + timeout
    while True:
        # Drain any already-queued frames non-blockingly first.
        while True:
            try:
                kind, payload = conn.inbox.get_nowait()
            except queue.Empty:
                break
            if kind == "text":
                obj = json.loads(payload)
                if obj.get("type") == "metadata":
                    metas.append(obj)
            elif kind in ("close", "eof"):
                raise EOFError(f"connection closed while waiting for metadata convergence: {kind} {payload!r}")

        if (
            metas
            and metas[-1].get("capabilities", {}).get("access") == expected_access
            and metas[-1].get("capabilities", {}).get("scope") == expected_scope
        ):
            # Confirm no stale trailing metadata arrives during settle window.
            settle_end = time.monotonic() + settle_sec
            changed = False
            while time.monotonic() < settle_end:
                rem = settle_end - time.monotonic()
                if rem <= 0:
                    break
                try:
                    kind, payload = conn.inbox.get(timeout=rem)
                except queue.Empty:
                    break
                if kind == "text":
                    obj = json.loads(payload)
                    if obj.get("type") == "metadata":
                        metas.append(obj)
                        if (
                            obj.get("capabilities", {}).get("access") != expected_access
                            or obj.get("capabilities", {}).get("scope") != expected_scope
                        ):
                            changed = True
                elif kind in ("close", "eof"):
                    raise EOFError(f"connection closed during settle window: {kind} {payload!r}")
            if not changed:
                return metas

        rem = deadline - time.monotonic()
        if rem <= 0:
            last_caps = metas[-1].get("capabilities") if metas else None
            raise AssertionError(
                f"metadata did not converge to access={expected_access!r} scope={expected_scope!r}; "
                f"last_caps={last_caps!r} total_metas={len(metas)}"
            )
        try:
            kind, payload = conn.inbox.get(timeout=min(0.1, rem))
        except queue.Empty:
            continue
        if kind == "text":
            obj = json.loads(payload)
            if obj.get("type") == "metadata":
                metas.append(obj)
        elif kind in ("close", "eof"):
            raise EOFError(f"connection closed waiting for convergence: {kind} {payload!r}")


def run_s3b_10(host_bin: str, node_bin: str, repo_root: Path, run_node: bool, mesh_native: str) -> Dict[str, Any]:
    """Astra R3 P1 regression: concurrent `device_access(read)` on A and `device_access(off)` on B
    (sharing `conn_scope == 'local_file_read'`) fired back-to-back without awaiting responses MUST
    converge identically across A's last wire metadata, B's last wire metadata, `*.status.json`,
    live `stat` enforcement, and `<data>/config.json` over 8 alternating rounds while C stays isolated."""
    out: Dict[str, Any] = {}
    engines = [("pion", True)] + ([("node", False)] if run_node else [])
    for eng, is_pion in engines:
        tmp = Path(tempfile.mkdtemp(prefix=f"s3b-10-{eng}-"))
        srv_a = FakeSalixServer()
        srv_b = FakeSalixServer()
        srv_c = FakeSalixServer()
        pion: Optional[PionRunHarness] = None
        node_h: Optional[NodeInstancesHarness] = None
        try:
            data = tmp / "data"
            inst_dir = data / "connector" / "instances"
            idx_root = tmp / "index"
            root_a = tmp / "ws_a"
            root_b = tmp / "ws_b"
            root_c = tmp / "ws_c"
            for d in (data, idx_root, root_a, root_b, root_c):
                d.mkdir(parents=True, exist_ok=True)
            (root_a / "a.txt").write_bytes(b"file-a\n")
            (root_b / "b.txt").write_bytes(b"file-b!\n")
            (root_c / "c.txt").write_bytes(b"file-c!!\n")

            station_cfg_path = data / "config.json"
            station_cfg_path.write_bytes(
                (json.dumps({"tools": {"access": "full", "computer": True, "other": 11}}) + "\n").encode("utf-8")
            )

            if is_pion:
                pion = PionRunHarness(host_bin, data, tmp / "app", rescan_ms=60)
                pion.start()
            else:
                node_h = NodeInstancesHarness(
                    node_bin, repo_root, inst_dir, tmp / "home", mesh_native, station_data_dir=data
                )
                node_h.start()

            st_a = inst_dir / "a.json.status.json"
            st_b = inst_dir / "b.json.status.json"
            st_c = inst_dir / "c.json.status.json"
            write_atomic_json(
                inst_dir / "a.json",
                build_desktop_instance_json("ws-a", srv_a.url, "tok-a", str(root_a), str(idx_root), scope="", device=True),
            )
            write_atomic_json(
                inst_dir / "b.json",
                build_desktop_instance_json("ws-b", srv_b.url, "tok-b", str(root_b), str(idx_root), scope="", device=True),
            )
            write_atomic_json(
                inst_dir / "c.json",
                build_desktop_instance_json("ws-c", srv_c.url, "tok-c", str(root_c), str(idx_root), scope="", device=False),
            )

            ca = srv_a.wait_conn(timeout=10.0)
            cb = srv_b.wait_conn(timeout=10.0)
            cc = srv_c.wait_conn(timeout=10.0)

            for conn, tag, exp_dev in ((ca, "a", True), (cb, "b", True), (cc, "c", False)):
                meta = conn.recv_json(timeout=8.0, skip_types=("heartbeat",))
                assert meta.get("type") == "metadata", meta
                assert meta["capabilities"].get("scope") == "", meta
                if exp_dev:
                    assert meta["capabilities"].get("access") == "full", meta
                conn.send_json(
                    {
                        "type": "connected",
                        "connector_run_id": f"run-s3b10-{tag}",
                        "device_id": f"dev-s3b10-{tag}",
                        "connector_id": f"conn-s3b10-{tag}",
                        "owner_user_id": "usr_concurrent_owner",
                        "connection_generation": 1,
                        "binary_streams": True,
                        "credential_renewal": True,
                    }
                )

            wait_status(st_a, lambda s: s.get("state") == "connected" and s.get("scope") == "", timeout=8.0)
            wait_status(st_b, lambda s: s.get("state") == "connected" and s.get("scope") == "", timeout=8.0)
            wait_status(st_c, lambda s: s.get("state") == "connected" and s.get("scope") == "", timeout=8.0)

            rounds_summary: List[Dict[str, Any]] = []
            num_rounds = 8
            for r in range(num_rounds):
                if r > 0:
                    # Reset cleanly to "full" on both A and B so every round races full -> {read, off}.
                    metas_rst_a, rep_rst = rpc_call_ordered(ca, f"s10-r{r}-rst", "device_access", {"access": "full"})
                    assert rep_rst.get("type") == "response" and rep_rst["result"]["access"] == "full", rep_rst
                    drain_metadata_until_converged(ca, metas_rst_a, "full", "", timeout=6.0, settle_sec=0.04)
                    drain_metadata_until_converged(cb, [], "full", "", timeout=6.0, settle_sec=0.04)

                req_a, req_b = ("read", "off") if r % 2 == 0 else ("off", "read")
                id_a = f"s10-r{r}-a-{req_a}"
                id_b = f"s10-r{r}-b-{req_b}"

                # Fire BOTH RPCs concurrently without waiting for either response!
                ca.send_json({"id": id_a, "type": "request", "method": "device_access", "params": {"access": req_a}})
                cb.send_json({"id": id_b, "type": "request", "method": "device_access", "params": {"access": req_b}})

                metas_a, rep_a = wait_reply_and_collect_metas(ca, id_a, timeout=8.0)
                metas_b, rep_b = wait_reply_and_collect_metas(cb, id_b, timeout=8.0)
                assert rep_a.get("type") == "response" and rep_a["result"]["access"] == req_a, rep_a
                assert rep_b.get("type") == "response" and rep_b["result"]["access"] == req_b, rep_b

                disk_cfg = json.loads(station_cfg_path.read_text(encoding="utf-8"))
                disk_access = disk_cfg["tools"]["access"]
                assert disk_access in ("read", "off"), f"round {r}: unexpected disk access {disk_cfg!r}"
                assert disk_cfg["tools"].get("other") == 11, disk_cfg

                # BOTH A and B MUST converge their LAST wire metadata to `disk_access`!
                final_metas_a = drain_metadata_until_converged(
                    ca, metas_a, disk_access, "local_file_read", timeout=5.0, settle_sec=0.06
                )
                final_metas_b = drain_metadata_until_converged(
                    cb, metas_b, disk_access, "local_file_read", timeout=5.0, settle_sec=0.06
                )
                assert final_metas_a[-1]["capabilities"].get("access") == disk_access, final_metas_a[-1]
                assert final_metas_b[-1]["capabilities"].get("access") == disk_access, final_metas_b[-1]

                wait_status(st_a, lambda s: s.get("state") == "connected" and s.get("scope") == "local_file_read", timeout=5.0)
                wait_status(st_b, lambda s: s.get("state") == "connected" and s.get("scope") == "local_file_read", timeout=5.0)

                # Live `stat` on BOTH A and B MUST match `disk_access`!
                _, stat_a = rpc_call_ordered(ca, f"s10-r{r}-stat-a", "stat", {"path": "a.txt"})
                _, stat_b = rpc_call_ordered(cb, f"s10-r{r}-stat-b", "stat", {"path": "b.txt"})
                if disk_access == "read":
                    assert stat_a.get("type") == "response" and stat_a["result"]["size"] == 7, (r, disk_access, stat_a)
                    assert stat_b.get("type") == "response" and stat_b["result"]["size"] == 8, (r, disk_access, stat_b)
                else:
                    assert stat_a.get("type") == "error" and "not permitted for a local_file_read station" in str(
                        stat_a.get("error", "")
                    ), (r, disk_access, stat_a)
                    assert stat_b.get("type") == "error" and "not permitted for a local_file_read station" in str(
                        stat_b.get("error", "")
                    ), (r, disk_access, stat_b)

                # Non-device C stays isolated and keeps full write access & scope="".
                _, write_c = rpc_call_ordered(cc, f"s10-r{r}-write-c", "write", {"path": f"c_{r}.txt", "content": "ok\n"})
                assert write_c.get("type") == "response" and write_c["result"] == {"size": 3}, write_c
                st_c_now = json.loads(st_c.read_text(encoding="utf-8"))
                assert st_c_now.get("scope") == "", st_c_now

                rounds_summary.append(
                    {
                        "round": r,
                        "req_a": req_a,
                        "req_b": req_b,
                        "converged": disk_access,
                        "a_metas": len(final_metas_a),
                        "b_metas": len(final_metas_b),
                    }
                )

            conn_counts = [len(srv_a._conns), len(srv_b._conns), len(srv_c._conns)]
            assert conn_counts == [1, 1, 1], f"expected [1,1,1] connections, got {conn_counts}"

            rc = pion.stop_with_op("stop") if pion is not None else node_h.stop()  # type: ignore[union-attr]
            assert rc == 0, f"stop rc={rc}"
            out[eng] = {
                "rounds": num_rounds,
                "conn_counts": conn_counts,
                "rounds_summary": rounds_summary,
                "exit_code": rc,
            }
        finally:
            if pion is not None:
                pion.close()
            if node_h is not None:
                node_h.stop()
            srv_a.close()
            srv_b.close()
            srv_c.close()
            shutil.rmtree(tmp, ignore_errors=True)

    if run_node:
        assert out["pion"]["rounds"] == out["node"]["rounds"] == 8
        assert out["pion"]["conn_counts"] == out["node"]["conn_counts"] == [1, 1, 1]
    return out


def run_s3b_11(host_bin: str, node_bin: str, repo_root: Path, run_node: bool, mesh_native: str) -> Dict[str, Any]:
    """Astra R4 P1 regression: when `<data>` is read-only (0555 on POSIX non-root) so `<data>/config.json`
    cannot be updated, a disk `a.json` hot-update changing `scope` + `token` MUST NOT mutate live
    `RuntimeScopeState`, emit fake `read` metadata to A or B, or alter `*.status.json`, while STILL
    delivering same-batch `token` renewal and keeping live `write`/`stat` aligned with `config.json`."""
    can_chmod_ro = (not IS_WINDOWS) and hasattr(os, "geteuid") and os.geteuid() != 0
    if not can_chmod_ro:
        return {"skipped_readonly_chmod": True, "reason": "requires POSIX non-root for chmod 0555"}

    out: Dict[str, Any] = {}
    engines = [("pion", True)] + ([("node", False)] if run_node else [])
    for eng, is_pion in engines:
        tmp = Path(tempfile.mkdtemp(prefix=f"s3b-11-{eng}-"))
        srv_a = FakeSalixServer()
        srv_b = FakeSalixServer()
        pion: Optional[PionRunHarness] = None
        node_h: Optional[NodeInstancesHarness] = None
        data = tmp / "data"
        try:
            inst_dir = data / "connector" / "instances"
            idx_root = tmp / "index"
            root_a = tmp / "ws_a"
            root_b = tmp / "ws_b"
            for d in (data, idx_root, root_a, root_b):
                d.mkdir(parents=True, exist_ok=True)
            (root_a / "a.txt").write_bytes(b"file-a\n")
            (root_b / "b.txt").write_bytes(b"file-b!\n")

            station_cfg_path = data / "config.json"
            station_cfg_path.write_bytes(
                (json.dumps({"tools": {"access": "full", "computer": True, "other": 11}}) + "\n").encode("utf-8")
            )

            if is_pion:
                pion = PionRunHarness(host_bin, data, tmp / "app", rescan_ms=60)
                pion.start()
            else:
                node_h = NodeInstancesHarness(
                    node_bin, repo_root, inst_dir, tmp / "home", mesh_native, station_data_dir=data
                )
                node_h.start()

            st_a = inst_dir / "a.json.status.json"
            st_b = inst_dir / "b.json.status.json"
            write_atomic_json(
                inst_dir / "a.json",
                build_desktop_instance_json("ws-a", srv_a.url, "tok-a-1", str(root_a), str(idx_root), scope="", device=True),
            )
            write_atomic_json(
                inst_dir / "b.json",
                build_desktop_instance_json("ws-b", srv_b.url, "tok-b-1", str(root_b), str(idx_root), scope="", device=True),
            )

            ca = srv_a.wait_conn(timeout=10.0)
            cb = srv_b.wait_conn(timeout=10.0)
            for conn, tag in ((ca, "a"), (cb, "b")):
                meta = conn.recv_json(timeout=8.0, skip_types=("heartbeat",))
                assert meta.get("type") == "metadata" and meta["capabilities"].get("access") == "full", meta
                conn.send_json(
                    {
                        "type": "connected",
                        "connector_run_id": f"run-s3b11-{tag}",
                        "device_id": f"dev-s3b11-{tag}",
                        "connector_id": f"conn-s3b11-{tag}",
                        "owner_user_id": "usr_ro_owner",
                        "connection_generation": 1,
                        "binary_streams": True,
                        "credential_renewal": True,
                    }
                )
            wait_status(st_a, lambda s: s.get("state") == "connected" and s.get("scope") == "", timeout=8.0)
            wait_status(st_b, lambda s: s.get("state") == "connected" and s.get("scope") == "", timeout=8.0)

            # Drain any Node post-connect probe metadata before making <data> read-only.
            time.sleep(0.15)
            for conn in (ca, cb):
                while True:
                    try:
                        conn.inbox.get_nowait()
                    except queue.Empty:
                        break

            # Make <data> read-only (0555) so atomic rewrite of <data>/config.json MUST fail with EACCES,
            # while <data>/connector/instances remains writable (0700) for rewriting a.json!
            os.chmod(data, 0o555)
            try:
                write_atomic_json(
                    inst_dir / "a.json",
                    build_desktop_instance_json(
                        "ws-a", srv_a.url, "tok-a-2", str(root_a), str(idx_root), scope="local_file_read", device=True
                    ),
                )
                # Same-batch token renewal MUST still be delivered!
                renew_req = ca.recv_json(timeout=8.0, skip_types=("heartbeat", "metadata"))
                assert renew_req.get("method") == "connector_credential_renew" and renew_req["params"]["token"] == "tok-a-2", renew_req
                ca.send_json({"id": renew_req["id"], "type": "response", "result": {"ok": True}})

                # Wait briefly and verify NEITHER A NOR B emitted fake `read` metadata, BOTH keep live `full`
                # write access, BOTH `*.status.json` stay `scope == ""`, and `config.json` stays `full`.
                time.sleep(0.25)
                metas_a_w, rep_a_w = rpc_call_ordered(ca, "s11-a-write", "write", {"path": "a_ok.txt", "content": "ok\n"})
                metas_b_w, rep_b_w = rpc_call_ordered(cb, "s11-b-write", "write", {"path": "b_ok.txt", "content": "ok\n"})
                assert rep_a_w.get("type") == "response" and rep_a_w["result"] == {"size": 3}, rep_a_w
                assert rep_b_w.get("type") == "response" and rep_b_w["result"] == {"size": 3}, rep_b_w
                for m in metas_a_w + metas_b_w:
                    assert m.get("capabilities", {}).get("access") != "read", f"emitted fake read metadata on unwritable config.json: {m!r}"
                    assert m.get("capabilities", {}).get("scope") != "local_file_read", f"emitted fake local_file_read scope: {m!r}"

                st_a_now = json.loads(st_a.read_text(encoding="utf-8"))
                st_b_now = json.loads(st_b.read_text(encoding="utf-8"))
                assert st_a_now.get("scope") == "", st_a_now
                assert st_b_now.get("scope") == "", st_b_now

                disk_cfg = json.loads(station_cfg_path.read_text(encoding="utf-8"))
                assert disk_cfg["tools"]["access"] == "full" and disk_cfg["tools"]["other"] == 11, disk_cfg
            finally:
                os.chmod(data, 0o700)

            # Once <data> is writable again, a subsequent device_access RPC succeeds normally and syncs A & B!
            metas_a_rec, rep_a_rec = rpc_call_ordered(ca, "s11-recover-read", "device_access", {"access": "read"})
            assert rep_a_rec.get("type") == "response" and rep_a_rec["result"]["access"] == "read", rep_a_rec
            assert len(metas_a_rec) >= 1 and metas_a_rec[-1]["capabilities"].get("access") == "read", metas_a_rec
            wait_metadata_matching(cb, lambda m: m.get("capabilities", {}).get("access") == "read", timeout=8.0)

            rc = pion.stop_with_op("stop") if pion is not None else node_h.stop()  # type: ignore[union-attr]
            assert rc == 0, f"stop rc={rc}"
            out[eng] = {
                "token_renewed_under_ro": True,
                "a_write_under_ro": rep_a_w["result"],
                "b_write_under_ro": rep_b_w["result"],
                "disk_access_under_ro": "full",
                "recovered_to_read": True,
                "exit_code": rc,
            }
        finally:
            try:
                if data.exists():
                    os.chmod(data, 0o700)
            except OSError:
                pass
            if pion is not None:
                pion.close()
            if node_h is not None:
                node_h.stop()
            srv_a.close()
            srv_b.close()
            shutil.rmtree(tmp, ignore_errors=True)

    if run_node:
        assert out["pion"]["a_write_under_ro"] == out["node"]["a_write_under_ro"] == {"size": 3}
        assert out["pion"]["b_write_under_ro"] == out["node"]["b_write_under_ro"] == {"size": 3}
        assert out["pion"]["recovered_to_read"] == out["node"]["recovered_to_read"] is True
    return out


def main() -> int:
    parser = argparse.ArgumentParser(description="Wave S3b real-process host_main run instance supervisor parity suite")
    parser.add_argument("--host-bin", required=True, help="Path to compiled Pion host_main binary")
    parser.add_argument("--node-bin", default=os.environ.get("COMMA_STATION_NODE", "node"), help="Path to Node 24 binary")
    parser.add_argument("--repo-root", default=str(Path(__file__).resolve().parents[4]), help="Path to Cue repo root")
    parser.add_argument("--report", default="", help="Optional JSON report output path")
    parser.add_argument("--no-node", action="store_true", help="Run Pion only (skip Node reference)")
    args = parser.parse_args()

    repo_root = Path(args.repo_root).resolve()
    run_node = not args.no_node
    mesh_native = ""
    if run_node:
        ver = subprocess.check_output([args.node_bin, "--version"], text=True).strip()
        if not ver.startswith("v24."):
            raise SystemExit(f"expected Node v24.x, got {ver}")
        mesh_native = resolve_mesh_native(args.node_bin, repo_root)

    scenario_runners: List[Tuple[str, Callable[..., Dict[str, Any]]]] = [
        ("S3B-01-single-instance-boot-status-stat", run_s3b_01),
        ("S3B-02-multi-workspace-parallel-3", run_s3b_02),
        ("S3B-03-bad-json-and-delete-isolation", run_s3b_03),
        ("S3B-04-inplace-hot-update-proxy-token-scope", run_s3b_04),
        ("S3B-05-restart-on-server-or-name-change", run_s3b_05),
        ("S3B-06-stop-and-handover-graceful-shutdown", run_s3b_06),
        ("S3B-07-combined-token-scope-proxy-redial", run_s3b_07),
        ("S3B-08-run-s4a-device-access-and-fs", run_s3b_08),
        ("S3B-09-multi-device-shared-access", run_s3b_09),
        ("S3B-10-concurrent-read-off-convergence", run_s3b_10),
        ("S3B-11-readonly-config-preserves-scope-and-token", run_s3b_11),
    ]

    report: Dict[str, Any] = {
        "os": platform.system(),
        "arch": platform.machine(),
        "host_bin": args.host_bin,
        "node_enabled": run_node,
        "total_scenarios": len(scenario_runners),
        "passed_scenarios": 0,
        "failed_scenarios": 0,
        "scenarios": {},
    }

    # Execute EVERY scenario to completion and record all results + failures without early exit.
    suite_t0 = time.monotonic()
    for name, fn in scenario_runners:
        t0 = time.monotonic()
        try:
            details = fn(args.host_bin, args.node_bin, repo_root, run_node, mesh_native)
            elapsed_ms = (time.monotonic() - t0) * 1000.0
            report["scenarios"][name] = {
                "passed": True,
                "elapsed_ms": int(elapsed_ms),
                "duration_ms": round(elapsed_ms, 1),
                **details,
            }
            report["passed_scenarios"] += 1
        except Exception as exc:
            elapsed_ms = (time.monotonic() - t0) * 1000.0
            report["scenarios"][name] = {
                "passed": False,
                "elapsed_ms": int(elapsed_ms),
                "duration_ms": round(elapsed_ms, 1),
                "error": f"{type(exc).__name__}: {exc}",
                "traceback": traceback.format_exc(),
            }
            report["failed_scenarios"] += 1

    report["duration_ms"] = round((time.monotonic() - suite_t0) * 1000.0, 1)
    report["passed"] = report["failed_scenarios"] == 0 and report["passed_scenarios"] == len(REQUIRED_SCENARIOS)
    text = json.dumps(report, indent=2) + "\n"
    if args.report:
        Path(args.report).parent.mkdir(parents=True, exist_ok=True)
        Path(args.report).write_bytes(text.encode("utf-8"))
    print(text, end="")
    return 0 if report["passed"] else 1


if __name__ == "__main__":
    sys.exit(main())
