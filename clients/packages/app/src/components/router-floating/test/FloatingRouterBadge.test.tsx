import { act, fireEvent, render, screen } from "@testing-library/react";
import { useRef } from "react";
import { beforeEach, describe, expect, it, vi } from "vitest";
import {
  CommaCenterStatusProvider,
  useHomeTabUnreadCount,
  usePublishCommaCenterStatus,
} from "../../sidebar/CommaCenterStatusContext";
import {
  RouterChatFloatingProvider,
  useOptionalRouterChatFloating,
  useOptionalRouterChatFloatingActions,
} from "../RouterChatFloatingContext";

function UnreadProbe({
  replyCount,
  replyId,
  viewing,
}: {
  replyCount?: number;
  replyId?: string | null;
  viewing: boolean;
}) {
  const owner = useRef(Symbol("probe")).current;
  usePublishCommaCenterStatus(owner, { kind: "idle" }, replyId, replyCount);
  const count = useHomeTabUnreadCount(viewing);
  return <div data-testid="unread-count">{count}</div>;
}

describe("useHomeTabUnreadCount (iOS RouterBadgeOverlay parity)", () => {
  it("counts newly committed Router replies while collapsed and clears to zero when opened", () => {
    const focusSpy = vi.spyOn(document, "hasFocus").mockReturnValue(true);
    try {
      const view = render(
        <CommaCenterStatusProvider>
          <UnreadProbe replyCount={1} replyId="msg-1" viewing={false} />
        </CommaCenterStatusProvider>
      );

      // Initial history snapshot establishes baseline: zero unread.
      expect(screen.getByTestId("unread-count")).toHaveTextContent("0");

      // One new Router reply arrives while collapsed -> badge shows 1.
      act(() => {
        view.rerender(
          <CommaCenterStatusProvider>
            <UnreadProbe replyCount={2} replyId="msg-2" viewing={false} />
          </CommaCenterStatusProvider>
        );
      });
      expect(screen.getByTestId("unread-count")).toHaveTextContent("1");

      // Two more Router replies arrive while still collapsed -> badge shows 3.
      act(() => {
        view.rerender(
          <CommaCenterStatusProvider>
            <UnreadProbe replyCount={4} replyId="msg-4" viewing={false} />
          </CommaCenterStatusProvider>
        );
      });
      expect(screen.getByTestId("unread-count")).toHaveTextContent("3");

      // Opening the floating Router while attended immediately clears the badge.
      act(() => {
        view.rerender(
          <CommaCenterStatusProvider>
            <UnreadProbe replyCount={4} replyId="msg-4" viewing />
          </CommaCenterStatusProvider>
        );
      });
      expect(screen.getByTestId("unread-count")).toHaveTextContent("0");
    } finally {
      focusSpy.mockRestore();
    }
  });
});

function FloatingControllerProbe() {
  const controller = useOptionalRouterChatFloating()!;
  return (
    <div>
      <span data-testid="floating-open">{String(controller.isOpen)}</span>
      <span data-testid="floating-expanded">{String(controller.isExpanded)}</span>
      <span data-testid="floating-mounted">{String(controller.sessionMounted)}</span>
      <button onClick={() => controller.sendPrompt("Prepare reply")} type="button">
        send-prompt
      </button>
      <button onClick={() => controller.open()} type="button">
        open-router
      </button>
      <button onClick={() => controller.toggleExpanded()} type="button">
        toggle-expand
      </button>
      <button onClick={() => controller.close()} type="button">
        close-router
      </button>
    </div>
  );
}

function BridgeProbe() {
  const { registerBridge } = useOptionalRouterChatFloatingActions()!;
  return (
    <button
      onClick={() =>
        registerBridge({
          conversationTarget: {
            conversationId: "c1",
            groupId: "g1",
            workspaceId: "w1",
          },
          openConversationRef: () => undefined,
          openInCommaBrowser: () => undefined,
          sendPrompt: () => undefined,
          setDraftText: () => undefined,
          stagePrompt: () => undefined,
          stagedPromptTexts: new Set(),
          workspaceId: "w1",
        })
      }
      type="button"
    >
      bind
    </button>
  );
}

