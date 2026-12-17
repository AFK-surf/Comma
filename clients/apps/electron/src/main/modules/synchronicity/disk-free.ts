import { statfs } from "node:fs/promises";
import { homedir } from "node:os";

/**
 * The bytes free to this account on the disk that holds the sync `root` (`statfs`'s `bavail` × `bsize`, read as
 * bigints so a large disk never loses precision); undefined where none is read or the count is past what a number
 * holds exactly. The home's disk stands in only where no root is set, or the root is the default one
 * (`allowHomeFallback`: the caller knows it is) and not made yet; any other root that is gone (a disk unplugged) or
 * refused says none, never the home disk's, and the home is not asked. A home that cannot be told reads none.
 */
export async function diskFreeBytes(
  root: string,
  {
    allowHomeFallback = false,
    home = homedir,
    read = statfs,
  }: {
    allowHomeFallback?: boolean;
    home?: () => string;
    read?: typeof statfs;
  } = {}
): Promise<number | undefined> {
  const count = async (path: string) => {
    const stats = await read(path, { bigint: true });
    const bytes = stats.bavail * stats.bsize;
    return bytes >= 0n && bytes <= BigInt(Number.MAX_SAFE_INTEGER)
      ? Number(bytes)
      : undefined;
  };
  if (root) {
    try {
      return await count(root);
    } catch (error) {
      const code = (error as NodeJS.ErrnoException | undefined)?.code;
      if (code !== "ENOENT" || !allowHomeFallback) return undefined;
    }
  }
  try {
    const dir = home();
    return dir ? await count(dir) : undefined;
  } catch {
    return undefined;
  }
}
