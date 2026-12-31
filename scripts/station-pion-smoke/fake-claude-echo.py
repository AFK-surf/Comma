#!/usr/bin/env python3
"""Deterministic fake Claude CLI (`--input-format stream-json --output-format stream-json`)
for real `comma_core` <-> pure-Pion `host_main` E2E tests. Zero Node/V8, zero external network."""

import json
import os
import re
import sys
import urllib.request


def extract_user_text(prompt_text: str) -> str:
    matches = re.findall(r"<message\b[^>]*>\r?\n(.*?)\r?\n</message>", prompt_text, re.S)
    if matches:
        return matches[-1].strip()
    return prompt_text.strip()


def main() -> int:
    if hasattr(sys.stdin, "reconfigure"):
        sys.stdin.reconfigure(encoding="utf-8")
    if hasattr(sys.stdout, "reconfigure"):
        sys.stdout.reconfigure(encoding="utf-8")
    sid = ""
    mcp_file = ""
    args = sys.argv[1:]
    i = 0
    while i < len(args):
        a = args[i]
        if a.startswith("--session-id="):
            sid = a[len("--session-id=") :]
        elif a == "--session-id" and i + 1 < len(args):
            i += 1
            sid = args[i]
        elif a.startswith("--resume="):
            sid = a[len("--resume=") :]
        elif a == "--resume" and i + 1 < len(args):
            i += 1
            sid = args[i]
        elif a == "--mcp-config" and i + 1 < len(args):
            i += 1
            mcp_file = args[i]
        elif a.startswith("--mcp-config="):
            mcp_file = a[len("--mcp-config=") :]
        i += 1

    if not mcp_file or not os.path.exists(mcp_file):
        sys.stderr.write(f"fake-claude-echo: missing --mcp-config ({mcp_file})\n")
        return 11

    with open(mcp_file, "r", encoding="utf-8") as f:
        cfg = json.load(f)
    srv = next(iter(cfg["mcpServers"].values()))
    url = srv["url"]
    headers = {}
    for k, v in srv.get("headers", {}).items():
        headers[k] = re.sub(r"\$\{([^}]+)\}", lambda m: os.environ.get(m.group(1), ""), v)
    headers["Content-Type"] = "application/json"

    rpc_id = 0

    def mcp_call(tool_name: str, arguments: dict) -> str:
        nonlocal rpc_id
        rpc_id += 1
        req_body = json.dumps(
            {
                "jsonrpc": "2.0",
                "id": rpc_id,
                "method": "tools/call",
                "params": {"name": tool_name, "arguments": arguments},
            }
        ).encode("utf-8")
        req = urllib.request.Request(url, data=req_body, headers=headers, method="POST")
        with urllib.request.urlopen(req, timeout=15) as resp:
            data = json.loads(resp.read().decode("utf-8"))
            if data.get("result", {}).get("isError"):
                sys.stderr.write("MCP_ERR:" + json.dumps(data) + "\n")
                sys.exit(12)
            return data["result"]["content"][0]["text"]

    for raw in sys.stdin:
        line = raw.strip()
        if not line:
            continue
        msg = json.loads(line)
        if msg.get("type") != "user":
            continue
        content = msg.get("message", {}).get("content", [])
        prompt_text = ""
        if isinstance(content, list) and content:
            prompt_text = content[0].get("text", "")
        elif isinstance(content, str):
            prompt_text = content
        body = extract_user_text(prompt_text)
        print(json.dumps({"type": "system", "subtype": "init", "session_id": sid}), flush=True)
        mcp_call(
            "chat_post",
            {
                "text": f"Echo: {body}",
                "kind": "all_done",
                "done": f"echoed: {body}",
            },
        )
        print(
            json.dumps(
                {
                    "type": "result",
                    "subtype": "success",
                    "is_error": False,
                    "session_id": sid,
                    "result": "ok",
                }
            ),
            flush=True,
        )
    return 0


if __name__ == "__main__":
    sys.exit(main())
