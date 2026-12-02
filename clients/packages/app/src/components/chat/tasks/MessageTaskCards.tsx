import { resolveTaskRef } from "@comma/core/chat";
import type { ChatInlineTask } from "@comma/chat-contract";
import type { ChatMessage } from "@comma/core/chat";
import { useCommaLocale, useCommaMessages } from "@comma/i18n/react";
import { TaskCard } from "@comma/ui/components/task-board";
import {
  TaskSummaryCard,
  taskStatusBucket,
  taskStatusIcon,
} from "@comma/ui/components/task-workspace";
import { TaskArchiveMenu } from "@comma/ui/components/task-workspace/TaskArchiveMenu";
import { cx } from "@comma/ui/components/utils";
import {
  cloneElement,
  memo,
  useContext,
  useEffect,
  useMemo,
  useState,
  useSyncExternalStore,
  type ReactElement,
} from "react";
import { useProductInboxItem } from "../../../product-inbox";
import { taskLoopStanding, taskLoopStop } from "../../tasks/taskLoopLabels";
import { taskOriginKey } from "../../tasks/taskOrigin";
import { useArchiveAction, useTaskSummary } from "../../tasks/useTaskArchive";
import { TaskBadgeChips } from "../../tasks/useTaskBadges";
import { useChatProductLease } from "../ChatProvider";
import { useTaskParticipantFeeds } from "../thread/activity/useActivityFocus";
import { useWorkerSteps } from "../thread/activity/useWorkerSteps";
import {
  renderInlineTaskLink,
  taskSummary,
  useInlineTaskLinkAdapter,
} from "../thread/inline/MessageInlineElements";
import { ChatTaskCardsContext, type ChatTaskCards } from "./chatTaskCards";
import { useTaskLabelsCatalogShared } from "./labels/useTaskLabelsCatalog";

const noSubscription = () => () => undefined;

/**
 * The Task card under a message that created one Task (an agent's message, in
 * addition to the Task's inline chip, or a person's Quick Chat). The card is
 * the Tasks board's own card, so a Task reads the same in the chat as in
 * Tasks. A message that names several new Tasks keeps its inline chips only
 * (chatTaskCards.ts). Once the person has written twice since, a finished or
 * cancelled Task's card shrinks to its status and title on one line, so the
 * chat's history does not stack full cards of work that is over.
 */
export const MessageTaskCards = memo(function MessageTaskCards({
  groupId,
  message,
  workspaceId,
}: {
  groupId: string;
  message: ChatMessage;
  workspaceId: string;
}) {
  const cards = useContext(ChatTaskCardsContext);
  const id = useSyncExternalStore(cards?.subscribe ?? noSubscription, () =>
    cards?.taskOf(message.messageId)
  );
  const task = useMemo(() => {
    if (!id) return undefined;
    for (const part of message.parts ?? []) {
      if (part.kind === "inline-task" && part.task.conversationId === id)
        return part.task;
    }
    return undefined;
  }, [id, message.parts]);
  if (!cards || !task) return null;
  return (
    <div className="comma-chat-task-cards" data-testid="chat-task-cards">
      <MessageTaskCard
        cards={cards}
        groupId={groupId}
        messageId={message.messageId}
        task={task}
        workspaceId={workspaceId}
      />
    </div>
  );
});

