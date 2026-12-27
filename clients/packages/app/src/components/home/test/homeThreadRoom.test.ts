import { describe, expect, it } from "vitest";
import { resolveRouteSplitRoom, routeSplitRoomy } from "../../shell/routeSplitLayout";
import { commaHomeThreadCanvasWidth, homeThreadFitsBeside } from "../../shellGeometry";

/** Where the Home desk's thread and the page's sidebar stand at a route width, with the thread open or closed. */
const fold = (routeWidth: number, { open = true, sidebarWidth = 336 } = {}) => {
  const beside = homeThreadFitsBeside(routeWidth);
  const room = resolveRouteSplitRoom({
    canvasWants: open && beside ? commaHomeThreadCanvasWidth : undefined,
    previous: routeSplitRoomy,
    routeWidth,
    sidebarWidth,
  });
  return { sidebar: !room.crowded && !room.single, thread: beside };
};

describe("the Home desk's thread and sidebar", () => {
  it("takes the sidebar's room first, then slides over the chat where even that is short", () => {
    // Sidebar, chat and thread side by side.
    expect(fold(1440)).toEqual({ sidebar: true, thread: true });
    // The sidebar gives way so the thread keeps its own width beside the chat.
    expect(fold(1000)).toEqual({ sidebar: false, thread: true });
    // The chat's 393px floor and the thread's 380px do not both fit: the thread leaves the layout.
    expect(fold(800)).toEqual({ sidebar: true, thread: false });
  });

  it("never squeezes the chat or the thread: the thread holds its 380px or slides over", () => {
    for (const sidebarWidth of [312, 336, 456]) {
      for (let routeWidth = 600; routeWidth <= 1700; routeWidth += 1) {
        const { sidebar, thread } = fold(routeWidth, { sidebarWidth });
        if (!thread) continue;
        // The canvas's two side gutters, and one beside the thread.
        const chat = routeWidth - (sidebar ? sidebarWidth : 0) - 2 * 16 - (380 + 16);
        expect({ chat: chat >= 393, routeWidth, sidebarWidth }).toEqual({
          chat: true,
          routeWidth,
          sidebarWidth,
        });
      }
    }
    expect(fold(820).thread).toBe(false);
    expect(fold(821).thread).toBe(true);
    // The sidebar gives way at the reader's own width for it.
    expect(fold(1156).sidebar).toBe(false);
    expect(fold(1157).sidebar).toBe(true);
    expect(fold(1276, { sidebarWidth: 456 }).sidebar).toBe(false);
  });

  it("leaves the sidebar where it is when the thread slides over the chat", () => {
    for (let routeWidth = 600; routeWidth <= 820; routeWidth += 1) {
      expect({ routeWidth, sidebar: fold(routeWidth).sidebar }).toEqual({
        routeWidth,
        sidebar: fold(routeWidth, { open: false }).sidebar,
      });
    }
  });
});
