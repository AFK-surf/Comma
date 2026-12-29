import { initializeCommaI18n } from "@comma/i18n";
import { CommaI18nProvider } from "@comma/i18n/react";
import { installUiClock } from "@comma/ui/clock";
import { createVirtualUiClock } from "@comma/ui/clock/virtual";
import { ChatPanelVideo } from "@comma/ui/components/chat-panel";
import { cleanup, fireEvent, render, screen } from "@comma/test-utils/render";
import { createScriptedCore } from "@comma/test-utils/scripted-core";
import { testEpoch } from "@comma/test-utils/test-clock";
import { act, useState, type ReactNode } from "react";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import type {
  ChatAttachment,
  ChatImagePreviewRef,
  ChatMediaKind,
  LocalFilePreview,
} from "@comma/core/chat";
import { MessageAttachments } from "../../attachments/MessageAttachments";
import { ThreadFileSourceContext } from "../../threadContexts";
import {
  ChatMediaGeneratingCard,
  ChatMediaLandingOverlay,
} from "../ChatMediaGeneratingCard";
import { MediaLandingContext } from "../chatMediaGeneration";
import { MEDIA_LANDING_MS, mediaStage, type CanvasMediaKind } from "../mediaStage";

const kinds: readonly CanvasMediaKind[] = ["image", "video"];

let clock: ReturnType<typeof createVirtualUiClock>;
let uninstallClock: () => void;

beforeEach(() => {
  initializeCommaI18n(["en"]);
  clock = createVirtualUiClock({ start: testEpoch });
  uninstallClock = installUiClock(clock);
});

afterEach(() => {
  cleanup();
  // The stage lets its shader go a while after its last card.
  act(() => clock.advance(10_000));
  uninstallClock();
  document.documentElement.removeAttribute("data-comma-reduced-motion");
  vi.unstubAllGlobals();
  vi.restoreAllMocks();
});

const advance = (ms: number) => act(() => clock.advance(ms));

/** Says when what is observed comes into sight or leaves it. */
function stubSight() {
  const told: ((entries: { isIntersecting: boolean }[]) => void)[] = [];
  vi.stubGlobal(
    "IntersectionObserver",
    class {
      constructor(tell: (entries: { isIntersecting: boolean }[]) => void) {
        told.push(tell);
      }
      observe() {}
      unobserve() {}
      disconnect() {}
    }
  );
  return (isIntersecting: boolean) =>
    act(() => {
      for (const tell of told) tell([{ isIntersecting }]);
      clock.advance(32);
    });
}

describe.each(kinds)("ChatMediaGeneratingCard of %s", (kind) => {
  it("moves while it stands and leaves nothing running", () => {
    const { unmount } = render(<ChatMediaGeneratingCard kind={kind} nodeId="conv" />);
    expect(screen.getByTestId(`chat-${kind}-generating-card`)).toBeTruthy();
    advance(500);
    expect(mediaStage.isMoving).toBe(true);
    unmount();
    expect(mediaStage.cardCount).toBe(0);
    expect(mediaStage.isMoving).toBe(false);
  });

  it("rests off screen, on a surface that is not shown and in a hidden document", () => {
    const see = stubSight();
    const { rerender } = render(<ChatMediaGeneratingCard kind={kind} nodeId="conv" />);
    see(false);
    expect(mediaStage.isMoving).toBe(false);
    see(true);
    expect(mediaStage.isMoving).toBe(true);

    rerender(
      <ChatMediaGeneratingCard kind={kind} nodeId="conv" surfaceActive={false} />
    );
    advance(32);
    expect(mediaStage.isMoving).toBe(false);
    rerender(<ChatMediaGeneratingCard kind={kind} nodeId="conv" />);
    advance(32);
    expect(mediaStage.isMoving).toBe(true);

    const hidden = vi.spyOn(document, "hidden", "get").mockReturnValue(true);
    act(() => void document.dispatchEvent(new Event("visibilitychange")));
    expect(mediaStage.isMoving).toBe(false);
    hidden.mockReturnValue(false);
    act(() => void document.dispatchEvent(new Event("visibilitychange")));
    expect(mediaStage.isMoving).toBe(true);
  });

  it("stands still under reduced motion, and has nothing to uncover", () => {
    document.documentElement.setAttribute("data-comma-reduced-motion", "true");
    const landed = vi.fn();
    render(<ChatMediaGeneratingCard kind={kind} nodeId="conv" />);
    render(<ChatMediaLandingOverlay kind={kind} nodeId="m" onLanded={landed} />);
    advance(32);
    expect(screen.getByTestId(`chat-${kind}-generating-card`)).toBeTruthy();
    expect(screen.queryByTestId(`chat-${kind}-reveal-canvas`)).toBeNull();
    expect(landed).toHaveBeenCalledTimes(1);
    expect(mediaStage.isMoving).toBe(false);
  });
});

