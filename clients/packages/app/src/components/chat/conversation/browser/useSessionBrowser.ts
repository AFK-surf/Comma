import { useCall, useTopic } from "@comma/core-client";
import type { SessionBrowserBinding } from "@comma/core/contract";
import { useCallback, useEffect, useMemo, useState } from "react";

/**
 * The ready browser, if any, that this conversation's participant runs, as the
 * core reads it: every 10 seconds while the page is visible. A hidden page lets
 * the core stop; the last answer stays shown until the core reads it again.
 *
 * The participant stays the conversation's last known one while the caller
 * names none: its status clears for a moment when the member sends, and the
 * browser it runs has not changed then.
 */
export function useSessionBrowser(
  enabled: boolean,
  workspaceId: string | undefined,
  conversationId: string | undefined,
  participantId: string | undefined
) {
  const call = useCall();
  const conversationScope = JSON.stringify([workspaceId, conversationId]);
  const [known, setKnown] = useState<{ scope: string; participant: string }>();
  if (
    participantId &&
    (known?.scope !== conversationScope || known.participant !== participantId)
  )
    setKnown({ scope: conversationScope, participant: participantId });
  const participant =
    participantId ??
    (known?.scope === conversationScope ? known.participant : undefined);
  const scope = JSON.stringify([workspaceId, conversationId, participant]);
  const [hidden, setHidden] = useState(() => document.hidden);
  useEffect(() => {
    const seen = () => setHidden(document.hidden);
    document.addEventListener("visibilitychange", seen);
    return () => document.removeEventListener("visibilitychange", seen);
  }, []);
  const target = useMemo(
    () =>
      enabled && workspaceId && conversationId && participant
        ? {
            workspace: workspaceId,
            conversation: conversationId,
            participant,
          }
        : null,
    [conversationId, enabled, participant, workspaceId]
  );
  const { value } = useTopic(
    target && !hidden ? { topic: "sessionBrowser", ...target } : null,
    { lingerMs: 0 }
  );
  // The last answer for this conversation and participant.
  const [last, setLast] = useState<{
    scope: string;
    browser: SessionBrowserBinding | null;
  }>();
  if (value && target && (last?.scope !== scope || last.browser !== value.browser))
    setLast({ scope, browser: value.browser });
  const refresh = useCallback(() => {
    if (target) void call("sessionBrowser.refresh", target).catch(() => {});
  }, [call, target]);
  return {
    browser: target && last?.scope === scope ? (last.browser ?? undefined) : undefined,
    refresh,
  };
}
