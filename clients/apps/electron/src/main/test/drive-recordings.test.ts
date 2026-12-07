import {
  mkdtemp,
  mkdir,
  readFile,
  realpath,
  rm,
  symlink,
  writeFile,
} from "node:fs/promises";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { afterEach, describe, expect, it, vi } from "vitest";
import type { SynchronicityState } from "@comma/native-bridge";
import { DriveRecordingStore } from "../modules/audio-capture/drive-recordings";
import { MEETING_APPS } from "../modules/meeting-presence";

const directories: string[] = [];
afterEach(async () => {
  await Promise.all(
    directories.splice(0).map((path) => rm(path, { recursive: true, force: true }))
  );
});

async function fixture() {
  const directory = await mkdtemp(join(tmpdir(), "comma-recording-drive-"));
  directories.push(directory);
  const localRoot = join(directory, "Custom Drive");
  await mkdir(join(localRoot, "recording"), { recursive: true });
  const state = {
    status: "ready",
    defaultSpace: "comma-drive",
    localRoot,
    spaces: [{ id: "comma-drive", sourcePath: localRoot }],
  } as SynchronicityState;
  const imported: Buffer[] = [];
  /** The space's files, as its listing has them. */
  const listed: string[] = [];
  const drive = {
    state: vi.fn(async () => state),
    write: vi.fn(async () => ({ status: "done" as const })),
    importFile: vi.fn(
      async ({ sourcePath }: { sourcePath: string; space: string; path: string }) => {
        imported.push(await readFile(sourcePath));
        return { status: "done" as const };
      }
    ),
    list: vi.fn(async ({ prefix = "" }: { space: string; prefix?: string }) => ({
      entries: listed
        .filter((path) => path.startsWith(prefix))
        .map((path) => ({
          path,
          kind: "file" as const,
          contentRoot: "",
          mtimeMs: 0,
          origin: "",
          size: 0,
          versions: 1,
        })),
      nextCursor: "",
    })),
  };
  const openPath = vi.fn(async (_path: string) => "");
  const localRecordingsRoot = join(directory, "Local Recordings");
  const store = new DriveRecordingStore(drive, openPath, localRecordingsRoot);
  return {
    directory,
    drive,
    imported,
    listed,
    localRecordingsRoot,
    localRoot,
    openPath,
    state,
    store,
  };
}

