import { stubProperty } from "@comma/test-utils/stub-property";
import { act, fireEvent, render, screen } from "@testing-library/react";
import { installUiClock, type UiClock } from "@comma/ui/clock";
import { createVirtualUiClock, type VirtualUiClock } from "@comma/ui/clock/virtual";
import {
  CIR_FORMAT,
  CIR_VERSION,
  type CirPayload,
  type DeclarativeUiPayload,
} from "@comma/chat-contract/dynamic-ui-view";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { DeclarativeUiView } from "../DeclarativeUiView";
import { RollingNumber, RollingNumberView, useRollingNumber } from "../RollingNumber";

function mockGlyphWidth(txt: string | null | undefined): number {
  const s = txt ?? "";
  if (s === "-US$") return 40;
  if (s === "$") return 12;
  if (s === ",") return 6;
  if (s === "80") return 24;
  if (s.length === 1 && s >= "0" && s <= "9") return 12;
  return 0;
}

function MetricWithUnit({ value, trigger }: { value: string; trigger: number }) {
  const handle = useRollingNumber({ value, trigger });
  return (
    <div>
      <RollingNumberView handle={handle} />
      <span data-testid="unit" ref={handle.trailRef}>
        USD
      </span>
    </div>
  );
}

let virtualClock: VirtualUiClock;
let restoreClock: () => void;
let activeAfterCount = 0;
let activeFrameCount = 0;

function installTrackedClock(): void {
  activeAfterCount = 0;
  activeFrameCount = 0;
  virtualClock = createVirtualUiClock();
  const tracked: UiClock = {
    now: () => virtualClock.now(),
    monotonic: () => virtualClock.monotonic(),
    after(ms, run) {
      activeAfterCount += 1;
      let alive = true;
      const cancel = virtualClock.after(ms, () => {
        if (alive) {
          alive = false;
          activeAfterCount -= 1;
        }
        run();
      });
      return () => {
        if (alive) {
          alive = false;
          activeAfterCount -= 1;
        }
        cancel();
      };
    },
    every: (ms, run) => virtualClock.every(ms, run),
    frame(run, view) {
      activeFrameCount += 1;
      let alive = true;
      const cancel = virtualClock.frame((t) => {
        if (alive) {
          alive = false;
          activeFrameCount -= 1;
        }
        run(t);
      }, view);
      return () => {
        if (alive) {
          alive = false;
          activeFrameCount -= 1;
        }
        cancel();
      };
    },
  };
  restoreClock = installUiClock(tracked);
}

beforeEach(() => {
  installTrackedClock();
});

afterEach(() => {
  restoreClock();
  vi.restoreAllMocks();
});

function makeHandlers() {
  return {
    onSaveState: vi.fn(),
    onRequest: vi.fn(),
    onOpenLink: vi.fn(),
    onError: vi.fn(),
  };
}

function makeHomeMetricsPayload(
  stars: number,
  delta: string,
  meeting: string,
  deltaGood = true
): DeclarativeUiPayload {
  return {
    version: 5,
    summary: "Home metrics",
    view: {
      type: "surface",
      children: [
        {
          type: "metric",
          label: "GitHub Stars",
          value: stars,
          unit: "star",
          delta: { value: delta, direction: "up", good: deltaGood },
        },
        {
          type: "metric",
          label: "Next meeting",
          value: meeting,
        },
      ],
    },
  };
}

function makeInteractiveAndTabbedPayload(stars: number): DeclarativeUiPayload {
  return {
    version: 5,
    summary: "Interactive metrics",
    state: { clicks: 0 },
    view: {
      type: "surface",
      children: [
        {
          type: "tabs",
          id: "main",
          items: [
            {
              id: "overview",
              label: "Overview",
              body: [
                {
                  type: "metric",
                  label: "GitHub Stars",
                  value: stars,
                },
                {
                  type: "metric",
                  label: "Clicks",
                  value: "{clicks}",
                },
                {
                  type: "button",
                  label: "+1 click",
                  action: { inc: "clicks", by: 1 },
                },
              ],
            },
            {
              id: "details",
              label: "Details",
              body: [{ type: "text", text: "Details pane" }],
            },
          ],
        },
      ],
    },
  };
}

