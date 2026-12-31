// @vitest-environment jsdom
import { CommaI18nProvider } from "@comma/i18n/react";
import { act, cleanup, render, screen } from "@comma/test-utils/render";
import userEvent from "@testing-library/user-event";
import { afterEach, describe, expect, it, vi } from "vitest";
import { CommaAuthContext } from "../../../auth-context";
import type { HomeLayoutAdapter } from "../homeLayoutAdapter";
import {
  emptyHomeLayout,
  homeDefaultSpaceId,
  type HomeLayoutState,
  type HomeWidgetRecord,
} from "../homeLayoutModel";
import { HomeWidgetPanel } from "../HomeWidgetPanel";

const mockLayoutState: {
  layout: HomeLayoutAdapter;
  key: string;
} = {
  layout: {
    ready: true,
    state: () => emptyHomeLayout,
    loaded: () => true,
    dispatch: () => {},
    keepAnswers: () => {},
    subscribe: () => () => {},
    onRefused: () => () => {},
  },
  key: "comma.home.layout:ws_refresh_test:user_refresh_test",
};

vi.mock("../useReaderHomeLayout", () => ({
  useReaderHomeLayout: () => mockLayoutState,
}));

vi.mock("../../../../session/react", async (importOriginal) => {
  const actual = await importOriginal<typeof import("../../../../session/react")>();
  return {
    ...actual,
    useSessionHostController: () =>
      ({
        lifecycle: {
          getSnapshotSync: () => ({ status: "signed_in" }),
          subscribe: () => () => {},
        },
      }) as never,
    useSessionLifecycleSnapshot: () => ({ status: "signed_in" }) as never,
  };
});

const WS = "ws_refresh_test";
const USER = "user_refresh_test";

function makeWidget(overrides: Partial<HomeWidgetRecord> = {}): HomeWidgetRecord {
  return {
    id: "hwg_refresh_1",
    spaceId: homeDefaultSpaceId,
    kind: "custom_ui",
    size: "large",
    title: "Daily Brief",
    ui: {
      groupId: "grp_1",
      payload: {
        version: 1,
        type: "vstack",
        children: [{ type: "text", text: "Brief content" }],
      },
      part: {
        id: "part_1",
        type: "dynamic_ui",
        conversationId: "conv_1",
        messageId: "msg_1",
        title: "Daily Brief",
        uiRef: "ui_ref_1",
      } as never,
    },
    ...overrides,
  };
}

function makeAdapter(
  widget: HomeWidgetRecord,
  options: {
    refreshWidget?: (id: string) => Promise<void>;
    initialRefreshing?: string[];
  } = {}
) {
  const listeners = new Set<() => void>();
  let refreshing = new Set<string>(options.initialRefreshing ?? []);
  const state: HomeLayoutState = {
    spaces: [{ id: homeDefaultSpaceId, name: "", isDefault: true }],
    widgets: [widget],
    activeSpaceId: homeDefaultSpaceId,
  };
  const adapter: HomeLayoutAdapter = {
    ready: true,
    state: () => state,
    loaded: () => true,
    dispatch: () => {},
    keepAnswers: () => {},
    ...(options.refreshWidget ? { refreshWidget: options.refreshWidget } : {}),
    refreshingIds: () => refreshing,
    subscribe(listener) {
      listeners.add(listener);
      return () => listeners.delete(listener);
    },
    onRefused: () => () => {},
  };
  const setRefreshing = (ids: string[]) => {
    refreshing = new Set(ids);
    for (const listener of listeners) listener();
  };
  return { adapter, setRefreshing };
}

function renderPanel(widget: HomeWidgetRecord) {
  return render(
    <CommaI18nProvider locale="en">
      <CommaAuthContext.Provider value={{ userId: USER } as never}>
        <HomeWidgetPanel
          onOpenLink={vi.fn()}
          page={{
            id: widget.id,
            widget,
            workspaceId: WS,
          }}
        />
      </CommaAuthContext.Provider>
    </CommaI18nProvider>
  );
}

