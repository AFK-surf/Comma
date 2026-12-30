// One viewer's session with an agent's browser (the conversation's browser panel): its tabs, the selected tab's frames
// and who controls it, and the person's control and input. The tabs are read when the view is shown and on
// `browserView.reconnect`; a read that fails stops the view (the person reconnects). The selected tab is streamed while
// shown: a stream that ends is opened again 250 ms later on the core's Clock, one that fails stops (the person
// reconnects). A stream event older than the last control change applied cannot undo it. Input goes to the tab one
// command at a time, in order, while this viewer controls the same tab; a failed one lets go of control. An address
// the person goes to is input too; the tabs are read again after it.
//
// Bounds: per shown view (one per open panel): one tabs read, one stream, one control command and one input command in
// flight; at most 32 inputs waiting; only the newest frame is kept. Everything stops as soon as no window shows it.
import { lazySchema } from "@comma/chat-contract";
import { CoreError, type Topic, type Value, topicKey } from "@comma/core-kernel";
import { Duration, Effect, Option, Result } from "effect";
import { z } from "zod";
import { route } from "./api.ts";
import type {
  BrowserViewDialog,
  BrowserViewError,
  BrowserViewInput,
  BrowserViewTab,
  BrowserViewValue,
} from "./contract.ts";
import { type Ctx, Live } from "./ctx.ts";
import { bindingSchema } from "./session-browsers.ts";
import { readEvents } from "./sse.ts";

export const BROWSER_RECONNECT_MS = 250;
const NORMAL_MAX_QUEUED = 28;
const RELEASE_RESERVED = 7;
const MAX_QUEUED = NORMAL_MAX_QUEUED + RELEASE_RESERVED;

/** Monotonic across view lifecycles so remounting or reopening a view never collides with a prior seq. */
let nextRestoredTextSeq = 0;

const dialogSchema = lazySchema(() =>
  z
    .object({
      id: z.union([z.string(), z.number()]).optional(),
      type: z.string(),
      message: z.string(),
      default_prompt: z.string().nullable().optional(),
    })
    .strip()
);

