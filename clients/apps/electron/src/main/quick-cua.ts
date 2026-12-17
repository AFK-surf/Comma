// Quick CUA, named Quick Control Computer to people: what the helper's Quick Control Computer overlay asks, carried to
// the Router through the desktop's call (@comma/core voice-call.ts). The Router works each request as a Task.
//
// Requests: what is said up to each pause is a request, kept until it ends (done, failed or stopped), whether the
// overlay shows or not. Requests go one after another, in the order said, on the call of the workspace in focus: the
// call already up there, or one Quick CUA dials, text only, in `cua` mode on this computer's device. A call of another
// workspace is never used: Quick CUA's own is hung up first when nothing of it runs, and the person's own makes the
// request fail. The workspace is the one the listening began in, the session the one of the request: a request still
// waiting when either changed never goes. A request is bound to
// its call's number (`generation`), and taken by the delegation Salix names it on (`client_request_id`, the request's
// id); it fails when not taken in `TAKE_TIMEOUT_MS` (withdrawn if it still waits) or when its call ends first.
//
// A request that only opens one app installed here, or one web address, is opened at once (quick-cua-local.ts), never
// waiting for a call.
// The overlay listening dials the call ahead (`listen`) when there is none: requests for the Router share that dialling.
// The overlay shows only the run of the workspace it listens in; requests of another go on unseen.
//
// Stop asks every running request of the overlay's workspace to stop (another workspace's go on), and the ask holds until it ends: one not sent never goes, one waiting is
// withdrawn, one taken has its Task cancelled (`tasks.cancel`) as soon as the Task is known, and is then over. A request
// asked to stop no longer counts as running in the overlay, and shows no step or title: the run ends on `done` at once,
// before anything is withdrawn or cancelled. Each stop has its number, and reaches only the requests running when it
// was asked (`stopped`). A Task is cancelled for the stops whose requests it runs, once for those stops: a request of a
// stop whose cancel of its Task is done is over; a stop asked while a cancel of that Task goes has a cancel of its own
// after it; a Task that a request not stopped also runs is not cancelled. A Task whose cancel failed goes on: its
// requests run again, and stop may be tried again.
//
// The overlay shows the steps of the delegations while it is open, newest last, and the run ends on a last step. Its
// capsule shows the title of the Task the newest running request of its workspace runs as, once Salix names the Task
// (`task_id`, `task_title`) on the request's delegation; a request opened here has no Task, so none. A delegation is a
// request's only when its call is the request's (workspace and `generation`) and it names the request
// (`client_request_id`). The person's own words never show: a summary or title that repeats, whole or as its start, the
// words of any request of the same Task is no step's text and no title. Text is cut to its bound at whole characters.
// Quick
// CUA hangs up the call it dialled `LINGER_MS` after nothing of it runs and the overlay is closed (`#syncHangUp`);
// never another call: its own is the text-only call of its number and workspace, forgotten once another shows. A call
// no request went on is hung up `UNUSED_LINGER_MS` after it is idle, overlay open or not, and at once when it closes.
//
// Bounds: one call; one send at a time; at most `MAX_STEPS` steps of `MAX_STEP` characters, a title of `MAX_TITLE`;
// one status per change; one timer per request waiting to be taken and one for the hang-up.
import log from "electron-log/main";
import { messages } from "@comma/i18n";
import type {
  TaskSummary,
  VoiceCallDelegation,
  VoiceCallValue,
} from "@comma/core/contract";
import type { QuickCuaCommand, QuickCuaStep } from "../quick-chat-host/messages";
import type { MainClock } from "./clock";
import { readMainLocale, type MainLocaleSource } from "./main-locale";
import { CONNECTOR, type LocalApp, type QuickCuaLocal } from "./quick-cua-local";

const MAX_STEPS = 6;
const MAX_STEP = 160;
const MAX_TITLE = 120;
/** A start of a request's words this long or longer, ending a word, is them again. */
const MIN_REPEAT = 4;
const TAKE_TIMEOUT_MS = 15_000;
const DIAL_TIMEOUT_MS = 15_000;
const LINGER_MS = 60_000;
const UNUSED_LINGER_MS = 15_000;
const MATCH_TIMEOUT_MS = 500;
const MAX_PENDING_CANCELS = 32;
const MAX_SETTLED_STOPS = 64;
const MAX_STOPS_PER_TASK = 16;
const MAX_TASK_MIN_STOPS = 64;

type Failure = "unavailable" | "not_taken" | "busy" | "moved";
/** A call Quick CUA made: its number and workspace. */
type Own = { generation: number; workspace: string };

export interface QuickCuaOptions {
  /** A client core call, admitted for the current session. */
  call(name: string, params: Record<string, unknown>): Promise<unknown>;
  /** The client core's `voiceCall` topic; returns the unsubscribe. */
  subscribeCall(listener: (value: VoiceCallValue) => void): () => void;
  /** The workspace in focus. */
  workspace(): string | undefined;
  /** Whether `workspace` supports voice calls and its capability metadata is ready. */
  canVoice?(workspace: string): boolean;
  /** This computer's device in `workspace`, once its station connected there. */
  deviceId(workspace: string): string | undefined;
  /** Shows the Task `task` of `workspace`'s Group `group` in the main window. */
  openTask(workspace: string, group: string, task: string): void;
  /** What Quick CUA tells the helper: a request's answer, or the run. */
  tell(command: QuickCuaCommand): void;
  /** Reads a Task's summary from the core (`taskSummaries`) to choose station cancel vs Salix `tasks.setStatus`. */
  taskSummary?(
    group: string,
    task: string,
    opts?: { skipCache?: boolean; afterVersion?: number }
  ): Promise<TaskSummary | null>;
  /** Opens the one installed app a request only asks for, with no call. */
  local?: QuickCuaLocal | undefined;
  locale: MainLocaleSource;
  clock: MainClock;
}

/** One request, from its Return until it ends. */
interface Request {
  readonly id: string;
  readonly text: string;
  readonly activeApp?: string | undefined;
  /**
   * queued: behind earlier ones; sending: handed to the core (which may hold it); sent: gone on the call; taken: a
   * delegation has it; opening: its app opens here; over: done, failed or stopped.
   */
  state: "queued" | "sending" | "sent" | "taken" | "opening" | "over";
  /** The workspace in focus and the session at its Return: it goes there, in that session, or not at all. */
  readonly workspace: string | undefined;
  readonly session: number;
  /**
   * The call it goes on, once known, and whether the topic has shown that call yet. Its delegation (`delegation`) is the
   * one of that call naming `id` (`client_request_id`).
   */
  generation?: number;
  seen?: boolean;
  delegation?: string;
  /** The stop that asked it to stop, if one did: it never goes, or its Task is cancelled for that stop once known. */
  stopped: number | null;
  cancelTimer: () => void;
}

interface QuickCuaView {
  epoch: number;
  workspace: string | undefined;
  steps: QuickCuaStep[];
  shown: Map<string, string>;
  /** The Router took a request while it showed: the run ends on a step. */
  took: boolean;
}

/** Bounded record of a stopped sent/taken request so late taskIds or call drops still cancel the Task. */
interface PendingCancel {
  readonly requestId: string;
  readonly workspace: string;
  readonly session: number;
  readonly stop: number;
  readonly generation: number | undefined;
  delegationId?: string | undefined;
  taskId?: string | undefined;
}

