import type { CallFn } from "@comma/core-client";
import type { DriveBatchDownloaded, DriveDownloaded } from "@comma/core/contract";
import { messages, type CommaLocale } from "@comma/i18n";
import { getNativeBridge, type CommaNativeBridge } from "@comma/native-bridge";
import { toast } from "@comma/ui/components/toast";
import { revealLabel, saveThroughBrowser } from "../../runtime-files/fileDownloads";
import type { DriveFile, DriveTransfer } from "./driveStore";

/**
 * What a window shows of Drive's transfers, which the core runs
 * (`drive.download`, `drive.upload`, `drive.retryTransfer`): the toasts, a
 * web download's save through the browser, and the files a person picked,
 * staged with Main before the core imports them.
 *
 * A download's toasts are keyed by its file, so its progress is replaced by
 * its outcome under the same id.
 */

type DriveTransferBridge = Pick<
  CommaNativeBridge,
  "files" | "os" | "platform" | "synchronicity"
>;

export interface DriveTransferDeps {
  call: CallFn;
  bridge?: DriveTransferBridge;
  locale: CommaLocale;
  /**
   * Skip the progress and success toasts. Reveal-in-Finder downloads first
   * only as a means to an end, and the Finder window that follows is its own
   * confirmation; failures still toast.
   */
  quiet?: boolean;
}

export const driveDownloadToastId = (key: string) => `comma-drive-download-${key}`;

// Update a transfer's existing notification to its terminal result. Sonner
// resets its duration on update; a separate dismiss can overtake a queued add.

const showDownloadInProgress = (
  toastKey: string,
  fileName: string,
  locale: CommaLocale
) => {
  toast(messages.ui_file_downloading(undefined, { locale }), {
    description: fileName,
    duration: Number.POSITIVE_INFINITY,
    id: driveDownloadToastId(toastKey),
    testId: driveDownloadToastId(toastKey),
  });
};

const showDownloadFailed = (
  toastKey: string,
  description: string,
  locale: CommaLocale
) => {
  toast.error(messages.file_download_failed_title(undefined, { locale }), {
    description,
    id: driveDownloadToastId(toastKey),
    testId: driveDownloadToastId(toastKey),
  });
};

const showRevealFailed = (fileName: string, locale: CommaLocale) => {
  toast.error(messages.file_download_missing_title(undefined, { locale }), {
    description: messages.file_download_missing_description({ fileName }, { locale }),
    id: "comma-drive-reveal-failed",
    testId: "comma-drive-reveal-failed",
  });
};

const showOpenFailed = (fileName: string, locale: CommaLocale) => {
  toast.error(messages.file_download_open_failed_title(undefined, { locale }), {
    description: messages.file_download_open_failed_description(
      { fileName },
      { locale }
    ),
    id: "comma-drive-reveal-failed",
    testId: "comma-drive-reveal-failed",
  });
};

export const revealDriveDownload = (
  bridge: DriveTransferBridge,
  downloadRef: string,
  fileName: string,
  locale: CommaLocale
) => {
  void bridge.files.revealDownload({ downloadRef }).then((result) => {
    if (result.status !== "revealed") {
      showRevealFailed(fileName, locale);
    }
  });
};

const showSavedInDownloads = ({
  bridge,
  locale,
  saved,
  toastKey,
}: {
  bridge: DriveTransferBridge;
  locale: CommaLocale;
  saved: { downloadRef: string; fileName: string };
  toastKey: string;
}) => {
  toast.success(messages.file_download_complete_title(undefined, { locale }), {
    actions: [
      {
        hierarchy: "secondary-gray",
        label: revealLabel(bridge.os, locale),
        onPress: () =>
          revealDriveDownload(bridge, saved.downloadRef, saved.fileName, locale),
      },
      {
        hierarchy: "tertiary-gray",
        label: messages.file_download_open(undefined, { locale }),
        onPress: () => {
          void bridge.files
            .openDownload({ downloadRef: saved.downloadRef })
            .then((result) => {
              if (result.status !== "opened") {
                showOpenFailed(saved.fileName, locale);
              }
            });
        },
      },
    ],
    description: messages.file_download_complete_description(
      { fileName: saved.fileName },
      { locale }
    ),
    id: driveDownloadToastId(toastKey),
    testId: driveDownloadToastId(toastKey),
  });
};

/** Shows a finished download: Main saved it, or the browser saves its bytes now. */
function showDownloaded(
  downloaded: DriveDownloaded,
  fileName: string,
  toastKey: string,
  { bridge = getNativeBridge(), locale, quiet = false }: DriveTransferDeps
) {
  if ("saved" in downloaded) {
    if (!quiet)
      showSavedInDownloads({
        bridge,
        locale,
        saved: downloaded.saved,
        toastKey: toastKey,
      });
    return;
  }
  saveThroughBrowser(
    new Blob([downloaded.bytes as Uint8Array<ArrayBuffer>], {
      type: downloaded.mediaType,
    }),
    fileName
  );
  if (quiet) return;
  toast.success(messages.file_download_complete_title(undefined, { locale }), {
    description: messages.file_download_complete_browser_description(
      { fileName },
      { locale }
    ),
    id: driveDownloadToastId(toastKey),
    testId: driveDownloadToastId(toastKey),
  });
}

