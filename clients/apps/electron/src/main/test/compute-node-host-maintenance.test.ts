import {
  access,
  stat,
  mkdir,
  mkdtemp,
  readdir,
  readFile,
  rm,
  writeFile,
} from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { DatabaseSync } from "node:sqlite";
import { afterEach, expect, it, vi } from "vitest";
import { AccountComputeNodeService } from "../modules/compute-node/account-service";
import { LocalHostMaintenance } from "../modules/compute-node/host-maintenance";
import {
  AgentVMMHostPreparation,
  resolveHostConfiguration,
} from "../modules/compute-node/host-preparation";
import type { NativeReceipt } from "../modules/compute-node/host-maintenance-protocol";
import publishedHost from "../../../../../../.github/agent-vmm-host.json";
import {
  ComputeNodeService,
  ComputeNodeCommandError,
  ComputeNodeSessionChangedError,
  runCommand,
  type ComputeNodeRuntimeAdapter,
  type ComputeNodeInstallAuthorizationOwner,
} from "../modules/compute-node";
import { hostMaintenanceInputSchema } from "@comma/native-bridge";
import { signedInSessionSnapshotSchema } from "@comma/session-contract";
import type { NativeRequestReceipt } from "../modules/compute-node/runtime-adapter";

const directories: string[] = [];
afterEach(async () => {
  await Promise.all(
    directories.splice(0).map((path) => rm(path, { recursive: true, force: true }))
  );
});
async function fixture(env: NodeJS.ProcessEnv = {}) {
  const directory = await mkdtemp(join(tmpdir(), "comma-maintenance-"));
  directories.push(directory);
  const config = resolveHostConfiguration(
    env.COMMA_VMM_SOURCE_PATH ? "dev" : "prod",
    env,
    directory
  );
  await mkdir(config.appPath, { recursive: true });
  let sourceApp: string;
  const receipts = new Map<string, NativeReceipt>();
  const fences = new Map<string, string>();
  const effects: string[] = [];
  let active: string | undefined;
  let latest: string | undefined;
  let retryable = true;
  let damagedOwner = false;
  let rejectForce = false;
  let succeeds = false,
    installed = false,
    helperInstalled = true,
    installedVersion: {
      contractVersion: number;
      release_id: string;
      currentSchema?: number;
    } = {
      contractVersion: 1,
      release_id: "installed",
    },
    failureCode = "host_start_failed";
  const requests: Record<string, unknown>[] = [];
  const run = vi.fn(async (file: string, args: string[], stdin?: string) => {
    // Like spawn, a removed installed helper fails with ENOENT.
    if (!helperInstalled && file === config.lifecyclePath)
      throw Object.assign(new Error("spawn ENOENT"), { code: "ENOENT" });
    if (file !== config.lifecyclePath && !file.startsWith("/usr/bin/"))
      await access(file);
    if (args[0] === "version")
      return JSON.stringify(
        file === config.lifecyclePath
          ? installedVersion
          : { contractVersion: 1, release_id: publishedHost.release_id }
      );
    if (args[0] === "maintenance-status") {
      if (damagedOwner) throw new Error("unsupported Host maintenance state");
      const id = JSON.parse(stdin!).requestId ?? latest;
      if (fences.has(id) && !receipts.has(id))
        throw new Error(
          "accepted maintenance receipt is unavailable; keep the owner journal for recovery"
        );
      return JSON.stringify(receipts.get(id) ?? null);
    }
    if (args[0] === "host-maintain") {
      const request = JSON.parse(stdin!);
      requests.push(request);
      if ((!request.force && damagedOwner) || (request.force && rejectForce))
        throw new ComputeNodeCommandError(
          "Host maintenance could not be admitted.",
          "command_failed"
        );
      if (fences.has(request.requestId))
        throw new ComputeNodeCommandError("Request was superseded.", "command_failed", {
          code: "maintenance_rejected",
          reason: "superseded",
        });
      if (
        !request.force &&
        request.supersedesRequestId &&
        request.supersedesRequestId !== active
      )
        throw new ComputeNodeCommandError(
          "Cannot supersede this request.",
          "command_failed",
          {
            code: "maintenance_rejected",
            reason: "supersession",
          }
        );
      if (
        !request.force &&
        active &&
        request.requestId !== active &&
        request.supersedesRequestId !== active
      )
        throw new ComputeNodeCommandError(
          "An active request must be superseded.",
          "command_failed",
          {
            code: "maintenance_rejected",
            reason: "active_request",
          }
        );
      const receipt: NativeReceipt = {
        contractVersion: 1,
        version: 1,
        requestId: request.requestId,
        action: request.action,
        dataPolicy: request.dataPolicy,
        targetApp: request.targetApp,
        targetReleaseId: request.targetReleaseId,
        ...(request.force
          ? {
              force: true,
              supersedesRequestId: request.supersedesRequestId,
              ...(active && active !== request.requestId
                ? { displacedActiveRequestId: active }
                : {}),
            }
          : {}),
        stage: "restore",
        outcome: succeeds ? "succeeded" : "failed",
        retryable: !succeeds && retryable && failureCode !== "target_older_than_data",
        ...(!succeeds ? { failureCode } : {}),
      };
      const firstAdmission = !receipts.has(request.requestId);
      // The preflight records its refusal without changing the active request.
      if (succeeds || failureCode !== "target_older_than_data") {
        if (request.force) damagedOwner = false;
        const displaced = request.force
          ? new Set([request.supersedesRequestId, receipt.displacedActiveRequestId])
          : [active];
        for (const id of displaced) {
          if (!id || id === request.requestId) continue;
          if (request.force) fences.set(id, request.requestId);
          const predecessor = receipts.get(id);
          if (predecessor)
            receipts.set(id, {
              ...predecessor,
              outcome: "superseded",
              retryable: false,
            });
        }
        active = receipt.retryable ? request.requestId : undefined;
      }
      latest = request.requestId;
      receipts.set(request.requestId, receipt);
      if (firstAdmission && failureCode !== "target_older_than_data")
        effects.push(request.requestId);
      if (succeeds) installed = request.action !== "uninstall";
      // Native removes only the installed Host bundle.
      if (succeeds && request.action === "uninstall") {
        helperInstalled = false;
        await rm(config.appPath, { recursive: true, force: true });
      }
      return JSON.stringify(receipt);
    }
    return "{}";
  });
  const preparation = new AgentVMMHostPreparation(config, run);
  const staged = vi
    .spyOn(preparation, "stageMaintenance")
    .mockImplementation(async (requestId, _report, _artifact, consume) => {
      sourceApp = join(
        config.directory,
        `.maintenance-${requestId}`,
        "Agent VMM Host.app"
      );
      const helper = join(sourceApp, "Contents", "Helpers", "agent-vmm-lifecycle");
      await mkdir(join(sourceApp, "Contents", "Helpers"), { recursive: true });
      await writeFile(helper, "test helper");
      const prepared = {
        sourceApp,
        targetReleaseId:
          config.sourcePath || config.downloadUrlOverride
            ? "operator-release"
            : publishedHost.release_id,
      };
      await consume?.(prepared);
      return prepared;
    });
  const confirm = vi.fn(async () => true);
  const timers = new Set<() => void>();
  let now = 1000;
  const findExecutor = vi.fn(async (_path: string): Promise<number[]> => []);
  const newMain = (
    localDisposals?: ConstructorParameters<typeof LocalHostMaintenance>[4]
  ) =>
    new LocalHostMaintenance(
      preparation,
      join(directory, "intent"),
      run,
      confirm,
      localDisposals,
      { find: findExecutor, signal: () => false, sleep: async () => {} },
      {
        now: () => now,
        setTimer: (_ms, fire) => {
          timers.add(fire);
          return () => timers.delete(fire);
        },
      }
    );
  return {
    directory,
    fences,
    damageOwner: () => {
      damagedOwner = true;
    },
    rejectForce: (reject: boolean) => {
      rejectForce = reject;
    },
    timers,
    receipts,
    setOwner: (id: string | undefined) => {
      active = id && receipts.get(id)?.retryable ? id : undefined;
      latest = id;
    },
    setRetryable: (value: boolean) => {
      retryable = value;
    },
    advance: (ms: number) => {
      now += ms;
    },
    maintenance: newMain(),
    newMain,
    effects,
    requests,
    staged,
    findExecutor,
    preparation,
    confirm,
    setOutcome: (success: boolean) => {
      succeeds = success;
    },
    setFailureCode: (code: string) => {
      failureCode = code;
    },
    setInstalledVersion: (version: {
      contractVersion: number;
      release_id: string;
      currentSchema?: number;
    }) => {
      installedVersion = version;
    },
    installed: () => installed,
    uninstall: () => {
      installed = false;
    },
    config,
    run,
    removeInstalledHost: async () => {
      installed = false;
      helperInstalled = false;
      await rm(config.appPath, { recursive: true, force: true });
    },
    get sourceApp() {
      return sourceApp;
    },
  };
}

