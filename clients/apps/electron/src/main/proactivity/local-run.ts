// REQ-GOV-05's local run domain on Main: the station's switches and remembered runtime and folder, as shown, for the
// current scope (account, workspace, this computer's device), and the commands that change them or run a draft here.
//
// This computer's station is the only authority: it lists the runtimes, keeps the switches and the choice per account,
// workspace and device, and decides a run without a dialog in the same step that records its confirmation. Main keeps
// a copy to show: every station answer carries the scope's whole state, which replaces the copy; Main never changes
// the copy itself, nor authorizes anything by it. A dialog and its form are the window's own: Main holds no sheet.
//
// Main sends a scope's requests to the station one at a time, in the order they were made (one queue per scope, kept
// across a window's leaving and coming back, so a write sent before is never overtaken by one sent after). A grant (a
// choice remembered, a switch turned on) names the station's revision of the scope as the window drew it; Main passes
// it on as it is, and the station refuses it if a grant or revoke came between, so a grant Main gave up on cannot land
// after a revoke. A run's grant and confirmation are sent only while its entry and its draft still stand, checked when
// their turn comes and again right before they are handed to the transport; a revoke is always sent. A command of
// another entry (`scopeEpoch`) is refused before anything is sent; an answer that comes after its entry ended still
// settles its queue and shows only in the copy of its own scope. The one-time `action_generation` never leaves Main.
import { randomBytes } from "node:crypto";
import type {
  LocalCliAccountSource,
  LocalCliChoice,
  LocalCliPreference,
  LocalCliRuntime,
  ProactiveLocalRunState,
} from "@comma/native-bridge";
import type { MainClock } from "../clock";

/** A switch as the station answers it: with whether its runtime could run here, and on whose account. */
export interface LocalCliStationPreference {
  runtime: LocalCliRuntime;
  enabled: boolean;
  available: boolean;
  account_source: LocalCliAccountSource | null;
  updated_at_ms: number;
}

/** A scope as the station keeps it: one account on one device of one workspace. */
export interface LocalCliWho {
  user_id: string;
  workspace_id: string;
  device_id: string;
}

/** Everything shown of a scope, as the station holds it after a request: every answer carries it. */
export interface LocalCliStationState {
  /** Every runtime the station knows, in its order. */
  preferences: LocalCliStationPreference[];
  /** The remembered choice while it holds (its switch on, its runtime able to run here, its directory there). */
  choice: { runtime: LocalCliRuntime; target_dir: string } | null;
  /** One more with every successful grant or revoke: what a grant names. */
  revision: number;
}

/** How a request goes out: `canSend` is asked again right before it is handed to the transport. */
export interface LocalCliSend {
  canSend?: () => boolean;
}

/**
 * This computer's station's local admin interface (systems/station/src/tasks/proactive-local-cli.ts): the single
 * authority of REQ-GOV-05's switches, choice and confirmations. Every answer is the scope's whole state. A refusal
 * rejects with an error whose `code` is the station's, and whose `state` is the scope's when the station said it.
 */
export interface LocalCliStationPort {
  state(who: LocalCliWho, send?: LocalCliSend): Promise<LocalCliStationState>;
  /** Turning on is a grant: it names `revision`. Turning off is a revoke. */
  setPreference(
    input: LocalCliWho & {
      runtime: LocalCliRuntime;
      enabled: boolean;
      revision?: number;
    },
    send?: LocalCliSend
  ): Promise<LocalCliStationState>;
  /** A grant: it names `revision`. */
  setChoice(
    input: LocalCliWho & {
      runtime: LocalCliRuntime;
      target_dir: string;
      revision: number;
    },
    send?: LocalCliSend
  ): Promise<LocalCliStationState>;
  /** A revoke. */
  clearChoice(input: LocalCliWho, send?: LocalCliSend): Promise<LocalCliStationState>;
  /**
   * One launch's confirmation; `remembered`: with the remembered choice, recorded only if the station holds that same
   * one now (else `confirmation_required`).
   */
  recordConfirmation(
    input: {
      action_generation: string;
      expires_at_ms: number;
      binding: LocalCliWho & { runtime: LocalCliRuntime; target_dir: string };
      remembered?: boolean;
    },
    send?: LocalCliSend
  ): Promise<LocalCliStationState>;
}

