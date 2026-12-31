import type { ChatMessagePart } from "@comma/chat-contract";
import type { ChatMessage } from "@comma/core/chat";
import { useCoreIfAny, useTopic } from "@comma/core-client";
import { useCommaMessages } from "@comma/i18n/react";
import { toast } from "@comma/ui/components/toast";
import { uiClock } from "@comma/ui/clock";
import { SquareGridCircleIcon } from "@comma/ui/components/icons";
import { createContext, useContext, useMemo, useState, type ReactNode } from "react";
import { CommaAuthContext } from "../../auth-context";
import { AgentRequestCardsContext } from "../../chat/requests/useAgentRequests";
import {
  ThreadFileSourceContext,
  ThreadRequestMessageIdContext,
  WidgetActionsRowContext,
} from "../../chat/thread/threadContexts";
import type { AnchoredTail } from "../../chat/thread/turns/useAnchoredTails";
import {
  useHomeLayout,
  useHomeLayoutLoaded,
  type HomeLayoutAdapter,
} from "./homeLayoutAdapter";
import {
  homeSpaceIsFull,
  isMaking,
  newWidgetId,
  type HomeWidgetRecord,
} from "./homeLayoutModel";
import { SpaceSelect } from "./HomeSpacePanes";
import { useReaderHomeLayout } from "./useReaderHomeLayout";

type UiPart = Extract<ChatMessagePart, { kind: "dynamic-ui" }>;

export type HomeWidgetAwaitingContext = {
  readonly conversationId?: string | undefined;
  readonly delegatedTaskIds?: ReadonlySet<string> | undefined;
  readonly requestIds?: ReadonlySet<string> | undefined;
};

/** Thread-level shared awaiting context computed once per transcript in `useConversationThread`. */
export const ThreadHomeWidgetAwaitingContext = createContext<
  HomeWidgetAwaitingContext | undefined
>(undefined);

function isAwaitingWidgetInConversation(
  w: HomeWidgetRecord,
  conversationId: string | undefined
): boolean {
  return (
    w.removedAt === undefined &&
    isMaking(w) &&
    !w.asked?.failed &&
    w.asked?.conversationId === conversationId
  );
}

/**
 * Mirrors `widgetAnswer` (`widgetRequest.ts:174-184`): collects in-flight Home widget
 * request message IDs (excluding failed or needs-input placeholders) and any delegated
 * subtask conversation IDs spawned by replies to those requests, strictly scoped to
 * `conversationId` (`undefined` for Home chat).
 */
export function buildHomeWidgetAwaitingContext(
  widgets: readonly HomeWidgetRecord[],
  messages: readonly ChatMessage[],
  conversationId?: string
): HomeWidgetAwaitingContext | undefined {
  const making = widgets.filter((w) =>
    isAwaitingWidgetInConversation(w, conversationId)
  );
  if (making.length === 0) return undefined;

  const requestIds = new Set<string>();
  const requestIndices: number[] = [];
  for (const w of making) {
    if (w.askedBy) requestIds.add(w.askedBy);
    const req = w.asked?.request;
    if (req) {
      const idx = messages.findIndex(
        (m) => m.role === "user" && m.clientRequestId === req
      );
      if (idx >= 0) {
        requestIds.add(messages[idx]!.messageId);
        requestIndices.push(idx);
      }
    }
  }
  if (requestIds.size === 0) return undefined;

  const delegatedTaskIds = new Set<string>();
  for (const idx of requestIndices) {
    const reqId = messages[idx]!.messageId;
    for (let i = idx + 1; i < messages.length; i += 1) {
      const msg = messages[i]!;
      if (msg.role === "user") continue;
      const answers =
        msg.sourceMessageIds?.includes(reqId) ||
        msg.replyToMessageId === reqId ||
        msg.threadRootMessageId === reqId;
      if (answers) {
        for (const task of msg.createdTasks ?? []) {
          delegatedTaskIds.add(task.conversationId);
        }
      }
    }
  }

  return {
    conversationId,
    delegatedTaskIds: delegatedTaskIds.size > 0 ? delegatedTaskIds : undefined,
    requestIds,
  };
}