it("compares only published sources and keeps custom source candidates unknown while executing their exact staged target", async () => {
  const published = await fixture();
  expect(await published.maintenance.state()).toMatchObject({
    installedReleaseId: "installed",
    selectedReleaseId: publishedHost.release_id,
    updateAvailable: true,
  });
  for (const env of [
    { COMMA_VMM_DOWNLOAD_URL: "https://example.test/operator.zip" },
    { COMMA_VMM_SOURCE_PATH: "/test/operator-source" },
  ]) {
    const f = await fixture(env);
    const before = await f.maintenance.state();
    expect(before.selectedReleaseId).toBeUndefined();
    expect(before.updateAvailable).toBe(false);
    f.setOutcome(true);
    const after = await f.maintenance.maintain({
      action: "update",
      dataPolicy: "preserve",
    });
    expect(after).toMatchObject({
      installedReleaseId: "installed",
      updateAvailable: false,
    });
    expect(after.selectedReleaseId).toBeUndefined();
    expect(f.requests[0]).toMatchObject({
      targetReleaseId: "operator-release",
      action: "update",
      dataPolicy: "preserve",
    });
  }
});

async function setupFixture() {
  const f = await fixture();
  const receipts = new Map<string, NativeRequestReceipt>();
  let claimed = false;
  const owner: ComputeNodeInstallAuthorizationOwner = {
    authorize: vi.fn(async () => ({
      registrationId: "reg-setup",
      descriptor: "ticket",
    })),
    retry: vi.fn(async () => ({ registrationId: "reg-setup", descriptor: "ticket" })),
    inspect: async () => ({
      status: claimed ? "ready" : "processing",
      workActivity: "idle",
    }),
    observe: async () => (claimed ? "ready" : "processing"),
    configure: async () => "ready",
    revoke: async () => "removed",
  };
  const adapter: ComputeNodeRuntimeAdapter = {
    observe: async () => ({
      host: f.installed() ? "ready" : "absent",
      connector: claimed ? "ready" : "absent",
      salix: "unregistered",
      registration: claimed ? "present" : "absent",
      readability: "readable",
    }),
    receipt: async (request) => receipts.get(request),
    install: vi.fn(async (request) => {
      claimed = true;
      receipts.set(request!, {
        requestId: request!,
        targetRegistrationId: "reg-setup",
        kind: "registration-claim",
        outcome: "succeeded",
      });
    }),
    resume: async () => {},
    enable: async () => {},
    drain: async () => {},
    remove: async () => {},
    repair: async () => {},
  };
  const ensure = vi.spyOn(f.preparation, "ensure").mockImplementation(async () => {
    if (!f.installed()) {
      const payload =
        '{"error":{"code":"host_uninstalled","reason":"owner_uninstalled"}}';
      await (process.platform === "win32"
        ? runCommand(process.execPath, [
            "-e",
            `process.stdout.write(${JSON.stringify(payload)});process.exitCode=1;`,
          ])
        : runCommand("/bin/sh", ["-c", `printf '%s' '${payload}'; exit 1`]));
    }
  });
  const timers = new Set<() => void>();
  let generation = "account-1";
  const filePath = join(f.directory, "compute.json");
  const open = () =>
    ComputeNodeService.open({
      filePath,
      adapter,
      preparation: f.preparation,
      installAuthorization: owner,
      platform: "darwin",
      arch: "arm64",
      clock: {
        now: () => 1000,
        setTimer: (_ms, run) => {
          timers.add(run);
          return () => timers.delete(run);
        },
      },
      authorityGeneration: () => generation,
      reinstallHost: (explicit, requireCurrent) =>
        f.maintenance.prepareForSetup(explicit, requireCurrent),
    });
  return {
    ...f,
    filePath,
    open,
    ensure,
    adapter,
    owner,
    timers,
    changeAccount: () => {
      generation = "account-2";
    },
  };
}

it("continues the original explicit configure through confirmed preserve reinstall, and does not reuse historical success after another uninstall", async () => {
  const f = await setupFixture();
  f.setOutcome(true);
  const service = await f.open();
  await service.refresh();
  await service.configure({ desiredEnabled: true, workspaceId: "workspace" });
  const configure = service.state().currentRequest!.requestId;
  expect(f.confirm).toHaveBeenCalledWith({
    action: "reinstall",
    dataPolicy: "preserve",
  });
  expect(f.requests).toHaveLength(1);
  const maintenance = f.requests[0]!.requestId;
  expect(maintenance).not.toBe(configure);
  expect(f.requests[0]).toMatchObject({
    action: "reinstall",
    dataPolicy: "preserve",
    confirmSharedHost: true,
  });
  expect(f.adapter.install).toHaveBeenCalledWith(configure, "ticket");
  expect(service.state().status).toBe("ready");
  const saved = JSON.parse(
    await readFile(join(f.directory, "intent/comma.json"), "utf8")
  );
  expect(saved.requestId).toBe(maintenance);

  f.uninstall();
  expect(await f.maintenance.prepareForSetup(false, () => {})).toBeUndefined();
  expect(f.requests).toHaveLength(1);
  f.confirm.mockResolvedValueOnce(false);
  expect(await f.maintenance.prepareForSetup(true, () => {})).toBeUndefined();
  expect(f.requests).toHaveLength(1);
  await f.maintenance.prepareForSetup(true, () => {});
  expect(f.requests).toHaveLength(2);
  expect(f.requests[1]!.requestId).not.toBe(maintenance);
});

it("does not confirm reinstall from an old background configure, and cancelling explicit confirmation never authorizes", async () => {
  const f = await setupFixture();
  await writeFile(
    f.filePath,
    JSON.stringify({
      version: 5,
      revision: 1,
      desiredEnabled: true,
      workspaceId: "workspace",
      authorizationRequestId: "old-configure",
      request: { requestId: "old-configure", kind: "configure" },
      continuation: { deadlineAt: 100000 },
    })
  );
  const service = await f.open();
  await service.refresh();
  const pending = [...f.timers];
  f.timers.clear();
  pending.forEach((run) => run());
  await service.refresh();
  expect(f.confirm).not.toHaveBeenCalled();
  expect(f.requests).toHaveLength(0);
  expect(f.owner.authorize).not.toHaveBeenCalled();
  f.confirm.mockResolvedValueOnce(false);
  await service.continue();
  expect(f.confirm).toHaveBeenCalledTimes(1);
  expect(f.requests).toHaveLength(0);
  expect(f.owner.authorize).not.toHaveBeenCalled();
  expect(service.state().currentRequest?.requestId).toBe("old-configure");
});

it("resumes only the confirmed pending reinstall ID, including background continuation, and preserves another pending action", async () => {
  const f = await setupFixture();
  const service = await f.open();
  await service.refresh();
  await service.configure({ desiredEnabled: true, workspaceId: "workspace" });
  const original = service.state().currentRequest!.requestId;
  expect(f.requests).toHaveLength(1);
  expect(f.owner.authorize).not.toHaveBeenCalled();
  const maintenance = f.requests[0]!.requestId;
  await service.continue();
  expect(f.requests.map((request) => request.requestId)).toEqual([
    maintenance,
    maintenance,
  ]);
  expect(f.confirm).toHaveBeenCalledTimes(1);
  f.setOutcome(true);
  const pending = [...f.timers];
  f.timers.clear();
  pending.forEach((run) => run());
  await service.refresh();
  expect(f.requests.map((request) => request.requestId)).toEqual([
    maintenance,
    maintenance,
    maintenance,
  ]);
  expect(f.confirm).toHaveBeenCalledTimes(1);
  expect(f.adapter.install).toHaveBeenCalledWith(original, "ticket");

  f.setOutcome(false);
  await f.maintenance.maintain({ action: "update", dataPolicy: "preserve" });
  const before = f.requests.length;
  expect(await f.maintenance.prepareForSetup(true, () => {})).toBeUndefined();
  expect(f.requests).toHaveLength(before);
  expect(f.confirm).toHaveBeenCalledTimes(2);
});

it("fences a setup confirmation when the account changes, and refuses an unreadable saved maintenance intent", async () => {
  const f = await setupFixture();
  const service = await f.open();
  await service.refresh();
  f.confirm.mockImplementationOnce(async () => {
    f.changeAccount();
    return true;
  });
  await expect(
    service.configure({ desiredEnabled: true, workspaceId: "workspace" })
  ).rejects.toBeInstanceOf(ComputeNodeSessionChangedError);
  expect(f.requests).toHaveLength(0);
  expect(f.owner.authorize).not.toHaveBeenCalled();
  await mkdir(join(f.directory, "intent"), { recursive: true });
  await writeFile(join(f.directory, "intent/comma.json"), "invalid json");
  await expect(f.maintenance.prepareForSetup(true, () => {})).rejects.toThrow(
    "unreadable"
  );
  expect(f.confirm).toHaveBeenCalledTimes(1);
});

