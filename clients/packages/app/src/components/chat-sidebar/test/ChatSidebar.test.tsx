import type { PluginsValue } from "@comma/core/contract";
import { createScriptedCore } from "@comma/test-utils/scripted-core";
import { initializeCommaI18n, messages, type CommaLocale } from "@comma/i18n";
import { CommaI18nProvider } from "@comma/i18n/react";
import userEvent from "@testing-library/user-event";
import {
  Outlet,
  RouterProvider,
  createMemoryHistory,
  createRootRoute,
  createRoute,
  createRouter,
  useParams,
} from "@tanstack/react-router";
import { advance, flush } from "@comma/test-utils/fake-clock";
import { fireEvent, render, screen, waitFor } from "@comma/test-utils/render";
import {
  Toaster,
  registerToastObstructionTarget,
  toast,
  toastObstructionRightProperty,
} from "@comma/ui/components/toast";
import {
  claimNativeSurfaceSuppression,
  isNativeSurfaceHiding,
  releaseNativeSurfaceSuppression,
} from "@comma/ui/components/native-surface/nativeSurfaceSuppression";
import {
  maxBrowserSidebarSessionsPerOwner,
  type BrowserSidebarState,
  type BrowserSidebarInspectUnavailableCode,
  type BrowserSidebarPageMenuUnavailableCode,
  type CommaNativeBridge,
} from "@comma/native-bridge";
import { StrictMode, act, useEffect, useState } from "react";
import { describe, expect, it, onTestFinished, vi } from "vitest";
import { CommaAppShortcutsProvider } from "../../shortcuts/commaAppShortcuts";
import {
  CommaWebClientSettingsProvider,
  useCommaClientSettings,
} from "../../commaClientSettings";
import {
  DraftSelectionsProvider,
  useConversationDraftSelections,
} from "../../chat/composer/draftSelections";
import { ChatSidebar, ChatSidebarToggle } from "../ChatSidebar";
import {
  ChatSidebarProvider,
  activeSidebarChat,
  chatSidebarBrowserPageSessionId,
  chatSidebarHostKey,
  peopleSidebarHost,
  pluginsSidebarHost,
  useChatSidebar,
  useRegisterChatSidebarHost,
  type ChatSidebarHost,
} from "../ChatSidebarContext";
import { stubProperty } from "@comma/test-utils/stub-property";
import { runApplicationMenuCommand } from "../../application-menu/useApplicationMenu";
import { AppCommandPalette } from "../../search/AppCommandPalette";

type BrowserSidebarBridge = CommaNativeBridge["browserSidebar"];

const { nativeBridge, noop, prefillDraft, sendMessage } = vi.hoisted(() => ({
  nativeBridge: {
    applicationMenu: {
      onCommand: vi.fn<CommaNativeBridge["applicationMenu"]["onCommand"]>(
        () => () => {}
      ),
      update: vi.fn<CommaNativeBridge["applicationMenu"]["update"]>(async () => {}),
    },
    browserSidebar: {
      capture: vi.fn<BrowserSidebarBridge["capture"]>(async () => ({
        status: "unavailable",
      })),
      close: vi.fn<BrowserSidebarBridge["close"]>(async () => ({
        active: false,
        available: true,
      })),
      showPermissions: vi.fn<BrowserSidebarBridge["showPermissions"]>(async () => ({
        status: "opened",
      })),
      inspect: vi.fn<BrowserSidebarBridge["inspect"]>(async () => ({
        status: "cancelled",
      })),
      open: vi.fn<BrowserSidebarBridge["open"]>(async ({ sessionId, url }) => ({
        active: true,
        available: true,
        canGoBack: false,
        canGoForward: false,
        loading: false,
        sessionId,
        url,
        visible: true,
      })),
      navigate: vi.fn<BrowserSidebarBridge["navigate"]>(async () => ({
        active: true,
        available: true,
        canGoBack: false,
        canGoForward: false,
        loading: false,
        url: "https://example.com/docs",
        visible: true,
      })),
      onChanged: vi.fn<BrowserSidebarBridge["onChanged"]>(() => () => {}),
      onCloseTabRequested: vi.fn<BrowserSidebarBridge["onCloseTabRequested"]>(
        () => () => {}
      ),
      onOpenTabRequested: vi.fn<BrowserSidebarBridge["onOpenTabRequested"]>(
        () => () => {}
      ),
      setAgentControl: vi.fn<BrowserSidebarBridge["setAgentControl"]>(
        async ({ action, sessionId }) => ({
          active: true,
          agentControl: action === "take" ? "human" : undefined,
          available: true,
          sessionId,
          visible: true,
        })
      ),
      update: vi.fn<BrowserSidebarBridge["update"]>(async (_input) => ({
        active: true,
        available: true,
        sessionId: _input.sessionId,
        visible: true,
      })),
    },
    // No Mini App runs in a window of its own.
    surfaces: { state: { subscribe: vi.fn(() => () => {}) } },
    platform: "web",
  },
  noop: () => {},
  prefillDraft: vi.fn(),
  sendMessage: vi.fn(),
}));

vi.mock("@comma/native-bridge", async (importOriginal) => ({
  ...(await importOriginal<typeof import("@comma/native-bridge")>()),
  getNativeBridge: () => nativeBridge,
}));

vi.mock("../../chat/ChatProvider", () => ({
  useChatApi: () => ({}),
  useChatRegistry: () => ({
    beginAttempt: () => ({
      run: <T,>(fn: () => T) => fn(),
      retain: (workspaceId: string, groupId: string, conversationId: string) => ({
        channel: {
          prefillDraft: (text: string) =>
            prefillDraft({ workspaceId, groupId, conversationId, text }),
        },
      }),
      release: noop,
    }),
  }),
}));

vi.mock("../../chat/useWorkspaceSkills", () => ({
  useWorkspaceSkills: () => [],
}));

vi.mock("../../whiteboard/WhiteboardPanel", () => ({
  WhiteboardPanel: ({ boardId }: { boardId: string }) => (
    <div data-testid={`mock-whiteboard-panel-${boardId}`}>Whiteboard {boardId}</div>
  ),
}));

vi.mock("../../chat/conversation/useConversation", () => {
  return {
    useConversation: (
      _workspaceId: string,
      _groupId: string,
      conversationId: string
    ) => ({
      attachFiles: noop,
      discard: noop,
      refresh: noop,
      removeAttachment: noop,
      retry: noop,
      retryAttachment: noop,
      channel: {},
      send: sendMessage,
      setDraft: noop,
      state: {
        conversation: {
          id: conversationId,
          kind: conversationId?.startsWith("task-") ? "agent_task" : "user_chat",
          title: `Task ${conversationId}`,
        },
        testConversationId: conversationId,
      },
    }),
  };
});

vi.mock("../../chat/conversation/ConversationView", () => ({
  ConversationView: ({
    onOpenConversationRef,
    onOpenInCommaBrowser,
    onOpenPage,
    state,
  }: {
    onOpenInCommaBrowser?: (url: string) => void;
    onOpenConversationRef?: (conversationRef: {
      conversationId: string;
      groupId: string;
      kind: "agent_task";
      title: string;
    }) => void;
    onOpenPage?: () => void;
    state: { testConversationId: string };
  }) => (
    <div data-testid={`mock-conversation-${state.testConversationId}`}>
      <span>Sidebar task {state.testConversationId}</span>
      {onOpenPage ? (
        <button onClick={onOpenPage} type="button">
          Open task
        </button>
      ) : null}
      {state.testConversationId === "task-people" ? (
        <button
          onClick={() =>
            onOpenInCommaBrowser?.("https://still.fail/o/ws_link/station/chat-1")
          }
          type="button"
        >
          Open still.fail link
        </button>
      ) : null}
      {state.testConversationId === "task-a" ? (
        <button
          onClick={() =>
            onOpenConversationRef?.({
              conversationId: "task-b",
              groupId: "grp_test",
              kind: "agent_task",
              title: "Task B",
            })
          }
          type="button"
        >
          Open nested task B
        </button>
      ) : null}
    </div>
  ),
}));

/** One animation frame on the fake clock. */
const frameMs = 16;

const control = (name: string) => screen.getByRole("button", { name });

const commaCenterHost: ChatSidebarHost = {
  conversationId: "comma-center",
  groupId: "grp_test",
  workspaceId: "workspace-1",
};
const commaCenterSessionId = JSON.stringify(["grp_test", "comma-center"]);
const browserToaster = (locale: CommaLocale) => (
  <CommaI18nProvider locale={locale}>
    <Toaster />
  </CommaI18nProvider>
);

// No Toaster is mounted here; the body stands in as the registered reader.
const toastObstruction = () =>
  document.body.style.getPropertyValue(toastObstructionRightProperty);
const taskA = {
  conversationId: "task-a",
  groupId: "grp_test",
  kind: "agent_task" as const,
  title: "Task A",
  workspaceId: "workspace-1",
};
const taskB = {
  conversationId: "task-b",
  groupId: "grp_test",
  kind: "agent_task" as const,
  title: "Task B",
  workspaceId: "workspace-1",
};
const unrelatedHost: ChatSidebarHost = {
  conversationId: "unrelated",
  groupId: "grp_test",
  workspaceId: "workspace-1",
};
const pageEvictionHost: ChatSidebarHost = {
  conversationId: "browser-pages",
  groupId: "grp_test",
  workspaceId: "workspace-1",
};
const protectedCapacityHost: ChatSidebarHost = {
  conversationId: "protected-browser-page",
  groupId: "grp_test",
  workspaceId: "workspace-1",
};
const admittingCapacityHost: ChatSidebarHost = {
  conversationId: "admitting-browser-pages",
  groupId: "grp_test",
  workspaceId: "workspace-1",
};
/** A host with one page, its active one, that the window owns but does not show. */
function otherCapacityHost(index: number): ChatSidebarHost {
  return {
    conversationId: `other-browser-host-${index}`,
    groupId: "grp_test",
    workspaceId: "workspace-1",
  };
}

const selectedTab = () => screen.getByRole("tab", { selected: true }).textContent;

describe("ChatSidebarContext", () => {
  it("creates and selects the exact tab id requested by Main", async () => {
    let onOpenTabRequested:
      | ((request: { tabId: string; url: string }) => void)
      | undefined;
    nativeBridge.platform = "electron";
    nativeBridge.browserSidebar.onOpenTabRequested.mockImplementation((listener) => {
      onOpenTabRequested = listener;
      return () => undefined;
    });
    const rendered = render(
      <ChatSidebarProvider>
        <SidebarRegistryHarness />
      </ChatSidebarProvider>
    );

    try {
      await waitFor(() => expect(onOpenTabRequested).toBeTypeOf("function"));
      act(() => {
        onOpenTabRequested?.({
          tabId: "tab-from-main",
          url: "https://example.com/from-main",
        });
      });
      expect(screen.getByTestId("active-browser-id")).toHaveTextContent(
        "tab-from-main"
      );
      expect(screen.getByTestId("active-browser-url")).toHaveTextContent(
        "https://example.com/from-main"
      );
      expect(screen.getByTestId("active-sidebar-tab")).toHaveTextContent("browser");
    } finally {
      rendered.unmount();
      resetBrowserSidebarMocks();
    }
  });

  it("closes the tab Main asks to close, whether an agent or the person opened it", async () => {
    let onOpenTabRequested:
      | ((request: { tabId: string; url: string }) => void)
      | undefined;
    let onCloseTabRequested: ((request: { tabId: string }) => void) | undefined;
    nativeBridge.platform = "electron";
    nativeBridge.browserSidebar.close.mockClear();
    nativeBridge.browserSidebar.onOpenTabRequested.mockImplementation((listener) => {
      onOpenTabRequested = listener;
      return () => undefined;
    });
    nativeBridge.browserSidebar.onCloseTabRequested.mockImplementation((listener) => {
      onCloseTabRequested = listener;
      return () => undefined;
    });
    const rendered = render(
      <ChatSidebarProvider>
        <SidebarRegistryHarness />
      </ChatSidebarProvider>
    );
    const hostKey = chatSidebarHostKey(commaCenterHost);

    try {
      await waitFor(() => expect(onCloseTabRequested).toBeTypeOf("function"));
      fireEvent.click(screen.getByRole("button", { name: "Open browser" }));
      const personTabId = screen.getByTestId("active-browser-id").textContent ?? "";
      expect(personTabId).not.toBe("none");
      act(() => {
        onOpenTabRequested?.({
          tabId: "tab-from-main",
          url: "https://example.com/from-main",
        });
      });
      expect(screen.getByTestId("active-browser-id")).toHaveTextContent(
        "tab-from-main"
      );

      act(() => onCloseTabRequested?.({ tabId: "tab-from-main" }));
      expect(screen.getByTestId("active-browser-id")).toHaveTextContent(personTabId);
      await waitFor(() =>
        expect(nativeBridge.browserSidebar.close).toHaveBeenCalledWith({
          sessionId: chatSidebarBrowserPageSessionId(hostKey, "tab-from-main"),
        })
      );
      expect(nativeBridge.browserSidebar.close).not.toHaveBeenCalledWith({
        sessionId: chatSidebarBrowserPageSessionId(hostKey, personTabId),
      });

      act(() => onCloseTabRequested?.({ tabId: personTabId }));
      expect(screen.getByTestId("active-browser-id")).toHaveTextContent("none");
      await waitFor(() =>
        expect(nativeBridge.browserSidebar.close).toHaveBeenCalledWith({
          sessionId: chatSidebarBrowserPageSessionId(hostKey, personTabId),
        })
      );
    } finally {
      rendered.unmount();
      nativeBridge.browserSidebar.close.mockClear();
      nativeBridge.platform = "web";
      resetBrowserSidebarMocks();
    }
  });

  it("selects Browser without replacing Chat and can switch back to Chat", async () => {
    render(
      <ChatSidebarProvider>
        <SidebarRegistryHarness />
      </ChatSidebarProvider>
    );

    fireEvent.click(screen.getByRole("button", { name: "Open task A" }));
    expect(await screen.findByTestId("active-sidebar-chat")).toHaveTextContent(
      "task-a"
    );
    expect(screen.getByTestId("active-sidebar-tab")).toHaveTextContent("chat");

    fireEvent.click(screen.getByRole("button", { name: "Open browser" }));
    expect(screen.getByTestId("active-sidebar-tab")).toHaveTextContent("browser");
    expect(screen.getByTestId("active-browser-url")).toHaveTextContent(
      "https://example.com/docs"
    );
    expect(screen.getByTestId("active-sidebar-chat")).toHaveTextContent("task-a");

    fireEvent.click(screen.getByRole("button", { name: "Select Chat tab" }));
    expect(screen.getByTestId("active-sidebar-tab")).toHaveTextContent("chat");
    expect(screen.getByTestId("active-sidebar-chat")).toHaveTextContent("task-a");
    expect(screen.getByTestId("active-browser-url")).toHaveTextContent(
      "https://example.com/docs"
    );
  });

  it("keeps a sidebar session per main chat across Comma task promotion", async () => {
    render(
      <ChatSidebarProvider>
        <SidebarRegistryHarness />
      </ChatSidebarProvider>
    );

    expect(await screen.findByTestId("active-host")).toHaveTextContent("comma-center");
    expect(screen.getByTestId("comma-lineage")).toHaveTextContent("true");
    expect(screen.getByTestId("unrelated-lineage")).toHaveTextContent("false");

    fireEvent.click(screen.getByRole("button", { name: "Open task A" }));
    expect(await screen.findByTestId("active-sidebar-chat")).toHaveTextContent(
      "task-a"
    );
    expect(screen.getByTestId("task-a-lineage")).toHaveTextContent("true");

    fireEvent.click(screen.getByRole("button", { name: "Promote A and open task B" }));
    await waitFor(() =>
      expect(screen.getByTestId("active-host")).toHaveTextContent("task-a")
    );
    expect(screen.getByTestId("active-sidebar-chat")).toHaveTextContent("task-b");
    expect(screen.getByTestId("task-b-lineage")).toHaveTextContent("true");

    fireEvent.click(screen.getByRole("button", { name: "Return to Comma assistant" }));
    await waitFor(() =>
      expect(screen.getByTestId("active-host")).toHaveTextContent("comma-center")
    );
    expect(screen.getByTestId("active-sidebar-chat")).toHaveTextContent("task-a");

    fireEvent.click(screen.getByRole("button", { name: "Return to task A" }));
    await waitFor(() =>
      expect(screen.getByTestId("active-host")).toHaveTextContent("task-a")
    );
    expect(screen.getByTestId("active-sidebar-chat")).toHaveTextContent("task-b");
  });

  it("touches a mutated host before fencing the next-oldest LRU eviction", async () => {
    nativeBridge.platform = "electron";
    nativeBridge.browserSidebar.close.mockClear();
    const rendered = render(
      <ChatSidebarProvider>
        <SidebarEvictionHarness />
      </ChatSidebarProvider>
    );

    try {
      const openNext = screen.getByRole("button", {
        name: "Open next browser host",
      });
      for (let index = 0; index < maxBrowserSidebarSessionsPerOwner; index += 1) {
        fireEvent.click(openNext);
        await waitFor(() =>
          expect(screen.getByTestId("opened-browser-hosts")).toHaveTextContent(
            String(index + 1)
          )
        );
      }

      fireEvent.click(screen.getByRole("button", { name: "Touch oldest host" }));
      await waitFor(() =>
        expect(screen.getByTestId("inspected-browser-title")).toHaveTextContent(
          "Touched oldest"
        )
      );
      nativeBridge.browserSidebar.close.mockClear();

      fireEvent.click(openNext);
      await waitFor(() =>
        expect(screen.getByTestId("opened-browser-hosts")).toHaveTextContent(
          String(maxBrowserSidebarSessionsPerOwner + 1)
        )
      );

      const touchedHostPrefix = `${chatSidebarHostKey(browserEvictionHost(0))}::`;
      const evictedHostPrefix = `${chatSidebarHostKey(browserEvictionHost(1))}::`;
      await waitFor(() =>
        expect(nativeBridge.browserSidebar.close).toHaveBeenCalledWith({
          sessionId: expect.stringContaining(evictedHostPrefix),
        })
      );
      expect(nativeBridge.browserSidebar.close).not.toHaveBeenCalledWith({
        sessionId: expect.stringContaining(touchedHostPrefix),
      });

      fireEvent.click(screen.getByRole("button", { name: "Inspect next-oldest host" }));
      await waitFor(() =>
        expect(screen.getByTestId("inspected-browser-host")).toHaveTextContent(
          "browser-host-1"
        )
      );
      expect(screen.getByTestId("inspected-browser-status")).toHaveTextContent(
        "missing"
      );

      fireEvent.click(screen.getByRole("button", { name: "Inspect oldest host" }));
      await waitFor(() =>
        expect(screen.getByTestId("inspected-browser-host")).toHaveTextContent(
          "browser-host-0"
        )
      );
      expect(screen.getByTestId("inspected-browser-status")).toHaveTextContent(
        "retained"
      );
      expect(screen.getByTestId("inspected-browser-title")).toHaveTextContent(
        "Touched oldest"
      );

      fireEvent.click(screen.getByRole("button", { name: "Inspect newest host" }));
      await waitFor(() =>
        expect(screen.getByTestId("inspected-browser-host")).toHaveTextContent(
          `browser-host-${maxBrowserSidebarSessionsPerOwner}`
        )
      );
      expect(screen.getByTestId("inspected-browser-fence")).toHaveTextContent(
        evictedHostPrefix
      );
      expect(screen.getByTestId("inspected-browser-fence")).not.toHaveTextContent(
        touchedHostPrefix
      );
    } finally {
      rendered.unmount();
      nativeBridge.browserSidebar.close.mockClear();
      nativeBridge.platform = "web";
    }
  });

  it("caps native browser page sessions across multiple pages in one host", async () => {
    nativeBridge.platform = "electron";
    nativeBridge.browserSidebar.close.mockClear();
    const rendered = render(
      <ChatSidebarProvider>
        <SidebarPageEvictionHarness />
      </ChatSidebarProvider>
    );

    try {
      fireEvent.click(screen.getByRole("button", { name: "Add blank browser page" }));
      await waitFor(() =>
        expect(screen.getByTestId("browser-page-count")).toHaveTextContent("1")
      );
      const blankPageId = screen.getByTestId("first-browser-page-id").textContent;
      expect(blankPageId).toBeTruthy();

      const openNext = screen.getByRole("button", {
        name: "Open next browser page",
      });
      for (let index = 0; index < maxBrowserSidebarSessionsPerOwner; index += 1) {
        fireEvent.click(openNext);
        await waitFor(() =>
          expect(screen.getByTestId("opened-browser-pages")).toHaveTextContent(
            String(index + 1)
          )
        );
      }
      const firstUrlPageId = screen.getByTestId("first-url-page-id").textContent;
      expect(firstUrlPageId).toBeTruthy();
      expect(screen.getByTestId("browser-page-count")).toHaveTextContent(
        String(maxBrowserSidebarSessionsPerOwner + 1)
      );

      fireEvent.click(
        screen.getByRole("button", { name: "Select first browser page" })
      );
      expect(screen.getByTestId("active-browser-page-id")).toHaveTextContent(
        blankPageId ?? "missing"
      );
      fireEvent.click(screen.getByRole("button", { name: "Fill active browser page" }));

      await waitFor(() =>
        expect(screen.getByTestId("browser-page-count")).toHaveTextContent(
          String(maxBrowserSidebarSessionsPerOwner)
        )
      );
      expect(screen.getByTestId("active-browser-page-id")).toHaveTextContent(
        blankPageId ?? "missing"
      );
      expect(screen.getByTestId("active-browser-page-url")).toHaveTextContent(
        "https://example.com/active"
      );
      await waitFor(() =>
        expect(nativeBridge.browserSidebar.close).toHaveBeenCalledWith({
          sessionId: `${chatSidebarHostKey(pageEvictionHost)}::${firstUrlPageId}`,
        })
      );
    } finally {
      rendered.unmount();
      nativeBridge.browserSidebar.close.mockClear();
      nativeBridge.platform = "web";
    }
  });
});

