import { COALESCE_MS, HostError } from "@comma/core-kernel";
import { CoreClient, topicKey, type Topic } from "@comma/core-kernel/client";
import { Duration, Effect } from "effect";
import { describe, expect, it } from "vitest";
import type { DriveFileVersion, DriveValue } from "../src/contract.ts";
import {
  DRIVE_ENROLL_RETRY_MS,
  DRIVE_ENROLL_STEADY_RETRY_MS,
  DRIVE_POLL_MS,
  DRIVE_REFRESH_MS,
  DRIVE_SETTLE_MS,
  DRIVE_VERIFY_MAX_REQUESTS,
  HOSTED_SPACE,
} from "../src/drive/index.ts";
import { SYSTEM_SPACE } from "../src/drive/system-files.ts";
import { TASK_FILES_SPACE } from "../src/drive/task-files.ts";
import {
  FakeHost,
  FakeLocalDrive,
  inProcessOpener,
  json,
  signedIn,
  startTestCore,
} from "../src/testing/index.ts";

const file = FakeLocalDrive.file;
const WORKSPACES = "/v1/comma/workspaces";
const SYSTEM = "/v1/comma/groups/grp_w1/system-files";
const STATUS = "/v1/comma/me/synchronicity/status";
const DEVICE = "/v1/comma/me/synchronicity/devices/current";

function setup(drive: FakeLocalDrive | null = new FakeLocalDrive()) {
  const host = new FakeHost();
  /** The memory file's hash on the server. */
  const memory = { hash: "h1" };
  if (drive) host.localDrive = drive;
  host.api.on("GET", WORKSPACES, {
    data: [{ id: "w1", group_id: "grp_w1", name: "One" }],
  });
  host.api.on("GET", "/v1/comma/workspaces/w1/skills", {
    data: [{ skill_id: "sk1", name: "Write/notes", location: "x" }],
  });
  host.api.on("GET", SYSTEM, (request) =>
    json(
      200,
      request.path.includes("memory")
        ? {
            files: [
              { path: "/memory/index.md", size: 4, hash: memory.hash, modified_at: 10 },
            ],
            next_cursor: null,
          }
        : request.path.includes("Comma")
          ? {
              files: [
                { path: "/Comma/Notebook.md", size: 11, hash: "n1", modified_at: 10 },
              ],
              next_cursor: null,
            }
          : { files: [], next_cursor: null }
    )
  );
  host.api.on("GET", `${SYSTEM}/instructions`, { content: "Be kind." });
  // A node named by a zone already: no enrollment unless a test says so.
  if (drive) {
    drive.domain = "w1.sync.test";
    drive.origins = ["here", "there"];
  }
  const core = startTestCore(host);
  const client = new CoreClient(inProcessOpener(core, host), {
    schedule: () => undefined,
  });
  core.observeSession(signedIn());
  let value: DriveValue | undefined;
  const topic: Topic = { topic: "drive" };
  const watch = () =>
    client.subscribe(
      topic,
      (v) => (value = v as DriveValue),
      () => undefined
    );
  const settle = (ms = 0) =>
    host.time!.pass(ms + COALESCE_MS + 10, ms >= 10_000 ? 1_000 : 10);
  void topicKey;
  return {
    core,
    host,
    memory,
    drive: drive!,
    client,
    watch,
    settle,
    value: () => value!,
    paths: (space?: string) =>
      value!.files
        .filter((f) => space === undefined || f.spaceId === space)
        .map((f) => (f.folderPath ? `${f.folderPath}/${f.name}` : f.name)),
  };
}

