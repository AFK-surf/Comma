import type { ChatMessage } from "@comma/core/chat";
import { decodeUserMessage } from "@comma/core/chat";
import { messageMarkdown } from "@comma/core/markdown";
import { render, screen, within } from "@comma/test-utils/render";
import { createScriptedCore } from "@comma/test-utils/scripted-core";
import { describe, expect, it } from "vitest";
import { ConversationThread } from "../ConversationThread";

const noop = () => {};

function chatMessage(
  messageId: string,
  role: "user" | "assistant",
  text: string,
  extra: Partial<ChatMessage> = {}
): ChatMessage {
  const built: ChatMessage = {
    attachments: [],
    blocksKey: undefined,
    clientRequestId: undefined,
    createdAt: 1_764_513_540_000,
    createdBy: undefined,
    delivery: "sent",
    error: undefined,
    messageId,
    parts: [{ kind: "markdown", text }],
    refs: [],
    role,
    source: "server",
    status: "completed",
    text,
    ...extra,
  };
  if (role === "user") {
    return built.display ? built : { ...built, display: decodeUserMessage(text) };
  }
  return built.markdown
    ? built
    : {
        ...built,
        markdown: messageMarkdown(built.parts ?? []) as ChatMessage["markdown"],
      };
}

describe("Task origin user message", () => {
  it("renders consecutive originating user messages above Router's first Task instruction without duplicate timestamps", () => {
    const core = createScriptedCore();
    const origin1 = chatMessage(
      "msg_home_origin_1",
      "user",
      "帮我排查一下服务日志里的超时告警",
      { createdAt: 1_764_513_540_000 }
    );
    const origin2 = chatMessage(
      "msg_home_origin_2",
      "user",
      "重点看近 24 小时的慢请求分布和下游耗时",
      { createdAt: 1_764_513_543_000 }
    );
    const routerPrompt = chatMessage(
      "msg_task_1",
      "assistant",
      "请排查这组超时告警并整理原因和修复建议。",
      { actorRole: "router", createdAt: 1_764_513_545_000 }
    );
    const workerReply = chatMessage("msg_task_2", "assistant", "已定位到失败原因。", {
      actorRole: "worker",
      createdAt: 1_764_513_560_000,
    });

    const { container } = render(
      core.wrap(
        <ConversationThread
          conversationId="cnv_task_1"
          conversationKind="agent_task"
          groupId="grp_1"
          messages={[routerPrompt, workerReply]}
          onDiscard={noop}
          onRetry={noop}
          originConversationId="cnv_home"
          originMessages={[origin1, origin2]}
          workspaceId="wsp_1"
        />
      )
    );

    const originBlock = screen.getByTestId("chat-task-origin-message");
    expect(originBlock).toHaveTextContent("帮我排查一下服务日志里的超时告警");
    expect(originBlock).toHaveTextContent("重点看近 24 小时的慢请求分布和下游耗时");
    const articles = [...container.querySelectorAll("article[data-message-id]")].map(
      (node) => node.getAttribute("data-message-id")
    );
    expect(articles).toEqual([
      "msg_home_origin_1",
      "msg_home_origin_2",
      "msg_task_1",
      "msg_task_2",
    ]);
    expect(container.querySelectorAll("time")).toHaveLength(1);
  });

  it("hides the originating messages while earlier Task history is not loaded or when the Task already starts with a user message", () => {
    const core = createScriptedCore();
    const origin = chatMessage("msg_home_origin", "user", "原始需求");
    const routerPrompt = chatMessage("msg_task_1", "assistant", "Router 指令", {
      actorRole: "router",
    });

    const view = render(
      core.wrap(
        <ConversationThread
          conversationId="cnv_task_1"
          conversationKind="agent_task"
          groupId="grp_1"
          hasEarlier
          messages={[routerPrompt]}
          onDiscard={noop}
          onRetry={noop}
          originConversationId="cnv_home"
          originMessages={[origin]}
          workspaceId="wsp_1"
        />
      )
    );
    expect(screen.queryByTestId("chat-task-origin-message")).toBeNull();

    view.rerender(
      core.wrap(
        <ConversationThread
          conversationId="cnv_task_1"
          conversationKind="agent_task"
          groupId="grp_1"
          messages={[chatMessage("msg_task_user", "user", "用户直接在任务里发的")]}
          onDiscard={noop}
          onRetry={noop}
          originConversationId="cnv_home"
          originMessages={[origin]}
          workspaceId="wsp_1"
        />
      )
    );
    expect(screen.queryByTestId("chat-task-origin-message")).toBeNull();
  });
});

