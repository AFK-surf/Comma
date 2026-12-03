// Fake `pi` CLI (`--version` + `--mode rpc --session <file> -e <ext>`), speaking Pi 1.5 RPC (`agent_end` + `agent_settled`).
import { appendFileSync } from "node:fs";
import { createInterface } from "node:readline";

const args = process.argv.slice(2);
if (args[0] === "--version") {
  console.log(`pi ${process.env.FAKE_PI_VERSION ?? "0.48.0"} (fake)`);
  process.exit(0);
}

const dump = process.env.FAKE_DUMP;
const note = (o) => {
  if (dump) appendFileSync(dump, `${JSON.stringify(o)}\n`);
};
const send = (o) => process.stdout.write(`${JSON.stringify(o)}\n`);

note({
  started: {
    args,
    piAgentDir: process.env.PI_CODING_AGENT_DIR ?? null,
    anthropicApiKey: process.env.ANTHROPIC_API_KEY ?? null,
    mcpUrl: process.env.COMMA_STATION_MCP_URL ?? null,
    mcpToken: process.env.COMMA_STATION_MCP_TOKEN ?? null,
  },
});

const sessionIdx = args.indexOf("--session");
const sessionFile = sessionIdx >= 0 ? args[sessionIdx + 1] : "pi-sess-1.jsonl";
let holding = false;
let pendingUiFinish = null;

createInterface({ input: process.stdin }).on("line", (line) => {
  if (!line.trim()) return;
  const m = JSON.parse(line);
  note({ in: m });

  if (m.type === "get_state") {
    return send({
      type: "response",
      id: m.id,
      command: "get_state",
      success: true,
      data: {
        sessionId: "pi-sess-1",
        sessionFile,
        model: { provider: "anthropic", id: "claude-sonnet-4" },
      },
    });
  }
  if (m.type === "set_model") {
    return send({ type: "response", id: m.id, command: "set_model", success: true, data: {} });
  }
  if (m.type === "set_thinking_level") {
    return send({ type: "response", id: m.id, command: "set_thinking_level", success: true, data: {} });
  }
  if (m.type === "extension_ui_response") {
    if (pendingUiFinish) {
      const done = pendingUiFinish;
      pendingUiFinish = null;
      done();
    }
    return;
  }
  if (m.type === "prompt") {
    send({ type: "response", id: m.id, command: "prompt", success: true });
    send({ type: "agent_start" });
    if (String(m.message ?? "").includes("HOLD")) {
      holding = true;
      send({ type: "message_update", assistantMessageEvent: { type: "thinking_delta", delta: "holding pi..." } });
      return;
    }
    if (String(m.message ?? "") === "RETRY") {
      send({ type: "message_update", assistantMessageEvent: { type: "text_delta", delta: "first try " } });
      send({ type: "message_end", message: { role: "assistant", stopReason: "error", errorMessage: "529 overloaded_error" } });
      send({ type: "agent_end", messages: [], willRetry: true });
      queueMicrotask(() => {
        send({ type: "auto_retry_start", attempt: 1 });
        send({ type: "message_update", assistantMessageEvent: { type: "text_delta", delta: "retry ok" } });
        send({
          type: "message_end",
          message: { role: "assistant", model: "anthropic/claude-sonnet-4", stopReason: "stop", usage: { input: 10, output: 5 } },
        });
        send({ type: "agent_end", messages: [], willRetry: false });
        send({ type: "agent_settled", aborted: false });
      });
      return;
    }
    const finishTurn = () => {
      send({ type: "message_update", assistantMessageEvent: { type: "thinking_delta", delta: "thinking in pi" } });
      send({ type: "tool_execution_start", toolCallId: "tc-pi-1", toolName: "comma__chat_post", args: { text: "hi from pi" } });
      send({ type: "tool_execution_end", toolCallId: "tc-pi-1", toolName: "comma__chat_post", result: { content: [{ type: "text", text: "posted" }] }, isError: false });
      send({ type: "message_update", assistantMessageEvent: { type: "text_delta", delta: `pi echo: ${m.message}` } });
      send({
        type: "message_end",
        message: {
          role: "assistant",
          model: "anthropic/claude-sonnet-4",
          usage: { input: 200, cacheRead: 50, cacheWrite: 10, output: 45 },
          stopReason: "stop",
        },
      });
      send({ type: "agent_end", messages: [], willRetry: false });
      send({ type: "agent_settled", aborted: false });
    };
    if (String(m.message ?? "") === "hello pi") {
      // Emit an extension_ui_request and wait for PiSession's auto-cancel before completing the turn.
      pendingUiFinish = finishTurn;
      send({ type: "extension_ui_request", id: "ui-1", method: "confirm", title: "Approve?" });
      return;
    }
    finishTurn();
    return;
  }
  if (m.type === "steer") {
    send({ type: "response", id: m.id, command: "steer", success: true });
    if (holding) {
      holding = false;
      send({ type: "message_update", assistantMessageEvent: { type: "text_delta", delta: `pi steered: ${m.message}` } });
      send({ type: "agent_end", messages: [], willRetry: false });
      send({ type: "agent_settled", aborted: false });
    }
    return;
  }
  if (m.type === "abort") {
    send({ type: "response", id: m.id, command: "abort", success: true });
    if (holding) {
      holding = false;
      send({ type: "agent_end", messages: [], willRetry: false });
      send({ type: "agent_settled", aborted: true });
    }
    return;
  }
});
