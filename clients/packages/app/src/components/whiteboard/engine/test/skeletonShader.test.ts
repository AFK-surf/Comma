import { installUiClock } from "@comma/ui/clock";
import { createVirtualUiClock } from "@comma/ui/clock/virtual";
import { inflateSync } from "node:zlib";
import { afterEach, describe, expect, it, vi } from "vitest";
import {
  createEmptyBoard,
  FULL_CROP,
  LodImageCache,
  REVEAL_ANIM_DURATION_MS,
  REVEAL_REDUCED_MOTION_FADE_MS,
  SKELETON_MODE,
  skeletonRenderSize,
  skeletonSeed,
  WhiteboardEngine,
  WhiteboardRenderer,
  WhiteboardSkeletonShader,
  type SkeletonDrawParams,
  type WhiteboardNode,
} from "..";
import {
  WHITEBOARD_NORMAL_MAP_HEIGHT,
  WHITEBOARD_NORMAL_MAP_PNG_DATA_URL,
  WHITEBOARD_NORMAL_MAP_WIDTH,
} from "../whiteboardNormalMap.generated";

const BASE_TS = 1_790_000_000_000;

/** Decodes the generated PNG (8-bit RGBA, Sub filter as the generator writes it). */
function decodeNormalMap(): { w: number; h: number; rgba: Uint8Array } {
  const png = Buffer.from(WHITEBOARD_NORMAL_MAP_PNG_DATA_URL.split(",")[1]!, "base64");
  expect([...png.subarray(0, 8)]).toEqual([137, 80, 78, 71, 13, 10, 26, 10]);
  let off = 8;
  let w = 0;
  let h = 0;
  const idat: Buffer[] = [];
  while (off < png.length) {
    const len = png.readUInt32BE(off);
    const type = png.toString("ascii", off + 4, off + 8);
    const data = png.subarray(off + 8, off + 8 + len);
    if (type === "IHDR") {
      w = data.readUInt32BE(0);
      h = data.readUInt32BE(4);
      expect(data[8]).toBe(8);
      expect(data[9]).toBe(6);
    } else if (type === "IDAT") idat.push(data);
    off += 12 + len;
  }
  const raw = inflateSync(Buffer.concat(idat));
  const rgba = new Uint8Array(w * h * 4);
  const stride = w * 4;
  for (let y = 0; y < h; y++) {
    const filter = raw[y * (stride + 1)];
    expect(filter).toBe(1);
    for (let i = 0; i < stride; i++) {
      const left = i >= 4 ? rgba[y * stride + i - 4]! : 0;
      rgba[y * stride + i] = (raw[y * (stride + 1) + 1 + i]! + left) & 0xff;
    }
  }
  return { w, h, rgba };
}

/** A 2D context that records the calls a draw makes. */
function recordingContext(): { ctx: CanvasRenderingContext2D; calls: string[] } {
  const calls: string[] = [];
  const gradient = {
    addColorStop: (o: number, c: string) => calls.push(`stop ${o} ${c}`),
  };
  const target: Record<string, unknown> = {
    imageSmoothingEnabled: true,
    globalAlpha: 1,
  };
  const ctx = new Proxy(target, {
    get: (t, key) => {
      if (typeof key !== "string") return undefined;
      if (key in t) return t[key];
      if (key === "createLinearGradient") {
        return (...args: number[]) => {
          calls.push(`gradient ${args.join(",")}`);
          return gradient;
        };
      }
      if (key === "measureText") return () => ({ width: 0 });
      return (...args: unknown[]) => {
        calls.push(
          `${key} ${args.map((a) => (typeof a === "object" ? "obj" : String(a))).join(",")}`
        );
      };
    },
    set: (t, key, value) => {
      if (typeof key === "string") {
        t[key] = value;
        if (key === "fillStyle") calls.push(`fillStyle ${String(value)}`);
      }
      return true;
    },
  });
  return { ctx: ctx as unknown as CanvasRenderingContext2D, calls };
}

