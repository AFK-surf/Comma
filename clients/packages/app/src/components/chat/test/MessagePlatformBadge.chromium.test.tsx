import "@comma/ui/styles.css";
import "@comma/app/styles.css";
import type { ChatMessage } from "@comma/core/chat";
import { initializeCommaI18n } from "@comma/i18n";
import { CommaI18nProvider } from "@comma/i18n/react";
import { cleanup, render } from "@comma/test-utils/render";
import { getNativeBridge } from "@comma/native-bridge";
import { afterEach, describe, expect, it, vi } from "vitest";
import { page } from "vitest/browser";
import { getMessagePlatformBubbleStyle } from "../MessagePlatformBadge";
import { ConversationThread } from "../thread/ConversationThread";
import { MessageCopyAction } from "../thread/rows/MessageCopyAction";
import { UserMessageBubble } from "../thread/rows/user/UserMessageBubble";

afterEach(cleanup);

const locale = initializeCommaI18n(["en"]);

function message(
  messageId: string,
  role: "user" | "assistant",
  text: string,
  platformSource?: string,
  screenApp?: ChatMessage["screenApp"]
): ChatMessage {
  return {
    messageId,
    role,
    text,
    platformSource,
    ...(screenApp ? { screenApp } : {}),
    actorRole: role === "assistant" ? "router" : undefined,
    parts: [{ kind: "markdown", text }],
    attachments: [],
    refs: [],
    delivery: "sent",
    source: "server",
    status: "completed",
  };
}

function bubbleBg(row: HTMLElement) {
  const el = row.querySelector<HTMLElement>(".comma-chat-user-bubble")!;
  const bg = getComputedStyle(el).backgroundColor;
  return bg === "rgba(0, 0, 0, 0)"
    ? getComputedStyle(el, "::before").backgroundColor
    : bg;
}