describe("recordings in Drive", () => {
  it("imports a file above 10 MB directly from Main into the captured default space", async () => {
    const { directory, drive, imported, store } = await fixture();
    const sourcePath = join(directory, "comma-recording-example.m4a");
    const bytes = Buffer.alloc(10_000_001, 4);
    await writeFile(sourcePath, bytes);
    const target = await store.target();
    const result = await store.save(
      sourcePath,
      target,
      new Date(2026, 8, 9, 23, 59).getTime()
    );
    expect(drive.importFile).toHaveBeenCalledWith({
      sourcePath,
      space: "comma-drive",
      path: "recording/2026-09-09/comma-recording-example.m4a",
    });
    expect(imported).toHaveLength(1);
    expect(imported[0]?.equals(bytes)).toBe(true);
    expect(result).toEqual({
      driveFile: {
        space: "comma-drive",
        path: "recording/2026-09-09/comma-recording-example.m4a",
      },
      file: {
        mediaType: "audio/mp4",
        name: "comma-recording-example.m4a",
        size: bytes.length,
      },
    });
  });

  it("keeps a meeting's name for the outputs left after its recording was removed", async () => {
    const { directory, listed, store } = await fixture();
    const sourcePath = join(directory, "scratch.m4a");
    await writeFile(sourcePath, "M4A");
    listed.push("recording/2026-10-09/Zoom 2026-10-09 14.30-15.15.summary.md");
    const startedAtMs = new Date(2026, 9, 9, 14, 30, 5).getTime();
    const result = await store.save(sourcePath, await store.target(), startedAtMs, {
      platform: "Zoom",
      startedAtMs,
      endedAtMs: startedAtMs + 45 * 60_000,
    });
    expect(result.driveFile.path).toBe(
      "recording/2026-10-09/Zoom 2026-10-09 14.30-15.15 (2).m4a"
    );
  });

  it("saves a recording of every meeting app's call under a valid Drive name", async () => {
    const { directory, store } = await fixture();
    const sourcePath = join(directory, "scratch.m4a");
    await writeFile(sourcePath, "M4A");
    const startedAtMs = new Date(2026, 9, 9, 9, 5).getTime();
    // Comma's own browser names its Google Meet page by the platform.
    const platforms = new Set(MEETING_APPS.map((app) => app.name)).add("Google Meet");
    for (const platform of platforms)
      await expect(
        store.save(sourcePath, await store.target(), startedAtMs, {
          platform,
          startedAtMs,
          endedAtMs: startedAtMs + 60_000,
        })
      ).resolves.toMatchObject({
        file: { name: `${platform} 2026-10-09 09.05-09.06.m4a` },
      });
  });

  it("refuses to silently move a recording when its Drive source changes", async () => {
    const { directory, drive, state, store } = await fixture();
    const sourcePath = join(directory, "recording.wav");
    await writeFile(sourcePath, "finished WAV");
    const target = await store.target();
    state.localRoot = join(directory, "Different Drive");
    state.spaces[0]!.sourcePath = state.localRoot;
    await expect(
      store.save(sourcePath, target, new Date(2026, 8, 9, 23, 59).getTime())
    ).rejects.toThrow("changed");
    expect(drive.importFile).not.toHaveBeenCalled();
    expect(await readFile(sourcePath, "utf8")).toBe("finished WAV");
  });

  it.each([
    ["legacy WAV", "recording/example.wav"],
    ["dated M4A", "recording/2026-09-09/example.m4a"],
  ])("opens a %s recording with the system default app", async (_kind, drivePath) => {
    const { localRoot, openPath, store } = await fixture();
    const path = join(localRoot, drivePath);
    await mkdir(dirname(path), { recursive: true });
    await writeFile(path, "WAV");
    await expect(
      store.open({ space: "comma-drive", path: drivePath })
    ).resolves.toEqual({
      status: "opened",
    });
    expect(openPath).toHaveBeenCalledWith(await realpath(path));
  });

  it.each(["recording/example.m4a", "recording/2026-09-09/example.wav"])(
    "rejects an unsupported recording path shape: %s",
    async (drivePath) => {
      const { localRoot, openPath, store } = await fixture();
      const path = join(localRoot, drivePath);
      await mkdir(dirname(path), { recursive: true });
      await writeFile(path, "audio");
      await expect(
        store.open({ space: "comma-drive", path: drivePath })
      ).resolves.toMatchObject({ status: "unavailable" });
      expect(openPath).not.toHaveBeenCalled();
    }
  );

  it("reports a missing or not-yet-materialized file without claiming it opened", async () => {
    const { openPath, store } = await fixture();
    await expect(
      store.open({ space: "comma-drive", path: "recording/missing.wav" })
    ).resolves.toMatchObject({
      status: "unavailable",
      reason: expect.stringContaining("Try again"),
    });
    expect(openPath).not.toHaveBeenCalled();
  });

  it("rejects a traversal, another space, and a symlink outside the configured root", async () => {
    const { directory, localRoot, openPath, store } = await fixture();
    const outside = join(directory, "outside.wav");
    await writeFile(outside, "not a Drive recording");
    await symlink(outside, join(localRoot, "recording", "linked.wav"));
    const command = join(localRoot, "recording", "script.command");
    await writeFile(command, "not a recording");
    await symlink(command, join(localRoot, "recording", "disguised.wav"));
    for (const input of [
      { space: "comma-drive", path: "recording/../../outside.wav" },
      { space: "other-space", path: "recording/example.wav" },
      { space: "comma-drive", path: "recording/linked.wav" },
      { space: "comma-drive", path: "recording/disguised.wav" },
    ]) {
      await expect(store.open(input)).resolves.toMatchObject({ status: "unavailable" });
    }
    expect(openPath).not.toHaveBeenCalled();
  });

  it("surfaces a default-app failure so the saved card can stay actionable", async () => {
    const { localRoot, openPath, store } = await fixture();
    await writeFile(join(localRoot, "recording", "example.wav"), "WAV");
    openPath.mockResolvedValueOnce("No application is associated");
    await expect(
      store.open({ space: "comma-drive", path: "recording/example.wav" })
    ).resolves.toMatchObject({
      status: "unavailable",
      reason: expect.stringContaining("default app"),
    });
  });

  it("isolates Team Workspace recordings and outputs in local non-synced storage without touching personal Drive", async () => {
    const { directory, drive, localRecordingsRoot, openPath, store } = await fixture();
    drive.state.mockRejectedValue(new Error("Personal Drive is unavailable"));
    const sourcePath = join(directory, "scratch.m4a");
    await writeFile(sourcePath, "TEAM-M4A");
    const startedAtMs = new Date(2026, 9, 9, 14, 30, 5).getTime();

    const target = await store.target({ localStorageWorkspaceId: "ws-team-1" });
    expect(target).toEqual({
      space: "local:ws-team-1",
      localRoot: join(localRecordingsRoot, "workspaces", "ws-team-1"),
      localOnly: true,
    });
    expect(drive.state).not.toHaveBeenCalled();

    const saved = await store.save(sourcePath, target, startedAtMs, {
      platform: "Zoom",
      startedAtMs,
      endedAtMs: startedAtMs + 45 * 60_000,
    });
    expect(saved.driveFile).toEqual({
      space: "local:ws-team-1",
      path: "recording/2026-10-09/Zoom 2026-10-09 14.30-15.15.m4a",
    });
    expect(drive.importFile).not.toHaveBeenCalled();
    expect(drive.list).not.toHaveBeenCalled();
    expect(await readFile(join(target.localRoot, saved.driveFile.path), "utf8")).toBe(
      "TEAM-M4A"
    );

    // Second recording with the same timestamp gets numbered without clobbering.
    const second = await store.save(sourcePath, target, startedAtMs, {
      platform: "Zoom",
      startedAtMs,
      endedAtMs: startedAtMs + 45 * 60_000,
    });
    expect(second.driveFile.path).toBe(
      "recording/2026-10-09/Zoom 2026-10-09 14.30-15.15 (2).m4a"
    );

    // Meeting outputs write into the same non-synced workspace folder, never Synchronicity Drive.
    const summaryPath = "recording/2026-10-09/Zoom 2026-10-09 14.30-15.15.summary.md";
    await expect(
      store.writeOutput({
        space: "local:ws-team-1",
        path: summaryPath,
        content: Buffer.from("# Team Sync\n").toString("base64"),
      })
    ).resolves.toEqual({ status: "done" });
    expect(drive.write).not.toHaveBeenCalled();
    expect(await readFile(join(target.localRoot, summaryPath), "utf8")).toBe(
      "# Team Sync\n"
    );

    // Opening a local-only recording resolves inside the isolated workspace root without Synchronicity.
    await expect(store.open(saved.driveFile)).resolves.toEqual({ status: "opened" });
    expect(openPath).toHaveBeenCalledWith(
      await realpath(join(target.localRoot, saved.driveFile.path))
    );
    expect(drive.state).not.toHaveBeenCalled();

    // Rejects traversal, invalid workspace IDs, bad output paths, and symlink escapes.
    const outside = join(directory, "outside.m4a");
    await writeFile(outside, "outside");
    await symlink(
      outside,
      join(target.localRoot, "recording", "2026-10-09", "linked.m4a")
    );
    await expect(
      store.open({
        space: "local:ws-team-1",
        path: "recording/2026-10-09/linked.m4a",
      })
    ).resolves.toMatchObject({ status: "unavailable" });
    await expect(
      store.writeOutput({
        space: "local:../escape",
        path: summaryPath,
        content: "eA==",
      })
    ).rejects.toThrow(/unavailable|Invalid/i);
    await expect(
      store.writeOutput({
        space: "local:ws-team-1",
        path: "recording/2026-10-09/not-an-output.sh",
        content: "eA==",
      })
    ).rejects.toThrow(/Invalid/i);
  });

  it("waits for Drive startup via whenStarted before resolving the recording target", async () => {
    const driveRoot = join(tmpdir(), "Comma Drive");
    const gate = Promise.withResolvers<void>();
    let ready = false;
    let seenSignal: AbortSignal | undefined;
    const drive = {
      importFile: vi.fn(),
      list: vi.fn(),
      state: vi.fn(async () =>
        ready
          ? {
              defaultSpace: "comma-drive",
              spaces: [
                {
                  id: "comma-drive",
                  pinned: false,
                  sourcePath: driveRoot,
                },
              ],
              status: "ready" as const,
            }
          : {
              defaultSpace: "comma-drive",
              spaces: [],
              status: "starting" as const,
            }
      ),
      whenStarted: vi.fn(async (signal?: AbortSignal) => {
        seenSignal = signal;
        await gate.promise;
        ready = true;
      }),
      write: vi.fn(),
    };
    const store = new DriveRecordingStore(drive as never, vi.fn());
    const controller = new AbortController();
    const pending = store.target({ signal: controller.signal });
    gate.resolve();
    await expect(pending).resolves.toEqual({
      localRoot: driveRoot,
      space: "comma-drive",
    });
    expect(seenSignal).toBe(controller.signal);
    expect(drive.whenStarted).toHaveBeenCalledOnce();
    expect(drive.state).toHaveBeenCalledTimes(2);
  });
});
