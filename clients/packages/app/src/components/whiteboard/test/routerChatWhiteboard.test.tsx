import { createScriptedCore } from "@comma/test-utils/scripted-core";
import { render, screen, waitFor, within } from "@comma/test-utils/render";
import { fireEvent } from "@testing-library/react";
import {
  Outlet,
  RouterProvider,
  createMemoryHistory,
  createRootRoute,
  createRoute,
  createRouter,
} from "@tanstack/react-router";
import { afterEach, describe, expect, it, vi } from "vitest";
import { CommaI18nProvider } from "@comma/i18n/react";
import { defaultCommaClientSettings } from "@comma/native-bridge";
import type { ChatMessage, ConversationChannelState } from "@comma/core/chat";
import { StaticCommaClientSettingsProvider } from "../../commaClientSettings";
import {
  ChatSidebarProvider,
  useChatSidebar,
} from "../../chat-sidebar/ChatSidebarContext";
import {
  RouterChatFloatingProvider,
  useOptionalRouterChatFloatingActions,
  useOptionalRouterChatFloatingState,
} from "../../router-floating/RouterChatFloatingContext";
import {
  ConversationView,
  type ConversationViewActions,
} from "../../chat/conversation/ConversationView";
import { fixedDraftSource } from "../../chat/composer/conversationDraft";
import { defaultConversationBoardId } from "../engine/schema";
import {
  clearLoadedWhiteboardMediaKeys,
  subscribeIncomingVideoPosterPatches,
  subscribeIncomingWhiteboardImages,
  type IncomingWhiteboardImage,
  type IncomingWhiteboardVideoPosterPatch,
} from "../whiteboardStore";

afterEach(() => {
  clearLoadedWhiteboardMediaKeys(
    "grp_home",
    defaultConversationBoardId("cnv_target_task")
  );
});

function FloatingRouterObserver() {
  const floatingActions = useOptionalRouterChatFloatingActions();
  const floatingState = useOptionalRouterChatFloatingState();
  return (
    <div>
      <button
        data-testid="open-floating-router-btn"
        onClick={() => floatingActions?.open({ focus: false })}
        type="button"
      >
        Open Floating Router
      </button>
      <div
        data-testid="floating-router-open-state"
        data-open={String(floatingState?.isOpen ?? false)}
      />
    </div>
  );
}

