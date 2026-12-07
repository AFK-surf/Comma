#!/usr/bin/env python3
"""A scripted Comma API on 127.0.0.1 for `comma_desktop --smoke-test` (the same script as comma_net's loopback E2E).

Usage: stub_api.py [port]   (0 or none: a free port; the first line printed is `PORT <n>`)

Signs in lin@example.com with code 424242, serves one workspace and four Tasks (a fifth on the list's next page), two of
them with chats. cnv_1's reply streams as a draft and lands; cnv_2's stream is held open forever and only the client can
end it: the server notes when it saw the client go (`GET /__stub/hold` answers `{"closed_at_ms": <wall ms or 0>}`). Also
Home's Router chat (r_1), the hosted Drive (one Markdown file), the Plugins catalog (installing GitHub waits on a
sign-in page), an Agent's requests stream held open per chat, and one Mini App (Standup Board: its list, its open
through the Workspace's access path, its Version's bundle as a real ustar archive, its app storage). `GET /__stub/hold`
also says what reached the server: the Router chat's message, the list's next page, the file read, the install, the
app opened, its bundle read and its storage written. No outside network, no real account.
"""

import io
import tarfile

import json
import os
import socketserver
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer


class _LoopbackServer(ThreadingHTTPServer):
    """Avoid `HTTPServer.server_bind`'s blocking `socket.getfqdn('127.0.0.1')` on macOS runners."""

    def server_bind(self):
        socketserver.TCPServer.server_bind(self)
        host, port = self.server_address[:2]
        self.server_name = host
        self.server_port = port

BEARER = "bearer-smoke-5d1c"
STATE = {"sent": 0, "closed_at_ms": 0, "requests": [], "logout": False,
         "home_message": "", "next_page": False, "file_read": False, "installed": False,
         "app_opened": "", "bundle_read": False, "app_storage": {}}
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
        self.send_response(200)
        self.send_header("content-type", "text/event-stream")
        self.send_header("transfer-encoding", "chunked")
        self.cors()
        self.end_headers()

    def chunk(self, text):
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
        if t in ("/__stub/feed.json", "/__stub/bad-feed.json"):
            return self.json(200, {"version": "2.4.0", "versionCode": 240,
                                   "file": "releases/comma-fixture.zip", "size": 1024,
                                   "sha256": "a" * 64 if t == "/__stub/feed.json" else "invalid"})
        if t == "/__stub/hold":
            return self.json(200, {"closed_at_ms": STATE["closed_at_ms"], "logout": STATE["logout"],
                                   "requests": len(STATE["requests"]), "home_message": STATE["home_message"],
                                   "next_page": STATE["next_page"], "file_read": STATE["file_read"],
                                   "installed": STATE["installed"], "app_opened": STATE["app_opened"],
                                   "bundle_read": STATE["bundle_read"], "app_storage": STATE["app_storage"]})
        if t.startswith("/v1/comma/auth/") and self.headers.get("x-comma-session-transport") != "bearer":
            return self.json(400, {"error": "invalid_session_transport"})
        product = t.startswith("/v1/comma/") and not t.startswith("/v1/comma/auth/")
        if product and auth != "Bearer " + BEARER:
            return self.json(401, {"error": "unauthorized"})
        if t == "/v1/comma/auth/email/login":
            return self.json(200, {"challenge_id": "ch_smoke", "expires_in": 600})
        if t == "/v1/comma/auth/email/verify":
            if '"code":"424242"' in body:
                return self.json(200, {"expires_at": 2000000000, "session_id": "s_smoke", "token": BEARER,
                                       "user": {"id": "u_smoke", "email": "lin@example.com"}})
            return self.json(400, {"error": "invalid_verification_code"})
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
        if t.startswith("/v1/comma/groups/g_1/conversations/r_1/events"):
            self.stream_head()
            self.chunk('data: {"type":"snapshot","messages":[]}\n\n')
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
            return self.json(200, {"data": [], "next_cursor": None})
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
        if t.startswith("/v1/comma/groups/g_1/conversations/cnv_1/messages?limit="):
            return self.json(200, {"data": [msg("m1", 1, "user", "hi")]})
        if t.startswith("/v1/comma/groups/g_1/conversations/cnv_2/messages?limit="):
            return self.json(200, {"data": [msg("m9", 1, "user", "hold")]})
        if method == "POST" and t.startswith("/v1/comma/groups/g_1/conversations/cnv_1/messages"):
            crid = json.loads(body).get("client_request_id", "")
            STATE["sent"] = 1
            return self.json(200, {"group_id": "g_1", "id": "cnv_1", "title": "Chat", "status": "active",
                                   "kind": "user_chat", "accepted_message_id": "m2",
                                   "messages": [msg("m2", 2, "user", "hello there", crid)]})
        if t.startswith("/v1/comma/groups/g_1/conversations/cnv_2/events"):
            self.stream_head()
            self.chunk('event: snapshot\ndata: {"type":"snapshot","messages":[]}\n\n')
            self.chunk('event: message_draft_started\ndata: {"type":"message_draft_started","draft_id":"d9",'
                       '"response_key":"k9","revision":0,"source_message_ids":["m9"],"text":"Thinking"}\n\n')
            # Held: only the client ends it. Note when its side went.
            while self.rfile.read(1):
                pass
            STATE["closed_at_ms"] = int(time.time() * 1000)
            self.close_connection = True
            return None
        if t.startswith("/v1/comma/groups/g_1/conversations/cnv_1/events"):
            self.stream_head()
            if "after_seq=2" in t and STATE["sent"] == 1:
                STATE["sent"] = 2
                self.chunk('event: snapshot\ndata: {"type":"snapshot","after_seq":2,"messages":[]}\n\n')
                self.chunk('event: message_draft_started\ndata: {"type":"message_draft_started","draft_id":"d1",'
                           '"response_key":"k1","revision":0,"source_message_ids":["m2"],"text":"Hel"}\n')
                self.chunk('\nevent: message_draft_delta\ndata: {"type":"message_draft_delta","draft_id":"d1",'
                           '"response_key":"k1","revision":1,"delta":"lo!","source_message_ids":["m2"],"text":"Hello!"}\n\n')
                time.sleep(0.15)
                self.chunk('event: message_created\ndata: {"type":"message_created","role":"assistant","message_id":"m3"}\n\n')
            elif STATE["sent"] == 2:
                self.chunk('data: ' + json.dumps({"type": "snapshot", "messages": [msg("m3", 3, "agent", "Hello!")]}) + '\n\n')
                time.sleep(0.2)
            else:
                self.chunk('data: {"type":"snapshot","messages":[]}\n\n')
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