const resultSchema = lazySchema(() =>
  bindingSchema
    .extend({
      active_tab_id: z.string().nullable().optional(),
      accepted: z.boolean().optional(),
      dialog_open: z.boolean().optional(),
      dialog: dialogSchema.nullable().optional(),
      tabs: z
        .array(
          z.object({ tab_id: z.string(), title: z.string(), url: z.string() }).strip()
        )
        .max(32)
        .optional(),
    })
    .strip()
);
const eventSchema = lazySchema(() =>
  z
    .object({
      browser: bindingSchema,
      can_control: z.boolean(),
      dialog: dialogSchema.nullable().optional(),
      frame: z
        .object({
          data: z.string().max(1_400_000),
          tab_id: z.string(),
          metadata: z
            .object({ deviceWidth: z.number(), deviceHeight: z.number() })
            .loose(),
        })
        .nullable(),
    })
    .strip()
);
const inputSchema = lazySchema(() =>
  z.union([
    z.object({ type: z.literal("text"), text: z.string().max(4096) }).strip(),
    z
      .object({
        type: z.literal("navigate"),
        url: z
          .string()
          .max(4096)
          .refine(
            (url) => /^https?:\/\/[^/?#\s]+/i.test(url),
            "not an http(s) address"
          ),
      })
      .strip(),
    z
      .object({
        type: z.enum(["keyDown", "keyUp"]),
        key: z.string().max(64),
        code: z.string().max(64),
        keyCode: z.number(),
        modifiers: z.number(),
      })
      .strip(),
    z
      .object({
        type: z.enum(["mousePressed", "mouseReleased", "mouseMoved", "mouseWheel"]),
        x: z.number(),
        y: z.number(),
        button: z.enum(["none", "left", "right", "middle"]),
        clickCount: z.number(),
        buttons: z.number().optional(),
        modifiers: z.number(),
        deltaX: z.number().optional(),
        deltaY: z.number().optional(),
      })
      .strip(),
  ])
);
const operationSchema = lazySchema(() =>
  z.enum(["take_control", "return_control", "close", "clear_storage"])
);
const dialogActionSchema = lazySchema(() =>
  z
    .object({
      tab: z.string().min(1).max(256),
      dialogId: z.string().min(1).max(256).optional(),
      action: z.enum(["accept", "dismiss"]),
      promptText: z.string().max(4096).optional(),
    })
    .strip()
);

type View = BrowserViewValue & {
  readonly topic: Topic;
  /** The newest control change applied (its `updated_at`); an older stream event cannot undo it. */
  controlVersion: string;
  /** Grows when the tab or the stream changes: work for the one before is not applied. */
  target: number;
  /** Monotonic sequence counter for accepted frames across tab switches. */
  frameSeq: number;
  /** Monotonic sequence counter for dialog requests to isolate late responses. */
  dialogReqSeq: number;
  /** Whether the SSE stream for the current target is currently connected. */
  streamConnected: boolean;
  /** Waiters notified when an in-flight input drain finishes. */
  drainWaiters: Array<() => void>;
  /** Waiters notified when an in-flight dialog HTTP POST finishes. */
  dialogWaiters: Array<() => void>;
  /** Waiters notified when an in-flight control command finishes. */
  commandWaiters: Array<() => void>;
  /** True while a dialog HTTP POST is actually in flight on the network. */
  dialogInFlight: boolean;
  /** True while a control command HTTP POST is actually in flight on the network. */
  commandInFlight: boolean;
  /** True while a tabs HTTP POST is actually in flight on the network. */
  tabsInFlight: boolean;
  /** Releases deferred while a JS dialog/command/reconnect blocked input, bucketed by tab_id. */
  deferredReleases: Map<string, BrowserViewInput[]>;
  /** True while selectTab is waiting for in-flight/release inputs to drain before switching. */
  switchingTab: boolean;
  /** True while reconnect is waiting for in-flight drain/command/dialog to settle before reopening. */
  reconnecting: boolean;
  queue: BrowserViewInput[];
  draining: boolean;
};

const id = (raw: unknown, name: string): string => {
  const v = (raw as Record<string, unknown> | null)?.[name];
  if (typeof v !== "string" || v === "" || v.length > 256)
    throw CoreError.invalid(`${name} is required`);
  return v;
};
const viewTopic = (p: unknown): Topic => ({
  topic: "browserView",
  workspace: id(p, "workspace"),
  agent: id(p, "agent"),
  session: id(p, "session"),
  viewer: id(p, "viewer"),
});

export class BrowserViews {
  readonly #ctx: Ctx;
  /** The tabs read and the stream, per shown view. */
  readonly #live: Live;
  /** The input being sent, per shown view. */
  readonly #drains: Live;
  readonly #views = new Map<string, View>();
  #accountKey: string | null = null;

  constructor(ctx: Ctx) {
    this.#ctx = ctx;
    this.#live = new Live(ctx.runner);
    this.#drains = new Live(ctx.runner);
    const { kernel } = ctx;
    kernel.source("browserView", {
      // Each frame goes out as it comes: a person controlling the browser sees their input land without a wait.
      coalesce: false,
      start: (topic) => this.#show(topic),
      stop: (topic) => {
        this.#live.stop(topic);
        this.#drains.stop(topic);
        this.#views.delete(topicKey(topic));
      },
      compute: (topic): Value => {
        const view = this.#views.get(topicKey(topic));
        return { ok: view ? valueOf(view) : null };
      },
      evictAfterMs: 0,
    });
    // Each call names its view as the topic does; a view no window shows any more is left alone.
    const viewOf = (p: unknown) => this.#views.get(topicKey(viewTopic(p)));
    kernel.calls({
      "browserView.selectTab": {
        run: (p: unknown) => {
          const view = viewOf(p);
          const tab = id(p, "tab");
          return Effect.sync(() => {
            if (!view || view.switchingTab) return null;
            const oldTab = view.tab;
            const shouldDrainReleases =
              view.controlling &&
              oldTab !== "" &&
              oldTab !== tab &&
              view.dialog == null &&
              !view.dialogPending &&
              !view.dialogInFlight &&
              !view.commandInFlight &&
              (view.draining || view.queue.some(isReleaseInput));
            const mustWaitInFlight =
              oldTab !== tab &&
              (view.dialogInFlight || view.commandInFlight || view.draining);
            if (shouldDrainReleases || mustWaitInFlight) {
              const target = view.target;
              if (shouldDrainReleases) {
                view.queue = view.queue.filter(isReleaseInput);
                if (!view.draining && view.queue.length > 0) {
                  view.draining = true;
                  this.#drains.run(view.topic, this.#drain(view));
                }
              } else {
                for (const queued of view.queue) {
                  if (isReleaseInput(queued)) {
                    enqueueDeferredRelease(view.deferredReleases, oldTab, queued);
                  }
                }
                view.queue = [];
              }
              this.#set(view, { switchingTab: true });
              this.#ctx.runner.fork(
                Effect.gen({ self: this }, function* () {
                  while (view.draining || view.dialogInFlight || view.commandInFlight) {
                    if (view.draining) yield* this.#waitForDrain(view);
                    if (view.dialogInFlight) yield* this.#waitForDialogInFlight(view);
                    if (view.commandInFlight) yield* this.#waitForCommand(view);
                    if (this.#views.get(topicKey(view.topic)) !== view) return;
                    if (view.target !== target) return;
                  }
                  if (this.#views.get(topicKey(view.topic)) !== view) return;
                  if (view.target !== target) return;
                  this.#commitTabSwitch(view, tab);
                })
              );
              return null;
            }
            this.#commitTabSwitch(view, tab);
            return null;
          });
        },
      },
      "browserView.reconnect": {
        run: (p: unknown) => {
          const view = viewOf(p);
          return Effect.sync(() => {
            if (!view || view.reconnecting || view.tabsInFlight) return null;
            const preferredTab = view.tab;
            if (
              view.draining ||
              view.pending ||
              view.commandInFlight ||
              view.dialogInFlight
            ) {
              view.reconnecting = true;
              this.#ctx.kernel.store.invalidate(view.topic);
              this.#ctx.runner.fork(
                Effect.gen({ self: this }, function* () {
                  while (
                    view.draining ||
                    view.pending ||
                    view.commandInFlight ||
                    view.dialogInFlight
                  ) {
                    if (view.draining) yield* this.#waitForDrain(view);
                    if (view.pending || view.commandInFlight)
                      yield* this.#waitForCommand(view);
                    if (view.dialogInFlight) yield* this.#waitForDialogInFlight(view);
                    if (this.#views.get(topicKey(view.topic)) !== view) return;
                  }
                  view.reconnecting = false;
                  this.#commitReconnect(view, preferredTab);
                })
              );
              return null;
            }
            this.#commitReconnect(view, preferredTab);
            return null;
          });
        },
      },
      "browserView.input": {
        run: (p: unknown) => {
          const view = viewOf(p);
          const raw = p as { input?: unknown; tab?: unknown };
          const input = inputSchema.safeParse(raw.input);
          if (!input.success) throw CoreError.invalid("input is not a browser input");
          return Effect.sync(() => {
            if (!view?.controlling) return false;
            if (typeof raw.tab === "string" && raw.tab !== "" && raw.tab !== view.tab) {
              return false;
            }
            const nextInput = input.data as BrowserViewInput;
            const release = isReleaseInput(nextInput);
            if (nextInput.type !== "navigate") {
              if (view.frame == null) return false;
              if (
                view.dialog != null ||
                view.dialogPending ||
                view.dialogInFlight ||
                view.commandInFlight ||
                view.tabsInFlight ||
                view.reconnecting
              ) {
                if (release) {
                  enqueueDeferredRelease(view.deferredReleases, view.tab, nextInput);
                  return true;
                }
                return false;
              }
              if ((view.pending || view.switchingTab) && !release) {
                return false;
              }
            } else if (
              view.pending ||
              view.dialogInFlight ||
              view.commandInFlight ||
              view.tabsInFlight ||
              view.reconnecting ||
              view.switchingTab
            ) {
              return false;
            }
            if (!enqueueInput(view.queue, nextInput)) {
              this.#set(view, { error: "queueFull" });
              return false;
            }
            if (!view.draining) {
              view.draining = true;
              this.#drains.run(view.topic, this.#drain(view));
            }
            return true;
          });
        },
      },
      "browserView.ackRestoredText": {
        run: (p: unknown) => {
          const view = viewOf(p);
          const seq = (p as { seq?: unknown }).seq;
          if (typeof seq !== "number" || !Number.isInteger(seq) || seq <= 0) {
            throw CoreError.invalid("seq must be a positive integer");
          }
          return Effect.sync(() => {
            if (!view || view.restoredTextSeq !== seq) return null;
            if (view.restoredText !== undefined || view.restoredTab !== undefined) {
              this.#set(view, { restoredText: undefined, restoredTab: undefined });
            }
            return null;
          });
        },
      },
      "browserView.command": {
        run: (p: unknown) => {
          const view = viewOf(p);
          const operation = operationSchema.safeParse(
            (p as { operation?: unknown }).operation
          );
          if (!operation.success) throw CoreError.invalid("operation is unknown");
          return (
            view ? this.#command(view, operation.data) : Effect.succeed(false)
          ).pipe(Effect.map((closed) => ({ closed })));
        },
      },
      "browserView.dialog": {
        run: (p: unknown) => {
          const view = viewOf(p);
          const parsed = dialogActionSchema.safeParse(p);
          if (!parsed.success) throw CoreError.invalid("dialog action is invalid");
          return (
            view
              ? this.#dialog(
                  view,
                  parsed.data.tab,
                  parsed.data.dialogId,
                  parsed.data.action,
                  parsed.data.promptText
                )
              : Effect.succeed(false)
          ).pipe(Effect.map((closed) => ({ closed })));
        },
      },
    });
    ctx.session.onChange(() => {
      const key = ctx.session.accountKey();
      if (key === this.#accountKey) return;
      this.#accountKey = key;
      // Nothing one account streamed is shown to another.
      for (const topic of kernel.store.liveTopics()) {
        if (topic.topic !== "browserView") continue;
        this.#live.stop(topic);
        this.#drains.stop(topic);
        this.#views.delete(topicKey(topic));
        kernel.store.invalidate(topic);
        this.#show(topic);
      }
    });
  }

  #show(topic: Topic): void {
    const view: View = {
      topic,
      tabs: [],
      tab: "",
      status: "loading",
      controlling: false,
      error: null,
      pending: false,
      dialogPending: false,
      dialog: null,
      restoredTextSeq: 0,
      closed: false,
      frame: null,
      controlVersion: "",
      target: 0,
      frameSeq: 0,
      dialogReqSeq: 0,
      streamConnected: false,
      drainWaiters: [],
      dialogWaiters: [],
      commandWaiters: [],
      dialogInFlight: false,
      commandInFlight: false,
      tabsInFlight: false,
      deferredReleases: new Map(),
      switchingTab: false,
      reconnecting: false,
      queue: [],
      draining: false,
    };
    this.#views.set(topicKey(topic), view);
    this.#live.run(topic, this.#open(view));
  }

  /** Stops the view's tabs read, stream and input, then runs `work` for it. */
  #restart(view: View, work: Effect.Effect<void>): void {
    view.target++;
    view.streamConnected = false;
    view.queue = [];
    this.#live.stop(view.topic);
    this.#drains.stop(view.topic);
    view.draining = false;
    this.#notifyDrainWaiters(view);
    this.#ctx.kernel.store.invalidate(view.topic);
    this.#live.run(view.topic, work);
  }

  #notifyDrainWaiters(view: View): void {
    const waiters = view.drainWaiters.splice(0);
    for (const wake of waiters) wake();
  }

  #notifyDialogWaiters(view: View): void {
    const waiters = view.dialogWaiters.splice(0);
    for (const wake of waiters) wake();
  }

  #notifyCommandWaiters(view: View): void {
    const waiters = view.commandWaiters.splice(0);
    for (const wake of waiters) wake();
  }

  #waitForCommand(view: View): Effect.Effect<void> {
    if (!view.pending && !view.commandInFlight) return Effect.void;
    return Effect.callback<void>((resume) => {
      if (!view.pending && !view.commandInFlight) {
        resume(Effect.void);
        return;
      }
      const wake = () => resume(Effect.void);
      view.commandWaiters.push(wake);
      return Effect.sync(() => {
        const idx = view.commandWaiters.indexOf(wake);
        if (idx >= 0) view.commandWaiters.splice(idx, 1);
      });
    });
  }

  #commitReconnect(view: View, preferredTab: string): void {
    view.controlling = false;
    view.switchingTab = false;
    view.reconnecting = false;
    view.frame = null;
    view.dialog = null;
    view.dialogPending = false;
    view.restoredText = undefined;
    view.restoredTab = undefined;
    view.dialogReqSeq += 1;
    this.#restart(view, this.#open(view, preferredTab));
  }

  #waitForDrain(view: View): Effect.Effect<void> {
    if (!view.draining) return Effect.void;
    return Effect.callback<void>((resume) => {
      if (!view.draining) {
        resume(Effect.void);
        return;
      }
      const wake = () => resume(Effect.void);
      view.drainWaiters.push(wake);
      return Effect.sync(() => {
        const idx = view.drainWaiters.indexOf(wake);
        if (idx >= 0) view.drainWaiters.splice(idx, 1);
      });
    });
  }

  #waitForDialogInFlight(view: View): Effect.Effect<void> {
    if (!view.dialogInFlight) return Effect.void;
    return Effect.callback<void>((resume) => {
      if (!view.dialogInFlight) {
        resume(Effect.void);
        return;
      }
      const wake = () => resume(Effect.void);
      view.dialogWaiters.push(wake);
      return Effect.sync(() => {
        const idx = view.dialogWaiters.indexOf(wake);
        if (idx >= 0) view.dialogWaiters.splice(idx, 1);
      });
    });
  }

  #commitTabSwitch(view: View, tab: string): void {
    view.controlling = false;
    view.switchingTab = false;
    view.tab = tab;
    view.frame = null;
    view.dialog = null;
    view.dialogPending = false;
    view.restoredText = undefined;
    view.restoredTab = undefined;
    view.dialogReqSeq += 1;
    this.#restart(view, this.#stream(view));
  }

  /** Interrupts queued inputs on dialog open: preserves unsent text & defers releases per tab. */
  #interruptQueueForDialog(
    view: View,
    rejectedInput?: BrowserViewInput
  ): Partial<BrowserViewValue> {
    const restoredParts: string[] = [];
    if (rejectedInput) {
      if (rejectedInput.type === "text") {
        restoredParts.push(rejectedInput.text);
      } else if (isReleaseInput(rejectedInput)) {
        enqueueDeferredRelease(view.deferredReleases, view.tab, rejectedInput);
      }
    }
    for (const queued of view.queue) {
      if (queued.type === "text") {
        restoredParts.push(queued.text);
      } else if (isReleaseInput(queued)) {
        enqueueDeferredRelease(view.deferredReleases, view.tab, queued);
      }
    }
    view.queue = [];
    if (restoredParts.length === 0) return {};
    nextRestoredTextSeq += 1;
    view.restoredTextSeq = nextRestoredTextSeq;
    return {
      restoredText: restoredParts.join(""),
      restoredTab: view.tab,
      restoredTextSeq: view.restoredTextSeq,
    };
  }

  #replayDeferredReleases(view: View): void {
    if (
      !view.controlling ||
      view.dialog != null ||
      view.dialogPending ||
      view.dialogInFlight ||
      view.commandInFlight ||
      view.tabsInFlight ||
      view.reconnecting ||
      !view.tab
    ) {
      return;
    }
    const deferred = view.deferredReleases.get(view.tab);
    if (!deferred || deferred.length === 0) return;
    view.deferredReleases.delete(view.tab);
    view.queue = [...deferred, ...view.queue];
    if (!view.draining && view.queue.length > 0) {
      view.draining = true;
      this.#drains.run(view.topic, this.#drain(view));
    }
  }

  #set(view: View, change: Partial<BrowserViewValue>): void {
    Object.assign(view, change);
    this.#ctx.kernel.store.invalidate(view.topic);
  }

  #path(view: View): string {
    const t = view.topic;
    return route`/v1/comma/workspaces/${String(t.workspace)}/browsers/${String(t.agent)}/${String(t.session)}`;
  }

  #post(
    view: View,
    operation: string,
    args: Record<string, unknown>
  ): Effect.Effect<z.output<typeof resultSchema>, CoreError> {
    const ctx = this.#ctx;
    return ctx.session.account().pipe(
      Effect.flatMap((account) =>
        ctx.api.request(account, "POST", this.#path(view), resultSchema, {
          viewer_id: String(view.topic.viewer),
          operation,
          args,
        })
      )
    );
  }

  /** Reads the tabs (preserving preferredTab, then active_tab_id, then the first), then streams it. */
  #open(view: View, preferredTab = ""): Effect.Effect<void> {
    return Effect.gen({ self: this }, function* () {
      const previousTabs = view.tabs;
      view.controlVersion = "";
      view.queue = [];
      view.tabsInFlight = true;
      this.#set(view, {
        tab: "",
        tabs: [],
        controlling: false,
        status: "loading",
        error: null,
        closed: false,
        dialog: null,
        dialogPending: false,
        restoredText: undefined,
        restoredTab: undefined,
        frame: null,
      });
      const answer = yield* this.#post(view, "tabs", {}).pipe(
        Effect.result,
        Effect.ensuring(
          Effect.sync(() => {
            view.tabsInFlight = false;
          })
        )
      );
      if (Result.isFailure(answer)) {
        if (gone(answer.failure)) {
          this.#set(view, {
            status: "disconnected",
            controlling: false,
            error: null,
            closed: true,
          });
          return;
        }
        this.#set(view, {
          status: "disconnected",
          error: busy(answer.failure) ? "busy" : "tabs",
        });
        return;
      }
      const tabs = reuseTabs(previousTabs, answer.success.tabs ?? []);
      const activeTabId = answer.success.active_tab_id ?? "";
      const nextTab =
        (preferredTab && tabs.some((t) => t.tab_id === preferredTab)
          ? preferredTab
          : undefined) ??
        (activeTabId && tabs.some((t) => t.tab_id === activeTabId)
          ? activeTabId
          : undefined) ??
        tabs[0]?.tab_id ??
        "";
      this.#set(view, { tabs, tab: nextTab });
      yield* this.#stream(view);
    });
  }

  /** Streams the selected tab: a stream that ends is opened again 250 ms later; one that fails stops. */
  #stream(view: View): Effect.Effect<void> {
    const ctx = this.#ctx;
    return Effect.gen({ self: this }, function* () {
      const tab = view.tab;
      if (!tab) return;
      this.#set(view, { error: null, status: "connecting" });
      const account = yield* ctx.session.account().pipe(Effect.option);
      if (Option.isNone(account)) return;
      const query = new URLSearchParams({
        tab_id: tab,
        viewer_id: String(view.topic.viewer),
      });
      const once = Effect.scoped(
        ctx.api.stream(account.value, `${this.#path(view)}/events?${query}`).pipe(
          Effect.flatMap((body) => {
            view.streamConnected = true;
            return readEvents(body, (raw) => Effect.sync(() => this.#event(view, raw)));
          })
        )
      );
      for (;;) {
        const ended = yield* Effect.result(once);
        if (Result.isFailure(ended)) {
          view.streamConnected = false;
          view.target += 1;
          view.switchingTab = false;
          for (const queued of view.queue) {
            if (isReleaseInput(queued)) {
              enqueueDeferredRelease(view.deferredReleases, view.tab, queued);
            }
          }
          view.queue = [];
          this.#drains.stop(view.topic);
          view.draining = false;
          this.#notifyDrainWaiters(view);
          view.dialogReqSeq += 1;
          this.#notifyDialogWaiters(view);
          this.#set(view, {
            status: "disconnected",
            controlling: false,
            frame: null,
            dialog: null,
            dialogPending: false,
            restoredText: undefined,
            restoredTab: undefined,
            error: "stream",
          });
          return;
        }
        yield* Effect.sleep(Duration.millis(BROWSER_RECONNECT_MS));
      }
    });
  }

  #event(view: View, raw: unknown): void {
    const parsed = eventSchema.safeParse(raw);
    if (!parsed.success) return;
    const event = parsed.data;
    const change: Partial<View> = {};
    if (event.browser.updated_at >= view.controlVersion) {
      view.controlVersion = event.browser.updated_at;
      const nextStatus =
        event.browser.control === "human"
          ? "human"
          : event.browser.control === "handoff_pending"
            ? "waiting"
            : "agent";
      if (view.status !== nextStatus) change.status = nextStatus;
      const nextStorageError = event.browser.storage_error ?? null;
      if (view.storageError !== nextStorageError)
        change.storageError = nextStorageError;
      if (view.controlling !== event.can_control) {
        change.controlling = event.can_control;
        if (view.controlling && !event.can_control) {
          Object.assign(change, this.#interruptQueueForDialog(view));
        }
      }
    }
    if (event.dialog !== undefined) {
      const nextDialog = event.dialog ?? null;
      const prevDialog = view.dialog ?? null;
      if (!sameDialog(prevDialog, nextDialog)) {
        change.dialog = nextDialog;
        if (nextDialog !== null) {
          view.dialogReqSeq += 1;
          change.dialogPending = false;
          Object.assign(change, this.#interruptQueueForDialog(view));
        }
      }
    }
    if (event.frame && event.frame.tab_id === view.tab) {
      view.frameSeq += 1;
      change.frame = {
        seq: view.frameSeq,
        data: event.frame.data,
        width: event.frame.metadata.deviceWidth,
        height: event.frame.metadata.deviceHeight,
      };
    }
    if (Object.keys(change).length === 0) return;
    this.#set(view, change);
    if (view.dialog == null && !view.dialogPending && !view.dialogInFlight) {
      this.#replayDeferredReleases(view);
    }
  }

  /** A control command on the selected tab; its result applies only while the same tab is shown. */
  #close(view: View, extra: Partial<BrowserViewValue> = {}): void {
    view.target += 1;
    view.streamConnected = false;
    view.switchingTab = false;
    view.reconnecting = false;
    view.tabsInFlight = false;
    view.commandInFlight = false;
    view.dialogInFlight = false;
    view.dialogReqSeq += 1;
    view.queue = [];
    view.deferredReleases.clear();
    this.#live.stop(view.topic);
    this.#drains.stop(view.topic);
    view.draining = false;
    this.#notifyDrainWaiters(view);
    this.#notifyDialogWaiters(view);
    this.#notifyCommandWaiters(view);
    this.#set(view, {
      pending: false,
      dialogPending: false,
      dialog: null,
      frame: null,
      restoredText: undefined,
      restoredTab: undefined,
      status: "disconnected",
      controlling: false,
      error: null,
      closed: true,
      ...extra,
    });
  }

  #command(
    view: View,
    operation: z.output<typeof operationSchema>
  ): Effect.Effect<boolean> {
    return Effect.gen({ self: this }, function* () {
      if (view.pending || view.commandInFlight || view.tabsInFlight) return false;
      const target = view.target;
      this.#set(view, { pending: true, error: null });
      if (operation === "return_control") {
        if (
          view.dialog == null &&
          !view.dialogPending &&
          !view.dialogInFlight &&
          !view.draining &&
          view.queue.length > 0
        ) {
          view.draining = true;
          this.#drains.run(view.topic, this.#drain(view));
        }
        while (view.draining || view.dialogInFlight) {
          if (view.draining) yield* this.#waitForDrain(view);
          if (view.dialogInFlight) yield* this.#waitForDialogInFlight(view);
          if (this.#views.get(topicKey(view.topic)) !== view) return false;
          if (view.target !== target || !view.streamConnected) {
            this.#set(view, { pending: false });
            this.#notifyCommandWaiters(view);
            return false;
          }
        }
      }
      view.commandInFlight = true;
      const answer = yield* this.#post(view, operation, { tab_id: view.tab }).pipe(
        Effect.result,
        Effect.ensuring(
          Effect.sync(() => {
            view.commandInFlight = false;
          })
        )
      );
      if (this.#views.get(topicKey(view.topic)) !== view) return false;
      if (Result.isFailure(answer)) {
        if (gone(answer.failure)) {
          this.#close(view);
          return true;
        }
        this.#set(view, {
          pending: false,
          error: busy(answer.failure) ? "busy" : "control",
        });
        this.#notifyCommandWaiters(view);
        if (operation === "return_control") {
          this.#replayDeferredReleases(view);
        }
        return false;
      }
      const closed = answer.success.status === "closed";
      if (closed) {
        const isCurrent = answer.success.updated_at >= view.controlVersion;
        if (isCurrent) view.controlVersion = answer.success.updated_at;
        this.#close(
          view,
          isCurrent ? { storageError: answer.success.storage_error ?? null } : {}
        );
        return true;
      }
      if (
        view.target !== target ||
        ((operation === "take_control" || operation === "return_control") &&
          !view.streamConnected)
      ) {
        this.#set(view, { pending: false });
        this.#notifyCommandWaiters(view);
        return false;
      }
      const change: Partial<BrowserViewValue> = { pending: false };
      if (answer.success.updated_at >= view.controlVersion) {
        view.controlVersion = answer.success.updated_at;
        change.status =
          answer.success.control === "human"
            ? "human"
            : answer.success.control === "handoff_pending"
              ? "waiting"
              : "agent";
        change.controlling = operation === "take_control";
        change.storageError = answer.success.storage_error ?? null;
      }
      if (operation === "return_control") {
        view.deferredReleases.delete(view.tab);
      }
      this.#set(view, change);
      this.#notifyCommandWaiters(view);
      if (operation === "take_control") {
        this.#replayDeferredReleases(view);
      }
      return false;
    });
  }

  /** Resolves a JS dialog serialized with input drain and isolated by `(tab, dialogId, dialogReqSeq)`. */
  #dialog(
    view: View,
    expectedTab: string,
    expectedDialogId: string | undefined,
    action: "accept" | "dismiss",
    promptText?: string
  ): Effect.Effect<boolean> {
    return Effect.gen({ self: this }, function* () {
      if (
        view.pending ||
        view.commandInFlight ||
        view.tabsInFlight ||
        view.reconnecting ||
        view.dialogPending
      ) {
        return false;
      }
      if (
        !view.controlling ||
        view.tab !== expectedTab ||
        !dialogMatches(view.dialog, expectedDialogId)
      ) {
        return false;
      }
      const target = view.target;
      const reqSeq = ++view.dialogReqSeq;
      this.#set(view, { dialogPending: true, error: null });
      while (view.draining || view.dialogInFlight) {
        if (view.draining) yield* this.#waitForDrain(view);
        if (view.dialogInFlight) yield* this.#waitForDialogInFlight(view);
        if (this.#views.get(topicKey(view.topic)) !== view) return false;
      }
      if (
        reqSeq !== view.dialogReqSeq ||
        view.target !== target ||
        view.pending ||
        view.commandInFlight ||
        view.tabsInFlight ||
        view.reconnecting ||
        !view.controlling ||
        view.tab !== expectedTab ||
        !dialogMatches(view.dialog, expectedDialogId)
      ) {
        if (reqSeq === view.dialogReqSeq) {
          this.#set(view, { dialogPending: false });
        }
        return false;
      }
      const args: Record<string, unknown> = { tab_id: expectedTab, action };
      if (expectedDialogId !== undefined) args.dialog_id = expectedDialogId;
      if (promptText !== undefined) args.prompt_text = promptText;
      view.dialogInFlight = true;
      const answer = yield* this.#post(view, "dialog", args).pipe(
        Effect.result,
        Effect.onInterrupt(() =>
          Effect.sync(() => {
            view.dialogInFlight = false;
            this.#notifyDialogWaiters(view);
          })
        )
      );
      view.dialogInFlight = false;
      if (this.#views.get(topicKey(view.topic)) !== view) {
        this.#notifyDialogWaiters(view);
        return false;
      }
      const isLatestReq = reqSeq === view.dialogReqSeq;
      if (Result.isFailure(answer)) {
        if (gone(answer.failure)) {
          this.#close(view);
          return true;
        }
        if (isLatestReq) {
          this.#set(view, {
            dialogPending: false,
            error: busy(answer.failure) ? "busy" : "control",
          });
        }
        if (
          view.dialog == null &&
          !view.dialogPending &&
          !view.dialogInFlight &&
          !view.commandInFlight &&
          !view.tabsInFlight &&
          !view.reconnecting
        ) {
          this.#replayDeferredReleases(view);
        }
        this.#notifyDialogWaiters(view);
        return false;
      }
      if (answer.success.status === "closed") {
        const isCurrent = answer.success.updated_at >= view.controlVersion;
        if (isCurrent) view.controlVersion = answer.success.updated_at;
        this.#close(
          view,
          isCurrent ? { storageError: answer.success.storage_error ?? null } : {}
        );
        return true;
      }
      const change: Partial<BrowserViewValue> = {};
      if (isLatestReq) {
        change.dialogPending = false;
      }
      if (
        view.target === target &&
        view.tab === expectedTab &&
        dialogMatches(view.dialog, expectedDialogId)
      ) {
        change.dialog = answer.success.dialog ?? null;
      }
      if (Object.keys(change).length > 0) {
        this.#set(view, change);
      }
      if (
        view.dialog == null &&
        !view.dialogPending &&
        !view.dialogInFlight &&
        !view.commandInFlight &&
        !view.tabsInFlight &&
        !view.reconnecting
      ) {
        this.#replayDeferredReleases(view);
      }
      this.#notifyDialogWaiters(view);
      return false;
    });
  }

  /** Sends the waiting input in order while this viewer controls the same tab; a failure lets go of control. */
  #drain(view: View): Effect.Effect<void> {
    return Effect.gen({ self: this }, function* () {
      const target = view.target;
      const tab = view.tab;
      while (
        view.controlling &&
        view.target === target &&
        view.queue.length > 0 &&
        !view.dialog &&
        !view.dialogPending &&
        !view.dialogInFlight
      ) {
        const next = view.queue.shift()!;
        const sent = yield* (
          next.type === "navigate"
            ? this.#post(view, "navigate", {
                tab_id: tab,
                url: next.url,
                observe: false,
              })
            : this.#post(view, "input", { tab_id: tab, input: next })
        ).pipe(Effect.result);
        if (this.#views.get(topicKey(view.topic)) !== view) break;
        if (Result.isFailure(sent)) {
          if (gone(sent.failure)) {
            if (view.target === target) this.#close(view);
            break;
          }
          if (view.target === target) {
            const restoredPatch = this.#interruptQueueForDialog(view);
            this.#set(view, {
              ...restoredPatch,
              controlling: false,
              error: "input" satisfies BrowserViewError,
            });
          }
          break;
        }
        const rejected =
          sent.success.accepted === false || sent.success.dialog_open === true;
        const openedDialog = sent.success.dialog != null;
        if (rejected || openedDialog) {
          const restoredPatch = this.#interruptQueueForDialog(
            view,
            rejected ? next : undefined
          );
          if (view.target === target) {
            const change: Partial<BrowserViewValue> = { ...restoredPatch };
            if (sent.success.dialog !== undefined) {
              change.dialog = sent.success.dialog ?? null;
            }
            if (Object.keys(change).length > 0) {
              this.#set(view, change);
            }
          }
          break;
        }
        if (next.type === "navigate") {
          // The tab is at a new address: the view names it. A failed read keeps the tabs it had.
          const read = yield* this.#post(view, "tabs", {}).pipe(Effect.result);
          if (this.#views.get(topicKey(view.topic)) !== view) break;
          if (Result.isFailure(read) && gone(read.failure)) {
            if (view.target === target) this.#close(view);
            break;
          }
          if (Result.isSuccess(read) && view.target === target && read.success.tabs)
            this.#set(view, { tabs: read.success.tabs });
        }
      }
    }).pipe(
      Effect.ensuring(
        Effect.sync(() => {
          view.queue = [];
          view.draining = false;
          this.#notifyDrainWaiters(view);
        })
      )
    );
  }
}

