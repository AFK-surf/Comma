import "@comma/ui/styles.css";

import { MoreHorizontalIcon } from "@comma/ui/components/icons";
import { SettingsSectionView } from "@comma/ui/components/settings-panel";
import { createRoot, type Root } from "react-dom/client";
import { afterEach, describe, expect, it, vi } from "vitest";
import { commands, page } from "vitest/browser";

// A row's action and its dropdown stand side by side: in real Chromium they
// must be one control size at each font size the reader can choose.

let root: Root | undefined;
let host: HTMLDivElement | undefined;
afterEach(async () => {
  await commands.mouseLeaveFrame();
  root?.unmount();
  root = undefined;
  host?.remove();
  host = undefined;
  document.documentElement.style.fontSize = "";
  document.documentElement.classList.remove("dark");
  await commands.emulateMedia({ reducedMotion: "no-preference" });
});

const mount = (ui: Parameters<Root["render"]>[0]) => {
  host = document.createElement("div");
  host.style.width = "720px";
  document.body.append(host);
  root = createRoot(host);
  root.render(ui);
  return host;
};

// A stand-in for a row's model picker: a fixed-width button.
const picker = (name: string) => (
  <button className="h-8 w-40 rounded-md border" type="button">
    {name}
  </button>
);

const clickAt = async (x: number, y: number) => {
  await commands.mouseMove(x, y);
  await commands.mouseDown();
  await commands.mouseUp();
};