describe("Drive on a device with a node", () => {
  it("waits for the node to start, then lists its spaces, files and devices", async () => {
    const t = setup();
    t.drive.status = "starting";
    t.drive.put("drive", [file("a.txt", 1), file("docs/b.md", 2, { origin: "there" })]);
    t.drive.put("photos", [], "Photos", {
      sourcePath: "",
      replica: true,
      checkoutPath: "",
    });
    t.watch();
    await t.settle();
    expect(t.value().node).toEqual({ status: "starting" });
    t.drive.status = "ready";
    await t.settle(DRIVE_POLL_MS);
    expect(t.value().node).toEqual({ status: "ready" });
    expect(
      t.value().spaces.map((s) => [s.id, s.name, s.protected ?? false, s.synced])
    ).toEqual([
      ["drive", "Drive", true, true],
      ["photos", "Photos", false, false],
      [SYSTEM_SPACE, "", false, undefined],
    ]);
    expect(t.paths("drive")).toEqual(["a.txt", "docs/b.md"]);
    expect(t.value().devices.map((d) => [d.id, d.current, d.label])).toEqual([
      ["here", true, "This test"],
      ["there", false, "there"],
    ]);
    // The workspace's System Files, beside the node's spaces.
    expect(t.paths(SYSTEM_SPACE)).toEqual([
      "memory/index.md",
      "Comma/Notebook.md",
      "Skills/Write-notes.md",
      "Instructions.md",
    ]);
    // Memory files and the instructions are written; Comma's notebook and the skills are read-only.
    expect(
      t
        .value()
        .files.filter((f) => f.spaceId === SYSTEM_SPACE && f.writable)
        .map((f) => f.name)
    ).toEqual(["index.md", "Instructions.md"]);
  });

  it("enrolls a node named by its key once with active workspace_id, and lists it under its zone", async () => {
    const t = setup();
    t.drive.domain = "";
    t.drive.origin = "key:abc";
    t.drive.origins = ["key:abc"];
    t.host.api.on("GET", STATUS, {
      status: "ready",
      configured: true,
      provisioned: true,
    });
    t.host.api.on("PUT", DEVICE, { domain: "w1.sync.test" });
    t.drive.put("drive", []);
    t.watch();
    await t.settle();
    expect(t.drive.ran).toContainEqual(["setDomain", { domain: "w1.sync.test" }]);
    expect(t.value().originDeviceId).toBe("here@w1.sync.test");
    expect(t.host.api.seen("GET", STATUS)[0]?.path).toBe(`${STATUS}?workspace_id=w1`);
    expect(t.host.api.seen("PUT", DEVICE)[0]?.body).toMatchObject({
      nk: "abc",
      workspace_id: "w1",
    });
    await t.settle(DRIVE_REFRESH_MS);
    expect(t.host.api.seen("PUT", DEVICE)).toHaveLength(1);
  });

  it("auto-enrolls desktop node in the background after workspaces load without opening Drive page or listing files", async () => {
    const t = setup();
    t.drive.status = "starting";
    t.drive.domain = "";
    t.drive.origin = "key:bg123";
    t.drive.origins = ["key:bg123"];
    t.host.api.on("GET", STATUS, {
      status: "ready",
      configured: true,
      provisioned: true,
    });
    t.host.api.on("PUT", DEVICE, { domain: "w1.sync.test" });
    // Load workspaces without ever subscribing to the `drive` topic.
    t.client.subscribe(
      { topic: "workspaces" },
      () => undefined,
      () => undefined
    );
    await t.settle();
    expect(t.host.api.seen("GET", STATUS)).toHaveLength(0);
    // Node finishes starting in background -> onChange triggers auto-enrollment.
    t.drive.status = "ready";
    t.drive.change();
    await t.settle();
    expect(t.host.api.seen("GET", STATUS)).toHaveLength(1);
    expect(t.host.api.seen("GET", STATUS)[0]?.path).toBe(`${STATUS}?workspace_id=w1`);
    expect(t.host.api.seen("PUT", DEVICE)).toHaveLength(1);
    expect(t.host.api.seen("PUT", DEVICE)[0]?.body).toMatchObject({
      nk: "bg123",
      workspace_id: "w1",
    });
    expect(t.drive.ran).toContainEqual(["setDomain", { domain: "w1.sync.test" }]);
    expect(t.drive.pages).toBe(0);
  });

  it("retries enrollment with bounded exponential backoff on 503 and provisioning, and stops on 403 until drive.refresh", async () => {
    const t = setup();
    t.drive.domain = "";
    t.drive.origin = "key:retry1";
    t.drive.origins = ["key:retry1"];
    let calls = 0;
    t.host.api.on("GET", STATUS, () => {
      calls += 1;
      if (calls === 1) return json(503, { error: "unavailable" });
      if (calls === 2) return json(200, { status: "provisioning" });
      return json(200, { status: "ready" });
    });
    t.host.api.on("PUT", DEVICE, { domain: "w1.sync.test" });
    t.drive.put("drive", []);
    t.watch();
    await t.settle();
    expect(t.host.api.seen("GET", STATUS)).toHaveLength(1);
    expect(t.host.api.seen("PUT", DEVICE)).toHaveLength(0);
    // First retry after 5s -> provisioning
    await t.settle(DRIVE_ENROLL_RETRY_MS[0]);
    expect(t.host.api.seen("GET", STATUS)).toHaveLength(2);
    expect(t.host.api.seen("PUT", DEVICE)).toHaveLength(0);
    // Second retry after 15s -> ready -> enrolled
    await t.settle(DRIVE_ENROLL_RETRY_MS[1]);
    expect(t.host.api.seen("GET", STATUS)).toHaveLength(3);
    expect(t.host.api.seen("PUT", DEVICE)).toHaveLength(1);
    expect(t.drive.ran).toContainEqual(["setDomain", { domain: "w1.sync.test" }]);

    // Non-retryable 403 stops auto-retry until explicit drive.refresh.
    const t2 = setup();
    t2.drive.domain = "";
    t2.drive.origin = "key:forbid";
    t2.drive.origins = ["key:forbid"];
    let c2 = 0;
    t2.host.api.on("GET", STATUS, () => {
      c2 += 1;
      return c2 === 1
        ? json(403, { error: "forbidden" })
        : json(200, { status: "ready" });
    });
    t2.host.api.on("PUT", DEVICE, { domain: "w1.sync.test" });
    t2.drive.put("drive", []);
    t2.watch();
    await t2.settle();
    expect(t2.host.api.seen("GET", STATUS)).toHaveLength(1);
    await t2.settle(DRIVE_ENROLL_RETRY_MS[0] + DRIVE_ENROLL_RETRY_MS[1]);
    expect(t2.host.api.seen("GET", STATUS)).toHaveLength(1);
    await t2.client.call("drive.refresh", {});
    await t2.settle();
    expect(t2.host.api.seen("GET", STATUS)).toHaveLength(2);
    expect(t2.host.api.seen("PUT", DEVICE)).toHaveLength(1);
  });

  it("issues zero background enrollment requests when host.localDrive is absent (web/mobile)", async () => {
    const t = setup(null);
    t.client.subscribe(
      { topic: "workspaces" },
      () => undefined,
      () => undefined
    );
    await t.settle();
    expect(t.host.api.seen("GET", STATUS)).toHaveLength(0);
    expect(t.host.api.seen("PUT", DEVICE)).toHaveLength(0);
  });

  it("re-checks enrollment if node.onChange fires while an initial starting state read is in flight", async () => {
    const t = setup();
    t.drive.status = "starting";
    t.drive.domain = "";
    t.drive.origin = "key:race1";
    t.drive.origins = ["key:race1"];
    let intercepted = false;
    const origState = t.drive.state;
    Object.defineProperty(t.drive, "state", {
      get: () => {
        if (!intercepted) {
          intercepted = true;
          return Effect.suspend(() => {
            // Simulate concurrent transition to ready + onChange while initial read returns starting.
            t.drive.status = "ready";
            t.drive.change();
            return Effect.succeed({
              defaultSpace: "drive",
              deviceName: t.drive.deviceName,
              domain: "",
              localRoot: "~/Drive",
              origin: "key:race1",
              origins: ["key:race1"],
              pins: [],
              spaces: [],
              status: "starting" as const,
            });
          });
        }
        return origState;
      },
    });
    t.host.api.on("GET", STATUS, { status: "ready" });
    t.host.api.on("PUT", DEVICE, { domain: "w1.sync.test" });
    t.client.subscribe(
      { topic: "workspaces" },
      () => undefined,
      () => undefined
    );
    await t.settle();
    expect(t.host.api.seen("GET", STATUS)).toHaveLength(1);
    expect(t.drive.ran).toContainEqual(["setDomain", { domain: "w1.sync.test" }]);
  });

  it("cancels in-flight enrollment on workspace switch and never applies old workspace domain", async () => {
    const t = setup();
    t.drive.domain = "";
    t.drive.origin = "key:sw1";
    t.drive.origins = ["key:sw1"];
    t.host.api.on("GET", WORKSPACES, {
      data: [
        { id: "w1", group_id: "grp_w1", name: "One", kind: "standard" },
        { id: "w_team", group_id: "grp_team", name: "Team", kind: "team" },
      ],
    });
    t.host.api.on("GET", STATUS, { status: "ready" });
    let releasePut: (() => void) | null = null;
    t.host.api.on(
      "PUT",
      DEVICE,
      () =>
        new Promise((resolve) => {
          releasePut = () => resolve(json(200, { domain: "w1.sync.test" }));
        })
    );
    t.drive.put("drive", []);
    t.watch();
    await t.settle();
    expect(releasePut).not.toBeNull();
    // Switch to Team workspace while w1 PUT is in flight -> cancels enrollment scope.
    await t.client.call("workspace.select", { workspace: "w_team" });
    releasePut!();
    await t.settle();
    expect(t.drive.ran.filter(([op]) => op === "setDomain")).toHaveLength(0);
  });

  it("transitions from DRIVE_ENROLL_RETRY_MS fast backoff to 660_000ms steady-state retry, resets to 5_000ms on drive.refresh, and survives refresh node.state failure and lease rotation", async () => {
    expect(DRIVE_ENROLL_STEADY_RETRY_MS).toBe(660_000);
    const t = setup();
    t.drive.domain = "";
    t.drive.origin = "key:cap1";
    t.drive.origins = ["key:cap1"];
    t.host.api.on("GET", STATUS, () => json(503, { error: "unavailable" }));
    t.host.api.on("PUT", DEVICE, { domain: "w1.sync.test" });
    t.drive.put("drive", []);
    t.watch();
    await t.host.time!.pass(0);
    expect(t.host.api.seen("GET", STATUS)).toHaveLength(1);
    for (let i = 0; i < DRIVE_ENROLL_RETRY_MS.length; i += 1) {
      await t.host.time!.pass(DRIVE_ENROLL_RETRY_MS[i]!, 1_000);
      expect(t.host.api.seen("GET", STATUS)).toHaveLength(i + 2);
    }
    const fastTotal = DRIVE_ENROLL_RETRY_MS.length + 1;
    // Steady-state wait (hard literal 660_000ms): 20s refresh, node change, and 659_999ms total must NOT fire 8th.
    await t.host.time!.pass(DRIVE_REFRESH_MS, 1_000);
    t.drive.change();
    await t.host.time!.pass(DRIVE_REFRESH_MS, 1_000);
    await t.host.time!.pass(659_999 - DRIVE_REFRESH_MS * 2, 10_000);
    expect(t.host.api.seen("GET", STATUS)).toHaveLength(fastTotal);

    // +1ms (exact 660_000ms) fires the 8th steady-state retry.
    await t.host.time!.pass(1, 1);
    expect(t.host.api.seen("GET", STATUS)).toHaveLength(fastTotal + 1);

    // 8th also returned 503: 659_999ms still silent, +1ms (exact 660_000ms) fires 9th and sets domain.
    await t.host.time!.pass(659_999, 10_000);
    expect(t.host.api.seen("GET", STATUS)).toHaveLength(fastTotal + 1);
    t.host.api.on("GET", STATUS, { status: "ready" });
    await t.host.time!.pass(1, 1);
    expect(t.host.api.seen("GET", STATUS)).toHaveLength(fastTotal + 2);
    expect(t.drive.ran).toContainEqual(["setDomain", { domain: "w1.sync.test" }]);

    // Once enrolled, advancing 1 hour sends no further status requests.
    await t.host.time!.pass(3_600_000, 60_000);
    expect(t.host.api.seen("GET", STATUS)).toHaveLength(fastTotal + 2);

    // Mid-steady-wait manual drive.refresh interrupts immediately and resets backoff to 5_000ms.
    const t2 = setup();
    t2.drive.domain = "";
    t2.drive.origin = "key:cap2";
    t2.drive.origins = ["key:cap2"];
    t2.host.api.on("GET", STATUS, () => json(503, { error: "unavailable" }));
    t2.host.api.on("PUT", DEVICE, { domain: "w1.sync.test" });
    t2.drive.put("drive", []);
    t2.watch();
    await t2.host.time!.pass(0);
    for (let i = 0; i < DRIVE_ENROLL_RETRY_MS.length; i += 1) {
      await t2.host.time!.pass(DRIVE_ENROLL_RETRY_MS[i]!, 1_000);
    }
    expect(t2.host.api.seen("GET", STATUS)).toHaveLength(fastTotal);
    await t2.host.time!.pass(60_000, 10_000);
    expect(t2.host.api.seen("GET", STATUS)).toHaveLength(fastTotal);
    // Keep 503 on the manual refresh attempt -> must immediately send 8th, then retry 9th at exact 5_000ms.
    await t2.client.call("drive.refresh", {});
    await t2.host.time!.pass(0);
    expect(t2.host.api.seen("GET", STATUS)).toHaveLength(fastTotal + 1);
    t2.host.api.on("GET", STATUS, { status: "ready" });
    await t2.host.time!.pass(4_999, 1_000);
    expect(t2.host.api.seen("GET", STATUS)).toHaveLength(fastTotal + 1);
    await t2.host.time!.pass(1, 1);
    expect(t2.host.api.seen("GET", STATUS)).toHaveLength(fastTotal + 2);
    expect(t2.drive.ran).toContainEqual(["setDomain", { domain: "w1.sync.test" }]);

    // Drive open + 11-min steady sleep + drive.refresh hits transient node.state failure -> backoff loop survives and recovers at 5_000ms with zero drive.change().
    const t3 = setup();
    t3.drive.domain = "";
    t3.drive.origin = "key:cap3";
    t3.drive.origins = ["key:cap3"];
    t3.host.api.on("GET", STATUS, () => json(503, { error: "unavailable" }));
    t3.host.api.on("PUT", DEVICE, { domain: "w1.sync.test" });
    t3.drive.put("drive", []);
    let failState = false;
    const origStateDesc = Object.getOwnPropertyDescriptor(
      Object.getPrototypeOf(t3.drive),
      "state"
    )!;
    Object.defineProperty(t3.drive, "state", {
      configurable: true,
      get() {
        if (failState) {
          return Effect.fail(new HostError("transient node.state error"));
        }
        return origStateDesc.get!.call(this);
      },
    });
    t3.watch();
    await t3.host.time!.pass(0);
    for (let i = 0; i < DRIVE_ENROLL_RETRY_MS.length; i += 1) {
      await t3.host.time!.pass(DRIVE_ENROLL_RETRY_MS[i]!, 1_000);
    }
    expect(t3.host.api.seen("GET", STATUS)).toHaveLength(fastTotal);
    await t3.host.time!.pass(60_000, 10_000);
    // Inject transient node.state failure during drive.refresh (covers #loadNode failure + first loop read -> sleeps 5_000ms).
    failState = true;
    await t3.client.call("drive.refresh", {});
    await t3.host.time!.pass(0);
    failState = false;
    t3.host.api.on("GET", STATUS, { status: "ready" });
    expect(t3.host.api.seen("GET", STATUS)).toHaveLength(fastTotal);
    // Zero drive.change() events: 4_999ms stays silent, +1ms (exact 5_000ms) recovers and sets domain.
    await t3.host.time!.pass(4_999, 1_000);
    expect(t3.host.api.seen("GET", STATUS)).toHaveLength(fastTotal);
    await t3.host.time!.pass(1, 1);
    expect(t3.host.api.seen("GET", STATUS)).toHaveLength(fastTotal + 1);
    expect(t3.drive.ran).toContainEqual(["setDomain", { domain: "w1.sync.test" }]);

    // Same-account session lease rotation during 11-min steady sleep wakes enroll immediately without duplicate at old 11-min deadline.
    const t4 = setup();
    t4.drive.domain = "";
    t4.drive.origin = "key:cap4";
    t4.drive.origins = ["key:cap4"];
    t4.host.api.on("GET", STATUS, () => json(503, { error: "unavailable" }));
    t4.host.api.on("PUT", DEVICE, { domain: "w1.sync.test" });
    t4.drive.put("drive", []);
    t4.watch();
    await t4.host.time!.pass(0);
    for (let i = 0; i < DRIVE_ENROLL_RETRY_MS.length; i += 1) {
      await t4.host.time!.pass(DRIVE_ENROLL_RETRY_MS[i]!, 1_000);
    }
    expect(t4.host.api.seen("GET", STATUS)).toHaveLength(fastTotal);
    await t4.host.time!.pass(60_000, 10_000);
    t4.host.api.on("GET", STATUS, { status: "ready" });
    t4.core.observeSession(
      signedIn("user-1", { sessionId: "session-user-1-rot", generation: 2 })
    );
    await t4.host.time!.pass(0);
    expect(t4.host.api.seen("GET", STATUS)).toHaveLength(fastTotal + 1);
    expect(t4.drive.ran).toContainEqual(["setDomain", { domain: "w1.sync.test" }]);
    // Advancing past the old 11-min deadline must NOT fire any duplicate request.
    await t4.host.time!.pass(700_000, 10_000);
    expect(t4.host.api.seen("GET", STATUS)).toHaveLength(fastTotal + 1);

    // Cold-start unobserved node (#nodeStateObserved === false): 7 node.state failures before opening Drive,
    // then watch() + drive.refresh while node.state still fails, then recovers without drive.change() at exact 5_000ms.
    const drive5 = new FakeLocalDrive();
    drive5.domain = "";
    drive5.origin = "key:cap5";
    drive5.origins = ["key:cap5"];
    drive5.put("drive", []);
    let failState5 = true;
    const origStateDesc5 = Object.getOwnPropertyDescriptor(
      Object.getPrototypeOf(drive5),
      "state"
    )!;
    Object.defineProperty(drive5, "state", {
      configurable: true,
      get() {
        if (failState5) {
          return Effect.fail(new HostError("cold-start node.state error"));
        }
        return origStateDesc5.get!.call(this);
      },
    });
    const host5 = new FakeHost();
    host5.localDrive = drive5;
    host5.api.on("GET", WORKSPACES, {
      data: [{ id: "w1", group_id: "grp_w1", name: "One", kind: "standard" }],
    });
    host5.api.on("GET", STATUS, () => json(503, { error: "unavailable" }));
    host5.api.on("PUT", DEVICE, { domain: "w1.sync.test" });
    const core5 = startTestCore(host5);
    const client5 = new CoreClient(inProcessOpener(core5, host5), {
      schedule: () => undefined,
    });
    try {
      core5.observeSession(signedIn("user-cold-refresh"));
      client5.subscribe(
        { topic: "workspaces" },
        () => undefined,
        () => undefined
      );
      await host5.time!.pass(0);
      for (let i = 0; i < DRIVE_ENROLL_RETRY_MS.length; i += 1) {
        await host5.time!.pass(DRIVE_ENROLL_RETRY_MS[i]!, 1_000);
      }
      expect(core5.drive.workspaceUsesLocalDrive("w1")).toBe(false);
      expect(host5.api.seen("GET", STATUS)).toHaveLength(0);
      expect(host5.time!.sleeps).toContain(660_000);
      await host5.time!.pass(60_000, 10_000);

      // Open Drive (#worker active) and call drive.refresh while node.state is still failing.
      client5.subscribe(
        { topic: "drive" },
        () => undefined,
        () => undefined
      );
      await client5.call("drive.refresh", {});
      await host5.time!.pass(0);

      // Node recovers without emitting drive.change(): 4_999ms stays at 0, +1ms (5_000ms) enrolls and sets domain.
      failState5 = false;
      host5.api.on("GET", STATUS, { status: "ready" });
      expect(host5.api.seen("GET", STATUS)).toHaveLength(0);
      await host5.time!.pass(4_999, 1_000);
      expect(host5.api.seen("GET", STATUS)).toHaveLength(0);
      await host5.time!.pass(1, 1);
      expect(host5.api.seen("GET", STATUS)).toHaveLength(1);
      expect(host5.api.seen("PUT", DEVICE)).toHaveLength(1);
      expect(drive5.ran).toContainEqual(["setDomain", { domain: "w1.sync.test" }]);
      expect(core5.drive.workspaceUsesLocalDrive("w1")).toBe(true);
    } finally {
      client5.close();
      core5.close();
    }
  });

  it("gives Drive page exclusive cold-start restart ownership for 5 attempts (even with change events) and hands off smoothly at +5_000ms to steady 660_000ms retry", async () => {
    // (a) No change events: 5 page restarts at 0ms, +5s, +10s, +20s, +40s -> smooth handoff at +5_000ms -> fast backoff -> 660_000ms steady retry -> recovery.
    const driveA = new FakeLocalDrive();
    driveA.status = "error";
    driveA.reason = "daemon failed to start";
    driveA.domain = "";
    driveA.origin = "";
    driveA.origins = [];
    const hostA = new FakeHost();
    hostA.localDrive = driveA;
    hostA.api.on("GET", WORKSPACES, {
      data: [{ id: "w1", group_id: "grp_w1", name: "One", kind: "standard" }],
    });
    hostA.api.on("GET", STATUS, { status: "ready", org_slug: "comma-w1" });
    hostA.api.on("PUT", DEVICE, { domain: "default.comma-w1.sync.test" });

    let restartCallsA = 0;
    let recoverA = false;
    const origRunA = driveA.run.bind(driveA);
    driveA.run = ((
      op: Parameters<typeof origRunA>[0],
      input: Parameters<typeof origRunA>[1]
    ) => {
      if (op === "restart") {
        restartCallsA += 1;
        driveA.ran.push([op, input]);
        if (recoverA) {
          driveA.status = "ready";
          driveA.domain = "w1.sync.test";
          driveA.origin = "studio@w1.sync.test";
          driveA.origins = ["studio@w1.sync.test"];
          driveA.reason = "";
          return driveA.state;
        }
        return Effect.fail(new HostError("restart failed"));
      }
      return (origRunA as (o: unknown, i: unknown) => unknown)(op, input);
    }) as typeof driveA.run;

    const coreA = startTestCore(hostA);
    const clientA = new CoreClient(inProcessOpener(coreA, hostA), {
      schedule: () => undefined,
    });
    try {
      coreA.observeSession(signedIn("user-cold-page-a"));
      clientA.subscribe(
        { topic: "drive" },
        () => undefined,
        () => undefined
      );
      // 1st restart at 0ms.
      await hostA.time!.pass(0);
      expect(restartCallsA).toBe(1);

      // 2nd..5th restarts strictly at +5s, +10s, +20s, +40s.
      for (const [idx, waitMs] of [5_000, 10_000, 20_000, 40_000].entries()) {
        await hostA.time!.pass(waitMs - 1, 1_000);
        expect(restartCallsA).toBe(idx + 1);
        await hostA.time!.pass(1, 1);
        expect(restartCallsA).toBe(idx + 2);
      }
      expect(restartCallsA).toBe(5);

      // Smooth handoff to background enroll loop: 4_999ms stays at 5, +1ms (5_000ms) fires 6th restart.
      await hostA.time!.pass(4_999, 1_000);
      expect(restartCallsA).toBe(5);
      await hostA.time!.pass(1, 1);
      expect(restartCallsA).toBe(6);

      // Remaining fast backoff delays [15s, 45s, 120s, 120s, 120s] -> restarts 7..11.
      for (let i = 1; i < DRIVE_ENROLL_RETRY_MS.length; i += 1) {
        const waitMs = DRIVE_ENROLL_RETRY_MS[i]!;
        await hostA.time!.pass(waitMs - 1, 1_000);
        expect(restartCallsA).toBe(5 + i);
        await hostA.time!.pass(1, 1);
        expect(restartCallsA).toBe(6 + i);
      }
      const beforeSteady = 5 + DRIVE_ENROLL_RETRY_MS.length;
      expect(restartCallsA).toBe(beforeSteady);

      // Steady-state 660_000ms retry: 659_999ms silent, +1ms recovers.
      await hostA.time!.pass(659_999, 10_000);
      expect(restartCallsA).toBe(beforeSteady);
      recoverA = true;
      await hostA.time!.pass(1, 1);
      expect(restartCallsA).toBe(beforeSteady + 1);
      expect(driveA.status).toBe("ready");
      expect(driveA.domain).toBe("w1.sync.test");
      expect(coreA.drive.workspaceUsesLocalDrive("w1")).toBe(true);
    } finally {
      clientA.close();
      coreA.close();
    }

    // (b) Emitting drive.change() on every failed restart must NOT cause background enroll to preempt page backoff.
    const driveB = new FakeLocalDrive();
    driveB.status = "error";
    driveB.reason = "daemon failed to start";
    driveB.domain = "";
    driveB.origin = "";
    driveB.origins = [];
    const hostB = new FakeHost();
    hostB.localDrive = driveB;
    hostB.api.on("GET", WORKSPACES, {
      data: [{ id: "w1", group_id: "grp_w1", name: "One", kind: "standard" }],
    });
    hostB.api.on("GET", STATUS, { status: "ready", org_slug: "comma-w1" });
    hostB.api.on("PUT", DEVICE, { domain: "default.comma-w1.sync.test" });

    let restartCallsB = 0;
    const origRunB = driveB.run.bind(driveB);
    driveB.run = ((
      op: Parameters<typeof origRunB>[0],
      input: Parameters<typeof origRunB>[1]
    ) => {
      if (op === "restart") {
        restartCallsB += 1;
        driveB.ran.push([op, input]);
        driveB.change();
        return Effect.fail(new HostError("restart failed"));
      }
      return (origRunB as (o: unknown, i: unknown) => unknown)(op, input);
    }) as typeof driveB.run;

    const coreB = startTestCore(hostB);
    const clientB = new CoreClient(inProcessOpener(coreB, hostB), {
      schedule: () => undefined,
    });
    try {
      coreB.observeSession(signedIn("user-cold-page-b"));
      clientB.subscribe(
        { topic: "drive" },
        () => undefined,
        () => undefined
      );
      await hostB.time!.pass(0);
      expect(restartCallsB).toBe(1);

      for (const [idx, waitMs] of [5_000, 10_000, 20_000, 40_000].entries()) {
        // Settle the synchronous drive.change() wake (150ms) — must NOT trigger an early restart.
        await hostB.time!.pass(DRIVE_SETTLE_MS, 50);
        expect(restartCallsB).toBe(idx + 1);
        await hostB.time!.pass(waitMs - 1, 1_000);
        expect(restartCallsB).toBe(idx + 1);
        await hostB.time!.pass(1, 1);
        expect(restartCallsB).toBe(idx + 2);
      }
      expect(restartCallsB).toBe(5);
    } finally {
      clientB.close();
      coreB.close();
    }
  });

  it("closes all cold-start restart handoff edges: probe throw -> error wake, unsubscribe handback to background, and #show cancelling stale 660s sleep", async () => {
    // 1) Probe throw (#state === null) -> node.state later returns unobserved status="error" without change() ->
    //    background loop wakes page at +5_000ms to run page restart sequence and recover.
    const drive1 = new FakeLocalDrive();
    drive1.status = "error";
    drive1.reason = "daemon failed to start";
    drive1.domain = "";
    drive1.origin = "";
    drive1.origins = [];
    let failState1 = true;
    const origDesc1 = Object.getOwnPropertyDescriptor(
      Object.getPrototypeOf(drive1),
      "state"
    )!;
    Object.defineProperty(drive1, "state", {
      configurable: true,
      get() {
        if (failState1) {
          return Effect.fail(new HostError("transient cold-start read failure"));
        }
        return origDesc1.get!.call(this);
      },
    });
    let restartCalls1 = 0;
    const origRun1 = drive1.run.bind(drive1);
    drive1.run = ((
      op: Parameters<typeof origRun1>[0],
      input: Parameters<typeof origRun1>[1]
    ) => {
      if (op === "restart") {
        restartCalls1 += 1;
        drive1.ran.push([op, input]);
        if (restartCalls1 >= 2) {
          drive1.status = "ready";
          drive1.domain = "w1.sync.test";
          drive1.origin = "studio@w1.sync.test";
          drive1.origins = ["studio@w1.sync.test"];
          drive1.reason = "";
          return drive1.state;
        }
        return Effect.fail(new HostError("restart failed"));
      }
      return (origRun1 as (o: unknown, i: unknown) => unknown)(op, input);
    }) as typeof drive1.run;
    const host1 = new FakeHost();
    host1.localDrive = drive1;
    host1.api.on("GET", WORKSPACES, {
      data: [{ id: "w1", group_id: "grp_w1", name: "One", kind: "standard" }],
    });
    const core1 = startTestCore(host1);
    const client1 = new CoreClient(inProcessOpener(core1, host1), {
      schedule: () => undefined,
    });
    try {
      core1.observeSession(signedIn("user-edge-a"));
      client1.subscribe(
        { topic: "drive" },
        () => undefined,
        () => undefined
      );
      await client1.call("drive.refresh", {});
      await host1.time!.pass(0);
      expect(restartCalls1).toBe(0);

      // node.state stops throwing and returns unobserved status="error" with zero drive.change().
      failState1 = false;
      await host1.time!.pass(4_999, 1_000);
      expect(restartCalls1).toBe(0);
      await host1.time!.pass(1, 1);
      // Background loop handed off to page via #wake("refresh") -> page ran restart #1 (failed).
      expect(restartCalls1).toBe(1);
      // Page backoff (+5_000ms) runs restart #2 and recovers.
      await host1.time!.pass(5_000, 1_000);
      expect(restartCalls1).toBe(2);
      expect(drive1.domain).toBe("w1.sync.test");
      expect(core1.drive.workspaceUsesLocalDrive("w1")).toBe(true);
    } finally {
      client1.close();
      core1.close();
    }

    // 2) Unsubscribing from Drive mid-cold-restart hands back to background when drive source stops (zero extra change()).
    const drive2 = new FakeLocalDrive();
    drive2.status = "error";
    drive2.reason = "daemon failed to start";
    drive2.domain = "";
    drive2.origin = "";
    drive2.origins = [];
    let restartCalls2 = 0;
    let recover2 = false;
    const origRun2 = drive2.run.bind(drive2);
    drive2.run = ((
      op: Parameters<typeof origRun2>[0],
      input: Parameters<typeof origRun2>[1]
    ) => {
      if (op === "restart") {
        restartCalls2 += 1;
        drive2.ran.push([op, input]);
        if (recover2) {
          drive2.status = "ready";
          drive2.domain = "w1.sync.test";
          drive2.origin = "studio@w1.sync.test";
          drive2.origins = ["studio@w1.sync.test"];
          drive2.reason = "";
          return drive2.state;
        }
        if (restartCalls2 === 1) {
          drive2.change();
        }
        return Effect.fail(new HostError("restart failed"));
      }
      return (origRun2 as (o: unknown, i: unknown) => unknown)(op, input);
    }) as typeof drive2.run;
    const host2 = new FakeHost();
    host2.localDrive = drive2;
    host2.api.on("GET", WORKSPACES, {
      data: [{ id: "w1", group_id: "grp_w1", name: "One", kind: "standard" }],
    });
    const core2 = startTestCore(host2);
    const client2 = new CoreClient(inProcessOpener(core2, host2), {
      schedule: () => undefined,
    });
    try {
      core2.observeSession(signedIn("user-edge-b"));
      const unsub = client2.subscribe(
        { topic: "drive" },
        () => undefined,
        () => undefined
      );
      await host2.time!.pass(0);
      expect(restartCalls2).toBe(1);
      // Leave Drive immediately; source stop() fires after 60s linger (while page is waiting on its 40s 5th-restart timer).
      unsub();
      await host2.time!.pass(60_000, 1_000);
      const callsAtStop = restartCalls2;
      expect(callsAtStop).toBeLessThan(5);
      // Zero extra change(): background loop handed off by stop() wakes at exact +5_000ms (before the cancelled 40s timer) and recovers.
      recover2 = true;
      await host2.time!.pass(4_999, 1_000);
      expect(restartCalls2).toBe(callsAtStop);
      await host2.time!.pass(1, 1);
      expect(restartCalls2).toBe(callsAtStop + 1);
      expect(drive2.domain).toBe("w1.sync.test");
      expect(core2.drive.workspaceUsesLocalDrive("w1")).toBe(true);
    } finally {
      client2.close();
      core2.close();
    }

    // 3) Opening Drive (#show, without drive.refresh) when 660s background sleep has 76s remaining cancels stale sleep so it never preempts page's 5th restart.
    const drive3 = new FakeLocalDrive();
    drive3.status = "error";
    drive3.reason = "daemon failed to start";
    drive3.domain = "";
    drive3.origin = "";
    drive3.origins = [];
    let restartCalls3 = 0;
    const origRun3 = drive3.run.bind(drive3);
    drive3.run = ((
      op: Parameters<typeof origRun3>[0],
      input: Parameters<typeof origRun3>[1]
    ) => {
      if (op === "restart") {
        restartCalls3 += 1;
        drive3.ran.push([op, input]);
        return Effect.fail(new HostError("restart failed"));
      }
      return (origRun3 as (o: unknown, i: unknown) => unknown)(op, input);
    }) as typeof drive3.run;
    const host3 = new FakeHost();
    host3.localDrive = drive3;
    host3.api.on("GET", WORKSPACES, {
      data: [{ id: "w1", group_id: "grp_w1", name: "One", kind: "standard" }],
    });
    const core3 = startTestCore(host3);
    const client3 = new CoreClient(inProcessOpener(core3, host3), {
      schedule: () => undefined,
    });
    try {
      core3.observeSession(signedIn("user-edge-c"));
      client3.subscribe(
        { topic: "workspaces" },
        () => undefined,
        () => undefined
      );
      await host3.time!.pass(0);
      expect(restartCalls3).toBe(1);
      for (let i = 0; i < DRIVE_ENROLL_RETRY_MS.length; i += 1) {
        await host3.time!.pass(DRIVE_ENROLL_RETRY_MS[i]!, 1_000);
      }
      const bgCalls = DRIVE_ENROLL_RETRY_MS.length + 1;
      expect(restartCalls3).toBe(bgCalls);
      expect(host3.time!.sleeps).toContain(660_000);

      // Advance 584_000ms (only 76_000ms left on old 660s timer), then open Drive (#show, no drive.refresh).
      await host3.time!.pass(584_000, 10_000);
      client3.subscribe(
        { topic: "drive" },
        () => undefined,
        () => undefined
      );
      await host3.time!.pass(0);
      expect(restartCalls3).toBe(bgCalls + 1);

      // Page completes restarts 2..5 at +5s, +10s, +20s, +40s (+75_000ms total).
      for (const [idx, waitMs] of [5_000, 10_000, 20_000, 40_000].entries()) {
        await host3.time!.pass(waitMs - 1, 1_000);
        expect(restartCalls3).toBe(bgCalls + idx + 1);
        await host3.time!.pass(1, 1);
        expect(restartCalls3).toBe(bgCalls + idx + 2);
      }
      expect(restartCalls3).toBe(bgCalls + 5);

      // +4_999ms (to +79_999ms, past the old +76_000ms deadline) must NOT preempt; +1ms (+80_000ms) fires 6th.
      await host3.time!.pass(4_999, 1_000);
      expect(restartCalls3).toBe(bgCalls + 5);
      await host3.time!.pass(1, 1);
      expect(restartCalls3).toBe(bgCalls + 6);
    } finally {
      client3.close();
      core3.close();
    }
  });

  it("skips PUT and setDomain if the node acquires a domain while GET status is in flight", async () => {
    const t = setup();
    t.drive.domain = "";
    t.drive.origin = "key:beforeput1";
    t.drive.origins = ["key:beforeput1"];
    t.host.api.on("GET", STATUS, () => {
      // Node acquires a domain while GET /status is in flight.
      t.drive.domain = "w1.sync.test";
      t.drive.origin = "here@w1.sync.test";
      return json(200, { status: "ready" });
    });
    t.host.api.on("PUT", DEVICE, { domain: "w1.sync.test" });
    t.client.subscribe(
      { topic: "workspaces" },
      () => undefined,
      () => undefined
    );
    await t.settle();
    expect(t.host.api.seen("GET", STATUS)).toHaveLength(1);
    expect(t.host.api.seen("PUT", DEVICE)).toHaveLength(0);
    expect(t.drive.ran.filter(([op]) => op === "setDomain")).toHaveLength(0);
  });

  it("never calls setDomain if post-PUT node.state read fails or origin changes, and retries after backoff", async () => {
    // 1) Post-PUT node.state throws -> must NOT call setDomain; retries after 5s and succeeds once healthy.
    const t1 = setup();
    t1.drive.domain = "";
    t1.drive.origin = "key:postfail1";
    t1.drive.origins = ["key:postfail1"];
    let failNextState = false;
    const origState1 = Object.getOwnPropertyDescriptor(
      Object.getPrototypeOf(t1.drive),
      "state"
    )?.get;
    Object.defineProperty(t1.drive, "state", {
      get: () => {
        if (failNextState) {
          failNextState = false;
          return Effect.fail(new HostError("transient gRPC error"));
        }
        return origState1!.call(t1.drive);
      },
    });
    t1.host.api.on("GET", STATUS, { status: "ready" });
    let puts1 = 0;
    t1.host.api.on("PUT", DEVICE, () => {
      puts1 += 1;
      if (puts1 === 1) failNextState = true;
      return json(200, { domain: "w1.sync.test" });
    });
    t1.client.subscribe(
      { topic: "workspaces" },
      () => undefined,
      () => undefined
    );
    await t1.settle();
    expect(t1.host.api.seen("PUT", DEVICE)).toHaveLength(1);
    expect(t1.drive.ran.filter(([op]) => op === "setDomain")).toHaveLength(0);
    await t1.settle(DRIVE_ENROLL_RETRY_MS[0]);
    expect(t1.host.api.seen("PUT", DEVICE)).toHaveLength(2);
    expect(t1.drive.ran).toContainEqual(["setDomain", { domain: "w1.sync.test" }]);

    // 2) Post-PUT origin rotates to another key -> must NOT call setDomain with stale key; retries with new key after 5s.
    const t2 = setup();
    t2.drive.domain = "";
    t2.drive.origin = "key:oldkey";
    t2.drive.origins = ["key:oldkey"];
    t2.host.api.on("GET", STATUS, { status: "ready" });
    let puts2 = 0;
    t2.host.api.on("PUT", DEVICE, () => {
      puts2 += 1;
      if (puts2 === 1) {
        t2.drive.origin = "key:newkey";
        t2.drive.origins = ["key:newkey"];
      }
      return json(200, { domain: "w1.sync.test" });
    });
    t2.client.subscribe(
      { topic: "workspaces" },
      () => undefined,
      () => undefined
    );
    await t2.settle();
    expect(t2.host.api.seen("PUT", DEVICE)).toHaveLength(1);
    expect(t2.drive.ran.filter(([op]) => op === "setDomain")).toHaveLength(0);
    await t2.settle(DRIVE_ENROLL_RETRY_MS[0]);
    expect(t2.host.api.seen("PUT", DEVICE)).toHaveLength(2);
    expect(t2.host.api.seen("PUT", DEVICE)[1]?.body).toMatchObject({
      nk: "newkey",
      workspace_id: "w1",
    });
    expect(t2.drive.ran).toContainEqual(["setDomain", { domain: "w1.sync.test" }]);
  });

  it("self-heals from real 5-min DNS naming timeout (status=error, origin='', domain='') on Home without drive topic subscription", async () => {
    const t = setup();
    t.drive.domain = "";
    t.drive.origin = "key:mk6tw5zohhabc";
    t.drive.origins = ["key:mk6tw5zohhabc"];
    t.host.api.on("GET", STATUS, { status: "ready", org_slug: "comma-w1" });
    t.host.api.on("PUT", DEVICE, { domain: "default.comma-w1.sync.test" });

    let setDomainCalls = 0;
    const origRun = t.drive.run.bind(t.drive);
    t.drive.run = ((
      op: Parameters<typeof origRun>[0],
      input: Parameters<typeof origRun>[1]
    ) => {
      if (op === "setDomain") {
        setDomainCalls += 1;
        t.drive.ran.push([op, input]);
        if (setDomainCalls === 1) {
          // 1st attempt enters starting (waiting for DNS naming); the fake daemon itself
          // times out at +300_000ms (5 minutes) on the core's virtual TestClock and emits change().
          t.drive.status = "starting";
          t.drive.domain = "";
          t.drive.origin = "";
          t.drive.reason =
            "Waiting for default.comma-w1.sync.test to name this device.";
          return Effect.forkDetach(
            Effect.sleep(Duration.millis(300_000)).pipe(
              Effect.andThen(
                Effect.sync(() => {
                  t.drive.status = "error";
                  t.drive.domain = "";
                  t.drive.origin = "";
                  t.drive.reason =
                    "Synchronicity node is waiting for its network name.";
                  t.drive.change();
                })
              )
            )
          ).pipe(Effect.andThen(t.drive.state));
        }
        // Retry succeeds once DNS propagates: status flips back to ready with confirmed domain.
        t.drive.status = "ready";
        t.drive.domain = "default.comma-w1.sync.test";
        t.drive.origin = "studio@default.comma-w1.sync.test";
        t.drive.origins = ["studio@default.comma-w1.sync.test"];
        t.drive.reason = "";
        return t.drive.state;
      }
      return (origRun as (o: unknown, i: unknown) => unknown)(op, input);
    }) as typeof t.drive.run;

    // Never subscribe to `drive` topic (user stays on Home).
    t.client.subscribe(
      { topic: "workspaces" },
      () => undefined,
      () => undefined
    );
    await t.settle();
    expect(t.host.api.seen("PUT", DEVICE)).toHaveLength(1);
    expect(setDomainCalls).toBe(1);

    // Repeated node.onChange while still starting must NOT send duplicate PUTs.
    t.drive.change();
    await t.settle(DRIVE_ENROLL_RETRY_MS[0]);
    expect(t.host.api.seen("PUT", DEVICE)).toHaveLength(1);

    // Advance virtual clock to trigger the 5-min DNS timeout inside the fake daemon.
    await t.host.time!.pass(295_000);
    // Must wait backoff before retrying.
    await t.settle(DRIVE_ENROLL_RETRY_MS[0] - 500);
    expect(t.host.api.seen("PUT", DEVICE)).toHaveLength(1);
    // After backoff expires, Core reuses cached #knownKey and self-heals via PUT + setDomain (without restart).
    await t.settle(1_000);
    expect(t.host.api.seen("PUT", DEVICE)).toHaveLength(2);
    expect(setDomainCalls).toBe(2);
    expect(t.drive.ran.filter(([op]) => op === "restart")).toHaveLength(0);
    expect(t.drive.domain).toBe("default.comma-w1.sync.test");

    // Once domain is confirmed, manual drive.refresh never re-enrolls.
    await t.client.call("drive.refresh", {});
    await t.settle();
    expect(t.host.api.seen("PUT", DEVICE)).toHaveLength(2);
  });

  it("transitions cold-start waiting-on DNS timeout restarts from fast backoff to DRIVE_ENROLL_STEADY_RETRY_MS and allows manual drive.refresh", async () => {
    const drive = new FakeLocalDrive();
    drive.status = "starting";
    drive.domain = "";
    drive.origin = "";
    drive.origins = [];
    const host = new FakeHost();
    host.localDrive = drive;
    host.api.on("GET", WORKSPACES, {
      data: [{ id: "w1", group_id: "grp_w1", name: "One", kind: "standard" }],
    });
    host.api.on("GET", STATUS, { status: "ready", org_slug: "comma-w1" });
    host.api.on("PUT", DEVICE, { domain: "default.comma-w1.sync.test" });

    let restartCalls = 0;
    let recoverOnNextRestart = false;
    const origRun = drive.run.bind(drive);
    drive.run = ((
      op: Parameters<typeof origRun>[0],
      input: Parameters<typeof origRun>[1]
    ) => {
      if (op === "restart") {
        restartCalls += 1;
        drive.ran.push([op, input]);
        if (recoverOnNextRestart) {
          drive.status = "ready";
          drive.domain = "w1.sync.test";
          drive.origin = "studio@w1.sync.test";
          drive.origins = ["studio@w1.sync.test"];
          drive.reason = "";
          return drive.state;
        }
        drive.status = "starting";
        drive.domain = "";
        drive.origin = "";
        drive.origins = [];
        drive.reason = "Waiting for w1.sync.test to name this device.";
        return drive.state;
      }
      return (origRun as (o: unknown, i: unknown) => unknown)(op, input);
    }) as typeof drive.run;

    const core = startTestCore(host);
    const client = new CoreClient(inProcessOpener(core, host), {
      schedule: () => undefined,
    });
    const settle = (ms = 0) =>
      host.time!.pass(ms + COALESCE_MS + 10, ms >= 10_000 ? 1_000 : 10);
    try {
      core.observeSession(signedIn("user-cold-wait"));
      // Home page only: no `drive` subscription.
      client.subscribe(
        { topic: "workspaces" },
        () => undefined,
        () => undefined
      );
      await settle();
      expect(restartCalls).toBe(0);
      expect(core.drive.workspaceUsesLocalDrive("w1")).toBe(false);

      // 1 initial + 6 fast-backoff DNS wait timeouts -> each triggers a restart back to starting.
      for (let i = 0; i <= DRIVE_ENROLL_RETRY_MS.length; i += 1) {
        drive.status = "error";
        drive.domain = "";
        drive.origin = "";
        drive.reason = "Synchronicity node is waiting for its network name.";
        drive.change();
        await settle(i === 0 ? 0 : DRIVE_ENROLL_RETRY_MS[i - 1]!);
        expect(restartCalls).toBe(i + 1);
        expect(drive.status).toBe("starting");
        expect(core.drive.workspaceUsesLocalDrive("w1")).toBe(false);
      }

      const fastRestarts = DRIVE_ENROLL_RETRY_MS.length + 1;
      // 8th timeout enters 11-min (hard literal 660_000ms) steady-state retry: 659_999ms stays silent.
      drive.status = "error";
      drive.domain = "";
      drive.origin = "";
      drive.reason = "Synchronicity node is waiting for its network name.";
      drive.change();
      await host.time!.pass(659_999, 10_000);
      expect(restartCalls).toBe(fastRestarts);
      expect(host.api.seen("PUT", DEVICE)).toHaveLength(0);
      expect(core.drive.workspaceUsesLocalDrive("w1")).toBe(false);

      // +1ms (exact 660_000ms) triggers a steady-state low-frequency restart.
      await host.time!.pass(1, 1);
      expect(restartCalls).toBe(fastRestarts + 1);
      expect(drive.status).toBe("starting");

      // Mid-way through the next 11-min steady wait, manual drive.refresh() recovers immediately.
      drive.status = "error";
      drive.domain = "";
      drive.origin = "";
      drive.reason = "Synchronicity node is waiting for its network name.";
      drive.change();
      await host.time!.pass(60_000, 10_000);
      expect(restartCalls).toBe(fastRestarts + 1);
      recoverOnNextRestart = true;
      await client.call("drive.refresh", {});
      await settle();
      expect(restartCalls).toBe(fastRestarts + 2);
      expect(drive.status).toBe("ready");
      expect(drive.domain).toBe("w1.sync.test");
      expect(host.api.seen("PUT", DEVICE)).toHaveLength(0);
      expect(core.drive.workspaceUsesLocalDrive("w1")).toBe(true);
    } finally {
      client.close();
      core.close();
    }
  });

  it("verifies opaque org_slug domains fail-closed, avoids comma-w10/w1 substring collision, isolates cross-account User 1 -> User 2, and gates local RPCs", async () => {
    // 1) Opaque domain `default.comma-8f3a1c9b2e.sync.test`: cold start with only `wsp_b` stays fail-closed,
    //    then once `wsp_a` arrives Step D verifies `org_slug` and binds to `wsp_a`.
    const drive = new FakeLocalDrive();
    drive.domain = "default.comma-8f3a1c9b2e.sync.test";
    drive.origin = "studio@default.comma-8f3a1c9b2e.sync.test";
    drive.origins = ["studio@default.comma-8f3a1c9b2e.sync.test"];
    drive.put("drive", [file("local-a.md", 1)]);
    const host = new FakeHost();
    host.localDrive = drive;
    let workspacesList = [
      { id: "wsp_b", group_id: "grp_b", name: "Personal B", kind: "standard" },
    ];
    host.api.on("GET", WORKSPACES, () => json(200, { data: workspacesList }));
    for (const g of ["grp_a", "grp_b"]) {
      host.api.on("GET", `/v1/comma/groups/${g}/system-files`, {
        files: [],
        next_cursor: null,
      });
      host.api.on("GET", `/v1/comma/groups/${g}/system-files/instructions`, {
        content: "",
      });
      host.api.on("GET", `/v1/comma/groups/${g}/task-files`, {
        data: [],
        next_cursor: null,
      });
    }
    for (const w of ["wsp_a", "wsp_b"]) {
      host.api.on("GET", `/v1/comma/workspaces/${w}/skills`, { data: [] });
    }
    host.api.on("GET", "/v1/comma/groups/grp_b/drive/tree", {
      entries: [
        {
          path: "hosted-b.md",
          name: "hosted-b.md",
          kind: "file",
          size: 2,
          modified_at: 20,
        },
      ],
      truncated: false,
    });
    host.api.on("GET", STATUS, (req) => {
      if (req.path.includes("workspace_id=wsp_a")) {
        return json(200, { status: "ready", org_slug: "comma-8f3a1c9b2e" });
      }
      return json(200, { status: "ready", org_slug: "comma-other999" });
    });
    const core = startTestCore(host);
    const client = new CoreClient(inProcessOpener(core, host), {
      schedule: () => undefined,
    });
    core.observeSession(signedIn("user-1"));
    let val: DriveValue | undefined;
    client.subscribe(
      { topic: "drive" },
      (v) => (val = v as DriveValue),
      () => undefined
    );
    const settle = (ms = 0) =>
      host.time!.pass(ms + COALESCE_MS + 10, ms >= 10_000 ? 1_000 : 10);
    await settle();
    // On wsp_b: fail-closed -> hosted-b.md shown, local-a.md NOT shown, local RPCs rejected.
    expect(
      val?.files.filter((f) => f.spaceId === HOSTED_SPACE).map((f) => f.name)
    ).toEqual(["hosted-b.md"]);
    expect(val?.files.some((f) => f.name === "local-a.md")).toBe(false);
    expect(core.drive.workspaceUsesLocalDrive("wsp_b")).toBe(false);
    await expect(client.call("drive.addSpace", {})).rejects.toMatchObject({
      code: "unavailable",
    });
    await expect(client.call("drive.retrySync", {})).rejects.toMatchObject({
      code: "unavailable",
    });
    await expect(
      client.call("drive.setView", { versionPolicy: "strict" })
    ).rejects.toMatchObject({ code: "unavailable" });

    // Now wsp_a arrives in workspaces list: Step D verifies org_slug and binds domain to wsp_a.
    workspacesList = [
      { id: "wsp_b", group_id: "grp_b", name: "Personal B", kind: "standard" },
      { id: "wsp_a", group_id: "grp_a", name: "Personal A", kind: "standard" },
    ];
    await client.call("workspace.refresh", {});
    await settle();
    expect(core.drive.workspaceUsesLocalDrive("wsp_a")).toBe(true);
    expect(core.drive.workspaceUsesLocalDrive("wsp_b")).toBe(false);

    // 2) Cross-account isolation: User 1 signs out, User 2 signs in on the same host -> fail-closed!
    core.observeSession({
      ...signedIn("user-2"),
      generation: 2,
    });
    await settle();
    expect(core.drive.workspaceUsesLocalDrive("wsp_a")).toBe(false);
    expect(core.drive.workspaceUsesLocalDrive("wsp_b")).toBe(false);
    expect(val?.files.some((f) => f.name === "local-a.md")).toBe(false);

    // 3) Anti-substring collision: `default.comma-w10.sync.test` must NOT match workspace `w1`.
    const tSub = setup();
    tSub.drive.domain = "default.comma-w10.sync.test";
    tSub.drive.origin = "studio@default.comma-w10.sync.test";
    tSub.host.api.on("GET", STATUS, { status: "ready", org_slug: "comma-w1" });
    tSub.host.api.on("GET", "/v1/comma/groups/grp_w1/drive/tree", { entries: [] });
    tSub.watch();
    await tSub.settle();
    expect(
      tSub.host.api.seen("GET", "/v1/comma/groups/grp_w1/drive/tree").length
    ).toBeGreaterThanOrEqual(1);
  });

  it("keeps a confirmed domain bound to its Standard workspace and falls back to hosted Drive on another Standard workspace", async () => {
    const t = setup();
    t.drive.domain = "";
    t.drive.origin = "key:mk6tw5zohhabc";
    t.drive.origins = ["key:mk6tw5zohhabc"];
    t.drive.put("drive", [file("local-a.md", 1)]);
    t.drive.contents.set("drive/local-a.md", new Uint8Array([1, 2, 3]));
    t.host.api.on("GET", WORKSPACES, {
      data: [
        { id: "w1", group_id: "grp_w1", name: "Personal A", kind: "standard" },
        { id: "w2", group_id: "grp_w2", name: "Personal B", kind: "standard" },
      ],
    });
    t.host.api.on("GET", "/v1/comma/workspaces/w2/skills", { data: [] });
    t.host.api.on("GET", "/v1/comma/groups/grp_w2/system-files", {
      files: [],
      next_cursor: null,
    });
    t.host.api.on("GET", "/v1/comma/groups/grp_w2/system-files/instructions", {
      content: "",
    });
    t.host.api.on("GET", "/v1/comma/groups/grp_w2/task-files", {
      data: [],
      next_cursor: null,
    });
    t.host.api.on("GET", STATUS, { status: "ready" });
    t.host.api.on("PUT", DEVICE, { domain: "w1.sync.test" });

    const hostedEntries = [
      {
        path: "hosted-b.md",
        name: "hosted-b.md",
        kind: "file",
        size: 2,
        mime_type: "text/markdown",
        modified_at: 20,
      },
    ];
    const hostedContent = new Uint8Array([9, 8]);
    t.host.api.on("GET", "/v1/comma/groups/grp_w2/drive/tree", () =>
      json(200, { entries: hostedEntries, truncated: false })
    );
    t.host.api.on("GET", "/v1/comma/groups/grp_w2/drive/file", () => ({
      status: 200,
      headers: [["content-type", "text/markdown"]],
      body: hostedContent,
    }));

    t.watch();
    await t.settle();
    // w1 enrolled and confirmed domain w1.sync.test; shows local-a.md and skips grp_w1/drive/tree.
    expect(t.host.api.seen("PUT", DEVICE)).toHaveLength(1);
    expect(t.drive.domain).toBe("w1.sync.test");
    expect(t.paths("drive")).toEqual(["local-a.md"]);
    expect(t.host.api.seen("GET", "/v1/comma/groups/grp_w1/drive/tree")).toHaveLength(
      0
    );

    // Switch to second Standard workspace w2:
    const ranBeforeW2 = t.drive.ran.length;
    await t.client.call("workspace.select", { workspace: "w2" });
    await t.settle(2_000);
    // 1) Never re-enrolls or overwrites w1's local domain.
    expect(
      t.host.api.seen("GET", STATUS).filter((r) => r.path.includes("workspace_id=w2"))
    ).toHaveLength(0);
    expect(t.host.api.seen("PUT", DEVICE)).toHaveLength(1);
    expect(t.drive.domain).toBe("w1.sync.test");
    // 2) Fetches grp_w2/drive/tree (read-only personal hosted Drive) and shows only hosted-b.md (never local-a.md).
    expect(
      t.host.api.seen("GET", "/v1/comma/groups/grp_w2/drive/tree").length
    ).toBeGreaterThanOrEqual(1);
    expect(t.paths(HOSTED_SPACE)).toEqual(["hosted-b.md"]);
    expect(t.value().spaces.find((s) => s.id === HOSTED_SPACE)?.writable).toBe(false);
    expect(t.value().files.some((f) => f.name === "local-a.md")).toBe(false);
    // 3) Read hits grp_w2 hosted API; write and delete are refused as unavailable; zero local node calls.
    const hostedFile = t.value().files.find((f) => f.name === "hosted-b.md")!;
    expect(await t.client.call("drive.read", { file: hostedFile.id })).toEqual({
      bytes: hostedContent,
      mediaType: "text/markdown",
    });
    await expect(
      t.client.call("drive.write", {
        space: HOSTED_SPACE,
        name: "new-b.md",
        bytes: new Uint8Array([4, 2]),
        mediaType: "text/markdown",
      })
    ).rejects.toMatchObject({ code: "unavailable" });
    await expect(
      t.client.call("drive.delete", { files: [hostedFile.id] })
    ).rejects.toMatchObject({ code: "unavailable" });
    // 4) Unlisted synch:* file IDs are rejected with not_found and issue zero hosted /drive/file requests.
    const fileReadsBeforeUnlisted = t.host.api.seen(
      "GET",
      "/v1/comma/groups/grp_w2/drive/file"
    ).length;
    await expect(
      t.client.call("drive.read", { file: "synch:comma-drive:secret.md" })
    ).rejects.toMatchObject({ code: "not_found" });
    expect(t.host.api.seen("GET", "/v1/comma/groups/grp_w2/drive/file").length).toBe(
      fileReadsBeforeUnlisted
    );
    expect(t.drive.ran.length).toBe(ranBeforeW2);

    // 5) Switch back to w1: restores local node files and still skips grp_w1/drive/tree.
    await t.client.call("workspace.select", { workspace: "w1" });
    await t.settle(2_000);
    expect(t.paths("drive")).toEqual(["local-a.md"]);
    expect(t.host.api.seen("GET", "/v1/comma/groups/grp_w1/drive/tree")).toHaveLength(
      0
    );
  });

  it("blocks staged local uploads on writable Team workspace and stays fail-closed on cold-start Team workspace with opaque domain", async () => {
    const drive = new FakeLocalDrive();
    drive.domain = "default.comma-8f3a1c9b2e.sync.test";
    drive.origin = "studio@default.comma-8f3a1c9b2e.sync.test";
    drive.origins = ["studio@default.comma-8f3a1c9b2e.sync.test"];
    const host = new FakeHost();
    host.localDrive = drive;
    // Cold start lands on Team workspace first; wsp_b is another Standard workspace that does NOT own the domain.
    host.api.on("GET", WORKSPACES, {
      data: [
        { id: "wsp_team", group_id: "grp_team", name: "Team", kind: "team" },
        { id: "wsp_b", group_id: "grp_b", name: "Personal B", kind: "standard" },
      ],
    });
    for (const w of ["wsp_team", "wsp_b"]) {
      host.api.on("GET", `/v1/comma/workspaces/${w}/skills`, { data: [] });
    }
    for (const g of ["grp_team", "grp_b"]) {
      host.api.on("GET", `/v1/comma/groups/${g}/system-files`, {
        files: [],
        next_cursor: null,
      });
      host.api.on("GET", `/v1/comma/groups/${g}/system-files/instructions`, {
        content: "",
      });
      host.api.on("GET", `/v1/comma/groups/${g}/task-files`, {
        data: [],
        next_cursor: null,
      });
    }
    host.api.on("GET", "/v1/comma/groups/grp_team/drive/tree", {
      entries: [],
      writable: true,
    });
    host.api.on("GET", STATUS, { status: "ready", org_slug: "comma-other999" });

    const core = startTestCore(host);
    const client = new CoreClient(inProcessOpener(core, host), {
      schedule: () => undefined,
    });
    core.observeSession(signedIn("user-1"));
    const scopeValues: string[][] = [];
    client.subscribe(
      { topic: "driveLocalScope" },
      (v) => scopeValues.push((v as { workspaceIds: string[] }).workspaceIds),
      () => undefined
    );
    client.subscribe(
      { topic: "drive" },
      () => undefined,
      () => undefined
    );
    const settle = (ms = 0) =>
      host.time!.pass(ms + COALESCE_MS + 10, ms >= 10_000 ? 1_000 : 10);
    await settle();

    // Cold-start on Team with opaque domain never falsely reports wsp_b in driveLocalScope or workspaceUsesLocalDrive.
    expect(core.drive.workspaceUsesLocalDrive("wsp_b")).toBe(false);
    expect(scopeValues.every((ids) => !ids.includes("wsp_b"))).toBe(true);

    // Writable Team workspace (#useNode === false, writable: true): staged upload must fail without calling importStaged.
    const uploadResult = await client.call("drive.upload", {
      space: HOSTED_SPACE,
      files: [{ ref: "staged-ref-1", name: "leak.txt" }],
    });
    expect(uploadResult).toEqual({ uploaded: 0, failed: 1 });
    expect(drive.ran.filter(([op]) => op === "importStaged")).toHaveLength(0);
  });

  it("reads the listing again every 20 s, after the files changed, and on refresh", async () => {
    const t = setup();
    t.drive.put("drive", [file("a.txt", 1)]);
    t.watch();
    await t.settle();
    const pages = t.drive.pages;
    t.drive.put("drive", [file("a.txt", 1), file("new.txt", 2)]);
    t.drive.change();
    t.drive.change();
    await t.settle(200);
    expect(t.paths("drive")).toEqual(["a.txt", "new.txt"]);
    expect(t.drive.pages).toBe(pages + 1);
    await t.client.call("drive.refresh", {});
    await t.settle();
    expect(t.drive.pages).toBe(pages + 2);
    await t.settle(DRIVE_REFRESH_MS);
    expect(t.drive.pages).toBe(pages + 3);
  });

  it("reads the server's files once while the node starts, changes and is changed, and again on refresh and every 20 s", async () => {
    const t = setup();
    const server = () => ({
      workspaces: t.host.api.seen("GET", WORKSPACES).length,
      system: t.host.api.seen("GET", SYSTEM).length,
      instructions: t.host.api.seen("GET", `${SYSTEM}/instructions`).length,
      taskFiles: t.host.api.seen("GET", "/v1/comma/groups/grp_w1/task-files").length,
    });
    const once = { workspaces: 1, system: 3, instructions: 1, taskFiles: 1 };
    t.drive.status = "starting";
    t.drive.put("drive", [file("a.txt", 1)]);
    t.watch();
    await t.settle();
    await t.settle(DRIVE_POLL_MS);
    await t.settle(DRIVE_POLL_MS);
    t.drive.status = "ready";
    await t.settle(DRIVE_POLL_MS);
    expect(t.value().node).toEqual({ status: "ready" });
    expect(server()).toEqual(once);
    t.drive.put("drive", [file("a.txt", 1), file("new.txt", 2)]);
    t.drive.change();
    await t.settle(200);
    await t.client.call("drive.keepOffline", {
      files: [t.value().files[0]!.id],
      keepOffline: true,
    });
    await t.settle();
    expect(t.paths("drive")).toEqual(["a.txt", "new.txt"]);
    expect(server()).toEqual(once);
    await t.client.call("drive.refresh", {});
    await t.settle();
    expect(server()).toEqual({
      workspaces: 1,
      system: 6,
      instructions: 2,
      taskFiles: 2,
    });
    await t.settle(DRIVE_REFRESH_MS);
    expect(server()).toEqual({
      workspaces: 1,
      system: 9,
      instructions: 3,
      taskFiles: 3,
    });
  });

  it("reads a diverged path's copies and settles it on one", async () => {
    const t = setup();
    t.drive.put("drive", [file("a.txt", 1, { versions: 2 })]);
    t.drive.versions.set("drive/a.txt", [
      { attestors: ["there"], kind: "file", root: "r-there", seq: 2, size: 5 },
      { attestors: ["here"], kind: "file", root: "r-here", seq: 1, size: 3 },
    ]);
    t.watch();
    await t.settle();
    const id = t.value().files[0]!.id;
    const versions = (await t.client.call("drive.versions", {
      file: id,
    })) as DriveFileVersion[];
    expect(versions.map((v) => [v.deviceId, v.contentsHash])).toEqual([
      ["here", "r-here"],
      ["there", "r-there"],
    ]);
    await t.settle();
    expect(t.value().files[0]!.versions).toHaveLength(2);
    await t.client.call("drive.settle", { file: id, version: versions[1]!.id });
    expect(t.drive.ran).toContainEqual([
      "adopt",
      { space: "drive", path: "a.txt", select: "origin=there" },
    ]);
  });

  it("deletes, pins and writes files, and reads one in ranges from one object", async () => {
    const t = setup();
    t.drive.put("drive", [file("a.txt", 1), file("b.txt", 2)]);
    t.drive.contents.set("drive/a.txt", new Uint8Array([1, 2, 3]));
    t.watch();
    await t.settle();
    const [a, b] = t.value().files;
    expect(await t.client.call("drive.read", { file: a!.id })).toEqual({
      bytes: new Uint8Array([1, 2, 3]),
      mediaType: "text/plain",
    });
    await t.client.call("drive.keepOffline", { files: [a!.id], keepOffline: true });
    await t.client.call("drive.delete", { files: [b!.id] });
    await t.client.call("drive.write", {
      space: "drive",
      folderPath: "notes",
      name: "c.md",
      bytes: new Uint8Array([7]),
    });
    await t.settle();
    expect(t.paths("drive")).toEqual(["a.txt", "notes/c.md"]);
    expect(t.value().files.find((f) => f.id === a!.id)?.keepOffline).toBe(true);
    await expect(
      t.client.call("drive.write", {
        space: "drive",
        name: "..",
        bytes: new Uint8Array(),
      })
    ).rejects.toMatchObject({ code: "invalid_params" });
  });

  it("reads the install's own space from the node, though the hosted Drive has its id", async () => {
    const t = setup();
    t.drive.put(HOSTED_SPACE, [file("a.txt", 1)]);
    t.drive.contents.set(`${HOSTED_SPACE}/a.txt`, new Uint8Array([4, 5]));
    t.watch();
    await t.settle();
    expect(await t.client.call("drive.read", { file: t.value().files[0]!.id })).toEqual(
      {
        bytes: new Uint8Array([4, 5]),
        mediaType: "text/plain",
      }
    );
  });

  it("adds, renames and removes spaces, and keeps the install's own", async () => {
    const t = setup();
    t.drive.put("drive", []);
    t.watch();
    await t.settle();
    expect(await t.client.call("drive.addSpace", {})).toBeNull();
    t.drive.picked = "/Users/me/Field Recordings";
    expect(await t.client.call("drive.addSpace", {})).toEqual({
      space: "field-recordings",
      name: "Field Recordings",
      path: "/Users/me/Field Recordings",
    });
    await t.client.call("drive.renameSpace", {
      space: "field-recordings",
      name: "Field",
    });
    await t.settle();
    expect(t.value().spaces.find((s) => s.id === "field-recordings")?.name).toBe(
      "Field"
    );
    await t.client.call("drive.removeSpace", { space: "field-recordings" });
    await expect(
      t.client.call("drive.removeSpace", { space: "drive" })
    ).rejects.toMatchObject({
      code: "invalid_params",
    });
    await t.settle();
    expect(t.value().spaces.map((s) => s.id)).toEqual(["drive", SYSTEM_SPACE]);
  });

  it("syncs a published space, records what landed and what conflicts, and retries the conflicts", async () => {
    const t = setup();
    t.drive.put(
      "work",
      [
        file("mine.txt", 1, { origin: "here" }),
        file("theirs.txt", 2, { origin: "there" }),
        file("both.txt", 3, { origin: "there", versions: 2 }),
      ],
      "Work",
      { sourcePath: "/Users/me/Work", sourcePaused: true, autoAdopt: false }
    );
    t.watch();
    await t.settle();
    expect(
      await t.client.call("drive.setSpaceSynced", { space: "work", synced: true })
    ).toEqual({
      adopt: 1,
      current: 1,
      differing: 1,
      skipped: 0,
    });
    await t.settle();
    expect(
      t
        .value()
        .syncHistory.map((e) => [
          e.kind,
          e.name,
          e.operation,
          e.status,
          e.reason ?? null,
        ])
    ).toEqual([
      ["file", "both.txt", "updated", "failed", "conflict"],
      ["file", "theirs.txt", "added", "success", null],
      ["folder", "Work", "added", "success", null],
    ]);
    await t.client.call("drive.retrySync", {});
    await t.settle();
    expect(t.value().syncHistory[0]).toMatchObject({
      name: "both.txt",
      status: "success",
    });
    expect(t.value().syncHistory.find((e) => e.status === "failed")?.resolved).toBe(
      true
    );
  });

  it("restarts a node that could not start once Drive is shown", async () => {
    const t = setup();
    t.drive.status = "error";
    t.drive.reason = "start timed out";
    t.watch();
    await t.settle();
    await t.settle(DRIVE_POLL_MS);
    expect(t.value().node).toEqual({ status: "ready" });
    expect(t.drive.ran.filter(([op]) => op === "restart")).toHaveLength(1);
  });

  it("restarts a node that still cannot start after a backoff, five times each time Drive comes back", async () => {
    const t = setup();
    t.drive.status = "error";
    t.drive.reason = "no disk";
    t.drive.refuse.add("restart");
    const restarts = () => t.drive.ran.filter(([op]) => op === "restart").length;
    t.watch();
    await t.settle();
    await t.settle(DRIVE_POLL_MS);
    expect(restarts()).toBe(1);
    expect(t.value().node).toEqual({ status: "error", reason: "no disk" });
    // Again after 5, 10, 20 and 40 s.
    for (const [index, wait] of [5_000, 10_000, 20_000, 40_000].entries()) {
      await t.settle(wait / 2);
      expect(restarts()).toBe(index + 1);
      await t.settle(wait / 2 + DRIVE_POLL_MS);
      expect(restarts()).toBe(index + 2);
    }
    // Five is the most: the error stays until Drive comes back to the front or is asked.
    await t.settle(DRIVE_REFRESH_MS * 4);
    expect(restarts()).toBe(5);
    expect(t.value().node).toEqual({ status: "error", reason: "no disk" });
    expect(
      t.host.time!.sleeps.filter((ms) =>
        [5_000, 10_000, 20_000, 40_000, 80_000].includes(ms)
      )
    ).toEqual([5_000, 10_000, 20_000, 40_000]);
    await t.client.call("drive.refresh", {});
    await t.settle(DRIVE_POLL_MS);
    expect(restarts()).toBe(6);
    t.drive.refuse.delete("restart");
    await t.client.call("drive.restart", {});
    await t.settle();
    expect(t.value().node).toEqual({ status: "ready" });
  });

  it("lists another device's copies on request", async () => {
    const t = setup();
    t.drive.put("drive", [file("a.txt", 1)]);
    t.watch();
    await t.settle();
    await t.client.call("drive.setView", { originDeviceId: "there" });
    await t.settle();
    expect(t.value().originDeviceId).toBe("there");
  });

  it("shows spaces, files, localSyncRoot, and System Files while auto-adopt runs in the background, and cancels on workspace switch", async () => {
    const t = setup();
    t.host.api.on("GET", WORKSPACES, {
      data: [
        { id: "w1", group_id: "grp_w1", name: "Personal", kind: "standard" },
        { id: "w2", group_id: "grp_w2", name: "Team", kind: "team" },
      ],
    });
    t.drive.put(
      "drive",
      [file("a.txt", 1, { origin: "there" }), file("b.txt", 2, { origin: "there" })],
      "",
      { autoAdopt: true, sourcePath: t.drive.localRoot, sourcePaused: false }
    );
    const heldAdopts: (() => void)[] = [];
    const runOrig = t.drive.run.bind(t.drive);
    t.drive.run = ((op, input) => {
      if (op !== "adopt") return runOrig(op, input);
      return Effect.callback<unknown, HostError>((resume) => {
        heldAdopts.push(() => {
          resume(runOrig(op, input));
        });
      });
    }) as typeof t.drive.run;

    t.watch();
    await t.settle();

    // Auto-adopt for the first remote file is still blocked, yet Drive is already ready and populated.
    expect(heldAdopts).toHaveLength(1);
    expect(t.value().node).toEqual({ status: "ready" });
    expect(t.value().localSyncRoot).toBe(t.drive.localRoot);
    expect(t.value().localSyncEnabled).toBe(true);
    expect(t.value().spaces.map((s) => s.id)).toEqual(["drive", SYSTEM_SPACE]);
    expect(t.paths("drive")).toEqual(["a.txt", "b.txt"]);
    expect(t.paths(SYSTEM_SPACE)).toContain("Instructions.md");

    // Switching to a Team Workspace cancels background adoption so remaining files are never adopted.
    await t.client.call("workspace.select", { workspace: "w2" });
    await t.settle(2_000);
    for (const release of heldAdopts.splice(0)) release();
    await t.settle();
    expect(t.value().node).toEqual({ status: "off" });
    expect(
      t.drive.ran.filter(
        ([op, input]) => op === "adopt" && (input as { path?: string }).path === "b.txt"
      )
    ).toHaveLength(0);
  });

  it("resets node status from off back to starting when switching from team to personal workspace", async () => {
    const t = setup();
    t.host.api.on("GET", WORKSPACES, {
      data: [
        { id: "w1", group_id: "grp_w1", name: "Personal", kind: "standard" },
        { id: "w2", group_id: "grp_w2", name: "Team", kind: "team" },
      ],
    });
    t.drive.put("drive", [file("a.txt", 1)]);
    t.watch();
    await t.settle();
    expect(t.value().node).toEqual({ status: "ready" });

    await t.client.call("workspace.select", { workspace: "w2" });
    await t.settle(2_000);
    expect(t.value().node).toEqual({ status: "off" });
    await expect(t.client.call("drive.addSpace", {})).rejects.toMatchObject({
      code: "unavailable",
    });
    expect(t.drive.ran.filter(([op]) => op === "pickFolder")).toHaveLength(0);

    // Hold local node reads so we observe the transitional state before node.state resolves.
    t.drive.hold();
    await t.client.call("workspace.select", { workspace: "w1" });
    await t.settle(2_000);
    expect(t.value().node).toEqual({ status: "starting" });

    t.drive.release();
    await t.settle();
    expect(t.value().node).toEqual({ status: "ready" });
    expect(t.value().localSyncRoot).toBe(t.drive.localRoot);
    expect(t.paths("drive")).toEqual(["a.txt"]);
  });
});

