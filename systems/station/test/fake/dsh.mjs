// Fake `dsh` CLI (`--version` + `--profile acp --patch <file>`), loading our real `assets/agents/dsh-bridge.mjs`
// Cordis plugin against a minimal mock Cordis context, for test/wave2-runtimes.test.ts.
import { appendFileSync, readFileSync } from "node:fs";
import { createInterface } from "node:readline";
import { pathToFileURL } from "node:url";

const args = process.argv.slice(2);
if (args[0] === "--version") {
  console.log(`dsh ${process.env.FAKE_DSH_VERSION ?? "0.9.0"} (fake)`);
  process.exit(0);
}

const dump = process.env.FAKE_DUMP;
const note = (o) => {
  if (dump) appendFileSync(dump, `${JSON.stringify(o)}\n`);
};

const patchIdx = args.indexOf("--patch");
const patchText = patchIdx >= 0 && args[patchIdx + 1] ? readFileSync(args[patchIdx + 1], "utf8") : "";
note({
  started: {
    args,
    patch: patchText,
    dshHome: process.env.DSH_HOME ?? null,
    deepseekApiKey: process.env.DEEPSEEK_API_KEY ?? null,
    mcpUrl: process.env.COMMA_STATION_MCP_URL ?? null,
    mcpToken: process.env.COMMA_STATION_MCP_TOKEN ?? null,
  },
});

// Extract the bridge plugin path from the patch file.
const bridgeMatch = /"id":\s*"comma-bridge",\s*"name":\s*"([^"]+)"/.exec(patchText);
if (!bridgeMatch) {
  console.error("fake dsh: comma-bridge path missing in patch");
  process.exit(2);
}
const bridgePath = JSON.parse(`"${bridgeMatch[1]}"`);
const toolsMatch = /"tools":\s*"([^"]+)"/.exec(patchText);
const toolsId = toolsMatch ? toolsMatch[1] : undefined;

const bridge = await import(pathToFileURL(bridgePath).href);

const listeners = new Map();
const emit = (event, ...payload) => {
  for (const fn of listeners.get(event) ?? []) fn(...payload);
};

let holding = false;
let currentModel = "deepseek-chat";

function makeAgent(sessionId, agentOptions) {
  if (agentOptions?.model) currentModel = agentOptions.model;
  const session = { id: sessionId };
  const agent = {
    id: `agent-${sessionId}`,
    session,
    model: {
      select(opts) {
        if (opts?.model) currentModel = opts.model;
      },
      current() {
        return { provider: agentOptions?.provider ?? "deepseek", model: currentModel };
      },
    },
    followup(msg) {
      const text = msg.content.map((c) => c.text).join("");
      note({ dshFollowup: text });
      emit("session/event", session, { type: "turn/start", data: {} });
      if (text.includes("HOLD")) {
        holding = true;
        emit("agent/assistant-stream", { agent, frame: { type: "chunk", chunk: { type: "reasoning-delta", delta: "holding dsh..." } } });
        return;
      }
      emit("agent/assistant-stream", { agent, frame: { type: "chunk", chunk: { type: "reasoning-delta", delta: "planning in dsh" } } });
      emit("session/event", session, { type: "tool/call", data: { id: "tc-dsh-1", name: "comma__chat_post", input: { text: "hi from dsh" } } });
      emit("session/event", session, {
        type: "tool/result",
        data: { callId: "tc-dsh-1", name: "comma__chat_post", message: { content: [{ type: "text", text: "posted" }] }, isError: false },
      });
      emit("agent/assistant-stream", { agent, frame: { type: "chunk", chunk: { type: "text-delta", delta: `dsh echo: ${text}` } } });
      emit("session/event", session, {
        type: "turn/end",
        data: { turnId: "t-1", model: currentModel, usage: { inputTokens: 120, cacheReadTokens: 40, cacheWriteTokens: 0, outputTokens: 25 }, reason: { kind: "completed" } },
      });
    },
    steer(msg) {
      const text = msg.content.map((c) => c.text).join("");
      note({ dshSteer: text });
      if (holding) {
        holding = false;
        emit("agent/assistant-stream", { agent, frame: { type: "chunk", chunk: { type: "text-delta", delta: `dsh steered: ${text}` } } });
        emit("session/event", session, {
          type: "turn/end",
          data: { turnId: "t-steer", model: currentModel, usage: { inputTokens: 60, cacheReadTokens: 10, outputTokens: 15 }, reason: { kind: "completed" } },
        });
      }
    },
    cancel() {
      note({ dshCancel: true });
      if (holding) {
        holding = false;
        emit("session/event", session, { type: "turn/end", data: { turnId: "t-cancel", reason: { kind: "aborted" } } });
      }
    },
  };
  return { agent, dispose: async () => {} };
}

const ctx = {
  on(event, fn) {
    if (!listeners.has(event)) listeners.set(event, []);
    listeners.get(event).push(fn);
  },
  loader: {
    async await() {},
    entries() {
      return toolsId ? [{ options: { id: toolsId }, fiber: { state: 2, async await() {} } }] : [];
    },
  },
  agents: {
    async create({ agentOptions }) {
      return makeAgent("dsh-sess-1", agentOptions);
    },
    async resume({ resumeSessionId, agentOptions }) {
      return makeAgent(resumeSessionId, agentOptions);
    },
  },
};

const { line: handleLine, closed } = bridge.driver(ctx, toolsId ? { tools: toolsId } : {}, (message) => {
  process.stdout.write(`${JSON.stringify(message)}\n`);
});

const rl = createInterface({ input: process.stdin });
rl.on("line", (line) => {
  note({ in: line });
  void handleLine(line);
});
rl.on("close", () => {
  void closed().finally(() => process.exit(0));
});
