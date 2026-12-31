// Lanes T and R in Main end to end against a scripted server: what a breakpoint sends, what comes back and is shown in
// the proposal rows, the arbiter's single card, the authorization epoch, and the local CLI consent recorded with the station.
import type {
  LocalCliRuntime,
  ProactiveDraftPreviewState,
  ProactiveLocalRunState,
} from "@comma/native-bridge";
import type { SessionProductLease } from "@comma/session-contract";
import { mkdtemp } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { describe, expect, it, vi } from "vitest";

import { ManualMainClock } from "../../test-clock";
import {
  IDLE_PAUSE_MS,
  SELECTION_PAUSE_MS,
  type AnchorObservation,
} from "../anchor-trigger";
import { ActiveProposalArbiter } from "../arbiter-and-governance";
import { ProactivityWorkspaceSync } from "../workspace-sync";
import {
  classifyLocalWritingIntent,
  gatedProactiveProposalsProvider,
  isIncrementalTypingEdit,
  LOCAL_CLI_CONFIRMATION_MS,
  PROPOSAL_FAILED_MS,
  PROPOSAL_GLANCE_WINDOW_MS,
  PROPOSAL_HOST_GRACE_MS,
  PROPOSAL_CREATED_MS,
  PROPOSAL_MOVE_SETTLE_MS,
  PROPOSAL_PAUSE_MS,
  type ProposalOverlay,
  ProactiveProposalsService,
  SAME_VISIT_FALLBACK_CLAIM_MS,
  T_ARRIVAL_MAX_AWAY_MS,
  type DropReason,
  type LocalCliStationPreference,
} from "../tr-orchestrator";
import type { LocalCliStationState } from "../local-run";
import { createProactiveApi } from "../proactive-api";
import {
  draft,
  FakeProactiveApi,
  ok,
  PENDING,
  proposal,
  refused,
  THROWS,
  triggered,
} from "./proactive-fakes";

const ISSUE = "https://github.com/acme/api/issues/7";
const SPEC = "https://www.notion.so/acme/Spec-0123456789abcdef0123456789abcdef";
const frame = { x: 1_800, y: 40, width: 1_200, height: 800 };
const at = (windowId: number, url: string | null): AnchorObservation => ({
  windowId,
  url,
  frame,
});

/** What the server or Main's proxy answers an Apply with. */
const json = (status: number, body: unknown) =>
  new Response(JSON.stringify(body), {
    status,
    headers: { "content-type": "application/json" },
  });
/** What `proxyCommaApiRequest` answers itself when Main's credential is gone, also after the server answered. */
const leaseGone = () =>
  json(409, {
    error: {
      code: "session_product_lease_unavailable",
      recovery: { authorityInstanceId: "authority-1", generation: 1, revision: 1 },
    },
  });
const made = () =>
  json(200, { task_id: "task-1", conversation_id: "c-1", recovered: false });

/** The signed-in session's lease, as Main's credential authority gives it. */
const LEASE: SessionProductLease = {
  audience: "https://api.comma.test",
  authorityInstanceId: "authority-1",
  generation: 1,
  sessionId: "session-1",
};

function lanes({
  companionContextEnabled,
  requestTimeoutMs,
  glanceMs,
  savePath = null,
  devices = { "ws-1": "dev-1" },
  applyTransport,
  httpTransport,
}: {
  companionContextEnabled?: boolean;
  requestTimeoutMs?: number;
  glanceMs?: number;
  savePath?: string | null;
  /** This computer's device in each workspace. */
  devices?: Record<string, string>;
  /**
   * Apply through the real `createProactiveApi` over this transport (what `proxyCommaApiRequest` answers), instead of
   * the scripted API; the other calls stay scripted.
   */
  applyTransport?: {
    lease?: () => SessionProductLease | undefined;
    send: (request: Request) => Promise<Response>;
  };
  /** Route all ProactiveApi calls through the real `createProactiveApi` over this HTTP transport. */
  httpTransport?: {
    lease?: () => SessionProductLease | undefined;
    send: (request: Request) => Promise<Response>;
  };
} = {}) {
  const clock = new ManualMainClock();
  const fake = new FakeProactiveApi();
  const realApply = applyTransport
    ? createProactiveApi({
        lease: applyTransport.lease ?? (() => LEASE),
        send: (request) => applyTransport.send(request),
      }).applyTask
    : undefined;
  const api: typeof fake.api = httpTransport
    ? createProactiveApi({
        lease: httpTransport.lease ?? (() => LEASE),
        send: (request) => httpTransport.send(request),
      })
    : realApply
      ? new Proxy(fake.api, {
          get: (target, property, receiver) =>
            property === "applyTask"
              ? realApply
              : Reflect.get(target, property, receiver),
        })
      : fake.api;
  const slots: (ProposalOverlay | undefined)[] = [];
  const previews: ProactiveDraftPreviewState[] = [];
  const drops: DropReason[] = [];
  const arbiter = new ActiveProposalArbiter({ hideFileCard: vi.fn() });
  // This computer's station, as `LocalCliConsent` keeps a scope: its switches, its remembered choice (which holds
  // while its switch is on) and the confirmations; every answer is the scope's whole state.
  const switches = new Map<LocalCliRuntime, LocalCliStationPreference>([
    [
      "claude",
      {
        runtime: "claude",
        enabled: true,
        available: true,
        account_source: "workspace",
        updated_at_ms: 1,
      },
    ],
    [
      "dsh",
      {
        runtime: "dsh",
        enabled: false,
        available: false,
        account_source: null,
        updated_at_ms: 0,
      },
    ],
  ]);
  const stationState = (): LocalCliStationState => {
    const held = station.held;
    return {
      preferences: [...switches.values()].map((each) => ({ ...each })),
      choice: held && switches.get(held.runtime)?.enabled ? { ...held } : null,
      revision: station.revision,
    };
  };
  // A grant names the revision it was made against; every grant or revoke moves it.
  const grantable = (named: number | undefined) => {
    if (named !== station.revision)
      throw Object.assign(new Error("stale_write"), {
        code: "stale_write",
        state: stationState(),
      });
  };
  const station = {
    /** The remembered choice as stored (it holds while its runtime's switch is on). */
    held: undefined as { runtime: LocalCliRuntime; target_dir: string } | undefined,
    /** The confirmations the station recorded. */
    confirmations: [] as unknown[],
    /** The scope's revision. */
    revision: 0,
    /** The scope's whole state now, as an answer carries it. */
    snapshot: () => stationState(),
    state: vi.fn(async (_who: unknown, _send?: unknown) => stationState()),
    setPreference: vi.fn(
      async (
        input: { runtime: LocalCliRuntime; enabled: boolean; revision?: number },
        _send?: unknown
      ) => {
        if (input.enabled) grantable(input.revision);
        station.revision++;
        switches.set(input.runtime, {
          runtime: input.runtime,
          enabled: input.enabled,
          available: true,
          account_source: "local_cli",
          updated_at_ms: clock.now(),
        });
        return stationState();
      }
    ),
    setChoice: vi.fn(
      async (
        input: { runtime: LocalCliRuntime; target_dir: string; revision: number },
        _send?: unknown
      ) => {
        grantable(input.revision);
        station.revision++;
        station.held = { runtime: input.runtime, target_dir: input.target_dir };
        return stationState();
      }
    ),
    clearChoice: vi.fn(async (_input: unknown, _send?: unknown) => {
      station.revision++;
      station.held = undefined;
      return stationState();
    }),
    recordConfirmation: vi.fn(
      async (
        input: {
          remembered?: boolean;
          binding: { runtime: LocalCliRuntime; target_dir: string };
        },
        _send?: unknown
      ) => {
        // A run without a dialog: only with the choice the station holds now, in this same step.
        const held = stationState().choice;
        if (
          input.remembered &&
          (held?.runtime !== input.binding.runtime ||
            held.target_dir !== input.binding.target_dir)
        )
          throw Object.assign(new Error("confirmation_required"), {
            code: "confirmation_required",
            state: stationState(),
          });
        station.confirmations.push(input);
        return stationState();
      }
    ),
  };
  const chosen: (string | null)[] = [];
  /** The local run snapshots Main published. */
  const localRuns: ProactiveLocalRunState[] = [];
  /** The account signed in on this Mac. */
  const account = { userId: "user-ada" };
  /** A folder chooser the test answers by hand. */
  const chooser: (() => Promise<string | null>)[] = [];
  const openPreviewWindow = vi.fn();
  const openTask = vi.fn();
  const closePreviewWindow = vi.fn();
  const service = new ProactiveProposalsService({
    ...(companionContextEnabled === undefined ? {} : { companionContextEnabled }),
    clock,
    api,
    overlay: { setProposalOverlay: (overlay) => slots.push(overlay ?? undefined) },
    arbiter,
    deviceId: (workspaceId) => devices[workspaceId],
    userId: () => account.userId,
    fallbackRect: () => ({ x: 0, y: 25, width: 1440, height: 875 }),
    publishPreview: (state) => previews.push(state),
    chooseSavePath: async () => savePath,
    openExternal: async () => undefined,
    openPreviewWindow,
    closePreviewWindow,
    openTask,
    station,
    newActionGeneration: () => `lcg_${"a1".repeat(16)}`,
    chooseDirectory: async () => {
      const next = chooser.shift();
      return next ? next() : (chosen.shift() ?? null);
    },
    localRunNames: () => ({
      userDisplay: "Ada",
      workspaceName: "Ada's workspace",
      deviceName: "Ada's Mac",
    }),
    publishLocalRun: (state) => localRuns.push(state),
    onDrop: (reason) => drops.push(reason),
    ...(requestTimeoutMs ? { requestTimeoutMs } : {}),
    ...(glanceMs ? { glanceMs } : {}),
  });
  service.setAuthorization({ sessionId: "session-1", workspaceId: "ws-1" });
  // The server's Proactivity flag is on for the account.
  service.setFeatureEnabled(true);
  service.sensorRunning(true);
  service.setEligibility({ soleMemberPersonal: true, automaticMessages: true });
  const settle = () => clock.advanceTo(clock.now());
  /** The person looks at `url` in window 1, then goes to window 2. */
  const leave = async (url: string) => {
    service.focus(at(1, url));
    service.focus(at(2, null));
    await settle();
  };
  /** The person stays on `url` in window 1 until it is an idle pause there (claim, then trigger). */
  const pause = async (url: string) => {
    service.focus(at(1, url));
    await clock.advanceTo(clock.now() + IDLE_PAUSE_MS);
  };
  const slot = () => slots.at(-1);
  return {
    clock,
    fake,
    slots,
    slot,
    previews,
    drops,
    arbiter,
    station,
    service,
    settle,
    leave,
    pause,
    openPreviewWindow,
    closePreviewWindow,
    openTask,
    chosen,
    chooser,
    localRuns,
    account,
    /** The local run snapshot as the renderer has it now. */
    localRun: () => localRuns.at(-1) ?? { scope: null },
    devices,
  };
}

describe("what a breakpoint sends", () => {
  it("does not consult the file source or add fields when disabled", async () => {
    const t = lanes({ companionContextEnabled: false });
    const source = vi.fn(async () => [{ name: "one.txt", excerpt: "text" }]);
    t.service.setDocSource(source);
    await t.leave(ISSUE);
    await t.leave(ISSUE + "8");
    expect(source).not.toHaveBeenCalled();
    expect(
      Object.keys(t.fake.called("anchorTrigger")[1]!.args[0] as object)
    ).toHaveLength(7);
  });

  it("includes recent strong anchors by default and only reads from an authorized source", async () => {
    const t = lanes();
    await t.leave("https://github.com/acme/api/actions/runs/9");
    await t.leave(ISSUE + "?private=omitted");
    expect(t.fake.called("anchorTrigger").at(-1)!.args[0]).toMatchObject({
      companion_anchors: [
        { anchor_type: "github_run", anchor_key: "github_run:acme/api/9" },
      ],
    });
    expect(t.fake.called("anchorTrigger").at(-1)!.args[0]).not.toHaveProperty(
      "local_docs"
    );
    await t.leave("https://mail.google.com/mail/u/1/#inbox/Abc123_z");
    await t.leave("https://outlook.live.com/mail/0/id/a%2BCD12%3D%3D");
    await t.leave(SPEC);
    await t.leave("https://other.example/weak");
    t.service.setDocSource(async () => [{ name: "one.txt", excerpt: "text" }]);
    await t.pause("https://linear.app/acme/issue/TASK-8");
    const body = t.fake.called("anchorTrigger").at(-1)!.args[0];
    expect(body).toMatchObject({
      anchor_type: "linear",
      companion_anchors: [
        { anchor_type: "outlook", anchor_key: "outlook:a+CD12==" },
        { anchor_type: "gmail", anchor_key: "gmail:Abc123_z" },
        { anchor_type: "github", anchor_key: "github:acme/api/issues/7" },
      ],
      local_docs: [{ name: "one.txt", excerpt: "text" }],
    });
    expect(JSON.stringify(body)).not.toContain("private");
    expect(t.fake.called("claim")[0]!.args[0]).not.toHaveProperty("local_docs");
    expect(t.fake.called("claim")[0]!.args[0]).not.toHaveProperty("companion_anchors");
  });

  it.each(["switch", "signout", "workspace", "veto"])(
    "drops pending reads and clears history on %s",
    async (change) => {
      const t = lanes({
        companionContextEnabled: true,
        devices: { "ws-1": "d", "ws-2": "e" },
      });
      const pending = Promise.withResolvers<{ name: string; excerpt: string }[]>();
      const source = vi.fn((_signal: AbortSignal) => pending.promise);
      t.service.setDocSource(source);
      await t.leave(ISSUE);
      expect(source).toHaveBeenCalledTimes(1);
      if (change === "veto") t.service.privacyVeto();
      else
        t.service.setAuthorization({
          sessionId:
            change === "signout"
              ? undefined
              : change === "switch"
                ? "session-2"
                : "session-1",
          workspaceId: change === "workspace" ? "ws-2" : "ws-1",
        });
      expect(source.mock.calls[0]![0].aborted).toBe(true);
      pending.resolve([{ name: "one.md", excerpt: "old" }]);
      await t.settle();
      expect(t.fake.called("anchorTrigger")).toHaveLength(0);
      t.service.setDocSource(undefined);
      if (change === "signout")
        t.service.setAuthorization({ sessionId: "session-1", workspaceId: "ws-1" });
      t.service.setEligibility({ soleMemberPersonal: true, automaticMessages: true });
      await t.leave(ISSUE + "8");
      expect(t.fake.called("anchorTrigger")[0]!.args[0]).not.toHaveProperty(
        "companion_anchors"
      );
    }
  );

  it("sends a plain trigger if the file source times out", async () => {
    const t = lanes({ companionContextEnabled: true });
    const source = vi.fn((_signal: AbortSignal) => new Promise<never>(() => {}));
    t.service.setDocSource(source);
    await t.leave(ISSUE);
    await t.clock.advanceTo(t.clock.now() + 200);
    expect(source.mock.calls[0]![0].aborted).toBe(true);
    expect(t.fake.called("anchorTrigger")[0]!.args[0]).not.toHaveProperty("local_docs");
  });

  it("claims and triggers the same Lark thread without sending its URL", async () => {
    const t = lanes();
    t.fake.queue("claim", triggered({ ok: false, skippedReason: "no_draft" }));
    t.fake.queue("anchorTrigger", triggered());
    await t.pause("https://team.larksuite.com/messenger/thread/omt_topic");
    for (const method of ["claim", "anchorTrigger"] as const)
      expect(t.fake.called(method)[0]?.args[0]).toMatchObject({
        anchor_type: "lark",
        anchor_key: "lark:omt_topic",
      });
  });

  it("sends nothing outside a personal workspace whose owner has automatic messages on", async () => {
    const t = lanes();
    t.service.setEligibility({ soleMemberPersonal: false, automaticMessages: true });
    await t.leave(ISSUE);
    t.service.setEligibility({ soleMemberPersonal: true, automaticMessages: false });
    await t.leave(ISSUE);
    t.service.sensorRunning(false);
    t.service.setEligibility({ soleMemberPersonal: true, automaticMessages: true });
    await t.leave(ISSUE);
    expect(t.fake.calls).toEqual([]);
  });

  it("a pause at an anchor claims a ready draft first, then triggers it with the seven fields and no screen text", async () => {
    const t = lanes();
    t.fake.queue("claim", triggered({ ok: false, skippedReason: "no_draft" }));
    t.fake.queue("anchorTrigger", triggered());
    await t.pause(ISSUE);
    expect(t.fake.calls.map((call) => call.method)).toEqual(["claim", "anchorTrigger"]);
    const body = t.fake.called("anchorTrigger")[0]!.args[0] as Record<string, unknown>;
    expect(Object.keys(body).toSorted()).toEqual([
      "anchor_key",
      "anchor_type",
      "auth_epoch",
      "breakpoint_kind",
      "client_ts",
      "device_id",
      "workspace_id",
    ]);
    expect(body).toMatchObject({
      workspace_id: "ws-1",
      anchor_type: "github",
      anchor_key: "github:acme/api/issues/7",
      breakpoint_kind: "idle_pause",
      device_id: "dev-1",
      auth_epoch: t.service.authEpoch,
    });
    expect(JSON.stringify(t.fake.calls.map((call) => call.args))).not.toContain(
      "https://"
    );
  });

  it("leaving an anchor triggers it but claims nothing: an R draft is never shown after it was left", async () => {
    const t = lanes();
    t.fake.queue("anchorTrigger", triggered());
    await t.leave(ISSUE);
    expect(t.fake.calls.map((call) => call.method)).toEqual(["anchorTrigger"]);
    expect(
      (t.fake.calls[0]!.args[0] as { breakpoint_kind: string }).breakpoint_kind
    ).toBe("window_switch");
  });

  it("a shared Notion or Drive document never claims a draft", async () => {
    const t = lanes();
    t.fake.queue(
      "anchorTrigger",
      triggered({ ok: false, skippedReason: "document_edge_only" })
    );
    await t.pause(SPEC);
    expect(t.fake.calls.map((call) => call.method)).toEqual(["anchorTrigger"]);
  });

  it("triggers one anchor once in five minutes", async () => {
    const t = lanes();
    t.fake.queue("anchorTrigger", triggered());
    await t.leave(ISSUE);
    await t.clock.advanceTo(t.clock.now() + 61_000);
    await t.leave(ISSUE);
    expect(t.fake.called("anchorTrigger")).toHaveLength(1);
    expect(t.drops).toContain("cooldown");
  });

  it("the server's not_eligible silences the lanes until the epoch moves", async () => {
    const t = lanes();
    t.fake.queue(
      "anchorTrigger",
      triggered({ ok: false, skippedReason: "not_eligible" })
    );
    await t.leave(ISSUE);
    await t.leave("https://github.com/acme/api/issues/8");
    expect(t.fake.calls).toHaveLength(1);
    t.service.setAuthorization({ sessionId: "session-1", workspaceId: "ws-1b" });
    t.service.setAuthorization({ sessionId: "session-1", workspaceId: "ws-1" });
    // Eligibility is read anew for the workspace (as its sync does), then the lanes send again.
    t.service.setEligibility({ soleMemberPersonal: true, automaticMessages: true });
    await t.leave("https://github.com/acme/api/issues/9");
    expect(t.fake.calls).toHaveLength(2);
  });
});

describe("the authorization epoch", () => {
  it("a new workspace aborts what is in flight, refuses its late answer and clears the preview and the rows", async () => {
    const t = lanes();
    // A preview is open and a T proposal is up.
    t.fake.queue("preview", ok(draft(t.clock.now())));
    await t.service.previewDraft({ workspaceId: "ws-1", draftId: "draft-1" });
    t.fake.queue("anchorTrigger", triggered({ proposal: proposal({ key: "mail-0" }) }));
    await t.leave(ISSUE);
    expect(t.service.shownProposals).toHaveLength(1);
    // A pause's claim is on its way when the person switches workspace.
    t.fake.queue("claim", PENDING);
    await t.pause("https://github.com/acme/api/issues/8");
    const inFlight = t.fake.called("claim").at(-1)!;
    const epoch = t.service.authEpoch;
    t.service.setAuthorization({ sessionId: "session-1", workspaceId: "ws-2" });
    expect(t.service.authEpoch).toBe(epoch + 1);
    expect(inFlight.signal.aborted).toBe(true);
    inFlight.answer(
      triggered({
        proposal: proposal({ lane: "R", key: "mail-late", draftId: "d", draftRev: 1 }),
      })
    );
    await t.settle();
    expect(t.service.shownProposals).toEqual([]);
    expect(t.slot()).toBeUndefined();
    expect(t.service.preview.shown).toBeUndefined();
    expect(t.previews.at(-1)).toEqual({ status: "none" });
    expect(t.closePreviewWindow).toHaveBeenCalled();
    expect(t.drops).toContain("stale_epoch");
  });

  it("turning the sensor or automatic messages off moves the epoch", () => {
    const t = lanes();
    const epoch = t.service.authEpoch;
    t.service.sensorRunning(false);
    expect(t.service.authEpoch).toBe(epoch + 1);
    t.service.sensorRunning(true);
    t.service.setEligibility({ soleMemberPersonal: true, automaticMessages: false });
    expect(t.service.authEpoch).toBe(epoch + 2);
  });
});