describe("Drive on the web", () => {
  it("shows the Workspace's hosted Drive, read-only, and reads its files", async () => {
    const t = setup(null);
    t.host.api.on("GET", "/v1/comma/groups/grp_w1/drive/tree", {
      entries: [
        { path: "docs", name: "docs", kind: "dir", size: 0 },
        { path: "docs/a.md", name: "a.md", kind: "file", size: 2, modified_at: 5 },
      ],
      truncated: false,
    });
    t.host.api.on("GET", "/v1/comma/groups/grp_w1/drive/file", {
      status: 200,
      headers: [],
      body: new Uint8Array([104, 105]),
    });
    t.watch();
    await t.settle();
    expect(t.value().node).toEqual({ status: "off" });
    expect(t.value().spaces.map((s) => [s.id, s.writable])).toEqual([
      [HOSTED_SPACE, false],
      [SYSTEM_SPACE, false],
    ]);
    expect(t.paths(HOSTED_SPACE)).toEqual(["docs/a.md"]);
    const id = t.value().files[0]!.id;
    expect(await t.client.call("drive.read", { file: id })).toEqual({
      bytes: new Uint8Array([104, 105]),
      mediaType: "text/markdown",
    });
    await expect(t.client.call("drive.delete", { files: [id] })).rejects.toMatchObject({
      code: "unavailable",
    });
  });
});