/** How long a confirmed local launch stays usable (the station keeps it no longer either). */
export const LOCAL_CLI_CONFIRMATION_MS = 15 * 60 * 1000;

/** At most this many requests wait for a scope's station: more are refused (`busy`). */
export const LOCAL_RUN_QUEUE_LIMIT = 8;

/** The current scope as Main knows it, with what a window discloses (who acts, in which workspace, on which Mac). */
export interface LocalRunScope {
  userId: string;
  userDisplay: string;
  workspaceId: string;
  workspaceName: string;
  deviceId: string;
  deviceName: string;
}

/** What a command names: the scope it was drawn from, and its entry (`scopeEpoch`). */
export interface LocalRunOrigin {
  workspaceId: string;
  deviceId: string;
  userId: string;
  scopeEpoch: number;
}

/** The draft the preview window shows, as Main's preview holds it. */
export interface LocalRunDraft {
  workspaceId: string;
  draftId: string;
  draftRev: number;
  mailKey: string;
  intentEpoch: string;
}

/** A Task on this computer, made by Main with the one-time confirmation the station just recorded. */
export interface LocalRunLaunch {
  draft: LocalRunDraft;
  deviceId: string;
  runtime: LocalCliRuntime;
  targetDir: string;
  actionGeneration: string;
}

export type LocalRunAnswer = { ok: boolean; errorCode?: string };

/** A folder chosen for the window's form, or why none. */
export type LocalRunPicked =
  | { ok: true; targetDir: string }
  | { ok: false; errorCode: string };

/**
 * A run of the shown draft here. `remembered`: with the remembered choice the window showed. `confirmed`: the
 * window's dialog's Run, a grant naming the `revision` it was drawn against.
 */
export type LocalRunRun = LocalRunOrigin & {
  draftId: string;
  draftRev: number;
  runtime: LocalCliRuntime;
  targetDir: string;
  mode: "remembered" | "confirmed";
  revision?: number | undefined;
};

export interface LocalRunDeps {
  clock: MainClock;
  station: LocalCliStationPort;
  /** The current scope, or undefined when there is no local run here. */
  scope: () => LocalRunScope | undefined;
  /** The draft the preview window shows now, or undefined. */
  previewDraft: () => LocalRunDraft | undefined;
  /**
   * Makes the draft's Task on this computer (Main's Apply with the station target). An answer `ok: false` with any
   * `errorCode` but `outcome_unknown` means this request certainly made no Task: the API call says it had no effect
   * (not handed to the transport, or the server's own 4xx refusal). It says nothing of earlier requests: the draft's
   * Task may already exist. Every other failure is `outcome_unknown`: this request may have made the Task, and the
   * station then starts it by the recorded confirmation.
   */
  launch: (launch: LocalRunLaunch) => Promise<LocalRunAnswer>;
  publish: (state: ProactiveLocalRunState) => void;
  chooseDirectory?: () => Promise<string | null>;
  /** A new one-time `action_generation` (`lcg_` and 32 random hex digits). */
  newActionGeneration?: () => string;
}

function preferenceOf(preference: LocalCliStationPreference): LocalCliPreference {
  return {
    runtime: preference.runtime,
    enabled: preference.enabled,
    available: preference.available,
    ...(preference.account_source === null
      ? {}
      : { accountSource: preference.account_source }),
    updatedAtMs: preference.updated_at_ms,
  };
}

/** A station refusal's code and the state it carried. */
function refusalOf(error: unknown): { code: string; state?: LocalCliStationState } {
  const { code, state } = (error ?? {}) as { code?: unknown; state?: unknown };
  return {
    code: typeof code === "string" ? code : "station_unavailable",
    ...(state && typeof state === "object"
      ? { state: state as LocalCliStationState }
      : {}),
  };
}

function keyOf(who: LocalCliWho) {
  return `${who.user_id}\u0000${who.workspace_id}\u0000${who.device_id}`;
}

function whoOf(scope: LocalRunScope): LocalCliWho {
  return {
    user_id: scope.userId,
    workspace_id: scope.workspaceId,
    device_id: scope.deviceId,
  };
}

