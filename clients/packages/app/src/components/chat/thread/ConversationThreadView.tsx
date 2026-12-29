import { useCommaMessages } from "@comma/i18n/react";
import { ChatPanelMediaSurfaceProvider } from "@comma/ui/components/chat-panel";
import { useMemo, useRef } from "react";
import { ThreadHomeWidgetAwaitingContext } from "../../home/spaces/AddToHome";
import { ThreadHomeWidgetsProvider } from "../../home/spaces/useStandingHomeWidget";
import { hidesRouterIdentity } from "./replies/messageRelationships";
import { MessageReplyLines } from "./replies/MessageReplyLines";
import { ReplyThreadOverlay } from "./replies/ReplyThreadOverlay";
import { EmptyThread } from "./EmptyThread";
import { RouterOnboardingThread } from "./RouterOnboardingThread";
import { normalizeMessageTimestamp } from "./layout/messageTimestamp";
import { MessageForwarding } from "../forward/MessageForwarding";
import { MessageRow } from "./rows/MessageRow";
import { ThreadScrollViewport } from "./scroll/ThreadScrollViewport";
import {
  ThreadDefaultActorRoleContext,
  ThreadFileSourceContext,
  ThreadKeepMessageMountedContext,
  ThreadReplyActionsContext,
  ThreadUserAvatarContext,
} from "./threadContexts";
import { ConversationTimestamp } from "./turns/ConversationTimestamp";
import { DefaultTurns } from "./turns/DefaultTurns";
import type { ThreadTurnsProps } from "./turns/threadTurns";
import type { ConversationThreadModel } from "./useConversationThread";

