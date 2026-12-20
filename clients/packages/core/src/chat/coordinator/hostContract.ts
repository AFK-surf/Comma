import type { Effect } from "effect";
import type {
  ChatBeginSendIntentReceipt,
  ChatCommandReceipt,
  ChatLeasedAcknowledgeIntakeFailuresInput,
  ChatLeasedAttachInput,
  ChatLeasedAttachConversationFilesInput,
  ChatLeasedAttachLocalFilesInput,
  ChatLeasedAttachLocalPathsInput,
  ChatLeasedAttachmentIdInput,
  ChatLeasedBeginSendIntentInput,
  ChatLeasedClientRequestInput,
  ChatLeasedSendInput,
  ChatLeasedSetDraftInput,
  ChatLeasedSetTaskRunInput,
  ChatLeasedSetTaskStatusInput,
  ChatLeasedTarget,
  ChatPickAttachmentError,
  ChatQuestionPart,
  ChatReadGroupImageInput,
  ChatReleaseInput,
  ChatRetainInput,
  ChatRuntimeDraftsSnapshot,
  ChatRuntimeSnapshot,
  ChatSkill,
  ChatTarget,
  ChatThreadScope,
  ChatWorkspaceResolution,
  ChatWorkspaceSkillsInput,
} from "@comma/chat-contract";
import type { CommaLocale } from "@comma/i18n";
import type { SessionProductLease } from "@comma/session-contract";
import type { CommaApiClient, CommaConversation, CommaLocalFileRef } from "../api";
import type {
  AttachmentTranscoder,
  ChatMessage,
  ConversationChannelState,
  ConversationThreadEvent,
} from "../runtime";
import type { ChatEnv } from "../env";

/** Host-owned API binding: Main bearer or SharedWorker HttpOnly cookie. */
export interface ChatSessionBoundApi {
  readonly api: CommaApiClient;
  readonly session: SessionProductLease;
  assertCurrent(): void;
  isCurrent(): boolean;
}

/** What a host builds the coordinator with: exactly one API factory and its hooks. */
export type ChatCoordinatorOptions = {
  /** Timers, time and randomness: the core's Clock and host (chat/clock.ts), or a test's. */
  env: ChatEnv;
  createApi?: () => CommaApiClient;
  createSessionBoundApi?: () => ChatSessionBoundApi;
  activeWorkspaceId?: () => string | null | undefined;
  findExternalQuestion?: (
    target: ChatTarget,
    messageId: string
  ) => ChatQuestionPart | undefined;
  getClientDeviceId?: (workspaceId: string) => string | undefined;
  locale?: CommaLocale;
  onCanonicalMessagesAppended?: (input: {
    conversation: CommaConversation;
    messages: readonly ChatMessage[];
    target: ChatTarget;
  }) => void;
  onInitialCanonicalSnapshot?: ChatCoordinatorOptions["onCanonicalMessagesAppended"];
  onLocalFilesCommitted?: (
    files: readonly CommaLocalFileRef[],
    committedAtMs: number | undefined
  ) => void;
  onStateChanged?: (snapshot: ChatRuntimeSnapshot) => Promise<void> | void;
  onThreadEvent?: (input: {
    target: ChatTarget;
    event: ConversationThreadEvent;
  }) => void;
  releaseDelayMs?: number;
  renderGroupImagePreview?: GroupImagePreviewRenderer;
  /** Installed only on hosts that can decode HEIC/HEIF into JPEG before upload. */
  transcodeAttachment?: AttachmentTranscoder;
  /** Where conversations are kept on the device: what one showed last, and its unsent messages. */
  store?: ChatConversationStore;
};

/** Conversations kept on the device, by target. */
export interface ChatConversationStore {
  /**
   * What the device kept of `target`: shown at once, then read again; and the sends to make again.
   * `state.serverMessages` must hold canonical server rows (not display-projected rows from `getSnapshot()`).
   */
  seed(
    target: ChatTarget,
    scope?: ChatThreadScope
  ):
    | {
        state: ConversationChannelState;
        resend: string[];
        questionDeciders?: ChatMessage[];
        unverifiedQuestionIds?: string[];
      }
    | undefined;
  /**
   * `target` changed: keep it (the store decides when to write). `canonicalServerMessages` must be the channel's raw
   * server messages before display-only question-answer hiding (`channel.getCanonicalServerMessages()`).
   * `receivedCanonicalSnapshot` is true only after this channel accepts a server snapshot.
   */
  changed(
    target: ChatTarget,
    state: ConversationChannelState,
    canonicalServerMessages: ChatMessage[],
    receivedCanonicalSnapshot: boolean,
    scope?: ChatThreadScope,
    questionDeciders?: ChatMessage[],
    unverifiedQuestionIds?: string[]
  ): void;
}

