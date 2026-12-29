import type { CommaConversationPreview } from "@comma/core/api-schemas";
import {
  resolveTaskRef,
  type ChatMessage,
  type ChatTaskRun,
  type PresentedChatTask,
} from "@comma/core/chat";
import {
  useTopic,
  type ProductInboxItem,
  type TaskModelSummary,
  type TaskSummary,
} from "@comma/core-client";
import { useCommaLocale, useCommaMessages } from "@comma/i18n/react";
import { HoverCard } from "@comma/ui/components/hover-card";
import { MiniAppBuildingCard } from "@comma/ui/components/mini-apps";
import { MiniAppMessageCard, MiniAppTaskContext } from "../../apps/MiniAppMessageCard";
import { useReportWidgetPresence } from "../dynamic-ui/widgetPresence";
import {
  TaskCompactList,
  TaskCompactListRow,
  TaskSummaryCard,
  taskStatusBucket,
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
import { AvatarStack } from "../../people/AvatarStack";
import { usePeopleFaces } from "../../people/usePersonName";
import { RequestPersonAvatar } from "../../tasks/RequestPersonAvatar";
import { taskLoopStanding, taskLoopStop } from "../../tasks/taskLoopLabels";
import { taskOriginKey } from "../../tasks/taskOrigin";
import { useArchiveAction, useTaskSummary } from "../../tasks/useTaskArchive";
import { TaskBadgeChips } from "../../tasks/useTaskBadges";
import { UserAvatar } from "../../UserAvatar";
import { useChatProductLease } from "../ChatProvider";
import { useTaskParticipantFeeds } from "../thread/activity/useActivityFocus";
import { useWorkerSteps } from "../thread/activity/useWorkerSteps";
import { WorkerModelMark } from "../thread/activity/WorkerModelMark";
import {
  renderInlineTaskLink,
  taskSummary,
  useInlineTaskLinkAdapter,
} from "../thread/inline/MessageInlineElements";
import { ThreadUserAvatarContext } from "../thread/threadContexts";
import { ChatTaskCardsContext, type ChatTaskCards } from "./chatTaskCards";
import { useTaskLabelsCatalogShared } from "./labels/useTaskLabelsCatalog";
import { taskRunModel } from "./taskRunLabel";
import { workerSessionVendor } from "./WorkerSessionsRoster";

const noSubscription = () => () => undefined;
const EMPTY_PEOPLE: readonly string[] = [];

/**
 * The Task cards or compact Task list under a message that outputs Tasks.
 * - 1 or 2 Tasks render as full `TaskSummaryCard`s (with live Worker steps for
 *   the most recently announced running Tasks).
 * - More than 2 Tasks (3+) render inside a single bordered `TaskCompactList`
 *   with model mark/name, user avatar, and hover preview cards so multi-task
 *   creation and Task listings read cleanly without flooding the transcript.
 */
export const MessageTaskCards = memo(function MessageTaskCards({
  groupId,
  live = false,
  message,
  workspaceId,
}: {
  groupId: string;
  live?: boolean | undefined;
  message: ChatMessage;
  workspaceId: string;
}) {
  const cards = useContext(ChatTaskCardsContext);
  const presentation = useSyncExternalStore(cards?.subscribe ?? noSubscription, () =>
    cards?.presentationOf(message.messageId)
  );
  const existingMiniAppIds = useMemo(() => {
    const ids = new Set<string>();
    for (const part of message.parts ?? []) {
      if (part.kind === "mini-app") ids.add(part.appId);
    }
    return ids;
  }, [message.parts]);

  if (!cards || !presentation || presentation.tasks.length === 0) return null;

  if (presentation.mode === "list") {
    return (
      <div
        className="comma-chat-task-cards comma-chat-task-cards--list"
        data-count={presentation.tasks.length}
        data-mode="list"
        data-testid="chat-task-cards"
      >
        <TaskCompactList data-testid="chat-task-list">
          {presentation.tasks.map((task) => (
            <MessageTaskListRow
              groupId={groupId}
              key={task.conversationId}
              live={live}
              task={task}
              workspaceId={workspaceId}
            />
          ))}
        </TaskCompactList>
      </div>
    );
  }

  return (
    <>
      <div
        className={cx(
          "comma-chat-task-cards",
          presentation.tasks.length === 2 && "comma-chat-task-cards--pair"
        )}
        data-count={presentation.tasks.length}
        data-mode="cards"
        data-testid="chat-task-cards"
      >
        {presentation.tasks.map((task) => (
          <MessageTaskCard
            cards={cards}
            groupId={groupId}
            key={task.conversationId}
            task={task}
            workspaceId={workspaceId}
          />
        ))}
      </div>
      {presentation.tasks.map((task) => (
        <MessageTaskMiniAppSlot
          cards={cards}
          existingMiniAppIds={existingMiniAppIds}
          groupId={groupId}
          key={`mini-app-${task.conversationId}`}
          live={live}
          messageId={message.messageId}
          task={task}
          workspaceId={workspaceId}
        />
      ))}
    </>
  );
});

function usePresentedTaskViewModel(
  groupId: string,
  task: PresentedChatTask,
  workspaceId: string,
  preview?: CommaConversationPreview | undefined
) {
  const messages = useCommaMessages();
  const locale = useCommaLocale();
  const adapter = useInlineTaskLinkAdapter();
  const { conversationId, groupId: taskGroupId } = resolveTaskRef(
    { conversationId: task.conversationId, groupId: task.groupId },
    groupId
  );
  const canonical = useTaskSummary(taskGroupId, conversationId);
  const projected = useProductInboxItem(taskGroupId, conversationId);
  const archiveAction = useArchiveAction(taskGroupId, conversationId);
  const { catalog } = useTaskLabelsCatalogShared(groupId);
  const loop = canonical?.loop ?? projected?.loop;
  const currentPreview =
    preview !== undefined &&
    preview.id === conversationId &&
    (task.updatedAt === undefined || preview.updated_at >= task.updatedAt)
      ? preview
      : undefined;
  const latest =
    currentPreview && currentPreview.updated_at > (canonical?.updated_at ?? 0)
      ? currentPreview
      : canonical;
  // The live list and the canonical record outrank the message's snapshot,
  // as on the Task's inline chip.
  const summary = {
    ...taskSummary(
      {
        activityStatus: task.activityStatus,
        conversationId: task.conversationId,
        ...(task.groupId === undefined ? {} : { groupId: task.groupId }),
        status: task.status,
        ...(task.statusBucket === undefined ? {} : { statusBucket: task.statusBucket }),
        title: task.title,
        unavailable: false,
        updatedAt: task.updatedAt,
      },
      currentPreview,
      projected
    ),
    ...(latest
      ? {
          statusBucket: taskStatusBucket(latest.status, {
            loopState: loop?.state,
          }),
          title: latest.title,
          ...(latest.updated_at !== undefined ? { updatedAt: latest.updated_at } : {}),
        }
      : {}),
  };
  const title = summary.title || messages.chat_ref_task();
  const labels = (latest?.labels ?? []).flatMap(
    (id) => catalog?.labels.find((label) => label.id === id) ?? []
  );
  const origin = taskOriginKey(latest?.origin);
  const runsOn =
    latest?.runs_on?.kind === "stillfail"
      ? {
          kind: "stillfail" as const,
          ...(latest.runs_on.device_id ? { deviceId: latest.runs_on.device_id } : {}),
          ...(latest.runs_on.workspace ? { workspace: latest.runs_on.workspace } : {}),
        }
      : undefined;
  const loopStop = taskLoopStop(summary.statusBucket, loop, messages);
  const loopStanding = taskLoopStanding(summary.statusBucket, loop, messages, locale);
  const link = renderInlineTaskLink(adapter, {
    ariaLabel: title,
    conversationId,
    groupId: taskGroupId,
    title,
    workspaceId,
  });
  const interactive = link.type !== "span";
  const badges =
    labels.length > 0 || origin || loop || runsOn ? (
      <TaskBadgeChips labels={labels} loop={loop} origin={origin} runsOn={runsOn} />
    ) : undefined;

  const miniAppId =
    canonical?.mini_app?.app_id ??
    projected?.miniApp?.appId ??
    preview?.mini_app?.app_id;
  const miniApp = miniAppId
    ? {
        appId: miniAppId,
        name:
          canonical?.mini_app?.name ??
          projected?.miniApp?.name ??
          preview?.mini_app?.name,
        latestVersion:
          canonical?.mini_app?.latest_version ??
          projected?.miniApp?.latestVersion ??
          preview?.mini_app?.latest_version,
      }
    : undefined;

  const imageGeneration =
    canonical?.image_generation === true ||
    projected?.imageGeneration === true ||
    preview?.image_generation === true;

  return {
    adapter,
    archiveAction,
    badges,
    canonical,
    conversationId,
    imageGeneration,
    interactive,
    link,
    loopStanding,
    loopStop,
    miniApp,
    projected,
    summary,
    taskGroupId,
    title,
  };
}

function resolveTaskListModel(
  canonical: TaskSummary | undefined,
  projected: ProductInboxItem | undefined
): TaskModelSummary | undefined {
  if (canonical?.model) return canonical.model;
  if (projected?.model) return projected.model;
  if (projected?.host?.model || projected?.host?.runtime) {
    return {
      kind: "runtime",
      ...(projected.host.runtime ? { provider: projected.host.runtime } : {}),
      ...(projected.host.model ? { name: projected.host.model } : {}),
    };
  }
  return undefined;
}

function toChatTaskRunModel(model: TaskModelSummary): ChatTaskRun["model"] {
  if (model.kind === "platform") return { kind: "platform" };
  if (model.kind === "catalog" && model.name) {
    return { kind: "catalog", name: model.name };
  }
  return {
    kind: "runtime",
    ...(model.provider ? { provider: model.provider } : {}),
    ...(model.name ? { name: model.name } : {}),
  };
}

function TaskListRowAvatar({
  canonical,
  projected,
}: {
  canonical: TaskSummary | undefined;
  projected: ProductInboxItem | undefined;
}) {
  const userAvatar = useContext(ThreadUserAvatarContext);
  const together =
    canonical?.together && canonical.together.length > 0
      ? canonical.together
      : projected?.together && projected.together.length > 0
        ? projected.together
        : undefined;
  const togetherCount = canonical?.together_count ?? projected?.togetherCount;
  const faces = usePeopleFaces(together ?? EMPTY_PEOPLE);

  if (together && faces.length > 0) {
    return (
      <span className="comma-chat-task-list-avatar" data-testid="chat-task-list-avatar">
        <AvatarStack
          max={3}
          people={faces}
          size="2xs"
          surface="card"
          total={togetherCount}
        />
      </span>
    );
  }

  const origin = canonical?.origin ?? projected?.origin;
  const requestedByName = canonical?.requested_by ?? projected?.requestedBy?.name;
  const requestedByAvatar =
    canonical?.requested_by_avatar ?? projected?.requestedBy?.avatar;
  if (origin === "task_request" && requestedByName) {
    return (
      <span className="comma-chat-task-list-avatar" data-testid="chat-task-list-avatar">
        <RequestPersonAvatar
          className="[&>img]:size-5! [&>span]:size-5! [&>span]:text-[9px]!"
          name={requestedByName}
          source={
            requestedByAvatar
              ? {
                  source: "sender-avatar",
                  workspace: requestedByAvatar.workspace,
                  request: requestedByAvatar.request,
                  revision: requestedByAvatar.revision,
                }
              : undefined
          }
        />
      </span>
    );
  }

  if (!userAvatar) return null;
  return (
    <span className="comma-chat-task-list-avatar" data-testid="chat-task-list-avatar">
      <UserAvatar
        {...(userAvatar.avatarUrl ? { avatarUrl: userAvatar.avatarUrl } : {})}
        displayName={userAvatar.displayName}
        email={userAvatar.email}
        size="compact"
      />
    </span>
  );
}

function MessageTaskCard({
  cards,
  groupId,
  task,
  workspaceId,
}: {
  cards: ChatTaskCards;
  groupId: string;
  task: PresentedChatTask;
  workspaceId: string;
}) {
  const {
    archiveAction,
    badges,
    conversationId,
    interactive,
    link,
    loopStanding,
    loopStop,
    summary,
    taskGroupId,
    title,
  } = usePresentedTaskViewModel(groupId, task, workspaceId);
  const running =
    summary.statusBucket === "in_progress" || summary.statusBucket === "loops";
  useEffect(
    () => (running ? cards.holdRunning(conversationId) : undefined),
    [cards, conversationId, running]
  );
  const follows = useSyncExternalStore(cards.subscribe, () =>
    cards.follows(conversationId)
  );
  const [step, setStep] = useState<string>();

  return (
    <TaskArchiveMenu action={archiveAction} overlay="task-card">
      {cloneElement(
        link as ReactElement<{ className?: string }>,
        {
          className: cx("comma-chat-task-card", link.props.className),
          "data-testid": `chat-task-card-${conversationId}`,
          children: (
            <>
              {follows ? (
                <TaskWorkerStep
                  conversationId={conversationId}
                  groupId={taskGroupId}
                  onStep={setStep}
                />
              ) : null}
              <TaskSummaryCard
                badges={badges}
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

/**
 * Renders the dedicated 384px Comma App card (building placeholder or upgraded
 * live launch card) outside `.comma-chat-task-cards` so it is never clamped to
 * the 292px task-card width or stretched inside the 2-column pair grid.
 */
function MessageTaskMiniAppSlot({
  cards,
  existingMiniAppIds,
  groupId,
  live,
  messageId,
  task,
  workspaceId,
}: {
  cards: ChatTaskCards;
  existingMiniAppIds: ReadonlySet<string>;
  groupId: string;
  live: boolean;
  messageId: string;
  task: PresentedChatTask;
  workspaceId: string;
}) {
  const {
    canonical,
    conversationId,
    link,
    miniApp,
    projected,
    summary,
    taskGroupId,
    title,
  } = usePresentedTaskViewModel(groupId, task, workspaceId);
  const follows = useSyncExternalStore(cards.subscribe, () =>
    cards.follows(conversationId)
  );
  const [step, setStep] = useState<string>();
  const miniAppUnshown =
    miniApp !== undefined && !existingMiniAppIds.has(miniApp.appId);
  const deployedVersion =
    miniAppUnshown && miniApp.latestVersion !== undefined && miniApp.latestVersion > 0
      ? miniApp.latestVersion
      : undefined;
  const showMiniAppPlaceholder =
    miniAppUnshown &&
    deployedVersion === undefined &&
    summary.statusBucket === "in_progress";
  const miniAppName = miniApp?.name || title;
  const isCollaboration =
    (canonical?.together?.length ?? projected?.together?.length ?? 0) > 0;
  const rawStatus = canonical?.status ?? projected?.status;
  const reviewVersion = canonical?.review_version ?? projected?.reviewVersion;
  const taskContextValue = useMemo(
    () => ({
      conversationId,
      status: rawStatus,
      reviewVersion:
        summary.statusBucket === "needs_review" ? reviewVersion : undefined,
      collaboration: isCollaboration
        ? { group: taskGroupId, task: conversationId }
        : undefined,
    }),
    [
      conversationId,
      isCollaboration,
      rawStatus,
      reviewVersion,
      summary.statusBucket,
      taskGroupId,
    ]
  );

  if (deployedVersion !== undefined && miniApp) {
    return (
      <div className="mt-md w-(--container-xs) max-w-full">
        <MiniAppTaskContext.Provider value={taskContextValue}>
          <MiniAppMessageCard
            groupId={taskGroupId}
            live={live}
            part={{
              kind: "mini-app",
              appId: miniApp.appId,
              appVersion: deployedVersion,
              name: miniAppName,
              summary: "",
              conversationId,
              messageId,
            }}
            workspaceId={workspaceId}
          />
        </MiniAppTaskContext.Provider>
      </div>
    );
  }

  if (!showMiniAppPlaceholder) return null;

  return (
    <MiniAppBuildingSlot
      conversationId={conversationId}
      follows={follows}
      groupId={taskGroupId}
      link={link}
      name={miniAppName}
      onStep={setStep}
      step={step}
    />
  );
}

function MiniAppBuildingSlot({
  conversationId,
  follows,
  groupId,
  link,
  name,
  onStep,
  step,
}: {
  conversationId: string;
  follows: boolean;
  groupId: string;
  link: ReactElement<{ className?: string | undefined }>;
  name: string;
  onStep: (step: string | undefined) => void;
  step: string | undefined;
}) {
  useReportWidgetPresence();
  return (
    <div className="mt-md w-(--container-xs) max-w-full">
      {follows ? (
        <TaskWorkerStep
          conversationId={conversationId}
          groupId={groupId}
          onStep={onStep}
        />
      ) : null}
      {cloneElement(
        link as ReactElement<{ className?: string }>,
        {
          className: cx(
            "block w-full max-w-(--container-xs) text-left no-underline",
            link.props.className
          ),
          "data-testid": `chat-mini-app-placeholder-${conversationId}`,
          children: (
            <MiniAppBuildingCard name={name} status={follows ? step : undefined} />
          ),
        } as Partial<{ className: string }>
      )}
    </div>
  );
}

function MessageTaskListRow({
  groupId,
  live = false,
  task,
  workspaceId,
}: {
  groupId: string;
  live?: boolean | undefined;
  task: PresentedChatTask;
  workspaceId: string;
}) {
  const messages = useCommaMessages();
  const [asked, setAsked] = useState<{ conversationId: string; read: number }>();
  const [preview, setPreview] = useState<CommaConversationPreview>();
  const {
    adapter,
    archiveAction,
    badges,
    canonical,
    conversationId,
    interactive,
    link,
    loopStanding,
    loopStop,
    projected,
    summary,
    taskGroupId,
    title,
  } = usePresentedTaskViewModel(groupId, task, workspaceId, preview);
  const { value: answer } = useTopic(
    asked && asked.conversationId === conversationId && live
      ? {
          topic: "taskPreview",
          group: taskGroupId,
          conversation: asked.conversationId,
          read: String(asked.read),
        }
      : null
  );
  useEffect(() => {
    if (!asked || asked.conversationId !== conversationId) return;
    if (answer?.status === "ready") setPreview(answer.preview);
  }, [answer, asked, conversationId]);
  useEffect(() => {
    setAsked(undefined);
    setPreview(undefined);
  }, [conversationId]);

  const modelSummary = resolveTaskListModel(canonical, projected);
  const modelLabel = modelSummary
    ? taskRunModel(messages, toChatTaskRunModel(modelSummary))
    : undefined;
  const modelVendor = modelSummary
    ? modelSummary.kind === "platform"
      ? "comma"
      : (modelSummary.vendor ??
        workerSessionVendor(modelSummary.provider, modelSummary.name))
    : undefined;
  const modelNode = modelSummary ? (
    <span
      aria-label={modelLabel}
      className="comma-chat-task-list-model"
      data-testid="chat-task-list-model"
      title={modelLabel}
    >
      <WorkerModelMark
        className="comma-chat-task-list-model-mark"
        vendor={modelVendor}
      />
    </span>
  ) : undefined;

  const rowLink = cloneElement(
    link as ReactElement<{ className?: string }>,
    {
      className: cx("comma-chat-task-list-row-link", link.props.className),
      "data-testid": `chat-task-list-item-${conversationId}`,
      children: (
        <TaskCompactListRow
          avatar={<TaskListRowAvatar canonical={canonical} projected={projected} />}
          interactive={interactive}
          model={modelNode}
          task={{ ...summary, loopStop, loopStanding, title }}
          titleIdentity={summary.title ? conversationId : undefined}
        />
      ),
    } as Partial<{ className: string }>
  );

  const showHoverPreview = adapter.showHoverPreview !== false && interactive;
  const handleHoverOpenChange = (open: boolean) => {
    if (!open || !live) return;
    setAsked((current) => ({ conversationId, read: (current?.read ?? 0) + 1 }));
  };

  return (
    <li className="comma-chat-task-list-item">
      <TaskArchiveMenu action={archiveAction} overlay="context-menu">
        {showHoverPreview ? (
          <HoverCard
            boundaryRef={adapter.previewBoundaryRef}
            content={
              <TaskSummaryCard
                badges={badges}
                className="pointer-events-none border-0 bg-transparent inset-shadow-none shadow-none"
                task={{ ...summary, loopStop, loopStanding, title }}
              />
            }
            delay={150}
            onOpenChange={handleHoverOpenChange}
            placement="bottom start"
          >
            {rowLink}
          </HoverCard>
        ) : (
          rowLink
        )}
      </TaskArchiveMenu>
    </li>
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
