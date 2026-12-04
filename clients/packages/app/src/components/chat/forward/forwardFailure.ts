import type { useCommaMessages } from "@comma/i18n/react";

/** Why a Message did not go into a Task together, in words: never a server's code (`collaborations.forward`). */
export function forwardFailure(
  failure: unknown,
  m: ReturnType<typeof useCommaMessages>
): string {
  const { code, status } = (failure ?? {}) as { code?: string; status?: number };
  if (code === "task_closed") return m.collab_forward_failed_closed();
  if (code === "file_too_large" || status === 413)
    return m.collab_forward_failed_too_large();
  if (status === 403) return m.collab_forward_failed_forbidden();
  if (status === 404) return m.collab_forward_failed_not_found();
  return m.collab_forward_failed();
}
