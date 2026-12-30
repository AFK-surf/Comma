import type { ChatThreadSummary } from "@comma/chat-contract";
import type { ChatMessage } from "@comma/core/chat";
import type { RouterThreadMessagesValue } from "@comma/core/contract";
import type { ResolvedConversationRef } from "@comma/core/chat";
import { messageMarkdown } from "@comma/core/markdown";
import {
  act,
  cleanup,
  fireEvent,
  render,
  screen,
  waitFor,
} from "@comma/test-utils/render";
import {
  Outlet,
  RouterProvider,
  createMemoryHistory,
  createRootRoute,
  createRoute,
  createRouter,
} from "@tanstack/react-router";
import { createScriptedCore } from "@comma/test-utils/scripted-core";
import { stubProperty } from "@comma/test-utils/stub-property";
import { testEpoch } from "@comma/test-utils/test-clock";
import userEvent from "@testing-library/user-event";
import { useState } from "react";
import { afterEach, describe, expect, it, vi } from "vitest";
import { RouterThreadPane } from "../RouterThreadPane";
import { useRouterThreadActions } from "../useRouterThreads";

afterEach(() => {
  cleanup();
  vi.restoreAllMocks();
  readThreads = false;
  failSend = false;
  olderLoaded = false;
  announcesTask = false;
  browserRequest = false;
  sendGate = undefined;
  codeEligible = undefined;
});

const target = { conversationId: "cnv_router", groupId: "grp_1", workspaceId: "wsp_1" };

function summary(rootMessageId: string, overrides: Partial<ChatThreadSummary> = {}) {
  return {
    hasPendingCard: false,
    lastReplyAt: testEpoch,
    lastReplyMessageId: `${rootMessageId}_last`,
    lastReplySeq: 20,
    muted: false,
    participants: [{ actorType: "agent", authorName: "Comma" }],
    readSeq: 10,
    replyCount: 2,
    rootMessageId,
    rootSeq: 1,
    unread: true,
    ...overrides,
  } satisfies ChatThreadSummary;
}

function message(id: string, role: "user" | "assistant", text: string): ChatMessage {
  return {
    attachments: [],
    createdAt: testEpoch,
    delivery: "sent",
    messageId: id,
    refs: [],
    role,
    source: "server",
    text,
    threadRootMessageId: "root_b",
  };
}

const order = [summary("root_a"), summary("root_b"), summary("root_c")];

let readThreads = false;
let failSend = false;
let olderLoaded = false;
let announcesTask = false;
let browserRequest = false;
let sendGate: Promise<never> | undefined;
let codeEligible: ChatMessage["proactiveReceiptEligible"];

/** A proactive message with a code and a link, as the thread's own reply. */
function codeMessage(id: string): ChatMessage {
  const parts: NonNullable<ChatMessage["parts"]> = [
    { kind: "markdown", text: "Code " },
    {
      kind: "verification-code",
      code: "482910",
      matchedText: "482910",
      messageId: id,
    },
    { kind: "markdown", text: ". [Mail](https://mail.example.com/1)" },
  ];
  return {
    ...message(id, "assistant", "Code 482910. [Mail](https://mail.example.com/1)"),
    markdown: messageMarkdown(parts) as ChatMessage["markdown"],
    parts,
    ...(codeEligible ? { proactiveReceiptEligible: codeEligible } : {}),
  };
}

function detail(rootMessageId: string): RouterThreadMessagesValue {
  return {
    draft: "",
    hasOlder: false,
    loadingOlder: false,
    messages: [
      ...(olderLoaded
        ? [message(`${rootMessageId}_r0`, "user", "Which machines are in scope?")]
        : []),
      message(`${rootMessageId}_r1`, "assistant", "Checked the three machines."),
      ...(codeEligible ? [codeMessage(`${rootMessageId}_code`)] : []),
      ...(announcesTask
        ? [
            {
              ...message(
                `${rootMessageId}_r2`,
                "assistant",
                "Started the weekly report."
              ),
              refs: [
                {
                  conversationId: "cnv_report",
                  kind: "agent_task" as const,
                  status: "in_progress",
                  title: "Weekly report",
                },
              ],
            },
          ]
        : []),
    ],
    pending: [],
    root: { ...message(rootMessageId, "user", "Can these share one identity?") },
    status: "ready",
    summary: readThreads
      ? summary(rootMessageId, { readSeq: 20, unread: false })
      : summary(rootMessageId),
  };
}