describe("ChatSidebar", () => {
  it("keeps each browser error until recovery or unmount across queued animation frames", async () => {
    resetBrowserSidebarMocks();
    nativeBridge.platform = "electron";
    const bounds = mockBrowserSidebarBounds();
    const toaster = render(<Toaster />);
    const view = renderSidebarRouter();
    await screen.findByRole("button", { name: "Open browser" });
    const frames = new Map<number, FrameRequestCallback>();
    let nextFrame = 0;
    vi.spyOn(window, "requestAnimationFrame").mockImplementation((callback) => {
      frames.set(++nextFrame, callback);
      return nextFrame;
    });
    vi.spyOn(window, "cancelAnimationFrame").mockImplementation((id) => {
      frames.delete(id);
    });
    const advanceFrame = async () => {
      const pending = [...frames.values()];
      frames.clear();
      await act(async () => {
        for (const callback of pending) callback(performance.now());
      });
    };

    try {
      fireEvent.click(screen.getByRole("button", { name: "Open browser" }));
      const address = await screen.findByRole("textbox", { name: "Address" });
      fireEvent.change(address, { target: { value: "ftp://example.com" } });
      fireEvent.submit(screen.getByRole("form", { name: "Browser navigation" }));
      const error = await screen.findByTestId("browser-error");

      // Sonner delivers dismissals over two frames. A dismissal queued while
      // this panel had no error must not remove the error raised in between.
      await advanceFrame();
      await advanceFrame();
      expect(screen.getByRole("textbox", { name: "Address" })).toBe(address);
      expect(address).toHaveValue("ftp://example.com");
      expect(address).toHaveAttribute("aria-invalid", "true");
      expect(error).toBeVisible();
      expect(error.closest("[data-sonner-toast]")).toHaveAttribute(
        "data-removed",
        "false"
      );

      fireEvent.change(address, { target: { value: "https://example.com" } });
      fireEvent.submit(screen.getByRole("form", { name: "Browser navigation" }));
      await waitFor(() => expect(address).not.toHaveAttribute("aria-invalid"));
      fireEvent.change(address, { target: { value: "ftp://example.com/again" } });
      fireEvent.submit(screen.getByRole("form", { name: "Browser navigation" }));
      await waitFor(() =>
        expect(screen.getAllByTestId("browser-error")).toHaveLength(2)
      );
      const nextError = screen
        .getAllByTestId("browser-error")
        .find((item) => item !== error)!;

      // The old error's recovery is still queued when the next error arrives.
      await advanceFrame();
      await advanceFrame();
      expect(screen.getByRole("textbox", { name: "Address" })).toBe(address);
      expect(address).toHaveValue("ftp://example.com/again");
      expect(address).toHaveAttribute("aria-invalid", "true");
      expect(error.closest("[data-sonner-toast]")).toHaveAttribute(
        "data-removed",
        "true"
      );
      expect(nextError).toBeVisible();
      expect(nextError.closest("[data-sonner-toast]")).toHaveAttribute(
        "data-removed",
        "false"
      );

      fireEvent.change(address, { target: { value: "https://example.com" } });
      fireEvent.submit(screen.getByRole("form", { name: "Browser navigation" }));
      await waitFor(() => expect(address).not.toHaveAttribute("aria-invalid"));
      await advanceFrame();
      await advanceFrame();
      await waitFor(() =>
        expect(screen.queryByTestId("browser-error")).not.toBeInTheDocument()
      );

      fireEvent.change(address, { target: { value: "ftp://example.com" } });
      fireEvent.submit(screen.getByRole("form", { name: "Browser navigation" }));
      expect(await screen.findByTestId("browser-error")).toBeVisible();
      view.unmount();
      await advanceFrame();
      await advanceFrame();
      await waitFor(() =>
        expect(screen.queryByTestId("browser-error")).not.toBeInTheDocument()
      );
    } finally {
      view.unmount();
      act(() => toast.dismissAll());
      await advanceFrame();
      await advanceFrame();
      toaster.unmount();
      vi.restoreAllMocks();
      bounds.mockRestore();
      resetBrowserSidebarMocks();
    }
  });

  it("keeps the sidebar shell mounted for open and close transitions", async () => {
    renderSidebarRouter();

    const sidebar = await screen.findByTestId("chat-sidebar");
    const toggle = screen.getByTestId("chat-sidebar-toggle");
    expect(sidebar).toHaveAttribute("data-open", "true");
    expect(toggle).toHaveAttribute("aria-expanded", "true");
    expect(await screen.findByTestId("mock-conversation-task-a")).toBeVisible();

    fireEvent.click(toggle);
    expect(sidebar).toHaveAttribute("data-open", "false");
    expect(toggle).toHaveAttribute("aria-expanded", "false");
    expect(screen.getByTestId("mock-conversation-task-a")).toBeInTheDocument();

    fireEvent.transitionEnd(sidebar, { propertyName: "width" });
    expect(screen.getByTestId("mock-conversation-task-a")).toBeInTheDocument();
    expect(sidebar).toBeInTheDocument();

    fireEvent.click(toggle);
    expect(sidebar).toHaveAttribute("data-open", "true");
    expect(toggle).toHaveAttribute("aria-expanded", "true");
    expect(await screen.findByTestId("mock-conversation-task-a")).toBeVisible();
  });

  it("keeps the global toggle visible and opens a default Browser tab", async () => {
    const { router } = renderSidebarRouter();

    expect(await screen.findByTestId("chat-sidebar-toggle")).toBeVisible();

    await act(() => router.navigate({ to: "/plugins" }));

    const toggle = screen.getByTestId("chat-sidebar-toggle");
    expect(toggle).toBeVisible();
    expect(toggle).toHaveAttribute("aria-expanded", "false");

    fireEvent.click(toggle);
    expect(screen.getByTestId("chat-sidebar")).toHaveAttribute("data-open", "true");
    expect(screen.getByRole("tab", { name: "New tab" })).toBeVisible();
    expect(screen.getByRole("textbox", { name: "Address" })).toBeVisible();

    fireEvent.click(screen.getByRole("button", { name: "Close New tab" }));
    expect(screen.getByTestId("chat-sidebar")).toHaveAttribute("data-open", "false");
    expect(toggle).toHaveAttribute("aria-expanded", "false");

    fireEvent.click(toggle);
    expect(screen.getByTestId("chat-sidebar")).toHaveAttribute("data-open", "true");
    expect(screen.getByTestId("chat-sidebar-empty")).toBeVisible();
    fireEvent.click(screen.getByRole("button", { name: "New browser tab" }));
    expect(screen.getByRole("tab", { name: "New tab" })).toBeVisible();
  });

  it("resynchronizes current bounds after the first blank-tab navigation opens", async () => {
    resetBrowserSidebarMocks();
    nativeBridge.platform = "electron";
    let resolveOpen: ((state: BrowserSidebarState) => void) | undefined;
    const pendingOpen = new Promise<BrowserSidebarState>((resolve) => {
      resolveOpen = resolve;
    });
    nativeBridge.browserSidebar.open.mockImplementationOnce(() => pendingOpen);
    const bounds = vi
      .spyOn(HTMLElement.prototype, "getBoundingClientRect")
      .mockReturnValue({
        bottom: 640,
        height: 600,
        left: 1_040,
        right: 1_240,
        toJSON: () => ({}),
        top: 40,
        width: 200,
        x: 1_040,
        y: 40,
      });

    try {
      const { router } = renderSidebarRouter();
      await act(() => router.navigate({ to: "/plugins" }));
      fireEvent.click(await screen.findByTestId("chat-sidebar-toggle"));
      const address = screen.getByRole("textbox", { name: "Address" });
      fireEvent.change(address, { target: { value: "example.com/first" } });
      fireEvent.submit(screen.getByRole("form", { name: "Browser navigation" }));
      await waitFor(() =>
        expect(nativeBridge.browserSidebar.open).toHaveBeenCalledOnce()
      );
      const sessionId =
        nativeBridge.browserSidebar.open.mock.calls[0]?.[0].sessionId ??
        "missing-first-navigation-session";

      bounds.mockReturnValue({
        bottom: 640,
        height: 600,
        left: 800,
        right: 1_240,
        toJSON: () => ({}),
        top: 40,
        width: 440,
        x: 800,
        y: 40,
      });
      fireEvent(window, new Event("resize"));
      await act(async () => {
        resolveOpen?.(
          browserSidebarState(sessionId, {
            url: "https://example.com/first",
            visible: true,
          })
        );
        await pendingOpen;
      });

      await waitFor(() =>
        expect(nativeBridge.browserSidebar.update).toHaveBeenCalledWith({
          bounds: { height: 600, width: 440, x: 800, y: 40 },
          sessionId,
        })
      );
    } finally {
      bounds.mockRestore();
      resetBrowserSidebarMocks();
    }
  });

  it("keeps the native page inside its slot's pixels and gives it the slot's rounded corner", async () => {
    resetBrowserSidebarMocks();
    nativeBridge.platform = "electron";
    // The slot starts on a half pixel beside the sidebar's 0.5px divider and
    // stops half a pixel inside the content panel's edges and hairline.
    const bounds = vi
      .spyOn(HTMLElement.prototype, "getBoundingClientRect")
      .mockReturnValue({
        bottom: 639.5,
        height: 599.5,
        left: 800.5,
        right: 1_239.5,
        toJSON: () => ({}),
        top: 40,
        width: 439,
        x: 800.5,
        y: 40,
      });
    const panelCorner = document.createElement("style");
    panelCorner.textContent =
      ".comma-chat-sidebar-browser-viewport { border-bottom-right-radius: 11.5px; }";
    document.head.append(panelCorner);

    try {
      const { router } = renderSidebarRouter();
      await act(() => router.navigate({ to: "/plugins" }));
      fireEvent.click(await screen.findByTestId("chat-sidebar-toggle"));
      fireEvent.change(screen.getByRole("textbox", { name: "Address" }), {
        target: { value: "example.com/first" },
      });
      fireEvent.submit(screen.getByRole("form", { name: "Browser navigation" }));

      await waitFor(() =>
        expect(nativeBridge.browserSidebar.open).toHaveBeenCalledWith(
          expect.objectContaining({
            bounds: { height: 599, width: 438, x: 801, y: 40 },
            cornerRadii: { bottomLeft: 0, bottomRight: 11, topLeft: 0, topRight: 0 },
          })
        )
      );
    } finally {
      panelCorner.remove();
      bounds.mockRestore();
      resetBrowserSidebarMocks();
    }
  });

  it.each([undefined, new Error("Internal open error")])(
    "shows the localized fallback on browser open failure (%s)",
    async (failure) => {
      resetBrowserSidebarMocks();
      nativeBridge.platform = "electron";
      const bounds = mockBrowserSidebarBounds();
      nativeBridge.browserSidebar.open.mockRejectedValueOnce(failure);
      try {
        const { router } = renderSidebarRouter();
        await act(() => router.navigate({ to: "/plugins" }));
        fireEvent.click(await screen.findByTestId("chat-sidebar-toggle"));
        fireEvent.change(screen.getByRole("textbox", { name: "Address" }), {
          target: { value: "example.com/first" },
        });
        fireEvent.submit(screen.getByRole("form", { name: "Browser navigation" }));
        expect(
          await screen.findByText(
            "The embedded browser is unavailable here. Open the link in your browser instead."
          )
        ).toBeVisible();
      } finally {
        bounds.mockRestore();
        resetBrowserSidebarMocks();
      }
    }
  );

  it("does not hide the first navigation during a StrictMode remount", async () => {
    resetBrowserSidebarMocks();
    nativeBridge.platform = "electron";
    const bounds = mockBrowserSidebarBounds();

    try {
      const view = renderSidebarRouter({ strictMode: true });
      await act(() => view.router.navigate({ to: "/plugins" }));
      fireEvent.click(await screen.findByTestId("chat-sidebar-toggle"));
      const address = screen.getByRole("textbox", { name: "Address" });
      fireEvent.change(address, { target: { value: "example.com/first" } });
      fireEvent.submit(screen.getByRole("form", { name: "Browser navigation" }));

      await waitFor(() =>
        expect(nativeBridge.browserSidebar.open.mock.calls.length).toBeGreaterThan(1)
      );
      const sessionId =
        nativeBridge.browserSidebar.open.mock.calls.at(-1)?.[0].sessionId;
      expect(sessionId).toBeTruthy();
      await act(async () => {
        await Promise.resolve();
      });
      expect(nativeBridge.browserSidebar.update).not.toHaveBeenCalledWith({
        sessionId,
        visible: false,
      });

      view.unmount();
      await waitFor(() =>
        expect(nativeBridge.browserSidebar.update).toHaveBeenCalledWith({
          sessionId,
          visible: false,
        })
      );
    } finally {
      bounds.mockRestore();
      resetBrowserSidebarMocks();
    }
  });

  it.each(["capacity", "load", "reject"] as const)(
    "hides native diagnostics in a persistent %s error",
    async (failure) => {
      resetBrowserSidebarMocks();
      nativeBridge.platform = "electron";
      const bounds = mockBrowserSidebarBounds();
      const toaster = render(browserToaster("en"));
      const view = renderSidebarRouter();
      const reason = "Internal navigation error";
      const message =
        failure === "capacity"
          ? messages.browser_waiting_for_tab
          : messages.browser_load_failed;
      if (failure !== "reject") {
        const state = async ({ sessionId }: { sessionId: string }) =>
          browserSidebarState(sessionId, {
            active: failure !== "capacity",
            visible: failure !== "capacity",
            reason,
            ...(failure === "capacity" ? { reasonCode: "capacity" } : {}),
          });
        nativeBridge.browserSidebar.open.mockImplementation(state);
        nativeBridge.browserSidebar.update.mockImplementation(state);
      }
      try {
        fireEvent.click(await screen.findByRole("button", { name: "Open browser" }));
        if (failure === "reject") {
          const address = await screen.findByRole("textbox", { name: "Address" });
          await waitFor(() => expect(address).toBeEnabled());
          nativeBridge.browserSidebar.update.mockRejectedValueOnce(new Error(reason));
          fireEvent.change(address, {
            target: { value: "https://example.com/failed" },
          });
          fireEvent.submit(screen.getByRole("form", { name: "Browser navigation" }));
        }
        const notice = await screen.findByTestId("browser-error");
        for (const locale of ["en", "zh-CN", "en"] as const) {
          toaster.rerender(browserToaster(locale));
          expect(notice).toHaveTextContent(message({}, { locale }));
          expect(document.body).not.toHaveTextContent(reason);
        }
      } finally {
        view.unmount();
        act(() => toast.dismissAll());
        toaster.unmount();
        bounds.mockRestore();
        resetBrowserSidebarMocks();
      }
    }
  );

  it.each([
    ["inspect", "page_unavailable", messages.browser_inspect_page_unavailable],
    ["inspect", "page_changed", messages.browser_inspect_page_changed],
    ["inspect", "composer_unavailable", messages.browser_inspect_composer_unavailable],
    [
      "inspect",
      "composer_activation_failed",
      messages.browser_inspect_composer_activation_failed,
    ],
    ["inspect", "composer_closed", messages.browser_inspect_composer_closed],
    ["inspect", "runtime_unavailable", messages.browser_inspect_runtime_unavailable],
    ["inspect", undefined, messages.browser_selection_failed],
    ["inspect", "future_code", messages.browser_selection_failed],
    ["inspect", "reject", messages.browser_selection_failed],
    ["showPermissions", "tab_unavailable", messages.browser_menu_unavailable],
    ["showPermissions", "menu_unavailable", messages.browser_menu_unavailable],
    [
      "showPermissions",
      "permissions_unreadable",
      messages.browser_permissions_unreadable,
    ],
    [
      "showPermissions",
      "runtime_unavailable",
      messages.browser_menu_runtime_unavailable,
    ],
    ["showPermissions", undefined, messages.browser_menu_unavailable],
    ["showPermissions", "future_code", messages.browser_menu_unavailable],
    ["showPermissions", "reject", messages.browser_menu_unavailable],
  ] as const)(
    "localizes %s failures (%s) only while the toast is live",
    async (method, code, message) => {
      resetBrowserSidebarMocks();
      nativeBridge.platform = "electron";
      const bounds = mockBrowserSidebarBounds();
      const reason = "Internal browser error from Main";
      const failure = { status: "unavailable", reason } as const;
      if (code === "reject")
        nativeBridge.browserSidebar[method].mockRejectedValueOnce(new Error(reason));
      // A newer host may send a code the current client does not know.
      else if (method === "inspect")
        nativeBridge.browserSidebar.inspect.mockResolvedValueOnce({
          ...failure,
          code: code as BrowserSidebarInspectUnavailableCode | undefined,
        });
      else
        nativeBridge.browserSidebar.showPermissions.mockResolvedValueOnce({
          ...failure,
          code: code as BrowserSidebarPageMenuUnavailableCode | undefined,
        });
      const toaster = render(browserToaster("en"));
      const view = renderSidebarRouter();
      try {
        fireEvent.click(await screen.findByRole("button", { name: "Open browser" }));
        const button = await screen.findByRole("button", {
          name: method === "inspect" ? "Select element" : "More actions",
        });
        await waitFor(() => expect(button).toBeEnabled());
        fireEvent.click(button);
        const notice = await screen.findByText(message({}, { locale: "en" }));
        for (const locale of ["zh-CN", "en"] as const) {
          toaster.rerender(browserToaster(locale));
          expect(screen.getByText(message({}, { locale }))).toBe(notice);
          expect(document.body).not.toHaveTextContent(reason);
        }
        fireEvent.click(screen.getByRole("button", { name: "Dismiss notification" }));
        await advance(300);
        await advance(300);
        for (const locale of ["zh-CN", "en"] as const) {
          toaster.rerender(browserToaster(locale));
          await flush();
          expect(screen.queryByText(message({}, { locale }))).toBeNull();
          expect(notice).not.toBeInTheDocument();
        }
      } finally {
        view.unmount();
        act(() => toast.dismissAll());
        toaster.unmount();
        bounds.mockRestore();
        resetBrowserSidebarMocks();
      }
    }
  );

  it("stages each picked element for the chat's next message, and picks on until the person leaves the mode", async () => {
    resetBrowserSidebarMocks();
    nativeBridge.platform = "electron";
    // Two picks, each with its note; then the person leaves the mode (Escape on the page).
    nativeBridge.browserSidebar.inspect
      .mockResolvedValueOnce(picked("inspection-1", "Explain this control"))
      .mockResolvedValueOnce(picked("inspection-2", "And this one"))
      .mockResolvedValueOnce({ status: "cancelled" });
    const bounds = mockBrowserSidebarBounds();

    try {
      renderSidebarRouter();
      fireEvent.click(await screen.findByRole("button", { name: "Open browser" }));
      const inspectButton = await screen.findByRole("button", {
        name: "Select element",
      });
      await waitFor(() => expect(inspectButton).toBeEnabled());
      fireEvent.click(inspectButton);

      await waitFor(() =>
        expect(nativeBridge.browserSidebar.inspect).toHaveBeenCalledTimes(3)
      );
      expect(nativeBridge.browserSidebar.inspect).toHaveBeenCalledWith({
        action: "start",
        sessionId: expect.stringContaining(`${commaCenterSessionId}::`),
      });
      // Both wait in the chat's composer, as they were picked. Nothing is sent.
      await waitFor(() =>
        expect(screen.getByTestId("staged-selections")).toHaveTextContent(
          "inspection-1: Explain this control | inspection-2: And this one"
        )
      );
      expect(sendMessage).not.toHaveBeenCalled();
      await waitFor(() =>
        expect(screen.getByRole("button", { name: "Select element" })).toHaveAttribute(
          "aria-pressed",
          "false"
        )
      );
    } finally {
      bounds.mockRestore();
      resetBrowserSidebarMocks();
    }
  });

  it("resizes from the left edge with pointer and keyboard controls", async () => {
    renderSidebarRouter();

    const sidebar = await screen.findByTestId("chat-sidebar");
    const resizeHandle = screen.getByRole("separator", {
      name: "Resize chat sidebar",
    });
    expect(resizeHandle).toHaveAccessibleDescription("Drag to resize");
    expect(sidebar).toHaveStyle({ "--comma-chat-sidebar-width": "440px" });

    fireEvent.pointerDown(resizeHandle, {
      button: 0,
      clientX: 600,
      pointerId: 1,
    });
    expect(sidebar).toHaveAttribute("data-resizing", "true");
    fireEvent.pointerMove(window, { clientX: 520, pointerId: 1 });
    expect(sidebar).toHaveStyle({ "--comma-chat-sidebar-width": "520px" });
    fireEvent.pointerUp(window, { clientX: 520, pointerId: 1 });
    expect(sidebar).toHaveAttribute("data-resizing", "false");

    fireEvent.keyDown(resizeHandle, { key: "ArrowRight" });
    expect(sidebar).toHaveStyle({ "--comma-chat-sidebar-width": "504px" });
    fireEvent.keyDown(resizeHandle, { key: "Home" });
    expect(sidebar).toHaveStyle({ "--comma-chat-sidebar-width": "320px" });
    fireEvent.keyDown(resizeHandle, { key: "End" });
    expect(sidebar).toHaveStyle({ "--comma-chat-sidebar-width": "720px" });
  });

  it("opens nested tasks in separate tabs and expands the selected task to its detail route", async () => {
    const { router } = renderSidebarRouter();
    expect(await screen.findByTestId("mock-conversation-task-a")).toBeVisible();
    fireEvent.click(screen.getByRole("button", { name: "Open nested task B" }));
    expect(router.state.location.pathname).toBe("/");
    expect(await screen.findByTestId("mock-conversation-task-b")).toBeVisible();
    expect(screen.getByRole("tab", { name: "Task A" })).toBeVisible();
    expect(screen.getByRole("tab", { name: "Task B" })).toBeVisible();
    fireEvent.click(screen.getByRole("tab", { name: "Task A" }));
    fireEvent.click(screen.getByRole("button", { name: "Open nested task B" }));
    expect(screen.getAllByRole("tab", { name: "Task B" })).toHaveLength(1);
    fireEvent.click(screen.getByRole("button", { name: "Close Task B" }));
    expect(await screen.findByTestId("mock-conversation-task-a")).toBeVisible();
    fireEvent.click(screen.getByRole("button", { name: "Open task" }));
    await waitFor(() =>
      expect(router.state.location.pathname).toBe("/tasks/workspace-1/grp_test/task-a")
    );
  });

  it("reads a link opened from a Task beside People in the Task's Workspace", async () => {
    const { router } = renderSidebarRouter();
    await act(() => router.navigate({ to: "/people" } as never));
    expect(await screen.findByTestId("mock-conversation-task-people")).toBeVisible();
    fireEvent.click(screen.getByRole("button", { name: "Open still.fail link" }));
    await waitFor(() =>
      expect(screen.getByTestId("people-preview-workspaces")).toHaveTextContent(
        "ws_task"
      )
    );
  });

  it("steps through the tabs in strip order and closes the selected one from Main's tab keys", async () => {
    nativeBridge.platform = "electron";
    try {
      renderSidebarRouter();
      expect(await screen.findByTestId("mock-conversation-task-a")).toBeVisible();
      fireEvent.click(screen.getByRole("button", { name: "Open nested task B" }));
      expect(await screen.findByTestId("mock-conversation-task-b")).toBeVisible();

      // The steps wrap at both ends of the strip.
      act(() => runApplicationMenuCommand("browser-next-tab"));
      await waitFor(() => expect(selectedTab()).toBe("Task A"));
      act(() => runApplicationMenuCommand("browser-previous-tab"));
      await waitFor(() => expect(selectedTab()).toBe("Task B"));

      act(() => runApplicationMenuCommand("browser-close-tab"));
      await waitFor(() =>
        expect(screen.getAllByRole("tab").map((tab) => tab.textContent)).toEqual([
          "Task A",
        ])
      );
    } finally {
      nativeBridge.platform = "web";
    }
  });

  it("moves a tab pinned from its menu to the front of the strip without a close button", async () => {
    const user = userEvent.setup();
    renderSidebarRouter();
    expect(await screen.findByTestId("mock-conversation-task-a")).toBeVisible();
    fireEvent.click(screen.getByRole("button", { name: "Open nested task B" }));
    expect(await screen.findByTestId("mock-conversation-task-b")).toBeVisible();

    fireEvent.contextMenu(screen.getByRole("tab", { name: "Task B" }));
    await user.click(screen.getByRole("menuitem", { name: "Pin tab" }));
    expect(screen.getAllByRole("tab").map((tab) => tab.textContent)).toEqual([
      "Task B",
      "Task A",
    ]);
    expect(
      screen.queryByRole("button", { name: "Close Task B" })
    ).not.toBeInTheDocument();

    // A pinned tab stays when the others close, so Task A has none to close.
    fireEvent.contextMenu(screen.getByRole("tab", { name: "Task A" }));
    expect(screen.getByRole("menuitem", { name: "Close other tabs" })).toHaveAttribute(
      "aria-disabled",
      "true"
    );
  });

  it("creates a new page-scoped native session when a retained host receives another link", async () => {
    nativeBridge.platform = "electron";
    nativeBridge.browserSidebar.open.mockClear();
    const bounds = vi
      .spyOn(HTMLElement.prototype, "getBoundingClientRect")
      .mockReturnValue({
        bottom: 640,
        height: 600,
        left: 0,
        right: 1_240,
        toJSON: () => ({}),
        top: 40,
        width: 1_240,
        x: 0,
        y: 40,
      });
    try {
      renderSidebarRouter();
      fireEvent.click(await screen.findByRole("button", { name: "Open browser" }));
      await waitFor(() =>
        expect(nativeBridge.browserSidebar.open).toHaveBeenCalledWith(
          expect.objectContaining({
            navigationRevision: 1,
            sessionId: expect.stringContaining(`${commaCenterSessionId}::`),
            url: "https://example.com/docs",
          })
        )
      );

      fireEvent.click(screen.getByRole("button", { name: "Open next browser" }));
      await waitFor(() =>
        expect(nativeBridge.browserSidebar.open).toHaveBeenCalledWith(
          expect.objectContaining({
            navigationRevision: 1,
            sessionId: expect.stringContaining(`${commaCenterSessionId}::`),
            url: "https://example.com/next",
          })
        )
      );
      expect(nativeBridge.browserSidebar.open).toHaveBeenCalledTimes(2);
      expect(nativeBridge.browserSidebar.open.mock.calls[1]?.[0].sessionId).not.toBe(
        nativeBridge.browserSidebar.open.mock.calls[0]?.[0].sessionId
      );
    } finally {
      bounds.mockRestore();
      nativeBridge.browserSidebar.open.mockClear();
      nativeBridge.platform = "web";
    }
  });

  it("shows Take control in the browser toolbar when Main reports agent control and hands control back on click", async () => {
    resetBrowserSidebarMocks();
    nativeBridge.browserSidebar.setAgentControl.mockClear();
    nativeBridge.platform = "electron";
    let onChanged: ((state: BrowserSidebarState) => void) | undefined;
    let currentAgentControl: BrowserSidebarState["agentControl"];
    nativeBridge.browserSidebar.onChanged.mockImplementation((listener) => {
      onChanged = listener;
      return () => undefined;
    });
    nativeBridge.browserSidebar.update.mockImplementation(async (input) =>
      browserSidebarState(input.sessionId, {
        ...(currentAgentControl ? { agentControl: currentAgentControl } : {}),
        url: "https://example.com/docs",
      })
    );
    nativeBridge.browserSidebar.setAgentControl.mockImplementation(
      async ({ action, sessionId }) => {
        currentAgentControl = action === "take" ? "human" : undefined;
        return browserSidebarState(sessionId, {
          ...(currentAgentControl ? { agentControl: currentAgentControl } : {}),
          url: "https://example.com/oauth/callback?code=oauth-secret&state=123#access_token=tok-secret",
        });
      }
    );
    const bounds = mockBrowserSidebarBounds();

    try {
      renderSidebarRouter();
      fireEvent.click(await screen.findByRole("button", { name: "Open browser" }));
      await waitFor(() =>
        expect(nativeBridge.browserSidebar.open).toHaveBeenCalledOnce()
      );
      const sessionId =
        nativeBridge.browserSidebar.open.mock.calls[0]?.[0].sessionId ??
        "missing-session";

      expect(
        screen.queryByRole("button", { name: "Take control" })
      ).not.toBeInTheDocument();

      currentAgentControl = "agent";
      act(() => {
        onChanged?.(
          browserSidebarState(sessionId, {
            agentControl: "agent",
            url: "https://example.com/docs",
          })
        );
      });

      const takeButton = await screen.findByRole("button", { name: "Take control" });
      const agentToolbar = screen.getByRole("toolbar", { name: "Agent controlling" });
      expect(agentToolbar).toBeInTheDocument();
      expect(agentToolbar).toHaveAttribute("data-variant", "floating");
      fireEvent.click(takeButton);

      await waitFor(() =>
        expect(nativeBridge.browserSidebar.setAgentControl).toHaveBeenCalledWith({
          action: "take",
          sessionId,
        })
      );
      expect(sendMessage).not.toHaveBeenCalled();

      const returnButton = await screen.findByRole("button", {
        name: "Return to agent",
      });
      const humanToolbar = screen.getByRole("toolbar", { name: "You're in control" });
      expect(humanToolbar).toBeInTheDocument();
      expect(humanToolbar).toHaveAttribute("data-variant", "floating");
      fireEvent.click(returnButton);

      await waitFor(() =>
        expect(nativeBridge.browserSidebar.setAgentControl).toHaveBeenCalledWith({
          action: "return",
          sessionId,
        })
      );
      await waitFor(() =>
        expect(
          screen.queryByRole("button", { name: "Return to agent" })
        ).not.toBeInTheDocument()
      );
      expect(
        screen.queryByRole("toolbar", { name: "You're in control" })
      ).not.toBeInTheDocument();
      // Returning control also wakes the conversation's agent with the tab id &
      // sanitized URL (query/hash stripped to avoid persisting OAuth tokens).
      expect(sendMessage).toHaveBeenCalledWith(
        expect.stringContaining("https://example.com/oauth/callback"),
        { consumeDraft: false }
      );
      const sentText = String(sendMessage.mock.calls[0]?.[0] ?? "");
      expect(sentText).not.toContain("oauth-secret");
      expect(sentText).not.toContain("tok-secret");
    } finally {
      bounds.mockRestore();
      nativeBridge.browserSidebar.setAgentControl.mockClear();
      nativeBridge.platform = "web";
    }
  });

  it("hides the DOM floating toolbar while the native overlay is active and deduplicates agentControlReturnRevision", async () => {
    resetBrowserSidebarMocks();
    sendMessage.mockClear();
    nativeBridge.platform = "electron";
    let onChanged: ((state: BrowserSidebarState) => void) | undefined;
    nativeBridge.browserSidebar.onChanged.mockImplementation((listener) => {
      onChanged = listener;
      return () => undefined;
    });
    const bounds = mockBrowserSidebarBounds();

    try {
      renderSidebarRouter();
      fireEvent.click(await screen.findByRole("button", { name: "Open browser" }));
      await waitFor(() =>
        expect(nativeBridge.browserSidebar.open).toHaveBeenCalledOnce()
      );
      const sessionId =
        nativeBridge.browserSidebar.open.mock.calls[0]?.[0].sessionId ??
        "missing-session";

      // While Main's native floating overlay is active, DOM does not render a duplicate toolbar.
      act(() => {
        onChanged?.(
          browserSidebarState(sessionId, {
            agentControl: "agent",
            agentControlOverlayActive: true,
            url: "https://example.com/docs",
          })
        );
      });
      expect(
        screen.queryByRole("toolbar", { name: "Agent controlling" })
      ).not.toBeInTheDocument();

      // When a full-window overlay suppresses the native surface, DOM floating pill mounts immediately
      // even before Main confirms agentControlOverlayActive: false.
      const suppressionClaim = "floating-control-suppression";
      act(() => claimNativeSurfaceSuppression(suppressionClaim));
      try {
        const suppressedToolbar = await screen.findByRole("toolbar", {
          name: "Agent controlling",
        });
        expect(suppressedToolbar).toHaveAttribute("data-variant", "floating");
      } finally {
        act(() => releaseNativeSurfaceSuppression(suppressionClaim));
      }
      expect(
        screen.queryByRole("toolbar", { name: "Agent controlling" })
      ).not.toBeInTheDocument();

      // When native overlay hides (e.g., modal suppression), DOM floating pill takes over.
      act(() => {
        onChanged?.(
          browserSidebarState(sessionId, {
            agentControl: "human",
            agentControlOverlayActive: false,
            url: "https://example.com/docs",
          })
        );
      });
      const fallbackToolbar = await screen.findByRole("toolbar", {
        name: "You're in control",
      });
      expect(fallbackToolbar).toHaveAttribute("data-variant", "floating");

      // Native overlay returning control increments agentControlReturnRevision: wakes agent once.
      act(() => {
        onChanged?.(
          browserSidebarState(sessionId, {
            agentControlReturnRevision: 1,
            url: "https://example.com/done?token=secret",
          })
        );
      });
      expect(sendMessage).toHaveBeenCalledTimes(1);
      expect(sendMessage).toHaveBeenCalledWith(
        expect.stringContaining("https://example.com/done"),
        { consumeDraft: false }
      );
      expect(String(sendMessage.mock.calls[0]?.[0] ?? "")).not.toContain("secret");

      // Replaying the same revision does not wake the agent a second time.
      act(() => {
        onChanged?.(
          browserSidebarState(sessionId, {
            agentControlReturnRevision: 1,
            url: "https://example.com/done",
          })
        );
      });
      expect(sendMessage).toHaveBeenCalledTimes(1);

      // Next monotonic revision (e.g. after same-session reopen) wakes the agent again.
      act(() => {
        onChanged?.(
          browserSidebarState(sessionId, {
            agentControlReturnRevision: 2,
            url: "https://example.com/reopened",
          })
        );
      });
      expect(sendMessage).toHaveBeenCalledTimes(2);

      // When native overlay is permanently unavailable, render an unobstructed inline toolbar
      // outside the native viewport so the user can still click Return to agent.
      nativeBridge.browserSidebar.setAgentControl.mockImplementationOnce(
        async ({ sessionId: targetSessionId }) =>
          browserSidebarState(targetSessionId, {
            agentControlReturnRevision: 3,
            url: "https://example.com/recovered",
          })
      );
      act(() => {
        onChanged?.(
          browserSidebarState(sessionId, {
            agentControl: "human",
            agentControlOverlayUnavailable: true,
            agentControlReturnRevision: 2,
            url: "https://example.com/recovered",
          })
        );
      });
      const inlineToolbar = await screen.findByRole("toolbar", {
        name: "You're in control",
      });
      expect(inlineToolbar).toHaveAttribute("data-variant", "inline");
      expect(inlineToolbar.closest(".comma-chat-sidebar-browser-viewport")).toBeNull();
      fireEvent.click(screen.getByRole("button", { name: "Return to agent" }));
      await waitFor(() => expect(sendMessage).toHaveBeenCalledTimes(3));
    } finally {
      bounds.mockRestore();
      nativeBridge.platform = "web";
    }
  });

  it("stores native URL metadata without replaying it as navigation intent", async () => {
    resetBrowserSidebarMocks();
    nativeBridge.platform = "electron";
    let onChanged: ((state: BrowserSidebarState) => void) | undefined;
    nativeBridge.browserSidebar.onChanged.mockImplementation((listener) => {
      onChanged = listener;
      return () => undefined;
    });
    const bounds = mockBrowserSidebarBounds();

    try {
      renderSidebarRouter();
      fireEvent.click(await screen.findByRole("button", { name: "Open browser" }));
      await waitFor(() =>
        expect(nativeBridge.browserSidebar.open).toHaveBeenCalledOnce()
      );
      const firstOpen = nativeBridge.browserSidebar.open.mock.calls[0]?.[0];
      expect(firstOpen).toEqual(
        expect.objectContaining({
          navigationRevision: 1,
          url: "https://example.com/docs",
        })
      );

      act(() => {
        onChanged?.(
          browserSidebarState(firstOpen?.sessionId ?? "missing-session", {
            canGoBack: true,
            canGoForward: false,
            loading: false,
            title: "Visited page",
            url: "https://example.com/visited",
          })
        );
      });

      await waitFor(() =>
        expect(screen.getByRole("textbox", { name: "Address" })).toHaveValue(
          "https://example.com/visited"
        )
      );
      expect(screen.getByRole("tab", { name: "Visited page" })).toBeVisible();
      expect(nativeBridge.browserSidebar.open).toHaveBeenCalledOnce();

      const address = screen.getByRole("textbox", { name: "Address" });
      fireEvent.focus(address);
      fireEvent.change(address, { target: { value: "example.com/requested" } });
      fireEvent.submit(screen.getByRole("form", { name: "Browser navigation" }));

      await waitFor(() =>
        expect(nativeBridge.browserSidebar.update).toHaveBeenCalledWith({
          sessionId: firstOpen?.sessionId,
          url: "https://example.com/requested",
        })
      );
      expect(
        nativeBridge.browserSidebar.update.mock.calls.filter(
          ([input]) => input.url === "https://example.com/requested"
        )
      ).toHaveLength(1);
      expect(nativeBridge.browserSidebar.open).toHaveBeenCalledOnce();
    } finally {
      bounds.mockRestore();
      resetBrowserSidebarMocks();
    }
  });

  it("retains native metadata for a hidden host and recovers its destroyed view at the latest URL", async () => {
    resetBrowserSidebarMocks();
    nativeBridge.platform = "electron";
    let onChanged: ((state: BrowserSidebarState) => void) | undefined;
    nativeBridge.browserSidebar.onChanged.mockImplementation((listener) => {
      onChanged = listener;
      return () => undefined;
    });
    const bounds = mockBrowserSidebarBounds();

    try {
      const { router } = renderSidebarRouter();
      fireEvent.click(await screen.findByRole("button", { name: "Open task" }));
      await waitFor(() =>
        expect(router.state.location.pathname).toBe(
          "/tasks/workspace-1/grp_test/task-a"
        )
      );
      await act(async () => {
        await router.navigate({ to: "/" });
      });
      fireEvent.click(await screen.findByRole("button", { name: "Open browser" }));
      await waitFor(() =>
        expect(nativeBridge.browserSidebar.open).toHaveBeenCalledOnce()
      );
      const firstOpen = nativeBridge.browserSidebar.open.mock.calls[0]?.[0];
      const sessionId = firstOpen?.sessionId ?? "missing-session";

      fireEvent.click(screen.getByRole("tab", { name: "Task A" }));
      fireEvent.click(screen.getByRole("button", { name: "Open task" }));
      await waitFor(() =>
        expect(router.state.location.pathname).toBe(
          "/tasks/workspace-1/grp_test/task-a"
        )
      );

      act(() => {
        onChanged?.(
          browserSidebarState(sessionId, {
            title: "Hidden latest",
            url: "https://example.com/hidden-latest",
            visible: false,
          })
        );
        onChanged?.(
          browserSidebarState(sessionId, {
            active: false,
            visible: false,
          })
        );
      });

      await act(async () => {
        await router.navigate({ to: "/" });
      });
      const retainedTab = await screen.findByRole("tab", {
        name: "Hidden latest",
      });
      fireEvent.click(retainedTab);

      await waitFor(() =>
        expect(nativeBridge.browserSidebar.open).toHaveBeenCalledTimes(2)
      );
      expect(nativeBridge.browserSidebar.open.mock.calls[1]?.[0]).toEqual(
        expect.objectContaining({
          navigationRevision: firstOpen?.navigationRevision,
          sessionId,
          url: "https://example.com/hidden-latest",
        })
      );
    } finally {
      bounds.mockRestore();
      resetBrowserSidebarMocks();
    }
  });

  it("does not let a delayed old open hide a remounted same-session view", async () => {
    resetBrowserSidebarMocks();
    nativeBridge.platform = "electron";
    let resolveOldOpen: ((state: BrowserSidebarState) => void) | undefined;
    const pendingOldOpen = new Promise<BrowserSidebarState>((resolve) => {
      resolveOldOpen = resolve;
    });
    const nativeVisibility = new Map<string, boolean>();
    let openCount = 0;
    nativeBridge.browserSidebar.open.mockImplementation(async (input) => {
      openCount += 1;
      if (openCount === 1) return pendingOldOpen;
      nativeVisibility.set(input.sessionId, true);
      return browserSidebarState(input.sessionId, {
        url: input.url,
        visible: true,
      });
    });
    nativeBridge.browserSidebar.update.mockImplementation(async (input) => {
      if (input.visible !== undefined) {
        nativeVisibility.set(input.sessionId, input.visible);
      }
      return browserSidebarState(input.sessionId, {
        visible: nativeVisibility.get(input.sessionId) ?? false,
      });
    });
    const bounds = mockBrowserSidebarBounds();

    try {
      const { router } = renderSidebarRouter();
      fireEvent.click(await screen.findByRole("button", { name: "Open task" }));
      await waitFor(() =>
        expect(router.state.location.pathname).toBe(
          "/tasks/workspace-1/grp_test/task-a"
        )
      );
      await act(async () => {
        await router.navigate({ to: "/" });
      });

      fireEvent.click(await screen.findByRole("button", { name: "Open browser" }));
      await waitFor(() =>
        expect(nativeBridge.browserSidebar.open).toHaveBeenCalledOnce()
      );
      const sessionId =
        nativeBridge.browserSidebar.open.mock.calls[0]?.[0].sessionId ??
        "missing-remounted-session";

      await act(async () => {
        await router.navigate({
          params: {
            conversationId: "task-a",
            groupId: "grp_test",
            workspaceId: "workspace-1",
          },
          to: "/tasks/$workspaceId/$groupId/$conversationId",
        });
      });
      await waitFor(() =>
        expect(nativeBridge.browserSidebar.update).toHaveBeenCalledWith({
          sessionId,
          visible: false,
        })
      );

      await act(async () => {
        await router.navigate({ to: "/" });
      });
      expect(await screen.findByTestId("mock-conversation-task-a")).toBeVisible();
      fireEvent.click(await screen.findByRole("tab", { name: "Documentation" }));
      await waitFor(() =>
        expect(nativeBridge.browserSidebar.open).toHaveBeenCalledTimes(2)
      );
      expect(nativeBridge.browserSidebar.open.mock.calls[1]?.[0].sessionId).toBe(
        sessionId
      );
      await waitFor(() => expect(nativeVisibility.get(sessionId)).toBe(true));

      nativeBridge.browserSidebar.update.mockClear();
      await act(async () => {
        resolveOldOpen?.(
          browserSidebarState(sessionId, {
            url: "https://example.com/docs",
            visible: true,
          })
        );
        await pendingOldOpen;
        await Promise.resolve();
      });

      expect(nativeBridge.browserSidebar.update).not.toHaveBeenCalledWith({
        sessionId,
        visible: false,
      });
      expect(nativeVisibility.get(sessionId)).toBe(true);
    } finally {
      bounds.mockRestore();
      resetBrowserSidebarMocks();
    }
  });

  it.each([
    { capacity: false, settlement: "successful non-capacity response" },
    { capacity: true, settlement: "capacity response" },
  ])(
    "keeps the newest navigation when an older $settlement settles last",
    async ({ capacity }) => {
      resetBrowserSidebarMocks();
      nativeBridge.platform = "electron";
      const staleUrl = "https://example.com/two";
      const currentUrl = "https://example.com/three";
      let resolveStaleOpen: ((state: BrowserSidebarState) => void) | undefined;
      const pendingStaleOpen = new Promise<BrowserSidebarState>((resolve) => {
        resolveStaleOpen = resolve;
      });
      const nativeUrls = new Map<string, string>();
      let heldStaleOpen = false;
      nativeBridge.browserSidebar.open.mockImplementation(async (input) => {
        nativeUrls.set(input.sessionId, input.url);
        const state = browserSidebarState(input.sessionId, { url: input.url });
        if (input.url === staleUrl && !heldStaleOpen) {
          heldStaleOpen = true;
          return pendingStaleOpen;
        }
        return state;
      });
      nativeBridge.browserSidebar.update.mockImplementation(async (input) => {
        if (input.url) nativeUrls.set(input.sessionId, input.url);
        return browserSidebarState(input.sessionId, {
          url: nativeUrls.get(input.sessionId),
        });
      });
      const bounds = mockBrowserSidebarBounds();

      try {
        renderSidebarRouter();
        fireEvent.click(await screen.findByRole("button", { name: "Open browser" }));
        await waitFor(() =>
          expect(nativeBridge.browserSidebar.open).toHaveBeenCalledOnce()
        );
        const sessionId =
          nativeBridge.browserSidebar.open.mock.calls[0]?.[0].sessionId ??
          "missing-navigation-session";

        fireEvent.click(
          screen.getByRole("button", { name: "Navigate browser to two" })
        );
        await waitFor(() =>
          expect(
            nativeBridge.browserSidebar.open.mock.calls.some(
              ([input]) => input.sessionId === sessionId && input.url === staleUrl
            )
          ).toBe(true)
        );

        fireEvent.click(
          screen.getByRole("button", { name: "Navigate browser to three" })
        );
        await waitFor(() =>
          expect(
            nativeBridge.browserSidebar.open.mock.calls.some(
              ([input]) => input.sessionId === sessionId && input.url === currentUrl
            )
          ).toBe(true)
        );
        await waitFor(() => expect(nativeUrls.get(sessionId)).toBe(currentUrl));
        const openCountBeforeStaleSettlement =
          nativeBridge.browserSidebar.open.mock.calls.length;

        await act(async () => {
          resolveStaleOpen?.(
            browserSidebarState(
              sessionId,
              capacity
                ? {
                    active: false,
                    reason: "Browser sidebar capacity is temporarily full.",
                    reasonCode: "capacity",
                    url: staleUrl,
                    visible: false,
                  }
                : { url: staleUrl, visible: true }
            )
          );
          await pendingStaleOpen;
          await Promise.resolve();
        });

        expect(screen.getByRole("textbox", { name: "Address" })).toHaveValue(
          currentUrl
        );
        expect(nativeUrls.get(sessionId)).toBe(currentUrl);
        expect(nativeBridge.browserSidebar.open).toHaveBeenCalledTimes(
          openCountBeforeStaleSettlement
        );
      } finally {
        bounds.mockRestore();
        resetBrowserSidebarMocks();
      }
    }
  );

  it("does not let a delayed navigation settlement overwrite a remounted same-session view", async () => {
    resetBrowserSidebarMocks();
    nativeBridge.platform = "electron";
    const staleUrl = "https://example.com/two";
    const currentUrl = "https://example.com/three";
    let resolveStaleOpen: ((state: BrowserSidebarState) => void) | undefined;
    const pendingStaleOpen = new Promise<BrowserSidebarState>((resolve) => {
      resolveStaleOpen = resolve;
    });
    let onChanged: ((state: BrowserSidebarState) => void) | undefined;
    nativeBridge.browserSidebar.onChanged.mockImplementation((listener) => {
      onChanged = listener;
      return () => undefined;
    });
    const nativeUrls = new Map<string, string>();
    let heldStaleOpen = false;
    nativeBridge.browserSidebar.open.mockImplementation(async (input) => {
      nativeUrls.set(input.sessionId, input.url);
      const state = browserSidebarState(input.sessionId, {
        url: input.url,
        visible: true,
      });
      if (input.url === staleUrl && !heldStaleOpen) {
        heldStaleOpen = true;
        return pendingStaleOpen;
      }
      return state;
    });
    nativeBridge.browserSidebar.update.mockImplementation(async (input) => {
      if (input.url) nativeUrls.set(input.sessionId, input.url);
      return browserSidebarState(input.sessionId, {
        url: nativeUrls.get(input.sessionId),
        visible: input.visible ?? true,
      });
    });
    const bounds = mockBrowserSidebarBounds();

    try {
      const { router } = renderSidebarRouter();
      fireEvent.click(await screen.findByRole("button", { name: "Open task" }));
      await waitFor(() =>
        expect(router.state.location.pathname).toBe(
          "/tasks/workspace-1/grp_test/task-a"
        )
      );
      await act(async () => {
        await router.navigate({ to: "/" });
      });
      fireEvent.click(await screen.findByRole("button", { name: "Open browser" }));
      await waitFor(() =>
        expect(nativeBridge.browserSidebar.open).toHaveBeenCalledOnce()
      );
      const sessionId =
        nativeBridge.browserSidebar.open.mock.calls[0]?.[0].sessionId ??
        "missing-navigation-session";

      const firstAddress = screen.getByRole("textbox", { name: "Address" });
      fireEvent.focus(firstAddress);
      fireEvent.change(firstAddress, { target: { value: staleUrl } });
      fireEvent.submit(screen.getByRole("form", { name: "Browser navigation" }));
      fireEvent.blur(firstAddress);
      await waitFor(() => expect(nativeUrls.get(sessionId)).toBe(staleUrl));
      act(() =>
        onChanged?.(
          browserSidebarState(sessionId, {
            active: false,
            url: staleUrl,
            visible: false,
          })
        )
      );
      await waitFor(() =>
        expect(
          nativeBridge.browserSidebar.open.mock.calls.filter(
            ([input]) => input.sessionId === sessionId && input.url === staleUrl
          )
        ).toHaveLength(1)
      );
      act(() =>
        onChanged?.(
          browserSidebarState(sessionId, {
            url: staleUrl,
            visible: true,
          })
        )
      );

      await act(async () => {
        await router.navigate({
          params: {
            conversationId: "task-a",
            groupId: "grp_test",
            workspaceId: "workspace-1",
          },
          to: "/tasks/$workspaceId/$groupId/$conversationId",
        });
      });
      await waitFor(() =>
        expect(nativeBridge.browserSidebar.update).toHaveBeenCalledWith({
          sessionId,
          visible: false,
        })
      );
      await act(async () => {
        await router.navigate({ to: "/" });
      });
      expect(await screen.findByTestId("mock-conversation-task-a")).toBeVisible();
      fireEvent.click(await screen.findByRole("tab", { name: "Documentation" }));
      await waitFor(() =>
        expect(
          nativeBridge.browserSidebar.open.mock.calls.filter(
            ([input]) => input.sessionId === sessionId && input.url === staleUrl
          )
        ).toHaveLength(2)
      );

      const currentAddress = screen.getByRole("textbox", { name: "Address" });
      fireEvent.focus(currentAddress);
      fireEvent.change(currentAddress, { target: { value: currentUrl } });
      fireEvent.submit(screen.getByRole("form", { name: "Browser navigation" }));
      fireEvent.blur(currentAddress);
      await waitFor(() =>
        expect(nativeBridge.browserSidebar.update).toHaveBeenCalledWith({
          sessionId,
          url: currentUrl,
        })
      );
      await waitFor(() => expect(nativeUrls.get(sessionId)).toBe(currentUrl));
      expect(currentAddress).toHaveValue(currentUrl);

      await act(async () => {
        resolveStaleOpen?.(
          browserSidebarState(sessionId, {
            url: staleUrl,
            visible: true,
          })
        );
        await pendingStaleOpen;
        await Promise.resolve();
      });

      expect(screen.getByRole("textbox", { name: "Address" })).toHaveValue(currentUrl);
      expect(nativeUrls.get(sessionId)).toBe(currentUrl);
    } finally {
      bounds.mockRestore();
      resetBrowserSidebarMocks();
    }
  });

  it("retries a capacity-blocked page once after a native session releases capacity", async () => {
    resetBrowserSidebarMocks();
    nativeBridge.platform = "electron";
    let onChanged: ((state: BrowserSidebarState) => void) | undefined;
    nativeBridge.browserSidebar.onChanged.mockImplementation((listener) => {
      onChanged = listener;
      return () => undefined;
    });
    const bounds = mockBrowserSidebarBounds();

    try {
      renderSidebarRouter();
      fireEvent.click(await screen.findByRole("button", { name: "Open browser" }));
      await waitFor(() =>
        expect(nativeBridge.browserSidebar.open).toHaveBeenCalledOnce()
      );
      fireEvent.click(screen.getByRole("button", { name: "Open next browser" }));
      await waitFor(() =>
        expect(nativeBridge.browserSidebar.open).toHaveBeenCalledTimes(2)
      );
      const releasingSessionId = "native-session-forgotten-by-renderer";
      act(() => onChanged?.(browserSidebarState(releasingSessionId)));

      nativeBridge.browserSidebar.open.mockImplementationOnce(async (input) =>
        browserSidebarState(input.sessionId, {
          active: false,
          reason: "Browser sidebar capacity is temporarily full.",
          reasonCode: "capacity",
          visible: false,
        })
      );
      fireEvent.click(screen.getByRole("button", { name: "Open next browser" }));
      await waitFor(() =>
        expect(nativeBridge.browserSidebar.open).toHaveBeenCalledTimes(3)
      );
      const blockedOpen = nativeBridge.browserSidebar.open.mock.calls[2]?.[0];
      await act(
        () =>
          new Promise<void>((resolve) => {
            queueMicrotask(resolve);
          })
      );
      expect(nativeBridge.browserSidebar.open).toHaveBeenCalledTimes(3);
      const blockedTab = screen
        .getAllByRole("tab", { name: "Next documentation" })
        .find((tab) => tab.getAttribute("aria-selected") === "true");
      expect(blockedTab).toBeTruthy();
      if (!blockedTab) throw new Error("Expected a selected capacity-blocked tab.");
      fireEvent.click(screen.getByRole("tab", { name: "Task A" }));
      fireEvent.click(blockedTab);
      await act(
        () =>
          new Promise<void>((resolve) => {
            queueMicrotask(resolve);
          })
      );
      expect(nativeBridge.browserSidebar.open).toHaveBeenCalledTimes(3);

      const releasedState = browserSidebarState(releasingSessionId, {
        active: false,
        visible: false,
      });
      act(() => onChanged?.(releasedState));

      await waitFor(() =>
        expect(nativeBridge.browserSidebar.open).toHaveBeenCalledTimes(4)
      );
      expect(nativeBridge.browserSidebar.open.mock.calls[3]?.[0]).toEqual(
        expect.objectContaining({
          navigationRevision: blockedOpen?.navigationRevision,
          sessionId: blockedOpen?.sessionId,
          url: blockedOpen?.url,
        })
      );

      act(() => onChanged?.(releasedState));
      await act(
        () =>
          new Promise<void>((resolve) => {
            queueMicrotask(resolve);
          })
      );
      expect(nativeBridge.browserSidebar.open).toHaveBeenCalledTimes(4);
    } finally {
      bounds.mockRestore();
      resetBrowserSidebarMocks();
    }
  });

  it("retries after rejected cleanup reconciles an inactive native session", async () => {
    resetBrowserSidebarMocks();
    nativeBridge.platform = "electron";
    const bounds = mockBrowserSidebarBounds();

    try {
      renderSidebarRouter();
      fireEvent.click(await screen.findByRole("button", { name: "Open browser" }));
      await waitFor(() =>
        expect(nativeBridge.browserSidebar.open).toHaveBeenCalledOnce()
      );
      const releasingSessionId =
        nativeBridge.browserSidebar.open.mock.calls[0]?.[0].sessionId ??
        "missing-releasing-session";

      fireEvent.click(screen.getByRole("button", { name: "Open next browser" }));
      await waitFor(() =>
        expect(nativeBridge.browserSidebar.open).toHaveBeenCalledTimes(2)
      );

      nativeBridge.browserSidebar.open.mockImplementationOnce(async (input) =>
        browserSidebarState(input.sessionId, {
          active: false,
          reason: "Browser sidebar capacity is temporarily full.",
          reasonCode: "capacity",
          visible: false,
        })
      );
      fireEvent.click(screen.getByRole("button", { name: "Open next browser" }));
      await waitFor(() =>
        expect(nativeBridge.browserSidebar.open).toHaveBeenCalledTimes(3)
      );
      const blockedOpen = nativeBridge.browserSidebar.open.mock.calls[2]?.[0];
      await act(
        () =>
          new Promise<void>((resolve) => {
            queueMicrotask(resolve);
          })
      );

      let cleanupRejected = false;
      nativeBridge.browserSidebar.close.mockImplementationOnce(async () => {
        cleanupRejected = true;
        throw new Error("close acknowledgement lost");
      });
      nativeBridge.browserSidebar.update.mockImplementation(async (input) => {
        if (
          cleanupRejected &&
          input.sessionId === releasingSessionId &&
          input.visible === false
        ) {
          return browserSidebarState(releasingSessionId, {
            active: false,
            visible: false,
          });
        }
        return browserSidebarState(input.sessionId, {
          visible: input.visible ?? true,
        });
      });

      fireEvent.click(screen.getByRole("button", { name: "Close Documentation" }));

      await waitFor(() =>
        expect(nativeBridge.browserSidebar.close).toHaveBeenCalledWith({
          sessionId: releasingSessionId,
        })
      );
      await waitFor(() =>
        expect(nativeBridge.browserSidebar.update).toHaveBeenCalledWith({
          sessionId: releasingSessionId,
          visible: false,
        })
      );
      await waitFor(() =>
        expect(nativeBridge.browserSidebar.open).toHaveBeenCalledTimes(4)
      );
      expect(nativeBridge.browserSidebar.open.mock.calls[3]?.[0]).toEqual(
        expect.objectContaining({
          navigationRevision: blockedOpen?.navigationRevision,
          sessionId: blockedOpen?.sessionId,
          url: blockedOpen?.url,
        })
      );

      await act(
        () =>
          new Promise<void>((resolve) => {
            queueMicrotask(resolve);
          })
      );
      expect(nativeBridge.browserSidebar.open).toHaveBeenCalledTimes(4);
    } finally {
      bounds.mockRestore();
      resetBrowserSidebarMocks();
      nativeBridge.browserSidebar.close.mockReset();
      nativeBridge.browserSidebar.close.mockImplementation(async () => ({
        active: false,
        available: true,
      }));
    }
  });

  it("retains the opening epoch when a delayed capacity reply unmounts with its host", async () => {
    resetBrowserSidebarMocks();
    nativeBridge.platform = "electron";
    let onChanged: ((state: BrowserSidebarState) => void) | undefined;
    nativeBridge.browserSidebar.onChanged.mockImplementation((listener) => {
      onChanged = listener;
      return () => undefined;
    });
    let resolveCapacity: ((state: BrowserSidebarState) => void) | undefined;
    const delayedCapacity = new Promise<BrowserSidebarState>((resolve) => {
      resolveCapacity = resolve;
    });
    const bounds = mockBrowserSidebarBounds();

    try {
      const { router } = renderSidebarRouter();
      fireEvent.click(await screen.findByRole("button", { name: "Open task" }));
      await waitFor(() =>
        expect(router.state.location.pathname).toBe(
          "/tasks/workspace-1/grp_test/task-a"
        )
      );
      await act(async () => {
        await router.navigate({ to: "/" });
      });

      fireEvent.click(await screen.findByRole("button", { name: "Open browser" }));
      await waitFor(() =>
        expect(nativeBridge.browserSidebar.open).toHaveBeenCalledOnce()
      );
      const releasingSessionId = "delayed-reply-capacity-holder";
      act(() => onChanged?.(browserSidebarState(releasingSessionId)));

      nativeBridge.browserSidebar.open.mockImplementationOnce(
        async () => delayedCapacity
      );
      fireEvent.click(screen.getByRole("button", { name: "Open next browser" }));
      await waitFor(() =>
        expect(nativeBridge.browserSidebar.open).toHaveBeenCalledTimes(2)
      );
      const blockedOpen = nativeBridge.browserSidebar.open.mock.calls[1]?.[0];
      const capacityState = browserSidebarState(
        blockedOpen?.sessionId ?? "missing-blocked-session",
        {
          active: false,
          reason: "Browser sidebar capacity is temporarily full.",
          reasonCode: "capacity",
          visible: false,
        }
      );

      act(() => onChanged?.(capacityState));
      act(() =>
        onChanged?.(
          browserSidebarState(releasingSessionId, {
            active: false,
            visible: false,
          })
        )
      );
      expect(nativeBridge.browserSidebar.open).toHaveBeenCalledTimes(2);

      await act(async () => {
        fireEvent.click(screen.getByRole("tab", { name: "Task A" }));
        resolveCapacity?.(capacityState);
        await delayedCapacity;
        onChanged?.(capacityState);
        await router.navigate({
          params: {
            conversationId: "task-a",
            groupId: "grp_test",
            workspaceId: "workspace-1",
          },
          to: "/tasks/$workspaceId/$groupId/$conversationId",
        });
      });
      expect(screen.getByTestId("main-conversation")).toHaveTextContent("task-a");
      expect(nativeBridge.browserSidebar.open).toHaveBeenCalledTimes(2);

      await act(async () => {
        await router.navigate({ to: "/" });
      });
      expect(await screen.findByTestId("mock-conversation-task-a")).toBeVisible();
      const blockedAttemptsBeforeSelection =
        nativeBridge.browserSidebar.open.mock.calls.filter(
          ([input]) => input.sessionId === blockedOpen?.sessionId
        ).length;
      expect(blockedAttemptsBeforeSelection).toBe(1);
      fireEvent.click(await screen.findByRole("tab", { name: "Next documentation" }));

      await waitFor(() =>
        expect(
          nativeBridge.browserSidebar.open.mock.calls.filter(
            ([input]) => input.sessionId === blockedOpen?.sessionId
          )
        ).toHaveLength(2)
      );
      expect(nativeBridge.browserSidebar.open.mock.calls.at(-1)?.[0]).toEqual(
        expect.objectContaining({
          navigationRevision: blockedOpen?.navigationRevision,
          sessionId: blockedOpen?.sessionId,
          url: blockedOpen?.url,
        })
      );
    } finally {
      bounds.mockRestore();
      resetBrowserSidebarMocks();
    }
  });

  it("reopens inactive visible pages once without retrying an inactive reopen", async () => {
    resetBrowserSidebarMocks();
    nativeBridge.platform = "electron";
    let onChanged: ((state: BrowserSidebarState) => void) | undefined;
    nativeBridge.browserSidebar.onChanged.mockImplementation((listener) => {
      onChanged = listener;
      return () => undefined;
    });
    let failNextVisibleUpdate = false;
    nativeBridge.browserSidebar.update.mockImplementation(async (input) => {
      if (input.visible === true && failNextVisibleUpdate) {
        failNextVisibleUpdate = false;
        return browserSidebarState(input.sessionId, {
          active: false,
          visible: false,
        });
      }
      return browserSidebarState(input.sessionId, {
        visible: input.visible ?? true,
      });
    });
    const bounds = mockBrowserSidebarBounds();

    try {
      renderSidebarRouter();
      fireEvent.click(await screen.findByRole("button", { name: "Open browser" }));
      await waitFor(() =>
        expect(nativeBridge.browserSidebar.open).toHaveBeenCalledOnce()
      );
      fireEvent.click(screen.getByRole("tab", { name: "Task A" }));
      await waitFor(() =>
        expect(nativeBridge.browserSidebar.update).toHaveBeenCalledWith({
          sessionId: expect.stringContaining(`${commaCenterSessionId}::`),
          visible: false,
        })
      );

      failNextVisibleUpdate = true;
      fireEvent.click(screen.getByRole("tab", { name: "Documentation" }));
      // The inactive answer resolves, and the page reopens from it.
      await advance(0);
      expect(nativeBridge.browserSidebar.open).toHaveBeenCalledTimes(2);

      const firstOpen = nativeBridge.browserSidebar.open.mock.calls[0]?.[0];
      const sessionId = firstOpen?.sessionId;
      expect(nativeBridge.browserSidebar.open.mock.calls[1]?.[0]).toEqual(
        expect.objectContaining({
          navigationRevision: firstOpen?.navigationRevision,
          sessionId,
          url: firstOpen?.url,
        })
      );
      nativeBridge.browserSidebar.open.mockImplementationOnce(async (input) =>
        browserSidebarState(input.sessionId, { active: false, visible: false })
      );
      const inactiveState = browserSidebarState(sessionId ?? "missing-session", {
        active: false,
        visible: false,
      });
      act(() => onChanged?.(inactiveState));
      await waitFor(() =>
        expect(nativeBridge.browserSidebar.open).toHaveBeenCalledTimes(3)
      );
      expect(nativeBridge.browserSidebar.open.mock.calls[2]?.[0]).toEqual(
        expect.objectContaining({
          navigationRevision: firstOpen?.navigationRevision,
          sessionId,
          url: firstOpen?.url,
        })
      );

      act(() => onChanged?.(inactiveState));
      await advance(0);
      expect(nativeBridge.browserSidebar.open).toHaveBeenCalledTimes(3);
    } finally {
      bounds.mockRestore();
      resetBrowserSidebarMocks();
    }
  });

  it("passes the exact renderer-evicted session to Main before a capacity open", async () => {
    resetBrowserSidebarMocks();
    nativeBridge.platform = "electron";
    nativeBridge.browserSidebar.close.mockClear();
    nativeBridge.browserSidebar.close.mockImplementation(async ({ sessionId }) =>
      browserSidebarState(sessionId, { active: false, visible: false })
    );
    const bounds = mockBrowserSidebarBounds();

    try {
      renderCapacityFenceRouter();
      await flush();
      // The harness's controls stay mounted for the whole test.
      const openProtected = control("Open protected browser page");
      const showAdmitting = control("Show admitting browser host");
      const openOther = control("Open a page in the next other host");
      const openNext = control("Open next admitting browser page");
      const addBlank = control("Add admitting blank page");
      const fillBlank = control("Fill admitting blank page");
      fireEvent.click(openProtected);
      await flush();
      expect(nativeBridge.browserSidebar.open).toHaveBeenCalledOnce();
      const protectedSessionId =
        nativeBridge.browserSidebar.open.mock.calls[0]?.[0].sessionId;
      expect(
        nativeBridge.browserSidebar.open.mock.calls[0]?.[0].closeBeforeOpenSessionIds
      ).toEqual([]);
      expect(protectedSessionId).toContain(
        `${chatSidebarHostKey(protectedCapacityHost)}::`
      );

      fireEvent.click(showAdmitting);
      await flush();
      expect(screen.getByTestId("capacity-active-host")).toHaveTextContent(
        admittingCapacityHost.conversationId
      );

      // The window's page sessions count across its hosts. Pages in hosts it
      // does not show take most of the room, so only a few pages of the shown
      // host render; each is its host's active page, which eviction takes last.
      const admittingPages = 5;
      const otherPages = maxBrowserSidebarSessionsPerOwner - 1 - admittingPages;
      for (let index = 0; index < otherPages; index += 1) {
        fireEvent.click(openOther);
        await flush();
      }
      expect(nativeBridge.browserSidebar.open).toHaveBeenCalledOnce();

      for (let index = 0; index < admittingPages; index += 1) {
        fireEvent.click(openNext);
        await flush();
        expect(nativeBridge.browserSidebar.open).toHaveBeenCalledTimes(index + 2);
      }

      const admittingHostPrefix = `${chatSidebarHostKey(admittingCapacityHost)}::`;
      const victimSessionId = nativeBridge.browserSidebar.open.mock.calls
        .map(([input]) => input.sessionId)
        .find((sessionId) => sessionId.startsWith(admittingHostPrefix));
      expect(victimSessionId).toBeTruthy();

      fireEvent.click(addBlank);
      await flush();
      expect(screen.getByTestId("capacity-page-count")).toHaveTextContent(
        String(admittingPages + 1)
      );
      const openCountBeforeAdmission =
        nativeBridge.browserSidebar.open.mock.calls.length;
      nativeBridge.browserSidebar.close.mockClear();

      fireEvent.click(fillBlank);

      await flush();
      expect(nativeBridge.browserSidebar.open).toHaveBeenCalledTimes(
        openCountBeforeAdmission + 1
      );
      expect(nativeBridge.browserSidebar.open.mock.calls.at(-1)?.[0]).toEqual(
        expect.objectContaining({
          closeBeforeOpenSessionIds: [victimSessionId],
          sessionId: expect.stringMatching(
            new RegExp(`^${escapeRegExp(admittingHostPrefix)}`)
          ),
          url: "https://example.com/admitted",
        })
      );
      await flush();
      expect(nativeBridge.browserSidebar.close).toHaveBeenCalledWith({
        sessionId: victimSessionId,
      });
      expect(nativeBridge.browserSidebar.close).not.toHaveBeenCalledWith({
        sessionId: protectedSessionId,
      });
    } finally {
      bounds.mockRestore();
      resetBrowserSidebarMocks();
      nativeBridge.browserSidebar.close.mockReset();
      nativeBridge.browserSidebar.close.mockImplementation(async () => ({
        active: false,
        available: true,
      }));
    }
  });

  it("waits for usable geometry before latching an inactive-page recovery", async () => {
    resetBrowserSidebarMocks();
    nativeBridge.platform = "electron";
    let onChanged: ((state: BrowserSidebarState) => void) | undefined;
    nativeBridge.browserSidebar.onChanged.mockImplementation((listener) => {
      onChanged = listener;
      return () => undefined;
    });
    const bounds = mockBrowserSidebarBounds();
    const readyBounds = document.createElement("div").getBoundingClientRect();
    let geometryReady = true;
    let zeroBoundsReads = 0;
    bounds.mockImplementation(() => {
      if (geometryReady) return readyBounds;
      zeroBoundsReads += 1;
      return {
        bottom: 0,
        height: 0,
        left: 0,
        right: 0,
        toJSON: () => ({}),
        top: 0,
        width: 0,
        x: 0,
        y: 0,
      };
    });

    try {
      renderSidebarRouter();
      await flush();
      fireEvent.click(screen.getByRole("button", { name: "Open browser" }));
      await flush();
      expect(nativeBridge.browserSidebar.open).toHaveBeenCalledOnce();
      await advance(frameMs);

      const firstOpen = nativeBridge.browserSidebar.open.mock.calls[0]?.[0];
      const inactiveState = browserSidebarState(
        firstOpen?.sessionId ?? "missing-session",
        { active: false, visible: false }
      );
      nativeBridge.browserSidebar.open.mockImplementationOnce(async (input) =>
        browserSidebarState(input.sessionId, { active: false, visible: false })
      );
      geometryReady = false;
      act(() => onChanged?.(inactiveState));

      await flush();
      expect(zeroBoundsReads).toBeGreaterThan(0);
      expect(nativeBridge.browserSidebar.open).toHaveBeenCalledOnce();

      geometryReady = true;
      act(() => window.dispatchEvent(new Event("resize")));

      // The viewport rereads its geometry on the next frame.
      await advance(frameMs);
      expect(nativeBridge.browserSidebar.open).toHaveBeenCalledTimes(2);
      expect(nativeBridge.browserSidebar.open.mock.calls[1]?.[0]).toEqual(
        expect.objectContaining({
          navigationRevision: firstOpen?.navigationRevision,
          sessionId: firstOpen?.sessionId,
          url: firstOpen?.url,
        })
      );

      act(() => {
        onChanged?.(inactiveState);
        window.dispatchEvent(new Event("resize"));
      });
      await advance(frameMs);
      expect(nativeBridge.browserSidebar.open).toHaveBeenCalledTimes(2);
    } finally {
      bounds.mockRestore();
      resetBrowserSidebarMocks();
    }
  });

  it("keeps the native browser view alive while switching between Browser and Chat", async () => {
    nativeBridge.platform = "electron";
    nativeBridge.browserSidebar.open.mockClear();
    const reloadedState = {
      active: true,
      available: true,
      canGoBack: false,
      canGoForward: false,
      loading: false,
      sessionId: `${commaCenterSessionId}::reload-page`,
      url: "https://example.com/docs",
      visible: true,
    };
    let resolveReload: ((state: typeof reloadedState) => void) | undefined;
    const pendingReload = new Promise<typeof reloadedState>((resolve) => {
      resolveReload = resolve;
    });
    nativeBridge.browserSidebar.navigate.mockImplementationOnce(
      async () => pendingReload
    );
    const bounds = vi
      .spyOn(HTMLElement.prototype, "getBoundingClientRect")
      .mockReturnValue({
        bottom: 640,
        height: 600,
        left: 0,
        right: 1_240,
        toJSON: () => ({}),
        top: 40,
        width: 1_240,
        x: 0,
        y: 40,
      });
    try {
      renderSidebarRouter();

      fireEvent.click(await screen.findByRole("button", { name: "Open browser" }));
      await waitFor(() =>
        expect(nativeBridge.browserSidebar.open).toHaveBeenCalledOnce()
      );
      expect(screen.getByRole("textbox", { name: "Address" })).toHaveValue(
        "https://example.com/docs"
      );
      await waitFor(() =>
        expect(screen.getByRole("button", { name: "Reload" })).toBeEnabled()
      );
      const reloadButton = screen.getByRole("button", { name: "Reload" });
      expect(reloadButton.querySelector("svg")).not.toBeNull();
      expect(reloadButton).not.toHaveTextContent("Reload");
      fireEvent.click(reloadButton);
      await waitFor(() =>
        expect(nativeBridge.browserSidebar.navigate).toHaveBeenCalledWith({
          action: "reload",
          sessionId: expect.stringContaining(`${commaCenterSessionId}::`),
        })
      );

      const addressInput = screen.getByRole("textbox", { name: "Address" });
      fireEvent.focus(addressInput);
      fireEvent.change(addressInput, {
        target: { value: "example.org/next" },
      });
      await act(async () => {
        resolveReload?.(reloadedState);
        await pendingReload;
      });
      expect(addressInput).toHaveValue("example.org/next");
      fireEvent.submit(screen.getByRole("form", { name: "Browser navigation" }));
      await waitFor(() =>
        expect(nativeBridge.browserSidebar.update).toHaveBeenCalledWith({
          sessionId: expect.stringContaining(`${commaCenterSessionId}::`),
          url: "https://example.org/next",
        })
      );
      bounds.mockReturnValue({
        bottom: 640,
        height: 600,
        left: 40,
        right: 1_280,
        toJSON: () => ({}),
        top: 40,
        width: 1_240,
        x: 40,
        y: 40,
      });
      fireEvent.transitionEnd(screen.getByTestId("chat-sidebar"), {
        propertyName: "width",
      });
      await waitFor(() =>
        expect(nativeBridge.browserSidebar.update).toHaveBeenCalledWith({
          bounds: {
            height: 600,
            width: 440,
            x: 840,
            y: 40,
          },
          sessionId: expect.stringContaining(`${commaCenterSessionId}::`),
        })
      );
      bounds.mockReturnValue({
        bottom: 640,
        height: 600,
        left: 0,
        right: 1_240,
        toJSON: () => ({}),
        top: 40,
        width: 1_240,
        x: 0,
        y: 40,
      });
      fireEvent.keyDown(
        screen.getByRole("separator", { name: "Resize chat sidebar" }),
        { key: "ArrowLeft" }
      );
      // JSDOM has no layout/ResizeObserver delivery. Signal completion of the
      // actual sidebar width transition instead of relying on effect remounts.
      fireEvent.transitionEnd(screen.getByTestId("chat-sidebar"), {
        propertyName: "width",
      });
      await waitFor(() =>
        expect(nativeBridge.browserSidebar.update).toHaveBeenCalledWith({
          bounds: {
            height: 600,
            width: 456,
            x: 784,
            y: 40,
          },
          sessionId: expect.stringContaining(`${commaCenterSessionId}::`),
        })
      );
      expect(nativeBridge.browserSidebar.open).toHaveBeenCalledOnce();
      expect(nativeBridge.browserSidebar.close).not.toHaveBeenCalled();

      fireEvent.click(screen.getByRole("tab", { name: "Task A" }));
      await waitFor(() =>
        expect(nativeBridge.browserSidebar.update).toHaveBeenCalledWith({
          sessionId: expect.stringContaining(`${commaCenterSessionId}::`),
          visible: false,
        })
      );
      expect(nativeBridge.browserSidebar.close).not.toHaveBeenCalled();

      fireEvent.click(screen.getByRole("tab", { name: "Documentation" }));
      await waitFor(() =>
        expect(nativeBridge.browserSidebar.update).toHaveBeenCalledWith({
          sessionId: expect.stringContaining(`${commaCenterSessionId}::`),
          visible: true,
        })
      );
      expect(nativeBridge.browserSidebar.open).toHaveBeenCalledOnce();
      expect(nativeBridge.browserSidebar.close).not.toHaveBeenCalled();

      const toggle = screen.getByTestId("chat-sidebar-toggle");
      fireEvent.click(toggle);
      await waitFor(() =>
        expect(nativeBridge.browserSidebar.update).toHaveBeenCalledWith({
          sessionId: expect.stringContaining(`${commaCenterSessionId}::`),
          visible: false,
        })
      );
      expect(nativeBridge.browserSidebar.close).not.toHaveBeenCalled();

      fireEvent.click(toggle);
      await waitFor(() =>
        expect(nativeBridge.browserSidebar.update).toHaveBeenCalledWith({
          sessionId: expect.stringContaining(`${commaCenterSessionId}::`),
          visible: true,
        })
      );
      expect(nativeBridge.browserSidebar.open).toHaveBeenCalledOnce();
      expect(nativeBridge.browserSidebar.close).not.toHaveBeenCalled();
    } finally {
      bounds.mockRestore();
      nativeBridge.platform = "web";
    }
  });

  it("keeps the live browser during snapshot decode and cancels a pending decode on unmount", async () => {
    resetBrowserSidebarMocks();
    nativeBridge.platform = "electron";
    nativeBridge.browserSidebar.capture.mockResolvedValueOnce({
      pngImage: new Uint8Array([137, 80, 78, 71]),
      status: "ready",
    });
    const createObjectURL = vi
      .spyOn(URL, "createObjectURL")
      .mockReturnValue("blob:browser-snapshot");
    const revokeObjectURL = vi
      .spyOn(URL, "revokeObjectURL")
      .mockImplementation(() => {});
    const bounds = mockBrowserSidebarBounds();
    const suppressionClaim = "installed-snapshot-unmount";
    const decoded = deferred<void>();
    const decode = vi.fn(() => decoded.promise);
    stubProperty(HTMLImageElement.prototype, "decode", {
      configurable: true,
      value: decode,
    });

    try {
      const rendered = renderSidebarRouter();
      fireEvent.click(await screen.findByRole("button", { name: "Open browser" }));
      await waitFor(() =>
        expect(nativeBridge.browserSidebar.open).toHaveBeenCalledOnce()
      );

      act(() => claimNativeSurfaceSuppression(suppressionClaim));
      expect(isNativeSurfaceHiding()).toBe(true);
      expect(document.documentElement.dataset.nativeSurfaceHiding).toBe("true");
      await waitFor(() => expect(createObjectURL).toHaveBeenCalledOnce());
      expect(
        rendered.container.querySelector(".comma-chat-sidebar-browser-snapshot")
      ).toHaveAttribute("src", "blob:browser-snapshot");

      await waitFor(() => expect(decode).toHaveBeenCalledOnce());
      await advance(100);
      expect(isNativeSurfaceHiding()).toBe(true);
      expect(
        nativeBridge.browserSidebar.update.mock.calls.filter(
          ([input]) => input.visible === false
        )
      ).toHaveLength(0);
      rendered.unmount();
      expect(isNativeSurfaceHiding()).toBe(false);
      expect(document.documentElement.dataset.nativeSurfaceHiding).toBeUndefined();
      await act(async () => undefined);
      const hideCallsAfterUnmount =
        nativeBridge.browserSidebar.update.mock.calls.filter(
          ([input]) => input.visible === false
        ).length;
      await act(async () => {
        decoded.resolve();
        await decoded.promise;
      });
      expect(
        nativeBridge.browserSidebar.update.mock.calls.filter(
          ([input]) => input.visible === false
        )
      ).toHaveLength(hideCallsAfterUnmount);

      expect(revokeObjectURL).toHaveBeenCalledTimes(1);
      expect(revokeObjectURL).toHaveBeenCalledWith("blob:browser-snapshot");
    } finally {
      releaseNativeSurfaceSuppression(suppressionClaim);
      bounds.mockRestore();
      createObjectURL.mockRestore();
      revokeObjectURL.mockRestore();
      resetBrowserSidebarMocks();
    }
  });

  it("keeps overlays gated while the native browser captures and hides, then releases once hidden", async () => {
    resetBrowserSidebarMocks();
    nativeBridge.platform = "electron";
    nativeBridge.browserSidebar.capture.mockResolvedValueOnce({
      pngImage: new Uint8Array([137, 80, 78, 71]),
      status: "ready",
    });
    const createObjectURL = vi
      .spyOn(URL, "createObjectURL")
      .mockReturnValue("blob:browser-snapshot-gate");
    const revokeObjectURL = vi
      .spyOn(URL, "revokeObjectURL")
      .mockImplementation(() => {});
    const bounds = mockBrowserSidebarBounds();
    const suppressionClaim = "overlay-waits-for-hide";
    const decoded = deferred<void>();
    const hideUpdate = deferred<Awaited<ReturnType<BrowserSidebarBridge["update"]>>>();
    const decode = vi.fn(() => decoded.promise);
    stubProperty(HTMLImageElement.prototype, "decode", {
      configurable: true,
      value: decode,
    });

    try {
      const rendered = renderSidebarRouter();
      fireEvent.click(await screen.findByRole("button", { name: "Open browser" }));
      await waitFor(() =>
        expect(nativeBridge.browserSidebar.open).toHaveBeenCalledOnce()
      );
      let hiddenSessionId = "";
      nativeBridge.browserSidebar.update.mockImplementation(async (input) => {
        if (input.visible === false) {
          hiddenSessionId = input.sessionId;
          return hideUpdate.promise;
        }
        return browserSidebarState(input.sessionId, {
          visible: input.visible ?? true,
        });
      });

      act(() => claimNativeSurfaceSuppression(suppressionClaim));
      expect(isNativeSurfaceHiding()).toBe(true);
      expect(document.documentElement.dataset.nativeSurfaceHiding).toBe("true");

      await waitFor(() => expect(decode).toHaveBeenCalledOnce());
      await act(async () => {
        decoded.resolve();
        await decoded.promise;
      });
      await advance(50);

      await waitFor(() => expect(hiddenSessionId).not.toBe(""));
      // Still gated until Main confirms the native view is hidden.
      expect(isNativeSurfaceHiding()).toBe(true);

      await act(async () => {
        hideUpdate.resolve(browserSidebarState(hiddenSessionId, { visible: false }));
        await hideUpdate.promise;
      });

      expect(isNativeSurfaceHiding()).toBe(false);
      expect(document.documentElement.dataset.nativeSurfaceHiding).toBeUndefined();
      rendered.unmount();
    } finally {
      releaseNativeSurfaceSuppression(suppressionClaim);
      bounds.mockRestore();
      createObjectURL.mockRestore();
      revokeObjectURL.mockRestore();
      resetBrowserSidebarMocks();
    }
  });

  it("opens a page hidden behind a full-window overlay and shows it once the overlay leaves", async () => {
    resetBrowserSidebarMocks();
    nativeBridge.platform = "electron";
    const bounds = mockBrowserSidebarBounds();
    const suppressionClaim = "overlay-before-open";

    try {
      renderSidebarRouter();
      act(() => claimNativeSurfaceSuppression(suppressionClaim));
      fireEvent.click(await screen.findByRole("button", { name: "Open browser" }));
      // An agent's open-tab waits for this page to load, so it opens while the
      // overlay is up, without painting over it.
      await waitFor(() =>
        expect(nativeBridge.browserSidebar.open).toHaveBeenCalledWith(
          expect.objectContaining({ visible: false })
        )
      );

      act(() => releaseNativeSurfaceSuppression(suppressionClaim));
      await waitFor(() =>
        expect(nativeBridge.browserSidebar.update).toHaveBeenCalledWith(
          expect.objectContaining({ visible: true })
        )
      );
    } finally {
      releaseNativeSurfaceSuppression(suppressionClaim);
      bounds.mockRestore();
      resetBrowserSidebarMocks();
    }
  });

  it("shows a page that opened hidden when the overlay leaves before the open returns", async () => {
    resetBrowserSidebarMocks();
    nativeBridge.platform = "electron";
    const bounds = mockBrowserSidebarBounds();
    const suppressionClaim = "overlay-during-open";
    const open = deferred<Awaited<ReturnType<BrowserSidebarBridge["open"]>>>();
    let openedSessionId = "";
    let openedUrl = "";
    nativeBridge.browserSidebar.open.mockImplementationOnce(async (input) => {
      openedSessionId = input.sessionId;
      openedUrl = input.url;
      return open.promise;
    });

    try {
      renderSidebarRouter();
      act(() => claimNativeSurfaceSuppression(suppressionClaim));
      fireEvent.click(await screen.findByRole("button", { name: "Open browser" }));
      await waitFor(() =>
        expect(nativeBridge.browserSidebar.open).toHaveBeenCalledWith(
          expect.objectContaining({ visible: false })
        )
      );

      act(() => releaseNativeSurfaceSuppression(suppressionClaim));
      await act(async () => {
        open.resolve({
          ...browserSidebarState(openedSessionId),
          canGoBack: false,
          canGoForward: false,
          loading: false,
          url: openedUrl,
        });
        await open.promise;
      });

      await waitFor(() =>
        expect(nativeBridge.browserSidebar.update).toHaveBeenCalledWith(
          expect.objectContaining({ sessionId: openedSessionId, visible: true })
        )
      );
    } finally {
      releaseNativeSurfaceSuppression(suppressionClaim);
      bounds.mockRestore();
      resetBrowserSidebarMocks();
    }
  });

  it("ignores a browser suppression capture that resolves after viewport unmount", async () => {
    resetBrowserSidebarMocks();
    nativeBridge.platform = "electron";
    const capture = deferred<Awaited<ReturnType<BrowserSidebarBridge["capture"]>>>();
    nativeBridge.browserSidebar.capture.mockReturnValueOnce(capture.promise);
    const createObjectURL = vi
      .spyOn(URL, "createObjectURL")
      .mockReturnValue("blob:late-browser-snapshot");
    const revokeObjectURL = vi
      .spyOn(URL, "revokeObjectURL")
      .mockImplementation(() => {});
    const bounds = mockBrowserSidebarBounds();
    const suppressionClaim = "pending-snapshot-unmount";

    try {
      const rendered = renderSidebarRouter();
      fireEvent.click(await screen.findByRole("button", { name: "Open browser" }));
      await waitFor(() =>
        expect(nativeBridge.browserSidebar.open).toHaveBeenCalledOnce()
      );

      act(() => claimNativeSurfaceSuppression(suppressionClaim));
      await waitFor(() =>
        expect(nativeBridge.browserSidebar.capture).toHaveBeenCalledOnce()
      );

      rendered.unmount();
      await act(async () => undefined);
      const hideCallsAfterUnmount =
        nativeBridge.browserSidebar.update.mock.calls.filter(
          ([input]) => input.visible === false
        ).length;

      await act(async () => {
        capture.resolve({
          pngImage: new Uint8Array([137, 80, 78, 71]),
          status: "ready",
        });
        await capture.promise;
        await vi.advanceTimersByTimeAsync(60);
      });

      expect(createObjectURL).not.toHaveBeenCalled();
      expect(revokeObjectURL).not.toHaveBeenCalled();
      expect(
        nativeBridge.browserSidebar.update.mock.calls.filter(
          ([input]) => input.visible === false
        )
      ).toHaveLength(hideCallsAfterUnmount);
    } finally {
      releaseNativeSurfaceSuppression(suppressionClaim);
      bounds.mockRestore();
      createObjectURL.mockRestore();
      revokeObjectURL.mockRestore();
      resetBrowserSidebarMocks();
    }
  });

  it("holds the toast stack clear of the native view while it is showing", async () => {
    // The native view composites above the renderer, so the toast stack has to
    // move rather than layer over it. The claim is the distance from the
    // window's right edge to the view's left edge, and it is surrendered the
    // moment another surface takes the sidebar or the sidebar closes.
    nativeBridge.platform = "electron";
    nativeBridge.browserSidebar.open.mockClear();
    const bounds = vi
      .spyOn(HTMLElement.prototype, "getBoundingClientRect")
      .mockReturnValue({
        bottom: 640,
        height: 600,
        left: 572,
        right: 1_012,
        toJSON: () => ({}),
        top: 40,
        width: 440,
        x: 572,
        y: 40,
      });
    const unregisterReader = registerToastObstructionTarget(document.body);
    try {
      renderSidebarRouter();
      fireEvent.click(await screen.findByRole("button", { name: "Open browser" }));
      await waitFor(() =>
        expect(nativeBridge.browserSidebar.open).toHaveBeenCalledOnce()
      );
      await waitFor(() =>
        expect(toastObstruction()).toBe(`${window.innerWidth - 572}px`)
      );

      // Another surface takes the sidebar: the native claim goes, and the
      // stack falls back to clearing the sidebar's own (mocked, 440px) box —
      // the corner belongs to the content column while the panel is open.
      fireEvent.click(screen.getByRole("tab", { name: "Task A" }));
      await waitFor(() => expect(toastObstruction()).toBe("440px"));

      fireEvent.click(screen.getByRole("tab", { name: "Documentation" }));
      await waitFor(() =>
        expect(toastObstruction()).toBe(`${window.innerWidth - 572}px`)
      );

      // Closing the sidebar surrenders both claims. jsdom never animates the
      // aside's width down, so let the rect mock go before the close: the
      // sidebar then measures 0 and releases, as it does after the real exit.
      bounds.mockRestore();
      fireEvent.click(screen.getByTestId("chat-sidebar-toggle"));
      await waitFor(() => expect(toastObstruction()).toBe("0px"));
    } finally {
      unregisterReader();
      bounds.mockRestore();
      nativeBridge.platform = "web";
    }
  });

  it("caps oversized native bounds and does not reveal the browser after close", async () => {
    nativeBridge.platform = "electron";
    nativeBridge.browserSidebar.open.mockClear();
    nativeBridge.browserSidebar.update.mockClear();
    const openedState = {
      active: true,
      available: true,
      canGoBack: false,
      canGoForward: false,
      loading: false,
      sessionId: `${commaCenterSessionId}::open-page`,
      url: "https://example.com/docs",
      visible: true,
    };
    let resolveOpen: ((state: typeof openedState) => void) | undefined;
    const pendingOpen = new Promise<typeof openedState>((resolve) => {
      resolveOpen = resolve;
    });
    nativeBridge.browserSidebar.open.mockImplementationOnce(async () => pendingOpen);
    const bounds = vi
      .spyOn(HTMLElement.prototype, "getBoundingClientRect")
      .mockReturnValue({
        bottom: 640,
        height: 600,
        left: 0,
        right: 1_240,
        toJSON: () => ({}),
        top: 40,
        width: 1_240,
        x: 0,
        y: 40,
      });

    try {
      renderSidebarRouter();
      fireEvent.click(await screen.findByRole("button", { name: "Open browser" }));
      await waitFor(() =>
        expect(nativeBridge.browserSidebar.open).toHaveBeenCalledOnce()
      );
      expect(nativeBridge.browserSidebar.open).toHaveBeenCalledWith({
        bounds: {
          height: 600,
          width: 440,
          x: 800,
          y: 40,
        },
        closeBeforeOpenSessionIds: [],
        navigationRevision: 1,
        sessionId: expect.stringContaining(`${commaCenterSessionId}::`),
        tabId: expect.any(String),
        url: "https://example.com/docs",
        visible: true,
      });

      fireEvent.click(screen.getByTestId("chat-sidebar-toggle"));
      await act(async () => {
        resolveOpen?.(openedState);
        await pendingOpen;
      });

      await waitFor(() =>
        expect(nativeBridge.browserSidebar.update).toHaveBeenCalledWith({
          sessionId: expect.stringContaining(`${commaCenterSessionId}::`),
          visible: false,
        })
      );
      expect(
        nativeBridge.browserSidebar.update.mock.calls.some(
          ([input]) => "bounds" in input && input.visible === true
        )
      ).toBe(false);
    } finally {
      bounds.mockRestore();
      nativeBridge.platform = "web";
    }
  });

  it("gates the whiteboard button, tab, and panel behind whiteboardEnabled", async () => {
    const taskHost: ChatSidebarHost = {
      conversationId: "task-wb-flag",
      groupId: "grp_test",
      workspaceId: "workspace-1",
    };
    let toggleFlag!: (enabled: boolean) => void;
    let sidebarApi!: ReturnType<typeof useChatSidebar>;

    function WhiteboardFlagHarness() {
      const { update } = useCommaClientSettings();
      sidebarApi = useChatSidebar();
      toggleFlag = (enabled) => {
        void update({ whiteboardEnabled: enabled });
      };
      useRegisterChatSidebarHost(taskHost);
      return <ChatSidebar />;
    }

    const rootRoute = createRootRoute({ component: WhiteboardFlagHarness });
    const router = createRouter({
      history: createMemoryHistory({ initialEntries: ["/"] }),
      routeTree: rootRoute,
    });

    render(
      <CommaWebClientSettingsProvider>
        <CommaAppShortcutsProvider>
          <ChatSidebarProvider>
            <DraftSelectionsProvider>
              <RouterProvider router={router} />
            </DraftSelectionsProvider>
          </ChatSidebarProvider>
        </CommaAppShortcutsProvider>
      </CommaWebClientSettingsProvider>
    );

    await waitFor(() => expect(sidebarApi).toBeDefined());
    act(() => {
      sidebarApi.openBrowser(taskHost, { url: "https://example.com/docs" });
    });

    // Default (whiteboardEnabled: false): header button is hidden.
    await screen.findByTestId("chat-sidebar");
    expect(
      screen.queryByTestId("chat-sidebar-open-whiteboard")
    ).not.toBeInTheDocument();

    // Even if a whiteboard page is opened directly in context, no tab or panel renders while off.
    act(() => {
      sidebarApi.openWhiteboard(taskHost, {
        boardId: "wb_hidden",
        title: "Hidden Board",
        ...taskHost,
      });
    });
    expect(
      screen.queryByTestId("mock-whiteboard-panel-wb_hidden")
    ).not.toBeInTheDocument();
    expect(screen.queryByRole("tab", { name: "Hidden Board" })).not.toBeInTheDocument();

    // Turning whiteboardEnabled on reveals the whiteboard tab/panel (no redundant header button).
    act(() => toggleFlag(true));
    expect(await screen.findByTestId("mock-whiteboard-panel-wb_hidden")).toBeVisible();
    expect(screen.getByRole("tab", { name: "Hidden Board" })).toBeVisible();
    expect(
      screen.queryByTestId("chat-sidebar-open-whiteboard")
    ).not.toBeInTheDocument();

    // Turning whiteboardEnabled off hides both again gracefully.
    act(() => toggleFlag(false));
    await waitFor(() => {
      expect(
        screen.queryByTestId("mock-whiteboard-panel-wb_hidden")
      ).not.toBeInTheDocument();
      expect(
        screen.queryByRole("tab", { name: "Hidden Board" })
      ).not.toBeInTheDocument();
    });
  });
});

