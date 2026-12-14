import { useCall } from "@comma/core-client";
import { useCallback, useEffect } from "react";
import { useMarksOf } from "../../revisionMarks";

/**
 * Settled tasks the user has acknowledged out of the chat task panel, each
 * with the run they acknowledged (when that run started). A running task
 * always shows; once it settles, "Reveal in Chat" records the task here while
 * jumping to its announcing turn, and "Dismiss" records the same
 * acknowledgement without revealing. A task that ran again since docks again,
 * and its next settle needs a fresh acknowledgement.
 *
 * They are the account's: the core keeps them with the reader's other marks
 * and the server keeps them for every device, so a row dismissed on one
 * device stays cleared on the others. Safe to lose (a row merely re-appears).
 */
const LEGACY_STORAGE_KEY = "comma.chatTaskPanelDismissed";

/** Task id → when the acknowledged run started (0 when not known). */
export type DismissedPanelTasks = ReadonlyMap<string, number>;

/** Acknowledgements this window kept in localStorage before the core kept them: handed over once, then dropped. */
function useLegacyDismissals() {
  const call = useCall();
  useEffect(() => {
    let ids: string[] = [];
    try {
      const raw = globalThis.localStorage?.getItem(LEGACY_STORAGE_KEY);
      if (raw === null || raw === undefined) return;
      const parsed: unknown = JSON.parse(raw);
      if (Array.isArray(parsed))
        ids = parsed.filter((id): id is string => typeof id === "string");
    } catch {
      // Blocked storage or a corrupted payload: nothing to hand over.
    }
    void call("marks.mark", { kind: "chatTaskDismissed", ids: ids.slice(-300) }).then(
      () => {
        try {
          globalThis.localStorage?.removeItem(LEGACY_STORAGE_KEY);
        } catch {
          // Handed over again next time, which changes nothing.
        }
      },
      () => undefined
    );
  }, [call]);
}

/** The acknowledgements of `ids` alone: the panel renders again only when one of its own Tasks' moves. */
export function useDismissedPanelTasks(ids: readonly string[]): DismissedPanelTasks {
  useLegacyDismissals();
  return useMarksOf("chatTaskDismissed", ids);
}

/**
 * Acknowledges a settled task at the run the panel shows. A task from before
 * the server kept its runs is acknowledged at 0, never at a device's time, so
 * its next run shows it again whatever the device's clock says.
 */
export function usePanelTaskDismissal() {
  const call = useCall();
  return useCallback(
    (conversationId: string, version: number) =>
      void call("marks.mark", {
        kind: "chatTaskDismissed",
        entries: [[conversationId, version]],
      }).catch(() => undefined),
    [call]
  );
}

const DISMISS_BATCH_SIZE = 300;

/**
 * Acknowledges multiple settled tasks in batched `marks.mark` calls so a
 * "Dismiss all" action hides every row at once and syncs in a single request.
 */
export function usePanelTaskBatchDismissal() {
  const call = useCall();
  return useCallback(
    (entries: readonly (readonly [string, number])[]) => {
      for (let index = 0; index < entries.length; index += DISMISS_BATCH_SIZE) {
        const chunk = entries
          .slice(index, index + DISMISS_BATCH_SIZE)
          .map(([id, version]): [string, number] => [id, version]);
        void call("marks.mark", {
          kind: "chatTaskDismissed",
          entries: chunk,
        }).catch(() => undefined);
      }
    },
    [call]
  );
}

/**
 * Reads the acknowledgements again when the reader comes back to the window,
 * so one made on another device clears its row here. The core reads at most
 * once per 30 s however often the window comes to the front.
 */
export function useRefreshPanelDismissalsWhenAttended() {
  const call = useCall();
  useEffect(() => {
    const refresh = () => {
      if (document.visibilityState !== "visible" || !document.hasFocus()) return;
      void call("marks.refresh", { kind: "chatTaskDismissed" }).catch(() => undefined);
    };
    window.addEventListener("focus", refresh);
    document.addEventListener("visibilitychange", refresh);
    return () => {
      window.removeEventListener("focus", refresh);
      document.removeEventListener("visibilitychange", refresh);
    };
  }, [call]);
}
