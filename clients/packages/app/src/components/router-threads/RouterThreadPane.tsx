import { ChatTaskCardsContext, useChatTaskCards } from "../chat/tasks/chatTaskCards";
import {
  InlineTaskLinkAdapterProvider,
  routeInlineTaskLinkAdapter,
  staticInlineTaskLinkAdapter,
  useInlineTaskLinkAdapter,
  type InlineTaskLinkAdapter,
} from "../chat/thread/inline/MessageInlineElements";
import {
  AgentRequestCardsContext,
  useAgentRequests,
} from "../chat/requests/useAgentRequests";
import {
  AgentBrowserRequestContext,
  type AgentBrowserRequestContextValue,
} from "../chat/requests/AgentRequestCard";
import { AgentBrowserPanel } from "../chat/conversation/browser/AgentBrowserPanel";
import { FloatingAgentBrowser } from "../chat/conversation/browser/FloatingAgentBrowser";
import { agentBrowserId } from "../chat/conversation/browser/agentBrowserPlace";
import type { ChatPendingSend, ChatThreadSummary } from "@comma/chat-contract";
import {
  decodeUserMessage,
  userParts,
  type ChatAssistantDraft,
  type ChatMessage,
} from "@comma/core/chat";
import { formatNumber } from "@comma/i18n";
import { useCommaLocale, useCommaMessages } from "@comma/i18n/react";
import { uiClock } from "@comma/ui/clock";
import { AiInput } from "@comma/ui/components/ai-input";
import {
  ArrowDownIcon,
  ArrowUpIcon,
  BellIcon,
  InboxMarkUnreadIcon,
  MoreHorizontalIcon,
  XIcon,
} from "@comma/ui/components/icons";
import { Menu, MenuItem, MenuPopover, MenuTrigger } from "@comma/ui/components/menu";
import { ScrollArea, ScrollAreaLoadMore } from "@comma/ui/components/scroll-area";
import { isEditableTarget } from "@comma/ui/components/settings-shortcut";
import { taskToolbarIconButtonClassName } from "@comma/ui/components/task-workspace";
import { toast } from "@comma/ui/components/toast";
import { Tooltip } from "@comma/ui/components/tooltip";
import { spacing } from "@comma/ui/tokens";
import {
  useCallback,
  useEffect,
  useId,
  useLayoutEffect,
  useMemo,
  useRef,
  useState,
  type ReactNode,
} from "react";
import { Button as AriaButton } from "react-aria-components";
import { ProactiveReceiptContext } from "../chat/thread/inline/proactiveReceipts";
import { useProactiveReceipts } from "../chat/thread/inline/useProactiveReceipts";
import { MessageForwarding } from "../chat/forward/MessageForwarding";
import { messageRelationships } from "../chat/thread/replies/messageRelationships";
import { AssistantResponseRow } from "../chat/thread/rows/assistant/AssistantResponseRow";
import { MessageRow, messageRowRole } from "../chat/thread/rows/MessageRow";
import {
  ThreadDefaultActorRoleContext,
  ThreadFileSourceContext,
  type ThreadFileSource,
} from "../chat/thread/threadContexts";
import { isOnboardingOpen } from "../onboarding/onboardingPresence";
import { typeSelectPopoverSelector } from "../shortcuts/typeSelectPopover";
import { StepButton } from "../tasks/TaskSequenceNavigator";
import type { RouterThreadIntent, RouterThreadTarget } from "./routerThreadHost";
import {
  clearRouterThreadKeptUnread,
  keepRouterThreadUnreadWhileOpen,
  useKeptRouterThreadUnreadSeq,
  useMarkRouterThreadRead,
  usePrefetchNeighbourThreads,
  useRouterThreadMessages,
  useRouterThreadPaneOpen,
  type RouterThreadActions,
} from "./useRouterThreads";

// Keys belong to the thread only while focus is not in a layer over it: a menu or list box takes typed letters, and
// a dialog or the floating Router window covers the thread.
const layeredSurfaceSelector = `${typeSelectPopoverSelector}, [data-testid="floating-router-window"], dialog, [role="dialog"], [role="alertdialog"], [role="menu"], [role="listbox"]`;

const openDialogSelector = 'dialog[open], [role="dialog"], [role="alertdialog"]';

