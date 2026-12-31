import { execFileSync } from "node:child_process";
import { createHash } from "node:crypto";
import {
  chmod,
  lstat,
  mkdir,
  mkdtemp,
  open,
  readFile,
  realpath,
  readdir,
  rm,
  symlink,
  truncate,
  writeFile,
} from "node:fs/promises";
import { createServer } from "node:net";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { describe, expect, it, vi } from "vitest";
import publishedHost from "../../../../../../.github/agent-vmm-host.json";
import {
  buildCarrierArgs,
  carrierSocketPath,
  LOCAL_SANDBOX_CONFIG_NAME,
  LocalSandboxService,
  parseLaunchctlPid,
  safeRemoveNonSymlink,
  VMM_CUTOVER_MARKER,
} from "../modules/compute-node/index";

import { LocalStation } from "../station";

vi.mock("../../../../../../.github/agent-vmm-host.json", async (importOriginal) => {
  const { default: pin } = await importOriginal<{ default: typeof publishedHost }>();
  return {
    default: {
      ...pin,
      sha256: "08d2c179b046fd52fe2eee0a2d00498f7c43c42bd174cfb28a382aff22ae00da",
    },
  };
});

describe("LocalSandboxService", () => {
  it("parses exact PID from launchctl print output", () => {
    expect(parseLaunchctlPid("  pid = 48219\n")).toBe(48219);
    expect(parseLaunchctlPid("state = waiting\n")).toBeUndefined();
    expect(parseLaunchctlPid("pid = 0\n")).toBeUndefined();
  });

  it("runs Phase 0 (accounts-only intent inheritance) + Phase 1 (sudo-free cutover) + Phase 2-3 (managed carrier)", async () => {
    const root = await mkdtemp(join(tmpdir(), "comma-sandbox-test-"));
    try {
      const dataDir = join(root, "data");
      const homeDir = join(root, "home");
      await mkdir(join(dataDir, "compute-node-intent.json.accounts"), {
        recursive: true,
      });
      await mkdir(join(dataDir, "local-compute-disposals"), { recursive: true });
      await mkdir(join(dataDir, "ComputeSqliteLocks"), { recursive: true });
      await mkdir(join(homeDir, "Library", "LaunchAgents"), { recursive: true });
      await mkdir(join(homeDir, "Library", "Application Support", "Agent VMM Host"), {
        recursive: true,
      });
      await mkdir(join(homeDir, "Library", "Logs", "AgentVMM"), { recursive: true });

      await writeFile(
        join(dataDir, "compute-node-intent.json.accounts", "acct-1.json"),
        JSON.stringify({ desiredEnabled: true })
      );
      await writeFile(join(dataDir, ".prepare.sqlite"), "");
      await writeFile(join(dataDir, "comma.sqlite"), "");
      await writeFile(
        join(homeDir, "Library", "LaunchAgents", "com.afk-surf.agent-vmm-host.plist"),
        "<plist/>"
      );

      // Symlink safety: AgentVMM points to a target outside; must NOT be deleted or followed
      const victimDir = join(root, "victim");
      await mkdir(victimDir, { recursive: true });
      await writeFile(join(victimDir, "keep.txt"), "safe");
      await symlink(
        victimDir,
        join(homeDir, "Library", "Application Support", "AgentVMM")
      );

      // Pre-seed managed carrier binary + bundle in <dataDir>/vmm
      const vmmDir = join(dataDir, "vmm");
      await mkdir(join(vmmDir, "bundle"), { recursive: true });
      await chmod(vmmDir, 0o755);
      await writeFile(join(vmmDir, "agent-vmm-carrier"), "#!/bin/sh\n");

      const commands: string[] = [];
      const stopSpy = vi.fn(async () => undefined);
      const spawnSpy = vi.fn(async () => ({ stop: stopSpy }));
      const states: string[] = [];

      const service = new LocalSandboxService({
        dataDir,
        homeDir,
        platform: "darwin",
        arch: "arm64",
        uid: process.getuid?.() || 501,
        onStateChanged: (s) => states.push(s.status),
        runCommand: async (file, args) => {
          commands.push(`${file} ${args.join(" ")}`);
          if (args[0] === "print" && args[1]?.includes("agent-vmm-host")) {
            return { stdout: "pid = 4242\n", stderr: "" };
          }
          return { stdout: "", stderr: "" };
        },
        isPidAlive: () => false,
        sleep: async () => undefined,
        spawnCarrier: spawnSpy,
      });

      await service.start();
      expect(service.state().status).toBe("ready");
      expect(service.state().desiredEnabled).toBe(true);
      expect(states).toContain("migrating");
      expect(states).toContain("ready");

      // Phase 0 inherited desiredEnabled & cleaned legacy files
      const cfg = JSON.parse(
        await readFile(join(dataDir, LOCAL_SANDBOX_CONFIG_NAME), "utf8")
      );
      expect(cfg.enabled).toBe(true);
      await expect(lstat(join(dataDir, ".prepare.sqlite"))).rejects.toThrow();
      await expect(lstat(join(dataDir, "comma.sqlite"))).rejects.toThrow();
      await expect(lstat(join(dataDir, "ComputeSqliteLocks"))).rejects.toThrow();
      await expect(
        lstat(join(dataDir, "compute-node-intent.json.accounts"))
      ).rejects.toThrow();

      // Phase 1 cutover marker written, launchctl bootout invoked, symlink skipped
      const marker = await readFile(join(dataDir, VMM_CUTOVER_MARKER), "utf8");
      expect(marker.trim()).toBe("v1");
      expect(commands).toContain(
        `/bin/launchctl bootout gui/${process.getuid?.() || 501}/com.afk-surf.agent-vmm-host`
      );
      expect(commands).toContain(
        `/bin/launchctl bootout gui/${process.getuid?.() || 501}/com.afk-surf.agent-vmm-carrier`
      );
      expect(await readFile(join(victimDir, "keep.txt"), "utf8")).toBe("safe");

      // Phase 2-3 managed carrier spawned with expected args
      expect(spawnSpy).toHaveBeenCalledTimes(1);
      expect(spawnSpy).toHaveBeenCalledWith(
        join(vmmDir, "agent-vmm-carrier"),
        buildCarrierArgs(vmmDir),
        expect.any(Function)
      );

      expect(buildCarrierArgs(vmmDir).slice(-2)).toEqual([
        "--serial-log",
        join(vmmDir, "serial.log"),
      ]);
      expect((await lstat(join(vmmDir, "instance"))).mode & 0o777).toBe(0o700);
      expect((await lstat(vmmDir)).mode & 0o777).toBe(0o700);

      // Disabling stops carrier gracefully
      await service.configure({ desiredEnabled: false });
      expect(stopSpy).toHaveBeenCalledTimes(1);
      expect(service.state().status).toBe("disabled");
    } finally {
      await rm(root, { recursive: true, force: true });
    }
  });

  it.skipIf(process.platform === "win32")(
    "counts allocated blocks in the sandbox state disk",
    async () => {
      const root = await mkdtemp(join(tmpdir(), "comma-sandbox-sparse-"));
      try {
        const dataDir = join(root, "data");
        const vmmDir = join(dataDir, "vmm");
        const instanceDir = join(vmmDir, "instance");
        const diskPath = join(instanceDir, "state.disk");
        const logicalBytes = 64 * 1024 * 1024;
        await mkdir(join(vmmDir, "bundle"), { recursive: true });
        await mkdir(instanceDir);
        await writeFile(join(dataDir, VMM_CUTOVER_MARKER), "v1\n");
        await writeFile(join(vmmDir, "agent-vmm-carrier"), "#!/bin/sh\n");
        await writeFile(diskPath, "");
        await truncate(diskPath, logicalBytes);

        const service = new LocalSandboxService({
          dataDir,
          homeDir: join(root, "home"),
          platform: "darwin",
          arch: "arm64",
          prepareRuntime: async () => undefined,
          sleep: async () => undefined,
          spawnCarrier: async () => ({ stop: async () => undefined }),
        });
        const emptyDisk = await lstat(diskPath);
        expect(emptyDisk.size).toBe(logicalBytes);
        const before = await service.configure({ desiredEnabled: true });
        expect(before.status).toBe("ready");
        const usedBefore = before.usedBytes ?? 0;
        expect(usedBefore).toBeLessThan(1024 * 1024);

        const data = Buffer.alloc(64 * 1024, 0x5a);
        const disk = await open(diskPath, "r+");
        await disk.write(data, 0, data.length, 0).finally(() => disk.close());

        const writtenDisk = await lstat(diskPath);
        const allocated = (writtenDisk.blocks - emptyDisk.blocks) * 512;
        expect(allocated).toBeGreaterThanOrEqual(data.length);
        expect((await service.refresh()).usedBytes).toBe(usedBefore + allocated);
      } finally {
        await rm(root, { recursive: true, force: true });
      }
    }
  );

  it("ignores retired root compute-node-intent.json and does not write local-sandbox.json when disabled", async () => {
    const root = await mkdtemp(join(tmpdir(), "comma-sandbox-root-intent-"));
    try {
      const dataDir = join(root, "data");
      const homeDir = join(root, "home");
      await mkdir(dataDir, { recursive: true });
      await writeFile(
        join(dataDir, "compute-node-intent.json"),
        JSON.stringify({ desiredEnabled: true })
      );

      const service = new LocalSandboxService({
        dataDir,
        homeDir,
        platform: "darwin",
        arch: "arm64",
        uid: process.getuid?.() ?? 501,
        runCommand: async () => ({ stdout: "", stderr: "" }),
        isPidAlive: () => false,
        sleep: async () => undefined,
      });

      await service.start();
      expect(service.state().status).toBe("disabled");
      expect(service.state().desiredEnabled).toBe(false);
      await expect(lstat(join(dataDir, "compute-node-intent.json"))).rejects.toThrow();
      await expect(lstat(join(dataDir, LOCAL_SANDBOX_CONFIG_NAME))).rejects.toThrow();
    } finally {
      await rm(root, { recursive: true, force: true });
    }
  });

  it("stops an orphan carrier if disposed during spawn and transitions to error on unexpected exit", async () => {
    const root = await mkdtemp(join(tmpdir(), "comma-sandbox-race-"));
    try {
      const dataDir = join(root, "data");
      const vmmDir = join(dataDir, "vmm");
      await mkdir(join(vmmDir, "bundle"), { recursive: true });
      await writeFile(join(vmmDir, "agent-vmm-carrier"), "#!/bin/sh\n");
      await writeFile(join(dataDir, VMM_CUTOVER_MARKER), "v1\n");

      // 1) Unexpected exit preserves storage and allocation while resetting live process data.
      const db = join(vmmDir, "pool", "vmm.sqlite");
      await mkdir(join(vmmDir, "pool"));
      await writeFile(db, "");
      const runCommand = vi.fn(async () => ({ stdout: "2|3\n", stderr: "" }));
      let triggerExit: ((exit: { code: number; signal: null }) => void) | undefined;
      const service1 = new LocalSandboxService({
        dataDir,
        homeDir: join(root, "home"),
        platform: "darwin",
        arch: "arm64",
        uid: process.getuid?.() ?? 501,
        runCommand,
        sleep: async () => undefined,
        spawnCarrier: async (_bin, _args, onExit) => {
          triggerExit = onExit;
          return { pid: 42, stop: async () => undefined };
        },
      });
      const observed = await service1.configure({ desiredEnabled: true });
      expect(observed).toMatchObject({
        status: "ready",
        carrierPid: 42,
        runningSandboxes: 2,
        imageCount: 3,
      });
      expect(runCommand).toHaveBeenCalledWith(
        "/usr/bin/sqlite3",
        expect.arrayContaining(["-readonly", db]),
        2000
      );
      const carrierLog = join(vmmDir, "carrier.log");
      await writeFile(carrierLog, "ready\n\u001bcarrier crashed\n\n");
      triggerExit?.({ code: 9, signal: null });
      const stopped = await service1.refresh();
      expect(stopped).toMatchObject({
        status: "error",
        errorCode: "stopped_unexpectedly",
        errorReason: "Local sandbox stopped unexpectedly (exit 9): carrier crashed",
        runtimeBytes: observed.runtimeBytes,
        stateBytes: observed.stateBytes,
        cacheBytes: observed.cacheBytes,
        cpus: observed.cpus,
        memoryBytes: observed.memoryBytes,
        imageCount: 3,
        runningSandboxes: 0,
      });
      expect(service1.state().carrierPid).toBeUndefined();
      expect(stopped).toMatchObject({
        status: "error",
        runtimeBytes: observed.runtimeBytes,
        stateBytes: observed.stateBytes,
        cpus: 4,
        memoryBytes: 4 * 1024 ** 3,
        imageCount: 3,
        runningSandboxes: 0,
      });
      expect(runCommand).toHaveBeenCalledTimes(3);
      await expect(lstat(join(vmmDir, "carrier.pid"))).rejects.toMatchObject({
        code: "ENOENT",
      });
      await service1.dispose();

      // 2) Dispose while spawn is in flight stops the handle immediately
      const orphanStop = vi.fn(async () => undefined);
      let resolveSpawn!: () => void;
      let markSpawnStarted!: () => void;
      const spawnStarted = new Promise<void>((resolve) => {
        markSpawnStarted = resolve;
      });
      const service2 = new LocalSandboxService({
        dataDir,
        homeDir: join(root, "home"),
        platform: "darwin",
        arch: "arm64",
        uid: process.getuid?.() ?? 501,
        sleep: async () => undefined,
        spawnCarrier: async () => {
          markSpawnStarted();
          await new Promise<void>((r) => {
            resolveSpawn = r;
          });
          return { stop: orphanStop };
        },
      });
      const enablePromise = service2.configure({ desiredEnabled: true });
      await spawnStarted;
      const disposePromise = service2.dispose();
      resolveSpawn();
      await Promise.all([enablePromise, disposePromise]);
      expect(orphanStop).toHaveBeenCalledTimes(1);
    } finally {
      await rm(root, { recursive: true, force: true });
    }
  });

  it("removes Unix domain sockets in safeRemoveNonSymlink", async () => {
    const root = await mkdtemp(join(tmpdir(), "comma-sandbox-sock-"));
    const sockPath = join(root, "carrier.sock");
    const server = createServer();
    try {
      await new Promise<void>((resolve) => server.listen(sockPath, resolve));
      expect((await lstat(sockPath)).isSocket()).toBe(true);
      await safeRemoveNonSymlink(sockPath);
      await expect(lstat(sockPath)).rejects.toThrow();
    } finally {
      server.close();
      await rm(root, { recursive: true, force: true });
    }
  });

  it("reports download progress and recovers via retry after failure", async () => {
    const root = await mkdtemp(join(tmpdir(), "comma-sandbox-retry-"));
    try {
      const dataDir = join(root, "data");
      await mkdir(dataDir, { recursive: true });
      await writeFile(join(dataDir, VMM_CUTOVER_MARKER), "v1\n");

      let attempt = 0;
      const percents: number[] = [];
      const service = new LocalSandboxService({
        dataDir,
        homeDir: join(root, "home"),
        platform: "darwin",
        arch: "arm64",
        uid: process.getuid?.() ?? 501,
        onStateChanged: (s) => {
          if (s.status === "preparing" && s.downloadPercent !== undefined) {
            percents.push(s.downloadPercent);
          }
        },
        prepareRuntime: async (dir, onProgress) => {
          attempt += 1;
          onProgress(25);
          onProgress(64);
          if (attempt === 1) {
            throw new Error("Checksum mismatch");
          }
          await mkdir(join(dir, "bundle"), { recursive: true });
          await writeFile(join(dir, "agent-vmm-carrier"), "#!/bin/sh\n");
          onProgress(100);
        },
        sleep: async () => undefined,
        spawnCarrier: async () => ({ stop: async () => undefined }),
      });

      await service.configure({ desiredEnabled: true });
      expect(service.state().status).toBe("error");
      expect(service.state()).toMatchObject({
        errorCode: "prepare_failed",
        errorReason: "Checksum mismatch",
      });
      expect(percents).toContain(64);

      await service.retry();
      expect(service.state().errorCode).toBeUndefined();
      expect(service.state().status).toBe("ready");
    } finally {
      await rm(root, { recursive: true, force: true });
    }
  });

  it("distinguishes network, archive verification and spawn errors", async () => {
    const dataDir = await mkdtemp(join(tmpdir(), "comma-sandbox-errors-"));
    const fetchRuntime = vi
      .spyOn(globalThis, "fetch")
      .mockRejectedValueOnce(new Error("Network offline"))
      .mockResolvedValueOnce(new Response("invalid archive"));
    try {
      await writeFile(join(dataDir, VMM_CUTOVER_MARKER), "v1\n");
      const service = new LocalSandboxService({
        dataDir,
        eligible: true,
        bundledVmmDir: join(dataDir, "missing"),
        runtimeBundleUrl: "https://example.com/runtime.tar.gz",
        runtimeBundleSha256: "0".repeat(64),
        sleep: async () => undefined,
        spawnCarrier: async () => {
          throw new Error("Cannot spawn /private/carrier");
        },
      });
      expect(await service.configure({ desiredEnabled: true })).toMatchObject({
        status: "error",
        errorCode: "download_failed",
        errorReason: "Network offline",
      });
      expect(await service.retry()).toMatchObject({
        status: "error",
        errorCode: "prepare_failed",
        errorReason: expect.stringContaining("SHA-256"),
      });
      await mkdir(join(dataDir, "vmm", "bundle"));
      await writeFile(join(dataDir, "vmm", "agent-vmm-carrier"), "");
      const digest = createHash("sha256")
        .update("https://example.com/runtime.tar.gz\n" + "0".repeat(64))
        .digest("hex");
      await writeFile(
        join(dataDir, "vmm", "runtime-release.json"),
        JSON.stringify({ release_id: "custom:" + digest })
      );
      expect(await service.retry()).toMatchObject({
        status: "error",
        errorCode: "start_failed",
        errorReason: "Cannot spawn /private/carrier",
      });
    } finally {
      fetchRuntime.mockRestore();
      await rm(dataDir, { recursive: true, force: true });
    }
  });

  it("refreshes a stale pinned release from the published zip URL", async () => {
    const dataDir = await mkdtemp(join(tmpdir(), "comma-runtime-zip-"));
    const vmmDir = join(dataDir, "vmm");
    const instance = join(vmmDir, "instance");
    const pool = join(vmmDir, "pool");
    const bundle = join(vmmDir, "bundle");
    const carrier = join(vmmDir, "agent-vmm-carrier");
    const marker = join(vmmDir, "runtime-release.json");
    try {
      await mkdir(instance, { recursive: true });
      await chmod(instance, 0o755);
      await mkdir(pool);
      await mkdir(bundle);
      await writeFile(join(pool, "keep"), "pool");
      await writeFile(join(instance, "keep"), "instance");
      await writeFile(join(bundle, "obsolete"), "old guest");
      await writeFile(carrier, "old carrier");
      await writeFile(marker, '{"release_id":"old"}');
      vi.stubEnv("NODE_ENV", "production");
      vi.stubEnv("COMMA_VMM_RUNTIME_URL", "");
      vi.stubEnv("COMMA_R2_PUBLIC_BASE_URL", "https://releases.example.com/");
      const download = vi
        .spyOn(globalThis, "fetch")
        .mockResolvedValueOnce(new Response("zip fixture"));
      const service = new LocalSandboxService({
        dataDir,
        homeDir: join(dataDir, "home"),
        eligible: true,
        platform: "darwin",
        runCommand: async (command, args) => {
          if (command === "/usr/bin/ditto") {
            expect(args[0]).toBe("-xk");
            const target = args[2];
            if (!target) throw new Error("Missing ZIP extraction target");
            const app = join(target, "Agent VMM Host.app", "Contents");
            const guest = join(app, "Resources", "Guest");
            await mkdir(guest, { recursive: true });
            await mkdir(join(app, "Helpers"));
            const stagedCarrier = join(app, "Helpers", "agent-vmm-carrier");
            await writeFile(stagedCarrier, "new carrier");
            await chmod(stagedCarrier, 0o755);
            await writeFile(join(guest, "config.json"), "{}");
          }
          return { stdout: "", stderr: "" };
        },
        sleep: async () => undefined,
        spawnCarrier: async () => ({ stop: async () => undefined }),
      });
      await service.configure({ desiredEnabled: true });
      expect(service.state().status).toBe("ready");
      expect(download).toHaveBeenCalledTimes(1);
      expect(download).toHaveBeenCalledWith(
        "https://releases.example.com/" + publishedHost.path
      );
      expect(await readFile(carrier, "utf8")).toBe("new carrier");
      expect((await lstat(carrier)).mode & 0o111).toBe(0o111);
      expect(await readFile(join(bundle, "config.json"), "utf8")).toBe("{}");
      expect(await readdir(bundle)).toEqual(["config.json"]);
      expect(await readFile(join(pool, "keep"), "utf8")).toBe("pool");
      expect(await readFile(join(instance, "keep"), "utf8")).toBe("instance");
      expect((await lstat(instance)).mode & 0o777).toBe(0o700);
      expect(JSON.parse(await readFile(marker, "utf8"))).toEqual({
        release_id: publishedHost.release_id,
      });
      expect(
        (await readdir(vmmDir)).some((name) => name.startsWith(".runtime-stage-"))
      ).toBe(false);
      await service.configure({ desiredEnabled: false });
      await service.configure({ desiredEnabled: true });
      expect(service.state().status).toBe("ready");
      expect(download).toHaveBeenCalledTimes(1);
      await service.configure({ desiredEnabled: false });
    } finally {
      vi.restoreAllMocks();
      vi.unstubAllEnvs();
      await rm(dataDir, { recursive: true, force: true });
    }
  });

  it("refreshes installed runtimes when the custom URL changes", async () => {
    const root = await mkdtemp(join(tmpdir(), "comma-custom-runtime-"));
    const dataDir = join(root, "data");
    const vmmDir = join(dataDir, "vmm");
    const bundledDir = join(root, "bundled");
    const marker = join(vmmDir, "runtime-release.json");
    const firstUrl = "https://example.com/first.zip";
    const secondUrl = "https://example.com/second.zip";
    const fetchRuntime = vi
      .spyOn(globalThis, "fetch")
      .mockResolvedValueOnce(new Response("first"))
      .mockResolvedValueOnce(new Response("second"));
    try {
      await mkdir(join(vmmDir, "bundle"), { recursive: true });
      await writeFile(join(vmmDir, "agent-vmm-carrier"), "old installed carrier");
      await writeFile(marker, JSON.stringify({ release_id: publishedHost.release_id }));
      await mkdir(join(bundledDir, "bundle"), { recursive: true });
      await writeFile(join(bundledDir, "agent-vmm-carrier"), "bundled carrier");

      for (const [url, body] of [
        [firstUrl, "first"],
        [secondUrl, "second"],
        [secondUrl, "second"],
      ] as const) {
        const service = new LocalSandboxService({
          dataDir,
          homeDir: join(root, "home"),
          platform: "darwin",
          eligible: true,
          bundledVmmDir: bundledDir,
          runtimeBundleUrl: url,
          runCommand: async (command, [, archive, target]) => {
            if (command === "/usr/bin/ditto") {
              if (!archive || !target)
                throw new Error("Missing ZIP extraction arguments");
              await mkdir(join(target, "bundle"), { recursive: true });
              await writeFile(
                join(target, "agent-vmm-carrier"),
                await readFile(archive)
              );
            }
            return { stdout: "", stderr: "" };
          },
          sleep: async () => undefined,
          spawnCarrier: async () => ({ stop: async () => undefined }),
        });
        expect(await service.configure({ desiredEnabled: true })).toMatchObject({
          status: "ready",
        });
        expect(await readFile(join(vmmDir, "agent-vmm-carrier"), "utf8")).toBe(body);
        expect(await readFile(marker, "utf8")).toContain('"release_id":"custom:');
        await service.configure({ desiredEnabled: false });
      }
      expect(fetchRuntime.mock.calls).toEqual([[firstUrl], [secondUrl]]);
    } finally {
      fetchRuntime.mockRestore();
      await rm(root, { recursive: true, force: true });
    }
  });

  it("keeps Pion's pinned runtime in sync with the release manifest", async () => {
    const [manifest, pion] = await Promise.all([
      readFile(
        new URL("../../../../../../.github/agent-vmm-host.json", import.meta.url),
        "utf8"
      ),
      readFile(
        new URL(
          "../../../../../pion/packages/comma_desktop/src/compute_node.pion",
          import.meta.url
        ),
        "utf8"
      ),
    ]);
    const pin = JSON.parse(manifest) as typeof publishedHost;
    for (const field of ["release_id", "path", "sha256"] as const) {
      expect(
        pion.match(
          new RegExp("^let pinned_runtime_" + field + ' : String = "([^"]+)"$', "m")
        )?.[1]
      ).toBe(pin[field]);
    }
  });

  it("copies bundled VMM resources before remote download and rejects non-HTTPS runtime URLs", async () => {
    const root = await mkdtemp(join(tmpdir(), "comma-sandbox-bundle-"));
    try {
      const dataDir = join(root, "data");
      const bundledDir = join(root, "Resources", "vmm");
      await mkdir(join(bundledDir, "bundle"), { recursive: true });
      await writeFile(join(bundledDir, "agent-vmm-carrier"), "#!/bin/sh\n", "utf8");
      await writeFile(join(bundledDir, "bundle", "config.json"), "{}", "utf8");
      const spawned: string[] = [];
      const fromBundle = new LocalSandboxService({
        dataDir,
        homeDir: join(root, "home"),
        platform: "darwin",
        arch: "arm64",
        uid: process.getuid?.() ?? 501,
        runCommand: async () => ({ stdout: "", stderr: "" }),
        bundledVmmDir: bundledDir,
        sleep: async () => undefined,
        spawnCarrier: async (bin) => {
          spawned.push(bin);
          return { stop: async () => undefined };
        },
      });
      await fromBundle.configure({ desiredEnabled: true });
      expect(fromBundle.state().status).toBe("ready");
      expect(spawned).toEqual([join(dataDir, "vmm", "agent-vmm-carrier")]);

      const insecure = new LocalSandboxService({
        dataDir: join(root, "data-http"),
        homeDir: join(root, "home"),
        platform: "darwin",
        arch: "arm64",
        uid: process.getuid?.() ?? 501,
        runCommand: async () => ({ stdout: "", stderr: "" }),
        bundledVmmDir: join(root, "missing-bundled"),
        runtimeBundleUrl: "http://example.com/runtime.tar.gz",
      });
      await insecure.configure({ desiredEnabled: true });
      expect(insecure.state().status).toBe("error");
      expect(insecure.state().errorCode).toBe("download_failed");
      expect(insecure.state().errorReason).toMatch(/HTTPS/i);
    } finally {
      await rm(root, { recursive: true, force: true });
    }
  });
});

