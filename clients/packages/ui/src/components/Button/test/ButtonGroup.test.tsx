import { act, render, screen } from "@comma/test-utils/render";
import userEvent from "@testing-library/user-event";
import { afterEach, describe, expect, it, vi } from "vitest";
import { ButtonGroup } from "../ButtonGroup";

const makeRect = (
  left: number,
  top: number,
  width: number,
  height: number
): DOMRect => ({
  bottom: top + height,
  height,
  left,
  right: left + width,
  toJSON: () => ({}),
  top,
  width,
  x: left,
  y: top,
});

function installSegmentedGeometry(
  track: HTMLElement,
  buttonRects: Record<string, DOMRect>,
  trackRect: DOMRect = makeRect(10, 20, 240, 36)
) {
  vi.spyOn(track, "getBoundingClientRect").mockReturnValue(trackRect);
  Object.defineProperty(track, "offsetWidth", {
    configurable: true,
    value: trackRect.width,
  });
  Object.defineProperty(track, "offsetHeight", {
    configurable: true,
    value: trackRect.height,
  });

  for (const button of track.querySelectorAll<HTMLButtonElement>("button")) {
    const label = button.textContent?.trim() ?? "";
    const rect = buttonRects[label];
    if (rect) {
      vi.spyOn(button, "getBoundingClientRect").mockReturnValue(rect);
    }
  }
}

const getPressed = (name: string) =>
  Array.from(screen.getByRole("group", { name }).querySelectorAll("button"), (b) =>
    b.getAttribute("aria-pressed")
  );

