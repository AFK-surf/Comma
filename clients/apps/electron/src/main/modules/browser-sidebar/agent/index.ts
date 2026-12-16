import { z } from "zod";
import { clockSleep, type MainClock } from "../../../clock";
import cursorScript from "./cursor.js?raw";
import pageScript from "./page.js?raw";

/**
 * The agent's commands on an in-app browser tab, over the CDP session of one
 * client-control call. They follow the cloud browser's contract
 * (SalixAgent.Browser.Commands): every action returns a receipt with the
 * tab's URL, title and a viewport snapshot after the action; element refs
 * (`e12`) come from snapshots and stay valid until the document navigates;
 * `actions` runs up to ten steps in one call. Page scripts run in the
 * "comma-agent" isolated world, which outlives the debugger attachment, so a
 * ref from one call still names its element in the next.
 */

const WORLD_NAME = "comma-agent";
const RECEIPT_CHARS = 6_000;
const SNAPSHOT_CHARS = 12_000;
const MAX_SNAPSHOT_CHARS = 40_000;
const SETTLE_MS = 5_000;
const NAVIGATE_MS = 15_000;
const POLL_MS = 100;
const MISSING_RETRY_MS = 3_000;
const MISSING_RETRY_POLL_MS = 50;
const DOM_IDLE_FAST_FAIL_MS = 500;
const PRESENCE_REFRESH_MS = 10_000;
// The station gives a client-control call 30 seconds: a batch and the
// receipt after it (its settle and snapshot) end before that.
export const BROWSER_AGENT_BATCH_MS = 20_000;
/** The longest one command can take: a batch, then its receipt. */
export const BROWSER_AGENT_COMMAND_TIMEOUT_MS = 28_000;
/** How long agent presence stays lit and attached while idle between commands. */
export const BROWSER_AGENT_PRESENCE_IDLE_MS = 30_000;
export const BROWSER_AGENT_USER_TOOK_CONTROL_MESSAGE =
  "The user took control of this browser tab. Stop calling browser commands on this tab immediately and wait until the user returns control; once control is returned, call snapshot before acting.";
const PRESENCE_OP_TIMEOUT_MS = 3_000;
const MAX_STEPS = 10;

export type BrowserAgentPresenceMode = "enter" | "steady";

// Failures before any input reached the page. A batch reports them as its
// failed step; every other failure is an unknown outcome and fails the batch.
const LOCAL_FAILURES = new Set([
  "target_not_found",
  "ambiguous_target",
  "stale_element",
  "invalid_input",
  "invalid_url",
  "wait_timeout",
  "dialog_open",
  "batch_timeout",
]);

const targetFields = {
  ref: z.string().trim().min(1).max(32).optional(),
  target: z.string().trim().min(1).max(1_024).optional(),
};
const bounded = (max: number) => z.string().max(max);

const navigateStep = z
  .object({ op: z.literal("navigate"), url: bounded(4_096) })
  .strict();
const clickStep = z
  .object({
    op: z.literal("click"),
    ...targetFields,
    x: z.number().min(0).max(10_000).optional(),
    y: z.number().min(0).max(10_000).optional(),
  })
  .strict();
const fillStep = z
  .object({ op: z.literal("fill"), ...targetFields, text: bounded(4_096) })
  .strict();
const pressStep = z
  .object({ op: z.literal("press"), ...targetFields, key: bounded(128) })
  .strict();
const scrollStep = z
  .object({
    op: z.literal("scroll"),
    ...targetFields,
    x: z.number().min(-4_000).max(4_000).optional(),
    y: z.number().min(-4_000).max(4_000).optional(),
  })
  .strict();
const selectStep = z
  .object({ op: z.literal("select"), ...targetFields, value: bounded(1_024) })
  .strict();
const waitStep = z
  .object({
    op: z.literal("wait"),
    selector: bounded(1_024).optional(),
    text: bounded(256).optional(),
    timeoutMs: z.number().int().min(1).max(10_000).optional(),
    urlContains: bounded(4_096).optional(),
  })
  .strict();

const browserAgentStepSchema = z.discriminatedUnion("op", [
  navigateStep,
  clickStep,
  fillStep,
  pressStep,
  scrollStep,
  selectStep,
  waitStep,
]);
export type BrowserAgentStep = z.output<typeof browserAgentStepSchema>;

const tabId = z.string().trim().min(1).max(256);
const observeField = { observe: z.boolean().optional() };

/** Input schemas of the commands, by client-control API id. */
export const browserAgentInputSchemas = {
  snapshot: z
    .object({
      tabId,
      includeLocators: z.boolean().optional(),
      interactiveOnly: z.boolean().optional(),
      maxChars: z.number().int().min(500).max(MAX_SNAPSHOT_CHARS).optional(),
      ref: targetFields.ref,
      scope: z.enum(["viewport", "full", "subtree"]).optional(),
    })
    .strict(),
  navigate: navigateStep
    .omit({ op: true })
    .extend({ tabId, ...observeField })
    .strict(),
  click: clickStep
    .omit({ op: true })
    .extend({ tabId, ...observeField })
    .strict(),
  fill: fillStep
    .omit({ op: true })
    .extend({ tabId, ...observeField })
    .strict(),
  press: pressStep
    .omit({ op: true })
    .extend({ tabId, ...observeField })
    .strict(),
  scroll: scrollStep
    .omit({ op: true })
    .extend({ tabId, ...observeField })
    .strict(),
  select: selectStep
    .omit({ op: true })
    .extend({ tabId, ...observeField })
    .strict(),
  wait: waitStep
    .omit({ op: true })
    .extend({ tabId, ...observeField })
    .strict(),
  actions: z
    .object({
      tabId,
      steps: z.array(browserAgentStepSchema).min(1).max(MAX_STEPS),
      ...observeField,
    })
    .strict(),
  dialog: z
    .object({
      tabId,
      action: z.enum(["accept", "dismiss"]),
      promptText: bounded(4_096).optional(),
    })
    .strict(),
} as const;

export type BrowserAgentOperation = keyof typeof browserAgentInputSchemas;
export type BrowserAgentInput = {
  [Op in BrowserAgentOperation]: z.output<(typeof browserAgentInputSchemas)[Op]>;
};

/** The CDP session of one call, attached to the tab's WebContents. */
export interface BrowserAgentCdp {
  send(method: string, params?: Record<string, unknown>): Promise<unknown>;
  /** Subscribes to protocol events; the returned function unsubscribes. */
  onEvent(
    listener: (method: string, params: Record<string, unknown>) => void
  ): () => void;
}

/** What Main keeps per tab between calls: the document its refs belong to. */
export interface BrowserAgentRefs {
  document: string;
  next: number;
}

/** Where the agent's cursor is in the tab's viewport. */
export interface BrowserAgentPoint {
  x: number;
  y: number;
}

