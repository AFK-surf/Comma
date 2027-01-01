import { initializeCommaI18n } from "@comma/i18n";
import type { ProviderWarning } from "@comma/core/contract";
import { act, render, screen, waitFor, within } from "@comma/test-utils/render";
import { createScriptedCore } from "@comma/test-utils/scripted-core";
import userEvent from "@testing-library/user-event";
import { setInteractionModality } from "react-aria/private/interactions/useFocusVisible";
import { useSyncExternalStore, type ReactNode } from "react";
import {
  Outlet,
  RouterProvider,
  createMemoryHistory,
  createRootRoute,
  createRoute,
  createRouter,
} from "@tanstack/react-router";
import { afterEach, beforeAll, describe, expect, it, vi } from "vitest";
import { createTestCommaAuthValue } from "../../../test/productInboxProjectionHarness";
import { CommaAuthContext, type CommaAuthContextValue } from "../../auth-context";
import { CommaWebClientSettingsProvider } from "../../commaClientSettings";
import { CommaAppShortcutsProvider } from "../../shortcuts/commaAppShortcuts";
import {
  requestedProviderReconnect,
  takeProviderReconnect,
} from "../../models/providerReconnect";
import { SidebarChrome } from "../SidebarChrome";
import {
  CommaCenterStatusProvider,
  usePublishCommaCenterStatus,
} from "../CommaCenterStatusContext";
import {
  CommaSettingsOverlayProvider,
  useCommaSettingsOverlay,
} from "../../settingsOverlay";

// Each rail item's render, by item id ("/inbox", "settings", ...).
const railRenders = vi.hoisted(() => [] as string[]);

vi.mock("@comma/ui/components/left-rail", async (importOriginal) => {
  const [actual, React] = await Promise.all([
    importOriginal<typeof import("@comma/ui/components/left-rail")>(),
    import("react"),
  ]);
  return {
    ...actual,
    LeftRailItemControl: (props: Parameters<typeof actual.LeftRailItemControl>[0]) => {
      railRenders.push(props.item.id);
      return React.createElement(actual.LeftRailItemControl, props);
    },
  };
});

function renderRail({
  children,
  initialEntry = "/",
  otherAccounts,
  wrap = (page) => page,
}: {
  children?: ReactNode;
  wrap?: (page: ReactNode) => ReactNode;
  initialEntry?: string;
  otherAccounts?: CommaAuthContextValue["otherAccounts"];
} = {}) {
  const auth = {
    ...createTestCommaAuthValue(),
    ...(otherAccounts ? { otherAccounts } : {}),
  };
  const rail = (
    <>
      {children}
      <SidebarChrome />
      <Outlet />
    </>
  );
  const rootRoute = createRootRoute({
    component: () => (
      <CommaWebClientSettingsProvider>
        <CommaAuthContext.Provider value={auth}>
          <CommaAppShortcutsProvider>
            <CommaCenterStatusProvider>
              {children ? (
                <CommaSettingsOverlayProvider>{rail}</CommaSettingsOverlayProvider>
              ) : (
                rail
              )}
            </CommaCenterStatusProvider>
          </CommaAppShortcutsProvider>
        </CommaAuthContext.Provider>
      </CommaWebClientSettingsProvider>
    ),
  });
  const pages = ["/", "/inbox", "/drive", "/tasks", "/plugins"].map((path) =>
    createRoute({ getParentRoute: () => rootRoute, path, component: () => null })
  );
  const router = createRouter({
    routeTree: rootRoute.addChildren(pages),
    history: createMemoryHistory({ initialEntries: [initialEntry] }),
  });
  render(wrap(<RouterProvider router={router} />));
  return router;
}

