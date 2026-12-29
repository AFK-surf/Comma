import { testEpoch } from "@comma/test-utils/test-clock";
import { describe, expect, it, vi } from "vitest";
import { createMemoryHomeLayout, unreadyHomeLayout } from "../homeLayoutAdapter";
import {
  emptyHomeLayout,
  homeDefaultSpaceId,
  homeSpaceLimit,
  reduceHomeLayout,
  resolveHomeWidgets,
  type HomeLayoutAction,
  type HomeLayoutState,
  type HomeWidgetRecord,
} from "../homeLayoutModel";
import {
  moveWidget,
  resizeWidget,
  restoreWidget,
  widgetPlaces,
  widgetRows,
  type WidgetPlace,
} from "../widgetGrid";

const run = (state: HomeLayoutState, ...actions: HomeLayoutAction[]) =>
  actions.reduce(reduceHomeLayout, state);
const space = (id: string, name = id): HomeLayoutAction => ({
  type: "space.create",
  id,
  name,
});
const large = (id: string): WidgetPlace => ({ id, size: "large" });
const small = (id: string, beside = false): WidgetPlace =>
  beside ? { id, size: "regular", beside } : { id, size: "regular" };
const page = (id: string, spaceId = homeDefaultSpaceId): HomeWidgetRecord => ({
  id,
  spaceId,
  kind: "custom_ui",
  size: "large",
});
const add = (widget: HomeWidgetRecord): HomeLayoutAction => ({
  type: "widget.add",
  widget,
});
const loops = [
  { id: "prices", scheduled: true },
  { id: "mail", scheduled: false },
];
const shownIn = (state: HomeLayoutState, id = homeDefaultSpaceId, from = loops) =>
  resolveHomeWidgets(state, from).get(id) ?? [];
const ids = (widgets: readonly HomeWidgetRecord[]) => widgets.map(({ id }) => id);

