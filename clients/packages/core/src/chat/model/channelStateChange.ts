import type { ConversationChannelState } from "./conversationChannel";

/**
 * Whether the composer draft is the only field that moved. The channel's
 * draft fast path keeps every other field's identity, so identity is exact.
 */
export function isDraftOnlyChange(
  previous: ConversationChannelState,
  next: ConversationChannelState
) {
  if (previous.draft === next.draft) return false;
  const keys = Object.keys(next) as (keyof ConversationChannelState)[];
  return (
    keys.length === Object.keys(previous).length &&
    keys.every((key) => key === "draft" || previous[key] === next[key])
  );
}

/**
 * Whether an already-streaming assistant draft is the only field that moved
 * (same draftId, both `"streaming"`). `replyState` and all other projection
 * fields depend only on draft presence and status, so they remain unchanged.
 */
export function isStreamingAssistantDraftOnlyChange(
  previous: ConversationChannelState,
  next: ConversationChannelState
) {
  const prevDraft = previous.assistantDraft;
  const nextDraft = next.assistantDraft;
  if (
    !prevDraft ||
    !nextDraft ||
    prevDraft === nextDraft ||
    prevDraft.status !== "streaming" ||
    nextDraft.status !== "streaming" ||
    prevDraft.draftId !== nextDraft.draftId
  ) {
    return false;
  }
  const keys = Object.keys(next) as (keyof ConversationChannelState)[];
  return (
    keys.length === Object.keys(previous).length &&
    keys.every((key) => key === "assistantDraft" || previous[key] === next[key])
  );
}