/** `lcg_` and 128 random bits in hex: unguessable, used once. */
export function newActionGeneration() {
  return `lcg_${randomBytes(16).toString("hex")}`;
}

const ABORTED = { ok: false, errorCode: "aborted" } as const;

/** One scope's requests to the station, sent one at a time in order. */
interface ScopeQueue {
  tasks: (() => Promise<void>)[];
  running: boolean;
}

export class LocalRunDomain {
  readonly #deps: LocalRunDeps;
  readonly #queues = new Map<string, ScopeQueue>();
  #scope: LocalRunScope | undefined;
  /** Moves with every entry of a scope (`scopeEpoch`): a command of another entry is not this one's. */
  #generation = 0;
  /** The copy shown of the current scope, as the station's last answer about it said. */
  #status: "reading" | "ready" | "failed" = "reading";
  #preferences: LocalCliPreference[] = [];
  #choice: LocalCliChoice | null = null;
  /** The station's revision, from the same answer as `#preferences` and `#choice`: shown for grants to name. */
  #revision = 0;

  constructor(deps: LocalRunDeps) {
    this.#deps = deps;
  }

  /** The snapshot the renderer draws. */
  state(): ProactiveLocalRunState {
    const scope = this.#scope;
    if (!scope) return { scope: null };
    return {
      scope: { ...scope, scopeEpoch: this.#generation },
      status: this.#status,
      ...(this.#status === "ready"
        ? {
            preferences: this.#preferences.map((preference) => ({ ...preference })),
            choice: this.#choice ? { ...this.#choice } : null,
            revision: this.#revision,
          }
        : {}),
    };
  }

  #publish() {
    this.#deps.publish(this.state());
  }

