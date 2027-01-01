import { existsSync } from "node:fs";
import { mkdir, mkdtemp, readFile, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import type { SynchronicityState } from "@comma/native-bridge";
import { resolveLocalDriveTarget } from "../modules/synchronicity/local-path";
import {
  SynchronicityNodeService,
  parseSynchAdoptTree,
  parseSynchPeerOrigins,
  parseSynchPins,
  parseSynchReplicaSync,
  parseSynchVersions,
} from "../modules/synchronicity";
import type {
  SynchControlClientLike,
  SynchControlCommand,
  SynchControlEntry,
  SynchControlSpace,
} from "../modules/synchronicity/control-client";

interface FakeControlOptions {
  delete?: (input: { path: string; space: string }) => void;
  list?: (
    input: Parameters<SynchControlClientLike["list"]>[0]
  ) =>
    | Promise<{ entries: SynchControlEntry[]; nextCursor: string }>
    | { entries: SynchControlEntry[]; nextCursor: string };
  put?: (
    input: Omit<Parameters<SynchControlClientLike["put"]>[0], "chunks">,
    bytes: Buffer
  ) => SynchControlEntry;
  read?: (input: Parameters<SynchControlClientLike["read"]>[0]) => Uint8Array[];
  resolve?: (
    input: Parameters<SynchControlClientLike["resolve"]>[0]
  ) => SynchControlEntry;
  run?: (command: SynchControlCommand) => Promise<string> | string;
  spaces?: () => SynchControlSpace[];
}

class FakeSynchControl implements SynchControlClientLike {
  readonly calls: Array<{ input: unknown; method: string }> = [];

  constructor(private readonly options: FakeControlOptions = {}) {}

  close() {}

  async delete(input: { path: string; space: string }) {
    this.calls.push({ input, method: "delete" });
    this.options.delete?.(input);
    return { stillPublished: false };
  }

  async list(input: Parameters<SynchControlClientLike["list"]>[0]) {
    this.calls.push({ input, method: "list" });
    return (await this.options.list?.(input)) ?? { entries: [], nextCursor: "" };
  }

  async listSpaces() {
    this.calls.push({ input: {}, method: "listSpaces" });
    return this.options.spaces?.() ?? [];
  }

  async put(input: Parameters<SynchControlClientLike["put"]>[0]) {
    this.calls.push({ input: { path: input.path, space: input.space }, method: "put" });
    const chunks: Buffer[] = [];
    for await (const chunk of input.chunks) chunks.push(Buffer.from(chunk));
    return (
      this.options.put?.(
        { path: input.path, space: input.space },
        Buffer.concat(chunks)
      ) ?? entry({ path: input.path, space: input.space })
    );
  }

  async *read(input: Parameters<SynchControlClientLike["read"]>[0]) {
    this.calls.push({ input, method: "read" });
    for (const chunk of this.options.read?.(input) ?? []) yield chunk;
  }

  async resolve(input: Parameters<SynchControlClientLike["resolve"]>[0]) {
    this.calls.push({ input, method: "resolve" });
    return (
      this.options.resolve?.(input) ?? entry({ path: input.path, space: input.space })
    );
  }

  async run(command: SynchControlCommand) {
    this.calls.push({ input: command, method: "run" });
    const stdout = (await this.options.run?.(command)) ?? defaultRun(command);
    return { chunks: [], lines: stdout.trimEnd().split("\n"), progress: [], stdout };
  }
}

function entry(overrides: Partial<SynchControlEntry> = {}): SynchControlEntry {
  return {
    contentRoot: "11".repeat(32),
    kind: "file",
    mtimeNs: 1_600_000_000_000_000_000n,
    origin: "key:one",
    path: "docs/a.md",
    size: 5,
    space: "comma-drive",
    versions: 1,
    ...overrides,
  };
}

function defaultRun(command: SynchControlCommand) {
  if ("id" in command) return idOutput;
  if ("sourceLs" in command) return "comma-drive fs /x\n";
  return "";
}

/** `synch <args>` answered from a table keyed by the leading words; `--data-dir` is stripped first. */
function fakeRunCommand(
  replies: Record<string, { code?: number; stdout?: string; stderr?: string }>
) {
  const calls: string[][] = [];
  const run = async (_binary: string, args: string[]) => {
    const dataDir = args.indexOf("--data-dir");
    const bare = dataDir === -1 ? args : args.slice(0, dataDir);
    calls.push(bare);
    const key = Object.keys(replies).find((candidate) =>
      bare.join(" ").startsWith(candidate)
    );
    const reply = key ? replies[key]! : {};
    return {
      code: reply.code ?? 0,
      stderr: reply.stderr ?? "",
      stdout: reply.stdout ?? "",
    };
  };
  return { calls, run };
}

function deferred<T>() {
  let resolve!: (value: T | PromiseLike<T>) => void;
  let reject!: (reason?: unknown) => void;
  const promise = new Promise<T>((resolvePromise, rejectPromise) => {
    resolve = resolvePromise;
    reject = rejectPromise;
  });
  return { promise, reject, resolve };
}

/** Settles at the service's next change notice. */
function nextChange(service: SynchronicityNodeService) {
  return new Promise<void>((resolve) => {
    const stop = service.subscribeChanges(() => {
      stop();
      resolve();
    });
  });
}

/** The service's state at its first change notice from now on where `ready` holds of it. */
function changedTo(
  service: SynchronicityNodeService,
  ready: (state: SynchronicityState) => boolean
) {
  return new Promise<SynchronicityState>((resolve) => {
    const stop = service.subscribeChanges(() => {
      void service.state().then((state) => {
        if (!ready(state)) return;
        stop();
        resolve(state);
      });
    });
  });
}

const idOutput = [
  "origin:    key:mk6tw5zohhabc",
  "named by:  this device key (no domain yet)",
  "",
].join("\n");

/** What `id` answers while the daemon waits for its zone to name it (synch v0.1.16). */
const pendingIdOutput = [
  "origin: none — this node has no name yet",
  "  mk6tw5zohhabc (active)",
  "waiting on: default.acme.example",
  "",
].join("\n");

describe("parseSynchVersions", () => {
  it("reads one version per indented inspector row, tombstones included", () => {
    const text = [
      "comma-drive/notes.md",
      "    6019afd609cb9521   file               20  seq 1      key:7fme4gjwoh, key:aaa",
      "    (deleted)          deleted             0  seq 4      key:qmpmjtrw6w",
      "not a version row",
    ].join("\n");
    expect(parseSynchVersions(text)).toEqual([
      {
        attestors: ["key:7fme4gjwoh", "key:aaa"],
        kind: "file",
        root: "6019afd609cb9521",
        seq: 1,
        size: 20,
      },
      { attestors: ["key:qmpmjtrw6w"], kind: "tombstone", root: "", seq: 4, size: 0 },
    ]);
  });
});

describe("SynchronicityNodeService", () => {
  let dataDir: string;
  let binaryPath: string;

  beforeEach(async () => {
    dataDir = await mkdtemp(join(tmpdir(), "comma-synch-test-"));
    binaryPath = join(dataDir, "synch");
    await writeFile(binaryPath, "#!/bin/sh\n");
  });

  afterEach(async () => {
    await rm(dataDir, { force: true, recursive: true });
  });

  it("reports itself unavailable without a binary and never spawns", async () => {
    const commands = fakeRunCommand({});
    const service = new SynchronicityNodeService({
      dataDir: join(dataDir, "node"),
      defaultSpace: { id: "comma-drive", root: join(dataDir, "Comma Drive") },
      runCommand: commands.run,
    });
    await service.start();
    const state = await service.state();
    expect(state.status).toBe("unavailable");
    expect(state.reason).toContain("not configured");
    expect(commands.calls).toEqual([]);
    await service.close();
  });

  it("initialises a fresh data directory, starts the daemon and publishes the default folder", async () => {
    const commands = fakeRunCommand({
      "daemon status": { code: 1 },
      id: { stdout: idOutput },
      "source ls": { stdout: "" },
    });
    const control = new FakeSynchControl({
      run: (command) => ("id" in command ? idOutput : ""),
      spaces: () => [
        {
          graceSecs: 0n,
          id: "comma-drive",
          sourceKind: "fs",
          sourcePath: join(dataDir, "Comma Drive"),
        },
      ],
    });
    const nodeDir = join(dataDir, "node");
    const root = join(dataDir, "Comma Drive");
    const service = new SynchronicityNodeService({
      binaryPath,
      control,
      dataDir: nodeDir,
      defaultSpace: { id: "comma-drive", root },
      runCommand: commands.run,
    });
    await service.start();

    expect(commands.calls).toEqual([
      ["init"],
      ["daemon", "status"],
      ["daemon", "start"],
    ]);
    expect(existsSync(nodeDir)).toBe(true);
    expect(existsSync(root)).toBe(true);

    const state = await service.state();
    expect(state).toMatchObject({
      dataDir: nodeDir,
      defaultSpace: "comma-drive",
      domain: "",
      localRoot: root,
      origin: "key:mk6tw5zohhabc",
      spaces: [{ id: "comma-drive", sourcePath: root }],
      status: "ready",
    });

    await service.close();
    expect(control.calls.at(-1)).toEqual({
      input: { daemonStop: {} },
      method: "run",
    });
  });

  it.each(["collision", "rename failure", "custom source"])(
    "preserves the published files and local root after %s",
    async (scenario) => {
      const legacy = join(dataDir, "Drive");
      const root =
        scenario === "rename failure"
          ? join(dataDir, "missing-parent", "Comma Drive")
          : join(dataDir, "Comma Drive");
      const published = scenario === "custom source" ? join(legacy, "custom") : legacy;
      await mkdir(published, { recursive: true });
      await writeFile(join(published, "notes.md"), "kept\n");
      if (scenario === "collision") {
        await mkdir(root);
        await writeFile(join(root, "private.txt"), "not shared");
      }
      await writeFile(join(dataDir, "synchronicity.db"), "");
      const control = new FakeSynchControl({
        run: (command) =>
          "sourceLs" in command
            ? `comma-drive   fs   ${published}\n`
            : defaultRun(command),
      });
      const opened: string[] = [];
      const service = new SynchronicityNodeService({
        binaryPath,
        control,
        dataDir,
        defaultSpace: { id: "comma-drive", legacyRoots: [legacy], root },
        openLocalRoot: async (path) => {
          opened.push(path);
          return "";
        },
        runCommand: fakeRunCommand({ "daemon status": { code: 0 } }).run,
      });
      try {
        await service.start();
        expect(await readFile(join(published, "notes.md"), "utf8")).toBe("kept\n");
        expect((await service.state()).localRoot).toBe(published);
        await service.openLocalRoot();
        expect(opened).toEqual([published]);
        const sourceCalls = control.calls
          .filter((call) => call.method === "run")
          .map((call) => call.input as Record<string, unknown>)
          .filter((input) => Object.keys(input)[0]?.startsWith("source"));
        expect(sourceCalls).toEqual([{ sourceLs: { space: "" } }]);
        if (scenario === "collision") {
          expect(await readFile(join(root, "private.txt"), "utf8")).toBe("not shared");
        }
      } finally {
        await service.close();
      }
    }
  );

  it("re-points a folder the node still publishes under its legacy name", async () => {
    const legacy = join(dataDir, "Drive");
    const root = join(dataDir, "Comma Drive");
    await mkdir(legacy);
    await writeFile(join(legacy, "notes.md"), "kept\n");
    const commands = fakeRunCommand({ "daemon status": { code: 0 } });
    await writeFile(join(dataDir, "synchronicity.db"), "");
    const control = new FakeSynchControl({
      run: (command) =>
        "sourceLs" in command ? `comma-drive   fs   ${legacy}\n` : defaultRun(command),
    });
    const service = new SynchronicityNodeService({
      binaryPath,
      control,
      dataDir,
      defaultSpace: { id: "comma-drive", legacyRoots: [legacy], root },
      runCommand: commands.run,
    });
    await service.start();

    expect(existsSync(legacy)).toBe(false);
    expect(await readFile(join(root, "notes.md"), "utf8")).toBe("kept\n");
    const sourceCalls = control.calls
      .filter((call) => call.method === "run")
      .map((call) => call.input as Record<string, unknown>)
      .filter((input) => Object.keys(input)[0]?.startsWith("source"));
    expect(sourceCalls).toEqual([
      { sourceLs: { space: "" } },
      { sourceRm: { space: "comma-drive" } },
      { sourceAdd: { api: false, path: root, space: "comma-drive" } },
      { sourceScan: { space: "comma-drive" } },
    ]);
    await service.close();
  });

  it("leaves an already published folder and a running daemon alone", async () => {
    const commands = fakeRunCommand({
      "daemon status": { code: 0 },
      id: {
        stdout: idOutput.replace(
          "this device key (no domain yet)",
          "default.acme.example (zone)"
        ),
      },
      "source ls": { stdout: "comma-drive   fs   /somewhere\n" },
    });
    await writeFile(join(dataDir, "synchronicity.db"), "");
    const control = new FakeSynchControl({
      run: (command) =>
        "id" in command
          ? idOutput.replace(
              "this device key (no domain yet)",
              "default.acme.example (zone)"
            )
          : defaultRun(command),
    });
    const service = new SynchronicityNodeService({
      binaryPath,
      control,
      dataDir,
      defaultSpace: { id: "comma-drive", root: join(dataDir, "Comma Drive") },
      runCommand: commands.run,
    });
    await service.start();
    expect(commands.calls).toEqual([["daemon", "status"]]);
    expect((await service.state()).domain).toBe("default.acme.example");
    await service.close();
  });

  it("falls back to the CLI when direct control cannot stop during close", async () => {
    const commands = fakeRunCommand({
      "daemon status": { code: 0 },
      "daemon stop": { code: 0 },
    });
    await writeFile(join(dataDir, "synchronicity.db"), "");
    const control = new FakeSynchControl({
      run: (command) => {
        if ("daemonStop" in command) throw new Error("control socket closed");
        return defaultRun(command);
      },
    });
    const service = new SynchronicityNodeService({
      binaryPath,
      control,
      dataDir,
      defaultSpace: { id: "comma-drive", root: join(dataDir, "Comma Drive") },
      runCommand: commands.run,
    });
    await service.start();

    await service.close();

    expect(commands.calls).toContainEqual(["daemon", "stop"]);
  });

  it("reports a daemon that will not start through state() instead of throwing", async () => {
    const commands = fakeRunCommand({
      "daemon status": { code: 1 },
      "daemon start": { code: 2, stderr: "address in use" },
    });
    const service = new SynchronicityNodeService({
      binaryPath,
      dataDir,
      defaultSpace: { id: "comma-drive", root: join(dataDir, "Comma Drive") },
      runCommand: commands.run,
    });
    await service.start();
    const state = await service.state();
    expect(state.status).toBe("error");
    expect(state.reason).toContain("address in use");
  });

  it("retries startup while the previous daemon releases its lifecycle lock", async () => {
    await writeFile(join(dataDir, "synchronicity.db"), "");
    const calls: string[][] = [];
    let starts = 0;
    const control = new FakeSynchControl();
    const service = new SynchronicityNodeService({
      binaryPath,
      control,
      dataDir,
      defaultSpace: { id: "comma-drive", root: join(dataDir, "Comma Drive") },
      runCommand: async (_binary, args) => {
        const marker = args.indexOf("--data-dir");
        const bare = marker === -1 ? args : args.slice(0, marker);
        calls.push(bare);
        if (bare.join(" ") === "daemon status") {
          return { code: 1, stderr: "not running", stdout: "" };
        }
        if (bare.join(" ") === "daemon start") {
          starts += 1;
          return starts === 1
            ? {
                code: 1,
                stderr: "another daemon or CAS migration owns this data directory",
                stdout: "",
              }
            : { code: 0, stderr: "", stdout: "daemon started" };
        }
        return { code: 0, stderr: "", stdout: "" };
      },
    });

    await service.start();

    expect((await service.state()).status).toBe("ready");
    expect(calls.filter((call) => call.join(" ") === "daemon start")).toHaveLength(2);
    await service.close();
  });

  it("fences close against initialization that finishes after teardown begins", async () => {
    const entered = deferred<void>();
    const initialization = deferred<{
      code: number;
      stderr: string;
      stdout: string;
    }>();
    const calls: string[][] = [];
    let commandSignal: AbortSignal | undefined;
    const service = new SynchronicityNodeService({
      binaryPath,
      control: new FakeSynchControl(),
      dataDir: join(dataDir, "node"),
      defaultSpace: { id: "comma-drive", root: join(dataDir, "Comma Drive") },
      runCommand: async (_binary, args, options?: { signal?: AbortSignal }) => {
        const marker = args.indexOf("--data-dir");
        const bare = marker === -1 ? args : args.slice(0, marker);
        calls.push(bare);
        if (bare[0] !== "init") {
          return { code: 0, stderr: "", stdout: "" };
        }
        commandSignal = options?.signal;
        commandSignal?.addEventListener(
          "abort",
          () => initialization.reject(commandSignal?.reason),
          { once: true }
        );
        entered.resolve();
        return initialization.promise;
      },
    });

    const starting = service.start();
    await entered.promise;
    const closing = service.close();
    await closing;
    initialization.resolve({ code: 0, stderr: "", stdout: "initialized" });
    await starting;

    expect(commandSignal?.aborted).toBe(true);
    expect(calls).not.toContainEqual(["daemon", "start"]);
    expect((await service.state()).status).toBe("unavailable");
  });

  it("closes cleanly before a queued background start receives its turn", async () => {
    const calls: string[][] = [];
    const service = new SynchronicityNodeService({
      binaryPath,
      control: new FakeSynchControl(),
      dataDir: join(dataDir, "node"),
      defaultSpace: { id: "comma-drive", root: join(dataDir, "Comma Drive") },
      runCommand: async (_binary, args) => {
        calls.push(args);
        return { code: 0, stderr: "", stdout: "" };
      },
    });

    const starting = service.start();
    const closing = service.close();

    await expect(Promise.all([starting, closing])).resolves.toBeDefined();
    expect(calls).toEqual([]);
    expect((await service.state()).status).toBe("unavailable");
  });

  it("cancels an in-flight daemon launch, stops finally, and stays closed", async () => {
    await writeFile(join(dataDir, "synchronicity.db"), "");
    const entered = deferred<void>();
    const launched = deferred<{
      code: number;
      stderr: string;
      stdout: string;
    }>();
    const calls: string[][] = [];
    let commandSignal: AbortSignal | undefined;
    const control = new FakeSynchControl();
    const service = new SynchronicityNodeService({
      binaryPath,
      control,
      dataDir,
      defaultSpace: { id: "comma-drive", root: join(dataDir, "Comma Drive") },
      runCommand: async (_binary, args, options?: { signal?: AbortSignal }) => {
        const marker = args.indexOf("--data-dir");
        const bare = marker === -1 ? args : args.slice(0, marker);
        calls.push(bare);
        if (bare.join(" ") === "daemon status") {
          return { code: 1, stderr: "not running", stdout: "" };
        }
        if (bare.join(" ") !== "daemon start") {
          return { code: 0, stderr: "", stdout: "" };
        }
        commandSignal = options?.signal;
        commandSignal?.addEventListener(
          "abort",
          () => launched.reject(commandSignal?.reason),
          { once: true }
        );
        entered.resolve();
        return launched.promise;
      },
    });

    const starting = service.start();
    await entered.promise;
    const closing = service.close();
    await closing;
    launched.resolve({ code: 0, stderr: "", stdout: "daemon started" });
    await starting;

    expect(commandSignal?.aborted).toBe(true);
    expect((await service.state()).status).toBe("unavailable");
    expect(
      control.calls.filter(
        (call) =>
          call.method === "run" && "daemonStop" in (call.input as SynchControlCommand)
      )
    ).toHaveLength(1);
    const launchesAfterClose = calls.filter(
      (call) => call.join(" ") === "daemon start"
    ).length;
    expect((await service.restart()).status).toBe("unavailable");
    expect((await service.setDomain({ domain: "default.acme.example" })).status).toBe(
      "unavailable"
    );
    expect(calls.filter((call) => call.join(" ") === "daemon start")).toHaveLength(
      launchesAfterClose
    );
  });

  it("waits for an in-flight domain mutation and fences its daemon restart", async () => {
    await writeFile(join(dataDir, "synchronicity.db"), "");
    const entered = deferred<void>();
    const domainSet = deferred<string>();
    const commands = fakeRunCommand({ "daemon status": { code: 0 } });
    const control = new FakeSynchControl({
      run: async (command) => {
        if ("domainSet" in command) {
          entered.resolve();
          return domainSet.promise;
        }
        return defaultRun(command);
      },
    });
    const service = new SynchronicityNodeService({
      binaryPath,
      control,
      dataDir,
      defaultSpace: { id: "comma-drive", root: join(dataDir, "Comma Drive") },
      runCommand: commands.run,
    });
    await service.start();

    const settingDomain = service.setDomain({ domain: "default.acme.example" });
    await entered.promise;
    const closing = service.close();
    expect((await service.state()).status).toBe("unavailable");
    domainSet.resolve("");
    await expect(Promise.all([settingDomain, closing])).resolves.toBeDefined();

    expect(commands.calls).not.toContainEqual(["daemon", "start"]);
    expect((await service.state()).status).toBe("unavailable");
    expect(
      control.calls.filter(
        (call) =>
          call.method === "run" && "daemonStop" in (call.input as SynchControlCommand)
      )
    ).toHaveLength(1);
  });

  it("aborts the daemon launch command when its startup deadline expires", async () => {
    vi.useFakeTimers();
    try {
      await writeFile(join(dataDir, "synchronicity.db"), "");
      const entered = deferred<void>();
      let commandSignal: AbortSignal | undefined;
      const service = new SynchronicityNodeService({
        binaryPath,
        control: new FakeSynchControl(),
        dataDir,
        defaultSpace: { id: "comma-drive", root: join(dataDir, "Comma Drive") },
        runCommand: async (_binary, args, options?: { signal?: AbortSignal }) => {
          const marker = args.indexOf("--data-dir");
          const bare = marker === -1 ? args : args.slice(0, marker);
          if (bare.join(" ") === "daemon status") {
            return { code: 1, stderr: "not running", stdout: "" };
          }
          if (bare.join(" ") !== "daemon start") {
            return { code: 0, stderr: "", stdout: "" };
          }
          commandSignal = options?.signal;
          entered.resolve();
          return new Promise((_resolve, reject) => {
            commandSignal?.addEventListener(
              "abort",
              () => reject(commandSignal?.reason),
              { once: true }
            );
          });
        },
      });

      const starting = service.start();
      await entered.promise;
      // A start slower than synch's own bound is still starting, not failed.
      await vi.advanceTimersByTimeAsync(120_000);
      expect(commandSignal?.aborted).toBe(false);
      expect(await service.state()).toMatchObject({ status: "starting" });
      await vi.advanceTimersByTimeAsync(10_000);
      await starting;

      expect(commandSignal?.aborted).toBe(true);
      expect(await service.state()).toMatchObject({
        reason: "synch daemon start timed out",
        status: "error",
      });
      await service.close();
    } finally {
      vi.useRealTimers();
    }
  });

  describe("over direct control", () => {
    function readyService(
      controlOptions: FakeControlOptions = {},
      serviceOptions: Record<string, unknown> = {}
    ) {
      const commands = fakeRunCommand({ "daemon status": { code: 0 } });
      const control = new FakeSynchControl(controlOptions);
      const service = new SynchronicityNodeService({
        binaryPath,
        control,
        dataDir,
        defaultSpace: { id: "comma-drive", root: join(dataDir, "Comma Drive") },
        runCommand: commands.run,
        ...serviceOptions,
      });
      return { control, service };
    }

    it("lists entries in the bridge's shape, paging by cursor", async () => {
      const { control, service } = readyService({
        list: (input) =>
          input.startAfter
            ? { entries: [], nextCursor: "" }
            : {
                entries: [
                  entry({
                    contentRoot: "abc123",
                    path: "docs/a.md",
                    size: 12,
                    versions: 2,
                  }),
                ],
                nextCursor: "docs/a.md",
              },
      });
      const first = await service.list({ limit: 1, space: "comma-drive" });
      expect(first).toEqual({
        entries: [
          {
            contentRoot: "abc123",
            kind: "file",
            mtimeMs: 1_600_000_000_000,
            origin: "key:one",
            path: "docs/a.md",
            size: 12,
            versions: 2,
          },
        ],
        nextCursor: "docs/a.md",
      });
      const second = await service.list({
        cursor: first.nextCursor,
        limit: 1,
        space: "comma-drive",
      });
      expect(second).toEqual({ entries: [], nextCursor: "" });
      expect(
        control.calls.filter((call) => call.method === "list").map((call) => call.input)
      ).toEqual([
        {
          limit: 1,
          policy: undefined,
          prefix: "",
          space: "comma-drive",
          startAfter: undefined,
        },
        {
          limit: 1,
          policy: undefined,
          prefix: "",
          space: "comma-drive",
          startAfter: "docs/a.md",
        },
      ]);
      service.close();
    });

    it("reads only the requested bounded range and reports whether bytes remain", async () => {
      const { control, service } = readyService({
        read: () => [Buffer.from("abc")],
        resolve: (input) =>
          entry({ contentRoot: "root-one", path: input.path, size: 5 }),
      });
      const result = await service.read({
        length: 3,
        offset: 0,
        path: "docs/a.md",
        policy: "origin=key:one",
        space: "comma-drive",
      });
      expect(Buffer.from(result.content, "base64").toString("utf8")).toBe("abc");
      expect(result).toMatchObject({
        contentRoot: "root-one",
        eof: false,
        length: 3,
        offset: 0,
        size: 5,
      });
      expect(control.calls.map((call) => call.method)).toEqual([
        "resolve",
        "read",
        "resolve",
      ]);
      expect(control.calls[1]?.input).toEqual({
        len: 3,
        path: "docs/a.md",
        policy: "origin=key:one",
        space: "comma-drive",
        start: 0,
      });
      service.close();
    });

    it("streams one raw control Read into Downloads without renderer windows", async () => {
      const observed: Uint8Array[] = [];
      const { control, service } = readyService(
        {
          read: () => [Buffer.from("abc"), Buffer.from("de")],
          resolve: (input) =>
            entry({ contentRoot: "root-one", path: input.path, size: 5 }),
        },
        {
          saveDownload: async ({ chunks }: { chunks: AsyncIterable<Uint8Array> }) => {
            for await (const chunk of chunks) observed.push(chunk);
            return {
              downloadRef: `dnl1_${"A".repeat(43)}`,
              fileName: "a.md",
              status: "saved" as const,
            };
          },
        }
      );

      const saved = await service.saveDownload({
        fileName: "a.md",
        path: "docs/a.md",
        policy: "origin=key:one",
        space: "comma-drive",
      });

      expect(saved.status).toBe("saved");
      expect(Buffer.concat(observed).toString("utf8")).toBe("abcde");
      expect(control.calls.filter((call) => call.method === "read")).toHaveLength(1);
      service.close();
    });

    it("aborts a streamed save when the selected content root changes", async () => {
      let resolves = 0;
      const { service } = readyService(
        {
          read: () => [Buffer.from("abc"), Buffer.from("de")],
          resolve: (input) => {
            resolves += 1;
            return entry({
              contentRoot: resolves === 1 ? "root-one" : "root-two",
              path: input.path,
              size: 5,
            });
          },
        },
        {
          saveDownload: async ({ chunks }: { chunks: AsyncIterable<Uint8Array> }) => {
            for await (const chunk of chunks) void chunk;
            return { status: "unavailable" as const };
          },
        }
      );

      await expect(
        service.saveDownload({
          fileName: "a.md",
          path: "docs/a.md",
          policy: "origin=key:one",
          space: "comma-drive",
        })
      ).rejects.toThrow("changed content root");
      service.close();
    });

    it("opens only the configured local Drive root", async () => {
      const opened: string[] = [];
      const root = join(dataDir, "Comma Drive");
      const { service } = readyService(
        {},
        {
          openLocalRoot: async (path: string) => {
            opened.push(path);
            return "";
          },
        }
      );

      await expect(service.openLocalRoot()).resolves.toEqual({ status: "opened" });
      expect(opened).toEqual([root]);
      service.close();
    });

    it("streams a local import file to control Put without base64 payloads", async () => {
      const tempDir = await mkdtemp(join(tmpdir(), "comma-synch-import-"));
      const sourcePath = join(tempDir, "large.bin");
      await writeFile(
        sourcePath,
        Buffer.concat([Buffer.alloc(256 * 1024, 1), Buffer.from("tail")])
      );
      let observed: Buffer<ArrayBufferLike> = Buffer.alloc(0);
      const { service } = readyService({
        put: (input, bytes) => {
          observed = bytes;
          return entry({
            path: input.path,
            size: bytes.byteLength,
            space: input.space,
          });
        },
      });

      await expect(
        service.importFile({
          path: "clips/large.bin",
          sourcePath,
          space: "comma-drive",
        })
      ).resolves.toEqual({ status: "done" });
      expect(observed.byteLength).toBe(256 * 1024 + 4);
      expect(observed.subarray(-4).toString("utf8")).toBe("tail");
      service.close();
      await rm(tempDir, { force: true, recursive: true });
    });

    it("imports a staged file by its reference, and refuses one released or never a file", async () => {
      const tempDir = await mkdtemp(join(tmpdir(), "comma-synch-stage-"));
      const sourcePath = join(tempDir, "notes.txt");
      await writeFile(sourcePath, "staged");
      const put: string[] = [];
      const { service } = readyService({
        put: (input, bytes) => {
          put.push(`${input.space}/${input.path}:${bytes.toString("utf8")}`);
          return entry({
            path: input.path,
            size: bytes.byteLength,
            space: input.space,
          });
        },
      });

      const staged = await service.stageImport({ sourcePath });
      expect(staged).toEqual({
        status: "staged",
        ref: expect.any(String),
        name: "notes.txt",
        size: 6,
      });
      if (staged.status !== "staged") throw new Error("not staged");
      // The path stays in Main: the reference names it.
      expect(staged.ref).not.toContain(tempDir);
      await expect(
        service.importStaged({
          path: "docs/notes.txt",
          ref: staged.ref,
          space: "comma-drive",
        })
      ).resolves.toEqual({ status: "done" });
      expect(put).toEqual(["comma-drive/docs/notes.txt:staged"]);

      await service.releaseStaged({ refs: [staged.ref] });
      await expect(
        service.importStaged({
          path: "again.txt",
          ref: staged.ref,
          space: "comma-drive",
        })
      ).rejects.toThrow("no longer kept");
      await expect(service.stageImport({ sourcePath: tempDir })).resolves.toEqual({
        status: "unavailable",
      });
      await expect(service.stageImport({ sourcePath: "notes.txt" })).resolves.toEqual({
        status: "unavailable",
      });
      service.close();
      await rm(tempDir, { force: true, recursive: true });
    });

    it("surfaces local import source read failures through the Put promise", async () => {
      const { service } = readyService();

      await expect(
        service.importFile({
          path: "clips/missing.bin",
          sourcePath: join(dataDir, "missing.bin"),
          space: "comma-drive",
        })
      ).rejects.toThrow(/ENOENT|no such file/i);
      service.close();
    });

    it("does not open the local import source before Put accepts the stream", async () => {
      const control = new FakeSynchControl();
      vi.spyOn(control, "put").mockRejectedValueOnce(new Error("admission denied"));
      const { service } = readyService({}, { control });

      await expect(
        service.importFile({
          path: "clips/large.bin",
          sourcePath: join(dataDir, "missing-before-admission.bin"),
          space: "comma-drive",
        })
      ).rejects.toThrow("admission denied");
      service.close();
    });

    it("parses versions from typed Run frames and surfaces Put errors", async () => {
      const { service } = readyService({
        put: () => {
          throw new Error("space comma-drive is read-only here");
        },
        run: (command) =>
          "status" in command
            ? "docs/a.md\n    6019afd609cb9521   file   20  seq 1   key:one\n    7777777777777777   file   22  seq 2   key:two\n"
            : defaultRun(command),
      });
      const versions = await service.versions({
        path: "docs/a.md",
        space: "comma-drive",
      });
      expect(versions.versions.map((version) => version.attestors)).toEqual([
        ["key:one"],
        ["key:two"],
      ]);
      await expect(
        service.write({ content: "aGk=", path: "docs/a.md", space: "comma-drive" })
      ).rejects.toThrow("space comma-drive is read-only here");
      service.close();
    });
  });
});

describe("synch output parsers", () => {
  it("reads every trusted canonical origin from peer rows", () => {
    const text = [
      "qmpmjtrw6w  studio@default.example,key:qmpmjtrw6w  last-seen now  last-sync 2s  rtt 20µs",
      "7fme4gjwoh  (untrusted)  last-seen now  last-sync never  rtt 0µs",
      "mk6tw5zohh  laptop@default.example  last-seen 1s  last-sync 1s  rtt 30µs",
    ].join("\n");
    expect(parseSynchPeerOrigins(text)).toEqual([
      "studio@default.example",
      "key:qmpmjtrw6w",
      "laptop@default.example",
    ]);
  });

  it("keeps only the operator's own pins", () => {
    const text = [
      "175a857e7a448bc8e8a929cc95bcc1cbb438ce5a793f3370f6e49b11d888b697  16 B  replica:notes  notes/todo.md",
      "4e78b9f426a05bd3aa0c226d3ce62db44423faf54be69c17ea3e42d180b550bc  20 B  operator, source:comma-drive  comma-drive/from-node2.txt",
      "5e78b9f426a05bd3aa0c226d3ce62db44423faf54be69c17ea3e42d180b550bd  9 B  operator  notes/a  b.md",
      "6d1dbe14549278755b3329d463ad187bf42262182c97678e2b8b47c7195acc4c  22429 B  source:comma-drive  comma-drive/Screenshot 2026.png",
    ].join("\n");
    expect(parseSynchPins(text)).toEqual([
      "comma-drive/from-node2.txt",
      "notes/a  b.md",
    ]);
  });

  it("reads adopt tree counts from a dry run and from a write", () => {
    expect(
      parseSynchAdoptTree("would adopt 1 · current 5 · differing 2 · skipped 0\n")
    ).toEqual({
      adopt: 1,
      current: 5,
      differing: 2,
      skipped: 0,
    });
    expect(
      parseSynchAdoptTree(
        "adopted 3 · current 0 · differing 0 · skipped 1\npublished seq 21\n"
      )
    ).toEqual({
      adopt: 3,
      current: 0,
      differing: 0,
      skipped: 1,
    });
  });

  it("reads what a replica sync wrote to its checkout", () => {
    const text = [
      "notes  wanted 0 · reprieved 0 · scheduled 0 · released 0",
      "held 0 · failed 0 · fetched 0 B · reused 0 B",
      "checkout notes  written 2 · current 1 · removed 0 · blocked 1",
    ].join("\n");
    expect(parseSynchReplicaSync(text)).toEqual({
      blocked: 1,
      current: 1,
      removed: 0,
      written: 2,
    });
  });
});

const spaces = (): SynchControlSpace[] => [
  {
    graceSecs: 0n,
    id: "comma-drive",
    sourceKind: "filesystem",
    sourcePath: "/x",
  },
  {
    checkoutPath: "/y/notes",
    graceSecs: 0n,
    heldBytes: 16,
    id: "notes",
    retention: "current",
  },
];

describe("SynchronicityNodeService space management", () => {
  let dataDir: string;
  let binaryPath: string;

  beforeEach(async () => {
    dataDir = await mkdtemp(join(tmpdir(), "comma-synch-spaces-"));
    binaryPath = join(dataDir, "synch");
    await writeFile(binaryPath, "#!/bin/sh\n");
    await writeFile(join(dataDir, "synchronicity.db"), "");
  });

  afterEach(async () => {
    await rm(dataDir, { force: true, recursive: true });
  });

  function readyService(
    controlOptions: FakeControlOptions = {},
    replies: Record<string, { code?: number; stdout?: string; stderr?: string }> = {}
  ) {
    const table: Record<string, string> = {
      id: idOutput,
      pinLs: "",
      sourceLs: "comma-drive fs /x\n",
    };
    const bootstrapTable: Record<
      string,
      { code?: number; stderr?: string; stdout?: string }
    > = { "daemon status": { code: 0 }, ...replies };
    const commands = fakeRunCommand(bootstrapTable);
    const control = new FakeSynchControl({
      spaces,
      ...controlOptions,
      run: (command) => {
        if (controlOptions.run) return controlOptions.run(command);
        return table[Object.keys(command)[0] ?? ""] ?? "";
      },
    });
    const service = new SynchronicityNodeService({
      binaryPath,
      control,
      dataDir,
      defaultSpace: { id: "comma-drive", root: join(dataDir, "Comma Drive") },
      deviceName: "Studio",
      pickFolder: async () => join(dataDir, "Recordings"),
      runCommand: commands.run,
    });
    return { bootstrapTable, commands, control, service, table };
  }

  it("rejects a failed read of a running node instead of reporting it could not start", async () => {
    let failing = false;
    const { service } = readyService({
      spaces: () => {
        if (failing) throw new Error("control unreachable");
        return spaces();
      },
    });
    await service.start();
    expect((await service.state()).status).toBe("ready");
    failing = true;
    await expect(service.state()).rejects.toThrow("control unreachable");
    failing = false;
    expect((await service.state()).status).toBe("ready");
    await service.close();
  });

  it("pauses the default source, preserves its binding, and skips queued automatic adoption", async () => {
    let paused = false;
    const { service, control } = readyService({
      spaces: () => spaces().map((space) => ({ ...space, sourcePaused: paused })),
      run: (command) => {
        if ("sourceSetPaused" in command) paused = command.sourceSetPaused.paused;
        return defaultRun(command);
      },
    });
    await service.start();
    expect((await service.state()).spaces[0]?.autoAdopt).toBe(true);
    const pause = service.setSpaceSettings({
      space: "comma-drive",
      syncEnabled: false,
    });
    const automatic = service.adopt({
      space: "comma-drive",
      path: "incoming.txt",
      select: "newest",
      automatic: true,
    });
    expect((await pause).spaces[0]).toMatchObject({
      autoAdopt: false,
      sourcePaused: true,
      sourcePath: "/x",
    });
    expect(await automatic).toEqual({ status: "done", skipped: true });
    expect(
      control.calls.filter(
        (call) => call.method === "run" && "adoptPath" in (call.input as object)
      )
    ).toHaveLength(0);
    await service.close();
    const again = readyService({
      spaces: () => spaces().map((space) => ({ ...space, sourcePaused: paused })),
      run: (command) => {
        if ("sourceSetPaused" in command) paused = command.sourceSetPaused.paused;
        return defaultRun(command);
      },
    });
    await again.service.start();
    expect((await again.service.state()).spaces[0]?.autoAdopt).toBe(false);
    expect(
      (
        await again.service.setSpaceSettings({
          space: "comma-drive",
          syncEnabled: true,
        })
      ).spaces[0]
    ).toMatchObject({ autoAdopt: true, sourcePaused: false });
    const spaceReads = again.control.calls.filter(
      (call) => call.method === "listSpaces"
    ).length;
    await again.service.adopt({
      space: "comma-drive",
      path: "incoming.txt",
      select: "newest",
      automatic: true,
    });
    expect(
      again.control.calls.filter((call) => call.method === "listSpaces")
    ).toHaveLength(spaceReads);
    expect(
      again.control.calls.some(
        (call) => call.method === "run" && "adoptPath" in (call.input as object)
      )
    ).toBe(true);
    await again.service.close();
  });

  it("does not report a paused source when the daemon cannot pause", async () => {
    const { service } = readyService();
    await service.start();
    await expect(
      service.setSpaceSettings({ space: "comma-drive", syncEnabled: false })
    ).rejects.toThrow("cannot pause local sync");
    expect((await service.state()).spaces[0]).toMatchObject({
      autoAdopt: true,
      sourcePaused: false,
    });
    expect(existsSync(join(dataDir, "comma-drive-settings.json"))).toBe(false);
    await service.close();
  });

  it("reports device name, pins, replica roles and this install's settings for each space", async () => {
    const { service } = readyService({
      run: (command) =>
        "pinLs" in command
          ? "abc  20 B  operator  comma-drive/a.txt\nabd  1 B  source:comma-drive  comma-drive/b.txt\n"
          : defaultRun(command),
    });
    await service.start();
    await service.setSpaceSettings({ label: "Field notes", space: "notes" });
    const state = await service.state();
    expect(state.deviceName).toBe("Studio");
    expect(state.pins).toEqual(["comma-drive/a.txt"]);
    expect(state.spaces).toEqual([
      {
        autoAdopt: true,
        checkoutPath: "",
        heldSize: 0,
        id: "comma-drive",
        label: "",
        replica: false,
        sourcePaused: false,
        sourcePath: "/x",
        writable: true,
      },
      {
        autoAdopt: false,
        checkoutPath: "/y/notes",
        heldSize: 16,
        id: "notes",
        label: "Field notes",
        replica: true,
        sourcePaused: false,
        sourcePath: "",
        writable: false,
      },
    ]);
    const again = readyService();
    await again.service.start();
    expect((await again.service.state()).spaces[1]?.label).toBe("Field notes");
    await service.close();
    await again.service.close();
  });

  it("reports API sources as writable without inventing a filesystem path", async () => {
    const { service } = readyService({
      spaces: () => [
        {
          graceSecs: 0n,
          id: "automation",
          sourceKind: "api",
        },
      ],
    });
    await service.start();

    expect((await service.state()).spaces).toEqual([
      expect.objectContaining({
        id: "automation",
        sourcePath: "",
        writable: true,
      }),
    ]);
    await service.close();
  });

  it("publishes a picked folder, scans it, and stops publishing through Control Run", async () => {
    const { control, service } = readyService();
    await service.start();
    expect(await service.pickFolder()).toEqual({ path: join(dataDir, "Recordings") });
    await service.sourceAdd({ path: join(dataDir, "Recordings"), space: "recordings" });
    await service.sourceRemove({ space: "recordings" });
    const runCommands = control.calls
      .filter((call) => call.method === "run")
      .map((call) => call.input as SynchControlCommand);
    expect(runCommands.slice(-3)).toEqual([
      {
        sourceAdd: {
          api: false,
          path: join(dataDir, "Recordings"),
          space: "recordings",
        },
      },
      { sourceScan: { space: "recordings" } },
      { sourceRm: { space: "recordings" } },
    ]);
    expect(existsSync(join(dataDir, "Recordings"))).toBe(true);
    await service.close();
  });

  it("adds, changes and removes replicas through typed Control commands", async () => {
    const { control, service } = readyService();
    await service.start();
    await service.replicaSet({
      checkoutPath: join(dataDir, "Comma Spaces", "photos"),
      space: "photos",
    });
    await service.replicaSet({
      checkoutPath: join(dataDir, "Comma Spaces", "notes"),
      space: "notes",
    });
    await service.replicaSet({ checkoutPath: "", space: "notes" });
    const replicaCommands = control.calls
      .filter(
        (call) =>
          call.method === "run" &&
          Object.keys(call.input as SynchControlCommand)[0]?.startsWith("replica")
      )
      .map((call) => call.input);
    expect(replicaCommands).toEqual([
      {
        replicaAdd: {
          checkout: join(dataDir, "Comma Spaces", "photos"),
          retention: "current",
          space: "photos",
        },
      },
      {
        replicaSet: {
          checkout: join(dataDir, "Comma Spaces", "notes"),
          noBudget: false,
          noCheckout: false,
          space: "notes",
        },
      },
      { replicaRm: { pinHeld: false, space: "notes" } },
    ]);
    await service.close();
  });

  it("pins and adopts through Control Run and reads the counts back", async () => {
    const { control, service } = readyService({
      run: (command) => {
        const adopt = "adoptTree" in command ? command.adoptTree : undefined;
        if (adopt) {
          return adopt.dryRun
            ? "would adopt 2 · current 1 · differing 1 · skipped 0"
            : "adopted 2 · current 1 · differing 1 · skipped 0\npublished seq 4";
        }
        return defaultRun(command);
      },
    });
    await service.start();
    await service.pin({ action: "add", path: "a.txt", space: "comma-drive" });
    expect(
      await service.adoptTree({ dryRun: true, replace: false, space: "comma-drive" })
    ).toEqual({
      adopt: 2,
      current: 1,
      differing: 1,
      skipped: 0,
      status: "done",
    });
    expect(
      await service.adoptTree({ dryRun: false, replace: true, space: "comma-drive" })
    ).toMatchObject({ adopt: 2, status: "done" });
    const relevant = control.calls
      .filter(
        (call) =>
          call.method === "run" &&
          ["pinAdd", "adoptTree"].includes(
            Object.keys(call.input as SynchControlCommand)[0] ?? ""
          )
      )
      .map((call) => call.input);
    expect(relevant).toEqual([
      { pinAdd: { target: "comma-drive/a.txt" } },
      {
        adoptTree: { dryRun: true, reference: "comma-drive", replace: false },
      },
      {
        adoptTree: { dryRun: false, reference: "comma-drive", replace: true },
      },
    ]);
    await service.close();
  });

  it("restarts a node that failed to start", async () => {
    const { bootstrapTable, commands, service, table } = readyService(
      {
        run: (command) => {
          if ("daemonStop" in command) throw new Error("daemon is not running");
          return table[Object.keys(command)[0] ?? ""] ?? "";
        },
      },
      { "daemon start": { code: 2, stderr: "port busy" }, "daemon status": { code: 1 } }
    );
    await service.start();
    expect((await service.state()).status).toBe("error");
    bootstrapTable["daemon start"] = { code: 0, stderr: "" };
    const state = await service.restart();
    expect(state.status).toBe("ready");
    expect(
      commands.calls.filter((call) => call.join(" ") === "daemon stop").length
    ).toBe(1);
    await service.close();
  });

  it("refreshes the authoritative origin after a domain restart", async () => {
    const { commands, service, table } = readyService();
    await service.start();
    expect((await service.state()).origin).toBe("key:mk6tw5zohhabc");
    table.id = [
      "origin:    studio@default.acme.example",
      "named by:  default.acme.example (zone)",
      "",
    ].join("\n");

    const state = await service.setDomain({ domain: "default.acme.example" });

    expect(state.origin).toBe("studio@default.acme.example");
    expect(state.domain).toBe("default.acme.example");
    expect(
      commands.calls.filter((call) => call.join(" ") === "daemon start")
    ).toHaveLength(1);
    await service.close();
  });

  it("waits in starting for its zone to name a node, then publishes and reports ready", async () => {
    vi.useFakeTimers({ toFake: ["setTimeout", "clearTimeout"] });
    try {
      const { control, service, table } = readyService();
      table.id = pendingIdOutput;
      await service.start();

      const waiting = await service.state();
      expect(waiting).toMatchObject({ domain: "", origin: "", status: "starting" });
      expect(waiting.reason).toContain("default.acme.example");
      const commands = () =>
        control.calls
          .filter((call) => call.method === "run")
          .map((call) => Object.keys(call.input as object)[0]);
      expect(commands()).toEqual(["id", "domainRefresh"]);

      // Still unnamed at the next check: it keeps waiting rather than failing.
      const rechecked = nextChange(service);
      await vi.advanceTimersByTimeAsync(5_000);
      await rechecked;
      expect(commands()).toEqual(["id", "domainRefresh", "id", "domainRefresh"]);
      expect((await service.state()).status).toBe("starting");

      table.id = [
        "origin:    studio@default.acme.example",
        "named by:  default.acme.example (zone)",
        "",
      ].join("\n");
      const named = nextChange(service);
      await vi.advanceTimersByTimeAsync(5_000);
      await named;
      expect(await service.state()).toMatchObject({
        domain: "default.acme.example",
        origin: "studio@default.acme.example",
        status: "ready",
      });
      expect(commands()).toContain("sourceLs");
      await service.close();
    } finally {
      vi.useRealTimers();
    }
  });

  it("reports a node its zone never names as failed after the wait times out", async () => {
    vi.useFakeTimers({ toFake: ["setTimeout", "clearTimeout", "Date"] });
    try {
      const { service, table } = readyService();
      table.id = pendingIdOutput;
      await service.start();
      expect((await service.state()).status).toBe("starting");

      await vi.advanceTimersByTimeAsync(4 * 60_000);
      expect((await service.state()).status).toBe("starting");
      // Each check publishes a change; the one at five minutes gives up.
      const failed = changedTo(service, (state) => state.status === "error");
      await vi.advanceTimersByTimeAsync(60_000);
      await failed;
      expect((await service.state()).reason).toContain(
        "default.acme.example has not named this device after 5 minutes"
      );

      // Try again starts a fresh wait, and a record that has appeared since is taken.
      table.id = [
        "origin:    studio@default.acme.example",
        "named by:  default.acme.example (zone)",
        "",
      ].join("\n");
      expect((await service.restart()).status).toBe("ready");
      await service.close();
    } finally {
      vi.useRealTimers();
    }
  });

  it("waits for the zone after a domain restart instead of reporting a node it cannot use", async () => {
    vi.useFakeTimers({ toFake: ["setTimeout", "clearTimeout"] });
    try {
      const { service, table } = readyService();
      await service.start();
      expect((await service.state()).status).toBe("ready");
      table.id = pendingIdOutput;

      const restarted = await service.setDomain({ domain: "default.acme.example" });
      expect(restarted).toMatchObject({ origin: "", status: "starting" });

      table.id = [
        "origin:    studio@default.acme.example",
        "named by:  default.acme.example (zone)",
        "",
      ].join("\n");
      const named = nextChange(service);
      await vi.advanceTimersByTimeAsync(5_000);
      await named;
      expect((await service.state()).status).toBe("ready");
      await service.close();
    } finally {
      vi.useRealTimers();
    }
  });

  it("continues a domain restart when the daemon exits before CLI fallback", async () => {
    const { commands, service } = readyService(
      {
        run: (command) => {
          if ("daemonStop" in command) throw new Error("control connection closed");
          return defaultRun(command);
        },
      },
      {
        "daemon start": { code: 0 },
        "daemon stop": {
          code: 1,
          stderr: "synch: no daemon is running for the Comma data directory",
        },
      }
    );
    await service.start();

    await expect(
      service.setDomain({ domain: "default.acme.example" })
    ).resolves.toMatchObject({ status: "ready" });
    expect(commands.calls).toContainEqual(["daemon", "start"]);
    await service.close();
  });

  it("resolveLocalDriveTarget waits for an in-flight start() to reach ready", async () => {
    const entered = Promise.withResolvers<void>();
    const release = Promise.withResolvers<void>();
    const control = new FakeSynchControl({
      spaces,
      run: (command) => {
        if ("id" in command) return idOutput;
        if ("sourceLs" in command) return "comma-drive fs /x\n";
        return "";
      },
    });
    const service = new SynchronicityNodeService({
      binaryPath,
      control,
      dataDir,
      defaultSpace: { id: "comma-drive", root: join(dataDir, "Comma Drive") },
      deviceName: "Studio",
      runCommand: async (_command, args) => {
        if (args[0] === "daemon" && args[1] === "status") {
          return { code: 1, stderr: "stopped", stdout: "" };
        }
        if (args[0] === "daemon" && args[1] === "start") {
          entered.resolve();
          await release.promise;
          return { code: 0, stderr: "", stdout: "" };
        }
        return { code: 0, stderr: "", stdout: "" };
      },
    });

    const starting = service.start();
    await entered.promise;
    let resolved = false;
    const targetPromise = resolveLocalDriveTarget(service).then((result) => {
      resolved = true;
      return result;
    });
    await Promise.resolve();
    expect(resolved).toBe(false);

    release.resolve();
    await expect(targetPromise).resolves.toEqual({
      localRoot: "/x",
      space: "comma-drive",
    });
    await starting;
    await service.close();
  });

  it("resolveLocalDriveTarget fails promptly when start() settles into error or waitingOn", async () => {
    const { service: failing } = readyService(
      {},
      {
        "daemon status": { code: 1, stderr: "stopped" },
        "daemon start": { code: 1, stderr: "daemon failed" },
      }
    );
    const failingStart = failing.start();
    await expect(resolveLocalDriveTarget(failing)).rejects.toThrow(
      "Drive is unavailable. Open Drive and try again."
    );
    await failingStart;
    await failing.close();

    vi.useFakeTimers({ toFake: ["setTimeout", "clearTimeout"] });
    try {
      const { service: pending, table } = readyService();
      table.id = pendingIdOutput;
      const pendingStart = pending.start();
      await expect(resolveLocalDriveTarget(pending)).rejects.toThrow(
        "Drive is unavailable. Open Drive and try again."
      );
      await pendingStart;
      await pending.close();
    } finally {
      vi.useRealTimers();
    }
  });

  it("resolveLocalDriveTarget unblocks immediately when its signal aborts", async () => {
    const entered = Promise.withResolvers<void>();
    const release = Promise.withResolvers<void>();
    const service = new SynchronicityNodeService({
      binaryPath,
      control: new FakeSynchControl({ spaces }),
      dataDir,
      defaultSpace: { id: "comma-drive", root: join(dataDir, "Comma Drive") },
      deviceName: "Studio",
      runCommand: async (_command, args) => {
        if (args[0] === "daemon" && args[1] === "status") {
          return { code: 1, stderr: "stopped", stdout: "" };
        }
        if (args[0] === "daemon" && args[1] === "start") {
          entered.resolve();
          await release.promise;
          return { code: 0, stderr: "", stdout: "" };
        }
        return { code: 0, stderr: "", stdout: "" };
      },
    });

    const starting = service.start();
    await entered.promise;
    const controller = new AbortController();
    const targetPromise = resolveLocalDriveTarget(service, {
      signal: controller.signal,
    });
    controller.abort();
    await expect(targetPromise).rejects.toThrow(
      "Drive is unavailable. Open Drive and try again."
    );

    release.resolve();
    await starting;
    await service.close();
  });

  it("recovers from an initial start() failure on demand via whenStarted() without duplicate starts", async () => {
    let startCalls = 0;
    const entered = Promise.withResolvers<void>();
    const release = Promise.withResolvers<void>();
    const defaultRoot = join(dataDir, "Comma Drive");
    const service = new SynchronicityNodeService({
      binaryPath,
      control: new FakeSynchControl({
        spaces: () => [
          {
            graceSecs: 0n,
            id: "comma-drive",
            sourcePath: defaultRoot,
            sourcePaused: false,
            writable: true,
          },
        ],
      }),
      dataDir,
      defaultSpace: { id: "comma-drive", root: defaultRoot },
      deviceName: "Studio",
      runCommand: async (_bin, args) => {
        if (args[0] === "daemon" && args[1] === "status") {
          return { code: 1, stderr: "not running", stdout: "" };
        }
        if (args[0] === "daemon" && args[1] === "start") {
          startCalls += 1;
          if (startCalls === 1) {
            return { code: 1, stderr: "transient startup failure", stdout: "" };
          }
          entered.resolve();
          await release.promise;
          return { code: 0, stderr: "", stdout: "" };
        }
        return { code: 0, stderr: "", stdout: "" };
      },
    });

    await service.start();
    expect((await service.state()).status).toBe("error");

    const first = resolveLocalDriveTarget(service);
    const second = resolveLocalDriveTarget(service);
    await entered.promise;
    release.resolve();

    await expect(first).resolves.toEqual({
      localRoot: defaultRoot,
      space: "comma-drive",
    });
    await expect(second).resolves.toEqual({
      localRoot: defaultRoot,
      space: "comma-drive",
    });
    expect(startCalls).toBe(2);
    expect((await service.state()).status).toBe("ready");
    await service.close();
  });

  it("ensureStarted() shares in-flight recovery and never stops a live daemon on stale retries or transient metadata failures", async () => {
    let startCalls = 0;
    let cliStopCalls = 0;
    let grpcStopCalls = 0;
    let daemonLive = false;
    let failPinLs = 0;
    const entered = Promise.withResolvers<void>();
    const release = Promise.withResolvers<void>();
    const defaultRoot = join(dataDir, "Comma Drive");
    const control = new FakeSynchControl({
      run: (command) => {
        if ("daemonStop" in command) {
          grpcStopCalls += 1;
          return "";
        }
        if ("pinLs" in command && failPinLs > 0) {
          failPinLs -= 1;
          throw new Error("isolated pinLs failure");
        }
        if ("id" in command) {
          return "origin: key:mk6tw5zohhabc\n";
        }
        if ("sourceLs" in command) {
          return `comma-drive  ${defaultRoot}  active\n`;
        }
        return "";
      },
      spaces: () => [
        {
          graceSecs: 0n,
          id: "comma-drive",
          sourcePath: defaultRoot,
          sourcePaused: false,
          writable: true,
        },
      ],
    });
    const service = new SynchronicityNodeService({
      binaryPath,
      control,
      dataDir,
      defaultSpace: { id: "comma-drive", root: defaultRoot },
      deviceName: "Studio",
      runCommand: async (_bin, args) => {
        if (args[0] === "daemon" && args[1] === "status") {
          return daemonLive
            ? { code: 0, stderr: "", stdout: "running" }
            : { code: 1, stderr: "not running", stdout: "" };
        }
        if (args[0] === "daemon" && args[1] === "stop") {
          cliStopCalls += 1;
          daemonLive = false;
          return { code: 0, stderr: "", stdout: "" };
        }
        if (args[0] === "daemon" && args[1] === "start") {
          startCalls += 1;
          if (startCalls === 1) {
            return { code: 1, stderr: "transient startup failure", stdout: "" };
          }
          entered.resolve();
          await release.promise;
          daemonLive = true;
          return { code: 0, stderr: "", stdout: "" };
        }
        return { code: 0, stderr: "", stdout: "" };
      },
    });

    await service.start();
    expect((await service.state()).status).toBe("error");

    // 1. Concurrent ensureStarted() during on-demand whenStarted() shares the launch.
    const recordingTarget = resolveLocalDriveTarget(service);
    await entered.promise;
    const autoRecovery = service.ensureStarted();
    release.resolve();

    await expect(recordingTarget).resolves.toEqual({
      localRoot: defaultRoot,
      space: "comma-drive",
    });
    await expect(autoRecovery).resolves.toMatchObject({ status: "ready" });

    // 2. Late stale retry after daemon is already ready never stops or relaunches it.
    await expect(service.ensureStarted()).resolves.toMatchObject({ status: "ready" });

    // 3. Transient pinLs error while daemon is live never stops or relaunches it.
    failPinLs = 1;
    await expect(service.ensureStarted()).rejects.toThrow("isolated pinLs failure");
    await expect(service.ensureStarted()).resolves.toMatchObject({ status: "ready" });
    expect(startCalls).toBe(2);
    expect(grpcStopCalls).toBe(0);
    expect(cliStopCalls).toBe(0);

    // 4. Genuine external daemon exit is detected via daemon status and relaunched.
    daemonLive = false;
    await expect(service.ensureStarted()).resolves.toMatchObject({ status: "ready" });
    expect(startCalls).toBe(3);
    expect(grpcStopCalls).toBe(0);
    expect(cliStopCalls).toBe(0);

    await service.close();
  });

  it("ensureStarted() releases the lifecycle queue before reading state() so close() is not blocked by a slow pinLs", async () => {
    let grpcStopCalls = 0;
    const pinLsEntered = Promise.withResolvers<void>();
    const pinLsRelease = Promise.withResolvers<string>();
    const defaultRoot = join(dataDir, "Comma Drive");
    let holdPinLs = false;
    const control = new FakeSynchControl({
      run: (command) => {
        if ("daemonStop" in command) {
          grpcStopCalls += 1;
          return "";
        }
        if ("pinLs" in command && holdPinLs) {
          pinLsEntered.resolve();
          return pinLsRelease.promise;
        }
        if ("id" in command) return "origin: key:mk6tw5zohhabc\n";
        if ("sourceLs" in command) return `comma-drive  ${defaultRoot}  active\n`;
        return "";
      },
      spaces: () => [
        {
          graceSecs: 0n,
          id: "comma-drive",
          sourcePath: defaultRoot,
          sourcePaused: false,
          writable: true,
        },
      ],
    });
    const service = new SynchronicityNodeService({
      binaryPath,
      control,
      dataDir,
      defaultSpace: { id: "comma-drive", root: defaultRoot },
      deviceName: "Studio",
      runCommand: async () => ({ code: 0, stderr: "", stdout: "running" }),
    });

    await service.start();
    expect((await service.state()).status).toBe("ready");

    holdPinLs = true;
    const retried = service.ensureStarted();
    await pinLsEntered.promise;

    // close() must send daemonStop and finish without waiting on the pending pinLs read.
    await service.close();
    expect(grpcStopCalls).toBe(1);

    pinLsRelease.resolve("");
    await expect(retried).resolves.toMatchObject({ status: "ready" });
  });

  it("ensureStarted() bounds the ready daemon status probe and releases the queue without stopping the daemon on timeout", async () => {
    vi.useFakeTimers({ toFake: ["setTimeout", "clearTimeout"] });
    try {
      let startCalls = 0;
      let grpcStopCalls = 0;
      let cliStopCalls = 0;
      let holdStatus = false;
      const statusEntered = Promise.withResolvers<void>();
      const defaultRoot = join(dataDir, "Comma Drive");
      const control = new FakeSynchControl({
        run: (command) => {
          if ("daemonStop" in command) {
            grpcStopCalls += 1;
            return "";
          }
          if ("id" in command) return "origin: key:mk6tw5zohhabc\n";
          if ("sourceLs" in command) return `comma-drive  ${defaultRoot}  active\n`;
          return "";
        },
        spaces: () => [
          {
            graceSecs: 0n,
            id: "comma-drive",
            sourcePath: defaultRoot,
            sourcePaused: false,
            writable: true,
          },
        ],
      });
      const service = new SynchronicityNodeService({
        binaryPath,
        control,
        dataDir,
        defaultSpace: { id: "comma-drive", root: defaultRoot },
        deviceName: "Studio",
        runCommand: async (_bin, args, options) => {
          if (args[0] === "daemon" && args[1] === "status" && holdStatus) {
            statusEntered.resolve();
            return new Promise((_resolve, reject) => {
              options?.signal?.addEventListener(
                "abort",
                () => reject(options.signal?.reason ?? new Error("aborted")),
                { once: true }
              );
            });
          }
          if (args[0] === "daemon" && args[1] === "start") {
            startCalls += 1;
            return { code: 0, stderr: "", stdout: "" };
          }
          if (args[0] === "daemon" && args[1] === "stop") {
            cliStopCalls += 1;
            return { code: 0, stderr: "", stdout: "" };
          }
          return { code: 0, stderr: "", stdout: "running" };
        },
      });

      await service.start();
      expect((await service.state()).status).toBe("ready");

      holdStatus = true;
      const retried = service.ensureStarted();
      const caught = retried.then(
        () => null,
        (error: unknown) => error
      );
      await statusEntered.promise;
      await vi.advanceTimersByTimeAsync(5_000);

      const error = await caught;
      expect(error).toBeInstanceOf(Error);
      expect((error as Error).message).toBe("synch daemon status timed out");
      // Queue is released immediately and live daemon was neither stopped nor relaunched.
      await service.whenStarted();
      expect(startCalls).toBe(0);
      expect(grpcStopCalls).toBe(0);
      expect(cliStopCalls).toBe(0);
      expect((await service.state()).status).toBe("ready");
      await service.close();
    } finally {
      vi.useRealTimers();
    }
  });

  it("bounds the takeover daemon status probe when recovering from error via whenStarted() or ensureStarted()", async () => {
    vi.useFakeTimers({ toFake: ["setTimeout", "clearTimeout"] });
    try {
      let statusMode: "fail" | "hang" | "ok" = "fail";
      let startCalls = 0;
      let grpcStopCalls = 0;
      let cliStopCalls = 0;
      let hangEntered = Promise.withResolvers<void>();
      const defaultRoot = join(dataDir, "Comma Drive");
      const control = new FakeSynchControl({
        run: (command) => {
          if ("daemonStop" in command) {
            grpcStopCalls += 1;
            return "";
          }
          if ("id" in command) return "origin: key:mk6tw5zohhabc\n";
          if ("sourceLs" in command) return `comma-drive  ${defaultRoot}  active\n`;
          return "";
        },
        spaces: () => [
          {
            graceSecs: 0n,
            id: "comma-drive",
            sourcePath: defaultRoot,
            sourcePaused: false,
            writable: true,
          },
        ],
      });
      const service = new SynchronicityNodeService({
        binaryPath,
        control,
        dataDir,
        defaultSpace: { id: "comma-drive", root: defaultRoot },
        deviceName: "Studio",
        runCommand: async (_bin, args, options) => {
          if (args[0] === "daemon" && args[1] === "status") {
            if (statusMode === "fail") {
              return { code: 1, stderr: "not running", stdout: "" };
            }
            if (statusMode === "hang") {
              hangEntered.resolve();
              return new Promise((_resolve, reject) => {
                options?.signal?.addEventListener(
                  "abort",
                  () => reject(options.signal?.reason ?? new Error("aborted")),
                  { once: true }
                );
              });
            }
            return { code: 0, stderr: "", stdout: "running" };
          }
          if (args[0] === "daemon" && args[1] === "start") {
            startCalls += 1;
            return { code: 1, stderr: "start failed", stdout: "" };
          }
          if (args[0] === "daemon" && args[1] === "stop") {
            cliStopCalls += 1;
            return { code: 0, stderr: "", stdout: "" };
          }
          return { code: 0, stderr: "", stdout: "" };
        },
      });

      await service.start();
      expect((await service.state()).status).toBe("error");
      expect(startCalls).toBe(1);

      // Recording path from error: whenStarted() -> start() -> #startDaemon(false)
      statusMode = "hang";
      const recordingWait = service.whenStarted();
      await hangEntered.promise;
      await vi.advanceTimersByTimeAsync(5_000);
      await recordingWait;
      expect(await service.state()).toMatchObject({
        reason: "synch daemon status timed out",
        status: "error",
      });
      expect(startCalls).toBe(1);
      expect(grpcStopCalls).toBe(0);
      expect(cliStopCalls).toBe(0);

      // Page retry path from error: ensureStarted() -> #startDaemon(false)
      hangEntered = Promise.withResolvers<void>();
      const retryFromError = service.ensureStarted();
      await hangEntered.promise;
      await vi.advanceTimersByTimeAsync(5_000);
      await expect(retryFromError).resolves.toMatchObject({
        reason: "synch daemon status timed out",
        status: "error",
      });
      expect(startCalls).toBe(1);
      expect(grpcStopCalls).toBe(0);
      expect(cliStopCalls).toBe(0);

      // Once the probe responds again, the next recording adopts the live daemon without restarting it.
      statusMode = "ok";
      await service.whenStarted();
      expect((await service.state()).status).toBe("ready");
      expect(startCalls).toBe(1);
      expect(grpcStopCalls).toBe(0);
      expect(cliStopCalls).toBe(0);

      await service.close();
    } finally {
      vi.useRealTimers();
    }
  });

  it("bounds the takeover daemon status probe after a non-zero ready check and releases both ensureStarted() and whenStarted()", async () => {
    vi.useFakeTimers({ toFake: ["setTimeout", "clearTimeout"] });
    try {
      let statusAction: "ok" | "fail-then-hang" = "ok";
      let statusCallsAfterReady = 0;
      let startCalls = 0;
      let grpcStopCalls = 0;
      let cliStopCalls = 0;
      const takeoverHangEntered = Promise.withResolvers<void>();
      const defaultRoot = join(dataDir, "Comma Drive");
      const control = new FakeSynchControl({
        run: (command) => {
          if ("daemonStop" in command) {
            grpcStopCalls += 1;
            return "";
          }
          if ("id" in command) return "origin: key:mk6tw5zohhabc\n";
          if ("sourceLs" in command) return `comma-drive  ${defaultRoot}  active\n`;
          return "";
        },
        spaces: () => [
          {
            graceSecs: 0n,
            id: "comma-drive",
            sourcePath: defaultRoot,
            sourcePaused: false,
            writable: true,
          },
        ],
      });
      const service = new SynchronicityNodeService({
        binaryPath,
        control,
        dataDir,
        defaultSpace: { id: "comma-drive", root: defaultRoot },
        deviceName: "Studio",
        runCommand: async (_bin, args, options) => {
          if (args[0] === "daemon" && args[1] === "status") {
            if (statusAction === "fail-then-hang") {
              statusCallsAfterReady += 1;
              if (statusCallsAfterReady === 1) {
                return { code: 1, stderr: "transient non-zero", stdout: "" };
              }
              takeoverHangEntered.resolve();
              return new Promise((_resolve, reject) => {
                options?.signal?.addEventListener(
                  "abort",
                  () => reject(options.signal?.reason ?? new Error("aborted")),
                  { once: true }
                );
              });
            }
            return { code: 0, stderr: "", stdout: "running" };
          }
          if (args[0] === "daemon" && args[1] === "start") {
            startCalls += 1;
            return { code: 0, stderr: "", stdout: "" };
          }
          if (args[0] === "daemon" && args[1] === "stop") {
            cliStopCalls += 1;
            return { code: 0, stderr: "", stdout: "" };
          }
          return { code: 0, stderr: "", stdout: "" };
        },
      });

      await service.start();
      expect((await service.state()).status).toBe("ready");

      statusAction = "fail-then-hang";
      const retried = service.ensureStarted();
      const waiting = service.whenStarted();
      await takeoverHangEntered.promise;
      await vi.advanceTimersByTimeAsync(5_000);

      await expect(retried).resolves.toMatchObject({
        reason: "synch daemon status timed out",
        status: "error",
      });
      await waiting;
      expect(statusCallsAfterReady).toBe(2);
      expect(startCalls).toBe(0);
      expect(grpcStopCalls).toBe(0);
      expect(cliStopCalls).toBe(0);

      // Once status responds again, a follow-up recording adopts the live daemon.
      statusAction = "ok";
      await service.whenStarted();
      expect((await service.state()).status).toBe("ready");
      expect(startCalls).toBe(0);
      expect(grpcStopCalls).toBe(0);
      expect(cliStopCalls).toBe(0);

      await service.close();
    } finally {
      vi.useRealTimers();
    }
  });

  it("notifies onChange subscribers on normal cold start ready, unavailable, and start error transitions", async () => {
    const root = await mkdtemp(join(tmpdir(), "synch-onchange-"));
    try {
      const caseDataDir = join(root, "data");
      const defaultRoot = join(root, "drive");
      const caseBinaryPath = join(root, "fake-synch");
      await writeFile(caseBinaryPath, "#!/bin/sh\nexit 0\n");

      // 1) Normal cold start -> ready notifies onChange.
      const control = new FakeSynchControl({
        spaces: () => [
          {
            graceSecs: 0n,
            id: "comma-drive",
            sourcePath: defaultRoot,
            sourcePaused: false,
            writable: true,
          },
        ],
      });
      const coldService = new SynchronicityNodeService({
        binaryPath: caseBinaryPath,
        control,
        dataDir: caseDataDir,
        defaultSpace: { id: "comma-drive", root: defaultRoot },
        deviceName: "Studio",
        runCommand: async () => ({ code: 0, stderr: "", stdout: "running" }),
      });
      let readyEvents = 0;
      coldService.subscribeChanges(() => {
        readyEvents += 1;
      });
      await coldService.start();
      expect((await coldService.state()).status).toBe("ready");
      expect(readyEvents).toBeGreaterThanOrEqual(1);
      await coldService.close();

      // 2) Missing binary -> unavailable notifies onChange.
      const unavailService = new SynchronicityNodeService({
        binaryPath: join(root, "does-not-exist"),
        control,
        dataDir: join(root, "data-unavail"),
        defaultSpace: { id: "comma-drive", root: defaultRoot },
        deviceName: "Studio",
      });
      let unavailEvents = 0;
      unavailService.subscribeChanges(() => {
        unavailEvents += 1;
      });
      await unavailService.start();
      expect((await unavailService.state()).status).toBe("unavailable");
      expect(unavailEvents).toBeGreaterThanOrEqual(1);
      await unavailService.close();

      // 3) Startup failure -> error notifies onChange.
      const errService = new SynchronicityNodeService({
        binaryPath: caseBinaryPath,
        control,
        dataDir: join(root, "data-err"),
        defaultSpace: { id: "comma-drive", root: defaultRoot },
        deviceName: "Studio",
        runCommand: async () => ({ code: 1, stderr: "init boom", stdout: "" }),
      });
      let errEvents = 0;
      errService.subscribeChanges(() => {
        errEvents += 1;
      });
      await errService.start();
      expect((await errService.state()).status).toBe("error");
      expect(errEvents).toBeGreaterThanOrEqual(1);
      await errService.close();
    } finally {
      await rm(root, { force: true, recursive: true });
    }
  });

  it("setDomain is a no-op when the node already holds a domain", async () => {
    const root = await mkdtemp(join(tmpdir(), "synch-setdomain-idem-"));
    try {
      const caseDataDir = join(root, "data");
      const defaultRoot = join(root, "drive");
      const caseBinaryPath = join(root, "fake-synch");
      await writeFile(caseBinaryPath, "#!/bin/sh\nexit 0\n");

      const domainSetCalls: string[] = [];
      let cliStops = 0;
      const control = new FakeSynchControl({
        run: (command) => {
          if ("domainSet" in command) {
            domainSetCalls.push(command.domainSet.domain);
            return "";
          }
          if ("id" in command) {
            return "origin: studio@existing.sync.test\nnamed by: existing.sync.test\n";
          }
          if ("sourceLs" in command) return `comma-drive  ${defaultRoot}  active\n`;
          return "";
        },
        spaces: () => [
          {
            graceSecs: 0n,
            id: "comma-drive",
            sourcePath: defaultRoot,
            sourcePaused: false,
            writable: true,
          },
        ],
      });
      const existingService = new SynchronicityNodeService({
        binaryPath: caseBinaryPath,
        control,
        dataDir: caseDataDir,
        defaultSpace: { id: "comma-drive", root: defaultRoot },
        deviceName: "Studio",
        runCommand: async (_bin, args) => {
          if (args[0] === "daemon" && args[1] === "stop") cliStops += 1;
          return { code: 0, stderr: "", stdout: "running" };
        },
      });
      await existingService.start();
      const before = await existingService.state();
      expect(before.domain).toBe("existing.sync.test");

      const after = await existingService.setDomain({ domain: "other.sync.test" });
      expect(after.domain).toBe("existing.sync.test");
      expect(domainSetCalls).toHaveLength(0);
      expect(cliStops).toBe(0);
      await existingService.close();
    } finally {
      await rm(root, { force: true, recursive: true });
    }
  });

  it("notifies subscribeChanges listeners when 5-minute DNS name wait times out to error and when it later recovers", async () => {
    vi.useFakeTimers();
    const root = await mkdtemp(join(tmpdir(), "synch-name-timeout-"));
    try {
      const caseDataDir = join(root, "data");
      const defaultRoot = join(root, "drive");
      const caseBinaryPath = join(root, "fake-synch");
      await writeFile(caseBinaryPath, "#!/bin/sh\nexit 0\n");

      let idMode: "key" | "waiting" | "named" = "key";
      let domainSetCalls = 0;
      let daemonStopCalls = 0;
      const control = new FakeSynchControl({
        run: (command) => {
          if ("domainSet" in command) {
            domainSetCalls += 1;
            return "";
          }
          if ("id" in command) {
            if (idMode === "key") return "origin: key:mk6tw5zohhabc\n";
            if (idMode === "waiting") return "waiting on: w1.sync.test\n";
            return "origin: studio@w1.sync.test\nnamed by: w1.sync.test\n";
          }
          if ("sourceLs" in command) return `comma-drive  ${defaultRoot}  active\n`;
          return "";
        },
        spaces: () => [
          {
            graceSecs: 0n,
            id: "comma-drive",
            sourcePath: defaultRoot,
            sourcePaused: false,
            writable: true,
          },
        ],
      });
      const waitService = new SynchronicityNodeService({
        binaryPath: caseBinaryPath,
        control,
        dataDir: caseDataDir,
        defaultSpace: { id: "comma-drive", root: defaultRoot },
        deviceName: "Studio",
        runCommand: async (_bin, args) => {
          if (args[0] === "daemon" && args[1] === "stop") daemonStopCalls += 1;
          return { code: 0, stderr: "", stdout: "running" };
        },
      });

      let changeCount = 0;
      waitService.subscribeChanges(() => {
        changeCount += 1;
      });
      await waitService.start();
      expect((await waitService.state()).status).toBe("ready");

      // setDomain enters starting while waiting for DNS naming.
      idMode = "waiting";
      const waitingState = await waitService.setDomain({ domain: "w1.sync.test" });
      expect(waitingState.status).toBe("starting");
      expect(waitingState.domain).toBe("");
      expect(domainSetCalls).toBe(1);

      // Advance fake clock past 5-minute NAME_WAIT_TIMEOUT_MS: transitions to error and notifies listener.
      const beforeTimeout = changeCount;
      await vi.advanceTimersByTimeAsync(5 * 60 * 1000 + 5_000);
      expect((await waitService.state()).status).toBe("error");
      expect(changeCount).toBeGreaterThan(beforeTimeout);

      // Late DNS propagation while daemon is still running: retry setDomain() detects named identity
      // via refreshIdentity and finishes start with ZERO extra domainSet or daemonStop restarts.
      idMode = "named";
      const stopsBeforeRecovery = daemonStopCalls;
      const beforeRecovery = changeCount;
      const recovered = await waitService.setDomain({ domain: "w1.sync.test" });
      expect(recovered.status).toBe("ready");
      expect(recovered.domain).toBe("w1.sync.test");
      expect(recovered.reason).toBeUndefined();
      expect(domainSetCalls).toBe(1);
      expect(daemonStopCalls).toBe(stopsBeforeRecovery);
      expect(changeCount).toBeGreaterThan(beforeRecovery);

      await waitService.close();
    } finally {
      vi.useRealTimers();
      await rm(root, { force: true, recursive: true });
    }
  });

  it("setDomain starts a stopped daemon before setting domain and reaches ready", async () => {
    const root = await mkdtemp(join(tmpdir(), "synch-setdomain-stopped-"));
    try {
      const caseDataDir = join(root, "data");
      const defaultRoot = join(root, "drive");
      const caseBinaryPath = join(root, "fake-synch");
      await writeFile(caseBinaryPath, "#!/bin/sh\nexit 0\n");

      let daemonRunning = false;
      let startCalls = 0;
      let domainSetCalls = 0;
      let named = false;
      const control = new FakeSynchControl({
        run: (command) => {
          if (!daemonRunning) throw new Error("connection refused");
          if ("domainSet" in command) {
            domainSetCalls += 1;
            named = true;
            return "";
          }
          if ("id" in command) {
            return named
              ? "origin: studio@w1.sync.test\nnamed by: w1.sync.test\n"
              : "origin: key:mk6tw5zohhabc\n";
          }
          if ("sourceLs" in command) return `comma-drive  ${defaultRoot}  active\n`;
          return "";
        },
        spaces: () => [
          {
            graceSecs: 0n,
            id: "comma-drive",
            sourcePath: defaultRoot,
            sourcePaused: false,
            writable: true,
          },
        ],
      });
      const stoppedService = new SynchronicityNodeService({
        binaryPath: caseBinaryPath,
        control,
        dataDir: caseDataDir,
        defaultSpace: { id: "comma-drive", root: defaultRoot },
        deviceName: "Studio",
        runCommand: async (_bin, args) => {
          if (args[0] === "daemon" && args[1] === "status") {
            return daemonRunning
              ? { code: 0, stderr: "", stdout: "running" }
              : { code: 1, stderr: "not running", stdout: "" };
          }
          if (args[0] === "daemon" && args[1] === "start") {
            startCalls += 1;
            daemonRunning = true;
            return { code: 0, stderr: "", stdout: "" };
          }
          if (args[0] === "daemon" && args[1] === "stop") {
            daemonRunning = false;
            return { code: 0, stderr: "", stdout: "" };
          }
          return { code: 0, stderr: "", stdout: "" };
        },
      });

      const res = await stoppedService.setDomain({ domain: "w1.sync.test" });
      expect(res.status).toBe("ready");
      expect(res.domain).toBe("w1.sync.test");
      expect(startCalls).toBeGreaterThanOrEqual(2);
      expect(domainSetCalls).toBe(1);
      await stoppedService.close();
    } finally {
      await rm(root, { force: true, recursive: true });
    }
  });

  it("openStream rejects without registering a stream when abortStreams runs during control.resolve", async () => {
    const resolveGate =
      Promise.withResolvers<Awaited<ReturnType<FakeSynchControl["resolve"]>>>();
    const { control, service } = readyService();
    control.resolve = () => resolveGate.promise;
    await service.start();
    const pending = service.openStream({
      contentType: "text/plain",
      path: "secret.txt",
      space: "comma-drive",
    });
    service.abortStreams();
    resolveGate.resolve({
      contentRoot: "root-1",
      kind: "file",
      mtimeNs: 1n,
      origin: "studio@w1.sync.test",
      path: "secret.txt",
      size: 6,
      versions: 1,
    } as Awaited<ReturnType<FakeSynchControl["resolve"]>>);
    await expect(pending).rejects.toThrow("Local Drive stream was aborted.");
    await service.close();
  });

  it("saveDownload aborts mid-stream when abortStreams is called and writes no completed file", async () => {
    const chunkGate = Promise.withResolvers<Uint8Array>();
    const control = new FakeSynchControl({
      run: (command) => {
        if ("id" in command) return idOutput;
        if ("sourceLs" in command) return "comma-drive fs /x\n";
        return "";
      },
      spaces,
    });
    control.resolve = async () => ({
      contentRoot: "root-dl",
      kind: "file",
      mtimeNs: 1n,
      origin: "studio@w1.sync.test",
      path: "big.bin",
      size: 10,
      space: "comma-drive",
      versions: 1,
    });
    control.read = async function* () {
      yield new Uint8Array([1, 2, 3, 4, 5]);
      yield await chunkGate.promise;
    };
    let completed = false;
    const service = new SynchronicityNodeService({
      binaryPath,
      control,
      dataDir,
      defaultSpace: { id: "comma-drive", root: join(dataDir, "Comma Drive") },
      deviceName: "Studio",
      runCommand: async () => ({ code: 0, stderr: "", stdout: "" }),
      saveDownload: async ({ chunks }) => {
        let received = 0;
        for await (const chunk of chunks) {
          received += chunk.byteLength;
        }
        completed = received > 0;
        return { downloadRef: "dl-1", fileName: "big.bin", status: "saved" as const };
      },
    });
    await service.start();
    const dlPromise = service.saveDownload({
      fileName: "big.bin",
      path: "big.bin",
      space: "comma-drive",
    });
    service.abortStreams();
    chunkGate.resolve(new Uint8Array([6, 7, 8, 9, 10]));
    await expect(dlPromise).rejects.toThrow("Local Drive download was aborted.");
    expect(completed).toBe(false);
    await service.close();
  });

  it("setDomain transitions to recoverable error on post-stop start failure and ensureStarted recovers to ready with domain", async () => {
    let failNextStart = false;
    let domainPersisted = false;
    let daemonRunning = false;
    let daemonStarts = 0;
    let changeEvents = 0;
    const defaultRoot = join(dataDir, "Comma Drive");
    const control = new FakeSynchControl({
      run: (command) => {
        if ("domainSet" in command) {
          domainPersisted = true;
          return "";
        }
        if ("daemonStop" in command) {
          daemonRunning = false;
          return "";
        }
        if ("id" in command) {
          if (!daemonRunning) throw new Error("daemon is not running");
          return domainPersisted
            ? "origin: studio@w1.sync.test\nnamed by: w1.sync.test\n"
            : "origin: key:mk6tw5zohhabc\n";
        }
        if ("sourceLs" in command) return `comma-drive  ${defaultRoot}  active\n`;
        return "";
      },
      spaces: () => [
        {
          graceSecs: 0n,
          id: "comma-drive",
          sourcePath: defaultRoot,
          sourcePaused: false,
          writable: true,
        },
      ],
    });
    const service = new SynchronicityNodeService({
      binaryPath,
      control,
      dataDir,
      defaultSpace: { id: "comma-drive", root: defaultRoot },
      deviceName: "Studio",
      runCommand: async (_bin, args) => {
        if (args[0] === "daemon" && args[1] === "status") {
          return daemonRunning
            ? { code: 0, stderr: "", stdout: "running\n" }
            : { code: 1, stderr: "not running", stdout: "" };
        }
        if (args[0] === "daemon" && args[1] === "start") {
          if (failNextStart) {
            return { code: 1, stderr: "daemon start failed", stdout: "" };
          }
          daemonRunning = true;
          daemonStarts += 1;
          return { code: 0, stderr: "", stdout: "" };
        }
        return { code: 0, stderr: "", stdout: "" };
      },
    });
    service.subscribeChanges(() => {
      changeEvents += 1;
    });

    await service.start();
    expect(await service.state()).toMatchObject({ status: "ready", domain: "" });
    expect(daemonStarts).toBe(1);

    failNextStart = true;
    const changesBefore = changeEvents;
    await expect(service.setDomain({ domain: "w1.sync.test" })).rejects.toThrow(
      /domain_persisted:/
    );
    expect(changeEvents).toBeGreaterThan(changesBefore);
    // Subsequent state() MUST NOT reject against a stopped daemon; it returns recoverable status: "error".
    await expect(service.state()).resolves.toMatchObject({ status: "error" });

    // Once start failure clears, ensureStarted() recovers to ready with the persisted domain.
    failNextStart = false;
    await expect(service.ensureStarted()).resolves.toMatchObject({
      status: "ready",
      domain: "w1.sync.test",
    });
    expect(daemonStarts).toBe(2);
    await service.close();
  });

  it("setDomain switches to a new domain when daemon is waitingOn an old domain and resets the 5-minute wait window", async () => {
    vi.useFakeTimers({ toFake: ["setTimeout", "clearTimeout", "Date"] });
    let daemonRunning = false;
    let currentDomain = "old.sync.test";
    let named = false;
    const domainSetCalls: string[] = [];
    const defaultRoot = join(dataDir, "Comma Drive");
    const control = new FakeSynchControl({
      run: (command) => {
        if ("domainSet" in command) {
          const next = command.domainSet?.domain ?? "";
          domainSetCalls.push(next);
          currentDomain = next;
          named = false;
          return "";
        }
        if ("daemonStop" in command) {
          daemonRunning = false;
          return "";
        }
        if ("id" in command) {
          if (!daemonRunning) throw new Error("daemon is not running");
          return named
            ? `origin: studio@${currentDomain}\nnamed by: ${currentDomain}\n`
            : `waiting on: ${currentDomain}\n`;
        }
        if ("sourceLs" in command) return `comma-drive  ${defaultRoot}  active\n`;
        return "";
      },
      spaces: () => [
        {
          graceSecs: 0n,
          id: "comma-drive",
          sourcePath: defaultRoot,
          sourcePaused: false,
          writable: true,
        },
      ],
    });
    const service = new SynchronicityNodeService({
      binaryPath,
      control,
      dataDir,
      defaultSpace: { id: "comma-drive", root: defaultRoot },
      deviceName: "Studio",
      runCommand: async (_bin, args) => {
        if (args[0] === "daemon" && args[1] === "status") {
          return daemonRunning
            ? { code: 0, stderr: "", stdout: "running\n" }
            : { code: 1, stderr: "not running", stdout: "" };
        }
        if (args[0] === "daemon" && args[1] === "start") {
          daemonRunning = true;
          return { code: 0, stderr: "", stdout: "" };
        }
        return { code: 0, stderr: "", stdout: "" };
      },
    });

    try {
      // Cold start sees waiting on old.sync.test -> status: "starting".
      await service.start();
      await expect(service.state()).resolves.toMatchObject({
        status: "starting",
        domain: "",
      });

      // Advance almost to the end of old.sync.test's 5-minute DNS wait window.
      await vi.advanceTimersByTimeAsync(295_000);
      await expect(service.state()).resolves.toMatchObject({
        status: "starting",
        domain: "",
      });

      // Calling setDomain with a DIFFERENT domain must invoke domainSet, reset #waitingSince,
      // and enter a fresh 5-minute wait window for new.sync.test.
      await expect(
        service.setDomain({ domain: "new.sync.test" })
      ).resolves.toMatchObject({
        status: "starting",
        domain: "",
      });
      expect(domainSetCalls).toEqual(["new.sync.test"]);

      // Advance 60s (355s total > old 300s window, but only 60s into new.sync.test's fresh window):
      // must still be waiting in "starting", NOT prematurely timed out to "error".
      await vi.advanceTimersByTimeAsync(60_000);
      await expect(service.state()).resolves.toMatchObject({
        status: "starting",
        domain: "",
      });

      // Once DNS names new.sync.test, the next 5s poll converges to ready with new.sync.test.
      named = true;
      await vi.advanceTimersByTimeAsync(5_000);
      await expect(service.state()).resolves.toMatchObject({
        status: "ready",
        domain: "new.sync.test",
      });
    } finally {
      await service.close();
      vi.useRealTimers();
    }
  });
});