function setup({
  onClose = vi.fn(),
  onOpenConversationRef,
  onSubscribe,
  onUnsubscribe,
}: {
  onClose?: () => void;
  onOpenConversationRef?: (ref: ResolvedConversationRef) => void;
  onSubscribe?: (topic: Record<string, unknown>) => void;
  onUnsubscribe?: (topic: Record<string, unknown>) => void;
} = {}) {
  const core = createScriptedCore({
    values: (topic) => {
      if (topic.topic === "routerThreadMessages")
        return detail(String(topic.rootMessageId));
      if (topic.topic === "agentRequests" && browserRequest) {
        return {
          requests: [
            {
              id: "req-thread-browser",
              type: "browser_control",
              status: "pending",
              createdAt: testEpoch,
              expiresAt: null,
              sourceMessageId: "root_b_r1",
              browser: {
                agentId: "agent-thread-a",
                sessionId: "session-thread-a",
                url: "https://a.example.com",
                title: "Example A",
              },
            },
            {
              id: "req-thread-browser-b",
              type: "browser_control",
              status: "pending",
              createdAt: testEpoch + 1,
              expiresAt: null,
              sourceMessageId: "root_b_r1",
              browser: {
                agentId: "agent-thread-b",
                sessionId: "session-thread-b",
                url: "https://b.example.com",
                title: "Example B",
              },
            },
          ],
        };
      }
      if (topic.topic === "browserView" && browserRequest) {
        return {
          tabs: [{ tab_id: "t1", title: "Example", url: "https://example.com" }],
          tab: "t1",
          status: "waiting",
          controlling: false,
          error: null,
          pending: false,
          frame: { seq: 1, data: "", width: 1280, height: 720 },
        };
      }
      return undefined;
    },
    calls: (name) =>
      name === "routerThreads.markRead"
        ? {
            muted: false,
            readSeq: 20,
            rootMessageId: "root_b",
            unread: false,
            unreadThreadCount: 0,
          }
        : name === "routerThreads.send"
          ? sendGate
            ? sendGate
            : failSend
              ? Promise.reject(new Error("offline"))
              : { messageId: "msg_new" }
          : null,
    ...(onSubscribe ? { onSubscribe } : {}),
    ...(onUnsubscribe ? { onUnsubscribe } : {}),
  });
  const steps: string[] = [];
  function Harness() {
    const [root, setRoot] = useState("root_b");
    const actions = useRouterThreadActions(target);
    return (
      <RouterThreadPane
        actions={actions}
        focusRequest={{ intent: "browse", seq: 1 }}
        keyboardActive
        onClose={onClose}
        onStep={(next) => {
          steps.push(next);
          setRoot(next);
        }}
        order={order}
        rootMessageId={root}
        {...(onOpenConversationRef ? { rowProps: { onOpenConversationRef } } : {})}
        target={target}
      />
    );
  }
  const rootRoute = createRootRoute({ component: Outlet });
  const paneRoute = createRoute({
    component: Harness,
    getParentRoute: () => rootRoute,
    path: "/",
  });
  const router = createRouter({
    history: createMemoryHistory({ initialEntries: ["/"] }),
    routeTree: rootRoute.addChildren([paneRoute]),
  });
  render(core.wrap(<RouterProvider router={router} />));
  return { core, onClose, steps };
}