it("does not reinstall from a missing helper or a blocked old request", async () => {
  const f = await setupFixture();
  const service = await f.open();
  await service.refresh();
  f.ensure.mockRejectedValueOnce(
    Object.assign(new Error("helper absent"), { code: "ENOENT" })
  );
  await service.configure({ desiredEnabled: true, workspaceId: "workspace" });
  f.ensure.mockRejectedValueOnce(
    new ComputeNodeCommandError("old request blocked", "command_failed", {
      code: "host_uninstalled",
      reason: "request_blocked",
    })
  );
  await service.continue();
  expect(f.confirm).not.toHaveBeenCalled();
  expect(f.requests).toHaveLength(0);
  expect(f.owner.authorize).not.toHaveBeenCalled();
});
it("keeps the preflight's data refusal in the state, so the card can offer the only way on", async () => {
  const f = await fixture();
  f.setFailureCode("target_older_than_data");
  await f.maintenance.maintain({ action: "reinstall", dataPolicy: "preserve" });
  expect((await f.maintenance.state()).operation).toMatchObject({
    outcome: "failed",
    failureCode: "target_older_than_data",
  });
});
it("reads native maintenance without preparing a bundle and preserves data after repeated restore failures", async () => {
  const f = await fixture();
  await f.maintenance.state();
  expect(f.staged).not.toHaveBeenCalled();
  await f.maintenance.maintain({ action: "update", dataPolicy: "preserve" });
  const requestId = f.requests[0]!.requestId as string;
  for (let attempt = 0; attempt < 4; attempt++) await f.maintenance.resume(requestId);
  expect(f.requests).toHaveLength(5);
  expect(
    f.requests.every(
      (request) =>
        request.requestId === requestId &&
        request.action === "update" &&
        request.dataPolicy === "preserve"
    )
  ).toBe(true);
  expect(f.requests.slice(1).every((request) => request.continue === true)).toBe(true);
  expect((await f.maintenance.state()).operation).toMatchObject({
    requestId,
    outcome: "failed",
    failureCode: "host_start_failed",
  });
  const saved = JSON.parse(
    await readFile(join(f.directory, "intent", "comma.json"), "utf8")
  );
  expect(saved).toMatchObject({ requestId, action: "update", dataPolicy: "preserve" });
  expect(saved.operation).toBeUndefined();
});

it("shows a reinstall of a removed Agent VMM as preparing while it downloads, and continues it after an interrupted download", async () => {
  const f = await fixture();
  await f.removeInstalledHost();
  f.setOutcome(true);
  let phase: "idle" | "downloading" = "idle";
  const preparationState = f.preparation.state.bind(f.preparation);
  vi.spyOn(f.preparation, "state").mockImplementation(() => ({
    ...preparationState(),
    phase,
  }));
  let download!: () => void;
  let started!: () => void;
  const downloading = new Promise<void>((resolve) => {
    started = resolve;
  });
  const staging = f.staged.getMockImplementation()!;
  f.staged.mockImplementationOnce(async (...args) => {
    phase = "downloading";
    started();
    await new Promise<void>((resolve) => {
      download = resolve;
    });
    phase = "idle";
    return staging(...args);
  });
  const reinstall = f.maintenance.maintain({
    action: "reinstall",
    dataPolicy: "preserve",
  });
  await downloading;
  const during = await f.maintenance.state();
  expect(during.recordUnreadable).toBeUndefined();
  expect(during).toMatchObject({
    installation: "not_installed",
    preparationPhase: "downloading",
    operation: {
      action: "reinstall",
      dataPolicy: "preserve",
      phase: "preparing",
      outcome: "pending",
    },
  });
  download();
  expect((await reinstall).operation).toMatchObject({
    phase: "completed",
    outcome: "succeeded",
  });

  // A download that stops before staging leaves the confirmed request without a staged source.
  for (const resume of ["setup", "background"] as const) {
    const g = await fixture();
    await g.removeInstalledHost();
    g.staged.mockRejectedValueOnce(new Error("network lost"));
    const interrupted = await g.maintenance.maintain({
      action: "reinstall",
      dataPolicy: "preserve",
    });
    expect(interrupted.recordUnreadable).toBeUndefined();
    expect(interrupted.operation).toMatchObject({
      phase: "preparing",
      outcome: "pending",
    });
    const saved = JSON.parse(
      await readFile(join(g.directory, "intent", "comma.json"), "utf8")
    );
    expect(saved.sourceApp).toBeUndefined();
    g.setOutcome(true);
    if (resume === "setup") await g.maintenance.prepareForSetup(true, () => {});
    else expect(await g.maintenance.continuePending()).toBe(true);
    expect(g.requests.map((request) => request.requestId)).toEqual([saved.requestId]);
    expect(g.confirm).toHaveBeenCalledTimes(1);
  }
});

it("distinguishes an unreadable Comma record from an unavailable native receipt", async () => {
  const f = await fixture();
  await f.removeInstalledHost();
  await mkdir(join(f.directory, "intent"), { recursive: true });
  await writeFile(join(f.directory, "intent", "comma.json"), "invalid json");
  expect((await f.maintenance.state()).recordUnreadable).toBe(true);

  const g = await fixture();
  await g.maintenance.maintain({ action: "reinstall", dataPolicy: "preserve" });
  await rm(g.sourceApp, { recursive: true, force: true });
  // ENOENT on the staged helper can fall back to the installed reader.
  expect((await g.maintenance.state()).operation?.outcome).toBe("failed");
  await g.removeInstalledHost();
  const unknown = await g.maintenance.state();
  expect(unknown.recordUnreadable).toBeUndefined();
  expect(unknown.operation?.failureCode).toBe("outcome_unknown");
});

/** Stages each request's bundle in the Host directory, as `stageMaintenance` does. */
async function stageInHostDirectory(f: Awaited<ReturnType<typeof fixture>>) {
  f.staged.mockImplementation(async (requestId, _report, _artifact, consume) => {
    const sourceApp = join(
      f.config.directory,
      `.maintenance-${requestId}`,
      "Agent VMM Host.app"
    );
    await mkdir(join(sourceApp, "Contents", "Helpers"), { recursive: true });
    await writeFile(
      join(sourceApp, "Contents", "Helpers", "agent-vmm-lifecycle"),
      "staged"
    );
    const prepared = { sourceApp, targetReleaseId: publishedHost.release_id };
    await consume?.(prepared);
    return prepared;
  });
  await mkdir(join(f.config.directory, ".prepared"), { recursive: true });
  await writeFile(join(f.config.directory, ".prepared", "Host.zip.part"), "partial");
}
const maintenanceFiles = async (directory: string) =>
  (await readdir(directory)).filter(
    (name) =>
      name.startsWith(".maintenance-") ||
      name === ".prepared" ||
      name.startsWith(".Agent VMM Host.comma-update-")
  );

it("keeps one retained helper after settled maintenance, removes every bundle and the download cache, and reads the receipt without the Host", async () => {
  const f = await fixture();
  await stageInHostDirectory(f);
  await mkdir(join(f.config.directory, ".maintenance-old", "Agent VMM Host.app"), {
    recursive: true,
  });
  f.setOutcome(true);
  await f.maintenance.maintain({ action: "update", dataPolicy: "preserve" });
  await f.maintenance.maintain({ action: "reinstall", dataPolicy: "preserve" });
  expect(f.requests).toHaveLength(2);
  expect(await maintenanceFiles(f.config.directory)).toEqual([]);
  const saved = JSON.parse(
    await readFile(join(f.directory, "intent", "comma.json"), "utf8")
  );
  expect(saved).toMatchObject({
    requestId: f.requests[1]!.requestId,
    sourceApp: f.preparation.retainedApp,
  });
  // The receipt stays readable after the person removes the Host by hand.
  await f.removeInstalledHost();
  const state = await f.maintenance.state();
  expect(state.recordUnreadable).toBeUndefined();
  expect(state.operation).toMatchObject({
    requestId: saved.requestId,
    action: "reinstall",
    outcome: "succeeded",
  });
});

it("keeps the current bundle and download cache while a failed request can continue, and removes them once it settles", async () => {
  const f = await fixture();
  await stageInHostDirectory(f);
  await f.maintenance.maintain({ action: "update", dataPolicy: "preserve" });
  const requestId = f.requests[0]!.requestId as string;
  expect(await maintenanceFiles(f.config.directory)).toEqual(
    expect.arrayContaining([`.maintenance-${requestId}`, ".prepared"])
  );
  expect(
    await readFile(join(f.config.directory, ".prepared", "Host.zip.part"), "utf8")
  ).toBe("partial");
  f.setOutcome(true);
  await f.maintenance.resume(requestId);
  expect(f.requests.map((request) => request.requestId)).toEqual([
    requestId,
    requestId,
  ]);
  expect(await maintenanceFiles(f.config.directory)).toEqual([]);
});

it("uninstalls with the installed helper alone when it matches the published release, downloads nothing, and still reads the uninstall afterwards", async () => {
  const f = await fixture();
  f.setInstalledVersion({ contractVersion: 1, release_id: publishedHost.release_id });
  await mkdir(join(f.config.appPath, "Contents", "Helpers"), { recursive: true });
  await writeFile(f.config.lifecyclePath, "installed helper");
  f.setOutcome(true);
  await f.maintenance.maintain({ action: "uninstall", dataPolicy: "preserve" });
  expect(f.staged).not.toHaveBeenCalled();
  const retained = join(
    f.preparation.retainedApp,
    "Contents",
    "Helpers",
    "agent-vmm-lifecycle"
  );
  expect(await readFile(retained, "utf8")).toBe("installed helper");
  const maintain = f.run.mock.calls.find(([, args]) => args[0] === "host-maintain")!;
  expect(maintain[0]).toBe(retained);
  expect(JSON.parse(maintain[2]!)).not.toHaveProperty("sourceApp");
  expect(await readdir(f.config.directory)).not.toContain("Agent VMM Host.app");
  expect(await maintenanceFiles(f.config.directory)).toEqual([]);
  expect(await f.maintenance.state()).toMatchObject({
    installation: "not_installed",
    operation: { action: "uninstall", outcome: "succeeded", phase: "completed" },
  });
});

