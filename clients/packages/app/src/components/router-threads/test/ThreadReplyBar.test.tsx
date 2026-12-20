import type { ChatThreadSummary } from "@comma/chat-contract";
import type { ChatMessage } from "@comma/core/chat";
import { defaultCommaClientSettings } from "@comma/native-bridge";
import { act, cleanup, render, renderHook, screen } from "@comma/test-utils/render";
import { testEpoch } from "@comma/test-utils/test-clock";
import userEvent from "@testing-library/user-event";
import { useState, type ReactNode } from "react";
import { afterEach, describe, expect, it } from "vitest";
import { uiClock } from "@comma/ui/clock";
import { formatCompactRelative } from "../../inbox/InboxGroup";
import { StaticCommaClientSettingsProvider } from "../../commaClientSettings";
import { resolveHomeRailFolds, commaHomeRailFoldsOpen } from "../../shellGeometry";
import {
  FloatingRouterThreadProvider,
  HomeRouterThreadProvider,
  useRouterThreadHost,
  type RouterThreadTarget,
} from "../routerThreadHost";
import { useHomeThreadInDrawer } from "../RouterThreadSidebar";
import {
  RouterThreadBarContext,
  ThreadReplyBar,
  TranscriptThreadReplyBar,
} from "../ThreadReplyBar";

afterEach(cleanup);

const personal = {
  conversationId: "cnv_p",
  groupId: "grp_p",
  workspaceId: "wsp_personal",
};
const team = { conversationId: "cnv_t", groupId: "grp_t", workspaceId: "wsp_team" };

const summary: ChatThreadSummary = {
  hasPendingCard: false,
  lastReplyAt: testEpoch,
  lastReplyMessageId: "msg_last",
  lastReplyPreview: "Confirmed all three machines share one identity.",
  lastReplySeq: 89,
  muted: false,
  participants: [
    { actorType: "agent", agentId: "agt_1", authorName: "Comma" },
    { actorType: "user", authorName: "Lin", userId: "usr_lin" },
  ],
  readSeq: 60,
  replyCount: 12,
  rootMessageId: "msg_root",
  rootSeq: 42,
  unread: true,
};

const root: ChatMessage = {
  attachments: [],
  createdAt: testEpoch,
  delivery: "sent",
  messageId: "msg_root",
  refs: [],
  role: "user",
  source: "server",
  text: "Can these share one identity?",
  threadRootMessageId: "msg_root",
  threadSummary: summary,
};

function Bars() {
  const host = useRouterThreadHost();
  return (
    <RouterThreadBarContext.Provider
      value={host ? { host, streamingRootId: undefined } : undefined}
    >
      <TranscriptThreadReplyBar message={root} />
      <output data-testid="open-thread">{host?.request?.rootMessageId ?? ""}</output>
      <output data-testid="intent">{host?.request?.intent ?? ""}</output>
    </RouterThreadBarContext.Provider>
  );
}

function Home({ target }: { target: RouterThreadTarget }) {
  return (
    <HomeRouterThreadProvider target={target}>
      <Bars />
    </HomeRouterThreadProvider>
  );
}

function withSettings(showThreadRepliesInMain: boolean, ui: ReactNode) {
  return (
    <StaticCommaClientSettingsProvider
      settings={{
        ...defaultCommaClientSettings,
        routerThreadsEnabled: true,
        showThreadRepliesInMain,
      }}
    >
      {ui}
    </StaticCommaClientSettingsProvider>
  );
}

