// The connector as a part of the station: configured from the flags after `--` and the environment (unused without
// a server and a credential, or a config file), the station's databases in a Workload archive, and a Workload's station
// placed in its workspace by Salix.
import assert from "node:assert/strict";
import { createServer as createHttpServer } from "node:http";
import type { AddressInfo } from "node:net";
import { test } from "node:test";
import { Deferred, Effect, Exit, Fiber, Layer, Scope } from "effect";
import { loadKey } from "../../src/cloud/key.ts";
import { readState } from "../../src/cloud/state.ts";
import { ConnectionWorkersStuck } from "../../src/connector/connection.ts";
import { ConnectorFatal, makeConnector } from "../../src/connector/connector.ts";
import { ConnectorLive, connectorConfig, runConnectorInScope, stationIdle, stationPlace } from "../../src/connector/service.ts";
import { hearErrors } from "../../src/ops/log.ts";
import { SalixRelay } from "../../src/mesh/salix-relay.ts";
import { AndroidDevicesService } from "../../src/screens/devices.ts";
import { ScreenHelpersService } from "../../src/screens/helper.ts";
import { SimulatorsService } from "../../src/screens/simulator-agent.ts";
import { Agents } from "../../src/sessions/agents.ts";
import { Paths, Store as StoreService } from "../../src/services.ts";
import { Store, newMessage } from "../../src/store/store.ts";
import { tempDir } from "./support/temp.ts";

const run = <A, E>(effect: Effect.Effect<A, E>) => Effect.runPromise(effect);

test("the connector is configured from the flags after -- and the environment, and unused without them", async () => {
  assert.equal(await run(connectorConfig(["run", "--app", "/app"], {})), null);
  const cfg = await run(connectorConfig(["run", "--app", "/app", "--", "--server", "https://salix.test", "--name", "laptop"], { SALIX_CONNECTOR_TOKEN: "tok", SALIX_CONNECTOR_ROOT: tempDir() }));
  assert.deepEqual([cfg?.server, cfg?.token, cfg?.name], ["https://salix.test", "tok", "laptop"]);
  const workload = await run(connectorConfig(["run", "--", "--server", "https://salix.test"], { SALIX_WORKLOAD_CREDENTIAL: "connect-credential", SALIX_CONNECTOR_ROOT: tempDir() }));
  assert.equal(workload?.workloadCredential, "connect-credential");
  // The station takes a Workload's credential out of its environment (main.ts): the connector has it, the
  // environment its `exec` commands inherit does not.
  const taken = await run(connectorConfig(["run", "--", "--server", "https://salix.test"], { SALIX_CONNECTOR_ROOT: tempDir() }, "connect-credential"));
  assert.deepEqual([taken?.workloadCredential, taken?.env.SALIX_WORKLOAD_CREDENTIAL], ["connect-credential", undefined]);
});

test("the station's databases travel as snapshots, whole, made while the live ones stay open", async () => {
  const { DatabaseSync } = await import("node:sqlite");
  const { mkdirSync } = await import("node:fs");
  const { join } = await import("node:path");
  const { stationArchiveState } = await import("../../src/connector/service.ts");
  const root = tempDir();
  const data = join(root, ".station");
  mkdirSync(data, { recursive: true });
  const live = new DatabaseSync(join(data, "station.db"));
  live.exec("PRAGMA journal_mode=WAL; CREATE TABLE t (v TEXT); INSERT INTO t VALUES ('kept')");
  const state = stationArchiveState(root, data, () => 1);
  assert.ok(state.live().includes(join(data, "station.db-wal")));
  const snapshots = await state.snapshots();
  assert.deepEqual(snapshots.entries.map((e) => e.name), [".station/station.db"]);
  // The snapshot is a whole database, written while the live one stays open.
  const copy = new DatabaseSync(snapshots.entries[0].file, { readOnly: true });
  assert.deepEqual(copy.prepare("SELECT v FROM t").all().map((r: any) => r.v), ["kept"]);
  copy.close();
  live.close();
  snapshots.done();
});

