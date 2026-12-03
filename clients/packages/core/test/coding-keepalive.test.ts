// The person's member sandbox keepalive through the core (coding.ts): read as the server answers it, and released.
import { CoreClient } from "@comma/core-kernel/client";
import { describe, expect, it } from "vitest";
import {
  FakeHost,
  inProcessOpener,
  signedIn,
  startTestCore,
} from "../src/testing/index.ts";

const WS = "wsp_1";
const KEEPALIVE = `/v1/comma/workspaces/${WS}/coding/sandbox/keepalive`;

function setup() {
  const host = new FakeHost();
  const core = startTestCore(host);
  const client = new CoreClient(inProcessOpener(core, host), {
    schedule: () => undefined,
  });
  core.observeSession(signedIn());
  return { client, api: host.api };
}

describe("coding keepalive", () => {
  it("reads the keepalive and releases every lease", async () => {
    const t = setup();
    t.api.on("GET", KEEPALIVE, {
      active: true,
      until: "2026-12-31T08:00:00Z",
      task_count: 2,
      task_ids: ["cnv_1", "cnv_2"],
    });
    t.api.on("POST", `${KEEPALIVE}/release`, {
      active: false,
      until: null,
      task_count: 0,
      task_ids: [],
      released: 2,
    });

    await expect(
      t.client.call("coding.keepalive", { workspaceId: WS })
    ).resolves.toEqual({
      active: true,
      until: "2026-12-31T08:00:00Z",
      taskCount: 2,
      taskIds: ["cnv_1", "cnv_2"],
    });
    await expect(
      t.client.call("coding.releaseKeepalive", { workspaceId: WS })
    ).resolves.toEqual({
      active: false,
      until: null,
      taskCount: 0,
      taskIds: [],
      released: 2,
    });
  });

  it("reads a keepalive held by more Tasks than it lists", async () => {
    const t = setup();
    const ids = Array.from({ length: 200 }, (_, i) => `cnv_${i}`);
    t.api.on("GET", KEEPALIVE, {
      active: true,
      until: "2026-12-31T08:00:00Z",
      task_count: 250,
      task_ids: ids,
    });
    await expect(
      t.client.call("coding.keepalive", { workspaceId: WS })
    ).resolves.toMatchObject({ active: true, taskCount: 250 });
  });
});
