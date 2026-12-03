// Fake `hermes` CLI (ACP + `--version`), for test/acp-runtimes.test.ts.
import { appendFileSync } from "node:fs";
import { createInterface } from "node:readline";

const args = process.argv.slice(2);
if (args.includes("--version")) {
  console.log(`hermes ${process.env.FAKE_HERMES_VERSION ?? "0.22.0"} (fake)`);
  process.exit(0);
}

const dump = process.env.FAKE_DUMP;
const note = (o) => dump && appendFileSync(dump, `${JSON.stringify(o)}\n`);
note({
  started: {
    args,
    hermesHome: process.env.HERMES_HOME ?? null,
    claudeConfigDir: process.env.CLAUDE_CONFIG_DIR ?? null,
    codexHome: process.env.CODEX_HOME ?? null,
    leakedSecret: process.env.FAKE_LEAKED_SECRET ?? null,
    mcpToken: process.env.COMMA_STATION_MCP_TOKEN ?? null,
  },
});

const send = (o) => process.stdout.write(`${JSON.stringify({ jsonrpc: "2.0", ...o })}\n`);
const update = (sessionId, u) => send({ method: "session/update", params: { sessionId, update: u } });

createInterface({ input: process.stdin }).on("line", (line) => {
  const m = JSON.parse(line);
  note({ heard: m });
  if (m.method === "initialize") {
    return send({
      id: m.id,
      result: {
        protocolVersion: 1,
        agentInfo: { name: "hermes", version: process.env.FAKE_HERMES_VERSION ?? "0.22.0" },
        agentCapabilities: { loadSession: true },
      },
    });
  }
  if (m.method === "session/new") {
    return send({
      id: m.id,
      result: {
        sessionId: "hermes-1",
        models: {
          currentModelId: "hermes/default",
          availableModels: [{ modelId: "hermes/default" }, { modelId: "hermes/pro" }],
        },
      },
    });
  }
  if (m.method === "session/load") {
    return send({ id: m.id, result: { models: { currentModelId: "hermes/default", availableModels: [{ modelId: "hermes/default" }] } } });
  }
  if (m.method === "session/set_model") return send({ id: m.id, result: {} });
  if (m.method === "session/prompt") {
    const sid = m.params.sessionId;
    const text = m.params.prompt.map((p) => p.text).join("");
    update(sid, { sessionUpdate: "agent_message_chunk", content: { type: "text", text: text.includes("<comma-context>") ? "with-context" : "plain" } });
    return send({ id: m.id, result: { stopReason: "end_turn" } });
  }
});
