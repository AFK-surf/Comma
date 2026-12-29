import type { ChatMessage, ChatReplyPreview } from "@comma/chat-contract";

export type MessageGroupPosition = {
  first: boolean;
  last: boolean;
  avatarMessageId: string;
};

export type MessageReply = {
  messageId: string;
  targetId: string;
  sourceAnchorId: string;
  targetAnchorId: string;
  presentation: "line" | "preview";
  /** A member's reply: the line turns from under its target into the reply's bubble. */
  fromMember?: true;
};

/**
 * Where a reply line runs past a row: at the bubbles' text inset beside a
 * Router that shows no identity, in the avatar gutter otherwise.
 */
export type ReplyLinePlace = "bubble" | "gutter";

export type ReplyChainState = "active" | "muted" | undefined;

/** One row's place among its neighbours, as values that memo can compare. */
/** Vertical spacing tier between two adjacent visible messages in a transcript. */
export type MessageGapKind = "consecutive" | "related" | "unrelated";

export type RowRelationshipProps = {
  bubbleTail: boolean;
  groupFirst?: boolean | undefined;
  groupLast?: boolean | undefined;
  messageGap?: MessageGapKind | undefined;
  replyPreview?: ChatReplyPreview | undefined;
  replyPreviewTarget?: ChatMessage | undefined;
  replyPreviewTargetId?: string | undefined;
};

/**
 * Thread identity comes from the owner, even when the root or parent is not
 * loaded. Only a reply still being sent, which has no root yet, joins its
 * parent's.
 */
export function messageThreadRoots(
  messages: readonly ChatMessage[],
  options?: { alwaysPreviewAssistantReplies?: boolean }
) {
  const roots = new Map<string, string>();
  for (const message of messages) {
    // Committed messages keep exactly what the owner said, missing or not.
    const parent =
      message.source === "pending" ||
      (options?.alwaysPreviewAssistantReplies && message.role !== "user")
        ? message.replyToMessageId
        : undefined;
    roots.set(
      message.messageId,
      message.threadRootMessageId ??
        (parent ? (roots.get(parent) ?? parent) : message.messageId)
    );
  }
  return roots;
}

/**
 * A Router's row in a Router's chat (Home) shows no avatar or label; its reply
 * line runs at the bubbles' text inset instead of in the avatar gutter.
 */
export function hidesRouterIdentity(
  actorRole: ChatMessage["actorRole"],
  defaultActorRole: ChatMessage["actorRole"]
) {
  return defaultActorRole === "router" && (actorRole ?? defaultActorRole) === "router";
}

export function sameMessageSender(a: ChatMessage, b: ChatMessage) {
  if (a.participantId && b.participantId && a.participantId !== b.participantId) {
    return false;
  }
  return (
    a.role === b.role &&
    a.platformSource === b.platformSource &&
    a.actorRole === b.actorRole &&
    a.actorId === b.actorId &&
    a.createdBy === b.createdBy
  );
}

function isProactiveMessage(message: ChatMessage) {
  return Boolean(
    message.proactiveReceiptEligible ||
    message.parts?.some((part) => part.kind === "verification-code")
  );
}

/**
 * Classifies the vertical spacing between two adjacent visible messages from
 * first principles (shared semantics with Pion `chat.pion::message_gap_kind`):
 * - `consecutive`: same sender continuing the same thread/group, or same sender
 *   continuing linear unthreaded messages (e.g. Task / Worker multi-bubble replies
 *   or consecutive user messages) without crossing a proactive-notice boundary.
 * - `related`: different senders coupled by the same thread (e.g. a user prompt
 *   followed by its reply, or peer workers in one thread), or a linear
 *   unthreaded user -> assistant reply (excluding standalone proactive notices).
 * - `unrelated`: explicit break (timestamp / history boundary / question-answer),
 *   assistant -> user turn boundary, distinct explicit threads, different senders,
 *   or standalone proactive notification boundaries.
 */