test("the desktop app's connections run as instances: started, changed or renewed in place, started again and stopped with their files", async (t) => {
  const { writeFileSync, rmSync } = await import("node:fs");
  const { join } = await import("node:path");
  const { Scope, Exit } = await import("effect");
  const { connectorInstances } = await import("../../src/connector/service.ts");
  const dir = tempDir();
  const root = tempDir();
  const index = tempDir();
  const events: string[] = [];
  let notifyEvents: (() => void) | null = null;
  const recordEvent = (event: string) => {
    events.push(event);
    notifyEvents?.();
  };
  const instanceFile = (scope: string, token = "tok", name = "laptop", proxy?: string) =>
    JSON.stringify({ connector: { server: "https://salix.test", connector_token: token, name, root, scope, proxy }, electron: { local_file_index_root: index } });
  const scope = await Effect.runPromise(Scope.make());
  let started = 0;
  try {
    await Effect.runPromise(
      Scope.provide(scope)(
        connectorInstances(dir, { HOME: tempDir() }, (cfg) =>
          Effect.gen(function* () {
            const n = ++started;
            let current = cfg.scope;
            recordEvent(`start ${n} ${cfg.token} ${cfg.scope || "full"}`);
            yield* Effect.addFinalizer(() => Effect.sync(() => void recordEvent(`stop ${n}`)));
            return {
              currentScope: () => current,
              setCurrentScope: (next: string) => Effect.sync(() => void ((current = next), recordEvent(`scope ${n} ${next || "full"}`))),
              renewCredential: (token: string) => Effect.sync(() => void recordEvent(`renew ${n} ${token}`)),
              setProxy: (proxy: string) => Effect.sync(() => void recordEvent(`proxy ${n} ${proxy || "none"}`)),
              publishCachedMetadata: () => Effect.void,
              writeStatusMetadataSent: () => {},
            } as never;
          }),
        ),
      ),
    );
    const settled = async (count: number) => {
      while (events.length < count) {
        if (t.signal.aborted) {
          assert.fail(`expected ${count} events, got ${events.length}: ${events.join(", ")}`);
        }
        await new Promise<void>((resolve, reject) => {
          const onAbort = () => {
            notifyEvents = null;
            const detail = `expected ${count} events, got ${events.length}: ${events.join(", ")}`;
            t.diagnostic(detail);
            reject(new assert.AssertionError({ message: detail }));
          };
          notifyEvents = () => {
            t.signal.removeEventListener("abort", onAbort);
            notifyEvents = null;
            resolve();
          };
          t.signal.addEventListener("abort", onAbort, { once: true });
        });
      }
      assert.equal(events.length, count, events.join(", "));
    };
    writeFileSync(join(dir, "wsp_1.json"), instanceFile(""));
    await settled(1);
    writeFileSync(join(dir, "wsp_1.json"), instanceFile("local_file_read"));
    await settled(2);
    // The app's renewed credential: the running connection presents it and keeps its requests and processes.
    writeFileSync(join(dir, "wsp_1.json"), instanceFile("local_file_read", "renewed"));
    await settled(3);
    // The system's proxy as the app resolved it again: for the next dial, and the running connection keeps running.
    writeFileSync(join(dir, "wsp_1.json"), instanceFile("local_file_read", "renewed", "laptop", "http://proxy.test:8080"));
    await settled(4);
    writeFileSync(join(dir, "wsp_1.json"), instanceFile("local_file_read", "renewed", "desk", "http://proxy.test:8080"));
    await settled(6);
    rmSync(join(dir, "wsp_1.json"));
    await settled(7);
    assert.deepEqual(events, ["start 1 tok full", "scope 1 local_file_read", "renew 1 renewed", "proxy 1 http://proxy.test:8080", "stop 1", "start 2 renewed local_file_read", "stop 2"]);
  } finally {
    await Effect.runPromise(Scope.close(scope, Exit.void));
  }
});

test("a desktop device connection's file whose scope alone changed sets the computer's access the 2-level way", async () => {
  const { writeFileSync } = await import("node:fs");
  const { join } = await import("node:path");
  const { Scope, Exit } = await import("effect");
  const { connectorInstances } = await import("../../src/connector/service.ts");
  const dir = tempDir();
  const root = tempDir();
  const asked: unknown[] = [];
  let started = 0;
  // Each start and each access set is the event the test waits for.
  let happened = () => {};
  const next = () => new Promise<void>((resolve) => void (happened = resolve));
  const instanceFile = (scope: string) => JSON.stringify({ connector: { server: "https://salix.test", connector_token: "tok", name: "laptop", root, scope, device: true } });
  const scope = await Effect.runPromise(Scope.make());
  try {
    await Effect.runPromise(
      Scope.provide(scope)(
        connectorInstances(dir, { HOME: tempDir() }, () =>
          Effect.sync(() => void (started++, happened())).pipe(Effect.as({
            // The computer's value is read: the file's scope says nothing until it changes.
            currentScope: () => "local_file_read",
            setCurrentScope: () => Effect.die("a device connection's scope was set from its file"),
            deviceAccess: (params: Record<string, unknown>) => Effect.sync(() => void (asked.push(params), happened())),
            publishCachedMetadata: () => Effect.void,
            writeStatusMetadataSent: () => {},
          } as never)),
        ),
      ),
    );
    const written = async (scope: string) => {
      const event = next();
      writeFileSync(join(dir, "wsp_1.json"), instanceFile(scope));
      await event;
    };
    await written("");
    await written("local_file_read");
    await written("");
    assert.deepEqual([started, asked], [1, [{ allow_operations: false }, { allow_operations: true }]]);
  } finally {
    await Effect.runPromise(Scope.close(scope, Exit.void));
  }
});

