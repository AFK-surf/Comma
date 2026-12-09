import { act, renderHook } from "@comma/test-utils/render";
import { installNativeBridgeMock } from "@comma/test-utils/native-bridge";
import type { ReactNode } from "react";
import { describe, expect, it } from "vitest";
import {
  ChatSidebarProvider,
  useChatSidebar,
  useChatSidebarActions,
  useChatSidebarOpen,
  useRegisterChatSidebarHost,
  type ChatSidebarActions,
  type ChatSidebarContextValue,
} from "../ChatSidebarContext";

const host = { workspaceId: "workspace", groupId: "group", conversationId: "host" };

const tabCases: {
  name: string;
  open: (sidebar: ChatSidebarContextValue) => void;
  close: (sidebar: ChatSidebarContextValue) => void;
}[] = [
  {
    name: "browser",
    open: (sidebar) => sidebar.addBrowserTab(host),
    close: (sidebar) =>
      sidebar.closeBrowserPage(host, sidebar.activeSession!.browserPages[0]!.id),
  },
  {
    name: "chat",
    open: (sidebar) =>
      sidebar.openChat(host, { ...host, conversationId: "child", kind: "agent_task" }),
    close: (sidebar) => sidebar.closeChat(host),
  },
  {
    name: "Drive preview",
    open: (sidebar) => sidebar.openDrivePreview(host, { id: "file", name: "File" }),
    close: (sidebar) => sidebar.closeDrivePreview(host, "file"),
  },
  {
    name: "session history",
    open: (sidebar) =>
      sidebar.openSessionHistory(host, {
        groupId: host.groupId,
        participant: {
          conversationId: "child",
          participantId: "worker",
          name: "Worker",
        },
      }),
    close: (sidebar) =>
      sidebar.closeHistoryPage(host, sidebar.activeSession!.historyPages![0]!.id),
  },
  {
    name: "coding changes",
    open: (sidebar) =>
      sidebar.openCodingChanges(host, {
        workspaceId: host.workspaceId,
        taskId: "child",
        branch: "comma/abc",
      }),
    close: (sidebar) =>
      sidebar.closeChangesPage(host, sidebar.activeSession!.changesPages![0]!.id),
  },
  {
    name: "still.fail preview",
    open: (sidebar) =>
      sidebar.openStillfailPreview(host, {
        id: "https://app.youdid.wtf/o/ws/st-1/chat%3Ac-1",
        href: "https://app.youdid.wtf/o/ws/st-1/chat%3Ac-1",
        workspaceId: host.workspaceId,
      }),
    close: (sidebar) =>
      sidebar.closeStillfailPreview(
        host,
        sidebar.activeSession!.stillfailPreviews![0]!.id
      ),
  },
  {
    name: "mail preview",
    open: (sidebar) =>
      sidebar.openMailPreview(host, {
        id: "https://outlook.live.com/owa/?ItemID=msg-1",
        href: "https://outlook.live.com/owa/?ItemID=msg-1",
        sourceId: "ca-outlook-1",
        workspaceId: host.workspaceId,
      }),
    close: (sidebar) =>
      sidebar.closeMailPreview(host, sidebar.activeSession!.mailPreviews![0]!.id),
  },
  {
    name: "agent browser",
    open: (sidebar) =>
      sidebar.openAgentBrowser(host, {
        id: "agent-browser",
        workspaceId: host.workspaceId,
        binding: {
          agent_id: "agent",
          session_id: "session",
          status: "ready",
          control: "agent",
          busy: false,
          updated_at: "2026-09-28T00:00:00.000000Z",
        },
        conversationId: host.conversationId,
        participantId: "worker",
      }),
    close: (sidebar) => sidebar.closeAgentBrowser(host, "agent-browser"),
  },
];

function useRegisteredSidebar() {
  useRegisterChatSidebarHost(host);
  return useChatSidebar();
}