function SidebarRegistryHarness() {
  const [host, setHost] = useState(commaCenterHost);
  const sidebar = useChatSidebar();
  useRegisterChatSidebarHost(host, {
    commaCenter: host.conversationId === commaCenterHost.conversationId,
  });

  return (
    <div>
      <output data-testid="active-host">
        {sidebar.activeHost?.conversationId ?? "none"}
      </output>
      <output data-testid="active-sidebar-chat">
        {activeSidebarChat(sidebar.activeSession)?.conversationId ?? "none"}
      </output>
      <output data-testid="active-sidebar-tab">
        {sidebar.activeSession?.activeSurface ?? "none"}
      </output>
      <output data-testid="active-browser-url">
        {sidebar.activeSession?.browserPages.find(
          (page) => page.id === sidebar.activeSession?.activeBrowserPageId
        )?.url ??
          sidebar.activeSession?.browserPages[0]?.url ??
          "none"}
      </output>
      <output data-testid="active-browser-id">
        {sidebar.activeSession?.activeBrowserPageId ?? "none"}
      </output>
      <output data-testid="comma-lineage">
        {String(sidebar.canOpenChildChat(commaCenterHost))}
      </output>
      <output data-testid="task-a-lineage">
        {String(sidebar.canOpenChildChat(taskA))}
      </output>
      <output data-testid="task-b-lineage">
        {String(sidebar.canOpenChildChat(taskB))}
      </output>
      <output data-testid="unrelated-lineage">
        {String(sidebar.canOpenChildChat(unrelatedHost))}
      </output>
      <button onClick={() => sidebar.openChat(commaCenterHost, taskA)} type="button">
        Open task A
      </button>
      <button
        onClick={() =>
          sidebar.openBrowser(commaCenterHost, {
            title: "Documentation",
            url: "https://example.com/docs",
          })
        }
        type="button"
      >
        Open browser
      </button>
      <button onClick={() => sidebar.selectChat(commaCenterHost)} type="button">
        Select Chat tab
      </button>
      <button
        onClick={() => {
          sidebar.openChat(taskA, taskB);
          setHost(taskA);
        }}
        type="button"
      >
        Promote A and open task B
      </button>
      <button onClick={() => setHost(commaCenterHost)} type="button">
        Return to Comma assistant
      </button>
      <button onClick={() => setHost(taskA)} type="button">
        Return to task A
      </button>
    </div>
  );
}

