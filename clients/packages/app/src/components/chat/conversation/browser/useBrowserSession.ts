import { useCall, useTopic } from "@comma/core-client";
import { useEffect, useRef, useState } from "react";
import type {
  BrowserViewInput as BrowserInput,
  SessionBrowserBinding as BrowserBinding,
} from "@comma/core/contract";
import { agentBrowserId, agentBrowserViewerId } from "./agentBrowserPlace";
import { useBrowserStream } from "./useBrowserStream";

const ignore = () => undefined;

/**
 * One viewer's session with an agent's browser: the tab it shows, who controls
 * that tab, and the reader's input while they do. The core reads the tabs,
 * streams the tab and sends the input (`browserView`); the parent keys the
 * viewer by browser, so a different browser mounts a new session.
 */
export function useBrowserSession(
  workspaceId: string,
  binding: BrowserBinding,
  onRefresh: () => void,
  onClosed?: () => void
) {
  const call = useCall();
  const [browser] = useState(binding);
  const browserId = agentBrowserId(workspaceId, browser);
  const viewerId = agentBrowserViewerId(browserId);
  const view = {
    workspace: workspaceId,
    agent: browser.agent_id,
    session: browser.session_id,
    viewer: viewerId,
  };
  // Brief linger preserves the live stream, frame, and control lease across
  // synchronous inline <-> floating <-> docked surface transitions.
  const { value } = useTopic({ topic: "browserView", ...view }, { lingerMs: 50 });
  const alive = useRef(true);
  const onRefreshRef = useRef(onRefresh);
  onRefreshRef.current = onRefresh;
  const onClosedRef = useRef(onClosed);
  onClosedRef.current = onClosed;
  const notifiedClosed = useRef(false);
  useEffect(() => {
    alive.current = true;
    return () => {
      alive.current = false;
    };
  }, []);
  const notifyClosed = () => {
    if (!alive.current || notifiedClosed.current) return;
    notifiedClosed.current = true;
    onRefreshRef.current();
    onClosedRef.current?.();
  };
  const closed = value?.closed === true;
  useEffect(() => {
    if (closed) {
      notifyClosed();
    } else {
      notifiedClosed.current = false;
    }
  }, [closed]);
  const { canvas, viewport, presented, decodeError } = useBrowserStream(
    value?.frame ?? null,
    value?.tab ?? ""
  );
  const controlling = value?.controlling ?? false;

  const command = (
    operation: "take_control" | "return_control" | "close" | "clear_storage"
  ) => {
    if (operation === "close" || operation === "clear_storage")
      notifiedClosed.current = false;
    void call("browserView.command", { ...view, operation }).then(
      ({ closed: done }) => {
        if (done) notifyClosed();
      },
      ignore
    );
  };

  const resolveDialog = (
    action: "accept" | "dismiss",
    promptText?: string,
    expectedTab = value?.tab ?? "",
    expectedDialogId = value?.dialog?.id
  ) => {
    if (!expectedTab) return;
    const normalizedDialogId =
      expectedDialogId !== undefined && String(expectedDialogId) !== ""
        ? String(expectedDialogId)
        : undefined;
    void call("browserView.dialog", {
      ...view,
      tab: expectedTab,
      ...(normalizedDialogId !== undefined ? { dialogId: normalizedDialogId } : {}),
      action,
      ...(promptText !== undefined ? { promptText } : {}),
    }).then(({ closed: done }) => {
      if (done) notifyClosed();
    }, ignore);
  };

  const sendInput = (
    input: BrowserInput,
    targetTab = value?.tab ?? ""
  ): Promise<boolean> => {
    if (!controlling) return Promise.resolve(false);
    return call("browserView.input", {
      ...view,
      tab: targetTab,
      input,
    }).then(
      (accepted) => accepted === true,
      () => false
    );
  };

  return {
    ackRestoredText: (seq: number) => {
      void call("browserView.ackRestoredText", { ...view, seq }).catch(ignore);
    },
    browser,
    canvas,
    clearStorage: () => command("clear_storage"),
    closeBrowser: () => command("close"),
    controlling,
    decodeError,
    dialog: value?.dialog ?? null,
    dialogPending: value?.dialogPending ?? false,
    restoredText: value?.restoredText ?? "",
    restoredTab: value?.restoredTab ?? "",
    restoredTextSeq: value?.restoredTextSeq ?? 0,
    error: value?.error ?? undefined,
    // The screen shows the tab once its first frame has come.
    hasFrame: value?.frame != null,
    frameReady: presented,
    pending: value?.pending ?? false,
    switchingTab: value?.switchingTab ?? false,
    reconnect: () => {
      void call("browserView.reconnect", view).catch(ignore);
      onRefresh();
    },
    resolveDialog,
    selectTab: (tabId: string) => {
      void call("browserView.selectTab", { ...view, tab: tabId }).catch(ignore);
    },
    // Input reaches the tab one command at a time, in order, while this reader
    // still controls the same tab.
    send: (input: BrowserInput, targetTab = value?.tab ?? "") => {
      void sendInput(input, targetTab);
    },
    sendInput,
    // Logins and site storage are shared across the Workspace's tasks unless
    // this browser runs with temporary storage.
    sharedStorage: browser.shared_storage !== false,
    status: value?.status ?? "loading",
    storageError:
      value && "storageError" in value ? value.storageError : binding.storage_error,
    tab: value?.tab ?? "",
    tabs: value?.tabs ?? [],
    toggleControl: () => command(controlling ? "return_control" : "take_control"),
    viewport,
  };
}
