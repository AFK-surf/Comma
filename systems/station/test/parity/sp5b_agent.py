"""Deterministic Codex and Claude stream driver, run through AgentSessionHandle."""
import http.client
import json
import os
from pathlib import Path
import subprocess
import sys
import time
from urllib.parse import urlsplit

url = urlsplit(os.environ.get("COMMA_STATION_MCP_URL", ""))
token = os.environ.get("COMMA_STATION_MCP_TOKEN", "")


def request(body, auth=None, status=200, length=None):
    if auth is None:
        auth = token
    conn = http.client.HTTPConnection(url.hostname, url.port, timeout=20)
    headers = {"Authorization": "Bearer " + auth} if auth else {}
    if length:
        headers["Content-Length"] = str(length)
    conn.request("POST" if body else "GET", "/mcp" if body else "/health",
                 json.dumps(body) if body else None, headers)
    reply = conn.getresponse()
    data = reply.read()
    conn.close()
    assert reply.status == status, (reply.status, data)
    return json.loads(data) if data else {}


def rpc(method, **params):
    return request(dict(jsonrpc="2.0", id=4, method=method, params=params))["result"]


def tool(name, error=False, **arguments):
    result = rpc("tools/call", name=name, arguments=arguments)
    assert result.get("isError", False) == error, result
    return result["content"][0]["text"]


THREAD = "23947e13-9795-4874-ad14-bfe0e57c2020"


def codex_prompt():
    global token, url
    for line in sys.stdin:
        msg = json.loads(line)
        method = msg.get("method")
        if method == "initialize":
            result = {"capabilities": {}}
        elif method == "thread/start":
            if (Path(msg["params"]["cwd"]) / "blocked").exists():
                assert msg["params"]["model"] == "openai/gpt-5.4"
                assert msg["params"]["config"]["model_reasoning_effort"] == "medium"
                assert Path(os.environ["CODEX_HOME"]) == Path(msg["params"]["cwd"]) / "data/homes/p-codex"
            config = msg["params"]["config"]["mcp_servers"]["comma"]
            url = urlsplit(config["url"])
            token = config["http_headers"]["Authorization"].removeprefix("Bearer ")
            result = {"thread": {"id": THREAD}}
        elif method == "turn/start":
            print(json.dumps(dict(jsonrpc="2.0", method="turn/started",
                                  params=dict(threadId=THREAD, turn=dict(id="t-1")))), flush=True)
            return line
        else:
            continue
        print(json.dumps(dict(jsonrpc="2.0", id=msg["id"], result=result)), flush=True)
    raise AssertionError("missing Codex prompt")


def main():
    codex = "app-server" in sys.argv
    prompt = codex_prompt() if codex else sys.stdin.readline()
    if "profile-block" in prompt:
        assert Path(os.environ["CLAUDE_CONFIG_DIR"]) == Path.cwd() / "custom"
        assert sys.argv[sys.argv.index("--effort")+1] == "high"
        assert sys.argv[sys.argv.index("--model")+1] == "claude-opus-4-6"
        Path("blocked").write_text(str(os.getpid()))
        time.sleep(120)
        return
    for case in ("attach", "resuming", "deleted", "following"):
        if case not in prompt:
            continue
        with Path("received").open("a") as log:
            log.write(prompt)
        if case != "following":
            files = []
            if case == "attach":
                Path("result.bin").write_bytes(bytes(range(256))*1400)
                files.append("result.bin")
            tool("chat_post", text="reply "+case, files=files)
        tool("chat_state", kind="all_done", done="已验证任务回帖")
        print(json.dumps(dict(type="result", subtype="success", is_error=False, result="ok")), flush=True)
        return
    case = next(x for x in ("resume-check", "downgrade", "legacy", "second", "silent", "milestone", "leave", "shutdown", "recover") if x in prompt)
    if case == "silent":
        sid = next(arg.split("=", 1)[1] for arg in sys.argv if arg.startswith("--session-id="))
        Path("claude-id").write_text(sid)
        print(json.dumps(dict(type="system", subtype="init", session_id=sid)), flush=True)
    if case == "resume-check":
        sid = Path("claude-id").read_text()
        assert "--resume=" + sid in sys.argv
        Path("resumed").write_text(sid)
    if case in ("leave", "shutdown", "downgrade"):
        child = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(120)"])
        Path(case).write_text(f"{os.getpid()} {child.pid}")
        time.sleep(120)
        return
    assert request(None)["ok"]
    for bad in ("", "wrong"):
        request({"id": 1}, bad, 401)
    request({"id": 1}, status=413, length=16777217)
    assert "tools" in rpc("initialize")["capabilities"]
    request(dict(jsonrpc="2.0", method="notifications/initialized"), status=202)
    assert rpc("ping") == {}
    assert {t["name"] for t in rpc("tools/list")["tools"]} == {"chat_post", "chat_state"}
    tool("chat_post", error=True, to="TASK/9999999999.000000", text="wrong")
    tool("chat_state", error=True, kind="all_done", done="done")
    tool("chat_state", error=True, kind="need_human", need="Choose a color")
    tool("chat_state", error=True, kind="waiting", seconds=1, **{"for": "job"})
    if case == "milestone":
        tool("chat_post", milestones=["Saved the draft"])
    elif case not in ("silent", "resume-check"):
        if case == "second":
            tool("chat_post", error=True, to="TASK/1234567890.000000", text="wrong")
        reply = tool("chat_post", text="reply " + case)
        assert ".000000" in reply
        tool("chat_state", kind="need_human", need="Choose a color", about="11.000000")
    tool("chat_state", error=True, kind="all_done", done="做完了")
    tool("chat_state", kind="all_done", done="已验证任务回帖")
    if codex:
        print(json.dumps(dict(jsonrpc="2.0", method="turn/completed",
                              params=dict(threadId=THREAD, turn=dict(status="completed")))), flush=True)
        return
    print(json.dumps(dict(type="result", subtype="success", is_error=False, result="not public")), flush=True)


if __name__ == "__main__":
    try:
        main()
    except Exception:
        import traceback
        Path("driver-error").write_text(traceback.format_exc())
        raise