describe("a host that loads after the sidebar opens", () => {
  function useLoadingRoute({
    awaitingHost,
    loaded,
  }: {
    awaitingHost: boolean;
    loaded: boolean;
  }) {
    useRegisterChatSidebarHost(loaded ? host : undefined, { awaitingHost });
    return useChatSidebar();
  }

  it("keeps the sidebar the reader opened while the route's host loaded", () => {
    installNativeBridgeMock({ platform: "web" });
    const { result, rerender } = renderHook(useLoadingRoute, {
      initialProps: { awaitingHost: true, loaded: false },
      wrapper: ChatSidebarProvider,
    });
    act(() => result.current.toggleActive());
    expect(result.current.isOpen).toBe(true);
    const page = result.current.activeSession!.browserPages[0]!;

    rerender({ awaitingHost: true, loaded: true });
    expect(result.current.activeHost).toEqual(host);
    expect(result.current.isOpen).toBe(true);
    expect(result.current.activeSession?.browserPages).toEqual([page]);

    act(() => result.current.toggleActive());
    expect(result.current.isOpen).toBe(false);
  });

  it("keeps one terminal tab per Task: opened again, it comes to the front and reconnects", () => {
    installNativeBridgeMock({ platform: "web" });
    const { result } = renderHook(useLoadingRoute, {
      initialProps: { awaitingHost: false, loaded: true },
      wrapper: ChatSidebarProvider,
    });
    const terminal = (url: string) =>
      result.current.openBrowser(host, {
        kind: "terminal",
        taskId: "cnv_1",
        title: "Terminal",
        url,
      });
    act(() => terminal("https://sandbox.example/t/one"));
    act(() => result.current.openBrowser(host, { url: "https://example.com/" }));
    const [first] = result.current.activeSession!.browserPages;
    // Opened again, at the address a new sandbox answers at.
    act(() => terminal("https://sandbox.example/t/two"));
    const pages = result.current.activeSession!.browserPages;
    expect(pages).toHaveLength(2);
    expect(pages[0]).toMatchObject({
      id: first!.id,
      kind: "terminal",
      taskId: "cnv_1",
      url: "https://sandbox.example/t/two",
      navigationRevision: first!.navigationRevision + 1,
    });
    expect(result.current.activeSession?.activeBrowserPageId).toBe(first!.id);
    expect(result.current.activeSession?.activeSurface).toBe("browser");
  });

  it("keeps a terminal tab apart from a page: the kind it was opened with", () => {
    installNativeBridgeMock({ platform: "web" });
    const { result } = renderHook(useLoadingRoute, {
      initialProps: { awaitingHost: false, loaded: true },
      wrapper: ChatSidebarProvider,
    });
    act(() =>
      result.current.openBrowser(host, {
        kind: "terminal",
        title: "Terminal",
        url: "https://sandbox.example/terminal",
      })
    );
    act(() => result.current.openBrowser(host, { url: "https://example.com/" }));
    expect(result.current.activeSession?.browserPages.map((page) => page.kind)).toEqual(
      ["terminal", undefined]
    );
  });

  it("leaves the global sidebar behind when another route's host registers", () => {
    installNativeBridgeMock({ platform: "web" });
    const { result, rerender } = renderHook(useLoadingRoute, {
      initialProps: { awaitingHost: false, loaded: false },
      wrapper: ChatSidebarProvider,
    });
    act(() => result.current.toggleActive());
    expect(result.current.isOpen).toBe(true);

    rerender({ awaitingHost: false, loaded: true });
    expect(result.current.activeHost).toEqual(host);
    expect(result.current.isOpen).toBe(false);
  });
});