describe("proposal rows", () => {
  it(`a T proposal that arrives after the person left its anchor ${T_ARRIVAL_MAX_AWAY_MS / 60_000} minutes ago is not shown`, async () => {
    const t = lanes({ requestTimeoutMs: 10 * 60 * 1000 });
    t.fake.queue("anchorTrigger", PENDING);
    await t.leave(ISSUE);
    await t.clock.advanceTo(t.clock.now() + T_ARRIVAL_MAX_AWAY_MS + 1);
    t.fake.called("anchorTrigger")[0]!.answer(triggered({ proposal: proposal() }));
    await t.settle();
    expect(t.service.shownProposals).toEqual([]);
    expect(t.drops).toContain("t_arrival_stale");

    // Within three minutes it is shown.
    t.fake.queue("anchorTrigger", PENDING);
    await t.leave("https://github.com/acme/api/issues/8");
    await t.clock.advanceTo(t.clock.now() + T_ARRIVAL_MAX_AWAY_MS - 1);
    t.fake
      .called("anchorTrigger")[1]!
      .answer(triggered({ proposal: proposal({ key: "mail-2" }) }));
    await t.settle();
    expect(
      t.service.shownProposals.map((item) => [item.lane, item.primaryActionLabel])
    ).toEqual([["T", "Create task"]]);
  });

  it("a claimed R draft shows beside the focused window, and its row leaves when it is dismissed", async () => {
    const t = lanes();
    t.fake.queue(
      "claim",
      triggered({ proposal: proposal({ lane: "R", draftId: "draft-1", draftRev: 2 }) })
    );
    await t.pause(ISSUE);
    expect(t.slot()).toMatchObject({
      anchorRect: frame,
      targetWindowNumber: 1,
      items: [
        {
          id: "mail-1#2",
          mailKey: "mail-1",
          lane: "R",
          draftId: "draft-1",
          draftRev: 2,
          primaryActionLabel: "Preview",
          sourceKind: "github",
        },
      ],
    });
    t.fake.queue("dismiss", ok(null));
    await t.service.onProposalAction({
      type: "proposalAction",
      action: "dismiss",
      itemId: "mail-1#2",
      mailKey: "mail-1",
    });
    expect(t.slot()).toBeUndefined();
    expect(t.fake.called("dismiss")[0]!.args[0]).toEqual({
      workspaceId: "ws-1",
      mailKey: "mail-1",
      intentEpoch: "ie-1",
      draftId: "draft-1",
    });
  });

  it("shows one (mailKey, draftRev) once, at most three rows, R before T", async () => {
    // Pauses take longer than a glance: the items stay for this test.
    const t = lanes({ glanceMs: 60 * 60 * 1000 });
    const urls = [7, 8, 9, 10, 11].map(
      (n) => `https://github.com/acme/api/issues/${n}`
    );
    // The R draft comes last: it is shown only while its anchor is in front.
    const answers = [
      proposal({ key: "t-1" }),
      proposal({ key: "t-1" }),
      proposal({ key: "t-2" }),
      proposal({ key: "t-3" }),
      proposal({ key: "r-1", lane: "R", draftId: "d1", draftRev: 2 }),
    ];
    for (const [index, url] of urls.entries()) {
      t.fake.queue("anchorTrigger", triggered({ proposal: answers[index]! }));
      await t.pause(url);
    }
    expect(t.drops).toContain("duplicate");
    expect(t.service.shownProposals.map((item) => item.id)).toEqual([
      "r-1#2",
      "t-3#0",
      "t-2#0",
    ]);
  });

  it("an F card takes the rows down at once (REQ-GOV-01's 250 ms), and an explicit surface keeps them away", async () => {
    const t = lanes();
    t.fake.queue("anchorTrigger", triggered({ proposal: proposal() }));
    await t.leave(ISSUE);
    expect(t.slot()?.items).toHaveLength(1);
    // Synchronously, in the same call that shows the F card.
    expect(t.arbiter.requestFileCard()).toBe("show");
    expect(t.slot()).toBeUndefined();
    t.arbiter.fileCardHidden();

    t.arbiter.setExplicit("airdrop", true);
    t.fake.queue("anchorTrigger", triggered({ proposal: proposal({ key: "mail-2" }) }));
    await t.leave("https://github.com/acme/api/issues/8");
    expect(t.service.shownProposals).toEqual([]);
    expect(t.drops).toContain("suppressed");
  });

  it("an explicit surface that comes while a proposal is up takes it down", async () => {
    const t = lanes();
    t.fake.queue("anchorTrigger", triggered({ proposal: proposal() }));
    await t.leave(ISSUE);
    t.arbiter.setExplicit("computer_use", true);
    expect(t.slot()).toBeUndefined();
  });

  it("routes the rows' actions: Apply makes the Task in the cloud sandbox, Preview opens the memory-only preview", async () => {
    const t = lanes({ glanceMs: 60 * 60 * 1000 });
    t.fake.queue(
      "anchorTrigger",
      triggered({ proposal: proposal({ key: "t-1" }) }),
      triggered({
        proposal: proposal({ key: "r-1", lane: "R", draftId: "draft-1", draftRev: 1 }),
      })
    );
    await t.leave(ISSUE);
    await t.pause("https://github.com/acme/api/issues/8");
    t.fake.queue(
      "applyTask",
      ok({ taskId: "task-1", conversationId: "c-1", recovered: false })
    );
    await t.service.onProposalAction({
      type: "proposalAction",
      action: "apply",
      itemId: "t-1#0",
      mailKey: "t-1",
    });
    expect(t.fake.called("applyTask")[0]!.args[0]).toMatchObject({
      mailKey: "t-1",
      lane: "T",
      target: { kind: "sandbox" },
    });
    t.fake.queue("preview", ok(draft(t.clock.now())));
    await t.service.onProposalAction({
      type: "proposalAction",
      action: "pop_out",
      itemId: "r-1#1",
    });
    expect(t.openPreviewWindow).toHaveBeenCalledOnce();
    expect(t.service.preview.state().status).toBe("open");
    // The T row says its Task was made; the R row left for its preview.
    expect(t.service.shownProposals.map((item) => [item.mailKey, item.state])).toEqual([
      ["t-1", "created"],
    ]);
  });
});

describe("Apply", () => {
  it("one Apply of one (mailKey, draftRev) at a time", async () => {
    const t = lanes();
    t.fake.queue("applyTask", PENDING);
    const input = {
      workspaceId: "ws-1",
      mailKey: "r-1",
      lane: "R" as const,
      draftId: "draft-1",
      draftRev: 3,
      intentEpoch: "ie-1",
      target: { kind: "sandbox" as const },
    };
    const first = t.service.applyProposal(input);
    expect(await t.service.applyProposal(input)).toEqual({
      ok: false,
      errorCode: "in_flight",
    });
    t.fake
      .called("applyTask")[0]!
      .answer(ok({ taskId: "task-1", conversationId: "c-1", recovered: true }));
    expect(await first).toEqual({
      ok: true,
      taskId: "task-1",
      conversationId: "c-1",
      recovered: true,
    });
  });
});

describe("closing the loop", () => {
  it("an Apply that throws does not leave its (mailKey, draftRev) stuck in flight", async () => {
    const t = lanes();
    const input = {
      workspaceId: "ws-1",
      mailKey: "t-1",
      lane: "T" as const,
      intentEpoch: "ie-1",
      target: { kind: "sandbox" as const },
    };
    t.fake.queue("applyTask", THROWS);
    await expect(t.service.applyProposal(input)).rejects.toThrow("transport broke");
    t.fake.queue(
      "applyTask",
      ok({ taskId: "task-1", conversationId: "c-1", recovered: false })
    );
    expect(await t.service.applyProposal(input)).toMatchObject({
      ok: true,
      taskId: "task-1",
    });
  });

  it("undoing a discard from the rows brings the draft's preview back", async () => {
    const t = lanes();
    t.fake.queue("undoDiscard", ok(null));
    t.fake.queue("preview", ok(draft(t.clock.now())));
    await t.service.onProposalAction({
      type: "proposalAction",
      action: "undo_discard",
      itemId: "undo",
      draftId: "draft-1",
      rowGeneration: 4,
    });
    expect(t.fake.called("undoDiscard")[0]!.args).toEqual(["ws-1", "draft-1", 4]);
    expect(t.openPreviewWindow).toHaveBeenCalledOnce();
    expect(t.service.preview.shown?.draftId).toBe("draft-1");
  });

  it("an undo the server refuses opens nothing", async () => {
    const t = lanes();
    t.fake.queue("undoDiscard", refused(409, "burn_window_elapsed"));
    await t.service.onProposalAction({
      type: "proposalAction",
      action: "undo_discard",
      itemId: "undo",
      draftId: "draft-1",
      rowGeneration: 4,
    });
    expect(t.openPreviewWindow).not.toHaveBeenCalled();
    expect(t.fake.called("preview")).toEqual([]);
  });

  it("a draft saved and burned leaves its window and the rows", async () => {
    const dir = await mkdtemp(join(tmpdir(), "prd-"));
    const t = lanes({ savePath: join(dir, "prd.md") });
    t.fake.queue(
      "claim",
      triggered({ proposal: proposal({ lane: "R", draftId: "draft-1", draftRev: 1 }) })
    );
    await t.pause(ISSUE);
    t.fake.queue("preview", ok(draft(t.clock.now())));
    await t.service.previewDraft({ workspaceId: "ws-1", draftId: "draft-1" });
    t.fake.queue("preview", ok(draft(t.clock.now())));
    t.fake.queue("applySaveLocalAck", ok(null));
    t.closePreviewWindow.mockClear();
    expect(
      await t.service.saveDraftLocal({
        workspaceId: "ws-1",
        draftId: "draft-1",
        draftRev: 1,
        suggestedFileName: "prd.md",
        burnAfterSave: true,
      })
    ).toEqual({ ok: true, savedPath: join(dir, "prd.md") });
    expect(t.closePreviewWindow).toHaveBeenCalledOnce();
    expect(t.service.shownProposals).toEqual([]);
  });
});

describe("Astra R1 regressions", () => {
  it("a privacy veto takes a shown proposal down, and a claim on its way never shows", async () => {
    const t = lanes();
    t.fake.queue("anchorTrigger", triggered({ proposal: proposal() }));
    await t.leave(ISSUE);
    expect(t.service.shownProposals).toHaveLength(1);
    t.service.privacyVeto();
    expect(t.slot()).toBeUndefined();

    // A pause's claim on its way when the screen locks.
    t.service.focus(at(3, null));
    t.fake.queue("claim", PENDING);
    await t.pause("https://github.com/acme/api/issues/8");
    const inFlight = t.fake.called("claim").at(-1)!;
    t.service.privacyVeto();
    expect(inFlight.signal.aborted).toBe(true);
    inFlight.answer(
      triggered({
        proposal: proposal({ lane: "R", key: "r-late", draftId: "d", draftRev: 1 }),
      })
    );
    await t.settle();
    expect(t.service.shownProposals).toEqual([]);
    expect(t.drops).toContain("privacy");
  });

  it("going into a protected window is no breakpoint of the anchor left for it, and nothing triggers while it lasts", async () => {
    const t = lanes();
    t.service.focus(at(1, ISSUE));
    t.service.privacyVeto();
    await t.settle();
    // Back from it to another window: the issue was left for the protected window, not at a breakpoint.
    t.service.focus(at(2, null));
    await t.settle();
    expect(t.fake.calls).toEqual([]);
    // While the veto lasts an idle anchor is no breakpoint either.
    t.service.focus(at(1, ISSUE));
    t.service.privacyVeto();
    await t.clock.advanceTo(t.clock.now() + 10 * 60 * 1000);
    expect(t.fake.calls).toEqual([]);
  });

  it("a source that is not connected silences only its own anchor", async () => {
    const t = lanes();
    t.fake.queue(
      "anchorTrigger",
      triggered({ ok: false, skippedReason: "source_unconnected" })
    );
    await t.leave(ISSUE);
    t.fake.queue(
      "anchorTrigger",
      triggered({ proposal: proposal({ key: "slack-1" }) })
    );
    await t.leave("https://acme.slack.com/archives/C0123ABCD/p1700000000123456");
    expect(
      t.fake
        .called("anchorTrigger")
        .map((call) => (call.args[0] as { anchor_type: string }).anchor_type)
    ).toEqual(["github", "slack"]);
    expect(t.service.shownProposals.map((item) => item.mailKey)).toEqual(["slack-1"]);
  });
});

describe("Fable R1: a glance, and what an Apply from a row does", () => {
  it("a row's 30 seconds are the card host's to count: it leaves when the host says so, with nothing sent to the server", async () => {
    const t = lanes();
    t.fake.queue(
      "claim",
      triggered({ proposal: proposal({ lane: "R", draftId: "draft-1", draftRev: 1 }) })
    );
    await t.pause(ISSUE);
    expect(t.slot()?.items[0]).toMatchObject({
      id: "mail-1#1",
      autoDismissMs: PROPOSAL_GLANCE_WINDOW_MS,
    });
    // The pointer held it past its time: Main does not take it from under the pointer.
    await t.clock.advanceTo(t.clock.now() + PROPOSAL_GLANCE_WINDOW_MS + 5_000);
    expect(t.service.shownProposals).toHaveLength(1);
    t.service.proposalClosed({ itemId: "mail-1#1", mailKey: "mail-1" });
    expect(t.service.shownProposals).toEqual([]);
    expect(t.slot()).toBeUndefined();
    expect(t.fake.calls.map((call) => call.method)).toEqual(["claim"]);
  });

  it("a card host that stopped answering: Main takes the row down itself, 10 seconds after its time", async () => {
    const t = lanes();
    t.fake.queue("anchorTrigger", triggered({ proposal: proposal() }));
    await t.leave(ISSUE);
    await t.clock.advanceTo(
      t.clock.now() + PROPOSAL_GLANCE_WINDOW_MS + PROPOSAL_HOST_GRACE_MS - 1
    );
    expect(t.service.shownProposals).toHaveLength(1);
    await t.clock.advanceTo(t.clock.now() + 1);
    expect(t.service.shownProposals).toEqual([]);
  });

  it("an Apply holds the item as applying, and a failed one says why for 6 seconds", async () => {
    // A slow server: the Task takes longer than the glance window.
    const t = lanes({ requestTimeoutMs: 10 * 60 * 1000 });
    t.fake.queue("anchorTrigger", triggered({ proposal: proposal({ key: "t-1" }) }));
    await t.leave(ISSUE);
    t.fake.queue("applyTask", PENDING);
    const applying = t.service.onProposalAction({
      type: "proposalAction",
      action: "apply",
      itemId: "t-1#0",
      mailKey: "t-1",
    });
    await t.settle();
    expect(t.slot()?.items[0]).toMatchObject({ mailKey: "t-1", state: "applying" });
    // An item whose Task is being made has no time: it stays.
    expect(t.slot()?.items[0]?.autoDismissMs).toBeUndefined();
    await t.clock.advanceTo(
      t.clock.now() + (PROPOSAL_GLANCE_WINDOW_MS + PROPOSAL_HOST_GRACE_MS) * 2
    );
    expect(t.service.shownProposals).toHaveLength(1);
    t.fake.called("applyTask")[0]!.answer(refused(409, "source_revoked"));
    await applying;
    expect(t.slot()?.items[0]).toMatchObject({
      state: "failed",
      statusText: "Access revoked. Reconnect in Plugins.",
      autoDismissMs: PROPOSAL_FAILED_MS,
    });
    t.service.proposalClosed({ itemId: "t-1#0" });
    expect(t.slot()).toBeUndefined();
  });

  it("a Task made from a row: the row says so with Open for 4 seconds, and Open brings Comma forward on it", async () => {
    const t = lanes();
    t.fake.queue("anchorTrigger", triggered({ proposal: proposal({ key: "t-1" }) }));
    await t.leave(ISSUE);
    t.fake.queue(
      "applyTask",
      ok({ taskId: "task-1", conversationId: "c-1", groupId: "g-1", recovered: false })
    );
    await t.service.onProposalAction({
      type: "proposalAction",
      action: "apply",
      itemId: "t-1#0",
      mailKey: "t-1",
    });
    expect(t.slot()?.items[0]).toMatchObject({
      state: "created",
      subtitle: "Task created",
      primaryActionLabel: "Open task",
      autoDismissMs: PROPOSAL_CREATED_MS,
    });
    expect(t.openTask).not.toHaveBeenCalled();
    await t.service.onProposalAction({
      type: "proposalAction",
      action: "open_task",
      itemId: "t-1#0",
      mailKey: "t-1",
    });
    expect(t.openTask).toHaveBeenCalledExactlyOnceWith({
      workspaceId: "ws-1",
      groupId: "g-1",
      conversationId: "c-1",
    });
    expect(t.slot()).toBeUndefined();
    // Its × takes a made row only: nothing more is sent, nothing opens.
    t.fake.queue("anchorTrigger", triggered({ proposal: proposal({ key: "t-2" }) }));
    await t.leave("https://github.com/acme/api/issues/8");
    t.fake.queue(
      "applyTask",
      ok({ taskId: "task-2", conversationId: "c-2", recovered: false })
    );
    await t.service.onProposalAction({
      type: "proposalAction",
      action: "apply",
      itemId: "t-2#0",
    });
    await t.service.onProposalAction({
      type: "proposalAction",
      action: "dismiss",
      itemId: "t-2#0",
    });
    expect(t.fake.called("dismiss")).toEqual([]);
    expect(t.openTask).toHaveBeenCalledOnce();
    expect(t.slot()).toBeUndefined();
  });

  it("a Task made from the preview window opens in Comma, and its row leaves", async () => {
    const t = lanes();
    t.fake.queue("anchorTrigger", triggered({ proposal: proposal({ key: "t-1" }) }));
    await t.leave(ISSUE);
    t.fake.queue(
      "applyTask",
      ok({ taskId: "task-1", conversationId: "c-1", recovered: false })
    );
    expect(
      await t.service.applyProposal({
        workspaceId: "ws-1",
        mailKey: "t-1",
        lane: "T",
        intentEpoch: "ie-1",
        target: { kind: "sandbox" },
      })
    ).toMatchObject({ ok: true, conversationId: "c-1" });
    expect(t.openTask).toHaveBeenCalledExactlyOnceWith({
      workspaceId: "ws-1",
      conversationId: "c-1",
    });
    expect(t.slot()).toBeUndefined();
  });

  it("409 already_accepted with full task coordinates opens the existing Task from window and enters created/Open from row", async () => {
    const existingBody = {
      error: "already_accepted",
      task_id: "task-existing-1",
      group_id: "g-existing-1",
      conversation_id: "c-existing-1",
    };

    // From preview window: opens existing Task, closes preview window, removes row, returns ok + recovered: true.
    const tWin = lanes({
      applyTransport: { send: async () => json(409, existingBody) },
    });
    tWin.fake.queue(
      "anchorTrigger",
      triggered({
        proposal: proposal({
          key: "r-409",
          lane: "R",
          draftId: "draft-1",
          draftRev: 1,
        }),
      })
    );
    await tWin.leave(ISSUE);
    tWin.fake.queue("preview", ok(draft(tWin.clock.now())));
    await tWin.service.previewDraft({ workspaceId: "ws-1", draftId: "draft-1" });
    tWin.closePreviewWindow.mockClear();

    expect(
      await tWin.service.applyProposal({
        workspaceId: "ws-1",
        mailKey: "r-409",
        lane: "R",
        draftId: "draft-1",
        draftRev: 1,
        intentEpoch: "ie-1",
        target: { kind: "sandbox" },
      })
    ).toEqual({
      ok: true,
      taskId: "task-existing-1",
      conversationId: "c-existing-1",
      recovered: true,
    });
    expect(tWin.openTask).toHaveBeenCalledExactlyOnceWith({
      workspaceId: "ws-1",
      groupId: "g-existing-1",
      conversationId: "c-existing-1",
    });
    expect(tWin.closePreviewWindow).toHaveBeenCalledOnce();
    expect(tWin.slot()).toBeUndefined();

    // From proposal row: transitions to created with Open action wired to existing Task coordinates.
    const tRow = lanes({
      applyTransport: { send: async () => json(409, existingBody) },
    });
    tRow.fake.queue(
      "anchorTrigger",
      triggered({ proposal: proposal({ key: "t-409" }) })
    );
    await tRow.leave(ISSUE);
    await tRow.service.onProposalAction({
      type: "proposalAction",
      action: "apply",
      itemId: "t-409#0",
      mailKey: "t-409",
    });
    expect(tRow.slot()?.items[0]).toMatchObject({
      state: "created",
      subtitle: "Task created",
      primaryActionLabel: "Open task",
      autoDismissMs: PROPOSAL_CREATED_MS,
    });
    expect(tRow.openTask).not.toHaveBeenCalled();

    await tRow.service.onProposalAction({
      type: "proposalAction",
      action: "open_task",
      itemId: "t-409#0",
      mailKey: "t-409",
    });
    expect(tRow.openTask).toHaveBeenCalledExactlyOnceWith({
      workspaceId: "ws-1",
      groupId: "g-existing-1",
      conversationId: "c-existing-1",
    });
    expect(tRow.slot()).toBeUndefined();
  });

  it("409 already_accepted without coordinates or with incomplete fields preserves error and never opens a Task", async () => {
    for (const body of [
      { error: "already_accepted" },
      { error: "already_accepted", task_id: "task-1", conversation_id: "c-1" },
      {
        error: "already_accepted",
        task_id: "task-1",
        group_id: "",
        conversation_id: "c-1",
      },
    ]) {
      const t = lanes({
        applyTransport: { send: async () => json(409, body) },
      });
      t.fake.queue(
        "claim",
        triggered({
          proposal: proposal({
            key: "t-409-err",
            lane: "R",
            draftId: "draft-1",
            draftRev: 1,
          }),
        })
      );
      await t.pause(ISSUE);
      t.fake.queue("preview", ok(draft(t.clock.now())));
      await t.service.previewDraft({ workspaceId: "ws-1", draftId: "draft-1" });
      t.closePreviewWindow.mockClear();

      expect(
        await t.service.applyProposal({
          workspaceId: "ws-1",
          mailKey: "t-409-err",
          lane: "R",
          draftId: "draft-1",
          draftRev: 1,
          intentEpoch: "ie-1",
          target: { kind: "sandbox" },
        })
      ).toEqual({ ok: false, errorCode: "already_accepted" });
      expect(t.openTask).not.toHaveBeenCalled();
      expect(t.closePreviewWindow).not.toHaveBeenCalled();
      expect(t.slot()?.items[0]).toMatchObject({ state: "failed" });
    }
  });

  it("late 409 already_accepted for D/r1 after preview switches to D/r2 leaves D/r2 open and never calls openTask", async () => {
    let releaseApply!: (response: Response) => void;
    const t = lanes({
      applyTransport: {
        send: () =>
          new Promise<Response>((resolve) => {
            releaseApply = resolve;
          }),
      },
    });
    t.fake.queue(
      "preview",
      ok(draft(t.clock.now(), { draftId: "draft-1", draftRev: 1 }))
    );
    await t.service.previewDraft({
      workspaceId: "ws-1",
      draftId: "draft-1",
      draftRev: 1,
    });

    const applying = t.service.applyProposal({
      workspaceId: "ws-1",
      mailKey: "mail-1",
      lane: "R",
      draftId: "draft-1",
      draftRev: 1,
      intentEpoch: "ie-1",
      target: { kind: "sandbox" },
    });

    t.fake.queue(
      "preview",
      ok(draft(t.clock.now(), { draftId: "draft-1", draftRev: 2 }))
    );
    await t.service.previewDraft({
      workspaceId: "ws-1",
      draftId: "draft-1",
      draftRev: 2,
    });
    t.closePreviewWindow.mockClear();

    releaseApply(
      json(409, {
        error: "already_accepted",
        task_id: "task-r1",
        group_id: "g-r1",
        conversation_id: "c-r1",
      })
    );
    expect(await applying).toEqual({
      ok: true,
      taskId: "task-r1",
      conversationId: "c-r1",
      recovered: true,
    });
    expect(t.closePreviewWindow).not.toHaveBeenCalled();
    expect(t.openTask).not.toHaveBeenCalled();
    expect(t.service.preview.state()).toMatchObject({
      status: "open",
      draftId: "draft-1",
      draftRev: 2,
    });
  });

  it("late 409 already_accepted for a T row replaced by R/r2 on the same mailKey leaves R/r2 untouched and never calls openTask", async () => {
    let releaseApply!: (response: Response) => void;
    const t = lanes({
      applyTransport: {
        send: () =>
          new Promise<Response>((resolve) => {
            releaseApply = resolve;
          }),
      },
    });
    t.fake.queue(
      "anchorTrigger",
      triggered({ proposal: proposal({ key: "shared-mail", lane: "T" }) })
    );
    await t.leave(ISSUE);

    const applying = t.service.onProposalAction({
      type: "proposalAction",
      action: "apply",
      itemId: "shared-mail#0",
      mailKey: "shared-mail",
    });

    // Replace the same mailKey row with a newer R/r2 proposal while the old T apply is in flight.
    t.fake.queue(
      "claim",
      triggered({
        proposal: proposal({
          key: "shared-mail",
          lane: "R",
          draftId: "draft-2",
          draftRev: 2,
          intentEpoch: "ie-2",
        }),
      })
    );
    await t.pause(ISSUE);
    expect(t.slot()?.items[0]).toMatchObject({
      mailKey: "shared-mail",
      lane: "R",
      draftId: "draft-2",
      draftRev: 2,
    });

    releaseApply(
      json(409, {
        error: "already_accepted",
        task_id: "task-old-t",
        group_id: "g-old-t",
        conversation_id: "c-old-t",
      })
    );
    await applying;

    expect(t.openTask).not.toHaveBeenCalled();
    expect(t.slot()?.items[0]).toMatchObject({
      mailKey: "shared-mail",
      lane: "R",
      draftId: "draft-2",
      draftRev: 2,
    });
    expect(t.slot()?.items[0]?.state).toBeUndefined();
    expect(t.slot()?.items[0]?.primaryActionLabel).not.toBe("Open task");
  });

  it("Discard closes the preview window: its undo stays in the rows alone", async () => {
    const t = lanes();
    t.fake.queue("preview", ok(draft(t.clock.now())));
    await t.service.previewDraft({ workspaceId: "ws-1", draftId: "draft-1" });
    t.closePreviewWindow.mockClear();
    t.fake.queue(
      "discard",
      ok({ rowGeneration: 3, burnAtMs: t.clock.now() + 10_000, undoWindowMs: 10_000 })
    );
    await t.service.discardDraft({
      workspaceId: "ws-1",
      draftId: "draft-1",
      draftRev: 1,
    });
    expect(t.closePreviewWindow).toHaveBeenCalledOnce();
    expect(t.slot()?.undoBanner).toMatchObject({
      draftId: "draft-1",
      rowGeneration: 3,
      undoLabel: "Undo",
    });
  });
});

