import type { ChatThreadParticipant } from "@comma/chat-contract";
import { cx } from "@comma/ui/components/utils";
import { useContext } from "react";
import { CommaAuthContext } from "../auth-context";
import { CommaProductMark } from "../CommaProductMark";

const MAX_SHOWN = 4;

/** A person's first letter, as their face where none is known. */
function initialOf(name: string | undefined) {
  const letter = name?.trim().match(/\p{L}|\p{N}/u)?.[0];
  return letter ? letter.toLocaleUpperCase() : "";
}

function participantKey(participant: ChatThreadParticipant, index: number) {
  return (
    participant.userId ??
    participant.agentId ??
    `${participant.actorType}:${participant.authorName ?? ""}:${index}`
  );
}

/**
 * Who took part in a thread, most recent first: up to four 20px faces, each over the next. The Router wears the
 * Comma mark; a person their own face or initials.
 */
export function ThreadParticipants({
  className,
  participants,
}: {
  className?: string | undefined;
  participants: readonly ChatThreadParticipant[];
}) {
  const auth = useContext(CommaAuthContext);
  const shown = participants.slice(0, MAX_SHOWN);
  if (shown.length === 0) return null;
  return (
    <span aria-hidden className={cx("comma-thread-participants", className)}>
      {shown.map((participant, index) => {
        const self =
          participant.actorType === "user" &&
          (!participant.userId || participant.userId === auth?.userId);
        return (
          <span
            className="comma-thread-participant"
            data-kind={participant.actorType === "user" ? "user" : "agent"}
            key={participantKey(participant, index)}
            style={{ zIndex: MAX_SHOWN - index }}
          >
            {participant.actorType === "user" ? (
              <span className="comma-thread-participant-initial">
                {initialOf(
                  self
                    ? (auth?.userDisplayName ??
                        participant.authorName ??
                        auth?.userEmail)
                    : participant.authorName
                )}
              </span>
            ) : (
              <CommaProductMark />
            )}
          </span>
        );
      })}
    </span>
  );
}
