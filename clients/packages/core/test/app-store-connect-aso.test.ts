import { CoreClient, topicKey, type Topic } from "@comma/core-kernel/client";
import { expect, it } from "vitest";
import { ascOptimistic } from "../src/app-store-connect.ts";
import type { AscAso, AscScreenshotsValue } from "../src/contract.ts";
import {
  FakeHost,
  inProcessOpener,
  json,
  signedIn,
  startTestCore,
} from "../src/testing/index.ts";

const aso = (): AscAso => ({
  app_id: "1",
  country: "us",
  metadata: {
    app_id: "1",
    editable_version: { id: "v6", version_string: "1.0.6", app_store_state: null },
    live_version: null,
    app_infos: [
      {
        id: "info",
        localizations: [
          { id: "i-en", locale: "en-US", name: "Comma", subtitle: "Agents" },
          { id: "i-ja", locale: "ja", name: "Comma JA", subtitle: "JA" },
        ],
      },
    ],
    versions: [
      {
        id: "v6",
        version_string: "1.0.6",
        app_store_state: "PREPARE_FOR_SUBMISSION",
        editable: true,
        localizations: [
          { id: "v-en", locale: "en-US", keywords: "ai,agent" },
          { id: "v-ja", locale: "ja", keywords: "エージェント" },
        ],
      },
    ],
  },
  reviews: null,
  analytics: { ongoing_enabled: false, status: "not_enabled" },
  store_listing: null,
  category_rankings: null,
  keyword_ranks: null,
});

it("shows edited page text in its language at once, leaving other languages as they were", () => {
  const next = ascOptimistic(
    "aso",
    "metadata",
    {
      version_id: "v6",
      locale: "en-US",
      keywords: "ai,agent,tasks",
      subtitle: "Tasks",
    },
    aso()
  ) as AscAso;
  expect(next.metadata?.versions[0]?.localizations).toEqual([
    { id: "v-en", locale: "en-US", keywords: "ai,agent,tasks" },
    { id: "v-ja", locale: "ja", keywords: "エージェント" },
  ]);
  expect(next.metadata?.app_infos[0]?.localizations).toEqual([
    { id: "i-en", locale: "en-US", name: "Comma", subtitle: "Tasks" },
    { id: "i-ja", locale: "ja", name: "Comma JA", subtitle: "JA" },
  ]);
});

it("shows analytics as being made once they are turned on", () => {
  const next = ascOptimistic("aso", "analytics/enable", {}, aso()) as AscAso;
  expect(next.analytics).toEqual({ ongoing_enabled: true, status: "generating" });
});

const WS = "ws-1";
const base = `/v1/comma/workspaces/${WS}/plugins/app-store-connect`;
const shot = (id: string) => ({
  id,
  file_name: `${id}.png`,
  file_size: 1_200_000,
  width: 1290,
  height: 2796,
  state: "COMPLETE",
  image_url: `https://is1-ssl.mzstatic.com/${id}/600x1301bb.png`,
});
const screenshots = (ids: string[]) => ({
  app_id: "app-1",
  version_id: "v6",
  editable: true,
  version_localization_id: "v-en",
  locale: "en-US",
  sets: [{ id: "set-67", display_type: "APP_IPHONE_67", screenshots: ids.map(shot) }],
});

function setup() {
  const host = new FakeHost();
  const core = startTestCore(host);
  const client = new CoreClient(inProcessOpener(core, host), {
    schedule: () => undefined,
  });
  const values = new Map<string, unknown>();
  const watch = <T>(topic: Topic) => {
    const key = topicKey(topic);
    client.subscribe(
      topic,
      (v) => values.set(key, v),
      (e) => values.set(key, { error: e.code })
    );
    return () => values.get(key) as T;
  };
  core.observeSession(signedIn());
  return { client, time: host.time!, api: host.api, watch };
}

const query = (path: string) =>
  Object.fromEntries(new URLSearchParams(path.split("?")[1] ?? ""));
