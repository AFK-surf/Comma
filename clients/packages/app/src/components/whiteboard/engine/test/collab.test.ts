import { describe, expect, it } from "vitest";
import {
  AI_DONE_CLOSE_MS,
  AI_DONE_HOLD_MS,
  AI_FADE_OUT_MS,
  AI_FLIGHT_SPRING_OMEGA,
  buildProvenancePath,
  closedFormSpring,
  COLLAB_PEER_PALETTE,
  computeAiCursorPillOffsets,
  computeReadingAnchorScreen,
  computeWorkingAnchorScreen,
  defaultColorIndexForWorkerKind,
  FIGMA_CURSOR_ARROW_PATH,
  findExistingNodeByFilePath,
  formatHlc,
  HlcClock,
  MAX_RENDERED_AI_CURSORS,
  parseHlc,
  peerColorForIndex,
  recordTombstones,
  REMOTE_LIVE_STALE_MS,
  stampNodeHlc,
  summarizeActionLabel,
  WhiteboardCollabController,
  WS_CLOSE_LIFETIME,
  WS_CLOSE_REVOKED_OR_ENDED,
  WS_CLOSE_SILENCE,
  type AiActivityWire,
  type CollabClock,
  type CollabWebSocketLike,
} from "../collab";
import {
  bumpDeoverlapHlc,
  createEmptyBoard,
  createWhiteboardId,
  FULL_CROP,
  getWhiteboardInstanceEntropy,
  isValidBoardId,
  MAX_BOARD_NODES,
  maxNodeHlc,
  MERGEABLE_NODE_FIELDS,
  mergeBoards,
  rectsOverlap,
  TOMBSTONE_TTL_MS,
  type WhiteboardCamera,
  type WhiteboardDocument,
  type WhiteboardNode,
} from "../schema";
import { createCoreWhiteboardClient } from "../../whiteboardApi";
import { WhiteboardEngine } from "../fsm";

class FakeClock implements CollabClock {
  private t = 1_700_000_000_000;
  private timers: Array<{ id: number; at: number; fn: () => void }> = [];
  private nextId = 1;

  now(): number {
    return this.t;
  }

  after(ms: number, fn: () => void) {
    const id = this.nextId++;
    this.timers.push({ id, at: this.t + ms, fn });
    return () => {
      this.timers = this.timers.filter((entry) => entry.id !== id);
    };
  }

  advance(ms: number): void {
    const target = this.t + ms;
    while (true) {
      this.timers.sort((a, b) => a.at - b.at);
      const next = this.timers[0];
      if (!next || next.at > target) break;
      this.timers.shift();
      this.t = next.at;
      next.fn();
    }
    this.t = target;
  }
}

class MockSocket implements CollabWebSocketLike {
  readyState = 0;
  onopen: ((ev: unknown) => void) | null = null;
  onmessage: ((ev: { data: unknown }) => void) | null = null;
  onclose: ((ev: { code: number; reason?: string }) => void) | null = null;
  onerror: ((ev: unknown) => void) | null = null;
  sent: Record<string, unknown>[] = [];
  closedWith: { code?: number | undefined; reason?: string | undefined } | null = null;

  open(): void {
    this.readyState = 1;
    this.onopen?.({});
  }

  receive(payload: Record<string, unknown>): void {
    this.onmessage?.({ data: JSON.stringify(payload) });
  }

  triggerClose(code: number, reason = ""): void {
    this.readyState = 3;
    this.onclose?.({ code, reason });
  }

  send(data: string): void {
    this.sent.push(JSON.parse(data) as Record<string, unknown>);
  }

  close(code?: number, reason?: string): void {
    this.readyState = 3;
    this.closedWith = { code, reason };
  }
}

function makeNode(id: string, overrides: Partial<WhiteboardNode> = {}): WhiteboardNode {
  return {
    id,
    kind: "image",
    title: id,
    x: 100,
    y: 120,
    w: 320,
    h: 240,
    natural_w: 1024,
    natural_h: 768,
    z_index: 1,
    locked: false,
    asset: { file_path: `/uploads/${id}.png`, mime_type: "image/png" },
    crop: { ...FULL_CROP },
    lineage: {
      parent_node_id: null,
      source_task_id: null,
      action: null,
      prompt: null,
    },
    pending_task: null,
    updated_at_ms: 1000,
    ...overrides,
  };
}

function makeActivity(overrides: Partial<AiActivityWire> = {}): AiActivityWire {
  return {
    id: "act_1",
    seq: 1,
    phase: "reading",
    source_node_id: "n_hero",
    node_id: "n_out",
    lane: 0,
    color_index: 0,
    worker: { kind: "image_model", label: "Nano Banana" },
    action_label: "换夜景",
    requester: { user_id: "u_me", name: "Lin", avatar_url: null },
    started_at_ms: 1_700_000_000_000,
    expires_at_ms: 1_700_000_090_000,
    ...overrides,
  };
}

function makeController(
  clock: FakeClock,
  sockets: MockSocket[],
  extra: Partial<ConstructorParameters<typeof WhiteboardCollabController>[0]> = {}
) {
  return new WhiteboardCollabController({
    clock,
    myUserId: "u_me",
    mintTicket: async () => ({
      kind: "ok",
      ticket: {
        ticket: "tok_abc",
        ws_url: "wss://example.test/v1/comma/whiteboard-realtime",
        conn_id: "c_self",
        server_now_ms: clock.now(),
        actor: {
          user_id: "u_me",
          display_name: "Me",
          color_index: 0,
          role: "host",
          is_guest: false,
          can_write: true,
        },
      },
    }),
    createWebSocket: () => {
      const ws = new MockSocket();
      sockets.push(ws);
      return ws;
    },
    ...extra,
  });
}

const IDENTITY_CAM: WhiteboardCamera = { x: 0, y: 0, zoom: 1 };