export interface BrowserAgentTab {
  readonly cdp: BrowserAgentCdp;
  readonly clock: MainClock;
  readonly platform: NodeJS.Platform;
  readonly tabId: string;
  /**
   * Navigates the way the tab's address bar does; settles when the load
   * does, with the error that stopped it (a DNS or connection failure).
   */
  navigate(url: string): Promise<string | undefined>;
  title(): string;
  url(): string;
  /** Whether the person can see the tab now: the agent's cursor glides only then. */
  visible(): boolean;
  /** Called when a page JavaScript dialog closes (including external user dismissal). */
  onDialogClosed?: (() => void) | undefined;
  /** Called around synthetic CDP Input.* dispatches so Main ignores them for human takeover. */
  onInputDispatch?: ((active: boolean) => void) | undefined;
  refs: BrowserAgentRefs | undefined;
  /** Kept across documents, so a new page shows the cursor where it was. */
  cursor: BrowserAgentPoint | undefined;
}

interface Dialog {
  defaultPrompt?: string | undefined;
  message: string;
  type: string;
}

type Target =
  | { ref: string }
  | { selector: string }
  | { exact: boolean; text: string }
  | { name?: string | undefined; role: string }
  | { href: string };

export class BrowserAgentError extends Error {
  constructor(
    readonly reason: string,
    readonly details: Record<string, unknown> = {}
  ) {
    super(typeof details.message === "string" ? details.message : reason);
  }
}

const fail = (reason: string, details?: Record<string, unknown>): never => {
  throw new BrowserAgentError(reason, details);
};

/**
 * The agent's control of one tab while the debugger is attached to it.
 * Main keeps the session attached across active agent presence (idle soft
 * lease) and while a page dialog waits for an answer (`holding`), tearing it
 * down cleanly on lease expiry, human takeover, external detach, or errors.
 */
export class BrowserAgentSession {
  readonly #tab: BrowserAgentTab;
  #started = false;
  #unsubscribe: (() => void) | undefined;
  #dialog: Dialog | undefined;
  /** The last dialog that closed: something other than the agent may answer one. */
  #closedDialog: Dialog | undefined;
  #dialogWaiters = new Set<() => void>();
  #mainFrame: string | undefined;
  #document: string | undefined;
  /** The URL the current document's error page stands for, if it is one. */
  #unreachable: string | undefined;
  #loads = 0;
  #phase: "idle" | "navigating" | "committed" = "idle";
  #domReady = false;
  #stateWaiters = new Set<() => void>();
  /** When the running command must have ended: no command outlives Main's timeout. */
  #commandDeadline = Infinity;
  #stopped = false;
  #focusEmulated = false;
  #worldContextId: number | undefined;
  #worldEpoch = 0;
  #pageLoaded = false;
  #cursorLoaded = false;
  #cursorBootScriptId: string | undefined;
  #presenceScriptId: string | undefined;
  #presenceScriptKey: string | undefined;
  #presenceActive = false;
  #presentWorldEpoch = -1;
  #lastPresentAt = -Infinity;
  #abortedForTakeover = false;
  #abortWaiters = new Set<() => void>();

  constructor(tab: BrowserAgentTab) {
    this.#tab = tab;
  }

  /** True while a JavaScript dialog of the page waits for an answer. */
  get holding() {
    return !this.#stopped && this.#dialog !== undefined;
  }

  /**
   * Runs one command and returns its result: a receipt for an action, the
   * snapshot for `snapshot`. A failure returns `{ error }` with its reason
   * instead of throwing, so the CLI shows it to the agent.
   */
  async command<Op extends BrowserAgentOperation>(
    op: Op,
    input: BrowserAgentInput[Op]
  ): Promise<Record<string, unknown>> {
    // A second before Main gives up on the call, the command stops sending.
    this.#commandDeadline =
      this.#tab.clock.now() + BROWSER_AGENT_COMMAND_TIMEOUT_MS - 1_000;
    try {
      if (!this.#started) await this.#start();
      // Keep the page lit across the command and across subsequent LLM
      // thinking pauses; enter surges once per presence window, then refreshes
      // only on a new document or after PRESENCE_REFRESH_MS.
      await this.#presentIfNeeded(this.#presenceActive ? "steady" : "enter");
      try {
        const result = await this.#run(op, input);
        if (this.#abortedForTakeover) {
          fail("user_took_control", {
            message: BROWSER_AGENT_USER_TOOK_CONTROL_MESSAGE,
          });
        }
        return result;
      } finally {
        if (!this.#stopped && !this.#dialog) {
          await this.#presentIfNeeded("steady");
        }
      }
    } catch (error) {
      if (error instanceof BrowserAgentError) {
        return { tabId: this.#tab.tabId, error: error.reason, ...error.details };
      }
      throw error;
    } finally {
      this.#commandDeadline = Infinity;
    }
  }

  /**
   * Arms top-frame document_start cursor injection so the tab's first or next
   * navigation renders the edge glow immediately with zero blank gap.
   */
  async armPresenceOnNewDocument(
    mode: BrowserAgentPresenceMode = "enter",
    holdMs = BROWSER_AGENT_PRESENCE_IDLE_MS
  ): Promise<void> {
    await this.#withPresenceDeadline(async () => {
      if (!this.#started) await this.#start();
      this.#presenceActive = true;
      await this.#ensureCursorBootScript();
      await this.#syncPresenceScript(mode, holdMs);
    });
  }

  /**
   * Activates or renews cursor presence on the current document and keeps
   * new-document continuation armed in steady mode.
   */
  async activatePresence(
    mode: BrowserAgentPresenceMode = "steady",
    holdMs = BROWSER_AGENT_PRESENCE_IDLE_MS
  ): Promise<void> {
    await this.#withPresenceDeadline(async () => {
      if (!this.#started) await this.#start();
      await this.#present(holdMs, mode);
    });
  }