const canvasIn = (testId: string) => screen.getByTestId(testId).querySelector("canvas");

describe("the canvases of cards in sight", () => {
  beforeEach(() => {
    vi.spyOn(HTMLElement.prototype, "clientWidth", "get").mockReturnValue(320);
    vi.spyOn(HTMLElement.prototype, "clientHeight", "get").mockReturnValue(180);
  });

  it("goes from the placeholder to the medium in its place, and is let go in a while", () => {
    const { rerender, unmount } = render(
      <ChatMediaGeneratingCard kind="video" nodeId="conv" />
    );
    const canvas = canvasIn("chat-video-generating-card");
    expect(canvas).not.toBeNull();
    rerender(<ChatMediaLandingOverlay kind="video" nodeId="m" onLanded={() => {}} />);
    expect(canvasIn("chat-video-reveal-canvas")).toBe(canvas);
    expect(mediaStage.canvasCount).toBe(1);
    unmount();
    advance(10_000);
    expect(mediaStage.canvasCount).toBe(0);
  });

  it("is there only while the card is in sight", () => {
    const see = stubSight();
    render(<ChatMediaGeneratingCard kind="video" nodeId="conv" />);
    see(false);
    expect(canvasIn("chat-video-generating-card")).toBeNull();
    see(true);
    expect(canvasIn("chat-video-generating-card")).not.toBeNull();
  });

  it("are few, however many cards there are, and each card is uncovered all the same", () => {
    const landed = vi.fn();
    vi.spyOn(HTMLMediaElement.prototype, "readyState", "get").mockReturnValue(4);
    render(
      <>
        {Array.from({ length: 20 }, (_, index) => (
          <div key={index}>
            <video muted />
            <ChatMediaLandingOverlay
              kind="video"
              nodeId={String(index)}
              onLanded={landed}
            />
          </div>
        ))}
      </>
    );
    expect(mediaStage.canvasCount).toBeLessThanOrEqual(6);
    advance(MEDIA_LANDING_MS.video + 32);
    expect(landed).toHaveBeenCalledTimes(20);
  });
});

/** A context of which `own` is told, and which takes everything else. */
const context = (own: Record<string, () => unknown>) =>
  new Proxy(own, {
    get: (target, key) =>
      target[String(key)] ??
      (/^[A-Z0-9_]+$/.test(String(key)) ? 1 : () => ({ addColorStop: () => {} })),
    set: () => true,
  });

/** Contexts as a browser hands them out: a canvas that had GL's never gets a 2D one. */
function stubContexts({ links = true, lost = false } = {}) {
  vi.spyOn(navigator, "userAgent", "get").mockReturnValue("a browser");
  vi.stubGlobal(
    "Image",
    class {
      private onLoad: (() => void) | undefined;
      addEventListener(_type: string, onLoad: () => void) {
        this.onLoad = onLoad;
      }
      set src(_url: string) {
        this.onLoad?.();
      }
    }
  );
  const made = new Map<EventTarget, { gl: boolean; lost: boolean }>();
  vi.spyOn(HTMLCanvasElement.prototype, "getContext").mockImplementation(function (
    this: HTMLCanvasElement,
    type: string
  ) {
    const gl = type !== "2d";
    const had = made.get(this);
    if (had && had.gl !== gl) return null;
    const state = had ?? { gl, lost };
    made.set(this, state);
    return context({
      getExtension: () => null,
      getProgramParameter: () => links,
      isContextLost: () => state.lost,
    }) as never;
  });
  return {
    /** How many GL contexts were made. */
    count: () => [...made.values()].filter((state) => state.gl).length,
    lose: (canvas: HTMLCanvasElement) => {
      made.get(canvas)!.lost = true;
      act(() => void canvas.dispatchEvent(new Event("webglcontextlost")));
    },
  };
}