/**
 * Pure check for whether a Dynamic UI part should be hidden in the chat stream:
 * - Already pinned to a Home Space: matches strictly by `uiRef` / `contentId` when either
 *   is present (never cross-hiding sibling widgets in the same message), falling back to
 *   `part.messageId` only when both `uiRef` and `contentId` are absent; or
 * - Belongs to an assistant reply (direct or delegated subtask `originTaskId`) for an
 *   active in-flight `making` Home widget request turn (excluding `failed` / `needs`).
 */
export function isDynamicUiHiddenInChat(
  part: UiPart,
  widgets: readonly HomeWidgetRecord[],
  message?: Pick<
    ChatMessage,
    "messageId" | "replyToMessageId" | "sourceMessageIds" | "threadRootMessageId"
  >,
  findRequestMessageId?: (clientRequestId: string) => string | undefined,
  awaitingContext?: HomeWidgetAwaitingContext
): boolean {
  const hasIdentity = Boolean(part.uiRef || part.contentId);
  const pinned = widgets.some(
    (w) =>
      w.removedAt === undefined &&
      (hasIdentity
        ? (Boolean(part.uiRef) && w.ui?.part.uiRef === part.uiRef) ||
          (Boolean(part.contentId) && w.ui?.part.contentId === part.contentId)
        : Boolean(part.messageId) && w.ui?.part.messageId === part.messageId)
  );
  if (pinned) return true;

  const making = widgets.filter(
    (w) =>
      w.removedAt === undefined &&
      isMaking(w) &&
      !w.asked?.failed &&
      (awaitingContext === undefined ||
        w.asked?.conversationId === awaitingContext.conversationId)
  );
  if (making.length === 0) return false;

  const requestIds = new Set<string>(awaitingContext?.requestIds);
  for (const w of making) {
    if (w.askedBy) requestIds.add(w.askedBy);
    if (w.asked?.request && findRequestMessageId) {
      const reqMsgId = findRequestMessageId(w.asked.request);
      if (reqMsgId) requestIds.add(reqMsgId);
    }
  }
  if (requestIds.size === 0) return false;

  if (part.originTaskId && awaitingContext?.delegatedTaskIds?.has(part.originTaskId)) {
    return true;
  }

  if (message) {
    if (
      (message.replyToMessageId && requestIds.has(message.replyToMessageId)) ||
      (message.threadRootMessageId && requestIds.has(message.threadRootMessageId)) ||
      message.sourceMessageIds?.some((id) => requestIds.has(id))
    ) {
      return true;
    }
  }
  return Boolean(part.messageId && requestIds.has(part.messageId));
}

/**
 * Strict whitelist check: whether an assistant message has zero visible content left
 * in the chat stream because it contains only hidden Home-pinned/awaited `dynamic-ui`
 * parts (and optional blank markdown) with no attachments, refs, createdTasks, display
 * extras, threadSummary, or anchored AgentRequest cards.
 */
export function isHiddenWidgetOnlyAssistantMessage(
  message: ChatMessage,
  widgets: readonly HomeWidgetRecord[],
  options?: HomeWidgetAwaitingContext & {
    readonly anchoredMessageIds?: ReadonlySet<string> | undefined;
    readonly findRequestMessageId?:
      | ((clientRequestId: string) => string | undefined)
      | undefined;
  }
): boolean {
  if (message.role !== "assistant") return false;
  if (options?.anchoredMessageIds?.has(message.messageId)) return false;
  if ((message.attachments?.length ?? 0) > 0) return false;
  if ((message.refs?.length ?? 0) > 0) return false;
  if ((message.createdTasks?.length ?? 0) > 0) return false;
  if ((message.display?.texts?.length ?? 0) > 0) return false;
  if ((message.display?.quotes?.length ?? 0) > 0) return false;
  if (message.threadSummary) return false;

  const parts = message.parts;
  if (!parts || parts.length === 0) return false;

  let hasHiddenWidget = false;
  for (const part of parts) {
    if (part.kind === "dynamic-ui") {
      if (
        !isDynamicUiHiddenInChat(
          part,
          widgets,
          message,
          options?.findRequestMessageId,
          options
        )
      ) {
        return false;
      }
      hasHiddenWidget = true;
    } else if (part.kind === "markdown") {
      if (part.text.trim().length > 0) return false;
    } else {
      return false;
    }
  }
  return hasHiddenWidget;
}