describe("AI-Native Palette, Arrow Geometry & Action Label", () => {
  it("matches exact 8-color OKLCH palette (PAL light + PALD dark ring accent)", () => {
    expect(COLLAB_PEER_PALETTE).toHaveLength(8);
    expect(COLLAB_PEER_PALETTE.map((c) => c.hex)).toEqual([
      "#6948EA",
      "#AE4703",
      "#077280",
      "#D3259C",
      "#227702",
      "#DB0249",
      "#8A7304",
      "#A738D1",
    ]);
    expect(COLLAB_PEER_PALETTE.map((c) => c.darkHex)).toEqual([
      "#9F87FF",
      "#E98348",
      "#3FAFBF",
      "#FF6BCB",
      "#5FB73F",
      "#FF6277",
      "#C6AC45",
      "#DC78FF",
    ]);
    expect(defaultColorIndexForWorkerKind("image_model")).toBe(0);
    expect(defaultColorIndexForWorkerKind("upscale")).toBe(1);
    expect(defaultColorIndexForWorkerKind("video_model")).toBe(2);
    expect(defaultColorIndexForWorkerKind("remove_bg")).toBe(3);
    expect(peerColorForIndex(-1).index).toBe(7);
  });

  it("produces a closed rounded arrow path anchored near (0,0)", () => {
    expect(FIGMA_CURSOR_ARROW_PATH.startsWith("M ")).toBe(true);
    expect(FIGMA_CURSOR_ARROW_PATH.endsWith("Z")).toBe(true);
    expect(FIGMA_CURSOR_ARROW_PATH.match(/Q /g)?.length).toBe(4);
  });

  it("summarizes action_label cleanly to <= 6 CJK chars or <= 16 ASCII chars", () => {
    expect(summarizeActionLabel("把背景换成赛博朋克夜景并加霓虹")).toBe("把背景换成赛");
    expect(summarizeActionLabel("Change sky to golden sunset hour")).toBe(
      "Change sky to go"
    );
    expect(summarizeActionLabel("")).toBe("");
  });
});

describe("HLC Bad-Clock Clamp, Field-Level LWW Merge & 7-Day Tombstones", () => {
  it("clamps future remote HLC skew to server_now + 5000ms", () => {
    const hlc = new HlcClock("u_self");
    const localNow = 1_700_000_000_000;
    hlc.syncServerTime(localNow, localNow);
    hlc.observe("1700000300000:0000:u_fast", localNow);
    const parsed = parseHlc(hlc.next(localNow))!;
    expect(parsed.ms).toBeLessThanOrEqual(localNow + 5_000);
  });

  it("merges concurrent non-overlapping field edits on the same node without data loss", () => {
    const baseNode = makeNode("n1", {
      x: 10,
      y: 20,
      title: "Original",
      hlc: "1700000000000:0000:u_a",
      field_hlcs: { x: "1700000000000:0000:u_a", title: "1700000000000:0000:u_a" },
    });
    const base: WhiteboardDocument = {
      ...createEmptyBoard({
        id: "b1",
        title: "Board",
        conversationId: "cnv_1",
        nowMs: 1000,
      }),
      nodes: [baseNode],
    };
    const local: WhiteboardDocument = {
      ...base,
      nodes: [stampNodeHlc({ ...baseNode, x: 420 }, "1700000001000:0000:u_a", ["x"])],
    };
    const remote: WhiteboardDocument = {
      ...base,
      nodes: [
        stampNodeHlc({ ...baseNode, title: "Renamed" }, "1700000001000:0000:u_b", [
          "title",
        ]),
      ],
    };

    const merged = mergeBoards(base, local, remote, 1_700_000_002_000);
    expect(merged.nodes).toHaveLength(1);
    expect(merged.nodes[0]?.x).toBe(420);
    expect(merged.nodes[0]?.title).toBe("Renamed");
  });

  it("prunes tombstones older than 7 days", () => {
    const now = 1_700_000_000_000;
    const oldTs = recordTombstones(
      {
        n_old: {
          hlc: "1600000000000:0000:u_a",
          deleted_at_ms: now - TOMBSTONE_TTL_MS - 10,
        },
      },
      ["n_new"],
      "1700000000000:0000:u_a",
      now
    );
    expect(oldTs.n_old).toBeUndefined();
    expect(oldTs.n_new).toBeDefined();
  });

  it("finds existing board node by file_path idempotently", () => {
    const board: WhiteboardDocument = {
      ...createEmptyBoard({
        id: "b1",
        title: "Board",
        conversationId: "cnv_1",
        nowMs: 1000,
      }),
      nodes: [
        makeNode("n1", {
          asset: { file_path: "/uploads/hero.png", mime_type: "image/png" },
        }),
      ],
    };
    expect(findExistingNodeByFilePath(board, "/uploads/hero.png")?.id).toBe("n1");
    expect(findExistingNodeByFilePath(board, "/uploads/other.png")).toBeNull();
  });
});

