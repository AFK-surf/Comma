import { useCommaLocale, useCommaMessages } from "@comma/i18n/react";
import { Outlet, useParams } from "@tanstack/react-router";
import { useCallback, useEffect, useRef, useState, type ReactNode } from "react";
import {
  productInboxErrorMessage,
  useProductInboxProjection,
} from "../../product-inbox";
import { useSelectWorkspace, useWorkspacePreference } from "../activeWorkspace";
import { TaskSequenceSourceProvider } from "../tasks/taskSequence";
import { useResetInboxLoopRuleOnWorkspaceChange } from "./filters/InboxFiltersState";
import { InboxState, InboxView } from "./InboxView";
import { InboxLaunchProvider, useInboxLaunch } from "./TaskRequestInbox";

/** Product inbox route backed by the host-owned cross-platform projection. */
export function InboxRoute({
  active = true,
  variant = "page",
}: {
  /** Whether the surface is currently open and visible (popover re-opens refresh requests). */
  active?: boolean;
  variant?: "page" | "popover";
} = {}) {
  const locale = useCommaLocale();
  const routeParams = useParams({ strict: false }) as {
    conversationId?: string;
    requestId?: string;
    invitationId?: string;
  };
  // The popover opens over any page: what that page's address names is not selected in it.
  const params: typeof routeParams = variant === "popover" ? {} : routeParams;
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
      <div data-testid="inbox-loading">
        <InboxView
          active={active}
          result={null}
          variant={variant}
          selectedConversationId={params.conversationId}
          selectedInvitationId={params.invitationId}
          selectedRequestId={params.requestId}
        />
      </div>
    );
  }

  return (
    <InboxView
      active={active}
      loadMoreError={loadMoreState.error}
      variant={variant}
      loadMorePending={loadMoreState.pending}
      onLoadMore={handleLoadMore}
      result={result}
      selectedConversationId={params.conversationId}
      selectedInvitationId={params.invitationId}
      selectedRequestId={params.requestId}
    />
  );
}

/** Figma 379:5179 — Inbox conversation rail plus the selected conversation. */
export function InboxWorkspace({ children }: { children?: ReactNode }) {
  const messages = useCommaMessages();

  return (
    <section
      aria-label={messages.inbox_title()}
      className="flex min-h-0 w-full min-w-0 flex-1 bg-main-panel-bg [&_.comma-chat-column]:max-w-none [&_.comma-chat-composer-frame]:max-w-none [&_.comma-chat-thread]:pt-md"
      data-testid="inbox-workspace"
    >
      <TaskSequenceSourceProvider>
        <InboxLaunchProvider>
          <InboxRoute />
          <InboxDetailPane>{children ?? <Outlet />}</InboxDetailPane>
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

  return (
    <InboxState testId="inbox-no-selection" title={messages.inbox_no_selection()} />
  );
}
