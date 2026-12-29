import { act, cleanup, render, screen, waitFor } from "@testing-library/react";
import { installUiClock } from "@comma/ui/clock";
import { createVirtualUiClock, type VirtualUiClock } from "@comma/ui/clock/virtual";
import { CommaI18nProvider } from "@comma/i18n/react";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { DraftSelectionsProvider } from "../../chat/composer/draftSelections";
import { WhiteboardEngine } from "../engine/fsm";
import { LodImageCache } from "../engine/lodCache";
import { WhiteboardRenderer } from "../engine/renderer";
import { createEmptyBoard, FULL_CROP, type WhiteboardNode } from "../engine/schema";
import type { WhiteboardClient } from "../whiteboardApi";
import { WhiteboardFlyPortal } from "../WhiteboardFlyPortal";
import { WhiteboardPanel, type WhiteboardFocusTarget } from "../WhiteboardPanel";
import {
  captureFlySource,
  FLY_CARD_WAIT_MS,
  FLY_FADE_MS,
  FLY_LIFT_MS,
  FLY_PANEL_WAIT_MS,
  FLY_TRAVEL_MS,
  mixPose,
  poseOfCrop,
  poseOfFit,
  pressedMedia,
  visibleFrame,
  whiteboardBoardKey,
  whiteboardFly,
  WhiteboardFlyController,
  type FlyRect,
  type FlyTarget,
  type WhiteboardFlight,
} from "../whiteboardFlyTransition";

vi.mock("../../chat/ChatProvider", () => {
  const registry = {
    retain: () => ({
      channel: {
        getSnapshot: () => ({ messages: [], status: "ready" }),
        subscribe: () => () => {},
      },
      release: () => {},
    }),
  };
  return {
    useChatRegistry: () => registry,
    useOptionalChatRegistry: () => registry,
  };
});

const BOARD = whiteboardBoardKey("grp_1", "wb_1");
const SOURCE: FlyRect = { x: 40, y: 200, w: 165, h: 220 };
const CARD: FlyRect = { x: 700, y: 180, w: 420, h: 280 };

/** Records what reaches the 2D context; the rest of its methods do nothing. */
function fakeContext(record: (method: string, args: unknown[]) => void = () => {}) {
  const state: Record<string, unknown> = { globalAlpha: 1 };
  return new Proxy(state, {
    get(target, key) {
      if (typeof key !== "string") return undefined;
      if (key in target) return target[key];
      if (key === "measureText") return () => ({ width: 40 });
      if (key === "createLinearGradient") return () => ({ addColorStop: () => {} });
      return (...args: unknown[]) => record(key, args);
    },
    set(target, key, value) {
      if (typeof key === "string") target[key] = value;
      return true;
    },
  }) as unknown as CanvasRenderingContext2D;
}

function placeAt(element: Element, rect: FlyRect) {
  vi.spyOn(element, "getBoundingClientRect").mockImplementation(
    () => new DOMRect(rect.x, rect.y, rect.w, rect.h)
  );
}

function chatImage(rect: FlyRect = SOURCE, natural = { w: 1200, h: 800 }) {
  const img = document.createElement("img");
  img.style.objectFit = "cover";
  Object.defineProperty(img, "naturalWidth", { value: natural.w });
  Object.defineProperty(img, "naturalHeight", { value: natural.h });
  placeAt(img, rect);
  document.body.append(img);
  return img;
}

const landed = (rect: FlyRect, over: Partial<FlyTarget> = {}): FlyTarget => ({
  pose: poseOfCrop(rect, FULL_CROP),
  placed: true,
  ready: true,
  ...over,
});

