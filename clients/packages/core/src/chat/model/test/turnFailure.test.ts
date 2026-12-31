import { describe, expect, it } from "vitest";
import type { SalixMessage } from "../../api";
import { normalizeServerMessages } from "../conversationChannel";
import {
  TASK_TURN_FAILED,
  parseStationHostedTurnFailure,
  taskTurnFailedOf,
  unwrapProviderApiError,
} from "../turnFailure";

const CLAUDE_OUTDATED_RAW =
  'API Error: 400 {"type":"error","error":{"type":"invalid_request_error","message":"Claude Code 2.1.72 does not support this model; version 2.1.280 or newer is required. Run \'claude update\', or update the Claude desktop app, then try again.","details":{"error_code":"claude_code_version_too_old"}},"request_id":"req_011ChqbQxXnmAU1rop7gPUin"}';

const CLAUDE_OUTDATED_CLEAN =
  "Claude Code 2.1.72 does not support this model; version 2.1.280 or newer is required. Run 'claude update', or update the Claude desktop app, then try again.";

function stationMessage(
  id: string,
  text: string,
  metadata: Record<string, unknown> = { kind: "station_task" }
): SalixMessage {
  return {
    message_id: id,
    seq: Number(id.replace(/\D/g, "")) || 1,
    actor_type: "agent",
    agent_id: "agt_worker",
    role_label: "worker",
    kind: "message",
    created_at: 1_700_000_000_000,
    content: [{ type: "text", text }],
    metadata,
  };
}

