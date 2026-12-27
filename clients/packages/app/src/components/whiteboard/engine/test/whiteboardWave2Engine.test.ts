import { describe, expect, it, vi } from "vitest";
import {
  canReorderNodes,
  createEmptyBoard,
  findExistingNodeForIncoming,
  FULL_CROP,
  mergeBoards,
  normalizeBatchGridCardSize,
  placeBatchInGrid,
  rectsOverlap,
  stampNodeMutation,
  validateBoard,
  WhiteboardEngine,
  type WhiteboardNode,
} from "../index";

const BASE_TS = 1_798_218_202_000;

function makeNode(overrides: Partial<WhiteboardNode> & { id: string }): WhiteboardNode {
  return {
    kind: "image",
    title: overrides.id,
    x: 0,
    y: 0,
    w: 240,
    h: 180,
    natural_w: 960,
    natural_h: 720,
    z_index: 1,
    locked: false,
    asset: {
      file_path: `/uploads/${"a".repeat(22)}-${overrides.id}.png`,
      mime_type: "image/png",
      source_conversation_id: null,
      source_message_id: null,
      source_attachment_index: null,
    },
    crop: { ...FULL_CROP },
    lineage: {
      parent_node_id: null,
      source_task_id: null,
      action: null,
      prompt: null,
    },
    pending_task: null,
    updated_at_ms: BASE_TS,
    ...overrides,
  };
}

describe("placeBatchInGrid", () => {
  it("normalizes mixed aspect ratios to ~420px long edge clamped to [160, 560]", () => {
    expect(normalizeBatchGridCardSize(1024, 1024)).toEqual({ w: 420, h: 420 });
    expect(normalizeBatchGridCardSize(1920, 1080)).toEqual({ w: 420, h: 236 });
    expect(normalizeBatchGridCardSize(1080, 1920)).toEqual({ w: 236, h: 420 });
    // Ultra-wide clamps short side to 160
    expect(normalizeBatchGridCardSize(3000, 500)).toEqual({ w: 420, h: 160 });
  });

  it("centers 1, 2, 4, and 7 mixed-ratio items around (0, 0) on an empty board with zero overlap", () => {
    const samples = [
      { naturalWidth: 1024, naturalHeight: 1024 },
      { naturalWidth: 1920, naturalHeight: 1080 },
      { naturalWidth: 1080, naturalHeight: 1920 },
      { naturalWidth: 1600, naturalHeight: 1200 },
      { naturalWidth: 800, naturalHeight: 1200 },
      { naturalWidth: 1280, naturalHeight: 720 },
      { naturalWidth: 1000, naturalHeight: 1000 },
    ];

    for (const count of [1, 2, 4, 7]) {
      const batch = samples.slice(0, count);
      const rects = placeBatchInGrid(batch, []);
      expect(rects).toHaveLength(count);

      // Pairwise zero overlap
      for (let i = 0; i < rects.length; i += 1) {
        for (let j = i + 1; j < rects.length; j += 1) {
          expect(rectsOverlap(rects[i]!, rects[j]!, 27)).toBe(false);
        }
      }

      // Bounding box centered around (0, 0) within 1px rounding
      const minX = Math.min(...rects.map((r) => r.x));
      const minY = Math.min(...rects.map((r) => r.y));
      const maxX = Math.max(...rects.map((r) => r.x + r.w));
      const maxY = Math.max(...rects.map((r) => r.y + r.h));
      expect(Math.abs((minX + maxX) / 2)).toBeLessThanOrEqual(1);
      expect(Math.abs((minY + maxY) / 2)).toBeLessThanOrEqual(1);
    }

    // Verify 4 items form 2x2 with top-aligned rows and 28px gap
    const four = placeBatchInGrid(samples.slice(0, 4), []);
    expect(four[0]!.y).toBe(four[1]!.y);
    expect(four[2]!.y).toBe(four[3]!.y);
    expect(four[1]!.x - (four[0]!.x + four[0]!.w)).toBe(28);
    expect(four[2]!.y - (four[0]!.y + Math.max(four[0]!.h, four[1]!.h))).toBe(28);
  });

  it("places batch at (maxX + 64, minY) on a non-empty board without moving existing nodes", () => {
    const existing = [
      makeNode({ id: "old_1", x: -200, y: 50, w: 300, h: 200 }),
      makeNode({ id: "old_2", x: 140, y: -40, w: 260, h: 300 }),
    ];
    const snapshot = existing.map((n) => ({ ...n }));
    const rects = placeBatchInGrid(
      [
        { naturalWidth: 1024, naturalHeight: 1024 },
        { naturalWidth: 1920, naturalHeight: 1080 },
      ],
      existing
    );

    // Existing nodes are untouched
    expect(existing).toEqual(snapshot);

    // maxX = 140 + 260 = 400 -> originX = 464; minY = -40
    expect(rects[0]!.x).toBe(464);
    expect(rects[0]!.y).toBe(-40);
    expect(rects[1]!.y).toBe(-40);
    expect(rects[1]!.x).toBe(464 + rects[0]!.w + 28);
    for (const r of rects) {
      for (const old of existing) {
        expect(rectsOverlap(r, old, 0)).toBe(false);
      }
    }
  });
});

