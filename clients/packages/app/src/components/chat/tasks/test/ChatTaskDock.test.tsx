import type { ChatQuestionPart } from "@comma/chat-contract";
import type { AgentRequest } from "@comma/core-client";
import type { CommaTaskLabelCatalog } from "@comma/core/api-schemas";
import type { ChatMessage } from "@comma/core/chat";
import { initializeCommaI18n } from "@comma/i18n";
import { testEpoch } from "@comma/test-utils/test-clock";
import { act, cleanup, render, screen } from "@comma/test-utils/render";
import { createScriptedCore } from "@comma/test-utils/scripted-core";
import userEvent from "@testing-library/user-event";
import { useCallback, useState, type ComponentProps } from "react";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { ChatTaskDock } from "../ChatTaskDock";

const NOW = testEpoch;

function chatMessage(
  messageId: string,
  role: string,
  text: string,
  overrides: Partial<ChatMessage> = {}
): ChatMessage {
  return {
    attachments: [],
    blocksKey: undefined,
    clientRequestId: undefined,
    createdAt: NOW,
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
    ...overrides,
  };
}

function question(messageId: string, prompt: string): ChatQuestionPart {
  return {
    allowOther: true,
    choices: [{ id: "a", label: "Option A" }],
    kind: "question",
    messageId,
    multiSelect: false,
    prompt,
    state: { status: "open" },
  };
}

function locationRequest(
  id: string,
  sourceMessageId: string,
  expiresAt: number | null = null
): AgentRequest {
  return {
    createdAt: NOW,
    expiresAt,
    id,
    location: { reason: `Weather for ${id}` },
    outcome: null,
    sourceMessageId,
    status: "pending",
    type: "location",
  };
}

/** A folded Router thread's root: its replies (and the cards they raise) are not in the chat. */
function foldedRoot(messageId: string, text: string): ChatMessage {
  return chatMessage(messageId, "user", text, {
    threadSummary: {
      hasPendingCard: true,
      lastReplyAt: NOW,
      lastReplyMessageId: `${messageId}_reply`,
      lastReplyPreview: "Share your location",
      lastReplySeq: 2,
      muted: false,
      participants: [],
      readSeq: 1,
      replyCount: 1,
      rootMessageId: messageId,
      rootSeq: 1,
      unread: true,
    } as unknown as ChatMessage["threadSummary"],
  });
}

const mainChat = [
  chatMessage("u1", "user", "Plan the trip"),
  chatMessage("a1", "assistant", "Which day works?", {
    parts: [question("a1", "How would you like to proceed?")],
  }),
];

type DockProps = ComponentProps<typeof ChatTaskDock>;

/** The dock with the reply thread it opens: opening one makes it the open thread, as the host does. */
function Harness({ closeReplyThread, openReplyThread, ...props }: DockProps) {
  const [replyRootId, setReplyRootId] = useState<string>();
  const open = useCallback<DockProps["openReplyThread"]>(
    (messageId, options) => {
      const rootId = openReplyThread(messageId, options);
      setReplyRootId(rootId);
      return rootId;
    },
    [openReplyThread]
  );
  const close = useCallback(() => {
    closeReplyThread();
    setReplyRootId(undefined);
  }, [closeReplyThread]);
  return (
    <ChatTaskDock
      {...props}
      closeReplyThread={close}
      openReplyThread={open}
      replyRootId={replyRootId}
    />
  );
}

function renderDock(props: Partial<DockProps>) {
  const openReplyThread = vi.fn<DockProps["openReplyThread"]>(
    (messageId) => `root:${messageId}`
  );
  const closeReplyThread = vi.fn();
  const revealMessage = vi.fn<(messageId: string) => void>();
  const revealTurn = vi.fn<(turnKey: string, highlightMessageId?: string) => void>();
  const core = createScriptedCore();
  const base: DockProps = {
    closeReplyThread,
    conversationId: "cnv_router",
    groupId: "grp_1",
    messages: mainChat,
    openReplyThread,
    replyRootId: undefined,
    replyTouched: false,
    revealMessageHandle: { current: revealMessage },
    revealTurnHandle: { current: revealTurn },
    // No Task links in these chats: the dock never renders one.
    taskLinkAdapter: { render: vi.fn() } as unknown as DockProps["taskLinkAdapter"],
    threadsEnabled: true,
    workspaceId: "wsp_1",
  };
  const view = render(core.wrap(<Harness {...base} {...props} />));
  return {
    closeReplyThread,
    openReplyThread,
    rerender: (next: Partial<DockProps>) =>
      view.rerender(core.wrap(<Harness {...base} {...props} {...next} />)),
    revealMessage,
    revealTurn,
  };
}