function reuseTabs(
  previous: BrowserViewTab[],
  incoming: BrowserViewTab[]
): BrowserViewTab[] {
  if (previous.length === 0) return incoming;
  const byId = new Map(previous.map((t) => [t.tab_id, t]));
  let allSame = previous.length === incoming.length;
  const next = incoming.map((tab, idx) => {
    const old = byId.get(tab.tab_id);
    if (old && old.title === tab.title && old.url === tab.url) {
      if (previous[idx] !== old) allSame = false;
      return old;
    }
    allSame = false;
    return tab;
  });
  return allSame ? previous : next;
}

function isReleaseInput(input: BrowserViewInput): boolean {
  return input.type === "mouseReleased" || input.type === "keyUp";
}

function releaseKey(input: BrowserViewInput): string {
  if (input.type === "mouseReleased") return `mouseReleased:${input.button}`;
  if (input.type === "keyUp") return `keyUp:${input.key}:${input.code}`;
  return input.type;
}

function enqueueDeferredRelease(
  map: Map<string, BrowserViewInput[]>,
  tab: string,
  input: BrowserViewInput
): void {
  if (!tab) return;
  let list = map.get(tab);
  if (!list) {
    list = [];
    map.set(tab, list);
  }
  const key = releaseKey(input);
  const idx = list.findIndex((item) => releaseKey(item) === key);
  if (idx >= 0) {
    list[idx] = input;
    return;
  }
  if (list.length < RELEASE_RESERVED) {
    list.push(input);
  }
}

