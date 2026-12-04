import type { CommaLocale } from "@comma/i18n";
import type { useCommaMessages } from "@comma/i18n/react";
import { formatAttachmentSize } from "../thread/attachments/attachmentLabels";

type Messages = ReturnType<typeof useCommaMessages>;

/**
 * Why a document snapshot was not imported or refreshed, in words the person can act on: never a server's code.
 * `connect`: the way out is to connect (or connect again) their own Feishu or Lark account in the Team Workspace.
 */
export function docImportFailure(
  failure: unknown,
  m: Messages,
  locale: CommaLocale
): { message: string; connect: boolean } {
  const { code, detail } = (failure ?? {}) as { code?: string; detail?: unknown };
  const said = (detail ?? {}) as { scope?: unknown; limit_bytes?: unknown };
  switch (code) {
    case "feishu_not_connected":
      return { message: m.doc_import_error_not_connected_feishu(), connect: true };
    case "lark_not_connected":
      return { message: m.doc_import_error_not_connected_lark(), connect: true };
    case "feishu_reauthorization_required":
      return { message: m.doc_import_error_reauthorize_feishu(), connect: true };
    case "lark_reauthorization_required":
      return { message: m.doc_import_error_reauthorize_lark(), connect: true };
    // The server names the missing scope when it knows it, and says null when it does not.
    case "doc_scope_missing":
      return {
        message:
          typeof said.scope === "string" && said.scope !== ""
            ? m.doc_import_error_scope({ scope: said.scope })
            : m.doc_import_error_scope_unknown(),
        connect: true,
      };
    case "doc_access_denied":
      return { message: m.doc_import_error_access_denied(), connect: false };
    case "doc_not_found":
      return { message: m.doc_import_error_not_found(), connect: false };
    case "unsupported_doc_type":
      return { message: m.doc_import_error_unsupported(), connect: false };
    case "doc_too_large": {
      const size =
        typeof said.limit_bytes === "number"
          ? formatAttachmentSize(said.limit_bytes, locale)
          : null;
      return {
        message: size
          ? m.doc_import_error_too_large({ size })
          : m.doc_import_error_too_large_unknown(),
        connect: false,
      };
    }
    case "invalid_doc_url":
      return { message: m.doc_import_link_invalid(), connect: false };
    case "task_closed":
      return { message: m.doc_import_error_task_closed(), connect: false };
    case "doc_fetch_failed":
      return { message: m.doc_import_error_fetch_failed(), connect: false };
    default:
      return { message: m.doc_import_failed(), connect: false };
  }
}
