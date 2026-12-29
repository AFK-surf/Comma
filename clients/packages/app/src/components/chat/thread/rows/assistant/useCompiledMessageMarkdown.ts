import { useContext, useRef, useSyncExternalStore } from "react";
import type { ChatMessage } from "@comma/core/chat";
import { useHiddenDynamicUiIndices } from "../../../../home/spaces/AddToHome";
import { useScreenDevicesEnabled } from "../../../../remote-screen/useScreenListing";
import { ChatTaskCardsContext } from "../../../tasks/chatTaskCards";
import {
  messageMarkdownElements,
  sameMessageParts,
  type CompiledMessageMarkdown,
} from "../../inline/MessageInlineElements";

const noSubscription = () => () => undefined;

/**
 * A committed message's Markdown as the core parsed it (`ChatMessage.markdown`),
 * with its Task chips and cards drawn in place. It is made again only when the
 * tree's or the parts' VALUE changes, not their identity: snapshot projections
 * (Electron bridge IPC echoes, poll refreshes) re-materialize equal messages,
 * and that churn must not hand the memoized MarkdownStream new nodes.
 */
export function useCompiledMessageMarkdown(
  message: ChatMessage | undefined,
  live: boolean,
  groupId: string,
  workspaceId: string
) {
  const screenCards = useScreenDevicesEnabled();
  const hiddenDynamicUiIndices = useHiddenDynamicUiIndices(message, live, workspaceId);
  const hiddenDynamicUiKey =
    hiddenDynamicUiIndices && hiddenDynamicUiIndices.size > 0
      ? [...hiddenDynamicUiIndices].toSorted((a, b) => a - b).join(",")
      : "";
  const taskCards = useContext(ChatTaskCardsContext);
  const taskPresentation = useSyncExternalStore(
    taskCards?.subscribe ?? noSubscription,
    () => taskCards?.presentationOf(message?.messageId)
  );
  const listedTaskKey =
    taskPresentation && taskPresentation.tasks.length > 0
      ? taskPresentation.tasks.map((task) => task.conversationId).join(",")
      : "";
  const cacheRef = useRef<{
    compiled: CompiledMessageMarkdown | undefined;
    hiddenDynamicUiKey: string;
    listedTaskKey: string;
    screenCards: boolean;
    live: boolean;
    groupId: string;
    rawMarkdown: ChatMessage["markdown"];
    markdownJson: string | undefined;
    parts: ChatMessage["parts"];
    workspaceId: string;
  } | null>(null);
  if (!message?.markdown) return undefined;
  const cache = cacheRef.current;
  if (
    cache &&
    cache.hiddenDynamicUiKey === hiddenDynamicUiKey &&
    cache.listedTaskKey === listedTaskKey &&
    cache.screenCards === screenCards &&
    cache.live === live &&
    cache.groupId === groupId &&
    cache.workspaceId === workspaceId &&
    sameMessageParts(cache.parts ?? [], message.parts ?? [])
  ) {
    if (cache.rawMarkdown === message.markdown) {
      return cache.compiled;
    }
    const markdownJson = JSON.stringify(message.markdown);
    cache.markdownJson ??= JSON.stringify(cache.rawMarkdown);
    if (cache.markdownJson === markdownJson) {
      cache.rawMarkdown = message.markdown;
      return cache.compiled;
    }
  }
  const listedTaskIds =
    taskPresentation && taskPresentation.tasks.length > 0
      ? new Set(taskPresentation.tasks.map((task) => task.conversationId))
      : undefined;
  const compiled = messageMarkdownElements(message, {
    live,
    groupId,
    workspaceId,
    screenCards,
    ...(hiddenDynamicUiIndices ? { hiddenDynamicUiIndices } : {}),
    ...(listedTaskIds ? { listedTaskIds } : {}),
  });
  cacheRef.current = {
    compiled,
    groupId,
    hiddenDynamicUiKey,
    listedTaskKey,
    live,
    screenCards,
    rawMarkdown: message.markdown,
    markdownJson: undefined,
    parts: message.parts,
    workspaceId,
  };
  return compiled;
}
