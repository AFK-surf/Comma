import "@comma/ui/styles.css";
import { cleanup, render } from "@comma/test-utils/render";
import { afterEach, describe, expect, it } from "vitest";
import { page } from "vitest/browser";
import { RightSidebarBrowserControlToolbar } from "../RightSidebarBrowserControlToolbar";

afterEach(() => {
  cleanup();
  document.documentElement.classList.remove("dark");
});

describe("RightSidebarBrowserControlToolbar floating variant", () => {
  it("renders a full-width pill with concentric geometry and elevation tokens in light and dark themes", async () => {
    await page.viewport(540, 240);

    for (const theme of ["light", "dark"] as const) {
      document.documentElement.classList.toggle("dark", theme === "dark");

      for (const agentControl of ["agent", "human"] as const) {
        cleanup();
        const { container } = render(
          <div className="flex w-[540px] justify-center p-4">
            <RightSidebarBrowserControlToolbar
              agentControl={agentControl}
              onReturnControl={() => undefined}
              onTakeControl={() => undefined}
              variant="floating"
            />
          </div>
        );

        const toolbar = container.querySelector<HTMLElement>(
          '[data-slot="right-sidebar-browser-control-toolbar"]'
        );
        const button = toolbar?.querySelector<HTMLButtonElement>("button");
        expect(toolbar).not.toBeNull();
        expect(button).not.toBeNull();
        expect(toolbar!.dataset.variant).toBe("floating");

        const toolbarRect = toolbar!.getBoundingClientRect();
        const buttonRect = button!.getBoundingClientRect();
        // Guard against Tailwind v4 spacing-token max-w collapse and verify concentric 40px/28px geometry.
        expect(toolbarRect.width).toBeGreaterThan(180);
        expect(toolbarRect.width).toBeLessThan(480);
        expect(toolbarRect.height).toBeCloseTo(40, 1);
        expect(buttonRect.height).toBeCloseTo(28, 1);

        const toolbarStyle = getComputedStyle(toolbar!);
        const buttonStyle = getComputedStyle(button!);
        expect(
          Number.parseFloat(toolbarStyle.borderTopLeftRadius)
        ).toBeGreaterThanOrEqual(20);
        expect(
          Number.parseFloat(buttonStyle.borderTopLeftRadius)
        ).toBeGreaterThanOrEqual(14);
        expect(toolbarStyle.boxShadow).not.toBe("none");
        expect(toolbarStyle.backgroundColor).not.toBe("rgba(0, 0, 0, 0)");
      }
    }
  });
});
