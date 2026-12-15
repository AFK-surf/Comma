import {
  existsSync,
  mkdirSync,
  mkdtempSync,
  readdirSync,
  readFileSync,
  rmSync,
  statSync,
  writeFileSync,
} from "node:fs";
import { createRequire, syncBuiltinESMExports } from "node:module";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { afterEach, beforeEach, describe, expect, it } from "vitest";
import { installElectronAt } from "../install-electron";

const fs = createRequire(import.meta.url)("node:fs") as typeof import("node:fs");
const temporaryDirectories: string[] = [];
let memoryRename = fs.renameSync;

// The temporary directory is in memory (memory-tmp.ts), where renaming a
// directory onto a non-empty one replaces it. POSIX rename(2) fails with
// ENOTEMPTY instead, and the lock relies on that: the tests rename as POSIX does.
beforeEach(() => {
  memoryRename = fs.renameSync;
  fs.renameSync = (from, to) => {
    if (
      statSync(from).isDirectory() &&
      existsSync(to) &&
      statSync(to).isDirectory() &&
      readdirSync(to).length > 0
    )
      throw Object.assign(
        new Error(
          `ENOTEMPTY: directory not empty, rename '${String(from)}' -> '${String(to)}'`
        ),
        { code: "ENOTEMPTY" }
      );
    memoryRename(from, to);
  };
  syncBuiltinESMExports();
});

afterEach(() => {
  fs.renameSync = memoryRename;
  syncBuiltinESMExports();
  for (const directory of temporaryDirectories.splice(0))
    rmSync(directory, { recursive: true, force: true });
});

function electronPackage() {
  const root = mkdtempSync(join(tmpdir(), "electron-"));
  temporaryDirectories.push(root);
  const electronDir = join(root, "electron");
  mkdirSync(electronDir);
  return electronDir;
}

/** A lock directory that `pid` holds, as a process that took it left it. */
function heldLock(electronDir: string, pid: number, token: string) {
  const lockDir = `${electronDir}.install-lock`;
  mkdirSync(lockDir);
  writeFileSync(
    join(lockDir, `owner-${token}.json`),
    JSON.stringify({ pid, startedAt: 1_600_000_000_000, token })
  );
  return lockDir;
}

function deferred() {
  let resolve!: () => void;
  const promise = new Promise<void>((settle) => {
    resolve = settle;
  });
  return { promise, resolve };
}

/**
 * A virtual clock, sleep and lock tokens: `sleep` moves the clock, lets the
 * other caller's pending work run and calls `onSleep`.
 */
function lockWorld() {
  const world = { now: 1_700_000_000_000, sleeps: 0, tokens: 0 };
  const firstSleep = deferred();
  const options = {
    pollMs: 5,
    isPidAlive: (_pid: number): boolean | Promise<boolean> => true,
    now: () => world.now,
    sleep: async (ms: number) => {
      world.now += ms;
      world.sleeps += 1;
      firstSleep.resolve();
      await Promise.resolve();
    },
    token: () => `tok-${++world.tokens}`,
  };
  return { world, firstSleep: firstSleep.promise, options };
}

/**
 * Electron's install.js as far as the lock sees it: it returns when
 * `path.txt` exists, else it extracts into `dist` (where a second extraction
 * at the same time fails with EEXIST) and writes `path.txt` last. Between the
 * two it marks the extraction with `dist/Electron.app/sentinel`, calls
 * `extracting` and waits for `pause`. A second installer running at the same
 * time calls `overlapped`.
 */
function fakeInstaller(
  electronDir: string,
  {
    pause = Promise.resolve(),
    extracting = () => undefined,
    overlapped = () => undefined,
  }: { pause?: Promise<void>; extracting?: () => void; overlapped?: () => void } = {}
) {
  const runs = { extracted: 0, skipped: 0, active: 0, maxActive: 0 };
  const run = async () => {
    runs.active += 1;
    runs.maxActive = Math.max(runs.maxActive, runs.active);
    if (runs.active > 1) overlapped();
    try {
      if (existsSync(join(electronDir, "path.txt"))) {
        runs.skipped += 1;
        return;
      }
      mkdirSync(join(electronDir, "dist"), { recursive: true });
      mkdirSync(join(electronDir, "dist", "Electron.app"));
      writeFileSync(
        join(electronDir, "dist", "Electron.app", "sentinel"),
        "extracting"
      );
      extracting();
      await pause;
      writeFileSync(join(electronDir, "path.txt"), "Electron.app");
      runs.extracted += 1;
    } finally {
      runs.active -= 1;
    }
  };
  return { runs, run };
}

/** What the lock left beside the package: the lock or a private directory. */
function lockLeftovers(electronDir: string) {
  return readdirSync(dirname(electronDir)).filter((name) =>
    name.startsWith("electron.install-lock")
  );
}

