import type { CoreError } from "@comma/core-kernel";
import type { TaskFeedErrorCode } from "./contract.ts";

/**
 * Why a list read (the task list, the Task Feed) failed, as its screens say it. `upstream_unavailable` is the desktop
 * host's own 502: the server gave no answer, it did not refuse the read.
 */
export function listErrorCode(error: CoreError): TaskFeedErrorCode {
  if (
    error.code === "network" ||
    error.code === "timeout" ||
    error.code === "upstream_unavailable"
  )
    return "network_unavailable";
  if (
    error.code === "signed_out" ||
    error.status === 401 ||
    error.code === "session_changed" ||
    error.code === "session_product_lease_unavailable"
  )
    return "session_product_lease_unavailable";
  if (error.code === "bad_response") return "protocol_mismatch";
  if (error.code === "storage") return "utility_unavailable";
  return "unknown";
}
