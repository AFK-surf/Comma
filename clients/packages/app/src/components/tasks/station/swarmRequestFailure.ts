import type { useCommaMessages } from "@comma/i18n/react";

/** Why a Swarm Task Request was refused, in words; a refusal it does not know keeps the core's message. */
export function swarmRequestFailure(
  failure: unknown,
  m: ReturnType<typeof useCommaMessages>
): string {
  const { code, message } = (failure ?? {}) as { code?: string; message?: string };
  if (code === "inbound_whitelist_denied")
    return m.cft_swarm_request_whitelist_denied();
  if (code === "forbidden" || code === "not_found")
    return m.cft_swarm_request_forbidden();
  return message || m.task_requests_failed();
}