export async function downloadDriveFile(
  file: Pick<DriveFile, "id" | "name">,
  deps: DriveTransferDeps
): Promise<boolean> {
  const { call, locale, quiet = false } = deps;
  if (!quiet) showDownloadInProgress(file.id, file.name, locale);
  let downloaded: DriveDownloaded;
  try {
    downloaded = await call("drive.download", { file: file.id });
  } catch {
    showDownloadFailed(
      file.id,
      messages.file_download_failed_description({ fileName: file.name }, { locale }),
      locale
    );
    return false;
  }
  showDownloaded(downloaded, file.name, file.id, deps);
  return true;
}

export interface DriveBatchDownloadOptions {
  baseFolderPath?: string | undefined;
  rootFolderName?: string | undefined;
}

/**
 * Downloads a selection as one folder operation: on desktop the core creates a
 * folder in Downloads preserving the selected directory tree (and the toast
 * offers Reveal in Finder for that folder); on web the core packs the same
 * folder tree into a single `.zip` archive for the browser to save.
 */
export async function downloadDriveFiles(
  files: readonly Pick<DriveFile, "id" | "name">[],
  deps: DriveTransferDeps,
  options?: DriveBatchDownloadOptions
): Promise<void> {
  if (files.length === 0) return;
  const { bridge = getNativeBridge(), call, locale } = deps;
  const toastId = "comma-drive-download-all";
  toast(messages.ui_file_downloading(undefined, { locale }), {
    description: messages.drive_download_all_progress(
      { count: String(files.length) },
      { locale }
    ),
    duration: Number.POSITIVE_INFINITY,
    id: toastId,
    testId: toastId,
  });

  let outcome: DriveBatchDownloaded;
  try {
    outcome = await call("drive.downloadBatch", {
      files: files.map((file) => file.id),
      ...(options?.baseFolderPath ? { baseFolderPath: options.baseFolderPath } : {}),
      ...(options?.rootFolderName ? { rootFolderName: options.rootFolderName } : {}),
    });
  } catch {
    toast.error(messages.file_download_failed_title(undefined, { locale }), {
      description: messages.drive_download_all_failed(
        { count: String(files.length) },
        { locale }
      ),
      id: toastId,
      testId: toastId,
    });
    return;
  }

  if (outcome.archive) {
    saveThroughBrowser(
      new Blob([outcome.archive.bytes as Uint8Array<ArrayBuffer>], {
        type: "application/zip",
      }),
      outcome.archive.fileName
    );
  }

  if (outcome.saved === 0) {
    toast.error(messages.file_download_failed_title(undefined, { locale }), {
      description: messages.drive_download_all_failed(
        { count: String(outcome.failed || files.length) },
        { locale }
      ),
      id: toastId,
      testId: toastId,
    });
    return;
  }

  const folder = outcome.folder;
  toast.success(messages.file_download_complete_title(undefined, { locale }), {
    ...(folder
      ? {
          actions: [
            {
              hierarchy: "secondary-gray" as const,
              label: revealLabel(bridge.os, locale),
              onPress: () =>
                revealDriveDownload(
                  bridge,
                  folder.downloadRef,
                  folder.folderName,
                  locale
                ),
            },
          ],
        }
      : {}),
    description:
      outcome.failed === 0
        ? messages.drive_download_all_complete(
            { count: String(outcome.saved) },
            { locale }
          )
        : messages.drive_download_all_partial(
            { failed: String(outcome.failed), saved: String(outcome.saved) },
            { locale }
          ),
    id: toastId,
    testId: toastId,
  });
}

const MAX_HOSTED_UPLOAD_BYTES = 50 * 1024 * 1024;
const REMOTE_BATCH_MAX_FILES = 16;
const REMOTE_BATCH_MAX_BYTES = 32 * 1024 * 1024;
const STAGED_BATCH_MAX_FILES = 1000;

const isCancelledError = (error: unknown): boolean =>
  (error as { code?: unknown } | null)?.code === "cancelled";

const isRetryExpiredError = (error: unknown): boolean =>
  (error as { code?: unknown } | null)?.code === "not_found" ||
  String(error).includes("no longer kept");

export type DriveUploadSource =
  | File
  | {
      file: File;
      relativeDir?: string;
    };

interface NormalizedUploadSource {
  file: File;
  relativeDir: string;
}

const relativeDirOf = (source: File): string =>
  source.webkitRelativePath
    ? source.webkitRelativePath.split("/").slice(0, -1).join("/")
    : "";

const normalizeUploadSource = (source: DriveUploadSource): NormalizedUploadSource =>
  source instanceof File
    ? { file: source, relativeDir: relativeDirOf(source) }
    : {
        file: source.file,
        relativeDir: source.relativeDir ?? relativeDirOf(source.file),
      };

