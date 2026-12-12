// REQ-GOV-05: the station owns preferences and confirmations. Serialize grants per scope and bind them to the displayed revision.
import { randomBytes } from "node:crypto";
import type {
  LocalCliAccountSource,
  LocalCliChoice,
  LocalCliPreference,
  LocalCliRuntime,
  ProactiveLocalRunState,
} from "@comma/native-bridge";
import type { MainClock } from "../clock";

export interface LocalCliStationPreference {
  runtime: LocalCliRuntime;
  enabled: boolean;
  available: boolean;
  account_source: LocalCliAccountSource | null;
  updated_at_ms: number;
}

export interface LocalCliWho {
  user_id: string;
  workspace_id: string;
  device_id: string;
}

export interface LocalCliStationState {
  preferences: LocalCliStationPreference[];
  choice: { runtime: LocalCliRuntime; target_dir: string } | null;
  revision: number;
}

// Check canSend immediately before transport, including after waiting in a queue.
export interface LocalCliSend {
  canSend?: () => boolean;
}

export interface LocalCliStationPort {
  state(who: LocalCliWho, send?: LocalCliSend): Promise<LocalCliStationState>;
  // Only grants require a revision. Always deliver revokes.
  setPreference(
    input: LocalCliWho & {
      runtime: LocalCliRuntime;
      enabled: boolean;
      revision?: number;
    },
    send?: LocalCliSend
  ): Promise<LocalCliStationState>;
  setChoice(
    input: LocalCliWho & {
      runtime: LocalCliRuntime;
      target_dir: string;
      revision: number;
    },
    send?: LocalCliSend
  ): Promise<LocalCliStationState>;
  clearChoice(input: LocalCliWho, send?: LocalCliSend): Promise<LocalCliStationState>;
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

export const LOCAL_CLI_CONFIRMATION_MS = 15 * 60 * 1000;

export const LOCAL_RUN_QUEUE_LIMIT = 8;

export interface LocalRunScope {
  userId: string;
  userDisplay: string;
  workspaceId: string;
  workspaceName: string;
  deviceId: string;
  deviceName: string;
}

export interface LocalRunOrigin {
  workspaceId: string;
  deviceId: string;
  userId: string;
  scopeEpoch: number;
}

export interface LocalRunDraft {
  workspaceId: string;
  draftId: string;
  draftRev: number;
  mailKey: string;
  intentEpoch: string;
}

export interface LocalRunLaunch {
  draft: LocalRunDraft;
  deviceId: string;
  runtime: LocalCliRuntime;
  targetDir: string;
  actionGeneration: string;
}

export type LocalRunAnswer = { ok: boolean; errorCode?: string };

export type LocalRunPicked =
  | { ok: true; targetDir: string }
  | { ok: false; errorCode: string };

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
  scope: () => LocalRunScope | undefined;
  previewDraft: () => LocalRunDraft | undefined;
  // Preserve outcome_unknown across account changes. The station may already be starting the Task.
  launch: (launch: LocalRunLaunch) => Promise<LocalRunAnswer>;
  publish: (state: ProactiveLocalRunState) => void;
  chooseDirectory?: () => Promise<string | null>;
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

export function newActionGeneration() {
  return `lcg_${randomBytes(16).toString("hex")}`;
}

const ABORTED = { ok: false, errorCode: "aborted" } as const;

interface ScopeQueue {
  tasks: (() => Promise<void>)[];
  running: boolean;
}

export class LocalRunDomain {
  readonly #deps: LocalRunDeps;
  readonly #queues = new Map<string, ScopeQueue>();
  #scope: LocalRunScope | undefined;
  // Re-entering the same account still invalidates the earlier generation.
  #generation = 0;
  #status: "reading" | "ready" | "failed" = "reading";
  #preferences: LocalCliPreference[] = [];
  #choice: LocalCliChoice | null = null;
  #revision = 0;

  constructor(deps: LocalRunDeps) {
    this.#deps = deps;
  }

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

  // Validate the scope the window displayed. Never substitute the current identity.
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

  // A failed write queues a fresh read before the next grant can use the revision.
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

  async #readNow(who: LocalCliWho) {
    try {
      this.#show(who, await this.#deps.station.state(who));
    } catch (error) {
      const refusal = refusalOf(error);
      if (refusal.state) this.#show(who, refusal.state);
      else this.#failed(who);
    }
  }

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

  refreshLocalRun(origin: LocalRunOrigin): Promise<LocalRunAnswer> {
    return this.#command(origin, (who) => this.#read(who));
  }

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

  clearLocalCliChoice(input: LocalRunOrigin): Promise<LocalRunAnswer> {
    return this.#command(input, (who) =>
      this.#enqueue(who, (send) => this.#deps.station.clearChoice(who, send), true)
    );
  }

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

  #draftOf(origin: LocalRunOrigin, draftId: string, draftRev: number) {
    const shown = this.#deps.previewDraft();
    return shown &&
      shown.workspaceId === origin.workspaceId &&
      shown.draftId === draftId &&
      shown.draftRev === draftRev
      ? shown
      : undefined;
  }

  // Confirm the displayed choice at the station and recheck both scope and preview before launch.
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
