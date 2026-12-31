import type { ProductInboxListResult } from "@comma/core-client";
import { useEffect } from "react";
import { productInboxErrorMessage } from "../../product-inbox";
import { getLocale, messages } from "@comma/i18n";
import { toast } from "@comma/ui/components/toast";

export type InboxLoadError = { code: string | undefined; status: number | undefined };

/**
 * Sync degradation surfaces as a persistent toast (error = sync failed,
 * warning = serving cache) that dismisses itself once live sync recovers; a
 * failed load-more does the same with its own message.
 */
export function useInboxSyncToasts(
  result: ProductInboxListResult | null,
  loadMoreError: InboxLoadError | undefined,
  onLoadMore: (() => void) | undefined
) {
  const source = result?.source;
  const syncErrorCode = result?.errorCode;
  const syncErrorStatus = result?.errorStatus;
  const syncDegraded =
    source === "error" ||
    source === "unavailable" ||
    (source === "cache" && Boolean(syncErrorCode));

  useEffect(() => {
    if (!syncDegraded) return undefined;
    const id = toast(
      () =>
        source === "cache"
          ? messages.inbox_showing_cache()
          : messages.inbox_sync_failed(),
      {
        intent: source === "cache" ? "warning" : "error",
        ...(syncErrorCode
          ? {
              description: () =>
                productInboxErrorMessage(syncErrorCode, getLocale(), syncErrorStatus),
            }
          : {}),
        duration: Number.POSITIVE_INFINITY,
        testId: "inbox-banner",
      }
    );
    return () => {
      toast.dismiss(id);
    };
  }, [source, syncDegraded, syncErrorCode, syncErrorStatus]);

  useEffect(() => {
    if (!loadMoreError) return undefined;
    const id = toast(
      () =>
        productInboxErrorMessage(loadMoreError.code, getLocale(), loadMoreError.status),
      {
        intent: "error",
        ...(onLoadMore
          ? { actions: [{ label: () => messages.common_retry(), onPress: onLoadMore }] }
          : {}),
        duration: Number.POSITIVE_INFINITY,
        testId: "inbox-load-more-error",
      }
    );
    return () => {
      toast.dismiss(id);
    };
  }, [loadMoreError, onLoadMore]);
}
