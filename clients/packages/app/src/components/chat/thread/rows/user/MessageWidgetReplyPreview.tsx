import { useCommaMessages } from "@comma/i18n/react";
import { uiClock } from "@comma/ui/clock";
import {
  ArrowsRepeatIcon,
  CalendarIcon,
  PeopleGroupIcon,
  SparklesIcon,
} from "@comma/ui/components/icons";
import { cx } from "@comma/ui/components/utils";
import { useRouter } from "@tanstack/react-router";
import { memo, useCallback, useContext, useMemo, useRef } from "react";
import { CommaAuthContext } from "../../../../auth-context";
import { useOptionalChatSidebar } from "../../../../chat-sidebar/ChatSidebarContext";
import {
  buildStaticHomeWidgetView,
  type HomeDeskRemindersModel,
} from "../../../../home/HomeDeskReminders";
import { HomeWidgetFace } from "../../../../home/spaces/HomeWidgetGrid";
import {
  isMaking,
  type HomeWidgetRecord,
} from "../../../../home/spaces/homeLayoutModel";
import {
  ThreadHomeWidgetsContext,
  useThreadHomeWidgetsState,
  type ThreadHomeWidgetsSnapshot,
} from "../../../../home/spaces/useStandingHomeWidget";
import type { HomeWidgetSize } from "../../../../home/spaces/widgetGrid";
import {
  widgetPreviewKind,
  type HomeWidgetReplyPreviewMeta,
} from "../../../../home/spaces/widgetRequest";
import { useOptionalRouterChatFloatingActions } from "../../../../router-floating/RouterChatFloatingContext";
import { openTaskTarget } from "../../../../tasks/openTaskTarget";
import type { TaskViewModel } from "../../../../tasks/useWorkspaceTasks";
import { ThreadFileSourceContext } from "../../threadContexts";

function WidgetKindGlyph({ kind, sizeClass }: { kind: string; sizeClass: string }) {
  switch (kind) {
    case "meetings":
      return <CalendarIcon aria-hidden className={sizeClass} />;
    case "collabs":
      return <PeopleGroupIcon aria-hidden className={sizeClass} />;
    case "loop":
    case "loop_ui":
    case "schedule_ui":
      return <ArrowsRepeatIcon aria-hidden className={sizeClass} />;
    default:
      return <SparklesIcon aria-hidden className={sizeClass} />;
  }
}

