import { createContext, useCallback, useMemo, useState } from "react";
import {
  inlineMediaKindOf,
  type ChatActivity,
  type ChatMessage,
  type ChatParticipantStatus,
} from "@comma/core/chat";

export const CHAT_IMAGE_GENERATION_TOOL = "image.generate";

export interface ChatImageRevealContextValue {
  readonly revealMessageIds: ReadonlySet<string>;
  readonly markRevealed: (messageId: string) => void;
}

const EMPTY_STRING_SET: ReadonlySet<string> = new Set();

export const ChatImageRevealContext = createContext<
  ChatImageRevealContextValue | undefined
>(undefined);

export const PRIMARY_IMAGE_GENERATOR_KEY = "__primary__";

/**
 * Returns the distinct keys of every participant currently executing
 * `image.generate` (excluding `loopWake`). When no `participantStatuses`
 * entries match but primary `activity`/`participantStatus` is generating,
 * falls back to `["__primary__"]`.
 */
export function getActiveImageGeneratorKeys(
  activity: ChatActivity | undefined,
  participantStatus: ChatParticipantStatus | undefined,
  participantStatuses: readonly ChatParticipantStatus[] | undefined
): string[] {
  const keys: string[] = [];
  if (participantStatuses && participantStatuses.length > 0) {
    const seen = new Set<string>();
    for (let i = 0; i < participantStatuses.length; i += 1) {
      const p = participantStatuses[i]!;
      if (
        p.state === "active" &&
        p.loopWake !== true &&
        p.toolName === CHAT_IMAGE_GENERATION_TOOL
      ) {
        const key = p.participantId || PRIMARY_IMAGE_GENERATOR_KEY;
        if (!seen.has(key)) {
          seen.add(key);
          keys.push(key);
        }
      }
    }
    if (keys.length > 0) return keys;
  }
  if (
    activity?.status === "running" &&
    activity.phase === "execution" &&
    activity.toolName === CHAT_IMAGE_GENERATION_TOOL &&
    participantStatus?.state !== "stopped" &&
    participantStatus?.state !== "error" &&
    participantStatus?.loopWake !== true
  ) {
    return [PRIMARY_IMAGE_GENERATOR_KEY];
  }
  if (
    participantStatus?.state === "active" &&
    participantStatus.loopWake !== true &&
    participantStatus.toolName === CHAT_IMAGE_GENERATION_TOOL
  ) {
    return [PRIMARY_IMAGE_GENERATOR_KEY];
  }
  return keys;
}

/**
 * True when the active conversation has a live `image.generate` tool execution
 * running (via either Activity frame, primary ParticipantStatus, or any Task
 * ParticipantStatus). Always-on for Chat regardless of `whiteboardEnabled`.
 */
export function isImageGeneratingActivity(
  activity: ChatActivity | undefined,
  participantStatus: ChatParticipantStatus | undefined,
  participantStatuses: readonly ChatParticipantStatus[] | undefined
): boolean {
  return (
    getActiveImageGeneratorKeys(activity, participantStatus, participantStatuses)
      .length > 0
  );
}

/**
 * True while the conversation turn is still actively executing or streaming.
 * Used to keep `awaitingImage` alive across the brief window between the
 * `image.generate` tool completing and the assistant message arriving, while
 * clearing it cleanly as soon as the turn settles idle without an image.
 */
export function isConversationTurnActive(
  activity: ChatActivity | undefined,
  participantStatus: ChatParticipantStatus | undefined,
  participantStatuses: readonly ChatParticipantStatus[] | undefined,
  streaming: boolean
): boolean {
  if (streaming) return true;
  if (
    activity?.status === "running" &&
    participantStatus?.state !== "stopped" &&
    participantStatus?.state !== "error" &&
    participantStatus?.loopWake !== true
  ) {
    return true;
  }
  if (participantStatus?.state === "active" && participantStatus.loopWake !== true) {
    return true;
  }
  if (participantStatuses?.some((p) => p.state === "active" && p.loopWake !== true)) {
    return true;
  }
  return false;
}

/**
 * True when an assistant message carries at least one inline image attachment.
 */