describe("MessagePlatformBadge", () => {
  it("renders mixed platform and client source messages in ConversationThread", async () => {
    await page.viewport(960, 860);
    render(
      <CommaI18nProvider locale={locale}>
        <div style={{ height: 800, maxWidth: 760, margin: "auto", display: "flex" }}>
          <ConversationThread
            defaultAssistantActorRole="router"
            groupId="test-platform-group"
            messages={[
              message("home-question", "user", "Keep my conversations in one place."),
              message("wechat-question", "user", "今晚七点的餐厅订好了吗？", "wechat"),
              message(
                "telegram-question",
                "user",
                "Send me the meeting notes.",
                "telegram"
              ),
              message(
                "signal-question",
                "user",
                "Are we still on for tomorrow?",
                "signal"
              ),
              message("imessage-question", "user", "I'll arrive at six.", "imessage"),
              message(
                "discord-question",
                "user",
                "Is the game night still on?",
                "discord"
              ),
            ]}
            onDiscard={() => {}}
            onRetry={() => {}}
            workspaceId="test-platform-workspace"
          />
        </div>
      </CommaI18nProvider>
    );

    await expect
      .element(page.getByText("Keep my conversations in one place."))
      .toBeVisible();
    await expect.element(page.getByText("Send me the meeting notes.")).toBeVisible();
  });

  it("renders all platform user bubbles with computed bubble colors and geometry", async () => {
    await page.viewport(960, 860);
    const platforms = [
      "wechat",
      "telegram",
      "signal",
      "slack",
      "feishu",
      "lark",
      "imessage",
      "discord",
    ] as const;

    render(
      <CommaI18nProvider locale={locale}>
        <div
          data-testid="platform-bubble-gallery"
          style={{
            width: "100%",
            padding: 24,
            display: "grid",
            gridTemplateColumns: "repeat(2, minmax(0, 1fr))",
            gap: 20,
          }}
        >
          {platforms.map((platform) => {
            const colors = getMessagePlatformBubbleStyle(platform) as Record<
              string,
              string
            >;
            const body = `Message from ${platform}`;
            return (
              <section key={platform} data-platform={platform}>
                <span data-testid={`color-${platform}`}>
                  {colors["--comma-chat-user-bubble-background"]!.toUpperCase()}
                </span>
                <div className="comma-chat-thread">
                  <article className="comma-chat-message-user" data-bubble-tail="right">
                    <div className="comma-chat-user-bubble-row">
                      <UserMessageBubble platform={platform} text={body} />
                      <MessageCopyAction
                        ariaLabel={`Copy ${platform}`}
                        copyText={body}
                        messageId={`preview-${platform}`}
                        platform={platform}
                      />
                    </div>
                  </article>
                </div>
              </section>
            );
          })}
        </div>
      </CommaI18nProvider>
    );

    const gallery = page.getByTestId("platform-bubble-gallery");
    await expect.element(gallery).toBeVisible();
    for (const platform of platforms) {
      const section = gallery
        .element()
        .querySelector<HTMLElement>(`[data-platform="${platform}"]`);
      expect(section).not.toBeNull();
      expect(section!.getBoundingClientRect().height).toBeGreaterThan(0);
    }
  });

  it("renders Point-to-Ask screenApp badges and platform bubble colors in light and dark themes", async () => {
    await page.viewport(960, 860);
    for (const theme of ["Light mode", "Dark mode"] as const) {
      document.documentElement.setAttribute("data-theme", theme);
      const { unmount } = render(
        <CommaI18nProvider locale={locale}>
          <div style={{ height: 520, maxWidth: 760, margin: "auto", display: "flex" }}>
            <ConversationThread
              defaultAssistantActorRole="router"
              groupId="test-pa-group"
              messages={[
                message("home-plain", "user", "Plain Home message."),
                message(
                  "pa-notes",
                  "user",
                  "Summarize the action items in this note.",
                  undefined,
                  { bundleId: "com.apple.Notes", name: "Notes" }
                ),
                message(
                  "pa-wechat",
                  "user",
                  "帮我把这条微信里的会议时间记到日历。",
                  undefined,
                  { bundleId: "com.tencent.xinWeChat", name: "WeChat" }
                ),
                message(
                  "pa-signal",
                  "user",
                  "Draft a reply to this Signal thread.",
                  undefined,
                  { bundleId: "org.whispersystems.signal-desktop", name: "Signal" }
                ),
              ]}
              onDiscard={() => {}}
              onRetry={() => {}}
              workspaceId="test-pa-workspace"
            />
          </div>
        </CommaI18nProvider>
      );

      await expect
        .element(page.getByText("Summarize the action items in this note."))
        .toBeVisible();

      const plainRow = document.querySelector<HTMLElement>(
        '[data-message-id="home-plain"]'
      )!;
      const notesRow = document.querySelector<HTMLElement>(
        '[data-message-id="pa-notes"]'
      )!;
      const wechatRow = document.querySelector<HTMLElement>(
        '[data-message-id="pa-wechat"]'
      )!;
      const signalRow = document.querySelector<HTMLElement>(
        '[data-message-id="pa-signal"]'
      )!;

      // Notes stays default Comma blue bubble with screen-app badge.
      const plainBg = bubbleBg(plainRow);
      const notesBg = bubbleBg(notesRow);
      expect(notesBg).toBe(plainBg);
      const notesBadge = notesRow.querySelector<HTMLElement>(
        '[data-screen-app="com.apple.Notes"]'
      );
      expect(notesBadge).not.toBeNull();
      expect(notesBadge!.getAttribute("title")).toBe("Notes");
      expect(notesBadge!.getBoundingClientRect().width).toBeGreaterThan(0);

      // WeChat & Signal apply real computed platform bubble colors and badges.
      const wechatBg = bubbleBg(wechatRow);
      expect(wechatBg).toBe("rgb(157, 242, 159)");
      expect(wechatBg).not.toBe(plainBg);
      expect(
        wechatRow.querySelector<HTMLElement>('[data-platform="wechat"]')
      ).not.toBeNull();

      const signalBg = bubbleBg(signalRow);
      expect(signalBg).toBe("rgb(59, 109, 227)");
      expect(signalBg).not.toBe(wechatBg);
      expect(
        signalRow.querySelector<HTMLElement>('[data-platform="signal"]')
      ).not.toBeNull();

      // Badge and Copy action align horizontally without overlap.
      const actions = notesRow.querySelector<HTMLElement>(
        '[data-testid="chat-message-actions-pa-notes"]'
      )!;
      const copyBtn = actions.querySelector<HTMLElement>("button")!;
      const badgeRect = notesBadge!.getBoundingClientRect();
      const copyRect = copyBtn.getBoundingClientRect();
      expect(Math.abs(badgeRect.top - copyRect.top)).toBeLessThanOrEqual(4);
      expect(badgeRect.right).toBeLessThanOrEqual(copyRect.left + 1);

      unmount();
    }
    document.documentElement.removeAttribute("data-theme");
  });

  it("handles prototype keys safely, full-color desktop logos, monochrome discs, and native app icons", async () => {
    await page.viewport(960, 860);
    render(
      <CommaI18nProvider locale={locale}>
        <div style={{ height: 520, maxWidth: 760, margin: "auto", display: "flex" }}>
          <ConversationThread
            defaultAssistantActorRole="router"
            groupId="test-pa-edge-group"
            messages={[
              message("pa-ctor", "user", "Check Constructor app.", undefined, {
                bundleId: "com.example.app",
                name: "Constructor",
              }),
              message("pa-proto", "user", "Check __proto__ app.", undefined, {
                bundleId: "com.example.app",
                name: "__proto__",
              }),
              message("pa-chrome", "user", "Check Chrome tab.", undefined, {
                bundleId: "com.google.Chrome",
                name: "Google Chrome",
              }),
              message("pa-notion", "user", "Check Notion doc.", undefined, {
                bundleId: "notion.id",
                name: "Notion",
              }),
            ]}
            onDiscard={() => {}}
            onRetry={() => {}}
            workspaceId="test-pa-edge-workspace"
          />
        </div>
      </CommaI18nProvider>
    );

    await expect.element(page.getByText("Check Notion doc.")).toBeVisible();

    for (const [id, title] of [
      ["pa-ctor", "Constructor"],
      ["pa-proto", "__proto__"],
      ["pa-chrome", "Google Chrome"],
      ["pa-notion", "Notion"],
    ] as const) {
      const row = document.querySelector<HTMLElement>(`[data-message-id="${id}"]`)!;
      const badge = row.querySelector<HTMLElement>("[data-screen-app]");
      expect(badge).not.toBeNull();
      expect(badge!.getAttribute("title")).toBe(title);
      expect(badge!.hasAttribute("data-client-source")).toBe(true);
      expect(badge!.querySelector("svg")).not.toBeNull();
    }

    cleanup();
    const pngDataUrl =
      "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+aRX0AAAAASUVORK5CYII=";
    const bridge = getNativeBridge();
    const spy = vi.spyOn(bridge.pointToAsk, "appIcon").mockResolvedValue(pngDataUrl);
    try {
      render(
        <CommaI18nProvider locale={locale}>
          <div style={{ height: 240, maxWidth: 760, margin: "auto", display: "flex" }}>
            <ConversationThread
              defaultAssistantActorRole="router"
              groupId="test-pa-native-group"
              messages={[
                message(
                  "pa-native-notes",
                  "user",
                  "Check native Notes icon.",
                  undefined,
                  {
                    bundleId: "com.apple.Notes",
                    name: "Notes",
                  }
                ),
                message(
                  "pa-native-chrome",
                  "user",
                  "Check native Chrome icon.",
                  undefined,
                  {
                    bundleId: "com.google.Chrome",
                    name: "Google Chrome",
                  }
                ),
              ]}
              onDiscard={() => {}}
              onRetry={() => {}}
              workspaceId="test-pa-native-workspace"
            />
          </div>
        </CommaI18nProvider>
      );
      await expect
        .element(page.getByRole("img", { includeHidden: true }).first())
        .toBeVisible();
      for (const [id, bid] of [
        ["pa-native-notes", "com.apple.Notes"],
        ["pa-native-chrome", "com.google.Chrome"],
      ] as const) {
        const nativeBadge = document.querySelector<HTMLElement>(
          `[data-message-id="${id}"] [data-screen-app="${bid}"]`
        )!;
        expect(nativeBadge.hasAttribute("data-client-source")).toBe(false);
        expect(nativeBadge.querySelector("img")?.getAttribute("src")).toBe(pngDataUrl);
      }
    } finally {
      spy.mockRestore();
    }
  });
});
