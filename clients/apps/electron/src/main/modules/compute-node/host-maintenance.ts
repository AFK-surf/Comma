import { randomUUID } from "node:crypto";
import {
  access,
  chmod,
  lstat,
  mkdir,
  readFile,
  rename,
  rm,
  writeFile,
} from "node:fs/promises";
import { join } from "node:path";
import { DatabaseSync } from "node:sqlite";
import { z } from "zod";
import {
  hostMaintenanceInputSchema,
  hostMaintenanceRequestIdSchema,
  hostMaintenanceStateSchema,
  type HostMaintenanceInput,
  type HostMaintenanceState,
} from "@comma/native-bridge";
import { clockSleep, realMainClock, type MainClock } from "../../clock";
import { AgentVMMHostPreparation, type HostCommand } from "./host-preparation";
import {
  assertHelperContract,
  parseNativeReceipt,
  type NativeReceipt,
} from "./host-maintenance-protocol";
import { ComputeNodeCommandError } from "./command";
import publishedHost from "../../../../../../../.github/agent-vmm-host.json";
import type { LocalComputeOperator } from "./local-operator";

const localFailureSchema = z.enum([
  "prepare_failed",
  "maintenance_rejected",
  "outcome_unknown",
]);
const intentSchema = z.object({
  version: z.number().int().positive(),
  requestId: z.string().uuid(),
  action: z.enum(["update", "reinstall", "uninstall"]),
  dataPolicy: z.enum(["preserve", "reset"]),
  targetApp: z.string(),
  artifact: z.object({
    release_id: z.string(),
    path: z.string(),
    sha256: z.string(),
    size: z.number(),
  }),
  sourceApp: z.string().optional(),
  targetReleaseId: z.string().optional(),
  supersedesRequestId: hostMaintenanceRequestIdSchema.optional(),
  nativeConfirmed: z.literal(true).optional(),
  force: z.literal(true).optional(),
  failureCode: localFailureSchema.optional(),
  ownerBusy: z.literal(true).optional(),
  disposalRequestId: z.string().optional(),
  deadlineAt: z.number().optional(),
});
type Intent = z.infer<typeof intentSchema>;
const completedForceSchema = z.object({
  requestId: hostMaintenanceRequestIdSchema,
  supersededRequestIds: z.array(hostMaintenanceRequestIdSchema),
});
type LocalFailure = z.infer<typeof localFailureSchema>;
type ReceiptRead =
  | { kind: "receipt"; receipt: NativeReceipt }
  | { kind: "absent" }
  | { kind: "busy" }
  | { kind: "unreadable"; error: unknown; missingReader?: true };
const serviceReceiptSchema = z.object({
  action: z.string().min(1),
  requestId: hostMaintenanceRequestIdSchema,
  outcome: z.enum(["pending", "unknown", "failed", "succeeded", "superseded"]),
  retryable: z.boolean().optional(),
});
const APP_NAME = "Agent VMM Host.app";
const LIFECYCLE = join("Contents", "Helpers", "agent-vmm-lifecycle");
const RETRY_WINDOW_MS = 45 * 60_000;
const STOP_TERM_MS = 3_000,
  STOP_KILL_MS = 2_000,
  STOP_POLL_MS = 100;
/** The processes of this Mac that Main may observe and signal. Tests replace it. */
export interface HostProcessControl {
  /** The process ids whose executable is exactly `executable`. */
  find(executable: string): Promise<number[]>;
  /** Sends `signal` (0 only checks). Returns false when the process no longer exists. */
  signal(pid: number, signal: NodeJS.Signals | 0): boolean;
  sleep(ms: number): Promise<void>;
}

/** macOS process control: `ps` reports each executable path; only an exact path match is returned. */
export function systemProcessControl(run: HostCommand): HostProcessControl {
  return {
    async find(executable) {
      const output = await run(
        "/bin/ps",
        ["-axww", "-o", "pid=,comm="],
        undefined,
        5_000
      );
      const pids: number[] = [];
      for (const line of output.split("\n")) {
        const match = /^\s*(\d+) (.+)$/.exec(line);
        if (match && match[2] === executable && Number(match[1]) !== process.pid)
          pids.push(Number(match[1]));
      }
      return pids;
    },
    signal(pid, signal) {
      try {
        process.kill(pid, signal);
        return true;
      } catch (error) {
        if ((error as NodeJS.ErrnoException).code === "ESRCH") return false;
        throw error;
      }
    },
    // Waits for other processes to end: real time, which a test clock standing still does not hold.
    sleep: (ms) => clockSleep(realMainClock, ms),
  };
}

export class MaintenanceRecordUnreadableError extends Error {}
export class HostTargetOlderThanDataError extends Error {}
export class HostUninstalledError extends Error {}
export class HostRecoveryInterruptsWorkError extends Error {}

