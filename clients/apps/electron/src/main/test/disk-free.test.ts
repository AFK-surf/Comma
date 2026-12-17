import type { statfs } from "node:fs/promises";
import { tmpdir } from "node:os";
import { expect, it } from "vitest";
import { diskFreeBytes } from "../modules/synchronicity/disk-free";

// The free space the Drive sync picker says: the sync root's disk; the home's only where no root is set or the
// default root is not made yet; nothing where neither reads. Exact counts through a stand-in `statfs`, the real one
// only as a smoke reading.

const fail = (code: string) => Object.assign(new Error(code), { code });

// (a stand-in `statfs`: each folder's free blocks of 4 KiB, or the error it fails with)
const disks = (folders: Record<string, bigint | string>) =>
  (async (path: string) => {
    const said = folders[path.toString()];
    if (said === undefined) throw fail("ENOENT");
    if (typeof said === "string") throw fail(said);
    return { bavail: said, bsize: 4096n };
  }) as unknown as typeof statfs;

const lin = "/Users/lin";
const home = () => lin;
// (a home that cannot be told, or must not be asked)
const noHome = (): string => {
  throw new Error("home asked");
};

it("reads the sync root's disk, exactly, a full one as 0, without asking for the home", async () => {
  const read = disks({
    "/Users/lin/Comma Drive": 10n,
    "/Volumes/Full/Comma Drive": 0n,
  });
  const opts = { allowHomeFallback: true, home: noHome, read };
  expect(await diskFreeBytes("/Users/lin/Comma Drive", opts)).toBe(40960);
  expect(await diskFreeBytes("/Volumes/Full/Comma Drive", opts)).toBe(0);
});

it("reads the home's disk while the default root is not made yet, or no root is set", async () => {
  const read = disks({ [lin]: 3n, "C:\\Users\\Lin": 2n });
  expect(
    await diskFreeBytes("/Users/lin/Comma Drive", {
      allowHomeFallback: true,
      home,
      read,
    })
  ).toBe(12288);
  expect(await diskFreeBytes("", { home, read })).toBe(12288);
  expect(
    await diskFreeBytes("C:\\Users\\Lin\\Comma Drive", {
      allowHomeFallback: true,
      home: () => "C:\\Users\\Lin",
      read,
    })
  ).toBe(8192);
});

it("never says the home's disk for a root the person chose that is gone, or any root refused or unreadable", async () => {
  // (the home reads, and has room: it must neither stand in nor be asked)
  const read = disks({
    [lin]: 3n,
    "C:\\Users\\Lin": 2n,
    "/Users/lin/Locked": "EACCES",
    "/Volumes/Odd/Comma Drive": -1n,
  });
  const asked: string[] = [];
  const readableHome = () => {
    asked.push(lin);
    return lin;
  };
  const chosen = { home: readableHome, read };
  expect(await diskFreeBytes("/Users/lin/mnt/Work/Sync", chosen)).toBeUndefined();
  expect(
    await diskFreeBytes("/Users/lin/../../Volumes/Work/Sync", chosen)
  ).toBeUndefined();
  expect(await diskFreeBytes("/Volumes/Work/Comma Drive", chosen)).toBeUndefined();
  expect(await diskFreeBytes("D:\\Sync", chosen)).toBeUndefined();
  const defaultRoot = { allowHomeFallback: true, home: readableHome, read };
  expect(await diskFreeBytes("/Users/lin/Locked", defaultRoot)).toBeUndefined();
  expect(await diskFreeBytes("/Volumes/Odd/Comma Drive", defaultRoot)).toBeUndefined();
  expect(asked).toEqual([]);
});

it("reads nothing where the home cannot be told, or the count is past what a number holds", async () => {
  const read = disks({ "/big": 2n ** 60n });
  expect(await diskFreeBytes("", { home: noHome, read })).toBeUndefined();
  expect(
    await diskFreeBytes("/Users/lin/Comma Drive", {
      allowHomeFallback: true,
      home: noHome,
      read,
    })
  ).toBeUndefined();
  expect(await diskFreeBytes("/big", { home, read })).toBeUndefined();
});

it("reads this computer's own disk through the real statfs", async () => {
  expect(await diskFreeBytes(tmpdir())).toBeGreaterThanOrEqual(0);
});
