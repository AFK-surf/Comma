import { initializeCommaI18n } from "@comma/i18n";
import { render, screen } from "@comma/test-utils/render";
import { expect, it, onTestFinished, vi } from "vitest";
import { FeedColumnTaskChat } from "../FeedColumnTaskChat";

vi.mock("@comma/core-client", () => ({ useCall: () => vi.fn() }));
vi.mock("../../chat-sidebar/ChatSidebarContext", () => ({
  useOptionalChatSidebarActions: () => null,
}));
vi.mock("../../chat/conversation/ConversationView", () => ({
  ConversationView: () => null,
}));
vi.mock("../../chat/conversation/useConversation", () => ({
  useConversation: () => ({}),
}));
vi.mock("../../chat/useWorkspaceSkills", () => ({ useWorkspaceSkills: () => [] }));
vi.mock("../taskChips", () => ({ useOpenTasksFilter: () => vi.fn() }));

it.each([
  ["en", "Chat: ", "Task chat"],
  ["zh-CN", "聊天：", "任务聊天"],
] as const)(
  "labels task chat in %s and keeps the original title",
  (locale, prefix, fallback) => {
    initializeCommaI18n([locale]);
    onTestFinished(() => {
      initializeCommaI18n(["en"]);
    });
    const props = { conversationId: "c1", groupId: "g1", workspaceId: "w1" };
    const title = "  Draft 草稿  ";
    const { rerender } = render(<FeedColumnTaskChat {...props} title={title} />);
    const panel = screen.getByTestId("task-feed-column-chat-c1");
    expect(panel).toHaveAttribute("aria-label", prefix + title);
    for (const blank of [undefined, "", "   "]) {
      rerender(<FeedColumnTaskChat {...props} title={blank} />);
      expect(panel).toHaveAttribute("aria-label", fallback);
    }
  }
);
