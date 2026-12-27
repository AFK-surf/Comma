import "@comma/app/styles.css";
import type { Collaboration } from "@comma/core/contract";
import { CommaI18nProvider } from "@comma/i18n/react";
import { cleanup, render } from "@comma/test-utils/render";
import type { CSSProperties } from "react";
import { afterEach, describe, expect, it, vi } from "vitest";
import { page, userEvent } from "vitest/browser";
import { HomeSpacesScope } from "../../homeSpacesFlag";
import { SpaceChrome } from "../../shell/SpaceChrome";
import { HomeDailyReminders } from "../HomeDailyReminders";

afterEach(() => {
  cleanup();
  document.documentElement.classList.remove("dark");
  document.documentElement.removeAttribute("data-theme");
});

function settleAnimations(element: Element) {
  for (const animation of element.getAnimations()) {
    animation.finish();
  }
}

function parseRgba(color: string): [number, number, number, number] {
  const m = color.match(
    /rgba?\(\s*([\d.]+)\s*,\s*([\d.]+)\s*,\s*([\d.]+)(?:\s*,\s*([\d.]+))?\s*\)/
  );
  if (m) {
    return [
      Number(m[1]),
      Number(m[2]),
      Number(m[3]),
      m[4] === undefined ? 1 : Number(m[4]),
    ];
  }
  const canvas = document.createElement("canvas");
  canvas.width = 1;
  canvas.height = 1;
  const ctx = canvas.getContext("2d")!;
  ctx.fillStyle = color;
  ctx.fillRect(0, 0, 1, 1);
  const d = ctx.getImageData(0, 0, 1, 1).data;
  return [d[0]!, d[1]!, d[2]!, d[3]! / 255];
}

function luminance([r, g, b]: [number, number, number, number]): number {
  return 0.2126 * r + 0.7152 * g + 0.0722 * b;
}

function makeCollabs(): Collaboration[] {
  return [
    {
      host: { email: "lin@example.com", id: "u-lin", name: "Alex Lin" },
      id: "c-member-1",
      invited_at: 800,
      members: [],
      status: "active",
      task: { group_id: "g-lin", id: "t-lin-1", workspace_id: "w-lin" },
      title: "这里得看看怎么办，让协作任务列表交互更自然一些",
    },
    {
      host: { email: "maya@example.com", id: "u-maya", name: "Maya Chen" },
      id: "c-member-2",
      invited_at: 700,
      members: [],
      status: "active",
      task: { group_id: "g-maya", id: "t-maya-2", workspace_id: "w-maya" },
      title: "帮我问问，这个监控流程为什么没有触发通知",
    },
  ];
}

function renderCollabs(dark = false) {
  if (dark) {
    document.documentElement.classList.add("dark");
    document.documentElement.setAttribute("data-theme", "Dark mode");
  } else {
    document.documentElement.classList.remove("dark");
    document.documentElement.removeAttribute("data-theme");
  }
  const onOpenCollaboration = vi.fn();
  const onLeaveCollaboration = vi.fn(() => true);
  render(
    <CommaI18nProvider locale="zh-CN">
      <div
        className="comma-fp-desk"
        style={
          {
            "--fp-col-bleed": "var(--spacing-lg)",
            background: "var(--color-main-panel-bg)",
            boxSizing: "border-box",
            flexDirection: "column",
            minHeight: 280,
            padding: "24px 28px",
            width: 360,
          } as CSSProperties
        }
      >
        <div
          data-testid="outside-target"
          style={{
            flexShrink: 0,
            height: 20,
            marginBottom: 8,
            width: "100%",
          }}
        />
        <HomeDailyReminders
          collaborations={makeCollabs()}
          currentUserId="u-me"
          items={[]}
          onLeaveCollaboration={onLeaveCollaboration}
          onOpenCollaboration={onOpenCollaboration}
          peopleEnabled
          tasks={[]}
        />
      </div>
    </CommaI18nProvider>
  );
  return { onLeaveCollaboration, onOpenCollaboration };
}

