// The station's driver of a GitHub Copilot agent (agents/copilot.ts): GitHub's Copilot SDK (@microsoft/copilot-sdk).
// Speaks the same line-delimited JSON protocol as cursor-bridge.mjs:
//   in:  {id, op: "open", cwd, resume?, model?, effort?, mcpUrl, instructions, skills?, own?, sessions, useLoggedInUser?}
//        {id, op: "prompt", text, model?}
//        {id, op: "steer", text}
//        {id, op: "cancel"}
// One-shot model listing: `node copilot-bridge.mjs --models` reads `{token?, api?, home, useLoggedInUser?}` from stdin,
// calls `client.listModels()`, writes `{models}` or `{error}`, stops.
// Writes normalized station-kept transcript lines to `<sessions>/<sessionId>.jsonl`.
import { appendFileSync, mkdirSync, readFileSync, statSync } from "node:fs";
import { randomUUID } from "node:crypto";
import { join } from "node:path";
import { createInterface } from "node:readline";
import { pathToFileURL } from "node:url";

const write = (message) => process.stdout.write(`${JSON.stringify(message)}\n`);
const RESULT_CHARS = 64 * 1024;
const SERVER = "comma";

const clip = (v) => {
  const text = typeof v === "string" ? v : JSON.stringify(v ?? null);
  return text.length > RESULT_CHARS ? text.slice(0, RESULT_CHARS) : text;
};

export function callOf(start) {
  const args = start?.arguments ?? null;
  if (typeof start?.mcpServerName === "string" && typeof start?.mcpToolName === "string") {
    return { name: "mcp", args: { providerIdentifier: start.mcpServerName, toolName: start.mcpToolName, args: args ?? {} } };
  }
  return { name: String(start?.toolName ?? "tool"), args };
}

function keptToolName(call) {
  if (call.name === "mcp" && typeof call.args?.providerIdentifier === "string" && typeof call.args?.toolName === "string") {
    const prov = call.args.providerIdentifier;
    if (prov === SERVER || prov === "stillfail") return `mcp__comma__${call.args.toolName}`;
    return `mcp__${prov}__${call.args.toolName}`;
  }
  const m = /^(?:comma-|stillfail-|mcp__comma__|mcp__stillfail__)([A-Za-z0-9_]+)$/.exec(call.name);
  return m ? `mcp__comma__${m[1]}` : call.name;
}

function keptToolInput(call) {
  if (call.name === "mcp" && call.args && typeof call.args === "object" && "args" in call.args) return call.args.args ?? null;
  return call.args ?? null;
}

export function resultOf(complete) {
  if (complete?.success === false) return String(complete?.error?.message ?? "failed");
  const r = complete?.result;
  if (typeof r?.content === "string") return r.content;
  if (typeof r?.detailedContent === "string") return r.detailedContent;
  return r === undefined ? "" : JSON.stringify(r);
}

export function countsOf(usage) {
  const n = (v) => (typeof v === "number" && Number.isFinite(v) && v >= 0 ? v : 0);
  const read = n(usage?.cacheReadTokens);
  return {
    input: Math.max(0, n(usage?.inputTokens) - read),
    cacheRead: read,
    cacheWrite: n(usage?.cacheWriteTokens),
    output: n(usage?.outputTokens),
  };
}

export function ownConfig(dir) {
  const servers = {};
  if (typeof dir !== "string" || dir === "") return { servers, skills: null };
  let text = null;
  try {
    text = readFileSync(join(dir, "mcp-config.json"), "utf8");
  } catch {}
  if (text !== null) {
    let listed;
    try {
      listed = JSON.parse(text)?.mcpServers;
    } catch (error) {
      throw new Error(`${join(dir, "mcp-config.json")} is not JSON: ${error?.message ?? error}`);
    }
    if (listed !== null && typeof listed === "object" && !Array.isArray(listed)) {
      for (const [name, server] of Object.entries(listed)) {
        const lower = name.toLowerCase();
        if (lower === SERVER || lower.startsWith(`${SERVER}-`)) continue;
        if (server !== null && typeof server === "object" && !Array.isArray(server)) servers[name] = server;
      }
    }
  }
  const folder = join(dir, "skills");
  let skills = null;
  try {
    if (statSync(folder).isDirectory()) skills = folder;
  } catch {}
  return { servers, skills };
}

async function loadSdk() {
  const dir = process.env.COMMA_COPILOT_SDK ?? "";
  const exported = JSON.parse(readFileSync(join(dir, "package.json"), "utf8"))?.exports?.["."];
  const entry = exported?.import?.default ?? exported?.import ?? exported?.default ?? "dist/index.js";
  return await import(pathToFileURL(join(dir, entry)).href);
}

async function readStdin() {
  const chunks = [];
  for await (const chunk of process.stdin) chunks.push(chunk);
  return Buffer.concat(chunks).toString("utf8").trim();
}