function params(over: Partial<SkeletonDrawParams>): SkeletonDrawParams {
  return {
    nodeId: "n1",
    nowMs: BASE_TS,
    x: 10,
    y: 20,
    w: 200,
    h: 120,
    dpr: 2,
    mode: 0,
    revealP: 0,
    reducedMotion: false,
    image: null,
    imageWidth: 0,
    imageHeight: 0,
    crop: { ...FULL_CROP },
    ...over,
  };
}

/** A WebGL stand-in that counts what the shader allocates, uploads and frees. */
function fakeGl() {
  const counts = {
    createTexture: 0,
    deleteTexture: 0,
    texImage2D: 0,
    drawArrays: 0,
    widthSets: 0,
  };
  const consts: Record<string, number> = { NONE: 0, BROWSER_DEFAULT_WEBGL: 0x9244 };
  const gl = new Proxy(
    {},
    {
      get: (_t, key) => {
        if (typeof key !== "string") return undefined;
        if (/^[A-Z0-9_]+$/.test(key)) return consts[key] ?? 1;
        switch (key) {
          case "getShaderParameter":
          case "getProgramParameter":
            return () => true;
          case "isContextLost":
            return () => false;
          case "getExtension":
            return () => null;
          case "createTexture":
            return () => {
              counts.createTexture += 1;
              return {};
            };
          case "deleteTexture":
            return () => {
              counts.deleteTexture += 1;
            };
          case "texImage2D":
            return () => {
              counts.texImage2D += 1;
            };
          case "drawArrays":
            return () => {
              counts.drawArrays += 1;
            };
          default:
            return () => ({});
        }
      },
    }
  );
  let width = 300;
  let height = 150;
  const canvas = {
    getContext: () => gl,
    get width() {
      return width;
    },
    set width(v: number) {
      counts.widthSets += 1;
      width = v;
    },
    get height() {
      return height;
    },
    set height(v: number) {
      height = v;
    },
  } as unknown as HTMLCanvasElement;
  return { canvas, counts };
}

/** `Image` that decodes at once, so the normal map is ready synchronously. */
class InstantImage {
  private onLoad: (() => void) | null = null;
  addEventListener(_type: string, fn: () => void): void {
    this.onLoad = fn;
  }
  set src(_v: string) {
    this.onLoad?.();
  }
}

function makeNode(over: Partial<WhiteboardNode> & { id: string }): WhiteboardNode {
  return {
    id: over.id,
    kind: "image",
    title: over.id,
    x: over.x ?? 0,
    y: over.y ?? 0,
    w: over.w ?? 240,
    h: over.h ?? 180,
    natural_w: 1024,
    natural_h: 768,
    z_index: 1,
    locked: false,
    asset: over.asset ?? {
      file_path: `/uploads/aaaaaaaaaaaaaaaaaaaaaa-${over.id}.png`,
      mime_type: "image/png",
    },
    crop: { ...FULL_CROP },
    lineage: { parent_node_id: null, source_task_id: null, action: null, prompt: null },
    pending_task: over.pending_task ?? null,
    updated_at_ms: BASE_TS,
  };
}

afterEach(() => {
  vi.unstubAllGlobals();
});

