import { CoreClient, topicKey } from "@comma/core-kernel/client";
import { describe, expect, it } from "vitest";
import type {
  AgentLocationRequestsValue,
  LocationSharingValue,
} from "../src/contract.ts";
import {
  FakeHost,
  inProcessOpener,
  json,
  signedIn,
  startTestCore,
} from "../src/testing/index.ts";

const workspace = { group_id: "g", id: "wsp", name: "Work", status: "ready" };
const ensureHome = "/v1/comma/groups/g/assistant-chat";
const messages = "/v1/comma/groups/g/conversations/home/messages";
const home = {
  group_id: "g",
  id: "home",
  kind: "user_chat",
  title: "Home",
  status: "active",
};
const readAt = Date.UTC(2026, 10, 12, 3, 0, 0);
const tokyo = { latitude: 35.6812, longitude: 139.7671, accuracy: 25, readAt };

function setup() {
  const host = new FakeHost();
  host.api.on("GET", "/v1/comma/workspaces", { data: [workspace] });
  host.api.on("GET", "/v1/comma/groups/g/conversations", { data: [] });
  host.api.onStream("/v1/comma/groups/g/conversations/events");
  host.api.on("POST", ensureHome, home);
  host.api.on("POST", messages, json(202, { ...home, accepted_message_id: "m-new" }));
  const core = startTestCore(host);
  const client = new CoreClient(inProcessOpener(core, host), {
    schedule: () => undefined,
  });
  const values = new Map<string, unknown>();
  const sharing = { topic: "locationSharing" } as const;
  client.subscribe(
    sharing,
    (v) => values.set(topicKey(sharing), v),
    () => undefined
  );
  core.observeSession(signedIn());
  let sent = 0;
  const send = async () => {
    const id = `0b8f2c4e-4f1a-4c6d-9b7e-2a1d3c5e7f9${sent++}`;
    const answer = client.call("quickChat.sendMessage", {
      client_request_id: id,
      text: "Lunch nearby?",
    });
    await host.time!.pass(100);
    await answer;
    const bodies = host.api
      .seen("POST", messages)
      .map((r) => r.body as Record<string, unknown>);
    return bodies[bodies.length - 1]!;
  };
  return {
    host,
    client,
    send,
    enabled: () =>
      (values.get(topicKey(sharing)) as LocationSharingValue | undefined)?.enabled,
  };
}

