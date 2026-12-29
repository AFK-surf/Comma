import {
  act,
  cleanup,
  fireEvent,
  render,
  screen,
  waitFor,
} from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { Profiler } from "react";
import { afterEach, describe, expect, it, vi } from "vitest";
import { CommaI18nProvider } from "@comma/i18n/react";
import {
  composeMessageWithSelections,
  createChatDraftSelection,
  DraftSelectionsProvider,
  selectionFiles,
  useConversationDraftSelections,
} from "../../chat/composer/draftSelections";
import {
  ChatSidebarProvider,
  useChatSidebar,
} from "../../chat-sidebar/ChatSidebarContext";
import { CommaAuthContext, type CommaAuthContextValue } from "../../auth-context";
import {
  createEmptyBoard,
  FULL_CROP,
  hsvToHex,
  validateBoard,
  whiteboardTaskConversationId,
  type WhiteboardDocument,
  type WhiteboardEditAction,
  type WhiteboardNode,
} from "../engine/schema";
import {
  MediaMenuContext,
  useMediaContextMenu,
} from "../../file-preview/useMediaContextMenu";
import type { CallFn } from "@comma/core-client";
import { createCoreWhiteboardClient, type WhiteboardClient } from "../whiteboardApi";
import {
  computeFloatingToolbarPosition,
  FloatingToolbar,
  quickEditPlacement,
} from "../FloatingToolbar";
import {
  detectImageMimeFromBytes,
  maybeCompressRetinaPng,
  normalizeImageUploadName,
  RETINA_PNG_COMPRESS_THRESHOLD_BYTES,
  SessionUploadHashCache,
  whiteboardSessionUploadCache,
} from "../mediaDrop";
import { CanvasBackgroundPicker } from "../WhiteboardChrome";
import {
  LARGE_IMAGE_STREAM_THRESHOLD_BYTES,
  WhiteboardPanel,
} from "../WhiteboardPanel";
import {
  clearWhiteboardSendToChat,
  enqueueIncomingWhiteboardImage,
  recordWhiteboardSendToChat,
} from "../whiteboardStore";

let activeFakeRegistry: ReturnType<typeof createFakeRegistry>["registry"] | null = null;

vi.mock("../../chat/ChatProvider", () => {
  const getRegistry = () => {
    if (!activeFakeRegistry) {
      return {
        retain: () => ({
          channel: {
            getSnapshot: () => ({ messages: [], status: "ready" }),
            subscribe: () => () => {},
          },
          release: () => {},
        }),
      };
    }
    return activeFakeRegistry;
  };
  return {
    useChatRegistry: getRegistry,
    useOptionalChatRegistry: getRegistry,
  };
});

const BASE_TS = 1_798_218_202_000;

