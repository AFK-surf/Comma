import type {
  ChatMessage,
  ChatTurnFailure,
  ChatTurnFailureReason,
  ConversationProjection,
} from "@comma/chat-contract";
import type { CommaConversationKind, SalixMessage } from "../api.ts";

/** The message a Task's station writes when a turn fails without a result (`SalixWeb.StationTasks`). */
export const TASK_TURN_FAILED = "task_turn_failed";

const TASK_RUN_BLOCKED = "task_run_blocked";
const TASK_RUN_SWITCHED = "task_run_switched";

const KNOWN_REASONS = new Set<ChatTurnFailureReason>([
  "failed",
  "exited",
  "oom",
  "auth",
  "rate_limit",
  "no_result",
  "other",
]);

function normalizeReason(value: unknown): ChatTurnFailureReason {
  return typeof value === "string" && KNOWN_REASONS.has(value as ChatTurnFailureReason)
    ? (value as ChatTurnFailureReason)
    : "other";
}

type PrefixRule = {
  reason: ChatTurnFailureReason;
  match: (body: string) => { detail: string } | null;
};

function exactPrefix(
  reason: ChatTurnFailureReason,
  prefixes: readonly string[]
): PrefixRule {
  return {
    reason,
    match(body) {
      for (const prefix of prefixes) {
        if (body.startsWith(prefix)) {
          return { detail: body.slice(prefix.length).trim() };
        }
      }
      return null;
    },
  };
}

// Known station failure notice templates (`systems/station/i18n/{zh,en}/station.json`).
const STATION_NOTICE_RULES: readonly PrefixRule[] = [
  exactPrefix("failed", ["这一轮出错：", "This turn failed:"]),
  exactPrefix("auth", [
    "认证失败，需要管理员检查账号：",
    "Auth failed; an admin needs to check the account:",
  ]),
  exactPrefix("rate_limit", [
    "触发额度或限流，换个账号或模型会接着做，稍后回复也可继续：",
    "Hit a usage or rate limit; continuing with another account or model, or reply later:",
  ]),
  exactPrefix("exited", [
    "agent 进程意外退出，回复可恢复：",
    "Agent process exited unexpectedly; reply to resume:",
  ]),
  {
    reason: "oom",
    match(body) {
      const zh =
        /^agent 进程可能被沙箱 Linux OOM killer 终止(?:（[^）]*）)?，请降低并发或内存占用后回复重试：([\s\S]*)$/.exec(
          body
        );
      if (zh) return { detail: zh[1]!.trim() };
      const en =
        /^Agent process was likely terminated by the sandbox Linux OOM killer(?:\s*\([^)]*\))?;\s*reduce concurrency or memory usage and reply to retry:([\s\S]*)$/i.exec(
          body
        );
      if (en) return { detail: en[1]!.trim() };
      return null;
    },
  },
  exactPrefix("no_result", [
    "这一轮没有给出结果就停了，回复可继续",
    "This turn stopped without a result; reply to continue",
  ]),
];

const CANNOT_START_PREFIXES = ["无法启动 agent：", "Couldn't start the agent:"];

const WARNING_EMOJI_PREFIX = /^⚠️?\s*/u;

function stripWarningEmoji(text: string): string | null {
  const trimmed = text.trim();
  const match = WARNING_EMOJI_PREFIX.exec(trimmed);
  if (!match) return null;
  return trimmed.slice(match[0].length).trim();
}

function matchStationNoticeBody(
  body: string,
  allowGeneric: boolean
): { reason: ChatTurnFailureReason; detail: string } | null {
  for (const rule of STATION_NOTICE_RULES) {
    const matched = rule.match(body);
    if (matched) return { reason: rule.reason, detail: matched.detail };
  }
  if (allowGeneric) {
    for (const prefix of CANNOT_START_PREFIXES) {
      if (body.startsWith(prefix)) {
        return { reason: "failed", detail: body.slice(prefix.length).trim() };
      }
    }
    return { reason: "failed", detail: body };
  }
  return null;
}

/**
 * Unwraps raw provider API error envelopes (such as Claude Code's
 * `API Error: 400 {"type":"error","error":{"message":...,"details":{"error_code":...}}}`)
 * into a human-readable message and an optional structured error code.
 */
