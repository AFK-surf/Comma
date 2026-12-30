import type { ConversationChannelState } from "@comma/core/chat";
import { uiClock } from "@comma/ui/clock";
import type { HomeLayoutAdapter } from "./homeLayoutAdapter";
import {
  isMaking,
  type HomeDynamicUiPart,
  type HomeLayoutAction,
  type HomeWidgetAsk,
  type HomeWidgetRecord,
} from "./homeLayoutModel";
import type { HomeWidgetSize } from "./widgetGrid";

/** What of a chat says how a request goes. */
export type WidgetChat = Pick<ConversationChannelState, "messages"> & {
  readonly pending: readonly Pick<
    ConversationChannelState["pending"][number],
    "clientRequestId" | "status"
  >[];
  readonly awaitingReply?: boolean | undefined;
  readonly locallyAwaitingReply?: boolean | undefined;
  readonly assistantDraft?: ConversationChannelState["assistantDraft"] | undefined;
  readonly reply?: ConversationChannelState["reply"] | undefined;
  readonly errorKind?: ConversationChannelState["errorKind"] | undefined;
  readonly taskTurnFailed?: ConversationChannelState["taskTurnFailed"] | undefined;
  /** Conversation IDs of spawned Tasks that are still actively running. */
  readonly activeTaskIds?: ReadonlySet<string> | undefined;
};
type ChatMessage = WidgetChat["messages"][number];

/**
 * A widget the reader asked for stands on Home from the moment they ask as a
 * server-backed `phase: "working"` placeholder (`hwg_<uuid>`), and the page
 * Comma makes fills it in-place via `home.widget.pin(widget_id)`.
 */

/** Hard fallback ceiling if a turn never reports settlement. */
export const widgetAskLimit = 15 * 60 * 1000;

/** Sends a message to Comma, under the id and target widget context given. */
export type SendToComma = (
  text: string,
  options?: {
    readonly clientRequestId: string;
    readonly targetWidgetId?: string | undefined;
    readonly attachedTexts?:
      | readonly { readonly source?: string; readonly text: string }[]
      | undefined;
  }
) => unknown;

/** A request of its own, each time something is asked. */
export const newWidgetRequest = () => globalThis.crypto.randomUUID();

export const askedWidget = (
  id: string,
  spaceId: string,
  asked: HomeWidgetAsk,
  title = asked.text
): HomeWidgetRecord => ({
  id,
  spaceId,
  kind: "custom_ui",
  size: "large",
  title,
  asked,
  kept: true,
});

export const NEW_WIDGET_COMMAND_ID = "new-widget";
export const NEW_WIDGET_COMMAND_PREFIX = `/${NEW_WIDGET_COMMAND_ID} `;

/** Context entry tagging a chat request with the target Home widget id. */
export const widgetTargetAttachedText = (id: string) => ({
  source: "home_widget",
  text: `target_widget_id: ${id}`,
});

/**
 * Context entry tagging a New widget chat request with `target_widget_id` and
 * hidden target Space routing metadata (`target_space_id`, `target_space_name`)
 * so the user bubble stays concise (`New widget` pill + user's own words).
 */
export const widgetCreateAttachedText = ({
  id,
  spaceId,
  spaceName,
}: {
  readonly id: string;
  readonly spaceId?: string | undefined;
  readonly spaceName?: string | undefined;
}) => {
  const lines = [`target_widget_id: ${id}`, "widget_action: create"];
  const cleanSpaceId = sanitizeWidgetMetaLine(spaceId);
  const cleanSpaceName = sanitizeWidgetMetaLine(spaceName);
  if (cleanSpaceId) lines.push(`target_space_id: ${cleanSpaceId}`);
  if (cleanSpaceName) lines.push(`target_space_name: ${cleanSpaceName}`);
  return {
    source: "home_widget",
    text: lines.join("\n"),
  };
};