  #isCurrent(who: LocalCliWho) {
    return !!this.#scope && keyOf(whoOf(this.#scope)) === keyOf(who);
  }

  /**
   * The account, workspace, device or flag may have changed: another entry starts with nothing shown, and reads the
   * station anew (behind whatever its scope still has on its way).
   */
  scopeChanged() {
    const next = this.#deps.scope();
    if (next && this.#scope && keyOf(whoOf(next)) === keyOf(whoOf(this.#scope))) {
      // The same scope: only its names may have changed.
      this.#scope = next;
      this.#publish();
      return;
    }
    if (!next && !this.#scope) return;
    this.#generation++;
    this.#scope = next;
    this.#status = "reading";
    this.#preferences = [];
    this.#choice = null;
    this.#revision = 0;
    this.#publish();
    if (next) void this.#read(whoOf(next)).catch(() => undefined);
  }

  /**
   * The one check of the domain, before anything is sent: the command's account, workspace, device and entry are the
   * current ones. What it names is never replaced by the current value.
   */
  #admit(
    origin: LocalRunOrigin
  ):
    | { scope: LocalRunScope; generation: number }
    | { errorCode: "stale_workspace" | "device_mismatch" } {
    const scope = this.#scope;
    if (
      !scope ||
      scope.workspaceId !== origin.workspaceId ||
      scope.userId !== origin.userId ||
      this.#generation !== origin.scopeEpoch
    )
      return { errorCode: "stale_workspace" };
    if (scope.deviceId !== origin.deviceId) return { errorCode: "device_mismatch" };
    return { scope, generation: this.#generation };
  }

  #current(generation: number) {
    return generation === this.#generation;
  }

  /** The station's state of `who`: the copy shown, if `who` is the current scope. */
  #show(who: LocalCliWho, state: LocalCliStationState) {
    if (!this.#isCurrent(who)) return;
    this.#status = "ready";
    this.#preferences = state.preferences.map(preferenceOf);
    this.#choice = state.choice
      ? { runtime: state.choice.runtime, targetDir: state.choice.target_dir }
      : null;
    this.#revision = state.revision;
    this.#publish();
  }

  /**
   * Sends one request of `who`'s scope after every one made before it has answered. An answer, a refusal too, shows
   * its state. `wanted`: what the request was for still stands; asked when its turn comes and again right before it is
   * handed to the transport, and not standing, it is not sent (`aborted`). A write that did not answer in time is
   * followed first by a read, so what shows is the station's again before anything else of the scope is sent.
   */
  #enqueue(
    who: LocalCliWho,
    request: (send: LocalCliSend) => Promise<LocalCliStationState>,
    write: boolean,
    wanted?: () => boolean
  ): Promise<void> {
    const key = keyOf(who);
    const queue = this.#queues.get(key) ?? { tasks: [], running: false };
    if (queue.tasks.length >= LOCAL_RUN_QUEUE_LIMIT)
      return Promise.reject(Object.assign(new Error("busy"), { code: "busy" }));
    this.#queues.set(key, queue);
    return new Promise<void>((resolve, reject) => {
      queue.tasks.push(async () => {
        if (wanted && !wanted()) {
          reject(Object.assign(new Error("aborted"), { code: "aborted" }));
          return;
        }
        try {
          this.#show(who, await request(wanted ? { canSend: wanted } : {}));
          resolve();
        } catch (error) {
          const refusal = refusalOf(error);
          if (refusal.state) this.#show(who, refusal.state);
          if (write && refusal.code === "station_unavailable")
            queue.tasks.unshift(() => this.#readNow(who));
          reject(error);
        }
      });
      void this.#pump(key, queue);
    });
  }

  async #pump(key: string, queue: ScopeQueue) {
    if (queue.running) return;
    queue.running = true;
    for (let task = queue.tasks.shift(); task; task = queue.tasks.shift()) await task();
    queue.running = false;
    if (this.#queues.get(key) === queue) this.#queues.delete(key);
  }

  #failed(who: LocalCliWho) {
    if (!this.#isCurrent(who)) return;
    this.#status = "failed";
    this.#publish();
  }

  /** Reads `who`'s state now (its queue's turn), and shows it; a read that fails says so. */
  async #readNow(who: LocalCliWho) {
    try {
      this.#show(who, await this.#deps.station.state(who));
    } catch (error) {
      const refusal = refusalOf(error);
      if (refusal.state) this.#show(who, refusal.state);
      else this.#failed(who);
    }
  }

  /** Reads the scope's state, in turn. */
  #read(who: LocalCliWho) {
    return this.#enqueue(
      who,
      (send) => this.#deps.station.state(who, send),
      false
    ).catch((error: unknown) => {
      this.#failed(who);
      throw error;
    });
  }

  /**
   * Runs one command for its scope: admitted first, then `step`; answers why not, or `aborted` when its entry ended
   * meanwhile.
   */
  async #command(
    origin: LocalRunOrigin,
    step: (who: LocalCliWho, scope: LocalRunScope, generation: number) => Promise<void>
  ): Promise<LocalRunAnswer> {
    const admitted = this.#admit(origin);
    if ("errorCode" in admitted) return { ok: false, errorCode: admitted.errorCode };
    const { scope, generation } = admitted;
    try {
      await step(whoOf(scope), scope, generation);
    } catch (error) {
      return this.#current(generation)
        ? { ok: false, errorCode: refusalOf(error).code }
        : ABORTED;
    }
    return this.#current(generation) ? { ok: true } : ABORTED;
  }

  /** Reads the switches and the remembered choice again (Settings opened, a draft opened in the preview). */
  refreshLocalRun(origin: LocalRunOrigin): Promise<LocalRunAnswer> {
    return this.#command(origin, (who) => this.#read(who));
  }

  /** Turning on names the revision the window drew, as it is; turning off is a revoke and is always sent. */
  setLocalCliPreference(
    input: LocalRunOrigin & {
      runtime: LocalCliRuntime;
      enabled: boolean;
      revision?: number | undefined;
    }
  ): Promise<LocalRunAnswer> {
    const { runtime, enabled, revision } = input;
    return this.#command(input, (who) =>
      this.#enqueue(
        who,
        (send) =>
          this.#deps.station.setPreference(
            {
              ...who,
              runtime,
              enabled,
              ...(enabled && revision !== undefined ? { revision } : {}),
            },
            send
          ),
        true
      )
    );
  }

  /** Settings' Save: remembers a runtime and folder, a grant against the revision the window drew. */
  saveLocalCliChoice(
    input: LocalRunOrigin & {
      runtime: LocalCliRuntime;
      targetDir: string;
      revision: number;
    }
  ): Promise<LocalRunAnswer> {
    return this.#command(input, (who, _scope, generation) =>
      this.#remember(who, input, input.revision, () => this.#current(generation))
    );
  }

  #remember(
    who: LocalCliWho,
    choice: LocalCliChoice,
    revision: number,
    wanted: () => boolean
  ) {
    return this.#enqueue(
      who,
      (send) =>
        this.#deps.station.setChoice(
          { ...who, runtime: choice.runtime, target_dir: choice.targetDir, revision },
          send
        ),
      true,
      wanted
    );
  }

  /** Settings' Forget: every later run asks again. */
  clearLocalCliChoice(input: LocalRunOrigin): Promise<LocalRunAnswer> {
    return this.#command(input, (who) =>
      this.#enqueue(who, (send) => this.#deps.station.clearChoice(who, send), true)
    );
  }

  /** The folder chooser, for the window's own form: the folder goes back to it, and nothing is kept or sent. */
  async pickTargetDirectory(input: LocalRunOrigin): Promise<LocalRunPicked> {
    const admitted = this.#admit(input);
    if ("errorCode" in admitted) return { ok: false, errorCode: admitted.errorCode };
    if (!this.#deps.chooseDirectory) return { ok: false, errorCode: "unavailable" };
    const path = await this.#deps.chooseDirectory();
    if (!this.#current(admitted.generation)) return ABORTED;
    return path === null
      ? { ok: false, errorCode: "canceled" }
      : { ok: true, targetDir: path };
  }

  /** The shown draft, if it is the one a command names. */
  #draftOf(origin: LocalRunOrigin, draftId: string, draftRev: number) {
    const shown = this.#deps.previewDraft();
    return shown &&
      shown.workspaceId === origin.workspaceId &&
      shown.draftId === draftId &&
      shown.draftRev === draftRev
      ? shown
      : undefined;
  }

  /**
   * Runs the shown draft's Task here (REQ-GOV-05). `remembered`: the station records this run's confirmation only if
   * it holds that same choice now, in the same step (else `confirmation_required`, and the window asks). `confirmed`:
   * the dialog's choice is remembered first, then this run confirmed. Either way the one-time generation stays in
   * Main, and a run whose entry ended or whose draft is no longer shown makes no Task (its confirmation is never used);
   * once recorded, what came after it in the queue (a Forget, a switch off) is for later runs.
   */
  async runOnThisMac(input: LocalRunRun): Promise<LocalRunAnswer> {
    const admitted = this.#admit(input);
    if ("errorCode" in admitted) return { ok: false, errorCode: admitted.errorCode };
    const { scope, generation } = admitted;
    const draft = this.#draftOf(input, input.draftId, input.draftRev);
    if (!draft) return { ok: false, errorCode: "stale_draft" };
    const { mode, revision } = input;
    if (mode === "confirmed" && revision === undefined)
      return { ok: false, errorCode: "revision_required" };
    const who = whoOf(scope);
    const choice = { runtime: input.runtime, targetDir: input.targetDir };
    const stands = () =>
      this.#current(generation) &&
      !!this.#draftOf(input, draft.draftId, draft.draftRev);
    const actionGeneration = (this.#deps.newActionGeneration ?? newActionGeneration)();
    try {
      if (mode === "confirmed" && revision !== undefined)
        await this.#remember(who, choice, revision, stands);
      if (!stands()) return ABORTED;
      await this.#enqueue(
        who,
        (send) =>
          this.#deps.station.recordConfirmation(
            {
              action_generation: actionGeneration,
              expires_at_ms: this.#deps.clock.now() + LOCAL_CLI_CONFIRMATION_MS,
              binding: {
                ...who,
                runtime: choice.runtime,
                target_dir: choice.targetDir,
              },
              ...(mode === "remembered" ? { remembered: true } : {}),
            },
            send
          ),
        true,
        stands
      );
    } catch (error) {
      return this.#current(generation)
        ? { ok: false, errorCode: refusalOf(error).code }
        : ABORTED;
    }
    if (!stands()) return ABORTED;
    return this.#deps.launch({
      draft,
      deviceId: scope.deviceId,
      runtime: choice.runtime,
      targetDir: choice.targetDir,
      actionGeneration,
    });
  }
}
