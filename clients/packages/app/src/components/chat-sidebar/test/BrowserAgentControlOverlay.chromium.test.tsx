import "@comma/app/styles.css";
import { browserAgentControlConsolePrefix } from "@comma/native-bridge";
import { uiClock } from "@comma/ui/clock";
import { act, cleanup, fireEvent, render } from "@comma/test-utils/render";
import { afterEach, describe, expect, it, vi } from "vitest";
import { page } from "vitest/browser";
import { BrowserAgentControlOverlay } from "../BrowserAgentControlOverlay";

afterEach(() => {
  cleanup();
  delete document.documentElement.dataset.commaWindowRole;
  delete document.body.dataset.commaWindowRole;
});

describe("BrowserAgentControlOverlay", () => {
  it("measures wider human control beyond a narrow viewport and clamps to maxWidth", async () => {
    // Simulate a WebContentsView initially sized to the narrower "agent" pill (250px).
    await page.viewport(250, 120);
    const { container } = render(<BrowserAgentControlOverlay />);

    act(() => {
      window.dispatchEvent(
        new CustomEvent("comma-browser-agent-control-state", {
          detail: {
            agentControl: "human",
            animate: false,
            disabled: false,
            maxWidth: 532,
            presented: true,
            sessionId: "host-a",
            stateGeneration: 1,
          },
        })
      );
    });

    const surface = container.querySelector<HTMLElement>(
      ".comma-browser-agent-control-surface"
    );
    expect(surface).not.toBeNull();
    const expandedRect = surface!.getBoundingClientRect();
    expect(expandedRect.width).toBeGreaterThan(250);
    expect(expandedRect.width).toBeLessThanOrEqual(532);

    act(() => {
      window.dispatchEvent(
        new CustomEvent("comma-browser-agent-control-state", {
          detail: {
            agentControl: "human",
            animate: false,
            disabled: false,
            maxWidth: 232,
            presented: true,
            sessionId: "host-a",
            stateGeneration: 1,
          },
        })
      );
    });

    const clampedRect = surface!.getBoundingClientRect();
    expect(clampedRect.width).toBeLessThanOrEqual(232);
  });

  it("runs real CSS opacity transitions for enter/exit, binds actions to sessionId+generation, and emits exited from browser transitionend", async () => {
    await page.viewport(540, 120);
    const consoleSpy = vi.spyOn(console, "info").mockImplementation(() => undefined);
    try {
      const { container, getByRole } = render(<BrowserAgentControlOverlay />);

      // Mount hidden (presented: false) -> opacity 0, pointer-events none, yet unscaled width is full (>220px).
      act(() => {
        window.dispatchEvent(
          new CustomEvent("comma-browser-agent-control-state", {
            detail: {
              agentControl: "agent",
              animate: true,
              disabled: false,
              maxWidth: 532,
              presented: false,
              sessionId: "host-a",
              stateGeneration: 7,
            },
          })
        );
      });

      const surface = container.querySelector<HTMLElement>(
        ".comma-browser-agent-control-surface"
      )!;
      const motion = container.querySelector<HTMLElement>(
        ".comma-browser-agent-control-motion"
      )!;
      expect(motion.dataset.shown).toBe("false");
      expect(getComputedStyle(motion).opacity).toBe("0");
      expect(getComputedStyle(motion).pointerEvents).toBe("none");
      const hiddenUnscaledWidth = Math.ceil(surface.offsetWidth);
      expect(hiddenUnscaledWidth).toBeGreaterThan(220);

      // Present with animation -> verify real CSS opacity transition starts, then finish it.
      act(() => {
        window.dispatchEvent(
          new CustomEvent("comma-browser-agent-control-state", {
            detail: {
              agentControl: "agent",
              animate: true,
              disabled: false,
              maxWidth: 532,
              presented: true,
              sessionId: "host-a",
              stateGeneration: 7,
            },
          })
        );
      });
      await new Promise<void>((resolve) =>
        uiClock.frame(() => {
          uiClock.frame(() => resolve());
        })
      );
      const enterTransitions = motion
        .getAnimations()
        .filter(
          (anim): anim is CSSTransition =>
            "transitionProperty" in anim && anim.transitionProperty === "opacity"
        );
      expect(enterTransitions.length).toBeGreaterThan(0);
      for (const anim of motion.getAnimations()) anim.finish();
      expect(motion.dataset.shown).toBe("true");
      expect(getComputedStyle(motion).opacity).toBe("1");
      expect(getComputedStyle(motion).translate).toBe("0px");
      expect(getComputedStyle(motion).scale).toBe("1");
      expect(Math.ceil(surface.offsetWidth)).toBe(hiddenUnscaledWidth);

      // Clicking Take control includes the bound sessionId and stateGeneration.
      fireEvent.click(getByRole("button", { name: "Take control" }));
      expect(consoleSpy).toHaveBeenCalledWith(
        `${browserAgentControlConsolePrefix}${JSON.stringify({
          action: "take",
          generation: 7,
          sessionId: "host-a",
          type: "action",
        })}`
      );

      // Exit with animation -> pointer-events none immediately, real CSS transitionend emits "exited".
      const exitedMessage = `${browserAgentControlConsolePrefix}${JSON.stringify({
        generation: 1,
        type: "exited",
      })}`;
      const exitedPromise = new Promise<void>((resolve) => {
        const orig = consoleSpy.getMockImplementation();
        consoleSpy.mockImplementation((...args: unknown[]) => {
          orig?.(...args);
          if (args[0] === exitedMessage) resolve();
        });
      });

      act(() => {
        window.dispatchEvent(
          new CustomEvent("comma-browser-agent-control-state", {
            detail: {
              agentControl: "agent",
              animate: true,
              disabled: true,
              exitGeneration: 1,
              maxWidth: 532,
              presented: false,
              sessionId: null,
              stateGeneration: 8,
            },
          })
        );
      });
      expect(motion.dataset.shown).toBe("false");
      expect(getComputedStyle(motion).pointerEvents).toBe("none");
      const exitTransitions = motion
        .getAnimations()
        .filter(
          (anim): anim is CSSTransition =>
            "transitionProperty" in anim && anim.transitionProperty === "opacity"
        );
      expect(exitTransitions.length).toBeGreaterThan(0);
      for (const anim of motion.getAnimations()) anim.finish();
      await exitedPromise;
      expect(consoleSpy).toHaveBeenCalledWith(exitedMessage);
    } finally {
      consoleSpy.mockRestore();
    }
  });
});