/** Whether a dialog shows over the page (one kept mounted while hidden does not count). */
function dialogShown() {
  for (const dialog of document.querySelectorAll<HTMLElement>(openDialogSelector)) {
    if (dialog.closest("[inert], [hidden], [aria-hidden='true']")) continue;
    if (typeof dialog.checkVisibility !== "function" || dialog.checkVisibility())
      return true;
  }
  return false;
}

/** How long a message a link pointed at stays marked once the thread scrolled to it. */
const HIGHLIGHT_MS = 1600;

export type RouterThreadFocusRequest = {
  intent: RouterThreadIntent;
  messageId?: string | undefined;
  seq: number;
};

function noop() {}

/** A reply still on its way, as the row that shows it. */
function pendingMessage(item: ChatPendingSend): ChatMessage {
  const display = decodeUserMessage(item.text);
  return {
    attachments: [],
    createdAt: item.createdAt,
    delivery: item.status === "failed" ? "failed" : "sending",
    display,
    ...(item.error ? { error: item.error } : {}),
    messageId: item.clientRequestId,
    parts: userParts(display),
    refs: [],
    ...(item.replyToMessageId ? { replyToMessageId: item.replyToMessageId } : {}),
    role: "user",
    source: "pending",
    status: item.status,
    text: item.text,
  };
}

/** Each message's place in its run of one sender's messages, as the transcript groups them. */
function rowPlaces(thread: readonly ChatMessage[]) {
  const { positions } = messageRelationships(thread, new Set(), "router");
  const tails = new Set(
    thread
      .filter((message, index) => {
        const next = thread[index + 1];
        return (
          !next ||
          message.role !== next.role ||
          message.platformSource !== next.platformSource ||
          (message.role === "user" && message.createdBy !== next.createdBy)
        );
      })
      .map((message) => message.messageId)
  );
  return (messageId: string) => {
    const position = positions.get(messageId);
    return {
      bubbleTail: tails.has(messageId),
      groupFirst: position?.first,
      groupLast: position?.last,
    };
  };
}

/**
 * One Router chat thread: its root, a hairline with the reply count, the replies with a reply being written and
 * replies being sent, and the thread's own composer. The header steps through `order` (M and K) and closes the pane.
 * Home's thread sidebar and the Inbox's Threads detail show the same pane.
 */