/** Main stores the user's confirmed request and frozen artifact. Native alone owns execution verdicts. */
export class LocalHostMaintenance {
  private executing: Promise<unknown> | undefined;
  private executingRequestId: string | undefined;
  private lastState: HostMaintenanceState | undefined;
  private readonly updateBlocked = new WeakSet<HostMaintenanceState>();
  /** The cleanup that an idle read started. A new request waits for it. */
  private tidying: Promise<void> | undefined;
  private readonly resetListeners = new Set<() => void | Promise<void>>();
  private readonly settledListeners = new Set<(state: HostMaintenanceState) => void>();
  /** The request whose success the listeners last heard, so each success is told once. */
  private settledRequestId: string | undefined;
  private retryRequestId: string | undefined;
  private cancel: (() => void) | undefined;
  private backoff = 0;
  private lastExecutionError:
    | { requestId: string; message: string; paused: boolean }
    | undefined;
  constructor(
    private readonly preparation: AgentVMMHostPreparation,
    private readonly journalDirectory: string,
    private readonly run: HostCommand,
    private readonly confirm?: (input: HostMaintenanceInput) => Promise<boolean>,
    private readonly localDisposals?: Pick<
      LocalComputeOperator,
      "currentDisposalRequest" | "supersedeAfterHostReset"
    >,
    private readonly processes: HostProcessControl = systemProcessControl(run),
    private readonly clock: MainClock = realMainClock,
    private readonly log?: (line: string) => void
  ) {}
  onHostReset(listener: () => void | Promise<void>) {
    this.resetListeners.add(listener);
    return () => {
      this.resetListeners.delete(listener);
    };
  }
  /** A request that this Main ran succeeded, on the first try or on a background retry. */
  onSettled(listener: (state: HostMaintenanceState) => void) {
    this.settledListeners.add(listener);
    return () => {
      this.settledListeners.delete(listener);
    };
  }
  private get journalPath() {
    return join(this.journalDirectory, "comma.json");
  }
  private get forcePath() {
    return join(this.journalDirectory, "comma.force.json");
  }
  private get completedForcePath() {
    return join(this.journalDirectory, "comma.force-completed.json");
  }
  private async completedForce() {
    return this.readJournal(this.completedForcePath, completedForceSchema).catch(
      () => undefined
    );
  }
  private async intent() {
    // Old Main processes can write comma.json from a snapshot they read before taking the lock.
    const forced = await this.readIntent(this.forcePath);
    const local = forced ?? (await this.readIntent(this.journalPath));
    if (!local) return undefined;
    const completed = await this.completedForce();
    if (forced && forced.requestId !== completed?.requestId) return forced;
    const regular = forced ? await this.readIntent(this.journalPath) : local;
    return regular && !completed?.supersededRequestIds.includes(regular.requestId)
      ? regular
      : undefined;
  }
  private async readJournal<T>(path: string, schema: z.ZodType<T>) {
    try {
      return schema.parse(JSON.parse(await readFile(path, "utf8")));
    } catch (error) {
      if ((error as NodeJS.ErrnoException).code === "ENOENT") return undefined;
      throw new MaintenanceRecordUnreadableError(
        "The saved maintenance request is unreadable.",
        { cause: error }
      );
    }
  }
  private readIntent(path: string) {
    return this.readJournal(
      path,
      intentSchema.refine((intent) =>
        path === this.forcePath
          ? intent.force &&
            intent.nativeConfirmed &&
            intent.action === "reinstall" &&
            intent.dataPolicy === "reset"
          : !intent.force
      )
    );
  }
  private async save(intent: Intent) {
    if (intent.version > 2)
      throw new Error("A newer Comma owns this maintenance request.");
    await this.writeJournal(intent.force ? this.forcePath : this.journalPath, {
      ...intent,
      version: 2,
    });
  }
  private async writeJournal(path: string, value: object) {
    await mkdir(this.journalDirectory, { recursive: true, mode: 0o700 });
    await writeFile(`${path}.tmp`, JSON.stringify(value), { mode: 0o600 });
    await rename(`${path}.tmp`, path);
  }
  private async readForConfirmedMaintenance(path: string, nativeConfirmed?: boolean) {
    try {
      return await this.readIntent(path);
    } catch (error) {
      if (!(error instanceof MaintenanceRecordUnreadableError) || !nativeConfirmed)
        throw error;
      const info = await lstat(path);
      if (!info.isFile()) throw error;
      await chmod(path, 0o600);
      const backup =
        path === this.journalPath
          ? "comma.unreadable.json"
          : "comma.force.unreadable.json";
      await rename(path, join(this.journalDirectory, backup));
      return undefined;
    }
  }
  private stagedHelper(intent: Intent) {
    if (intent.targetApp !== this.preparation.config.appPath) return undefined;
    if (intent.sourceApp === this.preparation.retainedApp)
      return join(intent.sourceApp, LIFECYCLE);
    const frozen = this.frozenHelper(intent.requestId);
    return intent.sourceApp && join(intent.sourceApp, LIFECYCLE) === frozen
      ? frozen
      : undefined;
  }
  private async readReceipt(
    intent?: Intent,
    requestId = intent?.requestId
  ): Promise<ReceiptRead> {
    const installed = this.preparation.config.lifecyclePath;
    const readers = new Set([
      ...(intent ? [this.stagedHelper(intent)] : []),
      join(this.preparation.retainedApp, LIFECYCLE),
      installed,
    ]);
    let lastMissing: unknown;
    for (const reader of readers) {
      if (!reader) continue;
      try {
        if (reader === installed) {
          const version = await this.run(
            reader,
            ["version", "--json"],
            undefined,
            5_000
          );
          assertHelperContract(JSON.parse(version));
        }
        const output = JSON.parse(
          await this.run(
            reader,
            ["maintenance-status", "--service-type", "auto"],
            JSON.stringify(requestId ? { requestId } : {}),
            5_000
          )
        );
        if (output === null) return { kind: "absent" };
        if (requestId && requestId !== output.requestId)
          throw new Error("Maintenance receipt belongs to another request.");
        // A service update shares the software action name but has no data policy.
        if (
          !["update", "reinstall", "uninstall"].includes(output.action) ||
          (output.action === "update" && output.dataPolicy === "")
        ) {
          assertHelperContract(output);
          const service = serviceReceiptSchema.parse(output);
          const unfinished =
            service.outcome === "pending" ||
            service.outcome === "unknown" ||
            (service.outcome === "failed" && service.retryable);
          if (
            unfinished &&
            ["update", "repair", "remove", "drain"].includes(service.action)
          )
            return { kind: "busy" };
          // Nonexclusive service operations do not occupy the Host maintenance lane.
          // Exact reads still require literal null as proof of absence.
          if (!requestId) return { kind: "absent" };
          throw new Error("The owner returned a service receipt.");
        }
        const receipt = parseNativeReceipt(output);
        if (
          intent?.force &&
          requestId === intent.requestId &&
          (receipt.force !== true ||
            receipt.action !== intent.action ||
            receipt.dataPolicy !== intent.dataPolicy ||
            receipt.targetApp !== intent.targetApp ||
            (intent.targetReleaseId &&
              receipt.targetReleaseId !== intent.targetReleaseId))
        )
          throw new Error("The owner returned a different force recovery request.");
        return { kind: "receipt", receipt };
      } catch (error) {
        if ((error as NodeJS.ErrnoException).code !== "ENOENT")
          return { kind: "unreadable", error };
        lastMissing = error;
      }
    }
    return { kind: "unreadable", error: lastMissing, missingReader: true };
  }
  private latest(intent?: Intent) {
    return this.readReceipt(intent, "");
  }
  private async obsolete(intent: Intent, result: ReceiptRead) {
    if (result.kind === "receipt") return result.receipt.outcome === "superseded";
    if (intent.force || result.kind !== "absent" || !intent.supersedesRequestId)
      return false;
    const predecessor = await this.readReceipt(intent, intent.supersedesRequestId);
    return (
      predecessor.kind === "absent" ||
      (predecessor.kind === "receipt" && settled(predecessor.receipt))
    );
  }
  async state(housekeeping = true): Promise<HostMaintenanceState> {
    const retry = this.cancel;
    let intent: Intent | undefined;
    let recordUnreadable = false;
    try {
      intent = await this.intent();
    } catch {
      recordUnreadable = true;
    }
    let installation: HostMaintenanceState["installation"] = "unreadable",
      installedReleaseId: string | undefined;
    try {
      await lstat(this.preparation.config.appPath);
      const output = JSON.parse(
        await this.run(
          this.preparation.config.lifecyclePath,
          ["version", "--json"],
          undefined,
          5_000
        )
      );
      if (typeof output.release_id === "string") {
        installedReleaseId = output.release_id;
        installation = "installed";
      }
    } catch (error) {
      if ((error as NodeJS.ErrnoException).code === "ENOENT")
        installation = "not_installed";
    }
    const exact = await this.readReceipt(intent);
    const running = !!intent && this.executingRequestId === intent.requestId;
    const obsolete = !!intent && !running && (await this.obsolete(intent, exact));
    const owner = !intent
      ? exact
      : obsolete || (exact.kind === "receipt" && settled(exact.receipt))
        ? await this.latest(intent)
        : undefined;
    const local = intent && !obsolete ? intent : undefined;
    const projected = obsolete ? owner : exact;
    const receipt =
      projected?.kind === "receipt" && projected.receipt.outcome !== "superseded"
        ? projected.receipt
        : undefined;
    const failure =
      this.lastExecutionError?.requestId === local?.requestId
        ? this.lastExecutionError
        : undefined;
    const expired = !!local?.deadlineAt && this.clock.now() >= local.deadlineAt;
    const failureCode =
      local?.failureCode ??
      (local &&
      !local.ownerBusy &&
      !expired &&
      !running &&
      receiptUnavailable(local, exact)
        ? "outcome_unknown"
        : undefined);
    const needsConfirmation = !!local && requiresNativeConfirmation(local, exact);
    const paused =
      !running &&
      (expired || pausesDispatch(failureCode) || failure?.paused || needsConfirmation);
    if (housekeeping && !this.executing && !recordUnreadable) {
      if (
        retry === this.cancel &&
        (obsolete ||
          (local &&
            !running &&
            !receipt &&
            (expired || pausesDispatch(local.failureCode))))
      )
        this.stopRetry(intent?.requestId);
      if (obsolete || (owner && ownerIdle(owner)))
        await this.tidy(intent, installation === "installed");
    }
    const operation =
      receipt && !needsConfirmation && (!running || receipt.outcome === "pending")
        ? this.project(receipt, local?.requestId === receipt.requestId)
        : local
          ? {
              requestId: local.requestId,
              action: local.action,
              dataPolicy: local.dataPolicy,
              canResume: !needsConfirmation,
              phase: paused ? "failed" : "preparing",
              outcome: paused ? "failed" : "pending",
              ...(paused ? { failedPhase: "preparing" } : {}),
              ...(failure ? { problem: failure.message } : {}),
              ...(needsConfirmation
                ? { failureCode: "confirmation_required" }
                : failureCode
                  ? { failureCode }
                  : {}),
            }
          : undefined;
    const state = hostMaintenanceStateSchema.parse({
      installation,
      installedReleaseId,
      selectedReleaseId:
        !this.preparation.config.sourcePath &&
        !this.preparation.config.downloadUrlOverride
          ? publishedHost.release_id
          : undefined,
      updateAvailable:
        !this.preparation.config.sourcePath &&
        !this.preparation.config.downloadUrlOverride &&
        installation === "installed" &&
        installedReleaseId !== publishedHost.release_id,
      ...(operation ? { operation } : {}),
      ...(recordUnreadable ? { recordUnreadable: true } : {}),
      ...(local?.nativeConfirmed &&
      !local.force &&
      destructive(local) &&
      !running &&
      !receipt &&
      pausesDispatch(local.failureCode)
        ? { forceRecoveryRecommended: true }
        : {}),
      ...(running && !receipt
        ? { preparationPhase: this.preparation.state().phase }
        : {}),
    });
    if (recordUnreadable || !owner || !ownerIdle(owner)) this.updateBlocked.add(state);
    this.lastState = state;
    return state;
  }
  canAutoUpdate(state: HostMaintenanceState) {
    return !this.executing && !this.updateBlocked.has(state);
  }
  private project(
    receipt: NativeReceipt,
    canResume: boolean
  ): NonNullable<HostMaintenanceState["operation"]> {
    const phase = phaseOfStage(receipt.stage);
    return {
      requestId: receipt.requestId,
      canResume,
      action: receipt.action,
      dataPolicy: receipt.dataPolicy,
      phase:
        receipt.outcome === "succeeded"
          ? "completed"
          : receipt.outcome === "failed"
            ? "failed"
            : phase,
      outcome: receipt.outcome === "superseded" ? "failed" : receipt.outcome,
      ...(receipt.outcome === "failed" ? { failedPhase: phase } : {}),
      ...(receipt.failureMessage
        ? { problem: receipt.failureMessage.slice(0, 2000) }
        : {}),
      ...(receipt.failureCode === "host_start_failed" ||
      receipt.failureCode === "target_older_than_data"
        ? { failureCode: receipt.failureCode }
        : {}),
    };
  }
  automaticUpdate() {
    return this.beginConfirmed(
      { action: "update", dataPolicy: "preserve" },
      {
        automatic: true,
      }
    );
  }
  async continuePending(_workActive: () => boolean = () => false, expected?: Intent) {
    if (this.executing) return true;
    const observed = expected ?? (await this.intent());
    if (!observed) return false;
    return this.exclusive(async () => {
      const intent = await this.intent();
      if (!sameIntent(intent, observed)) return false;
      const result = await this.readReceipt(intent);
      if (
        intent.force &&
        result.kind === "receipt" &&
        result.receipt.outcome === "succeeded"
      ) {
        await this.finish(intent, result.receipt);
        return true;
      }
      if (!this.withinRetryWindow(intent)) return false;
      if (await this.obsolete(intent, result)) {
        this.stopRetry(intent.requestId);
        return false;
      }
      if (result.kind === "receipt" && settled(result.receipt)) return false;
      if (await this.pauseForConfirmation(intent, result)) return false;
      if (
        (result.kind === "busy" && !intent.force) ||
        (await this.pauseUnreadable(intent, result))
      )
        return false;
      await this.execute(intent);
      return true;
    });
  }
  async maintain(
    input: HostMaintenanceInput,
    onAccepted?: () => Promise<void>
  ): Promise<HostMaintenanceState> {
    input = hostMaintenanceInputSchema.parse(input);
    if (!this.confirm || !(await this.confirm(input)))
      return this.lastState ?? this.state(false);

    return this.beginConfirmed(input, {
      nativeConfirmed: destructive(input),
      ...(onAccepted ? { onAccepted } : {}),
    });
  }
  /** Setup may continue this owner's confirmed request; only an explicit interaction may confirm a new one. */
  async prepareForSetup(explicit: boolean, requireCurrent: () => void) {
    if (this.executing) return this.state();
    const observed = await this.intent();
    const result = await this.exclusive(async () => {
      const intent = await this.intent();
      if (!sameIntent(intent, observed)) return undefined;
      if (!intent) return "confirm" as const;
      const receipt = await this.readReceipt(intent);
      if (await this.obsolete(intent, receipt)) {
        this.stopRetry(intent.requestId);
        return "confirm" as const;
      }
      if (receipt.kind === "receipt" && settled(receipt.receipt))
        return "confirm" as const;
      if (await this.pauseForConfirmation(intent, receipt)) return undefined;
      if (receipt.kind === "busy") return undefined;
      if (intent.action !== "reinstall" || intent.dataPolicy !== "preserve")
        return undefined;
      requireCurrent();
      if (explicit) return this.restart(intent, requireCurrent);
      if (
        !this.withinRetryWindow(intent) ||
        (await this.pauseUnreadable(intent, receipt))
      )
        return undefined;
      return this.execute(intent, false, requireCurrent);
    });
    if (result !== "confirm") return result;
    if (!explicit) return undefined;
    const input: HostMaintenanceInput = { action: "reinstall", dataPolicy: "preserve" };
    if (!this.confirm || !(await this.confirm(input))) return undefined;
    requireCurrent();
    return this.beginConfirmed(input, { requireCurrent });
  }
  private async activeReceipt(result: ReceiptRead, reader?: Intent) {
    if (
      result.kind !== "receipt" ||
      settled(result.receipt) ||
      result.receipt.targetApp !== this.preparation.config.appPath
    )
      return undefined;
    // A latest read locates the candidate. Only an exact read can freeze its ID.
    const exact = await this.readReceipt(reader, result.receipt.requestId);
    if (
      exact.kind === "receipt" &&
      !settled(exact.receipt) &&
      exact.receipt.targetApp === this.preparation.config.appPath
    )
      return exact.receipt;
    return undefined;
  }
  private async beginConfirmed(
    input: HostMaintenanceInput,
    options: {
      requireCurrent?: () => void;
      onAccepted?: () => Promise<void>;
      automatic?: boolean;
      nativeConfirmed?: boolean;
    } = {}
  ) {
    const { requireCurrent, onAccepted, automatic, nativeConfirmed } = options;
    const work = this.executing;
    if (work && destructive(input)) {
      const previous = await this.intent();
      if (previous && this.executingRequestId === previous.requestId) {
        const active = await this.activeReceipt(
          await this.readReceipt(previous),
          previous
        );
        if (active && this.executing === work)
          await this.stopExecutor(
            active.requestId,
            previous.sourceApp === this.preparation.retainedApp
          );
      }
      await Promise.race([work, clockSleep(this.clock, 10_000)]);
      if (this.executing)
        throw new Error("The previous maintenance call did not stop.");
    }
    return this.exclusive(async () => {
      requireCurrent?.();
      const savedForce = await this.readForConfirmedMaintenance(
        this.forcePath,
        nativeConfirmed
      );
      const savedRegular = await this.readForConfirmedMaintenance(
        this.journalPath,
        nativeConfirmed
      );
      const completed = await this.completedForce();
      const forced =
        savedForce?.requestId !== completed?.requestId ? savedForce : undefined;
      const regular =
        savedRegular &&
        !completed?.supersededRequestIds.includes(savedRegular.requestId)
          ? savedRegular
          : undefined;
      const previous = forced ?? regular;
      const exact = await this.readReceipt(previous);
      const obsolete = !!previous && (await this.obsolete(previous, exact));
      const receipt = exact.kind === "receipt" ? exact.receipt : undefined;
      const owner = !previous
        ? exact
        : obsolete || exact.kind === "absent" || settled(receipt)
          ? await this.latest(previous)
          : undefined;
      if (
        automatic &&
        (!owner ||
          !ownerIdle(owner) ||
          (previous && !obsolete && receipt?.outcome !== "succeeded"))
      )
        return this.state(false);
      if (
        previous &&
        !obsolete &&
        !settled(receipt) &&
        (requireCurrent ||
          (receipt?.outcome === "failed" &&
            receipt.retryable &&
            previous.artifact.release_id === publishedHost.release_id))
      ) {
        if (
          previous.action !== input.action ||
          previous.dataPolicy !== input.dataPolicy ||
          !!previous.force !== !!input.force
        ) {
          if (requireCurrent) return this.state();
        } else {
          if (nativeConfirmed) previous.nativeConfirmed = true;
          await onAccepted?.();
          return this.restart(previous, requireCurrent);
        }
      }
      const intent: Intent = {
        version: 2,
        requestId: randomUUID(),
        action: input.action,
        dataPolicy: input.dataPolicy,
        ...(input.force ? { force: true } : {}),
        artifact: publishedHost,
        targetApp: this.preparation.config.appPath,
        deadlineAt: this.clock.now() + RETRY_WINDOW_MS,
      };
      if (nativeConfirmed) intent.nativeConfirmed = true;
      const knownOwner = owner ?? exact;
      const active = intent.force
        ? undefined
        : await this.activeReceipt(knownOwner, previous);
      if (intent.force) {
        intent.supersedesRequestId =
          regular?.requestId ??
          forced?.requestId ??
          (knownOwner.kind === "receipt" ? knownOwner.receipt.requestId : undefined);
      } else if (active) {
        intent.supersedesRequestId = active.requestId;
        await this.stopExecutor(
          active.requestId,
          previous?.requestId === active.requestId &&
            previous.sourceApp === this.preparation.retainedApp
        );
      }
      if (input.dataPolicy === "reset") {
        const disposal = await this.localDisposals?.currentDisposalRequest();
        if (disposal) intent.disposalRequestId = disposal;
      }
      requireCurrent?.();
      await this.save(intent);
      if (!intent.force && savedForce) await rm(this.forcePath, { force: true });
      this.stopRetry();
      this.backoff = 0;
      await onAccepted?.();
      return this.execute(intent, false, requireCurrent, previous);
    });
  }
  resume(
    requestId: string,
    _workActive: () => boolean = () => false,
    _interactive = true,
    requireCurrent: () => void = () => {}
  ) {
    return this.exclusive(async () => {
      const intent = await this.intent();
      if (!intent || intent.requestId !== requestId)
        throw new Error("The original maintenance confirmation is unavailable.");
      const receipt = await this.readReceipt(intent);
      if (await this.obsolete(intent, receipt)) {
        this.stopRetry(requestId);
        return this.state();
      }
      if (await this.pauseForConfirmation(intent, receipt)) return this.state();
      return this.restart(intent, requireCurrent);
    });
  }
  private async restart(intent: Intent, requireCurrent?: () => void) {
    requireCurrent?.();
    intent.deadlineAt = this.clock.now() + RETRY_WINDOW_MS;
    delete intent.failureCode;
    delete intent.ownerBusy;
    if (this.lastExecutionError?.requestId === intent.requestId)
      this.lastExecutionError = undefined;
    await this.save(intent);
    this.stopRetry(intent.requestId);
    this.backoff = 0;
    return this.execute(intent, true, requireCurrent);
  }
  private withinRetryWindow(intent: Intent) {
    return (
      !!intent.deadlineAt &&
      this.clock.now() < intent.deadlineAt &&
      !(
        this.lastExecutionError?.requestId === intent.requestId &&
        this.lastExecutionError.paused
      )
    );
  }
  private stopRetry(requestId?: string) {
    if (requestId && requestId !== this.retryRequestId) return;
    this.cancel?.();
    this.cancel = undefined;
    this.retryRequestId = undefined;
  }
  private async pauseUnreadable(intent: Intent, result: ReceiptRead) {
    if (intent.force || intent.ownerBusy || !receiptUnavailable(intent, result))
      return false;
    this.stopRetry(intent.requestId);
    this.lastExecutionError = {
      requestId: intent.requestId,
      message: "The maintenance result could not be confirmed.",
      paused: true,
    };
    await this.pauseWindow(intent, "outcome_unknown");
    return true;
  }
  private async pauseForConfirmation(intent: Intent, result: ReceiptRead) {
    if (!requiresNativeConfirmation(intent, result)) return false;
    this.stopRetry(intent.requestId);
    if (!intent.deadlineAt || this.clock.now() < intent.deadlineAt)
      await this.pauseWindow(intent);
    return true;
  }
  private async pauseWindow(intent: Intent, failureCode?: LocalFailure) {
    // A restart must not re-arm an automatically paused request.
    const saved = await this.intent();
    if (!sameIntent(saved, intent)) return;
    saved.deadlineAt = this.clock.now();
    saved.failureCode = failureCode;
    saved.ownerBusy = intent.ownerBusy;
    await this.save(saved);
    intent.deadlineAt = saved.deadlineAt;
  }
  // Native retains the authoritative receipt. No renderer action may erase it to imply absence.
  async resetRecord() {
    return false;
  }
  private async execute(
    intent: Intent,
    explicit = false,
    requireCurrent?: () => void,
    previous?: Intent
  ): Promise<HostMaintenanceState> {
    const before = await this.readReceipt(intent);
    if (
      (await this.obsolete(intent, before)) ||
      (before.kind === "receipt" && settled(before.receipt))
    ) {
      this.stopRetry(intent.requestId);
      if (
        intent.force &&
        before.kind === "receipt" &&
        before.receipt.outcome === "succeeded"
      )
        return this.finish(intent, before.receipt);
      return this.state();
    }
    if (await this.pauseForConfirmation(intent, before)) return this.state();
    if (before.kind === "busy" && !intent.force) return this.state();
    if (intent.force && before.kind === "absent") {
      // An older Main can replace its record before the first native admission.
      // After acceptance the native receipt freezes this predecessor.
      const regular = await this.readIntent(this.journalPath).catch(() => undefined);
      if (
        regular &&
        !(await this.completedForce())?.supersededRequestIds.includes(regular.requestId)
      )
        intent.supersedesRequestId = regular.requestId;
    }
    if (
      intent.action === "uninstall" &&
      !this.preparation.config.sourcePath &&
      !this.preparation.config.downloadUrlOverride &&
      intent.artifact.release_id !== publishedHost.release_id
    ) {
      intent.artifact = publishedHost;
      await this.save(intent);
    }
    if (this.lastExecutionError?.requestId === intent.requestId)
      this.lastExecutionError = undefined;
    let executionError: { message: string; error: unknown } | undefined;
    let dispatched = false;
    this.executingRequestId = intent.requestId;
    try {
      const consume = async (staged: {
        sourceApp: string;
        targetReleaseId: string;
      }) => {
        requireCurrent?.();
        // An uninstall installs no artifact: any helper that native accepts may continue it.
        if (
          intent.action !== "uninstall" &&
          ((intent.sourceApp && intent.sourceApp !== staged.sourceApp) ||
            (intent.force &&
              intent.targetReleaseId &&
              intent.targetReleaseId !== staged.targetReleaseId))
        )
          throw new Error("The confirmed maintenance artifact changed.");
        Object.assign(intent, staged);
        await this.save(intent);
        const helper = this.stagedHelper(intent);
        if (!helper)
          throw new Error("The confirmed maintenance helper path is invalid.");
        await access(helper);
        if (destructive(intent) && !intent.nativeConfirmed) {
          const current = await this.readReceipt(intent);
          if (await this.pauseForConfirmation(intent, current)) return;
          if (current.kind === "receipt" && settled(current.receipt)) return;
        }
        requireCurrent?.();
        dispatched = true;
        await this.run(
          helper,
          ["host-maintain", "--service-type", "auto"],
          JSON.stringify({
            version: 1,
            requestId: intent.requestId,
            action: intent.action,
            dataPolicy: intent.dataPolicy,
            targetApp: intent.targetApp,
            ...(intent.supersedesRequestId
              ? { supersedesRequestId: intent.supersedesRequestId }
              : {}),
            ...(intent.action !== "uninstall"
              ? {
                  sourceApp: intent.sourceApp,
                  targetReleaseId: intent.targetReleaseId,
                }
              : {}),
            confirmSharedHost: true,
            ...(intent.force ? { force: true } : {}),
            ...(explicit ? { continue: true } : {}),
            ...(intent.dataPolicy === "reset" ? { confirmDataDeletion: true } : {}),
          }),
          15 * 60_000
        );
      };
      if (
        intent.action !== "uninstall" ||
        !(await this.preparation.stageUninstall(() => {}, consume, intent.artifact))
      )
        await this.preparation.stageMaintenance(
          intent.requestId,
          () => {},
          intent.artifact,
          consume
        );
    } catch (error) {
      executionError = {
        message: formatMaintenanceError(error),
        error,
      };
      this.log?.(
        `host maintenance ${intent.action} (${intent.dataPolicy}) failed: ${executionError.message}`
      );
    } finally {
      this.executingRequestId = undefined;
    }
    const read = await this.readReceipt(intent);
    const receipt = read.kind === "receipt" ? read.receipt : undefined;
    const obsolete = await this.obsolete(intent, read);
    const error = executionError?.error;
    const ownerBusy =
      error instanceof ComputeNodeCommandError && error.native?.code === "owner_busy";
    const failureCode =
      receipt || ownerBusy ? undefined : localFailure(intent, read, error, dispatched);
    const paused = pausesDispatch(failureCode);
    if (!receipt && executionError) {
      this.lastExecutionError = {
        requestId: intent.requestId,
        message: executionError.message,
        paused,
      };
    }
    if (
      !obsolete &&
      (intent.failureCode !== failureCode || !!intent.ownerBusy !== ownerBusy || paused)
    ) {
      intent.ownerBusy = ownerBusy ? true : undefined;
      if (paused) await this.pauseWindow(intent, failureCode);
      else {
        intent.failureCode = failureCode;
        await this.save(intent);
      }
    }
    if (
      obsolete ||
      (settled(receipt) && !(intent.force && receipt?.outcome === "succeeded"))
    ) {
      const owner = await this.latest(intent);
      await this.settle(
        intent.requestId,
        true,
        obsolete || !ownerIdle(owner),
        intent
      ).catch(() => undefined);
    }
    if (receipt && !obsolete && previous && previous.requestId !== intent.requestId) {
      const prior = await this.readReceipt(intent, previous.requestId);
      if (
        (await this.obsolete(previous, prior)) ||
        (prior.kind === "receipt" && settled(prior.receipt))
      )
        await this.preparation
          .cleanupMaintenanceRequest(previous.requestId)
          .catch(() => undefined);
    }
    if (receipt?.outcome === "succeeded") return this.finish(intent, receipt);
    this.stopRetry(intent.requestId);
    if (!paused && !obsolete && !settled(receipt) && this.withinRetryWindow(intent)) {
      this.retryRequestId = intent.requestId;
      const cancel = this.clock.setTimer(
        Math.min(30_000, 1_000 * 2 ** Math.min(this.backoff++, 5)),
        () => {
          if (this.cancel !== cancel) return;
          this.stopRetry(intent.requestId);
          void this.continuePending(undefined, intent).catch(() => undefined);
        }
      );
      this.cancel = cancel;
    }
    return this.state();
  }
  private async finish(intent: Intent, receipt: NativeReceipt) {
    this.stopRetry(intent.requestId);
    if (
      receipt.dataPolicy === "reset" &&
      intent.dataPolicy === "reset" &&
      receipt.action === intent.action &&
      receipt.requestId === intent.requestId &&
      (!intent.force || receipt.force === true)
    ) {
      if (intent.disposalRequestId)
        await this.localDisposals?.supersedeAfterHostReset(
          intent.disposalRequestId,
          intent.requestId
        );
      const notifications = [...this.resetListeners].map(async (listener) =>
        listener()
      );
      if (intent.force) await Promise.all(notifications);
      else await Promise.allSettled(notifications);
    }
    if (intent.force) {
      const owner = await this.latest(intent);
      await this.settle(intent.requestId, true, !ownerIdle(owner), intent).catch(
        () => undefined
      );
    }
    const current = await this.state(false);
    const state = intent.force
      ? { ...current, operation: this.project(receipt, false) }
      : current;
    if (
      state.operation?.requestId === intent.requestId &&
      intent.requestId !== this.settledRequestId
    ) {
      this.settledRequestId = intent.requestId;
      for (const listener of this.settledListeners) listener(state);
    }
    if (intent.force && receipt.force === true) {
      // Keep the exact IDs from the verified completion. An old Main can write one
      // back after this lock is released, even if native never had a receipt for it.
      const completed = await this.completedForce();
      const superseded = new Set(completed?.supersededRequestIds);
      for (const id of [
        receipt.supersedesRequestId,
        receipt.displacedActiveRequestId,
      ]) {
        if (!id) continue;
        superseded.add(id);
      }
      const supersededRequestIds = [...superseded];
      await this.writeJournal(this.completedForcePath, {
        requestId: intent.requestId,
        supersededRequestIds,
      });
      const previous = await this.readIntent(this.journalPath).catch(() => undefined);
      if (previous && supersededRequestIds.includes(previous.requestId))
        await rm(this.journalPath, { force: true });
      await rm(this.forcePath, { force: true });
    }
    return state;
  }
  /**
   * Keeps the helper of a settled request outside its bundle, then removes the bundles and, with `prepared`, the
   * download cache. Runs under the maintenance lock. It saves no record that native removed with a data reset.
   */
  private async settle(
    requestId: string | undefined,
    prepared: boolean,
    requestOnly: boolean,
    staged?: Intent
  ) {
    const intent = await this.intent();
    if (intent && intent.requestId !== requestId) return;
    const source = intent ?? staged;
    const helper = source && this.stagedHelper(source);
    if (
      helper &&
      source?.sourceApp !== this.preparation.retainedApp &&
      (await access(helper).then(
        () => true,
        (error: NodeJS.ErrnoException) => {
          if (error.code === "ENOENT") return false;
          throw error;
        }
      ))
    ) {
      if (!(await this.preparation.retainHelper(helper))) return;
      if (intent) {
        intent.sourceApp = this.preparation.retainedApp;
        await this.save(intent);
      }
    }
    if (requestOnly && requestId)
      await this.preparation.cleanupMaintenanceRequest(requestId);
    else if (!requestOnly)
      await this.preparation.cleanupMaintenance(undefined, prepared);
  }
  /** Rechecks the request and owner while holding the same lock as writers. */
  private async tidy(read: Intent | undefined, installed: boolean) {
    if (this.tidying || this.executing) return;
    this.tidying = (async () => {
      let lock: DatabaseSync | undefined;
      try {
        if (!(await this.preparation.maintenanceLeftovers(undefined, installed)).length)
          return;
        await mkdir(this.journalDirectory, { recursive: true, mode: 0o700 });
        lock = new DatabaseSync(join(this.journalDirectory, "comma.sqlite"));
        lock.exec("BEGIN IMMEDIATE");
        const intent = await this.intent();
        if (!sameIntent(intent, read)) return;
        const exact = await this.readReceipt(intent);
        const obsolete = !!intent && (await this.obsolete(intent, exact));
        if (
          intent &&
          !obsolete &&
          !(exact.kind === "receipt" && settled(exact.receipt))
        )
          return;
        const owner = intent ? await this.latest(intent) : exact;
        if (!intent && !ownerIdle(owner)) return;
        await this.settle(intent?.requestId, installed, obsolete || !ownerIdle(owner));
      } catch {
        /* Cleanup never changes what the read reports. */
      } finally {
        lock?.close();
      }
    })();
    try {
      await this.tidying;
    } finally {
      this.tidying = undefined;
    }
  }
  private async exclusive<T>(action: () => Promise<T>): Promise<T> {
    while (this.tidying) await this.tidying;
    if (this.executing) throw new Error("Local maintenance is already running.");
    const work = (async () => {
      await mkdir(this.journalDirectory, { recursive: true, mode: 0o700 });
      const lock = new DatabaseSync(join(this.journalDirectory, "comma.sqlite"));
      try {
        lock.exec("BEGIN IMMEDIATE");
        return await action();
      } finally {
        lock.close();
      }
    })();
    this.executing = work;
    try {
      return await work;
    } finally {
      if (this.executing === work) this.executing = undefined;
    }
  }
  private frozenHelper(requestId: string) {
    return join(
      this.preparation.config.directory,
      `.maintenance-${requestId}`,
      APP_NAME,
      LIFECYCLE
    );
  }
  /** Stops the executor of `requestId`; `retained`: it runs from the retained helper rather than its own bundle. */
  private async stopExecutor(requestId: string, retained = false) {
    if (!hostMaintenanceRequestIdSchema.safeParse(requestId).success) return;
    let pids = await this.processes.find(this.frozenHelper(requestId));
    if (retained)
      pids.push(
        ...(await this.processes.find(
          join(
            this.preparation.retainedApp,
            "Contents",
            "Helpers",
            "agent-vmm-lifecycle"
          )
        ))
      );
    for (const pid of pids) this.processes.signal(pid, "SIGTERM");
    pids = await this.waitForExit(pids, STOP_TERM_MS);
    for (const pid of pids) this.processes.signal(pid, "SIGKILL");
    pids = await this.waitForExit(pids, STOP_KILL_MS);
    if (pids.length) throw new Error("The previous maintenance process did not stop.");
  }
  private async waitForExit(pids: number[], ms: number) {
    for (let waited = 0; ; waited += STOP_POLL_MS) {
      pids = pids.filter((pid) => this.processes.signal(pid, 0));
      if (!pids.length || waited >= ms) return pids;
      await this.processes.sleep(STOP_POLL_MS);
    }
  }
}
function sameIntent<T extends Intent | undefined>(
  current: Intent | undefined,
  observed: T
): current is T {
  return (
    current?.requestId === observed?.requestId &&
    current?.action === observed?.action &&
    current?.dataPolicy === observed?.dataPolicy &&
    current?.force === observed?.force
  );
}

