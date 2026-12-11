// The production wiring of lane F on macOS: the real sensor (through LaunchServices), the card host binary, the
// file probes on Main's clock and the directory watchers. The composition root (`modules/electron-main.module.ts`)
// gives it what only it has: the session, the native event bus and the Computer Use permission flow.
import { execFile, spawn } from "node:child_process";
import { mkdir, readFile, rename, writeFile } from "node:fs/promises";
import { dirname } from "node:path";
import { homedir, tmpdir } from "node:os";
import { join } from "node:path";

import type { WorkspacesValue } from "@comma/core/contract";
import type { ProactivityState } from "@comma/native-bridge";

import type { MainClock } from "../clock";
import {
  FileCardHostBridge,
  type FileCardShow,
  type SpawnFileCardHost,
} from "./file-card-host-bridge";
import {
  createRealpathProbe,
  createSpotlightProbe,
  createStatProbe,
  createThumbnailProbe,
} from "./file-probes";
import { watchFileIntents } from "./file-intent-watchers";
import { prewarmRecentFiles, type MdfindRunner } from "./spotlight-prewarm";
import type { FileDecidePort } from "./lane-f-engine";
import type { ProactivityLabels } from "./proactivity-labels";
import { ProactivityService, type ProactivityServiceDeps } from "./proactivity-service";
import {
  openSensorLauncher,
  SensorProcess,
  type LaunchSensor,
  type OpenSensorListener,
} from "./sensor-bridge";

export {
  gatedProactivityProvider,
  ProactivityService,
  unavailableProactivityProvider,
} from "./proactivity-service";
export type { ProactivityProvider } from "./proactivity-service";

/**
 * The server's Proactivity feature flag as the client core's workspace list (`{ topic: "workspaces" }`) says it for
 * the signed-in account: on only while a ready list says so, off while signed out, loading or failed. Every part of
 * Proactivity in Main takes it (`ProactivityService.setFeatureEnabled`).
 */
export function proactivityFeatureEnabled(
  workspaces: Pick<WorkspacesValue, "status" | "proactivityEnabled"> | null | undefined
): boolean {
  return workspaces?.status === "ready" && workspaces.proactivityEnabled === true;
}

export interface MacProactivityOptions {
  clock: MainClock;
  /** The standalone Computer Use helper app the sensor runs as (`--prepare-app`). */
  prepareHelperApp: () => Promise<string>;
  /** `ProactiveFileCardHost`'s executable (`dist/native/macos/ProactiveFileCardHost` or the packaged resource). */
  cardHostPath: string;
  /**
   * Where the sensor's private socket directory goes (a 0700 `mkdtemp`). The default is the OS temporary directory:
   * a deep `userData` path could pass the 104-byte `sockaddr_un` limit and the sensor could not connect.
   */
  socketParent?: string;
  /** The local file the device-level budgets and mute ends are kept in (no paths or text). */
  governanceStatePath?: string;
  /** Shows the macOS app chooser and answers the chosen `.app` path, or null when cancelled. */
  chooseApp?: () => Promise<string | null>;
  /** Where Settings' preview goes without a box from the page: inside the focused Comma window. */
  previewAnchor?: () =>
    | { x: number; y: number; width: number; height: number }
    | undefined;
  /** A 144-pixel sample PNG (base64) for the preview's image card, made in memory. */
  sampleThumbnail?: () => string | null;
  createThumbnail: (
    path: string,
    size: { width: number; height: number }
  ) => Promise<{ isEmpty(): boolean; toPNG(): Buffer }>;
  copyFileFallback?: (path: string) => Promise<boolean>;
  fileDecide?: FileDecidePort | undefined;
  publish: (state: ProactivityState) => void;
  appearance?: () => FileCardShow["appearance"];
  labels?: () => ProactivityLabels;
  /**
   * What only an assembly test replaces, at the edge of the machine: the sensor's socket and launch (the sensor speaks
   * its real protocol through them), the card host's process (its lines are the real bridge's), the directory
   * watchers, Spotlight's `mdfind` (the warm-up reads its lines), and the file system's `realpath` and `stat`.
   * Absent: the real ones.
   */
  machine?: {
    openSensorListener?: OpenSensorListener;
    launchSensor?: LaunchSensor;
    spawnCardHost?: SpawnFileCardHost;
    watchFiles?: ProactivityServiceDeps["watchFiles"];
    mdfind?: MdfindRunner;
    realpath?: ProactivityServiceDeps["realpath"];
    statProbe?: ProactivityServiceDeps["statProbe"];
  };
}

/** Installs (or finds) the standalone Computer Use helper app the sensor runs as, as the connector does. */
export function prepareComputerUseHelperApp(helperApp: string): Promise<string> {
  const executable = join(helperApp, "Contents", "MacOS", "CommaComputerUseDaemon");
  return new Promise((resolve, reject) => {
    execFile(
      executable,
      ["--prepare-app"],
      { encoding: "utf8", timeout: 15_000 },
      (error, stdout) => {
        const path = stdout?.trim();
        if (error || !path)
          reject(error ?? new Error("Computer Use returned no application path."));
        else resolve(path);
      }
    );
  });
}

/** The bundle id and display name of an `.app`, read from its Info.plist with `plutil` (binary plists too). */
export async function readAppBundleInfo(
  appPath: string
): Promise<{ bundleId: string; appName: string } | null> {
  const plist = join(appPath, "Contents", "Info.plist");
  const read = (key: string) =>
    new Promise<string | null>((resolve) => {
      execFile(
        "/usr/bin/plutil",
        ["-extract", key, "raw", "-o", "-", plist],
        { encoding: "utf8", timeout: 2_000 },
        (error, stdout) => resolve(error ? null : stdout.trim() || null)
      );
    });
  const bundleId = await read("CFBundleIdentifier");
  if (!bundleId || bundleId.length > 255) return null;
  const appName =
    (await read("CFBundleDisplayName")) ??
    (await read("CFBundleName")) ??
    appPath
      .split("/")
      .pop()!
      .replace(/\.app$/, "");
  return { bundleId, appName: appName.slice(0, 160) };
}

