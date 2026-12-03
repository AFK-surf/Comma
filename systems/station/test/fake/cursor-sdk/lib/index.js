// Fake `@cursor/sdk` loaded directly by the real `assets/agents/cursor-bridge.mjs` in test/wave2-runtimes.test.ts.
import { appendFileSync } from "node:fs";
import { homedir } from "node:os";

const dump = process.env.FAKE_DUMP;
const note = (o) => {
  if (dump) appendFileSync(dump, `${JSON.stringify(o)}\n`);
};

class FakeRun {
  constructor(id, text, model) {
    this.id = id;
    this.text = text;
    this.model = model;
    this._queue = [];
    this._waiter = null;
    this._done = false;
    this._resolveWait = null;
    this._waitPromise = new Promise((r) => {
      this._resolveWait = r;
    });

    if (String(text).includes("HOLD")) {
      this._emit({ type: "thinking", text: "holding cursor..." });
    } else {
      queueMicrotask(() => {
        this._emit({ type: "thinking", text: "thinking in cursor" });
        this._emit({
          type: "tool_call",
          call_id: "tc-cur-1",
          name: "mcp",
          status: "running",
          args: { providerIdentifier: "comma", toolName: "chat_post", args: { text: "hi from cursor" } },
        });
        this._emit({
          type: "tool_call",
          call_id: "tc-cur-1",
          name: "mcp",
          status: "completed",
          args: { providerIdentifier: "comma", toolName: "chat_post", args: { text: "hi from cursor" } },
          result: { ok: true },
        });
        this._emit({ type: "assistant", message: { content: [{ type: "text", text: `cursor echo: ${text}` }] } });
        this._finish({
          status: "finished",
          model: this.model,
          usage: { inputTokens: 150, cacheReadTokens: 30, cacheWriteTokens: 5, outputTokens: 40 },
        });
      });
    }
  }

  _emit(msg) {
    if (this._done) return;
    if (this._waiter) {
      const w = this._waiter;
      this._waiter = null;
      w({ value: msg, done: false });
    } else {
      this._queue.push(msg);
    }
  }

  _finish(result) {
    if (this._done) return;
    this._done = true;
    if (this._waiter) {
      const w = this._waiter;
      this._waiter = null;
      w({ value: undefined, done: true });
    }
    this._resolveWait(result);
  }

  async *stream() {
    while (true) {
      if (this._queue.length > 0) {
        yield this._queue.shift();
        continue;
      }
      if (this._done) return;
      const next = await new Promise((r) => {
        this._waiter = r;
      });
      if (next.done) return;
      yield next.value;
    }
  }

  wait() {
    return this._waitPromise;
  }

  async steer(text) {
    note({ cursorSteer: text });
    if (this._done) return "not_running";
    this._emit({ type: "user", message: { content: [{ text }] } });
    this._emit({ type: "assistant", message: { content: [{ type: "text", text: `cursor steered: ${text}` }] } });
    this._finish({ status: "finished", model: this.model, usage: { inputTokens: 50, outputTokens: 12 } });
    return "complete_delivered";
  }

  async cancel() {
    note({ cursorCancel: true });
    this._finish({ status: "cancelled" });
  }
}

export class Agent {
  constructor(agentId, options) {
    this.agentId = agentId;
    this.options = options;
    this._seq = 0;
  }

  static async create(options) {
    note({
      cursorCreate: {
        options,
        homedir: homedir(),
        apiKey: process.env.CURSOR_API_KEY ?? null,
        mcpToken: process.env.COMMA_STATION_MCP_TOKEN ?? null,
      },
    });
    return new Agent("cursor-sess-1", options);
  }

  static async resume(id, options) {
    note({ cursorResume: { id, options } });
    return new Agent(id, options);
  }

  async send(text, opts) {
    const model = opts?.model ?? this.options?.model ?? { id: "composer-1.5" };
    note({ cursorSend: { text, model } });
    return new FakeRun(`run-${++this._seq}`, text, model);
  }

  close() {
    note({ cursorClose: this.agentId });
  }
}