describe("whiteboard skeleton shader", () => {
  it("ships a 256×256 opaque normal map whose normals mirror at the edges", () => {
    const { w, h, rgba } = decodeNormalMap();
    expect([w, h]).toEqual([WHITEBOARD_NORMAL_MAP_WIDTH, WHITEBOARD_NORMAL_MAP_HEIGHT]);
    expect([w, h]).toEqual([256, 256]);
    let minB = 255;
    let maxB = 0;
    for (let i = 0; i < w * h; i++) {
      expect(rgba[i * 4 + 3]).toBe(255);
      minB = Math.min(minB, rgba[i * 4 + 2]!);
      maxB = Math.max(maxB, rgba[i * 4 + 2]!);
    }
    // The height spans the full range.
    expect(minB).toBe(0);
    expect(maxB).toBe(255);
    // The slope across each border is ~0, so mirror-folded sampling has no seam:
    // nx at the left/right columns and ny at the top/bottom rows stay near 128.
    for (let k = 0; k < 256; k++) {
      expect(Math.abs(rgba[k * w * 4]! - 128)).toBeLessThanOrEqual(4);
      expect(Math.abs(rgba[(k * w + w - 1) * 4]! - 128)).toBeLessThanOrEqual(4);
      expect(Math.abs(rgba[k * 4 + 1]! - 128)).toBeLessThanOrEqual(4);
      expect(Math.abs(rgba[((h - 1) * w + k) * 4 + 1]! - 128)).toBeLessThanOrEqual(4);
    }
  });

  it("gives each card a stable phase and caps loading renders at 192 px, reveals at 768 px", () => {
    expect(skeletonSeed("node-a")).toBe(skeletonSeed("node-a"));
    expect(skeletonSeed("node-a")).not.toBe(skeletonSeed("node-b"));
    for (const id of ["a", "node-1", "wb-op-42"]) {
      const s = skeletonSeed(id);
      expect(s).toBeGreaterThanOrEqual(0);
      expect(s).toBeLessThan(1);
    }
    expect(skeletonRenderSize(400, 225, 2, 0)).toEqual({ drawW: 192, drawH: 108 });
    expect(skeletonRenderSize(400, 225, 2, 1)).toEqual({ drawW: 768, drawH: 432 });
    expect(skeletonRenderSize(60, 40, 1, 0)).toEqual({ drawW: 60, drawH: 40 });
  });

  it("renders a video's card once per device pixel across, within the atlas", () => {
    // The ribs run up and down: an eighth of the height carries all there is along them.
    expect(skeletonRenderSize(320, 180, 2, SKELETON_MODE.video)).toEqual({
      drawW: 640,
      drawH: 45,
    });
    for (const [w, h, dpr] of [
      [480, 270, 3],
      [200, 2000, 3],
      [0, 0, 1],
    ] as const) {
      const { drawW, drawH } = skeletonRenderSize(w, h, dpr, SKELETON_MODE.video);
      expect(Math.min(drawW, drawH)).toBeGreaterThanOrEqual(1);
      expect(Math.max(drawW, drawH)).toBeLessThanOrEqual(768);
    }
  });

  it("paints a card on the canvas the page shows, no larger than what it renders", () => {
    vi.stubGlobal("Image", InstantImage);
    const { canvas, counts } = fakeGl();
    const shader = new WhiteboardSkeletonShader({
      canvas,
      createCanvas: () => canvas,
    });
    const card = params({ dpr: 2, h: 180, mode: SKELETON_MODE.video, w: 320 });
    for (let i = 0; i < 3; i += 1) {
      expect(shader.paint({ ...card, nowMs: i * 16 }, "#EFEFF2", false)).toBe(true);
    }
    expect([canvas.width, canvas.height]).toEqual([640, 45]);
    expect(counts.drawArrays).toBe(3);
    expect(counts.widthSets).toBe(1);
    shader.dispose();
    expect(shader.paint(card, "#EFEFF2", false)).toBe(false);
  });

  it("falls back to Canvas2D without WebGL, still and unchanged in time under Reduce Motion", () => {
    const shader = new WhiteboardSkeletonShader({ createCanvas: () => null });
    shader.beginFrame("#EFEFF2", false);
    const a = recordingContext();
    const b = recordingContext();
    shader.draw(a.ctx, params({ reducedMotion: true, nowMs: BASE_TS }));
    shader.draw(b.ctx, params({ reducedMotion: true, nowMs: BASE_TS + 900 }));
    expect(a.calls).toEqual(b.calls);
    expect(a.calls.some((c) => c.startsWith("gradient"))).toBe(false);

    // With motion the prism band rises: the same card differs over time.
    const c = recordingContext();
    const d = recordingContext();
    const sweepAt = BASE_TS - (BASE_TS % 2800);
    shader.draw(c.ctx, params({ nowMs: sweepAt + 900 }));
    shader.draw(d.ctx, params({ nowMs: sweepAt + 1400 }));
    expect(c.calls).not.toEqual(d.calls);
    expect(shader.stats.gpuDraws).toBe(0);
    expect(shader.stats.fallbackDraws).toBe(4);
  });

  it("reveals over 1150 ms (180 ms with Reduce Motion) and stops drawing once done", () => {
    expect(REVEAL_ANIM_DURATION_MS).toBe(1150);
    expect(REVEAL_REDUCED_MOTION_FADE_MS).toBe(180);
    const doc = createEmptyBoard({
      id: "wb",
      title: "T",
      conversationId: "cnv1_c",
      nowMs: BASE_TS,
    });
    doc.nodes.push(makeNode({ id: "a" }), makeNode({ id: "b" }));
    const engine = new WhiteboardEngine(doc);
    engine.startNodeRevealAnimation("a", BASE_TS, false);
    engine.startNodeRevealAnimation("b", BASE_TS, true);
    expect(engine.getNodeRevealAnim("a")?.durationMs).toBe(1150);
    expect(engine.getNodeRevealAnim("b")?.durationMs).toBe(180);
    engine.tick(BASE_TS + 200);
    expect(engine.getNodeRevealAnim("b")).toBeUndefined();
    expect(engine.isAnimating()).toBe(true);
    engine.tick(BASE_TS + 1150);
    expect(engine.isAnimating()).toBe(false);
  });

  it("uploads a reveal's image once, frees it when the reveal ends, and never resizes the GL canvas", () => {
    const clock = createVirtualUiClock({ start: BASE_TS, frameMs: 16 });
    const restore = installUiClock(clock);
    vi.stubGlobal("Image", InstantImage);
    vi.stubGlobal("window", { devicePixelRatio: 2 });
    vi.stubGlobal("requestAnimationFrame", () => 0);
    try {
      const { canvas, counts } = fakeGl();
      const running = makeNode({
        id: "run",
        x: 300,
        asset: { file_path: "", mime_type: "image/png" },
        pending_task: {
          task_id: "t1",
          action: "remove_bg",
          status: "running",
          prompt: null,
          error: null,
        },
      });
      const done = makeNode({ id: "done" });
      const doc = createEmptyBoard({
        id: "wb",
        title: "T",
        conversationId: "cnv1_c",
        nowMs: BASE_TS,
      });
      doc.nodes.push(running, done);
      const engine = new WhiteboardEngine(doc);
      const lodCache = new LodImageCache();
      const image = { width: 1024, height: 768 } as unknown as HTMLCanvasElement;
      for (const tier of [0, 256, 1024, 2048] as const) {
        lodCache.put(done.asset.file_path, tier, image, 1024, 768);
      }
      const renderer = new WhiteboardRenderer({
        engine,
        lodCache,
        createShaderCanvas: () => canvas,
      });
      renderer.attach({
        getContext: () => recordingContext().ctx,
        width: 0,
        height: 0,
      } as unknown as HTMLCanvasElement);
      renderer.resize(1200, 800, 2);

      engine.startNodeRevealAnimation(done.id, clock.now(), false);
      renderer.requestDraw();
      clock.advanceFrames(30);
      const stats = renderer.getSkeletonShaderStats()!;
      expect(stats.gpuDraws).toBeGreaterThan(0);
      expect(stats.imageUploads).toBe(1);
      expect(stats.liveImageTextures).toBe(1);

      clock.advanceFrames(60); // past 1150 ms
      expect(engine.getNodeRevealAnim(done.id)).toBeUndefined();
      expect(renderer.getSkeletonShaderStats()!.liveImageTextures).toBe(0);
      expect(renderer.getSkeletonShaderStats()!.imageUploads).toBe(1);
      expect(counts.widthSets).toBe(1);
      expect(renderer.getSkeletonShaderStats()!.canvasResizes).toBe(1);

      // The running skeleton keeps animating; once it finishes, frames stop.
      engine.replaceDocument({
        ...engine.getDocument(),
        nodes: engine
          .getDocument()
          .nodes.map((n) => (n.id === "run" ? { ...n, pending_task: null } : n)),
      });
      renderer.requestDraw();
      clock.advanceFrames(2);
      const atRest = renderer.frameCount;
      clock.advanceFrames(30);
      expect(renderer.frameCount).toBe(atRest);
      expect(engine.isAnimating()).toBe(false);

      renderer.dispose();
      expect(counts.deleteTexture).toBe(counts.createTexture);
    } finally {
      restore();
    }
  });
});