describe("RouterThreadPane", () => {
  it("says a proactive reply's code was copied and its link opened", async () => {
    codeEligible = "code";
    stubProperty(navigator, "clipboard", {
      configurable: true,
      value: { writeText: vi.fn().mockResolvedValue(undefined) },
    });
    const { core } = setup();
    fireEvent.click(await screen.findByTestId("chat-verification-code"));
    const used = {
      groupId: "grp_1",
      conversationId: "cnv_router",
      messageId: "root_b_code",
    };
    await waitFor(() =>
      expect(core.sentTo("chat.recordProactiveInteraction")).toEqual([
        { ...used, action: "copied" },
      ])
    );
    fireEvent.click(screen.getByRole("link", { name: "Mail" }));
    expect(core.sentTo("chat.recordProactiveInteraction")).toEqual([
      { ...used, action: "copied" },
      { ...used, action: "link_opened" },
    ]);
  });

  it("gives a reply that failed to send back to the composer", async () => {
    failSend = true;
    const { core } = setup();
    await screen.findByText("Checked the three machines.");
    await userEvent.keyboard("r");
    await userEvent.keyboard("Ship it");
    await act(async () => {
      await userEvent.keyboard("{Enter}");
    });
    await waitFor(() =>
      expect((screen.getByRole("textbox") as HTMLTextAreaElement).value).toBe("Ship it")
    );
    expect(core.sentTo("routerThreads.setDraft").at(-1)).toEqual({
      ...namedTarget,
      draft: "Ship it",
      rootMessageId: "root_b",
    });
  });

  it("keeps a reply begun while a failed one was sending as the draft", async () => {
    const gate = Promise.withResolvers<never>();
    sendGate = gate.promise;
    const { core } = setup();
    await screen.findByText("Checked the three machines.");
    await userEvent.keyboard("r");
    await userEvent.keyboard("Ship it");
    await act(async () => {
      await userEvent.keyboard("{Enter}");
    });
    await userEvent.keyboard("Wait");
    await act(async () => {
      gate.reject(new Error("offline"));
      await sendGate?.catch(() => undefined);
    });
    expect((screen.getByRole("textbox") as HTMLTextAreaElement).value).toBe("Wait");
    expect(core.sentTo("routerThreads.setDraft").at(-1)).toEqual({
      ...namedTarget,
      draft: "Wait",
      rootMessageId: "root_b",
    });
  });

  it("holds the reader's place when older replies load above", async () => {
    // jsdom lays nothing out: each message row stands 100px tall.
    const scrollTops = new WeakMap<Element, number>();
    const proto = Element.prototype;
    const height = Object.getOwnPropertyDescriptor(proto, "scrollHeight");
    const top = Object.getOwnPropertyDescriptor(proto, "scrollTop");
    try {
      Object.defineProperty(proto, "scrollHeight", {
        configurable: true,
        get(this: Element) {
          return this.querySelectorAll("article").length * 100;
        },
      });
      Object.defineProperty(proto, "scrollTop", {
        configurable: true,
        get(this: Element) {
          return scrollTops.get(this) ?? 0;
        },
        set(this: Element, value: number) {
          scrollTops.set(this, value);
        },
      });
      const { core } = setup();
      await screen.findByText("Checked the three machines.");
      const viewport = screen
        .getByTestId("router-thread-pane")
        .querySelector<HTMLElement>('[data-slot="scroll-area-viewport"]')!;
      // The reader scrolls up to the top, away from the end.
      viewport.scrollTop = 0;
      viewport.dispatchEvent(new Event("scroll"));
      const before = viewport.scrollHeight;
      olderLoaded = true;
      await act(async () => {
        core.changed("routerThreadMessages");
      });
      await screen.findByText("Which machines are in scope?");
      expect(viewport.scrollHeight - before).toBe(100);
      // What the reader looked at stays where it was: the view moves down by what loaded above.
      expect(viewport.scrollTop).toBe(100);
    } finally {
      if (top) Object.defineProperty(proto, "scrollTop", top);
      else Reflect.deleteProperty(proto, "scrollTop");
      if (height) Object.defineProperty(proto, "scrollHeight", height);
      else Reflect.deleteProperty(proto, "scrollHeight");
    }
    expect(Object.getOwnPropertyDescriptor(proto, "scrollTop")).toStrictEqual(top);
    expect(Object.getOwnPropertyDescriptor(proto, "scrollHeight")).toStrictEqual(
      height
    );
  });

  it("keeps the root's tail when the first reply below the divider is also the reader's", async () => {
    olderLoaded = true;
    setup();
    await screen.findByText("Which machines are in scope?");
    const pane = screen.getByTestId("router-thread-pane");
    const root = pane.querySelector('article[data-message-id="root_b"]');
    const firstReply = pane.querySelector('article[data-message-id="root_b_r0"]');
    expect(root?.getAttribute("data-bubble-tail")).toBe("right");
    expect(firstReply?.getAttribute("data-bubble-tail")).toBe("right");
  });

  it("shows a Task a reply in the thread started as a card that opens it beside the Inbox", async () => {
    announcesTask = true;
    const opened: ResolvedConversationRef[] = [];
    setup({ onOpenConversationRef: (ref) => opened.push(ref) });
    const card = await screen.findByTestId("chat-task-card-cnv_report");
    expect(card.textContent).toContain("Weekly report");
    // The card is the Task's link.
    expect(card.tagName).toBe("A");
    await userEvent.click(card);
    expect(opened).toEqual([
      expect.objectContaining({ conversationId: "cnv_report", kind: "agent_task" }),
    ]);
  });

  it("opens on the thread with focus on the pane, so M and K step at once", async () => {
    const { steps } = setup();
    expect(await screen.findByText("Checked the three machines.")).toBeTruthy();
    const pane = screen.getByTestId("router-thread-pane");
    await waitFor(() => expect(document.activeElement).toBe(pane));
    expect(screen.getByTestId("router-thread-position").textContent).toContain("2 / 3");
    expect(screen.getByTestId("router-thread-divider").textContent).toBe("2 replies");

    await userEvent.keyboard("m");
    expect(steps).toEqual(["root_c"]);
    await userEvent.keyboard("k");
    expect(steps).toEqual(["root_c", "root_b"]);
  });

  it("puts R in the composer, and Escape leaves the composer before it closes the pane", async () => {
    const { onClose, steps } = setup();
    await screen.findByText("Checked the three machines.");
    await userEvent.keyboard("r");
    const composer = screen.getByRole("textbox");
    await waitFor(() => expect(document.activeElement).toBe(composer));

    // Typed letters stay in the composer: they do not step threads.
    await userEvent.keyboard("mk");
    expect(steps).toEqual([]);

    await userEvent.keyboard("{Escape}");
    expect(onClose).not.toHaveBeenCalled();
    expect(document.activeElement).toBe(screen.getByTestId("router-thread-pane"));

    await userEvent.keyboard("{Escape}");
    expect(onClose).toHaveBeenCalledTimes(1);
  });

  it("keeps a thread the reader marked unread unread while it stays open", async () => {
    vi.spyOn(document, "hasFocus").mockReturnValue(true);
    readThreads = true;
    const { core } = setup();
    await screen.findByText("Checked the three machines.");
    await userEvent.click(screen.getByTestId("router-thread-more"));
    await userEvent.click(
      await screen.findByRole("menuitem", { name: "Mark as unread" })
    );
    expect(core.sentTo("routerThreads.markRead")).toEqual([
      { ...namedTarget, rootMessageId: "root_b", unread: true },
    ]);
    // The core now says it is unread; looking at it again must not read it back.
    readThreads = false;
    core.changed("routerThreadMessages");
    await userEvent.click(screen.getByTestId("router-thread-pane"));
    await act(async () => {
      window.dispatchEvent(new Event("focus"));
    });
    expect(core.sentTo("routerThreads.markRead")).toHaveLength(1);
  });

  it("marks the thread read once up to its latest reply and sends a reply into it", async () => {
    vi.spyOn(document, "hasFocus").mockReturnValue(true);
    const { core } = setup();
    await screen.findByText("Checked the three machines.");
    await waitFor(() =>
      expect(core.sentTo("routerThreads.markRead")).toEqual([
        { ...namedTarget, readSeq: 20, rootMessageId: "root_b" },
      ])
    );

    await userEvent.keyboard("r");
    await userEvent.keyboard("Ship it");
    await act(async () => {
      await userEvent.keyboard("{Enter}");
    });
    await waitFor(() =>
      expect(core.sentTo("routerThreads.send")).toEqual([
        { ...namedTarget, rootMessageId: "root_b", text: "Ship it" },
      ])
    );
    expect(core.sentTo("routerThreads.markRead")).toHaveLength(1);
  });

  it("opens cloud browser inline inside the thread pane by default and remounts cleanly when switching browser targets", async () => {
    browserRequest = true;
    const subscribed: Array<Record<string, unknown>> = [];
    const unsubscribed: Array<Record<string, unknown>> = [];
    setup({
      onSubscribe: (topic) => subscribed.push(topic),
      onUnsubscribe: (topic) => unsubscribed.push(topic),
    });
    await screen.findByText("Checked the three machines.");
    const openBtns = await screen.findAllByRole("button", { name: /Open browser/i });
    expect(openBtns).toHaveLength(2);
    await userEvent.click(openBtns[0]!);
    await screen.findByTestId("router-thread-browser-inline");
    expect(document.querySelector("[data-agent-browser-floating]")).toBeNull();
    expect(subscribed).toContainEqual(
      expect.objectContaining({
        topic: "browserView",
        agent: "agent-thread-a",
        session: "session-thread-a",
      })
    );

    // Switching to request B unmounts A and subscribes to B's agent/session.
    await userEvent.click(openBtns[1]!);
    await waitFor(() =>
      expect(subscribed).toContainEqual(
        expect.objectContaining({
          topic: "browserView",
          agent: "agent-thread-b",
          session: "session-thread-b",
        })
      )
    );
    await waitFor(() =>
      expect(unsubscribed).toContainEqual(
        expect.objectContaining({
          topic: "browserView",
          agent: "agent-thread-a",
          session: "session-thread-a",
        })
      )
    );
  });
});

const namedTarget = {
  conversation: target.conversationId,
  group: target.groupId,
  workspace: target.workspaceId,
};
