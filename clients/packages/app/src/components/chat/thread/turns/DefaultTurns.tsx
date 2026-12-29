import type { CommaLocale } from "@comma/i18n";
import { useCommaMessages } from "@comma/i18n/react";
import { cx } from "@comma/ui/components/utils";
import { Fragment, useCallback, useContext, type ReactNode } from "react";
import {
  emptyThreadTurnKey,
  type ConversationEntry,
  type ConversationTurn,
} from "../layout/conversationLayout";
import { AssistantResponseRow } from "../rows/assistant/AssistantResponseRow";
import { MessageRow } from "../rows/MessageRow";
import {
  RouterThreadBarContext,
  TranscriptThreadReplyBar,
} from "../../../router-threads/ThreadReplyBar";
import { ConversationTimestamp } from "./ConversationTimestamp";
import { ConversationTurnEntries } from "./ConversationTurnEntries";
import type { ThreadTurnsProps } from "./threadTurns";
import type { AnchoredTail } from "./useAnchoredTails";

export function DefaultTurns({
  afterMessages,
  anchoredTails,
  anchoredTailsFor,
  conversationTurns,
  historyBoundaryMessageId,
  lastTurnKey,
  locale,
  newTimestampId,
  newTimestampReplyLine,
  outgoing: { outgoingPresentationByTurnKey, outgoingTurnKeys },
  registerLatestTurnBody,
  registerLatestTurnShell,
  replyChainState,
  responseFeedback,
  rowRelationshipProps,
  rows: {
    groupId,
    live,
    onAnchorOutgoingTurn,
    onDiscard,
    onOpenConversationRef,
    onOutgoingAnimationComplete,
    onPreviewLocalFile,
    onRetry,
    workspaceId,
  },
  scrollEnabled,
  showMessageActions,
  suppressFirstTimestamp = false,
  visibleTurns,
}: ThreadTurnsProps & {
  anchoredTails: readonly AnchoredTail[] | undefined;
  locale: CommaLocale;
  registerLatestTurnBody: (node: HTMLElement | null) => void;
  registerLatestTurnShell: (node: HTMLElement | null) => void;
  scrollEnabled: boolean;
  showMessageActions: boolean;
}) {
  const messagesApi = useCommaMessages();
  const threadBarContext = useContext(RouterThreadBarContext);
  const streamingThreadRootId = threadBarContext?.host.folded
    ? threadBarContext.streamingRootId
    : undefined;
  const firstEntryKey = suppressFirstTimestamp
    ? visibleTurns[0]?.entries[0]?.key
    : undefined;
  const renderEntry = useCallback(
    (entry: ConversationEntry, turn: ConversationTurn) => {
      const row =
        entry.kind === "assistant-response" ? (
          <AssistantResponseRow
            {...rowRelationshipProps(entry.message?.messageId ?? entry.draft?.draftId)}
            live={live}
            chainState={replyChainState(entry.message?.messageId)}
            groupId={groupId}
            draft={entry.draft}
            message={entry.message}
            onOpenConversationRef={onOpenConversationRef}
            onPreviewLocalFile={onPreviewLocalFile}
            referenceMode="link"
            showActions={showMessageActions}
            streamId={entry.key}
            workspaceId={workspaceId}
          />
        ) : (
          <MessageRow
            {...rowRelationshipProps(entry.message.messageId)}
            live={live}
            chainState={replyChainState(entry.message.messageId)}
            groupId={groupId}
            message={entry.message}
            onAnchorOutgoingTurn={onAnchorOutgoingTurn}
            onDiscard={onDiscard}
            onOutgoingAnimationComplete={onOutgoingAnimationComplete}
            onOpenConversationRef={onOpenConversationRef}
            onPreviewLocalFile={onPreviewLocalFile}
            onRetry={onRetry}
            outgoingPresentation={
              entry.message.role === "user"
                ? outgoingPresentationByTurnKey.get(turn.key)
                : undefined
            }
            referenceMode="link"
            showActions={showMessageActions}
            workspaceId={workspaceId}
          />
        );
      const keyedRow = <Fragment key={entry.key}>{row}</Fragment>;
      const precedingRows: ReactNode[] = [];
      if (
        historyBoundaryMessageId &&
        entry.message?.messageId === historyBoundaryMessageId
      ) {
        precedingRows.push(
          <div className="comma-chat-history-gap" key="history-gap">
            {messagesApi.chat_reply_later_messages()}
          </div>
        );
      }
      if (entry.timestamp && entry.key !== firstEntryKey) {
        const isUser = entry.kind === "message" && entry.message.role === "user";
        const timedId =
          entry.kind === "message"
            ? entry.message.messageId
            : (entry.message?.messageId ?? entry.draft?.draftId);
        const isNew = timedId !== undefined && timedId === newTimestampId;
        precedingRows.push(
          <ConversationTimestamp
            animate={isUser && outgoingTurnKeys.has(turn.key)}
            createdAt={entry.timestamp.createdAt}
            isNew={isNew}
            key={`timestamp:${entry.key}`}
            locale={locale}
            messageId={timedId ?? entry.key}
            replyLine={isNew ? newTimestampReplyLine : undefined}
          />
        );
      }
      // A Router chat root whose replies are folded away shows its thread's bar under it,
      // including while its very first reply is streaming before `threadSummary` arrives.
      const threadBar =
        entry.message &&
        (entry.message.threadSummary ||
          (streamingThreadRootId !== undefined &&
            streamingThreadRootId === entry.message.messageId)) ? (
          <TranscriptThreadReplyBar
            key={`thread-bar:${entry.key}`}
            message={entry.message}
          />
        ) : null;
      return threadBar
        ? [...precedingRows, keyedRow, threadBar]
        : [...precedingRows, keyedRow];
    },
    [
      firstEntryKey,
      groupId,
      live,
      historyBoundaryMessageId,
      locale,
      messagesApi,
      newTimestampId,
      newTimestampReplyLine,
      onAnchorOutgoingTurn,
      onDiscard,
      onOpenConversationRef,
      onOutgoingAnimationComplete,
      onPreviewLocalFile,
      onRetry,
      outgoingPresentationByTurnKey,
      outgoingTurnKeys,
      replyChainState,
      rowRelationshipProps,
      showMessageActions,
      streamingThreadRootId,
      workspaceId,
    ]
  );
  return (
    <>
      {visibleTurns.map((turn, turnIndex) => {
        const isCurrent = turn.key === lastTurnKey;
        const firstEntry = turn.entries[0];
        const firstRelationshipId =
          firstEntry?.message?.messageId ??
          (firstEntry?.kind === "assistant-response"
            ? firstEntry.draft?.draftId
            : undefined);
        return (
          <div
            className={cx(
              "comma-chat-turn-shell",
              isCurrent && scrollEnabled && "comma-chat-latest-turn"
            )}
            data-chat-turn-anchor="true"
            data-chat-latest-turn={isCurrent ? "true" : undefined}
            data-chat-outgoing-turn={
              isCurrent && outgoingTurnKeys.has(turn.key) ? "true" : undefined
            }
            data-testid={isCurrent ? "chat-latest-turn" : undefined}
            data-turn-key={turn.key}
            data-continues-role={
              turnIndex > 0 &&
              rowRelationshipProps(firstRelationshipId).messageGap === "consecutive"
                ? "true"
                : undefined
            }
            key={turn.key}
            ref={isCurrent ? registerLatestTurnShell : null}
          >
            <div
              className="comma-chat-turn"
              data-testid={isCurrent ? "chat-current-turn" : undefined}
              data-turn-key={turn.key}
              ref={isCurrent ? registerLatestTurnBody : null}
            >
              <ConversationTurnEntries
                renderEntry={renderEntry}
                responseFeedback={isCurrent ? responseFeedback : undefined}
                turn={turn}
              />
              {anchoredTailsFor(turn.key)}
              {isCurrent ? afterMessages : null}
            </div>
          </div>
        );
      })}
      {conversationTurns.length === 0 && (afterMessages ?? anchoredTails) ? (
        <div
          className="comma-chat-turn"
          data-testid="chat-current-turn"
          data-turn-key={emptyThreadTurnKey}
        >
          {anchoredTailsFor(emptyThreadTurnKey)}
          {afterMessages}
        </div>
      ) : null}
    </>
  );
}
