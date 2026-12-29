"""Small, static Windows UI fixtures on the desktop smoke server. No live account."""
from contextlib import contextmanager
import json
from pathlib import Path
import sqlite3
import struct
import sys
import threading
import time
from urllib.parse import parse_qs, urlsplit
import wave
import zlib

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
import stub_api as stub  # noqa: E402

GROUP = "/v1/comma/groups/g_1"
WORKSPACE = "/v1/comma/workspaces/ws_1"
TASKS = GROUP + "/conversations"
TEXT = {
    "models": "Inspect the model picker on this task.",
    "markup": """:::note
Harbor note
:::

:::warning
Beacon warning
:::

| City | Count |
| Oslo | 17 |
| Lima | 29 |

https://example.com/harbor
---
Second bubble""",
    "code": """```python
def harbor_count(berths):
    return max(17, len(berths))  # tide
```

```rust
fn beacon() -> &'static str {
    "north"
}
```""",
    "math": r"""Inline $a^2+b^2=c^2$ and an equation

$$
\frac{1}{2}+\frac{1}{3}=\frac{5}{6}
$$

Ticket $19.50 and `echo $HOME`""",
}
# New Task reads the workspace allowlist. Switch model only displays models with a usable
# profile and route. There is no endpoint or credential, and the drill never confirms a switch.
MODELS = [{"id": "vm-" + str(i), "name": name, "vendor": "openai",
           "routes": {"fixture": {"protocol": "responses"}}}
          for i, name in enumerate(("Maple", "Birch"))]
PROFILE = {"id": "p_vm", "name": "Harbor", "source": "fixture", "credential_kind": "api_key",
           "disabled": False, "status": "active", "version": "1"}
DEVICE = {"device_id": "d_vm", "name": "Harbor desktop", "device_kind": "computer",
          "status": "connected", "allows_operations": False, "tasks_readiness": "ready",
          "task_models": {"codex": ["Juniper"]}, "screen_view": False}
IMAGES = {"landscape": (480, 180, (231, 51, 155)), "portrait": (120, 240, (22, 185, 151)),
          "small": (36, 24, (244, 160, 29))}
NAMES = ["models", "docs", "markup", "math", "code", *IMAGES]
REQUEST = {"id": "rq_vm", "title": "Harbor agenda", "content": "Please review the tide chart.",
           "sender": {"id": "sender_vm", "name": "Maya", "email": "maya@example.com"}, "status": "pending"}
DOCUMENT = """# Harbor report

$$
x^2
$$

<div>Amber block</div>

See the tide[^1].

[^1]: Harbor footnote

:::note
Beacon container
:::
"""
TABLE = """| Port | Tide | Boat | Mast | Crew | Fuel | Dock | Flag |
|---|---|---|---|---|---|---|---|
| Oslo | Low | Pearl | White | Four | Half | East | Gold |
| Lima | High | Shell | Green | Five | Full | West | Blue |
"""
HTML_PREVIEW = """<!doctype html>
<html lang="en">
<head><meta charset="utf-8"><title>Harbor WebView2</title></head>
<body style="margin:0;padding:24px;background:#1e88e5;color:#ffffff;font-family:Segoe UI,sans-serif;">
<h1 style="margin:0;font-size:28px;">Harbor Preview</h1>
</body>
</html>
"""


def png(width, height, rgb):
    # A broad solid field and a stripe across its centre let the driver measure the displayed bounds.
    def chunk(tag, data):
        return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag + data))

    rows = [b"\0" + bytes((255, 255, 255) if y == height // 2 else rgb) * width for y in range(height)]
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(b"".join(rows))) + chunk(b"IEND", b""))


PICTURES = {name: png(*spec) for name, spec in IMAGES.items()}


DOCUMENTS = {
    "report.md": DOCUMENT.encode(),
    "berths.md": TABLE.encode(),
    "sample.md": TEXT["code"].encode(),
    "preview.html": HTML_PREVIEW.encode(),
}


def document_mime(filename):
    return "text/html; charset=utf-8" if filename.endswith(".html") else "text/markdown"


def seed(drive, data, base):
    # Both directories are private to this launch. No session or login data is seeded.
    drive.mkdir()
    data.mkdir()
    folder = drive / "recording"
    folder.mkdir()
    audio = folder / "tide.wav"
    with wave.open(str(audio), "wb") as out:
        out.setparams((1, 2, 8000, 0, "NONE", ""))
        out.writeframes(bytes(1600))
    # Settings > Meeting > local recovery exposes Show in Drive for a queued file. A different
    # workspace keeps it pending. No microphone or meeting service is involved.
    journal = [{"account": base + ":u_smoke", "app": "test", "key": "harbor-recording", "version": 1,
                "entry": {"occurrence_id": "vm-recording", "archive_date": "2026-12-20",
                          "started_at": 1797760000000, "name": "Tide meeting"},
                "workspace": {"id": "other", "group_id": "other"}, "action": "finalize",
                "final": {"sourcePath": str(audio), "recordingId": "vm-tide", "smartSummary": False,
                          "recording": {"durationMs": 100, "channels": 1, "sampleRate": 8000,
                                        "driveFile": {"space": "comma-drive", "path": "recording/tide.wav"},
                                        "file": {"mediaType": "audio/wav", "name": audio.name,
                                                 "size": audio.stat().st_size}}}}]
    prefs = [["usageAnalyticsEnabled", "false"], ["onboardingCompletedUserIds", "u_smoke"],
             ["tasksView", "list"], ["reducedMotion", "false"]]
    db = sqlite3.connect(data / "cache.sqlite", timeout=3)
    try:
        with db:
            db.execute("CREATE TABLE kv (k TEXT PRIMARY KEY NOT NULL, v TEXT NOT NULL) WITHOUT ROWID")
            db.executemany("INSERT INTO kv VALUES (?, ?)", [("meeting-tasks", json.dumps(journal)),
                                                           ("comma.client-prefs", json.dumps(prefs))])
    finally:
        db.close()