const LEGACY_NEW_WIDGET_EN_COLON = /^New widget for [^:\n]+:\s*/i;
const LEGACY_NEW_WIDGET_EN_SPACE = /^New widget for \S+\s+/i;
const LEGACY_NEW_WIDGET_ZH = /^新建小组件，放在「[^」\n]+」：\s*/u;

/**
 * Normalizes historical New widget messages (`"New widget for {space}: {text}"`,
 * `"New widget for {space} {text}"`, or Chinese `"新建小组件，放在「{space}」：{text}"`)
 * into the canonical `"/new-widget {text}"` command-tag form so legacy and new
 * messages render with the exact same inline `New widget` pill inside the bubble.
 */
export function normalizeLegacyNewWidgetText(
  text: string,
  hasHomeWidgetAttached = false
): string {
  if (!text) return text;
  if (LEGACY_NEW_WIDGET_EN_COLON.test(text)) {
    return `${NEW_WIDGET_COMMAND_PREFIX}${text.replace(LEGACY_NEW_WIDGET_EN_COLON, "")}`;
  }
  if (LEGACY_NEW_WIDGET_ZH.test(text)) {
    return `${NEW_WIDGET_COMMAND_PREFIX}${text.replace(LEGACY_NEW_WIDGET_ZH, "")}`;
  }
  if (hasHomeWidgetAttached && LEGACY_NEW_WIDGET_EN_SPACE.test(text)) {
    return `${NEW_WIDGET_COMMAND_PREFIX}${text.replace(LEGACY_NEW_WIDGET_EN_SPACE, "")}`;
  }
  return text;
}

export interface HomeWidgetReplyPreviewMeta {
  readonly widgetId: string;
  readonly title: string;
  readonly kind: string;
  readonly subtitle: string;
  readonly size?: HomeWidgetSize | undefined;
}

const sanitizeWidgetMetaLine = (value: string | undefined) =>
  (value ?? "").replace(/[\r\n\t]+/g, " ").trim();

/** Normalized kind tag carried in widget reply preview metadata (aligned with Pion). */
export function widgetPreviewKind(
  widget: Pick<HomeWidgetRecord, "kind" | "builtin">
): string {
  if (widget.kind === "builtin") {
    return widget.builtin === "collabs" ? "collabs" : "meetings";
  }
  if (widget.kind === "loop_ui" || widget.kind === "schedule_ui") {
    return "loop";
  }
  return "custom_ui";
}

/**
 * Context entry tagging a widget reply chat request with `target_widget_id`
 * plus snapshot preview metadata (`widget_action: reply`, `widget_title`,
 * `widget_kind`, optional `widget_subtitle`) so the sent message renders a
 * quote-style card preview across reloads and even if the widget is removed.
 */
export const widgetReplyAttachedText = ({
  id,
  kind,
  size,
  subtitle,
  title,
}: {
  readonly id: string;
  readonly title?: string | undefined;
  readonly kind?: string | undefined;
  readonly subtitle?: string | undefined;
  readonly size?: HomeWidgetSize | undefined;
}) => {
  const lines = [`target_widget_id: ${id}`, "widget_action: reply"];
  const cleanTitle = sanitizeWidgetMetaLine(title);
  const cleanKind = sanitizeWidgetMetaLine(kind);
  const cleanSubtitle = sanitizeWidgetMetaLine(subtitle);
  if (cleanTitle) lines.push(`widget_title: ${cleanTitle}`);
  if (cleanKind) lines.push(`widget_kind: ${cleanKind}`);
  if (cleanSubtitle) lines.push(`widget_subtitle: ${cleanSubtitle}`);
  if (size === "medium" || size === "large") lines.push(`widget_size: ${size}`);
  return {
    source: "home_widget",
    text: lines.join("\n"),
  };
};

/**
 * Parse a `home_widget` attached text entry into widget reply preview metadata.
 * Matches structured `widget_action: reply` entries; returns `undefined` for
 * New widget / Refresh / legacy target-only entries so internal markers stay hidden.
 */