function batchRemoteSources(
  sources: readonly NormalizedUploadSource[]
): NormalizedUploadSource[][] {
  const batches: NormalizedUploadSource[][] = [];
  let current: NormalizedUploadSource[] = [];
  let currentBytes = 0;
  for (const source of sources) {
    const size = Math.max(0, source.file.size);
    if (
      current.length > 0 &&
      (current.length >= REMOTE_BATCH_MAX_FILES ||
        currentBytes + size > REMOTE_BATCH_MAX_BYTES)
    ) {
      batches.push(current);
      current = [];
      currentBytes = 0;
    }
    current.push(source);
    currentBytes += size;
  }
  if (current.length > 0) batches.push(current);
  return batches;
}

const showUploadFailed = (locale: CommaLocale) => {
  toast.error(messages.drive_upload_failed_publish(undefined, { locale }), {
    id: "comma-drive-upload-failed",
    testId: "comma-drive-upload-failed",
  });
};

/**
 * Uploads picked or dropped files into a space: local-node spaces stage each
 * file with Main (Electron) so the node imports it directly; writable hosted
 * spaces (such as a Team Workspace's Organization Drive) read and dispatch
 * bounded batches of bytes over HTTP on both Desktop and Web so large folder
 * and multi-directory drop uploads share one memory and RPC batch limit.
 * Each item preserves its relative directory (from `relativeDir` on dropped
 * trees or `webkitRelativePath` on picked folders).
 */
export async function uploadDriveFiles(
  sources: readonly DriveUploadSource[],
  target: {
    folderPath?: string;
    remote?: boolean;
    spaceId: string;
    workspaceId?: string;
  },
  { bridge = getNativeBridge(), call, locale }: DriveTransferDeps
): Promise<void> {
  if (sources.length === 0) return;
  const items = sources.map(normalizeUploadSource);
  let hadFailure = false;

  if (target.remote) {
    for (const batch of batchRemoteSources(items)) {
      const prepared = await Promise.all(
        batch.map(async ({ file, relativeDir }) => {
          if (file.size > MAX_HOSTED_UPLOAD_BYTES) return null;
          const buffer = await file.arrayBuffer().catch(() => null);
          if (!buffer) return null;
          return {
            bytes: new Uint8Array(buffer),
            name: file.name,
            ...(relativeDir ? { relativeDir } : {}),
          };
        })
      );
      const files = prepared.filter((file) => file !== null);
      if (files.length < batch.length) hadFailure = true;
      if (files.length === 0) continue;
      try {
        await call("drive.upload", {
          space: target.spaceId,
          ...(target.folderPath ? { folderPath: target.folderPath } : {}),
          ...(target.workspaceId ? { workspaceId: target.workspaceId } : {}),
          files,
        });
      } catch (error) {
        if (isCancelledError(error)) return;
        hadFailure = true;
      }
    }
    if (hadFailure) showUploadFailed(locale);
    return;
  }

  for (let offset = 0; offset < items.length; offset += STAGED_BATCH_MAX_FILES) {
    const batch = items.slice(offset, offset + STAGED_BATCH_MAX_FILES);
    const staged = await Promise.all(
      batch.map(async ({ file, relativeDir }) => {
        const result = await bridge.synchronicity
          .stageImport({ source: file })
          .catch(() => ({ status: "unavailable" }) as const);
        if (result.status !== "staged") return null;
        return {
          name: file.name,
          ref: result.ref,
          ...(relativeDir ? { relativeDir } : {}),
        };
      })
    );
    const files = staged.filter((file) => file !== null);
    if (files.length < batch.length) hadFailure = true;
    if (files.length === 0) continue;
    try {
      await call("drive.upload", {
        space: target.spaceId,
        ...(target.folderPath ? { folderPath: target.folderPath } : {}),
        ...(target.workspaceId ? { workspaceId: target.workspaceId } : {}),
        files,
      });
    } catch (error) {
      if (isCancelledError(error)) return;
      hadFailure = true;
    }
  }
  if (hadFailure) showUploadFailed(locale);
}

/** Runs a failed transfer again; a download shows its outcome as a first one does. */
export async function retryDriveTransfer(
  transfer: DriveTransfer,
  deps: DriveTransferDeps
): Promise<void> {
  const { call, locale } = deps;
  const toastKey = transfer.fileId ?? transfer.id;
  const download = transfer.direction === "download";
  if (download) showDownloadInProgress(toastKey, transfer.fileName, locale);
  try {
    const downloaded = await call("drive.retryTransfer", { transfer: transfer.id });
    if (downloaded) showDownloaded(downloaded, transfer.fileName, toastKey, deps);
  } catch (error) {
    if (download) {
      showDownloadFailed(
        toastKey,
        messages.file_download_failed_description(
          { fileName: transfer.fileName },
          { locale }
        ),
        locale
      );
    } else if (isRetryExpiredError(error)) {
      toast.error(messages.drive_upload_failed_publish(undefined, { locale }), {
        description: messages.drive_upload_retry_expired(
          { fileName: transfer.fileName },
          { locale }
        ),
        id: `comma-drive-upload-retry-${transfer.id}`,
        testId: `comma-drive-upload-retry-${transfer.id}`,
      });
    }
  }
}
