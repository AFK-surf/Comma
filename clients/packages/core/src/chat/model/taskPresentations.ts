import type { ChatInlineTask, ChatMessagePart } from "@comma/chat-contract";
import {
  elementKey,
  messageMarkdown,
  type MarkdownTree,
  type MarkdownTreeNode,
} from "../../markdown/index.ts";
import { announcesTasks, type ChatMessage } from "./conversationChannel.ts";

/** Messages presenting at least this many Tasks switch from individual cards to a compact list view. */
export const CHAT_TASK_LIST_THRESHOLD = 3;

export type PresentedChatTask = {
  activityStatus?: string | undefined;
  conversationId: string;
  groupId?: string | undefined;
  source: "ref" | "inline";
  status?: string | undefined;
  statusBucket?: ChatInlineTask["statusBucket"] | undefined;
  title?: string | undefined;
  updatedAt?: number | undefined;
};

export type MessageTaskPresentation = {
  mode: "cards" | "list";
  tasks: readonly PresentedChatTask[];
};

const TRIVIAL_SEPARATOR_PATTERN = /^[\s.,;:!?·•\-–—()[\]【】、，。；：]*$/u;

/**
 * Which Tasks each message presents below its prose, and whether to render
 * individual Task cards (1–2 Tasks) or a compact list view (3+ Tasks).
 *
 * Rules:
 * - Only messages that announce Tasks count (`announcesTasks`): an agent's
 *   message, and a person's Quick Chat.
 * - Block-level `agent_task` refs (`message.refs`, emitted without
 *   `presentation: "inline"`) are explicit Task outputs and always show,
 *   whether newly created or listed from existing Tasks.
 * - Inline Task chips (`inline-task` parts) that name a Task for the first
 *   time in this chat are included as well (so 1 or 2 new Tasks show 1–2
 *   cards, and 3+ new Tasks show a list view).
 * - If a message still has fewer than 3 presented Tasks, but mentions 3+
 *   distinct valid Tasks inline (e.g. a historical reply listing existing
 *   Tasks as inline chips), promote all of them into a list view.
 */
export function messageTaskPresentations(
  messages: readonly ChatMessage[]
): Map<string, MessageTaskPresentation> {
  const presentations = new Map<string, MessageTaskPresentation>();
  const seen = new Set<string>();

  for (const message of messages) {
    if (!announcesTasks(message)) continue;

    const blockTasks: PresentedChatTask[] = [];
    const blockIds = new Set<string>();
    for (const ref of message.refs) {
      if (
        ref.kind !== "agent_task" ||
        !ref.conversationId ||
        blockIds.has(ref.conversationId)
      ) {
        continue;
      }
      blockIds.add(ref.conversationId);
      blockTasks.push({
        activityStatus: ref.activityStatus,
        conversationId: ref.conversationId,
        ...(ref.groupId === undefined ? {} : { groupId: ref.groupId }),
        source: "ref",
        status: ref.status,
        title: ref.title,
      });
    }

    const inlineTasks: PresentedChatTask[] = [];
    const inlineIds = new Set<string>();
    for (const part of message.parts ?? []) {
      if (part.kind !== "inline-task") continue;
      const id = part.task.conversationId;
      if (!id || part.task.unavailable || inlineIds.has(id)) continue;
      inlineIds.add(id);
      inlineTasks.push({
        activityStatus: part.task.activityStatus,
        conversationId: id,
        ...(part.task.groupId === undefined ? {} : { groupId: part.task.groupId }),
        source: "inline",
        status: part.task.status,
        ...(part.task.statusBucket === undefined
          ? {}
          : { statusBucket: part.task.statusBucket }),
        title: part.task.title,
        updatedAt: part.task.updatedAt,
      });
    }

    const presented: PresentedChatTask[] = [...blockTasks];
    const presentedIds = new Set<string>(blockIds);
    const includeAllInline = inlineTasks.length >= CHAT_TASK_LIST_THRESHOLD;
    const listedInlineIds =
      !includeAllInline && inlineTasks.length > 0
        ? pureListedInlineTaskIds(message.markdown, message.parts)
        : undefined;

    for (const task of inlineTasks) {
      if (
        (includeAllInline ||
          listedInlineIds?.has(task.conversationId) ||
          !seen.has(task.conversationId)) &&
        !presentedIds.has(task.conversationId)
      ) {
        presentedIds.add(task.conversationId);
        presented.push(task);
      }
    }

    if (message.messageId && presented.length > 0) {
      presentations.set(message.messageId, {
        mode: presented.length >= CHAT_TASK_LIST_THRESHOLD ? "list" : "cards",
        tasks: presented,
      });
    }

    for (const id of blockIds) seen.add(id);
    for (const id of inlineIds) seen.add(id);
  }

  return presentations;
}

