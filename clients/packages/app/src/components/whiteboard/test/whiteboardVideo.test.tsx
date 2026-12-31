import { renderWithLocale } from "../../../test/renderWithLocale";
import {
  act,
  cleanup,
  fireEvent,
  render,
  screen,
  waitFor,
} from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { initializeCommaI18n } from "@comma/i18n";
import { afterEach, describe, expect, it, onTestFinished, vi } from "vitest";
import { CommaI18nProvider } from "@comma/i18n/react";
import { installUiClock } from "@comma/ui/clock";
import { commaReducedMotionAttribute } from "@comma/ui/tokens";
import { createVirtualUiClock } from "@comma/ui/clock/virtual";
import {
  composeMessageWithSelections,
  createChatDraftSelection,
  DraftSelectionsProvider,
} from "../../chat/composer/draftSelections";
import { CommaAuthContext, type CommaAuthContextValue } from "../../auth-context";
import {
  canSplitVideoAt,
  createEmptyBoard,
  effectiveVideoRange,
  formatVideoTime,
  formatVideoTrimReadout,
  FULL_CROP,
  isVideoEdited,
  isVideoTrimmed,
  LodImageCache,
  mergeBoards,
  normalizeVideoMeta,
  validateBoard,
  WhiteboardEngine,
  WhiteboardRenderer,
  type WhiteboardDocument,
  type WhiteboardNode,
} from "../engine";
import {
  captureLoadedVideoSnapshot,
  classifyWhiteboardFile,
  placeDroppedBatch,
  seekVideoCoalesced,
  WHITEBOARD_MEDIA_DRAG_MIME,
} from "../mediaDrop";
import { whiteboardMediaFileStem, whiteboardMediaTitle } from "../mediaTitle";
import { VideoEditorBar } from "../VideoEditorBar";
import type { WhiteboardClient } from "../whiteboardApi";
import { WhiteboardPanel } from "../WhiteboardPanel";
import {
  clearLoadedWhiteboardMediaKeys,
  clearWhiteboardSendToChat,
  enqueueIncomingWhiteboardImage,
  patchIncomingVideoPoster,
  recordWhiteboardSendToChat,
  subscribeIncomingVideoPosterPatches,
} from "../whiteboardStore";

const sends: { conversationId: string; text: string }[] = [];
let mockUseTopicImpl:
  | ((topic: unknown) => { value: unknown; loading?: boolean; error?: unknown })
  | null = null;
let mockChatChannel: {
  messages: unknown[];
  listeners: Set<() => void>;
} | null = null;

vi.mock("@comma/core-client", () => ({
  useCall: () => vi.fn(),
  useTopic: (topic: unknown) =>
    mockUseTopicImpl ? mockUseTopicImpl(topic) : { value: undefined },
}));

vi.mock("../../chat/ChatProvider", () => {
  const getRegistry = () => ({
    retain: (_w: string, _g: string, convId: string) => ({
      channel: {
        getSnapshot: () => ({
          messages: mockChatChannel?.messages ?? [],
          status: "ready",
        }),
        subscribe: (listener: () => void) => {
          const ch = mockChatChannel;
          if (!ch) return () => {};
          ch.listeners.add(listener);
          return () => {
            ch.listeners.delete(listener);
          };
        },
        send: (text: string) => {
          sends.push({ conversationId: convId, text });
        },
      },
      release: () => {},
    }),
  });
  return {
    useChatRegistry: getRegistry,
    useOptionalChatRegistry: getRegistry,
  };
});

const BASE_TS = 1_798_259_900_000;

afterEach(() => {
  cleanup();
  vi.restoreAllMocks();
  localStorage.clear();
  sends.length = 0;
  mockUseTopicImpl = null;
  mockChatChannel = null;
});

function createFakeAuth(): CommaAuthContextValue {
  const controller = new AbortController();
  return {
    apiBaseUrl: "https://api.example",
    authenticated: true,
    productLease: {} as CommaAuthContextValue["productLease"],
    sessionSignal: controller.signal,
    sessionTransport: {
      credentials: "include",
      signal: controller.signal,
      applyHeaders: () => {},
      reportSessionRejection: () => {},
    },
    signOut: () => {},
    userEmail: "lin@example.com",
  };
}

function makeVideoNode(overrides: Partial<WhiteboardNode> = {}): WhiteboardNode {
  return {
    id: "n_vid_1",
    kind: "video",
    title: "IMG_4821",
    x: 40,
    y: 40,
    w: 320,
    h: 180,
    natural_w: 1920,
    natural_h: 1080,
    z_index: 1,
    locked: false,
    asset: {
      file_path: "/uploads/aaaaaaaaaaaaaaaaaaaaaa-IMG_4821.mov",
      mime_type: "video/quicktime",
      source_conversation_id: "cnv1_vid",
      source_message_id: null,
      source_attachment_index: null,
    },
    crop: { ...FULL_CROP },
    video: {
      duration_ms: 12_400,
      poster_path: "/uploads/bbbbbbbbbbbbbbbbbbbbbb-IMG_4821-poster.png",
      muted: false,
      playback_rate: 1,
    },
    lineage: {
      parent_node_id: null,
      source_task_id: "cnv1_vid",
      action: null,
      prompt: null,
    },
    pending_task: null,
    updated_at_ms: BASE_TS,
    ...overrides,
  };
}

/** jsdom lays out nothing: give the canvas a desktop-sized viewport. */
function mockDesktopViewport(width = 800, height = 600): void {
  vi.spyOn(HTMLElement.prototype, "getBoundingClientRect").mockReturnValue({
    x: 0,
    y: 0,
    left: 0,
    top: 0,
    right: width,
    bottom: height,
    width,
    height,
    toJSON: () => ({}),
  });
}

/** Desktop viewport where the open Video Editor Bar lays out at its real height. */
function mockDesktopLayout(width = 800, height = 600, editorBarH = 138): void {
  vi.spyOn(HTMLElement.prototype, "getBoundingClientRect").mockImplementation(function (
    this: HTMLElement
  ) {
    const h = this.dataset.testid === "whiteboard-video-editor" ? editorBarH : height;
    return {
      x: 0,
      y: 0,
      left: 0,
      top: 0,
      right: width,
      bottom: h,
      width,
      height: h,
      toJSON: () => ({}),
    };
  });
}

function zoomLabel(): string | null {
  return screen.getByTestId("whiteboard-zoom-menu").textContent;
}

function makeFakeContext(texts: string[]): CanvasRenderingContext2D {
  const sink: object = new Proxy(() => {}, {
    get: (_t, key) => {
      if (key === "fillText") {
        return (text: string) => {
          texts.push(text);
        };
      }
      if (key === Symbol.toPrimitive) return () => 0;
      if (key === "width") return 28;
      return sink;
    },
    apply: () => sink,
    set: () => true,
  });
  return sink as CanvasRenderingContext2D;
}

function rulerLabel(text: string): HTMLElement {
  return screen
    .getAllByTestId("whiteboard-video-ruler-label")
    .find((el) => el.textContent === text)!;
}

