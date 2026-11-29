import { NodeSql } from "@comma/core-kernel/node-sql";
import { CoreClient, type Topic } from "@comma/core-kernel/client";
import { describe, expect, it } from "vitest";
import { accountDbName } from "../src/account.ts";
import type {
  StationsHomeValue,
  StationsValue,
  StationTasksValue,
} from "../src/contract.ts";
import {
  FakeHost,
  FakeStations,
  inProcessOpener,
  offline,
  signedIn,
  startTestCore,
} from "../src/testing/index.ts";

const WS = "wsp_1";
const me = {
  user: { id: "user-1", email: "user-1@example.test", name: "Ada" },
  workspaces: [{ id: WS, name: "Main", role: "owner" }],
  relay_urls: ["https://relay.example.test/"],
};
const listed = (id: string) => ({
  id,
  name: id,
  version: "1.0.0",
  online: false,
  enrolled_at: 1_700_000_000,
  enrolled_by: "user-1",
});

/** An account's database as the core before the station tables wrote it (version 1). */
function versionOne(): NodeSql {
  const db = NodeSql.memory(true);
  db.exec(`
    CREATE TABLE doc (name TEXT PRIMARY KEY, json TEXT NOT NULL, read_at INTEGER NOT NULL);
    CREATE TABLE meta (key TEXT PRIMARY KEY, json TEXT NOT NULL);
    PRAGMA user_version = 1;
  `);
  const put = (name: string, value: unknown) =>
    db.run("INSERT INTO doc (name, json, read_at) VALUES (?, ?, ?)", [
      name,
      JSON.stringify(value),
      1_000,
    ]);
  put("stations.me", me);
  put(`stations.list.${WS}`, [listed("st_b"), listed("st_a")]);
  put("tasks:grp_1", { kept: true });
  return db;
}

