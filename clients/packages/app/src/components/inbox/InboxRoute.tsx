import { useCommaLocale, useCommaMessages } from "@comma/i18n/react";
import { cx } from "@comma/ui/components/utils";
import { Outlet, useNavigate, useParams } from "@tanstack/react-router";
import {
  useCallback,
  useEffect,
  useLayoutEffect,
  useRef,
  useState,
  type ReactNode,
} from "react";
import {
  productInboxErrorMessage,
  useProductInboxProjection,
} from "../../product-inbox";
import { useSelectWorkspace, useWorkspacePreference } from "../activeWorkspace";
import { useHomeSpacesEnabled } from "../homeSpacesFlag";
import { RouteSplit } from "../shell/RouteSplit";
import { TaskSequenceSourceProvider } from "../tasks/taskSequence";
import { useResetInboxLoopRuleOnWorkspaceChange } from "./filters/InboxFiltersState";
import { InboxState, InboxView, type InboxViewThreads } from "./InboxView";
import { InboxLaunchProvider, useInboxLaunch } from "./TaskRequestInbox";
import { useInboxSection } from "./threads/inboxSection";
import { useRouterThreadsEnabled } from "../router-threads/routerThreadHost";
import { useInboxRouterTarget } from "./threads/inboxRouterTarget";
import {
  InboxThreadRow,
  InboxThreadsFilterMenu,
  useInboxThreadsRail,
} from "./threads/InboxThreads";
import type { InboxSection } from "./threads/inboxSection";

/** Product inbox route backed by the host-owned cross-platform projection. */
export function InboxRoute() {
  const locale = useCommaLocale();
  const homeSpaces = useHomeSpacesEnabled();
  const params = useParams({ strict: false }) as {
    conversationId?: string;
    requestId?: string;
    invitationId?: string;
    rootMessageId?: string;
  };
  // A link into one list shows a section that lists it: All lists both; Tasks a Task, a request or an invitation;
  // Threads a thread. A link the chosen section does not list moves to one that does.
  const [section, setSection] = useInboxSection();
  const opened: "task" | "thread" | undefined =
    params.rootMessageId !== undefined
      ? "thread"
      : params.requestId !== undefined ||
          params.invitationId !== undefined ||
          params.conversationId !== undefined
        ? "task"
        : undefined;
  // Without Router threads the Inbox is its Tasks and requests alone: no sections, and a thread's link leads nowhere.
  const threadsEnabled = useRouterThreadsEnabled();
  const linkedSection: InboxSection | undefined = !threadsEnabled
    ? section === "threads"
      ? "all"
      : undefined
    : opened === "thread" && section === "tasks"
      ? "threads"
      : opened === "task" && section === "threads"
        ? "all"
        : undefined;
  useLayoutEffect(() => {
    if (linkedSection) setSection(linkedSection);
  }, [linkedSection, setSection]);
  const shownSection = linkedSection ?? section;
  const threadTarget = useInboxRouterTarget();
  const rail = useInboxThreadsRail(threadTarget, params.rootMessageId, shownSection);
  const navigate = useNavigate();
  const strayThread = !threadsEnabled && opened === "thread";
  useEffect(() => {
    if (strayThread) void navigate({ replace: true, to: "/inbox" });
  }, [navigate, strayThread]);
  const changeSection = useCallback(
    (next: InboxSection) => {
      setSection(next);
      // The detail pane shows what the list beside it lists.
      if (
        (opened === "thread" && next === "tasks") ||
        (opened === "task" && next === "threads")
      )
        void navigate({ replace: true, to: "/inbox" });
    },
    [navigate, opened, setSection]
  );
  const { actions: threadActions, filter: threadFilter, items: threadItems } = rail;
  // A Task-only filter leaves the threads out of All: nothing of theirs loads, waits or fails there.
  const threadValue = rail.narrowed ? undefined : rail.value;
  const listsThreads = Boolean(threadTarget) && !rail.narrowed;
  const threads: InboxViewThreads | undefined = threadsEnabled
    ? {
        failed: threadValue?.status === "error",
        filterMenu: (
          <InboxThreadsFilterMenu
            className={
              homeSpaces ? "comma-chrome-icon-button" : "comma-inbox-icon-button"
            }
          />
        ),
        hasMore: threadValue?.hasMore ?? false,
        items: threadItems,
        hiddenCount: rail.hiddenCount,
        filtered: rail.platformFiltered,
        onClearFilter: rail.clearPlatform,
        loading: listsThreads && (!threadValue || threadValue.status === "loading"),
        platformCounts: rail.platformCounts,
        loadingMore: threadValue?.loadingMore ?? false,
        onLoadMore: () => void threadActions.loadMore(threadFilter),
        onMarkAllRead: () => void threadActions.markAllRead(),
        onSectionChange: changeSection,
        renderRow: (summary) => (
          <InboxThreadRow
            actions={threadActions}
            selected={summary.rootMessageId === params.rootMessageId}
            summary={summary}
            target={threadTarget}
          />
        ),
        section: shownSection,
        unread: rail.unread,
      }
    : undefined;
  const [loadMoreState, setLoadMoreState] = useState<{
    error?: string;
    pending: boolean;
  }>({ pending: false });
  // The inbox follows the workspace the app works in, once the core has read it.
  const preference = useWorkspacePreference();
  const activeWorkspaceId = preference || undefined;
  const selectWorkspace = useSelectWorkspace();
  const { refresh, result } = useProductInboxProjection({
    enabled: preference !== undefined,
    ...(activeWorkspaceId ? { workspaceId: activeWorkspaceId } : {}),
  });

  useEffect(() => {
    if (!activeWorkspaceId && result?.activeWorkspaceId) {
      selectWorkspace(result.activeWorkspaceId);
    }
  }, [activeWorkspaceId, result?.activeWorkspaceId, selectWorkspace]);

  const workspaceId = activeWorkspaceId ?? result?.activeWorkspaceId;
  useResetInboxLoopRuleOnWorkspaceChange(workspaceId);
  useEffect(() => {
    setLoadMoreState({ pending: false });
  }, [workspaceId]);

  const handleLoadMore = useCallback(async () => {
    if (
      loadMoreState.pending ||
      !result?.hasMore ||
      !result.nextCursor ||
      !result.activeWorkspaceId
    ) {
      return;
    }

    setLoadMoreState({ pending: true });
    try {
      await refresh({
        cursor: result.nextCursor,
        workspaceId: result.activeWorkspaceId,
      });
      setLoadMoreState({ pending: false });
    } catch (error) {
      // The core says why with the list's own error code.
      setLoadMoreState({
        error: productInboxErrorMessage(
          (error as { code?: string }).code,
          locale,
          (error as { status?: number }).status
        ),
        pending: false,
      });
    }
  }, [loadMoreState.pending, locale, refresh, result]);

  if (!result) {
    return (
      <div
        className={homeSpaces ? "flex min-h-0 flex-1 flex-col" : undefined}
        data-testid="inbox-loading"
      >
        <InboxView
          result={null}
          selectedConversationId={params.conversationId}
          selectedInvitationId={params.invitationId}
          selectedRequestId={params.requestId}
          threads={threads}
        />
      </div>
    );
  }

  return (
    <InboxView
      loadMoreError={loadMoreState.error}
      loadMorePending={loadMoreState.pending}
      onLoadMore={handleLoadMore}
      result={result}
      selectedConversationId={params.conversationId}
      selectedInvitationId={params.invitationId}
      selectedRequestId={params.requestId}
      threads={threads}
    />
  );
}