function makeEachMetricsCirPayload(
  items: Array<{ label: string; value: number }>
): CirPayload {
  return {
    version: CIR_VERSION,
    format: CIR_FORMAT,
    summary: "List metrics",
    clock: "none",
    consts: [],
    data: { items },
    state: {},
    exprs: [
      ["data", "items"],
      ["get", ["item"], "label"],
      ["get", ["item"], "value"],
    ],
    handlers: [],
    root: 0,
    nodes: [
      {
        type: "Surface",
        props: {},
        children: [1],
      },
      {
        type: "Stack",
        props: {},
        each: { listExpr: 0, templateNode: 2 },
      },
      {
        type: "Metric",
        props: {
          label: { $expr: 1 },
          value: { $expr: 2 },
        },
      },
    ],
  };
}

describe("RollingNumber component & state machine", () => {
  it("cold mounts silently with 0 timers, 0 frames, and a single plain text node", () => {
    const { container } = render(
      <span>
        <RollingNumber value="2,380" />
      </span>
    );
    expect(container.textContent).toBe("2,380");
    expect(container.firstElementChild?.childNodes.length).toBe(1);
    expect(container.firstElementChild?.childNodes[0]?.nodeType).toBe(Node.TEXT_NODE);
    expect(activeAfterCount).toBe(0);
    expect(activeFrameCount).toBe(0);
  });

  it("holds old value for 2000ms, rolls only changed digits, and collapses back to a plain text node", () => {
    const { container, rerender } = render(
      <span>
        <RollingNumber value="2,373" />
      </span>
    );

    rerender(
      <span>
        <RollingNumber value="2,380" />
      </span>
    );

    // Immediately and at 1999ms: still holds old value as a single plain text node, 1 delay timer, 0 frames.
    expect(container.textContent).toBe("2,373");
    expect(activeAfterCount).toBe(1);
    expect(activeFrameCount).toBe(0);

    act(() => virtualClock.advance(1999));
    expect(container.textContent).toBe("2,373");
    expect(activeFrameCount).toBe(0);

    // At 2000ms: rolling begins; unchanged "2,3" stays static, only "7->8" and "3->0" roll.
    act(() => virtualClock.advance(1));
    expect(activeAfterCount).toBe(0);
    expect(activeFrameCount).toBe(1);
    expect(container.querySelector('[aria-label="2,380"]')).toBeTruthy();

    // Mid-animation at +200ms: still rolling, 0 delay timers, 1 frame loop.
    act(() => virtualClock.advance(200));
    expect(activeFrameCount).toBe(1);

    // Settled at +600ms: back to a single plain text node, 0 timers, 0 frames.
    act(() => virtualClock.advance(400));
    expect(container.textContent).toBe("2,380");
    expect(container.firstElementChild?.childNodes.length).toBe(1);
    expect(container.firstElementChild?.childNodes[0]?.nodeType).toBe(Node.TEXT_NODE);
    expect(activeAfterCount).toBe(0);
    expect(activeFrameCount).toBe(0);
  });

  it("handles 50 consecutive rapid refreshes without stacking or leaking timers", () => {
    const { container, rerender } = render(
      <span>
        <RollingNumber value="1,000" />
      </span>
    );

    for (let i = 1; i <= 50; i++) {
      rerender(
        <span>
          <RollingNumber value={`${1000 + i}`} />
        </span>
      );
      expect(activeAfterCount).toBeLessThanOrEqual(1);
      expect(activeFrameCount).toBe(0);
      act(() => virtualClock.advance(120));
    }

    // Still holding original old value before 2000ms elapses since last refresh.
    expect(container.textContent).toBe("1,000");
    expect(activeAfterCount).toBe(1);

    act(() => virtualClock.advance(2000));
    act(() => virtualClock.advance(700));
    expect(container.textContent).toBe("1050");
    expect(activeAfterCount).toBe(0);
    expect(activeFrameCount).toBe(0);
  });

  it("cancels cleanly back to idle if value reverts to oldVal during the 2s wait", () => {
    const { container, rerender } = render(
      <span>
        <RollingNumber value="$232" />
      </span>
    );
    rerender(
      <span>
        <RollingNumber value="$245" />
      </span>
    );
    expect(activeAfterCount).toBe(1);

    act(() => virtualClock.advance(900));
    rerender(
      <span>
        <RollingNumber value="$232" />
      </span>
    );
    expect(activeAfterCount).toBe(0);
    expect(activeFrameCount).toBe(0);
    expect(container.textContent).toBe("$232");
  });

  it("finishes an in-flight roll smoothly without 1-frame teleport when a new value arrives mid-animation", () => {
    const { container, rerender } = render(
      <span>
        <RollingNumber value="133" trigger={0} />
      </span>
    );
    rerender(
      <span>
        <RollingNumber value="128" trigger={1} />
      </span>
    );
    act(() => virtualClock.advance(2000));
    act(() => virtualClock.advance(150));
    expect(activeFrameCount).toBe(1);
    expect(container.querySelector('[aria-label="128"]')).toBeTruthy();

    // New external value arrives mid-roll: MUST NOT abort 133 -> 128 or teleport.
    rerender(
      <span>
        <RollingNumber value="120" trigger={2} />
      </span>
    );
    expect(activeFrameCount).toBe(1);
    expect(activeAfterCount).toBe(0);
    expect(container.querySelector('[aria-label="128"]')).toBeTruthy();

    // Let 133 -> 128 finish naturally (~360ms remaining): settles to "128" and queues remaining delay.
    act(() => virtualClock.advance(450));
    expect(activeFrameCount).toBe(0);
    expect(activeAfterCount).toBe(1);
    expect(container.textContent).toBe("128");

    // Wait remaining delay (~1550ms) and then let 128 -> 120 roll and settle.
    act(() => virtualClock.advance(1600));
    expect(activeFrameCount).toBe(1);
    expect(container.querySelector('[aria-label="120"]')).toBeTruthy();

    act(() => virtualClock.advance(700));
    expect(container.textContent).toBe("120");
    expect(activeAfterCount).toBe(0);
    expect(activeFrameCount).toBe(0);
  });

  it("reverts smoothly without teleport if original value arrives mid-roll", () => {
    const { container, rerender } = render(
      <span>
        <RollingNumber value="133" trigger={0} />
      </span>
    );
    rerender(
      <span>
        <RollingNumber value="128" trigger={1} />
      </span>
    );
    act(() => virtualClock.advance(2000));
    act(() => virtualClock.advance(150));
    expect(activeFrameCount).toBe(1);

    // Value reverts back to 133 mid-roll: finishes 133 -> 128, then waits and rolls 128 -> 133.
    rerender(
      <span>
        <RollingNumber value="133" trigger={2} />
      </span>
    );
    expect(activeFrameCount).toBe(1);
    act(() => virtualClock.advance(450));
    expect(container.textContent).toBe("128");
    expect(activeAfterCount).toBe(1);

    act(() => virtualClock.advance(1600));
    act(() => virtualClock.advance(700));
    expect(container.textContent).toBe("133");
    expect(activeAfterCount).toBe(0);
    expect(activeFrameCount).toBe(0);
  });

  it("resets immediately to idle without rolling when slotKey changes in-place", () => {
    const { container, rerender } = render(
      <span>
        <RollingNumber value="2,373" slotKey="metric:Stars:0:v" trigger={0} />
      </span>
    );
    rerender(
      <span>
        <RollingNumber value="133" slotKey="metric:PRs:0:v" trigger={1} />
      </span>
    );
    expect(container.textContent).toBe("133");
    expect(activeAfterCount).toBe(0);
    expect(activeFrameCount).toBe(0);
  });

  it("snaps silently for non-numeric values, currency switches, reduced motion, hidden tabs, and unmount", () => {
    const { container, rerender, unmount } = render(
      <span>
        <RollingNumber value="11:00 AM" />
      </span>
    );
    rerender(
      <span>
        <RollingNumber value="11:30 AM" />
      </span>
    );
    expect(container.textContent).toBe("11:30 AM");
    expect(activeAfterCount).toBe(0);

    // Currency switch snaps silently.
    rerender(
      <span>
        <RollingNumber value="$232" />
      </span>
    );
    rerender(
      <span>
        <RollingNumber value="¥232" />
      </span>
    );
    expect(container.textContent).toBe("¥232");
    expect(activeAfterCount).toBe(0);

    // Hidden visibility snaps pending roll immediately.
    rerender(
      <span>
        <RollingNumber value="¥245" />
      </span>
    );
    expect(activeAfterCount).toBe(1);
    stubProperty(document, "visibilityState", { value: "hidden" });
    act(() => {
      document.dispatchEvent(new Event("visibilitychange"));
    });
    expect(container.textContent).toBe("¥245");
    expect(activeAfterCount).toBe(0);

    // Reduced motion snaps immediately with 0 timers.
    stubProperty(document, "visibilityState", { value: "visible" });
    stubProperty(window, "matchMedia", {
      value: (query: string) =>
        ({
          matches: query === "(prefers-reduced-motion: reduce)",
          media: query,
          onchange: null,
          addListener: vi.fn(),
          removeListener: vi.fn(),
          addEventListener: vi.fn(),
          removeEventListener: vi.fn(),
          dispatchEvent: vi.fn(),
        }) as MediaQueryList,
    });
    rerender(
      <span>
        <RollingNumber value="¥260" />
      </span>
    );
    expect(container.textContent).toBe("¥260");
    expect(activeAfterCount).toBe(0);

    // Unmount during pending cancels timer cleanly.
    stubProperty(window, "matchMedia", { value: undefined });
    rerender(
      <span>
        <RollingNumber value="¥299" />
      </span>
    );
    expect(activeAfterCount).toBe(1);
    unmount();
    expect(activeAfterCount).toBe(0);
    expect(activeFrameCount).toBe(0);
  });

  it("integrates with DeclarativeUiView: payload refresh rolls after 2s, syncs delta ink, while non-numeric stays static", () => {
    const handlers = makeHandlers();

    const { rerender } = render(
      <DeclarativeUiView
        payload={makeHomeMetricsPayload(2373, "7", "11:00 AM", true)}
        locale="en"
        {...handlers}
      />
    );
    expect(screen.getByText("2,373")).toBeTruthy();
    expect(screen.getByText("↑ 7").className).toContain("text-success-primary");
    expect(screen.getByText("11:00 AM")).toBeTruthy();
    expect(activeAfterCount).toBe(0);

    // Refresh widget payload with new star count, new delta + ink flip, and new meeting time.
    rerender(
      <DeclarativeUiView
        payload={makeHomeMetricsPayload(2380, "14", "11:30 AM", false)}
        locale="en"
        {...handlers}
      />
    );
    // Meeting time snaps immediately (non-numeric), numeric value & delta hold old text AND old ink for 2s.
    expect(screen.getByText("11:30 AM")).toBeTruthy();
    expect(screen.getByText("2,373")).toBeTruthy();
    expect(screen.getByText("↑ 7").className).toContain("text-success-primary");

    // At 2000ms: rolling starts and delta ink switches atomically to error-primary.
    act(() => virtualClock.advance(2000));
    const rollingDelta = document.querySelector('[aria-label="↑ 14"]');
    expect(rollingDelta).toBeTruthy();
    expect(rollingDelta?.parentElement?.className).toContain("text-error-primary");

    act(() => virtualClock.advance(700));
    expect(screen.getByText("2,380")).toBeTruthy();
    expect(screen.getByText("↑ 14").className).toContain("text-error-primary");
    expect(activeAfterCount).toBe(0);
    expect(activeFrameCount).toBe(0);
  });

  it("keeps local button clicks instant (0ms) and does not re-trigger 2s freeze when switching tabs back", () => {
    const handlers = makeHandlers();
    const { rerender } = render(
      <DeclarativeUiView
        payload={makeInteractiveAndTabbedPayload(2373)}
        locale="en"
        {...handlers}
      />
    );
    expect(screen.getByText("2373")).toBeTruthy();
    expect(screen.getByText("0")).toBeTruthy();

    // Local click mutates widget state: must update immediately with 0 rolling timers.
    // (Advance 500ms to flush DeclarativeUiView's save-state debounce; a 2000ms rolling timer would still be active.)
    fireEvent.click(screen.getByRole("button", { name: "+1 click" }));
    expect(screen.getByText("1")).toBeTruthy();
    act(() => virtualClock.advance(500));
    expect(activeAfterCount).toBe(0);

    // External payload refresh puts GitHub Stars into 2s pending.
    rerender(
      <DeclarativeUiView
        payload={makeInteractiveAndTabbedPayload(2380)}
        locale="en"
        {...handlers}
      />
    );
    expect(screen.getByText("2373")).toBeTruthy();
    expect(activeAfterCount).toBe(1);

    // Switch away to Details tab during pending (unmounts Stars) -> timer cancels & flushes latest value.
    fireEvent.click(screen.getByRole("button", { name: "Details" }));
    expect(screen.getByText("Details pane")).toBeTruthy();
    act(() => virtualClock.advance(500));
    expect(activeAfterCount).toBe(0);

    // Switch back to Overview tab within same payload rev: shows latest 2380 immediately with 0 false freeze.
    fireEvent.click(screen.getByRole("button", { name: "Overview" }));
    expect(screen.getByText("2380")).toBeTruthy();
    act(() => virtualClock.advance(500));
    expect(activeAfterCount).toBe(0);
    expect(activeFrameCount).toBe(0);
  });

  it("addresses each-list metrics semantically so reordering or prepending never cross-rolls unrelated metrics", () => {
    const handlers = makeHandlers();
    const { rerender } = render(
      <DeclarativeUiView
        payload={makeEachMetricsCirPayload([
          { label: "GitHub Stars", value: 2373 },
          { label: "Open PRs", value: 133 },
        ])}
        locale="en"
        {...handlers}
      />
    );
    expect(screen.getByText("2373")).toBeTruthy();
    expect(screen.getByText("133")).toBeTruthy();
    expect(activeAfterCount).toBe(0);

    // Prepend a brand-new item AND reorder existing items simultaneously.
    rerender(
      <DeclarativeUiView
        payload={makeEachMetricsCirPayload([
          { label: "New Metric", value: 5 },
          { label: "Open PRs", value: 128 },
          { label: "GitHub Stars", value: 2380 },
        ])}
        locale="en"
        {...handlers}
      />
    );

    // New Metric cold-mounts silently as 5; Open PRs holds its own old value 133; GitHub Stars holds its own old value 2373.
    expect(screen.getByText("5")).toBeTruthy();
    expect(screen.getByText("133")).toBeTruthy();
    expect(screen.getByText("2373")).toBeTruthy();
    expect(activeAfterCount).toBe(2);

    act(() => virtualClock.advance(2000));
    expect(document.querySelector('[aria-label="128"]')).toBeTruthy();
    expect(document.querySelector('[aria-label="2380"]')).toBeTruthy();

    act(() => virtualClock.advance(700));
    expect(screen.getByText("5")).toBeTruthy();
    expect(screen.getByText("128")).toBeTruthy();
    expect(screen.getByText("2380")).toBeTruthy();
    expect(activeAfterCount).toBe(0);
    expect(activeFrameCount).toBe(0);
  });

  it("glides trailing digits and sibling unit horizontally with 0 gap on width decrease (-US$120 -> -US$45) and width increase ($980 -> $12,480)", () => {
    const rectSpy = vi
      .spyOn(HTMLElement.prototype, "getBoundingClientRect")
      .mockImplementation(function (this: HTMLElement) {
        const w = mockGlyphWidth(this.textContent);
        return {
          x: 0,
          y: 0,
          left: 0,
          top: 0,
          right: w,
          bottom: 24,
          width: w,
          height: 24,
          toJSON: () => ({}),
        } as DOMRect;
      });

    try {
      // 1. Width decrease: -US$120 -> -US$45
      const { rerender } = render(<MetricWithUnit value="-US$120" trigger={0} />);
      rerender(<MetricWithUnit value="-US$45" trigger={1} />);
      act(() => virtualClock.advance(2000));

      const unitEl = screen.getByTestId("unit");
      // Frame 0: trailing unit starts shifted right by +12px (exact width of leaving "1").
      expect(unitEl.style.transform).toBe("translate3d(12.000px, 0, 0)");
      // Leaving "1" sits inside a zero-width anchor (0 in-flow gap).
      const rollRoot = document.querySelector('[aria-label="-US$45"]');
      expect(rollRoot).toBeTruthy();
      const leavingAnchor = rollRoot?.children[1] as HTMLElement | undefined;
      expect(leavingAnchor?.style.width).toBe("0px");

      // Mid-roll (past 85ms shrink shift delay): unit glides strictly between 0 and 12px.
      act(() => virtualClock.advance(140));
      const midMatch = /translate3d\(([-\d.]+)px/.exec(unitEl.style.transform);
      expect(midMatch).toBeTruthy();
      const midPx = Number(midMatch![1]);
      expect(midPx).toBeGreaterThan(0);
      expect(midPx).toBeLessThan(12);

      // Settle: clears trail transform cleanly to "" with 0 jump.
      act(() => virtualClock.advance(600));
      expect(unitEl.style.transform).toBe("");
      expect(activeAfterCount).toBe(0);
      expect(activeFrameCount).toBe(0);

      // 2. Width increase: $980 -> $12,480
      rerender(<MetricWithUnit value="$980" trigger={1} />);
      rerender(<MetricWithUnit value="$12,480" trigger={2} />);
      act(() => virtualClock.advance(2000));

      // Frame 0: trailing unit starts shifted left by -30px (exact width of entering "1", "2", ",").
      expect(unitEl.style.transform).toBe("translate3d(-30.000px, 0, 0)");
      // Entering digits stay at 0px shift (never stack); trailing "80" shifts -30px.
      const incRoot = document.querySelector('[aria-label="$12,480"]');
      expect((incRoot?.children[1] as HTMLElement | undefined)?.style.transform).toBe(
        ""
      );
      expect((incRoot?.children[2] as HTMLElement | undefined)?.style.transform).toBe(
        ""
      );
      expect((incRoot?.children[5] as HTMLElement | undefined)?.style.transform).toBe(
        "translate3d(-30.000px, 0, 0)"
      );

      // Mid-roll (60ms into 135ms grow shift): glides smoothly right toward 0px.
      act(() => virtualClock.advance(60));
      const incMidMatch = /translate3d\(([-\d.]+)px/.exec(unitEl.style.transform);
      expect(incMidMatch).toBeTruthy();
      const incMidPx = Number(incMidMatch![1]);
      expect(incMidPx).toBeGreaterThan(-30);
      expect(incMidPx).toBeLessThan(0);

      // Settle: clears transform cleanly.
      act(() => virtualClock.advance(700));
      expect(unitEl.style.transform).toBe("");
      expect(activeAfterCount).toBe(0);
      expect(activeFrameCount).toBe(0);
    } finally {
      rectSpy.mockRestore();
    }
  });
});
