import { screenContextSchema, type ScreenContext } from "@comma/chat-contract";
import type {
  Calls,
  ChatViewValue,
  QuickChatMessage,
  RouterThreadMessagesValue,
} from "@comma/core/contract";
import type { CommaLocalFileRef } from "@comma/core/chat";
import {
  defaultPointToAskShortcut,
  pointToAskCloseMs,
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
export type PointToAskBridgeState = {
  active: boolean;
  enabled: boolean;
  mode?: PointToAskView["mode"] | undefined;
  appName?: string | undefined;
  bundleId?: string | undefined;
  summary?: string | undefined;
  bounds?: ScreenBounds | undefined;
  protectedTarget?: boolean | undefined;
  editableTarget?: PointToAskView["editableTarget"] | undefined;
  status?: PointToAskView["status"] | undefined;
  messagesCount: number;
  found?: boolean | undefined;
  regionNotice?: PointToAskView["regionNotice"] | undefined;
};
export type PointToAskDriveCommand =
  | { op: "state" }
  | { op: "open" }
  | { op: "hover"; x: number; y: number; expectedWindowId?: number | undefined }
  | {
      op: "select";
      x?: number | undefined;
      y?: number | undefined;
      expectedWindowId?: number | undefined;
    }
  | {
      op: "select_region";
      x: number;
      y: number;
      w: number;
      h: number;
      expectedWindowId?: number | undefined;
    }
  | { op: "submit"; text: string }
  | { op: "cancel" };
export type PointToAskDriveOptions = {
  signal?: AbortSignal | undefined;
  onDispatched?: (() => void) | undefined;
};
export type PointToAskDriveResult =
  | { ok: true; state: PointToAskBridgeState }
  | {
      ok: false;
      error: string;
      message: string;
      state?: PointToAskBridgeState | undefined;
    };
type PointToAskSessionHandle = {
  snapshot(): PointToAskBridgeState;
  hoverImmediate(
    x: number,
    y: number,
    expectedWindowId?: number,
    options?: PointToAskDriveOptions
  ): Promise<PointToAskDriveResult>;
  selectAt(
    x?: number,
    y?: number,
    expectedWindowId?: number,
    options?: PointToAskDriveOptions
  ): Promise<PointToAskDriveResult>;
  selectRegion(
    x: number,
    y: number,
    w: number,
    h: number,
    expectedWindowId?: number,
    options?: PointToAskDriveOptions
  ): Promise<PointToAskDriveResult>;
  submit(
    text: string,
    options?: PointToAskDriveOptions
  ): Promise<PointToAskDriveResult>;
};
type Home = Pick<
  NonNullable<ChatViewValue["state"]>,
  "messages" | "assistantDraft" | "activity"
>;
type ThreadView = Pick<RouterThreadMessagesValue, "messages" | "assistantDraft">;
type Send = Calls["quickChat.sendMessage"]["params"];
export type PointToAskWindow = {
  originX: number;
  originY: number;
  cursor?: { x: number; y: number } | undefined;
  moveToPoint?:
    | ((x: number, y: number) => { originX: number; originY: number })
    | undefined;
  /** Where the panel for `target` stands. It keeps the place for the whole session. */
  anchor(target: ScreenBounds): NonNullable<PointToAskView["anchor"]>;
  setInteractive(value: boolean): void;
  /** The renderer drew the session: a window still hidden shows. */
  paint(): void;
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
  routerThreadsEnabled?: (() => boolean) | undefined;
  subscribeThread?:
    | ((
        workspace: string,
        rootMessageId: string,
        update: (thread: ThreadView) => void,
        failed: () => void
      ) => Promise<() => void>)
    | undefined;
  prepareScreenshotRef(
    workspace: string,
    png: string,
    assertCurrent: () => void
  ): Promise<CommaLocalFileRef>;
  sendMessage(req: Send): Promise<QuickChatMessage>;
  readAppIcon?: ((bundleId: string) => Promise<string | undefined>) | undefined;
  /** Called when Point to Ask opens (e.g. to close Quick CUA overlay and avoid mic/Esc conflicts). */
  onOpen?: (() => void) | undefined;
  /** Called before user-initiated picking to verify/prompt macOS permissions. Return false to abort opening. */
  ensurePermissions?: ((pointer: ScreenPointerPlatform) => boolean) | undefined;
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

/** A closed panel stays up while it goes back to its label, but takes no more keys or clicks. */
export function createPickerExit(
  win: {
    isDestroyed(): boolean;
    isVisible(): boolean;
    setIgnoreMouseEvents(ignore: boolean): void;
    blur(): void;
    hide(): void;
  },
  clock: Pick<MainClock, "setTimer">
) {
  let stop: (() => void) | undefined;
  const cancel = () => {
    stop?.();
    stop = undefined;
  };
  const hide = () => {
    cancel();
    if (!win.isDestroyed()) win.hide();
  };
  return {
    cancel,
    hide,
    /**
     * The window is needed again. One still on its way out hides first, so that the next session
     * shows it, and gets the keys and Escape, like any other.
     */
    reopen: () => void (stop && hide()),
    leave() {
      cancel();
      if (win.isDestroyed()) return;
      if (!win.isVisible()) return win.hide();
      win.setIgnoreMouseEvents(true);
      // Gives the keyboard back to the app below. The panel floats above it, so it stays in sight.
      win.blur();
      // The panel starts a message and a frame later than this.
      stop = clock.setTimer(pointToAskCloseMs + 60, hide);
    },
  };
}

/**
 * Chooses, once at the pick, where the panel stands beside its target. The panel's window never moves
 * or changes size after that: the answer only grows the panel away from the target, and `top` and
 * `bottom` keep it on the screen.
 */
export function placePointToAskPanel(
  target: ScreenBounds,
  area: { x: number; y: number; width: number; height: number },
  origin: { x: number; y: number }
): NonNullable<PointToAskView["anchor"]> {
  const width = 420,
    gap = 8,
    // A composer of four lines, and a card with a full transcript.
    composer = 98,
    card = 440;
  const top = area.y + gap,
    bottom = area.y + area.height - gap;
  const below = Math.max(top, target.y + target.h + gap),
    above = Math.min(bottom, target.y - gap);
  const beside = (height: number) =>
    below + height <= bottom
      ? { y: below, up: false }
      : above - height >= top
        ? { y: above, up: true }
        : undefined;
  // Neither side of a whole window has room: the panel stands over its foot.
  const { y, up } = beside(card) ?? beside(composer) ?? { y: bottom - 120, up: true };
  const right = area.x + area.width - width - gap;
  return {
    x: Math.round(Math.max(area.x + gap, Math.min(target.x, right)) - origin.x),
    y: Math.round(y - origin.y),
    up,
    top: top - origin.y,
    bottom: bottom - origin.y,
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
  #session: PointToAskSessionHandle | undefined;
  #openSource: "user" | "bridge" | null = null;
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
  isUserOwned(): boolean {
    return this.#openSource === "user";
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
    if (this.#openSource === "bridge")
      throw new Error(
        "Point & Ask dictation unavailable while Quick Control Computer is active"
      );
    return (await this.deps.dictationTicket?.()) ?? null;
  }
  async transcribeDictation({
    audio,
  }: {
    audio: Uint8Array;
  }): Promise<{ transcript: string }> {
    if (!this.#enabled || !this.#close || !this.deps.currentScope())
      throw new Error("Point & Ask selection inactive");
    if (this.#openSource === "bridge")
      throw new Error(
        "Point & Ask dictation unavailable while Quick Control Computer is active"
      );
    if (!this.deps.transcribeDictation) return { transcript: "" };
    return { transcript: await this.deps.transcribeDictation(audio) };
  }
  cancel() {
    this.#close?.();
  }
  #inactiveState(): PointToAskBridgeState {
    return { active: false, enabled: this.#enabled, messagesCount: 0 };
  }
  #checkOpenPreconditions(): PointToAskDriveResult | undefined {
    if (!this.#enabled) {
      return {
        ok: false,
        error: "point_to_ask_disabled",
        message: "Point to Ask is disabled.",
        state: this.#inactiveState(),
      };
    }
    if (!this.deps.currentScope()) {
      return {
        ok: false,
        error: "no_workspace",
        message: "No active workspace is available for Point to Ask.",
        state: this.#inactiveState(),
      };
    }
    if (!this.#pointer) {
      return {
        ok: false,
        error: "pointer_unavailable",
        message: "Screen pointer is unavailable.",
        state: this.#inactiveState(),
      };
    }
    return undefined;
  }
  #ensurePickingSession():
    | { ok: true; session: PointToAskSessionHandle }
    | { ok: false; result: PointToAskDriveResult } {
    if (this.#session && this.#session.snapshot().mode === "picking") {
      return { ok: true, session: this.#session };
    }
    const preconditionError = this.#checkOpenPreconditions();
    if (preconditionError) return { ok: false, result: preconditionError };
    this.startPicking("bridge");
    if (!this.#session) {
      return {
        ok: false,
        result: {
          ok: false,
          error: "unavailable",
          message: "Could not open Point to Ask overlay.",
          state: this.#inactiveState(),
        },
      };
    }
    return { ok: true, session: this.#session };
  }
  async drive(
    command: PointToAskDriveCommand,
    options?: PointToAskDriveOptions
  ): Promise<PointToAskDriveResult> {
    if (options?.signal?.aborted) {
      return {
        ok: false,
        error: "cancelled",
        message: "Point to Ask request was cancelled.",
        state: this.#session ? this.#session.snapshot() : this.#inactiveState(),
      };
    }
    switch (command.op) {
      case "state":
        return {
          ok: true,
          state: this.#session ? this.#session.snapshot() : this.#inactiveState(),
        };
      case "cancel":
        this.cancel();
        return { ok: true, state: this.#inactiveState() };
      case "open": {
        const preconditionError = this.#checkOpenPreconditions();
        if (preconditionError) return preconditionError;
        this.startPicking("bridge");
        if (!this.#session) {
          return {
            ok: false,
            error: "unavailable",
            message: "Could not open Point to Ask overlay.",
            state: this.#inactiveState(),
          };
        }
        return { ok: true, state: this.#session.snapshot() };
      }
      case "hover": {
        if (!Number.isFinite(command.x) || !Number.isFinite(command.y)) {
          return {
            ok: false,
            error: "invalid_argument",
            message: "hover requires finite x and y coordinates.",
            state: this.#session ? this.#session.snapshot() : this.#inactiveState(),
          };
        }
        const ensured = this.#ensurePickingSession();
        if (!ensured.ok) return ensured.result;
        return ensured.session.hoverImmediate(
          command.x,
          command.y,
          command.expectedWindowId,
          options
        );
      }
      case "select": {
        const hasX = command.x !== undefined;
        const hasY = command.y !== undefined;
        if (
          hasX !== hasY ||
          (hasX && (!Number.isFinite(command.x) || !Number.isFinite(command.y)))
        ) {
          return {
            ok: false,
            error: "invalid_argument",
            message: "select requires finite x and y coordinates when provided.",
            state: this.#session ? this.#session.snapshot() : this.#inactiveState(),
          };
        }
        const ensured = this.#ensurePickingSession();
        if (!ensured.ok) return ensured.result;
        return ensured.session.selectAt(
          command.x,
          command.y,
          command.expectedWindowId,
          options
        );
      }
      case "select_region": {
        if (
          !Number.isFinite(command.x) ||
          !Number.isFinite(command.y) ||
          !Number.isFinite(command.w) ||
          !Number.isFinite(command.h) ||
          command.w <= 0 ||
          command.h <= 0
        ) {
          return {
            ok: false,
            error: "invalid_argument",
            message: "select_region requires finite x, y and positive w, h.",
            state: this.#session ? this.#session.snapshot() : this.#inactiveState(),
          };
        }
        const ensured = this.#ensurePickingSession();
        if (!ensured.ok) return ensured.result;
        return ensured.session.selectRegion(
          command.x,
          command.y,
          command.w,
          command.h,
          command.expectedWindowId,
          options
        );
      }
      case "submit": {
        if (typeof command.text !== "string" || !command.text.trim()) {
          return {
            ok: false,
            error: "invalid_argument",
            message: "submit requires non-empty text.",
            state: this.#session ? this.#session.snapshot() : this.#inactiveState(),
          };
        }
        if (!this.#session) {
          return {
            ok: false,
            error: "not_in_panel",
            message: "Point to Ask is not active; select a target first.",
            state: this.#inactiveState(),
          };
        }
        return this.#session.submit(command.text, options);
      }
    }
  }
  startPicking(openSource: "user" | "bridge" = "user") {
    if (!this.#enabled) return;
    this.cancel();
    const d = this.deps;
    const workspace = d.currentScope();
    const pointer = this.#pointer;
    if (!workspace || !pointer) return d.openMain();
    if (openSource === "user" && d.ensurePermissions && !d.ensurePermissions(pointer)) {
      return;
    }
    if (openSource === "user") d.onOpen?.();
    // The window owns one selection. Closing it invalidates every async continuation.
    const current = () => this.#close === close;
    let unsubscribe: (() => void) | undefined;
    let unsubscribeThread: (() => void) | undefined;
    let threadRootId: string | undefined;
    let threadView: ThreadView | undefined;
    let threadSubGeneration = 0;
    let cancelHover: (() => void) | undefined;
    let cancelAutoClose: (() => void) | undefined;
    const resetThreadSubscription = () => {
      threadSubGeneration++;
      unsubscribeThread?.();
      unsubscribeThread = undefined;
      threadView = undefined;
      threadRootId = undefined;
    };
    const close = () => {
      if (!current()) return;
      this.#close = this.#action = this.#session = undefined;
      this.#openSource = null;
      cancelHover?.();
      cancelAutoClose?.();
      cancelAutoClose = undefined;
      pointer.endSession();
      unsubscribe?.();
      resetThreadSubscription();
      win.close();
      d.publish(null);
    };
    const openMain = () => {
      if (current()) {
        close();
        d.openMain(workspace);
      }
    };
    const onBlur = () => void (current() && !view.messages.length && close());
    const win = d.openWindow(close, onBlur);
    this.#close = close;
    this.#openSource = openSource;
    pointer.beginSession();
    const view: PointToAskView = {
      selection: ++this.#selection,
      mode: "picking",
      ...(openSource === "bridge" ? { bridgeOwned: true } : {}),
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
    let lastHoverPoint: { x: number; y: number } | undefined;
    let fillTarget: { pid: number; windowId: number; bounds: ScreenBounds } | undefined;
    let filling = false;
    let context: ScreenContext | undefined;
    let prepared: Promise<[void, void] | void> | undefined;
    let hoverId = 0;
    let selectionGeneration = 0;
    let subscribePromise: Promise<void> | undefined;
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
      if (!pending || (!home && !threadView)) return;
      const questionId = pending;
      const homeMessages = home?.messages ?? [];
      const threadMessages = threadView?.messages ?? [];
      const question = homeMessages.findIndex((m) => m.messageId === questionId);
      const threadQuestion = threadMessages.findIndex(
        (m) => m.messageId === questionId
      );
      const isAnswerForQuestion = (m: {
        role: string;
        sourceMessageIds?: readonly string[] | undefined;
      }) => m.role === "assistant" && Boolean(m.sourceMessageIds?.includes(questionId));
      const isExactAnswer = (m: {
        role: string;
        sourceMessageIds?: readonly string[] | undefined;
      }) => isAnswerForQuestion(m) && !m.sourceMessageIds?.some((id) => !ids.has(id));
      const answer =
        homeMessages.find(isExactAnswer) ??
        threadMessages.find(isExactAnswer) ??
        homeMessages.find(isAnswerForQuestion) ??
        threadMessages.find(isAnswerForQuestion);
      const draft =
        (home?.assistantDraft?.sourceMessageIds?.includes(questionId)
          ? home.assistantDraft
          : undefined) ??
        (threadView?.assistantDraft?.sourceMessageIds?.includes(questionId)
          ? threadView.assistantDraft
          : undefined);
      const activity = home?.activity?.sourceMessageIds?.includes(questionId)
        ? home.activity
        : undefined;
      const stream = draft ?? activity;
      const source = answer ?? stream;
      const mixed = source?.sourceMessageIds?.some((id) => !ids.has(id));
      view.draftText = "";
      view.activitySummary = undefined;
      if (answer) {
        view.status = mixed ? "mixed_done" : "answered";
        if (!mixed) {
          pending = undefined;
          latest = answer.messageId;
          view.messages = [
            ...view.messages,
            { role: "assistant", id: latest, text: answer.text },
          ];
        }
      } else if (
        (question >= 0 &&
          homeMessages.some(
            (m, i) =>
              i > question && m.role === "assistant" && !m.sourceMessageIds?.length
          )) ||
        (threadQuestion >= 0 &&
          threadMessages.some(
            (m, i) =>
              i > threadQuestion &&
              m.role === "assistant" &&
              !m.sourceMessageIds?.length
          ))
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
    const ensureThreadSubscription = (rootMessageId: string) => {
      if (
        !(d.routerThreadsEnabled?.() ?? false) ||
        !d.subscribeThread ||
        threadRootId === rootMessageId
      )
        return;
      resetThreadSubscription();
      threadRootId = rootMessageId;
      const subGen = threadSubGeneration;
      void d
        .subscribeThread(
          workspace,
          rootMessageId,
          (v) => {
            if (current() && subGen === threadSubGeneration) {
              threadView = v;
              project();
            }
          },
          () => {}
        )
        .then((stop) => {
          if (!current() || subGen !== threadSubGeneration) {
            stop();
            return;
          }
          unsubscribeThread = stop;
        })
        .catch(() => {});
    };
    const check = () => {
      if (!current() || workspace !== d.currentScope())
        throw new Error("Selection closed");
    };
    const subscribe = async (gen: number) => {
      if (unsubscribe) return;
      if (subscribePromise) {
        await subscribePromise;
        return;
      }
      const pendingSub = (async () => {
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
        if (!current() || gen !== selectionGeneration) {
          stop();
          return;
        }
        if (unsubscribe) {
          stop();
          return;
        }
        unsubscribe = stop;
      })();
      subscribePromise = pendingSub;
      try {
        await pendingSub;
      } finally {
        if (subscribePromise === pendingSub) subscribePromise = undefined;
      }
    };
    const capture = async (
      gen: number,
      ...args: Parameters<ScreenPointerPlatform["snapshotAsync"]>
    ) => {
      const snap = await pointer.snapshotAsync(...args);
      check();
      if (gen !== selectionGeneration) return;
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
      if (!snap.protected && snap.screenshotPngBase64) {
        const checkGen = () => {
          check();
          if (gen !== selectionGeneration) throw new Error("Selection superseded");
        };
        const preparedFile = await d.prepareScreenshotRef(
          workspace,
          snap.screenshotPngBase64,
          checkGen
        );
        checkGen();
        file = preparedFile;
      }
      check();
    };
    const dispatch = async (req: Send, options?: PointToAskDriveOptions) => {
      try {
        check();
        options?.onDispatched?.();
        const reply = await d.sendMessage(Object.freeze(req));
        if (!current()) return;
        if (reply.workspace_id !== workspace || !reply.message_id) return openMain();
        pending = reply.message_id;
        ids.add(pending);
        if (!threadRootId) {
          ensureThreadSubscription(pending);
        }
        project();
      } catch {
        if (current()) {
          view.status = "error";
          publish();
        }
      }
    };
    const syncDisplayForPoint = (x: number, y: number) => {
      const nextOrigin = win.moveToPoint?.(x, y);
      if (
        nextOrigin &&
        (nextOrigin.originX !== view.originX || nextOrigin.originY !== view.originY)
      ) {
        view.originX = nextOrigin.originX;
        view.originY = nextOrigin.originY;
      }
    };
    const snapshot = (): PointToAskBridgeState => ({
      active: current(),
      enabled: this.#enabled,
      mode: view.mode,
      appName: view.appName,
      bundleId: view.bundleId,
      summary: view.summary,
      bounds: view.bounds ? { ...view.bounds } : undefined,
      protectedTarget: view.protectedTarget,
      editableTarget: view.editableTarget ? { ...view.editableTarget } : undefined,
      status: view.status,
      messagesCount: view.messages.length,
      ...(hit ? { found: hit.found } : {}),
      ...(view.regionNotice ? { regionNotice: view.regionNotice } : {}),
    });
    const performHover = async (
      x: number,
      y: number,
      options?: PointToAskDriveOptions
    ): Promise<
      | { kind: "hit"; hit: ScreenPointerHit }
      | { kind: "unchanged"; hit: ScreenPointerHit }
      | { kind: "none" }
      | { kind: "cancelled" }
      | { kind: "superseded" }
      | { kind: "closed" }
    > => {
      if (options?.signal?.aborted) return { kind: "cancelled" };
      ++selectionGeneration;
      const id = ++hoverId;
      let failed = false;
      const next = await pointer.hitTestAsync(x, y, view.bundleId ?? "").catch(() => {
        failed = true;
        if (id === hoverId) close();
        return null;
      });
      if (!current()) return { kind: "closed" };
      if (options?.signal?.aborted) return { kind: "cancelled" };
      if (failed || id !== hoverId || view.mode !== "picking")
        return { kind: "superseded" };
      // Native ScreenPointer returns null when hovering the same AX leaf (unchanged target).
      if (next === null) {
        if (hit) {
          lastHoverPoint = { x, y };
          return { kind: "unchanged", hit };
        }
        return { kind: "none" };
      }
      hit = next;
      lastHoverPoint = { x, y };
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
      publish();
      return { kind: "hit", hit };
    };
    const performSelect = async (
      x: number,
      y: number,
      options?: PointToAskDriveOptions
    ): Promise<"ok" | "cancelled" | "superseded" | "closed"> => {
      const selectedHit = hit;
      if (!selectedHit?.found || selectedHit.protected || !selectedHit.bounds)
        return "closed";
      const { pid, windowId: wid, windowOnly } = selectedHit;
      if (!pid || !wid) return "closed";
      const selectedBounds = { ...selectedHit.bounds };
      const { x: bx, y: by, w, h } = selectedBounds;
      const gen = ++selectionGeneration;
      cancelHover?.();
      ++hoverId;
      noticeUntil = -Infinity;
      view.regionNotice = undefined;
      view.fillBack = undefined;
      view.editableTarget = undefined;
      fillTarget = undefined;

      // When driven with a cancellation signal, complete snapshotAsync before committing
      // panel mode or calling prepareScreenshotRef so cancellation never mutates UI or uploads.
      if (options?.signal) {
        if (options.signal.aborted) return "cancelled";
        const snap = await pointer
          .snapshotAsync(x, y, pid, wid, bx, by, w, h, windowOnly)
          .catch(() => undefined);
        if (!current()) return "closed";
        if (gen !== selectionGeneration || view.mode !== "picking") return "superseded";
        if (options.signal.aborted) return "cancelled";
        const parsed = screenContextSchema.safeParse(snap?.screenContext);
        if (
          !snap ||
          snap.aborted ||
          snap.stale ||
          snap.protected ||
          snap.windowOnly !== windowOnly ||
          !parsed.success ||
          Buffer.byteLength(JSON.stringify(parsed.data)) > 16384
        ) {
          close();
          return "closed";
        }
        context = parsed.data;
        if (!snap.windowOnly && !snap.protected && snap.editable) {
          fillTarget = {
            pid,
            windowId: wid,
            bounds: { x: bx, y: by, w, h },
          };
          view.editableTarget = { mode: snap.hasSelection ? "replace" : "insert" };
        } else {
          fillTarget = undefined;
          view.editableTarget = undefined;
        }
        if (options.signal.aborted) return "cancelled";
        const onAbort = () => {
          if (current()) close();
        };
        options.signal.addEventListener("abort", onAbort, { once: true });
        let abortedDuringPrepare = false;
        try {
          view.bounds = selectedBounds;
          view.appName = selectedHit.appName ?? "";
          view.bundleId = selectedHit.bundleId;
          view.summary = selectedHit.windowOnly ? "" : (selectedHit.summary ?? "");
          view.protectedTarget = false;
          view.mode = "panel";
          view.anchor = win.anchor(selectedBounds);
          publish();
          win.setInteractive(false);
          const checkWithSignal = () => {
            check();
            if (gen !== selectionGeneration) throw new Error("Selection superseded");
            if (options.signal?.aborted) throw new Error("Selection cancelled");
          };
          prepared = Promise.all([
            !snap.protected && snap.screenshotPngBase64
              ? d
                  .prepareScreenshotRef(
                    workspace,
                    snap.screenshotPngBase64,
                    checkWithSignal
                  )
                  .then((r) => {
                    checkWithSignal();
                    file = r;
                  })
              : Promise.resolve(),
            subscribe(gen),
          ]).catch(() => {
            if (options.signal?.aborted) {
              abortedDuringPrepare = true;
            }
            if (gen === selectionGeneration) close();
          });
          await prepared;
        } finally {
          options.signal.removeEventListener("abort", onAbort);
        }
        if (gen !== selectionGeneration) return "superseded";
        if (abortedDuringPrepare || options.signal.aborted) {
          if (current()) close();
          return "cancelled";
        }
        return current() ? "ok" : "closed";
      }

      view.bounds = selectedBounds;
      view.appName = selectedHit.appName ?? "";
      view.bundleId = selectedHit.bundleId;
      view.summary = selectedHit.windowOnly ? "" : (selectedHit.summary ?? "");
      view.protectedTarget = false;
      view.mode = "panel";
      view.anchor = win.anchor(selectedBounds);
      publish();
      win.setInteractive(false);
      prepared = Promise.all([
        capture(gen, x, y, pid, wid, bx, by, w, h, windowOnly),
        subscribe(gen),
      ]).catch(() => {
        if (gen === selectionGeneration) close();
      });
      await prepared;
      if (gen !== selectionGeneration) return "superseded";
      return current() ? "ok" : "closed";
    };
    const performSelectRegion = async (
      x: number,
      y: number,
      w: number,
      h: number,
      expectedWindowId?: number,
      options?: PointToAskDriveOptions
    ): Promise<
      "ok" | "aborted" | "target_changed" | "cancelled" | "superseded" | "closed"
    > => {
      if (options?.signal?.aborted) return "cancelled";
      const gen = ++selectionGeneration;
      selectingRegion = true;
      cancelHover?.();
      ++hoverId;
      noticeUntil = -Infinity;
      view.regionNotice = undefined;
      const prevBundleId = view.bundleId;
      const snap = await (
        expectedWindowId !== undefined
          ? pointer.snapshotRegionAsync(x, y, w, h, expectedWindowId)
          : pointer.snapshotRegionAsync(x, y, w, h)
      ).catch(() => undefined);
      if (gen === selectionGeneration) selectingRegion = false;
      if (!current()) return "closed";
      if (gen !== selectionGeneration || view.mode !== "picking") return "superseded";
      if (options?.signal?.aborted) return "cancelled";
      if (
        snap?.abortReason === "target_changed" ||
        (expectedWindowId !== undefined &&
          snap?.windowId !== undefined &&
          snap.windowId !== expectedWindowId)
      ) {
        return "target_changed";
      }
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
        publish();
        return "aborted";
      }
      if (options?.signal?.aborted) return "cancelled";
      const onAbort = () => {
        if (current()) close();
      };
      options?.signal?.addEventListener("abort", onAbort, { once: true });
      let abortedDuringPrepare = false;
      try {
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
        const checkWithSignal = () => {
          check();
          if (gen !== selectionGeneration) throw new Error("Selection superseded");
          if (options?.signal?.aborted) throw new Error("Selection cancelled");
        };
        prepared = Promise.all([
          d.prepareScreenshotRef(workspace, png, checkWithSignal).then((r) => {
            checkWithSignal();
            file = r;
          }),
          subscribe(gen),
        ]).catch(() => {
          if (options?.signal?.aborted) {
            abortedDuringPrepare = true;
          }
          if (gen === selectionGeneration) close();
        });
        await prepared;
      } finally {
        options?.signal?.removeEventListener("abort", onAbort);
      }
      if (gen !== selectionGeneration) return "superseded";
      if (abortedDuringPrepare || options?.signal?.aborted) {
        if (current()) close();
        return "cancelled";
      }
      return current() ? "ok" : "closed";
    };
    const performSubmit = async (
      rawText: string,
      options?: PointToAskDriveOptions
    ): Promise<"ok" | "cancelled" | "closed"> => {
      const trimmed = rawText.trim();
      if (
        !prepared ||
        !trimmed ||
        (view.status !== "ready" && view.status !== "answered")
      )
        return "closed";
      if (options?.signal?.aborted) return "cancelled";
      const prevStatus = view.status;
      const prevMessages = view.messages;
      cancelAutoClose?.();
      cancelAutoClose = undefined;
      view.fillBack = undefined;
      const id = crypto.randomUUID();
      view.messages = [...view.messages, { role: "user", text: trimmed, id }];
      pending = undefined;
      view.status = "sending";
      view.draftText = "";
      view.activitySummary = undefined;
      publish();
      await prepared;
      if (!current() || !context || d.currentScope() !== workspace) {
        close();
        return "closed";
      }
      if (options?.signal?.aborted) {
        view.messages = prevMessages;
        view.status = prevStatus;
        publish();
        return "cancelled";
      }
      request = {
        workspace,
        client_request_id: id,
        text: trimmed,
        screen_context: context,
        ...(latest
          ? { reply_to_message_id: latest }
          : file
            ? { local_files: [file] }
            : {}),
      };
      await dispatch(request, options);
      return current() ? "ok" : "closed";
    };
    this.#session = {
      snapshot,
      hoverImmediate: async (x, y, expectedWindowId, options) => {
        if (options?.signal?.aborted) {
          return {
            ok: false,
            error: "cancelled",
            message: "Point to Ask request was cancelled.",
            state: current() ? snapshot() : this.#inactiveState(),
          };
        }
        if (!current() || view.mode !== "picking" || selectingRegion) {
          return {
            ok: false,
            error: "not_picking",
            message: "Point to Ask is not in picking mode.",
            state: current() ? snapshot() : this.#inactiveState(),
          };
        }
        syncDisplayForPoint(x, y);
        cancelHover?.();
        cancelHover = undefined;
        lastHover = d.clock.now();
        const result = await performHover(x, y, options);
        if (result.kind === "closed" || !current()) {
          return {
            ok: false,
            error: "session_closed",
            message: "Point to Ask session closed while hovering.",
            state: this.#inactiveState(),
          };
        }
        if (result.kind === "cancelled" || options?.signal?.aborted) {
          return {
            ok: false,
            error: "cancelled",
            message: "Point to Ask request was cancelled.",
            state: snapshot(),
          };
        }
        if (result.kind === "superseded") {
          return {
            ok: false,
            error: "hover_superseded",
            message: "Hover was superseded by a newer request.",
            state: snapshot(),
          };
        }
        if (result.kind === "unchanged") {
          // Ensure any updated display origin is published even when AX leaf did not change.
          publish();
        }
        if (
          expectedWindowId !== undefined &&
          (!hit?.found || hit.windowId !== expectedWindowId)
        ) {
          return {
            ok: false,
            error: "target_changed",
            message:
              "Target window is occluded or no longer matches the snapshot window.",
            state: snapshot(),
          };
        }
        return { ok: true, state: snapshot() };
      },
      selectAt: async (x, y, expectedWindowId, options) => {
        if (options?.signal?.aborted) {
          return {
            ok: false,
            error: "cancelled",
            message: "Point to Ask request was cancelled.",
            state: current() ? snapshot() : this.#inactiveState(),
          };
        }
        if (!current() || view.mode !== "picking" || selectingRegion) {
          return {
            ok: false,
            error: "not_picking",
            message: "Point to Ask is not in picking mode.",
            state: current() ? snapshot() : this.#inactiveState(),
          };
        }
        let targetX = x;
        let targetY = y;
        if (targetX !== undefined && targetY !== undefined) {
          syncDisplayForPoint(targetX, targetY);
          cancelHover?.();
          cancelHover = undefined;
          lastHover = d.clock.now();
          const result = await performHover(targetX, targetY, options);
          if (result.kind === "closed" || !current()) {
            return {
              ok: false,
              error: "session_closed",
              message: "Point to Ask session closed while resolving target.",
              state: this.#inactiveState(),
            };
          }
          if (result.kind === "cancelled" || options?.signal?.aborted) {
            return {
              ok: false,
              error: "cancelled",
              message: "Point to Ask request was cancelled.",
              state: snapshot(),
            };
          }
          if (result.kind === "superseded") {
            return {
              ok: false,
              error: "hover_superseded",
              message: "Select was superseded by a newer hover.",
              state: snapshot(),
            };
          }
        }
        // Check protected before pid/windowId because native ScreenPointer omits pid/windowId on protected targets.
        if (hit?.protected) {
          return {
            ok: false,
            error: "protected_target",
            message: "The target is protected and cannot be selected.",
            state: snapshot(),
          };
        }
        if (!hit?.found || !hit.bounds || !hit.pid || !hit.windowId) {
          return {
            ok: false,
            error: "no_target",
            message: "No selectable UI target at the given coordinates.",
            state: snapshot(),
          };
        }
        if (expectedWindowId !== undefined && hit.windowId !== expectedWindowId) {
          return {
            ok: false,
            error: "target_changed",
            message:
              "Target window is occluded or no longer matches the snapshot window.",
            state: snapshot(),
          };
        }
        const selectX = targetX ?? lastHoverPoint?.x ?? hit.bounds.x + hit.bounds.w / 2;
        const selectY = targetY ?? lastHoverPoint?.y ?? hit.bounds.y + hit.bounds.h / 2;
        syncDisplayForPoint(selectX, selectY);
        const selectOutcome = await performSelect(selectX, selectY, options);
        if (selectOutcome === "superseded") {
          return {
            ok: false,
            error: "selection_superseded",
            message: "Point to Ask select was superseded by a newer selection.",
            state: current() ? snapshot() : this.#inactiveState(),
          };
        }
        if (selectOutcome === "cancelled") {
          return {
            ok: false,
            error: "cancelled",
            message: "Point to Ask select was cancelled.",
            state: current() ? snapshot() : this.#inactiveState(),
          };
        }
        if (selectOutcome === "closed" || !current()) {
          return {
            ok: false,
            error: "capture_failed",
            message: "Failed to capture the selected target.",
            state: this.#inactiveState(),
          };
        }
        return { ok: true, state: snapshot() };
      },
      selectRegion: async (x, y, w, h, expectedWindowId, options) => {
        if (options?.signal?.aborted) {
          return {
            ok: false,
            error: "cancelled",
            message: "Point to Ask request was cancelled.",
            state: current() ? snapshot() : this.#inactiveState(),
          };
        }
        if (!current() || view.mode !== "picking" || selectingRegion) {
          return {
            ok: false,
            error: "not_picking",
            message: "Point to Ask is not in picking mode.",
            state: current() ? snapshot() : this.#inactiveState(),
          };
        }
        const centerX = x + w / 2;
        const centerY = y + h / 2;
        syncDisplayForPoint(centerX, centerY);
        if (expectedWindowId !== undefined) {
          const checkHit = await performHover(centerX, centerY, options);
          if (checkHit.kind === "closed" || !current()) {
            return {
              ok: false,
              error: "session_closed",
              message: "Point to Ask session closed while verifying region target.",
              state: this.#inactiveState(),
            };
          }
          if (checkHit.kind === "cancelled" || options?.signal?.aborted) {
            return {
              ok: false,
              error: "cancelled",
              message: "Point to Ask request was cancelled.",
              state: snapshot(),
            };
          }
          if (
            checkHit.kind === "superseded" ||
            !hit?.found ||
            hit.protected ||
            hit.windowId !== expectedWindowId
          ) {
            return {
              ok: false,
              error: "target_changed",
              message:
                "Target window is occluded or no longer matches the snapshot window.",
              state: snapshot(),
            };
          }
        }
        const outcome = await performSelectRegion(
          x,
          y,
          w,
          h,
          expectedWindowId,
          options
        );
        if (outcome === "superseded") {
          return {
            ok: false,
            error: "selection_superseded",
            message:
              "Point to Ask region selection was superseded by a newer selection.",
            state: current() ? snapshot() : this.#inactiveState(),
          };
        }
        if (outcome === "cancelled") {
          return {
            ok: false,
            error: "cancelled",
            message: "Point to Ask region selection was cancelled.",
            state: current() ? snapshot() : this.#inactiveState(),
          };
        }
        if (outcome === "target_changed") {
          return {
            ok: false,
            error: "target_changed",
            message:
              "Target window is occluded or no longer matches the snapshot window.",
            state: snapshot(),
          };
        }
        if (outcome === "aborted") {
          return {
            ok: false,
            error: "region_aborted",
            message: `Region selection aborted (${view.regionNotice ?? "capture_failed"}).`,
            state: snapshot(),
          };
        }
        if (outcome === "closed" || !current()) {
          return {
            ok: false,
            error: "capture_failed",
            message: "Point to Ask session closed during region capture.",
            state: this.#inactiveState(),
          };
        }
        return { ok: true, state: snapshot() };
      },
      submit: async (rawText, options) => {
        if (options?.signal?.aborted) {
          return {
            ok: false,
            error: "cancelled",
            message: "Point to Ask request was cancelled.",
            state: current() ? snapshot() : this.#inactiveState(),
          };
        }
        if (!current() || view.mode !== "panel") {
          return {
            ok: false,
            error: "not_in_panel",
            message: "Point to Ask is not in panel mode; select a target first.",
            state: current() ? snapshot() : this.#inactiveState(),
          };
        }
        if (!prepared || (view.status !== "ready" && view.status !== "answered")) {
          return {
            ok: false,
            error: "not_ready",
            message: `Point to Ask panel is not ready (status: ${view.status}).`,
            state: snapshot(),
          };
        }
        const outcome = await performSubmit(rawText, options);
        if (outcome === "cancelled") {
          return {
            ok: false,
            error: "cancelled",
            message: "Point to Ask submit was cancelled before dispatch.",
            state: current() ? snapshot() : this.#inactiveState(),
          };
        }
        if (outcome === "closed" || !current()) {
          return {
            ok: false,
            error: "session_closed",
            message: "Point to Ask session closed while submitting.",
            state: this.#inactiveState(),
          };
        }
        const nextState = snapshot();
        if (nextState.status === "error") {
          return {
            ok: false,
            error: "send_failed",
            message: "Failed to send Point to Ask question.",
            state: nextState,
          };
        }
        return { ok: true, state: nextState };
      },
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
          return win.paint();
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
          await performHover(a.x, a.y);
          return;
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
          await performSelect(a.x, a.y);
          return;
        }
        case "selectRegion": {
          if (view.mode !== "picking" || selectingRegion) return;
          await performSelectRegion(a.x, a.y, a.w, a.h);
          return;
        }
        case "submit": {
          await performSubmit(a.text);
          return;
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
