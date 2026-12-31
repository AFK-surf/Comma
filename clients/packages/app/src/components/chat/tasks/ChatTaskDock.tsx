import type { AgentRequest } from "@comma/core-client";
import type { CommaTaskLabelCatalog } from "@comma/core/api-schemas";
import type { ChatMessage } from "@comma/core/chat";
import { useCommaMessages } from "@comma/i18n/react";
import { uiClock } from "@comma/ui/clock";
import {
  memo,
  useCallback,
  useEffect,
  useMemo,
  useRef,
  useState,
  type RefObject,
} from "react";
import { useTaskArchive } from "../../tasks/useTaskArchive";
import type { InlineTaskLinkAdapter } from "../thread/inline/MessageInlineElements";
import { ChatTaskPanel, type ChatTaskOpenTarget } from "./ChatTaskPanel";
import {
  usePanelTaskBatchDismissal,
  usePanelTaskDismissal,
  useRefreshPanelDismissalsWhenAttended,
} from "./chatTaskPanelDismissals";
import { useChatAttentionCards, type ChatAttentionCard } from "./useChatAttentionCards";
import { useChatCreatedTasks, type ChatCreatedTask } from "./useChatCreatedTasks";

export type ChatTaskDockReplyOptions = {
  advance?: boolean | undefined;
  progress?: { index: number; total: number } | undefined;
};

/** A run of pending cards answered one after another in their reply threads. */
type CardRun = {
  cardId: string;
  /** The card's deadline; a card gone after it expired, not answered. */
  expiresAt: number | null;
  index: number;
  rootId: string;
  total: number;
};

/** How long an answered card stays up before the next one takes its place. */
const CARD_RUN_HANDOFF_MS = 700;

/** Undo window before committing dock dismissals to the server. */
const DISMISS_UNDO_MS = 3500;

type PendingDismissBatch = {
  conversationId: string | undefined;
  cards: ChatAttentionCard[];
  tasks: ChatCreatedTask[];
  dismissQuestion: ((questionMessageId: string) => void | Promise<unknown>) | undefined;
  dismissTasks: (targets: readonly (readonly [string, number])[]) => void;
};

/**
 * Binds this conversation's pending confirmation cards and created Tasks to
 * the dual-bubble dock above the composer.
 *
 * It is its own memo boundary on purpose. The dock follows the Inbox
 * projection, the Task summary cache, acknowledgement stores, and pending
 * confirmation sources, while the conversation surface renders on every
 * streamed delta. Kept apart, a Task or card moving on renders the dock alone,
 * and a reply streaming in renders everything but the dock.
 */
