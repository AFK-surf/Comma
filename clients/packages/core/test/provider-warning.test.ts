import { CoreClient } from "@comma/core-kernel/client";
import { expect, it } from "vitest";
import type { ProviderWarning } from "../src/contract.ts";
import {
  FakeHost,
  inProcessOpener,
  json,
  offline,
  signedIn,
  startTestCore,
} from "../src/testing/index.ts";

const WS = "ws-1";
const E1 = "a".repeat(64);
const E2 = "b".repeat(64);
const topic = { topic: "providerWarning", workspace: WS };
const path = `/v1/comma/workspaces/${WS}/provider-warning`;
const wire = (over: Record<string, unknown> = {}) => ({
  profile_id: "pf_claude",
  provider: "claude",
  account_label: "lin@example.com",
  epoch: E1,
  dismissed: false,
  ...over,
});
const shown: ProviderWarning = {
  profileId: "pf_claude",
  provider: "claude",
  accountLabel: "lin@example.com",
  epoch: E1,
  dismissed: false,
};

function setup() {
  const host = new FakeHost();
  host.api.on("GET", "/v1/comma/workspaces", {
    data: [{ id: WS, group_id: "g-1", name: "Mine", status: "ready" }],
  });
  const core = startTestCore(host);
  const client = new CoreClient(inProcessOpener(core, host), {
    schedule: () => undefined,
  });
  /** Each value the topic sent, in order. */
  const told: (ProviderWarning | null)[] = [];
  client.subscribe(
    topic,
    (v) => told.push(v as ProviderWarning | null),
    () => undefined
  );
  core.observeSession(signedIn());
  const warning = () => told.at(-1);
  const close = (epoch = E1, profileId = "pf_claude") =>
    client.call("providerWarning.dismiss", { workspace: WS, profileId, epoch });
  const refresh = () => client.call("providerWarning.refresh", { workspace: WS });
  return {
    api: host.api,
    client,
    close,
    core,
    refresh,
    time: host.time!,
    told,
    warning,
  };
}

const answeredBy = (queue: ((warning: unknown) => void)[]) => () =>
  new Promise<ReturnType<typeof json>>((resolve) =>
    queue.push((warning) => resolve(json(200, { warning })))
  );

/** The same, each read and dismissal answered when the test says so, oldest first. */
async function setupOrdered() {
  const t = setup();
  const reads: ((warning: unknown) => void)[] = [];
  const dismissals: ((warning: unknown) => void)[] = [];
  t.api.on("GET", path, answeredBy(reads));
  t.api.on("POST", `${path}/dismiss`, answeredBy(dismissals));
  const answer = async (queue: typeof reads, warning: unknown) => {
    queue.shift()!(warning);
    await t.time.pass(100);
  };
  await t.time.pass(100);
  await answer(reads, wire());
  return {
    ...t,
    waiting: () => ({ reads: reads.length, dismissals: dismissals.length }),
    answerRead: (warning: unknown) => answer(reads, warning),
    answerDismissal: (warning: unknown) => answer(dismissals, warning),
    start: async (...calls: Promise<unknown>[]) => {
      void Promise.allSettled(calls);
      await t.time.pass(100);
    },
  };
}

it("shows the plan that was signed out, and that its notice was closed for this sign-out only", async () => {
  const t = setup();
  let current = wire();
  t.api.on("GET", path, () => json(200, { warning: current }));
  t.api.on("POST", `${path}/dismiss`, () => {
    current = wire({ dismissed: true });
    return json(200, { warning: current });
  });
  await t.time.pass(100);
  expect(t.warning()).toEqual(shown);

  await t.close();
  await t.time.pass(100);
  expect(t.warning()).toEqual({ ...shown, dismissed: true });
  const dismissals = t.api.seen("POST", `${path}/dismiss`);
  expect(dismissals.map((request) => request.body)).toEqual([
    { profile_id: "pf_claude", epoch: E1 },
  ]);
  // Closed already: nothing to ask the server.
  await t.close();
  expect(t.api.seen("POST", `${path}/dismiss`)).toHaveLength(1);

  // Signed out once more later: a notice of its own.
  current = wire({ epoch: E2 });
  await t.refresh();
  await t.time.pass(100);
  expect(t.warning()).toEqual({ ...shown, epoch: E2 });
});

it("does not reopen a notice closed while a read was under way", async () => {
  const t = setup();
  let dismissed = false;
  t.api.on("GET", path, () => json(200, { warning: wire({ dismissed }) }));
  t.api.on("POST", `${path}/dismiss`, () => {
    dismissed = true;
    return json(200, { warning: wire({ dismissed }) });
  });
  await t.time.pass(100);
  const read = t.refresh();
  await t.close();
  await read;
  await t.time.pass(100);
  expect(t.warning()).toMatchObject({ dismissed: true });
});