describe("Astra R2: one showing, at the anchor, under the epoch", () => {
  it("an R draft that arrives after the person left its anchor for an ordinary window is not shown; at the anchor it is", async () => {
    const t = lanes();
    t.fake.queue("claim", PENDING);
    await t.pause(ISSUE);
    // The claim is on its way when the person goes to a window that is no anchor.
    t.service.focus(at(2, null));
    t.fake.called("claim")[0]!.answer(
      triggered({
        proposal: proposal({ lane: "R", draftId: "draft-1", draftRev: 1 }),
      })
    );
    await t.settle();
    expect(t.service.shownProposals).toEqual([]);
    expect(t.drops).toContain("r_not_at_anchor");
    // Staying at the anchor, the same kind of answer shows.
    t.fake.queue(
      "claim",
      triggered({
        proposal: proposal({
          key: "mail-2",
          lane: "R",
          draftId: "draft-2",
          draftRev: 1,
        }),
      })
    );
    await t.pause("https://github.com/acme/api/issues/8");
    expect(t.service.shownProposals.map((item) => item.mailKey)).toEqual(["mail-2"]);
  });

  it("a T proposal still shows when it arrives within two minutes of leaving its anchor", async () => {
    const t = lanes({ requestTimeoutMs: 10 * 60 * 1000 });
    t.fake.queue("anchorTrigger", PENDING);
    await t.leave(ISSUE);
    await t.clock.advanceTo(t.clock.now() + 2 * 60 * 1000);
    t.fake.called("anchorTrigger")[0]!.answer(triggered({ proposal: proposal() }));
    await t.settle();
    expect(t.service.shownProposals.map((item) => item.lane)).toEqual(["T"]);
  });

  it("a revision shown once is not shown again by itself after its glance; a new revision or intent is", async () => {
    const t = lanes();
    const again = proposal({
      lane: "R",
      draftId: "draft-1",
      draftRev: 1,
      intentEpoch: "e1",
    });
    t.fake.queue("claim", triggered({ proposal: again }));
    await t.pause(ISSUE);
    expect(t.service.shownProposals).toHaveLength(1);
    t.service.proposalClosed({ itemId: "mail-1#1" });
    expect(t.service.shownProposals).toEqual([]);
    // 61 s later, a new pause at the same anchor: the server answers with the same revision.
    t.service.focus(at(2, null));
    await t.clock.advanceTo(t.clock.now() + 61_000);
    t.fake.queue("claim", triggered({ proposal: again }));
    await t.pause(ISSUE);
    expect(t.service.shownProposals).toEqual([]);
    expect(t.drops).toContain("already_shown");
    // A new revision is shown.
    t.service.focus(at(2, null));
    await t.clock.advanceTo(t.clock.now() + 61_000);
    t.fake.queue("claim", triggered({ proposal: { ...again, draftRev: 2 } }));
    await t.pause(ISSUE);
    expect(t.service.shownProposals.map((item) => item.draftRev)).toEqual([2]);
  });

  it("Discard closes its window at once, offline too, and a late answer closes no other preview", async () => {
    const t = lanes();
    t.fake.queue("preview", ok(draft(t.clock.now())));
    await t.service.previewDraft({ workspaceId: "ws-1", draftId: "draft-1" });
    t.closePreviewWindow.mockClear();
    // Offline: the window closes before any answer, the text goes, the discard waits to be sent again.
    t.fake.queue("discard", refused(0, "network", true));
    const offline = t.service.discardDraft({
      workspaceId: "ws-1",
      draftId: "draft-1",
      draftRev: 1,
    });
    expect(t.closePreviewWindow).toHaveBeenCalledOnce();
    expect(t.service.preview.shown).toBeUndefined();
    await offline;
    expect(t.service.preview.pendingDiscards.map((entry) => entry.draftId)).toEqual([
      "draft-1",
    ]);

    // A discards, B opens, then A's answer comes: B stays, its lease too.
    t.fake.queue("preview", ok(draft(t.clock.now())));
    await t.service.previewDraft({ workspaceId: "ws-1", draftId: "draft-1" });
    t.fake.queue("discard", PENDING);
    const discarding = t.service.discardDraft({
      workspaceId: "ws-1",
      draftId: "draft-1",
      draftRev: 1,
    });
    t.fake.queue("preview", ok(draft(t.clock.now(), { draftId: "draft-b" })));
    await t.service.previewDraft({ workspaceId: "ws-1", draftId: "draft-b" });
    t.closePreviewWindow.mockClear();
    t.fake
      .called("discard")
      .at(-1)!
      .answer(
        ok({ rowGeneration: 2, burnAtMs: t.clock.now() + 10_000, undoWindowMs: 10_000 })
      );
    await discarding;
    expect(t.closePreviewWindow).not.toHaveBeenCalled();
    expect(t.service.preview.shown?.draftId).toBe("draft-b");
    expect(t.service.preview.state().lease).toBeDefined();
  });

  it("a second Apply while one is on its way changes nothing, and the first one's failure still ends the item", async () => {
    const t = lanes({ requestTimeoutMs: 10 * 60 * 1000 });
    t.fake.queue("anchorTrigger", triggered({ proposal: proposal({ key: "t-1" }) }));
    await t.leave(ISSUE);
    const input = {
      workspaceId: "ws-1",
      mailKey: "t-1",
      lane: "T" as const,
      intentEpoch: "ie-1",
      target: { kind: "sandbox" as const },
    };
    // From the preview window's bridge first.
    t.fake.queue("applyTask", PENDING);
    const first = t.service.applyProposal(input);
    expect(t.slot()?.items[0]?.state).toBe("applying");
    await t.service.onProposalAction({
      type: "proposalAction",
      action: "apply",
      itemId: "t-1#0",
      mailKey: "t-1",
    });
    expect(t.fake.called("applyTask")).toHaveLength(1);
    t.fake
      .called("applyTask")[0]!
      .answer(refused(503, "permission_unverifiable", true));
    expect(await first).toEqual({ ok: false, errorCode: "permission_unverifiable" });
    expect(t.slot()?.items[0]).toMatchObject({
      state: "failed",
      statusText: "Can't verify access. Check Plugins and try again.",
    });
    t.service.proposalClosed({ itemId: "t-1#0", mailKey: "t-1" });
    expect(t.slot()).toBeUndefined();
  });
});

describe("Astra R3: a late answer about A never closes B", () => {
  it("A's Apply that succeeds after B was opened leaves B's window, text and lease", async () => {
    const t = lanes();
    t.fake.queue("preview", ok(draft(t.clock.now())));
    await t.service.previewDraft({ workspaceId: "ws-1", draftId: "draft-1" });
    t.fake.queue("applyTask", PENDING);
    const applying = t.service.applyProposal({
      workspaceId: "ws-1",
      mailKey: "mail-1",
      lane: "R",
      draftId: "draft-1",
      draftRev: 1,
      intentEpoch: "ie-1",
      target: { kind: "sandbox" },
    });
    t.fake.queue(
      "preview",
      ok(draft(t.clock.now(), { draftId: "draft-b", mailKey: "mail-b" }))
    );
    await t.service.previewDraft({ workspaceId: "ws-1", draftId: "draft-b" });
    t.closePreviewWindow.mockClear();
    t.fake
      .called("applyTask")[0]!
      .answer(ok({ taskId: "task-1", conversationId: "c-1", recovered: false }));
    expect(await applying).toMatchObject({ ok: true });
    expect(t.closePreviewWindow).not.toHaveBeenCalled();
    expect(t.service.preview.shown?.draftId).toBe("draft-b");
    expect(t.service.preview.state().lease).toBeDefined();
  });

  it("A saved and burned after B was opened leaves B's window, text and lease", async () => {
    const dir = await mkdtemp(join(tmpdir(), "prd-"));
    const t = lanes({ savePath: join(dir, "prd.md") });
    t.fake.queue("preview", ok(draft(t.clock.now())));
    await t.service.previewDraft({ workspaceId: "ws-1", draftId: "draft-1" });
    t.fake.queue("preview", ok(draft(t.clock.now())));
    t.fake.queue("applySaveLocalAck", PENDING);
    const saving = t.service.saveDraftLocal({
      workspaceId: "ws-1",
      draftId: "draft-1",
      draftRev: 1,
      suggestedFileName: "prd.md",
      burnAfterSave: true,
    });
    for (
      let turn = 0;
      turn < 50 && t.fake.called("applySaveLocalAck").length === 0;
      turn++
    )
      await t.settle();
    t.fake.queue(
      "preview",
      ok(draft(t.clock.now(), { draftId: "draft-b", mailKey: "mail-b" }))
    );
    await t.service.previewDraft({ workspaceId: "ws-1", draftId: "draft-b" });
    t.closePreviewWindow.mockClear();
    t.fake.called("applySaveLocalAck")[0]!.answer(ok(null));
    expect(await saving).toMatchObject({ ok: true });
    expect(t.closePreviewWindow).not.toHaveBeenCalled();
    expect(t.service.preview.shown?.draftId).toBe("draft-b");
    expect(t.service.preview.shown?.bodyMarkdown).toContain("API fix");
    expect(t.service.preview.state().lease).toBeDefined();
  });

  it("an R draft that fell back to T is shown only at its anchor; an ordinary T keeps its grace", async () => {
    const t = lanes({ requestTimeoutMs: 10 * 60 * 1000 });
    t.fake.queue("anchorTrigger", PENDING, PENDING);
    await t.leave(ISSUE);
    await t.leave("https://github.com/acme/api/issues/8");
    await t.clock.advanceTo(t.clock.now() + 30_000);
    const [fellBack, ordinary] = t.fake.called("anchorTrigger");
    fellBack!.answer(
      triggered({
        proposal: { ...proposal({ key: "fell-back" }), requireAtAnchor: true },
      })
    );
    ordinary!.answer(triggered({ proposal: proposal({ key: "ordinary" }) }));
    await t.settle();
    expect(t.service.shownProposals.map((item) => item.mailKey)).toEqual(["ordinary"]);
    expect(t.drops).toContain("r_not_at_anchor");
  });
});

describe("rows beside the focused window, and the owner's drafts", () => {
  it("rows that are up follow the focused window, and take the main display's area when it is unknown", async () => {
    const t = lanes();
    t.fake.queue("anchorTrigger", triggered({ proposal: proposal() }));
    await t.leave(ISSUE);
    expect(t.slot()).toMatchObject({ anchorRect: frame, targetWindowNumber: 2 });
    const elsewhere = { x: -1440, y: 0, width: 1200, height: 900 };
    t.service.focus({ windowId: 9, url: null, frame: elsewhere });
    await t.clock.advanceTo(t.clock.now() + PROPOSAL_MOVE_SETTLE_MS);
    expect(t.slot()).toMatchObject({ anchorRect: elsewhere, targetWindowNumber: 9 });
    t.service.focus({ windowId: null, url: null, frame: null });
    await t.clock.advanceTo(t.clock.now() + PROPOSAL_MOVE_SETTLE_MS);
    expect(t.slot()).toMatchObject({
      anchorRect: { x: 0, y: 25, width: 1440, height: 875 },
      targetWindowNumber: 0,
    });
  });

  it("lists the owner's drafts of the current workspace, and none of another", async () => {
    const t = lanes();
    const handle = {
      draftId: "draft-1",
      draftRev: 1,
      rootKey: "rk1:0123456789abcdef0123456789abcdef",
      mailKey: "mail-1",
      title: "API fix PRD",
      expiresAtMs: t.clock.now() + 60_000,
    };
    t.fake.queue("listActiveDrafts", ok([handle]));
    expect(await t.service.listDrafts({ workspaceId: "ws-1" })).toEqual({
      ok: true,
      drafts: [handle],
    });
    expect(await t.service.listDrafts({ workspaceId: "ws-2" })).toEqual({
      ok: false,
      drafts: [],
      errorCode: "stale_workspace",
    });
    expect(t.fake.called("listActiveDrafts")).toHaveLength(1);
  });
});

describe("rows that must not follow, and an undo that must not linger", () => {
  it("an R row leaves when the person goes to an unrelated window; a T row follows", async () => {
    const t = lanes({ glanceMs: 60 * 60 * 1000 });
    t.fake.queue("anchorTrigger", triggered({ proposal: proposal({ key: "t-1" }) }));
    await t.leave("https://github.com/acme/api/issues/8");
    t.fake.queue(
      "claim",
      triggered({
        proposal: proposal({ key: "r-1", lane: "R", draftId: "draft-1", draftRev: 1 }),
      })
    );
    await t.pause(ISSUE);
    expect(t.service.shownProposals.map((item) => item.mailKey)).toEqual([
      "r-1",
      "t-1",
    ]);
    const elsewhere = { x: 2000, y: 0, width: 900, height: 700 };
    t.service.focus({ windowId: 7, url: null, frame: elsewhere });
    expect(t.service.shownProposals.map((item) => item.mailKey)).toEqual(["t-1"]);
    await t.clock.advanceTo(t.clock.now() + PROPOSAL_MOVE_SETTLE_MS);
    expect(t.slot()).toMatchObject({ anchorRect: elsewhere, targetWindowNumber: 7 });
    expect(t.fake.called("dismiss")).toEqual([]);
  });

  it("a privacy veto, and an F card, take a lone undo down at once", async () => {
    const t = lanes();
    const undoUp = async () => {
      t.fake.queue("preview", ok(draft(t.clock.now())));
      await t.service.previewDraft({ workspaceId: "ws-1", draftId: "draft-1" });
      t.fake.queue(
        "discard",
        ok({ rowGeneration: 3, burnAtMs: t.clock.now() + 10_000, undoWindowMs: 10_000 })
      );
      await t.service.discardDraft({
        workspaceId: "ws-1",
        draftId: "draft-1",
        draftRev: 1,
      });
      expect(t.slot()?.undoBanner).toMatchObject({ draftId: "draft-1", draftRev: 1 });
      expect(t.slot()?.items).toEqual([]);
    };
    await undoUp();
    t.service.privacyVeto();
    expect(t.slot()).toBeUndefined();
    // Back on an ordinary window, the undo (still within its 10 s) comes back.
    t.service.focus(at(2, null));
    expect(t.slot()?.undoBanner).toBeDefined();
    t.arbiter.requestFileCard();
    expect(t.slot()).toBeUndefined();
    t.arbiter.fileCardHidden();
    await undoUp();
    t.arbiter.setExplicit("airdrop", true);
    expect(t.slot()).toBeUndefined();
  });
});

describe("Astra R4: anchored rows and the undo's remaining time", () => {
  for (const ending of ["applying", "failed"] as const)
    it(`an anchored row ${ending} leaves when the person goes to an unrelated window, and its Apply still ends`, async () => {
      const t = lanes({ requestTimeoutMs: 10 * 60 * 1000 });
      t.fake.queue(
        "anchorTrigger",
        triggered({
          proposal: {
            ...proposal({ key: "fell-back", title: "Fell back" }),
            requireAtAnchor: true,
          },
        })
      );
      await t.pause(ISSUE);
      t.fake.queue("applyTask", PENDING);
      const applying = t.service.applyProposal({
        workspaceId: "ws-1",
        mailKey: "fell-back",
        lane: "T",
        intentEpoch: "ie-1",
        target: { kind: "sandbox" },
      });
      if (ending === "failed") {
        t.fake.called("applyTask")[0]!.answer(refused(409, "source_closed"));
        await applying;
        expect(t.slot()?.items[0]).toMatchObject({ state: "failed" });
      } else expect(t.slot()?.items[0]).toMatchObject({ state: "applying" });
      const published = t.slots.length;
      t.service.focus({
        windowId: 42,
        url: null,
        frame: { x: 3000, y: 0, width: 800, height: 600 },
      });
      const after = t.slots.slice(published);
      expect(
        after.every((slot) => !slot?.items.some((item) => item.title === "Fell back"))
      ).toBe(true);
      expect(t.service.shownProposals).toEqual([]);
      if (ending === "applying") {
        t.fake
          .called("applyTask")[0]!
          .answer(ok({ taskId: "task-1", conversationId: "c-1", recovered: false }));
        expect(await applying).toMatchObject({ ok: true, taskId: "task-1" });
        expect(t.slots.slice(published).every((slot) => !slot?.items.length)).toBe(
          true
        );
      }
    });

  it("the rows say how long the undo has left by the server's burn", async () => {
    const t = lanes();
    t.fake.queue("preview", ok(draft(t.clock.now())));
    await t.service.previewDraft({ workspaceId: "ws-1", draftId: "draft-1" });
    const t0 = t.clock.now();
    t.fake.queue("discard", PENDING);
    const discarding = t.service.discardDraft({
      workspaceId: "ws-1",
      draftId: "draft-1",
      draftRev: 1,
    });
    await t.clock.advanceTo(t0 + 4_000);
    t.fake
      .called("discard")[0]!
      .answer(ok({ rowGeneration: 3, burnAtMs: t0 + 10_000, undoWindowMs: 10_000 }));
    await discarding;
    expect(t.slot()?.undoBanner).toMatchObject({ remainingMs: 6_000 });
  });
});

describe("rows that follow their window", () => {
  it("a moved window places the next rows where it is now, and following counts no new showing", async () => {
    const t = lanes();
    t.fake.queue("anchorTrigger", triggered({ proposal: proposal() }));
    await t.leave(ISSUE);
    const shownBefore = t.slots.length;
    const moved = { x: 300, y: 200, width: 1200, height: 800 };
    t.service.windowMoved(2, moved);
    // Nothing is written for the move itself (the card host moved the rows); the next write uses it.
    expect(t.slots.length).toBe(shownBefore);
    t.service.windowMoved(99, { x: 0, y: 0, width: 1, height: 1 });
    t.fake.queue("anchorTrigger", triggered({ proposal: proposal({ key: "mail-2" }) }));
    t.service.focus({ windowId: 2, url: null, frame: moved });
    // Within its window nothing is written; the next write (an Apply on its way) is where the window is now.
    expect(t.slots.length).toBe(shownBefore);
    t.fake.queue("applyTask", PENDING);
    void t.service.onProposalAction({
      type: "proposalAction",
      action: "apply",
      itemId: "mail-1#0",
    });
    expect(t.slot()).toMatchObject({ anchorRect: moved, targetWindowNumber: 2 });
    expect(t.service.shownProposals.map((item) => item.mailKey)).toEqual(["mail-1"]);
  });
});

describe("Astra R6: answers of a moved epoch, and a remembered choice only the dialog writes", () => {
  it("every capability's answer passes the same exit: a list or a switch read across a moved epoch is aborted", async () => {
    const t = lanes();
    await t.settle();
    t.fake.queue("listActiveDrafts", PENDING);
    const listing = t.service.provider.listDrafts({ workspaceId: "ws-1" });
    let read: (() => void) | undefined;
    t.station.state.mockImplementationOnce(
      () =>
        new Promise((resolve) => {
          read = () => resolve({ preferences: [], choice: null, revision: 0 });
        })
    );
    const switches = t.service.provider.refreshLocalRun({
      workspaceId: "ws-1",
      deviceId: "dev-1",
      userId: "user-ada",
      scopeEpoch: 1,
    });
    t.service.setAuthorization({ sessionId: "session-2", workspaceId: "ws-1" });
    t.fake.called("listActiveDrafts")[0]!.answer(
      ok([
        {
          draftId: "draft-1",
          draftRev: 1,
          rootKey: "rk1:x",
          mailKey: "mail-1",
          title: "Old account's draft",
          expiresAtMs: 1,
        },
      ])
    );
    read!();
    expect(await listing).toEqual({ ok: false, drafts: [], errorCode: "aborted" });
    expect(await switches).toEqual({ ok: false, errorCode: "aborted" });
  });
});