/** The frame the flying picture shows now, read back from its styles. */
function shownFrame(): FlyRect {
  const picture = screen.getByTestId("whiteboard-fly-picture");
  const move =
    /translate3d\(([-\d.e]+)px, ([-\d.e]+)px, 0\) scale\(([-\d.e]+), ([-\d.e]+)\)/.exec(
      picture.style.transform
    );
  const inset = /inset\(([-\d.]+)% ([-\d.]+)% ([-\d.]+)% ([-\d.]+)%/.exec(
    picture.style.clipPath
  );
  if (!move || !inset) throw new Error("The picture is not drawn.");
  const [x = 0, y = 0, sx = 0, sy = 0] = move.slice(1).map(Number);
  const [top = 0, right = 0, bottom = 0, left = 0] = inset
    .slice(1)
    .map((value) => Number(value) / 100);
  const w = Number.parseFloat(picture.style.width) * sx;
  const h = Number.parseFloat(picture.style.height) * sy;
  return {
    x: x + left * w,
    y: y + top * h,
    w: w * (1 - left - right),
    h: h * (1 - top - bottom),
  };
}

function expectFrame(actual: FlyRect, expected: FlyRect, digits = 0) {
  for (const key of ["x", "y", "w", "h"] as const) {
    expect(actual[key], key).toBeCloseTo(expected[key], digits);
  }
}

let clock: VirtualUiClock;
let restoreClock: () => void;

beforeEach(() => {
  clock = createVirtualUiClock();
  restoreClock = installUiClock(clock);
  vi.spyOn(HTMLCanvasElement.prototype, "getContext").mockImplementation((() =>
    fakeContext()) as unknown as HTMLCanvasElement["getContext"]);
});

afterEach(() => {
  act(() => whiteboardFly.cancelBoard(BOARD));
  cleanup();
  document.body.replaceChildren();
  delete document.documentElement.dataset.commaReducedMotion;
  restoreClock();
  vi.restoreAllMocks();
});

const frames = (count: number) => act(() => clock.advanceFrames(count));
const advance = (ms: number) => act(() => clock.advance(ms));

const get = (id: string) => document.getElementById(id)!;

const tree = (api: WhiteboardClient, focusTarget: WhiteboardFocusTarget | null) => (
  <CommaI18nProvider locale="zh-CN">
    <DraftSelectionsProvider>
      <WhiteboardFlyPortal />
      <WhiteboardPanel
        boardId="wb_1"
        conversationId="cnv1_1"
        focusTarget={focusTarget}
        groupId="grp_1"
        whiteboardClient={api}
        workspaceId="ws_1"
      />
    </DraftSelectionsProvider>
  </CommaI18nProvider>
);

describe("picture geometry", () => {
  it("shows a cover crop without stretching, and opens it to the whole picture", () => {
    const from = poseOfFit(SOURCE, 1200, 800, "cover");
    expectFrame(visibleFrame(from), SOURCE, 5);
    expect(from.box.w / from.box.h).toBeCloseTo(1.5, 5);

    const to = poseOfCrop(CARD, FULL_CROP);
    for (const p of [0.25, 0.5, 0.75]) {
      const pose = mixPose(from, to, p);
      expect(pose.box.w / pose.box.h).toBeCloseTo(1.5, 5);
    }
    expectFrame(visibleFrame(mixPose(from, to, 1)), CARD, 5);
  });

  it("fits a contained picture and a cropped card", () => {
    const contained = poseOfFit({ x: 0, y: 0, w: 300, h: 300 }, 1200, 800, "contain");
    expectFrame(visibleFrame(contained), { x: 0, y: 50, w: 300, h: 200 }, 5);

    const cropped = poseOfCrop(CARD, { u0: 0.25, v0: 0, u1: 0.75, v1: 0.5 });
    expectFrame(visibleFrame(cropped), CARD, 5);
    expect(cropped.box.w).toBeCloseTo(CARD.w * 2, 5);
  });
});

describe("pressed picture", () => {
  it("finds the picture its control belongs to, and none for other presses", () => {
    document.body.innerHTML = `
      <figure>
        <div><img id="a"><button id="on-a"></button></div>
        <div><img id="b"><button id="on-b"></button></div>
        <button id="on-group"></button>
        <span aria-hidden="true"><img id="tucked"></span>
      </figure>
      <div role="menu"><button id="menu-item"></button></div>`;
    placeAt(get("a"), { x: 0, y: 0, w: 100, h: 100 });
    placeAt(get("b"), { x: 0, y: 0, w: 120, h: 100 });
    placeAt(get("tucked"), { x: 0, y: 0, w: 900, h: 900 });

    expect(pressedMedia(get("a"))).toBe(get("a"));
    expect(pressedMedia(get("on-a"))).toBe(get("a"));
    expect(pressedMedia(get("on-b"))).toBe(get("b"));
    expect(pressedMedia(get("on-group"))).toBe(get("b"));
    expect(pressedMedia(get("menu-item"))).toBeNull();
    expect(pressedMedia(null)).toBeNull();
  });

  it("has nothing to fly without a box or a decoded picture", () => {
    expect(captureFlySource(null)).toBeNull();
    expect(captureFlySource(chatImage({ x: 0, y: 0, w: 0, h: 0 }))).toBeNull();
    expect(captureFlySource(chatImage(SOURCE, { w: 0, h: 0 }))).toBeNull();
    const gone = chatImage();
    gone.remove();
    expect(captureFlySource(gone)).toBeNull();
  });
});

describe("flight", () => {
  let controller: WhiteboardFlyController;
  let target: FlyTarget | null;
  const reveal = vi.fn();

  beforeEach(() => {
    controller = new WhiteboardFlyController();
    target = null;
    reveal.mockReset();
    render(<WhiteboardFlyPortal controller={controller} />);
  });

  const begin = (mediaKey = "m_1:0", media: HTMLImageElement | null = chatImage()) => {
    let id: number | undefined;
    act(() => {
      id = controller.begin({ boardKey: BOARD, mediaKey, media });
    });
    return id;
  };
  const openPanel = () =>
    controller.registerLanding(BOARD, { resolve: () => target, reveal });

  it("flies to an open board and hands over in one frame, then asks for no frame", () => {
    target = landed(CARD);
    openPanel();
    const id = begin();
    act(() => controller.claim(id, "n_1"));
    expectFrame(shownFrame(), SOURCE);
    expect(controller.hiddenNodeId(BOARD)).toBe("n_1");
    expect(controller.hiddenNodeId("grp_1::other")).toBeNull();

    // At the moment the canvas draws the card, the flight no longer hides it
    // and its own picture is already out of the frame.
    const root = screen.getByTestId("whiteboard-fly");
    reveal.mockImplementation(() => {
      expect(controller.hiddenNodeId(BOARD)).toBeNull();
      expect(root.style.visibility).toBe("hidden");
    });

    let last = shownFrame();
    let largestStep = 0;
    let steps = 0;
    while (controller.getFlight() && steps < 200) {
      frames(1);
      steps += 1;
      if (!controller.getFlight()) break;
      const next = shownFrame();
      largestStep = Math.max(largestStep, Math.hypot(next.x - last.x, next.y - last.y));
      last = next;
    }
    expect(steps * 16).toBeLessThanOrEqual(FLY_LIFT_MS + FLY_TRAVEL_MS + 48);
    // The last frame before the swap is where the card is: nothing jumps.
    expect(Math.abs(last.x - CARD.x)).toBeLessThan(4);
    expect(Math.abs(last.w - CARD.w)).toBeLessThan(4);
    expect(largestStep).toBeLessThan(140);
    expect(reveal).toHaveBeenCalledTimes(1);
    expect(screen.queryByTestId("whiteboard-fly")).toBeNull();
    expect(clock.pending()).toBe(0);
  });

  it("lifts in place while the sidebar opens, then follows its moving end", () => {
    const id = begin();
    frames(3);
    const waiting = shownFrame();
    // Lifted about its own middle, never carried along by the chat's reflow.
    expect(waiting.x + waiting.w / 2).toBeCloseTo(SOURCE.x + SOURCE.w / 2, 0);
    expect(waiting.w).toBeGreaterThan(SOURCE.w);

    // The panel mounts beyond the window's edge and slides in over 150 ms.
    const openedAt = clock.now();
    controller.registerLanding(BOARD, {
      resolve: () => {
        const left = 1 - Math.min(1, (clock.now() - openedAt) / 150);
        return landed({ ...CARD, x: CARD.x + 600 * left });
      },
      reveal,
    });
    act(() => controller.claim(id, "n_1"));
    advance(FLY_LIFT_MS + FLY_TRAVEL_MS - 40);
    expect(Math.abs(shownFrame().x - CARD.x)).toBeLessThan(12);
    advance(100);
    expect(controller.getFlight()).toBeNull();
    expect(reveal).toHaveBeenCalledTimes(1);
  });

  it("gives up on a sidebar that never opens", () => {
    begin();
    advance(FLY_PANEL_WAIT_MS + FLY_FADE_MS + 48);
    expect(controller.getFlight()).toBeNull();
    expect(screen.queryByTestId("whiteboard-fly")).toBeNull();
    expect(clock.pending()).toBe(0);
  });

  it("stands in for a card still being pinned, and glides to where it lands", () => {
    target = landed(CARD, { placed: false, ready: false });
    openPanel();
    const id = begin();
    advance(1_000);
    expectFrame(shownFrame(), CARD);

    target = landed({ ...CARD, x: CARD.x + 60 });
    act(() => controller.claim(id, "n_1"));
    frames(2);
    const gliding = shownFrame().x;
    expect(gliding).toBeGreaterThanOrEqual(CARD.x - 1);
    expect(gliding).toBeLessThan(CARD.x + 60);
    expect(reveal).not.toHaveBeenCalled();
    advance(240);
    expect(controller.getFlight()).toBeNull();
    expect(reveal).toHaveBeenCalledTimes(1);
  });

  it("gives the board back when a card never becomes ready", () => {
    target = landed(CARD, { ready: false });
    openPanel();
    const id = begin();
    act(() => controller.claim(id, "n_1"));
    advance(FLY_LIFT_MS + FLY_TRAVEL_MS + FLY_CARD_WAIT_MS + 48);
    // Fading out over the card, which is drawn again.
    expect(controller.hiddenNodeId(BOARD)).toBeNull();
    expect(reveal).toHaveBeenCalled();
    advance(FLY_FADE_MS + 48);
    expect(controller.getFlight()).toBeNull();
    expect(clock.pending()).toBe(0);
  });

  it("ends at once when the sidebar closes, its tab changes, or the panel goes", () => {
    target = landed(CARD);
    openPanel();
    begin();
    advance(160);
    expect(controller.getFlight()).not.toBeNull();
    target = null;
    frames(1);
    expect(controller.getFlight()).toBeNull();

    target = landed(CARD);
    const close = openPanel();
    begin();
    advance(160);
    close();
    frames(1);
    expect(controller.getFlight()).toBeNull();
    expect(clock.pending()).toBe(0);
  });

  it("ends when the portal unmounts, and starts none without it", () => {
    target = landed(CARD);
    openPanel();
    const id = begin();
    act(() => controller.claim(id, "n_1"));
    cleanup();
    act(() => clock.advanceFrames(1));
    expect(controller.getFlight()).toBeNull();
    expect(controller.hiddenNodeId(BOARD)).toBeNull();
    expect(reveal).toHaveBeenCalled();
    expect(begin()).toBeUndefined();
    expect(clock.pending()).toBe(0);
  });

  it("replaces a flight by another picture's, and keeps one pressed twice", () => {
    target = landed(CARD);
    openPanel();
    const first = begin("m_1:0");
    act(() => controller.claim(first, "n_1"));
    advance(160);
    expect(begin("m_1:0")).toBe(first);

    const second = begin("m_2:0", chatImage({ ...SOURCE, y: 500 }));
    expect(second).not.toBe(first);
    // The first card is on the board again, and its late answers move nothing.
    expect(reveal).toHaveBeenCalledTimes(1);
    expect(controller.hiddenNodeId(BOARD)).toBeNull();
    act(() => controller.claim(first, "n_1"));
    act(() => controller.cancel(first));
    expect(controller.getFlight()?.nodeId).toBeNull();
    expect(screen.getAllByTestId("whiteboard-fly")).toHaveLength(1);
    expectFrame(shownFrame(), { ...SOURCE, y: 500 });
    advance(FLY_LIFT_MS + FLY_TRAVEL_MS + 48);
    expect(controller.getFlight()).toBeNull();
  });

  it("does not fly with Reduce Motion, in a narrow window, or without a picture", () => {
    target = landed(CARD);
    openPanel();
    expect(begin("m_1:0", null)).toBeUndefined();

    const width = vi.spyOn(window, "innerWidth", "get").mockReturnValue(420);
    expect(begin()).toBeUndefined();
    width.mockRestore();

    document.documentElement.dataset.commaReducedMotion = "true";
    expect(begin()).toBeUndefined();
    expect(screen.queryByTestId("whiteboard-fly")).toBeNull();
    expect(clock.pending()).toBe(0);
  });
});

function boardNode(over: Partial<WhiteboardNode> = {}): WhiteboardNode {
  return {
    id: "n_1",
    kind: "image",
    title: "hero",
    x: 1000,
    y: 0,
    w: 400,
    h: 300,
    natural_w: 1200,
    natural_h: 900,
    z_index: 1,
    locked: false,
    asset: {
      file_path: "/uploads/aaaaaaaaaaaaaaaaaaaaaa-hero.png",
      mime_type: "image/png",
      source_conversation_id: "cnv1_1",
      source_message_id: "m_1",
      source_attachment_index: 0,
    },
    crop: { ...FULL_CROP },
    lineage: {
      parent_node_id: null,
      source_task_id: null,
      action: null,
      prompt: null,
    },
    pending_task: null,
    updated_at_ms: 1,
    ...over,
  };
}

function boardOf(nodes: WhiteboardNode[]) {
  return {
    ...createEmptyBoard({
      id: "wb_1",
      title: "Board",
      conversationId: "cnv1_1",
      nowMs: 1,
    }),
    nodes,
  };
}

describe("board side", () => {
  it("keeps a camera spring aimed at the middle of a viewport resized under it", () => {
    const engine = new WhiteboardEngine(boardOf([boardNode()]));
    engine.setViewportSize(800, 600);
    engine.startCameraSpringTo({ x: -800, y: 150, zoom: 1 }, 1_000);
    engine.tick(1_100);
    engine.setViewportSize(1_000, 700);
    expect(engine.getRestingCamera()).toEqual({ x: -700, y: 200, zoom: 1 });
    engine.tick(2_000);
    expect(engine.isCameraMoving()).toBe(false);
    expect(engine.getCamera()).toEqual({ x: -700, y: 200, zoom: 1 });
  });

  it("loads the hidden card without drawing it, then fades its selection in", () => {
    const text = vi.fn();
    vi.mocked(HTMLCanvasElement.prototype.getContext).mockImplementation((() =>
      fakeContext((method, args) => {
        if (method === "fillText") text(args[0]);
      })) as unknown as HTMLCanvasElement["getContext"]);
    const engine = new WhiteboardEngine(boardOf([boardNode({ x: 0 })]));
    engine.setViewportSize(800, 600);
    engine.selectNodes(["n_1"]);
    let hidden: string | null = "n_1";
    const loadAssetBlob = vi.fn(async () => null);
    const renderer = new WhiteboardRenderer({
      engine,
      lodCache: new LodImageCache(),
      loadAssetBlob,
      getHiddenNodeId: () => hidden,
    });
    renderer.attach(document.createElement("canvas"));

    renderer.renderFrame(clock.now());
    expect(loadAssetBlob).toHaveBeenCalledTimes(1);
    expect(text).not.toHaveBeenCalledWith("hero");

    hidden = null;
    renderer.renderFrame(clock.now());
    expect(text).toHaveBeenCalledWith("hero");
    renderer.requestDraw();
    clock.advance(400);
    expect(clock.pending()).toBe(0);
    renderer.dispose();
  });

  it("claims the flight for the card a chat picture opens, and ends it on a dead board", async () => {
    const client = (over: Partial<WhiteboardClient> = {}): WhiteboardClient => ({
      getWhiteboard: vi.fn(async () => ({
        kind: "ok" as const,
        board: boardOf([]),
        revision: "a".repeat(64),
      })),
      putWhiteboard: vi.fn(async (_group, board) => ({
        kind: "ok" as const,
        board,
        revision: "b".repeat(64),
      })),
      pinMessageAttachment: vi.fn(),
      uploadGroupFile: vi.fn(),
      fetchGroupFileBlob: vi.fn(async () => null),
      runImageOp: vi.fn(),
      ...over,
    });
    const fly = () => {
      let id: number | undefined;
      act(() => {
        id = whiteboardFly.begin({
          boardKey: BOARD,
          mediaKey: "m_1:0",
          media: chatImage(),
        });
      });
      return id;
    };

    const api = client();
    const view = render(tree(api, null));
    await waitFor(() =>
      expect(screen.getByTestId("whiteboard-panel")).toHaveAttribute(
        "data-board-ready",
        "true"
      )
    );
    expect(screen.queryByTestId("whiteboard-empty-state")).toBeNull();
    const flightId = fly();
    // Empty canvas stays clean without empty-state copy before or during inbound flight.
    expect(screen.queryByTestId("whiteboard-empty-state")).toBeNull();
    view.rerender(
      tree(api, {
        messageId: "m_1",
        attachmentIndex: 0,
        filePath: "/uploads/aaaaaaaaaaaaaaaaaaaaaa-hero.png",
        fileName: "hero.png",
        naturalWidth: 1200,
        naturalHeight: 800,
        flightId,
        requestId: 1,
      })
    );
    const flight = whiteboardFly.getFlight() as WhiteboardFlight | null;
    expect(flight?.nodeId).toEqual(expect.any(String));
    advance(400);
    await waitFor(() => expect(api.putWhiteboard).toHaveBeenCalled());
    const saved = vi.mocked(api.putWhiteboard).mock.calls.at(-1)![1];
    // The card takes the picture's own shape.
    expect(saved.nodes[0]!.w / saved.nodes[0]!.h).toBeCloseTo(1.5, 2);
    expect(saved.nodes[0]!.id).toBe(flight?.nodeId);
    view.unmount();

    const dead = client({
      getWhiteboard: vi.fn(async () => ({
        kind: "error" as const,
        status: 503,
        message: "HTTP 503",
      })),
    });
    render(tree(dead, null));
    await screen.findByTestId("whiteboard-load-error");
    fly();
    expect(whiteboardFly.getFlight()).toBeNull();
  });
});
