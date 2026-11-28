import { stubProperty } from "@comma/test-utils/stub-property";
import { afterEach, describe, expect, it, vi } from "vitest";
import { installUiClock } from "../../../clock";
import { createVirtualUiClock } from "../../../clock/virtual";
import {
  SUBMENU_SAFE_AREA_CORNER_PADDING_PX,
  computeSubmenuSafeTriangle,
  createMenuSafeAreaController,
  createSubmenuSafeAreaTracker,
  isPointInTriangle,
  resolveSubmenuSide,
  type SafeAreaRect,
} from "../submenuSafeArea";

const rightTrigger: SafeAreaRect = { left: 100, right: 260, top: 160, bottom: 192 };
const rightSubmenu: SafeAreaRect = { left: 264, right: 440, top: 156, bottom: 320 };

const leftTrigger: SafeAreaRect = { left: 320, right: 480, top: 160, bottom: 192 };
const leftSubmenu: SafeAreaRect = { left: 120, right: 320, top: 156, bottom: 320 };

describe("submenuSafeArea geometry", () => {
  it("resolves right, left, flush and overlay placements accurately", () => {
    expect(resolveSubmenuSide(rightSubmenu, rightTrigger)).toBe("right");
    expect(resolveSubmenuSide(leftSubmenu, leftTrigger)).toBe("left");
    // Flush right with 0px gap
    expect(
      resolveSubmenuSide({ left: 260, right: 440, top: 156, bottom: 320 }, rightTrigger)
    ).toBe("right");
    // Overlay covering the trigger fails open
    expect(
      resolveSubmenuSide({ left: 100, right: 260, top: 156, bottom: 320 }, rightTrigger)
    ).toBeNull();
    // Collapsed rect fails open
    expect(
      resolveSubmenuSide({ left: 264, right: 264, top: 156, bottom: 320 }, rightTrigger)
    ).toBeNull();
  });

  it("adds vertical corner padding to top and bottom corners of the submenu near edge", () => {
    const triangle = computeSubmenuSafeTriangle(
      { x: 180, y: 176 },
      rightSubmenu,
      rightTrigger
    );
    expect(triangle).toEqual({
      apex: { x: 180, y: 176 },
      cornerTop: {
        x: rightSubmenu.left,
        y: rightSubmenu.top - SUBMENU_SAFE_AREA_CORNER_PADDING_PX,
      },
      cornerBottom: {
        x: rightSubmenu.left,
        y: rightSubmenu.bottom + SUBMENU_SAFE_AREA_CORNER_PADDING_PX,
      },
      side: "right",
      edgeX: rightSubmenu.left,
    });
  });

  it("rejects degenerate zero-area triangles", () => {
    expect(
      isPointInTriangle(
        { x: 15, y: 10 },
        { x: 10, y: 10 },
        { x: 20, y: 10 },
        { x: 30, y: 10 }
      )
    ).toBe(false);
  });
});

