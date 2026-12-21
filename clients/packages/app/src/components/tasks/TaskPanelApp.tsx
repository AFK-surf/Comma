import { taskStatusBucketLabel } from "@comma/i18n";
import { useCommaLocale, useCommaMessages } from "@comma/i18n/react";
import {
  Button,
  SegmentedIndicator,
  useSegmentedIndicator,
} from "@comma/ui/components/Button";
import { ChevronLeftSmallIcon } from "@comma/ui/components/icons";
import { CommaLogoAnimation } from "@comma/ui/components/comma-mascot";
import { LoadingIndicator } from "@comma/ui/components/LoadingIndicator";
import {
  normalizeTaskStatus,
  taskProgressLabel,
  taskStatusBucket,
  taskStatusIcon,
  taskUpdatedAtLabel,
  type TaskStatusBucket,
  type TaskSummaryViewModel,
} from "@comma/ui/components/task-workspace";
import { ScrollArea } from "@comma/ui/components/scroll-area";
import { taskRun, type ChatWorkerSession } from "@comma/core/chat";
import { useCall, useTopic, type GroupTask } from "@comma/core-client";
import { lazy, Suspense, useCallback, useEffect, useMemo, useState } from "react";
import { CommaAuthGate, useCommaAuth } from "../AuthGate";
import { CommaAppearanceProvider } from "../commaAppearance";
import { ShellIconButton } from "../ShellIconButton";
import { TaskDetailsPanel } from "../chat/tasks/TaskDetailsPanel";
import { taskLoopStanding, taskLoopStop } from "./taskLoopLabels";
import { panelTabButton } from "../panelTabButton";
import { MiniAppPanel } from "../apps/MiniAppPanel";

const TaskPanelReport = lazy(() =>
  import("./TaskPanelReport")
    .then((module) => ({ default: module.TaskPanelReport }))
    .catch(() => ({ default: TaskPanelReportUnavailable }))
);

function TaskPanelReportUnavailable() {
  const messages = useCommaMessages();
  return (
    <p className="text-sm text-tertiary" role="alert">
      {messages.task_panel_messages_unavailable()}
    </p>
  );
}

type TaskPanelTarget = {
  groupId: string;
  conversationId?: string | undefined;
  workspaceId?: string | undefined;
  /** An app of `workspaceId` to run instead of the Task view (a Telegram app button). */
  appId?: string | undefined;
};

type PanelScreen = "tasks" | "details";
const TASK_STATUSES: readonly (TaskStatusBucket | "all")[] = [
  "all",
  "in_progress",
  "needs_review",
  "done",
  "cancelled",
  "loops",
];

/** The same Task in the full Comma Web app, served from the panel's origin. */
function commaWebTaskUrl(workspaceId: string, groupId: string, conversationId: string) {
  const path = [workspaceId, groupId, conversationId].map(encodeURIComponent).join("/");
  return new URL(`/#/tasks/${path}`, window.location.origin).href;
}

/** The chat client's own back control, such as Telegram's `BackButton`. */
export type TaskPanelHostBackButton = {
  show: () => void;
  hide: () => void;
  onClick: (callback: () => void) => void;
  offClick: (callback: () => void) => void;
};

/** Chrome that the hosting chat client supplies around the panel. */
export type TaskPanelHost = {
  colorScheme?: "light" | "dark" | undefined;
  backButton?: TaskPanelHostBackButton | undefined;
  /** Device haptics, such as Telegram's `HapticFeedback.selectionChanged`. */
  selectionChanged?: (() => void) | undefined;
  /** Returns to the chat, such as Telegram's `close`, where Task actions live. */
  close?: (() => void) | undefined;
  /**
   * Set when the chat signed the reader in. Its session renews only through a
   * new launch, so an ended session offers to reopen before a Comma sign-in.
   */
  reopen?: (() => void) | undefined;
};

/** A read-only Comma Task view for an external chat's browser. */
export function TaskPanelApp({
  host,
  target,
}: {
  host?: TaskPanelHost | undefined;
  target: TaskPanelTarget;
}) {
  const [commaSignIn, setCommaSignIn] = useState(false);
  const reopen = host?.reopen;
  return (
    <CommaAppearanceProvider colorScheme={host?.colorScheme}>
      <CommaAuthGate
        signedOutFallback={
          reopen && !commaSignIn ? (
            <TaskPanelReopen onReopen={reopen} onSignIn={() => setCommaSignIn(true)} />
          ) : undefined
        }
      >
        <AuthenticatedTaskPanel host={host} target={target} />
      </CommaAuthGate>
    </CommaAppearanceProvider>
  );
}