/** The Inbox's list and, beside it, what it opens: on the chrome and on the canvas in the Home Spaces shell. */
export function InboxWorkspace({ children }: { children?: ReactNode }) {
  const messages = useCommaMessages();
  const homeSpaces = useHomeSpacesEnabled();
  const params = useParams({ strict: false }) as {
    conversationId?: string;
    invitationId?: string;
    requestId?: string;
    rootMessageId?: string;
  };
  const opened =
    params.conversationId ??
    params.requestId ??
    params.invitationId ??
    params.rootMessageId ??
    null;
  const detail = <InboxDetailPane>{children ?? <Outlet />}</InboxDetailPane>;

  return (
    <section
      aria-label={messages.inbox_title()}
      className={cx(
        "flex min-h-0 w-full min-w-0 flex-1 [&_.comma-chat-column]:max-w-none [&_.comma-chat-composer-frame]:max-w-none [&_.comma-chat-thread]:pt-md",
        !homeSpaces && "bg-main-panel-bg"
      )}
      data-testid="inbox-workspace"
    >
      <TaskSequenceSourceProvider>
        <InboxLaunchProvider>
          {homeSpaces ? (
            <RouteSplit
              canvasPage={opened}
              label={messages.inbox_title()}
              page="inbox"
              sidebar={<InboxRoute />}
            >
              {detail}
            </RouteSplit>
          ) : (
            <>
              <InboxRoute />
              {detail}
            </>
          )}
        </InboxLaunchProvider>
      </TaskSequenceSourceProvider>
    </section>
  );
}

/** What the rail opens: a notification's conversation, a request, or nothing yet. */
export function InboxDetailPane({ children }: { children: ReactNode }) {
  const params = useParams({ strict: false }) as { conversationId?: string };
  const { launched, settle } = useInboxLaunch();
  const pane = useRef<HTMLDivElement>(null);
  useEffect(() => {
    const element = pane.current;
    const end = (event: AnimationEvent) => {
      if (event.animationName.startsWith("comma-inbox-task-")) settle();
    };
    element?.addEventListener("animationend", end);
    return () => element?.removeEventListener("animationend", end);
  }, [settle]);
  return (
    <div
      className="comma-inbox-detail-pane flex min-h-0 min-w-0 flex-1"
      // A Task just made from a request comes into focus out of the request's blurred preview, once.
      data-launch={
        launched !== undefined && launched === params.conversationId
          ? "true"
          : undefined
      }
      data-testid="inbox-detail-pane"
      ref={pane}
    >
      {children}
    </div>
  );
}

/** The detail pane while no notification is open. */
export function InboxNoSelection() {
  const messages = useCommaMessages();
  // It names what the list beside it would open: a notification, or a thread.
  const [section] = useInboxSection();

  return (
    <InboxState
      testId="inbox-no-selection"
      title={
        section === "threads"
          ? messages.inbox_thread_no_selection()
          : messages.inbox_no_selection()
      }
    />
  );
}
