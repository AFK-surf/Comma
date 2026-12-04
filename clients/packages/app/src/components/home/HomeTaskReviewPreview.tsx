import type { ChatMessage } from "@comma/core/chat";
import { useCommaMessages } from "@comma/i18n/react";
import { ArrowRightIcon } from "@comma/ui/components/icons";
import { memo, useState } from "react";
import { messagePartsPlainText } from "../chat/thread/inline/MessageInlineElements";
import { useTaskConversation } from "../search/taskConversationPreviewLoader";
import type { TaskViewModel } from "../tasks/useWorkspaceTasks";
import { HomeReviewResult } from "./HomeReviewContent";
import { isAgentProtocolText } from "./homeReviewModels";

/**
 * The messages a decision card reads: the same window as the Task panel's
 * report (TaskPanelReport), so the core keeps one read for both and opening
 * the Task shows its report at once.
 */
export const HOME_TASK_PREVIEW_MESSAGE_LIMIT = 20;

/**
 * The text a Task waiting for review is decided on: its Worker's latest reply
 * with words in it. A Router's instruction, a system report (such as a child
 * Task's), a tool step, an attachment alone or the person's own request is not
 * a result: without a reply the card says the Task wrote nothing yet.
 */
export function taskReviewResultText(
  messages: readonly ChatMessage[],
  labels: { task: string; unavailableTask: string }
): string {
  for (let index = messages.length - 1; index >= 0; index -= 1) {
    const message = messages[index]!;
    if (
      message.role !== "assistant" ||
      message.actorRole === "router" ||
      message.actorType === "system"
    )
      continue;
    const text = messagePartsPlainText(
      message.parts ?? [{ kind: "markdown", text: message.text }],
      labels
    ).trim();
    if (text && !isAgentProtocolText(text)) return text;
  }
  return "";
}

/**
 * A Task's result inside its Home decision card, read through the core's
 * `taskConversation` preview while the card is in sight (`enabled`). Beyond the
 * deck's first cards (`eager` false) it waits for the reader to ask, so a long
 * deck does not read every Task at once.
 */
export const HomeTaskReviewPreview = memo(function HomeTaskReviewPreview({
  eager,
  enabled,
  onOpenDetail,
  task,
}: {
  eager: boolean;
  enabled: boolean;
  onOpenDetail: () => void;
  task: TaskViewModel;
}) {
  const messages = useCommaMessages();
  const [retry, setRetry] = useState(0);
  const [asked, setAsked] = useState(false);
  const answer = useTaskConversation(
    {
      conversationId: task.conversationId,
      groupId: task.groupId,
      status: task.activityStatus,
      title: task.title,
      updatedAt: task.updatedAt,
      workspaceId: task.workspaceId,
    },
    HOME_TASK_PREVIEW_MESSAGE_LIMIT,
    retry,
    enabled && (eager || asked)
  );

  const openDetail = (
    <button className="comma-fp-card-inline-open" onClick={onOpenDetail} type="button">
      <span>{messages.home_review_task_open_conversation()}</span>
      <ArrowRightIcon aria-hidden className="comma-fp-card-ref-arrow" />
    </button>
  );

  // A kept answer stays shown while a newer read is on its way.
  if (answer?.messages) {
    const text = taskReviewResultText(answer.messages, {
      task: messages.chat_ref_task(),
      unavailableTask: messages.chat_ref_task_unavailable(),
    });
    if (text) {
      return <HomeReviewResult testId={`fp-task-result-${task.id}`} text={text} />;
    }
    if (answer.status === "ready") {
      return (
        <div
          className="comma-fp-card-body-section comma-fp-task-preview-note"
          data-testid={`fp-task-result-empty-${task.id}`}
        >
          <span>{messages.home_review_task_result_empty()}</span>
          {openDetail}
        </div>
      );
    }
  }

  if (!eager && !asked && !answer) {
    return (
      <div className="comma-fp-card-body-section comma-fp-task-preview-note">
        <button
          className="comma-fp-card-inline-open comma-fp-task-preview-ask"
          data-testid={`fp-task-result-load-${task.id}`}
          onClick={() => setAsked(true)}
          type="button"
        >
          <span>{messages.home_review_task_result_show()}</span>
          <ArrowRightIcon aria-hidden className="comma-fp-card-ref-arrow" />
        </button>
      </div>
    );
  }

  if (answer?.status === "failed") {
    return (
      <div
        className="comma-fp-card-body-section comma-fp-task-preview-note"
        data-testid={`fp-task-result-failed-${task.id}`}
        role="alert"
      >
        <span>{messages.home_review_task_result_failed()}</span>
        <button
          className="comma-fp-task-preview-retry"
          onClick={() => setRetry((current) => current + 1)}
          type="button"
        >
          {messages.common_retry()}
        </button>
        {openDetail}
      </div>
    );
  }

  return (
    <output
      aria-busy="true"
      aria-label={messages.home_review_task_result_loading()}
      className="comma-fp-card-body-section comma-fp-task-preview-skeleton"
      data-testid={`fp-task-result-loading-${task.id}`}
    >
      <span aria-hidden className="comma-fp-task-preview-skeleton-line" />
      <span aria-hidden className="comma-fp-task-preview-skeleton-line" />
    </output>
  );
});
