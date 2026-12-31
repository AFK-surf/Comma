import { messages } from "@comma/i18n";
import type { WhiteboardNodeKind } from "./engine/schema";

/** Keep user titles intact. Only a missing or blank title needs a name. */
export function whiteboardMediaTitle(
  title: string | undefined,
  kind: WhiteboardNodeKind
): string {
  if (title?.trim()) return title;
  return kind === "video"
    ? messages.media_video_group()
    : messages.chat_attachment_image();
}

/** Store only the file stem. The viewer supplies a localized fallback. */
export function whiteboardMediaFileStem(fileName: string | undefined): string {
  return fileName?.replace(/\.[^.]+$/, "").trim() ?? "";
}