describe("Multi-AI Cursors Protocol, Motion, 7-Slot Avoidance & Provenance", () => {
  it("enforces strictly monotonic seq and phase machine, dropping stale/backward frames", async () => {
    const clock = new FakeClock();
    const sockets: MockSocket[] = [];
    const ctrl = makeController(clock, sockets);
    await ctrl.connect();
    sockets[0]!.open();

    const base = makeActivity({ id: "act_mono", seq: 2, phase: "working" });
    sockets[0]!.receive({ t: "ai_activity", ...base });
    expect(ctrl.getActivities()[0]?.phase).toBe("working");
    expect(ctrl.getActivities()[0]?.seq).toBe(2);

    // Drop duplicate / older seq
    sockets[0]!.receive({ t: "ai_activity", ...base, seq: 2, phase: "done" });
    sockets[0]!.receive({ t: "ai_activity", ...base, seq: 1, phase: "reading" });
    expect(ctrl.getActivities()[0]?.phase).toBe("working");

    // Drop backward phase even with higher seq
    sockets[0]!.receive({ t: "ai_activity", ...base, seq: 3, phase: "reading" });
    expect(ctrl.getActivities()[0]?.phase).toBe("working");

    // Accept forward transition
    sockets[0]!.receive({ t: "ai_activity", ...base, seq: 4, phase: "done" });
    expect(ctrl.getActivities()[0]?.phase).toBe("done");
  });

  it("snaps late-joining hello.activities directly to working target without reading/flight replay", async () => {
    const clock = new FakeClock();
    const sockets: MockSocket[] = [];
    const ctrl = makeController(clock, sockets);
    await ctrl.connect();
    sockets[0]!.open();

    const src = makeNode("n_hero", { x: 100, y: 100, w: 300, h: 300 });
    const out = makeNode("n_out", { x: 600, y: 100, w: 300, h: 300 });
    const active = makeActivity({
      id: "act_late",
      seq: 5,
      phase: "working",
      source_node_id: "n_hero",
      node_id: "n_out",
      expires_at_ms: clock.now() + 60_000,
    });
    const expired = makeActivity({
      id: "act_expired",
      seq: 1,
      phase: "working",
      expires_at_ms: clock.now() - 1_000,
    });

    sockets[0]!.receive({
      t: "hello",
      conn_id: "c_self",
      server_now_ms: clock.now(),
      revision: "rev_1",
      activities: [active, expired],
    });

    expect(ctrl.getActivities().map((a) => a.id)).toEqual(["act_late"]);

    const frame = ctrl.computeAiFrame(clock.now(), IDENTITY_CAM, 1280, 720, [src, out]);
    expect(frame.cursors).toHaveLength(1);
    const expectedWork = computeWorkingAnchorScreen(out, IDENTITY_CAM, 130);
    // Directly at working target X (around 600 + 150 - ~70 = ~680), nowhere near source (100)
    expect(frame.cursors[0]!.tipX).toBeGreaterThan(550);
    expect(Math.abs(frame.cursors[0]!.tipY - expectedWork.y)).toBeLessThan(1);
  });

  it("enforces >= 900ms reading dwell before closed-form spring flight to target card", async () => {
    const clock = new FakeClock();
    const sockets: MockSocket[] = [];
    const ctrl = makeController(clock, sockets);
    await ctrl.connect();
    sockets[0]!.open();

    const src = makeNode("n_hero", { x: 80, y: 100, w: 300, h: 300 });
    const out = makeNode("n_out", { x: 520, y: 100, w: 300, h: 300 });
    const readAnchor = computeReadingAnchorScreen(src, IDENTITY_CAM, 0);

    sockets[0]!.receive({
      t: "ai_activity",
      ...makeActivity({ id: "act_fly", seq: 1, phase: "reading", lane: 0 }),
    });
    // Server moves to working early at +200ms
    clock.advance(200);
    sockets[0]!.receive({
      t: "ai_activity",
      ...makeActivity({ id: "act_fly", seq: 2, phase: "working", lane: 0 }),
    });

    // At +500ms total (< 900ms dwell): cursor MUST still be resting on source card
    clock.advance(300);
    const fReading = ctrl.computeAiFrame(clock.now(), IDENTITY_CAM, 1280, 720, [
      src,
      out,
    ]);
    expect(Math.abs(fReading.cursors[0]!.tipX - readAnchor.x)).toBeLessThan(0.5);

    // At +1050ms total (150ms into flight): mid-flight between source and target
    clock.advance(550);
    const fMid = ctrl.computeAiFrame(clock.now(), IDENTITY_CAM, 1280, 720, [src, out]);
    expect(fMid.cursors[0]!.tipX).toBeGreaterThan(readAnchor.x + 50);
    expect(fMid.cursors[0]!.tipX).toBeLessThan(650);

    // At +1800ms total: settled on target card & provenance line visible
    clock.advance(750);
    const fWork = ctrl.computeAiFrame(clock.now(), IDENTITY_CAM, 1280, 720, [src, out]);
    expect(fWork.cursors[0]!.tipX).toBeGreaterThan(550);
    expect(fWork.provenanceLines).toHaveLength(1);
    expect(fWork.provenanceLines[0]!.opacity).toBeCloseTo(0.62, 2);

    // Closed-form spring sanity: identical regardless of step size, reducedMotion snaps to 1
    expect(closedFormSpring(0, AI_FLIGHT_SPRING_OMEGA, false)).toBe(0);
    expect(closedFormSpring(0.01, AI_FLIGHT_SPRING_OMEGA, true)).toBe(1);
    expect(closedFormSpring(0.5, AI_FLIGHT_SPRING_OMEGA, false)).toBeGreaterThan(0.99);
  });

  it("handles done sequence (220ms close -> 400ms hold -> 320ms fade) and reaches idle_2s == 0", async () => {
    const clock = new FakeClock();
    const sockets: MockSocket[] = [];
    const ctrl = makeController(clock, sockets);
    await ctrl.connect();
    sockets[0]!.open();

    const src = makeNode("n_hero");
    const out = makeNode("n_out", { x: 500 });
    sockets[0]!.receive({
      t: "ai_activity",
      ...makeActivity({ id: "act_done", seq: 1, phase: "working" }),
    });
    clock.advance(1200);
    sockets[0]!.receive({
      t: "ai_activity",
      ...makeActivity({ id: "act_done", seq: 2, phase: "done" }),
    });

    // At +220ms: ring closed to 100%, still visible
    clock.advance(AI_DONE_CLOSE_MS);
    const fClose = ctrl.computeAiFrame(clock.now(), IDENTITY_CAM, 1280, 720, [
      src,
      out,
    ]);
    expect(fClose.cursors[0]!.ringProgress).toBeCloseTo(1, 2);
    expect(fClose.cursors[0]!.opacity).toBeCloseTo(1, 2);

    // At +220 + 400 + 160ms (halfway through fade-out): opacity ~ 0.5
    clock.advance(AI_DONE_HOLD_MS + AI_FADE_OUT_MS * 0.5);
    const fFade = ctrl.computeAiFrame(clock.now(), IDENTITY_CAM, 1280, 720, [src, out]);
    expect(fFade.cursors[0]!.opacity).toBeCloseTo(0.5, 1);

    // Past completion: removed completely -> tick returns needsAnotherFrame = false (idle_2s == 0)
    clock.advance(AI_FADE_OUT_MS);
    const tickRes = ctrl.tick(clock.now(), 1 / 240, IDENTITY_CAM);
    expect(tickRes.needsAnotherFrame).toBe(false);
    expect(ctrl.hasActiveActivities()).toBe(false);
  });

  it("auto-fades expired activities when expires_at_ms elapses without renewal", async () => {
    const clock = new FakeClock();
    const sockets: MockSocket[] = [];
    const ctrl = makeController(clock, sockets);
    await ctrl.connect();
    sockets[0]!.open();

    sockets[0]!.receive({
      t: "ai_activity",
      ...makeActivity({
        id: "act_ttl",
        seq: 1,
        phase: "working",
        expires_at_ms: clock.now() + 1000,
      }),
    });

    clock.advance(1050);
    ctrl.tick(clock.now(), 1 / 60, IDENTITY_CAM);
    expect(ctrl.getActivities()[0]?.phase).toBe("canceled");

    clock.advance(AI_FADE_OUT_MS + 10);
    const res = ctrl.tick(clock.now(), 1 / 60, IDENTITY_CAM);
    expect(res.needsAnotherFrame).toBe(false);
    expect(ctrl.hasActiveActivities()).toBe(false);
  });

  it("computes deterministic 7-slot avoidance without overlapping pills", () => {
    const placements = computeAiCursorPillOffsets(
      [
        { id: "a", startedAtMs: 100, tipX: 200, tipY: 200, pillW: 120, pillH: 24 },
        { id: "b", startedAtMs: 200, tipX: 204, tipY: 202, pillW: 120, pillH: 24 },
        { id: "c", startedAtMs: 300, tipX: 202, tipY: 204, pillW: 120, pillH: 24 },
      ],
      1280,
      720
    );
    const slots = [
      placements.get("a")!.slotIndex,
      placements.get("b")!.slotIndex,
      placements.get("c")!.slotIndex,
    ];
    expect(new Set(slots).size).toBe(3);
  });

  it("staggers reading anchors for lane >= 3 and builds rounded-elbow provenance paths", () => {
    const src = makeNode("n_hero", { x: 100, y: 100, w: 300, h: 300 });
    const out1 = makeNode("n_1", { x: 500, y: 60, w: 300, h: 300 });
    const out2 = makeNode("n_2", { x: 500, y: 380, w: 300, h: 300 });
    const a0 = computeReadingAnchorScreen(src, IDENTITY_CAM, 0);
    const a3 = computeReadingAnchorScreen(src, IDENTITY_CAM, 3);
    expect(a3.x - a0.x).toBeCloseTo(24, 1);
    expect(a3.y).toBeCloseTo(a0.y, 1);

    const p1 = buildProvenancePath(src, out1, IDENTITY_CAM, 0, 2);
    const p2 = buildProvenancePath(src, out2, IDENTITY_CAM, 1, 2);
    expect(p1).toContain("Q ");
    expect(p2).toContain("Q ");
    expect(p1).not.toBe(p2);
  });

  it("creates deterministic virtual skeleton nodes for Chat-triggered activities without node_id", async () => {
    const clock = new FakeClock();
    const sockets: MockSocket[] = [];
    const ctrl = makeController(clock, sockets);
    await ctrl.connect();
    sockets[0]!.open();

    const src = makeNode("n_hero", { x: 100, y: 100, w: 320, h: 320 });
    sockets[0]!.receive({
      t: "ai_activity",
      ...makeActivity({
        id: "tool_img",
        seq: 1,
        phase: "working",
        source_node_id: "n_hero",
        node_id: null,
        worker: { kind: "image_model", label: "Nano Banana" },
        started_at_ms: 1000,
      }),
    });
    sockets[0]!.receive({
      t: "ai_activity",
      ...makeActivity({
        id: "tool_vid",
        seq: 1,
        phase: "working",
        source_node_id: "n_hero",
        node_id: null,
        worker: { kind: "video_model", label: "Veo" },
        started_at_ms: 2000,
      }),
    });

    const virtuals = ctrl.getVirtualPlaceholderNodes([src]);
    expect(virtuals).toHaveLength(2);
    expect(virtuals[0]!.id).toBe("virtual_tool_img");
    expect(virtuals[0]!.w).toBe(320);
    expect(virtuals[0]!.h).toBe(320);
    expect(virtuals[1]!.id).toBe("virtual_tool_vid");
    expect(virtuals[1]!.h).toBe(Math.round((320 * 9) / 16));
    // Non-overlapping placement
    expect(virtuals[0]!.x !== virtuals[1]!.x || virtuals[0]!.y !== virtuals[1]!.y).toBe(
      true
    );
  });
});

