// Drive (`drive`): the spaces and files a window's Drive page shows, and what changes them. Three sources:
//
// - this installation's Drive node (desktop: the synchronicity daemon Main runs, the host's `localDrive`), read and
//   changed through the host: its spaces and their listings, versions, pins, sync, and the files' bytes;
// - without a node (the web), the Workspace's hosted Drive, read-only through Comma;
// - the System Files of the workspace the app works in (system-files.ts), on every platform;
// - the files Agents attached to that workspace's Tasks (task-files.ts), read-only, on every platform.
//
// While `drive` is shown one worker keeps it current: the node's state every 1.5 s while it starts; once it is ready
// its listing every 20 s, 150 ms after its files last changed, and on `drive.refresh` (a window came back to the
// front). A node that could not start is restarted when Drive is shown or a window comes back to the front, and again
// after 5, 10, 20 and 40 s while it still cannot: five times at most each time. A fresh node is enrolled in the
// Workspace's network once (drive.ts). Every change waits for the load before
// it and reads Drive again after it, one at a time.
//
// Bounds: one load or change at a time per device; a load lists each space in pages of 500 entries and at most 50,000
// files in all, and Task Files in at most 5 requests of 200 files; a read takes at most 256 MiB from the node in ranges
// of 10 MB (10 MB of the hosted Drive); a write at most 10 MB; the sync history keeps 500 lines.
import { lazySchema } from "@comma/chat-contract";
import {
  CoreError,
  madeOnce,
  share,
  type Scoped,
  type Value,
} from "@comma/core-kernel";
import { Duration, Effect, Option, Queue, Result, Semaphore } from "effect";
import { z } from "zod";
import type { Account } from "../account.ts";
import { route } from "../api.ts";
import type {
  DriveAdoptionCounts,
  DriveDevice,
  DriveFile,
  DriveFileVersion,
  DriveSpace,
  DriveSyncHistoryEntry,
  DriveValue,
  DriveVersionPolicy,
} from "../contract.ts";
import type { Ctx } from "../ctx.ts";
import { enrollNode, fetchSynchronicityStatus } from "../drive.ts";
import type { LocalDrivePorts, LocalDriveState } from "../host.ts";
import type { Skills } from "../skills.ts";
import type { Workspaces } from "../workspaces.ts";
import {
  attestedBy,
  devicesOf,
  driveFileIdFor,
  driveFolderName,
  driveMediaType,
  driveSpaceIdFor,
  driveSpacesRoot,
  driveWritePath,
  entryToFile,
  fullPath,
  listedSpaces,
  spaceToDrive,
  versionsToDrive,
} from "./node-files.ts";
import { readFile } from "../files.ts";
import { loadTaskFiles, TASK_FILES_SPACE } from "./task-files.ts";
import { DriveTransfers } from "./transfers.ts";
import {
  deleteSystemFile,
  loadSystemFiles,
  readSystemFile,
  saveSystemFile,
  SYSTEM_SPACE,
} from "./system-files.ts";

export const DRIVE_POLL_MS = 1_500;
export const DRIVE_REFRESH_MS = 20_000;
export const DRIVE_SETTLE_MS = 150;
/** Restarts of a node that could not start, each time Drive is shown or comes back to the front. */
export const DRIVE_NODE_RESTARTS = 5;
/** The wait before the first restart again; it doubles for each one after. */
export const DRIVE_NODE_RESTART_BACKOFF_MS = 5_000;
/** Bounded exponential backoff schedule for desktop Drive node enrollment retries (6 fast retries). */
export const DRIVE_ENROLL_RETRY_MS = [
  5_000, 15_000, 45_000, 120_000, 120_000, 120_000,
] as const;
/** Low-frequency steady-state background retry interval (11 min, clearing backend 600s self-heal cooldown) after initial fast backoff. */
export const DRIVE_ENROLL_STEADY_RETRY_MS = 660_000;
/** Hard upper bound on total GET /synchronicity/status verification requests per opaque domain across all workspaces. */
export const DRIVE_VERIFY_MAX_REQUESTS = 14;
/** The space Comma binds as the Workspace's Drive, as the web reads it. */
export const HOSTED_SPACE = "comma-drive";
const PAGE = 500;
const MAX_FILES = 50_000;
const MAX_HISTORY = 500;
const READ_MAX = 256 * 1024 * 1024;
const RANGE = 10_000_000;
const HOSTED_READ_MAX = 50 * 1024 * 1024;
const HOSTED_UPLOAD_MAX = 50 * 1024 * 1024;
const WRITE_MAX = 10_000_000;

const hostedTreeSchema = lazySchema(() =>
  z
    .object({
      entries: z.array(
        z
          .object({
            path: z.string(),
            name: z.string(),
            kind: z.string(),
            size: z.number().nullable().optional(),
            modified_at: z.number().nullable().optional(),
            etag: z.string().nullable().optional(),
          })
          .strip()
      ),
      truncated: z.boolean().optional(),
      next_cursor: z.string().nullable().optional(),
      writable: z.boolean().optional(),
    })
    .strip()
);

/** `refresh`: read the server's sources too; `node`: node state changed now; `change`: debounced node change. */
type Wake = "refresh" | "change" | "node";

/** A space whose cluster files should be adopted to this device in the background. */
interface AutoAdoptPlan {
  spaceId: string;
  /** Files already listed under `policy: "newest"` that may need adoption; undefined when another policy was listed. */
  candidates?: readonly DriveFile[];
}

const empty = { spaces: [] as DriveSpace[], files: [] as DriveFile[] };

/** The spaces Drive adds of its own, read-only and remote: the same rows each time. */
const SYSTEM_SPACE_ROW: DriveSpace = {
  id: SYSTEM_SPACE,
  name: "",
  remote: true,
  writable: false,
};
const TASK_FILES_SPACE_ROW: DriveSpace = {
  id: TASK_FILES_SPACE,
  name: "",
  remote: true,
  writable: false,
};

/** A file with the versions read of it, made once for the same file and versions. */
const withVersions = madeOnce(
  (file: DriveFile, versions: DriveFileVersion[]): DriveFile => ({ ...file, versions })
);

const fileIds = (p: unknown, name = "files"): string[] => {
  const ids = (p as Record<string, unknown> | null)?.[name];
  if (
    !Array.isArray(ids) ||
    ids.length === 0 ||
    ids.length > 1000 ||
    !ids.every((id): id is string => typeof id === "string" && id !== "")
  )
    throw CoreError.invalid(`${name} are file ids`);
  return ids;
};

const text = (p: unknown, name: string, max = 1024): string => {
  const v = (p as Record<string, unknown> | null)?.[name];
  if (typeof v !== "string" || v === "" || v.length > max)
    throw CoreError.invalid(`${name} is required`);
  return v;
};

const refused = (message = "The local Drive node refused it.") =>
  new CoreError("refused", message);

const DRIVE_NODE_OWNERS_STORAGE_KEY = "comma.drive.nodeOwners";

function domainLabels(domain: string): string[] {
  return domain
    .trim()
    .toLowerCase()
    .split(".")
    .filter((part) => part.length > 0);
}

export class DriveFiles {
  readonly #ctx: Ctx;
  readonly #node: LocalDrivePorts | undefined;
  readonly #workspaces: Workspaces;
  readonly #skills: Skills;
  readonly #lock = Semaphore.makeUnsafe(1);
  #status: DriveValue["node"];
  #useNode: boolean;
  #state: LocalDriveState | null = null;
  #nodeSpaces: DriveSpace[] = [];
  #nodeFiles: DriveFile[] = [];
  #devices: DriveDevice[] = [];
  #hosted = empty;
  #hostedWritable = false;
  #hostedWorkspaceId: string | null = null;
  #system: { groupId: string; files: DriveFile[] } | null = null;
  #taskFiles: { groupId: string; files: DriveFile[] } | null = null;
  /** The device whose copies are listed; null: this one. */
  #origin: string | null = null;
  #policy: DriveVersionPolicy = "newest";
  /** The copies read of diverged paths, for the content they were read for. */
  readonly #versions = new Map<
    string,
    { hash: string; versions: DriveFileVersion[] }
  >();
  #history: DriveSyncHistoryEntry[] = [];
  #historySeq = 0;
  #confirmedDomain = "";
  #domainWorkspaceId: string | null = null;
  #domainOtherAccount = false;
  readonly #domainOwners = new Map<string, { userId: string; workspaceId: string }>();
  #domainOwnersLoaded = false;
  #nodeStateObserved = false;
  readonly #orgSlugs = new Map<string, string>();
  readonly #verifiedMismatch = new Set<string>();
  #verifyAttempts = 0;
  #verifyRequests = 0;
  #verifyExhaustedDomain: string | null = null;
  #verifyScope: Scoped | null = null;
  #knownKey: { nk: string; deviceName: string } | null = null;
  #lastLease: unknown = null;
  readonly #localScopeListeners = new Set<() => void>();
  readonly #unconfiguredWorkspaceIds = new Set<string>();
  #pendingZone: { workspaceId: string; domain: string } | null = null;
  #pendingWaitingDns = false;
  #pendingPersisted = false;
  /** Single-owner local node lifecycle controller state (one fiber & timer per load epoch). */
  #nodeCtrl: { scope: Scoped; wakes: Queue.Queue<"wake" | "change"> } | null = null;
  #nodeRestarting = false;
  #nodeProbeError: string | null = null;
  #pageProbeFailed = false;
  #pageRestarts = 0;
  #enrollAttempts = 0;
  #enrollBackoffPending = false;
  #enrollStopped = false;
  #nextRetryAt: number | null = null;
  #nextRetryIsPage = false;
  #accountKey: string | null = null;
  /**
   * The Workspace the server's sources (the hosted tree, System Files, Task files) were last read for, as
   * `#workspaceKey` names it; null: not read for this account yet. A read reads them again only for another Workspace
   * or when `#serverDue` says so (a refresh, the 20 s timer, a System File changed): the node changing changes none.
   */
  #serverFor: string | null = null;
  #hostedDeferredFor: string | null = null;
  #lastSeenWorkspaceKey: string | null = null;
  #serverDue = true;
  /** Monotonic counter incremented on workspace/account switches to drop stale in-flight loads. */
  #loadEpoch = 0;
  /** Monotonic counter incremented on manual retry/refresh, lease rotation, and workspace/account switch. */
  #refreshSeq = 0;
  /** A read is under way that has not yet seen which Workspace it reads for: a change of the list now is its. */
  #resolving = false;
  #worker: { scope: Scoped; wakes: Queue.Queue<Wake> } | null = null;
  /** Background auto-adopt fiber scoped to the active Drive worker & load epoch. */
  #autoAdopt: { scope: Scoped; epoch: number; dirty: boolean } | null = null;
  readonly #transfers: DriveTransfers;