/** An ended chat-launched session: reopening from the chat signs in again. */
function TaskPanelReopen({
  onReopen,
  onSignIn,
}: {
  onReopen: () => void;
  onSignIn: () => void;
}) {
  const messages = useCommaMessages();
  return (
    <main className="comma-embedded-task-panel bg-main-panel-bg text-primary">
      <div className="comma-embedded-task-panel-content flex flex-1 flex-col justify-center gap-xl">
        <h1 className="text-xl font-semibold text-balance">
          {messages.task_panel_reopen_title()}
        </h1>
        <p className="text-sm text-tertiary text-pretty">
          {messages.task_panel_reopen_body()}
        </p>
        <Button className="w-full" hierarchy="primary" onPress={onReopen} size="normal">
          {messages.task_panel_reopen_action()}
        </Button>
        <button
          className="comma-embedded-task-open-in-comma"
          onClick={onSignIn}
          type="button"
        >
          {messages.task_panel_sign_in_with_comma()}
        </button>
      </div>
    </main>
  );
}

function AuthenticatedTaskPanel({
  host,
  target,
}: {
  host: TaskPanelHost | undefined;
  target: TaskPanelTarget;
}) {
  const { productLease } = useCommaAuth();

  if (target.appId && target.workspaceId)
    return (
      <MiniAppPanel
        appId={target.appId}
        key={JSON.stringify(productLease)}
        workspaceId={target.workspaceId}
      />
    );
  // An account switch must discard the prior account's Task data immediately.
  return (
    <TaskPanelReader
      host={host}
      key={JSON.stringify([productLease, target])}
      target={target}
    />
  );
}

const SCREEN_DEPTH: Record<PanelScreen, number> = {
  tasks: 0,
  details: 1,
};

