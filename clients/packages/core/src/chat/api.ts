// The Comma API as chat uses it: the requests a conversation, its sends, its files and the workspace's chat make.
// The core answers them through the host (chat/http.ts), for the account's session; nothing here holds a credential.
import type {
  ChatTaskRunChoice,
  ChatThreadScope,
  ManualTaskStatus,
  ScreenContext,
} from "@comma/chat-contract";
import type { TaskRef } from "../task-ref.ts";
import { Data, type Effect } from "effect";
import type {
  CommaConversation,
  CommaConversationEvent,
  CommaConversationListEvent,
  CommaGroupFile,
  CommaSkill,
  CommaTaskParticipantStatuses,
  CommaThreadMessagesPage,
  CommaThreadsPage,
  CommaThreadsReadAll,
  CommaThreadStateMutation,
  CommaWorkspace,
  CommaWorkspaceBootstrap,
  SalixBlobRef,
  SalixMessage,
} from "../comma/api-schemas.ts";

export type {
  CommaConversation,
  CommaConversationEvent,
  CommaConversationKind,
  CommaConversationListEvent,
  CommaThreadMessagesPage,
  CommaThreadsPage,
  CommaThreadsReadAll,
  CommaThreadStateMutation,
  SalixContentBlock,
  SalixMessage,
  SalixThreadSummary,
} from "../comma/api-schemas.ts";

/** A body the server refused, as it said why. */
export type CommaApiErrorBody = { error?: unknown; [key: string]: unknown };

/** A chat command that was refused or could not be done, as a person reads it (`message`). */
export class ChatError extends Data.TaggedError("ChatError")<{
  readonly message: string;
  readonly cause?: unknown;
  /** Why it was refused, as the core's error code says it (`chat_refused` when unnamed). */
  readonly code?: ChatRefusal;
}> {
  constructor(
    message: string,
    options?: { readonly cause?: unknown; readonly code?: ChatRefusal }
  ) {
    super({
      message,
      ...(options?.cause === undefined ? {} : { cause: options.cause }),
      ...(options?.code === undefined ? {} : { code: options.code }),
    });
  }
}

/** Why a chat command was refused before it reached the server: stable codes for callers and diagnostics. */
export type ChatRefusal =
  | "chat_not_retained"
  | "stale_lease"
  | "send_in_progress"
  | "send_not_reserved"
  | "already_sent"
  | "draft_changed"
  | "attachment_not_ready";

/** A request the server answered with an error status (`status`), and its body. */
export class CommaApiError extends Error {
  readonly status: number;
  readonly body: CommaApiErrorBody | undefined;

  constructor(status: number, message: string, body?: CommaApiErrorBody) {
    super(message);
    this.name = "CommaApiError";
    this.status = status;
    this.body = body;
  }
}

/**
 * The workspace is still being set up (`202 workspace_provisioning`): its group chat can be made after
 * `retryAfterSeconds`. The server answers this while a new (team) workspace converges.
 */
export class WorkspaceProvisioningError extends Error {
  readonly retryAfterSeconds: number;

  constructor(retryAfterSeconds: number) {
    super("workspace_provisioning");
    this.name = "WorkspaceProvisioningError";
    this.retryAfterSeconds = retryAfterSeconds;
  }
}

/** A file on this device registered for a send (Electron): the server reads it through the device, not an upload. */
export type CommaLocalFileRef = {
  displayName: string;
  localFileRef: string;
  mediaType: string;
  size: number;
};

/**
 * The requests chat makes, as effects: each is the core's request underneath. One that the server refused fails with a
 * CommaApiError; one that got no answer with a plain Error (the network). Interrupting one stops it.
 */
export type QuickChatSendExtra = {
  screenContext?: ScreenContext;
  localFiles?: CommaLocalFileRef[];
  replyToMessageId?: string;
};

