// Fake `grok` CLI (ACP + `grok models`), for test/acp-runtimes.test.ts.
import { appendFileSync } from "node:fs";
import { createInterface } from "node:readline";

const args = process.argv.slice(2);
if (args.includes("--version")) {
  console.log("grok 1.0.0 (fake)");
  process.exit(0);
}
if (args[0] === "models") {
  if (process.env.FAKE_GROK_SIGNED_OUT === "1") {
    console.error("Error: not authenticated. Run grok login.");
    process.exit(1);
  }
  console.log("* grok-4 (default)\n- grok-4-fast\n- grok-3");
  process.exit(0);
}

const dump = process.env.FAKE_DUMP;
const note = (o) => dump && appendFileSync(dump, `${JSON.stringify(o)}\n`);
note({
  started: {
    args,
    grokHome: process.env.GROK_HOME ?? null,
    xaiKey: process.env.XAI_API_KEY ?? null,
    mcpToken: process.env.COMMA_STATION_MCP_TOKEN ?? null,
    claudeSkillsDisabled: process.env.GROK_CLAUDE_SKILLS_ENABLED ?? null,
  },
});

const send = (o) => process.stdout.write(`${JSON.stringify({ jsonrpc: "2.0", ...o })}\n`);
const update = (sessionId, u) => send({ method: "session/update", params: { sessionId, update: u } });

let held = null;

createInterface({ input: process.stdin }).on("line", (line) => {
  const m = JSON.parse(line);
  note({ heard: m });
  if (m.method === "initialize") return send({ id: m.id, result: { protocolVersion: 1, agentCapabilities: { loadSession: true } } });
  if (m.method === "session/new") {
    return send({
      id: m.id,
      result: {
        sessionId: "grok-1",
        models: {
          currentModelId: "grok-4",
          availableModels: [
            { modelId: "grok-4", _meta: { totalContextTokens: 256000 } },
            { modelId: "grok-4-fast", _meta: { totalContextTokens: 128000 } },
          ],
        },
      },
    });
  }
  if (m.method === "session/load") return send({ id: m.id, result: { models: { currentModelId: "grok-4", availableModels: [] } } });
  if (m.method === "session/set_config_option") return send({ id: m.id, result: {} });
  if (m.method === "_x.ai/interject") {
    send({ id: m.id, result: { status: "queued" } });
    if (held) {
      const h = held;
      held = null;
      update(h.sid, { sessionUpdate: "agent_message_chunk", content: { type: "text", text: `interjected:${m.params.text}` } });
      send({ id: h.id, result: { stopReason: "end_turn" } });
    }
    return;
  }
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
  if (text === "hold") {
    update(sid, { sessionUpdate: "agent_message_chunk", content: { type: "text", text: "working" } });
    held = { id: m.id, sid };
    return;
  }
  if (text === "hello") {
    update(sid, { sessionUpdate: "agent_thought_chunk", content: { type: "text", text: "reasoning" } });
    update(sid, { sessionUpdate: "agent_message_chunk", content: { type: "text", text: "Grok says hi" } });
    update(sid, {
      sessionUpdate: "tool_call",
      toolCallId: "g1",
      title: "use_tool",
      kind: "mcp",
      status: "in_progress",
      rawInput: { tool_name: "comma__chat_post", tool_input: { text: "posted" } },
      _meta: { "x.ai/tool": { name: "use_tool" } },
    });
    update(sid, { sessionUpdate: "tool_call_update", toolCallId: "g1", status: "completed", content: [{ type: "content", content: { type: "text", text: "ok" } }] });
    return send({
      id: m.id,
      result: {
        stopReason: "end_turn",
        _meta: {
          promptId: "p-1",
          modelId: "grok-4",
          totalTokens: 1500,
          usage: { inputTokens: 1000, cachedReadTokens: 200, cacheCreationTokens: 100, outputTokens: 500, modelCalls: 2 },
        },
      },
    });
  }
  if (text === "auth-err") return send({ id: m.id, error: { code: -32000, message: "invalid subscription access token" } });
  send({ id: m.id, result: { stopReason: "end_turn" } });
});
