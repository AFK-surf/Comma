import {
  lstat,
  mkdir,
  mkdtemp,
  readFile,
  rm,
  symlink,
  writeFile,
} from "node:fs/promises";
import { createServer } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { describe, expect, it, vi } from "vitest";
import {
  buildCarrierArgs,
  LOCAL_SANDBOX_CONFIG_NAME,
  LocalSandboxService,
  parseLaunchctlPid,
  safeRemoveNonSymlink,
  VMM_CUTOVER_MARKER,
} from "../modules/compute-node/index";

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
        uid: 501,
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
        "/bin/launchctl bootout gui/501/com.afk-surf.agent-vmm-host"
      );
      expect(commands).toContain(
        "/bin/launchctl bootout gui/501/com.afk-surf.agent-vmm-carrier"
      );
      expect(await readFile(join(victimDir, "keep.txt"), "utf8")).toBe("safe");

      // Phase 2-3 managed carrier spawned with expected args
      expect(spawnSpy).toHaveBeenCalledTimes(1);
      expect(spawnSpy).toHaveBeenCalledWith(
        join(vmmDir, "agent-vmm-carrier"),
        buildCarrierArgs(vmmDir),
        expect.any(Function)
      );

      // Disabling stops carrier gracefully
      await service.configure({ desiredEnabled: false });
      expect(stopSpy).toHaveBeenCalledTimes(1);
      expect(service.state().status).toBe("disabled");
    } finally {
      await rm(root, { recursive: true, force: true });
    }
  });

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
        uid: 501,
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

      // 1) Unexpected exit transitions ready -> error
      let triggerExit: (() => void) | undefined;
      const service1 = new LocalSandboxService({
        dataDir,
        homeDir: join(root, "home"),
        platform: "darwin",
        arch: "arm64",
        uid: 501,
        spawnCarrier: async (_bin, _args, onExit) => {
          triggerExit = onExit;
          return { stop: async () => undefined };
        },
      });
      await service1.configure({ desiredEnabled: true });
      expect(service1.state().status).toBe("ready");
      triggerExit?.();
      expect(service1.state().status).toBe("error");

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
        uid: 501,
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
        uid: 501,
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
            throw new Error("Download interrupted");
          }
          await mkdir(join(dir, "bundle"), { recursive: true });
          await writeFile(join(dir, "agent-vmm-carrier"), "#!/bin/sh\n");
          onProgress(100);
        },
        spawnCarrier: async () => ({ stop: async () => undefined }),
      });

      await service.configure({ desiredEnabled: true });
      expect(service.state().status).toBe("error");
      expect(service.state().errorReason).toBe("Download interrupted");
      expect(percents).toContain(64);

      await service.retry();
      expect(service.state().status).toBe("ready");
    } finally {
      await rm(root, { recursive: true, force: true });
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
        uid: 501,
        bundledVmmDir: bundledDir,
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
        uid: 501,
        bundledVmmDir: join(root, "missing-bundled"),
        runtimeBundleUrl: "http://example.com/runtime.tar.gz",
      });
      await insecure.configure({ desiredEnabled: true });
      expect(insecure.state().status).toBe("error");
      expect(insecure.state().errorReason).toMatch(/HTTPS/i);
    } finally {
      await rm(root, { recursive: true, force: true });
    }
  });
});