describe("sidebar tab closing", () => {
  it.each(tabCases)("collapses after the last $name tab closes", ({ open, close }) => {
    installNativeBridgeMock({ platform: "web" });
    const { result } = renderHook(useRegisteredSidebar, {
      wrapper: ChatSidebarProvider,
    });
    act(() => open(result.current));
    expect(result.current.isOpen).toBe(true);
    act(() => close(result.current));
    expect(result.current.isOpen).toBe(false);
    act(() => open(result.current));
    expect(result.current.isOpen).toBe(true);
  });

  it("keeps other tabs and another host's sidebar open", () => {
    installNativeBridgeMock({ platform: "web" });
    const { result } = renderHook(useRegisteredSidebar, {
      wrapper: ChatSidebarProvider,
    });
    const otherHost = { ...host, conversationId: "other" };
    act(() => {
      result.current.addBrowserTab(host);
      result.current.openDrivePreview(host, { id: "file", name: "File" });
      result.current.openDrivePreview(otherHost, {
        id: "other-file",
        name: "Other file",
      });
    });
    act(() => result.current.closeDrivePreview(otherHost, "other-file"));
    expect(result.current.isOpen).toBe(true);
    act(() => result.current.closeDrivePreview(host, "file"));
    expect(result.current.isOpen).toBe(true);
    expect(result.current.activeSession?.activeSurface).toBe("browser");
    act(() =>
      result.current.closeBrowserPage(
        host,
        result.current.activeSession!.browserPages[0]!.id
      )
    );
    expect(result.current.isOpen).toBe(false);
  });

  it("adopts the caller's sourceId (including clearing it) when reopening a mail preview tab", () => {
    installNativeBridgeMock({ platform: "web" });
    const { result } = renderHook(useRegisteredSidebar, {
      wrapper: ChatSidebarProvider,
    });
    const href = "https://mail.google.com/mail/u/0/#inbox/msg-1";

    act(() =>
      result.current.openMailPreview(host, {
        id: href,
        href,
        sourceId: "ca-gmail-work",
        title: "Work mail",
        workspaceId: host.workspaceId,
      })
    );
    expect(result.current.activeSession?.mailPreviews).toEqual([
      {
        id: href,
        href,
        sourceId: "ca-gmail-work",
        title: "Work mail",
        workspaceId: host.workspaceId,
      },
    ]);

    act(() => result.current.selectMailPreview(host, href));
    expect(result.current.activeSession?.mailPreviews?.[0]).toEqual({
      id: href,
      href,
      sourceId: "ca-gmail-work",
      title: "Work mail",
      workspaceId: host.workspaceId,
    });

    act(() =>
      result.current.openMailPreview(host, {
        id: href,
        href,
        workspaceId: host.workspaceId,
      })
    );
    expect(result.current.activeSession?.mailPreviews).toEqual([
      {
        id: href,
        href,
        workspaceId: host.workspaceId,
      },
    ]);

    act(() =>
      result.current.openMailPreview(host, {
        id: href,
        href,
        sourceId: "ca-gmail-personal",
        workspaceId: host.workspaceId,
      })
    );
    expect(result.current.activeSession?.mailPreviews?.[0]?.sourceId).toBe(
      "ca-gmail-personal"
    );
  });
});

describe("the tab menu's actions", () => {
  it("duplicates a page right after it and selects the copy, but not a terminal", () => {
    installNativeBridgeMock({ platform: "web" });
    const { result } = renderHook(useRegisteredSidebar, {
      wrapper: ChatSidebarProvider,
    });
    act(() =>
      result.current.openBrowser(host, { title: "Docs", url: "https://docs.example/" })
    );
    act(() => result.current.openBrowser(host, { url: "https://example.com/" }));
    act(() =>
      result.current.openBrowser(host, {
        kind: "terminal",
        taskId: "cnv_1",
        url: "https://sandbox.example/t",
      })
    );
    const [docs, , terminal] = result.current.activeSession!.browserPages;

    act(() => result.current.duplicateBrowserPage(host, docs!.id));
    const pages = result.current.activeSession!.browserPages;
    expect(pages.map((page) => page.url)).toEqual([
      "https://docs.example/",
      "https://docs.example/",
      "https://example.com/",
      "https://sandbox.example/t",
    ]);
    expect(pages[1]).toMatchObject({ title: "Docs" });
    expect(pages[1]!.id).not.toBe(docs!.id);
    expect(result.current.activeSession?.activeBrowserPageId).toBe(pages[1]!.id);

    act(() => result.current.duplicateBrowserPage(host, terminal!.id));
    expect(result.current.activeSession!.browserPages).toHaveLength(4);
  });

  it("pins tabs in the order they were pinned and unpins them", () => {
    installNativeBridgeMock({ platform: "web" });
    const { result } = renderHook(useRegisteredSidebar, {
      wrapper: ChatSidebarProvider,
    });
    act(() => result.current.openBrowser(host, { url: "https://example.com/" }));

    act(() => result.current.setTabPinned(host, "b", true));
    act(() => result.current.setTabPinned(host, "a", true));
    act(() => result.current.setTabPinned(host, "b", true));
    expect(result.current.activeSession?.pinnedTabIds).toEqual(["b", "a"]);

    act(() => result.current.setTabPinned(host, "b", false));
    expect(result.current.activeSession?.pinnedTabIds).toEqual(["a"]);
  });
});