const physical = async (file: string) => (await lstat(file)).blocks * 512;

it.skipIf(process.platform !== "darwin")(
  "observes the managed carrier, allocated storage, and the real sandbox SQLite database",
  async () => {
    const root = await mkdtemp(join(tmpdir(), "comma-sandbox-observations-"));
    try {
      const dataDir = join(root, "data");
      const vmmDir = join(dataDir, "vmm");
      const binary = join(vmmDir, "agent-vmm-carrier");
      const bundle = join(vmmDir, "bundle", "guest");
      const instanceCache = join(vmmDir, "instance", "cache", "layer");
      const cache = join(vmmDir, "cache", "layer");
      const db = join(vmmDir, "pool", "vmm.sqlite");
      for (const dir of ["bundle", "instance/cache", "cache", "pool"]) {
        await mkdir(join(vmmDir, dir), { recursive: true });
      }
      await writeFile(join(dataDir, VMM_CUTOVER_MARKER), "v1\n");
      for (const file of [binary, bundle, instanceCache, cache]) {
        await writeFile(file, "fixture");
      }
      const sql = (statement: string) =>
        execFileSync("/usr/bin/sqlite3", [
          "-batch",
          "-init",
          "/dev/null",
          db,
          statement,
        ]);
      const revealPath = vi.fn();
      const openPath = vi.fn(async () => "");
      const service = new LocalSandboxService({
        dataDir,
        homeDir: join(root, "home"),
        platform: "darwin",
        arch: "arm64",
        prepareRuntime: async () => undefined,
        sleep: async () => undefined,
        spawnCarrier: async () => ({ pid: 42, stop: async () => undefined }),
        revealPath,
        openPath,
      });
      const missingDb = await service.configure({ desiredEnabled: true });
      expect(missingDb).toMatchObject({ runningSandboxes: 0, imageCount: 0 });
      await expect(lstat(db)).rejects.toMatchObject({ code: "ENOENT" });

      sql(
        "CREATE TABLE observations(phase TEXT); INSERT INTO observations VALUES ('running'), ('stopped'), ('running'); CREATE TABLE installed_images(id TEXT); INSERT INTO installed_images VALUES ('a'), ('b'), ('c');"
      );
      const dbBefore = await readFile(db);
      const instanceCacheBytes = await physical(instanceCache);
      const ready = await service.refresh();
      expect(ready).toMatchObject({
        status: "ready",
        carrierPid: 42,
        cpus: 4,
        memoryBytes: 4 * 1024 ** 3,
        runtimeBytes: (await physical(binary)) + (await physical(bundle)),
        stateBytes: await physical(db),
        cacheBytes: (await physical(cache)) + instanceCacheBytes,
        runningSandboxes: 2,
        imageCount: 3,
      });
      expect(
        (ready.runtimeBytes ?? 0) + (ready.stateBytes ?? 0) + (ready.cacheBytes ?? 0)
      ).toBeLessThanOrEqual(ready.usedBytes ?? 0);
      expect(await readFile(db)).toEqual(dbBefore);
      expect(await service.clearCache()).toMatchObject({
        cacheBytes: 0,
        stateBytes: ready.stateBytes,
        runningSandboxes: 2,
        imageCount: 3,
      });

      await service.openLogs();
      expect(openPath).toHaveBeenCalledWith(vmmDir);
      const logPath = join(vmmDir, "serial.log");
      await writeFile(logPath, "fixture");
      await service.openLogs();
      expect(revealPath).toHaveBeenCalledWith(logPath);
      expect(openPath).toHaveBeenCalledOnce();
      sql("DROP TABLE installed_images;");
      expect(await service.refresh()).toMatchObject({
        runningSandboxes: 0,
        imageCount: 0,
      });
    } finally {
      await rm(root, { recursive: true, force: true });
    }
  }
);

