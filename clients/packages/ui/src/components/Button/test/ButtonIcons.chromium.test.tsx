import "@comma/ui/styles.css";
import { cleanup, render } from "@comma/test-utils/render";
import { afterEach, describe, expect, it } from "vitest";
import { page } from "vitest/browser";
import { Button, PlaceholderIcon } from "../../index";
import type { ButtonSize } from "../types";

afterEach(cleanup);

const sizes = [
  "small",
  "medium",
  "normal",
  "large",
] as const satisfies readonly ButtonSize[];

describe("Button icon slot sizing", () => {
  it("keeps button heights, icon-only squares, and icon slot dimensions fixed across root font size preferences", async () => {
    await page.viewport(960, 640);
    const { container } = render(
      <div className="flex flex-col gap-6">
        {sizes.map((size) => (
          <div key={size} className="flex flex-wrap items-center gap-3">
            <Button
              data-icon-slot-size={size}
              size={size}
              iconLeading={<PlaceholderIcon />}
            >
              Leading
            </Button>
            <Button size={size} iconTrailing={<PlaceholderIcon />}>
              Trailing
            </Button>
            <Button
              data-icon-only-size={size}
              size={size}
              iconOnly
              aria-label={`${size} icon only`}
            />
          </div>
        ))}
      </div>
    );

    const documentElement = document.documentElement;
    const originalFontSize = documentElement.style.fontSize;
    const originalPreference = documentElement.getAttribute("data-comma-font-size");
    const preferences = [
      { name: "smaller", rootFontSize: 14 },
      { name: "small", rootFontSize: 15 },
      { name: "default", rootFontSize: 16 },
      { name: "large", rootFontSize: 18 },
      { name: "larger", rootFontSize: 20 },
    ] as const;
    const expectedHeights = { small: 24, medium: 28, normal: 32, large: 36 } as const;
    const expectedSlotSizes = { small: 14, medium: 14, normal: 16, large: 16 } as const;

    try {
      for (const preference of preferences) {
        documentElement.setAttribute("data-comma-font-size", preference.name);
        documentElement.style.fontSize = `${preference.rootFontSize}px`;

        for (const size of sizes) {
          const button = container.querySelector<HTMLElement>(
            `[data-icon-slot-size="${size}"]`
          );
          const iconOnly = container.querySelector<HTMLElement>(
            `[data-icon-only-size="${size}"]`
          );
          const slot = button?.querySelector<HTMLElement>(".comma-icon-slot");
          const icon = slot?.querySelector<SVGElement>("svg[data-comma-icon]");
          const iconOnlySlot = iconOnly?.querySelector<HTMLElement>(".comma-icon-slot");

          expect(button).not.toBeNull();
          expect(iconOnly).not.toBeNull();
          expect(slot).not.toBeNull();
          expect(icon).not.toBeNull();
          expect(iconOnlySlot).not.toBeNull();

          const expectedSize = expectedSlotSizes[size];
          const slotRect = slot!.getBoundingClientRect();
          const iconRect = icon!.getBoundingClientRect();
          expect(slotRect.width).toBeCloseTo(expectedSize, 4);
          expect(slotRect.height).toBeCloseTo(expectedSize, 4);
          expect(iconRect.width).toBeCloseTo(expectedSize, 4);
          expect(iconRect.height).toBeCloseTo(expectedSize, 4);

          if (preference.name === "default") {
            const expectedHeight = expectedHeights[size];
            const buttonRect = button!.getBoundingClientRect();
            const iconOnlyRect = iconOnly!.getBoundingClientRect();
            const iconOnlySlotRect = iconOnlySlot!.getBoundingClientRect();
            expect(buttonRect.height).toBeCloseTo(expectedHeight, 2);
            expect(iconOnlyRect.width).toBeCloseTo(expectedHeight, 2);
            expect(iconOnlyRect.height).toBeCloseTo(expectedHeight, 2);
            expect(iconOnlySlotRect.left).toBeGreaterThanOrEqual(
              iconOnlyRect.left - 0.5
            );
            expect(iconOnlySlotRect.right).toBeLessThanOrEqual(
              iconOnlyRect.right + 0.5
            );
            expect(iconOnlySlotRect.top).toBeGreaterThanOrEqual(iconOnlyRect.top - 0.5);
            expect(iconOnlySlotRect.bottom).toBeLessThanOrEqual(
              iconOnlyRect.bottom + 0.5
            );
          }
        }
      }
    } finally {
      documentElement.style.fontSize = originalFontSize;
      if (originalPreference === null) {
        documentElement.removeAttribute("data-comma-font-size");
      } else {
        documentElement.setAttribute("data-comma-font-size", originalPreference);
      }
    }
  });

  it("trims optical padding on the icon side for leading and trailing icon buttons", async () => {
    await page.viewport(960, 480);
    const { container } = render(
      <div className="flex flex-col gap-3">
        {sizes.map((size) => (
          <div key={size} className="flex items-center gap-3">
            <Button data-opt={`text-${size}`} size={size}>
              Create
            </Button>
            <Button
              data-opt={`lead-${size}`}
              size={size}
              iconLeading={<PlaceholderIcon />}
            >
              Create
            </Button>
            <Button
              data-opt={`trail-${size}`}
              size={size}
              iconTrailing={<PlaceholderIcon />}
            >
              Create
            </Button>
            <Button
              data-opt={`both-${size}`}
              size={size}
              iconLeading={<PlaceholderIcon />}
              iconTrailing={<PlaceholderIcon />}
            >
              Create
            </Button>
          </div>
        ))}
      </div>
    );

    const pad = (key: string) => {
      const el = container.querySelector<HTMLElement>(`[data-opt="${key}"]`)!;
      const style = getComputedStyle(el);
      return {
        left: Number.parseFloat(style.paddingLeft),
        right: Number.parseFloat(style.paddingRight),
      };
    };

    const expectedBase = { small: 8, medium: 10, normal: 12, large: 14 } as const;
    const expectedIconSide = { small: 6, medium: 8, normal: 10, large: 12 } as const;

    for (const size of sizes) {
      const text = pad(`text-${size}`);
      const lead = pad(`lead-${size}`);
      const trail = pad(`trail-${size}`);
      const both = pad(`both-${size}`);

      expect(text.left).toBe(expectedBase[size]);
      expect(text.right).toBe(expectedBase[size]);
      expect(lead.left).toBe(expectedIconSide[size]);
      expect(lead.right).toBe(expectedBase[size]);
      expect(trail.left).toBe(expectedBase[size]);
      expect(trail.right).toBe(expectedIconSide[size]);
      expect(both.left).toBe(expectedIconSide[size]);
      expect(both.right).toBe(expectedIconSide[size]);
    }
  });
});
