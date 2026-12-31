// Chat in the client core: each conversation a UI shows, its messages, sends, drafts and attachments. The engine is
// the coordinator (coordinator/) and its conversation channels (model/), run here on the core's Clock (clock.ts) and
// the account's API (http.ts); a window subscribes to its view of a conversation (`chatView`, views.ts) and makes the
// `chatView.*` calls.
// Electron's Main uses its own core client for what only it can do. It shows the notices the core words for messages
// the Router sends (`chatAppended`: which messages, the banner's title, body and reply placeholder) and sends a
// banner's reply. It hands the core files the computer received (AirDrop): the core picks the window's conversation,
// opens an intake on its draft, says what room the draft has, and attaches what Main registered
// (`chat.intake.receive`, `chat.intake.attach`). A window's file pick (`chatView.pickAttachments`) is the core's: it
// opens the intake, asks Main's file dialog (`DesktopPorts.pickAttachments`), which registers the local files it keeps
// under that intake, and attaches what it gave.
//
// Bounds: the coordinator's (at most 32 conversations retained, one let go 30 s after its last view; one stream per
// retained conversation, reconnected after 250 ms while a reply is awaited, else 3 s, failures backing off 1 s doubling
// to 15 s). A client's leases end when it disconnects.
import { lazySchema } from "@comma/chat-contract";
import {
  chatLeasedAttachInputSchema,
  chatLeasedAttachLocalFilesInputSchema,
  chatLeasedAttachLocalPathsInputSchema,
  chatLeasedPickAttachmentsInputSchema,
  chatLeasedTargetSchema,
  chatGroupImagePreviewSchema,
  chatLocalFileSchema,
  chatReadGroupImageInputSchema,
  chatReleaseInputSchema,
  chatRetainInputSchema,
  chatTargetSchema,
  chatWorkspaceSkillsInputSchema,
  type ChatCommandReceipt,
  type ChatLocalPathFile,
  type ChatLocalPathMode,
  type ChatPickAttachmentsResult,
  type ChatQuestionPart,
  type ChatReadGroupImageInput,
  type ChatRetainInput,
  type ChatRuntimeSnapshot,
  type ChatTarget,
  type ChatThreadSummary,
} from "@comma/chat-contract";
import { baseLocale, supportedLocales, type CommaLocale } from "@comma/i18n";
import * as i18n from "@comma/i18n/messages";
import {
  CoreError,
  type Call,
  type CallContext,
  type ClientId,
  type Topic,
  type Value,
} from "@comma/core-kernel";
import { Duration, Effect, Fiber } from "effect";

/** The longest the core waits for a workspace being made before it asks again. */
const MAX_PROVISIONING_WAIT_SECONDS = 10;
import { z } from "zod";
import type { Account } from "../account.ts";
import type {
  CallFileDelivery,
  ChatSessionIdentity,
  TaskSummary,
} from "../contract.ts";
import type { Workspaces } from "../workspaces.ts";
import { readFile } from "../files.ts";
import type { Ctx } from "../ctx.ts";
import { refusedWithWhy } from "../refusal.ts";
import type { ClientLocation } from "../location-sharing.ts";
import {
  CommaApiError,
  type CommaConversation,
  type CommaLocalFileRef,
} from "./api.ts";
import { coreChatEnv } from "./clock.ts";
import {
  ChatCoordinator,
  type ChatAttachmentIntakeClaim,
  type ChatAttachmentIntakeOutcome,
} from "./coordinator/ChatCoordinator.ts";
import { StaleChatSessionError } from "./coordinator/entries/sessionBoundary.ts";
import {
  hasInlineMediaExtension,
  inlineImageMediaTypeOf,
} from "./model/inlineMedia.ts";
import type { ChatEnv } from "./env.ts";
import { createChatApi } from "./http.ts";
import { messageContextInputSchema, readMessageContext } from "./message-context.ts";
import {
  proactiveInteractionInputSchema,
  recordProactiveInteraction,
} from "./proactive-receipt.ts";
import {
  peekKeptInputSchema,
  prepareInputSchema,
  readKeptPreparedConversations,
  readPreparedConversation,
} from "./prepare.ts";
import { ChatStore } from "./persist.ts";
import { asCoreError, parse } from "./calls.ts";
import { route } from "../api.ts";
import { pickQuota } from "./model/attachmentQuota.ts";
import { validateAttachment } from "./model/conversationChannel.ts";
import {
  composeMessageWithAttachments,
  MAX_ATTACHMENTS_PER_MESSAGE,
} from "./model/protocol.ts";
import {
  ChatViews,
  type ConversationHolder,
  type HostedConversations,
} from "./views.ts";
import { WorkspaceChats } from "./workspace-chat.ts";
import type {
  AttachmentUploadInput,
  ChatAssistantDraft,
  ChatMessage,
  ConversationThreadEvent,
} from "./runtime.ts";

/** At most this many appended messages and committed files are kept for Main to read. */
const RING = 50;

/** One system notification for a message the Router sent, as the core words it (`chatAppended`). */
export type ChatNotice = {
  messageId: string;
  title: string;
  body: string;
  replyPlaceholder: string;
  threadRootMessageId?: string;
};

/** The notices for the messages one conversation gained (`chatAppended`). */
export type ChatAppended = {
  seq: number;
  target: ChatTarget;
  notices: ChatNotice[];
  callFileDeliveries?: CallFileDelivery[];
};

/**
 * What a notice or an AirDrop offer calls `conversation`: Comma for Home chat, whose stored server title is not a name
 * for the person; a Task keeps its own title, the product's name when it has none.
 */
function conversationName(
  conversation: Pick<CommaConversation, "kind" | "title"> | undefined,
  locale: CommaLocale,
  productName: string
): string {
  return conversation?.kind === "user_chat"
    ? i18n.electron_notification_router_title({}, { locale })
    : (conversation?.title ?? "").trim() || productName;
}

/**
 * The notices for `messages`, new in `conversation`: one for each message the core marks as the Router speaking with
 * words to show (`ChatMessage.notice`; files alone give no banner), titled by the conversation's name.
 */
function noticesFor(
  conversation: Pick<CommaConversation, "kind" | "title">,
  messages: readonly ChatMessage[],
  locale: CommaLocale,
  productName: string
): ChatNotice[] {
  const title = conversationName(conversation, locale, productName);
  const replyPlaceholder = i18n.electron_notification_reply_placeholder({}, { locale });
  return messages.flatMap((message) => {
    if (!message.notice?.preview) return [];
    const threadRootMessageId = message.threadRootMessageId?.trim();
    return [
      {
        messageId: message.messageId,
        title,
        body: message.notice.preview,
        replyPlaceholder,
        ...(conversation.kind === "user_chat" &&
        threadRootMessageId &&
        threadRootMessageId !== message.messageId
          ? { threadRootMessageId }
          : {}),
      },
    ];
  });
}

