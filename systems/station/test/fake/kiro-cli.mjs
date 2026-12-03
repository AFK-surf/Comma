// Fake `kiro-cli` (ACP v2 & v3 shapes + `whoami --format json` + `chat --list-models --format json`), for test/acp-runtimes.test.ts.
import { appendFileSync, existsSync, readFileSync } from "node:fs";
import { join } from "node:path";
import { createInterface } from "node:readline";

const args = process.argv.slice(2);
if (args.includes("--version")) {
  console.log("kiro-cli 3.7.1 (fake)");
  process.exit(0);
}
if (args[0] === "whoami") {
  if (process.env.FAKE_KIRO_SIGNED_OUT === "1") {
    console.log(JSON.stringify({ account: null }));
    process.exit(0);
  }
  console.log(JSON.stringify({ accountType: "SocialGoogle", email: "kiro-user@example.com" }));
  process.exit(0);
}
if (args[0] === "chat" && args.includes("--list-models")) {
  if (process.env.FAKE_KIRO_NO_LIST === "1") {
    console.log(JSON.stringify({ models: [] }));
    process.exit(0);
  }
  console.log(JSON.stringify({ default_model: "claude-sonnet-4", models: [{ model_id: "claude-sonnet-4" }, { model_id: "claude-opus-4" }] }));
  process.exit(0);
}

const dump = process.env.FAKE_DUMP;
const note = (o) => dump && appendFileSync(dump, `${JSON.stringify(o)}\n`);
const steeringPath = process.env.KIRO_HOME ? join(process.env.KIRO_HOME, "steering", "comma.md") : null;
note({
  started: {
    args,
    kiroHome: process.env.KIRO_HOME ?? null,
    xdgDataHome: process.env.XDG_DATA_HOME ?? null,
    steering: steeringPath && existsSync(steeringPath) ? readFileSync(steeringPath, "utf8") : null,
    mcpToken: process.env.COMMA_STATION_MCP_TOKEN ?? null,
  },
});

const send = (o) => process.stdout.write(`${JSON.stringify({ jsonrpc: "2.0", ...o })}\n`);
const update = (sessionId, u) => send({ method: "session/update", params: { sessionId, update: u } });

const shape = process.env.FAKE_KIRO_SHAPE ?? "v3";
let activeModel = "claude-sonnet-4";
let activeEffort = "medium";

const v3Options = () => [
  {
    id: "model",
    category: "model",
    currentValue: activeModel,
    options: [
      { value: "claude-sonnet-4", _meta: { kiro: { hasEffort: true, effortLevels: ["low", "medium", "high"], defaultEffortLevel: "medium" } } },
      { value: "claude-opus-4", _meta: { kiro: { hasEffort: true, effortLevels: ["medium", "high"], defaultEffortLevel: "high" } } },
    ],
  },
  {
    id: "effortLevel",
    category: "thought_level",
    currentValue: activeEffort,
    options: [{ value: "low" }, { value: "medium" }, { value: "high" }],
  },
];

createInterface({ input: process.stdin }).on("line", (line) => {
  const m = JSON.parse(line);
  note({ heard: m });
  if (m.method === "initialize") return send({ id: m.id, result: { protocolVersion: 1, agentCapabilities: { loadSession: true } } });
  if (m.method === "session/new") {
    if (shape === "v2") {
      return send({
        id: m.id,
        result: { sessionId: "kiro-1", models: { currentModelId: activeModel, availableModelIds: ["claude-sonnet-4", "claude-opus-4"] } },
      });
    }
    return send({ id: m.id, result: { sessionId: "kiro-1", configOptions: v3Options() } });
  }
  if (m.method === "session/load") {
    return send({ id: m.id, result: shape === "v2" ? { models: { currentModelId: activeModel, availableModelIds: ["claude-sonnet-4", "claude-opus-4"] } } : { configOptions: v3Options() } });
  }
  if (m.method === "session/set_model") {
    activeModel = m.params.modelId;
    return send({ id: m.id, result: {} });
  }
  if (m.method === "session/set_config_option") {
    if (m.params.configId === "model") activeModel = m.params.value;
    if (m.params.configId === "effortLevel") activeEffort = m.params.value;
    return send({ id: m.id, result: { configOptions: v3Options() } });
  }
  if (m.method === "_kiro.dev/commands/options") {
    return send({
      id: m.id,
      result: { options: [{ value: "low", label: "low" }, { value: "medium", label: "medium [active]" }, { value: "high", label: "high" }] },
    });
  }
  if (m.method === "_kiro.dev/commands/execute") {
    activeEffort = m.params.command?.args?.value ?? activeEffort;
    return send({ id: m.id, result: { success: true } });
  }
  if (m.method === "session/prompt") {
    const sid = m.params.sessionId;
    update(sid, { sessionUpdate: "usage_update", used: 1200, size: 200000 });
    update(sid, { sessionUpdate: "agent_message_chunk", content: { type: "text", text: `kiro:${activeModel}:${activeEffort}` } });
    return send({
      id: m.id,
      result: {
        stopReason: "end_turn",
        usage: { inputTokens: 300, cachedReadTokens: 50, cachedWriteTokens: 0, outputTokens: 80 },
      },
    });
  }
});
