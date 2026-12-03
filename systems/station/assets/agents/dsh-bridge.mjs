// The station's protocol driver inside DeepSeek Harness (a Cordis plugin dsh loads from the path its patch names:
// agents/dsh.ts). One line of JSON per message on stdin and stdout, for the one session of the process:
//   in:  {id, op: "open", cwd, resume?, provider?, model?, effort?}   -> {id, session} | {id, error, lacks?}
//        (lacks: "tools" where it was refused for the station's tools not being mounted)
//        {id, op: "prompt" | "steer", text}   a message for the next turn, or for the running turn's next step
//        {id, op: "cancel"}                   stops the running turn (it ends aborted)
//   out: {id, ...} answers; {ev: "event", type, data} the session's turns and tool calls as dsh commits them;
//        {ev: "stream", frame} the model's output as it streams (text, thinking, a call's input).
// Plain JavaScript that imports nothing of dsh's: dsh loads it from the station's directory, where its packages do not
// resolve.
import { randomUUID } from "node:crypto";
import { createInterface } from "node:readline";

export const name = "comma-bridge";
export const inject = ["agents", "loader"];

const EVENTS = new Set(["turn/start", "turn/end", "tool/call", "tool/result"]);
const RESULT_CHARS = 64 * 1024;
const ACTIVE = 2;

const userMessage = (text) => {
  const content = Object.freeze([Object.freeze({ type: "text", text })]);
  return Object.freeze({ content, source: Object.freeze({ kind: "user" }), role: "user", id: randomUUID() });
};

function clipped(data) {
  const content = data?.message?.content;
  if (!Array.isArray(content)) return data;
  const cut = content.map((c) => (typeof c?.text === "string" && c.text.length > RESULT_CHARS ? { ...c, text: c.text.slice(0, RESULT_CHARS) } : c));
  return { ...data, message: { ...data.message, content: cut } };
}

function reasons(error) {
  const said = [];
  for (let e = error; e !== undefined && e !== null && said.length < 4; e = e.cause) said.push(String(e?.message ?? e));
  return said.join(": ");
}

const lacking = (message) => Object.assign(new Error(message), { lacks: "tools" });

async function mounted(ctx, id) {
  if (id === undefined || id === "") return;
  await ctx.loader.await();
  let entry;
  for (const e of ctx.loader.entries()) if (e.options?.id === id) entry = e;
  if (!entry?.fiber) throw lacking(`dsh did not load its plugin ${id} (the station's tools)`);
  try {
    await entry.fiber.await();
  } catch (error) {
    throw lacking(`the station's tools could not be mounted (${reasons(error)})`);
  }
  if (entry.fiber.state !== ACTIVE) throw lacking(`dsh did not start its plugin ${id} (the station's tools)`);
}

export function driver(ctx, config, write) {
  let agent = null;
  let handle = null;

  ctx.on("session/event", (session, event) => {
    if (agent === null || session.id !== agent.session.id || !EVENTS.has(event.type)) return;
    write({ ev: "event", type: event.type, data: event.type === "tool/result" ? clipped(event.data) : event.data });
  });
  ctx.on("agent/assistant-stream", ({ agent: from, frame }) => {
    if (agent === null || from?.id !== agent.id) return;
    if (frame?.type === "chunk" && frame.chunk?.type === "finish") return;
    write({ ev: "stream", frame });
  });

  const ops = {
    async open({ cwd, resume, provider, model, effort }) {
      if (agent !== null) throw new Error("a session is open");
      await mounted(ctx, config?.tools);
      const agentOptions = provider && model ? { provider, model, ...(effort ? { reasoningEffort: effort } : {}) } : undefined;
      handle = resume
        ? await ctx.agents.resume({ resumeSessionId: resume, agentOptions })
        : await ctx.agents.create({ sessionId: randomUUID(), meta: { cwd }, agentOptions });
      agent = handle.agent;
      if (resume && agentOptions && agent.model?.select) {
        agent.model.select(agentOptions);
        const running = agent.model.current?.();
        if (running && (running.provider !== provider || running.model !== model)) {
          throw new Error(`resumed on ${running.provider}/${running.model}, not ${provider}/${model}`);
        }
      }
      return { session: agent.session.id };
    },
    prompt({ text }) {
      agent.followup(userMessage(text));
      return {};
    },
    steer({ text }) {
      agent.steer(userMessage(text));
      return {};
    },
    cancel() {
      agent.cancel({ kind: "user" });
      return {};
    },
  };

  return {
    async line(line) {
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
        write({ id: message.id, error: String(error?.message ?? error), ...(error?.lacks ? { lacks: error.lacks } : {}) });
      }
    },
    closed: () => handle?.dispose() ?? Promise.resolve(),
  };
}

export function apply(ctx, config) {
  process.stdin.on("error", () => {});
  process.stdout.on("error", () => {});
  const { line, closed } = driver(ctx, config, (message) => process.stdout.write(`${JSON.stringify(message)}\n`));
  const lines = createInterface({ input: process.stdin });
  lines.on("line", line);
  lines.on("close", () => {
    void closed().finally(() => process.exit(0));
  });
}
