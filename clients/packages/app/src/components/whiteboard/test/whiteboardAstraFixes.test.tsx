import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import {
  act,
  cleanup,
  fireEvent,
  render,
  screen,
  waitFor,
  within,
} from "@testing-library/react";
import { CommaI18nProvider } from "@comma/i18n/react";
import { installNativeBridgeMock } from "@comma/test-utils/native-bridge";
import { Toaster, toast } from "@comma/ui/components/toast";
import { CommaAuthContext, type CommaAuthContextValue } from "../../auth-context";
import {
  DraftSelectionsProvider,
  selectionFiles,
  useConversationDraftSelections,
  type ChatDraftSelection,
} from "../../chat/composer/draftSelections";
import { WhiteboardPanel } from "../WhiteboardPanel";
import type { WhiteboardClient } from "../whiteboardApi";
import {
  FULL_CROP,
  MAX_BOARD_NODES,
  createEmptyBoard,
  type WhiteboardDocument,
  type WhiteboardNode,
} from "../engine/schema";
import {
  cloneNode,
  mergeBoards,
  validateBoard,
  stampNodeMutation,
} from "../engine/schema";
import { WhiteboardEngine } from "../engine/fsm";

const BASE_TS = 1_750_000_000_000;

const mockAuth: CommaAuthContextValue = {
  status: "authenticated",
  user: {
    id: "usr_astra",
    email: "lin@example.com",
    name: "Lin",
    avatarUrl: null,
  },
  workspace: {
    id: "ws_1",
    name: "Demo",
    slug: "demo",
  },
  accessToken: "tok_test",
  signIn: vi.fn(),
  signOut: vi.fn(),
  refresh: vi.fn(),
} as unknown as CommaAuthContextValue;