test("an instance's connection gets the app's commands first on its PATH and the app's environment", async () => {
  const { writeFileSync } = await import("node:fs");
  const { join } = await import("node:path");
  const { instanceConfig } = await import("../../src/connector/service.ts");
  const dir = tempDir();
  const path = join(dir, "wsp_1.json");
  writeFileSync(
    path,
    JSON.stringify({
      connector: { server: "https://salix.test", connector_token: "tok", root: tempDir() },
      electron: { bin_dir: "/app/bin", env: { COMMA_CLIENT_CONTROL_URL: "http://127.0.0.1:9", SYNCH_DATA_DIR: "/synch" } },
    }),
  );
  const cfg = await run(instanceConfig(path, { PATH: "/usr/bin" }));
  assert.equal(cfg?.env.PATH, "/app/bin:/usr/bin");
  assert.equal(cfg?.env.COMMA_CLIENT_CONTROL_URL, "http://127.0.0.1:9");
  assert.equal(cfg?.env.SYNCH_DATA_DIR, "/synch");
});

test("Salix places its Workload's station in the Group's workspace, as an enrollment would", async () => {
  const data = tempDir();
  const place = stationPlace(data);
  const c = makeConnector({ root: tempDir(), env: { HOME: tempDir() }, workloadCredential: "w" }, undefined, { place });
  const call = (method: string, params: Record<string, unknown> = {}) => Effect.runPromise(c.dispatchForTest(method, method, params)) as Promise<Record<string, any>>;
  const { station } = await call("station_identity");
  assert.equal(station, loadKey(data).id);
  const where = { origin: "https://salix.test", provider: "comma", workspace: "ws_group", workspace_name: "Team", name: "Cloud VM", relay_urls: ["https://relay.test"], grant_keys: [], gateway_keys: ["g1"] };

  const elsewhere = await Effect.runPromiseExit(c.dispatchForTest("p", "station_place", { ...where, station: "f".repeat(64) }));
  assert.ok(Exit.isFailure(elsewhere), "a place for another key was taken");
  assert.equal(readState(data), null);

  assert.deepEqual(await call("station_place", { ...where, station }), { placed: true });
  const state = readState(data)!;
  assert.deepEqual([state.provider, state.origin, state.workspace, state.station, state.relay_url, state.gateway_keys], ["comma", "https://salix.test", "ws_group", station, "https://relay.test", ["g1"]]);
  await Effect.runPromise(c.close());

  // A device's connector joins its workspace by enrolling: Salix does not place it.
  const device = makeConnector({ root: tempDir(), env: { HOME: tempDir() }, token: "device" }, undefined, { place });
  assert.ok(Exit.isFailure(await Effect.runPromiseExit(device.dispatchForTest("i", "station_identity", {}))));
  await Effect.runPromise(device.close());
});

test("a station with a message no turn has taken yet is not idle: Salix may not park it", async () => {
  const store = Store.open(":memory:", null);
  const c = makeConnector({ root: tempDir(), env: { HOME: tempDir() }, workloadCredential: "w" }, undefined, { agentsIdle: () => stationIdle(store) });
  const quiesce = (token: string) => Effect.runPromiseExit(c.dispatchForTest(token, "cloud_runtime_quiesce", { token }));
  store.insertSession({ key: "s", connect: "ds", runtime: "claude", profile: "cc", workspace: "/w/s", token: "s", createdAt: 1, lastActiveAt: 1 });
  const thread = store.openThread("task", "C1", "1.1", null, null);
  store.joinThread(thread.id, "s", "ds");
  const [n] = store.insertMessage(newMessage(thread.id, "1.1", "agent", "router", "run uname -a"));
  store.deliver(thread.id, n, ["s"]);
  assert.ok(Exit.isFailure(await quiesce("t1")), "parked with a message waiting");
  store.markDelivered("s", [[thread.id, n]]);
  assert.ok(Exit.isSuccess(await quiesce("t2")), "not parked once the message was taken");
  await Effect.runPromise(c.close());
  store.close();
});