export class QuickCua {
  readonly #options: QuickCuaOptions;
  readonly #unsubscribe: () => void;
  #call: VoiceCallValue | undefined;
  /** The call Quick CUA dialled. */
  #own: Own | null = null;
  /** The call the last request went on. */
  #used: number | null = null;
  #dials = 0;
  /** The call being dialled in this session: requests of its workspace wait for it. */
  #dialing: {
    id: number;
    workspace: string;
    promise: Promise<number | "busy">;
  } | null = null;
  #overlayOpen = false;
  #requests: Request[] = [];
  /** The last stop's number. */
  #stops = 0;
  /** Times Quick CUA was turned off: a call dialled across one is hung up as soon as it is made. */
  #shutdowns = 0;
  /** The signed-in session's number: a new session leaves nothing of the last one to send. */
  #session = 0;
  /** The non-text-only voice call generation Quick CUA just asked to hang up: ignore its late topic updates. */
  #endingVoiceGen: number | null = null;
  /** Generations whose `#dial` timed out and are being hung up: never reused by subsequent requests. */
  #abandonedDials = new Set<number>();
  /**
   * The current call's Tasks (by `taskId`): the stops a cancel going now is for; the stops settled for it by a cancel
   * done, whose requests are over, a request coming to it later too; and the words of each request that came to one
   * (none of which its steps or title may repeat). New for each call.
   */
  #tasks = newTasks(null);
  /** Bounded pending stop records keyed by `clientRequestId`, surviving call idle/drops within the same session. */
  #pendingCancels = new Map<string, PendingCancel>();
  /** In-flight Task cancellations keyed by `${session}\0${workspace}\0${taskId}`. */
  #cancellingTasks = new Map<string, Set<number>>();
  /** Settled Task cancellations keyed by `${session}\0${workspace}\0${taskId}` (cleared on session end). */
  #cancelledTasks = new Map<string, Set<number>>();
  /** Monotonic stop watermark per Task: any stop <= watermark was superseded by an unstopped request on that Task. */
  #taskMinStop = new Map<string, number>();
  /** Requests go one after another. */
  #sending: Promise<void> = Promise.resolve();
  /**
   * The overlay is open: its listening (`epoch`) and workspace, and the steps of that workspace's requests. Requests of
   * another workspace go on, unseen.
   */
  #view: QuickCuaView | null = null;
  /** The last status told, so an unchanged one is not told again. */
  #told = "";
  #cancelHangUp: (() => void) | undefined;
  #closed = false;

  constructor(options: QuickCuaOptions) {
    this.#options = options;
    this.#unsubscribe = options.subscribeCall((value) => this.#follow(value));
  }

  /** The workspace in focus. */
  workspace(): string | undefined {
    return this.#options.workspace();
  }

  /**
   * What was said in the overlay: `text` goes to the Router after the requests before it, in `workspace` (where the
   * listening began) and only while that workspace is still in focus.
   */
  submit(
    requestId: string,
    text: string,
    workspace: string | undefined = this.#options.workspace(),
    activeApp?: string
  ): Promise<void> {
    if (this.#closed) return Promise.resolve();
    this.#overlayOpen = true;
    const view =
      this.#view ??
      ((this.#view = this.#newView(0, workspace)),
      this.#hydrateView(this.#view),
      this.#view);
    // A run over: this request starts the next, with nothing of the last one's steps.
    if (this.#running(view.workspace) === 0) {
      view.steps = [];
      view.shown.clear();
      view.took = false;
    }
    const request: Request = {
      id: requestId,
      text,
      ...(activeApp ? { activeApp } : {}),
      // Where the listening began, not where the focus is when the request's turn comes.
      workspace,
      session: this.#session,
      state: "queued",
      stopped: null,
      cancelTimer: this.#options.clock.setTimer(TAKE_TIMEOUT_MS, () =>
        this.#notTaken(request)
      ),
    };
    this.#requests.push(request);
    this.#changed();
    // One request's failure never stops the ones after it.
    this.#sending = this.#sending
      .then(() => this.#send(request))
      .catch((error: unknown) => {
        log.warn(`Quick CUA could not send a request: ${errorMessage(error)}`);
        this.#fail(request, "not_taken");
      });
    return this.#sending;
  }

  /**
   * Hangs up an active non-text-only voice call before Quick CUA takes the microphone (idempotent per generation,
   * never cancels already-dispatched cloud Tasks). Refuses to preempt when target workspace does not support voice.
   */
  preemptVoiceCall(workspace: string | undefined = this.#options.workspace()): void {
    if (this.#closed) return;
    if (!workspace) return;
    if (this.#options.canVoice && !this.#options.canVoice(workspace)) return;
    const activeVoice = this.#liveVoice();
    if (
      !activeVoice ||
      activeVoice.generation === null ||
      activeVoice.generation === this.#endingVoiceGen
    )
      return;
    const generation = activeVoice.generation;
    this.#endingVoiceGen = generation;
    void this.#options
      .call("voiceCall.end", { generation, textOnly: false })
      .catch(() => {
        if (this.#endingVoiceGen === generation) this.#endingVoiceGen = null;
      });
  }

  /**
   * The overlay listens (`epoch`) in `workspace`: it shows that workspace's run, the one it showed if it was there
   * already, and the call there is dialled ahead when none is up or dialled. If it cannot, a request dials.
   */
  listen(epoch: number, workspace: string | undefined): void {
    if (this.#closed) return;
    this.#overlayOpen = true;
    const view = this.#view;
    if (view && view.workspace === workspace) view.epoch = epoch;
    else {
      this.#view = this.#newView(epoch, workspace);
      this.#hydrateView(this.#view);
    }
    this.#changed(true);
    this.preemptVoiceCall(workspace);
    const deviceId = workspace ? this.#options.deviceId(workspace) : undefined;
    if (
      !workspace ||
      (this.#options.canVoice && !this.#options.canVoice(workspace)) ||
      !deviceId ||
      this.#ownCall() ||
      this.#dialing
    )
      return;
    this.#callFor(workspace, { deviceId }).catch((error: unknown) => {
      log.warn(`Quick CUA could not dial ahead: ${errorMessage(error)}`);
    });
  }

  #newView(epoch: number, workspace: string | undefined): QuickCuaView {
    return {
      epoch,
      workspace,
      steps: [],
      shown: new Map<string, string>(),
      took: false,
    };
  }

  /** Projects in-flight requests of `view.workspace` and the latest voiceCall snapshot onto a newly opened view. */
  #hydrateView(view: QuickCuaView) {
    for (const request of this.#requests) {
      if (
        request.state === "over" ||
        request.stopped !== null ||
        request.workspace !== view.workspace
      )
        continue;
      if (request.state === "taken") {
        view.took = true;
        const delegation = this.#delegation(request);
        if (!delegation) continue;
        if (delegation.taskId) this.#asked(delegation.taskId).add(request.text);
        const step = this.#step(delegation, this.#words(request, delegation));
        if (step) this.#show(delegation.id, step, view.workspace);
      }
    }
  }

  /**
   * The overlay's stop button: every request of `workspace` running now stops, overlay or not; another workspace's
   * requests go on. The overlay's run ends on `done` at once; what waits is withdrawn and what was taken has its Task
   * cancelled after.
   */
  async stop(workspace = this.#view?.workspace): Promise<void> {
    if (!workspace) return;
    const view = this.#view;
    const stop = ++this.#stops;
    const withdrawals: Promise<void>[] = [];
    let ended = false;
    for (const request of this.#requests) {
      // One an earlier stop asked to stop stays that stop's.
      if (request.workspace !== workspace) continue;
      if (request.state === "over" || request.stopped !== null) continue;
      request.stopped = stop;
      ended ||= view?.workspace === workspace;
      if (request.state === "queued" || request.state === "opening")
        this.#end(request, true);
      else if (request.state === "sending") {
        // Record before awaiting withdraw so call idle during a slow withdraw never drops the cancel.
        this.#recordPendingCancel(request, workspace, stop);
        withdrawals.push(
          this.#withdraw(request).then((withdrawn) => {
            if (withdrawn) this.#pendingCancels.delete(request.id);
          })
        );
      } else {
        this.#recordPendingCancel(request, workspace, stop);
      }
    }
    // One status for all of it, ending on done.
    if (view && ended)
      this.#push(
        {
          text: messages.quick_control_computer_done({}, this.#locale()),
          state: "done",
        },
        view.workspace
      );
    this.#changed();
    // A withdrawal that waits never holds up a cancel.
    await Promise.all([...withdrawals, this.#cancelTasks()]);
    this.#changed();
  }

  /** A step's Task, shown in the main window. */
  async openTask(task: string): Promise<void> {
    const workspace = this.#call?.workspace ?? this.#options.workspace();
    if (!workspace) return;
    try {
      this.#options.openTask(workspace, await this.#group(workspace), task);
    } catch (error) {
      log.warn(`Quick CUA could not open the Task: ${errorMessage(error)}`);
    }
  }

  /**
   * The session changed (or Quick Chat stopped): nothing of the last one goes, one waiting is withdrawn, and none is
   * shown or counted again; the overlay is gone.
   */
  sessionEnded() {
    this.#session += 1;
    this.#dialing = null;
    this.#sending = Promise.resolve();
    this.#abandonedDials.clear();
    this.#pendingCancels.clear();
    this.#cancellingTasks.clear();
    this.#cancelledTasks.clear();
    this.#taskMinStop.clear();
    for (const request of this.#requests) {
      if (request.state === "sending") void this.#withdraw(request);
      this.#end(request);
    }
    this.dismiss();
  }

  /** Quick CUA was turned off: nothing more goes, and the call it made is hung up now (never the person's). */
  shutDown() {
    this.#shutdowns += 1;
    // Shown or not yet, its own is hung up unless another call shows (and the core hangs up only a match).
    const own = this.#live() && !this.#ownCall() ? null : this.#own;
    this.#forgetOwn();
    this.sessionEnded();
    if (own) void this.#hangUp(own);
  }

  /** The overlay closed: what it shows goes; its requests go on to their ends. */
  dismiss() {
    this.#view = null;
    this.#told = "";
    this.#overlayOpen = false;
    this.#syncHangUp();
  }

  close() {
    if (this.#closed) return;
    this.#closed = true;
    this.#unsubscribe();
    for (const request of this.#requests) request.cancelTimer();
    this.#view = null;
    this.#cancelHangUp?.();
  }

  // MARK: Sending

  /** Sends one request, once those before it went: on the focused workspace's call, dialled if there is none. */
  async #send(request: Request): Promise<void> {
    if (request.state !== "queued") return;
    const workspace = request.workspace;
    // The session or the workspace in focus changed since Return: it does not go.
    const moved = () =>
      request.session !== this.#session || this.#options.workspace() !== workspace;
    if (!moved() && (await this.#openLocally(request, moved))) return;
    if (!workspace) return this.#fail(request, "unavailable");
    if (moved()) return this.#fail(request, "moved");
    const deviceId = this.#options.deviceId(workspace);
    const device = deviceId ? { deviceId } : {};
    let generation: number | "busy";
    try {
      generation = await this.#callFor(workspace, device);
    } catch (error) {
      log.warn(`Quick CUA could not call: ${errorMessage(error)}`);
      const code = (error as { code?: unknown } | null)?.code;
      return this.#fail(
        request,
        code === "forbidden" || code === "not_found" ? "unavailable" : "not_taken"
      );
    }
    // Stopped, given up, or its session or workspace gone while the call was found: it never goes.
    if (request.state !== "queued") return;
    if (moved()) return this.#fail(request, "moved");
    if (generation === "busy") return this.#fail(request, "busy");
    request.state = "sending";
    request.generation = generation;
    this.#used = generation;
    // Not awaited: the core keeps the order, and the next request need not wait for this one to go.
    void this.#options
      .call("voiceCall.sendCommand", {
        text: request.text,
        id: request.id,
        generation,
        ...device,
        ...(request.activeApp ? { activeApp: request.activeApp } : {}),
      })
      .then(
        () => {
          if (request.state === "sending") request.state = "sent";
        },
        (error: unknown) => {
          if (request.state !== "sending") return;
          this.#pendingCancels.delete(request.id);
          log.warn(`Quick CUA's request was not sent: ${errorMessage(error)}`);
          this.#fail(request, "not_taken");
        }
      );
  }

  /** Opens the one installed app `request` only asks for, with no call. False: it goes to the Router. */
  async #openLocally(request: Request, moved: () => boolean): Promise<boolean> {
    const local = this.#options.local;
    if (!local) return false;
    const app = await this.#match(local, request.text);
    // Stopped meanwhile: it never goes.
    if (request.state !== "queued") return true;
    if (!app) return false;
    if (
      CONNECTOR.test(request.text.trimStart()) &&
      this.#requests.some(
        (prior) =>
          prior.workspace === request.workspace &&
          prior.stopped === null &&
          (prior.state === "sending" ||
            prior.state === "sent" ||
            prior.state === "taken")
      )
    )
      return false;
    if (this.#closed || moved()) {
      this.#fail(request, "moved");
      return true;
    }
    request.state = "opening";
    request.cancelTimer();
    this.#answer(request.id, true);
    const locale = this.#locale();
    this.#push(
      {
        text: line(localWorkingText(app, locale)),
        state: "working",
      },
      request.workspace
    );
    this.#changed();
    const opened = await local.open(app).then(
      () => true,
      (error: unknown) => {
        log.warn(`Quick CUA could not open an app: ${errorMessage(error)}`);
        return false;
      }
    );
    // Stopped or its session ended meanwhile: the run shows that instead. A failure ends the run on its failed step.
    if (request.state !== "opening") return true;
    if (opened)
      this.#push(
        {
          text: line(localDoneText(app, locale)),
          state: "done",
        },
        request.workspace
      );
    else
      this.#push(
        {
          text: messages.quick_control_computer_failed({}, locale),
          state: "failed",
        },
        request.workspace
      );
    this.#end(request);
    return true;
  }

  /** The app `text` only asks to open, or null after `MATCH_TIMEOUT_MS`: a slow disk never holds the requests. */
  #match(local: QuickCuaLocal, text: string): Promise<LocalApp | null> {
    return new Promise((resolve) => {
      const cancel = this.#options.clock.setTimer(MATCH_TIMEOUT_MS, () =>
        resolve(null)
      );
      const done = (app: LocalApp | null) => {
        cancel();
        resolve(app);
      };
      local.match(text).then(done, () => done(null));
    });
  }

  /**
   * The call for `workspace`: Quick CUA's own text-only call up there, the one being dialled, or a new one. Never
   * borrows a non-text-only voice call (preempts it instead). Another workspace's own text-only call is hung up when
   * nothing of it runs; otherwise the request cannot go now (`busy`).
   */
  async #callFor(
    workspace: string,
    device: { deviceId?: string }
  ): Promise<number | "busy"> {
    const call = this.#live();
    if (
      call &&
      call.textOnly &&
      call.workspace === workspace &&
      call.generation !== null &&
      !this.#abandonedDials.has(call.generation)
    )
      return call.generation;
    if (this.#dialing?.workspace === workspace) return await this.#dialing.promise;
    const preemptedGen =
      call && !call.textOnly && call.generation !== null ? call.generation : null;
    if (
      preemptedGen !== null &&
      (!this.#options.canVoice || this.#options.canVoice(workspace))
    )
      this.#endingVoiceGen = preemptedGen;
    // Another workspace's own text-only call, or an abandoned timed-out dial: hang up first.
    const abandoned =
      call &&
      call.textOnly &&
      call.generation !== null &&
      this.#abandonedDials.has(call.generation)
        ? { generation: call.generation, workspace: call.workspace ?? workspace }
        : null;
    const other = abandoned ?? (call && this.#ownCall() ? this.#own : null);
    if (
      call &&
      call.textOnly &&
      !abandoned &&
      (!other || this.#runningOn(other.generation))
    )
      return "busy";
    const dialId = ++this.#dials;
    const next = {
      id: dialId,
      workspace,
      promise: this.#dial(dialId, workspace, device, other),
    };
    this.#dialing = next;
    try {
      return await next.promise;
    } finally {
      if (this.#dialing === next) this.#dialing = null;
    }
  }

  async #dial(
    dial: number,
    workspace: string,
    device: { deviceId?: string },
    other: Own | null
  ): Promise<number | "busy"> {
    // Turned off, the session ended or another dialling followed: no call is made, or one made is hung up at once.
    const [shutdowns, session] = [this.#shutdowns, this.#session];
    const beforeDialGen = this.#call?.generation ?? 0;
    const stale = () =>
      dial !== this.#dials ||
      shutdowns !== this.#shutdowns ||
      session !== this.#session;
    if (other) {
      await this.#hangUp(other);
      if (stale() || this.#options.workspace() !== workspace) return "busy";
    }
    let timedOut = false;
    let cancelTimer: (() => void) | undefined;
    const startPromise = this.#options.call("voiceCall.start", {
      workspace,
      initialMode: "cua",
      ...device,
    }) as Promise<{ generation: number }>;
    let generation: number;
    try {
      const result = await Promise.race([
        startPromise,
        new Promise<never>((_, reject) => {
          cancelTimer = this.#options.clock.setTimer(DIAL_TIMEOUT_MS, () => {
            // Stale dial timer must never touch a newer generation's call.
            if (this.#dialing?.id !== dial || stale()) {
              reject(new Error("Voice call start superseded."));
              return;
            }
            timedOut = true;
            reject(new Error("Voice call start timed out."));
          });
        }),
      ]);
      generation = result.generation;
    } catch (error) {
      if (timedOut && this.#dialing?.id === dial && !stale()) {
        const live = this.#live();
        if (
          live &&
          live.textOnly &&
          live.workspace === workspace &&
          live.generation !== null &&
          live.generation > beforeDialGen &&
          live.generation !== this.#own?.generation
        ) {
          this.#abandonedDials.add(live.generation);
          void this.#hangUp({ generation: live.generation, workspace }, false);
        }
        void startPromise
          .then((late) => {
            this.#abandonedDials.add(late.generation);
            return this.#hangUp({ generation: late.generation, workspace }, false);
          })
          .catch(() => undefined);
      } else if (stale()) {
        void startPromise
          .then((late) =>
            this.#hangUp({ generation: late.generation, workspace }, false)
          )
          .catch(() => undefined);
      }
      throw error;
    } finally {
      cancelTimer?.();
    }
    if (stale()) {
      void this.#hangUp({ generation, workspace }, false);
      return generation;
    }
    this.#own = { generation, workspace };
    this.#syncHangUp();
    return generation;
  }

  async #withdraw(request: Request): Promise<boolean> {
    try {
      const withdrawn = await this.#options.call("voiceCall.withdrawCommand", {
        id: request.id,
        ...(request.generation === undefined ? {} : { generation: request.generation }),
      });
      if (withdrawn) {
        this.#end(request);
        return true;
      }
      return false;
    } catch (error) {
      log.warn(`Quick CUA could not withdraw a request: ${errorMessage(error)}`);
      return false;
    }
  }

  #recordPendingCancel(request: Request, workspace: string, stop: number) {
    const delegation = this.#delegation(request);
    this.#pendingCancels.delete(request.id);
    this.#pendingCancels.set(request.id, {
      requestId: request.id,
      workspace,
      session: request.session,
      stop,
      generation: request.generation,
      delegationId: request.delegation ?? delegation?.id,
      taskId: delegation?.taskId ?? undefined,
    });
    if (this.#pendingCancels.size > MAX_PENDING_CANCELS) {
      const [oldest] = this.#pendingCancels.keys();
      if (oldest !== undefined) this.#pendingCancels.delete(oldest);
    }
  }

  /** Whether `stop` is still valid for `task` (strictly newer than the latest unstopped takeover watermark). */
  #isStopValid(task: string, stop: number): boolean {
    return stop > (this.#taskMinStop.get(task) ?? 0);
  }

  /** Advances `task`'s stop watermark to `this.#stops` so all earlier stops on `task` are permanently invalidated. */
  #advanceTaskMinStop(task: string, workspace?: string) {
    const minStop = Math.max(this.#taskMinStop.get(task) ?? 0, this.#stops);
    if (minStop > 0) {
      this.#taskMinStop.delete(task);
      this.#taskMinStop.set(task, minStop);
      if (this.#taskMinStop.size > MAX_TASK_MIN_STOPS) {
        const active = new Set<string>();
        for (const request of this.#requests) {
          const id = this.#delegation(request)?.taskId;
          if (id) active.add(id);
        }
        for (const entry of this.#pendingCancels.values()) {
          if (entry.taskId) active.add(entry.taskId);
        }
        for (const key of this.#cancellingTasks.keys()) {
          const sep = key.lastIndexOf("\u0000");
          if (sep !== -1) active.add(key.slice(sep + 1));
        }
        for (const key of this.#taskMinStop.keys()) {
          if (this.#taskMinStop.size <= MAX_TASK_MIN_STOPS) break;
          if (!active.has(key)) this.#taskMinStop.delete(key);
        }
      }
    }
    for (const [id, entry] of this.#pendingCancels) {
      if (
        entry.taskId === task &&
        (workspace === undefined || entry.workspace === workspace) &&
        !this.#isStopValid(task, entry.stop)
      ) {
        this.#pendingCancels.delete(id);
      }
    }
  }

  #recordSettledStops(key: string, stops: Set<number>) {
    const done = this.#cancelledTasks.get(key) ?? new Set<number>();
    for (const stop of stops) {
      done.delete(stop);
      done.add(stop);
      if (done.size > MAX_STOPS_PER_TASK) {
        const [oldestStop] = done.values();
        if (oldestStop !== undefined) done.delete(oldestStop);
      }
    }
    this.#cancelledTasks.delete(key);
    this.#cancelledTasks.set(key, done);
    if (this.#cancelledTasks.size > MAX_SETTLED_STOPS) {
      const [oldest] = this.#cancelledTasks.keys();
      if (oldest !== undefined) this.#cancelledTasks.delete(oldest);
    }
  }

  /**
   * Cancels the Tasks of the taken/stopped requests asked to stop, once per Task; its requests are then over.
   * Independent of whether the voice call stays connected while resolving the Group or calling cancel.
   */
  async #cancelTasks() {
    const session = this.#session;
    const due = new Map<
      string,
      {
        workspace: string;
        task: string;
        session: number;
        stops: Set<number>;
      }
    >();
    const addDue = (workspace: string, task: string, stop: number) => {
      if (this.#goesOn(task)) {
        this.#advanceTaskMinStop(task, workspace);
        return false;
      }
      if (!this.#isStopValid(task, stop)) return false;
      const key = cancelKey(session, workspace, task);
      if (this.#cancelledTasks.get(key)?.has(stop)) return true;
      if (this.#cancellingTasks.has(key)) return false;
      const next = due.get(key) ?? {
        workspace,
        task,
        session,
        stops: new Set<number>(),
      };
      next.stops.add(stop);
      due.set(key, next);
      return false;
    };
    for (const request of this.#requests) {
      if (request.stopped === null || request.state !== "taken" || !request.workspace)
        continue;
      if (request.session !== session) continue;
      const task = this.#delegation(request)?.taskId;
      if (!task || !this.#isStopValid(task, request.stopped)) continue;
      if (addDue(request.workspace, task, request.stopped)) {
        this.#released(request, task, request.generation ?? null);
        this.#pendingCancels.delete(request.id);
        this.#end(request);
      }
    }
    for (const entry of this.#pendingCancels.values()) {
      if (
        entry.session !== session ||
        !entry.taskId ||
        !this.#isStopValid(entry.taskId, entry.stop)
      )
        continue;
      if (addDue(entry.workspace, entry.taskId, entry.stop)) {
        this.#releasedById(entry.delegationId, entry.taskId, entry.generation ?? null);
        this.#pendingCancels.delete(entry.requestId);
      }
    }
    await Promise.all(
      [...due.values()].map(({ task, workspace, session: s, stops }) =>
        this.#cancel(task, workspace, s, stops)
      )
    );
  }

  /**
   * Cancels `task` for `stops`, once: then their requests of it are over; should it fail, they run again. Stops asked
   * meanwhile get their own turn once this one is through.
   */
  async #cancel(task: string, workspace: string, session: number, stops: Set<number>) {
    const key = cancelKey(session, workspace, task);
    const tasks = this.#tasks;
    const ofBatch = (request: Request) =>
      request.stopped !== null &&
      request.session === session &&
      request.workspace === workspace &&
      stops.has(request.stopped) &&
      this.#delegation(request)?.taskId === task;
    const ofStops = (request: Request) =>
      ofBatch(request) && this.#isStopValid(task, request.stopped!);
    const pendingOfBatch = (entry: PendingCancel) =>
      entry.session === session &&
      entry.workspace === workspace &&
      stops.has(entry.stop) &&
      entry.taskId === task;
    const pendingOfStops = (entry: PendingCancel) =>
      pendingOfBatch(entry) && this.#isStopValid(task, entry.stop);
    const hasWork = () =>
      this.#requests.some(ofStops) ||
      [...this.#pendingCancels.values()].some(pendingOfStops);
    const stillValid = () =>
      !this.#closed && this.#session === session && hasWork() && !this.#goesOn(task);
    if (this.#goesOn(task)) {
      this.#advanceTaskMinStop(task, workspace);
      return;
    }
    const attempt = async () => {
      const group = await this.#group(workspace);
      // What may have changed while the Group was read: the session, these stops' requests, or an unstopped request on the Task.
      if (!stillValid()) return;
      const stopped = await this.#stopTask(group, workspace, task, stillValid);
      if (!stopped || this.#closed || this.#session !== session) return;
      // Cancelled: tell the active call (only if still on the same generation) and settle requests/pending records.
      const notified = new Set<string>();
      for (const request of this.#requests.filter(ofBatch)) {
        if (request.delegation) notified.add(request.delegation);
        this.#released(request, task, request.generation ?? null);
      }
      for (const entry of [...this.#pendingCancels.values()].filter(pendingOfBatch)) {
        if (entry.delegationId && !notified.has(entry.delegationId)) {
          notified.add(entry.delegationId);
          this.#releasedById(entry.delegationId, task, entry.generation ?? null);
        }
        this.#pendingCancels.delete(entry.requestId);
      }
      this.#recordSettledStops(key, stops);
      if (this.#tasks === tasks) {
        const callDone = tasks.cancelled.get(task) ?? new Set<number>();
        for (const stop of stops) callDone.add(stop);
        tasks.cancelled.set(task, callDone);
      }
      for (const request of this.#requests)
        if (ofBatch(request)) this.#end(request, true);
      this.#changed();
    };
    this.#cancellingTasks.set(key, stops);
    try {
      await attempt();
    } catch (error) {
      // The session changed or another unstopped request took over this Task meanwhile: ignore silently,
      // but fall through past `finally` so any newer valid stops (e.g. B's) still get their turn.
      if (stillValid()) {
        log.warn(`Quick CUA could not stop: ${errorMessage(error)}`);
        // The Task goes on: only still-valid stops' requests run again, and the overlay says so, its stop button there to try again.
        for (const entry of [...this.#pendingCancels.values()].filter(pendingOfStops)) {
          this.#pendingCancels.delete(entry.requestId);
        }
        for (const request of this.#requests)
          if (ofStops(request)) request.stopped = null;
        this.#push(
          {
            text: messages.quick_control_computer_stop_failed({}, this.#locale()),
            state: "failed",
          },
          workspace
        );
        this.#changed(true);
      }
    } finally {
      if (this.#cancellingTasks.get(key) === stops) this.#cancellingTasks.delete(key);
    }
    // However this turn ended, any still-valid stops asked meanwhile (e.g. B's newer stop) get theirs.
    const waiting =
      this.#requests.some((r) => {
        if (r.state !== "taken" || r.stopped === null || stops.has(r.stopped))
          return false;
        const rTask = this.#delegation(r)?.taskId;
        return Boolean(rTask && this.#isStopValid(rTask, r.stopped));
      }) ||
      [...this.#pendingCancels.values()].some(
        (e) =>
          e.session === session &&
          e.taskId &&
          !stops.has(e.stop) &&
          this.#isStopValid(e.taskId, e.stop)
      );
    if (!this.#closed && this.#session === session && waiting)
      await this.#cancelTasks();
  }

  /** Stops `task`: Salix Tasks use `tasks.setStatus(cancelled)` with version fencing; station Tasks use `tasks.cancel`. */
  async #stopTask(
    group: string,
    workspace: string,
    task: string,
    stillValid: () => boolean
  ): Promise<boolean> {
    if (!this.#options.taskSummary) {
      if (!stillValid()) return false;
      await this.#options.call("tasks.cancel", { group, conversation: task });
      return true;
    }
    const summary = await this.#options.taskSummary(group, task, { skipCache: false });
    if (!stillValid()) return false;
    if (!summary || summary.status_pending === true)
      throw new Error("Task summary unavailable.");
    if (isTerminalTaskStatus(summary.status)) return true;
    if (summary.runs_on?.kind === "stillfail") {
      await this.#options.call("tasks.cancel", { group, conversation: task });
      return true;
    }
    return await this.#cancelSalixTask(
      group,
      workspace,
      task,
      summary,
      true,
      stillValid
    );
  }

  async #cancelSalixTask(
    group: string,
    workspace: string,
    task: string,
    summary: TaskSummary,
    retryOnConflict: boolean,
    stillValid: () => boolean
  ): Promise<boolean> {
    if (!stillValid()) return false;
    const version = summary.updated_at;
    if (summary.kind !== "agent_task" || typeof version !== "number") {
      throw new Error("Task cannot be stopped right now.");
    }
    try {
      const changed = await this.#options.call("tasks.setStatus", {
        group,
        conversation: task,
        status: "cancelled",
        version,
      });
      if (changed !== true) {
        if (!stillValid()) return false;
        throw new Error("Stopping is already in progress.");
      }
      return true;
    } catch (error) {
      if (!stillValid()) return false;
      if (retryOnConflict && isConflictError(error) && this.#options.taskSummary) {
        await this.#options
          .call("tasks.refresh", { workspace, conversations: [task] })
          .catch(() => undefined);
        if (!stillValid()) return false;
        const fresh = await this.#options.taskSummary(group, task, {
          skipCache: true,
          afterVersion: version,
        });
        if (!stillValid()) return false;
        if (
          fresh &&
          fresh.status_pending !== true &&
          typeof fresh.updated_at === "number" &&
          fresh.updated_at > version
        ) {
          if (isTerminalTaskStatus(fresh.status)) return true;
          return await this.#cancelSalixTask(
            group,
            workspace,
            task,
            fresh,
            false,
            stillValid
          );
        }
      }
      throw error;
    }
  }

  /**
   * Tells the call that `request`'s delegation, on call `generation`, ran `task`, now cancelled: Salix ends it and frees
   * its place. An older core or server without it changes nothing here.
   */
  #released(request: Request, task: string, generation: number | null) {
    this.#releasedById(request.delegation, task, generation);
  }

  #releasedById(
    delegationId: string | undefined,
    task: string,
    generation: number | null
  ) {
    if (
      !delegationId ||
      generation === null ||
      !this.#call ||
      this.#call.phase === "idle" ||
      this.#call.generation !== generation
    )
      return;
    void this.#options
      .call("voiceCall.taskCancelled", {
        delegationId,
        taskId: task,
        generation,
      })
      .catch(() => undefined);
  }

  /** A request no stop asked to stop runs on `task` too: the Task is its, and goes on. */
  #goesOn(task: string): boolean {
    return this.#requests.some(
      (r) =>
        r.stopped === null &&
        r.state === "taken" &&
        this.#delegation(r)?.taskId === task
    );
  }

  async #group(workspace: string): Promise<string> {
    const home = (await this.#options.call("chat.resolveWorkspaceChat", {
      workspaceId: workspace,
    })) as { status?: unknown; groupId?: unknown } | null;
    if (home?.status !== "ready" || typeof home.groupId !== "string")
      throw new Error("The workspace's Group is not known.");
    return home.groupId;
  }

  // MARK: The call

  #follow(value: VoiceCallValue) {
    this.#call = value;
    if (this.#endingVoiceGen !== null && value.generation !== this.#endingVoiceGen)
      this.#endingVoiceGen = null;
    const voiceActive =
      value.phase !== "idle" &&
      !value.textOnly &&
      value.generation !== this.#endingVoiceGen;
    if (voiceActive) {
      // Phone call preempted Quick CUA: invalidate in-flight dials, drop ownership & queued requests, close capsule.
      // Already-dispatched cloud Worker Tasks are never cancelled.
      this.#dials += 1;
      this.#dialing = null;
      this.#forgetOwn();
      for (const request of this.#requests) {
        if (request.state === "queued") this.#end(request);
      }
      if (this.#overlayOpen || this.#view) {
        this.dismiss();
        this.#options.tell({ type: "cuaClose" });
      }
    }
    // Another call took its own's place (a core restarted with numbers from 1 again): its own is forgotten.
    if (this.#own && this.#live() && !this.#ownCall()) this.#forgetOwn();
    if (value.generation !== this.#tasks.for) this.#tasks = newTasks(value.generation);
    // A delegation takes the request it names (`client_request_id`): the person's spoken ones name none.
    for (const delegation of value.delegations) {
      if (!delegation.clientRequestId) continue;
      const pending = this.#pendingCancels.get(delegation.clientRequestId);
      if (
        pending &&
        pending.workspace === value.workspace &&
        (pending.generation === undefined || pending.generation === value.generation)
      ) {
        if (!isRunning(delegation)) {
          this.#pendingCancels.delete(delegation.clientRequestId);
        } else {
          pending.delegationId = delegation.id;
          if (delegation.taskId) pending.taskId = delegation.taskId;
        }
      }
      const request = this.#requests.find(
        (r) =>
          r.id === delegation.clientRequestId &&
          r.generation === value.generation &&
          r.workspace === value.workspace &&
          (r.state === "sending" || r.state === "sent")
      );
      if (!request) continue;
      request.state = "taken";
      request.delegation = delegation.id;
      request.cancelTimer();
      if (this.#view && request.workspace === this.#view.workspace)
        this.#view.took = true;
      this.#answer(request.id, true);
    }
    // First every request's words go with its Task, then steps show: no step repeats words of this same value.
    const delegated: [Request, VoiceCallDelegation][] = [];
    for (const request of this.#requests) {
      if (request.state === "over" || request.generation === undefined) continue;
      if (this.#onItsCall(request, value)) request.seen = true;
      // Its call ended, or another took its number (a value from before it was made is not its end): what was not over
      // never will be.
      else if (request.seen) {
        if (request.stopped !== null) {
          // If the stopped request never produced a taskId before its call ended, drop its pending record.
          const pending = this.#pendingCancels.get(request.id);
          if (pending && !pending.taskId) this.#pendingCancels.delete(request.id);
          this.#end(request);
        } else this.#fail(request, "not_taken");
        continue;
      }
      const delegation = this.#delegation(request);
      if (!delegation) {
        // A taken delegation disappearing from a complete snapshot of the same call converged/terminated.
        if (request.state === "taken" && this.#onItsCall(request, value)) {
          this.#end(request, true);
        }
        continue;
      }
      if (delegation.taskId) {
        this.#asked(delegation.taskId).add(request.text);
        if (request.stopped === null && isRunning(delegation)) {
          // An unstopped request is running this Task: advance its stop watermark to invalidate earlier stops.
          this.#advanceTaskMinStop(delegation.taskId, request.workspace);
        }
      }
      delegated.push([request, delegation]);
    }
    for (const [request, delegation] of delegated) {
      const step =
        request.stopped !== null
          ? null
          : this.#step(delegation, this.#words(request, delegation));
      if (step) this.#show(delegation.id, step, request.workspace);
      if (!isRunning(delegation)) this.#end(request);
    }
    this.#pruneAsked();
    this.#changed();
    void this.#cancelTasks();
  }

  #live(): VoiceCallValue | undefined {
    const call = this.#call;
    return call && call.phase !== "idle" ? call : undefined;
  }

  #liveVoice(): VoiceCallValue | undefined {
    const call = this.#live();
    return call && !call.textOnly ? call : undefined;
  }

  /**
   * `value` is the call `request` went on: its workspace and number, and no delegation of the request's id naming
   * another request (a core restarted with numbers from 1 again, in this workspace or another).
   */
  #onItsCall(request: Request, value: VoiceCallValue): boolean {
    return (
      value.generation === request.generation &&
      value.workspace === request.workspace &&
      !value.delegations.some(
        (d) => d.id === request.delegation && d.clientRequestId !== request.id
      )
    );
  }

  #delegation(request: Request): VoiceCallDelegation | undefined {
    const call = this.#call;
    if (!call || !request.delegation || !this.#onItsCall(request, call))
      return undefined;
    return call.delegations.find(
      (d) => d.id === request.delegation && d.clientRequestId === request.id
    );
  }

  /** The words of every request that came to `task` on this call. */
  #asked(task: string): Set<string> {
    let words = this.#tasks.asked.get(task);
    if (!words) this.#tasks.asked.set(task, (words = new Set()));
    return words;
  }

  /** What a step or title of `request`'s `delegation` may not repeat: its words, and those of its Task's requests. */
  #words(request: Request, delegation: VoiceCallDelegation): string[] {
    return [
      request.text,
      ...(delegation.taskId ? (this.#tasks.asked.get(delegation.taskId) ?? []) : []),
    ];
  }

  #runningOn(generation: number): boolean {
    return this.#requests.some(
      (r) => r.state !== "over" && r.generation === generation
    );
  }

  /**
   * Hangs up Quick CUA's own call `LINGER_MS` (unused: `UNUSED_LINGER_MS`, or at once with the overlay closed) after it
   * is idle: the wait starts once and is not started again by changes that leave it so.
   */
  #syncHangUp() {
    const own = this.#idleOwn();
    if (own === null || (!this.#usedOwn && !this.#overlayOpen)) {
      this.#cancelHangUp?.();
      this.#cancelHangUp = undefined;
      if (own !== null) void this.#hangUp(own);
      return;
    }
    if (this.#cancelHangUp) return;
    const wait = this.#usedOwn ? LINGER_MS : UNUSED_LINGER_MS;
    this.#cancelHangUp = this.#options.clock.setTimer(wait, () => {
      this.#cancelHangUp = undefined;
      if (this.#idleOwn() !== own) return this.#syncHangUp();
      void this.#hangUp(own);
    });
  }

  /** Quick CUA's own call, when it is up: its number and workspace, and text only (never the person's voice call). */
  #ownCall(): VoiceCallValue | undefined {
    const [own, call] = [this.#own, this.#live()];
    const same =
      call?.generation === own?.generation && call?.workspace === own?.workspace;
    return own && same && call?.textOnly ? call : undefined;
  }

  /** Quick CUA's own call, when nothing of it runs or waits to go, and once used, the overlay of its workspace is closed. */
  #idleOwn(): Own | null {
    const [call, own] = [this.#ownCall(), this.#own];
    return own &&
      call &&
      !(this.#usedOwn && this.#view && this.#view.workspace === own.workspace) &&
      !this.#runningOn(own.generation) &&
      !this.#requests.some((r) => r.state === "queued") &&
      !call.delegations.some((d) => this.#keeps(d))
      ? own
      : null;
  }

  /** Hangs up a text-only call Quick CUA made, only that one (the core checks); `forget`: it was its own call. */
  async #hangUp(own: Own, forget = true) {
    if (forget) this.#forgetOwn();
    const params = {
      generation: own.generation,
      textOnly: true,
      workspace: own.workspace,
    };
    await this.#options.call("voiceCall.end", params).catch(() => undefined);
  }

  /** A request went on Quick CUA's own call (perhaps before the call's start answered). */
  get #usedOwn(): boolean {
    return this.#used !== null && this.#used === this.#own?.generation;
  }

  #forgetOwn() {
    this.#own = null;
    this.#used = null;
    this.#cancelHangUp?.();
    this.#cancelHangUp = undefined;
  }

  /**
   * A delegation still keeps its call up: it runs, and its Task was never cancelled, or a request still running has
   * it (one whose stop cancelled the Task is over).
   */
  #keeps(delegation: VoiceCallDelegation): boolean {
    if (!isRunning(delegation)) return false;
    if (!delegation.taskId || !this.#tasks.cancelled.has(delegation.taskId))
      return true;
    return this.#requests.some(
      (r) => r.state === "taken" && this.#delegation(r)?.id === delegation.id
    );
  }

  // MARK: Requests' ends

  #notTaken(request: Request) {
    if (request.state === "sending") void this.#withdraw(request);
    this.#fail(request, "not_taken");
  }

  /** It failed: before the Router took it, the overlay hears why. */
  #fail(request: Request, failure: Failure) {
    if (request.state === "over") return;
    const taken = request.state === "taken";
    this.#end(request);
    if (!taken) this.#answer(request.id, false, failure);
  }

  /** It is over; the overlay hears it unless `quietly` (the caller tells it once with what else changed). */
  #end(request: Request, quietly = false) {
    if (request.state === "over") return;
    request.state = "over";
    request.cancelTimer();
    this.#requests = this.#requests.filter((r) => r !== request);
    this.#pruneAsked();
    if (!quietly) this.#changed();
  }

  #pruneAsked() {
    if (this.#tasks.asked.size === 0) return;
    const active = new Set<string>();
    for (const d of this.#call?.delegations ?? []) {
      if (d.taskId) active.add(d.taskId);
    }
    for (const r of this.#requests) {
      if (r.state === "over") continue;
      const taskId = this.#delegation(r)?.taskId;
      if (taskId) active.add(taskId);
    }
    for (const taskId of this.#tasks.asked.keys()) {
      if (!active.has(taskId)) this.#tasks.asked.delete(taskId);
    }
  }

  // MARK: The overlay

  /**
   * A delegation's latest step. The person's own words (`asked`, of every request of its Task) are never one: not
   * `started`, and not a summary or title that repeats them, as a server may (whole or cut short).
   */
  #step(delegation: VoiceCallDelegation, asked: string[]): QuickCuaStep | null {
    const locale = this.#locale();
    const said = [delegation.summary, delegation.taskTitle].find(
      (text): text is string =>
        Boolean(text) && !asked.some((words) => repeats(text ?? "", words))
    );
    const task = delegation.taskId ? { taskId: delegation.taskId } : {};
    switch (delegation.status) {
      case "started":
        return null;
      case "progress":
        return said ? { text: line(said), state: "working", ...task } : null;
      case "done":
        return {
          text: line(said ?? messages.quick_control_computer_done({}, locale)),
          state: "done",
          ...task,
        };
      case "failed":
        return {
          text: line(said ?? messages.quick_control_computer_failed({}, locale)),
          state: "failed",
          ...task,
        };
    }
  }

  /** A delegation's step, once per change of its words, state or Task. */
  #show(delegation: string, step: QuickCuaStep, workspace: string | undefined) {
    const view = this.#view;
    if (!view || view.workspace !== workspace) return;
    const key = JSON.stringify([step.text, step.state, step.taskId ?? null]);
    if (view.shown.get(delegation) === key) return;
    view.shown.set(delegation, key);
    this.#push(step, workspace);
  }

  /** A new step of `workspace`'s run, shown only there: an earlier working one is behind it now. */
  #push(step: QuickCuaStep, workspace: string | undefined) {
    const view = this.#view;
    if (!view || view.workspace !== workspace) return;
    const steps = view.steps.map((s) =>
      s.state === "working" ? { ...s, state: "past" as const } : s
    );
    view.steps = [...steps, step].slice(-MAX_STEPS);
  }

  /** The overlay's workspace's requests still running and not asked to stop. */
  #running(workspace: string | undefined): number {
    return this.#requests.filter(
      (r) => r.state !== "over" && r.stopped === null && r.workspace === workspace
    ).length;
  }

  /**
   * After any change: the hang-up follows, and the overlay hears its run when it changed (`force`: again). Once
   * nothing runs, the run ends on a last step: what the Router said, done once the person stopped it (`stop`), or that
   * it could not finish.
   */
  #changed(force = false) {
    this.#syncHangUp();
    const view = this.#view;
    if (!view) return;
    const running = this.#running(view.workspace);
    const last = view.steps.at(-1)?.state;
    const ended = last === "done" || last === "failed" || last === "stopped";
    if (running === 0 && !ended && (view.took || view.steps.length > 0))
      this.#push(
        {
          text: messages.quick_control_computer_failed({}, this.#locale()),
          state: "failed",
        },
        view.workspace
      );
    const taskTitle = this.#taskTitle(view.workspace);
    const status = {
      type: "cuaStatus" as const,
      steps: view.steps,
      running,
      epoch: view.epoch,
      ...(taskTitle ? { taskTitle } : {}),
    };
    const key = JSON.stringify(status);
    if (!force && key === this.#told) return;
    this.#told = key;
    this.#options.tell(status);
  }

  /**
   * The title of the Task the newest running request of `workspace` that has one runs as, from its delegation once it
   * names the Task: once that request is over or asked to stop, the one before it shows again. Never the words of a
   * request of that Task, whole or as their start.
   */
  #taskTitle(workspace: string | undefined): string | undefined {
    for (let i = this.#requests.length - 1; i >= 0; i--) {
      const request = this.#requests[i]!;
      if (
        request.state === "over" ||
        request.stopped !== null ||
        request.workspace !== workspace
      )
        continue;
      const delegation = this.#delegation(request);
      if (!delegation?.taskId) continue;
      const title = line(delegation.taskTitle ?? "", MAX_TITLE);
      if (
        title &&
        !this.#words(request, delegation).some((words) => repeats(title, words))
      )
        return title;
    }
    return undefined;
  }

  #answer(requestId: string, ok: boolean, failure?: Failure) {
    const locale = this.#locale();
    this.#options.tell({
      type: "result",
      requestId,
      ok,
      ...(failure === "unavailable"
        ? { message: messages.quick_control_computer_unavailable({}, locale) }
        : failure === "busy"
          ? { message: messages.quick_control_computer_busy({}, locale) }
          : failure === "moved"
            ? { message: messages.quick_control_computer_moved({}, locale) }
            : failure === "not_taken"
              ? { message: messages.quick_control_computer_not_taken({}, locale) }
              : {}),
    });
  }

  #locale() {
    return { locale: readMainLocale(this.#options.locale) };
  }
}

