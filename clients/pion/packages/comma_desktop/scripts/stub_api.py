#!/usr/bin/env python3
"""A scripted Comma API on 127.0.0.1 for `comma_desktop --smoke-test` (the same script as comma_net's loopback E2E).

Usage: stub_api.py [port]   (0 or none: a free port; the first line printed is `PORT <n>`)

Signs in lin@example.com with code 424242, serves one workspace and four Tasks (a fifth on the list's next page), two of
them with chats, read as the server lets a Task be read: its detail (`GET .../conversations/<id>[?after_seq=]`), then its
Tasks' list stream said for it (`.../conversations/events?wait=..&conversation_id=<id>`; `/events` is a user chat's
alone: a Task's `/events` is refused with 409 `unsupported_for_kind`, as the server does, and counted). cnv_1's reply
lands with its detail read again once its stream says it changed; cnv_2's stream is held open forever and only the
client can end it: each connection is noted (`GET /__stub/conns` answers `{"now_ms", "conns": [{"id", "open_ms",
"close_ms"}]}`, this process's monotonic ms, 0 still open) and says its number in a participant snapshot (`conn_<n>`), which only the open conversation
shows, so the client tells its read from the Worker feed's on the same path. Also Home's Router chat (r_1; its reply
to "plan my week" streams as a draft that grows, then the message), the hosted Drive (one Markdown file), the Plugins catalog (installing GitHub waits on a
sign-in page), an Agent's requests stream held open per chat, and one Mini App (Standup Board: its list, its open
through the Workspace's access path, its Version's bundle as a real ustar archive, its app storage). `GET /__stub/hold`
also says what reached the server: the Router chat's message, the list's next page, the file read, the install, the
app opened, its bundle read and its storage written. No outside network, no real account.
"""

import base64
import io
import tarfile

import json
import os
import socketserver
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer


# The update feed's signature for each platform's manifest, made once: by the test key whose seed is 32 bytes of 0x31
# (smoke.pion pins its public half), over update_feed's `release`. No build pins that key.
FEED_SIGNATURES = {
    "comma-desktop-macos-arm64": "uLH9BF7/n06rpmk5jvCgdaVuSnKWVJXP7/3EOuVNYppYb4nGLfOxQlHdM8JrPIxAiem8TeQqcmH3Z8JUKPKQBw==",
    "comma-desktop-windows-x64": "hPv8rPQsQ7UbzktY6EdhnXqobbH7qdaz6BeA5oTR6HHUHGUxCQI9Xnl36OaTiMfcV8NBN5g9YhbpXqmezdkpBg==",
    "comma-desktop-linux-x64": "ugKnFxT/ioBwKkub9ZfgTwfOQGcUcTtU1lwb9T6xBPVmr4q8tcwvpMRKFI89LdoEy1vzgrz3tj9cBM312UIwDg==",
}


def update_feed(kind, name):
    """`feed.json`: a signed manifest. `bad-feed.json`: its digest is not the signed one. `unsigned-feed.json`: no envelope."""
    release = {"version": "2.4.0", "file": "comma-fixture.zip", "size": 1024, "sha256": "a" * 64}
    payload = json.dumps({**release, "kind": kind, "channel": "staging", "build": 240}).encode()
    feed = {**release, "versionCode": 240}
    if name != "unsigned-feed.json":
        feed["signed"] = {"key": "24aa2a5589edcb57", "release": base64.b64encode(payload).decode(), "signature": FEED_SIGNATURES[kind]}
    if name == "bad-feed.json":
        feed["sha256"] = "b" * 64
    return feed


class _LoopbackServer(ThreadingHTTPServer):
    """Avoid `HTTPServer.server_bind`'s blocking `socket.getfqdn('127.0.0.1')` on macOS runners.

    The listen backlog is the app's burst at sign-in, not `socketserver`'s 5: macOS refuses a connect past a full
    backlog (Linux keeps retrying it), so a request there failed as a network error before the stub saw it.
    """

    request_queue_size = 128

    def server_bind(self):
        socketserver.TCPServer.server_bind(self)
        host, port = self.server_address[:2]
        self.server_name = host
        self.server_port = port

