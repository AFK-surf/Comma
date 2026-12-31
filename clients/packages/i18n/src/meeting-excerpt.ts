import type { CommaLocale } from "./locale";
import * as messages from "./paraglide/messages.js";

/** Inbox, feed and off-window replies have only an excerpt, without a message type. */
export function meetingExcerpt(text: string | undefined, locale: CommaLocale): string {
  const body = text?.trim() ?? "";
  if (body === "Meeting detected. Waiting for recording.")
    return messages.meeting_context_awaiting_recording(undefined, { locale });
  if (body.startsWith("Process this saved meeting recording"))
    return messages.meeting_recording_saved(undefined, { locale });
  if (body === "Meeting audio saved. Smart summary is off.")
    return messages.meeting_recording_saved_summary_off(undefined, { locale });
  if (
    body.startsWith(
      "Could not import the meeting recording from the desktop device after retries."
    )
  )
    return messages.meeting_recording_import_failed(undefined, { locale });
  return body;
}
