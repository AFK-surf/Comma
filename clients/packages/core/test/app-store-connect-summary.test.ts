import { CoreClient, topicKey, type Topic } from "@comma/core-kernel/client";
import { describe, expect, it } from "vitest";
import type { AscSummaryValue } from "../src/contract.ts";
import {
  FakeHost,
  inProcessOpener,
  json,
  signedIn,
  startTestCore,
} from "../src/testing/index.ts";

const WS = "ws-1";
const base = `/v1/comma/workspaces/${WS}/plugins/app-store-connect`;
const status = {
  plugin_enabled: true,
  connected: true,
  needs_reauthorization: false,
  has_vendor_number: true,
  default_app_id: "app-1",
  default_app_name: "Comma",
  default_bundle_id: "surf.comma.ios",
  apps: [{ id: "app-1", name: "Comma", bundle_id: "surf.comma.ios" }],
};
const summary = (tone: "attention" | "neutral") => ({
  app_id: "app-1",
  cached: false,
  generated_at: "2026-11-25T12:00:00Z",
  items: [
    { view: "testflight", text: "Latest #23, 3 active", tone: "neutral" },
    {
      view: "aso",
      text: tone === "attention" ? "2 low-rating reviews need reply" : "All replied",
      tone,
    },
  ],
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

const query = (path: string) => new URLSearchParams(path.split("?")[1] ?? "");

describe("the New Tab page's launch readiness", () => {
  it("reads the default app's summary in the reader's language, and again past the cache after a change", async () => {
    const t = setup();
    t.api.on("GET", `${base}/status`, status);
    t.api.on("GET", `${base}/summary`, summary("attention"));
    t.api.on("POST", `${base}/aso/reviews/reply`, { ok: true });
    const value = t.watch<AscSummaryValue>({
      topic: "ascSummary",
      workspace: WS,
      locale: "zh-CN",
    });
    await t.time.pass(100);

    const first = t.api.seen("GET", `${base}/summary`);
    expect(first).toHaveLength(1);
    expect(Object.fromEntries(query(first[0]!.path))).toEqual({
      app_id: "app-1",
      locale: "zh-CN",
    });
    expect(value()).toMatchObject({
      status: "ready",
      reading: false,
      data: { items: [{ view: "testflight" }, { view: "aso", tone: "attention" }] },
    });

    // A reply sent from the ASO view settles the line: the summary is read again, past the server's cache.
    t.api.on("GET", `${base}/summary`, summary("neutral"));
    await t.client.call("asc.act", {
      workspace: WS,
      view: "aso",
      op: "reviews/reply",
      body: { review_id: "r1", response_body: "Thanks" },
    });
    await t.time.pass(100);
    const again = t.api.seen("GET", `${base}/summary`);
    expect(again).toHaveLength(2);
    expect(query(again[1]!.path).get("refresh")).toBe("1");
    expect(value()).toMatchObject({
      status: "ready",
      data: { items: [{}, { view: "aso", tone: "neutral" }] },
    });
  });

  it("keeps what it read when a later read fails, and says why when none ever worked", async () => {
    const t = setup();
    t.api.on("GET", `${base}/status`, status);
    t.api.on("GET", `${base}/summary`, summary("attention"));
    const value = t.watch<AscSummaryValue>({ topic: "ascSummary", workspace: WS });
    await t.time.pass(100);
    expect(value()).toMatchObject({ status: "ready" });

    t.api.on("GET", `${base}/summary`, json(502, { error: "upstream_error" }));
    await t.client.call("asc.refresh", { workspace: WS });
    await t.time.pass(100);
    expect(value()).toMatchObject({ status: "ready", reading: false });

    const other = setup();
    other.api.on("GET", `${base}/status`, status);
    other.api.on(
      "GET",
      `${base}/summary`,
      json(409, { error: "reauthorization_required", code: "reauthorization_required" })
    );
    const failed = other.watch<AscSummaryValue>({ topic: "ascSummary", workspace: WS });
    await other.time.pass(100);
    // A 409 asks for a new sign-in; it never signs the Comma user out.
    expect(failed()).toEqual({ status: "error", problem: "reauthorization_required" });
  });
});