describe("Astra R7: a window's state is its own draft's, a launch asks the station, eligibility is the identity's", () => {
  it("B opened during A's undo is B's alone: the window never shows A's discard, the rows keep A's undo", async () => {
    const t = lanes();
    t.fake.queue("preview", ok(draft(t.clock.now())));
    await t.service.previewDraft({ workspaceId: "ws-1", draftId: "draft-1" });
    t.fake.queue(
      "discard",
      ok({ rowGeneration: 2, burnAtMs: t.clock.now() + 10_000, undoWindowMs: 10_000 })
    );
    await t.service.discardDraft({
      workspaceId: "ws-1",
      draftId: "draft-1",
      draftRev: 1,
    });
    t.fake.queue(
      "preview",
      ok(draft(t.clock.now(), { draftId: "draft-b", draftRev: 3 }))
    );
    await t.service.previewDraft({ workspaceId: "ws-1", draftId: "draft-b" });
    expect(JSON.stringify(t.previews.at(-1))).not.toContain("undoBanner");
    const state = t.previews.at(-1)!;
    expect(state).toMatchObject({
      status: "open",
      workspaceId: "ws-1",
      draftId: "draft-b",
      draftRev: 3,
      preview: { draftId: "draft-b", draftRev: 3 },
    });
    expect(JSON.stringify(t.previews)).not.toContain("undoBanner");
    expect(t.slot()?.undoBanner).toMatchObject({ draftId: "draft-1" });
    // Closing the window discards B, once; A is not discarded again.
    t.fake.queue(
      "discard",
      ok({ rowGeneration: 4, burnAtMs: t.clock.now() + 10_000, undoWindowMs: 10_000 })
    );
    t.service.previewWindowClosed();
    await t.settle();
    expect(t.fake.called("discard").map((call) => call.args[1])).toEqual([
      "draft-1",
      "draft-b",
    ]);
  });

  it("signed out and in again, the old session's eligibility sends nothing: the switch is read anew first", async () => {
    const t = lanes();
    const watches: { onValue: (value: unknown) => void; stopped: boolean }[] = [];
    let sessionId: string | undefined = "session-1";
    const sync = new ProactivityWorkspaceSync({
      sessionId: () => sessionId,
      watchAutomatic: (_workspaceId, onValue) => {
        const watch = { onValue, stopped: false };
        watches.push(watch);
        return () => void (watch.stopped = true);
      },
    });
    sync.workspaceChanged({ id: "ws-1", kind: "standard" });
    sync.featureChanged(true);
    sync.attach({ proposals: t.service });
    watches[0]!.onValue({ kind: "ready", enabled: true });
    // Signed out, then in again as another session; the core has not named the workspace or read its switch yet.
    sessionId = undefined;
    sync.sync();
    sessionId = "session-2";
    sync.sync();
    await t.pause(ISSUE);
    expect(t.fake.calls).toEqual([]);
    expect(watches).toHaveLength(2);
    expect(watches[0]!.stopped).toBe(true);
    // The old session's watch answering late changes nothing; the new one's does.
    watches[0]!.onValue({ kind: "ready", enabled: true });
    await t.pause("https://github.com/acme/api/issues/8");
    expect(t.fake.calls).toEqual([]);
    watches[1]!.onValue({ kind: "ready", enabled: true });
    t.fake.queue("claim", triggered({ ok: false, skippedReason: "no_draft" }));
    t.fake.queue("anchorTrigger", triggered());
    await t.pause("https://github.com/acme/api/issues/9");
    expect(t.fake.calls.map((call) => call.method)).toEqual(["claim", "anchorTrigger"]);
  });

  it("eligibility read for one account or workspace is off for the next until read for it", async () => {
    const t = lanes();
    t.service.setAuthorization({ sessionId: "session-2", workspaceId: "ws-1" });
    await t.pause(ISSUE);
    expect(t.fake.calls).toEqual([]);
    // The sensor going off and on again is no new identity: what was read for it stands.
    t.service.setEligibility({ soleMemberPersonal: true, automaticMessages: true });
    t.service.sensorRunning(false);
    t.service.sensorRunning(true);
    t.fake.queue("claim", triggered({ ok: false, skippedReason: "no_draft" }));
    t.fake.queue("anchorTrigger", triggered());
    await t.pause("https://github.com/acme/api/issues/9");
    expect(t.fake.calls.map((call) => call.method)).toEqual(["claim", "anchorTrigger"]);
  });

  it("a draft that cannot be verified now stays named in the window, with no text, to try again", async () => {
    const t = lanes();
    t.fake.queue("preview", refused(503, "permission_unverifiable", true));
    expect(
      await t.service.previewDraft({ workspaceId: "ws-1", draftId: "draft-1" })
    ).toMatchObject({ ok: false, errorCode: "permission_unverifiable" });
    expect(t.previews.at(-1)).toEqual({
      status: "error",
      workspaceId: "ws-1",
      draftId: "draft-1",
      errorCode: "permission_unverifiable",
      retryable: true,
    });
  });
});

describe("Fable UI R2: rows the pointer holds, and words of the client's", () => {
  it("a row's words come from its source and lane, not from the server", async () => {
    const t = lanes();
    t.fake.queue(
      "claim",
      triggered({
        proposal: proposal({
          lane: "R",
          draftId: "draft-1",
          draftRev: 1,
          sourceKind: "notion",
        }),
      })
    );
    await t.pause(ISSUE);
    expect(t.slot()?.items[0]).toMatchObject({
      subtitle: "PRD draft from Notion page",
      primaryActionLabel: "Preview",
      sourceKind: "notion",
    });
    // A server that does not name the source: the anchor it came for.
    const { sourceKind: _unnamed, ...unnamed } = proposal({ key: "t-2" });
    t.fake.queue("anchorTrigger", triggered({ proposal: unnamed }));
    await t.leave("https://github.com/acme/api/issues/8");
    expect(
      t.service.shownProposals.find((item) => item.mailKey === "t-2")
    ).toMatchObject({
      subtitle: "Task from GitHub",
    });
  });
});

describe("Fable UI R2: rows that move between windows", () => {
  it("quick switches move the rows once, to the last window, after the focus settled there", async () => {
    const t = lanes();
    t.fake.queue("anchorTrigger", triggered({ proposal: proposal() }));
    await t.leave(ISSUE);
    const written = t.slots.length;
    for (const windowId of [3, 4, 5]) {
      t.service.focus({ windowId, url: null, frame: { ...frame, x: windowId * 100 } });
      await t.clock.advanceTo(t.clock.now() + 50);
    }
    expect(t.slots.length).toBe(written);
    await t.clock.advanceTo(t.clock.now() + PROPOSAL_MOVE_SETTLE_MS);
    expect(t.slots.length).toBe(written + 1);
    expect(t.slot()).toMatchObject({ targetWindowNumber: 5, anchorRect: { x: 500 } });
    // Away and back within the settle time: they stay where they are.
    t.service.focus({ windowId: 6, url: null, frame });
    await t.clock.advanceTo(t.clock.now() + 50);
    t.service.focus({ windowId: 5, url: null, frame: { ...frame, x: 500 } });
    await t.clock.advanceTo(t.clock.now() + PROPOSAL_MOVE_SETTLE_MS * 2);
    expect(t.slots.length).toBe(written + 1);
  });
});

describe("the server's Proactivity flag", () => {
  it("off: no trigger or claim, no row, and every capability refused; on: as before; off again: rows and preview go at once", async () => {
    const t = lanes();
    const gated = gatedProactiveProposalsProvider(t.service);
    t.service.setFeatureEnabled(false);
    await t.leave(ISSUE);
    await t.pause("https://github.com/acme/api/issues/8");
    expect(t.fake.calls).toEqual([]);
    expect(t.slot()).toBeUndefined();
    expect(
      await gated.previewDraft({ workspaceId: "ws-1", draftId: "draft-1" })
    ).toEqual({
      ok: false,
      errorCode: "unavailable",
    });
    expect(
      await gated.runOnThisMac({
        workspaceId: "ws-1",
        deviceId: "dev-1",
        userId: "user-ada",
        scopeEpoch: 1,
        draftId: "draft-1",
        draftRev: 1,
        runtime: "claude",
        targetDir: "/Users/ada/src/api",
        mode: "remembered",
      })
    ).toEqual({ ok: false, errorCode: "unavailable" });
    expect(await gated.activePreview()).toEqual({ status: "none" });
    expect(t.fake.calls).toEqual([]);
    expect(t.station.recordConfirmation).not.toHaveBeenCalled();
    expect(t.openPreviewWindow).not.toHaveBeenCalled();

    // On: a row and a preview, through the same gate.
    t.service.setFeatureEnabled(true);
    t.fake.queue("anchorTrigger", triggered({ proposal: proposal({ key: "t-1" }) }));
    await t.leave("https://github.com/acme/api/issues/9");
    expect(t.service.shownProposals.map((item) => item.mailKey)).toEqual(["t-1"]);
    t.fake.queue("preview", ok(draft(t.clock.now())));
    expect(
      await gated.previewDraft({ workspaceId: "ws-1", draftId: "draft-1" })
    ).toMatchObject({ ok: true });
    expect(t.openPreviewWindow).toHaveBeenCalledOnce();

    // Off again: the rows and the preview (its window too) go now.
    t.service.setFeatureEnabled(false);
    expect(t.slot()).toBeUndefined();
    expect(t.service.shownProposals).toEqual([]);
    expect(t.closePreviewWindow).toHaveBeenCalled();
    expect(t.service.preview.state()).toEqual({ status: "none" });
  });
});

describe("Fable P2-1: a row the pointer holds", () => {
  it("stays while the card host says it is held, and ends with the grace only once the host stops saying so", async () => {
    const t = lanes();
    t.fake.queue("anchorTrigger", triggered({ proposal: proposal({ key: "t-1" }) }));
    await t.leave(ISSUE);
    expect(t.slot()?.items[0]).toMatchObject({
      autoDismissMs: PROPOSAL_GLANCE_WINDOW_MS,
    });
    const written = t.slots.length;
    // The pointer comes onto the row 20 s in and holds it for a minute: the host says so every 5 seconds.
    await t.clock.advanceTo(t.clock.now() + 20_000);
    for (let held = 0; held <= 60_000; held += 5_000) {
      t.service.proposalsHeld({
        items: [{ itemId: "t-1#0", mailKey: "t-1", remainingMs: 10_000 }],
      });
      await t.clock.advanceTo(t.clock.now() + 5_000);
    }
    expect(t.service.shownProposals.map((item) => item.mailKey)).toEqual(["t-1"]);
    // Nothing was written to the host for it: its own count is never restarted.
    expect(t.slots.length).toBe(written);
    // Another row's id, a mismatched mail key: nothing.
    t.service.proposalsHeld({
      items: [
        { itemId: "other#0", remainingMs: 60_000 },
        { itemId: "t-1#0", mailKey: "t-2", remainingMs: 60_000 },
      ],
    });
    // The host went silent: the row ends its remaining time plus the grace after the last hold.
    await t.clock.advanceTo(
      t.clock.now() + 10_000 + PROPOSAL_HOST_GRACE_MS - 5_000 - 1
    );
    expect(t.service.shownProposals).toHaveLength(1);
    await t.clock.advanceTo(t.clock.now() + 1);
    expect(t.service.shownProposals).toEqual([]);
  });

  it("a row whose Task is being made has no time, and a hold gives it none", async () => {
    const t = lanes({ requestTimeoutMs: 10 * 60 * 1000 });
    t.fake.queue("anchorTrigger", triggered({ proposal: proposal({ key: "t-1" }) }));
    await t.leave(ISSUE);
    t.fake.queue("applyTask", PENDING);
    void t.service.onProposalAction({
      type: "proposalAction",
      action: "apply",
      itemId: "t-1#0",
    });
    await t.settle();
    t.service.proposalsHeld({ items: [{ itemId: "t-1#0", remainingMs: 1_000 }] });
    await t.clock.advanceTo(t.clock.now() + 1_000 + PROPOSAL_HOST_GRACE_MS + 60_000);
    expect(t.service.shownProposals).toHaveLength(1);
  });
});

/** A promise the test settles by hand. */
function later<T>() {
  let resolve!: (value: T) => void;
  let reject!: (error: unknown) => void;
  const promise = new Promise<T>((done, fail) => {
    resolve = done;
    reject = fail;
  });
  return { promise, resolve, reject };
}

/** The R draft `draftId` opened in the preview. */
async function withDraft(t: ReturnType<typeof lanes>, draftId = "draft-1") {
  t.fake.queue(
    "preview",
    ok(draft(t.clock.now(), { draftId, mailKey: `mail-${draftId}` }))
  );
  await t.service.previewDraft({ workspaceId: "ws-1", draftId });
}