function SidebarEvictionHarness() {
  const [opened, setOpened] = useState(0);
  const [inspectedHostIndex, setInspectedHostIndex] = useState(0);
  const sidebar = useChatSidebar();
  const inspectedHost = browserEvictionHost(inspectedHostIndex);
  useRegisterChatSidebarHost(inspectedHost);
  const inspectedPage = sidebar.activeSession?.browserPages[0];

  return (
    <div>
      <output data-testid="opened-browser-hosts">{opened}</output>
      <output data-testid="inspected-browser-host">
        {sidebar.activeHost?.conversationId ?? "none"}
      </output>
      <output data-testid="inspected-browser-status">
        {sidebar.activeSession ? "retained" : "missing"}
      </output>
      <output data-testid="inspected-browser-title">
        {inspectedPage?.title ?? "none"}
      </output>
      <output data-testid="inspected-browser-fence">
        {inspectedPage?.closeBeforeOpenSessionIds?.join(",") ?? "none"}
      </output>
      <button
        onClick={() => {
          const host = browserEvictionHost(opened);
          sidebar.openBrowser(host, {
            url: `https://example.com/${opened}`,
          });
          setOpened((current) => current + 1);
        }}
        type="button"
      >
        Open next browser host
      </button>
      <button
        onClick={() => {
          if (!inspectedPage) return;
          sidebar.updateBrowserPage(browserEvictionHost(0), inspectedPage.id, {
            title: "Touched oldest",
          });
        }}
        type="button"
      >
        Touch oldest host
      </button>
      <button onClick={() => setInspectedHostIndex(1)} type="button">
        Inspect next-oldest host
      </button>
      <button onClick={() => setInspectedHostIndex(0)} type="button">
        Inspect oldest host
      </button>
      <button
        onClick={() => setInspectedHostIndex(maxBrowserSidebarSessionsPerOwner)}
        type="button"
      >
        Inspect newest host
      </button>
    </div>
  );
}