describe("ConversationView Router Chat -> Open in Whiteboard", () => {
  it("opens the target Task's whiteboard, navigates to /tasks/..., and enqueues with source_blob_uuid", async () => {
    const origCreateImageBitmap = globalThis.createImageBitmap;
    vi.stubGlobal("createImageBitmap", async () => ({
      width: 800,
      height: 600,
      close: () => {},
    }));
    const pinnedRequests: unknown[] = [];
    const scripted = createScriptedCore({
      calls: (name, params) => {
        if (name === "whiteboard.pinAttachment") {
          pinnedRequests.push(params);
          return {
            path: `/uploads/${"a".repeat(22)}-from-router.png`,
            name: "from-router.png",
            size: 128,
          };
        }
        if (name === "whiteboard.readFile" || name === "files.read") {
          return {
            bytes: new Uint8Array([137, 80, 78, 71]),
            type: "image/png",
          };
        }
        return null;
      },
    });

    const received: IncomingWhiteboardImage[] = [];
    const unsub = subscribeIncomingWhiteboardImages(
      "grp_home",
      defaultConversationBoardId("cnv_target_task"),
      (item) => received.push(item)
    );

    const openWhiteboardSpy = vi.fn();
    function SidebarObserver() {
      const sb = useChatSidebar();
      openWhiteboardSpy.mockImplementation(sb.openWhiteboard);
      return (
        <div data-testid="sidebar-whiteboard-state" data-open={String(sb.isOpen)} />
      );
    }

    const messages: ChatMessage[] = [
      {
        messageId: "msg_user_1",
        seq: 1,
        role: "user",
        text: "Generate a poster",
        attachments: [],
        delivery: "sent",
        refs: [],
        source: "server",
      },
      {
        messageId: "msg_task_announce",
        seq: 2,
        role: "assistant",
        text: "Started task",
        attachments: [],
        delivery: "sent",
        refs: [
          {
            kind: "agent_task",
            conversationId: "cnv_target_task",
            groupId: "grp_home",
            title: "Poster Task",
          },
        ],
        source: "server",
      },
      {
        messageId: "msg_router_img",
        seq: 3,
        role: "assistant",
        text: "Here is your poster",
        attachments: [
          {
            blockType: "image",
            attachmentIndex: 0,
            fileName: "poster.png",
            mimeType: "image/png",
            blobRef: {
              kind: "blob",
              hash: "sha256:router-poster-1",
              size: 128,
              uuid: "blob-router-poster-1",
            },
          },
        ],
        delivery: "sent",
        refs: [],
        source: "server",
      },
    ] as ChatMessage[];

    const state: ConversationChannelState = {
      conversation: {
        id: "cnv_router_home",
        group_id: "grp_home",
        kind: "user_chat",
        title: "Home",
        status: "running",
      } as ConversationChannelState["conversation"],
      draft: "",
      draftAttachments: [],
      hasMore: false,
      loadingMore: false,
      messages,
      serverMessages: messages,
      pending: [],
      reply: {
        coming: false,
        thinking: false,
        streaming: false,
        working: false,
        failed: false,
        timedOut: false,
      },
      assistantDraft: null,
      awaitingReply: false,
      awaitingTimedOut: false,
      participantStatus: null,
      status: "ready",
      taskTurnFailed: null,
    } as unknown as ConversationChannelState;

    const actions = {
      attachConversationFiles: vi.fn(),
      attachFiles: vi.fn(),
      attachLocalPaths: vi.fn(),
      cancelPending: vi.fn(),
      clearDraft: vi.fn(),
      loadMore: vi.fn(),
      previewLocalFile: vi.fn(async () => ({
        release: () => {},
        url: "data:image/png;base64,iVBORw0KGgo=",
      })),
      retryPending: vi.fn(),
      send: vi.fn(),
      setDraft: vi.fn(),
      setTaskLabels: vi.fn(),
      setTaskRun: vi.fn(),
      setTaskStatus: vi.fn(),
      stop: vi.fn(),
    } as unknown as ConversationViewActions;

    const rootRoute = createRootRoute({
      component: () => (
        <>
          <SidebarObserver />
          <Outlet />
        </>
      ),
    });
    const homeRoute = createRoute({
      getParentRoute: () => rootRoute,
      path: "/",
      component: () => (
        <ConversationView
          actions={actions}
          conversationId="cnv_router_home"
          draftSource={fixedDraftSource("")}
          groupId="grp_home"
          live
          state={state}
          variant="home"
          workspaceId="ws_home"
        />
      ),
    });
    const taskRoute = createRoute({
      getParentRoute: () => rootRoute,
      path: "/tasks/$workspaceId/$groupId/$conversationId",
      component: () => <div data-testid="navigated-task-route">Task Page</div>,
    });
    const router = createRouter({
      routeTree: rootRoute.addChildren([homeRoute, taskRoute]),
      history: createMemoryHistory({ initialEntries: ["/"] }),
    });

    try {
      render(
        scripted.wrap(
          <CommaI18nProvider locale="en">
            <StaticCommaClientSettingsProvider
              settings={{
                ...defaultCommaClientSettings,
                whiteboardEnabled: true,
              }}
            >
              <ChatSidebarProvider>
                <RouterProvider router={router} />
              </ChatSidebarProvider>
            </StaticCommaClientSettingsProvider>
          </CommaI18nProvider>
        )
      );

      // Right-click the Router Chat image -> Open in Whiteboard should appear
      const img = await screen.findByRole("img", { name: "poster.png" });
      fireEvent.contextMenu(img, { clientX: 120, clientY: 120 });
      const menu = await screen.findByRole("menu", { name: "Image actions" });
      const wbItem = within(menu).getByRole("menuitem", {
        name: "Open in Whiteboard",
      });
      fireEvent.click(wbItem);

      // Navigates to the resolved target Task route and opens sidebar whiteboard
      await screen.findByTestId("navigated-task-route");
      expect(router.state.location.pathname).toBe(
        "/tasks/ws_home/grp_home/cnv_target_task"
      );
      expect(screen.getByTestId("sidebar-whiteboard-state")).toHaveAttribute(
        "data-open",
        "true"
      );

      // Pins the Router Chat attachment and enqueues with source_blob_uuid for cross-surface dedup
      await waitFor(() => expect(received).toHaveLength(1));
      expect(received[0]).toMatchObject({
        groupId: "grp_home",
        conversationId: "cnv_target_task",
        boardId: defaultConversationBoardId("cnv_target_task"),
        asset: {
          source_conversation_id: "cnv_router_home",
          source_message_id: "msg_router_img",
          source_attachment_index: 0,
          source_blob_uuid: "blob-router-poster-1",
        },
      });
      expect(pinnedRequests).toHaveLength(1);
    } finally {
      unsub();
      if (origCreateImageBitmap) {
        vi.stubGlobal("createImageBitmap", origCreateImageBitmap);
      } else {
        vi.unstubAllGlobals();
      }
    }
  });

  it("closes the Floating Router window when Open in Whiteboard redirects to the target Task", async () => {
    const origCreateImageBitmap = globalThis.createImageBitmap;
    vi.stubGlobal("createImageBitmap", async () => ({
      width: 800,
      height: 600,
      close: () => {},
    }));
    const scripted = createScriptedCore({
      calls: (name) => {
        if (name === "whiteboard.pinAttachment") {
          return {
            path: `/uploads/${"b".repeat(22)}-from-floating-router.png`,
            name: "from-floating-router.png",
            size: 128,
          };
        }
        if (name === "whiteboard.readFile" || name === "files.read") {
          return {
            bytes: new Uint8Array([137, 80, 78, 71]),
            type: "image/png",
          };
        }
        return null;
      },
    });

    const messages: ChatMessage[] = [
      {
        messageId: "msg_user_1",
        seq: 1,
        role: "user",
        text: "Generate a poster",
        attachments: [],
        delivery: "sent",
        refs: [],
        source: "server",
      },
      {
        messageId: "msg_task_announce",
        seq: 2,
        role: "assistant",
        text: "Started task",
        attachments: [],
        delivery: "sent",
        refs: [
          {
            kind: "agent_task",
            conversationId: "cnv_target_task",
            groupId: "grp_home",
            title: "Poster Task",
          },
        ],
        source: "server",
      },
      {
        messageId: "msg_router_img",
        seq: 3,
        role: "assistant",
        text: "Here is your poster",
        attachments: [
          {
            blockType: "image",
            attachmentIndex: 0,
            fileName: "poster.png",
            mimeType: "image/png",
            blobRef: {
              kind: "blob",
              hash: "sha256:router-poster-floating",
              size: 128,
              uuid: "blob-router-poster-floating",
            },
          },
        ],
        delivery: "sent",
        refs: [],
        source: "server",
      },
    ] as ChatMessage[];

    const state: ConversationChannelState = {
      conversation: {
        id: "cnv_router_home",
        group_id: "grp_home",
        kind: "user_chat",
        title: "Home",
        status: "running",
      } as ConversationChannelState["conversation"],
      draft: "",
      draftAttachments: [],
      hasMore: false,
      loadingMore: false,
      messages,
      serverMessages: messages,
      pending: [],
      reply: {
        coming: false,
        thinking: false,
        streaming: false,
        working: false,
        failed: false,
        timedOut: false,
      },
      assistantDraft: null,
      awaitingReply: false,
      awaitingTimedOut: false,
      participantStatus: null,
      status: "ready",
      taskTurnFailed: null,
    } as unknown as ConversationChannelState;

    const actions = {
      attachConversationFiles: vi.fn(),
      attachFiles: vi.fn(),
      attachLocalPaths: vi.fn(),
      cancelPending: vi.fn(),
      clearDraft: vi.fn(),
      loadMore: vi.fn(),
      previewLocalFile: vi.fn(async () => ({
        release: () => {},
        url: "data:image/png;base64,iVBORw0KGgo=",
      })),
      retryPending: vi.fn(),
      send: vi.fn(),
      setDraft: vi.fn(),
      setTaskLabels: vi.fn(),
      setTaskRun: vi.fn(),
      setTaskStatus: vi.fn(),
      stop: vi.fn(),
    } as unknown as ConversationViewActions;

    const rootRoute = createRootRoute({
      component: () => (
        <>
          <FloatingRouterObserver />
          <Outlet />
        </>
      ),
    });
    const inboxRoute = createRoute({
      getParentRoute: () => rootRoute,
      path: "/inbox",
      component: () => (
        <ConversationView
          actions={actions}
          conversationId="cnv_router_home"
          draftSource={fixedDraftSource("")}
          groupId="grp_home"
          live
          state={state}
          variant="home"
          workspaceId="ws_home"
        />
      ),
    });
    const taskRoute = createRoute({
      getParentRoute: () => rootRoute,
      path: "/tasks/$workspaceId/$groupId/$conversationId",
      component: () => <div data-testid="navigated-task-route">Task Page</div>,
    });
    const router = createRouter({
      routeTree: rootRoute.addChildren([inboxRoute, taskRoute]),
      history: createMemoryHistory({ initialEntries: ["/inbox"] }),
    });

    try {
      render(
        scripted.wrap(
          <CommaI18nProvider locale="en">
            <StaticCommaClientSettingsProvider
              settings={{
                ...defaultCommaClientSettings,
                whiteboardEnabled: true,
              }}
            >
              <RouterChatFloatingProvider enabled onHome={false}>
                <ChatSidebarProvider>
                  <RouterProvider router={router} />
                </ChatSidebarProvider>
              </RouterChatFloatingProvider>
            </StaticCommaClientSettingsProvider>
          </CommaI18nProvider>
        )
      );

      // Open the floating Router window first
      const openBtn = await screen.findByTestId("open-floating-router-btn");
      fireEvent.click(openBtn);
      expect(screen.getByTestId("floating-router-open-state")).toHaveAttribute(
        "data-open",
        "true"
      );

      // Right-click the Router Chat image -> Open in Whiteboard
      const img = await screen.findByRole("img", { name: "poster.png" });
      fireEvent.contextMenu(img, { clientX: 120, clientY: 120 });
      const menu = await screen.findByRole("menu", { name: "Image actions" });
      fireEvent.click(
        within(menu).getByRole("menuitem", { name: "Open in Whiteboard" })
      );

      // Navigates to the target Task AND collapses the floating Router window
      await screen.findByTestId("navigated-task-route");
      expect(router.state.location.pathname).toBe(
        "/tasks/ws_home/grp_home/cnv_target_task"
      );
      expect(screen.getByTestId("floating-router-open-state")).toHaveAttribute(
        "data-open",
        "false"
      );
    } finally {
      if (origCreateImageBitmap) {
        vi.stubGlobal("createImageBitmap", origCreateImageBitmap);
      } else {
        vi.unstubAllGlobals();
      }
    }
  });

  it("opens a ready chat video on Whiteboard without downloading the video blob or waiting for poster upload", async () => {
    const pinnedPath = `/uploads/${"c".repeat(22)}-demo.mp4`;
    const uploadedPosterPath = `/uploads/${"d".repeat(22)}-demo-poster.png`;
    let resolvePosterUpload:
      | ((value: { path: string; name: string; size: number }) => void)
      | undefined;
    const posterUploadPromise = new Promise<{
      path: string;
      name: string;
      size: number;
    }>((resolve) => {
      resolvePosterUpload = resolve;
    });

    const scripted = createScriptedCore({
      values: (topic) =>
        topic.topic === "fileStream"
          ? { status: "ready", url: "comma-file://stream/demo-video" }
          : undefined,
      calls: (name) => {
        if (name === "taskFiles.list") {
          return { status: "ready", files: [] };
        }
        if (name === "whiteboard.pinAttachment") {
          return { path: pinnedPath, name: "demo.mp4", size: 42_000_000 };
        }
        if (name === "whiteboard.uploadFile") {
          return posterUploadPromise;
        }
        return null;
      },
    });

    const canvasCtx = {
      drawImage: vi.fn(),
    } as unknown as CanvasRenderingContext2D;
    const posterBytes = new Blob([new Uint8Array([137, 80, 78, 71])], {
      type: "image/png",
    });
    const getContextSpy = vi
      .spyOn(HTMLCanvasElement.prototype, "getContext")
      .mockImplementation(
        (() => canvasCtx) as unknown as typeof HTMLCanvasElement.prototype.getContext
      );
    const toBlobSpy = vi
      .spyOn(HTMLCanvasElement.prototype, "toBlob")
      .mockImplementation((cb: BlobCallback) => {
        cb(posterBytes);
      });

    const boardId = defaultConversationBoardId("cnv_task_vid");
    const received: IncomingWhiteboardImage[] = [];
    const posterPatches: IncomingWhiteboardVideoPosterPatch[] = [];
    const unsubImages = subscribeIncomingWhiteboardImages("grp_home", boardId, (item) =>
      received.push(item)
    );
    const unsubPatches = subscribeIncomingVideoPosterPatches(
      "grp_home",
      boardId,
      (patch) => posterPatches.push(patch)
    );

    const messages = [
      {
        messageId: "msg_vid_1",
        seq: 1,
        role: "assistant",
        text: "Rendered clip",
        attachments: [
          {
            blockType: "file",
            attachmentIndex: 0,
            fileName: "demo.mp4",
            mimeType: "video/mp4",
            blobRef: {
              kind: "blob",
              hash: "sha256:task-vid-1",
              size: 42_000_000,
              uuid: "blob-task-vid-1",
            },
          },
        ],
        delivery: "sent",
        refs: [],
        source: "server",
      },
    ] as ChatMessage[];

    const state = {
      conversation: {
        id: "cnv_task_vid",
        group_id: "grp_home",
        kind: "agent_task",
        title: "Video Task",
        status: "running",
      } as ConversationChannelState["conversation"],
      draft: "",
      draftAttachments: [],
      hasMore: false,
      loadingMore: false,
      messages,
      serverMessages: messages,
      pending: [],
      reply: {
        coming: false,
        thinking: false,
        streaming: false,
        working: false,
        failed: false,
        timedOut: false,
      },
      assistantDraft: null,
      awaitingReply: false,
      awaitingTimedOut: false,
      participantStatus: null,
      status: "ready",
      taskTurnFailed: null,
    } as unknown as ConversationChannelState;

    const actions = {
      attachConversationFiles: vi.fn(),
      attachFiles: vi.fn(),
      attachLocalPaths: vi.fn(),
      cancelPending: vi.fn(),
      clearDraft: vi.fn(),
      loadMore: vi.fn(),
      previewLocalFile: vi.fn(async () => ({
        release: () => {},
        url: "data:image/png;base64,iVBORw0KGgo=",
      })),
      retryPending: vi.fn(),
      send: vi.fn(),
      setDraft: vi.fn(),
      setTaskLabels: vi.fn(),
      setTaskRun: vi.fn(),
      setTaskStatus: vi.fn(),
      stop: vi.fn(),
    } as unknown as ConversationViewActions;

    try {
      render(
        scripted.wrap(
          <CommaI18nProvider locale="en">
            <StaticCommaClientSettingsProvider
              settings={{
                ...defaultCommaClientSettings,
                whiteboardEnabled: true,
              }}
            >
              <ChatSidebarProvider>
                <ConversationView
                  actions={actions}
                  conversationId="cnv_task_vid"
                  draftSource={fixedDraftSource("")}
                  groupId="grp_home"
                  live
                  state={state}
                  workspaceId="ws_home"
                />
              </ChatSidebarProvider>
            </StaticCommaClientSettingsProvider>
          </CommaI18nProvider>
        )
      );

      const video = (await screen.findByLabelText("demo.mp4", {
        selector: "video",
      })) as HTMLVideoElement;
      Object.defineProperty(video, "readyState", { value: 2, configurable: true });
      Object.defineProperty(video, "videoWidth", { value: 1920, configurable: true });
      Object.defineProperty(video, "videoHeight", { value: 1080, configurable: true });
      Object.defineProperty(video, "duration", { value: 12.5, configurable: true });

      const videoFrame = video.closest(".comma-chat-inline-video-frame") as HTMLElement;
      const wbBtn = within(videoFrame).getByRole("button", { name: /whiteboard/i });
      fireEvent.click(wbBtn);

      // Card lands BEFORE poster upload resolves, with captured metadata & local posterBlob
      await waitFor(() => expect(received).toHaveLength(1));
      expect(received[0]?.kind).toBe("video");
      expect(received[0]?.naturalWidth).toBe(1920);
      expect(received[0]?.naturalHeight).toBe(1080);
      expect(received[0]?.durationMs).toBe(12_500);
      expect(received[0]?.posterBlob).toBe(posterBytes);
      expect(received[0]?.posterPath).toBeUndefined();
      expect(received[0]?.blob).toBeUndefined();

      // Never downloads the full video blob!
      expect(scripted.sentTo("files.read")).toEqual([]);
      expect(scripted.sentTo("files.readRange")).toEqual([]);
      expect(scripted.sentTo("whiteboard.readFile")).toEqual([]);

      // Poster patch arrives asynchronously once background upload completes
      expect(posterPatches).toHaveLength(0);
      resolvePosterUpload?.({
        path: uploadedPosterPath,
        name: "demo-poster.png",
        size: posterBytes.size,
      });
      await waitFor(() => expect(posterPatches).toHaveLength(1));
      expect(posterPatches[0]).toEqual({
        groupId: "grp_home",
        boardId,
        filePath: pinnedPath,
        posterPath: uploadedPosterPath,
        posterBlob: posterBytes,
      });
    } finally {
      unsubPatches();
      unsubImages();
      getContextSpy.mockRestore();
      toBlobSpy.mockRestore();
      clearLoadedWhiteboardMediaKeys("grp_home", boardId);
    }
  });

  it("falls back cleanly without downloading the video blob when chat <video> is not yet ready", async () => {
    const pinnedPath = `/uploads/${"e".repeat(22)}-cold.mp4`;
    const scripted = createScriptedCore({
      values: (topic) =>
        topic.topic === "fileStream"
          ? { status: "ready", url: "comma-file://stream/cold-video" }
          : undefined,
      calls: (name) => {
        if (name === "taskFiles.list") {
          return { status: "ready", files: [] };
        }
        if (name === "whiteboard.pinAttachment") {
          return { path: pinnedPath, name: "cold.mp4", size: 18_000_000 };
        }
        return null;
      },
    });

    const boardId = defaultConversationBoardId("cnv_task_cold_vid");
    const received: IncomingWhiteboardImage[] = [];
    const unsubImages = subscribeIncomingWhiteboardImages("grp_home", boardId, (item) =>
      received.push(item)
    );

    const coldMessages = [
      {
        messageId: "msg_cold_1",
        seq: 1,
        role: "assistant",
        text: "Cold clip",
        attachments: [
          {
            blockType: "file",
            attachmentIndex: 0,
            fileName: "cold.mp4",
            mimeType: "video/mp4",
            blobRef: {
              kind: "blob",
              hash: "sha256:task-cold-vid-1",
              size: 18_000_000,
              uuid: "blob-task-cold-vid-1",
            },
          },
        ],
        delivery: "sent",
        refs: [],
        source: "server",
      },
    ] as ChatMessage[];

    const state = {
      conversation: {
        id: "cnv_task_cold_vid",
        group_id: "grp_home",
        kind: "agent_task",
        title: "Cold Video Task",
        status: "running",
      } as ConversationChannelState["conversation"],
      draft: "",
      draftAttachments: [],
      hasMore: false,
      loadingMore: false,
      messages: coldMessages,
      serverMessages: coldMessages,
      pending: [],
      reply: {
        coming: false,
        thinking: false,
        streaming: false,
        working: false,
        failed: false,
        timedOut: false,
      },
      assistantDraft: null,
      awaitingReply: false,
      awaitingTimedOut: false,
      participantStatus: null,
      status: "ready",
      taskTurnFailed: null,
    } as unknown as ConversationChannelState;

    const actions = {
      attachConversationFiles: vi.fn(),
      attachFiles: vi.fn(),
      attachLocalPaths: vi.fn(),
      cancelPending: vi.fn(),
      clearDraft: vi.fn(),
      loadMore: vi.fn(),
      previewLocalFile: vi.fn(async () => ({
        release: () => {},
        url: "data:image/png;base64,iVBORw0KGgo=",
      })),
      retryPending: vi.fn(),
      send: vi.fn(),
      setDraft: vi.fn(),
      setTaskLabels: vi.fn(),
      setTaskRun: vi.fn(),
      setTaskStatus: vi.fn(),
      stop: vi.fn(),
    } as unknown as ConversationViewActions;

    try {
      render(
        scripted.wrap(
          <CommaI18nProvider locale="en">
            <StaticCommaClientSettingsProvider
              settings={{
                ...defaultCommaClientSettings,
                whiteboardEnabled: true,
              }}
            >
              <ChatSidebarProvider>
                <ConversationView
                  actions={actions}
                  conversationId="cnv_task_cold_vid"
                  draftSource={fixedDraftSource("")}
                  groupId="grp_home"
                  live
                  state={state}
                  workspaceId="ws_home"
                />
              </ChatSidebarProvider>
            </StaticCommaClientSettingsProvider>
          </CommaI18nProvider>
        )
      );

      const coldVideo = (await screen.findByLabelText("cold.mp4", {
        selector: "video",
      })) as HTMLVideoElement;
      const coldFrame = coldVideo.closest(
        ".comma-chat-inline-video-frame"
      ) as HTMLElement;
      const wbBtn = within(coldFrame).getByRole("button", { name: /whiteboard/i });
      fireEvent.click(wbBtn);

      await waitFor(() => expect(received).toHaveLength(1));
      expect(received[0]?.kind).toBe("video");
      expect(received[0]?.naturalWidth).toBe(1280);
      expect(received[0]?.naturalHeight).toBe(720);
      expect(received[0]?.durationMs).toBe(0);
      expect(received[0]?.posterBlob).toBeUndefined();
      expect(received[0]?.blob).toBeUndefined();

      expect(scripted.sentTo("files.read")).toEqual([]);
      expect(scripted.sentTo("files.readRange")).toEqual([]);
      expect(scripted.sentTo("whiteboard.readFile")).toEqual([]);
      expect(scripted.sentTo("whiteboard.uploadFile")).toEqual([]);
    } finally {
      unsubImages();
      clearLoadedWhiteboardMediaKeys("grp_home", boardId);
    }
  });
});