describe("createSubmenuSafeAreaTracker", () => {
  it("protects a diagonal sweep right across sibling rows and gap into a right-opening submenu", () => {
    const tracker = createSubmenuSafeAreaTracker();
    tracker.recordTriggerPoint({ x: 180, y: 176 }, "right");

    const steps = [
      { x: 192, y: 194 },
      { x: 208, y: 215 },
      { x: 224, y: 236 },
      { x: 242, y: 260 },
      { x: 256, y: 280 },
      { x: 262, y: 292 }, // inside the 4px gap
    ];
    for (const point of steps) {
      expect(tracker.evaluate(point, rightSubmenu, rightTrigger)).toBe(true);
    }

    // Arriving inside the submenu disarms immediately
    expect(tracker.evaluate({ x: 272, y: 300 }, rightSubmenu, rightTrigger)).toBe(
      false
    );
    expect(tracker.isArmed()).toBe(false);
  });

  it("protects steep Bresenham diagonals containing 1px vertical steps across the trigger boundary", () => {
    const tracker = createSubmenuSafeAreaTracker();
    // Move diagonally across the trigger toward the right-opening submenu
    tracker.recordTriggerPoint({ x: 200, y: 182 }, "right");
    tracker.recordTriggerPoint({ x: 204, y: 185 }, "right");
    tracker.recordTriggerPoint({ x: 208, y: 188 }, "right");
    tracker.recordTriggerPoint({ x: 212, y: 191 }, "right");

    // First pixel across the bottom boundary of the trigger happens to be dx=0, dy=+1
    expect(tracker.evaluate({ x: 212, y: 192 }, rightSubmenu, rightTrigger)).toBe(true);
    // Continue steep Bresenham staircase (dx=1, dy=2 interspersed with dx=0, dy=1)
    const steepSteps = [
      { x: 213, y: 194 },
      { x: 213, y: 195 },
      { x: 214, y: 197 },
      { x: 214, y: 198 },
      { x: 215, y: 200 },
      { x: 216, y: 202 },
      { x: 220, y: 210 },
      { x: 230, y: 230 },
      { x: 245, y: 260 },
      { x: 262, y: 295 },
    ];
    for (const point of steepSteps) {
      expect(tracker.evaluate(point, rightSubmenu, rightTrigger)).toBe(true);
    }
  });

  it("protects a diagonal sweep left into a flush left-opening submenu", () => {
    const tracker = createSubmenuSafeAreaTracker();
    tracker.recordTriggerPoint({ x: 420, y: 176 }, "left");

    const steps = [
      { x: 400, y: 200 },
      { x: 375, y: 230 },
      { x: 350, y: 260 },
      { x: 325, y: 295 },
    ];
    for (const point of steps) {
      expect(tracker.evaluate(point, leftSubmenu, leftTrigger)).toBe(true);
    }

    // Entering the left submenu disarms cleanly
    expect(tracker.evaluate({ x: 310, y: 300 }, leftSubmenu, leftTrigger)).toBe(false);
    expect(tracker.isArmed()).toBe(false);
  });

  it("exits immediately (0ms) on straight vertical movement from trigger to sibling", () => {
    const tracker = createSubmenuSafeAreaTracker();
    tracker.recordTriggerPoint({ x: 180, y: 176 }, "right");
    expect(tracker.evaluate({ x: 180, y: 200 }, rightSubmenu, rightTrigger)).toBe(
      false
    );
    expect(tracker.isArmed()).toBe(false);
  });

  it("snaps the lagging apex on smooth 60/120Hz vertical trigger steps so switching stays 0ms", () => {
    const tracker = createSubmenuSafeAreaTracker();
    // Slide horizontally right along Share so apex trails by apexLag (8px)
    tracker.recordTriggerPoint({ x: 140, y: 170 }, "right");
    tracker.recordTriggerPoint({ x: 180, y: 170 }, "right");
    tracker.recordTriggerPoint({ x: 220, y: 170 }, "right");
    // Now turn straight down in fine 2px frames while still on Share
    tracker.recordTriggerPoint({ x: 220, y: 172 }, "right");
    tracker.recordTriggerPoint({ x: 220, y: 174 }, "right");
    tracker.recordTriggerPoint({ x: 220, y: 176 }, "right");
    tracker.recordTriggerPoint({ x: 220, y: 188 }, "right");
    // Crossing straight down into Move to must not be trapped by the old lagged apex
    expect(tracker.evaluate({ x: 220, y: 194 }, rightSubmenu, rightTrigger)).toBe(
      false
    );
    expect(tracker.isArmed()).toBe(false);
  });

  it("tightens the cone as the pointer advances so turning downward releases promptly", () => {
    const tracker = createSubmenuSafeAreaTracker();
    tracker.recordTriggerPoint({ x: 180, y: 176 }, "right");

    // Advance diagonally toward submenu
    expect(tracker.evaluate({ x: 230, y: 200 }, rightSubmenu, rightTrigger)).toBe(true);
    // Now user changes mind and turns straight down at x=230:
    // Because apex tightened to x=222 instead of staying frozen at x=180, moving
    // down 25px exits the tightened cone immediately.
    expect(tracker.evaluate({ x: 230, y: 230 }, rightSubmenu, rightTrigger)).toBe(
      false
    );
    expect(tracker.isArmed()).toBe(false);
  });

  it("disarms immediately when retreating away from the submenu past tolerance", () => {
    const tracker = createSubmenuSafeAreaTracker();
    tracker.recordTriggerPoint({ x: 180, y: 176 }, "right");
    expect(tracker.evaluate({ x: 230, y: 200 }, rightSubmenu, rightTrigger)).toBe(true);
    // Small 2px micro-jitter stays protected
    expect(tracker.evaluate({ x: 228, y: 201 }, rightSubmenu, rightTrigger)).toBe(true);
    // Deliberate 6px backward pull disarms immediately
    expect(tracker.evaluate({ x: 224, y: 201 }, rightSubmenu, rightTrigger)).toBe(
      false
    );
  });

  it("is idempotent when called repeatedly at the exact same coordinates", () => {
    const tracker = createSubmenuSafeAreaTracker();
    tracker.recordTriggerPoint({ x: 180, y: 176 }, "right");
    expect(tracker.evaluate({ x: 215, y: 200 }, rightSubmenu, rightTrigger)).toBe(true);
    expect(tracker.evaluate({ x: 215, y: 200 }, rightSubmenu, rightTrigger)).toBe(true);
    expect(tracker.evaluate({ x: 215, y: 200 }, rightSubmenu, rightTrigger)).toBe(true);
  });
});

