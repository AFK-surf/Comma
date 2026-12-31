import { coreErrorMessage, type RequestFailure } from "@comma/core/request-failure";
import type { useCommaMessages } from "@comma/i18n/react";

/** Why a Swarm Task Request was refused, in words; the server diagnostic stays out of the UI. */
export function swarmRequestFailure(
  failure: RequestFailure,
  m: ReturnType<typeof useCommaMessages>
): string {
  const { code } = failure;
  if (code === "inbound_whitelist_denied")
    return m.cft_swarm_request_whitelist_denied();
  if (code === "forbidden" || code === "not_found")
    return m.cft_swarm_request_forbidden();
  return coreErrorMessage(failure, m.task_requests_failed);
}