export function RouterThreadPane({
  actions,
  focusRequest,
  headerActions,
  keyboardActive,
  onClose,
  onStep,
  order,
  rootMessageId,
  rowProps,
  target,
  testId = "router-thread-pane",
}: {
  actions: RouterThreadActions;
  /** How the thread was opened last: browsing focuses the pane, replying its composer. */
  focusRequest?: RouterThreadFocusRequest | undefined;
  /** Actions of the place showing the pane, such as the Inbox's "View in Home". */
  headerActions?: ReactNode;
  /** The pane takes M, K, R and Escape while nothing else on the page holds the keyboard. */
  keyboardActive: boolean;
  onClose?: (() => void) | undefined;
  onStep: (rootMessageId: string) => void;
  /** The threads M and K step through, newest reply first. */
  order: readonly ChatThreadSummary[];
  rootMessageId: string;
  /** What the rows of the chat it came from use: file previews and conversation links. */
  rowProps?: Pick<
    Parameters<typeof MessageRow>[0],
    "onOpenConversationRef" | "onPreviewLocalFile"
  >;
  target: RouterThreadTarget;
  testId?: string;
}) {
  const messages = useCommaMessages();
  const locale = useCommaLocale();
  const paneRef = useRef<HTMLElement | null>(null);
  const viewportRef = useRef<HTMLDivElement | null>(null);
  const composerRef = useRef<HTMLDivElement | null>(null);
  const { value } = useRouterThreadMessages(target, rootMessageId);
  const index = order.findIndex((item) => item.rootMessageId === rootMessageId);
  const total = order.length;
  usePrefetchNeighbourThreads(actions, order, rootMessageId);

  const root = value?.root ?? null;
  const summary =
    value?.summary ?? (index >= 0 ? order[index] : undefined) ?? root?.threadSummary;
  const replies = value?.messages;
  const pending = value?.pending;
  const assistantDraft: ChatAssistantDraft | undefined = value?.assistantDraft;
  const thread = useMemo(() => {
    const rows: ChatMessage[] = [];
    if (root) rows.push(root);
    for (const message of replies ?? []) {
      if (message.messageId !== root?.messageId) rows.push(message);
    }
    for (const item of pending ?? []) rows.push(pendingMessage(item));
    return rows;
  }, [pending, replies, root]);
  // The pane shows outside the chat's own element, and with messages the chat may not hold.
  const { record: recordProactiveInteraction, recordLinkClick } = useProactiveReceipts({
    conversationId: target.conversationId,
    groupId: target.groupId,
    live: true,
    messages: thread,
  });
  // The "N replies" hairline breaks the run: the root is a group of its own (its bubble keeps its tail), and the
  // replies group among themselves.
  const place = useMemo(() => {
    const rootId = root?.messageId;
    const replyPlace = rowPlaces(root ? thread.slice(1) : thread);
    return (messageId: string) =>
      messageId === rootId
        ? { bubbleTail: true, groupFirst: true, groupLast: true }
        : replyPlace(messageId);
  }, [root, thread]);
  // The Tasks its messages announce show as cards here too: the chat beside it folds those messages out, so its
  // own cards do not know them. A card follows its Worker only while the thread is the one the reader is in.
  const taskCards = useChatTaskCards(thread, keyboardActive);
  // A Task link opens as the chat's do. Outside a chat (the Inbox), it opens in the Chat Sidebar.
  const inheritedTaskLinks = useInlineTaskLinkAdapter();
  const openConversationRef = rowProps?.onOpenConversationRef;
  const taskLinks = useMemo<InlineTaskLinkAdapter>(
    () =>
      inheritedTaskLinks !== staticInlineTaskLinkAdapter || !openConversationRef
        ? inheritedTaskLinks
        : {
            ...routeInlineTaskLinkAdapter,
            openInSidebar: ({ conversationId, groupId, title }) =>
              openConversationRef({
                conversationId,
                groupId,
                kind: "agent_task",
                title,
              }),
          },
    [inheritedTaskLinks, openConversationRef]
  );
  // The Agent's requests (connect an account, approve) raised in this thread's turns: a card in the reply that owns
  // it, or after the replies while the Agent waits on it.
  const { cards: requestCards, tails: requestTails } = useAgentRequests({
    conversationId: target.conversationId,
    groupId: target.groupId,
    live: keyboardActive,
    messages: thread,
    ownTurnsOnly: true,
    workspaceId: target.workspaceId,
  });
  const [threadBrowser, setThreadBrowser] = useState<
    { agentId: string; sessionId: string; place: "inline" | "floating" } | undefined
  >(undefined);
  const threadBrowserKey =
    threadBrowser && target.workspaceId
      ? agentBrowserId(target.workspaceId, {
          agent_id: threadBrowser.agentId,
          session_id: threadBrowser.sessionId,
        })
      : undefined;
  const threadBrowserPanelId = useId();
  const browserRequestContext = useMemo<AgentBrowserRequestContextValue>(
    () => ({
      browserOpen: threadBrowser !== undefined,
      onOpenBrowser: target.workspaceId
        ? (browserTarget) => setThreadBrowser({ ...browserTarget, place: "inline" })
        : undefined,
    }),
    [threadBrowser, target.workspaceId]
  );
  const replyCount = Math.max(summary?.replyCount ?? 0, thread.length - (root ? 1 : 0));

  const fileSource = useMemo<ThreadFileSource>(
    () => ({ conversationId: target.conversationId, groupId: target.groupId }),
    [target.conversationId, target.groupId]
  );

  // Marked unread by hand (from this menu, or from the thread's row in a list beside it): the thread stays unread
  // while the reader looks at it, until they mark it read, open another thread, or a newer reply comes.
  useRouterThreadPaneOpen(target, rootMessageId);
  const keptUnreadSeq = useKeptRouterThreadUnreadSeq(target, rootMessageId);
  const keepUnread =
    keptUnreadSeq !== undefined && (summary?.lastReplySeq ?? 0) <= keptUnreadSeq;
  useMarkRouterThreadRead({
    actions,
    enabled: keyboardActive && value?.status === "ready" && !keepUnread,
    rootMessageId,
    summary,
    surfaceRef: paneRef,
  });

  // The composer's text is the thread's own draft, kept by the core while the reader steps between threads.
  const coreDraft = value?.draft;
  const [draft, setDraftState] = useState({
    rootMessageId,
    seeded: value !== undefined,
    text: coreDraft ?? "",
  });
  // Another thread, or this one's first value: the composer starts from the core's draft for it.
  if (draft.rootMessageId !== rootMessageId)
    setDraftState({
      rootMessageId,
      seeded: value !== undefined,
      text: coreDraft ?? "",
    });
  else if (!draft.seeded && value !== undefined)
    setDraftState({
      rootMessageId,
      seeded: true,
      text: draft.text || (coreDraft ?? ""),
    });
  const draftTextRef = useRef(draft);
  useLayoutEffect(() => {
    draftTextRef.current = draft;
  });
  const [sending, setSending] = useState(false);
  const setDraft = useCallback(
    (text: string) => {
      setDraftState({ rootMessageId, seeded: true, text });
      void actions.setDraft(rootMessageId, text);
    },
    [actions, rootMessageId]
  );
  const send = useCallback(
    (text: string) => {
      const body = text.trim();
      if (!body || sending) return;
      setSending(true);
      setDraftState({ rootMessageId, seeded: true, text: "" });
      stickToBottom.current = true;
      actions
        .send(rootMessageId, body)
        .catch(() => {
          toast.error(messages.router_thread_send_failed());
          // What the reader wrote comes back to the composer, unless they already started another reply.
          // Only an empty composer takes it back, so a reply begun meanwhile stays the draft.
          if (
            draftTextRef.current.rootMessageId !== rootMessageId ||
            draftTextRef.current.text
          )
            return;
          setDraftState({ rootMessageId, seeded: true, text: body });
          void actions.setDraft(rootMessageId, body);
        })
        .finally(() => setSending(false));
    },
    [actions, messages, rootMessageId, sending]
  );

  const focusComposer = useCallback(() => {
    composerRef.current
      ?.querySelector<HTMLElement>('textarea, [contenteditable="true"]')
      ?.focus({ preventScroll: true });
  }, []);
  const focusPane = useCallback(() => {
    paneRef.current?.focus({ preventScroll: true });
  }, []);

  // Browsing into a thread leaves the keyboard on the pane, so M and K step at once; Reply puts it in the composer.
  const focusSeq = focusRequest?.seq;
  const focusIntent = focusRequest?.intent;
  useEffect(() => {
    if (focusSeq === undefined) return;
    if (focusIntent === "reply") focusComposer();
    else focusPane();
  }, [focusComposer, focusIntent, focusPane, focusSeq]);

  const step = useCallback(
    (by: 1 | -1) => {
      const next = order[index + by];
      if (index < 0 || !next) return;
      onStep(next.rootMessageId);
    },
    [index, onStep, order]
  );

  useEffect(() => {
    if (!keyboardActive) return undefined;
    const onKeyDown = (event: KeyboardEvent) => {
      if (
        event.defaultPrevented ||
        event.altKey ||
        event.ctrlKey ||
        event.metaKey ||
        isOnboardingOpen()
      )
        return;
      const pane = paneRef.current;
      const element = event.target instanceof Element ? event.target : null;
      if (element?.closest(layeredSurfaceSelector)) return;
      // A dialog open over the page holds the keyboard even when focus fell to the body.
      if (dialogShown()) return;
      if (
        !element?.closest(".comma-chat-route") &&
        document.querySelector(
          '[data-testid="floating-router-window"][data-open="true"]'
        )
      )
        return;
      const inComposer = Boolean(
        pane && element && composerRef.current?.contains(element)
      );
      if (event.key === "Escape") {
        // Out of the composer first, so M and K step again; then the pane closes.
        if (inComposer) {
          event.preventDefault();
          focusPane();
          return;
        }
        if (isEditableTarget(event.target) || !onClose) return;
        event.preventDefault();
        onClose();
        return;
      }
      if (event.shiftKey || event.repeat || isEditableTarget(event.target)) return;
      if (event.code === "KeyM") {
        event.preventDefault();
        step(1);
      } else if (event.code === "KeyK") {
        event.preventDefault();
        step(-1);
      } else if (event.code === "KeyR") {
        event.preventDefault();
        focusComposer();
      }
    };
    window.addEventListener("keydown", onKeyDown);
    return () => window.removeEventListener("keydown", onKeyDown);
  }, [focusComposer, focusPane, keyboardActive, onClose, step]);

  // Scrolling: a thread opens at its latest reply (or the message a link named) with no motion, keeps its place when
  // older replies load above, and follows new replies while the reader is at the end.
  const stickToBottom = useRef(true);
  const anchor = useRef<{ first?: string | undefined; height: number; root: string }>({
    height: 0,
    root: rootMessageId,
  });
  const highlightMessageId = focusRequest?.messageId;
  const [highlighted, setHighlighted] = useState<string>();
  if (anchor.current.root !== rootMessageId) {
    anchor.current = { height: 0, root: rootMessageId };
    stickToBottom.current = true;
  }
  // The root stays first, so older replies loading above show as a new first reply.
  const firstReplyId = thread.find(
    (message) => message.messageId !== root?.messageId
  )?.messageId;
  const assistantDraftText = assistantDraft?.text;
  const rowCount = thread.length;
  useLayoutEffect(() => {
    const viewport = viewportRef.current;
    if (!viewport) return;
    const previous = anchor.current;
    if (previous.first && previous.first !== firstReplyId && previous.height > 0) {
      viewport.scrollTop += viewport.scrollHeight - previous.height;
    } else if (stickToBottom.current) {
      viewport.scrollTop = viewport.scrollHeight;
    }
    anchor.current = {
      first: firstReplyId,
      height: viewport.scrollHeight,
      root: rootMessageId,
    };
  }, [assistantDraftText, firstReplyId, rootMessageId, rowCount]);
  useEffect(() => {
    const viewport = viewportRef.current;
    if (!viewport) return undefined;
    const onScroll = () => {
      stickToBottom.current =
        viewport.scrollHeight - viewport.scrollTop - viewport.clientHeight < 24;
    };
    viewport.addEventListener("scroll", onScroll, { passive: true });
    return () => viewport.removeEventListener("scroll", onScroll);
  }, []);
  const highlightShown = Boolean(
    highlightMessageId &&
    thread.some((message) => message.messageId === highlightMessageId)
  );
  useLayoutEffect(() => {
    if (!highlightShown || !highlightMessageId) return undefined;
    const row = paneRef.current?.querySelector<HTMLElement>(
      `article[data-message-id="${CSS.escape(highlightMessageId)}"]`
    );
    if (!row) return undefined;
    stickToBottom.current = false;
    row.scrollIntoView({ block: "center" });
    setHighlighted(highlightMessageId);
    return uiClock.after(HIGHLIGHT_MS, () => setHighlighted(undefined));
  }, [focusRequest?.seq, highlightMessageId, highlightShown]);

  const renderRow = (message: ChatMessage) => {
    const common = {
      ...place(message.messageId),
      chainState: undefined,
      groupId: target.groupId,
      live: true,
      referenceMode: "link" as const,
      showActions: message.source !== "pending",
      workspaceId: target.workspaceId,
      ...rowProps,
    };
    return messageRowRole(message) === "assistant" ? (
      <ProactiveReceiptContext.Provider
        key={message.messageId}
        value={recordProactiveInteraction}
      >
        <AssistantResponseRow
          {...common}
          message={message}
          streamId={message.messageId}
        />
      </ProactiveReceiptContext.Provider>
    ) : (
      <MessageRow
        {...common}
        key={message.messageId}
        message={message}
        onDiscard={noop}
        onRetry={noop}
      />
    );
  };

  const status = value?.status ?? "loading";
  const muted = summary?.muted === true;
  const unread = summary?.unread === true;
  const rootReply = root ? [root] : [];
  const replyRows = thread.slice(rootReply.length);

  return (
    <section
      aria-label={messages.router_thread_region()}
      className="comma-router-thread-pane"
      data-root-message-id={rootMessageId}
      data-status={status}
      data-testid={testId}
      onClickCapture={recordLinkClick}
      ref={paneRef}
      tabIndex={-1}
    >
      <header className="comma-router-thread-header">
        <h2 className="comma-router-thread-title">{messages.router_thread_title()}</h2>
        <div className="comma-router-thread-header-actions">
          {index >= 0 && total > 1 ? (
            <>
              <span
                className="comma-router-thread-position"
                data-testid="router-thread-position"
              >
                <span aria-hidden>
                  <span className="text-secondary">{index + 1}</span> / {total}
                </span>
                <span className="app-sr-only">
                  {messages.router_thread_position({
                    index: String(index + 1),
                    total: String(total),
                  })}
                </span>
              </span>
              <div className="inline-flex h-6 shrink-0 items-center rounded-full border border-primary bg-fg-button shadow-xs">
                <StepButton
                  className="rounded-l-full pl-xxs"
                  disabled={index >= total - 1}
                  icon={<ArrowDownIcon />}
                  label={messages.router_thread_next()}
                  onPress={() => step(1)}
                  shortcut="M"
                  testId="router-thread-next"
                />
                <span
                  aria-hidden
                  className="w-px shrink-0 self-stretch bg-border-primary"
                />
                <StepButton
                  className="rounded-r-full pr-xxs"
                  disabled={index <= 0}
                  icon={<ArrowUpIcon />}
                  label={messages.router_thread_previous()}
                  onPress={() => step(-1)}
                  shortcut="K"
                  testId="router-thread-previous"
                />
              </div>
            </>
          ) : null}
          {headerActions}
          <MenuTrigger>
            <AriaButton
              aria-label={messages.router_thread_more()}
              className={taskToolbarIconButtonClassName}
              data-testid="router-thread-more"
            >
              <MoreHorizontalIcon />
            </AriaButton>
            <MenuPopover offset={spacing.xs} placement="bottom end">
              <Menu
                aria-label={messages.router_thread_more()}
                className="w-44 bg-popup-secondary px-sm py-sm shadow-2xl"
                onAction={(key) => {
                  if (key === "mute") void actions.setMuted(rootMessageId, !muted);
                  else if (key === "unread") {
                    keepRouterThreadUnreadWhileOpen(
                      target,
                      rootMessageId,
                      summary?.lastReplySeq ?? 0
                    );
                    void actions.markUnread(rootMessageId);
                  } else if (key === "read" && summary) {
                    clearRouterThreadKeptUnread(target, rootMessageId);
                    void actions
                      .markRead(rootMessageId, summary.lastReplySeq)
                      .catch(noop);
                  }
                }}
              >
                <MenuItem
                  contentClassName="h-8"
                  gutter="none"
                  icon={<BellIcon />}
                  id="mute"
                >
                  {muted
                    ? messages.router_thread_unmute()
                    : messages.router_thread_mute()}
                </MenuItem>
                <MenuItem
                  contentClassName="h-8"
                  gutter="none"
                  icon={<InboxMarkUnreadIcon />}
                  id={unread ? "read" : "unread"}
                >
                  {unread
                    ? messages.router_thread_mark_read()
                    : messages.router_thread_mark_unread()}
                </MenuItem>
              </Menu>
            </MenuPopover>
          </MenuTrigger>
          {onClose ? (
            <Tooltip
              content={messages.router_thread_close()}
              placement="bottom"
              shortcut="Esc"
            >
              <AriaButton
                aria-label={messages.router_thread_close()}
                className={taskToolbarIconButtonClassName}
                data-testid="router-thread-close"
                onPress={onClose}
              >
                <XIcon />
              </AriaButton>
            </Tooltip>
          ) : null}
        </div>
      </header>
      <ThreadDefaultActorRoleContext.Provider value="router">
        <ThreadFileSourceContext.Provider value={fileSource}>
          <MessageForwarding groupId={target.groupId} workspaceId={target.workspaceId}>
            <ScrollArea
              className="min-h-0 flex-1"
              contentClassName="comma-router-thread-content"
              edgeEffect="mask"
              edgeMask={{ endSize: 16, startSize: 8 }}
              ref={viewportRef}
              viewportProps={{ "aria-label": messages.router_thread_region() }}
            >
              {status === "error" || status === "not-found" ? (
                <p
                  className="comma-router-thread-state"
                  data-testid="router-thread-error"
                >
                  {status === "not-found"
                    ? messages.router_thread_not_found()
                    : messages.router_thread_load_failed()}
                </p>
              ) : !root && status === "loading" ? (
                <p
                  className="comma-router-thread-state"
                  data-testid="router-thread-loading"
                >
                  {messages.router_thread_loading()}
                </p>
              ) : (
                <InlineTaskLinkAdapterProvider adapter={taskLinks}>
                  <ChatTaskCardsContext.Provider value={taskCards}>
                    <AgentRequestCardsContext.Provider value={requestCards}>
                      <AgentBrowserRequestContext.Provider
                        value={browserRequestContext}
                      >
                        <div className="comma-chat-column comma-router-thread-column">
                          {rootReply.map(renderRow)}
                          {replyCount > 0 ? (
                            <div
                              className="comma-router-thread-divider"
                              data-testid="router-thread-divider"
                            >
                              <span className="comma-router-thread-divider-label">
                                {messages.router_thread_replies({
                                  count: replyCount,
                                  formattedCount: formatNumber(replyCount, locale),
                                })}
                              </span>
                            </div>
                          ) : null}
                          {value?.hasOlder ? (
                            <ScrollAreaLoadMore
                              edge="start"
                              hasMore
                              loading={value.loadingOlder}
                              onLoadMore={() => void actions.loadOlder(rootMessageId)}
                              quiet
                            />
                          ) : null}
                          {replyRows.map((message) => (
                            <div
                              className="comma-router-thread-row"
                              data-highlighted={
                                highlighted === message.messageId ? "true" : undefined
                              }
                              key={message.messageId}
                            >
                              {renderRow(message)}
                            </div>
                          ))}
                          {assistantDraft && assistantDraft.text ? (
                            <AssistantResponseRow
                              bubbleTail
                              chainState={undefined}
                              draft={assistantDraft}
                              groupId={target.groupId}
                              live
                              referenceMode="link"
                              showActions={false}
                              streamId={assistantDraft.draftId}
                              workspaceId={target.workspaceId}
                            />
                          ) : null}
                          {requestTails.map((tail) => (
                            <div className="comma-router-thread-row" key={tail.key}>
                              {tail.node}
                            </div>
                          ))}
                          {threadBrowser?.place === "inline" && target.workspaceId ? (
                            <div
                              className="comma-router-thread-row comma-agent-browser-inline"
                              data-testid="router-thread-browser-inline"
                            >
                              <AgentBrowserPanel
                                key={threadBrowserKey}
                                binding={{
                                  agent_id: threadBrowser.agentId,
                                  busy: false,
                                  control: "handoff_pending",
                                  session_id: threadBrowser.sessionId,
                                  status: "ready",
                                  updated_at: "",
                                }}
                                canDock={false}
                                canHide
                                id={threadBrowserPanelId}
                                onClosed={() => setThreadBrowser(undefined)}
                                onPlace={(next) => {
                                  if (next === "closed") {
                                    setThreadBrowser(undefined);
                                  } else if (next === "floating") {
                                    setThreadBrowser((cur) =>
                                      cur ? { ...cur, place: "floating" } : undefined
                                    );
                                  }
                                }}
                                onRefresh={() => undefined}
                                place="inline"
                                workspaceId={target.workspaceId}
                              />
                            </div>
                          ) : null}
                        </div>
                      </AgentBrowserRequestContext.Provider>
                    </AgentRequestCardsContext.Provider>
                  </ChatTaskCardsContext.Provider>
                </InlineTaskLinkAdapterProvider>
              )}
            </ScrollArea>
          </MessageForwarding>
        </ThreadFileSourceContext.Provider>
      </ThreadDefaultActorRoleContext.Provider>
      <div className="comma-router-thread-composer" ref={composerRef}>
        <AiInput
          className="comma-chat-composer"
          data-testid="router-thread-composer"
          onSubmit={send}
          onValueChange={setDraft}
          placeholder={messages.router_thread_reply_placeholder()}
          sendLabel={messages.router_thread_send()}
          showAttachButton={false}
          showVoiceButton={false}
          size="small"
          submitDisabled={sending || !draft.text.trim() || !root}
          submitPending={sending}
          value={draft.text}
        />
      </div>
      {threadBrowser?.place === "floating" && target.workspaceId ? (
        <FloatingAgentBrowser area={paneRef} browserKey={threadBrowserKey}>
          <AgentBrowserPanel
            key={threadBrowserKey}
            binding={{
              agent_id: threadBrowser.agentId,
              busy: false,
              control: "handoff_pending",
              session_id: threadBrowser.sessionId,
              status: "ready",
              updated_at: "",
            }}
            canDock={false}
            id={threadBrowserPanelId}
            onClosed={() => setThreadBrowser(undefined)}
            onPlace={(next) => {
              if (next === "closed") {
                setThreadBrowser((cur) =>
                  cur ? { ...cur, place: "inline" } : undefined
                );
              }
            }}
            onRefresh={() => undefined}
            place="floating"
            workspaceId={target.workspaceId}
          />
        </FloatingAgentBrowser>
      ) : null}
    </section>
  );
}
