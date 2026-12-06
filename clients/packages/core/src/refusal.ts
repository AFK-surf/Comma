import { CoreError } from "@comma/core-kernel";

/** A refusal of the server's (`{error: "refused", message}`) as the core's error, with its words for the person. */
export function refusedWithWhy(failure: CoreError): CoreError {
  const refusal = failure as Partial<CoreError>;
  const why = (refusal.detail as { message?: unknown } | undefined)?.message;
  return (refusal.code === "refused" || refusal.code === "machine_offline") &&
    typeof why === "string"
    ? new CoreError(refusal.code, why, refusal.status)
    : failure;
}