describe("the local run domain (REQ-GOV-05): the station decides, Main shows it and sends a scope's requests in order", () => {
  /** The scope `lanes()` enters first (its first entry), as the windows drew it. */
  const A = {
    workspaceId: "ws-1",
    deviceId: "dev-1",
    userId: "user-ada",
    scopeEpoch: 1,
  };
  const API = "/Users/ada/src/api";

  /** A run of draft-1 in `API` with the remembered choice the window showed. */
  const run = (t: ReturnType<typeof lanes>, over: Record<string, unknown> = {}) =>
    t.service.provider.runOnThisMac({
      ...A,
      draftId: "draft-1",
      draftRev: 1,
      runtime: "claude",
      targetDir: API,
      mode: "remembered",
      ...over,
    });

  /** The preview dialog's Run of draft-1 in `API`, against the revision shown now. */
  const confirmed = (t: ReturnType<typeof lanes>, over: Record<string, unknown> = {}) =>
    run(t, { mode: "confirmed", revision: t.localRun().revision!, ...over });

  /** Settings' Save of `dir`, against the revision shown now. */
  const save = (
    t: ReturnType<typeof lanes>,
    dir = API,
    over: Record<string, unknown> = {}
  ) =>
    t.service.provider.saveLocalCliChoice({
      ...A,
      runtime: "claude",
      targetDir: dir,
      revision: t.localRun().revision!,
      ...over,
    });

  it("the snapshot is the current scope's, as the station holds it: who acts and where, the switches, the choice", async () => {
    const t = lanes();
    await t.settle();
    expect(t.localRun()).toEqual({
      scope: {
        workspaceId: "ws-1",
        deviceId: "dev-1",
        userId: "user-ada",
        scopeEpoch: 1,
        userDisplay: "Ada",
        workspaceName: "Ada's workspace",
        deviceName: "Ada's Mac",
      },
      status: "ready",
      preferences: [
        {
          runtime: "claude",
          enabled: true,
          available: true,
          accountSource: "workspace",
          updatedAtMs: 1,
        },
        { runtime: "dsh", enabled: false, available: false, updatedAtMs: 0 },
      ],
      choice: null,
      revision: 0,
    });
    // Without the server's flag there is no local run here.
    t.service.setFeatureEnabled(false);
    expect(t.localRun()).toEqual({ scope: null });
  });

  it("the dialog's Run remembers its choice, has this run confirmed and makes the Task here; its Save names the revision shown", async () => {
    const t = lanes();
    await withDraft(t);
    t.fake.queue(
      "applyTask",
      ok({ taskId: "task-1", conversationId: "c-1", recovered: false })
    );
    expect(await confirmed(t)).toEqual({ ok: true });
    const saved = t.station.setChoice.mock.calls[0]![0] as unknown as Record<
      string,
      unknown
    >;
    const confirmation = t.station.recordConfirmation.mock
      .calls[0]![0] as unknown as Record<string, unknown>;
    expect(saved).toMatchObject({
      user_id: "user-ada",
      workspace_id: "ws-1",
      device_id: "dev-1",
      runtime: "claude",
      target_dir: API,
      revision: 0,
    });
    expect(confirmation).toMatchObject({
      action_generation: `lcg_${"a1".repeat(16)}`,
      expires_at_ms: t.clock.now() + LOCAL_CLI_CONFIRMATION_MS,
      binding: { user_id: "user-ada", runtime: "claude", target_dir: API },
    });
    expect(confirmation.remembered).toBeUndefined();
    expect(confirmation.revision).toBeUndefined();
    expect(t.fake.called("applyTask")[0]!.args[0]).toMatchObject({
      lane: "R",
      draftId: "draft-1",
      target: {
        kind: "station",
        device_id: "dev-1",
        runtime: "claude",
        target_dir: API,
        action_generation: `lcg_${"a1".repeat(16)}`,
      },
    });
    expect(t.localRun().choice).toEqual({ runtime: "claude", targetDir: API });
    // The generation never reaches a window.
    expect(JSON.stringify(t.localRuns)).not.toContain("lcg_");
  });

  it("a runtime the station names that Main has never heard of is shown and run as it is", async () => {
    const t = lanes();
    await withDraft(t);
    await t.settle();
    expect(
      await t.service.provider.setLocalCliPreference({
        ...A,
        runtime: "agy",
        enabled: true,
        revision: t.localRun().revision!,
      })
    ).toEqual({ ok: true });
    expect(t.localRun().preferences?.map((p) => p.runtime)).toEqual([
      "claude",
      "dsh",
      "agy",
    ]);
    t.fake.queue(
      "applyTask",
      ok({ taskId: "task-1", conversationId: "c-1", recovered: false })
    );
    expect(await confirmed(t, { runtime: "agy" })).toEqual({ ok: true });
    expect(t.fake.called("applyTask")[0]!.args[0]).toMatchObject({
      target: { kind: "station", runtime: "agy" },
    });
  });

  // A launch that failed keeps its code only when the API call says it had no effect: not handed to the transport, or
  // the server's own 4xx refusal by its own error. Otherwise the Task may exist and the station then starts it, so the
  // answer is `outcome_unknown`. The sandbox Apply answers the call's code, as before.
  it.each([
    // what the transport does, what the launch answers, what the sandbox Apply answers, the transport
    [
      "the server made the Task, then Main's credential went and the proxy answers its own 409",
      "outcome_unknown",
      "http_409",
      async (upstream: { creates: number }) => {
        upstream.creates++;
        return leaseGone();
      },
    ],
    [
      "a 503 naming signed_out",
      "outcome_unknown",
      "signed_out",
      async () => json(503, { error: "signed_out" }),
    ],
    [
      "a 503 naming task_unavailable",
      "outcome_unknown",
      "task_unavailable",
      async () => json(503, { error: "task_unavailable" }),
    ],
    [
      "the server's own 403 source_revoked",
      "source_revoked",
      "source_revoked",
      async () => json(403, { error: "source_revoked" }),
    ],
    [
      "the server's own 409 already_accepted",
      "already_accepted",
      "already_accepted",
      async () => json(409, { error: "already_accepted" }),
    ],
    [
      "a 200 not understood",
      "outcome_unknown",
      "bad_answer",
      async () => json(200, { task: "?" }),
    ],
    [
      "no answer (the transport threw)",
      "outcome_unknown",
      "network",
      async () => {
        throw new TypeError("fetch failed");
      },
    ],
  ] as const)(
    "%s: the launch answers %s; the sandbox Apply answers %s",
    async (_what, launched, sandboxed, transport) => {
      const upstream = { creates: 0 };
      const t = lanes({ applyTransport: { send: () => transport(upstream) } });
      await withDraft(t);
      expect(await confirmed(t)).toEqual({ ok: false, errorCode: launched });
      expect(
        await t.service.applyProposal({
          workspaceId: "ws-1",
          mailKey: "t-1",
          lane: "T",
          intentEpoch: "ie-1",
          target: { kind: "sandbox" },
        })
      ).toEqual({ ok: false, errorCode: sandboxed });
    }
  );

  it("the server made the Task and recorded it once, and the proxy's own 409 followed: the launch answers outcome_unknown", async () => {
    const upstream = { creates: 0 };
    const t = lanes({
      applyTransport: {
        send: async () => {
          upstream.creates++;
          return leaseGone();
        },
      },
    });
    await withDraft(t);
    expect(await confirmed(t)).toEqual({ ok: false, errorCode: "outcome_unknown" });
    expect(upstream.creates).toBe(1);
  });

  it("signed out with no lease, the launch is not sent and keeps signed_out", async () => {
    const send = vi.fn(async () => made());
    const t = lanes({ applyTransport: { lease: () => undefined, send } });
    await withDraft(t);
    expect(await confirmed(t)).toEqual({ ok: false, errorCode: "signed_out" });
    expect(send).not.toHaveBeenCalled();
  });

  it("the server made the Task, and the epoch moved before its answer came: the launch answers outcome_unknown, not aborted", async () => {
    const upstream = { creates: 0 };
    let t: ReturnType<typeof lanes>;
    t = lanes({
      applyTransport: {
        send: async () => {
          upstream.creates++;
          // Another session signs in on this Mac while the answer is on its way; Main's credential for it is gone.
          t.service.setAuthorization({ sessionId: "session-2", workspaceId: "ws-1" });
          return leaseGone();
        },
      },
    });
    await withDraft(t);
    expect(await confirmed(t)).toEqual({ ok: false, errorCode: "outcome_unknown" });
    expect(upstream.creates).toBe(1);
  });

  it("a launch whose outcome is unknown can be run again, and gets the same Task", async () => {
    const t = lanes();
    await withDraft(t);
    // Its Apply threw: it may have been sent.
    t.fake.queue("applyTask", THROWS);
    expect(await confirmed(t)).toEqual({ ok: false, errorCode: "outcome_unknown" });
    // The server's Apply is idempotent by its receipt: the same draft, tool and folder get the same Task back.
    t.fake.queue(
      "applyTask",
      ok({ taskId: "task-1", conversationId: "c-1", recovered: true })
    );
    expect(await confirmed(t)).toEqual({ ok: true });
  });

  it("the window's own Apply makes a Task in the sandbox only", async () => {
    const t = lanes();
    t.fake.queue(
      "applyTask",
      ok({ taskId: "task-1", conversationId: "c-1", recovered: false })
    );
    await t.service.applyProposal({
      workspaceId: "ws-1",
      mailKey: "t-1",
      lane: "T",
      intentEpoch: "ie-1",
      target: { kind: "sandbox" },
    });
    expect(t.fake.called("applyTask")[0]!.args[0]).toMatchObject({
      target: { kind: "sandbox" },
    });
    expect(t.station.recordConfirmation).not.toHaveBeenCalled();
  });

  it("the station decides a run with the remembered choice: the choice it holds runs; another one answers confirmation_required and is not recorded", async () => {
    const t = lanes();
    t.station.held = { runtime: "claude", target_dir: API };
    await withDraft(t);
    t.fake.queue(
      "applyTask",
      ok({ taskId: "task-1", conversationId: "c-1", recovered: false })
    );
    expect(await run(t)).toEqual({ ok: true });
    expect(t.station.recordConfirmation).toHaveBeenCalledWith(
      expect.objectContaining({ remembered: true }),
      expect.anything()
    );
    // The window showed Codex in another folder; the station holds Claude in API.
    await withDraft(t, "draft-2");
    expect(
      await run(t, {
        draftId: "draft-2",
        runtime: "codex",
        targetDir: "/Users/ada/src/b",
      })
    ).toEqual({ ok: false, errorCode: "confirmation_required" });
    expect(t.station.confirmations).toHaveLength(1);
    expect(t.fake.called("applyTask")).toHaveLength(1);
    expect(t.station.setChoice).not.toHaveBeenCalled();
  });

  it("a dialog's Run whose Save answers after the app moved to another workspace confirms and applies nothing", async () => {
    const t = lanes({ devices: { "ws-1": "dev-1", "ws-2": "dev-2" } });
    await withDraft(t);
    const saving = later<undefined>();
    t.station.setChoice.mockImplementationOnce(async (input) => {
      await saving.promise;
      t.station.held = { runtime: input.runtime, target_dir: input.target_dir };
      return t.station.snapshot();
    });
    const submitted = confirmed(t);
    t.service.setAuthorization({ sessionId: "session-1", workspaceId: "ws-2" });
    saving.resolve(undefined);
    expect(await submitted).toEqual({ ok: false, errorCode: "aborted" });
    await t.settle();
    expect(t.station.recordConfirmation).not.toHaveBeenCalled();
    expect(t.fake.called("applyTask")).toEqual([]);
    expect(t.localRun()).toMatchObject({ scope: { workspaceId: "ws-2" } });
  });

  it("a run with the remembered choice never writes it; a Forget pressed after its confirmation was recorded is for the next run", async () => {
    const t = lanes();
    t.station.held = { runtime: "claude", target_dir: API };
    await withDraft(t);
    const confirming = later<undefined>();
    t.station.recordConfirmation.mockImplementationOnce(async (input) => {
      t.station.confirmations.push(input);
      await confirming.promise;
      return t.station.snapshot();
    });
    t.fake.queue(
      "applyTask",
      ok({ taskId: "task-1", conversationId: "c-1", recovered: false })
    );
    const running = run(t);
    await t.settle();
    const forgetting = t.service.provider.clearLocalCliChoice(A);
    await t.settle();
    // Forget waits for the run's confirmation, which the station recorded first.
    expect(t.station.clearChoice).not.toHaveBeenCalled();
    confirming.resolve(undefined);
    expect(await running).toEqual({ ok: true });
    expect(await forgetting).toEqual({ ok: true });
    expect(t.fake.called("applyTask")).toHaveLength(1);
    expect(t.station.setChoice).not.toHaveBeenCalled();
    expect(t.station.held).toBeUndefined();
    expect(t.localRun().choice).toBeNull();
  });

  it("a read on its way while Settings forgets the choice never leaves it shown: the Forget is sent after the read and shows last", async () => {
    const t = lanes();
    await t.settle();
    t.station.held = { runtime: "claude", target_dir: API };
    const reading = later<undefined>();
    t.station.state.mockImplementationOnce(async () => {
      await reading.promise;
      return {
        ...t.station.snapshot(),
        choice: { runtime: "claude", target_dir: API },
      };
    });
    const refreshed = t.service.provider.refreshLocalRun(A);
    const forgetting = t.service.provider.clearLocalCliChoice(A);
    await t.settle();
    reading.resolve(undefined);
    await refreshed;
    expect(await forgetting).toEqual({ ok: true });
    expect(t.localRun().choice).toBeNull();
  });

  it("a Save for D1 that fails after the device became D2 writes nothing for D2, and D1's entry is refused there", async () => {
    const t = lanes();
    await t.settle();
    const saving = later<undefined>();
    t.station.setChoice.mockImplementationOnce(async () => {
      await saving.promise;
      throw Object.assign(new Error("refused"), { code: "station_unavailable" });
    });
    const submitted = save(t, "/sample/A");
    t.devices["ws-1"] = "dev-2";
    t.service.localRunScopeChanged();
    expect(t.localRun()).toMatchObject({ scope: { deviceId: "dev-2" } });
    saving.resolve(undefined);
    expect(await submitted).toEqual({ ok: false, errorCode: "aborted" });
    await t.settle();
    expect(await save(t, "/sample/A")).toEqual({
      ok: false,
      errorCode: "stale_workspace",
    });
    expect(t.station.setChoice).toHaveBeenCalledExactlyOnceWith(
      expect.objectContaining({ device_id: "dev-1", target_dir: "/sample/A" }),
      expect.anything()
    );
  });

  it("a run is its draft's: with the preview on B, a Run of draft-1 is refused and nothing is sent", async () => {
    const t = lanes();
    await withDraft(t);
    await withDraft(t, "draft-b");
    expect(await confirmed(t)).toEqual({ ok: false, errorCode: "stale_draft" });
    expect(await run(t)).toEqual({ ok: false, errorCode: "stale_draft" });
    expect(t.station.setChoice).not.toHaveBeenCalled();
    expect(t.station.recordConfirmation).not.toHaveBeenCalled();
    expect(t.fake.called("applyTask")).toEqual([]);
  });

  it("the folder chooser answers the folder to the window's form and keeps nothing; cancelled, or answered after the scope moved, it gives none", async () => {
    const t = lanes({ devices: { "ws-1": "dev-1", "ws-2": "dev-2" } });
    await t.settle();
    t.chosen.push("/sample/A");
    expect(await t.service.provider.pickTargetDirectory(A)).toEqual({
      ok: true,
      targetDir: "/sample/A",
    });
    expect(await t.service.provider.pickTargetDirectory(A)).toEqual({
      ok: false,
      errorCode: "canceled",
    });
    const choosing = later<string | null>();
    t.chooser.push(() => choosing.promise);
    const picked = t.service.provider.pickTargetDirectory(A);
    t.service.setAuthorization({ sessionId: "session-1", workspaceId: "ws-2" });
    choosing.resolve("/sample/late");
    expect(await picked).toEqual({ ok: false, errorCode: "aborted" });
    expect(t.station.setChoice).not.toHaveBeenCalled();
    expect(JSON.stringify(t.localRuns)).not.toContain("/sample/");
  });

  it("every local run command of a scope that is gone is refused before anything is sent", async () => {
    const t = lanes({ devices: { "ws-1": "dev-1", "ws-2": "dev-2" } });
    await t.settle();
    t.service.setAuthorization({ sessionId: "session-1", workspaceId: "ws-2" });
    await t.settle();
    const counts = () =>
      [
        t.station.state,
        t.station.setPreference,
        t.station.recordConfirmation,
        t.station.setChoice,
        t.station.clearChoice,
      ].map((call) => call.mock.calls.length);
    const before = counts();
    const stale = { ok: false, errorCode: "stale_workspace" };
    for (const command of [
      t.service.provider.refreshLocalRun(A),
      t.service.provider.setLocalCliPreference({
        ...A,
        runtime: "claude",
        enabled: true,
        revision: 0,
      }),
      t.service.provider.pickTargetDirectory(A),
      save(t, API, { revision: 0 }),
      t.service.provider.clearLocalCliChoice(A),
      run(t),
      confirmed(t, { revision: 0 }),
    ])
      expect(await command).toEqual(stale);
    expect(counts()).toEqual(before);
    expect(
      await t.service.provider.refreshLocalRun({
        workspaceId: "ws-2",
        deviceId: "dev-2",
        userId: "user-ada",
        scopeEpoch: 2,
      })
    ).toEqual({ ok: true });
  });

  it("a dialog's Run whose draft changed while its choice was saved, or while it was confirmed, makes no Task; the saved choice stays remembered", async () => {
    const t = lanes();
    await withDraft(t);
    const saving = later<undefined>();
    t.station.setChoice.mockImplementationOnce(async (input) => {
      await saving.promise;
      t.station.held = { runtime: input.runtime, target_dir: input.target_dir };
      return t.station.snapshot();
    });
    const movedWhileSaved = confirmed(t);
    await t.settle();
    await withDraft(t, "draft-b");
    saving.resolve(undefined);
    expect(await movedWhileSaved).toEqual({ ok: false, errorCode: "aborted" });
    expect(t.station.recordConfirmation).not.toHaveBeenCalled();
    // The Save the station took stands: the choice is remembered.
    expect(t.station.held).toEqual({ runtime: "claude", target_dir: API });

    await withDraft(t);
    const confirming = later<undefined>();
    t.station.recordConfirmation.mockImplementationOnce(async () => {
      await confirming.promise;
      return t.station.snapshot();
    });
    const movedWhileConfirmed = confirmed(t);
    await t.settle();
    expect(t.station.recordConfirmation).toHaveBeenCalledOnce();
    await withDraft(t, "draft-b");
    confirming.resolve(undefined);
    expect(await movedWhileConfirmed).toEqual({ ok: false, errorCode: "aborted" });
    expect(t.fake.called("applyTask")).toEqual([]);
  });

  it("a run with the remembered choice sent after a Forget is decided after it: it asks, with nothing remembered, and makes no Task", async () => {
    const t = lanes();
    t.station.held = { runtime: "claude", target_dir: API };
    await withDraft(t);
    await t.service.provider.refreshLocalRun(A);
    const forgetting = later<undefined>();
    t.station.clearChoice.mockImplementationOnce(async () => {
      await forgetting.promise;
      t.station.held = undefined;
      return t.station.snapshot();
    });
    const forgot = t.service.provider.clearLocalCliChoice(A);
    const running = run(t);
    await t.settle();
    expect(t.station.recordConfirmation).not.toHaveBeenCalled();
    forgetting.resolve(undefined);
    expect(await forgot).toEqual({ ok: true });
    expect(await running).toEqual({ ok: false, errorCode: "confirmation_required" });
    expect(t.station.confirmations).toEqual([]);
    expect(t.fake.called("applyTask")).toEqual([]);
    expect(t.localRun().choice).toBeNull();
  });

  it("a switch turned off and on again shows what the station holds: the choice goes with it and comes back with it", async () => {
    const t = lanes();
    t.station.held = { runtime: "claude", target_dir: API };
    await t.service.provider.refreshLocalRun(A);
    expect(t.localRun().choice).toEqual({ runtime: "claude", targetDir: API });
    await t.service.provider.setLocalCliPreference({
      ...A,
      runtime: "claude",
      enabled: false,
    });
    expect(t.localRun().choice).toBeNull();
    await t.service.provider.setLocalCliPreference({
      ...A,
      runtime: "claude",
      enabled: true,
      revision: t.localRun().revision!,
    });
    expect(t.localRun().choice).toEqual({ runtime: "claude", targetDir: API });
  });

  it("the old account's Forget never reaches the new account's choice, and leaving and coming back is another entry", async () => {
    const t = lanes();
    await t.settle();
    const drawn = t.localRun().scope!;
    t.account.userId = "user-bob";
    t.service.setAuthorization({ sessionId: "session-bob", workspaceId: "ws-1" });
    expect(await t.service.provider.clearLocalCliChoice(A)).toEqual({
      ok: false,
      errorCode: "stale_workspace",
    });
    expect(t.station.clearChoice).not.toHaveBeenCalled();
    t.service.setFeatureEnabled(false);
    t.service.setFeatureEnabled(true);
    const again = t.localRun().scope!;
    expect(again.scopeEpoch).toBeGreaterThan(drawn.scopeEpoch);
    expect(
      await t.service.provider.refreshLocalRun({
        ...A,
        userId: "user-bob",
        scopeEpoch: drawn.scopeEpoch,
      })
    ).toEqual({ ok: false, errorCode: "stale_workspace" });
  });

  it("a refused Save or Run answers why, and changes nothing", async () => {
    const t = lanes();
    await withDraft(t);
    t.station.setChoice.mockImplementationOnce(async () => {
      throw Object.assign(new Error("refused"), {
        code: "stale_write",
        state: t.station.snapshot(),
      });
    });
    expect(await save(t)).toEqual({ ok: false, errorCode: "stale_write" });
    t.station.recordConfirmation.mockImplementationOnce(async () => {
      throw Object.assign(new Error("refused"), {
        code: "local_cli_preference_disabled",
      });
    });
    expect(await confirmed(t)).toEqual({
      ok: false,
      errorCode: "local_cli_preference_disabled",
    });
    expect(t.fake.called("applyTask")).toEqual([]);
  });

  it("a write the station does not answer in time is followed by a read before anything else of the scope is sent", async () => {
    const t = lanes();
    await t.settle();
    t.station.setChoice.mockImplementationOnce(async () => {
      throw Object.assign(new Error("timeout"), { code: "station_unavailable" });
    });
    const order: string[] = [];
    t.station.state.mockImplementation(async () => {
      order.push("read");
      return t.station.snapshot();
    });
    t.station.clearChoice.mockImplementationOnce(async () => {
      order.push("forget");
      return t.station.snapshot();
    });
    const saved = save(t);
    const forgot = t.service.provider.clearLocalCliChoice(A);
    expect(await saved).toEqual({ ok: false, errorCode: "station_unavailable" });
    await forgot;
    expect(order).toEqual(["read", "forget"]);
  });

  it("at most eight requests of a scope wait for the station; another is refused at once", async () => {
    const t = lanes();
    await t.settle();
    const stuck = later<undefined>();
    t.station.clearChoice.mockImplementation(async () => {
      await stuck.promise;
      return t.station.snapshot();
    });
    const sent = Array.from({ length: 9 }, () =>
      t.service.provider.clearLocalCliChoice(A)
    );
    expect(await t.service.provider.clearLocalCliChoice(A)).toEqual({
      ok: false,
      errorCode: "busy",
    });
    stuck.resolve(undefined);
    expect(await Promise.all(sent)).toEqual(
      Array.from({ length: 9 }, () => ({ ok: true }))
    );
  });
});

