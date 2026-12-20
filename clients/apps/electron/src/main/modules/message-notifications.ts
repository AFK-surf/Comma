// Main's part of message notifications: the system banners and the app icon's badge. The client core says which
// messages get a banner and words it (`chatAppended`: title, body, reply placeholder); Main shows them while the
// person is away from Comma and its notification settings allow, and acts on a banner's click and reply.
import type { ChatTarget } from "@comma/chat-contract";
import type {
  ChatAppendedValue,
  TaskRequestIncoming,
  TaskRequestsValue,
} from "@comma/core/contract";
import { messages, type CommaLocale } from "@comma/i18n";

const TASK_REQUEST_BODY_LIMIT = 160;
const REQUEST_NOTIFICATION_SOUND = "request.wav";
const CHAT_NOTIFICATION_GROUP_PREFIX = "comma:chat:";
const CHAT_THREAD_NOTIFICATION_ID_PREFIX = "comma:chat-thread:";
const TASK_REQUEST_NOTIFICATION_ID_PREFIX = "comma:task-request:";
export const TASK_REQUEST_NOTIFICATION_GROUP_ID = "comma:task-requests";
export const ROUTER_NOTIFICATION_ROUTE = "/?router=expanded";

export function routerNotificationRoute(target: {
  workspaceId: string;
  threadRootMessageId?: string;
  messageId?: string;
}): string {
  if (!target.threadRootMessageId) return ROUTER_NOTIFICATION_ROUTE;
  const base = `/?thread=${encodeURIComponent(target.threadRootMessageId)}&workspace=${encodeURIComponent(target.workspaceId)}`;
  return target.messageId && target.messageId !== target.threadRootMessageId
    ? `${base}&message=${encodeURIComponent(target.messageId)}`
    : base;
}

export function taskRequestNotificationRoute(requestId: string): string {
  return `/inbox/request/${encodeURIComponent(requestId)}`;
}

export function encodeMessageNotificationGroupId(target: ChatTarget): string {
  return `${CHAT_NOTIFICATION_GROUP_PREFIX}${encodeURIComponent(target.workspaceId)}:${encodeURIComponent(target.groupId)}:${encodeURIComponent(target.conversationId)}`;
}

export function encodeMessageNotificationThreadId(
  threadRootMessageId: string,
  messageId: string
): string {
  return `${CHAT_THREAD_NOTIFICATION_ID_PREFIX}${encodeURIComponent(threadRootMessageId)}:${encodeURIComponent(messageId)}`;
}

export function encodeTaskRequestNotificationId(requestId: string): string {
  return `${TASK_REQUEST_NOTIFICATION_ID_PREFIX}${encodeURIComponent(requestId)}`;
}

export function decodeRestoredNotificationClick({
  groupId,
  id,
}: {
  groupId?: string | undefined;
  id?: string | undefined;
}): MessageNotificationEmission | undefined {
  if (id?.startsWith(TASK_REQUEST_NOTIFICATION_ID_PREFIX)) {
    const encodedId = id.slice(TASK_REQUEST_NOTIFICATION_ID_PREFIX.length);
    try {
      const requestId = decodeURIComponent(encodedId);
      if (requestId) return { requestId, type: "task-request-clicked" };
    } catch {
      return undefined;
    }
  }
  if (groupId?.startsWith(CHAT_NOTIFICATION_GROUP_PREFIX)) {
    const parts = groupId.slice(CHAT_NOTIFICATION_GROUP_PREFIX.length).split(":");
    if (parts.length !== 3) return undefined;
    try {
      const [workspaceId, targetGroupId, conversationId] = parts.map((part) =>
        decodeURIComponent(part)
      );
      if (workspaceId && targetGroupId && conversationId) {
        const target: Extract<
          MessageNotificationEmission,
          { type: "clicked" }
        >["target"] = {
          conversationId,
          groupId: targetGroupId,
          workspaceId,
        };
        if (id?.startsWith(CHAT_THREAD_NOTIFICATION_ID_PREFIX)) {
          const threadParts = id
            .slice(CHAT_THREAD_NOTIFICATION_ID_PREFIX.length)
            .split(":");
          if (threadParts.length === 2) {
            try {
              const [threadRootMessageId, messageId] = threadParts.map((part) =>
                decodeURIComponent(part)
              );
              if (threadRootMessageId && messageId) {
                target.threadRootMessageId = threadRootMessageId;
                target.messageId = messageId;
              }
            } catch {
              // Malformed thread id falls back to the base conversation target.
            }
          }
        }
        return {
          target,
          type: "clicked",
        };
      }
    } catch {
      return undefined;
    }
  }
  return undefined;
}