describe("thread bar", () => {
  it("shows how many replied and an unread mark under a folded root, names no one, and opens the thread to browse", async () => {
    render(withSettings(false, <Home target={personal} />));
    const bar = screen.getByTestId("thread-reply-bar");
    expect(bar.textContent).toContain("12 replies");
    // Facts sit apart by spacing, never joined with a middle dot.
    expect(bar.textContent).not.toContain("·");
    expect(bar.dataset.unread).toBe("true");
    // Unread says so in words, in place of when.
    expect(bar).toHaveTextContent("Unread");
    expect(bar.textContent).not.toContain(
      formatCompactRelative(summary.lastReplyAt, "en", uiClock.now())
    );
    // A Router chat has only the Router and the reader in it: no avatars.
    expect(bar.textContent).not.toContain("L");
    expect(bar.querySelector("svg, img")).toBeNull();

    await userEvent.click(bar);
    expect(screen.getByTestId("open-thread").textContent).toBe("msg_root");
    expect(screen.getByTestId("intent").textContent).toBe("browse");
    expect(screen.getByTestId("thread-reply-bar").getAttribute("aria-pressed")).toBe(
      "true"
    );
  });

  it("shows when the latest reply came once the thread is read, and no Unread", () => {
    render(
      <ThreadReplyBar
        align="end"
        onOpen={() => undefined}
        summary={{ ...summary, lastReplyAt: uiClock.now() - 2 * 60_000, unread: false }}
      />
    );
    const bar = screen.getByTestId("thread-reply-bar");
    expect(bar).toHaveTextContent("12 replies");
    expect(bar).toHaveTextContent("2m");
    expect(bar).not.toHaveTextContent("Unread");
  });

  it.each([
    {
      state: "unread",
      changes: {},
      streaming: false,
      shows: ["12 replies", "Unread"],
      hides: ["2m"],
      name: "Open thread: 12 replies, Unread",
    },
    {
      state: "unread and waiting for the reader",
      changes: { hasPendingCard: true },
      streaming: false,
      shows: ["12 replies", "Waiting for you", "Unread"],
      hides: ["2m"],
      name: "Open thread: 12 replies, Waiting for you, Unread",
    },
    {
      state: "being written",
      changes: {},
      streaming: true,
      shows: ["12 replies", "Replying…"],
      hides: ["2m", "Unread"],
      name: "Open thread: 12 replies, Replying…",
    },
    {
      state: "read",
      changes: { unread: false },
      streaming: false,
      shows: ["12 replies", "2m"],
      hides: ["Unread"],
      name: "Open thread: 12 replies, last reply 2m",
    },
    {
      state: "muted",
      changes: { muted: true },
      streaming: false,
      shows: ["12 replies", "2m"],
      hides: ["Unread"],
      name: "Open thread: 12 replies, last reply 2m",
    },
  ])("says what it shows when $state", ({ changes, streaming, shows, hides, name }) => {
    render(
      <ThreadReplyBar
        align="end"
        onOpen={() => undefined}
        streaming={streaming}
        summary={{ ...summary, lastReplyAt: uiClock.now() - 2 * 60_000, ...changes }}
      />
    );
    const bar = screen.getByRole("button", { name });
    for (const text of shows) expect(bar).toHaveTextContent(text);
    for (const text of hides) expect(bar).not.toHaveTextContent(text);
  });

  it("shows who replied where a chat has collaborators", () => {
    render(
      <ThreadReplyBar
        align="end"
        onOpen={() => undefined}
        showParticipants
        summary={root.threadSummary}
      />
    );
    const bar = screen.getByTestId("thread-reply-bar");
    expect(bar.textContent).toContain("L");
    expect(bar.querySelector("svg")).not.toBeNull();
  });

  it("is gone when the reader shows thread replies in the chat", () => {
    render(withSettings(true, <Home target={personal} />));
    expect(screen.queryByTestId("thread-reply-bar")).toBeNull();
  });

  it("is gone outside a Router chat transcript, such as a Task's", () => {
    render(
      <HomeRouterThreadProvider target={personal}>
        <TranscriptThreadReplyBar message={root} />
      </HomeRouterThreadProvider>
    );
    expect(screen.queryByTestId("thread-reply-bar")).toBeNull();
  });

  it("shows a single-line streaming bar while the first reply streams before replyCount > 0", async () => {
    const firstRoot: ChatMessage = { ...root, threadSummary: undefined };
    function StreamingRoot() {
      const host = useRouterThreadHost();
      return (
        <RouterThreadBarContext.Provider
          value={host ? { host, streamingRootId: firstRoot.messageId } : undefined}
        >
          <TranscriptThreadReplyBar message={firstRoot} />
          <output data-testid="open-thread">
            {host?.request?.rootMessageId ?? ""}
          </output>
        </RouterThreadBarContext.Provider>
      );
    }
    render(
      withSettings(
        false,
        <HomeRouterThreadProvider target={personal}>
          <StreamingRoot />
        </HomeRouterThreadProvider>
      )
    );
    const bar = screen.getByTestId("thread-reply-bar");
    expect(bar.textContent?.trim()).toBe("Replying…");
    expect(bar.querySelector("svg")).toBeNull();

    await userEvent.click(bar);
    expect(screen.getByTestId("open-thread").textContent).toBe("msg_root");
  });

  it("closes the open thread when Home switches to another workspace's Router chat", async () => {
    function Switcher() {
      const [target, setTarget] = useState<RouterThreadTarget>(personal);
      return (
        <>
          <button onClick={() => setTarget(team)} type="button">
            team
          </button>
          <Home target={target} />
        </>
      );
    }
    render(withSettings(false, <Switcher />));
    await userEvent.click(screen.getByTestId("thread-reply-bar"));
    expect(screen.getByTestId("open-thread").textContent).toBe("msg_root");

    await act(async () => {
      await userEvent.click(screen.getByRole("button", { name: "team" }));
    });
    expect(screen.getByTestId("open-thread").textContent).toBe("");
  });
});

