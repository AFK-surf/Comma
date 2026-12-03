// The station's driver of a Cursor agent (agents/cursor.ts): Cursor's TypeScript SDK (@cursor/sdk) run in this process.
// One line of JSON per message on stdin and stdout, for the one session of the process:
//   in:  {id, op: "open", cwd, resume?, model?, mcpUrl, rules, sessions}   -> {id, session} | {id, error}
//        {id, op: "prompt", text, model?}   starts a turn (a run): -> {id} once it runs, {id, error} when it could not
//        {id, op: "steer", text}            into the running turn: -> {id, delivered}
//        {id, op: "cancel"}                 stops the running turn (it ends cancelled)
//   out: {id, ...} answers; {ev: "message", message} SDKMessage stream;
//        {ev: "end", status, error?, usage?, model?} the turn ended (finished, cancelled, error).
// Writes normalized station-kept transcript lines to `<sessions>/<agentId>.jsonl`.
import { appendFileSync, mkdirSync, readFileSync } from "node:fs";
import { createRequire, syncBuiltinESMExports } from "node:module";
import { join } from "node:path";
import { createInterface } from "node:readline";
import { pathToFileURL } from "node:url";

const write = (message) => process.stdout.write(`${JSON.stringify(message)}\n`);
const RESULT_CHARS = 64 * 1024;

export function modelOf(name) {
  if (typeof name !== "string" || name === "") return undefined;
  const at = name.indexOf("[");
  if (at < 0 || !name.endsWith("]")) return { id: name };
  const params = name
    .slice(at + 1, -1)
    .split(",")
    .map((p) => p.split("="))
    .filter(([k, v]) => k && v !== undefined)
    .map(([k, v]) => ({ id: k.trim(), value: v.trim() }));
  return params.length > 0 ? { id: name.slice(0, at), params } : { id: name.slice(0, at) };
}

const clip = (v) => {
  const text = typeof v === "string" ? v : JSON.stringify(v ?? null);
  return text.length > RESULT_CHARS ? text.slice(0, RESULT_CHARS) : text;
};

function toolNameOf(message) {
  if (message?.name === "mcp" && typeof message?.args?.providerIdentifier === "string" && typeof message?.args?.toolName === "string") {
    const prov = message.args.providerIdentifier;
    if (prov === "comma" || prov === "stillfail") return `mcp__comma__${message.args.toolName}`;
    return `mcp__${prov}__${message.args.toolName}`;
  }
  const raw = String(message?.name ?? "tool");
  const m = /^(?:mcp__comma__|mcp_comma_|comma__|mcp__stillfail__|stillfail__)([A-Za-z0-9_]+)$/.exec(raw);
  return m ? `mcp__comma__${m[1]}` : raw;
}

function toolInputOf(message) {
  if (message?.name === "mcp" && message?.args && typeof message.args === "object" && "args" in message.args) {
    return message.args.args ?? null;
  }
  return message?.args ?? null;
}

function usageCountsOf(usage) {
  const n = (v) => (typeof v === "number" && Number.isFinite(v) && v >= 0 ? v : 0);
  return {
    input: n(usage?.inputTokens ?? usage?.input),
    cacheRead: n(usage?.cacheReadTokens ?? usage?.cachedReadTokens ?? usage?.cacheRead),
    cacheWrite: n(usage?.cacheWriteTokens ?? usage?.cacheCreationTokens ?? usage?.cacheWrite),
    output: n(usage?.outputTokens ?? usage?.output),
  };
}