export function messageGapKind(
  previous: ChatMessage,
  next: ChatMessage,
  options: {
    breaks?: ReadonlySet<string>;
    previousRoot: string;
    nextRoot: string;
    previousHasExplicitThread?: boolean;
    nextHasExplicitThread: boolean;
  }
): MessageGapKind {
  if (options.breaks?.has(next.messageId)) {
    return "unrelated";
  }
  const prevIsUser = previous.role === "user";
  const nextIsUser = next.role === "user";
  if (nextIsUser && !prevIsUser) {
    return "unrelated";
  }
  const sameSender = sameMessageSender(previous, next);
  if (options.previousRoot === options.nextRoot) {
    return sameSender ? "consecutive" : "related";
  }
  const prevExplicit = Boolean(options.previousHasExplicitThread);
  const nextExplicit = options.nextHasExplicitThread;
  if (prevIsUser && nextIsUser) {
    return sameSender && !prevExplicit && !nextExplicit ? "consecutive" : "unrelated";
  }
  const prevProactive = isProactiveMessage(previous);
  const nextProactive = isProactiveMessage(next);
  if (prevIsUser && !nextIsUser) {
    return !nextExplicit && !nextProactive ? "related" : "unrelated";
  }
  return sameSender &&
    !prevExplicit &&
    !nextExplicit &&
    !prevProactive &&
    !nextProactive
    ? "consecutive"
    : "unrelated";
}