it("stages the published helper for uninstall when the installed helper is older, upgrades pending uninstalls, and never falls back offline", async () => {
  const f = await fixture();
  f.setInstalledVersion({ contractVersion: 1, release_id: "older-installed-release" });
  await mkdir(join(f.config.appPath, "Contents", "Helpers"), { recursive: true });
  await writeFile(f.config.lifecyclePath, "older installed helper");
  f.setOutcome(true);
  await f.maintenance.maintain({ action: "uninstall", dataPolicy: "preserve" });
  expect(f.staged).toHaveBeenCalledTimes(1);
  expect(f.staged.mock.calls[0]![2]).toEqual(publishedHost);

  // An unfinished uninstall persisted by an older Comma upgrades its artifact on continuePending.
  const g = await fixture();
  g.setInstalledVersion({ contractVersion: 1, release_id: "older-installed-release" });
  await mkdir(join(g.config.appPath, "Contents", "Helpers"), { recursive: true });
  await writeFile(g.config.lifecyclePath, "older installed helper");
  const pendingId = "11111111-1111-4111-8111-111111111111";
  await mkdir(join(g.directory, "intent"), { recursive: true });
  await writeFile(
    join(g.directory, "intent", "comma.json"),
    JSON.stringify({
      version: 2,
      requestId: pendingId,
      action: "uninstall",
      dataPolicy: "preserve",
      targetApp: g.config.appPath,
      artifact: { ...publishedHost, release_id: "older-published-release" },
      deadlineAt: 100_000,
    })
  );
  ownerReceipt(g, pendingId, "pending");
  g.receipts.get(pendingId)!.action = "uninstall";
  g.setOwner(pendingId);
  g.setOutcome(true);
  expect(await g.maintenance.continuePending()).toBe(true);
  expect(g.staged).toHaveBeenCalledTimes(1);
  expect(g.staged.mock.calls[0]![0]).toBe(pendingId);
  expect(g.staged.mock.calls[0]![2]).toEqual(publishedHost);
  expect(g.requests[0]).toMatchObject({ requestId: pendingId, action: "uninstall" });

  // Offline staging failure surfaces the error visibly and never falls back to the older installed helper.
  const h = await fixture();
  h.setInstalledVersion({ contractVersion: 1, release_id: "older-installed-release" });
  await mkdir(join(h.config.appPath, "Contents", "Helpers"), { recursive: true });
  await writeFile(h.config.lifecyclePath, "older installed helper");
  h.staged.mockRejectedValueOnce(new Error("network offline while downloading host"));
  const offlineState = await h.maintenance.maintain({
    action: "uninstall",
    dataPolicy: "preserve",
  });
  expect(h.requests).toHaveLength(0);
  expect(offlineState.operation).toMatchObject({
    action: "uninstall",
    phase: "preparing",
    outcome: "pending",
    problem: "network offline while downloading host",
  });
});

it("preempts a running maintenance task when clear (reset) is confirmed and records supersedesRequestId", async () => {
  const f = await fixture();
  let releaseFirst!: () => void;
  let firstStarted!: () => void;
  const started = new Promise<void>((resolve) => {
    firstStarted = resolve;
  });
  const baseRun = f.run.getMockImplementation()!;
  let firstRequestId: string | undefined;
  f.run.mockImplementation(async (file, args, stdin) => {
    if (args[0] === "host-maintain") {
      const req = JSON.parse(stdin!);
      if (!firstRequestId) {
        firstRequestId = req.requestId;
        await baseRun(file, args, stdin);
        firstStarted();
        await new Promise<void>((resolve) => {
          releaseFirst = resolve;
        });
        return JSON.stringify({
          contractVersion: 1,
          version: 1,
          requestId: req.requestId,
          action: req.action,
          dataPolicy: req.dataPolicy,
          stage: "stop",
          outcome: "pending",
          retryable: true,
        });
      }
    }
    return baseRun(file, args, stdin);
  });
  const stoppedPids: number[] = [];
  const maintenance = new LocalHostMaintenance(
    f.preparation,
    join(f.directory, "intent"),
    f.run,
    f.confirm,
    undefined,
    {
      find: async () => (firstRequestId ? [4242] : []),
      signal: (pid, sig) => {
        if (sig === "SIGTERM") {
          stoppedPids.push(pid);
          releaseFirst();
          return true;
        }
        return false;
      },
      sleep: async () => {},
    },
    { now: () => 1000, setTimer: () => () => {} }
  );
  const runningUpdate = maintenance.maintain({
    action: "update",
    dataPolicy: "preserve",
  });
  await started;
  f.setOutcome(true);
  const resetState = await maintenance.maintain({
    action: "reinstall",
    dataPolicy: "reset",
  });
  await runningUpdate;
  expect(stoppedPids).toContain(4242);
  expect(resetState.operation).toMatchObject({
    action: "reinstall",
    dataPolicy: "reset",
    outcome: "succeeded",
  });
  expect(f.requests[1]).toMatchObject({
    action: "reinstall",
    dataPolicy: "reset",
    supersedesRequestId: firstRequestId,
  });
});

it("tells its listeners once when an uninstall succeeds on a background retry", async () => {
  const f = await fixture();
  f.setInstalledVersion({ contractVersion: 1, release_id: publishedHost.release_id });
  await mkdir(join(f.config.appPath, "Contents", "Helpers"), { recursive: true });
  await writeFile(f.config.lifecyclePath, "installed helper");
  const settled = vi.fn();
  f.maintenance.onSettled(settled);
  expect(
    await f.maintenance.maintain({ action: "uninstall", dataPolicy: "preserve" })
  ).toMatchObject({ operation: { action: "uninstall", outcome: "failed" } });
  expect(settled).not.toHaveBeenCalled();
  expect(f.timers.size).toBe(1);
  f.setOutcome(true);
  // The retry timer runs exactly this continuation.
  expect(await f.maintenance.continuePending()).toBe(true);
  expect(settled).toHaveBeenCalledTimes(1);
  expect(settled.mock.calls[0]![0]).toMatchObject({
    installation: "not_installed",
    operation: { action: "uninstall", outcome: "succeeded" },
  });
  expect(f.timers.size).toBe(0);
  expect(await f.maintenance.continuePending()).toBe(false);
  await f.maintenance.state();
  expect(settled).toHaveBeenCalledTimes(1);
});

it("moves the helper of a request that an older Comma settled, then removes its bundle on an idle read", async () => {
  const f = await fixture();
  await stageInHostDirectory(f);
  f.setOutcome(true);
  // An older Comma kept the request's bundle after it settled.
  const retain = vi.spyOn(f.preparation, "retainHelper").mockResolvedValueOnce(false);
  await f.maintenance.maintain({ action: "update", dataPolicy: "preserve" });
  const requestId = f.requests[0]!.requestId as string;
  expect(await maintenanceFiles(f.config.directory)).toContain(
    `.maintenance-${requestId}`
  );
  retain.mockRestore();
  expect((await f.maintenance.state()).operation).toMatchObject({
    requestId,
    outcome: "succeeded",
  });
  expect(await maintenanceFiles(f.config.directory)).toEqual([]);
  expect(
    JSON.parse(await readFile(join(f.directory, "intent", "comma.json"), "utf8"))
      .sourceApp
  ).toBe(f.preparation.retainedApp);
});

it("removes the bundles of a reset that also removed Main's record, without writing the record again", async () => {
  const f = await fixture();
  await stageInHostDirectory(f);
  f.setOutcome(true);
  const record = join(f.directory, "intent", "comma.json");
  const native = f.run.getMockImplementation()!;
  // A data reset removes everything in the data directory except native's own journal.
  f.run.mockImplementation(async (file, args, stdin) => {
    const output = await native(file, args, stdin);
    if (args[0] === "host-maintain") await rm(record, { force: true });
    return output;
  });
  await f.maintenance.maintain({ action: "reinstall", dataPolicy: "reset" });
  expect(f.requests).toHaveLength(1);
  expect(await maintenanceFiles(f.config.directory)).toEqual([]);
  await expect(readFile(record)).rejects.toMatchObject({ code: "ENOENT" });
});

it.each([
  ["target_older_than_data", "reset"],
  ["host_start_failed", "reset"],
  ["host_start_failed", "setup"],
] as const)(
  "recovers from a settled %s refusal via %s without superseding it",
  async (failureCode, action) => {
    const f = await fixture();
    f.setFailureCode(failureCode);
    f.setRetryable(false);
    await f.maintenance.maintain({ action: "update", dataPolicy: "preserve" });
    f.setOutcome(true);
    const state =
      action === "setup"
        ? await f.maintenance.prepareForSetup(true, () => {})
        : await f.maintenance.maintain({ action: "reinstall", dataPolicy: "reset" });
    expect(f.requests).toHaveLength(2);
    expect(f.requests[1]).not.toHaveProperty("supersedesRequestId");
    expect(state?.operation?.outcome).toBe("succeeded");
  }
);

it("pauses an expired request without an owner receipt and continues the same ID", async () => {
  const f = await fixture();
  let finish!: () => void;
  let staged!: () => void;
  const started = new Promise<void>((resolve) => {
    staged = resolve;
  });
  f.staged.mockImplementationOnce(async () => {
    staged();
    await new Promise<void>((resolve) => {
      finish = resolve;
    });
    throw new Error("network offline");
  });
  const request = f.maintenance.maintain({
    action: "reinstall",
    dataPolicy: "preserve",
  });
  await started;
  f.advance(45 * 60_000);
  expect((await f.maintenance.state()).operation?.outcome).toBe("pending");
  finish();
  const state = await request;
  const id = state.operation!.requestId;
  expect((await f.maintenance.state()).operation).toMatchObject({
    requestId: id,
    outcome: "failed",
    failedPhase: "preparing",
  });
  expect(f.timers.size).toBe(0);
  f.setOutcome(true);
  expect((await f.maintenance.resume(id)).operation).toMatchObject({
    requestId: id,
    outcome: "succeeded",
  });
});

