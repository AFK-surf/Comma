import userEvent from "@testing-library/user-event";
import {
  commaClientAppShortcutOverridesSchema,
  defaultCommaClientSettings,
} from "@comma/native-bridge";
import {
  Outlet,
  RouterProvider,
  createMemoryHistory,
  createRootRoute,
  createRoute,
  createRouter,
} from "@tanstack/react-router";
import { act } from "react";
import {
  createNativeStateBridgeMock,
  installNativeBridgeMock,
} from "@comma/test-utils/native-bridge";
import { render, screen, waitFor, within } from "@comma/test-utils/render";
import { sequenceKeybinding } from "@comma/ui/components/settings-shortcut";
import { beforeEach, describe, expect, it, vi } from "vitest";
import { WindowBar } from "../components/WindowBar";
import { ChatSidebarProvider } from "../components/chat-sidebar/ChatSidebarContext";
import {
  CommaWebClientSettingsProvider,
  commaClientSettingsStorageKey,
} from "../components/commaClientSettings";
import { CommaSidebarProvider } from "../components/sidebar/SidebarContext";
import { CommaAppShortcutsProvider } from "../components/shortcuts/commaAppShortcuts";

const mocks = vi.hoisted(() => ({
  openCommandPalette: vi.fn(),
}));

// The palette itself is the search product surface's concern; the bar only
// has to hand the press to it.
vi.mock("../components/search/CommandPaletteContext", () => ({
  useCommandPalette: () => ({
    close: vi.fn(),
    isOpen: false,
    open: mocks.openCommandPalette,
    toggle: vi.fn(),
  }),
}));

