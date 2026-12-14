import "@comma/app/styles.css";
import { ReloadIcon } from "@comma/ui/components/icons";
import { CommaI18nProvider } from "@comma/i18n/react";
import { cleanup, render } from "@comma/test-utils/render";
import { Button as AriaButton } from "react-aria-components";
import { afterEach, describe, expect, it, vi } from "vitest";
import { page, userEvent } from "vitest/browser";
import { HomeReel } from "../HomeReel";

afterEach(() => {
  cleanup();
  document.documentElement.classList.remove("dark");
  document.documentElement.removeAttribute("data-theme");
});

function renderReel({
  dark = true,
  onClose = () => {},
}: {
  dark?: boolean;
  onClose?: () => void;
} = {}) {
  if (dark) {
    document.documentElement.classList.add("dark");
    document.documentElement.setAttribute("data-theme", "Dark mode");
  }
  render(
    <CommaI18nProvider locale="zh-CN">
      <HomeReel
        label="待拍板"
        onClose={onClose}
        open
        stage={{
          actions: [],
          current: 0,
          node: (
            <div data-testid="reel-card-body" style={{ height: 200, width: 320 }}>
              卡片正文
            </div>
          ),
          onStep: () => {},
          peers: [],
          total: 1,
        }}
        tools={
          <AriaButton aria-label="刷新简报" className="comma-fp-refresh-btn">
            <ReloadIcon aria-hidden />
          </AriaButton>
        }
      />
    </CommaI18nProvider>
  );
  for (const animation of document.getAnimations()) animation.finish();
}

describe("HomeReel corner buttons", () => {
  it("ring the keyboard-focused close in white on the scrim, without the system accent outline", async () => {
    await page.viewport(640, 360);
    renderReel();
    const close = page.getByRole("button", { name: "关闭" }).element() as HTMLElement;

    await userEvent.keyboard("{Tab}");

    expect(document.activeElement).toBe(close);
    await expect
      .element(page.getByRole("button", { name: "关闭" }))
      .toHaveAttribute("data-focus-visible");
    // Land the shared button transition on its end value.
    for (const animation of close.getAnimations()) animation.finish();
    expect(getComputedStyle(close).boxShadow).toContain("rgba(255, 255, 255, 0.5)");
    expect(getComputedStyle(close).outlineStyle).toBe("none");
  });

  it("draw no ring on a close focused after the pointer", async () => {
    await page.viewport(640, 360);
    renderReel();
    const close = page.getByRole("button", { name: "关闭" }).element() as HTMLElement;

    // A pointer press, then the reel's own focus move to the close. Forced: the button
    // never passes Playwright's "visible and stable" check inside the open reel.
    await userEvent.click(page.getByRole("button", { name: "刷新简报" }), {
      force: true,
    });
    close.focus();

    expect(document.activeElement).toBe(close);
    expect(close.hasAttribute("data-focus-visible")).toBe(false);
    const style = getComputedStyle(close);
    expect(style.outlineStyle).toBe("none");
    expect(style.boxShadow).toBe("none");
  });

  it("closes when clicking outside the card on the scrim, and stays open when clicking inside the card", async () => {
    await page.viewport(960, 640);
    const onClose = vi.fn();
    renderReel({ onClose });

    const cardBody = page.getByTestId("reel-card-body");
    await userEvent.click(cardBody);
    expect(onClose).not.toHaveBeenCalled();

    const dialog = page
      .getByRole("dialog", { name: "待拍板" })
      .element() as HTMLElement;
    const modal = dialog.parentElement as HTMLElement;
    const overlay = modal.parentElement as HTMLElement;

    // A point on the dark scrim to the left of the centered card hits the overlay directly.
    expect(document.elementFromPoint(40, 320)).toBe(overlay);
    expect(getComputedStyle(overlay).getPropertyValue("-webkit-app-region")).toBe(
      "no-drag"
    );

    await userEvent.click(overlay, { position: { x: 40, y: 320 } });
    expect(onClose).toHaveBeenCalledTimes(1);
  });

  it("keeps corner button hover styles active under CSS :hover and above the card column", async () => {
    await page.viewport(640, 360);
    renderReel({ dark: false });

    const closeLocator = page.getByRole("button", { name: "关闭" });
    const refreshLocator = page.getByRole("button", { name: "刷新简报" });
    const close = closeLocator.element() as HTMLElement;
    const refresh = refreshLocator.element() as HTMLElement;

    // Corner buttons sit above the card column even in compact viewports.
    const closeRect = close.getBoundingClientRect();
    const refreshRect = refresh.getBoundingClientRect();
    expect(
      close.contains(
        document.elementFromPoint(
          closeRect.left + closeRect.width / 2,
          closeRect.top + closeRect.height / 2
        )
      )
    ).toBe(true);
    expect(
      refresh.contains(
        document.elementFromPoint(
          refreshRect.left + refreshRect.width / 2,
          refreshRect.top + refreshRect.height / 2
        )
      )
    ).toBe(true);

    // Hover wash still applies via CSS :hover even if React Aria drops data-hovered.
    await userEvent.hover(closeLocator);
    close.removeAttribute("data-hovered");
    for (const animation of close.getAnimations()) animation.finish();
    expect(getComputedStyle(close).backgroundColor).toBe("rgba(255, 255, 255, 0.1)");

    await userEvent.hover(refreshLocator);
    refresh.removeAttribute("data-hovered");
    for (const animation of refresh.getAnimations()) animation.finish();
    expect(getComputedStyle(refresh).backgroundColor).toBe("rgba(255, 255, 255, 0.1)");
    expect(getComputedStyle(refresh).color).toBe("rgba(255, 255, 255, 0.9)");
  });
});