describe("HomeDailyReminders collaboration action trigger", () => {
  it("stays hidden at rest, aligns 20px with first line, uses gray hover fill, keeps title static, and hides after pointer menu close or row click", async () => {
    await page.viewport(420, 340);
    const { onOpenCollaboration } = renderCollabs(false);

    const outside = page.getByTestId("outside-target");
    await userEvent.hover(outside);

    const actions = page.getByTestId("fp-daily-collab-actions").first();
    const actionEl = actions.element() as HTMLElement;
    const actionsWrapper = actionEl.closest(
      ".comma-fp-daily-row-actions"
    ) as HTMLElement;
    const row = page.getByTestId("fp-daily-collab-row").first();
    const rowEl = row.element() as HTMLElement;
    const glyphEl = rowEl.querySelector(".comma-fp-daily-glyph") as HTMLElement;
    const titleEl = rowEl.querySelector(".comma-fp-daily-row-title") as HTMLElement;
    const avatarsEl = rowEl.querySelector(
      '[data-testid="fp-daily-collab-avatars"]'
    ) as HTMLElement;

    // Collaborator avatar stack (#7200) renders compactly below the title without overlapping it.
    const titleRectRest = titleEl.getBoundingClientRect();
    const avatarsRect = avatarsEl.getBoundingClientRect();
    expect(Math.round(avatarsRect.height)).toBe(16);
    expect(avatarsRect.top).toBeGreaterThanOrEqual(titleRectRest.bottom - 1);

    // Rest state: hidden and non-interactive (no alpha=0 click-through).
    settleAnimations(actionsWrapper);
    expect(getComputedStyle(actionsWrapper).opacity).toBe("0");
    expect(getComputedStyle(actionsWrapper).pointerEvents).toBe("none");

    // Row hover reveals a compact 20x20 trigger aligned with the first-line glyph without shifting title width.
    await userEvent.hover(row, { position: { x: 40, y: 18 } });
    settleAnimations(actionsWrapper);
    settleAnimations(rowEl);
    settleAnimations(actionEl);

    expect(getComputedStyle(actionsWrapper).opacity).toBe("1");
    expect(getComputedStyle(actionsWrapper).pointerEvents).toBe("auto");

    const rect = actionEl.getBoundingClientRect();
    const glyphRect = glyphEl.getBoundingClientRect();
    const titleRectHover = titleEl.getBoundingClientRect();
    const titlePadEnd = Number.parseFloat(getComputedStyle(titleEl).paddingInlineEnd);

    expect(Math.round(rect.width)).toBe(20);
    expect(Math.round(rect.height)).toBe(20);
    expect(
      Math.abs(rect.top + rect.height / 2 - (glyphRect.top + glyphRect.height / 2))
    ).toBeLessThanOrEqual(1.5);
    expect(Math.round(titleRectHover.width)).toBe(Math.round(titleRectRest.width));
    expect(titleRectHover.right - titlePadEnd).toBeLessThanOrEqual(rect.left - 4);
    expect(parseRgba(getComputedStyle(actionEl).backgroundColor)[3]).toBe(0);

    // Button hover uses a gray fill darker than the row's light hover wash.
    await userEvent.hover(actions);
    settleAnimations(actionEl);
    settleAnimations(rowEl);
    const rowRgbaLight = parseRgba(getComputedStyle(rowEl).backgroundColor);
    const btnRgbaLight = parseRgba(getComputedStyle(actionEl).backgroundColor);
    expect(btnRgbaLight[3]).toBeGreaterThan(0.95);
    expect(luminance(btnRgbaLight)).toBeLessThan(luminance(rowRgbaLight) - 8);

    // Open menu via pointer, then dismiss by clicking outside (force through React Aria's backdrop):
    // button must hide with no stuck focus ring.
    await userEvent.click(actions);
    await expect.element(page.getByRole("menu")).toBeVisible();
    await userEvent.click(outside, { force: true });
    await expect.element(page.getByRole("menu")).not.toBeInTheDocument();

    settleAnimations(actionsWrapper);
    settleAnimations(actionEl);
    expect(getComputedStyle(actionsWrapper).opacity).toBe("0");
    expect(getComputedStyle(actionsWrapper).pointerEvents).toBe("none");
    expect(actionEl.hasAttribute("data-focus-visible")).toBe(false);
    expect(getComputedStyle(actionEl).boxShadow).toBe("none");

    // Clicking the row opens the collaboration without leaving the action button stuck visible.
    await userEvent.click(row, { position: { x: 40, y: 18 } });
    expect(onOpenCollaboration).toHaveBeenCalledTimes(1);
    await userEvent.hover(outside);
    settleAnimations(actionsWrapper);
    expect(getComputedStyle(actionsWrapper).opacity).toBe("0");
    expect(getComputedStyle(actionsWrapper).pointerEvents).toBe("none");
  });

  it("uses a distinct gray hover fill in dark mode and supports keyboard Tab focus", async () => {
    await page.viewport(420, 340);
    renderCollabs(true);

    const outside = page.getByTestId("outside-target");
    await userEvent.hover(outside);

    const actions = page.getByTestId("fp-daily-collab-actions").first();
    const actionEl = actions.element() as HTMLElement;
    const actionsWrapper = actionEl.closest(
      ".comma-fp-daily-row-actions"
    ) as HTMLElement;
    const row = page.getByTestId("fp-daily-collab-row").first();
    const rowEl = row.element() as HTMLElement;

    // Hover the row first to reveal the trigger, then hover the trigger itself.
    await userEvent.hover(row, { position: { x: 40, y: 18 } });
    settleAnimations(actionsWrapper);
    await userEvent.hover(actions);
    settleAnimations(rowEl);
    settleAnimations(actionEl);

    const rowRgbaDark = parseRgba(getComputedStyle(rowEl).backgroundColor);
    const btnRgbaDark = parseRgba(getComputedStyle(actionEl).backgroundColor);
    expect(btnRgbaDark[3]).toBeGreaterThan(0.95);
    expect(luminance(btnRgbaDark)).toBeGreaterThan(luminance(rowRgbaDark) + 6);

    // Move pointer away, then Tab into row and trigger: keyboard focus must reveal the button.
    await userEvent.hover(outside);
    settleAnimations(actionsWrapper);
    expect(getComputedStyle(actionsWrapper).opacity).toBe("0");

    await userEvent.tab();
    expect(document.activeElement).toBe(rowEl);
    settleAnimations(actionsWrapper);
    expect(getComputedStyle(actionsWrapper).opacity).toBe("1");
    expect(getComputedStyle(actionsWrapper).pointerEvents).toBe("auto");

    await userEvent.tab();
    expect(document.activeElement).toBe(actionEl);
    settleAnimations(actionsWrapper);
    expect(actionEl.hasAttribute("data-focus-visible")).toBe(true);
    expect(getComputedStyle(actionsWrapper).opacity).toBe("1");
  });

  it.each([false, true])(
    "stands out on the Home Spaces sidebar as on its hovered row (dark %s)",
    async (dark) => {
      await page.viewport(420, 340);
      document.documentElement.classList.toggle("dark", dark);
      document.documentElement.setAttribute(
        "data-theme",
        dark ? "Dark mode" : "Light mode"
      );
      render(
        <CommaI18nProvider locale="zh-CN">
          <HomeSpacesScope enabled>
            <SpaceChrome
              className="comma-fp-side"
              style={
                {
                  "--fp-col-bleed": "var(--spacing-lg)",
                  boxSizing: "border-box",
                  minHeight: 280,
                  padding: "24px 28px",
                  width: 360,
                } as CSSProperties
              }
            >
              <HomeDailyReminders
                collaborations={makeCollabs()}
                currentUserId="u-me"
                items={[]}
                onLeaveCollaboration={() => true}
                onOpenCollaboration={() => undefined}
                peopleEnabled
                tasks={[]}
              />
            </SpaceChrome>
          </HomeSpacesScope>
        </CommaI18nProvider>
      );
      const row = page.getByTestId("fp-daily-collab-row").first();
      const actions = page.getByTestId("fp-daily-collab-actions").first();
      await userEvent.hover(row);
      await userEvent.hover(actions);
      settleAnimations(actions.element() as HTMLElement);
      settleAnimations(row.element() as HTMLElement);
      /** How much of the ink a fill lays over what it is on. */
      const share = (element: Element) =>
        parseRgba(getComputedStyle(element).backgroundColor)[3];
      expect(share(row.element())).toBeGreaterThan(0);
      expect(share(actions.element())).toBeGreaterThan(share(row.element()));
    }
  );
});
