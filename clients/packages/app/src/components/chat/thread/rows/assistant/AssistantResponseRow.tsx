import { useCommaLocale, useCommaMessages } from "@comma/i18n/react";
import {
  MarkdownStream,
  MarkdownStreamImageResolverContext,
} from "@comma/ui/components/markdown-stream";
import { cx } from "@comma/ui/components/utils";
import { memo, useContext, useMemo, useState, type Ref } from "react";
import {
  fromMarkdownTree,
  isCodeBlockOnly,
  type MarkdownTree,
} from "@comma/core/markdown";
import { nativePlatformClipboard } from "../../../../../nativePlatformActions";
import { useRouterDisplayName } from "../../../../router-identity/RouterIdentityProvider";
import type {
  ChatAssistantDraft,
  ResolvedConversationRef,
  ChatImagePreviewRef,
  ChatMessage,
  LocalFilePreview,
} from "@comma/core/chat";
import { WidgetPresence, useWidgetPresence } from "../../../dynamic-ui/widgetPresence";
import {
  DynamicUiDraftContext,
  DynamicUiLinkContext,
} from "../../../dynamic-ui/DynamicUiWidget";
import { DeclarativeUiView } from "../../../dynamic-ui/DeclarativeUiView";
import {
  isCirPayload,
  isDeclarativeViewPayload,
} from "@comma/chat-contract/dynamic-ui-view";
import { messagePartsPlainText } from "../../inline/MessageInlineElements";
import { normalizeMessageTimestamp } from "../../layout/messageTimestamp";
import { hidesRouterIdentity } from "../../replies/messageRelationships";
import type {
  ReplyChainState,
  RowRelationshipProps,
} from "../../replies/messageRelationships";
import {
  showsWorkerSessionSlot,
  workerSessionName,
  workerSessionVendor,
} from "../../../tasks/WorkerSessionsRoster";
import { MessageTaskCards } from "../../../tasks/MessageTaskCards";
import { MessageMacAppItemCards } from "../../../mac-apps/MacAppItemCards";
import { MessageQuestionCards } from "../../../question/QuestionCard";
import { MessageMiniAppCards } from "../../../../apps/MiniAppMessageCard";
import { MessageAgentRequestCards } from "../../../requests/useAgentRequests";
import {
  ThreadDefaultActorRoleContext,
  ThreadWorkerNameContext,
  ThreadWorkerSessionsContext,
} from "../../threadContexts";
import { MessageAvatar } from "../MessageAvatar";
import { MessageBlockExtras } from "../MessageBlockExtras";
import { resolveMeetingMessageText } from "../meetingMessageCopy";
import { MessageCopyAction } from "../MessageCopyAction";
import {
  MessageForwardButton,
  useMessageForward,
} from "../../../forward/MessageForwarding";
import { MessageReplyPreview } from "./MessageReplyPreview";
import { useCompiledMessageMarkdown } from "./useCompiledMessageMarkdown";
import { useFrameCoalescedDraft } from "./useFrameCoalescedContent";
import { pathImageStandIn } from "./messageMarkdownImages";

const noopDraftUi = () => {};

function extractDraftUiPayloads(raw: unknown): Record<string, unknown>[] {
  if (!raw) return [];
  const items = Array.isArray(raw) ? raw : [raw];
  const out: Record<string, unknown>[] = [];
  for (const item of items) {
    let parsed: unknown = item;
    if (typeof item === "string") {
      try {
        parsed = JSON.parse(item);
      } catch {
        continue;
      }
    }
    if (isCirPayload(parsed) || isDeclarativeViewPayload(parsed)) {
      out.push(parsed as Record<string, unknown>);
    }
  }
  return out;
}

const ChatMarkdownStream = memo(MarkdownStream);

