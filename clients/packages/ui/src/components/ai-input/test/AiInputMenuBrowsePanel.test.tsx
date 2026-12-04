import { act, fireEvent, render, screen, waitFor } from "@comma/test-utils/render";
import userEvent from "@testing-library/user-event";
import { setInteractionModality } from "react-aria/private/interactions/useFocusVisible";
import { afterEach, describe, expect, it, vi } from "vitest";
import { installUiClock } from "../../../clock";
import { createVirtualUiClock } from "../../../clock/virtual";
import { motionDuration } from "../../../tokens";
import { AiInputMenuBrowsePanel } from "../menu/AiInputMenuBrowsePanel";
import type { AiInputMenuBrowse, AiInputMenuGroup } from "../richText";

const first = { id: "a1", label: "a1.txt" };
const selected = { id: "b1", label: "b1.txt" };
function view(groups: AiInputMenuGroup[], loadMore = vi.fn()) {
  const browse: AiInputMenuBrowse = {
    label: "More",
    title: "Drive",
    searchPlaceholder: "Search",
    emptyLabel: "Empty",
    noResultsLabel: "No matches",
    groups,
    prefiltered: true,
    onLoadMore: loadMore,
  };
  return (
    <AiInputMenuBrowsePanel
      backLabel="Back"
      browse={browse}
      focusOnMount
      group={{ id: "drive", items: [] }}
      initialQuery=""
      listId="files"
      onBack={() => {}}
      onBlur={() => {}}
      onSelectItem={() => {}}
      optionId={(id) => id}
      searchingLabel="Searching"
    />
  );
}

describe("remote browse pagination", () => {
  it("keeps keyboard selection on the same file when another folder gains rows", () => {
    const groups = [
      { id: "a", items: [first] },
      { id: "b", items: [selected] },
    ];
    const rendered = render(view(groups));
    fireEvent.keyDown(screen.getByRole("combobox"), { key: "ArrowDown" });
    expect(screen.getByRole("option", { name: "b1.txt" })).toHaveAttribute(
      "aria-selected",
      "true"
    );
    rendered.rerender(
      view([{ id: "a", items: [first, { id: "a2", label: "a2.txt" }] }, groups[1]!])
    );
    expect(screen.getByRole("option", { name: "b1.txt" })).toHaveAttribute(
      "aria-selected",
      "true"
    );
  });

  it("requests another page from the last keyboard option", () => {
    const loadMore = vi.fn();
    render(view([{ id: "a", items: [first] }], loadMore));
    fireEvent.keyDown(screen.getByRole("combobox"), { key: "ArrowDown" });
    expect(loadMore).toHaveBeenCalledOnce();
    expect(screen.getByRole("option", { name: "a1.txt" })).toHaveAttribute(
      "aria-selected",
      "true"
    );
  });

  it("shows what arrives behind an open row, and tells it the row opened", () => {
    const onQueryChange = vi.fn();
    const behind = (rows: string[]): AiInputMenuBrowse => ({
      compact: true,
      label: "Row",
      title: "Row",
      searchPlaceholder: "Search",
      emptyLabel: "Empty",
      noResultsLabel: "No matches",
      onQueryChange,
      groups: [{ id: "behind", items: rows.map((id) => ({ id, label: id })) }],
    });
    const panel = (rows: string[]) => {
      const browse: AiInputMenuBrowse = {
        label: "More",
        title: "Outer",
        searchPlaceholder: "Search",
        emptyLabel: "Empty",
        noResultsLabel: "No matches",
        groups: [
          { id: "rows", items: [{ id: "row", label: "Row", browse: behind(rows) }] },
        ],
      };
      return (
        <AiInputMenuBrowsePanel
          backLabel="Back"
          browse={browse}
          focusOnMount
          group={{ id: "outer", items: [], browse }}
          initialQuery=""
          listId="list"
          onBack={() => undefined}
          onBlur={() => undefined}
          onSelectItem={() => undefined}
          optionId={(id) => id}
          searchingLabel="Searching"
        />
      );
    };
    const { rerender } = render(panel(["whole"]));
    fireEvent.mouseDown(screen.getByText("Row"));
    expect(screen.getByText("whole")).toBeTruthy();
    expect(onQueryChange).toHaveBeenLastCalledWith("");

    rerender(panel(["whole", "amy"]));
    expect(screen.getByText("amy")).toBeTruthy();
  });
});