export interface MessageNotificationShowInput {
  body: string;
  /** Groups related banners in Notification Center and carries routing metadata across restarts. */
  groupId?: string | undefined;
  /** Stable identifier for the banner in Notification Center. */
  id?: string | undefined;
  onClick: () => void;
  onReply?: ((text: string) => void) | undefined;
  /** Whether the banner carries Comma's sound; the OS switch still applies. */
  playSound: boolean;
  replyPlaceholder?: string | undefined;
  /** Route to boot the main window on if clicking the banner has to recreate it. */
  route?: string | undefined;
  /** Sound filename inside the app bundle's Resources; defaults to notification.wav. */
  sound?: string | undefined;
  title: string;
}

export interface RestoredMessageNotification {
  groupId: string;
  id: string;
}

export interface RestoredMessageNotificationAction {
  /** Forces navigation even when the main window is already open (legacy banners without an IPC target). */
  navigateExisting?: boolean | undefined;
  /** Invoked once the main window is open. */
  onOpened?: (() => void) | undefined;
  /** Sends an inline reply submitted from a restored Router banner. */
  onReply?: ((text: string) => void) | undefined;
  /** Route to load if the main window must be recreated or navigated directly. */
  route: string;
}

export interface MessageNotificationsPlatform {
  /**
   * Cancels banners still awaiting delivery immediately and schedules removal
   * of already-delivered banners after the click grace window.
   */
  dismissAll(): void;
  isAppFocused(): boolean;
  isSupported(): boolean;
  /** Fires whenever a Comma window comes to the foreground; returns the unsubscribe. */
  onAppFocused(listener: () => void): () => void;
  /**
   * Re-attaches click handlers to delivered banners left in Notification Center
   * from a previous launch (after a crash, force-quit, or update).
   */
  restoreDelivered?(
    onClick: (
      notification: RestoredMessageNotification
    ) => RestoredMessageNotificationAction
  ): Promise<void>;
  /**
   * Shows the count on the app icon; zero clears it. The OS applies the
   * user's "Badge application icon" switch.
   */
  setBadgeCount(count: number): void;
  /** Resolves with whether the OS took the banner. */
  show(input: MessageNotificationShowInput): Promise<boolean>;
}

export interface MessageNotificationsPreferences {
  notificationSound: boolean;
  notifyRouterMessages: boolean;
  requestSound?: boolean | undefined;
  systemNotifications: boolean;
}

export type MessageNotificationEmission =
  | {
      target: {
        conversationId: string;
        groupId: string;
        messageId?: string;
        threadRootMessageId?: string;
        workspaceId: string;
      };
      type: "clicked";
    }
  | {
      requestId: string;
      type: "task-request-clicked";
    };

export interface TaskRequestNotificationNotice {
  body: string;
  requestId: string;
  title: string;
}