describe("Home layout", () => {
  it("places its own widgets and the running Loops in the first Space", () => {
    const state = run(emptyHomeLayout, space("work"));
    expect(ids(shownIn(state))).toEqual([
      "builtin-meetings",
      "builtin-collabs",
      "loop-prices",
      "loop-mail",
    ]);
    expect(shownIn(state, "work")).toEqual([]);
  });

  it("writes a Space down at its first change, as seen", () => {
    const shown = shownIn(emptyHomeLayout);
    const state = run(emptyHomeLayout, {
      type: "widgets.arrange",
      spaceId: homeDefaultSpaceId,
      shown,
      places: widgetPlaces(
        moveWidget(widgetRows(shown), "builtin-meetings", "builtin-collabs")
      ),
    });
    expect(ids(shownIn(state)).slice(0, 2)).toEqual([
      "builtin-collabs",
      "builtin-meetings",
    ]);
    // A Loop that starts later still arrives; one that ends goes.
    const later = shownIn(state, homeDefaultSpaceId, [
      loops[0]!,
      { id: "new", scheduled: true },
    ]);
    expect(ids(later)).toContain("loop-new");
    expect(ids(later)).not.toContain("loop-mail");
  });

  it("does not place again what the reader removed, and puts it back where it was", () => {
    const shown = shownIn(emptyHomeLayout);
    const removed = run(emptyHomeLayout, {
      type: "widget.remove",
      id: "loop-prices",
      at: testEpoch,
      shown,
    });
    expect(ids(shownIn(removed))).not.toContain("loop-prices");
    const back = run(removed, {
      type: "widgets.arrange",
      spaceId: homeDefaultSpaceId,
      places: widgetPlaces(widgetRows(shown)),
    });
    expect(ids(shownIn(back))).toEqual(ids(shown));
  });

  it("puts one widget back among the others as they stand by then", () => {
    const before = widgetRows([large("a"), small("b"), small("c", true), large("d")]);
    const back = (id: string, ...now: WidgetPlace[]) =>
      widgetPlaces(restoreWidget(widgetRows(now), before, id));
    // Nothing else happened: all as it was.
    expect(back("a", small("b"), small("c", true), large("d"))).toEqual(
      widgetPlaces(before)
    );
    // "d" went to another Space since: it is not called back.
    expect(back("a", small("b"), small("c", true))).toEqual([
      large("a"),
      small("b"),
      small("c", true),
    ]);
    // "a" was made smaller, and "d" is on top: both stay so.
    expect(back("b", large("d"), large("a"), small("c"))).toEqual([
      large("d"),
      large("a"),
      small("b"),
      small("c", true),
    ]);
    // What it stood beside is Large now: it comes after what it followed.
    expect(back("c", large("d"), large("a"), large("b"))).toEqual([
      large("d"),
      large("a"),
      small("c"),
      large("b"),
    ]);
  });

  it("keeps a widget with nothing to say in its place while others move", () => {
    let state = run(emptyHomeLayout, add(page("c")), add(page("b")), add(page("a")));
    // "b" is not shown now, so the reader's move does not name it.
    state = run(state, {
      type: "widgets.arrange",
      spaceId: homeDefaultSpaceId,
      places: [
        { id: "c", size: "large" },
        { id: "a", size: "large" },
      ],
    });
    expect(ids(shownIn(state)).slice(0, 3)).toEqual(["c", "a", "b"]);
  });

  it("puts a new widget on top of the Space it was made for", () => {
    const state = run(
      emptyHomeLayout,
      space("work"),
      add(page("one", "work")),
      add(page("two", "work"))
    );
    expect(ids(shownIn(state, "work"))).toEqual(["two", "one"]);
    expect(run(state, add(page("two", "work")))).toBe(state);
  });

  it("moves a widget to another Space", () => {
    const state = run(emptyHomeLayout, space("work"), add(page("one")), {
      type: "widgets.arrange",
      spaceId: "work",
      places: [{ id: "one", size: "large" }],
    });
    expect(shownIn(state, "work")).toMatchObject([{ id: "one", size: "large" }]);
    expect(ids(shownIn(state))).not.toContain("one");
  });

  it("deletes a Space without its widgets, moves to the one beside it, and undoes both", () => {
    const before = run(
      emptyHomeLayout,
      space("work"),
      space("life"),
      add(page("one", "work")),
      add(page("two", "work")),
      { type: "space.activate", id: "work" }
    );
    const deleted = run(before, { type: "space.delete", id: "work" });
    expect(deleted.spaces.map(({ id }) => id)).toEqual(["home", "life"]);
    expect(deleted.activeSpaceId).toBe("life");
    expect(ids(shownIn(deleted))).toEqual(expect.arrayContaining(["one", "two"]));
    const back = run(deleted, {
      type: "space.restore",
      index: 1,
      space: before.spaces[1]!,
      places: widgetPlaces(widgetRows(shownIn(before, "work"))),
    });
    expect(back.spaces).toEqual(before.spaces);
    expect(back.activeSpaceId).toBe("work");
    expect(ids(shownIn(back, "work"))).toEqual(["two", "one"]);
    // The last Space to the right gives way to the one before it.
    expect(
      run(
        before,
        { type: "space.activate", id: "life" },
        { type: "space.delete", id: "life" }
      ).activeSpaceId
    ).toBe("work");
  });

  it("keeps the first Space, and refuses a nameless or surplus one", () => {
    expect(run(emptyHomeLayout, { type: "space.delete", id: "home" })).toBe(
      emptyHomeLayout
    );
    expect(run(emptyHomeLayout, space("x", "  "))).toBe(emptyHomeLayout);
    const full = run(
      emptyHomeLayout,
      ...Array.from({ length: homeSpaceLimit + 4 }, (_, index) => space(`s${index}`))
    );
    expect(full.spaces).toHaveLength(homeSpaceLimit);
    const named = run(
      emptyHomeLayout,
      space("x", `  A  ${"very ".repeat(20)}long name`)
    );
    expect(Array.from(named.spaces[1]!.name)).toHaveLength(40);
    expect(run(named, { type: "space.update", id: "x", name: " " })).toBe(named);
    // The first one may go back to the greeting.
    const titled = run(emptyHomeLayout, {
      type: "space.update",
      id: "home",
      name: "Desk",
    });
    expect(
      run(titled, { type: "space.update", id: "home", name: "" }).spaces[0]!.name
    ).toBe("");
  });

  it("fails a widget for the request that stands, not for one before it", () => {
    const asked = { text: "Rain", sent: "Rain", at: testEpoch, request: "request-1" };
    const again = run(
      emptyHomeLayout,
      add({ ...page("rain"), asked }),
      { type: "widget.failed", id: "rain", request: "request-1" },
      { type: "widget.ask", id: "rain", at: testEpoch + 1, request: "request-2" }
    );
    expect(shownIn(again)[0]!.asked).toEqual({
      ...asked,
      at: testEpoch + 1,
      request: "request-2",
    });
    // The first one gives up only now.
    expect(
      run(again, { type: "widget.failed", id: "rain", request: "request-1" })
    ).toBe(again);
  });

  it("sizes a widget without losing the one beside it", () => {
    const start = run(emptyHomeLayout, add({ ...page("b"), size: "regular" }), {
      ...add({ ...page("a"), size: "regular" }),
    });
    const shown = shownIn(start).slice(0, 2);
    expect(shown).toMatchObject([{ id: "a" }, { id: "b", beside: true }]);
    const grown = run(start, {
      type: "widgets.arrange",
      spaceId: "home",
      places: widgetPlaces(resizeWidget(widgetRows(shown), "a", "large")),
    });
    expect(shownIn(grown).slice(0, 2)).toMatchObject([
      { id: "a", size: "large" },
      { id: "b", size: "regular" },
    ]);
  });
});

