import "@comma/ui/styles.css";
import { cleanup, render } from "@comma/test-utils/render";
import { afterEach, describe, expect, it } from "vitest";
import { page } from "vitest/browser";
import { Button, PlaceholderIcon } from "../../index";
import type { ButtonSize } from "../types";

afterEach(cleanup);

const sizes = ["xs", "sm", "md", "lg"] as const satisfies readonly ButtonSize[];

describe("Button icon slot sizing", () => {
  it("keeps icon slot and svg dimensions fixed across root font size preferences", async () => {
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
            <Button size={size} iconOnly aria-label={`${size} icon only`} />
          </div>
        ))}
      </div>
    );

    const documentElement = document.documentElement;
    const originalFontSize = documentElement.style.fontSize;
    const originalPreference = documentElement.getAttribute("data-comma-font-size");
    const preferences = [
      { name: "small", rootFontSize: 14.4 },
      { name: "default", rootFontSize: 16 },
      { name: "large", rootFontSize: 17.6 },
    ] as const;
    const expectedSlotSizes = { xs: 16, sm: 16, md: 20, lg: 20 } as const;

    try {
      for (const preference of preferences) {
        documentElement.setAttribute("data-comma-font-size", preference.name);
        documentElement.style.fontSize = `${preference.rootFontSize}px`;

        for (const size of sizes) {
          const button = container.querySelector<HTMLElement>(
            `[data-icon-slot-size="${size}"]`
          );
          const slot = button?.querySelector<HTMLElement>(".comma-icon-slot");
          const icon = slot?.querySelector<SVGElement>("svg[data-comma-icon]");

          expect(button).not.toBeNull();
          expect(slot).not.toBeNull();
          expect(icon).not.toBeNull();

          const expectedSize = expectedSlotSizes[size];
          const slotRect = slot!.getBoundingClientRect();
          const iconRect = icon!.getBoundingClientRect();
          expect(slotRect.width).toBeCloseTo(expectedSize, 4);
          expect(slotRect.height).toBeCloseTo(expectedSize, 4);
          expect(iconRect.width).toBeCloseTo(expectedSize, 4);
          expect(iconRect.height).toBeCloseTo(expectedSize, 4);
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

    for (const size of sizes) {
      const text = pad(`text-${size}`);
      const lead = pad(`lead-${size}`);
      const trail = pad(`trail-${size}`);
      const both = pad(`both-${size}`);

      expect(text.left).toBe(text.right);
      expect(lead.left).toBe(text.left - 2);
      expect(lead.right).toBe(text.right);
      expect(trail.left).toBe(text.left);
      expect(trail.right).toBe(text.right - 2);
      expect(both.left).toBe(text.left - 2);
      expect(both.right).toBe(text.right - 2);
    }
  });
});