function browserEvictionHost(index: number): ChatSidebarHost {
  return {
    conversationId: `browser-host-${index}`,
    groupId: "grp_test",
    workspaceId: "workspace-1",
  };
}

function SidebarPageEvictionHarness() {
  const [opened, setOpened] = useState(0);
  const sidebar = useChatSidebar();
  useRegisterChatSidebarHost(pageEvictionHost);
  const pages = sidebar.activeSession?.browserPages ?? [];
  const activePage = pages.find(
    (page) => page.id === sidebar.activeSession?.activeBrowserPageId
  );
  const firstUrlPage = pages.find((page) => Boolean(page.url));

  return (
    <div>
      <output data-testid="opened-browser-pages">{opened}</output>
      <output data-testid="browser-page-count">{pages.length}</output>
      <output data-testid="first-browser-page-id">{pages[0]?.id ?? "none"}</output>
      <output data-testid="first-url-page-id">{firstUrlPage?.id ?? "none"}</output>
      <output data-testid="active-browser-page-id">{activePage?.id ?? "none"}</output>
      <output data-testid="active-browser-page-url">{activePage?.url ?? "none"}</output>
      <button onClick={() => sidebar.addBrowserTab(pageEvictionHost)} type="button">
        Add blank browser page
      </button>
      <button
        onClick={() => {
          const firstPage = pages[0];
          if (firstPage) sidebar.selectBrowserPage(pageEvictionHost, firstPage.id);
        }}
        type="button"
      >
        Select first browser page
      </button>
      <button
        onClick={() => {
          if (activePage) {
            sidebar.updateBrowserPage(pageEvictionHost, activePage.id, {
              url: "https://example.com/active",
            });
          }
        }}
        type="button"
      >
        Fill active browser page
      </button>
      <button
        onClick={() => {
          sidebar.openBrowser(pageEvictionHost, {
            url: `https://example.com/${opened}`,
          });
          setOpened((current) => current + 1);
        }}
        type="button"
      >
        Open next browser page
      </button>
    </div>
  );
}