describe("installElectronAt", () => {
  it("runs one installer at a time, and the second finds Electron installed", async () => {
    const electronDir = electronPackage();
    const { world, firstSleep, options } = lockWorld();
    // The first installer finishes only once the second caller waits for the lock.
    const installer = fakeInstaller(electronDir, { pause: firstSleep });

    await Promise.all([
      installElectronAt(electronDir, installer.run, options),
      installElectronAt(electronDir, installer.run, options),
    ]);

    expect(installer.runs).toEqual({
      extracted: 1,
      skipped: 1,
      active: 0,
      maxActive: 1,
    });
    expect(world.sleeps).toBeGreaterThan(0);
    expect(lockLeftovers(electronDir)).toEqual([]);
  });

  it("removes a dist directory that an interrupted extraction left", async () => {
    const electronDir = electronPackage();
    mkdirSync(join(electronDir, "dist", "Electron.app"), { recursive: true });
    const installer = fakeInstaller(electronDir);

    await installElectronAt(electronDir, installer.run, lockWorld().options);

    expect(installer.runs.extracted).toBe(1);
    expect(existsSync(join(electronDir, "path.txt"))).toBe(true);
  });

  it("takes over a lock whose process has ended", async () => {
    const electronDir = electronPackage();
    heldLock(electronDir, 4_000_000, "ended");
    const installer = fakeInstaller(electronDir);

    await installElectronAt(electronDir, installer.run, {
      ...lockWorld().options,
      isPidAlive: () => false,
    });

    expect(installer.runs.extracted).toBe(1);
    expect(lockLeftovers(electronDir)).toEqual([]);
  });

  it("leaves a lock alone that another waiter took over first", async () => {
    // D finds the ended process's lock and checks that process; meanwhile C
    // takes the lock over and starts extracting. D's removal must not reach
    // C's lock or C's extraction.
    const electronDir = electronPackage();
    heldLock(electronDir, 4_000_000, "ended");
    const { world, options } = lockWorld();
    const cExtracting = deferred();
    const releaseC = deferred();
    const installer = fakeInstaller(electronDir, {
      pause: releaseC.promise,
      extracting: cExtracting.resolve,
      // Without the lock D would run beside C: let both finish, to fail below.
      overlapped: releaseC.resolve,
    });
    const checks = { dCheckedEnded: false };

    const d = installElectronAt(electronDir, installer.run, {
      ...options,
      isPidAlive: (pid) =>
        pid === 4_000_000
          ? cExtracting.promise.then(() => {
              checks.dCheckedEnded = true;
              return false;
            })
          : true,
      sleep: async (ms) => {
        await options.sleep(ms);
        releaseC.resolve();
      },
    });
    const c = installElectronAt(electronDir, installer.run, {
      ...options,
      isPidAlive: (pid) => pid !== 4_000_000,
    });
    await Promise.all([c, d]);

    expect(checks.dCheckedEnded).toBe(true);
    expect(world.sleeps).toBeGreaterThan(0);
    expect(installer.runs).toEqual({
      extracted: 1,
      skipped: 1,
      active: 0,
      maxActive: 1,
    });
    expect(
      readFileSync(join(electronDir, "dist", "Electron.app", "sentinel"), "utf8")
    ).toBe("extracting");
    expect(lockLeftovers(electronDir)).toEqual([]);
  });

  it("never takes over a lock whose process still runs, however old", async () => {
    const electronDir = electronPackage();
    const lockDir = heldLock(electronDir, 4242, "live");
    mkdirSync(join(electronDir, "dist", "Electron.app"), { recursive: true });
    writeFileSync(join(electronDir, "dist", "Electron.app", "sentinel"), "holder");
    const { world, options } = lockWorld();
    world.now += 400_000;
    const installer = fakeInstaller(electronDir);

    await expect(
      installElectronAt(electronDir, installer.run, {
        ...options,
        isPidAlive: () => true,
        timeoutMs: 50,
      })
    ).rejects.toThrow(/Timed out after 50ms .*process 4242/);

    expect(installer.runs).toEqual({
      extracted: 0,
      skipped: 0,
      active: 0,
      maxActive: 0,
    });
    expect(readdirSync(lockDir)).toEqual(["owner-live.json"]);
    expect(
      readFileSync(join(electronDir, "dist", "Electron.app", "sentinel"), "utf8")
    ).toBe("holder");
    expect(lockLeftovers(electronDir)).toEqual(["electron.install-lock"]);
  });

  it("releases the lock when the installer fails", async () => {
    const electronDir = electronPackage();
    const { options } = lockWorld();
    const installer = fakeInstaller(electronDir);

    await expect(
      installElectronAt(
        electronDir,
        () => {
          throw new Error("download failed");
        },
        { ...options, timeoutMs: 1_000 }
      )
    ).rejects.toThrow("download failed");
    await installElectronAt(electronDir, installer.run, {
      ...options,
      timeoutMs: 1_000,
    });

    expect(installer.runs.extracted).toBe(1);
    expect(lockLeftovers(electronDir)).toEqual([]);
  });
});