/** One pass over the mounted transcript; no history reads or per-message work queues. */
export function messageRelationships(
  messages: readonly ChatMessage[],
  breaks: ReadonlySet<string> = new Set(),
  defaultActorRole?: ChatMessage["actorRole"],
  options?: {
    alwaysPreviewAssistantReplies?: boolean;
    /** A member's reply whose line another thread blocks keeps a quote of what it answers (Router threads). */
    quoteBlockedMemberReplies?: boolean;
  }
) {
  const positions = new Map<string, MessageGroupPosition>();
  const roots = messageThreadRoots(messages, options);
  const indexes = new Map(messages.map((message, index) => [message.messageId, index]));
  const groups: ChatMessage[][] = [];
  for (const message of messages) {
    const group = groups.at(-1);
    const previous = group?.at(-1);
    if (
      group &&
      previous &&
      !breaks.has(message.messageId) &&
      sameMessageSender(previous, message) &&
      roots.get(previous.messageId) === roots.get(message.messageId)
    ) {
      group.push(message);
    } else {
      groups.push([message]);
    }
  }
  for (const group of groups) {
    const avatarMessageId = group.at(-1)!.messageId;
    group.forEach((message, index) => {
      positions.set(message.messageId, {
        first: index === 0,
        last: index === group.length - 1,
        avatarMessageId: message.role === "user" ? message.messageId : avatarMessageId,
      });
    });
  }

  const replies = new Map<string, MessageReply>();
  const lastThreadAnchor = new Map<string, string>();
  let occupiedThrough = -1;
  // Each member reply's hook, by the reply's last message: the reply, what it
  // answers, and the interval occupied before it, so an Agent answering it
  // can take its place.
  const memberReplies = new Map<
    string,
    { messageId: string; target: string; occupied: number }
  >();
  for (const group of groups) {
    const first = group[0]!;
    const last = group.at(-1)!;
    const root = roots.get(first.messageId)!;
    const previousAnchor = lastThreadAnchor.get(root);
    lastThreadAnchor.set(root, last.messageId);
    // A member's own message starts its thread unless it replies into one.
    if (root === first.messageId || (first.role === "user" && !previousAnchor))
      continue;
    let anchor = previousAnchor;
    let occupied = occupiedThrough;
    // An Agent answering a member's reply continues the line from the message
    // that reply answered, and the reply's own hook gives way to it.
    const member =
      first.role !== "user" && previousAnchor
        ? memberReplies.get(previousAnchor)
        : undefined;
    if (member) {
      replies.delete(member.messageId);
      anchor = member.target;
      occupied = member.occupied;
    }
    const targetIndex = anchor === undefined ? undefined : indexes.get(anchor);
    const firstIndex = indexes.get(first.messageId)!;
    // Beside a Router that hides its identity (Home chat), reply lines run
    // vertically at the bubbles' left text inset rather than in an avatar
    // gutter. Any intervening non-user message occupies that left column, so
    // drawing a reply line past it — whether targeting an assistant row or a
    // user bubble — would cut behind an unrelated bubble or card; fall back
    // to a quoted preview instead.
    const placedBy =
      first.role === "user"
        ? targetIndex === undefined
          ? undefined
          : messages[targetIndex]
        : first;
    const obstructedByLeftBubble =
      targetIndex !== undefined &&
      placedBy !== undefined &&
      placedBy.role !== "user" &&
      hidesRouterIdentity(placedBy.actorRole, defaultActorRole) &&
      messages.slice(targetIndex + 1, firstIndex).some((item) => item.role !== "user");
    // Extend this thread from its last avatar, not from each direct parent.
    // Only another thread's intervening connector occupies this interval,
    // or a left-side bubble in the path of a bubble-inset Router line.
    // In a Collaborative Task, Worker replies always show a quoted preview
    // targeting the exact participant message they answer, so it stays clear
    // which person's message is being addressed.
    const alwaysPreviewAssistant =
      Boolean(options?.alwaysPreviewAssistantReplies) && first.role !== "user";
    const presentation =
      alwaysPreviewAssistant ||
      targetIndex === undefined ||
      targetIndex < occupied ||
      obstructedByLeftBubble
        ? "preview"
        : "line";
    // A member's reply has no preview slot: it connects only when the line is
    // clear. Where asked (Router threads), one whose line another thread blocks
    // keeps its place in the thread as a compact quote of what it answers.
    if (first.role === "user" && presentation === "preview") {
      if (!options?.quoteBlockedMemberReplies) continue;
      if (first.parts?.some((part) => part.kind === "question-answer")) continue;
      replies.set(first.messageId, {
        messageId: first.messageId,
        targetId: anchor ?? root,
        sourceAnchorId: last.messageId,
        targetAnchorId: anchor ?? root,
        presentation,
        fromMember: true,
      });
      continue;
    }
    const isQuestionAnswer =
      first.role === "user" &&
      Boolean(first.parts?.some((part) => part.kind === "question-answer"));
    if (first.role === "user" && anchor)
      memberReplies.set(last.messageId, {
        messageId: first.messageId,
        target: anchor,
        occupied: occupiedThrough,
      });
    // Option-card answers show a card citation pill above their bubble instead of
    // a cross-column connector line.
    if (isQuestionAnswer) continue;
    occupiedThrough = indexes.get(last.messageId)!;
    const targetId = alwaysPreviewAssistant
      ? (first.replyToMessageId ?? anchor ?? root)
      : presentation === "preview"
        ? root
        : anchor!;
    replies.set(first.messageId, {
      messageId: first.messageId,
      targetId,
      sourceAnchorId: last.messageId,
      targetAnchorId: anchor ?? root,
      presentation,
      ...(first.role === "user" ? { fromMember: true as const } : {}),
    });
  }
  // A line runs down from what a reply answers into the reply, past the top of
  // every message on the way and whatever heads it, such as a timestamp. Each
  // crossed message maps to the message whose row places the line: an Agent's
  // reply, or what a member's reply answers (MessageReplyLines).
  const crossedByLine = new Map<string, ChatMessage>();
  for (const reply of replies.values()) {
    if (reply.presentation !== "line") continue;
    const placedBy =
      messages[
        indexes.get(reply.fromMember ? reply.targetAnchorId : reply.messageId)!
      ]!;
    const end = indexes.get(reply.messageId)!;
    for (let index = indexes.get(reply.targetAnchorId)! + 1; index <= end; index += 1)
      crossedByLine.set(messages[index]!.messageId, placedBy);
  }
  const gaps = new Map<string, MessageGapKind>();
  for (let index = 1; index < messages.length; index += 1) {
    const previous = messages[index - 1]!;
    const next = messages[index]!;
    const previousRoot = roots.get(previous.messageId) ?? previous.messageId;
    const nextRoot = roots.get(next.messageId) ?? next.messageId;
    const previousHasExplicitThread =
      previousRoot !== previous.messageId || Boolean(previous.replyToMessageId);
    const nextHasExplicitThread =
      nextRoot !== next.messageId || Boolean(next.replyToMessageId);
    gaps.set(
      next.messageId,
      messageGapKind(previous, next, {
        breaks,
        previousRoot,
        nextRoot,
        previousHasExplicitThread,
        nextHasExplicitThread,
      })
    );
  }
  return { crossedByLine, gaps, positions, replies };
}