function CapacityFenceHarness() {
  const [host, setHost] = useState(protectedCapacityHost);
  const [opened, setOpened] = useState(0);
  const [otherHosts, setOtherHosts] = useState(0);
  const sidebar = useChatSidebar();
  useRegisterChatSidebarHost(host);
  const pages = sidebar.activeSession?.browserPages ?? [];
  const activePage = pages.find(
    (page) => page.id === sidebar.activeSession?.activeBrowserPageId
  );

  return (
    <main>
      <output data-testid="capacity-active-host">
        {sidebar.activeHost?.conversationId ?? "none"}
      </output>
      <output data-testid="capacity-page-count">{pages.length}</output>
      <button
        onClick={() =>
          sidebar.openBrowser(protectedCapacityHost, {
            url: "https://example.com/protected",
          })
        }
        type="button"
      >
        Open protected browser page
      </button>
      <button onClick={() => setHost(admittingCapacityHost)} type="button">
        Show admitting browser host
      </button>
      <button
        onClick={() => {
          sidebar.openBrowser(otherCapacityHost(otherHosts), {
            url: `https://example.com/other-${otherHosts}`,
          });
          setOtherHosts((current) => current + 1);
        }}
        type="button"
      >
        Open a page in the next other host
      </button>
      <button
        onClick={() => {
          sidebar.openBrowser(admittingCapacityHost, {
            url: `https://example.com/admitting-${opened}`,
          });
          setOpened((current) => current + 1);
        }}
        type="button"
      >
        Open next admitting browser page
      </button>
      <button
        onClick={() => sidebar.addBrowserTab(admittingCapacityHost)}
        type="button"
      >
        Add admitting blank page
      </button>
      <button
        onClick={() => {
          if (!activePage) return;
          sidebar.updateBrowserPage(admittingCapacityHost, activePage.id, {
            url: "https://example.com/admitted",
          });
        }}
        type="button"
      >
        Fill admitting blank page
      </button>
    </main>
  );
}