/**
 * The preview's sample image: a 144-pixel soft gradient drawn in memory (no file is read), as PNG base64, so the
 * image card shows a picture rather than the document icon.
 */
export function proactivitySampleThumbnail(image: {
  createFromBitmap(
    buffer: Buffer,
    options: { width: number; height: number }
  ): { toPNG(): Buffer; isEmpty(): boolean };
}): string | null {
  const size = 144;
  const pixels = Buffer.alloc(size * size * 4);
  for (let y = 0; y < size; y++)
    for (let x = 0; x < size; x++) {
      const at = (y * size + x) * 4;
      // BGRA: a sky-to-sea gradient with a pale band, like a screenshot of a page.
      const band = y > 40 && y < 56 ? 40 : 0;
      pixels[at] = Math.min(255, 200 + Math.round((x / size) * 55));
      pixels[at + 1] = Math.min(255, 150 + Math.round((y / size) * 60) + band);
      pixels[at + 2] = Math.min(255, 90 + band * 3);
      pixels[at + 3] = 255;
    }
  const png = image.createFromBitmap(pixels, { width: size, height: size });
  return png.isEmpty() ? null : png.toPNG().toString("base64");
}

/** A small JSON state file, written atomically with mode 0600. */
function jsonStateFile(path: string) {
  let writing = Promise.resolve();
  return {
    load: async () => JSON.parse(await readFile(path, "utf8")) as unknown,
    save: (state: unknown) => {
      writing = writing
        .then(async () => {
          await mkdir(dirname(path), { recursive: true });
          const temporary = `${path}.tmp`;
          await writeFile(temporary, `${JSON.stringify(state)}\n`, { mode: 0o600 });
          await rename(temporary, path);
        })
        .catch(() => undefined);
    },
  };
}

function execute(command: string, args: string[]) {
  return new Promise<{ code: number | null }>((resolve) => {
    const child = spawn(command, args, { stdio: "ignore" });
    child.once("error", () => resolve({ code: -1 }));
    child.once("exit", (code) => resolve({ code }));
  });
}

export function createMacProactivityService(options: MacProactivityOptions) {
  const { clock } = options;
  const homeDirectory = homedir();
  const statProbe = options.machine?.statProbe ?? createStatProbe(clock);
  const launch = options.machine?.launchSensor ?? openSensorLauncher(execute);
  return new ProactivityService({
    clock,
    homeDirectory,
    tmpDirectories: [tmpdir()],
    statProbe,
    spotlight: createSpotlightProbe(clock, { homeDirectory }),
    thumbnail: createThumbnailProbe(clock, options.createThumbnail),
    realpath: options.machine?.realpath ?? createRealpathProbe(clock),
    fileDecide: options.fileDecide,
    watchFiles:
      options.machine?.watchFiles ??
      ((onFile, stamp) =>
        watchFileIntents(
          { homeDirectory, statProbe, now: () => clock.now() },
          onFile,
          stamp
        )),
    // Spotlight's 30-day record (spotlight-prewarm.ts), read when the service says files may enter the pool.
    prewarmFiles: (onFile) =>
      prewarmRecentFiles(
        {
          clock,
          homeDirectory,
          tmpDirectories: [tmpdir()],
          ...(options.machine?.mdfind ? { run: options.machine.mdfind } : {}),
        },
        onFile
      ),
    createSensor: (events, onFailure) =>
      new SensorProcess({
        clock,
        prepareHelperApp: options.prepareHelperApp,
        launch,
        socketParent: options.socketParent ?? tmpdir(),
        events,
        onFailure,
        ...(options.machine?.openSensorListener
          ? { openListener: options.machine.openSensorListener }
          : {}),
      }),
    createCardHost: (onEvent) =>
      new FileCardHostBridge({
        executablePath: options.cardHostPath,
        onEvent,
        nowMono: () => clock.monotonicNowMs?.() ?? clock.now(),
        ...(options.machine?.spawnCardHost
          ? { spawnHost: options.machine.spawnCardHost }
          : {}),
      }),
    // Accessibility only: the helper's own trust prompt and the Accessibility pane, never the Computer Use
    // permission window (which also asks for Screen Recording).
    openAccessibilityPermission: async () => {
      const helperApp = await options.prepareHelperApp();
      const result = await execute("/usr/bin/open", [
        "-n",
        "-g",
        helperApp,
        "--args",
        "--proactivity-accessibility-prompt",
      ]);
      return result.code === 0;
    },
    ...(options.chooseApp
      ? {
          pickApp: async () => {
            const path = await options.chooseApp!();
            return path ? readAppBundleInfo(path) : null;
          },
        }
      : {}),
    ...(options.previewAnchor ? { previewAnchor: options.previewAnchor } : {}),
    ...(options.sampleThumbnail ? { sampleThumbnail: options.sampleThumbnail } : {}),
    ...(options.governanceStatePath
      ? { governanceStore: jsonStateFile(options.governanceStatePath) }
      : {}),
    publish: options.publish,
    ...(options.copyFileFallback ? { copyFileFallback: options.copyFileFallback } : {}),
    ...(options.appearance ? { appearance: options.appearance } : {}),
    ...(options.labels ? { labels: options.labels } : {}),
  });
}
