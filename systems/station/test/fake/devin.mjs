// Fake `devin` CLI (ACP + `devin auth status` + `devin models list --format json`), for test/acp-runtimes.test.ts.
import { appendFileSync } from "node:fs";
import { createInterface } from "node:readline";

const args = process.argv.slice(2);
if (args.includes("--version")) {
  console.log("devin 3000.11.0 (fake)");
  process.exit(0);
}
if (args[0] === "auth" && args[1] === "status") {
  if (process.env.FAKE_DEVIN_SIGNED_OUT === "1") {
    console.log("Not logged in");
    process.exit(1);
  }
  console.log("Logged in\nEmail: devin-user@example.com");
  process.exit(0);
}
if (args[0] === "models" && args[1] === "list") {
  console.log(
    JSON.stringify({
      families: [
        { variants: [{ model_uid: "swe-2-medium" }, { model_uid: "swe-2-high" }, { model_uid: "swe-2-max" }, { model_uid: "swe-2-fast" }] },
        { variants: [{ model_uid: "fusion-claude-opus-5-5-high-sidekick-swe-2-medium" }] },
      ],
    }),
  );
  process.exit(0);
}

const dump = process.env.FAKE_DUMP;
const note = (o) => dump && appendFileSync(dump, `${JSON.stringify(o)}\n`);
note({
  started: {
    args,
    sessionsDir: process.env.DEVIN_SESSIONS_DIR ?? null,
    windsurfKey: process.env.WINDSURF_API_KEY ?? null,
    mcpToken: process.env.COMMA_STATION_MCP_TOKEN ?? null,
  },
});

const send = (o) => process.stdout.write(`${JSON.stringify({ jsonrpc: "2.0", ...o })}\n`);
const update = (sessionId, u) => send({ method: "session/update", params: { sessionId, update: u } });

let held = null;

createInterface({ input: process.stdin }).on("line", (line) => {
  const m = JSON.parse(line);
  note({ heard: m });
  if (m.method === "initialize") return send({ id: m.id, result: { protocolVersion: 1, agentCapabilities: { loadSession: true } } });
  if (m.method === "authenticate") return send({ id: m.id, result: {} });
  if (m.method === "session/new") {
    return send({
      id: m.id,
      result: {
        sessionId: "devin-1",
        configOptions: [
          { id: "model", currentValue: "swe-2-high", options: [{ value: "swe-2-medium" }, { value: "swe-2-high" }, { value: "claude-opus-5-5-high" }] },
          { id: "mode", currentValue: "ask", options: [{ value: "ask" }, { value: "bypass" }] },
        ],
      },
    });
  }
  if (m.method === "session/load") return send({ id: m.id, result: { configOptions: [] } });
  if (m.method === "session/set_config_option") return send({ id: m.id, result: {} });
  if (m.method === "session/cancel") {
    if (held) {
      const h = held;
      held = null;
      send({ id: h.id, result: { stopReason: "cancelled" } });
    }
    return;
  }
  if (m.method !== "session/prompt") return;
  const sid = m.params.sessionId;
  const text = m.params.prompt.map((p) => p.text).join("");
  if (held) {
    const h = held;
    held = null;
    if (text === "late-steer") {
      // Simulate the race where the owner turn finishes just before Devin processes the steer,
      // so Devin runs the steer as its own subsequent turn.
      send({ id: h.id, result: { stopReason: "end_turn" } });
      update(sid, { sessionUpdate: "agent_message_chunk", content: { type: "text", text: "standalone-steered" } });
      send({ id: m.id, result: { stopReason: "end_turn" } });
      return;
    }
    // Steer promptInto: answered along with the held owner turn.
    update(sid, { sessionUpdate: "agent_message_chunk", content: { type: "text", text: `steered:${text}` } });
    send({ id: m.id, result: { stopReason: "end_turn" } });
    send({ id: h.id, result: { stopReason: "end_turn" } });
    return;
  }
  if (text === "hold") {
    update(sid, { sessionUpdate: "agent_message_chunk", content: { type: "text", text: "running" } });
    held = { id: m.id, sid };
    return;
  }
  if (text === "hello") {
    const usage = {
      sessionUpdate: "usage_update",
      used: 2048,
      size: 200000,
      _meta: { "cognition.ai/inputTokens": 500, "cognition.ai/cachedReadTokens": 100, "cognition.ai/outputTokens": 120 },
    };
    // Emit twice (as Devin does) to verify deduplication.
    update(sid, usage);
    update(sid, usage);
    update(sid, { sessionUpdate: "agent_message_chunk", content: { type: "text", text: "Devin ready" } });
    update(sid, {
      sessionUpdate: "tool_call",
      toolCallId: "d1",
      title: "Post",
      _meta: { "cognition.ai/inferenceToolName": "mcp__comma__chat_post" },
      status: "in_progress",
      rawInput: { text: "hi" },
    });
    update(sid, { sessionUpdate: "tool_call_update", toolCallId: "d1", status: "completed", content: [{ type: "content", content: { type: "text", text: "sent" } }] });
    return send({ id: m.id, result: { stopReason: "end_turn" } });
  }
  send({ id: m.id, result: { stopReason: "end_turn" } });
});