BEARER = "bearer-smoke-5d1c"
DELAY_S = int(os.environ.get("STUB_DELAY_MS") or 0) / 1000
# (drills: any bearer taken, as for an account the app took over; Task Files in N pages of M, each late by D ms)
ANY_BEARER = os.environ.get("STUB_ANY_BEARER") == "1"
TF_PAGES = int(os.environ.get("STUB_TASK_FILES_PAGES") or 0)
TF_PER_PAGE = int(os.environ.get("STUB_TASK_FILES_PER_PAGE") or 0)
TF_DELAY_S = int(os.environ.get("STUB_TASK_FILES_DELAY_MS") or 0) / 1000
def mono_ms():
    """This process's monotonic ms, at least 1 (0 is a connection still open): connections' times and `now_ms` are
    read on it alone, never against the client's clock."""
    return max(1, time.monotonic_ns() // 1_000_000)


STATE = {"sent": 0, "said": False, "reread": False, "conns": [], "task_events": 0, "home_replied": False,
         "requests": [], "logout": False, "activity_posts": 0,
         "home_message": "", "next_page": False, "file_read": False, "installed": False,
         "app_opened": "", "bundle_read": False, "app_storage": {}, "task_file_pages": 0}
AUTH_PAGE = "https://example.com/oauth/github"


def plugin(pid, name, installed):
    return {"id": pid, "name": name, "summary": name + " for Comma", "category": "plugins_category_integrations",
            "installed": installed, "locked": False, "mcps": [], "skills": []}
LOCK = threading.Lock()

BOARD = {"id": "a_board", "slug": "standup", "workspace_id": "ws_1", "name": "Standup Board", "description": "Daily notes",
         "visibility": "workspace", "status": "active", "live_version": 1, "latest_version": 1,
         "capabilities": ["identity.basic", "web.search"], "grants": ["identity.basic"], "storage": ["app", "device"],
         "has_backend": False}


def bundle():
    """The board's Version 1 as the server serves it: an uncompressed ustar archive of its dist/."""
    out = io.BytesIO()
    with tarfile.open(fileobj=out, mode="w", format=tarfile.USTAR_FORMAT) as tar:
        for name, text in [("index.html", "<!doctype html><html><head><title>Standup Board</title></head>"
                                          "<body><ul id=notes></ul><script src=app.js></script></body></html>"),
                           ("app.js", "comma.storage.app.get('notes').then((n)=>console.log(n));")]:
            data = text.encode()
            info = tarfile.TarInfo(name)
            info.size = len(data)
            tar.addfile(info, io.BytesIO(data))
    return out.getvalue()


def msg(mid, seq, actor, text, crid=""):
    m = {"message_id": mid, "seq": seq, "kind": "message", "actor_type": actor,
         "content": [{"type": "text", "text": text}]}
    if crid:
        m["client_request_id"] = crid
    return m


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def body(self):
        n = int(self.headers.get("content-length") or 0)
        return self.rfile.read(n).decode() if n else ""

    def json(self, status, obj):
        data = json.dumps(obj).encode()
        self.send_response(status)
        self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(data)))
        self.send_header("connection", "close")
        self.cors()
        self.end_headers()
        self.wfile.write(data)
        self.close_connection = True

    def raw(self, status, ctype, text):
        data = text.encode()
        self.send_response(status)
        self.send_header("content-type", ctype)
        self.send_header("content-length", str(len(data)))
        self.send_header("connection", "close")
        self.cors()
        self.end_headers()
        self.wfile.write(data)
        self.close_connection = True

    def hold(self):
        while self.rfile.read(1):
            pass
        self.close_connection = True

    def stream_head(self):
        if DELAY_S:
            time.sleep(DELAY_S)
        self.send_response(200)
        self.send_header("content-type", "text/event-stream")
        self.send_header("transfer-encoding", "chunked")
        self.cors()
        self.end_headers()

    def chunk(self, text):
        # (`STUB_DELAY_MS`: each stream's piece late, as a loaded machine sends it, to drill the client slow)
        if DELAY_S:
            time.sleep(DELAY_S)
        data = text.encode()
        self.wfile.write(b"%x\r\n" % len(data) + data + b"\r\n")
        self.wfile.flush()

    def end_stream(self):
        self.wfile.write(b"0\r\n\r\n")
        self.wfile.flush()
        self.close_connection = True

    # The browser app (comma_web `?api=`) calls from its own origin: any origin may, with the bearer.
    def cors(self):
        self.send_header("access-control-allow-origin", self.headers.get("origin") or "*")
        self.send_header("access-control-expose-headers", "*")

    def do_OPTIONS(self):
        self.send_response(204)
        self.send_header("access-control-allow-methods", "GET, POST, DELETE")
        self.send_header("access-control-allow-headers", self.headers.get("access-control-request-headers") or "*")
        self.send_header("access-control-max-age", "600")
        self.send_header("content-length", "0")
        self.send_header("connection", "close")
        self.cors()
        self.end_headers()
        self.close_connection = True

    def do_GET(self):
        self.route("GET", "")

    def do_POST(self):
        self.route("POST", self.body())

    def do_DELETE(self):
        self.route("DELETE", "")

    def do_PUT(self):
        self.route("PUT", self.body())

    def route(self, method, body):
        t = self.path
        auth = self.headers.get("authorization") or ""
        with LOCK:
            STATE["requests"].append(f"{method} {t} auth={'bearer' if auth else '-'}")
        if os.environ.get("STUB_VERBOSE"):
            print(f"{method} {t} {body[:200]}", file=sys.stderr, flush=True)
        if t == "/__stub/conns":
            with LOCK:
                return self.json(200, {"now_ms": mono_ms(), "conns": list(STATE["conns"])})
        if t.startswith("/__stub/") and t.endswith("feed.json"):
            _, _, kind, name = t.split("/")
            return self.json(200, update_feed(kind, name))
        if t == "/__stub/hold":
            return self.json(200, {"task_events": STATE["task_events"], "logout": STATE["logout"], "reread": STATE["reread"],
                                   "requests": len(STATE["requests"]), "home_message": STATE["home_message"],
                                   "next_page": STATE["next_page"], "file_read": STATE["file_read"],
                                   "installed": STATE["installed"], "app_opened": STATE["app_opened"],
                                   "bundle_read": STATE["bundle_read"], "app_storage": STATE["app_storage"],
                                   "task_file_pages": STATE["task_file_pages"],
                                   "activity_posts": STATE["activity_posts"]})
        if t.startswith("/v1/comma/auth/") and self.headers.get("x-comma-session-transport") != "bearer":
            return self.json(400, {"error": "invalid_session_transport"})
        product = t.startswith("/v1/comma/") and not t.startswith("/v1/comma/auth/")
        if product:
            if auth != "Bearer " + BEARER and not (ANY_BEARER and auth.startswith("Bearer ")):
                if os.environ.get("STUB_VERBOSE"):
                    print(f"AUTH_401 {method} {t}", file=sys.stderr, flush=True)
                return self.json(401, {"error": "unauthorized"})
            if os.environ.get("STUB_VERBOSE"):
                print(f"AUTH_OK {method} {t}", file=sys.stderr, flush=True)
        if t == "/v1/comma/auth/email/login":
            return self.json(200, {"challenge_id": "ch_smoke", "expires_in": 600})
        if t == "/v1/comma/auth/email/verify":
            if '"code":"424242"' in body:
                return self.json(200, {"expires_at": 2000000000, "session_id": "s_smoke", "token": BEARER,
                                       "user": {"id": "u_smoke", "email": "lin@example.com"}})
            return self.json(400, {"error": "invalid_verification_code"})
        if t == "/v1/comma/auth/session/activity" and method == "POST":
            with LOCK:
                STATE["activity_posts"] += 1
            return self.json(200, {"ok": True})
        if t == "/v1/comma/auth/logout":
            STATE["logout"] = auth == "Bearer " + BEARER
            return self.json(200, {"signed_out": True})
        if t == "/v1/comma/me/profile":
            return self.json(200, {"id": "u_smoke", "email": "lin@example.com", "name": "Lin"})
        if t == "/v1/comma/workspaces":
            return self.json(200, {"data": [{"group_id": "g_1", "id": "ws_1", "name": "Lin"}]})
        if t == "/v1/comma/me/bootstrap":
            return self.json(200, {"status": "ready", "workspace": {"group_id": "g_1", "id": "ws_1", "name": "Lin"}})
        if t.startswith("/v1/comma/groups/g_1/conversations?archive=include") and "cursor=cur_2" in t:
            STATE["next_page"] = True
            return self.json(200, {"data": [
                {"group_id": "g_1", "id": "t_more", "kind": "agent_task", "status": "active", "title": "Older", "updated_at": 1},
            ]})
        if t.startswith("/v1/comma/groups/g_1/conversations?archive=include"):
            return self.json(200, {"has_more": True, "next_cursor": "cur_2", "data": [
                {"group_id": "g_1", "id": "t_1", "kind": "agent_task", "status": "needs_review", "title": "Review", "updated_at": 5},
                {"group_id": "g_1", "id": "t_2", "kind": "agent_task", "status": "active", "title": "Draft", "updated_at": 4},
                {"group_id": "g_1", "id": "cnv_1", "kind": "agent_task", "status": "active", "title": "Chat", "updated_at": 3},
                {"group_id": "g_1", "id": "cnv_2", "kind": "agent_task", "status": "active", "title": "Hold", "updated_at": 2},
            ]})
        # Home's Router chat: resolved, nothing unread, its history empty; a message sent is noted.
        if t == "/v1/comma/groups/g_1/assistant-chat":
            return self.json(200, {"group_id": "g_1", "id": "r_1", "title": "Comma", "status": "active", "kind": "user_chat"})
        if t.startswith("/v1/comma/groups/g_1/router-notifications"):
            return self.json(200, {"conversation_id": "r_1", "unread_count": 0, "latest_message_id": None, "latest_seq": 0})
        if t.startswith("/v1/comma/groups/g_1/conversations/r_1/messages?limit="):
            return self.json(200, {"data": []})
        if method == "POST" and t.startswith("/v1/comma/groups/g_1/conversations/r_1/messages"):
            sent = json.loads(body)
            STATE["home_message"] = (sent.get("message") or {}).get("text", "")
            return self.json(200, {"group_id": "g_1", "id": "r_1", "title": "Comma", "status": "active",
                                   "kind": "user_chat", "accepted_message_id": "h1",
                                   "messages": [msg("h1", 1, "user", STATE["home_message"], sent.get("client_request_id", ""))]})
        # Home's Router chat streams its reply: a draft that grows, then the reply itself (`message_created`), read by
        # the next connection's snapshot as the canonical message that replaces the draft. Decided by the connection's
        # cursor alone: any connection that has not seen the reply streams it again until one was written whole.
        if t.startswith("/v1/comma/groups/g_1/conversations/r_1/events"):
            after = int(t.split("after_seq=")[1].split("&")[0]) if "after_seq=" in t else 0
            self.stream_head()
            if STATE["home_message"] == "plan my week" and not STATE["home_replied"] and after < 2:
                self.chunk('event: snapshot\ndata: {"type":"snapshot","after_seq":%d,"messages":[]}\n\n' % after)
                time.sleep(0.15)
                self.chunk('event: message_draft_started\ndata: {"type":"message_draft_started","draft_id":"hd1",'
                           '"response_key":"hk1","revision":0,"source_message_ids":["h1"],"text":"Here"}\n\n')
                time.sleep(0.15)
                self.chunk('event: message_draft_delta\ndata: {"type":"message_draft_delta","draft_id":"hd1",'
                           '"response_key":"hk1","revision":1,"delta":" is your week","source_message_ids":["h1"],'
                           '"text":"Here is your week"}\n\n')
                time.sleep(0.15)
                self.chunk('event: message_created\ndata: {"type":"message_created","role":"assistant","message_id":"h2"}\n\n')
                STATE["home_replied"] = True
            else:
                rows = [msg("h2", 2, "agent", "Here is your week")] if STATE["home_replied"] else []
                self.chunk('data: ' + json.dumps({"type": "snapshot", "messages": [r for r in rows if r["seq"] > after]}) + '\n\n')
                time.sleep(0.2)
            return self.end_stream()
        # An Agent's requests in a chat: none, the stream held until the client lets it go.
        if "/requests/events" in t:
            try:
                self.stream_head()
                self.chunk('event: snapshot\ndata: {"data":[]}\n\n')
                self.hold()
            except OSError:
                self.close_connection = True
            return None
        # The hosted Drive: one Markdown file; no Task files.
        if t == "/v1/comma/groups/g_1/drive/tree":
            return self.json(200, {"entries": [{"path": "notes.md", "name": "notes.md", "kind": "file", "size": 8,
                                                "modified_at": 7}]})
        if t.startswith("/v1/comma/groups/g_1/task-files"):
            if not TF_PAGES:
                return self.json(200, {"data": [], "next_cursor": None})
            page = int(t.split("cursor=tf_", 1)[1].split("&", 1)[0]) if "cursor=tf_" in t else 0
            time.sleep(TF_DELAY_S)
            with LOCK:
                STATE["task_file_pages"] += 1
            rows = [{"conversation_id": "t_1", "task_title": "Review", "message_id": "m_%d_%d" % (page, i),
                     "seq": page * TF_PER_PAGE + i + 1, "index": 0, "type": "file",
                     "file_name": "report-%d-%d.txt" % (page, i), "mime_type": "text/plain", "size": 10,
                     "created_at": 1700000000 + page * TF_PER_PAGE + i} for i in range(TF_PER_PAGE)]
            more = "tf_%d" % (page + 1) if page + 1 < TF_PAGES else None
            return self.json(200, {"data": rows, "next_cursor": more})
        if t == "/v1/comma/groups/g_1/drive/file?path=notes.md":
            STATE["file_read"] = True
            return self.raw(200, "text/markdown", "# Notes\n")
        # Plugins: GitHub not added (its install waits on a sign-in page), Linear added; no MCP server or channel.
        if t == "/v1/comma/workspaces/ws_1/plugins" and method == "GET":
            return self.json(200, {"data": [plugin("github", "GitHub", STATE["installed"]), plugin("linear", "Linear", True)]})
        if t == "/v1/comma/workspaces/ws_1/plugins/github/install" and method == "POST":
            STATE["installed"] = True
            return self.json(200, {"plugin": plugin("github", "GitHub", True),
                                   "authorization": {"authorizationUrl": AUTH_PAGE, "state": "st"}})
        if t == "/v1/comma/workspaces/ws_1/mcp-servers":
            return self.json(200, {"servers": []})
        if t == "/v1/comma/workspaces/ws_1/integrations/wechat":
            return self.json(200, {"connection": None, "pending": None})
        if t == "/v1/comma/workspaces/ws_1/integrations/signal":
            return self.json(200, {"bindings": [], "pending_claims": []})
        # Mini Apps: the Standup Board, opened through the Workspace's access path, its bundle and its app storage.
        if t == "/v1/comma/workspaces/ws_1/apps" and method == "GET":
            return self.json(200, {"data": [BOARD]})
        if t == "/v1/comma/apps/a_board/open" and method == "POST":
            STATE["app_opened"] = self.headers.get("x-comma-app-via") or ""
            return self.json(200, {"app": BOARD, "version": 1, "digest": "sha256:board-1",
                                   "viewer": {"id": "u_smoke", "name": "Lin"}})
        if t == "/v1/comma/workspaces/ws_1/apps/a_board/versions/1/bundle":
            STATE["bundle_read"] = True
            data = bundle()
            self.send_response(200)
            self.send_header("content-type", "application/x-tar")
            self.send_header("content-length", str(len(data)))
            self.send_header("connection", "close")
            self.end_headers()
            self.wfile.write(data)
            self.close_connection = True
            return None
        if t.startswith("/v1/comma/apps/a_board/storage/app/"):
            key = t.rsplit("/", 1)[1]
            if self.headers.get("x-comma-app-via") != "workspace/ws_1":
                return self.json(403, {"error": "not_granted"})
            kept = STATE["app_storage"].get(key)
            if method == "PUT":
                value = json.loads(body).get("value")
                version = (kept or {}).get("version", 0) + 1
                STATE["app_storage"][key] = {"value": value, "version": version}
                return self.json(200, {"key": key, "value": value, "version": version})
            if kept is None:
                return self.json(404, {"error": "not_found"})
            return self.json(200, {"key": key, "value": kept["value"], "version": kept["version"]})
        # A Task's detail: its messages after `after_seq` (all without it); cnv_1's reply among them once it was sent.
        for conv in ("cnv_1", "cnv_2"):
            base = "/v1/comma/groups/g_1/conversations/" + conv
            if method == "GET" and (t == base or t.startswith(base + "?after_seq=")):
                after = int(t.split("after_seq=")[1]) if "after_seq=" in t else 0
                if conv == "cnv_1":
                    rows = [msg("m1", 1, "user", "hi")]
                    # (the person's message once sent; the agent's reply once the Tasks' list stream said it changed)
                    if STATE["sent"] >= 1:
                        rows += [msg("m2", 2, "user", "hello there")]
                    if STATE["said"]:
                        rows += [msg("m3", 3, "agent", "Hello!")]
                        STATE["reread"] = True
                else:
                    rows = [msg("m9", 1, "user", "hold")]
                body = {"group_id": "g_1", "id": conv, "title": "Chat" if conv == "cnv_1" else "Hold", "status": "active",
                        "kind": "agent_task", "messages": [r for r in rows if r["seq"] > after]}
                if after:
                    body["after_seq"] = after
                return self.json(200, body)
        if t.startswith("/v1/comma/groups/g_1/conversations/cnv_1/messages?limit="):
            return self.json(200, {"data": [msg("m1", 1, "user", "hi")]})
        if t.startswith("/v1/comma/groups/g_1/conversations/cnv_2/messages?limit="):
            return self.json(200, {"data": [msg("m9", 1, "user", "hold")]})
        if method == "POST" and t.startswith("/v1/comma/groups/g_1/conversations/cnv_1/messages"):
            crid = json.loads(body).get("client_request_id", "")
            STATE["sent"] = 1
            return self.json(200, {"group_id": "g_1", "id": "cnv_1", "title": "Chat", "status": "active",
                                   "kind": "agent_task", "accepted_message_id": "m2",
                                   "messages": [msg("m2", 2, "user", "hello there", crid)]})
        # A Task has no `/events` of its own: the server refuses it (router.ex `comma_error` for `unsupported_for_kind`).
        if t.startswith("/v1/comma/groups/g_1/conversations/cnv_1/events") or t.startswith("/v1/comma/groups/g_1/conversations/cnv_2/events"):
            with LOCK:
                STATE["task_events"] += 1
            return self.json(409, {"error": "unsupported_for_kind", "code": "unsupported_for_kind", "kind": "agent_task",
                                   "operation": "events"})
        # The Tasks' list stream said for one Task: cnv_2's held open (only the client ends it); cnv_1's says it changed
        # once its message was sent.
        # cnv_2's: each connection is noted (opened, closed, wall ms) and says itself in a participant snapshot
        # (`conn_<n>`), so the client's open conversation, which alone shows it, tells which connection it reads.
        if t.startswith("/v1/comma/groups/g_1/conversations/events") and "conversation_id=cnv_2" in t:
            with LOCK:
                conn = {"id": len(STATE["conns"]) + 1, "open_ms": mono_ms(), "close_ms": 0}
                STATE["conns"].append(conn)
            # (its close noted however it went: the client gone while the stub still writes is a close too)
            try:
                self.stream_head()
                self.chunk('event: task_participant_statuses\ndata: ' + json.dumps({
                    "type": "task_participant_statuses", "group_id": "g_1", "conversation_id": "cnv_2", "bound_worker": None,
                    "participants": [{"conversation_id": "cnv_2", "participant_id": "conn_%d" % conn["id"], "name": "Router",
                                      "actor_role": "router", "state": "stopped", "updated_at": conn["id"]}]}) + '\n\n')
                while self.rfile.read(1):
                    pass
            except OSError:
                pass
            finally:
                with LOCK:
                    conn["close_ms"] = mono_ms()
            self.close_connection = True
            return None
        if t.startswith("/v1/comma/groups/g_1/conversations/events") and "conversation_id=cnv_1" in t:
            self.stream_head()
            # (said on every connection until the client read the reply, noted once written)
            if STATE["sent"] >= 1 and not STATE["reread"]:
                self.chunk('data: {"type":"conversation_list_invalidated","group_id":"g_1","kind":"agent_task","version":"v2"}\n\n')
                STATE["said"] = True
            time.sleep(0.2)
            return self.end_stream()
        if t.startswith("/v1/comma/groups/g_1/conversations/events"):
            self.stream_head()
            time.sleep(0.2)
            return self.end_stream()
        return self.json(404, {"error": "not_found"})


def main():
    port = int(sys.argv[1]) if len(sys.argv) > 1 else 0
    srv = _LoopbackServer(("127.0.0.1", port), Handler)
    srv.daemon_threads = True
    print(f"PORT {srv.server_address[1]}", flush=True)
    srv.serve_forever()


if __name__ == "__main__":
    main()
