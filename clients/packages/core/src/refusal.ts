import type { CommaLocale } from "@comma/i18n";
import { station_task_machine_offline } from "@comma/i18n/messages";
import { CoreError } from "@comma/core-kernel";

/** A refusal of the server's (`{error: "refused", message}`) as the core's error, with its words for the person. */
export function refusedWithWhy(failure: CoreError, locale: CommaLocale): CoreError {
  const refusal = failure as Partial<CoreError>;
  if (refusal.code === "machine_offline") {
    return new CoreError(
      refusal.code,
      station_task_machine_offline({}, { locale }),
      refusal.status
    );
  }
  const why = (refusal.detail as { message?: unknown } | undefined)?.message;
  return refusal.code === "refused" && typeof why === "string"
    ? new CoreError(refusal.code, why, refusal.status, { message: why })
    : failure;
}