export function messageHasImageAttachment(message: ChatMessage): boolean {
  if (message.role !== "assistant") return false;
  return message.attachments.some(
    (attachment) =>
      attachment.blockType === "image" || inlineMediaKindOf(attachment) === "image"
  );
}

export interface ChatImageGenerationState {
  readonly conversationKey: string;
  readonly awaitingImage: boolean;
  readonly arrivedThisRun: boolean;
  readonly wasGenerating: boolean;
  readonly activeGeneratorKeys: ReadonlySet<string>;
  readonly runGeneratorKeys: ReadonlySet<string>;
  readonly deliveredGeneratorKeys: ReadonlySet<string>;
  readonly watermarkImageMessageIds: ReadonlySet<string>;
  readonly watermarkTailId: string | null;
  readonly watermarkMaxCreatedAt: number;
  readonly revealMessageIds: ReadonlySet<string>;
  readonly completedRevealIds: ReadonlySet<string>;
}

export interface ChatImageGenerationInput {
  readonly conversationKey: string;
  readonly messages: readonly ChatMessage[];
  readonly isGenerating: boolean;
  readonly activeGeneratorKeys?: readonly string[] | undefined;
  readonly isTurnActive: boolean;
}

export function createChatImageGenerationState(
  conversationKey: string
): ChatImageGenerationState {
  return {
    conversationKey,
    awaitingImage: false,
    arrivedThisRun: false,
    wasGenerating: false,
    activeGeneratorKeys: EMPTY_STRING_SET,
    runGeneratorKeys: EMPTY_STRING_SET,
    deliveredGeneratorKeys: EMPTY_STRING_SET,
    watermarkImageMessageIds: EMPTY_STRING_SET,
    watermarkTailId: null,
    watermarkMaxCreatedAt: -Infinity,
    revealMessageIds: EMPTY_STRING_SET,
    completedRevealIds: EMPTY_STRING_SET,
  };
}

function collectAssistantImageMessageIds(
  messages: readonly ChatMessage[]
): Set<string> {
  const ids = new Set<string>();
  for (let i = 0; i < messages.length; i += 1) {
    const message = messages[i]!;
    if (messageHasImageAttachment(message)) {
      ids.add(message.messageId);
    }
  }
  return ids;
}

function computeMaxCreatedAt(messages: readonly ChatMessage[]): number {
  let max = -Infinity;
  for (let i = 0; i < messages.length; i += 1) {
    const ts = messages[i]!.createdAt;
    if (typeof ts === "number" && Number.isFinite(ts) && ts > max) {
      max = ts;
    }
  }
  return max;
}

function setsEqual(a: ReadonlySet<string>, b: ReadonlySet<string>): boolean {
  if (a.size !== b.size) return false;
  for (const item of a) {
    if (!b.has(item)) return false;
  }
  return true;
}

/**
 * Pure state transition for live Chat image generation tracking:
 * - Switching conversations resets all state cleanly (historical messages get 0 animation).
 * - Tracks each concurrent `image.generate` participant key independently so when Worker A
 *   delivers M1 while Worker B is still running, M1 plays its reveal while the skeleton
 *   stays visible for Worker B until M2 arrives; single-worker runs still hide the skeleton
 *   on the exact frame their image arrives (zero double card).
 * - If the turn settles idle without an image (failure/abort/text-only), `awaitingImage`
 *   clears cleanly with no stuck skeleton.
 */
