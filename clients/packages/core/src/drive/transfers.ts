// Drive's uploads and downloads on this device (`drive`'s `transfers`, `drive.download`, `drive.upload`,
// `drive.retryTransfer`, `drive.dismissTransfers`): every window shows the same list.
//
// A download of a file of this device's node streams into Downloads through Main (`saveDownload`); any other file's
// bytes are read through Drive and saved into Downloads by Main on the desktop, or handed to the page to save on the
// web. An upload imports a file a window staged with Main (Electron) by its opaque reference; the reference is kept
// while the row may be retried and released once it may not.
//
// Bounds: two transfers move at a time per device, the rest wait; the list keeps 500 rows, the oldest finished ones
// dropped past them; a failed transfer is run again only when asked (`drive.retryTransfer`).
import { CoreError } from "@comma/core-kernel";
import { Effect, Result, Semaphore } from "effect";
import type {
  DriveBatchDownloaded,
  DriveDownloaded,
  DriveFile,
  DriveTransfer,
} from "../contract.ts";
import type { DesktopPorts, LocalDriveOps, LocalDrivePorts } from "../host.ts";
import { driveFileIdFor, driveWritePath, fullPath } from "./node-files.ts";
import { buildZipArchive, type ZipEntryInput } from "./zip.ts";

const AT_ONCE = 2;
const MAX_ROWS = 500;
/** Upper bound on in-memory bytes kept for retrying failed hosted uploads. */
const MAX_RETAINED_UPLOAD_BYTES = 64 * 1024 * 1024;

/** What transfers use of Drive: its files, their bytes, the node and the desktop's Downloads folder. */
export interface TransferDeps {
  /** A listed file of this device's node (absent: another source's). */
  nodeFile(id: string): DriveFile | undefined;
  /** Any listed file. */
  file(id: string): DriveFile | undefined;
  /** The current hosted Drive group id (captured at enqueue time to prevent cross-workspace reads). */
  hostedGroup(): string;
  read(
    id: string,
    expectedGroupId?: string
  ): Effect.Effect<{ bytes: Uint8Array; mediaType: string }, CoreError>;
  /** Fails when the space takes no files on this device. */
  writable(space: string): Effect.Effect<void, CoreError>;
  run<O extends keyof LocalDriveOps>(
    node: LocalDrivePorts,
    op: O,
    input: LocalDriveOps[O]["input"]
  ): Effect.Effect<LocalDriveOps[O]["result"], CoreError>;
  node: LocalDrivePorts | undefined;
  /** Whether the active workspace is currently allowed to use the local Drive node. */
  useNode(): boolean;
  desktop: DesktopPorts | undefined;
  /** The list changed. */
  changed(): void;
  /** Uploads bytes to a writable hosted Drive space (pinned to the workspace's `groupId`). */
  uploadHosted(
    groupId: string,
    space: string,
    path: string,
    bytes: Uint8Array
  ): Effect.Effect<void, CoreError>;
  /** A local-node upload landed: Drive reads the node again. */
  imported(): void;
  /** A hosted upload landed: Drive reads the server's listing again. */
  importedHosted(): void;
  /** Runs `work` on its own (the core's runner). */
  fork(work: Effect.Effect<void>): void;
  /** Optional override for failed hosted-upload byte retention (defaults to 64 MiB). */
  maxRetainedUploadBytes?: number | undefined;
}

type Upload =
  | { kind: "staged"; ref: string; space: string; path: string }
  | { kind: "hosted"; groupId: string; bytes: Uint8Array; space: string; path: string };

const failed = (message: string) => new CoreError("failed", message);
const staleTransfer = () =>
  new CoreError("cancelled", "Transfer cancelled on workspace switch.");

const normalizeFolder = (folderPath?: string): string =>
  (folderPath ?? "").replace(/^\/+|\/+$/g, "");

/**
 * Plans the folder layout for a batch download relative to the folder the user
 * is currently viewing (`baseFolderPath`):
 * - If every selected file lives under the same single top-level folder relative
 *   to `baseFolderPath` (e.g. selecting a folder `Family iOS Oct 2026 (2)`),
 *   that folder itself becomes the root download directory so it is not double-nested.
 * - Otherwise (multiple folders, or mixed folders and loose files), all items
 *   are grouped under `rootFolderName` (or the current folder name / `"Drive"`),
 *   preserving every nested subfolder path beneath it.
 */
