// A conversation read ahead of its opening (the Tasks page prepares the ones it shows): its last 24 messages, read once
// for each call (`chat.prepare`), as a window shows them. The window keeps what it was answered for the conversation's
// first frame; the conversation itself is read again once it opens. A conversation whose last messages are all
// private delivery records answers nothing: they cannot say its transcript is empty.
//
// Bounds: one read per call, at most 24 messages; the caller bounds how many it asks for at a time.
import { lazySchema } from "@comma/chat-contract";
import type { CoreError } from "@comma/core-kernel";
import { Effect } from "effect";
import { z } from "zod";
import {
  commaConversationSchema,
  type CommaConversation,
} from "../comma/api-schemas.ts";
import { conversationBasePath, membershipsKnown } from "../collaborations.ts";
import type { Ctx } from "../ctx.ts";
import {
  normalizeServerMessages,
  type ChatMessage,
} from "./model/conversationChannel.ts";
import { transcriptMessages } from "./model/taskActivity.ts";
import { readKeptPreparedConversation } from "./persist.ts";

const MESSAGE_LIMIT = 24;
const MAX_PEEK_KEPT_TARGETS = 6;
const id = lazySchema(() => z.string().min(1).max(256));

export const prepareInputSchema = lazySchema(() =>
  z.object({ groupId: id, conversationId: id })
);

export const peekKeptInputSchema = lazySchema(() =>
  z.object({
    targets: z
      .array(z.object({ groupId: id, conversationId: id }))
      .max(MAX_PEEK_KEPT_TARGETS),
  })
);

/** A conversation's canonical fields (without its messages) and its last messages, as a window shows them. */
export type PreparedConversation = {
  conversation: CommaConversation;
  messages: ChatMessage[];
};

export function readPreparedConversation(
  ctx: Ctx,
  input: z.output<typeof prepareInputSchema>
): Effect.Effect<PreparedConversation | null, CoreError> {
  return Effect.gen(function* () {
    const account = yield* ctx.session.account();
    yield* membershipsKnown(ctx);
    const conversation = yield* ctx.api.request(
      account,
      "GET",
      `${conversationBasePath(ctx, input)}?message_limit=${MESSAGE_LIMIT}`,
      commaConversationSchema
    );
    const raw = conversation.messages ?? [];
    const messages = transcriptMessages(
      normalizeServerMessages(raw, [], conversation.kind, conversation.id)
    );
    if (messages.length === 0 && (conversation.message_count ?? raw.length) > 0)
      return null;
    return { conversation: { ...conversation, messages: [] }, messages };
  });
}

/**
 * Reads already-persisted local snapshots for up to six conversations (`chat.peekKept`)
 * without making any network request. Leaves server reconciliation to `chat.prepare`
 * and live conversation channels.
 */
export function readKeptPreparedConversations(
  ctx: Ctx,
  input: z.output<typeof peekKeptInputSchema>
): Effect.Effect<PreparedConversation[], CoreError> {
  return Effect.gen(function* () {
    if (input.targets.length === 0) return [];
    const account = yield* ctx.session.account();
    const seen = new Set<string>();
    const results: PreparedConversation[] = [];
    for (const target of input.targets) {
      const key = `${target.groupId}\u0000${target.conversationId}`;
      if (seen.has(key)) continue;
      seen.add(key);
      const kept = readKeptPreparedConversation(account, target, MESSAGE_LIMIT);
      if (kept) results.push(kept);
    }
    return results;
  });
}