/**
 * Whether `text` is `asked` again, letter case, spacing and closing marks aside: whole, its start cut short with an
 * ellipsis (… or ...), or its start of at least `MIN_REPEAT` characters where a word ends: before a space or a mark,
 * or next to writing with no spaces between words (Chinese, Japanese, Thai…).
 */
function repeats(text: string, asked: string): boolean {
  const [said, words] = [text, asked].map((t) =>
    t.replace(/\s+/gu, " ").trim().toLowerCase()
  );
  if (!said || !words) return false;
  const cut = /^(.*?)\s*(?:…|\.\.\.)$/u.exec(said)?.[1];
  if (cut !== undefined) return cut.length > 0 && words.startsWith(cut);
  const [bare, whole] = [said, words].map((t) => t.replace(/[\s\p{P}]+$/u, ""));
  if (!bare || !whole) return said === words;
  if (bare === whole) return true;
  if ([...characters.segment(bare)].length < MIN_REPEAT || !whole.startsWith(bare))
    return false;
  const [before, after] = [
    [...bare].at(-1)!,
    String.fromCodePoint(whole.codePointAt(bare.length)!),
  ];
  return !/[\p{L}\p{N}]/u.test(after) || UNSPACED.test(before) || UNSPACED.test(after);
}

/** Writing with no spaces between its words. */
const UNSPACED =
  /[\p{Script=Han}\p{Script=Hiragana}\p{Script=Katakana}\p{Script=Thai}\p{Script=Lao}\p{Script=Khmer}\p{Script=Myanmar}]/u;