describe("the account's database", () => {
  it("upgrades a version 1 database in place: its documents stay, its station lists become station rows", async () => {
    const host = new FakeHost();
    const time = host.time!;
    host.stationMesh = new FakeStations(() => time.now()).ports;
    for (const method of ["GET", "POST", "PUT", "PATCH", "DELETE"])
      host.api.on(method, "/*", offline());
    const name = accountDbName("https://api.comma.test", "user-1");
    const db = versionOne();
    host.dbs.set(name, db);

    const core = startTestCore(host);
    const client = new CoreClient(inProcessOpener(core, host), {
      schedule: () => undefined,
    });
    const values = new Map<string, unknown>();
    const watch = (topic: Topic) =>
      client.subscribe(
        topic,
        (v) => values.set(topic.topic, v),
        () => undefined
      );
    core.observeSession(signedIn());
    watch({ topic: "stationsHome" });
    watch({ topic: "stations", workspace: WS });
    await time.pass(100);

    // With no network, what the database kept shows: the account, and the stations in their listed order.
    expect(values.get("stationsHome") as StationsHomeValue).toMatchObject({
      state: "ready",
      account: { id: "user-1" },
    });
    expect((values.get("stations") as StationsValue).stations.map((s) => s.id)).toEqual(
      ["st_b", "st_a"]
    );
    const account = core.session.current()!;
    expect(account.doc("tasks:grp_1")?.value).toEqual({ kept: true });
    expect(account.doc(`stations.list.${WS}`)).toBeNull();
    expect(host.dbs.get(name)).toBe(db);
    expect(db.all("PRAGMA user_version")[0]![0]).toBe(5);
  });

  it("upgrades a version 4 database by purging cached still.fail station_task rows and retired url fields", async () => {
    const db = NodeSql.memory(true);
    db.exec(`
      CREATE TABLE doc (name TEXT PRIMARY KEY, json TEXT NOT NULL, read_at INTEGER NOT NULL);
      CREATE TABLE meta (key TEXT PRIMARY KEY, json TEXT NOT NULL);
      CREATE TABLE station (workspace TEXT NOT NULL, id TEXT NOT NULL, ord INTEGER NOT NULL, json TEXT NOT NULL,
        read_at INTEGER NOT NULL, PRIMARY KEY (workspace, id));
      CREATE INDEX station_by_id ON station (id);
      CREATE TABLE station_cred (workspace TEXT PRIMARY KEY, device TEXT NOT NULL, expires_at INTEGER NOT NULL,
        json TEXT NOT NULL);
      CREATE TABLE station_task (station TEXT NOT NULL, thread TEXT NOT NULL, workspace TEXT NOT NULL, status TEXT,
        last_activity_at INTEGER, rev INTEGER, shown_at INTEGER, json TEXT NOT NULL, PRIMARY KEY (station, thread));
      CREATE INDEX station_task_recent ON station_task (workspace, last_activity_at DESC);
      CREATE INDEX station_task_shown ON station_task (shown_at DESC);
      CREATE TABLE station_entry (station TEXT NOT NULL, thread TEXT NOT NULL, n INTEGER NOT NULL, json TEXT NOT NULL,
        PRIMARY KEY (station, thread, n));
      CREATE TABLE station_outbox (client_key TEXT PRIMARY KEY, station TEXT NOT NULL, thread TEXT,
        at INTEGER NOT NULL, json TEXT NOT NULL);
      CREATE INDEX station_outbox_by_thread ON station_outbox (station, thread, at);
      CREATE TABLE item (name TEXT NOT NULL, key TEXT NOT NULL, json TEXT NOT NULL, PRIMARY KEY (name, key));
      PRAGMA user_version = 4;
    `);
    db.run("INSERT INTO doc (name, json, read_at) VALUES (?, ?, ?)", [
      "workspaces",
      JSON.stringify([{ group_id: "g", id: WS, name: "Main", status: "ready" }]),
      1_000,
    ]);
    const commaStation = "a".repeat(64);
    const insertTask = (
      station: string,
      thread: string,
      lastActivityAt: number,
      value: Record<string, unknown>
    ) =>
      db.run(
        "INSERT INTO station_task (station, thread, workspace, status, last_activity_at, rev, json) VALUES (?, ?, ?, ?, ?, ?, ?)",
        [station, thread, WS, "needs_review", lastActivityAt, 1, JSON.stringify(value)]
      );
    insertTask("stillfail-dev_sf", "CHAT/1", 30, {
      id: "station:stillfail-dev_sf:CHAT/1",
      station: "stillfail-dev_sf",
      device: "dev_sf",
      thread: "CHAT/1",
      title: "Reverse-synced Monoid chat",
      status: "needs_review",
      createdBy: null,
      createdAt: 1,
      lastActivityAt: 30,
      runtime: "claude",
      model: "claude-opus-5-5",
      labels: [],
      url: "https://still.fail/c/1",
    });
    insertTask("legacy-non-prefixed", "CHAT/2", 20, {
      id: "station:legacy-non-prefixed:CHAT/2",
      station: "legacy-non-prefixed",
      device: "dev_legacy",
      thread: "CHAT/2",
      title: "URL-bearing still.fail chat",
      status: "needs_review",
      createdBy: null,
      createdAt: 1,
      lastActivityAt: 20,
      runtime: "claude",
      model: "claude-opus-5-5",
      labels: [],
      url: "https://still.fail/c/2",
    });
    insertTask(commaStation, "7", 10, {
      id: `station:${commaStation}:7`,
      station: commaStation,
      device: "dev_mac",
      thread: "7",
      title: "Local Mac build",
      status: "needs_review",
      createdBy: "ann@x",
      createdAt: 1,
      lastActivityAt: 10,
      runtime: "codex",
      model: "gpt-5.5",
      labels: ["lbl_ship"],
      url: null,
    });
    db.run("INSERT INTO station_entry (station, thread, n, json) VALUES (?, ?, ?, ?)", [
      "stillfail-dev_sf",
      "CHAT/1",
      1,
      JSON.stringify({ n: 1 }),
    ]);
    db.run("INSERT INTO station_entry (station, thread, n, json) VALUES (?, ?, ?, ?)", [
      commaStation,
      "7",
      1,
      JSON.stringify({ n: 1 }),
    ]);
    db.run(
      "INSERT INTO station_outbox (client_key, station, thread, at, json) VALUES (?, ?, ?, ?, ?)",
      ["k_sf", "stillfail-dev_sf", "CHAT/1", 1, JSON.stringify({ text: "hi" })]
    );
    db.run(
      "INSERT INTO station_outbox (client_key, station, thread, at, json) VALUES (?, ?, ?, ?, ?)",
      ["k_ok", commaStation, "7", 1, JSON.stringify({ text: "hi" })]
    );

    const host = new FakeHost();
    const time = host.time!;
    for (const method of ["GET", "POST", "PUT", "PATCH", "DELETE"])
      host.api.on(method, "/*", offline());
    const name = accountDbName("https://api.comma.test", "user-1");
    host.dbs.set(name, db);

    const core = startTestCore(host);
    const client = new CoreClient(inProcessOpener(core, host), {
      schedule: () => undefined,
    });
    let shown: StationTasksValue | undefined;
    core.observeSession(signedIn());
    client.subscribe(
      { topic: "stationTasks", workspace: WS },
      (v) => (shown = v as StationTasksValue),
      () => undefined
    );
    await time.pass(100);

    expect(db.all("PRAGMA user_version")[0]![0]).toBe(5);
    expect(shown?.tasks.map((task) => task.id)).toEqual([`station:${commaStation}:7`]);
    expect("url" in (shown?.tasks[0] ?? {})).toBe(false);
    expect(core.stationTasks.openHosts(WS)).toEqual(new Set([commaStation]));
    expect(db.all("SELECT station, json FROM station_task")).toEqual([
      [commaStation, expect.not.stringContaining('"url"')],
    ]);
    expect(db.all("SELECT station FROM station_entry")).toEqual([[commaStation]]);
    expect(db.all("SELECT station FROM station_outbox")).toEqual([[commaStation]]);
  });
});