describe("Question card answer citations", () => {
  it("quotes the corresponding question card prompt above each auto-sent card reply", () => {
    const core = createScriptedCore();
    const q1 = chatMessage("msg_q1", "assistant", "背景说明一", {
      actorRole: "router",
      parts: [
        { kind: "markdown", text: "背景说明一" },
        {
          kind: "question",
          messageId: "msg_q1",
          prompt: "要不要我读完这条线程，把他的诉求压成两句，再按你的口吻拟个回复？",
          choices: [
            { id: "c1", label: "先不用" },
            { id: "c2", label: "拟个回复" },
          ],
          multiSelect: false,
          allowOther: true,
          skipBehavior: "dismiss",
          state: { status: "skipped" },
        },
      ],
    });
    const q2 = chatMessage("msg_q2", "assistant", "背景说明二", {
      actorRole: "router",
      parts: [
        { kind: "markdown", text: "背景说明二" },
        {
          kind: "question",
          messageId: "msg_q2",
          prompt: "是否把本周周报草稿同步到项目群？",
          choices: [{ id: "c1", label: "先放着，我自己处理" }],
          multiSelect: false,
          allowOther: true,
          skipBehavior: "dismiss",
          state: { status: "answered", choiceIds: ["c1"] },
        },
      ],
    });
    const a1 = chatMessage("msg_a1", "user", "已忽略。", {
      replyToMessageId: "msg_q1",
      threadRootMessageId: "msg_q1",
      parts: [
        { kind: "markdown", text: "已忽略。" },
        {
          kind: "question-answer",
          questionMessageId: "msg_q1",
          choiceIds: [],
          skipped: true,
        },
      ],
    });
    const a2 = chatMessage("msg_a2", "user", "先放着，我自己处理", {
      replyToMessageId: "msg_q2",
      threadRootMessageId: "msg_q2",
      parts: [
        { kind: "markdown", text: "先放着，我自己处理" },
        {
          kind: "question-answer",
          questionMessageId: "msg_q2",
          choiceIds: ["c1"],
          skipped: false,
        },
      ],
    });

    const { container } = render(
      core.wrap(
        <ConversationThread
          conversationId="cnv_home"
          conversationKind="user_chat"
          defaultAssistantActorRole="router"
          groupId="grp_1"
          live
          messages={[q1, q2, a1, a2]}
          onDiscard={noop}
          onRetry={noop}
          workspaceId="wsp_1"
        />
      )
    );

    const row1 = container.querySelector<HTMLElement>(
      'article[data-message-id="msg_a1"]'
    )!;
    const row2 = container.querySelector<HTMLElement>(
      'article[data-message-id="msg_a2"]'
    )!;
    const preview1 = within(row1).getByRole("button", {
      name: /要不要我读完这条线程/,
    });
    const preview2 = within(row2).getByRole("button", {
      name: /是否把本周周报草稿同步到项目群/,
    });
    expect(preview1).toHaveAttribute("data-reply-preview-target", "msg_q1");
    expect(preview1).toHaveAttribute("data-reply-preview-variant", "user");
    expect(preview1).toHaveTextContent(
      "要不要我读完这条线程，把他的诉求压成两句，再按你的口吻拟个回复？"
    );
    expect(preview2).toHaveAttribute("data-reply-preview-target", "msg_q2");
    expect(preview2).toHaveTextContent("是否把本周周报草稿同步到项目群？");
  });
});