describe("Drive's System Files", () => {
  it("saves a memory file if it still holds what was read, and says when the Router changed it", async () => {
    const t = setup(null);
    t.host.api.on("GET", "/v1/comma/groups/grp_w1/drive/tree", { entries: [] });
    t.host.api.on("PUT", `${SYSTEM}/content`, (request) => {
      const body = request.body as { expected_hash?: string };
      if (body.expected_hash !== t.memory.hash) return json(409, { code: "conflict" });
      t.memory.hash = "h2";
      return json(200, { path: "/memory/index.md", size: 3, hash: t.memory.hash });
    });
    t.host.api.on("GET", `${SYSTEM}/content`, () =>
      json(200, {
        path: "/memory/index.md",
        content: "new",
        size: 3,
        hash: t.memory.hash,
      })
    );
    t.watch();
    await t.settle();
    await t.client.call("drive.write", {
      space: SYSTEM_SPACE,
      folderPath: "memory",
      name: "index.md",
      bytes: new TextEncoder().encode("abc"),
      expectedHash: "h1",
    });
    await t.settle();
    const saved = t.value().files.find((f) => f.id === "system:memory/index.md")!;
    expect(saved.system).toMatchObject({ hash: "h2" });
    // The Router writes it again: a save naming the old version is refused with the one now there.
    t.memory.hash = "h3";
    await expect(
      t.client.call("drive.write", {
        space: SYSTEM_SPACE,
        folderPath: "memory",
        name: "index.md",
        bytes: new TextEncoder().encode("old"),
        expectedHash: "h2",
      })
    ).rejects.toMatchObject({ code: "changed", detail: { hash: "h3" } });
    await t.settle();
    expect(
      t.value().files.find((f) => f.id === "system:memory/index.md")!.system
    ).toMatchObject({
      hash: "h3",
    });
  });

  it("replaces the Router's instructions if they still hold what was read, and clears them on delete", async () => {
    const t = setup(null);
    const instructions = { content: "Be kind.", hash: "i1" };
    t.host.api.on("GET", "/v1/comma/groups/grp_w1/drive/tree", { entries: [] });
    t.host.api.on("GET", `${SYSTEM}/instructions`, () => json(200, instructions));
    t.host.api.on("PUT", `${SYSTEM}/instructions`, (request) => {
      const body = request.body as { content: string; expected_hash?: string };
      if (body.expected_hash !== instructions.hash)
        return json(409, { code: "conflict" });
      instructions.content = body.content;
      instructions.hash = `i-${body.content}`;
      return json(200, instructions);
    });
    t.watch();
    await t.settle();
    const listed = () =>
      t.value().files.find((f) => f.id === "system:Instructions.md")!;
    expect(listed().system).toMatchObject({ kind: "instructions", hash: "i1" });
    await t.client.call("drive.write", {
      space: SYSTEM_SPACE,
      name: "Instructions.md",
      bytes: new TextEncoder().encode("Be brief."),
      expectedHash: "i1",
    });
    await t.settle();
    expect(listed().system).toMatchObject({ hash: "i-Be brief." });
    // An edit from the earlier read does not overwrite the saved one.
    await expect(
      t.client.call("drive.write", {
        space: SYSTEM_SPACE,
        name: "Instructions.md",
        bytes: new TextEncoder().encode("Be long."),
        expectedHash: "i1",
      })
    ).rejects.toMatchObject({ code: "changed", detail: { hash: "i-Be brief." } });
    await t.client.call("drive.delete", { files: ["system:Instructions.md"] });
    await t.settle();
    expect(instructions.content).toBe("");
    expect(listed().system).toMatchObject({ hash: "i-" });
  });
});

