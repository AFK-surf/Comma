import type { ChatMediaKind } from "@comma/core/chat";
import { useCallback, useContext, useEffect, useRef, type ReactNode } from "react";
import { ChatMediaLandingOverlay } from "./ChatMediaGeneratingCard";
import { MediaLandingContext } from "./chatMediaGeneration";

/**
 * Uncovers a message's media of one kind if they came in live, each once it can
 * be seen, and ends the message's landing when none is left covered: a message
 * mounted again shows them plainly.
 */
export function useMediaLanding({
  enabled,
  ids,
  kind,
  messageId,
  settled = true,
}: {
  /** Whether this place shows an agent's own media. */
  enabled: boolean;
  /** Those that show now. One that turned out not to can no longer hold the landing. */
  ids: readonly string[];
  kind: ChatMediaKind;
  messageId: string;
  /** False while more of them may still show. */
  settled?: boolean | undefined;
}): {
  landing: boolean;
  /** The one with this id can be seen. Its `overlay` says so by itself. */
  landed: (id: string) => void;
  /** What to paint over the one with this id, if it is one of `ids` and still covered. Nothing covers a sound. */
  overlay: (id: string) => ReactNode | undefined;
} {
  const landings = useContext(MediaLandingContext);
  const landing = enabled && landings?.isLanding(kind, messageId) === true;
  const uncovered = useRef(new Set<string>());
  const shown = ids.join("\n");
  const endWhenUncovered = useCallback(() => {
    if (!landing || !settled) return;
    if (shown && !shown.split("\n").every((id) => uncovered.current.has(id))) return;
    landings?.endLanding(kind, messageId);
  }, [kind, landing, landings, messageId, settled, shown]);
  useEffect(endWhenUncovered, [endWhenUncovered]);
  const landed = useCallback(
    (id: string) => {
      uncovered.current.add(id);
      endWhenUncovered();
    },
    [endWhenUncovered]
  );
  return {
    landing,
    landed,
    overlay: (id) =>
      landing && kind !== "audio" && ids.includes(id) && !uncovered.current.has(id) ? (
        <ChatMediaLandingOverlay kind={kind} nodeId={id} onLanded={() => landed(id)} />
      ) : undefined,
  };
}
