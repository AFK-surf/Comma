import { baseLocale, messages } from "@comma/i18n";
import type {
  QuickCuaAction,
  QuickCuaCommand,
  QuickCuaConfirm,
  QuickCuaStep,
} from "../quick-chat-host/messages";
import type { QuickChatCua } from "./quick-chat";
import { readMainLocale, type MainLocaleSource } from "./main-locale";
import type { SkydiveHost, SkydiveSnapshot } from "./skydive-host";

// Quick Control Computer driven by Skydive: the overlay listens, SkydiveHost hears the person and works this
// computer from their ChatGPT account, and its snapshots become the overlay's status (`cuaStatus`): the steps it
// takes, the microphone's level and an action waiting for Continue or Cancel. No Comma call, dictation or Router
// takes part. `QuickCuaRouter` gives Quick Chat the engine the person chose (`quickControlComputerEngine`).

type Host = Partial<Pick<SkydiveHost, "control" | "onTextStatus">> &
  Pick<
    SkydiveHost,
    "available" | "start" | "stop" | "confirmReply" | "onSnapshot" | "authState"
  >;

export interface SkydiveClientOptions {
  host: Host;
  platform?: "macos" | "windows" | "other";
  onAction?(id: QuickCuaAction["id"]): void;
  /** To the overlay: on macOS QuickChatHost, on Windows Skydive's own overlay window. */
  tell(command: QuickCuaCommand): void;
  /** Settings › Debug's Dry Run (`quickControlComputerDryRun`), read at each listening. */
  dryRun(): boolean;
  workspace(): string | undefined;
  locale?: MainLocaleSource;
}

const SHOWN_STEPS = 3;
const lifecycle = new Set([
  "Paused",
  "Listening",
  "Connecting",
  "Connected",
  "Working",
  "Speaking…",
  "Speaking...",
  "Done",
  "Idle timeout",
]);

export class SkydiveClient implements QuickChatCua {
  readonly skydive = true;
  /** Skydive takes the microphone itself: Quick Chat asks no dictation ticket for it. */
  readonly liveAudio = true;
  #epoch: number | undefined;
  #actions: QuickCuaAction[] | undefined;
  #steps: QuickCuaStep[] = [];
  #gen = -1;
  #stoppedGen = -1;
  #rev = -1;
  #activity = "";
  #speech = "";
  #phase: SkydiveSnapshot["phase"] = "idle";
  #level = 0;
  #controls = { paused: false, micOn: false, annotationsCount: 0 };
  #confirm: QuickCuaConfirm | null = null;
  #draftNonce = 0;
  #draftSession = 0;
  #drafts: string[] = [];
  #unsubscribeText: (() => void) | undefined;
  #unsubscribe: (() => void) | undefined;

  constructor(private readonly opts: SkydiveClientOptions) {}

  workspace() {
    return this.opts.workspace();
  }