export function parseHomeWidgetReplyAttachedText(attached: {
  readonly source?: string | undefined;
  readonly text: string;
}): HomeWidgetReplyPreviewMeta | undefined {
  if (attached.source !== "home_widget") return undefined;
  let widgetId = "";
  let action = "";
  let title = "";
  let kind = "";
  let subtitle = "";
  let size: HomeWidgetSize | undefined;
  for (const rawLine of attached.text.split("\n")) {
    const line = rawLine.trim();
    if (line.startsWith("target_widget_id:")) {
      widgetId = line.slice("target_widget_id:".length).trim();
    } else if (line.startsWith("widget_action:")) {
      action = line.slice("widget_action:".length).trim();
    } else if (line.startsWith("widget_title:")) {
      title = line.slice("widget_title:".length).trim();
    } else if (line.startsWith("widget_kind:")) {
      kind = line.slice("widget_kind:".length).trim();
    } else if (line.startsWith("widget_subtitle:")) {
      subtitle = line.slice("widget_subtitle:".length).trim();
    } else if (line.startsWith("widget_size:")) {
      const parsedSize = line.slice("widget_size:".length).trim();
      if (parsedSize === "medium" || parsedSize === "large") {
        size = parsedSize;
      } else if (parsedSize === "small" || parsedSize === "regular") {
        size = "small";
      }
    }
  }
  if (!widgetId || action !== "reply") return undefined;
  return size
    ? { widgetId, title, kind, subtitle, size }
    : { widgetId, title, kind, subtitle };
}

/**
 * Returns true iff the assistant message at `assistantIndex` responds to a
 * user turn tagged with a `home_widget` attached text. Normal conversation
 * turns that happen to include inline `dynamic-ui` parts must NOT match.
 */
export function isHomeWidgetAssistantTurn(
  messages: readonly {
    readonly role?: string | undefined;
    readonly display?:
      | {
          readonly texts?:
            | readonly { readonly source?: string | undefined }[]
            | undefined;
        }
      | undefined;
  }[],
  assistantIndex: number
): boolean {
  for (let j = assistantIndex - 1; j >= 0; j -= 1) {
    const prev = messages[j];
    if (prev?.role === "user") {
      return prev.display?.texts?.some((t) => t.source === "home_widget") === true;
    }
  }
  return false;
}

/** Sends what the widget stands for, including `target_widget_id` and hidden Space routing metadata. */
export function sendWidgetRequest(
  layout: HomeLayoutAdapter,
  id: string,
  { request, sent }: HomeWidgetAsk,
  send: SendToComma,
  space?: { readonly id?: string | undefined; readonly name?: string | undefined }
) {
  const failed = () => layout.dispatch({ type: "widget.failed", id, request });
  try {
    Promise.resolve(
      send(sent, {
        clientRequestId: request,
        targetWidgetId: id,
        attachedTexts: [
          space
            ? widgetCreateAttachedText({
                id,
                spaceId: space.id,
                spaceName: space.name,
              })
            : widgetTargetAttachedText(id),
        ],
      })
    ).catch(failed);
  } catch {
    failed();
  }
}

/** Puts the `phase: "working"` placeholder on Home, then asks Comma to fill it. */
export function askForWidget(
  layout: HomeLayoutAdapter,
  id: string,
  spaceId: string,
  asked: HomeWidgetAsk,
  send: SendToComma,
  spaceName?: string
) {
  layout.dispatch({ type: "widget.add", widget: askedWidget(id, spaceId, asked) });
  layout.dispatch({ type: "space.activate", id: spaceId });
  sendWidgetRequest(layout, id, asked, send, { id: spaceId, name: spaceName });
}

/** Asks for one that stands already: once more, or now that what it waited for is there. */
export function askWidgetAgain(
  layout: HomeLayoutAdapter,
  id: string,
  asked: HomeWidgetAsk,
  send: SendToComma
) {
  const request = newWidgetRequest();
  layout.dispatch({ type: "widget.ask", id, at: uiClock.now(), request });
  sendWidgetRequest(layout, id, { ...asked, request }, send);
}