describe("row tooltips", () => {
  it("explains a row on mouse hover after typing, and leaves rows without a tooltip alone", async () => {
    const user = userEvent.setup();
    render(
      view([
        {
          id: "ways",
          items: [
            { id: "together", label: "Together", tooltip: "One task, both of you." },
            { id: "plain", label: "Plain" },
          ],
        },
      ])
    );

    // The menu opens from typing: the last interaction was the keyboard.
    setInteractionModality("keyboard");
    await user.hover(screen.getByRole("option", { name: "Plain" }));
    expect(screen.queryByRole("tooltip")).toBeNull();

    await user.unhover(screen.getByRole("option", { name: "Plain" }));
    await user.hover(screen.getByRole("option", { name: "Together" }));
    await waitFor(() =>
      expect(screen.getByRole("tooltip")).toHaveTextContent("One task, both of you.")
    );
    expect(screen.getByRole("tooltip")).toHaveAttribute("data-side", "right");
  });
});

const makeBrowse = (label: string, items: string[]): AiInputMenuBrowse => ({
  compact: true,
  label,
  title: label,
  searchPlaceholder: "Search",
  emptyLabel: "Empty",
  noResultsLabel: "No matches",
  groups: [{ id: `${label}-group`, items: items.map((id) => ({ id, label: id })) }],
});