  #words() {
    return { locale: readMainLocale(this.opts.locale ?? baseLocale) };
  }

  listen(epoch: number) {
    this.#epoch = epoch;
    this.#reset();
    this.#unsubscribe ??= this.opts.host.onSnapshot((snapshot) =>
      this.#receive(snapshot)
    );
    this.#unsubscribeText ??= this.opts.host.onTextStatus?.((event) => {
      if (
        this.#epoch === undefined ||
        event.sessionGen <= this.#stoppedGen ||
        (this.#gen >= 0 && event.sessionGen !== this.#gen)
      )
        return;
      if (event.status !== "failed" && event.status !== "unconfirmed") return;
      this.#steps = this.#withStep(
        event.error || "Failed to send follow-up.",
        "failed"
      );
      if (event.text) {
        this.#steps[this.#steps.length - 1]!.copyText = event.text;
        this.#drafts = [...this.#drafts, event.text].slice(-32);
      }
      this.#status(event.text);
    });
    void this.#start("");
  }

  async #start(prompt: string) {
    const epoch = this.#epoch;
    const auth = await this.opts.host.authState();
    if (epoch === undefined || this.#epoch !== epoch) return;
    this.#actions = undefined;
    if (auth.status === "unavailable")
      return this.#finish(
        messages.quick_control_computer_skydive_unavailable({}, this.#words())
      );
    if (auth.status !== "signed_in") {
      const mac = this.opts.platform === "macos";
      const words = this.#words();
      this.#actions = [
        {
          id: "open_debug_settings",
          label: messages.quick_control_computer_open_debug_settings({}, words),
          primary: true,
        },
      ];
      if (mac)
        this.#actions.push({
          id: "switch_live_control",
          label: messages.quick_control_computer_switch_live_control({}, words),
        });
      return this.#finish(
        mac
          ? messages.quick_control_computer_skydive_signed_out_macos({}, words)
          : messages.quick_control_computer_skydive_signed_out({}, words)
      );
    }
    const started = await this.opts.host.start({ dryRun: this.opts.dryRun(), prompt });
    if (this.#epoch !== epoch) return;
    if (!started)
      return this.#finish(
        messages.quick_control_computer_skydive_unavailable({}, this.#words())
      );
    this.#phase = "connecting";
    this.#status();
  }

  /** Words typed or said to the helper's own transcription go to Skydive as the run's prompt. */
  submit(requestId: string, text: string) {
    this.opts.tell({ type: "result", requestId, ok: true });
    void this.#start(text);
  }

  confirmReply(commandId: string, proceed: boolean) {
    if (!this.#confirm || this.#confirm.id !== commandId) return;
    this.opts.host.confirmReply(commandId, proceed ? "continued" : "cancelled");
    this.#confirm = null;
    this.#status();
  }

  action(id: QuickCuaAction["id"]) {
    if (!this.#actions?.some((action) => action.id === id)) return;
    this.#end();
    this.opts.onAction?.(id);
  }

  cancel() {
    if (this.#gen > this.#stoppedGen) this.#stoppedGen = this.#gen;
    this.opts.host.stop();
    this.#reset();
    this.#append(messages.quick_control_computer_stopped({}, this.#words()), "stopped");
    this.#epoch = undefined;
  }

  async stop() {
    this.#end();
  }

  openTask() {
    return undefined;
  }

  dismiss() {
    this.#end();
  }

  sessionEnded() {
    this.#end();
  }

  shutDown() {
    this.#end();
    this.#stoppedGen = -1;
    this.#unsubscribeText?.();
    this.#unsubscribeText = undefined;
    this.#unsubscribe?.();
    this.#unsubscribe = undefined;
  }

  #end() {
    if (this.#gen > this.#stoppedGen) this.#stoppedGen = this.#gen;
    const listening = this.#epoch !== undefined;
    this.#epoch = undefined;
    if (listening) this.opts.host.stop();
    this.#reset();
  }

  control(action: string, value: string) {
    if (this.#epoch !== undefined) this.opts.host.control?.(action, value);
  }

  get active() {
    return this.#epoch !== undefined;
  }

  #reset(keepDrafts = false) {
    if (!keepDrafts) {
      this.#draftSession++;
      this.#draftNonce = 0;
      this.#drafts = [];
    }
    this.#controls = { paused: false, micOn: false, annotationsCount: 0 };
    this.#actions = undefined;
    this.#steps = [];
    this.#activity = "";
    this.#speech = "";
    this.#phase = "idle";
    this.#level = 0;
    this.#confirm = null;
    this.#gen = -1;
    this.#rev = -1;
  }

  #receive(s: SkydiveSnapshot) {
    if (this.#epoch === undefined) return;
    if (s.sessionGen <= this.#stoppedGen) return;
    // A later run's snapshots supersede; an earlier run's or an older revision's never show.
    if (s.sessionGen < this.#gen || (s.sessionGen === this.#gen && s.rev <= this.#rev))
      return;
    this.#actions = undefined;
    if (s.sessionGen === this.#gen && this.#phase !== "idle" && s.phase === "idle") {
      this.#stoppedGen = this.#gen;
      this.#epoch = undefined;
      this.#reset();
      this.opts.tell({ type: "cuaClose" });
      return;
    }
    if (s.sessionGen > this.#gen && this.#gen >= 0) this.#reset(true);
    this.#controls = {
      paused: s.paused === true,
      micOn: s.micOn,
      annotationsCount: s.annotationsCount ?? 0,
    };
    this.#speech = s.agentMessage;
    this.#gen = s.sessionGen;
    this.#rev = s.rev;
    this.#level = s.micOn ? s.micRms : 0;
    this.#confirm =
      s.phase === "confirming" && s.confirmId
        ? {
            id: s.confirmId,
            action: s.confirmAction,
            remainingMs: s.confirmRemainingMs,
            totalMs: Math.max(s.confirmTotalMs, s.confirmRemainingMs),
          }
        : null;
    const ended =
      this.#phase !== s.phase && (s.phase === "done" || s.phase === "error");
    this.#phase = s.phase;
    if (
      s.activity &&
      s.activity !== this.#activity &&
      s.activity !== s.agentMessage &&
      !lifecycle.has(s.activity) &&
      s.phase !== "error"
    ) {
      const state =
        s.activity === "Paused (user took over)"
          ? "stopped"
          : s.phase === "done"
            ? "done"
            : "working";
      this.#steps = this.#withStep(s.activity, state);
    }
    this.#activity = s.activity;
    if (ended && s.phase === "done") {
      this.#steps = this.#steps.map((step) =>
        step.state === "working" ? { ...step, state: "done" } : step
      );
    }
    if (ended && s.phase === "error")
      return this.#append(
        s.lastError || messages.quick_control_computer_failed({}, this.#words()),
        "failed"
      );
    this.#status();
  }

  #withStep(text: string, state: QuickCuaStep["state"]): QuickCuaStep[] {
    const past = this.#steps
      .slice(-(SHOWN_STEPS - 1))
      .map((step) =>
        step.state === "working" ? { ...step, state: "past" as const } : step
      );
    return [...past, { text, state }];
  }

  #append(text: string, state: QuickCuaStep["state"]) {
    this.#steps = this.#withStep(text, state);
    this.#status();
  }

  #finish(text: string) {
    this.#phase = "error";
    this.#append(text, "failed");
  }

  #status(draft?: string) {
    const epoch = this.#epoch;
    if (epoch === undefined) return;
    const running =
      this.#phase === "connecting" ||
      this.#phase === "working" ||
      this.#phase === "confirming"
        ? 1
        : 0;
    this.opts.tell({
      type: "cuaStatus",
      epoch,
      running,
      steps: this.#steps,
      ...(this.#actions?.length ? { actions: this.#actions } : {}),
      draftSession: this.#draftSession,
      ...(draft ? { draft, draftNonce: ++this.#draftNonce, drafts: this.#drafts } : {}),
      speech: this.#speech,
      statusLabel:
        this.#phase === "done"
          ? messages.quick_control_computer_done({}, this.#words())
          : this.#phase === "error"
            ? messages.quick_control_computer_failed({}, this.#words())
            : "",
      level: Math.round(this.#level * 1000) / 1000,
      controls: this.#controls,
      confirm: this.#confirm,
    });
  }
}

/**
 * Quick Chat's Quick CUA, as the person chose it (`quickControlComputerEngine`): read when a listening begins, and kept
 * for that listening, so changing the setting meanwhile never splits one run across two engines.
 */
export class QuickCuaRouter implements QuickChatCua {
  #active: QuickChatCua | undefined;

  constructor(
    private readonly engines: {
      liveControl: QuickChatCua | undefined;
      skydive: QuickChatCua | undefined;
      engine(): "live_control" | "skydive";
    }
  ) {}

  #chosen(): QuickChatCua | undefined {
    const { liveControl, skydive, engine } = this.engines;
    return engine() === "skydive" ? (skydive ?? liveControl) : (liveControl ?? skydive);
  }

  #current() {
    return this.#active ?? this.#chosen();
  }

  get liveAudio(): boolean {
    return this.#chosen()?.liveAudio === true;
  }

  get skydive(): boolean {
    return this.#chosen()?.skydive === true;
  }

  preemptVoiceCall(workspace?: string) {
    this.#chosen()?.preemptVoiceCall?.(workspace);
  }

  listen(epoch: number, workspace: string | undefined) {
    const next = this.#chosen();
    // A dismissed overlay can still have a running LiveControl command.
    const other =
      next === this.engines.skydive ? this.engines.liveControl : this.engines.skydive;
    if (other && other !== next) void other.stop();
    this.#active = next;
    next?.listen(epoch, workspace);
  }

  audio(event: Record<string, unknown>, workspace: string | undefined) {
    this.#current()?.audio?.(event, workspace);
  }

  warm(workspace: string | undefined, draft?: string) {
    this.#current()?.warm?.(workspace, draft);
  }

  action(id: QuickCuaAction["id"]) {
    this.#active?.action?.(id);
  }

  cancel(workspace: string) {
    this.#current()?.cancel?.(workspace);
  }

  confirmReply(commandId: string, proceed: boolean) {
    this.#current()?.confirmReply?.(commandId, proceed);
  }

  control(action: string, value: string) {
    if (this.#active && this.#active === this.engines.skydive)
      this.#active.control?.(action, value);
  }

  workspace() {
    return this.#current()?.workspace();
  }

  workspaceChanged() {
    this.engines.liveControl?.workspaceChanged?.();
    this.engines.skydive?.workspaceChanged?.();
  }

  submit(
    requestId: string,
    text: string,
    workspace: string | undefined,
    activeApp?: string
  ) {
    const target = this.#current();
    return activeApp
      ? target?.submit(requestId, text, workspace, activeApp)
      : target?.submit(requestId, text, workspace);
  }

  async stop(workspace?: string) {
    await this.#current()?.stop(workspace);
  }

  openTask(taskId: string) {
    return this.#current()?.openTask(taskId);
  }

  dismiss() {
    const target = this.#current();
    this.#active = undefined;
    target?.dismiss();
  }

  sessionEnded() {
    this.#active = undefined;
    this.engines.liveControl?.sessionEnded();
    this.engines.skydive?.sessionEnded();
  }

  shutDown() {
    this.#active = undefined;
    this.engines.liveControl?.shutDown();
    this.engines.skydive?.shutDown();
  }
}
