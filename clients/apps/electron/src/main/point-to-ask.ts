import { screenContextSchema, type ScreenContext } from "@comma/chat-contract";
import type { Calls, ChatViewValue, QuickChatMessage } from "@comma/core/contract";
import type { CommaLocalFileRef } from "@comma/core/chat";
import {
  defaultPointToAskShortcut,
  type AppPreferences,
  type GlobalShortcutBinding,
  type PointToAskAction,
  type PointToAskView,
} from "@comma/native-bridge";
import type {
  ScreenBounds,
  ScreenPointerHit,
  ScreenPointerPlatform,
  ScreenPointerSnapshot,
} from "../../native/macos/ScreenPointer";
import type { MainClock } from "./clock";
import type { OpenCommaShortcut } from "./open-comma-shortcut";

type Action = { selection: number; command: PointToAskAction };
export type PointToAskProvider = {
  act(input: Action): void | Promise<void>;
  appIcon(input: { bundleId: string }): Promise<string | null>;
  dictationTicket(_input?: void): Promise<{ ticket: string; url: string } | null>;
  transcribeDictation(input: { audio: Uint8Array }): Promise<{ transcript: string }>;
};
type Home = Pick<
  NonNullable<ChatViewValue["state"]>,
  "messages" | "assistantDraft" | "activity"
>;
type Send = Calls["quickChat.sendMessage"]["params"];
export type PointToAskWindow = {
  originX: number;
  originY: number;
  cursor?: { x: number; y: number } | undefined;
  anchor(target: ScreenBounds): { x: number; y: number };
  setInteractive(value: boolean): void;
  paint(height: number, target?: ScreenBounds): void;
  show(): void;
  close(): void;
};
export type PointToAskDeps = {
  clock: MainClock;
  pointer(): ScreenPointerPlatform | undefined;
  shortcut: Pick<OpenCommaShortcut, "set" | "dispose">;
  prewarm(): void;
  destroyWindow(): void;
  currentScope(): string | undefined;
  openWindow(cancel: () => void, onBlur?: () => void): PointToAskWindow;
  openMain(workspace?: string): void;
  publish(view: PointToAskView | null): void;
  subscribeHome(
    workspace: string,
    update: (home: Home) => void,
    failed: () => void
  ): Promise<() => void>;
  prepareScreenshotRef(
    workspace: string,
    png: string,
    assertCurrent: () => void
  ): Promise<CommaLocalFileRef>;
  sendMessage(req: Send): Promise<QuickChatMessage>;
  readAppIcon?: ((bundleId: string) => Promise<string | undefined>) | undefined;
  dictationTicket?: (() => Promise<{ ticket: string; url: string } | null>) | undefined;
  transcribeDictation?: ((audio: Uint8Array) => Promise<string>) | undefined;
  initialShortcut?: GlobalShortcutBinding | undefined;
  logger?:
    | { warn(message: string, context?: Record<string, unknown>): void }
    | undefined;
  onShortcutStatusChanged?:
    | ((status: AppPreferences["pointToAskShortcutStatus"]) => void)
    | undefined;
};

export function createPickerFocusGuard(win: {
  isVisible(): boolean;
  isFocused(): boolean;
}) {
  let active: { focused: boolean; onBlur?: (() => void) | undefined } | undefined;
  return {
    begin: (onBlur?: () => void) => void (active = { focused: false, onBlur }),
    markFocused: () => void (active && (active.focused = true)),
    onFocus: () => void (active && win.isVisible() && (active.focused = true)),
    onBlur: () => {
      if (!active?.focused || !win.isVisible() || win.isFocused()) return;
      active.focused = false;
      active.onBlur?.();
    },
    end: () => void (active = undefined),
  };
}

export function computeAnchoredBounds(
  t: ScreenBounds,
  wa: { x: number; y: number; width: number; height: number },
  height: number
) {
  // Match the transparent shadow insets of PointToAskWindow.
  const side = 96,
    top = 64,
    foot = 128;
  const width = Math.min(420 + 2 * side, wa.width);
  height = Math.min(Math.ceil(height), wa.height);
  const bottom = wa.y + wa.height - height;
  const below = Math.max(wa.y, t.y + t.h + 8 - top);
  const above = Math.min(bottom, t.y - height - 8 + foot);
  return {
    width,
    height,
    x: Math.round(Math.max(wa.x, Math.min(t.x - side, wa.x + wa.width - width))),
    y: Math.round(below <= bottom ? below : above >= wa.y ? above : bottom),
  };
}

