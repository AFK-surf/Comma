import type { ChatRuntimeSession, ConversationProjection } from "@comma/chat-contract";

/**
 * A validated runtime session with only its draft replaced. The transcript
 * objects are reused, so a keystroke neither rebuilds nor re-validates them.
 */
export function withSessionDraft(
  session: ChatRuntimeSession,
  draft: string,
  draftEpoch: number
): ChatRuntimeSession {
  return {
    ...session,
    draftEpoch,
    state: { ...session.state, draft },
    ...(session.surfaceProjections
      ? {
          surfaceProjections: session.surfaceProjections.map((projection) => ({
            ...projection,
            state: { ...projection.state, draft },
          })),
        }
      : {}),
  };
}

/**
 * A validated runtime session with only its streaming `assistantDraft` updated.
 * All other projection fields keep their exact identity so streaming deltas skip
 * full-transcript projection and diffing.
 */
export function withSessionAssistantDraft(
  session: ChatRuntimeSession,
  assistantDraft: NonNullable<ConversationProjection["assistantDraft"]>,
  revision: number
): ChatRuntimeSession {
  return {
    ...session,
    revision,
    state: { ...session.state, assistantDraft },
    ...(session.surfaceProjections
      ? {
          surfaceProjections: session.surfaceProjections.map((projection) =>
            projection.state.assistantDraft
              ? {
                  ...projection,
                  state: { ...projection.state, assistantDraft },
                }
              : projection
          ),
        }
      : {}),
  };
}