it("falls back to a private short socket based on UTF-8 bytes", async () => {
  const root = await mkdtemp(join(tmpdir(), "comma-socket-"));
  const dataDir = join(root, "路径".repeat(20));
  const vmmDir = join(dataDir, "vmm");
  const path = carrierSocketPath(vmmDir);
  const socketDir = dirname(path);
  const uid = process.getuid?.() ?? 0;
  try {
    const prefix = "/".padEnd(87, "a");
    expect(carrierSocketPath(prefix, uid)).toBe(prefix + "/carrier.sock");
    const longDir =
      "/Users/test/Library/Application Support/Comma staging/路径路径路径路径路径路径路径路径/vmm";
    expect(carrierSocketPath(longDir, 501)).toBe(
      "/tmp/comma-vmm-501-a5d9bba0afd2/carrier.sock"
    );
    await mkdir(join(vmmDir, "bundle"), { recursive: true });
    await writeFile(join(vmmDir, "agent-vmm-carrier"), "");
    await writeFile(join(dataDir, VMM_CUTOVER_MARKER), "v1\n");
    const spawnCarrier = vi.fn(async () => ({ stop: async () => undefined }));
    const service = new LocalSandboxService({
      dataDir,
      eligible: true,
      sleep: async () => undefined,
      spawnCarrier,
    });
    expect((await service.configure({ desiredEnabled: true })).status).toBe("ready");
    expect(spawnCarrier).toHaveBeenCalledWith(
      join(vmmDir, "agent-vmm-carrier"),
      expect.arrayContaining(["--socket", path]),
      expect.any(Function)
    );
    const stat = await lstat(socketDir);
    expect(stat.isDirectory()).toBe(true);
    expect(stat.uid).toBe(uid);
    expect(stat.mode & 0o777).toBe(0o700);
    await service.dispose();
  } finally {
    await rm(socketDir, { recursive: true, force: true });
    await rm(root, { recursive: true, force: true });
  }
});