export function advanceChatImageGenerationState(
  prev: ChatImageGenerationState,
  input: ChatImageGenerationInput
): ChatImageGenerationState {
  const { conversationKey, messages, isTurnActive } = input;
  const currentActiveList =
    input.activeGeneratorKeys ??
    (input.isGenerating ? [PRIMARY_IMAGE_GENERATOR_KEY] : []);
  const currentActiveSet =
    currentActiveList.length > 0 ? new Set(currentActiveList) : EMPTY_STRING_SET;
  const isGenerating = currentActiveSet.size > 0;

  let state =
    prev.conversationKey === conversationKey
      ? prev
      : createChatImageGenerationState(conversationKey);
  let changed = state !== prev;
  const prevActiveSet = state.activeGeneratorKeys;

  // 1. Live image.generate started or concurrent workers joined/left.
  if (isGenerating && !state.wasGenerating) {
    const tail = messages.length > 0 ? messages[messages.length - 1]!.messageId : null;
    state = {
      ...state,
      awaitingImage: true,
      arrivedThisRun: false,
      wasGenerating: true,
      activeGeneratorKeys: currentActiveSet,
      runGeneratorKeys: new Set(currentActiveSet),
      deliveredGeneratorKeys: EMPTY_STRING_SET,
      watermarkImageMessageIds: collectAssistantImageMessageIds(messages),
      watermarkTailId: tail,
      watermarkMaxCreatedAt: computeMaxCreatedAt(messages),
    };
    changed = true;
  } else if (isGenerating && state.wasGenerating) {
    if (!setsEqual(prevActiveSet, currentActiveSet)) {
      const nextRun = new Set(state.runGeneratorKeys);
      const nextDelivered = new Set(state.deliveredGeneratorKeys);
      let newlyStarted = false;
      for (const key of currentActiveSet) {
        nextRun.add(key);
        if (!prevActiveSet.has(key)) {
          nextDelivered.delete(key);
          newlyStarted = true;
        }
      }
      const hasUndeliveredActive = currentActiveList.some((k) => !nextDelivered.has(k));
      state = {
        ...state,
        activeGeneratorKeys: currentActiveSet,
        runGeneratorKeys: nextRun,
        deliveredGeneratorKeys: nextDelivered,
        awaitingImage: state.awaitingImage || newlyStarted || hasUndeliveredActive,
        arrivedThisRun: !hasUndeliveredActive,
      };
      changed = true;
    }
  } else if (!isGenerating && state.wasGenerating) {
    // Live image.generate stopped; keep `awaitingImage` until we check for newly arrived images below.
    state = {
      ...state,
      arrivedThisRun: false,
      wasGenerating: false,
      activeGeneratorKeys: EMPTY_STRING_SET,
    };
    changed = true;
  }

  // 2. Check for newly arrived assistant image(s) strictly after the tail watermark BEFORE
  //    clearing on idle so an atomic "tool finished + message arrived + turn idle" update
  //    still triggers the reveal, while older history prepended before `watermarkTailId`
  //    is completely ignored.
  if (state.awaitingImage) {
    let startIndex = 0;
    let useCreatedAtGuard = false;
    if (state.watermarkTailId !== null) {
      const tailIndex = messages.findIndex(
        (m) => m.messageId === state.watermarkTailId
      );
      if (tailIndex !== -1) {
        startIndex = tailIndex + 1;
      } else {
        // Fallback when the tail message itself is absent: only accept messages at or after the max timestamp.
        useCreatedAtGuard = Number.isFinite(state.watermarkMaxCreatedAt);
      }
    }

    let newlyArrived: ChatMessage[] | undefined;
    for (let i = startIndex; i < messages.length; i += 1) {
      const message = messages[i]!;
      if (
        useCreatedAtGuard &&
        typeof message.createdAt === "number" &&
        message.createdAt < state.watermarkMaxCreatedAt
      ) {
        continue;
      }
      if (
        messageHasImageAttachment(message) &&
        !state.watermarkImageMessageIds.has(message.messageId) &&
        !state.completedRevealIds.has(message.messageId) &&
        !state.revealMessageIds.has(message.messageId)
      ) {
        newlyArrived ??= [];
        newlyArrived.push(message);
      }
    }
    if (newlyArrived) {
      const nextWatermark = new Set(state.watermarkImageMessageIds);
      const nextReveal = new Set(state.revealMessageIds);
      const nextDelivered = new Set(state.deliveredGeneratorKeys);
      for (const msg of newlyArrived) {
        nextWatermark.add(msg.messageId);
        nextReveal.add(msg.messageId);

        // Attribute delivery to a specific generator key when available, otherwise
        // prefer a generator that just finished, then any remaining undelivered key.
        const actorKey = msg.actorId;
        if (
          actorKey &&
          (state.runGeneratorKeys.has(actorKey) || currentActiveSet.has(actorKey)) &&
          !nextDelivered.has(actorKey)
        ) {
          nextDelivered.add(actorKey);
        } else {
          let attributed = false;
          for (const key of state.runGeneratorKeys) {
            if (!currentActiveSet.has(key) && !nextDelivered.has(key)) {
              nextDelivered.add(key);
              attributed = true;
              break;
            }
          }
          if (!attributed) {
            for (const key of currentActiveList) {
              if (!nextDelivered.has(key)) {
                nextDelivered.add(key);
                break;
              }
            }
          }
        }
      }

      const hasUndeliveredActive = currentActiveList.some((k) => !nextDelivered.has(k));
      let hasUndeliveredInRun = false;
      for (const key of state.runGeneratorKeys) {
        if (!nextDelivered.has(key)) {
          hasUndeliveredInRun = true;
          break;
        }
      }

      state = {
        ...state,
        awaitingImage: hasUndeliveredActive || (isTurnActive && hasUndeliveredInRun),
        arrivedThisRun: isGenerating && !hasUndeliveredActive,
        deliveredGeneratorKeys: nextDelivered,
        watermarkImageMessageIds: nextWatermark,
        revealMessageIds: nextReveal,
      };
      changed = true;
    }
  }

  // 3. Turn settled idle (or failed/aborted) without producing an image: clear awaitingImage.
  if (state.awaitingImage && !isGenerating && !isTurnActive) {
    state = {
      ...state,
      awaitingImage: false,
      runGeneratorKeys: EMPTY_STRING_SET,
      deliveredGeneratorKeys: EMPTY_STRING_SET,
    };
    changed = true;
  }

  return changed ? state : prev;
}

