import { CoreClient } from "@comma/core-kernel/client";
import { describe, expect, it } from "vitest";
import {
  FakeHost,
  inProcessOpener,
  json,
  signedIn,
  signedOut,
  startTestCore,
} from "../src/testing/index.ts";

const PREVIEW_PREFIX = "/v1/comma/public/im-guest/claims/";
const REDEEM = "/v1/comma/integrations/im-guest/claim";

function setup(withSession = true) {
  const host = new FakeHost();
  const core = startTestCore(host);
  const client = new CoreClient(inProcessOpener(core, host), {
    schedule: () => undefined,
  });
  if (withSession) {
    core.observeSession(signedIn());
  }
  return { client, core, time: host.time!, api: host.api };
}

describe("IM guest Magic Link claims", () => {
  it("previews valid, invalid, and unavailable tokens without requiring a session", async () => {
    const t = setup(false);
    t.api.on("GET", `${PREVIEW_PREFIX}cimc_valid_123`, () =>
      json(200, {
        provider: "telegram",
        peer_hint: "@alice",
        expires_at: 1_900_000_000,
      })
    );
    t.api.on("GET", `${PREVIEW_PREFIX}cimc_missing_123`, () =>
      json(404, { error: "im_guest_claim_invalid" })
    );
    t.api.on("GET", `${PREVIEW_PREFIX}cimc_down_123`, () =>
      json(503, { error: "im_guest_unavailable" })
    );

    const valid = t.client.call("imGuest.claim.preview", { token: "cimc_valid_123" });
    await t.time.pass(100);
    expect(await valid).toEqual({
      status: "valid",
      provider: "telegram",
      peerHint: "@alice",
      expiresAt: 1_900_000_000,
    });

    const invalid = t.client.call("imGuest.claim.preview", {
      token: "cimc_missing_123",
    });
    await t.time.pass(100);
    expect(await invalid).toEqual({ status: "invalid" });

    const unavailable = t.client.call("imGuest.claim.preview", {
      token: "cimc_down_123",
    });
    await t.time.pass(100);
    expect(await unavailable).toEqual({ status: "unavailable" });
  });

  it("redeems a claim into the requested workspace and preserves import status", async () => {
    const t = setup(true);
    t.api.on("POST", REDEEM, () =>
      json(200, {
        provider: "telegram",
        workspace_id: "ws_123",
        already_redeemed: false,
        return_url: "https://t.me/CommaTestBot",
        import: { import_id: "gim_1", status: "queued" },
        link: { connection_id: "conn_1" },
      })
    );

    const redeemed = t.client.call("imGuest.claim.redeem", {
      token: "cimc_ok_123",
      workspaceId: "ws_123",
    });
    await t.time.pass(100);
    expect(await redeemed).toEqual({
      status: "connected",
      provider: "telegram",
      workspaceId: "ws_123",
      alreadyRedeemed: false,
      importStatus: "queued",
      returnUrl: "https://t.me/CommaTestBot",
    });
    expect(t.api.seen("POST", REDEEM).at(-1)!.body).toEqual({
      token: "cimc_ok_123",
      workspace_id: "ws_123",
    });
  });

  it("retries workspace_provisioning and link_busy conflicts with bounded backoff", async () => {
    const t = setup(true);
    let attempts = 0;
    t.api.on("POST", REDEEM, () => {
      attempts += 1;
      if (attempts === 1) return json(409, { error: "workspace_provisioning" });
      if (attempts === 2) return json(409, { error: "telegram_link_busy" });
      return json(200, {
        provider: "telegram",
        workspace_id: "ws_ready",
        already_redeemed: false,
        import: { status: "running" },
      });
    });

    const redeemed = t.client.call("imGuest.claim.redeem", { token: "cimc_retry_1" });
    await t.time.pass(500);
    expect(attempts).toBe(1);
    await t.time.pass(1_000);
    expect(attempts).toBe(2);
    await t.time.pass(2_000);
    expect(attempts).toBe(3);
    expect(await redeemed).toEqual({
      status: "connected",
      provider: "telegram",
      workspaceId: "ws_ready",
      alreadyRedeemed: false,
      importStatus: "running",
      returnUrl: null,
    });
  });

  it("stops retrying transient 409 conflicts after the 60s budget and returns busy", async () => {
    const t = setup(true);
    let attempts = 0;
    t.api.on("POST", REDEEM, () => {
      attempts += 1;
      return json(409, { error: "workspace_provisioning" });
    });

    const redeemed = t.client.call("imGuest.claim.redeem", { token: "cimc_stuck_1" });
    await t.time.pass(65_000);
    expect(await redeemed).toEqual({ status: "busy" });
    expect(attempts).toBe(15);
  });

  it("reports channel_already_linked and succeeds when replaceExisting is true", async () => {
    const t = setup(true);
    t.api.on("POST", REDEEM, (request) => {
      const body = request.body as { replace_existing?: boolean };
      if (body.replace_existing) {
        return json(200, {
          provider: "imessage",
          workspace_id: "ws_1",
          already_redeemed: false,
          return_url: "sms:+14156054351",
          import: { status: "queued" },
        });
      }
      return json(409, { error: "channel_already_linked", provider: "imessage" });
    });

    const conflict = t.client.call("imGuest.claim.redeem", {
      token: "cimc_conflict_1",
    });
    await t.time.pass(100);
    expect(await conflict).toEqual({
      status: "channel_already_linked",
      provider: "imessage",
    });

    const replaced = t.client.call("imGuest.claim.redeem", {
      token: "cimc_conflict_1",
      replaceExisting: true,
    });
    await t.time.pass(100);
    expect(await replaced).toEqual({
      status: "connected",
      provider: "imessage",
      workspaceId: "ws_1",
      alreadyRedeemed: false,
      importStatus: "queued",
      returnUrl: "sms:+14156054351",
    });
  });

  it("maps guest_forbidden, invalid, and already_redeemed responses cleanly", async () => {
    const t = setup(true);
    t.api.on("POST", REDEEM, (request) => {
      const token = (request.body as { token?: string }).token;
      if (token === "cimc_guest") return json(403, { error: "guest_forbidden" });
      if (token === "cimc_expired")
        return json(404, { error: "im_guest_claim_invalid" });
      return json(200, {
        provider: "telegram",
        workspace_id: "ws_1",
        already_redeemed: true,
        return_url: "javascript:alert(1)",
        import: { status: "completed" },
      });
    });

    const guestRefusal = t.client.call("imGuest.claim.redeem", { token: "cimc_guest" });
    await t.time.pass(100);
    expect(await guestRefusal).toEqual({ status: "guest_forbidden" });

    const expired = t.client.call("imGuest.claim.redeem", { token: "cimc_expired" });
    await t.time.pass(100);
    expect(await expired).toEqual({ status: "invalid" });

    const replay = t.client.call("imGuest.claim.redeem", { token: "cimc_replay" });
    await t.time.pass(100);
    expect(await replay).toEqual({
      status: "connected",
      provider: "telegram",
      workspaceId: "ws_1",
      alreadyRedeemed: true,
      importStatus: "completed",
      returnUrl: null,
    });
  });

  it("aborts in-flight retry if the user signs out", async () => {
    const t = setup(true);
    let attempts = 0;
    t.api.on("POST", REDEEM, () => {
      attempts += 1;
      return json(409, { error: "workspace_provisioning" });
    });

    const redeemed = t.client.call("imGuest.claim.redeem", { token: "cimc_signout_1" });
    await t.time.pass(200);
    expect(attempts).toBe(1);
    t.core.observeSession(signedOut());
    const failure = expect(redeemed).rejects.toMatchObject({ code: "signed_out" });
    await t.time.pass(2_000);
    await failure;
    expect(attempts).toBe(1);
  });
});
