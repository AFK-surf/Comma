import { taskStatusLabel } from "@comma/i18n";
import { resolveMeetingMessageText } from "../chat/thread/rows/meetingMessageCopy";
import { useCommaLocale, useCommaMessages } from "@comma/i18n/react";
import { Button } from "@comma/ui/components/Button";
import { LoadingIndicator } from "@comma/ui/components/LoadingIndicator";
import { MarkdownStream } from "@comma/ui/components/markdown-stream";
import { taskStatusBucket, taskStatusIcon } from "@comma/ui/components/task-workspace";
import { useCallback, useContext, useMemo, useState } from "react";
import { useCall, type TaskLoop } from "@comma/core-client";
import { taskLoopStanding, taskLoopStop } from "./taskLoopLabels";
import { readFileBlob } from "../../runtime-files/fileSources";
import type { CommaConversationPreview } from "@comma/core/api-schemas";
import type {
  ChatImagePreviewRef,
  ChatMessage,
  ChatWorkerSession,
} from "@comma/core/chat";
import { MAX_ATTACHMENT_BYTES, TASK_TURN_FAILED } from "@comma/core/chat";
import { workerDisplayName } from "../router-identity/routerDisplayName";
import { turnFailureDetail, turnFailureTitle } from "../chat/tasks/TaskTurnFailedCard";
import { attachmentLabel } from "../chat/thread/attachments/attachmentLabels";
import {
  InlineTaskLinkAdapterProvider,
  passiveInlineTaskLinkAdapter,
  messagePartsHaveInlineElements,
  messagePartsPlainText,
} from "../chat/thread/inline/MessageInlineElements";
import {
  imagePreviewRefKey,
  agentBlobImagePreviewRef,
} from "../chat/thread/attachments/images/imagePreviewRefs";
import { MessageMiniAppCards } from "../apps/MiniAppMessageCard";
import { MessageBlockExtras } from "../chat/thread/rows/MessageBlockExtras";
import { useCompiledMessageMarkdown } from "../chat/thread/rows/assistant/useCompiledMessageMarkdown";
import { ThreadFileSourceContext } from "../chat/thread/threadContexts";
import { useTaskConversation } from "../search/taskConversationPreviewLoader";
import { useTimeLabel } from "./useTimeLabel";

const MESSAGE_LIMIT = 20;
/** Longer replies start folded, so the lead and the progress fit one screen. */
const FOLDED_BODY_CHARS = 280;

/**
 * Splits a reply that opens with a bold conclusion, such as
 * `修订结论：**…**。 evidence`, into that conclusion and the rest. A reply that
 * does not open this way has no lead and is shown whole.
 */
export function splitReplyLead(text: string): { lead?: string; body: string } {
  const match = /^(?:[^\n*]{0,12}[：:]\s*)?\*\*([^*\n]+?)\*\*[。.]?\s*/.exec(
    text.trim()
  );
  if (!match?.[1]) return { body: text.trim() };
  return { lead: match[1].trim(), body: text.trim().slice(match[0].length).trim() };
}

