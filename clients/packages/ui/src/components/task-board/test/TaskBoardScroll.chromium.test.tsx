import "@comma/ui/styles.css";
import { cleanup, render } from "@comma/test-utils/render";
import { beforeEach, describe, expect, it, onTestFinished } from "vitest";
import { commands, page } from "vitest/browser";
import { TaskBoard, TaskBoardColumn } from "../TaskBoard";
import { TaskCard } from "../TaskCard";

beforeEach(() => {
  onTestFinished(cleanup);
});

function nextEvent(target: EventTarget, type: string) {
  return new Promise<void>((resolve) => {
    target.addEventListener(type, () => resolve(), { once: true });
  });
}

function finishTransitions() {
  for (const animation of document.getAnimations()) {
    animation.finish();
  }
}

function renderBoard() {
  return render(
    <div style={{ width: 960, height: 680 }}>
      <TaskBoard className="size-full" scrollAreaProps={{ edgeEffect: "mask" }}>
        <TaskBoardColumn count={3} icon={<span />} label="Review">
          {Array.from({ length: 3 }, (_, i) => (
            <TaskCard icon={<span />} key={i} title={`Review task ${i + 1}`} />
          ))}
        </TaskBoardColumn>
        <TaskBoardColumn count={18} icon={<span />} label="Done">
          {Array.from({ length: 18 }, (_, i) => (
            <TaskCard
              icon={<span />}
              key={i}
              title={`Completed task ${i + 1} with enough detail to wrap inside the column`}
            />
          ))}
        </TaskBoardColumn>
        <TaskBoardColumn count={8} icon={<span />} label="Canceled">
          {Array.from({ length: 8 }, (_, i) => (
            <TaskCard icon={<span />} key={i} title={`Canceled task ${i + 1}`} />
          ))}
        </TaskBoardColumn>
      </TaskBoard>
    </div>
  );
}

describe("TaskBoard horizontal wheel chaining", () => {
  it("chains horizontal wheel over short and tall columns to the outer board while keeping vertical isolation", async () => {
    await page.viewport(1000, 720);
    renderBoard();
    await document.fonts.ready;

    const viewports = Array.from(
      document.querySelectorAll<HTMLElement>('[data-slot="scroll-area-viewport"]')
    );
    expect(viewports).toHaveLength(4);
    const [boardViewport, shortColViewport, tallColViewport] = viewports as [
      HTMLElement,
      HTMLElement,
      HTMLElement,
    ];

    expect(boardViewport.scrollWidth).toBeGreaterThan(boardViewport.clientWidth);
    expect(shortColViewport.scrollHeight).toBeLessThanOrEqual(
      shortColViewport.clientHeight
    );
    expect(tallColViewport.scrollHeight).toBeGreaterThan(tallColViewport.clientHeight);

    // Outer board stays contained so edge swipes never trigger history navigation;
    // nested columns stay `auto` so horizontal gestures chain to the board.
    expect(getComputedStyle(boardViewport).overscrollBehaviorX).toBe("contain");
    expect(getComputedStyle(shortColViewport).overscrollBehaviorX).toBe("auto");
    expect(getComputedStyle(tallColViewport).overscrollBehaviorX).toBe("auto");

    // 1. Horizontal wheel over a short (non-overflowing) column chains to the board.
    const shortRect = shortColViewport.getBoundingClientRect();
    await commands.mouseMove(shortRect.left + shortRect.width / 2, shortRect.top + 80);
    const shortScrolledRight = nextEvent(boardViewport, "scroll");
    await commands.mouseWheel(200, 0);
    await shortScrolledRight;
    expect(boardViewport.scrollLeft).toBeGreaterThan(0);

    const shortScrolledBack = nextEvent(boardViewport, "scroll");
    await commands.mouseWheel(-200, 0);
    await shortScrolledBack;
    expect(boardViewport.scrollLeft).toBe(0);

    // 2. Horizontal wheel over a tall (vertically overflowing) column chains to the board.
    const tallRect = tallColViewport.getBoundingClientRect();
    await commands.mouseMove(tallRect.left + tallRect.width / 2, tallRect.top + 80);
    const tallScrolledRight = nextEvent(boardViewport, "scroll");
    await commands.mouseWheel(200, 0);
    await tallScrolledRight;
    expect(boardViewport.scrollLeft).toBeGreaterThan(0);
    expect(tallColViewport.scrollTop).toBe(0);

    const tallScrolledBack = nextEvent(boardViewport, "scroll");
    await commands.mouseWheel(-200, 0);
    await tallScrolledBack;
    expect(boardViewport.scrollLeft).toBe(0);

    // 3. Vertical wheel inside a column never turns into horizontal board scroll.
    const shortVerticalWheel = nextEvent(shortColViewport, "wheel");
    await commands.mouseMove(shortRect.left + shortRect.width / 2, shortRect.top + 80);
    await commands.mouseWheel(0, 120);
    await shortVerticalWheel;

    await commands.mouseMove(tallRect.left + tallRect.width / 2, tallRect.top + 80);
    const tallVerticalScroll = nextEvent(tallColViewport, "scroll");
    await commands.mouseWheel(0, 120);
    await tallVerticalScroll;
    expect(tallColViewport.scrollTop).toBeGreaterThan(0);
    expect(boardViewport.scrollLeft).toBe(0);

    finishTransitions();
  });

  it("keeps a standalone TaskBoardColumn contained on the horizontal axis", async () => {
    await page.viewport(640, 480);
    render(
      <div style={{ width: 345, height: 400 }}>
        <TaskBoardColumn count={2} icon={<span />} label="Review">
          <TaskCard icon={<span />} title="Standalone task 1" />
          <TaskCard icon={<span />} title="Standalone task 2" />
        </TaskBoardColumn>
      </div>
    );

    await document.fonts.ready;
    const viewport = document.querySelector<HTMLElement>(
      '[data-slot="scroll-area-viewport"]'
    )!;
    expect(getComputedStyle(viewport).overscrollBehaviorX).toBe("contain");
    finishTransitions();
  });
});
