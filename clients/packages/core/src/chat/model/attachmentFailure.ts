import type { ConversationProjection } from "@comma/chat-contract";
import { getLocale, type CommaLocale } from "@comma/i18n";
import * as messages from "@comma/i18n/messages";
import { requestFailure } from "../../request-failure";

export type AttachmentError = NonNullable<
  ConversationProjection["draftAttachments"][number]["error"]
>;
export type AttachmentFailure = Exclude<AttachmentError, string>;

/** Both the request and its serialized Core failure carry code/status. Never keep the diagnostic. */
export function attachmentUploadFailure(
  error: unknown,
  limit: number | "station",
  fallback: "upload" | "admission" = "upload"
): AttachmentFailure {
  const { code, status } = requestFailure(error);
  const { detail } = (error ?? {}) as { detail?: { attachment?: { code?: unknown } } };
  if (code === "invalid_params" && detail?.attachment?.code === "unsupported")
    return { code: "unsupported" };

  if (code === "timeout") return { code: "timeout" };
  if (code === "network") return { code: "network" };
  if (code === "bad_response") return { code: "bad_response" };
  if (
    (code === "invalid_params" && detail?.attachment?.code === "too_large") ||
    status === 413 ||
    code === "too_large"
  )
    return limit === "station"
      ? { code: "station_size" }
      : { code: "too_large", limit };
  if (status === 415 || code === "unsupported") return { code: "unsupported" };
  if (status === 404 && limit !== "station") return { code: "server_unsupported" };
  return { code: fallback };
}

export function attachmentErrorMessage(
  error: AttachmentError | undefined,
  locale: CommaLocale = getLocale()
): string {
  if (typeof error === "string") return error;
  switch (error?.code) {
    case "too_many":
      return messages.chat_too_many_attachments({}, { locale });
    case "station_size":
      return messages.stations_attachment_too_large({}, { locale });
    case "too_large": {
      const bytes = error.limit;
      const mb =
        bytes % (1024 * 1024) === 0 ? bytes / (1024 * 1024) : bytes / 1_000_000;
      return messages.chat_attachment_too_large({ limit: `${mb} MB` }, { locale });
    }
    case "unsupported":
      return messages.chat_unsupported_attachment({}, { locale });
    case "server_unsupported":
      return messages.chat_server_unsupported_attachment({}, { locale });
    case "timeout":
      return messages.chat_upload_timed_out({}, { locale });
    case "network":
      return messages.chat_upload_network_failed({}, { locale });
    case "bad_response":
      return messages.common_request_bad_response({}, { locale });
    case "admission":
      return messages.chat_attachment_admission_failed({}, { locale });
    default:
      return messages.chat_upload_failed({}, { locale });
  }
}
