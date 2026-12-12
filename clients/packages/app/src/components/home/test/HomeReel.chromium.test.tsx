import "@comma/app/styles.css";
import { ReloadIcon } from "@comma/ui/components/icons";
import { CommaI18nProvider } from "@comma/i18n/react";
import { cleanup, render } from "@comma/test-utils/render";
import { Button as AriaButton } from "react-aria-components";
import { afterEach, describe, expect, it } from "vitest";
import { page, userEvent } from "vitest/browser";
import { HomeReel } from "../HomeReel";

afterEach(() => {
  cleanup();
  document.documentElement.classList.remove("dark");
  document.documentElement.removeAttribute("data-theme");
});

function renderReel() {
  document.documentElement.classList.add("dark");
  document.documentElement.setAttribute("data-theme", "Dark mode");
  render(
    <CommaI18nProvider locale="zh-CN">
      <HomeReel
        label="待拍板"
        onClose={() => {}}
        open
        stage={{
          actions: [],
          current: 0,
          node: <div style={{ height: 200, width: 320 }} />,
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
});