it("keeps a notice closed while the server is being told, whatever a read says meanwhile", async () => {
  const t = await setupOrdered();
  await t.start(t.close());
  await t.start(t.refresh());
  // Read before the server kept the dismissal.
  await t.answerRead(wire());
  expect(t.warning()).toEqual({ ...shown, dismissed: true });
  // Read before it too, answered after it.
  await t.start(t.refresh());
  await t.answerDismissal(wire({ dismissed: true }));
  await t.answerRead(wire());
  expect(t.warning()).toEqual({ ...shown, dismissed: true });
  await t.answerRead(wire({ dismissed: true }));
  expect(t.waiting()).toEqual({ reads: 0, dismissals: 0 });
  expect(t.told.map((warning) => warning?.dismissed)).toEqual([undefined, false, true]);
});

it.each([
  ["another sign-out", wire({ epoch: E2 }), { ...shown, epoch: E2 }],
  ["none", null, null],
])(
  "does not go back to a closed notice once %s was read",
  async (_name, newer, expected) => {
    const t = await setupOrdered();
    await t.start(t.close());
    await t.start(t.refresh());
    await t.answerRead(newer);
    expect(t.warning()).toEqual(expected);
    await t.answerDismissal(wire({ dismissed: true }));
    expect(t.warning()).toEqual(expected);
    // The server says what holds.
    await t.answerRead(newer);
    expect(t.warning()).toEqual(expected);
    expect(t.waiting()).toEqual({ reads: 0, dismissals: 0 });
  }
);

it("closes only the sign-out it was asked to", async () => {
  const t = await setupOrdered();
  await t.start(t.close(E2), t.close(E1, "pf_codex"));
  expect(t.waiting().dismissals).toBe(0);
  expect(t.warning()).toEqual(shown);
});

it("drops what was asked for another account", async () => {
  const t = await setupOrdered();
  await t.start(t.close());
  t.core.observeSession(signedIn("usr_other"));
  await t.time.pass(100);
  await t.answerRead(null);
  await t.answerDismissal(wire({ dismissed: true }));
  expect(t.warning()).toBeNull();
});

it("reads on a timer never, on focus at most once per interval, and keeps what shows when a read fails", async () => {
  const t = setup();
  let online = true;
  t.api.on("GET", path, () => (online ? json(200, { warning: wire() }) : offline()));
  await t.time.pass(100);
  await t.time.pass(600_000, 10_000);
  expect(t.api.seen("GET", path)).toHaveLength(1);

  const focus = () =>
    t.client.call("providerWarning.refresh", { workspace: WS, minIntervalMs: 30_000 });
  await focus();
  await focus();
  expect(t.api.seen("GET", path)).toHaveLength(2);

  online = false;
  await t.refresh();
  await t.time.pass(100);
  expect(t.warning()).toEqual(shown);
});

it("is over once the plan signs in again", async () => {
  const t = setup();
  const profiles = `/v1/comma/workspaces/${WS}/subscription-accounts`;
  let signedOut = true;
  t.api.on("GET", path, () => json(200, { warning: signedOut ? wire() : null }));
  t.api.on("GET", profiles, { accounts: [], next: "" });
  t.api.on("POST", `${profiles}/oauth/attempt-1`, () => {
    signedOut = false;
    return json(200, {
      id: "pf_claude",
      credential_kind: "subscription_oauth",
      source: "claude",
      provider: "claude",
      name: "lin@example.com",
      disabled: false,
      status: "active",
      version: "v2",
    });
  });
  await t.time.pass(100);
  expect(t.warning()).toEqual(shown);

  await t.client.call("models.signIn.complete", {
    workspace: WS,
    attempt: "attempt-1",
    code: "code",
  });
  await t.time.pass(100);
  expect(t.warning()).toBeNull();
});

it("reads again once Settings › Model & API was read again in full", async () => {
  const t = setup();
  const workspace = `/v1/comma/workspaces/${WS}`;
  let signedOut = true;
  let online = true;
  t.api.on("GET", path, () => json(200, { warning: signedOut ? wire() : null }));
  t.api.on("GET", "/v1/comma/model-catalog", { sources: {}, models: [] });
  t.api.on("GET", `${workspace}/subscription-accounts`, () =>
    online ? json(200, { accounts: [], next: "" }) : offline()
  );
  t.api.on("GET", `${workspace}/agent-models`, {
    workspace_id: WS,
    agents: { router: { agent_id: "router", name: "Router", role: "router" } },
    task_model: { selection: { kind: "builtin" } },
  });
  t.client.subscribe(
    { topic: "models", prefer: WS },
    () => undefined,
    () => undefined
  );
  await t.time.pass(100);
  expect(t.warning()).toEqual(shown);

  signedOut = false;
  online = false;
  await t.client.call("models.refresh", {});
  await t.time.pass(100);
  expect(t.warning()).toEqual(shown);

  online = true;
  await t.client.call("models.refresh", {});
  await t.time.pass(100);
  expect(t.warning()).toBeNull();
});
