import type { ChatMessage } from "@comma/core/chat";
import type { useCommaMessages } from "@comma/i18n/react";

type Source = Pick<ChatMessage, "messageType" | "text" | "platformSource">;

export function classifyMeetingMessage(message: Source) {
  if (message.platformSource) return;
  switch (message.messageType) {
    case "meeting_context":
      return message.text.trim() === "Meeting detected. Waiting for recording."
        ? "awaiting_recording"
        : undefined;
    case "meeting_recording":
      if (message.text.trim() === "Meeting audio saved. Smart summary is off.")
        return "recording_saved_summary_off";
      if (isRecordingPrompt(message.text)) return "recording_instructions";
      return;
    case "meeting_recording_failed":
      return "recording_failed";
  }
}

function isRecordingPrompt(text: string) {
  return text.trimStart().startsWith("Process this saved meeting recording");
}

export function resolveMeetingMessageText(
  message: Source,
  api: ReturnType<typeof useCommaMessages>,
  hasAttachments = false
): string | undefined {
  switch (classifyMeetingMessage(message)) {
    case "awaiting_recording":
      return api.meeting_context_awaiting_recording();
    case "recording_saved_summary_off":
      return api.meeting_recording_saved_summary_off();
    case "recording_failed":
      return api.meeting_recording_import_failed();
    case "recording_instructions":
      return hasAttachments ? "" : api.meeting_recording_saved();
  }
}