async function main() {
  process.stdin.on("error", () => {});
  process.stdout.on("error", () => {});
  const home = process.env.COMMA_CURSOR_HOME;
  if (home) {
    mkdirSync(home, { recursive: true });
    createRequire(import.meta.url)("node:os").homedir = () => home;
    syncBuiltinESMExports();
  }
  const dir = process.env.COMMA_CURSOR_SDK ?? "";
  const exported = JSON.parse(readFileSync(join(dir, "package.json"), "utf8"))?.exports?.["."];
  const entry = exported?.import?.default ?? exported?.import ?? exported?.default ?? "dist/esm/index.js";
  const sdk = await import(pathToFileURL(join(dir, entry)).href);

  let agent = null;
  let transcript = null;
  let model;
  let run = null;
  let starting = false;
  let pendingCancel = false;
  let said = null;

  const keep = (line) => {
    if (transcript === null) return;
    try {
      appendFileSync(transcript, `${JSON.stringify({ at: new Date().toISOString(), ...line })}\n`);
    } catch {}
  };
  const flush = () => {
    if (said !== null && said.text !== "") keep(said);
    said = null;
  };
  const hear = (message) => {
    const type = message?.type;
    if (type === "assistant" || type === "thinking") {
      const text = type === "thinking" ? (message.text ?? "") : (message.message?.content ?? []).map((c) => (c?.type === "text" ? c.text : "")).join("");
      const kind = type === "thinking" ? "thinking" : "assistant";
      if (said?.type !== kind) flush();
      said ??= { type: kind, text: "" };
      said.text += text;
    } else if (type === "tool_call") {
      flush();
      if (message.status !== "running") {
        keep({
          type: "tool",
          id: String(message.call_id ?? ""),
          name: toolNameOf(message),
          input: toolInputOf(message),
          output: clip(message.result),
          ok: message.status !== "error" && message.status !== "failed",
        });
      }
    } else if (type === "user") {
      flush();
      const text = (message.message?.content ?? []).map((c) => c?.text ?? "").join("");
      if (text !== "") keep({ type: "user", text, steered: true });
    }
    const out = type === "tool_call" ? { ...message, result: message.result === undefined ? undefined : clip(message.result) } : message;
    write({ ev: "message", message: out });
  };

  const options = ({ cwd, mcpUrl, rules }) => ({
    ...(model ? { model } : {}),
    local: { cwd, dirs: [rules], settingSources: ["project"] },
    ...(mcpUrl ? { mcpServers: { comma: { type: "http", url: mcpUrl, headers: { Authorization: `Bearer ${process.env.COMMA_STATION_MCP_TOKEN ?? ""}` } } } } : {}),
  });

  async function turn(text, chosen) {
    starting = true;
    pendingCancel = false;
    try {
      run = await agent.send(text, chosen ? { model: chosen } : undefined);
    } catch (error) {
      starting = false;
      pendingCancel = false;
      run = null;
      return { error: String(error?.message ?? error), code: error?.code };
    }
    starting = false;
    const current = run;
    if (pendingCancel) {
      pendingCancel = false;
      void current.cancel().catch(() => {});
    }
    void (async () => {
      try {
        for await (const message of current.stream()) hear(message);
      } catch {}
      let result = null;
      try {
        result = await current.wait();
      } catch (error) {
        result = { status: "error", error: { message: String(error?.message ?? error), code: error?.code } };
      }
      flush();
      if (result?.usage) {
        keep({ type: "usage", run: String(current.id ?? ""), model: result.model?.id ?? model?.id ?? null, usage: usageCountsOf(result.usage), calls: 1 });
      }
      const status = result?.status ?? "error";
      keep({ type: "end", outcome: status === "finished" ? "completed" : status === "cancelled" ? "aborted" : "failed" });
      if (run === current) run = null;
      write({ ev: "end", run: current.id, status, error: result?.error, usage: result?.usage, model: result?.model?.id ?? model?.id });
    })();
    return {};
  }

  const ops = {
    async open(message) {
      if (agent !== null) throw new Error("a session is open");
      model = modelOf(message.model) ?? model ?? { id: "default" };
      mkdirSync(message.sessions, { recursive: true });
      agent = message.resume ? await sdk.Agent.resume(message.resume, options(message)) : await sdk.Agent.create(options(message));
      transcript = join(message.sessions, `${agent.agentId}.jsonl`);
      if (!message.resume) keep({ type: "session", id: agent.agentId, cwd: message.cwd });
      return { session: agent.agentId };
    },
    async prompt({ text, model: name }) {
      if (run !== null || starting) throw new Error("a turn is already running");
      const chosen = modelOf(name);
      if (chosen) model = chosen;
      flush();
      keep({ type: "user", text });
      const started = await turn(text, chosen);
      if (started.error !== undefined) {
        keep({ type: "end", outcome: "failed" });
        throw Object.assign(new Error(started.error), { code: started.code });
      }
      return {};
    },
    async steer({ text }) {
      const current = run;
      if (current === null || typeof current.steer !== "function") return { delivered: false };
      return { delivered: (await current.steer(text)) === "complete_delivered" };
    },
    async cancel() {
      if (run !== null) {
        await run.cancel();
      } else if (starting) {
        pendingCancel = true;
      }
      return {};
    },
  };

  const lines = createInterface({ input: process.stdin });
  lines.on("line", async (line) => {
    let message;
    try {
      message = JSON.parse(line);
    } catch {
      return;
    }
    const op = ops[message?.op];
    try {
      if (!op) throw new Error(`unknown op ${message?.op}`);
      if (message.op !== "open" && agent === null) throw new Error("no session is open");
      write({ id: message.id, ...(await op(message)) });
    } catch (error) {
      write({ id: message.id, error: String(error?.message ?? error), ...(error?.code ? { code: String(error.code) } : {}) });
    }
  });
  lines.on("close", () => {
    try {
      agent?.close();
    } catch {}
    process.exit(0);
  });
}

if (import.meta.url === pathToFileURL(process.argv[1] ?? "").href) await main();