test("runConnectorInScope propagates only terminal internal errors, ignores scope interruption, and keeps desktop instances isolated", async () => {
  for (const terminal of [new ConnectionWorkersStuck(), new ConnectorFatal(new Error("cleanup queue exhausted"))]) {
    const ended = Deferred.makeUnsafe<Error>();
    const main = Effect.gen(function* () {
      yield* runConnectorInScope(Effect.fail(terminal), "https://salix.test", (error) => void Deferred.doneUnsafe(ended, Exit.succeed(error)));
      return yield* Effect.fail(yield* Deferred.await(ended));
    }).pipe(Effect.scoped);
    const exit = await Effect.runPromiseExit(main);
    assert.ok(Exit.isFailure(exit), `host stayed alive after ${terminal.name}`);
    assert.match(String(exit.cause), new RegExp(terminal.message));
  }

  // Ordinary disconnects (e.g. --reconnect=false) end only the connector fiber, not the host station.
  let nonTerminalEnded = false;
  const nonTerminalScope = await Effect.runPromise(Scope.make());
  try {
    const fiber = await Effect.runPromise(
      Scope.provide(nonTerminalScope)(
        runConnectorInScope(Effect.fail(new Error("socket closed")), "https://salix.test", () => void (nonTerminalEnded = true)),
      ),
    );
    await Effect.runPromise(Fiber.await(fiber));
    assert.equal(nonTerminalEnded, false, "ordinary disconnect triggered host exit callback");
  } finally {
    await Effect.runPromise(Scope.close(nonTerminalScope, Exit.void));
  }

  // Normal stop / handover interrupts the scope: onEnded is not called.
  let interruptedEnded = false;
  const scope = await Effect.runPromise(Scope.make());
  await Effect.runPromise(Scope.provide(scope)(runConnectorInScope(Effect.never, "https://salix.test", () => void (interruptedEnded = true))));
  await Effect.runPromise(Scope.close(scope, Exit.void));
  assert.equal(interruptedEnded, false, "normal scope close triggered onEnded");

  // Desktop instances omit onEnded: a failing connection logs without taking down the host.
  const instanceScope = await Effect.runPromise(Scope.make());
  try {
    const fiber = await Effect.runPromise(
      Scope.provide(instanceScope)(runConnectorInScope(Effect.fail(new ConnectorFatal(new Error("instance failed"))), "https://salix.test")),
    );
    const exit = await Effect.runPromise(Fiber.await(fiber));
    assert.ok(Exit.isSuccess(exit), "isolated instance fiber failed the host");
  } finally {
    await Effect.runPromise(Scope.close(instanceScope, Exit.void));
  }
});

test("ConnectorLive does not fail the host fiber on an ordinary disconnect when reconnect is disabled", async () => {
  const server = createHttpServer();
  const socketClosed: Promise<void>[] = [];
  server.on("upgrade", (_req, socket) => {
    socket.on("error", () => {});
    socketClosed.push(new Promise<void>((resolve) => socket.once("close", () => resolve())));
    socket.end("HTTP/1.1 401 Unauthorized\r\ncontent-length: 0\r\nconnection: close\r\n\r\n");
  });
  const port = await new Promise<number>((resolve) => server.listen(0, "127.0.0.1", () => resolve((server.address() as AddressInfo).port)));
  const data = tempDir();
  const root = tempDir();
  const store = Store.open(":memory:", null);
  const stubLayers = Layer.mergeAll(
    Layer.succeed(Paths)({ data, app: data }),
    Layer.succeed(StoreService)(store),
    Layer.succeed(Agents)({
      config: { raw: () => ({}), update: () => {}, listen: () => () => {} },
      tasks: { handle: async () => ({}), models: () => ({}), browsing: () => false, onBrowsing: () => () => {}, attachHost: () => {} },
      sharing: { hostProfiles: () => {}, attachHost: () => {} },
      accounts: { chooseLocalForHost: async () => ({}) },
      joined: () => () => {},
    } as never),
    Layer.succeed(SalixRelay)({ endpointId: "", sign: () => Buffer.alloc(0), incoming: () => {}, attach: () => {} } as never),
    Layer.succeed(ScreenHelpersService)({ attach: () => {} } as never),
    Layer.succeed(AndroidDevicesService)({ agents: { call: async () => ({}) } } as never),
    Layer.succeed(SimulatorsService)({ simulators: { here: () => false }, agents: { call: async () => ({}) } } as never),
  );
  const connectorEnded = Deferred.makeUnsafe<void>();
  hearErrors((message) => {
    if (message.startsWith("the connection to Salix ended")) Deferred.doneUnsafe(connectorEnded, Exit.void);
  });
  try {
    let ownEndedCalled = false;
    const layer = ConnectorLive(
      ["run", "--", "--server", `http://127.0.0.1:${port}`, "--root", root, "--name", "sandbox", "--reconnect=false"],
      "test-workload-credential",
      () => void (ownEndedCalled = true),
    ).pipe(Layer.provide(stubLayers));
    await Effect.runPromise(
      Effect.gen(function* () {
        yield* Deferred.await(connectorEnded);
        yield* Effect.yieldNow;
      }).pipe(Effect.provide(layer)),
    );
    assert.equal(ownEndedCalled, false, "ConnectorLive exited host on non-terminal disconnect with --reconnect=false");
  } finally {
    hearErrors(null);
    store.close();
    server.closeAllConnections();
    await new Promise<void>((resolve) => server.close(() => resolve()));
    await Promise.all(socketClosed);
  }
});