export function localWorkingText(
  app: LocalApp,
  locale: { locale: ReturnType<typeof readMainLocale> }
): string {
  if (!app.volume)
    return messages.quick_control_computer_opening({ app: app.name }, locale);
  const zh = locale.locale.toLowerCase().startsWith("zh");
  if (app.volume.kind === "mute") {
    return app.volume.muted
      ? zh
        ? "正在静音…"
        : "Muting…"
      : zh
        ? "正在取消静音…"
        : "Unmuting…";
  }
  return zh ? "正在调节音量…" : "Adjusting volume…";
}

export function localDoneText(
  app: LocalApp,
  locale: { locale: ReturnType<typeof readMainLocale> }
): string {
  if (!app.volume)
    return messages.quick_control_computer_opened({ app: app.name }, locale);
  const zh = locale.locale.toLowerCase().startsWith("zh");
  if (app.volume.kind === "mute") {
    return app.volume.muted ? (zh ? "已静音" : "Muted") : zh ? "已取消静音" : "Unmuted";
  }
  if (app.volume.kind === "set") {
    return zh ? `音量已调至 ${app.volume.percent}%` : `Volume ${app.volume.percent}%`;
  }
  return zh ? "音量已调节" : "Volume updated";
}

function cancelKey(session: number, workspace: string, task: string): string {
  return `${session}\u0000${workspace}\u0000${task}`;
}