async function listModels() {
  process.stdin.on("error", () => {});
  process.stdout.on("error", () => {});
  const raw = await readStdin();
  let input = {};
  if (raw !== "") {
    try {
      input = JSON.parse(raw) ?? {};
    } catch (error) {
      write({ error: `invalid --models input: ${error?.message ?? error}` });
      process.exitCode = 1;
      return;
    }
  }
  const token = typeof input.token === "string" ? input.token : "";
  const apiUrl = typeof input.api === "string" ? input.api : "";
  const home = typeof input.home === "string" ? input.home : "";
  const useLoggedInUser = input.useLoggedInUser === true && token === "";
  if (home === "") {
    write({ error: "missing --models home directory" });
    process.exitCode = 1;
    return;
  }
  const runtimeEnv = { ...process.env };
  delete runtimeEnv.COMMA_COPILOT_TOKEN;
  if (apiUrl !== "") runtimeEnv.COPILOT_API_URL = apiUrl;
  let client = null;
  try {
    const sdk = await loadSdk();
    client = new sdk.CopilotClient({
      mode: "coding-agent",
      runtime: sdk.RuntimeConnection.forSpawnedStdio({ baseDirectory: home, env: runtimeEnv }),
      github: { useLoggedInUser, ...(token !== "" ? { token } : {}) },
      clientInfo: { applicationName: "comma-station" },
    });
    const models = await client.listModels();
    write({ models });
  } catch (error) {
    write({ error: String(error?.message ?? error) });
    process.exitCode = 1;
  } finally {
    try {
      await client?.stop();
    } catch {}
  }
}