export function markChatImageRevealed(
  prev: ChatImageGenerationState,
  messageId: string
): ChatImageGenerationState {
  if (!prev.revealMessageIds.has(messageId) && prev.completedRevealIds.has(messageId)) {
    return prev;
  }
  const nextReveal = new Set(prev.revealMessageIds);
  nextReveal.delete(messageId);
  const nextCompleted = new Set(prev.completedRevealIds);
  nextCompleted.add(messageId);
  return {
    ...prev,
    revealMessageIds: nextReveal,
    completedRevealIds: nextCompleted,
  };
}

export function useChatImageGenerationLifecycle({
  conversationKey,
  messages,
  activity,
  participantStatus,
  participantStatuses,
  streaming,
}: {
  conversationKey: string;
  messages: readonly ChatMessage[];
  activity: ChatActivity | undefined;
  participantStatus: ChatParticipantStatus | undefined;
  participantStatuses: readonly ChatParticipantStatus[] | undefined;
  streaming: boolean;
}): {
  showSkeleton: boolean;
  revealContextValue: ChatImageRevealContextValue;
} {
  const activeGeneratorKeys = getActiveImageGeneratorKeys(
    activity,
    participantStatus,
    participantStatuses
  );
  const isGenerating = activeGeneratorKeys.length > 0;
  const isTurnActive = isConversationTurnActive(
    activity,
    participantStatus,
    participantStatuses,
    streaming
  );

  const [state, setState] = useState<ChatImageGenerationState>(() =>
    advanceChatImageGenerationState(createChatImageGenerationState(conversationKey), {
      conversationKey,
      messages,
      isGenerating,
      activeGeneratorKeys,
      isTurnActive,
    })
  );

  const nextState = advanceChatImageGenerationState(state, {
    conversationKey,
    messages,
    isGenerating,
    activeGeneratorKeys,
    isTurnActive,
  });
  if (nextState !== state) {
    setState(nextState);
  }

  const markRevealed = useCallback((messageId: string) => {
    setState((current) => markChatImageRevealed(current, messageId));
  }, []);

  const revealContextValue = useMemo<ChatImageRevealContextValue>(
    () => ({
      revealMessageIds: nextState.revealMessageIds,
      markRevealed,
    }),
    [nextState.revealMessageIds, markRevealed]
  );

  return {
    showSkeleton: isGenerating && !nextState.arrivedThisRun,
    revealContextValue,
  };
}