/**
 * Source-level visible message projection for `useConversationThread`: filters out
 * pure-hidden-widget assistant messages BEFORE `buildConversationLayout` and
 * `messageRelationships` so timestamps, spacing, and consecutive assistant group
 * avatars remain intact. Short-circuits with zero Home layout subscription when no
 * message in the transcript contains a `dynamic-ui` part.
 */
export function useVisibleHomeMessages(
  messages: ChatMessage[],
  {
    anchoredTails,
    conversationId,
    live,
    workspaceId,
  }: {
    readonly anchoredTails?: readonly AnchoredTail[] | undefined;
    readonly conversationId?: string | undefined;
    readonly live: boolean;
    readonly workspaceId: string;
  }
): {
  readonly awaitingContext: HomeWidgetAwaitingContext | undefined;
  readonly hiddenMessageIds: ReadonlySet<string> | undefined;
  readonly messages: ChatMessage[];
} {
  const hasDynamicUi = useMemo(
    () =>
      live &&
      messages.some(
        (m) =>
          m.role === "assistant" && m.parts?.some((part) => part.kind === "dynamic-ui")
      ),
    [live, messages]
  );
  const auth = useContext(CommaAuthContext);
  const { layout } = useReaderHomeLayout(
    hasDynamicUi ? workspaceId : undefined,
    hasDynamicUi ? auth?.userId : undefined
  );
  const loaded = useHomeLayoutLoaded(layout);
  const { widgets } = useHomeLayout(layout);
  const agentRequestCards = useContext(AgentRequestCardsContext);

  return useMemo(() => {
    if (!hasDynamicUi || !auth?.userId || !loaded) {
      return {
        awaitingContext: undefined,
        hiddenMessageIds: undefined,
        messages,
      };
    }
    let anchoredMessageIds: Set<string> | undefined;
    if (anchoredTails) {
      for (const tail of anchoredTails) {
        if (tail.messageId) {
          anchoredMessageIds ??= new Set<string>();
          anchoredMessageIds.add(tail.messageId);
        }
      }
    }
    if (agentRequestCards) {
      for (const [msgId, reqs] of agentRequestCards.byReply) {
        if (reqs.length > 0) {
          anchoredMessageIds ??= new Set<string>();
          anchoredMessageIds.add(msgId);
        }
      }
    }
    const awaitingContext = buildHomeWidgetAwaitingContext(
      widgets,
      messages,
      conversationId
    );
    let filtered: ChatMessage[] | undefined;
    let hiddenMessageIds: Set<string> | undefined;
    for (let i = 0; i < messages.length; i += 1) {
      const msg = messages[i]!;
      const hidden = isHiddenWidgetOnlyAssistantMessage(msg, widgets, {
        ...awaitingContext,
        anchoredMessageIds,
      });
      if (hidden) {
        filtered ??= messages.slice(0, i);
        hiddenMessageIds ??= new Set<string>();
        hiddenMessageIds.add(msg.messageId);
      } else if (filtered) {
        filtered.push(msg);
      }
    }
    return {
      awaitingContext,
      hiddenMessageIds,
      messages: filtered ?? messages,
    };
  }, [
    agentRequestCards,
    anchoredTails,
    auth?.userId,
    conversationId,
    hasDynamicUi,
    loaded,
    messages,
    widgets,
  ]);
}