const ids = (value: AscScreenshotsValue | undefined) =>
  value?.status === "ready"
    ? value.data.sets.flatMap((set) => set.screenshots.map((s) => s.id))
    : null;

it("reads a version's screenshots, uploads one into its device size and reads them again", async () => {
  const t = setup();
  t.api.on("GET", `${base}/aso/screenshots`, screenshots(["s1", "s2"]));
  t.api.on("POST", `${base}/aso/screenshots`, { screenshot_id: "s3", uploaded: true });
  const topic = {
    topic: "ascScreenshots",
    workspace: WS,
    app: "app-1",
    version: "v6",
    locale: "en-US",
  };
  const value = t.watch<AscScreenshotsValue>(topic);
  await t.time.pass(100);
  expect(query(t.api.seen("GET", `${base}/aso/screenshots`)[0]!.path)).toEqual({
    app_id: "app-1",
    version_id: "v6",
    locale: "en-US",
  });
  expect(ids(value())).toEqual(["s1", "s2"]);

  t.api.on("GET", `${base}/aso/screenshots`, screenshots(["s1", "s2", "s3"]));
  await t.client.call("asc.screenshots.upload", {
    workspace: WS,
    app: "app-1",
    version: "v6",
    locale: "en-US",
    displayType: "APP_IPHONE_67",
    name: "Home.png",
    type: "image/png",
    bytes: new Uint8Array([0x89, 0x50, 0x4e, 0x47]),
  });
  await t.time.pass(100);
  const upload = t.api.seen("POST", `${base}/aso/screenshots`);
  expect(upload).toHaveLength(1);
  expect(query(upload[0]!.path)).toMatchObject({
    app_id: "app-1",
    version_id: "v6",
    locale: "en-US",
    display_type: "APP_IPHONE_67",
  });
  expect(value()).toMatchObject({ status: "ready", uploading: 0 });
  expect(ids(value())).toEqual(["s1", "s2", "s3"]);
});

it("refuses a file that is not a PNG or JPEG of at most 10 MB before it leaves the device", async () => {
  const t = setup();
  const upload = (type: string, size: number) =>
    t.client.call("asc.screenshots.upload", {
      workspace: WS,
      app: "app-1",
      locale: "en-US",
      displayType: "APP_IPHONE_67",
      name: "shot",
      type,
      bytes: new Uint8Array(size),
    });
  await expect(upload("image/gif", 10)).rejects.toMatchObject({
    code: "invalid_params",
  });
  await expect(upload("image/png", 10 * 1024 * 1024 + 1)).rejects.toMatchObject({
    code: "invalid_params",
  });
  expect(t.api.seen("POST", `${base}/aso/screenshots`)).toHaveLength(0);
});

it("takes a removed screenshot out at once and brings it back when App Store Connect refuses", async () => {
  const t = setup();
  t.api.on("GET", `${base}/aso/screenshots`, screenshots(["s1", "s2"]));
  t.api.on(
    "DELETE",
    `${base}/aso/screenshots/s2`,
    json(422, { error: "version_not_editable", code: "version_not_editable" })
  );
  const value = t.watch<AscScreenshotsValue>({
    topic: "ascScreenshots",
    workspace: WS,
    app: "app-1",
    version: "v6",
    locale: "en-US",
  });
  await t.time.pass(100);

  const letGo = t.api.hold("DELETE", `${base}/aso/screenshots/s2`);
  const removal = t.client.call("asc.screenshots.delete", {
    workspace: WS,
    app: "app-1",
    version: "v6",
    locale: "en-US",
    screenshot: "s2",
  });
  // The removal shows within the core's coalescing window, while App Store Connect has not answered.
  await t.time.pass(200);
  expect(ids(value())).toEqual(["s1"]);
  letGo();
  await expect(removal).rejects.toMatchObject({ code: "version_not_editable" });
  await t.time.pass(100);
  expect(t.api.seen("DELETE", `${base}/aso/screenshots/s2`)).toHaveLength(1);
  expect(ids(value())).toEqual(["s1", "s2"]);
});