describe("HomeWidgetPanel refresh button", () => {
  afterEach(() => {
    cleanup();
  });

  it("renders Refresh before Share, triggers refresh once, spins and blocks duplicate clicks while refreshing", async () => {
    const user = userEvent.setup();
    const widget = makeWidget();
    const refreshWidget = vi.fn(async () => {});
    const { adapter, setRefreshing } = makeAdapter(widget, { refreshWidget });
    mockLayoutState.layout = adapter;

    renderPanel(widget);

    const refreshBtn = screen.getByTestId("home-widget-panel-refresh");
    const shareBtn = screen.getByTestId("home-widget-panel-share");
    expect(refreshBtn.getAttribute("aria-label")).toBe("Refresh");
    expect(
      refreshBtn.compareDocumentPosition(shareBtn) & Node.DOCUMENT_POSITION_FOLLOWING
    ).toBeTruthy();
    expect(refreshBtn).not.toBeDisabled();
    expect(refreshBtn.getAttribute("data-refreshing")).toBeNull();

    await act(async () => {
      await user.click(refreshBtn);
    });
    expect(refreshWidget).toHaveBeenCalledTimes(1);
    expect(refreshWidget).toHaveBeenCalledWith(widget.id);

    // Enter refreshing state: spinning class + aria-busy + disabled + blocks duplicate clicks
    await act(async () => {
      setRefreshing([widget.id]);
    });
    expect(refreshBtn).toBeDisabled();
    expect(refreshBtn.getAttribute("data-refreshing")).toBe("true");
    expect(refreshBtn.className).toContain("comma-widget-panel-refreshing");

    await act(async () => {
      await user.click(refreshBtn);
    });
    expect(refreshWidget).toHaveBeenCalledTimes(1);

    // Leave refreshing state: re-enabled and stops spinning
    await act(async () => {
      setRefreshing([]);
    });
    expect(refreshBtn).not.toBeDisabled();
    expect(refreshBtn.getAttribute("data-refreshing")).toBeNull();
    expect(refreshBtn.className).not.toContain("comma-widget-panel-refreshing");
  });

  it("does not render Refresh button for builtin widgets", () => {
    const widget = makeWidget({
      id: "builtin-meetings",
      kind: "builtin",
      builtin: "meetings",
      title: "Meetings",
    });
    const { adapter } = makeAdapter(widget, {
      refreshWidget: vi.fn(async () => {}),
    });
    mockLayoutState.layout = adapter;

    renderPanel(widget);

    expect(screen.queryByTestId("home-widget-panel-refresh")).toBeNull();
    expect(screen.getByTestId("home-widget-panel-share")).toBeTruthy();
  });

  it("wires in-card refresh action buttons to silent refreshWidget inside HomeWidgetPanel", async () => {
    const user = userEvent.setup();
    const starterWidget = makeWidget({
      ui: {
        groupId: "grp_1",
        part: {
          kind: "dynamic-ui",
          uiRef: "ui_ref_gh_starter",
          contentId: "cnt-gh-starter",
          summary: "GitHub starter",
          version: 5,
          conversationId: "conv_1",
          messageId: "msg_1",
          attachmentIndex: 0,
        },
        payload: {
          version: 5,
          summary: "GitHub starter",
          view: {
            type: "surface",
            title: "GitHub",
            children: [
              { type: "text", text: "Tap Update now" },
              {
                type: "button",
                label: "Update now",
                variant: "secondary",
                action: { refresh: true },
              },
              {
                type: "button",
                label: "Open docs",
                variant: "secondary",
                action: { openUrl: "https://example.com/docs" },
              },
            ],
          },
          state: {},
        },
      },
    });
    const refreshWidget = vi.fn(async () => {});
    const { adapter, setRefreshing } = makeAdapter(starterWidget, { refreshWidget });
    mockLayoutState.layout = adapter;

    renderPanel(starterWidget);

    const updateBtn = screen.getByRole("button", { name: "Update now" });
    const otherBtn = screen.getByRole("button", { name: "Open docs" });
    expect(updateBtn).not.toBeDisabled();
    expect(otherBtn).not.toBeDisabled();

    await act(async () => {
      await user.click(updateBtn);
    });
    expect(refreshWidget).toHaveBeenCalledTimes(1);
    expect(refreshWidget).toHaveBeenCalledWith(starterWidget.id);

    // While refreshing: in-card refresh button is disabled + busy, blocks duplicate clicks,
    // while sibling non-refresh buttons remain enabled.
    act(() => {
      setRefreshing([starterWidget.id]);
    });
    expect(updateBtn).toBeDisabled();
    expect(updateBtn.getAttribute("data-pending")).toBe("true");
    expect(updateBtn.getAttribute("data-refreshing")).toBe("true");
    expect(updateBtn.querySelector('[aria-busy="true"]')).not.toBeNull();
    expect(otherBtn).not.toBeDisabled();

    await act(async () => {
      await user.click(updateBtn);
    });
    expect(refreshWidget).toHaveBeenCalledTimes(1);

    // When refreshing settles, button re-enables cleanly.
    act(() => {
      setRefreshing([]);
    });
    expect(updateBtn).not.toBeDisabled();
    expect(updateBtn.getAttribute("data-refreshing")).toBeNull();
  });
});