function callFileDeliveriesFor(
  conv: Pick<CommaConversation, "kind">,
  t: Pick<ChatTarget, "groupId" | "conversationId">,
  messages: readonly ChatMessage[],
  callId: string | null | undefined
): CallFileDelivery[] {
  const kind: string = conv.kind;
  if (!callId || (kind !== "user_chat" && kind !== "")) return [];
  const out: CallFileDelivery[] = [];
  for (const m of messages) {
    const a = m.attachments[0];
    if (
      m.actorType === "agent" &&
      !m.platformSource &&
      m.voiceCallId === callId &&
      m.attachments.length === 1 &&
      a?.attachmentIndex !== undefined
    )
      out.push({
        groupId: t.groupId,
        conversationId: t.conversationId,
        messageId: m.messageId,
        voiceCallId: callId,
        attachmentIndex: a.attachmentIndex,
        fileName: a.fileName ?? a.title ?? "file",
        mimeType: a.mimeType ?? "",
        sizeBytes: typeof a.size === "number" && a.size >= 0 ? a.size : 0,
      });
  }
  return out;
}

/** An intake's room: what its draft takes more (`pickQuota`), none once it is full. */
function roomOf(
  attachments: Parameters<typeof pickQuota>[0]
): NonNullable<ReturnType<typeof pickQuota>> {
  return pickQuota(attachments) ?? { maxFiles: 0, maxTotalSize: 0, maxUploadFiles: 0 };
}

/**
 * Files the computer received for a window (`chat.intake.receive`): the window, the conversation it showed then, and
 * the lease the core holds on that conversation until the intake ends (a window that changes conversation does not
 * let it go); `retained` unless `hosted` holds it, which keeps its drafts without one.
 */
type Received = {
  surfaceId: string;
  shown: { subscriberId: string; leaseId: string; workspaceId: string };
  lease: z.output<typeof chatRetainInputSchema>;
  retained: boolean;
};

const receivedItemSchema = lazySchema(() =>
  z.discriminatedUnion("kind", [
    z.object({
      kind: z.literal("upload"),
      name: z.string().min(1),
      size: z.number().int().nonnegative(),
      bytes: z.instanceof(Uint8Array),
    }),
    z.object({ kind: z.literal("local_file"), file: chatLocalFileSchema }),
  ])
);

/** Local files a send committed, for Main to mark bound (`chatCommittedFiles`). */
export type ChatCommittedFiles = {
  seq: number;
  files: CommaLocalFileRef[];
  committedAtMs: number | null;
};

const intakeOutcomeSchema = lazySchema(() =>
  z.object({
    cancelled: z.boolean(),
    errorCount: z.number().int().nonnegative(),
    errors: z.array(z.unknown()).optional(),
  })
);

/** A call's params without the session it names (`session`), and that session. */
function splitSession(p: unknown): { session: unknown; rest: unknown } {
  if (typeof p !== "object" || p === null || !("session" in p))
    return { session: undefined, rest: p };
  const { session, ...rest } = p as { session: unknown };
  return { session, rest };
}

/** Whether a window's session (`asked`) is the one the core works for now. */
function sameSession(asked: unknown, current: ChatSessionIdentity): boolean {
  if (!current || typeof asked !== "object" || asked === null) return false;
  const { sessionId, audience } = asked as { sessionId?: unknown; audience?: unknown };
  return sessionId === current.sessionId && audience === current.audience;
}

/** The owner of an intake the core opened for a pick: Main's own client (one bound to no window) acts on it. */
const DESKTOP = Symbol("desktop");

/** A window's pick: no sources (a window never names a file on this computer). */
const pickInputSchema = lazySchema(() =>
  chatLeasedPickAttachmentsInputSchema.omit({ sources: true }).strict()
);

/** How long a call waits for the core to know the window's sign-in. */
const ACCOUNT_WAIT_MS = 10_000;

export class Chat {
  readonly #ctx: Ctx;
  readonly #workspaces: Workspaces | undefined;
  #activeWorkspaceId: string | null | undefined;
  /** Conversations the coordinator does not hold (a Task a station hosts): their views are shown and acted on there. */
  hosted: HostedConversations | undefined;
  /** Told a Task's facts (status, title, version) each time a chat's read of its conversation changes them. */
  onTaskRead: ((task: TaskSummary) => void) | undefined;
  /** Published conversation state for live suggestion cache invalidation and deferred retries. */
  onConversationStateChanged: ((snapshot: ChatRuntimeSnapshot) => void) | undefined;
  /** Real-time thread message, summary, snapshot, and draft events from active channels. */
  findExternalQuestion:
    | ((target: ChatTarget, messageId: string) => ChatQuestionPart | undefined)
    | undefined;
  onThreadEvent:
    | ((input: { target: ChatTarget; event: ConversationThreadEvent }) => void)
    | undefined;
  /** This device's position for the next message sent to `groupId`, while the workspace shares it (`locationSharing`). */
  clientLocation: ((groupId: string) => ClientLocation | undefined) | undefined;
  /** Active voice call id for O(1) Home file-delivery projection (`null` when no call is active). */
  activeVoiceCallId: (() => string | null) | undefined;

