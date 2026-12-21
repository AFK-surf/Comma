import "@comma/ui/styles.css";
import { cleanup, render } from "@comma/test-utils/render";
import { afterEach, describe, expect, it } from "vitest";
import { page } from "vitest/browser";
import { CloseButton, Dialog, type CloseButtonSize } from "../../index";

afterEach(cleanup);

const tierExpectations: ReadonlyArray<{
  size: CloseButtonSize;
  box: number;
  icon: number;
}> = [
  { size: "lg", box: 28, icon: 16 },
  { size: "md", box: 24, icon: 14 },
  { size: "sm", box: 20, icon: 14 },
];

describe("CloseButton sizing tiers", () => {
  it("renders the 28 / 24 / 20px close button targets with matching icon slots", async () => {
    await page.viewport(960, 640);
    const { container } = render(
      <div className="flex items-center gap-4 p-4">
        {tierExpectations.map(({ size }) => (
          <CloseButton
            aria-label={`Close ${size}`}
            data-close-tier={size}
            key={size}
            size={size}
          />
        ))}
      </div>
    );

    for (const { size, box, icon } of tierExpectations) {
      const button = container.querySelector<HTMLElement>(
        `[data-close-tier="${size}"]`
      );
      const slot = button?.querySelector<HTMLElement>(".comma-icon-slot");
      expect(button).not.toBeNull();
      expect(slot).not.toBeNull();

      const buttonRect = button!.getBoundingClientRect();
      const slotRect = slot!.getBoundingClientRect();
      expect(buttonRect.width).toBeCloseTo(box, 2);
      expect(buttonRect.height).toBeCloseTo(box, 2);
      expect(slotRect.width).toBeCloseTo(icon, 2);
      expect(slotRect.height).toBeCloseTo(icon, 2);
    }
  });

  it("renders Dialog close buttons at the 28px lg tier for both default and compose variants", async () => {
    await page.viewport(960, 640);
    for (const variant of ["default", "compose"] as const) {
      cleanup();
      render(
        <Dialog
          description="Anyone with the link can read this task."
          isOpen
          showCloseButton
          title="Share task"
          variant={variant}
        >
          <p>Preview</p>
        </Dialog>
      );

      for (const anim of document.getAnimations()) anim.finish();
      const closeButton = document.querySelector<HTMLElement>(
        'button[aria-label="Close dialog"]'
      );
      expect(closeButton).not.toBeNull();
      const rect = closeButton!.getBoundingClientRect();
      expect(rect.width).toBeCloseTo(28, 2);
      expect(rect.height).toBeCloseTo(28, 2);
    }
  });
});