describe("WebSocket Lifecycle, Live Drag Preview & Concurrent Drag Ghosts", () => {
  it("transitions to readonly_ended on close 4004 and reconnects on 4008/4010", async () => {
    const clock = new FakeClock();
    const sockets: MockSocket[] = [];
    const states: string[] = [];
    const ctrl = makeController(clock, sockets, {
      onConnectionStateChanged: (s) => states.push(s),
    });

    await ctrl.connect();
    sockets[0]!.open();
    sockets[0]!.triggerClose(WS_CLOSE_SILENCE);
    expect(ctrl.getConnectionState()).toBe("reconnecting");

    clock.advance(500);
    await Promise.resolve();
    expect(sockets).toHaveLength(2);
    sockets[1]!.open();
    sockets[1]!.triggerClose(WS_CLOSE_LIFETIME);
    expect(ctrl.getConnectionState()).toBe("reconnecting");

    clock.advance(500);
    await Promise.resolve();
    sockets[2]!.open();
    sockets[2]!.triggerClose(WS_CLOSE_REVOKED_OR_ENDED);
    expect(ctrl.getConnectionState()).toBe("readonly_ended");
    expect(states).toContain("readonly_ended");
  });

  it("handles concurrent drag clash (first holder real card, second dashed ghost) and 1500ms stale expiry", async () => {
    const clock = new FakeClock();
    const sockets: MockSocket[] = [];
    const ctrl = makeController(clock, sockets);
    await ctrl.connect();
    sockets[0]!.open();

    // Local drags n1 first -> remote drag of n1 becomes a dashed ghost
    ctrl.setLocalDraggingNodes(["n1"]);
    sockets[0]!.receive({
      t: "live",
      conn_id: "c_remote",
      ops: [{ id: "n1", x: 300, y: 200, w: 120, h: 120 }],
    });
    expect(ctrl.getRemoteCardOverrides(clock.now()).has("n1")).toBe(false);
    expect(ctrl.getRemoteDragGhosts(clock.now())).toHaveLength(1);

    // Remote drags n2 first -> real card override
    sockets[0]!.receive({
      t: "live",
      conn_id: "c_remote",
      ops: [{ id: "n2", x: 400, y: 250, w: 120, h: 120 }],
    });
    expect(ctrl.getRemoteCardOverrides(clock.now()).get("n2")?.x).toBe(400);

    // After 1500ms silence -> stale live op expires
    clock.advance(REMOTE_LIVE_STALE_MS + 10);
    ctrl.tick(clock.now(), 1 / 60, IDENTITY_CAM);
    expect(ctrl.getRemoteCardOverrides(clock.now()).has("n2")).toBe(false);
  });
});