/** Coalesces tail mouseMoved/mouseWheel inputs and reserves slots for mouseReleased/keyUp. */
function enqueueInput(queue: BrowserViewInput[], input: BrowserViewInput): boolean {
  const tail = queue.at(-1);
  if (
    input.type === "mouseMoved" &&
    tail?.type === "mouseMoved" &&
    tail.modifiers === input.modifiers &&
    tail.button === input.button &&
    tail.buttons === input.buttons
  ) {
    queue[queue.length - 1] = input;
    return true;
  }
  if (
    input.type === "mouseWheel" &&
    tail?.type === "mouseWheel" &&
    tail.modifiers === input.modifiers
  ) {
    const tailDx = tail.deltaX ?? 0;
    const tailDy = tail.deltaY ?? 0;
    const nextDx = input.deltaX ?? 0;
    const nextDy = input.deltaY ?? 0;
    if (
      Math.sign(tailDx) === Math.sign(nextDx) &&
      Math.sign(tailDy) === Math.sign(nextDy)
    ) {
      queue[queue.length - 1] = {
        ...input,
        deltaX: Math.max(-4000, Math.min(4000, tailDx + nextDx)),
        deltaY: Math.max(-4000, Math.min(4000, tailDy + nextDy)),
      };
      return true;
    }
  }
  const isRelease = input.type === "mouseReleased" || input.type === "keyUp";
  const limit = isRelease ? MAX_QUEUED : NORMAL_MAX_QUEUED;
  if (queue.length >= limit) return false;
  queue.push(input);
  return true;
}

