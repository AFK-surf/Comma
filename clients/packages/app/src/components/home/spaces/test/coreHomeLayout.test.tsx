import {
  CoreProvider,
  type CoreClient,
  type HomeLayoutValue,
  type HomeSpace,
  type HomeWidget,
} from "@comma/core-client";
import { act, render, screen } from "@comma/test-utils/render";
import { testEpoch } from "@comma/test-utils/test-clock";
import { describe, expect, it, vi } from "vitest";
import { HomeSpacesScope } from "../../../homeSpacesFlag";
import type { HomeLayoutAdapter } from "../homeLayoutAdapter";
import {
  homeDefaultSpaceId,
  isMaking,
  newSpaceId,
  newWidgetId,
  type HomeWidgetRecord,
} from "../homeLayoutModel";
import { projectHomeLayoutValue, useReaderHomeLayout } from "../useReaderHomeLayout";
import { askedView, WidgetMakingGrid } from "../WidgetBeingMade";

const spaceRow = (id: string, more: Partial<HomeSpace> = {}): HomeSpace => ({
  id,
  workspace_id: "ws_1",
  name: "Home",
  icon: "home",
  theme: { mode: "auto", points: [], intensity: 0, grain: 0 },
  sort_order: 0,
  is_default: id === "hsp_default",
  revision: 1,
  created_at: testEpoch,
  updated_at: testEpoch,
  ...more,
});

const widgetRow = (id: string, more: Partial<HomeWidget> = {}): HomeWidget => ({
  id,
  workspace_id: "ws_1",
  space_id: "hsp_default",
  kind: "custom_ui",
  size: "large",
  sort_order: 0,
  col: 0,
  title: id,
  phase: "pinned",
  placement_owner: "user",
  view_rev: 1,
  state_json: {},
  records: [],
  revision: 1,
  created_at: testEpoch,
  updated_at: testEpoch,
  ...more,
});