const externalId = "11111111-1111-4111-8111-111111111111";
const frozenId = "22222222-2222-4222-8222-222222222222";
type Fixture = Awaited<ReturnType<typeof fixture>>;

async function saveIntent(f: Fixture, requestId: string, supersedesRequestId?: string) {
  const path = join(f.directory, "intent", "comma.json");
  await mkdir(join(f.directory, "intent"), { recursive: true });
  const intent = {
    version: 2,
    requestId,
    action: "reinstall",
    dataPolicy: "preserve",
    targetApp: f.config.appPath,
    artifact: publishedHost,
    deadlineAt: 45 * 60_000 + 1000,
    ...(supersedesRequestId ? { supersedesRequestId } : {}),
  };
  await writeFile(path, JSON.stringify(intent));
  return intent;
}

function ownerReceipt(
  f: Fixture,
  requestId: string,
  outcome: NativeReceipt["outcome"]
) {
  f.receipts.set(requestId, {
    contractVersion: 1,
    version: 1,
    requestId,
    targetApp: f.config.appPath,
    action: "reinstall",
    dataPolicy: "preserve",
    stage: "restore",
    outcome,
    retryable: outcome === "pending",
  });
}

it("supersedes the exact active software request when the saved ID never reached native", async () => {
  const f = await fixture();
  await saveIntent(f, frozenId);
  ownerReceipt(f, externalId, "pending");
  f.setOwner(externalId);
  f.setOutcome(true);
  const state = await f.maintenance.maintain({
    action: "reinstall",
    dataPolicy: "reset",
  });
  expect(f.requests).toHaveLength(1);
  expect(f.requests[0]).toMatchObject({ supersedesRequestId: externalId });
  expect(state.operation?.outcome).toBe("succeeded");
});

it("discards an unsubmitted frozen supersession of a settled request and clears only its bundle", async () => {
  const f = await fixture();
  ownerReceipt(f, externalId, "succeeded");
  f.setOwner(externalId);
  await saveIntent(f, frozenId, externalId);
  const obsolete = `.maintenance-${frozenId}`;
  const other = `.maintenance-${externalId}`;
  await mkdir(join(f.config.directory, obsolete));
  await mkdir(join(f.config.directory, other));
  const state = await f.maintenance.state();
  expect(state.operation).toMatchObject({
    requestId: externalId,
    outcome: "succeeded",
    canResume: false,
  });
  expect(await maintenanceFiles(f.config.directory)).toEqual([other]);
  expect(await f.maintenance.continuePending()).toBe(false);
  expect((await f.maintenance.resume(frozenId)).operation?.requestId).toBe(externalId);
  expect(f.requests).toHaveLength(0);
  f.setOutcome(true);
  const next = await f.maintenance.maintain({
    action: "reinstall",
    dataPolicy: "reset",
  });
  expect(f.requests).toHaveLength(1);
  expect(f.requests[0]).not.toHaveProperty("supersedesRequestId");
  expect(next.operation?.outcome).toBe("succeeded");
});

it.each([
  ["maintenance_rejected", false, "maintenance_rejected"],
  ["maintenance_rejected", true, "outcome_unknown"],
  [undefined, false, "outcome_unknown"],
  ["owner_busy", true, undefined],
] as const)(
  "projects a %s failure with unreadable=%s as %s",
  async (code, unreadable, failureCode) => {
    const outcome = failureCode ? "failed" : "pending";
    const f = await fixture();
    const run = f.run.getMockImplementation()!;
    let rejected = false;
    f.run.mockImplementation(async (file, args, stdin) => {
      if (args[0] === "host-maintain") {
        rejected = true;
        throw new ComputeNodeCommandError(
          "Could not proceed https://example.test/path?token=secret",
          "command_failed",
          code ? { code, reason: "test" } : undefined
        );
      }
      if (args[0] === "maintenance-status" && rejected && unreadable)
        throw new Error("Invalid owner journal");
      return run(file, args, stdin);
    });
    const state = await f.maintenance.maintain({
      action: unreadable ? "uninstall" : "reinstall",
      dataPolicy: unreadable ? "preserve" : "reset",
    });
    expect(state.operation).toMatchObject({
      outcome,
      ...(outcome === "failed" ? { failedPhase: "preparing" } : {}),
      problem: "Could not proceed https://example.test/path",
    });
    expect(state.operation?.failureCode).toBe(failureCode);
    expect(state.forceRecoveryRecommended).toBe(failureCode ? true : undefined);
    expect(f.timers.size).toBe(outcome === "failed" ? 0 : 1);
    if (failureCode) {
      const restarted = f.newMain();
      expect((await restarted.state()).forceRecoveryRecommended).toBe(true);
      expect(await restarted.continuePending()).toBe(false);
      const original = state.operation!.requestId;
      f.run.mockClear();
      await restarted.resume(original);
      const call = f.run.mock.calls.find(
        ([, args]) => args[0] === "maintenance-status"
      );
      expect(JSON.parse(call?.[2] ?? "{}")).toEqual({ requestId: original });
    }
  }
);

it("uses owner state after a native supersession and suppresses updates when that state is busy or unreadable", async () => {
  const f = await fixture();
  await saveIntent(f, frozenId);
  ownerReceipt(f, frozenId, "superseded");
  ownerReceipt(f, externalId, "pending");
  f.setOwner(externalId);
  const state = await f.maintenance.state();
  expect(state.operation).toMatchObject({
    requestId: externalId,
    outcome: "pending",
    canResume: false,
  });
  expect(f.maintenance.canAutoUpdate(state)).toBe(false);
  expect(await f.maintenance.continuePending()).toBe(false);
  expect((await f.maintenance.resume(frozenId)).operation?.requestId).toBe(externalId);
  expect(f.requests).toHaveLength(0);
  const run = f.run.getMockImplementation()!;
  f.run.mockImplementation(async (file, args, stdin) => {
    if (args[0] === "maintenance-status" && !JSON.parse(stdin!).requestId)
      throw new Error("Owner journal unreadable");
    return run(file, args, stdin);
  });
  const unreadable = await f.maintenance.state();
  expect(unreadable.operation).toBeUndefined();
  expect(unreadable.recordUnreadable).toBeUndefined();
  expect(f.maintenance.canAutoUpdate(unreadable)).toBe(false);
  f.run.mockImplementation(run);
  f.setOwner(undefined);
  const idle = await f.maintenance.state();
  expect(idle.operation).toBeUndefined();
  expect(f.maintenance.canAutoUpdate(idle)).toBe(true);
});

it.each(["timer", "setup"] as const)(
  "fences a late %s continuation after the saved request changes",
  async (path) => {
    const f = await fixture();
    f.staged.mockRejectedValueOnce(new Error("network offline"));
    const old = await f.maintenance.maintain({
      action: "reinstall",
      dataPolicy: "preserve",
    });
    const lateTimer = [...f.timers][0]!;
    await saveIntent(f, externalId);
    const record = join(f.directory, "intent", "comma.json");
    if (path === "timer") {
      lateTimer();
      await f.maintenance.state();
      expect(f.requests).toHaveLength(0);
    } else {
      const run = f.run.getMockImplementation()!;
      let held = false;
      f.run.mockImplementation(async (file, args, stdin) => {
        if (
          args[0] === "maintenance-status" &&
          JSON.parse(stdin!).requestId === externalId
        ) {
          const competing = new DatabaseSync(
            join(f.directory, "intent", "comma.sqlite")
          );
          try {
            expect(() => competing.exec("BEGIN IMMEDIATE")).toThrow(/locked/);
            held = true;
          } finally {
            competing.close();
          }
        }
        return run(file, args, stdin);
      });
      f.setOutcome(true);
      await f.maintenance.prepareForSetup(false, () => {});
      expect(held).toBe(true);
      expect(f.requests.map((request) => request.requestId)).toEqual([externalId]);
    }
    expect(JSON.parse(await readFile(record, "utf8")).requestId).not.toBe(
      old.operation!.requestId
    );
  }
);

it("cancelling a native prompt preserves a pending reset rebind and leaves historical success untouched", async () => {
  const f = await setupFixture();
  f.setOutcome(true);
  await f.maintenance.maintain({ action: "reinstall", dataPolicy: "preserve" });
  const session = signedInSessionSnapshotSchema.parse({
    contractVersion: 1,
    authority: { authorityInstanceId: "main", kind: "electron_main" },
    cleanup: { revocation: "idle" },
    generation: 1,
    revision: 1,
    phase: "signed_in",
    principal: { userId: "account", email: "account@example.test" },
    session: {
      audience: "https://example.test",
      sessionId: "session",
      expiresAtEpochSeconds: 1900000000,
    },
  });
  const startup = vi.spyOn(f.maintenance, "continuePending");
  const account = new AccountComputeNodeService(
    {
      filePath: f.filePath,
      adapter: f.adapter,
      installAuthorization: f.owner,
      platform: "darwin",
      arch: "arm64",
      clock: { now: () => 1000, setTimer: () => () => {} },
    },
    session,
    undefined,
    f.maintenance
  );
  await startup.mock.results[0]?.value;
  await account.refresh();
  const capture = account as unknown as {
    pendingResetRebind?: { key: string; workspaceId: string; wasEnabled: boolean };
    settledMaintenanceId?: string;
  };
  const pending = { key: "prior", workspaceId: "old-workspace", wasEnabled: true };
  capture.pendingResetRebind = pending;
  const before = f.requests.length;
  f.run.mockClear();
  f.confirm.mockResolvedValueOnce(false);
  const cancelled = await account.maintainHost({
    action: "uninstall",
    dataPolicy: "reset",
  });
  expect(cancelled.operation?.outcome).toBe("succeeded");
  expect(f.requests).toHaveLength(before);
  expect(f.run).not.toHaveBeenCalled();
  expect(capture.pendingResetRebind).toBe(pending);
  expect(capture.settledMaintenanceId).toBeUndefined();
});