  constructor(ctx: Ctx, workspaces: Workspaces, skills: Skills) {
    this.#ctx = ctx;
    this.#node = ctx.host.localDrive;
    this.#workspaces = workspaces;
    this.#skills = skills;
    this.#status = { status: this.#node ? "starting" : "off" };
    this.#useNode = false;
    this.#transfers = new DriveTransfers({
      nodeFile: (id) =>
        this.#useNode ? this.#nodeFiles.find((entry) => entry.id === id) : undefined,
      file: (id) => this.#file(id),
      hostedGroup: () => this.#hostedGroup(),
      read: (id, expectedGroupId) => this.#read(id, expectedGroupId),
      writable: (space) => this.#writable(space),
      run: (node, op, input) => this.#run(node, op, input),
      node: this.#node,
      useNode: () => this.#useNode,
      desktop: ctx.host.desktop,
      uploadHosted: (groupId, space, path, bytes) =>
        this.#uploadHosted(groupId, space, path, bytes),
      changed: () => this.#changed(),
      imported: () => this.#wake("change"),
      importedHosted: () => this.#wake("refresh"),
      fork: (work) => void ctx.runner.fork(work),
    });
    ctx.kernel.source("drive", {
      start: () => {
        this.#hydrateFromDoc();
        this.#show();
      },
      stop: () => {
        this.#stopAutoAdopt();
        if (this.#worker) ctx.runner.close(this.#worker.scope);
        this.#worker = null;
        if (
          !this.#nodeStateObserved &&
          this.#pageRestarts > 0 &&
          this.#enrollAttempts === 0
        ) {
          this.#advanceEnrollAttempt();
          this.#enrollBackoffPending = true;
          this.#nextRetryAt = null;
          this.#nextRetryIsPage = false;
          this.#signalNodeController("wake");
        }
      },
      compute: (): Value => ({ ok: this.#value() }),
    });
    ctx.kernel.source("driveLocalScope", {
      coalesce: false,
      start: () => undefined,
      stop: () => undefined,
      compute: (): Value => ({
        ok: { workspaceIds: this.#allowedLocalDriveWorkspaceIds() },
      }),
    });
    this.#accountKey = ctx.session.accountKey();
    this.#lastLease = ctx.session.lease();
    if (!this.#node) {
      this.#domainOwnersLoaded = true;
      this.#nodeStateObserved = true;
    }
    this.#node?.onChange(() => {
      if (this.#autoAdopt) {
        // Bulk auto-adopt emits one node change per adopted file; fold them into one refresh when it finishes.
        this.#autoAdopt.dirty = true;
        return;
      }
      this.#signalNodeController("change");
      this.#wake("change");
    });
    ctx.session.onChange(() => {
      const key = ctx.session.accountKey();
      const lease = ctx.session.lease();
      if (key === this.#accountKey) {
        if (lease !== this.#lastLease) {
          this.#lastLease = lease;
          this.#refreshSeq += 1;
          if (lease && key !== null) {
            this.#resetDomainVerify();
            this.#enrollStopped = false;
            this.#enrollAttempts = 0;
            this.#enrollBackoffPending = false;
            this.#clearBackoff();
            this.#reconcileDomainOwner();
            this.#signalNodeController("wake");
          }
        }
        return;
      }
      // Another account (or none): nothing of the one before is shown.
      // Note: `#domainOwners` is intentionally preserved across account switches for cross-account isolation.
      // When no confirmed domain is bound yet, reset observation back to Unknown so an in-flight setDomain
      // from the previous account cannot leak local drive authority to the next account.
      this.#accountKey = key;
      this.#lastLease = lease;
      this.#loadEpoch += 1;
      this.#refreshSeq += 1;
      if (this.#confirmedDomain === "") {
        this.#nodeStateObserved = false;
      }
      this.#stopAutoAdopt();
      this.#stopNodeController();
      this.#resetDomainVerify();
      this.#hosted = empty;
      this.#hostedWritable = false;
      this.#hostedWorkspaceId = null;
      this.#system = null;
      this.#taskFiles = null;
      this.#history = [];
      this.#versions.clear();
      this.#domainWorkspaceId = null;
      this.#domainOtherAccount = false;
      this.#orgSlugs.clear();
      this.#knownKey = null;
      this.#unconfiguredWorkspaceIds.clear();
      this.#pendingZone = null;
      this.#pendingWaitingDns = false;
      this.#pendingPersisted = false;
      this.#nodeProbeError = null;
      this.#pageProbeFailed = false;
      this.#pageRestarts = 0;
      this.#enrollAttempts = 0;
      this.#enrollBackoffPending = false;
      this.#enrollStopped = false;
      this.#clearBackoff();
      this.#serverFor = null;
      this.#hostedDeferredFor = null;
      const resolved = workspaces.resolve("");
      this.#lastSeenWorkspaceKey = this.#workspaceKey(resolved);
      if (key !== null && this.#confirmedDomain !== "") {
        this.#reconcileDomainOwner(resolved);
      }
      const workspace = resolved.status === "ready" ? resolved.workspace : null;
      const useNode = this.#workspaceUsesNode(workspace);
      this.#useNode = useNode;
      if (this.#node) {
        this.#status = useNode ? { status: "starting" } : { status: "off" };
      }
      this.#transfers.clearSync();
      this.#notifyLocalScopeChanged();
      this.#changed();
      this.#wake("refresh");
      if (key !== null) {
        this.#startNodeController();
      }
    });
    // Another Workspace, or one first known: synchronously clear previous workspace's projections and transfers,
    // advance the epoch so in-flight loads cannot write back stale data, then refresh for the new workspace.
    workspaces.onChange(() => {
      if (this.#resolving) return;
      const resolved = workspaces.resolve("");
      const nextKey = this.#workspaceKey(resolved);
      if (nextKey !== this.#lastSeenWorkspaceKey) {
        this.#lastSeenWorkspaceKey = nextKey;
        this.#resetForWorkspaceSwitch(resolved);
        this.#reconcileDomainOwner(resolved);
        this.#notifyLocalScopeChanged();
        this.#wake("refresh");
        this.#startNodeController();
      } else {
        this.#reconcileDomainOwner(resolved);
        this.#notifyLocalScopeChanged();
        const workspace = resolved.status === "ready" ? resolved.workspace : null;
        const useNode = this.#workspaceUsesNode(workspace);
        if (useNode !== this.#useNode) {
          this.#resetForWorkspaceSwitch(resolved);
          this.#reconcileDomainOwner(resolved);
          this.#notifyLocalScopeChanged();
          this.#wake("refresh");
          this.#startNodeController();
        } else {
          this.#signalNodeController("wake");
        }
      }
    });
    this.#registerCalls();
    if (this.#node && ctx.session.current()) {
      this.#startNodeController();
    }
  }

  #registerCalls(): void {
    const ctx = this.#ctx;
    const changing = <A>(work: Effect.Effect<A, CoreError>) =>
      this.#lock.withPermits(1)(
        work.pipe(
          Effect.tap(() =>
            Effect.sync(() => {
              // When Drive is not shown, `#loadAll()` is not active; drop any persisted snapshot
              // so a deleted/modified file is not resurrected on offline restart.
              if (this.#worker) return;
              const account = this.#ctx.session.current();
              const ws = account
                ? this.#workspaces.resolveForAccount(account, "")
                : null;
              if (account && ws) account.deleteDoc(this.#docName(ws.id));
            })
          ),
          Effect.tap(() => this.#loadAll())
        )
      );
    ctx.kernel.calls({
      "drive.refresh": {
        run: () =>
          Effect.sync(() => {
            this.#pageRestarts = 0;
            this.#serverDue = true;
            this.#resetEnrollForRetry();
            this.#signalNodeController("wake");
            this.#wake("refresh");
            return null;
          }),
      },
      "drive.setView": {
        run: (p) => {
          const { originDeviceId, versionPolicy } = (p ?? {}) as {
            originDeviceId?: unknown;
            versionPolicy?: unknown;
          };
          if (
            (originDeviceId !== undefined && typeof originDeviceId !== "string") ||
            (versionPolicy !== undefined &&
              versionPolicy !== "newest" &&
              versionPolicy !== "strict")
          )
            throw CoreError.invalid(
              "originDeviceId is a device, versionPolicy newest or strict"
            );
          return changing(
            Effect.gen({ self: this }, function* () {
              if (this.#node && !this.#useNode) {
                return yield* Effect.fail(
                  new CoreError("unavailable", "This Drive is read-only here.")
                );
              }
              if (typeof originDeviceId === "string")
                this.#origin =
                  originDeviceId && originDeviceId !== this.#state?.origin
                    ? originDeviceId
                    : null;
              if (versionPolicy) this.#policy = versionPolicy;
              return null;
            })
          );
        },
      },
      "drive.versions": {
        run: (p) => {
          const id = text(p, "file");
          return this.#lock.withPermits(1)(this.#readVersions(id));
        },
      },
      "drive.settle": {
        doing: true,
        run: (p) => {
          const id = text(p, "file");
          const versionId = text(p, "version");
          return changing(
            Effect.gen({ self: this }, function* () {
              const { node, file } = yield* this.#nodeFile(id);
              const version = this.#versions
                .get(id)
                ?.versions.find((entry) => entry.id === versionId);
              if (!version)
                return yield* Effect.fail(CoreError.invalid("no such version"));
              yield* this.#writable(file.spaceId);
              yield* this.#run(node, "adopt", {
                space: file.spaceId,
                path: fullPath(file),
                select: `origin=${version.deviceId}`,
              });
              return null;
            })
          );
        },
      },
      "drive.adoptNewest": {
        doing: true,
        run: (p) => {
          const ids = fileIds(p);
          return changing(this.#adoptNewest(ids).pipe(Effect.as(null)));
        },
      },
      "drive.delete": {
        doing: true,
        run: (p) => {
          const ids = fileIds(p);
          const rawHashes = (p as { expectedHashes?: unknown } | null)?.expectedHashes;
          let expectedHashes: Record<string, string> | undefined;
          if (rawHashes !== undefined) {
            if (
              !rawHashes ||
              typeof rawHashes !== "object" ||
              Array.isArray(rawHashes) ||
              !Object.values(rawHashes).every((v) => typeof v === "string")
            )
              throw CoreError.invalid("expectedHashes is a map of file id to hash");
            expectedHashes = rawHashes as Record<string, string>;
          }
          return changing(
            Effect.forEach(ids, (id) => this.#delete(id, expectedHashes?.[id]), {
              discard: true,
            }).pipe(Effect.as(null))
          );
        },
      },
      "drive.keepOffline": {
        doing: true,
        run: (p) => {
          const ids = fileIds(p);
          const keepOffline = (p as { keepOffline?: unknown }).keepOffline;
          if (typeof keepOffline !== "boolean")
            throw CoreError.invalid("keepOffline is true or false");
          return changing(
            Effect.forEach(
              ids,
              (id) =>
                this.#nodeFile(id).pipe(
                  Effect.flatMap(({ node, file }) =>
                    this.#run(node, "pin", {
                      space: file.spaceId,
                      path: fullPath(file),
                      action: keepOffline ? "add" : "rm",
                    })
                  )
                ),
              { discard: true }
            ).pipe(Effect.as(null))
          );
        },
      },
      "drive.addSpace": {
        doing: true,
        run: () =>
          changing(
            Effect.gen({ self: this }, function* () {
              const node = yield* this.#requireNode();
              const path = yield* this.#run(node, "pickFolder", {});
              if (!path) return null;
              const taken = new Set(
                (this.#state?.spaces ?? []).map((space) => space.id)
              );
              const name = driveFolderName(path);
              const space = driveSpaceIdFor(name, taken);
              yield* this.#run(node, "sourceAdd", { space, path });
              return { space, name, path };
            })
          ),
      },
      "drive.renameSpace": {
        doing: true,
        run: (p) => {
          const space = text(p, "space");
          const name = text(p, "name", 256);
          return changing(
            this.#requireNode().pipe(
              Effect.flatMap((node) =>
                this.#run(node, "setSpaceSettings", { space, label: name })
              ),
              Effect.as(null)
            )
          );
        },
      },
      "drive.removeSpace": {
        doing: true,
        run: (p) => {
          const space = text(p, "space");
          return changing(
            Effect.gen({ self: this }, function* () {
              const node = yield* this.#requireNode();
              if (space === this.#state?.defaultSpace)
                return yield* Effect.fail(
                  CoreError.invalid("the install's own space stays")
                );
              this.#stopAutoAdopt();
              const known = this.#state?.spaces.find((entry) => entry.id === space);
              if (known?.replica)
                yield* this.#run(node, "replicaSet", { space, checkoutPath: "" });
              if (known?.writable) yield* this.#run(node, "sourceRemove", { space });
              return null;
            })
          );
        },
      },
      "drive.setSpaceSynced": {
        doing: true,
        run: (p) => {
          const space = text(p, "space");
          const synced = (p as { synced?: unknown }).synced;
          if (typeof synced !== "boolean")
            throw CoreError.invalid("synced is true or false");
          return changing(this.#setSpaceSynced(space, synced));
        },
      },
      "drive.planSpaceSync": {
        run: (p) => {
          const space = text(p, "space");
          return this.#requireNode().pipe(
            Effect.flatMap((node) =>
              this.#run(node, "adoptTree", { space, dryRun: true, replace: false })
            )
          );
        },
      },
      "drive.retrySync": {
        doing: true,
        run: () =>
          changing(
            Effect.gen({ self: this }, function* () {
              yield* this.#requireNode();
              const open = this.#history.filter(
                (entry) =>
                  entry.status === "failed" && entry.resolved !== true && entry.fileId
              );
              const files = yield* this.#adoptNewest(
                open.flatMap((entry) => (entry.fileId ? [entry.fileId] : []))
              );
              const settled = new Set(open.map((entry) => entry.id));
              this.#history = this.#history.map((entry) =>
                settled.has(entry.id) ? { ...entry, resolved: true } : entry
              );
              this.#record(
                files.map((file) => ({
                  direction: "download" as const,
                  kind: "file" as const,
                  name: file.name,
                  operation: "updated" as const,
                  sizeBytes: file.sizeBytes,
                  status: "success" as const,
                }))
              );
              return null;
            })
          ),
      },
      "drive.restart": {
        doing: true,
        run: () =>
          changing(
            Effect.gen({ self: this }, function* () {
              const canColdRestart =
                Boolean(this.#node) &&
                !this.#nodeStateObserved &&
                !this.#domainOtherAccount &&
                this.#isActiveStandardWorkspace(this.#activeWorkspaceId());
              const node = canColdRestart ? this.#node! : yield* this.#requireNode();
              const epoch = this.#loadEpoch;
              this.#pageRestarts = 0;
              this.#resetEnrollForRetry();
              this.#setStatus({ status: "starting" });
              if (!this.#nodeRestarting) {
                const restarted = yield* this.#runControllerRestart(node);
                if (epoch === this.#loadEpoch && Result.isSuccess(restarted)) {
                  this.#applyObservedNodeState(
                    restarted.success,
                    this.#workspaces.resolve("")
                  );
                }
              }
              this.#signalNodeController("wake");
              return null;
            })
          ),
      },
      "drive.read": {
        cancellable: true,
        run: (p) => this.#read(text(p, "file")),
      },
      "drive.write": {
        doing: true,
        run: (p) => {
          const space = text(p, "space");
          const name = text(p, "name", 255);
          const folderPath = (p as { folderPath?: unknown }).folderPath;
          const bytes = (p as { bytes?: unknown }).bytes;
          const expectedHash = (p as { expectedHash?: unknown }).expectedHash;
          if (
            (folderPath !== undefined && typeof folderPath !== "string") ||
            !(bytes instanceof Uint8Array) ||
            bytes.length > WRITE_MAX ||
            (expectedHash !== undefined && typeof expectedHash !== "string")
          )
            throw CoreError.invalid("bytes are at most 10 MB");
          const path = driveWritePath(folderPath || undefined, name);
          if (!path) throw CoreError.invalid("the path has an unsafe segment");
          return changing(this.#write(space, path, bytes, expectedHash));
        },
      },
      "drive.reveal": {
        run: (p) => {
          const space = text(p, "space");
          const path = text(p, "path", 4096);
          return this.#lock.withPermits(1)(this.#reveal(space, path));
        },
      },
      "drive.download": {
        doing: true,
        run: (p) => this.#transfers.download(text(p, "file")),
      },
      "drive.downloadBatch": {
        doing: true,
        run: (p) => {
          const { files, baseFolderPath, rootFolderName } = (p ?? {}) as {
            files?: unknown;
            baseFolderPath?: unknown;
            rootFolderName?: unknown;
          };
          if (
            !Array.isArray(files) ||
            files.length === 0 ||
            files.length > 5000 ||
            !files.every((id): id is string => typeof id === "string" && id !== "") ||
            (baseFolderPath !== undefined && typeof baseFolderPath !== "string") ||
            (rootFolderName !== undefined && typeof rootFolderName !== "string")
          ) {
            throw CoreError.invalid("files must be a non-empty list of file ids");
          }
          return this.#transfers.downloadBatch(files, {
            baseFolderPath,
            rootFolderName,
          });
        },
      },
      "drive.upload": {
        doing: true,
        run: (p) => {
          const space = text(p, "space");
          const { folderPath, workspaceId, files } = (p ?? {}) as {
            folderPath?: unknown;
            workspaceId?: unknown;
            files?: unknown;
          };
          if (
            (folderPath !== undefined && typeof folderPath !== "string") ||
            (workspaceId !== undefined &&
              (typeof workspaceId !== "string" || workspaceId === "")) ||
            !Array.isArray(files) ||
            files.length === 0 ||
            files.length > 1000 ||
            !files.every(
              (
                file: unknown
              ): file is
                | { ref: string; name: string; relativeDir?: string }
                | { bytes: Uint8Array; name: string; relativeDir?: string } => {
                const f = file as Record<string, unknown> | null;
                if (
                  !f ||
                  typeof f.name !== "string" ||
                  f.name === "" ||
                  (f.relativeDir !== undefined && typeof f.relativeDir !== "string")
                )
                  return false;
                if (typeof f.ref === "string" && f.ref !== "") return true;
                return (
                  f.bytes instanceof Uint8Array && f.bytes.length <= HOSTED_UPLOAD_MAX
                );
              }
            )
          )
            throw CoreError.invalid("files are staged files or bytes with names");
          if (workspaceId !== undefined) {
            const activeWorkspaceId = this.#activeWorkspaceId();
            if (
              !activeWorkspaceId ||
              activeWorkspaceId !== workspaceId ||
              (!this.#useNode &&
                space === HOSTED_SPACE &&
                this.#hostedWorkspaceId !== workspaceId)
            )
              return Effect.fail(
                new CoreError("cancelled", "Upload cancelled on workspace switch.")
              );
          }
          return this.#transfers.upload(space, folderPath || undefined, files);
        },
      },
      "drive.retryTransfer": {
        doing: true,
        run: (p) => this.#transfers.retry(text(p, "transfer")),
      },
      "drive.dismissTransfers": {
        run: () => this.#transfers.dismiss().pipe(Effect.as(null)),
      },
    });
  }

  // ---- the value

  #value(): DriveValue {
    const source = this.#useNode
      ? { spaces: this.#nodeSpaces, files: this.#nodeFiles }
      : this.#hosted;
    const system = this.#system;
    const taskFiles = this.#taskFiles;
    const files = source.files.map((file) => {
      const read = this.#versions.get(file.id);
      return read && read.hash === file.contentsHash && read.versions.length > 1
        ? withVersions(file, read.versions)
        : file;
    });
    return {
      node: this.#status,
      spaces: [
        ...source.spaces,
        ...(system ? [SYSTEM_SPACE_ROW] : []),
        ...(taskFiles ? [TASK_FILES_SPACE_ROW] : []),
      ],
      files: [...files, ...(system?.files ?? []), ...(taskFiles?.files ?? [])],
      devices: this.#devices,
      originDeviceId: this.#origin ?? this.#state?.origin ?? "",
      versionPolicy: this.#policy,
      localSyncEnabled: this.#nodeSpaces.some((space) => space.synced === true),
      localSyncRoot: this.#state?.localRoot ?? "",
      // (the node's state as `#loadNode` last read it: the free space comes with each read of that state)
      ...(this.#state?.localFreeBytes === undefined
        ? {}
        : { localFreeBytes: this.#state.localFreeBytes }),
      syncHistory: this.#history,
      transfers: this.#transfers.rows,
    };
  }

  #changed(): void {
    this.#ctx.kernel.store.invalidate({ topic: "drive" });
  }

  #setStatus(status: DriveValue["node"]): void {
    if (this.#status.status === status.status && this.#status.reason === status.reason)
      return;
    this.#status = status;
    this.#changed();
  }

  // ---- keeping it current

  #wake(wake: Wake): void {
    if (wake === "refresh") this.#serverDue = true;
    if (this.#worker) Queue.offerUnsafe(this.#worker.wakes, wake);
  }

  #show(): void {
    if (this.#worker) return;
    const { runner } = this.#ctx;
    const scope = runner.child();
    const wakes = Effect.runSync(Queue.unbounded<Wake>());
    this.#worker = { scope, wakes };
    this.#pageRestarts = 0;
    this.#serverDue = true;
    if (
      !this.#nodeStateObserved &&
      this.#nextRetryAt !== null &&
      !this.#nextRetryIsPage
    ) {
      this.#enrollAttempts = 0;
      this.#enrollBackoffPending = false;
      this.#nextRetryAt = null;
    } else if (this.#nextRetryAt !== null && this.#nextRetryIsPage) {
      this.#nextRetryAt = null;
    }
    this.#signalNodeController("wake");
    runner.fork(this.#keep(wakes), scope);
  }

  /**
   * Loads view data, then waits: 1.5 s while the node starts, the 20 s refresh while it is ready, else a wake.
   * All node restarts and enrollment retries are owned exclusively by `#runNodeController`.
   */
  #keep(wakes: Queue.Queue<Wake>): Effect.Effect<void> {
    const wake = Queue.take(wakes).pipe(
      Effect.flatMap((first) =>
        first === "change"
          ? // A burst of commits: wait for it to settle, and take what came meanwhile with it.
            Effect.sleep(Duration.millis(DRIVE_SETTLE_MS)).pipe(
              Effect.andThen(Queue.clear(wakes))
            )
          : Queue.clear(wakes)
      )
    );
    return Effect.forever(
      Effect.gen({ self: this }, function* () {
        yield* this.#lock.withPermits(1)(this.#loadAll());
        if (this.#node && this.#status.status === "starting")
          yield* Effect.raceFirst(Effect.sleep(Duration.millis(DRIVE_POLL_MS)), wake);
        else if (this.#node && this.#status.status === "ready")
          yield* Effect.raceFirst(
            Effect.sleep(Duration.millis(DRIVE_REFRESH_MS)).pipe(
              Effect.andThen(Effect.sync(() => (this.#serverDue = true)))
            ),
            wake
          );
        else yield* wake;
      })
    );
  }

  #resetForWorkspaceSwitch(resolved: ReturnType<Workspaces["resolve"]>): void {
    this.#loadEpoch += 1;
    this.#refreshSeq += 1;
    this.#stopAutoAdopt();
    this.#stopNodeController();
    this.#stopDomainVerify();
    this.#nodeProbeError = null;
    this.#pageProbeFailed = false;
    this.#pageRestarts = 0;
    this.#enrollAttempts = 0;
    this.#enrollBackoffPending = false;
    this.#enrollStopped = false;
    this.#nextRetryAt = null;
    this.#nextRetryIsPage = false;
    this.#hosted = empty;
    this.#hostedWritable = false;
    this.#hostedWorkspaceId = null;
    this.#system = null;
    this.#taskFiles = null;
    this.#nodeFiles = [];
    this.#nodeSpaces = [];
    this.#devices = [];
    this.#origin = null;
    this.#history = [];
    this.#state = null;
    this.#versions.clear();
    this.#serverFor = null;
    this.#serverDue = true;
    const workspace = resolved.status === "ready" ? resolved.workspace : null;
    const useNode = this.#workspaceUsesNode(workspace);
    this.#useNode = useNode;
    if (this.#node) {
      this.#status = useNode ? { status: "starting" } : { status: "off" };
    }
    this.#transfers.clearSync();
    this.#notifyLocalScopeChanged();
    this.#changed();
  }

  #stopAutoAdopt(): void {
    if (!this.#autoAdopt) return;
    const active = this.#autoAdopt;
    this.#autoAdopt = null;
    this.#ctx.runner.close(active.scope);
  }

  /**
   * Adopts cluster files into auto-synced local folders in the background so initial listing,
   * server spaces, and user actions never block behind bulk local disk writes.
   */
  #startAutoAdopt(
    node: LocalDrivePorts,
    plans: readonly AutoAdoptPlan[],
    origin: string,
    pins: ReadonlySet<string>,
    epoch: number
  ): void {
    if (!this.#worker || this.#autoAdopt || plans.length === 0) return;
    const scope = this.#ctx.runner.child(this.#worker.scope);
    const task = { scope, epoch, dirty: false };
    this.#autoAdopt = task;
    this.#ctx.runner.fork(
      Effect.gen({ self: this }, function* () {
        let adopted = 0;
        for (const plan of plans) {
          if (epoch !== this.#loadEpoch || !this.#useNode) return;
          const candidates =
            plan.candidates ??
            (yield* this.#listSpace(node, plan.spaceId, "newest", pins, MAX_FILES).pipe(
              Effect.orElseSucceed(() => [] as DriveFile[])
            ));
          if (epoch !== this.#loadEpoch || !this.#useNode) return;
          const counts = yield* this.#adoptFromCluster(
            node,
            plan.spaceId,
            candidates,
            origin,
            { epoch, bestEffort: true }
          ).pipe(Effect.orElseSucceed(() => null));
          if (counts) adopted += counts.adopt;
        }
        if (epoch === this.#loadEpoch && this.#useNode && (adopted > 0 || task.dirty)) {
          this.#wake("change");
        }
      }).pipe(
        Effect.ensuring(
          Effect.sync(() => {
            if (this.#autoAdopt === task) {
              this.#autoAdopt = null;
              this.#ctx.runner.close(scope);
            }
          })
        )
      ),
      scope
    );
  }

  /** Reads the node, and the server's sources when they are due (`#serverFor`); one that fails keeps what it showed. */
  #loadAll(): Effect.Effect<void> {
    return Effect.gen({ self: this }, function* () {
      const epoch = this.#loadEpoch;
      const account = yield* this.#ctx.session.account().pipe(Effect.option);
      if (epoch !== this.#loadEpoch) return;
      if (Option.isNone(account)) {
        this.#stopAutoAdopt();
        this.#nodeFiles = [];
        this.#nodeSpaces = [];
        this.#changed();
        return;
      }
      let resolved = this.#workspaces.resolve("");
      if (resolved.status === "loading") {
        // Drive shows the workspace the app works in: its list is read first when no surface has read it yet.
        this.#resolving = true;
        yield* this.#workspaces
          .refresh()
          .pipe(
            Effect.ignore,
            Effect.ensuring(Effect.sync(() => (this.#resolving = false)))
          );
        if (epoch !== this.#loadEpoch) return;
        resolved = this.#workspaces.resolve("");
        this.#notifyLocalScopeChanged();
        this.#signalNodeController("wake");
      }
      const workspace = resolved.status === "ready" ? resolved.workspace : null;
      const key = this.#workspaceKey(resolved);
      const isStandard =
        Boolean(workspace) && (workspace!.kind ?? "standard") === "standard";
      let deferHosted = false;
      let preserveColdStatus = false;
      if (
        this.#node &&
        !this.#nodeStateObserved &&
        !this.#domainOtherAccount &&
        isStandard
      ) {
        if (this.#nodeRestarting) {
          this.#setStatus({ status: "starting" });
          deferHosted = true;
          preserveColdStatus = true;
        } else if (this.#state === null) {
          if (this.#nodeProbeError !== null) {
            this.#setStatus({ status: "error", reason: this.#nodeProbeError });
            preserveColdStatus = true;
          } else {
            this.#setStatus({ status: "starting" });
            deferHosted = true;
            preserveColdStatus = true;
          }
        } else if (this.#state.status === "starting") {
          this.#setStatus({ status: "starting" });
          deferHosted = true;
          preserveColdStatus = true;
        } else if (
          this.#state.status === "unavailable" ||
          this.#state.status === "error"
        ) {
          this.#setStatus({ status: "error", reason: this.#state.reason ?? "" });
          preserveColdStatus = true;
        }
      }
      this.#reconcileDomainOwner(resolved);
      let useNode = this.#workspaceUsesNode(workspace);
      this.#useNode = useNode;
      if (useNode && this.#node) {
        yield* this.#loadNode(this.#node, epoch, workspace?.id ?? "");
        if (epoch !== this.#loadEpoch) return;
        useNode = this.#workspaceUsesNode(workspace);
        this.#useNode = useNode;
      }
      if (this.#node && !useNode && !preserveColdStatus) {
        this.#clearLocalViewState();
      }
      const needDeferredHosted =
        !deferHosted && !useNode && this.#hostedDeferredFor === key;
      if (!this.#serverDue && key === this.#serverFor && !needDeferredHosted) {
        this.#changed();
        return;
      }
      this.#serverDue = false;
      this.#serverFor = key;
      this.#lastSeenWorkspaceKey = key;
      if (deferHosted) {
        this.#hostedDeferredFor = key;
      } else {
        this.#hostedDeferredFor = null;
      }
      if (workspace) {
        this.#hydrateFromDoc(account.value, workspace);
        const reads: Effect.Effect<void>[] = [];
        if (!useNode && !deferHosted)
          reads.push(this.#loadHosted(account.value, workspace, epoch));
        reads.push(
          this.#loadSystem(account.value, workspace.id, workspace.groupId, epoch)
        );
        reads.push(this.#loadTaskFiles(account.value, workspace.groupId, epoch));
        yield* Effect.all(reads, { concurrency: "unbounded" });
        if (epoch !== this.#loadEpoch) return;
        this.#saveToDoc(account.value, workspace.id, workspace.groupId);
      } else if (resolved.status === "ready") {
        this.#hosted = empty;
        this.#hostedWritable = false;
        this.#hostedWorkspaceId = null;
        this.#system = null;
        this.#taskFiles = null;
      }
      this.#changed();
    });
  }

  /** Which Workspace's sources a read is of: none while the list is not read. */
  #workspaceKey(resolved: ReturnType<Workspaces["resolve"]>): string | null {
    if (resolved.status !== "ready") return null;
    return resolved.workspace
      ? `${resolved.workspace.id}/${resolved.workspace.groupId}`
      : "";
  }

  /** Whether `workspaceId` is currently verified to use this device's local Synchronicity Drive node. */
  workspaceUsesLocalDrive(workspaceId: string): boolean {
    if (
      !this.#node ||
      !workspaceId ||
      !this.#domainOwnersLoaded ||
      !this.#nodeStateObserved ||
      this.#domainOtherAccount
    ) {
      return false;
    }
    const account = this.#ctx.session.current();
    if (!account) return false;
    const list = this.#workspaces.list(account);
    const ws = list?.find((w) => w.id === workspaceId);
    if (!ws || (ws.kind ?? "standard") !== "standard") return false;
    if (this.#confirmedDomain !== "") {
      return (
        this.#domainWorkspaceId !== null && this.#domainWorkspaceId === workspaceId
      );
    }
    if (this.#pendingZone !== null) {
      return this.#pendingZone.workspaceId === workspaceId;
    }
    const resolved = this.#workspaces.resolve("");
    return resolved.status === "ready" && resolved.workspace?.id === workspaceId;
  }

  /** Subscribes to changes in which workspaces may use the local Synchronicity Drive node. */
  onLocalScopeChange(listener: () => void): () => void {
    this.#localScopeListeners.add(listener);
    return () => {
      this.#localScopeListeners.delete(listener);
    };
  }

  #allowedLocalDriveWorkspaceIds(): string[] {
    if (
      !this.#node ||
      !this.#domainOwnersLoaded ||
      !this.#nodeStateObserved ||
      this.#domainOtherAccount
    ) {
      return [];
    }
    const account = this.#ctx.session.current();
    if (!account) return [];
    const list = this.#workspaces.list(account);
    if (!list) return [];
    return list.filter((w) => this.workspaceUsesLocalDrive(w.id)).map((w) => w.id);
  }

  #notifyLocalScopeChanged(): void {
    for (const listener of this.#localScopeListeners) listener();
    const { store } = this.#ctx.kernel;
    for (const topic of store.liveTopics()) {
      if (topic.topic === "driveLocalScope") store.invalidate(topic);
    }
  }

  #clearLocalViewState(): void {
    this.#stopAutoAdopt();
    this.#nodeFiles = [];
    this.#nodeSpaces = [];
    this.#devices = [];
    this.#origin = null;
    this.#history = [];
    this.#state = null;
    this.#setStatus({ status: "off" });
  }

  #ensureDomainOwnersLoaded(): Effect.Effect<void> {
    if (this.#domainOwnersLoaded) return Effect.void;
    return this.#ctx.host.storageGet(DRIVE_NODE_OWNERS_STORAGE_KEY).pipe(
      Effect.result,
      Effect.map((res) => {
        if (this.#domainOwnersLoaded || Result.isFailure(res)) return;
        const raw = res.success;
        if (raw === null || raw === undefined) {
          this.#domainOwnersLoaded = true;
          return;
        }
        if (raw.byteLength === 0) {
          // 0-byte file indicates corruption/truncation: stay fail-closed and retry later.
          return;
        }
        try {
          const parsed = JSON.parse(new TextDecoder().decode(raw)) as unknown;
          if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) {
            return;
          }
          const entries: Array<[string, { userId: string; workspaceId: string }]> = [];
          for (const [k, v] of Object.entries(parsed as Record<string, unknown>)) {
            if (
              !k ||
              !v ||
              typeof v !== "object" ||
              Array.isArray(v) ||
              typeof (v as { userId?: unknown }).userId !== "string" ||
              !(v as { userId: string }).userId ||
              typeof (v as { workspaceId?: unknown }).workspaceId !== "string" ||
              !(v as { workspaceId: string }).workspaceId
            ) {
              return;
            }
            entries.push([
              k.toLowerCase(),
              {
                userId: (v as { userId: string }).userId,
                workspaceId: (v as { workspaceId: string }).workspaceId,
              },
            ]);
          }
          const currentUserId = this.#ctx.session.accountKey();
          for (const [low, owner] of entries) {
            const existing = this.#domainOwners.get(low);
            if (!existing || (currentUserId && owner.userId !== currentUserId)) {
              this.#domainOwners.set(low, owner);
            }
          }
          this.#domainOwnersLoaded = true;
        } catch {
          // Malformed persisted owner ledger: remain fail-closed (`#domainOwnersLoaded = false`).
        }
      })
    );
  }

  #isStateObservable(state: LocalDriveState): boolean {
    return state.domain !== "" || (state.status === "ready" && state.origin !== "");
  }

  #recordDomainOwnerEffect(
    domain: string,
    workspaceId: string,
    guard?: () => boolean
  ): Effect.Effect<void, CoreError> {
    if (guard && !guard()) return Effect.void;
    if (!this.#domainOwnersLoaded) {
      return Effect.fail(
        new CoreError("unavailable", "Local Drive owner ledger is not loaded.")
      );
    }
    const low = domain.trim().toLowerCase();
    const userId = this.#ctx.session.accountKey();
    if (!low || !userId || !workspaceId) return Effect.void;
    const prev = this.#domainOwners.get(low);
    if (prev && prev.userId === userId && prev.workspaceId === workspaceId)
      return Effect.void;
    const nextMap = new Map(this.#domainOwners);
    nextMap.set(low, { userId, workspaceId });
    const payload = new TextEncoder().encode(
      JSON.stringify(Object.fromEntries(nextMap))
    );
    return this.#ctx.host.storageSet(DRIVE_NODE_OWNERS_STORAGE_KEY, payload).pipe(
      Effect.mapError(
        (err) =>
          new CoreError(
            "unavailable",
            err instanceof Error ? err.message : "Failed to persist Drive owner ledger."
          )
      ),
      Effect.flatMap(() => {
        if (guard && !guard()) {
          const rollbackPayload = new TextEncoder().encode(
            JSON.stringify(Object.fromEntries(this.#domainOwners))
          );
          return this.#ctx.host
            .storageSet(DRIVE_NODE_OWNERS_STORAGE_KEY, rollbackPayload)
            .pipe(Effect.ignore);
        }
        this.#domainOwners.set(low, { userId, workspaceId });
        return Effect.void;
      })
    );
  }

  #recordDomainOwner(domain: string, workspaceId: string): void {
    if (!this.#domainOwnersLoaded) return;
    void this.#ctx.runner.fork(
      this.#recordDomainOwnerEffect(domain, workspaceId).pipe(Effect.ignore)
    );
  }

  #stopDomainVerify(): void {
    if (this.#verifyScope) {
      const scope = this.#verifyScope;
      this.#verifyScope = null;
      this.#ctx.runner.close(scope);
    }
  }

  #workspaceUsesNode(
    workspace: { id: string; kind?: string | undefined } | null
  ): boolean {
    if (
      !this.#node ||
      !this.#domainOwnersLoaded ||
      !this.#nodeStateObserved ||
      this.#domainOtherAccount
    ) {
      return false;
    }
    if (!workspace) return false;
    if ((workspace.kind ?? "standard") !== "standard") return false;
    if (this.#confirmedDomain !== "") {
      return (
        this.#domainWorkspaceId !== null && this.#domainWorkspaceId === workspace.id
      );
    }
    if (this.#pendingZone !== null) {
      return this.#pendingZone.workspaceId === workspace.id;
    }
    const resolved = this.#workspaces.resolve("");
    return resolved.status === "ready" && resolved.workspace?.id === workspace.id;
  }

  #matchDomainLabelsToWorkspace(domain: string): string | null {
    const labels = domainLabels(domain);
    if (labels.length === 0) return null;
    const account = this.#ctx.session.current();
    const list = account ? this.#workspaces.list(account) : null;
    if (!list) return null;
    const standard = list.filter((w) => (w.kind ?? "standard") === "standard" && w.id);
    let matched: string | null = null;
    for (const w of standard) {
      const widLow = w.id.toLowerCase();
      const orgSlug = this.#orgSlugs.get(w.id)?.toLowerCase() ?? "";
      const hit =
        (orgSlug !== "" && labels.includes(orgSlug)) ||
        labels.includes(`comma-${widLow}`) ||
        labels[0] === widLow;
      if (hit) {
        if (matched !== null && matched !== w.id) return null;
        matched = w.id;
      }
    }
    return matched;
  }

  #maybeVerifyDomainOwner(): void {
    if (
      !this.#node ||
      !this.#domainOwnersLoaded ||
      this.#confirmedDomain === "" ||
      this.#domainWorkspaceId !== null ||
      this.#domainOtherAccount ||
      this.#verifyScope !== null
    ) {
      return;
    }
    const account = this.#ctx.session.current();
    const userId = this.#ctx.session.accountKey();
    if (!account || !userId) return;
    const list = this.#workspaces.list(account);
    if (!list || list.length === 0) return;
    const domain = this.#confirmedDomain;
    const low = domain.trim().toLowerCase();
    if (this.#verifyExhaustedDomain === low) return;
    const scope = this.#ctx.runner.child();
    this.#verifyScope = scope;
    this.#ctx.runner.fork(
      Effect.gen({ self: this }, function* () {
        while (this.#verifyAttempts <= DRIVE_ENROLL_RETRY_MS.length) {
          if (this.#verifyAttempts > 0) {
            const waitMs = DRIVE_ENROLL_RETRY_MS[this.#verifyAttempts - 1];
            if (waitMs === undefined) return;
            yield* Effect.sleep(Duration.millis(waitMs));
          }
          if (
            this.#verifyScope !== scope ||
            this.#confirmedDomain.trim().toLowerCase() !== low ||
            this.#domainWorkspaceId !== null ||
            this.#domainOtherAccount
          ) {
            return;
          }
          const curAccount = this.#ctx.session.current();
          const curUserId = this.#ctx.session.accountKey();
          if (!curAccount || curUserId !== userId) return;
          const curList = this.#workspaces.list(curAccount);
          if (!curList || curList.length === 0) return;
          const resolved = this.#workspaces.resolve("");
          const activeId =
            resolved.status === "ready" && resolved.workspace
              ? resolved.workspace.id
              : "";
          const candidates: string[] = [];
          if (activeId) {
            const activeWs = curList.find(
              (w) => w.id === activeId && (w.kind ?? "standard") === "standard"
            );
            if (activeWs) candidates.push(activeWs.id);
          }
          for (const w of curList) {
            if (w.id && w.id !== activeId && (w.kind ?? "standard") === "standard") {
              candidates.push(w.id);
            }
          }
          const unverified = candidates.filter(
            (wsId) => !this.#verifiedMismatch.has(`${userId}\t${low}\t${wsId}`)
          );
          if (unverified.length === 0) return;
          let hadTransient = false;
          for (const wsId of unverified) {
            if (
              this.#verifyScope !== scope ||
              this.#confirmedDomain.trim().toLowerCase() !== low ||
              this.#domainWorkspaceId !== null ||
              this.#domainOtherAccount
            ) {
              return;
            }
            if (this.#verifyRequests >= DRIVE_VERIFY_MAX_REQUESTS) {
              this.#verifyExhaustedDomain = low;
              return;
            }
            this.#verifyRequests += 1;
            const res = yield* fetchSynchronicityStatus(this.#ctx, wsId).pipe(
              Effect.result
            );
            if (
              this.#verifyScope !== scope ||
              this.#confirmedDomain.trim().toLowerCase() !== low ||
              this.#domainWorkspaceId !== null ||
              this.#domainOtherAccount
            ) {
              return;
            }
            if (Result.isSuccess(res)) {
              const { orgSlug } = res.success;
              if (orgSlug) {
                this.#orgSlugs.set(wsId, orgSlug);
                if (domainLabels(domain).includes(orgSlug.toLowerCase())) {
                  this.#domainWorkspaceId = wsId;
                  this.#verifyAttempts = 0;
                  this.#verifyRequests = 0;
                  this.#recordDomainOwner(domain, wsId);
                  this.#applyLocalScopeTransition();
                  return;
                }
                this.#verifiedMismatch.add(`${userId}\t${low}\t${wsId}`);
              } else {
                hadTransient = true;
              }
              continue;
            }
            const st = res.failure.status;
            if (st === 400 || st === 403 || st === 404) {
              this.#verifiedMismatch.add(`${userId}\t${low}\t${wsId}`);
            } else if (st === 401) {
              return;
            } else {
              hadTransient = true;
            }
          }
          if (!hadTransient) return;
          if (this.#verifyAttempts >= DRIVE_ENROLL_RETRY_MS.length) {
            this.#verifyExhaustedDomain = low;
            return;
          }
          this.#verifyAttempts += 1;
        }
      }).pipe(
        Effect.ensuring(
          Effect.sync(() => {
            if (this.#verifyScope === scope) {
              this.#verifyScope = null;
              this.#ctx.runner.close(scope);
            }
          })
        )
      ),
      scope
    );
  }

  #resetDomainVerify(): void {
    this.#stopDomainVerify();
    this.#verifiedMismatch.clear();
    this.#verifyAttempts = 0;
    this.#verifyRequests = 0;
    this.#verifyExhaustedDomain = null;
  }

  #applyLocalScopeTransition(): void {
    const resolved = this.#workspaces.resolve("");
    const workspace = resolved.status === "ready" ? resolved.workspace : null;
    const nextUseNode = this.#workspaceUsesNode(workspace);
    const changed = nextUseNode !== this.#useNode;
    this.#useNode = nextUseNode;
    this.#notifyLocalScopeChanged();
    if (!changed) return;
    if (nextUseNode && this.#node) {
      this.#setStatus({ status: "starting" });
      this.#hostedDeferredFor = null;
      this.#changed();
      this.#wake("node");
      return;
    }
    if (!nextUseNode && this.#node) this.#clearLocalViewState();
    this.#serverFor = null;
    this.#serverDue = true;
    this.#changed();
    this.#wake("refresh");
  }

  #reconcileDomainOwner(resolvedArg?: ReturnType<Workspaces["resolve"]>): void {
    if (this.#confirmedDomain === "" || !this.#domainOwnersLoaded) return;
    const resolved = resolvedArg ?? this.#workspaces.resolve("");
    const workspace = resolved.status === "ready" ? resolved.workspace : null;
    const prevUseNode = this.#useNode;
    const prevOwner = this.#domainWorkspaceId;
    const prevOther = this.#domainOtherAccount;
    const low = this.#confirmedDomain.trim().toLowerCase();
    const userId = this.#ctx.session.accountKey();
    const account = this.#ctx.session.current();
    const list = account ? this.#workspaces.list(account) : null;

    // Step B: Persistent owners ledger (cross-account fail-closed).
    const recorded = this.#domainOwners.get(low);
    if (recorded) {
      if (userId && recorded.userId !== userId) {
        this.#domainOtherAccount = true;
        this.#domainWorkspaceId = null;
      } else {
        this.#domainOtherAccount = false;
        if (
          !list ||
          list.some(
            (w) =>
              w.id === recorded.workspaceId && (w.kind ?? "standard") === "standard"
          )
        ) {
          this.#domainWorkspaceId = recorded.workspaceId;
        } else {
          this.#domainWorkspaceId = null;
        }
      }
    }

    // Step C: Exact dot-separated DNS label match (never substring, never blind fallback).
    if (!this.#domainOtherAccount && this.#domainWorkspaceId === null) {
      const matched = this.#matchDomainLabelsToWorkspace(this.#confirmedDomain);
      if (matched !== null) {
        this.#domainWorkspaceId = matched;
        this.#recordDomainOwner(this.#confirmedDomain, matched);
      }
    }

    // Step D: Still unresolved -> fail-closed & background GET /status?workspace_id=<ws> org_slug verify.
    if (!this.#domainOtherAccount && this.#domainWorkspaceId === null) {
      this.#maybeVerifyDomainOwner();
    }

    const nextUseNode = this.#workspaceUsesNode(workspace);
    if (
      this.#domainWorkspaceId !== prevOwner ||
      this.#domainOtherAccount !== prevOther ||
      nextUseNode !== prevUseNode ||
      (!nextUseNode && this.#hostedDeferredFor !== null)
    ) {
      this.#applyLocalScopeTransition();
      if (!nextUseNode && this.#hostedDeferredFor !== null) {
        this.#serverDue = true;
        if (this.#worker) this.#wake("refresh");
      }
    }
  }

  #noteConfirmedDomain(domain: string, _activeWorkspaceId: string): void {
    if (!domain) return;
    const low = domain.trim().toLowerCase();
    const sameDomain = this.#confirmedDomain.trim().toLowerCase() === low;
    // Step A: In-flight pendingZone exact domain match.
    const ownerFromPending =
      this.#pendingZone && this.#pendingZone.domain.trim().toLowerCase() === low
        ? this.#pendingZone.workspaceId
        : null;
    if (!sameDomain) {
      this.#confirmedDomain = domain;
      this.#domainWorkspaceId = null;
      this.#domainOtherAccount = false;
      this.#verifyAttempts = 0;
      this.#verifyRequests = 0;
      this.#verifyExhaustedDomain = null;
      this.#stopDomainVerify();
      this.#clearBackoff();
    }
    this.#pendingZone = null;
    this.#pendingPersisted = false;
    this.#enrollAttempts = 0;
    this.#enrollBackoffPending = false;
    this.#enrollStopped = false;
    if (ownerFromPending) {
      this.#domainWorkspaceId = ownerFromPending;
      this.#domainOtherAccount = false;
      this.#recordDomainOwner(domain, ownerFromPending);
    }
    this.#reconcileDomainOwner();
    if (!sameDomain && this.#useNode && this.#worker) this.#wake("node");
  }

  #advanceEnrollAttempt(): void {
    this.#enrollAttempts = Math.min(
      this.#enrollAttempts + 1,
      DRIVE_ENROLL_RETRY_MS.length + 1
    );
  }

  #enrollRetryDelayMs(): number {
    return (
      DRIVE_ENROLL_RETRY_MS[this.#enrollAttempts - 1] ?? DRIVE_ENROLL_STEADY_RETRY_MS
    );
  }

  #scheduleBackoff(waitMs: number, isPage: boolean): void {
    this.#nextRetryAt = this.#ctx.now() + waitMs;
    this.#nextRetryIsPage = isPage;
  }

  #clearBackoff(): void {
    this.#nextRetryAt = null;
    this.#nextRetryIsPage = false;
  }

  #scheduleEnrollRetry(): "wait" {
    this.#advanceEnrollAttempt();
    this.#enrollBackoffPending = false;
    this.#scheduleBackoff(this.#enrollRetryDelayMs(), false);
    return "wait";
  }

  #keyFromState(state: LocalDriveState): { nk: string; deviceName: string } | null {
    if (!state.origin.startsWith("key:")) return null;
    const nk = state.origin.slice(4).trim();
    return nk ? { nk, deviceName: state.deviceName } : null;
  }

  #canEnrollWorkspace(wsId: string): boolean {
    return (
      this.#confirmedDomain === "" &&
      !this.#domainOtherAccount &&
      !this.#enrollStopped &&
      wsId !== "" &&
      !this.#unconfiguredWorkspaceIds.has(wsId) &&
      (this.#pendingZone === null || this.#pendingZone.workspaceId === wsId)
    );
  }

  #observeNodeState(state: LocalDriveState, activeWorkspaceId: string): void {
    const keyInfo = this.#keyFromState(state);
    if (keyInfo) {
      const keyAcquiredOrChanged =
        this.#knownKey === null || this.#knownKey.nk !== keyInfo.nk;
      this.#knownKey = keyInfo;
      if (keyAcquiredOrChanged && this.#confirmedDomain === "") {
        this.#enrollStopped = false;
        this.#enrollAttempts = 0;
        this.#enrollBackoffPending = false;
        this.#clearBackoff();
      }
    }
    if (this.#domainOwnersLoaded && this.#isStateObservable(state)) {
      this.#nodeStateObserved = true;
    }
    if (state.domain) {
      this.#pendingWaitingDns = false;
      this.#noteConfirmedDomain(state.domain, activeWorkspaceId);
      return;
    }
    if (
      this.#pendingZone !== null &&
      this.#pendingWaitingDns &&
      state.status !== "starting"
    ) {
      const pending = this.#pendingZone;
      this.#pendingWaitingDns = false;
      if (pending.workspaceId === activeWorkspaceId) {
        this.#advanceEnrollAttempt();
        this.#enrollBackoffPending = true;
      }
      this.#notifyLocalScopeChanged();
    }
  }

  #applyObservedNodeState(
    state: LocalDriveState,
    resolved: ReturnType<Workspaces["resolve"]>
  ): void {
    const workspace = resolved.status === "ready" ? resolved.workspace : null;
    const activeWsId = workspace ? workspace.id : "";
    const isStandard =
      Boolean(workspace) && (workspace!.kind ?? "standard") === "standard";
    const wasObserved = this.#nodeStateObserved;
    const prevUseNode = this.#useNode;
    const wasWaitingDns = this.#pendingWaitingDns;
    const prevStatus = this.#state?.status;

    this.#observeNodeState(state, activeWsId);
    this.#state = state;
    this.#reconcileDomainOwner(resolved);
    const nextUseNode = this.#workspaceUsesNode(workspace);
    this.#useNode = nextUseNode;

    if (this.#nodeStateObserved && !wasObserved) {
      this.#notifyLocalScopeChanged();
      if (nextUseNode !== prevUseNode) {
        if (!nextUseNode) {
          this.#clearLocalViewState();
          this.#serverFor = null;
          this.#serverDue = true;
        } else {
          this.#setStatus({ status: "starting" });
        }
        this.#hostedDeferredFor = null;
        this.#changed();
      }
      if (this.#worker) this.#wake(nextUseNode ? "node" : "refresh");
    } else if (!this.#nodeStateObserved) {
      if (this.#hostedDeferredFor !== null && state.status !== "starting") {
        this.#serverDue = true;
        if (this.#worker) this.#wake("refresh");
      }
      if (!this.#domainOtherAccount && isStandard) {
        this.#setStatus(
          state.status === "starting"
            ? { status: "starting" }
            : state.status === "unavailable" || state.status === "error"
              ? { status: "error", reason: state.reason ?? "" }
              : this.#status
        );
      }
    } else if (wasWaitingDns && !this.#pendingWaitingDns && this.#worker) {
      this.#wake("refresh");
    } else if (state.status === "ready" && prevStatus !== "ready" && this.#worker) {
      this.#wake("node");
    }
  }

  #stopNodeController(): void {
    if (!this.#nodeCtrl) return;
    const active = this.#nodeCtrl;
    this.#nodeCtrl = null;
    this.#ctx.runner.close(active.scope);
  }

  #startNodeController(): void {
    if (!this.#node || !this.#ctx.session.current()) return;
    this.#stopNodeController();
    const { runner } = this.#ctx;
    const scope = runner.child();
    const wakes = Effect.runSync(Queue.unbounded<"wake" | "change">());
    const ctrl = { scope, wakes };
    this.#nodeCtrl = ctrl;
    const epoch = this.#loadEpoch;
    const node = this.#node;
    runner.fork(
      this.#runNodeController(node, epoch, wakes).pipe(
        Effect.ensuring(
          Effect.sync(() => {
            if (this.#nodeCtrl === ctrl) {
              this.#nodeCtrl = null;
              runner.close(scope);
            }
          })
        )
      ),
      scope
    );
  }

  #signalNodeController(signal: "wake" | "change"): void {
    if (!this.#node || !this.#ctx.session.current()) return;
    if (!this.#nodeCtrl) {
      this.#startNodeController();
      return;
    }
    Queue.offerUnsafe(this.#nodeCtrl.wakes, signal);
  }

  #resetEnrollForRetry(): void {
    this.#refreshSeq += 1;
    this.#pageProbeFailed = false;
    this.#resetDomainVerify();
    this.#enrollAttempts = 0;
    this.#enrollBackoffPending = false;
    this.#enrollStopped = false;
    this.#clearBackoff();
    if (this.#confirmedDomain === "") {
      this.#pendingWaitingDns = false;
      this.#unconfiguredWorkspaceIds.clear();
    }
    this.#reconcileDomainOwner();
  }

  #isActiveStandardWorkspace(workspaceId: string): boolean {
    if (!workspaceId || !this.#ctx.session.current()) return false;
    const resolved = this.#workspaces.resolve("");
    return (
      resolved.status === "ready" &&
      Boolean(resolved.workspace) &&
      resolved.workspace!.id === workspaceId &&
      (resolved.workspace!.kind ?? "standard") === "standard"
    );
  }

  #waitNodeController(
    node: LocalDrivePorts,
    wakes: Queue.Queue<"wake" | "change">,
    epoch: number
  ): Effect.Effect<void> {
    return Effect.gen({ self: this }, function* () {
      if (this.#nextRetryAt === null) {
        yield* Queue.take(wakes);
        yield* Queue.clear(wakes);
        return;
      }
      const observeChange = (): Effect.Effect<boolean> =>
        node.state.pipe(
          Effect.result,
          Effect.map((read) => {
            if (epoch !== this.#loadEpoch) return true;
            if (Result.isSuccess(read)) {
              this.#applyObservedNodeState(read.success, this.#workspaces.resolve(""));
              if (
                (!this.#nextRetryIsPage && this.#confirmedDomain !== "") ||
                this.#nextRetryAt === null ||
                (this.#nextRetryIsPage && read.success.status !== "error")
              ) {
                this.#clearBackoff();
                return true;
              }
            }
            return this.#nextRetryAt === null;
          })
        );
      if (this.#nextRetryIsPage) {
        const waitMs = Math.max(0, this.#nextRetryAt - this.#ctx.now());
        const queued = yield* Queue.clear(wakes);
        if (queued.includes("wake") && this.#nextRetryAt === null) return;
        if (queued.includes("change")) {
          yield* Effect.sleep(Duration.millis(DRIVE_SETTLE_MS));
          if (epoch !== this.#loadEpoch) return;
          if (
            (yield* Queue.clear(wakes)).includes("wake") &&
            this.#nextRetryAt === null
          )
            return;
          if (yield* observeChange()) return;
          this.#nextRetryAt = this.#ctx.now() + waitMs;
        }
      }
      while (this.#nextRetryAt !== null && epoch === this.#loadEpoch) {
        const remaining = this.#nextRetryAt - this.#ctx.now();
        if (remaining <= 0) {
          this.#clearBackoff();
          return;
        }
        const sig = yield* Effect.raceFirst(
          Effect.sleep(Duration.millis(remaining)).pipe(Effect.as("timer" as const)),
          Queue.take(wakes)
        );
        if (epoch !== this.#loadEpoch) return;
        if (sig === "timer") {
          this.#clearBackoff();
          return;
        }
        const more = yield* Queue.clear(wakes);
        if ((sig === "wake" || more.includes("wake")) && this.#nextRetryAt === null)
          return;
        if ((sig === "change" || more.includes("change")) && (yield* observeChange()))
          return;
      }
    });
  }

  #runControllerRestart(
    node: LocalDrivePorts
  ): Effect.Effect<Result.Result<LocalDriveState, CoreError>> {
    return Effect.callback<Result.Result<LocalDriveState, CoreError>>((resume) => {
      let waiterActive = true;
      let settled = false;
      this.#nodeRestarting = true;
      void this.#ctx.runner.fork(
        this.#run(node, "restart", {}).pipe(
          Effect.result,
          Effect.tap((res) =>
            Effect.sync(() => {
              settled = true;
              this.#nodeRestarting = false;
              if (waiterActive) resume(Effect.succeed(res));
              else this.#signalNodeController("wake");
            })
          ),
          Effect.ensuring(
            Effect.sync(() => {
              if (!settled) {
                this.#nodeRestarting = false;
                if (!waiterActive) this.#signalNodeController("wake");
              }
            })
          )
        )
      );
      return Effect.sync(() => {
        waiterActive = false;
      });
    });
  }

  #runNodeController(
    node: LocalDrivePorts,
    epoch: number,
    wakes: Queue.Queue<"wake" | "change">
  ): Effect.Effect<void> {
    return Effect.gen({ self: this }, function* () {
      yield* this.#ctx.host.yieldTurn;
      while (epoch === this.#loadEpoch && this.#ctx.session.current()) {
        const next = yield* this.#stepNodeController(node, epoch);
        if (epoch !== this.#loadEpoch || next === "stop") return;
        if (next === "again") continue;
        yield* this.#waitNodeController(node, wakes, epoch);
      }
    });
  }

  #stepNodeController(
    node: LocalDrivePorts,
    epoch: number
  ): Effect.Effect<"wait" | "idle" | "again" | "stop"> {
    return Effect.gen({ self: this }, function* () {
      if (this.#nodeRestarting) return "idle";
      yield* this.#ensureDomainOwnersLoaded();
      if (epoch !== this.#loadEpoch) return "stop";
      if (this.#nodeRestarting) return "idle";
      if (!this.#domainOwnersLoaded) {
        const ws = this.#workspaces.resolve("");
        const wsId =
          ws.status === "ready" && (ws.workspace?.kind ?? "standard") === "standard"
            ? (ws.workspace?.id ?? "")
            : "";
        return this.#canEnrollWorkspace(wsId) ? this.#scheduleEnrollRetry() : "idle";
      }

      const read = yield* node.state.pipe(Effect.result);
      if (epoch !== this.#loadEpoch) return "stop";
      if (this.#nodeRestarting) return "idle";
      const resolved = this.#workspaces.resolve("");
      const workspace = resolved.status === "ready" ? resolved.workspace : null;
      const wsId =
        workspace && (workspace.kind ?? "standard") === "standard" ? workspace.id : "";
      if (Result.isFailure(read)) {
        this.#nodeProbeError = read.failure.message;
        if (this.#pendingZone !== null && this.#pendingWaitingDns) {
          this.#pendingWaitingDns = false;
          if (this.#pendingZone.workspaceId === wsId) {
            this.#advanceEnrollAttempt();
            this.#enrollBackoffPending = true;
          }
          this.#notifyLocalScopeChanged();
        }
        if (!this.#domainOtherAccount && wsId !== "") {
          this.#setStatus({ status: "error", reason: read.failure.message });
          if (this.#hostedDeferredFor !== null && this.#worker) this.#wake("refresh");
        }
        if (
          this.#confirmedDomain !== "" &&
          this.#worker !== null &&
          this.#useNode &&
          this.#pageRestarts < DRIVE_NODE_RESTARTS
        ) {
          this.#pageProbeFailed = false;
          if (this.#nodeRestarting) return "idle";
          this.#pageRestarts += 1;
          yield* this.#runControllerRestart(node);
          if (epoch !== this.#loadEpoch) return "stop";
          this.#scheduleBackoff(
            DRIVE_NODE_RESTART_BACKOFF_MS * 2 ** (this.#pageRestarts - 1),
            true
          );
          return "wait";
        }
        return this.#canEnrollWorkspace(wsId) ? this.#scheduleEnrollRetry() : "idle";
      }

      this.#nodeProbeError = null;
      let state = read.success;
      this.#applyObservedNodeState(state, resolved);

      // Branch 1: Already bound to a confirmed domain — only restart on Drive page errors (up to 5 times).
      if (this.#confirmedDomain !== "") {
        const probeFailed = this.#pageProbeFailed;
        this.#pageProbeFailed = false;
        if (
          probeFailed &&
          this.#worker !== null &&
          this.#useNode &&
          this.#pageRestarts < DRIVE_NODE_RESTARTS
        ) {
          if (this.#nodeRestarting) return "idle";
          this.#pageRestarts += 1;
          yield* this.#runControllerRestart(node);
          if (epoch !== this.#loadEpoch) return "stop";
          this.#scheduleBackoff(
            DRIVE_NODE_RESTART_BACKOFF_MS * 2 ** (this.#pageRestarts - 1),
            true
          );
          return "wait";
        }
        if (state.status === "ready") {
          if (this.#status.status !== "ready" && this.#worker) this.#wake("node");
          return "idle";
        }
        if (
          state.status === "error" &&
          this.#worker !== null &&
          this.#useNode &&
          this.#pageRestarts < DRIVE_NODE_RESTARTS
        ) {
          if (this.#nodeRestarting) return "idle";
          this.#pageRestarts += 1;
          this.#setStatus({ status: "starting" });
          const restarted = yield* this.#runControllerRestart(node);
          if (epoch !== this.#loadEpoch) return "stop";
          let errReason = state.reason ?? "";
          if (Result.isSuccess(restarted)) {
            this.#applyObservedNodeState(
              restarted.success,
              this.#workspaces.resolve("")
            );
            if (
              restarted.success.status === "ready" ||
              restarted.success.status === "starting"
            ) {
              if (restarted.success.status === "ready") this.#pageRestarts = 0;
              else this.#setStatus({ status: "starting" });
              if (this.#worker) this.#wake("node");
              return "idle";
            }
            errReason = restarted.success.reason ?? errReason;
          }
          this.#setStatus({ status: "error", reason: errReason });
          if (this.#pageRestarts < DRIVE_NODE_RESTARTS) {
            this.#scheduleBackoff(
              DRIVE_NODE_RESTART_BACKOFF_MS * 2 ** (this.#pageRestarts - 1),
              true
            );
            return "wait";
          }
        }
        return "idle";
      }

      // Branch 2: Unbound node — cold-start recovery & enrollment.
      if (
        (this.#pendingZone !== null && this.#pendingWaitingDns) ||
        !this.#canEnrollWorkspace(wsId) ||
        state.status === "starting" ||
        state.status === "unavailable"
      ) {
        return "idle";
      }

      let keyInfo = this.#keyFromState(state);
      const pageColdRestart =
        !keyInfo &&
        !this.#knownKey &&
        state.status === "error" &&
        this.#worker !== null &&
        !this.#nodeStateObserved &&
        this.#pageRestarts < DRIVE_NODE_RESTARTS;

      if (this.#enrollBackoffPending && !pageColdRestart) {
        this.#enrollBackoffPending = false;
        this.#scheduleBackoff(this.#enrollRetryDelayMs(), false);
        return "wait";
      }

      if (!keyInfo && state.status === "error") {
        if (this.#knownKey) {
          keyInfo = this.#knownKey;
        } else {
          if (this.#nodeRestarting) return "idle";
          if (pageColdRestart) {
            this.#pageRestarts += 1;
            this.#setStatus({ status: "starting" });
          }
          const restarted = yield* this.#runControllerRestart(node);
          if (epoch !== this.#loadEpoch || !this.#isActiveStandardWorkspace(wsId))
            return "stop";
          const activePageCold = pageColdRestart && this.#worker !== null;
          let errReason = state.reason ?? "";
          if (Result.isSuccess(restarted)) {
            state = restarted.success;
            this.#applyObservedNodeState(state, this.#workspaces.resolve(""));
            if (this.#confirmedDomain !== "") {
              this.#pageRestarts = 0;
              return "idle";
            }
            if (state.status === "starting") {
              if (this.#pendingZone?.workspaceId === wsId)
                this.#pendingWaitingDns = true;
              if (activePageCold) {
                this.#enrollBackoffPending = false;
              } else {
                if (!pageColdRestart || this.#enrollAttempts === 0) {
                  this.#advanceEnrollAttempt();
                }
                this.#enrollBackoffPending = true;
              }
              this.#notifyLocalScopeChanged();
              if (this.#worker) this.#wake("node");
              return "idle";
            }
            keyInfo = this.#keyFromState(state);
            if (keyInfo) {
              this.#enrollBackoffPending = false;
            }
            errReason = state.reason ?? errReason;
          }
          if (!keyInfo) {
            if (this.#worker) this.#setStatus({ status: "error", reason: errReason });
            if (activePageCold && this.#pageRestarts < DRIVE_NODE_RESTARTS) {
              this.#scheduleBackoff(
                DRIVE_NODE_RESTART_BACKOFF_MS * 2 ** (this.#pageRestarts - 1),
                true
              );
              return "wait";
            }
            if (pageColdRestart) {
              if (this.#enrollAttempts === 0) this.#advanceEnrollAttempt();
              this.#enrollBackoffPending = false;
              this.#scheduleBackoff(this.#enrollRetryDelayMs(), false);
              return "wait";
            }
            return state.status === "error" ? this.#scheduleEnrollRetry() : "idle";
          }
        }
      }

      if (!keyInfo) return "idle";
      const account = this.#ctx.session.current();
      const lease = this.#ctx.session.lease();
      if (!account || !lease) return "idle";
      const startRefreshSeq = this.#refreshSeq;
      const startNk = keyInfo.nk;

      const outcome = yield* this.#enrollOnce(
        node,
        state,
        keyInfo,
        wsId,
        epoch,
        account,
        lease,
        startRefreshSeq
      );
      if (epoch !== this.#loadEpoch || !this.#isActiveStandardWorkspace(wsId))
        return "stop";
      const stale =
        this.#refreshSeq !== startRefreshSeq ||
        (this.#knownKey !== null && this.#knownKey.nk !== startNk);
      if (outcome.kind === "done") {
        if (!outcome.confirmed && stale) {
          return this.#ctx.session.current() ? "again" : "idle";
        }
        if (outcome.state) {
          this.#state = outcome.state;
          if (this.#worker) this.#wake("node");
        }
        if (outcome.confirmed) this.#noteConfirmedDomain(outcome.domain, wsId);
        else this.#unconfiguredWorkspaceIds.add(wsId);
        return "idle";
      }
      if (outcome.kind === "waiting") {
        this.#state = outcome.state;
        if (this.#worker) this.#wake("node");
        this.#pendingZone = { workspaceId: wsId, domain: outcome.domain };
        this.#pendingWaitingDns = true;
        this.#pendingPersisted = true;
        this.#notifyLocalScopeChanged();
        return "idle";
      }
      if (outcome.kind === "cancelled" || stale) {
        return this.#ctx.session.current() ? "again" : "idle";
      }
      if (outcome.kind === "stop") {
        this.#enrollStopped = true;
        return "idle";
      }
      if (
        !outcome.setDomainAttempted &&
        state.status === "error" &&
        this.#pendingPersisted &&
        this.#pendingZone?.workspaceId === wsId
      ) {
        if (this.#nodeRestarting) return "idle";
        const restarted = yield* this.#runControllerRestart(node);
        if (epoch !== this.#loadEpoch || !this.#isActiveStandardWorkspace(wsId))
          return "stop";
        if (Result.isSuccess(restarted)) {
          this.#applyObservedNodeState(restarted.success, this.#workspaces.resolve(""));
          if (this.#confirmedDomain !== "") {
            if (this.#worker) this.#wake("node");
            return "idle";
          }
          if (restarted.success.status === "starting") {
            this.#pendingWaitingDns = true;
            this.#notifyLocalScopeChanged();
            if (this.#worker) this.#wake("node");
            return "idle";
          }
        }
      }
      return this.#scheduleEnrollRetry();
    });
  }

  #loadNode(
    node: LocalDrivePorts,
    epoch: number,
    workspaceId: string
  ): Effect.Effect<void> {
    return Effect.gen({ self: this }, function* () {
      if (this.#nodeRestarting) {
        this.#setStatus({ status: "starting" });
        return;
      }
      yield* this.#ensureDomainOwnersLoaded();
      if (epoch !== this.#loadEpoch) return;
      const read = yield* node.state.pipe(Effect.result);
      if (epoch !== this.#loadEpoch || this.#nodeRestarting) return;
      if (Result.isFailure(read)) {
        this.#setStatus({ status: "error", reason: read.failure.message });
        if (
          this.#nextRetryAt === null &&
          !this.#nodeRestarting &&
          (this.#confirmedDomain === "" || this.#pageRestarts < DRIVE_NODE_RESTARTS)
        ) {
          if (this.#confirmedDomain !== "") {
            this.#pageProbeFailed = true;
          }
          this.#signalNodeController("wake");
        }
        return;
      }
      const state = read.success;
      const domainChanged =
        state.domain !== "" &&
        state.domain.trim().toLowerCase() !==
          this.#confirmedDomain.trim().toLowerCase();
      const keyChanged =
        state.domain === "" &&
        state.origin.startsWith("key:") &&
        (this.#knownKey === null || `key:${this.#knownKey.nk}` !== state.origin);
      if (domainChanged || keyChanged) {
        this.#signalNodeController("change");
      }
      if (domainChanged) {
        return;
      }
      if (
        this.#domainOtherAccount ||
        (this.#confirmedDomain !== "" &&
          (this.#domainWorkspaceId === null ||
            (workspaceId !== "" && this.#domainWorkspaceId !== workspaceId)))
      ) {
        return;
      }
      const prevRoot = this.#state?.localRoot ?? "";
      this.#state = state;
      if (state.localRoot !== prevRoot) this.#changed();
      if (state.status !== "ready") {
        this.#setStatus(
          state.status === "starting"
            ? { status: "starting" }
            : { status: "error", reason: state.reason ?? "" }
        );
        if (
          state.status === "error" &&
          this.#nextRetryAt === null &&
          workspaceId &&
          this.#isActiveStandardWorkspace(workspaceId)
        ) {
          this.#signalNodeController("wake");
        }
        return;
      }
      if (
        !state.domain &&
        this.#nextRetryAt === null &&
        workspaceId &&
        this.#isActiveStandardWorkspace(workspaceId) &&
        state.origin.startsWith("key:")
      ) {
        this.#signalNodeController("wake");
      }
      const listed = yield* this.#listNode(node, state).pipe(Effect.result);
      if (epoch !== this.#loadEpoch) return;
      if (Result.isFailure(listed)) {
        this.#setStatus({ status: "error", reason: listed.failure.message });
        return;
      }
      // A listing read again keeps the rows that did not change (core-kernel keep.ts).
      this.#nodeSpaces = share(this.#nodeSpaces, listed.success.spaces);
      this.#nodeFiles = share(this.#nodeFiles, listed.success.files);
      this.#devices = share(this.#devices, devicesOf(state, listed.success.files));
      if (this.#origin && !this.#devices.some((device) => device.id === this.#origin))
        this.#origin = null;
      this.#pageRestarts = 0;
      this.#pageProbeFailed = false;
      const prevStatus = this.#status.status;
      this.#setStatus({ status: "ready" });
      if (prevStatus === "ready") this.#changed();
      this.#startAutoAdopt(
        node,
        listed.success.adopt,
        state.origin,
        new Set(state.pins),
        epoch
      );
    });
  }

  /**
   * Single enrollment attempt for a node named by its key (or recovering from a 5-min DNS name-wait error
   * using cached `#knownKey`): binds strictly to the starting `account` lease instance so a same-account
   * lease rotation after `PUT /devices/current` cancels before persisting ownership or calling `setDomain`.
   */
  #enrollOnce(
    node: LocalDrivePorts,
    state: LocalDriveState,
    keyInfo: { nk: string; deviceName: string },
    workspaceId: string,
    epoch: number,
    account: Account,
    lease: unknown,
    startRefreshSeq: number
  ): Effect.Effect<
    | { kind: "done"; confirmed: true; domain: string; state: LocalDriveState | null }
    | { kind: "done"; confirmed: false; state: LocalDriveState | null }
    | { kind: "waiting"; domain: string; state: LocalDriveState }
    | { kind: "retry"; setDomainAttempted?: boolean }
    | { kind: "stop" }
    | { kind: "cancelled" }
  > {
    type Outcome =
      | {
          kind: "done";
          confirmed: true;
          domain: string;
          state: LocalDriveState | null;
        }
      | { kind: "done"; confirmed: false; state: LocalDriveState | null }
      | { kind: "waiting"; domain: string; state: LocalDriveState }
      | { kind: "retry"; setDomainAttempted?: boolean }
      | { kind: "stop" }
      | { kind: "cancelled" };
    let setDomainAttempted = false;
    if (state.domain) {
      return Effect.succeed<Outcome>({
        kind: "done",
        confirmed: true,
        domain: state.domain,
        state: null,
      });
    }
    const startNk = keyInfo.nk;
    const stillCurrent = (): boolean =>
      epoch === this.#loadEpoch &&
      this.#ctx.session.current() === account &&
      this.#ctx.session.lease() === lease &&
      this.#isActiveStandardWorkspace(workspaceId);
    const staleAttempt = (): boolean =>
      !stillCurrent() ||
      this.#refreshSeq !== startRefreshSeq ||
      (this.#knownKey !== null && this.#knownKey.nk !== startNk);
    const expectedOrigin = `key:${startNk}`;
    const stateCompatible = (latest: LocalDriveState): boolean => {
      if (latest.status === "ready") return latest.origin === expectedOrigin;
      if (latest.status === "error") {
        return latest.origin === "" || latest.origin === expectedOrigin;
      }
      return false;
    };
    return enrollNode(
      this.#ctx,
      startNk,
      keyInfo.deviceName,
      workspaceId,
      () => {
        if (staleAttempt()) {
          return Effect.succeed({ kind: "cancelled" as const });
        }
        return node.state.pipe(
          Effect.result,
          Effect.map((latest) => {
            if (staleAttempt()) {
              return { kind: "cancelled" as const };
            }
            if (Result.isFailure(latest)) {
              return { kind: "retry" as const };
            }
            if (latest.success.domain) {
              return { kind: "already_enrolled" as const, state: latest.success };
            }
            if (!stateCompatible(latest.success)) {
              return { kind: "retry" as const };
            }
            return { kind: "proceed" as const };
          })
        );
      },
      (orgSlug) => {
        this.#orgSlugs.set(workspaceId, orgSlug);
      }
    ).pipe(
      Effect.flatMap((result): Effect.Effect<Outcome, CoreError> => {
        if (result.status === "already_enrolled") {
          return Effect.succeed<Outcome>({
            kind: "done",
            confirmed: true,
            domain: result.state.domain,
            state: result.state,
          });
        }
        if (result.status === "cancelled") {
          return Effect.succeed<Outcome>({ kind: "cancelled" });
        }
        if (result.status === "unconfigured") {
          if (staleAttempt()) {
            return Effect.succeed<Outcome>({ kind: "cancelled" });
          }
          return Effect.succeed<Outcome>({
            kind: "done",
            confirmed: false,
            state: null,
          });
        }
        if (result.status !== "enrolled") {
          return Effect.succeed<Outcome>({ kind: "retry" });
        }
        if (staleAttempt()) {
          return Effect.succeed<Outcome>({ kind: "cancelled" });
        }
        return this.#recordDomainOwnerEffect(
          result.domain,
          workspaceId,
          () => !staleAttempt()
        ).pipe(
          Effect.andThen(node.state.pipe(Effect.result)),
          Effect.flatMap((latest): Effect.Effect<Outcome, CoreError> => {
            if (staleAttempt()) {
              return Effect.succeed<Outcome>({ kind: "cancelled" });
            }
            if (Result.isFailure(latest)) {
              return Effect.succeed<Outcome>({ kind: "retry" });
            }
            if (latest.success.domain) {
              return Effect.succeed<Outcome>({
                kind: "done",
                confirmed: true,
                domain: latest.success.domain,
                state: latest.success,
              });
            }
            if (!stateCompatible(latest.success)) {
              return Effect.succeed<Outcome>({ kind: "retry" });
            }
            this.#pendingZone = { workspaceId, domain: result.domain };
            this.#notifyLocalScopeChanged();
            setDomainAttempted = true;
            return this.#run(node, "setDomain", { domain: result.domain }).pipe(
              Effect.catch((err: CoreError) => {
                if (err.message.includes("domain_persisted:")) {
                  this.#pendingPersisted = true;
                } else if (
                  !this.#pendingPersisted &&
                  !this.#pendingWaitingDns &&
                  this.#pendingZone?.workspaceId === workspaceId
                ) {
                  this.#pendingZone = null;
                  this.#notifyLocalScopeChanged();
                }
                return Effect.fail(err);
              }),
              Effect.map((nextState): Outcome => {
                // Local setDomain already persisted to synchronicity.db: only drop on epoch/workspace change,
                // never discard a confirmed/waiting local transition because of a same-account HTTP lease rotation.
                if (
                  epoch !== this.#loadEpoch ||
                  !this.#isActiveStandardWorkspace(workspaceId)
                ) {
                  return { kind: "cancelled" };
                }
                if (nextState.domain) {
                  return {
                    kind: "done",
                    confirmed: true,
                    domain: nextState.domain,
                    state: nextState,
                  };
                }
                if (nextState.status === "starting") {
                  this.#pendingPersisted = true;
                  return {
                    kind: "waiting",
                    domain: result.domain,
                    state: nextState,
                  };
                }
                return { kind: "retry", setDomainAttempted: true };
              })
            );
          })
        );
      }),
      Effect.catch((err: CoreError): Effect.Effect<Outcome> => {
        if (staleAttempt()) {
          return Effect.succeed<Outcome>({ kind: "cancelled" });
        }
        const isStop =
          err.status === 400 ||
          err.status === 401 ||
          err.status === 403 ||
          (err.status === 409 &&
            (err.code === "device_org_conflict" || err.code === "device_conflict"));
        if (isStop) {
          return node.state.pipe(
            Effect.result,
            Effect.map((latest): Outcome => {
              if (staleAttempt()) return { kind: "cancelled" };
              if (Result.isSuccess(latest)) {
                if (latest.success.domain) {
                  return {
                    kind: "done",
                    confirmed: true,
                    domain: latest.success.domain,
                    state: latest.success,
                  };
                }
                const latestKey = this.#keyFromState(latest.success);
                if (latestKey && latestKey.nk !== startNk) {
                  return { kind: "cancelled" };
                }
              }
              return { kind: "stop" };
            })
          );
        }
        return Effect.succeed<Outcome>({ kind: "retry", setDomainAttempted });
      })
    );
  }

  #listNode(
    node: LocalDrivePorts,
    state: LocalDriveState
  ): Effect.Effect<
    { spaces: DriveSpace[]; files: DriveFile[]; adopt: AutoAdoptPlan[] },
    CoreError
  > {
    return Effect.gen({ self: this }, function* () {
      const listed = listedSpaces(state);
      const spaces = listed.map((space) => spaceToDrive(space, state));
      const pins = new Set(state.pins);
      const origin =
        this.#origin && state.origins.includes(this.#origin)
          ? this.#origin
          : state.origin;
      const policy = origin !== state.origin ? `origin=${origin}` : this.#policy;
      const files: DriveFile[] = [];
      const adopt: AutoAdoptPlan[] = [];
      for (const space of listed) {
        const spaceFiles = yield* this.#listSpace(
          node,
          space.id,
          policy,
          pins,
          MAX_FILES - files.length
        );
        files.push(...spaceFiles);
        // A space this device publishes and keeps in sync takes the cluster's files as they appear,
        // adopted asynchronously after the listing is shown so bulk sync never stalls the UI.
        if (space.sourcePath && space.autoAdopt && !space.sourcePaused) {
          if (policy === "newest") {
            const candidates = spaceFiles.filter(
              (file) => (file.versionCount ?? 1) === 1 && file.deviceId !== state.origin
            );
            if (candidates.length > 0) adopt.push({ spaceId: space.id, candidates });
          } else {
            adopt.push({ spaceId: space.id });
          }
        }
      }
      return { spaces, files, adopt };
    });
  }

  #listSpace(
    node: LocalDrivePorts,
    space: string,
    policy: string,
    pins: ReadonlySet<string>,
    room: number
  ): Effect.Effect<DriveFile[], CoreError> {
    return Effect.gen(function* () {
      const files: DriveFile[] = [];
      let cursor = "";
      while (files.length < room) {
        const page = yield* node
          .list({ space, policy, limit: PAGE, ...(cursor ? { cursor } : {}) })
          .pipe(Effect.mapError(CoreError.host));
        for (const entry of page.entries)
          if (entry.kind === "file")
            files.push(entryToFile(space, entry, pins.has(`${space}/${entry.path}`)));
        // The listing ends with no cursor; a short page may still have more behind it.
        if (!page.nextCursor) break;
        if (page.nextCursor === cursor)
          return yield* Effect.fail(
            new CoreError("bad_response", "The node repeated a listing cursor.")
          );
        cursor = page.nextCursor;
      }
      return files.slice(0, room);
    });
  }

  /**
   * Takes into this device's folder every path only other devices hold, one at a time, and counts the space's shape:
   * a path this device deleted keeps its tombstone, and a path the devices disagree about is left for the versions.
   */
  #adoptFromCluster(
    node: LocalDrivePorts,
    space: string,
    files: readonly DriveFile[],
    origin: string,
    options?: { epoch?: number; bestEffort?: boolean }
  ): Effect.Effect<DriveAdoptionCounts, CoreError> {
    return Effect.gen({ self: this }, function* () {
      const counts: DriveAdoptionCounts = {
        adopt: 0,
        current: 0,
        differing: 0,
        skipped: 0,
      };
      const epoch = options?.epoch;
      const bestEffort = options?.bestEffort === true;
      for (const file of files) {
        if (epoch !== undefined && (epoch !== this.#loadEpoch || !this.#useNode))
          return counts;
        if ((file.versionCount ?? 1) > 1) {
          counts.differing += 1;
          continue;
        }
        if (file.deviceId === origin) {
          counts.current += 1;
          continue;
        }
        const path = fullPath(file);
        const versionsResult = yield* this.#run(node, "versions", { space, path }).pipe(
          Effect.result
        );
        if (Result.isFailure(versionsResult)) {
          if (bestEffort) {
            counts.skipped += 1;
            continue;
          }
          return yield* Effect.fail(versionsResult.failure);
        }
        if (epoch !== undefined && (epoch !== this.#loadEpoch || !this.#useNode))
          return counts;
        if (
          versionsResult.success.some(
            (v) => v.kind === "tombstone" && attestedBy(v, origin)
          )
        ) {
          counts.skipped += 1;
          continue;
        }
        const adoptedResult = yield* this.#run(node, "adopt", {
          space,
          path,
          select: `origin=${file.deviceId}`,
          automatic: true,
        }).pipe(Effect.result);
        if (Result.isFailure(adoptedResult)) {
          if (bestEffort) {
            counts.skipped += 1;
            continue;
          }
          return yield* Effect.fail(adoptedResult.failure);
        }
        if (adoptedResult.success.skipped) counts.skipped += 1;
        else counts.adopt += 1;
      }
      return counts;
    });
  }

  #loadHosted(
    account: Account,
    workspace: {
      id: string;
      groupId: string;
      kind?: string | undefined;
      name: string;
      orgName?: string | null | undefined;
    },
    epoch: number
  ): Effect.Effect<void> {
    const spaceName =
      workspace.kind === "team"
        ? workspace.orgName || workspace.name || "Drive"
        : "Drive";
    return Effect.gen({ self: this }, function* () {
      const files: DriveFile[] = [];
      let cursor = "";
      let writable = false;
      let truncated = false;
      while (files.length < MAX_FILES) {
        const path = cursor
          ? `${route`/v1/comma/groups/${workspace.groupId}/drive/tree`}?cursor=${encodeURIComponent(cursor)}`
          : route`/v1/comma/groups/${workspace.groupId}/drive/tree`;
        const tree = yield* this.#ctx.api.request(
          account,
          "GET",
          path,
          hostedTreeSchema
        );
        if (epoch !== this.#loadEpoch) return;
        writable = tree.writable === true;
        for (const entry of tree.entries) {
          if (entry.kind !== "file") continue;
          if (files.length >= MAX_FILES) {
            truncated = true;
            break;
          }
          const slash = entry.path.lastIndexOf("/");
          const modifiedAt = (entry.modified_at ?? 0) * 1000;
          const size = entry.size ?? 0;
          files.push({
            // Organization Drive returns an ETag; legacy hosted replicas fall back to size and time.
            contentsHash: entry.etag ?? `${size}:${modifiedAt}`,
            deviceId: "",
            id: driveFileIdFor(HOSTED_SPACE, entry.path),
            modifiedAt,
            name: entry.name,
            sizeBytes: size,
            spaceId: HOSTED_SPACE,
            writable,
            ...(slash === -1 ? {} : { folderPath: entry.path.slice(0, slash) }),
          });
        }
        const nextCursor = tree.next_cursor ?? "";
        if (!nextCursor) {
          truncated = truncated || tree.truncated === true;
          break;
        }
        if (nextCursor === cursor || files.length >= MAX_FILES) {
          truncated = true;
          break;
        }
        cursor = nextCursor;
      }
      if (epoch !== this.#loadEpoch) return;
      this.#hostedWritable = writable;
      this.#hostedWorkspaceId = workspace.id;
      this.#hosted = share(this.#hosted, {
        spaces: [
          {
            id: HOSTED_SPACE,
            name: spaceName,
            remote: true,
            writable,
            synced: true,
            workspaceId: workspace.id,
            ...(truncated ? { truncated: true } : {}),
          },
        ],
        files,
      });
    }).pipe(
      Effect.catch(() =>
        Effect.sync(() => {
          if (epoch === this.#loadEpoch) {
            this.#hosted = empty;
            this.#hostedWritable = false;
            this.#hostedWorkspaceId = null;
          }
        })
      )
    );
  }

  #docName(workspaceId: string): string {
    return `drive:${workspaceId}`;
  }

  #hydrateFromDoc(
    accountArg?: Account,
    workspaceArg?: { id: string; groupId: string } | null
  ): void {
    const account = accountArg ?? this.#ctx.session.current();
    if (!account) return;
    const workspace =
      workspaceArg ??
      (() => {
        const w = this.#workspaces.resolveForAccount(account, "");
        return w ? { id: w.id, groupId: w.group_id } : null;
      })();
    if (!workspace) return;
    if (
      this.#hosted.spaces.length > 0 ||
      this.#system?.groupId === workspace.groupId ||
      this.#taskFiles?.groupId === workspace.groupId
    )
      return;
    const saved = account.doc<{
      groupId: string;
      hosted?: typeof empty;
      system?: { groupId: string; files: DriveFile[] } | null;
      taskFiles?: { groupId: string; files: DriveFile[] } | null;
    }>(this.#docName(workspace.id))?.value;
    if (!saved || saved.groupId !== workspace.groupId) return;
    if (!this.#useNode && saved.hosted && saved.hosted.spaces.length > 0) {
      this.#hosted = share(this.#hosted, saved.hosted);
      this.#hostedWritable = saved.hosted.spaces.some(
        (space) => space.id === HOSTED_SPACE && space.writable === true
      );
      this.#hostedWorkspaceId = workspace.id;
    }
    if (saved.system && saved.system.groupId === workspace.groupId)
      this.#system = share(this.#system, saved.system);
    if (saved.taskFiles && saved.taskFiles.groupId === workspace.groupId)
      this.#taskFiles = share(this.#taskFiles, saved.taskFiles);
  }

  #saveToDoc(account: Account, workspaceId: string, groupId: string): void {
    if (account.closed) return;
    account.putDoc(
      this.#docName(workspaceId),
      {
        groupId,
        hosted: this.#useNode ? empty : this.#hosted,
        system: this.#system?.groupId === groupId ? this.#system : null,
        taskFiles: this.#taskFiles?.groupId === groupId ? this.#taskFiles : null,
      },
      this.#ctx.now()
    );
  }

  #loadSystem(
    account: Account,
    workspaceId: string,
    groupId: string,
    epoch: number
  ): Effect.Effect<void> {
    return loadSystemFiles(this.#ctx, account, {
      groupId,
      workspaceId,
      skills: this.#skills.list(workspaceId).pipe(Effect.orElseSucceed(() => [])),
    }).pipe(
      Effect.map((files) => {
        if (epoch !== this.#loadEpoch) return;
        this.#system = share(this.#system, { groupId, files });
      }),
      Effect.ignore
    );
  }

  #loadTaskFiles(
    account: Account,
    groupId: string,
    epoch: number
  ): Effect.Effect<void> {
    return loadTaskFiles(this.#ctx, account, groupId).pipe(
      Effect.map((files) => {
        if (epoch !== this.#loadEpoch) return;
        this.#taskFiles = share(this.#taskFiles, { groupId, files });
      }),
      // A failed read keeps what this Group showed, never another Group's files.
      Effect.catch(() =>
        Effect.sync(() => {
          if (epoch === this.#loadEpoch && this.#taskFiles?.groupId !== groupId)
            this.#taskFiles = null;
        })
      )
    );
  }

  // ---- reading and changing

  #file(id: string): DriveFile | undefined {
    return (
      this.#nodeFiles.find((file) => file.id === id) ??
      this.#hosted.files.find((file) => file.id === id) ??
      this.#system?.files.find((file) => file.id === id) ??
      this.#taskFiles?.files.find((file) => file.id === id)
    );
  }

  #requireNode(): Effect.Effect<LocalDrivePorts, CoreError> {
    return this.#node && this.#useNode
      ? Effect.succeed(this.#node)
      : Effect.fail(new CoreError("unavailable", "This Drive is read-only here."));
  }

  #nodeFile(
    id: string
  ): Effect.Effect<{ node: LocalDrivePorts; file: DriveFile }, CoreError> {
    return this.#requireNode().pipe(
      Effect.flatMap((node) => {
        const file = this.#nodeFiles.find((entry) => entry.id === id);
        return file
          ? Effect.succeed({ node, file })
          : Effect.fail(new CoreError("not_found", "The file is not in Drive."));
      })
    );
  }

  #run<O extends keyof import("../host.ts").LocalDriveOps>(
    node: LocalDrivePorts,
    op: O,
    input: import("../host.ts").LocalDriveOps[O]["input"]
  ): Effect.Effect<import("../host.ts").LocalDriveOps[O]["result"], CoreError> {
    return node.run(op, input).pipe(Effect.mapError((error) => refused(error.message)));
  }

  #writable(space: string): Effect.Effect<void, CoreError> {
    if (!this.#useNode && space === HOSTED_SPACE && this.#hostedWritable)
      return Effect.void;
    if (!this.#useNode)
      return Effect.fail(
        new CoreError("read_only", "This Drive space is read-only on this device.")
      );
    const state = this.#state;
    const known = state?.spaces.find((entry) => entry.id === space);
    const defaultSource =
      state && space === state.defaultSpace && state.localRoot !== "" && !known;
    return known?.writable || defaultSource
      ? Effect.void
      : Effect.fail(
          new CoreError("read_only", "This Drive space is read-only on this device.")
        );
  }

  #readVersions(id: string): Effect.Effect<DriveFileVersion[], CoreError> {
    return Effect.gen({ self: this }, function* () {
      const file = this.#file(id);
      if (!file || file.system || this.#hostedFile(file)) return [];
      const kept = this.#versions.get(id);
      if (kept && kept.hash === file.contentsHash) return kept.versions;
      if ((file.versionCount ?? 1) < 2) return [];
      const { node } = yield* this.#nodeFile(id);
      const read = yield* this.#run(node, "versions", {
        space: file.spaceId,
        path: fullPath(file),
      });
      const versions = versionsToDrive(read, file, [
        this.#state?.origin ?? "",
        ...this.#devices.map((device) => device.id),
      ]);
      this.#versions.set(id, { hash: file.contentsHash, versions });
      this.#changed();
      return versions;
    });
  }

  #adoptNewest(ids: readonly string[]): Effect.Effect<DriveFile[], CoreError> {
    return Effect.forEach(ids, (id) =>
      this.#nodeFile(id).pipe(
        Effect.tap(({ file }) => this.#writable(file.spaceId)),
        Effect.tap(({ node, file }) =>
          this.#run(node, "adopt", {
            space: file.spaceId,
            path: fullPath(file),
            select: "newest",
          })
        ),
        Effect.map(({ file }) => file)
      )
    );
  }

  #delete(id: string, expectedHash?: string): Effect.Effect<void, CoreError> {
    return Effect.gen({ self: this }, function* () {
      const file = this.#file(id);
      if (!file)
        return yield* Effect.fail(
          new CoreError("not_found", "The file is not in Drive.")
        );
      if (file.system) {
        const account = yield* this.#ctx.session.account();
        this.#serverDue = true;
        return yield* deleteSystemFile(this.#ctx, account, file);
      }
      if (this.#hostedFile(file) && this.#hostedWritable) {
        yield* this.#writable(file.spaceId);
        const groupId = this.#hostedGroup();
        if (!groupId)
          return yield* Effect.fail(
            new CoreError("unavailable", "This Drive is read-only here.")
          );
        const account = yield* this.#ctx.session.account();
        const etag = expectedHash ?? file.contentsHash;
        const query = etag
          ? `path=${encodeURIComponent(fullPath(file))}&expected_etag=${encodeURIComponent(etag)}`
          : `path=${encodeURIComponent(fullPath(file))}`;
        this.#serverDue = true;
        yield* this.#ctx.api
          .raw(
            account,
            "DELETE",
            `${route`/v1/comma/groups/${groupId}/drive/file`}?${query}`
          )
          .pipe(
            Effect.tapError((error) =>
              error.code === "changed" || error.status === 409
                ? Effect.sync(() => this.#wake("refresh"))
                : Effect.void
            )
          );
        return;
      }
      const { node } = yield* this.#nodeFile(id);
      yield* this.#writable(file.spaceId);
      yield* this.#run(node, "delete", { space: file.spaceId, path: fullPath(file) });
    });
  }

  #setSpaceSynced(
    spaceId: string,
    synced: boolean
  ): Effect.Effect<DriveAdoptionCounts | null, CoreError> {
    return Effect.gen({ self: this }, function* () {
      const node = yield* this.#requireNode();
      const state = this.#state;
      const space = this.#nodeSpaces.find((entry) => entry.id === spaceId);
      if (!state || !space)
        return yield* Effect.fail(new CoreError("not_found", "No such space."));
      this.#stopAutoAdopt();
      const epoch = this.#loadEpoch;
      // What the write will do is decided before it runs: paths only other devices have land, and paths the cluster
      // disagrees about are left and recorded as failed, so the history can retry them with the cluster's copy.
      const files = this.#nodeFiles.filter((file) => file.spaceId === spaceId);
      const arriving = files.filter((file) => file.deviceId !== state.origin);
      const conflicts = files.filter((file) => (file.versionCount ?? 1) > 1);
      const known = state.spaces.find((entry) => entry.id === spaceId);
      let counts: DriveAdoptionCounts | null = null;
      if (known?.sourcePath || spaceId === state.defaultSpace) {
        this.#state = yield* this.#run(node, "setSpaceSettings", {
          space: spaceId,
          syncEnabled: synced,
        });
        if (synced) {
          const candidates = yield* this.#listSpace(
            node,
            spaceId,
            "newest",
            new Set(state.pins),
            MAX_FILES
          );
          counts = yield* this.#adoptFromCluster(
            node,
            spaceId,
            candidates,
            state.origin,
            { epoch }
          );
        }
      } else {
        // A checkout is named by the space's id, which every device shares.
        yield* this.#run(node, "replicaSet", {
          space: spaceId,
          checkoutPath: synced ? `${driveSpacesRoot(state.localRoot)}/${spaceId}` : "",
        });
      }
      this.#record([
        {
          direction: "download",
          kind: "folder",
          name: space.name,
          operation: synced ? "added" : "removed",
          status: "success",
        },
        ...(synced && counts
          ? [
              ...arriving.slice(0, counts.adopt).map((file) => ({
                direction: "download" as const,
                kind: "file" as const,
                name: file.name,
                operation: "added" as const,
                sizeBytes: file.sizeBytes,
                status: "success" as const,
              })),
              ...conflicts.map((file) => ({
                direction: "download" as const,
                fileId: file.id,
                kind: "file" as const,
                name: file.name,
                operation: "updated" as const,
                reason: "conflict" as const,
                sizeBytes: file.sizeBytes,
                status: "failed" as const,
              })),
            ]
          : []),
      ]);
      return counts;
    });
  }

  /** Lines on top of the history, newest first. */
  #record(entries: readonly Omit<DriveSyncHistoryEntry, "at" | "id">[]): void {
    if (entries.length === 0) return;
    const at = this.#ctx.now();
    const recorded = entries.map((entry) => {
      this.#historySeq += 1;
      return { ...entry, at, id: `drive-sync-${this.#historySeq}` };
    });
    this.#history = [...recorded.toReversed(), ...this.#history].slice(0, MAX_HISTORY);
    this.#changed();
  }

  /** A node's file by its id (`synch:<space>:<path>`) while Drive has not listed it (a search found it). */
  #unlisted(id: string): DriveFile | undefined {
    if (!this.#node || !this.#useNode || !id.startsWith("synch:")) return undefined;
    const rest = id.slice("synch:".length);
    const colon = rest.indexOf(":");
    if (colon <= 0) return undefined;
    const space = rest.slice(0, colon);
    const path = rest.slice(colon + 1);
    if (!driveWritePath(undefined, path.split("/").at(-1) ?? "") || path === "")
      return undefined;
    const slash = path.lastIndexOf("/");
    return {
      id,
      spaceId: space,
      name: path.slice(slash + 1),
      ...(slash === -1 ? {} : { folderPath: path.slice(0, slash) }),
      contentsHash: "",
      deviceId: "",
      modifiedAt: 0,
      sizeBytes: 0,
    };
  }

  #read(
    id: string,
    expectedGroupId?: string
  ): Effect.Effect<{ bytes: Uint8Array; mediaType: string }, CoreError> {
    return Effect.gen({ self: this }, function* () {
      const file = this.#file(id) ?? this.#unlisted(id);
      if (!file)
        return yield* Effect.fail(
          new CoreError("not_found", "The file is not in Drive.")
        );
      const account = yield* this.#ctx.session.account();
      if (file.system?.kind === "task_file") {
        const { group, conversation, message, index } = file.system;
        const read = yield* readFile(this.#ctx, undefined, {
          source: "attachment",
          group,
          conversation,
          message,
          index,
        });
        return { bytes: read.bytes, mediaType: read.type || driveMediaType(file.name) };
      }
      if (file.system) {
        const read = yield* readSystemFile(this.#ctx, account, file);
        // A memory file or the instructions read with a newer hash than the listing's take it, so an edit starts
        // from the text shown.
        if (read.hash && file.system.kind !== "skill" && read.hash !== file.system.hash)
          this.#putSystem({
            ...file,
            contentsHash: read.hash,
            ...(read.size === undefined ? {} : { sizeBytes: read.size }),
            system: { ...file.system, hash: read.hash },
          });
        return {
          bytes: new TextEncoder().encode(read.text),
          mediaType: "text/markdown",
        };
      }
      if (this.#hostedFile(file)) {
        if (file.sizeBytes > HOSTED_READ_MAX)
          return yield* Effect.fail(
            new CoreError("too_large", "This file is too large to read here.")
          );
        const groupId = expectedGroupId ?? this.#hostedGroup();
        const response = yield* this.#ctx.api.raw(
          account,
          "GET",
          `${route`/v1/comma/groups/${groupId}/drive/file`}?path=${encodeURIComponent(fullPath(file))}`
        );
        const bytes = response.body ?? new Uint8Array();
        if (bytes.length > HOSTED_READ_MAX)
          return yield* Effect.fail(
            new CoreError("too_large", "This file is too large to read here.")
          );
        return { bytes, mediaType: driveMediaType(file.name) };
      }
      const node = yield* this.#requireNode();
      const readEpoch = this.#loadEpoch;
      const readWsId = this.#activeWorkspaceId();
      // Every range comes from the object the first one selected: a file replaced mid-read fails instead of
      // splicing two versions together.
      const parts: Uint8Array[] = [];
      let first: { root: string; size: number } | undefined;
      let offset = 0;
      for (;;) {
        if (
          this.#loadEpoch !== readEpoch ||
          this.#activeWorkspaceId() !== readWsId ||
          !this.#useNode
        ) {
          return yield* Effect.fail(
            new CoreError(
              "unavailable",
              "Local Drive is unavailable in this workspace."
            )
          );
        }
        // An unlisted file's size is learned from its first range.
        const size = first?.size ?? (file.sizeBytes || RANGE);
        if (size > READ_MAX)
          return yield* Effect.fail(
            new CoreError("too_large", "This file is too large to read here.")
          );
        const range = yield* this.#run(node, "read", {
          space: file.spaceId,
          path: fullPath(file),
          policy: file.deviceId ? `origin=${file.deviceId}` : "newest",
          offset,
          length: Math.max(1, Math.min(RANGE, size - offset)),
        });
        if (
          this.#loadEpoch !== readEpoch ||
          this.#activeWorkspaceId() !== readWsId ||
          !this.#useNode
        ) {
          return yield* Effect.fail(
            new CoreError(
              "unavailable",
              "Local Drive is unavailable in this workspace."
            )
          );
        }
        first ??= { root: range.contentRoot, size: range.size };
        if (
          range.offset !== offset ||
          range.contentRoot !== first.root ||
          range.size !== first.size ||
          range.eof !== offset + range.content.length >= range.size ||
          (!range.eof && range.content.length === 0)
        )
          return yield* Effect.fail(
            new CoreError("bad_response", "The node returned an incomplete file.")
          );
        parts.push(range.content);
        offset += range.content.length;
        if (range.eof) break;
      }
      const bytes = new Uint8Array(offset);
      let at = 0;
      for (const part of parts) {
        bytes.set(part, at);
        at += part.length;
      }
      return { bytes, mediaType: driveMediaType(file.name) };
    });
  }

  /** A file of the hosted Drive: listed whenever the local node is not used (web, or team workspace on desktop). */
  #hostedFile(file: DriveFile): boolean {
    return !this.#useNode && file.spaceId === HOSTED_SPACE;
  }

  #hostedGroup(): string {
    const resolved = this.#workspaces.resolve("");
    return resolved.status === "ready" ? (resolved.workspace?.groupId ?? "") : "";
  }

  #activeWorkspaceId(): string {
    const resolved = this.#workspaces.resolve("");
    return resolved.status === "ready" ? (resolved.workspace?.id ?? "") : "";
  }

  #putSystem(file: DriveFile): void {
    if (!this.#system) return;
    this.#system = {
      ...this.#system,
      files: this.#system.files.map((entry) => (entry.id === file.id ? file : entry)),
    };
    this.#changed();
  }

  #uploadHosted(
    groupId: string,
    space: string,
    path: string,
    bytes: Uint8Array,
    expectedHash?: string
  ): Effect.Effect<void, CoreError> {
    return Effect.gen({ self: this }, function* () {
      if (space !== HOSTED_SPACE || this.#useNode || !this.#hostedWritable)
        return yield* Effect.fail(
          new CoreError("read_only", "This Drive space is read-only on this device.")
        );
      if (bytes.length > HOSTED_UPLOAD_MAX)
        return yield* Effect.fail(
          new CoreError("too_large", "This file is too large to upload here.")
        );
      const account = yield* this.#ctx.session.account();
      const query = expectedHash
        ? `path=${encodeURIComponent(path)}&expected_etag=${encodeURIComponent(expectedHash)}`
        : `path=${encodeURIComponent(path)}`;
      yield* this.#ctx.api.raw(
        account,
        "PUT",
        `${route`/v1/comma/groups/${groupId}/drive/file`}?${query}`,
        {
          headers: [["content-type", "application/octet-stream"]],
          body: bytes,
          timeoutMs: 120_000,
        }
      );
      this.#serverDue = true;
    });
  }

  #write(
    space: string,
    path: string,
    bytes: Uint8Array,
    expectedHash: string | undefined
  ): Effect.Effect<{ file: string }, CoreError> {
    return Effect.gen({ self: this }, function* () {
      if (space === SYSTEM_SPACE) {
        const file = this.#system?.files.find((entry) => fullPath(entry) === path);
        if (!file)
          return yield* Effect.fail(
            new CoreError("not_found", "The file is not in Drive.")
          );
        const account = yield* this.#ctx.session.account();
        this.#serverDue = true;
        const written = yield* saveSystemFile(
          this.#ctx,
          account,
          file,
          new TextDecoder().decode(bytes),
          expectedHash
        ).pipe(
          // The Router changed it meanwhile: the space takes its latest text, and the caller keeps theirs.
          // The refusal names the version now held, so a save after it replaces that one.
          Effect.catchIf(
            (error) => error.code === "changed",
            (error) =>
              this.#read(file.id).pipe(
                Effect.ignore,
                Effect.flatMap(() => {
                  const latest = this.#system?.files.find(
                    (entry) => entry.id === file.id
                  )?.system;
                  return Effect.fail(
                    new CoreError("changed", error.message, error.status, {
                      hash:
                        latest?.kind === "vfs" || latest?.kind === "instructions"
                          ? latest.hash
                          : undefined,
                    })
                  );
                })
              )
          )
        );
        this.#putSystem({
          ...file,
          // A new content key, so bytes read before the save are not taken for it.
          contentsHash: written.hash ?? `saved:${this.#ctx.now()}`,
          modifiedAt: this.#ctx.now(),
          sizeBytes: written.size,
          ...(file.system?.kind === "vfs" || file.system?.kind === "instructions"
            ? { system: { ...file.system, hash: written.hash ?? undefined } }
            : {}),
        });
        return { file: file.id };
      }
      if (!this.#useNode && space === HOSTED_SPACE && this.#hostedWritable) {
        yield* this.#writable(space);
        const groupId = this.#hostedGroup();
        if (!groupId)
          return yield* Effect.fail(
            new CoreError("unavailable", "This Drive is read-only here.")
          );
        yield* this.#uploadHosted(groupId, space, path, bytes, expectedHash);
        return { file: driveFileIdFor(space, path) };
      }
      const node = yield* this.#requireNode();
      yield* this.#writable(space);
      yield* this.#run(node, "write", { space, path, content: bytes });
      return { file: driveFileIdFor(space, path) };
    });
  }

  /** One file of a space by its path, without listing the rest. */
  #reveal(space: string, path: string): Effect.Effect<{ file: string }, CoreError> {
    return Effect.gen({ self: this }, function* () {
      const node = yield* this.#requireNode();
      const state = yield* node.state.pipe(Effect.mapError(CoreError.host));
      if (state.status !== "ready")
        return yield* Effect.fail(
          new CoreError("unavailable", "Drive is unavailable.")
        );
      const known = state.spaces.find((entry) => entry.id === space);
      if (!known)
        return yield* Effect.fail(
          new CoreError("not_found", "The space is unavailable.")
        );
      const page = yield* node
        .list({ space, policy: "newest", limit: 1, prefix: path })
        .pipe(Effect.mapError(CoreError.host));
      const entry = page.entries[0];
      if (!entry || entry.path !== path || entry.kind !== "file")
        return yield* Effect.fail(
          new CoreError("not_found", "The file is no longer at this place.")
        );
      this.#state = state;
      const file = entryToFile(space, entry, state.pins.includes(`${space}/${path}`));
      this.#nodeFiles = [
        ...this.#nodeFiles.filter((listed) => listed.id !== file.id),
        file,
      ];
      if (!this.#nodeSpaces.some((listed) => listed.id === space))
        this.#nodeSpaces = [...this.#nodeSpaces, spaceToDrive(known, state)];
      this.#origin = null;
      this.#devices = devicesOf(state, this.#nodeFiles);
      this.#changed();
      return { file: file.id };
    });
  }
}