function makeImageNode(
  id: string,
  title: string,
  x: number,
  y: number,
  filePath = `/uploads/aaaaaaaaaaaaaaaaaaaaaa-${id}.png`,
  overrides: Partial<WhiteboardNode> = {}
): WhiteboardNode {
  return {
    id,
    kind: "image",
    title,
    x,
    y,
    w: 200,
    h: 160,
    natural_w: 200,
    natural_h: 160,
    z_index: 1,
    locked: false,
    asset: {
      file_path: filePath,
      mime_type: "image/png",
      source_conversation_id: "cnv_1",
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

function makeVideoNode(
  id: string,
  title: string,
  filePath: string,
  mimeType: string,
  videoOverrides: Partial<NonNullable<WhiteboardNode["video"]>> = {}
): WhiteboardNode {
  return {
    id,
    kind: "video",
    title,
    x: 60,
    y: 60,
    w: 320,
    h: 180,
    natural_w: 1280,
    natural_h: 720,
    z_index: 1,
    locked: false,
    asset: {
      file_path: filePath,
      mime_type: mimeType,
      source_conversation_id: "cnv_1",
      source_message_id: null,
      source_attachment_index: null,
    },
    video: {
      duration_ms: 8000,
      ...videoOverrides,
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
  };
}

function mockCanvasViewport(canvas: HTMLCanvasElement) {
  Object.defineProperty(canvas, "clientWidth", { value: 800, configurable: true });
  Object.defineProperty(canvas, "clientHeight", { value: 600, configurable: true });
  canvas.getBoundingClientRect = () =>
    ({
      left: 0,
      top: 0,
      right: 800,
      bottom: 600,
      width: 800,
      height: 600,
      x: 0,
      y: 0,
      toJSON: () => ({}),
    }) as DOMRect;
}

function createMemoryClient(
  initialNodes: WhiteboardNode[],
  overrides: Partial<WhiteboardClient> = {}
) {
  let currentDoc: WhiteboardDocument = {
    ...createEmptyBoard({
      id: "wb_astra",
      conversationId: "cnv_1",
      title: "Astra Board",
      nowMs: BASE_TS,
    }),
    nodes: initialNodes,
  };
  let rev = 1;
  const savedDocs: WhiteboardDocument[] = [];

  const client: WhiteboardClient = Object.assign(
    {
      getWhiteboard: vi.fn(async () => ({
        kind: "ok" as const,
        board: structuredClone(currentDoc),
        revision: `"rev-${rev}"`,
      })),
      putWhiteboard: vi.fn(async (_cid: string, board: WhiteboardDocument) => {
        rev += 1;
        currentDoc = structuredClone(board);
        savedDocs.push(structuredClone(board));
        return {
          kind: "ok" as const,
          board: structuredClone(board),
          revision: `"rev-${rev}"`,
        };
      }),
      pinMessageAttachment: vi.fn(async () => ({
        path: "/uploads/aaaaaaaaaaaaaaaaaaaaaa-pin.png",
        name: "pin.png",
        size: 16,
      })),
      uploadGroupFile: vi.fn(async (_groupId, file, filename) => ({
        path: `/uploads/bbbbbbbbbbbbbbbbbbbbbb-${filename || "upload.png"}`,
        mime_type: file.type || "image/png",
        size: file.size,
        name: filename || "upload.png",
      })),
      fetchGroupFileBlob: vi.fn(
        async () => new Blob([new Uint8Array([137, 80, 78, 71])], { type: "image/png" })
      ),
      runImageOp: vi.fn(async () => ({
        file_path: "/uploads/cccccccccccccccccccccc-out.png",
        mime_type: "image/png",
        size: 4,
        name: "out.png",
      })),
    },
    overrides
  );

  return { client, savedDocs };
}

function SelectionSpy({
  conversationId,
  onChange,
}: {
  conversationId: string;
  onChange: (items: readonly ChatDraftSelection[]) => void;
}) {
  const { items } = useConversationDraftSelections(conversationId);
  onChange(items);
  return <div data-testid="staged-count">{items.length}</div>;
}

function makeBoard(nodes: WhiteboardNode[]): WhiteboardDocument {
  return {
    ...createEmptyBoard({
      id: "wb_r3_test",
      title: "Test Board",
      conversationId: "conv-1",
      nowMs: 1000,
    }),
    nodes,
  };
}

describe("Astra full-journey P1/P2 fixes", () => {
  beforeEach(() => {
    vi.clearAllMocks();
  });

  afterEach(() => {
    cleanup();
  });

  it("Astra P1-2: window paste does not hijack left Task Chat paste (PNG/HEIC), respects defaultPrevented, and pastes normally when whiteboard panel is focused", async () => {
    const { client } = createMemoryClient([makeImageNode("n1", "Existing", 60, 60)]);

    render(
      <CommaI18nProvider>
        <CommaAuthContext.Provider value={mockAuth}>
          <DraftSelectionsProvider>
            <div style={{ display: "flex", width: 1200, height: 800 }}>
              <article data-testid="left-chat-article">
                <p>Task Chat body text</p>
              </article>
              <div style={{ width: 800, height: 600 }}>
                <WhiteboardPanel
                  workspaceId="ws_1"
                  groupId="grp_1"
                  conversationId="cnv_paste"
                  boardId="wb_paste"
                  isActive
                  whiteboardClient={client}
                />
              </div>
            </div>
          </DraftSelectionsProvider>
        </CommaAuthContext.Provider>
      </CommaI18nProvider>
    );

    const canvas = screen.getByTestId("whiteboard-canvas") as HTMLCanvasElement;
    mockCanvasViewport(canvas);
    await waitFor(() => expect(client.getWhiteboard).toHaveBeenCalledTimes(1));

    // Click left Task Chat body -> focus falls back to document.body
    const leftArticle = screen.getByTestId("left-chat-article");
    fireEvent.pointerDown(leftArticle);
    fireEvent.click(leftArticle);
    if (document.activeElement instanceof HTMLElement) {
      document.activeElement.blur();
    }
    expect(document.activeElement).toBe(document.body);

    // 1. Paste PNG while left Task Chat body is active -> must NOT be prevented or uploaded
    const pngFile = new File([new Uint8Array([137, 80, 78, 71])], "shot.png", {
      type: "image/png",
    });
    const heicFile = new File([new Uint8Array([0, 0, 0, 24])], "photo.heic", {
      type: "image/heic",
    });
    for (const file of [pngFile, heicFile]) {
      const pasteEvent = new Event("paste", {
        bubbles: true,
        cancelable: true,
      }) as ClipboardEvent;
      Object.defineProperty(pasteEvent, "clipboardData", {
        value: { files: [file], items: [] },
      });
      window.dispatchEvent(pasteEvent);
      expect(pasteEvent.defaultPrevented).toBe(false);
    }
    expect(client.uploadGroupFile).not.toHaveBeenCalled();

    // 2. Focus whiteboard panel -> pre-prevented paste event is respected
    fireEvent.pointerDown(canvas, { clientX: 120, clientY: 120, button: 0 });
    fireEvent.pointerUp(canvas, { clientX: 120, clientY: 120, button: 0 });
    const panel = screen.getByTestId("whiteboard-panel");
    expect(panel.contains(document.activeElement)).toBe(true);

    const preventedPaste = new Event("paste", {
      bubbles: true,
      cancelable: true,
    }) as ClipboardEvent;
    Object.defineProperty(preventedPaste, "clipboardData", {
      value: { files: [pngFile], items: [] },
    });
    preventedPaste.preventDefault();
    window.dispatchEvent(preventedPaste);
    expect(client.uploadGroupFile).not.toHaveBeenCalled();

    // 3. Normal paste while whiteboard panel is focused -> prevented and uploaded into board
    const origCreateImageBitmap = globalThis.createImageBitmap;
    vi.stubGlobal("createImageBitmap", async () => ({
      width: 200,
      height: 160,
      close: () => {},
    }));
    try {
      const validPaste = new Event("paste", {
        bubbles: true,
        cancelable: true,
      }) as ClipboardEvent;
      Object.defineProperty(validPaste, "clipboardData", {
        value: { files: [pngFile], items: [] },
      });
      window.dispatchEvent(validPaste);
      expect(validPaste.defaultPrevented).toBe(true);
      await waitFor(() => {
        expect(client.uploadGroupFile).toHaveBeenCalledTimes(1);
      });
    } finally {
      if (origCreateImageBitmap) {
        vi.stubGlobal("createImageBitmap", origCreateImageBitmap);
      } else {
        vi.unstubAllGlobals();
      }
    }
  });

  it("Astra P1-4: enforces 2000-node atomic cap in FSM and blocks AI edits (single & split_layers) with zero uploads/requests/writes", async () => {
    // 1. Direct FSM atomic capacity checks at MAX_BOARD_NODES
    const fullNodes: WhiteboardNode[] = Array.from(
      { length: MAX_BOARD_NODES },
      (_, i) =>
        makeImageNode(
          `n_${i}`,
          `Card ${i}`,
          (i % 40) * 220,
          Math.floor(i / 40) * 180,
          `/uploads/aaaaaaaaaaaaaaaaaaaaaa-${i}.png`,
          {
            z_index: i + 1,
            crop: i === 0 ? { u0: 0.1, v0: 0.1, u1: 0.9, v1: 0.9 } : { ...FULL_CROP },
          }
        )
    );
    const engine = new WhiteboardEngine(
      {
        ...createEmptyBoard({
          id: "wb_cap",
          conversationId: "cnv_1",
          title: "Cap",
          nowMs: BASE_TS,
        }),
        nodes: fullNodes,
      },
      {}
    );
    expect(engine.addNode(makeImageNode("n_extra", "Extra", 0, 0), BASE_TS + 1)).toBe(
      false
    );
    expect(engine.addNodes([makeImageNode("n_b1", "B1", 0, 0)], BASE_TS + 2)).toBe(
      false
    );
    engine.selectNodes(["n_0"]);
    expect(engine.duplicateSelected(BASE_TS + 3)).toEqual([]);
    expect(engine.getDocument().nodes).toHaveLength(MAX_BOARD_NODES);

    // 2. UI check: 1999-node board blocks split_layers (needs 2 slots -> 2001 > 2000) with zero uploads/AI calls/saves
    const nodes1999 = fullNodes.slice(0, MAX_BOARD_NODES - 1);
    const { client: client1999, savedDocs: saves1999 } = createMemoryClient(nodes1999);
    render(
      <CommaI18nProvider>
        <CommaAuthContext.Provider value={mockAuth}>
          <DraftSelectionsProvider>
            <div style={{ width: 800, height: 600 }}>
              <WhiteboardPanel
                workspaceId="ws_1"
                groupId="grp_1"
                conversationId="cnv_cap"
                boardId="wb_cap_1999"
                isActive
                whiteboardClient={client1999}
              />
            </div>
          </DraftSelectionsProvider>
        </CommaAuthContext.Provider>
      </CommaI18nProvider>
    );
    const canvas1999 = screen.getByTestId("whiteboard-canvas") as HTMLCanvasElement;
    mockCanvasViewport(canvas1999);
    await waitFor(() => expect(client1999.getWhiteboard).toHaveBeenCalledTimes(1));

    // Select n_0 (which has non-full crop at 0,0) and trigger split_layers via context menu
    fireEvent.pointerDown(canvas1999, { clientX: 50, clientY: 50, button: 0 });
    fireEvent.pointerUp(canvas1999, { clientX: 50, clientY: 50, button: 0 });
    await screen.findByTestId("whiteboard-action-remove-bg");

    fireEvent.contextMenu(canvas1999, { clientX: 50, clientY: 50 });
    const menu1999 = await screen.findByTestId("whiteboard-card-context-menu");
    const splitItem = within(menu1999).getByText("Split layers");
    fireEvent.pointerDown(splitItem);
    fireEvent.click(splitItem);

    await Promise.resolve();
    expect(client1999.uploadGroupFile).not.toHaveBeenCalled();
    expect(client1999.runImageOp).not.toHaveBeenCalled();
    expect(saves1999).toHaveLength(0);
    cleanup();

    // 3. UI check: 2000-node full board blocks single-card remove_bg (needs 1 slot) with zero uploads/AI calls/saves
    const { client: client2000, savedDocs: saves2000 } = createMemoryClient(fullNodes);
    render(
      <CommaI18nProvider>
        <CommaAuthContext.Provider value={mockAuth}>
          <DraftSelectionsProvider>
            <div style={{ width: 800, height: 600 }}>
              <WhiteboardPanel
                workspaceId="ws_1"
                groupId="grp_1"
                conversationId="cnv_cap2"
                boardId="wb_cap_2000"
                isActive
                whiteboardClient={client2000}
              />
            </div>
          </DraftSelectionsProvider>
        </CommaAuthContext.Provider>
      </CommaI18nProvider>
    );
    const canvas2000 = screen.getByTestId("whiteboard-canvas") as HTMLCanvasElement;
    mockCanvasViewport(canvas2000);
    await waitFor(() => expect(client2000.getWhiteboard).toHaveBeenCalledTimes(1));

    fireEvent.pointerDown(canvas2000, { clientX: 50, clientY: 50, button: 0 });
    fireEvent.pointerUp(canvas2000, { clientX: 50, clientY: 50, button: 0 });
    const removeBgBtn = await screen.findByTestId("whiteboard-action-remove-bg");
    fireEvent.click(removeBgBtn);

    await Promise.resolve();
    expect(client2000.uploadGroupFile).not.toHaveBeenCalled();
    expect(client2000.runImageOp).not.toHaveBeenCalled();
    expect(saves2000).toHaveLength(0);
  });

  it("Astra P1-5: sending video to chat attaches real video/* file for unedited MOV without poster, video with poster (thumbnail only), and trimmed exported video", async () => {
    const movBytes = new Uint8Array([0, 0, 0, 20, 102, 116, 121, 112, 113, 116]);
    const mp4Bytes = new Uint8Array([0, 0, 0, 24, 102, 116, 121, 112, 109, 112, 52]);
    const exportedBytes = new Uint8Array([
      0, 0, 0, 28, 102, 116, 121, 112, 105, 115, 111, 109,
    ]);
    const posterBytes = new Uint8Array([137, 80, 78, 71, 13, 10, 26, 10]);

    const cases: Array<{
      name: string;
      node: WhiteboardNode;
      expectedMime: string;
      expectedExt: string;
      expectedBytes: Uint8Array;
      expectExportCalled: boolean;
    }> = [
      {
        name: "unedited MOV without poster",
        node: makeVideoNode(
          "v1",
          "Camera Clip",
          "/uploads/aaaaaaaaaaaaaaaaaaaaaa-clip.mov",
          "video/quicktime"
        ),
        expectedMime: "video/quicktime",
        expectedExt: ".mov",
        expectedBytes: movBytes,
        expectExportCalled: false,
      },
      {
        name: "unedited MP4 with poster",
        node: makeVideoNode(
          "v2",
          "Hero Video",
          "/uploads/aaaaaaaaaaaaaaaaaaaaaa-hero.mp4",
          "video/mp4",
          {
            poster_path: "/uploads/aaaaaaaaaaaaaaaaaaaaaa-poster.png",
          }
        ),
        expectedMime: "video/mp4",
        expectedExt: ".mp4",
        expectedBytes: mp4Bytes,
        expectExportCalled: false,
      },
      {
        name: "trimmed edited video",
        node: makeVideoNode(
          "v3",
          "Trimmed Cut",
          "/uploads/aaaaaaaaaaaaaaaaaaaaaa-raw.mp4",
          "video/mp4",
          {
            trim_start_ms: 1000,
            trim_end_ms: 4000,
          }
        ),
        expectedMime: "video/mp4",
        expectedExt: ".mp4",
        expectedBytes: exportedBytes,
        expectExportCalled: true,
      },
    ];

    const origCreateImageBitmap = globalThis.createImageBitmap;
    vi.stubGlobal("createImageBitmap", async () => ({
      width: 64,
      height: 64,
      close: () => {},
    }));
    try {
      for (const tc of cases) {
        let latestSelections: readonly ChatDraftSelection[] = [];
        const exportVideo = vi.fn(async () => ({
          file_path: "/uploads/eeeeeeeeeeeeeeeeeeeeee-exported.mp4",
          mime_type: "video/mp4",
          duration_ms: 3000,
          size: exportedBytes.byteLength,
          name: "exported.mp4",
        }));
        const fetchGroupFileBlob = vi.fn(async (_groupId: string, path: string) => {
          if (path.endsWith(".mov"))
            return new Blob([movBytes], { type: "video/quicktime" });
          if (path.endsWith("exported.mp4"))
            return new Blob([exportedBytes], { type: "video/mp4" });
          if (path.endsWith(".mp4")) return new Blob([mp4Bytes], { type: "video/mp4" });
          if (path.endsWith("poster.png"))
            return new Blob([posterBytes], { type: "image/png" });
          return null;
        });
        const { client } = createMemoryClient([tc.node], {
          exportVideo,
          fetchGroupFileBlob,
        });

        render(
          <CommaI18nProvider>
            <CommaAuthContext.Provider value={mockAuth}>
              <DraftSelectionsProvider>
                <SelectionSpy
                  conversationId={`cnv_${tc.node.id}`}
                  onChange={(items) => {
                    latestSelections = items;
                  }}
                />
                <div style={{ width: 800, height: 600 }}>
                  <WhiteboardPanel
                    workspaceId="ws_1"
                    groupId="grp_1"
                    conversationId={`cnv_${tc.node.id}`}
                    boardId={`wb_${tc.node.id}`}
                    isActive
                    whiteboardClient={client}
                  />
                </div>
              </DraftSelectionsProvider>
            </CommaAuthContext.Provider>
          </CommaI18nProvider>
        );

        const canvas = screen.getByTestId("whiteboard-canvas") as HTMLCanvasElement;
        mockCanvasViewport(canvas);
        await waitFor(() => expect(client.getWhiteboard).toHaveBeenCalledTimes(1));

        // Select video card and click Send to Chat
        fireEvent.pointerDown(canvas, { clientX: 120, clientY: 120, button: 0 });
        fireEvent.pointerUp(canvas, { clientX: 120, clientY: 120, button: 0 });
        const sendBtn = await screen.findByTestId("whiteboard-action-send-to-chat");
        fireEvent.click(sendBtn);

        await waitFor(() => {
          expect(screen.getByTestId("staged-count").textContent).toBe("1");
        });

        if (tc.expectExportCalled) {
          expect(exportVideo).toHaveBeenCalledTimes(1);
        }
        const files = selectionFiles(latestSelections);
        expect(files, tc.name).toHaveLength(1);
        expect(files[0]!.type, tc.name).toBe(tc.expectedMime);
        expect(files[0]!.name.endsWith(tc.expectedExt), tc.name).toBe(true);
        expect(Array.from(files[0]!.bytes), tc.name).toEqual(
          Array.from(tc.expectedBytes)
        );
        // Video selections must NEVER attach the PNG poster as `picture`
        expect(latestSelections[0]!.picture, tc.name).toBeUndefined();
        cleanup();
      }
    } finally {
      if (origCreateImageBitmap) {
        vi.stubGlobal("createImageBitmap", origCreateImageBitmap);
      } else {
        vi.unstubAllGlobals();
      }
    }
  });

  it("Astra P2-4: Guest writable board hides Retry button in both failed toast and card context menu", async () => {
    const parent = makeImageNode("n_parent", "Source", 60, 60);
    const failed = makeImageNode("n_failed", "Source · Remove bg", 320, 60, "", {
      z_index: 2,
      lineage: {
        parent_node_id: "n_parent",
        source_task_id: "cnv_guest",
        action: "remove_bg",
        prompt: null,
      },
      pending_task: {
        task_id: "wb-op-guest-1",
        action: "remove_bg",
        status: "failed",
        prompt: null,
        error: "Generation failed",
      },
    });
    const { client } = createMemoryClient([parent, failed]);

    render(
      <CommaI18nProvider>
        <CommaAuthContext.Provider value={mockAuth}>
          <DraftSelectionsProvider>
            <div style={{ width: 800, height: 600 }}>
              <WhiteboardPanel
                workspaceId="ws_1"
                groupId="grp_1"
                conversationId="cnv_guest"
                boardId="wb_guest"
                isActive
                isGuest
                whiteboardClient={client}
              />
            </div>
          </DraftSelectionsProvider>
        </CommaAuthContext.Provider>
      </CommaI18nProvider>
    );

    const canvas = screen.getByTestId("whiteboard-canvas") as HTMLCanvasElement;
    mockCanvasViewport(canvas);
    await waitFor(() => expect(client.getWhiteboard).toHaveBeenCalledTimes(1));

    // Select the failed card -> failed toast appears, but Retry is hidden for Guest
    fireEvent.pointerDown(canvas, { clientX: 380, clientY: 120, button: 0 });
    fireEvent.pointerUp(canvas, { clientX: 380, clientY: 120, button: 0 });

    const failedToast = await screen.findByTestId("whiteboard-failed-toast");
    expect(within(failedToast).queryByRole("button", { name: "Retry" })).toBeNull();

    // Right-click failed card -> context menu has Delete but NO Retry
    fireEvent.contextMenu(canvas, { clientX: 380, clientY: 120 });
    const menu = await screen.findByTestId("whiteboard-card-context-menu");
    expect(within(menu).queryByText("Retry")).toBeNull();
    expect(within(menu).getByText("Delete")).toBeTruthy();
  });

  it("Astra P2-5: image fetch failure or cropped image decode failure does not stage a 0-file empty pill", async () => {
    for (const crop of [{ ...FULL_CROP }, { u0: 0.1, v0: 0.1, u1: 0.8, v1: 0.8 }]) {
      let latestSelections: readonly ChatDraftSelection[] = [];
      const fetchGroupFileBlob = vi.fn(async () => null);
      const { client } = createMemoryClient(
        [
          makeImageNode(
            "n_missing",
            "Missing Bytes",
            60,
            60,
            "/uploads/aaaaaaaaaaaaaaaaaaaaaa-missing.png",
            { crop }
          ),
        ],
        { fetchGroupFileBlob }
      );

      render(
        <CommaI18nProvider>
          <CommaAuthContext.Provider value={mockAuth}>
            <DraftSelectionsProvider>
              <SelectionSpy
                conversationId="cnv_missing"
                onChange={(items) => {
                  latestSelections = items;
                }}
              />
              <div style={{ width: 800, height: 600 }}>
                <WhiteboardPanel
                  workspaceId="ws_1"
                  groupId="grp_1"
                  conversationId="cnv_missing"
                  boardId="wb_missing"
                  isActive
                  whiteboardClient={client}
                />
              </div>
            </DraftSelectionsProvider>
          </CommaAuthContext.Provider>
        </CommaI18nProvider>
      );

      const canvas = screen.getByTestId("whiteboard-canvas") as HTMLCanvasElement;
      mockCanvasViewport(canvas);
      await waitFor(() => expect(client.getWhiteboard).toHaveBeenCalledTimes(1));

      fireEvent.pointerDown(canvas, { clientX: 120, clientY: 120, button: 0 });
      fireEvent.pointerUp(canvas, { clientX: 120, clientY: 120, button: 0 });
      const sendBtn = await screen.findByTestId("whiteboard-action-send-to-chat");
      fireEvent.click(sendBtn);

      await waitFor(() => {
        expect(fetchGroupFileBlob).toHaveBeenCalled();
      });
      await Promise.resolve();
      expect(latestSelections).toHaveLength(0);
      expect(screen.getByTestId("staged-count").textContent).toBe("0");
      cleanup();
    }
  });

  it("Astra R2 P1-A: reserves split_layers extra slot while running to block concurrent Remove BG at 1998 cards, saves 2000 cards on completion, and releases slot on failure", async () => {
    const origCreateImageBitmap = globalThis.createImageBitmap;
    vi.stubGlobal(
      "createImageBitmap",
      vi.fn(async () => ({ width: 200, height: 150, close: vi.fn() }))
    );
    try {
      // Part 1: 1,998 cards -> start split_layers (in-flight) -> concurrent Remove BG blocked -> completion yields 2,000 cards (fg + bg)
      const src = makeImageNode("n_src", "Hero", 60, 60);
      const fillers: WhiteboardNode[] = [];
      for (let i = 1; i < MAX_BOARD_NODES - 2; i += 1) {
        fillers.push(
          makeImageNode(
            `n_r2_fill_${i}`,
            `Filler ${i}`,
            400 + (i % 20) * 20,
            400 + Math.floor(i / 20) * 20,
            `/uploads/bbbbbbbbbbbbbbbbbbbbbb-r2-${i}.png`,
            { z_index: i + 1 }
          )
        );
      }
      expect(1 + fillers.length).toBe(MAX_BOARD_NODES - 2); // 1,998

      let resolveSplitLayers!: (value: {
        file_path: string;
        mime_type: string;
        name: string;
        size: number;
        action?: "split_layers";
        layers?: Array<{
          file_path: string;
          mime_type: string;
          name: string;
          size: number;
          label?: string;
        }>;
      }) => void;
      const calledActions: string[] = [];
      const runImageOp = vi.fn((_ws: string, _bid: string, req: { action: string }) => {
        calledActions.push(req.action);
        return new Promise<{
          file_path: string;
          mime_type: string;
          name: string;
          size: number;
          action?: "split_layers";
          layers?: Array<{
            file_path: string;
            mime_type: string;
            name: string;
            size: number;
            label?: string;
          }>;
        }>((resolve) => {
          resolveSplitLayers = resolve;
        });
      });

      const { client, savedDocs } = createMemoryClient([src, ...fillers], {
        runImageOp,
      });

      const view1 = render(
        <CommaI18nProvider locale="en">
          <CommaAuthContext.Provider value={mockAuth}>
            <DraftSelectionsProvider>
              <div style={{ width: 800, height: 600 }}>
                <WhiteboardPanel
                  workspaceId="ws_1"
                  groupId="grp_1"
                  conversationId="cnv_r2_1"
                  boardId="wb_r2_1"
                  isActive
                  whiteboardClient={client}
                />
              </div>
            </DraftSelectionsProvider>
          </CommaAuthContext.Provider>
        </CommaI18nProvider>
      );

      const canvas1 = screen.getByTestId("whiteboard-canvas") as HTMLCanvasElement;
      mockCanvasViewport(canvas1);
      await waitFor(() => expect(client.getWhiteboard).toHaveBeenCalledTimes(1));

      // Select source card and start Split layers (1,998 -> 1,999 + 1 reserved = 2,000)
      fireEvent.pointerDown(canvas1, { clientX: 120, clientY: 120, button: 0 });
      fireEvent.pointerUp(canvas1, { clientX: 120, clientY: 120, button: 0 });
      fireEvent.click(await screen.findByTestId("whiteboard-action-more"));
      fireEvent.click(await screen.findByText(/Split layers/i));

      await waitFor(() => expect(runImageOp).toHaveBeenCalledTimes(1));
      expect(calledActions).toEqual(["split_layers"]);

      // While split_layers is still running, re-select source card and click Remove BG -> must be blocked!
      fireEvent.pointerDown(canvas1, { clientX: 120, clientY: 120, button: 0 });
      fireEvent.pointerUp(canvas1, { clientX: 120, clientY: 120, button: 0 });
      const removeBgBtn = await screen.findByTestId("whiteboard-action-remove-bg");
      fireEvent.click(removeBgBtn);
      await act(async () => {
        await Promise.resolve();
      });

      expect(calledActions).toEqual(["split_layers"]);
      expect(runImageOp).toHaveBeenCalledTimes(1);

      // Resolve split_layers with foreground + background outputs -> final saved doc has exactly 2,000 cards with both layers
      await act(async () => {
        resolveSplitLayers({
          file_path: "/uploads/cccccccccccccccccccccc-fg.png",
          mime_type: "image/png",
          name: "fg.png",
          size: 16,
          action: "split_layers" as const,
          layers: [
            {
              file_path: "/uploads/cccccccccccccccccccccc-fg.png",
              mime_type: "image/png",
              name: "fg.png",
              size: 16,
              label: "Foreground",
            },
            {
              file_path: "/uploads/dddddddddddddddddddddd-bg.png",
              mime_type: "image/png",
              name: "bg.png",
              size: 16,
              label: "Background",
            },
          ],
        });
      });

      await waitFor(() => {
        const latest = savedDocs.at(-1);
        expect(latest?.nodes).toHaveLength(MAX_BOARD_NODES);
        const paths = new Set(latest?.nodes.map((n) => n.asset.file_path));
        expect(paths.has("/uploads/cccccccccccccccccccccc-fg.png")).toBe(true);
        expect(paths.has("/uploads/dddddddddddddddddddddd-bg.png")).toBe(true);
      });
      for (const doc of savedDocs) {
        expect(doc.nodes.length).toBeLessThanOrEqual(MAX_BOARD_NODES);
      }
      view1.unmount();

      // Part 2: split_layers failure releases its reserved extra slot (1,999 nodes, 0 reserved) -> allows Retry or 1 single-image edit
      let failAttempt = 0;
      const actionsPart2: string[] = [];
      const runImageOpPart2 = vi.fn(
        async (_ws: string, _bid: string, req: { action: string }) => {
          actionsPart2.push(req.action);
          failAttempt += 1;
          if (failAttempt === 1) {
            throw new Error("Simulated split_layers failure");
          }
          return {
            file_path: "/uploads/eeeeeeeeeeeeeeeeeeeeee-ok.png",
            mime_type: "image/png",
            name: "ok.png",
            size: 16,
          };
        }
      );

      const { client: client2, savedDocs: savedDocs2 } = createMemoryClient(
        [src, ...fillers],
        { runImageOp: runImageOpPart2 }
      );

      render(
        <CommaI18nProvider locale="en">
          <CommaAuthContext.Provider value={mockAuth}>
            <DraftSelectionsProvider>
              <div style={{ width: 800, height: 600 }}>
                <WhiteboardPanel
                  workspaceId="ws_1"
                  groupId="grp_1"
                  conversationId="cnv_r2_2"
                  boardId="wb_r2_2"
                  isActive
                  whiteboardClient={client2}
                />
              </div>
            </DraftSelectionsProvider>
          </CommaAuthContext.Provider>
        </CommaI18nProvider>
      );

      const canvas2 = screen.getByTestId("whiteboard-canvas") as HTMLCanvasElement;
      mockCanvasViewport(canvas2);
      await waitFor(() => expect(client2.getWhiteboard).toHaveBeenCalledTimes(1));

      // Start split_layers -> fails -> placeholder becomes status: "failed" (1,999 nodes, reservedExtra = 0)
      fireEvent.pointerDown(canvas2, { clientX: 120, clientY: 120, button: 0 });
      fireEvent.pointerUp(canvas2, { clientX: 120, clientY: 120, button: 0 });
      fireEvent.click(await screen.findByTestId("whiteboard-action-more"));
      fireEvent.click(await screen.findByText(/Split layers/i));

      await waitFor(() => {
        const latest = savedDocs2.at(-1);
        expect(latest?.nodes).toHaveLength(MAX_BOARD_NODES - 1);
        expect(
          latest?.nodes.some(
            (n) =>
              n.pending_task?.action === "split_layers" &&
              n.pending_task.status === "failed"
          )
        ).toBe(true);
      });

      // Now reserved slot is released -> single-image Remove BG on source card succeeds and reaches 2,000 cards
      fireEvent.pointerDown(canvas2, { clientX: 120, clientY: 120, button: 0 });
      fireEvent.pointerUp(canvas2, { clientX: 120, clientY: 120, button: 0 });
      fireEvent.click(await screen.findByTestId("whiteboard-action-remove-bg"));

      await waitFor(() => {
        expect(actionsPart2).toEqual(["split_layers", "remove_bg"]);
        expect(savedDocs2.at(-1)?.nodes).toHaveLength(MAX_BOARD_NODES);
      });
    } finally {
      vi.stubGlobal("createImageBitmap", origCreateImageBitmap);
    }
  });
  it("Astra R3 P1-1: fails split_layers placeholder atomically instead of dropping bg when remote merge fills board to 2,000", () => {
    const initialNodes: WhiteboardNode[] = Array.from(
      { length: MAX_BOARD_NODES - 2 },
      (_, idx) =>
        makeImageNode(`n-${idx + 1}`, `Card ${idx + 1}`, 40 + (idx % 10) * 10, 40)
    );
    const engine = new WhiteboardEngine(makeBoard(initialNodes));

    const placeholder: WhiteboardNode = {
      ...makeImageNode("n-split-ph", "Split", 400, 40),
      pending_task: {
        task_id: "wb-op-split-r3",
        action: "split_layers",
        status: "running",
        prompt: null,
        error: null,
      },
    };
    expect(engine.addNode(placeholder, 1000, true)).toBe(true);
    expect(engine.getDocument().nodes).toHaveLength(MAX_BOARD_NODES - 1);
    expect(engine.getReservedExtraSlots()).toBe(1);

    // Remote collaborator merges +1 card while split_layers is in flight -> board reaches 2,000 nodes
    const remoteDoc = makeBoard([
      ...engine.getDocument().nodes.map((n) => cloneNode(n)),
      makeImageNode("n-remote-fill", "Remote Fill", 800, 40),
    ]);
    engine.replaceDocument(remoteDoc);
    expect(engine.getDocument().nodes).toHaveLength(MAX_BOARD_NODES);

    // split_layers resolves with fg + bg: completePlaceholderNode MUST refuse atomically
    const bgSibling = makeImageNode("n-split-bg", "Split (2)", 600, 40);
    const ok = engine.completePlaceholderNode(
      "n-split-ph",
      (node) => ({
        ...node,
        title: "Foreground",
        asset: { ...node.asset, file_path: "/uploads/fg-r3.png" },
        pending_task: null,
      }),
      [bgSibling],
      2000
    );
    expect(ok).toBe(false);
    expect(engine.getDocument().nodes).toHaveLength(MAX_BOARD_NODES);
    const phAfter = engine.getDocument().nodes.find((n) => n.id === "n-split-ph");
    expect(phAfter?.pending_task?.status).toBe("running");
    expect(phAfter?.asset.file_path).not.toBe("/uploads/fg-r3.png");
    expect(engine.getDocument().nodes.some((n) => n.id === "n-split-bg")).toBe(false);

    // Marking the placeholder failed releases the reserved extra slot without exceeding 2,000
    engine.updateNode(
      "n-split-ph",
      (node) => ({
        ...node,
        pending_task: node.pending_task
          ? { ...node.pending_task, status: "failed", error: "Board full" }
          : null,
      }),
      2001,
      false
    );
    expect(engine.getReservedExtraSlots()).toBe(0);
    expect(engine.getDocument().nodes).toHaveLength(MAX_BOARD_NODES);
    expect(
      engine.getDocument().nodes.find((n) => n.id === "n-split-ph")?.pending_task
        ?.status
    ).toBe("failed");
  });

  it("Astra R3 P1-3: Undo -> Redo after split_layers completion reverts and restores both fg and bg without resurrecting a running placeholder", () => {
    const initialNodes: WhiteboardNode[] = [
      makeImageNode("n-src", "Source", 40, 40),
      makeImageNode("n-other", "Other", 300, 40),
    ];
    const engine = new WhiteboardEngine(makeBoard(initialNodes));

    const placeholder: WhiteboardNode = {
      ...makeImageNode("n-split-fg", "Split", 560, 40),
      pending_task: {
        task_id: "wb-op-split-undo",
        action: "split_layers",
        status: "running",
        prompt: null,
        error: null,
      },
    };
    expect(engine.addNode(placeholder, 1000, true)).toBe(true);
    expect(engine.getReservedExtraSlots()).toBe(1);

    const bgSibling: WhiteboardNode = {
      ...makeImageNode("n-split-bg", "Background", 820, 40),
      asset: {
        ...makeImageNode("n-split-bg", "Background", 820, 40).asset,
        file_path: "/uploads/r3-bg.png",
      },
      pending_task: null,
    };
    const completed = engine.completePlaceholderNode(
      "n-split-fg",
      (node) => ({
        ...node,
        title: "Foreground",
        asset: { ...node.asset, file_path: "/uploads/r3-fg.png" },
        pending_task: null,
      }),
      [bgSibling],
      2000
    );
    expect(completed).toBe(true);
    expect(engine.getDocument().nodes).toHaveLength(4);
    expect(engine.getReservedExtraSlots()).toBe(0);

    // Undo must atomically revert both fg and bg back to 2 nodes with 0 reserved slots
    expect(engine.undo(2100)).toBe(true);
    expect(engine.getDocument().nodes).toHaveLength(2);
    expect(engine.getDocument().nodes.some((n) => n.id === "n-split-fg")).toBe(false);
    expect(engine.getDocument().nodes.some((n) => n.id === "n-split-bg")).toBe(false);
    expect(engine.getReservedExtraSlots()).toBe(0);

    // Redo must atomically restore completed fg + bg with pending_task === null and real title
    expect(engine.redo(2200)).toBe(true);
    expect(engine.getDocument().nodes).toHaveLength(4);
    expect(engine.getReservedExtraSlots()).toBe(0);
    const fgAfter = engine.getDocument().nodes.find((n) => n.id === "n-split-fg");
    const bgAfter = engine.getDocument().nodes.find((n) => n.id === "n-split-bg");
    expect(fgAfter?.title).toBe("Foreground");
    expect(fgAfter?.asset.file_path).toBe("/uploads/r3-fg.png");
    expect(fgAfter?.pending_task).toBeNull();
    expect(bgAfter?.title).toBe("Background");
    expect(bgAfter?.asset.file_path).toBe("/uploads/r3-bg.png");
    expect(bgAfter?.pending_task).toBeNull();
  });

  it("Astra R3 P2-4: preserves source_file_path and pending_task.source_cropped through parse, clone, 3-way merge, and serialization", () => {
    const rawDoc = {
      ...makeBoard([
        {
          ...makeImageNode("n-cropped", "Cropped Edit", 60, 60),
          source_file_path: "/uploads/orig-cropped-input.png",
          pending_task: {
            task_id: "wb-op-crop-1",
            action: "quick_edit" as const,
            status: "running" as const,
            prompt: "make brighter",
            error: null,
            source_cropped: true,
          },
          hlc: "0000000001000-0001-peerA",
          field_hlcs: {
            source_file_path: "0000000001000-0001-peerA",
            pending_task: "0000000001000-0001-peerA",
          },
        },
      ]),
    };

    const parsed = validateBoard(rawDoc);
    expect(parsed.ok).toBe(true);
    if (!parsed.ok) throw new Error(parsed.error);
    const parsedNode = parsed.board.nodes[0]!;
    expect(parsedNode.source_file_path).toBe("/uploads/orig-cropped-input.png");
    expect(parsedNode.pending_task?.source_cropped).toBe(true);

    const cloned = cloneNode(parsedNode);
    expect(cloned.source_file_path).toBe("/uploads/orig-cropped-input.png");
    expect(cloned.pending_task?.source_cropped).toBe(true);

    // 3-way merge where local moves x while remote updates title -> both fields survive intact
    const localDoc = makeBoard([
      stampNodeMutation(
        parsedNode,
        { ...cloneNode(parsedNode), x: 240, updated_at_ms: 2000 },
        "0000000002000-0001-peerLocal"
      ),
    ]);
    const remoteDoc = makeBoard([
      stampNodeMutation(
        parsedNode,
        { ...cloneNode(parsedNode), title: "Renamed Remotely", updated_at_ms: 2100 },
        "0000000002100-0001-peerRemote"
      ),
    ]);
    const merged = mergeBoards(parsed.board, localDoc, remoteDoc);
    const serialized = JSON.parse(JSON.stringify(merged)) as WhiteboardDocument;
    const roundTripped = validateBoard(serialized);
    expect(roundTripped.ok).toBe(true);
    if (!roundTripped.ok) throw new Error(roundTripped.error);
    const finalNode = roundTripped.board.nodes[0]!;
    expect(finalNode.x).toBe(240);
    expect(finalNode.title).toBe("Renamed Remotely");
    expect(finalNode.source_file_path).toBe("/uploads/orig-cropped-input.png");
    expect(finalNode.pending_task?.source_cropped).toBe(true);
  });

  it("routes hovered media paste to whiteboard even when left composer is focused, without hijacking plain text", async () => {
    const { client } = createMemoryClient([]);
    const leftPasteSpy = vi.fn();

    render(
      <CommaI18nProvider>
        <CommaAuthContext.Provider value={mockAuth}>
          <DraftSelectionsProvider>
            <div style={{ display: "flex", width: 1200, height: 800 }}>
              <textarea
                aria-label="Left chat composer"
                data-testid="left-chat-composer"
                onPaste={leftPasteSpy}
              />
              <div data-testid="floating-router-window">
                <textarea
                  aria-label="Floating router input"
                  data-testid="floating-router-input"
                />
              </div>
              <div style={{ width: 800, height: 600 }}>
                <WhiteboardPanel
                  workspaceId="ws_1"
                  groupId="grp_1"
                  conversationId="cnv_hover_paste"
                  boardId="wb_hover_paste"
                  isActive
                  whiteboardClient={client}
                />
              </div>
            </div>
          </DraftSelectionsProvider>
        </CommaAuthContext.Provider>
      </CommaI18nProvider>
    );

    const panel = screen.getByTestId("whiteboard-panel");
    const canvas = screen.getByTestId("whiteboard-canvas") as HTMLCanvasElement;
    mockCanvasViewport(canvas);
    await waitFor(() => expect(panel).toHaveAttribute("data-board-ready", "true"));
    expect(screen.queryByTestId("whiteboard-empty-state")).toBeNull();

    const leftComposer = screen.getByTestId(
      "left-chat-composer"
    ) as HTMLTextAreaElement;
    leftComposer.focus();
    expect(document.activeElement).toBe(leftComposer);

    // Move pointer into right whiteboard panel while left composer stays focused
    fireEvent.pointerEnter(panel);

    // 1. Plain text paste must NOT be hijacked by whiteboard
    const textPaste = new Event("paste", {
      bubbles: true,
      cancelable: true,
    }) as ClipboardEvent;
    Object.defineProperty(textPaste, "clipboardData", {
      value: {
        files: [],
        items: [{ kind: "string", type: "text/plain", getAsFile: () => null }],
      },
    });
    leftComposer.dispatchEvent(textPaste);
    expect(textPaste.defaultPrevented).toBe(false);
    expect(leftPasteSpy).toHaveBeenCalledTimes(1);
    expect(document.activeElement).toBe(leftComposer);
    expect(client.uploadGroupFile).not.toHaveBeenCalled();

    // 2. PNG paste while hovered over whiteboard routes to whiteboard and stops left composer
    const origCreateImageBitmap = globalThis.createImageBitmap;
    vi.stubGlobal("createImageBitmap", async () => ({
      width: 200,
      height: 160,
      close: () => {},
    }));
    try {
      const pngFile = new File([new Uint8Array([137, 80, 78, 71])], "copied.png", {
        type: "image/png",
      });
      const mediaPaste = new Event("paste", {
        bubbles: true,
        cancelable: true,
      }) as ClipboardEvent;
      Object.defineProperty(mediaPaste, "clipboardData", {
        value: { files: [pngFile], items: [] },
      });
      leftComposer.dispatchEvent(mediaPaste);
      expect(mediaPaste.defaultPrevented).toBe(true);
      expect(leftPasteSpy).toHaveBeenCalledTimes(1);
      expect(panel.contains(document.activeElement)).toBe(true);
      await waitFor(() => expect(client.uploadGroupFile).toHaveBeenCalledTimes(1));

      // 3. After pointer leaves whiteboard and focus returns to left composer, PNG paste is not hijacked
      fireEvent.pointerLeave(panel);
      leftComposer.focus();
      const leftMediaPaste = new Event("paste", {
        bubbles: true,
        cancelable: true,
      }) as ClipboardEvent;
      Object.defineProperty(leftMediaPaste, "clipboardData", {
        value: { files: [pngFile], items: [] },
      });
      leftComposer.dispatchEvent(leftMediaPaste);
      expect(leftMediaPaste.defaultPrevented).toBe(false);
      expect(leftPasteSpy).toHaveBeenCalledTimes(2);
      expect(client.uploadGroupFile).toHaveBeenCalledTimes(1);

      // 4. When whiteboard Color Picker Hex input (in portal dialog) is focused, hovered PNG paste is NOT hijacked
      fireEvent.click(screen.getByTestId("whiteboard-bg-trigger"));
      const hexInput = (await screen.findByTestId(
        "whiteboard-bg-hex"
      )) as HTMLInputElement;
      hexInput.focus();
      expect(document.activeElement).toBe(hexInput);
      fireEvent.pointerEnter(panel);
      const portalHexPaste = new Event("paste", {
        bubbles: true,
        cancelable: true,
      }) as ClipboardEvent;
      Object.defineProperty(portalHexPaste, "clipboardData", {
        value: { files: [pngFile], items: [] },
      });
      hexInput.dispatchEvent(portalHexPaste);
      expect(portalHexPaste.defaultPrevented).toBe(false);
      expect(client.uploadGroupFile).toHaveBeenCalledTimes(1);

      // Close Color Picker popover before testing focus outside the whiteboard
      fireEvent.keyDown(hexInput, { key: "Escape" });
      await waitFor(() => expect(screen.queryByTestId("whiteboard-bg-hex")).toBeNull());

      // 5. Unsupported non-media file (.pdf) pasted while hovering whiteboard must NOT be hijacked
      leftComposer.focus();
      expect(document.activeElement).toBe(leftComposer);
      fireEvent.pointerEnter(panel);
      const pdfFile = new File([new Uint8Array([0x25, 0x50, 0x44, 0x46])], "spec.pdf", {
        type: "application/pdf",
      });
      const pdfPaste = new Event("paste", {
        bubbles: true,
        cancelable: true,
      }) as ClipboardEvent;
      Object.defineProperty(pdfPaste, "clipboardData", {
        value: { files: [pdfFile], items: [] },
      });
      leftComposer.dispatchEvent(pdfPaste);
      expect(pdfPaste.defaultPrevented).toBe(false);
      expect(leftPasteSpy).toHaveBeenCalledTimes(3);
      expect(document.activeElement).toBe(leftComposer);
      expect(client.uploadGroupFile).toHaveBeenCalledTimes(1);

      // 6. Focus inside floating-router-window + hovering whiteboard: PNG paste must NOT be hijacked
      const floatingInput = screen.getByTestId(
        "floating-router-input"
      ) as HTMLTextAreaElement;
      floatingInput.focus();
      expect(document.activeElement).toBe(floatingInput);
      fireEvent.pointerEnter(panel);
      const floatingPaste = new Event("paste", {
        bubbles: true,
        cancelable: true,
      }) as ClipboardEvent;
      Object.defineProperty(floatingPaste, "clipboardData", {
        value: { files: [pngFile], items: [] },
      });
      floatingInput.dispatchEvent(floatingPaste);
      expect(floatingPaste.defaultPrevented).toBe(false);
      expect(client.uploadGroupFile).toHaveBeenCalledTimes(1);

      // 7. Window blur clears stale hover state so subsequent left composer PNG paste is NOT hijacked
      leftComposer.focus();
      fireEvent.pointerEnter(panel);
      window.dispatchEvent(new Event("blur"));
      const postBlurPaste = new Event("paste", {
        bubbles: true,
        cancelable: true,
      }) as ClipboardEvent;
      Object.defineProperty(postBlurPaste, "clipboardData", {
        value: { files: [pngFile], items: [] },
      });
      leftComposer.dispatchEvent(postBlurPaste);
      expect(postBlurPaste.defaultPrevented).toBe(false);
      expect(leftPasteSpy).toHaveBeenCalledTimes(4);
      expect(client.uploadGroupFile).toHaveBeenCalledTimes(1);
    } finally {
      if (origCreateImageBitmap) {
        vi.stubGlobal("createImageBitmap", origCreateImageBitmap);
      } else {
        vi.unstubAllGlobals();
      }
    }
  });

  it("downloads through unified downloadFile on Electron and shows Reveal in Finder toast action", async () => {
    const pngBytes = new Uint8Array([137, 80, 78, 71, 13, 10, 26, 10]);
    const saveDownload = vi.fn(async () => ({
      downloadRef: "dnl1_wb_reveal_test",
      fileName: "Hero.png",
      status: "saved" as const,
    }));
    const revealDownload = vi.fn(async () => ({ status: "revealed" as const }));
    const openDownload = vi.fn(async () => ({ status: "opened" as const }));

    installNativeBridgeMock({
      files: { openDownload, revealDownload, saveDownload },
      os: "macos",
      platform: "electron",
    });

    try {
      const { client } = createMemoryClient([makeImageNode("n_dl", "Hero", 60, 60)], {
        fetchGroupFileBlob: vi.fn(
          async () => new Blob([pngBytes], { type: "image/png" })
        ),
      });

      render(
        <CommaI18nProvider locale="en">
          <Toaster />
          <CommaAuthContext.Provider value={mockAuth}>
            <DraftSelectionsProvider>
              <div style={{ width: 800, height: 600 }}>
                <WhiteboardPanel
                  workspaceId="ws_1"
                  groupId="grp_1"
                  conversationId="cnv_dl"
                  boardId="wb_dl"
                  isActive
                  whiteboardClient={client}
                />
              </div>
            </DraftSelectionsProvider>
          </CommaAuthContext.Provider>
        </CommaI18nProvider>
      );

      const canvas = screen.getByTestId("whiteboard-canvas") as HTMLCanvasElement;
      mockCanvasViewport(canvas);
      await waitFor(() => expect(client.getWhiteboard).toHaveBeenCalledTimes(1));

      fireEvent.pointerDown(canvas, { clientX: 120, clientY: 120, button: 0 });
      fireEvent.pointerUp(canvas, { clientX: 120, clientY: 120, button: 0 });

      const downloadBtn = await screen.findByTestId("whiteboard-action-download");
      fireEvent.click(downloadBtn);

      await waitFor(() => {
        expect(saveDownload).toHaveBeenCalledWith({
          content: pngBytes,
          fileName: "Hero.png",
        });
      });

      expect(await screen.findByText("Download complete")).toBeInTheDocument();
      const revealBtn = await screen.findByRole("button", {
        name: "Reveal in Finder",
      });
      const openBtn = screen.getByRole("button", { name: "Open file" });
      expect(openBtn).toBeInTheDocument();

      fireEvent.click(revealBtn);
      await waitFor(() => {
        expect(revealDownload).toHaveBeenCalledWith({
          downloadRef: "dnl1_wb_reveal_test",
        });
      });

      fireEvent.click(openBtn);
      await waitFor(() => {
        expect(openDownload).toHaveBeenCalledWith({
          downloadRef: "dnl1_wb_reveal_test",
        });
      });
    } finally {
      toast.dismissAll();
      Reflect.deleteProperty(globalThis, "commaNative");
    }
  });

  it("normalizes long CJK/emoji download filenames without double extensions and continues batch download after fetch failures", async () => {
    const imgBytes = new Uint8Array([137, 80, 78, 71, 13, 10, 26, 10]);
    const savedNames: string[] = [];
    const saveDownload = vi.fn(async ({ fileName }: { fileName: string }) => {
      savedNames.push(fileName);
      return {
        downloadRef: `dnl1_${savedNames.length}`,
        fileName,
        status: "saved" as const,
      };
    });

    installNativeBridgeMock({
      files: { saveDownload },
      os: "macos",
      platform: "electron",
    });

    try {
      const longTitle = `${"画板图片".repeat(22)}🎨${"longname".repeat(12)}.jpg`;
      const brokenNode = makeImageNode(
        "n_broken",
        "broken.png",
        60,
        60,
        "/uploads/aaaaaaaaaaaaaaaaaaaaaa-broken.png"
      );
      const longJpegNode = makeImageNode(
        "n_long",
        longTitle,
        300,
        60,
        "/uploads/aaaaaaaaaaaaaaaaaaaaaa-long.jpg",
        {
          asset: {
            file_path: "/uploads/aaaaaaaaaaaaaaaaaaaaaa-long.jpg",
            mime_type: "image/jpeg",
            source_conversation_id: "cnv_1",
            source_message_id: null,
            source_attachment_index: null,
          },
        }
      );
      const webpNode = makeImageNode(
        "n_webp",
        "tabby.jpg",
        540,
        60,
        "/uploads/aaaaaaaaaaaaaaaaaaaaaa-tabby.webp",
        {
          asset: {
            file_path: "/uploads/aaaaaaaaaaaaaaaaaaaaaa-tabby.webp",
            mime_type: "image/webp",
            source_conversation_id: "cnv_1",
            source_message_id: null,
            source_attachment_index: null,
          },
        }
      );

      const fetchGroupFileBlob = vi.fn(async (_groupId: string, path: string) => {
        if (path.includes("broken")) {
          throw new Error("Network failure");
        }
        return new Blob([imgBytes], { type: "image/png" });
      });

      const { client } = createMemoryClient([brokenNode, longJpegNode, webpNode], {
        fetchGroupFileBlob,
      });

      render(
        <CommaI18nProvider locale="en">
          <Toaster />
          <CommaAuthContext.Provider value={mockAuth}>
            <DraftSelectionsProvider>
              <div style={{ width: 800, height: 600 }}>
                <WhiteboardPanel
                  workspaceId="ws_1"
                  groupId="grp_1"
                  conversationId="cnv_dl_batch"
                  boardId="wb_dl_batch"
                  isActive
                  whiteboardClient={client}
                />
              </div>
            </DraftSelectionsProvider>
          </CommaAuthContext.Provider>
        </CommaI18nProvider>
      );

      const canvas = screen.getByTestId("whiteboard-canvas") as HTMLCanvasElement;
      mockCanvasViewport(canvas);
      await waitFor(() => expect(client.getWhiteboard).toHaveBeenCalledTimes(1));

      // Focus canvas and select all 3 nodes via Cmd/Ctrl+A
      fireEvent.pointerDown(canvas, { clientX: 120, clientY: 120, button: 0 });
      fireEvent.pointerUp(canvas, { clientX: 120, clientY: 120, button: 0 });
      fireEvent.keyDown(window, { key: "a", ctrlKey: true });

      const downloadBtn = await screen.findByTestId("whiteboard-action-download");
      fireEvent.click(downloadBtn);

      await waitFor(() => {
        expect(saveDownload).toHaveBeenCalledTimes(2);
      });

      const encoder = new TextEncoder();
      const longSaved = savedNames[0]!;
      expect(longSaved.endsWith(".jpg")).toBe(true);
      expect(longSaved.endsWith(".jpg.jpg")).toBe(false);
      expect(longSaved.endsWith(".jpg.png")).toBe(false);
      expect(encoder.encode(longSaved).byteLength).toBeLessThanOrEqual(200);
      expect(longSaved.isWellFormed()).toBe(true);

      expect(savedNames[1]).toBe("tabby.webp");
      cleanup();

      // Single card returning null from fetchGroupFileBlob shows unified failure toast
      toast.dismissAll();
      const nullClient = createMemoryClient(
        [makeImageNode("n_null", "missing.png", 60, 60)],
        {
          fetchGroupFileBlob: vi.fn(async () => null),
        }
      );

      render(
        <CommaI18nProvider locale="en">
          <Toaster />
          <CommaAuthContext.Provider value={mockAuth}>
            <DraftSelectionsProvider>
              <div style={{ width: 800, height: 600 }}>
                <WhiteboardPanel
                  workspaceId="ws_1"
                  groupId="grp_1"
                  conversationId="cnv_dl_null"
                  boardId="wb_dl_null"
                  isActive
                  whiteboardClient={nullClient.client}
                />
              </div>
            </DraftSelectionsProvider>
          </CommaAuthContext.Provider>
        </CommaI18nProvider>
      );

      const canvas2 = screen.getByTestId("whiteboard-canvas") as HTMLCanvasElement;
      mockCanvasViewport(canvas2);
      await waitFor(() =>
        expect(nullClient.client.getWhiteboard).toHaveBeenCalledTimes(1)
      );

      fireEvent.pointerDown(canvas2, { clientX: 120, clientY: 120, button: 0 });
      fireEvent.pointerUp(canvas2, { clientX: 120, clientY: 120, button: 0 });
      fireEvent.click(await screen.findByTestId("whiteboard-action-download"));

      expect(await screen.findByTestId("file-download")).toHaveTextContent(
        /missing\.png/
      );
      expect(saveDownload).toHaveBeenCalledTimes(2);
    } finally {
      toast.dismissAll();
      Reflect.deleteProperty(globalThis, "commaNative");
    }
  });
});