export function planBatchDownload(
  files: readonly DriveFile[],
  baseFolderPath?: string,
  rootFolderName?: string
): { folderName: string; entries: { file: DriveFile; subDir: string }[] } {
  const base = normalizeFolder(baseFolderPath);
  const relDirs = files.map((file) => {
    const dir = normalizeFolder(file.folderPath);
    if (!base) return dir;
    if (dir === base) return "";
    if (dir.startsWith(`${base}/`)) return dir.slice(base.length + 1);
    return dir;
  });

  const firstSegments = relDirs.map((dir) => (dir ? dir.split("/")[0]! : ""));
  const singleTopFolder =
    firstSegments.length > 0 &&
    firstSegments[0] !== "" &&
    firstSegments.every((seg) => seg === firstSegments[0])
      ? firstSegments[0]!
      : undefined;

  if (singleTopFolder) {
    return {
      folderName: singleTopFolder,
      entries: files.map((file, i) => {
        const rel = relDirs[i]!;
        const subDir =
          rel === singleTopFolder ? "" : rel.slice(singleTopFolder.length + 1);
        return { file, subDir };
      }),
    };
  }

  const baseLastSegment = base ? base.split("/").pop() : undefined;
  const folderName = rootFolderName?.trim() || baseLastSegment || "Drive";
  return {
    folderName,
    entries: files.map((file, i) => ({ file, subDir: relDirs[i]! })),
  };
}

export class DriveTransfers {
  readonly #deps: TransferDeps;
  #permits = Semaphore.makeUnsafe(AT_ONCE);
  #rows: DriveTransfer[] = [];
  /** What each upload row imports, while it may be retried. */
  readonly #uploads = new Map<string, Upload>();
  /** Relative folder inside Downloads for batch download rows, while they may be retried. */
  readonly #downloadDirs = new Map<string, string>();
  #seq = 0;
  /** Monotonic epoch incremented on workspace/account switch so queued transfers never execute in the wrong domain. */
  #epoch = 0;

  constructor(deps: TransferDeps) {
    this.#deps = deps;
  }

  get rows(): DriveTransfer[] {
    return this.#rows;
  }

  download(fileId: string): Effect.Effect<DriveDownloaded, CoreError> {
    return Effect.suspend(() => {
      const file = this.#deps.file(fileId);
      if (!file)
        return Effect.fail(new CoreError("not_found", "The file is not in Drive."));
      const epoch = this.#epoch;
      const groupId = this.#deps.hostedGroup();
      const id = this.#begin({ direction: "download", fileName: file.name, fileId });
      return this.#download(id, file, epoch, groupId);
    });
  }