describe("cross-surface source_blob_uuid dedup & schema compatibility", () => {
  it("matches across Router Chat and Task Chat via source_blob_uuid and preserves legacy boards", () => {
    const board = createEmptyBoard({
      id: "wb_blob",
      title: "Blob Dedup",
      conversationId: "cnv1_task",
      nowMs: BASE_TS,
    });
    board.nodes.push(
      makeNode({
        id: "n_router",
        asset: {
          file_path: `/uploads/${"a".repeat(22)}-router.png`,
          mime_type: "image/png",
          source_conversation_id: "cnv1_router",
          source_message_id: "msg_router_1",
          source_attachment_index: 0,
          source_blob_uuid: "blob-uuid-shared-1",
        },
      })
    );

    // Different conversation, different message, different file_path, same blob UUID -> matches!
    const found = findExistingNodeForIncoming(board, {
      file_path: `/uploads/${"b".repeat(22)}-task.png`,
      source_conversation_id: "cnv1_task",
      source_message_id: "msg_task_9",
      source_attachment_index: 2,
      source_blob_uuid: "blob-uuid-shared-1",
    });
    expect(found?.id).toBe("n_router");

    // Different blob UUID -> no false match
    const miss = findExistingNodeForIncoming(board, {
      file_path: "",
      source_conversation_id: "cnv1_task",
      source_message_id: "msg_task_9",
      source_attachment_index: 2,
      source_blob_uuid: "blob-uuid-other",
    });
    expect(miss).toBeNull();

    // validateBoard round-trips source_blob_uuid and accepts legacy nodes without it
    const validated = validateBoard(board);
    expect(validated.ok).toBe(true);
    if (validated.ok) {
      expect(validated.board.nodes[0]?.asset.source_blob_uuid).toBe(
        "blob-uuid-shared-1"
      );
    }
  });
});

function orderIds(engine: WhiteboardEngine): string[] {
  return engine
    .getDocument()
    .nodes.toSorted((x, y) => x.z_index - y.z_index || x.id.localeCompare(y.id))
    .map((n) => n.id);
}