function SidebarLayout() {
  return (
    <>
      <Outlet />
      <ChatSidebarToggle />
      <ChatSidebar />
      <StagedSelections />
    </>
  );
}

/** What the page answers as an element is picked, with what the person wrote about it. */
const picked = (id: string, userMessage: string) => ({
  element: {
    attributes: { "aria-label": "Save", role: "button" },
    outerHTML: '<button aria-label="Save">Save</button>',
    rect: { height: 32, width: 80, x: 20, y: 40 },
    selector: "main > button",
    tagName: "button",
    text: "Save",
  },
  inspectionId: id,
  page: { title: "Example", url: "https://example.com/docs" },
  status: "selected" as const,
  userMessage,
});

/** What the sidebar staged for the Comma Center chat's next message: each pick's id and note. */
function StagedSelections() {
  const { items } = useConversationDraftSelections(commaCenterHost.conversationId);
  return (
    <output data-testid="staged-selections">
      {items
        .map(({ about, note }) =>
          about.kind === "element" ? `${about.inspectionId}: ${note}` : note
        )
        .join(" | ")}
    </output>
  );
}

function CommaCenterRoute() {
  const {
    activeSession,
    openBrowser,
    openChat,
    openDrivePreview,
    openFilePreview,
    updateBrowserPage,
  } = useChatSidebar();
  useRegisterChatSidebarHost(commaCenterHost, { commaCenter: true });
  const activeBrowserPage = activeSession?.browserPages.find(
    (page) => page.id === activeSession.activeBrowserPageId
  );

  useEffect(() => {
    openChat(commaCenterHost, taskA);
  }, [openChat]);

  return (
    <main data-testid="main-conversation">
      comma-center
      <button
        onClick={() =>
          openBrowser(commaCenterHost, {
            title: "Documentation",
            url: "https://example.com/docs",
          })
        }
        type="button"
      >
        Open browser
      </button>
      <button
        onClick={() =>
          openBrowser(commaCenterHost, {
            title: "Next documentation",
            url: "https://example.com/next",
          })
        }
        type="button"
      >
        Open next browser
      </button>
      <button
        onClick={() =>
          openFilePreview(commaCenterHost, {
            attachmentIndex: 0,
            conversationId: "comma-center",
            fileName: "report.pdf",
            groupId: "grp_test",
            messageId: "message-1",
            mimeType: "application/pdf",
          })
        }
        type="button"
      >
        Open file preview
      </button>
      <button
        onClick={() =>
          openDrivePreview(commaCenterHost, { id: "drive-1", name: "notes.md" })
        }
        type="button"
      >
        Open Drive preview
      </button>
      <button
        onClick={() => {
          if (!activeBrowserPage) return;
          updateBrowserPage(commaCenterHost, activeBrowserPage.id, {
            url: "https://example.com/two",
          });
        }}
        type="button"
      >
        Navigate browser to two
      </button>
      <button
        onClick={() => {
          if (!activeBrowserPage) return;
          updateBrowserPage(commaCenterHost, activeBrowserPage.id, {
            url: "https://example.com/three",
          });
        }}
        type="button"
      >
        Navigate browser to three
      </button>
    </main>
  );
}

function TaskRoute() {
  const params = useParams({ strict: false });
  const host = {
    conversationId: params.conversationId ?? "",
    groupId: "grp_test",
    workspaceId: params.workspaceId ?? "",
  };
  useRegisterChatSidebarHost(host);

  return <main data-testid="main-conversation">{host.conversationId}</main>;
}

function browserSidebarState(
  sessionId: string,
  patch: Partial<BrowserSidebarState> = {}
): BrowserSidebarState {
  return {
    active: true,
    available: true,
    sessionId,
    visible: true,
    ...patch,
  };
}

function deferred<T>() {
  let resolve!: (value: T | PromiseLike<T>) => void;
  const promise = new Promise<T>((promiseResolve) => {
    resolve = promiseResolve;
  });
  return { promise, resolve };
}

function mockBrowserSidebarBounds() {
  return vi.spyOn(HTMLElement.prototype, "getBoundingClientRect").mockReturnValue({
    bottom: 640,
    height: 600,
    left: 0,
    right: 1_240,
    toJSON: () => ({}),
    top: 40,
    width: 1_240,
    x: 0,
    y: 40,
  });
}

function resetBrowserSidebarMocks() {
  nativeBridge.browserSidebar.capture.mockReset();
  nativeBridge.browserSidebar.capture.mockImplementation(async () => ({
    status: "unavailable",
  }));
  nativeBridge.browserSidebar.onChanged.mockReset();
  nativeBridge.browserSidebar.onChanged.mockImplementation(() => () => undefined);
  nativeBridge.browserSidebar.onOpenTabRequested.mockReset();
  nativeBridge.browserSidebar.onOpenTabRequested.mockImplementation(
    () => () => undefined
  );
  nativeBridge.browserSidebar.onCloseTabRequested.mockReset();
  nativeBridge.browserSidebar.onCloseTabRequested.mockImplementation(
    () => () => undefined
  );
  nativeBridge.browserSidebar.open.mockReset();
  nativeBridge.browserSidebar.open.mockImplementation(async ({ sessionId, url }) => ({
    ...browserSidebarState(sessionId),
    canGoBack: false,
    canGoForward: false,
    loading: false,
    url,
  }));
  nativeBridge.browserSidebar.showPermissions.mockReset();
  nativeBridge.browserSidebar.inspect.mockReset();
  nativeBridge.browserSidebar.inspect.mockImplementation(async () => ({
    status: "cancelled",
  }));
  nativeBridge.browserSidebar.setAgentControl.mockReset();
  nativeBridge.browserSidebar.setAgentControl.mockImplementation(
    async ({ action, sessionId }) =>
      browserSidebarState(sessionId, {
        agentControl: action === "take" ? "human" : undefined,
      })
  );
  nativeBridge.browserSidebar.update.mockReset();
  nativeBridge.browserSidebar.update.mockImplementation(async (input) =>
    browserSidebarState(input.sessionId)
  );
  sendMessage.mockClear();
  nativeBridge.platform = "web";
}

/** A page's host (People) with a Task open beside it, in a Workspace of its own. */
function PeoplePageRoute() {
  const { getSessionForHost, openChat } = useChatSidebar();
  const host = peopleSidebarHost("ws_people");
  useRegisterChatSidebarHost(host);
  useEffect(() => {
    openChat(peopleSidebarHost("ws_people"), {
      conversationId: "task-people",
      groupId: "grp_task",
      kind: "agent_task",
      title: "People task",
      workspaceId: "ws_task",
    });
  }, [openChat]);
  const previews = getSessionForHost?.(host)?.stillfailPreviews ?? [];
  return (
    <output data-testid="people-preview-workspaces">
      {previews.map((preview) => preview.workspaceId).join(",")}
    </output>
  );
}

function renderSidebarRouter({ strictMode = false } = {}) {
  const rootRoute = createRootRoute({ component: SidebarLayout });
  const peopleRoute = createRoute({
    component: PeoplePageRoute,
    getParentRoute: () => rootRoute,
    path: "/people",
  });
  const commaCenterRoute = createRoute({
    component: CommaCenterRoute,
    getParentRoute: () => rootRoute,
    path: "/",
  });
  const taskRoute = createRoute({
    component: TaskRoute,
    getParentRoute: () => rootRoute,
    path: "/tasks/$workspaceId/$groupId/$conversationId",
  });
  const unsupportedRoute = createRoute({
    component: () => <main>Unsupported route</main>,
    getParentRoute: () => rootRoute,
    path: "/plugins",
  });
  const router = createRouter({
    history: createMemoryHistory({ initialEntries: ["/"] }),
    routeTree: rootRoute.addChildren([
      commaCenterRoute,
      taskRoute,
      unsupportedRoute,
      peopleRoute,
    ]),
  });

  const app = (
    <CommaWebClientSettingsProvider>
      <CommaAppShortcutsProvider>
        <ChatSidebarProvider>
          <DraftSelectionsProvider>
            <RouterProvider router={router} />
          </DraftSelectionsProvider>
        </ChatSidebarProvider>
      </CommaAppShortcutsProvider>
    </CommaWebClientSettingsProvider>
  );

  return {
    ...render(strictMode ? <StrictMode>{app}</StrictMode> : app),
    router,
  };
}

function renderCapacityFenceRouter() {
  const rootRoute = createRootRoute({ component: SidebarLayout });
  const capacityRoute = createRoute({
    component: CapacityFenceHarness,
    getParentRoute: () => rootRoute,
    path: "/",
  });
  const router = createRouter({
    history: createMemoryHistory({ initialEntries: ["/"] }),
    routeTree: rootRoute.addChildren([capacityRoute]),
  });

  return render(
    <CommaWebClientSettingsProvider>
      <CommaAppShortcutsProvider>
        <ChatSidebarProvider>
          <DraftSelectionsProvider>
            <RouterProvider router={router} />
          </DraftSelectionsProvider>
        </ChatSidebarProvider>
      </CommaAppShortcutsProvider>
    </CommaWebClientSettingsProvider>
  );
}

function escapeRegExp(value: string) {
  return value.replace(/[.*+?^${}()|[\]\\]/gu, "\\$&");
}

it.each(["en", "zh-CN"] as const)(
  "offers external navigation on web in %s",
  async (locale) => {
    initializeCommaI18n([locale]);
    onTestFinished(() => {
      initializeCommaI18n(["en"]);
    });
    const zh = locale === "zh-CN";
    resetBrowserSidebarMocks();
    nativeBridge.platform = "web";
    const { router } = renderSidebarRouter();
    await act(() => router.navigate({ to: "/plugins" }));
    fireEvent.click(await screen.findByTestId("chat-sidebar-toggle"));
    fireEvent.change(screen.getByRole("textbox", { name: zh ? "网址" : "Address" }), {
      target: { value: "https://example.com/first" },
    });
    fireEvent.submit(
      screen.getByRole("form", { name: zh ? "浏览器导航" : "Browser navigation" })
    );
    expect(
      await screen.findByRole("link", {
        name: zh ? "在浏览器中打开" : "Open in browser",
      })
    ).toHaveAttribute("href", "https://example.com/first");
  }
);