export class MessageNotificationsService {
  readonly #platform: MessageNotificationsPlatform;
  readonly #preferences: () => MessageNotificationsPreferences;
  readonly #emitEvent: (payload: MessageNotificationEmission) => void;
  readonly #onDeliveryRefused: () => void;
  readonly #onSelectWorkspace: ((workspaceId: string) => Promise<void>) | undefined;
  readonly #routerThreadsEnabled: () => boolean;
  readonly #sendReply: (
    target: ChatTarget,
    text: string,
    replyToMessageId?: string
  ) => Promise<void>;
  readonly #log: { warn: (message: string) => void };
  // Router messages delivered since the user was last in Comma.
  #unseenCount = 0;
  // The OS keeps the icon's badge across launches, so one a previous run left
  // is cleared on the first return to Comma even with nothing counted here.
  #badgeMayBeStale = true;
  // Counts returns to Comma, so a delivery that settles after one is not
  // added to a badge the user has already cleared.
  #focusGeneration = 0;

  constructor({
    emitEvent,
    log,
    onDeliveryRefused,
    platform,
    preferences,
    routerThreadsEnabled = () => false,
    selectWorkspace,
    sendReply,
  }: {
    emitEvent: (payload: MessageNotificationEmission) => void;
    log: { warn: (message: string) => void };
    /**
     * The OS took none of the banners just raised. The authorization the
     * Settings switch reads back is stale at that point, so the owner
     * re-reads it.
     */
    onDeliveryRefused: () => void;
    platform: MessageNotificationsPlatform;
    preferences: () => MessageNotificationsPreferences;
    /** Whether Router Chat thread notifications, deep-link routing, and inline thread replies are enabled. */
    routerThreadsEnabled?: (() => boolean) | undefined;
    /** Selects the clicked banner's workspace in the core so a recreated window lands in it. */
    selectWorkspace?: ((workspaceId: string) => Promise<void>) | undefined;
    sendReply: (
      target: ChatTarget,
      text: string,
      replyToMessageId?: string
    ) => Promise<void>;
  }) {
    this.#emitEvent = emitEvent;
    this.#log = log;
    this.#onDeliveryRefused = onDeliveryRefused;
    this.#onSelectWorkspace = selectWorkspace;
    this.#platform = platform;
    this.#preferences = preferences;
    this.#routerThreadsEnabled = routerThreadsEnabled;
    this.#sendReply = sendReply;
    // A banner exists to bring the user back. Once they are here, whatever
    // is still listed in Notification Center is stale and would only be
    // read a second time, and the badge counts messages already in view.
    platform.onAppFocused(() => {
      this.#focusGeneration += 1;
      platform.dismissAll();
      if (this.#unseenCount === 0 && !this.#badgeMayBeStale) return;
      this.#unseenCount = 0;
      this.#badgeMayBeStale = false;
      platform.setBadgeCount(0);
    });
    if (platform.restoreDelivered) {
      void platform
        .restoreDelivered((restored) => {
          const decoded = decodeRestoredNotificationClick(restored);
          if (!decoded) {
            return { navigateExisting: true, route: ROUTER_NOTIFICATION_ROUTE };
          }
          if (decoded.type === "task-request-clicked") {
            return {
              onOpened: () => this.#handleTaskRequestClick(decoded.requestId),
              route: taskRequestNotificationRoute(decoded.requestId),
            };
          }
          const replyTarget: ChatTarget = {
            conversationId: decoded.target.conversationId,
            groupId: decoded.target.groupId,
            workspaceId: decoded.target.workspaceId,
          };
          const threadsEnabled = this.#routerThreadsEnabled();
          const clickTarget = threadsEnabled ? decoded.target : replyTarget;
          const replyToMessageId = threadsEnabled
            ? decoded.target.threadRootMessageId
            : undefined;
          return {
            onOpened: () => this.#handleMessageClick(clickTarget),
            onReply: (text) =>
              this.#sendNotificationReply(replyTarget, text, replyToMessageId),
            route: routerNotificationRoute(clickTarget),
          };
        })
        .catch((error: unknown) => {
          this.#log.warn(
            `Could not restore delivered notifications: ${
              error instanceof Error ? error.message : String(error)
            }`
          );
        });
    }
  }

  #selectWorkspace(workspaceId: string): void {
    if (!this.#onSelectWorkspace) return;
    void this.#onSelectWorkspace(workspaceId).catch((error: unknown) => {
      this.#log.warn(
        `Notification workspace selection failed: ${
          error instanceof Error ? error.message : String(error)
        }`
      );
    });
  }

  #handleMessageClick(
    target: Extract<MessageNotificationEmission, { type: "clicked" }>["target"]
  ): void {
    this.#selectWorkspace(target.workspaceId);
    this.#emitEvent({ target, type: "clicked" });
  }

  #handleTaskRequestClick(requestId: string): void {
    this.#emitEvent({ requestId, type: "task-request-clicked" });
  }

  #sendNotificationReply(
    target: ChatTarget,
    text: string,
    replyToMessageId?: string
  ): void {
    const sent = replyToMessageId
      ? this.#sendReply(target, text, replyToMessageId)
      : this.#sendReply(target, text);
    void sent.catch((error: unknown) => {
      this.#log.warn(
        `Notification reply failed to send: ${
          error instanceof Error ? error.message : String(error)
        }`
      );
    });
  }

  /** Shows the banners the core worded for the messages a conversation gained. */
  async show({
    notices,
    target,
  }: Pick<ChatAppendedValue, "notices" | "target">): Promise<void> {
    if (!this.#platform.isSupported()) return;
    const preferences = this.#preferences();
    // System notifications is the master switch; Router messages is one
    // kind of notification under it.
    if (!preferences.systemNotifications) return;
    if (!preferences.notifyRouterMessages) return;
    if (this.#platform.isAppFocused()) return;

    if (notices.length === 0) return;

    const eventTarget = {
      conversationId: target.conversationId,
      groupId: target.groupId,
      workspaceId: target.workspaceId,
    };

    const threadsEnabled = this.#routerThreadsEnabled();
    const focusGeneration = this.#focusGeneration;
    let deliveredCount = 0;
    for (const notice of notices) {
      // A focus event also cancels banners not yet submitted to the OS.
      if (focusGeneration !== this.#focusGeneration) return;
      const threadRootMessageId = threadsEnabled
        ? notice.threadRootMessageId
        : undefined;
      const noticeTarget = threadRootMessageId
        ? {
            ...eventTarget,
            messageId: notice.messageId,
            threadRootMessageId,
          }
        : eventTarget;
      const delivered = await this.#platform.show({
        body: notice.body,
        groupId: encodeMessageNotificationGroupId(eventTarget),
        ...(threadRootMessageId
          ? {
              id: encodeMessageNotificationThreadId(
                threadRootMessageId,
                notice.messageId
              ),
            }
          : {}),
        onClick: () => {
          this.#handleMessageClick(
            this.#routerThreadsEnabled() ? noticeTarget : eventTarget
          );
        },
        onReply: (text) => {
          this.#sendNotificationReply(
            target,
            text,
            this.#routerThreadsEnabled() ? threadRootMessageId : undefined
          );
        },
        // Keep the sound until the OS accepts a banner.
        playSound: preferences.notificationSound && deliveredCount === 0,
        replyPlaceholder: notice.replyPlaceholder,
        route: routerNotificationRoute(noticeTarget),
        title: notice.title,
      });
      if (delivered) deliveredCount += 1;
    }

    if (deliveredCount === 0) {
      this.#onDeliveryRefused();
      return;
    }
    if (focusGeneration !== this.#focusGeneration) return;
    this.#unseenCount += deliveredCount;
    this.#platform.setBadgeCount(this.#unseenCount);
  }

  /** Shows system banners for newly arrived collaborator task requests while the user is away. */
  async showTaskRequests(
    requests: readonly TaskRequestNotificationNotice[]
  ): Promise<void> {
    if (!this.#platform.isSupported()) return;
    const preferences = this.#preferences();
    if (!preferences.systemNotifications) return;
    if (this.#platform.isAppFocused()) return;
    if (requests.length === 0) return;

    const focusGeneration = this.#focusGeneration;
    const playRequestSound = preferences.requestSound ?? true;
    let deliveredCount = 0;
    for (const request of requests) {
      if (focusGeneration !== this.#focusGeneration) return;
      const delivered = await this.#platform.show({
        body: request.body,
        groupId: TASK_REQUEST_NOTIFICATION_GROUP_ID,
        id: encodeTaskRequestNotificationId(request.requestId),
        onClick: () => {
          this.#handleTaskRequestClick(request.requestId);
        },
        playSound: playRequestSound && deliveredCount === 0,
        route: taskRequestNotificationRoute(request.requestId),
        sound: REQUEST_NOTIFICATION_SOUND,
        title: request.title,
      });
      if (delivered) deliveredCount += 1;
    }

    if (deliveredCount === 0) {
      this.#onDeliveryRefused();
      return;
    }
    if (focusGeneration !== this.#focusGeneration) return;
    this.#unseenCount += deliveredCount;
    this.#platform.setBadgeCount(this.#unseenCount);
  }
}

function formatTaskRequestNotice(
  request: TaskRequestIncoming,
  locale: CommaLocale
): TaskRequestNotificationNotice {
  const name =
    request.sender?.name ||
    request.sender?.email ||
    messages.task_requests_unknown_person({}, { locale });
  const words = request.content.trim() || request.title.trim();
  const body =
    words.length > TASK_REQUEST_BODY_LIMIT
      ? `${words.slice(0, TASK_REQUEST_BODY_LIMIT)}…`
      : words;
  return {
    body,
    requestId: request.id,
    title: messages.task_requests_arrived({ name }, { locale }),
  };
}

/**
 * Tracks `taskRequests` topic snapshots for Main and returns notices for newly
 * arrived incoming requests, ignoring what was already waiting on the first read
 * of each workspace.
 */
export function createTaskRequestNotificationTracker(locale: () => CommaLocale) {
  let seen: { ids: Set<string>; workspace: string } | null = null;
  return (value: TaskRequestsValue | null): TaskRequestNotificationNotice[] => {
    if (!value?.workspace) {
      seen = null;
      return [];
    }
    if (!value.incoming) return [];
    const waiting = new Set(value.incoming.map((request) => request.id));
    const before = seen?.workspace === value.workspace ? seen.ids : null;
    seen = { ids: waiting, workspace: value.workspace };
    if (!before) return [];
    const currentLocale = locale();
    const notices: TaskRequestNotificationNotice[] = [];
    for (const request of value.incoming) {
      if (before.has(request.id)) continue;
      notices.push(formatTaskRequestNotice(request, currentLocale));
    }
    return notices;
  };
}
