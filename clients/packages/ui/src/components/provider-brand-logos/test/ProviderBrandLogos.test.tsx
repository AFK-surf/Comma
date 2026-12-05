import { render } from "@comma/test-utils/render";
import { describe, expect, it } from "vitest";
import {
  GithubProviderLogo,
  GmailProviderLogo,
  GoogleCalendarProviderLogo,
  GoogleDriveProviderLogo,
  GoogleProviderLogo,
  LinearProviderLogo,
  NotionProviderLogo,
  SlackProviderLogo,
} from "../ProviderBrandLogos";
import { LarkProviderLogo } from "../LarkProviderLogo";
import { SignalProviderMark } from "../SignalProviderLogo";
import { MicrosoftTeamsProviderLogo } from "../MeetingPlatformLogos";
import {
  resolveMeetingPlatformLogo,
  resolveProviderBrandLogo,
} from "../providerBrandLogoResolver";

describe("ProviderBrandLogos", () => {
  it.each([
    ["github", "github"],
    ["Gmail", "gmail"],
    ["Google Drive", "google-drive"],
    ["Google Workspace", "google"],
    ["google-calendar", "google-calendar"],
    ["google-colab", "google-colab"],
    ["colab", "google-colab"],
    ["linear", "linear"],
    ["notion", "notion"],
    ["outlook", "outlook"],
    ["slack", "slack"],
    ["Telegram", "telegram"],
    ["Signal", "signal"],
    ["Feishu", "feishu"],
    ["Lark", "lark"],
    ["PostHog", "posthog"],
    ["Stripe", "stripe"],
    ["Dropbox", "dropbox"],
    ["Fastmail", "fastmail"],
    ["Canva", "canva"],
    ["HubSpot", "hubspot"],
    ["amap", "amap"],
    ["baidu-maps", "baidu-maps"],
    ["tencent-maps", "tencent-maps"],
    ["didi", "didi"],
    ["luckin", "luckin"],
    ["qcc", "qcc"],
    ["zhipu-search", "zhipu-search"],
    ["gitee", "gitee"],
    ["tencent-docs", "tencent-docs"],
    ["flomo", "flomo"],
    ["pixso", "pixso"],
    ["feishu-project", "feishu-project"],
    ["meegle", "meegle"],
    ["wecom", "wecom"],
  ])("resolves %s to the %s identity artwork", (provider, expectedLogo) => {
    const Logo = resolveProviderBrandLogo(provider);
    expect(Logo).toBeDefined();

    const { container } = render(Logo ? <Logo /> : null);
    expect(container.querySelector("svg")).toHaveAttribute(
      "data-provider-logo",
      expectedLogo
    );
    expect(container.querySelector("svg")).not.toHaveAttribute("data-comma-icon");
  });

  it.each([
    ["Google Meet", "google-meet", true],
    ["Microsoft Teams", "microsoft-teams", true],
    ["FaceTime", "facetime", false],
    ["Slack", "slack", true],
    ["Feishu", "feishu", true],
    ["Zoom", undefined, false],
  ])(
    "resolves the detected meeting app %s to its mark on one app tile",
    (app, expectedLogo, tiled) => {
      const Logo = resolveMeetingPlatformLogo(app);
      const { container } = render(Logo ? <Logo /> : null);
      const svg = container.querySelector("svg");
      expect(svg?.getAttribute("data-provider-logo")).toBe(expectedLogo);
      // FaceTime's own artwork is its tile: it gets no second one.
      expect(svg?.hasAttribute("data-app-tile") ?? false).toBe(tiled);
      expect(container.querySelectorAll("[data-app-tile]").length).toBe(tiled ? 1 : 0);
    }
  );

  it("keeps two Teams marks' gradients apart", () => {
    const { container } = render(
      <>
        <MicrosoftTeamsProviderLogo />
        <MicrosoftTeamsProviderLogo />
      </>
    );
    const ids = [...container.querySelectorAll("[id]")].map((node) => node.id);
    expect(ids).toHaveLength(24);
    expect(new Set(ids).size).toBe(24);
  });

  it("renders the eight supplied provider marks as decorative 24px artwork", () => {
    const { container } = render(
      <>
        <GithubProviderLogo />
        <GmailProviderLogo />
        <GoogleProviderLogo />
        <GoogleCalendarProviderLogo />
        <GoogleDriveProviderLogo />
        <LinearProviderLogo />
        <NotionProviderLogo />
        <SlackProviderLogo />
      </>
    );

    const logos = [...container.querySelectorAll("svg[data-provider-logo]")];
    expect(logos).toHaveLength(8);
    for (const logo of logos) {
      expect(logo).toHaveAttribute("aria-hidden", "true");
      expect(logo).toHaveAttribute("focusable", "false");
      expect(logo).toHaveAttribute("height", "24");
      expect(logo).toHaveAttribute("viewBox");
      expect(logo).toHaveAttribute("width", "24");
    }
  });

  it("draws the Signal chip mark as the logo in white on a Signal-blue disc", () => {
    const { container } = render(<SignalProviderMark />);

    expect(container.querySelector("svg")).toHaveAttribute(
      "data-provider-logo",
      "signal"
    );
    expect(container.querySelector("circle")).toHaveAttribute("fill", "#3B45FD");
    const paths = [...container.querySelectorAll("path")];
    expect(paths).toHaveLength(2);
    for (const path of paths) {
      expect(path).toHaveAttribute("fill", "#FFFFFF");
    }
  });

  it("keeps mask and clip identifiers unique when logos repeat in a list", () => {
    const { container } = render(
      <>
        <GoogleProviderLogo />
        <GoogleProviderLogo />
        <GoogleCalendarProviderLogo />
        <GoogleCalendarProviderLogo />
        <GmailProviderLogo />
        <GmailProviderLogo />
        <LarkProviderLogo />
        <LarkProviderLogo />
      </>
    );

    const ids = [...container.querySelectorAll("mask[id], clipPath[id]")].map(
      (element) => element.id
    );
    expect(ids).toHaveLength(8);
    expect(new Set(ids).size).toBe(ids.length);
  });
});