describe("createMenuSafeAreaController", () => {
  let restoreClock: (() => void) | null = null;

  afterEach(() => {
    restoreClock?.();
    restoreClock = null;
    document.body.innerHTML = "";
  });

  it("blocks sibling pointerover inside triangle, releases on idle via uiClock, and never blocks clicks", () => {
    const clock = createVirtualUiClock();
    restoreClock = installUiClock(clock);

    const parent = document.createElement("div");
    const trigger = document.createElement("div");
    const sibling = document.createElement("div");
    const submenu = document.createElement("div");
    parent.append(trigger, sibling);
    document.body.append(parent, submenu);

    trigger.getBoundingClientRect = () =>
      ({
        ...rightTrigger,
        width: 160,
        height: 32,
        x: 100,
        y: 160,
        toJSON: () => {},
      }) as DOMRect;
    submenu.getBoundingClientRect = () =>
      ({
        ...rightSubmenu,
        width: 176,
        height: 164,
        x: 264,
        y: 156,
        toJSON: () => {},
      }) as DOMRect;

    const controller = createMenuSafeAreaController({ idleTimeoutMs: 280 });
    controller.attachParent(parent);
    controller.registerSubmenu({
      getSubmenuElement: () => submenu,
      getTriggerElement: () => trigger,
    });

    const siblingHoverSpy = vi.fn();
    sibling.addEventListener("pointerover", siblingHoverSpy);

    stubProperty(document, "elementFromPoint", {
      value: vi.fn(() => sibling),
      writable: true,
    });

    try {
      // Seed pointer on trigger
      trigger.dispatchEvent(
        new PointerEvent("pointerover", {
          bubbles: true,
          clientX: 180,
          clientY: 176,
          pointerType: "mouse",
        })
      );

      // Diagonal enter onto sibling inside triangle is stopped in capture phase
      sibling.dispatchEvent(
        new PointerEvent("pointerover", {
          bubbles: true,
          clientX: 215,
          clientY: 200,
          pointerType: "mouse",
        })
      );
      expect(siblingHoverSpy).not.toHaveBeenCalled();

      // Just before idle timeout, still shielded
      clock.advance(270);
      expect(siblingHoverSpy).not.toHaveBeenCalled();

      // At idle timeout, releases and synthesizes hover onto sibling
      clock.advance(20);
      expect(siblingHoverSpy).toHaveBeenCalledTimes(1);

      // Re-arm and verify pointerdown immediately disarms without blocking clicks
      trigger.dispatchEvent(
        new PointerEvent("pointerover", {
          bubbles: true,
          clientX: 180,
          clientY: 176,
          pointerType: "mouse",
        })
      );
      sibling.dispatchEvent(
        new PointerEvent("pointerover", {
          bubbles: true,
          clientX: 215,
          clientY: 200,
          pointerType: "mouse",
        })
      );
      expect(siblingHoverSpy).toHaveBeenCalledTimes(1);

      const pointerDownEvent = new PointerEvent("pointerdown", {
        bubbles: true,
        cancelable: true,
        clientX: 215,
        clientY: 200,
        pointerType: "mouse",
      });
      sibling.dispatchEvent(pointerDownEvent);
      expect(pointerDownEvent.defaultPrevented).toBe(false);

      // After click disarm, hover is immediately free
      sibling.dispatchEvent(
        new PointerEvent("pointerover", {
          bubbles: true,
          clientX: 216,
          clientY: 200,
          pointerType: "mouse",
        })
      );
      expect(siblingHoverSpy).toHaveBeenCalledTimes(2);
    } finally {
      controller.destroy();
    }
  });

  it("holds open across the gap and invokes outside release if pointer pauses in the gap", () => {
    const clock = createVirtualUiClock();
    restoreClock = installUiClock(clock);

    const parent = document.createElement("div");
    const trigger = document.createElement("div");
    const submenu = document.createElement("div");
    parent.append(trigger);
    document.body.append(parent, submenu);

    trigger.getBoundingClientRect = () =>
      ({
        ...rightTrigger,
        width: 160,
        height: 32,
        x: 100,
        y: 160,
        toJSON: () => {},
      }) as DOMRect;
    submenu.getBoundingClientRect = () =>
      ({
        ...rightSubmenu,
        width: 176,
        height: 164,
        x: 264,
        y: 156,
        toJSON: () => {},
      }) as DOMRect;

    const onReleaseOutside = vi.fn();
    const controller = createMenuSafeAreaController({ idleTimeoutMs: 280 });
    controller.setOnReleaseOutsideGroup(onReleaseOutside);
    controller.attachParent(parent);
    controller.registerSubmenu({
      getSubmenuElement: () => submenu,
      getTriggerElement: () => trigger,
    });

    stubProperty(document, "elementFromPoint", {
      value: vi.fn(() => document.body),
      writable: true,
    });

    try {
      trigger.dispatchEvent(
        new PointerEvent("pointerover", {
          bubbles: true,
          clientX: 240,
          clientY: 176,
          pointerType: "mouse",
        })
      );
      // Enter 4px gap heading toward submenu
      expect(controller.holdAcrossGap({ x: 262, y: 200 })).toBe(true);
      expect(onReleaseOutside).not.toHaveBeenCalled();

      // Pause motionless in gap past idle timeout -> releases outside group
      clock.advance(290);
      expect(onReleaseOutside).toHaveBeenCalledWith({ x: 262, y: 200 });
    } finally {
      controller.destroy();
    }
  });

  it("cancels pending idle release on viewport exit or parent scroll so no ghost hover fires", () => {
    const clock = createVirtualUiClock();
    restoreClock = installUiClock(clock);

    const parent = document.createElement("div");
    const scroller = document.createElement("div");
    const trigger = document.createElement("div");
    const sibling = document.createElement("div");
    const submenu = document.createElement("div");
    scroller.append(trigger, sibling);
    parent.append(scroller);
    document.body.append(parent, submenu);

    trigger.getBoundingClientRect = () =>
      ({
        ...rightTrigger,
        width: 160,
        height: 32,
        x: 100,
        y: 160,
        toJSON: () => {},
      }) as DOMRect;
    submenu.getBoundingClientRect = () =>
      ({
        ...rightSubmenu,
        width: 176,
        height: 164,
        x: 264,
        y: 156,
        toJSON: () => {},
      }) as DOMRect;

    const controller = createMenuSafeAreaController({ idleTimeoutMs: 280 });
    controller.attachParent(parent);
    controller.registerSubmenu({
      getSubmenuElement: () => submenu,
      getTriggerElement: () => trigger,
    });

    const siblingHoverSpy = vi.fn();
    sibling.addEventListener("pointerover", siblingHoverSpy);

    stubProperty(document, "elementFromPoint", {
      value: vi.fn(() => sibling),
      writable: true,
    });

    try {
      // Case 1: Enter sibling diagonally, then exit the browser viewport directly (relatedTarget: null)
      trigger.dispatchEvent(
        new PointerEvent("pointerover", {
          bubbles: true,
          clientX: 180,
          clientY: 176,
          pointerType: "mouse",
        })
      );
      sibling.dispatchEvent(
        new PointerEvent("pointerover", {
          bubbles: true,
          clientX: 215,
          clientY: 200,
          pointerType: "mouse",
        })
      );
      sibling.dispatchEvent(
        new PointerEvent("pointerout", {
          bubbles: true,
          clientX: 215,
          clientY: 200,
          pointerType: "mouse",
          relatedTarget: null,
        })
      );
      clock.advance(350);
      expect(siblingHoverSpy).not.toHaveBeenCalled();

      // Case 2: Enter sibling diagonally, then scroll parent menu -> disarms cleanly
      trigger.dispatchEvent(
        new PointerEvent("pointerover", {
          bubbles: true,
          clientX: 180,
          clientY: 176,
          pointerType: "mouse",
        })
      );
      sibling.dispatchEvent(
        new PointerEvent("pointerover", {
          bubbles: true,
          clientX: 215,
          clientY: 200,
          pointerType: "mouse",
        })
      );
      scroller.dispatchEvent(new Event("scroll"));
      clock.advance(350);
      expect(siblingHoverSpy).not.toHaveBeenCalled();
    } finally {
      controller.destroy();
    }
  });
});