describe("a document's tab", () => {
  const version = (messageId: string) => ({
    attachmentIndex: 0,
    conversationId: host.conversationId,
    fileName: "plan.md",
    groupId: host.groupId,
    messageId,
  });

  it("shows an Agent's new version in the tab the document already has, where the reader left the sidebar", () => {
    installNativeBridgeMock({ platform: "web" });
    const { result } = renderHook(useRegisteredSidebar, {
      wrapper: ChatSidebarProvider,
    });
    act(() =>
      result.current.openFilePreview(host, version("first"), { writer: "Comma" })
    );
    expect(result.current.isOpen).toBe(true);
    expect(result.current.activeSession?.activeSurface).toBe("file");
    const tab = result.current.activeSession!.filePreviews![0]!;
    expect(tab).toMatchObject({ source: version("first"), writer: "Comma" });

    // The reader moves to another tab and closes the sidebar; the next version disturbs neither.
    act(() => result.current.addBrowserTab(host));
    act(() => result.current.toggle(host));
    act(() =>
      result.current.openFilePreview(host, version("second"), { writer: "Comma" })
    );
    expect(result.current.isOpen).toBe(false);
    expect(result.current.activeSession?.activeSurface).toBe("browser");
    expect(result.current.activeSession?.filePreviews).toEqual([
      { id: tab.id, source: version("second"), writer: "Comma" },
    ]);

    // A version the reader opens themself shows in the same tab, in front, with no writer.
    act(() => result.current.openFilePreview(host, version("first")));
    expect(result.current.isOpen).toBe(true);
    expect(result.current.activeSession?.activeSurface).toBe("file");
    expect(result.current.activeSession?.filePreviews).toEqual([
      { id: tab.id, source: version("first") },
    ]);
  });

  it("takes the reader's own sent version into the document's tab, and opens no tab for it", () => {
    installNativeBridgeMock({ platform: "web" });
    const { result } = renderHook(useRegisteredSidebar, {
      wrapper: ChatSidebarProvider,
    });
    // The reader's version of a document no tab shows opens none.
    act(() => result.current.openFilePreview(host, version("mine"), {}));
    expect(result.current.activeSession?.filePreviews ?? []).toEqual([]);

    act(() =>
      result.current.openFilePreview(host, version("first"), { writer: "Comma" })
    );
    act(() => result.current.openFilePreview(host, version("mine"), {}));
    expect(result.current.activeSession?.filePreviews).toEqual([
      expect.objectContaining({ source: version("mine") }),
    ]);
    expect(result.current.activeSession?.filePreviews?.[0]).not.toHaveProperty(
      "writer"
    );
  });

  it("keeps a tab for each file that is not a document", () => {
    installNativeBridgeMock({ platform: "web" });
    const { result } = renderHook(useRegisteredSidebar, {
      wrapper: ChatSidebarProvider,
    });
    act(() =>
      result.current.openFilePreview(host, { ...version("first"), fileName: "a.pdf" })
    );
    act(() =>
      result.current.openFilePreview(host, { ...version("second"), fileName: "a.pdf" })
    );
    expect(result.current.activeSession?.filePreviews).toHaveLength(2);
  });
});

describe("a surface that only acts on the sidebar", () => {
  it("renders for none of the sidebar's changes, and reads the host it shows when it acts", () => {
    installNativeBridgeMock({ platform: "web" });
    const seen: { actions: ChatSidebarActions[]; open: boolean[] } = {
      actions: [],
      open: [],
    };
    function ActingSurface() {
      seen.actions.push(useChatSidebarActions());
      return null;
    }
    function OpenSurface() {
      seen.open.push(useChatSidebarOpen());
      return null;
    }
    const { result } = renderHook(useRegisteredSidebar, {
      wrapper: ({ children }: { children: ReactNode }) => (
        <ChatSidebarProvider>
          <ActingSurface />
          <OpenSurface />
          {children}
        </ChatSidebarProvider>
      ),
    });
    expect(seen.actions[0]!.getActiveHost()).toEqual(host);

    act(() => result.current.addBrowserTab(host));
    const page = result.current.activeSession!.browserPages[0]!;
    act(() =>
      result.current.updateBrowserPageMetadata(host, page.id, { title: "Docs" })
    );
    act(() => result.current.toggleActive());

    expect(result.current.isOpen).toBe(false);
    // Only what the sidebar's state changed rendered: the surface that acts never did again.
    expect(seen.actions).toHaveLength(1);
    expect(seen.open).toEqual([false, true, false]);
  });

  it("activates the caller host when opening a tab on a route with no registered host", () => {
    installNativeBridgeMock({ platform: "web" });
    const { result } = renderHook(() => useChatSidebar(), {
      wrapper: ChatSidebarProvider,
    });
    expect(result.current.activeHost).toBeUndefined();
    expect(result.current.isOpen).toBe(false);

    act(() => result.current.openBrowser(host, { url: "https://example.com/" }));
    expect(result.current.activeHost).toEqual(host);
    expect(result.current.isOpen).toBe(true);
    expect(result.current.activeSession?.browserPages[0]?.url).toBe(
      "https://example.com/"
    );
  });
});