function newTasks(generation: number | null) {
  return {
    for: generation,
    cancelling: new Map<string, Set<number>>(),
    cancelled: new Map<string, Set<number>>(),
    asked: new Map<string, Set<string>>(),
  };
}

function isRunning(delegation: VoiceCallDelegation): boolean {
  return delegation.status === "started" || delegation.status === "progress";
}

const characters = new Intl.Segmenter(undefined, { granularity: "grapheme" });

/**
 * One line, at most `max` characters, cut between whole characters as people see them (an emoji is never split), so
 * it is always well-formed for the helper's JSON.
 */
function line(text: string, max = MAX_STEP): string {
  // A lone half of a surrogate pair, from anywhere, becomes U+FFFD (paired halves are one code point, never Cs).
  const one = text
    .replace(/\p{Cs}/gu, "\uFFFD")
    .replace(/\s+/gu, " ")
    .trim();
  const parts = [...characters.segment(one)];
  if (parts.length <= max) return one;
  return `${parts
    .slice(0, max - 1)
    .map((part) => part.segment)
    .join("")
    .trimEnd()}…`;
}

function isTerminalTaskStatus(status: string): boolean {
  return (
    status === "completed" ||
    status === "cancelled" ||
    status === "failed" ||
    status === "archived"
  );
}

function isConflictError(error: unknown): boolean {
  if (!error || typeof error !== "object") return false;
  const e = error as { status?: unknown; code?: unknown };
  return e.status === 409 || e.code === "conflict";
}

function errorMessage(error: unknown): string {
  return error instanceof Error ? error.message : String(error);
}
