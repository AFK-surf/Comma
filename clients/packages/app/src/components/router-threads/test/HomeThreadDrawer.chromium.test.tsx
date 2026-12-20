import "@comma/ui/styles.css";
import "@comma/app/styles.css";
import { cleanup, render } from "@comma/test-utils/render";
import { afterEach, describe, expect, it } from "vitest";
import { HomeThreadDrawer } from "../RouterThreadSidebar";

afterEach(cleanup);

function Desk({ open }: { open: boolean }) {
  return (
    <div
      className="comma-fp-desk"
      style={{ height: 600, overflow: "clip", width: 700 }}
    >
      <HomeThreadDrawer label="Thread" open={open} />
    </div>
  );
}

function drawerNode() {
  return document.querySelector<HTMLElement>('[data-testid="home-thread-drawer"]')!;
}

/** The drawer `ms` into the move it just started: its transitions held at that point. */
function at(ms: number) {
  const node = drawerNode();
  for (const animation of node.getAnimations()) {
    animation.pause();
    animation.currentTime = ms;
  }
  const style = getComputedStyle(node);
  return {
    left: node.getBoundingClientRect().left,
    opacity: style.opacity,
    visibility: style.visibility,
  };
}

describe("Home's thread drawer", () => {
  it("slides in and out whole, and is gone once off the edge", () => {
    const view = render(<Desk open={false} />);
    const closed = at(0);
    expect(closed.visibility).toBe("hidden");

    view.rerender(<Desk open />);
    const entering = at(40);
    expect(entering).toMatchObject({ opacity: "1", visibility: "visible" });
    expect(entering.left).toBeLessThan(closed.left);
    const open = at(1000);
    expect(open.left).toBeLessThan(entering.left);
    expect(open.visibility).toBe("visible");

    view.rerender(<Desk open={false} />);
    const leaving = at(40);
    expect(leaving).toMatchObject({ opacity: "1", visibility: "visible" });
    expect(leaving.left).toBeGreaterThan(open.left);
    expect(at(1000)).toMatchObject({ left: closed.left, visibility: "hidden" });
  });
});