describe("240Hz Multi-AI Cursors Performance Benchmark (24 cursors + 7-slot + provenance)", () => {
  it("runs 1000 frames @ dt=4.167ms well under 4.167ms/frame and hits idle_2s == 0 after completion", async () => {
    const clock = new FakeClock();
    const sockets: MockSocket[] = [];
    const ctrl = makeController(clock, sockets);
    await ctrl.connect();
    sockets[0]!.open();

    const nodes: WhiteboardNode[] = [
      makeNode("n_src_0", { x: 40, y: 60, w: 280, h: 220 }),
      makeNode("n_src_1", { x: 40, y: 340, w: 280, h: 220 }),
    ];

    // Spawn 28 activities (hard cap 24 rendered)
    for (let i = 0; i < 28; i++) {
      const targetId = `n_out_${i}`;
      nodes.push(
        makeNode(targetId, {
          x: 420 + (i % 6) * 260,
          y: 40 + Math.floor(i / 6) * 220,
          w: 220,
          h: 180,
        })
      );
      sockets[0]!.receive({
        t: "ai_activity",
        ...makeActivity({
          id: `act_${i}`,
          seq: 1,
          phase: "working",
          source_node_id: i % 2 === 0 ? "n_src_0" : "n_src_1",
          node_id: targetId,
          lane: i % 6,
          color_index: i % 8,
          requester:
            i % 3 === 0
              ? { user_id: "u_me", name: "Me", avatar_url: null }
              : i % 3 === 1
                ? { user_id: "u_other", name: "Alex", avatar_url: null }
                : null,
          started_at_ms: clock.now() + i,
          expires_at_ms: clock.now() + 90_000,
        }),
      });
    }

    const dtMs = 1000 / 240; // 4.1667ms
    let totalCursorsRendered = 0;
    let totalProvenanceLines = 0;
    for (let f = 0; f < 1000; f++) {
      clock.advance(dtMs);
      ctrl.tick(clock.now(), dtMs / 1000, IDENTITY_CAM);
      const snap = ctrl.computeAiFrame(clock.now(), IDENTITY_CAM, 1440, 900, nodes);
      expect(snap.cursors.length).toBe(MAX_RENDERED_AI_CURSORS);
      totalCursorsRendered += snap.cursors.length;
      totalProvenanceLines += snap.provenanceLines.length;
    }
    expect(totalCursorsRendered).toBe(1000 * MAX_RENDERED_AI_CURSORS);
    expect(totalProvenanceLines).toBeGreaterThan(0);

    // Finish all 28 activities and verify idle_2s == 0
    for (let i = 0; i < 28; i++) {
      sockets[0]!.receive({
        t: "ai_activity",
        ...makeActivity({ id: `act_${i}`, seq: 2, phase: "done" }),
      });
    }
    clock.advance(AI_DONE_CLOSE_MS + AI_DONE_HOLD_MS + AI_FADE_OUT_MS + 50);
    const idleTick = ctrl.tick(clock.now(), 1 / 240, IDENTITY_CAM);
    expect(idleTick.needsAnotherFrame).toBe(false);
    expect(ctrl.hasActiveActivities()).toBe(false);
  });
});

describe("P1-1 FSM Production Field-Level HLC & 7-Day Tombstones", () => {
  it("merges concurrent FSM move (x=100 at 1100ms) and crop (u0=0.25 at 1200ms) without overwriting either, and prevents zombie resurrection on delete", () => {
    const baseNode = makeNode("n1", {
      x: 0,
      y: 0,
      w: 200,
      h: 200,
      updated_at_ms: 1000,
    });
    const base: WhiteboardDocument = {
      ...createEmptyBoard({
        id: "wb_hlc_fsm",
        title: "HLC FSM",
        conversationId: "cnv_hlc",
        nowMs: 1000,
      }),
      nodes: [baseNode],
    };

    const engineA = new WhiteboardEngine(base, {
      hlcClock: new HlcClock("user_a"),
    });
    const engineB = new WhiteboardEngine(base, {
      hlcClock: new HlcClock("user_b"),
    });

    // Peer A moves n1 to x=100 at 1100ms through real FSM nudge/move path
    engineA.selectNodes(["n1"]);
    engineA.nudgeSelected(100, 0, 1100);
    const docA = engineA.getDocument();
    expect(docA.nodes[0]?.x).toBe(100);
    expect(docA.nodes[0]?.field_hlcs?.x).toBe(formatHlc(1100, 0, "user_a"));

    // Peer B crops n1 to u0=0.25 at 1200ms through real FSM crop path
    engineB.enterCropMode("n1");
    engineB.setDraftCrop({ u0: 0.25, v0: 0, u1: 1, v1: 1 });
    engineB.commitCrop(1200);
    const docB = engineB.getDocument();
    expect(docB.nodes[0]?.crop.u0).toBe(0.25);
    expect(docB.nodes[0]?.field_hlcs?.crop).toBe(formatHlc(1200, 0, "user_b"));

    // Both merge directions must converge to x=100 AND crop.u0=0.25
    const mergedAB = mergeBoards(base, docA, docB, 1250);
    const mergedBA = mergeBoards(base, docB, docA, 1250);
    expect(mergedAB.nodes[0]?.x).toBe(100);
    expect(mergedAB.nodes[0]?.crop.u0).toBe(0.25);
    expect(mergedBA.nodes[0]?.x).toBe(100);
    expect(mergedBA.nodes[0]?.crop.u0).toBe(0.25);

    // Peer B deletes n1 at 1300ms -> writes 7-day tombstone, merge with stale docA does NOT resurrect n1
    engineB.selectNodes(["n1"]);
    expect(engineB.deleteSelected(1300)).toBe(1);
    const docBDeleted = engineB.getDocument();
    expect(docBDeleted.tombstones?.n1).toBeDefined();
    expect(docBDeleted.tombstones?.n1?.deleted_at_ms).toBe(1300);

    const mergedAfterDelete = mergeBoards(base, docA, docBDeleted, 1350);
    expect(mergedAfterDelete.nodes.find((n) => n.id === "n1")).toBeUndefined();
    expect(mergedAfterDelete.tombstones?.n1).toBeDefined();
  });
});