const card = () => screen.getByTestId("chat-video-generating-card");
/** The box shows a drawn canvas, or else its own ground: never what is under it. */
const isDrawn = () => !/background-color/.test(card().outerHTML);

/** Cards from the `first` to the seventh, each itself from one render to the next. */
const cardsFrom = (first: number) =>
  Array.from({ length: 7 - first }, (_, index) => String(first + index)).map((id) => (
    <ChatMediaGeneratingCard key={id} kind="video" nodeId={id} />
  ));

describe("a card whose canvas fails it", () => {
  beforeEach(() => {
    vi.spyOn(HTMLElement.prototype, "clientWidth", "get").mockReturnValue(320);
    vi.spyOn(HTMLElement.prototype, "clientHeight", "get").mockReturnValue(180);
  });
  // Contexts lost long ago are forgotten.
  afterEach(() => {
    cleanup();
    advance(200_000);
  });

  it("rests on its ground when the context is lost, then gets another, standing still too", () => {
    document.documentElement.setAttribute("data-comma-reduced-motion", "true");
    const contexts = stubContexts();
    render(<ChatMediaGeneratingCard kind="video" nodeId="conv" />);
    const first = card().querySelector("canvas")!;
    expect(isDrawn()).toBe(true);
    contexts.lose(first);
    advance(32);
    expect(card().querySelector("canvas")).toBeNull();
    expect(isDrawn()).toBe(false);
    advance(2_000);
    expect(card().querySelector("canvas")).not.toBeNull();
    expect(card().querySelector("canvas")).not.toBe(first);
    expect(isDrawn()).toBe(true);
  });

  it("does not make contexts over and over where each is lost at once", () => {
    const contexts = stubContexts({ lost: true });
    render(<ChatMediaGeneratingCard kind="video" nodeId="conv" />);
    advance(10_000);
    expect(contexts.count()).toBeGreaterThan(1);
    expect(contexts.count()).toBeLessThan(6);
    expect(isDrawn()).toBe(false);
  });

  it("gets the canvas another card leaves, standing still too", () => {
    document.documentElement.setAttribute("data-comma-reduced-motion", "true");
    stubContexts();
    const { container, rerender } = render(<>{cardsFrom(0)}</>);
    advance(32);
    expect(container.querySelectorAll("canvas")).toHaveLength(6);
    rerender(<>{cardsFrom(1)}</>);
    advance(32);
    expect(container.querySelectorAll("canvas")).toHaveLength(6);
  });

  it("leaves its canvas to others while its surface is not shown", () => {
    stubContexts();
    const { rerender } = render(<ChatMediaGeneratingCard kind="video" nodeId="conv" />);
    rerender(
      <ChatMediaGeneratingCard kind="video" nodeId="conv" surfaceActive={false} />
    );
    expect(card().querySelector("canvas")).toBeNull();
    expect(isDrawn()).toBe(false);
    rerender(<ChatMediaGeneratingCard kind="video" nodeId="conv" />);
    advance(32);
    expect(isDrawn()).toBe(true);
  });

  // The last: from here on the page is known to have no GL for this.
  it("is drawn without GL where GL does not run its shader", () => {
    const contexts = stubContexts({ links: false });
    render(<ChatMediaGeneratingCard kind="video" nodeId="conv" />);
    expect(isDrawn()).toBe(false);
    advance(64);
    expect(isDrawn()).toBe(true);
    advance(1_000);
    expect(contexts.count()).toBe(1);
  });
});

/** The canvas over what `medium` paints it on, or over an empty box. */
function overlay(
  kind: CanvasMediaKind,
  medium: (canvas: ReactNode) => ReactNode = (canvas) => <div>{canvas}</div>
) {
  const landed = vi.fn();
  render(
    <CommaI18nProvider>
      <div data-testid="box">
        {medium(<ChatMediaLandingOverlay kind={kind} nodeId="m" onLanded={landed} />)}
      </div>
    </CommaI18nProvider>
  );
  const covered = () => screen.queryByTestId(`chat-${kind}-reveal-canvas`) !== null;
  return { covered, landed };
}

const image = (canvas: ReactNode) => (
  <div>
    <img alt="" className="chat-panel-image-group-card-content" src="blob:a" />
    {canvas}
  </div>
);
const video = (canvas: ReactNode) => (
  <ChatPanelVideo alt="clip.mp4" overlay={canvas} poster="" src="blob:v" />
);
const inBox = (tag: string) => screen.getByTestId("box").querySelector(tag)!;