describe("layer reorderNodes & canReorderNodes", () => {
  function createThreeNodeEngine() {
    const board = createEmptyBoard({
      id: "wb_z",
      title: "Z Order",
      conversationId: "cnv1_z",
      nowMs: BASE_TS,
    });
    board.nodes.push(
      makeNode({ id: "a", z_index: 0, x: 0, y: 0 }),
      makeNode({ id: "b", z_index: 1, x: 50, y: 50 }),
      makeNode({ id: "c", z_index: 2, x: 100, y: 100 }),
      makeNode({ id: "d", z_index: 3, x: 150, y: 150 })
    );
    const onCommit = vi.fn();
    const engine = new WhiteboardEngine(board, { onDocumentCommitted: onCommit });
    return { engine, onCommit };
  }

  it("reorders front, forward, backward, and back while preserving multi-select relative order", () => {
    const { engine } = createThreeNodeEngine();

    // Bring [a, c] to front -> [b, d, a, c]
    expect(engine.reorderNodes(["a", "c"], "front", BASE_TS + 10)).toBe(true);
    expect(orderIds(engine)).toEqual(["b", "d", "a", "c"]);

    // Send [a, c] to back -> [a, c, b, d]
    expect(engine.reorderNodes(["a", "c"], "back", BASE_TS + 20)).toBe(true);
    expect(orderIds(engine)).toEqual(["a", "c", "b", "d"]);

    // Bring [a, c] forward 1 step -> [a, b, c, d]? No: a and c move up together:
    // index 1 (c) swaps with index 2 (b) -> [a, b, c, d], then index 0 (a) swaps with index 1 (b) -> [b, a, c, d]
    expect(engine.reorderNodes(["a", "c"], "forward", BASE_TS + 30)).toBe(true);
    expect(orderIds(engine)).toEqual(["b", "a", "c", "d"]);

    // Send [c, d] backward 1 step -> [b, c, d, a]? Wait:
    // current: [b, a, c, d]; i=2 (c) swaps with a -> [b, c, a, d]; i=3 (d) swaps with a -> [b, c, d, a]
    expect(engine.reorderNodes(["c", "d"], "backward", BASE_TS + 40)).toBe(true);
    expect(orderIds(engine)).toEqual(["b", "c", "d", "a"]);
  });

  it("no-ops cleanly at boundaries with zero dirty commits and zero undo entries", () => {
    const { engine, onCommit } = createThreeNodeEngine();

    expect(canReorderNodes(engine.getDocument().nodes, ["d"], "front")).toBe(false);
    expect(canReorderNodes(engine.getDocument().nodes, ["d"], "forward")).toBe(false);
    expect(canReorderNodes(engine.getDocument().nodes, ["c", "d"], "forward")).toBe(
      false
    );
    expect(canReorderNodes(engine.getDocument().nodes, ["a"], "back")).toBe(false);
    expect(canReorderNodes(engine.getDocument().nodes, ["a"], "backward")).toBe(false);
    expect(canReorderNodes(engine.getDocument().nodes, ["a", "b"], "backward")).toBe(
      false
    );

    expect(engine.reorderNodes(["d"], "front", BASE_TS + 10)).toBe(false);
    expect(engine.reorderNodes(["c", "d"], "forward", BASE_TS + 20)).toBe(false);
    expect(engine.reorderNodes(["a", "b"], "backward", BASE_TS + 30)).toBe(false);
    expect(onCommit).not.toHaveBeenCalled();
    expect(engine.canUndo()).toBe(false);
  });

  it("advances only field_hlcs.z_index and supports field-level delta undo/redo without clobbering concurrent moves", () => {
    const { engine } = createThreeNodeEngine();
    const baseDoc = structuredClone(engine.getDocument());

    // Bring 'a' forward -> [b, a, c, d]; only 'a' and 'b' change z_index!
    expect(engine.reorderNodes(["a"], "forward", BASE_TS + 50)).toBe(true);
    expect(orderIds(engine)).toEqual(["b", "a", "c", "d"]);

    const afterLocal = structuredClone(engine.getDocument());
    const nodeA = afterLocal.nodes.find((n) => n.id === "a")!;
    const nodeC = afterLocal.nodes.find((n) => n.id === "c")!;
    expect(nodeA.field_hlcs?.z_index).toBeTruthy();
    expect(nodeA.field_hlcs?.z_index).not.toBe(nodeA.field_hlcs?.x);
    // Unchanged node 'c' did not get a new z_index HLC
    expect(nodeC.z_index).toBe(2);

    // Concurrent peer moved 'a' to x=500 with a newer x HLC (stamped properly via stampNodeMutation)
    const remoteDoc = structuredClone(baseDoc);
    const remoteIdx = remoteDoc.nodes.findIndex((n) => n.id === "a");
    const baseA = baseDoc.nodes[remoteIdx]!;
    const movedA = { ...structuredClone(baseA), x: 500, updated_at_ms: BASE_TS + 60 };
    remoteDoc.nodes[remoteIdx] = stampNodeMutation(
      baseA,
      movedA,
      `${String(BASE_TS + 60).padStart(13, "0")}:0001:peer`
    );

    const merged = mergeBoards(baseDoc, afterLocal, remoteDoc);
    const mergedA = merged.nodes.find((n) => n.id === "a")!;
    expect(mergedA.x).toBe(500); // peer move preserved!
    expect(mergedA.z_index).toBe(1); // local z_index reorder preserved!

    // Undo / Redo restores exact z-order
    expect(engine.undo(BASE_TS + 70)).toBe(true);
    expect(orderIds(engine)).toEqual(["a", "b", "c", "d"]);
    expect(engine.redo(BASE_TS + 80)).toBe(true);
    expect(orderIds(engine)).toEqual(["b", "a", "c", "d"]);
  });
});
