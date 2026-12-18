import "@comma/ui/styles.css";
import { cleanup, render } from "@comma/test-utils/render";
import { afterEach, describe, expect, it } from "vitest";
import { page } from "vitest/browser";
import { Avatar, InboxIcon, LeftRail, ListChecksIcon, PuzzleIcon } from "../../index";
import { HomeFilledIcon } from "../../icons";

afterEach(cleanup);

function cornerRadii(element: HTMLElement) {
  const style = getComputedStyle(element);
  return [
    style.borderTopLeftRadius,
    style.borderTopRightRadius,
    style.borderBottomRightRadius,
    style.borderBottomLeftRadius,
  ].map((value) => Number.parseFloat(value));
}

describe("LeftRail", () => {
  it("marks Home as current page and renders Settings", async () => {
    await page.viewport(640, 640);
    render(
      <div className="flex h-[600px] bg-window">
        <LeftRail />
      </div>
    );

    await expect
      .element(page.getByRole("button", { name: "Home" }))
      .toHaveAttribute("aria-current", "page");
    await expect
      .element(page.getByRole("button", { name: "Plugins" }))
      .not.toHaveAttribute("aria-current");
    await expect.element(page.getByRole("button", { name: "Settings" })).toBeVisible();
  });

  it("renders unread badge on Inbox item when badge is set", async () => {
    await page.viewport(640, 640);
    render(
      <div className="flex h-[600px] bg-window">
        <LeftRail
          items={[
            { icon: <HomeFilledIcon />, id: "home", label: "Home", selected: true },
            { badge: true, icon: <InboxIcon />, id: "inbox", label: "Inbox" },
            { icon: <ListChecksIcon mode="raw" />, id: "tasks", label: "Tasks" },
            { icon: <PuzzleIcon />, id: "plugins", label: "Plugins" },
          ]}
        />
      </div>
    );

    const inbox = page.getByRole("button", { name: "Inbox" });
    await expect.element(inbox).toBeVisible();
    expect(
      inbox.element().querySelector('[data-slot="left-rail-item-badge"]')
    ).not.toBeNull();
  });

  it("renders a 44px icon-only rail with centered 32x32 slots, 20px icons, and a 24px avatar", async () => {
    await page.viewport(640, 640);
    render(
      <div className="flex h-[600px] bg-window">
        <LeftRail
          items={[
            { icon: <HomeFilledIcon />, id: "home", label: "Home", selected: true },
            { badge: true, icon: <InboxIcon />, id: "inbox", label: "Inbox" },
            { icon: <ListChecksIcon mode="raw" />, id: "tasks", label: "Tasks" },
            { icon: <PuzzleIcon />, id: "plugins", label: "Plugins" },
          ]}
          footerItem={{
            badge: true,
            icon: <Avatar name="Ada" size="xs" />,
            iconShape: "circle",
            id: "account",
            label: "Account",
          }}
        />
      </div>
    );

    const rail = document.querySelector<HTMLElement>("aside")!;
    const railRect = rail.getBoundingClientRect();
    const railCenterX = railRect.left + railRect.width / 2;
    expect(Math.round(railRect.width)).toBe(44);
    expect(railCenterX - railRect.left).toBe(22);

    const home = page.getByRole("button", { name: "Home" }).element();
    const homeIcon = home.querySelector<HTMLElement>(
      '[data-slot="left-rail-item-icon"]'
    )!;
    const homeSvg = homeIcon.querySelector<SVGElement>("svg")!;
    const homeLabel = home.querySelector<HTMLElement>(
      '[data-slot="left-rail-item-label"]'
    )!;
    const homeRect = home.getBoundingClientRect();
    const homeIconRect = homeIcon.getBoundingClientRect();
    const homeSvgRect = homeSvg.getBoundingClientRect();
    const homeLabelRect = homeLabel.getBoundingClientRect();

    expect(Math.round(homeRect.height)).toBe(40);
    expect(Math.round(homeIconRect.width)).toBe(32);
    expect(Math.round(homeIconRect.height)).toBe(32);
    expect(Math.round(homeSvgRect.width)).toBe(20);
    expect(Math.round(homeSvgRect.height)).toBe(20);
    expect(
      Math.abs(homeIconRect.left + homeIconRect.width / 2 - railCenterX)
    ).toBeLessThanOrEqual(0.5);
    expect(
      Math.abs(homeSvgRect.left + homeSvgRect.width / 2 - railCenterX)
    ).toBeLessThanOrEqual(0.5);
    expect(homeIconRect.left).toBeGreaterThanOrEqual(homeRect.left - 0.5);
    expect(homeIconRect.right).toBeLessThanOrEqual(homeRect.right + 0.5);
    expect(homeIconRect.top).toBeGreaterThanOrEqual(homeRect.top - 0.5);
    expect(homeIconRect.bottom).toBeLessThanOrEqual(homeRect.bottom + 0.5);
    expect(homeLabelRect.width).toBeLessThanOrEqual(1);
    expect(homeLabelRect.height).toBeLessThanOrEqual(1);

    const inbox = page.getByRole("button", { name: "Inbox" }).element();
    expect(Math.round(inbox.getBoundingClientRect().top - homeRect.bottom)).toBe(4);
    const inboxBadge = inbox.querySelector<HTMLElement>(
      '[data-slot="left-rail-item-badge"]'
    )!;
    expect(inboxBadge.getBoundingClientRect().right).toBeLessThanOrEqual(
      railRect.right + 0.5
    );

    const account = page.getByRole("button", { name: "Account" }).element();
    const accountRect = account.getBoundingClientRect();
    const accountSlot = account.querySelector<HTMLElement>(
      '[data-slot="left-rail-item-icon"]'
    )!;
    const accountSlotRect = accountSlot.getBoundingClientRect();
    const accountAvatar = accountSlot.querySelector<HTMLElement>('[aria-label="Ada"]')!;
    const accountAvatarRect = accountAvatar.getBoundingClientRect();
    const accountBadge = account.querySelector<HTMLElement>(
      '[data-slot="left-rail-item-badge"]'
    )!;

    expect(Math.round(accountRect.height)).toBe(40);
    expect(Math.round(accountSlotRect.width)).toBe(32);
    expect(Math.round(accountSlotRect.height)).toBe(32);
    const homeRadii = cornerRadii(homeIcon);
    const accountRadii = cornerRadii(accountSlot);
    expect(homeRadii.every((radius) => radius > 0 && radius < 16)).toBe(true);
    expect(accountRadii.every((radius) => radius >= 16)).toBe(true);
    expect(Math.round(accountAvatarRect.width)).toBe(24);
    expect(Math.round(accountAvatarRect.height)).toBe(24);
    expect(
      Math.abs(accountSlotRect.left + accountSlotRect.width / 2 - railCenterX)
    ).toBeLessThanOrEqual(0.5);
    expect(
      Math.abs(accountAvatarRect.left + accountAvatarRect.width / 2 - railCenterX)
    ).toBeLessThanOrEqual(0.5);
    expect(accountSlotRect.left).toBeGreaterThanOrEqual(accountRect.left - 0.5);
    expect(accountSlotRect.right).toBeLessThanOrEqual(accountRect.right + 0.5);
    expect(accountSlotRect.top).toBeGreaterThanOrEqual(accountRect.top - 0.5);
    expect(accountSlotRect.bottom).toBeLessThanOrEqual(accountRect.bottom + 0.5);
    expect(accountBadge.getBoundingClientRect().right).toBeLessThanOrEqual(
      railRect.right + 0.5
    );
  });

  it("stays fixed at 44px on a narrow viewport while primary content shrinks beside it", async () => {
    await page.viewport(320, 640);
    render(
      <div className="flex h-[600px] w-full bg-window">
        <LeftRail />
        <div className="min-w-0 flex-1" data-testid="narrow-content">
          Main content
        </div>
      </div>
    );

    const rail = document.querySelector<HTMLElement>("aside")!;
    const content = page.getByTestId("narrow-content").element();
    expect(Math.round(rail.getBoundingClientRect().width)).toBe(44);
    expect(Math.round(content.getBoundingClientRect().width)).toBe(276);
  });
});