export function unwrapProviderApiError(raw: string): {
  error: string;
  code?: string;
} {
  const trimmed = raw.trim();
  if (trimmed === "") return { error: "" };
  let error = trimmed;
  let code: string | undefined;

  const jsonStart = trimmed.indexOf("{");
  if (jsonStart >= 0) {
    const prefix = trimmed.slice(0, jsonStart).trim();
    if (prefix === "" || /^API Error:\s*\d{3}$/i.test(prefix)) {
      try {
        const parsed = JSON.parse(trimmed.slice(jsonStart)) as {
          error?: {
            code?: unknown;
            message?: unknown;
            details?: { error_code?: unknown };
          };
          message?: unknown;
          error_code?: unknown;
        };
        const msg =
          typeof parsed?.error?.message === "string"
            ? parsed.error.message.trim()
            : typeof parsed?.message === "string"
              ? parsed.message.trim()
              : "";
        if (msg !== "") error = msg;
        const parsedCode =
          typeof parsed?.error?.details?.error_code === "string"
            ? parsed.error.details.error_code.trim()
            : typeof parsed?.error?.code === "string"
              ? parsed.error.code.trim()
              : typeof parsed?.error_code === "string"
                ? parsed.error_code.trim()
                : "";
        if (parsedCode !== "") code = parsedCode;
      } catch {
        // Keep raw text when payload is not valid JSON (e.g. truncated legacy message).
      }
    }
  }

  if (
    code === undefined &&
    /claude code\b/i.test(error) &&
    /does not support this model/i.test(error) &&
    /claude update/i.test(error)
  ) {
    code = "claude_code_version_too_old";
  }

  return code ? { error, code } : { error };
}

/**
 * Parses a Salix message into a structured `ChatTurnFailure` when it represents
 * a station turn failure: either tagged by Salix (`metadata.message_type = "task_turn_failed"`)
 * or a legacy untagged `station_task` warning notice from a station before tagging shipped.
 */
export function parseSalixTurnFailure(
  message: SalixMessage,
  messageType: string | undefined,
  strippedText: string
): ChatTurnFailure | undefined {
  if (messageType === TASK_TURN_FAILED) {
    const meta = message.metadata?.[TASK_TURN_FAILED];
    const obj =
      meta && typeof meta === "object" && !Array.isArray(meta)
        ? (meta as Record<string, unknown>)
        : undefined;
    const reason = normalizeReason(obj?.reason);
    const metaError = typeof obj?.error === "string" ? obj.error.trim() : "";
    const metaCode = typeof obj?.code === "string" ? obj.code.trim() : "";
    const rawSource = metaError || strippedText;
    const strippedWarning = stripWarningEmoji(rawSource);
    const matched =
      strippedWarning !== null ? matchStationNoticeBody(strippedWarning, true) : null;
    const detail = matched ? matched.detail : rawSource.trim();
    const unwrapped = unwrapProviderApiError(detail);
    const code = metaCode || unwrapped.code;
    return {
      reason,
      error: unwrapped.error,
      ...(code ? { code } : {}),
    };
  }

  if (
    messageType !== undefined ||
    message.actor_type !== "agent" ||
    message.metadata?.kind !== "station_task" ||
    message.metadata?.declared != null
  ) {
    return undefined;
  }

  const warningBody = stripWarningEmoji(strippedText);
  if (warningBody === null) return undefined;
  const matched = matchStationNoticeBody(warningBody, false);
  if (!matched) return undefined;
  const unwrapped = unwrapProviderApiError(matched.detail);
  return {
    reason: matched.reason,
    error: unwrapped.error,
    ...(unwrapped.code ? { code: unwrapped.code } : {}),
  };
}

/**
 * Parses a station-hosted Task's system (`ember`) warning notice (`⚠️ ...`)
 * into a structured `ChatTurnFailure`.
 */
export function parseStationHostedTurnFailure(
  kind: "person" | "agent" | "system",
  text: string
): ChatTurnFailure | undefined {
  if (kind !== "system") return undefined;
  const warningBody = stripWarningEmoji(text);
  if (warningBody === null) return undefined;
  const matched = matchStationNoticeBody(warningBody, true);
  if (!matched) return undefined;
  const unwrapped = unwrapProviderApiError(matched.detail);
  return {
    reason: matched.reason,
    error: unwrapped.error,
    ...(unwrapped.code ? { code: unwrapped.code } : {}),
  };
}

export function sameTurnFailed(
  a: ChatTurnFailure | undefined,
  b: ChatTurnFailure | undefined
): boolean {
  if (a === b) return true;
  if (!a || !b) return false;
  return a.reason === b.reason && a.error === b.error && a.code === b.code;
}

/**
 * A Task whose newest station turn failed: the last word that counts is its
 * `task_turn_failed` notice, with no switch to another model (`task_run_switched`),
 * no newer `task_run_blocked`, and no other word of its Worker after it.
 */
export function taskTurnFailedOf(
  kind: CommaConversationKind | undefined,
  messages: readonly ChatMessage[]
): Pick<ConversationProjection, "taskTurnFailed"> {
  if (kind !== "agent_task") return {};
  for (let index = messages.length - 1; index >= 0; index--) {
    const message = messages[index]!;
    if (
      message.messageType === TASK_RUN_SWITCHED ||
      message.messageType === TASK_RUN_BLOCKED
    )
      return {};
    if (message.messageType === TASK_TURN_FAILED && message.turnFailed)
      return {
        taskTurnFailed: {
          messageId: message.messageId,
          ...message.turnFailed,
        },
      };
    if (message.actorRole === "worker" && message.text.trim() !== "") return {};
  }
  return {};
}