export interface ChatApi {
  readonly bootstrapWorkspace: Effect.Effect<CommaWorkspaceBootstrap, Error>;
  readonly listWorkspaces: Effect.Effect<CommaWorkspace[], Error>;
  ensureGroupChat(groupId: string): Effect.Effect<CommaConversation, Error>;
  acceptTaskReview(
    task: TaskRef,
    reviewVersion: number
  ): Effect.Effect<CommaConversation, Error>;
  setTaskStatus(
    task: TaskRef,
    status: ManualTaskStatus,
    expectedUpdatedAt: number
  ): Effect.Effect<CommaConversation, Error>;
  /** Runs a Task on another model, perhaps in another place; refused (422 `task_run_refused`) with why. */
  setTaskRun(
    task: TaskRef,
    run: ChatTaskRunChoice
  ): Effect.Effect<CommaConversation, Error>;
  pollConversation(
    task: TaskRef,
    /** `afterSeq`: the newest message seq held; the answer then carries only the messages after it. */
    opts?: { etag?: string; afterSeq?: number }
  ): Effect.Effect<
    { conversation?: CommaConversation; etag?: string; notModified: boolean },
    Error
  >;
  /**
   * A page of a conversation's canonical messages by seq: the newest `limit`, those before seq `before`, or those
   * after seq `after`. `covered` is the seq range the page proves read (hidden messages included), `bounds` the
   * conversation's first and last seq.
   */
  listMessages(
    task: TaskRef,
    /** `view: "activity"` cuts each message to what a Task's Activity reads. */
    query: {
      limit: number;
      before?: number;
      after?: number;
      view?: "activity";
      scope?: ChatThreadScope;
      openQuestionIds?: readonly string[];
    }
  ): Effect.Effect<CommaMessagePage, Error>;
  listThreads?(
    task: TaskRef,
    query?: {
      limit?: number;
      cursor?: string;
      unreadOnly?: boolean;
      platform?: string;
      includeMuted?: boolean;
    }
  ): Effect.Effect<CommaThreadsPage, Error>;
  listThreadMessages?(
    task: TaskRef,
    rootMessageId: string,
    query?: {
      limit?: number;
      before?: number;
      after?: number;
      around?: number;
    }
  ): Effect.Effect<CommaThreadMessagesPage, Error>;
  markThreadRead?(
    task: TaskRef,
    rootMessageId: string,
    body: { readSeq: number } | { unread: true }
  ): Effect.Effect<CommaThreadStateMutation, Error>;
  setThreadMuted?(
    task: TaskRef,
    rootMessageId: string,
    muted: boolean
  ): Effect.Effect<CommaThreadStateMutation, Error>;
  markAllThreadsRead?(
    task: TaskRef,
    body?: { upToSeq?: number }
  ): Effect.Effect<CommaThreadsReadAll, Error>;
  listWorkspaceSkills(workspaceId: string): Effect.Effect<CommaSkill[], Error>;
  uploadGroupFile(
    target: string | TaskRef,
    attrs: { data: Blob; name: string }
  ): Effect.Effect<CommaGroupFile, Error>;
  /**
   * Uploads a file a pick left with the host (`localFileRef`) in parts, one request each, every part read from there as
   * it is sent: its size is bound by the server, not by what one request may carry. Absent where the host does not
   * upload its picks (`Host.uploadsLocalFiles`, `Host.readLocalFile`).
   */
  uploadLocalFile?(
    target: string | TaskRef,
    attrs: {
      localFileRef: string;
      name: string;
      size: number;
    }
  ): Effect.Effect<CommaGroupFile, Error>;
  /** Stores attachment `index` of a message in the Group as a composer file, by reference to its blob. */
  storeConversationFile(
    source: TaskRef & { messageId: string; index: number }
  ): Effect.Effect<CommaGroupFile, Error>;
  fetchGroupFile(target: string | TaskRef, path: string): Effect.Effect<Blob, Error>;
  fetchAgentBlob(
    groupId: string,
    agentId: string,
    ref: SalixBlobRef
  ): Effect.Effect<Blob, Error>;
  sendMessage(
    task: TaskRef,
    attrs: {
      text: string;
      clientRequestId?: string;
      clientDeviceId?: string;
      /** Marks how the words came (`quick_chat`); it grants no authority. */
      messageType?: "quick_chat";
      replyToMessageId?: string;
      localFiles?: CommaLocalFileRef[];
      screenContext?: ScreenContext;
      /** The question card the message answers: sent as its `question_answer` block. */
      questionAnswer?: {
        questionMessageId: string;
        choiceIds: string[];
        other?: string | undefined;
        skipped: boolean;
      };
      skills?: { location: string }[];
    }
  ): Effect.Effect<CommaConversation, Error>;
  streamConversationEvents(
    task: TaskRef,
    opts: {
      waitMs?: number;
      /** The newest message seq held: the snapshot then carries only those after it. */
      afterSeq?: number;
      /** Timeline scope for `user_chat`: `"main"` folds thread replies, `"all"` shows inline. */
      scope?: ChatThreadScope;
      openQuestionIds?: readonly string[];
      onEvent: (event: CommaConversationEvent, eventName: string) => void;
    }
  ): Effect.Effect<void, Error>;
  streamConversationListEvents(
    task: TaskRef,
    opts: {
      onParticipantStatuses?: (event: CommaTaskParticipantStatuses) => void;
      waitMs?: number;
      onEvent: (event: CommaConversationListEvent) => void;
    }
  ): Effect.Effect<void, Error>;
}

/** The engine's name for the API it is given. */
export type CommaApiClient = ChatApi;

/** A seq range, both ends read. */
export type CommaSeqRange = { first: number; last: number };

export type CommaMessagePage = {
  messages: SalixMessage[];
  covered: CommaSeqRange | undefined;
  bounds: CommaSeqRange | undefined;
  hasOlder: boolean;
  threadsIndexed?: boolean | undefined;
  appliedScope?: ChatThreadScope | undefined;
  questionAnswers?: SalixMessage[] | undefined;
};