const cardOf = (message: ChatMessage): HomeDynamicUiPart | undefined =>
  message.parts?.find((part): part is HomeDynamicUiPart => part.kind === "dynamic-ui");

const requestOf = ({ request }: HomeWidgetAsk, messages: readonly ChatMessage[]) =>
  messages.find(
    (message) => message.role === "user" && message.clientRequestId === request
  );

/** Where one request stands in the chat: its page, a failure (including Turn terminal convergence), or nothing yet. */
export function widgetAnswer(
  asked: HomeWidgetAsk,
  chat: WidgetChat
): {
  readonly request?: ChatMessage | undefined;
  readonly page?: HomeDynamicUiPart | undefined;
  readonly failed?: boolean | undefined;
} {
  const { messages, pending } = chat;
  if (
    pending.some(
      ({ clientRequestId, status }) =>
        status === "failed" && clientRequestId === asked.request
    )
  )
    return { failed: true };
  const request = requestOf(asked, messages);
  if (!request) return {};

  const tasks = new Set<string>();
  let hasAnswerReply = false;
  for (const message of messages.slice(messages.indexOf(request) + 1)) {
    if (message.role === "user") continue;
    const answers =
      message.sourceMessageIds?.includes(request.messageId) ||
      message.replyToMessageId === request.messageId ||
      message.threadRootMessageId === request.messageId;
    if (answers) {
      hasAnswerReply = true;
      for (const task of message.createdTasks ?? []) tasks.add(task.conversationId);
    }
    const page = cardOf(message);
    if (page && (answers || (page.originTaskId && tasks.has(page.originTaskId))))
      return { request, page };
  }

  // Turn terminal convergence: when Router is idle/failed and no derived createdTask
  // is actively running, converge immediately to failed/retryable instead of spinning 15m.
  const routerFailed =
    chat.reply?.failed === true ||
    chat.reply?.timedOut === true ||
    Boolean(chat.errorKind) ||
    Boolean(chat.taskTurnFailed);
  const routerIdle =
    !chat.awaitingReply &&
    !chat.locallyAwaitingReply &&
    !chat.assistantDraft &&
    !(
      chat.reply?.coming ||
      chat.reply?.thinking ||
      chat.reply?.streaming ||
      chat.reply?.working
    );

  const hasActiveCreatedTask =
    tasks.size > 0 &&
    (chat.activeTaskIds
      ? [...tasks].some((taskId) => chat.activeTaskIds!.has(taskId))
      : true);

  if ((routerFailed || (routerIdle && hasAnswerReply)) && !hasActiveCreatedTask) {
    return { request, failed: true };
  }

  return { request };
}

/** What the chat, and what stands on Home, now say of the widgets being made. */
export function widgetAnswers(
  widgets: readonly HomeWidgetRecord[],
  chat: WidgetChat & {
    readonly groupId: string;
    /** The Task's conversation; Home's chat has none. */
    readonly conversationId?: string | undefined;
  },
  now: number
): HomeLayoutAction[] {
  return widgets.flatMap((widget): HomeLayoutAction[] => {
    const { asked, id } = widget;
    if (!asked || !isMaking(widget)) return [];
    if (asked.conversationId !== chat.conversationId) return [];
    const { failed, page, request } = widgetAnswer(asked, chat);
    const taken =
      request &&
      widgets.find(
        (other) =>
          other.id !== id &&
          other.removedAt === undefined &&
          other.askedBy === request.messageId
      );
    if (taken) return [{ type: "widget.taken", id, by: taken.id }];
    if (page)
      return [
        {
          type: "widget.made",
          id,
          ui: { part: page, groupId: chat.groupId },
          askedBy: request?.messageId,
        },
      ];
    const late = now - asked.at >= widgetAskLimit;
    return (failed || late) && !asked.failed
      ? [{ type: "widget.failed", id, request: asked.request }]
      : [];
  });
}
