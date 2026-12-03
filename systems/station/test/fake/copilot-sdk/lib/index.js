// Fake `@microsoft/copilot-sdk` loaded directly by the real `assets/agents/copilot-bridge.mjs` in test/wave2-runtimes.test.ts.
import { appendFileSync } from "node:fs";

const dump = process.env.FAKE_DUMP;
const note = (o) => {
  if (dump) appendFileSync(dump, `${JSON.stringify(o)}\n`);
};

export const RuntimeConnection = {
  forSpawnedStdio(opts) {
    return { kind: "spawnedStdio", ...opts };
  },
};

class FakeSession {
  constructor(sessionId, options) {
    this.sessionId = sessionId;
    this.options = options;
    this.model = options?.model ?? "gpt-5.4";
    this._msgSeq = 0;
    this._turnGen = 0;
  }

  _emit(ev) {
    this.options?.events?.onEvent?.(ev);
  }

  async setModel(model) {
    this.model = model;
    note({ copilotSetModel: model });
    this._emit({ type: "session.model_change", data: { newModel: model } });
  }

  async send({ prompt, mode }) {
    const id = `msg-${++this._msgSeq}`;
    note({ copilotSend: { prompt, mode: mode ?? null, model: this.model } });
    if (mode === "immediate") {
      this._turnGen += 1;
      this._emit({ type: "user.message", data: { messageId: id, content: prompt, delivery: "immediate" } });
      this._emit({ type: "assistant.message_delta", data: { messageId: `${id}-a`, deltaContent: `copilot steered: ${prompt}` } });
      this._emit({ type: "assistant.usage", data: { model: this.model, inputTokens: 70, cacheReadTokens: 20, outputTokens: 15 } });
      this._emit({ type: "session.idle", data: {} });
      return id;
    }

    const gen = ++this._turnGen;
    if (String(prompt).includes("HOLD")) {
      queueMicrotask(() => {
        if (this._turnGen !== gen) return;
        this._emit({ type: "assistant.turn_start", data: {} });
        this._emit({ type: "assistant.reasoning_delta", data: { reasoningId: "r-hold", deltaContent: "holding copilot..." } });
      });
      return id;
    }

    queueMicrotask(() => {
      if (this._turnGen !== gen) return;
      this._emit({ type: "assistant.turn_start", data: {} });
      this._emit({ type: "session.usage_info", data: { currentTokens: 1000, tokenLimit: 128000 } });
      this._emit({ type: "assistant.reasoning_delta", data: { reasoningId: "r-1", deltaContent: "thinking in copilot" } });
      this._emit({
        type: "tool.execution_start",
        data: { toolCallId: "tc-cop-1", mcpServerName: "comma", mcpToolName: "chat_post", arguments: { text: "hi from copilot" } },
      });
      this._emit({
        type: "tool.execution_complete",
        data: { toolCallId: "tc-cop-1", success: true, result: { content: "posted" } },
      });
      this._emit({ type: "assistant.message_delta", data: { messageId: "m-1", deltaContent: `copilot echo: ${prompt}` } });
      this._emit({ type: "assistant.usage", data: { model: this.model, inputTokens: 300, cacheReadTokens: 100, cacheWriteTokens: 10, outputTokens: 55 } });
      this._emit({ type: "session.idle", data: {} });
    });
    return id;
  }

  async abort() {
    note({ copilotAbort: true });
    this._turnGen += 1;
    this._emit({ type: "abort", data: {} });
    this._emit({ type: "session.idle", data: { aborted: true } });
  }

  async disconnect() {
    note({ copilotDisconnect: this.sessionId });
  }
}

export class CopilotClient {
  constructor(config) {
    this.config = config;
    note({
      copilotClient: {
        mode: config?.mode,
        hasToken: typeof config?.github?.token === "string" && config.github.token !== "",
        tokenPrefix: typeof config?.github?.token === "string" ? config.github.token.slice(0, 4) : null,
        useLoggedInUser: config?.github?.useLoggedInUser ?? false,
        leakedBridgeTokenInChildEnv: "COMMA_COPILOT_TOKEN" in (config?.runtime?.env ?? {}),
      },
    });
  }

  async listModels() {
    if (this.config?.github?.token === "gho_expired") {
      throw new Error('HTTP {"status": 401} Unauthorized');
    }
    return [
      { id: "gpt-5.4", policy: { state: "enabled" }, model_picker_enabled: true, capabilities: { type: "chat", supports: { tool_calls: true } } },
      { id: "claude-sonnet-4.5", policy: { state: "enabled" }, model_picker_enabled: true, capabilities: { type: "chat", supports: { toolCalls: true } } },
      { id: "disabled-model", policy: { state: "disabled" }, capabilities: { type: "chat", supports: { tool_calls: true } } },
      { id: "text-embedding-3", capabilities: { type: "embeddings", supports: { tool_calls: false } } },
    ];
  }

  async createSession(options) {
    note({ copilotCreateSession: { model: options?.model ?? null, effort: options?.inference?.reasoningEffort ?? null, hasCommaMcp: Boolean(options?.mcp?.servers?.comma) } });
    return new FakeSession("copilot-sess-1", options);
  }

  async resumeSession(id, options) {
    note({ copilotResumeSession: { id, model: options?.model ?? null } });
    return new FakeSession(id, options);
  }

  async stop() {
    note({ copilotStop: true });
  }
}
