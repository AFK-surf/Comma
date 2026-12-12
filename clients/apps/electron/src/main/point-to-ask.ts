import { screenContextSchema, type ScreenContext } from "@comma/chat-contract";
import type { Calls, ChatViewValue, QuickChatMessage } from "@comma/core/contract";
import type { CommaLocalFileRef } from "@comma/core/chat";
import type { PointToAskAction, PointToAskView } from "@comma/native-bridge";
import type {
  ScreenBounds,
  ScreenPointerHit,
  ScreenPointerPlatform,
} from "../../native/macos/ScreenPointer";
import type { MainClock } from "./clock";
import type { OpenCommaShortcut } from "./open-comma-shortcut";

type Action = { selection: number; command: PointToAskAction };
export type PointToAskProvider = { act(input: Action): void };
type Home = Pick<
  NonNullable<ChatViewValue["state"]>,
  "messages" | "assistantDraft" | "activity"
>;
type Send = Calls["quickChat.sendMessage"]["params"];
export type PointToAskWindow = {
  originX: number;
  originY: number;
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
  openWindow(cancel: () => void): PointToAskWindow;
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
};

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

export class PointToAskController implements PointToAskProvider {
  #enabled = false;
  #pointer: ScreenPointerPlatform | undefined;
  #cancelPrewarm: (() => void) | undefined;
  #selection = 0;
  #blank = false;
  #close: (() => void) | undefined;
  #action: ((a: PointToAskAction) => Promise<void>) | undefined;
  constructor(private readonly deps: PointToAskDeps) {}
  get enabled() {
    return this.#enabled;
  }
  setEnabled(enabled: boolean) {
    if (enabled === this.#enabled) return;
    this.#enabled = enabled;
    const d = this.deps;
    if (!enabled) {
      this.#cancelPrewarm?.();
      this.#cancelPrewarm = undefined;
      d.shortcut.dispose();
      this.cancel();
      this.#blank = false;
      this.#pointer = undefined;
      d.destroyWindow();
      return;
    }
    this.#pointer = d.pointer();
    try {
      d.shortcut.set({
        key: "space",
        modifiers: { alt: true, control: false, meta: false, shift: true },
      });
    } catch {
      // The tray still works if another app holds the shortcut.
    }
    this.#cancelPrewarm = d.clock.setTimer(1500, d.prewarm);
  }
  act({ selection, command }: Action) {
    if (!this.#enabled) return;
    if (command.action === "ready" && !this.#action) this.#blank = true;
    if (command.action === "ready" || selection === this.#selection)
      return this.#action?.(command);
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
    const close = () => {
      if (!current()) return;
      this.#close = this.#action = undefined;
      cancelHover?.();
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
    const win = d.openWindow(close);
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
    let hit: ScreenPointerHit | undefined;
    let context: ScreenContext | undefined;
    let prepared: Promise<[void, void] | void> | undefined;
    let hoverId = 0;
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
      const stream = [home.assistantDraft, home.activity].find((v) =>
        v?.sourceMessageIds?.includes(questionId)
      );
      const source = answer ?? stream;
      const mixed = source?.sourceMessageIds?.some((id) => !ids.has(id));
      view.draftText = "";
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
        if (!mixed)
          view.draftText =
            "text" in stream
              ? stream.text
              : stream.summaryClass === "public"
                ? (stream.summary ?? "")
                : "";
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
          if (view.mode !== "picking") return;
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
          view.bundleId = hit.bundleId;
          view.appIcon = hit.appIcon;
          view.summary = hit.windowOnly ? "" : (hit.summary ?? "");
          view.protectedTarget = hit.protected;
          return publish();
        }
        case "select": {
          if (view.mode !== "picking" || !hit?.found || hit.protected || !hit.bounds)
            return;
          const { pid, windowId: wid, windowOnly } = hit;
          if (!pid || !wid) return;
          const { x, y, w, h } = hit.bounds;
          cancelHover?.();
          ++hoverId;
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
          const id = crypto.randomUUID();
          view.messages = [...view.messages, { role: "user", text: a.text.trim(), id }];
          pending = undefined;
          view.status = "sending";
          view.draftText = "";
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
      }
    };
    publish();
    if (this.#blank) win.show();
    this.#blank = false;
  }
}
