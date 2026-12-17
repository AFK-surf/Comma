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
import { enrollNode } from "../drive.ts";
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

/** `refresh`: read the server's sources too; `change`: the node changed, read it again. */
type Wake = "refresh" | "change";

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
  #enrolled = false;
  /** Restarts of a node that could not start since Drive was shown or came back to the front. */
  #restarts = 0;
  /** A node that could not start is restarted at the next read. */
  #restartDue = false;
  #accountKey: string | null = null;
  /**
   * The Workspace the server's sources (the hosted tree, System Files, Task files) were last read for, as
   * `#workspaceKey` names it; null: not read for this account yet. A read reads them again only for another Workspace
   * or when `#serverDue` says so (a refresh, the 20 s timer, a System File changed): the node changing changes none.
   */
  #serverFor: string | null = null;
  #lastSeenWorkspaceKey: string | null = null;
  #serverDue = true;
  /** Monotonic counter incremented on workspace/account switches to drop stale in-flight loads. */
  #loadEpoch = 0;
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
    this.#useNode = Boolean(this.#node);
    this.#transfers = new DriveTransfers({
      nodeFile: (id) =>
        this.#useNode ? this.#nodeFiles.find((entry) => entry.id === id) : undefined,
      file: (id) => this.#file(id),
      hostedGroup: () => this.#hostedGroup(),
      read: (id, expectedGroupId) => this.#read(id, expectedGroupId),
      writable: (space) => this.#writable(space),
      run: (node, op, input) => this.#run(node, op, input),
      node: this.#node,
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
      },
      compute: (): Value => ({ ok: this.#value() }),
    });
    this.#node?.onChange(() => {
      if (this.#autoAdopt) {
        // Bulk auto-adopt emits one node change per adopted file; fold them into one refresh when it finishes.
        this.#autoAdopt.dirty = true;
        return;
      }
      this.#wake("change");
    });
    ctx.session.onChange(() => {
      const key = ctx.session.accountKey();
      if (key === this.#accountKey) return;
      // Another account (or none): nothing of the one before is shown.
      this.#accountKey = key;
      this.#loadEpoch += 1;
      this.#stopAutoAdopt();
      this.#hosted = empty;
      this.#hostedWritable = false;
      this.#hostedWorkspaceId = null;
      this.#system = null;
      this.#taskFiles = null;
      this.#history = [];
      this.#versions.clear();
      this.#enrolled = false;
      this.#serverFor = null;
      const resolved = workspaces.resolve("");
      this.#lastSeenWorkspaceKey = this.#workspaceKey(resolved);
      const workspace = resolved.status === "ready" ? resolved.workspace : null;
      const isStandard = !workspace || (workspace.kind ?? "standard") === "standard";
      this.#useNode = Boolean(this.#node && isStandard);
      if (this.#node) {
        this.#status = isStandard ? { status: "starting" } : { status: "off" };
      }
      this.#transfers.clearSync();
      this.#changed();
      this.#wake("refresh");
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
        this.#wake("refresh");
      }
    });
    this.#registerCalls();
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
            this.#restartAgain();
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
            Effect.sync(() => {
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
              const node = yield* this.#requireNode();
              this.#setStatus({ status: "starting" });
              yield* this.#run(node, "restart", {}).pipe(Effect.ignore);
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
    this.#restartAgain();
    runner.fork(this.#keep(wakes), scope);
  }

  #restartAgain(): void {
    this.#restarts = 0;
    this.#restartDue = true;
    this.#serverDue = true;
  }

  /**
   * Loads, then waits: 1.5 s while the node starts, the 20 s refresh while it is ready, the backoff before restarting
   * a node that could not start, else a wake.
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
        else if (
          this.#node &&
          this.#state?.status === "error" &&
          this.#restarts < DRIVE_NODE_RESTARTS
        )
          yield* Effect.raceFirst(
            Effect.sleep(
              Duration.millis(DRIVE_NODE_RESTART_BACKOFF_MS * 2 ** (this.#restarts - 1))
            ).pipe(Effect.andThen(Effect.sync(() => (this.#restartDue = true)))),
            wake
          );
        else yield* wake;
      })
    );
  }

  #resetForWorkspaceSwitch(resolved: ReturnType<Workspaces["resolve"]>): void {
    this.#loadEpoch += 1;
    this.#stopAutoAdopt();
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
    this.#restartDue = false;
    this.#serverFor = null;
    this.#serverDue = true;
    const workspace = resolved.status === "ready" ? resolved.workspace : null;
    const isStandard = !workspace || (workspace.kind ?? "standard") === "standard";
    this.#useNode = Boolean(this.#node && isStandard);
    if (this.#node) {
      this.#status = isStandard ? { status: "starting" } : { status: "off" };
    }
    this.#transfers.clearSync();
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
      }
      const workspace = resolved.status === "ready" ? resolved.workspace : null;
      const key = this.#workspaceKey(resolved);
      const isStandard = !workspace || (workspace.kind ?? "standard") === "standard";
      const useNode = Boolean(this.#node && isStandard);
      this.#useNode = useNode;
      if (useNode && this.#node) {
        yield* this.#loadNode(this.#node, epoch);
        if (epoch !== this.#loadEpoch) return;
      } else if (this.#node && !isStandard) {
        this.#stopAutoAdopt();
        this.#nodeFiles = [];
        this.#nodeSpaces = [];
        this.#devices = [];
        this.#origin = null;
        this.#history = [];
        this.#state = null;
        this.#restartDue = false;
        this.#setStatus({ status: "off" });
      }
      if (!this.#serverDue && key === this.#serverFor) {
        this.#changed();
        return;
      }
      this.#serverDue = false;
      this.#serverFor = key;
      this.#lastSeenWorkspaceKey = key;
      if (workspace) {
        this.#hydrateFromDoc(account.value, workspace);
        const reads: Effect.Effect<void>[] = [];
        if (!useNode) reads.push(this.#loadHosted(account.value, workspace, epoch));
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

  #loadNode(node: LocalDrivePorts, epoch: number): Effect.Effect<void> {
    return Effect.gen({ self: this }, function* () {
      const read = yield* node.state.pipe(Effect.result);
      if (epoch !== this.#loadEpoch) return;
      if (Result.isFailure(read)) {
        this.#setStatus({ status: "error", reason: read.failure.message });
        return;
      }
      let state = read.success;
      const prevRoot = this.#state?.localRoot ?? "";
      this.#state = state;
      if (state.localRoot !== prevRoot) this.#changed();
      if (
        state.status === "error" &&
        this.#restartDue &&
        this.#restarts < DRIVE_NODE_RESTARTS
      ) {
        // A node that could not start is restarted, and read again while it starts.
        this.#restartDue = false;
        this.#restarts += 1;
        this.#setStatus({ status: "starting" });
        yield* this.#run(node, "restart", {}).pipe(Effect.ignore);
        return;
      }
      if (state.status !== "ready") {
        this.#setStatus(
          state.status === "starting"
            ? { status: "starting" }
            : { status: "error", reason: state.reason ?? "" }
        );
        return;
      }
      if (!this.#enrolled) {
        this.#enrolled = true;
        const named = yield* this.#enroll(node, state).pipe(Effect.option);
        if (epoch !== this.#loadEpoch) return;
        if (Option.isSome(named) && named.value) {
          state = named.value;
          this.#state = state;
          // The node restarts under its zone: it is read again once it is ready.
          if (state.status !== "ready") {
            this.#setStatus({ status: "starting" });
            return;
          }
        }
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

  /** A node named by its key joins the Workspace's network once; the zone it gets names it from then on. */
  #enroll(
    node: LocalDrivePorts,
    state: LocalDriveState
  ): Effect.Effect<LocalDriveState | null, CoreError> {
    if (state.domain || !state.origin.startsWith("key:")) return Effect.succeed(null);
    return enrollNode(this.#ctx, state.origin.slice(4), state.deviceName).pipe(
      Effect.flatMap((device) =>
        device
          ? this.#run(node, "setDomain", { domain: device.domain })
          : Effect.succeed(null)
      )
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
    if (!this.#node || !id.startsWith("synch:")) return undefined;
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
      // Every range comes from the object the first one selected: a file replaced mid-read fails instead of
      // splicing two versions together.
      const parts: Uint8Array[] = [];
      let first: { root: string; size: number } | undefined;
      let offset = 0;
      for (;;) {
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
