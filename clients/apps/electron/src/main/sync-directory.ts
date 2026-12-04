import { constants } from "node:fs";
import { open } from "node:fs/promises";

const UNSUPPORTED_DIRECTORY_SYNC_CODES = new Set([
  "EBADF",
  "EINVAL",
  "EISDIR",
  "ENOTSUP",
  "EPERM",
]);

export type DirectorySyncHandle = Readonly<{
  close(): Promise<void>;
  sync(): Promise<void>;
}>;

export type SyncDirectoryOptions = Readonly<{
  openDirectory?: (path: string, flags: number) => Promise<DirectorySyncHandle>;
  platform?: NodeJS.Platform;
}>;

export function isDirectorySyncUnsupported(error: unknown): boolean {
  const code = (error as NodeJS.ErrnoException | undefined)?.code;
  return typeof code === "string" && UNSUPPORTED_DIRECTORY_SYNC_CODES.has(code);
}

/**
 * Flush directory metadata where the host OS and filesystem support `fsync` on a
 * read-only directory descriptor. Windows rejects directory `FlushFileBuffers`
 * with `EPERM`; unsupported filesystems return `EBADF`, `EINVAL`, `EISDIR`,
 * `ENOTSUP`, or `EPERM`. Other I/O errors still propagate.
 */
export async function syncDirectory(
  path: string,
  options: SyncDirectoryOptions = {}
): Promise<void> {
  if ((options.platform ?? process.platform) === "win32") return;

  const openDirectory = options.openDirectory ?? open;
  let handle: DirectorySyncHandle | undefined;
  try {
    handle = await openDirectory(path, constants.O_RDONLY);
    await handle.sync();
  } catch (error) {
    if (!isDirectorySyncUnsupported(error)) throw error;
  } finally {
    await handle?.close().catch(() => undefined);
  }
}