describe("a settings row's action", () => {
  it("matches the row's dropdown in height, radius, border and text", async () => {
    const onPress = vi.fn();
    const container = mount(
      <SettingsSectionView
        section={{
          id: "mesh",
          title: "Computers over the mesh",
          items: [
            {
              id: "mesh.mode",
              title: "Reach my computers",
              description: "Restart Comma to apply.",
              action: { label: "Restart", onPress },
              control: {
                type: "dropdown",
                value: "on",
                items: [
                  { id: "off", label: "Off" },
                  { id: "on", label: "On" },
                ],
              },
            },
          ],
        }}
      />
    );
    const restart = page.getByRole("button", { name: "Restart" });
    await expect.element(restart).toBeInTheDocument();
    const action = restart.element() as HTMLElement;
    const select = Array.from(
      container.querySelectorAll<HTMLElement>('[data-slot="settings-control"] button')
    ).find((button) => button !== action)!;
    expect(select).toHaveTextContent("On");

    // Small, default and large, as Settings › Appearance sets the root size.
    for (const rootFontSize of [14.4, 16, 17.6]) {
      // Reading a box lays the page out again at this size.
      document.documentElement.style.fontSize = `${rootFontSize}px`;
      const a = getComputedStyle(action);
      const s = getComputedStyle(select);
      const actionBox = action.getBoundingClientRect();
      const selectBox = select.getBoundingClientRect();
      expect(actionBox.height).toBeCloseTo(selectBox.height, 1);
      expect(actionBox.top + actionBox.height / 2).toBeCloseTo(
        selectBox.top + selectBox.height / 2,
        1
      );
      expect(a.borderTopLeftRadius).toBe(s.borderTopLeftRadius);
      expect(a.borderTopWidth).toBe(s.borderTopWidth);
      expect(a.borderTopColor).toBe(s.borderTopColor);
      expect(a.fontSize).toBe(s.fontSize);
    }

    await restart.click();
    expect(onPress).toHaveBeenCalledOnce();
  });

  it("renders an icon-only menu trigger at 28px across font sizes with a visible hover fill in light and dark mode", async () => {
    await page.viewport(960, 640);
    const onRemove = vi.fn();
    const container = mount(
      <SettingsSectionView
        section={{
          id: "models",
          title: "Allowed models",
          items: [
            {
              id: "models.opus",
              title: "Claude Opus",
              density: "dense",
              control: {
                type: "menu",
                label: "Actions for Claude Opus",
                icon: <MoreHorizontalIcon className="size-4" />,
                items: [{ id: "remove", label: "Remove", onPress: onRemove }],
              },
            },
          ],
        }}
      />
    );

    const triggerLocator = page.getByRole("button", {
      name: "Actions for Claude Opus",
    });
    await expect.element(triggerLocator).toBeVisible();
    const trigger = triggerLocator.element() as HTMLElement;
    const row = container.querySelector<HTMLElement>('[data-slot="settings-row"]')!;

    for (const rootFontSize of [14.4, 16, 17.6]) {
      document.documentElement.style.fontSize = `${rootFontSize}px`;
      const box = trigger.getBoundingClientRect();
      expect(box.width).toBeCloseTo(28, 1);
      expect(box.height).toBeCloseTo(28, 1);
    }
    document.documentElement.style.fontSize = "";

    for (const dark of [false, true]) {
      document.documentElement.classList.toggle("dark", dark);
      const box = trigger.getBoundingClientRect();
      await commands.mouseMove(box.left + box.width / 2, box.top + box.height / 2);
      const hoveredBg = getComputedStyle(trigger).backgroundColor;
      const rowBg = getComputedStyle(row).backgroundColor;
      expect(hoveredBg).not.toBe("rgba(0, 0, 0, 0)");
      expect(hoveredBg).not.toBe("transparent");
      expect(hoveredBg).not.toBe(rowBg);
    }

    await triggerLocator.click();
    await commands.mouseLeaveFrame();
    const openBg = getComputedStyle(trigger).backgroundColor;
    expect(trigger).toHaveAttribute("aria-expanded", "true");
    expect(openBg).not.toBe("rgba(0, 0, 0, 0)");
    expect(openBg).not.toBe("transparent");
  });

  it("keeps a row's overflow menu before its picker, unpressable until the row is hovered", async () => {
    await page.viewport(960, 640);
    const container = mount(
      <SettingsSectionView
        section={{
          id: "agents",
          title: "Agents",
          items: [
            {
              id: "agents.router",
              title: "Router",
              controlLeading: picker("Built-in"),
              overflow: {
                type: "menu",
                label: "Actions for Router",
                icon: <MoreHorizontalIcon className="size-4" />,
                items: [{ id: "rename", label: "Rename", onPress: vi.fn() }],
              },
            },
            {
              id: "agents.worker",
              title: "Worker",
              controlLeading: picker("Automatic"),
            },
          ],
        }}
      />
    );
    const trigger = page.getByRole("button", { name: "Actions for Router" });
    await expect.element(trigger).toBeInTheDocument();
    const menu = trigger.element() as HTMLElement;
    const slot = container.querySelector<HTMLElement>(
      '[data-slot="settings-row-overflow"]'
    )!;
    const router = page.getByRole("button", { name: "Built-in" }).element();
    const worker = page.getByRole("button", { name: "Automatic" }).element();
    const routerBox = router.getBoundingClientRect();
    const menuBox = menu.getBoundingClientRect();

    // At rest: the pickers end on one edge, the menu before them, unseen and not pressable.
    expect(routerBox.right).toBeCloseTo(worker.getBoundingClientRect().right, 1);
    expect(menuBox.right).toBeLessThanOrEqual(routerBox.left);
    expect(getComputedStyle(slot).opacity).toBe("0");
    expect(
      document.elementFromPoint(
        menuBox.left + menuBox.width / 2,
        menuBox.top + menuBox.height / 2
      )
    ).not.toBe(menu);

    // Hovering the row shows it in place; the picker beside it does not move.
    const title = page.getByText("Router").element().getBoundingClientRect();
    await commands.mouseMove(title.left + 4, title.top + title.height / 2);
    // Its fade runs to its end at once: the state after it, not real time, is under test.
    for (const fade of slot.getAnimations()) fade.finish();
    expect(getComputedStyle(slot).opacity).toBe("1");
    expect(getComputedStyle(slot).pointerEvents).toBe("auto");
    expect(router.getBoundingClientRect()).toEqual(routerBox);
    expect(menu.getBoundingClientRect()).toEqual(menuBox);

    // Its menu open, it stays shown after the pointer leaves the row.
    await trigger.click();
    await expect.element(page.getByRole("menu")).toBeVisible();
    await commands.mouseLeaveFrame();
    await expect.element(trigger).toHaveAttribute("aria-expanded", "true");
    expect(getComputedStyle(slot).opacity).toBe("1");

    // Shut from the keyboard, focus comes back to it, and it stays shown while focused.
    await commands.keyboardPress("Escape");
    for (const animation of document.getAnimations()) animation.finish();
    await expect.element(page.getByRole("menu")).not.toBeInTheDocument();
    await expect.element(trigger).toHaveAttribute("aria-expanded", "false");
    await expect.element(trigger).toHaveFocus();
    for (const fade of slot.getAnimations()) fade.finish();
    expect(getComputedStyle(slot).opacity).toBe("1");
  });

  it("opens an onOpen row from blank space in its lower half, icon, description, and trailing edge while keeping trailing buttons above it", async () => {
    await page.viewport(960, 640);
    const onOpen = vi.fn();
    const onMeterPress = vi.fn();
    const container = mount(
      <SettingsSectionView
        section={{
          id: "profiles",
          title: "Profiles",
          items: [
            {
              id: "models.profile.openai-pro",
              title: "alice@example.com",
              description: "OpenAI · Pro",
              icon: <span data-slot="test-profile-icon">O</span>,
              controlLeading: (
                <button onClick={onMeterPress} type="button">
                  Weekly 100%
                </button>
              ),
              onOpen,
            },
          ],
        }}
      />
    );

    const openButton = page.getByRole("button", { name: "alice@example.com" });
    await expect.element(openButton).toBeVisible();
    const openEl = openButton.element() as HTMLElement;
    const row = container.querySelector<HTMLElement>('[data-slot="settings-row"]')!;
    const icon = container.querySelector<HTMLElement>(
      '[data-slot="test-profile-icon"]'
    )!;
    const description = page.getByText("OpenAI · Pro").element() as HTMLElement;
    const chevron = container.querySelector<HTMLElement>(
      '[data-slot="settings-row-chevron"]'
    )!;
    const meter = page
      .getByRole("button", { name: "Weekly 100%" })
      .element() as HTMLElement;

    const rowBox = row.getBoundingClientRect();
    const iconBox = icon.getBoundingClientRect();
    const descBox = description.getBoundingClientRect();
    const chevronBox = chevron.getBoundingClientRect();
    const meterBox = meter.getBoundingClientRect();

    // Blank areas in the lower half of the row (right of the short description text, in the gap, and in bottom padding).
    const lowerBlankInsideDescX = descBox.right - 20;
    const lowerBlankInsideDescY = descBox.top + descBox.height / 2;
    const lowerGapX = descBox.right + (meterBox.left - descBox.right) / 2;
    const lowerGapY = rowBox.top + rowBox.height * 0.78;
    const bottomPaddingY = rowBox.bottom - 6;

    const openTargets: Array<[string, number, number]> = [
      [
        "lower-half blank space beside description",
        lowerBlankInsideDescX,
        lowerBlankInsideDescY,
      ],
      ["lower-half gap before control", lowerGapX, lowerGapY],
      ["bottom row padding", lowerBlankInsideDescX, bottomPaddingY],
      ["description text", descBox.left + 12, descBox.top + descBox.height / 2],
      [
        "leading icon",
        iconBox.left + iconBox.width / 2,
        iconBox.top + iconBox.height / 2,
      ],
      [
        "trailing chevron",
        chevronBox.left + chevronBox.width / 2,
        chevronBox.top + chevronBox.height / 2,
      ],
    ];

    for (const [label, x, y] of openTargets) {
      onOpen.mockClear();
      expect(document.elementFromPoint(x, y), label).toBe(openEl);
      await clickAt(x, y);
      expect(onOpen, label).toHaveBeenCalledOnce();
    }

    // Trailing button in controlLeading (e.g. quota meter tooltip trigger) stays above the row's stretched hit target.
    onOpen.mockClear();
    onMeterPress.mockClear();
    const meterX = meterBox.left + meterBox.width / 2;
    const meterY = meterBox.top + meterBox.height / 2;
    expect(document.elementFromPoint(meterX, meterY)).toBe(meter);
    await clickAt(meterX, meterY);
    expect(onMeterPress).toHaveBeenCalledOnce();
    expect(onOpen).not.toHaveBeenCalled();

    // Reduced-motion mode must not re-introduce a scale containing block on the stretched button.
    await commands.emulateMedia({ reducedMotion: "reduce" });
    onOpen.mockClear();
    expect(getComputedStyle(openEl).scale).toBe("none");
    expect(
      document.elementFromPoint(lowerBlankInsideDescX, lowerBlankInsideDescY)
    ).toBe(openEl);
    await clickAt(lowerBlankInsideDescX, lowerBlankInsideDescY);
    expect(onOpen).toHaveBeenCalledOnce();
  });
});