beforeEach(() => {
  vi.setSystemTime(NOW);
  initializeCommaI18n(["en"]);
});

afterEach(cleanup);

describe("ChatTaskDock beside Router threads", () => {
  it("shows a main-chat question in the Router chat instead of opening a thread", async () => {
    const dock = renderDock({});
    await userEvent.click(await screen.findByTestId("chat-dock-card-question:a1"));

    expect(dock.revealMessage).toHaveBeenCalledExactlyOnceWith("a1");
    expect(dock.openReplyThread).not.toHaveBeenCalled();
  });

  it("shows a request raised in the chat itself in the Router chat", async () => {
    const dock = renderDock({
      requests: [locationRequest("req_main", "u1")],
      threadsFolded: true,
    });
    await userEvent.click(await screen.findByTestId("chat-dock-card-request:req_main"));

    // A request is shown with the reply it came with.
    expect(dock.revealMessage).toHaveBeenCalledExactlyOnceWith("a1");
    expect(dock.openReplyThread).not.toHaveBeenCalled();
  });

  it("shows label proposals in the Router chat", async () => {
    const labelCatalog: CommaTaskLabelCatalog = {
      approval_policy: "ask",
      colors: [],
      labels: [],
      proposals: [
        {
          created_at: Math.floor(NOW / 1000) + 10,
          id: "prop_1",
          op: "create",
          payload: { labels: [{ color: "blue", description: "", name: "travel" }] },
          source_conversation_id: "cnv_router",
          status: "pending",
        },
      ],
    };
    const dock = renderDock({ labelCatalog, messages: [mainChat[0]!] });
    const card = await screen.findByTestId(/^chat-dock-card-labels:/);
    await userEvent.click(card);

    expect(dock.revealMessage).toHaveBeenCalledOnce();
    expect(dock.openReplyThread).not.toHaveBeenCalled();
  });

  it("opens a folded thread for its card, and moves on only through folded threads' cards", async () => {
    const messages = [
      foldedRoot("root_a", "Book the hotel"),
      foldedRoot("root_b", "Book the car"),
      ...mainChat,
    ];
    const requests = [
      locationRequest("req_a", "root_a", NOW + 60_000),
      locationRequest("req_b", "root_b", NOW + 120_000),
    ];
    const dock = renderDock({ messages, requests, threadsFolded: true });

    await userEvent.click(await screen.findByTestId("chat-dock-card-request:req_a"));
    expect(dock.openReplyThread).toHaveBeenCalledExactlyOnceWith("root_a", {
      progress: { index: 1, total: 2 },
    });
    expect(dock.revealMessage).not.toHaveBeenCalled();

    // The reader answers it in the thread: the run moves on to the other folded thread's card.
    dock.rerender({ replyTouched: true, requests: [requests[1]!] });
    await act(async () => {
      vi.advanceTimersByTime(1_000);
    });
    expect(dock.openReplyThread).toHaveBeenLastCalledWith("root_b", {
      advance: true,
      progress: { index: 2, total: 2 },
    });

    // The last folded card answered, the run ends and closes the thread: the chat's question stays in the chat.
    dock.rerender({ replyTouched: true, requests: [] });
    await act(async () => {
      vi.advanceTimersByTime(1_000);
    });
    expect(dock.openReplyThread).toHaveBeenCalledTimes(2);
    expect(dock.openReplyThread).not.toHaveBeenCalledWith("a1", expect.anything());
    expect(dock.closeReplyThread).toHaveBeenCalledOnce();
  });

  it("opens every card in its reply thread without Router threads, as before", async () => {
    const dock = renderDock({ threadsEnabled: false });
    await userEvent.click(await screen.findByTestId("chat-dock-card-question:a1"));

    expect(dock.openReplyThread).toHaveBeenCalledExactlyOnceWith("a1", {
      progress: undefined,
    });
    expect(dock.revealMessage).not.toHaveBeenCalled();
  });

  it("stages skipBehavior=dismiss questions with a 3.5s Undo toast, supports Undo and batch dismiss, and leaves decide questions non-dismissible", async () => {
    const onDismissQuestion = vi.fn();
    const dismissibleQ = (messageId: string, prompt: string): ChatQuestionPart => ({
      ...question(messageId, prompt),
      skipBehavior: "dismiss",
    });
    const messages = [
      chatMessage("u1", "user", "Check updates"),
      chatMessage("q_decide", "assistant", "Pick region", {
        parts: [question("q_decide", "Pick region")],
      }),
      chatMessage("q_1", "assistant", "Need follow-up?", {
        parts: [dismissibleQ("q_1", "Need follow-up?")],
      }),
      chatMessage("q_2", "assistant", "Is this yours?", {
        parts: [dismissibleQ("q_2", "Is this yours?")],
      }),
    ];
    const dock = renderDock({ messages, onDismissQuestion });

    // Newest card leads the focus strip and exposes Dismiss.
    await userEvent.click(
      await screen.findByTestId("chat-dock-card-dismiss-question:q_2")
    );
    expect(onDismissQuestion).not.toHaveBeenCalled();
    expect(dock.openReplyThread).not.toHaveBeenCalled();
    expect(dock.revealMessage).not.toHaveBeenCalled();
    expect(screen.queryByTestId("chat-dock-card-question:q_2")).toBeNull();
    expect(screen.getByTestId("chat-dock-dismiss-undo-toast")).toHaveTextContent(
      "Dismissed 1"
    );

    // Clicking Undo restores the card with zero network calls.
    await userEvent.click(screen.getByTestId("chat-dock-dismiss-undo"));
    expect(screen.queryByTestId("chat-dock-dismiss-undo-toast")).toBeNull();
    expect(screen.getByTestId("chat-dock-card-question:q_2")).toBeVisible();
    await act(async () => {
      vi.advanceTimersByTime(4_000);
    });
    expect(onDismissQuestion).not.toHaveBeenCalled();

    // Opening the popover lets the user batch-dismiss all dismissible questions while skipping the decide question.
    await userEvent.click(screen.getByTestId("chat-dock-attention-toggle"));
    expect(
      screen.queryByTestId("chat-dock-card-row-dismiss-question:q_decide")
    ).toBeNull();
    const dismissAllBtn = screen.getByTestId("chat-dock-attention-dismiss-all");
    expect(dismissAllBtn).toHaveTextContent("Dismiss 2");
    await userEvent.click(dismissAllBtn);

    // Optimistically hidden; Undo toast shows combined count; commit fires after 3.5s.
    expect(onDismissQuestion).not.toHaveBeenCalled();
    expect(screen.getByTestId("chat-dock-dismiss-undo-toast")).toHaveTextContent(
      "Dismissed 2"
    );
    expect(screen.getByTestId("chat-dock-card-question:q_decide")).toBeVisible();

    await act(async () => {
      vi.advanceTimersByTime(3_500);
    });
    expect(onDismissQuestion.mock.calls).toEqual([["q_2"], ["q_1"]]);
    expect(screen.queryByTestId("chat-dock-dismiss-undo-toast")).toBeNull();
  });

  it("merges rapid consecutive dismisses and flushes pending dismisses on unmount", async () => {
    const onDismissQuestion = vi.fn();
    const dismissibleQ = (messageId: string, prompt: string): ChatQuestionPart => ({
      ...question(messageId, prompt),
      skipBehavior: "dismiss",
    });
    const messages = [
      chatMessage("u1", "user", "Check updates"),
      chatMessage("q_1", "assistant", "Need follow-up?", {
        parts: [dismissibleQ("q_1", "Need follow-up?")],
      }),
      chatMessage("q_2", "assistant", "Is this yours?", {
        parts: [dismissibleQ("q_2", "Is this yours?")],
      }),
    ];
    renderDock({ messages, onDismissQuestion });

    await userEvent.click(
      await screen.findByTestId("chat-dock-card-dismiss-question:q_2")
    );
    expect(screen.getByTestId("chat-dock-dismiss-undo-toast")).toHaveTextContent(
      "Dismissed 1"
    );

    await act(async () => {
      vi.advanceTimersByTime(2_000);
    });
    await userEvent.click(
      await screen.findByTestId("chat-dock-card-dismiss-question:q_1")
    );
    expect(screen.getByTestId("chat-dock-dismiss-undo-toast")).toHaveTextContent(
      "Dismissed 2"
    );
    expect(onDismissQuestion).not.toHaveBeenCalled();

    // Unmounting before the 3.5s timer expires flushes the pending dismisses immediately.
    cleanup();
    expect(onDismissQuestion.mock.calls).toEqual([["q_2"], ["q_1"]]);
  });

  it("flushes staged dismissals with the original conversation callback on conversation switch", async () => {
    const onDismissA = vi.fn();
    const onDismissB = vi.fn();
    const dismissibleQ = (messageId: string, prompt: string): ChatQuestionPart => ({
      ...question(messageId, prompt),
      skipBehavior: "dismiss",
    });
    const messagesA = [
      chatMessage("u1", "user", "Check A"),
      chatMessage("q_a", "assistant", "Question in A?", {
        parts: [dismissibleQ("q_a", "Question in A?")],
      }),
    ];
    const messagesB = [
      chatMessage("u2", "user", "Check B"),
      chatMessage("q_b", "assistant", "Question in B?", {
        parts: [dismissibleQ("q_b", "Question in B?")],
      }),
    ];
    const dock = renderDock({
      conversationId: "conv-a",
      messages: messagesA,
      onDismissQuestion: onDismissA,
    });

    await userEvent.click(
      await screen.findByTestId("chat-dock-card-dismiss-question:q_a")
    );
    expect(onDismissA).not.toHaveBeenCalled();
    expect(screen.getByTestId("chat-dock-dismiss-undo-toast")).toHaveTextContent(
      "Dismissed 1"
    );

    // Switching to conv-b must flush q_a via onDismissA (never onDismissB) and clear the toast.
    dock.rerender({
      conversationId: "conv-b",
      messages: messagesB,
      onDismissQuestion: onDismissB,
    });
    expect(onDismissA).toHaveBeenCalledExactlyOnceWith("q_a");
    expect(onDismissB).not.toHaveBeenCalled();
    expect(screen.queryByTestId("chat-dock-dismiss-undo-toast")).toBeNull();
    expect(screen.getByTestId("chat-dock-card-question:q_b")).toBeVisible();
  });

  it("drops staged items that are removed externally during the Undo window", async () => {
    const onDismissQuestion = vi.fn();
    const dismissibleQ = (messageId: string, prompt: string): ChatQuestionPart => ({
      ...question(messageId, prompt),
      skipBehavior: "dismiss",
    });
    const q1 = chatMessage("q_1", "assistant", "First?", {
      parts: [dismissibleQ("q_1", "First?")],
    });
    const q2 = chatMessage("q_2", "assistant", "Second?", {
      parts: [dismissibleQ("q_2", "Second?")],
    });
    const dock = renderDock({
      conversationId: "conv-sync",
      messages: [chatMessage("u1", "user", "Check"), q1, q2],
      onDismissQuestion,
    });

    // Open popover and batch-dismiss both questions.
    await userEvent.click(await screen.findByTestId("chat-dock-attention-toggle"));
    await userEvent.click(screen.getByTestId("chat-dock-attention-dismiss-all"));
    expect(screen.getByTestId("chat-dock-dismiss-undo-toast")).toHaveTextContent(
      "Dismissed 2"
    );

    // Simulate server answering q_1 while still inside the 3.5s Undo window.
    dock.rerender({
      conversationId: "conv-sync",
      messages: [chatMessage("u1", "user", "Check"), q2],
      onDismissQuestion,
    });
    expect(screen.getByTestId("chat-dock-dismiss-undo-toast")).toHaveTextContent(
      "Dismissed 1"
    );

    await act(async () => {
      vi.advanceTimersByTime(3_500);
    });
    expect(onDismissQuestion).toHaveBeenCalledExactlyOnceWith("q_2");
  });
});