  /**
   * What the coordinator answers a call with, as the call's effect: its error as the core's. Work it starts runs in
   * the core's scope, not the call's: a window that goes away does not stop a send under way.
   */
  #call<A>(run: () => A | Effect.Effect<A, Error>): Effect.Effect<A, CoreError> {
    return Effect.suspend(() => {
      const out = run();
      if (!Effect.isEffect(out)) return Effect.succeed(out);
      const work = this.#ctx.runner.fork(Effect.exit(out));
      return Fiber.join(work).pipe(Effect.flatten);
    }).pipe(
      Effect.mapError(asCoreError),
      // A coordinator check that throws (a stale session, a lease that is not held) refuses the call.
      Effect.catchDefect((defect) => Effect.fail(asCoreError(defect)))
    );
  }
  readonly #env: ChatEnv;
  #coordinator: ChatCoordinator;
  /** The windows' views (`chatView`). */
  readonly #views: ChatViews;
  /** The account's chat with Comma (`workspaceChat`). */
  readonly #workspaceChats: WorkspaceChats;
  readonly #store: ChatStore;
  #locale: CommaLocale = baseLocale;
  readonly #localeListeners = new Set<() => void>();
  readonly #deviceIds = new Map<string, string>();
  readonly #deviceListeners = new Set<() => void>();
  clientDeviceId(workspaceId: string): string | undefined {
    return this.#deviceIds.get(workspaceId);
  }
  onClientDevicesChange(listener: () => void): () => void {
    this.#deviceListeners.add(listener);
    return () => {
      this.#deviceListeners.delete(listener);
    };
  }
  /** Each client's retained subscribers (by subscriber id), let go when it disconnects. */
  readonly #leases = new Map<
    ClientId,
    Map<string, z.output<typeof chatRetainInputSchema>>
  >();
  /**
   * Open attachment intakes by id, and who may act on each: the client that opened it, or (`DESKTOP`) Main, for an
   * intake the core opened for its own file pick.
   */
  readonly #intakes = new Map<
    string,
    {
      client: ClientId | typeof DESKTOP;
      claim: ChatAttachmentIntakeClaim;
      /** The draft it is for. */
      target: ChatTarget;
      received?: Received;
    }
  >();
  #appended: ChatAppended[] = [];
  #committed: ChatCommittedFiles[] = [];
  #seq = 0;
  #accountKey: string | null = null;

  /** The language messages the core words are in (`chat.locale`). */
  get locale(): CommaLocale {
    return this.#locale;
  }

  onLocaleChange(listener: () => void): () => void {
    this.#localeListeners.add(listener);
    return () => {
      this.#localeListeners.delete(listener);
    };
  }

  constructor(ctx: Ctx, workspaces?: Workspaces) {
    this.#ctx = ctx;
    this.#workspaces = workspaces;
    this.#activeWorkspaceId = this.#resolvedActiveWorkspaceId();
    this.#env = coreChatEnv(ctx);
    // Kept on the device: a conversation a window shows keeps itself current through its channel.
    this.#store = new ChatStore(ctx, this.#env, (target) =>
      this.#coordinator
        .state()
        .sessions.some(
          (session) =>
            session.groupId === target.groupId &&
            session.conversationId === target.conversationId &&
            session.refs > 0
        )
    );
    this.#coordinator = this.#create();
    // A window shows every step of a conversation (its own message sending before the server's answer): no change waits.
    // Each value names the session it is of: a window shows only one of its own session.
    ctx.kernel.source("chat", {
      coalesce: false,
      start: () => {},
      stop: () => {},
      compute: (topic): Value => ({
        ok: { session: this.#identity(), snapshot: this.#state(topic) },
      }),
    });
    ctx.kernel.source("chatAppended", {
      start: () => {},
      stop: () => {},
      compute: (): Value => ({ ok: { appended: this.#appended } }),
    });
    ctx.kernel.source("chatCommittedFiles", {
      start: () => {},
      stop: () => {},
      compute: (): Value => ({ ok: { committed: this.#committed } }),
    });
    this.#views = new ChatViews({
      ctx,
      env: this.#env,
      coordinator: () => this.#coordinator,
      identity: () => this.#identity(),
      own: (client, input) => this.#own(client, input),
      admit: (name, p) => this.#admit(name, p),
      hosted: () => this.hosted,
      pick: (input) => this.#pick(input),
    });
    ctx.kernel.calls(this.#views.calls());
    ctx.session.onChange(() => {
      const key = ctx.session.accountKey();
      if (key === this.#accountKey) {
        // Shown again, withheld (a sign-out under way or undecided), or the account opened: views shown while it was
        // opening are retained now.
        this.#views.retainAll();
        this.#invalidate();
        return;
      }
      this.#accountKey = key;
      // Nothing of one account's chats is kept for another: its conversations, leases and intakes end.
      for (const { claim } of this.#intakes.values()) claim.releaseIfUnused();
      this.#intakes.clear();
      this.#leases.clear();
      this.#coordinator.reset();
      this.#appended = [];
      this.#committed = [];
      // The views windows still show are the new account's to keep current.
      this.#views.forgetRetained();
      this.#views.retainAll();
      this.#invalidate();
    });
    // After the session's own change above: a resolution starts on the coordinator of the new session.
    this.#workspaceChats = new WorkspaceChats(
      ctx,
      (workspaceId) => this.#coordinator.resolveWorkspaceChat(workspaceId),
      () => this.#resolvedActiveWorkspaceId()
    );
    workspaces?.onChange(() => {
      const prev = this.#activeWorkspaceId;
      const next = this.#resolvedActiveWorkspaceId();
      this.#activeWorkspaceId = next;
      if (typeof prev === "string" && prev !== next) {
        this.#coordinator.disposeWorkspaceIdle(prev);
        this.#workspaceChats.activeWorkspaceChanged();
        return;
      }
      if ((prev === null && next !== null) || (prev === undefined && next === null)) {
        this.#workspaceChats.activeWorkspaceChanged();
        return;
      }
      if (
        prev === undefined &&
        typeof next === "string" &&
        this.#workspaceChats.unscopedNeedsRestartFor(next)
      ) {
        this.#workspaceChats.activeWorkspaceChanged();
      }
    });
    this.#calls();
  }

  /** The window a client is (Electron's Main vouches for it): it may act only on its own surface and subscribers. */
  readonly #surfaces = new Map<ClientId, string>();

  bind(client: ClientId, surface: string): void {
    this.#surfaces.set(client, surface);
  }

  /** Refuses a call that names another window's surface or subscriber than its caller's. */
  #own(client: ClientId, input: unknown): void {
    const surface = this.#surfaces.get(client);
    if (surface === undefined || typeof input !== "object" || input === null) return;
    const { surfaceId, subscriberId } = input as {
      surfaceId?: unknown;
      subscriberId?: unknown;
    };
    if (
      (surfaceId !== undefined && surfaceId !== surface) ||
      (subscriberId !== undefined &&
        (typeof subscriberId !== "string" || !subscriberId.startsWith(`${surface}:`)))
    )
      throw new CoreError("forbidden", "a window acts only as itself");
  }

  /** The Home chat of `workspaceId` that a window's resolution found this session, if one did. */
  knownHome(workspaceId: string): ChatTarget | undefined {
    return this.#workspaceChats.known(workspaceId);
  }

  /** O(1) patches a root message's thread summary and optional unread count on an active channel. */
  applyThreadSummaryPatch(
    target: ChatTarget,
    rootMessageId: string,
    patch: Partial<ChatThreadSummary>,
    unreadThreadCount?: number
  ): void {
    this.#coordinator.applyThreadSummaryPatch(
      target,
      rootMessageId,
      patch,
      unreadThreadCount
    );
  }

  /** O(N_visible) marks all loaded root summaries read up to `threadsReadAllSeq` on an active channel. */
  markAllThreadsReadLocal(
    target: ChatTarget,
    threadsReadAllSeq: number,
    unreadThreadCount: number
  ): void {
    this.#coordinator.markAllThreadsReadLocal(
      target,
      threadsReadAllSeq,
      unreadThreadCount
    );
  }

  /** The active streaming assistant draft on `target`, if any. */
  activeDraft(target: ChatTarget): ChatAssistantDraft | undefined {
    return this.#coordinator.activeDraft(target);
  }

  /** The known conversation kind for `target`, if loaded. */
  conversationKind(target: ChatTarget) {
    return this.#coordinator.conversationKind(target);
  }

  /** Whether `target`'s active channel currently has a live SSE stream. */
  isLive(target: ChatTarget): boolean {
    return this.#coordinator.isLive(target);
  }

  /** Background SSE keepalive for `RouterThreads` when no `chatView` is mounted (e.g. Inbox Threads tab). */
  retainThreadFeed(lease: ChatRetainInput): boolean {
    if (
      this.#ctx.session.current() === null ||
      this.hosted?.owns(lease.conversationId)
    ) {
      return false;
    }
    try {
      this.#coordinator.retain(lease);
      return true;
    } catch {
      return false;
    }
  }

  /** Releases a background SSE keepalive acquired via `retainThreadFeed`. */
  releaseThreadFeed(lease: ChatRetainInput): void {
    try {
      this.#coordinator.release(lease);
    } catch {
      // Signed out or already released with the previous account.
    }
  }

  /**
   * Sends `text` to `target` as the request `requestId` of `account`, outside any draft; a conversation open here
   * shows it at once. Fails `signed_out` once another session is current: the send never goes as its account. The
   * message's id, as the server accepted it.
   */
  sendRequest(
    account: Account,
    target: ChatTarget,
    text: string,
    requestId: string,
    messageType?: "quick_chat",
    extra?: import("./api.ts").QuickChatSendExtra
  ): Effect.Effect<string, CoreError> {
    return Effect.suspend(() =>
      account.closed || this.#ctx.session.current() !== account
        ? Effect.fail(new CoreError("signed_out", "The session ended before the send."))
        : this.#coordinator.sendRequest(target, text, requestId, messageType, extra)
    ).pipe(
      // The server's refusal keeps its own code, as the core's other requests do.
      Effect.mapError((error) =>
        error instanceof CommaApiError
          ? new CoreError(
              typeof error.body?.error === "string" ? error.body.error : "chat_refused",
              error.message,
              error.status,
              error.body
            )
          : asCoreError(error)
      ),
      // A stale session refuses the send.
      Effect.catchDefect((defect) => Effect.fail(asCoreError(defect))),
      Effect.filterOrFail(
        (messageId): messageId is string => !!messageId,
        () => new CoreError("bad_response", "The server kept no message.")
      )
    );
  }

  /**
   * Shows `text` in `target`, when it is open here, as the request `requestId` of `account` being sent while its
   * words are still being prepared; again, it replaces them. `sendRequest` sends it, or `failHeldRequest` ends it as a
   * failed message. Shows nothing once another session is current.
   */
  holdRequest(
    account: Account,
    target: ChatTarget,
    text: string,
    requestId: string,
    messageType?: "quick_chat"
  ): Effect.Effect<void, CoreError> {
    return this.#held(account, (coordinator) =>
      coordinator.holdRequest(target, text, requestId, messageType)
    );
  }

  failHeldRequest(
    account: Account,
    target: ChatTarget,
    requestId: string
  ): Effect.Effect<void, CoreError> {
    return this.#held(account, (coordinator) =>
      coordinator.failHeldRequest(target, requestId)
    );
  }

  #held(
    account: Account,
    change: (coordinator: ChatCoordinator) => void
  ): Effect.Effect<void, CoreError> {
    return Effect.sync(() => {
      if (!account.closed && this.#ctx.session.current() === account)
        change(this.#coordinator);
    }).pipe(
      // A stale session shows nothing.
      Effect.catchDefect((defect) => Effect.fail(asCoreError(defect)))
    );
  }

  /** The core is closed in order: the device's last draft edits are written now (see ChatStore.flush). */
  close(): void {
    this.#store.flush();
  }

  /** A UI left: its leases and the intakes it opened end. */
  disconnect(client: ClientId): void {
    const leases = this.#leases.get(client);
    this.#leases.delete(client);
    this.#surfaces.delete(client);
    for (const lease of leases?.values() ?? []) {
      try {
        this.#coordinator.release(lease);
      } catch {
        // A lease of a conversation the coordinator already let go.
      }
    }
    for (const [id, intake] of this.#intakes)
      if (intake.client === client) this.#end(id);
  }

  /** An intake ends: the draft's send no longer waits for it, and a received one lets its conversation go. */
  #end(intakeId: string): void {
    const intake = this.#intakes.get(intakeId);
    if (!intake) return;
    this.#intakes.delete(intakeId);
    intake.claim.releaseIfUnused();
    if (intake.received?.retained)
      try {
        this.#coordinator.release(intake.received.lease);
      } catch {
        // A conversation the coordinator already let go.
      }
  }

  /**
   * Fails when intake `intakeId` no longer takes files for its draft: it ended, another draft took its place, or (files
   * received) its window shows another conversation now.
   */
  #assertCurrent(intake: {
    claim: ChatAttachmentIntakeClaim;
    received?: Received;
  }): void {
    const received = intake.received;
    if (received) {
      const now = this.#shownBy(received.surfaceId);
      if (
        !now ||
        now.subscriberId !== received.shown.subscriberId ||
        now.leaseId !== received.shown.leaseId ||
        now.workspaceId !== received.shown.workspaceId
      )
        throw new Error("The destination chat changed while files were received.");
    }
    intake.claim.assertCurrent();
  }

  /** Who holds `conversation`'s draft and takes what a window does to it: `hosted` for its own, else the coordinator. */
  #holder(conversation: string): ConversationHolder {
    return this.hosted?.owns(conversation) ? this.hosted : this.#coordinator;
  }

  /** The one conversation window `surfaceId` shows, whoever holds it; undefined when it shows none or several. */
  #shownBy(surfaceId: string) {
    return (
      this.#coordinator.incomingAttachmentTarget(surfaceId) ??
      this.#views.hostedShownBy(surfaceId)
    );
  }

  /** What intake `intake`'s draft takes more now. */
  #room(intake: { target: ChatTarget }): NonNullable<ReturnType<typeof pickQuota>> {
    const { workspaceId, groupId, conversationId } = intake.target;
    if (this.hosted?.owns(conversationId))
      return (
        this.hosted.room({
          workspace: workspaceId,
          group: groupId,
          conversation: conversationId,
        }) ?? { maxFiles: 0, maxTotalSize: 0, maxUploadFiles: 0 }
      );
    const session = this.#coordinator
      .state()
      .sessions.find(
        (s) =>
          s.workspaceId === workspaceId &&
          s.groupId === groupId &&
          s.conversationId === conversationId
      );
    return roomOf(session?.state?.draftAttachments ?? []);
  }

  /**
   * Files the computer received, for window `surfaceId`'s draft: refused when the window shows no single conversation
   * or a file is a folder (nothing can attach it); otherwise an intake opens on that conversation's draft, held while
   * the window changes conversation; the draft is not sent before the intake settles.
   */
  #receive(
    client: ClientId,
    input: { surfaceId: string; files: { isDirectory: boolean }[] }
  ):
    | { refused: "no_chat" }
    | { refused: "directory"; title: string }
    | { intakeId: string; title: string; workspaceId: string } {
    const shown = this.#shownBy(input.surfaceId);
    if (!shown) return { refused: "no_chat" };
    const title = conversationName(
      shown.conversation,
      this.#locale,
      this.#ctx.host.desktop?.app.productName ?? "Comma"
    );
    if (input.files.some((file) => file.isDirectory))
      return { refused: "directory", title };
    const lease = {
      workspaceId: shown.workspaceId,
      groupId: shown.groupId,
      conversationId: shown.conversationId,
      subscriberId: `received:${this.#env.uuid()}`,
      leaseId: this.#env.uuid(),
    };
    const holder = this.#holder(shown.conversationId);
    const retained = holder === this.#coordinator;
    if (retained) this.#coordinator.retain(lease);
    let claim: ChatAttachmentIntakeClaim;
    try {
      claim = holder.claimAttachmentIntake({
        ...lease,
        surfaceId: input.surfaceId,
      });
    } catch (error) {
      if (retained) this.#coordinator.release(lease);
      throw error;
    }
    this.#intakes.set(claim.intakeId, {
      client,
      claim,
      target: lease,
      received: {
        surfaceId: input.surfaceId,
        shown: {
          subscriberId: shown.subscriberId,
          leaseId: shown.leaseId,
          workspaceId: shown.workspaceId,
        },
        lease,
        retained,
      },
    });
    return {
      intakeId: claim.intakeId,
      title,
      workspaceId: shown.workspaceId,
    };
  }

  /** Attaches files Main registered for received intake `intakeId` to its draft, while it is still that draft's. */
  #attachReceived(
    intakeId: string,
    items: z.output<typeof receivedItemSchema>[]
  ): ChatCommandReceipt {
    const intake = this.#intakes.get(intakeId)!;
    const received = intake.received!;
    this.#assertCurrent(intake);
    const target = { ...received.lease, surfaceId: received.surfaceId };
    return this.#attachItems(target, items) ?? { revision: this.#revision(target) };
  }

  /** Attaches what a pick or AirDrop gave to `target`'s draft: the last receipt, none when it gave nothing. */
  #attachItems(
    target: ChatTarget & { leaseId: string; subscriberId: string; surfaceId: string },
    items: readonly (
      | { kind: "upload"; name: string; size: number; bytes: Uint8Array<ArrayBuffer> }
      | { kind: "local_file"; file: z.output<typeof chatLocalFileSchema> }
      | { kind: "local_path"; file: ChatLocalPathFile }
    )[]
  ): ChatCommandReceipt | undefined {
    const holder = this.#holder(target.conversationId);
    let receipt: ChatCommandReceipt | undefined;
    for (const item of items)
      receipt =
        item.kind === "upload"
          ? holder.attach({
              ...target,
              bytes: item.bytes,
              name: item.name,
              size: item.size,
            })
          : item.kind === "local_path"
            ? holder.attachLocalPaths({ ...target, files: [item.file] })
            : holder.attachLocalFiles({ ...target, files: [item.file] });
    return receipt;
  }

  /**
   * How a desktop pick for `target`'s draft takes the files that are not images. A Task a station hosts on this
   * computer reads every one where it is; one on another machine gets each uploaded. A Salix conversation names the
   * files the server does not take well by their path when this computer is connected to the workspace (its device
   * is sent with the message, so the agent knows where they are); otherwise all upload.
   */
  #localPathMode(target: ChatTarget): ChatLocalPathMode {
    const deviceId = this.#deviceIds.get(target.workspaceId);
    if (this.hosted?.owns(target.conversationId))
      return this.hosted.runsOnDevice(
        {
          workspace: target.workspaceId,
          group: target.groupId,
          conversation: target.conversationId,
        },
        deviceId
      )
        ? "all_non_images"
        : "none";
    return deviceId === undefined ? "none" : "routed";
  }

  /** The revision the views of `target` are at, as a receipt names it. */
  #revision(target: ChatTarget): number {
    return this.hosted?.owns(target.conversationId)
      ? this.hosted.revision()
      : this.#coordinator.state().revision;
  }

  #resolvedActiveWorkspaceId(): string | null | undefined {
    const resolved = this.#workspaces?.resolve("");
    if (!resolved) return undefined;
    if (resolved.status !== "ready") {
      return resolved.selected ? null : undefined;
    }
    if (resolved.workspace) return resolved.workspace.id;
    return resolved.selected ? null : undefined;
  }

  #create(): ChatCoordinator {
    const ctx = this.#ctx;
    const env = this.#env;
    const pushAppended = (
      { workspaceId, groupId, conversationId }: ChatTarget,
      notices: ChatNotice[],
      callFileDeliveries: CallFileDelivery[]
    ) => {
      const target = { workspaceId, groupId, conversationId };
      const extra = callFileDeliveries.length > 0 ? { callFileDeliveries } : {};
      this.#appended = [
        ...this.#appended,
        { seq: ++this.#seq, target, notices, ...extra },
      ].slice(-RING);
      ctx.kernel.store.invalidate({ topic: "chatAppended" });
    };
    const options = {
      env,
      store: this.#store,
      activeWorkspaceId: () => this.#resolvedActiveWorkspaceId(),
      createSessionBoundApi: () => {
        const account = ctx.session.current();
        if (!account) throw new StaleChatSessionError();
        const isCurrent = () => !account.closed && ctx.session.current() === account;
        return {
          api: createChatApi(ctx, account, env, (groupId) =>
            this.clientLocation?.(groupId)
          ),
          session: account.lease,
          isCurrent,
          assertCurrent: () => {
            if (!isCurrent()) throw new StaleChatSessionError();
          },
        };
      },
      findExternalQuestion: (target, messageId) =>
        this.findExternalQuestion?.(target, messageId),
      getClientDeviceId: (workspaceId) => this.#deviceIds.get(workspaceId),
      onThreadEvent: (input) => this.onThreadEvent?.(input),
      onCanonicalMessagesAppended: ({ conversation, messages, target }) => {
        const notices = noticesFor(
          conversation,
          messages,
          this.#locale,
          ctx.host.desktop?.app.productName ?? "Comma"
        );
        const callId = this.activeVoiceCallId?.();
        const deliveries =
          callId && this.#workspaceChats.isHome(target)
            ? callFileDeliveriesFor(conversation, target, messages, callId)
            : [];
        if (notices.length > 0 || deliveries.length > 0)
          pushAppended(target, notices, deliveries);
      },
      onInitialCanonicalSnapshot: ({ conversation, messages, target }) => {
        const callId = this.activeVoiceCallId?.();
        if (!callId || !this.#workspaceChats.isHome(target)) return;
        const deliveries = callFileDeliveriesFor(
          conversation,
          target,
          messages,
          callId
        );
        if (deliveries.length > 0) pushAppended(target, [], deliveries);
      },
      onLocalFilesCommitted: (files, committedAtMs) => {
        this.#committed = [
          ...this.#committed,
          { seq: ++this.#seq, files: [...files], committedAtMs: committedAtMs ?? null },
        ].slice(-RING);
        ctx.kernel.store.invalidate({ topic: "chatCommittedFiles" });
      },
      onStateChanged: (snapshot) => {
        this.#tellTasksRead(snapshot);
        this.onConversationStateChanged?.(snapshot);
        ctx.kernel.store.invalidateAll(
          (topic) => topic.topic === "chat" || topic.topic === "chatView"
        );
      },
      ...(ctx.host.renderImagePreview
        ? {
            renderGroupImagePreview: (input: {
              bytes: Uint8Array;
              mediaType: string;
            }) => ctx.runner.run(ctx.host.renderImagePreview!(input)),
          }
        : {}),
      ...(ctx.host.transcodeImage
        ? {
            transcodeAttachment: (file: AttachmentUploadInput) =>
              Effect.promise(() => file.data.arrayBuffer()).pipe(
                Effect.flatMap((bytes) =>
                  ctx.host.transcodeImage!({
                    bytes: new Uint8Array(bytes),
                    name: file.name,
                    mediaType: file.data.type,
                  })
                ),
                Effect.map((out) => ({
                  data: new Blob([out.bytes as Uint8Array<ArrayBuffer>], {
                    type: out.mediaType,
                  }),
                  name: out.name,
                  size: out.bytes.length,
                }))
              ),
          }
        : {}),
    } as ConstructorParameters<typeof ChatCoordinator>[0];
    // Retained conversations also read the current language after a `chat.locale` call.
    Object.defineProperty(options, "locale", {
      enumerable: true,
      get: () => this.#locale,
    });
    const coordinator = new ChatCoordinator(options);
    // A keystroke publishes the drafts alone: the views show it.
    coordinator.subscribeDrafts(() =>
      ctx.kernel.store.invalidateAll((topic) => topic.topic === "chatView")
    );
    return coordinator;
  }

  #invalidate(): void {
    this.#ctx.kernel.store.invalidateAll((topic) => topic.topic.startsWith("chat"));
  }

  /** The Tasks the coordinator's conversations are, as their own records say, to `onTaskRead`. */
  #tellTasksRead(snapshot: ChatRuntimeSnapshot): void {
    const tell = this.onTaskRead;
    if (!tell) return;
    for (const { state } of snapshot.sessions) {
      const conversation = state.conversation;
      if (
        !conversation ||
        conversation.kind !== "agent_task" ||
        conversation.updatedAt === undefined ||
        this.hosted?.owns(conversation.id)
      )
        continue;
      tell({
        id: conversation.id,
        group_id: conversation.groupId,
        kind: conversation.kind,
        status: conversation.status,
        title: conversation.title,
        updated_at: conversation.updatedAt,
        ...(conversation.labels === undefined ? {} : { labels: conversation.labels }),
        ...(conversation.origin === undefined ? {} : { origin: conversation.origin }),
        ...(conversation.clientPlatform === undefined
          ? {}
          : { client_platform: conversation.clientPlatform }),
      });
    }
  }

  /** The runtime snapshot as one surface sees it: only its own presentation fences. */
  #state(topic: Topic): ChatRuntimeSnapshot {
    const state = this.#coordinator.state();
    if (this.#ctx.session.withheld())
      return {
        protocolVersion: state.protocolVersion,
        revision: state.revision,
        sessions: [],
      };
    const surface = typeof topic.surface === "string" ? topic.surface : "";
    return {
      ...state,
      sessions: state.sessions.map((session) =>
        session.surfaceProjections
          ? {
              ...session,
              surfaceProjections: session.surfaceProjections.filter((p) =>
                p.subscriberId.startsWith(`${surface}:`)
              ),
            }
          : session
      ),
    };
  }

  #calls(): void {
    const c = () => this.#coordinator;
    const sync = <S extends z.ZodType, A>(
      schema: S,
      run: (input: z.output<S>) => A
    ) => ({
      run: (p: unknown, call: { client: ClientId }) =>
        this.#call(() => {
          const input = parse(schema, p);
          this.#own(call.client, input);
          return run(input);
        }),
    });
    this.#register({
      "chat.retain": {
        run: (p, call) =>
          this.#call(() => {
            const input = parse(chatRetainInputSchema, p);
            this.#own(call.client, input);
            const receipt = c().retain(input);
            let leases = this.#leases.get(call.client);
            if (!leases) this.#leases.set(call.client, (leases = new Map()));
            leases.set(input.subscriberId, input);
            return receipt;
          }),
      },
      "chat.release": {
        run: (p, call) =>
          this.#call(() => {
            const input = parse(chatReleaseInputSchema, p);
            this.#own(call.client, input);
            const leases = this.#leases.get(call.client);
            if (leases?.get(input.subscriberId)?.leaseId === input.leaseId)
              leases.delete(input.subscriberId);
            return c().release(input);
          }),
      },
      "chat.attach": sync(chatLeasedAttachInputSchema, (i) =>
        this.#holder(i.conversationId).attach(i)
      ),
      "chat.attachLocalFiles": sync(chatLeasedAttachLocalFilesInputSchema, (i) =>
        this.#holder(i.conversationId).attachLocalFiles(i)
      ),
      "chat.attachLocalPaths": sync(chatLeasedAttachLocalPathsInputSchema, (i) =>
        this.#holder(i.conversationId).attachLocalPaths(i)
      ),
      "chat.resolveWorkspaceChat": sync(
        z.object({
          workspaceId: z.string().min(1).optional(),
          afterProvisioning: z.number().nonnegative().optional(),
        }),
        (i) =>
          i.afterProvisioning === undefined
            ? c().resolveWorkspaceChat(i.workspaceId)
            : Effect.sleep(
                Duration.seconds(
                  Math.min(
                    Math.max(i.afterProvisioning, 1),
                    MAX_PROVISIONING_WAIT_SECONDS
                  )
                )
              ).pipe(Effect.andThen(() => c().resolveWorkspaceChat(i.workspaceId)))
      ),
      "chat.listSkills": sync(chatWorkspaceSkillsInputSchema, (i) => c().listSkills(i)),
      "workspaceChat.retry": sync(
        z.object({ workspace: z.string().min(1).optional() }),
        (i) => {
          this.#workspaceChats.retry(i.workspace);
          return null;
        }
      ),
      /** A conversation's last messages read ahead of its opening (a window that stops asking cancels). */
      "chat.prepare": {
        cancellable: true,
        run: (p) =>
          Effect.suspend(() =>
            readPreparedConversation(this.#ctx, parse(prepareInputSchema, p))
          ).pipe(Effect.catchDefect((defect) => Effect.fail(asCoreError(defect)))),
      },
      /** Already-persisted local snapshots for nearby Tasks, read from device storage with no network request. */
      "chat.peekKept": {
        cancellable: true,
        run: (p) =>
          Effect.suspend(() =>
            readKeptPreparedConversations(this.#ctx, parse(peekKeptInputSchema, p))
          ).pipe(Effect.catchDefect((defect) => Effect.fail(asCoreError(defect)))),
      },
      /** The messages around one message, for a reply that quotes one the transcript has not loaded. */
      "chat.messageContext": {
        cancellable: true,
        run: (p) =>
          Effect.suspend(() => {
            const input = parse(messageContextInputSchema, p);
            // A Task a station hosts is read back on its station.
            return this.hosted?.owns(input.conversationId)
              ? this.hosted.messageContext(
                  input.groupId,
                  input.conversationId,
                  input.messageId
                )
              : readMessageContext(this.#ctx, input);
          }).pipe(Effect.catchDefect((defect) => Effect.fail(asCoreError(defect)))),
      },
      /** The person used a proactive message in Home; nothing waits for the answer, and a failure is dropped. */
      "chat.recordProactiveInteraction": {
        run: (p) =>
          Effect.suspend(() =>
            recordProactiveInteraction(
              this.#ctx,
              parse(proactiveInteractionInputSchema, p)
            )
          ).pipe(Effect.catchDefect((defect) => Effect.fail(asCoreError(defect)))),
      },
      // A preview the window let go (nobody waits for it) stops its request.
      "chat.readGroupImage": {
        ...sync(chatReadGroupImageInputSchema, (i) =>
          i.source === "attachment" ? this.#readMessageImage(i) : c().readGroupImage(i)
        ),
        cancellable: true,
      },
      /** A reply sent without a view (Main's notification banner). */
      "chat.sendDetached": sync(
        chatTargetSchema.extend({
          text: z.string().min(1),
          replyToMessageId: z.string().trim().min(1).max(256).optional(),
        }),
        (i) =>
          c().sendDetachedMessage(
            {
              workspaceId: i.workspaceId,
              groupId: i.groupId,
              conversationId: i.conversationId,
            },
            i.text,
            i.replyToMessageId
          )
      ),
      /**
       * A file for a cloud or coding Task, checked as a composer attachment is and put in the workspace's Router chat:
       * the workspace file its first message names (`chat.startTask`, `coding.start`).
       */
      "chat.uploadTaskFile": sync(
        z.object({
          workspaceId: z.string().min(1),
          name: z.string().min(1).max(1024),
          bytes: z.instanceof(Uint8Array),
        }),
        (i) => {
          const file = {
            data: new Blob([i.bytes]),
            name: i.name,
            size: i.bytes.byteLength,
          };
          // The window holds the count to its Task's message; each file is checked as the composer's are.
          const invalid = validateAttachment(file, 0, false);
          if (invalid)
            return Effect.fail(
              new CoreError("invalid_params", "Invalid attachment", undefined, {
                attachment: invalid,
              })
            );
          return c()
            .resolveWorkspaceChat(i.workspaceId)
            .pipe(
              Effect.flatMap((chat) =>
                chat.status === "ready"
                  ? c().uploadDetachedFile(chat.groupId, file)
                  : Effect.fail(
                      CoreError.invalid(`the workspace chat is ${chat.status}`)
                    )
              ),
              Effect.map(({ name, path, size }) => ({ name, path, size }))
            );
        }
      ),
      /**
       * A Task in Comma's cloud with `model`, its first message `text` and the files `uploads` names, listed as the
       * composer lists them (`POST /v1/comma/workspaces/:ws/tasks`): the server makes it and shares the files into it
       * (`SalixIM.ModelMentionTask.start_from_window/5`), and answers the Task, which the window opens at once. Made
       * once under `key`: made again with it (a call that failed), it is the same Task. A refusal fails `refused`
       * with why, in the server's words.
       */
      "chat.startTask": sync(
        z
          .object({
            workspaceId: z.string().min(1),
            key: z.string().min(8).max(128),
            model: z
              .object({
                id: z.string().min(1),
                name: z.string().min(1),
                effort: z.string().min(1).max(32).optional(),
              })
              .nullable()
              .optional(),
            stillfail: z
              .object({
                deviceId: z.string().min(1).max(256),
                station: z.string().min(1).max(256).optional(),
                provider: z.string().min(1).max(64).optional(),
                model: z.string().min(1).max(256).optional(),
              })
              .refine((s) => s.model === undefined || s.provider !== undefined, {
                message: "stillfail model requires provider",
              })
              .optional(),
            computer: z.object({ deviceId: z.string().min(1).max(256) }).optional(),
            text: z.string().trim(),
            uploads: z
              .array(z.object({ name: z.string().min(1), path: z.string().min(1) }))
              .max(MAX_ATTACHMENTS_PER_MESSAGE)
              .optional(),
          })
          .refine((i) => !(i.stillfail && i.model !== undefined), {
            message: "stillfail and cloud model cannot both be set",
          })
          .refine((i) => !(i.stillfail && i.computer), {
            message: "a Monoid station and a computer cannot both be set",
          })
          .refine((i) => i.text !== "" || (i.uploads?.length ?? 0) > 0, {
            message: "text is required",
          }),
        (i) => {
          const ctx = this.#ctx;
          return ctx.session.account().pipe(
            Effect.flatMap((account) =>
              ctx.api.request(
                account,
                "POST",
                route`/v1/comma/workspaces/${i.workspaceId}/tasks`,
                z.object({ task_id: z.string(), group_id: z.string() }),
                {
                  client_request_id: i.key,
                  text: composeMessageWithAttachments(i.text, i.uploads ?? []),
                  ...(i.computer
                    ? { work_device: { device_id: i.computer.deviceId } }
                    : {}),
                  ...(i.stillfail
                    ? {
                        runs_on: {
                          kind: "station",
                          device_id: i.stillfail.deviceId,
                          ...(i.stillfail.station
                            ? { station: i.stillfail.station }
                            : {}),
                        },
                        ...(i.stillfail.provider
                          ? {
                              model: {
                                kind: "runtime",
                                provider: i.stillfail.provider,
                                ...(i.stillfail.model
                                  ? { model: i.stillfail.model }
                                  : {}),
                              },
                            }
                          : {}),
                      }
                    : i.model === null
                      ? { model: { kind: "platform" } }
                      : i.model
                        ? {
                            model: {
                              id: i.model.id,
                              ...(i.model.effort ? { effort: i.model.effort } : {}),
                            },
                          }
                        : {}),
                }
              )
            ),
            Effect.map((made) => ({
              groupId: made.group_id,
              conversationId: made.task_id,
            })),
            Effect.mapError((failure) => refusedWithWhy(failure, this.locale))
          );
        }
      ),
      /** The language messages the core words are in (the UI's, or Electron's Main's). */
      "chat.locale": sync(z.object({ locale: z.string() }), ({ locale }) => {
        if ((supportedLocales as readonly string[]).includes(locale)) {
          const next = locale as CommaLocale;
          if (next !== this.#locale) {
            this.#locale = next;
            for (const listener of this.#localeListeners) listener();
          }
        }
        return null;
      }),
      /** This device's id in each workspace (Electron's connector), sent with each message. */
      "chat.clientDevices": sync(
        z.object({ devices: z.record(z.string(), z.string()) }),
        (i) => {
          this.#deviceIds.clear();
          for (const [workspace, device] of Object.entries(i.devices))
            this.#deviceIds.set(workspace, device);
          for (const listener of this.#deviceListeners) listener();
          return null;
        }
      ),
      /** Files the computer received (AirDrop) for a window's draft: an intake on it, or why there is none. */
      "chat.intake.receive": {
        run: (p, call) =>
          this.#call(() => {
            const input = parse(
              z.object({
                surfaceId: z.string().min(1),
                files: z
                  .array(z.object({ isDirectory: z.boolean() }).loose())
                  .max(1_000),
              }),
              p
            );
            this.#own(call.client, input);
            return this.#receive(call.client, input);
          }),
      },
      "chat.intake.attach": this.#intakeCall(
        (intake, p, id) => {
          const { items } = parse(
            z.object({ items: z.array(receivedItemSchema).max(50) }).loose(),
            p
          );
          return this.#attachReceived(id, items);
        },
        { received: true }
      ),
      /** Opens an attachment intake for a picker or a received file: the draft's send waits for it. */
      "chat.intake.claim": {
        run: (p, call) =>
          this.#call(() => {
            const input = parse(
              chatLeasedTargetSchema.extend({ surfaceId: z.string().min(1) }),
              p
            );
            this.#own(call.client, input);
            const claim = this.#holder(input.conversationId).claimAttachmentIntake(
              input
            );
            this.#intakes.set(claim.intakeId, {
              client: call.client,
              claim,
              target: input,
            });
            return {
              intakeId: claim.intakeId,
              localPathMode: this.#localPathMode(input),
            };
          }),
      },
      "chat.intake.check": this.#intakeCall((intake) => {
        this.#assertCurrent(intake);
        return this.#room(intake);
      }),
      "chat.intake.dialogClosed": this.#intakeCall((intake) => {
        intake.claim.markDialogClosed();
        return null;
      }),
      "chat.intake.settle": this.#intakeCall((intake, p) => {
        intake.claim.settle(
          parse(z.object({ outcome: intakeOutcomeSchema }), p)
            .outcome as ChatAttachmentIntakeOutcome
        );
        return null;
      }),
      "chat.intake.release": this.#intakeCall((_intake, _p, id) => {
        this.#end(id);
        return null;
      }),
    });
  }

  /**
   * Each call runs once the account's data is open: a window can ask as soon as it knows it is signed in, while the
   * core is still opening the account (the web's database takes a moment).
   */
  #register(calls: Record<string, Call>): void {
    this.#ctx.kernel.calls(
      Object.fromEntries(
        Object.entries(calls).map(([name, call]) => [
          name,
          {
            ...call,
            run: (p: unknown, at: CallContext) =>
              Effect.flatMap(this.#admit(name, p), (rest) => call.run(rest, at)),
          },
        ])
      )
    );
  }

  /**
   * What a call waits for and checks before it acts; its params without the session they name. Signed in, the
   * account's data open: at once. Not known yet (the window knew of its sign-in before the core heard of it, or the
   * account is still opening): until it is, at most a few seconds. Signed out: at once.
   */
  #admit(name: string, p: unknown): Effect.Effect<unknown, CoreError> {
    const session = this.#ctx.session;
    const signedIn = Effect.callback<void>((resume) => {
      const check = () => {
        const phase = session.value().phase;
        if (session.current() !== null || phase === "signed_out") resume(Effect.void);
      };
      const stop = session.onChange(check);
      check();
      return Effect.sync(stop);
    });
    const ready = Effect.ignore(
      signedIn.pipe(Effect.timeout(ACCOUNT_WAIT_MS), Effect.andThen(session.account()))
    );
    return Effect.andThen(
      ready,
      Effect.suspend(() => {
        // A window names the session it acts for: one the core is no longer on is refused, so a stale window never
        // acts for the account that took its place. Letting go of its own lease is not acting: a release is taken
        // from a window of an earlier session (or its stream would stay open).
        const { session: asked, rest } = splitSession(p);
        if (
          asked !== undefined &&
          name !== "chat.release" &&
          !sameSession(asked, this.#identity())
        )
          return Effect.fail(
            new CoreError(
              "session_changed",
              "The chat session lease is missing or stale."
            )
          );
        return Effect.succeed(rest);
      })
    );
  }

  /** The session the core works for now, as windows compare theirs with it; null while none is shown. */
  #identity(): ChatSessionIdentity {
    const value = this.#ctx.session.value();
    if (value.phase !== "signed_in" || this.#ctx.session.withheld()) return null;
    return { sessionId: value.sessionId, audience: value.audience };
  }

  /** One pick for a window's draft, through Main's file dialog (`chat.pickAttachments`). */
  #pick(
    input: z.output<typeof pickInputSchema>
  ): Effect.Effect<ChatPickAttachmentsResult, Error> {
    const desktop = this.#ctx.host.desktop;
    if (!desktop)
      throw new CoreError("unsupported", "Picking files needs the desktop app.");
    const account = this.#ctx.session.current();
    if (!account) throw new StaleChatSessionError();
    const { maxFiles, maxTotalSize, maxUploadFiles, ...target } = input;
    const claim = this.#holder(target.conversationId).claimAttachmentIntake(target);
    const { intakeId } = claim;
    this.#intakes.set(intakeId, { client: DESKTOP, claim, target });
    // A pick that fails or is given up before it reported settles as failed: a send waiting on it rejects rather
    // than going without the files.
    let outcome: ChatAttachmentIntakeOutcome = { cancelled: false, errorCount: 1 };
    return desktop
      .pickAttachments({
        intakeId,
        surfaceId: target.surfaceId,
        workspaceId: target.workspaceId,
        lease: { ...account.lease },
        maxFiles,
        maxTotalSize,
        maxUploadFiles,
        localPathMode: this.#localPathMode(target),
      })
      .pipe(
        Effect.map((picked): ChatPickAttachmentsResult => {
          const receipt = this.#attachItems(
            target,
            picked.items.map((item) =>
              item.kind === "upload"
                ? { ...item, bytes: new Uint8Array(item.bytes) }
                : item
            )
          ) ?? { revision: this.#revision(target) };
          outcome = {
            cancelled: picked.cancelled,
            errorCount: picked.errors.length,
            errors: picked.errors,
          };
          return {
            cancelled: picked.cancelled,
            errors: picked.errors,
            intakeId,
            revision: receipt.revision,
            ...(receipt.draftEpoch === undefined
              ? {}
              : { draftEpoch: receipt.draftEpoch }),
          };
        }),
        Effect.onExit(() =>
          Effect.sync(() => {
            claim.settle(outcome);
            if (this.#intakes.get(intakeId)?.claim === claim)
              this.#intakes.delete(intakeId);
            claim.releaseIfUnused();
          })
        )
      );
  }

  /**
   * The preview of image `index` of a message, read where its conversation keeps it (`files.read`: Comma's server, or
   * the station of a Task one hosts) and drawn by the host as a workspace image's is.
   */
  #readMessageImage(
    input: Extract<ChatReadGroupImageInput, { source: "attachment" }>
  ): Effect.Effect<Uint8Array, CoreError> {
    const ctx = this.#ctx;
    const hosted = this.hosted;
    return Effect.gen(function* () {
      const host = ctx.host;
      if (!host.renderImagePreview)
        return yield* Effect.fail(
          new CoreError("unsupported", "Image previews are unavailable.")
        );
      if (
        hasInlineMediaExtension(input.fileName) &&
        !inlineImageMediaTypeOf({ fileName: input.fileName })
      )
        return yield* Effect.fail(CoreError.invalid("not an image"));
      const fromStation = hosted?.owns(input.conversationId) === true;
      const file = yield* readFile(
        ctx,
        hosted,
        {
          source: "attachment",
          group: input.groupId,
          conversation: input.conversationId,
          message: input.messageId,
          index: input.index,
        },
        undefined,
        { thumb: true }
      );
      if (file.bytes.byteLength === 0)
        return yield* Effect.fail(CoreError.invalid("not an image"));
      // Station thumbnails may transcode opaque `.png`/`.webp` sources to `image/jpeg`.
      const mediaType =
        fromStation && file.type.trim() !== ""
          ? inlineImageMediaTypeOf({ mimeType: file.type })
          : inlineImageMediaTypeOf({
              fileName: input.fileName,
              mimeType: file.type,
            });
      if (!mediaType) return yield* Effect.fail(CoreError.invalid("not an image"));
      const preview = yield* host
        .renderImagePreview({ bytes: file.bytes, mediaType })
        .pipe(Effect.mapError((error) => CoreError.host(error)));
      return chatGroupImagePreviewSchema.parse(preview);
    });
  }

  /** Whether `client` may act on the open intake `intake`: its own, or Main's client on one the core opened. */
  #mayAct(
    client: ClientId,
    intake: { client: ClientId | typeof DESKTOP } | undefined
  ): boolean {
    if (!intake) return false;
    return intake.client === DESKTOP
      ? this.#ctx.host.desktop !== undefined && !this.#surfaces.has(client)
      : intake.client === client;
  }

  /** Whether `client`'s intake `intakeId` is still open and its draft's (a file registration's fence). */
  intakeCurrent(client: ClientId, intakeId: string): boolean {
    const intake = this.#intakes.get(intakeId);
    if (!intake || !this.#mayAct(client, intake)) return false;
    try {
      this.#assertCurrent(intake);
      return true;
    } catch {
      return false;
    }
  }

  /** A call on an open intake (`received`: one of files received), by the client that opened it only. */
  #intakeCall<A>(
    run: (
      intake: {
        claim: ChatAttachmentIntakeClaim;
        target: ChatTarget;
        received?: Received;
      },
      params: unknown,
      id: string
    ) => A,
    only: { received?: true } = {}
  ) {
    return {
      run: (p: unknown, call: { client: ClientId }) =>
        this.#call(() => {
          const { intakeId } = parse(z.object({ intakeId: z.string() }).loose(), p);
          const intake = this.#intakes.get(intakeId);
          if (
            !intake ||
            !this.#mayAct(call.client, intake) ||
            (only.received && !intake.received)
          )
            throw new CoreError("not_found", "no such attachment intake");
          return run(intake, p, intakeId);
        }),
    };
  }
}
