import type { ChatMessage, ChatTaskRun } from "@comma/core/chat";

/** A sandbox in one of these states runs nothing until someone restarts it. */
const SANDBOX_DOWN = new Set(["stopped", "lost", "failed", "ended"]);

function hasOpenQuestion(parts: ChatMessage["parts"] | undefined): boolean {
  return (
    parts?.some(
      (part) =>
        part.kind === "question" &&
        (part.state.status === "open" ||
          part.state.status === "sending" ||
          part.state.status === "failed")
    ) === true
  );
}

/**
 * Whether a Task reads as started although nobody in it reports work yet: the
 * client's own word for the gap between the Task's brief and its Worker's
 * first report, so a new Task does not look idle. It holds while the Task is
 * in progress and its newest message is still an instruction for the Worker
 * to start from (its brief, or a request the Router brought into the Task
 * from elsewhere, such as Home), or while its sandbox is starting.
 *
 * A sandbox Worker does not publish SessionActivity, so while a non-collaborative
 * sandbox Task is in progress and its sandbox is live, a delivered person follow-up,
 * a Router message, or a mid-turn Worker update (`continuesTurn`, with no open
 * question) also keeps the working indicator visible until the Worker ends its turn.
 */
export function workerStarting({
  inProgress,
  messages,
  place,
  together = false,
}: {
  /** The Task is in progress and no Loop paces its work. */
  inProgress: boolean;
  messages: readonly (Pick<
    ChatMessage,
    "actorRole" | "brief" | "continuesTurn" | "parts" | "role" | "routerRequest"
  > & { delivery?: ChatMessage["delivery"] })[];
  place: ChatTaskRun["place"] | undefined;
  /** Collaborative Tasks only wake their Worker on explicit mentions or requests. */
  together?: boolean | undefined;
}): boolean {
  if (!inProgress) return false;
  const newest = messages.at(-1);
  if (place?.kind === "sandbox") {
    if (place.state === "starting") return true;
    if (SANDBOX_DOWN.has(place.state)) return false;
    if (
      !together &&
      newest !== undefined &&
      ((newest.role === "user" && newest.delivery !== "failed") ||
        ((newest.actorRole === "router" || newest.continuesTurn === true) &&
          !hasOpenQuestion(newest.parts)))
    ) {
      return true;
    }
  }
  return newest?.brief === true || newest?.routerRequest === true;
}
