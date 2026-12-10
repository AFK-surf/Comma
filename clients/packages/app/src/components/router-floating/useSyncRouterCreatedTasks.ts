import {
  messageTaskPresentations,
  type ChatMessage,
  type ConversationChannelState,
} from "@comma/core/chat";
import { useCall } from "@comma/core-client";
import { useEffect, useRef } from "react";

/**
 * Finds the currently visible Router composer editor element, preferring an
 * open floating Router window and skipping paused kept-alive surfaces (such as
 * the kept-alive Home route mounted before non-Home routes in DOM order).
 */
export function findActiveRouterComposerEditor(
  doc: Document = document
): HTMLElement | null {
  const floatingEditor = doc.querySelector<HTMLElement>(
    '[data-testid="floating-router-window"][data-open="true"] .comma-chat-composer-frame [contenteditable="true"]'
  );
  if (floatingEditor) return floatingEditor;
  const editors = doc.querySelectorAll<HTMLElement>(
    '.comma-chat-composer-frame [contenteditable="true"]'
  );
  for (const editor of editors) {
    if (!editor.closest('[data-comma-surface-paused="true"]')) {
      return editor;
    }
  }
  return null;
}

/**
 * Keeps Tasks / Inbox / Home daily to-dos updated in real time the instant the
 * Router (embedded on Home or floating on non-Home pages) creates a new Task,
 * complementing the workspace SSE stream.
 */
export function useSyncRouterCreatedTasks(params: {
  conversationId: string | undefined;
  messages: readonly ChatMessage[];
  status: ConversationChannelState["status"];
  workspaceId: string | undefined;
}) {
  const { conversationId, messages, status, workspaceId } = params;
  const call = useCall();
  const seenRouterTaskRefs = useRef<{
    conversationId: string | undefined;
    hydrated: boolean;
    ids: Set<string>;
  }>({
    conversationId: undefined,
    hydrated: false,
    ids: new Set(),
  });

  useEffect(() => {
    if (!workspaceId || !conversationId) return;
    const tracker = seenRouterTaskRefs.current;
    if (tracker.conversationId !== conversationId) {
      tracker.conversationId = conversationId;
      tracker.hydrated = false;
      tracker.ids = new Set();
    }
    const presented = messageTaskPresentations(messages);
    const currentIds = new Set<string>();
    for (const entry of presented.values()) {
      for (const task of entry.tasks) {
        if (task.conversationId) currentIds.add(task.conversationId);
      }
    }
    if (!tracker.hydrated) {
      if (status !== "ready") return;
      tracker.hydrated = true;
      tracker.ids = currentIds;
      return;
    }
    const newlyCreated: string[] = [];
    for (const id of currentIds) {
      if (!tracker.ids.has(id)) {
        tracker.ids.add(id);
        newlyCreated.push(id);
      }
    }
    if (newlyCreated.length === 0) return;
    void call("tasks.refresh", {
      conversations: newlyCreated,
      workspace: workspaceId,
    }).catch(() => undefined);
  }, [call, conversationId, messages, status, workspaceId]);
}
