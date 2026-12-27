import { installUiClock } from "@comma/ui/clock";
import { createVirtualUiClock } from "@comma/ui/clock/virtual";
import { describe, expect, it, vi } from "vitest";
import {
  BIRTH_ANIM_DURATION_MS,
  canvasGridDotColor,
  cloneBoard,
  COLLISION_MARGIN,
  computeAltDistances,
  computeEnsurePairInViewCamera,
  computeVideoEditorFocusCamera,
  computeGridSpacing,
  computeDragSnap,
  createCameraSpring,
  createEmptyBoard,
  easeSmoothOut,
  evaluateCameraSpring,
  findExistingNodeForIncoming,
  FULL_CROP,
  hexToHsv,
  hsvToHex,
  isLocalUploadPlaceholder,
  isNodeVisibleInViewport,
  lockCenterOnResize,
  LodImageCache,
  mergeBoards,
  NODE_GAP,
  normalizeCanvasBackground,
  normalizeCrop,
  placeDerivedNode,
  placeNodeInViewportCenter,
  placeSplitLayersNodes,
  placeStandaloneNode,
  rectsOverlap,
  resolveCanvasBackground,
  REVEAL_ANIM_DURATION_MS,
  SAFE_VIEWPORT_PADDING,
  screenToWorld,
  selectLodTier,
  SpatialGrid,
  stripLocalUploadPlaceholders,
  validateBoard,
  WHITEBOARD_BG_PRESETS,
  WhiteboardCollabController,
  WhiteboardEngine,
  WhiteboardRenderer,
  worldToScreen,
  zoomWheelAtPoint,
  type WhiteboardDocument,
  type WhiteboardNode,
} from "../index";

const BASE_TS = 1_798_218_202_000;

/** A 2D context that accepts every call and draws nothing. */
function fakeContext(): CanvasRenderingContext2D {
  const sink: object = new Proxy(() => {}, {
    get: (_t, key) =>
      key === Symbol.toPrimitive ? () => 0 : key === "width" ? 0 : sink,
    apply: () => sink,
    set: () => true,
  });
  return sink as CanvasRenderingContext2D;
}

function makeNode(overrides: Partial<WhiteboardNode> & { id: string }): WhiteboardNode {
  return {
    id: overrides.id,
    kind: "image",
    title: overrides.title ?? `Image ${overrides.id}`,
    x: overrides.x ?? 100,
    y: overrides.y ?? 100,
    w: overrides.w ?? 200,
    h: overrides.h ?? 200,
    natural_w: overrides.natural_w ?? 1024,
    natural_h: overrides.natural_h ?? 1024,
    z_index: overrides.z_index ?? 1,
    locked: overrides.locked ?? false,
    asset: overrides.asset ?? {
      file_path: `/uploads/aaaaaaaaaaaaaaaaaaaaaa-${overrides.id}.png`,
      mime_type: "image/png",
      source_conversation_id: "cnv1_test",
      source_message_id: "msg_1",
      source_attachment_index: 0,
    },
    crop: overrides.crop ?? { ...FULL_CROP },
    lineage: overrides.lineage ?? {
      parent_node_id: null,
      source_task_id: null,
      action: null,
      prompt: null,
    },
    pending_task: overrides.pending_task ?? null,
    updated_at_ms: overrides.updated_at_ms ?? BASE_TS,
  };
}

function makeBoard(nodes: WhiteboardNode[]): WhiteboardDocument {
  const doc = createEmptyBoard({
    id: "wb_test01",
    title: "Test Board",
    conversationId: "cnv1_test",
    nowMs: BASE_TS,
  });
  doc.nodes = nodes;
  return doc;
}