function destructive(input: HostMaintenanceInput) {
  return input.dataPolicy === "reset" || input.action === "uninstall";
}

/** An old intent can bypass a fresh prompt only to recover the same accepted cutover. */
function requiresNativeConfirmation(intent: Intent, result: ReceiptRead) {
  return (
    destructive(intent) &&
    !intent.nativeConfirmed &&
    (result.kind !== "receipt" ||
      result.receipt.action !== intent.action ||
      result.receipt.dataPolicy !== intent.dataPolicy ||
      result.receipt.targetApp !== intent.targetApp)
  );
}

function receiptUnavailable(intent: Intent, read: ReceiptRead) {
  return read.kind === "unreadable" && (!read.missingReader || !!intent.sourceApp);
}

function localFailure(
  intent: Intent,
  read: ReceiptRead,
  error: unknown,
  dispatched: boolean
): LocalFailure | undefined {
  if (!dispatched && error) return "prepare_failed";
  const command = error instanceof ComputeNodeCommandError ? error : undefined;
  if (
    dispatched &&
    command?.native?.code === "maintenance_rejected" &&
    read.kind === "absent"
  )
    return "maintenance_rejected";
  if (
    receiptUnavailable(intent, read) ||
    (dispatched && command?.reason === "command_failed")
  )
    return "outcome_unknown";
  return undefined;
}