describe("browse submenu safe triangle", () => {
  let restoreClock: (() => void) | null = null;

  afterEach(() => {
    restoreClock?.();
    restoreClock = null;
  });

  it("keeps the open submenu across steep Bresenham diagonals, releases on idle, and disarms on submenu entry", () => {
    const clock = createVirtualUiClock();
    restoreClock = installUiClock(clock);

    const browse: AiInputMenuBrowse = {
      label: "Models",
      title: "Models",
      searchPlaceholder: "Search",
      emptyLabel: "Empty",
      noResultsLabel: "No matches",
      groups: [
        {
          id: "models",
          items: [
            {
              id: "share",
              label: "Share",
              browse: makeBrowse("Share", ["Copy link", "Embed"]),
            },
            { id: "move", label: "Move to", browse: makeBrowse("Move to", ["Inbox"]) },
          ],
        },
      ],
    };

    render(
      <AiInputMenuBrowsePanel
        backLabel="Back"
        browse={browse}
        focusOnMount
        group={{ id: "outer", items: [], browse }}
        initialQuery=""
        listId="models"
        onBack={() => undefined}
        onBlur={() => undefined}
        onSelectItem={() => undefined}
        optionId={(id) => id}
        searchingLabel="Searching"
      />
    );

    const root = screen.getByTestId("ai-input-menu-browse");
    const shareRow = screen.getByRole("option", { name: "Share" });
    const moveRow = screen.getByRole("option", { name: "Move to" });

    root.getBoundingClientRect = () =>
      ({
        left: 100,
        right: 300,
        top: 100,
        bottom: 300,
        width: 200,
        height: 200,
        x: 100,
        y: 100,
        toJSON: () => {},
      }) as DOMRect;
    shareRow.getBoundingClientRect = () =>
      ({
        left: 104,
        right: 296,
        top: 140,
        bottom: 172,
        width: 192,
        height: 32,
        x: 104,
        y: 140,
        toJSON: () => {},
      }) as DOMRect;
    moveRow.getBoundingClientRect = () =>
      ({
        left: 104,
        right: 296,
        top: 172,
        bottom: 204,
        width: 192,
        height: 32,
        x: 104,
        y: 172,
        toJSON: () => {},
      }) as DOMRect;

    // Move across Share row to open Share submenu via pointer
    fireEvent.pointerMove(shareRow, { clientX: 160, clientY: 156 });
    fireEvent.pointerMove(shareRow, { clientX: 180, clientY: 156 });
    expect(screen.getByText("Embed")).toBeTruthy();

    const submenuPanel = screen.getByText("Embed").closest(".comma-ai-input-menu")!;
    submenuPanel.getBoundingClientRect = () =>
      ({
        left: 300,
        right: 520,
        top: 136,
        bottom: 300,
        width: 220,
        height: 164,
        x: 300,
        y: 136,
        toJSON: () => {},
      }) as DOMRect;

    // Diagonal sweep across Move to including a 1px vertical Bresenham step
    fireEvent.pointerMove(shareRow, { clientX: 192, clientY: 166 });
    fireEvent.pointerMove(shareRow, { clientX: 200, clientY: 171 });
    fireEvent.pointerMove(moveRow, { clientX: 200, clientY: 172 });
    fireEvent.pointerMove(moveRow, { clientX: 210, clientY: 184 });
    fireEvent.pointerMove(moveRow, { clientX: 210, clientY: 185 });
    expect(screen.getByText("Embed")).toBeTruthy();
    expect(screen.queryByText("Inbox")).toBeNull();

    // Pausing motionless over Move to releases after submenuSafeAreaIdle
    act(() => {
      clock.advance(motionDuration.submenuSafeAreaIdle + 10);
    });
    expect(screen.getByText("Inbox")).toBeTruthy();

    // Re-open Share, enter submenu, then return directly to Move to -> switches immediately
    fireEvent.pointerMove(shareRow, { clientX: 180, clientY: 156 });
    expect(screen.getByText("Embed")).toBeTruthy();
    const reopenedPanel = screen.getByText("Embed").closest(".comma-ai-input-menu")!;
    reopenedPanel.getBoundingClientRect = () =>
      ({
        left: 300,
        right: 520,
        top: 136,
        bottom: 300,
        width: 220,
        height: 164,
        x: 300,
        y: 136,
        toJSON: () => {},
      }) as DOMRect;
    fireEvent.pointerEnter(reopenedPanel, { clientX: 340, clientY: 200 });
    fireEvent.pointerMove(moveRow, { clientX: 240, clientY: 188 });
    expect(screen.getByText("Inbox")).toBeTruthy();
  });

  it("cancels pending idle release when pointer leaves the shielded row onto non-option UI and ignores touch", () => {
    const clock = createVirtualUiClock();
    restoreClock = installUiClock(clock);

    const browse: AiInputMenuBrowse = {
      label: "Models",
      title: "Models",
      searchPlaceholder: "Search",
      emptyLabel: "Empty",
      noResultsLabel: "No matches",
      groups: [
        {
          id: "models",
          items: [
            {
              id: "share",
              label: "Share",
              browse: makeBrowse("Share", ["Copy link", "Embed"]),
            },
            { id: "move", label: "Move to", browse: makeBrowse("Move to", ["Inbox"]) },
          ],
        },
      ],
    };

    render(
      <AiInputMenuBrowsePanel
        backLabel="Back"
        browse={browse}
        focusOnMount
        group={{ id: "outer", items: [], browse }}
        initialQuery=""
        listId="models"
        onBack={() => undefined}
        onBlur={() => undefined}
        onSelectItem={() => undefined}
        optionId={(id) => id}
        searchingLabel="Searching"
      />
    );

    const root = screen.getByTestId("ai-input-menu-browse");
    const shareRow = screen.getByRole("option", { name: "Share" });
    const moveRow = screen.getByRole("option", { name: "Move to" });

    root.getBoundingClientRect = () =>
      ({
        left: 100,
        right: 300,
        top: 100,
        bottom: 300,
        width: 200,
        height: 200,
        x: 100,
        y: 100,
        toJSON: () => {},
      }) as DOMRect;
    shareRow.getBoundingClientRect = () =>
      ({
        left: 104,
        right: 296,
        top: 140,
        bottom: 172,
        width: 192,
        height: 32,
        x: 104,
        y: 140,
        toJSON: () => {},
      }) as DOMRect;
    moveRow.getBoundingClientRect = () =>
      ({
        left: 104,
        right: 296,
        top: 172,
        bottom: 204,
        width: 192,
        height: 32,
        x: 104,
        y: 172,
        toJSON: () => {},
      }) as DOMRect;

    fireEvent.pointerMove(shareRow, {
      clientX: 160,
      clientY: 156,
      pointerType: "mouse",
    });
    fireEvent.pointerMove(shareRow, {
      clientX: 180,
      clientY: 156,
      pointerType: "mouse",
    });
    expect(screen.getByText("Embed")).toBeTruthy();

    const submenuPanel = screen.getByText("Embed").closest(".comma-ai-input-menu")!;
    submenuPanel.getBoundingClientRect = () =>
      ({
        left: 300,
        right: 520,
        top: 136,
        bottom: 300,
        width: 220,
        height: 164,
        x: 300,
        y: 136,
        toJSON: () => {},
      }) as DOMRect;

    // Enter Move to diagonally inside the safe triangle (schedules dwell timer)
    fireEvent.pointerMove(moveRow, {
      clientX: 215,
      clientY: 188,
      pointerType: "mouse",
    });
    expect(screen.getByText("Embed")).toBeTruthy();
    expect(screen.queryByText("Inbox")).toBeNull();

    // Pointer leaves Move to onto search input / non-option area inside root
    fireEvent.pointerLeave(moveRow, {
      clientX: 150,
      clientY: 115,
      pointerType: "mouse",
    });
    act(() => {
      clock.advance(motionDuration.submenuSafeAreaIdle + 50);
    });
    // Must not ghost-open Move to after leaving the row
    expect(screen.getByText("Embed")).toBeTruthy();
    expect(screen.queryByText("Inbox")).toBeNull();

    // Touch pointermove does not arm mouse safe-area dwell timers
    fireEvent.pointerMove(moveRow, {
      clientX: 225,
      clientY: 190,
      pointerType: "touch",
    });
    act(() => {
      clock.advance(motionDuration.submenuSafeAreaIdle + 50);
    });
    expect(screen.getByText("Embed")).toBeTruthy();
    expect(screen.queryByText("Inbox")).toBeNull();

    // Moving mouse outside the triangle switches immediately
    fireEvent.pointerMove(moveRow, {
      clientX: 160,
      clientY: 190,
      pointerType: "mouse",
    });
    expect(screen.getByText("Inbox")).toBeTruthy();
  });
});