function sameDialog(a: BrowserViewDialog | null, b: BrowserViewDialog | null): boolean {
  if (a === b) return true;
  if (!a || !b) return false;
  return (
    (a.id ?? null) === (b.id ?? null) &&
    a.type === b.type &&
    a.message === b.message &&
    (a.default_prompt ?? null) === (b.default_prompt ?? null)
  );
}

function dialogMatches(
  current: BrowserViewDialog | null | undefined,
  expectedId: string | undefined
): boolean {
  if (!current) return false;
  const currentId = current.id !== undefined ? String(current.id) : "";
  if (currentId !== "") {
    return expectedId !== undefined && expectedId !== "" && currentId === expectedId;
  }
  return expectedId === undefined;
}

/** The server still runs an earlier operation on this browser (the agent's, or one whose outcome is unknown). */
function busy(error: CoreError): boolean {
  return (
    error.code === "browser_outcome_pending" || error.code === "browser_driver_busy"
  );
}

/** The browser is already closed or gone on the server. */
function gone(error: CoreError): boolean {
  return error.code === "browser_not_ready" || error.code === "browser_not_found";
}

function valueOf(view: View): BrowserViewValue {
  return {
    tabs: view.tabs,
    tab: view.tab,
    status: view.status,
    controlling: view.controlling,
    ...(view.storageError === undefined ? {} : { storageError: view.storageError }),
    error: view.error,
    pending: view.pending || view.tabsInFlight || view.reconnecting,
    ...(view.switchingTab ? { switchingTab: true } : {}),
    ...(view.dialogPending ? { dialogPending: true } : {}),
    ...(view.dialog === undefined ? {} : { dialog: view.dialog }),
    ...(view.restoredText === undefined ? {} : { restoredText: view.restoredText }),
    ...(view.restoredTab === undefined ? {} : { restoredTab: view.restoredTab }),
    ...(view.restoredTextSeq ? { restoredTextSeq: view.restoredTextSeq } : {}),
    ...(view.closed ? { closed: true } : {}),
    frame: view.frame,
  };
}