it.skipIf(process.platform !== "darwin" || process.arch !== "arm64")(
  "passes the same short socket to the local station and carrier",
  async () => {
    const dir = await mkdtemp(join(tmpdir(), "comma-station-socket-"));
    const data = join(dir, "station");
    const vmmDir = join(dir, "staging".repeat(15), "vmm");
    const bin = join(dir, "mesh", "target", "release", "comma-station");
    let onExit!: () => void;
    const exited = new Promise<void>((resolve) => {
      onExit = resolve;
    });
    const station = new LocalStation({ dir, data, vmmDir, log: { warn: onExit } });
    try {
      await mkdir(dirname(bin), { recursive: true });
      await writeFile(
        bin,
        '#!/bin/sh\nprintf "%s" "$COMMA_VMM_DOM0_SOCKET"\nexit 3\n',
        { mode: 0o700 }
      );
      station.start();
      await exited;
      const args = buildCarrierArgs(vmmDir);
      expect(await readFile(join(data, "station.log"), "utf8")).toBe(
        args[args.indexOf("--socket") + 1]
      );
    } finally {
      await station.stop();
      await rm(dir, { recursive: true, force: true });
    }
  }
);

it.each([
  { scenario: "recorded carrier", discovery: false, matched: true, exits: true },
  { scenario: "reused recorded PID", discovery: false, matched: false, exits: true },
  {
    scenario: "carrier without a PID file",
    discovery: true,
    matched: true,
    exits: true,
  },
  {
    scenario: "carrier that will not exit",
    discovery: true,
    matched: true,
    exits: false,
  },
])(
  "clears the stale sandbox carrier ($scenario)",
  async ({ discovery, matched, exits }) => {
    // All process queries and signals are intercepted by the ports.
    const root = await mkdtemp(join(tmpdir(), "comma-pid-"));
    const dataDir = discovery ? join(root, "Application Support", "Comma") : root;
    const vmmDir = join(dataDir, "vmm");
    const pidPath = join(vmmDir, "carrier.pid");
    const socket = carrierSocketPath(vmmDir);
    const server = createServer();
    let live = true;
    let sawOldSocket = false;
    let ownsShortDir = false;
    try {
      await mkdir(join(vmmDir, "bundle"), { recursive: true });
      if (dirname(socket) !== vmmDir) {
        await mkdir(dirname(socket), { mode: 0o700 });
        ownsShortDir = true;
      }
      await writeFile(join(vmmDir, "agent-vmm-carrier"), "");
      await writeFile(join(dataDir, VMM_CUTOVER_MARKER), "v1\n");
      const instanceDir = join(vmmDir, "instance");
      await mkdir(instanceDir);
      const canonicalDir = await realpath(instanceDir);
      if (discovery) {
        await writeFile(join(instanceDir, "carrier.lock"), "");
      } else {
        await writeFile(pidPath, "555\n", { mode: 0o600 });
      }
      await new Promise<void>((resolve, reject) => {
        server.once("error", reject);
        server.listen(socket, resolve);
      });
      const runCommand = vi.fn(
        async (file: string, args: readonly string[], _timeout: number) => {
          if (file === "/bin/ps" && args[0] === "-ww") {
            const stdout = [
              `  555 /path/agent-vmm-carrier --instance ${canonicalDir} --socket ${socket}`,
              `  556 /path/agent-vmm-carrier --instance ${instanceDir}2`,
              `  557 /bin/sh --instance ${instanceDir}`,
              `  ${process.pid} /path/agent-vmm-carrier --instance ${instanceDir}`,
              `    0 /path/agent-vmm-carrier --instance ${instanceDir}`,
            ].join("\n");
            return { stdout, stderr: "" };
          }
          if (file === "/bin/ps") {
            const carrier = args[1] === "555" ? matched : args[1] !== "557";
            return {
              stdout: carrier ? "/path/agent-vmm-carrier\n" : "/bin/sh\n",
              stderr: "",
            };
          }
          if (file === "/bin/kill" && args[0] === "-KILL" && exits) live = false;
          return { stdout: "", stderr: "" };
        }
      );
      const service = new LocalSandboxService({
        dataDir,
        eligible: true,
        runCommand,
        isPidAlive: (pid) => pid !== 555 || live,
        sleep: async () => undefined,
        spawnCarrier: async () => {
          await expect(lstat(pidPath)).rejects.toMatchObject({ code: "ENOENT" });
          sawOldSocket = await lstat(socket).then(
            (stat) => stat.isSocket(),
            () => false
          );
          return { pid: 77, stop: async () => undefined };
        },
      });
      const state = await service.configure({ desiredEnabled: true });
      if (exits) {
        expect(state.status).toBe("ready");
      } else {
        expect(state).toMatchObject({
          status: "error",
          errorCode: "start_failed",
          errorReason: "Previous sandbox carrier did not exit",
        });
        expect(await lstat(socket)).toBeDefined();
      }
      if (discovery) {
        expect(runCommand).toHaveBeenCalledWith(
          "/bin/ps",
          ["-ww", "-u", String(process.getuid?.() ?? 0), "-o", "pid=,args="],
          1000
        );
        expect(runCommand).not.toHaveBeenCalledWith(
          "/bin/ps",
          ["-p", "556", "-o", "comm="],
          1000
        );
        if (exits) {
          expect(runCommand).toHaveBeenCalledWith(
            "/bin/ps",
            ["-p", "557", "-o", "comm="],
            1000
          );
        }
      }
      expect(runCommand).toHaveBeenCalledWith(
        "/bin/ps",
        ["-p", "555", "-o", "comm="],
        1000
      );
      expect(runCommand.mock.calls.filter(([file]) => file === "/bin/kill")).toEqual(
        matched
          ? [
              ["/bin/kill", ["-TERM", "555"], 1000],
              ["/bin/kill", ["-KILL", "555"], 1000],
            ]
          : []
      );
      if (exits) {
        expect(sawOldSocket).toBe(!matched);
        expect(await readFile(pidPath, "utf8")).toBe("77\n");
        expect((await lstat(pidPath)).mode & 0o777).toBe(0o600);
      }
      await service.dispose();
      await expect(lstat(pidPath)).rejects.toMatchObject({ code: "ENOENT" });
    } finally {
      await new Promise<void>((resolve) => server.close(() => resolve()));
      if (ownsShortDir) await rm(dirname(socket), { recursive: true, force: true });
      await rm(root, { recursive: true, force: true });
    }
  }
);