describe("useReaderHomeLayout (Core SSOT direct bridge)", () => {
  it("generates deterministic hsp_ and hwg_ identifiers", () => {
    expect(newSpaceId()).toMatch(/^hsp_/);
    expect(newWidgetId()).toMatch(/^hwg_/);
  });

  it("projects spaces, widgets, and activeSpaceId directly from Core HomeLayoutValue", () => {
    const value: HomeLayoutValue = {
      workspace: "ws_1",
      loaded: true,
      spaces: [
        spaceRow("hsp_default", { name: "Home", is_default: true, sort_order: 0 }),
        spaceRow("hsp_work", { name: "Work", is_default: false, sort_order: 1 }),
      ],
      widgets: [
        widgetRow("hwg_1", { space_id: "hsp_default", sort_order: 0, col: 0 }),
        widgetRow("hwg_2", {
          space_id: "hsp_work",
          phase: "working",
          sort_order: 0,
          col: 0,
        }),
      ],
      dismissedBuiltinTypes: ["collabs"],
      dismissedLoopConversationIds: [],
      activeSpaceId: "hsp_work",
      revision: 3,
      failure: null,
    };

    const projected = projectHomeLayoutValue(value);
    expect(projected.state.activeSpaceId).toBe("hsp_work");
    expect(projected.state.spaces.map((s) => s.id)).toEqual(["home", "hsp_work"]);
    expect(
      projected.state.widgets.filter((w) => w.removedAt === undefined).map((w) => w.id)
    ).toEqual(["hwg_1", "hwg_2"]);
    expect(
      projected.state.widgets.find((w) => w.id === "builtin-collabs")?.removedAt
    ).toBe(0);
    expect(isMaking(projected.state.widgets.find((w) => w.id === "hwg_2")!)).toBe(true);
  });

  it("merges drag widgets.arrange against latest surviving widgets without resurrecting remotely deleted ones", () => {
    const call = vi.fn((_name: string, _params: unknown) => Promise.resolve(null));
    let emit: ((v: HomeLayoutValue) => void) | undefined;
    const initial: HomeLayoutValue = {
      workspace: "ws_1",
      loaded: true,
      spaces: [spaceRow("hsp_default")],
      widgets: [
        widgetRow("hwg_a", { sort_order: 0, col: 0 }),
        widgetRow("hwg_b", { sort_order: 1, col: 0 }),
        widgetRow("hwg_c", { sort_order: 2, col: 0 }),
      ],
      dismissedBuiltinTypes: ["meetings", "collabs"],
      dismissedLoopConversationIds: [],
      activeSpaceId: "hsp_default",
      revision: 1,
      failure: null,
    };
    const subscribe = vi.fn((_topic: unknown, next: (v: unknown) => void) => {
      emit = next as (v: HomeLayoutValue) => void;
      next(initial);
      return () => {};
    });
    const client = { call, subscribe } as unknown as CoreClient;
    let layout: HomeLayoutAdapter | undefined;
    const Probe = () => {
      layout = useReaderHomeLayout("ws_1", "u_1").layout;
      return null;
    };
    render(
      <HomeSpacesScope enabled>
        <CoreProvider client={client}>
          <Probe />
        </CoreProvider>
      </HomeSpacesScope>
    );

    // While dragging, hwg_b is remotely deleted and hwg_d is remotely added.
    act(() => {
      emit?.({
        ...initial,
        revision: 2,
        widgets: [
          widgetRow("hwg_a", { sort_order: 0, col: 0 }),
          widgetRow("hwg_c", { sort_order: 1, col: 0 }),
          widgetRow("hwg_d", { sort_order: 2, col: 0 }),
        ],
      });
    });

    // Stale drag snapshot still references hwg_b and doesn't know about hwg_d.
    act(() => {
      layout!.dispatch({
        type: "widgets.arrange",
        spaceId: "hsp_default",
        places: [
          { id: "hwg_c", size: "large" },
          { id: "hwg_b", size: "large" },
          { id: "hwg_a", size: "large" },
        ],
      });
    });

    const reorderCall = call.mock.calls.find(
      ([name]) => name === "homeLayout.reorderWidgets"
    );
    expect(reorderCall).toBeDefined();
    const sentItems = (reorderCall![1] as { items: Array<{ id: string }> }).items;
    // hwg_b is filtered out (not resurrected); hwg_d is appended at the end.
    expect(sentItems.map((i) => i.id)).toEqual(["hwg_c", "hwg_a", "hwg_d"]);
  });

  it("supports Undo restore via widgets.arrange without overwriting surviving widgets", () => {
    const call = vi.fn((_name: string, _params: unknown) => Promise.resolve(null));
    const initial: HomeLayoutValue = {
      workspace: "ws_1",
      loaded: true,
      spaces: [spaceRow("hsp_default")],
      widgets: [widgetRow("hwg_keep", { sort_order: 0, col: 0 })],
      dismissedBuiltinTypes: ["meetings", "collabs"],
      dismissedLoopConversationIds: [],
      activeSpaceId: "hsp_default",
      revision: 2,
      failure: null,
    };
    const subscribe = vi.fn((_topic: unknown, next: (v: unknown) => void) => {
      next(initial);
      return () => {};
    });
    const client = { call, subscribe } as unknown as CoreClient;
    let layout: HomeLayoutAdapter | undefined;
    const Probe = () => {
      layout = useReaderHomeLayout("ws_1", "u_1").layout;
      return null;
    };
    render(
      <HomeSpacesScope enabled>
        <CoreProvider client={client}>
          <Probe />
        </CoreProvider>
      </HomeSpacesScope>
    );

    const restoredId = "hwg_00000000-0000-4000-8000-000000000099";
    const restored: HomeWidgetRecord = {
      id: restoredId,
      spaceId: homeDefaultSpaceId,
      kind: "custom_ui",
      size: "large",
      title: "Restored",
      kept: true,
    };
    act(() => {
      layout!.dispatch({
        type: "widgets.arrange",
        spaceId: "hsp_default",
        restore: restored,
        places: [
          { id: restoredId, size: "large" },
          { id: "hwg_keep", size: "large" },
        ],
      });
    });

    const pinCall = call.mock.calls.find(([name]) => name === "homeLayout.pinWidget");
    expect(pinCall?.[1]).toMatchObject({
      workspace: "ws_1",
      id: restoredId,
      title: "Restored",
    });
  });

  it("shows a widget being made without a word or an icon, and keeps title/actions in failed state", () => {
    const fakeMessages = {
      home_widget_make_failed: () => "Could not make this widget.",
      home_widget_making: () => "Making widget",
      tasks_try_again: () => "Try again",
      people_cancel: () => "Cancel",
    } as unknown as Parameters<typeof askedView>[2];

    const makingWidget: HomeWidgetRecord = {
      id: "hwg_making",
      spaceId: homeDefaultSpaceId,
      kind: "custom_ui",
      size: "large",
      asked: { text: "Weather", sent: "Weather?", request: "req_1", at: testEpoch },
    };
    const makingView = askedView(
      makingWidget,
      {
        icon: <span>sparkle</span>,
        onCancel: () => {},
        onRetry: () => {},
      },
      fakeMessages
    );
    expect(makingView.making).toBe(true);
    expect(makingView.icon).toBeUndefined();
    expect(makingView.renderBody("large", 4)).toBeNull();

    // What it is, is only said aloud; and no more once its page lands.
    const card = (lands: boolean) => (
      <div>
        <div>
          <WidgetMakingGrid
            id="wgt_asked"
            lands={lands}
            leaving={false}
            messages={fakeMessages}
            size="large"
          />
        </div>
      </div>
    );
    const { container, rerender } = render(card(false));
    expect(screen.getByRole("status")).toHaveTextContent("Making widget");
    expect(screen.queryByRole("img")).toBeNull();
    rerender(card(true));
    expect(container).toHaveTextContent(/^$/);

    const failedWidget: HomeWidgetRecord = {
      ...makingWidget,
      asked: { ...makingWidget.asked!, failed: true },
    };
    const failedView = askedView(
      failedWidget,
      {
        icon: <span>sparkle</span>,
        onCancel: () => {},
        onRetry: () => {},
      },
      fakeMessages
    );
    expect(failedView.making).toBe(false);
    expect(failedView.icon).toBeDefined();
    expect(failedView.title).toBe("Weather");
  });
});