describe("ChatMediaLandingOverlay", () => {
  /** Halfway it still covers; at the end it is gone, says so once and rests. */
  function expectUncovers(
    kind: CanvasMediaKind,
    { covered, landed }: ReturnType<typeof overlay>
  ) {
    advance(MEDIA_LANDING_MS[kind] / 2);
    expect(covered()).toBe(true);
    advance(MEDIA_LANDING_MS[kind]);
    expect(covered()).toBe(false);
    expect(landed).toHaveBeenCalledTimes(1);
    expect(mediaStage.cardCount).toBe(0);
    expect(mediaStage.isMoving).toBe(false);
  }

  it("uncovers an image once it is loaded", () => {
    const seen = overlay("image", image);
    advance(20_000);
    expect(seen.covered()).toBe(true);
    fireEvent.load(inBox("img"));
    expectUncovers("image", seen);
  });

  it("uncovers a video at its first frame", () => {
    const seen = overlay("video", video);
    advance(1_000);
    expect(seen.covered()).toBe(true);
    fireEvent(inBox("video"), new Event("loadeddata"));
    expectUncovers("video", seen);
  });

  it("never keeps Play from a video that shows no frame until it is played", () => {
    const seen = overlay("video", video);
    advance(4_000);
    expectUncovers("video", seen);
  });

  it("goes on while the video's file is still being opened", () => {
    const seen = overlay("video");
    advance(30_000);
    expect(seen.covered()).toBe(true);
    expect(mediaStage.isMoving).toBe(true);
  });

  it.each([
    ["image", image, "img"],
    ["video", video, "video"],
  ] as const)("leaves at once when the %s cannot be shown", (kind, medium, tag) => {
    const seen = overlay(kind, medium);
    fireEvent.error(inBox(tag));
    expect(seen.covered()).toBe(false);
    expect(seen.landed).toHaveBeenCalledTimes(1);
    expect(mediaStage.cardCount).toBe(0);
  });
});

/** The message's images (or its other media of one `kind`) came in live. */
function LiveImages({
  children,
  kind: live = "image",
  messageId,
  onEnd,
}: {
  children: ReactNode;
  kind?: ChatMediaKind;
  messageId: string;
  onEnd?: (messageId: string) => void;
}) {
  const [landing, setLanding] = useState(true);
  return (
    <CommaI18nProvider>
      <MediaLandingContext.Provider
        value={{
          isLanding: (kind, id) => landing && kind === live && id === messageId,
          endLanding: (_kind, id) => {
            onEnd?.(id);
            setLanding(false);
          },
        }}
      >
        {children}
      </MediaLandingContext.Provider>
    </CommaI18nProvider>
  );
}

const TINY_PNG_URL =
  "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVQIHWP4z8DwHwAFgAI/ScLbtAAAAABJRU5ErkJggg==";

function makeLocalImageAttachment(index: number): ChatAttachment {
  return {
    blockType: "image",
    fileName: `gen-${index + 1}.png`,
    localFileRef: `lfi1_${String(index).repeat(43).slice(0, 43)}`,
    mimeType: "image/png",
    size: 67,
  };
}