function TaskPanelReader({
  host,
  target,
}: {
  host: TaskPanelHost | undefined;
  target: TaskPanelTarget;
}) {
  const messages = useCommaMessages();
  const backButton = host?.backButton;
  // The direction drives a push or pop transition; the first screen does not animate.
  const [navigation, setNavigation] = useState<{
    screen: PanelScreen;
    direction: "none" | "forward" | "back";
  }>({ screen: target.conversationId ? "details" : "tasks", direction: "none" });
  const { screen } = navigation;
  const setScreen = useCallback((next: PanelScreen) => {
    setNavigation((current) =>
      current.screen === next
        ? current
        : {
            screen: next,
            direction:
              SCREEN_DEPTH[next] > SCREEN_DEPTH[current.screen] ? "forward" : "back",
          }
    );
  }, []);
  // The list stays mounted once shown so returning to it keeps its page and scroll.
  const [listShown, setListShown] = useState(screen === "tasks");
  if (screen === "tasks" && !listShown) setListShown(true);
  const [conversationId, setConversationId] = useState(target.conversationId);
  // Each opening and each refresh reads the Task again.
  const [revision, setRevision] = useState(0);
  const { groupId } = target;
  const { value: shown } = useTopic(
    screen === "details" && groupId && conversationId
      ? {
          topic: "groupTask",
          group: groupId,
          conversation: conversationId,
          read: String(revision),
        }
      : null,
    { lingerMs: 0 }
  );
  const previewStatus =
    shown?.status === "ready"
      ? "ready"
      : shown?.status === "failed"
        ? "unavailable"
        : "loading";
  const conversation = shown?.status === "ready" ? shown.preview : undefined;
  const workerSessions: readonly ChatWorkerSession[] | undefined = useMemo(
    () =>
      conversation?.worker_sessions?.map((session) => {
        const rawDetail = session.issue_detail;
        const issueDetail = rawDetail
          ? {
              ...(rawDetail.source ? { source: rawDetail.source } : {}),
              ...(rawDetail.profile_id ? { profileId: rawDetail.profile_id } : {}),
              ...(rawDetail.profile_name
                ? { profileName: rawDetail.profile_name }
                : {}),
              ...(rawDetail.reset_at !== undefined && rawDetail.reset_at > 0
                ? { resetAt: rawDetail.reset_at }
                : {}),
              ...(rawDetail.credits === true ? { credits: true as const } : {}),
              ...(rawDetail.trigger === "background" ||
              rawDetail.trigger === "voice_call"
                ? { trigger: rawDetail.trigger }
                : {}),
            }
          : undefined;
        return {
          participantId: session.participant_id,
          ...(session.actor_id ? { actorId: session.actor_id } : {}),
          slot: session.slot,
          label: session.label,
          ...(session.model ? { model: session.model } : {}),
          ...(session.runtime ? { runtime: session.runtime } : {}),
          isPrimary: session.is_primary,
          subscribed: session.subscribed,
          state: session.state,
          status: session.status ?? "",
          ...(session.updated_at !== undefined
            ? { updatedAt: session.updated_at }
            : {}),
          ...(session.issue ? { issue: session.issue } : {}),
          ...(issueDetail && Object.keys(issueDetail).length > 0
            ? { issueDetail }
            : {}),
        };
      }),
    [conversation?.worker_sessions]
  );
  // The panel's session reads only the Group, so a Loop Task's Loop comes with the preview.
  const taskLoop = shown?.status === "ready" ? shown.loop : undefined;

  function openTask(id: string) {
    setConversationId(id);
    setRevision((current) => current + 1);
    setScreen("details");
  }

  const back = useCallback(() => {
    setNavigation({ screen: "tasks", direction: "back" });
  }, []);

  useEffect(() => {
    if (!backButton) return;
    if (screen === "tasks") {
      backButton.hide();
      return;
    }
    backButton.onClick(back);
    backButton.show();
    return () => backButton.offClick(back);
  }, [back, backButton, screen]);

  useEffect(() => () => backButton?.hide(), [backButton]);

  const title =
    screen === "tasks" ? messages.tasks_title() : messages.task_panel_region();
  const canRefresh = screen === "details" && previewStatus !== "loading";

  return (
    <main className="comma-embedded-task-panel bg-main-panel-bg text-primary">
      <header className="comma-embedded-task-panel-header">
        <div className="comma-embedded-task-panel-bar">
          {screen === "tasks" || backButton ? (
            <span className="comma-embedded-task-panel-title">
              <CommaLogoAnimation
                aria-hidden="true"
                className="comma-embedded-task-panel-logo"
                paused
                size={16}
              />
              {title}
            </span>
          ) : (
            <Button
              className="comma-embedded-task-back"
              hierarchy="tertiary-gray"
              iconLeading={<ChevronLeftSmallIcon />}
              onPress={back}
              size="medium"
            >
              {messages.tasks_all()}
            </Button>
          )}
          {canRefresh ? (
            <ShellIconButton
              icon="reload"
              label={messages.common_refresh()}
              onClick={() => setRevision((current) => current + 1)}
            />
          ) : null}
        </div>
      </header>
      <div className="comma-embedded-task-panel-stage">
        {listShown ? (
          <div
            className="comma-embedded-task-screen"
            data-direction={screen === "tasks" ? navigation.direction : undefined}
            data-inactive={screen === "tasks" ? undefined : ""}
            // Hidden without `display: none`, so the list keeps its scroll position.
            inert={screen !== "tasks"}
          >
            <TaskPanelList
              groupId={groupId}
              onFilterChange={host?.selectionChanged}
              onOpenTask={openTask}
            />
          </div>
        ) : null}
        {screen === "tasks" ? null : (
          <div
            className="comma-embedded-task-screen"
            data-direction={navigation.direction}
            key={screen}
          >
            <ScrollArea className="min-h-0 flex-1" edgeEffect="none">
              <div className="comma-embedded-task-panel-content">
                {conversation && previewStatus === "ready" ? (
                  <>
                    <h1 className="break-words text-xl font-semibold text-balance">
                      {conversation.title}
                    </h1>
                    {target.workspaceId ? (
                      <div className="comma-embedded-task-report">
                        <Suspense
                          fallback={
                            <LoadingIndicator label={messages.common_loading()} />
                          }
                        >
                          <TaskPanelReport
                            conversation={conversation}
                            loop={taskLoop}
                            workerSessions={workerSessions}
                            workspaceId={target.workspaceId}
                          />
                        </Suspense>
                      </div>
                    ) : null}
                    <TaskDetailsPanel
                      conversation={conversation}
                      groupId={conversation.group_id}
                      layout="embedded"
                      loop={taskLoop}
                      open
                      run={taskRun(conversation.run)}
                      workerSessions={workerSessions}
                    />
                  </>
                ) : previewStatus === "loading" && groupId && conversationId ? (
                  <output className="flex items-center gap-md text-sm text-tertiary">
                    <LoadingIndicator label={messages.common_loading()} />
                  </output>
                ) : (
                  <div className="flex flex-col items-start gap-xl" role="alert">
                    <p className="text-sm text-tertiary">
                      {messages.chat_ref_task_unavailable()}
                    </p>
                    <Button
                      hierarchy="secondary-gray"
                      onPress={() => setRevision((current) => current + 1)}
                      size="medium"
                    >
                      {messages.common_retry()}
                    </Button>
                  </div>
                )}
              </div>
            </ScrollArea>
            {conversation && previewStatus === "ready" ? (
              <footer className="comma-embedded-task-panel-footer">
                <div className="comma-embedded-task-panel-bar comma-embedded-task-panel-actions">
                  {host?.close ? (
                    <Button
                      className="w-full"
                      hierarchy="primary"
                      onPress={host.close}
                      size="normal"
                    >
                      {messages.task_panel_back_to_telegram()}
                    </Button>
                  ) : null}
                  {target.workspaceId ? (
                    <a
                      className="comma-embedded-task-open-in-comma"
                      href={commaWebTaskUrl(
                        target.workspaceId,
                        groupId,
                        conversation.id
                      )}
                      rel="noopener"
                      target="_blank"
                    >
                      {messages.task_panel_open_in_comma_web()}
                    </a>
                  ) : null}
                </div>
              </footer>
            ) : null}
          </div>
        )}
      </div>
    </main>
  );
}