export function ConversationThreadView({
  afterMessages,
  anchoredTails,
  contentMode,
  defaultAssistantActorRole,
  elements,
  fileSourceContext,
  follow,
  freezeContentInlineSizeOnWindowResize,
  historyBoundaryMessageId,
  homeWidgetAwaiting,
  initialReplyDraftId,
  isEmpty,
  keepMessageMounted,
  layout,
  locale,
  newTimestampId,
  origin,
  replies,
  replyThread,
  resize,
  responseFeedback,
  routerOnboarding,
  revealPlayer,
  rows,
  scrollAreaEdgeMask,
  scrollbar,
  showMessageActions,
  turnWindow,
}: ConversationThreadModel) {
  const messagesApi = useCommaMessages();
  const displayOnly = contentMode === "display-only";
  const columnRef = useRef<HTMLDivElement>(null);
  // Where a reply line runs down through the New timestamp's row, so its left
  // rule starts past it: at the bubbles' text inset beside a Router in Home, in
  // the avatar gutter otherwise (MessageReplyLines).
  const newTimestampLine =
    newTimestampId === undefined
      ? undefined
      : replies.relationships.crossedByLine.get(newTimestampId);
  const originTimestamp = origin?.messages[0]
    ? normalizeMessageTimestamp(origin.messages[0].createdAt)
    : undefined;
  const turns: ThreadTurnsProps = {
    afterMessages,
    anchoredTailsFor: layout.anchoredTailsFor,
    conversationTurns: layout.conversationTurns,
    historyBoundaryMessageId,
    lastTurnKey: layout.lastTurnKey,
    newTimestampId,
    newTimestampReplyLine:
      newTimestampLine === undefined
        ? undefined
        : newTimestampLine.role !== "user" &&
            hidesRouterIdentity(newTimestampLine.actorRole, defaultAssistantActorRole)
          ? "bubble"
          : "gutter",
    outgoing: layout.outgoing,
    replyChainState: replies.replyChainState,
    responseFeedback,
    rowRelationshipProps: replies.rowRelationshipProps,
    rows,
    suppressFirstTimestamp: originTimestamp !== undefined,
    visibleTurns: turnWindow.visibleTurns,
  };
  const hasWidgetReplies = useMemo(() => {
    const messageHasWidgetReply = (
      texts: readonly { readonly source?: string | undefined }[] | undefined
    ) => texts?.some((t) => t.source === "home_widget") === true;
    if (origin?.messages.some((m) => messageHasWidgetReply(m.display?.texts))) {
      return true;
    }
    if (
      replyThread.selection &&
      replyThread.messages.some((m) => messageHasWidgetReply(m.display?.texts))
    ) {
      return true;
    }
    for (const turn of turnWindow.visibleTurns) {
      for (const entry of turn.entries) {
        if (messageHasWidgetReply(entry.message?.display?.texts)) {
          return true;
        }
      }
    }
    return false;
  }, [
    origin?.messages,
    replyThread.messages,
    replyThread.selection,
    turnWindow.visibleTurns,
  ]);
  return (
    <ThreadFileSourceContext.Provider value={fileSourceContext}>
      <ThreadHomeWidgetAwaitingContext.Provider value={homeWidgetAwaiting}>
        <ThreadDefaultActorRoleContext.Provider value={defaultAssistantActorRole}>
          <ThreadReplyActionsContext.Provider value={replies.replyActions}>
            <ThreadUserAvatarContext.Provider value={replies.userAvatar}>
              <ThreadHomeWidgetsProvider
                enabled={hasWidgetReplies}
                workspaceId={rows.workspaceId}
              >
                <MessageForwarding
                  groupId={rows.groupId}
                  workspaceId={rows.workspaceId}
                >
                  <ChatPanelMediaSurfaceProvider
                    returnLabel={messagesApi.chat_video_jump_to_message()}
                  >
                    <ThreadScrollViewport
                      contentResizeTarget={elements.latestTurnBody}
                      displayOnly={displayOnly}
                      edgeMask={scrollAreaEdgeMask}
                      follow={follow}
                      freezeContentInlineSizeOnWindowResize={
                        freezeContentInlineSizeOnWindowResize
                      }
                      overlay={
                        replyThread.onExit ? (
                          <ReplyThreadOverlay
                            assistantDraft={replyThread.assistantDraft}
                            hiddenMessageIds={replyThread.hiddenMessageIds}
                            messages={replyThread.messages}
                            onExit={replyThread.onExit}
                            rows={rows}
                            selection={replyThread.selection}
                          />
                        ) : null
                      }
                      resize={resize}
                      scrollbar={scrollbar}
                    >
                      <div
                        className="comma-chat-thread"
                        data-display-only={displayOnly ? "" : undefined}
                        data-comma-hidden-older-count={turnWindow.hiddenOlderCount}
                        data-comma-turn-window-start={turnWindow.visibleStart}
                        data-empty={isEmpty ? "true" : undefined}
                        inert={displayOnly ? true : undefined}
                        ref={elements.threadRef}
                      >
                        <div
                          className="comma-chat-column"
                          ref={columnRef}
                          data-reply-chain-highlight={replies.highlightedChain}
                        >
                          <MessageReplyLines
                            columnRef={columnRef}
                            initialDraftId={initialReplyDraftId}
                            replies={replies.relationships.replies}
                            chainState={replies.replyChainState}
                          />
                          {turnWindow.olderAbove ? (
                            <div aria-hidden className="h-0" data-comma-load-older="" />
                          ) : null}
                          {origin ? (
                            <ThreadFileSourceContext.Provider
                              value={origin.fileSourceContext}
                            >
                              <div
                                className="comma-chat-turn-shell"
                                data-testid="chat-task-origin-message"
                              >
                                <div className="comma-chat-turn">
                                  {originTimestamp !== undefined ? (
                                    <ConversationTimestamp
                                      animate={false}
                                      createdAt={originTimestamp}
                                      isNew={false}
                                      locale={locale}
                                      messageId={origin.messages[0]!.messageId}
                                    />
                                  ) : null}
                                  {origin.messages.map((originMessage, index) => (
                                    <MessageRow
                                      {...rows}
                                      key={originMessage.messageId}
                                      bubbleTail={index === origin.messages.length - 1}
                                      chainState={undefined}
                                      message={originMessage}
                                      referenceMode="link"
                                      showActions={showMessageActions}
                                    />
                                  ))}
                                </div>
                              </div>
                            </ThreadFileSourceContext.Provider>
                          ) : null}
                          {isEmpty ? (
                            routerOnboarding ? (
                              <RouterOnboardingThread
                                {...routerOnboarding}
                                fallback={<EmptyThread />}
                              />
                            ) : (
                              <EmptyThread />
                            )
                          ) : null}
                          {/* Clearing this surface's transcript does not stop its Participant. */}
                          {turnWindow.visibleTurns.length === 0
                            ? responseFeedback?.({ hasResponse: false })
                            : null}
                          {/* An open reply thread covers the transcript, never its own messages. */}
                          <ChatPanelMediaSurfaceProvider
                            reveal={replyThread.onExit}
                            revealPlayer={revealPlayer}
                            visible={!(replyThread.onExit && replyThread.selection)}
                          >
                            <ThreadKeepMessageMountedContext.Provider
                              value={keepMessageMounted}
                            >
                              <DefaultTurns
                                {...turns}
                                anchoredTails={anchoredTails}
                                locale={locale}
                                registerLatestTurnBody={elements.registerLatestTurnBody}
                                registerLatestTurnShell={
                                  elements.registerLatestTurnShell
                                }
                                scrollEnabled={scrollbar.scrollEnabled}
                                showMessageActions={showMessageActions}
                              />
                            </ThreadKeepMessageMountedContext.Provider>
                          </ChatPanelMediaSurfaceProvider>
                        </div>
                      </div>
                    </ThreadScrollViewport>
                  </ChatPanelMediaSurfaceProvider>
                </MessageForwarding>
              </ThreadHomeWidgetsProvider>
            </ThreadUserAvatarContext.Provider>
          </ThreadReplyActionsContext.Provider>
        </ThreadDefaultActorRoleContext.Provider>
      </ThreadHomeWidgetAwaitingContext.Provider>
    </ThreadFileSourceContext.Provider>
  );
}