describe("MessageAttachments whose images came in live", () => {
  it("renders fill normal-map skeleton in both placeholder and progressive loading slots while blobs fetch", async () => {
    const core = createScriptedCore();

    // 1. Single image still fetching -> placeholder card renders fill skeleton (no gray flash).
    let resolveFirst!: (value: LocalFilePreview | undefined) => void;
    const singlePreview = vi.fn(
      () =>
        new Promise<LocalFilePreview | undefined>((resolve) => {
          resolveFirst = resolve;
        })
    );
    const { container: singleContainer, unmount: unmountSingle } = render(
      core.wrap(
        <LiveImages messageId="msg_p1a_single">
          <MessageAttachments
            attachments={[makeLocalImageAttachment(0)]}
            fromAgent
            messageId="msg_p1a_single"
            onPreviewLocalFile={singlePreview}
            section="all"
          />
        </LiveImages>
      )
    );
    const placeholderFill = singleContainer.querySelector(
      '[data-comma-image-group-placeholder] [data-testid="chat-image-generating-card"][data-fill="true"]'
    );
    expect(placeholderFill).not.toBeNull();
    resolveFirst(undefined);
    unmountSingle();

    // 2. Two images: #0 ready, #1 still loading -> loading slot in ChatPanelImageGroup renders fill skeleton.
    let resolveSecond!: (value: LocalFilePreview | undefined) => void;
    const multiPreview = vi.fn((ref: ChatImagePreviewRef) => {
      if (typeof ref === "string" && ref.startsWith("lfi1_0")) {
        return Promise.resolve({ url: TINY_PNG_URL, release: vi.fn() });
      }
      return new Promise<LocalFilePreview | undefined>((resolve) => {
        resolveSecond = resolve;
      });
    });
    const { container: multiContainer } = render(
      core.wrap(
        <LiveImages messageId="msg_p1a_multi">
          <MessageAttachments
            attachments={[makeLocalImageAttachment(0), makeLocalImageAttachment(1)]}
            fromAgent
            messageId="msg_p1a_multi"
            onPreviewLocalFile={multiPreview}
            section="all"
          />
        </LiveImages>
      )
    );

    await screen.findByRole("img", { name: "gen-1.png" });
    const loadingCardFill = multiContainer.querySelector(
      '.chat-panel-image-group-card[data-loading="true"] [data-testid="chat-image-generating-card"][data-fill="true"]'
    );
    expect(loadingCardFill).not.toBeNull();
    expect(screen.getAllByTestId("chat-image-reveal-canvas")).toHaveLength(1);
    resolveSecond(undefined);
  });

  it("aligns position-based imageIds with non-image leading attachments and marks revealed when late sibling fails", async () => {
    const core = createScriptedCore();
    const markRevealed = vi.fn();

    let resolveSecond!: (value: LocalFilePreview | undefined) => void;
    const preview = vi.fn((ref: ChatImagePreviewRef) => {
      if (typeof ref === "string" && ref.startsWith("lfi1_0")) {
        return Promise.resolve({ url: TINY_PNG_URL, release: vi.fn() });
      }
      return new Promise<LocalFilePreview | undefined>((resolve) => {
        resolveSecond = resolve;
      });
    });

    const mixedAttachments: ChatAttachment[] = [
      {
        blockType: "file",
        fileName: "notes.pdf",
        mimeType: "application/pdf",
        size: 1024,
      },
      makeLocalImageAttachment(0),
      makeLocalImageAttachment(1),
    ];

    render(
      core.wrap(
        <LiveImages messageId="msg_p1b" onEnd={markRevealed}>
          <MessageAttachments
            attachments={mixedAttachments}
            fromAgent
            messageId="msg_p1b"
            onPreviewLocalFile={preview}
            section="all"
          />
        </LiveImages>
      )
    );

    const img = await screen.findByRole("img", { name: "gen-1.png" });
    fireEvent.load(img);
    act(() => {
      clock.advance(MEDIA_LANDING_MS.image + 32);
    });
    // Image 1 finished revealing, but image 2 is still pending so group is not settled yet.
    expect(markRevealed).not.toHaveBeenCalled();

    // Now image 2 settles as unavailable -> imageGroupSettled flips true -> effect must call markRevealed!
    await act(async () => {
      resolveSecond(undefined);
      await Promise.resolve();
    });
    expect(markRevealed).toHaveBeenCalledWith("msg_p1b");
  });

  it("reveals only visible cards in a >3 collapsed stack and marks revealed without replaying on later expand", async () => {
    const core = createScriptedCore();
    const markRevealedSpy = vi.fn();

    const preview = vi.fn(async () => ({ url: TINY_PNG_URL, release: vi.fn() }));
    const fiveImages = Array.from({ length: 5 }, (_, i) => makeLocalImageAttachment(i));

    const stack = (
      <LiveImages messageId="msg_p2c" onEnd={markRevealedSpy}>
        <MessageAttachments
          attachments={fiveImages}
          fromAgent
          messageId="msg_p2c"
          onPreviewLocalFile={preview}
          section="all"
        />
      </LiveImages>
    );

    const { container } = render(core.wrap(stack));

    await screen.findByRole("img", { name: "gen-1.png" });
    // Collapsed 5-image stack paints 3 visible cards (0, r1, r2), so exactly 3 reveal overlays mount.
    expect(screen.getAllByTestId("chat-image-reveal-canvas")).toHaveLength(3);

    const visibleImgs = container.querySelectorAll("img");
    expect(visibleImgs).toHaveLength(3);
    for (const img of visibleImgs) {
      fireEvent.load(img);
    }

    act(() => {
      clock.advance(MEDIA_LANDING_MS.image + 32);
    });

    expect(markRevealedSpy).toHaveBeenCalledWith("msg_p2c");
    expect(screen.queryByTestId("chat-image-reveal-canvas")).toBeNull();
    expect(mediaStage.cardCount).toBe(0);
    expect(mediaStage.isMoving).toBe(false);

    // Expanding the stack later must show all 5 images with 0 replayed reveal overlays.
    fireEvent.click(screen.getByRole("button", { name: "5 Images" }));
    expect(container.querySelectorAll("img")).toHaveLength(5);
    expect(screen.queryByTestId("chat-image-reveal-canvas")).toBeNull();
  });
});

