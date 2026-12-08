import { useCall } from "@comma/core-client";
import type { ResolvedConversationRef } from "@comma/core/chat";
import type { TaskWorkspaceTask } from "@comma/ui/components/task-workspace";
import { useCallback, useMemo } from "react";
import {
  useOptionalChatSidebarActions,
  useOptionalRegisterChatSidebarHost,
} from "../chat-sidebar/ChatSidebarContext";
import {
  ConversationView,
  type ConversationViewActions,
} from "../chat/conversation/ConversationView";
import { useConversation } from "../chat/conversation/useConversation";
import { useWorkspaceSkills } from "../chat/useWorkspaceSkills";
import { isMailPreviewLink, isStillfailChatLink } from "../links/useLinkPreview";
import { useOpenTasksFilter } from "./taskChips";
import {
  taskSequenceEntry,
  usePublishTaskSequence,
  type TaskSequence,
} from "./taskSequence";
import { TaskSequenceNavigator } from "./TaskSequenceNavigator";

export interface TaskInboxDetailPaneProps {
  conversationId: string;
  groupId: string;
  onSelectTask?: ((task: TaskWorkspaceTask) => void) | undefined;
  orderedTasks?: readonly TaskWorkspaceTask[] | undefined;
  workspaceId: string;
}

/**
 * Mounts Comma's live Task conversation (`<ConversationView variant="route" />`)
 * inside the right detail pane of the Tasks split-pane `inbox` view, with
 * native M / K sequence paging over the Tasks rail.
 * Fully decoupled from `/inbox` (People notifications / requests).
 */
export function TaskInboxDetailPane({
  conversationId,
  groupId,
  onSelectTask,
  orderedTasks,
  workspaceId,
}: TaskInboxDetailPaneProps) {
  const call = useCall();
  const conversation = useConversation(workspaceId, groupId, conversationId);
  const skills = useWorkspaceSkills(workspaceId);
  const openTasksFilter = useOpenTasksFilter();
  const sidebarActions = useOptionalChatSidebarActions();

  const host = useMemo(
    () => ({ conversationId, groupId, workspaceId }),
    [conversationId, groupId, workspaceId]
  );
  useOptionalRegisterChatSidebarHost(host);

  const sequence = useMemo<TaskSequence | undefined>(() => {
    if (!orderedTasks || orderedTasks.length === 0 || !onSelectTask) {
      return undefined;
    }
    return {
      entries: orderedTasks.map(taskSequenceEntry),
      open: (index) => {
        const target = orderedTasks[index];
        if (target) onSelectTask(target);
      },
    };
  }, [onSelectTask, orderedTasks]);
  usePublishTaskSequence(sequence);

  const {
    acceptTaskReview,
    answerQuestion,
    attachConversationFiles,
    attachFiles,
    discard,
    older,
    pickAttachments,
    previewLocalFile,
    readTaskActivity,
    refresh,
    removeAttachment,
    retry,
    retryAttachment,
    send,
    setDraft,
    setTaskRun,
    setTaskStatus,
  } = conversation;

  const actions = useMemo<ConversationViewActions>(
    () => ({
      acceptTaskReview,
      answerQuestion,
      attachFiles,
      ...(attachConversationFiles ? { attachConversationFiles } : {}),
      discard,
      older,
      ...(pickAttachments ? { pickAttachments } : {}),
      ...(previewLocalFile ? { previewLocalFile } : {}),
      readTaskActivity,
      refresh,
      removeAttachment,
      retry,
      retryAttachment,
      send,
      setDraft,
      setTaskLabels: async (labelIds) => {
        try {
          await call("taskLabels.assign", {
            group: groupId,
            conversation: conversationId,
            labels: [...labelIds],
          });
        } finally {
          await refresh();
        }
      },
      setTaskRun,
      setTaskStatus,
    }),
    [
      acceptTaskReview,
      answerQuestion,
      attachConversationFiles,
      attachFiles,
      call,
      conversationId,
      discard,
      groupId,
      older,
      pickAttachments,
      previewLocalFile,
      readTaskActivity,
      refresh,
      removeAttachment,
      retry,
      retryAttachment,
      send,
      setDraft,
      setTaskRun,
      setTaskStatus,
    ]
  );

  const handleOpenConversationRef = useCallback(
    (conversationRef: ResolvedConversationRef) => {
      if (conversationRef.kind !== "agent_task") return;
      sidebarActions?.openChat(host, {
        conversationId: conversationRef.conversationId,
        groupId: conversationRef.groupId,
        kind: "agent_task",
        title: conversationRef.title,
        workspaceId,
      });
    },
    [host, sidebarActions, workspaceId]
  );

  const handleOpenInCommaBrowser = useCallback(
    (url: string) => {
      if (!sidebarActions) return;
      if (isStillfailChatLink(url)) {
        sidebarActions.openStillfailPreview(host, {
          id: url.trim(),
          href: url.trim(),
          workspaceId,
        });
        return;
      }
      if (isMailPreviewLink(url)) {
        sidebarActions.openMailPreview(host, {
          id: url.trim(),
          href: url.trim(),
          workspaceId,
        });
        return;
      }
      sidebarActions.openBrowser(host, { url });
    },
    [host, sidebarActions, workspaceId]
  );

  const headerTrailing = useMemo(
    () => <TaskSequenceNavigator conversationId={conversationId} />,
    [conversationId]
  );

  return (
    <div
      className="flex min-h-0 min-w-0 flex-1 flex-col [&_.comma-chat-column]:max-w-none [&_.comma-chat-composer-frame]:max-w-none"
      data-testid={`tasks-inbox-detail-chat-${conversationId}`}
    >
      <ConversationView
        actions={actions}
        conversationId={conversationId}
        draftSource={conversation.draftSource}
        groupId={groupId}
        headerTrailing={headerTrailing}
        live
        onOpenConversationRef={sidebarActions ? handleOpenConversationRef : undefined}
        onOpenInCommaBrowser={sidebarActions ? handleOpenInCommaBrowser : undefined}
        onOpenTasksFilter={openTasksFilter}
        skills={skills}
        state={conversation.state}
        variant="route"
        workspaceId={workspaceId}
      />
    </div>
  );
}