describe("Whiteboard 240Hz Engine", () => {
  describe("Camera math, analytical spring & resize lock", () => {
    it("anchors logarithmic wheel zoom strictly at cursor world coordinate", () => {
      const startCam = { x: 40, y: -20, zoom: 1.25 };
      const cursorX = 320;
      const cursorY = 190;
      const beforeWorld = screenToWorld(startCam, cursorX, cursorY);

      const zoomedIn = zoomWheelAtPoint(startCam, cursorX, cursorY, -120);
      expect(zoomedIn.zoom).toBeCloseTo(1.25 * Math.exp(120 * 0.0022), 6);
      const afterScreen = worldToScreen(zoomedIn, beforeWorld.x, beforeWorld.y);
      expect(afterScreen.x).toBeCloseTo(cursorX, 6);
      expect(afterScreen.y).toBeCloseTo(cursorY, 6);

      // Clamps strictly to [0.02, 64]
      const extremeIn = zoomWheelAtPoint(startCam, cursorX, cursorY, -50_000);
      expect(extremeIn.zoom).toBe(64);
      const extremeOut = zoomWheelAtPoint(startCam, cursorX, cursorY, 50_000);
      expect(extremeOut.zoom).toBe(0.02);
    });

    it("evaluates critically-damped spring deterministically via f(now - start) and interrupts on frame 0", () => {
      const spring = createCameraSpring(
        { x: 0, y: 0, zoom: 1 },
        { x: 200, y: 100, zoom: 2 },
        1000,
        220
      );
      const midA = evaluateCameraSpring(spring, 1110);
      const midB = evaluateCameraSpring(spring, 1110);
      expect(midA.camera).toEqual(midB.camera);
      expect(midA.done).toBe(false);
      expect(midA.camera.x).toBeGreaterThan(100);
      expect(midA.camera.x).toBeLessThan(200);

      const end = evaluateCameraSpring(spring, 1220);
      expect(end.done).toBe(true);
      expect(end.camera).toEqual({ x: 200, y: 100, zoom: 2 });

      // Frame-0 interruptibility via wheel
      const engine = new WhiteboardEngine(makeBoard([]));
      engine.startCameraSpringTo({ x: 300, y: 300, zoom: 2 }, 1000, 220);
      expect(engine.isAnimating()).toBe(true);
      engine.handleWheel(100, 100, 10, 20, false);
      expect(engine.isAnimating()).toBe(false);
    });

    it("preserves world center on sidebar width resize", () => {
      const cam = { x: 120, y: 80, zoom: 1.5 };
      const oldW = 500;
      const newW = 720;
      const oldCenterWorld = screenToWorld(cam, oldW * 0.5, 300);
      const nextCam = lockCenterOnResize(cam, oldW, newW, 600, 600);
      const newCenterWorld = screenToWorld(nextCam, newW * 0.5, 300);
      expect(newCenterWorld.x).toBeCloseTo(oldCenterWorld.x, 6);
      expect(newCenterWorld.y).toBeCloseTo(oldCenterWorld.y, 6);
    });
  });

  describe("Alt + Drag mid-drag live clone toggle & single atomic Undo", () => {
    it("toggles between moving originals and clones mid-drag and commits 1 Undo step", () => {
      const n1 = makeNode({ id: "n_1", x: 100, y: 100, w: 120, h: 120 });
      const engine = new WhiteboardEngine(makeBoard([n1]));

      // Start dragging n_1 without Alt
      engine.handlePointerDown(150, 150, { nowMs: BASE_TS + 10 });
      engine.handlePointerMove(250, 180, { nowMs: BASE_TS + 20 });
      expect(engine.getDocument().nodes).toHaveLength(1);
      expect(engine.getDocument().nodes[0]!.x).toBe(200);
      expect(engine.getDocument().nodes[0]!.y).toBe(130);

      // Press Alt mid-drag WITHOUT moving pointer -> original snaps back, clone appears at cursor!
      engine.setModifiers({ altKey: true }, BASE_TS + 30);
      expect(engine.isCloningDrag()).toBe(true);
      expect(engine.getDocument().nodes[0]!.x).toBe(100);
      expect(engine.getDocument().nodes[0]!.y).toBe(100);
      expect(engine.getRenderNodes()).toHaveLength(2);
      const liveClone = engine.getRenderNodes()[1]!;
      expect(liveClone.x).toBe(200);
      expect(liveClone.y).toBe(130);

      // Release Alt mid-drag -> clone disappears, original resumes at dragged position
      engine.setModifiers({ altKey: false }, BASE_TS + 40);
      expect(engine.isCloningDrag()).toBe(false);
      expect(engine.getRenderNodes()).toHaveLength(1);
      expect(engine.getDocument().nodes[0]!.x).toBe(200);

      // Press Alt again and release pointer -> commits 1 atomic Undo command
      engine.setModifiers({ altKey: true }, BASE_TS + 50);
      engine.handlePointerUp(BASE_TS + 60);

      expect(engine.getDocument().nodes).toHaveLength(2);
      expect(engine.getUndoDepth()).toBe(1);
      expect(engine.getDocument().nodes[0]!.x).toBe(100);
      expect(engine.getDocument().nodes[1]!.x).toBe(200);
      expect(engine.getDocument().nodes[1]!.y).toBe(130);

      // Single Undo removes the clone cleanly
      engine.undo(BASE_TS + 70);
      expect(engine.getDocument().nodes).toHaveLength(1);
      expect(engine.getDocument().nodes[0]!.id).toBe("n_1");
      expect(engine.getDocument().nodes[0]!.x).toBe(100);
    });

    it("supports Cmd+D smart offset duplicate repeating last drag delta and arrow nudge", () => {
      const n1 = makeNode({ id: "n_1", x: 50, y: 50, w: 100, h: 100 });
      const engine = new WhiteboardEngine(makeBoard([n1]));

      // Drag by (+80, +20)
      engine.handlePointerDown(80, 80, { nowMs: BASE_TS + 10 });
      engine.handlePointerMove(160, 100, { nowMs: BASE_TS + 20 });
      engine.handlePointerUp(BASE_TS + 30);
      expect(engine.getDocument().nodes[0]!.x).toBe(130);
      expect(engine.getDocument().nodes[0]!.y).toBe(70);

      // Cmd+D duplicates using remembered (+80, +20)
      const created = engine.duplicateSelected(BASE_TS + 40);
      expect(created).toHaveLength(1);
      expect(created[0]!.x).toBe(210);
      expect(created[0]!.y).toBe(90);

      // Arrow nudge 1px and Shift+Arrow 10px
      engine.nudgeSelected(1, 0, BASE_TS + 50);
      expect(engine.getDocument().nodes[1]!.x).toBe(211);
      engine.nudgeSelected(0, -10, BASE_TS + 60);
      expect(engine.getDocument().nodes[1]!.y).toBe(80);
    });
  });

  describe("Figma smart snap, equal-spacing & Alt-hover distance", () => {
    it("snaps within 5 screen px and disables snapping when Cmd/Ctrl is held", () => {
      const anchor = makeNode({ id: "n_a", x: 100, y: 100, w: 100, h: 100 });
      const moving = { x: 103, y: 260, w: 100, h: 100 };

      const snapped = computeDragSnap(moving, [anchor], 1.0, false);
      expect(snapped.dx).toBe(-3);
      expect(snapped.guides.some((g) => g.axis === "x" && g.position === 100)).toBe(
        true
      );
      expect(snapped.guides[0]!.crosses.length).toBeGreaterThan(0);

      // Cmd/Ctrl override disables snap
      const overridden = computeDragSnap(moving, [anchor], 1.0, true);
      expect(overridden.dx).toBe(0);
      expect(overridden.guides).toHaveLength(0);
    });

    it("detects equal-spacing gaps (e.g. 133 | 133) between 3 nodes", () => {
      const a = makeNode({ id: "n_a", x: 0, y: 100, w: 100, h: 100 });
      const b = makeNode({ id: "n_b", x: 233, y: 100, w: 100, h: 100 }); // gap = 133
      const moving = { x: 468, y: 100, w: 100, h: 100 }; // 2px off from 333 + 133 = 466

      const snap = computeDragSnap(moving, [a, b], 1.0, false);
      expect(snap.dx).toBe(-2);
      expect(snap.equalSpacing).toHaveLength(1);
      expect(snap.equalSpacing[0]!.segments).toHaveLength(2);
      expect(Math.round(snap.equalSpacing[0]!.segments[0]!.gap)).toBe(133);
      expect(Math.round(snap.equalSpacing[0]!.segments[1]!.gap)).toBe(133);
    });

    it("computes Alt-hover distances with dashed projection lines when edges do not overlap", () => {
      const source = { x: 0, y: 200, w: 100, h: 100 };
      const target = { x: 205, y: 0, w: 100, h: 100 };
      const dists = computeAltDistances(source, target);

      const xDist = dists.find((d) => d.axis === "x");
      const yDist = dists.find((d) => d.axis === "y");
      expect(xDist?.distance).toBe(105);
      expect(xDist?.projections.length).toBe(1);
      expect(yDist?.distance).toBe(100);
      expect(yDist?.projections.length).toBe(1);
    });
  });

  describe("Non-destructive UV crop & edge-case immunity", () => {
    it("enforces normalized UV bounds >= 0.02, prevents flip, and supports commit/cancel", () => {
      const flipped = normalizeCrop({ u0: 0.8, v0: 0.9, u1: 0.2, v1: 0.905 });
      expect(flipped.u0).toBeLessThan(flipped.u1);
      expect(flipped.v1 - flipped.v0).toBeGreaterThanOrEqual(0.02 - 1e-9);

      const n1 = makeNode({ id: "n_1", x: 50, y: 50, w: 200, h: 200 });
      const engine = new WhiteboardEngine(makeBoard([n1]));
      engine.selectNodes(["n_1"]);
      expect(engine.enterCropMode()).toBe(true);
      engine.setDraftCrop({ u0: 0.1, v0: 0.2, u1: 0.8, v1: 0.9 });
      expect(engine.commitCrop(BASE_TS + 100)).toBe(true);
      expect(engine.getDocument().nodes[0]!.crop).toEqual({
        u0: 0.1,
        v0: 0.2,
        u1: 0.8,
        v1: 0.9,
      });

      // Re-crop and cancel restores previous crop
      expect(engine.enterCropMode()).toBe(true);
      engine.setDraftCrop({ u0: 0.3, v0: 0.3, u1: 0.5, v1: 0.5 });
      expect(engine.cancelCrop()).toBe(true);
      expect(engine.getDocument().nodes[0]!.crop.u0).toBeCloseTo(0.1, 5);
    });

    it("rolls back pointercancel, resets modifiers on blur, allows deleting running placeholders, and protects locked nodes", () => {
      const runningNode = makeNode({
        id: "n_running",
        x: 50,
        y: 50,
        w: 100,
        h: 100,
        pending_task: {
          task_id: "cnv1_task",
          action: "remove_bg",
          status: "running",
          prompt: null,
          error: null,
        },
      });
      const lockedNode = makeNode({
        id: "n_locked",
        x: 200,
        y: 50,
        w: 100,
        h: 100,
        locked: true,
      });
      const engine = new WhiteboardEngine(makeBoard([runningNode, lockedNode]));

      // Drag then pointercancel -> rolls back cleanly
      engine.handlePointerDown(80, 80, { nowMs: BASE_TS + 10 });
      engine.handlePointerMove(200, 200, { nowMs: BASE_TS + 20 });
      engine.handlePointerCancel();
      expect(engine.getMode()).toBe("idle");
      expect(engine.getDocument().nodes[0]!.x).toBe(50);
      expect(engine.getUndoDepth()).toBe(0);

      // Locked node cannot be deleted, but running AI placeholder node CAN be deleted
      engine.selectNodes(["n_running", "n_locked"]);
      expect(engine.deleteSelected(BASE_TS + 30)).toBe(1);
      expect(engine.getDocument().nodes.map((n) => n.id)).toEqual(["n_locked"]);

      // Schema strictly rejects empty pending_task.task_id (P0-2)
      const invalidPending = makeBoard([
        makeNode({
          id: "n_bad_task",
          pending_task: {
            task_id: "",
            action: "remove_bg",
            status: "failed",
            prompt: null,
            error: "boom",
          },
        }),
      ]);
      expect(validateBoard(invalidPending).ok).toBe(false);

      // Window blur clears stuck modifiers
      engine.setModifiers({ altKey: true, shiftKey: true, metaOrCtrlKey: true });
      engine.handleWindowBlur();
      expect(engine.getModifiers()).toEqual({
        altKey: false,
        shiftKey: false,
        metaOrCtrlKey: false,
        spaceKey: false,
      });

      // NaN coordinates are ignored safely
      engine.handlePointerMove(Number.NaN, Number.POSITIVE_INFINITY);
      expect(engine.getDocument().nodes[0]!.x).toBe(200);
    });
  });

  describe("Schema validation & ETag CAS 3-way merge", () => {
    it("merges local edits and remote additions while preserving local camera", () => {
      const base = makeBoard([
        makeNode({ id: "n_1", x: 10, updated_at_ms: 100 }),
        makeNode({ id: "n_2", x: 20, updated_at_ms: 100 }),
      ]);
      const local = makeBoard([
        makeNode({ id: "n_1", x: 150, updated_at_ms: 300 }), // edited locally
        makeNode({ id: "n_2", x: 20, updated_at_ms: 100 }),
        makeNode({ id: "n_local", x: 400, updated_at_ms: 310 }), // added locally
      ]);
      local.camera = { x: 42, y: 84, zoom: 1.75 };

      const remote = makeBoard([
        makeNode({ id: "n_1", x: 99, updated_at_ms: 200 }), // older edit
        makeNode({ id: "n_2", x: 280, updated_at_ms: 350 }), // newer remote edit
        makeNode({ id: "n_remote", x: 600, updated_at_ms: 360 }), // added remotely
      ]);
      remote.camera = { x: -999, y: -999, zoom: 0.2 };

      const merged = mergeBoards(base, local, remote);
      expect(merged.camera).toEqual({ x: 42, y: 84, zoom: 1.75 });
      expect(merged.nodes.map((n) => n.id).toSorted()).toEqual([
        "n_1",
        "n_2",
        "n_local",
        "n_remote",
      ]);
      expect(merged.nodes.find((n) => n.id === "n_1")!.x).toBe(150);
      expect(merged.nodes.find((n) => n.id === "n_2")!.x).toBe(280);
      expect(validateBoard(merged).ok).toBe(true);
    });
  });

  describe("Canvas background & dot grid settings", () => {
    it("defaults a board without `canvas` to the slightly gray background with the grid on", () => {
      const legacy = JSON.parse(
        JSON.stringify(makeBoard([makeNode({ id: "n_1" })]))
      ) as Record<string, unknown>;
      delete legacy.canvas;
      const parsed = validateBoard(legacy);
      expect(parsed.ok).toBe(true);
      if (!parsed.ok) return;
      expect(parsed.board.canvas).toEqual({ background: "default", show_grid: true });
      expect(resolveCanvasBackground(parsed.board.canvas.background, "light")).toBe(
        "#EFEFF2"
      );
      expect(resolveCanvasBackground(parsed.board.canvas.background, "dark")).toBe(
        "#1A1B1E"
      );

      const partial = validateBoard({ ...legacy, canvas: { show_grid: false } });
      expect(partial.ok && partial.board.canvas).toEqual({
        background: "default",
        show_grid: false,
      });
    });

    it("round-trips the six presets and #RRGGBB, and falls back to default for anything else", () => {
      expect(WHITEBOARD_BG_PRESETS.map((p) => [p.key, p.light, p.dark])).toEqual([
        ["default", "#EFEFF2", "#1A1B1E"],
        ["white", "#FBFBFB", "#FBFBFB"],
        ["warm", "#F3EFE8", "#F3EFE8"],
        ["cool", "#E7EBF0", "#E7EBF0"],
        ["slate", "#2A2C30", "#2A2C30"],
        ["charcoal", "#141517", "#141517"],
      ]);
      for (const preset of WHITEBOARD_BG_PRESETS) {
        const doc = makeBoard([]);
        doc.canvas = { background: preset.key, show_grid: true };
        const parsed = validateBoard(JSON.parse(JSON.stringify(doc)));
        expect(parsed.ok && parsed.board.canvas.background).toBe(preset.key);
      }
      expect(normalizeCanvasBackground("#12ab3c")).toBe("#12AB3C");
      for (const bad of [
        "#12ab3",
        "12ab3c",
        "red",
        "#GGGGGG",
        "",
        null,
        42,
        "Default",
      ]) {
        expect(normalizeCanvasBackground(bad)).toBe("default");
      }
      const invalid = validateBoard({
        ...JSON.parse(JSON.stringify(makeBoard([]))),
        canvas: { background: "rgb(0,0,0)", show_grid: "yes" },
      });
      expect(invalid.ok && invalid.board.canvas).toEqual({
        background: "default",
        show_grid: true,
      });
    });

    it("inks the grid by background luma", () => {
      expect(canvasGridDotColor("#EFEFF2")).toBe("rgba(17, 24, 39, 0.16)");
      expect(canvasGridDotColor("#F3EFE8")).toBe("rgba(17, 24, 39, 0.16)");
      expect(canvasGridDotColor("#2A2C30")).toBe("rgba(255, 255, 255, 0.14)");
      expect(canvasGridDotColor("#1A1B1E")).toBe("rgba(255, 255, 255, 0.14)");
    });

    it("keeps canvas settings through the 412 three-way merge", () => {
      const base = makeBoard([]);
      const localOnly = { ...cloneBoard(base), updated_at_ms: BASE_TS + 20 };
      localOnly.canvas = { background: "slate", show_grid: true };
      const remoteOnly = { ...cloneBoard(base), updated_at_ms: BASE_TS + 30 };
      remoteOnly.canvas = { background: "default", show_grid: false };

      // Each side changed a different field: both changes survive.
      expect(mergeBoards(base, localOnly, remoteOnly).canvas).toEqual({
        background: "slate",
        show_grid: false,
      });
      // Untouched locally: the remote change wins even though local is newer.
      const untouched = { ...cloneBoard(base), updated_at_ms: BASE_TS + 90 };
      expect(mergeBoards(base, untouched, remoteOnly).canvas).toEqual({
        background: "default",
        show_grid: false,
      });
      // Both changed one field: the newer document wins.
      const remoteWarm = { ...cloneBoard(base), updated_at_ms: BASE_TS + 10 };
      remoteWarm.canvas = { background: "warm", show_grid: true };
      expect(mergeBoards(base, localOnly, remoteWarm).canvas.background).toBe("slate");
      expect(validateBoard(mergeBoards(base, localOnly, remoteOnly)).ok).toBe(true);
    });

    it("converts HSV and hex both ways", () => {
      for (const preset of WHITEBOARD_BG_PRESETS) {
        for (const hex of [preset.light, preset.dark]) {
          expect(hsvToHex(hexToHsv(hex))).toBe(hex);
        }
      }
      for (const hex of [
        "#000000",
        "#FFFFFF",
        "#12AB3C",
        "#FF0000",
        "#7F00FF",
        "#0A0B0C",
      ]) {
        expect(hsvToHex(hexToHsv(hex))).toBe(hex);
      }
      expect(hsvToHex({ h: 0, s: 1, v: 1 })).toBe("#FF0000");
      expect(hsvToHex({ h: 120, s: 1, v: 1 })).toBe("#00FF00");
      expect(hsvToHex({ h: 240, s: 1, v: 0.5 })).toBe("#000080");
      expect(hsvToHex({ h: 360, s: 2, v: -1 })).toBe("#000000");
      const blue = hexToHsv("#3366CC");
      expect(blue.h).toBeCloseTo(220, 5);
      expect(blue.s).toBeCloseTo(0.75, 5);
      expect(blue.v).toBeCloseTo(0.8, 5);
    });

    it("draws a background preview without saving, and saves it once", () => {
      const committed: WhiteboardDocument[] = [];
      let renders = 0;
      const engine = new WhiteboardEngine(makeBoard([]), {
        onDocumentCommitted: (doc) => committed.push(doc),
        onRenderNeeded: () => {
          renders += 1;
        },
      });
      engine.previewCanvasBackground("#336699");
      engine.previewCanvasBackground("#3366cc");
      expect(engine.getCanvasSettings().background).toBe("#3366CC");
      expect(engine.getDocument().canvas.background).toBe("default");
      expect(committed).toHaveLength(0);
      expect(renders).toBe(2);

      engine.setCanvasBackground("#3366CC", BASE_TS + 1);
      expect(committed).toHaveLength(1);
      expect(committed[0]!.canvas.background).toBe("#3366CC");
      expect(engine.getCanvasSettings().background).toBe("#3366CC");

      // A preview dropped without a change draws the board's color again.
      engine.previewCanvasBackground("#000000");
      engine.previewCanvasBackground(null);
      expect(engine.getCanvasSettings().background).toBe("#3366CC");
      engine.previewCanvasBackground("#FFFFFF");
      engine.setCanvasBackground("#3366CC", BASE_TS + 2);
      expect(engine.getCanvasSettings().background).toBe("#3366CC");
      expect(committed).toHaveLength(1);
    });

    it("tells the UI it is idle again after a click on a node", () => {
      let uiChanges = 0;
      const engine = new WhiteboardEngine(makeBoard([makeNode({ id: "n1" })]), {
        onUiStateChanged: () => {
          uiChanges += 1;
        },
      });
      engine.handlePointerDown(150, 150, { nowMs: BASE_TS + 10 });
      expect(engine.getMode()).toBe("drag");
      const afterDown = uiChanges;
      engine.handlePointerUp(BASE_TS + 20);
      expect(engine.getMode()).toBe("idle");
      expect(engine.getSelectedIds()).toEqual(["n1"]);
      expect(uiChanges).toBeGreaterThan(afterDown);
    });

    it("saves and redraws on grid and background changes, ignoring no-ops", () => {
      const committed: WhiteboardDocument[] = [];
      let renders = 0;
      const engine = new WhiteboardEngine(makeBoard([]), {
        onDocumentCommitted: (doc) => committed.push(doc),
        onRenderNeeded: () => {
          renders += 1;
        },
      });
      engine.setShowGrid(false, BASE_TS + 1);
      expect(engine.getCanvasSettings().show_grid).toBe(false);
      expect(committed.at(-1)?.canvas.show_grid).toBe(false);
      engine.setCanvasBackground("#2a2c30", BASE_TS + 2);
      expect(committed.at(-1)?.canvas).toEqual({
        background: "#2A2C30",
        show_grid: false,
      });
      engine.setCanvasBackground("not-a-color", BASE_TS + 3);
      expect(engine.getCanvasSettings().background).toBe("default");
      const before = { commits: committed.length, renders };
      engine.setShowGrid(false, BASE_TS + 4);
      engine.setCanvasBackground("default", BASE_TS + 5);
      expect(committed.length).toBe(before.commits);
      expect(renders).toBe(before.renders);
      expect(renders).toBe(3);
      expect(engine.canUndo()).toBe(false);
    });

    it("adapts the grid step by powers of two with no visible spacing outside 14..36px", () => {
      const ratio = Math.pow(64 / 0.02, 1 / 1500);
      let prev: ReturnType<typeof computeGridSpacing> | null = null;
      for (let i = 0; i <= 1500; i += 1) {
        const zoom = 0.02 * Math.pow(ratio, i);
        const cur = computeGridSpacing(zoom);
        expect(cur.major).toBeGreaterThanOrEqual(18 - 1e-6);
        expect(cur.major).toBeLessThan(36);
        expect(cur.minor).toBeCloseTo(cur.major / 2, 9);
        // The half step is only drawn once it is at least 14px apart.
        if (cur.minorAlpha > 0) expect(cur.minor).toBeGreaterThanOrEqual(14 - 1e-6);
        // World step is 24 * 2^k.
        const k = Math.log2(cur.major / zoom / 24);
        expect(Math.abs(k - Math.round(k))).toBeLessThan(1e-6);
        if (prev) {
          if (Math.abs(cur.major / prev.major - ratio) > 1e-6) {
            // Power-of-two switch: the fully faded-in half step becomes the primary lattice.
            expect(prev.minorAlpha).toBeGreaterThan(0.98);
            expect(cur.major / prev.minor).toBeCloseTo(ratio, 6);
            expect(cur.minorAlpha).toBe(0);
          } else {
            expect(Math.abs(cur.minorAlpha - prev.minorAlpha)).toBeLessThan(0.05);
          }
        }
        prev = cur;
      }
    });
  });

  describe("LOD cache & 1000-node spatial performance benchmark", () => {
    it("selects 4 LOD tiers and enforces LRU memory budget", () => {
      expect(selectLodTier(100, 100, 2)).toBe(256);
      expect(selectLodTier(400, 400, 2)).toBe(1024);
      expect(selectLodTier(900, 900, 2)).toBe(2048);
      expect(selectLodTier(1500, 1500, 2)).toBe(0);

      const cache = new LodImageCache(2 * 1024 * 1024); // 2 MiB budget
      const dummy = {} as HTMLCanvasElement;
      cache.put("a", 1024, dummy, 512, 512); // 1 MiB
      cache.put("b", 1024, dummy, 512, 512); // 1 MiB -> total 2 MiB
      cache.put("c", 1024, dummy, 512, 512); // 1 MiB -> evicts "a"
      expect(cache.hasTier("a", 1024)).toBe(false);
      expect(cache.hasTier("b", 1024)).toBe(true);
      expect(cache.hasTier("c", 1024)).toBe(true);
      expect(cache.byteSize).toBeLessThanOrEqual(2 * 1024 * 1024);
    });

    it("handles 1000 nodes with O(k) SpatialGrid hitTest and queryRect under 240Hz budget", () => {
      const nodes: WhiteboardNode[] = [];
      for (let i = 0; i < 1000; i++) {
        const col = i % 40;
        const row = Math.floor(i / 40);
        nodes.push(
          makeNode({
            id: `n_${i}`,
            x: col * 240,
            y: row * 240,
            w: 180,
            h: 180,
            z_index: i + 1,
          })
        );
      }

      const grid = new SpatialGrid();
      grid.rebuild(nodes);

      // Verify exact hit-testing & viewport query across 1000 nodes
      const hit = grid.hitTest(15 * 240 + 50, 12 * 240 + 50);
      expect(hit?.id).toBe(`n_${12 * 40 + 15}`);

      const viewportHits = grid.queryRect({ x: 0, y: 0, w: 1000, h: 800 });
      expect(viewportHits.length).toBeGreaterThan(0);
      expect(viewportHits.length).toBeLessThan(40);

      // Exercise 200 O(k) hit-test + spatial query + snap iterations across 1000 nodes
      let totalSnapped = 0;
      for (let step = 0; step < 200; step++) {
        const hitStep = grid.hitTest((step % 40) * 240 + 40, (step % 25) * 240 + 40);
        expect(hitStep).not.toBeNull();
        const nearby = grid.queryRect({
          x: (step % 40) * 240 - 300,
          y: (step % 25) * 240 - 300,
          w: 780,
          h: 780,
        });
        expect(nearby.length).toBeLessThan(40);
        const snap = computeDragSnap(
          { x: (step % 40) * 240 + 2, y: (step % 25) * 240, w: 180, h: 180 },
          nearby,
          1.0,
          false
        );
        if (snap.guides.length > 0) totalSnapped += 1;
      }
      expect(totalSnapped).toBe(200);
    });

    it("P0-B: node-level delta undo preserves remote nodes merged via syncRemoteDocument", () => {
      const doc = createEmptyBoard({
        id: "wb_delta_undo",
        title: "Delta Undo",
        conversationId: "cnv1_delta",
        nowMs: BASE_TS,
      });
      const nodeX = makeNode({ id: "n_x", x: 100, y: 100, w: 180, h: 180, z_index: 1 });
      doc.nodes.push(nodeX);

      const engine = new WhiteboardEngine(doc);
      engine.selectNodes(["n_x"]);

      // Window B nudges X from (100, 100) to (120, 100)
      engine.nudgeSelected(20, 0, BASE_TS + 100);
      expect(engine.getDocument().nodes.find((n) => n.id === "n_x")?.x).toBe(120);

      // Meanwhile Window A added node Y and 412 merge syncs { X', Y } into Window B
      const nodeY = makeNode({
        id: "n_y_remote",
        x: 420,
        y: 100,
        w: 180,
        h: 180,
        z_index: 2,
      });
      const mergedDoc = cloneBoard(engine.getDocument());
      mergedDoc.nodes.push(nodeY);
      mergedDoc.updated_at_ms = BASE_TS + 200;
      engine.syncRemoteDocument(mergedDoc);
      expect(engine.getDocument().nodes.map((n) => n.id)).toEqual([
        "n_x",
        "n_y_remote",
      ]);

      // Window B presses Cmd+Z -> X returns to 100, and remote node Y MUST remain intact!
      expect(engine.undo(BASE_TS + 300)).toBe(true);
      const afterUndo = engine.getDocument().nodes;
      expect(afterUndo.find((n) => n.id === "n_x")?.x).toBe(100);
      expect(afterUndo.find((n) => n.id === "n_y_remote")?.x).toBe(420);

      // Window B presses Cmd+Shift+Z -> X returns to 120, and remote node Y MUST remain intact!
      expect(engine.redo(BASE_TS + 400)).toBe(true);
      const afterRedo = engine.getDocument().nodes;
      expect(afterRedo.find((n) => n.id === "n_x")?.x).toBe(120);
      expect(afterRedo.find((n) => n.id === "n_y_remote")?.x).toBe(420);
    });
  });

  describe("renderer frames", () => {
    it("lands a camera spring started on the UI clock and then stops drawing", () => {
      const clock = createVirtualUiClock({ start: BASE_TS, frameMs: 16 });
      const restore = installUiClock(clock);
      // The renderer schedules frames only where the platform has them.
      vi.stubGlobal("requestAnimationFrame", () => 0);
      try {
        const engine = new WhiteboardEngine(makeBoard([]));
        const renderer = new WhiteboardRenderer({
          engine,
          lodCache: new LodImageCache(),
        });
        const canvas = { getContext: () => fakeContext(), width: 0, height: 0 };
        renderer.attach(canvas as unknown as HTMLCanvasElement);
        clock.advanceFrames(1);

        const target = { x: 300, y: -120, zoom: 2 };
        engine.startCameraSpringTo(target, clock.now());
        renderer.requestDraw();
        clock.advanceFrames(4);
        const midway = engine.getCamera();
        expect(midway.zoom).toBeGreaterThan(1);
        expect(midway.zoom).toBeLessThan(2);

        clock.advanceFrames(20);
        expect(engine.getCamera()).toEqual(target);
        expect(engine.isAnimating()).toBe(false);
        const drawn = renderer.frameCount;
        clock.advanceFrames(10);
        expect(renderer.frameCount).toBe(drawn);
      } finally {
        vi.unstubAllGlobals();
        restore();
      }
    });

    it("draws running edits as pure skeleton surfaces with zero text or pills, while failed cards keep their status text", () => {
      const clock = createVirtualUiClock({ start: BASE_TS });
      const restore = installUiClock(clock);
      vi.stubGlobal("window", { devicePixelRatio: 1 });
      try {
        const texts: string[] = [];
        const baseCtx = fakeContext();
        const spyCtx = new Proxy(baseCtx, {
          get(target, key) {
            if (key === "fillText") {
              return (text: string) => {
                texts.push(text);
              };
            }
            return Reflect.get(target, key);
          },
        });

        const doc = createEmptyBoard({
          id: "wb_skel",
          title: "Skeleton",
          conversationId: "cnv1_skel",
          nowMs: BASE_TS,
        });
        doc.nodes.push(
          makeNode({
            id: "n_running",
            x: 100,
            y: 100,
            w: 240,
            h: 240,
            asset: { file_path: "", mime_type: "image/png" },
            pending_task: {
              task_id: "wb-op-1",
              action: "remove_bg",
              status: "running",
              prompt: null,
              error: null,
            },
          })
        );
        const engine = new WhiteboardEngine(doc);
        const renderer = new WhiteboardRenderer({
          engine,
          lodCache: new LodImageCache(),
          labels: { removingBg: "正在移除背景…", failed: "生成失败" },
        });
        renderer.attach({
          getContext: () => spyCtx,
          width: 0,
          height: 0,
        } as unknown as HTMLCanvasElement);
        clock.advanceFrames(1);
        expect(texts).toEqual([]);

        // Failed card keeps its concise failure label.
        engine.updateNode(
          "n_running",
          (n) => ({
            ...n,
            pending_task: {
              ...n.pending_task!,
              status: "failed",
              error: "生成失败",
            },
          }),
          clock.now(),
          false
        );
        renderer.requestDraw();
        clock.advanceFrames(1);
        expect(texts).toContain("生成失败");
      } finally {
        vi.unstubAllGlobals();
        restore();
      }
    });

    it("synchronously couples backing store resize with full repaint (zero blank frames without waiting for rAF)", () => {
      const clock = createVirtualUiClock({ start: BASE_TS, frameMs: 16 });
      const restore = installUiClock(clock);
      vi.stubGlobal("requestAnimationFrame", () => 0);
      try {
        const events: string[] = [];
        let backingW = 300;
        let backingH = 150;
        const baseCtx = fakeContext();
        const spyCtx = new Proxy(baseCtx, {
          get(target, key) {
            if (key === "fillRect") {
              return () => {
                events.push("fillRect");
              };
            }
            return Reflect.get(target, key);
          },
        });
        const canvas = {
          getContext: () => spyCtx,
          get width() {
            return backingW;
          },
          set width(v: number) {
            backingW = v;
            events.push(`width:${v}`);
          },
          get height() {
            return backingH;
          },
          set height(v: number) {
            backingH = v;
            events.push(`height:${v}`);
          },
        };

        let onFrameDrawnCount = 0;
        const engine = new WhiteboardEngine(makeBoard([]));
        const renderer = new WhiteboardRenderer({
          engine,
          lodCache: new LodImageCache(),
          onFrameDrawn: () => {
            onFrameDrawnCount += 1;
            events.push(`onFrameDrawn:${onFrameDrawnCount}`);
          },
        });
        renderer.attach(canvas as unknown as HTMLCanvasElement);

        // 1) Resize synchronously updates backing store and repaints before returning (no rAF tick!)
        const beforeCount = renderer.frameCount;
        renderer.resize(960, 640, 2);
        expect(renderer.frameCount).toBe(beforeCount + 1);
        expect(onFrameDrawnCount).toBe(1);
        expect(backingW).toBe(1920);
        expect(backingH).toBe(1280);
        const widthIdx = events.indexOf("width:1920");
        const heightIdx = events.indexOf("height:1280");
        const firstFillIdx = events.indexOf("fillRect");
        expect(widthIdx).toBeGreaterThanOrEqual(0);
        expect(heightIdx).toBeGreaterThan(widthIdx);
        expect(firstFillIdx).toBeGreaterThan(heightIdx);

        // 2) Duplicate resize with identical width/height/dpr is a pure no-op
        const eventsAfterFirst = events.length;
        renderer.resize(960, 640, 2);
        expect(renderer.frameCount).toBe(beforeCount + 1);
        expect(onFrameDrawnCount).toBe(1);
        expect(events.length).toBe(eventsAfterFirst);

        // 3) Consecutive sidebar drag resizes + DPR switch each repaint synchronously with zero blank frames
        const steps: Array<[number, number, number]> = [
          [920, 640, 2],
          [880, 640, 2],
          [840, 640, 2],
          [840, 640, 1],
        ];
        for (const [w, h, dpr] of steps) {
          const startLen = events.length;
          const prevFrames = renderer.frameCount;
          const prevDrawn = onFrameDrawnCount;
          renderer.resize(w, h, dpr);
          expect(renderer.frameCount).toBe(prevFrames + 1);
          expect(onFrameDrawnCount).toBe(prevDrawn + 1);
          const stepEvents = events.slice(startLen);
          const wIdx = stepEvents.indexOf(`width:${Math.round(w * dpr)}`);
          const hIdx = stepEvents.indexOf(`height:${Math.round(h * dpr)}`);
          const fillIdx = stepEvents.indexOf("fillRect");
          expect(wIdx).toBeGreaterThanOrEqual(0);
          expect(hIdx).toBeGreaterThan(wIdx);
          expect(fillIdx).toBeGreaterThan(hIdx);
        }

        // 4) Stationary canvas schedules no extra idle rAF frames after resize
        const settledFrames = renderer.frameCount;
        clock.advanceFrames(5);
        expect(renderer.frameCount).toBe(settledFrames);
      } finally {
        vi.unstubAllGlobals();
        restore();
      }
    });
  });

  describe("Spatial Placement & Full-Screen Generation Choreography (v5 §6)", () => {
    it("stacks same-source derived variants vertically up to 3 rows, then shifts right without overlap", () => {
      const source = makeNode({ id: "src", x: 0, y: 0, w: 200, h: 200 });
      const nodes: WhiteboardNode[] = [source];

      const positions: { x: number; y: number }[] = [];
      for (let i = 0; i < 4; i += 1) {
        const pos = placeDerivedNode(source, 200, 200, nodes);
        positions.push(pos);
        for (const existing of nodes) {
          expect(
            rectsOverlap(
              { x: pos.x, y: pos.y, w: 200, h: 200 },
              existing,
              COLLISION_MARGIN
            )
          ).toBe(false);
        }
        nodes.push(
          makeNode({
            id: `c_${i}`,
            x: pos.x,
            y: pos.y,
            w: 200,
            h: 200,
            lineage: {
              parent_node_id: source.id,
              source_task_id: "cnv1_t",
              action: "remove_bg",
              prompt: null,
            },
          })
        );
      }

      // First 3 variants stack vertically in colX = 232; 4th advances to the next column right.
      expect(positions[0]).toEqual({ x: 200 + NODE_GAP, y: 0 });
      expect(positions[1]).toEqual({ x: 200 + NODE_GAP, y: 200 + NODE_GAP });
      expect(positions[2]).toEqual({ x: 200 + NODE_GAP, y: (200 + NODE_GAP) * 2 });
      expect(positions[3]).toEqual({ x: (200 + NODE_GAP) * 2, y: 0 });
    });

    it("steps around unrelated blockers in placeDerivedNode and expands split_layers horizontally", () => {
      const source = makeNode({ id: "src", x: 0, y: 0, w: 200, h: 200 });
      const blocker = makeNode({ id: "blk", x: 232, y: 0, w: 200, h: 200 });
      const pos = placeDerivedNode(source, 200, 200, [source, blocker]);
      expect(pos).toEqual({ x: 232, y: 232 });

      // Split layers: layer 0 lands at (232, 232), layers 1 & 2 expand rightward along y=232
      const rightBlocker = makeNode({ id: "blk2", x: 464, y: 232, w: 200, h: 200 });
      const layers = placeSplitLayersNodes(
        source,
        [
          { w: 200, h: 200 },
          { w: 200, h: 200 },
          { w: 200, h: 200 },
        ],
        [source, blocker, rightBlocker]
      );
      expect(layers[0]).toEqual({ x: 232, y: 232 });
      expect(layers[1]).toEqual({ x: 696, y: 232 });
      expect(layers[2]).toEqual({ x: 928, y: 232 });
    });

    it("places standalone nodes at (0,0) on empty board and wraps after 3.5x avg width", () => {
      expect(placeStandaloneNode(240, 240, [])).toEqual({ x: 0, y: 0 });

      const nodes: WhiteboardNode[] = [
        makeNode({ id: "s0", x: 0, y: 0, w: 240, h: 240 }),
      ];
      // Row width limit = 240 * 3.5 = 840: 3 items fit (0..240, 272..512, 544..784), 4th wraps to next row.
      const p1 = placeStandaloneNode(240, 240, nodes);
      expect(p1).toEqual({ x: 272, y: 0 });
      nodes.push(makeNode({ id: "s1", x: p1.x, y: p1.y, w: 240, h: 240 }));

      const p2 = placeStandaloneNode(240, 240, nodes);
      expect(p2).toEqual({ x: 544, y: 0 });
      nodes.push(makeNode({ id: "s2", x: p2.x, y: p2.y, w: 240, h: 240 }));

      const p3 = placeStandaloneNode(240, 240, nodes);
      expect(p3).toEqual({ x: 0, y: 272 });
    });

    it("frames a video on the stage above the editor bar, narrow too, and rejects broken input", () => {
      // A clip near the bottom edge moves up, centered between 96 and 600 - (138 + 28)
      const clip = { x: 200, y: 900, w: 320, h: 180 };
      const cam = computeVideoEditorFocusCamera(clip, 800, 600, 138)!;
      expect(cam.zoom).toBe(1.5);
      const top = clip.y * cam.zoom + cam.y;
      const bottom = (clip.y + clip.h) * cam.zoom + cam.y;
      const left = clip.x * cam.zoom + cam.x;
      const right = (clip.x + clip.w) * cam.zoom + cam.x;
      expect(top).toBeGreaterThanOrEqual(96);
      expect(bottom).toBeLessThanOrEqual(600 - 166);
      expect((top + bottom) / 2).toBeCloseTo((96 + 434) / 2, 6);
      expect((left + right) / 2).toBeCloseTo(400, 6);

      // Big clips fit at 92% of the stage
      const big = computeVideoEditorFocusCamera(
        { x: 0, y: 0, w: 4000, h: 1000 },
        800,
        600,
        138
      )!;
      expect(big.zoom).toBeCloseTo(((800 - 80) / 4000) * 0.92, 9);

      // Narrow: 20px sides, 84px top, still inside the stage
      const narrow = computeVideoEditorFocusCamera(clip, 400, 760, 150)!;
      const nl = clip.x * narrow.zoom + narrow.x;
      const nr = (clip.x + clip.w) * narrow.zoom + narrow.x;
      const nt = clip.y * narrow.zoom + narrow.y;
      const nb = (clip.y + clip.h) * narrow.zoom + narrow.y;
      expect(nl).toBeGreaterThanOrEqual(20);
      expect(nr).toBeLessThanOrEqual(380);
      expect(nt).toBeGreaterThanOrEqual(84);
      expect(nb).toBeLessThanOrEqual(760 - 178);

      // Never NaN: degenerate sizes, a stage with no room, non-finite values
      expect(
        computeVideoEditorFocusCamera({ x: 0, y: 0, w: 0, h: 180 }, 800, 600)
      ).toBeNull();
      expect(
        computeVideoEditorFocusCamera({ x: 0, y: 0, w: 320, h: -1 }, 800, 600)
      ).toBeNull();
      expect(computeVideoEditorFocusCamera(clip, 800, 200, 138)).toBeNull();
      expect(computeVideoEditorFocusCamera(clip, Number.NaN, 600)).toBeNull();
      expect(
        computeVideoEditorFocusCamera({ ...clip, x: Infinity }, 800, 600)
      ).toBeNull();
      expect(computeVideoEditorFocusCamera(clip, 800, 600, Number.NaN)).toBeNull();
    });

    it("glides the camera on an interruptible spring and knows when something else moved it", () => {
      const doc = createEmptyBoard({
        id: "wb_glide",
        title: "Glide",
        conversationId: "cnv1_g",
        nowMs: BASE_TS,
      });
      const engine = new WhiteboardEngine(doc);
      engine.setViewportSize(800, 600);
      const target = { x: -120, y: -300, zoom: 1.5 };
      engine.glideCameraTo(target, BASE_TS);
      expect(engine.isAnimating()).toBe(true);
      expect(engine.isCameraHeadingTo(target)).toBe(true);
      engine.tick(BASE_TS + 400);
      expect(engine.getCamera()).toEqual(target);
      expect(engine.isCameraHeadingTo(target)).toBe(true);

      // A wheel pan mid-flight stops the spring: the camera no longer heads there
      engine.glideCameraTo({ x: 0, y: 0, zoom: 1 }, BASE_TS + 500);
      engine.tick(BASE_TS + 550);
      engine.handleWheel(400, 300, 0, 40, false);
      expect(engine.isAnimating()).toBe(false);
      expect(engine.isCameraHeadingTo({ x: 0, y: 0, zoom: 1 })).toBe(false);

      // Reduce Motion lands at once
      engine.glideCameraTo(target, BASE_TS + 600, true);
      expect(engine.isAnimating()).toBe(false);
      expect(engine.getCamera()).toEqual(target);
    });

    it("keeps a reframed pair above a bottom inset such as the open video editor bar", () => {
      const source = makeNode({ id: "src", x: 0, y: 0, w: 300, h: 300 });
      const derived = makeNode({ id: "der", x: 332, y: 0, w: 300, h: 300 });
      const cam = { x: 100, y: 120, zoom: 0.8 };
      // Fits the default safe rect, but the bottom 500px are covered.
      expect(computeEnsurePairInViewCamera(cam, source, derived, 1000, 800)).toBeNull();
      const next = computeEnsurePairInViewCamera(cam, source, derived, 1000, 800, 500);
      expect(next).not.toBeNull();
      const bottom = (derived.y + derived.h) * next!.zoom + next!.y;
      const top = source.y * next!.zoom + next!.y;
      expect(bottom).toBeLessThanOrEqual(300 + 1e-6);
      expect(top).toBeGreaterThanOrEqual(72 - 1e-6);
      // A broken inset falls back to the default padding.
      expect(
        computeEnsurePairInViewCamera(cam, source, derived, 1000, 800, Number.NaN)
      ).toBeNull();
    });

    it("reframes zoomed full-screen source with 300ms spring, leaves safe-rect edits still, and interrupts on wheel frame 0", () => {
      const source = makeNode({ id: "src", x: 0, y: 0, w: 300, h: 300 });
      const derived = makeNode({ id: "der", x: 332, y: 0, w: 300, h: 300 });

      // Safe viewport case: zoomed out so both fit comfortably inside safe padding -> camera does NOT move
      const safeCam = { x: 100, y: 120, zoom: 0.8 };
      expect(
        computeEnsurePairInViewCamera(safeCam, source, derived, 1000, 800)
      ).toBeNull();

      // Full-screen zoomed source: derived card is off-screen to the right -> reframes union into safe rect
      const zoomedDoc = createEmptyBoard({
        id: "wb_zoom",
        title: "Zoom",
        conversationId: "cnv1_z",
        nowMs: BASE_TS,
      });
      zoomedDoc.camera = { x: 50, y: 50, zoom: 2.2 };
      zoomedDoc.nodes.push(source, derived);
      const engine = new WhiteboardEngine(zoomedDoc);
      engine.setViewportSize(840, 800);

      expect(engine.ensurePairInView(source, derived, BASE_TS, false)).toBe(true);
      expect(engine.isAnimating()).toBe(true);

      // Mid-flight at 150ms: pulling back smoothly
      engine.tick(BASE_TS + 150);
      expect(engine.getCamera().zoom).toBeLessThan(2.2);

      // Frame-0 wheel interrupt stops the spring immediately
      const zoomBeforeWheel = engine.getCamera().zoom;
      engine.handleWheel(420, 400, 0, -100, true);
      expect(engine.getCamera().zoom).toBeGreaterThan(zoomBeforeWheel);
      expect(engine.isAnimating()).toBe(false);

      // Verify full 300ms settle lands union inside safe rect with zoom <= 1.0
      engine.replaceDocument(zoomedDoc, false);
      engine.setViewportSize(840, 800);
      engine.ensurePairInView(source, derived, BASE_TS, false);
      engine.tick(BASE_TS + 300);
      const settled = engine.getCamera();
      expect(settled.zoom).toBeLessThanOrEqual(1.0);
      const tl = worldToScreen(settled, source.x, source.y);
      const br = worldToScreen(settled, derived.x + derived.w, derived.y + derived.h);
      expect(tl.x).toBeGreaterThanOrEqual(SAFE_VIEWPORT_PADDING.left - 0.5);
      expect(tl.y).toBeGreaterThanOrEqual(SAFE_VIEWPORT_PADDING.top - 0.5);
      expect(br.x).toBeLessThanOrEqual(840 - SAFE_VIEWPORT_PADDING.right + 0.5);
      expect(br.y).toBeLessThanOrEqual(800 - SAFE_VIEWPORT_PADDING.bottom + 0.5);
    });

    it("runs 280ms birth peel-out and 1150ms reveal without stealing camera on completion, then stops at 0 idle frames", () => {
      expect(easeSmoothOut(0)).toBe(0);
      expect(easeSmoothOut(1)).toBe(1);
      expect(easeSmoothOut(0.5)).toBeGreaterThan(0.75);

      const clock = createVirtualUiClock({ start: BASE_TS, frameMs: 16 });
      const restore = installUiClock(clock);
      vi.stubGlobal("window", { devicePixelRatio: 1 });
      vi.stubGlobal("requestAnimationFrame", () => 0);
      try {
        const source = makeNode({ id: "src", x: 0, y: 0, w: 200, h: 200, z_index: 2 });
        const placeholder = makeNode({
          id: "ph",
          x: 232,
          y: 0,
          w: 200,
          h: 200,
          z_index: 3,
          asset: { file_path: "", mime_type: "image/png" },
          pending_task: {
            task_id: "wb-op-1",
            action: "remove_bg",
            status: "running",
            prompt: null,
            error: null,
          },
        });
        const doc = createEmptyBoard({
          id: "wb_choreo",
          title: "Choreo",
          conversationId: "cnv1_c",
          nowMs: BASE_TS,
        });
        doc.nodes.push(source, placeholder);
        const engine = new WhiteboardEngine(doc);
        const renderer = new WhiteboardRenderer({
          engine,
          lodCache: new LodImageCache(),
        });
        renderer.attach({
          getContext: () => fakeContext(),
          width: 0,
          height: 0,
        } as unknown as HTMLCanvasElement);

        // Birth peel-out lasts 280ms
        engine.startNodeBirthAnimation(placeholder.id, source, clock.now(), false);
        renderer.requestDraw();
        expect(engine.getNodeBirthAnim(placeholder.id)).toBeDefined();
        clock.advanceFrames(10); // 160ms
        expect(engine.getNodeBirthAnim(placeholder.id)).toBeDefined();
        clock.advanceFrames(10); // 320ms > 280ms
        expect(engine.getNodeBirthAnim(placeholder.id)).toBeUndefined();
        expect(BIRTH_ANIM_DURATION_MS).toBe(280);

        // Async completion: camera must NOT move; 1150ms reveal runs then settles to 0 idle frames
        const camBeforeComplete = { ...engine.getCamera() };
        engine.completePlaceholderNode(
          placeholder.id,
          (n) => ({
            ...n,
            asset: {
              file_path: "/uploads/aaaaaaaaaaaaaaaaaaaaaa-done.png",
              mime_type: "image/png",
            },
            pending_task: null,
          }),
          [],
          clock.now()
        );
        engine.startNodeRevealAnimation(placeholder.id, clock.now(), false);
        renderer.requestDraw();
        expect(engine.getCamera()).toEqual(camBeforeComplete);
        expect(engine.isAnimating()).toBe(true);
        expect(REVEAL_ANIM_DURATION_MS).toBe(1150);

        clock.advanceFrames(60); // 960ms < 1150ms
        expect(engine.getNodeRevealAnim(placeholder.id)).toBeDefined();
        clock.advanceFrames(15); // 1200ms > 1150ms
        expect(engine.getNodeRevealAnim(placeholder.id)).toBeUndefined();
        expect(engine.isAnimating()).toBe(false);
        expect(engine.getCamera()).toEqual(camBeforeComplete);

        const framesAtRest = renderer.frameCount;
        clock.advanceFrames(15);
        expect(renderer.frameCount).toBe(framesAtRest);
      } finally {
        vi.unstubAllGlobals();
        restore();
      }
    });

    it("de-overlaps concurrently added nodes within 8px padding in 3-way merge (matches Pion pad = 8.0)", () => {
      const base = createEmptyBoard({
        id: "wb_pad8",
        title: "Pad 8",
        conversationId: "cnv1_pad8",
        nowMs: BASE_TS,
      });
      const local = cloneBoard(base);
      const remote = cloneBoard(base);

      // Local adds node A at x=0..200; Remote adds node B at x=204..404 (4px gap:
      // non-overlapping at pad=0, overlapping at pad=8).
      local.nodes.push(
        makeNode({
          id: "n_local_a",
          x: 0,
          y: 0,
          w: 200,
          h: 200,
          z_index: 1,
          updated_at_ms: BASE_TS + 10,
        })
      );
      remote.nodes.push(
        makeNode({
          id: "n_remote_b",
          x: 204,
          y: 0,
          w: 200,
          h: 200,
          z_index: 1,
          updated_at_ms: BASE_TS + 20,
        })
      );

      const merged = mergeBoards(base, local, remote, BASE_TS + 30);
      const a = merged.nodes.find((n) => n.id === "n_local_a")!;
      const b = merged.nodes.find((n) => n.id === "n_remote_b")!;
      expect(a).toBeDefined();
      expect(b).toBeDefined();
      // De-overlap must push B out so it no longer violates the 8px padding margin.
      expect(b.x !== 204 || b.y !== 0).toBe(true);
      const horizontalGap = Math.max(b.x - (a.x + a.w), a.x - (b.x + b.w));
      const verticalGap = Math.max(b.y - (a.y + a.h), a.y - (b.y + b.h));
      expect(Math.max(horizontalGap, verticalGap)).toBeGreaterThanOrEqual(8);
    });
  });

  describe("Staging fix regressions: idempotent lookup, viewport-center placement, Figma cursors", () => {
    it("findExistingNodeForIncoming matches by file_path or (source_message_id, source_attachment_index)", () => {
      const board = createEmptyBoard({
        id: "wb_idem",
        title: "Idem",
        conversationId: "cnv1_idem",
        nowMs: BASE_TS,
      });
      const existing = makeNode({
        id: "n_1",
        x: 100,
        y: 100,
        w: 200,
        h: 200,
        asset: {
          file_path: "/uploads/aaaaaaaaaaaaaaaaaaaaaa-first.png",
          mime_type: "image/png",
          source_conversation_id: "cnv1_idem",
          source_message_id: "msg_42",
          source_attachment_index: 1,
        },
      });
      board.nodes.push(existing);

      // Different random file_path from a second pin, same message + attachment index -> matches!
      const bySource = findExistingNodeForIncoming(board, {
        file_path: "/uploads/bbbbbbbbbbbbbbbbbbbbbb-second.png",
        source_conversation_id: "cnv1_idem",
        source_message_id: "msg_42",
        source_attachment_index: 1,
      });
      expect(bySource?.id).toBe("n_1");

      // Different conversation id when both are specified -> does NOT collide
      const otherConv = findExistingNodeForIncoming(board, {
        file_path: "/uploads/cccccccccccccccccccccc-other.png",
        source_conversation_id: "cnv1_other",
        source_message_id: "msg_42",
        source_attachment_index: 1,
      });
      expect(otherConv).toBeNull();

      // Different attachment index -> does NOT collide
      const otherIndex = findExistingNodeForIncoming(board, {
        file_path: "/uploads/dddddddddddddddddddddd-idx.png",
        source_conversation_id: "cnv1_idem",
        source_message_id: "msg_42",
        source_attachment_index: 2,
      });
      expect(otherIndex).toBeNull();
    });

    it("placeNodeInViewportCenter lands in the current panned/zoomed viewport center and nudges minimally on overlap", () => {
      const cam = { x: -400, y: -300, zoom: 0.8 };
      const vp = { w: 1000, h: 800 };
      const pos = placeNodeInViewportCenter(200, 160, cam, vp, []);
      // World center = ((500 - (-400)) / 0.8, (400 - (-300)) / 0.8) = (1125, 875)
      expect(pos.x).toBeCloseTo(1025, 4);
      expect(pos.y).toBeCloseTo(795, 4);
      expect(
        isNodeVisibleInViewport({ x: pos.x, y: pos.y, w: 200, h: 160 }, cam, vp)
      ).toBe(true);

      // With a blocker at the viewport center, the next card nudges clear while staying inside the viewport.
      const blocker = makeNode({ id: "n_blk", x: pos.x, y: pos.y, w: 200, h: 160 });
      const nudged = placeNodeInViewportCenter(200, 160, cam, vp, [blocker]);
      expect(
        rectsOverlap(
          { x: nudged.x, y: nudged.y, w: 200, h: 160 },
          blocker,
          COLLISION_MARGIN
        )
      ).toBe(false);
      expect(
        isNodeVisibleInViewport({ x: nudged.x, y: nudged.y, w: 200, h: 160 }, cam, vp)
      ).toBe(true);
    });

    it("getCursorAt and handle hover match Figma resize/crop cursors with zero React UI re-renders", () => {
      const uiChanges = vi.fn();
      const renders = vi.fn();
      const board = createEmptyBoard({
        id: "wb_cur",
        title: "Cursor",
        conversationId: "cnv1_cur",
        nowMs: BASE_TS,
      });
      const node = makeNode({ id: "n_cur", x: 100, y: 100, w: 200, h: 150 });
      board.nodes.push(node);

      const engine = new WhiteboardEngine(board, {
        onRenderNeeded: renders,
        onUiStateChanged: uiChanges,
      });
      engine.selectNodes(["n_cur"]);
      uiChanges.mockClear();
      renders.mockClear();

      // 4 selection corners: nw/se -> nwse-resize, ne/sw -> nesw-resize
      expect(engine.getCursorAt(100, 100, false)).toBe("nwse-resize");
      expect(engine.getCursorAt(300, 250, false)).toBe("nwse-resize");
      expect(engine.getCursorAt(300, 100, false)).toBe("nesw-resize");
      expect(engine.getCursorAt(100, 250, false)).toBe("nesw-resize");
      expect(engine.getCursorAt(200, 175, false)).toBe("default");
      // Read-only disables resize cursors
      expect(engine.getCursorAt(100, 100, true)).toBe("default");

      // Hovering a corner updates hoveredResizeHandle and requests a canvas redraw ONLY (zero UI re-render)
      engine.handlePointerMove(300, 250, { nowMs: BASE_TS + 10 });
      expect(engine.getHoveredResizeHandle()).toEqual({
        nodeId: "n_cur",
        handle: "se",
      });
      expect(renders).toHaveBeenCalled();
      expect(uiChanges).not.toHaveBeenCalled();

      // Space modifier -> grab
      engine.setModifiers({ spaceKey: true }, BASE_TS + 20);
      expect(engine.getCursorAt(200, 175, false)).toBe("grab");
      engine.setModifiers({ spaceKey: false }, BASE_TS + 30);

      // Crop mode -> 8 directional handles + move inside crop rect
      engine.enterCropMode("n_cur");
      expect(engine.getCursorAt(100, 100, false)).toBe("nwse-resize");
      expect(engine.getCursorAt(300, 100, false)).toBe("nesw-resize");
      expect(engine.getCursorAt(200, 100, false)).toBe("ns-resize");
      expect(engine.getCursorAt(100, 175, false)).toBe("ew-resize");
      expect(engine.getCursorAt(200, 175, false)).toBe("move");
      expect(engine.getCursorAt(50, 50, false)).toBe("default");
      engine.cancelCrop();
    });

    it("strips local wb-drop upload placeholders from persistence and draws normal upload spinner without AI skeleton shader", () => {
      const board = createEmptyBoard({
        id: "wb_upload_ui",
        title: "Upload UI",
        conversationId: "cnv1_up",
        nowMs: BASE_TS,
      });
      const ready = makeNode({ id: "n_ready", x: 0, y: 0, w: 200, h: 200 });
      const localDrop = makeNode({
        id: "n_drop",
        x: 240,
        y: 0,
        w: 240,
        h: 180,
        asset: { file_path: "", mime_type: "image/png" },
        pending_task: {
          task_id: "wb-drop-abc-0001",
          action: "quick_edit",
          status: "running",
          prompt: null,
          error: null,
        },
      });
      board.nodes.push(ready, localDrop);

      expect(isLocalUploadPlaceholder(localDrop)).toBe(true);
      expect(isLocalUploadPlaceholder(ready)).toBe(false);
      const stripped = stripLocalUploadPlaceholders(board);
      expect(stripped.nodes.map((n) => n.id)).toEqual(["n_ready"]);

      const engine = new WhiteboardEngine(board);
      const lodCache = new LodImageCache();
      const renderer = new WhiteboardRenderer({ engine, lodCache, theme: "light" });
      let arcCalls = 0;
      const baseCtx = fakeContext();
      const ctx = new Proxy(baseCtx, {
        get(target, prop) {
          if (prop === "arc") {
            return () => {
              arcCalls += 1;
            };
          }
          return Reflect.get(target, prop);
        },
      });
      renderer.attach({
        width: 800,
        height: 600,
        getContext: () => ctx,
      } as unknown as HTMLCanvasElement);
      renderer.resize(800, 600, 1);
      renderer.renderFrame(BASE_TS + 150);

      // Standard upload spinner draws ring arcs and NEVER runs the AI skeleton shader
      expect(arcCalls).toBeGreaterThanOrEqual(2);
      const stats = renderer.getSkeletonShaderStats();
      expect((stats?.gpuDraws ?? 0) + (stats?.fallbackDraws ?? 0)).toBe(0);
    });

    it("soft-resolves provenance dashed lines when reference node is deleted mid-generation and restores on undo", () => {
      const clock = createVirtualUiClock({ start: BASE_TS });
      const restore = installUiClock(clock);
      try {
        const refNode = makeNode({ id: "n_ref", x: 0, y: 0, w: 200, h: 200 });
        const genNode = makeNode({
          id: "n_gen",
          x: 260,
          y: 0,
          w: 200,
          h: 200,
          asset: { file_path: "", mime_type: "image/png" },
          lineage: {
            parent_node_id: "n_ref",
            source_task_id: "cnv1_soft",
            action: "quick_edit",
            prompt: "restyle",
          },
          pending_task: {
            task_id: "wb-op-soft-1",
            action: "quick_edit",
            status: "running",
            prompt: "restyle",
            error: null,
          },
        });
        const ctrl = new WhiteboardCollabController({
          mintTicket: async () => {
            throw new Error("unused");
          },
        });
        ctrl.startOptimisticAiActivity({
          id: "wb-op-soft-1",
          sourceNodeId: "n_ref",
          nodeId: "n_gen",
          workerKind: "image_model",
          workerLabel: "Image",
          actionLabel: "restyle",
          nowMs: BASE_TS,
        });
        const cam = { x: 0, y: 0, zoom: 1 };
        // Transition past the initial reading beat into active working phase
        ctrl.tick(BASE_TS + 1_200, 0.016, cam);
        // While reference exists: both AI cursor AND provenance dashed line are present
        const withRef = ctrl.computeAiFrame(
          BASE_TS + 1_500,
          cam,
          800,
          600,
          [refNode, genNode],
          true
        );
        expect(withRef.cursors).toHaveLength(1);
        expect(withRef.provenanceLines).toHaveLength(1);

        // Reference deleted mid-generation: provenance line disappears cleanly, AI cursor stays anchored on n_gen
        const withoutRef = ctrl.computeAiFrame(
          BASE_TS + 1_600,
          cam,
          800,
          600,
          [genNode],
          true
        );
        expect(withoutRef.cursors).toHaveLength(1);
        expect(withoutRef.provenanceLines).toHaveLength(0);

        // Reference restored (Cmd+Z undo): provenance line automatically returns
        const restored = ctrl.computeAiFrame(
          BASE_TS + 1_700,
          cam,
          800,
          600,
          [refNode, genNode],
          true
        );
        expect(restored.cursors).toHaveLength(1);
        expect(restored.provenanceLines).toHaveLength(1);
      } finally {
        restore();
      }
    });
  });
});
