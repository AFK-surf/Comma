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

  it("accounts for small CSS scale on an ancestor or container without losing 1px", () => {
    const items = [
      { id: "a", label: "Alpha" },
      { id: "b", label: "Beta" },
    ];

    const origGetComputedStyle = window.getComputedStyle.bind(window);
    const mockStyle = (
      targetEl: HTMLElement,
      overrides: Partial<Pick<CSSStyleDeclaration, "scale" | "transform">>
    ) => {
      vi.spyOn(window, "getComputedStyle").mockImplementation((el) => {
        const style = origGetComputedStyle(el);
        if (el === targetEl) {
          return new Proxy(style, {
            get(target, prop) {
              if (prop === "scale" && overrides.scale !== undefined) {
                return overrides.scale;
              }
              if (prop === "transform" && overrides.transform !== undefined) {
                return overrides.transform;
              }
              return Reflect.get(target, prop);
            },
          });
        }
        return style;
      });
    };

    const installSmallScaledTrack = (
      track: HTMLElement,
      rectWidth: number,
      rectHeight: number,
      offsetWidth: number,
      offsetHeight: number
    ) => {
      const rect = makeRect(10, 20, rectWidth, rectHeight);
      installSegmentedGeometry(track, { Alpha: rect, Beta: rect }, rect);
      Object.defineProperty(track, "offsetWidth", {
        configurable: true,
        value: offsetWidth,
      });
      Object.defineProperty(track, "offsetHeight", {
        configurable: true,
        value: offsetHeight,
      });
    };

    // 1. Ancestor scaled by matrix(0.99, 0, 0, 0.99, 0, 0): |99 - 100| === 1,
    //    which previously fell back to containerScaleX = 1.
    const ancestorCase = render(
      <div data-testid="dialog-shell">
        <ButtonGroup
          aria-label="Ancestor scaled"
          items={items}
          value="a"
          variant="segmented"
        />
      </div>
    );
    const shell = screen.getByTestId("dialog-shell");
    const ancestorTrack = screen.getByRole("group", { name: "Ancestor scaled" });
    const ancestorIndicator = ancestorTrack.querySelector<HTMLElement>(
      '[data-slot="segmented-indicator"]'
    );
    installSmallScaledTrack(ancestorTrack, 99, 31.68, 100, 32);
    mockStyle(shell, { transform: "matrix(0.99, 0, 0, 0.99, 0, 0)" });
    ancestorCase.rerender(
      <div data-testid="dialog-shell">
        <ButtonGroup
          aria-label="Ancestor scaled"
          items={items}
          value="b"
          variant="segmented"
        />
      </div>
    );
    expect(ancestorIndicator?.style.getPropertyValue("--segmented-x")).toBe("0px");
    expect(ancestorIndicator?.style.getPropertyValue("--segmented-y")).toBe("0px");
    expect(ancestorIndicator?.style.getPropertyValue("--segmented-w")).toBe("100px");
    expect(ancestorIndicator?.style.getPropertyValue("--segmented-h")).toBe("32px");
    ancestorCase.unmount();
    vi.restoreAllMocks();

    // 2. Container itself scaled via CSS `scale: 0.99`.
    const containerCase = render(
      <ButtonGroup
        aria-label="Container scaled"
        items={items}
        value="a"
        variant="segmented"
      />
    );
    const containerTrack = screen.getByRole("group", { name: "Container scaled" });
    const containerIndicator = containerTrack.querySelector<HTMLElement>(
      '[data-slot="segmented-indicator"]'
    );
    installSmallScaledTrack(containerTrack, 99, 31.68, 100, 32);
    mockStyle(containerTrack, { scale: "0.99" });
    containerCase.rerender(
      <ButtonGroup
        aria-label="Container scaled"
        items={items}
        value="b"
        variant="segmented"
      />
    );
    expect(containerIndicator?.style.getPropertyValue("--segmented-x")).toBe("0px");
    expect(containerIndicator?.style.getPropertyValue("--segmented-y")).toBe("0px");
    expect(containerIndicator?.style.getPropertyValue("--segmented-w")).toBe("100px");
    expect(containerIndicator?.style.getPropertyValue("--segmented-h")).toBe("32px");
    containerCase.unmount();
    vi.restoreAllMocks();

    // 3. Unscaled container with sub-pixel offsetWidth rounding keeps scale = 1.
    const unscaledCase = render(
      <ButtonGroup
        aria-label="Subpixel unscaled"
        items={items}
        value="a"
        variant="segmented"
      />
    );
    const unscaledTrack = screen.getByRole("group", { name: "Subpixel unscaled" });
    const unscaledIndicator = unscaledTrack.querySelector<HTMLElement>(
      '[data-slot="segmented-indicator"]'
    );
    installSmallScaledTrack(unscaledTrack, 100.4, 32.4, 100, 32);
    unscaledCase.rerender(
      <ButtonGroup
        aria-label="Subpixel unscaled"
        items={items}
        value="b"
        variant="segmented"
      />
    );
    expect(unscaledIndicator?.style.getPropertyValue("--segmented-x")).toBe("0px");
    expect(unscaledIndicator?.style.getPropertyValue("--segmented-y")).toBe("0px");
    expect(unscaledIndicator?.style.getPropertyValue("--segmented-w")).toBe("100.4px");
    expect(unscaledIndicator?.style.getPropertyValue("--segmented-h")).toBe("32.4px");
    unscaledCase.unmount();
  });

  it("handles mixed zoom, non-decomposable transforms, display:contents, and Shadow DOM slots", () => {
    const items = [
      { id: "a", label: "Alpha" },
      { id: "b", label: "Beta" },
    ];
    const origGetComputedStyle = window.getComputedStyle.bind(window);
    const mockStyles = (
      overridesByEl: Map<
        Element,
        Partial<
          Pick<
            CSSStyleDeclaration,
            "display" | "rotate" | "scale" | "transform" | "zoom"
          >
        >
      >
    ) => {
      vi.spyOn(window, "getComputedStyle").mockImplementation((el) => {
        const style = origGetComputedStyle(el);
        const overrides = overridesByEl.get(el);
        if (!overrides) return style;
        return new Proxy(style, {
          get(target, prop) {
            if (typeof prop === "string" && prop in overrides) {
              return overrides[prop as keyof typeof overrides];
            }
            return Reflect.get(target, prop);
          },
        });
      });
    };

    const installTrack = (
      track: HTMLElement,
      rectW: number,
      rectH: number,
      offsetW = 100,
      offsetH = 32
    ) => {
      const rect = makeRect(10, 20, rectW, rectH);
      installSegmentedGeometry(track, { Alpha: rect, Beta: rect }, rect);
      Object.defineProperty(track, "offsetWidth", {
        configurable: true,
        value: offsetW,
      });
      Object.defineProperty(track, "offsetHeight", {
        configurable: true,
        value: offsetH,
      });
    };

    // 1. Parent zoom: 1.25 + track scale: 0.99 => combined scale 1.2375, width stays 100px.
    const zoomCase = render(
      <div data-testid="zoom-parent">
        <ButtonGroup
          aria-label="Zoom mixed"
          items={items}
          value="a"
          variant="segmented"
        />
      </div>
    );
    const zoomParent = screen.getByTestId("zoom-parent");
    const zoomTrack = screen.getByRole("group", { name: "Zoom mixed" });
    const zoomIndicator = zoomTrack.querySelector<HTMLElement>(
      '[data-slot="segmented-indicator"]'
    );
    installTrack(zoomTrack, 123.75, 39.6);
    mockStyles(
      new Map<Element, Partial<CSSStyleDeclaration>>([
        [zoomParent, { zoom: "1.25" }],
        [zoomTrack, { scale: "0.99" }],
      ])
    );
    zoomCase.rerender(
      <div data-testid="zoom-parent">
        <ButtonGroup
          aria-label="Zoom mixed"
          items={items}
          value="b"
          variant="segmented"
        />
      </div>
    );
    expect(
      Number.parseFloat(zoomIndicator?.style.getPropertyValue("--segmented-w") ?? "0")
    ).toBeCloseTo(100, 2);
    expect(
      Number.parseFloat(zoomIndicator?.style.getPropertyValue("--segmented-h") ?? "0")
    ).toBeCloseTo(32, 2);
    zoomCase.unmount();
    vi.restoreAllMocks();

    // 2. Parent rotation + track scale: 0.99 => whole chain falls back to baseline ratio.
    const rotateCase = render(
      <div data-testid="rotate-parent">
        <ButtonGroup
          aria-label="Rotated ancestor"
          items={items}
          value="a"
          variant="segmented"
        />
      </div>
    );
    const rotateParent = screen.getByTestId("rotate-parent");
    const rotateTrack = screen.getByRole("group", { name: "Rotated ancestor" });
    const rotateIndicator = rotateTrack.querySelector<HTMLElement>(
      '[data-slot="segmented-indicator"]'
    );
    installTrack(rotateTrack, 103.8648, 63.6279);
    mockStyles(
      new Map<Element, Partial<CSSStyleDeclaration>>([
        [rotateParent, { transform: "matrix(0.9397, 0.342, -0.342, 0.9397, 0, 0)" }],
        [rotateTrack, { scale: "0.99" }],
      ])
    );
    rotateCase.rerender(
      <div data-testid="rotate-parent">
        <ButtonGroup
          aria-label="Rotated ancestor"
          items={items}
          value="b"
          variant="segmented"
        />
      </div>
    );
    expect(
      Number.parseFloat(rotateIndicator?.style.getPropertyValue("--segmented-w") ?? "0")
    ).toBeCloseTo(100, 2);
    expect(
      Number.parseFloat(rotateIndicator?.style.getPropertyValue("--segmented-h") ?? "0")
    ).toBeCloseTo(32, 2);
    rotateCase.unmount();
    vi.restoreAllMocks();

    // 3. Parent negative scale + track scale: 0.99 => whole chain falls back to baseline ratio.
    const negCase = render(
      <div data-testid="neg-parent">
        <ButtonGroup
          aria-label="Negative scale ancestor"
          items={items}
          value="a"
          variant="segmented"
        />
      </div>
    );
    const negParent = screen.getByTestId("neg-parent");
    const negTrack = screen.getByRole("group", { name: "Negative scale ancestor" });
    const negIndicator = negTrack.querySelector<HTMLElement>(
      '[data-slot="segmented-indicator"]'
    );
    installTrack(negTrack, 148.5, 31.68);
    mockStyles(
      new Map<Element, Partial<CSSStyleDeclaration>>([
        [negParent, { transform: "matrix(-1.5, 0, 0, 1, 0, 0)" }],
        [negTrack, { scale: "0.99" }],
      ])
    );
    negCase.rerender(
      <div data-testid="neg-parent">
        <ButtonGroup
          aria-label="Negative scale ancestor"
          items={items}
          value="b"
          variant="segmented"
        />
      </div>
    );
    expect(
      Number.parseFloat(negIndicator?.style.getPropertyValue("--segmented-w") ?? "0")
    ).toBeCloseTo(100, 2);
    negCase.unmount();
    vi.restoreAllMocks();

    // 4. display: contents parent skips scale: 0.99 while keeping zoom: 1.25.
    const contentsCase = render(
      <div data-testid="contents-parent">
        <ButtonGroup
          aria-label="Display contents"
          items={items}
          value="a"
          variant="segmented"
        />
      </div>
    );
    const contentsParent = screen.getByTestId("contents-parent");
    const contentsTrack = screen.getByRole("group", { name: "Display contents" });
    const contentsIndicator = contentsTrack.querySelector<HTMLElement>(
      '[data-slot="segmented-indicator"]'
    );
    installTrack(contentsTrack, 125, 40);
    mockStyles(
      new Map<Element, Partial<CSSStyleDeclaration>>([
        [contentsParent, { display: "contents", scale: "0.99", zoom: "1.25" }],
      ])
    );
    contentsCase.rerender(
      <div data-testid="contents-parent">
        <ButtonGroup
          aria-label="Display contents"
          items={items}
          value="b"
          variant="segmented"
        />
      </div>
    );
    expect(
      Number.parseFloat(
        contentsIndicator?.style.getPropertyValue("--segmented-w") ?? "0"
      )
    ).toBeCloseTo(100, 2);
    expect(
      Number.parseFloat(
        contentsIndicator?.style.getPropertyValue("--segmented-h") ?? "0"
      )
    ).toBeCloseTo(32, 2);
    contentsCase.unmount();
    vi.restoreAllMocks();

    // 5. Track projected into a Shadow DOM <slot> wrapped by a scaled shadow element.
    const host = document.createElement("div");
    document.body.appendChild(host);
    const shadow = host.attachShadow({ mode: "open" });
    const shadowWrapper = document.createElement("div");
    const slot = document.createElement("slot");
    shadowWrapper.appendChild(slot);
    shadow.appendChild(shadowWrapper);

    const slotCase = render(
      <ButtonGroup
        aria-label="Slotted track"
        items={items}
        value="a"
        variant="segmented"
      />,
      { container: host }
    );
    const slotTrack = screen.getByRole("group", { name: "Slotted track" });
    const slotIndicator = slotTrack.querySelector<HTMLElement>(
      '[data-slot="segmented-indicator"]'
    );
    expect(slotTrack.assignedSlot).toBe(slot);
    installTrack(slotTrack, 99, 31.68);
    mockStyles(
      new Map<Element, Partial<CSSStyleDeclaration>>([
        [shadowWrapper, { scale: "0.99" }],
      ])
    );
    slotCase.rerender(
      <ButtonGroup
        aria-label="Slotted track"
        items={items}
        value="b"
        variant="segmented"
      />
    );
    expect(slotIndicator?.style.getPropertyValue("--segmented-w")).toBe("100px");
    expect(slotIndicator?.style.getPropertyValue("--segmented-h")).toBe("32px");
    slotCase.unmount();
    host.remove();
  });

  it("falls back to baseline ratio on ancestor perspective or geometry mismatch", () => {
    const items = [
      { id: "a", label: "Alpha" },
      { id: "b", label: "Beta" },
    ];
    const origGetComputedStyle = window.getComputedStyle.bind(window);
    const mockStyles = (
      overridesByEl: Map<
        Element,
        Partial<Pick<CSSStyleDeclaration, "perspective" | "scale">>
      >
    ) => {
      vi.spyOn(window, "getComputedStyle").mockImplementation((el) => {
        const style = origGetComputedStyle(el);
        const overrides = overridesByEl.get(el);
        if (!overrides) return style;
        return new Proxy(style, {
          get(target, prop) {
            if (typeof prop === "string" && prop in overrides) {
              return overrides[prop as keyof typeof overrides];
            }
            return Reflect.get(target, prop);
          },
        });
      });
    };

    const installTrack = (track: HTMLElement, rectW: number, rectH: number) => {
      const rect = makeRect(10, 20, rectW, rectH);
      installSegmentedGeometry(track, { Alpha: rect, Beta: rect }, rect);
      Object.defineProperty(track, "offsetWidth", { configurable: true, value: 100 });
      Object.defineProperty(track, "offsetHeight", { configurable: true, value: 32 });
    };

    // 1. Ancestor CSS `perspective: 200px` + track `scale: 0.99` falls back cleanly.
    const perspCase = render(
      <div data-testid="persp-parent">
        <ButtonGroup
          aria-label="Perspective ancestor"
          items={items}
          value="a"
          variant="segmented"
        />
      </div>
    );
    const perspParent = screen.getByTestId("persp-parent");
    const perspTrack = screen.getByRole("group", { name: "Perspective ancestor" });
    const perspIndicator = perspTrack.querySelector<HTMLElement>(
      '[data-slot="segmented-indicator"]'
    );
    installTrack(perspTrack, 123.75, 39.6);
    mockStyles(
      new Map<Element, Partial<CSSStyleDeclaration>>([
        [perspParent, { perspective: "200px" }],
        [perspTrack, { scale: "0.99" }],
      ])
    );
    perspCase.rerender(
      <div data-testid="persp-parent">
        <ButtonGroup
          aria-label="Perspective ancestor"
          items={items}
          value="b"
          variant="segmented"
        />
      </div>
    );
    expect(
      Number.parseFloat(perspIndicator?.style.getPropertyValue("--segmented-w") ?? "0")
    ).toBeCloseTo(100, 2);
    perspCase.unmount();
    vi.restoreAllMocks();

    // 2. Unknown external scaling causing rect vs offset * ancestorScale mismatch
    //    falls back to baseline ratio even without `perspective`.
    const mismatchCase = render(
      <ButtonGroup
        aria-label="Mismatched scale"
        items={items}
        value="a"
        variant="segmented"
      />
    );
    const mismatchTrack = screen.getByRole("group", { name: "Mismatched scale" });
    const mismatchIndicator = mismatchTrack.querySelector<HTMLElement>(
      '[data-slot="segmented-indicator"]'
    );
    installTrack(mismatchTrack, 125, 31.68);
    mockStyles(
      new Map<Element, Partial<CSSStyleDeclaration>>([
        [mismatchTrack, { scale: "0.99" }],
      ])
    );
    mismatchCase.rerender(
      <ButtonGroup
        aria-label="Mismatched scale"
        items={items}
        value="b"
        variant="segmented"
      />
    );
    expect(
      Number.parseFloat(
        mismatchIndicator?.style.getPropertyValue("--segmented-w") ?? "0"
      )
    ).toBeCloseTo(100, 2);
    expect(mismatchIndicator?.style.getPropertyValue("--segmented-h")).toBe("32px");
    mismatchCase.unmount();
  });
});
