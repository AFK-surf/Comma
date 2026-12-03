// A fake `agy acp`: ACP (JSON-RPC 2.0 over stdio) as Antigravity CLI speaks it, for test/agy.test.ts. It writes what it
// was started with and asked to $FAKE_DUMP (one JSON line each). What a prompt does is its text:
// - "hello": a thought, then "Hi there" in two chunks, then a tool call that completes, then end_turn;
// - "hold": a chunk, then it waits for session/cancel (answers cancelled) or a takeover prompt (answers the held one at
//   once, the new one with end_turn);
// - "quota": "⚠ Individual quota reached. Resets in 1h." and end_turn;
// - "fail": an error answer (RESOURCE_EXHAUSTED);
// - "permit": asks permission for a call first, and ends once it is answered;
// - "exit": exits during the turn;
// - "hang": says nothing and never answers.
// `--version` prints a version. FAKE_AGY_NO_MODELS: session/new offers no models; FAKE_AGY_NO_MODELS_ONCE (a file):
// none the first time, when the file is not there yet.
import { appendFileSync, existsSync, writeFileSync } from "node:fs";
import { createInterface } from "node:readline";

if (process.argv.includes("--version")) {
  console.log("agy 1.5.30 (fake)");
  process.exit(0);
}
const dump = process.env.FAKE_DUMP;
const note = (o) => dump && appendFileSync(dump, `${JSON.stringify(o)}\n`);
note({ started: { args: process.argv.slice(2), cwd: process.cwd(), mcpToken: process.env.COMMA_STATION_MCP_TOKEN ?? null, geminiKey: process.env.GEMINI_API_KEY ?? null } });
const send = (o) => process.stdout.write(`${JSON.stringify({ jsonrpc: "2.0", ...o })}\n`);
const update = (sessionId, u) => send({ method: "session/update", params: { sessionId, update: u } });
const once = process.env.FAKE_AGY_NO_MODELS_ONCE;
const noneOnce = once !== undefined && !existsSync(once);
if (noneOnce) writeFileSync(once, "");
const models = process.env.FAKE_AGY_NO_MODELS || noneOnce
  ? null
  : { currentModelId: "gemini-4-carbon-medium", availableModels: ["gemini-4-carbon-low", "gemini-4-carbon-medium", "gemini-4-carbon-high", "gemini-4-argon"].map((modelId) => ({ modelId, name: modelId })) };
let held = null;
let permitting = null;

createInterface({ input: process.stdin }).on("line", (line) => {
  const m = JSON.parse(line);
  note({ heard: m });
  if (m.method === "initialize") return send({ id: m.id, result: { protocolVersion: 1, agentCapabilities: { loadSession: true }, authMethods: [] } });
  if (m.method === "session/new") return send({ id: m.id, result: { sessionId: "conv-1", models } });
  if (m.method === "session/load") {
    // Its past again, which is no turn.
    update(m.params.sessionId, { sessionUpdate: "agent_message_chunk", content: { type: "text", text: "old words" } });
    return send({ id: m.id, result: { models } });
  }
  if (m.method === "session/set_model") return send({ id: m.id, result: {} });
  if (m.method === "session/cancel") {
    if (held) {
      send({ id: held, result: { stopReason: "cancelled" } });
      held = null;
    }
    return;
  }
  if (m.id !== undefined && m.method === undefined && permitting) {
    const p = permitting;
    permitting = null;
    note({ permitted: m.result });
    update(p.sessionId, { sessionUpdate: "tool_call_update", toolCallId: "t9", status: "completed", content: [{ type: "content", content: { type: "text", text: "done" } }] });
    return send({ id: p.id, result: { stopReason: "end_turn" } });
  }
  if (m.method !== "session/prompt") return;
  const sid = m.params.sessionId;
  const text = m.params.prompt.map((p) => p.text).join("");
  if (held) {
    // A takeover: the held prompt is answered at once, this one ends the turn.
    send({ id: held, result: { stopReason: "end_turn" } });
    held = null;
    update(sid, { sessionUpdate: "agent_message_chunk", content: { type: "text", text: `took ${text}` } });
    return send({ id: m.id, result: { stopReason: "end_turn" } });
  }
  if (text === "hello") {
    update(sid, { sessionUpdate: "agent_thought_chunk", content: { type: "text", text: "thinking it over" } });
    update(sid, { sessionUpdate: "agent_message_chunk", content: { type: "text", text: "Hi " } });
    update(sid, { sessionUpdate: "agent_message_chunk", content: { type: "text", text: "there" } });
    update(sid, { sessionUpdate: "tool_call", toolCallId: "t1", title: "Run ls", kind: "execute", status: "in_progress", rawInput: { command: "ls" } });
    update(sid, { sessionUpdate: "tool_call_update", toolCallId: "t1", status: "completed", content: [{ type: "content", content: { type: "text", text: "a.txt" } }] });
    return send({ id: m.id, result: { stopReason: "end_turn" } });
  }
  if (text === "hold") {
    update(sid, { sessionUpdate: "agent_message_chunk", content: { type: "text", text: "working" } });
    held = m.id;
    return;
  }
  if (text === "quota") {
    update(sid, { sessionUpdate: "agent_message_chunk", content: { type: "text", text: "⚠ Individual quota reached. Resets in 1h." } });
    return send({ id: m.id, result: { stopReason: "end_turn" } });
  }
  if (text === "fail") return send({ id: m.id, error: { code: -32603, message: "Internal error: RESOURCE_EXHAUSTED (code 429)" } });
  if (text === "permit") {
    update(sid, { sessionUpdate: "tool_call", toolCallId: "t9", title: "Edit a.txt", kind: "edit", status: "pending" });
    permitting = { id: m.id, sessionId: sid };
    return send({ id: "perm-1", method: "session/request_permission", params: { sessionId: sid, toolCall: { toolCallId: "t9" }, options: [{ optionId: "reject", kind: "reject_once", name: "No" }, { optionId: "yes", kind: "allow_once", name: "Yes" }] } });
  }
  if (text === "exit") process.exit(3);
  if (text === "hang") return;
  send({ id: m.id, result: { stopReason: "end_turn" } });
});
