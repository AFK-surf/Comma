import { resolveChatMessageText } from "../chatMessageContextMenu";
import { renderWithLocale } from "../../../../test/renderWithLocale";
import { advance, flush } from "@comma/test-utils/fake-clock";
import { testEpoch } from "@comma/test-utils/test-clock";
import { createScriptedCore } from "@comma/test-utils/scripted-core";
import {
  Outlet,
  RouterProvider,
  createMemoryHistory,
  createRootRoute,
  createRoute,
  createRouter,
} from "@tanstack/react-router";

import {
  act,
  fireEvent,
  render,
  screen,
  waitFor,
  within,
} from "@comma/test-utils/render";
import { initializeCommaI18n } from "@comma/i18n";
import { CommaI18nProvider } from "@comma/i18n/react";
import { uiClock } from "@comma/ui/clock";
import { Toaster, toast } from "@comma/ui/components/toast";
import {
  useMemo,
  useState,
  type ComponentProps,
  type ReactElement,
  type ReactNode,
} from "react";
import { setInteractionModality } from "react-aria/private/interactions/useFocusVisible";
import userEvent from "@testing-library/user-event";
import { afterEach, describe, expect, it, vi } from "vitest";
import type { CommaSkill } from "@comma/core/api-schemas";
import type { TaskLabelProposal } from "@comma/core/contract";
import type { TaskLoop } from "@comma/core-client";
import { Composer } from "../../composer/Composer";
import type { ComposerMentionSources } from "../../composer/useComposerMentionSources";
import {
  ConversationThread,
  type ChatOutgoingLaunch,
} from "../../thread/ConversationThread";
import { CONVERSATION_TURN_WINDOW } from "../../thread/navigation/conversationTurnWindow";
import { ThreadWorkerVendorContext } from "../../thread/threadContexts";
import { ConversationView, type ConversationViewActions } from "../ConversationView";
import {
  HomeRouterThreadProvider,
  useRouterThreadHost,
} from "../../../router-threads/routerThreadHost";
import { StaleChatSessionError } from "../../ChatProvider";
import {
  TaskSequenceSourceProvider,
  usePublishTaskSequence,
} from "../../../tasks/taskSequence";
import {
  ChatSidebarProvider,
  useChatSidebar,
  useRegisterChatSidebarHost,
} from "../../../chat-sidebar/ChatSidebarContext";
import { defaultCommaClientSettings } from "@comma/native-bridge";
import { CommaWebClientSettingsProvider } from "../../../commaClientSettings";
import { installNativeBridgeMock } from "@comma/test-utils/native-bridge";
import { fixedDraftSource } from "../../composer/conversationDraft";
import { savedDocumentEdits } from "../../../chat-sidebar/savedDocumentEdits";
import { conversationFileSourceKey } from "../../../../runtime-files/fileSources";
import {
  DraftSelectionsProvider,
  pictureDataUrl,
  useStageDraftSelection,
  type ChatDraftSelection,
} from "../../composer/draftSelections";
import {
  createChatDraftSnippet,
  DraftSnippetsProvider,
  type ChatDraftSnippet,
} from "../../composer/draftSnippets";
import { stateSwapExitMs } from "../../motion/useLeaving";
import { LocalFilePreviewCache } from "../../channel/LocalFilePreviewCache";
import type {
  AttachmentUploadInput,
  ChatImagePreviewRef,
  ChatMessage,
  ChatParticipantStatus,
  ConversationChannelState,
  PendingSend,
} from "@comma/core/chat";
import { composeMessageWithAttachments, decodeUserMessage } from "@comma/core/chat";
import { messageMarkdown } from "@comma/core/markdown";
import {
  initialResponseOwnerTurnKey,
  replyState,
  visibleReplyIdentityKey,
} from "@comma/core/chat";
import { stubProperty } from "@comma/test-utils/stub-property";
import { labelCatalog, labelsCore } from "../../../../test/labelsCore";
import { RouterThreadsOn } from "../../../../test/routerThreadsOn";

const { markdownRenderSpy } = vi.hoisted(() => ({
  markdownRenderSpy: vi.fn(),
}));
const analytics = vi.hoisted(() => ({ begin: vi.fn(), finish: vi.fn() }));
// (the live picture has its own test: here, only when the conversation shows it and for which Task)
vi.mock("../../tasks/CodingScreenInline", () => ({
  CodingScreenInline: ({
    coding,
    owner,
    device,
    containment,
  }: {
    coding: { taskId: string };
    owner: string;
    device: string;
    containment?: HTMLElement | null;
  }) => (
    <div
      data-containment={containment?.className ?? ""}
      data-task={`${coding.taskId} ${owner} ${device}`}
      data-testid="coding-screen-inline"
    />
  ),
}));
vi.mock("../../../../analytics/client", () => ({
  commaAnalyticsIdentity: () => "test-user",
  captureCommaExperience: vi.fn(),
  beginCommaMessageSend: (surface: string) => {
    analytics.begin(surface);
    return analytics.finish;
  },
}));

// A widget frame cannot be scripted in jsdom; the stub stands in for its
// runtime and asks for the link menu the way a right-click in the frame does.
vi.mock("../../dynamic-ui/DynamicUiWidget", async (importOriginal) => {
  const [actual, React] = await Promise.all([
    importOriginal<typeof import("../../dynamic-ui/DynamicUiWidget")>(),
    import("react"),
  ]);
  return {
    ...actual,
    DynamicUiWidget: () => {
      const openLinkMenu = React.useContext(actual.DynamicUiLinkMenuContext);
      const frame = React.useRef<HTMLIFrameElement>(null);
      return React.createElement(
        React.Fragment,
        null,
        React.createElement("iframe", { ref: frame, sandbox: "", title: "widget" }),
        React.createElement(
          "button",
          {
            type: "button",
            onClick: () =>
              openLinkMenu?.("https://example.com/pr/2300", 140, 90, frame.current!),
          },
          "Right-click widget link"
        )
      );
    },
  };
});

vi.mock("@comma/ui/components/markdown-stream", async (importOriginal) => {
  const [actual, React] = await Promise.all([
    importOriginal<typeof import("@comma/ui/components/markdown-stream")>(),
    import("react"),
  ]);

  return {
    ...actual,
    MarkdownStream: ({
      blurAnimation,
      content,
      className,
      final,
      inlineElements,
      maxAnimatedCharacters,
      showCursor,
      smoothStreaming,
      streamId,
    }: {
      blurAnimation?: {
        activeCharacters?: number;
        blurRadiusPx?: number;
        characterDelayMs?: number;
        durationMs?: number;
        initialOpacity?: number;
        translateYEm?: number;
      };
      content: string;
      className?: string;
      final?: boolean;
      inlineElements?: ReadonlyMap<string, ReactNode>;
      maxAnimatedCharacters?: number;
      showCursor?: boolean;
      smoothStreaming?: boolean | "auto";
      streamId?: string;
    }) => {
      markdownRenderSpy(content);
      // Honor the real link-decorator context so decorator wiring is
      // observable through this mock, exactly as CommaLinkNode would apply it
      // to an external anchor.
      const decorator = React.useContext(actual.MarkdownStreamLinkDecoratorContext);
      const markdownLink = /^\[([^\]]+)\]\((https?:\/\/[^)]+)\)$/.exec(content);
      const anchor = markdownLink
        ? React.createElement("a", { href: markdownLink[2] }, markdownLink[1])
        : undefined;
      return React.createElement(
        "div",
        {
          className,
          "data-blur-animation": JSON.stringify(blurAnimation),
          "data-final": String(final),
          "data-max-animated-characters": String(maxAnimatedCharacters),
          "data-show-cursor": String(Boolean(showCursor)),
          "data-smooth-streaming": String(smoothStreaming),
          "data-testid": streamId ? `markdown-${streamId}` : undefined,
        },
        anchor && markdownLink
          ? decorator
            ? decorator({ anchor, href: markdownLink[2] as string })
            : anchor
          : content,
        ...(inlineElements ? [...inlineElements.values()] : [])
      );
    },
  };
});

function SingleTaskSequencePublisher({
  archiveVersion = 42,
  conversationId = "cnv_from_list",
  title,
}: {
  archiveVersion?: number | undefined;
  conversationId?: string | undefined;
  title: string;
}) {
  const seq = useMemo(
    () => ({
      entries: [
        {
          ...(archiveVersion !== undefined ? { archiveVersion } : {}),
          conversationId,
          groupId: "grp_1",
          title,
          workspaceId: "wsp_1",
        },
      ],
      open: vi.fn(),
    }),
    [archiveVersion, conversationId, title]
  );
  usePublishTaskSequence(seq);
  return null;
}

describe("ConversationView", () => {
  it("offers the media menu on a file in the transcript", async () => {
    const attachment = localImageAttachment(0);
    const actions = createActions();
    actions.previewLocalFile = vi.fn(async () => ({
      url: "blob:menu-image",
      release: vi.fn(),
    }));
    renderConversation(
      <ConversationViewWithDraft
        actions={actions}
        state={state({
          messages: [message("msg_menu", "user", "", { attachments: [attachment] })],
        })}
      />
    );
    const image = await screen.findByRole("img", { name: attachment.fileName! });
    fireEvent.contextMenu(image, { clientX: 100, clientY: 100 });
    expect(await screen.findByRole("menu", { name: "Image actions" })).toBeVisible();
  });

  it("gates Open in Whiteboard on generated images behind whiteboardEnabled", async () => {
    const attachment = { ...localImageAttachment(0), attachmentIndex: 0 };
    const taskState = state({
      conversation: {
        id: "cnv_wb_task",
        group_id: "grp_1",
        kind: "agent_task",
        status: "in_progress",
        title: "Design Task",
      } as ConversationChannelState["conversation"],
      messages: [
        message("msg_agent_img", "assistant", "", {
          attachments: [attachment],
        }),
      ],
    });
    const renderForFlag = (whiteboardEnabled: boolean) => {
      const actions = createActions();
      actions.previewLocalFile = vi.fn(async () => ({
        url: "blob:agent-image",
        release: vi.fn(),
      }));
      return renderConversation(
        <ConversationViewWithDraft
          actions={actions}
          conversationId="cnv_wb_task"
          groupId="grp_1"
          live
          state={taskState}
          workspaceId="wsp_1"
        />,
        (ui) => (
          <CommaWebClientSettingsProvider
            initialSettings={{
              ...defaultCommaClientSettings,
              whiteboardEnabled,
            }}
          >
            <ChatSidebarProvider>{ui}</ChatSidebarProvider>
          </CommaWebClientSettingsProvider>
        )
      );
    };

    const offView = renderForFlag(false);
    const offImage = await screen.findByRole("img", {
      name: attachment.fileName!,
    });
    fireEvent.contextMenu(offImage, { clientX: 100, clientY: 100 });
    expect(await screen.findByRole("menu", { name: "Image actions" })).toBeVisible();
    expect(
      screen.queryByRole("menuitem", { name: "Open in Whiteboard" })
    ).not.toBeInTheDocument();
    offView.unmount();

    renderForFlag(true);
    const onImage = await screen.findByRole("img", {
      name: attachment.fileName!,
    });
    fireEvent.contextMenu(onImage, { clientX: 100, clientY: 100 });
    expect(
      await screen.findByRole("menuitem", { name: "Open in Whiteboard" })
    ).toBeVisible();
  });

  it("calls onOpenPage and skips redundant pin when media is already on the loaded whiteboard", async () => {
    const {
      clearLoadedWhiteboardMediaKeys,
      subscribeIncomingWhiteboardImages,
      syncLoadedWhiteboardMediaKeys,
      whiteboardMediaSourceKey,
    } = await import("../../../whiteboard/whiteboardStore");
    const { defaultConversationBoardId } =
      await import("../../../whiteboard/engine/schema");

    const attachment = {
      ...localImageAttachment(0),
      fileName: undefined,
      attachmentIndex: 0,
    };
    const taskState = state({
      conversation: {
        id: "cnv_wb_rail",
        group_id: "grp_1",
        kind: "agent_task",
        status: "in_progress",
        title: "Rail Design Task",
      } as ConversationChannelState["conversation"],
      messages: [
        message("msg_rail_img", "assistant", "", {
          attachments: [attachment],
        }),
      ],
    });
    const boardId = defaultConversationBoardId("cnv_wb_rail");
    syncLoadedWhiteboardMediaKeys("grp_1", boardId, [
      whiteboardMediaSourceKey("msg_rail_img", 0),
    ]);
    const incoming: unknown[] = [];
    const unsub = subscribeIncomingWhiteboardImages("grp_1", boardId, (item) => {
      incoming.push(item);
    });
    const onOpenPage = vi.fn();
    const actions = createActions();
    actions.previewLocalFile = vi.fn(async () => ({
      url: "blob:rail-agent-image",
      release: vi.fn(),
    }));
    try {
      renderConversation(
        <ConversationViewWithDraft
          actions={actions}
          conversationId="cnv_wb_rail"
          groupId="grp_1"
          live
          onOpenPage={onOpenPage}
          state={taskState}
          variant="rail"
          workspaceId="wsp_1"
        />,
        (ui) => (
          <CommaWebClientSettingsProvider
            initialSettings={{
              ...defaultCommaClientSettings,
              whiteboardEnabled: true,
            }}
          >
            <ChatSidebarProvider>{ui}</ChatSidebarProvider>
          </CommaWebClientSettingsProvider>
        )
      );

      const img = await screen.findByRole("img", { name: "Image" });
      fireEvent.contextMenu(img, { clientX: 100, clientY: 100 });
      fireEvent.click(
        await screen.findByRole("menuitem", { name: "Open in Whiteboard" })
      );

      await waitFor(() => expect(onOpenPage).toHaveBeenCalledTimes(1));
      await waitFor(() => expect(incoming).toHaveLength(1));
      expect(incoming[0]).toMatchObject({
        focusExistingOnly: true,
        title: "",
        asset: expect.objectContaining({
          source_message_id: "msg_rail_img",
          source_attachment_index: 0,
        }),
      });
    } finally {
      unsub();
      clearLoadedWhiteboardMediaKeys("grp_1", boardId);
    }
  });

  it.each([
    ["runtime", "accepted"],
    ["runtime", "failed"],
    ["server", "accepted"],
    ["server", "failed"],
  ] as const)(
    "tracks %s submission %s without capturing message content",
    async (boundary, outcome) => {
      analytics.begin.mockClear();
      analytics.finish.mockClear();
      let resolve!: () => void;
      let reject!: (error: Error) => void;
      const completion = new Promise<void>((yes, no) => {
        resolve = yes;
        reject = no;
      });
      const actions = createActions();
      actions.send = vi.fn(() =>
        boundary === "runtime" ? { accepted: completion } : completion
      );
      const view = renderConversation(
        <ConversationViewWithDraft
          actions={actions}
          state={state({ draft: "private message contents" })}
          variant="route"
        />
      );
      fireEvent.click(await screen.findByRole("button", { name: "Send message" }));
      expect(analytics.begin.mock.calls).toEqual([["route"]]);
      await act(async () => {
        if (outcome === "accepted") resolve();
        else reject(new Error("private provider error"));
      });
      expect(analytics.finish.mock.calls).toEqual([
        [outcome, boundary, ...(outcome === "failed" ? [expect.any(Error)] : [])],
      ]);
      expect(actions.send).toHaveBeenCalledWith("private message contents", {
        skills: [],
      });
      view.unmount();
    }
  );

  afterEach(() => {
    toast.dismissAll();
    initializeCommaI18n(["en"]);
    markdownRenderSpy.mockClear();
    vi.unstubAllGlobals();
  });

  it("renders loading, terminal error, and empty ready states", async () => {
    const actions = createActions();
    const idle = renderConversation(
      <ConversationViewWithDraft
        actions={actions}
        state={state({ conversation: undefined })}
      />
    );
    expect(screen.queryByTestId("task-review-action")).toBeNull();
    idle.unmount();

    const loading = renderConversation(
      <ConversationViewWithDraft
        actions={actions}
        state={state({ conversation: undefined, status: "loading" })}
      />
    );

    const loadingStatus = await screen.findByRole("status", { name: "Loading…" });
    expect(loadingStatus).toHaveAttribute("aria-busy", "true");
    expect(screen.getByTestId("chat-title-loading")).toBeInTheDocument();
    expect(screen.queryByRole("heading", { name: "Chat" })).not.toBeInTheDocument();
    loading.unmount();

    const error = renderConversation(
      <ConversationViewWithDraft
        actions={actions}
        state={state({
          conversation: undefined,
          status: "error",
          errorKind: "unauthorized",
        })}
      />
    );
    expect(
      await screen.findByText("Your sign-in expired. Sign in again.")
    ).toBeInTheDocument();
    error.unmount();

    const empty = renderConversation(
      <ConversationViewWithDraft actions={actions} state={state({ messages: [] })} />
    );
    expect(screen.queryByTestId("chat-title-loading")).not.toBeInTheDocument();
    expect(
      await screen.findByText("You start. Comma does the rest.")
    ).toBeInTheDocument();
    expect(
      screen.getByText("Every conversation starts and happens here")
    ).toBeInTheDocument();
    empty.unmount();

    renderConversation(
      <CommaI18nProvider locale="zh-CN">
        <ConversationViewWithDraft actions={actions} state={state({ messages: [] })} />
      </CommaI18nProvider>
    );
    expect(
      await screen.findByRole("heading", { name: "你起个头，剩下的交给 Comma" })
    ).toBeInTheDocument();
  });

  it("never flashes the empty state or default title on an idle route or a loading station Task", async () => {
    const actions = createActions();
    const idleRoute = renderConversation(
      <ConversationViewWithDraft
        actions={actions}
        state={state({
          connection: "idle",
          conversation: undefined,
          messages: [],
          status: "idle",
        })}
      />
    );
    expect(await screen.findByRole("status", { name: "Loading…" })).toHaveAttribute(
      "aria-busy",
      "true"
    );
    expect(screen.getByTestId("chat-title-loading")).toBeInTheDocument();
    expect(screen.queryByTestId("chat-empty")).toBeNull();
    expect(screen.queryByRole("heading", { name: "Chat" })).toBeNull();
    // Composer stays mounted while loading so task switching does not blink the input bar
    // or drop workspace subscriptions (creditWarning, composer mention sources).
    expect(
      idleRoute.container.querySelector(".comma-chat-composer-zone")
    ).not.toBeNull();
    idleRoute.unmount();

    const loadingStationTask = renderConversation(
      <ConversationViewWithDraft
        actions={actions}
        conversationId="station:stn_1:chat_1"
        state={state({
          connection: "connecting",
          conversation: {
            group_id: "grp_1",
            id: "station:stn_1:chat_1",
            kind: "agent_task",
            status: "active",
            title: "Station Task",
          },
          messages: [],
          status: "loading",
        })}
      />
    );
    expect(
      await screen.findByRole("status", { name: "Loading task history…" })
    ).toHaveAttribute("aria-busy", "true");
    expect(screen.getByRole("heading", { name: "Station Task" })).toBeInTheDocument();
    expect(screen.queryByTestId("chat-empty")).toBeNull();
    loadingStationTask.unmount();
  });

  it("reuses the adjacent Task list title on frame 0 and delays the visible loading mark by 150ms", async () => {
    const actions = createActions();
    const pendingTimers: { cb: () => void; ms: number }[] = [];
    const afterSpy = vi.spyOn(uiClock, "after").mockImplementation((ms, cb) => {
      const entry = { cb, ms };
      pendingTimers.push(entry);
      return () => {
        const idx = pendingTimers.indexOf(entry);
        if (idx >= 0) pendingTimers.splice(idx, 1);
      };
    });

    try {
      const view = renderConversation(
        <TaskSequenceSourceProvider>
          <SingleTaskSequencePublisher title="List Task Title" />
          <ConversationViewWithDraft
            actions={actions}
            conversationId="cnv_from_list"
            groupId="grp_1"
            live
            state={state({
              connection: "connecting",
              conversation: undefined,
              messages: [],
              status: "loading",
            })}
            variant="route"
            workspaceId="wsp_1"
          />
        </TaskSequenceSourceProvider>
      );

      // Frame 0: title comes directly from the live sequence (no header skeleton, no "Chat"),
      // public share stays hidden until canonical Task metadata resolves (so a Together Task
      // never flashes a public share button), and the loading mark stays visually hidden
      // until the 150ms delay elapses.
      expect(
        await screen.findByRole("heading", { name: "List Task Title" })
      ).toBeInTheDocument();
      expect(screen.queryByTestId("chat-title-loading")).toBeNull();
      expect(screen.queryByTestId("task-share-button")).toBeNull();
      expect(screen.queryByTestId("chat-empty")).toBeNull();
      const status = screen.getByRole("status", { name: "Loading…" });
      expect(status.querySelector('[data-loading-visible="false"]')).not.toBeNull();

      const delay = pendingTimers.find((timer) => timer.ms === 150);
      expect(delay).toBeDefined();
      act(() => {
        delay!.cb();
      });
      expect(status.querySelector('[data-loading-visible="true"]')).not.toBeNull();

      // Intermediate state: a locally prewarmed Together Task snapshot arrives before
      // `taskMembers` loads; public share must remain hidden.
      view.rerender(
        <TaskSequenceSourceProvider>
          <SingleTaskSequencePublisher title="List Task Title" />
          <ConversationViewWithDraft
            actions={actions}
            conversationId="cnv_from_list"
            groupId="grp_1"
            live
            state={state({
              connection: "connecting",
              conversation: {
                group_id: "grp_1",
                id: "cnv_from_list",
                kind: "agent_task",
                status: "active",
                title: "List Task Title",
                together: ["usr_peer"],
                updated_at: 42,
              },
              messages: [message("msg_cached", "assistant", "Cached together reply")],
              status: "loading",
            })}
            variant="route"
            workspaceId="wsp_1"
          />
        </TaskSequenceSourceProvider>
      );
      expect(screen.getByText("Cached together reply")).toBeVisible();
      expect(screen.queryByTestId("task-share-button")).toBeNull();

      // Control: a non-together canonical Task renders the public share button.
      view.rerender(
        <TaskSequenceSourceProvider>
          <SingleTaskSequencePublisher title="List Task Title" />
          <ConversationViewWithDraft
            actions={actions}
            conversationId="cnv_from_list"
            groupId="grp_1"
            live
            state={state({
              connection: "live",
              conversation: {
                group_id: "grp_1",
                id: "cnv_from_list",
                kind: "agent_task",
                status: "active",
                title: "List Task Title",
                updated_at: 42,
              },
              messages: [message("msg_cached", "assistant", "Cached solo reply")],
              status: "ready",
            })}
            variant="route"
            workspaceId="wsp_1"
          />
        </TaskSequenceSourceProvider>
      );
      expect(await screen.findByTestId("task-share-button")).toBeInTheDocument();
      view.unmount();
    } finally {
      afterSpy.mockRestore();
    }
  });

  it("prefers a newer adjacent list title over a stale local snapshot without hiding cached messages", async () => {
    const actions = createActions();
    const view = renderConversation(
      <TaskSequenceSourceProvider>
        <SingleTaskSequencePublisher
          archiveVersion={20}
          conversationId="cnv_renamed"
          title="Renamed List Title"
        />
        <ConversationViewWithDraft
          actions={actions}
          conversationId="cnv_renamed"
          groupId="grp_1"
          state={state({
            conversation: {
              group_id: "grp_1",
              id: "cnv_renamed",
              kind: "agent_task",
              status: "active",
              title: "Old Cached Title",
              updated_at: 10,
            },
            messages: [message("msg_cached", "assistant", "Cached message body")],
            status: "loading",
          })}
          workspaceId="wsp_1"
        />
      </TaskSequenceSourceProvider>
    );

    expect(
      await screen.findByRole("heading", { name: "Renamed List Title" })
    ).toBeInTheDocument();
    expect(screen.getByText("Cached message body")).toBeVisible();

    // Once the live conversation catches up with an even newer version, its title wins.
    view.rerender(
      <TaskSequenceSourceProvider>
        <SingleTaskSequencePublisher
          archiveVersion={20}
          conversationId="cnv_renamed"
          title="Renamed List Title"
        />
        <ConversationViewWithDraft
          actions={actions}
          conversationId="cnv_renamed"
          groupId="grp_1"
          state={state({
            conversation: {
              group_id: "grp_1",
              id: "cnv_renamed",
              kind: "agent_task",
              status: "active",
              title: "Live Newer Title",
              updated_at: 30,
            },
            messages: [message("msg_cached", "assistant", "Cached message body")],
            status: "ready",
          })}
          workspaceId="wsp_1"
        />
      </TaskSequenceSourceProvider>
    );
    expect(
      await screen.findByRole("heading", { name: "Live Newer Title" })
    ).toBeInTheDocument();
    view.unmount();
  });

  it("keeps the transcript its height when a shown conversation is refused", async () => {
    const actions = createActions();
    const rendered = renderConversation(
      <ConversationViewWithDraft
        actions={actions}
        state={state({
          status: "error",
          errorKind: "not-found",
          messages: [message("msg_existing", "assistant", "Earlier reply")],
        })}
      />
    );

    const notice = await screen.findByText("This conversation cannot be opened");
    expect(notice).toBeVisible();
    expect(rendered.container.querySelector(".comma-chat-terminal-state")).toBeNull();
    expect(screen.getByText("Earlier reply")).toBeVisible();
  });

  it.each([
    ["loading", state({ status: "loading" })],
    ["an unavailable read", state({ status: "error", errorKind: "unauthorized" })],
  ])(
    "keeps a canonical Conversation sendable while the channel reports %s",
    async (_label, degradedState) => {
      const actions = createActions();
      const draft = "继续发送";
      const rendered = renderConversation(
        <ConversationViewWithDraft
          actions={actions}
          state={{
            ...degradedState,
            draft,
            messages: [message("msg_existing", "assistant", "上一条消息")],
          }}
        />
      );

      const send = await screen.findByRole("button", { name: "Send message" });
      expect(send).toBeEnabled();
      fireEvent.click(send);
      expect(actions.send).toHaveBeenCalledOnce();
      expect(actions.send).toHaveBeenCalledWith(draft, { skills: [] });

      rendered.unmount();
    }
  );

  it("labels task conversations with the canonical localized header status", async () => {
    const actions = createActions();
    renderConversation(
      <CommaI18nProvider locale="zh-CN">
        <ConversationViewWithDraft
          actions={actions}
          state={state({
            conversation: {
              id: "cnv_task",
              kind: "agent_task",
              status: "running",
              title: "Review task",
              group_id: "grp_1",
            },
          })}
        />
      </CommaI18nProvider>
    );

    const metadata = await screen.findByTestId("task-conversation-status");
    expect(
      screen.getByRole("heading", { level: 1, name: "Review task" })
    ).toBeVisible();
    expect(metadata).not.toHaveTextContent("任务");
    expect(metadata).toHaveTextContent("进行中");
    expect(metadata).not.toHaveTextContent("running");
  });

  it("renders ready-for-review metadata from the canonical status bucket", async () => {
    const actions = createActions();
    renderConversation(
      <CommaI18nProvider locale="zh-CN">
        <ConversationViewWithDraft
          actions={actions}
          state={state({
            conversation: {
              id: "cnv_task_review",
              kind: "agent_task",
              status: "ready_for_review",
              title: "Review task",
              group_id: "grp_1",
            },
          })}
        />
      </CommaI18nProvider>
    );

    const metadata = await screen.findByTestId("task-conversation-status");
    expect(metadata).not.toHaveTextContent("任务");
    expect(metadata).toHaveTextContent("待审核");
    expect(metadata).not.toHaveTextContent("ready_for_review");
  });

  it("ends an in-progress Task by hand at the exact version", async () => {
    const setTaskStatus = vi.fn().mockResolvedValue(undefined);
    const actions = { ...createActions(), setTaskStatus };
    const running = state({
      conversation: {
        id: "cnv_task_running",
        kind: "agent_task",
        status: "active",
        title: "Running task",
        group_id: "grp_1",
        updated_at: 5,
      },
    });

    const rendered = renderConversation(
      <ConversationViewWithDraft actions={actions} state={running} />
    );

    fireEvent.click(await screen.findByRole("button", { name: "In progress" }));
    fireEvent.click(await screen.findByRole("menuitem", { name: "Cancelled" }));
    await waitFor(() => expect(setTaskStatus).toHaveBeenCalledWith("cancelled", 5));
    // The panel has no separate Done button and the transcript no review card.
    expect(screen.queryByRole("button", { name: "Done" })).toBeNull();
    expect(screen.queryByTestId("task-review-action")).toBeNull();
    rendered.unmount();

    // A Loop Task ends the same way: the server ends its Loop with it.
    renderConversation(
      <ConversationViewWithDraft actions={actions} state={running} />,
      loopSummaryCore(running.conversation!, {
        state: "active",
        cadence: { everyMinutes: 60, pattern: { kind: "interval", minutes: 60 } },
        startedAt: 1,
        wakeCount: 3,
      }).wrap
    );
    // Its Loop shows once the Task's summary is read.
    expect(await screen.findByTestId("task-panel-schedule")).toHaveTextContent(
      "Every hour"
    );
    fireEvent.click(await screen.findByRole("button", { name: "Automated" }));
    fireEvent.click(await screen.findByRole("menuitem", { name: "Done" }));
    await waitFor(() => expect(setTaskStatus).toHaveBeenLastCalledWith("completed", 5));
  });

  it("offers no review acceptance while a Loop still runs the Task", async () => {
    const actions = { ...createActions(), acceptTaskReview: vi.fn() };
    const reviewable = state({
      conversation: {
        id: "cnv_task_review",
        kind: "agent_task",
        review_version: 2,
        status: "ready_for_review",
        title: "Review task",
        group_id: "grp_1",
        updated_at: 2,
      },
    });
    // Home has no panel: the review card is where a Task is accepted.
    const rendered = renderConversation(
      <ConversationViewWithDraft actions={actions} state={reviewable} variant="home" />,
      loopSummaryCore(reviewable.conversation!, {
        state: "paused",
        startedAt: 1,
        wakeCount: 1,
      }).wrap
    );
    // The Loop comes with the Task's summary; once it is read the card is
    // gone (and it stays below once the Loop ended).
    await advance(stateSwapExitMs());
    expect(screen.queryByTestId("task-review-action")).toBeNull();
    rendered.unmount();

    // Once its Loop ended it is a plain Task again.
    renderConversation(
      <ConversationViewWithDraft actions={actions} state={reviewable} variant="home" />,
      loopSummaryCore(reviewable.conversation!, {
        state: "ended",
        reason: "completed",
        startedAt: 1,
        wakeCount: 1,
      }).wrap
    );
    await advance(stateSwapExitMs());
    expect(screen.getByTestId("task-review-action")).not.toHaveAttribute(
      "data-leaving"
    );
  });

  it("offers the details as a header popover once the route folds its column", async () => {
    class MockResizeObserver {
      readonly disconnect = vi.fn();
      readonly observe = vi.fn();
      readonly unobserve = vi.fn();
    }
    vi.stubGlobal("ResizeObserver", MockResizeObserver);
    const narrow = vi
      .spyOn(Element.prototype, "getBoundingClientRect")
      .mockReturnValue({
        bottom: 600,
        height: 600,
        left: 0,
        right: 800,
        toJSON: () => ({}),
        top: 0,
        width: 800,
        x: 0,
        y: 0,
      } as DOMRect);
    const folded = state({
      conversation: {
        id: "cnv_task_folded",
        kind: "agent_task",
        review_version: 1,
        status: "ready_for_review",
        title: "Folded task",
        group_id: "grp_1",
        updated_at: 1,
      },
    });

    const actions = { ...createActions(), setTaskStatus: vi.fn() };
    const rendered = renderConversation(
      <ConversationViewWithDraft actions={actions} state={folded} />
    );

    try {
      const trigger = await screen.findByRole("button", {
        name: "Show task details",
      });
      expect(screen.getByTestId("task-conversation-body")).toHaveAttribute(
        "data-panel-open",
        "false"
      );
      await userEvent.click(trigger);
      const popover = await screen.findByTestId("task-panel-popover");
      expect(within(popover).getByTestId("task-panel-properties")).toContainElement(
        within(popover).getByRole("button", { name: "Needs Review" })
      );
      expect(
        within(popover).getByRole("button", { name: "Needs Review" })
      ).toBeEnabled();
    } finally {
      narrow.mockRestore();
      vi.unstubAllGlobals();
      rendered.unmount();
    }
  });

  it("keeps the composer mounted and focused when a loading route resolves into a Task", async () => {
    const actions = createActions();
    const loading = state({
      conversation: undefined,
      messages: [],
      status: "loading",
    });
    const rendered = renderStatefulConversation(loading, actions);

    const prompt = await screen.findByRole("textbox", { name: "AI prompt" });
    expect(screen.queryByTestId("task-conversation-body")).toBeNull();
    prompt.focus();
    expect(document.activeElement).toBe(prompt);

    act(() => {
      rendered.setState(
        state({
          conversation: {
            id: "cnv_task_loaded",
            kind: "agent_task",
            status: "active",
            title: "Loaded task",
            group_id: "grp_1",
            updated_at: 2,
          },
          messages: [],
          status: "ready",
        })
      );
    });

    expect(screen.getByTestId("task-conversation-body")).toBeInTheDocument();
    expect(screen.getByRole("textbox", { name: "AI prompt" })).toBe(prompt);
    expect(document.activeElement).toBe(prompt);
  });

  it("keeps the chosen status after success until the canonical Task catches up", async () => {
    const setTaskStatus = vi.fn().mockResolvedValue(undefined);
    const actions = { ...createActions(), setTaskStatus };
    const running = state({
      conversation: {
        id: "cnv_task_a",
        kind: "agent_task",
        status: "active",
        title: "Task A",
        group_id: "grp_1",
        updated_at: 2,
      },
    });
    const rendered = renderStatefulConversation(running, actions);

    fireEvent.click(await screen.findByRole("button", { name: "In progress" }));
    fireEvent.click(await screen.findByRole("menuitem", { name: "Cancelled" }));
    await waitFor(() => expect(setTaskStatus).toHaveBeenCalledWith("cancelled", 2));
    const status = screen.getByTestId("task-conversation-status");
    // Settled, but the canonical Task has not arrived: no flash back.
    await act(async () => {});
    expect(status).toHaveAttribute("data-status", "cancelled");
    // The pill keeps focus, but no second change can start from the stale version.
    expect(status).toBeEnabled();
    fireEvent.click(status);
    expect(await screen.findByRole("menuitem", { name: "Done" })).toHaveAttribute(
      "aria-disabled",
      "true"
    );

    act(() => {
      rendered.setState(
        state({
          conversation: {
            ...running.conversation!,
            status: "cancelled",
            updated_at: 3,
          },
        })
      );
    });
    expect(status).toHaveAttribute("data-status", "cancelled");
  });

  it("does not leak a status error into another Task", async () => {
    const setTaskStatus = vi.fn().mockRejectedValue(new Error("conflict"));
    const actions = { ...createActions(), setTaskStatus };
    const rendered = renderStatefulConversation(
      state({
        conversation: {
          id: "cnv_task_a",
          kind: "agent_task",
          status: "active",
          title: "Task A",
          group_id: "grp_1",
          updated_at: 2,
        },
      }),
      actions
    );

    fireEvent.click(await screen.findByRole("button", { name: "In progress" }));
    fireEvent.click(await screen.findByRole("menuitem", { name: "Done" }));
    expect(await screen.findByRole("alert")).toHaveTextContent(
      "Couldn’t change the status. The Task may have changed; check it and try again."
    );
    // A failed change returns to the canonical status.
    expect(screen.getByTestId("task-conversation-status")).toHaveAttribute(
      "data-status",
      "in_progress"
    );

    act(() => {
      rendered.setState(
        state({
          conversation: {
            id: "cnv_task_b",
            kind: "agent_task",
            status: "active",
            title: "Task B",
            group_id: "grp_1",
            updated_at: 7,
          },
        })
      );
    });

    expect(screen.queryByRole("alert")).toBeNull();
  });

  it("does not leak an in-flight status change into another Task", async () => {
    let resolveStatus: (() => void) | undefined;
    const setTaskStatus = vi.fn().mockReturnValue(
      new Promise<void>((resolve) => {
        resolveStatus = resolve;
      })
    );
    const actions = { ...createActions(), setTaskStatus };
    const rendered = renderStatefulConversation(
      state({
        conversation: {
          id: "cnv_task_a",
          kind: "agent_task",
          status: "active",
          title: "Task A",
          group_id: "grp_1",
          updated_at: 2,
        },
      }),
      actions
    );

    fireEvent.click(await screen.findByRole("button", { name: "In progress" }));
    fireEvent.click(await screen.findByRole("menuitem", { name: "Done" }));
    await waitFor(() => expect(setTaskStatus).toHaveBeenCalledWith("completed", 2));
    // The chosen status shows before the request settles.
    expect(screen.getByTestId("task-conversation-status")).toHaveAttribute(
      "data-status-pending",
      "true"
    );
    expect(screen.getByTestId("task-conversation-status")).toHaveAttribute(
      "data-status",
      "done"
    );

    act(() => {
      rendered.setState(
        state({
          conversation: {
            id: "cnv_task_b",
            kind: "agent_task",
            status: "active",
            title: "Task B",
            group_id: "grp_1",
            updated_at: 7,
          },
        })
      );
    });

    expect(screen.getByTestId("task-conversation-status")).not.toHaveAttribute(
      "data-status-pending"
    );

    await act(async () => {
      resolveStatus?.();
    });
  });

  it("renders pending failure actions without moving failed text back into the composer", async () => {
    const actions = createActions();
    const pending = {
      ...pendingSend("req_1", "再补充一下各项目的人力占用情况。", "failed"),
      error: "Billing is temporarily unavailable. Try again later.",
    };
    renderConversation(
      <ConversationViewWithDraft
        actions={actions}
        state={state({
          messages: [pendingMessage(pending)],
          pending: [pending],
        })}
      />
    );

    const failedRow = await screen.findByTestId("chat-failed-row");
    expect(failedRow).toHaveTextContent(
      "Send failed · Billing is temporarily unavailable. Try again later."
    );
    expect(failedRow).not.toHaveTextContent("billing_unavailable");
    expect(screen.getByRole("textbox", { name: "AI prompt" })).toHaveTextContent(/^$/);

    fireEvent.click(within(failedRow).getByRole("button", { name: "Retry" }));
    fireEvent.click(within(failedRow).getByRole("button", { name: "Discard" }));

    expect(actions.retry).toHaveBeenCalledWith("req_1");
    expect(actions.discard).toHaveBeenCalledWith("req_1");
  });

  it("shows a credit toast while retaining the failed send for retry or discard", async () => {
    const previousHash = window.location.hash;
    const actions = createActions();
    const pending = {
      ...pendingSend("req_billing", "继续", "failed"),
      failureAction: "billing" as const,
      error: "You’re out of credits. Add credits or switch plans to continue.",
    };
    try {
      renderConversation(
        <ConversationViewWithDraft
          actions={actions}
          state={state({ messages: [pendingMessage(pending)], pending: [pending] })}
        />
      );
      const notice = await screen.findByTestId("out-of-credits");
      expect(notice).toHaveTextContent("Out of Comma credits");
      const failed = screen.getByTestId("chat-failed-row");
      fireEvent.click(within(failed).getByRole("button", { name: "Retry" }));
      fireEvent.click(within(failed).getByRole("button", { name: "Discard" }));
      expect(actions.retry).toHaveBeenCalledWith("req_billing");
      expect(actions.discard).toHaveBeenCalledWith("req_billing");
      fireEvent.click(within(notice).getByRole("button", { name: "Add credits" }));
      expect(window.location.hash).toBe(
        "#/settings?category=usage-billing&from=out_of_credits"
      );
    } finally {
      window.location.hash = previousHash;
    }
  });

  it("offers Model & API instead of Retry when the plan does not include the hosted model", async () => {
    const previousHash = window.location.hash;
    const actions = createActions();
    const pending = {
      ...pendingSend("req_model", "hello", "failed"),
      failureAction: "model" as const,
      error:
        "Your plan doesn't include this hosted model. Choose a model your plan includes, or use your own API key, subscription or station.",
    };
    try {
      renderConversation(
        <ConversationViewWithDraft
          actions={actions}
          state={state({ messages: [pendingMessage(pending)], pending: [pending] })}
        />
      );
      const failed = await screen.findByTestId("chat-failed-row");
      expect(within(failed).queryByRole("button", { name: "Retry" })).toBeNull();
      fireEvent.click(within(failed).getByRole("button", { name: "Model & API" }));
      expect(window.location.hash).toBe("#/settings?category=models");
      fireEvent.click(within(failed).getByRole("button", { name: "Discard" }));
      expect(actions.discard).toHaveBeenCalledWith("req_model");
      expect(actions.retry).not.toHaveBeenCalled();
    } finally {
      window.location.hash = previousHash;
    }
  });

  it("withdraws a funding stop's toast once the participant runs again", async () => {
    const actions = createActions();
    const control: {
      setStatus?: (
        status: Pick<ChatParticipantStatus, "state" | "status" | "issue">
      ) => void;
    } = {};
    function Harness() {
      const [status, update] = useState<
        Pick<ChatParticipantStatus, "state" | "status" | "issue">
      >({ state: "error", status: "error: stopped", issue: "insufficient_credits" });
      control.setStatus = update;
      return (
        <ConversationViewWithDraft
          actions={actions}
          state={state({
            messages: [message("msg_funding", "user", "Continue")],
            participantStatus: {
              conversationId: "cnv_1",
              participantId: "ptp_1",
              updatedAt: 1_780_000_000_300,
              ...status,
            },
          })}
        />
      );
    }
    renderConversation(<Harness />);
    expect(await screen.findByTestId("out-of-credits")).toHaveTextContent(
      "Out of Comma credits"
    );

    act(() => control.setStatus?.({ state: "active", status: "thinking" }));
    await waitFor(() => expect(screen.queryByTestId("out-of-credits")).toBeNull());

    act(() =>
      control.setStatus?.({
        state: "error",
        status: "error: stopped",
        issue: "provider_quota_exhausted",
      })
    );
    expect(await screen.findByTestId("provider-quota")).toBeVisible();

    act(() => control.setStatus?.({ state: "active", status: "thinking" }));
    await waitFor(() => expect(screen.queryByTestId("provider-quota")).toBeNull());
  });

  it.each([
    ["standard", 2],
    ["team", 0],
    ["guest", 0],
  ] as const)(
    "reads a %s workspace's plan warning again at %i of two sign-in stops",
    async (kind, reads) => {
      const control: { stop?: (updatedAt: number) => void } = {};
      function Harness() {
        const [updatedAt, stop] = useState(0);
        control.stop = stop;
        return (
          <ConversationViewWithDraft
            actions={createActions()}
            state={state({
              messages: [message("msg_plan", "user", "Continue")],
              participantStatus: {
                conversationId: "cnv_1",
                participantId: "ptp_1",
                updatedAt,
                status: "",
                ...(updatedAt === 0
                  ? { state: "active" }
                  : { state: "error", issue: "subscription_authentication_required" }),
              },
            })}
            workspaceId="wsp_1"
          />
        );
      }
      const core = createScriptedCore({
        values: ({ topic }) =>
          topic === "workspace"
            ? { status: "ready", workspace: { id: "wsp_1", name: "Mine", kind } }
            : undefined,
      });
      renderConversation(<Harness />, core.wrap);
      await act(async () => {});
      expect(core.sentTo("providerWarning.refresh")).toEqual([]);
      for (const at of [1_780_000_000_300, 1_780_000_000_300, 1_780_000_009_000]) {
        act(() => control.stop?.(at));
        await act(async () => {});
      }
      expect(core.sentTo("providerWarning.refresh")).toEqual(
        Array.from({ length: reads }, () => ({ workspace: "wsp_1" }))
      );
    }
  );

  it("translates mounted desktop notices and keeps only the recording card for worker instructions", async () => {
    const prompt =
      "Process this saved meeting recording in THIS Task. Do not create another Task.";
    const recording = { messageType: "meeting_recording", brief: true };
    const cloud = "Sending Robin to join the meeting…";
    const rows = [
      message("start", "assistant", "Meeting detected. Waiting for recording.", {
        messageType: "meeting_context",
      }),
      message("audio", "user", prompt, {
        ...recording,
        attachments: [
          {
            blockType: "file" as const,
            fileName: "Meeting.m4a",
            title: "Meeting.m4a",
            mimeType: "audio/mp4",
            size: 2048,
          },
        ],
      }),
      message("fallback", "user", prompt, recording),
      message("off", "user", "Meeting audio saved. Smart summary is off.", recording),
      message("failed", "assistant", "Import failed", {
        actorType: "system",
        messageType: "meeting_recording_failed",
      }),
      message("cloud", "assistant", cloud, { messageType: "meeting_context" }),
    ];
    const { container, switchLocale } = renderWithLocale(
      conversationTree(
        <ConversationViewWithDraft
          actions={createActions()}
          state={state({ messages: rows })}
        />
      )
    );
    await screen.findByText("Meeting recording saved.");
    const audio = containerArticle(container, "audio");
    expect(audio).toHaveTextContent("Meeting.m4a");
    expect(audio).not.toHaveTextContent("Meeting recording saved.");
    expect(container).not.toHaveTextContent(prompt);
    expect(container).toHaveTextContent("Meeting detected. Waiting for recording.");
    expect(container).toHaveTextContent("Meeting audio saved. Smart summary is off.");
    expect(container).toHaveTextContent("Could not import the meeting recording");
    switchLocale("zh-CN");
    await screen.findByText("会议录音已保存。");
    expect(container).toHaveTextContent("检测到会议，等待开始录音。");
    expect(container).toHaveTextContent("会议录音已保存，智能纪要已关闭。");
    expect(container).toHaveTextContent("多次重试后仍无法从桌面设备导入会议录音。");
    expect(container).toHaveTextContent(cloud);
    expect(resolveChatMessageText(audio, rows)).toBe("会议录音已保存。");
    expect(container).not.toHaveTextContent(prompt);
  });

  it.each([
    ["en", "zh-CN", "timeout"],
    ["zh-CN", "en", "timeout"],
    ["en", "zh-CN", "too_many"],
    ["zh-CN", "en", "too_many"],
  ] as const)(
    "refreshes the notification from %s to %s and back in place for %s",
    async (from, to, code) => {
      const { switchLocale } = renderWithLocale(
        conversationTree(
          <ConversationViewWithDraft
            actions={createActions()}
            state={state({
              draftAttachments: [
                {
                  error: { code },
                  id: "att",
                  isImage: false,
                  name: "notes.txt",
                  path: undefined,
                  size: 4,
                  status: "failed",
                },
              ],
            })}
          />
        ),
        from
      );
      const notice = await screen.findByTestId("chat-upload-error");
      const retry = within(notice).getByRole("button", {
        name: from === "en" ? "Retry upload" : "重试上传",
      });
      for (const [index, lang] of [from, to, from].entries()) {
        if (index > 0) switchLocale(lang);
        const en = lang === "en";
        expect(screen.getByTestId("chat-upload-error")).toBe(notice);
        expect(notice).toHaveTextContent(
          en ? "notes.txt upload failed" : "notes.txt 上传失败"
        );
        expect(notice).toHaveTextContent(
          code === "too_many"
            ? en
              ? "A message can include up to 8 attachments"
              : "一条消息最多包含 8 个附件"
            : en
              ? "Upload timed out"
              : "上传超时"
        );
        expect(
          within(notice).getByRole("button", { name: en ? "Retry upload" : "重试上传" })
        ).toBe(retry);
        expect(
          within(notice).getByRole("button", {
            name: en ? "Remove attachment" : "移除附件",
          })
        ).toBeVisible();
      }
      fireEvent.click(
        within(notice).getByRole("button", {
          name: from === "en" ? "Dismiss notification" : "关闭通知",
        })
      );
      await waitFor(() => expect(screen.queryByTestId("chat-upload-error")).toBeNull());
      for (const lang of [to, from]) {
        switchLocale(lang);
        await advance(600);
        expect(screen.queryByTestId("chat-upload-error")).toBeNull();
      }
    }
  );

  it.each(["chat-upload-error", "chat-sync-warning"])(
    "translates a live %s without reviving a closed one",
    async (id) => {
      const upload = id === "chat-upload-error";
      const actions = createActions();
      const { switchLocale: setLocale } = renderWithLocale(
        conversationTree(
          <ConversationViewWithDraft
            actions={actions}
            state={state(
              upload
                ? {
                    draftAttachments: [
                      {
                        error: "Offline",
                        id: "a",
                        isImage: false,
                        name: "spec.pdf",
                        path: undefined,
                        size: 4,
                        status: "failed",
                      },
                    ],
                  }
                : { syncWarning: "suspect-empty" }
            )}
          />
        )
      );
      const notice = await screen.findByTestId(id);
      const button = within(notice).getByRole("button", {
        name: upload ? "Retry upload" : "Retry now",
      });
      setLocale("zh-CN");
      expect(screen.getByTestId(id)).toBe(notice);
      expect(notice).toHaveTextContent(
        upload ? "spec.pdf 上传失败" : "同步异常，内容可能不是最新。"
      );
      expect(
        within(notice).getByRole("button", { name: upload ? "重试上传" : "立即重试" })
      ).toBe(button);
      setLocale("en");
      expect(notice).toHaveTextContent(
        upload
          ? "spec.pdf upload failed"
          : "Sync issue. This content may be out of date."
      );
      fireEvent.click(
        within(notice).getByRole("button", { name: "Dismiss notification" })
      );
      await waitFor(() => expect(screen.queryByTestId(id)).toBeNull());
      for (const language of ["zh-CN", "en"] as const) {
        setLocale(language);
        await act(() => vi.advanceTimersByTimeAsync(600));
        expect(screen.queryByTestId(id)).toBeNull();
      }
    }
  );

  it("only surfaces the sync-warning toast while the surface is active", async () => {
    const actions = createActions();
    const control: { setSurfaceActive?: (active: boolean) => void } = {};
    function Harness() {
      const [surfaceActive, setSurfaceActive] = useState(false);
      control.setSurfaceActive = setSurfaceActive;
      return (
        <ConversationViewWithDraft
          actions={actions}
          state={state({ syncWarning: "suspect-empty" })}
          surfaceActive={surfaceActive}
        />
      );
    }

    renderConversation(<Harness />);
    await act(async () => {
      await flush();
    });
    expect(screen.queryByTestId("chat-sync-warning")).toBeNull();

    act(() => control.setSurfaceActive?.(true));
    const notice = await screen.findByTestId("chat-sync-warning");
    expect(notice).toBeVisible();
    fireEvent.click(within(notice).getByRole("button", { name: "Retry now" }));
    expect(actions.refresh).toHaveBeenCalledTimes(1);

    act(() => control.setSurfaceActive?.(false));
    await waitFor(() => expect(screen.queryByTestId("chat-sync-warning")).toBeNull());
  });

  it("dismisses the sync-warning toast without throwing when retry hits a stale session", async () => {
    const actions = {
      ...createActions(),
      refresh: vi.fn(() => {
        throw new StaleChatSessionError();
      }),
    };

    renderConversation(
      <ConversationViewWithDraft
        actions={actions}
        state={state({ syncWarning: "suspect-empty" })}
      />
    );

    const notice = await screen.findByTestId("chat-sync-warning");
    expect(() => {
      fireEvent.click(within(notice).getByRole("button", { name: "Retry now" }));
    }).not.toThrow();
    await waitFor(() => expect(screen.queryByTestId("chat-sync-warning")).toBeNull());
  });

  it("says a dropped connection beside the title, never as a toast", async () => {
    const actions = createActions();
    const control: { setWarning?: (warning: "stale" | undefined) => void } = {};
    function Harness() {
      const [syncWarning, setWarning] = useState<"stale" | undefined>("stale");
      control.setWarning = setWarning;
      return (
        <ConversationViewWithDraft actions={actions} state={state({ syncWarning })} />
      );
    }

    renderConversation(<Harness />);
    const status = await screen.findByTestId("chat-sync-paused");
    expect(status).toHaveTextContent("Sync paused. Reconnecting…");
    expect(screen.getByRole("heading", { level: 1 }).parentElement).toContainElement(
      status
    );
    expect(screen.queryByTestId("chat-sync-warning")).toBeNull();
    expect(screen.queryByRole("button", { name: "Retry now" })).toBeNull();

    act(() => control.setWarning?.(undefined));
    expect(screen.queryByTestId("chat-sync-paused")).toBeNull();
  });

  it("keeps only the spinner of a dropped connection in the rail", async () => {
    renderConversation(
      <ConversationViewWithDraft
        actions={createActions()}
        state={state({ syncWarning: "stale" })}
        variant="rail"
      />
    );
    const status = await screen.findByTestId("chat-sync-paused");
    expect(status).toHaveAccessibleName("Sync paused. Reconnecting…");
    expect(status).toHaveTextContent("");
  });

  it("puts a dropped connection in Home's top row", async () => {
    renderConversation(
      <ConversationViewWithDraft
        actions={createActions()}
        state={state({ syncWarning: "stale" })}
        variant="home"
      />
    );
    const status = await screen.findByTestId("chat-sync-paused");
    expect(status.closest("[data-agent-browser-header]")).not.toBeNull();
    expect(screen.queryByTestId("chat-sync-warning")).toBeNull();
  });

  it("names what ran out and how to fix it, once per stop, in the toast and under the status line", async () => {
    const previousHash = window.location.hash;
    const open = vi.spyOn(window, "open").mockReturnValue(null);
    const actions = createActions();
    const control: {
      setStop?: (stop: Pick<ChatParticipantStatus, "issue" | "issueDetail">) => void;
    } = {};
    function Harness() {
      const [stop, update] = useState<
        Pick<ChatParticipantStatus, "issue" | "issueDetail">
      >({
        issue: "provider_quota_exhausted",
        issueDetail: {
          source: "anthropic",
          profileId: "prof_1",
          profileName: "Team Claude key",
        },
      });
      control.setStop = update;
      return (
        <ConversationViewWithDraft
          actions={actions}
          state={state({
            messages: [message("msg_funding", "user", "Continue")],
            participantStatus: {
              conversationId: "cnv_1",
              participantId: "ptp_1",
              state: "error",
              status: "error: stopped",
              updatedAt: 1_780_000_000_300,
              ...stop,
            },
          })}
        />
      );
    }
    try {
      renderConversation(<Harness />);
      const provider = await screen.findByTestId("provider-quota");
      expect(provider).toHaveTextContent("Anthropic API key is out of funds");
      expect(provider).toHaveTextContent(
        "“Team Claude key” has no balance left at Anthropic, and Comma credits don’t cover it."
      );
      expect(screen.queryByTestId("out-of-credits")).toBeNull();
      // The status line's card names the stop as the toast does.
      const card = screen.getByTestId("participant-status-slot");
      expect(card).toHaveTextContent("Anthropic API key is out of funds");
      expect(card).toHaveTextContent(
        "“Team Claude key” has no balance left at Anthropic, and Comma credits don’t cover it."
      );
      fireEvent.click(
        within(provider).getByRole("button", { name: "Open Anthropic billing" })
      );
      expect(open).toHaveBeenCalledWith(
        "https://console.anthropic.com/settings/billing",
        "_blank",
        "noopener,noreferrer"
      );
      await waitFor(() => expect(screen.queryByTestId("provider-quota")).toBeNull());

      // The same stop, read again, stays dismissed; its fix stays under the status line.
      act(() =>
        control.setStop?.({
          issue: "provider_quota_exhausted",
          issueDetail: {
            source: "anthropic",
            profileId: "prof_1",
            profileName: "Team Claude key",
          },
        })
      );
      expect(screen.queryByTestId("provider-quota")).toBeNull();
      fireEvent.click(
        within(screen.getByTestId("chat-funding-actions")).getByRole("button", {
          name: "Model & API",
        })
      );
      expect(window.location.hash).toBe("#/settings?category=models&profile=prof_1");

      act(() => control.setStop?.({ issue: "insufficient_credits" }));
      expect(await screen.findByTestId("out-of-credits")).toHaveTextContent(
        "Out of Comma credits"
      );
      expect(
        within(screen.getByTestId("chat-funding-actions")).getByRole("button", {
          name: "Add credits",
        })
      ).toBeVisible();

      const resetAt = Math.floor(Date.now() / 1000) + 3600;
      act(() =>
        control.setStop?.({
          issue: "quota_exhausted",
          issueDetail: { source: "claude", resetAt },
        })
      );
      const limit = await screen.findByTestId("provider-quota");
      expect(limit).toHaveTextContent("Claude subscription hit its usage limit");
      expect(limit).toHaveTextContent("It resets at");
      expect(within(limit).getByRole("button", { name: "Switch model" })).toBeVisible();
      // The card's title swaps in as the status line's text does.
      expect(
        await within(screen.getByTestId("participant-status-slot")).findByText(
          "Claude subscription hit its usage limit"
        )
      ).toBeVisible();
      expect(screen.getByTestId("participant-status-slot")).toHaveTextContent(
        "It resets at"
      );
      expect(
        within(screen.getByTestId("chat-funding-actions")).getByRole("button", {
          name: "Switch model",
        })
      ).toBeVisible();

      // Without detail the copy still says who bills it and where to look.
      act(() => control.setStop?.({ issue: "provider_quota_exhausted" }));
      const generic = await screen.findByTestId("provider-quota");
      expect(generic).toHaveTextContent("Your model provider account is out of funds");
      expect(within(generic).queryByRole("button", { name: /billing/ })).toBeNull();

      // A subscription plan that ran out resets; it is not an API key to top up.
      act(() =>
        control.setStop?.({
          issue: "provider_quota_exhausted",
          issueDetail: { source: "github-copilot" },
        })
      );
      expect(await screen.findByTestId("provider-quota")).toHaveTextContent(
        "GitHub Copilot subscription hit its usage limit"
      );
    } finally {
      open.mockRestore();
      window.location.hash = previousHash;
    }
  });

  it("sends while an attachment uploads and disables submit while one failed", async () => {
    const actions = createActions();
    const uploading = renderConversation(
      <ConversationViewWithDraft
        actions={actions}
        state={state({
          draft: "",
          draftAttachments: [
            {
              error: undefined,
              id: "att_1",
              isImage: false,
              name: "report.txt",
              path: undefined,
              size: 12,
              status: "uploading",
            },
          ],
        })}
      />
    );

    // A file alone is something to send, uploaded or not.
    const send = await screen.findByRole("button", { name: "Send message" });
    expect(send).toBeEnabled();
    fireEvent.click(send);
    expect(actions.send).toHaveBeenCalledTimes(1);
    uploading.unmount();

    renderConversation(
      <ConversationViewWithDraft
        actions={actions}
        state={state({
          draft: "read this",
          draftAttachments: [
            {
              error: "文件超过 10MB 上限",
              id: "att_2",
              isImage: false,
              name: "huge.txt",
              path: undefined,
              size: 10_000_001,
              status: "failed",
            },
          ],
        })}
      />
    );

    const failedRow = await screen.findByTestId("chat-upload-error");
    expect(failedRow).toHaveTextContent("huge.txt upload failed");
    expect(failedRow).toHaveTextContent("文件超过 10MB 上限");
    expect(screen.getByRole("button", { name: "Send message" })).toBeDisabled();
    fireEvent.click(within(failedRow).getByRole("button", { name: "Retry upload" }));
    fireEvent.click(
      within(failedRow).getByRole("button", { name: "Remove attachment" })
    );
    expect(actions.retryAttachment).toHaveBeenCalledWith("att_2");
    expect(actions.removeAttachment).toHaveBeenCalledWith("att_2");
  });

  it("keeps an uploaded image loading until its own thumbnail is ready", async () => {
    const actions = createActions();
    let resolvePreview: (value: { release: () => void; url: string }) => void;
    const previewReady = new Promise<{ release: () => void; url: string }>(
      (resolve) => {
        resolvePreview = resolve;
      }
    );

    renderConversation(
      <ConversationViewWithDraft
        actions={{
          ...actions,
          previewLocalFile: () => previewReady,
        }}
        state={state({
          draftAttachments: [
            {
              error: undefined,
              id: `lfi1_${"a".repeat(43)}`,
              isImage: true,
              name: "shot.png",
              path: undefined,
              size: 1_024,
              status: "uploaded",
            },
          ],
        })}
      />
    );

    // The upload is done but the thumbnail is not decoded yet. Falling through
    // to "ready" here would paint the placeholder fill for a frame, which
    // reads as a wrong image flashing between the spinner and the real one.
    const tile = await screen.findByTestId("image-attachment");
    await waitFor(() =>
      expect(tile.querySelector('[data-state="loading"]')).not.toBeNull()
    );
    expect(screen.queryByRole("img", { name: "shot.png" })).toBeNull();

    await act(async () => {
      resolvePreview({ release: () => {}, url: "blob:local/shot.png" });
      await Promise.resolve();
    });

    const image = await screen.findByRole("img", { name: "shot.png" });
    expect(image).toHaveAttribute("src", "blob:local/shot.png");
  });

  it("aggregates multiple upload failures into a single toast", async () => {
    const actions = createActions();
    renderConversation(
      <ConversationViewWithDraft
        actions={actions}
        state={state({
          draft: "three broken images",
          draftAttachments: [
            failedImageAttachment("att_a", "a.png"),
            failedImageAttachment("att_b", "b.png"),
            failedImageAttachment("att_c", "c.png"),
          ],
        })}
      />
    );

    const failedToast = await screen.findByTestId("chat-upload-error");
    expect(screen.getAllByTestId("chat-upload-error")).toHaveLength(1);
    expect(failedToast).toHaveTextContent("3 attachments failed to upload");
    // Identical failure reasons collapse into the shared detail line.
    expect(failedToast).toHaveTextContent("Reconnect this workspace's Comma station.");
    fireEvent.click(within(failedToast).getByRole("button", { name: "Retry upload" }));
    expect(actions.retryAttachment).toHaveBeenCalledTimes(3);
    expect(actions.retryAttachment).toHaveBeenCalledWith("att_a");
    expect(actions.retryAttachment).toHaveBeenCalledWith("att_c");
    fireEvent.click(
      within(failedToast).getByRole("button", { name: "Remove attachment" })
    );
    expect(actions.removeAttachment).toHaveBeenCalledTimes(3);
  });

  it("offers no retry for a file no upload takes, only its removal", async () => {
    const actions = createActions();
    renderConversation(
      <ConversationViewWithDraft
        actions={actions}
        state={state({
          draft: "a huge clip",
          draftAttachments: [
            {
              ...failedImageAttachment("att_big", "TF.mp4"),
              error: "The file exceeds the 512 MB limit",
              refused: true,
            },
          ],
        })}
      />
    );

    const failedToast = await screen.findByTestId("chat-upload-error");
    expect(failedToast).toHaveTextContent("The file exceeds the 512 MB limit");
    expect(
      within(failedToast).queryByRole("button", { name: "Retry upload" })
    ).toBeNull();
    fireEvent.click(
      within(failedToast).getByRole("button", { name: "Remove attachment" })
    );
    expect(actions.removeAttachment).toHaveBeenCalledWith("att_big");
  });

  it("keeps simultaneous composer recovery toasts independently owned", async () => {
    const firstActions = createActions();
    const secondActions = createActions();

    function SimultaneousComposers() {
      const [firstResolved, setFirstResolved] = useState(false);
      return (
        <>
          <button onClick={() => setFirstResolved(true)} type="button">
            Resolve first producer
          </button>
          <ConversationViewWithDraft
            actions={firstActions}
            state={state({
              conversation: {
                id: "cnv_first",
                kind: "user_chat",
                status: "active",
                title: "First",
                group_id: "grp_1",
              },
              draftAttachments: firstResolved
                ? []
                : [failedImageAttachment("att_first", "first.png")],
            })}
          />
          <ConversationViewWithDraft
            actions={secondActions}
            state={state({
              conversation: {
                id: "cnv_second",
                kind: "user_chat",
                status: "active",
                title: "Second",
                group_id: "grp_1",
              },
              draftAttachments: [failedImageAttachment("att_second", "second.png")],
            })}
          />
        </>
      );
    }

    renderConversation(<SimultaneousComposers />);
    await waitFor(() =>
      expect(screen.getAllByTestId("chat-upload-error")).toHaveLength(2)
    );

    fireEvent.click(screen.getByRole("button", { name: "Resolve first producer" }));

    await waitFor(() =>
      expect(screen.getAllByTestId("chat-upload-error")).toHaveLength(1)
    );
    expect(screen.getByTestId("chat-upload-error")).toHaveTextContent("second.png");
  });

  it("keeps the composer immediately reusable while authoritative pending rows animate", async () => {
    const geometry = mockOutgoingBubbleGeometry();

    const onSend = vi.fn();
    try {
      const view = renderConversation(<SendLifecycleHarness onSend={onSend} />);

      fireEvent.click(await screen.findByRole("button", { name: "Send message" }));

      await waitFor(() => expect(onSend).toHaveBeenCalledWith("Ship renderer parity"));
      expect(view.container.querySelectorAll('[data-source="pending"]')).toHaveLength(
        1
      );
      const firstOutgoingBubble = await waitFor(() => {
        const bubble = view.container.querySelector<HTMLElement>(
          '.comma-chat-user-bubble[data-outgoing-presentation="flying"]'
        );
        expect(bubble).not.toBeNull();
        return bubble!;
      });
      const textbox = screen.getByRole("textbox", { name: "AI prompt" });
      expect(textbox).toBeEnabled();
      expect(textbox).toHaveTextContent(/^$/);
      expect(screen.queryByRole("button", { name: "Send message" })).toBeNull();
      expect(screen.getByRole("button", { name: "Voice input" })).toBeEnabled();
      expect(screen.queryByTestId("ai-input-submit-spinner")).toBeNull();

      typeIntoComposerRichEditor(textbox, "Send a second thought");
      const secondSendButton = screen.getByRole("button", { name: "Send message" });
      expect(secondSendButton).toBeEnabled();
      expect(firstOutgoingBubble).toBeInTheDocument();
      fireEvent.click(secondSendButton);

      await waitFor(() =>
        expect(onSend).toHaveBeenNthCalledWith(2, "Send a second thought")
      );
      await waitFor(() =>
        expect(view.container.querySelectorAll('[data-source="pending"]')).toHaveLength(
          2
        )
      );
      await waitFor(() =>
        expect(
          view.container.querySelectorAll(
            '.comma-chat-user-bubble[data-outgoing-presentation="flying"]'
          )
        ).toHaveLength(2)
      );
      expect(view.container.querySelectorAll(".comma-chat-user-bubble")).toHaveLength(
        2
      );
      expect(textbox).toHaveTextContent(/^$/);
      expect(screen.queryByTestId("ai-input-submit-spinner")).toBeNull();
    } finally {
      geometry.mockRestore();
    }
  });

  // Neither another platform's message nor Quick Chat's came from this composer.
  it("keeps the Comma outgoing transition through ACK when an external user message arrives first", () =>
    keepsOutgoingTransitionPast({ platformSource: "wechat" }));
  it("keeps the Comma outgoing transition through ACK when a Quick Chat user message arrives first", () =>
    keepsOutgoingTransitionPast({ messageType: "quick_chat" }));

  async function keepsOutgoingTransitionPast(origin: Partial<ChatMessage>) {
    const geometry = mockOutgoingBubbleGeometry();
    const animate = vi.fn(
      (
        _keyframes: Keyframe[] | PropertyIndexedKeyframes,
        _options?: number | KeyframeAnimationOptions
      ) =>
        ({
          cancel: vi.fn(),
          pause: vi.fn(),
          play: vi.fn(),
          currentTime: null,
          finished: new Promise<Animation>(() => {}),
        }) as unknown as Animation
    );
    stubProperty(Element.prototype, "animate", {
      configurable: true,
      value: animate,
    });

    const pending = message("pending:req_motion", "user", "带动画进入", {
      clientRequestId: "req_motion",
      delivery: "sending",
      source: "pending",
    });
    const external = message("msg_external", "user", "External incoming", origin);
    const launch: ChatOutgoingLaunch = {
      existingTurnKeys: new Set(),
      expiresAt: Date.now() + 4_000,
      id: 41,
      sourceFrame: {
        bottom: 736,
        height: 64,
        left: 144,
        right: 536,
        top: 672,
        width: 392,
      },
      text: "带动画进入",
    };

    try {
      const view = render(
        <ConversationThread
          messages={[external, pending]}
          onDiscard={() => {}}
          onRetry={() => {}}
          outgoingLaunches={[launch]}
          groupId="grp_1"
          workspaceId="wsp_1"
        />
      );
      const pendingArticle = containerArticle(view.container, "pending:req_motion");
      const pendingBubble = pendingArticle.querySelector<HTMLElement>(
        ".comma-chat-user-bubble"
      );

      expect(pendingBubble).not.toBeNull();
      await waitFor(() =>
        expect(pendingBubble).toHaveAttribute("data-outgoing-presentation", "flying")
      );
      expect(pendingBubble).toHaveAttribute("popover", "manual");
      const pendingSlot = pendingBubble?.closest<HTMLElement>(
        ".comma-chat-user-bubble-slot"
      );
      expect(pendingSlot).toHaveAttribute("data-outgoing-presentation-slot", "true");
      expect(pendingSlot).toHaveStyle({ height: "64px", width: "220px" });
      expect(view.container.querySelectorAll(".comma-chat-user-bubble")).toHaveLength(
        2
      );
      expect(
        containerArticle(view.container, external.messageId).querySelector(
          ".comma-chat-user-bubble"
        )
      ).not.toHaveAttribute("data-outgoing-presentation");
      // The bubble, its material plane, and text share one playback clock.
      // The slot and turn keep their landed layout, so nothing animates them.
      expect(animate).toHaveBeenCalledTimes(3);
      const originalAnimations = animate.mock.results.map((result) => result.value);
      for (const animation of originalAnimations) {
        expect(animation.pause).toHaveBeenCalledOnce();
        expect(animation.currentTime).toBe(0);
      }
      await waitFor(() => {
        for (const animation of originalAnimations) {
          expect(animation.play).toHaveBeenCalledOnce();
        }
      });
      const content = pendingBubble?.querySelector(".comma-chat-user-bubble-content");
      const textAnimationIndex = animate.mock.contexts.indexOf(content);
      expect(textAnimationIndex).toBeGreaterThanOrEqual(0);
      const textFrames = animate.mock.calls[textAnimationIndex]![0];
      expect(Array.isArray(textFrames)).toBe(true);
      expect(
        (textFrames as Keyframe[])
          .filter((frame) => frame.transform !== undefined)
          .every((frame) => String(frame.transform).startsWith("translate3d("))
      ).toBe(true);

      view.rerender(
        <ConversationThread
          messages={[
            external,
            message("msg_server", "user", "带动画进入", {
              clientRequestId: "req_motion",
              delivery: "sent",
              source: "server",
            }),
          ]}
          onDiscard={() => {}}
          onRetry={() => {}}
          outgoingLaunches={[launch]}
          groupId="grp_1"
          workspaceId="wsp_1"
        />
      );

      const acknowledgedArticle = containerArticle(view.container, "msg_server");
      expect(acknowledgedArticle).toBe(pendingArticle);
      expect(acknowledgedArticle.querySelector(".comma-chat-user-bubble")).toBe(
        pendingBubble
      );
      expect(pendingBubble).toHaveAttribute("data-outgoing-presentation", "flying");
      expect(view.container.querySelectorAll(".comma-chat-user-bubble")).toHaveLength(
        2
      );
      expect(animate).toHaveBeenCalledTimes(3);
      for (const animation of originalAnimations) {
        expect(animation.cancel).not.toHaveBeenCalled();
        expect(animation.play).toHaveBeenCalledOnce();
      }
    } finally {
      geometry.mockRestore();
    }
  }

  it("presents the assistant draft as a response bubble", async () => {
    const view = renderStatefulConversation(
      state({ messages: [message("msg_latest_user", "user", "没有活动")] })
    );
    await screen.findByText("没有活动");
    const latestUserRow = view.container.querySelector(
      '[data-message-id="msg_latest_user"]'
    );

    expect(latestUserRow).not.toBeNull();
    const participantStatusSlot = screen.getByTestId("participant-status-slot");
    expect(participantStatusSlot).toHaveAttribute("data-active", "false");
    const timestamp = screen.getByTestId("chat-conversation-time-msg_latest_user");
    expect(timestamp.nextElementSibling).toBe(latestUserRow);
    expect(latestUserRow?.nextElementSibling).toBe(participantStatusSlot);

    act(() => {
      view.setState(
        state({
          assistantDraft: {
            conversationId: "cnv_1",
            draftId: "draft_held",
            responseKey: "rsp_held",
            sourceMessageIds: ["msg_latest_user"],
            status: "completed",
            text: "等待 canonical",
          },
          messages: [message("msg_latest_user", "user", "没有活动")],
        })
      );
    });
    const draft = screen.getByTestId("chat-assistant-draft");
    expect(draft).toHaveTextContent("等待 canonical");
    expect(latestUserRow?.nextElementSibling).toBe(draft);
    expect(draft.nextElementSibling).toBe(participantStatusSlot);
    expect(participantStatusSlot).toHaveAttribute("data-active", "false");
  });

  it("sends every message immediately while a reply is streaming", async () => {
    const onDraftChange = vi.fn();
    const onSend = vi.fn();
    renderConversation(
      <StreamingLifecycleHarness onDraftChange={onDraftChange} onSend={onSend} />
    );

    const textbox = await screen.findByRole("textbox", { name: "AI prompt" });
    expect(textbox).toBeEnabled();
    typeIntoComposerRichEditor(textbox, "Keep editing");
    expect(onDraftChange).toHaveBeenCalledWith("Keep editing");
    const sendButton = screen.getByRole("button", { name: "Send message" });
    expect(sendButton).toBeEnabled();
    expect(screen.queryByTestId("ai-input-submit-spinner")).toBeNull();

    fireEvent.click(sendButton);
    expect(onSend).toHaveBeenCalledWith("Keep editing", { skills: [] });
  });

  it("submits immediately with Cmd+Enter while a reply is streaming", async () => {
    const onDraftChange = vi.fn();
    const onSend = vi.fn();
    renderConversation(
      <StreamingLifecycleHarness onDraftChange={onDraftChange} onSend={onSend} />
    );

    const textbox = await screen.findByRole("textbox", { name: "AI prompt" });
    typeIntoComposerRichEditor(textbox, "Send this one");
    fireEvent.keyDown(textbox, { key: "Enter", metaKey: true });

    expect(onSend).toHaveBeenCalledWith("Send this one", { skills: [] });
  });

  it("sends immediately after a retained failed activity", async () => {
    const actions = createActions();
    renderConversation(
      <ConversationViewWithDraft
        actions={actions}
        state={state({
          activity: { status: "failed" },
          draft: "Recover after failure",
          messages: [message("msg_failed_activity", "user", "Original prompt")],
        })}
      />
    );

    fireEvent.click(await screen.findByRole("button", { name: "Send message" }));

    expect(actions.send).toHaveBeenCalledWith("Recover after failure", {
      skills: [],
    });
  });

  it("shows localized active feedback without exposing runtime wait text", async () => {
    const prompt = message("msg_waiting", "user", "Wait for the agent");

    renderConversation(
      <ConversationViewWithDraft
        actions={createActions()}
        state={state({
          awaitingReply: true,
          awaitingSince: Date.now() - 3_000,
          messages: [prompt],
          participantStatus: {
            conversationId: "cnv_1",
            participantId: "ptp_1",
            state: "active",
            status: "is waiting for user approval",
            updatedAt: 1_780_000_000_100,
          },
        })}
      />
    );

    expect(await screen.findByText("Thinking")).toBeInTheDocument();
    expect(screen.queryByText("is waiting for user approval")).toBeNull();
    expect(screen.queryByRole("button", { name: "Stop waiting" })).toBeNull();
  });

  it("a model nothing can serve names the fix in the status card, without a toast", async () => {
    const previousHash = window.location.hash;
    try {
      renderConversation(
        <CommaI18nProvider locale="zh-CN">
          <ConversationViewWithDraft
            actions={createActions()}
            state={state({
              messages: [message("msg_model", "user", "继续")],
              participantStatus: {
                conversationId: "cnv_1",
                issue: "model_unavailable",
                participantId: "ptp_1",
                state: "error",
                status: "error: model unavailable",
                updatedAt: 1_780_000_000_200,
              },
            })}
          />
        </CommaI18nProvider>
      );

      const title = await screen.findByText("这个模型现在用不了");
      const card = screen.getByTestId("participant-status-slot");
      expect(title.closest('[data-slot="ai-activity"]')).toHaveAttribute(
        "data-status",
        "failed"
      );
      expect(card).toHaveTextContent(
        "换一个模型，或在模型与 API 里启用能用它的账户；只有 API Key 能用它时，还要打开“允许按量付费（API Key）”。"
      );
      expect(screen.queryByTestId("provider-quota")).toBeNull();
      fireEvent.click(within(card).getByRole("button", { name: "模型与 API" }));
      expect(window.location.hash).toBe("#/settings?category=models");
    } finally {
      window.location.hash = previousHash;
    }
  });

  it("deduplicates Switch model button precisely between TaskTurnFailedCard and ParticipantStatusSlot", async () => {
    const taskConv = {
      group_id: "grp_1",
      id: "cnv_task_dedup",
      kind: "agent_task" as const,
      status: "failed",
      title: "Task",
    };
    const taskRun = {
      place: { kind: "salix" as const },
      model: { kind: "catalog" as const, name: "gpt-5" },
    };
    const makeState = (
      turnFailed: { reason: "rate_limit" | "failed"; code: string; error: string },
      issue: "model_unavailable" | "rate_limited" | "insufficient_credits"
    ) =>
      state({
        conversation: taskConv,
        taskRun,
        taskTurnFailed: { messageId: "msg_fail", ...turnFailed },
        messages: [
          message("msg_brief", "user", "帮我查一下"),
          {
            ...message("msg_fail", "assistant", "raw english"),
            actorRole: "worker",
            messageType: "task_turn_failed",
            turnFailed,
          },
        ],
        participantStatus: {
          actorRole: "worker",
          conversationId: taskConv.id,
          issue,
          participantId: "ptp_w",
          state: "error",
          status: "",
          updatedAt: 1_780_000_000_200,
        },
      });

    const actions = { ...createActions(), setTaskRun: vi.fn() };
    const view1 = renderConversation(
      <CommaI18nProvider locale="zh-CN">
        <ConversationViewWithDraft
          actions={actions}
          state={makeState(
            { reason: "rate_limit", code: "worker_rate_limit", error: "HTTP 429" },
            "model_unavailable"
          )}
          workspaceId="wsp_1"
        />
      </CommaI18nProvider>
    );
    const card1 = await screen.findByTestId("task-turn-failed");
    expect(card1).toHaveAttribute("data-standing", "true");
    expect(await screen.findAllByRole("button", { name: "换模型" })).toHaveLength(1);
    view1.unmount();

    const view2 = renderConversation(
      <CommaI18nProvider locale="zh-CN">
        <ConversationViewWithDraft
          actions={actions}
          state={makeState(
            { reason: "rate_limit", code: "worker_rate_limit", error: "HTTP 429" },
            "rate_limited"
          )}
          workspaceId="wsp_1"
        />
      </CommaI18nProvider>
    );
    const card2 = await screen.findByTestId("task-turn-failed");
    expect(card2).toHaveAttribute("data-standing", "true");
    expect(card2.textContent).toContain("换模型");
    expect(await screen.findAllByRole("button", { name: "换模型" })).toHaveLength(1);
    view2.unmount();

    const view3 = renderConversation(
      <CommaI18nProvider locale="zh-CN">
        <ConversationViewWithDraft
          actions={actions}
          state={makeState(
            { reason: "failed", code: "worker_insufficient_credits", error: "" },
            "insufficient_credits"
          )}
          workspaceId="wsp_1"
        />
      </CommaI18nProvider>
    );
    expect(await screen.findByTestId("task-turn-failed")).toBeInTheDocument();
    expect(screen.queryAllByRole("button", { name: "换模型" })).toHaveLength(0);
    view3.unmount();

    // Two simultaneous error participants render a summary line without StopNotice,
    // so TaskTurnFailedCard keeps its Switch model button.
    const view4 = renderConversation(
      <CommaI18nProvider locale="zh-CN">
        <ConversationViewWithDraft
          actions={actions}
          state={state({
            conversation: taskConv,
            taskRun,
            taskTurnFailed: {
              messageId: "msg_fail",
              reason: "rate_limit",
              code: "worker_rate_limit",
              error: "HTTP 429",
            },
            messages: [
              message("msg_brief", "user", "帮我查一下"),
              {
                ...message("msg_fail", "assistant", "raw english"),
                actorRole: "worker",
                messageType: "task_turn_failed",
                turnFailed: {
                  reason: "rate_limit",
                  code: "worker_rate_limit",
                  error: "HTTP 429",
                },
              },
            ],
            participantStatuses: [
              {
                actorRole: "worker",
                conversationId: taskConv.id,
                issue: "model_unavailable",
                participantId: "ptp_w",
                state: "error",
                status: "",
                updatedAt: 1_780_000_000_200,
              },
              {
                actorRole: "router",
                conversationId: taskConv.id,
                issue: "runtime_failed",
                participantId: "ptp_r",
                state: "error",
                status: "",
                updatedAt: 1_780_000_000_201,
              },
            ],
          })}
          workspaceId="wsp_1"
        />
      </CommaI18nProvider>
    );
    const card4 = await screen.findByTestId("task-turn-failed");
    expect(card4.textContent).toContain("换模型");
    expect(await screen.findAllByRole("button", { name: "换模型" })).toHaveLength(1);
    view4.unmount();

    // Router-only model_unavailable does not offer Switch model on the status notice,
    // so TaskTurnFailedCard keeps its Switch model button.
    const view5 = renderConversation(
      <CommaI18nProvider locale="zh-CN">
        <ConversationViewWithDraft
          actions={actions}
          state={state({
            conversation: taskConv,
            taskRun,
            taskTurnFailed: {
              messageId: "msg_fail",
              reason: "rate_limit",
              code: "worker_rate_limit",
              error: "HTTP 429",
            },
            messages: [
              message("msg_brief", "user", "帮我查一下"),
              {
                ...message("msg_fail", "assistant", "raw english"),
                actorRole: "worker",
                messageType: "task_turn_failed",
                turnFailed: {
                  reason: "rate_limit",
                  code: "worker_rate_limit",
                  error: "HTTP 429",
                },
              },
            ],
            participantStatus: {
              actorRole: "router",
              conversationId: taskConv.id,
              issue: "model_unavailable",
              participantId: "ptp_r",
              state: "error",
              status: "",
              updatedAt: 1_780_000_000_200,
            },
          })}
          workspaceId="wsp_1"
        />
      </CommaI18nProvider>
    );
    const card5 = await screen.findByTestId("task-turn-failed");
    expect(card5.textContent).toContain("换模型");
    expect(await screen.findAllByRole("button", { name: "换模型" })).toHaveLength(1);
    view5.unmount();
  });

  it("words a participant error from its issue code, never the runtime's text", async () => {
    renderConversation(
      <CommaI18nProvider locale="zh-CN">
        <ConversationViewWithDraft
          actions={createActions()}
          state={state({
            messages: [message("msg_error", "user", "继续")],
            participantStatus: {
              conversationId: "cnv_1",
              issue: "rate_limited",
              participantId: "ptp_1",
              state: "error",
              status: "error: model request failed.",
              updatedAt: 1_780_000_000_200,
            },
          })}
        />
      </CommaI18nProvider>
    );

    const status = await screen.findByText("请求太频繁，稍后再试。");
    expect(screen.queryByText("error: model request failed.")).toBeNull();
    expect(status.closest('[data-slot="ai-activity"]')).toHaveAttribute(
      "data-status",
      "failed"
    );
  });
  it("keeps current-turn feedback after a pending user message", async () => {
    const actions = createActions();
    const prompt = message("msg_status_prompt", "user", "Run the work");
    const reply = message("msg_status_reply", "assistant", "Canonical reply");
    const failedPending = message("pending:req_status", "user", "Pending retry", {
      clientRequestId: "req_status",
      delivery: "failed",
      source: "pending",
    });
    const participantState: Partial<ConversationChannelState> = {
      awaitingReply: true,
      awaitingSince: Date.now() - 151_000,
      awaitingTimedOut: true,
      messages: [prompt, reply, failedPending],
      participantStatus: {
        conversationId: "cnv_1",
        participantId: "ptp_1",
        state: "active" as const,
        status: "is executing a tool...",
        updatedAt: 1_780_000_000_123,
      },
    };

    const rendered = renderConversation(
      <ConversationViewWithDraft actions={actions} state={state(participantState)} />
    );

    const status = await screen.findByText("Thinking");
    const lastMessage = containerArticle(rendered.container, failedPending.messageId);
    expect(
      lastMessage.compareDocumentPosition(status) & Node.DOCUMENT_POSITION_FOLLOWING
    ).toBe(Node.DOCUMENT_POSITION_FOLLOWING);
  });

  it("keeps Task participant feedback at the tail of an agent-only transcript", async () => {
    const rendered = renderStatefulConversation(
      state({
        conversation: {
          id: "cnv_task",
          kind: "agent_task",
          status: "in_progress",
          title: "Task",
          group_id: "grp_1",
        },
        messages: [
          message("msg_task_start", "assistant", "Task started"),
          message("msg_task_progress", "assistant", "Task progress"),
        ],
        participantStatuses: [
          {
            conversationId: "cnv_task",
            participantId: "ptp_worker",
            actorRole: "worker",
            name: "Worker",
            state: "active",
            status: "is thinking...",
            updatedAt: 1,
          },
        ],
      })
    );
    const slot = await screen.findByTestId("participant-status-slot");
    const lastMessage = containerArticle(rendered.container, "msg_task_progress");
    expect(
      lastMessage.compareDocumentPosition(slot) & Node.DOCUMENT_POSITION_FOLLOWING
    ).toBe(Node.DOCUMENT_POSITION_FOLLOWING);
    expect(slot).toHaveTextContent("Worker is thinking");
  });

  it("shows a coding Task's sandbox's screen under the Worker's activity while something is on the screen", async () => {
    const task = (run: Partial<ConversationChannelState>) =>
      state({
        conversation: {
          id: "cnv_task",
          kind: "agent_task",
          status: "in_progress",
          title: "Task",
          group_id: "grp_1",
        },
        messages: [message("msg_task_start", "assistant", "Task started")],
        ...run,
      });
    const working = [
      {
        conversationId: "cnv_task",
        participantId: "ptp_worker",
        actorRole: "worker" as const,
        name: "Worker",
        state: "active" as const,
        status: "is thinking...",
        updatedAt: 1,
      },
    ];
    const show = (run: Partial<ConversationChannelState>) =>
      renderConversation(
        <ConversationViewWithDraft
          actions={createActions()}
          state={task(run)}
          workspaceId="wsp_1"
        />
      );

    // Its browser is open and the Worker works: the floating screen docks inside the chat pane (not under the status slot).
    const rendered = show({
      participantStatuses: working,
      taskRun: sandboxPlace({ screenActive: true }),
    });
    const slot = await screen.findByTestId("participant-status-slot");
    expect(screenInline()).toHaveAttribute(
      "data-task",
      "cnv_task usr_ada dev-sbx-cnv_task"
    );
    expect(screenInline()).toHaveAttribute("data-containment", "comma-chat-drop-zone");
    expect(
      slot.compareDocumentPosition(screenInline()!) & Node.DOCUMENT_POSITION_PRECEDING
    ).toBe(Node.DOCUMENT_POSITION_PRECEDING);
    rendered.unmount();

    // Retained background surface: does not float a screen over another active route.
    const hiddenSurface = renderConversation(
      <ConversationViewWithDraft
        actions={createActions()}
        state={task({
          participantStatuses: working,
          taskRun: sandboxPlace({ screenActive: true }),
        })}
        surfaceActive={false}
        workspaceId="wsp_1"
      />
    );
    await screen.findByText("Task started");
    expect(screenInline()).toBeNull();
    hiddenSurface.unmount();

    // A sandbox Worker that reports no activity while its browser is open: the screen still shows.
    const quiet = show({
      participantStatuses: [],
      taskRun: sandboxPlace({ screenActive: true }),
    });
    await screen.findByText("Task started");
    expect(screenInline()).toHaveAttribute(
      "data-task",
      "cnv_task usr_ada dev-sbx-cnv_task"
    );
    quiet.unmount();

    // The Worker's message that ends its turn takes the screen away as it appears, though the station still says
    // something is on the screen (it says the screen ended when the turn does). It stays away while the Router
    // speaks. A person's new message, the Worker's next input, lets it show again: a client that missed the
    // station's "ended" would otherwise hide the whole next turn.
    const result = message("msg_task_result", "assistant", "All three pages pass.", {
      endsTurn: true,
    });
    const started = task({}).messages;
    const actions = createActions();
    const turnState: { set?: (run: Partial<ConversationChannelState>) => void } = {};
    const now = (run: Partial<ConversationChannelState>) =>
      act(() => turnState.set!(run));
    function Turn() {
      const [run, setRun] = useState<Partial<ConversationChannelState>>({
        taskRun: sandboxPlace({ screenActive: true }),
      });
      turnState.set = setRun;
      return (
        <ConversationViewWithDraft
          actions={actions}
          state={task(run)}
          workspaceId="wsp_1"
        />
      );
    }
    const turn = renderConversation(<Turn />);
    await screen.findByText("Task started");
    expect(screenInline()).not.toBeNull();
    now({
      messages: [...started, result],
      taskRun: sandboxPlace({ screenActive: true }),
    });
    await screen.findByText("All three pages pass.");
    expect(screenInline()).toBeNull();
    const delivered = message(
      "msg_task_delivered",
      "assistant",
      "The Worker checked all three pages.",
      { actorRole: "router" }
    );
    now({
      messages: [...started, result, delivered],
      taskRun: sandboxPlace({ screenActive: true }),
    });
    await screen.findByText("The Worker checked all three pages.");
    expect(screenInline()).toBeNull();
    const follow = message("msg_task_next", "user", "Now check the fourth page.");
    now({
      messages: [...started, result, delivered, follow],
      taskRun: sandboxPlace({ screenActive: true }),
    });
    await screen.findByText("Now check the fourth page.");
    expect(screenInline()).not.toBeNull();
    const shown = [...started, result, delivered, follow];
    now({ messages: shown, taskRun: sandboxPlace({}) });
    expect(screenInline()).toBeNull();
    now({ messages: shown, taskRun: sandboxPlace({ screenActive: true }) });
    expect(screenInline()).not.toBeNull();
    turn.unmount();

    // Nothing on the screen, or the sandbox stopped: no screen.
    for (const run of [
      { participantStatuses: working, taskRun: sandboxPlace({}) },
      {
        participantStatuses: working,
        taskRun: sandboxPlace({ screenActive: true, state: "stopped" }),
      },
    ]) {
      const next = show(run);
      await screen.findByText("Task started");
      expect(screenInline()).toBeNull();
      next.unmount();
    }
  });

  it("keeps a timed-out accepted send visible without a running participant", async () => {
    const participantState: Partial<ConversationChannelState> = {
      awaitingReply: true,
      awaitingSince: Date.now() - 151_000,
      awaitingTimedOut: true,
      messages: [message("msg_stopped", "user", "Wait for completion")],
      participantStatus: {
        conversationId: "cnv_1",
        participantId: "ptp_1",
        state: "stopped" as const,
        status: "",
        updatedAt: 1_780_000_000_456,
      },
    };

    renderConversation(
      <ConversationViewWithDraft
        actions={createActions()}
        state={state(participantState)}
      />
    );

    expect(await screen.findByTestId("participant-status-slot")).toHaveAttribute(
      "data-active",
      "true"
    );
    expect(screen.getByTestId("participant-status-slot")).toHaveAttribute(
      "data-state",
      "waiting"
    );
  });

  // Regression: a turn can fail before committing an assistant message while
  // the canonical Participant status still reads "stopped". Its source-bound
  // Activity terminal remains visible in the reply status row, without
  // inventing a model-specific cause.
  it("surfaces a failed turn in the reply status row while the participant is stopped", async () => {
    const failedTurnState: Partial<ConversationChannelState> = {
      activity: {
        phase: "thinking",
        responseKey: "rsp_1",
        sequence: 3,
        status: "failed",
        summaryClass: "generic",
      },
      awaitingReply: false,
      messages: [message("msg_failed_turn", "user", "刚才那个会议的记录发一下")],
      participantStatus: {
        conversationId: "cnv_1",
        participantId: "ptp_1",
        state: "stopped" as const,
        status: "",
        updatedAt: 1_780_000_000_789,
      },
    };

    renderConversation(
      <ConversationViewWithDraft
        actions={createActions()}
        state={state(failedTurnState)}
      />
    );

    expect(await screen.findByText("Generation failed")).toBeInTheDocument();
    const slot = screen.getByTestId("participant-status-slot");
    expect(slot).toHaveAttribute("data-active", "true");
    expect(slot).toHaveAttribute("data-state", "error");
  });

  it("updates the live region node for consecutive assistant replies", async () => {
    const conversation = renderStatefulConversation(
      state({ messages: [message("msg_1", "user", "先查一下。")] })
    );
    await screen.findByText("先查一下。");

    const liveRegion = conversation.container.querySelector(
      '.app-sr-only[aria-live="polite"]'
    );
    expect(liveRegion).not.toBeNull();
    expect(liveRegion!.textContent).toBe("");

    act(() => {
      conversation.setState(
        state({
          messages: [
            message("msg_1", "user", "先查一下。"),
            message("msg_2", "assistant", "第一条回复。"),
          ],
        })
      );
    });
    await waitFor(() =>
      expect(liveRegion).toHaveTextContent("A new reply has arrived")
    );
    await screen.findByText("第一条回复。");
    const firstAnnouncementNode = liveRegion!.firstElementChild;

    act(() => {
      conversation.setState(
        state({
          messages: [
            message("msg_1", "user", "先查一下。"),
            message("msg_2", "assistant", "第一条回复。"),
            message("msg_3", "assistant", "第二条回复。"),
          ],
        })
      );
    });

    await waitFor(() =>
      expect(liveRegion!.firstElementChild).not.toBe(firstAnnouncementNode)
    );
    expect(liveRegion).toHaveTextContent("A new reply has arrived");
  });

  it("renders conversation ref cards and generated file cards from content blocks", async () => {
    const actions = createActions();
    renderConversation(
      <ConversationViewWithDraft
        actions={actions}
        state={state({
          messages: [
            message("msg_1", "assistant", "已创建任务。", {
              attachments: [
                {
                  blockType: "file",
                  fileName: "report.pdf",
                  mimeType: "application/pdf",
                  size: 2048,
                  title: "report.pdf",
                },
              ],
              refs: [
                {
                  conversationId: "cnv_task",
                  kind: "agent_task",
                  title: "部署报告",
                },
              ],
            }),
          ],
        })}
        groupId="grp_1"
        workspaceId="wsp_1"
      />
    );

    const card = await screen.findByTestId("chat-task-card-cnv_task");
    expect(card).toHaveTextContent("部署报告");
    const fileCard = screen
      .getByText("report.pdf")
      .closest<HTMLElement>(".chat-panel-file");
    expect(fileCard).not.toBeNull();
    expect(fileCard).toHaveTextContent("report.pdf");
    expect(fileCard).toHaveTextContent("PDF · 2KB");
    expect(within(fileCard!).queryByRole("button")).not.toBeInTheDocument();

    fireEvent.click(card);
    expect(await screen.findByTestId("routed-conversation")).toHaveTextContent(
      "cnv_task"
    );
  });

  it("folds a Router thread behind its root's bar and opens it beside the chat, where Reply writes into it", async () => {
    const threadSummary = {
      hasPendingCard: false,
      lastReplyAt: 2,
      lastReplyMessageId: "msg_reply",
      lastReplySeq: 9,
      muted: false,
      participants: [{ actorType: "agent", authorName: "Comma" }],
      readSeq: 9,
      replyCount: 3,
      rootMessageId: "msg_root",
      rootSeq: 1,
      unread: false,
    };
    const root = message("msg_root", "user", "Can these share one identity?", {
      threadRootMessageId: "msg_root",
      threadSummary,
    });
    const core = createScriptedCore({
      values: (topic) =>
        topic.topic === "routerThreadMessages"
          ? {
              draft: "",
              hasOlder: false,
              loadingOlder: false,
              messages: [
                message("msg_reply", "assistant", "Yes, all three can.", {
                  threadRootMessageId: "msg_root",
                }),
              ],
              pending: [],
              root,
              status: "ready",
              summary: threadSummary,
            }
          : topic.topic === "routerThreads"
            ? {
                hasMore: false,
                items: [threadSummary],
                loadingMore: false,
                nextCursor: null,
                status: "ready",
                threadsIndexed: true,
                threadsReadAllSeq: 0,
                unreadThreadCount: 0,
              }
            : undefined,
    });
    renderConversation(
      <RouterThreadsOn>
        <HomeRouterThreadProvider
          target={{ conversationId: "cnv_1", groupId: "grp_1", workspaceId: "wsp_1" }}
        >
          <ConversationViewWithDraft
            actions={createActions()}
            groupId="grp_1"
            live
            state={state({ messages: [root] })}
            variant="home"
            workspaceId="wsp_1"
          />
          <ThreadSlot />
        </HomeRouterThreadProvider>
      </RouterThreadsOn>,
      core.wrap
    );

    await userEvent.click(await screen.findByTestId("thread-reply-bar"));
    const slot = screen.getByTestId("thread-slot");
    expect(await within(slot).findByText("Yes, all three can.")).toBeInTheDocument();
    // Opened to read: the pane holds the keyboard, not its composer.
    await waitFor(() =>
      expect(document.activeElement).toBe(
        within(slot).getByTestId("router-thread-pane")
      )
    );
    // The old reply overlay stays shut on the Router chat.
    expect(screen.queryByTestId("chat-reply-thread")).toBeNull();
  });

  it("keeps the Router chat flat while Router threads are off: every reply in it, no thread bar, nothing asked of the threads", async () => {
    const threadSummary = {
      hasPendingCard: false,
      lastReplyAt: 2,
      lastReplyMessageId: "msg_reply",
      lastReplySeq: 9,
      muted: false,
      participants: [{ actorType: "agent", authorName: "Comma" }],
      readSeq: 9,
      replyCount: 1,
      rootMessageId: "msg_root",
      rootSeq: 1,
      unread: true,
    };
    const root = message("msg_root", "user", "Can these share one identity?", {
      threadRootMessageId: "msg_root",
      threadSummary,
    });
    const reply = message("msg_reply", "assistant", "Yes, all three can.", {
      replyToMessageId: "msg_root",
      threadRootMessageId: "msg_root",
    });
    const asked: string[] = [];
    const core = createScriptedCore({
      onSubscribe: (topic) => asked.push(String(topic.topic)),
    });
    let host: ReturnType<typeof useRouterThreadHost> | "unset" = "unset";
    function HostProbe() {
      host = useRouterThreadHost();
      return null;
    }
    renderConversation(
      <HomeRouterThreadProvider
        target={{ conversationId: "cnv_1", groupId: "grp_1", workspaceId: "wsp_1" }}
      >
        <HostProbe />
        <ConversationViewWithDraft
          actions={createActions()}
          groupId="grp_1"
          live
          state={state({ messages: [root, reply] })}
          variant="home"
          workspaceId="wsp_1"
        />
      </HomeRouterThreadProvider>,
      core.wrap
    );

    expect(await screen.findByText("Yes, all three can.")).toBeInTheDocument();
    expect(screen.getByText("Can these share one identity?")).toBeInTheDocument();
    expect(host).toBeUndefined();
    expect(screen.queryByTestId("thread-reply-bar")).toBeNull();
    expect(asked.filter((topic) => topic.startsWith("routerThread"))).toEqual([]);
  });

  it("hides a folded thread's streaming draft from the main chat and shows a streaming thread bar on the root", async () => {
    const root = message("msg_root", "user", "Can these share one identity?");
    const core = createScriptedCore({
      values: (topic) =>
        topic.topic === "routerThreadMessages"
          ? {
              draft: "",
              hasOlder: false,
              loadingOlder: false,
              messages: [],
              pending: [],
              root,
              status: "ready",
              summary: null,
            }
          : topic.topic === "routerThreads"
            ? {
                hasMore: false,
                items: [],
                loadingMore: false,
                nextCursor: null,
                status: "ready",
                threadsIndexed: true,
                threadsReadAllSeq: 0,
                unreadThreadCount: 0,
              }
            : undefined,
    });
    renderConversation(
      <RouterThreadsOn>
        <HomeRouterThreadProvider
          target={{ conversationId: "cnv_1", groupId: "grp_1", workspaceId: "wsp_1" }}
        >
          <ConversationViewWithDraft
            actions={createActions()}
            groupId="grp_1"
            live
            state={state({
              assistantDraft: {
                conversationId: "cnv_1",
                draftId: "draft_thread_1",
                responseKey: "rsp_thread_1",
                sourceMessageIds: ["msg_root"],
                status: "streaming",
                text: "Streaming inside folded thread",
                threadRootMessageId: "msg_root",
              },
              messages: [root],
            })}
            variant="home"
            workspaceId="wsp_1"
          />
          <ThreadSlot />
        </HomeRouterThreadProvider>
      </RouterThreadsOn>,
      core.wrap
    );

    expect(document.querySelector('[data-message-id="draft_thread_1"]')).toBeNull();
    expect(screen.queryByText("Streaming inside folded thread")).toBeNull();
    const bar = await screen.findByTestId("thread-reply-bar");
    expect(bar.textContent?.trim()).toBe("Replying…");
    expect(bar.querySelector("svg")).toBeNull();

    await userEvent.click(bar);
    const slot = screen.getByTestId("thread-slot");
    expect(await within(slot).findByTestId("router-thread-pane")).toBeInTheDocument();
  });

  it("keeps a folded thread's pending approval card in ChatTaskDock and opens its thread sidebar on click", async () => {
    const threadSummary = {
      hasPendingCard: true,
      lastReplyAt: testEpoch,
      lastReplyMessageId: "msg_reply",
      lastReplyPreview: "Please connect GitHub.",
      lastReplySeq: 2,
      muted: false,
      participants: [{ actorType: "agent" as const, authorName: "Comma" }],
      readSeq: 1,
      replyCount: 1,
      rootMessageId: "msg_root",
      rootSeq: 1,
      unread: true,
    };
    const root = message("msg_root", "user", "Check this repo", {
      threadRootMessageId: "msg_root",
      threadSummary,
    });
    const laterAsk = message("msg_ask", "user", "Another question");
    const laterAnswer = message("msg_answer", "assistant", "Main chat answer");
    const pendingReq = {
      createdAt: 1,
      expiresAt: testEpoch + 60_000,
      id: "cap_thread_pending",
      oauth: {
        alias: "github",
        authorizationUrl: "https://github.com/login/oauth/authorize?state=s",
        provider: "github",
        reason: "Reads the repository.",
        scopes: ["repo"],
      },
      outcome: null,
      sourceMessageId: "msg_root",
      status: "pending" as const,
      type: "oauth_authorization" as const,
    };
    const core = createScriptedCore({
      values: (topic) => {
        if (topic.topic === "agentRequests") return { requests: [pendingReq] };
        if (topic.topic === "routerThreadMessages") {
          return {
            draft: "",
            hasOlder: false,
            loadingOlder: false,
            messages: [
              message("msg_reply", "assistant", "Please connect GitHub.", {
                threadRootMessageId: "msg_root",
              }),
            ],
            pending: [],
            root,
            status: "ready",
            summary: threadSummary,
          };
        }
        if (topic.topic === "routerThreads") {
          return {
            hasMore: false,
            items: [threadSummary],
            loadingMore: false,
            nextCursor: null,
            status: "ready",
            threadsIndexed: true,
            threadsReadAllSeq: 0,
            unreadThreadCount: 1,
          };
        }
        return undefined;
      },
    });
    renderConversation(
      <RouterThreadsOn>
        <HomeRouterThreadProvider
          target={{ conversationId: "cnv_1", groupId: "grp_1", workspaceId: "wsp_1" }}
        >
          <ConversationViewWithDraft
            actions={createActions()}
            groupId="grp_1"
            live
            state={state({ messages: [root, laterAsk, laterAnswer] })}
            variant="home"
            workspaceId="wsp_1"
          />
          <ThreadSlot />
        </HomeRouterThreadProvider>
      </RouterThreadsOn>,
      core.wrap
    );

    // The folded thread's card is not duplicated inline or at the tail of the main chat.
    expect(screen.queryByTestId("agent-request-card")).toBeNull();
    // It still surfaces in the bottom ChatTaskDock and clicking it opens the thread sidebar.
    const dockAction = await screen.findByRole("button", { name: /Connect/i });
    await userEvent.click(dockAction);
    const slot = screen.getByTestId("thread-slot");
    expect(await within(slot).findByText("Please connect GitHub.")).toBeInTheDocument();
  });

  it("keeps a main-chat question's dock card in the Router chat instead of opening a thread", async () => {
    const ask = message("msg_ask", "user", "Plan the offsite");
    const asked = message("msg_question", "assistant", "Before I book:", {
      parts: [
        {
          allowOther: true,
          choices: [{ id: "a", label: "Book it" }],
          kind: "question",
          messageId: "msg_question",
          multiSelect: false,
          prompt: "How would you like to proceed?",
          state: { status: "open" },
        },
      ],
    });
    const core = createScriptedCore({
      values: (topic) =>
        topic.topic === "routerThreads"
          ? {
              hasMore: false,
              items: [],
              loadingMore: false,
              nextCursor: null,
              status: "ready",
              threadsIndexed: true,
              threadsReadAllSeq: 0,
              unreadThreadCount: 0,
            }
          : undefined,
    });
    renderConversation(
      <RouterThreadsOn>
        <HomeRouterThreadProvider
          target={{ conversationId: "cnv_1", groupId: "grp_1", workspaceId: "wsp_1" }}
        >
          <ConversationViewWithDraft
            actions={createActions()}
            groupId="grp_1"
            live
            state={state({ messages: [ask, asked] })}
            variant="home"
            workspaceId="wsp_1"
          />
          <ThreadSlot />
        </HomeRouterThreadProvider>
      </RouterThreadsOn>,
      core.wrap
    );

    await userEvent.click(
      await screen.findByTestId("chat-dock-card-question:msg_question")
    );

    // The question is shown where it is in the chat, and no thread opens beside it.
    const article = document.querySelector('article[data-message-id="msg_question"]')!;
    await waitFor(() =>
      expect(article.querySelector('[data-reveal-highlight="true"]')).not.toBeNull()
    );
    expect(
      within(screen.getByTestId("thread-slot")).queryByTestId("router-thread-pane")
    ).toBeNull();
  });

  it("opens the exact thread for lastReplyMessageId but never guesses an unrelated thread with hasPendingCard", async () => {
    const threadASummary = {
      hasPendingCard: true,
      lastReplyAt: testEpoch,
      lastReplyMessageId: "msg_a_last",
      lastReplyPreview: "Question in thread A",
      lastReplySeq: 2,
      muted: false,
      participants: [{ actorType: "agent" as const, authorName: "Comma" }],
      readSeq: 1,
      replyCount: 1,
      rootMessageId: "msg_root_a",
      rootSeq: 1,
      unread: true,
    };
    const rootA = message("msg_root_a", "user", "Thread A root", {
      threadRootMessageId: "msg_root_a",
      threadSummary: threadASummary,
    });
    const makeCore = (sourceMessageId: string) =>
      createScriptedCore({
        values: (topic) => {
          if (topic.topic === "agentRequests") {
            return {
              requests: [
                {
                  createdAt: 1,
                  expiresAt: testEpoch + 60_000,
                  id: `cap_${sourceMessageId}`,
                  oauth: {
                    alias: "github",
                    authorizationUrl:
                      "https://github.com/login/oauth/authorize?state=s",
                    provider: "github",
                    reason: "Reads the repository.",
                    scopes: ["repo"],
                  },
                  outcome: null,
                  sourceMessageId,
                  status: "pending" as const,
                  type: "oauth_authorization" as const,
                },
              ],
            };
          }
          if (topic.topic === "routerThreadMessages") {
            return {
              draft: "",
              hasOlder: false,
              loadingOlder: false,
              messages: [
                message("msg_a_last", "assistant", "Question in thread A", {
                  threadRootMessageId: "msg_root_a",
                }),
              ],
              pending: [],
              root: rootA,
              status: "ready",
              summary: threadASummary,
            };
          }
          if (topic.topic === "routerThreads") {
            return {
              hasMore: false,
              items: [threadASummary],
              loadingMore: false,
              nextCursor: null,
              status: "ready",
              threadsIndexed: true,
              threadsReadAllSeq: 0,
              unreadThreadCount: 1,
            };
          }
          return undefined;
        },
      });

    // 1. Unknown folded sub-reply must NOT guess and open Thread A just because hasPendingCard is true.
    const unknownCore = makeCore("m_reply_other");
    const first = renderConversation(
      <RouterThreadsOn>
        <HomeRouterThreadProvider
          target={{ conversationId: "cnv_1", groupId: "grp_1", workspaceId: "wsp_1" }}
        >
          <ConversationViewWithDraft
            actions={createActions()}
            groupId="grp_1"
            live
            state={state({ messages: [rootA] })}
            variant="home"
            workspaceId="wsp_1"
          />
          <ThreadSlot />
        </HomeRouterThreadProvider>
      </RouterThreadsOn>,
      unknownCore.wrap
    );
    await userEvent.click(await screen.findByRole("button", { name: /Connect/i }));
    expect(
      within(screen.getByTestId("thread-slot")).queryByTestId("router-thread-pane")
    ).toBeNull();
    first.unmount();

    // 2. Exact lastReplyMessageId match still opens Thread A directly.
    const exactCore = makeCore("msg_a_last");
    renderConversation(
      <RouterThreadsOn>
        <HomeRouterThreadProvider
          target={{ conversationId: "cnv_1", groupId: "grp_1", workspaceId: "wsp_1" }}
        >
          <ConversationViewWithDraft
            actions={createActions()}
            groupId="grp_1"
            live
            state={state({ messages: [rootA] })}
            variant="home"
            workspaceId="wsp_1"
          />
          <ThreadSlot />
        </HomeRouterThreadProvider>
      </RouterThreadsOn>,
      exactCore.wrap
    );
    await userEvent.click(await screen.findByRole("button", { name: /Connect/i }));
    expect(
      await within(screen.getByTestId("thread-slot")).findByText("Question in thread A")
    ).toBeInTheDocument();
  });

  it("keeps the generated file card without an inline download button", async () => {
    const actions = createActions();
    const core = createScriptedCore({
      calls: (name) =>
        name === "files.read"
          ? { bytes: new TextEncoder().encode("report bytes"), type: "application/pdf" }
          : null,
    });

    renderConversation(
      <ConversationViewWithDraft
        actions={actions}
        live
        groupId="grp_1"
        state={state({
          messages: [
            message("msg_1", "assistant", "报告好了。", {
              attachments: [
                {
                  attachmentIndex: 2,
                  blockType: "file",
                  fileName: "report.pdf",
                  mimeType: "application/pdf",
                  size: 2048,
                  title: "report.pdf",
                },
              ],
            }),
          ],
        })}
        workspaceId="wsp_1"
      />,
      core.wrap
    );

    const fileCard = await screen.findByTestId("chat-attachment-file-msg_1-0");
    expect(fileCard).toHaveTextContent("report.pdf");
    expect(
      within(fileCard).queryByRole("button", { name: "Download" })
    ).not.toBeInTheDocument();
    expect(core.sentTo("files.read")).toEqual([]);
  });

  it("shows an image recorded without a byte source as a file card, not a placeholder", async () => {
    // A platform send (e.g. telegram.send_photo) is recorded in Home by name
    // only; nothing can load its bytes, so waiting for a preview never ends.
    const core = createScriptedCore();
    const rendered = renderConversation(
      <ConversationViewWithDraft
        actions={createActions()}
        live
        groupId="grp_1"
        state={state({
          messages: [
            message("msg_photo", "assistant", "现在看到的是客厅和餐厅。", {
              attachments: [
                {
                  blockType: "image",
                  fileName: "tilt-y-10.jpg",
                  mimeType: "image/jpeg",
                  title: undefined,
                },
              ],
            }),
          ],
        })}
        workspaceId="wsp_1"
      />,
      core.wrap
    );

    const fileCard = await screen.findByTestId("chat-attachment-file-msg_photo-0");
    expect(fileCard).toHaveTextContent("tilt-y-10.jpg");
    expect(
      rendered.container.querySelector("[data-comma-image-group-placeholder]")
    ).toBeNull();
  });

  it("hands task ref cards to the sidebar opener without navigating the main view", async () => {
    const actions = createActions();
    const onOpenConversationRef = vi.fn();
    renderConversation(
      <ConversationViewWithDraft
        actions={actions}
        onOpenConversationRef={onOpenConversationRef}
        state={state({
          messages: [
            message("msg_1", "assistant", "已创建子任务。", {
              refs: [
                {
                  conversationId: "cnv_child_task",
                  kind: "agent_task",
                  title: "核对上线清单",
                },
              ],
            }),
          ],
        })}
        groupId="grp_1"
        workspaceId="wsp_1"
      />
    );

    const card = await screen.findByTestId("chat-task-card-cnv_child_task");
    fireEvent.click(card);

    expect(onOpenConversationRef).toHaveBeenCalledOnce();
    expect(onOpenConversationRef).toHaveBeenCalledWith({
      conversationId: "cnv_child_task",
      groupId: "grp_1",
      kind: "agent_task",
      title: "核对上线清单",
    });
    expect(screen.queryByTestId("routed-conversation")).toBeNull();
  });

  it("opens a document an Agent sends while the reader is in the chat, and none the chat already held", async () => {
    installNativeBridgeMock({ platform: "web" });
    const document = (messageId: string, seq: number) =>
      message(messageId, "assistant", "The plan is attached.", {
        seq,
        attachments: [
          {
            attachmentIndex: 0,
            blockType: "file",
            fileName: "plan.md",
            mimeType: "text/markdown",
          },
        ],
      });
    const held = [document("msg_old", 1)];
    let deliver: ((messages: ChatMessage[]) => void) | undefined;
    function Chat() {
      const [messages, setMessages] = useState(held);
      deliver = setMessages;
      return (
        <ConversationViewWithDraft
          actions={createActions()}
          groupId="grp_1"
          state={state({ messages, serverMessages: messages })}
          workspaceId="wsp_1"
        />
      );
    }
    renderConversation(<Chat />, (ui) => (
      <ChatSidebarProvider>
        <DocumentTabsProbe />
        {ui}
      </ChatSidebarProvider>
    ));
    await screen.findAllByText("The plan is attached.");
    expect(screen.getByTestId("document-tabs").textContent).toBe("[]");

    // The next version arrives: one tab, on that version, written by Comma.
    act(() => deliver?.([...held, document("msg_new", 2)]));
    expect(screen.getByTestId("document-tabs").textContent).toBe(
      JSON.stringify([["msg_new", "Comma", true]])
    );
    act(() => deliver?.([...held, document("msg_new", 2), document("msg_newer", 3)]));
    expect(screen.getByTestId("document-tabs").textContent).toBe(
      JSON.stringify([["msg_newer", "Comma", true]])
    );
  });

  it("shows a document an Agent sent as a card with its first lines, and opens it beside the chat", async () => {
    installNativeBridgeMock({ platform: "web" });
    const core = createScriptedCore({
      calls: (name) =>
        name === "files.readRange"
          ? {
              bytes: new TextEncoder().encode("# 接入方案\n\n插件只和桌面端通信。\n"),
              size: 48,
              type: "text/markdown",
            }
          : null,
    });
    renderConversation(
      <ConversationViewWithDraft
        actions={createActions()}
        live
        groupId="grp_1"
        state={state({
          messages: [
            message("msg_plan", "assistant", "方案写好了。", {
              attachments: [
                {
                  attachmentIndex: 0,
                  blockType: "file",
                  fileName: "plan.md",
                  mimeType: "text/markdown",
                  size: 48,
                },
                {
                  attachmentIndex: 1,
                  blockType: "file",
                  fileName: "data.csv",
                  size: 9,
                },
              ],
            }),
          ],
        })}
        workspaceId="wsp_1"
      />,
      (ui) =>
        core.wrap(
          <ChatSidebarProvider>
            <DocumentTabsProbe />
            {ui}
          </ChatSidebarProvider>
        )
    );
    // The card has Open once the chat's sidebar is there to open it in.
    const card = await waitFor(() => {
      const shown = screen.getByTestId("chat-attachment-file-msg_plan-0");
      expect(within(shown).getByRole("button")).toBeInTheDocument();
      return shown;
    });
    expect(card).toHaveTextContent("plan.md");
    expect(card).toHaveTextContent(/MD · 48\s?B/u);
    // The picture is the document's own text, read as its first bytes only.
    await waitFor(() => expect(card).toHaveTextContent("插件只和桌面端通信。"));
    expect(core.sentTo("files.readRange")).toEqual([
      expect.objectContaining({ offset: 0, length: 1536 }),
    ]);
    // A file the sidebar does not read as a page stays a non-preview row without an Open preview button.
    const binaryRow = screen.getByTestId("chat-attachment-file-msg_plan-1");
    expect(binaryRow).toBeInTheDocument();
    expect(binaryRow).not.toHaveTextContent("插件只和桌面端通信。");

    // Open is the card's one control here.
    fireEvent.click(within(card).getByRole("button"));
    expect(screen.getByTestId("document-tabs").textContent).toBe(
      JSON.stringify([["msg_plan", null, true]])
    );
  });

  it("opens an external markdown link in Comma's browser sidebar", async () => {
    const actions = createActions();
    const onOpenInCommaBrowser = vi.fn();
    renderConversation(
      <ConversationViewWithDraft
        actions={actions}
        onOpenInCommaBrowser={onOpenInCommaBrowser}
        state={state({
          messages: [
            message(
              "msg_external_link",
              "assistant",
              "[Open docs](https://example.com/docs)"
            ),
          ],
        })}
      />
    );

    const link = await screen.findByRole("link", { name: "Open docs" });
    expect(fireEvent.click(link)).toBe(false);
    expect(onOpenInCommaBrowser).toHaveBeenCalledOnce();
    expect(onOpenInCommaBrowser).toHaveBeenCalledWith("https://example.com/docs");
    expect(screen.queryByTestId("routed-conversation")).toBeNull();
  });

  it("upgrades a rich external link to a hover preview through the core", async () => {
    const actions = createActions();
    const preview = {
      additions: 12,
      author: { avatarUrl: null, login: "CatsJuice" },
      changedFiles: 3,
      deletions: 4,
      href: "https://github.com/AFK-surf/Comma/pull/845",
      kind: "github_pull_request",
      number: 845,
      repository: "AFK-surf/Comma",
      state: "merged",
      title: "feat(chat): add inline task elements",
      updatedAt: null,
    };
    const asked: Record<string, unknown>[] = [];
    const core = createScriptedCore({
      owns: (name) => name === "linkPreview",
      values: (topic) =>
        topic.topic === "linkPreview" ? { status: "ready", preview } : undefined,
      onSubscribe: (topic) => {
        if (topic.topic === "linkPreview") asked.push(topic);
      },
    });
    renderConversation(
      <ConversationViewWithDraft
        actions={actions}
        live
        groupId="grp_1"
        state={state({
          messages: [
            message(
              "msg_rich_link",
              "assistant",
              "[PR #845](https://github.com/AFK-surf/Comma/pull/845)"
            ),
          ],
        })}
        workspaceId="wsp_1"
      />,
      (ui) => core.wrap(ui)
    );

    // The hover wrapper decorates the same single anchor — link semantics and
    // counts stay exactly as without it.
    const link = await screen.findByRole("link", { name: "PR #845" });
    expect(link).toHaveAttribute("href", "https://github.com/AFK-surf/Comma/pull/845");
    expect(screen.getAllByRole("link")).toHaveLength(1);
    expect(asked).toEqual([]);

    const user = userEvent.setup();
    setInteractionModality("pointer");
    await user.hover(link);

    const card = await screen.findByRole("tooltip", {}, { timeout: 3_000 });
    expect(asked).toEqual([
      {
        topic: "linkPreview",
        workspace: "wsp_1",
        href: "https://github.com/AFK-surf/Comma/pull/845",
        source: "",
      },
    ]);
    await waitFor(() =>
      expect(card).toHaveTextContent("feat(chat): add inline task elements")
    );
    expect(screen.getAllByRole("link")).toHaveLength(1);
  });

  it("leaves same-origin links to the app router", async () => {
    const actions = createActions();
    const onOpenInCommaBrowser = vi.fn();
    renderConversation(
      <ConversationViewWithDraft
        actions={actions}
        onOpenInCommaBrowser={onOpenInCommaBrowser}
        state={state({
          messages: [
            message(
              "msg_internal_link",
              "assistant",
              `[Open Inbox](${window.location.origin}/#/inbox)`
            ),
          ],
        })}
      />
    );

    const link = await screen.findByRole("link", { name: "Open Inbox" });
    expect(fireEvent.click(link)).toBe(true);
    expect(onOpenInCommaBrowser).not.toHaveBeenCalled();
  });

  it("updates an open link menu when the locale changes", async () => {
    const { switchLocale } = renderWithLocale(
      conversationTree(
        <ConversationViewWithDraft
          actions={createActions()}
          state={state({
            messages: [
              message("msg_link", "assistant", "[Open docs](https://example.com/docs)"),
            ],
          })}
        />
      )
    );
    const link = await screen.findByRole("link", { name: "Open docs" });
    fireEvent.contextMenu(link, { clientX: 120, clientY: 80 });
    expect(await screen.findByRole("menuitem", { name: "Copy Link" })).toBeVisible();
    switchLocale("zh-CN");
    expect(screen.getByRole("menuitem", { name: "复制链接" })).toBeVisible();
    expect(screen.getByRole("link", { name: "Open docs" })).toBe(link);
  });

  it("opens a link context menu with external, Comma, and copy actions", async () => {
    const user = userEvent.setup();
    const actions = createActions();
    const onOpenInCommaBrowser = vi.fn();
    const writeText = vi.fn().mockResolvedValue(undefined);
    stubProperty(navigator, "clipboard", {
      configurable: true,
      value: { writeText },
    });
    const openSpy = vi.spyOn(window, "open").mockImplementation(() => null);
    const success = vi.spyOn(toast, "success");

    renderConversation(
      <ConversationViewWithDraft
        actions={actions}
        onOpenInCommaBrowser={onOpenInCommaBrowser}
        state={state({
          messages: [
            message(
              "msg_link_menu",
              "assistant",
              "[Open docs](https://example.com/docs)"
            ),
          ],
        })}
      />
    );

    const link = await screen.findByRole("link", { name: "Open docs" });
    const expectedUrl = (link as HTMLAnchorElement).href;
    const contextMenuEvent = new MouseEvent("contextmenu", {
      bubbles: true,
      cancelable: true,
      clientX: 120,
      clientY: 80,
    });
    expect(fireEvent(link, contextMenuEvent)).toBe(false);
    expect(contextMenuEvent.defaultPrevented).toBe(true);

    expect(
      await screen.findByRole("menuitem", { name: "Open in External Browser" })
    ).toBeInTheDocument();
    expect(screen.getByRole("menuitem", { name: "Open in Comma" })).toBeInTheDocument();
    expect(screen.getByRole("menuitem", { name: "Copy Link" })).toBeInTheDocument();
    expect(screen.getByRole("menuitem", { name: "Copy message" })).toBeInTheDocument();

    await user.click(screen.getByRole("menuitem", { name: "Open in Comma" }));
    expect(onOpenInCommaBrowser).toHaveBeenCalledWith(expectedUrl);

    fireEvent(
      link,
      new MouseEvent("contextmenu", {
        bubbles: true,
        cancelable: true,
        clientX: 120,
        clientY: 80,
      })
    );
    await user.click(screen.getByRole("menuitem", { name: "Copy Link" }));
    await waitFor(() => expect(writeText).toHaveBeenCalledWith(expectedUrl));
    await waitFor(() =>
      expect(success).toHaveBeenLastCalledWith(
        "Copied",
        expect.objectContaining({ id: "copy-feedback" })
      )
    );

    fireEvent(
      link,
      new MouseEvent("contextmenu", {
        bubbles: true,
        cancelable: true,
        clientX: 120,
        clientY: 80,
      })
    );
    await user.click(screen.getByRole("menuitem", { name: "Copy message" }));
    await waitFor(() =>
      expect(writeText).toHaveBeenCalledWith("[Open docs](https://example.com/docs)")
    );
    // Same wording as the message's own copy button.
    await waitFor(() =>
      expect(success).toHaveBeenLastCalledWith(
        "Copied message",
        expect.objectContaining({
          description: "Message copied to clipboard",
          id: "copy-feedback",
        })
      )
    );

    fireEvent(
      link,
      new MouseEvent("contextmenu", {
        bubbles: true,
        cancelable: true,
        clientX: 120,
        clientY: 80,
      })
    );
    await user.click(
      screen.getByRole("menuitem", { name: "Open in External Browser" })
    );
    await waitFor(() =>
      expect(openSpy).toHaveBeenCalledWith(expectedUrl, "_blank", "noopener,noreferrer")
    );

    openSpy.mockRestore();
    success.mockRestore();
  });

  it("opens the same link menu for a link inside a widget frame", async () => {
    const user = userEvent.setup();
    const onOpenInCommaBrowser = vi.fn();
    renderConversation(
      <ConversationViewWithDraft
        actions={createActions()}
        onOpenInCommaBrowser={onOpenInCommaBrowser}
        state={state({
          messages: [
            message("msg_widget_link", "assistant", "PR review", {
              parts: [
                { kind: "markdown", text: "PR review" },
                {
                  kind: "dynamic-ui",
                  uiRef: "prs",
                  contentId: "blob-prs",
                  version: 1,
                  summary: "PR review card",
                  conversationId: "conversation",
                  messageId: "msg_widget_link",
                  originTaskId: "task",
                  attachmentIndex: 0,
                },
              ],
            }),
          ],
        })}
      />
    );

    await user.click(
      await screen.findByRole("button", { name: "Right-click widget link" })
    );
    expect(
      await screen.findByRole("menuitem", { name: "Open in External Browser" })
    ).toBeInTheDocument();
    expect(screen.getByRole("menuitem", { name: "Copy Link" })).toBeInTheDocument();
    await user.click(screen.getByRole("menuitem", { name: "Open in Comma" }));
    expect(onOpenInCommaBrowser).toHaveBeenCalledWith("https://example.com/pr/2300");

    // A press inside the frame only shows as the window losing focus.
    await user.click(screen.getByRole("button", { name: "Right-click widget link" }));
    expect(await screen.findByRole("menu")).toBeInTheDocument();
    act(() => {
      window.dispatchEvent(new FocusEvent("blur"));
    });
    await waitFor(() => expect(screen.queryByRole("menu")).not.toBeInTheDocument());
  });

  it("does not open the link menu for same-origin links", async () => {
    const actions = createActions();
    renderConversation(
      <ConversationViewWithDraft
        actions={actions}
        onOpenInCommaBrowser={vi.fn()}
        state={state({
          messages: [
            message(
              "msg_internal_context",
              "assistant",
              `[Open Inbox](${window.location.origin}/#/inbox)`
            ),
          ],
        })}
      />
    );

    const link = await screen.findByRole("link", { name: "Open Inbox" });
    const contextMenuEvent = new MouseEvent("contextmenu", {
      bubbles: true,
      cancelable: true,
    });
    fireEvent(link, contextMenuEvent);

    expect(contextMenuEvent.defaultPrevented).toBe(false);
    expect(screen.queryByRole("menu")).not.toBeInTheDocument();
  });

  it("stages a selected passage as a quote and sends it ahead of the body", async () => {
    const user = userEvent.setup();
    const actions = createActions();
    const accepted = Promise.resolve();
    actions.send = vi.fn(() => Object.assign(accepted, { accepted }));
    // jsdom has no layout, so the selection rect the bar anchors to must be
    // supplied; without it the bar refuses to place itself.
    const rect = vi
      .spyOn(Range.prototype, "getBoundingClientRect")
      .mockReturnValue(domRect(120, 200, 180, 20));

    try {
      renderConversation(
        <ConversationViewWithDraft
          actions={actions}
          state={state({
            draft: "这段是什么意思？",
            messages: [
              message("msg_quote", "assistant", "圆橡皮，中间留出金属箍空隙。"),
            ],
          })}
        />
      );

      selectChatText(await screen.findByText("圆橡皮，中间留出金属箍空隙。"), 0, 3);

      await user.click(await screen.findByRole("button", { name: "Add to chat" }));

      expect(await screen.findByLabelText("Quoted text: 圆橡皮")).toBeInTheDocument();
      // Staging consumes the selection, so the bar goes away with it.
      await waitFor(() =>
        expect(screen.queryByRole("button", { name: "Add to chat" })).toBeNull()
      );

      fireEvent.click(screen.getByRole("button", { name: "Send message" }));
      await act(async () => {
        await accepted;
      });

      expect(actions.send).toHaveBeenCalledWith(
        "Quoted from this conversation:\n> 圆橡皮\n\n这段是什么意思？",
        { skills: [] }
      );
      expect(screen.queryByLabelText("Quoted text: 圆橡皮")).toBeNull();
    } finally {
      rect.mockRestore();
    }
  });

  it("sends a staged Routine snippet as an attached text and opens its source", async () => {
    const actions = createActions();
    const accepted = Promise.resolve();
    actions.send = vi.fn(() => Object.assign(accepted, { accepted }));
    const onOpenInCommaBrowser = vi.fn();
    const issueUrl = "https://linear.app/comma/issue/COMMA-1";
    const snippet = createChatDraftSnippet({
      kind: "routine",
      source: {
        appId: "linear",
        appName: "Linear",
        connectionId: "linear-account",
        enabled: true,
        kind: "composio",
        label: "Linear",
      },
      sourceUrl: issueUrl,
      text: `Help me investigate the P0 latency\n\n${issueUrl}`,
    });
    renderConversation(
      <ConversationViewWithSnippets
        actions={actions}
        initial={[snippet]}
        onOpenInCommaBrowser={onOpenInCommaBrowser}
        state={state({ draft: "Start with the backend", messages: [] })}
      />
    );

    const send = await screen.findByRole("button", { name: "Send message" });
    const tile = document.querySelector<HTMLElement>(
      '[data-slot="snippet-attachment"]'
    )!;
    expect(tile).toHaveTextContent("Help me investigate the P0 latency");
    expect(tile).not.toHaveTextContent(issueUrl);
    fireEvent.click(send);
    await act(async () => {
      await accepted;
    });

    expect(actions.send).toHaveBeenCalledWith(
      `Attached text from Linear:\n> Help me investigate the P0 latency\n>\n> ${issueUrl}\n\nStart with the backend`,
      { skills: [] }
    );
    expect(document.querySelector('[data-slot="snippet-attachment"]')).toBeNull();
    expect(onOpenInCommaBrowser).toHaveBeenCalledOnce();
    expect(onOpenInCommaBrowser).toHaveBeenCalledWith(issueUrl);
  });

  it("sends a snippet alone, moves it to the text field, or drops it", async () => {
    const user = userEvent.setup();
    const actions = createActions();
    renderConversation(
      <ConversationViewWithSnippets
        actions={actions}
        initial={[
          createChatDraftSnippet({ kind: "routine", text: "Help me reply to Dana" }),
          createChatDraftSnippet({ kind: "routine", text: "Help me review COMMA-1" }),
        ]}
        state={state({ draft: "Thanks", messages: [] })}
      />
    );

    await user.click(
      await screen.findByRole("button", {
        name: "Show Help me reply to Dana in text field",
      })
    );
    // The text goes after the draft, and the tile goes away.
    expect(actions.setDraft).toHaveBeenCalledWith("Thanks\n\nHelp me reply to Dana");
    expect(document.querySelectorAll('[data-slot="snippet-attachment"]')).toHaveLength(
      1
    );

    await user.click(
      screen.getByRole("button", { name: "Remove Help me review COMMA-1" })
    );
    expect(document.querySelector('[data-slot="snippet-attachment"]')).toBeNull();
  });

  it("stages a long paste as a snippet and leaves a short one to the prompt", async () => {
    const actions = createActions();
    const accepted = Promise.resolve();
    actions.send = vi.fn(() => Object.assign(accepted, { accepted }));
    renderConversation(
      <ConversationViewWithDraft actions={actions} state={state({ messages: [] })} />
    );
    const editor = await screen.findByRole("textbox", { name: "AI prompt" });
    const paste = (text: string) => {
      editor.focus();
      fireEvent.paste(editor, {
        clipboardData: { types: ["text/plain"], files: [], getData: () => text },
      });
    };
    const log = `TypeError: x is undefined\n${"    at frame\n".repeat(500)}`;

    paste(log);
    const tile = document.querySelector('[data-slot="snippet-attachment"]');
    expect(tile).toHaveTextContent("TypeError: x is undefined");
    expect(actions.setDraft).not.toHaveBeenCalled();
    // A snippet alone is enough to send, even with an empty draft.
    fireEvent.click(screen.getByRole("button", { name: "Send message" }));
    await act(async () => {
      await accepted;
    });
    expect(actions.send).toHaveBeenCalledWith(log, { skills: [] });
    expect(document.querySelector('[data-slot="snippet-attachment"]')).toBeNull();

    paste("a short note");
    expect(document.querySelector('[data-slot="snippet-attachment"]')).toBeNull();
    expect(actions.setDraft).toHaveBeenCalledWith("a short note");
  });

  it("restores a rejected admission's snippets", async () => {
    const actions = createActions();
    let rejectAccepted!: (error: Error) => void;
    const accepted = new Promise<void>((_resolve, reject) => {
      rejectAccepted = reject;
    });
    const completion = accepted.then(() => undefined);
    void completion.catch(() => undefined);
    actions.send = vi.fn(() => Object.assign(completion, { accepted }));
    renderConversation(
      <ConversationViewWithSnippets
        actions={actions}
        initial={[
          createChatDraftSnippet({ kind: "routine", text: "Help me reply to Dana" }),
        ]}
        state={state({ messages: [] })}
      />
    );

    fireEvent.click(await screen.findByRole("button", { name: "Send message" }));
    expect(actions.send).toHaveBeenCalledWith(
      "Attached text:\n> Help me reply to Dana",
      {
        skills: [],
      }
    );
    await waitFor(() =>
      expect(document.querySelector('[data-slot="snippet-attachment"]')).toBeNull()
    );
    await act(async () => {
      rejectAccepted(new Error("attachment_admission_failed"));
      await Promise.resolve();
    });

    expect(
      document.querySelector('[data-slot="snippet-attachment"]')
    ).toHaveTextContent("Help me reply to Dana");
  });

  it("keeps a conversation's snippets when the reader leaves it and comes back", async () => {
    const user = userEvent.setup();
    renderConversation(<SwitchingConversations actions={createActions()} />, (ui) => (
      <DraftSnippetsProvider>{ui}</DraftSnippetsProvider>
    ));
    const editor = await screen.findByRole("textbox", { name: "AI prompt" });
    const log = `TypeError: x is undefined\n${"    at frame\n".repeat(500)}`;
    editor.focus();
    fireEvent.paste(editor, {
      clipboardData: { types: ["text/plain"], files: [], getData: () => log },
    });
    expect(
      document.querySelector('[data-slot="snippet-attachment"]')
    ).toHaveTextContent("TypeError: x is undefined");

    await user.click(screen.getByRole("button", { name: "Open cnv_2" }));
    expect(document.querySelector('[data-slot="snippet-attachment"]')).toBeNull();

    await user.click(screen.getByRole("button", { name: "Open cnv_1" }));
    expect(
      document.querySelector('[data-slot="snippet-attachment"]')
    ).toHaveTextContent("TypeError: x is undefined");
  });

  it("shows what was selected beside the chat as tiles with their notes, and sends each one's note and picture with the message", async () => {
    const user = userEvent.setup();
    const actions = createActions();
    const accepted = Promise.resolve();
    actions.send = vi.fn(() => Object.assign(accepted, { accepted }));
    renderConversation(
      <>
        <StagesSelections
          selections={[
            pickedElement("Explain this control", [1]),
            pickedElement("And this link", [2, 3]),
          ]}
        />
        <ConversationViewWithDraft
          actions={actions}
          state={state({ draft: "Fix both", messages: [] })}
        />
      </>,
      (ui) => <DraftSelectionsProvider>{ui}</DraftSelectionsProvider>
    );
    await user.click(await screen.findByRole("button", { name: "Stage 1" }));
    await user.click(screen.getByRole("button", { name: "Stage 2" }));

    // Each one is a tile over the field: its picture, and what the person wrote about it.
    const tiles = [
      ...document.querySelectorAll<HTMLElement>('[data-slot="selection-attachment"]'),
    ];
    expect(tiles.map((tile) => tile.textContent)).toEqual([
      "Explain this control",
      "And this link",
    ]);
    expect(tiles.map((tile) => tile.querySelector("img")?.getAttribute("src"))).toEqual(
      ["data:image/png;base64,AQ==", "data:image/png;base64,AgM="]
    );

    fireEvent.click(screen.getByRole("button", { name: "Send message" }));
    await act(async () => {
      await accepted;
    });
    expect(actions.send).toHaveBeenCalledOnce();
    const [text, options] = vi.mocked(actions.send).mock.calls[0]!;
    // The chat shows the typed text and the notes; what the elements are goes to the agent alone.
    expect(decodeUserMessage(text).body).toBe(
      "Fix both\n\n1. Explain this control\n2. And this link"
    );
    expect(text).toContain("Selector: main > button");
    expect(options?.files).toEqual([
      {
        bytes: new Uint8Array([1]),
        name: "inspected-element-1.png",
        size: 1,
        type: "image/png",
      },
      {
        bytes: new Uint8Array([2, 3]),
        name: "inspected-element-2.png",
        size: 2,
        type: "image/png",
      },
    ]);
    expect(document.querySelector('[data-slot="selection-attachment"]')).toBeNull();
  });

  it("sends a selection alone, and nothing of one that was removed", async () => {
    const user = userEvent.setup();
    const actions = createActions();
    const accepted = Promise.resolve();
    actions.send = vi.fn(() => Object.assign(accepted, { accepted }));
    renderConversation(
      <>
        <StagesSelections
          selections={[
            pickedElement("Explain this control", [1]),
            pickedElement("And this link", [2, 3]),
          ]}
        />
        <ConversationViewWithDraft actions={actions} state={state({ messages: [] })} />
      </>,
      (ui) => <DraftSelectionsProvider>{ui}</DraftSelectionsProvider>
    );
    // Nothing is typed and nothing staged: empty composer offers Voice input, nothing to send.
    expect(await screen.findByRole("button", { name: "Voice input" })).toBeEnabled();
    expect(screen.queryByRole("button", { name: "Send message" })).toBeNull();
    await user.click(screen.getByRole("button", { name: "Stage 1" }));
    await user.click(screen.getByRole("button", { name: "Stage 2" }));
    await user.click(
      screen.getByRole("button", { name: "Remove Explain this control" })
    );
    expect(
      [...document.querySelectorAll('[data-slot="selection-attachment"]')].map(
        (tile) => tile.textContent
      )
    ).toEqual(["And this link"]);

    const send = screen.getByRole("button", { name: "Send message" });
    expect(send).toBeEnabled();
    fireEvent.click(send);
    await act(async () => {
      await accepted;
    });
    const [text, options] = vi.mocked(actions.send).mock.calls[0]!;
    expect(decodeUserMessage(text).body).toBe("And this link");
    expect(options?.files).toEqual([
      {
        bytes: new Uint8Array([2, 3]),
        name: "inspected-element.png",
        size: 2,
        type: "image/png",
      },
    ]);
  });

  it("sends a person's saved edits of a document with their next message, and shows no tile for them", async () => {
    // Comma sent the document; the person edited it, and the edits are saved on the device.
    const version = conversationFileSourceKey({
      groupId: "grp_1",
      conversationId: "cnv_1",
      messageId: "msg_plan",
      attachmentIndex: 1,
      fileName: "plan.md",
    });
    const transcript = [
      message("msg_plan", "assistant", "Here is the plan.", {
        attachments: [
          { attachmentIndex: 1, blockType: "file", fileName: "plan.md" },
        ] as ChatMessage["attachments"],
      }),
    ];
    savedDocumentEdits.set(version, "# Plan\n\nMine.\n");
    // With nothing typed the edits are nothing to send, and the composer shows nothing of them.
    const idle = renderConversation(
      <ConversationViewWithDraft
        actions={createActions()}
        state={state({ messages: transcript })}
      />,
      (ui) => <DraftSelectionsProvider>{ui}</DraftSelectionsProvider>
    );
    expect(await screen.findByRole("button", { name: "Voice input" })).toBeEnabled();
    expect(screen.queryByRole("button", { name: "Send message" })).toBeNull();
    expect(document.querySelector('[data-slot="selection-attachment"]')).toBeNull();
    idle.unmount();

    const actions = createActions();
    const accepted = Promise.resolve();
    actions.send = vi.fn(() => Object.assign(accepted, { accepted }));
    renderConversation(
      <ConversationViewWithDraft
        actions={actions}
        state={state({ draft: "Make the summary shorter", messages: transcript })}
      />,
      (ui) => <DraftSelectionsProvider>{ui}</DraftSelectionsProvider>
    );
    fireEvent.click(await screen.findByRole("button", { name: "Send message" }));
    await act(async () => {
      await accepted;
    });
    const [text, options] = vi.mocked(actions.send).mock.calls[0]!;
    expect(decodeUserMessage(text).body).toBe("Make the summary shorter");
    expect(text).toContain("The person edited this document.");
    expect(options?.files?.map((file) => file.name)).toEqual(["plan.md"]);
    // The message carried them: the next one does not carry them again.
    expect(savedDocumentEdits.sent(version)).toBe(true);
    savedDocumentEdits.delete(version);
  });

  it("counts a selection with what the composer has attached: one over a message's files is not staged", async () => {
    const user = userEvent.setup();
    renderConversation(
      <>
        <StagesSelections
          selections={[
            pickedElement("First", [1]),
            pickedElement("Second", [2]),
            pickedElement("Third", [3]),
          ]}
        />
        <ConversationViewWithDraft
          actions={createActions()}
          state={state({ draftAttachments: uploadedFiles(6), messages: [] })}
        />
      </>,
      (ui) => <DraftSelectionsProvider>{ui}</DraftSelectionsProvider>
    );
    await user.click(await screen.findByRole("button", { name: "Stage 1" }));
    await user.click(screen.getByRole("button", { name: "Stage 2" }));
    await user.click(screen.getByRole("button", { name: "Stage 3" }));
    // Six files and two selections are a message's eight.
    expect(
      [...document.querySelectorAll('[data-slot="selection-attachment"]')].map(
        (tile) => tile.textContent
      )
    ).toEqual(["First", "Second"]);
  });

  it("does not send more files than a message takes: it says so, and keeps the files and the selections", async () => {
    const user = userEvent.setup();
    const actions = createActions();
    const accepted = Promise.resolve();
    actions.send = vi.fn(() => Object.assign(accepted, { accepted }));
    const warned = vi.spyOn(toast, "warning");
    renderConversation(
      <>
        <StagesSelections
          selections={[
            pickedElement("First", [1]),
            pickedElement("Second", [2]),
            pickedElement("Third", [3]),
          ]}
        />
        <ComposesWithFiles actions={actions} />
      </>,
      (ui) => <DraftSelectionsProvider>{ui}</DraftSelectionsProvider>
    );
    // Three selections, then six files in the composer: nine, and a message takes eight.
    await user.click(await screen.findByRole("button", { name: "Stage 1" }));
    await user.click(screen.getByRole("button", { name: "Stage 2" }));
    await user.click(screen.getByRole("button", { name: "Stage 3" }));
    await user.click(screen.getByRole("button", { name: "Attach six files" }));
    fireEvent.click(screen.getByRole("button", { name: "Send message" }));
    expect(actions.send).not.toHaveBeenCalled();
    expect(warned).toHaveBeenCalledOnce();
    expect(
      document.querySelectorAll('[data-slot="selection-attachment"]')
    ).toHaveLength(3);

    // With one taken off, all of it goes.
    await user.click(screen.getByRole("button", { name: "Remove First" }));
    fireEvent.click(screen.getByRole("button", { name: "Send message" }));
    await act(async () => {
      await accepted;
    });
    warned.mockRestore();
    expect(actions.send).toHaveBeenCalledOnce();
    expect(
      vi.mocked(actions.send).mock.calls[0]![1]?.files?.map((file) => file.name)
    ).toEqual(["inspected-element-1.png", "inspected-element-2.png"]);
  });

  it("restores a rejected admission's selections", async () => {
    const user = userEvent.setup();
    const actions = createActions();
    let rejectAccepted!: (error: Error) => void;
    const accepted = new Promise<void>((_resolve, reject) => {
      rejectAccepted = reject;
    });
    const completion = accepted.then(() => undefined);
    void completion.catch(() => undefined);
    actions.send = vi.fn(() => Object.assign(completion, { accepted }));
    renderConversation(
      <>
        <StagesSelections selections={[pickedElement("Explain this control", [1])]} />
        <ConversationViewWithDraft actions={actions} state={state({ messages: [] })} />
      </>,
      (ui) => <DraftSelectionsProvider>{ui}</DraftSelectionsProvider>
    );
    await user.click(await screen.findByRole("button", { name: "Stage 1" }));
    fireEvent.click(screen.getByRole("button", { name: "Send message" }));
    await waitFor(() =>
      expect(document.querySelector('[data-slot="selection-attachment"]')).toBeNull()
    );
    await act(async () => {
      rejectAccepted(new Error("attachment_admission_failed"));
      await Promise.resolve();
    });

    expect(
      document.querySelector('[data-slot="selection-attachment"]')
    ).toHaveTextContent("Explain this control");
  });

  it("opens a sent snippet's source only once the runtime accepts the send", async () => {
    const issueUrl = "https://linear.app/comma/issue/COMMA-1";
    const snippet = () =>
      createChatDraftSnippet({
        kind: "routine",
        sourceUrl: issueUrl,
        text: `Help me investigate the P0 latency\n\n${issueUrl}`,
      });

    // Refused: the tile comes back and nothing opens.
    const refused = createActions();
    let reject!: (error: Error) => void;
    const refusal = new Promise<void>((_resolve, rejectAccepted) => {
      reject = rejectAccepted;
    });
    refused.send = vi.fn(() => sendWithAdmission(refusal));
    const onOpenAfterRefusal = vi.fn();
    const first = renderConversation(
      <ConversationViewWithSnippets
        actions={refused}
        initial={[snippet()]}
        onOpenInCommaBrowser={onOpenAfterRefusal}
        state={state({ messages: [] })}
      />
    );
    fireEvent.click(await screen.findByRole("button", { name: "Send message" }));
    await act(async () => {
      reject(new Error("attachment_admission_failed"));
      await Promise.resolve();
    });
    expect(document.querySelector('[data-slot="snippet-attachment"]')).not.toBeNull();
    expect(onOpenAfterRefusal).not.toHaveBeenCalled();
    first.unmount();

    // Accepted: the source opens with the acceptance, not before it.
    const actions = createActions();
    let accept!: () => void;
    const acceptance = new Promise<void>((resolve) => {
      accept = resolve;
    });
    actions.send = vi.fn(() => sendWithAdmission(acceptance));
    const onOpenInCommaBrowser = vi.fn();
    renderConversation(
      <ConversationViewWithSnippets
        actions={actions}
        initial={[snippet()]}
        onOpenInCommaBrowser={onOpenInCommaBrowser}
        state={state({ messages: [] })}
      />
    );
    fireEvent.click(await screen.findByRole("button", { name: "Send message" }));
    expect(onOpenInCommaBrowser).not.toHaveBeenCalled();
    await act(async () => {
      accept();
      await acceptance;
    });
    expect(onOpenInCommaBrowser).toHaveBeenCalledExactlyOnceWith(issueUrl);
  });

  it("opens the source of a snippet moved to the text field while the draft names it", async () => {
    const user = userEvent.setup();
    const issueUrl = "https://linear.app/comma/issue/COMMA-1";
    const text = `Help me investigate the P0 latency\n\n${issueUrl}`;
    const actions = createActions();
    const onOpenInCommaBrowser = vi.fn();
    renderConversation(
      <ConversationViewWithSnippets
        actions={actions}
        initial={[
          createChatDraftSnippet({ kind: "routine", sourceUrl: issueUrl, text }),
        ]}
        onOpenInCommaBrowser={onOpenInCommaBrowser}
        state={state({ draft: "Before", messages: [] })}
      />
    );

    await user.click(
      await screen.findByRole("button", {
        name: "Show Help me investigate the P0 latency in text field",
      })
    );
    expect(actions.setDraft).toHaveBeenCalledWith(`Before\n\n${text}`);
    // The reader cut the URL out of the draft, so the source stays closed.
    fireEvent.click(screen.getByRole("button", { name: "Send message" }));
    expect(actions.send).toHaveBeenCalledWith("Before", { skills: [] });
    expect(onOpenInCommaBrowser).not.toHaveBeenCalled();
  });

  it("opens the source of a snippet moved to the text field when it is sent", async () => {
    const user = userEvent.setup();
    const issueUrl = "https://linear.app/comma/issue/COMMA-1";
    const text = `Help me investigate the P0 latency\n\n${issueUrl}`;
    const actions = createActions();
    const onOpenInCommaBrowser = vi.fn();
    renderConversation(
      <ConversationViewOwningDraft
        actions={actions}
        initial={[
          createChatDraftSnippet({ kind: "routine", sourceUrl: issueUrl, text }),
        ]}
        onOpenInCommaBrowser={onOpenInCommaBrowser}
      />
    );

    await user.click(
      await screen.findByRole("button", {
        name: "Show Help me investigate the P0 latency in text field",
      })
    );
    await waitFor(() =>
      expect(screen.getByRole("textbox", { name: "AI prompt" })).toHaveTextContent(
        "Help me investigate the P0 latency"
      )
    );
    fireEvent.click(screen.getByRole("button", { name: "Send message" }));
    expect(actions.send).toHaveBeenCalledWith(text, { skills: [] });
    expect(onOpenInCommaBrowser).toHaveBeenCalledExactlyOnceWith(issueUrl);
  });

  it("replies inside a message's thread from its context menu", async () => {
    const user = userEvent.setup();
    const actions = createActions();
    const accepted = Promise.resolve();
    actions.send = vi.fn(() => Object.assign(accepted, { accepted }));
    renderConversation(
      <ConversationViewWithDraft
        actions={actions}
        state={state({
          draft: "Make it shorter",
          messages: [
            message("msg_ask", "user", "Draft the launch email"),
            message("msg_other", "user", "Unrelated question"),
            message("msg_answer", "assistant", "Here is the launch email draft.", {
              replyToMessageId: "msg_ask",
              threadRootMessageId: "msg_ask",
            }),
          ],
        })}
      />
    );

    fireEvent.contextMenu(await screen.findByText("Here is the launch email draft."), {
      clientX: 100,
      clientY: 100,
    });
    await user.click(await screen.findByRole("menuitem", { name: "Reply" }));

    // The thread gathers its own messages, and only them.
    const thread = await screen.findByRole("region", { name: "Reply thread" });
    expect(within(thread).getByText("Draft the launch email")).toBeInTheDocument();
    expect(
      within(thread).getByText("Here is the launch email draft.")
    ).toBeInTheDocument();
    expect(within(thread).queryByText("Unrelated question")).toBeNull();

    fireEvent.click(screen.getByRole("button", { name: "Send message" }));
    await act(async () => {
      await accepted;
    });
    expect(actions.send).toHaveBeenCalledWith("Make it shorter", {
      replyToMessageId: "msg_answer",
      skills: [],
    });
    // The thread stays open for the conversation that follows.
    expect(screen.getByRole("region", { name: "Reply thread" })).toBeInTheDocument();

    fireEvent.keyDown(window, { key: "Escape" });
    await waitFor(() =>
      expect(screen.queryByRole("region", { name: "Reply thread" })).toBeNull()
    );
  });

  it("restores a rejected admission's quotes without replacing later quotes", async () => {
    const user = userEvent.setup();
    const actions = createActions();
    let rejectAccepted!: (error: Error) => void;
    const accepted = new Promise<void>((_resolve, reject) => {
      rejectAccepted = reject;
    });
    const completion = accepted.then(() => undefined);
    void completion.catch(() => undefined);
    actions.send = vi.fn(() => Object.assign(completion, { accepted }));
    const rect = vi
      .spyOn(Range.prototype, "getBoundingClientRect")
      .mockReturnValue(domRect(120, 200, 180, 20));

    try {
      renderConversation(
        <ConversationViewWithDraft
          actions={actions}
          state={state({
            draft: "Retry this message.",
            messages: [
              message("msg_rejected_quote", "assistant", "First quoted passage."),
              message("msg_later_quote", "assistant", "Later quoted passage."),
            ],
          })}
        />
      );

      selectChatText(await screen.findByText("First quoted passage."), 0, 5);
      await user.click(await screen.findByRole("button", { name: "Add to chat" }));
      expect(await screen.findByLabelText("Quoted text: First")).toBeInTheDocument();

      fireEvent.click(screen.getByRole("button", { name: "Send message" }));
      await waitFor(() =>
        expect(screen.queryByLabelText("Quoted text: First")).toBeNull()
      );

      selectChatText(await screen.findByText("Later quoted passage."), 0, 5);
      await user.click(await screen.findByRole("button", { name: "Add to chat" }));
      expect(await screen.findByLabelText("Quoted text: Later")).toBeInTheDocument();

      await act(async () => {
        rejectAccepted(new Error("attachment_admission_failed"));
        await Promise.resolve();
      });

      expect(await screen.findByLabelText("Quoted text: First")).toBeInTheDocument();
      expect(screen.getByLabelText("Quoted text: Later")).toBeInTheDocument();
      expect(document.querySelectorAll('[data-slot="quote-attachment"]')).toHaveLength(
        2
      );
    } finally {
      rect.mockRestore();
    }
  });

  it("keeps a selection reply the runtime refused and sends it on retry", async () => {
    const user = userEvent.setup();
    const actions = createActions();
    let rejectAccepted!: (error: Error) => void;
    const refused = new Promise<void>((_resolve, reject) => {
      rejectAccepted = reject;
    });
    actions.send = vi
      .fn()
      .mockReturnValueOnce(sendWithAdmission(refused))
      .mockReturnValueOnce(sendWithAdmission(Promise.resolve()));
    const rect = vi
      .spyOn(Range.prototype, "getBoundingClientRect")
      .mockReturnValue(domRect(120, 200, 180, 20));

    try {
      renderConversation(
        <ConversationViewWithDraft
          actions={actions}
          state={state({
            draft: "Main draft stays.",
            messages: [message("msg_reply_quote", "assistant", "Quoted passage here.")],
          })}
        />
      );

      selectChatText(await screen.findByText("Quoted passage here."), 0, 6);
      const field = await screen.findByRole("textbox", { name: "Ask about this…" });
      await user.click(field);
      await user.type(field, "What does it mean?{Enter}");
      expect(actions.send).toHaveBeenCalledTimes(1);
      expect(vi.mocked(actions.send).mock.calls[0]![0]).toBe(
        "Quoted from this conversation:\n> Quoted\n\nWhat does it mean?"
      );
      expect(vi.mocked(actions.send).mock.calls[0]![1]).toMatchObject({
        consumeDraft: false,
      });

      await act(async () => {
        rejectAccepted(new Error("reservation_busy"));
        await Promise.resolve();
      });

      // Refused before any turn exists: the card keeps the passage and reply.
      expect(await screen.findByRole("alert")).toHaveTextContent(
        "Couldn't send. Try again."
      );
      expect(field).toHaveValue("What does it mean?");
      expect(
        document.querySelector('[data-slot="selection-action-bar-excerpt"]')
      ).toHaveTextContent("Quoted");

      await user.type(field, "{Enter}");
      expect(actions.send).toHaveBeenCalledTimes(2);
      await waitFor(() =>
        expect(document.querySelector('[data-slot="selection-action-bar"]')).toBeNull()
      );
      expect(screen.getByRole("textbox", { name: "AI prompt" })).toHaveTextContent(
        "Main draft stays."
      );
    } finally {
      rect.mockRestore();
    }
  });

  it("leaves a new selection alone when an earlier selection reply is taken", async () => {
    const user = userEvent.setup();
    const actions = createActions();
    let acceptReply!: () => void;
    actions.send = vi.fn(() =>
      sendWithAdmission(
        new Promise<void>((resolve) => {
          acceptReply = resolve;
        })
      )
    );
    const rect = vi
      .spyOn(Range.prototype, "getBoundingClientRect")
      .mockReturnValue(domRect(120, 200, 180, 20));

    try {
      renderConversation(
        <ConversationViewWithDraft
          actions={actions}
          state={state({
            messages: [
              message("msg_first_passage", "assistant", "First passage."),
              message("msg_second_passage", "assistant", "Second passage."),
            ],
          })}
        />
      );

      selectChatText(await screen.findByText("First passage."), 0, 5);
      const field = await screen.findByRole("textbox", { name: "Ask about this…" });
      await user.click(field);
      await user.type(field, "Why?{Enter}");
      expect(actions.send).toHaveBeenCalledTimes(1);

      // While the send waits, the reader puts the card away and selects
      // something else.
      await user.keyboard("{Escape}");
      selectChatText(await screen.findByText("Second passage."), 0, 6);
      await waitFor(() =>
        expect(
          document.querySelector('[data-slot="selection-action-bar-excerpt"]')
        ).toHaveTextContent("Second")
      );

      const secondField = screen.getByRole("textbox", { name: "Ask about this…" });
      expect(secondField).toHaveValue("");
      await user.click(secondField);
      await user.type(secondField, "Second question");

      await act(async () => {
        acceptReply();
        await Promise.resolve();
      });

      expect(
        document.querySelector('[data-slot="selection-action-bar-excerpt"]')
      ).toHaveTextContent("Second");
      expect(secondField).toHaveValue("Second question");
    } finally {
      rect.mockRestore();
    }
  });

  it("quotes the selection with the Cmd+L shortcut and drops it on request", async () => {
    const user = userEvent.setup();
    const rect = vi
      .spyOn(Range.prototype, "getBoundingClientRect")
      .mockReturnValue(domRect(120, 200, 180, 20));

    try {
      renderConversation(
        <ConversationViewWithDraft
          actions={createActions()}
          state={state({
            messages: [
              message("msg_shortcut", "assistant", "圆橡皮，中间留出金属箍空隙。"),
            ],
          })}
        />
      );

      selectChatText(await screen.findByText("圆橡皮，中间留出金属箍空隙。"), 0, 3);
      await screen.findByRole("button", { name: "Add to chat" });

      fireEvent.keyDown(window, { key: "l", metaKey: true });

      const chip = await screen.findByLabelText("Quoted text: 圆橡皮");
      // A quote alone is enough to send, even with an empty draft.
      expect(screen.getByRole("button", { name: "Send message" })).toBeEnabled();

      await user.click(
        within(chip.closest('[data-slot="quote-attachment"]')!).getByRole("button", {
          name: "Remove 圆橡皮",
        })
      );

      expect(screen.queryByLabelText("Quoted text: 圆橡皮")).toBeNull();
      expect(screen.queryByRole("button", { name: "Send message" })).toBeNull();
      expect(screen.getByRole("button", { name: "Voice input" })).toBeEnabled();
    } finally {
      rect.mockRestore();
    }
  });

  it("carries a question typed in the selection field into the composer with its quote", async () => {
    const user = userEvent.setup();
    const actions = createActions();
    const rect = vi
      .spyOn(Range.prototype, "getBoundingClientRect")
      .mockReturnValue(domRect(120, 200, 180, 20));

    try {
      renderConversation(
        <ConversationViewWithDraft
          actions={actions}
          state={state({
            draft: "Before",
            messages: [message("msg_typed_quote", "assistant", "Quoted passage here.")],
          })}
        />
      );

      selectChatText(await screen.findByText("Quoted passage here."), 0, 6);
      const field = await screen.findByRole("textbox", { name: "Ask about this…" });
      await user.click(field);
      await user.type(field, "What does it mean?");
      await user.click(screen.getByRole("button", { name: "Add to chat" }));

      expect(await screen.findByLabelText("Quoted text: Quoted")).toBeInTheDocument();
      expect(actions.setDraft).toHaveBeenCalledTimes(1);
      expect(actions.setDraft).toHaveBeenCalledWith("Before\n\nWhat does it mean?");
      expect(document.querySelector('[data-slot="selection-action-bar"]')).toBeNull();

      // The next selection's field starts empty and adds nothing to the draft.
      selectChatText(await screen.findByText("Quoted passage here."), 7, 14);
      await screen.findByRole("textbox", { name: "Ask about this…" });
      fireEvent.keyDown(window, { key: "l", metaKey: true });
      expect(await screen.findByLabelText("Quoted text: passage")).toBeInTheDocument();
      expect(actions.setDraft).toHaveBeenCalledTimes(1);
    } finally {
      rect.mockRestore();
    }
  });

  it("does not offer the quote action for a selection outside chat messages", async () => {
    const rect = vi
      .spyOn(Range.prototype, "getBoundingClientRect")
      .mockReturnValue(domRect(120, 200, 180, 20));

    try {
      renderConversation(
        <ConversationViewWithDraft
          actions={createActions()}
          state={state({
            messages: [message("msg_outside", "assistant", "Agent reply text")],
          })}
        />
      );

      const heading = await screen.findByRole("heading", {
        name: "整理本周会议纪要为周报",
      });
      selectChatText(heading, 0, 3);

      await waitFor(() =>
        expect(screen.queryByRole("button", { name: "Add to chat" })).toBeNull()
      );
    } finally {
      rect.mockRestore();
    }
  });

  it("renders a sent quote as its own block ahead of the message bubble", async () => {
    renderConversation(
      <ConversationViewWithDraft
        actions={createActions()}
        state={state({
          messages: [
            message(
              "msg_quoted_send",
              "user",
              "Quoted from this conversation:\n> 圆橡皮\n\n这段是什么意思？"
            ),
          ],
        })}
      />
    );

    const quote = await screen.findByTestId("chat-message-quote");
    // The same tile as the composer's staged quote chip: the passage's opening
    // lines on the tile, the whole of it in the hover card and on the label.
    expect(quote).toHaveTextContent("圆橡皮");
    expect(within(quote).getByLabelText("Quoted text: 圆橡皮")).toBeInTheDocument();

    const article = quote.closest('[data-slot="chat-user-output"]');
    expect(article?.firstElementChild).toBe(quote);

    const bubble = screen.getByTestId("chat-user-bubble-content");
    expect(bubble).toHaveTextContent("这段是什么意思？");
    expect(bubble.textContent).not.toContain("Quoted from this conversation:");
  });

  it("shows a sent attached text as a one-line pill that shows its text on hover", async () => {
    renderConversation(
      <ConversationViewWithDraft
        actions={createActions()}
        state={state({
          messages: [
            message(
              "msg_attached_text",
              "user",
              "Attached text from Linear:\n> Help me review COMMA-1\n>\n> https://linear.app/c/COMMA-1\n\nStart with the API"
            ),
          ],
        })}
      />
    );

    const pill = await screen.findByTestId("chat-attached-text-msg_attached_text-0");
    // The pill shows the text's first line; the rest shows on hover, and the
    // bubble keeps only the typed words.
    expect(pill).toHaveAccessibleName("Help me review COMMA-1");
    expect(pill).toHaveTextContent("Help me review COMMA-1");
    expect(pill).not.toHaveTextContent("https://linear.app/c/COMMA-1");
    const bubble = screen.getByTestId("chat-user-bubble-content");
    expect(bubble).toHaveTextContent("Start with the API");
    expect(bubble.textContent).not.toContain("Attached text");

    setInteractionModality("pointer");
    await userEvent.setup().hover(pill);
    const tooltip = await screen.findByRole("tooltip", {}, { timeout: 3_000 });
    expect(tooltip).toHaveTextContent("Linear");
    expect(tooltip).toHaveTextContent("https://linear.app/c/COMMA-1");
  });

  it("opens a text context menu with Copy on assistant output", async () => {
    const user = userEvent.setup();
    const actions = createActions();
    const writeText = vi.fn().mockResolvedValue(undefined);
    stubProperty(navigator, "clipboard", {
      configurable: true,
      value: { writeText },
    });

    renderConversation(
      <ConversationViewWithDraft
        actions={actions}
        state={state({
          messages: [message("msg_text_menu", "assistant", "Agent reply text")],
        })}
      />
    );

    const output = await screen.findByText("Agent reply text");
    const article = output.closest<HTMLElement>('[data-slot="chat-assistant-output"]');
    expect(article).not.toBeNull();
    const contextMenuEvent = new MouseEvent("contextmenu", {
      bubbles: true,
      cancelable: true,
      clientX: 120,
      clientY: 80,
    });
    expect(fireEvent(article!, contextMenuEvent)).toBe(false);
    expect(contextMenuEvent.defaultPrevented).toBe(true);

    const items = await screen.findAllByRole("menuitem");
    // A committed message can be answered as well as copied.
    expect(items.map((item) => item.textContent)).toEqual(["Reply", "Copy"]);
    expect(
      screen.queryByRole("menuitem", { name: "Copy message" })
    ).not.toBeInTheDocument();

    await user.click(screen.getByRole("menuitem", { name: "Copy" }));
    await waitFor(() => expect(writeText).toHaveBeenCalledWith("Agent reply text"));
  });

  it("copies the selected assistant text from the Copy menu", async () => {
    const user = userEvent.setup();
    const actions = createActions();
    const writeText = vi.fn().mockResolvedValue(undefined);
    stubProperty(navigator, "clipboard", {
      configurable: true,
      value: { writeText },
    });

    renderConversation(
      <ConversationViewWithDraft
        actions={actions}
        state={state({
          messages: [message("msg_text_selection", "assistant", "Agent reply text")],
        })}
      />
    );

    const output = await screen.findByText("Agent reply text");
    const textNode = output.firstChild;
    if (!textNode) throw new Error("expected assistant text node");
    const range = document.createRange();
    range.setStart(textNode, 0);
    range.setEnd(textNode, 5);
    const selection = window.getSelection();
    selection?.removeAllRanges();
    selection?.addRange(range);

    fireEvent(
      output,
      new MouseEvent("contextmenu", {
        bubbles: true,
        cancelable: true,
        clientX: 120,
        clientY: 80,
      })
    );
    await user.click(await screen.findByRole("menuitem", { name: "Copy" }));
    await waitFor(() => expect(writeText).toHaveBeenCalledWith("Agent"));
  });

  it("renders a user message's task mention as an InlineTask chip in the bubble", async () => {
    const actions = createActions();

    renderConversation(
      <ConversationViewWithDraft
        actions={actions}
        state={state({
          messages: [
            message(
              "msg_user_task_mention",
              "user",
              "Check [Fix login](comma:task/cnv1_menu) today"
            ),
          ],
        })}
      />
    );

    const output = await screen.findByTestId("chat-user-bubble-content");
    expect(output).toHaveTextContent("Check Fix login today");
    expect(output.textContent).not.toContain("comma:task");
    expect(within(output).getByTestId("chat-inline-task-cnv1_menu")).toHaveTextContent(
      "Fix login"
    );
  });

  it("opens user inline task mentions through onOpenConversationRef", async () => {
    const onOpenConversationRef = vi.fn();
    renderConversation(
      <ConversationViewWithDraft
        actions={createActions()}
        groupId="grp_1"
        onOpenConversationRef={onOpenConversationRef}
        state={state({
          messages: [
            message("msg_mention", "user", "Check [Fix login](comma:task/cnv1_menu)"),
          ],
        })}
        variant="route"
        workspaceId="wsp_1"
      />
    );

    const task = await screen.findByRole("link", {
      name: "Open task: Fix login",
    });
    fireEvent.click(task);
    expect(onOpenConversationRef).toHaveBeenCalledWith({
      conversationId: "cnv1_menu",
      groupId: "grp_1",
      kind: "agent_task",
      title: "Fix login",
    });
    expect(task).toHaveAttribute("href", "/tasks/wsp_1/grp_1/cnv1_menu");
  });

  it("preserves an isolated collaboration task groupId when opening an inline task chip in the sidebar", async () => {
    const onOpenConversationRef = vi.fn();
    renderConversation(
      <ConversationViewWithDraft
        actions={createActions()}
        groupId="grp_home"
        onOpenConversationRef={onOpenConversationRef}
        state={state({
          messages: [
            message("msg_collab", "assistant", "Started a collaboration.", {
              parts: [
                { kind: "markdown", text: "Started a collaboration. " },
                {
                  kind: "inline-task",
                  task: {
                    conversationId: "cnv_collab_1",
                    groupId: "grp_collab_iso",
                    status: "active",
                    title: "Plan launch",
                    unavailable: false,
                  },
                },
              ],
            }),
          ],
        })}
        variant="home"
        workspaceId="wsp_1"
      />
    );

    const task = await screen.findByRole("link", {
      name: "Open task: Plan launch",
    });
    fireEvent.click(task);
    expect(onOpenConversationRef).toHaveBeenCalledWith({
      conversationId: "cnv_collab_1",
      groupId: "grp_collab_iso",
      kind: "agent_task",
      title: "Plan launch",
    });
    expect(task).toHaveAttribute("href", "/tasks/wsp_1/grp_collab_iso/cnv_collab_1");
  });

  it("forwards groupId even when opening a same-group child task from an isolated collaborative task", async () => {
    const onOpenConversationRef = vi.fn();
    renderConversation(
      <ConversationViewWithDraft
        actions={createActions()}
        groupId="grp_collab_iso"
        onOpenConversationRef={onOpenConversationRef}
        state={state({
          messages: [
            message("msg_child", "assistant", "Spawned helper", {
              parts: [
                { kind: "markdown", text: "Spawned helper " },
                {
                  kind: "inline-task",
                  task: {
                    conversationId: "cnv_child_task",
                    status: "running",
                    title: "Child sandbox task",
                    unavailable: false,
                  },
                },
              ],
            }),
          ],
        })}
        variant="rail"
        workspaceId="wsp_1"
      />
    );

    const card = await screen.findByTestId("chat-inline-task-cnv_child_task");
    fireEvent.click(card);

    expect(onOpenConversationRef).toHaveBeenCalledOnce();
    expect(onOpenConversationRef).toHaveBeenCalledWith({
      conversationId: "cnv_child_task",
      groupId: "grp_collab_iso",
      kind: "agent_task",
      title: "Child sandbox task",
    });
  });

  it("opens a text context menu with Copy on user bubbles", async () => {
    const user = userEvent.setup();
    const actions = createActions();
    const writeText = vi.fn().mockResolvedValue(undefined);
    stubProperty(navigator, "clipboard", {
      configurable: true,
      value: { writeText },
    });

    renderConversation(
      <ConversationViewWithDraft
        actions={actions}
        state={state({
          messages: [message("msg_user_context", "user", "User prompt text")],
        })}
      />
    );

    const output = await screen.findByTestId("chat-user-bubble-content");
    const article = output.closest<HTMLElement>('[data-slot="chat-user-output"]');
    expect(article).not.toBeNull();
    const contextMenuEvent = new MouseEvent("contextmenu", {
      bubbles: true,
      cancelable: true,
      clientX: 120,
      clientY: 80,
    });
    expect(fireEvent(output, contextMenuEvent)).toBe(false);
    expect(contextMenuEvent.defaultPrevented).toBe(true);

    const items = await screen.findAllByRole("menuitem");
    // A committed message can be answered as well as copied.
    expect(items.map((item) => item.textContent)).toEqual(["Reply", "Copy"]);

    await user.click(screen.getByRole("menuitem", { name: "Copy" }));
    await waitFor(() => expect(writeText).toHaveBeenCalledWith("User prompt text"));
  });

  it("copies the selected user bubble text from the Copy menu", async () => {
    const user = userEvent.setup();
    const actions = createActions();
    const writeText = vi.fn().mockResolvedValue(undefined);
    stubProperty(navigator, "clipboard", {
      configurable: true,
      value: { writeText },
    });

    renderConversation(
      <ConversationViewWithDraft
        actions={actions}
        state={state({
          messages: [message("msg_user_selection", "user", "User prompt text")],
        })}
      />
    );

    const output = await screen.findByTestId("chat-user-bubble-content");
    const textNode = output.firstChild;
    if (!textNode) throw new Error("expected user bubble text node");
    const range = document.createRange();
    range.setStart(textNode, 0);
    range.setEnd(textNode, 4);
    const selection = window.getSelection();
    selection?.removeAllRanges();
    selection?.addRange(range);

    fireEvent(
      output,
      new MouseEvent("contextmenu", {
        bubbles: true,
        cancelable: true,
        clientX: 120,
        clientY: 80,
      })
    );
    await user.click(await screen.findByRole("menuitem", { name: "Copy" }));
    await waitFor(() => expect(writeText).toHaveBeenCalledWith("User"));
  });

  it("offers Share separated by a divider in the right-click menu for selected text and opens the share image dialog", async () => {
    const user = userEvent.setup();
    const actions = createActions();

    renderConversation(
      <ConversationViewWithDraft
        actions={actions}
        state={state({
          messages: [
            message(
              "msg_user_forward_selection",
              "user",
              "Before text Selected passage After text"
            ),
          ],
        })}
      />
    );

    const output = await screen.findByTestId("chat-user-bubble-content");
    const textNode = output.firstChild;
    if (!textNode) throw new Error("expected user bubble text node");
    const range = document.createRange();
    range.setStart(textNode, 12);
    range.setEnd(textNode, 28);
    const selection = window.getSelection();
    selection?.removeAllRanges();
    selection?.addRange(range);

    fireEvent(
      output,
      new MouseEvent("contextmenu", {
        bubbles: true,
        cancelable: true,
        clientX: 120,
        clientY: 80,
      })
    );

    const shareItem = await screen.findByRole("menuitem", { name: "Share" });
    expect(screen.getByRole("separator")).toBeInTheDocument();
    await user.click(shareItem);

    expect(await screen.findByTestId("text-share-image-dialog")).toBeInTheDocument();
    expect(screen.getByTestId("text-share-image-canvas")).toBeInTheDocument();
  });

  it("shows a warning toast instead of opening the dialog when selected text exceeds the single-card character limit", async () => {
    const user = userEvent.setup();
    const actions = createActions();
    const toastWarning = vi.spyOn(toast, "warning");
    const overLimitText = "字".repeat(601);

    renderConversation(
      <ConversationViewWithDraft
        actions={actions}
        state={state({
          messages: [message("msg_user_over_limit_share", "user", overLimitText)],
        })}
      />
    );

    const output = await screen.findByTestId("chat-user-bubble-content");
    const textNode = output.firstChild;
    if (!textNode) throw new Error("expected user bubble text node");
    const range = document.createRange();
    range.selectNodeContents(textNode);
    const selection = window.getSelection();
    selection?.removeAllRanges();
    selection?.addRange(range);

    fireEvent(
      output,
      new MouseEvent("contextmenu", {
        bubbles: true,
        cancelable: true,
        clientX: 120,
        clientY: 80,
      })
    );

    await user.click(await screen.findByRole("menuitem", { name: "Share" }));

    expect(toastWarning).toHaveBeenCalledWith(
      "Selection is too long to share as an image (max 600 chars)",
      {
        id: "share-image-too-long",
        testId: "share-image-too-long",
      }
    );
    expect(screen.queryByTestId("text-share-image-dialog")).not.toBeInTheDocument();
  });

  it("copies the visible user bubble body without attachment protocol text", async () => {
    const user = userEvent.setup();
    const actions = createActions();
    const writeText = vi.fn().mockResolvedValue(undefined);
    stubProperty(navigator, "clipboard", {
      configurable: true,
      value: { writeText },
    });
    const text = composeMessageWithAttachments("请看这些文件", [
      { name: "report.txt", path: "/uploads/1-report.txt" },
    ]);

    renderConversation(
      <ConversationViewWithDraft
        actions={actions}
        state={state({
          messages: [message("msg_file_copy", "user", text)],
        })}
        groupId="grp_1"
        workspaceId="wsp_1"
      />
    );

    const output = await screen.findByTestId("chat-user-bubble-content");
    fireEvent(
      output,
      new MouseEvent("contextmenu", {
        bubbles: true,
        cancelable: true,
        clientX: 120,
        clientY: 80,
      })
    );
    await user.click(await screen.findByRole("menuitem", { name: "Copy" }));
    await waitFor(() => expect(writeText).toHaveBeenCalledWith("请看这些文件"));
  });

  it("parses user attached-files blocks into chips without showing protocol text", async () => {
    const actions = createActions();
    const text = composeMessageWithAttachments("请看这些文件", [
      { name: "report.txt", path: "/uploads/1-report.txt" },
    ]);

    renderConversation(
      <ConversationViewWithDraft
        actions={actions}
        state={state({
          messages: [message("msg_file", "user", text)],
        })}
        groupId="grp_1"
        workspaceId="wsp_1"
      />
    );

    expect(await screen.findByText("请看这些文件")).toBeInTheDocument();
    expect(screen.queryByText("Attached files in your workspace:")).toBeNull();
    expect(screen.getByTestId("chat-attachment-pill-msg_file-0")).toHaveTextContent(
      "report.txt"
    );
  });

  it("shows a file named by its path with its folder and size, its full path on hover, and its folder once sent", async () => {
    const actions = createActions();
    const drafted = renderConversation(
      <ConversationViewWithDraft
        actions={actions}
        state={state({
          draft: "",
          draftAttachments: [
            {
              error: undefined,
              id: "att_zip",
              isImage: false,
              localPath: "/Users/me/Downloads/project-assets.zip",
              name: "project-assets.zip",
              path: undefined,
              size: 40 * 1024 * 1024,
              status: "uploaded",
            },
          ],
        })}
      />
    );
    // The folder alone (its middle gives way when it is too wide); hovered, the full path and the size.
    expect(
      (await screen.findByTitle("/Users/me/Downloads/project-assets.zip (40 MB)"))
        .textContent
    ).toBe("project-assets.zip~/Downloads");
    expect(screen.queryByText("Uploading…")).toBeNull();
    drafted.unmount();

    const text = composeMessageWithAttachments("解压一下", [
      {
        name: "project-assets.zip",
        path: "/Users/me/Downloads/project-assets.zip",
        local: true,
      },
      { name: "shot.png", path: "/Users/me/shot.png", local: true },
    ]);
    renderConversation(
      <ConversationViewWithDraft
        actions={actions}
        state={state({ messages: [message("msg_local", "user", text)] })}
        groupId="grp_1"
        workspaceId="wsp_1"
      />
    );
    expect(await screen.findByText("解压一下")).toBeInTheDocument();
    expect(screen.queryByText(/local path:/)).toBeNull();
    const zip = screen.getByTestId("chat-attachment-pill-msg_local-0");
    expect(zip).toHaveTextContent("project-assets.zip~/Downloads");
    expect(zip).toHaveAttribute("title", "/Users/me/Downloads/project-assets.zip");
    // A picture on the sender's computer is a file chip: there is nothing here to draw it from.
    expect(screen.getByTestId("chat-attachment-pill-msg_local-1")).toHaveTextContent(
      "shot.png"
    );
  });

  it("merges attached-files text chips while deduplicating structured equivalents", async () => {
    const actions = createActions();
    const text = composeMessageWithAttachments("请看这些文件", [
      { name: "structured.pdf", path: "/uploads/1-structured.pdf" },
      { name: "text-block.txt", path: "/uploads/1-text-block.txt" },
    ]);

    renderConversation(
      <ConversationViewWithDraft
        actions={actions}
        state={state({
          messages: [
            message("msg_file", "user", text, {
              attachments: [
                {
                  blockType: "file",
                  fileName: "structured.pdf",
                  mimeType: "application/pdf",
                  size: 100,
                  title: "structured.pdf",
                },
              ],
            }),
          ],
        })}
        groupId="grp_1"
        workspaceId="wsp_1"
      />
    );

    expect(await screen.findByText("请看这些文件")).toBeInTheDocument();
    expect(screen.getByTestId("chat-attachment-pill-msg_file-0")).toHaveTextContent(
      "structured.pdf"
    );
    expect(screen.getByTestId("chat-attachment-pill-msg_file-1")).toHaveTextContent(
      "text-block.txt"
    );
    expect(screen.getAllByText("structured.pdf")).toHaveLength(1);
  });

  describe("label proposal cards in a long Home transcript", () => {
    const TURNS = 30;
    /** Eleven days before the first loaded message, in Unix seconds as the server sends it. */
    const BEFORE_HISTORY = DATED_TURNS_START / 1000 - 1_000_000;

    /**
     * A live Home of `turns` rounds whose catalog holds `proposals`. With
     * `startsWithReply`, the loaded history begins at the first round's reply.
     */
    function renderHome(
      proposals: Pick<TaskLabelProposal, "created_at" | "status">[],
      turns = TURNS,
      { startsWithReply = false } = {}
    ) {
      const filedBefore = proposals.map((proposal, index) =>
        labelProposal(`prp_${index}`, proposal)
      );
      // What the server answers a catalog read with.
      let served = filedBefore;
      const labels = labelsCore({
        answer: (name) =>
          name === "taskLabels.refresh"
            ? labelCatalog({ proposals: served })
            : undefined,
        catalog: labelCatalog({ proposals: filedBefore }),
      });
      const actions = createActions();
      let setTurnCount: ((count: number) => void) | undefined;
      function Home() {
        const [count, setCount] = useState(turns);
        setTurnCount = setCount;
        const homeState = useMemo(
          () =>
            state({
              messages: startsWithReply
                ? datedTurns(count).slice(1)
                : datedTurns(count),
            }),
          [count]
        );
        return (
          <ConversationViewWithDraft
            actions={actions}
            groupId="grp_1"
            live
            state={homeState}
            workspaceId="wsp_1"
          />
        );
      }
      const rendered = renderConversation(<Home />, labels.wrap);
      return {
        hiddenOlderTurns: () =>
          rendered.container
            .querySelector(".comma-chat-thread")
            ?.getAttribute("data-comma-hidden-older-count"),
        /**
         * The transcript grows to `count` rounds. The new replies filed `filed`,
         * which only a fresh read of the catalog brings.
         */
        showTurns: (count: number, filed: TaskLabelProposal[] = []) => {
          if (!setTurnCount) throw new Error("Home did not render.");
          const grow = setTurnCount;
          served = [...filedBefore, ...filed];
          act(() => grow(count));
        },
      };
    }
    const initialHiddenTurns = String(TURNS - CONVERSATION_TURN_WINDOW.initialTurns);
    /** A decision the reply after the first `TURNS` rounds files. */
    const filedByNextReply = labelProposal("prp_next", {
      created_at: (DATED_TURNS_START + TURNS * 60_000 + 21_000) / 1000,
      status: "pending",
    });

    it("keeps the initial turn window when an approved card belongs to the first reply", async () => {
      const home = renderHome([
        { created_at: DATED_TURNS_START / 1000 + 21, status: "approved" },
      ]);
      await flush();

      expect(home.hiddenOlderTurns()).toBe(initialHiddenTurns);
      expect(screen.queryByTestId("chat-label-proposals")).toBeNull();
    });

    it("asks for a decision filed before the loaded history at the newest turn, without mounting history", async () => {
      const home = renderHome([{ created_at: BEFORE_HISTORY, status: "pending" }]);
      await flush();

      expect(home.hiddenOlderTurns()).toBe(initialHiddenTurns);
      expect(screen.getByTestId("chat-latest-turn")).toContainElement(
        screen.getByTestId("chat-label-proposals-create")
      );
    });

    it("asks for a decision filed before a history that starts with a reply at the newest turn", async () => {
      const home = renderHome(
        [{ created_at: BEFORE_HISTORY, status: "pending" }],
        TURNS,
        {
          startsWithReply: true,
        }
      );
      await flush();

      // Not beside the reply that heads the page: anchored there, the decision
      // would hold every loaded turn mounted.
      expect(home.hiddenOlderTurns()).toBe(initialHiddenTurns);
      expect(screen.getByTestId("chat-latest-turn")).toContainElement(
        screen.getByTestId("chat-label-proposals-create")
      );
    });

    it.each([TURNS, 2])(
      "shows no settled card filed before the loaded history in %i turns",
      async (turns) => {
        const home = renderHome(
          [{ created_at: BEFORE_HISTORY, status: "approved" }],
          turns
        );
        await flush();

        // Not beside the oldest loaded reply, which did not file it, nor at the newest turn.
        expect(home.hiddenOlderTurns()).toBe(
          String(Math.max(0, turns - CONVERSATION_TURN_WINDOW.initialTurns))
        );
        expect(screen.queryByTestId("chat-label-proposals")).toBeNull();
      }
    );

    it("shows the decision a new reply files while the latest card waits above the window", async () => {
      const home = renderHome([
        { created_at: DATED_TURNS_START / 1000 + 21, status: "approved" },
      ]);
      await flush();
      expect(screen.queryByTestId("chat-label-proposals")).toBeNull();

      home.showTurns(TURNS + 1, [filedByNextReply]);
      await flush();

      expect(screen.getByTestId("chat-latest-turn")).toContainElement(
        screen.getByTestId("chat-label-proposal-prp_next")
      );
    });

    it("asks for room for a new round's decision, not for an older one waiting on the tail", async () => {
      const asked: Element[] = [];
      stubProperty(HTMLElement.prototype, "scrollIntoView", {
        value(this: HTMLElement) {
          if (this.matches('[data-testid="chat-label-proposals"]')) asked.push(this);
        },
      });
      const home = renderHome([{ created_at: BEFORE_HISTORY, status: "pending" }]);
      await flush();
      await advance(250);
      const waiting = screen.getByTestId("chat-label-proposal-prp_0");

      home.showTurns(TURNS + 1, [filedByNextReply]);
      await flush();
      await advance(250);

      const next = screen.getByTestId("chat-label-proposal-prp_next");
      expect(next.closest('[data-testid="chat-label-proposals"]')).not.toContainElement(
        waiting
      );
      expect(asked.at(-1)).toContainElement(next);
    });
  });
});

describe("ConversationThread", () => {
  afterEach(() => {
    vi.restoreAllMocks();
    vi.unstubAllGlobals();
  });

  it("shows a real local-image thumbnail in the Composer and releases it when removed", async () => {
    const localFileRef = `lfi1_${"d".repeat(43)}`;
    const release = vi.fn();
    const previewLocalFile = vi.fn(async () => ({
      release,
      url: "blob:draft-image-preview",
    }));
    const draftAttachment = {
      error: undefined,
      id: localFileRef,
      isImage: true,
      name: "draft-photo.png",
      path: undefined,
      size: 456,
      status: "uploaded" as const,
    };
    const actions = {
      ...createActions(),
      previewLocalFile,
    };
    const rendered = renderStatefulConversation(
      state({ draftAttachments: [draftAttachment] }),
      actions
    );

    const thumbnail = await screen.findByRole("img", { name: "draft-photo.png" });
    await waitFor(() =>
      expect(thumbnail).toHaveAttribute("src", "blob:draft-image-preview")
    );
    expect(previewLocalFile).toHaveBeenCalledWith(
      localFileRef,
      expect.any(AbortSignal)
    );
    expect(release).not.toHaveBeenCalled();

    act(() => rendered.setState(state({ draftAttachments: [] })));
    await waitFor(() => expect(release).toHaveBeenCalledOnce());
    expect(screen.queryByRole("img", { name: "draft-photo.png" })).toBeNull();
  });

  it("shows an uploaded workspace-image thumbnail in the Composer", async () => {
    const workspacePath = `/uploads/${"B".repeat(22)}-draft-photo.png`;
    const previewLocalFile = vi.fn(async () => ({
      release: vi.fn(),
      url: "blob:uploaded-draft-image-preview",
    }));
    renderStatefulConversation(
      state({
        draftAttachments: [
          {
            error: undefined,
            id: "native-uploaded-image",
            isImage: true,
            name: "draft-photo.png",
            path: workspacePath,
            size: 456,
            status: "uploaded",
          },
        ],
      }),
      { ...createActions(), previewLocalFile }
    );

    expect(await screen.findByRole("img", { name: "draft-photo.png" })).toHaveAttribute(
      "src",
      "blob:uploaded-draft-image-preview"
    );
    expect(previewLocalFile).toHaveBeenCalledWith(
      workspacePath,
      expect.any(AbortSignal)
    );
  });

  it("releases a Composer preview that resolves after its attachment unmounts", async () => {
    const localFileRef = `lfi1_${"l".repeat(43)}`;
    const release = vi.fn();
    let resolvePreview:
      | ((preview: { release(): void; url: string }) => void)
      | undefined;
    let previewSignal: AbortSignal | undefined;
    const previewLocalFile = vi.fn(
      (_previewRef: ChatImagePreviewRef, signal?: AbortSignal) => {
        previewSignal = signal;
        return new Promise<{ release(): void; url: string }>((resolve) => {
          resolvePreview = resolve;
        });
      }
    );
    const rendered = render(
      <Composer
        draftSource={fixedDraftSource("")}
        draftAttachments={[
          {
            error: undefined,
            id: localFileRef,
            isImage: true,
            name: "late-photo.png",
            path: undefined,
            size: 456,
            status: "uploaded",
          },
        ]}
        onDraftChange={() => {}}
        onPreviewLocalFile={previewLocalFile}
        onSend={() => {}}
        submitDisabled={false}
      />
    );

    await waitFor(() =>
      expect(previewLocalFile).toHaveBeenCalledWith(
        localFileRef,
        expect.any(AbortSignal)
      )
    );
    rendered.unmount();
    expect(previewSignal?.aborted).toBe(true);
    await act(async () => {
      resolvePreview?.({ release, url: "blob:late-draft-preview" });
      await Promise.resolve();
    });
    expect(release).toHaveBeenCalledOnce();
  });

  it("keeps the image attachment shape when a Composer preview is unavailable", async () => {
    const localFileRef = `lfi1_${"u".repeat(43)}`;
    render(
      <Composer
        draftSource={fixedDraftSource("")}
        draftAttachments={[
          {
            error: undefined,
            id: localFileRef,
            isImage: true,
            name: "unavailable-photo.png",
            path: undefined,
            size: 456,
            status: "uploaded",
          },
        ]}
        onDraftChange={() => {}}
        onPreviewLocalFile={async () => undefined}
        onSend={() => {}}
        submitDisabled={false}
      />
    );

    // Still an image tile, showing the image glyph rather than a stand-in
    // picture, and never demoted to a file chip.
    const tile = await screen.findByTestId("image-attachment");
    await waitFor(() =>
      expect(tile.querySelector('[data-state="ready"]')).not.toBeNull()
    );
    expect(tile.querySelector('[data-slot="image-attachment-glyph"]')).not.toBeNull();
    expect(screen.queryByRole("img", { name: "unavailable-photo.png" })).toBeNull();
    expect(document.querySelector('[data-slot="file-attachment"]')).toBeNull();
  });

  it("hands a Composer preview to the newly sent visible message before retirement", async () => {
    installIntersectionObserverHarness();
    const originalGetBoundingClientRect = Element.prototype.getBoundingClientRect;
    const geometry = vi
      .spyOn(Element.prototype, "getBoundingClientRect")
      .mockImplementation(function (this: Element) {
        if (this.getAttribute("data-slot") === "scroll-area-viewport") {
          return sizedElementRect(0, 480);
        }
        if (this.classList.contains("comma-chat-attachments")) {
          return sizedElementRect(120, 100);
        }
        return originalGetBoundingClientRect.call(this);
      });
    const localFileRef = `lfi1_${"h".repeat(43)}`;
    const load = vi.fn(async () => Uint8Array.of(1, 2, 3));
    const createObjectURL = vi
      .spyOn(URL, "createObjectURL")
      .mockReturnValue("blob:composer-to-message-handoff");
    const revokeObjectURL = vi
      .spyOn(URL, "revokeObjectURL")
      .mockImplementation(() => {});
    const cache = new LocalFilePreviewCache({ load });
    const actions = {
      ...createActions(),
      previewLocalFile: (ref: ChatImagePreviewRef, signal?: AbortSignal) =>
        cache.acquire(ref, signal),
    };
    const draftAttachment = {
      error: undefined,
      id: localFileRef,
      isImage: true,
      name: "handoff-photo.png",
      path: undefined,
      size: 456,
      status: "uploaded" as const,
    };
    const rendered = renderStatefulConversation(
      state({ draftAttachments: [draftAttachment] }),
      actions
    );

    expect(
      await screen.findByRole("img", { name: "handoff-photo.png" })
    ).toHaveAttribute("src", "blob:composer-to-message-handoff");

    act(() => {
      rendered.setState(
        state({
          draftAttachments: [],
          messages: [
            message("msg_handoff_image", "user", "", {
              attachments: [
                {
                  blockType: "image",
                  fileName: "handoff-photo.png",
                  localFileRef,
                  mimeType: "image/png",
                  size: 456,
                  title: undefined,
                },
              ],
            }),
          ],
        })
      );
    });

    await waitForNamedImageSrc("handoff-photo.png", "blob:composer-to-message-handoff");
    expect(load).toHaveBeenCalledOnce();
    expect(createObjectURL).toHaveBeenCalledOnce();
    expect(revokeObjectURL).not.toHaveBeenCalled();

    rendered.unmount();
    await act(async () => Promise.resolve());
    expect(revokeObjectURL).toHaveBeenCalledOnce();
    cache.dispose();
    geometry.mockRestore();
    createObjectURL.mockRestore();
    revokeObjectURL.mockRestore();
  });

  it.each([1, 3])(
    "renders %i sent local images through the existing flat image-group layout",
    async (count) => {
      const attachments = Array.from({ length: count }, (_, index) =>
        localImageAttachment(index)
      );
      const previewLocalFile = vi.fn(async (localFileRef: ChatImagePreviewRef) => ({
        release: vi.fn(),
        url: `blob:sent-${localFileRef}`,
      }));
      const rendered = render(
        <ConversationThread
          messages={[message(`msg_${count}_images`, "user", "", { attachments })]}
          onDiscard={() => {}}
          onPreviewLocalFile={previewLocalFile}
          onRetry={() => {}}
          groupId="grp_1"
          workspaceId="wsp_1"
        />
      );

      const group = await waitFor(() => {
        const element = rendered.container.querySelector<HTMLElement>(
          ".chat-panel-image-group"
        );
        expect(element).not.toBeNull();
        return element!;
      });
      expect(group.querySelectorAll(".chat-panel-image-group-card")).toHaveLength(
        count
      );
      expect(group.querySelector("[data-stack-pos]")).toBeNull();
      expect(group.querySelector("[data-expanded='true']")).not.toBeNull();
      for (const attachment of attachments) {
        await waitForNamedImageSrc(
          attachment.fileName!,
          `blob:sent-${attachment.localFileRef}`
        );
        expect(previewLocalFile).toHaveBeenCalledWith(
          attachment.localFileRef,
          expect.any(AbortSignal)
        );
      }
    }
  );

  it("renders a sent uploaded image through the image-group layout", async () => {
    const workspacePath = `/uploads/${"A".repeat(22)}-opaque-photo.png`;
    const previewLocalFile = vi.fn(async () => ({
      release: vi.fn(),
      url: "blob:uploaded-image-preview",
    }));
    const text = composeMessageWithAttachments("请看图片", [
      { name: "photo.png", path: workspacePath },
    ]);
    const rendered = render(
      <ConversationThread
        messages={[message("msg_uploaded_image", "user", text)]}
        onDiscard={() => {}}
        onPreviewLocalFile={previewLocalFile}
        onRetry={() => {}}
        groupId="grp_1"
        workspaceId="wsp_1"
      />
    );

    await waitForNamedImageSrc("photo.png", "blob:uploaded-image-preview");
    expect(previewLocalFile).toHaveBeenCalledWith(
      workspacePath,
      expect.any(AbortSignal)
    );
    expect(
      rendered.container.querySelector(
        '[data-testid="chat-attachment-pill-msg_uploaded_image-0"]'
      )
    ).toBeNull();
    expect(
      rendered.container.querySelector(
        '[data-testid="chat-attachment-image-msg_uploaded_image-0"]'
      )
    ).toBeNull();
  });

  it("renders an Agent image by resolving the blob reference selected by the client", async () => {
    const blobRef = {
      hash: "b".repeat(64),
      kind: "blob" as const,
      size: 4,
      uuid: "a".repeat(32),
    };
    const previewLocalFile = vi.fn(async () => ({
      release: vi.fn(),
      url: "blob:agent-image-preview",
    }));

    render(
      <ConversationThread
        messages={[
          message("msg_agent_image", "assistant", "", {
            attachments: [
              {
                agentId: "agt1_image_author",
                blockType: "image",
                blobRef,
                fileName: "capture.png",
                mimeType: "image/png",
                size: 4,
                title: undefined,
                workspacePath: "/artifacts/capture.png",
              },
            ],
          }),
        ]}
        onDiscard={() => {}}
        onPreviewLocalFile={previewLocalFile}
        onRetry={() => {}}
        groupId="grp_1"
        workspaceId="wsp_1"
      />
    );

    await waitForNamedImageSrc("capture.png", "blob:agent-image-preview");
    expect(previewLocalFile).toHaveBeenCalledWith(
      {
        agentId: "agt1_image_author",
        blobRef,
        fileName: "capture.png",
        kind: "agent-blob",
        mediaType: "image/png",
      },
      expect.any(AbortSignal)
    );
  });

  it("uses the attached-files workspace path when the canonical image has none", async () => {
    const workspacePath = `/uploads/${"C".repeat(22)}-canonical-photo.png`;
    const previewLocalFile = vi.fn(async () => ({
      release: vi.fn(),
      url: "blob:canonical-workspace-preview",
    }));
    const text = composeMessageWithAttachments("请看图片", [
      { name: "photo.png", path: workspacePath },
    ]);
    render(
      <ConversationThread
        messages={[
          message("msg_canonical_image_path", "user", text, {
            attachments: [
              {
                blockType: "image",
                fileName: "photo.png",
                mimeType: "image/png",
                size: 456,
                title: "photo.png",
              },
            ],
          }),
        ]}
        onDiscard={() => {}}
        onPreviewLocalFile={previewLocalFile}
        onRetry={() => {}}
        groupId="grp_1"
        workspaceId="wsp_1"
      />
    );

    await waitForNamedImageSrc("photo.png", "blob:canonical-workspace-preview");
    expect(previewLocalFile).toHaveBeenCalledWith(
      workspacePath,
      expect.any(AbortSignal)
    );
  });

  it("keeps an uploaded image beside a canonical local file after send and reload", async () => {
    const workspacePath = `/uploads/${"B".repeat(22)}-remote-photo.png`;
    const localFileRef = `lfi1_${"m".repeat(43)}`;
    const previewLocalFile = vi.fn(async () => ({
      release: vi.fn(),
      url: "blob:mixed-upload-preview",
    }));
    const mixedMessage = () =>
      message(
        "msg_mixed_upload_local",
        "user",
        composeMessageWithAttachments("", [
          { name: "remote-photo.png", path: workspacePath },
        ]),
        {
          attachments: [
            {
              blockType: "file",
              fileName: "local-notes.txt",
              localFileRef,
              mimeType: "text/plain",
              size: 321,
              title: "local-notes.txt",
            },
          ],
        }
      );
    const rendered = render(
      <ConversationThread
        messages={[mixedMessage()]}
        onDiscard={() => {}}
        onPreviewLocalFile={previewLocalFile}
        onRetry={() => {}}
        groupId="grp_1"
        workspaceId="wsp_1"
      />
    );

    const expectMixedAttachments = async () => {
      await waitForNamedImageSrc("remote-photo.png", "blob:mixed-upload-preview");
      expect(
        within(rendered.container).getByTestId(
          "chat-attachment-pill-msg_mixed_upload_local-0"
        )
      ).toHaveTextContent("local-notes.txt");
    };

    await expectMixedAttachments();
    expect(previewLocalFile).toHaveBeenCalledWith(
      workspacePath,
      expect.any(AbortSignal)
    );

    rendered.rerender(
      <ConversationThread
        messages={[]}
        onDiscard={() => {}}
        onPreviewLocalFile={previewLocalFile}
        onRetry={() => {}}
        groupId="grp_1"
        workspaceId="wsp_1"
      />
    );
    rendered.rerender(
      <ConversationThread
        messages={[mixedMessage()]}
        onDiscard={() => {}}
        onPreviewLocalFile={previewLocalFile}
        onRetry={() => {}}
        groupId="grp_1"
        workspaceId="wsp_1"
      />
    );

    await expectMixedAttachments();
    expect(previewLocalFile).toHaveBeenCalledTimes(2);
  });

  it("renders four sent local images through the existing collapsed image-group deck", async () => {
    const attachments = Array.from({ length: 4 }, (_, index) =>
      localImageAttachment(index)
    );
    const previewLocalFile = vi.fn(async (localFileRef: ChatImagePreviewRef) => ({
      release: vi.fn(),
      url: `blob:stack-${localFileRef}`,
    }));
    const rendered = render(
      <ConversationThread
        messages={[message("msg_4_images", "user", "", { attachments })]}
        onDiscard={() => {}}
        onPreviewLocalFile={previewLocalFile}
        onRetry={() => {}}
        groupId="grp_1"
        workspaceId="wsp_1"
      />
    );

    const toggle = await screen.findByRole("button", { name: "4 Images" });
    expect(toggle).toHaveAttribute("aria-expanded", "false");
    const group = rendered.container.querySelector(".chat-panel-image-group");
    expect(group).not.toBeNull();
    const cards = group!.querySelectorAll<HTMLElement>(".chat-panel-image-group-card");
    expect(cards).toHaveLength(4);
    expect([...cards].filter((card) => card.dataset.stackPos === "0")).toHaveLength(1);
    await waitFor(() => expect(previewLocalFile).toHaveBeenCalledTimes(4));
  });

  it("keeps more than three sent images in the stacked image-group before previews resolve", async () => {
    const attachments = Array.from({ length: 5 }, (_, index) =>
      localImageAttachment(index)
    );
    const rendered = render(
      <ConversationThread
        messages={[message("msg_5_placeholder_images", "user", "", { attachments })]}
        onDiscard={() => {}}
        onRetry={() => {}}
        groupId="grp_1"
        workspaceId="wsp_1"
      />
    );

    await waitFor(() =>
      expect(
        rendered.container.querySelector(".chat-panel-image-group-toggle-text")
      ).toHaveTextContent("5")
    );
    const group = rendered.container.querySelector(".chat-panel-image-group");
    expect(group).not.toBeNull();
    expect(group).toHaveAttribute("data-comma-image-group-placeholder");
    expect(group!.querySelectorAll(".chat-panel-image-group-card")).toHaveLength(1);
    expect(
      screen.queryByTestId("chat-attachment-image-msg_5_placeholder_images-0")
    ).toBeNull();
  });

  it("reveals ready images progressively inside one full-count group as previews settle", async () => {
    const attachments = Array.from({ length: 3 }, (_, index) =>
      localImageAttachment(index)
    );
    const resolvers = new Map<
      string,
      (preview: { release(): void; url: string }) => void
    >();
    const previewLocalFile = vi.fn(
      (previewRef: ChatImagePreviewRef) =>
        new Promise<{ release(): void; url: string }>((resolve) => {
          resolvers.set(previewRef as string, resolve);
        })
    );
    const rendered = render(
      <ConversationThread
        messages={[message("msg_settling_images", "user", "", { attachments })]}
        onDiscard={() => {}}
        onPreviewLocalFile={previewLocalFile}
        onRetry={() => {}}
        groupId="grp_1"
        workspaceId="wsp_1"
      />
    );
    const placeholder = () =>
      rendered.container.querySelector("[data-comma-image-group-placeholder]");
    const groups = () => rendered.container.querySelectorAll(".chat-panel-image-group");

    await waitFor(() => expect(previewLocalFile).toHaveBeenCalledTimes(3));
    expect(groups()).toHaveLength(1);
    expect(
      placeholder()!.querySelectorAll(".chat-panel-image-group-card")
    ).toHaveLength(3);

    // The first preview landing alone reveals progressively inside the single
    // three-card group with loading slots for the remaining two previews.
    await act(async () => {
      resolvers.get(attachments[0]!.localFileRef!)!({
        release: vi.fn(),
        url: "blob:settling-1",
      });
      await Promise.resolve();
    });
    expect(groups()).toHaveLength(1);
    expect(placeholder()).toBeNull();
    expect(groups()[0]!.querySelectorAll(".chat-panel-image-group-card")).toHaveLength(
      3
    );
    expect(groups()[0]!.querySelectorAll("[data-loading='true']")).toHaveLength(2);
    expect(
      screen.getByRole("img", { name: attachments[0]!.fileName! })
    ).toHaveAttribute("src", "blob:settling-1");

    await act(async () => {
      resolvers.get(attachments[1]!.localFileRef!)!({
        release: vi.fn(),
        url: "blob:settling-2",
      });
      resolvers.get(attachments[2]!.localFileRef!)!({
        release: vi.fn(),
        url: "blob:settling-3",
      });
      await Promise.resolve();
    });
    await waitForNamedImageSrc(attachments[2]!.fileName!, "blob:settling-3");
    expect(placeholder()).toBeNull();
    expect(groups()).toHaveLength(1);
    expect(groups()[0]!.querySelectorAll(".chat-panel-image-group-card")).toHaveLength(
      3
    );
    expect(groups()[0]!.querySelectorAll("[data-loading='true']")).toHaveLength(0);
  });

  it("keeps the deck's reserved geometry when one preview fails before the others settle", async () => {
    const observer = installIntersectionObserverHarness();
    const attachments = Array.from({ length: 4 }, (_, index) =>
      localImageAttachment(index)
    );
    const resolvers = new Map<
      string,
      (preview: { release(): void; url: string } | undefined) => void
    >();
    const previewLocalFile = vi.fn(
      (previewRef: ChatImagePreviewRef) =>
        new Promise<{ release(): void; url: string } | undefined>((resolve) => {
          resolvers.set(previewRef as string, resolve);
        })
    );
    const rendered = render(
      <ConversationThread
        messages={[message("msg_early_failure", "user", "", { attachments })]}
        onDiscard={() => {}}
        onPreviewLocalFile={previewLocalFile}
        onRetry={() => {}}
        groupId="grp_1"
        workspaceId="wsp_1"
      />
    );
    const observed = observer.firstObserved();
    const placeholder = () =>
      rendered.container.querySelector("[data-comma-image-group-placeholder]");
    const settle = async (index: number, url: string | undefined) => {
      await act(async () => {
        resolvers.get(attachments[index]!.localFileRef!)!(
          url ? { release: vi.fn(), url } : undefined
        );
        await Promise.resolve();
      });
    };

    observer.notify("inner", observed, true);
    await waitFor(() => expect(previewLocalFile).toHaveBeenCalledTimes(4));

    // The second image fails first. The placeholder must stay the four-image
    // collapsed deck it started as, with no fallback card yet.
    await settle(1, undefined);
    expect(placeholder()).not.toBeNull();
    expect(
      placeholder()!.querySelector(".chat-panel-image-group-toggle-text")
    ).toHaveTextContent("4");
    expect(placeholder()!.querySelector("[data-expanded]")).toHaveAttribute(
      "data-expanded",
      "false"
    );
    expect(screen.queryByTestId("chat-attachment-file-msg_early_failure-1")).toBeNull();

    await settle(0, "blob:early-1");
    await settle(2, "blob:early-3");
    expect(placeholder()).toBeNull();
    expect(
      rendered.container.querySelectorAll(".chat-panel-image-group-card")
    ).toHaveLength(3);
    expect(rendered.container.querySelectorAll("[data-loading='true']")).toHaveLength(
      1
    );
    expect(
      screen.getByRole("img", { name: attachments[0]!.fileName! })
    ).toHaveAttribute("src", "blob:early-1");
    expect(
      screen.getByRole("img", { name: attachments[2]!.fileName! })
    ).toHaveAttribute("src", "blob:early-3");
    expect(screen.queryByTestId("chat-attachment-file-msg_early_failure-1")).toBeNull();

    // The last preview settles: all three images and the fallback card are shown.
    await settle(3, "blob:early-4");
    await waitForNamedImageSrc(attachments[3]!.fileName!, "blob:early-4");
    expect(placeholder()).toBeNull();
    expect(
      rendered.container.querySelectorAll(".chat-panel-image-group-card")
    ).toHaveLength(3);
    expect(rendered.container.querySelectorAll("[data-loading='true']")).toHaveLength(
      0
    );
    expect(
      screen.getByTestId("chat-attachment-file-msg_early_failure-1")
    ).toBeInTheDocument();

    // Scrolling keeps both the revealed images and the terminal fallback.
    observer.notify("outer", observed, false);
    expect(placeholder()).toBeNull();
    expect(
      rendered.container.querySelectorAll(".chat-panel-image-group-card")
    ).toHaveLength(3);
    expect(
      screen.getByTestId("chat-attachment-file-msg_early_failure-1")
    ).toBeInTheDocument();

    observer.notify("inner", observed, true);
    expect(previewLocalFile).toHaveBeenCalledTimes(4);
  });

  it("reveals ready images progressively and falls back once a stalled preview outlives the settle deadline", async () => {
    const attachments = Array.from({ length: 3 }, (_, index) =>
      localImageAttachment(index)
    );
    const resolvers = new Map<
      string,
      (preview: { release(): void; url: string } | undefined) => void
    >();
    const previewLocalFile = vi.fn(
      (previewRef: ChatImagePreviewRef) =>
        new Promise<{ release(): void; url: string } | undefined>((resolve) => {
          resolvers.set(previewRef as string, resolve);
        })
    );
    const rendered = render(
      <ConversationThread
        messages={[message("msg_stalled_preview", "user", "", { attachments })]}
        onDiscard={() => {}}
        onPreviewLocalFile={previewLocalFile}
        onRetry={() => {}}
        groupId="grp_1"
        workspaceId="wsp_1"
      />
    );
    const placeholder = () =>
      rendered.container.querySelector("[data-comma-image-group-placeholder]");

    await act(async () => {
      await vi.advanceTimersByTimeAsync(0);
    });
    expect(previewLocalFile).toHaveBeenCalledTimes(3);
    await act(async () => {
      resolvers.get(attachments[0]!.localFileRef!)!({
        release: vi.fn(),
        url: "blob:stall-1",
      });
      resolvers.get(attachments[2]!.localFileRef!)!({
        release: vi.fn(),
        url: "blob:stall-3",
      });
      await vi.advanceTimersByTimeAsync(0);
    });

    // The middle preview never answers. Just short of the deadline the ready
    // images are already visible beside one loading slot, with no fallback yet.
    await act(async () => {
      await vi.advanceTimersByTimeAsync(19_999);
    });
    expect(placeholder()).toBeNull();
    expect(
      rendered.container.querySelectorAll(".chat-panel-image-group-card")
    ).toHaveLength(3);
    expect(rendered.container.querySelectorAll("[data-loading='true']")).toHaveLength(
      1
    );
    expect(
      screen.getByRole("img", { name: attachments[0]!.fileName! })
    ).toHaveAttribute("src", "blob:stall-1");
    expect(
      screen.getByRole("img", { name: attachments[2]!.fileName! })
    ).toHaveAttribute("src", "blob:stall-3");
    expect(
      screen.queryByTestId("chat-attachment-file-msg_stalled_preview-1")
    ).toBeNull();

    await act(async () => {
      await vi.advanceTimersByTimeAsync(1);
    });
    expect(placeholder()).toBeNull();
    expect(
      rendered.container.querySelectorAll(".chat-panel-image-group-card")
    ).toHaveLength(2);
    expect(rendered.container.querySelectorAll("[data-loading='true']")).toHaveLength(
      0
    );
    expect(
      screen.getByRole("img", { name: attachments[0]!.fileName! })
    ).toHaveAttribute("src", "blob:stall-1");
    expect(
      screen.getByRole("img", { name: attachments[2]!.fileName! })
    ).toHaveAttribute("src", "blob:stall-3");
    expect(
      screen.getByTestId("chat-attachment-file-msg_stalled_preview-1")
    ).toBeInTheDocument();
    expect(previewLocalFile).toHaveBeenCalledTimes(3);
  });

  it("brings a re-entering deck back in the layout the reader left it in", async () => {
    const observer = installIntersectionObserverHarness();
    const attachments = Array.from({ length: 4 }, (_, index) =>
      localImageAttachment(index)
    );
    let visit = 1;
    const previewLocalFile = vi.fn(async (previewRef: ChatImagePreviewRef) => ({
      release: vi.fn(),
      url: `blob:deck-visit-${visit}-${previewRef}`,
    }));
    const rendered = render(
      <ConversationThread
        messages={[message("msg_reentering_deck", "user", "", { attachments })]}
        onDiscard={() => {}}
        onPreviewLocalFile={previewLocalFile}
        onRetry={() => {}}
        groupId="grp_1"
        workspaceId="wsp_1"
      />
    );
    const observed = observer.firstObserved();
    const placeholder = () =>
      rendered.container.querySelector("[data-comma-image-group-placeholder]");

    observer.notify("inner", observed, true);
    await waitForNamedImageSrc(
      attachments[0]!.fileName!,
      `blob:deck-visit-1-${attachments[0]!.localFileRef}`
    );
    const toggle = screen.getByRole("button", { name: "4 Images" });
    expect(toggle).toHaveAttribute("aria-expanded", "false");
    fireEvent.click(toggle);
    expect(screen.getByRole("button", { name: "Hide" })).toHaveAttribute(
      "aria-expanded",
      "true"
    );

    // Keep the same expanded deck and sources across viewport re-entry.
    observer.notify("outer", observed, false);
    expect(placeholder()).toBeNull();
    expect(
      rendered.container.querySelector(".chat-panel-image-group-cards")
    ).toHaveAttribute("data-expanded", "true");
    expect(
      rendered.container.querySelectorAll(".chat-panel-image-group-card")
    ).toHaveLength(4);

    visit = 2;
    observer.notify("inner", observed, true);
    await waitForNamedImageSrc(
      attachments[3]!.fileName!,
      `blob:deck-visit-1-${attachments[3]!.localFileRef}`
    );
    expect(placeholder()).toBeNull();
    expect(screen.getByRole("button", { name: "Hide" })).toHaveAttribute(
      "aria-expanded",
      "true"
    );
  });

  it("does not start image preview loads while the thread is still pinned from the top", async () => {
    const observer = installIntersectionObserverHarness();
    const originalGetBoundingClientRect = Element.prototype.getBoundingClientRect;
    const geometry = vi
      .spyOn(Element.prototype, "getBoundingClientRect")
      .mockImplementation(function (this: Element) {
        if (this.getAttribute("data-slot") === "scroll-area-viewport") {
          return sizedElementRect(0, 480);
        }
        if (this.classList.contains("comma-chat-attachments")) {
          return sizedElementRect(24, 100);
        }
        return originalGetBoundingClientRect.call(this);
      });
    const scrollHeight = vi
      .spyOn(HTMLElement.prototype, "scrollHeight", "get")
      .mockImplementation(function (this: HTMLElement) {
        return this.getAttribute("data-slot") === "scroll-area-viewport" ? 2400 : 0;
      });
    const clientHeight = vi
      .spyOn(HTMLElement.prototype, "clientHeight", "get")
      .mockImplementation(function (this: HTMLElement) {
        return this.getAttribute("data-slot") === "scroll-area-viewport" ? 480 : 0;
      });
    const scrollTop = vi
      .spyOn(HTMLElement.prototype, "scrollTop", "get")
      .mockReturnValue(0);
    const attachment = localImageAttachment(0);
    const previewLocalFile = vi.fn(async () => ({
      release: vi.fn(),
      url: "blob:should-wait-for-bottom-pin",
    }));

    try {
      const rendered = render(
        <ConversationThread
          messages={[
            message("msg_top_pin_image", "user", "", { attachments: [attachment] }),
            message("msg_latest_text", "user", "latest turn"),
          ]}
          onDiscard={() => {}}
          onPreviewLocalFile={previewLocalFile}
          onRetry={() => {}}
          groupId="grp_1"
          workspaceId="wsp_1"
        />
      );

      expect(observer.firstObserved()).toBeTruthy();
      expect(previewLocalFile).not.toHaveBeenCalled();
      expect(
        rendered.container.querySelector("[data-comma-image-group-placeholder]")
      ).not.toBeNull();

      scrollTop.mockReturnValue(1920);
      observer.notify("inner", observer.firstObserved(), true);
      await waitForNamedImageSrc(
        attachment.fileName!,
        "blob:should-wait-for-bottom-pin"
      );
    } finally {
      geometry.mockRestore();
      scrollHeight.mockRestore();
      clientHeight.mockRestore();
      scrollTop.mockRestore();
    }
  });

  it("loads a current-turn image when that overflowing turn is intentionally anchored at scrollTop zero", async () => {
    installIntersectionObserverHarness();
    const originalGetBoundingClientRect = Element.prototype.getBoundingClientRect;
    const geometry = vi
      .spyOn(Element.prototype, "getBoundingClientRect")
      .mockImplementation(function (this: Element) {
        if (this.getAttribute("data-slot") === "scroll-area-viewport") {
          return sizedElementRect(0, 480);
        }
        if (this.classList.contains("comma-chat-attachments")) {
          return sizedElementRect(24, 100);
        }
        return originalGetBoundingClientRect.call(this);
      });
    const scrollHeight = vi
      .spyOn(HTMLElement.prototype, "scrollHeight", "get")
      .mockImplementation(function (this: HTMLElement) {
        return this.getAttribute("data-slot") === "scroll-area-viewport" ? 2400 : 0;
      });
    const clientHeight = vi
      .spyOn(HTMLElement.prototype, "clientHeight", "get")
      .mockImplementation(function (this: HTMLElement) {
        return this.getAttribute("data-slot") === "scroll-area-viewport" ? 480 : 0;
      });
    const scrollTop = vi
      .spyOn(HTMLElement.prototype, "scrollTop", "get")
      .mockReturnValue(0);
    const attachment = localImageAttachment(0);
    const previewLocalFile = vi.fn(async () => ({
      release: vi.fn(),
      url: "blob:current-turn-at-zero",
    }));

    try {
      render(
        <ConversationThread
          messages={[
            message("msg_current_turn_image", "user", "", {
              attachments: [attachment],
            }),
          ]}
          onDiscard={() => {}}
          onPreviewLocalFile={previewLocalFile}
          onRetry={() => {}}
          groupId="grp_1"
          workspaceId="wsp_1"
        />
      );

      await waitForNamedImageSrc(attachment.fileName!, "blob:current-turn-at-zero");
      expect(previewLocalFile).toHaveBeenCalledOnce();
    } finally {
      geometry.mockRestore();
      scrollHeight.mockRestore();
      clientHeight.mockRestore();
      scrollTop.mockRestore();
    }
  });

  it("never paints a fake thumbnail for an unavailable image", async () => {
    const ready = localImageAttachment(0);
    const unavailable = localImageAttachment(1);
    const file = {
      blockType: "file" as const,
      fileName: "notes.pdf",
      mimeType: "application/pdf",
      size: 789,
      title: undefined,
    };
    const previewLocalFile = vi.fn(async (localFileRef: ChatImagePreviewRef) =>
      localFileRef === ready.localFileRef
        ? { release: vi.fn(), url: "blob:ready-local-image" }
        : undefined
    );
    const rendered = render(
      <ConversationThread
        messages={[
          message("msg_mixed_images", "user", "", {
            attachments: [ready, unavailable, file],
          }),
        ]}
        onDiscard={() => {}}
        onPreviewLocalFile={previewLocalFile}
        onRetry={() => {}}
        groupId="grp_1"
        workspaceId="wsp_1"
      />
    );

    await waitForNamedImageSrc(ready.fileName!, "blob:ready-local-image");
    await waitFor(() => {
      const groups = rendered.container.querySelectorAll(".chat-panel-image-group");
      expect(groups).toHaveLength(1);
      expect(groups[0]!.querySelectorAll(".chat-panel-image-group-card")).toHaveLength(
        1
      );
    });
    expect(screen.queryByRole("img", { name: unavailable.fileName! })).toBeNull();
    expect(screen.getByText(unavailable.fileName!)).toBeInTheDocument();
    expect(
      screen.getByTestId("chat-attachment-pill-msg_mixed_images-2")
    ).toHaveTextContent("notes.pdf");
  });

  it("keeps the same image node and lease across repeated viewport exits until unmount", async () => {
    const observer = installIntersectionObserverHarness();
    const attachment = localImageAttachment(0);
    const firstRelease = vi.fn();
    const secondRelease = vi.fn();
    const previewLocalFile = vi
      .fn<
        (
          previewRef: ChatImagePreviewRef,
          signal?: AbortSignal
        ) => Promise<{ release(): void; url: string } | undefined>
      >()
      .mockResolvedValueOnce({
        release: firstRelease,
        url: "blob:visible-in-retention-band",
      })
      .mockResolvedValueOnce({
        release: secondRelease,
        url: "blob:visible-after-band-reentry",
      });
    const rendered = render(
      <ConversationThread
        messages={[
          message("msg_hysteresis_image", "user", "", {
            attachments: [attachment],
          }),
        ]}
        onDiscard={() => {}}
        onPreviewLocalFile={previewLocalFile}
        onRetry={() => {}}
        groupId="grp_1"
        workspaceId="wsp_1"
      />
    );

    const observed = observer.firstObserved();
    observer.notify("inner", observed, true);
    await waitForNamedImageSrc(attachment.fileName!, "blob:visible-in-retention-band");

    observer.notify("inner", observed, false);
    expect(firstRelease).not.toHaveBeenCalled();
    expect(screen.getByRole("img", { name: attachment.fileName! })).toHaveAttribute(
      "src",
      "blob:visible-in-retention-band"
    );

    const image = screen.getByRole("img", { name: attachment.fileName! });
    for (let visit = 0; visit < 3; visit += 1) {
      observer.notify("outer", observed, false);
      await act(async () => {
        await Promise.resolve();
      });
      expect(previewLocalFile.mock.calls[0]?.[1]?.aborted).toBe(false);
      expect(firstRelease).not.toHaveBeenCalled();
      expect(
        rendered.container.querySelector("[data-comma-image-group-placeholder]")
      ).toBeNull();
      expect(screen.getByRole("img", { name: attachment.fileName! })).toBe(image);
      observer.notify("inner", observed, true);
      expect(screen.getByRole("img", { name: attachment.fileName! })).toBe(image);
    }
    expect(previewLocalFile).toHaveBeenCalledOnce();
    rendered.unmount();
    expect(firstRelease).toHaveBeenCalledOnce();
    expect(secondRelease).not.toHaveBeenCalled();
  });

  it("keeps image preview leases while a paused overlay hides the chat surface", async () => {
    const observer = installIntersectionObserverHarness();
    const attachment = localImageAttachment(0);
    const firstRelease = vi.fn();
    const secondRelease = vi.fn();
    const previewLocalFile = vi
      .fn<
        (
          previewRef: ChatImagePreviewRef,
          signal?: AbortSignal
        ) => Promise<{ release(): void; url: string } | undefined>
      >()
      .mockResolvedValueOnce({
        release: firstRelease,
        url: "blob:visible-before-overlay",
      })
      .mockResolvedValueOnce({
        release: secondRelease,
        url: "blob:should-not-reload-while-paused",
      });
    const thread = (
      <ConversationThread
        messages={[
          message("msg_paused_surface_image", "user", "", {
            attachments: [attachment],
          }),
        ]}
        onDiscard={() => {}}
        onPreviewLocalFile={previewLocalFile}
        onRetry={() => {}}
        groupId="grp_1"
        workspaceId="wsp_1"
      />
    );
    const rendered = render(<div>{thread}</div>);

    const observed = observer.firstObserved();
    observer.notify("inner", observed, true);
    await waitForNamedImageSrc(attachment.fileName!, "blob:visible-before-overlay");

    rendered.rerender(<div data-comma-surface-paused="true">{thread}</div>);
    observer.notify("inner", observed, false);
    observer.notify("outer", observed, false);

    expect(firstRelease).not.toHaveBeenCalled();
    expect(previewLocalFile).toHaveBeenCalledOnce();
    expect(screen.getByRole("img", { name: attachment.fileName! })).toHaveAttribute(
      "src",
      "blob:visible-before-overlay"
    );

    rendered.unmount();
    expect(firstRelease).toHaveBeenCalledOnce();
    expect(secondRelease).not.toHaveBeenCalled();
  });

  it("loads image previews after a paused surface becomes visible without a new intersection", async () => {
    installIntersectionObserverHarness();
    const originalGetBoundingClientRect = Element.prototype.getBoundingClientRect;
    const geometry = vi
      .spyOn(Element.prototype, "getBoundingClientRect")
      .mockImplementation(function (this: Element) {
        if (this.getAttribute("data-slot") === "scroll-area-viewport") {
          return sizedElementRect(0, 480);
        }
        if (this.classList.contains("comma-chat-attachments")) {
          return sizedElementRect(120, 100);
        }
        return originalGetBoundingClientRect.call(this);
      });
    const attachment = localImageAttachment(0);
    const previewLocalFile = vi.fn(async () => ({
      release: vi.fn(),
      url: "blob:after-unpause",
    }));
    const thread = (
      <ConversationThread
        messages={[
          message("msg_unpause_image", "user", "", {
            attachments: [attachment],
          }),
        ]}
        onDiscard={() => {}}
        onPreviewLocalFile={previewLocalFile}
        onRetry={() => {}}
        groupId="grp_1"
        workspaceId="wsp_1"
      />
    );
    const rendered = render(<div data-comma-surface-paused="true">{thread}</div>);
    expect(previewLocalFile).not.toHaveBeenCalled();

    act(() => {
      (rendered.container.firstElementChild as HTMLElement).removeAttribute(
        "data-comma-surface-paused"
      );
    });
    await waitFor(() =>
      expect(previewLocalFile).toHaveBeenCalledWith(
        attachment.localFileRef,
        expect.any(AbortSignal)
      )
    );
    await waitForNamedImageSrc(attachment.fileName!, "blob:after-unpause");

    rendered.unmount();
    geometry.mockRestore();
  });

  it("ignores a stale leave while the image is still inside the activation band", async () => {
    const observer = installIntersectionObserverHarness();
    const attachment = localImageAttachment(0);
    const firstRelease = vi.fn();
    const previewLocalFile = vi.fn(async () => ({
      release: firstRelease,
      url: "blob:visible-after-stale-leave",
    }));
    const rendered = render(
      <ConversationThread
        messages={[
          message("msg_stale_leave_image", "user", "", {
            attachments: [attachment],
          }),
        ]}
        onDiscard={() => {}}
        onPreviewLocalFile={previewLocalFile}
        onRetry={() => {}}
        groupId="grp_1"
        workspaceId="wsp_1"
      />
    );

    const observed = observer.firstObserved();
    const root = observed.closest("[data-slot='scroll-area-viewport']");
    expect(root).toBeInstanceOf(HTMLElement);
    vi.spyOn(observed, "getBoundingClientRect").mockReturnValue(
      domRect(0, 120, 240, 80)
    );
    vi.spyOn(root as HTMLElement, "getBoundingClientRect").mockReturnValue(
      domRect(0, 0, 720, 640)
    );

    observer.notify("inner", observed, true);
    await waitForNamedImageSrc(attachment.fileName!, "blob:visible-after-stale-leave");

    observer.notify("outer", observed, false);

    expect(firstRelease).not.toHaveBeenCalled();
    expect(previewLocalFile).toHaveBeenCalledOnce();
    expect(screen.getByRole("img", { name: attachment.fileName! })).toHaveAttribute(
      "src",
      "blob:visible-after-stale-leave"
    );

    rendered.unmount();
    expect(firstRelease).toHaveBeenCalledOnce();
  });

  it("shows an uploading image from its held bytes under a spinner, and keeps it as the upload lands", async () => {
    const observer = installIntersectionObserverHarness();
    const path = `/uploads/${"u".repeat(22)}-photo.png`;
    let resolveUploaded:
      | ((preview: { release(): void; url: string }) => void)
      | undefined;
    const heldRelease = vi.fn();
    const previewLocalFile = vi.fn((previewRef: ChatImagePreviewRef) =>
      previewRef === "draft-upload:att_1"
        ? Promise.resolve({ release: heldRelease, url: "blob:held" })
        : new Promise<{ release(): void; url: string }>((resolve) => {
            resolveUploaded = resolve;
          })
    );
    const uploading = message("msg_uploading", "user", "look", {
      attachments: [
        {
          blockType: "image",
          fileName: "photo.png",
          mimeType: undefined,
          size: 3,
          title: undefined,
          uploadingId: "att_1",
        },
      ],
    });
    const thread = (attachments: ChatMessage["attachments"]) => (
      <ConversationThread
        messages={[{ ...uploading, attachments }]}
        onDiscard={() => {}}
        onPreviewLocalFile={previewLocalFile}
        onRetry={() => {}}
        groupId="grp_1"
        workspaceId="wsp_1"
      />
    );
    const rendered = render(thread(uploading.attachments));

    observer.notify("inner", observer.firstObserved(), true);
    await waitForNamedImageSrc("photo.png", "blob:held");
    expect(screen.getByTestId("chat-image-uploading")).toBeInTheDocument();

    // Uploaded: read from the server from now on, the held image stays until that is ready.
    rendered.rerender(
      thread([
        {
          blockType: "image",
          fileName: "photo.png",
          mimeType: undefined,
          size: 3,
          title: undefined,
          workspacePath: path,
        },
      ])
    );
    await waitFor(() =>
      expect(previewLocalFile).toHaveBeenCalledWith(path, expect.anything())
    );
    expect(screen.queryByTestId("chat-image-uploading")).toBeNull();
    await waitForNamedImageSrc("photo.png", "blob:held");
    expect(heldRelease).not.toHaveBeenCalled();

    resolveUploaded!({ release: () => {}, url: "blob:uploaded" });
    await waitForNamedImageSrc("photo.png", "blob:uploaded");
    await waitFor(() => expect(heldRelease).toHaveBeenCalledOnce());
  });

  it("releases a preview that fails to decode without painting a fake image", async () => {
    const observer = installIntersectionObserverHarness();
    const attachment = localImageAttachment(0);
    const release = vi.fn();
    const previewLocalFile = vi.fn(async () => ({
      release,
      url: "blob:local-image-decode-error",
    }));
    const rendered = render(
      <ConversationThread
        messages={[
          message("msg_decode_error", "user", "", {
            attachments: [attachment],
          }),
        ]}
        onDiscard={() => {}}
        onPreviewLocalFile={previewLocalFile}
        onRetry={() => {}}
        groupId="grp_1"
        workspaceId="wsp_1"
      />
    );

    observer.notify("inner", observer.firstObserved(), true);
    await waitForNamedImageSrc(attachment.fileName!, "blob:local-image-decode-error");
    const image = screen
      .getAllByRole("img", { name: attachment.fileName! })
      .find(
        (element) => element.getAttribute("src") === "blob:local-image-decode-error"
      );
    expect(image).toBeTruthy();
    fireEvent.error(image!);

    await waitFor(() => expect(release).toHaveBeenCalledOnce());
    expect(rendered.container.querySelector(".chat-panel-image-group")).toBeNull();
    expect(screen.queryByRole("img", { name: attachment.fileName! })).toBeNull();
    expect(screen.getByText(attachment.fileName!)).toBeInTheDocument();
    expect(previewLocalFile).toHaveBeenCalledOnce();
  });

  it("releases an offscreen image load, ignores its late result, and reloads on re-entry", async () => {
    const observer = installIntersectionObserverHarness();
    const attachment = localImageAttachment(0);
    const firstRelease = vi.fn();
    const secondRelease = vi.fn();
    let resolveFirst: ((preview: { release(): void; url: string }) => void) | undefined;
    const previewLocalFile = vi
      .fn<
        (previewRef: ChatImagePreviewRef) => Promise<
          | {
              release(): void;
              url: string;
            }
          | undefined
        >
      >()
      .mockImplementationOnce(
        () =>
          new Promise((resolve) => {
            resolveFirst = resolve;
          })
      )
      .mockResolvedValueOnce({
        release: secondRelease,
        url: "blob:visible-after-reentry",
      });
    const rendered = render(
      <ConversationThread
        messages={[
          message("msg_visibility_image", "user", "", {
            attachments: [attachment],
          }),
        ]}
        onDiscard={() => {}}
        onPreviewLocalFile={previewLocalFile}
        onRetry={() => {}}
        groupId="grp_1"
        workspaceId="wsp_1"
      />
    );

    expect(previewLocalFile).not.toHaveBeenCalled();
    const observed = observer.firstObserved();
    observer.notify("inner", observed, true);
    await waitFor(() =>
      expect(previewLocalFile).toHaveBeenCalledWith(
        attachment.localFileRef,
        expect.any(AbortSignal)
      )
    );

    observer.notify("outer", observed, false);
    await act(async () => {
      resolveFirst?.({ release: firstRelease, url: "blob:stale-offscreen-result" });
      await Promise.resolve();
    });
    await waitFor(() => expect(firstRelease).toHaveBeenCalledOnce());
    expect(rendered.container.querySelector(".chat-panel-image-group")).not.toBeNull();
    expect(
      rendered.container.querySelector("[data-comma-image-group-placeholder]")
    ).not.toBeNull();
    expect(screen.queryByRole("img", { name: attachment.fileName! })).toBeNull();

    observer.notify("inner", observed, true);
    await waitForNamedImageSrc(attachment.fileName!, "blob:visible-after-reentry");
    expect(previewLocalFile).toHaveBeenCalledTimes(2);

    rendered.unmount();
    expect(secondRelease).toHaveBeenCalledOnce();
  });

  it("mounts only the latest rounds until the user scrolls toward older history", async () => {
    const history = historyTurns(20);
    const rendered = render(
      <ConversationThread
        messages={history}
        onDiscard={() => {}}
        onRetry={() => {}}
        groupId="grp_1"
        workspaceId="wsp_1"
      />
    );

    const thread = rendered.container.querySelector(".comma-chat-thread");
    expect(thread).toHaveAttribute(
      "data-comma-hidden-older-count",
      String(20 - CONVERSATION_TURN_WINDOW.initialTurns)
    );
    expect(
      rendered.container.querySelector('[data-message-id="msg_hist_0"]')
    ).toBeNull();
    expect(
      rendered.container.querySelector('[data-message-id="msg_hist_13"]')
    ).toBeNull();
    expect(
      rendered.container.querySelector('[data-message-id="msg_hist_19"]')
    ).not.toBeNull();

    const viewport = rendered.container.querySelector<HTMLElement>(
      '[data-slot="scroll-area-viewport"]'
    );
    expect(viewport).toBeTruthy();
    mockScrollport(viewport!, { clientHeight: 480, scrollHeight: 2400, scrollTop: 0 });
    fireEvent.wheel(viewport!, { deltaY: -120 });
    fireEvent.scroll(viewport!);

    await waitFor(() =>
      expect(thread).toHaveAttribute(
        "data-comma-hidden-older-count",
        String(
          20 -
            CONVERSATION_TURN_WINDOW.initialTurns -
            CONVERSATION_TURN_WINDOW.pageTurns
        )
      )
    );
    expect(
      rendered.container.querySelector('[data-message-id="msg_hist_6"]')
    ).not.toBeNull();
    expect(
      rendered.container.querySelector('[data-message-id="msg_hist_0"]')
    ).toBeNull();
    expect(
      rendered.container.querySelector('[data-message-id="msg_hist_19"]')
    ).not.toBeNull();
  });

  it.each(["user_chat", "agent_task"] as const)(
    "bounds a long %s turn and reveals older messages without splitting its logical turn",
    async (conversationKind) => {
      const history = Array.from({ length: 96 }, (_, index) =>
        message(`msg_long_${index}`, "assistant", `Progress ${index}`)
      );
      const rendered = render(
        <ConversationThread
          conversationKind={conversationKind}
          messages={history}
          onDiscard={() => {}}
          onRetry={() => {}}
          groupId="grp_1"
          workspaceId="wsp_1"
        />
      );
      expect(
        rendered.container.querySelectorAll("article[data-message-id]").length
      ).toBeLessThanOrEqual(24);
      expect(screen.queryByText("Progress 0")).toBeNull();
      expect(screen.getByText("Progress 95")).toBeInTheDocument();
      expect(
        rendered.container.querySelectorAll(".comma-chat-turn-shell")
      ).toHaveLength(1);
      const viewport = rendered.container.querySelector<HTMLElement>(
        '[data-slot="scroll-area-viewport"]'
      )!;
      mockScrollport(viewport, { clientHeight: 480, scrollHeight: 2400, scrollTop: 0 });
      fireEvent.wheel(viewport, { deltaY: -120 });
      fireEvent.scroll(viewport);
      await waitFor(() => expect(screen.getByText("Progress 40")).toBeInTheDocument());
      expect(screen.queryByText("Progress 0")).toBeNull();
      expect(screen.getByText("Progress 95")).toBeInTheDocument();
      expect(
        rendered.container.querySelectorAll(".comma-chat-turn-shell")
      ).toHaveLength(1);
    }
  );

  it("slides the mounted window to the latest rounds while pinned to the bottom", () => {
    const rendered = render(
      <ConversationThread
        messages={historyTurns(20)}
        onDiscard={() => {}}
        onRetry={() => {}}
        groupId="grp_1"
        workspaceId="wsp_1"
      />
    );

    expect(
      rendered.container.querySelector('[data-message-id="msg_hist_14"]')
    ).not.toBeNull();

    rendered.rerender(
      <ConversationThread
        messages={historyTurns(21)}
        onDiscard={() => {}}
        onRetry={() => {}}
        groupId="grp_1"
        workspaceId="wsp_1"
      />
    );

    expect(
      rendered.container.querySelector('[data-message-id="msg_hist_14"]')
    ).toBeNull();
    expect(
      rendered.container.querySelector('[data-message-id="msg_hist_20"]')
    ).not.toBeNull();
    expect(rendered.container.querySelector(".comma-chat-thread")).toHaveAttribute(
      "data-comma-hidden-older-count",
      String(21 - CONVERSATION_TURN_WINDOW.initialTurns)
    );
  });

  it("does not slide the window while the user is reading older turns", async () => {
    const rendered = render(
      <ConversationThread
        messages={historyTurns(20)}
        onDiscard={() => {}}
        onRetry={() => {}}
        groupId="grp_1"
        workspaceId="wsp_1"
      />
    );
    const viewport = rendered.container.querySelector<HTMLElement>(
      '[data-slot="scroll-area-viewport"]'
    );
    expect(viewport).toBeTruthy();
    mockScrollport(viewport!, { clientHeight: 480, scrollHeight: 2400, scrollTop: 0 });
    fireEvent.wheel(viewport!, { deltaY: -120 });
    fireEvent.scroll(viewport!);

    await waitFor(() =>
      expect(
        rendered.container.querySelector('[data-message-id="msg_hist_6"]')
      ).not.toBeNull()
    );

    rendered.rerender(
      <ConversationThread
        messages={historyTurns(21)}
        onDiscard={() => {}}
        onRetry={() => {}}
        groupId="grp_1"
        workspaceId="wsp_1"
      />
    );

    await waitFor(() => {
      expect(
        rendered.container.querySelector('[data-message-id="msg_hist_6"]')
      ).not.toBeNull();
      expect(
        rendered.container.querySelector('[data-message-id="msg_hist_14"]')
      ).not.toBeNull();
      expect(
        rendered.container.querySelector('[data-message-id="msg_hist_20"]')
      ).not.toBeNull();
    });
  });

  it("releases response aliases with the mounted turn window", async () => {
    const user = message("window_user", "user", "First turn");
    const draft = {
      conversationId: "cnv_1",
      draftId: "window_draft",
      responseKey: "window_response",
      sourceMessageIds: [user.messageId],
      status: "streaming" as const,
      text: "First response",
    };
    const props = {
      onDiscard: () => {},
      onRetry: () => {},
      groupId: "grp_1",
      workspaceId: "wsp_1",
    };
    const view = render(
      <ConversationThread {...props} messages={[user]} assistantDraft={draft} />
    );
    const firstRow = screen.getByTestId("chat-assistant-draft");
    const canonical = message("window_reply", "assistant", draft.text);
    view.rerender(<ConversationThread {...props} messages={[user, canonical]} />);
    expect(view.container.querySelector('[data-message-id="window_reply"]')).toBe(
      firstRow
    );
    const messages = [user, canonical, ...historyTurns(8)];
    view.rerender(<ConversationThread {...props} messages={messages} />);
    expect(firstRow).not.toBeInTheDocument();
    const viewport = view.container.querySelector<HTMLElement>(
      '[data-slot="scroll-area-viewport"]'
    )!;
    mockScrollport(viewport, { clientHeight: 480, scrollHeight: 2400, scrollTop: 0 });
    fireEvent.wheel(viewport, { deltaY: -120 });
    fireEvent.scroll(viewport);
    await waitFor(() =>
      expect(
        view.container.querySelector('[data-message-id="window_reply"]')
      ).not.toBeNull()
    );
    // Remounting intentionally reads canonical history. It needs no retained
    // conversation-wide draft alias to display the exact committed content.
    expect(screen.getByTestId("markdown-message:window_reply")).toHaveTextContent(
      draft.text
    );
    expect(view.container.querySelector('[data-message-id="window_reply"]')).not.toBe(
      firstRow
    );
  });

  it("renders streaming assistant text in a response bubble without announcing a reply", async () => {
    const conversation = renderStatefulConversation(
      state({ messages: [message("msg_1", "user", "先查一下。")] })
    );
    await screen.findByText("先查一下。");

    const liveRegion = conversation.container.querySelector(
      '.app-sr-only[aria-live="polite"]'
    );
    expect(liveRegion).toHaveTextContent("");

    act(() => {
      conversation.setState(
        state({
          assistantDraft: {
            conversationId: "cnv_1",
            draftId: "draft_1",
            responseKey: "draft_1",
            sourceMessageIds: ["msg_1"],
            status: "streaming",
            text: "正在整理 **第一版**。",
          },
          messages: [message("msg_1", "user", "先查一下。")],
        })
      );
    });

    const draft = await screen.findByTestId("chat-assistant-draft");
    expect(draft).toHaveTextContent("正在整理 **第一版**。");
    expect(draft).toHaveAttribute("data-slot", "chat-assistant-output");
    expect(liveRegion).toHaveTextContent("");
  });

  it("installs the canonical Message and its attachment into the same response node", async () => {
    const prompt = message("msg_handoff_user", "user", "开始");
    const conversation = renderStatefulConversation(
      state({
        assistantDraft: {
          conversationId: "cnv_1",
          draftId: "draft_handoff",
          responseKey: "rsp_handoff",
          sourceMessageIds: [prompt.messageId],
          status: "completed",
          text: "完成内容",
        },
        messages: [prompt],
      })
    );
    const draftNode = await screen.findByTestId("chat-assistant-draft");

    act(() => {
      conversation.setState(
        state({
          messages: [
            prompt,
            message("msg_handoff_final", "assistant", "完成内容", {
              attachments: [
                {
                  blockType: "file",
                  fileName: "result.pdf",
                  mimeType: "application/pdf",
                  size: 2048,
                  title: "result.pdf",
                },
              ],
            }),
          ],
        })
      );
    });

    const finalNode = containerArticle(conversation.container, "msg_handoff_final");
    expect(finalNode).toBe(draftNode);
    expect(finalNode).toHaveTextContent("完成内容");
    expect(await screen.findByText("result.pdf")).toBeInTheDocument();
  });

  it("copies assistant messages without embedding timestamps in the hover action row", async () => {
    const writeText = vi.fn().mockResolvedValue(undefined);
    vi.stubGlobal("navigator", {
      clipboard: { writeText },
    });
    render(
      <ConversationThread
        messages={[message("msg_1", "assistant", "查好了。", { createdAt: 1 })]}
        onDiscard={() => {}}
        onRetry={() => {}}
        groupId="grp_1"
        workspaceId="wsp_1"
      />
    );

    const copyButton = await screen.findByRole("button", { name: "Copy reply" });
    expect(copyButton).toHaveAttribute("data-no-press-feedback");
    expect(
      screen.getByTestId("chat-message-actions-msg_1").querySelector("time")
    ).toBeNull();

    fireEvent.click(copyButton);

    await waitFor(() => expect(writeText).toHaveBeenCalledWith("查好了。"));
    expect(await screen.findByRole("button", { name: "Copied" })).toBeInTheDocument();
    await waitFor(
      () => {
        expect(screen.getByRole("button", { name: "Copy reply" })).toBeInTheDocument();
      },
      { timeout: 1_200 }
    );
  });

  it("confirms a copied message on the toast stack and reports failures", async () => {
    const writeText = vi.fn().mockResolvedValue(undefined);
    vi.stubGlobal("navigator", { clipboard: { writeText } });
    render(
      <>
        <Toaster />
        <ConversationThread
          messages={[message("msg_toast", "assistant", "Copy me.")]}
          onDiscard={() => {}}
          onRetry={() => {}}
          groupId="grp_1"
          workspaceId="wsp_1"
        />
      </>
    );

    const copyButton = await screen.findByRole("button", { name: "Copy reply" });
    fireEvent.click(copyButton);

    const copyToast = await screen.findByTestId("copy-feedback");
    expect(copyToast).toHaveTextContent("Copied message");
    expect(copyToast).toHaveTextContent("Message copied to clipboard");

    // A second copy reuses the same toast instead of stacking a new one.
    fireEvent.click(await screen.findByRole("button", { name: "Copied" }));
    await waitFor(() => expect(writeText).toHaveBeenCalledTimes(2));
    expect(screen.getAllByTestId("copy-feedback")).toHaveLength(1);

    writeText.mockRejectedValueOnce(new Error("clipboard blocked"));
    fireEvent.click(screen.getByRole("button", { name: "Copied" }));

    await waitFor(() =>
      expect(screen.getByTestId("copy-feedback")).toHaveTextContent("Couldn’t copy")
    );
    expect(screen.getAllByTestId("copy-feedback")).toHaveLength(1);
  });

  it("copies only the visible body of a user message from the Comma action", async () => {
    const user = userEvent.setup();
    const writeText = vi.fn().mockResolvedValue(undefined);
    vi.stubGlobal("navigator", { clipboard: { writeText } });
    const messageWithBody = composeMessageWithAttachments("请看这些文件", [
      { name: "report.txt", path: "/workspace/report.txt" },
    ]);
    const attachmentOnlyMessage = composeMessageWithAttachments("", [
      { name: "notes.txt", path: "/workspace/notes.txt" },
    ]);

    render(
      <ConversationThread
        messages={[
          message("msg_user_copy", "user", messageWithBody),
          message("msg_user_attachment_only", "user", attachmentOnlyMessage),
        ]}
        onDiscard={() => {}}
        onRetry={() => {}}
        groupId="grp_1"
        workspaceId="wsp_1"
      />
    );

    const copyButton = await screen.findByRole("button", { name: "Copy message" });
    const copyStateIcon = copyButton.querySelector(".t-icon-swap");
    expect(screen.getAllByRole("button", { name: "Copy message" })).toHaveLength(1);
    expect(copyButton).toHaveAttribute("data-no-press-feedback");
    expect(copyButton).not.toHaveAttribute("title");
    expect(copyStateIcon).toHaveAttribute("data-state", "a");
    expect(copyStateIcon).toHaveAttribute("data-swap-blur", "none");

    setInteractionModality("pointer");
    await user.hover(copyButton);

    const tooltip = await screen.findByRole("tooltip");
    expect(tooltip).toHaveTextContent(/^Copy$/);
    expect(tooltip).toHaveAttribute("data-side", "bottom");

    await user.click(copyButton);

    await waitFor(() => expect(writeText).toHaveBeenCalledWith("请看这些文件"));
    expect(await screen.findByRole("button", { name: "Copied" })).toBeInTheDocument();
    expect(copyStateIcon).toHaveAttribute("data-state", "b");

    await user.unhover(copyButton);
    await user.hover(copyButton);
    expect(await screen.findByRole("tooltip")).toHaveTextContent(/^Copy$/);
  });

  it("copies the ordered plain-text title of an inline Task", async () => {
    const writeText = vi.fn().mockResolvedValue(undefined);
    vi.stubGlobal("navigator", { clipboard: { writeText } });
    render(
      <ConversationThread
        messages={[
          message("msg_inline_copy", "assistant", "Created task.", {
            parts: [
              { kind: "markdown", text: "Created " },
              {
                kind: "inline-task",
                task: {
                  conversationId: "cnv_task_public",
                  title: "Deploy report",
                  unavailable: false,
                },
              },
              { kind: "markdown", text: "." },
            ],
          }),
        ]}
        onDiscard={() => {}}
        onRetry={() => {}}
        groupId="grp_1"
        workspaceId="wsp_1"
      />
    );

    fireEvent.click(await screen.findByRole("button", { name: "Copy reply" }));

    await waitFor(() =>
      expect(writeText).toHaveBeenCalledWith("Created Deploy report.")
    );
  });

  it("times an agent message sent on its own after a quiet spell, not a reply", () => {
    const morning = new Date();
    morning.setHours(9, 0, 0, 0);
    const at = (minutes: number) => morning.getTime() + minutes * 60_000;
    const messages = [
      message("msg_ask", "user", "Check the deploy", { createdAt: at(0) }),
      // A reply that took minutes still belongs under its question's time.
      message("msg_reply", "assistant", "Deploy is green.", { createdAt: at(6) }),
      message("msg_reminder", "assistant", "Stand-up starts in 14 minutes.", {
        createdAt: at(20),
      }),
      // The reminder's time covers an answer inside the same minute.
      message("msg_answer", "user", "Thanks", { createdAt: at(20.5) }),
      message("msg_answer_reply", "assistant", "You're welcome.", {
        createdAt: at(20.6),
      }),
      message("msg_followup", "assistant", "Agenda is posted.", { createdAt: at(23) }),
    ];

    render(
      <ConversationThread
        messages={messages}
        onDiscard={() => {}}
        onRetry={() => {}}
        groupId="grp_1"
        workspaceId="wsp_1"
      />
    );

    const reminderTime = screen.getByTestId("chat-conversation-time-msg_reminder");
    expect(reminderTime).toHaveAttribute("dateTime", new Date(at(20)).toISOString());
    expect(reminderTime.nextElementSibling).toHaveAttribute(
      "data-message-id",
      "msg_reminder"
    );
    expect(screen.getByTestId("chat-conversation-time-msg_ask")).toBeInTheDocument();
    for (const id of ["msg_reply", "msg_answer", "msg_answer_reply", "msg_followup"]) {
      expect(screen.queryByTestId(`chat-conversation-time-${id}`)).toBeNull();
    }
  });

  it("marks New on what the agent sent while the window was away, from when it is back until the user writes", () => {
    const attended = { value: true };
    vi.spyOn(document, "hasFocus").mockImplementation(() => attended.value);
    vi.spyOn(document, "visibilityState", "get").mockReturnValue("visible");
    const setAttended = (value: boolean) => {
      attended.value = value;
      act(() => {
        window.dispatchEvent(new Event(value ? "focus" : "blur"));
      });
    };
    const now = Date.now();
    const at = (minutesAgo: number) => now - minutesAgo * 60_000;
    const ask = message("msg_ask", "user", "Check the deploy", { createdAt: at(60) });
    const reply = message("msg_reply", "assistant", "Deploy is green.", {
      createdAt: at(59),
    });
    const draft = {
      conversationId: "cnv_1",
      draftId: "draft_reminder",
      responseKey: "reminder_response",
      sourceMessageIds: ["wake_reminder"],
      status: "streaming" as const,
      text: "Stand-up starts",
    };
    const props = {
      groupId: "grp_1",
      live: true,
      onDiscard: () => {},
      onRetry: () => {},
      workspaceId: "wsp_1",
    };
    const view = render(<ConversationThread {...props} messages={[ask, reply]} />);

    // The reminder streams in while another app has focus.
    setAttended(false);
    view.rerender(
      <ConversationThread {...props} messages={[ask, reply]} assistantDraft={draft} />
    );
    const reminderTime = screen.getByTestId("chat-conversation-time-draft_reminder");
    expect(reminderTime).toHaveTextContent(/^Today /);
    expect(reminderTime.nextElementSibling).toBe(
      screen.getByTestId("chat-assistant-draft")
    );

    // Coming back shows it as New; the question's own timestamp is not news.
    setAttended(true);
    expect(reminderTime).toHaveTextContent(/^New$/);
    expect(screen.getByTestId("chat-conversation-time-msg_ask")).toHaveTextContent(
      /^Today /
    );

    const reminder = message("msg_reminder", "assistant", "Stand-up starts soon.", {
      createdAt: at(0),
    });
    view.rerender(<ConversationThread {...props} messages={[ask, reply, reminder]} />);
    // The landed message keeps the row it streamed under, and its news.
    expect(screen.getByTestId("chat-conversation-time-msg_reminder")).toBe(
      reminderTime
    );
    expect(reminderTime).toHaveTextContent(/^New$/);

    const thanks = message("msg_thanks", "user", "Thanks", { createdAt: at(0) });
    view.rerender(
      <ConversationThread {...props} messages={[ask, reply, reminder, thanks]} />
    );
    expect(reminderTime).toHaveTextContent(/^Today /);
  });

  it("shows no New for what the agent sends while the window is in front, or what was there when it opened", () => {
    vi.spyOn(document, "hasFocus").mockReturnValue(true);
    vi.spyOn(document, "visibilityState", "get").mockReturnValue("visible");
    const now = Date.now();
    const at = (minutesAgo: number) => now - minutesAgo * 60_000;
    const props = {
      groupId: "grp_1",
      live: true,
      onDiscard: () => {},
      onRetry: () => {},
      workspaceId: "wsp_1",
    };
    const opened = [
      message("msg_ask", "user", "Check the deploy", { createdAt: at(60) }),
      message("msg_reply", "assistant", "Deploy is green.", { createdAt: at(59) }),
      message("msg_reminder", "assistant", "Stand-up starts soon.", {
        createdAt: at(30),
      }),
    ];
    const view = render(<ConversationThread {...props} messages={opened} />);
    expect(screen.getByTestId("chat-conversation-time-msg_reminder")).toHaveTextContent(
      /^Today /
    );

    const followup = message("msg_followup", "assistant", "Agenda is posted.", {
      createdAt: at(0),
    });
    view.rerender(<ConversationThread {...props} messages={[...opened, followup]} />);
    expect(screen.getByTestId("chat-conversation-time-msg_followup")).toHaveTextContent(
      /^Today /
    );
  });

  it("shows a browser inspection as the person's words, keeping its DOM context for the agent", () => {
    const inspectionMessage = [
      "为什么什么都没有",
      "",
      "<user-reminder>",
      '<browser-element-inspection id="inspection-visible" />',
      "<browser_element_context>",
      "Page title: Snake",
      "Page URL: http://snake.local",
      "Selector: body > textarea",
      "Tag: textarea",
      "",
      "Element text:",
      "test",
      "",
      "Element HTML excerpt:",
      "```html",
      "<textarea></textarea>",
      "```",
      "</browser_element_context>",
      "</user-reminder>",
    ].join("\n");

    render(
      <ConversationThread
        messages={[message("msg_inspection", "user", inspectionMessage)]}
        onDiscard={() => {}}
        onRetry={() => {}}
        groupId="grp_1"
        workspaceId="wsp_1"
      />
    );

    // The element shows as its screenshot, an ordinary image of the message.
    expect(screen.getByText("为什么什么都没有")).toBeInTheDocument();
    expect(screen.queryByText(/body > textarea/)).toBeNull();
    expect(screen.queryByText(/user-reminder/)).toBeNull();
  });

  it("shows canonical Task agent messages with their Router and Worker sources", () => {
    render(
      <ThreadWorkerVendorContext.Provider value="anthropic">
        <ConversationThread
          messages={[
            message("msg_router", "assistant", "I assigned the work.", {
              actorRole: "router",
            }),
            message("msg_worker", "assistant", "I produced the result.", {
              actorId: "agt1_worker_1",
              actorRole: "worker",
            }),
          ]}
          onDiscard={() => {}}
          onRetry={() => {}}
          groupId="grp_1"
          workspaceId="wsp_1"
        />
      </ThreadWorkerVendorContext.Provider>
    );

    expect(screen.getByText("Router")).toBeInTheDocument();
    expect(screen.getByText("Worker")).toBeInTheDocument();
    const routerMessage = screen.getByText("I assigned the work.").closest("article");
    const workerMessage = screen.getByText("I produced the result.").closest("article");

    expect(routerMessage).toHaveAttribute("data-actor-role", "router");
    expect(
      routerMessage?.querySelector('[data-slot="comma-product-mark"]')
    ).not.toBeNull();
    expect(workerMessage).toHaveAttribute("data-actor-role", "worker");
    expect(workerMessage?.querySelector('[data-slot="comma-product-mark"]')).toBeNull();
    // The Worker's messages carry the mark of the Task model's maker.
    const workerAvatar = workerMessage?.querySelector(
      ".comma-chat-assistant-source-avatar"
    );
    expect(workerAvatar).toHaveAttribute("data-model-vendor", "anthropic");
    expect(workerAvatar?.querySelector("img")).not.toBeNull();
  });

  it("holds each reply-owned tail in its own reply's turn, not the newest turn", () => {
    const messages = [
      message("msg_1", "user", "第一轮"),
      message("msg_2", "assistant", "第一轮回复"),
      message("msg_3", "user", "第二轮"),
      message("msg_4", "assistant", "第二轮回复"),
    ];
    const { container } = render(
      <ConversationThread
        anchoredTails={[
          {
            key: "first round",
            messageId: "msg_2",
            node: <div data-testid="first-reply-tail">Label proposal card</div>,
          },
          {
            key: "second round",
            messageId: "msg_4",
            node: <div data-testid="second-reply-tail">Label proposal card</div>,
          },
        ]}
        messages={messages}
        onDiscard={() => {}}
        onRetry={() => {}}
        groupId="grp_1"
        workspaceId="wsp_1"
      />
    );

    const first = screen.getByTestId("first-reply-tail");
    const firstOwner = first.closest("[data-chat-turn-anchor]");
    expect(firstOwner).not.toBeNull();
    expect(firstOwner).toContainElement(
      container.querySelector('[data-message-id="msg_2"]')
    );
    // A later reply does not carry the earlier card.
    const second = screen.getByTestId("second-reply-tail");
    const secondOwner = second.closest("[data-chat-turn-anchor]");
    expect(secondOwner).not.toBeNull();
    expect(secondOwner).not.toBe(firstOwner);
    expect(secondOwner).toContainElement(
      container.querySelector('[data-message-id="msg_4"]')
    );
    // The newest turn carries only its own node, so nothing rides the tail.
    expect(screen.getByTestId("chat-latest-turn")).toContainElement(second);
    expect(screen.getByTestId("chat-latest-turn")).not.toContainElement(first);
  });

  it("holds an old reply's turn mounted only for a tail that awaits a decision", () => {
    const props = {
      groupId: "grp_1",
      messages: datedTurns(30),
      onDiscard: () => {},
      onRetry: () => {},
      workspaceId: "wsp_1",
    };
    const settled = render(
      <ConversationThread
        {...props}
        anchoredTails={[
          {
            key: "settled",
            messageId: "msg_reply_0",
            node: <div data-testid="settled-tail">Approved</div>,
          },
        ]}
      />
    );
    // A settled node waits for the reader to reach its reply, like the reply.
    expect(settled.container.querySelector(".comma-chat-thread")).toHaveAttribute(
      "data-comma-hidden-older-count",
      String(30 - CONVERSATION_TURN_WINDOW.initialTurns)
    );
    expect(screen.queryByTestId("settled-tail")).toBeNull();
    settled.unmount();

    const awaiting = render(
      <ConversationThread
        {...props}
        anchoredTails={[
          {
            awaitsDecision: true,
            key: "decision",
            messageId: "msg_reply_0",
            node: <div data-testid="decision-tail">Approve</div>,
          },
        ]}
      />
    );
    expect(
      screen.getByTestId("decision-tail").closest("[data-chat-turn-anchor]")
    ).toContainElement(
      awaiting.container.querySelector('[data-message-id="msg_reply_0"]')
    );
  });

  it("anchors a new user turn even when the reader was scrolled away", () => {
    const messages = [message("msg_1", "assistant", "已整理前三项。")];
    const { container, rerender } = render(
      <ConversationThread
        messages={messages}
        onDiscard={() => {}}
        onRetry={() => {}}
        groupId="grp_1"
        workspaceId="wsp_1"
      />
    );
    const viewport = queryViewport(container);
    setElementMetric(viewport, "clientHeight", 100);
    setElementMetric(viewport, "scrollHeight", 620);
    viewport.scrollTop = 0;
    fireEvent.wheel(viewport, { deltaY: -120 });
    fireEvent.scroll(viewport);
    const geometry = vi
      .spyOn(HTMLElement.prototype, "getBoundingClientRect")
      .mockImplementation(function (this: HTMLElement) {
        if (this === viewport) return elementRect(100);
        if (this.dataset.turnKey === "req_1") return elementRect(640);
        return elementRect(0);
      });

    rerender(
      <ConversationThread
        messages={[
          ...messages,
          message("pending:req_1", "user", "再补充风险项。", {
            clientRequestId: "req_1",
            delivery: "sending",
            source: "pending",
          }),
        ]}
        onDiscard={() => {}}
        onRetry={() => {}}
        groupId="grp_1"
        workspaceId="wsp_1"
      />
    );

    expect(viewport.scrollTop).toBe(520);
    expect(screen.queryByRole("button", { name: /new messages/ })).toBeNull();
    geometry.mockRestore();
  });

  it("anchors a sent turn with no bubble to fly, a snippet alone, at once", () => {
    const messages = [message("msg_1", "assistant", "已整理前三项。")];
    const { container, rerender } = render(
      <ConversationThread
        messages={messages}
        onDiscard={() => {}}
        onRetry={() => {}}
        groupId="grp_1"
        workspaceId="wsp_1"
      />
    );
    const viewport = queryViewport(container);
    setElementMetric(viewport, "clientHeight", 100);
    setElementMetric(viewport, "scrollHeight", 620);
    viewport.scrollTop = 0;
    fireEvent.wheel(viewport, { deltaY: -120 });
    fireEvent.scroll(viewport);
    const geometry = vi
      .spyOn(HTMLElement.prototype, "getBoundingClientRect")
      .mockImplementation(function (this: HTMLElement) {
        if (this === viewport) return elementRect(100);
        if (this.dataset.turnKey === "req_1") return elementRect(640);
        return elementRect(0);
      });
    const launch: ChatOutgoingLaunch = {
      existingTurnKeys: new Set(),
      expiresAt: Date.now() + 4_000,
      id: 42,
      sourceFrame: {
        bottom: 736,
        height: 64,
        left: 144,
        right: 536,
        top: 672,
        width: 392,
      },
      text: "Help me reply to Dana",
    };

    rerender(
      <ConversationThread
        messages={[
          ...messages,
          message("pending:req_1", "user", "Help me reply to Dana", {
            clientRequestId: "req_1",
            delivery: "sending",
            display: {
              body: "",
              files: [],
              quotes: [],
              texts: [{ text: "Help me reply to Dana" }],
            },
            source: "pending",
          }),
        ]}
        onDiscard={() => {}}
        onRetry={() => {}}
        outgoingLaunches={[launch]}
        groupId="grp_1"
        workspaceId="wsp_1"
      />
    );

    expect(viewport.scrollTop).toBe(520);
    geometry.mockRestore();
  });

  it("keeps cold pending user messages static without a local launch transaction", () => {
    const pending = message("pending:req_motion", "user", "带动画进入", {
      clientRequestId: "req_motion",
      delivery: "sending",
      source: "pending",
    });
    const view = render(
      <ConversationThread
        messages={[pending]}
        onDiscard={() => {}}
        onRetry={() => {}}
        groupId="grp_1"
        workspaceId="wsp_1"
      />
    );
    const pendingRow = view.container.querySelector(
      '[data-message-id="pending:req_motion"]'
    );

    expect(pendingRow).not.toBeNull();
    const bubble = pendingRow?.querySelector(".comma-chat-user-bubble");
    expect(bubble).toHaveTextContent("带动画进入");
    expect(bubble).not.toHaveAttribute("data-outgoing-presentation");
  });

  it("updates cumulative draft text in one stable response node", async () => {
    const view = renderStatefulConversation(
      state({
        assistantDraft: burstAssistantDraft("A", "streaming"),
        messages: [message("msg_burst_user", "user", "快速输出")],
      })
    );
    const response = await screen.findByTestId("chat-assistant-draft");

    act(() => {
      view.setState(
        state({
          assistantDraft: burstAssistantDraft("ABC", "streaming"),
          messages: [message("msg_burst_user", "user", "快速输出")],
        })
      );
    });

    expect(screen.getByTestId("chat-assistant-draft")).toBe(response);
    await waitFor(() => expect(response).toHaveTextContent("ABC"));
  });

  it("rechecks meaningful overflow when the anchored inner turn resizes", () => {
    let resizeCallback: ResizeObserverCallback | undefined;
    let resizeObserver: ResizeObserver | undefined;
    const observe = vi.fn();

    class MockResizeObserver {
      readonly observe = observe;
      readonly unobserve = vi.fn();
      readonly disconnect = vi.fn();

      constructor(callback: ResizeObserverCallback) {
        resizeCallback = callback;
        resizeObserver = this as unknown as ResizeObserver;
      }
    }

    vi.stubGlobal("ResizeObserver", MockResizeObserver);

    const view = render(
      <ConversationThread
        assistantDraft={burstAssistantDraft("Keep streaming", "streaming")}
        messages={[message("msg_scroll_user", "user", "Keep streaming")]}
        onDiscard={() => {}}
        onRetry={() => {}}
        groupId="grp_1"
        workspaceId="wsp_1"
      />
    );
    const viewport = queryViewport(view.container);
    const latestTurn = screen.getByTestId("chat-latest-turn");
    const currentTurn = screen.getByTestId("chat-current-turn");
    const content = view.container.querySelector('[data-slot="scroll-area-content"]');
    const thread = view.container.querySelector<HTMLElement>(".comma-chat-thread");
    const verticalScrollbars = () =>
      view.container.querySelectorAll(
        '[data-slot="scroll-area-scrollbar"][data-axis="vertical"]'
      );

    expect(content).not.toBeNull();
    expect(thread).not.toBeNull();
    expect(resizeCallback).toBeDefined();
    expect(observe).toHaveBeenCalledWith(currentTurn);

    setElementMetric(viewport, "clientHeight", 500);
    setElementMetric(viewport, "clientWidth", 700);
    setElementMetric(viewport, "scrollHeight", 620);
    setElementMetric(thread!, "scrollHeight", 620);
    setElementMetric(latestTurn, "clientHeight", 400);
    setElementMetric(currentTurn, "scrollHeight", 400);
    let scrollTop = 0;
    let scrollTopWrites = 0;
    Object.defineProperty(viewport, "scrollTop", {
      configurable: true,
      get: () => scrollTop,
      set: (value: number) => {
        scrollTop = value;
        scrollTopWrites += 1;
      },
    });
    expect(verticalScrollbars()).toHaveLength(0);

    act(() => {
      resizeCallback?.(
        [{ target: content! } as unknown as ResizeObserverEntry],
        resizeObserver!
      );
    });

    expect(verticalScrollbars()).toHaveLength(1);

    scrollTopWrites = 0;
    act(() => {
      resizeCallback?.(
        [{ target: currentTurn } as unknown as ResizeObserverEntry],
        resizeObserver!
      );
    });
    expect(scrollTopWrites).toBe(0);

    setElementMetric(viewport, "scrollHeight", 700);
    setElementMetric(thread!, "scrollHeight", 700);
    setElementMetric(latestTurn, "clientHeight", 480);
    setElementMetric(currentTurn, "scrollHeight", 100);
    act(() => {
      resizeCallback?.(
        [{ target: currentTurn } as unknown as ResizeObserverEntry],
        resizeObserver!
      );
    });

    expect(verticalScrollbars()).toHaveLength(0);
    expect(scrollTopWrites).toBeGreaterThan(0);

    setElementMetric(viewport, "clientWidth", 640);
    setElementMetric(viewport, "scrollHeight", 760);
    setElementMetric(thread!, "scrollHeight", 760);
    setElementMetric(latestTurn, "clientHeight", 540);
    setElementMetric(currentTurn, "scrollHeight", 460);
    scrollTopWrites = 0;
    act(() => {
      resizeCallback?.(
        [{ target: currentTurn } as unknown as ResizeObserverEntry],
        resizeObserver!
      );
    });

    expect(verticalScrollbars()).toHaveLength(1);
    expect(scrollTopWrites).toBeGreaterThan(0);
  });

  it("groups the latest user message and response without forcing short content to scroll", () => {
    const { container } = render(
      <ConversationThread
        messages={[
          message("msg_user_1", "user", "旧问题"),
          message("msg_assistant_1", "assistant", "旧回答"),
          message("msg_user_2", "user", "新问题"),
          message("msg_assistant_2", "assistant", "正在回答新问题"),
        ]}
        onDiscard={() => {}}
        onRetry={() => {}}
        groupId="grp_1"
        workspaceId="wsp_1"
      />
    );

    const latestTurn = screen.getByTestId("chat-current-turn");
    expect(latestTurn).toContainElement(screen.getByText("新问题"));
    expect(latestTurn).toContainElement(screen.getByText("正在回答新问题"));
    expect(latestTurn).not.toContainElement(screen.getByText("旧问题"));
    expect(latestTurn).not.toContainElement(screen.getByText("旧回答"));
    expect(container.querySelector('[data-message-id="msg_user_1"]')).not.toBeNull();
    expect(latestTurn.closest('[data-chat-latest-turn="true"]')).not.toBeNull();
    expect(latestTurn.closest(".comma-chat-latest-turn")).toBeNull();
  });

  it("groups assistant messages in transcript order under the current user turn", () => {
    const { container } = render(
      <ConversationThread
        messages={[
          message("msg_u1", "user", "First input"),
          message("msg_u2", "user", "Second input"),
          message("msg_a1", "assistant", "Late first reply"),
          message("msg_a2", "assistant", "Combined reply"),
          message("msg_unowned", "assistant", "Unowned reply"),
        ]}
        onDiscard={() => {}}
        onRetry={() => {}}
        groupId="grp_1"
        workspaceId="wsp_1"
      />
    );

    const firstTurn = container.querySelector('[data-turn-key="msg_u1"]');
    const secondTurn = container.querySelector('[data-turn-key="msg_u2"]');
    const unowned = container.querySelector<HTMLElement>(
      '[data-message-id="msg_unowned"]'
    );
    expect(firstTurn).not.toHaveTextContent("Late first reply");
    expect(firstTurn).not.toHaveTextContent("Combined reply");
    expect(secondTurn).toHaveTextContent("Late first reply");
    expect(secondTurn).toHaveTextContent("Combined reply");
    expect(secondTurn).toContainElement(unowned);
  });

  it("keeps a Task transcript with only non-user messages in one latest-turn group", () => {
    const { container } = render(
      <ConversationThread
        messages={[
          message("msg_task_1", "assistant", "Task started"),
          message("msg_task_2", "assistant", "Task is running"),
          message("msg_task_3", "assistant", "Task completed"),
        ]}
        groupId="grp_1"
        onDiscard={() => {}}
        onRetry={() => {}}
        workspaceId="wsp_1"
      />
    );

    const turnShells = container.querySelectorAll(".comma-chat-turn-shell");
    const latestTurn = screen.getByTestId("chat-current-turn");
    expect(turnShells).toHaveLength(1);
    expect(latestTurn).toContainElement(screen.getByText("Task started"));
    expect(latestTurn).toContainElement(screen.getByText("Task is running"));
    expect(latestTurn).toContainElement(screen.getByText("Task completed"));
  });

  it("places an unowned assistant draft at the transcript tail", async () => {
    const view = renderStatefulConversation(
      state({
        assistantDraft: {
          conversationId: "cnv_1",
          draftId: "draft_unowned",
          responseKey: "rsp_unowned",
          sourceMessageIds: ["msg_missing"],
          status: "streaming",
          text: "Current draft",
        },
        messages: [message("msg_latest", "user", "Visible input")],
      })
    );

    const draft = await screen.findByTestId("chat-assistant-draft");
    const slot = screen.getByTestId("participant-status-slot");
    expect(draft).toHaveTextContent("Current draft");
    expect(screen.getByText("Visible input")).toBeInTheDocument();
    expect(
      view.container.querySelector('[data-message-id="msg_latest"]')?.nextElementSibling
    ).toBe(draft);
    expect(draft.nextElementSibling).toBe(slot);
  });

  it("shows optimistic thinking until a streamed reply takes over", async () => {
    const optimisticMessage = message("pending:req_1", "user", "开始吧", {
      clientRequestId: "req_1",
      delivery: "sending",
      source: "pending",
    });
    const view = renderStatefulConversation(
      state({
        awaitingReply: true,
        locallyAwaitingReply: true,
        messages: [optimisticMessage],
      })
    );

    expect(await screen.findByText("开始吧")).toBeInTheDocument();
    expect(screen.getByText("Thinking")).toBeInTheDocument();
    expect(screen.queryByText("Sending")).toBeNull();

    act(() =>
      view.setState(
        state({
          assistantDraft: {
            conversationId: "cnv_1",
            draftId: "draft_1",
            responseKey: "rsp_1",
            sourceMessageIds: ["pending:req_1"],
            status: "streaming",
            text: "正在生成真实回复",
          },
          awaitingReply: true,
          locallyAwaitingReply: true,
          messages: [optimisticMessage],
        })
      )
    );

    expect(await screen.findByTestId("chat-assistant-draft")).toHaveTextContent(
      "正在生成真实回复"
    );
    expect(screen.getByTestId("participant-status-slot")).toHaveAttribute(
      "data-active",
      "false"
    );
  });

  it("hands waiting to the first response and keeps later feedback after it", async () => {
    const user = message("msg_user", "user", "Start this turn");
    const participant = {
      conversationId: "cnv_1",
      participantId: "router",
      state: "active" as const,
      status: "is thinking...",
      updatedAt: 1,
    };
    const base = { messages: [user], participantStatus: participant };
    const view = renderStatefulConversation(
      state({ ...base, awaitingReply: true, locallyAwaitingReply: true }),
      createActions()
    );
    const slot = await screen.findByTestId("participant-status-slot");
    const mark = slot.querySelector('[data-slot="comma-logo-animation"]');
    expect(slot).toHaveAttribute("data-active", "true");
    const draft = {
      conversationId: "cnv_1",
      draftId: "draft_handoff",
      responseKey: "rsp_handoff",
      sourceMessageIds: [user.messageId],
      status: "streaming" as const,
      text: "",
    };
    act(() => view.setState(state({ ...base, assistantDraft: draft })));
    expect(screen.queryByTestId("chat-assistant-draft")).toBeNull();
    expect(slot).toHaveAttribute("data-active", "true");
    expect(slot.querySelector('[data-slot="comma-logo-animation"]')).toBe(mark);
    act(() =>
      view.setState(
        state({ ...base, assistantDraft: { ...draft, text: "First reply" } })
      )
    );
    const article = screen.getByTestId("chat-assistant-draft");
    expect(slot).toHaveAttribute("data-active", "false");
    expect(
      article.compareDocumentPosition(slot) & Node.DOCUMENT_POSITION_FOLLOWING
    ).toBeTruthy();
    const canonical = message("msg_final", "assistant", "First reply");
    act(() =>
      view.setState(
        state({
          ...base,
          messages: [user, canonical],
          awaitingReply: true,
          locallyAwaitingReply: true,
        })
      )
    );
    expect(view.container.querySelector('[data-message-id="msg_final"]')).toBe(article);
    // The canonical first reply does not end the Participant's work.
    expect(slot).toHaveAttribute("data-active", "true");
    await waitFor(() => expect(slot).toHaveTextContent("Working"));
    act(() =>
      view.setState(
        state({
          ...base,
          messages: [user, canonical],
          participantStatus: {
            ...participant,
            issue: "runtime_failed",
            state: "error",
            status: "error: runtime failed",
          },
        })
      )
    );
    expect(slot).toHaveAttribute("data-state", "error");
    await waitFor(() =>
      expect(slot).toHaveTextContent("Stopped because of an error. Try sending again.")
    );
    expect(
      article.compareDocumentPosition(slot) & Node.DOCUMENT_POSITION_FOLLOWING
    ).toBeTruthy();
    act(() =>
      view.setState(
        state({
          messages: [user, canonical],
          awaitingReply: true,
          awaitingTimedOut: true,
        })
      )
    );
    expect(slot).toHaveAttribute("data-state", "waiting");
    expect(
      article.compareDocumentPosition(slot) & Node.DOCUMENT_POSITION_FOLLOWING
    ).toBeTruthy();
    act(() =>
      view.setState(
        state({
          messages: [user, canonical, message("msg_next", "user", "Next turn")],
          awaitingReply: true,
          locallyAwaitingReply: true,
        })
      )
    );
    const nextSlot = screen.getByTestId("participant-status-slot");
    expect(nextSlot).toHaveAttribute("data-active", "true");
    expect(nextSlot).toHaveTextContent("Thinking");
    expect(view.container.querySelector('[data-message-id="msg_final"]')).toBe(article);
    act(() =>
      view.setState(
        state({
          messages: [user, canonical, message("msg_next", "user", "Next turn")],
          assistantDraft: {
            ...draft,
            draftId: "draft_next",
            responseKey: "rsp_next",
            sourceMessageIds: ["msg_next"],
            text: "Second reply",
          },
        })
      )
    );
    expect(view.container.querySelector('[data-message-id="msg_final"]')).toBe(article);
  });

  for (const leading of [false, true]) {
    it(`keeps reply identity through same-turn replies and prepended history (${leading ? "leading" : "user"} turn)`, async () => {
      const user = message("identity_user", "user", "Start");
      const prefix = leading ? [] : [user];
      const draft = {
        conversationId: "cnv_1",
        draftId: "identity_draft_1",
        responseKey: "identity_response_1",
        sourceMessageIds: leading ? [] : [user.messageId],
        status: "streaming" as const,
        text: "First reply",
      };
      const view = renderStatefulConversation(
        state({ messages: prefix, assistantDraft: draft }),
        createActions()
      );
      const firstRow = await screen.findByTestId("chat-assistant-draft");
      const first = message("identity_first", "assistant", "First reply");
      act(() => view.setState(state({ messages: [...prefix, first] })));
      expect(view.container.querySelector('[data-message-id="identity_first"]')).toBe(
        firstRow
      );
      // A second response may belong to the same user turn. Keep the first
      // visual alias while assigning the second response its own identity.
      const secondDraft = {
        ...draft,
        draftId: "identity_draft_2",
        // One activation can send multiple Messages. The observed clear
        // between these drafts is the new visual-row lifetime boundary.
        responseKey: draft.responseKey,
        text: "Second reply",
      };
      act(() =>
        view.setState(
          state({ messages: [...prefix, first], assistantDraft: secondDraft })
        )
      );
      const secondRow = screen.getByTestId("chat-assistant-draft");
      expect(secondRow).not.toBe(firstRow);
      const second = message("identity_second", "assistant", "Second reply");
      act(() => view.setState(state({ messages: [...prefix, first, second] })));
      expect(view.container.querySelector('[data-message-id="identity_first"]')).toBe(
        firstRow
      );
      expect(view.container.querySelector('[data-message-id="identity_second"]')).toBe(
        secondRow
      );
      // Insert older canonical rows inside this same turn; row identity must
      // follow ids, never response ordinal or the first entry in the turn.
      const older = message("identity_older", "assistant", "Previously loaded history");
      const withHistory = [...prefix, older, first, second];
      act(() => view.setState(state({ messages: withHistory })));
      expect(view.container.querySelector('[data-message-id="identity_first"]')).toBe(
        firstRow
      );
      expect(view.container.querySelector('[data-message-id="identity_second"]')).toBe(
        secondRow
      );
      const historicalRow = view.container.querySelector(
        '[data-message-id="identity_older"]'
      );
      // A reconnect can change draftId while preserving the composite reply.
      const thirdDraft = {
        ...draft,
        draftId: "identity_draft_3",
        responseKey: "identity_response_3",
        text: "Third reply",
      };
      act(() =>
        view.setState(state({ messages: withHistory, assistantDraft: thirdDraft }))
      );
      const thirdRow = screen.getByTestId("chat-assistant-draft");
      act(() =>
        view.setState(
          state({
            messages: withHistory,
            assistantDraft: { ...thirdDraft, draftId: "reconnected_draft" },
          })
        )
      );
      expect(screen.getByTestId("chat-assistant-draft")).toBe(thirdRow);
      // A different source binding is an independent response even when its
      // opaque response key is reused. It cannot inherit the old pixels.
      act(() =>
        view.setState(
          state({
            messages: withHistory,
            assistantDraft: {
              ...thirdDraft,
              sourceMessageIds: ["different-source"],
              text: "Independent reply",
            },
          })
        )
      );
      const independentRow = screen.getByTestId("chat-assistant-draft");
      expect(independentRow).not.toBe(thirdRow);
      // Clearing without a canonical replacement retires only that draft.
      // A later ordinary canonical message must not acquire its old key.
      act(() => view.setState(state({ messages: withHistory })));
      const later = message("identity_later", "assistant", "Later ordinary message");
      act(() => view.setState(state({ messages: [...withHistory, later] })));
      const laterRow = view.container.querySelector(
        '[data-message-id="identity_later"]'
      );
      expect(laterRow).not.toBe(independentRow);
      expect(screen.getByTestId("markdown-message:identity_later")).toBeInTheDocument();
      expect(view.container.querySelector('[data-message-id="identity_first"]')).toBe(
        firstRow
      );
      expect(view.container.querySelector('[data-message-id="identity_second"]')).toBe(
        secondRow
      );
      expect(view.container.querySelector('[data-message-id="identity_older"]')).toBe(
        historicalRow
      );
    });
  }

  it.each([
    {
      name: "keeps optimistic thinking for the current send beside an older failure",
      text: "重新开始",
      thinking: true,
      build: () => {
        const failed = pendingSend("req_failed", "先前失败", "failed");
        const current = pendingSend("req_current", "重新开始", "sending");
        return state({
          awaitingReply: true,
          awaitingTurnKey: current.clientRequestId,
          locallyAwaitingReply: true,
          messages: [pendingMessage(failed), pendingMessage(current)],
          pending: [failed, current],
        });
      },
    },
    {
      name: "does not show optimistic thinking for a failed current send",
      text: "当前失败",
      thinking: false,
      build: () => {
        const failed = pendingSend("req_failed", "当前失败", "failed");
        return state({
          awaitingReply: true,
          awaitingTurnKey: failed.clientRequestId,
          locallyAwaitingReply: true,
          messages: [pendingMessage(failed)],
          pending: [failed],
        });
      },
    },
    {
      name: "does not infer optimistic thinking from a user-ended transcript",
      text: "已经发送",
      thinking: false,
      build: () =>
        state({
          awaitingReply: true,
          locallyAwaitingReply: false,
          messages: [message("msg_user", "user", "已经发送")],
        }),
    },
    {
      name: "does not let the previous stopped snapshot hide a current local send",
      text: "开始吧",
      thinking: true,
      build: () =>
        state({
          awaitingReply: true,
          locallyAwaitingReply: true,
          messages: [
            message("pending:req_1", "user", "开始吧", {
              clientRequestId: "req_1",
              delivery: "sending",
              source: "pending",
            }),
          ],
          participantStatus: {
            conversationId: "cnv_1",
            participantId: "ptp_1",
            state: "stopped",
            status: "",
            updatedAt: 1_780_000_000_100,
          },
        }),
    },
  ])("$name", async ({ build, text, thinking }) => {
    renderStatefulConversation(build());

    expect(await screen.findByText(text)).toBeInTheDocument();
    if (thinking) {
      expect(screen.getByText("Thinking")).toBeInTheDocument();
    } else {
      expect(screen.queryByText("Thinking")).toBeNull();
    }
    expect(screen.getByTestId("participant-status-slot")).toHaveAttribute(
      "data-active",
      String(thinking)
    );
  });

  it("surfaces the specific failed send reason when one is available", () => {
    render(
      <ConversationThread
        messages={[
          message("pending:req_1", "user", "继续", {
            clientRequestId: "req_1",
            delivery: "failed",
            error: "额度不足",
            source: "pending",
          }),
        ]}
        onDiscard={() => {}}
        onRetry={() => {}}
        groupId="grp_1"
        workspaceId="wsp_1"
      />
    );

    expect(screen.getByTestId("chat-failed-row")).toHaveTextContent(
      "Send failed · 额度不足"
    );
  });
});

describe("Composer", () => {
  it("keeps IME composition local until the candidate is confirmed", () => {
    // WebKit delivers the confirming Enter after compositionend.
    const vendor = vi
      .spyOn(window.navigator, "vendor", "get")
      .mockReturnValue("Apple Computer, Inc.");
    const onDraftChange = vi.fn();
    const onSend = vi.fn();
    const view = render(
      <Composer
        draftSource={fixedDraftSource("你")}
        onDraftChange={onDraftChange}
        onSend={onSend}
        submitDisabled={false}
      />
    );
    const textbox = screen.getByRole("textbox", { name: "AI prompt" });

    fireEvent.compositionStart(textbox);
    textbox.textContent = "ni";
    fireEvent.input(textbox, {
      data: "ni",
      inputType: "insertCompositionText",
      isComposing: true,
    });
    expect(onDraftChange).not.toHaveBeenCalled();
    fireEvent.keyDown(textbox, { key: "Enter", keyCode: 229 });
    expect(onSend).not.toHaveBeenCalled();

    textbox.textContent = "你";
    fireEvent.input(textbox, {
      data: "你",
      inputType: "insertCompositionText",
      isComposing: true,
    });
    fireEvent.compositionEnd(textbox);
    expect(onDraftChange).toHaveBeenCalledOnce();
    expect(onDraftChange).toHaveBeenCalledWith("你");
    fireEvent.keyDown(textbox, { key: "Enter" });
    expect(onSend).not.toHaveBeenCalled();

    // Only the one confirming keydown is swallowed; the next Enter sends.
    fireEvent.keyDown(textbox, { key: "Enter" });
    expect(onSend).toHaveBeenCalledWith("你", { skills: [] });

    view.unmount();
    vendor.mockRestore();
  });

  it("sends a Chromium Enter pressed right after the IME commits", () => {
    // Chromium flags the confirming key itself, so an Enter after
    // compositionend is a new press — e.g. Space commits "你好", then Enter.
    const vendor = vi
      .spyOn(window.navigator, "vendor", "get")
      .mockReturnValue("Google Inc.");
    const onSend = vi.fn();
    const view = render(
      <Composer
        draftSource={fixedDraftSource("你好")}
        onDraftChange={() => {}}
        onSend={onSend}
        submitDisabled={false}
      />
    );
    const textbox = screen.getByRole("textbox", { name: "AI prompt" });

    fireEvent.compositionStart(textbox);
    fireEvent.keyDown(textbox, { key: " ", keyCode: 229, isComposing: true });
    fireEvent.compositionEnd(textbox, { data: "你好" });
    fireEvent.keyDown(textbox, { key: "Enter" });

    expect(onSend).toHaveBeenCalledWith("你好", { skills: [] });
    view.unmount();
    vendor.mockRestore();
  });

  it("guards Chromium IME Enter keyCode 229 and sends plain Enter", () => {
    const onSend = vi.fn();
    const onDraftChange = vi.fn();
    render(
      <Composer
        draftSource={fixedDraftSource("你好")}
        onDraftChange={onDraftChange}
        onSend={onSend}
        submitDisabled={false}
      />
    );
    const textbox = screen.getByRole("textbox", { name: "AI prompt" });

    fireEvent.keyDown(textbox, { key: "Enter", keyCode: 229 });
    expect(onSend).not.toHaveBeenCalled();

    fireEvent.keyDown(textbox, { key: "Enter" });
    expect(onSend).toHaveBeenCalledWith("你好", { skills: [] });
  });

  it("does not mount attachment controls when the channel has no attachment action", () => {
    const view = render(
      <Composer
        draftSource={fixedDraftSource("")}
        onDraftChange={() => {}}
        onSend={() => {}}
        submitDisabled={false}
      />
    );

    expect(screen.queryByRole("button", { name: "Add attachment" })).toBeNull();
    expect(view.container.querySelector('input[type="file"]')).toBeNull();
    expect(screen.queryByTestId("ai-input-drop-overlay")).toBeNull();
    expect(screen.queryByRole("button", { name: "Full-access" })).toBeNull();
    expect(screen.queryByRole("button", { name: "Voice input" })).toBeNull();
    expect(screen.getByRole("button", { name: "Send message" })).toBeDisabled();
  });

  it("passes selected files to the channel attachment handler", () => {
    const onAttachFiles = vi.fn();
    const view = render(
      <Composer
        draftSource={fixedDraftSource("")}
        onAttachFiles={onAttachFiles}
        onDraftChange={() => {}}
        onSend={() => {}}
        submitDisabled={false}
      />
    );

    fireEvent.click(screen.getByRole("button", { name: "Add attachment" }));
    const input = view.container.querySelector<HTMLInputElement>('input[type="file"]');
    expect(input).not.toBeNull();
    const file = new File(["hello"], "report.txt", { type: "text/plain" });
    fireEvent.change(input!, { target: { files: [file] } });

    expect(onAttachFiles).toHaveBeenCalledWith([
      { data: file, name: "report.txt", size: 5 },
    ]);
  });

  it("turns a HEIC away with guidance when the host cannot transcode it", async () => {
    const actions = createActions();
    render(<Toaster />);
    const rendered = renderStatefulConversation(state(), actions);

    // The toolbar button only opens this hidden input; drive it directly.
    const input = await waitFor(() => {
      const element =
        rendered.container.querySelector<HTMLInputElement>('input[type="file"]');
      expect(element).not.toBeNull();
      return element!;
    });
    const heic = new File(["heic"], "IMG_0001.HEIC", { type: "image/heic" });
    const png = new File(["png"], "shot.png", { type: "image/png" });
    fireEvent.change(input, { target: { files: [heic, png] } });

    expect(actions.attachFiles).toHaveBeenCalledWith([
      { data: png, name: "shot.png", size: 3 },
    ]);
    expect(await screen.findByTestId("chat-heic-unsupported")).toHaveTextContent(
      "This browser doesn't support processing .heic image files"
    );
  });

  it("hands a HEIC to the channel untouched when the host transcodes it", async () => {
    const actions = { ...createActions(), transcodesImages: true };
    const rendered = renderStatefulConversation(state(), actions);

    const input = await waitFor(() => {
      const element =
        rendered.container.querySelector<HTMLInputElement>('input[type="file"]');
      expect(element).not.toBeNull();
      return element!;
    });
    const heic = new File(["heic"], "IMG_0001.HEIC", { type: "image/heic" });
    fireEvent.change(input, { target: { files: [heic] } });

    expect(actions.attachFiles).toHaveBeenCalledWith([
      { data: heic, name: "IMG_0001.HEIC", size: 4 },
    ]);
    expect(screen.queryByTestId("chat-heic-unsupported")).toBeNull();
  });

  it("attaches files dropped anywhere on the conversation, showing the composer's overlay", async () => {
    const actions = createActions();
    const rendered = renderStatefulConversation(state(), actions);
    const zone = await waitFor(() => {
      const element = rendered.container.querySelector<HTMLElement>(
        ".comma-chat-drop-zone"
      );
      expect(element).not.toBeNull();
      return element!;
    });
    const thread = zone.querySelector<HTMLElement>(".comma-chat-thread-zone");
    expect(thread).not.toBeNull();
    const file = new File(["png"], "shot.png", { type: "image/png" });
    const dataTransfer = { types: ["Files"], files: [file], dropEffect: "none" };

    const overlay = within(screen.getByTestId("ai-input-shell")).getByTestId(
      "ai-input-drop-overlay"
    );
    expect(screen.getAllByTestId("ai-input-drop-overlay")).toEqual([overlay]);
    fireEvent.dragEnter(thread!, { dataTransfer });
    expect(overlay).toHaveAttribute("data-drop-active", "true");

    fireEvent.drop(thread!, { dataTransfer });

    expect(actions.attachFiles).toHaveBeenCalledTimes(1);
    expect(actions.attachFiles).toHaveBeenCalledWith([
      { data: file, name: "shot.png", size: 3 },
    ]);
    expect(overlay).not.toHaveAttribute("data-drop-active");
  });

  it("leaves files dropped on a question card to its answer, with the composer's overlay down", async () => {
    const actions = {
      ...createActions(),
      answerQuestion: vi.fn(async () => undefined),
    };
    renderStatefulConversation(
      state({
        messages: [
          message("msg_question", "assistant", "Which plan?", {
            parts: [
              {
                kind: "question",
                messageId: "msg_question",
                prompt: "Which plan?",
                choices: [{ id: "c1", label: "Ship it" }],
                multiSelect: false,
                allowOther: true,
                state: { status: "open" },
              },
            ],
          }),
        ],
      }),
      actions
    );
    const card = await waitFor(() => {
      const element = document.querySelector<HTMLElement>(".comma-agent-card");
      expect(element).not.toBeNull();
      return element!;
    });
    const thread = document.querySelector<HTMLElement>(".comma-chat-thread-zone")!;
    const overlay = within(screen.getByTestId("ai-input-shell")).getByTestId(
      "ai-input-drop-overlay"
    );
    const file = new File(["png"], "shot.png", { type: "image/png" });
    const dataTransfer = { types: ["Files"], files: [file], dropEffect: "none" };

    fireEvent.dragEnter(thread, { dataTransfer });
    expect(overlay).toHaveAttribute("data-drop-active", "true");
    // Into the card: it enters the card, then leaves the thread around it.
    fireEvent.dragEnter(card, { dataTransfer });
    fireEvent.dragLeave(thread, { dataTransfer });
    expect(overlay).not.toHaveAttribute("data-drop-active");
    fireEvent.dragOver(card, { dataTransfer });
    fireEvent.drop(card, { dataTransfer });

    expect(actions.attachFiles).toHaveBeenCalledTimes(1);
    expect(actions.attachFiles).toHaveBeenCalledWith(
      [{ data: file, name: "shot.png", size: 3 }],
      "msg_question"
    );
    expect(overlay).not.toHaveAttribute("data-drop-active");
  });

  it("ends the composer's drop overlay when a drop inside the conversation is stopped", async () => {
    const actions = createActions();
    renderStatefulConversation(state(), actions);
    const thread = await waitFor(() => {
      const element = document.querySelector<HTMLElement>(".comma-chat-thread-zone");
      expect(element).not.toBeNull();
      return element!;
    });
    const overlay = within(screen.getByTestId("ai-input-shell")).getByTestId(
      "ai-input-drop-overlay"
    );
    const dataTransfer = { types: ["Files"], files: [], dropEffect: "none" };
    thread.addEventListener("drop", (event) => event.stopPropagation(), { once: true });

    fireEvent.dragEnter(thread, { dataTransfer });
    expect(overlay).toHaveAttribute("data-drop-active", "true");
    fireEvent.drop(thread, { dataTransfer });

    expect(overlay).not.toHaveAttribute("data-drop-active");
  });

  it.each([
    {
      name: "passes dropped files to the channel attachment handler",
      fileName: "dropped.txt",
      deliver: (file: File) =>
        fireEvent.drop(screen.getByTestId("ai-input-shell"), {
          dataTransfer: {
            types: ["Files"],
            files: [file],
          },
        }),
    },
    {
      name: "passes pasted files to the channel attachment handler",
      fileName: "pasted.txt",
      deliver: (file: File) =>
        fireEvent.paste(screen.getByRole("textbox", { name: "AI prompt" }), {
          clipboardData: {
            types: ["Files"],
            files: [file],
            getData: () => "pasted.txt",
          },
        }),
    },
  ])("$name", ({ deliver, fileName }) => {
    const onAttachFiles = vi.fn();
    render(
      <Composer
        draftSource={fixedDraftSource("")}
        onAttachFiles={onAttachFiles}
        onDraftChange={() => {}}
        onSend={() => {}}
        submitDisabled={false}
      />
    );

    const file = new File(["hello"], fileName, { type: "text/plain" });
    deliver(file);

    expect(onAttachFiles).toHaveBeenCalledWith([
      { data: file, name: fileName, size: 5 },
    ]);
  });

  it("leaves a text-only paste to the editor", () => {
    const onAttachFiles = vi.fn();
    const onDraftChange = vi.fn();
    render(
      <Composer
        draftSource={fixedDraftSource("")}
        onAttachFiles={onAttachFiles}
        onDraftChange={onDraftChange}
        onSend={() => {}}
        submitDisabled={false}
      />
    );

    const editor = screen.getByRole("textbox", { name: "AI prompt" });
    editor.focus();
    fireEvent.paste(editor, {
      clipboardData: {
        types: ["text/plain"],
        files: [],
        getData: () => "just text",
      },
    });

    expect(onAttachFiles).not.toHaveBeenCalled();
    expect(onDraftChange).toHaveBeenCalledWith("just text");
  });

  it("uses the native local-index picker when the channel provides it", () => {
    const onAttachFiles = vi.fn();
    const onPickAttachments = vi.fn();
    render(
      <Composer
        draftSource={fixedDraftSource("")}
        onAttachFiles={onAttachFiles}
        onDraftChange={vi.fn()}
        onPickAttachments={onPickAttachments}
        onSend={vi.fn()}
        submitDisabled={false}
      />
    );

    fireEvent.click(screen.getByRole("button", { name: "Add attachment" }));

    expect(onPickAttachments).toHaveBeenCalledOnce();
    expect(onAttachFiles).not.toHaveBeenCalled();
  });

  it("allows sending uploaded attachments without a text draft", () => {
    const onSend = vi.fn();
    render(
      <Composer
        draftSource={fixedDraftSource("")}
        draftAttachments={[
          {
            error: undefined,
            id: "att_1",
            isImage: false,
            name: "report.txt",
            path: "/uploads/1-report.txt",
            size: 5,
            status: "uploaded",
          },
        ]}
        onDraftChange={() => {}}
        onSend={onSend}
        submitDisabled={false}
      />
    );

    fireEvent.click(screen.getByRole("button", { name: "Send message" }));
    expect(onSend).toHaveBeenCalledWith("", { skills: [] });
  });

  it("guards Safari compositionend before Enter within the 100ms window", () => {
    const onSend = vi.fn();
    render(
      <Composer
        draftSource={fixedDraftSource("风险")}
        onDraftChange={() => {}}
        onSend={onSend}
        submitDisabled={false}
      />
    );
    const textbox = screen.getByRole("textbox", { name: "AI prompt" });

    fireEvent.compositionEnd(textbox);
    fireEvent.keyDown(textbox, { key: "Enter" });
    expect(onSend).not.toHaveBeenCalled();

    vi.advanceTimersByTime(101);
    fireEvent.keyDown(textbox, { key: "Enter" });
    expect(onSend).toHaveBeenCalledWith("风险", { skills: [] });
  });

  it("preserves the focused editor and caret when workspace skills load", () => {
    const onDraftChange = vi.fn();
    const onSend = vi.fn();
    const renderComposer = (skills: CommaSkill[]) => (
      <Composer
        draftSource={fixedDraftSource("review this")}
        onDraftChange={onDraftChange}
        onSend={onSend}
        skills={skills}
        submitDisabled={false}
      />
    );
    const view = render(renderComposer([]));
    const textbox = screen.getByRole("textbox", { name: "AI prompt" });

    setComposerCaret(textbox, 6);
    expect(textbox).toHaveFocus();
    expect(getComposerCaret(textbox)).toBe(6);

    view.rerender(renderComposer(composerSkills));
    const loadedTextbox = screen.getByRole("textbox", { name: "AI prompt" });

    expect(loadedTextbox).toBe(textbox);
    expect(loadedTextbox).toHaveFocus();
    expect(getComposerCaret(loadedTextbox)).toBe(6);
  });

  it("opens a skill menu, selects with keyboard, and submits selected skills", async () => {
    const onSend = vi.fn();
    render(<ComposerHarness onSend={onSend} skills={composerSkills} />);
    const textbox = screen.getByRole("textbox", { name: "AI prompt" });

    typeIntoComposerRichEditor(textbox, "你好 /");
    expect(screen.getByRole("listbox", { name: "Skills" })).toBeVisible();
    expect(screen.getAllByRole("option")).toHaveLength(2);

    fireEvent.keyDown(textbox, { key: "ArrowDown" });
    expect(screen.getByRole("option", { name: /Code Review/ })).toHaveAttribute(
      "aria-selected",
      "true"
    );

    fireEvent.keyDown(textbox, { key: "Enter" });
    expect(onSend).not.toHaveBeenCalled();
    await waitFor(() =>
      expect(textbox.querySelector("[data-ai-input-token]")).toHaveTextContent(
        "Code Review"
      )
    );

    fireEvent.keyDown(textbox, { key: "Enter" });
    expect(onSend).toHaveBeenCalledWith("你好 /code-review ", {
      skills: [{ location: "/.runtime/skills/code-review/SKILL.md" }],
    });
  });

  it("leaves miniskills out of the skill menu", () => {
    render(
      <ComposerHarness
        onSend={vi.fn()}
        skills={[
          ...composerSkills,
          {
            skill_id: "taobao",
            name: "Taobao",
            description: "Shop on Taobao",
            location: "/.runtime/skills/taobao/SKILL.md",
            activation: "per-message",
          },
        ]}
      />
    );
    const textbox = screen.getByRole("textbox", { name: "AI prompt" });

    typeIntoComposerRichEditor(textbox, "/");
    expect(screen.getByRole("listbox", { name: "Skills" })).toBeVisible();
    expect(screen.getAllByRole("option").map((option) => option.textContent)).toEqual([
      expect.stringContaining("Weekly Summary"),
      expect.stringContaining("Code Review"),
    ]);
  });

  it.each([
    ["Computer use", "/computer", "/computer-use "],
    ["Browser use", "/browser", "/browser-use "],
    ["New task", "/new", "/new-task "],
    ["New app", "/new-app", "/mini-app-builder "],
  ])(
    "lists the built-in %s skill as a tool with its icon",
    async (label, query, sent) => {
      const onSend = vi.fn();
      render(
        <ComposerHarness onSend={onSend} skills={[...toolSkills, ...composerSkills]} />
      );
      const textbox = screen.getByRole("textbox", { name: "AI prompt" });

      typeIntoComposerRichEditor(textbox, "/");
      expect(screen.getAllByRole("option").map((option) => option.textContent)).toEqual(
        [
          expect.stringContaining("Computer use"),
          expect.stringContaining("Browser use"),
          expect.stringContaining("New task"),
          expect.stringContaining("New app"),
          expect.stringContaining("Weekly Summary"),
          expect.stringContaining("Code Review"),
        ]
      );

      typeIntoComposerRichEditor(textbox, query);
      const option = screen.getByRole("option", { name: new RegExp(label) });
      expect(option).toHaveAttribute("aria-selected", "true");
      expect(option.querySelector("svg")).not.toBeNull();

      fireEvent.keyDown(textbox, { key: "Enter" });
      await waitFor(() =>
        expect(textbox.querySelector("[data-ai-input-token]")).toHaveTextContent(label)
      );
      fireEvent.keyDown(textbox, { key: "Enter" });
      expect(onSend).toHaveBeenCalledWith(sent, {
        skills: [{ location: `/.runtime/skills/${sent.slice(1, -1)}/SKILL.md` }],
      });
    }
  );

  it("keeps menu keys out of IME confirmation and Escape closes without blur", () => {
    const onSend = vi.fn();
    render(<ComposerHarness onSend={onSend} skills={composerSkills} />);
    const textbox = screen.getByRole("textbox", { name: "AI prompt" });

    typeIntoComposerRichEditor(textbox, "/");
    expect(screen.getByRole("listbox", { name: "Skills" })).toBeVisible();

    fireEvent.keyDown(textbox, { key: "Enter", keyCode: 229 });
    expect(onSend).not.toHaveBeenCalled();
    expect(textbox).toHaveTextContent("/");

    fireEvent.keyDown(textbox, { key: "Escape" });
    expect(screen.queryByRole("listbox", { name: "Skills" })).toBeNull();
    fireEvent.keyDown(textbox, { key: "Enter" });
    expect(onSend).toHaveBeenCalledWith("/", { skills: [] });
  });

  it("inserts @plugin as a rich token while submitting its plain representation", () => {
    const onSend = vi.fn();
    render(
      <ComposerHarness
        mentionSources={{
          models: { items: [], status: "ready" },
          requests: { items: [], status: "ready" },
          drive: { items: [], status: "ready" },
          plugins: {
            items: [{ id: "codex", name: "Codex", summary: "Write and review code" }],
            status: "ready",
          },
          routines: { items: [], status: "ready" },
          tasks: { items: [], status: "ready" },
        }}
        onSend={onSend}
        skills={[]}
      />
    );
    const textbox = screen.getByRole("textbox", { name: "AI prompt" });

    typeIntoComposerRichEditor(textbox, "Use @cod");
    expect(screen.getByRole("listbox", { name: "Mentions" })).toBeVisible();
    fireEvent.keyDown(textbox, { key: "Enter" });

    expect(textbox.querySelector("[data-ai-input-token]")).toHaveTextContent("Codex");
    fireEvent.keyDown(textbox, { key: "Enter" });
    expect(onSend).toHaveBeenCalledWith("Use @codex ", { skills: [] });
  });

  it("names a model through @ in the Router chat, with its default effort or one chosen", () => {
    const onSend = vi.fn();
    render(
      <ComposerHarness
        mentionSources={{
          models: {
            items: [
              {
                id: "gpt-5.5",
                name: "GPT 5.5",
                vendor: "openai",
                efforts: ["low", "medium", "high"],
              },
            ],
            status: "ready",
          },
          requests: { items: [], status: "ready" },
          drive: { items: [], status: "ready" },
          plugins: { items: [], status: "ready" },
          routines: { items: [], status: "ready" },
          tasks: { items: [], status: "ready" },
        }}
        onSend={onSend}
        skills={[]}
      />
    );
    const textbox = screen.getByRole("textbox", { name: "AI prompt" });

    // A search lists the model itself: Enter takes it at its default effort.
    typeIntoComposerRichEditor(textbox, "Draft the notes @gpt");
    expect(screen.getByRole("option", { name: /GPT 5\.5/ })).toBeVisible();
    fireEvent.keyDown(textbox, { key: "Enter" });
    expect(textbox.querySelector("[data-ai-input-token]")).toHaveTextContent("GPT 5.5");
    fireEvent.keyDown(textbox, { key: "Enter" });
    expect(onSend).toHaveBeenLastCalledWith(
      "Draft the notes [GPT 5.5](comma:model/gpt-5.5) ",
      {
        skills: [],
      }
    );

    // ArrowRight steps into its efforts; one chosen travels with it.
    typeIntoComposerRichEditor(textbox, "Review it @gpt");
    fireEvent.keyDown(textbox, { key: "ArrowRight" });
    fireEvent.mouseDown(screen.getByRole("option", { name: "high" }));
    expect(textbox.querySelector("[data-ai-input-token]")).toHaveTextContent(
      "GPT 5.5 · high"
    );
    fireEvent.keyDown(textbox, { key: "Enter" });
    expect(onSend).toHaveBeenLastCalledWith(
      "Review it [GPT 5.5 · high](comma:model/gpt-5.5?effort=high) ",
      { skills: [] }
    );

    // With nothing typed the models sit under their vendor, efforts beside them.
    typeIntoComposerRichEditor(textbox, "Plan it @");
    expect(screen.queryByRole("option", { name: /GPT 5\.5/ })).toBeNull();
    fireEvent.mouseDown(screen.getByRole("option", { name: "OpenAI" }));
    fireEvent.keyDown(screen.getByRole("combobox", { name: "OpenAI" }), {
      key: "ArrowRight",
    });
    expect(
      screen.getByRole("combobox", { name: "GPT 5.5 · Thinking effort" })
    ).toHaveFocus();
    fireEvent.mouseDown(screen.getByRole("option", { name: "medium" }));
    fireEvent.keyDown(textbox, { key: "Enter" });
    expect(onSend).toHaveBeenLastCalledWith(
      "Plan it [GPT 5.5 · medium](comma:model/gpt-5.5?effort=medium) ",
      { skills: [] }
    );
  });

  it("names a person through @ in the Router chat to send them a request, never one whose limit is reached", () => {
    const onSend = vi.fn();
    render(
      <ComposerHarness
        mentionSources={{
          models: { items: [], status: "ready" },
          requests: {
            items: [
              { grantId: "trg_cat", name: "CatsJuice", workspace: "Cats", full: false },
              { grantId: "trg_bo", name: "Bo", workspace: "Bo's", full: true },
            ],
            status: "ready",
          },
          drive: { items: [], status: "ready" },
          plugins: { items: [], status: "ready" },
          routines: { items: [], status: "ready" },
          tasks: { items: [], status: "ready" },
        }}
        onSend={onSend}
        skills={[]}
      />
    );
    const textbox = screen.getByRole("textbox", { name: "AI prompt" });

    // One who can take no request now is not offered.
    typeIntoComposerRichEditor(textbox, "@bo");
    expect(screen.queryByRole("option", { name: /Bo/ })).toBeNull();
    typeIntoComposerRichEditor(textbox, "Review the deck @cats");
    fireEvent.keyDown(textbox, { key: "Enter" });
    expect(textbox.querySelector("[data-ai-input-token]")).toHaveTextContent(
      "CatsJuice"
    );
    fireEvent.keyDown(textbox, { key: "Enter" });
    expect(onSend).toHaveBeenLastCalledWith(
      "Review the deck [CatsJuice](comma:request/trg_cat) ",
      { skills: [] }
    );
  });

  it("groups Collaborate and Request their Comma under People with a second-level choice per person", () => {
    const onSend = vi.fn();
    render(
      <ComposerHarness
        mentionSources={{
          models: { items: [], status: "ready" },
          shares: {
            items: [
              { userId: "usr_cat", name: "CatsJuice", email: "cats@cue.surf" },
              { userId: "usr_px", name: "Peng Xiao", email: "px@cue.surf" },
            ],
            status: "ready",
          },
          requests: {
            items: [
              {
                grantId: "trg_px",
                userId: "usr_px",
                name: "Peng Xiao",
                workspace: "Peng's",
                full: false,
              },
              {
                grantId: "trg_cat",
                userId: "usr_cat",
                name: "CatsJuice",
                workspace: "Cats",
                full: false,
              },
            ],
            status: "ready",
          },
          drive: { items: [], status: "ready" },
          plugins: { items: [], status: "ready" },
          routines: { items: [], status: "ready" },
          tasks: { items: [], status: "ready" },
        }}
        onSend={onSend}
        skills={[]}
      />
    );
    const textbox = screen.getByRole("textbox", { name: "AI prompt" });

    // Both lists collapse into one People section, once per person.
    typeIntoComposerRichEditor(textbox, "@");
    expect(screen.getByText("People")).toBeVisible();
    expect(screen.queryByText("Collaborate")).toBeNull();
    expect(screen.queryByText("Request their Comma")).toBeNull();
    expect(screen.getAllByRole("option", { name: "CatsJuice" })).toHaveLength(1);
    expect(screen.getAllByRole("option", { name: "Peng Xiao" })).toHaveLength(1);

    // Choosing a person opens the second-level Collaborate / Request menu.
    fireEvent.mouseDown(screen.getByRole("option", { name: "CatsJuice" }));
    expect(screen.getByRole("combobox", { name: "CatsJuice" })).toHaveFocus();
    expect(screen.getByRole("option", { name: "Collaborate" })).toBeVisible();
    expect(screen.getByRole("option", { name: "Request their Comma" })).toBeVisible();
    fireEvent.mouseDown(screen.getByRole("option", { name: "Collaborate" }));
    expect(textbox.querySelector("[data-ai-input-token]")).toHaveTextContent(
      "CatsJuice"
    );
    fireEvent.keyDown(textbox, { key: "Enter" });
    expect(onSend).toHaveBeenLastCalledWith("[CatsJuice](comma:share/usr_cat) ", {
      skills: [],
    });

    // Picking Request their Comma from the second level serializes as a request mention.
    typeIntoComposerRichEditor(textbox, "Ask @peng");
    fireEvent.keyDown(textbox, { key: "Enter" });
    expect(screen.getByRole("combobox", { name: "Peng Xiao" })).toHaveFocus();
    fireEvent.mouseDown(screen.getByRole("option", { name: "Request their Comma" }));
    fireEvent.keyDown(textbox, { key: "Enter" });
    expect(onSend).toHaveBeenLastCalledWith("Ask [Peng Xiao](comma:request/trg_px) ", {
      skills: [],
    });
  });

  it("mentions a Task through @ and serializes it as an agent-readable link", () => {
    const onSend = vi.fn();
    render(
      <ComposerHarness
        mentionSources={{
          models: { items: [], status: "ready" },
          requests: { items: [], status: "ready" },
          drive: { items: [], status: "ready" },
          plugins: { items: [], status: "ready" },
          routines: { items: [], status: "ready" },
          tasks: {
            items: [
              {
                conversationId: "cnv1_task123",
                statusBucket: "in_progress",
                title: "Fix login flow",
                updatedAt: 10,
              },
            ],
            status: "ready",
          },
        }}
        onSend={onSend}
        skills={[]}
      />
    );
    const textbox = screen.getByRole("textbox", { name: "AI prompt" });

    typeIntoComposerRichEditor(textbox, "Check @fix");
    expect(screen.getByRole("listbox", { name: "Mentions" })).toBeVisible();
    expect(screen.getByText("Tasks")).toBeVisible();
    fireEvent.keyDown(textbox, { key: "Enter" });

    expect(textbox.querySelector("[data-ai-input-token]")).toHaveTextContent(
      "Fix login flow"
    );
    fireEvent.keyDown(textbox, { key: "Enter" });
    expect(onSend).toHaveBeenCalledWith(
      "Check [Fix login flow](comma:task/cnv1_task123) ",
      { skills: [] }
    );
  });

  it("caps @ Tasks at 5 rows and opens View more to search and pick older Tasks", async () => {
    const onSend = vi.fn();
    const tasks = Array.from({ length: 8 }, (_, index) => ({
      conversationId: `cnv1_task_${index + 1}`,
      statusBucket: index < 2 ? ("in_progress" as const) : ("done" as const),
      title: `Task item ${index + 1}`,
      updatedAt: 100 - index,
    }));
    render(
      <ComposerHarness
        mentionSources={{
          models: { items: [], status: "ready" },
          requests: { items: [], status: "ready" },
          drive: { items: [], status: "ready" },
          plugins: { items: [], status: "ready" },
          routines: { items: [], status: "ready" },
          tasks: { items: tasks, status: "ready" },
        }}
        onSend={onSend}
        skills={[]}
      />
    );
    const textbox = screen.getByRole("textbox", { name: "AI prompt" });

    typeIntoComposerRichEditor(textbox, "@");
    const list = screen.getByRole("listbox", { name: "Mentions" });
    expect(
      within(list)
        .getAllByRole("option")
        .map((option) => option.textContent)
    ).toEqual([
      "Task item 1",
      "Task item 2",
      "Task item 3",
      "Task item 4",
      "Task item 5",
      "View more",
    ]);

    // Typing an unmatched query hides the Tasks section cleanly so No results still shows.
    typeIntoComposerRichEditor(textbox, "@zzz");
    expect(screen.getByTestId("ai-input-menu-no-results")).toHaveTextContent(
      "No results"
    );

    typeIntoComposerRichEditor(textbox, "@");
    fireEvent.mouseDown(screen.getByRole("option", { name: "View more" }));
    const panel = screen.getByRole("dialog", { name: "Tasks" });
    const search = within(panel).getByRole("combobox", { name: "Tasks" });
    await waitFor(() => expect(search).toHaveFocus());
    expect(within(panel).getAllByRole("option")).toHaveLength(8);

    fireEvent.change(search, { target: { value: "item 7" } });
    await waitFor(() => expect(within(panel).getAllByRole("option")).toHaveLength(1));
    fireEvent.mouseDown(within(panel).getByRole("option", { name: "Task item 7" }));

    expect(textbox.querySelector("[data-ai-input-token]")).toHaveTextContent(
      "Task item 7"
    );
    fireEvent.keyDown(textbox, { key: "Enter" });
    expect(onSend).toHaveBeenCalledWith("[Task item 7](comma:task/cnv1_task_7) ", {
      skills: [],
    });
  });

  it("answers / with the panel's No results state when no skills exist", () => {
    const onSend = vi.fn();
    render(<ComposerHarness onSend={onSend} skills={[]} />);
    const textbox = screen.getByRole("textbox", { name: "AI prompt" });

    typeIntoComposerRichEditor(textbox, "/");
    expect(screen.getByRole("listbox", { name: "Skills" })).toBeVisible();
    expect(screen.getByTestId("ai-input-menu-no-results")).toHaveTextContent(
      "No results"
    );
  });

  it("shows No results when an @ query matches nothing", () => {
    const onSend = vi.fn();
    render(
      <ComposerHarness
        mentionSources={{
          models: { items: [], status: "ready" },
          requests: { items: [], status: "ready" },
          drive: { items: [], status: "ready" },
          plugins: { items: [], status: "ready" },
          routines: { items: [], status: "ready" },
          tasks: { items: [], status: "ready" },
        }}
        onSend={onSend}
        skills={[]}
      />
    );
    const textbox = screen.getByRole("textbox", { name: "AI prompt" });

    typeIntoComposerRichEditor(textbox, "@zzz");
    expect(screen.getByRole("listbox", { name: "Mentions" })).toBeVisible();
    expect(screen.getByTestId("ai-input-menu-no-results")).toHaveTextContent(
      "No results"
    );

    // Enter falls through to a normal submit when nothing is selectable.
    fireEvent.keyDown(textbox, { key: "Enter" });
    expect(onSend).toHaveBeenCalledWith("@zzz", { skills: [] });
  });

  it("scrolls keyboard-selected options into view but never hover-selected ones", () => {
    // Every row sits 108px below the end of the 320px list, so each reveal moves the list by that much.
    stubProperty(HTMLElement.prototype, "getBoundingClientRect", {
      value(this: HTMLElement) {
        return this.getAttribute("role") === "option"
          ? new DOMRect(0, 400, 300, 28)
          : new DOMRect(0, 0, 300, 320);
      },
      writable: true,
    });
    render(
      <ComposerHarness
        mentionSources={{
          models: { items: [], status: "ready" },
          requests: { items: [], status: "ready" },
          drive: { items: [], status: "ready" },
          plugins: { items: [], status: "ready" },
          routines: { items: [], status: "ready" },
          tasks: {
            items: [
              {
                conversationId: "cnv1_a",
                statusBucket: "done",
                title: "Alpha task",
                updatedAt: 3,
              },
              {
                conversationId: "cnv1_b",
                statusBucket: "done",
                title: "Beta task",
                updatedAt: 2,
              },
              {
                conversationId: "cnv1_c",
                statusBucket: "done",
                title: "Gamma task",
                updatedAt: 1,
              },
            ],
            status: "ready",
          },
        }}
        onSend={vi.fn()}
        skills={[]}
      />
    );
    const textbox = screen.getByRole("textbox", { name: "AI prompt" });

    typeIntoComposerRichEditor(textbox, "@");
    expect(screen.getByRole("listbox", { name: "Mentions" })).toBeVisible();
    const list = screen
      .getByRole("option", { name: /Beta task/ })
      .closest<HTMLElement>('[data-slot="scroll-area-viewport"]')!;
    const baseline = list.scrollTop;

    // Actual pointer movement selects without scrolling; rows moving beneath
    // a stationary pointer do not select. Arrow keys still reveal their target.
    fireEvent.pointerMove(screen.getByRole("option", { name: /Beta task/ }), {
      pointerType: "mouse",
      clientX: 40,
      clientY: 80,
      movementX: 1,
      movementY: 1,
    });
    expect(screen.getByRole("option", { name: /Beta task/ })).toHaveAttribute(
      "aria-selected",
      "true"
    );
    expect(list.scrollTop).toBe(baseline);

    fireEvent.keyDown(textbox, { key: "ArrowDown" });
    expect(screen.getByRole("option", { name: /Gamma task/ })).toHaveAttribute(
      "aria-selected",
      "true"
    );
    expect(list.scrollTop).toBe(baseline + 108);
  });

  it("keeps the @ panel open and filtering through an IME composition", () => {
    const onSend = vi.fn();
    render(
      <ComposerHarness
        mentionSources={{
          models: { items: [], status: "ready" },
          requests: { items: [], status: "ready" },
          drive: { items: [], status: "ready" },
          plugins: { items: [], status: "ready" },
          routines: { items: [], status: "ready" },
          tasks: {
            items: [
              {
                conversationId: "cnv1_zh",
                statusBucket: "in_progress",
                title: "翻译这句话",
                updatedAt: 20,
              },
              {
                conversationId: "cnv1_en",
                statusBucket: "done",
                title: "Fix login flow",
                updatedAt: 10,
              },
            ],
            status: "ready",
          },
        }}
        onSend={onSend}
        skills={[]}
      />
    );
    const textbox = screen.getByRole("textbox", { name: "AI prompt" });

    typeIntoComposerRichEditor(textbox, "@");
    expect(screen.getByRole("listbox", { name: "Mentions" })).toBeVisible();
    expect(screen.getAllByRole("option")).toHaveLength(2);

    // A CJK composition ("fan" → 翻) refines the query without closing the
    // panel; the editor value itself must not commit mid-composition.
    fireEvent.compositionStart(textbox);
    textbox.textContent = "@翻";
    setComposerCaret(textbox, 2);
    fireEvent.input(textbox, { data: "翻", inputType: "insertCompositionText" });

    const menu = screen.getByRole("listbox", { name: "Mentions" });
    expect(menu).toBeVisible();
    expect(screen.getByRole("option", { name: /翻译这句话/ })).toBeVisible();
    expect(screen.queryByRole("option", { name: /Fix login flow/ })).toBeNull();

    // Selection stays blocked while the composition is live.
    fireEvent.mouseDown(screen.getByRole("option", { name: /翻译这句话/ }));
    expect(textbox.querySelector("[data-ai-input-token]")).toBeNull();

    fireEvent.compositionEnd(textbox, { data: "翻" });
    expect(screen.getByRole("listbox", { name: "Mentions" })).toBeVisible();

    fireEvent.mouseDown(screen.getByRole("option", { name: /翻译这句话/ }));
    expect(textbox.querySelector("[data-ai-input-token]")).toHaveTextContent(
      "翻译这句话"
    );

    // Step past the IME confirmation window so Enter reads as a submit.
    const nowSpy = vi.spyOn(Date, "now").mockReturnValue(Date.now() + 200);
    try {
      fireEvent.keyDown(textbox, { key: "Enter" });
    } finally {
      nowSpy.mockRestore();
    }
    expect(onSend).toHaveBeenCalledWith("[翻译这句话](comma:task/cnv1_zh) ", {
      skills: [],
    });
  });

  it("triggers the menus from fullwidth ＠ and ／ and consumes the alias on select", () => {
    const onSend = vi.fn();
    render(
      <ComposerHarness
        mentionSources={{
          models: { items: [], status: "ready" },
          requests: { items: [], status: "ready" },
          drive: { items: [], status: "ready" },
          plugins: { items: [], status: "ready" },
          routines: { items: [], status: "ready" },
          tasks: {
            items: [
              {
                conversationId: "cnv1_task123",
                statusBucket: "in_progress",
                title: "Fix login flow",
                updatedAt: 10,
              },
            ],
            status: "ready",
          },
        }}
        onSend={onSend}
        skills={composerSkills}
      />
    );
    const textbox = screen.getByRole("textbox", { name: "AI prompt" });

    typeIntoComposerRichEditor(textbox, "／code");
    expect(screen.getByRole("listbox", { name: "Skills" })).toBeVisible();

    typeIntoComposerRichEditor(textbox, "看 ＠fix");
    expect(screen.getByRole("listbox", { name: "Mentions" })).toBeVisible();
    fireEvent.keyDown(textbox, { key: "Enter" });

    expect(textbox.querySelector("[data-ai-input-token]")).toHaveTextContent(
      "Fix login flow"
    );
    fireEvent.keyDown(textbox, { key: "Enter" });
    // The fullwidth alias is replaced along with the query.
    expect(onSend).toHaveBeenCalledWith(
      "看 [Fix login flow](comma:task/cnv1_task123) ",
      {
        skills: [],
      }
    );
  });
});

const composerSkills: CommaSkill[] = [
  {
    skill_id: "weekly-summary",
    name: "Weekly Summary",
    description: "Summarize meetings",
    location: "/.runtime/skills/weekly-summary/SKILL.md",
  },
  {
    skill_id: "code-review",
    name: "Code Review",
    description: "Review pull requests",
    location: "/.runtime/skills/code-review/SKILL.md",
  },
];

const toolSkills: CommaSkill[] = [
  "computer-use",
  "browser-use",
  "new-task",
  "mini-app-builder",
].map((skillId) => ({
  skill_id: skillId,
  name: skillId,
  description: `Built-in ${skillId}`,
  location: `/.runtime/skills/${skillId}/SKILL.md`,
  source: "builtin",
}));

function ComposerHarness({
  mentionSources,
  onAttachFiles,
  onSend,
  skills,
  workerMention,
}: {
  mentionSources?: ComposerMentionSources;
  onAttachFiles?: (files: AttachmentUploadInput[]) => void;
  onSend: (draft: string, options: { skills: { location: string }[] }) => void;
  skills: CommaSkill[];
  workerMention?: boolean;
}) {
  const [draft, setDraft] = useState("");
  return (
    <Composer
      draftSource={fixedDraftSource(draft)}
      {...(mentionSources ? { mentionSources } : {})}
      {...(onAttachFiles ? { onAttachFiles } : {})}
      {...(workerMention ? { workerMention } : {})}
      onDraftChange={setDraft}
      onSend={onSend}
      skills={skills}
      submitDisabled={false}
    />
  );
}

function typeIntoComposerRichEditor(editor: HTMLElement, text: string) {
  editor.textContent = text;
  const textNode = editor.firstChild;
  if (!textNode) throw new Error("expected composer editor text node");
  const range = document.createRange();
  range.setStart(textNode, text.length);
  range.collapse(true);
  const selection = window.getSelection();
  selection?.removeAllRanges();
  selection?.addRange(range);
  fireEvent.input(editor, { inputType: "insertText", data: text.at(-1) });
}

function setComposerCaret(editor: HTMLElement, offset: number) {
  editor.focus();
  if (editor instanceof HTMLTextAreaElement) {
    editor.setSelectionRange(offset, offset);
    return;
  }

  const textNode = editor.firstChild;
  if (!textNode) throw new Error("expected composer editor text node");
  const range = document.createRange();
  range.setStart(textNode, offset);
  range.collapse(true);
  const selection = window.getSelection();
  selection?.removeAllRanges();
  selection?.addRange(range);
}

function getComposerCaret(editor: HTMLElement) {
  if (editor instanceof HTMLTextAreaElement) {
    return editor.selectionStart;
  }

  const selection = window.getSelection();
  if (!selection || selection.rangeCount === 0) return null;
  const range = selection.getRangeAt(0).cloneRange();
  const prefix = range.cloneRange();
  prefix.selectNodeContents(editor);
  prefix.setEnd(range.endContainer, range.endOffset);
  return prefix.toString().length;
}

/** A core whose Task summary of `conversation` says it is a Loop Task with `loop`. */
function loopSummaryCore(
  conversation: NonNullable<ConversationChannelState["conversation"]>,
  loop: TaskLoop
) {
  return createScriptedCore({
    values: (topic) =>
      topic.topic === "taskSummaries"
        ? {
            summaries: [
              {
                group_id: conversation.group_id,
                id: conversation.id,
                kind: "agent_task",
                loop,
                status: conversation.status,
                title: conversation.title,
                updated_at: conversation.updated_at,
              },
            ],
          }
        : undefined,
  });
}

function createActions(): ConversationViewActions {
  return {
    attachFiles: vi.fn(),
    discard: vi.fn(),
    refresh: vi.fn(),
    removeAttachment: vi.fn(),
    retry: vi.fn(),
    retryAttachment: vi.fn(),
    send: vi.fn(),
    setDraft: vi.fn(),
  };
}

function SendLifecycleHarness({ onSend }: { onSend: (text: string) => void }) {
  const [viewState, setViewState] = useState(
    state({ draft: "Ship renderer parity", messages: [] })
  );
  const actions: ConversationViewActions = {
    attachFiles: vi.fn(),
    discard: vi.fn(),
    refresh: vi.fn(),
    removeAttachment: vi.fn(),
    retry: vi.fn(),
    retryAttachment: vi.fn(),
    send: (text) => {
      onSend(text);
      setViewState((current) => {
        const pending = pendingSend(
          `req_send_${current.pending.length + 1}`,
          text,
          "sending"
        );
        return state({
          ...current,
          awaitingReply: true,
          awaitingSince: current.awaitingSince ?? Date.now(),
          awaitingTurnKey: pending.clientRequestId,
          draft: "",
          messages: [...current.messages, pendingMessage(pending)],
          pending: [...current.pending, pending],
        });
      });
    },
    setDraft: (draft) => setViewState((current) => ({ ...current, draft })),
  };

  return (
    <ConversationViewWithDraft
      actions={actions}
      state={viewState}
      groupId="grp_1"
      workspaceId="wsp_1"
    />
  );
}

function StreamingLifecycleHarness({
  onDraftChange,
  onSend,
}: {
  onDraftChange: (draft: string) => void;
  onSend: (text: string, options?: { skills?: { location: string }[] }) => void;
}) {
  const [viewState, setViewState] = useState(
    state({
      assistantDraft: {
        conversationId: "cnv_1",
        draftId: "draft_streaming",
        responseKey: "rsp_streaming",
        sourceMessageIds: ["msg_streaming_user"],
        status: "streaming",
        text: "Streaming answer",
      },
      awaitingReply: false,
      draft: "Another thought",
      messages: [message("msg_streaming_user", "user", "Prompt")],
    })
  );
  const actions: ConversationViewActions = {
    attachFiles: vi.fn(),
    discard: vi.fn(),
    refresh: vi.fn(),
    removeAttachment: vi.fn(),
    retry: vi.fn(),
    retryAttachment: vi.fn(),
    send: (text, options) => {
      onSend(text, options);
      setViewState((current) => ({ ...current, draft: "" }));
    },
    setDraft: (draft) => {
      onDraftChange(draft);
      setViewState((current) => ({ ...current, draft }));
    },
  };

  return (
    <ConversationViewWithDraft
      actions={actions}
      state={viewState}
      groupId="grp_1"
      workspaceId="wsp_1"
    />
  );
}

function failedImageAttachment(id: string, name: string) {
  return {
    error: "Reconnect this workspace's Comma station.",
    id,
    isImage: true,
    name,
    path: undefined,
    size: 1_024,
    status: "failed" as const,
  };
}

function renderConversation(...args: Parameters<typeof conversationTree>) {
  return render(conversationTree(...args));
}

function conversationTree(
  element: ReactElement,
  wrap: (ui: ReactElement) => ReactNode = (ui) => ui
) {
  const rootRoute = createRootRoute({
    component: Outlet,
  });
  const conversationRoute = createRoute({
    getParentRoute: () => rootRoute,
    path: "/",
    component: () => element,
  });
  const inboxRoute = createRoute({
    getParentRoute: () => rootRoute,
    path: "/inbox",
    component: () => null,
  });
  const targetConversationRoute = createRoute({
    getParentRoute: () => rootRoute,
    path: "/inbox/$workspaceId/$groupId/$conversationId",
    component: TargetConversationRoute,
  });
  const targetTaskRoute = createRoute({
    getParentRoute: () => rootRoute,
    path: "/tasks/$workspaceId/$groupId/$conversationId",
    component: TargetConversationRoute,
  });
  const router = createRouter({
    routeTree: rootRoute.addChildren([
      conversationRoute,
      inboxRoute,
      targetConversationRoute,
      targetTaskRoute,
    ]),
    history: createMemoryHistory({ initialEntries: ["/"] }),
  });

  return wrap(
    <>
      <RouterProvider router={router} />
      <Toaster />
    </>
  );
}

function DocumentTabs() {
  const sidebar = useChatSidebar();
  return (
    <output data-testid="document-tabs">
      {JSON.stringify(
        [...(sidebar.activeSession?.filePreviews ?? [])].map((preview) => [
          preview.source.messageId,
          preview.writer,
          sidebar.isOpen,
        ])
      )}
    </output>
  );
}
// One object, as a route's memoized host is: a new one each render registers the host again.
const documentTabsHost = {
  workspaceId: "wsp_1",
  groupId: "grp_1",
  conversationId: "cnv_1",
};
/** The chat's host, and the document tabs its sidebar holds. */
function DocumentTabsProbe() {
  useRegisterChatSidebarHost(documentTabsHost);
  return <DocumentTabs />;
}

function TargetConversationRoute() {
  return <div data-testid="routed-conversation">cnv_task</div>;
}

/** A ready sandbox that shows `usr_ada` its screen, as a Task's run says it. */
const sandboxPlace = (more: object) => ({
  place: {
    kind: "sandbox" as const,
    state: "ready",
    screenOwner: "usr_ada",
    screenDevice: "dev-sbx-cnv_task",
    ...more,
  },
  model: undefined,
});
const screenInline = () => screen.queryByTestId("coding-screen-inline");

function renderStatefulConversation(
  initialState: ConversationChannelState,
  actions = createActions(),
  variant: "home" | "rail" | "route" = "route"
) {
  let setViewState: ((next: ConversationChannelState) => void) | undefined;

  function RouteComponent() {
    const [viewState, setState] = useState(initialState);
    setViewState = setState;
    return (
      <ConversationViewWithDraft
        actions={actions}
        state={viewState}
        variant={variant}
      />
    );
  }

  const rootRoute = createRootRoute({
    component: Outlet,
  });
  const conversationRoute = createRoute({
    getParentRoute: () => rootRoute,
    path: "/",
    component: RouteComponent,
  });
  const inboxRoute = createRoute({
    getParentRoute: () => rootRoute,
    path: "/inbox",
    component: () => null,
  });
  const targetConversationRoute = createRoute({
    getParentRoute: () => rootRoute,
    path: "/inbox/$workspaceId/$groupId/$conversationId",
    component: () => null,
  });
  const router = createRouter({
    routeTree: rootRoute.addChildren([
      conversationRoute,
      inboxRoute,
      targetConversationRoute,
    ]),
    history: createMemoryHistory({ initialEntries: ["/"] }),
  });

  return {
    ...render(<RouterProvider router={router} />),
    setState: (next: ConversationChannelState) => {
      if (!setViewState) {
        throw new Error("Conversation route did not render.");
      }
      setViewState(next);
    },
  };
}

function setElementMetric(
  element: HTMLElement,
  key: "clientHeight" | "clientWidth" | "scrollHeight",
  value: number
) {
  Object.defineProperty(element, key, {
    configurable: true,
    value,
  });
}

function elementRect(top: number): DOMRect {
  return {
    bottom: top,
    height: 0,
    left: 0,
    right: 0,
    toJSON: () => ({}),
    top,
    width: 0,
    x: 0,
    y: top,
  };
}

async function waitForNamedImageSrc(name: string, src: string) {
  await waitFor(() => {
    const match = screen
      .getAllByRole("img", { name })
      .find((image) => image.getAttribute("src") === src);
    expect(match).toBeTruthy();
  });
}

function sizedElementRect(top: number, height: number): DOMRect {
  return {
    bottom: top + height,
    height,
    left: 0,
    right: 320,
    toJSON: () => ({}),
    top,
    width: 320,
    x: 0,
    y: top,
  };
}

function mockOutgoingBubbleGeometry() {
  const original = HTMLElement.prototype.getBoundingClientRect;
  return vi
    .spyOn(HTMLElement.prototype, "getBoundingClientRect")
    .mockImplementation(function (this: HTMLElement) {
      if (this.classList.contains("comma-chat-user-bubble")) {
        return {
          bottom: 264,
          height: 64,
          left: 400,
          right: 620,
          toJSON: () => ({}),
          top: 200,
          width: 220,
          x: 400,
          y: 200,
        };
      }
      return original.call(this);
    });
}

function queryViewport(container: HTMLElement) {
  const viewport = container.querySelector<HTMLElement>(
    '[data-slot="scroll-area-viewport"]'
  );
  expect(viewport).not.toBeNull();
  return viewport!;
}

function containerArticle(container: HTMLElement, messageId: string) {
  const article = container.querySelector<HTMLElement>(
    `[data-message-id="${messageId}"]`
  );
  expect(article).not.toBeNull();
  return article!;
}

function state(overrides: Partial<ConversationChannelState> = {}) {
  const value: ConversationChannelState = {
    activity: undefined,
    assistantDraft: undefined,
    awaitingReply: false,
    awaitingSince: undefined,
    awaitingTimedOut: false,
    connection: "live",
    conversation: {
      id: "cnv_1",
      group_id: "grp_1",
      kind: "user_chat",
      title: "整理本周会议纪要为周报",
      status: "completed",
    },
    draft: "",
    draftAttachments: [],
    errorKind: undefined,
    lastBackoffMs: 0,
    messages: [],
    pending: [],
    participantStatus: undefined,
    serverMessages: [],
    status: "ready",
    syncWarning: undefined,
    ...overrides,
  };
  const lastUser = value.messages.findLast((item) => item.role === "user");
  const awaitingTurnKey = lastUser
    ? (lastUser.clientRequestId ?? lastUser.messageId)
    : undefined;

  if (value.awaitingReply && value.awaitingTurnKey === undefined) {
    value.awaitingTurnKey = awaitingTurnKey;
  }

  if (value.activity) {
    const sourceMessageIds =
      value.activity.sourceMessageIds ??
      value.assistantDraft?.sourceMessageIds ??
      (lastUser ? [lastUser.messageId] : []);
    const responseKey =
      value.activity.responseKey ?? value.assistantDraft?.responseKey ?? "rsp-test";
    if (sourceMessageIds.length > 0) {
      value.activity = {
        ownerTurnKey:
          value.activity.ownerTurnKey ??
          initialResponseOwnerTurnKey(
            value.messages,
            visibleReplyIdentityKey(responseKey, sourceMessageIds),
            sourceMessageIds
          ),
        producerEpoch: value.activity.producerEpoch ?? "epoch-test",
        responseKey,
        sequence: value.activity.sequence ?? 1,
        sourceMessageIds,
        streamIncarnation: value.activity.streamIncarnation ?? 1,
        ...value.activity,
      };
    }
  }

  // The core's reading of the reply, as it sends it with the state.
  if (!overrides.reply) value.reply = replyState(value);
  return value;
}

function burstAssistantDraft(text: string, status: "streaming" | "completed") {
  return {
    conversationId: "cnv_1",
    draftId: "draft_burst",
    responseKey: "rsp_burst",
    sourceMessageIds: ["msg_burst_user"],
    status,
    text,
  };
}

function pendingSend(
  clientRequestId: string,
  text: string,
  status: PendingSend["status"]
): PendingSend {
  return {
    clientRequestId,
    createdAt: 1,
    error: "offline",
    skills: undefined,
    status,
    text,
  };
}

function pendingMessage(pending: PendingSend): ChatMessage {
  return {
    attachments: [],
    blocksKey: undefined,
    clientRequestId: pending.clientRequestId,
    createdAt: pending.createdAt,
    createdBy: undefined,
    delivery: pending.status === "failed" ? "failed" : "sending",
    error: pending.error,
    failureAction: pending.failureAction,
    messageId: `pending:${pending.clientRequestId}`,
    parts: [{ kind: "markdown", text: pending.text }],
    refs: [],
    role: "user",
    source: "pending",
    status: pending.status,
    text: pending.text,
  };
}

/** When the first of `datedTurns` was sent, in Unix milliseconds. */
const DATED_TURNS_START = 1_720_000_000_000;

/** `count` rounds of a question and its reply a minute apart, oldest first. */
function datedTurns(count: number): ChatMessage[] {
  return Array.from({ length: count }, (_, index) => {
    const askedAt = DATED_TURNS_START + index * 60_000;
    return [
      message(`msg_ask_${index}`, "user", `Where does item ${index} stand?`, {
        createdAt: askedAt,
      }),
      message(`msg_reply_${index}`, "assistant", `Item ${index} is on track.`, {
        createdAt: askedAt + 20_000,
      }),
    ];
  }).flat();
}

/** A label the Router proposed from `cnv_1`, as the Group's catalog keeps it. */
function labelProposal(
  id: string,
  proposal: Pick<TaskLabelProposal, "created_at" | "status">
): TaskLabelProposal {
  return {
    id,
    op: "create",
    payload: {
      labels: [{ color: "blue", description: "Rollout work.", name: "Rollout" }],
    },
    source_conversation_id: "cnv_1",
    ...(proposal.status === "approved"
      ? { application_status: "applied" as const }
      : {}),
    ...proposal,
  };
}

function historyTurns(count: number): ChatMessage[] {
  return Array.from({ length: count }, (_, index) =>
    message(`msg_hist_${index}`, "user", `round ${index}`)
  );
}

function mockScrollport(
  element: HTMLElement,
  metrics: { clientHeight: number; scrollHeight: number; scrollTop: number }
) {
  Object.defineProperty(element, "clientHeight", {
    configurable: true,
    get: () => metrics.clientHeight,
  });
  Object.defineProperty(element, "scrollHeight", {
    configurable: true,
    get: () => metrics.scrollHeight,
  });
  Object.defineProperty(element, "scrollTop", {
    configurable: true,
    value: metrics.scrollTop,
    writable: true,
  });
}

function message(
  messageId: string,
  role: string,
  text: string,
  overrides: Partial<ChatMessage> = {}
): ChatMessage {
  const base: ChatMessage = {
    attachments: [],
    blocksKey: undefined,
    clientRequestId: undefined,
    createdAt: 1,
    createdBy: undefined,
    delivery: "sent",
    error: undefined,
    messageId,
    parts: [{ kind: "markdown", text }],
    refs: [],
    role,
    source: "server",
    status: "completed",
    text,
  };
  const merged = { ...base, ...overrides, parts: overrides.parts ?? base.parts };
  // A person's message as the core reads it out of its wire text.
  // A person's message as the core reads it out of its wire text; an agent's as the core parses it.
  if (role === "user")
    return merged.platformSource || merged.display
      ? merged
      : { ...merged, display: decodeUserMessage(merged.text) };
  return merged.markdown
    ? merged
    : {
        ...merged,
        markdown: messageMarkdown(merged.parts ?? []) as ChatMessage["markdown"],
      };
}

/** Selects `[start, end)` of an element's first text node and settles it. */
function selectChatText(
  element: HTMLElement,
  start: number,
  end: number,
  options: { backward?: boolean; clickCount?: number } = {}
) {
  // The first text inside it: a title wraps its text in a swap layer.
  const textNode = document.createTreeWalker(element, NodeFilter.SHOW_TEXT).nextNode();
  if (!textNode) throw new Error("expected a text node to select");
  const selection = window.getSelection();
  selection?.removeAllRanges();
  // A backward sweep ends where it began, so anchor and focus swap.
  if (options.backward) {
    selection?.setBaseAndExtent(textNode, end, textNode, start);
  } else {
    const range = document.createRange();
    range.setStart(textNode, start);
    range.setEnd(textNode, end);
    selection?.addRange(range);
  }
  if (options.clickCount) {
    fireEvent.mouseDown(element, { detail: options.clickCount });
  }
  // The bar waits for a settled gesture rather than the selectionchange stream.
  fireEvent.pointerUp(document);
}

function domRect(x: number, y: number, width: number, height: number): DOMRect {
  return {
    bottom: y + height,
    height,
    left: x,
    right: x + width,
    toJSON: () => ({}),
    top: y,
    width,
    x,
    y,
  } as DOMRect;
}

function localImageAttachment(index: number): ChatMessage["attachments"][number] {
  const refCharacter = String.fromCharCode("a".charCodeAt(0) + index);
  return {
    blockType: "image",
    fileName: `image-${index + 1}.png`,
    localFileRef: `lfi1_${refCharacter.repeat(43)}`,
    mimeType: "image/png",
    size: 456 + index,
    title: undefined,
  };
}

function installIntersectionObserverHarness() {
  type ObserverBand = "inner" | "outer";
  type ObserverRecord = {
    callback: IntersectionObserverCallback;
    observed: Set<Element>;
  };
  const observers = new Map<ObserverBand, ObserverRecord>();

  class TestIntersectionObserver {
    readonly record: ObserverRecord;

    constructor(
      nextCallback: IntersectionObserverCallback,
      options?: IntersectionObserverInit
    ) {
      const band =
        options?.rootMargin === "240px 0px"
          ? "inner"
          : options?.rootMargin === "720px 0px"
            ? "outer"
            : undefined;
      if (!band) {
        throw new Error(
          `Unexpected preview observer root margin: ${options?.rootMargin}`
        );
      }
      if (
        !(options?.root instanceof Element) ||
        options.root.getAttribute("data-slot") !== "scroll-area-viewport"
      ) {
        throw new Error("Preview observers must be rooted at the chat scrollport.");
      }
      this.record = { callback: nextCallback, observed: new Set() };
      observers.set(band, this.record);
    }

    disconnect() {
      this.record.observed.clear();
    }

    observe(element: Element) {
      this.record.observed.add(element);
    }

    unobserve(element: Element) {
      this.record.observed.delete(element);
    }
  }

  vi.stubGlobal(
    "IntersectionObserver",
    TestIntersectionObserver as unknown as typeof IntersectionObserver
  );

  return {
    firstObserved(band: ObserverBand = "inner") {
      const element = observers.get(band)?.observed.values().next().value;
      if (!(element instanceof Element)) {
        throw new Error(`Preview ${band} observer was not installed.`);
      }
      return element;
    },
    notify(band: ObserverBand, target: Element, isIntersecting: boolean) {
      const observer = observers.get(band);
      if (!observer) {
        throw new Error(`Preview ${band} observer callback is unavailable.`);
      }
      act(() => {
        observer.callback(
          [
            {
              intersectionRatio: isIntersecting ? 1 : 0,
              isIntersecting,
              target,
            } as IntersectionObserverEntry,
          ],
          {} as IntersectionObserver
        );
      });
    },
  };
}

describe("Composer Drive mentions", () => {
  it("lists the newest Drive files with View more and attaches a chosen file", async () => {
    const onAttachFiles = vi.fn();
    const onSend = vi.fn();
    const blob = new Blob(["report"], { type: "application/pdf" });
    const file = {
      contentsHash: "hash-report",
      deviceId: "this-mac",
      id: "drive-file-report",
      modifiedAt: 30,
      name: "report.pdf",
      sizeBytes: blob.size,
      spaceId: "space-a",
    };
    const read = vi.fn(() => Promise.resolve(blob));
    render(
      <ComposerHarness
        mentionSources={{
          models: { items: [], status: "ready" },
          requests: { items: [], status: "ready" },
          drive: {
            items: [
              { file, location: "Folder A", read },
              {
                file: {
                  ...file,
                  id: "drive-file-older",
                  modifiedAt: 10,
                  name: "older.txt",
                },
                location: "Folder A / archive",
                read,
              },
            ],
            status: "ready",
          },
          plugins: { items: [], status: "ready" },
          routines: { items: [], status: "ready" },
          tasks: { items: [], status: "ready" },
        }}
        onAttachFiles={onAttachFiles}
        onSend={onSend}
        skills={[]}
      />
    );
    const textbox = screen.getByRole("textbox", { name: "AI prompt" });

    typeIntoComposerRichEditor(textbox, "@");
    const list = screen.getByRole("listbox", { name: "Mentions" });
    const options = within(list)
      .getAllByRole("option")
      .map((option) => option.textContent);
    expect(options).toEqual([
      "Add files or folders",
      "report.pdfFolder A",
      "older.txtFolder A / archive",
      "View more",
    ]);

    // ArrowDown past Add lands on the newest file; Enter attaches it.
    fireEvent.keyDown(textbox, { key: "ArrowDown" });
    fireEvent.keyDown(textbox, { key: "Enter" });
    await waitFor(() =>
      expect(onAttachFiles).toHaveBeenCalledWith([
        { data: blob, name: "report.pdf", size: blob.size },
      ])
    );
    expect(read).toHaveBeenCalledTimes(1);
    // Attaching leaves no trigger text and no token behind.
    expect(textbox).toHaveTextContent("");
    expect(screen.queryByRole("listbox", { name: "Mentions" })).toBeNull();
  });

  it("offers only Add and Comma in a shared task's @ menu, not the account's own Drive", () => {
    const file = {
      contentsHash: "hash-report",
      deviceId: "this-mac",
      id: "drive-file-report",
      modifiedAt: 30,
      name: "report.pdf",
      sizeBytes: 6,
      spaceId: "space-a",
    };
    render(
      <ComposerHarness
        mentionSources={{
          models: { items: [], status: "ready" },
          requests: { items: [], status: "ready" },
          drive: {
            items: [
              { file, location: "Folder A", read: () => Promise.resolve(new Blob()) },
            ],
            status: "ready",
          },
          plugins: { items: [{ id: "codex", name: "Codex" }], status: "ready" },
          routines: { items: [], status: "ready" },
          tasks: { items: [], status: "ready" },
        }}
        onAttachFiles={() => {}}
        onSend={() => {}}
        skills={[]}
        workerMention
      />
    );
    const textbox = screen.getByRole("textbox", { name: "AI prompt" });
    typeIntoComposerRichEditor(textbox, "@");
    const options = within(screen.getByRole("listbox", { name: "Mentions" }))
      .getAllByRole("option")
      .map((option) => option.textContent);
    expect(options).toEqual(["Add files or folders", "Comma"]);
  });

  it("keeps the Drive section out when nothing can be attached", () => {
    render(
      <ComposerHarness
        mentionSources={{
          models: { items: [], status: "ready" },
          requests: { items: [], status: "ready" },
          drive: { items: [], status: "ready" },
          plugins: { items: [], status: "ready" },
          routines: { items: [], status: "ready" },
          tasks: { items: [], status: "ready" },
        }}
        onSend={() => {}}
        skills={[]}
      />
    );
    const textbox = screen.getByRole("textbox", { name: "AI prompt" });
    typeIntoComposerRichEditor(textbox, "@");
    expect(screen.queryByRole("option", { name: "View more" })).toBeNull();
  });
});

/** The view fed the draft its state names, the way a channel host feeds it. */
/** Owns staged snippets the way Home does: the view reads and clears them. */
function ConversationViewWithSnippets({
  initial,
  ...props
}: Omit<ComponentProps<typeof ConversationViewWithDraft>, "composerPresentation"> & {
  initial: readonly ChatDraftSnippet[];
}) {
  const [items, setItems] = useState(initial);
  const snippets = useMemo(() => ({ items, setItems }), [items]);
  return <ConversationViewWithDraft {...props} composerPresentation={{ snippets }} />;
}

/** An element picked on a page with what the person wrote about it, its picture of `bytes`. */
const pickedElement = (
  note: string,
  bytes: number[]
): Omit<ChatDraftSelection, "id"> => ({
  note,
  picture: { bytes: new Uint8Array(bytes), type: "image/png" },
  thumbnail: pictureDataUrl(new Uint8Array(bytes), "image/png"),
  about: {
    kind: "element",
    inspectionId: "inspection-1",
    page: { title: "Example", url: "https://example.com/docs" },
    element: {
      attributes: {},
      rect: { height: 32, width: 80, x: 20, y: 40 },
      selector: "main > button",
      tagName: "button",
    },
  },
});

/** Files the composer has attached and uploaded, `count` of them. */
const uploadedFiles = (count: number) =>
  Array.from({ length: count }, (_, index) => ({
    error: undefined,
    id: `att_${index}`,
    isImage: false,
    name: `notes-${index}.txt`,
    path: `uploads/notes-${index}.txt`,
    size: 4,
    status: "uploaded" as const,
  }));

/** A conversation whose composer has no files until "Attach six files" is pressed. */
function ComposesWithFiles({
  actions,
}: {
  actions: ComponentProps<typeof ConversationView>["actions"];
}) {
  const [attached, setAttached] = useState(0);
  return (
    <>
      <button onClick={() => setAttached(6)}>Attach six files</button>
      <ConversationViewWithDraft
        actions={actions}
        state={state({ draftAttachments: uploadedFiles(attached), messages: [] })}
      />
    </>
  );
}

/** The surface beside the chat (a page, a screen): a button for each selection, which stages it for cnv_1. */
function StagesSelections({
  selections,
}: {
  selections: readonly Omit<ChatDraftSelection, "id">[];
}) {
  const stage = useStageDraftSelection();
  return (
    <>
      {selections.map((selection, index) => (
        <button key={selection.note} onClick={() => stage?.("cnv_1", selection)}>
          Stage {index + 1}
        </button>
      ))}
    </>
  );
}

/** A send result whose runtime admission settles with `accepted`. */
function sendWithAdmission(accepted: Promise<void>) {
  const completion = accepted.then(() => undefined);
  void completion.catch(() => undefined);
  return Object.assign(completion, { accepted });
}

/** Snippets plus a draft that follows `setDraft`, as a channel's does. */
function ConversationViewOwningDraft({
  actions,
  ...props
}: Omit<ComponentProps<typeof ConversationViewWithSnippets>, "state">) {
  const [draft, setDraft] = useState("");
  const owned = useMemo<ConversationViewActions>(
    () => ({
      ...actions,
      setDraft: (next) => {
        actions.setDraft(next);
        setDraft(next);
      },
    }),
    [actions]
  );
  return (
    <ConversationViewWithSnippets
      {...props}
      actions={owned}
      state={state({ draft, messages: [] })}
    />
  );
}

/** Two conversations in one view, switched the way the sidebar switches them. */
function SwitchingConversations({ actions }: { actions: ConversationViewActions }) {
  const [conversationId, setConversationId] = useState("cnv_1");
  return (
    <>
      <button onClick={() => setConversationId("cnv_1")}>Open cnv_1</button>
      <button onClick={() => setConversationId("cnv_2")}>Open cnv_2</button>
      <ConversationViewWithDraft
        actions={actions}
        state={state({
          conversation: {
            group_id: "grp_1",
            id: conversationId,
            kind: "user_chat",
            status: "completed",
            title: conversationId,
          },
          messages: [],
        })}
      />
    </>
  );
}

/** Where Home lays out the open Router thread (its rail), for the thread the view renders into it. */
function ThreadSlot() {
  const host = useRouterThreadHost();
  const setSlot = host?.setSlot;
  return <div data-testid="thread-slot" ref={(node) => setSlot?.(node)} />;
}

function ConversationViewWithDraft({
  state: channelState,
  ...props
}: Omit<ComponentProps<typeof ConversationView>, "draftSource" | "state"> & {
  state: ConversationChannelState;
}) {
  const draftSource = useMemo(
    () => fixedDraftSource(channelState.draft),
    [channelState.draft]
  );
  return <ConversationView {...props} draftSource={draftSource} state={channelState} />;
}