function plainLine(text: string) {
  return text
    .replace(/[*_`#>]/g, "")
    .replace(/\s+/g, " ")
    .trim();
}

type LoadState =
  | { status: "loading" }
  | { status: "error" }
  | { status: "ready"; messages: ChatMessage[] };

/**
 * A Task as a report: the Worker's latest reply first, then one line per
 * earlier message. Router instructions and earlier replies stay one tap away.
 */
export function TaskPanelReport({
  conversation,
  loop,
  workerSessions,
  workspaceId,
}: {
  conversation: CommaConversationPreview;
  loop?: TaskLoop | undefined;
  workerSessions?: readonly ChatWorkerSession[] | undefined;
  workspaceId: string;
}) {
  const messages = useCommaMessages();
  const [retry, setRetry] = useState(0);
  const { id, group_id: groupId, status, title, updated_at: updatedAt } = conversation;

  const fileSource = useMemo(() => ({ groupId, conversationId: id }), [groupId, id]);

  const answer = useTaskConversation(
    { conversationId: id, groupId, status, title, updatedAt, workspaceId },
    MESSAGE_LIMIT,
    retry
  );
  const state: LoadState =
    answer?.status === "ready"
      ? { status: "ready", messages: answer.messages ?? [] }
      : answer?.status === "failed"
        ? { status: "error" }
        : { status: "loading" };

  if (state.status === "loading") {
    return (
      <output className="flex items-center gap-md text-sm text-tertiary">
        <LoadingIndicator label={messages.common_loading()} />
      </output>
    );
  }
  if (state.status === "error") {
    return (
      <div className="flex flex-col items-start gap-xl" role="alert">
        <p className="text-sm text-tertiary">
          {messages.task_panel_messages_unavailable()}
        </p>
        <Button
          hierarchy="secondary-gray"
          onPress={() => setRetry((current) => current + 1)}
          size="medium"
        >
          {messages.common_retry()}
        </Button>
      </div>
    );
  }

  const workerName = workerDisplayName(
    conversation.bound_worker?.name,
    messages.chat_actor_worker()
  );
  const sessionLabelFor = (message: ChatMessage | undefined) => {
    if (!message?.participantId || !workerSessions?.length) return workerName;
    const matched = workerSessions.find(
      (s) => s.participantId === message.participantId
    );
    if (!matched) return workerName;
    return workerSessions.length > 1 || !matched.isPrimary
      ? workerDisplayName(matched.label, workerName)
      : workerName;
  };
  const latest = state.messages.findLast(
    (message) => message.role === "assistant" && message.actorRole === "worker"
  );
  return (
    <ThreadFileSourceContext.Provider value={fileSource}>
      <InlineTaskLinkAdapterProvider adapter={passiveInlineTaskLinkAdapter}>
        {latest ? (
          <LatestReply
            message={latest}
            workerName={sessionLabelFor(latest)}
            groupId={groupId}
            workspaceId={workspaceId}
          />
        ) : (
          <p className="text-sm text-tertiary">{messages.task_panel_no_reply()}</p>
        )}
        <Progress
          conversation={conversation}
          latest={latest}
          loop={loop}
          messages={state.messages}
          workerName={workerName}
          workerSessions={workerSessions}
          workspaceId={workspaceId}
        />
      </InlineTaskLinkAdapterProvider>
    </ThreadFileSourceContext.Provider>
  );
}

function LatestReply({
  message,
  workerName,
  groupId,
  workspaceId,
}: {
  message: ChatMessage;
  workerName: string;
  groupId: string;
  workspaceId: string;
}) {
  const messages = useCommaMessages();
  const isTurnFailed =
    message.messageType === TASK_TURN_FAILED && message.turnFailed !== undefined;
  // Keep structured parts in order. Only plain Markdown replies split their lead.
  const notice = resolveMeetingMessageText(message, messages);
  const structured =
    !notice && !isTurnFailed && messagePartsHaveInlineElements(message.parts);
  const { lead, body } = isTurnFailed
    ? {
        lead: turnFailureTitle(messages, message.turnFailed!),
        body: turnFailureDetail(messages, message.turnFailed!),
      }
    : structured
      ? { lead: undefined, body: message.text }
      : splitReplyLead(notice ?? message.text);
  const foldable = body.length > FOLDED_BODY_CHARS;
  const [open, setOpen] = useState(false);
  return (
    <section
      aria-label={messages.task_panel_latest_reply({ name: workerName })}
      className="comma-embedded-task-reply"
    >
      <p className="comma-embedded-task-eyebrow">
        {messages.task_panel_latest_reply({ name: workerName })}
      </p>
      {lead ? <p className="comma-embedded-task-lead">{lead}</p> : null}
      {isTurnFailed ? (
        body ? (
          <div data-folded={foldable && !open ? "" : undefined}>
            <p className="text-sm leading-5">{body}</p>
          </div>
        ) : null
      ) : (
        <div data-folded={foldable && !open ? "" : undefined}>
          <MessageContent
            message={message}
            content={body}
            groupId={groupId}
            workspaceId={workspaceId}
          />
        </div>
      )}
      {foldable ? (
        <button
          aria-expanded={open}
          className="comma-embedded-task-more"
          onClick={() => setOpen((current) => !current)}
          type="button"
        >
          {open ? messages.task_panel_show_less() : messages.task_panel_show_more()}
        </button>
      ) : null}
    </section>
  );
}

function Progress({
  conversation,
  latest,
  loop,
  messages: chatMessages,
  workerName,
  workerSessions,
  workspaceId,
}: {
  conversation: CommaConversationPreview;
  workspaceId: string;
  latest: ChatMessage | undefined;
  loop: TaskLoop | undefined;
  messages: ChatMessage[];
  workerName: string;
  workerSessions?: readonly ChatWorkerSession[] | undefined;
}) {
  const messages = useCommaMessages();
  const locale = useCommaLocale();
  const time = useTimeLabel();
  const [expanded, setExpanded] = useState<string>();
  const bucket = taskStatusBucket(conversation.status, { loopState: loop?.state });
  const loopStop = taskLoopStop(bucket, loop, messages);
  const loopStanding = taskLoopStanding(bucket, loop, messages, locale);
  return (
    <section
      aria-label={messages.task_panel_progress()}
      className="comma-embedded-task-progress"
    >
      <p className="comma-embedded-task-eyebrow">{messages.task_panel_progress()}</p>
      <ol>
        {chatMessages.map((message) => {
          const matchedSession =
            message.participantId && workerSessions?.length
              ? workerSessions.find((s) => s.participantId === message.participantId)
              : undefined;
          const actor =
            message.role !== "assistant"
              ? messages.task_you()
              : message.actorRole === "router"
                ? messages.chat_actor_router()
                : matchedSession &&
                    (workerSessions!.length > 1 || !matchedSession.isPrimary)
                  ? workerDisplayName(matchedSession.label, workerName)
                  : workerName;
          const current = message === latest;
          const open = expanded === message.messageId;
          const isTurnFailed =
            message.messageType === TASK_TURN_FAILED &&
            message.turnFailed !== undefined;
          const failureTitle = isTurnFailed
            ? turnFailureTitle(messages, message.turnFailed!)
            : undefined;
          const failureDetail = isTurnFailed
            ? turnFailureDetail(messages, message.turnFailed!)
            : undefined;
          const notice = resolveMeetingMessageText(message, messages);
          const text = isTurnFailed
            ? ""
            : (notice ??
              messagePartsPlainText(
                message.parts ?? [{ kind: "markdown", text: message.text }],
                {
                  task: messages.chat_ref_task(),
                  unavailableTask: messages.chat_ref_task_unavailable(),
                }
              ));
          const summary = isTurnFailed
            ? plainLine(failureTitle || failureDetail || "")
            : plainLine(splitReplyLead(text).lead ?? text) ||
              [
                ...message.attachments.map((attachment) =>
                  attachmentLabel(attachment, messages)
                ),
                ...message.refs.map((ref) => ref.title ?? messages.chat_ref_fallback()),
              ].join(" · ");
          const row = (
            <>
              <span className="comma-embedded-task-step-meta">
                {actor} · <time>{time(message.createdAt)}</time>
              </span>
              <span className="comma-embedded-task-step-summary">{summary}</span>
            </>
          );
          return (
            <li data-current={current ? "" : undefined} key={message.messageId}>
              {current ? (
                <div className="comma-embedded-task-step">{row}</div>
              ) : (
                <button
                  aria-expanded={open}
                  className="comma-embedded-task-step"
                  onClick={() => setExpanded(open ? undefined : message.messageId)}
                  type="button"
                >
                  {row}
                </button>
              )}
              {open ? (
                <div className="comma-embedded-task-step-full">
                  {isTurnFailed ? (
                    <p className="text-sm leading-5">{failureDetail || failureTitle}</p>
                  ) : (
                    <MessageContent
                      message={message}
                      content={notice ?? message.text}
                      groupId={conversation.group_id}
                      workspaceId={workspaceId}
                    />
                  )}
                </div>
              ) : null}
            </li>
          );
        })}
        <li>
          <div className="comma-embedded-task-step">
            <span className="comma-embedded-task-step-meta">
              <time>{time(conversation.updated_at)}</time>
            </span>
            <span className="comma-embedded-task-step-summary">
              <span aria-hidden className="comma-embedded-task-step-status">
                {taskStatusIcon(bucket, { loopStop, loopStanding })}
              </span>
              {loopStop?.text ??
                loopStanding?.text ??
                taskStatusLabel(conversation.status, locale)}
            </span>
          </div>
        </li>
      </ol>
    </section>
  );
}

function MessageContent({
  message,
  content,
  groupId,
  workspaceId,
}: {
  message: ChatMessage;
  content: string;
  groupId: string;
  workspaceId: string;
}) {
  // The panel uses message snapshots, without live Task subscriptions or actions.
  // The core's parse is of the whole message: a reply shown after its lead is drawn from its text.
  const compiled = useCompiledMessageMarkdown(
    content === message.text ? message : undefined,
    false,
    groupId,
    workspaceId
  );
  const source = useContext(ThreadFileSourceContext);
  const call = useCall();
  const previewImage = useCallback(
    async (ref: ChatImagePreviewRef, signal?: AbortSignal) => {
      const attachment = message.attachments.find((candidate) => {
        if (typeof ref !== "string" && ref.kind === "attachment") {
          return (
            ref.messageId === message.messageId &&
            candidate.attachmentIndex === ref.index
          );
        }
        const candidateRef = agentBlobImagePreviewRef(candidate);
        return (
          candidateRef && imagePreviewRefKey(candidateRef) === imagePreviewRefKey(ref)
        );
      });
      if (!source || attachment?.attachmentIndex === undefined) return undefined;
      // Read the authorized message attachment, never a caller-supplied blob locator.
      const blob = await readFileBlob(
        call,
        {
          source: "attachment",
          group: source.groupId,
          conversation: source.conversationId,
          message: message.messageId,
          index: attachment.attachmentIndex,
        },
        AbortSignal.any([...(signal ? [signal] : []), AbortSignal.timeout(10_000)])
      );
      if (signal?.aborted || !blob.size || blob.size > MAX_ATTACHMENT_BYTES)
        return undefined;
      const url = URL.createObjectURL(blob);
      return { url, release: () => URL.revokeObjectURL(url) };
    },
    [call, message.attachments, message.messageId, source]
  );
  return (
    <>
      <MarkdownStream
        className="text-sm leading-5"
        content={compiled?.content ?? content}
        {...(compiled
          ? { inlineElements: compiled.inlineElements, nodes: compiled.nodes }
          : {})}
        final
        showCodeBlockHeader={false}
      />
      <MessageBlockExtras
        message={message}
        groupId={groupId}
        workspaceId={workspaceId}
        referenceMode="static"
        onPreviewLocalFile={previewImage}
      />
      <MessageMiniAppCards
        groupId={groupId}
        live={false}
        message={message}
        workspaceId={workspaceId}
      />
    </>
  );
}