describe("location sharing", () => {
  it("is off until the person turns it on, and a position given meanwhile goes nowhere", async () => {
    const t = setup();
    await t.host.time!.pass(100);
    expect(t.enabled()).toBe(false);
    await t.client.call("locationSharing.report", { position: tokyo });
    expect(await t.send()).not.toHaveProperty("client_location");
  });

  it("sends the phone's newest position with each message while on, and forgets it when turned off", async () => {
    const t = setup();
    await t.client.call("locationSharing.set", { enabled: true });
    await t.host.time!.pass(100);
    expect(t.enabled()).toBe(true);
    // Turned on, but the phone has not read a position yet.
    expect(await t.send()).not.toHaveProperty("client_location");

    await t.client.call("locationSharing.report", { position: tokyo });
    expect((await t.send()).client_location).toEqual({
      latitude: 35.6812,
      longitude: 139.7671,
      accuracy_m: 25,
      read_at: "2026-11-12T03:00:00.000Z",
    });

    // The app left the front: the position goes with no later message.
    await t.client.call("locationSharing.report", { position: null });
    expect(await t.send()).not.toHaveProperty("client_location");

    await t.client.call("locationSharing.report", { position: tokyo });
    await t.client.call("locationSharing.set", { enabled: false });
    await t.host.time!.pass(100);
    expect(t.enabled()).toBe(false);
    expect(await t.send()).not.toHaveProperty("client_location");
    // Turned on again, the old position is not brought back.
    await t.client.call("locationSharing.set", { enabled: true });
    expect(await t.send()).not.toHaveProperty("client_location");
  });

  it("refuses a position outside the globe", async () => {
    const t = setup();
    await t.client.call("locationSharing.set", { enabled: true });
    await t.host.time!.pass(100);
    await expect(
      t.client.call("locationSharing.report", { position: { ...tokyo, latitude: 91 } })
    ).rejects.toMatchObject({ code: "invalid_params" });
  });

  it("isolates location sharing per workspace and keeps Team workspaces off by default", async () => {
    const personal = {
      group_id: "g_personal",
      id: "ws_personal",
      kind: "standard",
      name: "Personal",
      status: "ready",
    };
    const team = {
      group_id: "g_team",
      id: "ws_team",
      kind: "team",
      name: "Acme Corp",
      org_id: "org_acme",
      org_name: "Acme Corp",
      status: "ready",
    };
    const personalHome = {
      group_id: "g_personal",
      id: "home_p",
      kind: "user_chat",
      title: "Home",
      status: "active",
    };
    const teamHome = {
      group_id: "g_team",
      id: "home_t",
      kind: "user_chat",
      title: "Home",
      status: "active",
    };
    const personalMessages =
      "/v1/comma/groups/g_personal/conversations/home_p/messages";
    const teamMessages = "/v1/comma/groups/g_team/conversations/home_t/messages";

    const host = new FakeHost();
    host.api.on("GET", "/v1/comma/workspaces", { data: [personal, team] });
    host.api.on("GET", "/v1/comma/groups/g_personal/conversations", { data: [] });
    host.api.on("GET", "/v1/comma/groups/g_team/conversations", { data: [] });
    host.api.onStream("/v1/comma/groups/g_personal/conversations/events");
    host.api.onStream("/v1/comma/groups/g_team/conversations/events");
    host.api.onStream("/v1/comma/location-requests/events");
    host.api.on("POST", "/v1/comma/groups/g_personal/assistant-chat", personalHome);
    host.api.on("POST", "/v1/comma/groups/g_team/assistant-chat", teamHome);
    host.api.on(
      "POST",
      personalMessages,
      json(202, { ...personalHome, accepted_message_id: "m-p" })
    );
    host.api.on(
      "POST",
      teamMessages,
      json(202, { ...teamHome, accepted_message_id: "m-t" })
    );

    const core = startTestCore(host);
    const client = new CoreClient(inProcessOpener(core, host), {
      schedule: () => undefined,
    });
    const values = new Map<string, unknown>();
    const sharing = { topic: "locationSharing" } as const;
    const ownRequests = { topic: "agentLocationRequests" } as const;
    client.subscribe(
      sharing,
      (v) => values.set(topicKey(sharing), v),
      () => undefined
    );
    client.subscribe(
      ownRequests,
      (v) => values.set(topicKey(ownRequests), v),
      () => undefined
    );
    client.subscribe(
      { topic: "workspaces" },
      () => undefined,
      () => undefined
    );
    core.observeSession(signedIn());
    await host.time!.pass(100);

    const enabled = () =>
      (values.get(topicKey(sharing)) as LocationSharingValue | undefined)?.enabled;
    const locationRequests = () =>
      (values.get(topicKey(ownRequests)) as AgentLocationRequestsValue | undefined)
        ?.requests;

    let sent = 0;
    const send = async (endpoint: string) => {
      const id = `1b8f2c4e-4f1a-4c6d-9b7e-2a1d3c5e7f9${sent++}`;
      const answer = client.call("quickChat.sendMessage", {
        client_request_id: id,
        text: "Where am I?",
      });
      await host.time!.pass(100);
      await answer;
      const bodies = host.api
        .seen("POST", endpoint)
        .map((r) => r.body as Record<string, unknown>);
      return bodies[bodies.length - 1]!;
    };

    // Enable location sharing in Personal and verify Personal messages carry GPS.
    await client.call("locationSharing.set", { enabled: true });
    await host.time!.pass(100);
    expect(enabled()).toBe(true);
    // Pending auto-answer requests only expose workspaces with sharing enabled (Personal, never Team).
    const requestStream = host.api.open("/v1/comma/location-requests/events")!;
    requestStream.named("snapshot", {
      data: [
        {
          id: "cap-personal",
          type: "location",
          status: "pending",
          group_id: "g_personal",
          conversation_id: "home_p",
          location: { reason: "Nearby cafes." },
        },
        {
          id: "cap-team",
          type: "location",
          status: "pending",
          group_id: "g_team",
          conversation_id: "home_t",
          location: { reason: "Office weather." },
        },
      ],
    });
    await host.time!.pass(100);
    expect(locationRequests()).toEqual([
      { id: "cap-personal", group: "g_personal", conversation: "home_p" },
    ]);
    await client.call("locationSharing.report", { position: tokyo });
    expect((await send(personalMessages)).client_location).toEqual({
      latitude: 35.6812,
      longitude: 139.7671,
      accuracy_m: 25,
      read_at: "2026-11-12T03:00:00.000Z",
    });

    // Switch to Team workspace: sharing defaults to OFF and forgets cached GPS.
    await client.call("workspace.select", { workspace: "ws_team" });
    await host.time!.pass(100);
    expect(enabled()).toBe(false);
    await client.call("locationSharing.report", { position: tokyo });
    expect(await send(teamMessages)).not.toHaveProperty("client_location");

    // Explicitly turning Team on works independently of Personal.
    await client.call("locationSharing.set", { enabled: true });
    await host.time!.pass(100);
    expect(enabled()).toBe(true);
    await client.call("locationSharing.report", { position: tokyo });
    expect((await send(teamMessages)).client_location).toEqual({
      latitude: 35.6812,
      longitude: 139.7671,
      accuracy_m: 25,
      read_at: "2026-11-12T03:00:00.000Z",
    });

    // Turning Personal off does not disable Team.
    await client.call("workspace.select", { workspace: "ws_personal" });
    await host.time!.pass(100);
    expect(enabled()).toBe(true);
    await client.call("locationSharing.set", { enabled: false });
    await host.time!.pass(100);
    expect(enabled()).toBe(false);

    await client.call("workspace.select", { workspace: "ws_team" });
    await host.time!.pass(100);
    expect(enabled()).toBe(true);
  });
});
