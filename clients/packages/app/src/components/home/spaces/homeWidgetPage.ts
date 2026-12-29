import { chatMessagePartSchema } from "@comma/chat-contract";
import type { HomeWidget } from "@comma/core-client";
import type { HomeDynamicUiPart, HomeWidgetRecord } from "./homeLayoutModel";

/**
 * The page a stored widget shows. The store keeps the page itself; one it could
 * not read has the chat message it came with, and is read from there.
 */
export function dynamicUiPartOf(row: HomeWidget): HomeWidgetRecord["ui"] {
  const { state_json: state, ui_payload: payload, ui_ref: ref } = row;
  if (payload) {
    const { summary, version } = payload;
    const contentId = ref || row.id;
    return {
      groupId: row.workspace_id,
      payload,
      part: {
        kind: "dynamic-ui",
        uiRef: contentId,
        contentId,
        title: row.title || undefined,
        summary: typeof summary === "string" ? summary : row.title,
        version: typeof version === "number" ? version : 1,
        conversationId: row.source_conversation_id ?? "",
        messageId: row.source_message_id ?? "",
        attachmentIndex: 0,
      },
    };
  }
  const part = chatMessagePartSchema.safeParse(state.part);
  if (!part.success || part.data.kind !== "dynamic-ui") return undefined;
  return {
    groupId: typeof state.group_id === "string" ? state.group_id : row.workspace_id,
    part: part.data satisfies HomeDynamicUiPart,
  };
}