function MessageTaskCard({
  cards,
  groupId,
  messageId,
  task,
  workspaceId,
}: {
  cards: ChatTaskCards;
  groupId: string;
  messageId: string;
  task: ChatInlineTask;
  workspaceId: string;
}) {
  const messages = useCommaMessages();
  const locale = useCommaLocale();
  const adapter = useInlineTaskLinkAdapter();
  const { conversationId, groupId: taskGroupId } = resolveTaskRef(
    { ...task, conversationId: task.conversationId! },
    groupId
  );
  const canonical = useTaskSummary(taskGroupId, conversationId);
  const projected = useProductInboxItem(taskGroupId, conversationId);
  const archiveAction = useArchiveAction(taskGroupId, conversationId);
  const { catalog } = useTaskLabelsCatalogShared(groupId);
  const loop = canonical?.loop ?? projected?.loop;
  // The live list and the canonical record outrank the message's snapshot,
  // as on the Task's inline chip.
  const summary = {
    ...taskSummary(task, undefined, projected),
    ...(canonical
      ? {
          statusBucket: taskStatusBucket(canonical.status, {
            loopState: loop?.state,
          }),
          title: canonical.title,
        }
      : {}),
  };
  const title = summary.title || messages.chat_ref_task();
  const running =
    summary.statusBucket === "in_progress" || summary.statusBucket === "loops";
  useEffect(
    () => (running ? cards.holdRunning(conversationId) : undefined),
    [cards, conversationId, running]
  );
  const follows = useSyncExternalStore(cards.subscribe, () =>
    cards.follows(conversationId)
  );
  const settled = useSyncExternalStore(cards.subscribe, () =>
    cards.isSettled(messageId)
  );
  const [step, setStep] = useState<string>();

  if (summary.statusBucket === "archived") return null;
  const labels = (canonical?.labels ?? []).flatMap(
    (id) => catalog?.labels.find((label) => label.id === id) ?? []
  );
  const origin = taskOriginKey(canonical?.origin);
  const runsOn =
    canonical?.runs_on?.kind === "stillfail"
      ? {
          kind: "stillfail" as const,
          ...(canonical.runs_on.device_id
            ? { deviceId: canonical.runs_on.device_id }
            : {}),
          ...(canonical.runs_on.workspace
            ? { workspace: canonical.runs_on.workspace }
            : {}),
        }
      : undefined;
  const loopStop = taskLoopStop(summary.statusBucket, loop, messages);
  const loopStanding = taskLoopStanding(summary.statusBucket, loop, messages, locale);
  const link = renderInlineTaskLink(adapter, {
    // Named like every Task card: by its Task, apart from the inline chip's
    // "Open task" link to the same Task.
    ariaLabel: title,
    conversationId,
    groupId: taskGroupId,
    title,
    workspaceId,
  });
  const interactive = link.type !== "span";
  const compact =
    settled &&
    (summary.statusBucket === "done" || summary.statusBucket === "cancelled");
  return (
    <TaskArchiveMenu action={archiveAction} overlay="task-card">
      {cloneElement(
        link as ReactElement<{ className?: string }>,
        {
          className: cx("comma-chat-task-card", link.props.className),
          "data-compact": compact ? "true" : undefined,
          "data-testid": `chat-task-card-${conversationId}`,
          children: compact ? (
            <TaskCard
              icon={taskStatusIcon(summary.statusBucket)}
              interactive={interactive}
              title={title}
              titleClassName="line-clamp-1"
              titleIdentity={summary.title ? conversationId : undefined}
            />
          ) : (
            <>
              {follows ? (
                <TaskWorkerStep
                  conversationId={conversationId}
                  groupId={taskGroupId}
                  onStep={setStep}
                />
              ) : null}
              <TaskSummaryCard
                badges={
                  labels.length > 0 || origin || loop || runsOn ? (
                    <TaskBadgeChips
                      labels={labels}
                      loop={loop}
                      origin={origin}
                      runsOn={runsOn}
                    />
                  ) : undefined
                }
                interactive={interactive}
                progress={follows ? step : undefined}
                task={{ ...summary, loopStop, loopStanding, title }}
                titleClassName="line-clamp-2"
                // The placeholder giving way to the first title is no rename.
                titleIdentity={summary.title ? conversationId : undefined}
              />
            </>
          ),
        } as Partial<{ className: string }>
      )}
    </TaskArchiveMenu>
  );
}

/** Reads a followed Task's Worker and reports its latest step in reader words. */
function TaskWorkerStep({
  conversationId,
  groupId,
  onStep,
}: {
  conversationId: string;
  groupId: string;
  onStep: (words: string | undefined) => void;
}) {
  const productLease = useChatProductLease();
  const ids = useMemo(() => [conversationId], [conversationId]);
  const worker = useTaskParticipantFeeds(groupId, ids).get(conversationId);
  if (!worker || !productLease) return null;
  return (
    <WorkerStepReader
      conversationId={conversationId}
      groupId={groupId}
      onStep={onStep}
      participantId={worker.participantId}
    />
  );
}

function WorkerStepReader({
  conversationId,
  groupId,
  onStep,
  participantId,
}: {
  conversationId: string;
  groupId: string;
  onStep: (words: string | undefined) => void;
  participantId: string;
}) {
  const history = useMemo(
    () => ({ conversationId, groupId, participantId }),
    [conversationId, groupId, participantId]
  );
  const words = useWorkerSteps(history).shown?.words;
  useEffect(() => onStep(words), [onStep, words]);
  // A Worker that goes, or a card that stops following it, leaves no step
  // behind: the card falls back to the status words.
  useEffect(() => () => onStep(undefined), [onStep]);
  return null;
}