function findHomeWidgetElement(widgetId: string): HTMLElement | null {
  if (typeof document === "undefined") return null;
  const escaped =
    typeof CSS !== "undefined" && typeof CSS.escape === "function"
      ? CSS.escape(widgetId)
      : widgetId.replace(/["\\]/g, "\\$&");
  const matches = document.querySelectorAll<HTMLElement>(
    `.comma-spaces .comma-widget[data-widget-id="${escaped}"]`
  );
  for (const el of matches) {
    if (!el.closest('[data-comma-surface-paused="true"], [inert]')) {
      return el;
    }
  }
  return null;
}

function hasActiveHomeSpacesSurface(): boolean {
  if (typeof document === "undefined") return false;
  const surfaces = document.querySelectorAll<HTMLElement>(".comma-spaces");
  for (const surface of surfaces) {
    if (!surface.closest('[data-comma-surface-paused="true"], [inert]')) {
      return true;
    }
  }
  return false;
}

function focusHomeWidgetElement(el: HTMLElement) {
  if (typeof el.scrollIntoView === "function") {
    el.scrollIntoView({ behavior: "smooth", block: "nearest" });
  }
  const focusable = el.querySelector<HTMLElement>(
    "button, [href], [tabindex]:not([tabindex='-1'])"
  );
  (focusable ?? el).focus?.({ preventScroll: true });
}

const HOME_WIDGET_LOCATE_BUDGET_MS = 450;
let cancelPendingLocate: (() => void) | undefined;

function locateHomeWidgetElement(widgetId: string) {
  cancelPendingLocate?.();
  cancelPendingLocate = undefined;
  const immediate = findHomeWidgetElement(widgetId);
  if (immediate) {
    focusHomeWidgetElement(immediate);
    return;
  }
  const deadline = uiClock.monotonic() + HOME_WIDGET_LOCATE_BUDGET_MS;
  const step = () => {
    cancelPendingLocate = undefined;
    const found = findHomeWidgetElement(widgetId);
    if (found) {
      focusHomeWidgetElement(found);
      return;
    }
    if (uiClock.monotonic() < deadline) {
      cancelPendingLocate = uiClock.frame(step);
    }
  };
  cancelPendingLocate = uiClock.frame(step);
}

const WidgetReplyThumbItem = memo(function WidgetReplyThumbItem({
  ariaLabel,
  canFocus,
  kind,
  live,
  liveTask,
  loaded,
  onOpenWidget,
  remindersModel,
  sizeSnap,
  snapshotNowMs,
  title,
  widgetId,
  workspaceId,
}: {
  ariaLabel: string;
  canFocus: boolean;
  kind: string;
  live: HomeWidgetRecord | undefined;
  liveTask: TaskViewModel | undefined;
  loaded: boolean;
  onOpenWidget: (widgetId: string) => void;
  remindersModel: HomeDeskRemindersModel;
  sizeSnap: HomeWidgetSize;
  snapshotNowMs: number;
  title: string;
  widgetId: string;
  workspaceId: string;
}) {
  const messages = useCommaMessages();

  const thumbView = useMemo(() => {
    if (!live || isMaking(live)) return undefined;
    return buildStaticHomeWidgetView({
      messages,
      model: remindersModel,
      nowMs: snapshotNowMs,
      task: liveTask,
      widget: live,
      workspaceId,
    });
  }, [live, liveTask, messages, remindersModel, snapshotNowMs, workspaceId]);

  const isLive = Boolean(live && !isMaking(live) && thumbView);
  const isPending = !isLive && !loaded;
  const boxSize: HomeWidgetSize = isLive
    ? (live?.size ?? sizeSnap)
    : isPending
      ? sizeSnap
      : "regular";
  const interactive = isLive && canFocus;

  const handleClick = useCallback(() => {
    if (interactive) {
      onOpenWidget(widgetId);
    }
  }, [interactive, onOpenWidget, widgetId]);

  return (
    <div
      className="comma-chat-message-quote comma-chat-widget-reply-wrap"
      data-testid="chat-message-widget-reply"
    >
      <div
        className={cx(
          "comma-chat-widget-thumb",
          !isLive && !isPending && "comma-chat-widget-thumb-removed"
        )}
        data-size={boxSize}
        data-widget-id={widgetId}
        data-widget-live={isLive ? "true" : isPending ? "pending" : "false"}
      >
        <button
          aria-label={ariaLabel}
          className="comma-chat-widget-thumb-hit"
          disabled={!interactive}
          onClick={handleClick}
          type="button"
        />
        {isLive && thumbView ? (
          <div
            aria-hidden="true"
            className="comma-chat-widget-thumb-stage comma-space-scope"
            inert
          >
            <div className="comma-chat-widget-thumb-canvas">
              <HomeWidgetFace
                className="comma-chat-widget-thumb-face"
                size={live!.size}
                testId="chat-widget-reply-face"
                view={thumbView}
              />
            </div>
          </div>
        ) : (
          <div aria-hidden="true" className="comma-chat-widget-thumb-fallback">
            <span className="comma-chat-widget-thumb-fallback-icon">
              <WidgetKindGlyph
                kind={kind}
                sizeClass={boxSize === "large" ? "size-3" : "size-3.5"}
              />
            </span>
            {boxSize === "large" ? (
              <span className="comma-chat-widget-thumb-fallback-title">{title}</span>
            ) : null}
          </div>
        )}
      </div>
    </div>
  );
});

function StandaloneWidgetReplyPreview(props: MessageWidgetReplyPreviewProps) {
  const auth = useContext(CommaAuthContext);
  const snapshot = useThreadHomeWidgetsState(props.workspaceId, auth?.userId, true);
  return <MessageWidgetReplyPreviewInner {...props} snapshot={snapshot} />;
}

export interface MessageWidgetReplyPreviewProps {
  conversationId?: string | undefined;
  groupId?: string | undefined;
  messageId: string;
  replies: readonly HomeWidgetReplyPreviewMeta[];
  workspaceId: string;
}

function MessageWidgetReplyPreviewInner({
  conversationId,
  groupId,
  messageId,
  replies,
  snapshot,
  workspaceId,
}: MessageWidgetReplyPreviewProps & { snapshot: ThreadHomeWidgetsSnapshot }) {
  const messagesApi = useCommaMessages();
  const {
    layout,
    loaded,
    remindersModel,
    snapshotNowMs,
    spaces,
    tasksByConversationId,
    widgetsById,
  } = snapshot;
  const sidebar = useOptionalChatSidebar();
  const router = useRouter({ warn: false });
  const floatingRouter = useOptionalRouterChatFloatingActions();
  const threadSource = useContext(ThreadFileSourceContext);
  const resolvedConversationId = conversationId ?? threadSource?.conversationId;
  const resolvedGroupId = groupId ?? threadSource?.groupId;
  const fallbackHost = useMemo(
    () =>
      resolvedConversationId && resolvedGroupId && workspaceId
        ? {
            conversationId: resolvedConversationId,
            groupId: resolvedGroupId,
            workspaceId,
          }
        : null,
    [resolvedConversationId, resolvedGroupId, workspaceId]
  );

  // Stable ref + stable callback so `React.memo(WidgetReplyThumbItem)` never breaks
  // on parent re-renders. Live host is read inside click handler via `sidebar.getActiveHost()`.
  const openEnvRef = useRef({
    fallbackHost,
    floatingRouter,
    layout,
    router,
    sidebar,
    tasksByConversationId,
    widgetsById,
    workspaceId,
  });
  openEnvRef.current = {
    fallbackHost,
    floatingRouter,
    layout,
    router,
    sidebar,
    tasksByConversationId,
    widgetsById,
    workspaceId,
  };

  const handleOpenWidget = useCallback((widgetId: string) => {
    const env = openEnvRef.current;
    const live = env.widgetsById.get(widgetId);
    if (!live || isMaking(live)) return;
    if (live.ui) {
      const host = env.sidebar?.getActiveHost() ?? env.fallbackHost;
      if (!env.sidebar || !host) return;
      env.layout.dispatch({ type: "space.activate", id: live.spaceId });
      env.sidebar.openWidgetPage(host, {
        id: live.id,
        widget: live,
        workspaceId: env.workspaceId,
      });
      return;
    }
    if (live.loopId) {
      const liveTask = env.tasksByConversationId.get(live.loopId);
      if (!liveTask || !env.router) return;
      env.layout.dispatch({ type: "space.activate", id: live.spaceId });
      env.floatingRouter?.close();
      void env.router.navigate(openTaskTarget(liveTask));
      return;
    }
    if (live.builtin !== undefined) {
      if (!env.router && !hasActiveHomeSpacesSurface()) return;
      env.layout.dispatch({ type: "space.activate", id: live.spaceId });
      if (env.router && env.router.state.location.pathname !== "/") {
        void Promise.resolve(env.router.navigate({ to: "/" })).then(() => {
          locateHomeWidgetElement(live.id);
        });
      } else {
        locateHomeWidgetElement(live.id);
      }
    }
  }, []);

  if (replies.length === 0) return null;

  const spaceNameOf = (spaceId: string) =>
    spaces.find((space) => space.id === spaceId)?.name || messagesApi.nav_home();

  return (
    <>
      {replies.map((reply, index) => {
        const live = widgetsById.get(reply.widgetId);
        const liveTask = live?.loopId
          ? tasksByConversationId.get(live.loopId)
          : undefined;
        const kind = live ? widgetPreviewKind(live) : reply.kind;
        const liveTitle = live?.ui
          ? live.title?.trim() || ""
          : live?.loopId
            ? liveTask?.title?.trim() || live.title?.trim() || ""
            : live?.builtin !== undefined
              ? live.builtin === "collabs"
                ? messagesApi.home_daily_collabs()
                : messagesApi.home_daily_meetings()
              : live?.title?.trim() || "";
        const title = liveTitle || reply.title || messagesApi.home_widget_menu();
        const subtitle = live ? spaceNameOf(live.spaceId) : reply.subtitle;

        let canFocus = false;
        if (live && !isMaking(live)) {
          if (live.ui) {
            canFocus = Boolean(sidebar && (sidebar.activeHost ?? fallbackHost));
          } else if (live.loopId) {
            canFocus = Boolean(liveTask && router);
          } else if (live.builtin !== undefined) {
            canFocus = Boolean(router || hasActiveHomeSpacesSurface());
          }
        }

        const ariaLabel = subtitle ? `${title}, ${subtitle}` : title;

        return (
          <WidgetReplyThumbItem
            ariaLabel={ariaLabel}
            canFocus={canFocus}
            key={`${messageId}:widget-reply:${reply.widgetId}:${index}`}
            kind={kind}
            live={live}
            liveTask={liveTask}
            loaded={loaded}
            onOpenWidget={handleOpenWidget}
            remindersModel={remindersModel}
            sizeSnap={reply.size ?? "regular"}
            snapshotNowMs={snapshotNowMs}
            title={title}
            widgetId={reply.widgetId}
            workspaceId={workspaceId}
          />
        );
      })}
    </>
  );
}

/**
 * Real widget card thumbnail preview above a user message that replied to a Home widget.
 * Reads from the thread-scoped `ThreadHomeWidgetsContext` (1 subscription per thread)
 * and renders real Home card primitives at 0.72x scale inside a deterministic fixed-size
 * box (114x114 Regular, 236x114 Large), with pre-hydration size lock and O(1) React.memo.
 */
export function MessageWidgetReplyPreview(props: MessageWidgetReplyPreviewProps) {
  const shared = useContext(ThreadHomeWidgetsContext);
  if (props.replies.length === 0) return null;
  if (shared) {
    return <MessageWidgetReplyPreviewInner {...props} snapshot={shared} />;
  }
  return <StandaloneWidgetReplyPreview {...props} />;
}