it.each(["registration-claim", "update"] as const)(
  "reads the latest %s service receipt without mistaking it for software maintenance",
  async (action) => {
    const f = await fixture();
    const busy = action === "update";
    const leftover = ".maintenance-orphan";
    await mkdir(join(f.config.directory, leftover));
    const run = f.run.getMockImplementation()!;
    f.run.mockImplementation(async (file, args, stdin) => {
      if (
        args[0] === "maintenance-status" &&
        !JSON.parse(stdin!).requestId &&
        !f.requests.length
      )
        return JSON.stringify({
          contractVersion: 1,
          version: 1,
          requestId: "legacy-service-42",
          action,
          kind: action,
          dataPolicy: "",
          targetApp: "",
          stage: "settled",
          outcome: busy ? "pending" : "succeeded",
          retryable: false,
        });
      return run(file, args, stdin);
    });
    const state = await f.maintenance.state();
    expect(state.operation).toBeUndefined();
    expect(state.recordUnreadable).toBeUndefined();
    expect(f.maintenance.canAutoUpdate(state)).toBe(!busy);
    expect(await maintenanceFiles(f.config.directory)).toEqual(busy ? [leftover] : []);
    f.setOutcome(true);
    await f.maintenance.automaticUpdate();
    expect(f.requests).toHaveLength(busy ? 0 : 1);
  }
);

it.each([
  { action: "reinstall", dataPolicy: "reset" },
  { action: "uninstall", dataPolicy: "preserve" },
] as const)(
  "requires a native confirmation for an unaccepted legacy $action/$dataPolicy request",
  async (input) => {
    const f = await fixture();
    const intent = await saveIntent(f, frozenId);
    const journal = join(f.directory, "intent", "comma.json");
    await writeFile(journal, JSON.stringify({ ...intent, ...input }));
    f.confirm.mockResolvedValue(false);
    expect(await f.maintenance.continuePending()).toBe(false);
    await f.maintenance.prepareForSetup(true, () => {});
    expect((await f.maintenance.resume(frozenId)).operation).toMatchObject({
      requestId: frozenId,
      outcome: "failed",
      failedPhase: "preparing",
      canResume: false,
    });
    expect(JSON.parse(await readFile(journal, "utf8")).deadlineAt).toBe(1000);
    expect(
      f.run.mock.calls.filter(([, args]) => args[0] === "host-maintain")
    ).toHaveLength(0);
    expect(f.staged).not.toHaveBeenCalled();
    expect(f.confirm).not.toHaveBeenCalled();
    await f.maintenance.maintain(input);
    expect(f.requests).toHaveLength(0);

    f.setOutcome(true);
    f.confirm.mockResolvedValueOnce(true);
    expect((await f.maintenance.maintain(input)).operation?.outcome).toBe("succeeded");
    expect(JSON.parse(await readFile(journal, "utf8"))).toHaveProperty(
      "nativeConfirmed",
      true
    );
    expect(f.requests[0]?.requestId).not.toBe(frozenId);
  }
);

it("continues a destructive legacy request that the native owner already accepted", async () => {
  const f = await fixture();
  const intent = await saveIntent(f, frozenId);
  const journal = join(f.directory, "intent", "comma.json");
  await writeFile(journal, JSON.stringify({ ...intent, dataPolicy: "reset" }));
  ownerReceipt(f, frozenId, "pending");
  f.receipts.get(frozenId)!.dataPolicy = "reset";
  f.setOwner(frozenId);
  f.setOutcome(true);
  expect(await f.maintenance.continuePending()).toBe(true);
  expect(f.requests[0]).toMatchObject({
    requestId: frozenId,
    confirmDataDeletion: true,
  });
  expect(f.confirm).not.toHaveBeenCalled();
});

it("shows and supersedes a native ID created by an external tool", async () => {
  const f = await fixture();
  const id = "local-tool-42";
  ownerReceipt(f, id, "pending");
  f.setOwner(id);
  expect((await f.maintenance.state()).operation).toMatchObject({
    requestId: id,
    outcome: "pending",
    canResume: false,
  });
  f.setOutcome(true);
  const completed = await f.maintenance.maintain({
    action: "reinstall",
    dataPolicy: "reset",
  });
  expect(completed.operation?.outcome).toBe("succeeded");
  expect(f.requests[0]?.supersedesRequestId).toBe(id);
  expect(f.findExecutor).toHaveBeenCalledWith(
    join(
      f.config.directory,
      `.maintenance-${id}`,
      "Agent VMM Host.app",
      "Contents",
      "Helpers",
      "agent-vmm-lifecycle"
    )
  );
  expect((await f.maintenance.state()).operation?.outcome).toBe("succeeded");
});

it("reads the installation on first cancellation without staging or writing an intent", async () => {
  const f = await fixture();
  f.confirm.mockResolvedValueOnce(false);
  expect(
    await f.maintenance.maintain({ action: "uninstall", dataPolicy: "preserve" })
  ).toMatchObject({
    installation: "installed",
    updateAvailable: true,
  });
  expect(f.requests).toHaveLength(0);
  expect(f.staged).not.toHaveBeenCalled();
  await expect(
    readFile(join(f.directory, "intent", "comma.json"))
  ).rejects.toMatchObject({
    code: "ENOENT",
  });
});

it("pauses a legacy reset if the accepted receipt disappears while staging", async () => {
  const f = await fixture();
  const intent = await saveIntent(f, frozenId);
  await writeFile(
    join(f.directory, "intent", "comma.json"),
    JSON.stringify({ ...intent, dataPolicy: "reset" })
  );
  ownerReceipt(f, frozenId, "pending");
  f.receipts.get(frozenId)!.dataPolicy = "reset";
  f.setOwner(frozenId);
  const stage = f.staged.getMockImplementation()!;
  f.staged.mockImplementationOnce(async (...args) => {
    f.receipts.delete(frozenId);
    f.setOwner(undefined);
    return stage(...args);
  });

  f.setOutcome(true);
  await f.maintenance.continuePending();
  expect(f.requests).toHaveLength(0);
  expect(f.timers.size).toBe(0);
  expect((await f.maintenance.state()).operation).toMatchObject({
    requestId: frozenId,
    outcome: "failed",
    canResume: false,
  });
});

it("accepts the force field only for a reset reinstall", () => {
  for (const [action, dataPolicy, force] of [
    ["update", "preserve", true],
    ["reinstall", "preserve", true],
    ["uninstall", "reset", true],
    ["uninstall", "preserve", false],
  ]) {
    expect(
      hostMaintenanceInputSchema.safeParse({ action, dataPolicy, force }).success
    ).toBe(false);
  }
  expect(
    hostMaintenanceInputSchema.parse({
      action: "reinstall",
      dataPolicy: "reset",
      force: true,
    }).force
  ).toBe(true);
});

it("does not recommend force for preparation failure, window expiry or an unreadable installation alone", async () => {
  const f = await fixture();
  f.staged.mockRejectedValue(new Error("Download failed"));
  const failed = await f.maintenance.maintain({
    action: "reinstall",
    dataPolicy: "reset",
  });
  expect(failed.operation?.failureCode).toBe("prepare_failed");
  expect(failed.forceRecoveryRecommended).toBeUndefined();
  expect(f.requests).toHaveLength(0);
  f.advance(45 * 60_000);
  expect(await f.newMain().state()).toMatchObject({
    operation: { outcome: "failed", failureCode: "prepare_failed" },
  });
  expect((await f.newMain().state()).forceRecoveryRecommended).toBeUndefined();

  const g = await fixture();
  g.run.mockRejectedValue(new Error("Cannot read installation"));
  const unreadable = await g.maintenance.state();
  expect(unreadable.installation).toBe("unreadable");
  expect(unreadable.forceRecoveryRecommended).toBeUndefined();
});