it("reports an early carrier exit with the log tail and never publishes ready", async () => {
  const dataDir = await mkdtemp(join(tmpdir(), "comma-early-exit-"));
  try {
    const vmmDir = join(dataDir, "vmm");
    const log = join(vmmDir, "carrier.log");
    const revealPath = vi.fn();
    const states: string[] = [];
    await mkdir(join(vmmDir, "bundle"), { recursive: true });
    await writeFile(join(vmmDir, "agent-vmm-carrier"), "");
    await writeFile(join(vmmDir, "serial.log"), "previous guest boot");
    await writeFile(join(dataDir, VMM_CUTOVER_MARKER), "v1\n");
    const service = new LocalSandboxService({
      dataDir,
      eligible: true,
      onStateChanged: (state) => states.push(state.status),
      revealPath,
      spawnCarrier: async (_bin, _args, onExit) => {
        await writeFile(
          log,
          "first message\n\u0007bad argument\n\nUsage: carrier\nFor more information, try '--help'.\n"
        );
        onExit?.({ code: 1, signal: null });
        return { pid: 77, stop: async () => undefined };
      },
    });
    expect(await service.configure({ desiredEnabled: true })).toMatchObject({
      status: "error",
      errorCode: "start_failed",
      errorReason: "Local sandbox stopped unexpectedly (exit 1): bad argument",
    });
    expect(states).not.toContain("ready");
    await expect(lstat(join(vmmDir, "carrier.pid"))).rejects.toMatchObject({
      code: "ENOENT",
    });
    await service.openLogs();
    expect(revealPath).toHaveBeenCalledWith(log);
    await service.dispose();
  } finally {
    await rm(dataDir, { recursive: true, force: true });
  }
});

it("shows the carrier signal when its log is empty", async () => {
  const dataDir = await mkdtemp(join(tmpdir(), "comma-empty-log-"));
  try {
    const vmmDir = join(dataDir, "vmm");
    await mkdir(join(vmmDir, "bundle"), { recursive: true });
    await writeFile(join(vmmDir, "agent-vmm-carrier"), "");
    await writeFile(join(vmmDir, "carrier.log"), "");
    await writeFile(join(dataDir, VMM_CUTOVER_MARKER), "v1\n");
    const service = new LocalSandboxService({
      dataDir,
      eligible: true,
      spawnCarrier: async (_bin, _args, onExit) => {
        onExit?.({ code: null, signal: "SIGKILL" });
        return { stop: async () => undefined };
      },
    });
    expect(await service.configure({ desiredEnabled: true })).toMatchObject({
      status: "error",
      errorCode: "start_failed",
      errorReason: "Local sandbox stopped unexpectedly (SIGKILL)",
    });
    await service.dispose();
  } finally {
    await rm(dataDir, { recursive: true, force: true });
  }
});