  /**
   * Downloads a selection of files as a folder tree:
   * - Desktop: allocates one unique folder in Downloads, then streams/writes
   *   every file into its relative subdirectory beneath that folder.
   * - Web: reads each file and packs the succeeded files into a single `.zip`
   *   archive with the same folder tree.
   */
  downloadBatch(
    fileIds: readonly string[],
    options?: {
      baseFolderPath?: string | undefined;
      rootFolderName?: string | undefined;
    }
  ): Effect.Effect<DriveBatchDownloaded, CoreError> {
    return Effect.gen({ self: this }, function* () {
      const epoch = this.#epoch;
      const groupId = this.#deps.hostedGroup();
      const resolved: DriveFile[] = [];
      let missing = 0;
      for (const fileId of fileIds) {
        const file = this.#deps.file(fileId);
        if (file) resolved.push(file);
        else missing += 1;
      }
      if (resolved.length === 0) {
        return { saved: 0, failed: missing };
      }

      const plan = planBatchDownload(
        resolved,
        options?.baseFolderPath,
        options?.rootFolderName
      );
      const desktop = this.#deps.desktop;

      if (desktop) {
        const allocated = yield* desktop
          .allocateDownloadDir(plan.folderName)
          .pipe(Effect.mapError((error) => failed(error.message)));
        if (epoch !== this.#epoch) return yield* Effect.fail(staleTransfer());
        if (!allocated) {
          return yield* Effect.fail(
            failed("The download folder could not be created.")
          );
        }
        const jobs = plan.entries.map(({ file, subDir }) => {
          const relativeDir = subDir
            ? `${allocated.dirName}/${subDir}`
            : allocated.dirName;
          const id = this.#begin({
            direction: "download",
            fileName: file.name,
            fileId: file.id,
          });
          this.#downloadDirs.set(id, relativeDir);
          return { id, file, relativeDir };
        });

        const outcomes = yield* Effect.forEach(
          jobs,
          ({ id, file, relativeDir }) =>
            Effect.result(this.#download(id, file, epoch, groupId, relativeDir)),
          { concurrency: "unbounded" }
        );
        const saved = outcomes.filter(Result.isSuccess).length;
        const failedCount = missing + (outcomes.length - saved);
        return {
          saved,
          failed: failedCount,
          ...(saved > 0
            ? {
                folder: {
                  downloadRef: allocated.downloadRef,
                  folderName: allocated.dirName,
                },
              }
            : {}),
        };
      }

      const jobs = plan.entries.map(({ file, subDir }) => {
        const id = this.#begin({
          direction: "download",
          fileName: file.name,
          fileId: file.id,
        });
        return { id, file, subDir };
      });

      const outcomes = yield* Effect.forEach(
        jobs,
        ({ id, file, subDir }) =>
          Effect.result(this.#download(id, file, epoch, groupId)).pipe(
            Effect.map((result) => ({ result, file, subDir }))
          ),
        { concurrency: "unbounded" }
      );

      const zipEntries: ZipEntryInput[] = [];
      for (const { result, file, subDir } of outcomes) {
        if (!Result.isSuccess(result)) continue;
        const value = result.success;
        if ("bytes" in value) {
          const entryPath = subDir
            ? `${plan.folderName}/${subDir}/${file.name}`
            : `${plan.folderName}/${file.name}`;
          zipEntries.push({ path: entryPath, bytes: value.bytes });
        }
      }
      const saved = zipEntries.length;
      const failedCount = missing + (outcomes.length - saved);
      if (saved === 0) return { saved: 0, failed: failedCount };

      return {
        saved,
        failed: failedCount,
        archive: {
          bytes: buildZipArchive(zipEntries),
          fileName: `${plan.folderName}.zip`,
        },
      };
    });
  }

  /** Begins a row for each file at once; fails before any when a path has an unsafe segment. */
  upload(
    space: string,
    folderPath: string | undefined,
    files: readonly (
      | { ref: string; name: string; relativeDir?: string | undefined }
      | { bytes: Uint8Array; name: string; relativeDir?: string | undefined }
    )[]
  ): Effect.Effect<{ uploaded: number; failed: number }, CoreError> {
    const epoch = this.#epoch;
    const groupId = this.#deps.hostedGroup();
    const planned = files.map((file) => {
      const folder = [folderPath, file.relativeDir].filter(Boolean).join("/");
      const path = driveWritePath(folder || undefined, file.name);
      if (!path) throw CoreError.invalid("the path has an unsafe segment");
      return { path, file };
    });
    const ids = planned.map(({ path, file }) => {
      const id = this.#begin({
        direction: "upload",
        fileName: file.name,
        spaceId: space,
      });
      this.#uploads.set(
        id,
        "bytes" in file
          ? { kind: "hosted", groupId, bytes: file.bytes, space, path }
          : { kind: "staged", ref: file.ref, space, path }
      );
      return id;
    });
    return Effect.forEach(ids, (id) => Effect.result(this.#upload(id, epoch)), {
      concurrency: "unbounded",
    }).pipe(
      Effect.map((results) => {
        const uploaded = results.filter(Result.isSuccess).length;
        return { uploaded, failed: results.length - uploaded };
      })
    );
  }

  retry(id: string): Effect.Effect<DriveDownloaded | null, CoreError> {
    return Effect.suspend(() => {
      const row = this.#rows.find((entry) => entry.id === id);
      if (!row || row.status !== "error")
        return Effect.fail(
          new CoreError("not_found", "There is no failed transfer to retry.")
        );
      const epoch = this.#epoch;
      if (row.direction === "upload") {
        if (!this.#uploads.has(id))
          return Effect.fail(
            new CoreError("not_found", "The upload's file is no longer kept.")
          );
        this.#update(id, { status: "in_progress" });
        return this.#upload(id, epoch).pipe(Effect.as(null));
      }
      const file = row.fileId ? this.#deps.file(row.fileId) : undefined;
      if (!file)
        return Effect.fail(new CoreError("not_found", "The file is not in Drive."));
      const groupId = this.#deps.hostedGroup();
      const relativeDir = this.#downloadDirs.get(id);
      this.#update(id, { status: "in_progress" });
      return this.#download(id, file, epoch, groupId, relativeDir);
    });
  }

  /** Drops every finished row; rows still moving stay. */
  dismiss(): Effect.Effect<void> {
    return this.#drop((row) => row.status !== "in_progress");
  }

  /** Another account or workspace (or none): nothing of the one before stays. */
  clearSync(): void {
    this.#epoch += 1;
    // Give the new workspace fresh concurrency permits immediately so slow transfers from the previous workspace cannot starve it.
    this.#permits = Semaphore.makeUnsafe(AT_ONCE);
    if (
      this.#rows.length === 0 &&
      this.#uploads.size === 0 &&
      this.#downloadDirs.size === 0
    )
      return;
    this.#release(this.#rows.map((row) => row.id));
    this.#downloadDirs.clear();
    this.#rows = [];
    this.#deps.changed();
  }

  /** Another account (or none): nothing of the one before stays. */
  clear(): Effect.Effect<void> {
    return Effect.sync(() => this.clearSync());
  }

  #begin(row: Omit<DriveTransfer, "id" | "status">): string {
    this.#seq += 1;
    const id = `transfer-${this.#seq}`;
    this.#rows = [{ ...row, id, status: "in_progress" }, ...this.#rows];
    const over = this.#rows.length - MAX_ROWS;
    if (over > 0) {
      const dropped = this.#rows
        .filter((entry) => entry.status !== "in_progress")
        .slice(-over);
      this.#release(dropped.map((entry) => entry.id));
      this.#rows = this.#rows.filter((entry) => !dropped.includes(entry));
    }
    this.#deps.changed();
    return id;
  }

  #update(id: string, change: Partial<DriveTransfer>): void {
    this.#rows = this.#rows.map((row) => (row.id === id ? { ...row, ...change } : row));
    this.#deps.changed();
  }

  /** Marks the row by how `work` ended. */
  #settle<A>(
    id: string,
    epoch: number,
    work: Effect.Effect<A, CoreError>,
    done: (a: A) => Partial<DriveTransfer>
  ): Effect.Effect<A, CoreError> {
    if (epoch !== this.#epoch) return Effect.fail(staleTransfer());
    const permits = this.#permits;
    return permits
      .withPermits(1)(
        Effect.suspend(() =>
          epoch !== this.#epoch ? Effect.fail(staleTransfer()) : work
        )
      )
      .pipe(
        Effect.tap((a) =>
          Effect.sync(() => {
            if (epoch === this.#epoch)
              this.#update(id, { status: "success", ...done(a) });
          })
        ),
        Effect.tapError(() =>
          Effect.sync(() => {
            if (epoch === this.#epoch) {
              this.#update(id, { status: "error" });
              this.#trimRetainedUploads();
            }
          })
        ),
        Effect.onInterrupt(() =>
          Effect.sync(() => {
            if (epoch === this.#epoch) {
              this.#update(id, { status: "error" });
              this.#trimRetainedUploads();
            }
          })
        )
      );
  }

  #download(
    id: string,
    file: DriveFile,
    epoch: number,
    groupId: string,
    relativeDir?: string
  ): Effect.Effect<DriveDownloaded, CoreError> {
    const deps = this.#deps;
    const isStale = () => epoch !== this.#epoch;
    const work = Effect.gen(function* () {
      if (isStale()) return yield* Effect.fail(staleTransfer());
      const node = deps.node;
      // A file of this device's node streams from the node straight into Downloads.
      if (node && deps.nodeFile(file.id)) {
        const saved = yield* deps.run(node, "saveDownload", {
          space: file.spaceId,
          path: fullPath(file),
          policy: file.deviceId ? `origin=${file.deviceId}` : "newest",
          fileName: file.name,
          ...(relativeDir ? { relativeDir } : {}),
        });
        if (isStale()) return yield* Effect.fail(staleTransfer());
        if (!saved) return yield* Effect.fail(failed("The file could not be saved."));
        return { transfer: id, saved };
      }
      const { bytes, mediaType } = yield* deps.read(file.id, groupId || undefined);
      if (isStale()) return yield* Effect.fail(staleTransfer());
      const desktop = deps.desktop;
      if (!desktop) return { transfer: id, bytes, mediaType };
      const saved = yield* desktop
        .saveDownload(file.name, bytes, relativeDir)
        .pipe(Effect.mapError((error) => failed(error.message)));
      if (isStale()) return yield* Effect.fail(staleTransfer());
      if (!saved) return yield* Effect.fail(failed("The file could not be saved."));
      return { transfer: id, saved };
    });
    return this.#settle(id, epoch, work, (done) => {
      this.#downloadDirs.delete(id);
      return "saved" in done ? { downloadRef: done.saved.downloadRef } : {};
    });
  }

  #upload(id: string, epoch: number): Effect.Effect<void, CoreError> {
    const deps = this.#deps;
    const upload = this.#uploads.get(id);
    if (!upload)
      return Effect.fail(
        new CoreError("not_found", "The upload's file is no longer kept.")
      );
    const work = Effect.gen({ self: this }, function* () {
      if (epoch !== this.#epoch)
        return yield* Effect.fail(
          new CoreError("cancelled", "Transfer cancelled on workspace switch.")
        );
      if (upload.kind === "hosted") {
        if (!upload.groupId)
          return yield* Effect.fail(
            new CoreError("unavailable", "This Drive is read-only here.")
          );
        yield* deps.writable(upload.space);
        yield* deps.uploadHosted(
          upload.groupId,
          upload.space,
          upload.path,
          upload.bytes
        );
        return;
      }
      const node = deps.node;
      if (!node || !deps.useNode())
        return yield* Effect.fail(
          new CoreError("unavailable", "This Drive is read-only here.")
        );
      yield* deps.writable(upload.space);
      yield* deps.run(node, "importStaged", {
        ref: upload.ref,
        space: upload.space,
        path: upload.path,
      });
    });
    return this.#settle(id, epoch, work, () => ({
      fileId: driveFileIdFor(upload.space, upload.path),
    })).pipe(
      Effect.tap(() =>
        Effect.sync(() => {
          if (epoch !== this.#epoch) return;
          if (upload.kind === "hosted") deps.importedHosted();
          else deps.imported();
          // A landed upload is not retried: drop kept bytes or let Main forget its staged file.
          this.#release([id]);
        })
      )
    );
  }

  /** Evicts oldest failed hosted-upload buffers when retained retry bytes exceed the budget. */
  #trimRetainedUploads(): void {
    const limit = this.#deps.maxRetainedUploadBytes ?? MAX_RETAINED_UPLOAD_BYTES;
    let retained = 0;
    for (const row of this.#rows) {
      if (row.status === "in_progress") continue;
      const upload = this.#uploads.get(row.id);
      if (upload?.kind === "hosted") retained += upload.bytes.byteLength;
    }
    if (retained <= limit) return;
    for (let i = this.#rows.length - 1; i >= 0 && retained > limit; i -= 1) {
      const row = this.#rows[i]!;
      if (row.status === "in_progress") continue;
      const upload = this.#uploads.get(row.id);
      if (upload?.kind !== "hosted") continue;
      this.#uploads.delete(row.id);
      retained -= upload.bytes.byteLength;
    }
  }

  #drop(drop: (row: DriveTransfer) => boolean): Effect.Effect<void> {
    return Effect.sync(() => {
      const dropped = this.#rows.filter(drop);
      if (dropped.length === 0) return;
      this.#release(dropped.map((row) => row.id));
      this.#rows = this.#rows.filter((row) => !drop(row));
      this.#deps.changed();
    });
  }

  /** Main forgets the staged files of rows that will not import again. */
  #release(ids: readonly string[]): void {
    const refs = ids.flatMap((id) => {
      this.#downloadDirs.delete(id);
      const upload = this.#uploads.get(id);
      this.#uploads.delete(id);
      return upload?.kind === "staged" ? [upload.ref] : [];
    });
    const node = this.#deps.node;
    if (node && refs.length > 0)
      this.#deps.fork(Effect.ignore(node.run("releaseStaged", { refs })));
  }
}
