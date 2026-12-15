import { execFileSync } from "node:child_process";
import { randomUUID } from "node:crypto";
import {
  existsSync,
  mkdirSync,
  readFileSync,
  readdirSync,
  realpathSync,
  renameSync,
  rmSync,
  rmdirSync,
  unlinkSync,
  writeFileSync,
} from "node:fs";
import { createRequire } from "node:module";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

type Owner = { pid: number; startedAt: number; token: string };

export type InstallElectronOptions = {
  /** How long a waiting process sleeps between attempts to take the lock. */
  pollMs?: number;
  /** How long a process waits for the lock before it fails. */
  timeoutMs?: number;
  /** Whether the process that holds the lock still runs. */
  isPidAlive?: (pid: number) => boolean | Promise<boolean>;
  /** The clock for the timeout. */
  now?: () => number;
  /** Waits between attempts to take the lock. */
  sleep?: (ms: number) => Promise<void>;
  /** Names this process's hold on the lock. */
  token?: () => string;
};

/** Only a positive process id is probed: signal 0 to 0 or -1 reaches a group. */
function pidIsAlive(pid: number): boolean {
  if (!Number.isInteger(pid) || pid <= 0) return false;
  try {
    process.kill(pid, 0);
    return true;
  } catch (error) {
    return (error as NodeJS.ErrnoException).code !== "ESRCH";
  }
}

function delay(ms: number) {
  return new Promise<void>((resolve) => {
    setTimeout(resolve, ms);
  });
}

function errorCode(error: unknown) {
  return (error as NodeJS.ErrnoException).code;
}

/** Runs `action`, ignoring the listed error codes. */
function ignoring(codes: string[], action: () => void) {
  try {
    action();
  } catch (error) {
    if (!codes.includes(errorCode(error) ?? "")) throw error;
  }
}

/** Removes the lock directory only when it is empty: never another holder's lock. */
function removeEmptyLock(lockDir: string) {
  ignoring(["ENOENT", "ENOTEMPTY", "EEXIST"], () => rmdirSync(lockDir));
}

function lockEntries(lockDir: string): string[] {
  try {
    return readdirSync(lockDir);
  } catch (error) {
    if (errorCode(error) === "ENOENT") return [];
    throw error;
  }
}

function readOwner(file: string): Owner | undefined {
  try {
    const owner = JSON.parse(readFileSync(file, "utf8")) as Owner;
    return Number.isInteger(owner.pid) && owner.pid > 0 ? owner : undefined;
  } catch {
    return undefined;
  }
}

const ownerFilePattern = /^owner-.+\.json$/;

/**
 * Runs Electron's installer for the package in `electronDir` in one process
 * at a time. Vitest processes started at the same time (the packaged-app and
 * AirDrop checks of Client Build) each run this global setup, and two
 * installers that extract into the same `dist` directory fail with EEXIST.
 *
 * The lock is the directory `${electronDir}.install-lock`, holding one
 * `owner-<token>.json`. A process writes its owner file into a private
 * directory and renames that directory to the lock path: the rename fails
 * while the lock holds a file, so the lock appears complete or not at all.
 * Nothing here removes a lock directory with its contents: a holder deletes
 * only its own owner file, a waiter only the owner file of a process that has
 * ended, and then each removes the directory only if it is empty. A lock whose
 * process still runs is never taken over; the waiter fails after `timeoutMs`.
 *
 * A `dist` directory without `path.txt` is from an extraction that did not
 * finish and is removed before the installer runs; when `path.txt` exists,
 * the installer returns at once.
 */
export async function installElectronAt(
  electronDir: string,
  runInstaller: () => void | Promise<void>,
  {
    pollMs = 50,
    timeoutMs = 120_000,
    isPidAlive = pidIsAlive,
    now = Date.now,
    sleep = delay,
    token: newToken = randomUUID,
  }: InstallElectronOptions = {}
): Promise<void> {
  const lockDir = `${electronDir}.install-lock`;
  const token = newToken();
  const ownerFile = `owner-${token}.json`;
  const stage = `${lockDir}.stage-${process.pid}-${token}`;
  const deadline = now() + timeoutMs;
  mkdirSync(stage);
  let held = false;
  try {
    const owner: Owner = { pid: process.pid, startedAt: now(), token };
    writeFileSync(join(stage, ownerFile), JSON.stringify(owner));
    for (;;) {
      try {
        renameSync(stage, lockDir);
        held = true;
        break;
      } catch (error) {
        if (
          !["ENOTEMPTY", "EEXIST", "EPERM", "EACCES"].includes(errorCode(error) ?? "")
        )
          throw error;
      }
      const entries = lockEntries(lockDir);
      if (entries.length === 0) {
        // A holder between deleting its owner file and the directory.
        removeEmptyLock(lockDir);
        continue;
      }
      let reclaimed = false;
      const holders: number[] = [];
      for (const entry of entries) {
        if (!ownerFilePattern.test(entry)) continue;
        const holder = readOwner(join(lockDir, entry));
        if (!holder) continue;
        if (await isPidAlive(holder.pid)) {
          holders.push(holder.pid);
          continue;
        }
        // Only the file that was read: a lock taken since holds another one.
        ignoring(["ENOENT"], () => unlinkSync(join(lockDir, entry)));
        removeEmptyLock(lockDir);
        reclaimed = true;
      }
      if (reclaimed) continue;
      if (now() >= deadline)
        throw new Error(
          `Timed out after ${timeoutMs}ms waiting for another process to install Electron (lock ${lockDir}, held by ${holders.length > 0 ? `process ${holders.join(", ")}` : "an unreadable owner"}).`
        );
      await sleep(pollMs);
    }
    if (
      !existsSync(join(electronDir, "path.txt")) &&
      existsSync(join(electronDir, "dist"))
    )
      rmSync(join(electronDir, "dist"), { recursive: true, force: true });
    await runInstaller();
  } finally {
    if (held) {
      ignoring(["ENOENT"], () => unlinkSync(join(lockDir, ownerFile)));
      removeEmptyLock(lockDir);
    } else {
      // The private directory never became the lock.
      rmSync(stage, { recursive: true, force: true });
    }
  }
}

/**
 * Electron downloads its binary on the first `require("electron")` when it
 * is missing (pnpm does not run its install script). Each Node test file runs
 * in a process of its own, so two files requiring Electron at once extracted
 * into the same `node_modules/electron/dist` and one failed with EEXIST.
 * Install it once, before any test file runs; when it is installed already,
 * Electron's installer returns at once.
 */
export default async function installElectron(): Promise<void> {
  const electronApp = fileURLToPath(
    new URL("../apps/electron/package.json", import.meta.url)
  );
  const installer = createRequire(electronApp).resolve("electron/install.js");
  // One lock path for every symlink to the package.
  const electronDir = realpathSync(dirname(installer));
  await installElectronAt(electronDir, () => {
    execFileSync(process.execPath, [installer], { stdio: "inherit" });
  });
}