describe("WindowBar", () => {
  beforeEach(() => {
    mocks.openCommandPalette.mockClear();
  });

  it("enables history arrows only when navigation is available", async () => {
    const router = renderWindowBar();
    const back = await screen.findByRole("button", { name: "Back" });
    const forward = screen.getByRole("button", { name: "Forward" });

    expect(back).toBeDisabled();
    expect(forward).toBeDisabled();

    await act(() => router.navigate({ to: "/plugins" }));

    await waitFor(() => expect(back).toBeEnabled());
    expect(forward).toBeDisabled();

    await userEvent.click(back);

    await waitFor(() => expect(back).toBeDisabled());
    expect(forward).toBeEnabled();

    await userEvent.click(forward);

    await waitFor(() => expect(back).toBeEnabled());
    expect(forward).toBeDisabled();
  });

  it.each([
    { expectedHint: "Use ⌘K for search", platform: "MacIntel" },
    { expectedHint: "Use Ctrl+K for search", platform: "Win32" },
  ])(
    "shows the go-search chord for $platform in the search hint and opens the command palette",
    async ({ expectedHint, platform }) => {
      vi.spyOn(window.navigator, "platform", "get").mockReturnValue(platform);
      const router = renderWindowBar();

      const hint = await screen.findByTestId("comma-window-bar-search");
      expect(screen.getByTestId("comma-window-bar")).toContainElement(hint);
      expect(hint).toHaveTextContent(expectedHint);

      await userEvent.click(hint);

      // Search is a palette over the current route, not a location.
      expect(mocks.openCommandPalette).toHaveBeenCalledTimes(1);
      expect(router.state.location.pathname).toBe("/");
    }
  );

  it("formats a customised go-search sequence in the search hint", async () => {
    seedAppShortcutOverrides({
      "go-search": sequenceKeybinding("KeyG", "KeyF"),
    });
    renderWindowBar();

    expect(await screen.findByTestId("comma-window-bar-search")).toHaveTextContent(
      "Use G F for search"
    );
  });

  it("falls back to the plain Search label when go-search is cleared", async () => {
    seedAppShortcutOverrides({ "go-search": null });
    renderWindowBar();

    const hint = await screen.findByTestId("comma-window-bar-search");
    expect(hint).toHaveTextContent("Search");
    expect(hint).not.toHaveTextContent("for search");
  });

  it("opens and closes the Chat Sidebar from the window bar", async () => {
    renderWindowBar();

    const toggle = await screen.findByRole("button", { name: "New tab" });
    expect(toggle).toHaveClass("comma-chat-sidebar-toggle");
    expect(toggle).toHaveAttribute("aria-expanded", "false");

    await userEvent.click(toggle);

    expect(toggle).toHaveAttribute("aria-expanded", "true");

    await userEvent.click(toggle);

    expect(toggle).toHaveAttribute("aria-expanded", "false");
  });

  it("does not render a Recent tasks menu in the window bar", async () => {
    renderWindowBar();
    await screen.findByRole("button", { name: "Back" });
    expect(screen.queryByRole("button", { name: "Recent tasks" })).toBeNull();
  });

  it("draws Windows' window buttons after a divider and acts on the window", async () => {
    const windowControl = vi.fn(async () => undefined);
    installNativeBridgeMock({
      os: "windows",
      platform: "electron",
      surfaces: { windowControl },
    });
    renderWindowBar();

    const buttons = await screen.findByTestId("comma-window-buttons");
    expect(screen.getByTestId("comma-window-bar")).toContainElement(buttons);
    // The divider leads, between the bar's own icons and the window's.
    expect(buttons.firstElementChild).toBe(
      within(buttons).getByTestId("comma-window-buttons-divider")
    );

    await userEvent.click(within(buttons).getByRole("button", { name: "Minimize" }));
    await userEvent.click(within(buttons).getByRole("button", { name: "Maximize" }));
    await userEvent.click(within(buttons).getByRole("button", { name: "Close" }));

    expect(windowControl.mock.calls).toEqual([
      [{ action: "minimize" }],
      [{ action: "toggleMaximize" }],
      [{ action: "close" }],
    ]);
  });

  it("offers Restore while the Windows window is maximized", async () => {
    installNativeBridgeMock({
      os: "windows",
      platform: "electron",
      surfaces: {
        windowMaximized: createNativeStateBridgeMock(() => ({ maximized: true })),
      },
    });
    renderWindowBar();

    const buttons = await screen.findByTestId("comma-window-buttons");
    expect(
      await within(buttons).findByRole("button", { name: "Restore" })
    ).toBeInTheDocument();
    expect(within(buttons).queryByRole("button", { name: "Maximize" })).toBeNull();
  });

  it("leaves the window buttons out while the window is full screen", async () => {
    installNativeBridgeMock({
      os: "windows",
      platform: "electron",
      surfaces: {
        windowFullScreen: createNativeStateBridgeMock(() => ({ fullScreen: true })),
      },
    });
    renderWindowBar();
    await screen.findByRole("button", { name: "Back" });
    await waitFor(() =>
      expect(screen.queryByTestId("comma-window-buttons")).toBeNull()
    );
  });

  it("leaves the window buttons to macOS' traffic lights", async () => {
    installNativeBridgeMock({ os: "macos", platform: "electron" });
    renderWindowBar();
    await screen.findByRole("button", { name: "Back" });
    expect(screen.queryByTestId("comma-window-buttons")).toBeNull();
  });
});

function seedAppShortcutOverrides(appShortcutOverrides: Record<string, unknown>) {
  localStorage.setItem(
    commaClientSettingsStorageKey,
    JSON.stringify({
      ...structuredClone(defaultCommaClientSettings),
      appShortcutOverrides:
        commaClientAppShortcutOverridesSchema.parse(appShortcutOverrides),
    })
  );
}

function renderWindowBar() {
  const rootRoute = createRootRoute({
    component: () => (
      <>
        <WindowBar />
        <Outlet />
      </>
    ),
  });
  const homeRoute = createRoute({
    getParentRoute: () => rootRoute,
    path: "/",
    component: () => null,
  });
  const pluginsRoute = createRoute({
    getParentRoute: () => rootRoute,
    path: "/plugins",
    component: () => null,
  });
  const taskRoute = createRoute({
    getParentRoute: () => rootRoute,
    path: "/tasks/$workspaceId/$groupId/$conversationId",
    component: () => null,
  });
  const router = createRouter({
    routeTree: rootRoute.addChildren([homeRoute, pluginsRoute, taskRoute]),
    history: createMemoryHistory({ initialEntries: ["/"] }),
  });

  render(
    <CommaWebClientSettingsProvider>
      <CommaAppShortcutsProvider>
        <CommaSidebarProvider>
          <ChatSidebarProvider>
            <RouterProvider router={router} />
          </ChatSidebarProvider>
        </CommaSidebarProvider>
      </CommaAppShortcutsProvider>
    </CommaWebClientSettingsProvider>
  );
  return router;
}