describe("RouterChatFloatingProvider lifecycle", () => {
  beforeEach(() => {
    localStorage.clear();
  });

  it("opens the floating Router window whenever a Router prompt action is triggered", () => {
    render(
      <RouterChatFloatingProvider enabled>
        <FloatingControllerProbe />
      </RouterChatFloatingProvider>
    );

    expect(screen.getByTestId("floating-open")).toHaveTextContent("false");
    fireEvent.click(screen.getByRole("button", { name: "send-prompt" }));
    expect(screen.getByTestId("floating-open")).toHaveTextContent("true");
    expect(screen.getByTestId("floating-mounted")).toHaveTextContent("true");
  });

  it("keeps open and expanded state across backgrounding (blur/visibilitychange)", () => {
    render(
      <RouterChatFloatingProvider enabled>
        <FloatingControllerProbe />
      </RouterChatFloatingProvider>
    );

    fireEvent.click(screen.getByRole("button", { name: "open-router" }));
    fireEvent.click(screen.getByRole("button", { name: "toggle-expand" }));
    expect(screen.getByTestId("floating-open")).toHaveTextContent("true");
    expect(screen.getByTestId("floating-expanded")).toHaveTextContent("true");

    // Switching the window to the background must never collapse Router.
    act(() => {
      window.dispatchEvent(new Event("blur"));
      document.dispatchEvent(new Event("visibilitychange"));
    });
    expect(screen.getByTestId("floating-open")).toHaveTextContent("true");
    expect(screen.getByTestId("floating-expanded")).toHaveTextContent("true");

    // Explicit close collapses the window while keeping the expanded preference.
    fireEvent.click(screen.getByRole("button", { name: "close-router" }));
    expect(screen.getByTestId("floating-open")).toHaveTextContent("false");
    expect(screen.getByTestId("floating-expanded")).toHaveTextContent("true");
  });

  it("starts collapsed on a cold app start but keeps the expanded size", () => {
    // An earlier build kept `open` in localStorage: a cold start ignores it.
    localStorage.setItem(
      "comma.router.floating.v1",
      JSON.stringify({ expanded: false, open: true })
    );
    const first = render(
      <RouterChatFloatingProvider enabled>
        <FloatingControllerProbe />
      </RouterChatFloatingProvider>
    );
    expect(screen.getByTestId("floating-open")).toHaveTextContent("false");
    expect(screen.getByTestId("floating-mounted")).toHaveTextContent("false");

    fireEvent.click(screen.getByRole("button", { name: "open-router" }));
    fireEvent.click(screen.getByRole("button", { name: "toggle-expand" }));
    first.unmount();

    // A fresh mount starts collapsed while preserving the expanded preference.
    render(
      <RouterChatFloatingProvider enabled>
        <FloatingControllerProbe />
      </RouterChatFloatingProvider>
    );
    expect(screen.getByTestId("floating-open")).toHaveTextContent("false");
    expect(screen.getByTestId("floating-mounted")).toHaveTextContent("false");
    expect(screen.getByTestId("floating-expanded")).toHaveTextContent("true");
  });

  it("does not render action-only callers again when the Router opens, expands or binds", () => {
    let actionRenders = 0;
    function ActionOnlyProbe() {
      actionRenders += 1;
      const actions = useOptionalRouterChatFloatingActions()!;
      return (
        <button onClick={() => actions.toggle()} type="button">
          toggle-router
        </button>
      );
    }
    render(
      <RouterChatFloatingProvider enabled>
        <ActionOnlyProbe />
        <BridgeProbe />
        <FloatingControllerProbe />
      </RouterChatFloatingProvider>
    );
    const initial = actionRenders;

    fireEvent.click(screen.getByRole("button", { name: "toggle-router" }));
    expect(screen.getByTestId("floating-open")).toHaveTextContent("true");
    fireEvent.click(screen.getByRole("button", { name: "toggle-expand" }));
    fireEvent.click(screen.getByRole("button", { name: "bind" }));
    fireEvent.click(screen.getByRole("button", { name: "bind" }));
    fireEvent.click(screen.getByRole("button", { name: "toggle-router" }));
    expect(screen.getByTestId("floating-open")).toHaveTextContent("false");

    expect(actionRenders).toBe(initial);
  });
});