it("isolates a damaged Comma record only after native confirmation and while holding the shared lock", async () => {
  const f = await fixture();
  const directory = join(f.directory, "intent");
  const journal = join(directory, "comma.json");
  const quarantine = join(directory, "comma.unreadable.json");
  await mkdir(directory, { recursive: true });
  await writeFile(journal, "damaged local record", { mode: 0o644 });
  await writeFile(quarantine, "older damaged record", { mode: 0o600 });
  const input = { action: "reinstall", dataPolicy: "reset", force: true } as const;
  expect((await f.maintenance.state()).recordUnreadable).toBe(true);
  await expect(f.maintenance.continuePending()).rejects.toThrow("unreadable");
  f.confirm.mockResolvedValueOnce(false);
  await f.maintenance.maintain(input);
  expect(f.confirm).toHaveBeenCalledWith(input);
  expect(await readFile(journal, "utf8")).toBe("damaged local record");
  expect(await readFile(quarantine, "utf8")).toBe("older damaged record");
  expect(f.requests).toHaveLength(0);

  const lock = new DatabaseSync(join(directory, "comma.sqlite"));
  try {
    lock.exec("BEGIN IMMEDIATE");
    await expect(f.maintenance.maintain(input)).rejects.toThrow(/locked/);
    expect(await readFile(journal, "utf8")).toBe("damaged local record");
    expect(f.findExecutor).not.toHaveBeenCalled();
  } finally {
    lock.close();
  }

  f.setOutcome(true);
  const result = await f.maintenance.maintain(input);
  expect(await readFile(quarantine, "utf8")).toBe("damaged local record");
  expect((await stat(quarantine)).mode & 0o777).toBe(0o600);
  await expect(readFile(journal, "utf8")).rejects.toMatchObject({ code: "ENOENT" });
  expect(f.requests[0]).toMatchObject({ ...input, confirmDataDeletion: true });
  expect(result.operation?.outcome).toBe("succeeded");
});

it("fences an old Main's stale reset write and finishes the same force request after restart", async () => {
  const f = await fixture();
  const directory = join(f.directory, "intent");
  const journal = join(directory, "comma.json");
  const oldIntent = {
    ...(await saveIntent(f, frozenId)),
    action: "reinstall",
    dataPolicy: "reset",
  };
  await writeFile(journal, JSON.stringify(oldIntent));
  // An old flavor takes this snapshot before it owns comma.sqlite.
  const stale = await readFile(journal, "utf8");
  ownerReceipt(f, frozenId, "succeeded");
  f.setOwner(frozenId);

  const disposal = {
    currentDisposalRequest: vi.fn(async () => "dispose-1"),
    supersedeAfterHostReset: vi.fn(async () => undefined),
  };
  const first = f.newMain(disposal);
  const pending = await first.maintain({
    action: "reinstall",
    dataPolicy: "reset",
    force: true,
  });
  const forceId = pending.operation!.requestId;
  expect(f.requests[0]).toMatchObject({
    requestId: forceId,
    force: true,
    supersedesRequestId: frozenId,
  });
  expect(pending.operation?.outcome).toBe("failed");
  expect(await readFile(join(directory, "comma.force.json"), "utf8")).toContain(
    forceId
  );
  const legacyLock = new DatabaseSync(join(directory, "comma.sqlite"));
  try {
    legacyLock.exec("BEGIN IMMEDIATE");
    await writeFile(journal, stale);
    await expect(
      f.run(f.config.lifecyclePath, ["host-maintain"], JSON.stringify(oldIntent))
    ).rejects.toMatchObject({ native: { code: "maintenance_rejected" } });
  } finally {
    legacyLock.close();
  }
  expect(f.effects).toEqual([forceId]);

  const restarted = f.newMain(disposal);
  const rebind = vi.fn();
  restarted.onHostReset(rebind);
  f.setOutcome(true);
  expect(await restarted.continuePending()).toBe(true);
  expect(f.requests.map(({ requestId }) => requestId)).toEqual([
    forceId,
    frozenId,
    forceId,
  ]);
  expect(f.effects).toEqual([forceId]);
  expect(await restarted.state()).toMatchObject({
    operation: { requestId: forceId, outcome: "succeeded" },
  });
  expect(disposal.supersedeAfterHostReset).toHaveBeenCalledExactlyOnceWith(
    "dispose-1",
    forceId
  );
  expect(rebind).toHaveBeenCalledTimes(1);
});

it("treats an unfinished registration claim as nonexclusive for automatic software updates", async () => {
  const f = await fixture();
  const run = f.run.getMockImplementation()!;
  f.run.mockImplementation((file, args, stdin) =>
    args[0] === "maintenance-status" && !JSON.parse(stdin ?? "{}").requestId
      ? Promise.resolve(
          JSON.stringify({
            contractVersion: 1,
            requestId: "registration",
            action: "registration-claim",
            outcome: "pending",
          })
        )
      : run(file, args, stdin)
  );
  const state = await f.maintenance.state();
  expect(state.operation).toBeUndefined();
  expect(f.maintenance.canAutoUpdate(state)).toBe(true);
});

it("retains the confirmed force ID when an old flavor writes before native admission", async () => {
  const f = await fixture();
  const stage = f.staged.getMockImplementation()!;
  f.staged.mockRejectedValueOnce(new Error("Preparation interrupted"));
  const state = await f.maintenance.maintain({
    action: "reinstall",
    dataPolicy: "reset",
    force: true,
  });
  const forceId = state.operation!.requestId;
  expect(f.requests).toHaveLength(0);
  const old = await saveIntent(f, frozenId);
  await writeFile(
    join(f.directory, "intent", "comma.json"),
    JSON.stringify({ ...old, dataPolicy: "reset" })
  );

  f.staged.mockImplementation(stage);
  f.setOutcome(true);
  const restarted = f.newMain();
  expect(await restarted.continuePending()).toBe(true);
  expect(f.requests).toHaveLength(1);
  expect(f.requests[0]).toMatchObject({ requestId: forceId, force: true });
  expect((await restarted.state()).operation?.requestId).toBe(forceId);
});

it("consumes a committed force reset after a Main restart without dispatching it again", async () => {
  const f = await fixture();
  f.setOutcome(true);
  f.maintenance.onHostReset(async () => {
    throw new Error("Could not save the reset binding");
  });
  await expect(
    f.maintenance.maintain({ action: "reinstall", dataPolicy: "reset", force: true })
  ).rejects.toThrow("Could not save the reset binding");
  const requestId = f.requests[0]!.requestId;
  const restarted = f.newMain();
  const reset = vi.fn();
  restarted.onHostReset(reset);
  expect(await restarted.continuePending()).toBe(true);
  expect(f.requests).toHaveLength(1);
  expect(reset).toHaveBeenCalledTimes(1);
  expect((await restarted.state()).operation).toMatchObject({
    requestId,
    outcome: "succeeded",
  });
  expect(await restarted.continuePending()).toBe(false);
});

it("only continues force recovery with this client's saved confirmation", async () => {
  const f = await fixture();
  f.receipts.set(externalId, {
    contractVersion: 1,
    version: 1,
    requestId: externalId,
    targetApp: f.config.appPath,
    targetReleaseId: publishedHost.release_id,
    action: "reinstall",
    dataPolicy: "reset",
    force: true,
    stage: "stop",
    outcome: "pending",
    retryable: true,
  });
  f.setOwner(externalId);

  expect(await f.maintenance.continuePending()).toBe(false);
  expect((await f.maintenance.state()).operation).toMatchObject({
    requestId: externalId,
    outcome: "pending",
    canResume: false,
  });
  expect(f.confirm).not.toHaveBeenCalled();
  expect(f.requests).toHaveLength(0);
  await expect(
    readFile(join(f.directory, "intent", "comma.force.json"))
  ).rejects.toMatchObject({ code: "ENOENT" });
});

it.each([false, true])(
  "a completed force fences a receipt-less regular reset after a failed force attempt and late rewrite=%s",
  async (lateWrite) => {
    const f = await fixture();
    const journal = join(f.directory, "intent", "comma.json");
    const reset = { action: "reinstall", dataPolicy: "reset" } as const;
    f.damageOwner();
    const regular = await f.maintenance.maintain(reset);
    expect(regular.forceRecoveryRecommended).toBe(true);
    const predecessor = regular.operation!.requestId;
    const stale = await readFile(journal, "utf8");
    f.rejectForce(true);
    const rejectedForce = await f.maintenance.maintain({ ...reset, force: true });
    expect(rejectedForce.operation?.failureCode).toBe("outcome_unknown");
    f.rejectForce(false);
    f.setOutcome(true);
    const force = await f.maintenance.maintain({ ...reset, force: true });
    const forceId = force.operation!.requestId;
    expect(forceId).not.toBe(rejectedForce.operation?.requestId);
    expect(f.fences.get(predecessor)).toBe(forceId);
    expect(f.receipts.has(predecessor)).toBe(false);
    await expect(readFile(journal)).rejects.toMatchObject({ code: "ENOENT" });

    if (lateWrite) {
      const lock = new DatabaseSync(join(f.directory, "intent", "comma.sqlite"));
      try {
        lock.exec("BEGIN IMMEDIATE");
        await writeFile(journal, stale);
      } finally {
        lock.close();
      }
      await expect(
        f.run(
          f.config.lifecyclePath,
          ["maintenance-status"],
          JSON.stringify({
            requestId: predecessor,
          })
        )
      ).rejects.toThrow("accepted maintenance receipt is unavailable");
    }

    const restarted = f.newMain();
    const onReset = vi.fn();
    restarted.onHostReset(onReset);
    const current = await restarted.state();
    expect(current.operation).toMatchObject({
      requestId: forceId,
      outcome: "succeeded",
      canResume: false,
    });
    expect(current.forceRecoveryRecommended).toBeUndefined();
    expect(restarted.canAutoUpdate(current)).toBe(true);
    expect(await restarted.continuePending()).toBe(false);
    await expect(restarted.resume(predecessor)).rejects.toThrow(
      "confirmation is unavailable"
    );
    expect(f.effects).toEqual([forceId]);
    expect(f.requests).toHaveLength(3);
    expect(onReset).not.toHaveBeenCalled();

    await saveIntent(f, externalId);
    const unrelated = f.newMain();
    expect((await unrelated.state()).operation?.requestId).toBe(externalId);
    expect(await unrelated.continuePending()).toBe(true);
    expect(f.effects).toEqual([forceId, externalId]);
  }
);

