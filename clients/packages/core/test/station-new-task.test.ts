import { CoreClient, topicKey, type Topic } from "@comma/core-kernel/client";
import { describe, expect, it } from "vitest";
import { stationRunEfforts } from "../src/chat/public.ts";
import type { ChatViewValue, StationProfile, StationsValue } from "../src/contract.ts";
import {
  FakeHost,
  FakeStations,
  fakeCredential,
  inProcessOpener,
  json,
  signedIn,
  startTestCore,
} from "../src/testing/index.ts";

const WS = "wsp_1";

function setup(listed = ["st_a"]) {
  const host = new FakeHost();
  const time = host.time!;
  const stations = new FakeStations(() => time.now());
  host.stationMesh = stations.ports;
  const seconds = () => Math.floor(time.now() / 1000);
  host.api
    .on("GET", "/v1/comma/stations/me", {
      user: { id: "user-1", email: "user-1@example.test", name: "Ada" },
      workspaces: [{ id: WS, name: "Main", role: "owner" }],
      relay_urls: [],
    })
    .on("GET", "/v1/comma/workspaces", {
      data: [{ id: WS, group_id: "grp_1", name: "Main", status: "ready" }],
    })
    .on("GET", `/v1/comma/workspaces/${WS}/stations`, {
      stations: listed.map((id) => ({ id, name: id, version: "1", online: true })),
    })
    .onStream(`/v1/comma/workspaces/${WS}/stations/events`)
    .on("POST", `/v1/comma/workspaces/${WS}/station-credential`, (request) =>
      json(200, {
        credential: fakeCredential({
          ws: WS,
          device: (request.body as { device: string }).device,
          role: "owner",
          exp: seconds() + 86_400,
        }),
        expires_at: seconds() + 86_400,
      })
    );
  const a = stations.station("st_a", WS);
  const core = startTestCore(host);
  const client = new CoreClient(inProcessOpener(core, host, "win_main"), {
    schedule: () => undefined,
  });
  const values = new Map<string, unknown>();
  const watch = <T>(topic: Topic) => {
    const k = topicKey(topic);
    client.subscribe(
      topic,
      (v) => values.set(k, v),
      () => undefined
    );
    return () => values.get(k) as T;
  };
  core.observeSession(signedIn());
  watch({ topic: "stations", workspace: WS });
  return { time, stations, a, client, watch };
}