function TaskPanelList({
  groupId,
  onFilterChange,
  onOpenTask,
}: {
  groupId: string;
  onFilterChange: (() => void) | undefined;
  onOpenTask: (id: string) => void;
}) {
  const messages = useCommaMessages();
  const locale = useCommaLocale();
  const call = useCall();
  const [filter, setFilter] = useState<TaskStatusBucket | "all">("all");
  const [revision, setRevision] = useState(0);
  const read = String(revision);
  const { value } = useTopic(
    { topic: "groupTasks", group: groupId, read },
    { lingerMs: 0 }
  );
  const state = value ?? { status: "loading" as const };
  const loadingMore = state.status === "ready" && state.more === "loading";
  const moreError = state.status === "ready" && state.more === "failed";

  function loadMore() {
    void call("groupTasks.more", { group: groupId, read }).catch(() => undefined);
  }

  const tasks = state.status === "ready" ? state.tasks : [];
  const visibleTasks = tasks.filter(
    (task) =>
      filter === "all" ||
      taskStatusBucket(task.status, { loopState: task.loop?.state }) === filter
  );

  return (
    <>
      {state.status === "ready" ? (
        <ScrollArea
          className="comma-embedded-task-filter-bar"
          edgeEffect="mask"
          orientation="horizontal"
          scrollbarVisibility="scrollbar-hover"
        >
          <TaskPanelFilterTabs
            filter={filter}
            label={messages.tasks_filter_status()}
            locale={locale}
            onSelect={(bucket) => {
              if (filter === bucket) return;
              setFilter(bucket);
              onFilterChange?.();
            }}
            allLabel={messages.tasks_all()}
          />
        </ScrollArea>
      ) : null}
      <ScrollArea className="min-h-0 flex-1" edgeEffect="none">
        <div
          className="comma-embedded-task-panel-content"
          data-below-filters={state.status === "ready" ? "" : undefined}
        >
          {state.status === "ready" ? (
            <>
              <ul className="comma-embedded-task-list">
                {visibleTasks.map((task) => (
                  <li key={task.id}>
                    <TaskPanelRow
                      onOpen={() => onOpenTask(task.id)}
                      status={task.status}
                      task={taskSummary(task, messages, locale)}
                    />
                  </li>
                ))}
              </ul>
              {visibleTasks.length === 0 ? (
                <p className="py-3xl text-sm text-tertiary">
                  {tasks.length === 0
                    ? messages.tasks_empty()
                    : messages.tasks_filter_no_matches()}
                </p>
              ) : null}
              {state.more === "none" ? null : (
                <div className="mt-3xl flex flex-col items-stretch gap-md">
                  {moreError ? (
                    <p className="text-sm text-tertiary" role="alert">
                      {messages.tasks_load_failed()}
                    </p>
                  ) : null}
                  <Button
                    hierarchy="tertiary-gray"
                    isDisabled={loadingMore}
                    onPress={loadMore}
                    size="normal"
                  >
                    {loadingMore
                      ? messages.common_loading_more()
                      : messages.common_load_more()}
                  </Button>
                </div>
              )}
            </>
          ) : state.status === "loading" ? (
            <output
              aria-label={messages.common_loading()}
              className="comma-embedded-task-loading"
            >
              <CommaLogoAnimation aria-hidden="true" size={40} />
            </output>
          ) : (
            <div className="flex flex-col items-start gap-xl" role="alert">
              <p className="text-sm text-tertiary">{messages.tasks_unavailable()}</p>
              <Button
                hierarchy="secondary-gray"
                onPress={() => setRevision((current) => current + 1)}
                size="medium"
              >
                {messages.common_retry()}
              </Button>
            </div>
          )}
        </div>
      </ScrollArea>
    </>
  );
}