const TASK_FILES = "/v1/comma/groups/grp_w1/task-files";
const taskFile = (conversation: string, title: string, name: string, index = 0) => ({
  conversation_id: conversation,
  task_title: title,
  message_id: `msg-${conversation}`,
  seq: 1,
  index,
  type: "file",
  file_name: name,
  mime_type: null,
  size: 3,
  created_at: 50,
});

describe("Drive's Task Files", () => {
  it("lists the Group's Task files one folder per Task, read-only, and reads one from its Message", async () => {
    const t = setup(null);
    t.host.api.on("GET", "/v1/comma/groups/grp_w1/drive/tree", { entries: [] });
    t.host.api.on("GET", TASK_FILES, {
      data: [
        taskFile("cnv_aaaaaa111111", "Weekly / report", "summary.pdf"),
        taskFile("cnv_bbbbbb222222", "Export", "rows.csv", 2),
        taskFile("cnv_cccccc333333", "Export", "rows.csv"),
      ],
      next_cursor: null,
    });
    t.host.api.on(
      "GET",
      "/v1/comma/groups/grp_w1/conversations/cnv_bbbbbb222222/messages/msg-cnv_bbbbbb222222/attachments/2",
      () => ({ status: 200, headers: [], body: new Uint8Array([7, 8, 9]) })
    );
    t.watch();
    await t.settle();
    expect(t.value().spaces.find((s) => s.id === TASK_FILES_SPACE)).toMatchObject({
      remote: true,
      writable: false,
    });
    // Tasks that share a title each add the end of their id.
    expect(t.paths(TASK_FILES_SPACE)).toEqual([
      "Weekly - report/summary.pdf",
      "Export · 222222/rows.csv",
      "Export · 333333/rows.csv",
    ]);
    const rows = t.value().files.filter((f) => f.spaceId === TASK_FILES_SPACE);
    expect(rows.every((f) => !f.writable)).toBe(true);
    expect(await t.client.call("drive.read", { file: rows[1]!.id })).toEqual({
      bytes: new Uint8Array([7, 8, 9]),
      mediaType: "text/csv",
    });
    expect(await t.client.call("drive.versions", { file: rows[1]!.id })).toEqual([]);
  });

  it("shows no Task Files space while Comma cannot list them", async () => {
    const t = setup(null);
    t.host.api.on("GET", "/v1/comma/groups/grp_w1/drive/tree", { entries: [] });
    t.host.api.on("GET", TASK_FILES, json(503, { error: "task_files_indexing" }));
    t.watch();
    await t.settle();
    expect(t.value().spaces.map((s) => s.id)).not.toContain(TASK_FILES_SPACE);
    expect(t.value().spaces.map((s) => s.id)).toContain(SYSTEM_SPACE);
  });
});