async function main() {
  process.stdin.on("error", () => {});
  process.stdout.on("error", () => {});
  const sdk = await loadSdk();

  let client = null;
  let session = null;
  let transcript = null;
  let model = null;
  let chosen = null;
  let turn = null;
  let said = null;
  const streamed = new Set();
  const calls = new Map();
  let context = 0;
  let window = 0;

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
  const tell = (message) => write({ ev: "message", message: { ...message, run_id: turn?.id ?? "copilot" } });
  const begin = () => {
    if (turn === null) {
      turn = { id: randomUUID(), calls: 0, error: null, aborted: false };
      tell({ type: "status", status: "RUNNING" });
    }
    return turn;
  };
  const end = (status, error) => {
    if (turn === null) return;
    flush();
    calls.clear();
    keep({ type: "end", outcome: status === "finished" ? "completed" : status === "cancelled" ? "aborted" : "failed" });
    write({ ev: "end", run: turn.id, status, ...(error ? { error } : {}), ...(model ? { model } : {}) });
    turn = null;
  };
  const saying = (kind, text) => {
    if (text === "") return;
    if (said?.type !== kind) flush();
    said ??= { type: kind, text: "" };
    said.text += text;
    if (kind === "thinking") tell({ type: "thinking", text });
    else tell({ type: "assistant", message: { role: "assistant", content: [{ type: "text", text }] } });
  };

  const hear = (event) => {
    const data = event?.data ?? {};
    const sub = typeof event?.agentId === "string" && event.agentId !== "";
    switch (event?.type) {
      case "assistant.usage": {
        if (turn === null) break;
        turn.calls += 1;
        if (!sub && typeof data.model === "string") model = data.model;
        keep({
          type: "usage",
          run: turn.calls === 1 ? turn.id : `${turn.id}:${turn.calls}`,
          model: typeof data.model === "string" ? data.model : model,
          usage: countsOf(data),
          calls: 1,
          context,
          window,
        });
        return;
      }
      case "session.usage_info":
        if (sub) return;
        if (typeof data.currentTokens === "number") context = data.currentTokens;
        if (typeof data.tokenLimit === "number") window = data.tokenLimit;
        return;
      case "session.model_change":
        if (!sub && typeof data.newModel === "string") model = data.newModel;
        return;
    }
    if (sub) return;
    switch (event?.type) {
      case "user.message":
        if (turn !== null && turn.prompt !== data.messageId && data.delivery !== "idle" && typeof data.content === "string") {
          flush();
          keep({ type: "user", text: data.content, steered: true });
          tell({ type: "user", message: { role: "user", content: [{ type: "text", text: data.content }] } });
        }
        return;
      case "assistant.turn_start":
        begin();
        return;
      case "assistant.message_delta":
        begin();
        streamed.add(data.messageId);
        saying("assistant", String(data.deltaContent ?? ""));
        return;
      case "assistant.message":
        begin();
        if (!streamed.delete(data.messageId)) saying("assistant", String(data.content ?? ""));
        return;
      case "assistant.reasoning_delta":
        begin();
        streamed.add(data.reasoningId);
        saying("thinking", String(data.deltaContent ?? ""));
        return;
      case "assistant.reasoning":
        begin();
        if (!streamed.delete(data.reasoningId)) saying("thinking", String(data.content ?? ""));
        return;
      case "tool.execution_start": {
        begin();
        flush();
        const call = callOf(data);
        calls.set(data.toolCallId, call);
        tell({ type: "tool_call", call_id: data.toolCallId, name: call.name, status: "running", args: call.args });
        return;
      }
      case "tool.execution_complete": {
        begin();
        flush();
        const call = calls.get(data.toolCallId) ?? { name: "tool", args: null };
        calls.delete(data.toolCallId);
        const status = data.success === false ? "error" : "completed";
        const result = clip(resultOf(data));
        keep({
          type: "tool",
          id: String(data.toolCallId ?? ""),
          name: keptToolName(call),
          input: keptToolInput(call),
          output: result,
          ok: status === "completed",
        });
        tell({ type: "tool_call", call_id: data.toolCallId, name: call.name, status, args: call.args, result });
        return;
      }
      case "abort":
        if (turn !== null) turn.aborted = true;
        return;
      case "session.error":
        if (turn !== null) turn.error = { message: String(data.message ?? "Copilot failed"), code: String(data.errorType ?? data.errorCode ?? "") };
        return;
      case "session.idle":
        if (turn === null) return;
        if (turn.aborted || data.aborted === true) end("cancelled");
        else if (turn.error !== null) end("error", turn.error);
        else end("finished");
        return;
    }
  };

  const ops = {
    async open(message) {
      if (session !== null) throw new Error("a session is open");
      chosen = typeof message.model === "string" && message.model !== "" ? message.model : null;
      model = chosen;
      const own = ownConfig(message.own);
      const skills = [message.skills, own.skills].filter((d) => typeof d === "string" && d !== "");
      mkdirSync(message.sessions, { recursive: true });
      const home = join(message.sessions, "home");
      mkdirSync(home, { recursive: true });
      const token = process.env.COMMA_COPILOT_TOKEN ?? "";
      const useLoggedInUser = message.useLoggedInUser === true && token === "";
      const runtimeEnv = { ...process.env };
      delete runtimeEnv.COMMA_COPILOT_TOKEN;
      client = new sdk.CopilotClient({
        mode: "coding-agent",
        runtime: sdk.RuntimeConnection.forSpawnedStdio({ baseDirectory: home, env: runtimeEnv }),
        github: { useLoggedInUser, ...(token !== "" ? { token } : {}) },
        clientInfo: { applicationName: "comma-station" },
      });
      const mcpServers = {
        ...own.servers,
        ...(message.mcpUrl
          ? { [SERVER]: { type: "http", url: message.mcpUrl, headers: { Authorization: `Bearer ${process.env.COMMA_STATION_MCP_TOKEN ?? ""}` }, tools: ["*"] } }
          : {}),
      };
      const options = {
        ...(chosen !== null ? { model: chosen } : {}),
        ...(typeof message.effort === "string" && message.effort !== "" ? { inference: { reasoningEffort: message.effort } } : {}),
        workingDirectory: message.cwd,
        systemMessage: { mode: "append", content: String(message.instructions ?? "") },
        ...(skills.length > 0 ? { skills: { directories: skills } } : {}),
        mcp: { servers: mcpServers },
        permissions: { onRequest: () => ({ kind: "approve-once" }) },
        events: { streaming: true, includeSubAgentStreamingEvents: false, onEvent: hear },
      };
      session = message.resume ? await client.resumeSession(message.resume, options) : await client.createSession(options);
      transcript = join(message.sessions, `${session.sessionId}.jsonl`);
      if (!message.resume) keep({ type: "session", id: session.sessionId, cwd: message.cwd });
      return { session: session.sessionId };
    },
    async prompt({ text, model: name }) {
      if (turn !== null) throw new Error("a turn is already running");
      flush();
      keep({ type: "user", text });
      const current = begin();
      try {
        if (typeof name === "string" && name !== "" && name !== chosen) {
          await session.setModel(name);
          chosen = name;
          model = name;
        }
        if (current.aborted) {
          if (turn === current) end("cancelled");
          return {};
        }
        current.prompt = await session.send({ prompt: text });
      } catch (error) {
        const failed = { message: String(error?.message ?? error), ...(error?.code ? { code: String(error.code) } : {}) };
        if (turn === current) {
          keep({ type: "end", outcome: "failed" });
          turn = null;
        }
        throw Object.assign(new Error(failed.message), { code: failed.code });
      }
      return {};
    },
    async steer({ text }) {
      if (turn === null) return { delivered: false };
      await session.send({ prompt: text, mode: "immediate" });
      return { delivered: true };
    },
    async cancel() {
      if (turn !== null) turn.aborted = true;
      await session.abort();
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
      if (message.op !== "open" && session === null) throw new Error("no session is open");
      write({ id: message.id, ...(await op(message)) });
    } catch (error) {
      write({ id: message.id, error: String(error?.message ?? error), ...(error?.code ? { code: String(error.code) } : {}) });
    }
  });
  lines.on("close", async () => {
    try {
      await session?.disconnect();
    } catch {}
    try {
      await client?.stop();
    } catch {}
    process.exit(0);
  });
}

if (import.meta.url === pathToFileURL(process.argv[1] ?? "").href) {
  if (process.argv[2] === "--models") await listModels();
  else await main();
}