describe("SidebarChrome", () => {
  it("switches to an account kept signed in, or adds one, under Switch workspace", async () => {
    const otherAccounts = {
      list: [{ userId: "user-2", email: "two@example.com" }],
      add: vi.fn(async () => undefined),
      switchTo: vi.fn(async () => undefined),
      signOut: vi.fn(async () => undefined),
    };
    renderRail({ otherAccounts });
    await userEvent.click(await screen.findByRole("button", { name: "Account" }));
    expect(screen.getByRole("menuitem", { name: "Settings" })).toBeVisible();
    expect(screen.getByRole("menuitem", { name: "Sign out" })).toBeVisible();
    await userEvent.click(screen.getByRole("menuitem", { name: "Switch workspace" }));
    const switcher = await screen.findByTestId("sidebar-workspace-switcher");
    const account = within(switcher).getByRole("group", { name: "Account" });
    expect(
      within(account).getByRole("menuitem", { name: /two@example.com/ })
    ).toBeVisible();
    await userEvent.click(
      within(account).getByRole("menuitem", { name: /two@example.com/ })
    );
    expect(otherAccounts.switchTo).toHaveBeenCalledWith("user-2");

    await userEvent.click(screen.getByRole("button", { name: "Account" }));
    await userEvent.click(screen.getByRole("menuitem", { name: "Switch workspace" }));
    await userEvent.click(
      await screen.findByRole("menuitem", { name: "Add an account…" })
    );
    expect(otherAccounts.add).toHaveBeenCalledOnce();
  });

  it("offers no other account or adding one where the device keeps one account", async () => {
    renderRail();
    await userEvent.click(await screen.findByRole("button", { name: "Account" }));
    expect(screen.getByRole("menuitem", { name: "Settings" })).toBeVisible();
    await userEvent.click(screen.getByRole("menuitem", { name: "Switch workspace" }));
    const switcher = await screen.findByTestId("sidebar-workspace-switcher");
    expect(
      within(switcher).getByRole("group", { name: "test@example.com" })
    ).toBeVisible();
    expect(screen.queryByRole("menuitem", { name: "Add an account…" })).toBeNull();
  });

  it("keeps a signed-out plan on the rail and in the menu after its notice is closed", async () => {
    const warning: ProviderWarning = {
      profileId: "pf_claude",
      provider: "claude",
      accountLabel: null,
      epoch: "a".repeat(64),
      dismissed: true,
    };
    const core = createScriptedCore({
      values: ({ topic }) =>
        topic === "workspace"
          ? {
              status: "ready",
              workspace: { id: "ws-1", name: "Mine", kind: "standard" },
            }
          : topic === "providerWarning"
            ? warning
            : undefined,
    });
    renderRail({ wrap: core.wrap });
    const account = await screen.findByRole("button", { name: "Account" });
    const badge = () => account.querySelector('[data-slot="left-rail-item-badge"]');
    expect(badge()).not.toBeNull();
    await userEvent.click(account);
    await userEvent.click(
      screen.getByRole("menuitem", { name: "Sign in to Claude again" })
    );
    expect(window.location.hash).toBe("#/settings?category=models");
    expect(requestedProviderReconnect()).toMatchObject({
      workspace: "ws-1",
      profile: "pf_claude",
    });
    expect(core.sentTo("providerWarning.dismiss")).toEqual([
      { workspace: "ws-1", profileId: "pf_claude", epoch: "a".repeat(64) },
    ]);
    takeProviderReconnect();
    window.location.hash = "";

    act(() => core.emit("providerWarning", null));
    await waitFor(() => expect(badge()).toBeNull());
    await userEvent.click(account);
    expect(screen.getByRole("menuitem", { name: "Settings" })).toBeVisible();
    expect(screen.queryByRole("menuitem", { name: /again/ })).toBeNull();
  });

  beforeAll(() => {
    initializeCommaI18n(["en"]);
  });
  afterEach(() => vi.restoreAllMocks());

  it("re-renders only the two links a page switch moves between", async () => {
    const router = renderRail();
    const home = await screen.findByRole("link", { name: "Home" });
    const drive = screen.getByRole("link", { name: "Drive" });
    expect(home).toHaveAttribute("aria-current", "page");

    railRenders.length = 0;
    await act(() => router.navigate({ to: "/drive" }));

    expect(drive).toHaveAttribute("aria-current", "page");
    expect(home).not.toHaveAttribute("aria-current");
    expect(new Set(railRenders)).toEqual(new Set(["/", "/drive"]));
  });

  it("navigates on a press unless the link is already the current page", async () => {
    const router = renderRail();
    await act(() => router.navigate({ to: "/drive" }));
    const navigate = vi.spyOn(router, "navigate");

    await userEvent.click(screen.getByRole("link", { name: "Drive" }));
    expect(navigate).not.toHaveBeenCalled();

    await userEvent.click(screen.getByRole("link", { name: "Tasks" }));
    expect(navigate).toHaveBeenCalledWith(expect.objectContaining({ to: "/tasks" }));
    expect(router.state.location.pathname).toBe("/tasks");
  });

  it("badges a new Router reply away from Home and clears it when Home is viewed", async () => {
    vi.spyOn(document, "hasFocus").mockReturnValue(true);
    const { router, publish } = renderReplyRail("/inbox");
    const home = await screen.findByRole("link", { name: "Home" });
    const badge = () => home.querySelector('[data-slot="left-rail-item-badge"]');
    expect(badge()).toBeNull();
    // Initial history is the baseline, even when Home has not been opened.
    act(() => publish("old-reply"));
    expect(badge()).toBeNull();
    act(() => publish("new-reply"));
    expect(badge()).not.toBeNull();
    await userEvent.click(home);
    expect(router.state.location.pathname).toBe("/");
    expect(badge()).toBeNull();
    act(() => publish("reply-while-reading"));
    await act(() => router.navigate({ to: "/inbox" }));
    expect(badge()).toBeNull();
  });

  it("keeps a first reply unread under Settings and while the Home window is away", async () => {
    const focused = vi.spyOn(document, "hasFocus").mockReturnValue(true);
    const { publish } = renderReplyRail("/");
    const home = await screen.findByRole("link", { name: "Home" });
    const badge = () => home.querySelector('[data-slot="left-rail-item-badge"]');
    act(() => publish(null));
    await userEvent.click(screen.getByRole("button", { name: "Account" }));
    await userEvent.click(screen.getByRole("menuitem", { name: "Settings" }));
    act(() => publish("first-reply"));
    expect(badge()).not.toBeNull();
    await userEvent.click(screen.getByRole("button", { name: "Close settings" }));
    expect(badge()).toBeNull();
    focused.mockReturnValue(false);
    act(() => window.dispatchEvent(new Event("blur")));
    act(() => publish("background-reply"));
    expect(badge()).not.toBeNull();
    focused.mockReturnValue(true);
    act(() => window.dispatchEvent(new Event("focus")));
    expect(badge()).toBeNull();
  });

  it("keeps unread through a reconnect and drops it with the conversation owner", async () => {
    vi.spyOn(document, "hasFocus").mockReturnValue(true);
    const { publish, replaceOwner } = renderReplyRail("/inbox");
    const home = await screen.findByRole("link", { name: "Home" });
    const badge = () => home.querySelector('[data-slot="left-rail-item-badge"]');
    act(() => publish(null));
    act(() => publish("new-reply"));
    expect(badge()).not.toBeNull();
    act(() => publish(undefined));
    expect(badge()).not.toBeNull();
    act(() => publish("new-reply"));
    expect(badge()).not.toBeNull();
    act(() => replaceOwner());
    expect(badge()).toBeNull();
    act(() => publish("other-account-history"));
    expect(badge()).toBeNull();
  });

  it("opens rail entry hover tooltips immediately with shortcut and keeps Account without a tooltip", async () => {
    const user = userEvent.setup();
    renderRail();
    const home = await screen.findByRole("link", { name: "Home" });
    const account = screen.getByRole("button", { name: "Account" });
    setInteractionModality("pointer");

    await user.hover(account);
    expect(screen.queryByRole("tooltip")).toBeNull();

    await user.unhover(account);
    await user.hover(home);
    const tooltip = screen.getByRole("tooltip");
    expect(tooltip).toHaveAttribute("data-instant", "true");
    expect(tooltip).toHaveTextContent("Go to Home");
    expect(tooltip).toHaveTextContent("G");
    expect(tooltip).toHaveTextContent("C");
  });
});

function renderReplyRail(initialEntry: string) {
  let snapshot = {
    owner: Symbol("home"),
    replyId: undefined as string | null | undefined,
  };
  const listeners = new Set<() => void>();
  const subscribe = (listener: () => void) => {
    listeners.add(listener);
    return () => {
      listeners.delete(listener);
    };
  };
  const getSnapshot = () => snapshot;
  function ReplyPublisher() {
    const { owner, replyId } = useSyncExternalStore(subscribe, getSnapshot);
    usePublishCommaCenterStatus(owner, { kind: "idle" }, replyId);
    const { open, closeSettings } = useCommaSettingsOverlay();
    return open ? <button onClick={closeSettings}>Close settings</button> : null;
  }
  return {
    router: renderRail({ children: <ReplyPublisher />, initialEntry }),
    publish(replyId: string | null | undefined) {
      snapshot = { ...snapshot, replyId };
      listeners.forEach((listener) => listener());
    },
    replaceOwner() {
      snapshot = { owner: Symbol("other-home"), replyId: undefined };
      listeners.forEach((listener) => listener());
    },
  };
}