afterEach(() => {
  cleanup();
  localStorage.clear();
  activeFakeRegistry = null;
  whiteboardSessionUploadCache.clear();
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

type FakeChannelSnapshot = {
  messages: unknown[];
  status: "idle" | "loading" | "ready" | "error";
  reply: {
    coming: boolean;
    thinking: boolean;
    streaming: boolean;
    working: boolean;
    failed: boolean;
    timedOut: boolean;
  };
  assistantDraft: { status: "streaming" | "interrupted" } | null;
  awaitingReply: boolean;
  awaitingTimedOut: boolean;
  participantStatus: { state: "active" | "error" | "stopped" } | null;
  taskTurnFailed: {
    reason: "failed" | "other";
    error: string;
    messageId: string;
  } | null;
};

type FakeChannelPatch = {
  status?: FakeChannelSnapshot["status"];
  reply?: Partial<FakeChannelSnapshot["reply"]>;
  assistantDraft?: FakeChannelSnapshot["assistantDraft"];
  awaitingReply?: boolean;
  awaitingTimedOut?: boolean;
  participantStatus?: FakeChannelSnapshot["participantStatus"];
  taskTurnFailed?: FakeChannelSnapshot["taskTurnFailed"];
};

function applyFakeChannelPatch(
  snap: FakeChannelSnapshot,
  patch?: FakeChannelPatch
): void {
  if (!patch) return;
  if (patch.status !== undefined) snap.status = patch.status;
  if (patch.reply) snap.reply = { ...snap.reply, ...patch.reply };
  if (patch.assistantDraft !== undefined) snap.assistantDraft = patch.assistantDraft;
  if (patch.awaitingReply !== undefined) snap.awaitingReply = patch.awaitingReply;
  if (patch.awaitingTimedOut !== undefined) {
    snap.awaitingTimedOut = patch.awaitingTimedOut;
  }
  if (patch.participantStatus !== undefined) {
    snap.participantStatus = patch.participantStatus;
  }
  if (patch.taskTurnFailed !== undefined) snap.taskTurnFailed = patch.taskTurnFailed;
}

type FakeSend = {
  conversationId: string;
  text: string;
  options?: {
    consumeDraft?: boolean;
    files?: { bytes: Uint8Array; name: string; size: number }[];
  };
};

function createFakeRegistry(taskMessages: Record<string, unknown[]> = {}) {
  const listeners = new Map<string, Set<() => void>>();
  const snapshots = new Map<string, FakeChannelSnapshot>();
  const sends: FakeSend[] = [];

  const getOrCreate = (taskId: string): FakeChannelSnapshot => {
    if (!snapshots.has(taskId)) {
      snapshots.set(taskId, {
        messages: taskMessages[taskId] ?? [],
        status: "ready",
        reply: {
          coming: false,
          thinking: false,
          streaming: false,
          working: true,
          failed: false,
          timedOut: false,
        },
        assistantDraft: null,
        awaitingReply: false,
        awaitingTimedOut: false,
        participantStatus: { state: "active" },
        taskTurnFailed: null,
      });
    }
    return snapshots.get(taskId)!;
  };

  return {
    sends,
    emitMessage(taskId: string, message: unknown, patch?: FakeChannelPatch) {
      const snap = getOrCreate(taskId);
      snap.messages = [...snap.messages, message];
      applyFakeChannelPatch(snap, patch);
      for (const fn of listeners.get(taskId) ?? []) fn();
    },
    setSnapshot(taskId: string, patch: FakeChannelPatch) {
      const snap = getOrCreate(taskId);
      applyFakeChannelPatch(snap, patch);
      for (const fn of listeners.get(taskId) ?? []) fn();
    },
    registry: {
      retain: (_ws: string, _grp: string, convId: string) => {
        const set = listeners.get(convId) ?? new Set<() => void>();
        listeners.set(convId, set);
        return {
          channel: {
            getSnapshot: () => getOrCreate(convId),
            subscribe: (fn: () => void) => {
              set.add(fn);
              return () => set.delete(fn);
            },
            // Like the core, a send shows at once as the person's pending message.
            send: (text: string, options?: FakeSend["options"]) => {
              sends.push({
                conversationId: convId,
                text,
                ...(options ? { options } : {}),
              });
              const snap = getOrCreate(convId);
              snap.messages = [
                ...snap.messages,
                {
                  messageId: `m_sent_${sends.length}`,
                  role: "user",
                  text,
                  attachments: [],
                  source: "pending",
                },
              ];
              for (const fn of set) fn();
            },
          },
          release: () => {},
        };
      },
    },
  };
}

/** A client rect at the origin. */
const box = (width: number, height: number) =>
  ({
    x: 0,
    y: 0,
    left: 0,
    top: 0,
    right: width,
    bottom: height,
    width,
    height,
    toJSON: () => ({}),
  }) as DOMRect;

/** Top of the toolbar over a 168px selection at `y` on an 840x800 canvas. */
const toolbarTopFor = (y: number) =>
  computeFloatingToolbarPosition(
    { x: 40, y, w: 168, h: 168, viewportW: 840, viewportH: 800 },
    425
  ).top;

describe("Whiteboard End-to-End Integration", () => {
  it("serializes whiteboard selections into <whiteboard_selection_context> and real file attachments", () => {
    const pngBytes = new Uint8Array([137, 80, 78, 71, 13, 10, 26, 10]);
    const sel = createChatDraftSelection({
      note: "斗篷外套-奶白色柔和版",
      picture: { bytes: pngBytes, type: "image/png" },
      thumbnail: "data:image/png;base64,AAAA",
      about: {
        kind: "whiteboard",
        boardId: "wb_01TEST",
        boardTitle: "白板",
        nodeId: "n_01TEST",
        title: "斗篷外套-奶白色柔和版",
        filePath: "/uploads/aaaaaaaaaaaaaaaaaaaaaa-cloak.png",
        naturalWidth: 2048,
        naturalHeight: 2048,
        crop: { u0: 0.1, v0: 0.2, u1: 0.9, v1: 0.8 },
      },
    });

    const composed = composeMessageWithSelections("帮我换个颜色", [sel]);
    expect(composed).toContain("帮我换个颜色");
    expect(composed).toContain(
      '<whiteboard_selection_context board_id="wb_01TEST" board_title="白板">'
    );
    expect(composed).toContain(
      '<node id="n_01TEST" title="斗篷外套-奶白色柔和版" file_path="/uploads/aaaaaaaaaaaaaaaaaaaaaa-cloak.png" size="2048x2048" crop="0.10,0.20,0.90,0.80"/>'
    );
    expect(composed).not.toContain("data:image/png;base64");

    const files = selectionFiles([sel]);
    expect(files).toHaveLength(1);
    expect(files[0]!.name).toBe("斗篷外套-奶白色柔和版.png");
    expect(files[0]!.bytes).toEqual(pngBytes);
  });

  it("handles ETag 412 conflict via automatic 3-way merge and single retry", async () => {
    const base = createEmptyBoard({
      id: "wb_cas01",
      title: "Board",
      conversationId: "cnv1_a",
      nowMs: BASE_TS,
    });
    const local: WhiteboardDocument = {
      ...base,
      updated_at_ms: BASE_TS + 200,
      nodes: [
        {
          id: "n_local",
          kind: "image",
          title: "Local",
          x: 10,
          y: 10,
          w: 100,
          h: 100,
          natural_w: 100,
          natural_h: 100,
          z_index: 1,
          locked: false,
          asset: {
            file_path: "/uploads/aaaaaaaaaaaaaaaaaaaaaa-local.png",
            mime_type: "image/png",
          },
          crop: { ...FULL_CROP },
          lineage: {
            parent_node_id: null,
            source_task_id: null,
            action: null,
            prompt: null,
          },
          pending_task: null,
          updated_at_ms: BASE_TS + 200,
        },
      ],
    };
    const remote: WhiteboardDocument = {
      ...base,
      updated_at_ms: BASE_TS + 150,
      nodes: [
        {
          id: "n_remote",
          kind: "image",
          title: "Remote",
          x: 200,
          y: 10,
          w: 100,
          h: 100,
          natural_w: 100,
          natural_h: 100,
          z_index: 1,
          locked: false,
          asset: {
            file_path: "/uploads/bbbbbbbbbbbbbbbbbbbbbb-remote.png",
            mime_type: "image/png",
          },
          crop: { ...FULL_CROP },
          lineage: {
            parent_node_id: null,
            source_task_id: null,
            action: null,
            prompt: null,
          },
          pending_task: null,
          updated_at_ms: BASE_TS + 150,
        },
      ],
    };

    let putCalls = 0;
    const callMock = vi.fn(async (name: string, params: Record<string, unknown>) => {
      if (name !== "whiteboard.put") throw new Error(`unexpected call ${name}`);
      putCalls += 1;
      if (putCalls === 1) {
        expect(params.ifMatch).toBe("rev_stale");
        return {
          kind: "conflict",
          revision: "rev_remote",
          board: remote,
        };
      }
      const board = params.board as WhiteboardDocument;
      expect(params.ifMatch).toBe("rev_remote");
      expect(board.nodes.map((n) => n.id).toSorted()).toEqual(["n_local", "n_remote"]);
      return {
        kind: "ok",
        board,
        revision: "rev_merged",
      };
    });

    const boardClient = createCoreWhiteboardClient(callMock as unknown as CallFn);

    const result = await boardClient.putWhiteboard("grp_1", local, "rev_stale", base);
    expect(putCalls).toBe(2);
    expect(result.kind).toBe("ok");
    if (result.kind === "ok") {
      expect(result.merged).toBe(true);
      expect(result.revision).toBe("rev_merged");
      expect(result.board.nodes.map((n) => n.id).toSorted()).toEqual([
        "n_local",
        "n_remote",
      ]);
    }

    // Empty revision MUST be rejected client-side without issuing an unguarded PUT (P0-1)
    const missingRev = await boardClient.putWhiteboard("grp_1", local, "", base);
    expect(missingRev.kind).toBe("error");
    expect(putCalls).toBe(2);
  });

  it("manages ChatSidebarWhiteboardPage tabs in ChatSidebarContext", () => {
    const host = { workspaceId: "ws_1", groupId: "grp_1", conversationId: "cnv1_1" };
    let api!: ReturnType<typeof useChatSidebar>;

    function Probe() {
      api = useChatSidebar();
      return null;
    }

    render(
      <ChatSidebarProvider>
        <Probe />
      </ChatSidebarProvider>
    );

    act(() => {
      api.openWhiteboard(host, {
        boardId: "wb_1",
        title: "白板",
        ...host,
      });
    });

    return waitFor(() => {
      expect(api.isOpen).toBe(true);
      expect(api.activeSession?.activeSurface).toBe("whiteboard");
      expect(api.activeSession?.whiteboardPages).toHaveLength(1);
      expect(api.activeSession?.whiteboardPages?.[0]?.id).toBe("wb_1");
    });
  });

  it("offers Open in Whiteboard only on a Task's agent images", async () => {
    // Only an agent_task conversation owns a board.
    expect(whiteboardTaskConversationId({ kind: "agent_task", id: "cnv1_t" })).toBe(
      "cnv1_t"
    );
    expect(
      whiteboardTaskConversationId({ kind: "user_chat", id: "cnv1_c" })
    ).toBeUndefined();
    expect(whiteboardTaskConversationId(undefined)).toBeUndefined();

    const onAdd = vi.fn();
    const attachment = {
      groupId: "grp_1",
      conversationId: "cnv1_t",
      messageId: "m_1",
      attachmentIndex: 0,
      fileName: "out.png",
    };
    function Harness() {
      const { open, menu } = useMediaContextMenu(() => {}, undefined, onAdd);
      return (
        <MediaMenuContext.Provider value={open}>
          <button
            type="button"
            onContextMenu={(e) =>
              open(e, {
                fileName: "out.png",
                resolve: blob,
                attachment,
                fromAgent: true,
              })
            }
          >
            agent
          </button>
          <button
            type="button"
            onContextMenu={(e) =>
              open(e, { fileName: "mine.png", resolve: blob, attachment })
            }
          >
            mine
          </button>
          <button
            type="button"
            onContextMenu={(e) => open(e, { fileName: "draft.png", resolve: blob })}
          >
            draft
          </button>
          {menu}
        </MediaMenuContext.Provider>
      );
    }
    render(
      <CommaI18nProvider locale="zh-CN">
        <Harness />
      </CommaI18nProvider>
    );

    fireEvent.contextMenu(screen.getByText("mine"));
    await screen.findByRole("menu");
    expect(screen.queryByText("在白板中打开")).toBeNull();
    fireEvent.keyDown(document.activeElement ?? document.body, { key: "Escape" });
    await waitFor(() => expect(screen.queryByRole("menu")).toBeNull());

    fireEvent.contextMenu(screen.getByText("draft"));
    await screen.findByRole("menu");
    expect(screen.queryByText("在白板中打开")).toBeNull();
    fireEvent.keyDown(document.activeElement ?? document.body, { key: "Escape" });
    await waitFor(() => expect(screen.queryByRole("menu")).toBeNull());

    fireEvent.contextMenu(screen.getByText("agent"));
    fireEvent.click(await screen.findByText("在白板中打开"));
    await waitFor(() =>
      expect(onAdd).toHaveBeenCalledWith(
        expect.objectContaining({ fromAgent: true, attachment }),
        undefined
      )
    );
  });

  it("runs Remove BG on image-ops inside the Task, fills the card in place, and stages Send to Chat", async () => {
    const fakeReg = createFakeRegistry();
    activeFakeRegistry = fakeReg.registry;
    const initialDoc = createEmptyBoard({
      id: "wb_loop",
      title: "白板",
      conversationId: "cnv1_main",
      nowMs: BASE_TS,
    });

    const runImageOp = vi.fn(async () => ({
      file_path: "/uploads/cccccccccccccccccccccc-nobg.png",
      mime_type: "image/png",
      name: "nobg.png",
    }));
    const pinMessageAttachment = vi.fn(async () => ({
      path: "/uploads/cccccccccccccccccccccc-nobg.png",
      name: "nobg.png",
      size: 2048,
    }));
    const putWhiteboard = vi.fn(async (_g: string, b: WhiteboardDocument) => ({
      kind: "ok" as const,
      board: b,
      revision: "rev_2",
    }));

    const mockApi: WhiteboardClient = {
      getWhiteboard: vi.fn(async () => ({
        kind: "ok" as const,
        board: initialDoc,
        revision: "rev_1",
      })),
      putWhiteboard,
      pinMessageAttachment,
      uploadGroupFile: vi.fn(async () => ({
        path: "/uploads/dddddddddddddddddddddd-up.png",
        name: "up.png",
        size: 1024,
      })),
      fetchGroupFileBlob: vi.fn(
        async () =>
          new Blob([new Uint8Array([0x89, 0x50, 0x4e, 0x47])], { type: "image/png" })
      ),
      runImageOp,
    };

    let stagedItemsCount = 0;

    function StagedObserver() {
      const { items } = useConversationDraftSelections("cnv1_main");
      stagedItemsCount = items.length;
      return <div data-testid="staged-count">{items.length}</div>;
    }

    enqueueIncomingWhiteboardImage({
      id: "inc-1",
      groupId: "grp_1",
      conversationId: "cnv1_main",
      boardId: "wb_loop",
      title: "斗篷外套-奶白色柔和版",
      asset: {
        file_path: "/uploads/aaaaaaaaaaaaaaaaaaaaaa-cloak.png",
        mime_type: "image/png",
      },
      naturalWidth: 2048,
      naturalHeight: 2048,
    });

    let renderCount = 0;
    const onRender = () => {
      renderCount += 1;
    };

    let trackedToolbarBar: HTMLElement | null = null;
    let toolbarBarRectCalls = 0;
    const rectSpy = vi
      .spyOn(HTMLElement.prototype, "getBoundingClientRect")
      .mockImplementation(function (this: HTMLElement) {
        if (trackedToolbarBar && this === trackedToolbarBar) {
          toolbarBarRectCalls += 1;
        }
        const isContainerOrCanvas =
          this.tagName === "CANVAS" || this.querySelector("canvas") !== null;
        const w = isContainerOrCanvas ? 1200 : 260;
        const h = isContainerOrCanvas ? 800 : 40;
        return {
          x: 0,
          y: 0,
          left: 0,
          top: 0,
          width: w,
          height: h,
          right: w,
          bottom: h,
          toJSON: () => ({}),
        };
      });

    const origCreateImageBitmap = globalThis.createImageBitmap;
    vi.stubGlobal("createImageBitmap", async () => ({
      width: 600,
      height: 800,
      close: () => {},
    }));
    try {
      render(
        <CommaI18nProvider locale="zh-CN">
          <CommaAuthContext.Provider value={createFakeAuth()}>
            <DraftSelectionsProvider>
              <StagedObserver />
              <div style={{ width: 700, height: 500 }}>
                <Profiler id="WhiteboardPanel" onRender={onRender}>
                  <WhiteboardPanel
                    workspaceId="ws_1"
                    groupId="grp_1"
                    conversationId="cnv1_main"
                    boardId="wb_loop"
                    whiteboardClient={mockApi}
                  />
                </Profiler>
              </div>
            </DraftSelectionsProvider>
          </CommaAuthContext.Provider>
        </CommaI18nProvider>
      );

      // Floating toolbar appears for the newly added selected node
      const removeBgBtn = await screen.findByTestId("whiteboard-action-remove-bg");
      const toolbar = screen.getByTestId("whiteboard-floating-toolbar");
      const initialTop = toolbar.style.top;
      const initialLeft = toolbar.style.left;

      // Verify 0 React re-renders AND 0 getBoundingClientRect calls on toolbar (P2-12)
      // during 60 consecutive high-frequency wheel/pan frames!
      const canvas = screen.getByTestId("whiteboard-canvas");
      trackedToolbarBar = toolbar.firstElementChild as HTMLElement;
      toolbarBarRectCalls = 0;
      const rendersBeforeWheel = renderCount;
      for (let i = 0; i < 30; i += 1) {
        fireEvent.wheel(canvas, {
          deltaY: -12,
          clientX: 50,
          clientY: 450,
          ctrlKey: true,
        });
      }
      expect(renderCount - rendersBeforeWheel).toBe(0);
      expect(
        toolbar.style.top !== initialTop || toolbar.style.left !== initialLeft
      ).toBe(true);
      expect(toolbarBarRectCalls).toBe(0);

      const leftBeforePan = toolbar.style.left;
      fireEvent.pointerDown(canvas, {
        pointerId: 1,
        button: 1,
        clientX: 200,
        clientY: 200,
      });
      expect(toolbar.style.visibility).toBe("hidden");
      const rendersDuringMoveStart = renderCount;
      for (let i = 1; i <= 30; i += 1) {
        fireEvent.pointerMove(canvas, {
          pointerId: 1,
          clientX: 200 + i * 2,
          clientY: 200 + i,
        });
      }
      expect(renderCount - rendersDuringMoveStart).toBe(0);
      fireEvent.pointerUp(canvas, { pointerId: 1, clientX: 260, clientY: 230 });
      expect(toolbar.style.visibility).toBe("visible");
      expect(toolbar.style.left).not.toBe(leftBeforePan);
      expect(toolbarBarRectCalls).toBe(0);

      fireEvent.click(removeBgBtn);

      // Remove BG runs on image-ops inside this Task: no sibling Task, no chat message
      await waitFor(() => {
        expect(runImageOp).toHaveBeenCalledTimes(1);
      });
      expect(runImageOp).toHaveBeenCalledWith(
        "ws_1",
        "wb_loop",
        expect.objectContaining({
          client_request_id: expect.stringMatching(/^wb-op-/),
          task_conversation_id: "cnv1_main",
          action: "remove_bg",
          source_file_path: "/uploads/aaaaaaaaaaaaaaaaaaaaaa-cloak.png",
          source_title: "斗篷外套-奶白色柔和版",
        }),
        expect.any(AbortSignal)
      );
      expect(fakeReg.sends).toHaveLength(0);

      // The answer fills the skeleton card in place, owned by this Task
      await waitFor(() => {
        const filled = putWhiteboard.mock.calls
          .at(-1)?.[1]
          .nodes.find(
            (n: WhiteboardNode) =>
              n.asset.file_path === "/uploads/cccccccccccccccccccccc-nobg.png"
          );
        expect(filled?.pending_task).toBeNull();
        expect(filled?.lineage.source_task_id).toBe("cnv1_main");
        expect(filled?.lineage.action).toBe("remove_bg");
      });
      expect(screen.queryByText("查看任务")).toBeNull();

      // Click Send to Chat -> stages whiteboard selection pill into DraftSelectionsProvider
      const sendBtn = await screen.findByTestId("whiteboard-action-send-to-chat");
      fireEvent.click(sendBtn);

      await waitFor(() => {
        expect(stagedItemsCount).toBe(1);
      });
    } finally {
      rectSpy.mockRestore();
      if (origCreateImageBitmap) {
        vi.stubGlobal("createImageBitmap", origCreateImageBitmap);
      } else {
        vi.unstubAllGlobals();
      }
    }
  });

  it("does not intercept global shortcuts when tab is hidden (isActive=false)", async () => {
    const initialDoc = createEmptyBoard({
      id: "wb_hidden",
      title: "隐藏白板",
      conversationId: "cnv1_hidden",
      nowMs: BASE_TS,
    });
    const mockApi: WhiteboardClient = {
      getWhiteboard: vi.fn(async () => ({
        kind: "ok" as const,
        board: initialDoc,
        revision: "rev_1",
      })),
      putWhiteboard: vi.fn(async (_g, b) => ({
        kind: "ok" as const,
        board: b,
        revision: "rev_2",
      })),
      pinMessageAttachment: vi.fn(async () => ({
        path: "/uploads/aaaaaaaaaaaaaaaaaaaaaa-cloak.png",
        name: "cloak.png",
        size: 1024,
      })),
      uploadGroupFile: vi.fn(async () => ({
        path: "/uploads/aaaaaaaaaaaaaaaaaaaaaa-cloak.png",
        name: "cloak.png",
        size: 1024,
      })),
      fetchGroupFileBlob: vi.fn(async () => null),
      runImageOp: vi.fn(),
    };

    enqueueIncomingWhiteboardImage({
      id: "inc-hidden",
      groupId: "grp_1",
      conversationId: "cnv1_hidden",
      boardId: "wb_hidden",
      title: "Hidden Node",
      asset: {
        file_path: "/uploads/aaaaaaaaaaaaaaaaaaaaaa-cloak.png",
        mime_type: "image/png",
      },
      naturalWidth: 1024,
      naturalHeight: 1024,
    });

    render(
      <CommaI18nProvider locale="zh-CN">
        <CommaAuthContext.Provider value={createFakeAuth()}>
          <DraftSelectionsProvider>
            <div style={{ width: 700, height: 500 }}>
              <WhiteboardPanel
                workspaceId="ws_1"
                groupId="grp_1"
                conversationId="cnv1_hidden"
                boardId="wb_hidden"
                isActive={false}
                whiteboardClient={mockApi}
              />
            </div>
          </DraftSelectionsProvider>
        </CommaAuthContext.Provider>
      </CommaI18nProvider>
    );

    // Wait for node to land (toolbar appears because node is auto-selected on add)
    await screen.findByTestId("whiteboard-floating-toolbar");

    // Fire Backspace & Cmd+D on window while hidden -> must NOT delete or mutate board
    fireEvent.keyDown(window, { key: "Backspace" });
    fireEvent.keyDown(window, { key: "d", metaKey: true });

    // Toolbar still present (node was NOT deleted) and empty-state hint NOT shown
    expect(screen.getByTestId("whiteboard-floating-toolbar")).toBeTruthy();
    expect(screen.queryByText("白板暂无内容")).toBeNull();
  });

  it("marks a card failed with Retry and Delete and no Open task when image-ops fails", async () => {
    const initialDoc = createEmptyBoard({
      id: "wb_fail",
      title: "失败回退测试",
      conversationId: "cnv1_fail",
      nowMs: BASE_TS,
    });
    const runImageOp = vi.fn(async () => {
      throw new Error("Backend unavailable");
    });
    const savedDocs: WhiteboardDocument[] = [];
    const mockApi: WhiteboardClient = {
      getWhiteboard: vi.fn(async () => ({
        kind: "ok" as const,
        board: initialDoc,
        revision: "rev_1",
      })),
      putWhiteboard: vi.fn(async (_g, b) => {
        savedDocs.push(b);
        return { kind: "ok" as const, board: b, revision: "rev_2" };
      }),
      pinMessageAttachment: vi.fn(),
      uploadGroupFile: vi.fn(),
      fetchGroupFileBlob: vi.fn(async () => null),
      runImageOp,
    };

    enqueueIncomingWhiteboardImage({
      id: "inc-fail",
      groupId: "grp_1",
      conversationId: "cnv1_fail",
      boardId: "wb_fail",
      title: "Source Image",
      asset: {
        file_path: "/uploads/aaaaaaaaaaaaaaaaaaaaaa-cloak.png",
        mime_type: "image/png",
      },
      naturalWidth: 1024,
      naturalHeight: 1024,
    });

    renderPanel(mockApi, "cnv1_fail", "wb_fail");

    const removeBgBtn = await screen.findByTestId("whiteboard-action-remove-bg");
    removeBgBtn.focus();
    fireEvent.click(removeBgBtn);

    // Whiteboard failed toast appears automatically above the dock with labeled Retry and Dismiss (no Delete)
    const failedToast = await screen.findByTestId("whiteboard-failed-toast");
    expect(failedToast.style.bottom).toBe("66px");
    const retryBtn = screen.getByTestId("whiteboard-failed-toast-retry");
    expect(retryBtn.textContent).toContain("重试");
    expect(screen.queryByTestId("whiteboard-failed-toast-delete")).toBeNull();
    expect(screen.getByTestId("whiteboard-failed-toast-dismiss")).toBeVisible();
    expect(screen.queryByText("查看任务")).toBeNull();

    // P0-2: verify saved placeholder/failed docs NEVER have empty pending_task.task_id
    await waitFor(() => {
      expect(
        savedDocs.some((d) => d.nodes.some((n) => n.pending_task?.status === "failed"))
      ).toBe(true);
    });
    for (const d of savedDocs) {
      expect(validateBoard(d).ok).toBe(true);
      for (const n of d.nodes) {
        if (n.pending_task) {
          expect(n.pending_task.task_id.length).toBeGreaterThan(0);
        }
      }
    }

    // Failed placeholder must be deletable (not stuck in running delete-protection)
    fireEvent.keyDown(window, { key: "Backspace" });
    await waitFor(() => {
      expect(screen.queryByTestId("whiteboard-failed-toast")).toBeNull();
    });
  });

  it("P0-1: enters read-only error state on 503 without PUT, and sends If-Match: none on 404", async () => {
    const putOn503 = vi.fn();
    const api503: WhiteboardClient = {
      getWhiteboard: vi.fn(async () => ({
        kind: "error" as const,
        status: 503,
        message: "HTTP 503",
      })),
      putWhiteboard: putOn503,
      pinMessageAttachment: vi.fn(),
      uploadGroupFile: vi.fn(),
      fetchGroupFileBlob: vi.fn(async () => null),
      runImageOp: vi.fn(),
    };

    const { unmount } = render(
      <CommaI18nProvider locale="zh-CN">
        <CommaAuthContext.Provider value={createFakeAuth()}>
          <DraftSelectionsProvider>
            <WhiteboardPanel
              workspaceId="ws_1"
              groupId="grp_1"
              conversationId="cnv1_503"
              boardId="wb_503"
              whiteboardClient={api503}
            />
          </DraftSelectionsProvider>
        </CommaAuthContext.Provider>
      </CommaI18nProvider>
    );

    await screen.findByTestId("whiteboard-load-error");
    expect(putOn503).not.toHaveBeenCalled();
    unmount();

    // Now verify 404 -> create-only PUT with exact revision "none"
    const putOn404 = vi.fn(async (_g: string, b: WhiteboardDocument, rev: string) => {
      expect(rev).toBe("none");
      return { kind: "ok" as const, board: b, revision: "a".repeat(64) };
    });
    const api404: WhiteboardClient = {
      getWhiteboard: vi.fn(async () => ({ kind: "not_found" as const })),
      putWhiteboard: putOn404,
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
              conversationId="cnv1_404"
              boardId="wb_404"
              whiteboardClient={api404}
            />
          </DraftSelectionsProvider>
        </CommaAuthContext.Provider>
      </CommaI18nProvider>
    );

    await waitFor(() => {
      expect(putOn404).toHaveBeenCalledTimes(1);
    });
  });

  it("P0-4: syncs 412-merged remote nodes back into live engine so subsequent saves never drop them", async () => {
    const initialDoc = createEmptyBoard({
      id: "wb_merge",
      title: "双窗并发",
      conversationId: "cnv1_merge",
      nowMs: BASE_TS,
    });
    const remoteNode = {
      id: "n_from_other_tab",
      kind: "image" as const,
      title: "Other Tab",
      x: 500,
      y: 120,
      w: 200,
      h: 200,
      natural_w: 200,
      natural_h: 200,
      z_index: 1,
      locked: false,
      asset: {
        file_path: "/uploads/eeeeeeeeeeeeeeeeeeeeee-other.png",
        mime_type: "image/png",
      },
      crop: { ...FULL_CROP },
      lineage: {
        parent_node_id: null,
        source_task_id: null,
        action: null,
        prompt: null,
      },
      pending_task: null,
      updated_at_ms: BASE_TS + 50,
    };

    const putDocs: WhiteboardDocument[] = [];
    let putCount = 0;
    const mockApi: WhiteboardClient = {
      getWhiteboard: vi.fn(async () => ({
        kind: "ok" as const,
        board: initialDoc,
        revision: "rev_1",
      })),
      putWhiteboard: vi.fn(async (_g, b) => {
        putCount += 1;
        putDocs.push(b);
        if (putCount === 1) {
          // Simulate 412 conflict merged with remoteNode
          return {
            kind: "ok" as const,
            board: { ...b, nodes: [...b.nodes, remoteNode] },
            revision: "rev_2",
            merged: true,
          };
        }
        return { kind: "ok" as const, board: b, revision: `rev_${putCount + 1}` };
      }),
      pinMessageAttachment: vi.fn(),
      uploadGroupFile: vi.fn(),
      fetchGroupFileBlob: vi.fn(async () => null),
      runImageOp: vi.fn(),
    };

    enqueueIncomingWhiteboardImage({
      id: "inc-merge",
      groupId: "grp_1",
      conversationId: "cnv1_merge",
      boardId: "wb_merge",
      title: "Local Image",
      asset: {
        file_path: "/uploads/aaaaaaaaaaaaaaaaaaaaaa-local.png",
        mime_type: "image/png",
      },
      naturalWidth: 512,
      naturalHeight: 512,
    });

    render(
      <CommaI18nProvider locale="zh-CN">
        <CommaAuthContext.Provider value={createFakeAuth()}>
          <DraftSelectionsProvider>
            <WhiteboardPanel
              workspaceId="ws_1"
              groupId="grp_1"
              conversationId="cnv1_merge"
              boardId="wb_merge"
              whiteboardClient={mockApi}
            />
          </DraftSelectionsProvider>
        </CommaAuthContext.Provider>
      </CommaI18nProvider>
    );

    // Wait for first PUT (which returns merged doc containing n_from_other_tab)
    await waitFor(() => {
      expect(putCount).toBe(1);
    });

    // Now focus whiteboard and nudge selected local node -> triggers 2nd PUT; MUST still include n_from_other_tab!
    screen.getByTestId("whiteboard-panel").focus();
    fireEvent.keyDown(window, { key: "ArrowRight" });
    await waitFor(() => {
      expect(putCount).toBe(2);
    });
    expect(putDocs[1]!.nodes.some((n) => n.id === "n_from_other_tab")).toBe(true);
  });

  it("toggles the dot grid and changes the canvas background, saving both into the board", async () => {
    const initialDoc = createEmptyBoard({
      id: "wb_canvas",
      title: "画布",
      conversationId: "cnv1_canvas",
      nowMs: BASE_TS,
    });
    const putDocs: WhiteboardDocument[] = [];
    const mockApi: WhiteboardClient = {
      getWhiteboard: vi.fn(async () => ({
        kind: "ok" as const,
        board: initialDoc,
        revision: "rev_1",
      })),
      putWhiteboard: vi.fn(async (_g, b) => {
        putDocs.push(b);
        return { kind: "ok" as const, board: b, revision: `rev_${putDocs.length + 1}` };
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
              conversationId="cnv1_canvas"
              boardId="wb_canvas"
              whiteboardClient={mockApi}
            />
          </DraftSelectionsProvider>
        </CommaAuthContext.Provider>
      </CommaI18nProvider>
    );

    const user = userEvent.setup();
    const panel = screen.getByTestId("whiteboard-panel");
    await waitFor(() => expect(panel).toHaveAttribute("data-board-ready", "true"));
    expect(screen.queryByTestId("whiteboard-empty-state")).toBeNull();
    expect(panel).toHaveAttribute("data-canvas-background", "#EFEFF2");

    const gridToggle = screen.getByRole("button", { name: "隐藏网格" });
    expect(gridToggle).toHaveAttribute("aria-pressed", "true");
    await user.click(gridToggle);
    await waitFor(() => {
      expect(putDocs.at(-1)?.canvas.show_grid).toBe(false);
    });
    expect(screen.getByRole("button", { name: "显示网格" })).toHaveAttribute(
      "aria-pressed",
      "false"
    );

    // G toggles the grid back on from the canvas.
    fireEvent.keyDown(window, { key: "g" });
    await waitFor(() => {
      expect(putDocs.at(-1)?.canvas.show_grid).toBe(true);
    });

    await user.click(screen.getByRole("button", { name: "画布背景" }));
    await user.click(await screen.findByRole("radio", { name: "深灰" }));
    await waitFor(() => {
      expect(putDocs.at(-1)?.canvas.background).toBe("slate");
    });
    expect(panel).toHaveAttribute("data-canvas-background", "#2A2C30");

    const hexInput = screen.getByTestId("whiteboard-bg-hex");
    await user.clear(hexInput);
    await user.type(hexInput, "#12ab3c");
    await waitFor(() => {
      expect(putDocs.at(-1)?.canvas.background).toBe("#12AB3C");
    });
    expect(panel).toHaveAttribute("data-canvas-background", "#12AB3C");
    expect(validateBoard(putDocs.at(-1)).ok).toBe(true);
  });

  it("opens quick edit above the toolbar when it fits within the 12px top margin, else below", () => {
    // Releasing the top breadcrumb lets selections near the top keep the toolbar at 12px.
    expect(toolbarTopFor(60)).toBe(12);
    // Room above the bar (top = 64 >= 12 + 48): opens above without covering selection.
    expect(quickEditPlacement(toolbarTopFor(130))).toBe("above");
    expect(quickEditPlacement(toolbarTopFor(170))).toBe("above");
    // A selection pinned near the top (top < 60): the field opens below the bar.
    expect(quickEditPlacement(toolbarTopFor(120))).toBe("below");
    expect(quickEditPlacement(toolbarTopFor(60))).toBe("below");
    expect(quickEditPlacement(toolbarTopFor(-400))).toBe("below");
  });

  it("previews a dragged background color live and saves it once on release", async () => {
    const initialDoc = createEmptyBoard({
      id: "wb_picker",
      title: "画布",
      conversationId: "cnv1_picker",
      nowMs: BASE_TS,
    });
    const putDocs: WhiteboardDocument[] = [];
    const mockApi: WhiteboardClient = {
      getWhiteboard: vi.fn(async () => ({
        kind: "ok" as const,
        board: initialDoc,
        revision: "rev_1",
      })),
      putWhiteboard: vi.fn(async (_g, b) => {
        putDocs.push(b);
        return { kind: "ok" as const, board: b, revision: `rev_${putDocs.length + 1}` };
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
              conversationId="cnv1_picker"
              boardId="wb_picker"
              whiteboardClient={mockApi}
            />
          </DraftSelectionsProvider>
        </CommaAuthContext.Provider>
      </CommaI18nProvider>
    );

    const user = userEvent.setup();
    const panel = screen.getByTestId("whiteboard-panel");
    await waitFor(() => expect(panel).toHaveAttribute("data-board-ready", "true"));
    await user.click(screen.getByRole("button", { name: "画布背景" }));
    const pad = await screen.findByTestId("whiteboard-bg-sv");
    const hue = screen.getByTestId("whiteboard-bg-hue");
    const hexInput = screen.getByTestId("whiteboard-bg-hex");
    vi.spyOn(pad, "getBoundingClientRect").mockReturnValue(box(200, 100));
    vi.spyOn(hue, "getBoundingClientRect").mockReturnValue(box(200, 12));

    // Hue to 210 degrees, then saturation 80% and value 60% on the pad.
    fireEvent.pointerDown(hue, { button: 0, pointerId: 1, clientX: 50, clientY: 6 });
    fireEvent.pointerMove(hue, { pointerId: 1, clientX: 116.67, clientY: 6 });
    fireEvent.pointerUp(hue, { pointerId: 1, clientX: 116.67, clientY: 6 });
    fireEvent.pointerDown(pad, { button: 0, pointerId: 2, clientX: 20, clientY: 20 });
    fireEvent.pointerMove(pad, { pointerId: 2, clientX: 160, clientY: 40 });
    const live = hsvToHex({ h: 210, s: 0.8, v: 0.6 });
    expect(hexInput).toHaveValue(live);
    // Still dragging: drawn, not yet the board's background.
    expect(panel).toHaveAttribute(
      "data-canvas-background",
      expect.not.stringMatching(live)
    );
    fireEvent.pointerUp(pad, { pointerId: 2, clientX: 160, clientY: 40 });

    await waitFor(() => {
      expect(putDocs.at(-1)?.canvas.background).toBe(live);
    });
    expect(panel).toHaveAttribute("data-canvas-background", live);
    // Saves carry released colors only, never the positions in between.
    const saved = new Set<string>(putDocs.map((d) => d.canvas.background));
    saved.delete("default");
    saved.delete(live);
    expect(saved.size).toBeLessThanOrEqual(1);
    expect(validateBoard(putDocs.at(-1)).ok).toBe(true);
  });

  it("walks the board's items from the dock in reading order and names the focused one", async () => {
    const node = (id: string, title: string, x: number, y: number) => ({
      id,
      kind: "image" as const,
      title,
      x,
      y,
      w: 200,
      h: 160,
      natural_w: 1000,
      natural_h: 800,
      z_index: 1,
      locked: false,
      asset: {
        file_path: `/uploads/aaaaaaaaaaaaaaaaaaaaaa-${id}.png`,
        mime_type: "image/png",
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
    });
    const board: WhiteboardDocument = {
      ...createEmptyBoard({
        id: "wb_nav",
        title: "系列探索",
        conversationId: "cnv1_nav",
        nowMs: BASE_TS,
      }),
      // Stored out of reading order on purpose.
      nodes: [
        node("n_c", "第二行", 0, 400),
        node("n_b", "右上", 300, 10),
        node("n_a", "左上", 0, 0),
      ],
    };
    const mockApi: WhiteboardClient = {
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
              conversationId="cnv1_nav"
              boardId="wb_nav"
              whiteboardClient={mockApi}
            />
          </DraftSelectionsProvider>
        </CommaAuthContext.Provider>
      </CommaI18nProvider>
    );

    const user = userEvent.setup();
    const count = await screen.findByTestId("whiteboard-item-count");
    await waitFor(() => expect(count).toHaveTextContent("3"));
    expect(screen.queryByTestId("whiteboard-breadcrumb")).toBeNull();
    expect(screen.queryByTestId("whiteboard-breadcrumb-node")).toBeNull();

    const slider = screen.getByRole("slider", { name: "系列探索" });
    const next = screen.getByRole("button", { name: "下一项" });
    await user.click(next);
    expect(count).toHaveTextContent("1/3");
    expect(slider).toHaveAttribute("aria-valuetext", "左上");
    await user.click(next);
    expect(slider).toHaveAttribute("aria-valuetext", "右上");
    await user.click(next);
    expect(slider).toHaveAttribute("aria-valuetext", "第二行");
    expect(count).toHaveTextContent("3/3");
    // Wraps around both ways.
    await user.click(next);
    expect(count).toHaveTextContent("1/3");
    await user.click(screen.getByRole("button", { name: "上一项" }));
    expect(count).toHaveTextContent("3/3");

    expect(slider).toHaveValue("3");
    fireEvent.change(slider, { target: { value: "2" } });
    expect(slider).toHaveAttribute("aria-valuetext", "右上");
  });

  it("runs Remove BG and Upscale on image-ops at once, and a deleted card drops its request and its late answer", async () => {
    const board: WhiteboardDocument = {
      ...createEmptyBoard({
        id: "wb_ops",
        title: "斗篷外套视觉探索",
        conversationId: "cnv1_ops",
        nowMs: BASE_TS,
      }),
      nodes: [
        readyNode(
          "n_s1",
          "斗篷外套",
          0,
          0,
          "/uploads/aaaaaaaaaaaaaaaaaaaaaa-cloak.png"
        ),
        readyNode(
          "n_s2",
          "针织纹理",
          0,
          600,
          "/uploads/bbbbbbbbbbbbbbbbbbbbbb-knit.png"
        ),
      ],
    };
    const calls: {
      action: string;
      signal: AbortSignal;
      resolve: (path: string) => void;
    }[] = [];
    const runImageOp = vi.fn(
      (_ws: string, _board: string, req: { action: string }, signal?: AbortSignal) =>
        new Promise<{ file_path: string; mime_type: string; name: string }>(
          (resolve) => {
            calls.push({
              action: req.action,
              signal: signal!,
              resolve: (path) =>
                resolve({ file_path: path, mime_type: "image/png", name: "out.png" }),
            });
          }
        )
    );
    const saved: { doc: WhiteboardDocument | null } = { doc: null };
    const mockApi: WhiteboardClient = {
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
      runImageOp,
    };
    renderPanel(mockApi, "cnv1_ops", "wb_ops");
    const user = userEvent.setup();
    const count = await screen.findByTestId("whiteboard-item-count");
    await waitFor(() => expect(count).toHaveTextContent("2"));
    const next = screen.getByRole("button", { name: "下一项" });
    const prev = screen.getByRole("button", { name: "上一项" });

    // Remove BG on the first image, then Upscale on the second while the first still runs
    await user.click(next);
    await user.click(await screen.findByTestId("whiteboard-action-remove-bg"));
    await waitFor(() => expect(runImageOp).toHaveBeenCalledTimes(1));
    await user.click(next);
    expect(screen.getByRole("slider", { name: "斗篷外套视觉探索" })).toHaveAttribute(
      "aria-valuetext",
      "针织纹理"
    );
    await user.click(await screen.findByTestId("whiteboard-action-upscale"));
    await waitFor(() => expect(runImageOp).toHaveBeenCalledTimes(2));
    expect(calls.map((c) => c.action)).toEqual(["remove_bg", "upscale"]);

    // Two pure skeleton cards at once: accessible aria-label only, no visible status pill or Open task
    await waitFor(() =>
      expect(
        saved.doc?.nodes.filter((n) => n.pending_task?.status === "running")
      ).toHaveLength(2)
    );
    const statusLabels = screen
      .getAllByRole("status")
      .map((el) => el.getAttribute("aria-label"));
    expect(statusLabels).toContain("正在移除背景…");
    expect(statusLabels).toContain("正在超清放大…");
    expect(screen.queryByText("正在移除背景…")).toBeNull();
    expect(screen.queryByText("正在超清放大…")).toBeNull();
    expect(screen.queryByText("查看任务")).toBeNull();

    // Delete the Remove BG card: its request is aborted and its late answer lands nowhere
    await user.click(prev);
    await user.click(prev);
    fireEvent.keyDown(window, { key: "Backspace" });
    await waitFor(() => expect(calls[0]!.signal.aborted).toBe(true));
    expect(calls[1]!.signal.aborted).toBe(false);
    calls[0]!.resolve("/uploads/cccccccccccccccccccccc-late.png");
    calls[1]!.resolve("/uploads/dddddddddddddddddddddd-hd.png");
    await waitFor(() => {
      const hd = saved.doc?.nodes.find(
        (n) => n.asset.file_path === "/uploads/dddddddddddddddddddddd-hd.png"
      );
      expect(hd?.pending_task).toBeNull();
      expect(hd?.lineage.parent_node_id).toBe("n_s2");
    });
    expect(saved.doc?.nodes.some((n) => n.asset.file_path.endsWith("-late.png"))).toBe(
      false
    );
    expect(saved.doc?.nodes).toHaveLength(3);
  });

  it("turns edits a reload left running into failed cards with Retry, and Retry calls image-ops again", async () => {
    const fakeReg = createFakeRegistry();
    activeFakeRegistry = fakeReg.registry;
    const board: WhiteboardDocument = {
      ...createEmptyBoard({
        id: "wb_orphan",
        title: "刷新恢复",
        conversationId: "cnv1_orphan",
        nowMs: BASE_TS,
      }),
      nodes: [
        readyNode(
          "n_src",
          "斗篷外套",
          0,
          0,
          "/uploads/aaaaaaaaaaaaaaaaaaaaaa-cloak.png"
        ),
        {
          ...pendingNode("n_bg", "n_src", "remove_bg", "wb-op-orphan", 260, 0),
          // Past the 5-minute safety grace window relative to uiClock.now() so reload recovery marks it failed.
          updated_at_ms: 1_000_000_000_000,
        },
        {
          ...pendingNode("n_qe", "n_src", "quick_edit", "wb-edit-orphan", 520, 0),
          updated_at_ms: 1_000_000_000_000,
        },
      ],
    };
    const saved: { doc: WhiteboardDocument | null } = { doc: null };
    const runImageOp = vi.fn(async () => ({
      file_path: "/uploads/eeeeeeeeeeeeeeeeeeeeee-nobg.png",
      mime_type: "image/png",
      name: "nobg.png",
    }));
    const mockApi: WhiteboardClient = {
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
      runImageOp,
    };
    renderPanel(mockApi, "cnv1_orphan", "wb_orphan");

    // Neither has a request (or a message in the Task) behind it any more; cold load stays silent until clicked
    await waitFor(() => {
      const statuses = saved.doc?.nodes.map((n) => n.pending_task?.status ?? null);
      expect(statuses).toEqual([null, "failed", "failed"]);
    });
    expect(screen.queryByTestId("whiteboard-failed-toast")).toBeNull();
    expect(screen.queryByText("查看任务")).toBeNull();

    // Click failed card n_bg (at x=260, y=0, w=220, h=220) to surface the failed toast
    const canvas = screen.getByTestId("whiteboard-canvas");
    fireEvent.pointerDown(canvas, {
      button: 0,
      pointerId: 1,
      clientX: 350,
      clientY: 100,
    });
    fireEvent.pointerUp(canvas, {
      button: 0,
      pointerId: 1,
      clientX: 350,
      clientY: 100,
    });

    const retryBtn = await screen.findByTestId("whiteboard-failed-toast-retry");
    expect(retryBtn.textContent).toContain("重试");
    expect(screen.queryByTestId("whiteboard-failed-toast-delete")).toBeNull();
    fireEvent.click(retryBtn);
    await waitFor(() =>
      expect(runImageOp).toHaveBeenCalledWith(
        "ws_1",
        "wb_orphan",
        expect.objectContaining({
          action: "remove_bg",
          source_node_id: "n_src",
          task_conversation_id: "cnv1_orphan",
        }),
        expect.any(AbortSignal)
      )
    );
    await waitFor(() => {
      const bg = saved.doc?.nodes.find((n) => n.id === "n_bg");
      expect(bg?.pending_task).toBeNull();
      expect(bg?.asset.file_path).toBe("/uploads/eeeeeeeeeeeeeeeeeeeeee-nobg.png");
    });
    expect(screen.queryByTestId("whiteboard-failed-toast")).toBeNull();
  });

  it("runs Quick edit silently via image-ops without inserting any Chat message", async () => {
    const fakeReg = createFakeRegistry();
    activeFakeRegistry = fakeReg.registry;
    const board: WhiteboardDocument = {
      ...createEmptyBoard({
        id: "wb_qe",
        title: "斗篷外套视觉探索",
        conversationId: "cnv1_task",
        nowMs: BASE_TS,
      }),
      nodes: [
        readyNode(
          "n_src",
          "斗篷外套",
          0,
          0,
          "/uploads/aaaaaaaaaaaaaaaaaaaaaa-cloak.png"
        ),
      ],
    };
    const saved: { doc: WhiteboardDocument | null } = { doc: null };
    const pinMessageAttachment = vi.fn();
    const runImageOp = vi.fn(async () => ({
      file_path: "/uploads/ffffffffffffffffffffff-blue.png",
      mime_type: "image/png",
      name: "blue.png",
    }));
    const mockApi: WhiteboardClient = {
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
      uploadGroupFile: vi.fn(),
      fetchGroupFileBlob: vi.fn(async (_g: string, path: string) =>
        path.endsWith("-cloak.png")
          ? new Blob([new Uint8Array([1, 2, 3])], { type: "image/png" })
          : null
      ),
      runImageOp,
    };
    renderPanel(mockApi, "cnv1_task", "wb_qe");
    const user = userEvent.setup();
    const count = await screen.findByTestId("whiteboard-item-count");
    await waitFor(() => expect(count).toHaveTextContent("1"));
    await user.click(screen.getByRole("button", { name: "下一项" }));
    await user.click(await screen.findByTestId("whiteboard-action-quick-edit"));
    const form = await screen.findByTestId("whiteboard-quick-edit-form");
    fireEvent.change(form.querySelector("input")!, {
      target: { value: "改成雾蓝羊毛质地" },
    });
    fireEvent.submit(form);

    // Quick edit runs directly via image-ops and NEVER sends a message into Chat
    await waitFor(() => expect(runImageOp).toHaveBeenCalledTimes(1));
    expect(fakeReg.sends).toHaveLength(0);
    expect(runImageOp).toHaveBeenCalledWith(
      "ws_1",
      "wb_qe",
      expect.objectContaining({
        action: "quick_edit",
        prompt: "改成雾蓝羊毛质地",
        source_node_id: "n_src",
        source_file_path: "/uploads/aaaaaaaaaaaaaaaaaaaaaa-cloak.png",
        task_conversation_id: "cnv1_task",
        node_id: expect.any(String),
      }),
      expect.any(AbortSignal)
    );
    await waitFor(() => {
      const card = saved.doc?.nodes.find(
        (n) => n.asset.file_path === "/uploads/ffffffffffffffffffffff-blue.png"
      );
      expect(card).toBeDefined();
      expect(card?.pending_task).toBeNull();
    });
  });

  it("keeps the top of the canvas free of a persistent breadcrumb pill in normal state and fits view from the bottom dock", async () => {
    const board: WhiteboardDocument = {
      ...createEmptyBoard({
        id: "wb_pill",
        title: "斗篷外套视觉探索",
        conversationId: "cnv1_pill",
        nowMs: BASE_TS,
      }),
      nodes: [
        readyNode(
          "n_src",
          "斗篷外套",
          0,
          0,
          "/uploads/aaaaaaaaaaaaaaaaaaaaaa-cloak.png"
        ),
      ],
    };
    const mockApi: WhiteboardClient = {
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
      fetchGroupFileBlob: vi.fn(async () => null),
      runImageOp: vi.fn(),
    };
    renderPanel(mockApi, "cnv1_pill", "wb_pill");
    const user = userEvent.setup();
    const count = await screen.findByTestId("whiteboard-item-count");
    await waitFor(() => expect(count).toHaveTextContent("1"));
    expect(screen.queryByTestId("whiteboard-breadcrumb")).toBeNull();
    expect(screen.queryByTestId("whiteboard-title")).toBeNull();
    expect(screen.queryByTestId("whiteboard-collab-status-reconnecting")).toBeNull();
    expect(screen.queryByTestId("whiteboard-collab-status-readonly")).toBeNull();

    await user.click(screen.getByRole("button", { name: "下一项" }));
    expect(screen.queryByTestId("whiteboard-breadcrumb")).toBeNull();
    expect(screen.getByRole("slider", { name: "斗篷外套视觉探索" })).toHaveAttribute(
      "aria-valuetext",
      "斗篷外套"
    );

    await user.click(screen.getByTestId("whiteboard-fit-view"));
    expect(screen.queryByRole("menu")).toBeNull();
    expect(screen.queryByText("新建白板")).toBeNull();
    expect(screen.queryByText("删除白板")).toBeNull();
    expect(screen.queryByText("切换白板")).toBeNull();
  });

  it("P1-7 & P1-6: uploads cropped image with board-scoped prefix wb-crop-<boardId>-<nodeId>.png and runs split_layers silently via image-ops", async () => {
    const croppedNode: WhiteboardNode = {
      ...readyNode(
        "n_crop_1",
        "斗篷外套",
        0,
        0,
        "/uploads/aaaaaaaaaaaaaaaaaaaaaa-cloak.png"
      ),
      crop: { u0: 0.1, v0: 0.1, u1: 0.9, v1: 0.9 },
    };
    const board: WhiteboardDocument = {
      ...createEmptyBoard({
        id: "wb_crop_scope",
        title: "Crop Scope",
        conversationId: "cnv1_crop",
        nowMs: BASE_TS,
      }),
      nodes: [croppedNode],
    };

    const uploadGroupFile = vi.fn(async (_g: string, _b: Blob, name: string) => ({
      path: `/uploads/cccccccccccccccccccccc-${name}`,
      name,
      size: 256,
    }));
    const runImageOp = vi.fn(async () => ({
      file_path: "/uploads/dddddddddddddddddddddd-split.png",
      mime_type: "image/png",
      name: "split.png",
    }));

    const origCreateImageBitmap = globalThis.createImageBitmap;
    vi.stubGlobal(
      "createImageBitmap",
      vi.fn(async () => ({ width: 640, height: 640, close: vi.fn() }))
    );
    const getContextSpy = vi
      .spyOn(HTMLCanvasElement.prototype, "getContext")
      .mockImplementation(function (this: HTMLCanvasElement) {
        if (this.isConnected) return null;
        return { drawImage: vi.fn() } as unknown as CanvasRenderingContext2D;
      });
    const toBlobSpy = vi
      .spyOn(HTMLCanvasElement.prototype, "toBlob")
      .mockImplementation((cb: BlobCallback) => {
        cb(new Blob([new Uint8Array([137, 80, 78, 71])], { type: "image/png" }));
      });

    try {
      const mockApi: WhiteboardClient = {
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
        uploadGroupFile,
        fetchGroupFileBlob: vi.fn(blob),
        runImageOp,
      };

      renderPanel(mockApi, "cnv1_crop", "wb_crop_scope");
      const user = userEvent.setup();
      await waitFor(() =>
        expect(screen.getByTestId("whiteboard-item-count")).toHaveTextContent("1")
      );
      await user.click(screen.getByRole("button", { name: "下一项" }));
      await user.click(await screen.findByTestId("whiteboard-action-more"));
      await user.click(await screen.findByText("拆图层"));

      await waitFor(() => {
        expect(uploadGroupFile).toHaveBeenCalledWith(
          "grp_1",
          expect.any(Blob),
          "wb-crop-wb_crop_scope-n_crop_1.png"
        );
      });
      await waitFor(() => {
        expect(runImageOp).toHaveBeenCalledWith(
          "ws_1",
          "wb_crop_scope",
          expect.objectContaining({
            action: "split_layers",
            source_node_id: "n_crop_1",
            source_file_path:
              "/uploads/cccccccccccccccccccccc-wb-crop-wb_crop_scope-n_crop_1.png",
          }),
          expect.any(AbortSignal)
        );
      });
    } finally {
      getContextSpy.mockRestore();
      toBlobSpy.mockRestore();
      if (origCreateImageBitmap) {
        vi.stubGlobal("createImageBitmap", origCreateImageBitmap);
      } else {
        vi.unstubAllGlobals();
      }
    }
  });

  it("P1-9: consumes multi-layer split_layers response into placeholder + adjacent sibling cards", async () => {
    const srcNode = readyNode(
      "n_split_src",
      "Poster",
      0,
      0,
      "/uploads/aaaaaaaaaaaaaaaaaaaaaa-poster.png"
    );
    const board: WhiteboardDocument = {
      ...createEmptyBoard({
        id: "wb_split_multi",
        title: "Split Multi",
        conversationId: "cnv1_split",
        nowMs: BASE_TS,
      }),
      nodes: [srcNode],
    };

    const savedBoards: WhiteboardDocument[] = [];
    const runImageOp = vi.fn(async () => ({
      file_path: "/uploads/dddddddddddddddddddddd-fg.png",
      mime_type: "image/png",
      name: "fg.png",
      action: "split_layers" as const,
      layers: [
        {
          label: "foreground",
          file_path: "/uploads/dddddddddddddddddddddd-fg.png",
          mime_type: "image/png",
          name: "fg.png",
        },
        {
          label: "background",
          file_path: "/uploads/eeeeeeeeeeeeeeeeeeeeee-bg.png",
          mime_type: "image/png",
          name: "bg.png",
        },
      ],
    }));

    const origCreateImageBitmap = globalThis.createImageBitmap;
    vi.stubGlobal(
      "createImageBitmap",
      vi.fn(async () => ({ width: 640, height: 640, close: vi.fn() }))
    );
    try {
      const mockApi: WhiteboardClient = {
        getWhiteboard: vi.fn(async () => ({
          kind: "ok" as const,
          board,
          revision: "rev_1",
        })),
        putWhiteboard: vi.fn(async (_g, b) => {
          savedBoards.push(b);
          return {
            kind: "ok" as const,
            board: b,
            revision: `rev_${savedBoards.length + 1}`,
          };
        }),
        pinMessageAttachment: vi.fn(),
        uploadGroupFile: vi.fn(),
        fetchGroupFileBlob: vi.fn(blob),
        runImageOp,
      };

      renderPanel(mockApi, "cnv1_split", "wb_split_multi");
      const user = userEvent.setup();
      await waitFor(() =>
        expect(screen.getByTestId("whiteboard-item-count")).toHaveTextContent("1")
      );
      await user.click(screen.getByRole("button", { name: "下一项" }));
      await user.click(await screen.findByTestId("whiteboard-action-more"));
      await user.click(await screen.findByText("拆图层"));

      await waitFor(() => {
        const latest = savedBoards[savedBoards.length - 1];
        expect(latest?.nodes).toHaveLength(3);
      });
      const finalNodes = savedBoards[savedBoards.length - 1]!.nodes;
      const paths = finalNodes.map((n) => n.asset.file_path);
      expect(paths).toContain("/uploads/dddddddddddddddddddddd-fg.png");
      expect(paths).toContain("/uploads/eeeeeeeeeeeeeeeeeeeeee-bg.png");
      const derived = finalNodes.filter((n) => n.id !== "n_split_src");
      expect(derived.every((n) => n.pending_task === null && Boolean(n.hlc))).toBe(
        true
      );
    } finally {
      if (origCreateImageBitmap) {
        vi.stubGlobal("createImageBitmap", origCreateImageBitmap);
      } else {
        vi.unstubAllGlobals();
      }
    }
  });

  it("deduplicates repeated Open in Whiteboard by (source_message_id, source_attachment_index) and places new cards in the current viewport center without snapping the camera", async () => {
    const board: WhiteboardDocument = {
      ...createEmptyBoard({
        id: "wb_vp_center",
        title: "Viewport Center",
        conversationId: "cnv1_vp",
        nowMs: BASE_TS,
      }),
      camera: { x: -500, y: -300, zoom: 0.75 },
    };
    const saved: { doc: WhiteboardDocument | null } = { doc: null };
    const mockApi: WhiteboardClient = {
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

    renderPanel(mockApi, "cnv1_vp", "wb_vp_center");
    await screen.findByTestId("whiteboard-dock");

    // 1st click: places new card at the center of the current camera viewport (not at (0, 0)).
    act(() => {
      enqueueIncomingWhiteboardImage({
        id: "inc-1",
        groupId: "grp_1",
        conversationId: "cnv1_vp",
        boardId: "wb_vp_center",
        title: "Poster",
        asset: {
          file_path: "/uploads/1111111111111111111111-poster-a.png",
          mime_type: "image/png",
          source_conversation_id: "cnv1_vp",
          source_message_id: "msg_poster",
          source_attachment_index: 0,
        },
        naturalWidth: 400,
        naturalHeight: 300,
      });
    });

    await waitFor(() =>
      expect(screen.getByTestId("whiteboard-item-count")).toHaveTextContent("1")
    );
    await waitFor(() => expect(saved.doc?.nodes).toHaveLength(1));
    const placed = saved.doc!.nodes[0]!;
    // Camera was { x: -500, y: -300, zoom: 0.75 }; card must not be forced to origin (0, 0)
    expect(placed.x).toBeGreaterThan(500);
    expect(placed.y).toBeGreaterThan(300);

    // 2nd click on the SAME message attachment with a NEW random file_path: MUST NOT duplicate!
    act(() => {
      enqueueIncomingWhiteboardImage({
        id: "inc-2",
        groupId: "grp_1",
        conversationId: "cnv1_vp",
        boardId: "wb_vp_center",
        title: "Poster",
        asset: {
          file_path: "/uploads/2222222222222222222222-poster-b.png",
          mime_type: "image/png",
          source_conversation_id: "cnv1_vp",
          source_message_id: "msg_poster",
          source_attachment_index: 0,
        },
        naturalWidth: 400,
        naturalHeight: 300,
      });
    });

    expect(screen.getByTestId("whiteboard-item-count")).toHaveTextContent("1");
    expect(saved.doc?.nodes).toHaveLength(1);
  });

  it("renders FloatingToolbar Quick edit unpressed by default and toggles pressed only when open", async () => {
    const user = userEvent.setup();
    render(
      <CommaI18nProvider locale="en">
        <FloatingToolbar
          anchor={{ x: 100, y: 120, w: 200, h: 150, viewportW: 800, viewportH: 600 }}
          selectedCount={1}
          canCrop
          onEditAction={vi.fn()}
          onStartCrop={vi.fn()}
          onDownload={vi.fn()}
          onSendToChat={vi.fn()}
        />
      </CommaI18nProvider>
    );

    const quickEditBtn = screen.getByTestId("whiteboard-action-quick-edit");
    expect(quickEditBtn).toHaveAttribute("aria-pressed", "false");
    expect(screen.queryByTestId("whiteboard-quick-edit-form")).toBeNull();

    await user.click(quickEditBtn);
    expect(quickEditBtn).toHaveAttribute("aria-pressed", "true");
    expect(screen.getByTestId("whiteboard-quick-edit-form")).toBeVisible();
  });

  it("allows dragging CanvasBackgroundPicker SV and Hue handles directly from their corners/ends", async () => {
    const onPreview = vi.fn();
    const onChange = vi.fn();
    const user = userEvent.setup();
    render(
      <CommaI18nProvider locale="en">
        <CanvasBackgroundPicker
          background="#FFFFFF"
          theme="light"
          onChange={onChange}
          onPreview={onPreview}
        />
      </CommaI18nProvider>
    );

    await user.click(screen.getByTestId("whiteboard-bg-trigger"));
    const svBox = await screen.findByTestId("whiteboard-bg-sv");
    const svHandle = screen.getByTestId("whiteboard-bg-sv-handle");
    const hueBar = screen.getByTestId("whiteboard-bg-hue");
    const hueHandle = screen.getByTestId("whiteboard-bg-hue-handle");

    vi.spyOn(svBox, "getBoundingClientRect").mockReturnValue({
      left: 0,
      top: 0,
      width: 200,
      height: 100,
      right: 200,
      bottom: 100,
      x: 0,
      y: 0,
      toJSON: () => ({}),
    });
    vi.spyOn(hueBar, "getBoundingClientRect").mockReturnValue({
      left: 0,
      top: 0,
      width: 200,
      height: 12,
      right: 200,
      bottom: 12,
      x: 0,
      y: 0,
      toJSON: () => ({}),
    });

    // PointerDown directly on the SV handle sitting at top-left corner (0, 0), drag to (100, 50)
    fireEvent.pointerDown(svHandle, {
      button: 0,
      clientX: -3,
      clientY: -3,
      pointerId: 1,
    });
    fireEvent.pointerMove(svBox, {
      button: 0,
      clientX: 100,
      clientY: 50,
      pointerId: 1,
    });
    fireEvent.pointerUp(svBox, { button: 0, clientX: 100, clientY: 50, pointerId: 1 });
    expect(onPreview).toHaveBeenCalled();
    expect(onChange).toHaveBeenCalled();

    onPreview.mockClear();
    onChange.mockClear();

    // PointerDown directly on the Hue handle sitting at left end (0%), drag to middle (100px = 180deg)
    fireEvent.pointerDown(hueHandle, {
      button: 0,
      clientX: -2,
      clientY: 6,
      pointerId: 2,
    });
    fireEvent.pointerMove(hueBar, {
      button: 0,
      clientX: 100,
      clientY: 6,
      pointerId: 2,
    });
    fireEvent.pointerUp(hueBar, { button: 0, clientX: 100, clientY: 6, pointerId: 2 });
    expect(onPreview).toHaveBeenCalled();
  });

  it("updates canvas cursor imperatively on selection corner hover without React re-renders", async () => {
    const board: WhiteboardDocument = {
      ...createEmptyBoard({
        id: "wb_cursor_dom",
        title: "Cursor DOM",
        conversationId: "cnv1_cur_dom",
        nowMs: BASE_TS,
      }),
      camera: { x: 0, y: 0, zoom: 1 },
      nodes: [
        readyNode("n_box", "Box", 100, 100, "/uploads/aaaaaaaaaaaaaaaaaaaaaa-box.png"),
      ],
    };
    const mockApi: WhiteboardClient = {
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
      fetchGroupFileBlob: vi.fn(async () => null),
      runImageOp: vi.fn(),
    };

    const user = userEvent.setup();
    renderPanel(mockApi, "cnv1_cur_dom", "wb_cursor_dom");
    const count = await screen.findByTestId("whiteboard-item-count");
    await waitFor(() => expect(count).toHaveTextContent("1"));
    await user.click(screen.getByRole("button", { name: "下一项" }));

    const canvas = screen.getByTestId("whiteboard-canvas");
    vi.spyOn(canvas, "getBoundingClientRect").mockReturnValue({
      left: 0,
      top: 0,
      width: 800,
      height: 600,
      right: 800,
      bottom: 600,
      x: 0,
      y: 0,
      toJSON: () => ({}),
    });

    // SE corner of (100, 100, 200, 200) is at (300, 300) -> nwse-resize
    fireEvent.pointerMove(canvas, { clientX: 300, clientY: 300 });
    expect(canvas.style.cursor).toBe("nwse-resize");
    // NE corner is at (300, 100) -> nesw-resize
    fireEvent.pointerMove(canvas, { clientX: 300, clientY: 100 });
    expect(canvas.style.cursor).toBe("nesw-resize");
    // Leaving canvas resets cursor to default
    fireEvent.pointerLeave(canvas);
    expect(canvas.style.cursor).toBe("default");
  });

  it("detects JPEG/PNG/WebP/GIF magic bytes and normalizes extensions so JPEGs are never uploaded as .png", () => {
    const jpegBytes = new Uint8Array([0xff, 0xd8, 0xff, 0xe0, 0x00, 0x10]);
    const pngBytes = new Uint8Array([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]);
    const webpBytes = new Uint8Array([
      0x52, 0x49, 0x46, 0x46, 0x00, 0x00, 0x00, 0x00, 0x57, 0x45, 0x42, 0x50,
    ]);
    const gifBytes = new Uint8Array([0x47, 0x49, 0x46, 0x38, 0x39, 0x61]);

    expect(detectImageMimeFromBytes(jpegBytes)).toBe("image/jpeg");
    expect(detectImageMimeFromBytes(pngBytes)).toBe("image/png");
    expect(detectImageMimeFromBytes(webpBytes)).toBe("image/webp");
    expect(detectImageMimeFromBytes(gifBytes)).toBe("image/gif");

    expect(normalizeImageUploadName("cute-orange-kitten.png", "image/jpeg")).toBe(
      "cute-orange-kitten.jpg"
    );
    expect(normalizeImageUploadName("", "image/png")).toBe("image.png");
    expect(normalizeImageUploadName("image", "image/webp")).toBe("image.webp");
  });

  it("auto-returns newly arrived Assistant reply images to the right of the Send-to-Chat source node without replaying history", async () => {
    type Listener = () => void;
    const listeners = new Set<Listener>();
    let messages: Array<{
      messageId: string;
      role: string;
      createdAt: number;
      attachments: Array<{
        blockType: string;
        fileName: string;
        mediaType: string;
        attachmentIndex: number;
      }>;
    }> = [
      {
        messageId: "msg_old_history",
        role: "assistant",
        createdAt: BASE_TS - 10_000,
        attachments: [
          {
            blockType: "image",
            fileName: "old.png",
            mediaType: "image/png",
            attachmentIndex: 0,
          },
        ],
      },
    ];
    activeFakeRegistry = {
      retain: () => ({
        channel: {
          getSnapshot: () => ({ messages, status: "ready" }),
          subscribe: (fn: Listener) => {
            listeners.add(fn);
            return () => listeners.delete(fn);
          },
        },
        release: () => {},
      }),
    } as unknown as ReturnType<typeof createFakeRegistry>["registry"];

    const board: WhiteboardDocument = {
      ...createEmptyBoard({
        id: "wb_auto_return",
        title: "Auto Return",
        conversationId: "cnv1_ar",
        nowMs: BASE_TS,
      }),
      nodes: [
        readyNode(
          "n_src",
          "Source",
          100,
          100,
          "/uploads/aaaaaaaaaaaaaaaaaaaaaa-src.png"
        ),
      ],
    };
    const saved: { doc: WhiteboardDocument | null } = { doc: null };
    const pinMessageAttachment = vi.fn(async () => ({
      path: "/uploads/bbbbbbbbbbbbbbbbbbbbbb-reply.jpg",
      name: "reply.jpg",
      size: 6,
    }));
    const mockApi: WhiteboardClient = {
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
      uploadGroupFile: vi.fn(),
      fetchGroupFileBlob: vi.fn(
        async () =>
          new Blob([new Uint8Array([0xff, 0xd8, 0xff, 0xe0, 0x00, 0x10])], {
            type: "image/jpeg",
          })
      ),
      runImageOp: vi.fn(),
    };

    const origCreateImageBitmap = globalThis.createImageBitmap;
    vi.stubGlobal("createImageBitmap", async () => ({
      width: 640,
      height: 480,
      close: () => {},
    }));
    recordWhiteboardSendToChat("cnv1_ar", "wb_auto_return", "n_src", BASE_TS);
    try {
      renderPanel(mockApi, "cnv1_ar", "wb_auto_return");
      await waitFor(() =>
        expect(screen.getByTestId("whiteboard-item-count")).toHaveTextContent("1")
      );
      // Historical assistant message was NOT replayed
      expect(pinMessageAttachment).not.toHaveBeenCalled();

      // Emit a new assistant reply carrying an image
      messages = [
        ...messages,
        {
          messageId: "msg_new_reply",
          role: "assistant",
          createdAt: BASE_TS + 2_000,
          attachments: [
            {
              blockType: "image",
              fileName: "edited.jpg",
              mediaType: "image/jpeg",
              attachmentIndex: 0,
            },
          ],
        },
      ];
      act(() => {
        for (const fn of listeners) fn();
      });

      await waitFor(() => expect(pinMessageAttachment).toHaveBeenCalledTimes(1));
      await waitFor(() =>
        expect(screen.getByTestId("whiteboard-item-count")).toHaveTextContent("2")
      );
      await waitFor(() => expect(saved.doc?.nodes).toHaveLength(2));
      const derived = saved.doc!.nodes.find((n) => n.id !== "n_src")!;
      expect(derived.lineage.parent_node_id).toBe("n_src");
      expect(derived.x).toBeGreaterThan(100 + 200);
      expect(derived.asset.mime_type).toBe("image/jpeg");

      // Duplicate snapshot notification does not duplicate the returned card
      act(() => {
        for (const fn of listeners) fn();
      });
      expect(pinMessageAttachment).toHaveBeenCalledTimes(1);
    } finally {
      clearWhiteboardSendToChat("cnv1_ar", "wb_auto_return");
      if (origCreateImageBitmap) {
        vi.stubGlobal("createImageBitmap", origCreateImageBitmap);
      } else {
        vi.unstubAllGlobals();
      }
    }
  });

  it("streams >9.5MB pasted images via uploadGroupFileStream and never persists local wb-drop placeholders on failure", async () => {
    const origCreateImageBitmap = globalThis.createImageBitmap;
    vi.stubGlobal("createImageBitmap", async () => ({
      width: 1200,
      height: 900,
      close: () => {},
    }));
    try {
      const board = createEmptyBoard({
        id: "wb_paste_stream",
        title: "Paste Stream",
        conversationId: "cnv1_ps",
        nowMs: BASE_TS,
      });
      const putCalls: WhiteboardDocument[] = [];
      const uploadGroupFile = vi.fn(async () => {
        throw new Error("should use stream for >9.5MB");
      });
      let resolveStreamCalled!: () => void;
      const streamCalled = new Promise<void>((resolve) => {
        resolveStreamCalled = resolve;
      });
      const uploadGroupFileStream = vi.fn(async () => {
        resolveStreamCalled();
        return {
          path: "/uploads/cccccccccccccccccccccc-retina.png",
          name: "retina.png",
          size: LARGE_IMAGE_STREAM_THRESHOLD_BYTES + 100,
        };
      });
      const mockApi: WhiteboardClient = {
        getWhiteboard: vi.fn(async () => ({
          kind: "ok" as const,
          board,
          revision: "rev_1",
        })),
        putWhiteboard: vi.fn(async (_g, b) => {
          putCalls.push(b);
          return {
            kind: "ok" as const,
            board: b,
            revision: `rev_${putCalls.length + 1}`,
          };
        }),
        pinMessageAttachment: vi.fn(),
        uploadGroupFile,
        uploadGroupFileStream,
        fetchGroupFileBlob: vi.fn(async () => null),
        runImageOp: vi.fn(),
      };

      renderPanel(mockApi, "cnv1_ps", "wb_paste_stream");
      await waitFor(() =>
        expect(screen.getByTestId("whiteboard-panel")).toHaveAttribute(
          "data-board-ready",
          "true"
        )
      );

      // Large PNG (>9.5MB) pasted with empty filename -> normalized to image.png and streamed!
      const largeBytes = new Uint8Array(LARGE_IMAGE_STREAM_THRESHOLD_BYTES + 16);
      largeBytes[0] = 0x89;
      largeBytes[1] = 0x50;
      largeBytes[2] = 0x4e;
      largeBytes[3] = 0x47;
      const largeFile = new File([largeBytes], "", { type: "image/png" });
      const pasteEvt = new Event("paste", {
        bubbles: true,
        cancelable: true,
      }) as unknown as ClipboardEvent;
      Object.defineProperty(pasteEvt, "clipboardData", {
        value: { files: [largeFile], items: [] },
      });
      act(() => {
        screen.getByTestId("whiteboard-panel").focus();
        window.dispatchEvent(pasteEvt);
      });

      // Wait for the real event rather than waitFor(): the test fake clock
      // burns all waitFor ticks before WebCrypto finishes hashing 9.5 MB.
      await streamCalled;
      expect(uploadGroupFileStream).toHaveBeenCalledTimes(1);
      expect(uploadGroupFileStream).toHaveBeenCalledWith(
        "grp_1",
        expect.any(Blob),
        "image.png"
      );
      expect(uploadGroupFile).not.toHaveBeenCalled();

      // Every persisted snapshot contains ONLY committed nodes (never local wb-drop-* placeholders)
      await waitFor(() => expect(putCalls.length).toBeGreaterThanOrEqual(1));
      for (const persisted of putCalls) {
        expect(
          persisted.nodes.some((n) => n.pending_task?.task_id.startsWith("wb-drop-"))
        ).toBe(false);
      }
    } finally {
      if (origCreateImageBitmap) {
        vi.stubGlobal("createImageBitmap", origCreateImageBitmap);
      } else {
        vi.unstubAllGlobals();
      }
    }
  });

  it("hides Retry on failed derived card whose reference node is missing and no in-memory snapshot exists", async () => {
    const failedOrphan: WhiteboardNode = {
      ...pendingNode(
        "n_orphan_fail",
        "n_deleted_parent",
        "quick_edit",
        "wb-op-1",
        260,
        0
      ),
      pending_task: {
        task_id: "wb-op-1",
        action: "quick_edit",
        status: "failed",
        prompt: "restyle",
        error: "failed",
      },
    };
    const board: WhiteboardDocument = {
      ...createEmptyBoard({
        id: "wb_no_parent_retry",
        title: "No Parent Retry",
        conversationId: "cnv1_npr",
        nowMs: BASE_TS,
      }),
      nodes: [failedOrphan],
    };
    const savedDocs: WhiteboardDocument[] = [];
    const mockApi: WhiteboardClient = {
      getWhiteboard: vi.fn(async () => ({
        kind: "ok" as const,
        board,
        revision: "rev_1",
      })),
      putWhiteboard: vi.fn(async (_g, b) => {
        savedDocs.push(b);
        return { kind: "ok" as const, board: b, revision: "rev_2" };
      }),
      pinMessageAttachment: vi.fn(),
      uploadGroupFile: vi.fn(),
      fetchGroupFileBlob: vi.fn(async () => null),
      runImageOp: vi.fn(),
    };

    renderPanel(mockApi, "cnv1_npr", "wb_no_parent_retry");
    await screen.findByTestId("whiteboard-dock");
    // Cold-loaded failed card stays silent until selected.
    expect(screen.queryByTestId("whiteboard-failed-toast")).toBeNull();

    // Click failed card (x=260, y=0, w=220, h=220) to surface the toast.
    const canvas = screen.getByTestId("whiteboard-canvas");
    fireEvent.pointerDown(canvas, {
      button: 0,
      pointerId: 1,
      clientX: 350,
      clientY: 100,
    });
    fireEvent.pointerUp(canvas, {
      button: 0,
      pointerId: 1,
      clientX: 350,
      clientY: 100,
    });

    await screen.findByTestId("whiteboard-failed-toast");
    // Retry is hidden when parent is gone and no in-memory source snapshot exists; toast shows label + Dismiss only.
    expect(screen.getByTestId("whiteboard-failed-toast-label").textContent).toBe(
      "failed"
    );
    expect(screen.queryByTestId("whiteboard-failed-toast-retry")).toBeNull();
    expect(screen.queryByTestId("whiteboard-failed-toast-delete")).toBeNull();
    expect(screen.getByTestId("whiteboard-failed-toast-dismiss")).toBeVisible();

    // Keyboard Backspace still deletes the selected failed card and dismisses the toast.
    fireEvent.keyDown(window, { key: "Backspace" });
    await waitFor(() => {
      expect(screen.queryByTestId("whiteboard-failed-toast")).toBeNull();
      expect(savedDocs.some((d) => d.nodes.length === 0)).toBe(true);
    });
  });

  it("keeps failed toast centered above dock at 9% zoom with zero wheel re-renders, supports dismiss/re-open, and yields to crop mode", async () => {
    const parent = readyNode(
      "n_zoom_parent",
      "Source",
      -900,
      0,
      "/uploads/aaaaaaaaaaaaaaaaaaaaaa-zoom-parent.png"
    );
    const failedCard: WhiteboardNode = {
      ...pendingNode("n_zoom_fail", "n_zoom_parent", "remove_bg", "wb-op-zoom-1", 0, 0),
      w: 780,
      h: 1688,
      natural_w: 780,
      natural_h: 1688,
      pending_task: {
        task_id: "wb-op-zoom-1",
        action: "remove_bg",
        status: "failed",
        prompt: null,
        error: "Generation failed",
      },
    };
    const board: WhiteboardDocument = {
      ...createEmptyBoard({
        id: "wb_zoom_fail",
        title: "Zoom Toast Regression",
        conversationId: "cnv1_zoom_fail",
        nowMs: BASE_TS,
      }),
      camera: { x: 100, y: 20, zoom: 0.3 },
      nodes: [parent, failedCard],
    };
    const mockApi: WhiteboardClient = {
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
      fetchGroupFileBlob: vi.fn(async () => null),
      runImageOp: vi.fn(),
    };

    let renderCount = 0;
    render(
      <CommaI18nProvider locale="zh-CN">
        <CommaAuthContext.Provider value={createFakeAuth()}>
          <DraftSelectionsProvider>
            <Profiler
              id="WhiteboardPanelZoomToast"
              onRender={() => {
                renderCount += 1;
              }}
            >
              <WhiteboardPanel
                workspaceId="ws_1"
                groupId="grp_1"
                conversationId="cnv1_zoom_fail"
                boardId="wb_zoom_fail"
                whiteboardClient={mockApi}
              />
            </Profiler>
          </DraftSelectionsProvider>
        </CommaAuthContext.Provider>
      </CommaI18nProvider>
    );

    await screen.findByTestId("whiteboard-dock");
    expect(screen.queryByTestId("whiteboard-failed-toast")).toBeNull();

    const canvas = screen.getByTestId("whiteboard-canvas");
    // Click failed card (screen rect: x=100..334, y=20..526.4)
    fireEvent.pointerDown(canvas, {
      button: 0,
      pointerId: 1,
      clientX: 200,
      clientY: 200,
    });
    fireEvent.pointerUp(canvas, {
      button: 0,
      pointerId: 1,
      clientX: 200,
      clientY: 200,
    });

    const toastEl = await screen.findByTestId("whiteboard-failed-toast");
    expect(toastEl.style.bottom).toBe("66px");
    expect(screen.getByTestId("whiteboard-failed-toast-retry").textContent).toContain(
      "重试"
    );
    expect(screen.queryByTestId("whiteboard-failed-toast-delete")).toBeNull();

    const rendersBeforeZoom = renderCount;
    // Zoom out to ~9% zoom -> toast stays visible and interactive above dock with zero React re-renders.
    for (let i = 0; i < 6; i += 1) {
      fireEvent.wheel(canvas, {
        deltaY: 120,
        clientX: 200,
        clientY: 200,
        ctrlKey: true,
      });
    }
    expect(renderCount - rendersBeforeZoom).toBe(0);
    expect(screen.getByTestId("whiteboard-failed-toast")).toBeVisible();
    expect(screen.getByTestId("whiteboard-failed-toast-retry")).toBeVisible();
    expect(screen.getByTestId("whiteboard-failed-toast-dismiss")).toBeVisible();

    // Dismiss hides toast without deleting the card.
    fireEvent.click(screen.getByTestId("whiteboard-failed-toast-dismiss"));
    await waitFor(() => {
      expect(screen.queryByTestId("whiteboard-failed-toast")).toBeNull();
    });

    // Zoom back in, click empty canvas, then click the failed card again -> toast re-opens.
    for (let i = 0; i < 6; i += 1) {
      fireEvent.wheel(canvas, {
        deltaY: -120,
        clientX: 200,
        clientY: 200,
        ctrlKey: true,
      });
    }
    fireEvent.pointerDown(canvas, {
      button: 0,
      pointerId: 2,
      clientX: 600,
      clientY: 400,
    });
    fireEvent.pointerUp(canvas, {
      button: 0,
      pointerId: 2,
      clientX: 600,
      clientY: 400,
    });
    fireEvent.pointerDown(canvas, {
      button: 0,
      pointerId: 3,
      clientX: 200,
      clientY: 200,
    });
    fireEvent.pointerUp(canvas, {
      button: 0,
      pointerId: 3,
      clientX: 200,
      clientY: 200,
    });
    await screen.findByTestId("whiteboard-failed-toast");
  });

  it("yields failed toast to crop bar while cropping a ready card", async () => {
    const src = readyNode(
      "n_crop_src",
      "Source",
      0,
      0,
      "/uploads/aaaaaaaaaaaaaaaaaaaaaa-crop-src.png"
    );
    const board: WhiteboardDocument = {
      ...createEmptyBoard({
        id: "wb_crop_yield",
        title: "Crop Yield",
        conversationId: "cnv1_crop_yield",
        nowMs: BASE_TS,
      }),
      nodes: [src],
    };
    const mockApi: WhiteboardClient = {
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
      fetchGroupFileBlob: vi.fn(async () => null),
      runImageOp: vi.fn(async () => {
        throw new Error("Boom");
      }),
    };

    renderPanel(mockApi, "cnv1_crop_yield", "wb_crop_yield");
    await screen.findByTestId("whiteboard-dock");

    // Select source card and trigger Remove BG so a live failed card appears.
    const canvas = screen.getByTestId("whiteboard-canvas");
    fireEvent.pointerDown(canvas, {
      button: 0,
      pointerId: 1,
      clientX: 100,
      clientY: 100,
    });
    fireEvent.pointerUp(canvas, {
      button: 0,
      pointerId: 1,
      clientX: 100,
      clientY: 100,
    });
    const removeBgBtn = await screen.findByTestId("whiteboard-action-remove-bg");
    fireEvent.click(removeBgBtn);
    await screen.findByTestId("whiteboard-failed-toast");

    // Re-select source card and enter crop mode -> failed toast yields to crop bar.
    fireEvent.pointerDown(canvas, {
      button: 0,
      pointerId: 2,
      clientX: 100,
      clientY: 100,
    });
    fireEvent.pointerUp(canvas, {
      button: 0,
      pointerId: 2,
      clientX: 100,
      clientY: 100,
    });
    const cropBtn = await screen.findByTestId("whiteboard-action-crop");
    fireEvent.click(cropBtn);
    await screen.findByTestId("whiteboard-crop-bar");
    expect(screen.queryByTestId("whiteboard-failed-toast")).toBeNull();

    // Cancelling crop restores the live failed toast.
    fireEvent.click(screen.getByTestId("whiteboard-crop-cancel"));
    await screen.findByTestId("whiteboard-failed-toast");
  });

  it("compresses >1.5MB Retina PNGs to WebP only when >=35% smaller and deduplicates via bounded LRU cache", async () => {
    const smallPng = new Blob([new Uint8Array(1024)], { type: "image/png" });
    const smallOut = await maybeCompressRetinaPng(
      smallPng,
      "image/png",
      async () => new Blob([new Uint8Array(10)], { type: "image/webp" })
    );
    expect(smallOut.mime).toBe("image/png");

    const bigPng = new Blob(
      [new Uint8Array(RETINA_PNG_COMPRESS_THRESHOLD_BYTES + 100)],
      { type: "image/png" }
    );
    // >=35% savings with genuine image/webp -> adopts WebP
    const shrunk = await maybeCompressRetinaPng(
      bigPng,
      "image/png",
      async () => new Blob([new Uint8Array(200_000)], { type: "image/webp" })
    );
    expect(shrunk.mime).toBe("image/webp");

    // <35% savings -> keeps original PNG untouched
    const marginal = await maybeCompressRetinaPng(
      bigPng,
      "image/png",
      async () =>
        new Blob([new Uint8Array(RETINA_PNG_COMPRESS_THRESHOLD_BYTES - 100)], {
          type: "image/webp",
        })
    );
    expect(marginal.mime).toBe("image/png");

    // Bounded LRU cache evicts oldest entry
    const cache = new SessionUploadHashCache(2);
    cache.set("k1", "/uploads/1");
    cache.set("k2", "/uploads/2");
    expect(cache.get("k1")).toBe("/uploads/1");
    cache.set("k3", "/uploads/3");
    expect(cache.get("k2")).toBeUndefined();
    expect(cache.get("k1")).toBe("/uploads/1");
    expect(cache.get("k3")).toBe("/uploads/3");
  });
});

const blob = async () => new Blob([new Uint8Array([1])], { type: "image/png" });

function readyNode(
  id: string,
  title: string,
  x: number,
  y: number,
  filePath: string
): WhiteboardNode {
  return {
    id,
    kind: "image",
    title,
    x,
    y,
    w: 200,
    h: 200,
    natural_w: 640,
    natural_h: 640,
    z_index: 1,
    locked: false,
    asset: { file_path: filePath, mime_type: "image/png" },
    crop: { ...FULL_CROP },
    lineage: { parent_node_id: null, source_task_id: null, action: null, prompt: null },
    pending_task: null,
    updated_at_ms: BASE_TS,
  };
}

function pendingNode(
  id: string,
  parent: string,
  action: WhiteboardEditAction,
  taskId: string,
  x: number,
  y: number
): WhiteboardNode {
  return {
    ...readyNode(id, `${id} card`, x, y, ""),
    z_index: 2,
    lineage: {
      parent_node_id: parent,
      source_task_id: "cnv1_task",
      action,
      prompt: null,
    },
    pending_task: {
      task_id: taskId,
      action,
      status: "running",
      prompt: null,
      error: null,
    },
  };
}

function renderPanel(api: WhiteboardClient, conversationId: string, boardId: string) {
  return render(
    <CommaI18nProvider locale="zh-CN">
      <CommaAuthContext.Provider value={createFakeAuth()}>
        <DraftSelectionsProvider>
          <WhiteboardPanel
            workspaceId="ws_1"
            groupId="grp_1"
            conversationId={conversationId}
            boardId={boardId}
            whiteboardClient={api}
          />
        </DraftSelectionsProvider>
      </CommaAuthContext.Provider>
    </CommaI18nProvider>
  );
}