export function sameMessageTaskPresentation(
  left: MessageTaskPresentation | undefined,
  right: MessageTaskPresentation | undefined
): boolean {
  if (left === right) return true;
  if (!left || !right) return false;
  if (left.mode !== right.mode || left.tasks.length !== right.tasks.length) {
    return false;
  }
  return left.tasks.every((task, index) => {
    const other = right.tasks[index]!;
    return (
      task.conversationId === other.conversationId &&
      task.groupId === other.groupId &&
      task.source === other.source &&
      task.status === other.status &&
      task.statusBucket === other.statusBucket &&
      task.title === other.title &&
      task.activityStatus === other.activityStatus &&
      task.updatedAt === other.updatedAt
    );
  });
}

/**
 * Strips redundant top-level bare Task bullet lists (or bare multi-Task
 * paragraphs when every item is solely an inline Task chip already rendered in
 * the message's Task cards or list view). Any item with explanatory prose is
 * kept untouched so no agent commentary is lost.
 */
export function stripRedundantInlineTaskLists(
  tree: MarkdownTree,
  parts: readonly ChatMessagePart[] | undefined,
  listedTaskIds: ReadonlySet<string>
): MarkdownTree {
  if (!parts || listedTaskIds.size === 0) return tree;
  const keyToTaskId = new Map<string, string>();
  parts.forEach((part, index) => {
    if (
      part.kind === "inline-task" &&
      !part.task.unavailable &&
      part.task.conversationId
    ) {
      keyToTaskId.set(elementKey(index), part.task.conversationId);
    }
  });
  if (keyToTaskId.size === 0) return tree;

  let changed = false;
  const next: MarkdownTreeNode[] = [];
  for (const node of tree) {
    if (isPureListedTaskList(node, keyToTaskId, listedTaskIds)) {
      changed = true;
      continue;
    }
    if (isPureMultiTaskParagraph(node, keyToTaskId, listedTaskIds)) {
      changed = true;
      continue;
    }
    next.push(node);
  }
  return changed ? next : tree;
}

function nodeChildren(node: MarkdownTreeNode): readonly MarkdownTreeNode[] | undefined {
  if (!Array.isArray(node)) return undefined;
  return Array.isArray(node[1]) ? node[1] : undefined;
}

function inlineKey(node: MarkdownTreeNode): string | undefined {
  if (!Array.isArray(node) || node[0] !== "comma-inline") return undefined;
  const attrs =
    !Array.isArray(node[1]) && node[1] && typeof node[1] === "object"
      ? (node[1] as Record<string, unknown>)
      : undefined;
  return typeof attrs?.key === "string" ? attrs.key : undefined;
}