describe("Astra 2b R3: a request goes out only while what it stands for stands; grants name the revision seen when made", () => {
  const A = {
    workspaceId: "ws-1",
    deviceId: "dev-1",
    userId: "user-ada",
    scopeEpoch: 1,
  };
  const API = "/Users/ada/src/api";

  /** A read of the scope held at the station: everything after it waits its turn. */
  function holdRead(t: ReturnType<typeof lanes>) {
    const reading = later<undefined>();
    t.station.state.mockImplementationOnce(async () => {
      await reading.promise;
      return t.station.snapshot();
    });
    return reading;
  }

  it("a dialog's Run whose draft left the preview before its Save's turn came sends no Save and remembers nothing", async () => {
    const t = lanes();
    await withDraft(t);
    const reading = holdRead(t);
    const refreshed = t.service.provider.refreshLocalRun(A);
    const ran = t.service.provider.runOnThisMac({
      ...A,
      draftId: "draft-1",
      draftRev: 1,
      runtime: "claude",
      targetDir: API,
      mode: "confirmed",
      revision: t.localRun().revision!,
    });
    await withDraft(t, "draft-b");
    reading.resolve(undefined);
    await refreshed;
    expect(await ran).toEqual({ ok: false, errorCode: "aborted" });
    expect(t.station.setChoice).not.toHaveBeenCalled();
    expect(t.station.recordConfirmation).not.toHaveBeenCalled();
    expect(t.station.held).toBeUndefined();
    expect(t.fake.called("applyTask")).toEqual([]);
  });

  it("a run without a dialog whose entry ended before its turn came sends no confirmation", async () => {
    const t = lanes({ devices: { "ws-1": "dev-1", "ws-2": "dev-2" } });
    t.station.held = { runtime: "claude", target_dir: API };
    await withDraft(t);
    const reading = holdRead(t);
    const refreshed = t.service.provider.refreshLocalRun(A);
    const ran = t.service.provider.runOnThisMac({
      ...A,
      draftId: "draft-1",
      draftRev: 1,
      runtime: "claude",
      targetDir: API,
      mode: "remembered",
    });
    t.service.setAuthorization({ sessionId: "session-1", workspaceId: "ws-2" });
    reading.resolve(undefined);
    await refreshed;
    expect((await ran).ok).toBe(false);
    expect(t.station.recordConfirmation).not.toHaveBeenCalled();
  });

  it("a Forget and a switch turned off are sent whatever came before them in the queue", async () => {
    const t = lanes();
    t.station.held = { runtime: "claude", target_dir: API };
    await t.settle();
    const reading = holdRead(t);
    const refreshed = t.service.provider.refreshLocalRun(A);
    const forgot = t.service.provider.clearLocalCliChoice(A);
    const off = t.service.provider.setLocalCliPreference({
      ...A,
      runtime: "claude",
      enabled: false,
    });
    reading.resolve(undefined);
    await refreshed;
    expect(await forgot).toEqual({ ok: true });
    expect(await off).toEqual({ ok: true });
    expect(t.station.held).toBeUndefined();
    expect(t.localRun().preferences?.find((p) => p.runtime === "claude")?.enabled).toBe(
      false
    );
  });

  // A grant names the station's revision of the snapshot the window drew it in, and Main passes it on as it is: so of two
  // grants pressed in one snapshot, the second is refused once, even when it reaches Main after the first one's answer.
  it("Astra R4 #1 two switches turned on in one snapshot: the second, reaching Main after the first's answer, is refused and changes nothing; pressed again, it turns on", async () => {
    const t = lanes();
    await t.settle();
    const enabled = (runtime: LocalCliRuntime) =>
      t.localRun().preferences?.find((p) => p.runtime === runtime)?.enabled ?? false;
    for (const runtime of ["claude", "codex"] as const)
      expect(
        await t.service.provider.setLocalCliPreference({
          ...A,
          runtime,
          enabled: false,
        })
      ).toEqual({ ok: true });
    // The snapshot both switches are drawn in.
    const drawn = t.localRun().revision!;
    const on = (runtime: LocalCliRuntime, revision: number) =>
      t.service.provider.setLocalCliPreference({
        ...A,
        runtime,
        enabled: true,
        revision,
      });
    expect(await on("claude", drawn)).toEqual({ ok: true });
    expect(t.localRun().revision).toBe(drawn + 1);
    // The second press of that same snapshot reaches Main only now.
    expect(await on("codex", drawn)).toEqual({ ok: false, errorCode: "stale_write" });
    expect(t.station.setPreference).toHaveBeenLastCalledWith(
      expect.objectContaining({ runtime: "codex", enabled: true, revision: drawn }),
      expect.anything()
    );
    expect(t.localRun().revision).toBe(drawn + 1);
    expect(enabled("claude")).toBe(true);
    expect(enabled("codex")).toBe(false);
    // Pressed again, in the snapshot now drawn, it holds.
    expect(await on("codex", t.localRun().revision!)).toEqual({ ok: true });
    expect(enabled("codex")).toBe(true);
  });

  it("Astra R4 #2 a Save drawn before a Forget that went through is refused when it reaches Main after it, and nothing is remembered; Saved again, it holds", async () => {
    const t = lanes();
    await t.settle();
    // The Save as the form was drawn, with the snapshot's revision.
    const drawn = t.localRun().revision!;
    const saveAt = (revision: number) =>
      t.service.provider.saveLocalCliChoice({
        ...A,
        runtime: "claude",
        targetDir: API,
        revision,
      });
    // Forget, from another control, goes through first.
    expect(await t.service.provider.clearLocalCliChoice(A)).toEqual({ ok: true });
    expect(t.localRun().revision).toBe(drawn + 1);
    expect(await saveAt(drawn)).toEqual({ ok: false, errorCode: "stale_write" });
    expect(t.station.setChoice).toHaveBeenCalledWith(
      expect.objectContaining({ revision: drawn }),
      expect.anything()
    );
    expect(t.station.held).toBeUndefined();
    expect(t.localRun().choice).toBeNull();
    // Saved again, in the snapshot now drawn, it holds.
    expect(await saveAt(t.localRun().revision!)).toEqual({ ok: true });
    expect(t.station.setChoice).toHaveBeenLastCalledWith(
      expect.objectContaining({ revision: drawn + 1 }),
      expect.anything()
    );
    expect(t.localRun().choice).toEqual({ runtime: "claude", targetDir: API });
  });

  it("Astra R2 Blocker 1a: undo_discard forwards draftRev when reopening and rejects mismatched rev", async () => {
    const t = lanes();
    t.fake.queue("undoDiscard", ok(null));
    t.fake.queue(
      "preview",
      ok(draft(t.clock.now(), { draftId: "draft-1", draftRev: 9 }))
    );
    await t.service.onProposalAction({
      type: "proposalAction",
      action: "undo_discard",
      draftId: "draft-1",
      draftRev: 2,
      rowGeneration: 4,
    });
    expect(t.fake.called("preview")[0]!.args).toEqual(["ws-1", "draft-1", 2]);
    expect(t.service.preview.shown).toBeUndefined();
    expect(t.service.preview.state()).toMatchObject({
      status: "error",
      errorCode: "draft_rev_changed",
    });
  });

  it("same-visit R follow-up: without SSE, fires a single bounded 12s fallback claim and caps at 1 follow-up", async () => {
    const t = lanes();
    const rProp = proposal({
      key: "mail-r-1",
      lane: "R",
      draftId: "draft-r-1",
      draftRev: 1,
    });
    // Initial empty claim before trigger, then anchorTrigger enqueues async R (proposal: null),
    // then single bounded fallback claim at +12s delivers the ready R draft.
    t.fake.queue("claim", triggered(), triggered({ proposal: rProp }));
    t.fake.queue(
      "anchorTrigger",
      triggered({ lane: "R", rootKey: rProp.rootKey, proposal: null })
    );

    t.service.focus(at(1, ISSUE));
    await t.clock.advanceTo(t.clock.now() + IDLE_PAUSE_MS);
    expect(t.fake.called("anchorTrigger")).toHaveLength(1);
    expect(t.fake.called("claim")).toHaveLength(1);
    expect(t.service.shownProposals).toHaveLength(0);

    // Before +12s: no polling timer fires.
    await t.clock.advanceTo(t.clock.now() + SAME_VISIT_FALLBACK_CLAIM_MS - 1_000);
    expect(t.fake.called("claim")).toHaveLength(1);

    // At +12s: single bounded fallback claim delivers the draft.
    await t.clock.advanceTo(t.clock.now() + 1_000);
    expect(t.fake.called("claim")).toHaveLength(2);
    expect(t.service.shownProposals).toHaveLength(1);
    expect(t.service.shownProposals[0]?.draftId).toBe("draft-r-1");

    await t.clock.advanceTo(t.clock.now() + 120_000);
    expect(t.fake.called("claim")).toHaveLength(2);

    // When draft never becomes ready, offline fallback stops after 1 attempt (1 initial + 1 fallback = 2).
    const tCap = lanes();
    tCap.fake.queue("claim", triggered(), triggered(), triggered());
    tCap.fake.queue(
      "anchorTrigger",
      triggered({ lane: "R", rootKey: "rk-cap", proposal: null })
    );
    tCap.service.focus(at(1, ISSUE));
    await tCap.clock.advanceTo(tCap.clock.now() + IDLE_PAUSE_MS);
    await tCap.clock.advanceTo(tCap.clock.now() + 180_000);
    expect(tCap.fake.called("claim")).toHaveLength(2);
  });

  it("same-visit R follow-up: leaving or switching window immediately cancels follow-up claims with 0 wrong-window float", async () => {
    const t = lanes();
    t.fake.queue("claim", triggered(), triggered());
    t.fake.queue(
      "anchorTrigger",
      triggered({ lane: "R", rootKey: "rk-leave", proposal: null })
    );

    t.service.focus(at(1, ISSUE));
    await t.clock.advanceTo(t.clock.now() + IDLE_PAUSE_MS);
    expect(t.fake.called("claim")).toHaveLength(1);

    // Switch to another window before fallback claim fires.
    t.service.focus(at(2, null));
    await t.clock.advanceTo(t.clock.now() + 120_000);
    expect(t.fake.called("claim")).toHaveLength(1);
    expect(t.service.shownProposals).toHaveLength(0);

    // Leaving while a follow-up claim is already in flight aborts its AbortSignal immediately.
    const tFlight = lanes();
    tFlight.fake.queue("claim", triggered(), PENDING);
    tFlight.fake.queue(
      "anchorTrigger",
      triggered({ lane: "R", rootKey: "rk-inflight", proposal: null })
    );
    tFlight.service.focus(at(1, ISSUE));
    await tFlight.clock.advanceTo(tFlight.clock.now() + IDLE_PAUSE_MS);
    await tFlight.clock.advanceTo(tFlight.clock.now() + SAME_VISIT_FALLBACK_CLAIM_MS);
    const inFlightClaim = tFlight.fake.called("claim")[1]!;
    expect(inFlightClaim.signal.aborted).toBe(false);
    tFlight.service.focus(at(2, null));
    expect(inFlightClaim.signal.aborted).toBe(true);
    await tFlight.clock.advanceTo(tFlight.clock.now() + 120_000);
    expect(tFlight.fake.called("claim")).toHaveLength(2);
  });

  it("same-visit R follow-up: terminal skippedReason (already_accepted) stops further follow-up claims immediately", async () => {
    const t = lanes();
    t.fake.queue(
      "claim",
      triggered(),
      triggered({ skippedReason: "already_accepted" })
    );
    t.fake.queue(
      "anchorTrigger",
      triggered({ lane: "R", rootKey: "rk-term", proposal: null })
    );
    t.service.focus(at(1, ISSUE));
    await t.clock.advanceTo(t.clock.now() + IDLE_PAUSE_MS);
    await t.clock.advanceTo(t.clock.now() + SAME_VISIT_FALLBACK_CLAIM_MS);
    expect(t.fake.called("claim")).toHaveLength(2);
    await t.clock.advanceTo(t.clock.now() + 120_000);
    expect(t.fake.called("claim")).toHaveLength(2);
  });

  it("same-visit R follow-up: privacy veto or authEpoch change immediately cancels follow-up claims", async () => {
    const t = lanes();
    t.fake.queue("claim", triggered());
    t.fake.queue(
      "anchorTrigger",
      triggered({ lane: "R", rootKey: "rk-priv", proposal: null })
    );

    t.service.focus(at(1, ISSUE));
    await t.clock.advanceTo(t.clock.now() + IDLE_PAUSE_MS);
    expect(t.fake.called("claim")).toHaveLength(1);

    t.service.privacyVeto();
    await t.clock.advanceTo(t.clock.now() + 120_000);
    expect(t.fake.called("claim")).toHaveLength(1);

    // Auth epoch change also cancels follow-up.
    const t2 = lanes();
    t2.fake.queue("claim", triggered());
    t2.fake.queue(
      "anchorTrigger",
      triggered({ lane: "R", rootKey: "rk-auth", proposal: null })
    );
    t2.service.focus(at(1, ISSUE));
    await t2.clock.advanceTo(t2.clock.now() + IDLE_PAUSE_MS);
    expect(t2.fake.called("claim")).toHaveLength(1);

    t2.service.setAuthorization({ sessionId: "session-2", workspaceId: "ws-1" });
    await t2.clock.advanceTo(t2.clock.now() + 120_000);
    expect(t2.fake.called("claim")).toHaveLength(1);
  });

  it("same-visit R follow-up: skippedReason abstain or lane T schedules no follow-up claim", async () => {
    const t1 = lanes();
    t1.fake.queue("claim", triggered());
    t1.fake.queue(
      "anchorTrigger",
      triggered({ skippedReason: "abstain", lane: "R", proposal: null })
    );
    t1.service.focus(at(1, ISSUE));
    await t1.clock.advanceTo(t1.clock.now() + IDLE_PAUSE_MS);
    await t1.clock.advanceTo(t1.clock.now() + 120_000);
    expect(t1.fake.called("claim")).toHaveLength(1);

    const t2 = lanes();
    t2.fake.queue("claim", triggered());
    t2.fake.queue(
      "anchorTrigger",
      triggered({ skippedReason: null, lane: "T", proposal: null })
    );
    t2.service.focus(at(1, ISSUE));
    await t2.clock.advanceTo(t2.clock.now() + IDLE_PAUSE_MS);
    await t2.clock.advanceTo(t2.clock.now() + 120_000);
    expect(t2.fake.called("claim")).toHaveLength(1);
  });

  it("same-visit R follow-up (real HTTP): single +12s fallback claim floats once when SSE is unavailable", async () => {
    let claimCount = 0;
    const t = lanes({
      httpTransport: {
        send: async (request) => {
          const url = new URL(request.url);
          if (url.pathname.endsWith("/events")) {
            return json(503, { error: "sse_unavailable" });
          }
          if (url.pathname.endsWith("/anchor-trigger")) {
            return json(200, {
              ok: true,
              skipped_reason: null,
              lane: "R",
              root_key: "github:acme/api#7",
              claimed: false,
              proposal: null,
            });
          }
          if (url.pathname.endsWith("/proposals/claim")) {
            claimCount++;
            if (claimCount === 1) {
              return json(200, {
                ok: false,
                skipped_reason: "abstain",
                claimed: false,
                proposal: null,
              });
            }
            return json(200, {
              ok: true,
              skipped_reason: null,
              claimed: true,
              proposal: {
                key: "mail-http-r",
                lane: "R",
                root_key: "github:acme/api#7",
                intent_epoch: "ie-1",
                draft_id: "draft-http-r",
                draft_rev: 1,
                title: "Draft PRD",
                expires_at_ms: t.clock.now() + 60_000,
              },
            });
          }
          return json(404, { error: "not_found" });
        },
      },
    });
    t.service.focus(at(1, ISSUE));
    await t.clock.advanceTo(t.clock.now() + IDLE_PAUSE_MS);
    expect(claimCount).toBe(1);
    expect(t.service.shownProposals).toHaveLength(0);

    // +12s single bounded fallback claim delivers the draft once.
    await t.clock.advanceTo(t.clock.now() + SAME_VISIT_FALLBACK_CLAIM_MS);
    expect(claimCount).toBe(2);
    expect(t.service.shownProposals).toHaveLength(1);
    expect(t.service.shownProposals[0]?.draftId).toBe("draft-http-r");

    await t.clock.advanceTo(t.clock.now() + 120_000);
    expect(claimCount).toBe(2);
  });

  it("same-visit R follow-up: arbiter suppression skips +12s fallback claim without HTTP call", async () => {
    const t = lanes();
    const rProp = proposal({
      key: "mail-r-arb",
      lane: "R",
      draftId: "draft-r-arb",
      draftRev: 1,
    });
    t.fake.queue("claim", triggered(), triggered({ proposal: rProp }));
    t.fake.queue(
      "anchorTrigger",
      triggered({ lane: "R", rootKey: rProp.rootKey, proposal: null })
    );
    t.service.focus(at(1, ISSUE));
    await t.clock.advanceTo(t.clock.now() + IDLE_PAUSE_MS);
    expect(t.fake.called("claim")).toHaveLength(1);

    t.arbiter.setExplicit("settings_preview", true);
    await t.clock.advanceTo(t.clock.now() + SAME_VISIT_FALLBACK_CLAIM_MS);
    // Suppressed at +12s: 0 follow-up HTTP claim sent.
    expect(t.fake.called("claim")).toHaveLength(1);
    expect(t.service.shownProposals).toHaveLength(0);
  });

  it("same-visit R follow-up: switching to another window with the same URL aborts in-flight claim and stops follow-up", async () => {
    const t = lanes();
    t.fake.queue("claim", triggered(), PENDING);
    t.fake.queue(
      "anchorTrigger",
      triggered({ lane: "R", rootKey: "rk-same-url", proposal: null }),
      triggered()
    );
    t.service.focus(at(1, ISSUE));
    await t.clock.advanceTo(t.clock.now() + IDLE_PAUSE_MS);
    await t.clock.advanceTo(t.clock.now() + SAME_VISIT_FALLBACK_CLAIM_MS);
    const inFlight = t.fake.called("claim")[1]!;
    expect(inFlight.signal.aborted).toBe(false);

    // Switch to window 2 showing the exact same ISSUE URL.
    t.service.focus(at(2, ISSUE));
    expect(inFlight.signal.aborted).toBe(true);
    // Before window 2's own idle pause (15s), no further follow-up claims fire and nothing floats.
    await t.clock.advanceTo(t.clock.now() + IDLE_PAUSE_MS - 1_000);
    expect(t.fake.called("claim")).toHaveLength(2);
    expect(t.service.shownProposals).toHaveLength(0);
  });

  it("local writing: Apple Notes 2s pause triggers desktop_note with redacted text and claims R float", async () => {
    const t = lanes();
    const noteProposal = proposal({
      key: "mail-note-1",
      lane: "R",
      draftId: "draft-note-1",
      draftRev: 1,
      sourceKind: "desktop_note",
      title: "Checkout PRD",
    });
    t.fake.queue(
      "anchorTrigger",
      triggered({ lane: "R", rootKey: noteProposal.rootKey, proposal: null })
    );
    t.fake.queue("claim", triggered({ proposal: noteProposal }));

    const baseObs = {
      windowId: 77,
      url: null,
      frame: { x: 10, y: 20, width: 600, height: 500 },
      localWriting: {
        bundleId: "com.apple.Notes",
        appName: "Notes",
        title: "Q3 Checkout",
        text: "想做一个结算页 PRD 方案，先写草稿",
        elementHash: 901,
      },
    };

    t.service.focus(baseObs);
    await t.clock.advanceTo(t.clock.now() + 1_500);
    expect(t.fake.called("anchorTrigger")).toHaveLength(0);

    // Continued typing resets the 2s debounce timer; include secret token to verify redaction.
    t.service.focus({
      ...baseObs,
      localWriting: {
        ...baseObs.localWriting,
        text: "想做一个结算页 PRD 方案，token sk-1234567890abcdefghij\u0000 走自动化",
      },
    });
    await t.clock.advanceTo(t.clock.now() + 1_500);
    expect(t.fake.called("anchorTrigger")).toHaveLength(0);

    await t.clock.advanceTo(t.clock.now() + 500);
    const triggers = t.fake.called("anchorTrigger");
    expect(triggers).toHaveLength(1);
    const req = triggers[0]!.args[0] as {
      anchor_type: string;
      anchor_key: string;
      breakpoint_kind: string;
      local_writing?: { app_name: string; title?: string; text: string };
    };
    expect(req.anchor_type).toBe("desktop_note");
    expect(req.anchor_key).toMatch(/^desktop_note:[0-9a-f]{32}$/);
    expect(req.breakpoint_kind).toBe("idle_pause");
    expect(req.local_writing?.app_name).toBe("Notes");
    expect(req.local_writing?.title).toBe("Q3 Checkout");
    expect(req.local_writing?.text).not.toContain("sk-1234567890abcdefghij");
    expect(req.local_writing?.text).not.toContain("\u0000");

    // Same-visit fallback claim fires at +12s and shows the proposal float.
    await t.clock.advanceTo(t.clock.now() + SAME_VISIT_FALLBACK_CLAIM_MS);
    expect(t.service.shownProposals).toHaveLength(1);
    expect(t.service.shownProposals[0]?.subtitle).toBe("PRD draft from your note");

    // B1: desktop_note must never enter CompanionHistory for subsequent GitHub/note triggers.
    t.fake.queue("anchorTrigger", triggered());
    await t.leave(ISSUE);
    const ghReq = t.fake.called("anchorTrigger").at(-1)!.args[0] as {
      companion_anchors?: Array<{ anchor_type: string }>;
    };
    expect(
      (ghReq.companion_anchors ?? []).some((c) => c.anchor_type === "desktop_note")
    ).toBe(false);
  });

  it("local writing: matches 想开发/开发一个/写一个 phrasing in Apple Notes", async () => {
    const t = lanes();
    t.fake.queue("anchorTrigger", triggered({ lane: "R", proposal: null }));
    t.service.focus({
      windowId: 79,
      url: null,
      frame: { x: 0, y: 38, width: 1000, height: 800 },
      localWriting: {
        bundleId: "com.apple.Notes",
        appName: "Notes",
        title: "App Idea",
        text: "我想开发一个 app，这个 app 是做抽卡的。",
        elementHash: 902,
      },
    });
    await t.clock.advanceTo(t.clock.now() + 2_000);
    expect(t.fake.called("anchorTrigger")).toHaveLength(1);

    // Without a domain keyword, casual "写一个" phrasing must not trigger desktop_note.
    t.service.focus({
      windowId: 80,
      url: null,
      frame: { x: 0, y: 38, width: 1000, height: 800 },
      localWriting: {
        bundleId: "com.apple.Notes",
        appName: "Notes",
        title: "Reply",
        text: "帮我写一个回复给同事吧，谢谢啦",
        elementHash: 903,
      },
    });
    await t.clock.advanceTo(t.clock.now() + 2_000);
    expect(t.fake.called("anchorTrigger")).toHaveLength(1);
  });

  it("local writing: IME/sidebar localWriting:null in same window keeps R follow-up and shown float alive until window switch", async () => {
    const t = lanes();
    const noteProposal = proposal({
      key: "mail-note-ime",
      lane: "R",
      draftId: "draft-note-ime",
      draftRev: 1,
      sourceKind: "desktop_note",
      title: "OCR Flow PRD",
    });
    t.fake.queue(
      "anchorTrigger",
      triggered({ lane: "R", rootKey: noteProposal.rootKey, proposal: null })
    );
    t.fake.queue("claim", triggered({ proposal: noteProposal }));

    t.service.focus({
      windowId: 88,
      url: null,
      frame: { x: 10, y: 20, width: 600, height: 500 },
      localWriting: {
        bundleId: "com.apple.Notes",
        appName: "Notes",
        title: "OCR Flow",
        text: "我想做一个支持截图 OCR 匹配的产品功能原型，支持取消订单流程",
        elementHash: 11,
      },
    });
    await t.clock.advanceTo(t.clock.now() + 2_000);
    expect(t.fake.called("anchorTrigger")).toHaveLength(1);

    // Same window reports localWriting: null (e.g. IME composing or sidebar click): must not cancel claim.
    t.service.focus({
      windowId: 88,
      url: null,
      frame: { x: 10, y: 20, width: 600, height: 500 },
      localWriting: null,
    });
    await t.clock.advanceTo(t.clock.now() + SAME_VISIT_FALLBACK_CLAIM_MS);
    expect(t.service.shownProposals).toHaveLength(1);

    // Another localWriting: null in the same window keeps the shown R float up.
    t.service.focus({
      windowId: 88,
      url: null,
      frame: { x: 10, y: 20, width: 600, height: 500 },
      localWriting: null,
    });
    expect(t.service.shownProposals).toHaveLength(1);

    // Switching to another window dismisses the R float.
    t.service.focus({
      windowId: 99,
      url: null,
      frame: { x: 10, y: 20, width: 600, height: 500 },
      localWriting: null,
    });
    expect(t.service.shownProposals).toHaveLength(0);
  });

  it("local writing: excludes IDEs, terminals, chat, browsers, everyday personal notes, and writing refusals", async () => {
    const t = lanes();
    const cases = [
      { bundleId: "com.microsoft.VSCode", text: "PRD: local writing draft flow" },
      {
        bundleId: "com.todesktop.230313mzl4w4u92",
        text: "PRD: local writing draft flow",
      },
      { bundleId: "com.jetbrains.intellij", text: "PRD: local writing draft flow" },
      { bundleId: "com.apple.Terminal", text: "PRD: local writing draft flow" },
      { bundleId: "com.googlecode.iterm2", text: "PRD: local writing draft flow" },
      { bundleId: "com.tencent.xinWeChat", text: "PRD: local writing draft flow" },
      { bundleId: "com.google.Chrome", text: "PRD: local writing draft flow" },
      { bundleId: "com.apple.Notes", text: "今天中午吃什么呀，随便聊聊" },
      { bundleId: "com.apple.Notes", text: "I plan to call the dentist tomorrow" },
      { bundleId: "com.apple.Notes", text: "I want to build a wooden bookshelf" },
      {
        bundleId: "com.apple.Notes",
        text: "I plan to book a doctor appointment tomorrow",
      },
      { bundleId: "com.apple.Notes", text: "晚饭打算做红烧排骨和清炒时蔬" },
      { bundleId: "com.apple.Notes", text: "周末去京都旅游方案和酒店预算" },
      { bundleId: "com.apple.Notes", text: "今年个人存钱规划：每月存五千" },
      { bundleId: "com.apple.Notes", text: "别自动起草这个 PRD 方案，先留着" },
      { bundleId: "com.apple.Notes", text: "写个 PRD" },
    ];
    for (let i = 0; i < cases.length; i++) {
      const c = cases[i]!;
      t.service.focus({
        windowId: 200 + i,
        url: null,
        frame: { x: 0, y: 0, width: 500, height: 400 },
        localWriting: {
          bundleId: c.bundleId,
          appName: "App",
          title: `Win ${i}`,
          text: c.text,
          elementHash: i,
        },
      });
      await t.clock.advanceTo(t.clock.now() + 2_500);
    }
    expect(t.fake.called("anchorTrigger")).toHaveLength(0);
  });

  it("local writing: enforces 5-minute per-window cooldown (even across title edits) and 6/day cap", async () => {
    const t = lanes();
    for (let i = 0; i < 8; i++) t.fake.queue("anchorTrigger", triggered());

    // Same window second edit (even with changed title) inside 5m cooldown does not trigger again.
    const emit = async (win: number, title: string, text: string) => {
      t.service.focus({
        windowId: win,
        url: null,
        frame: { x: 0, y: 0, width: 500, height: 400 },
        localWriting: {
          bundleId: "md.obsidian",
          appName: "Obsidian",
          title,
          text,
          elementHash: win,
        },
      });
      await t.clock.advanceTo(t.clock.now() + 2_100);
    };

    await emit(1, "Note 1", "PRD: local writing draft flow v1");
    expect(t.fake.called("anchorTrigger")).toHaveLength(1);
    await emit(1, "Note 2", "PRD: local writing draft flow v2");
    expect(t.fake.called("anchorTrigger")).toHaveLength(1);

    // 5 more distinct notes reach the 6/day cap; the 7th is blocked until next day.
    for (let i = 2; i <= 7; i++) {
      await emit(i, `Note ${i}`, `PRD: local writing draft flow #${i}`);
    }
    expect(t.fake.called("anchorTrigger")).toHaveLength(6);

    // Next day resets daily cap.
    await t.clock.advanceTo(t.clock.now() + 24 * 60 * 60 * 1000);
    await emit(8, "Note 8", "PRD: local writing draft flow #8");
    expect(t.fake.called("anchorTrigger")).toHaveLength(7);
  });

  it("clears primaryActionLabel on terminal apply failures and keeps it on transient failures", async () => {
    for (const [errorCode, expectedLabel] of [
      ["source_revoked", ""],
      ["source_closed", ""],
      ["network", "Create task"],
      ["permission_unverifiable", "Create task"],
    ] as const) {
      const t = lanes();
      t.fake.queue(
        "anchorTrigger",
        triggered({ proposal: proposal({ key: `t-${errorCode}` }) })
      );
      await t.leave(ISSUE);
      t.fake.queue("applyTask", refused(409, errorCode));
      await t.service.onProposalAction({
        type: "proposalAction",
        action: "apply",
        itemId: `t-${errorCode}#0`,
      });
      const shown = t.slot()?.items.find((item) => item.mailKey === `t-${errorCode}`);
      expect(shown?.state).toBe("failed");
      expect(shown?.primaryActionLabel).toBe(expectedLabel);
    }
  });

  it("propagates artifactKind to float items and formats image/demo subtitles", async () => {
    for (const [artifactKind, expectedSubtitle] of [
      ["prd", "PRD draft from Slack thread"],
      ["image", "Image draft from Slack thread"],
      ["demo", "Interactive demo from Slack thread"],
    ] as const) {
      const t = lanes();
      t.fake.queue(
        "claim",
        triggered({
          proposal: proposal({
            key: `r-${artifactKind}`,
            lane: "R",
            draftId: `draft-${artifactKind}`,
            draftRev: 1,
            sourceKind: "slack",
            artifactKind,
          }),
        })
      );
      await t.pause(ISSUE);
      const shown = t.slot()?.items[0];
      expect(shown?.artifactKind).toBe(artifactKind);
      expect(shown?.subtitle).toBe(expectedSubtitle);
    }
  });

  it("classifyLocalWritingIntent classifies all 5 intents, honors refusal, byte floor, and selectionMode prose rules", () => {
    expect(classifyLocalWritingIntent("对比方案 A vs 方案 B 的优缺点")).toBe(
      "comparison"
    );
    expect(classifyLocalWritingIntent("Compare Postgres vs SQLite trade-offs")).toBe(
      "comparison"
    );
    expect(
      classifyLocalWritingIntent("帮我总结一下今天的会议纪要和 Action Items")
    ).toBe("summary");
    expect(
      classifyLocalWritingIntent("Please summarize the key takeaways from this meeting")
    ).toBe("summary");
    expect(classifyLocalWritingIntent("帮我回复这封客户邮件，说明延期原因")).toBe(
      "reply_draft"
    );
    expect(
      classifyLocalWritingIntent("Draft an email to respond to the vendor quote")
    ).toBe("reply_draft");
    expect(classifyLocalWritingIntent("画一个登录页的交互稿和低保真原型")).toBe(
      "prototype"
    );
    expect(
      classifyLocalWritingIntent("Build an interactive demo mockup for onboarding")
    ).toBe("prototype");
    expect(classifyLocalWritingIntent("写一份结算页的需求文档 PRD")).toBe("prd");

    // Refusal overrides any intent.
    expect(classifyLocalWritingIntent("不要自动起草这个 PRD 方案")).toBeNull();
    expect(classifyLocalWritingIntent("do not draft a comparison for this")).toBeNull();
    // Byte floor (< 12 UTF-8 bytes).
    expect(classifyLocalWritingIntent("PRD")).toBeNull();
    expect(classifyLocalWritingIntent("vs")).toBeNull();

    // selectionMode substantive prose (>= 180 bytes, multi-sentence) without explicit keywords gets summary fallback;
    // multi-line greeting/question (>= 90 bytes) gets reply_draft; short prose (< 180 bytes) without question/table stays null.
    expect(
      classifyLocalWritingIntent(
        "The quarterly rollout moved our migration window to Friday evening after staging checks finished cleanly. Engineering will monitor error budgets over the weekend and notify stakeholders if any latency regression appears.",
        { selectionMode: true }
      )
    ).toBe("summary");
    expect(
      classifyLocalWritingIntent(
        "Hi team,\nCould we move the release review to Thursday morning so everyone on the platform squad can join?",
        { selectionMode: true }
      )
    ).toBe("reply_draft");
    // Code snippets and short words must not trigger in selectionMode.
    expect(
      classifyLocalWritingIntent(
        "export function computeTotal(items: number[]) {\n  return items.reduce((a, b) => a + b, 0);\n}",
        { selectionMode: true }
      )
    ).toBeNull();
    expect(
      classifyLocalWritingIntent("short selection", { selectionMode: true })
    ).toBeNull();
  });

  it("allowlisted browser document workspace supports selection_pause (1.5s), local_writing on notion anchor, same-visit delivery, and selectionBounds passthrough", async () => {
    const t = lanes();
    const notionUrl = "https://www.notion.so/Q3-Spec-0123456789abcdef0123456789abcdef";
    const notionKey = "notion:0123456789abcdef0123456789abcdef";
    const selRect = { x: 140, y: 260, width: 320, height: 28 };
    const docProp = proposal({
      key: "mail-notion-1",
      lane: "R",
      rootKey: notionKey,
      draftId: "draft-notion-1",
      draftRev: 1,
      sourceKind: "notion",
      title: "Option A vs B",
    });
    t.fake.queue(
      "anchorTrigger",
      triggered({ lane: "R", rootKey: notionKey, proposal: null })
    );
    t.fake.queue("claim", triggered({ proposal: docProp }));

    t.service.focus({
      windowId: 501,
      url: notionUrl,
      pageOrigin: "https://www.notion.so",
      frame: { x: 0, y: 25, width: 1200, height: 800 },
      selectionBounds: selRect,
      localWriting: {
        bundleId: "com.google.Chrome",
        appName: "Google Chrome",
        title: "Q3 Spec",
        text: "对比方案 A vs 方案 B 的延迟和成本",
        elementHash: 33,
        selectionMode: true,
      },
    });
    await t.clock.advanceTo(t.clock.now() + SELECTION_PAUSE_MS - 100);
    expect(t.fake.called("anchorTrigger")).toHaveLength(0);

    await t.clock.advanceTo(t.clock.now() + 100);
    expect(t.fake.called("anchorTrigger")).toHaveLength(1);
    const body = t.fake.called("anchorTrigger")[0]!.args[0] as {
      anchor_type: string;
      anchor_key: string;
      breakpoint_kind: string;
      local_writing?: {
        app_name: string;
        text: string;
        selection_mode?: boolean;
        intent_hint?: string;
      };
    };
    expect(body.anchor_type).toBe("notion");
    expect(body.anchor_key).toBe(notionKey);
    expect(body.breakpoint_kind).toBe("selection_pause");
    expect(body.local_writing?.selection_mode).toBe(true);
    expect(body.local_writing?.intent_hint).toBe("comparison");

    // Even though notion is a documentEdge anchor, local_writing enables same-visit delivery.
    await t.clock.advanceTo(t.clock.now() + SAME_VISIT_FALLBACK_CLAIM_MS);
    expect(t.service.shownProposals).toHaveLength(1);
    expect(t.slot()?.selectionBounds).toEqual(selRect);

    // Non-allowlisted browser host (bank.example.com) remains 100% excluded.
    t.service.focus({
      windowId: 502,
      url: null,
      pageOrigin: "https://bank.example.com",
      frame: { x: 0, y: 25, width: 1200, height: 800 },
      localWriting: {
        bundleId: "com.google.Chrome",
        appName: "Google Chrome",
        title: "Checking",
        text: "对比方案 A vs 方案 B 的利率",
        elementHash: 44,
        selectionMode: true,
      },
    });
    await t.clock.advanceTo(t.clock.now() + 5_000);
    expect(t.fake.called("anchorTrigger")).toHaveLength(1);
  });

  it("SSE draft_ready with rk1:<32hex> root_key triggers zero-wait claim using canonical anchor_type/anchor_key, stops reconnect on 403/not_eligible, and disconnects on privacy veto", async () => {
    const t = lanes();
    const serverRootKey = `rk1:${"a".repeat(32)}`;
    const rProp = proposal({
      key: "mail-sse-1",
      lane: "R",
      rootKey: serverRootKey,
      draftId: "draft-sse-1",
      draftRev: 1,
    });
    t.fake.queue("subscribeEvents", PENDING, PENDING);
    t.fake.queue("claim", triggered(), triggered({ proposal: rProp }));
    t.fake.queue(
      "anchorTrigger",
      triggered({ lane: "R", rootKey: serverRootKey, proposal: null })
    );

    // Focusing starts SSE subscription.
    t.service.focus(at(1, ISSUE));
    const sseCalls = t.fake.called("subscribeEvents");
    expect(sseCalls).toHaveLength(1);
    const sseHandlers = sseCalls[0]!.args[1] as {
      onConnected?: () => void;
      onDraftReady: (ev: {
        workspaceId: string;
        rootKey: string;
        draftId: string;
        draftRev: number;
        title: string;
        expiresAtMs: number;
      }) => void;
    };
    sseHandlers.onConnected?.();

    await t.clock.advanceTo(t.clock.now() + IDLE_PAUSE_MS);
    expect(t.fake.called("claim")).toHaveLength(1);

    // With healthy SSE, advancing 30s fires ZERO polling timers.
    await t.clock.advanceTo(t.clock.now() + 30_000);
    expect(t.fake.called("claim")).toHaveLength(1);

    // Unknown rk1 root_key is silently ignored (never guesses anchor_type from root_key prefix).
    sseHandlers.onDraftReady({
      workspaceId: "ws-1",
      rootKey: `rk1:${"b".repeat(32)}`,
      draftId: "draft-unknown",
      draftRev: 1,
      title: "Unknown",
      expiresAtMs: t.clock.now() + 60_000,
    });
    await t.settle();
    expect(t.fake.called("claim")).toHaveLength(1);

    // Server pushes draft_ready with rk1:<32hex> -> immediate claim with real anchor_type/anchor_key!
    sseHandlers.onDraftReady({
      workspaceId: "ws-1",
      rootKey: serverRootKey,
      draftId: "draft-sse-1",
      draftRev: 1,
      title: "Draft PRD",
      expiresAtMs: t.clock.now() + 60_000,
    });
    await t.settle();
    expect(t.fake.called("claim")).toHaveLength(2);
    expect(t.fake.called("claim")[1]!.args[0]).toMatchObject({
      anchor_type: "github",
      anchor_key: "github:acme/api/issues/7",
    });
    expect(t.service.shownProposals).toHaveLength(1);
    expect(t.service.shownProposals[0]?.draftId).toBe("draft-sse-1");

    // Transient privacy veto keeps SSE connected (#8363) while gating draft_ready delivery.
    expect(sseCalls[0]!.signal.aborted).toBe(false);
    t.service.privacyVeto();
    expect(sseCalls[0]!.signal.aborted).toBe(false);
    sseHandlers.onDraftReady({
      workspaceId: "ws-1",
      rootKey: serverRootKey,
      draftId: "draft-sse-2",
      draftRev: 2,
      title: "Blocked During Veto",
      expiresAtMs: t.clock.now() + 60_000,
    });
    await t.settle();
    expect(t.fake.called("claim")).toHaveLength(2);

    // B1: 403 / proactivity_unavailable latches sseRefused so repeated focus() calls never storm /events,
    // and setEligibility() resets the latch.
    const t403 = lanes();
    t403.fake.queue(
      "subscribeEvents",
      refused(403, "proactivity_unavailable"),
      PENDING
    );
    t403.service.focus(at(1, ISSUE));
    await t403.settle();
    expect(t403.fake.called("subscribeEvents")).toHaveLength(1);
    for (let i = 0; i < 5; i++) {
      t403.service.focus(at(1, ISSUE));
      await t403.settle();
    }
    await t403.clock.advanceTo(t403.clock.now() + 120_000);
    expect(t403.fake.called("subscribeEvents")).toHaveLength(1);
    t403.service.setEligibility({ soleMemberPersonal: true, automaticMessages: true });
    await t403.settle();
    expect(t403.fake.called("subscribeEvents")).toHaveLength(2);

    // NB4: immediate 200 close without healthy duration backs off [2s, 5s, 15s, 30s].
    const tBackoff = lanes();
    tBackoff.fake.queue("subscribeEvents", ok(null), ok(null), PENDING);
    tBackoff.service.focus(at(1, ISSUE));
    await tBackoff.settle();
    expect(tBackoff.fake.called("subscribeEvents")).toHaveLength(1);
    await tBackoff.clock.advanceTo(tBackoff.clock.now() + 1_900);
    expect(tBackoff.fake.called("subscribeEvents")).toHaveLength(1);
    await tBackoff.clock.advanceTo(tBackoff.clock.now() + 100);
    expect(tBackoff.fake.called("subscribeEvents")).toHaveLength(2);
    await tBackoff.clock.advanceTo(tBackoff.clock.now() + 4_900);
    expect(tBackoff.fake.called("subscribeEvents")).toHaveLength(2);
    await tBackoff.clock.advanceTo(tBackoff.clock.now() + 100);
    expect(tBackoff.fake.called("subscribeEvents")).toHaveLength(3);

    // P0 regression: duplicate draft_ready while first follow-up claim() is in-flight must NOT abort it.
    const tDup = lanes();
    const dupRootKey = `rk1:${"c".repeat(32)}`;
    const dupProp = proposal({
      key: "mail-sse-dup",
      lane: "R",
      rootKey: dupRootKey,
      draftId: "draft-sse-dup",
      draftRev: 1,
    });
    tDup.fake.queue("subscribeEvents", PENDING);
    tDup.fake.queue("claim", triggered(), PENDING);
    tDup.fake.queue(
      "anchorTrigger",
      triggered({ lane: "R", rootKey: dupRootKey, proposal: null })
    );
    tDup.service.focus(at(1, ISSUE));
    await tDup.settle();
    const dupSseHandlers = tDup.fake.called("subscribeEvents")[0]!.args[1] as {
      onConnected?: () => void;
      onDraftReady: (ev: {
        workspaceId: string;
        rootKey: string;
        draftId: string;
        draftRev: number;
        title: string;
        expiresAtMs: number;
      }) => void;
    };
    dupSseHandlers.onConnected?.();
    await tDup.clock.advanceTo(tDup.clock.now() + IDLE_PAUSE_MS);
    expect(tDup.fake.called("claim")).toHaveLength(1);

    const dupEv = {
      workspaceId: "ws-1",
      rootKey: dupRootKey,
      draftId: "draft-sse-dup",
      draftRev: 1,
      title: "Draft PRD",
      expiresAtMs: tDup.clock.now() + 60_000,
    };
    dupSseHandlers.onDraftReady(dupEv);
    await tDup.settle();
    expect(tDup.fake.called("claim")).toHaveLength(2);
    const pendingClaim = tDup.fake.called("claim")[1]!;
    expect(pendingClaim.signal.aborted).toBe(false);

    // Second draft_ready arrives while first follow-up claim is still pending -> no abort, no extra claim.
    dupSseHandlers.onDraftReady({ ...dupEv, draftRev: 2 });
    await tDup.settle();
    expect(tDup.fake.called("claim")).toHaveLength(2);
    expect(pendingClaim.signal.aborted).toBe(false);

    // Resolving the first in-flight claim shows the proposal once.
    pendingClaim.answer(triggered({ proposal: dupProp }));
    await tDup.settle();
    expect(tDup.service.shownProposals).toHaveLength(1);
    expect(tDup.service.shownProposals[0]?.draftId).toBe("draft-sse-dup");

    // NB #1: non-followUp SSE draft_ready deduplicates by draftId:draftRev and is not blocked by 60s idle #claimed cooldown.
    const tLate = lanes();
    const lateRootKey = `rk1:${"d".repeat(32)}`;
    const lateProp = proposal({
      key: "mail-sse-late",
      lane: "R",
      rootKey: lateRootKey,
      draftId: "draft-sse-late",
      draftRev: 1,
    });
    // SSE initially offline -> idle claim consumes 60s #claimed cooldown, +12s fallback runs empty -> followUp cleared.
    tLate.fake.queue("subscribeEvents", refused(503, "unavailable"), PENDING);
    tLate.fake.queue(
      "claim",
      triggered(),
      triggered({ proposal: null }),
      triggered({ proposal: lateProp })
    );
    tLate.fake.queue(
      "anchorTrigger",
      triggered({ lane: "R", rootKey: lateRootKey, proposal: null })
    );
    tLate.service.focus(at(1, ISSUE));
    await tLate.settle();
    await tLate.clock.advanceTo(tLate.clock.now() + IDLE_PAUSE_MS);
    expect(tLate.fake.called("claim")).toHaveLength(1);
    await tLate.clock.advanceTo(tLate.clock.now() + SAME_VISIT_FALLBACK_CLAIM_MS);
    expect(tLate.fake.called("claim")).toHaveLength(2);
    expect(tLate.service.shownProposals).toHaveLength(0);

    // SSE reconnects within 60s and pushes draft_ready -> non-followUp path still claims despite idle #claimed cooldown.
    const lateSse = tLate.fake.called("subscribeEvents")[1]!.args[1] as {
      onConnected?: () => void;
      onDraftReady: (ev: {
        workspaceId: string;
        rootKey: string;
        draftId: string;
        draftRev: number;
        title: string;
        expiresAtMs: number;
      }) => void;
    };
    lateSse.onConnected?.();
    const lateEv = {
      workspaceId: "ws-1",
      rootKey: lateRootKey,
      draftId: "draft-sse-late",
      draftRev: 1,
      title: "Late Draft",
      expiresAtMs: tLate.clock.now() + 60_000,
    };
    lateSse.onDraftReady(lateEv);
    await tLate.settle();
    expect(tLate.fake.called("claim")).toHaveLength(3);
    expect(tLate.service.shownProposals).toHaveLength(1);
    expect(tLate.service.shownProposals[0]?.draftId).toBe("draft-sse-late");

    // Duplicate draft_ready for the same draftId:draftRev is ignored.
    lateSse.onDraftReady(lateEv);
    await tLate.settle();
    expect(tLate.fake.called("claim")).toHaveLength(3);
  });
});