it.each([
  ["update", "preserve"],
  ["reinstall", "reset"],
] as const)(
  "a failed status read during %s backoff leaves its retry armed",
  async (action, dataPolicy) => {
    const f = await fixture();
    const state = await f.maintenance.maintain({ action, dataPolicy });
    const run = f.run.getMockImplementation()!;
    f.run.mockImplementation((file, args, stdin) =>
      args[0] === "maintenance-status"
        ? Promise.reject(new Error("Command timed out."))
        : run(file, args, stdin)
    );
    const blip = await f.maintenance.state();
    expect(blip.operation?.failureCode).toBe("outcome_unknown");
    expect(blip.forceRecoveryRecommended).toBeUndefined();
    expect(f.timers.size).toBe(1);
    f.run.mockImplementation(run);
    f.setOutcome(true);
    expect(await f.maintenance.continuePending()).toBe(true);
    expect((await f.maintenance.state()).operation).toMatchObject({
      requestId: state.operation!.requestId,
      outcome: "succeeded",
    });
  }
);

it("settles a regular reset even if a reset listener fails", async () => {
  const f = await fixture();
  f.setOutcome(true);
  f.maintenance.onHostReset(async () => {
    throw new Error("Reset listener failed");
  });
  const rebind = vi.fn();
  const settled = vi.fn();
  f.maintenance.onHostReset(rebind);
  f.maintenance.onSettled(settled);
  const state = await f.maintenance.maintain({
    action: "reinstall",
    dataPolicy: "reset",
  });
  expect(state.operation?.outcome).toBe("succeeded");
  expect(rebind).toHaveBeenCalledTimes(1);
  expect(settled).toHaveBeenCalledExactlyOnceWith(state);
});

it("clears the original failure while the same confirmed request is preparing on Continue", async () => {
  const f = await fixture();
  const run = f.run.getMockImplementation()!;
  let reject = true;
  f.run.mockImplementation((file, args, stdin) =>
    args[0] === "host-maintain" && reject
      ? Promise.reject(
          new ComputeNodeCommandError("Rejected.", "command_failed", {
            code: "maintenance_rejected",
            reason: "active_request",
          })
        )
      : run(file, args, stdin)
  );
  const failed = await f.maintenance.maintain({
    action: "reinstall",
    dataPolicy: "reset",
  });
  expect(failed.operation?.failureCode).toBe("maintenance_rejected");
  const requestId = failed.operation!.requestId;
  reject = false;
  const stage = f.staged.getMockImplementation()!;
  f.staged.mockImplementationOnce(async (...args) => {
    const during = await f.maintenance.state();
    expect(during.operation).toMatchObject({ requestId, outcome: "pending" });
    expect(during.operation?.failureCode).toBeUndefined();
    return stage(...args);
  });
  f.setOutcome(true);
  expect((await f.maintenance.resume(requestId)).operation).toMatchObject({
    requestId,
    outcome: "succeeded",
  });
});

it("reports a damaged Comma record alongside the native historical result", async () => {
  const f = await fixture();
  ownerReceipt(f, externalId, "succeeded");
  f.setOwner(externalId);
  const intentPath = join(f.directory, "intent");
  await mkdir(intentPath);
  await writeFile(join(intentPath, "comma.json"), "damaged local record");
  expect(await f.maintenance.state()).toMatchObject({
    recordUnreadable: true,
    operation: { requestId: externalId, outcome: "succeeded", canResume: false },
  });
});

it("requires native confirmation with a damaged completed-force cache and rewrites it on success", async () => {
  const f = await fixture();
  const force = { action: "reinstall", dataPolicy: "reset", force: true } as const;
  const cache = join(f.directory, "intent", "comma.force-completed.json");
  f.setOutcome(true);
  const first = await f.maintenance.maintain(force);
  await writeFile(cache, "");

  const restarted = f.newMain();
  f.confirm.mockResolvedValueOnce(false);
  await restarted.maintain(force);
  expect(f.requests).toHaveLength(1);
  expect(await readFile(cache, "utf8")).toBe("");

  const second = await restarted.maintain(force);
  expect(second.operation?.outcome).toBe("succeeded");
  expect(f.confirm).toHaveBeenCalledTimes(3);
  expect(f.requests).toHaveLength(2);
  expect(JSON.parse(await readFile(cache, "utf8"))).toEqual({
    requestId: second.operation?.requestId,
    supersededRequestIds: [first.operation?.requestId],
  });
});

it("allows manual and automatic maintenance with a damaged completed-force cache", async () => {
  const f = await fixture();
  f.setOutcome(true);
  await f.maintenance.maintain({
    action: "reinstall",
    dataPolicy: "reset",
    force: true,
  });
  await writeFile(join(f.directory, "intent", "comma.force-completed.json"), "");

  const restarted = f.newMain();
  const state = await restarted.state();
  expect(state.recordUnreadable).toBeUndefined();
  expect(restarted.canAutoUpdate(state)).toBe(true);
  const update = { action: "update", dataPolicy: "preserve" } as const;
  const reset = { action: "reinstall", dataPolicy: "reset" } as const;
  expect((await restarted.maintain(update)).operation?.outcome).toBe("succeeded");
  expect((await restarted.automaticUpdate()).operation?.outcome).toBe("succeeded");
  expect((await restarted.maintain(reset)).operation?.outcome).toBe("succeeded");
  expect(f.requests.slice(1)).toMatchObject([update, update, reset]);
});

it("finishes force recovery when the completed-force cache is damaged during staging", async () => {
  const f = await fixture();
  const force = { action: "reinstall", dataPolicy: "reset", force: true } as const;
  const directory = join(f.directory, "intent");
  const cache = join(directory, "comma.force-completed.json");
  f.setOutcome(true);
  const first = await f.maintenance.maintain(force);
  const stage = f.staged.getMockImplementation()!;
  f.staged.mockImplementationOnce(async (...args) => {
    await writeFile(cache, "");
    return stage(...args);
  });
  const reset = vi.fn();
  f.maintenance.onHostReset(reset);

  const second = await f.maintenance.maintain(force);
  expect(second.operation?.outcome).toBe("succeeded");
  expect(reset).toHaveBeenCalledTimes(1);
  expect(await readdir(directory)).not.toContain("comma.force.json");
  expect(JSON.parse(await readFile(cache, "utf8"))).toEqual({
    requestId: second.operation?.requestId,
    supersededRequestIds: [first.operation?.requestId],
  });

  const restarted = f.newMain();
  const resetAgain = vi.fn();
  restarted.onHostReset(resetAgain);
  expect(await restarted.continuePending()).toBe(false);
  expect(resetAgain).not.toHaveBeenCalled();
  expect(f.requests).toHaveLength(2);
});

it("ignores the earliest superseded reset after seventeen completed force recoveries", async () => {
  const f = await fixture();
  const directory = join(f.directory, "intent");
  const journal = join(directory, "comma.json");
  const force = { action: "reinstall", dataPolicy: "reset", force: true } as const;
  const predecessors = Array.from(
    { length: 17 },
    (_, index) => `11111111-1111-4111-8111-${String(index + 1).padStart(12, "0")}`
  );
  const forceIds: string[] = [];
  let oldestRecord = "";
  f.setOutcome(true);
  for (const predecessor of predecessors) {
    const intent = await saveIntent(f, predecessor);
    const record = JSON.stringify({
      ...intent,
      dataPolicy: "reset",
      nativeConfirmed: true,
    });
    if (predecessor === predecessors[0]) oldestRecord = record;
    await writeFile(journal, record);
    const { operation } = await f.maintenance.maintain(force);
    expect(operation?.outcome).toBe("succeeded");
    forceIds.push(operation!.requestId);
    expect(f.fences.get(predecessor)).toBe(operation!.requestId);
    expect(f.receipts.has(predecessor)).toBe(false);
  }
  expect(
    JSON.parse(await readFile(join(directory, "comma.force-completed.json"), "utf8"))
  ).toEqual({
    requestId: forceIds.at(-1),
    supersededRequestIds: predecessors,
  });

  const lock = new DatabaseSync(join(directory, "comma.sqlite"));
  try {
    lock.exec("BEGIN IMMEDIATE");
    await writeFile(journal, oldestRecord);
  } finally {
    lock.close();
  }
  await expect(
    f.run(
      f.config.lifecyclePath,
      ["maintenance-status"],
      JSON.stringify({ requestId: predecessors[0] })
    )
  ).rejects.toThrow("accepted maintenance receipt is unavailable");
  const restarted = f.newMain();
  const state = await restarted.state();
  expect(state.operation).toMatchObject({
    requestId: forceIds.at(-1),
    outcome: "succeeded",
    canResume: false,
  });
  expect(state.forceRecoveryRecommended).toBeUndefined();
  expect(await restarted.continuePending()).toBe(false);
  await expect(restarted.resume(predecessors[0]!)).rejects.toThrow(
    "confirmation is unavailable"
  );
  expect(f.requests).toHaveLength(17);
  expect(f.effects).toEqual(forceIds);

  await saveIntent(f, externalId);
  expect(await restarted.continuePending()).toBe(true);
  expect(f.effects).toEqual([...forceIds, externalId]);
});