  /**
   * Removes new-document continuation scripts and smoothly fades out the
   * current document's overlay.
   */
  async deactivatePresence(): Promise<void> {
    await this.#withPresenceDeadline(async () => {
      this.#presenceActive = false;
      this.#presentWorldEpoch = -1;
      this.#lastPresentAt = -Infinity;
      await this.#removePresenceScripts();
      if (!this.#stopped && !this.#dialog && this.#started) {
        await this.#evaluate(
          "globalThis.__commaAgentCursor && globalThis.__commaAgentCursor.deactivate ? globalThis.__commaAgentCursor.deactivate() : false",
          { needCursor: false, needPage: false }
        );
      }
    });
  }

  /**
   * Immediately interrupts any in-flight command because the user explicitly
   * clicked Take control, removes new-document continuation scripts, and fades
   * out the overlay before ending the session.
   */
  async abortForUserTakeover(): Promise<void> {
    this.#abortedForTakeover = true;
    this.#presenceActive = false;
    this.#presentWorldEpoch = -1;
    this.#lastPresentAt = -Infinity;
    for (const wake of this.#abortWaiters) wake();
    this.#abortWaiters.clear();
    this.#wakeStateWaiters();
    if (!this.#stopped) {
      const ids = [this.#presenceScriptId, this.#cursorBootScriptId].filter(
        (id): id is string => id !== undefined
      );
      this.#presenceScriptId = undefined;
      this.#presenceScriptKey = undefined;
      this.#cursorBootScriptId = undefined;
      for (const identifier of ids) {
        await this.#tab.cdp
          .send("Page.removeScriptToEvaluateOnNewDocument", { identifier })
          .catch(() => undefined);
      }
      if (!this.#dialog && this.#worldContextId !== undefined) {
        await this.#tab.cdp
          .send("Runtime.evaluate", {
            contextId: this.#worldContextId,
            expression:
              "globalThis.__commaAgentCursor && globalThis.__commaAgentCursor.deactivate ? globalThis.__commaAgentCursor.deactivate() : false",
            returnByValue: true,
          })
          .catch(() => undefined);
      }
    }
    this.stop();
  }

  async #withPresenceDeadline(work: () => Promise<void>) {
    if (this.#stopped) return;
    const restore = this.#commandDeadline === Infinity;
    if (restore) {
      this.#commandDeadline = this.#tab.clock.now() + PRESENCE_OP_TIMEOUT_MS;
    }
    try {
      await work();
    } catch (error) {
      if (!(error instanceof BrowserAgentError)) throw error;
    } finally {
      if (restore) this.#commandDeadline = Infinity;
    }
  }

  async #start() {
    if (this.#started) return;
    this.#started = true;
    this.#unsubscribe = this.#tab.cdp.onEvent((method, params) =>
      this.#event(method, params)
    );
    // Enabling the domain reports a dialog that is already open.
    await this.#send("Page.enable", {}, { raceDialog: false });
    if (!this.#dialog) {
      await this.#readFrame().catch((error: unknown) => {
        if (
          this.#abortedForTakeover ||
          !(error instanceof BrowserAgentError) ||
          error.reason === "user_took_control"
        ) {
          throw error;
        }
      });
    }
  }

  /** Ends the session: its event subscription, and any command still running sends nothing more. */
  stop() {
    this.#stopped = true;
    this.#unsubscribe?.();
  }

  async #run<Op extends BrowserAgentOperation>(op: Op, input: BrowserAgentInput[Op]) {
    if (op === "snapshot") {
      return this.#observe(input as BrowserAgentInput["snapshot"]);
    }
    const mark = this.#loads;
    if (op === "dialog") {
      const { action, promptText } = input as BrowserAgentInput["dialog"];
      const dialog =
        this.#dialog ??
        fail(
          "invalid_input",
          this.#closedDialog
            ? {
                closedDialog: this.#closedDialog,
                message: "No dialog is open: this one closed before the call.",
              }
            : { message: "No dialog is open." }
        );
      const params: Record<string, unknown> = { accept: action === "accept" };
      if (action === "accept" && dialog.type === "prompt" && promptText !== undefined) {
        params.promptText = promptText;
      }
      await this.#send("Page.handleJavaScriptDialog", params, { raceDialog: false });
      this.#dialog = undefined;
      return this.#receipt(mark, { handledDialog: dialog });
    }
    if (op === "actions") {
      const { steps, observe } = input as BrowserAgentInput["actions"];
      return this.#batch(mark, steps, observe !== false);
    }
    const { tabId: _tabId, observe, ...step } = input as BrowserAgentInput["click"];
    const deadline = this.#tab.clock.now() + BROWSER_AGENT_BATCH_MS;
    await this.#act({ op, ...step } as BrowserAgentStep, deadline);
    return this.#receipt(mark, {}, observe !== false);
  }

  async #batch(mark: number, steps: BrowserAgentStep[], observe = true) {
    const deadline = this.#tab.clock.now() + BROWSER_AGENT_BATCH_MS;
    let completed = 0;
    let failedStep: Record<string, unknown> | undefined;
    for (const [index, step] of steps.entries()) {
      try {
        // A step starts only within the batch's budget.
        if (this.#tab.clock.now() >= deadline) fail("batch_timeout");
        await this.#act(step, deadline);
        completed = index + 1;
      } catch (error) {
        if (
          !(error instanceof BrowserAgentError) ||
          !LOCAL_FAILURES.has(error.reason)
        ) {
          throw error;
        }
        failedStep = { ...error.details, index, op: step.op, error: error.reason };
        break;
      }
    }
    return this.#receipt(
      mark,
      {
        stepsCompleted: completed,
        ...(failedStep ? { failedStep } : {}),
      },
      observe
    );
  }

  async #act(step: BrowserAgentStep, deadline: number) {
    const loads = this.#loads;
    switch (step.op) {
      case "navigate":
        return this.#navigate(step.url, deadline);
      case "click": {
        const target = targetOf(step);
        if (!target) {
          if (step.x === undefined || step.y === undefined)
            return fail("invalid_input");
          this.#noDialog();
          await this.#pointAt({ x: step.x, y: step.y }, true);
          return this.#click(step.x, step.y);
        }
        this.#noDialog();
        this.#checkStaleRef(target);
        let resolvedRef: string | undefined;
        const missingUntil =
          this.#tab.clock.now() + Math.min(MISSING_RETRY_MS, this.#remaining(deadline));
        const point = await this.#waitUntil(this.#remaining(deadline), async () => {
          const lookup = resolvedRef ? { ref: resolvedRef } : target;
          const result = (await this.#evaluate(
            `__commaAgent.resolveClick(${JSON.stringify(lookup)}, ${JSON.stringify(this.#refOptions())}, true)`
          )) as Record<string, unknown>;
          if (!isRecord(result)) return fail("browser_operation_failed");
          if (typeof result.next === "number") this.#keepRefs(result.next);
          if (typeof result.ref === "string") resolvedRef = result.ref;
          if (result.error === "browser_operation_failed") return undefined;
          if (this.#shouldRetryMissing(lookup, result, missingUntil)) {
            await this.#sleepAbortable(MISSING_RETRY_POLL_MS);
            return undefined;
          }
          if (typeof result.error === "string") {
            return fail(
              result.error,
              result.candidates
                ? { candidates: result.candidates, count: result.count }
                : {}
            );
          }
          if (typeof result.x !== "number" || typeof result.y !== "number") {
            return fail("browser_operation_failed");
          }
          return { x: result.x, y: result.y };
        });
        const ref = resolvedRef ?? fail("browser_operation_failed");
        this.#noDialog();
        await this.#pointAt(point, true);
        await this.#click(point.x, point.y);
        // A window that is not on screen drops mouse input. The element then
        // gets the click from the page instead.
        if (!this.#dialog && this.#loads === loads) {
          // The click may have removed the element: it was not missed then.
          await this.#elementCall(ref, "clickIfMissed").catch((error: unknown) => {
            if (
              this.#abortedForTakeover ||
              !(error instanceof BrowserAgentError) ||
              error.reason === "user_took_control"
            ) {
              throw error;
            }
          });
        }
        return;
      }
      case "fill": {
        const target = targetOf(step) ?? fail("invalid_input");
        this.#noDialog();
        this.#checkStaleRef(target);
        const result = await this.#resolveAction(
          target,
          () =>
            `__commaAgent.resolveFill(${JSON.stringify(target)}, ${JSON.stringify(this.#refOptions())}, ${JSON.stringify(step.text)})`,
          deadline
        );
        const point = pointOf(result.point);
        if (point) await this.#pointAt(point, false);
        else if (typeof result.ref === "string")
          await this.#pointAt({ ref: result.ref }, false);
        if (step.text === "") await this.#press("Backspace");
        else await this.#send("Input.insertText", { text: step.text });
        return;
      }
      case "press": {
        const chord = parseChord(step.key, this.#tab.platform);
        const target = targetOf(step);
        if (target) {
          this.#noDialog();
          this.#checkStaleRef(target);
          const result = await this.#resolveAction(
            target,
            () =>
              `__commaAgent.resolveFocus(${JSON.stringify(target)}, ${JSON.stringify(this.#refOptions())})`,
            deadline
          );
          const point = pointOf(result.point);
          if (point) await this.#pointAt(point, false);
          else if (typeof result.ref === "string")
            await this.#pointAt({ ref: result.ref }, false);
        }
        this.#noDialog();
        return this.#pressChord(chord);
      }
      case "scroll": {
        const target = targetOf(step);
        if (target) {
          this.#noDialog();
          this.#checkStaleRef(target);
          const result = await this.#resolveAction(
            target,
            () =>
              `__commaAgent.resolveScrollTo(${JSON.stringify(target)}, ${JSON.stringify(this.#refOptions())})`,
            deadline
          );
          const point = pointOf(result.point);
          if (point) await this.#pointAt(point, false);
          else if (typeof result.ref === "string")
            await this.#pointAt({ ref: result.ref }, false);
          return;
        }
        if (step.y === undefined) return fail("invalid_input");
        this.#noDialog();
        await this.#evaluate(`__commaAgent.scrollBy(${step.x ?? 0}, ${step.y})`);
        return;
      }
      case "select": {
        const target = targetOf(step) ?? fail("invalid_input");
        this.#noDialog();
        this.#checkStaleRef(target);
        // A dialog opened by the change handler means the option was selected.
        try {
          const result = await this.#resolveAction(
            target,
            () =>
              `__commaAgent.resolveSelect(${JSON.stringify(target)}, ${JSON.stringify(this.#refOptions())}, ${JSON.stringify(step.value)})`,
            deadline
          );
          const point = pointOf(result.point);
          if (point) await this.#pointAt(point, true);
          else if (typeof result.ref === "string")
            await this.#pointAt({ ref: result.ref }, true);
        } catch (error) {
          if (!(error instanceof BrowserAgentError && error.reason === "dialog_open")) {
            throw error;
          }
        }
        return;
      }
      case "wait":
        return this.#wait(step, deadline);
    }
  }

  async #navigate(url: string, deadline: number) {
    let parsed: URL;
    try {
      parsed = new URL(url);
    } catch {
      return fail("invalid_url");
    }
    if (
      (parsed.protocol !== "http:" && parsed.protocol !== "https:") ||
      parsed.username ||
      parsed.password
    ) {
      return fail("invalid_url");
    }
    this.#noDialog();
    const document = this.#document;
    let settled = false;
    let loadError: string | undefined;
    void this.#tab.navigate(parsed.toString()).then((error) => {
      settled = true;
      loadError = error;
      this.#wakeStateWaiters();
    });
    // The new document is ready once it is parsed, or once the navigation
    // settled (a same-document or failed one makes no new document). A
    // dialog (beforeunload, or one the new document opens) holds the
    // navigation: the receipt reports it.
    await this.#waitUntil(
      Math.min(NAVIGATE_MS, this.#remaining(deadline)),
      async () => {
        if (this.#dialog || settled) return true;
        if (this.#document === document || this.#phase === "navigating")
          return undefined;
        if (this.#domReady) return true;
        return (await this.#evaluate("document.readyState !== 'loading'")) === true
          ? true
          : undefined;
      },
      { wakeOnState: true }
    );
    if (loadError !== undefined)
      fail("browser_operation_failed", { message: loadError });
    // Chromium commits its error page before the load reports the error.
    if (this.#unreachable !== undefined && this.#document !== document) {
      fail("browser_operation_failed", {
        message: `${this.#unreachable} could not be loaded.`,
      });
    }
  }

  async #wait(step: Extract<BrowserAgentStep, { op: "wait" }>, deadline: number) {
    const timeout = Math.min(step.timeoutMs ?? 5_000, this.#remaining(deadline));
    const condition =
      step.text !== undefined
        ? { text: step.text }
        : step.selector !== undefined
          ? { selector: step.selector }
          : undefined;
    if (!condition && step.urlContains === undefined) fail("invalid_input");
    const until = this.#tab.clock.now() + timeout;
    for (;;) {
      if (this.#abortedForTakeover) {
        return fail("user_took_control", {
          message: BROWSER_AGENT_USER_TOOK_CONTROL_MESSAGE,
        });
      }
      this.#noDialog();
      const urlHolds =
        step.urlContains === undefined || this.#tab.url().includes(step.urlContains);
      if (urlHolds && this.#phase !== "navigating") {
        if (!condition) return;
        const result = await this.#evaluate(
          `__commaAgent.check(${JSON.stringify(condition)})`
        );
        if (result === true) return;
        if (isRecord(result) && typeof result.error === "string") fail(result.error);
      }
      if (this.#abortedForTakeover) {
        return fail("user_took_control", {
          message: BROWSER_AGENT_USER_TOOK_CONTROL_MESSAGE,
        });
      }
      if (this.#tab.clock.now() >= until) fail("wait_timeout");
      await this.#sleepAbortable(POLL_MS);
    }
  }

  #checkStaleRef(target: Target) {
    if ("ref" in target && this.#tab.refs?.document !== this.#document) {
      fail("stale_element");
    }
  }

  #shouldRetryMissing(
    target: Target,
    result: Record<string, unknown>,
    retryUntil: number
  ) {
    if ("ref" in target || result.error !== "target_not_found") return false;
    if (typeof result.idleMs !== "number") return false;
    if (this.#tab.clock.now() >= retryUntil) return false;
    return result.readyState === "loading" || result.idleMs < DOM_IDLE_FAST_FAIL_MS;
  }

  async #resolveAction(
    target: Target,
    buildExpression: () => string,
    deadline: number
  ) {
    const retryUntil =
      this.#tab.clock.now() + Math.min(MISSING_RETRY_MS, this.#remaining(deadline));
    for (;;) {
      if (this.#abortedForTakeover) {
        return fail("user_took_control", {
          message: BROWSER_AGENT_USER_TOOK_CONTROL_MESSAGE,
        });
      }
      const result = await this.#evaluate(buildExpression());
      if (!isRecord(result)) return fail("browser_operation_failed");
      if (typeof result.next === "number") this.#keepRefs(result.next);
      if (this.#shouldRetryMissing(target, result, retryUntil)) {
        await this.#sleepAbortable(MISSING_RETRY_POLL_MS);
        continue;
      }
      if (typeof result.error === "string") {
        // The candidates carry refs the agent may use next.
        return fail(
          result.error,
          result.candidates
            ? { candidates: result.candidates, count: result.count }
            : {}
        );
      }
      return result;
    }
  }

  #refOptions() {
    const entry = this.#tab.refs;
    if (!entry) return { next: 1, reset: true };
    return { next: entry.next, reset: entry.document !== this.#document };
  }

  // An ended session writes nothing back: a newer one may own the refs.
  #keepRefs(next: number) {
    if (this.#document && !this.#stopped) {
      this.#tab.refs = { document: this.#document, next };
    }
  }

  // The receipt of an action: tab, URL, title and (when observe is true) a
  // viewport snapshot. A failed observation never fails the action that already happened.
  async #receipt(mark: number, extra: Record<string, unknown>, observe = true) {
    await this.#settle(mark);
    if (this.#abortedForTakeover) {
      fail("user_took_control", { message: BROWSER_AGENT_USER_TOOK_CONTROL_MESSAGE });
    }
    let value: Record<string, unknown>;
    if (this.#dialog) {
      value = { tabId: this.#tab.tabId, dialog: this.#dialog };
    } else if (this.#phase === "navigating") {
      // The old document answers no page command until the new one commits.
      value = { tabId: this.#tab.tabId, loading: true };
    } else if (!observe) {
      value = { tabId: this.#tab.tabId };
    } else {
      try {
        value = await this.#observe({
          tabId: this.#tab.tabId,
          maxChars: RECEIPT_CHARS,
          scope: "viewport",
        });
      } catch (error) {
        if (
          this.#abortedForTakeover ||
          !(error instanceof BrowserAgentError) ||
          error.reason === "user_took_control"
        ) {
          throw error;
        }
        value = { tabId: this.#tab.tabId, snapshotError: error.reason };
      }
    }
    if (this.#abortedForTakeover) {
      fail("user_took_control", { message: BROWSER_AGENT_USER_TOOK_CONTROL_MESSAGE });
    }
    return {
      url: this.#tab.url(),
      title: this.#tab.title(),
      ...value,
      ...extra,
    };
  }

  // An action that started a navigation waits for the new document before
  // observing it: until the load ends or the new document is parsed. A page
  // command would block while a JavaScript dialog is open.
  async #settle(mark: number) {
    try {
      await this.#waitUntil(
        SETTLE_MS,
        async () => {
          if (this.#dialog || this.#loads === mark || this.#phase === "idle")
            return true;
          if (this.#phase === "navigating") return undefined;
          if (this.#domReady) return true;
          return (await this.#evaluate("document.readyState !== 'loading'")) === true
            ? true
            : undefined;
        },
        { wakeOnState: true }
      );
    } catch (error) {
      if (
        this.#abortedForTakeover ||
        !(error instanceof BrowserAgentError) ||
        error.reason === "user_took_control"
      ) {
        throw error;
      }
    }
  }

  async #observe(input: BrowserAgentInput["snapshot"]) {
    this.#noDialog();
    const scope = input.scope ?? "viewport";
    const options: Record<string, unknown> = {
      ...this.#refOptions(),
      interactiveOnly: input.interactiveOnly === true,
      maxChars: input.maxChars ?? SNAPSHOT_CHARS,
      scope,
      ...(input.includeLocators === true ? { includeLocators: true } : {}),
    };
    if (scope === "subtree") {
      if (this.#tab.refs?.document !== this.#document) fail("stale_element");
      options.root = refName(input.ref ?? fail("invalid_input"));
    }
    const result = await this.#evaluate(
      `__commaAgent.snapshot(${JSON.stringify(options)})`
    );
    if (!isRecord(result)) return fail("browser_operation_failed");
    if (typeof result.error === "string") return fail(result.error);
    if (typeof result.next === "number") this.#keepRefs(result.next);
    const value: Record<string, unknown> = {
      tabId: this.#tab.tabId,
      url: result.url,
      title: result.title,
      scope,
      snapshot: result.text,
      truncated: result.truncated === true,
    };
    if (
      scope === "viewport" &&
      typeof result.pageHeight === "number" &&
      typeof result.viewportHeight === "number" &&
      result.pageHeight > result.viewportHeight
    ) {
      value.scroll = {
        y: result.scrollY,
        viewportHeight: result.viewportHeight,
        pageHeight: result.pageHeight,
      };
    }
    return value;
  }

  #wakeStateWaiters() {
    for (const wake of this.#stateWaiters) wake();
  }

  #event(method: string, params: Record<string, unknown>) {
    switch (method) {
      case "Page.javascriptDialogOpening":
        this.#dialog = {
          message: String(params.message ?? "").slice(0, 2_000),
          type: String(params.type ?? "alert"),
          ...(typeof params.defaultPrompt === "string" && params.type === "prompt"
            ? { defaultPrompt: params.defaultPrompt.slice(0, 2_000) }
            : {}),
        };
        for (const wake of this.#dialogWaiters) wake();
        this.#wakeStateWaiters();
        return;
      case "Page.javascriptDialogClosed":
        this.#closedDialog = this.#dialog ?? this.#closedDialog;
        this.#dialog = undefined;
        this.#tab.onDialogClosed?.();
        return;
      case "Page.frameStartedLoading":
        if (params.frameId === this.#mainFrame) {
          this.#loads += 1;
          this.#phase = "navigating";
          this.#domReady = false;
        }
        return;
      case "Page.frameNavigated": {
        const frame = params.frame;
        if (isRecord(frame) && frame.parentId === undefined) {
          this.#mainFrame = String(frame.id);
          this.#document = String(frame.loaderId);
          this.#unreachable =
            typeof frame.unreachableUrl === "string" ? frame.unreachableUrl : undefined;
          this.#domReady = false;
          this.#resetWorld();
          if (this.#phase === "navigating") this.#phase = "committed";
          this.#wakeStateWaiters();
        }
        return;
      }
      case "Page.domContentEventFired":
      case "Page.loadEventFired":
        this.#domReady = true;
        this.#wakeStateWaiters();
        return;
      case "Page.frameStoppedLoading":
        if (params.frameId === this.#mainFrame) {
          this.#phase = "idle";
          this.#domReady = true;
          this.#wakeStateWaiters();
        }
        return;
    }
  }

  async #readFrame() {
    const tree = (await this.#send("Page.getFrameTree")) as {
      frameTree?: { frame?: { id?: string; loaderId?: string } };
    };
    const frame = tree.frameTree?.frame;
    if (!frame?.id || !frame.loaderId) return fail("browser_operation_failed");
    this.#mainFrame = frame.id;
    this.#document = frame.loaderId;
  }

  #noDialog() {
    if (this.#dialog) fail("dialog_open", { dialog: this.#dialog });
  }

  #resetWorld() {
    this.#worldContextId = undefined;
    this.#worldEpoch += 1;
    this.#pageLoaded = false;
    this.#cursorLoaded = false;
  }

  // Evaluates an expression in the cached isolated world, injecting page.js
  // (and cursor.js when needed) once per document. A document that commits
  // between evaluations destroys the world or swaps the main frame: reset and
  // retry in the new one.
  async #evaluate(
    expression: string,
    {
      needCursor = false,
      needPage = true,
    }: { needCursor?: boolean; needPage?: boolean } = {}
  ): Promise<unknown> {
    for (let attempt = 1; ; attempt += 1) {
      try {
        return await this.#evaluateOnce(expression, { needCursor, needPage });
      } catch (error) {
        const message =
          error instanceof BrowserAgentError &&
          typeof error.details.message === "string"
            ? error.details.message
            : undefined;
        const lostFrame =
          message !== undefined && /No frame for given id/i.test(message);
        const staleContext =
          message !== undefined &&
          /cannot find context with specified id|unique context id not found|context missing helper/i.test(
            message
          );
        const lostCursorContext =
          !needPage &&
          message !== undefined &&
          /execution context was destroyed/i.test(message);
        const lostContext = lostFrame || staleContext || lostCursorContext;
        if (!lostContext || attempt === 3) throw error;
        this.#resetWorld();
        if (lostFrame) this.#mainFrame = undefined;
      }
    }
  }

  async #evaluateOnce(
    expression: string,
    {
      needCursor = false,
      needPage = true,
    }: { needCursor?: boolean; needPage?: boolean } = {}
  ) {
    if (!this.#mainFrame) await this.#readFrame();
    if (this.#worldContextId === undefined) {
      const world = (await this.#send("Page.createIsolatedWorld", {
        frameId: this.#mainFrame,
        worldName: WORLD_NAME,
      })) as { executionContextId?: number };
      this.#worldContextId = world.executionContextId;
      this.#pageLoaded = false;
      this.#cursorLoaded = false;
    }
    const loadPage = needPage && !this.#pageLoaded;
    const loadCursor = needCursor && !this.#cursorLoaded;
    const chunks: string[] = [];
    if (loadPage) chunks.push(pageScript);
    if (loadCursor) chunks.push(cursorScript);
    chunks.push(expression);
    const result = (await this.#send("Runtime.evaluate", {
      awaitPromise: true,
      contextId: this.#worldContextId,
      expression: chunks.join("\n"),
      returnByValue: true,
    })) as {
      exceptionDetails?: {
        exception?: { description?: string };
        text?: string;
      };
      result?: { value?: unknown };
    };
    if (result.exceptionDetails) {
      const detail = `${result.exceptionDetails.text ?? ""} ${result.exceptionDetails.exception?.description ?? ""}`;
      if (/__commaAgent|ReferenceError/i.test(detail)) {
        this.#resetWorld();
        return fail("browser_operation_failed", { message: "context missing helper" });
      }
      return fail("browser_operation_failed");
    }
    if (loadPage) this.#pageLoaded = true;
    if (loadCursor) this.#cursorLoaded = true;
    return result.result?.value;
  }

  // Calls a page helper on the element a ref names.
  async #elementCall(ref: string, method: string, args: unknown[] = []) {
    const call = `__commaAgent.${method}(el${args.map((arg) => `, ${JSON.stringify(arg)}`).join("")})`;
    const result = await this.#evaluate(
      `(async () => { const el = __commaAgent.element(${JSON.stringify(ref)}); if (!el) return { stale: true }; return { value: await ${call} }; })()`
    );
    if (!isRecord(result) || result.stale) return fail("stale_element");
    return result.value;
  }

  // Shows the person watching the tab where the agent acts: the cursor glides
  // to the point or element without blocking execution. It never fails the action.
  async #pointAt(target: BrowserAgentPoint | { ref: string }, press: boolean) {
    const options = JSON.stringify({ animate: this.#tab.visible(), press });
    const at = JSON.stringify(this.#tab.cursor ?? null);
    const byRef = "ref" in target;
    const move = byRef
      ? `(() => { const el = __commaAgent.element(${JSON.stringify(target.ref)}); return el ? __commaAgentCursor.moveToElement(el, ${options}, ${at}) : false; })()`
      : `__commaAgentCursor.moveTo(${target.x}, ${target.y}, ${options}, ${at})`;
    await this.#cursorCall(move, { needPage: byRef });
  }

  async #presentIfNeeded(mode: BrowserAgentPresenceMode) {
    if (this.#dialog) return;
    const now = this.#tab.clock.now();
    if (
      this.#presenceActive &&
      this.#presentWorldEpoch === this.#worldEpoch &&
      now - this.#lastPresentAt < PRESENCE_REFRESH_MS
    ) {
      return;
    }
    await this.#present(BROWSER_AGENT_PRESENCE_IDLE_MS, mode);
  }

  async #present(
    holdMs = BROWSER_AGENT_PRESENCE_IDLE_MS,
    mode: BrowserAgentPresenceMode = "steady"
  ) {
    if (this.#dialog) return;
    this.#presenceActive = true;
    await this.#ensureCursorBootScript();
    await this.#cursorCall(
      `__commaAgentCursor.activate(${holdMs}, ${JSON.stringify(this.#tab.cursor ?? null)}, ${JSON.stringify({ mode })})`,
      { needPage: false }
    );
    if (this.#presenceScriptId === undefined) {
      await this.#syncPresenceScript("steady", holdMs);
    }
    this.#presentWorldEpoch = this.#worldEpoch;
    this.#lastPresentAt = this.#tab.clock.now();
  }

  // Runs a cursor.js call and keeps where it left the cursor in memory without
  // churning addScriptToEvaluateOnNewDocument on every pointer move.
  async #cursorCall(call: string, { needPage = false }: { needPage?: boolean } = {}) {
    try {
      const point = await this.#evaluate(call, { needCursor: true, needPage });
      if (
        !this.#stopped &&
        isRecord(point) &&
        typeof point.x === "number" &&
        typeof point.y === "number"
      ) {
        this.#tab.cursor = { x: point.x, y: point.y };
      }
    } catch (error) {
      if (
        this.#abortedForTakeover ||
        !(error instanceof BrowserAgentError) ||
        error.reason === "user_took_control"
      ) {
        throw error;
      }
    }
  }

  async #ensureCursorBootScript() {
    if (this.#stopped || this.#cursorBootScriptId !== undefined) return;
    try {
      const added = (await this.#send(
        "Page.addScriptToEvaluateOnNewDocument",
        {
          source: `if (window === window.top) {\n${cursorScript}\n}`,
          worldName: WORLD_NAME,
        },
        { raceDialog: false }
      )) as { identifier?: unknown };
      if (typeof added?.identifier === "string") {
        this.#cursorBootScriptId = added.identifier;
      }
    } catch (error) {
      if (!(error instanceof BrowserAgentError)) throw error;
    }
  }

  async #syncPresenceScript(mode: BrowserAgentPresenceMode, holdMs: number) {
    if (this.#stopped) return;
    const atJson = JSON.stringify(this.#tab.cursor ?? null);
    const optionsJson = JSON.stringify({ mode });
    const key = `${holdMs}:${atJson}:${mode}`;
    if (this.#presenceScriptKey === key && this.#presenceScriptId !== undefined) {
      return;
    }
    try {
      const added = (await this.#send(
        "Page.addScriptToEvaluateOnNewDocument",
        {
          source: `if (window === window.top && globalThis.__commaAgentCursor) { globalThis.__commaAgentCursor.activate(${holdMs}, ${atJson}, ${optionsJson}); }`,
          worldName: WORLD_NAME,
        },
        { raceDialog: false }
      )) as { identifier?: unknown };
      const nextId =
        typeof added?.identifier === "string" ? added.identifier : undefined;
      const prevId = this.#presenceScriptId;
      this.#presenceScriptId = nextId;
      this.#presenceScriptKey = nextId ? key : undefined;
      if (prevId) {
        await this.#send(
          "Page.removeScriptToEvaluateOnNewDocument",
          { identifier: prevId },
          { raceDialog: false }
        ).catch(() => undefined);
      }
    } catch (error) {
      if (!(error instanceof BrowserAgentError)) throw error;
    }
  }

  async #removePresenceScripts() {
    const ids = [this.#presenceScriptId, this.#cursorBootScriptId].filter(
      (id): id is string => id !== undefined
    );
    this.#presenceScriptId = undefined;
    this.#presenceScriptKey = undefined;
    this.#cursorBootScriptId = undefined;
    for (const identifier of ids) {
      await this.#send(
        "Page.removeScriptToEvaluateOnNewDocument",
        { identifier },
        { raceDialog: false }
      ).catch(() => undefined);
    }
  }

  async #click(x: number, y: number) {
    // Chromium drops a press that no move brought the pointer to. A dialog
    // the press opened holds the page: the release cannot reach it.
    for (const type of ["mouseMoved", "mousePressed", "mouseReleased"]) {
      if (this.#dialog) return;
      await this.#send("Input.dispatchMouseEvent", {
        button: "left",
        clickCount: 1,
        type,
        x,
        y,
      });
    }
  }

  async #press(key: string) {
    return this.#pressChord(parseChord(key, this.#tab.platform));
  }

  async #pressChord(chord: Chord) {
    const { key, mask, modifiers } = chord;
    // A dialog that a key opened holds the page: the remaining key events
    // cannot reach it, and the key counts as pressed.
    for (const modifier of modifiers) {
      await this.#keyEvent("rawKeyDown", modifier, mask);
    }
    const printable = key.key.length === 1 && (mask & 7) === 0;
    const value = key.key === "Enter" ? "\r" : key.key;
    await this.#keyEvent(
      "keyDown",
      key,
      mask,
      printable || key.key === "Enter" ? value : undefined
    );
    await this.#keyEvent("keyUp", key, mask);
    for (const modifier of modifiers.toReversed()) {
      await this.#keyEvent("keyUp", modifier, 0);
    }
  }

  async #keyEvent(type: string, key: Key, modifiers: number, text?: string) {
    if (this.#dialog) return;
    await this.#send("Input.dispatchKeyEvent", {
      code: key.code,
      key: key.key,
      modifiers,
      type,
      windowsVirtualKeyCode: key.keyCode,
      ...(text === undefined ? {} : { text }),
    });
  }

  // A dialog holds the page: a command fails with dialog_open, except input
  // that opened the dialog, which reached the page. Only Page.enable and
  // Page.handleJavaScriptDialog are answered while a dialog is open.
  async #send(
    method: string,
    params: Record<string, unknown> = {},
    { raceDialog = true }: { raceDialog?: boolean } = {}
  ) {
    if (this.#abortedForTakeover) {
      return fail("user_took_control", {
        message: BROWSER_AGENT_USER_TOOK_CONTROL_MESSAGE,
      });
    }
    if (this.#stopped) {
      return fail("browser_operation_failed", { message: "The session ended." });
    }
    if (this.#tab.clock.now() >= this.#commandDeadline) {
      return fail("browser_operation_failed", {
        message: "The command ran out of time.",
      });
    }
    // The page answers nothing while a dialog is open.
    if (raceDialog && this.#dialog)
      return fail("dialog_open", { dialog: this.#dialog });
    // A tab in a window that is not on screen takes input only while it
    // counts as focused. The emulation ends when the debugger detaches.
    if (method.startsWith("Input.") && !this.#focusEmulated) {
      await this.#send("Emulation.setFocusEmulationEnabled", { enabled: true });
      this.#focusEmulated = true;
    }
    let wake: (() => void) | undefined;
    const dialogOpened = new Promise<typeof DIALOG_OPENED>((resolve) => {
      wake = () => resolve(DIALOG_OPENED);
      if (raceDialog) this.#dialogWaiters.add(wake);
    });
    let wakeAbort: (() => void) | undefined;
    const aborted = new Promise<typeof USER_TOOK_CONTROL>((resolve) => {
      wakeAbort = () => resolve(USER_TOOK_CONTROL);
      this.#abortWaiters.add(wakeAbort);
    });
    const syntheticInput = method.startsWith("Input.");
    if (syntheticInput) this.#tab.onInputDispatch?.(true);
    const command = this.#tab.cdp.send(method, params);
    try {
      const result = await Promise.race([command, dialogOpened, aborted]);
      if (result === USER_TOOK_CONTROL) {
        command.catch(() => undefined);
        return fail("user_took_control", {
          message: BROWSER_AGENT_USER_TOOK_CONTROL_MESSAGE,
        });
      }
      if (result !== DIALOG_OPENED) return result;
      command.catch(() => undefined);
      if (syntheticInput) return {};
      return fail("dialog_open", { dialog: this.#dialog });
    } catch (error) {
      if (error instanceof BrowserAgentError) throw error;
      if (this.#abortedForTakeover) {
        return fail("user_took_control", {
          message: BROWSER_AGENT_USER_TOOK_CONTROL_MESSAGE,
        });
      }
      return fail("browser_operation_failed", {
        message: error instanceof Error ? error.message : String(error),
      });
    } finally {
      if (syntheticInput) this.#tab.onInputDispatch?.(false);
      if (wake) this.#dialogWaiters.delete(wake);
      if (wakeAbort) this.#abortWaiters.delete(wakeAbort);
    }
  }

  #remaining(deadline: number) {
    return Math.max(1, deadline - this.#tab.clock.now());
  }

  // Polls until `check` returns a value or the timeout passes.
  // When `wakeOnState` is true, navigation/load/dialog CDP events wake the wait immediately.
  async #waitUntil<T>(
    timeout: number,
    check: () => Promise<T | undefined>,
    { wakeOnState = false }: { wakeOnState?: boolean } = {}
  ): Promise<T> {
    const until = this.#tab.clock.now() + timeout;
    for (;;) {
      if (this.#abortedForTakeover) {
        return fail("user_took_control", {
          message: BROWSER_AGENT_USER_TOOK_CONTROL_MESSAGE,
        });
      }
      const value = await check();
      if (value !== undefined) return value;
      if (this.#abortedForTakeover) {
        return fail("user_took_control", {
          message: BROWSER_AGENT_USER_TOOK_CONTROL_MESSAGE,
        });
      }
      const remaining = until - this.#tab.clock.now();
      if (remaining <= 0) return fail("browser_operation_failed");
      await this.#sleepAbortable(Math.min(POLL_MS, remaining), wakeOnState);
    }
  }

  async #sleepAbortable(ms: number, wakeOnState = false) {
    if (this.#abortedForTakeover) return;
    let wakeAbort: (() => void) | undefined;
    const aborted = new Promise<void>((resolve) => {
      wakeAbort = () => resolve();
      this.#abortWaiters.add(wakeAbort);
    });
    let wakeState: (() => void) | undefined;
    const racers: Array<Promise<void>> = [clockSleep(this.#tab.clock, ms), aborted];
    if (wakeOnState) {
      racers.push(
        new Promise<void>((resolve) => {
          wakeState = () => resolve();
          this.#stateWaiters.add(wakeState);
        })
      );
    }
    try {
      await Promise.race(racers);
    } finally {
      if (wakeAbort) this.#abortWaiters.delete(wakeAbort);
      if (wakeState) this.#stateWaiters.delete(wakeState);
    }
  }
}

const DIALOG_OPENED = Symbol("dialog opened");
const USER_TOOK_CONTROL = Symbol("user took control");

function pointOf(value: unknown): BrowserAgentPoint | undefined {
  if (isRecord(value) && typeof value.x === "number" && typeof value.y === "number") {
    return { x: value.x, y: value.y };
  }
  return undefined;
}

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null;
}

// Targets: `ref` or `target` ("e12", "@12", "text=Save", "role=button[name=\"Save\"]",
// "css=.item", "loc=role:button:Save", "loc=css:#id", "loc=href:/path", or a CSS selector).
function targetOf(step: { ref?: string | undefined; target?: string | undefined }) {
  if (step.ref !== undefined) return { ref: refName(step.ref) };
  if (step.target !== undefined) return parseTarget(step.target);
  return undefined;
}

function refName(ref: string) {
  const name = ref.trim().replace(/^@/, "").replace(/^\[/, "").replace(/\]$/, "");
  if (/^\d{1,9}$/.test(name)) return `e${name}`;
  return /^e\d{1,9}$/.test(name) ? name : fail("stale_element");
}

function parseRoleExpr(spec: string): Target {
  const bracket = /^([\w-]+)(?:\[name=(?:"([^"]*)"|'([^']*)'|([^\]]*))\])?$/.exec(spec);
  if (bracket) {
    const name = bracket[2] ?? bracket[3] ?? bracket[4]?.trim();
    return name === undefined ? { role: bracket[1]! } : { name, role: bracket[1]! };
  }
  const colon = /^([\w-]+):(.+)$/.exec(spec);
  if (colon) {
    const rawName = colon[2]!.trim();
    const quoted = /^"(.*)"$|^'(.*)'$/s.exec(rawName);
    const name = quoted ? (quoted[1] ?? quoted[2] ?? "") : rawName;
    return { role: colon[1]!, name };
  }
  return fail("invalid_input");
}

export function parseTarget(raw: string): Target {
  const target = raw.trim();
  if (!target) return fail("invalid_input");
  if (/^@\d{1,9}$/.test(target) || /^@?\[?e\d{1,9}\]?$/.test(target)) {
    return { ref: refName(target) };
  }
  if (target.startsWith("loc=")) {
    const spec = target.slice("loc=".length).trim();
    if (spec.startsWith("role:"))
      return parseRoleExpr(spec.slice("role:".length).trim());
    if (spec.startsWith("css:")) return { selector: spec.slice("css:".length) };
    if (spec.startsWith("href:")) return { href: spec.slice("href:".length).trim() };
    if (spec.startsWith("text:")) {
      const value = spec.slice("text:".length).trim();
      const quoted = /^"(.*)"$|^'(.*)'$/s.exec(value);
      return quoted
        ? { exact: true, text: quoted[1] ?? quoted[2] ?? "" }
        : { exact: false, text: value };
    }
    return fail("invalid_input");
  }
  if (target.startsWith("text=")) {
    const value = target.slice("text=".length).trim();
    const quoted = /^"(.*)"$|^'(.*)'$/s.exec(value);
    return quoted
      ? { exact: true, text: quoted[1] ?? quoted[2] ?? "" }
      : { exact: false, text: value };
  }
  if (target.startsWith("role=")) {
    return parseRoleExpr(target.slice("role=".length));
  }
  if (target.startsWith("css=")) return { selector: target.slice("css=".length) };
  return { selector: target };
}

interface Key {
  code: string;
  key: string;
  keyCode: number;
}

interface Chord {
  key: Key;
  mask: number;
  modifiers: Key[];
}

const NAMED_KEYS: Record<string, [code: string, keyCode: number]> = {
  Enter: ["Enter", 13],
  Tab: ["Tab", 9],
  Backspace: ["Backspace", 8],
  Delete: ["Delete", 46],
  Escape: ["Escape", 27],
  ArrowLeft: ["ArrowLeft", 37],
  ArrowUp: ["ArrowUp", 38],
  ArrowRight: ["ArrowRight", 39],
  ArrowDown: ["ArrowDown", 40],
  Home: ["Home", 36],
  End: ["End", 35],
  PageUp: ["PageUp", 33],
  PageDown: ["PageDown", 34],
  Shift: ["ShiftLeft", 16],
  Control: ["ControlLeft", 17],
  Alt: ["AltLeft", 18],
  Meta: ["MetaLeft", 91],
};
const MODIFIER_BITS: Record<string, number> = { Alt: 1, Control: 2, Meta: 4, Shift: 8 };

/** A key or chord such as "Enter", "a", "Shift+Tab" or "ControlOrMeta+a". */
export function parseChord(chord: string, platform: NodeJS.Platform): Chord {
  const parts = chord === "+" ? ["+"] : chord.split("+");
  const name = parts.pop()!;
  const modifierNames = parts.map((part) =>
    part === "ControlOrMeta" ? (platform === "darwin" ? "Meta" : "Control") : part
  );
  let mask = 0;
  for (const modifier of modifierNames) {
    mask |= MODIFIER_BITS[modifier] ?? fail("invalid_input");
  }
  const key = keyOf(name);
  if (mask & 8 && key.key.length === 1) key.key = key.key.toUpperCase();
  return { key, mask, modifiers: modifierNames.map(keyOf) };
}

function keyOf(name: string): Key {
  if (name === "Space") return { code: "Space", key: " ", keyCode: 32 };
  const named = NAMED_KEYS[name];
  if (named) return { code: named[0], key: name, keyCode: named[1] };
  if (/^[a-zA-Z]$/.test(name)) {
    return {
      code: `Key${name.toUpperCase()}`,
      key: name,
      keyCode: name.toUpperCase().charCodeAt(0),
    };
  }
  if (/^Key[A-Z]$/.test(name)) {
    return {
      code: name,
      key: name.slice(3).toLowerCase(),
      keyCode: name.charCodeAt(3),
    };
  }
  if (/^[0-9]$/.test(name))
    return { code: `Digit${name}`, key: name, keyCode: name.charCodeAt(0) };
  const fn = /^F([1-9]|1[0-2])$/.exec(name);
  if (fn) return { code: name, key: name, keyCode: 111 + Number(fn[1]) };
  if ([...name].length === 1) return { code: "", key: name, keyCode: 0 };
  return fail("invalid_input");
}
