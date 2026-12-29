// What sending a Message into a Task together carries (`collaborations.forward`), for its dialog to show before the
// send: the words as the server keeps them (`Comma.CollaborationForwards`) and the files an Agent attached.
import type { ChatMessage } from "@comma/chat-contract";

/** A file a forwarded Message carries: its place in the Message, as the send names it. */
export type ForwardFile = {
  index: number;
  name: string;
  kind: "file" | "image";
};

export type ForwardPreview = {
  /** Its words as they arrive: no Comma markers, file lists, Comma links or workspace paths of the source. */
  text: string;
  files: ForwardFile[];
};

// As the server cuts them (`Comma.CollaborationForwards.clean/2`).
const COMMA_FENCE = /(```|~~~)comma:[\s\S]*?(?:\1|$(?![\s\S]))/gu;
const HOME_WIDGET_ATTACHED_BLOCK =
  /(?:^|\r?\n)Attached text from home_widget:[ \t]*\r?\n(?:>[^\n]*(?:\r?\n|$))+/gu;
const FILE_LINE = /^- .+ \((?:workspace file|local path): .+\)[ \t]*$/gmu;
const INTERNAL_LINK = /\[([^\]\n]*)\]\((?:comma:|\/)[^)\s]*\)/gu;
const COMMA_URI = /<?\bcomma:[^\s)\]>]*>?/gu;
const INTERNAL_PATH =
  /(?<![\w./~-])\/(?:uploads|drive|task|tasks|org|memory|workspace|\.runtime|\.conversation-attachments)(?:\/[^\s)\]"'`<>]*)?/gu;
const FILE_LIST_HEADERS = new Set([
  "Attached files in your workspace:",
  "I've attached some files:",
  "Attached local files on the sender's computer:",
]);

const basename = (path: string) =>
  path.split("/").findLast((part) => part !== "") ?? "";

/** A Message's words as a send into a Task together keeps them. */
export function forwardedText(text: string): string {
  return text
    .replace(COMMA_FENCE, "")
    .replace(HOME_WIDGET_ATTACHED_BLOCK, "\n")
    .replace(FILE_LINE, "")
    .replace(INTERNAL_LINK, "$1")
    .replace(COMMA_URI, "")
    .replace(INTERNAL_PATH, basename)
    .split("\n")
    .filter((line) => !FILE_LIST_HEADERS.has(line.trim()))
    .join("\n")
    .replace(/\n{3,}/gu, "\n\n")
    .trim();
}

/**
 * What sending `message` carries, or null for one that cannot be sent: only a person's or an Agent's Message the
 * server holds goes (no system line, nothing still sending or failed). Only the files and images an Agent attached go
 * with it; those a person's own Message names by workspace path stay behind.
 */
export function forwardPreview(
  message: Pick<
    ChatMessage,
    "actorType" | "attachments" | "delivery" | "memberChange" | "role" | "text"
  >
): ForwardPreview | null {
  const actor = message.actorType ?? (message.role === "assistant" ? "agent" : "user");
  if (actor === "system" || message.memberChange) return null;
  if (message.delivery !== "sent") return null;
  const files =
    actor === "agent"
      ? message.attachments.flatMap((attachment): ForwardFile[] =>
          attachment.attachmentIndex === undefined
            ? []
            : [
                {
                  index: attachment.attachmentIndex,
                  name: attachment.fileName ?? attachment.title ?? "",
                  kind: attachment.blockType,
                },
              ]
        )
      : [];
  const text = forwardedText(message.text);
  return text === "" && files.length === 0 ? null : { text, files };
}