function inspectPureListedTasks(
  nodes: readonly MarkdownTreeNode[],
  keyToTaskId: ReadonlyMap<string, string>,
  listedTaskIds: ReadonlySet<string>
): { pure: boolean; taskCount: number } {
  let taskCount = 0;
  for (const node of nodes) {
    if (typeof node === "string") {
      if (!TRIVIAL_SEPARATOR_PATTERN.test(node)) return { pure: false, taskCount: 0 };
      continue;
    }
    const key = inlineKey(node);
    if (key !== undefined) {
      const taskId = keyToTaskId.get(key);
      if (!taskId || !listedTaskIds.has(taskId)) return { pure: false, taskCount: 0 };
      taskCount += 1;
      continue;
    }
    const kind = node[0];
    if (kind === "br") continue;
    if (kind === "p" || kind === "b" || kind === "i" || kind === "s") {
      const kids = nodeChildren(node);
      if (!kids) continue;
      const inner = inspectPureListedTasks(kids, keyToTaskId, listedTaskIds);
      if (!inner.pure) return { pure: false, taskCount: 0 };
      taskCount += inner.taskCount;
      continue;
    }
    return { pure: false, taskCount: 0 };
  }
  return { pure: true, taskCount };
}

/**
 * Returns the conversation IDs of inline Tasks appearing inside top-level bare
 * Task bullet lists (1+ items) or bare multi-Task paragraphs (2+ items) with no
 * surrounding explanatory prose.
 */
function pureListedInlineTaskIds(
  markdown: ChatMessage["markdown"],
  parts: readonly ChatMessagePart[] | undefined
): Set<string> {
  const result = new Set<string>();
  if (!parts || parts.length === 0) return result;
  const keyToTaskId = new Map<string, string>();
  const allInlineIds = new Set<string>();
  parts.forEach((part, index) => {
    if (
      part.kind === "inline-task" &&
      !part.task.unavailable &&
      part.task.conversationId
    ) {
      keyToTaskId.set(elementKey(index), part.task.conversationId);
      allInlineIds.add(part.task.conversationId);
    }
  });
  if (keyToTaskId.size === 0) return result;

  const tree: MarkdownTree | undefined =
    (markdown as MarkdownTree | undefined) ??
    (parts.some((part) => part.kind === "markdown")
      ? messageMarkdown(parts)
      : undefined);
  if (!tree) return result;
  for (const node of tree) {
    if (
      isPureListedTaskList(node, keyToTaskId, allInlineIds) ||
      isPureMultiTaskParagraph(node, keyToTaskId, allInlineIds)
    ) {
      collectInlineTaskIds(node, keyToTaskId, result);
    }
  }
  return result;
}

function collectInlineTaskIds(
  node: MarkdownTreeNode,
  keyToTaskId: ReadonlyMap<string, string>,
  out: Set<string>
): void {
  if (!Array.isArray(node)) return;
  const key = inlineKey(node);
  if (key !== undefined) {
    const taskId = keyToTaskId.get(key);
    if (taskId) out.add(taskId);
    return;
  }
  const kids = nodeChildren(node);
  if (!kids) return;
  for (const child of kids) {
    collectInlineTaskIds(child, keyToTaskId, out);
  }
}

function isPureListedTaskList(
  node: MarkdownTreeNode,
  keyToTaskId: ReadonlyMap<string, string>,
  listedTaskIds: ReadonlySet<string>
): boolean {
  if (!Array.isArray(node) || node[0] !== "list") return false;
  const items = nodeChildren(node);
  if (!items || items.length === 0) return false;
  for (const item of items) {
    if (!Array.isArray(item) || item[0] !== "li") return false;
    const kids = nodeChildren(item);
    if (!kids || kids.length === 0) return false;
    const check = inspectPureListedTasks(kids, keyToTaskId, listedTaskIds);
    if (!check.pure || check.taskCount === 0) return false;
  }
  return true;
}

function isPureMultiTaskParagraph(
  node: MarkdownTreeNode,
  keyToTaskId: ReadonlyMap<string, string>,
  listedTaskIds: ReadonlySet<string>
): boolean {
  if (!Array.isArray(node) || node[0] !== "p") return false;
  const kids = nodeChildren(node);
  if (!kids || kids.length === 0) return false;
  const check = inspectPureListedTasks(kids, keyToTaskId, listedTaskIds);
  return check.pure && check.taskCount >= 2;
}
