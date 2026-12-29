import "@comma/app/styles.css";
import { ReloadIcon } from "@comma/ui/components/icons";
import { CommaI18nProvider } from "@comma/i18n/react";
import { cleanup, render } from "@comma/test-utils/render";
import { Toaster } from "@comma/ui/components/toast";
import { Button as AriaButton } from "react-aria-components";
import { afterEach, describe, expect, it, vi } from "vitest";
import { page, userEvent } from "vitest/browser";
import { HomeDesk } from "../HomeDesk";
import { HomeReel, type HomeReelPeer } from "../HomeReel";
import type { HomeReviewItem } from "../homeReviewModels";

afterEach(() => {
  cleanup();
  localStorage.clear();
  document.documentElement.classList.remove("dark");
  document.documentElement.removeAttribute("data-theme");
});

const twoPeers: HomeReelPeer[] = ["First decision", "Second decision"].map((title) => ({
  id: title,
  glyph: null,
  source: "Gmail",
  title,
}));

function Reel({
  onClose = () => {},
  open,
  peers = [],
}: {
  onClose?: () => void;
  open: boolean;
  peers?: readonly HomeReelPeer[];
}) {
  return (
    <CommaI18nProvider locale="zh-CN">
      <HomeReel
        label="待拍板"
        onClose={onClose}
        open={open}
        stage={{
          actions: [],
          current: 0,
          node: (
            <div data-testid="reel-card-body" style={{ height: 200, width: 320 }}>
              卡片正文
            </div>
          ),
          onStep: () => {},
          peers,
          total: Math.max(1, peers.length),
        }}
        tools={
          <AriaButton aria-label="刷新简报" className="comma-fp-refresh-btn">
            <ReloadIcon aria-hidden />
          </AriaButton>
        }
      />
    </CommaI18nProvider>
  );
}

function renderReel({
  dark = true,
  onClose,
}: {
  dark?: boolean;
  onClose?: () => void;
} = {}) {
  if (dark) {
    document.documentElement.classList.add("dark");
    document.documentElement.setAttribute("data-theme", "Dark mode");
  }
  render(<Reel {...(onClose ? { onClose } : {})} open />);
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

function deckItems(): HomeReviewItem[] {
  return [
    {
      id: "routine:mail:first",
      kind: "routine",
      snoozeKey: "https://mail.example.com/1",
      title: "First decision waiting for review",
      reason: "Gmail waiting 2h",
      sourceLabel: "Gmail",
      sourceUrl: "https://mail.example.com/1",
      body: {
        kind: "draft_reply",
        draft: {
          body: "Sounds good, let's ship it.",
          recipient: "lin@example.com",
          subject: "Re: Release sign-off",
        },
      },
      primaryAction: { kind: "send_reply", label: "Send reply" },
      discussPrompt: "Discuss first decision",
    },
    {
      id: "routine:slack:second",
      kind: "routine",
      snoozeKey: "https://slack.example.com/2",
      title: "Second decision waiting beside the first",
      reason: "Slack mention",
      sourceLabel: "Slack",
      sourceUrl: "https://slack.example.com/2",
      body: {
        kind: "draft_reply",
        draft: {
          body: "Confirmed.",
          recipient: "#release",
          subject: "Release check",
        },
      },
      primaryAction: { kind: "send_reply", label: "Send reply" },
      discussPrompt: "Discuss second decision",
    },
  ];
}

function renderCollapsedHome() {
  localStorage.setItem("comma.home.greetCollapsed", "1");
  render(
    <CommaI18nProvider locale="en">
      <Toaster />
      <div
        data-testid="home-panel-frame"
        style={{
          display: "flex",
          height: "100vh",
          position: "relative",
          width: "100vw",
        }}
      >
        <HomeDesk
          items={deckItems()}
          onExecute={vi.fn()}
          renderRouterChat={() => <div style={{ flex: 1 }} />}
          workspaceId="ws-test"
        />
      </div>
    </CommaI18nProvider>
  );
  for (const animation of document.getAnimations()) animation.finish();
}

describe("To decide pill spacing and HomeReel entrance", () => {
  it("anchors the To decide pill 12px from both top and left panel edges at wide collapsed and narrow viewports", async () => {
    for (const width of [960, 480]) {
      cleanup();
      await page.viewport(width, 720);
      renderCollapsedHome();

      const frame = page.getByTestId("home-panel-frame").element() as HTMLElement;
      const pill = page.getByTestId("fp-deck-pill").element() as HTMLElement;
      const frameRect = frame.getBoundingClientRect();
      const pillRect = pill.getBoundingClientRect();

      expect(Math.round(pillRect.left - frameRect.left)).toBe(12);
      expect(Math.round(pillRect.top - frameRect.top)).toBe(12);

      // Pill stays clickable above the collapsed left rail handle across its whole width.
      const hitLeft = document.elementFromPoint(
        pillRect.left + 2,
        pillRect.top + pillRect.height / 2
      );
      expect(pill.contains(hitLeft)).toBe(true);
    }
  });

  it("opens HomeReel centered without diagonal drift and fans side peers outward from center", async () => {
    await page.viewport(960, 720);
    const { rerender } = render(<Reel open peers={twoPeers} />);

    const col = document.querySelector(".comma-ig-reel-column") as HTMLElement;
    const peer = document.querySelector(
      '.comma-ig-reel-peer[data-near="true"]'
    ) as HTMLElement;
    expect(col).not.toBeNull();
    expect(peer).not.toBeNull();

    const colAnim = col.getAnimations()[0];
    const peerAnim = peer.getAnimations()[0];
    expect(colAnim).toBeDefined();
    expect(peerAnim).toBeDefined();

    colAnim!.pause();
    peerAnim!.pause();

    // At t = 0: center card starts horizontally centered below its resting y,
    // never diagonally displaced toward the top-left pill or clipped off top.
    colAnim!.currentTime = 0;
    peerAnim!.currentTime = 0;
    const colStart = col.getBoundingClientRect();
    const peerStart = peer.getBoundingClientRect();

    // Settled pose: finish animations and compare start vs rest.
    colAnim!.finish();
    peerAnim!.finish();
    const colRest = col.getBoundingClientRect();
    const peerRest = peer.getBoundingClientRect();

    const startCenterX = colStart.left + colStart.width / 2;
    const restCenterX = colRest.left + colRest.width / 2;
    const startCenterY = colStart.top + colStart.height / 2;
    const restCenterY = colRest.top + colRest.height / 2;

    expect(Math.abs(startCenterX - restCenterX)).toBeLessThan(1);
    expect(startCenterY).toBeGreaterThan(restCenterY + 6);
    expect(colStart.top).toBeGreaterThan(20);

    // Right flanking peer starts slightly closer to center and fans outward to rest.
    const peerStartCenterX = peerStart.left + peerStart.width / 2;
    const peerRestCenterX = peerRest.left + peerRest.width / 2;
    expect(peerStartCenterX).toBeLessThan(peerRestCenterX - 10);

    // Closing clears opening state immediately so exit never competes with enter.
    rerender(<Reel open={false} peers={twoPeers} />);
    const stage = document.querySelector(".comma-ig-reel-stage");
    expect(stage?.getAttribute("data-opening")).not.toBe("true");
  });
});