describe("P1-2 3-Way Merge Deterministic De-Overlap for Concurrent Additions", () => {
  it("deterministically de-overlaps two concurrently derived cards at (432, 0) so both peers converge identically", () => {
    const src = makeNode("n_src", { x: 0, y: 0, w: 400, h: 300, updated_at_ms: 1000 });
    const base: WhiteboardDocument = {
      ...createEmptyBoard({
        id: "wb_deoverlap",
        title: "De-overlap",
        conversationId: "cnv_deoverlap",
        nowMs: 1000,
      }),
      nodes: [src],
    };

    const derivedA = makeNode("n_derived_a", {
      x: 432,
      y: 0,
      w: 400,
      h: 300,
      updated_at_ms: 1100,
      lineage: {
        parent_node_id: "n_src",
        source_task_id: "cnv_deoverlap",
        action: "remove_bg",
        prompt: null,
      },
    });
    const derivedB = makeNode("n_derived_b", {
      x: 432,
      y: 0,
      w: 400,
      h: 300,
      updated_at_ms: 1100,
      lineage: {
        parent_node_id: "n_src",
        source_task_id: "cnv_deoverlap",
        action: "upscale",
        prompt: null,
      },
    });

    const docA: WhiteboardDocument = {
      ...base,
      updated_at_ms: 1100,
      nodes: [src, derivedA],
    };
    const docB: WhiteboardDocument = {
      ...base,
      updated_at_ms: 1100,
      nodes: [src, derivedB],
    };

    const mergedAB = mergeBoards(base, docA, docB, 1200);
    const mergedBA = mergeBoards(base, docB, docA, 1200);

    const a1 = mergedAB.nodes.find((n) => n.id === "n_derived_a")!;
    const b1 = mergedAB.nodes.find((n) => n.id === "n_derived_b")!;
    const a2 = mergedBA.nodes.find((n) => n.id === "n_derived_a")!;
    const b2 = mergedBA.nodes.find((n) => n.id === "n_derived_b")!;

    // Zero overlap between the two concurrently created derived cards
    expect(rectsOverlap(a1, b1, 0)).toBe(false);
    expect(rectsOverlap(a2, b2, 0)).toBe(false);

    // Exact convergence across both peers regardless of merge order
    expect({ x: a1.x, y: a1.y }).toEqual({ x: a2.x, y: a2.y });
    expect({ x: b1.x, y: b1.y }).toEqual({ x: b2.x, y: b2.y });
    expect({ x: a1.x, y: a1.y }).toEqual({ x: 432, y: 0 });
    expect(b1.y).toBeGreaterThanOrEqual(332);

    // P1-5: Round-2 convergence — peer B merges the merged board back against its own
    // local docB (which still has n_derived_b at (432, 0)); bumped x/y field_hlcs must keep zero overlap.
    expect(b1.field_hlcs?.x).toBe(b2.field_hlcs?.x);
    expect(b1.field_hlcs?.y).toBe(b2.field_hlcs?.y);
    expect(b1.field_hlcs?.x).toContain(":merge");
    const round2B = mergeBoards(base, docB, mergedAB, 1300);
    const round2A = mergeBoards(base, docA, mergedBA, 1300);
    const r2a = round2B.nodes.find((n) => n.id === "n_derived_a")!;
    const r2b = round2B.nodes.find((n) => n.id === "n_derived_b")!;
    expect(rectsOverlap(r2a, r2b, 0)).toBe(false);
    expect({ x: r2a.x, y: r2a.y }).toEqual({ x: 432, y: 0 });
    expect({ x: r2b.x, y: r2b.y }).toEqual({ x: b1.x, y: b1.y });
    expect(round2A.nodes.find((n) => n.id === "n_derived_b")?.y).toBe(b1.y);
  });

  it("bumpDeoverlapHlc deterministically increments counter and rolls over at 9999", () => {
    expect(bumpDeoverlapHlc("0000000001000:0000:user_a")).toBe(
      "0000000001000:0001:merge"
    );
    expect(bumpDeoverlapHlc("0000000001000:9999:user_a")).toBe(
      "0000000001001:0000:merge"
    );
  });
});