describe("station turn failure parsing and projection", () => {
  it("unwraps Anthropic API Error JSON envelopes and keeps plain errors intact", () => {
    expect(unwrapProviderApiError(CLAUDE_OUTDATED_RAW)).toEqual({
      error: CLAUDE_OUTDATED_CLEAN,
      code: "claude_code_version_too_old",
    });
    expect(unwrapProviderApiError(CLAUDE_OUTDATED_CLEAN)).toEqual({
      error: CLAUDE_OUTDATED_CLEAN,
      code: "claude_code_version_too_old",
    });
    expect(unwrapProviderApiError("API Error: 401 invalid x-api-key")).toEqual({
      error: "API Error: 401 invalid x-api-key",
    });
  });

  it("parses tagged task_turn_failed and legacy station ⚠️ failure notices without continuing the turn", () => {
    const messages = normalizeServerMessages(
      [
        stationMessage("m1", `⚠️ 这一轮出错：${CLAUDE_OUTDATED_RAW}`, {
          kind: "station_task",
          message_type: TASK_TURN_FAILED,
          task_turn_failed: { reason: "failed" },
        }),
        stationMessage("m2", `⚠️ 这一轮出错：${CLAUDE_OUTDATED_RAW}`, {
          kind: "station_task",
        }),
        stationMessage("m3", "⚠️ 认证失败，需要管理员检查账号：401 invalid token", {
          kind: "station_task",
        }),
        stationMessage("m4", "⚠️ 这一轮没有给出结果就停了，回复可继续", {
          kind: "station_task",
        }),
        stationMessage("m5", "⚠️ 注意：这个操作有风险，请先确认。", {
          kind: "station_task",
        }),
      ],
      [],
      "agent_task",
      "task_1"
    );

    expect(messages[0]!.messageType).toBe(TASK_TURN_FAILED);
    expect(messages[0]!.turnFailed).toEqual({
      reason: "failed",
      error: CLAUDE_OUTDATED_CLEAN,
      code: "claude_code_version_too_old",
    });
    expect(messages[0]!.continuesTurn).toBeUndefined();

    expect(messages[1]!.messageType).toBe(TASK_TURN_FAILED);
    expect(messages[1]!.turnFailed).toEqual({
      reason: "failed",
      error: CLAUDE_OUTDATED_CLEAN,
      code: "claude_code_version_too_old",
    });
    expect(messages[1]!.continuesTurn).toBeUndefined();

    expect(messages[2]!.messageType).toBe(TASK_TURN_FAILED);
    expect(messages[2]!.turnFailed).toEqual({
      reason: "auth",
      error: "401 invalid token",
    });

    expect(messages[3]!.messageType).toBe(TASK_TURN_FAILED);
    expect(messages[3]!.turnFailed).toEqual({
      reason: "no_result",
      error: "",
    });

    // Normal Worker text starting with ⚠️ is NOT misclassified as a station failure notice.
    expect(messages[4]!.messageType).toBeUndefined();
    expect(messages[4]!.turnFailed).toBeUndefined();
    expect(messages[4]!.continuesTurn).toBe(true);
  });

  it("tracks standing taskTurnFailed until a model switch or a newer Worker reply", () => {
    const failed = normalizeServerMessages(
      [
        stationMessage("m1", `⚠️ This turn failed: ${CLAUDE_OUTDATED_RAW}`, {
          kind: "station_task",
          message_type: TASK_TURN_FAILED,
          task_turn_failed: { reason: "failed" },
        }),
      ],
      [],
      "agent_task",
      "task_1"
    );
    expect(taskTurnFailedOf("agent_task", failed).taskTurnFailed).toEqual({
      messageId: "m1",
      reason: "failed",
      error: CLAUDE_OUTDATED_CLEAN,
      code: "claude_code_version_too_old",
    });

    const recovered = normalizeServerMessages(
      [
        stationMessage("m1", `⚠️ This turn failed: ${CLAUDE_OUTDATED_RAW}`, {
          kind: "station_task",
          message_type: TASK_TURN_FAILED,
          task_turn_failed: { reason: "failed" },
        }),
        stationMessage("m2", "Fixed and verified.", {
          kind: "station_task",
          declared: "all_done",
        }),
      ],
      [],
      "agent_task",
      "task_1"
    );
    expect(taskTurnFailedOf("agent_task", recovered).taskTurnFailed).toBeUndefined();

    const switched = normalizeServerMessages(
      [
        stationMessage("m1", `⚠️ This turn failed: ${CLAUDE_OUTDATED_RAW}`, {
          kind: "station_task",
          message_type: TASK_TURN_FAILED,
          task_turn_failed: { reason: "failed" },
        }),
        {
          message_id: "m2",
          seq: 2,
          actor_type: "system",
          kind: "message",
          created_at: 1_700_000_000_001,
          content: [{ type: "text", text: "Switched" }],
          metadata: { message_type: "task_run_switched" },
        },
      ],
      [],
      "agent_task",
      "task_1"
    );
    expect(
      taskTurnFailedOf("agent_task", switched.slice(0, 1)).taskTurnFailed
    ).toBeDefined();
    expect(taskTurnFailedOf("agent_task", switched).taskTurnFailed).toBeUndefined();
  });

  it("parses station-hosted ember warning notices", () => {
    expect(
      parseStationHostedTurnFailure("system", `⚠️ 这一轮出错：${CLAUDE_OUTDATED_RAW}`)
    ).toEqual({
      reason: "failed",
      error: CLAUDE_OUTDATED_CLEAN,
      code: "claude_code_version_too_old",
    });
    expect(parseStationHostedTurnFailure("agent", "⚠️ Normal warning")).toBeUndefined();
  });

  it("parses structured worker_task_failure_detail and legacy worker_task_failure reports", () => {
    const messages = normalizeServerMessages(
      [
        stationMessage(
          "w1",
          "I stopped without a result: the model service could not continue this request (LLM provider returned HTTP 429). Nothing more will happen on this Task until it receives a new message.",
          {
            worker_task_failure: true,
            worker_task_failure_detail: {
              reason: "rate_limit",
              http_status: 429,
              cause: "LLM provider returned HTTP 429",
            },
          }
        ),
        stationMessage(
          "w2",
          "I stopped without a result: the model service could not continue this request (LLM provider returned HTTP 503). Nothing more will happen on this Task until it receives a new message.",
          {
            worker_task_failure: true,
            worker_task_failure_detail: {
              reason: "model_failed",
              cause: "LLM provider returned HTTP 503",
            },
          }
        ),
        stationMessage(
          "w3",
          "I stopped without a result: the runtime ended this execution because my responses stopped making progress. Nothing more will happen on this Task until it receives a new message.",
          {
            worker_task_failure: true,
            worker_task_failure_detail: {
              reason: "guard_parked",
              guard: "runaway_guard_parked",
            },
          }
        ),
        stationMessage(
          "w4",
          "I stopped without a result: this Task cannot run (insufficient_credits). This is not a temporary provider failure.",
          {
            worker_task_failure: true,
            worker_task_failure_detail: { reason: "insufficient_credits" },
          }
        ),
        // Legacy messages without worker_task_failure_detail
        stationMessage(
          "w5",
          "I stopped without a result: the model service could not continue this request (LLM provider returned HTTP 429). Nothing more will happen on this Task until it receives a new message.",
          { worker_task_failure: true }
        ),
        stationMessage(
          "w6",
          "I stopped without a result: the model service could not continue this request (the model was still producing output (its answer or reasoning) when the time limit for one request ended it). Nothing more will happen on this Task until it receives a new message.",
          { worker_task_failure: true }
        ),
        stationMessage(
          "w7",
          "I stopped without a result: this Task cannot run (model_unavailable: no enabled profile serves claude). This is not a temporary provider failure. Call agent.models...",
          { worker_task_failure: true }
        ),
        stationMessage(
          "w8",
          "I stopped without a result: the runtime ended this execution because my responses stopped making progress. Nothing more will happen on this Task until it receives a new message.",
          { worker_task_failure: true }
        ),
        stationMessage("w9", "Unexpected custom failure text", {
          worker_task_failure: true,
        }),
        stationMessage(
          "w10",
          "I stopped without a result: the model service could not continue this request (the model did not answer in time). Nothing more will happen on this Task until it receives a new message.",
          { worker_task_failure: true }
        ),
        stationMessage(
          "w11",
          "I stopped without a result: the model service could not continue this request (upstream socket closed unexpectedly). Nothing more will happen on this Task until it receives a new message.",
          { worker_task_failure: true }
        ),
        stationMessage("w12", "ignored", {
          worker_task_failure: true,
          worker_task_failure_detail: {
            reason: "timeout",
            cause: "the model did not answer in time",
          },
        }),
        stationMessage("w13", "ignored", {
          worker_task_failure: true,
          worker_task_failure_detail: {
            reason: "timeout_producing",
            cause: "the model was still producing output",
          },
        }),
        stationMessage("w14", "ignored", {
          worker_task_failure: true,
          worker_task_failure_detail: {
            reason: "model_failed",
            http_status: 503,
            cause: "request 14290 failed",
          },
        }),
        stationMessage("w15", "ignored", {
          worker_task_failure: true,
          worker_task_failure_detail: {
            reason: "model_failed",
            cause: "arbitrary upstream english error",
          },
        }),
      ],
      [],
      "agent_task",
      "task_1"
    );

    expect(messages[0]!.messageType).toBe(TASK_TURN_FAILED);
    expect(messages[0]!.turnFailed).toEqual({
      reason: "rate_limit",
      code: "worker_rate_limit",
      error: "HTTP 429",
    });

    expect(messages[1]!.turnFailed).toEqual({
      reason: "failed",
      code: "worker_model_failed",
      error: "HTTP 503",
    });

    expect(messages[2]!.turnFailed).toEqual({
      reason: "no_result",
      code: "worker_guard_parked",
      error: "",
    });

    expect(messages[3]!.turnFailed).toEqual({
      reason: "failed",
      code: "worker_insufficient_credits",
      error: "",
    });

    expect(messages[4]!.turnFailed).toEqual({
      reason: "rate_limit",
      code: "worker_rate_limit",
      error: "HTTP 429",
    });

    expect(messages[5]!.turnFailed).toEqual({
      reason: "failed",
      code: "worker_timeout_producing",
      error: "",
    });

    expect(messages[6]!.turnFailed).toEqual({
      reason: "failed",
      code: "worker_model_unavailable",
      error: "",
    });

    expect(messages[7]!.turnFailed).toEqual({
      reason: "no_result",
      code: "worker_guard_parked",
      error: "",
    });

    expect(messages[8]!.turnFailed).toEqual({
      reason: "failed",
      code: "worker_model_failed",
      error: "",
    });

    expect(messages[9]!.turnFailed).toEqual({
      reason: "failed",
      code: "worker_timeout",
      error: "",
    });

    expect(messages[10]!.turnFailed).toEqual({
      reason: "failed",
      code: "worker_model_failed",
      error: "",
    });

    expect(messages[11]!.turnFailed).toEqual({
      reason: "failed",
      code: "worker_timeout",
      error: "",
    });

    expect(messages[12]!.turnFailed).toEqual({
      reason: "failed",
      code: "worker_timeout_producing",
      error: "",
    });

    expect(messages[13]!.turnFailed).toEqual({
      reason: "failed",
      code: "worker_model_failed",
      error: "HTTP 503",
    });

    expect(messages[14]!.turnFailed).toEqual({
      reason: "failed",
      code: "worker_model_failed",
      error: "",
    });

    expect(taskTurnFailedOf("agent_task", [messages[0]!]).taskTurnFailed).toEqual({
      messageId: "w1",
      reason: "rate_limit",
      code: "worker_rate_limit",
      error: "HTTP 429",
    });
  });
});