describe("Whiteboard Video Nodes, Drag-and-Drop & Dedicated Video Toolbar (v6 §7)", () => {
  it("validates video schema, enforces 200ms min trim, preserves video on 412 merge, and supports atomic Undo on trim", () => {
    expect(formatVideoTime(0)).toBe("00:00");
    expect(formatVideoTime(12_400)).toBe("00:12");
    expect(formatVideoTime(65_000)).toBe("01:05");
    expect(formatVideoTrimReadout(2600, 12_400)).toBe("00:02.6 – 00:12.4 (9.8s)");
    expect(formatVideoTrimReadout(2560, 12_040)).toBe("00:02.6 – 00:12.0 (9.4s)");

    // Trim shorter than 200ms is dropped cleanly
    const tooShort = normalizeVideoMeta({
      duration_ms: 10_000,
      trim_start_ms: 1000,
      trim_end_ms: 1100,
      playback_rate: 1.5,
      muted: true,
    });
    expect(tooShort?.trim_start_ms).toBeUndefined();
    expect(tooShort?.trim_end_ms).toBeUndefined();
    expect(tooShort?.playback_rate).toBe(1.5);
    expect(tooShort?.muted).toBe(true);

    const base = createEmptyBoard({
      id: "wb_vid_schema",
      title: "Video Board",
      conversationId: "cnv1_vid",
      nowMs: BASE_TS,
    });
    const vid = makeVideoNode({
      video: {
        duration_ms: 12_400,
        trim_start_ms: 1500,
        trim_end_ms: 8200,
        poster_path: "/uploads/bbbbbbbbbbbbbbbbbbbbbb-IMG_4821-poster.png",
        muted: false,
        playback_rate: 1,
      },
    });
    base.nodes.push(vid);
    const validated = validateBoard(base);
    expect(validated.ok).toBe(true);
    if (!validated.ok) return;
    expect(validated.board.nodes[0]?.kind).toBe("video");
    expect(isVideoTrimmed(validated.board.nodes[0]?.video)).toBe(true);
    expect(effectiveVideoRange(validated.board.nodes[0]?.video)).toEqual({
      startMs: 1500,
      endMs: 8200,
      durationMs: 6700,
    });

    // 412 3-way merge preserves video kind & metadata
    const local = {
      ...base,
      nodes: [
        makeVideoNode({
          video: { ...vid.video!, playback_rate: 2, muted: true },
          updated_at_ms: BASE_TS + 500,
        }),
      ],
    };
    const remote = {
      ...base,
      nodes: [makeVideoNode({ updated_at_ms: BASE_TS + 100 })],
    };
    const merged = mergeBoards(base, local, remote);
    expect(merged.nodes[0]?.kind).toBe("video");
    expect(merged.nodes[0]?.video?.playback_rate).toBe(2);
    expect(merged.nodes[0]?.video?.muted).toBe(true);

    // Atomic Undo on trim + crop mode refused for video nodes
    const engine = new WhiteboardEngine(base);
    expect(engine.enterCropMode("n_vid_1")).toBe(false);
    engine.updateNode(
      "n_vid_1",
      (n) => ({
        ...n,
        video: { ...n.video!, trim_start_ms: 2000, trim_end_ms: 6000 },
      }),
      BASE_TS + 1000,
      true
    );
    expect(engine.getDocument().nodes[0]?.video?.trim_start_ms).toBe(2000);
    expect(engine.undo(BASE_TS + 1100)).toBe(true);
    expect(engine.getDocument().nodes[0]?.video?.trim_start_ms).toBe(1500);
  });

  it("classifies standard images, Apple HEIC/HEIF/TIFF, MP4/WebM/MOV/M4V, and unsupported files + serializes video selection context", () => {
    expect(classifyWhiteboardFile({ name: "photo.png", type: "image/png" })).toBe(
      "image"
    );
    expect(classifyWhiteboardFile({ name: "IMG_1001.HEIC", type: "" })).toBe(
      "transcode-image"
    );
    expect(classifyWhiteboardFile({ name: "scan.tiff", type: "image/tiff" })).toBe(
      "transcode-image"
    );
    expect(
      classifyWhiteboardFile({ name: "IMG_4821.MOV", type: "video/quicktime" })
    ).toBe("video");
    expect(classifyWhiteboardFile({ name: "clip.m4v", type: "video/x-m4v" })).toBe(
      "video"
    );
    expect(classifyWhiteboardFile({ name: "doc.pdf", type: "application/pdf" })).toBe(
      "unsupported"
    );

    const positions = placeDroppedBatch(
      { x: 200, y: 200 },
      [
        { w: 200, h: 200 },
        { w: 200, h: 200 },
      ],
      []
    );
    expect(positions[0]).toEqual({ x: 100, y: 100 });
    expect(positions[1]).toEqual({ x: 332, y: 100 });

    const sel = createChatDraftSelection({
      note: "IMG_4821",
      about: {
        kind: "whiteboard",
        boardId: "wb_vid",
        boardTitle: "Clips",
        nodeId: "n_vid_1",
        nodeKind: "video",
        title: "IMG_4821",
        filePath: "/uploads/aaaaaaaaaaaaaaaaaaaaaa-IMG_4821.mov",
        naturalWidth: 1920,
        naturalHeight: 1080,
        crop: { ...FULL_CROP },
        durationMs: 12_400,
        trim: { startMs: 1500, endMs: 8200 },
      },
    });
    const text = composeMessageWithSelections("Tighten this cut", [sel]);
    expect(text).toContain('kind="video"');
    expect(text).toContain('duration_ms="12400"');
    expect(text).toContain('trim="1500,8200"');
  });

  it.each([
    ["en", "zh-CN", ".mp4", "Video", "视频"],
    ["zh-CN", "en", ".mp4", "视频", "Video"],
    ["en", "zh-CN", ".png", "Image", "图片"],
    ["zh-CN", "en", ".png", "图片", "Image"],
    ["en", "zh-CN", "demo.mp4", "demo", "demo"],
    ["zh-CN", "en", "demo.mp4", "demo", "demo"],
    ["en", "zh-CN", "Video.mp4", "Video", "Video"],
    ["zh-CN", "en", "Video.mp4", "Video", "Video"],
  ] as const)(
    "switches %s to %s after dropping %s",
    async (from, to, fileName, before, after) => {
      const video = fileName.endsWith(".mp4");
      mockDesktopViewport();
      const texts: string[] = [];
      vi.spyOn(HTMLCanvasElement.prototype, "getContext").mockReturnValue(
        makeFakeContext(texts)
      );
      const clock = createVirtualUiClock({ start: BASE_TS, frameMs: 16 });
      const restore = installUiClock(clock);
      onTestFinished(restore);
      const board = createEmptyBoard({
        id: "wb_video_locale",
        title: "Clips",
        conversationId: "cnv1_vid",
        nowMs: BASE_TS,
      });
      const saved: WhiteboardDocument[] = [];
      const client: WhiteboardClient = {
        getWhiteboard: async () => ({ kind: "ok", board, revision: "rev_1" }),
        putWhiteboard: async (_group, doc) => {
          saved.push(doc);
          return { kind: "ok", board: doc, revision: "rev_2" };
        },
        pinMessageAttachment: async () => ({
          path: `/uploads/cccccccccccccccccccccc-${fileName}`,
          name: fileName,
          size: 512,
        }),
        uploadGroupFile: vi.fn(),
        fetchGroupFileBlob: async () => null,
        runImageOp: vi.fn(),
      };
      const panel = (
        <CommaAuthContext.Provider value={createFakeAuth()}>
          <DraftSelectionsProvider>
            <WhiteboardPanel
              workspaceId="ws_1"
              groupId="grp_1"
              conversationId="cnv1_vid"
              boardId={board.id}
              whiteboardClient={client}
            />
          </DraftSelectionsProvider>
        </CommaAuthContext.Provider>
      );
      const { switchLocale } = renderWithLocale(panel, from);
      const target = await screen.findByTestId("whiteboard-panel");
      await waitFor(() => expect(target).toHaveAttribute("data-board-ready", "true"));
      await act(async () => {
        fireEvent(
          target,
          Object.assign(
            new MouseEvent("drop", { bubbles: true, clientX: 300, clientY: 250 }),
            {
              dataTransfer: {
                types: [WHITEBOARD_MEDIA_DRAG_MIME],
                files: [],
                getData: (mime: string) =>
                  mime === WHITEBOARD_MEDIA_DRAG_MIME
                    ? JSON.stringify({
                        kind: video ? "video" : "image",
                        groupId: "grp_1",
                        conversationId: "cnv1_vid",
                        messageId: "m_1",
                        attachmentIndex: 0,
                        fileName,
                        mimeType: video ? "video/mp4" : "image/png",
                      })
                    : "",
              },
            }
          )
        );
      });
      await act(async () => clock.advanceFrames(90));
      fireEvent.click(
        screen.getByRole("button", { name: from === "en" ? "Next item" : "下一项" })
      );
      if (video) fireEvent.click(screen.getByTestId("whiteboard-video-editor-toggle"));
      await act(async () => clock.advanceFrames(90));
      const editorTitle = video
        ? screen.getByTestId("whiteboard-video-editor-title")
        : null;
      expect(texts).toContain(before);
      if (video) expect(editorTitle).toHaveTextContent(before);
      const doc = saved.at(-1);
      expect(doc?.nodes[0]?.title).toBe(fileName.startsWith(".") ? "" : before);
      expect(validateBoard(JSON.parse(JSON.stringify(doc))).ok).toBe(true);
      texts.length = 0;
      act(() => clock.advanceFrames(1));
      expect(texts).toHaveLength(0);
      switchLocale(to);
      act(() => clock.advanceFrames(1));
      expect(texts).toContain(after);
      if (video) expect(editorTitle).toHaveTextContent(after);
      expect(screen.getByTestId("whiteboard-panel")).toBe(target);
    }
  );

  it("renders paused video duration pill with 0 idle frames", () => {
    const clock = createVirtualUiClock({ start: BASE_TS, frameMs: 16 });
    const restore = installUiClock(clock);
    vi.stubGlobal("window", { devicePixelRatio: 1 });
    vi.stubGlobal("requestAnimationFrame", () => 0);
    try {
      const board = createEmptyBoard({
        id: "wb_render_vid",
        title: "Render Video",
        conversationId: "cnv1_vid",
        nowMs: BASE_TS,
      });
      board.nodes.push(makeVideoNode());
      const texts: string[] = [];
      const engine = new WhiteboardEngine(board);
      const renderer = new WhiteboardRenderer({
        engine,
        lodCache: new LodImageCache(),
        isVideoPlaying: () => false,
      });
      renderer.attach({
        getContext: () => makeFakeContext(texts),
        width: 0,
        height: 0,
      } as unknown as HTMLCanvasElement);
      clock.advanceFrames(1);
      expect(texts).toContain("00:12");

      // The card's hover player shows its own time: no second timestamp
      const hiddenTexts: string[] = [];
      const covered = new WhiteboardRenderer({
        engine,
        lodCache: new LodImageCache(),
        isVideoPlaying: () => false,
        hidesDurationPill: (id) => id === "n_vid_1",
      });
      covered.attach({
        getContext: () => makeFakeContext(hiddenTexts),
        width: 0,
        height: 0,
      } as unknown as HTMLCanvasElement);
      clock.advanceFrames(1);
      expect(hiddenTexts).not.toContain("00:12");

      const framesAfterFirst = renderer.frameCount;
      clock.advanceFrames(15);
      expect(renderer.frameCount).toBe(framesAfterFirst);
    } finally {
      vi.unstubAllGlobals();
      restore();
    }
  });

  const editorProps = {
    title: "Clip",
    barWidth: 760,
    durationMs: 20_000,
    startMs: 0,
    endMs: 20_000,
    isPlaying: false,
    muted: false,
    loop: true,
    playbackRate: 1 as const,
    canUndo: false,
    canRedo: false,
    canSplit: true,
    isTrimmed: false,
    filmstripFrames: [],
    onTogglePlay: () => {},
    onSeek: () => {},
    onSeekEnd: () => {},
    onTrimDragStart: () => {},
    onCommitTrim: () => {},
    onSplit: () => {},
    onResetTrim: () => {},
    onUndo: () => {},
    onRedo: () => {},
    onSetSpeed: () => {},
    onToggleLoop: () => {},
    onToggleMute: () => {},
    onClose: () => {},
  };

  it.each(["en", "zh-CN"] as const)(
    "names only untitled whiteboard media in %s",
    (locale) => {
      onTestFinished(() => {
        initializeCommaI18n(["en"]);
      });
      initializeCommaI18n([locale]);
      const zh = locale === "zh-CN";
      expect(whiteboardMediaFileStem(".mp4")).toBe("");
      expect(whiteboardMediaFileStem("   .png")).toBe("");
      expect(whiteboardMediaFileStem("demo.mp4")).toBe("demo");
      expect(whiteboardMediaFileStem("封面.v2.jpg")).toBe("封面.v2");
      expect(whiteboardMediaTitle("demo.mp4", "video")).toBe("demo.mp4");
      expect(whiteboardMediaTitle(undefined, "image")).toBe(zh ? "图片" : "Image");
      const { rerender } = render(
        <VideoEditorBar {...editorProps} currentTimeMs={0} title=" " />
      );
      expect(screen.getByTestId("whiteboard-video-editor-title")).toHaveTextContent(
        zh ? "视频" : "Video"
      );
      rerender(<VideoEditorBar {...editorProps} currentTimeMs={0} title="demo.mp4" />);
      expect(screen.getByTestId("whiteboard-video-editor-title")).toHaveTextContent(
        "demo.mp4"
      );
    }
  );

  it("handles OS drop (PNG + Apple HEIC transcode + MOV streaming upload + unsupported) and in-app chat drag", async () => {
    const board = createEmptyBoard({
      id: "wb_drop",
      title: "Drop Test",
      conversationId: "cnv1_drop",
      nowMs: BASE_TS,
    });
    const saved: { doc: WhiteboardDocument | null } = { doc: null };
    const uploadGroupFile = vi.fn(async (_g: string, _b: Blob, name: string) => ({
      path: `/uploads/aaaaaaaaaaaaaaaaaaaaaa-${name.replace(/[^a-zA-Z0-9._-]/g, "_")}`,
      name,
      size: 1024,
    }));
    const uploadGroupFileStream = vi.fn(async (_g: string, _b: Blob, name: string) => ({
      path: `/uploads/bbbbbbbbbbbbbbbbbbbbbb-${name.replace(/[^a-zA-Z0-9._-]/g, "_")}`,
      name,
      size: 4096,
    }));
    const pinMessageAttachment = vi.fn(async () => ({
      path: "/uploads/cccccccccccccccccccccc-chat.png",
      name: "chat.png",
      size: 512,
    }));
    const transcodeImage = vi.fn(async (input: { name: string }) => ({
      bytes: new Uint8Array([255, 216, 255]),
      name: input.name.replace(/\.heic$/i, ".jpg"),
      mediaType: "image/jpeg",
    }));

    const wbClient: WhiteboardClient = {
      getWhiteboard: vi.fn(async () => ({
        kind: "ok" as const,
        board,
        revision: "rev_1",
      })),
      putWhiteboard: vi.fn(async (_g, b) => {
        saved.doc = b;
        return { kind: "ok" as const, board: b, revision: "rev_2" };
      }),
      pinMessageAttachment,
      uploadGroupFile,
      uploadGroupFileStream,
      fetchGroupFileBlob: vi.fn(async () => null),
      runImageOp: vi.fn(),
    };

    const origCreateImageBitmap = globalThis.createImageBitmap;
    vi.stubGlobal("createImageBitmap", async () => ({
      width: 640,
      height: 640,
      close: () => {},
    }));
    try {
      render(
        <CommaI18nProvider locale="zh-CN">
          <CommaAuthContext.Provider value={createFakeAuth()}>
            <DraftSelectionsProvider>
              <WhiteboardPanel
                workspaceId="ws_1"
                groupId="grp_1"
                conversationId="cnv1_drop"
                boardId="wb_drop"
                whiteboardClient={wbClient}
                transcodeImageOverride={transcodeImage}
              />
            </DraftSelectionsProvider>
          </CommaAuthContext.Provider>
        </CommaI18nProvider>
      );

      const panel = await screen.findByTestId("whiteboard-panel");
      await waitFor(() => expect(panel).toHaveAttribute("data-board-ready", "true"));
      expect(screen.queryByTestId("whiteboard-empty-state")).toBeNull();

      // Drag overlay shows on dragenter & clears on drop
      fireEvent.dragEnter(panel, { dataTransfer: { types: ["Files"] } });
      expect(screen.getByTestId("whiteboard-drop-overlay")).toBeTruthy();

      const png = new File([new Uint8Array([137, 80, 78, 71])], ".png", {
        type: "image/png",
      });
      const heic = new File([new Uint8Array([0, 0, 0, 24])], "IMG_0001.heic", {
        type: "image/heic",
      });
      const mov = new File([new Uint8Array([0, 0, 0, 20])], "IMG_4821.mov", {
        type: "video/quicktime",
      });
      const bad = new File([new Uint8Array([1, 2])], "notes.txt", {
        type: "text/plain",
      });

      fireEvent.drop(panel, {
        clientX: 300,
        clientY: 250,
        dataTransfer: {
          types: ["Files"],
          files: [png, heic, mov, bad],
          getData: () => "",
        },
      });
      expect(screen.queryByTestId("whiteboard-drop-overlay")).toBeNull();

      await waitFor(() => {
        expect(transcodeImage).toHaveBeenCalledTimes(1);
        expect(uploadGroupFileStream).toHaveBeenCalledTimes(2);
        expect(saved.doc?.nodes).toHaveLength(3);
      });
      expect(saved.doc?.nodes.map((n) => n.kind)).toEqual(["image", "image", "video"]);

      expect(saved.doc?.nodes.map((n) => n.title)).toEqual([
        "",
        "IMG_0001",
        "IMG_4821",
      ]);

      // In-app chat media drag pins existing attachment without re-uploading bytes
      fireEvent.drop(panel, {
        clientX: 400,
        clientY: 300,
        dataTransfer: {
          types: [WHITEBOARD_MEDIA_DRAG_MIME],
          files: [],
          getData: (mime: string) =>
            mime === WHITEBOARD_MEDIA_DRAG_MIME
              ? JSON.stringify({
                  kind: "image",
                  groupId: "grp_1",
                  conversationId: "cnv1_drop",
                  messageId: "m_1",
                  attachmentIndex: 0,
                  mimeType: "image/png",
                })
              : "",
        },
      });
      await waitFor(() => {
        expect(pinMessageAttachment).toHaveBeenCalledWith(
          "grp_1",
          "cnv1_drop",
          "m_1",
          0
        );
        expect(saved.doc?.nodes).toHaveLength(4);
        expect(saved.doc?.nodes.at(-1)?.title).toBe("");
      });
    } finally {
      if (origCreateImageBitmap) {
        vi.stubGlobal("createImageBitmap", origCreateImageBitmap);
      } else {
        vi.unstubAllGlobals();
      }
    }
  });

  it("shows dedicated VideoToolbar for selected video: mute, speed, trim/reset, extract frame to image node, and quick edit", async () => {
    mockDesktopViewport();
    const board = createEmptyBoard({
      id: "wb_vid_ui",
      title: "Video Edit",
      conversationId: "cnv1_vid",
      nowMs: BASE_TS,
    });
    board.nodes.push(makeVideoNode());

    const saved: { doc: WhiteboardDocument | null } = { doc: null };
    const posterBlob = new Blob([new Uint8Array([137, 80, 78, 71])], {
      type: "image/png",
    });
    const videoBlob = new Blob([new Uint8Array([0, 0, 0, 20])], {
      type: "video/quicktime",
    });
    const uploadGroupFile = vi.fn(async (_g: string, _b: Blob, name: string) => ({
      path: `/uploads/dddddddddddddddddddddd-${name.replace(/[^a-zA-Z0-9._-]/g, "_")}`,
      name,
      size: 512,
    }));
    const exportVideo = vi.fn(async () => ({
      file_path: "/uploads/exported-clip.mp4",
      mime_type: "video/mp4",
      name: "exported-clip.mp4",
      size: 4096,
      duration_ms: 4650,
    }));

    const runImageOp = vi.fn(async () => ({
      file_path: "/uploads/eeeeeeeeeeeeeeeeeeeeee-quick-edit.png",
      mime_type: "image/png",
      name: "quick-edit.png",
    }));

    const wbClient: WhiteboardClient = {
      getWhiteboard: vi.fn(async () => ({
        kind: "ok" as const,
        board,
        revision: "rev_1",
      })),
      putWhiteboard: vi.fn(async (_g, b) => {
        saved.doc = b;
        return { kind: "ok" as const, board: b, revision: "rev_2" };
      }),
      pinMessageAttachment: vi.fn(),
      uploadGroupFile,
      fetchGroupFileBlob: vi.fn(async (_g, path) =>
        path.endsWith(".png") ? posterBlob : videoBlob
      ),
      exportVideo,
      runImageOp,
    };

    render(
      <CommaI18nProvider locale="zh-CN">
        <CommaAuthContext.Provider value={createFakeAuth()}>
          <DraftSelectionsProvider>
            <WhiteboardPanel
              workspaceId="ws_1"
              groupId="grp_1"
              conversationId="cnv1_vid"
              boardId="wb_vid_ui"
              whiteboardClient={wbClient}
            />
          </DraftSelectionsProvider>
        </CommaAuthContext.Provider>
      </CommaI18nProvider>
    );

    const user = userEvent.setup();
    const count = await screen.findByTestId("whiteboard-item-count");
    await waitFor(() => expect(count).toHaveTextContent("1"));

    // Select the video node via dock next
    await user.click(screen.getByRole("button", { name: "下一项" }));
    await screen.findByTestId("whiteboard-video-toolbar");
    expect(screen.queryByTestId("whiteboard-floating-toolbar")).toBeNull();

    // "Video editor" opens the bottom editor bar in place of the Canvas Dock
    await user.click(screen.getByTestId("whiteboard-video-editor-toggle"));
    await screen.findByTestId("whiteboard-video-editor");
    expect(screen.queryByTestId("whiteboard-dock")).toBeNull();
    expect(screen.getByTestId("whiteboard-video-editor-toggle")).toHaveAttribute(
      "aria-pressed",
      "true"
    );
    expect(screen.getByTestId("whiteboard-video-time-current")).toHaveTextContent(
      "00:00.0"
    );
    expect(screen.getByTestId("whiteboard-video-time-total")).toHaveTextContent(
      "00:12.4"
    );
    expect(screen.getByTestId("whiteboard-video-playhead-time")).toHaveTextContent(
      "00:00.0"
    );

    // Toggle Mute -> persists muted: true
    await user.click(screen.getByTestId("whiteboard-video-mute-toggle"));
    await waitFor(() => expect(saved.doc?.nodes[0]?.video?.muted).toBe(true));

    // Set Speed to 2x from the editor's speed menu
    await user.click(screen.getByTestId("whiteboard-video-speed"));
    // A single-choice menu: the current rate is the checked row and shows the check mark
    const oneX = await screen.findByRole("menuitemradio", { name: /^1×$/ });
    expect(oneX).toHaveAttribute("aria-checked", "true");
    expect(
      oneX.querySelector('[data-slot="menu-item-selection-indicator"] svg')
    ).not.toBeNull();
    expect(screen.getByRole("menuitemradio", { name: /^2×$/ })).toHaveAttribute(
      "aria-checked",
      "false"
    );
    await user.click(screen.getByRole("menuitemradio", { name: /^2×$/ }));
    await waitFor(() => expect(saved.doc?.nodes[0]?.video?.playback_rate).toBe(2));
    await user.click(screen.getByTestId("whiteboard-video-speed"));
    expect(await screen.findByRole("menuitemradio", { name: /^2×$/ })).toHaveAttribute(
      "aria-checked",
      "true"
    );
    await user.keyboard("{Escape}");

    // Drag the Start handle: committed on pointer-up with no Apply step, one Undo reverts it
    const track = screen.getByTestId("whiteboard-trim-track");
    vi.spyOn(track, "getBoundingClientRect").mockReturnValue({
      x: 0,
      y: 0,
      left: 0,
      top: 0,
      right: 400,
      bottom: 44,
      width: 400,
      height: 44,
      toJSON: () => ({}),
    });
    const startHandle = screen.getByTestId("whiteboard-trim-handle-start");
    fireEvent.pointerDown(startHandle, { pointerId: 1, button: 0, clientX: 60 });
    fireEvent.pointerMove(startHandle, { pointerId: 1, clientX: 100 });
    // Live total updates during drag before pointer-up
    expect(screen.getByTestId("whiteboard-video-time-total")).toHaveTextContent(
      "00:09.3"
    );
    fireEvent.pointerUp(startHandle, { pointerId: 1, clientX: 100 });
    await waitFor(() => {
      expect(saved.doc?.nodes[0]?.video?.trim_start_ms).toBe(3100);
      expect(saved.doc?.nodes[0]?.video?.trim_end_ms).toBe(12_400);
    });
    expect(screen.getByTestId("whiteboard-video-time-total")).toHaveTextContent(
      "00:09.3"
    );
    await user.click(screen.getByTestId("whiteboard-video-editor-undo"));
    await waitFor(() =>
      expect(saved.doc?.nodes[0]?.video?.trim_start_ms).toBeUndefined()
    );
    await user.click(screen.getByTestId("whiteboard-video-editor-redo"));
    await waitFor(() => expect(saved.doc?.nodes[0]?.video?.trim_start_ms).toBe(3100));

    // Esc closes the editor and restores the Canvas Dock
    fireEvent.keyDown(window, { key: "Escape" });
    await waitFor(() =>
      expect(screen.queryByTestId("whiteboard-video-editor")).toBeNull()
    );
    expect(screen.getByTestId("whiteboard-dock")).toBeTruthy();
    expect(screen.getByTestId("whiteboard-video-toolbar")).toBeTruthy();

    // P1-6: Quick edit on a video runs silently on the current frame / poster via image-ops (zero Chat message)
    await user.click(screen.getByTestId("whiteboard-action-quick-edit"));
    const form = await screen.findByTestId("whiteboard-quick-edit-form");
    fireEvent.change(form.querySelector("input")!, { target: { value: "加胶片颗粒" } });
    fireEvent.submit(form);
    await waitFor(() =>
      expect(runImageOp).toHaveBeenCalledWith(
        "ws_1",
        "wb_vid_ui",
        expect.objectContaining({
          action: "quick_edit",
          source_node_id: "n_vid_1",
          prompt: "加胶片颗粒",
        }),
        expect.any(AbortSignal)
      )
    );
    expect(sends).toHaveLength(0);

    // Re-select video node & Extract frame -> adds real kind="image" node beside video
    await user.click(screen.getByRole("button", { name: "上一项" }));
    await screen.findByTestId("whiteboard-video-toolbar");
    await user.click(screen.getByTestId("whiteboard-video-extract-frame"));
    await waitFor(() => {
      expect(uploadGroupFile).toHaveBeenCalled();
      const extracted = saved.doc?.nodes.find(
        (n) =>
          n.kind === "image" &&
          n.lineage.parent_node_id === "n_vid_1" &&
          !n.pending_task
      );
      expect(extracted).toBeDefined();
    });

    // Re-select video node & Reset trim via overflow menu
    await user.click(screen.getByRole("button", { name: "上一项" }));
    await user.click(screen.getByRole("button", { name: "上一项" }));
    await screen.findByTestId("whiteboard-video-toolbar");
    await user.click(screen.getByTestId("whiteboard-action-more"));
    await user.click(await screen.findByRole("menuitem", { name: "重置剪辑" }));
    await waitFor(() => {
      expect(saved.doc?.nodes[0]?.video?.trim_start_ms).toBeUndefined();
      expect(saved.doc?.nodes[0]?.video?.trim_end_ms).toBeUndefined();
    });
  });

  it("keeps the Video Editor Bar in step with the board through cancel, split, undo, reselection and delete", async () => {
    mockDesktopViewport();
    const board = createEmptyBoard({
      id: "wb_vid_edges",
      title: "Video Edges",
      conversationId: "cnv1_vid",
      nowMs: BASE_TS,
    });
    board.nodes.push(makeVideoNode());
    const saved: { doc: WhiteboardDocument | null } = { doc: null };
    const wbClient: WhiteboardClient = {
      getWhiteboard: vi.fn(async () => ({
        kind: "ok" as const,
        board,
        revision: "rev_1",
      })),
      putWhiteboard: vi.fn(async (_g, b) => {
        saved.doc = b;
        return { kind: "ok" as const, board: b, revision: "rev_2" };
      }),
      pinMessageAttachment: vi.fn(),
      uploadGroupFile: vi.fn(async (_g: string, _b: Blob, name: string) => ({
        path: `/uploads/ffffffffffffffffffffff-${name}`,
        name,
        size: 512,
      })),
      fetchGroupFileBlob: vi.fn(
        async (_g, path) =>
          new Blob([new Uint8Array([0, 0, 0, 20])], {
            type: path.endsWith(".png") ? "image/png" : "video/mp4",
          })
      ),
      runImageOp: vi.fn(),
    };
    vi.spyOn(HTMLMediaElement.prototype, "play").mockResolvedValue(undefined);
    const pause = vi
      .spyOn(HTMLMediaElement.prototype, "pause")
      .mockImplementation(() => {});
    vi.spyOn(HTMLMediaElement.prototype, "load").mockImplementation(() => {});
    const origCreateObjectURL = URL.createObjectURL;
    const origRevokeObjectURL = URL.revokeObjectURL;
    let urlSeq = 0;
    URL.createObjectURL = vi.fn((b: Blob | MediaSource) => {
      urlSeq += 1;
      return `blob:${b instanceof Blob ? b.type : "media"}-${urlSeq}`;
    });
    const revoke = vi.fn();
    URL.revokeObjectURL = revoke;

    try {
      render(
        <CommaI18nProvider locale="zh-CN">
          <CommaAuthContext.Provider value={createFakeAuth()}>
            <DraftSelectionsProvider>
              <WhiteboardPanel
                workspaceId="ws_1"
                groupId="grp_1"
                conversationId="cnv1_vid"
                boardId="wb_vid_edges"
                whiteboardClient={wbClient}
              />
            </DraftSelectionsProvider>
          </CommaAuthContext.Provider>
        </CommaI18nProvider>
      );
      const user = userEvent.setup();
      await screen.findByTestId("whiteboard-item-count");
      await user.click(screen.getByRole("button", { name: "下一项" }));
      await screen.findByTestId("whiteboard-video-toolbar");
      fireEvent.doubleClick(screen.getByTestId("whiteboard-canvas"));
      await screen.findByTestId("whiteboard-video-editor");

      const track = screen.getByTestId("whiteboard-trim-track");
      vi.spyOn(track, "getBoundingClientRect").mockReturnValue({
        x: 0,
        y: 0,
        left: 0,
        top: 0,
        right: 400,
        bottom: 44,
        width: 400,
        height: 44,
        toJSON: () => ({}),
      });
      const timeline = screen.getByTestId("whiteboard-video-timeline");

      // A cancelled trim drag commits nothing and leaves no drag behind
      const startHandle = screen.getByTestId("whiteboard-trim-handle-start");
      fireEvent.pointerDown(startHandle, { pointerId: 1, button: 0, clientX: 0 });
      fireEvent.pointerMove(startHandle, { pointerId: 1, clientX: 120 });
      expect(timeline).toHaveAttribute("data-dragging", "true");
      fireEvent.pointerCancel(startHandle, { pointerId: 1, clientX: 120 });
      expect(timeline).not.toHaveAttribute("data-dragging");
      fireEvent.pointerMove(startHandle, { pointerId: 1, clientX: 300 });
      fireEvent.pointerUp(startHandle, { pointerId: 1, clientX: 300 });
      expect(screen.queryByTestId("whiteboard-video-reset-trim")).toBeNull();
      expect(screen.getByTestId("whiteboard-video-time-total")).toHaveTextContent(
        "00:12.4"
      );

      // Scrub to the middle, then split: the editor follows the new right clip,
      // its playhead kept at the start of that clip's range
      fireEvent.pointerDown(track, { pointerId: 2, button: 0, clientX: 200 });
      fireEvent.pointerUp(track, { pointerId: 2, clientX: 200 });
      await waitFor(() =>
        expect(screen.getByTestId("whiteboard-video-time-current")).toHaveTextContent(
          "00:06.2"
        )
      );
      fireEvent.keyDown(window, { key: "s" });
      await waitFor(() => expect(saved.doc?.nodes).toHaveLength(2));
      expect(saved.doc?.nodes[0]?.video?.trim_end_ms).toBe(6200);
      expect(saved.doc?.nodes[1]?.video?.trim_start_ms).toBe(6200);
      await waitFor(() =>
        expect(screen.getByTestId("whiteboard-video-time-total")).toHaveTextContent(
          "00:06.2"
        )
      );
      expect(screen.getByTestId("whiteboard-video-time-current")).toHaveTextContent(
        "00:00.0"
      );
      expect(screen.getByTestId("whiteboard-video-playhead-time")).toHaveTextContent(
        "00:06.2"
      );
      expect(screen.queryByTestId("whiteboard-dock")).toBeNull();

      // Any selection but one video closes the editor and brings the dock back
      fireEvent.keyDown(window, { key: "a", metaKey: true });
      await waitFor(() =>
        expect(screen.queryByTestId("whiteboard-video-editor")).toBeNull()
      );
      expect(screen.getByTestId("whiteboard-dock")).toBeTruthy();

      // One Undo restores the original clip and its selection; reopened, the editor shows it whole
      fireEvent.keyDown(window, { key: "z", metaKey: true });
      await waitFor(() => expect(saved.doc?.nodes).toHaveLength(1));
      expect(saved.doc?.nodes[0]?.video?.trim_end_ms).toBeUndefined();
      await screen.findByTestId("whiteboard-video-toolbar");
      fireEvent.doubleClick(screen.getByTestId("whiteboard-canvas"));
      await screen.findByTestId("whiteboard-video-editor");
      expect(screen.getByTestId("whiteboard-video-time-total")).toHaveTextContent(
        "00:12.4"
      );

      // Redo of a trim brings the playhead back inside the restored range
      const reopenedTrack = screen.getByTestId("whiteboard-trim-track");
      vi.spyOn(reopenedTrack, "getBoundingClientRect").mockReturnValue(
        track.getBoundingClientRect()
      );
      const endHandle = screen.getByTestId("whiteboard-trim-handle-end");
      fireEvent.pointerDown(endHandle, { pointerId: 3, button: 0, clientX: 400 });
      fireEvent.pointerMove(endHandle, { pointerId: 3, clientX: 100 });
      fireEvent.pointerUp(endHandle, { pointerId: 3, clientX: 100 });
      await waitFor(() => expect(saved.doc?.nodes[0]?.video?.trim_end_ms).toBe(3100));
      fireEvent.keyDown(window, { key: "z", metaKey: true });
      await waitFor(() =>
        expect(saved.doc?.nodes[0]?.video?.trim_end_ms).toBeUndefined()
      );
      fireEvent.pointerDown(reopenedTrack, { pointerId: 4, button: 0, clientX: 320 });
      fireEvent.pointerUp(reopenedTrack, { pointerId: 4, clientX: 320 });
      await waitFor(() =>
        expect(screen.getByTestId("whiteboard-video-time-current")).toHaveTextContent(
          "00:09.9"
        )
      );
      fireEvent.keyDown(window, { key: "z", metaKey: true, shiftKey: true });
      await waitFor(() => expect(saved.doc?.nodes[0]?.video?.trim_end_ms).toBe(3100));
      await waitFor(() =>
        expect(screen.getByTestId("whiteboard-video-time-current")).toHaveTextContent(
          "00:03.1"
        )
      );
      expect(screen.getByTestId("whiteboard-video-time-total")).toHaveTextContent(
        "00:03.1"
      );

      // Deleting the playing video stops it, frees its player and restores the dock
      // Space plays even with a bar button focused, and never presses that button
      screen.getByTestId("whiteboard-video-editor-close").focus();
      await user.keyboard(" ");
      await waitFor(() =>
        expect(screen.getByTestId("whiteboard-video-play-toggle")).toHaveAttribute(
          "aria-label",
          "暂停"
        )
      );
      expect(screen.getByTestId("whiteboard-video-editor")).toBeTruthy();
      pause.mockClear();
      fireEvent.keyDown(window, { key: "Backspace" });
      await waitFor(() => expect(saved.doc?.nodes).toHaveLength(0));
      expect(pause).toHaveBeenCalled();
      const videoUrls = vi
        .mocked(URL.createObjectURL)
        .mock.results.map((r) => String(r.value))
        .filter((u) => u.startsWith("blob:video/mp4"));
      expect(videoUrls.length).toBeGreaterThan(0);
      for (const url of videoUrls) expect(revoke).toHaveBeenCalledWith(url);
      expect(screen.queryByTestId("whiteboard-video-editor")).toBeNull();
      expect(screen.getByTestId("whiteboard-dock")).toBeTruthy();
    } finally {
      URL.createObjectURL = origCreateObjectURL;
      URL.revokeObjectURL = origRevokeObjectURL;
    }
  });

  it("frames the edited video above the editor bar and restores the view on close unless the user moved it", async () => {
    mockDesktopLayout();
    document.documentElement.setAttribute(commaReducedMotionAttribute, "true");
    const board = createEmptyBoard({
      id: "wb_vid_focus",
      title: "Video Focus",
      conversationId: "cnv1_vid",
      nowMs: BASE_TS,
    });
    board.nodes.push(makeVideoNode());
    const wbClient: WhiteboardClient = {
      getWhiteboard: vi.fn(async () => ({
        kind: "ok" as const,
        board,
        revision: "rev_1",
      })),
      putWhiteboard: vi.fn(async (_g, b) => ({
        kind: "ok" as const,
        board: b,
        revision: "rev_2",
      })),
      pinMessageAttachment: vi.fn(),
      uploadGroupFile: vi.fn(),
      fetchGroupFileBlob: vi.fn(
        async () => new Blob([new Uint8Array([0])], { type: "video/mp4" })
      ),
      runImageOp: vi.fn(),
    };
    try {
      render(
        <CommaI18nProvider locale="zh-CN">
          <CommaAuthContext.Provider value={createFakeAuth()}>
            <DraftSelectionsProvider>
              <WhiteboardPanel
                workspaceId="ws_1"
                groupId="grp_1"
                conversationId="cnv1_vid"
                boardId="wb_vid_focus"
                whiteboardClient={wbClient}
              />
            </DraftSelectionsProvider>
          </CommaAuthContext.Provider>
        </CommaI18nProvider>
      );
      const user = userEvent.setup();
      await screen.findByTestId("whiteboard-item-count");
      screen.getByTestId("whiteboard-panel").focus();
      fireEvent.keyDown(window, { key: "a", metaKey: true });
      const toolbar = await screen.findByTestId("whiteboard-video-toolbar");
      const zoomBefore = zoomLabel();
      const topBefore = toolbar.style.top;
      expect(zoomBefore).toBe("100%");

      // Entering frames the 320x180 clip on the stage above the 138px bar
      await user.click(screen.getByTestId("whiteboard-video-editor-toggle"));
      await screen.findByTestId("whiteboard-video-editor");
      expect(screen.getByTestId("whiteboard-video-toolbar").style.top).not.toBe(
        topBefore
      );

      // Closing without touching the canvas glides back to the earlier view
      fireEvent.keyDown(window, { key: "Escape" });
      await waitFor(() =>
        expect(screen.queryByTestId("whiteboard-video-editor")).toBeNull()
      );
      expect(zoomLabel()).toBe(zoomBefore);
      expect(screen.getByTestId("whiteboard-video-toolbar").style.top).toBe(topBefore);

      // A wheel pan while editing keeps the user's view on close
      await user.click(screen.getByTestId("whiteboard-video-editor-toggle"));
      await screen.findByTestId("whiteboard-video-editor");
      fireEvent.wheel(screen.getByTestId("whiteboard-canvas"), {
        deltaX: 0,
        deltaY: 40,
      });
      const topMoved = screen.getByTestId("whiteboard-video-toolbar").style.top;
      await user.click(screen.getByRole("button", { name: "完成" }));
      await waitFor(() =>
        expect(screen.queryByTestId("whiteboard-video-editor")).toBeNull()
      );
      expect(zoomLabel()).toBe("150%");
      expect(screen.getByTestId("whiteboard-video-toolbar").style.top).toBe(topMoved);

      // A split keeps the pair framed: the editor moves on to the right clip
      // without refocusing, and closing leaves the view where the split put it
      await user.click(screen.getByTestId("whiteboard-video-editor-toggle"));
      await screen.findByTestId("whiteboard-video-editor");
      const track = screen.getByTestId("whiteboard-trim-track");
      fireEvent.pointerDown(track, { pointerId: 3, button: 0, clientX: 400 });
      fireEvent.pointerUp(track, { pointerId: 3, clientX: 400 });
      fireEvent.keyDown(window, { key: "s" });
      await waitFor(() =>
        expect(screen.getByTestId("whiteboard-video-editor")).toHaveTextContent("(2)")
      );
      const afterSplit = screen.getByTestId("whiteboard-video-toolbar").style;
      const splitPlace = { left: afterSplit.left, top: afterSplit.top };
      fireEvent.keyDown(window, { key: "Escape" });
      await waitFor(() =>
        expect(screen.queryByTestId("whiteboard-video-editor")).toBeNull()
      );
      const closed = screen.getByTestId("whiteboard-video-toolbar").style;
      expect({ left: closed.left, top: closed.top }).toEqual(splitPlace);
    } finally {
      document.documentElement.removeAttribute(commaReducedMotionAttribute);
    }
  });

  it("shows the card's hover player, plays, mutes and scrubs without moving the card, and gives way to the editor and small cards", async () => {
    mockDesktopLayout();
    const board = createEmptyBoard({
      id: "wb_vid_card",
      title: "Video Card",
      conversationId: "cnv1_vid",
      nowMs: BASE_TS,
    });
    board.nodes.push(makeVideoNode());
    const saved: { doc: WhiteboardDocument | null } = { doc: null };
    const wbClient: WhiteboardClient = {
      getWhiteboard: vi.fn(async () => ({
        kind: "ok" as const,
        board,
        revision: "rev_1",
      })),
      putWhiteboard: vi.fn(async (_g, b) => {
        saved.doc = b;
        return { kind: "ok" as const, board: b, revision: "rev_2" };
      }),
      pinMessageAttachment: vi.fn(),
      uploadGroupFile: vi.fn(),
      fetchGroupFileBlob: vi.fn(
        async () => new Blob([new Uint8Array([0, 0, 0, 20])], { type: "video/mp4" })
      ),
      runImageOp: vi.fn(),
    };
    const play = vi
      .spyOn(HTMLMediaElement.prototype, "play")
      .mockResolvedValue(undefined);
    vi.spyOn(HTMLMediaElement.prototype, "pause").mockImplementation(() => {});
    vi.spyOn(HTMLMediaElement.prototype, "load").mockImplementation(() => {});
    render(
      <CommaI18nProvider locale="zh-CN">
        <CommaAuthContext.Provider value={createFakeAuth()}>
          <DraftSelectionsProvider>
            <WhiteboardPanel
              workspaceId="ws_1"
              groupId="grp_1"
              conversationId="cnv1_vid"
              boardId="wb_vid_card"
              whiteboardClient={wbClient}
            />
          </DraftSelectionsProvider>
        </CommaAuthContext.Provider>
      </CommaI18nProvider>
    );
    await screen.findByTestId("whiteboard-item-count");
    const canvas = screen.getByTestId("whiteboard-canvas");
    expect(screen.queryByTestId("whiteboard-video-card-player")).toBeNull();

    // Hovering the 320x180 card brings its player up
    fireEvent.pointerMove(canvas, { clientX: 200, clientY: 130 });
    const player = await screen.findByTestId("whiteboard-video-card-player");
    expect(screen.getByTestId("whiteboard-video-card-time")).toHaveTextContent(
      "00:00 / 00:12"
    );

    // Play selects the card and plays it; the card did not move
    fireEvent.click(screen.getByTestId("whiteboard-video-card-play"));
    await waitFor(() => expect(play).toHaveBeenCalled());
    await screen.findByTestId("whiteboard-video-toolbar");
    expect(screen.getByTestId("whiteboard-video-card-play")).toHaveAccessibleName(
      "暂停"
    );
    fireEvent.click(screen.getByTestId("whiteboard-video-card-play"));
    await waitFor(() =>
      expect(screen.getByTestId("whiteboard-video-card-play")).toHaveAccessibleName(
        "播放"
      )
    );

    // Mute writes the node
    fireEvent.click(screen.getByTestId("whiteboard-video-card-mute"));
    await waitFor(() => expect(saved.doc?.nodes[0]?.video?.muted).toBe(true));
    expect(screen.getByTestId("whiteboard-video-card-mute")).toHaveAttribute(
      "aria-pressed",
      "true"
    );

    // Scrub: the player stays while the pointer drifts off the card, and the
    // card keeps its place
    const track = screen.getByTestId("whiteboard-video-card-track");
    fireEvent.pointerDown(track, { pointerId: 7, button: 0, clientX: 400 });
    fireEvent.pointerLeave(player, { relatedTarget: document.body });
    fireEvent.pointerMove(track, { pointerId: 7, clientX: 600 });
    expect(screen.getByTestId("whiteboard-video-card-time")).toHaveTextContent(
      "00:09 / 00:12"
    );
    expect(screen.getByTestId("whiteboard-video-card-player")).toBeTruthy();
    fireEvent.pointerUp(track, { pointerId: 7, clientX: 600 });
    await waitFor(() =>
      expect(screen.getByTestId("whiteboard-video-card-time")).toHaveTextContent(
        "00:09 / 00:12"
      )
    );
    expect(saved.doc?.nodes[0]).toMatchObject({ x: 40, y: 40 });

    // A cancelled scrub ends cleanly at its last position
    fireEvent.pointerMove(canvas, { clientX: 200, clientY: 130 });
    const track2 = await screen.findByTestId("whiteboard-video-card-track");
    fireEvent.pointerDown(track2, { pointerId: 8, button: 0, clientX: 200 });
    fireEvent.pointerCancel(track2, { pointerId: 8, clientX: 200 });
    expect(screen.getByTestId("whiteboard-video-card-player")).not.toHaveAttribute(
      "data-scrubbing"
    );
    await waitFor(() =>
      expect(screen.getByTestId("whiteboard-video-card-time")).toHaveTextContent(
        "00:03 / 00:12"
      )
    );

    // The open Video Editor Bar owns the transport: no second player
    fireEvent.click(screen.getByTestId("whiteboard-video-editor-toggle"));
    await screen.findByTestId("whiteboard-video-editor");
    await waitFor(() =>
      expect(screen.queryByTestId("whiteboard-video-card-player")).toBeNull()
    );
    fireEvent.keyDown(window, { key: "Escape" });
    await waitFor(() =>
      expect(screen.queryByTestId("whiteboard-video-editor")).toBeNull()
    );
    fireEvent.pointerMove(canvas, { clientX: 200, clientY: 130 });
    await screen.findByTestId("whiteboard-video-card-player");

    // Zoomed out below 180x100 on screen the player steps aside
    for (let i = 0; i < 6; i += 1) {
      fireEvent.wheel(canvas, {
        clientX: 200,
        clientY: 130,
        deltaY: 120,
        ctrlKey: true,
      });
    }
    await waitFor(() =>
      expect(screen.queryByTestId("whiteboard-video-card-player")).toBeNull()
    );

    // Leaving the canvas clears the hover
    fireEvent.pointerLeave(canvas, { relatedTarget: document.body });
    expect(screen.queryByTestId("whiteboard-video-card-player")).toBeNull();
  });

  it("draws an empty or too-short clip's timeline without trim, split or NaN", () => {
    for (const durationMs of [0, -40, 150]) {
      const { unmount } = render(
        <CommaI18nProvider locale="en">
          <VideoEditorBar
            title="Short"
            barWidth={760}
            durationMs={durationMs}
            startMs={0}
            endMs={Math.max(0, durationMs)}
            currentTimeMs={0}
            isPlaying={false}
            muted={false}
            loop
            playbackRate={1}
            canUndo={false}
            canRedo={false}
            canSplit={false}
            isTrimmed={false}
            filmstripFrames={[]}
            onTogglePlay={() => {}}
            onSeek={() => {}}
            onSeekEnd={() => {}}
            onTrimDragStart={() => {}}
            onCommitTrim={() => {
              throw new Error("no trim on a clip this short");
            }}
            onSplit={() => {}}
            onResetTrim={() => {}}
            onUndo={() => {}}
            onRedo={() => {}}
            onSetSpeed={() => {}}
            onToggleLoop={() => {}}
            onToggleMute={() => {}}
            onClose={() => {}}
          />
        </CommaI18nProvider>
      );
      expect(screen.queryByTestId("whiteboard-trim-handle-start")).toBeNull();
      expect(screen.queryByTestId("whiteboard-trim-handle-end")).toBeNull();
      expect(screen.getByTestId("whiteboard-video-split")).toBeDisabled();
      const track = screen.getByTestId("whiteboard-trim-track");
      fireEvent.pointerDown(track, { pointerId: 1, button: 0, clientX: 30 });
      fireEvent.pointerUp(track, { pointerId: 1, clientX: 30 });
      const timeline = screen.getByTestId("whiteboard-video-timeline");
      expect(timeline).not.toHaveAttribute("data-dragging");
      // Moving parts carry their own transforms; the shared ancestor gets no per-frame style
      expect(timeline.getAttribute("style")).toBeNull();
      for (const el of timeline.querySelectorAll<HTMLElement>("[style]")) {
        expect(el.style.transform).not.toMatch(/NaN|Infinity/);
      }
      expect(screen.getByTestId("whiteboard-video-playhead-time")).toHaveTextContent(
        "00:00.0"
      );
      unmount();
    }
  });

  it("hides the ruler labels under the playhead timecode pill and shows them again once it moves on", () => {
    const { rerender } = render(
      <CommaI18nProvider locale="en">
        <VideoEditorBar {...editorProps} currentTimeMs={9_200} />
      </CommaI18nProvider>
    );
    expect(screen.getByTestId("whiteboard-video-playhead-time")).toHaveTextContent(
      "00:09.2"
    );
    expect(rulerLabel("00:10").style.opacity).toBe("0");
    expect(rulerLabel("00:00").style.opacity).toBe("");
    expect(rulerLabel("00:16").style.opacity).toBe("");

    rerender(
      <CommaI18nProvider locale="en">
        <VideoEditorBar {...editorProps} currentTimeMs={0} />
      </CommaI18nProvider>
    );
    expect(rulerLabel("00:10").style.opacity).toBe("");
    expect(rulerLabel("00:00").style.opacity).toBe("0");
  });

  it("coalesces seeks while the decoder is busy and lands on the last position", () => {
    const target = new EventTarget();
    const video = Object.assign(target, { seeking: true, currentTime: 0 });
    const el = video as unknown as HTMLVideoElement;
    seekVideoCoalesced(el, 1000);
    seekVideoCoalesced(el, 1500);
    seekVideoCoalesced(el, 2250);
    expect(video.currentTime).toBe(0);
    video.seeking = false;
    target.dispatchEvent(new Event("seeked"));
    expect(video.currentTime).toBe(2.25);
    // Idle decoder: the seek goes straight through
    seekVideoCoalesced(el, 500);
    expect(video.currentTime).toBe(0.5);
  });

  it("supports v7 benchmark closure: Split + atomic Undo, Loop/shortcuts, real exportVideo, normalizeMedia fallback, and Cmd+V paste Skeleton", async () => {
    // 1. Pure schema & engine checks: isVideoEdited, canSplitVideoAt, loop default, splitVideoNode + atomic Undo
    const rawMeta = normalizeVideoMeta({ duration_ms: 10_000 });
    expect(rawMeta?.loop).toBe(true);
    expect(isVideoEdited(rawMeta)).toBe(false);
    expect(isVideoEdited({ duration_ms: 10_000, muted: true })).toBe(true);
    expect(isVideoEdited({ duration_ms: 10_000, playback_rate: 1.5 })).toBe(true);
    expect(
      isVideoEdited({ duration_ms: 10_000, trim_start_ms: 1000, trim_end_ms: 8000 })
    ).toBe(true);
    expect(canSplitVideoAt(rawMeta, 199)).toBe(false);
    expect(canSplitVideoAt(rawMeta, 200)).toBe(true);
    expect(canSplitVideoAt(rawMeta, 9800)).toBe(true);
    expect(canSplitVideoAt(rawMeta, 9801)).toBe(false);

    const engBoard = createEmptyBoard({
      id: "wb_split_eng",
      title: "Split Engine",
      conversationId: "cnv1_vid",
      nowMs: BASE_TS,
    });
    const srcVid = makeVideoNode({
      video: {
        duration_ms: 10_000,
        trim_start_ms: 1000,
        trim_end_ms: 9000,
        muted: false,
        playback_rate: 1,
        loop: false,
      },
    });
    engBoard.nodes.push(srcVid);
    const engine = new WhiteboardEngine(engBoard);
    const rightNode = makeVideoNode({
      id: "n_vid_2",
      x: 392,
      video: {
        duration_ms: 10_000,
        trim_start_ms: 4000,
        trim_end_ms: 9000,
        muted: false,
        playback_rate: 1,
        loop: false,
      },
    });
    expect(engine.splitVideoNode("n_vid_1", 4000, rightNode, BASE_TS + 100)).toBe(true);
    expect(engine.getDocument().nodes).toHaveLength(2);
    expect(engine.getDocument().nodes[0]?.video?.trim_end_ms).toBe(4000);
    expect(engine.getDocument().nodes[1]?.video?.trim_start_ms).toBe(4000);
    // Single atomic Undo restores the original clip
    expect(engine.undo(BASE_TS + 200)).toBe(true);
    expect(engine.getDocument().nodes).toHaveLength(1);
    expect(engine.getDocument().nodes[0]?.video?.trim_start_ms).toBe(1000);
    expect(engine.getDocument().nodes[0]?.video?.trim_end_ms).toBe(9000);

    // 2. Full UI integration: shortcuts (L, Shift+ArrowRight, S), Filmstrip step, real exportVideo, normalizeMedia fallback & Cmd+V paste
    const board = createEmptyBoard({
      id: "wb_v7_ui",
      title: "V7 Studio",
      conversationId: "cnv1_vid",
      nowMs: BASE_TS,
    });
    board.nodes.push(
      makeVideoNode({
        video: {
          duration_ms: 12_400,
          trim_start_ms: 2000,
          trim_end_ms: 10_000,
          poster_path: "/uploads/bbbbbbbbbbbbbbbbbbbbbb-IMG_4821-poster.png",
          muted: false,
          playback_rate: 1,
          loop: true,
        },
      })
    );

    const saved: { doc: WhiteboardDocument | null } = { doc: null };
    const exportVideo = vi.fn(async () => ({
      file_path: "/uploads/exported-trimmed.mp4",
      mime_type: "video/mp4",
      name: "exported-trimmed.mp4",
      size: 4096,
      duration_ms: 8000,
    }));
    const normalizeMedia = vi.fn(async () => ({
      file_path: "/uploads/normalized-heic.jpg",
      mime_type: "image/jpeg",
      name: "normalized-heic.jpg",
      size: 2048,
      natural_w: 800,
      natural_h: 600,
    }));
    const fetchGroupFileBlob = vi.fn(
      async () => new Blob([new Uint8Array([137, 80, 78, 71])], { type: "image/png" })
    );
    const uploadGroupFile = vi.fn(async (_g: string, _b: Blob, name: string) => ({
      path: `/uploads/eeeeeeeeeeeeeeeeeeeeee-${name}`,
      name,
      size: 512,
    }));

    const wbClient: WhiteboardClient = {
      getWhiteboard: vi.fn(async () => ({
        kind: "ok" as const,
        board,
        revision: "rev_1",
      })),
      putWhiteboard: vi.fn(async (_g, b) => {
        saved.doc = b;
        return { kind: "ok" as const, board: b, revision: "rev_2" };
      }),
      pinMessageAttachment: vi.fn(),
      uploadGroupFile,
      fetchGroupFileBlob,
      exportVideo,
      normalizeMedia,
      runImageOp: vi.fn(),
    };

    const origCreateImageBitmap = globalThis.createImageBitmap;
    vi.stubGlobal("createImageBitmap", async () => ({
      width: 640,
      height: 480,
      close: () => {},
    }));
    const origCreateObjectURL = URL.createObjectURL;
    const origRevokeObjectURL = URL.revokeObjectURL;
    URL.createObjectURL = vi.fn(() => "blob:mock-export");
    URL.revokeObjectURL = vi.fn();

    try {
      render(
        <CommaI18nProvider locale="zh-CN">
          <CommaAuthContext.Provider value={createFakeAuth()}>
            <DraftSelectionsProvider>
              <WhiteboardPanel
                workspaceId="ws_1"
                groupId="grp_1"
                conversationId="cnv1_vid"
                boardId="wb_v7_ui"
                whiteboardClient={wbClient}
                transcodeImageOverride={null}
              />
            </DraftSelectionsProvider>
          </CommaAuthContext.Provider>
        </CommaI18nProvider>
      );

      const user = userEvent.setup();
      await screen.findByTestId("whiteboard-item-count");
      await user.click(screen.getByRole("button", { name: "下一项" }));
      await screen.findByTestId("whiteboard-video-toolbar");

      // Double-clicking the selected video opens its editor
      fireEvent.doubleClick(screen.getByTestId("whiteboard-canvas"));
      await screen.findByTestId("whiteboard-video-editor");
      expect(screen.queryByTestId("whiteboard-dock")).toBeNull();

      // Download on trimmed video calls real exportVideo (NOT raw file_path)
      await user.click(screen.getByTestId("whiteboard-action-download"));
      await waitFor(() => {
        expect(exportVideo).toHaveBeenCalledWith("ws_1", "wb_v7_ui", {
          task_conversation_id: "cnv1_vid",
          source_file_path: "/uploads/aaaaaaaaaaaaaaaaaaaaaa-IMG_4821.mov",
          source_title: "IMG_4821",
          trim_start_ms: 2000,
          trim_end_ms: 10_000,
          muted: false,
          playback_rate: 1,
          format: "mp4",
        });
      });

      // Shortcut `L` toggles loop off
      fireEvent.keyDown(window, { key: "l" });
      await waitFor(() => expect(saved.doc?.nodes[0]?.video?.loop).toBe(false));

      // Step playhead forward +1s with Shift+ArrowRight (from 2000ms -> 3000ms), then `S` splits
      fireEvent.keyDown(window, { key: "ArrowRight", shiftKey: true });
      await waitFor(() => {
        expect(
          screen.getByTestId("whiteboard-video-split").hasAttribute("disabled")
        ).toBe(false);
      });
      fireEvent.keyDown(window, { key: "s" });
      await waitFor(() => expect(saved.doc?.nodes).toHaveLength(2));
      expect(saved.doc?.nodes[0]?.video?.trim_end_ms).toBe(3000);
      expect(saved.doc?.nodes[1]?.video?.trim_start_ms).toBe(3000);

      // Cmd+Z atomically undoes Split back to 1 clip; the editor follows the restored clip
      fireEvent.keyDown(window, { key: "z", metaKey: true });
      await waitFor(() => expect(saved.doc?.nodes).toHaveLength(1));
      expect(screen.getByTestId("whiteboard-video-editor")).toBeTruthy();

      // Esc closes the editor, then the dock is back
      fireEvent.keyDown(window, { key: "Escape" });
      await waitFor(() => expect(screen.getByTestId("whiteboard-dock")).toBeTruthy());
      expect(screen.queryByTestId("whiteboard-video-editor")).toBeNull();

      // Cmd+V paste HEIC with no local transcoder falls back to backend normalizeMedia
      const heicFile = new File([new Uint8Array([0, 0, 0, 24])], "paste.heic", {
        type: "image/heic",
      });
      const pasteEvent = new Event("paste", { bubbles: true, cancelable: true });
      Object.defineProperty(pasteEvent, "clipboardData", {
        value: { files: [heicFile], items: [] },
      });
      window.dispatchEvent(pasteEvent);

      await waitFor(() => {
        expect(normalizeMedia).toHaveBeenCalledWith(
          "ws_1",
          "wb_v7_ui",
          "cnv1_vid",
          heicFile,
          "paste.heic"
        );
        expect(saved.doc?.nodes).toHaveLength(2);
        expect(saved.doc?.nodes[1]?.asset.file_path).toBe(
          "/uploads/normalized-heic.jpg"
        );
        expect(saved.doc?.nodes[1]?.pending_task).toBeNull();
      });
    } finally {
      URL.createObjectURL = origCreateObjectURL;
      URL.revokeObjectURL = origRevokeObjectURL;
      if (origCreateImageBitmap) {
        vi.stubGlobal("createImageBitmap", origCreateImageBitmap);
      } else {
        vi.unstubAllGlobals();
      }
    }
  });

  it("P1-3: preserves kind=video, durationMs, and posterPath when opening a Chat video in Whiteboard", async () => {
    const board = createEmptyBoard({
      id: "wb_incoming_vid",
      title: "Incoming Video",
      conversationId: "cnv1_inc_vid",
      nowMs: BASE_TS,
    });
    const saved: { doc: WhiteboardDocument | null } = { doc: null };
    const wbClient: WhiteboardClient = {
      getWhiteboard: vi.fn(async () => ({
        kind: "ok" as const,
        board,
        revision: "rev_1",
      })),
      putWhiteboard: vi.fn(async (_g, b) => {
        saved.doc = b;
        return { kind: "ok" as const, board: b, revision: "rev_2" };
      }),
      pinMessageAttachment: vi.fn(),
      uploadGroupFile: vi.fn(),
      fetchGroupFileBlob: vi.fn(async () => null),
      runImageOp: vi.fn(),
    };

    render(
      <CommaI18nProvider locale="zh-CN">
        <CommaAuthContext.Provider value={createFakeAuth()}>
          <DraftSelectionsProvider>
            <WhiteboardPanel
              workspaceId="ws_1"
              groupId="grp_1"
              conversationId="cnv1_inc_vid"
              boardId="wb_incoming_vid"
              whiteboardClient={wbClient}
            />
          </DraftSelectionsProvider>
        </CommaAuthContext.Provider>
      </CommaI18nProvider>
    );

    await waitFor(() =>
      expect(screen.getByTestId("whiteboard-panel")).toHaveAttribute(
        "data-board-ready",
        "true"
      )
    );

    enqueueIncomingWhiteboardImage({
      id: "inc-vid-1",
      kind: "video",
      groupId: "grp_1",
      conversationId: "cnv1_inc_vid",
      boardId: "wb_incoming_vid",
      title: "promo",
      asset: {
        file_path: "/uploads/aaaaaaaaaaaaaaaaaaaaaa-promo.mp4",
        mime_type: "video/mp4",
        source_conversation_id: "cnv1_inc_vid",
        source_message_id: "m_vid_1",
        source_attachment_index: 0,
      },
      naturalWidth: 1280,
      naturalHeight: 720,
      durationMs: 8500,
      posterPath: "/uploads/bbbbbbbbbbbbbbbbbbbbbb-promo-poster.png",
    });

    await screen.findByTestId("whiteboard-video-toolbar");
    await waitFor(() => expect(saved.doc?.nodes).toHaveLength(1));
    const added = saved.doc!.nodes[0]!;
    expect(added.kind).toBe("video");
    expect(added.video?.duration_ms).toBe(8500);
    expect(added.video?.poster_path).toBe(
      "/uploads/bbbbbbbbbbbbbbbbbbbbbb-promo-poster.png"
    );
  });

  it("P1-5: External Guest video editor keeps play/scrub/mute preview, hides trim/speed/split writes, and downloads original video without export error", async () => {
    const board = createEmptyBoard({
      id: "wb_guest_vid",
      title: "Guest Video",
      conversationId: "cnv_guest_vid",
      nowMs: BASE_TS,
    });
    board.nodes.push({
      id: "n_guest_vid",
      kind: "video",
      title: "Demo Clip",
      x: 0,
      y: 0,
      w: 480,
      h: 270,
      natural_w: 1280,
      natural_h: 720,
      z_index: 1,
      locked: false,
      asset: {
        file_path: "/uploads/aaaaaaaaaaaaaaaaaaaaaa-demo.mp4",
        mime_type: "video/mp4",
      },
      crop: { ...FULL_CROP },
      video: {
        duration_ms: 12_000,
        trim_start_ms: 1_000,
        trim_end_ms: 8_000,
        playback_rate: 1.5,
        muted: false,
        loop: true,
      },
      lineage: {
        parent_node_id: null,
        source_task_id: null,
        action: null,
        prompt: null,
      },
      pending_task: null,
      updated_at_ms: BASE_TS,
    });

    const fetchGroupFileBlob = vi.fn(
      async () => new Blob([new Uint8Array([1, 2, 3])], { type: "video/mp4" })
    );
    const putWhiteboard = vi.fn(async (_g, b) => ({
      kind: "ok" as const,
      board: b,
      revision: "rev_2",
    }));
    const wbClient: WhiteboardClient = {
      isGuest: true,
      getWhiteboard: vi.fn(async () => ({
        kind: "ok" as const,
        board,
        revision: "rev_1",
      })),
      putWhiteboard,
      pinMessageAttachment: vi.fn(),
      uploadGroupFile: vi.fn(),
      fetchGroupFileBlob,
      runImageOp: vi.fn(),
    };

    const origCreateObjectURL = URL.createObjectURL;
    const origRevokeObjectURL = URL.revokeObjectURL;
    URL.createObjectURL = vi.fn(() => "blob:guest-download");
    URL.revokeObjectURL = vi.fn();

    try {
      render(
        <CommaI18nProvider locale="zh-CN">
          <CommaAuthContext.Provider value={createFakeAuth()}>
            <DraftSelectionsProvider>
              <WhiteboardPanel
                workspaceId="ws_1"
                groupId="grp_1"
                conversationId="cnv_guest_vid"
                boardId="wb_guest_vid"
                isGuest
                hideAiActions
                whiteboardClient={wbClient}
              />
            </DraftSelectionsProvider>
          </CommaAuthContext.Provider>
        </CommaI18nProvider>
      );

      const user = userEvent.setup();
      await screen.findByTestId("whiteboard-item-count");
      await user.click(screen.getByRole("button", { name: "下一项" }));
      await screen.findByTestId("whiteboard-video-toolbar");

      // Send to Chat is hidden for guests
      expect(screen.queryByTestId("whiteboard-action-send-to-chat")).toBeNull();

      // Clicking Download on an already-trimmed/speed-edited video downloads the original
      // source directly instead of failing with video-export error
      await user.click(screen.getByTestId("whiteboard-action-download"));
      await waitFor(() =>
        expect(fetchGroupFileBlob).toHaveBeenCalledWith(
          "grp_1",
          "/uploads/aaaaaaaaaaaaaaaaaaaaaa-demo.mp4"
        )
      );

      // Open Video Editor Bar: play/scrub/mute/loop remain; split/reset-trim/speed/trim-handles are hidden
      await user.click(screen.getByTestId("whiteboard-video-editor-toggle"));
      await screen.findByTestId("whiteboard-video-editor");
      expect(screen.getByTestId("whiteboard-video-play-toggle")).toBeInTheDocument();
      expect(screen.getByTestId("whiteboard-trim-track")).toBeInTheDocument();
      expect(screen.getByTestId("whiteboard-video-mute-toggle")).toBeInTheDocument();
      expect(screen.getByTestId("whiteboard-video-loop-toggle")).toBeInTheDocument();

      expect(screen.queryByTestId("whiteboard-video-split")).toBeNull();
      expect(screen.queryByTestId("whiteboard-video-reset-trim")).toBeNull();
      expect(screen.queryByTestId("whiteboard-video-speed")).toBeNull();
      expect(screen.queryByTestId("whiteboard-trim-handle-start")).toBeNull();
      expect(screen.queryByTestId("whiteboard-trim-handle-end")).toBeNull();

      // Hotkey 's' must not split the video for a guest
      fireEvent.keyDown(window, { key: "s" });
      expect(putWhiteboard).not.toHaveBeenCalled();
    } finally {
      URL.createObjectURL = origCreateObjectURL;
      URL.revokeObjectURL = origRevokeObjectURL;
    }
  });

  it("captureLoadedVideoSnapshot returns null at readyState 0, metadata at readyState 1, and preserves metadata on CORS canvas error", async () => {
    const cold = document.createElement("video");
    Object.defineProperty(cold, "readyState", { value: 0, configurable: true });
    Object.defineProperty(cold, "videoWidth", { value: 1280, configurable: true });
    Object.defineProperty(cold, "videoHeight", { value: 720, configurable: true });
    expect(await captureLoadedVideoSnapshot(cold)).toBeNull();

    const metaOnly = document.createElement("video");
    Object.defineProperty(metaOnly, "readyState", { value: 1, configurable: true });
    Object.defineProperty(metaOnly, "videoWidth", { value: 544, configurable: true });
    Object.defineProperty(metaOnly, "videoHeight", { value: 960, configurable: true });
    Object.defineProperty(metaOnly, "duration", { value: 5.04, configurable: true });
    expect(await captureLoadedVideoSnapshot(metaOnly)).toEqual({
      width: 544,
      height: 960,
      durationMs: 5040,
      posterBlob: null,
    });

    const tainted = document.createElement("video");
    Object.defineProperty(tainted, "readyState", { value: 2, configurable: true });
    Object.defineProperty(tainted, "videoWidth", { value: 1920, configurable: true });
    Object.defineProperty(tainted, "videoHeight", { value: 1080, configurable: true });
    Object.defineProperty(tainted, "duration", { value: 8.4, configurable: true });

    const getContextSpy = vi
      .spyOn(HTMLCanvasElement.prototype, "getContext")
      .mockImplementation((() => ({
        drawImage: () => {
          throw new DOMException("Tainted canvas", "SecurityError");
        },
      })) as unknown as typeof HTMLCanvasElement.prototype.getContext);
    try {
      const snap = await captureLoadedVideoSnapshot(tainted);
      expect(snap).toEqual({
        width: 1920,
        height: 1080,
        durationMs: 8400,
        posterBlob: null,
      });
    } finally {
      getContextSpy.mockRestore();
    }
  });

  it("renders a video card without poster using a neutral dark surface and zero checkerboard or white fill", () => {
    const clock = createVirtualUiClock({ start: BASE_TS });
    const uninstall = installUiClock(clock);
    const fillStyles: string[] = [];
    const ctxState = { fillStyle: "" };
    const fakeCtx = new Proxy(
      {},
      {
        get: (_t, key) => {
          if (key === "fillRect") {
            return () => {
              fillStyles.push(ctxState.fillStyle);
            };
          }
          if (key === "fillStyle") return ctxState.fillStyle;
          if (key === "measureText") return () => ({ width: 28 });
          if (key === "canvas") return { width: 800, height: 600 };
          return () => {};
        },
        set: (_t, key, value) => {
          if (key === "fillStyle" && typeof value === "string") {
            ctxState.fillStyle = value;
          }
          return true;
        },
      }
    ) as unknown as CanvasRenderingContext2D;

    const canvas = document.createElement("canvas");
    Object.defineProperty(canvas, "getContext", { value: () => fakeCtx });
    Object.defineProperty(canvas, "getBoundingClientRect", {
      value: () => ({
        x: 0,
        y: 0,
        left: 0,
        top: 0,
        right: 800,
        bottom: 600,
        width: 800,
        height: 600,
        toJSON: () => ({}),
      }),
    });

    const board = createEmptyBoard({
      id: "wb_no_poster_surface",
      title: "Surface Test",
      conversationId: "cnv_surface",
      nowMs: BASE_TS,
    });
    board.nodes.push(
      makeVideoNode({
        id: "n_no_poster",
        video: {
          duration_ms: 0,
          muted: false,
          playback_rate: 1,
        },
      })
    );

    try {
      const engine = new WhiteboardEngine(board);
      const lodCache = new LodImageCache();
      const renderer = new WhiteboardRenderer({
        engine,
        lodCache,
        theme: "light",
      });
      renderer.attach(canvas);
      renderer.renderFrame(BASE_TS);

      // Must draw calm dark video surface and NEVER light checkerboard (#FFFFFF / #F2F2F4)
      expect(fillStyles).toContain("#191B1F");
      expect(fillStyles).not.toContain("#FFFFFF");
      expect(fillStyles).not.toContain("#F2F2F4");
      renderer.dispose();
    } finally {
      uninstall();
    }
  });

  it("silently backfills video poster_path when patchIncomingVideoPoster arrives, and ignores deleted or read-only boards", async () => {
    mockDesktopViewport();
    const filePath = `/uploads/${"f".repeat(22)}-instant.mp4`;
    const posterPath = `/uploads/${"e".repeat(22)}-instant-poster.png`;
    const posterBlob = new Blob([new Uint8Array([137, 80, 78, 71])], {
      type: "image/png",
    });

    const board = createEmptyBoard({
      id: "wb_patch_poster",
      title: "Poster Patch Board",
      conversationId: "cnv_patch_poster",
      nowMs: BASE_TS,
    });
    const savedBoards: WhiteboardDocument[] = [];
    const putWhiteboard: WhiteboardClient["putWhiteboard"] = async (_g, next) => {
      savedBoards.push(next);
      return {
        kind: "ok" as const,
        board: next,
        revision: `rev_${savedBoards.length}`,
      };
    };
    const wbClient: WhiteboardClient = {
      getWhiteboard: vi.fn(async () => ({
        kind: "ok" as const,
        board,
        revision: "rev_0",
      })),
      putWhiteboard,
      pinMessageAttachment: vi.fn(),
      uploadGroupFile: vi.fn(),
      fetchGroupFileBlob: vi.fn(async () => null),
      runImageOp: vi.fn(),
    };

    render(
      <CommaI18nProvider locale="en">
        <CommaAuthContext.Provider value={createFakeAuth()}>
          <DraftSelectionsProvider>
            <WhiteboardPanel
              workspaceId="ws_1"
              groupId="grp_1"
              conversationId="cnv_patch_poster"
              boardId="wb_patch_poster"
              whiteboardClient={wbClient}
            />
          </DraftSelectionsProvider>
        </CommaAuthContext.Provider>
      </CommaI18nProvider>
    );

    await screen.findByTestId("whiteboard-zoom-menu");

    enqueueIncomingWhiteboardImage({
      id: "inc-vid-1",
      kind: "video",
      groupId: "grp_1",
      conversationId: "cnv_patch_poster",
      boardId: "wb_patch_poster",
      title: "instant",
      asset: {
        file_path: filePath,
        mime_type: "video/mp4",
        source_conversation_id: "cnv_patch_poster",
        source_message_id: "msg_1",
        source_attachment_index: 0,
      },
      naturalWidth: 1920,
      naturalHeight: 1080,
      durationMs: 6000,
      posterBlob,
    });

    await waitFor(() =>
      expect(screen.getByTestId("whiteboard-item-count").textContent).toContain("1")
    );

    // Backfill poster_path silently
    patchIncomingVideoPoster({
      groupId: "grp_1",
      boardId: "wb_patch_poster",
      filePath,
      posterPath,
      posterBlob,
    });

    await waitFor(() => {
      const latest = savedBoards.at(-1);
      expect(latest?.nodes[0]?.video?.poster_path).toBe(posterPath);
    });

    // Patching an unknown/deleted filePath is a silent no-op
    const saveCountBefore = savedBoards.length;
    patchIncomingVideoPoster({
      groupId: "grp_1",
      boardId: "wb_patch_poster",
      filePath: `/uploads/${"9".repeat(22)}-deleted.mp4`,
      posterPath: `/uploads/${"8".repeat(22)}-deleted-poster.png`,
      posterBlob,
    });
    expect(savedBoards.length).toBe(saveCountBefore);

    // Patching a read-only (guest) board is also a silent no-op
    cleanup();
    const roFilePath = `/uploads/${"5".repeat(22)}-ro.mp4`;
    const roBoard = createEmptyBoard({
      id: "wb_patch_poster_ro",
      title: "Read-only Board",
      conversationId: "cnv_patch_poster_ro",
      nowMs: BASE_TS,
    });
    roBoard.nodes.push(
      makeVideoNode({
        id: "n_ro_vid",
        asset: {
          file_path: roFilePath,
          mime_type: "video/mp4",
          source_conversation_id: "cnv_patch_poster_ro",
          source_message_id: null,
          source_attachment_index: null,
        },
        video: {
          duration_ms: 5000,
          muted: false,
          playback_rate: 1,
        },
      })
    );
    let roPutCalls = 0;
    const roPut: WhiteboardClient["putWhiteboard"] = async (_g, next) => {
      roPutCalls += 1;
      return { kind: "ok" as const, board: next, revision: "rev_2" };
    };
    render(
      <CommaI18nProvider locale="en">
        <CommaAuthContext.Provider value={createFakeAuth()}>
          <DraftSelectionsProvider>
            <WhiteboardPanel
              workspaceId="ws_1"
              groupId="grp_1"
              conversationId="cnv_patch_poster_ro"
              boardId="wb_patch_poster_ro"
              isGuest
              hideAiActions
              whiteboardClient={{
                isGuest: true,
                getWhiteboard: vi.fn(async () => ({
                  kind: "ok" as const,
                  board: roBoard,
                  revision: "rev_1",
                })),
                putWhiteboard: roPut,
                pinMessageAttachment: vi.fn(),
                uploadGroupFile: vi.fn(),
                fetchGroupFileBlob: vi.fn(async () => null),
                runImageOp: vi.fn(),
              }}
            />
          </DraftSelectionsProvider>
        </CommaAuthContext.Provider>
      </CommaI18nProvider>
    );
    await screen.findByTestId("whiteboard-item-count");
    patchIncomingVideoPoster({
      groupId: "grp_1",
      boardId: "wb_patch_poster_ro",
      filePath: roFilePath,
      posterPath: `/uploads/${"4".repeat(22)}-ro-poster.png`,
      posterBlob,
    });
    expect(roPutCalls).toBe(0);
  });

  it("backfills missing metadata and poster on WhiteboardPanel video loadeddata at most once per file_path", async () => {
    mockDesktopViewport();
    const filePath = `/uploads/${"7".repeat(22)}-cold.mp4`;
    const uploadedPosterPath = `/uploads/${"6".repeat(22)}-cold-poster.png`;
    const posterBlob = new Blob([new Uint8Array([137, 80, 78, 71])], {
      type: "image/png",
    });

    const board = createEmptyBoard({
      id: "wb_cold_backfill",
      title: "Cold Backfill",
      conversationId: "cnv_cold_backfill",
      nowMs: BASE_TS,
    });
    board.nodes.push(
      makeVideoNode({
        id: "n_cold_1",
        title: "cold",
        natural_w: 1280,
        natural_h: 720,
        asset: {
          file_path: filePath,
          mime_type: "video/mp4",
          source_conversation_id: "cnv_cold_backfill",
          source_message_id: null,
          source_attachment_index: null,
        },
        video: {
          duration_ms: 0,
          muted: false,
          playback_rate: 1,
        },
      })
    );

    const savedBoards: WhiteboardDocument[] = [];
    const uploadGroupFile = vi.fn(async () => ({
      path: uploadedPosterPath,
      name: "cold-poster.png",
      size: posterBlob.size,
    }));
    const wbClient: WhiteboardClient = {
      getWhiteboard: vi.fn(async () => ({
        kind: "ok" as const,
        board,
        revision: "rev_1",
      })),
      putWhiteboard: async (_g, next) => {
        savedBoards.push(next);
        return {
          kind: "ok" as const,
          board: next,
          revision: `rev_${savedBoards.length + 1}`,
        };
      },
      pinMessageAttachment: vi.fn(),
      uploadGroupFile,
      fetchGroupFileBlob: vi.fn(
        async () => new Blob([new Uint8Array([0, 0, 0, 24])], { type: "video/mp4" })
      ),
      runImageOp: vi.fn(),
    };

    const origCreateObjectURL = URL.createObjectURL;
    const origRevokeObjectURL = URL.revokeObjectURL;
    const origCreateElement = document.createElement.bind(document);
    URL.createObjectURL = vi.fn(() => "blob:cold-video");
    URL.revokeObjectURL = vi.fn();
    const getContextSpy = vi
      .spyOn(HTMLCanvasElement.prototype, "getContext")
      .mockImplementation((() =>
        makeFakeContext(
          []
        )) as unknown as typeof HTMLCanvasElement.prototype.getContext);
    const toBlobSpy = vi
      .spyOn(HTMLCanvasElement.prototype, "toBlob")
      .mockImplementation((cb: BlobCallback) => cb(posterBlob));

    let createdVideo: HTMLVideoElement | null = null;
    const createElSpy = vi.spyOn(document, "createElement").mockImplementation(((
      tagName: string,
      options?: ElementCreationOptions
    ) => {
      const el = origCreateElement(tagName, options);
      if (tagName.toLowerCase() === "video") {
        createdVideo = el as HTMLVideoElement;
        createdVideo.play = vi.fn(async () => {});
        createdVideo.pause = vi.fn();
        createdVideo.load = vi.fn();
      }
      return el;
    }) as typeof document.createElement);

    try {
      render(
        <CommaI18nProvider locale="en">
          <CommaAuthContext.Provider value={createFakeAuth()}>
            <DraftSelectionsProvider>
              <WhiteboardPanel
                workspaceId="ws_1"
                groupId="grp_1"
                conversationId="cnv_cold_backfill"
                boardId="wb_cold_backfill"
                whiteboardClient={wbClient}
              />
            </DraftSelectionsProvider>
          </CommaAuthContext.Provider>
        </CommaI18nProvider>
      );

      const user = userEvent.setup();
      await screen.findByTestId("whiteboard-item-count");
      await user.click(screen.getByRole("button", { name: "Next item" }));
      await screen.findByTestId("whiteboard-video-toolbar");
      await user.click(screen.getByTestId("whiteboard-video-editor-toggle"));
      await screen.findByTestId("whiteboard-video-editor");
      createdVideo = null;
      await user.click(screen.getByTestId("whiteboard-video-play-toggle"));

      await waitFor(() => expect(createdVideo).not.toBeNull());
      const vid = createdVideo!;
      Object.defineProperty(vid, "readyState", { value: 2, configurable: true });
      Object.defineProperty(vid, "videoWidth", { value: 1920, configurable: true });
      Object.defineProperty(vid, "videoHeight", { value: 1080, configurable: true });
      Object.defineProperty(vid, "duration", { value: 9.4, configurable: true });

      fireEvent(vid, new Event("loadeddata"));

      await waitFor(() => expect(uploadGroupFile).toHaveBeenCalledTimes(1));
      await waitFor(() => {
        const latest = savedBoards.at(-1);
        const node = latest?.nodes[0];
        expect(node?.natural_w).toBe(1920);
        expect(node?.natural_h).toBe(1080);
        expect(node?.video?.duration_ms).toBe(9400);
        expect(node?.video?.poster_path).toBe(uploadedPosterPath);
      });

      // Firing loadeddata again must NOT re-upload for the same file_path
      fireEvent(vid, new Event("loadeddata"));
      expect(uploadGroupFile).toHaveBeenCalledTimes(1);
    } finally {
      createElSpy.mockRestore();
      URL.createObjectURL = origCreateObjectURL;
      URL.revokeObjectURL = origRevokeObjectURL;
      getContextSpy.mockRestore();
      toBlobSpy.mockRestore();
    }
  });

  it("self-heals portrait placeholder geometry and 1000x skewed duration on loadedmetadata without blocking loadeddata poster backfill", async () => {
    mockDesktopViewport();
    const filePath = `/uploads/${"3".repeat(22)}-portrait.mp4`;
    const uploadedPosterPath = `/uploads/${"2".repeat(22)}-portrait-poster.png`;
    const posterBlob = new Blob([new Uint8Array([137, 80, 78, 71])], {
      type: "image/png",
    });

    const board = createEmptyBoard({
      id: "wb_portrait_heal",
      title: "Portrait Heal",
      conversationId: "cnv_portrait_heal",
      nowMs: BASE_TS,
    });
    board.nodes.push(
      makeVideoNode({
        id: "n_portrait_1",
        title: "portrait",
        x: 100,
        y: 100,
        w: 480,
        h: 270,
        natural_w: 1280,
        natural_h: 720,
        asset: {
          file_path: filePath,
          mime_type: "video/mp4",
          source_conversation_id: "cnv_portrait_heal",
          source_message_id: null,
          source_attachment_index: null,
        },
        video: {
          duration_ms: 5_042_000, // historical 1000x skewed 84:02 bug
          trim_start_ms: 1000,
          trim_end_ms: 60_000,
          muted: false,
          playback_rate: 1,
        },
      })
    );

    const savedBoards: WhiteboardDocument[] = [];
    const uploadGroupFile = vi.fn(async () => ({
      path: uploadedPosterPath,
      name: "portrait-poster.png",
      size: posterBlob.size,
    }));
    const fetchGroupFileBlob = vi.fn(
      async () => new Blob([new Uint8Array([0, 0, 0, 24])], { type: "video/mp4" })
    );
    mockUseTopicImpl = (topic) => {
      const t = topic as { topic?: string } | null;
      if (t?.topic === "fileStream") {
        return {
          value: { status: "ready", url: "comma-file://stream/portrait-heal" },
          loading: false,
        };
      }
      return { value: undefined };
    };

    const origCreateElement = document.createElement.bind(document);
    const getContextSpy = vi
      .spyOn(HTMLCanvasElement.prototype, "getContext")
      .mockImplementation((() =>
        makeFakeContext(
          []
        )) as unknown as typeof HTMLCanvasElement.prototype.getContext);
    const toBlobSpy = vi
      .spyOn(HTMLCanvasElement.prototype, "toBlob")
      .mockImplementation((cb: BlobCallback) => cb(posterBlob));

    let createdVideo: HTMLVideoElement | null = null;
    const createElSpy = vi.spyOn(document, "createElement").mockImplementation(((
      tagName: string,
      options?: ElementCreationOptions
    ) => {
      const el = origCreateElement(tagName, options);
      if (tagName.toLowerCase() === "video") {
        createdVideo = el as HTMLVideoElement;
        createdVideo.play = vi.fn(async () => {});
        createdVideo.pause = vi.fn();
        createdVideo.load = vi.fn();
      }
      return el;
    }) as typeof document.createElement);

    try {
      render(
        <CommaI18nProvider locale="en">
          <CommaAuthContext.Provider value={createFakeAuth()}>
            <DraftSelectionsProvider>
              <WhiteboardPanel
                workspaceId="ws_1"
                groupId="grp_1"
                conversationId="cnv_portrait_heal"
                boardId="wb_portrait_heal"
                whiteboardClient={{
                  getWhiteboard: vi.fn(async () => ({
                    kind: "ok" as const,
                    board,
                    revision: "rev_1",
                  })),
                  putWhiteboard: async (_g, next) => {
                    savedBoards.push(next);
                    return {
                      kind: "ok" as const,
                      board: next,
                      revision: `rev_${savedBoards.length + 1}`,
                    };
                  },
                  pinMessageAttachment: vi.fn(),
                  uploadGroupFile,
                  fetchGroupFileBlob,
                  runImageOp: vi.fn(),
                }}
              />
            </DraftSelectionsProvider>
          </CommaAuthContext.Provider>
        </CommaI18nProvider>
      );

      const user = userEvent.setup();
      await screen.findByTestId("whiteboard-item-count");
      await user.click(screen.getByRole("button", { name: "Next item" }));
      await screen.findByTestId("whiteboard-video-toolbar");
      await user.click(screen.getByTestId("whiteboard-video-editor-toggle"));
      await screen.findByTestId("whiteboard-video-editor");
      createdVideo = null;
      await user.click(screen.getByTestId("whiteboard-video-play-toggle"));

      await waitFor(() => expect(createdVideo).not.toBeNull());
      const vid = createdVideo!;
      // Must stream via fileStream without calling fetchGroupFileBlob
      expect(vid.src).toContain("comma-file://stream/portrait-heal");
      expect(vid.crossOrigin).toBe("anonymous");
      expect(fetchGroupFileBlob).not.toHaveBeenCalled();

      // Phase 1: loadedmetadata (readyState = 1) heals portrait geometry, duration & trim
      Object.defineProperty(vid, "readyState", { value: 1, configurable: true });
      Object.defineProperty(vid, "videoWidth", { value: 544, configurable: true });
      Object.defineProperty(vid, "videoHeight", { value: 960, configurable: true });
      Object.defineProperty(vid, "duration", { value: 5.042, configurable: true });
      fireEvent(vid, new Event("loadedmetadata"));

      await waitFor(() => {
        const latest = savedBoards.at(-1)?.nodes[0];
        expect(latest?.natural_w).toBe(544);
        expect(latest?.natural_h).toBe(960);
        expect(latest!.w).toBeLessThan(latest!.h);
        // Center point preserved around (100 + 240 = 340, 100 + 135 = 235)
        expect(Math.abs(latest!.x + latest!.w * 0.5 - 340)).toBeLessThanOrEqual(1);
        expect(Math.abs(latest!.y + latest!.h * 0.5 - 235)).toBeLessThanOrEqual(1);
        expect(latest?.video?.duration_ms).toBe(5042);
        expect(latest?.video?.trim_end_ms).toBe(5042);
      });
      expect(uploadGroupFile).not.toHaveBeenCalled();

      // Phase 2: loadeddata (readyState = 2) still captures & uploads poster
      Object.defineProperty(vid, "readyState", { value: 2, configurable: true });
      fireEvent(vid, new Event("loadeddata"));

      await waitFor(() => expect(uploadGroupFile).toHaveBeenCalledTimes(1));
      await waitFor(() => {
        expect(savedBoards.at(-1)?.nodes[0]?.video?.poster_path).toBe(
          uploadedPosterPath
        );
      });
    } finally {
      createElSpy.mockRestore();
      getContextSpy.mockRestore();
      toBlobSpy.mockRestore();
    }
  });

  it("LodImageCache rejects video blobs and bounds sourceBlobs with LRU eviction", () => {
    const cache = new LodImageCache(1024 * 1024, 64 * 1024);
    const vidBlob = new Blob([new Uint8Array(1024)], { type: "video/mp4" });
    cache.registerBlob("/uploads/a.mp4", vidBlob);
    expect(cache.getBlob("/uploads/a.mp4")).toBeUndefined();
    expect(cache.sourceBlobByteSize).toBe(0);

    const imgA = new Blob([new Uint8Array(40 * 1024)], { type: "image/png" });
    const imgB = new Blob([new Uint8Array(40 * 1024)], { type: "image/png" });
    cache.registerBlob("/uploads/a.png", imgA);
    expect(cache.sourceBlobByteSize).toBe(40 * 1024);
    cache.registerBlob("/uploads/b.png", imgB);
    // imgA evicted by 64 KiB cap
    expect(cache.getBlob("/uploads/a.png")).toBeUndefined();
    expect(cache.getBlob("/uploads/b.png")).toBe(imgB);
    expect(cache.sourceBlobByteSize).toBe(40 * 1024);
    cache.dispose();
    expect(cache.sourceBlobByteSize).toBe(0);
  });

  it("drops dragged chat video and auto-returns assistant video without calling fetchGroupFileBlob, with complete node.video", async () => {
    mockDesktopViewport();
    const dragPath = `/uploads/${"1".repeat(22)}-dragged.mp4`;
    const autoPath = `/uploads/${"0".repeat(22)}-autoreturn.mp4`;
    const board = createEmptyBoard({
      id: "wb_no_blob_paths",
      title: "No Blob Paths",
      conversationId: "cnv_no_blob_paths",
      nowMs: BASE_TS,
    });
    const savedBoards: WhiteboardDocument[] = [];
    const fetchGroupFileBlob = vi.fn(async () => null);
    const pinMessageAttachment = vi.fn(async (_g, _c, msgId: string) => ({
      path: msgId === "msg_drag" ? dragPath : autoPath,
      name: msgId === "msg_drag" ? "dragged.mp4" : "autoreturn.mp4",
      size: 25_000_000,
    }));

    mockChatChannel = { messages: [], listeners: new Set() };
    recordWhiteboardSendToChat(
      "cnv_no_blob_paths",
      "wb_no_blob_paths",
      "n_src",
      BASE_TS
    );

    try {
      render(
        <CommaI18nProvider locale="en">
          <CommaAuthContext.Provider value={createFakeAuth()}>
            <DraftSelectionsProvider>
              <WhiteboardPanel
                workspaceId="ws_1"
                groupId="grp_1"
                conversationId="cnv_no_blob_paths"
                boardId="wb_no_blob_paths"
                whiteboardClient={{
                  getWhiteboard: vi.fn(async () => ({
                    kind: "ok" as const,
                    board,
                    revision: "rev_1",
                  })),
                  putWhiteboard: async (_g, next) => {
                    savedBoards.push(next);
                    return {
                      kind: "ok" as const,
                      board: next,
                      revision: `rev_${savedBoards.length + 1}`,
                    };
                  },
                  pinMessageAttachment,
                  uploadGroupFile: vi.fn(),
                  fetchGroupFileBlob,
                  runImageOp: vi.fn(),
                }}
              />
            </DraftSelectionsProvider>
          </CommaAuthContext.Provider>
        </CommaI18nProvider>
      );

      await screen.findByTestId("whiteboard-zoom-menu");

      // 1. Drag chat video onto whiteboard
      const dropRoot = screen.getByTestId("whiteboard-panel");
      const dragPayload = JSON.stringify({
        kind: "video",
        groupId: "grp_1",
        conversationId: "cnv_no_blob_paths",
        messageId: "msg_drag",
        attachmentIndex: 0,
        fileName: "dragged.mp4",
        mimeType: "video/mp4",
      });
      fireEvent.drop(dropRoot, {
        clientX: 400,
        clientY: 300,
        dataTransfer: {
          types: [WHITEBOARD_MEDIA_DRAG_MIME],
          files: [],
          getData: (type: string) =>
            type === WHITEBOARD_MEDIA_DRAG_MIME ? dragPayload : "",
        },
      });

      await waitFor(() => {
        const dragged = savedBoards
          .at(-1)
          ?.nodes.find((n) => n.asset.file_path === dragPath);
        expect(dragged?.kind).toBe("video");
        expect(dragged?.video?.duration_ms).toBe(0);
      });

      // 2. Assistant reply video auto-returns with full node.video and zero fetchGroupFileBlob
      mockChatChannel.messages = [
        {
          messageId: "msg_auto_1",
          role: "assistant",
          attachments: [
            {
              attachmentIndex: 0,
              fileName: "autoreturn.mp4",
              mimeType: "video/mp4",
            },
          ],
        },
      ];
      for (const listener of mockChatChannel.listeners) listener();

      await waitFor(() => {
        const autoNode = savedBoards
          .at(-1)
          ?.nodes.find((n) => n.asset.file_path === autoPath);
        expect(autoNode?.kind).toBe("video");
        expect(autoNode?.video).toEqual({
          duration_ms: 0,
          muted: false,
          playback_rate: 1,
          loop: true,
        });
      });

      expect(fetchGroupFileBlob).not.toHaveBeenCalled();
    } finally {
      clearWhiteboardSendToChat("cnv_no_blob_paths", "wb_no_blob_paths");
      clearLoadedWhiteboardMediaKeys("grp_1", "wb_no_blob_paths");
    }
  });

  it("caps pendingVideoPosterPatches at 32 FIFO entries and clears them on clearLoadedWhiteboardMediaKeys", () => {
    const groupId = "grp_fifo";
    const boardId = "wb_fifo";
    clearLoadedWhiteboardMediaKeys(groupId, boardId);

    for (let i = 0; i < 35; i += 1) {
      patchIncomingVideoPoster({
        groupId,
        boardId,
        filePath: `/uploads/${String(i).padStart(22, "a")}-v.mp4`,
        posterPath: `/uploads/${String(i).padStart(22, "b")}-p.png`,
      });
    }
    const flushed: string[] = [];
    const unsub1 = subscribeIncomingVideoPosterPatches(groupId, boardId, (p) =>
      flushed.push(p.filePath)
    );
    unsub1();
    expect(flushed).toHaveLength(32);
    expect(flushed[0]).toBe(`/uploads/${"3".padStart(22, "a")}-v.mp4`);
    expect(flushed.at(-1)).toBe(`/uploads/${"34".padStart(22, "a")}-v.mp4`);

    // Clearing media keys drops queued patches
    patchIncomingVideoPoster({
      groupId,
      boardId,
      filePath: `/uploads/${"c".repeat(22)}-cleared.mp4`,
      posterPath: `/uploads/${"d".repeat(22)}-cleared.png`,
    });
    clearLoadedWhiteboardMediaKeys(groupId, boardId);
    const afterClear: string[] = [];
    const unsub2 = subscribeIncomingVideoPosterPatches(groupId, boardId, (p) =>
      afterClear.push(p.filePath)
    );
    unsub2();
    expect(afterClear).toEqual([]);
  });

  it("warms up cold portrait video in idle background via fileStream bound to board conversationId (not source_conversation_id) and disposes temp decoder", async () => {
    mockDesktopViewport();
    const filePath = `/uploads/${"a".repeat(22)}-idle-portrait.mp4`;
    const uploadedPosterPath = `/uploads/${"b".repeat(22)}-idle-portrait-poster.png`;
    const posterBlob = new Blob([new Uint8Array([137, 80, 78, 71])], {
      type: "image/png",
    });

    const board = createEmptyBoard({
      id: "wb_idle_warmup",
      title: "Idle Warmup",
      conversationId: "cnv_board_task",
      nowMs: BASE_TS,
    });
    board.nodes.push(
      makeVideoNode({
        id: "n_idle_portrait",
        title: "idle-portrait",
        x: 100,
        y: 100,
        w: 480,
        h: 270,
        natural_w: 1280,
        natural_h: 720,
        asset: {
          file_path: filePath,
          mime_type: "video/mp4",
          source_conversation_id: "cnv_other_origin",
          source_message_id: null,
          source_attachment_index: null,
        },
        video: {
          duration_ms: 0,
          muted: false,
          playback_rate: 1,
        },
      })
    );

    const seenStreamTopics: { source: string; type: string }[] = [];
    mockUseTopicImpl = (topic) => {
      const t = topic as { topic?: string; source?: string; type?: string } | null;
      if (t?.topic === "fileStream" && t.source && t.type) {
        seenStreamTopics.push({ source: t.source, type: t.type });
        return {
          value: { status: "ready", url: "comma-file://stream/idle-portrait" },
          loading: false,
        };
      }
      return { value: undefined };
    };

    const savedBoards: WhiteboardDocument[] = [];
    const uploadGroupFile = vi.fn(async () => ({
      path: uploadedPosterPath,
      name: "idle-portrait-poster.png",
      size: posterBlob.size,
    }));
    const fetchGroupFileBlob = vi.fn(async () => null);

    const origCreateElement = document.createElement.bind(document);
    const getContextSpy = vi
      .spyOn(HTMLCanvasElement.prototype, "getContext")
      .mockImplementation((() =>
        makeFakeContext(
          []
        )) as unknown as typeof HTMLCanvasElement.prototype.getContext);
    const toBlobSpy = vi
      .spyOn(HTMLCanvasElement.prototype, "toBlob")
      .mockImplementation((cb: BlobCallback) => cb(posterBlob));

    let warmupVideo: HTMLVideoElement | null = null;
    const pauseSpy = vi.fn();
    const loadSpy = vi.fn();
    const createElSpy = vi.spyOn(document, "createElement").mockImplementation(((
      tagName: string,
      options?: ElementCreationOptions
    ) => {
      const el = origCreateElement(tagName, options);
      if (tagName.toLowerCase() === "video") {
        warmupVideo = el as HTMLVideoElement;
        warmupVideo.play = vi.fn(async () => {});
        warmupVideo.pause = pauseSpy;
        warmupVideo.load = loadSpy;
      }
      return el;
    }) as typeof document.createElement);

    try {
      render(
        <CommaI18nProvider locale="en">
          <CommaAuthContext.Provider value={createFakeAuth()}>
            <DraftSelectionsProvider>
              <WhiteboardPanel
                workspaceId="ws_1"
                groupId="grp_1"
                conversationId="cnv_board_task"
                boardId="wb_idle_warmup"
                whiteboardClient={{
                  getWhiteboard: vi.fn(async () => ({
                    kind: "ok" as const,
                    board,
                    revision: "rev_1",
                  })),
                  putWhiteboard: async (_g, next) => {
                    savedBoards.push(next);
                    return {
                      kind: "ok" as const,
                      board: next,
                      revision: `rev_${savedBoards.length + 1}`,
                    };
                  },
                  pinMessageAttachment: vi.fn(),
                  uploadGroupFile,
                  fetchGroupFileBlob,
                  runImageOp: vi.fn(),
                }}
              />
            </DraftSelectionsProvider>
          </CommaAuthContext.Provider>
        </CommaI18nProvider>
      );

      // Without clicking Play, idle warmup subscribes to fileStream with board's conversationId
      await waitFor(() => expect(warmupVideo).not.toBeNull());
      expect(seenStreamTopics.length).toBeGreaterThan(0);
      const parsedSource = JSON.parse(seenStreamTopics[0]!.source) as {
        source: string;
        group: string;
        path: string;
        task?: string;
      };
      expect(parsedSource).toEqual({
        source: "group-file",
        group: "grp_1",
        path: filePath,
        task: "cnv_board_task",
      });
      expect(fetchGroupFileBlob).not.toHaveBeenCalled();

      // Phase 1: loadedmetadata fires first, updating docSnapshot.nodes & re-rendering React
      const vid = warmupVideo!;
      Object.defineProperty(vid, "readyState", { value: 1, configurable: true });
      Object.defineProperty(vid, "videoWidth", { value: 544, configurable: true });
      Object.defineProperty(vid, "videoHeight", { value: 960, configurable: true });
      Object.defineProperty(vid, "duration", { value: 5.042, configurable: true });
      fireEvent(vid, new Event("loadedmetadata"));

      await waitFor(() => {
        const latest = savedBoards.at(-1)?.nodes[0];
        expect(latest?.natural_w).toBe(544);
        expect(latest?.natural_h).toBe(960);
        expect(latest!.w).toBeLessThan(latest!.h);
        // Equal-area center-preserving resize around (340, 235)
        expect(Math.abs(latest!.x + latest!.w * 0.5 - 340)).toBeLessThanOrEqual(1);
        expect(Math.abs(latest!.y + latest!.h * 0.5 - 235)).toBeLessThanOrEqual(1);
        expect(latest?.video?.duration_ms).toBe(5042);
      });

      // Temp decoder must stay alive across the docSnapshot re-render until loadeddata arrives
      expect(pauseSpy).not.toHaveBeenCalled();
      expect(vid.getAttribute("src")).toBe("comma-file://stream/idle-portrait");
      expect(uploadGroupFile).not.toHaveBeenCalled();

      // Phase 2: loadeddata arrives later -> captures poster, uploads, and THEN disposes temp decoder
      Object.defineProperty(vid, "readyState", { value: 2, configurable: true });
      fireEvent(vid, new Event("loadeddata"));

      await waitFor(() => expect(uploadGroupFile).toHaveBeenCalledTimes(1));
      await waitFor(() => {
        expect(savedBoards.at(-1)?.nodes[0]?.video?.poster_path).toBe(
          uploadedPosterPath
        );
      });
      await waitFor(() => expect(pauseSpy).toHaveBeenCalled());
      expect(vid.getAttribute("src")).toBeNull();
    } finally {
      createElSpy.mockRestore();
      getContextSpy.mockRestore();
      toBlobSpy.mockRestore();
    }
  });

  it("preserves manually resized 16:9 card dimensions (320x180) when 1280x720 placeholder resolves to 1920x1080", async () => {
    mockDesktopViewport();
    const filePath = `/uploads/${"c".repeat(22)}-same-ratio.mp4`;
    const board = createEmptyBoard({
      id: "wb_same_ratio",
      title: "Same Ratio",
      conversationId: "cnv_same_ratio",
      nowMs: BASE_TS,
    });
    board.nodes.push(
      makeVideoNode({
        id: "n_same_ratio",
        title: "same-ratio",
        x: 80,
        y: 90,
        w: 320,
        h: 180,
        natural_w: 1280,
        natural_h: 720,
        asset: {
          file_path: filePath,
          mime_type: "video/mp4",
          source_conversation_id: "cnv_same_ratio",
          source_message_id: null,
          source_attachment_index: null,
        },
        video: {
          duration_ms: 0,
          poster_path: `/uploads/${"d".repeat(22)}-same-ratio-poster.png`,
          muted: false,
          playback_rate: 1,
        },
      })
    );

    mockUseTopicImpl = (topic) => {
      const t = topic as { topic?: string } | null;
      if (t?.topic === "fileStream") {
        return {
          value: { status: "ready", url: "comma-file://stream/same-ratio" },
          loading: false,
        };
      }
      return { value: undefined };
    };

    const savedBoards: WhiteboardDocument[] = [];
    const origCreateElement = document.createElement.bind(document);
    let vidEl: HTMLVideoElement | null = null;
    const createElSpy = vi.spyOn(document, "createElement").mockImplementation(((
      tagName: string,
      options?: ElementCreationOptions
    ) => {
      const el = origCreateElement(tagName, options);
      if (tagName.toLowerCase() === "video") {
        vidEl = el as HTMLVideoElement;
        vidEl.play = vi.fn(async () => {});
        vidEl.pause = vi.fn();
        vidEl.load = vi.fn();
      }
      return el;
    }) as typeof document.createElement);

    try {
      render(
        <CommaI18nProvider locale="en">
          <CommaAuthContext.Provider value={createFakeAuth()}>
            <DraftSelectionsProvider>
              <WhiteboardPanel
                workspaceId="ws_1"
                groupId="grp_1"
                conversationId="cnv_same_ratio"
                boardId="wb_same_ratio"
                whiteboardClient={{
                  getWhiteboard: vi.fn(async () => ({
                    kind: "ok" as const,
                    board,
                    revision: "rev_1",
                  })),
                  putWhiteboard: async (_g, next) => {
                    savedBoards.push(next);
                    return {
                      kind: "ok" as const,
                      board: next,
                      revision: `rev_${savedBoards.length + 1}`,
                    };
                  },
                  pinMessageAttachment: vi.fn(),
                  uploadGroupFile: vi.fn(),
                  fetchGroupFileBlob: vi.fn(async () => null),
                  runImageOp: vi.fn(),
                }}
              />
            </DraftSelectionsProvider>
          </CommaAuthContext.Provider>
        </CommaI18nProvider>
      );

      await waitFor(() => expect(vidEl).not.toBeNull());
      Object.defineProperty(vidEl!, "readyState", { value: 1, configurable: true });
      Object.defineProperty(vidEl!, "videoWidth", { value: 1920, configurable: true });
      Object.defineProperty(vidEl!, "videoHeight", { value: 1080, configurable: true });
      Object.defineProperty(vidEl!, "duration", { value: 7.5, configurable: true });
      fireEvent(vidEl!, new Event("loadedmetadata"));

      await waitFor(() => {
        const latest = savedBoards.at(-1)?.nodes[0];
        expect(latest?.natural_w).toBe(1920);
        expect(latest?.natural_h).toBe(1080);
        expect(latest?.video?.duration_ms).toBe(7500);
        // Same 16:9 ratio: keeps user/grid 320x180 size instead of resetting to 480x270
        expect(latest?.w).toBe(320);
        expect(latest?.h).toBe(180);
        expect(latest?.x).toBe(80);
        expect(latest?.y).toBe(90);
      });
    } finally {
      createElSpy.mockRestore();
    }
  });

  it("releases opening fileStream subscriptions immediately when a video node is deleted before stream resolves", async () => {
    mockDesktopViewport();
    const filePath = `/uploads/${"e".repeat(22)}-opening-del.mp4`;
    const board = createEmptyBoard({
      id: "wb_opening_del",
      title: "Opening Delete",
      conversationId: "cnv_opening_del",
      nowMs: BASE_TS,
    });
    board.nodes.push(
      makeVideoNode({
        id: "n_opening_del",
        title: "opening-del",
        asset: {
          file_path: filePath,
          mime_type: "video/mp4",
          source_conversation_id: "cnv_opening_del",
          source_message_id: null,
          source_attachment_index: null,
        },
        video: {
          duration_ms: 5000,
          poster_path: `/uploads/${"f".repeat(22)}-opening-del-poster.png`,
          muted: false,
          playback_rate: 1,
        },
      })
    );

    let fileStreamCalls = 0;
    mockUseTopicImpl = (topic) => {
      const t = topic as { topic?: string } | null;
      if (t?.topic === "fileStream") {
        fileStreamCalls += 1;
        return { value: undefined, loading: true };
      }
      return { value: undefined };
    };

    const fetchGroupFileBlob = vi.fn(async () => null);
    render(
      <CommaI18nProvider locale="en">
        <CommaAuthContext.Provider value={createFakeAuth()}>
          <DraftSelectionsProvider>
            <WhiteboardPanel
              workspaceId="ws_1"
              groupId="grp_1"
              conversationId="cnv_opening_del"
              boardId="wb_opening_del"
              whiteboardClient={{
                getWhiteboard: vi.fn(async () => ({
                  kind: "ok" as const,
                  board,
                  revision: "rev_1",
                })),
                putWhiteboard: async (_g, next) => ({
                  kind: "ok" as const,
                  board: next,
                  revision: "rev_2",
                }),
                pinMessageAttachment: vi.fn(),
                uploadGroupFile: vi.fn(),
                fetchGroupFileBlob,
                runImageOp: vi.fn(),
              }}
            />
          </DraftSelectionsProvider>
        </CommaAuthContext.Provider>
      </CommaI18nProvider>
    );

    const user = userEvent.setup();
    await screen.findByTestId("whiteboard-item-count");
    await user.click(screen.getByRole("button", { name: "Next item" }));
    await screen.findByTestId("whiteboard-video-toolbar");
    await user.click(screen.getByTestId("whiteboard-video-editor-toggle"));
    await screen.findByTestId("whiteboard-video-editor");

    // Start playing -> enters "opening" fileStream subscription
    const callsBeforePlay = fileStreamCalls;
    await user.click(screen.getByTestId("whiteboard-video-play-toggle"));
    await waitFor(() => expect(fileStreamCalls).toBeGreaterThan(callsBeforePlay));

    // Delete node while still opening -> must clear subscription and never fall back to fetchGroupFileBlob
    const panel = screen.getByTestId("whiteboard-panel");
    panel.focus();
    fireEvent.keyDown(panel, { key: "Delete" });
    await waitFor(() =>
      expect(screen.queryByTestId("whiteboard-video-toolbar")).toBeNull()
    );
    expect(fetchGroupFileBlob).not.toHaveBeenCalled();
  });
});
