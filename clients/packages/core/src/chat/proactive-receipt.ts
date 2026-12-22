// A receipt that the person used a proactive message in Home (`chat.recordProactiveInteraction`): they copied its
// verification code, or opened its link. It says only which, never the code or the link, and nothing waits on it.
import { lazySchema } from "@comma/chat-contract";
import { utf8 } from "@comma/core-kernel";
import { Effect } from "effect";
import { z } from "zod";
import { route } from "../api.ts";
import type { Ctx } from "../ctx.ts";

const id = lazySchema(() => z.string().min(1).max(256));

export const proactiveInteractionInputSchema = lazySchema(() =>
  z.object({
    groupId: id,
    conversationId: id,
    messageId: id,
    action: z.enum(["copied", "link_opened"]),
  })
);

/** Sends the receipt once. A failure is dropped: the person's action already happened, and no one is told. */
export function recordProactiveInteraction(
  ctx: Ctx,
  input: z.output<typeof proactiveInteractionInputSchema>
): Effect.Effect<null> {
  return Effect.gen(function* () {
    const account = yield* ctx.session.account();
    yield* ctx.api.raw(
      account,
      "POST",
      route`/v1/comma/groups/${input.groupId}/conversations/${input.conversationId}/messages/${input.messageId}/interactions`,
      {
        headers: [["content-type", "application/json"]],
        body: utf8(JSON.stringify({ action: input.action })),
      }
    );
  }).pipe(Effect.ignore, Effect.as(null));
}
