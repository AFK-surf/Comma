import * as messages from "@comma/i18n/messages";

export type RequestFailure = { code: string | undefined; status: number | undefined };

/** Keep the facts common to a rejected call and a failed topic. The diagnostic can include private paths. */
export function requestFailure(error: unknown): RequestFailure {
  const { code, status } = (error ?? {}) as { code?: unknown; status?: unknown };
  const name = typeof code === "string" ? code : undefined;
  const httpStatus =
    typeof status === "number"
      ? status
      : name && /^http_[45]\d\d$/.test(name)
        ? Number(name.slice(5))
        : undefined;
  if (httpStatus === 408 || httpStatus === 504)
    return { code: "timeout", status: httpStatus };
  return {
    code: name === "network_unavailable" ? "network" : name,
    status: httpStatus,
  };
}

export function coreErrorMessage(
  error: unknown,
  fallback: () => string = messages.common_request_failed
): string {
  const { code, status } = requestFailure(error);
  if (code === "timeout") return messages.common_request_timeout();
  if (code === "network") return messages.auth_network_unavailable();
  if (code === "bad_response") return messages.common_request_bad_response();
  if (code === "github_not_connected") return messages.coding_github_not_connected();
  if (status !== undefined && status >= 400 && status < 600)
    return messages.common_request_status({ status });
  return fallback();
}

/** Only for operations whose contract names the provider's explanation for the person. */
export function refusalMessage(error: unknown) {
  const message = (error as { detail?: { message?: unknown } } | null)?.detail?.message;
  return typeof message === "string" && message.trim() ? message : undefined;
}
