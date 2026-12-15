// Wire the macOS sensor, card host, and metadata probes. Tests can substitute the machine boundary.
import { execFile, spawn } from "node:child_process";
import { mkdir, readFile, rename, writeFile } from "node:fs/promises";
import { dirname, join } from "node:path";
import { homedir, tmpdir } from "node:os";

import type { WorkspacesValue } from "@comma/core/contract";
import type { ProactivityState } from "@comma/native-bridge";

import type { MainClock } from "../clock";
import {
  FileCardHostBridge,
  type FileCardShow,
  type SpawnFileCardHost,
} from "./file-card-host-bridge";
import { FileCardPresenter } from "./file-card-presenter";
import {
  createRealpathProbe,
  createSpotlightProbe,
  createStatProbe,
  createThumbnailProbe,
} from "./file-probes";
import { authorizedDocFolder } from "./companion-context";
import { watchFileIntents } from "./file-intent-watchers";
import { prewarmRecentFiles, type MdfindRunner } from "./spotlight-prewarm";
import type { FileDecidePort } from "./lane-f-engine";
import type { ProactivityLabels } from "./labels";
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
export { FileCardPresenter } from "./file-card-presenter";
export { CallDeliveryPresenter } from "./call-delivery-presenter";
export type { ProactivityProvider } from "./proactivity-service";

export function proactivityFeatureEnabled(
  workspaces: Pick<WorkspacesValue, "status" | "proactivityEnabled"> | null | undefined
): boolean {
  return workspaces?.status === "ready" && workspaces.proactivityEnabled === true;
}

export interface MacProactivityOptions {
  clock: MainClock;
  prepareHelperApp: () => Promise<string>;
  cardHostPath: string;
  fileCardPresenter?: FileCardPresenter | undefined;
  socketParent?: string;
  governanceStatePath?: string;
  pickDocFolder?: () => Promise<string | null>;
  onDocFolderPicked?: (path: string) => void;
  chooseApp?: () => Promise<string | null>;
  previewAnchor?: () =>
    | { x: number; y: number; width: number; height: number }
    | undefined;
  sampleThumbnail?: () => string | null;
  createThumbnail: (
    path: string,
    size: { width: number; height: number }
  ) => Promise<{ isEmpty(): boolean; toPNG(): Buffer }>;
  copyFileFallback?: (path: string) => Promise<boolean>;
  onScreenLock?: (listener: (locked: boolean) => void) => () => void;
  resolveSlack?: ProactivityServiceDeps["resolveSlack"];
  fileDecide?: FileDecidePort | undefined;
  publish: (state: ProactivityState) => void;
  appearance?: () => FileCardShow["appearance"];
  labels?: () => ProactivityLabels;
  logDiag?: ProactivityServiceDeps["logDiag"];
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

export function createMacFileCardPresenter(
  options: Pick<MacProactivityOptions, "clock" | "cardHostPath" | "machine">
) {
  return new FileCardPresenter({
    createCardHost: (onEvent) =>
      new FileCardHostBridge({
        executablePath: options.cardHostPath,
        onEvent,
        nowMono: () => options.clock.monotonicNowMs?.() ?? options.clock.now(),
        ...(options.machine?.spawnCardHost
          ? { spawnHost: options.machine.spawnCardHost }
          : {}),
      }),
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
    resolveSlack: options.resolveSlack,
    fileDecide: options.fileDecide,
    watchFiles:
      options.machine?.watchFiles ??
      ((onFile, stamp) =>
        watchFileIntents(
          {
            homeDirectory,
            statProbe,
            now: () => clock.now(),
            setTimer: (ms, fn) => clock.setTimer(ms, fn),
          },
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
    fileCardPresenter: options.fileCardPresenter ?? createMacFileCardPresenter(options),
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
    ...(options.pickDocFolder
      ? {
          pickDocFolder: async () =>
            authorizedDocFolder(await options.pickDocFolder!(), homeDirectory),
        }
      : {}),
    ...(options.onDocFolderPicked
      ? { onDocFolderPicked: options.onDocFolderPicked }
      : {}),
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
    ...(options.logDiag ? { logDiag: options.logDiag } : {}),
  });
}