describe("Tasks made on a station from here", () => {
  it("lists what a new Task can run on, with each profile's models", async () => {
    const t = setup();
    t.a.profiles = [
      {
        id: "work",
        name: "Work",
        runtime: "codex",
        model: "gpt-5.5",
        models: ["gpt-5.5", "gpt-5.4"],
      },
      { id: "claude", runtime: "claude", runtimes: ["claude"] },
    ];
    await t.time.pass(100);
    expect(
      await t.client.call("stations.profiles", { workspace: WS, station: "st_a" })
    ).toEqual([
      {
        id: "work",
        name: "Work",
        runtimes: ["codex"],
        model: "gpt-5.5",
        models: ["gpt-5.5", "gpt-5.4"],
      },
      { id: "claude", name: "claude", runtimes: ["claude"], model: null, models: [] },
    ]);
  });

  it("makes a Task with its first message once per key, which opens as any Task", async () => {
    const t = setup();
    await t.time.pass(100);
    const asked = {
      workspace: WS,
      station: "st_a",
      key: "task-1",
      runtime: "codex",
      profile: "work",
      model: "gpt-5.5",
      title: "Fix the build",
      text: "fix the build",
    };
    const made = await t.client.call("stations.newTask", asked);
    // Named as any Task is, it opens as one.
    expect(made).toEqual({
      session: "s_codex_100",
      thread: 100,
      groupId: "grp_1",
      conversationId: "station:st_a:100",
    });
    expect(t.a.sessions).toEqual([
      {
        runtime: "codex",
        profile: "work",
        model: "gpt-5.5",
        title: "Fix the build",
        clientKey: "task-1",
      },
    ]);
    await t.time.pass(100);
    const chat = t.watch<ChatViewValue>({
      topic: "chatView",
      workspace: WS,
      group: "grp_1",
      conversation: "station:st_a:100",
      surface: "win_main",
    });
    await t.time.pass(100);
    expect(chat()?.state?.serverMessages.map((m) => m.text)).toEqual(["fix the build"]);

    // Made again with the same key (an answer that did not come back): the same Task, its message not sent twice.
    expect(await t.client.call("stations.newTask", asked)).toEqual(made);
    await t.time.pass(100);
    expect(t.a.sessions).toHaveLength(1);
    expect(t.a.writes.filter((w) => w.path === "/threads/100/messages")).toHaveLength(
      1
    );
  });

  it("makes a Task whose first message is the files put on its station, with no words", async () => {
    const t = setup();
    await t.time.pass(100);
    const spec = await t.client.call("stations.upload", {
      workspace: WS,
      station: "st_a",
      name: "spec.pdf",
      bytes: "AQID",
    });
    expect(spec).toEqual({ name: "spec.pdf", path: "/uploads/spec.pdf", size: 3 });
    expect(
      await t.client.call("stations.newTask", {
        workspace: WS,
        station: "st_a",
        key: "task-files",
        runtime: "codex",
        text: "",
        attachments: [spec],
      })
    ).toMatchObject({ session: "s_codex_100", thread: 100 });
    await t.time.pass(100);
    expect(t.a.writes.find((w) => w.path === "/threads/100/messages")?.body).toEqual({
      text: "",
      attachments: [spec],
    });
  });

  it("says the machine is offline when its station is not reached", async () => {
    const t = setup(["st_a", "st_gone"]);
    await t.time.pass(100);
    await expect(
      t.client.call("stations.newTask", {
        workspace: WS,
        station: "st_gone",
        key: "task-2",
        runtime: "claude",
        text: "hello",
      })
    ).rejects.toMatchObject({ code: "machine_offline" });
  });

  it("reads modelEfforts from station profile checks and forwards effort on newTask", async () => {
    const t = setup();
    t.a.profiles = [
      {
        id: "work",
        name: "Work",
        runtime: "codex",
        model: "gpt-6-astra",
        models: ["gpt-6-astra", "gpt-5.6-sol"],
        check: {
          state: "ok",
          modelEfforts: {
            codex: {
              "gpt-6-astra": ["low", "medium", "high", "xhigh", "max"],
              "gpt-5.6-sol": [],
            },
          },
        },
      },
    ];
    await t.time.pass(100);
    const profiles = (await t.client.call("stations.profiles", {
      workspace: WS,
      station: "st_a",
    })) as StationProfile[];
    expect(profiles).toEqual([
      {
        id: "work",
        name: "Work",
        runtimes: ["codex"],
        model: "gpt-6-astra",
        models: ["gpt-6-astra", "gpt-5.6-sol"],
        modelEfforts: {
          codex: {
            "gpt-6-astra": ["low", "medium", "high", "xhigh", "max"],
            "gpt-5.6-sol": [],
          },
        },
      },
    ]);
    expect(
      stationRunEfforts("codex", "openai/gpt-6-astra", profiles[0]?.modelEfforts)
    ).toEqual(["low", "medium", "high", "xhigh", "max"]);
    expect(
      stationRunEfforts("codex", "gpt-5.6-sol", profiles[0]?.modelEfforts)
    ).toEqual([]);
    expect(stationRunEfforts("codex", "gpt-6-luna", profiles[0]?.modelEfforts)).toEqual(
      ["minimal", "low", "medium", "high", "xhigh"]
    );
    expect(stationRunEfforts("hermes", "any")).toEqual([]);

    await t.client.call("stations.newTask", {
      workspace: WS,
      station: "st_a",
      key: "task-effort",
      runtime: "codex",
      profile: "work",
      model: "gpt-6-astra",
      effort: "xhigh",
      text: "check carefully",
    });
    expect(t.a.sessions).toEqual([
      {
        runtime: "codex",
        profile: "work",
        model: "gpt-6-astra",
        effort: "xhigh",
        clientKey: "task-effort",
      },
    ]);
  });

  it("filters profiles whose runtimes are marked uninstalled in overview updates while guarding startup race", async () => {
    const t = setup();
    t.a.profiles = [
      { id: "codex-only", name: "Codex", runtime: "codex" },
      { id: "multi", name: "Multi", runtime: "codex", runtimes: ["codex", "claude"] },
    ];
    t.a.updates = [
      { id: "station", installed: true },
      { id: "codex", installed: false },
      { id: "claude", installed: true },
    ];
    await t.time.pass(100);
    expect(
      await t.client.call("stations.profiles", { workspace: WS, station: "st_a" })
    ).toEqual([
      { id: "multi", name: "Multi", runtimes: ["claude"], model: null, models: [] },
    ]);

    // Startup race: station.installed === false means initial check has not run yet — do not filter.
    t.a.updates = [
      { id: "station", installed: false },
      { id: "codex", installed: false },
      { id: "claude", installed: false },
    ];
    expect(
      await t.client.call("stations.profiles", { workspace: WS, station: "st_a" })
    ).toEqual([
      { id: "codex-only", name: "Codex", runtimes: ["codex"], model: null, models: [] },
      {
        id: "multi",
        name: "Multi",
        runtimes: ["codex", "claude"],
        model: null,
        models: [],
      },
    ]);

    // Legacy overview with empty updates array keeps all profiles unfiltered.
    t.a.updates = [];
    expect(
      await t.client.call("stations.profiles", { workspace: WS, station: "st_a" })
    ).toHaveLength(2);

    // Legacy overview omitting the updates field entirely (undefined) keeps all profiles unfiltered.
    t.a.on("GET", "/overview", () => ({
      status: 200,
      headers: [["content-type", "application/json"]],
      body: new TextEncoder().encode(
        JSON.stringify({
          profiles: [
            { id: "codex-only", name: "Codex", runtime: "codex" },
            {
              id: "multi",
              name: "Multi",
              runtime: "codex",
              runtimes: ["codex", "claude"],
            },
          ],
        })
      ),
    }));
    expect(
      await t.client.call("stations.profiles", { workspace: WS, station: "st_a" })
    ).toHaveLength(2);
  });

  it("projects connectorAuthRequired and noModels onto stations topic from GET /overview and clears them on recovery", async () => {
    const t = setup();
    const stationsTopic = t.watch<StationsValue>({ topic: "stations", workspace: WS });
    t.a.profiles = [];
    t.a.connectorState = "auth_required";
    await t.time.pass(100);

    expect(
      await t.client.call("stations.profiles", { workspace: WS, station: "st_a" })
    ).toEqual([]);
    await t.time.pass(100);
    expect(stationsTopic()?.stations[0]).toMatchObject({
      id: "st_a",
      connectorAuthRequired: true,
      noModels: true,
    });

    // Once credentials recover and a runnable profile is served, both flags are omitted again.
    t.a.connectorState = null;
    t.a.profiles = [
      {
        id: "claude",
        name: "Claude",
        runtime: "claude",
        model: "claude-sonnet-4-6",
        models: ["claude-sonnet-4-6"],
      },
    ];
    await t.client.call("stations.profiles", { workspace: WS, station: "st_a" });
    await t.time.pass(100);
    const recovered = stationsTopic()?.stations[0];
    expect(recovered?.connectorAuthRequired).toBeUndefined();
    expect(recovered?.noModels).toBeUndefined();
  });
});
