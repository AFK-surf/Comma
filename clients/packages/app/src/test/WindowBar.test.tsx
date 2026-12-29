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
import { installNativeBridgeMock } from "@comma/test-utils/native-bridge";
import { render, screen, waitFor, within } from "@comma/test-utils/render";
import { sequenceKeybinding } from "@comma/ui/components/settings-shortcut";
import { beforeEach, describe, expect, it, onTestFinished, vi } from "vitest";
import { WindowBar } from "../components/WindowBar";
import { ChatSidebarProvider } from "../components/chat-sidebar/ChatSidebarContext";
import {
  CommaWebClientSettingsProvider,
  commaClientSettingsStorageKey,
} from "../components/commaClientSettings";
import { HomeSpacesScope } from "../components/homeSpacesFlag";
import {
  publishShownSidebar,
  retractShownSidebar,
} from "../components/shell/shownSidebar";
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

  it("enables history arrows only when navigation is available on desktop", async () => {
    installNativeBridgeMock({
      os: "macos",
      platform: "electron",
    });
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

  it("omits history arrows on web while keeping the sidebar toggle and search bar", async () => {
    renderWindowBar();
    await screen.findByTestId("comma-window-bar-search");
    expect(screen.queryByRole("button", { name: "Back" })).toBeNull();
    expect(screen.queryByRole("button", { name: "Forward" })).toBeNull();

    const toggle = vi.fn();
    onTestFinished(() => act(() => retractShownSidebar("home-list")));
    act(() =>
      publishShownSidebar({
        controls: "home-list",
        crowded: false,
        label: "Home",
        shown: true,
        toggle,
      })
    );
    const collapse = screen.getByRole("button", { name: "Collapse Home panel" });
    await userEvent.click(collapse);
    expect(toggle).toHaveBeenCalledTimes(1);
    expect(screen.queryByRole("button", { name: "Back" })).toBeNull();
  });

  it("folds and brings back the page's sidebar in Home Spaces, on a page that has one", async () => {
    renderWindowBar();
    await screen.findByTestId("comma-window-bar-search");
    expect(screen.queryByRole("button", { name: /panel$/ })).toBeNull();

    const toggle = vi.fn();
    const sidebar = {
      controls: "people-list",
      crowded: false,
      label: "People",
      toggle,
    };
    onTestFinished(() => act(() => retractShownSidebar("people-list")));
    act(() => publishShownSidebar({ ...sidebar, shown: true }));
    const collapse = screen.getByRole("button", { name: "Collapse People panel" });
    expect(collapse).toHaveAttribute("aria-expanded", "true");
    expect(collapse).toHaveAttribute("aria-controls", "people-list");
    await userEvent.click(collapse);
    expect(toggle).toHaveBeenCalledTimes(1);

    act(() => publishShownSidebar({ ...sidebar, shown: false }));
    const expand = screen.getByRole("button", { name: "Expand People panel" });
    expect(expand).toHaveAttribute("aria-expanded", "false");

    // The canvas has the whole width: there is nothing to bring the sidebar back into.
    act(() => publishShownSidebar({ ...sidebar, crowded: true, shown: false }));
    expect(screen.getByRole("button", { name: "Expand People panel" })).toBeDisabled();
  });

  it("opens and closes the Chat Sidebar from the window bar", async () => {
    renderWindowBar();

    const toggle = await screen.findByRole("button", { name: "New tab" });
    expect(toggle).toHaveAttribute("aria-expanded", "false");

    await userEvent.click(toggle);

    expect(toggle).toHaveAttribute("aria-expanded", "true");

    await userEvent.click(toggle);

    expect(toggle).toHaveAttribute("aria-expanded", "false");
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
        <ChatSidebarProvider>
          <HomeSpacesScope enabled>
            <RouterProvider router={router} />
          </HomeSpacesScope>
        </ChatSidebarProvider>
      </CommaAppShortcutsProvider>
    </CommaWebClientSettingsProvider>
  );
  return router;
}
