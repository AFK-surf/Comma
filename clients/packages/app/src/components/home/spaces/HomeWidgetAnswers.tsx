import { useContext, useMemo } from "react";
import { CommaAuthContext } from "../../auth-context";
import { useConversation } from "../../chat/conversation/useConversation";
import { useWorkspaceTasks } from "../../tasks/useWorkspaceTasks";
import { useHomeLayout } from "./homeLayoutAdapter";
import { isMaking } from "./homeLayoutModel";
import { useReaderHomeLayout, useWidgetAnswers } from "./useReaderHomeLayout";
import type { WidgetChat } from "./widgetRequest";

export function HomeWidgetAnswers({
  conversationId,
  groupId,
  state,
  workspaceId,
}: {
  /** The Task's conversation; Home's chat has none. */
  conversationId?: string | undefined;
  groupId: string | undefined;
  state: WidgetChat;
  workspaceId: string | undefined;
}) {
  const auth = useContext(CommaAuthContext);
  const { layout } = useReaderHomeLayout(workspaceId, auth?.userId);
  const { tasks } = useWorkspaceTasks({
    enabled: Boolean(workspaceId),
  });
  const activeTaskIds = useMemo(() => {
    const active = new Set<string>();
    for (const task of tasks ?? []) {
      if (task.statusBucket === "in_progress" && task.conversationId) {
        active.add(task.conversationId);
      }
    }
    return active;
  }, [tasks]);

  useWidgetAnswers(layout, {
    ...state,
    activeTaskIds,
    conversationId,
    groupId,
  });
  return null;
}

/**
 * The same for the widgets asked for in a Task, while Home waits for them: their
 * answers come in the Task's chat, which need not be open.
 */
export function HomeTaskWidgetAnswers({
  workspaceId,
}: {
  workspaceId: string | undefined;
}) {
  const auth = useContext(CommaAuthContext);
  const { layout } = useReaderHomeLayout(workspaceId, auth?.userId);
  const { widgets } = useHomeLayout(layout);
  const tasks = useMemo(() => {
    const groups = new Map<string, string>();
    for (const widget of widgets) {
      const { conversationId, failed, groupId } = widget.asked ?? {};
      if (isMaking(widget) && !failed && conversationId && groupId)
        groups.set(conversationId, groupId);
    }
    return [...groups];
  }, [widgets]);
  return tasks.map(([conversationId, groupId]) => (
    <TaskWidgetAnswers
      conversationId={conversationId}
      groupId={groupId}
      key={conversationId}
      workspaceId={workspaceId}
    />
  ));
}

function TaskWidgetAnswers({
  conversationId,
  groupId,
  workspaceId,
}: {
  conversationId: string;
  groupId: string;
  workspaceId: string | undefined;
}) {
  const { state } = useConversation(workspaceId, groupId, conversationId);
  return (
    <HomeWidgetAnswers
      conversationId={conversationId}
      groupId={groupId}
      state={state}
      workspaceId={workspaceId}
    />
  );
}