function pausesDispatch(failure?: LocalFailure) {
  return failure === "maintenance_rejected" || failure === "outcome_unknown";
}

function ownerIdle(read: ReceiptRead) {
  return read.kind === "absent" || (read.kind === "receipt" && settled(read.receipt));
}

function phaseOfStage(
  stage: string
): "preparing" | "stopping" | "removing" | "installing" | "checking" {
  return stage === "stop"
    ? "stopping"
    : stage === "reset"
      ? "removing"
      : ["replace", "restore"].includes(stage)
        ? "installing"
        : stage === "settled"
          ? "checking"
          : "preparing";
}

/** Native has ended this request: nothing continues it. */
function settled(receipt: NativeReceipt | undefined) {
  return (
    receipt?.outcome === "succeeded" ||
    receipt?.outcome === "superseded" ||
    (receipt?.outcome === "failed" && !receipt.retryable)
  );
}

function formatMaintenanceError(error: unknown): string {
  const raw = error instanceof Error ? error.message : String(error);
  return (
    raw
      .replace(/https?:\/\/[^\s]+/gi, (match) => {
        try {
          const url = new URL(match);
          return `${url.origin}${url.pathname}`;
        } catch {
          return "[url]";
        }
      })
      .slice(0, 2000) || "Host maintenance failed."
  );
}
