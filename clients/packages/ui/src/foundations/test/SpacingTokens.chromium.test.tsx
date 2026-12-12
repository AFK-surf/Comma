import "@comma/ui/styles.css";
import { cleanup, render } from "@comma/test-utils/render";
import axe from "axe-core";
import { afterEach, describe, expect, it } from "vitest";
import { page } from "vitest/browser";
import { radius, spacing } from "../../tokens";

afterEach(cleanup);

describe("Spacing and radius tokens", () => {
  it("applies spacing and radius token values in real browser layout", async () => {
    await page.viewport(800, 600);
    const { container } = render(
      <div className="flex flex-col gap-4 bg-white p-6">
        {Object.entries(spacing).map(([name, value]) => (
          <div key={name} className="flex items-center gap-2">
            <span className="text-sm font-semibold text-primary">{name}</span>
            <div data-spacing-token={name} style={{ height: 16, width: value }} />
            <span aria-hidden="true" data-measurement-badge>
              {value}
            </span>
          </div>
        ))}
        {Object.entries(radius).map(([name, value]) => (
          <div
            data-radius-token={name}
            key={name}
            style={{ borderRadius: value, height: 32, width: 32 }}
          />
        ))}
      </div>
    );

    for (const [name, value] of Object.entries(spacing)) {
      const el = container.querySelector<HTMLElement>(`[data-spacing-token="${name}"]`);
      expect(el).not.toBeNull();
      expect(el!.getBoundingClientRect().width).toBeCloseTo(value, 2);
    }

    for (const [name, value] of Object.entries(radius)) {
      const el = container.querySelector<HTMLElement>(`[data-radius-token="${name}"]`);
      expect(el).not.toBeNull();
      expect(getComputedStyle(el!).borderTopLeftRadius).toBe(
        value === 9999 ? "9999px" : `${value}px`
      );
    }

    const a11y = await axe.run({
      include: [container],
      exclude: [["[data-measurement-badge]"]],
    });
    expect(a11y.violations).toEqual([]);
  });
});