/**
 * Returns the set of `message.parts` indices for `dynamic-ui` parts hidden by Home.
 * Short-circuits without subscribing to Home layout when the message has no `dynamic-ui` parts.
 */
export function useHiddenDynamicUiIndices(
  message: ChatMessage | undefined,
  live: boolean,
  workspaceId: string
): ReadonlySet<number> | undefined {
  const hasDynamicUi = Boolean(
    live && message?.parts?.some((p) => p.kind === "dynamic-ui")
  );
  const auth = useContext(CommaAuthContext);
  const { layout } = useReaderHomeLayout(
    hasDynamicUi ? workspaceId : undefined,
    hasDynamicUi ? auth?.userId : undefined
  );
  const loaded = useHomeLayoutLoaded(layout);
  const { widgets } = useHomeLayout(layout);
  const findRequestMessageId = useContext(ThreadRequestMessageIdContext);
  const awaitingContext = useContext(ThreadHomeWidgetAwaitingContext);

  return useMemo(() => {
    if (!hasDynamicUi || !message?.parts || !auth?.userId || !loaded) return undefined;
    let hidden: Set<number> | undefined;
    message.parts.forEach((part, index) => {
      if (
        part.kind === "dynamic-ui" &&
        isDynamicUiHiddenInChat(
          part,
          widgets,
          message,
          findRequestMessageId,
          awaitingContext
        )
      ) {
        hidden ??= new Set<number>();
        hidden.add(index);
      }
    });
    return hidden;
  }, [
    auth?.userId,
    awaitingContext,
    findRequestMessageId,
    hasDynamicUi,
    loaded,
    message,
    widgets,
  ]);
}

/**
 * Single primary stage for Dynamic UI parts in the chat stream:
 * when the part is already pinned to a Home Space or belongs to an in-flight Home widget
 * request turn, render nothing in the chat stream (no receipt pill).
 */
export function HomeDynamicUiSlot({
  children,
  groupId,
  live,
  message,
  part,
  workspaceId,
}: {
  children: ReactNode;
  groupId: string;
  live: boolean;
  message?: ChatMessage | undefined;
  part: UiPart;
  workspaceId: string;
}) {
  const auth = useContext(CommaAuthContext);
  const { layout } = useReaderHomeLayout(workspaceId, auth?.userId);
  const loaded = useHomeLayoutLoaded(layout);
  if (!live || !auth?.userId || !loaded) return <>{children}</>;
  return (
    <HomeDynamicUiSlotLoaded
      groupId={groupId}
      layout={layout}
      message={message}
      part={part}
    >
      {children}
    </HomeDynamicUiSlotLoaded>
  );
}

function HomeDynamicUiSlotLoaded({
  children,
  groupId,
  layout,
  message,
  part,
}: {
  children: ReactNode;
  groupId: string;
  layout: HomeLayoutAdapter;
  message?: ChatMessage | undefined;
  part: UiPart;
}) {
  const { widgets } = useHomeLayout(layout);
  const findRequestMessageId = useContext(ThreadRequestMessageIdContext);
  const awaitingContext = useContext(ThreadHomeWidgetAwaitingContext);
  const [row, setRow] = useState<HTMLElement | null>(null);
  if (
    isDynamicUiHiddenInChat(
      part,
      widgets,
      message,
      findRequestMessageId,
      awaitingContext
    )
  ) {
    return null;
  }
  return (
    <>
      <WidgetActionsRowContext value={row}>{children}</WidgetActionsRowContext>
      <div className="comma-widget-actions">
        <div className="contents" ref={setRow} />
        <AddPage groupId={groupId} layout={layout} part={part} />
      </div>
    </>
  );
}

