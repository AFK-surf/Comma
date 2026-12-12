import "@comma/ui/styles.css";
import "@comma/app/styles.css";
import type { ChatMessage } from "@comma/core/chat";
import { initializeCommaI18n } from "@comma/i18n";
import { CommaI18nProvider } from "@comma/i18n/react";
import { cleanup, render } from "@comma/test-utils/render";
import { afterEach, describe, expect, it } from "vitest";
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
  platformSource?: string
): ChatMessage {
  return {
    messageId,
    role,
    text,
    platformSource,
    actorRole: role === "assistant" ? "router" : undefined,
    parts: [{ kind: "markdown", text }],
    attachments: [],
    refs: [],
    delivery: "sent",
    source: "server",
    status: "completed",
  };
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
});