def task(name, now):
    review = name == "models"
    return {"group_id": "g_1", "id": "vm_" + name, "title": "VM " + name.title(), "kind": "agent_task",
            "status": "needs_review" if review else "active", "updated_at": now - NAMES.index(name) * 1000,
            "archive_availability": {"allowed": review}, "run": {"place": {"kind": "salix"},
                                                                 "model": {"kind": "platform"}}}


def message(name):
    if name == "docs":
        msg = stub.msg("m_docs", 1, "agent", "")
        msg["content"] = [{"type": "file", "mime_type": document_mime(filename), "file_name": filename,
                           "size": len(content)} for filename, content in DOCUMENTS.items()]
        return msg
    if name in TEXT:
        return stub.msg("m_" + name, 1, "agent", TEXT[name])
    msg = stub.msg("m_" + name, 1, "user", "")
    msg["content"] = [{"type": "image", "mime_type": "image/png", "file_name": name + ".png",
                       "size": len(PICTURES[name])}]
    return msg


class Handler(stub.Handler):
    timeout = 8

    def route(self, method, body):
        url = urlsplit(self.path)
        path = url.path
        if method == "POST" and path == "/v1/comma/auth/email/login":
            self.count("login")
        if method == "GET" and path == "/__winvm":
            with stub.LOCK:
                return self.json(200, self.server.trace.copy())
        # Delegate sign-in and the bearer check to the regular smoke server. Added routes also
        # require the smoke account, including every attachment.
        authenticated = self.headers.get("Authorization") == "Bearer " + stub.BEARER
        if authenticated and method == "POST" and path == "/v1/comma/me/bootstrap":
            self.count("bootstrap")
        if authenticated and method == "GET":
            now = self.server.now
            if path == WORKSPACE + "/agent-models":
                return self.json(200, {"agents": {"router": {"agent_id": "r_1", "selection": {"kind": "builtin"}}},
                                       "task_model": {"selection": {"kind": "builtin"}},
                                       "task_place": {"place": {"kind": "salix"}},
                                       "cloud_task_model_ids": [m["id"] for m in MODELS]})
            if path == "/v1/comma/model-catalog":
                self.count("catalog")
                return self.json(200, {"models": MODELS, "sources": {"fixture": {"name": "Harbor"}}})
            if path == WORKSPACE + "/subscription-accounts":
                return self.json(200, {"accounts": [PROFILE], "next": ""})
            if path == WORKSPACE + "/devices":
                self.count("devices")
                return self.json(200, {"devices": [DEVICE], "cloud_vm": None, "next_cursor": None})
            if path == WORKSPACE + "/stations":
                return self.json(200, {"data": [], "stations": [], "next_cursor": None})
            if path == WORKSPACE + "/task-requests":
                self.count("inbox")
                return self.json(200, {"data": [dict(REQUEST, created_at=now)], "next_cursor": None})
            if path == WORKSPACE + "/task-requests/rq_vm":
                return self.json(200, dict(REQUEST, created_at=now))
            if path == TASKS:
                self.count("tasks")
                return self.json(200, {"data": [task(n, now) for n in NAMES], "has_more": False})
            for index, (filename, content) in enumerate(DOCUMENTS.items()):
                if path == TASKS + "/vm_docs/messages/m_docs/attachments/" + str(index):
                    self.count(filename)
                    return self.blob(document_mime(filename), content)
            for name in NAMES:
                conv = TASKS + "/vm_" + name
                if path in (conv, conv + "/messages"):
                    self.count(name)
                    after = int(parse_qs(url.query).get("after_seq", ["0"])[0])
                    messages = [] if after else [message(name)]
                    if path != conv:
                        return self.json(200, {"data": messages, "has_more": False})
                    return self.json(200, dict(task(name, now), messages=messages, after_seq=after))
                if name in PICTURES and path == conv + "/messages/m_" + name + "/attachments/0":
                    self.count(name + "_png")
                    return self.blob("image/png", PICTURES[name])
        return super().route(method, body)

    def blob(self, mime, content):
        self.send_response(200)
        self.send_header("Content-Type", mime)
        self.send_header("Content-Length", str(len(content)))
        self.end_headers()
        self.wfile.write(content)

    def count(self, key):
        with stub.LOCK:
            trace = self.server.trace
            trace[key] = trace.get(key, 0) + 1


@contextmanager
def serve(drive, data):
    with stub._LoopbackServer(("127.0.0.1", 0), Handler) as server:
        base = f"http://127.0.0.1:{server.server_port}"
        seed(drive, data, base)
        server.trace = {}
        server.now = int(time.time() * 1000)
        server.daemon_threads = True
        server.timeout = 0.25
        stop = threading.Event()

        def listen():
            deadline = time.monotonic() + 810
            while not stop.is_set() and time.monotonic() < deadline:
                server.handle_request()

        worker = threading.Thread(target=listen, daemon=True)
        worker.start()
        try:
            yield base, server.trace
        finally:
            stop.set()
            worker.join(timeout=2)


if __name__ == "__main__":
    # Phase 2 supplies two new directories and keeps the input pipe open for the life of the window.
    _, drive_dir, data_dir = sys.argv
    with serve(Path(drive_dir), Path(data_dir)) as (url, _):
        print(f"PORT {urlsplit(url).port}", flush=True)
        sys.stdin.buffer.read(1)