it.each(["en", "zh-CN"] as const)(
  "names the mail panel while loading, on failure and after the subject arrives in %s",
  async (locale) => {
    onTestFinished(() => {
      initializeCommaI18n(["en"]);
    });
    initializeCommaI18n([locale]);
    resetBrowserSidebarMocks();
    const zh = locale === "zh-CN";
    const name = zh ? "邮件" : "Mail";
    const core = createScriptedCore({
      values: (topic) =>
        topic.topic === "linkPreview" ? { status: "loading" } : undefined,
    });
    let sidebar!: ReturnType<typeof useChatSidebar>;
    function MailHost() {
      sidebar = useChatSidebar();
      useRegisterChatSidebarHost(commaCenterHost);
      return <ChatSidebar />;
    }
    const router = createRouter({
      history: createMemoryHistory({ initialEntries: ["/"] }),
      routeTree: createRootRoute({ component: MailHost }),
    });
    render(
      core.wrap(
        <CommaWebClientSettingsProvider>
          <CommaAppShortcutsProvider>
            <ChatSidebarProvider>
              <DraftSelectionsProvider>
                <RouterProvider router={router} />
              </DraftSelectionsProvider>
            </ChatSidebarProvider>
          </CommaAppShortcutsProvider>
        </CommaWebClientSettingsProvider>
      )
    );
    await waitFor(() => expect(sidebar).toBeDefined());
    const href = "https://mail.google.com/mail/u/0/#inbox/example";
    const preview = { id: href, href, workspaceId: commaCenterHost.workspaceId };
    act(() => sidebar.openMailPreview(commaCenterHost, preview));
    expect(await screen.findByRole("status", { name: "Gmail" })).toHaveAttribute(
      "aria-busy",
      "true"
    );
    expect(screen.getByRole("tabpanel", { name })).toBeVisible();
    act(() => core.emit("linkPreview", { status: "missing" }));
    expect(
      await screen.findByText(
        zh ? "暂时无法加载这封邮件，重试。" : "Couldn’t load this email. Try again."
      )
    ).toBeVisible();
    expect(screen.getByRole("tabpanel", { name })).toBeVisible();
    act(() => sidebar.openMailPreview(commaCenterHost, { ...preview, title: "   " }));
    expect(screen.getByRole("tabpanel", { name })).toBeVisible();
    const title = "Design review · 第三稿";
    act(() =>
      core.emit("linkPreview", {
        status: "ready",
        preview: { kind: "gmail_message", href, title, sender: null, excerpt: "Notes" },
      })
    );
    expect(await screen.findByRole("tabpanel", { name: title })).toBeVisible();
    expect(screen.getByRole("heading", { name: title })).toBeVisible();
  }
);

it("keeps blank New Tab empty without subscribing to ASC, renders sign-in/ready/disabled states, and unsubscribes on uninstall", async () => {
  resetBrowserSidebarMocks();
  const ws = "ws-asc-blank";
  const workspaceHost: ChatSidebarHost = {
    conversationId: "conv-asc-blank",
    groupId: "group-asc-blank",
    workspaceId: ws,
  };
  let pluginsActive = 0;
  let ascStatusActive = 0;
  let ascSummaryActive = 0;
  let ascViewActive = 0;
  let pluginsSubscribedTotal = 0;
  let ascStatusSubscribedTotal = 0;
  let ascViewSubscribedTotal = 0;
  let ascRefreshCalls = 0;
  const ascPluginRow = {
    id: "app-store-connect",
    name: "App Store Connect",
    brand: "app-store-connect",
    category: "Developer",
    summary: "App Store Connect",
    installed: true,
    locked: false,
    activity: "idle" as const,
    mcps: [],
    skills: [],
  };
  const pluginsInstalled = {
    status: "ready",
    workspace: ws,
    installed: ["app-store-connect"],
    plugins: [ascPluginRow],
    categories: [],
  } satisfies PluginsValue;
  let initialPluginsValue: PluginsValue | undefined = pluginsInstalled;
  const ascDisconnected = {
    status: "ready",
    data: {
      plugin_enabled: true,
      connected: false,
      needs_reauthorization: false,
      has_vendor_number: false,
      default_app_id: null,
      default_app_name: null,
      default_bundle_id: null,
      apps: [],
    },
  };
  const ascConnected = {
    status: "ready",
    data: {
      plugin_enabled: true,
      connected: true,
      needs_reauthorization: false,
      has_vendor_number: true,
      default_app_id: "app-1",
      default_app_name: "Orchard",
      default_bundle_id: "org.example.orchard",
      apps: [{ id: "app-1", name: "Orchard", bundle_id: "org.example.orchard" }],
    },
  };
  const ascSummaryReady = {
    status: "ready",
    reading: false,
    data: {
      app_id: "app-1",
      cached: false,
      items: [
        { view: "xcode-cloud", text: "Latest build failed", tone: "attention" },
        { view: "testflight", text: "Latest #23, 3 active", tone: "neutral" },
      ],
    },
  };
  const core = createScriptedCore({
    values: (topic) => {
      if (topic.topic === "plugins") return initialPluginsValue;
      if (topic.topic === "ascStatus") return ascDisconnected;
      if (topic.topic === "ascSummary") return ascSummaryReady;
      if (topic.topic === "ascView") return { status: "loading" };
      return undefined;
    },
    calls: (name) => {
      if (name === "asc.refresh") ascRefreshCalls += 1;
      return null;
    },
    onSubscribe: (topic) => {
      if (topic.topic === "plugins") {
        pluginsActive += 1;
        pluginsSubscribedTotal += 1;
      } else if (topic.topic === "ascStatus") {
        ascStatusActive += 1;
        ascStatusSubscribedTotal += 1;
      } else if (topic.topic === "ascSummary") {
        ascSummaryActive += 1;
      } else if (topic.topic === "ascView") {
        ascViewActive += 1;
        ascViewSubscribedTotal += 1;
      }
    },
    onUnsubscribe: (topic) => {
      if (topic.topic === "plugins") pluginsActive -= 1;
      else if (topic.topic === "ascStatus") ascStatusActive -= 1;
      else if (topic.topic === "ascSummary") ascSummaryActive -= 1;
      else if (topic.topic === "ascView") ascViewActive -= 1;
    },
  });
  let sidebar!: ReturnType<typeof useChatSidebar>;
  function AscHost() {
    sidebar = useChatSidebar();
    useRegisterChatSidebarHost(workspaceHost);
    return <ChatSidebar />;
  }
  const router = createRouter({
    history: createMemoryHistory({ initialEntries: ["/"] }),
    routeTree: createRootRoute({ component: AscHost }),
  });
  render(
    core.wrap(
      <CommaWebClientSettingsProvider>
        <CommaAppShortcutsProvider>
          <ChatSidebarProvider>
            <DraftSelectionsProvider>
              <RouterProvider router={router} />
            </DraftSelectionsProvider>
          </ChatSidebarProvider>
        </CommaAppShortcutsProvider>
      </CommaWebClientSettingsProvider>
    )
  );
  await waitFor(() => expect(sidebar).toBeDefined());
  act(() => sidebar.addBrowserTab(workspaceHost));
  expect(
    await screen.findByText("Search or enter a URL to open a page.")
  ).toBeVisible();
  expect(screen.queryByText("App Store Connect")).toBeNull();
  expect(pluginsSubscribedTotal).toBe(0);
  expect(ascStatusSubscribedTotal).toBe(0);

  act(() => sidebar.openAscPage(workspaceHost, { workspaceId: ws }));
  expect(
    await screen.findByRole("tabpanel", { name: "App Store Connect" })
  ).toBeVisible();
  expect(await screen.findByText("Sign in to App Store Connect")).toBeVisible();
  expect(ascStatusActive).toBeGreaterThan(0);

  act(() => core.emit("ascStatus", ascConnected));
  expect(await screen.findByRole("region", { name: "Launch readiness" })).toBeVisible();
  expect(ascSummaryActive).toBeGreaterThan(0);

  // Switching back to the blank New Tab still shows only the empty URL prompt.
  const blankTab = screen.getByRole("tab", { name: "New tab" });
  fireEvent.click(blankTab);
  expect(
    await screen.findByText("Search or enter a URL to open a page.")
  ).toBeVisible();

  // Switch back to ASC overview, then uninstall the plugin -> disabled state & zero ascStatus/ascSummary subscriptions.
  fireEvent.click(screen.getByRole("tab", { name: "App Store Connect" }));
  expect(await screen.findByRole("region", { name: "Launch readiness" })).toBeVisible();
  act(() =>
    core.emit("plugins", {
      ...pluginsInstalled,
      installed: [],
      plugins: [{ ...ascPluginRow, installed: false }],
    } satisfies PluginsValue)
  );
  expect(await screen.findByText("App Store Connect is off")).toBeVisible();
  await advance(1);
  expect(ascStatusActive).toBe(0);
  expect(ascSummaryActive).toBe(0);

  // Re-install and open an ASC subview (ASO), then uninstall -> subview also shows disabled state and unsubscribes immediately.
  act(() => core.emit("plugins", pluginsInstalled));
  act(() => sidebar.openAscPage(workspaceHost, { workspaceId: ws, view: "aso" }));
  expect(await screen.findByRole("tabpanel", { name: "ASO" })).toBeVisible();
  expect(ascStatusActive).toBeGreaterThan(0);
  expect(ascViewActive).toBeGreaterThan(0);
  act(() =>
    core.emit("plugins", {
      ...pluginsInstalled,
      installed: [],
      plugins: [{ ...ascPluginRow, installed: false }],
    } satisfies PluginsValue)
  );
  expect(await screen.findByText("App Store Connect is off")).toBeVisible();
  await advance(1);
  expect(ascStatusActive).toBe(0);
  expect(ascViewActive).toBe(0);

  // Returning to the disabled ASO tab from New tab never re-subscribes or calls asc.refresh.
  const statusSubsBeforeReturn = ascStatusSubscribedTotal;
  const viewSubsBeforeReturn = ascViewSubscribedTotal;
  const refreshCallsBeforeReturn = ascRefreshCalls;
  fireEvent.click(screen.getByRole("tab", { name: "New tab" }));
  expect(
    await screen.findByText("Search or enter a URL to open a page.")
  ).toBeVisible();
  fireEvent.click(screen.getByRole("tab", { name: "ASO" }));
  expect(await screen.findByText("App Store Connect is off")).toBeVisible();
  expect(ascStatusSubscribedTotal).toBe(statusSubsBeforeReturn);
  expect(ascViewSubscribedTotal).toBe(viewSubsBeforeReturn);
  expect(ascRefreshCalls).toBe(refreshCallsBeforeReturn);

  // While the plugins catalog cache has expired (>30s -> initial value undefined), returning to ASO waits before subscribing;
  // once the catalog snapshot arrives uninstalled, disabled state renders with 0 ASC subscriptions.
  const uninstalledCatalog = {
    ...pluginsInstalled,
    installed: [],
    plugins: [{ ...ascPluginRow, installed: false }],
  } satisfies PluginsValue;
  initialPluginsValue = undefined;
  fireEvent.click(screen.getByRole("tab", { name: "New tab" }));
  await advance(30_001);
  fireEvent.click(screen.getByRole("tab", { name: "ASO" }));
  await advance(1);
  expect(ascStatusSubscribedTotal).toBe(statusSubsBeforeReturn);
  expect(ascViewSubscribedTotal).toBe(viewSubsBeforeReturn);
  expect(ascStatusActive).toBe(0);
  expect(ascViewActive).toBe(0);
  act(() => core.emit("plugins", uninstalledCatalog));
  expect(await screen.findByText("App Store Connect is off")).toBeVisible();
  expect(ascStatusSubscribedTotal).toBe(statusSubsBeforeReturn);
  expect(ascViewSubscribedTotal).toBe(viewSubsBeforeReturn);
  expect(ascStatusActive).toBe(0);
  expect(ascViewActive).toBe(0);
});

it("isolates pluginsSidebarHost per workspace and allows handoff only for the same workspace", async () => {
  resetBrowserSidebarMocks();
  prefillDraft.mockClear();
  const ascConnected = {
    status: "ready",
    data: {
      plugin_enabled: true,
      connected: true,
      needs_reauthorization: false,
      has_vendor_number: true,
      default_app_id: "app-b",
      default_app_name: "Orchard B",
      default_bundle_id: "org.example.orchardb",
      apps: [{ id: "app-b", name: "Orchard B", bundle_id: "org.example.orchardb" }],
    },
  };
  const ascSummary = {
    status: "ready",
    reading: false,
    data: {
      app_id: "app-b",
      cached: false,
      items: [{ view: "aso", text: "Review needs reply", tone: "attention" }],
    },
  };
  const core = createScriptedCore({
    values: (topic) => {
      if (topic.topic === "plugins") {
        return {
          status: "ready",
          workspace: String(topic.workspace ?? ""),
          installed: ["app-store-connect"],
          plugins: [],
          categories: [],
        } satisfies PluginsValue;
      }
      if (topic.topic === "ascStatus") return ascConnected;
      if (topic.topic === "ascSummary") return ascSummary;
      return undefined;
    },
  });
  let sidebar!: ReturnType<typeof useChatSidebar>;
  let setActiveHost!: (nextHost: ChatSidebarHost) => void;
  function PluginsSwitchHost() {
    sidebar = useChatSidebar();
    const [host, setHost] = useState<ChatSidebarHost>(() => pluginsSidebarHost("ws-a"));
    setActiveHost = setHost;
    useRegisterChatSidebarHost(host);
    return <ChatSidebar />;
  }
  const router = createRouter({
    history: createMemoryHistory({ initialEntries: ["/"] }),
    routeTree: createRootRoute({ component: PluginsSwitchHost }),
  });
  render(
    core.wrap(
      <CommaWebClientSettingsProvider>
        <CommaAppShortcutsProvider>
          <ChatSidebarProvider>
            <DraftSelectionsProvider>
              <RouterProvider router={router} />
            </DraftSelectionsProvider>
          </ChatSidebarProvider>
        </CommaAppShortcutsProvider>
      </CommaWebClientSettingsProvider>
    )
  );
  await waitFor(() => expect(sidebar).toBeDefined());

  // Workspace A opens a sign-in Task on its own pluginsSidebarHost("ws-a").
  act(() =>
    sidebar.openChat(pluginsSidebarHost("ws-a"), {
      conversationId: "conv-signin-a",
      groupId: "group-a",
      kind: "agent_task",
      title: "Sign in A",
      workspaceId: "ws-a",
    })
  );
  // Switch to Workspace B's pluginsSidebarHost("ws-b") and open connected ASC overview for ws-b.
  act(() => setActiveHost(pluginsSidebarHost("ws-b")));
  act(() => sidebar.openAscPage(pluginsSidebarHost("ws-b"), { workspaceId: "ws-b" }));
  expect(await screen.findByRole("region", { name: "Launch readiness" })).toBeVisible();
  expect(screen.queryByRole("button", { name: /Comma$/ })).toBeNull();
  expect(prefillDraft).not.toHaveBeenCalled();

  // Switch activeHost to conversation host in ws-a and open ASC overview for ws-b (cross-workspace negative case).
  const convHostA: ChatSidebarHost = {
    conversationId: "conv-a",
    groupId: "group-a",
    workspaceId: "ws-a",
  };
  act(() => setActiveHost(convHostA));
  act(() => sidebar.openAscPage(convHostA, { workspaceId: "ws-b" }));
  expect(await screen.findByRole("region", { name: "Launch readiness" })).toBeVisible();
  expect(screen.queryByRole("button", { name: /Comma$/ })).toBeNull();
  expect(prefillDraft).not.toHaveBeenCalled();

  // On the same convHostA, open ASC overview for ws-a (same-workspace positive case) -> handoff appears & prefills convHostA.
  act(() => sidebar.openAscPage(convHostA, { workspaceId: "ws-a" }));
  const handOffButton = await screen.findByRole("button", { name: /Comma$/ });
  expect(handOffButton).toBeVisible();
  fireEvent.click(handOffButton);
  await flush();
  expect(prefillDraft).toHaveBeenCalledOnce();
  expect(prefillDraft).toHaveBeenCalledWith(
    expect.objectContaining({
      workspaceId: "ws-a",
      groupId: "group-a",
      conversationId: "conv-a",
    })
  );
});

it("opens App Store Connect beside Home from the command palette and merges handoff into existing draft without sending", async () => {
  resetBrowserSidebarMocks();
  prefillDraft.mockClear();
  sendMessage.mockClear();
  const ws = "ws-home-palette";
  const homeHost: ChatSidebarHost = {
    conversationId: "conv-home",
    groupId: "group-home",
    workspaceId: ws,
  };
  let draft = "before";
  prefillDraft.mockImplementation(({ text }: { text: string }) => {
    draft = draft ? `${draft}\n\n${text}` : text;
  });
  const core = createScriptedCore({
    values: (topic) => {
      if (topic.topic === "plugins") {
        return {
          status: "ready",
          workspace: ws,
          installed: ["app-store-connect"],
          plugins: [],
          categories: [],
        } satisfies PluginsValue;
      }
      if (topic.topic === "ascStatus") {
        return {
          status: "ready",
          data: {
            plugin_enabled: true,
            connected: true,
            needs_reauthorization: false,
            has_vendor_number: true,
            default_app_id: "app-1",
            default_app_name: "Orchard",
            default_bundle_id: "org.example.orchard",
            apps: [{ id: "app-1", name: "Orchard", bundle_id: "org.example.orchard" }],
          },
        };
      }
      if (topic.topic === "ascSummary") {
        return {
          status: "ready",
          reading: false,
          data: {
            app_id: "app-1",
            cached: false,
            items: [
              { view: "xcode-cloud", text: "Latest build failed", tone: "attention" },
            ],
          },
        };
      }
      return undefined;
    },
  });
  let sidebar!: ReturnType<typeof useChatSidebar>;
  function HomeWithPalette() {
    sidebar = useChatSidebar();
    const [paletteOpen, setPaletteOpen] = useState(true);
    useRegisterChatSidebarHost(homeHost);
    return (
      <>
        <ChatSidebar />
        <AppCommandPalette
          onActionClose={() => setPaletteOpen(false)}
          onOpenChange={setPaletteOpen}
          open={paletteOpen}
          openAsc={(workspaceId) => sidebar.openAscInActiveHost({ workspaceId })}
        />
      </>
    );
  }
  const router = createRouter({
    history: createMemoryHistory({ initialEntries: ["/"] }),
    routeTree: createRootRoute({ component: HomeWithPalette }),
  });
  render(
    core.wrap(
      <CommaWebClientSettingsProvider>
        <CommaAppShortcutsProvider>
          <ChatSidebarProvider>
            <DraftSelectionsProvider>
              <RouterProvider router={router} />
            </DraftSelectionsProvider>
          </ChatSidebarProvider>
        </CommaAppShortcutsProvider>
      </CommaWebClientSettingsProvider>
    )
  );
  const ascOption = await screen.findByRole("option", { name: "App Store Connect" });
  fireEvent.click(ascOption);
  expect(await screen.findByRole("region", { name: "Launch readiness" })).toBeVisible();
  const handOffButton = screen.getByRole("button", { name: /Comma$/ });
  fireEvent.click(handOffButton);
  await flush();
  expect(prefillDraft).toHaveBeenCalledOnce();
  expect(prefillDraft).toHaveBeenCalledWith(
    expect.objectContaining({
      workspaceId: ws,
      groupId: "group-home",
      conversationId: "conv-home",
    })
  );
  expect(draft).toContain("before");
  expect(draft).toContain("Orchard");
  expect(draft).toContain("Latest build failed");
  expect(sendMessage).not.toHaveBeenCalled();
});
