import type { ChatThreadSummary } from "@comma/chat-contract";
import type { ProductInboxItem } from "@comma/core-client";

/** A line of text as one line shows it: its breaks and runs of spaces as one space, no edges. */
export const squish = (text: string | null | undefined) =>
  text?.trim().replace(/\s+/g, " ") ?? "";

/**
 * The lines a row shows around its title: a small eyebrow over it (whose or what it is, with the time), the subtitle
 * under it, a small footer saying where it is. A plain row has the title and the subtitle.
 */
export type InboxRowShape = { eyebrow: boolean; subtitle: boolean; footer: boolean };

const plainShape: InboxRowShape = { eyebrow: false, subtitle: true, footer: false };
const layeredShape: InboxRowShape = { eyebrow: true, subtitle: false, footer: true };

/**
 * How a Task's row reads: when someone spoke in it (a Task together), who over what they said, in the Task; else the
 * plain two lines, its title over its latest line.
 */
export type TaskRowLayout =
  | {
      kind: "collab";
      said: string;
      speakerId: string | undefined;
      speakerName: string | undefined;
    }
  | { kind: "plain" };

export function taskRowLayout(
  item: Pick<ProductInboxItem, "latestCollabMessage">
): TaskRowLayout {
  const said = squish(item.latestCollabMessage?.text);
  if (said)
    return {
      kind: "collab",
      said,
      speakerId: squish(item.latestCollabMessage?.userId) || undefined,
      speakerName: squish(item.latestCollabMessage?.userName) || undefined,
    };
  return { kind: "plain" };
}

export const taskRowShape = (layout: TaskRowLayout): InboxRowShape =>
  layout.kind === "plain" ? plainShape : layeredShape;

/**
 * How a Router thread's row reads: its latest reply (or what waits for the reader) over the thread its first words name.
 * Where the message falls back to those first words, the footer names where the thread came from instead.
 */
export type ThreadRowLayout = {
  /** What waits for the reader stands in for the message. */
  pending: boolean;
  /** The message: the latest reply, else the thread's first words; undefined when it has neither. */
  message: string | undefined;
  /** The thread's first words, when the message did not use them. */
  thread: string | undefined;
};

export function threadRowLayout(
  summary: Pick<
    ChatThreadSummary,
    "hasPendingCard" | "lastReplyPreview" | "rootPreview"
  >
): ThreadRowLayout {
  const root = squish(summary.rootPreview);
  const latest = squish(summary.lastReplyPreview);
  const pending = summary.hasPendingCard;
  return {
    pending,
    message: latest || root || undefined,
    thread: (pending || latest) && root ? root : undefined,
  };
}

/** Every thread row has two lines: its footer is the second, as high as a plain row's subtitle. */
export const threadRowShape = (): InboxRowShape => plainShape;
