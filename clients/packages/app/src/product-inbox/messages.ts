import type { ProductInboxListResult } from "@comma/core-client";
import { baseLocale, messages, type CommaLocale } from "@comma/i18n";

export function productInboxUnavailableResult(
  errorCode: NonNullable<ProductInboxListResult["errorCode"]>
): ProductInboxListResult {
  return { errorCode, items: [], source: "unavailable" };
}

/** What the person reads for a failed read of the list. `status` is the HTTP status the server refused it with. */
export function productInboxErrorMessage(
  errorCode: ProductInboxListResult["errorCode"] | string,
  locale: CommaLocale = baseLocale,
  status?: number
): string {
  switch (errorCode) {
    case "network_unavailable":
      return messages.product_inbox_network_unavailable({}, { locale });
    case "protocol_mismatch":
      return messages.product_inbox_protocol_mismatch({}, { locale });
    case "session_product_lease_unavailable":
      return messages.product_inbox_session_lease_unavailable({}, { locale });
    case "utility_unavailable":
      return messages.product_inbox_utility_unavailable({}, { locale });
    default:
      return status === undefined
        ? messages.product_inbox_unavailable({}, { locale })
        : messages.product_inbox_unavailable_status({ status }, { locale });
  }
}