/** What the host says of the files the message streams. */
type Stream = { status: "opening" | "ready" | "failed"; url: string | null };

function showLive(kind: ChatMediaKind, attachments: readonly ChatAttachment[]) {
  const ended = vi.fn();
  let stream: Stream = { status: "opening", url: null };
  const core = createScriptedCore({
    values: (topic) => (topic.topic === "fileStream" ? stream : undefined),
  });
  render(
    core.wrap(
      <LiveImages kind={kind} messageId="m" onEnd={ended}>
        <ThreadFileSourceContext.Provider value={{ conversationId: "c", groupId: "g" }}>
          <MessageAttachments
            attachments={[...attachments]}
            fromAgent
            messageId="m"
            section="all"
          />
        </ThreadFileSourceContext.Provider>
      </LiveImages>
    )
  );
  return {
    ended,
    tell: (next: Stream) =>
      act(async () => {
        stream = next;
        core.emit("fileStream", next);
        await Promise.resolve();
      }),
  };
}

const play = () => screen.getByRole("button", { name: "Play audio" });

describe("a sound being made", () => {
  it("is the player it comes in, taking no press", () => {
    render(<ChatMediaGeneratingCard kind="audio" nodeId="conv" />);
    expect(screen.getByRole("group")).toHaveAttribute("aria-busy", "true");
    for (const button of screen.getAllByRole("button")) expect(button).toBeDisabled();
    expect(screen.getByText("--:--")).toBeTruthy();
  });

  it("rests once its Play has opened into the loading ring", () => {
    render(<ChatMediaGeneratingCard kind="audio" nodeId="conv" />);
    expect(clock.pending()).toBeGreaterThan(0);
    advance(1_000);
    expect(clock.pending()).toBe(0);
  });
});

describe("MessageAttachments whose video or sound came in live", () => {
  const sound: ChatAttachment = {
    attachmentIndex: 0,
    blockType: "file",
    fileName: "intro.mp3",
    mimeType: "audio/mpeg",
    size: 9,
  };

  it("keeps the sound's player loading until it can play, once", async () => {
    const { ended, tell } = showLive("audio", [sound]);
    expect(screen.getByRole("group", { name: "intro.mp3" })).toBeTruthy();
    expect(play()).toBeDisabled();
    expect(ended).not.toHaveBeenCalled();
    await tell({ status: "ready", url: "comma-file://stream/one" });
    expect(play()).toBeEnabled();
    expect(ended).toHaveBeenCalledTimes(1);
  });

  it("shows the sound's file where it cannot play", async () => {
    const { ended, tell } = showLive("audio", [sound]);
    await tell({ status: "failed", url: null });
    expect(screen.getByText("intro.mp3")).toBeTruthy();
    expect(screen.queryByRole("button", { name: "Play audio" })).toBeNull();
    expect(ended).toHaveBeenCalledTimes(1);
  });

  it("lets a sound that was there before be played at once", () => {
    const { ended } = showLive("video", [sound]);
    expect(play()).toBeEnabled();
    expect(ended).toHaveBeenCalledTimes(1);
  });

  it("holds nothing for a video that shows as a file", () => {
    const { ended } = showLive("video", [
      { blockType: "file", fileName: "clip.avi", mimeType: "video/x-msvideo", size: 9 },
    ]);
    expect(screen.queryByTestId("chat-video-reveal-canvas")).toBeNull();
    expect(screen.getByText("clip.avi")).toBeTruthy();
    expect(ended).toHaveBeenCalledTimes(1);
  });
});