function mapRegionNotice(
  snap: ScreenPointerSnapshot | undefined
): PointToAskView["regionNotice"] {
  const reason = snap?.abortReason;
  if (reason === "no_screen_recording") return "no_screen_recording";
  if (reason === "occluded") return "occluded";
  if (
    snap?.protected ||
    reason === "password_manager" ||
    reason === "ax_protected" ||
    reason === "no_accessibility"
  )
    return "protected";
  return "capture_failed";
}

export class PointToAskController implements PointToAskProvider {
  #enabled = false;
  #shortcut: GlobalShortcutBinding;
  #shortcutStatus: AppPreferences["pointToAskShortcutStatus"];
  #pointer: ScreenPointerPlatform | undefined;
  #cancelPrewarm: (() => void) | undefined;
  #selection = 0;
  #blank = false;
  #close: (() => void) | undefined;
  #action: ((a: PointToAskAction) => Promise<void>) | undefined;
  constructor(private readonly deps: PointToAskDeps) {
    this.#shortcut =
      deps.initialShortcut === undefined
        ? defaultPointToAskShortcut
        : deps.initialShortcut;
  }
  get enabled() {
    return this.#enabled;
  }
  get shortcutStatus() {
    return this.#shortcutStatus;
  }
  #setShortcutStatus(status: AppPreferences["pointToAskShortcutStatus"]) {
    if (status === this.#shortcutStatus) return;
    this.#shortcutStatus = status;
    this.deps.onShortcutStatusChanged?.(status);
  }
  #warnShortcut(error: unknown) {
    this.deps.logger?.warn("Point to Ask global shortcut registration failed.", {
      error: error instanceof Error ? error.message : String(error),
    });
  }
  setShortcut(
    next: GlobalShortcutBinding,
    options?: { allowUnavailable?: boolean }
  ): AppPreferences["pointToAskShortcutStatus"] {
    if (!this.#enabled) {
      this.#shortcut = next;
      return undefined;
    }
    try {
      this.deps.shortcut.set(next);
    } catch (error) {
      this.#warnShortcut(error);
      if (options?.allowUnavailable) {
        this.deps.shortcut.dispose();
        this.#shortcut = next;
        this.#shortcutStatus = "unavailable";
        return "unavailable";
      }
      throw error;
    }
    this.#shortcut = next;
    return (this.#shortcutStatus = next === null ? "unset" : "registered");
  }
  restoreShortcut(
    shortcut: GlobalShortcutBinding,
    status: AppPreferences["pointToAskShortcutStatus"]
  ) {
    this.#shortcut = shortcut;
    this.#shortcutStatus = this.#enabled ? status : undefined;
    if (!this.#enabled) return;
    if (status === "registered") this.deps.shortcut.set(shortcut);
    else this.deps.shortcut.dispose();
  }
  setEnabled(enabled: boolean) {
    if (enabled === this.#enabled) return;
    this.#enabled = enabled;
    const d = this.deps;
    if (!enabled) {
      this.#cancelPrewarm?.();
      this.#cancelPrewarm = undefined;
      d.shortcut.dispose();
      this.#setShortcutStatus(undefined);
      this.cancel();
      this.#blank = false;
      this.#pointer = undefined;
      d.destroyWindow();
      return;
    }
    this.#pointer = d.pointer();
    try {
      d.shortcut.set(this.#shortcut);
      this.#setShortcutStatus(this.#shortcut === null ? "unset" : "registered");
    } catch (error) {
      this.#warnShortcut(error);
      this.#setShortcutStatus("unavailable");
    }
    this.#cancelPrewarm = d.clock.setTimer(1500, d.prewarm);
  }
  act({ selection, command }: Action) {
    if (!this.#enabled) return;
    if (command.action === "ready" && !this.#action) this.#blank = true;
    if (command.action === "ready" || selection === this.#selection)
      return this.#action?.(command);
  }
  async appIcon({ bundleId }: { bundleId: string }): Promise<string | null> {
    return (await this.deps.readAppIcon?.(bundleId)) ?? null;
  }
  async dictationTicket(): Promise<{ ticket: string; url: string } | null> {
    if (!this.#enabled || !this.#close || !this.deps.currentScope())
      throw new Error("Point & Ask selection inactive");
    return (await this.deps.dictationTicket?.()) ?? null;
  }
  async transcribeDictation({
    audio,
  }: {
    audio: Uint8Array;
  }): Promise<{ transcript: string }> {
    if (!this.#enabled || !this.#close || !this.deps.currentScope())
      throw new Error("Point & Ask selection inactive");
    if (!this.deps.transcribeDictation) return { transcript: "" };
    return { transcript: await this.deps.transcribeDictation(audio) };
  }
  cancel() {
    this.#close?.();
  }
  startPicking() {
    if (!this.#enabled) return;
    this.cancel();
    const d = this.deps;
    const workspace = d.currentScope();
    const pointer = this.#pointer;
    if (!workspace || !pointer) return d.openMain();
    // The window owns one selection. Closing it invalidates every async continuation.
    const current = () => this.#close === close;
    let unsubscribe: (() => void) | undefined;
    let cancelHover: (() => void) | undefined;
    let cancelAutoClose: (() => void) | undefined;
    const close = () => {
      if (!current()) return;
      this.#close = this.#action = undefined;
      cancelHover?.();
      cancelAutoClose?.();
      cancelAutoClose = undefined;
      pointer.endSession();
      unsubscribe?.();
      win.close();
      d.publish(null);
    };
    const openMain = () => {
      if (current()) {
        close();
        d.openMain(workspace);
      }
    };
    const onBlur = () =>
      void (current() && (view.mode === "picking" || view.anchor) && close());
    const win = d.openWindow(close, onBlur);
    this.#close = close;
    pointer.beginSession();
    const view: PointToAskView = {
      selection: ++this.#selection,
      mode: "picking",
      originX: win.originX,
      originY: win.originY,
      appName: "",
      summary: "",
      protectedTarget: false,
      status: "ready",
      draftText: "",
      messages: [],
    };
    const publish = () => {
      d.publish({ ...view });
      view.appIcon = undefined;
    };
    let lastHover = -Infinity;
    let noticeUntil = -Infinity;
    let cachedIcon: string | undefined;
    let hit: ScreenPointerHit | undefined;
    let fillTarget: { pid: number; windowId: number; bounds: ScreenBounds } | undefined;
    let filling = false;
    let context: ScreenContext | undefined;
    let prepared: Promise<[void, void] | void> | undefined;
    let hoverId = 0;
    let selectingRegion = false;
    let file: CommaLocalFileRef | undefined;
    let request: Send | undefined;
    let latest: string | undefined;
    let pending: string | undefined;
    let home: Home | undefined;
    const ids = new Set<string>();

    // A chatView is a complete snapshot, including replies that arrived before the ACK.
    // An unattributed reply counts only after the accepted question in transcript order.
    const project = () => {
      if (!pending || !home) return;
      const questionId = pending;
      const question = home.messages.findIndex((m) => m.messageId === questionId);
      const answer = home.messages.find(
        (m) => m.role === "assistant" && m.sourceMessageIds?.includes(questionId)
      );
      const draft = home.assistantDraft?.sourceMessageIds?.includes(questionId)
        ? home.assistantDraft
        : undefined;
      const activity = home.activity?.sourceMessageIds?.includes(questionId)
        ? home.activity
        : undefined;
      const stream = draft ?? activity;
      const source = answer ?? stream;
      const mixed = source?.sourceMessageIds?.some((id) => !ids.has(id));
      view.draftText = "";
      view.activitySummary = undefined;
      if (answer) {
        pending = undefined;
        view.status = mixed ? "mixed_done" : "answered";
        if (!mixed) {
          latest = answer.messageId;
          view.messages = [
            ...view.messages,
            { role: "assistant", id: latest, text: answer.text },
          ];
        }
      } else if (
        question >= 0 &&
        home.messages.some(
          (m, i) =>
            i > question && m.role === "assistant" && !m.sourceMessageIds?.length
        )
      ) {
        view.status = "missing_source";
      } else if (stream) {
        view.status = mixed ? "mixed_pending" : "streaming";
        if (!mixed) {
          view.draftText = draft?.text ?? "";
          view.activitySummary =
            activity?.summaryClass === "public"
              ? activity.summary || undefined
              : undefined;
        }
      } else view.status = "sending";
      publish();
    };
    const check = () => {
      if (!current() || workspace !== d.currentScope())
        throw new Error("Selection closed");
    };
    const subscribe = async () => {
      const stop = await d.subscribeHome(
        workspace,
        (v) => {
          if (current()) {
            home = v;
            project();
          }
        },
        close
      );
      if (!current()) return stop();
      unsubscribe = stop;
    };
    const capture = async (
      ...args: Parameters<ScreenPointerPlatform["snapshotAsync"]>
    ) => {
      const snap = await pointer.snapshotAsync(...args);
      check();
      const parsed = screenContextSchema.safeParse(snap.screenContext);
      if (
        snap.aborted ||
        snap.stale ||
        snap.protected ||
        snap.windowOnly !== args[8] ||
        !parsed.success ||
        Buffer.byteLength(JSON.stringify(parsed.data)) > 16384
      )
        return close();
      context = parsed.data;
      if (!snap.windowOnly && !snap.protected && snap.editable) {
        fillTarget = {
          pid: args[2],
          windowId: args[3],
          bounds: { x: args[4], y: args[5], w: args[6], h: args[7] },
        };
        view.editableTarget = { mode: snap.hasSelection ? "replace" : "insert" };
      } else {
        fillTarget = undefined;
        view.editableTarget = undefined;
      }
      publish();
      if (!snap.windowOnly && snap.screenshotPngBase64)
        file = await d.prepareScreenshotRef(workspace, snap.screenshotPngBase64, check);
      check();
    };
    const dispatch = async (req: Send) => {
      try {
        check();
        const reply = await d.sendMessage(Object.freeze(req));
        if (!current()) return;
        if (reply.workspace_id !== workspace || !reply.message_id) return openMain();
        pending = reply.message_id;
        ids.add(pending);
        project();
      } catch {
        if (current()) {
          view.status = "error";
          publish();
        }
      }
    };
    this.#action = async (a) => {
      switch (a.action) {
        case "ready":
          view.appIcon = cachedIcon;
          return publish();
        case "interactive":
          if (view.anchor) win.setInteractive(a.value);
          return;
        case "paint":
          if (a.mode === view.mode && !view.anchor)
            win.paint(a.height, view.mode === "panel" ? view.bounds : undefined);
          return;
        case "cancel":
          return close();
        case "openMain":
          return openMain();
        case "hover": {
          if (view.mode !== "picking" || selectingRegion) return;
          cancelHover?.();
          const delay = 10 - (d.clock.now() - lastHover);
          if (delay > 0) {
            cancelHover = d.clock.setTimer(delay, () => {
              if (current()) void this.#action?.(a);
            });
            return;
          }
          lastHover = d.clock.now();
          const id = ++hoverId;
          const next = await pointer
            .hitTestAsync(a.x, a.y, view.bundleId ?? "")
            .catch(() => {
              if (id === hoverId) close();
            });
          if (!current() || id !== hoverId || !next) return;
          hit = next;
          view.bounds = hit.bounds;
          view.appName = hit.appName ?? "";
          cachedIcon =
            hit.bundleId !== view.bundleId ? hit.appIcon : (hit.appIcon ?? cachedIcon);
          view.bundleId = hit.bundleId;
          view.appIcon = hit.appIcon;
          view.summary = hit.windowOnly ? "" : (hit.summary ?? "");
          view.protectedTarget = hit.protected;
          view.editableTarget = undefined;
          if (d.clock.now() >= noticeUntil) view.regionNotice = undefined;
          return publish();
        }
        case "select": {
          if (
            view.mode !== "picking" ||
            selectingRegion ||
            !hit?.found ||
            hit.protected ||
            !hit.bounds
          )
            return;
          const { pid, windowId: wid, windowOnly } = hit;
          if (!pid || !wid) return;
          const { x, y, w, h } = hit.bounds;
          cancelHover?.();
          ++hoverId;
          noticeUntil = -Infinity;
          view.regionNotice = undefined;
          view.fillBack = undefined;
          view.editableTarget = undefined;
          fillTarget = undefined;
          view.mode = "panel";
          view.anchor = win.anchor(hit.bounds);
          publish();
          win.setInteractive(false);
          prepared = Promise.all([
            capture(a.x, a.y, pid, wid, x, y, w, h, windowOnly),
            subscribe(),
          ]).catch(close);
          await prepared;
          return;
        }
        case "selectRegion": {
          if (view.mode !== "picking" || selectingRegion) return;
          selectingRegion = true;
          cancelHover?.();
          ++hoverId;
          noticeUntil = -Infinity;
          view.regionNotice = undefined;
          const prevBundleId = view.bundleId;
          const snap = await pointer
            .snapshotRegionAsync(a.x, a.y, a.w, a.h)
            .catch(() => undefined);
          selectingRegion = false;
          if (!current() || view.mode !== "picking") return;
          const parsed = screenContextSchema.safeParse(snap?.screenContext);
          const b = parsed.success ? parsed.data.target?.bounds : undefined;
          const png = snap?.screenshotPngBase64;
          if (
            !snap ||
            snap.aborted ||
            snap.stale ||
            snap.protected ||
            !png ||
            !parsed.success ||
            !b ||
            Buffer.byteLength(JSON.stringify(parsed.data)) > 16384
          ) {
            const reason =
              snap?.abortReason ??
              (!snap
                ? "ipc_error"
                : snap.stale
                  ? "stale"
                  : snap.protected
                    ? "protected"
                    : !png
                      ? "no_screenshot"
                      : "invalid_context");
            d.logger?.warn("point-to-ask.selectRegion.aborted", {
              reason,
              bundleId: prevBundleId,
            });
            hit = view.bounds = view.bundleId = view.appIcon = cachedIcon = undefined;
            view.appName = view.summary = "";
            view.protectedTarget = snap?.protected ?? false;
            view.regionNotice = mapRegionNotice(snap);
            noticeUntil = d.clock.now() + 3000;
            return publish();
          }
          context = parsed.data;
          fillTarget = undefined;
          cachedIcon =
            snap.appIcon ??
            (view.bundleId === context.app.bundle_id ? cachedIcon : undefined);
          Object.assign(view, {
            appIcon: cachedIcon,
            bounds: b,
            appName: context.app.name,
            bundleId: context.app.bundle_id,
            summary: `${Math.round(b.w)} × ${Math.round(b.h)}`,
            protectedTarget: false,
            editableTarget: undefined,
            fillBack: undefined,
            mode: "panel",
            status: "ready",
            anchor: win.anchor(b),
          });
          publish();
          win.setInteractive(false);
          prepared = Promise.all([
            d.prepareScreenshotRef(workspace, png, check).then((r) => {
              check();
              file = r;
            }),
            subscribe(),
          ]).catch(close);
          await prepared;
          return;
        }
        case "submit": {
          if (
            !prepared ||
            !a.text.trim() ||
            (view.status !== "ready" && view.status !== "answered")
          )
            return;
          if (view.anchor) {
            view.anchor = undefined;
            win.setInteractive(true);
          }
          cancelAutoClose?.();
          cancelAutoClose = undefined;
          view.fillBack = undefined;
          const id = crypto.randomUUID();
          view.messages = [...view.messages, { role: "user", text: a.text.trim(), id }];
          pending = undefined;
          view.status = "sending";
          view.draftText = "";
          view.activitySummary = undefined;
          publish();
          await prepared;
          if (!current() || !context || d.currentScope() !== workspace) return close();
          request = {
            workspace,
            client_request_id: id,
            text: a.text.trim(),
            screen_context: context,
            ...(latest
              ? { reply_to_message_id: latest }
              : file
                ? { local_files: [file] }
                : {}),
          };
          return dispatch(request);
        }
        case "retry":
          if (request && view.status === "error") {
            view.status = "sending";
            publish();
            return dispatch(request);
          }
          return;
        case "fillBack": {
          if (
            view.mode !== "panel" ||
            filling ||
            !fillTarget ||
            !view.editableTarget ||
            ["sending", "streaming", "mixed_pending"].includes(view.status)
          )
            return;
          const targetMsg = view.messages.find(
            (m) => m.id === a.messageId && m.role === "assistant"
          );
          if (!targetMsg || !targetMsg.text.trim()) return;
          cancelAutoClose?.();
          cancelAutoClose = undefined;
          filling = true;
          view.fillBack = { messageId: targetMsg.id, status: "filling" };
          publish();
          const { pid, windowId, bounds } = fillTarget;
          const res = await pointer
            .fillBackAsync(
              pid,
              windowId,
              bounds.x,
              bounds.y,
              bounds.w,
              bounds.h,
              targetMsg.text
            )
            .catch(() => ({ ok: false as const, error: "paste_failed" as const }));
          filling = false;
          if (!current()) return;
          const canAutoClose = () =>
            current() &&
            view.fillBack?.messageId === targetMsg.id &&
            (view.status === "answered" || view.status === "ready");
          if (res.ok) {
            if (!canAutoClose()) return;
            view.fillBack = { messageId: targetMsg.id, status: "filled" };
            publish();
            cancelAutoClose = d.clock.setTimer(1200, () => {
              if (canAutoClose()) close();
            });
            return;
          }
          if (!canAutoClose()) return;
          const error = res.error ?? "paste_failed";
          d.logger?.warn("point-to-ask.fillBack.failed", {
            error,
            bundleId: view.bundleId,
          });
          view.fillBack = { messageId: targetMsg.id, status: "failed", error };
          publish();
          return;
        }
      }
    };
    publish();
    if (this.#blank) win.show();
    this.#blank = false;
    if (win.cursor) void this.#action?.({ action: "hover", ...win.cursor });
  }
}