/**
 * How one native attachment intake ended. `errorCount` counts selected items
 * that failed selection, registration, or attach; a send waiting on this
 * intake must not commit a partial subset while any selected file failed.
 */
export type ChatAttachmentIntakeOutcome = {
  cancelled: boolean;
  errorCount: number;
  errors?: readonly ChatPickAttachmentError[];
};

export type GroupImagePreviewRenderer = (input: {
  bytes: Uint8Array;
  mediaType: string;
}) => Promise<Uint8Array>;

export interface ChatProvider {
  acceptTaskReview(
    input: ChatLeasedTarget & { reviewVersion: number }
  ): Effect.Effect<ChatCommandReceipt, Error>;
  setTaskStatus(
    input: ChatLeasedSetTaskStatusInput
  ): Effect.Effect<ChatCommandReceipt, Error>;
  setTaskRun(
    input: ChatLeasedSetTaskRunInput
  ): Effect.Effect<ChatCommandReceipt, Error>;
  beginSendIntent(input: ChatLeasedBeginSendIntentInput): ChatBeginSendIntentReceipt;
  cancelSendIntent(input: ChatLeasedBeginSendIntentInput): ChatCommandReceipt;
  acknowledgeIntakeFailures(
    input: ChatLeasedAcknowledgeIntakeFailuresInput
  ): ChatCommandReceipt;
  attach(input: ChatLeasedAttachInput): ChatCommandReceipt;
  attachLocalFiles(input: ChatLeasedAttachLocalFilesInput): ChatCommandReceipt;
  attachLocalPaths(input: ChatLeasedAttachLocalPathsInput): ChatCommandReceipt;
  attachConversationFiles(
    input: ChatLeasedAttachConversationFilesInput
  ): ChatCommandReceipt;
  claimAttachmentIntake(input: ChatAttachmentIntakeTarget): ChatAttachmentIntakeClaim;
  clearPresentation(input: ChatLeasedTarget): ChatCommandReceipt;
  discard(input: ChatLeasedClientRequestInput): ChatCommandReceipt;
  older(input: ChatLeasedTarget): ChatCommandReceipt;
  refresh(input: ChatLeasedTarget): ChatCommandReceipt;
  removeAttachment(input: ChatLeasedAttachmentIdInput): ChatCommandReceipt;
  release(input: ChatReleaseInput): ChatCommandReceipt;
  retain(input: ChatRetainInput): ChatCommandReceipt;
  retry(input: ChatLeasedClientRequestInput): Effect.Effect<ChatCommandReceipt, Error>;
  send(input: ChatLeasedSendInput): Effect.Effect<ChatCommandReceipt, Error>;
  setDraft(input: ChatLeasedSetDraftInput): ChatCommandReceipt;
  readGroupImage(input: ChatReadGroupImageInput): Effect.Effect<Uint8Array, Error>;
  resolveWorkspaceChat(
    workspaceId?: string
  ): Effect.Effect<ChatWorkspaceResolution, Error>;
  retryAttachment(input: ChatLeasedAttachmentIdInput): ChatCommandReceipt;
  listSkills(input: ChatWorkspaceSkillsInput): Effect.Effect<ChatSkill[], Error>;
  state(input?: void): ChatRuntimeSnapshot;
  drafts(input?: void): ChatRuntimeDraftsSnapshot;
}

/**
 * Main-local fence for one native attachment picker invocation. It is never
 * exposed through the generated bridge: the session-bound provider captures
 * it before opening the native dialog and rechecks it immediately before each
 * regular-file route registration. The claim is also this draft's send
 * admission: send() drains it — with its typed outcome — before composing
 * the canonical message.
 */
export interface ChatAttachmentIntakeClaim {
  readonly intakeId: string;
  assertCurrent(): void;
  markDialogClosed(): void;
  releaseIfUnused(): void;
  settle(outcome: ChatAttachmentIntakeOutcome): void;
}

export type ChatAttachmentIntakeTarget = ChatLeasedTarget &
  Readonly<{ surfaceId: string }>;