export const AssistantResponseRow = memo(function AssistantResponseRow({
  articleRef,
  bubbleTail,
  chainState,
  draft,
  groupFirst,
  groupId,
  groupLast,
  live = false,
  messageGap,
  message,
  onOpenConversationRef,
  onPreviewLocalFile,
  referenceMode,
  replyPreview,
  replyPreviewTarget,
  replyPreviewTargetId,
  showActions,
  streamId,
  workspaceId,
}: RowRelationshipProps & {
  articleRef?: Ref<HTMLElement> | undefined;
  chainState: ReplyChainState;
  draft?: ChatAssistantDraft | undefined;
  groupId: string;
  live?: boolean;
  message?: ChatMessage | undefined;
  onOpenConversationRef?:
    | ((conversationRef: ResolvedConversationRef) => void)
    | undefined;
  onPreviewLocalFile?:
    | ((previewRef: ChatImagePreviewRef) => Promise<LocalFilePreview | undefined>)
    | undefined;
  referenceMode: "link" | "static";
  showActions: boolean;
  streamId: string;
  workspaceId: string;
}) {
  const messagesApi = useCommaMessages();
  const meetingText = message && resolveMeetingMessageText(message, messagesApi);
  const locale = useCommaLocale();
  const routerName = useRouterDisplayName();
  const forward = useMessageForward(showActions ? message : undefined);
  const relationshipId = message?.messageId ?? draft?.draftId;
  const streaming = Boolean(draft && (!message || message.status === "streaming"));
  const activelyStreaming = streaming && draft?.status === "streaming";
  const coalescedDraft = useFrameCoalescedDraft(
    meetingText ?? message?.text ?? draft?.text ?? "",
    streaming ? draft?.markdown : undefined,
    activelyStreaming
  );
  const renderedContent = coalescedDraft.content;
  // A reply streaming in, as the core parsed it so far.
  const draftTree = coalescedDraft.tree;
  const draftNodes = useMemo(
    () => (draftTree ? fromMarkdownTree(draftTree as MarkdownTree) : undefined),
    [draftTree]
  );
  const compiledMessage = useCompiledMessageMarkdown(
    meetingText ? undefined : message,
    live,
    groupId,
    workspaceId
  );
  const defaultActorRole = useContext(ThreadDefaultActorRoleContext);
  const actorRole = message?.actorRole ?? defaultActorRole;
  const hideRouterIdentity = hidesRouterIdentity(actorRole, defaultActorRole);
  const workerName = useContext(ThreadWorkerNameContext);
  const workerSessions = useContext(ThreadWorkerSessionsContext);
  const matchedWorkerSession =
    actorRole === "worker" && message?.participantId
      ? workerSessions?.find(
          (session) => session.participantId === message.participantId
        )
      : undefined;
  const showWorkerSessionBadge =
    Boolean(matchedWorkerSession) &&
    ((workerSessions?.length ?? 0) > 1 || matchedWorkerSession?.isPrimary === false);
  const actorSourceLabel =
    actorRole === "router"
      ? routerName
      : showWorkerSessionBadge && matchedWorkerSession
        ? workerSessionName(matchedWorkerSession)
        : (workerName ?? messagesApi.chat_actor_worker());
  // The row marks what it holds (source label, reply preview, widget, table) so the stylesheet
  // needs no `:has()` anchor, which Chromium re-checked for every streamed node.
  const [holdsWidget, reportWidget] = useWidgetPresence();
  const astNodes = compiledMessage?.nodes ?? draftNodes;
  const astHasTable = Boolean(astNodes?.some((node) => node.type === "table"));
  const [renderedTable, setRenderedTable] = useState(false);
  const holdsTable = astNodes !== undefined ? astHasTable : renderedTable;
  // A reply that is one code block has the block's own Copy in its header; a second one beside the bubble
  // offered the same code again, with its fence.
  const codeOnly = message?.markdown
    ? isCodeBlockOnly(message.markdown as MarkdownTree)
    : false;
  // A reply with no words, such as an image with its own Copy, leaves a Copy beside the bubble nothing to copy.
  const copyText =
    meetingText !== undefined
      ? meetingText
      : message
        ? message.platformSource
          ? message.text
          : messagePartsPlainText(
              message.parts ?? [{ kind: "markdown", text: message.text }],
              {
                task: messagesApi.chat_ref_task(),
                unavailableTask: messagesApi.chat_ref_task_unavailable(),
              }
            )
        : "";
  const sourceLabel =
    !hideRouterIdentity && actorRole && groupFirst !== false ? (
      <div
        className="comma-chat-assistant-source-label"
        data-session-slot={
          showWorkerSessionBadge ? matchedWorkerSession?.slot : undefined
        }
      >
        <span
          title={
            showWorkerSessionBadge && matchedWorkerSession
              ? matchedWorkerSession.label
              : undefined
          }
        >
          {actorSourceLabel}
        </span>
        {showWorkerSessionBadge &&
        matchedWorkerSession?.slot &&
        showsWorkerSessionSlot(actorSourceLabel, matchedWorkerSession.slot) ? (
          <span className="comma-chat-assistant-source-slot">
            @{matchedWorkerSession.slot}
          </span>
        ) : null}
      </div>
    ) : null;
  const replyPreviewElement =
    replyPreviewTargetId && relationshipId ? (
      <MessageReplyPreview
        preview={replyPreview}
        sourceId={relationshipId}
        target={replyPreviewTarget}
        targetId={replyPreviewTargetId}
      />
    ) : null;
  const draftUiLink = useContext(DynamicUiLinkContext);
  const draftUiProposal = useContext(DynamicUiDraftContext);
  const draftTimeZone = useMemo(() => {
    try {
      return Intl.DateTimeFormat().resolvedOptions().timeZone;
    } catch {
      return undefined;
    }
  }, []);
  const draftUiPayloads = useMemo(
    () =>
      streaming && draft?.ui !== undefined ? extractDraftUiPayloads(draft.ui) : [],
    [streaming, draft?.ui]
  );
  const draftUi =
    draftUiPayloads.length > 0 ? (
      <div className="mt-sm flex min-w-0 flex-col gap-md" data-testid="chat-draft-ui">
        {draftUiPayloads.map((payload, idx) => (
          <DeclarativeUiView
            key={`${draft?.draftId ?? streamId}-ui-${idx}`}
            payload={payload as Parameters<typeof DeclarativeUiView>[0]["payload"]}
            size="chat"
            locale={locale}
            timeZone={draftTimeZone}
            onSaveState={noopDraftUi}
            onRequest={(proposal) =>
              draftUiProposal?.(proposal, message?.messageId ?? draft?.draftId ?? "")
            }
            onOpenLink={(url) => draftUiLink?.(url)}
            onError={noopDraftUi}
          />
        ))}
      </div>
    ) : null;
  const markdown =
    (compiledMessage && compiledMessage.nodes.length === 0) ||
    (streaming && !renderedContent.trim() && draftUiPayloads.length > 0) ? null : (
      <MarkdownStreamImageResolverContext.Provider value={pathImageStandIn}>
        <ChatMarkdownStream
          animation="reveal"
          blockPresentation="bubbles"
          className="text-sm leading-5"
          clipboard={nativePlatformClipboard}
          content={compiledMessage?.content ?? renderedContent}
          final={!activelyStreaming}
          onTablePresenceChange={setRenderedTable}
          parsed={compiledMessage ? undefined : draftNodes}
          showCursor={false}
          smoothStreaming={false}
          streamId={streamId}
          {...(compiledMessage
            ? {
                inlineElements: compiledMessage.inlineElements,
                nodes: compiledMessage.nodes,
              }
            : {})}
        />
      </MarkdownStreamImageResolverContext.Provider>
    );
  const extras = message ? (
    <>
      <MessageBlockExtras
        groupId={groupId}
        message={message}
        onOpenConversationRef={onOpenConversationRef}
        onPreviewLocalFile={onPreviewLocalFile}
        referenceMode={referenceMode}
        workspaceId={workspaceId}
      />
      <MessageTaskCards
        groupId={groupId}
        live={live}
        message={message}
        workspaceId={workspaceId}
      />
      <MessageQuestionCards message={message} />
      <MessageMacAppItemCards message={message} />
      <MessageAgentRequestCards messageId={message.messageId} />
      <MessageMiniAppCards
        groupId={groupId}
        live={live}
        message={message}
        workspaceId={workspaceId}
      />
    </>
  ) : null;
  return (
    <article
      ref={articleRef}
      className={cx(
        "comma-chat-message-assistant",
        streaming && "comma-chat-message-assistant--draft"
      )}
      data-meeting-copy={meetingText}
      data-message-id={relationshipId}
      data-reply-animation-key={streamId}
      data-message-created-at={
        message ? normalizeMessageTimestamp(message.createdAt) : undefined
      }
      data-reply-streaming={streaming ? "true" : undefined}
      data-reply-chain-state={chainState}
      data-reply-to-message-id={message?.replyToMessageId}
      data-message-group-first={groupFirst?.toString()}
      data-message-group-last={groupLast?.toString()}
      data-message-gap={messageGap}
      data-actor-role={actorRole}
      data-router-identity-hidden={hideRouterIdentity || undefined}
      data-bubble-tail={hideRouterIdentity && bubbleTail ? "left" : undefined}
      data-reply-preview={replyPreviewElement ? true : undefined}
      data-table={holdsTable || undefined}
      data-widget={holdsWidget || undefined}
      data-slot="chat-assistant-output"
      data-testid={streaming ? "chat-assistant-draft" : undefined}
    >
      {!hideRouterIdentity && actorRole && groupLast !== false ? (
        <MessageAvatar
          actorRole={actorRole}
          workerVendor={workerSessionVendor(
            matchedWorkerSession?.runtime,
            matchedWorkerSession?.model
          )}
        />
      ) : null}
      {replyPreviewElement}
      <div
        className="comma-chat-assistant-response-body"
        data-source-label={sourceLabel ? true : undefined}
        data-table={holdsTable || undefined}
        data-widget={holdsWidget || undefined}
      >
        {sourceLabel}
        <WidgetPresence value={reportWidget}>
          {markdown}
          {draftUi}
          {extras}
        </WidgetPresence>
        {showActions && message && !codeOnly && copyText.trim() ? (
          <MessageCopyAction
            ariaLabel={messagesApi.chat_copy_reply()}
            copyText={copyText}
            messageId={message.messageId}
          >
            {forward ? <MessageForwardButton onPress={forward} /> : null}
          </MessageCopyAction>
        ) : null}
      </div>
    </article>
  );
});