describe("Drive's Task Files across workspaces", () => {
  it("shows no Task files of the workspace before when the new one's cannot be listed", async () => {
    const t = setup(null);
    t.host.api.on("GET", WORKSPACES, {
      data: [
        { id: "w1", group_id: "grp_w1", name: "One" },
        { id: "w2", group_id: "grp_w2", name: "Two" },
      ],
    });
    for (const group of ["grp_w1", "grp_w2"])
      t.host.api.on("GET", `/v1/comma/groups/${group}/drive/tree`, { entries: [] });
    t.host.api.on("GET", "/v1/comma/workspaces/w2/skills", { data: [] });
    t.host.api.on("GET", TASK_FILES, {
      data: [taskFile("cnv_aaaaaa111111", "Report", "summary.pdf")],
      next_cursor: null,
    });
    t.host.api.on(
      "GET",
      "/v1/comma/groups/grp_w2/task-files",
      json(503, { error: "task_files_indexing" })
    );
    t.watch();
    await t.settle();
    expect(t.paths(TASK_FILES_SPACE)).toEqual(["Report/summary.pdf"]);

    await t.client.call("workspace.select", { workspace: "w2" });
    await t.settle(DRIVE_REFRESH_MS);
    expect(t.value().spaces.map((s) => s.id)).not.toContain(TASK_FILES_SPACE);
    expect(t.paths(TASK_FILES_SPACE)).toEqual([]);
  });

  it("reloads to ready or error even when the host restart read rejects transiently", async () => {
    const t = setup();
    t.drive.put("drive", [file("a.txt", 1)]);
    const origRun = t.drive.run.bind(t.drive);
    let failRestartOnce = true;
    t.drive.run = ((
      op: Parameters<typeof origRun>[0],
      input: Parameters<typeof origRun>[1]
    ) => {
      if (op === "restart" && failRestartOnce) {
        failRestartOnce = false;
        return Effect.fail(new HostError("transient pinLs failure"));
      }
      return (origRun as (o: unknown, i: unknown) => unknown)(op, input);
    }) as typeof t.drive.run;

    t.watch();
    await t.settle();
    await t.client.call("drive.restart", {});
    await t.settle();
    expect(t.value().node).toEqual({ status: "ready" });
    expect(t.value().files.map((f) => f.name)).toContain("a.txt");
  });

  it("stays fail-closed while cold-start node.state is starting/failing, preserves pendingZone across workspace switches, bounds 503/null org_slug verification, and aborts mid-read on workspace switch", async () => {
    // 1) Cold-start node.state in "starting" empty-domain stays fail-closed until node.onChange reports ready + key:.
    const drive = new FakeLocalDrive();
    drive.status = "starting";
    drive.domain = "";
    drive.origin = "";
    drive.origins = [];
    drive.put("drive", [file("local-only.md", 1)]);
    const host = new FakeHost();
    host.localDrive = drive;
    host.api.on("GET", WORKSPACES, {
      data: [
        { id: "wsp_a", group_id: "grp_a", name: "Personal A", kind: "standard" },
        { id: "wsp_b", group_id: "grp_b", name: "Personal B", kind: "standard" },
      ],
    });
    for (const g of ["grp_a", "grp_b"]) {
      host.api.on("GET", `/v1/comma/groups/${g}/system-files`, {
        files: [],
        next_cursor: null,
      });
      host.api.on("GET", `/v1/comma/groups/${g}/system-files/instructions`, {
        content: "",
      });
      host.api.on("GET", `/v1/comma/groups/${g}/task-files`, {
        data: [],
        next_cursor: null,
      });
    }
    for (const w of ["wsp_a", "wsp_b"]) {
      host.api.on("GET", `/v1/comma/workspaces/${w}/skills`, { data: [] });
    }
    host.api.on("GET", "/v1/comma/groups/grp_a/drive/tree", {
      entries: [{ path: "cloud-a.md", size: 5, modified_at: 100 }],
      truncated: false,
    });
    host.api.on("GET", "/v1/comma/groups/grp_b/drive/tree", {
      entries: [{ path: "cloud-b.md", size: 5, modified_at: 100 }],
      truncated: false,
    });
    const core = startTestCore(host);
    const client = new CoreClient(inProcessOpener(core, host), {
      schedule: () => undefined,
    });
    core.observeSession(signedIn("user-1"));
    const settle = (ms = 0) =>
      host.time!.pass(ms + COALESCE_MS + 10, ms >= 10_000 ? 1_000 : 10);
    try {
      const scopes: string[][] = [];
      client.subscribe(
        { topic: "workspaces" },
        () => undefined,
        () => undefined
      );
      client.subscribe(
        { topic: "driveLocalScope" },
        (v) => scopes.push([...(v as { workspaceIds: string[] }).workspaceIds]),
        () => undefined
      );
      await settle();
      // Starting with empty domain is Unknown -> fail-closed!
      expect(scopes.at(-1)).toEqual([]);

      // Now node becomes ready with key: -> observed as Unbound -> wsp_a allowed!
      drive.status = "ready";
      drive.origin = "key:dev1";
      drive.origins = ["key:dev1"];
      host.api.on("GET", STATUS, (req) => {
        const url = new URL(req.path, "https://api.comma.test");
        const ws = url.searchParams.get("workspace_id");
        if (ws === "wsp_a") return json(200, { status: "ready", org_slug: "comma-a" });
        return json(503, { error: "busy" });
      });
      host.api.on("PUT", DEVICE, { domain: "default.comma-a.sync.test" });
      const origRun = drive.run.bind(drive);
      drive.run = ((
        op: Parameters<typeof origRun>[0],
        input: Parameters<typeof origRun>[1]
      ) => {
        if (op === "setDomain") {
          drive.status = "starting";
          drive.domain = "";
          drive.origin = "";
          return drive.state;
        }
        return (origRun as (o: unknown, i: unknown) => unknown)(op, input);
      }) as typeof drive.run;
      drive.change();
      await settle();
      expect(host.api.seen("PUT", DEVICE)).toHaveLength(1);
      expect(scopes.at(-1)).toEqual(["wsp_a"]);

      // 2) While wsp_a is in pendingZone waiting for DNS, switching to wsp_b or calling drive.refresh
      //    must keep ownership on wsp_a and NOT let wsp_b steal local drive!
      await client.call("workspace.select", { workspace: "wsp_b" });
      await settle();
      expect(scopes.at(-1)).toEqual(["wsp_a"]);
      expect(core.drive.workspaceUsesLocalDrive("wsp_b")).toBe(false);
      await client.call("drive.refresh", {});
      await settle();
      expect(scopes.at(-1)).toEqual(["wsp_a"]);
      expect(core.drive.workspaceUsesLocalDrive("wsp_b")).toBe(false);
      expect(host.api.seen("PUT", DEVICE)).toHaveLength(1);

      // 3) Mid-read workspace switch aborts DriveFiles.#read without returning stale bytes.
      drive.status = "ready";
      drive.domain = "default.comma-a.sync.test";
      drive.origin = "studio@default.comma-a.sync.test";
      drive.origins = ["studio@default.comma-a.sync.test"];
      drive.change();
      await client.call("workspace.select", { workspace: "wsp_a" });
      await settle();
      let driveVal: DriveValue | undefined;
      client.subscribe(
        { topic: "drive" },
        (v) => (driveVal = v as DriveValue),
        () => undefined
      );
      await settle();
      const localFile = driveVal!.files.find((f) => f.name === "local-only.md")!;
      expect(localFile).toBeDefined();
      let releaseRead: (() => void) | undefined;
      drive.run = ((
        op: Parameters<typeof origRun>[0],
        input: Parameters<typeof origRun>[1]
      ) => {
        if (op === "read") {
          return Effect.callback<unknown, HostError>((resume) => {
            releaseRead = () =>
              resume(
                Effect.succeed({
                  content: new TextEncoder().encode("secret"),
                  contentRoot: "root-secret",
                  eof: true,
                  length: 6,
                  offset: 0,
                  size: 6,
                })
              );
          });
        }
        return (origRun as (o: unknown, i: unknown) => unknown)(op, input);
      }) as typeof drive.run;
      const readPromise = client.call("drive.read", { file: localFile.id });
      await settle();
      await client.call("workspace.select", { workspace: "wsp_b" });
      releaseRead?.();
      await expect(readPromise).rejects.toThrow(/unavailable/i);
    } finally {
      client.close();
      core.close();
    }
  });

  it("recovers cold-start error without knownKey via restart, defers /drive/tree while starting, resets to Unknown on empty-domain sign-out, rolls back rejected setDomain, and caps org_slug verify retries", async () => {
    // 1) Cold-start error (origin="", domain="") without knownKey on Home self-heals via restart -> key: -> enroll.
    const drive1 = new FakeLocalDrive();
    drive1.status = "error";
    drive1.domain = "";
    drive1.origin = "";
    drive1.origins = [];
    const origRun1 = drive1.run.bind(drive1);
    drive1.run = ((
      op: Parameters<typeof origRun1>[0],
      input: Parameters<typeof origRun1>[1]
    ) => {
      if (op === "restart") {
        drive1.status = "ready";
        drive1.origin = "key:coldkey1";
        drive1.origins = ["key:coldkey1"];
        return drive1.state;
      }
      if (op === "setDomain") {
        drive1.status = "ready";
        drive1.domain = "w1.sync.test";
        drive1.origin = "studio@w1.sync.test";
        drive1.origins = ["studio@w1.sync.test"];
        return drive1.state;
      }
      return (origRun1 as (o: unknown, i: unknown) => unknown)(op, input);
    }) as typeof drive1.run;
    const t1 = setup(drive1);
    drive1.status = "error";
    drive1.domain = "";
    drive1.origin = "";
    drive1.origins = [];
    t1.host.api.on("GET", STATUS, { status: "ready", org_slug: "comma-w1" });
    t1.host.api.on("PUT", DEVICE, { domain: "w1.sync.test" });
    t1.client.subscribe(
      { topic: "workspaces" },
      () => undefined,
      () => undefined
    );
    await t1.settle();
    expect(t1.host.api.seen("PUT", DEVICE)).toHaveLength(1);
    expect(drive1.domain).toBe("w1.sync.test");

    // 2) Cold-start starting (domain="", origin="") on Drive page shows status="starting" and skips /drive/tree.
    const drive2 = new FakeLocalDrive();
    drive2.status = "starting";
    drive2.domain = "";
    drive2.origin = "";
    drive2.origins = [];
    const t2 = setup(drive2);
    drive2.status = "starting";
    drive2.domain = "";
    drive2.origin = "";
    drive2.origins = [];
    t2.watch();
    await t2.settle();
    expect(t2.value().node.status).toBe("starting");
    expect(t2.host.api.seen("GET", "/v1/comma/groups/grp_w1/drive/tree")).toHaveLength(
      0
    );

    // 3) Empty-domain sign-out during name-wait resets to Unknown for User 2; late User 1 domain hits cross-account ledger.
    const drive3 = new FakeLocalDrive();
    drive3.status = "ready";
    drive3.domain = "";
    drive3.origin = "key:u1key";
    drive3.origins = ["key:u1key"];
    const origRun3 = drive3.run.bind(drive3);
    drive3.run = ((
      op: Parameters<typeof origRun3>[0],
      input: Parameters<typeof origRun3>[1]
    ) => {
      if (op === "setDomain") {
        drive3.status = "starting";
        drive3.domain = "";
        drive3.origin = "";
        return drive3.state;
      }
      return (origRun3 as (o: unknown, i: unknown) => unknown)(op, input);
    }) as typeof drive3.run;
    const host3 = new FakeHost();
    host3.localDrive = drive3;
    host3.api.on("GET", WORKSPACES, {
      data: [{ id: "wsp_1", group_id: "grp_1", name: "Personal", kind: "standard" }],
    });
    host3.api.on("GET", STATUS, { status: "ready", org_slug: "comma-wsp1" });
    host3.api.on("PUT", DEVICE, { domain: "default.comma-wsp1.sync.test" });
    const core3 = startTestCore(host3);
    const client3 = new CoreClient(inProcessOpener(core3, host3), {
      schedule: () => undefined,
    });
    const settle3 = (ms = 0) =>
      host3.time!.pass(ms + COALESCE_MS + 10, ms >= 10_000 ? 1_000 : 10);
    try {
      core3.observeSession(signedIn("user-1"));
      const scopes3: string[][] = [];
      client3.subscribe(
        { topic: "workspaces" },
        () => undefined,
        () => undefined
      );
      client3.subscribe(
        { topic: "driveLocalScope" },
        (v) => scopes3.push([...(v as { workspaceIds: string[] }).workspaceIds]),
        () => undefined
      );
      await settle3();
      expect(host3.api.seen("PUT", DEVICE)).toHaveLength(1);
      // Switch from User 1 to User 2 while daemon is still in starting (empty domain).
      core3.observeSession({ ...signedIn("user-2"), generation: 2 });
      await settle3();
      expect(core3.drive.workspaceUsesLocalDrive("wsp_1")).toBe(false);
      expect(scopes3.at(-1)).toEqual([]);
      expect(host3.api.seen("PUT", DEVICE)).toHaveLength(1);
      // Late User 1 domain arrives -> User 2 matches persisted cross-account owner ledger and stays isolated.
      drive3.status = "ready";
      drive3.domain = "default.comma-wsp1.sync.test";
      drive3.origin = "studio@default.comma-wsp1.sync.test";
      drive3.origins = ["studio@default.comma-wsp1.sync.test"];
      drive3.change();
      await settle3();
      expect(core3.drive.workspaceUsesLocalDrive("wsp_1")).toBe(false);
      expect(scopes3.at(-1)).toEqual([]);
    } finally {
      client3.close();
      core3.close();
    }

    // 4) Pre-persistence setDomain rejection rolls back #pendingZone so workspace B can enroll.
    const drive4 = new FakeLocalDrive();
    drive4.status = "ready";
    drive4.domain = "";
    drive4.origin = "key:rbkey";
    drive4.origins = ["key:rbkey"];
    let failFirstSetDomain = true;
    const origRun4 = drive4.run.bind(drive4);
    drive4.run = ((
      op: Parameters<typeof origRun4>[0],
      input: Parameters<typeof origRun4>[1]
    ) => {
      if (op === "setDomain") {
        if (failFirstSetDomain) {
          failFirstSetDomain = false;
          return Effect.fail(new HostError("synch domain set failed"));
        }
        drive4.status = "ready";
        drive4.domain = "wsp_b.sync.test";
        drive4.origin = "studio@wsp_b.sync.test";
        drive4.origins = ["studio@wsp_b.sync.test"];
        return drive4.state;
      }
      return (origRun4 as (o: unknown, i: unknown) => unknown)(op, input);
    }) as typeof drive4.run;
    const host4 = new FakeHost();
    host4.localDrive = drive4;
    host4.api.on("GET", WORKSPACES, {
      data: [
        { id: "wsp_a", group_id: "grp_a", name: "Personal A", kind: "standard" },
        { id: "wsp_b", group_id: "grp_b", name: "Personal B", kind: "standard" },
      ],
    });
    host4.api.on("GET", STATUS, { status: "ready" });
    host4.api.on("PUT", DEVICE, (req) => {
      const body = (req.body ?? {}) as { workspace_id?: string };
      return json(200, { domain: `${body.workspace_id ?? "w"}.sync.test` });
    });
    const core4 = startTestCore(host4);
    const client4 = new CoreClient(inProcessOpener(core4, host4), {
      schedule: () => undefined,
    });
    const settle4 = (ms = 0) =>
      host4.time!.pass(ms + COALESCE_MS + 10, ms >= 10_000 ? 1_000 : 10);
    try {
      core4.observeSession(signedIn("user-4"));
      client4.subscribe(
        { topic: "workspaces" },
        () => undefined,
        () => undefined
      );
      await settle4();
      expect(host4.api.seen("PUT", DEVICE)).toHaveLength(1);
      // Switch to wsp_b: because wsp_a's setDomain rejected before persisting, wsp_b can enroll immediately.
      await client4.call("workspace.select", { workspace: "wsp_b" });
      await settle4();
      expect(host4.api.seen("PUT", DEVICE)).toHaveLength(2);
      expect(drive4.domain).toBe("wsp_b.sync.test");
    } finally {
      client4.close();
      core4.close();
    }

    // 5) domain_persisted: error preserves #pendingZone (ws_b blocked), storageSet failure blocks setDomain
    //    until retry succeeds, cold-start starting->unavailable loads deferred /drive/tree, and org_slug 503
    //    exhausts after 7 rounds without re-running on workspaces updates.
    const drive5 = new FakeLocalDrive();
    drive5.status = "ready";
    drive5.domain = "";
    drive5.origin = "key:perskey";
    drive5.origins = ["key:perskey"];
    let setDomainCount5 = 0;
    const origRun5 = drive5.run.bind(drive5);
    drive5.run = ((
      op: Parameters<typeof origRun5>[0],
      input: Parameters<typeof origRun5>[1]
    ) => {
      if (op === "setDomain") {
        setDomainCount5 += 1;
        if (setDomainCount5 === 1) {
          return Effect.fail(
            new HostError("domain_persisted: synch daemon stop failed")
          );
        }
        return Effect.fail(new HostError("control socket refused"));
      }
      return (origRun5 as (o: unknown, i: unknown) => unknown)(op, input);
    }) as typeof drive5.run;
    const host5 = new FakeHost();
    host5.localDrive = drive5;
    let failStorageSetOnce = true;
    const origStorageSet = host5.storageSet.bind(host5);
    host5.storageSet = (k, v) => {
      if (k === "comma.drive.nodeOwners" && failStorageSetOnce) {
        failStorageSetOnce = false;
        return Effect.fail(new HostError("disk full"));
      }
      return origStorageSet(k, v);
    };
    host5.api.on("GET", WORKSPACES, {
      data: [
        { id: "wsp_a", group_id: "grp_a", name: "Personal A", kind: "standard" },
        { id: "wsp_b", group_id: "grp_b", name: "Personal B", kind: "standard" },
      ],
    });
    host5.api.on("GET", STATUS, { status: "ready" });
    host5.api.on("PUT", DEVICE, { domain: "wsp_a.sync.test" });
    const core5 = startTestCore(host5);
    const client5 = new CoreClient(inProcessOpener(core5, host5), {
      schedule: () => undefined,
    });
    const settle5 = (ms = 0) =>
      host5.time!.pass(ms + COALESCE_MS + 10, ms >= 10_000 ? 1_000 : 10);
    try {
      core5.observeSession(signedIn("user-5"));
      client5.subscribe(
        { topic: "workspaces" },
        () => undefined,
        () => undefined
      );
      await settle5();
      // First attempt failed storageSet -> setDomain MUST NOT have been called!
      expect(host5.api.seen("PUT", DEVICE)).toHaveLength(1);
      expect(setDomainCount5).toBe(0);
      // After 5s backoff retry, storageSet succeeds and setDomain runs (1st fails with domain_persisted:).
      await settle5(DRIVE_ENROLL_RETRY_MS[0]!);
      expect(setDomainCount5).toBe(1);
      // 2nd retry fails with a plain non-persisted error -> monotonic #pendingPersisted latch MUST STILL preserve #pendingZone!
      await settle5(DRIVE_ENROLL_RETRY_MS[1]!);
      expect(setDomainCount5).toBe(2);
      const putsBeforeWspB5 = host5.api.seen("PUT", DEVICE).length;
      await client5.call("workspace.select", { workspace: "wsp_b" });
      await settle5();
      expect(core5.drive.workspaceUsesLocalDrive("wsp_b")).toBe(false);
      expect(host5.api.seen("PUT", DEVICE)).toHaveLength(putsBeforeWspB5);
    } finally {
      client5.close();
      core5.close();
    }

    // 5b) Home page (no `drive` subscription): post-persist setDomain leaves daemon in error ->
    //     (i) online: next backoff retries PUT + setDomain (which starts the persisted daemon -> ready + domain),
    //     (ii) API 503 offline: next backoff falls back to `restart` (which starts the persisted daemon -> ready + domain).
    const drive5b = new FakeLocalDrive();
    drive5b.status = "ready";
    drive5b.domain = "";
    drive5b.origin = "key:homerec";
    drive5b.origins = ["key:homerec"];
    let setDomainCalls5b = 0;
    let restartCalls5b = 0;
    const origRun5b = drive5b.run.bind(drive5b);
    drive5b.run = ((
      op: Parameters<typeof origRun5b>[0],
      input: Parameters<typeof origRun5b>[1]
    ) => {
      if (op === "setDomain") {
        setDomainCalls5b += 1;
        if (setDomainCalls5b === 1) {
          drive5b.status = "error";
          drive5b.origin = "";
          drive5b.origins = [];
          return Effect.fail(new HostError("domain_persisted: daemon start failed"));
        }
        drive5b.status = "ready";
        drive5b.domain = "w1.sync.test";
        drive5b.origin = "studio@w1.sync.test";
        drive5b.origins = ["studio@w1.sync.test"];
        return drive5b.state;
      }
      if (op === "restart") {
        restartCalls5b += 1;
        drive5b.status = "ready";
        drive5b.domain = "w1.sync.test";
        drive5b.origin = "studio@w1.sync.test";
        drive5b.origins = ["studio@w1.sync.test"];
        return drive5b.state;
      }
      return (origRun5b as (o: unknown, i: unknown) => unknown)(op, input);
    }) as typeof drive5b.run;
    const host5b = new FakeHost();
    host5b.localDrive = drive5b;
    host5b.api.on("GET", WORKSPACES, {
      data: [{ id: "w1", group_id: "grp_w1", name: "One", kind: "standard" }],
    });
    host5b.api.on("GET", STATUS, { status: "ready" });
    host5b.api.on("PUT", DEVICE, { domain: "w1.sync.test" });
    const core5b = startTestCore(host5b);
    const client5b = new CoreClient(inProcessOpener(core5b, host5b), {
      schedule: () => undefined,
    });
    const settle5b = (ms = 0) =>
      host5b.time!.pass(ms + COALESCE_MS + 10, ms >= 10_000 ? 1_000 : 10);
    try {
      core5b.observeSession(signedIn("user-5b"));
      client5b.subscribe(
        { topic: "workspaces" },
        () => undefined,
        () => undefined
      );
      await settle5b();
      expect(drive5b.status).toBe("error");
      expect(setDomainCalls5b).toBe(1);
      expect(restartCalls5b).toBe(0);
      await settle5b(DRIVE_ENROLL_RETRY_MS[0]!);
      expect(host5b.api.seen("PUT", DEVICE)).toHaveLength(2);
      expect(setDomainCalls5b).toBe(2);
      expect(restartCalls5b).toBe(0);
      expect(drive5b.status).toBe("ready");
      expect(drive5b.domain).toBe("w1.sync.test");
      expect(core5b.drive.workspaceUsesLocalDrive("w1")).toBe(true);
    } finally {
      client5b.close();
      core5b.close();
    }

    // 5b-ii) API 503 offline after post-persist setDomain error -> falls back to restart and recovers.
    const drive5bOff = new FakeLocalDrive();
    drive5bOff.status = "ready";
    drive5bOff.domain = "";
    drive5bOff.origin = "key:homerecoff";
    drive5bOff.origins = ["key:homerecoff"];
    let restartCalls5bOff = 0;
    let statusCalls5bOff = 0;
    const origRun5bOff = drive5bOff.run.bind(drive5bOff);
    drive5bOff.run = ((
      op: Parameters<typeof origRun5bOff>[0],
      input: Parameters<typeof origRun5bOff>[1]
    ) => {
      if (op === "setDomain") {
        drive5bOff.status = "error";
        drive5bOff.origin = "";
        drive5bOff.origins = [];
        return Effect.fail(new HostError("domain_persisted: daemon start failed"));
      }
      if (op === "restart") {
        restartCalls5bOff += 1;
        drive5bOff.status = "ready";
        drive5bOff.domain = "w1.sync.test";
        drive5bOff.origin = "studio@w1.sync.test";
        drive5bOff.origins = ["studio@w1.sync.test"];
        return drive5bOff.state;
      }
      return (origRun5bOff as (o: unknown, i: unknown) => unknown)(op, input);
    }) as typeof drive5bOff.run;
    const host5bOff = new FakeHost();
    host5bOff.localDrive = drive5bOff;
    host5bOff.api.on("GET", WORKSPACES, {
      data: [{ id: "w1", group_id: "grp_w1", name: "One", kind: "standard" }],
    });
    host5bOff.api.on("GET", STATUS, () => {
      statusCalls5bOff += 1;
      if (statusCalls5bOff === 1) return json(200, { status: "ready" });
      return json(503, { error: "offline" });
    });
    host5bOff.api.on("PUT", DEVICE, { domain: "w1.sync.test" });
    const core5bOff = startTestCore(host5bOff);
    const client5bOff = new CoreClient(inProcessOpener(core5bOff, host5bOff), {
      schedule: () => undefined,
    });
    const settle5bOff = (ms = 0) =>
      host5bOff.time!.pass(ms + COALESCE_MS + 10, ms >= 10_000 ? 1_000 : 10);
    try {
      core5bOff.observeSession(signedIn("user-5b-off"));
      client5bOff.subscribe(
        { topic: "workspaces" },
        () => undefined,
        () => undefined
      );
      await settle5bOff();
      expect(drive5bOff.status).toBe("error");
      expect(restartCalls5bOff).toBe(0);
      await settle5bOff(DRIVE_ENROLL_RETRY_MS[0]!);
      expect(restartCalls5bOff).toBe(1);
      expect(drive5bOff.status).toBe("ready");
      expect(drive5bOff.domain).toBe("w1.sync.test");
      expect(core5bOff.drive.workspaceUsesLocalDrive("w1")).toBe(true);
    } finally {
      client5bOff.close();
      core5bOff.close();
    }

    // 6) Cold-start starting on Drive page defers /drive/tree, then transitioning to unavailable fetches /drive/tree.
    const drive6 = new FakeLocalDrive();
    const t6 = setup(drive6);
    drive6.status = "starting";
    drive6.domain = "";
    drive6.origin = "";
    drive6.origins = [];
    t6.host.api.on("GET", "/v1/comma/groups/grp_w1/drive/tree", {
      entries: [
        {
          path: "fallback.md",
          name: "fallback.md",
          kind: "file",
          size: 4,
          mime_type: "text/markdown",
          modified_at: 100,
        },
      ],
      truncated: false,
    });
    t6.watch();
    await t6.settle();
    expect(t6.host.api.seen("GET", "/v1/comma/groups/grp_w1/drive/tree")).toHaveLength(
      0
    );
    drive6.status = "unavailable";
    drive6.reason = "binary missing";
    drive6.change();
    await t6.settle(DRIVE_POLL_MS);
    expect(t6.host.api.seen("GET", "/v1/comma/groups/grp_w1/drive/tree")).toHaveLength(
      1
    );
    expect(t6.value().files.some((f) => f.name === "fallback.md")).toBe(true);

    // 7) org_slug 503 across 3 standard workspaces [wsp_a, wsp_b, wsp_c] is strictly capped at
    //    DRIVE_VERIFY_MAX_REQUESTS (14) total GET /status requests and stays capped across workspaces updates.
    const drive7 = new FakeLocalDrive();
    const host7 = new FakeHost();
    host7.localDrive = drive7;
    drive7.status = "ready";
    drive7.domain = "default.comma-opaque99.sync.test";
    drive7.origin = "studio@default.comma-opaque99.sync.test";
    drive7.origins = ["studio@default.comma-opaque99.sync.test"];
    host7.api.on("GET", WORKSPACES, {
      data: [
        { id: "wsp_a", group_id: "grp_a", name: "Personal A", kind: "standard" },
        { id: "wsp_b", group_id: "grp_b", name: "Personal B", kind: "standard" },
        { id: "wsp_c", group_id: "grp_c", name: "Personal C", kind: "standard" },
      ],
    });
    host7.api.on("GET", STATUS, json(503, { error: "busy" }));
    const core7 = startTestCore(host7);
    const client7 = new CoreClient(inProcessOpener(core7, host7), {
      schedule: () => undefined,
    });
    const settle7 = (ms = 0) =>
      host7.time!.pass(ms + COALESCE_MS + 10, ms >= 10_000 ? 1_000 : 10);
    try {
      core7.observeSession(signedIn("user-7"));
      client7.subscribe(
        { topic: "workspaces" },
        () => undefined,
        () => undefined
      );
      await settle7();
      for (const waitMs of DRIVE_ENROLL_RETRY_MS) {
        await settle7(waitMs);
      }
      const totalBefore = host7.api.seen("GET", STATUS).length;
      expect(totalBefore).toBe(DRIVE_VERIFY_MAX_REQUESTS);
      // Refreshing workspaces and advancing past the last backoff must NOT send a 15th request.
      await core7.workspaces.refresh().pipe(Effect.runPromise);
      await settle7(DRIVE_ENROLL_RETRY_MS[DRIVE_ENROLL_RETRY_MS.length - 1]! + 10_000);
      expect(host7.api.seen("GET", STATUS)).toHaveLength(DRIVE_VERIFY_MAX_REQUESTS);
    } finally {
      client7.close();
      core7.close();
    }

    // 8) Corrupt / unreadable comma.drive.nodeOwners ledger stays fail-closed and never overwrites storage.
    for (const mode of ["throw", "corrupt"] as const) {
      const drive8 = new FakeLocalDrive();
      drive8.status = "ready";
      drive8.domain = "wsp_a.sync.test";
      drive8.origin = "studio@wsp_a.sync.test";
      drive8.origins = ["studio@wsp_a.sync.test"];
      const host8 = new FakeHost();
      host8.localDrive = drive8;
      let storageWrites8 = 0;
      const origGet8 = host8.storageGet.bind(host8);
      const origSet8 = host8.storageSet.bind(host8);
      host8.storageGet = (k) => {
        if (k === "comma.drive.nodeOwners") {
          return mode === "throw"
            ? Effect.fail(new HostError("io error"))
            : Effect.succeed(new TextEncoder().encode("{not-valid-json"));
        }
        return origGet8(k);
      };
      host8.storageSet = (k, v) => {
        if (k === "comma.drive.nodeOwners") storageWrites8 += 1;
        return origSet8(k, v);
      };
      host8.api.on("GET", WORKSPACES, {
        data: [
          { id: "wsp_a", group_id: "grp_a", name: "Personal A", kind: "standard" },
        ],
      });
      const core8 = startTestCore(host8);
      const client8 = new CoreClient(inProcessOpener(core8, host8), {
        schedule: () => undefined,
      });
      const settle8 = (ms = 0) =>
        host8.time!.pass(ms + COALESCE_MS + 10, ms >= 10_000 ? 1_000 : 10);
      try {
        core8.observeSession(signedIn(`user-8-${mode}`));
        client8.subscribe(
          { topic: "workspaces" },
          () => undefined,
          () => undefined
        );
        await settle8();
        expect(core8.drive.workspaceUsesLocalDrive("wsp_a")).toBe(false);
        expect(storageWrites8).toBe(0);
      } finally {
        client8.close();
        core8.close();
      }
    }
  });

  it("keeps ready state with empty domain and empty origin unobserved until a non-empty origin is reported", async () => {
    const drive = new FakeLocalDrive();
    drive.put("drive", [file("local-only.md", 1)]);
    const t = setup(drive);
    drive.status = "ready";
    drive.domain = "";
    drive.origin = "";
    drive.origins = [];
    t.host.api.on("GET", "/v1/comma/groups/grp_w1/drive/tree", {
      entries: [
        {
          path: "cloud-only.md",
          name: "cloud-only.md",
          kind: "file",
          size: 8,
          mime_type: "text/markdown",
          modified_at: 100,
        },
      ],
      truncated: false,
    });
    t.watch();
    await t.settle(DRIVE_POLL_MS);
    expect(t.core.drive.workspaceUsesLocalDrive("w1")).toBe(false);
    expect(t.value().files.some((f) => f.name === "cloud-only.md")).toBe(true);
    expect(t.value().files.some((f) => f.name === "local-only.md")).toBe(false);

    drive.origin = "key:abc";
    drive.origins = ["key:abc"];
    drive.change();
    await t.settle(DRIVE_POLL_MS);
    expect(t.core.drive.workspaceUsesLocalDrive("w1")).toBe(true);
    expect(t.value().files.some((f) => f.name === "local-only.md")).toBe(true);
  });

  it("B8: never issues a duplicate restart when show -> stop -> show happens while a background cold-start restart is in flight", async () => {
    const drive = new FakeLocalDrive();
    drive.status = "error";
    drive.reason = "daemon failed to start";
    drive.domain = "";
    drive.origin = "";
    drive.origins = [];
    drive.put("drive", [file("recovered.md", 4)]);

    let restartCalls = 0;
    let releaseRestart: (() => void) | null = null;
    const origRun = drive.run.bind(drive);
    drive.run = ((
      op: Parameters<typeof origRun>[0],
      input: Parameters<typeof origRun>[1]
    ) => {
      if (op === "restart") {
        restartCalls += 1;
        drive.ran.push([op, input]);
        return Effect.callback<unknown, HostError>((resume) => {
          releaseRestart = () => {
            drive.status = "ready";
            drive.domain = "w1.sync.test";
            drive.origin = "studio@w1.sync.test";
            drive.origins = ["studio@w1.sync.test"];
            drive.reason = "";
            resume(drive.state);
          };
        });
      }
      return (origRun as (o: unknown, i: unknown) => unknown)(op, input);
    }) as typeof drive.run;

    const host = new FakeHost();
    host.localDrive = drive;
    host.api.on("GET", WORKSPACES, {
      data: [{ id: "w1", group_id: "grp_w1", name: "One", kind: "standard" }],
    });
    const core = startTestCore(host);
    const client = new CoreClient(inProcessOpener(core, host), {
      schedule: () => undefined,
    });
    const settle = (ms = 0) =>
      host.time!.pass(ms + COALESCE_MS + 10, ms >= 10_000 ? 1_000 : 10);
    let driveVal: DriveValue | undefined;
    try {
      core.observeSession(signedIn("user-b8"));
      // Home only: background controller sees cold-start error without key and starts 1st restart (held in flight).
      client.subscribe(
        { topic: "workspaces" },
        () => undefined,
        () => undefined
      );
      await settle();
      expect(restartCalls).toBe(1);
      expect(releaseRestart).not.toBeNull();

      // Open Drive (#show), unsubscribe and let source stop() fire (+60s linger), then open Drive again (#show):
      // while the 1st restart is still in flight, zero duplicate restarts may be sent.
      const unsub1 = client.subscribe(
        { topic: "drive" },
        (v) => (driveVal = v as DriveValue),
        () => undefined
      );
      await settle(DRIVE_POLL_MS);
      expect(restartCalls).toBe(1);
      expect(driveVal?.node.status).toBe("starting");

      unsub1();
      await host.time!.pass(60_000, 1_000);
      expect(restartCalls).toBe(1);

      client.subscribe(
        { topic: "drive" },
        (v) => (driveVal = v as DriveValue),
        () => undefined
      );
      await settle(DRIVE_POLL_MS);
      expect(restartCalls).toBe(1);

      // Complete the single in-flight restart -> converges cleanly to ready without any 2nd restart.
      releaseRestart!();
      await settle();
      expect(restartCalls).toBe(1);
      expect(drive.domain).toBe("w1.sync.test");
      expect(core.drive.workspaceUsesLocalDrive("w1")).toBe(true);
      expect(driveVal?.node.status).toBe("ready");
      expect(driveVal?.files.some((f) => f.name === "recovered.md")).toBe(true);
    } finally {
      client.close();
      core.close();
    }
  });

  it("B9: cancels post-PUT setDomain if the same-account session lease rotates before setDomain, then converges on the new lease", async () => {
    const drive = new FakeLocalDrive();
    drive.status = "ready";
    drive.domain = "";
    drive.origin = "key:b9key";
    drive.origins = ["key:b9key"];

    const host = new FakeHost();
    host.localDrive = drive;
    host.api.on("GET", WORKSPACES, {
      data: [{ id: "w1", group_id: "grp_w1", name: "One", kind: "standard" }],
    });
    host.api.on("GET", STATUS, { status: "ready", org_slug: "comma-w1" });
    let putCalls = 0;
    host.api.on("PUT", DEVICE, () => {
      putCalls += 1;
      return json(200, {
        domain: putCalls === 1 ? "stale-lease1.sync.test" : "fresh-lease2.sync.test",
      });
    });

    const core = startTestCore(host);
    const client = new CoreClient(inProcessOpener(core, host), {
      schedule: () => undefined,
    });
    const settle = (ms = 0) =>
      host.time!.pass(ms + COALESCE_MS + 10, ms >= 10_000 ? 1_000 : 10);

    // Intercept storageSet right after lease-1 PUT resolves (before recordDomainOwnerEffect finishes / setDomain runs)
    // and rotate the same-account session lease from generation 1 -> 2.
    let rotated = false;
    const origStorageSet = host.storageSet.bind(host);
    host.storageSet = (k, v) => {
      if (k === "comma.drive.nodeOwners" && !rotated) {
        rotated = true;
        return Effect.suspend(() => {
          core.observeSession(
            signedIn("user-b9", {
              sessionId: "session-user-b9-2",
              generation: 2,
            })
          );
          return origStorageSet(k, v);
        });
      }
      return origStorageSet(k, v);
    };

    try {
      core.observeSession(
        signedIn("user-b9", {
          sessionId: "session-user-b9-1",
          generation: 1,
        })
      );
      client.subscribe(
        { topic: "workspaces" },
        () => undefined,
        () => undefined
      );
      await settle();

      const setDomainCalls = drive.ran.filter(([op]) => op === "setDomain");
      expect(rotated).toBe(true);
      expect(putCalls).toBe(2);
      expect(setDomainCalls).toEqual([
        ["setDomain", { domain: "fresh-lease2.sync.test" }],
      ]);
      expect(drive.domain).toBe("fresh-lease2.sync.test");
      expect(core.drive.workspaceUsesLocalDrive("w1")).toBe(true);
      const rawOwners = host.storage.get("comma.drive.nodeOwners");
      expect(rawOwners).toBeDefined();
      const owners = JSON.parse(new TextDecoder().decode(rawOwners!)) as Record<
        string,
        unknown
      >;
      expect(owners["stale-lease1.sync.test"]).toBeUndefined();
      expect(owners["fresh-lease2.sync.test"]).toBeDefined();
    } finally {
      client.close();
      core.close();
    }

    // 2) Same-account lease rotation WHILE setDomain is executing locally: once setDomain succeeds,
    //    local persistence is a fait accompli and nextState MUST be preserved (no duplicate PUT/setDomain).
    const drive2 = new FakeLocalDrive();
    drive2.status = "ready";
    drive2.domain = "";
    drive2.origin = "key:b9postkey";
    drive2.origins = ["key:b9postkey"];
    const host2 = new FakeHost();
    host2.localDrive = drive2;
    host2.api.on("GET", WORKSPACES, {
      data: [{ id: "w1", group_id: "grp_w1", name: "One", kind: "standard" }],
    });
    host2.api.on("GET", STATUS, { status: "ready", org_slug: "comma-w1" });
    host2.api.on("PUT", DEVICE, () => json(200, { domain: "persisted.sync.test" }));
    const core2 = startTestCore(host2);
    const client2 = new CoreClient(inProcessOpener(core2, host2), {
      schedule: () => undefined,
    });
    const settle2 = (ms = 0) =>
      host2.time!.pass(ms + COALESCE_MS + 10, ms >= 10_000 ? 1_000 : 10);
    const origRun2 = drive2.run.bind(drive2);
    let releaseSetDomain2: (() => void) | null = null;
    drive2.run = ((
      op: Parameters<typeof origRun2>[0],
      input: Parameters<typeof origRun2>[1]
    ) => {
      if (op === "setDomain") {
        drive2.ran.push([op, input]);
        return Effect.callback<unknown, HostError>((resume) => {
          releaseSetDomain2 = () => {
            drive2.status = "starting";
            drive2.domain = "";
            drive2.origin = "";
            resume(drive2.state);
          };
        });
      }
      return (origRun2 as (o: unknown, i: unknown) => unknown)(op, input);
    }) as typeof drive2.run;
    try {
      core2.observeSession(
        signedIn("user-b9b", { sessionId: "session-b9b-1", generation: 1 })
      );
      client2.subscribe(
        { topic: "workspaces" },
        () => undefined,
        () => undefined
      );
      await settle2();
      expect(releaseSetDomain2).not.toBeNull();
      // Rotate same-account lease while setDomain is in flight, then complete setDomain -> starting (DNS wait).
      core2.observeSession(
        signedIn("user-b9b", { sessionId: "session-b9b-2", generation: 2 })
      );
      releaseSetDomain2!();
      await settle2();
      expect(host2.api.seen("PUT", DEVICE)).toHaveLength(1);
      expect(drive2.ran.filter(([op]) => op === "setDomain")).toHaveLength(1);
    } finally {
      client2.close();
      core2.close();
    }
  });

  it("B11: stops auto-retry on 409 device_org_conflict and device_conflict (recoverable by drive.refresh or key rotation) while retrying 409 workspace_not_provisioned", async () => {
    // 1) 409 device_org_conflict stops auto-retry across fast and steady intervals; manual drive.refresh recovers.
    const t1 = setup();
    t1.drive.domain = "";
    t1.drive.origin = "key:orgconflict1";
    t1.drive.origins = ["key:orgconflict1"];
    t1.host.api.on("GET", STATUS, { status: "ready" });
    let put1 = 0;
    t1.host.api.on("PUT", DEVICE, () => {
      put1 += 1;
      return put1 === 1
        ? json(409, { error: "device_org_conflict" })
        : json(200, { domain: "w1.sync.test" });
    });
    t1.client.subscribe(
      { topic: "workspaces" },
      () => undefined,
      () => undefined
    );
    await t1.settle();
    expect(t1.host.api.seen("PUT", DEVICE)).toHaveLength(1);
    await t1.host.time!.pass(1_200_000, 10_000);
    expect(t1.host.api.seen("PUT", DEVICE)).toHaveLength(1);
    expect(t1.drive.ran.filter(([op]) => op === "setDomain")).toHaveLength(0);

    // Manual drive.refresh clears stop and enrolls immediately.
    await t1.client.call("drive.refresh", {});
    await t1.settle();
    expect(t1.host.api.seen("PUT", DEVICE)).toHaveLength(2);
    expect(t1.drive.domain).toBe("w1.sync.test");

    // 2) Legacy 409 device_conflict also stops auto-retry and recovers automatically on nk key rotation.
    const t2 = setup();
    t2.drive.domain = "";
    t2.drive.origin = "key:conflictold";
    t2.drive.origins = ["key:conflictold"];
    t2.host.api.on("GET", STATUS, { status: "ready" });
    t2.host.api.on("PUT", DEVICE, (req) => {
      const body = (req.body ?? {}) as { nk?: string };
      if (body.nk === "conflictold") {
        return json(409, { error: "device_conflict" });
      }
      return json(200, { domain: "w1.sync.test" });
    });
    t2.client.subscribe(
      { topic: "workspaces" },
      () => undefined,
      () => undefined
    );
    await t2.settle();
    expect(t2.host.api.seen("PUT", DEVICE)).toHaveLength(1);
    await t2.host.time!.pass(60_000, 10_000);
    expect(t2.host.api.seen("PUT", DEVICE)).toHaveLength(1);

    t2.drive.origin = "key:conflictnew";
    t2.drive.origins = ["key:conflictnew"];
    t2.drive.change();
    await t2.settle();
    expect(t2.host.api.seen("PUT", DEVICE)).toHaveLength(2);
    expect(t2.host.api.seen("PUT", DEVICE)[1]?.body).toMatchObject({
      nk: "conflictnew",
    });
    expect(t2.drive.domain).toBe("w1.sync.test");

    // 3) 409 workspace_not_provisioned keeps automatic backoff retry and succeeds at +5s.
    const t3 = setup();
    t3.drive.domain = "";
    t3.drive.origin = "key:notprov1";
    t3.drive.origins = ["key:notprov1"];
    t3.host.api.on("GET", STATUS, { status: "ready" });
    let put3 = 0;
    t3.host.api.on("PUT", DEVICE, () => {
      put3 += 1;
      return put3 === 1
        ? json(409, { error: "workspace_not_provisioned" })
        : json(200, { domain: "w1.sync.test" });
    });
    t3.client.subscribe(
      { topic: "workspaces" },
      () => undefined,
      () => undefined
    );
    await t3.host.time!.pass(0);
    expect(t3.host.api.seen("PUT", DEVICE)).toHaveLength(1);
    await t3.host.time!.pass(DRIVE_ENROLL_RETRY_MS[0] - 1, 1_000);
    expect(t3.host.api.seen("PUT", DEVICE)).toHaveLength(1);
    await t3.host.time!.pass(1, 1);
    expect(t3.host.api.seen("PUT", DEVICE)).toHaveLength(2);
    expect(t3.drive.domain).toBe("w1.sync.test");
  });

  it("single-owner hardening: drive.restart mutual exclusion, stale key/refresh fencing, cold-start key acquisition, bound-node probe recovery, and page backoff stability on error change", async () => {
    // 1) drive.restart while controller cold-start restart is in flight does NOT double-fire restart.
    const d1 = new FakeLocalDrive();
    d1.status = "error";
    d1.domain = "";
    d1.origin = "";
    d1.origins = [];
    let restartCalls1 = 0;
    let release1: (() => void) | null = null;
    const origRun1 = d1.run.bind(d1);
    d1.run = ((
      op: Parameters<typeof origRun1>[0],
      input: Parameters<typeof origRun1>[1]
    ) => {
      if (op === "restart") {
        restartCalls1 += 1;
        return Effect.callback<unknown, HostError>((resume) => {
          release1 = () => {
            d1.status = "ready";
            d1.origin = "key:rst1";
            d1.origins = ["key:rst1"];
            resume(d1.state);
          };
        });
      }
      return (origRun1 as (o: unknown, i: unknown) => unknown)(op, input);
    }) as typeof d1.run;
    const t1 = setup(d1);
    d1.status = "error";
    d1.domain = "";
    d1.origin = "";
    d1.origins = [];
    t1.host.api.on("GET", STATUS, { status: "ready" });
    t1.host.api.on("PUT", DEVICE, { domain: "w1.sync.test" });
    t1.watch();
    await t1.settle();
    expect(restartCalls1).toBe(1);
    await t1.client.call("drive.restart", {});
    await t1.settle();
    expect(restartCalls1).toBe(1);
    release1!();
    await t1.settle();
    expect(restartCalls1).toBe(1);
    expect(d1.domain).toBe("w1.sync.test");

    // 2) In-flight key:A 409 device_conflict arriving after manual drive.refresh or key:B rotation does NOT poison enrollment.
    const t2 = setup();
    t2.drive.domain = "";
    t2.drive.origin = "key:keyA";
    t2.drive.origins = ["key:keyA"];
    t2.host.api.on("GET", STATUS, { status: "ready" });
    let releasePutA: (() => void) | null = null;
    let putCount2 = 0;
    t2.host.api.on("PUT", DEVICE, (req) => {
      putCount2 += 1;
      const body = (req.body ?? {}) as { nk?: string };
      if (putCount2 === 1) {
        return new Promise((resolve) => {
          releasePutA = () => resolve(json(409, { error: "device_conflict" }));
        });
      }
      expect(body.nk).toBe("keyB");
      return json(200, { domain: "w1.sync.test" });
    });
    t2.client.subscribe(
      { topic: "workspaces" },
      () => undefined,
      () => undefined
    );
    await t2.settle();
    expect(putCount2).toBe(1);
    expect(releasePutA).not.toBeNull();
    // Key rotates to keyB AND user triggers drive.refresh while keyA's PUT is still in flight.
    t2.drive.origin = "key:keyB";
    t2.drive.origins = ["key:keyB"];
    await t2.client.call("drive.refresh", {});
    releasePutA!();
    await t2.settle();
    expect(putCount2).toBe(2);
    expect(t2.drive.domain).toBe("w1.sync.test");

    // 3) Cold-start no-key error enters 11-min steady backoff (#knownKey === null), then recovers immediately when key:<nk> appears.
    const d3 = new FakeLocalDrive();
    d3.status = "error";
    d3.domain = "";
    d3.origin = "";
    d3.origins = [];
    const origRun3 = d3.run.bind(d3);
    d3.run = ((
      op: Parameters<typeof origRun3>[0],
      input: Parameters<typeof origRun3>[1]
    ) => {
      if (op === "restart") return d3.state;
      return (origRun3 as (o: unknown, i: unknown) => unknown)(op, input);
    }) as typeof d3.run;
    const t3 = setup(d3);
    d3.status = "error";
    d3.domain = "";
    d3.origin = "";
    d3.origins = [];
    t3.host.api.on("GET", STATUS, { status: "ready" });
    t3.host.api.on("PUT", DEVICE, { domain: "w1.sync.test" });
    t3.client.subscribe(
      { topic: "workspaces" },
      () => undefined,
      () => undefined
    );
    await t3.host.time!.pass(0);
    // Walk through all 6 fast retries into 11-minute steady backoff while origin remains empty (#knownKey === null).
    for (const ms of DRIVE_ENROLL_RETRY_MS) {
      await t3.host.time!.pass(ms, 5_000);
    }
    expect(t3.host.api.seen("PUT", DEVICE)).toHaveLength(0);
    // Daemon recovers with a key 1 second into the 660s sleep -> MUST enroll immediately without waiting 11 minutes.
    await t3.host.time!.pass(1_000, 1_000);
    d3.status = "ready";
    d3.origin = "key:acquiredkey";
    d3.origins = ["key:acquiredkey"];
    d3.change();
    await t3.settle();
    expect(t3.host.api.seen("PUT", DEVICE)).toHaveLength(1);
    expect(d3.domain).toBe("w1.sync.test");

    // 4) Bound node on Drive page: transient node.state throw recovers via 5s page backoff, AND error change()
    //    does NOT blow through 5s/10s/20s/40s page restart backoff.
    const d4 = new FakeLocalDrive();
    d4.domain = "w1.sync.test";
    d4.origin = "studio@w1.sync.test";
    d4.origins = ["studio@w1.sync.test"];
    d4.put("drive", [file("bound.md", 5)]);
    const origRun4 = d4.run.bind(d4);
    let restart4 = 0;
    d4.run = ((
      op: Parameters<typeof origRun4>[0],
      input: Parameters<typeof origRun4>[1]
    ) => {
      if (op === "restart") {
        restart4 += 1;
        return d4.state;
      }
      return (origRun4 as (o: unknown, i: unknown) => unknown)(op, input);
    }) as typeof d4.run;
    const origStateDesc4 = Object.getOwnPropertyDescriptor(
      FakeLocalDrive.prototype,
      "state"
    )!;
    let throwState4 = false;
    Object.defineProperty(d4, "state", {
      get() {
        if (throwState4) return Effect.fail(new HostError("ipc blip"));
        return origStateDesc4.get!.call(d4);
      },
    });
    const t4 = setup(d4);
    t4.watch();
    await t4.settle();
    expect(t4.value().node.status).toBe("ready");

    // Inject transient node.state throw -> Drive enters error, invokes restart (ensureStarted), then recovers at +5s.
    throwState4 = true;
    d4.change();
    await t4.settle();
    expect(t4.value().node.status).toBe("error");
    expect(restart4).toBe(1);
    throwState4 = false;
    await t4.host.time!.pass(5_000, 1_000);
    await t4.settle();
    expect(t4.value().node.status).toBe("ready");

    // Bound node enters error and emits repeated change() while still in error -> page backoff 5s MUST hold.
    const beforeErrRestarts = restart4;
    d4.status = "error";
    d4.reason = "daemon crashed";
    d4.change();
    await t4.settle();
    expect(restart4).toBe(beforeErrRestarts + 1);
    d4.change();
    await t4.host.time!.pass(2_000, 500);
    expect(restart4).toBe(beforeErrRestarts + 1);
    await t4.host.time!.pass(3_100, 500);
    expect(restart4).toBe(beforeErrRestarts + 2);
  });

  it("R3 hardening: #loadNode fail-closed on domainChanged during 660s backoff, alternating probe-fail bounded restart, unconfigured refresh fencing, reverse drive.restart mutex, and B9 storage rollback", async () => {
    // 1a) #loadNode in 660s steady backoff discovers foreign domain without node.onChange -> fail-closed:
    //     zero list()/autoAdopt calls on foreign domain, immediately wakes controller via "change" and isolates.
    const d1a = new FakeLocalDrive();
    d1a.domain = "";
    d1a.origin = "key:r3foreign";
    d1a.origins = ["key:r3foreign"];
    d1a.put("drive", [file("secret-other-user.md", 12)]);
    let listCalls1a = 0;
    const origList1a = d1a.list.bind(d1a);
    d1a.list = (req) => {
      if (d1a.domain === "foreign.sync.test") listCalls1a += 1;
      return origList1a(req);
    };
    const host1a = new FakeHost();
    host1a.localDrive = d1a;
    host1a.storage.set(
      "comma.drive.nodeOwners",
      new TextEncoder().encode(
        JSON.stringify({
          "foreign.sync.test": {
            userId: "https://api.comma.test\nother-user",
            workspaceId: "w_other",
          },
        })
      )
    );
    host1a.api.on("GET", WORKSPACES, {
      data: [{ id: "w1", group_id: "grp_w1", name: "One", kind: "standard" }],
    });
    host1a.api.on("GET", STATUS, () => json(503, { error: "unavailable" }));
    const core1a = startTestCore(host1a);
    const client1a = new CoreClient(inProcessOpener(core1a, host1a), {
      schedule: () => undefined,
    });
    const settle1a = (ms = 0) =>
      host1a.time!.pass(ms + COALESCE_MS + 10, ms >= 10_000 ? 1_000 : 10);
    let val1a: DriveValue | undefined;
    try {
      core1a.observeSession(signedIn("user-r3a"));
      client1a.subscribe(
        { topic: "drive" },
        (v) => (val1a = v as DriveValue),
        () => undefined
      );
      await settle1a();
      // Walk all 6 fast retries into 660s steady backoff.
      for (const ms of DRIVE_ENROLL_RETRY_MS) {
        await host1a.time!.pass(ms, 5_000);
      }
      // Daemon switches to foreign.sync.test WITHOUT firing d1a.change(); Drive's 20s refresh triggers #loadNode.
      d1a.domain = "foreign.sync.test";
      d1a.origin = "studio@foreign.sync.test";
      d1a.origins = ["studio@foreign.sync.test"];
      await host1a.time!.pass(DRIVE_REFRESH_MS, 1_000);
      await settle1a();
      expect(listCalls1a).toBe(0);
      expect(core1a.drive.workspaceUsesLocalDrive("w1")).toBe(false);
      expect(val1a?.files.some((f) => f.name === "secret-other-user.md")).toBe(false);
    } finally {
      client1a.close();
      core1a.close();
    }

    // 1b) #loadNode discovers a legitimate same-workspace domain already in owners ledger (so #useNode stays true) ->
    //     early-returns on domainChanged, controller reconciles & #noteConfirmedDomain wakes #worker to list files!
    const d1b = new FakeLocalDrive();
    d1b.domain = "";
    d1b.origin = "key:r3legit";
    d1b.origins = ["key:r3legit"];
    d1b.put("drive", [file("legit-local.md", 8)]);
    const host1b = new FakeHost();
    host1b.localDrive = d1b;
    host1b.storage.set(
      "comma.drive.nodeOwners",
      new TextEncoder().encode(
        JSON.stringify({
          "legit-w1.sync.test": {
            userId: "https://api.comma.test\nuser-r3b",
            workspaceId: "w1",
          },
        })
      )
    );
    host1b.api.on("GET", WORKSPACES, {
      data: [{ id: "w1", group_id: "grp_w1", name: "One", kind: "standard" }],
    });
    host1b.api.on("GET", STATUS, () => json(503, { error: "unavailable" }));
    const core1b = startTestCore(host1b);
    const client1b = new CoreClient(inProcessOpener(core1b, host1b), {
      schedule: () => undefined,
    });
    const settle1b = (ms = 0) =>
      host1b.time!.pass(ms + COALESCE_MS + 10, ms >= 10_000 ? 1_000 : 10);
    let val1b: DriveValue | undefined;
    try {
      core1b.observeSession(signedIn("user-r3b"));
      client1b.subscribe(
        { topic: "drive" },
        (v) => (val1b = v as DriveValue),
        () => undefined
      );
      await settle1b();
      d1b.domain = "legit-w1.sync.test";
      d1b.origin = "studio@legit-w1.sync.test";
      d1b.origins = ["studio@legit-w1.sync.test"];
      await host1b.time!.pass(DRIVE_REFRESH_MS, 1_000);
      await settle1b();
      expect(core1b.drive.workspaceUsesLocalDrive("w1")).toBe(true);
      expect(val1b?.node.status).toBe("ready");
      expect(val1b?.files.some((f) => f.name === "legit-local.md")).toBe(true);
    } finally {
      client1b.close();
      core1b.close();
    }

    // 2) Alternating node.state failure (fails on #loadNode, succeeds on #stepNodeController) must NOT ping-pong
    //    at 0ms: bounds restarts to DRIVE_NODE_RESTARTS (5) with 5s/10s/20s/40s backoff and calls restart each time.
    const d2 = new FakeLocalDrive();
    d2.domain = "w1.sync.test";
    d2.origin = "studio@w1.sync.test";
    d2.origins = ["studio@w1.sync.test"];
    d2.put("drive", [file("alt.md", 4)]);
    let restart2 = 0;
    const origRun2 = d2.run.bind(d2);
    d2.run = ((
      op: Parameters<typeof origRun2>[0],
      input: Parameters<typeof origRun2>[1]
    ) => {
      if (op === "restart") {
        restart2 += 1;
        return d2.state;
      }
      return (origRun2 as (o: unknown, i: unknown) => unknown)(op, input);
    }) as typeof d2.run;
    const origStateDesc2 = Object.getOwnPropertyDescriptor(
      FakeLocalDrive.prototype,
      "state"
    )!;
    let alternateMode = false;
    let stateReadIdx = 0;
    Object.defineProperty(d2, "state", {
      get() {
        if (alternateMode) {
          stateReadIdx += 1;
          if (stateReadIdx % 2 === 1) {
            return Effect.fail(new HostError("pins rpc failed"));
          }
        }
        return origStateDesc2.get!.call(d2);
      },
    });
    const t2 = setup(d2);
    t2.watch();
    await t2.settle();
    expect(t2.value().node.status).toBe("ready");
    alternateMode = true;
    d2.change();
    await t2.settle();
    expect(restart2).toBe(1);
    // Advance well past all 5 exponential backoffs: bounded at at most 5 restarts, zero infinite loop.
    await t2.host.time!.pass(200_000, 1_000);
    expect(restart2).toBeLessThanOrEqual(5);
    expect(restart2).toBeGreaterThanOrEqual(2);
    // Once node stops alternating failures and emits change(), page MUST recover back to status="ready".
    alternateMode = false;
    d2.change();
    await t2.settle(DRIVE_SETTLE_MS);
    expect(t2.value().node.status).toBe("ready");
    expect(t2.value().files.some((f) => f.name === "alt.md")).toBe(true);

    // 2b) Exhaust all 5 probe-failure restarts into the final 80s wait -> emit error change() mid-wait ->
    //     silently recover state WITHOUT firing change() -> when 80s expires, page MUST recover to ready + updated files.
    const d2b = new FakeLocalDrive();
    d2b.domain = "w1.sync.test";
    d2b.origin = "studio@w1.sync.test";
    d2b.origins = ["studio@w1.sync.test"];
    d2b.put("drive", [file("before-80s.md", 4)]);
    let restart2b = 0;
    const origRun2b = d2b.run.bind(d2b);
    d2b.run = ((
      op: Parameters<typeof origRun2b>[0],
      input: Parameters<typeof origRun2b>[1]
    ) => {
      if (op === "restart") {
        restart2b += 1;
        return d2b.state;
      }
      return (origRun2b as (o: unknown, i: unknown) => unknown)(op, input);
    }) as typeof d2b.run;
    const origStateDesc2b = Object.getOwnPropertyDescriptor(
      FakeLocalDrive.prototype,
      "state"
    )!;
    let throw2b = false;
    Object.defineProperty(d2b, "state", {
      get() {
        if (throw2b) return Effect.fail(new HostError("daemon gone"));
        return origStateDesc2b.get!.call(d2b);
      },
    });
    const t2b = setup(d2b);
    t2b.watch();
    await t2b.settle();
    expect(t2b.value().node.status).toBe("ready");
    throw2b = true;
    d2b.change();
    await t2b.settle();
    expect(restart2b).toBe(1);
    // Walk through 5s + 10s + 20s + 40s so restart #5 runs and enters the final 80s wait.
    for (const ms of [5_000, 10_000, 20_000, 40_000]) {
      await t2b.host.time!.pass(ms, 1_000);
    }
    expect(restart2b).toBe(5);
    // Mid-way through the 80s wait: error change() hits #loadNode failure (wait DRIVE_SETTLE_MS so #keep's
    // change debounce runs #loadNode while throw2b is still true), then silently recover without change().
    await t2b.host.time!.pass(10_000, 1_000);
    d2b.change();
    await t2b.settle(DRIVE_SETTLE_MS);
    expect(t2b.value().node.status).toBe("error");
    d2b.put("drive", [file("after-80s.md", 6)]);
    throw2b = false;
    // Before 80s expires, page must remain "error" (no premature recovery).
    await t2b.host.time!.pass(68_000, 1_000);
    expect(t2b.value().node.status).toBe("error");
    // Cross the 80s deadline -> controller wakes, reads ready, and wakes #worker to list after-80s.md.
    await t2b.host.time!.pass(2_000, 1_000);
    await t2b.settle(DRIVE_SETTLE_MS);
    expect(restart2b).toBe(5);
    expect(t2b.value().node.status).toBe("ready");
    expect(t2b.value().files.some((f) => f.name === "after-80s.md")).toBe(true);

    // 3) Pending GET /status returns "unconfigured" AFTER manual drive.refresh -> refresh MUST NOT be swallowed.
    const t3 = setup();
    t3.drive.domain = "";
    t3.drive.origin = "key:unconfkey";
    t3.drive.origins = ["key:unconfkey"];
    let statusCalls3 = 0;
    let releaseFirstStatus3: (() => void) | null = null;
    t3.host.api.on("GET", STATUS, () => {
      statusCalls3 += 1;
      if (statusCalls3 === 1) {
        return new Promise((resolve) => {
          releaseFirstStatus3 = () => resolve(json(200, { status: "unconfigured" }));
        });
      }
      return json(200, { status: "ready" });
    });
    t3.host.api.on("PUT", DEVICE, { domain: "w1.sync.test" });
    t3.client.subscribe(
      { topic: "workspaces" },
      () => undefined,
      () => undefined
    );
    await t3.settle();
    expect(statusCalls3).toBe(1);
    expect(releaseFirstStatus3).not.toBeNull();
    // User clicks Refresh while 1st GET /status is still in flight; then stale 1st GET resolves "unconfigured".
    await t3.client.call("drive.refresh", {});
    releaseFirstStatus3!();
    await t3.settle();
    expect(statusCalls3).toBe(2);
    expect(t3.host.api.seen("PUT", DEVICE)).toHaveLength(1);
    expect(t3.drive.domain).toBe("w1.sync.test");

    // 4) Reverse interleaving: user calls drive.restart FIRST (held in flight) while controller wakes on error AND
    //    user switches w1 -> w2 -> w1 -> physical #nodeRestarting mutex MUST survive workspace switches (1 restart total).
    const d4 = new FakeLocalDrive();
    d4.domain = "w1.sync.test";
    d4.origin = "studio@w1.sync.test";
    d4.origins = ["studio@w1.sync.test"];
    d4.put("drive", [file("rev.md", 3)]);
    let restartCalls4 = 0;
    let releaseRestart4: (() => void) | null = null;
    const origRun4 = d4.run.bind(d4);
    d4.run = ((
      op: Parameters<typeof origRun4>[0],
      input: Parameters<typeof origRun4>[1]
    ) => {
      if (op === "restart") {
        restartCalls4 += 1;
        return Effect.callback<unknown, HostError>((resume) => {
          releaseRestart4 = () => {
            d4.status = "ready";
            d4.reason = "";
            resume(d4.state);
          };
        });
      }
      return (origRun4 as (o: unknown, i: unknown) => unknown)(op, input);
    }) as typeof d4.run;
    const host4 = new FakeHost();
    host4.localDrive = d4;
    host4.api.on("GET", WORKSPACES, {
      data: [
        { id: "w1", group_id: "grp_w1", name: "One", kind: "standard" },
        { id: "w2", group_id: "grp_w2", name: "Two", kind: "team" },
      ],
    });
    const core4 = startTestCore(host4);
    const client4 = new CoreClient(inProcessOpener(core4, host4), {
      schedule: () => undefined,
    });
    const settle4 = (ms = 0) =>
      host4.time!.pass(ms + COALESCE_MS + 10, ms >= 10_000 ? 1_000 : 10);
    let val4: DriveValue | undefined;
    try {
      core4.observeSession(signedIn("user-r4-rev"));
      client4.subscribe(
        { topic: "drive" },
        (v) => (val4 = v as DriveValue),
        () => undefined
      );
      await settle4();
      // Start manual drive.restart while node is ready, flip node to error, and switch w1 -> w2 -> w1 while in flight.
      const restartPromise4 = client4.call("drive.restart", {});
      await settle4();
      expect(restartCalls4).toBe(1);
      expect(releaseRestart4).not.toBeNull();
      d4.status = "error";
      d4.reason = "transient crash";
      d4.change();
      await settle4();
      await client4.call("workspace.select", { workspace: "w2" });
      await settle4();
      await client4.call("workspace.select", { workspace: "w1" });
      await settle4();
      expect(restartCalls4).toBe(1);
      releaseRestart4!();
      await restartPromise4;
      await settle4();
      expect(restartCalls4).toBe(1);
      expect(val4?.node.status).toBe("ready");
    } finally {
      client4.close();
      core4.close();
    }

    // 4b) Forward auto-restart interleaving: controller issues auto-restart FIRST (held in flight) ->
    //     user switches w1 -> w2 -> w1 AND calls manual drive.restart -> physical mutex stays held (still 1 restart);
    //     once 1st restart returns, lock releases and a subsequent independent error triggers restart #2.
    const d4b = new FakeLocalDrive();
    d4b.domain = "w1.sync.test";
    d4b.origin = "studio@w1.sync.test";
    d4b.origins = ["studio@w1.sync.test"];
    d4b.put("drive", [file("fwd.md", 3)]);
    let restartCalls4b = 0;
    let releaseRestart4b: (() => void) | null = null;
    const origRun4b = d4b.run.bind(d4b);
    d4b.run = ((
      op: Parameters<typeof origRun4b>[0],
      input: Parameters<typeof origRun4b>[1]
    ) => {
      if (op === "restart") {
        restartCalls4b += 1;
        return Effect.callback<unknown, HostError>((resume) => {
          releaseRestart4b = () => {
            d4b.status = "ready";
            d4b.reason = "";
            resume(d4b.state);
          };
        });
      }
      return (origRun4b as (o: unknown, i: unknown) => unknown)(op, input);
    }) as typeof d4b.run;
    const host4b = new FakeHost();
    host4b.localDrive = d4b;
    host4b.api.on("GET", WORKSPACES, {
      data: [
        { id: "w1", group_id: "grp_w1", name: "One", kind: "standard" },
        { id: "w2", group_id: "grp_w2", name: "Two", kind: "team" },
      ],
    });
    const core4b = startTestCore(host4b);
    const client4b = new CoreClient(inProcessOpener(core4b, host4b), {
      schedule: () => undefined,
    });
    const settle4b = (ms = 0) =>
      host4b.time!.pass(ms + COALESCE_MS + 10, ms >= 10_000 ? 1_000 : 10);
    let val4b: DriveValue | undefined;
    try {
      core4b.observeSession(signedIn("user-r5-fwd"));
      client4b.subscribe(
        { topic: "drive" },
        (v) => (val4b = v as DriveValue),
        () => undefined
      );
      await settle4b();
      expect(val4b?.node.status).toBe("ready");
      // Trigger automatic controller restart and hold its IPC response in flight.
      d4b.status = "error";
      d4b.reason = "crash 1";
      d4b.change();
      await settle4b();
      expect(restartCalls4b).toBe(1);
      expect(releaseRestart4b).not.toBeNull();
      // Switch w1 -> w2 -> w1 and call manual drive.restart while 1st physical restart is still in flight.
      await client4b.call("workspace.select", { workspace: "w2" });
      await settle4b();
      await client4b.call("workspace.select", { workspace: "w1" });
      await settle4b();
      await client4b.call("drive.restart", {});
      await settle4b();
      expect(restartCalls4b).toBe(1);
      // Complete 1st restart -> lock releases and controller wakes to recover w1 to ready.
      const releaseFirst4b = releaseRestart4b!;
      releaseRestart4b = null;
      releaseFirst4b();
      await settle4b(DRIVE_SETTLE_MS);
      expect(restartCalls4b).toBe(1);
      expect(val4b?.node.status).toBe("ready");
      // Subsequent independent error must be able to trigger restart #2 cleanly.
      d4b.status = "error";
      d4b.reason = "crash 2";
      d4b.change();
      await settle4b();
      expect(restartCalls4b).toBe(2);
      expect(releaseRestart4b).not.toBeNull();
      releaseRestart4b!();
      await settle4b(DRIVE_SETTLE_MS);
      expect(val4b?.node.status).toBe("ready");
    } finally {
      client4b.close();
      core4b.close();
    }

    // 5) B9 disk rollback: lease rotates mid-storageSet AND new lease's GET /status returns 503 ->
    //    disk storage MUST NOT retain stale-lease1.sync.test!
    const d5 = new FakeLocalDrive();
    d5.status = "ready";
    d5.domain = "";
    d5.origin = "key:b9rollback";
    d5.origins = ["key:b9rollback"];
    const host5 = new FakeHost();
    host5.localDrive = d5;
    host5.api.on("GET", WORKSPACES, {
      data: [{ id: "w1", group_id: "grp_w1", name: "One", kind: "standard" }],
    });
    let statusCalls5 = 0;
    host5.api.on("GET", STATUS, () => {
      statusCalls5 += 1;
      return statusCalls5 === 1
        ? json(200, { status: "ready", org_slug: "comma-w1" })
        : json(503, { error: "unavailable" });
    });
    host5.api.on("PUT", DEVICE, () =>
      json(200, { domain: "stale-rollback.sync.test" })
    );
    const core5 = startTestCore(host5);
    const client5 = new CoreClient(inProcessOpener(core5, host5), {
      schedule: () => undefined,
    });
    const settle5 = (ms = 0) =>
      host5.time!.pass(ms + COALESCE_MS + 10, ms >= 10_000 ? 1_000 : 10);
    let rotated5 = false;
    const origStorageSet5 = host5.storageSet.bind(host5);
    host5.storageSet = (k, v) => {
      if (k === "comma.drive.nodeOwners" && !rotated5) {
        rotated5 = true;
        return origStorageSet5(k, v).pipe(
          Effect.tap(() =>
            Effect.sync(() => {
              core5.observeSession(
                signedIn("user-b9-rb", {
                  sessionId: "session-b9-rb-2",
                  generation: 2,
                })
              );
            })
          )
        );
      }
      return origStorageSet5(k, v);
    };
    try {
      core5.observeSession(
        signedIn("user-b9-rb", { sessionId: "session-b9-rb-1", generation: 1 })
      );
      client5.subscribe(
        { topic: "workspaces" },
        () => undefined,
        () => undefined
      );
      await settle5();
      expect(rotated5).toBe(true);
      expect(d5.ran.filter(([op]) => op === "setDomain")).toHaveLength(0);
      const raw5 = host5.storage.get("comma.drive.nodeOwners");
      const owners5 = raw5
        ? (JSON.parse(new TextDecoder().decode(raw5)) as Record<string, unknown>)
        : {};
      expect(owners5["stale-rollback.sync.test"]).toBeUndefined();
    } finally {
      client5.close();
      core5.close();
    }
  });
});