describe("ButtonGroup segmented indicator", () => {
  afterEach(() => {
    vi.restoreAllMocks();
    vi.unstubAllGlobals();
  });

  it("snaps on mount, animates on selection change, and only snaps on real resize", async () => {
    const user = userEvent.setup();
    const callbacks: ResizeObserverCallback[] = [];
    class FakeResizeObserver {
      callback: ResizeObserverCallback;
      constructor(callback: ResizeObserverCallback) {
        this.callback = callback;
        callbacks.push(callback);
      }
      disconnect() {}
      observe() {}
      unobserve() {}
    }
    vi.stubGlobal("ResizeObserver", FakeResizeObserver);

    const items = [
      { id: "all", label: "All" },
      { id: "collab", label: "Collaborations" },
      { id: "req", label: "Requests" },
    ];
    const rects: Record<string, DOMRect> = {
      All: makeRect(12, 22, 48, 32),
      Collaborations: makeRect(64, 22, 112, 32),
      Requests: makeRect(180, 22, 68, 32),
    };

    const { rerender } = render(
      <ButtonGroup aria-label="Filter" items={items} value="all" variant="segmented" />
    );

    const track = screen.getByRole("group", { name: "Filter" });
    const indicator = track.querySelector<HTMLElement>(
      '[data-slot="segmented-indicator"]'
    );
    expect(indicator).not.toBeNull();

    // Provide real layout geometry and trigger initial measurement via rerender + resize.
    installSegmentedGeometry(track, rects);
    act(() => {
      callbacks.at(-1)?.([], {} as ResizeObserver);
    });

    expect(indicator).toHaveAttribute("data-ready", "true");
    expect(indicator).toHaveAttribute("data-animate", "false");
    expect(indicator?.style.getPropertyValue("--segmented-x")).toBe("2px");
    expect(indicator?.style.getPropertyValue("--segmented-w")).toBe("48px");
    expect(indicator?.style.getPropertyValue("--segmented-h")).toBe("32px");

    // Changing selection moves the indicator with animation enabled.
    rerender(
      <ButtonGroup aria-label="Filter" items={items} value="req" variant="segmented" />
    );
    expect(indicator).toHaveAttribute("data-animate", "true");
    expect(indicator?.style.getPropertyValue("--segmented-x")).toBe("170px");
    expect(indicator?.style.getPropertyValue("--segmented-w")).toBe("68px");

    // Initial ResizeObserver callback with unchanged geometry must NOT kill the slide.
    act(() => {
      callbacks.at(-1)?.([], {} as ResizeObserver);
    });
    expect(indicator).toHaveAttribute("data-animate", "true");

    // An actual layout shift snaps immediately without animating.
    rects.Requests = makeRect(190, 22, 74, 32);
    installSegmentedGeometry(track, rects);
    act(() => {
      callbacks.at(-1)?.([], {} as ResizeObserver);
    });
    expect(indicator).toHaveAttribute("data-animate", "false");
    expect(indicator?.style.getPropertyValue("--segmented-x")).toBe("180px");
    expect(indicator?.style.getPropertyValue("--segmented-w")).toBe("74px");

    // Sibling label width growth that shifts the active item without changing value
    // must immediately realign the indicator without animating.
    const nextItems = [
      { id: "all", label: "All (10)" },
      { id: "collab", label: "Collaborations" },
      { id: "req", label: "Requests" },
    ];
    rects["All (10)"] = makeRect(12, 22, 68, 32);
    rects.Collaborations = makeRect(84, 22, 112, 32);
    rects.Requests = makeRect(200, 22, 74, 32);
    installSegmentedGeometry(track, rects);
    rerender(
      <ButtonGroup
        aria-label="Filter"
        items={nextItems}
        value="req"
        variant="segmented"
      />
    );
    expect(indicator).toHaveAttribute("data-animate", "false");
    expect(indicator?.style.getPropertyValue("--segmented-x")).toBe("190px");
    expect(indicator?.style.getPropertyValue("--segmented-w")).toBe("74px");

    // Uncontrolled segmented ButtonGroup tracks selection and slides on click.
    const onChange = vi.fn();
    const uncontrolled = render(
      <ButtonGroup
        aria-label="Uncontrolled"
        defaultValue="all"
        items={items}
        onChange={onChange}
        variant="segmented"
      />
    );
    const uTrack = screen.getByRole("group", { name: "Uncontrolled" });
    const uIndicator = uTrack.querySelector<HTMLElement>(
      '[data-slot="segmented-indicator"]'
    );
    installSegmentedGeometry(uTrack, {
      All: makeRect(12, 22, 48, 32),
      Collaborations: makeRect(64, 22, 112, 32),
      Requests: makeRect(180, 22, 68, 32),
    });
    act(() => {
      callbacks.at(-1)?.([], {} as ResizeObserver);
    });
    expect(uIndicator).toHaveAttribute("data-animate", "false");

    await user.click(uTrack.querySelectorAll<HTMLButtonElement>("button")[1]!);
    expect(onChange).toHaveBeenCalledWith("collab");
    expect(uIndicator).toHaveAttribute("data-animate", "true");
    expect(uIndicator?.style.getPropertyValue("--segmented-x")).toBe("54px");
    expect(uIndicator?.style.getPropertyValue("--segmented-w")).toBe("112px");
    uncontrolled.unmount();
  });

  it("does not render a segmented indicator for the outline variant", () => {
    render(
      <ButtonGroup
        aria-label="Outline"
        items={[
          { id: "a", label: "A" },
          { id: "b", label: "B" },
        ]}
        value="a"
        variant="outline"
      />
    );

    const group = screen.getByRole("group", { name: "Outline" });
    expect(group.querySelector('[data-slot="segmented-indicator"]')).toBeNull();
  });

  it("falls back to the first item when an uncontrolled ButtonGroup removes the selected item", async () => {
    const user = userEvent.setup();
    const initialItems = [
      { id: "a", label: "A" },
      { id: "b", label: "B" },
      { id: "c", label: "C" },
    ];
    const { rerender } = render(
      <ButtonGroup aria-label="Dynamic" items={initialItems} variant="segmented" />
    );

    expect(getPressed("Dynamic")).toEqual(["true", "false", "false"]);

    // Removing the default first item falls back to the new first item.
    rerender(
      <ButtonGroup
        aria-label="Dynamic"
        items={[
          { id: "b", label: "B" },
          { id: "c", label: "C" },
        ]}
        variant="segmented"
      />
    );
    expect(getPressed("Dynamic")).toEqual(["true", "false"]);

    // Selecting "c" then removing it falls back to "b".
    await user.click(screen.getByRole("button", { name: "C" }));
    expect(getPressed("Dynamic")).toEqual(["false", "true"]);

    rerender(
      <ButtonGroup
        aria-label="Dynamic"
        items={[{ id: "b", label: "B" }]}
        variant="segmented"
      />
    );
    expect(getPressed("Dynamic")).toEqual(["true"]);
  });

  it("strips button press scale so the indicator measures untransformed layout bounds", () => {
    const items = [
      { id: "all", label: "All" },
      { id: "collab", label: "Collaborations" },
    ];
    const { rerender } = render(
      <ButtonGroup aria-label="Scaled" items={items} value="all" variant="segmented" />
    );
    const track = screen.getByRole("group", { name: "Scaled" });
    const indicator = track.querySelector<HTMLElement>(
      '[data-slot="segmented-indicator"]'
    );
    const collabButton = track.querySelectorAll<HTMLButtonElement>("button")[1]!;

    // Simulate a 126.55px button scaled around its center by 0.98 during press:
    // rendered width = 124.019px, rendered left shifted inward by 1.2655px.
    const unscaledLeft = 64;
    const unscaledWidth = 126.55;
    const unscaledHeight = 28;
    const scale = 0.98;
    installSegmentedGeometry(track, {
      All: makeRect(12, 22, 48, 28),
      Collaborations: makeRect(
        unscaledLeft + (unscaledWidth / 2) * (1 - scale),
        22 + (unscaledHeight / 2) * (1 - scale),
        unscaledWidth * scale,
        unscaledHeight * scale
      ),
    });
    const origGetComputedStyle = window.getComputedStyle.bind(window);
    vi.spyOn(window, "getComputedStyle").mockImplementation((el) => {
      const style = origGetComputedStyle(el);
      if (el === collabButton) {
        return new Proxy(style, {
          get(target, prop) {
            if (prop === "scale") return "0.98";
            if (prop === "transformOrigin") return "63.275px 14px";
            return Reflect.get(target, prop);
          },
        });
      }
      return style;
    });

    rerender(
      <ButtonGroup
        aria-label="Scaled"
        items={items}
        value="collab"
        variant="segmented"
      />
    );

    expect(
      Number.parseFloat(indicator?.style.getPropertyValue("--segmented-x") ?? "0")
    ).toBeCloseTo(unscaledLeft - 10, 2);
    expect(
      Number.parseFloat(indicator?.style.getPropertyValue("--segmented-w") ?? "0")
    ).toBeCloseTo(unscaledWidth, 2);
    expect(
      Number.parseFloat(indicator?.style.getPropertyValue("--segmented-h") ?? "0")
    ).toBeCloseTo(unscaledHeight, 2);
  });
});