/** A page to look at stays in the chat until the reader wants it on Home, in the Space they are in or another. */
export function AddToHome({
  workspaceId,
  ...page
}: {
  groupId: string;
  part: UiPart;
  workspaceId: string;
}) {
  const auth = useContext(CommaAuthContext);
  const { layout } = useReaderHomeLayout(workspaceId, auth?.userId);
  // Until then Home cannot say what is already pinned.
  const loaded = useHomeLayoutLoaded(layout);
  return auth?.userId && loaded ? <AddPage {...page} layout={layout} /> : null;
}

function AddPage({
  groupId,
  layout,
  part,
}: {
  groupId: string;
  layout: HomeLayoutAdapter;
  part: UiPart;
}) {
  const messages = useCommaMessages();
  const source = useContext(ThreadFileSourceContext);
  const client = useCoreIfAny();
  const conversationId = part.conversationId || source?.conversationId || "";
  const { value: loadedUi } = useTopic(
    client && conversationId && part.messageId
      ? {
          topic: "dynamicUi",
          group: groupId,
          conversation: conversationId,
          message: part.messageId,
          index: String(part.attachmentIndex),
          read: "0",
        }
      : null
  );
  const uiPayload =
    loadedUi?.status === "ready" &&
    loadedUi.ui &&
    typeof loadedUi.ui === "object" &&
    !Array.isArray(loadedUi.ui)
      ? (loadedUi.ui as Record<string, unknown>)
      : undefined;
  const { activeSpaceId, spaces, widgets } = useHomeLayout(layout);
  const [chosen, setChosen] = useState<string>();
  const isThis = ({ removedAt, ui }: HomeWidgetRecord) =>
    removedAt === undefined &&
    ((Boolean(part.uiRef) && ui?.part.uiRef === part.uiRef) ||
      (Boolean(part.contentId) && ui?.part.contentId === part.contentId));
  // Only hide cards whose `ui_ref` or `content_id` is already standing on Home.
  if (widgets.some(isThis)) return null;
  const space =
    spaces.find(({ id }) => id === chosen) ??
    spaces.find(({ id }) => id === activeSpaceId) ??
    spaces[0]!;
  const add = () => {
    const name = space.name || messages.nav_home();
    if (homeSpaceIsFull(layout.state(), space.id)) {
      toast.error(messages.home_widget_space_full({ space: name }), {
        id: "home-layout",
      });
      return;
    }
    const id = newWidgetId();
    const title = part.title ?? messages.home_widget_menu();
    layout.dispatch({
      type: "widget.add",
      widget: {
        id,
        spaceId: space.id,
        kind: "custom_ui",
        size: "large",
        title,
        ui: {
          groupId,
          part: {
            ...part,
            conversationId,
          },
          ...(uiPayload ? { payload: uiPayload } : {}),
        },
      },
    });
    toast(
      () =>
        messages.home_widget_added({
          title: part.title ?? messages.home_widget_menu(),
          space: space.name || messages.nav_home(),
        }),
      {
        id: "home-layout",
        actions: [
          {
            label: () => messages.home_review_undo(),
            onPress: () =>
              layout.dispatch({ type: "widget.remove", id, at: uiClock.now() }),
          },
        ],
      }
    );
  };
  const targetName = space.name || messages.nav_home();
  const homeName = messages.nav_home();
  const split = spaces.length > 1;
  const addLabel =
    split && targetName !== homeName
      ? messages.home_widget_add_to_space({ space: targetName })
      : messages.home_widget_add_to_home();
  return (
    <div className="comma-widget-to-home" data-split={split ? "true" : undefined}>
      <button className="comma-widget-to-home-action" onClick={add} type="button">
        <SquareGridCircleIcon aria-hidden />
        <span className="comma-widget-to-home-label">{addLabel}</span>
      </button>
      {split ? (
        <>
          <span aria-hidden className="comma-widget-to-home-divider" />
          <SpaceSelect
            onChange={setChosen}
            spaceId={space.id}
            spaces={spaces}
            trigger="chevron"
          />
        </>
      ) : null}
    </div>
  );
}