async function settleMicrotasks() {
  for (let i = 0; i < 6; i++) await Promise.resolve();
}

function inlineLanes(opts?: {
  writeClipboardText?: (text: string) => Promise<boolean> | boolean;
  pauseAll?: (ms: number) => void;
  isPaused?: (now?: number) => boolean;
  isSiteMuted?: (host: string) => boolean;
  onSiteMutePending?: (host: string) => void;
  confirmSiteMute?: (host: string) => void;
  inlinePreviewTimeoutMs?: number;
  locale?: () => string | undefined;
  subscribeEvents?: FakeProactiveApi["api"]["subscribeEvents"];
}) {
  const clock = new ManualMainClock();
  const fake = new FakeProactiveApi();
  const overlays: Array<{ overlay: ProposalOverlay | null; immediate?: boolean }> = [];
  const previews: Array<{ kind: string; payload?: unknown }> = [];
  const diags: Array<{ event: string; fields: Record<string, unknown> }> = [];
  const openPreviewWindow = vi.fn();
  const api = opts?.subscribeEvents
    ? new Proxy(fake.api, {
        get(target, prop, receiver) {
          if (prop === "subscribeEvents") return opts.subscribeEvents;
          return Reflect.get(target, prop, receiver);
        },
      })
    : fake.api;
  const service = new ProactiveProposalsService({
    clock,
    api,
    overlay: {
      setProposalOverlay: (overlay, options) =>
        overlays.push({ overlay, ...(options?.immediate ? { immediate: true } : {}) }),
      showProposalPreview: (p) => previews.push({ kind: "show", payload: p }),
      updateProposalPreview: (p) => previews.push({ kind: "update", payload: p }),
      collapseProposalPreview: () => previews.push({ kind: "collapse" }),
      proposalCopied: (itemId) => previews.push({ kind: "copied", payload: itemId }),
    },
    arbiter: new ActiveProposalArbiter(),
    deviceId: () => "dev-1",
    userId: () => "user-1",
    fallbackRect: () => ({ x: 100, y: 100, width: 800, height: 600 }),
    publishPreview: () => undefined,
    chooseSavePath: async () => null,
    openExternal: async () => undefined,
    openPreviewWindow,
    station: {
      state: async () => ({ preferences: [], choice: null, revision: 0 }),
      setPreference: async () => ({ preferences: [], choice: null, revision: 0 }),
      setChoice: async () => ({ preferences: [], choice: null, revision: 0 }),
      clearChoice: async () => ({ preferences: [], choice: null, revision: 0 }),
      recordConfirmation: async () => ({ preferences: [], choice: null, revision: 0 }),
    },
    logDiag: (event, fields) => diags.push({ event, fields }),
    ...opts,
  });
  service.setAuthorization({ sessionId: "sess-1", workspaceId: "ws-1" });
  service.setEligibility({ soleMemberPersonal: true, automaticMessages: true });
  service.setFeatureEnabled(true);
  service.sensorRunning(true);
  return {
    clock,
    fake,
    overlays,
    previews,
    diags,
    openPreviewWindow,
    service,
    settle: settleMicrotasks,
  };
}