export const ChatTaskDock = memo(function ChatTaskDock({
  closeReplyThread,
  conversationId,
  groupId,
  includeWorkspaceReviewTasks = false,
  labelCatalog,
  messages,
  onDismissQuestion,
  openReplyThread,
  replyRootId,
  replyTouched,
  requests,
  revealMessageHandle,
  revealTurnHandle,
  surfaceActive = true,
  taskLinkAdapter,
  threadsEnabled = false,
  threadsFolded = false,
  workspaceId,
}: {
  closeReplyThread: () => void;
  conversationId?: string | undefined;
  groupId: string;
  /** On Home Router Chat, also dock workspace-wide `needs_review` Tasks (including Station/Code Tasks). */
  includeWorkspaceReviewTasks?: boolean | undefined;
  labelCatalog?: CommaTaskLabelCatalog | undefined;
  messages: readonly ChatMessage[];
  /** Silently dismisses a `skipBehavior: "dismiss"` question card without opening it. */
  onDismissQuestion?:
    | ((questionMessageId: string) => Promise<unknown> | void)
    | undefined;
  /** Opens the reply thread of a message in this conversation; returns its root. */
  openReplyThread: (
    messageId: string,
    options?: ChatTaskDockReplyOptions
  ) => string | undefined;
  /** Root of the reply thread open now, if any. */
  replyRootId: string | undefined;
  /** The reader has acted in the open reply thread since it opened. */
  replyTouched: boolean;
  requests?: readonly AgentRequest[] | undefined;
  /** Shows a message of this chat in place, scrolled into view and highlighted. */
  revealMessageHandle?: RefObject<((messageId: string) => void) | null> | undefined;
  revealTurnHandle: RefObject<
    ((turnKey: string, highlightMessageId?: string) => void) | null
  >;
  surfaceActive?: boolean | undefined;
  /** How this surface opens a Task; shared with the transcript's Task chips. */
  taskLinkAdapter: InlineTaskLinkAdapter;
  /**
   * Router threads open beside the chat (Home). A card the chat shows itself is then answered where it is; only
   * a card inside a folded thread opens that thread.
   */
  threadsEnabled?: boolean | undefined;
  /** Whether Router thread replies are folded out of `messages`. */
  threadsFolded?: boolean | undefined;
  workspaceId: string;
}) {
  const copy = useCommaMessages();
  const workspaceReview = useMemo(
    () =>
      includeWorkspaceReviewTasks ? { enabled: surfaceActive, workspaceId } : undefined,
    [includeWorkspaceReviewTasks, surfaceActive, workspaceId]
  );
  const items = useChatCreatedTasks({ groupId, messages, workspaceReview });
  const attentionCards = useChatAttentionCards({
    conversationId,
    labelCatalog,
    messages,
    requests,
    threadsFolded,
  });
  const archive = useTaskArchive();
  const dismissPanelTask = usePanelTaskDismissal();
  const dismissPanelTasks = usePanelTaskBatchDismissal();
  // A Dismiss made on another device clears its row here once the reader is back.
  useRefreshPanelDismissalsWhenAttended();

  const handleArchive = useCallback(
    (task: ChatCreatedTask) =>
      archive(
        {
          group_id: task.groupId,
          id: task.conversationId,
          updated_at: task.archiveVersion,
        },
        "archive"
      ),
    [archive]
  );
  const [pendingDismiss, setPendingDismiss] = useState<PendingDismissBatch | null>(
    null
  );
  const pendingDismissRef = useRef<PendingDismissBatch | null>(null);
  const undoTimerCancelRef = useRef<(() => void) | undefined>(undefined);

  const flushBatch = useCallback((batch: PendingDismissBatch | null) => {
    if (!batch) return;
    const { dismissQuestion, dismissTasks } = batch;
    if (dismissQuestion && batch.cards.length > 0) {
      for (const card of batch.cards) {
        const questionMessageId = card.questionMessageId ?? card.messageId;
        if (!questionMessageId) continue;
        try {
          void Promise.resolve(dismissQuestion(questionMessageId)).catch(
            () => undefined
          );
        } catch {
          // Continue committing remaining staged items.
        }
      }
    }
    if (batch.tasks.length > 0) {
      dismissTasks(
        batch.tasks.map((task) => [task.conversationId, task.version] as const)
      );
    }
  }, []);

  const commitPendingDismiss = useCallback(() => {
    undoTimerCancelRef.current?.();
    undoTimerCancelRef.current = undefined;
    const batch = pendingDismissRef.current;
    pendingDismissRef.current = null;
    setPendingDismiss(null);
    flushBatch(batch);
  }, [flushBatch]);

  const stageDismiss = useCallback(
    (
      nextCards: readonly ChatAttentionCard[],
      nextTasks: readonly ChatCreatedTask[]
    ) => {
      const validCards = nextCards.filter(
        (card) => card.dismissible && (card.questionMessageId ?? card.messageId)
      );
      if (validCards.length === 0 && nextTasks.length === 0) return;
      let prev = pendingDismissRef.current;
      if (prev && prev.conversationId !== conversationId) {
        undoTimerCancelRef.current?.();
        undoTimerCancelRef.current = undefined;
        pendingDismissRef.current = null;
        flushBatch(prev);
        prev = null;
      }
      const cardIds = new Set(prev?.cards.map((card) => card.id) ?? []);
      const mergedCards = [...(prev?.cards ?? [])];
      for (const card of validCards) {
        if (!cardIds.has(card.id)) {
          cardIds.add(card.id);
          mergedCards.push(card);
        }
      }
      const taskIds = new Set(prev?.tasks.map((task) => task.conversationId) ?? []);
      const mergedTasks = [...(prev?.tasks ?? [])];
      for (const task of nextTasks) {
        if (!taskIds.has(task.conversationId)) {
          taskIds.add(task.conversationId);
          mergedTasks.push(task);
        }
      }
      const merged: PendingDismissBatch = {
        conversationId,
        cards: mergedCards,
        tasks: mergedTasks,
        dismissQuestion: onDismissQuestion,
        dismissTasks: dismissPanelTasks,
      };
      pendingDismissRef.current = merged;
      setPendingDismiss(merged);
      undoTimerCancelRef.current?.();
      undoTimerCancelRef.current = uiClock.after(DISMISS_UNDO_MS, commitPendingDismiss);
    },
    [
      commitPendingDismiss,
      conversationId,
      dismissPanelTasks,
      flushBatch,
      onDismissQuestion,
    ]
  );

  const handleUndoDismiss = useCallback(() => {
    undoTimerCancelRef.current?.();
    undoTimerCancelRef.current = undefined;
    pendingDismissRef.current = null;
    setPendingDismiss(null);
  }, []);

  // Reconcile staged items against live conversation state so server-answered
  // or removed items are neither counted in the Undo toast nor re-committed.
  const activePending = useMemo(() => {
    if (!pendingDismiss || pendingDismiss.conversationId !== conversationId) {
      return null;
    }
    const liveCardById = new Map(
      attentionCards.filter((card) => card.dismissible).map((card) => [card.id, card])
    );
    const liveTaskById = new Map(items.map((task) => [task.conversationId, task]));
    const liveCards = pendingDismiss.cards
      .map((card) => liveCardById.get(card.id))
      .filter((card): card is ChatAttentionCard => card !== undefined);
    const liveTasks = pendingDismiss.tasks
      .map((task) => liveTaskById.get(task.conversationId))
      .filter((task): task is ChatCreatedTask => task !== undefined);
    if (liveCards.length === 0 && liveTasks.length === 0) return null;
    return {
      ...pendingDismiss,
      cards: liveCards,
      tasks: liveTasks,
    };
  }, [attentionCards, conversationId, items, pendingDismiss]);

  useEffect(() => {
    const current = pendingDismissRef.current;
    if (!current || current.conversationId !== conversationId) return;
    if (!activePending) {
      undoTimerCancelRef.current?.();
      undoTimerCancelRef.current = undefined;
      pendingDismissRef.current = null;
      setPendingDismiss(null);
      return;
    }
    const sameCards =
      activePending.cards.length === current.cards.length &&
      activePending.cards.every((card, index) => card.id === current.cards[index]?.id);
    const sameTasks =
      activePending.tasks.length === current.tasks.length &&
      activePending.tasks.every(
        (task, index) =>
          task.conversationId === current.tasks[index]?.conversationId &&
          task.version === current.tasks[index]?.version
      );
    if (!sameCards || !sameTasks) {
      pendingDismissRef.current = activePending;
      setPendingDismiss(activePending);
    }
  }, [activePending, conversationId]);

  // Flush any pending undo batch before switching conversations or unmounting
  // so no staged dismissal is silently dropped.
  useEffect(() => {
    return () => {
      commitPendingDismiss();
    };
  }, [commitPendingDismiss, conversationId]);

  const handleDismiss = useCallback(
    (task: ChatCreatedTask) => dismissPanelTask(task.conversationId, task.version),
    [dismissPanelTask]
  );
  const handleDismissAll = useCallback(
    (tasks: readonly ChatCreatedTask[]) => stageDismiss([], tasks),
    [stageDismiss]
  );
  const handleDismissCard = useMemo(
    () =>
      onDismissQuestion
        ? (card: ChatAttentionCard) => stageDismiss([card], [])
        : undefined,
    [onDismissQuestion, stageDismiss]
  );
  const handleDismissAllCards = useMemo(
    () =>
      onDismissQuestion
        ? (cards: readonly ChatAttentionCard[]) => stageDismiss(cards, [])
        : undefined,
    [onDismissQuestion, stageDismiss]
  );

  const visibleAttentionCards = useMemo(() => {
    if (!activePending || activePending.cards.length === 0) return attentionCards;
    const hidden = new Set(activePending.cards.map((card) => card.id));
    return attentionCards.filter((card) => !hidden.has(card.id));
  }, [activePending, attentionCards]);

  const visibleItems = useMemo(() => {
    if (!activePending || activePending.tasks.length === 0) return items;
    const hidden = new Set(activePending.tasks.map((task) => task.conversationId));
    return items.filter((task) => !hidden.has(task.conversationId));
  }, [activePending, items]);

  const dismissUndo = useMemo(() => {
    if (!activePending) return undefined;
    const count = activePending.cards.length + activePending.tasks.length;
    if (count === 0) return undefined;
    return { count, onUndo: handleUndoDismiss };
  }, [activePending, handleUndoDismiss]);
  const handleOpen = useCallback(
    (task: ChatCreatedTask, target: ChatTaskOpenTarget) => {
      const title = task.title || copy.chat_ref_task();
      const open =
        target === "page" ? taskLinkAdapter.openTask : taskLinkAdapter.openInSidebar;
      open?.({
        ariaLabel: copy.tasks_open({ title }),
        conversationId: task.conversationId,
        groupId: task.groupId,
        title,
        workspaceId,
      });
    },
    [copy, taskLinkAdapter, workspaceId]
  );
  // Jumping to a settled Task's announcement is also its acknowledgement; a
  // running Task stays docked until it settles.
  const handleReveal = useCallback(
    (task: ChatCreatedTask) => {
      if (task.turnKey !== undefined) {
        revealTurnHandle.current?.(task.turnKey, task.messageId);
      }
      // A running Task or a standing Loop stays docked, so revealing it dismisses nothing.
      if (task.statusBucket !== "in_progress" && task.statusBucket !== "loops")
        dismissPanelTask(task.conversationId, task.version);
    },
    [dismissPanelTask, revealTurnHandle]
  );
  // Answering a card enters its message's reply thread: the card and its
  // context gather above the composer, the transcript blurred behind them.
  // With more cards pending, answering one hands over to the next until none
  // is left; leaving the thread ends the run. Beside Router threads, only
  // cards inside folded threads open one; the rest are shown in the chat.
  const [run, setRun] = useState<CardRun>();
  const cardsRef = useRef(visibleAttentionCards);
  useEffect(() => {
    cardsRef.current = visibleAttentionCards;
  }, [visibleAttentionCards]);
  const opensThread = useCallback(
    (card: ChatAttentionCard) =>
      card.messageId !== undefined &&
      (card.kind === "browser"
        ? card.inFoldedThread === true
        : !threadsEnabled || card.inFoldedThread === true),
    [threadsEnabled]
  );
  const handleRevealCard = useCallback(
    (card: ChatAttentionCard) => {
      if (!opensThread(card)) {
        setRun(undefined);
        const revealMessage = revealMessageHandle?.current;
        if (threadsEnabled && card.messageId !== undefined && revealMessage) {
          revealMessage(card.messageId);
        } else if (card.turnKey !== undefined) {
          if (card.messageId === undefined) revealTurnHandle.current?.(card.turnKey);
          else revealTurnHandle.current?.(card.turnKey, card.messageId);
        }
        return;
      }
      const messageId = card.messageId!;
      const total = cardsRef.current.filter(opensThread).length;
      const progress = total > 1 ? { index: 1, total } : undefined;
      const rootId = openReplyThread(messageId, { progress });
      if (rootId === undefined) {
        // No thread to answer in (the chat is read-only, or the message is
        // still sending): show the card where it is in the transcript.
        setRun(undefined);
        if (card.turnKey !== undefined) {
          revealTurnHandle.current?.(card.turnKey, messageId);
        }
        return;
      }
      setRun(
        progress
          ? { cardId: card.id, expiresAt: card.expiresAt, index: 1, rootId, total }
          : undefined
      );
    },
    [
      openReplyThread,
      opensThread,
      revealMessageHandle,
      revealTurnHandle,
      threadsEnabled,
    ]
  );
  const runCardAnswered =
    run !== undefined && !attentionCards.some((card) => card.id === run.cardId);
  useEffect(() => {
    if (!run) return;
    if (replyRootId !== run.rootId) {
      setRun(undefined);
      return;
    }
    if (!runCardAnswered) return;
    // Only an answer given here moves the run on. A card that expired, or was
    // answered on another device, ends the run and leaves its thread open.
    if (!replyTouched || (run.expiresAt !== null && uiClock.now() >= run.expiresAt)) {
      setRun(undefined);
      return;
    }
    // Presentation timing: the answered card shows its sent state before the
    // next one slides in.
    return uiClock.after(CARD_RUN_HANDOFF_MS, () => {
      const remaining = cardsRef.current.filter(opensThread);
      const next = remaining[0];
      const rootId =
        next?.messageId !== undefined
          ? openReplyThread(next.messageId, {
              advance: true,
              progress: { index: run.index + 1, total: run.index + remaining.length },
            })
          : undefined;
      if (next === undefined || rootId === undefined) {
        setRun(undefined);
        if (next === undefined) closeReplyThread();
        return;
      }
      setRun({
        cardId: next.id,
        expiresAt: next.expiresAt,
        index: run.index + 1,
        rootId,
        total: run.index + remaining.length,
      });
    });
  }, [
    closeReplyThread,
    openReplyThread,
    opensThread,
    replyRootId,
    replyTouched,
    run,
    runCardAnswered,
  ]);

  return (
    <ChatTaskPanel
      attentionCards={visibleAttentionCards}
      dismissUndo={dismissUndo}
      items={visibleItems}
      onArchive={handleArchive}
      onDismiss={handleDismiss}
      onDismissAll={handleDismissAll}
      onDismissAllCards={handleDismissAllCards}
      onDismissCard={handleDismissCard}
      onOpen={handleOpen}
      onReveal={handleReveal}
      onRevealCard={handleRevealCard}
    />
  );
});