function taskSummary(
  task: GroupTask,
  messages: ReturnType<typeof useCommaMessages>,
  locale: ReturnType<typeof useCommaLocale>
): TaskSummaryViewModel {
  const statusBucket = taskStatusBucket(task.status, { loopState: task.loop?.state });
  const loopStop = taskLoopStop(statusBucket, task.loop, messages);
  const loopStanding = taskLoopStanding(statusBucket, task.loop, messages, locale);
  return {
    id: task.id,
    title: task.title,
    statusBucket,
    ...(loopStop ? { loopStop } : {}),
    ...(loopStanding ? { loopStanding } : {}),
    updatedAt: task.updatedAt,
    activityStatus: task.activityStatus,
  };
}

/**
 * One Task as a flat, full-bleed list row, the way a chat client lists its own
 * items. The board's floating card belongs to the kanban, not an embedded sheet.
 */
function TaskPanelRow({
  onOpen,
  status,
  task,
}: {
  onOpen: () => void;
  status: string;
  task: TaskSummaryViewModel;
}) {
  const locale = useCommaLocale();
  // A Loop that stopped or stands between runs says so without the running shimmer.
  const loopText = task.loopStop?.text ?? task.loopStanding?.text;
  const progress = loopText ?? taskProgressLabel(task, locale);
  return (
    <button
      aria-label={task.title}
      className="comma-embedded-task-row"
      // A cancelled Task stopped on purpose; only a failed one reads as an error.
      data-quiet-status={
        ["cancelled", "canceled"].includes(normalizeTaskStatus(status)) ? "" : undefined
      }
      onClick={onOpen}
      type="button"
    >
      <span aria-hidden className="comma-embedded-task-row-icon">
        {taskStatusIcon(task.statusBucket, {
          loopStop: task.loopStop,
          loopStanding: task.loopStanding,
        })}
      </span>
      <span className="comma-embedded-task-row-body">
        <span className="comma-embedded-task-row-title">{task.title}</span>
        {progress ? (
          <span
            className={
              loopText
                ? "comma-embedded-task-row-meta"
                : "comma-embedded-task-row-meta comma-shiny-text"
            }
          >
            {progress}
          </span>
        ) : null}
        <span className="comma-embedded-task-row-meta">
          {taskUpdatedAtLabel(task.updatedAt, locale)}
        </span>
      </span>
    </button>
  );
}

function TaskPanelFilterTabs({
  allLabel,
  filter,
  label,
  locale,
  onSelect,
}: {
  allLabel: string;
  filter: TaskStatusBucket | "all";
  label: string;
  locale: ReturnType<typeof useCommaLocale>;
  onSelect: (bucket: TaskStatusBucket | "all") => void;
}) {
  const { containerRef, indicatorRef, ready } =
    useSegmentedIndicator<HTMLFieldSetElement>(filter);

  return (
    <fieldset
      aria-label={label}
      className="comma-segmented-track comma-embedded-task-filters"
      data-segmented-ready={ready ? "true" : undefined}
      ref={containerRef}
    >
      <SegmentedIndicator
        className="rounded-md bg-brand-primary"
        indicatorRef={indicatorRef}
      />
      {TASK_STATUSES.map((bucket) => (
        <button
          aria-pressed={filter === bucket}
          className={panelTabButton(filter === bucket, ready)}
          key={bucket}
          onClick={() => onSelect(bucket)}
          type="button"
        >
          {bucket === "all" ? allLabel : taskStatusBucketLabel(bucket, locale)}
        </button>
      ))}
    </fieldset>
  );
}