/** Home's rails with its thread open (or closed) beside the chat, Greeting at `greetWidth`. */
const fold = (routeWidth: number, { greetWidth = 300, open = true } = {}) =>
  resolveHomeRailFolds({
    greetWidth,
    previous: commaHomeRailFoldsOpen,
    routeWidth,
    tasksCollapsed: !open,
    tasksFirst: true,
    tasksMinWidth: 380,
    tasksWidth: 380,
  });

/** A message's Reply inside the floating Router. */
function Reply() {
  const host = useRouterThreadHost();
  return (
    <button
      onClick={() => host?.open("msg_root", { intent: "reply", messageId: "msg_7" })}
      type="button"
    >
      reply
    </button>
  );
}

describe("floating Router threads", () => {
  it("hands Home the thread with how it was opened", async () => {
    const opened: unknown[] = [];
    render(
      withSettings(
        false,
        <FloatingRouterThreadProvider
          onOpen={(...args) => opened.push(args)}
          target={personal}
        >
          <Reply />
        </FloatingRouterThreadProvider>
      )
    );
    await userEvent.click(screen.getByRole("button", { name: "reply" }));
    expect(opened).toEqual([
      [personal, "msg_root", { intent: "reply", messageId: "msg_7" }],
    ]);
  });
});

describe("Home's thread rail", () => {
  it("folds Greeting first, then turns the thread into a drawer where even the chat's floor is short", () => {
    // Greeting, chat and thread side by side.
    expect(fold(1440)).toEqual({ greet: false, tasks: false });
    // Greeting yields its column so the thread keeps its own beside the chat.
    expect(fold(1000)).toEqual({ greet: true, tasks: false });
    // Below the chat's 393px floor plus a 240px rail, the thread leaves the layout (a drawer over the chat).
    expect(fold(640)).toEqual({ greet: true, tasks: true });
  });

  it("never squeezes the chat or the thread: the thread holds its 380px or becomes a drawer", () => {
    for (const greetWidth of [300, 420]) {
      for (let routeWidth = 600; routeWidth <= 1600; routeWidth += 1) {
        const folds = fold(routeWidth, { greetWidth });
        if (folds.tasks) continue;
        // The route's two side gutters, and one beside each rail. Beside the thread, Greeting keeps its width.
        const chat =
          routeWidth - 2 * 16 - (folds.greet ? 0 : greetWidth + 16) - (380 + 16);
        expect({ chat: chat >= 393, greetWidth, routeWidth }).toEqual({
          chat: true,
          greetWidth,
          routeWidth,
        });
      }
    }
    // Where 380px no longer fits beside the chat's floor, the thread slides over the chat instead.
    expect(fold(820).tasks).toBe(true);
    expect(fold(821).tasks).toBe(false);
    // Greeting yields to the thread where all three do not fit, at its own width.
    expect(fold(1136).greet).toBe(true);
    expect(fold(1137).greet).toBe(false);
    expect(fold(1256, { greetWidth: 420 }).greet).toBe(true);
  });

  it("opens the thread where it will stay: its drawer-or-rail answer is the same before and after it opens", () => {
    for (let routeWidth = 600; routeWidth <= 1600; routeWidth += 1) {
      expect({ routeWidth, tasks: fold(routeWidth, { open: false }).tasks }).toEqual({
        routeWidth,
        tasks: fold(routeWidth).tasks,
      });
    }
    // Closed, Greeting keeps its column down to its own floor.
    expect(fold(700, { open: false }).greet).toBe(false);
  });

  it("leaves Greeting where it is when the thread opens as a drawer over the chat", () => {
    for (let routeWidth = 600; routeWidth <= 1600; routeWidth += 1) {
      if (!fold(routeWidth).tasks) continue;
      expect({ routeWidth, greet: fold(routeWidth).greet }).toEqual({
        routeWidth,
        greet: fold(routeWidth, { open: false }).greet,
      });
    }
    expect(fold(760)).toEqual({ greet: false, tasks: true });
  });

  it("keeps a closing thread where it showed while it leaves", () => {
    const view = renderHook(({ open, folded }) => useHomeThreadInDrawer(open, folded), {
      initialProps: { folded: true, open: true },
    });
    expect(view.result.current).toBe(true);
    // Closing the drawer unfolds the rail behind it: the thread still slides out of the drawer.
    view.rerender({ folded: false, open: false });
    expect(view.result.current).toBe(true);
    // Opened again where the rail fits, it docks; closing it there folds the rail but keeps it docked.
    view.rerender({ folded: false, open: true });
    expect(view.result.current).toBe(false);
    view.rerender({ folded: true, open: false });
    expect(view.result.current).toBe(false);
  });
});
