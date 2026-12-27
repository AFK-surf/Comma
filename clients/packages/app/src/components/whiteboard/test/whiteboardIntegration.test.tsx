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
import { computeFloatingToolbarPosition, quickEditPlacement } from "../FloatingToolbar";
import { WhiteboardPanel } from "../WhiteboardPanel";
import { enqueueIncomingWhiteboardImage } from "../whiteboardStore";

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
      fetchGroupFileBlob: vi.fn(async () => null),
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
    fireEvent.click(removeBgBtn);

    // Retry and Delete appear on the failed card; Open task never does
    const retryBtn = await screen.findByTestId(/whiteboard-task-retry-/);
    expect(retryBtn).toBeTruthy();
    expect(screen.getByTestId(/whiteboard-task-delete-/)).toBeTruthy();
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
      expect(screen.queryByTestId(/whiteboard-task-retry-/)).toBeNull();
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

    // Now nudge selected local node -> triggers 2nd PUT; MUST still include n_from_other_tab!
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
    await screen.findByTestId("whiteboard-empty-state");
    const panel = screen.getByTestId("whiteboard-panel");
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
    await screen.findByTestId("whiteboard-empty-state");
    const panel = screen.getByTestId("whiteboard-panel");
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

    // Neither has a request (or a message in the Task) behind it any more
    await screen.findByTestId("whiteboard-task-retry-n_bg");
    await screen.findByTestId("whiteboard-task-retry-n_qe");
    await waitFor(() => {
      const statuses = saved.doc?.nodes.map((n) => n.pending_task?.status ?? null);
      expect(statuses).toEqual([null, "failed", "failed"]);
    });
    expect(screen.queryByText("查看任务")).toBeNull();

    fireEvent.click(screen.getByTestId("whiteboard-task-retry-n_bg"));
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
