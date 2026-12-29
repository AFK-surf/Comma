import { CoreClient } from "@comma/core-kernel/client";
import { describe, expect, it } from "vitest";
import {
  FakeHost,
  inProcessOpener,
  json,
  signedIn,
  startTestCore,
} from "../src/testing/index.ts";

const record = {
  key_id: "key/1",
  name: "Automation",
  prefix: "salix_ak_abcdef",
  status: "active",
  kind: "api",
  created_by: "comma_user:user",
  created_at: 1700000000,
  updated_at: 1700000000,
  last_used_at: null,
  expires_at: null,
  base_url: "https://salix.example.com/v1",
};
const secret = "salix_ak_fixture_only";

function createdResponse(expires_at: number | null): ReturnType<typeof json> {
  const response = json(201, { ...record, key: secret, expires_at });
  return {
    ...response,
    headers: [...response.headers, ["cache-control", "no-store"]],
  };
}

describe("external API key REST calls", () => {
  it.each([
    {
      workspace: "personal/one",
      path: "/v1/comma/workspaces/personal%2Fone/api-keys",
      expires_at: undefined,
    },
    {
      workspace: "team two",
      path: "/v1/comma/workspaces/team%20two/api-keys",
      expires_at: 1900000000,
    },
  ])(
    "scopes list, create and delete to $workspace",
    async ({ workspace, path, expires_at }) => {
      const host = new FakeHost();
      const core = startTestCore(host);
      const client = new CoreClient(inProcessOpener(core, host), {
        schedule: () => undefined,
      });
      core.observeSession(signedIn());
      host.api.on("GET", path, [record]);
      host.api.on("POST", path, () => createdResponse(expires_at ?? null));
      host.api.on("DELETE", `${path}/key%2F1`, { deleted: true });
      const listing = client.call("workspaceApiKeys.list", { workspace });
      await host.time!.pass(100);
      expect(await listing).toEqual([record]);
      const created = client.call("workspaceApiKeys.create", {
        workspace,
        name: " Automation ",
        ...(expires_at === undefined ? {} : { expires_at }),
      });
      await host.time!.pass(100);
      expect(await created).toMatchObject({ name: "Automation", key: secret });
      expect(host.api.seen("POST", path)[0]?.body).toEqual({
        name: "Automation",
        ...(expires_at === undefined ? {} : { expires_at }),
      });
      const deleted = client.call("workspaceApiKeys.delete", {
        workspace,
        keyId: record.key_id,
      });
      await host.time!.pass(100);
      expect(await deleted).toEqual({ deleted: true });
      expect(host.api.seen("DELETE", `${path}/key%2F1`)).toHaveLength(1);
    }
  );

  it("uses the core clock for preset and custom expirations", async () => {
    const host = new FakeHost();
    const core = startTestCore(host);
    const client = new CoreClient(inProcessOpener(core, host), {
      schedule: () => undefined,
    });
    core.observeSession(signedIn());
    const time = host.time!;
    const epochSeconds = Math.floor(time.now() / 1000);
    const path = "/v1/comma/workspaces/workspace/api-keys";
    host.api.on("POST", path, () => createdResponse(null));

    const rejected = expect(
      client.call("workspaceApiKeys.create", {
        workspace: "workspace",
        name: "Past",
        expires_at: epochSeconds - 1,
      })
    ).rejects.toMatchObject({ code: "invalid_expiry" });
    await time.pass(100);
    await rejected;
    expect(host.api.seen("POST", path)).toHaveLength(0);

    const now = Math.floor(time.now() / 1000);
    const preset = client.call("workspaceApiKeys.create", {
      workspace: "workspace",
      name: "Monthly",
      expires_in_days: 30,
    });
    await time.pass(100);
    await preset;
    expect(host.api.seen("POST", path)[0]?.body).toEqual({
      name: "Monthly",
      expires_at: now + 30 * 86_400,
    });
  });
});