describe("Home layout before it is known whose it is", () => {
  it("keeps nothing, and says of each change that it was not kept", () => {
    const refused = vi.fn();
    const off = unreadyHomeLayout.onRefused(refused);
    expect(unreadyHomeLayout.loaded()).toBe(false);
    unreadyHomeLayout.dispatch(space("work"));
    expect(refused).toHaveBeenCalledOnce();
    expect(unreadyHomeLayout.state()).toBe(emptyHomeLayout);
    // To stay where one is, is no change.
    unreadyHomeLayout.dispatch({ type: "space.activate", id: homeDefaultSpaceId });
    expect(refused).toHaveBeenCalledOnce();
    off();
  });
});

describe("Home layout in memory", () => {
  it("tells only of real changes", () => {
    const layout = createMemoryHomeLayout();
    const heard = vi.fn();
    layout.subscribe(heard);
    layout.dispatch({ type: "space.activate", id: "home" });
    expect(heard).not.toHaveBeenCalled();
  });
});

describe("loop-backed custom widget dedup across Spaces (R2)", () => {
  it("deduplicates loop-backed custom widget by loopId, boundLoopId, and ui.part.originTaskId", () => {
    const base = emptyHomeLayout;
    const tripSpace = {
      id: "trip",
      name: "Kyoto trip",
      icon: "Plane",
      theme: base.spaces[0]!.theme,
      isDefault: false,
      sortOrder: 1,
    };
    const byBoundLoop: HomeWidgetRecord = {
      id: "hwg_custom_1",
      kind: "custom_ui",
      spaceId: "trip",
      size: "large",
      title: "Morning Digest",
      boundLoopId: "conv_loop_1",
    };
    const byOriginTask: HomeWidgetRecord = {
      id: "hwg_custom_2",
      kind: "custom_ui",
      spaceId: "trip",
      size: "large",
      title: "Flight Watch",
      ui: {
        part: {
          kind: "dynamic-ui",
          uiRef: "ui_2",
          contentId: "c_2",
          title: "Flight Watch",
          summary: "On time",
          version: 4,
          messageId: "m_2",
          conversationId: "home",
          attachmentIndex: 0,
          originTaskId: "conv_loop_2",
        },
        groupId: "g_2",
        payload: {},
      },
    };
    const layout = {
      ...base,
      spaces: [...base.spaces, tripSpace],
      widgets: [byBoundLoop, byOriginTask],
    };
    const runningLoops = [
      { id: "conv_loop_1", title: "Morning Digest", scheduled: true },
      { id: "conv_loop_2", title: "Flight Watch", scheduled: true },
      { id: "conv_loop_3", title: "Unplaced Loop", scheduled: true },
    ];
    const resolved = resolveHomeWidgets(layout, runningLoops);
    const homeLoops = (resolved.get(base.spaces[0]!.id) ?? []).filter(
      (w) => w.loopId !== undefined
    );
    expect(homeLoops.map((w) => w.loopId)).toEqual(["conv_loop_3"]);
  });
});