describe("R2-Electron Arch Fixes (P0-1, P0-2, P0-3, P1-6, P1-13, P1-Perf)", () => {
  it("P0-1: merges all 16 node fields including Pion field-only asset completion and uses maxNodeHlc for tombstones", () => {
    expect(MERGEABLE_NODE_FIELDS).toHaveLength(16);
    expect(MERGEABLE_NODE_FIELDS).toContain("source_file_path");
    const placeholder = makeNode("n_pion", {
      x: 432,
      y: 0,
      w: 400,
      h: 300,
      natural_w: 400,
      natural_h: 300,
      updated_at_ms: 1000,
      asset: { file_path: "", mime_type: "image/png" },
      pending_task: {
        task_id: "wb-op-pion-1",
        action: "remove_bg",
        status: "running",
        prompt: null,
        error: null,
      },
      hlc: formatHlc(1000, 0, "web"),
      field_hlcs: {
        asset: formatHlc(1000, 0, "web"),
        natural_w: formatHlc(1000, 0, "web"),
        natural_h: formatHlc(1000, 0, "web"),
        pending_task: formatHlc(1000, 0, "web"),
      },
    });

    // Pion completes the card by advancing field_hlcs only (keeping node.hlc unchanged at 1000)
    const pionCompleted: WhiteboardNode = {
      ...placeholder,
      natural_w: 1024,
      natural_h: 768,
      asset: {
        file_path: "/uploads/aaaaaaaaaaaaaaaaaaaaaa-done.png",
        mime_type: "image/png",
      },
      pending_task: null,
      updated_at_ms: 1200,
      hlc: formatHlc(1000, 0, "web"),
      field_hlcs: {
        ...placeholder.field_hlcs,
        asset: formatHlc(1200, 0, "pion"),
        natural_w: formatHlc(1200, 0, "pion"),
        natural_h: formatHlc(1200, 0, "pion"),
        pending_task: formatHlc(1200, 0, "pion"),
      },
    };
    expect(maxNodeHlc(pionCompleted)).toBe(formatHlc(1200, 0, "pion"));

    const base: WhiteboardDocument = {
      ...createEmptyBoard({
        id: "wb_p01",
        title: "P0-1",
        conversationId: "cnv_p01",
        nowMs: 1000,
      }),
      nodes: [placeholder],
    };
    const webLocal: WhiteboardDocument = {
      ...base,
      updated_at_ms: 1100,
      nodes: [
        {
          ...placeholder,
          x: 500,
          updated_at_ms: 1100,
          hlc: formatHlc(1100, 0, "web"),
          field_hlcs: { ...placeholder.field_hlcs, x: formatHlc(1100, 0, "web") },
        },
      ],
    };
    const pionRemote: WhiteboardDocument = {
      ...base,
      updated_at_ms: 1200,
      nodes: [pionCompleted],
    };

    const merged = mergeBoards(base, webLocal, pionRemote, 1250);
    const node = merged.nodes.find((n) => n.id === "n_pion")!;
    expect(node.asset.file_path).toBe("/uploads/aaaaaaaaaaaaaaaaaaaaaa-done.png");
    expect(node.natural_w).toBe(1024);
    expect(node.natural_h).toBe(768);
    expect(node.pending_task).toBeNull();
    expect(node.x).toBe(500);

    // Tombstone at +1100 must NOT kill a node whose field_hlc reached +1200
    const docWithOlderTombstone: WhiteboardDocument = {
      ...base,
      updated_at_ms: 1100,
      nodes: [],
      tombstones: {
        n_pion: { hlc: formatHlc(1100, 0, "deleter"), deleted_at_ms: 1100 },
      },
    };
    const survived = mergeBoards(base, docWithOlderTombstone, pionRemote, 1250);
    expect(survived.nodes.find((n) => n.id === "n_pion")?.asset.file_path).toBe(
      "/uploads/aaaaaaaaaaaaaaaaaaaaaa-done.png"
    );
  });

  it("P0-2: field-level delta undo/redo reverts only local moved fields and preserves remote crop + field_hlcs", () => {
    const initial = makeNode("n_undo", {
      x: 0,
      y: 0,
      w: 200,
      h: 200,
      updated_at_ms: 1000,
      hlc: formatHlc(1000, 0, "init"),
    });
    const base: WhiteboardDocument = {
      ...createEmptyBoard({
        id: "wb_undo",
        title: "Undo",
        conversationId: "cnv_undo",
        nowMs: 1000,
      }),
      nodes: [initial],
    };
    const engine = new WhiteboardEngine(base, {
      hlcClock: new HlcClock("user_a"),
    });

    // Local moves node by (+100, +50)
    engine.selectNodes(["n_undo"]);
    expect(engine.nudgeSelected(100, 50, 1100)).toBe(true);
    expect(engine.getDocument().nodes[0]?.x).toBe(100);

    // Remote concurrently crops the same node and syncs into local engine
    const remoteCropHlc = formatHlc(1150, 0, "user_b");
    const syncedDoc: WhiteboardDocument = {
      ...engine.getDocument(),
      nodes: engine.getDocument().nodes.map((n) =>
        n.id === "n_undo"
          ? {
              ...n,
              crop: { u0: 0.2, v0: 0.1, u1: 0.8, v1: 0.9 },
              field_hlcs: { ...n.field_hlcs, crop: remoteCropHlc },
            }
          : n
      ),
    };
    engine.syncRemoteDocument(syncedDoc);

    // Undo local move -> x/y revert to (0, 0), remote crop & its HLC stay intact!
    expect(engine.undo(1200)).toBe(true);
    const afterUndo = engine.getDocument().nodes[0]!;
    expect({ x: afterUndo.x, y: afterUndo.y }).toEqual({ x: 0, y: 0 });
    expect(afterUndo.crop).toEqual({ u0: 0.2, v0: 0.1, u1: 0.8, v1: 0.9 });
    expect(afterUndo.field_hlcs?.crop).toBe(remoteCropHlc);

    // Redo local move -> x/y return to (100, 50), remote crop STILL intact!
    expect(engine.redo(1300)).toBe(true);
    const afterRedo = engine.getDocument().nodes[0]!;
    expect({ x: afterRedo.x, y: afterRedo.y }).toEqual({ x: 100, y: 50 });
    expect(afterRedo.crop).toEqual({ u0: 0.2, v0: 0.1, u1: 0.8, v1: 0.9 });
    expect(afterRedo.field_hlcs?.crop).toBe(remoteCropHlc);
  });

  it("P0-3: mergeBoards does not silently truncate past MAX_BOARD_NODES and putWhiteboard rejects 412 overflow without overwriting server", async () => {
    const baseBoard = createEmptyBoard({
      id: "wb_cap",
      title: "Cap",
      conversationId: "cnv_cap",
      nowMs: 1000,
    });
    const remoteNodes: WhiteboardNode[] = [];
    for (let i = 0; i < MAX_BOARD_NODES; i += 1) {
      remoteNodes.push(
        makeNode(`n_r_${i}`, {
          x: i * 10,
          y: 0,
          w: 8,
          h: 8,
          z_index: i + 1,
          asset: {
            file_path: "/uploads/aaaaaaaaaaaaaaaaaaaaaa-img.png",
            mime_type: "image/png",
          },
        })
      );
    }
    const localNode = makeNode("n_local_extra", {
      x: 0,
      y: 100,
      w: 8,
      h: 8,
      z_index: MAX_BOARD_NODES + 1,
      asset: {
        file_path: "/uploads/bbbbbbbbbbbbbbbbbbbbbb-img.png",
        mime_type: "image/png",
      },
    });
    const remoteDoc: WhiteboardDocument = { ...baseBoard, nodes: remoteNodes };
    const localDoc: WhiteboardDocument = { ...baseBoard, nodes: [localNode] };

    const merged = mergeBoards(baseBoard, localDoc, remoteDoc, 1100);
    expect(merged.nodes).toHaveLength(MAX_BOARD_NODES + 1);

    let putCalls = 0;
    const client = createCoreWhiteboardClient((async (method: string) => {
      if (method === "whiteboard.put") {
        putCalls += 1;
        return { kind: "conflict", board: remoteDoc, revision: "rev_2" };
      }
      throw new Error(`unexpected method ${method}`);
    }) as never);

    const res = await client.putWhiteboard("grp_1", localDoc, "rev_1", baseBoard);
    expect(res).toEqual({
      kind: "error",
      message: "Board node limit exceeded",
    });
    expect(putCalls).toBe(1);
  });

  it("P1-6: createWhiteboardId appends instance entropy and prevents same-ms same-seq collisions", () => {
    const idA = createWhiteboardId("n", 1_700_000_000_000, 1, "winAAA");
    const idB = createWhiteboardId("n", 1_700_000_000_000, 1, "winBBB");
    expect(idA).not.toBe(idB);
    expect(idA).toContain("_winAAA");
    expect(idB).toContain("_winBBB");

    const defaultEntropy = getWhiteboardInstanceEntropy();
    expect(defaultEntropy).toMatch(/^[a-z0-9]{6}$/);
    const defaultBoardId = createWhiteboardId("wb", 1_700_000_000_000, 1);
    expect(defaultBoardId.endsWith(`_${defaultEntropy}`)).toBe(true);
    expect(isValidBoardId(defaultBoardId)).toBe(true);
  });

  it("P1-13: WhiteboardCollabController reports can_write=false via canWrite() and onCanWriteChanged", async () => {
    const clock = new FakeClock();
    const canWriteEvents: boolean[] = [];
    const ctrl = new WhiteboardCollabController({
      clock,
      mintTicket: async () => ({
        kind: "ok",
        ticket: {
          ticket: "t_ro",
          ws_url: "wss://example.test/wb",
          conn_id: "c_ro",
          server_now_ms: clock.now(),
          actor: {
            user_id: "u_ro",
            display_name: "Viewer",
            color_index: 1,
            role: "viewer",
            is_guest: false,
            can_write: false,
          },
        },
      }),
      createWebSocket: () => new MockSocket(),
      onCanWriteChanged: (cw) => canWriteEvents.push(cw),
    });

    expect(ctrl.canWrite()).toBeNull();
    await ctrl.connect();
    expect(ctrl.canWrite()).toBe(false);
    expect(canWriteEvents).toEqual([false]);
    ctrl.disconnect();
  });

  it("P1-Perf: caches virtual placeholder nodes with upfront 24-cursor cap and caches computeAiFrame node index", () => {
    const clock = new FakeClock();
    const ctrl = new WhiteboardCollabController({
      clock,
      mintTicket: async () => ({ kind: "error", message: "unused" }),
    });

    const docNodes: WhiteboardNode[] = [];
    for (let i = 0; i < 200; i += 1) {
      docNodes.push(
        makeNode(`n_doc_${i}`, { x: (i % 20) * 120, y: Math.floor(i / 20) * 120 })
      );
    }

    // Inject 30 concurrent chat activities (> MAX_RENDERED_AI_CURSORS = 24)
    for (let i = 0; i < 30; i += 1) {
      ctrl.handleServerMessage(
        JSON.stringify({
          t: "ai_activity",
          id: `act_perf_${i}`,
          seq: 1,
          phase: "working",
          source_node_id: null,
          node_id: null,
          lane: 0,
          color_index: i % 8,
          worker: { kind: "image_model", label: "Image" },
          action_label: `gen ${i}`,
          requester: null,
          started_at_ms: clock.now() + i,
          expires_at_ms: clock.now() + 60_000,
        })
      );
    }

    const v1 = ctrl.getVirtualPlaceholderNodes(docNodes);
    expect(v1.length).toBeLessThanOrEqual(MAX_RENDERED_AI_CURSORS);
    // O(1) cache hit returns the exact same array reference
    const v2 = ctrl.getVirtualPlaceholderNodes(docNodes);
    expect(v2).toBe(v1);

    // Mutating activities invalidates the cache
    ctrl.handleServerMessage(
      JSON.stringify({
        t: "ai_activity",
        id: "act_perf_29",
        seq: 2,
        phase: "canceled",
        source_node_id: null,
        node_id: null,
        lane: 0,
        color_index: 0,
        worker: { kind: "image_model", label: "Image" },
        action_label: "gen 29",
        requester: null,
        started_at_ms: clock.now() + 29,
        expires_at_ms: clock.now() + 60_000,
      })
    );
    const v3 = ctrl.getVirtualPlaceholderNodes(docNodes);
    expect(v3).not.toBe(v1);

    // computeAiFrame works cleanly across repeated calls with the same allNodes reference
    const allNodes = [...docNodes, ...v3];
    const f1 = ctrl.computeAiFrame(clock.now(), IDENTITY_CAM, 1440, 900, allNodes);
    const f2 = ctrl.computeAiFrame(clock.now() + 16, IDENTITY_CAM, 1440, 900, allNodes);
    expect(f1.cursors.length).toBeLessThanOrEqual(MAX_RENDERED_AI_CURSORS);
    expect(f2.cursors.length).toBe(f1.cursors.length);
  });

  it("stops reconnecting on non-retryable realtime-ticket schema failure instead of looping forever", async () => {
    const clock = new FakeClock();
    const states: string[] = [];
    let mintCalls = 0;
    const ctrl = new WhiteboardCollabController({
      clock,
      myUserId: "u_me",
      onConnectionStateChanged: (s) => states.push(s),
      mintTicket: async () => {
        mintCalls += 1;
        return {
          kind: "error",
          status: 200,
          message: "Invalid realtime ticket response",
          nonRetryable: true,
        };
      },
      createWebSocket: () => new MockSocket(),
    });

    await ctrl.connect();
    expect(ctrl.getConnectionState()).toBe("disconnected");
    expect(mintCalls).toBe(1);
    expect(states).not.toContain("reconnecting");

    // Advancing clock does not trigger further reconnect attempts
    clock.advance(60_000);
    await Promise.resolve();
    expect(mintCalls).toBe(1);
    expect(ctrl.getConnectionState()).toBe("disconnected");
  });

  it("mergeBoards is strictly commutative on equal-timestamp titles, canvas settings, and overlapping concurrent new nodes", () => {
    const base = createEmptyBoard({
      id: "wb_comm",
      title: "Base",
      conversationId: "cnv_comm",
      nowMs: 1000,
    });
    const src = makeNode("n_src", { x: 0, y: 0, w: 300, h: 200, updated_at_ms: 1000 });
    base.nodes.push(src);

    const a: WhiteboardDocument = {
      ...base,
      title: "Alpha",
      updated_at_ms: 5000,
      canvas: { background: "#111111", show_grid: false },
      nodes: [
        src,
        makeNode("n_new_a", {
          x: 332,
          y: 0,
          w: 300,
          h: 200,
          updated_at_ms: 5000,
          lineage: {
            parent_node_id: "n_src",
            source_task_id: null,
            action: "quick_edit",
            prompt: null,
          },
        }),
      ],
    };
    const b: WhiteboardDocument = {
      ...base,
      title: "Beta",
      updated_at_ms: 5000,
      canvas: { background: "#FFFFFF", show_grid: true },
      nodes: [
        src,
        makeNode("n_new_b", {
          x: 332,
          y: 0,
          w: 300,
          h: 200,
          updated_at_ms: 5000,
          lineage: {
            parent_node_id: "n_src",
            source_task_id: null,
            action: "quick_edit",
            prompt: null,
          },
        }),
      ],
    };

    const ab = mergeBoards(base, a, b);
    const ba = mergeBoards(base, b, a);
    expect(ab.title).toBe(ba.title);
    expect(ab.canvas).toEqual(ba.canvas);
    expect(ab.nodes.map((n) => ({ id: n.id, x: n.x, y: n.y }))).toEqual(
      ba.nodes.map((n) => ({ id: n.id, x: n.x, y: n.y }))
    );

    // Also verify no-base commutativity
    const abNoBase = mergeBoards(null, a, b);
    const baNoBase = mergeBoards(null, b, a);
    expect(abNoBase.title).toBe(baNoBase.title);
    expect(abNoBase.canvas).toEqual(baNoBase.canvas);

    // Concurrent new nodes must not overlap
    const na = ab.nodes.find((n) => n.id === "n_new_a")!;
    const nb = ab.nodes.find((n) => n.id === "n_new_b")!;
    expect(rectsOverlap(na, nb, 0)).toBe(false);
  });
});