describe("staging parity: inline preview sheet, pause_30m, mute_site, copiedSelection, readonlyWebArea, and quota refunds", () => {
  it("inline preview: streams, redacts body, auto-locks on REQ-R-01 validUntilMs expiry, steers, gates copy_draft receipt, and creates task", async () => {
    let clipboardOk = true;
    const copiedTexts: string[] = [];
    const t = inlineLanes({
      locale: () => "en",
      writeClipboardText: async (text) => {
        copiedTexts.push(text);
        return clipboardOk;
      },
    });
    const now = t.clock.now();
    t.fake.queue(
      "claim",
      ok({
        ok: true,
        lane: "R",
        claimed: true,
        skippedReason: null,
        proposal: proposal({
          key: "mail-inline",
          lane: "R",
          draftId: "draft-inline",
          draftRev: null,
          intentOnly: true,
          deliverableFormat: "comparison",
          siteHost: "acme.feishu.cn",
          expiresAtMs: now + 60_000,
        }),
      })
    );
    t.service.focus(at(1, ISSUE));
    await t.clock.advanceTo(t.clock.now() + IDLE_PAUSE_MS);
    await t.settle();
    expect(t.overlays.at(-1)?.overlay?.locale).toBe("en");
    const item = t.service.shownProposals[0]!;
    expect(item.id).toBe("mail-inline#0");

    // Open inline preview -> streams with secret redacted & unlocks until validUntilMs
    const d1 = draft(t.clock.now(), {
      draftId: "draft-inline",
      draftRev: 1,
      bodyMarkdown:
        "Contact lin@example.test with token sk-ant-api03-1234567890abcdef1234567890abcdef",
      validUntilMs: t.clock.now() + 5_000,
    });
    t.fake.queue("streamDraft", ok(d1));
    await t.service.onProposalAction({
      type: "proposalAction",
      action: "preview",
      itemId: item.id,
      mailKey: item.mailKey,
    });
    expect(t.previews[0]?.kind).toBe("show");
    expect(t.previews[1]?.kind).toBe("update");
    const updated = t.previews[1]!.payload as {
      verified: boolean;
      bodyMarkdown: string;
      draftRev: number;
    };
    expect(updated.verified).toBe(true);
    expect(updated.draftRev).toBe(1);
    expect(updated.bodyMarkdown).not.toContain("sk-ant-api03-");

    // copy_draft emits proposalCopied ONLY when clipboard succeeds
    clipboardOk = false;
    await t.service.onProposalAction({
      type: "proposalAction",
      action: "copy_draft",
      itemId: item.id,
      mailKey: item.mailKey,
    });
    expect(t.previews.filter((p) => p.kind === "copied")).toHaveLength(0);

    clipboardOk = true;
    await t.service.onProposalAction({
      type: "proposalAction",
      action: "copy_draft",
      itemId: item.id,
      mailKey: item.mailKey,
    });
    expect(t.previews.filter((p) => p.kind === "copied")).toHaveLength(1);
    expect(copiedTexts.at(-1)).toBe(updated.bodyMarkdown);

    // Steer with retryable error keeps verified=true; steer success updates rev to 2
    t.fake.queue("steerDraft", refused(503, "network", true));
    await t.service.onProposalAction({
      type: "proposalAction",
      action: "steer",
      itemId: item.id,
      mailKey: item.mailKey,
      instruction: "Make it shorter",
    });
    expect(
      (t.previews.at(-1)!.payload as { verified: boolean; steerBusy: boolean }).verified
    ).toBe(true);

    t.fake.queue(
      "steerDraft",
      ok(
        draft(t.clock.now(), {
          draftId: "draft-inline",
          draftRev: 2,
          bodyMarkdown: "# Shorter",
          validUntilMs: t.clock.now() + 3_000,
        })
      )
    );
    await t.service.onProposalAction({
      type: "proposalAction",
      action: "steer",
      itemId: item.id,
      mailKey: item.mailKey,
      instruction: "Make it shorter",
    });
    expect((t.previews.at(-1)!.payload as { draftRev: number }).draftRev).toBe(2);

    // REQ-R-01: advancing past validUntilMs auto-locks verified=false and blocks copy_draft/create_task
    await t.clock.advanceTo(t.clock.now() + 3_000);
    expect((t.previews.at(-1)!.payload as { verified: boolean }).verified).toBe(false);
    await t.service.onProposalAction({
      type: "proposalAction",
      action: "create_task",
      itemId: item.id,
      mailKey: item.mailKey,
    });
    expect(t.fake.called("applyTask")).toHaveLength(0);
    expect(t.diags.some((d) => d.event === "preview_action_locked")).toBe(true);
  });

  it("pause_30m pauses all lanes immediately and mute_site rolls back rows on API failure", async () => {
    let pausedUntil = 0;
    const confirmedMutes: string[] = [];
    const t = inlineLanes({
      pauseAll: (ms) => {
        pausedUntil = t.clock.now() + ms;
      },
      isPaused: (now = t.clock.now()) => now < pausedUntil,
      confirmSiteMute: (host) => confirmedMutes.push(host),
    });

    t.fake.queue(
      "claim",
      ok({
        ok: true,
        lane: "R",
        claimed: true,
        skippedReason: null,
        proposal: proposal({
          key: "mail-mute",
          lane: "R",
          draftId: "draft-mute",
          draftRev: 1,
          siteHost: "acme.feishu.cn",
          expiresAtMs: t.clock.now() + 60_000,
        }),
      })
    );
    t.service.focus(at(1, ISSUE));
    await t.clock.advanceTo(t.clock.now() + IDLE_PAUSE_MS);
    await t.settle();
    expect(t.overlays.at(-1)?.overlay?.canPause).toBe(true);
    const item = t.service.shownProposals[0]!;

    // mute_site fails -> row is optimistically removed while in-flight, then restored on failure
    t.fake.queue("muteScope", refused(500, "internal", true));
    await t.service.onProposalAction({
      type: "proposalAction",
      action: "mute_site",
      itemId: item.id,
      mailKey: item.mailKey,
      siteHost: "acme.feishu.cn",
    });
    expect(confirmedMutes).toEqual([]);
    expect(t.diags.some((d) => d.event === "mute_site_failed")).toBe(true);
    expect(t.service.shownProposals).toHaveLength(1);

    // pause_30m calls pauseAll(PROPOSAL_PAUSE_MS) and hides immediately
    await t.service.onProposalAction({
      type: "proposalAction",
      action: "pause_30m",
      itemId: item.id,
      mailKey: item.mailKey,
    });
    expect(pausedUntil).toBe(t.clock.now() + PROPOSAL_PAUSE_MS);
    expect(t.service.shownProposals).toHaveLength(0);
    expect(t.overlays.at(-1)?.immediate).toBe(true);
  });

  it("tracks copiedSelection, readonlyWebArea incremental typing edits + focusMoved reset, and preserves/refunds daily quota", async () => {
    expect(
      isIncrementalTypingEdit("Drafting a PRD for Q4", "Drafting a PRD for Q4 launch")
    ).toBe(true);
    expect(
      isIncrementalTypingEdit("Updated 2 minutes ago", "Updated 3 minutes ago")
    ).toBe(false);
    expect(
      isIncrementalTypingEdit("Short text here", "Short text here" + "x".repeat(130))
    ).toBe(false);

    const t = inlineLanes();
    const lwBase = {
      windowId: 10,
      url: "https://acme.feishu.cn/docx/doxcn123",
      pageOrigin: "https://acme.feishu.cn",
      frame: { x: 0, y: 0, width: 1000, height: 700 },
      selectionBounds: null,
    };

    // 1. copiedSelection: copying a selection cancels pending trigger and suppresses identical selection until deselected
    t.service.focus({
      ...lwBase,
      localWriting: {
        bundleId: "com.google.Chrome",
        appName: "Chrome",
        title: "Spec",
        text: "对比方案A和方案B的优缺点，整理成表格",
        elementHash: 1,
        selectionMode: true,
      },
    });
    t.service.clipboard();
    await t.clock.advanceTo(t.clock.now() + 3_000);
    expect(t.fake.called("anchorTrigger")).toHaveLength(0);

    // Re-observing identical copied selection still does not trigger
    t.service.focus({
      ...lwBase,
      localWriting: {
        bundleId: "com.google.Chrome",
        appName: "Chrome",
        title: "Spec",
        text: "对比方案A和方案B的优缺点，整理成表格",
        elementHash: 1,
        selectionMode: true,
      },
    });
    await t.clock.advanceTo(t.clock.now() + 3_000);
    expect(t.fake.called("anchorTrigger")).toHaveLength(0);

    // 2. readonlyWebArea: first sample sets baseline only; incremental edit triggers; focusMoved resets baseline
    t.fake.queue("anchorTrigger", refused(500, "http_500", true));
    t.service.focus({
      ...lwBase,
      localWriting: {
        bundleId: "com.google.Chrome",
        appName: "Chrome",
        title: "Spec",
        text: "需求文档 PRD：结算页改造",
        elementHash: 2,
        readonlyWebArea: true,
      },
    });
    await t.clock.advanceTo(t.clock.now() + 3_000);
    expect(t.fake.called("anchorTrigger")).toHaveLength(0);

    t.service.focus({
      ...lwBase,
      localWriting: {
        bundleId: "com.google.Chrome",
        appName: "Chrome",
        title: "Spec",
        text: "需求文档 PRD：结算页改造与风控",
        elementHash: 2,
        readonlyWebArea: true,
      },
    });
    await t.clock.advanceTo(t.clock.now() + 3_000);
    await t.settle();
    expect(t.fake.called("anchorTrigger")).toHaveLength(1);

    // 500 error refunded both daily count and triggeredHash, and sensorRunning(false)->true preserves state
    t.service.focusMoved(2);
    t.service.sensorRunning(false);
    t.service.sensorRunning(true);
    // After focusMoved, readonlyWebArea baseline was cleared, so next sample establishes baseline only (no trigger)
    t.service.focus({
      ...lwBase,
      localWriting: {
        bundleId: "com.google.Chrome",
        appName: "Chrome",
        title: "Spec",
        text: "需求文档 PRD：结算页改造与风控二期",
        elementHash: 2,
        readonlyWebArea: true,
      },
    });
    await t.clock.advanceTo(t.clock.now() + 3_000);
    expect(t.fake.called("anchorTrigger")).toHaveLength(1);
  });

  it("P2-6a: controllable clipboard write suppresses proposalCopied on row switch/expiry/owner switch, and create_task carries updated draftRev", async () => {
    let resolveClip!: (ok: boolean) => void;
    const t = inlineLanes({
      writeClipboardText: () => new Promise<boolean>((r) => (resolveClip = r)),
    });
    const baseExp = t.clock.now() + 120_000;
    t.fake.queue(
      "anchorTrigger",
      ok({
        ok: true,
        skippedReason: null,
        lane: "R",
        proposal: {
          key: "mail-c1",
          lane: "R",
          title: "Draft 1",
          draftId: "draft-c1",
          draftRev: null,
          intentOnly: true,
          deliverableFormat: "comparison",
          intentEpoch: "ie-c1",
          expiresAtMs: baseExp,
        },
      })
    );
    t.service.focus({
      windowId: 10,
      url: "https://acme.feishu.cn/docx/doxcn1",
      pageOrigin: "https://acme.feishu.cn",
      frame: { x: 0, y: 0, width: 800, height: 600 },
      selectionBounds: null,
      localWriting: {
        bundleId: "com.google.Chrome",
        appName: "Chrome",
        title: "Spec 1",
        text: "Compare option A vs option B in a table",
        elementHash: 1,
        selectionMode: true,
      },
    });
    await t.clock.advanceTo(t.clock.now() + 2_000);
    await t.settle();
    const row = t.service.shownProposals[0]!;

    t.fake.queue(
      "streamDraft",
      ok({
        draftId: "draft-c1",
        draftRev: 2,
        rowGeneration: 1,
        rootKey: "rk1",
        mailKey: "mail-c1",
        intentEpoch: "ie-c1",
        title: "Draft 1",
        artifactKind: "prd",
        bodyMarkdown: "# Body v2\n",
        evidenceRev: "ev-2",
        validUntilMs: t.clock.now() + 10_000,
        expiresAtMs: baseExp,
        snapshotAtMs: t.clock.now(),
        staleUnverified: false,
        discussionUpdated: false,
        contributingSources: [],
      })
    );
    await t.service.onProposalAction({
      type: "proposalAction",
      action: "preview",
      itemId: row.id,
      mailKey: row.mailKey,
    });
    // Row draftRev updated and intentOnly omitted (not false)
    expect(t.service.shownProposals[0]?.draftRev).toBe(2);
    expect("intentOnly" in t.service.shownProposals[0]!).toBe(false);

    // Start copy_draft; advance past validUntilMs BEFORE clipboard write resolves -> NO proposalCopied!
    const copying = t.service.onProposalAction({
      type: "proposalAction",
      action: "copy_draft",
      itemId: row.id,
      mailKey: row.mailKey,
    });
    await t.clock.advanceTo(t.clock.now() + 10_001);
    resolveClip(true);
    await copying;
    expect(t.previews.filter((p) => p.kind === "copied")).toHaveLength(0);

    // Steer to rev 3 (fresh lease) -> create_task carries draftRev: 3
    t.fake.queue(
      "steerDraft",
      ok({
        draftId: "draft-c1",
        draftRev: 3,
        rowGeneration: 2,
        rootKey: "rk1",
        mailKey: "mail-c1",
        intentEpoch: "ie-c1",
        title: "Draft 1",
        artifactKind: "prd",
        bodyMarkdown: "# Body v3\n",
        evidenceRev: "ev-3",
        validUntilMs: t.clock.now() + 30_000,
        expiresAtMs: baseExp,
        snapshotAtMs: t.clock.now(),
        staleUnverified: false,
        discussionUpdated: false,
        contributingSources: [],
      })
    );
    await t.service.onProposalAction({
      type: "proposalAction",
      action: "steer",
      itemId: row.id,
      mailKey: row.mailKey,
      instruction: "Add risks",
    });
    t.fake.queue(
      "applyTask",
      ok({ taskId: "task-3", conversationId: "conv-3", recovered: false })
    );
    await t.service.onProposalAction({
      type: "proposalAction",
      action: "create_task",
      itemId: row.id,
      mailKey: row.mailKey,
    });
    const applyCalls = t.fake.called("applyTask");
    expect(applyCalls).toHaveLength(1);
    expect((applyCalls[0]!.args[0] as { draftRev?: number }).draftRev).toBe(3);
  });

  it("P2-6b: caps pending mutes at 8, fires onSiteMutePending synchronously, and never wedges inline streaming/steer on timeout or reject", async () => {
    const pendingMuted: string[] = [];
    const t = inlineLanes({
      onSiteMutePending: (host) => pendingMuted.push(host),
      inlinePreviewTimeoutMs: 5_000,
    });

    // 1. 8 pending mutes accepted + 9th rejected; optimistic callback fires synchronously
    for (let i = 1; i <= 9; i++) {
      const host = `s${i}.feishu.cn`;
      t.fake.queue(
        "anchorTrigger",
        ok({
          ok: true,
          skippedReason: null,
          lane: "T",
          proposal: {
            key: `mail-m${i}`,
            lane: "T",
            title: `Row ${i}`,
            siteHost: host,
            intentEpoch: `ie-m${i}`,
            expiresAtMs: t.clock.now() + 300_000,
          },
        })
      );
      t.service.focus({
        windowId: 100 + i,
        url: `https://github.com/acme/repo/issues/${i}`,
        pageOrigin: null,
        frame: { x: 0, y: 0, width: 800, height: 600 },
        selectionBounds: null,
      });
      t.service.focus({
        windowId: 150 + i,
        url: null,
        pageOrigin: null,
        frame: { x: 0, y: 0, width: 800, height: 600 },
        selectionBounds: null,
      });
      await t.settle();
      const row = t.service.shownProposals.find((p) => p.mailKey === `mail-m${i}`)!;
      if (i <= 8) t.fake.queue("muteScope", PENDING);
      void t.service.onProposalAction({
        type: "proposalAction",
        action: "mute_site",
        itemId: row.id,
        mailKey: row.mailKey,
        siteHost: host,
      });
    }
    expect(pendingMuted).toHaveLength(8);
    expect(t.fake.called("muteScope")).toHaveLength(8);
    for (const c of t.fake.called("muteScope")) c.answer(ok({ ok: true }));
    await t.settle();

    // 2. Unending stream hits inlinePreviewTimeoutMs and clears streaming; reject clears steerBusy
    t.fake.queue(
      "anchorTrigger",
      ok({
        ok: true,
        skippedReason: null,
        lane: "R",
        proposal: {
          key: "mail-timeout",
          lane: "R",
          title: "Timeout draft",
          draftId: "draft-timeout",
          draftRev: 1,
          intentEpoch: "ie-t",
          expiresAtMs: t.clock.now() + 300_000,
        },
      })
    );
    t.service.focus({
      windowId: 201,
      url: "https://other.feishu.cn/docx/d201",
      pageOrigin: "https://other.feishu.cn",
      frame: { x: 0, y: 0, width: 800, height: 600 },
      selectionBounds: null,
      localWriting: {
        bundleId: "com.google.Chrome",
        appName: "Chrome",
        title: "Doc 201",
        text: "Summarize the Q4 roadmap trade-offs and risks",
        elementHash: 201,
        selectionMode: true,
      },
    });
    await t.clock.advanceTo(t.clock.now() + 2_000);
    await t.settle();
    const rowT = t.service.shownProposals[0]!;
    t.fake.queue("streamDraft", PENDING);
    const opening = t.service.onProposalAction({
      type: "proposalAction",
      action: "preview",
      itemId: rowT.id,
      mailKey: rowT.mailKey,
    });
    await t.clock.advanceTo(t.clock.now() + 5_001);
    await opening;
    const afterTimeout = t.previews.at(-1)?.payload as {
      streaming: boolean;
      verified: boolean;
    };
    expect(afterTimeout.streaming).toBe(false);
    expect(afterTimeout.verified).toBe(false);

    // Rejecting steerDraft clears steerBusy cleanly
    t.fake.queue("steerDraft", THROWS);
    await t.service.onProposalAction({
      type: "proposalAction",
      action: "steer",
      itemId: rowT.id,
      mailKey: rowT.mailKey,
      instruction: "Make shorter",
    });
    const afterReject = t.previews.at(-1)?.payload as { steerBusy: boolean };
    expect(afterReject.steerBusy).toBe(false);
  });

  it("P2-6c: pause/muted site suppresses T-row without siteHost, switching A->B preserves A expiresAtMs, SSE concurrent rev & not_eligible", async () => {
    let paused = false;
    const muted = new Set<string>();
    let sseAborted = false;
    let emitDraftReady:
      | ((ev: {
          workspaceId: string;
          rootKey: string;
          draftId: string;
          draftRev: number;
          title: string;
          expiresAtMs: number;
        }) => void)
      | undefined;

    const t = inlineLanes({
      isPaused: () => paused,
      isSiteMuted: (h) => muted.has(h),
      subscribeEvents: async (_ws, handlers, signal) => {
        handlers.onConnected?.();
        emitDraftReady = handlers.onDraftReady;
        return new Promise((resolve) => {
          signal.addEventListener("abort", () => {
            sseAborted = true;
            resolve(refused(0, "aborted", true));
          });
        });
      },
    });
    t.service.setAuthorization({ sessionId: "sess-sse", workspaceId: "ws-sse" });
    t.service.setEligibility({ soleMemberPersonal: true, automaticMessages: true });
    await t.settle();

    // 1. T-row without siteHost is dropped when current site is muted
    muted.add("acme.feishu.cn");
    t.service.focus({
      windowId: 301,
      url: "https://acme.feishu.cn/docx/d301",
      pageOrigin: "https://acme.feishu.cn",
      frame: { x: 0, y: 0, width: 800, height: 600 },
      selectionBounds: null,
      localWriting: {
        bundleId: "com.google.Chrome",
        appName: "Chrome",
        title: "Doc",
        text: "Compare option A vs option B on latency",
        elementHash: 301,
        selectionMode: true,
      },
    });
    await t.clock.advanceTo(t.clock.now() + 2_000);
    await t.settle();
    expect(t.fake.called("anchorTrigger")).toHaveLength(0);
    muted.clear();

    // 2. Collapsing an inline preview preserves remaining expiresAtMs (never extends past expiresAtMs)
    const expA = t.clock.now() + 10_000;
    t.fake.queue(
      "anchorTrigger",
      ok({
        ok: true,
        skippedReason: null,
        lane: "R",
        proposal: {
          key: "mail-a",
          lane: "R",
          title: "Row A",
          draftId: "draft-a",
          draftRev: 1,
          intentEpoch: "ie-a",
          expiresAtMs: expA,
        },
      })
    );
    t.service.focus({
      windowId: 302,
      url: "https://beta.feishu.cn/docx/d302",
      pageOrigin: "https://beta.feishu.cn",
      frame: { x: 0, y: 0, width: 800, height: 600 },
      selectionBounds: null,
      localWriting: {
        bundleId: "com.google.Chrome",
        appName: "Chrome",
        title: "Doc A",
        text: "Compare option A vs option B on latency",
        elementHash: 302,
        selectionMode: true,
      },
    });
    await t.clock.advanceTo(t.clock.now() + 2_000);
    await t.settle();
    const rowA = t.service.shownProposals.find((p) => p.mailKey === "mail-a")!;
    t.fake.queue(
      "streamDraft",
      ok({
        draftId: "draft-a",
        draftRev: 1,
        rowGeneration: 1,
        rootKey: "rk-a",
        mailKey: "mail-a",
        intentEpoch: "ie-a",
        title: "Row A",
        artifactKind: "prd",
        bodyMarkdown: "# A\n",
        evidenceRev: "ev-a",
        validUntilMs: expA,
        expiresAtMs: expA,
        snapshotAtMs: t.clock.now(),
        staleUnverified: false,
        discussionUpdated: false,
        contributingSources: [],
      })
    );
    await t.service.onProposalAction({
      type: "proposalAction",
      action: "preview",
      itemId: rowA.id,
      mailKey: rowA.mailKey,
    });
    // Advance until 1.5s before expA, then collapse -> expires at expA (not +30s!)
    await t.clock.advanceTo(expA - 1_500);
    await t.service.onProposalAction({
      type: "proposalAction",
      action: "collapse",
      itemId: rowA.id,
      mailKey: rowA.mailKey,
    });
    expect(
      t.service.shownProposals.find((p) => p.mailKey === "mail-a")?.autoDismissMs
    ).toBe(1_500);
    await t.clock.advanceTo(expA + PROPOSAL_HOST_GRACE_MS + 10);
    expect(t.service.shownProposals.some((p) => p.mailKey === "mail-a")).toBe(false);

    // 3. SSE concurrent rev does not drop follow-up claim, and not_eligible stops SSE
    t.fake.queue(
      "anchorTrigger",
      ok({
        ok: true,
        skippedReason: null,
        lane: "R",
        rootKey: "rk-gh-2",
      })
    );
    t.service.focus({
      windowId: 303,
      url: "https://beta.feishu.cn/docx/d303",
      pageOrigin: "https://beta.feishu.cn",
      frame: { x: 0, y: 0, width: 800, height: 600 },
      selectionBounds: null,
      localWriting: {
        bundleId: "com.google.Chrome",
        appName: "Chrome",
        title: "Doc SSE",
        text: "Summarize the Q4 release checklist items",
        elementHash: 303,
        selectionMode: true,
      },
    });
    await t.clock.advanceTo(t.clock.now() + 2_000);
    await t.settle();
    t.fake.queue("claim", PENDING);
    emitDraftReady?.({
      workspaceId: "ws-sse",
      rootKey: "rk-gh-2",
      draftId: "draft-sse",
      draftRev: 1,
      title: "v1",
      expiresAtMs: t.clock.now() + 60_000,
    });
    const firstClaim = t.fake.called("claim").at(-1)!;
    // Second rev arrives while first claim is still in flight -> queued and re-claimed!
    t.fake.queue("claim", ok({ ok: false, skippedReason: "not_eligible" }));
    emitDraftReady?.({
      workspaceId: "ws-sse",
      rootKey: "rk-gh-2",
      draftId: "draft-sse",
      draftRev: 2,
      title: "v2",
      expiresAtMs: t.clock.now() + 60_000,
    });
    firstClaim.answer(ok({ ok: true, skippedReason: "not_ready" }));
    await t.settle();
    expect(t.fake.called("claim")).toHaveLength(2);
    expect(sseAborted).toBe(true);
    paused = false;
  });

  it("P2-6d: verifies 6/day quota cap, refund/backoff rules (abstain, 500, 403, 429, quiet_hours), restart preservation, and owner-switch reset", async () => {
    const t = inlineLanes();
    const fireNote = async (winId: number, text: string) => {
      t.service.focus({
        windowId: winId,
        url: null,
        pageOrigin: null,
        frame: { x: 0, y: 0, width: 800, height: 600 },
        selectionBounds: null,
        localWriting: {
          bundleId: "com.apple.Notes",
          appName: "Notes",
          title: `Note ${winId}`,
          text,
          elementHash: winId,
          selectionMode: true,
        },
      });
      await t.clock.advanceTo(t.clock.now() + 2_000);
      await t.settle();
    };

    // Fill 5 of 6 slots with abstain (abstain does NOT refund)
    for (let i = 1; i <= 5; i++) {
      t.fake.queue("anchorTrigger", ok({ ok: true, skippedReason: "abstain" }));
      await fireNote(400 + i, `Compare approach ${i}A vs ${i}B for release plan`);
    }
    expect(t.fake.called("anchorTrigger")).toHaveLength(5);

    // 500 refunds slot AND clears hash (same content can retry on another window or after cooldown)
    t.fake.queue("anchorTrigger", refused(500, "http_500", true));
    await fireNote(410, "Compare approach 500A vs 500B for release plan");
    expect(t.fake.called("anchorTrigger")).toHaveLength(6);

    // 403 refunds slot but keeps triggered hash
    t.fake.queue("anchorTrigger", refused(403, "http_403", false));
    await fireNote(411, "Compare approach 403A vs 403B for release plan");
    expect(t.fake.called("anchorTrigger")).toHaveLength(7);

    // 429 refunds slot + 60s backoff
    t.fake.queue("anchorTrigger", refused(429, "rate_limited", true));
    await fireNote(412, "Compare approach 429A vs 429B for release plan");
    expect(t.fake.called("anchorTrigger")).toHaveLength(8);
    // During 60s backoff -> suppressed
    await fireNote(413, "Compare approach blockedA vs blockedB during 429");
    expect(t.fake.called("anchorTrigger")).toHaveLength(8);
    await t.clock.advanceTo(t.clock.now() + 61_000);

    // quiet_hours refunds slot + 30m backoff
    t.fake.queue("anchorTrigger", ok({ ok: false, skippedReason: "quiet_hours" }));
    await fireNote(414, "Compare approach qhA vs qhB for release plan");
    expect(t.fake.called("anchorTrigger")).toHaveLength(9);
    await fireNote(415, "Compare approach blockedA vs blockedB during quiet");
    expect(t.fake.called("anchorTrigger")).toHaveLength(9);
    await t.clock.advanceTo(t.clock.now() + 31 * 60_000);

    // 6th real slot (abstain) exhausts daily quota (6/6)
    t.fake.queue("anchorTrigger", ok({ ok: true, skippedReason: "abstain" }));
    await fireNote(416, "Compare approach finalA vs finalB for release plan");
    expect(t.fake.called("anchorTrigger")).toHaveLength(10);

    // Sensor restart preserves exhausted daily quota (still blocked!)
    t.service.sensorRunning(false);
    t.service.sensorRunning(true);
    await fireNote(417, "Compare approach postRestartA vs postRestartB");
    expect(t.fake.called("anchorTrigger")).toHaveLength(10);

    // Real owner switch resets daily quota -> fires again!
    t.service.setAuthorization({ sessionId: "sess-new", workspaceId: "ws-new" });
    t.service.setEligibility({ soleMemberPersonal: true, automaticMessages: true });
    t.fake.queue("anchorTrigger", ok({ ok: true, skippedReason: "abstain" }));
    await fireNote(418, "Compare approach newOwnerA vs newOwnerB for release");
    expect(t.fake.called("anchorTrigger")).toHaveLength(11);
  });
});
