import { baseLocale, type CommaLocale } from "@comma/i18n";
import * as commaMessages from "@comma/i18n/messages";
import {
  chatAttachmentDownloadMaxFileNameBytes,
  type ChatCodingFacts,
  type ChatConversationFile,
  type ChatDeviceSetupOffer,
  type ChatMacAppItem,
  type ChatMessage as ContractChatMessage,
  type ChatMessagePart,
  type ChatQuestionPart,
  type ChatQuestionState,
  type ChatReplyState,
  type ChatTaskActivity,
  type ChatTaskAction,
  type ChatTaskRun,
  type ChatTaskRunChoice,
  type ChatThreadParticipant,
  type ChatThreadScope,
  type ChatThreadSummary,
  type ChatWorkerSession,
  type ConversationProjection,
  type ManualTaskStatus,
} from "@comma/chat-contract";
import type {
  CommaGroupFile,
  CommaTaskRun,
  SalixThreadSummary,
} from "../../comma/api-schemas";
import { toCodingUsage, toPullRequest } from "../../coding-wire";

/** The message a Task's station writes when its model cannot start (`SalixWeb.StationTasks`). */
const TASK_RUN_BLOCKED = "task_run_blocked";
/** The message to its Worker when a Task was switched to another model (`SalixIM.TaskRun`). */
const TASK_RUN_SWITCHED = "task_run_switched";
import {
  TASK_TURN_FAILED,
  parseSalixTurnFailure,
  sameTurnFailed,
  taskTurnFailedOf,
} from "./turnFailure";
import {
  ChatError,
  CommaApiError,
  type CommaApiClient,
  type CommaLocalFileRef,
  type SalixContentBlock,
  type CommaConversation,
  type CommaConversationKind,
  type CommaConversationEvent,
  type CommaMessagePage,
  type SalixMessage,
} from "../api";
import { CoreError, share, type Runner, type Scoped } from "@comma/core-kernel";
import { Duration, Effect, Fiber, Queue } from "effect";
import { after, cancel, type ChatEnv, type TimerHandle } from "../env";
import { inlineImageMediaTypeOf } from "./inlineMedia";
import {
  composeMessageWithAttachments,
  isAllowedAttachment,
  isCommaContextMessage,
  isImageAttachment,
  isTranscodedImageAttachment,
  MAX_ATTACHMENT_BYTES,
  MAX_UPLOAD_BYTES,
  MAX_ATTACHMENTS_PER_MESSAGE,
  stripCommaProtocolMarkers,
} from "./protocol";
import {
  beginVisibleReplyStream,
  conversationMessageTurnKey,
  initialResponseOwnerTurnKey,
  idleVisibleReplyPresentationState,
  reconcileVisibleReplySnapshot,
  reduceVisibleReplyDraft,
  visibleReplyIdentityKey,
  type VisibleReplyPresentationState,
  type VisibleReplyDraftFrame,
} from "./visibleReplyPresentation";
import {
  decodeInlineMessagePart,
  deviceSetupOfferReplaces,
  deviceSetupOfferValue,
  questionAnswerPartValue,
  questionPartValue,
} from "./inlineElementContract";
import {
  createQuestionStates,
  isSilentQuestionAnswerMessage,
  preferDecider,
  questionDeciderTargetId,
} from "./questionStates";
import {
  createSupersededCodes,
  codeNoticeOf,
  proactiveReceiptOf,
  verificationCodeParts,
  verificationCodesOf,
} from "./verificationCodes";
import { SeqCoverage } from "./seqCoverage";
import {
  milestonesOfBlocks,
  shownInTranscript,
  taskActivity,
  transcriptMessages,
  withActivityHistory,
  withEarlier,
  withLoopRuns,
  type TaskLoopRun,
} from "./taskActivity";
import { decodeUserMessage, userParts } from "./userMessageText";
import { messageMarkdown } from "../../markdown/message";
import { draftMarkdown } from "../../markdown/stream";
import { parseMarkdown, type MarkdownNode } from "../../markdown/parse";

const HOT_STREAM_RECONNECT_MS = 250;
const WARM_STREAM_RECONNECT_MS = 3_000;
const INITIAL_BACKOFF_MS = 1_000;
const MAX_BACKOFF_MS = 15_000;
// A brief outage, such as a laptop waking while Wi-Fi rejoins, recovers
// silently. The stale-transcript warning appears only once the 1s, 2s and 4s
// retries have also failed and the next wait would be at least this long.
export const STALE_WARNING_BACKOFF_MS = 8_000;
const AWAITING_TIMEOUT_MS = 150_000;
const TASK_EVENT_WAIT_MS = 30_000;
const ACTIVITY_TTL_MS = 150_000;
const PUBLIC_ACTIVITY_PROSE_MAX_CODEPOINTS = 512;
const PRESENTATION_INDEX_LIMIT = 1_000;

export type ConversationConnection =
  | "idle"
  | "connecting"
  | "live"
  | "reconnecting"
  | "paused";

export type ConversationErrorKind =
  | "network"
  | "unauthorized"
  | "not-found"
  | "forbidden";

export type PendingSendStatus = "sending" | "failed";
export type ChatMessage = ContractChatMessage;
export type ChatMessageDelivery = ChatMessage["delivery"];
export type ChatSyncWarning = "stale" | "suspect-empty";
export type DraftAttachmentStatus = "uploading" | "uploaded" | "failed";

export type AttachmentUploadInput = {
  data: Blob;
  name: string;
  size: number;
};

/**
 * Re-encodes an attachment the runtime cannot consume as-is (HEIC/HEIF) into
 * one it can, before upload. Only hosts with a native decoder install one.
 */
export type AttachmentTranscoder = (
  file: AttachmentUploadInput
) => Effect.Effect<AttachmentUploadInput, unknown>;

export type DraftAttachment = {
  error: string | undefined;
  id: string;
  isImage: boolean;
  name: string;
  path: string | undefined;
  size: number;
  status: DraftAttachmentStatus;
  /** Main-owned opaque local ref; generated chat projections strip this field. */
  localFile?: CommaLocalFileRef | undefined;
  /** A file the message names by its path on this computer (`attachLocalPaths`), that path: ready at once, nothing uploads. */
  localPath?: string | undefined;
  /** A message's attachment the server stores by reference (`attachConversationFiles`): no bytes are held for it. */
  byReference?: true | undefined;
  /** It failed for what the file is (too large, a type not taken): uploading it again changes nothing. */
  refused?: true | undefined;
};

export type ChatActivity = {
  action?: string | undefined;
  conversationId?: string | undefined;
  displayHoldMs?: number | undefined;
  displayPriority?: string | undefined;
  displayStrength?: string | undefined;
  goal?: string | undefined;
  ownerTurnKey?: string | undefined;
  phase?: string | undefined;
  producerEpoch?: string | undefined;
  responseKey?: string | undefined;
  sequence?: number | undefined;
  sourceMessageIds?: string[] | undefined;
  status?: string | undefined;
  streamIncarnation?: number | undefined;
  summary?: string | undefined;
  summaryClass?: ActivitySummaryClass | undefined;
  /** What a public tool call works on (a query, a site, a file name), for the reader's wording. */
  target?: string | undefined;
  toolName?: string | undefined;
  updatedAt?: number | undefined;
};

export type ActivitySummaryClass = "none" | "generic" | "public";

export type BoundChatActivity = ChatActivity & {
  ownerTurnKey: string;
  producerEpoch: string;
  responseKey: string;
  sequence: number;
  sourceMessageIds: string[];
  summaryClass: ActivitySummaryClass;
  streamIncarnation: number;
};

export type ChatAssistantDraft = {
  conversationId: string;
  draftId: string;
  responseKey: string;
  revision?: number | undefined;
  sourceMessageIds: string[];
  status: "streaming" | "completed";
  text: string;
  /** The thread root this draft replies into, when streaming a Router thread reply. */
  threadRootMessageId?: string | undefined;
  /** The text as the core parsed it so far: what every client draws (`draftMarkdown`). */
  markdown?: ContractChatMessage["markdown"];
  /** Streaming UI payload(s) attached to the assistant draft (CIR v1 or declarative UI). */
  ui?: unknown;
};

export type ChatBoundWorker = {
  participantId: string;
  actorId?: string | undefined;
  name: string;
};

export type { ChatTaskRun, ChatWorkerSession };

export type CreditExhaustionScope =
  | "team_member_cap"
  | "team_pool_exhausted"
  | "org_spend_cap_exceeded";

export type ChatParticipantIssueDetail = {
  source?: string | undefined;
  profileId?: string | undefined;
  profileName?: string | undefined;
  /** Unix seconds when the member's own subscription limit resets. */
  resetAt?: number | undefined;
  /** The plan at its limit has credits its owner has not let it spend. */
  credits?: true | undefined;
  /** What started the round of a failed model request, when not a person's message. */
  trigger?: "background" | "voice_call" | undefined;
  /** Scope of an `insufficient_credits` stop on a team workspace. */
  exhaustionScope?: CreditExhaustionScope | undefined;
  /** Workspace id where the `insufficient_credits` stop occurred. */
  workspaceId?: string | undefined;
};

export type ChatParticipantStatus = {
  workingProvider?: "wechat" | "telegram" | "signal" | undefined;
  loopWake?: boolean | undefined;
  /** Other Conversations, usually Tasks, whose input the Router now answers. */
  workingConversationIds?: string[] | undefined;
  /** The Router waits, for example for a delegated Task. The hint carries no reason. */
  waiting?: boolean | undefined;
  /** The canonical tool whose running call the Participant works on; never copy. */
  waitTool?: string | undefined;
  /** When the current wait, or the tool call it waits on, began, in ms since the epoch. */
  waitStartedAt?: number | undefined;
  /** Canonical name of the public tool call currently running for this Participant. */
  toolName?: string | undefined;
  /** Bounded public goal of the running tool call. */
  toolGoal?: string | undefined;
  /** Bounded public target of the running tool call. */
  toolTarget?: string | undefined;
  actorId?: string | undefined;
  actorRole?: "router" | "worker" | undefined;
  conversationId: string;
  issue?: string | undefined;
  /** What a member can fix after a funding stop; see `participantIssueDetail`. */
  issueDetail?: ChatParticipantIssueDetail | undefined;
  participantId: string;
  name?: string | undefined;
  state: "active" | "error" | "stopped";
  status: string;
  updatedAt: number;
};

export type ChatConversationRef = ChatMessage["refs"][number];
export type ChatAttachment = ChatMessage["attachments"][number];

export type AgentBlobImagePreviewRef = {
  agentId: string;
  blobRef: NonNullable<ChatAttachment["blobRef"]>;
  fileName: string;
  kind: "agent-blob";
  mediaType: "image/png" | "image/jpeg" | "image/gif" | "image/webp";
};

/**
 * An image a message carries by its place in it (`attachmentIndex`), authorized
 * as the message itself is (`chat.readGroupImage`, source `attachment`).
 */
export type MessageImagePreviewRef = {
  fileName: string;
  index: number;
  kind: "attachment";
  messageId: string;
};

export type ChatImagePreviewRef =
  | string
  | AgentBlobImagePreviewRef
  | MessageImagePreviewRef;

export type LocalFilePreview = {
  isThumbnail?: boolean;
  release(): void;
  url: string;
};

export type PendingSend = {
  clientDeviceId?: string | undefined;
  clientRequestId: string;
  createdAt: number;
  error: string | undefined;
  /** `billing`: add credits; `model`: the plan does not include the hosted model, so sending again is refused again. */
  failureAction?: "billing" | "model" | undefined;
  /** How the words came (`quick_chat`), sent with them. */
  messageType?: "quick_chat" | undefined;
  skills: { location: string }[] | undefined;
  replyToMessageId?: string | undefined;
  localFiles?: CommaLocalFileRef[] | undefined;
  screenContext?: import("@comma/chat-contract").ScreenContext | undefined;
  /** The question card this message answers. */
  questionAnswer?: QuestionAnswer | undefined;
  status: PendingSendStatus;
  /** The person's words, and the uploaded files' list once `uploads` is gone. */
  text: string;
  /**
   * The files the message took from the draft while one still uploaded: it goes out once each is uploaded, and
   * `text` then lists them.
   */
  uploads?: DraftAttachment[] | undefined;
};

/** How a person answers a question card: the choices picked, their own words, or a skip. */
export type QuestionAnswer = {
  questionMessageId: string;
  choiceIds: string[];
  other?: string | undefined;
  skipped: boolean;
};

export type ConversationChannelState = {
  activity: ChatActivity | undefined;
  assistantDraft: ChatAssistantDraft | undefined;
  awaitingReply: boolean;
  awaitingSince: number | undefined;
  awaitingTimedOut: boolean;
  awaitingTurnKey?: string | undefined;
  connection: ConversationConnection;
  conversation: CommaConversation | undefined;
  draft: string;
  draftAttachments: DraftAttachment[];
  /** Images added to a question card's other answer, by the question message: apart from the composer's draft. */
  questionAttachments?: Record<string, DraftAttachment[]> | undefined;
  errorKind: ConversationErrorKind | undefined;
  /**
   * How much of the conversation's history `serverMessages` holds: the seq ranges read (a gap lies between two of
   * them until paging closes it), and whether messages before the oldest held can be read (`loadOlder`).
   */
  history?: ConversationHistory | undefined;
  lastBackoffMs: number;
  /** A Loop Task's runs the read history proves, for its Activity; transcripts never show their wakes. */
  loopRuns?: readonly TaskLoopRun[] | undefined;
  /**
   * A Task's history before the transcript held, cut to what its Activity reads (`readActivityHistory`), oldest
   * first. No transcript shows it.
   */
  activityHistory?: readonly ChatMessage[] | undefined;
  /** Where reading `activityHistory` stands until it reaches the Task's first message (`ChatTaskActivity.earlier`). */
  activityEarlier?: "reading" | "unread" | undefined;
  /** Local send feedback until exact-source runtime feedback, outcome, or timeout. */
  locallyAwaitingReply?: boolean | undefined;
  messages: ChatMessage[];
  pending: PendingSend[];
  participantStatus: ChatParticipantStatus | undefined;
  participantStatuses?: ChatParticipantStatus[] | undefined;
  workerSessions?: ChatWorkerSession[] | undefined;
  boundWorker?: ChatBoundWorker | undefined;
  /** Where a Task runs and its model, which its panels show instead of its Agent. */
  taskRun?: ChatTaskRun | undefined;
  /** What this Task cannot take from its page, as its projection says (`ConversationProjection.unsupported`). */
  unsupported?: readonly ChatTaskAction[] | undefined;
  /** A Task whose model cannot start, as its projection says (`ConversationProjection.taskRunBlocked`). */
  taskRunBlocked?: ConversationProjection["taskRunBlocked"] | undefined;
  /** A Task whose latest station turn failed, as its projection says (`ConversationProjection.taskTurnFailed`). */
  taskTurnFailed?: ConversationProjection["taskTurnFailed"] | undefined;
  /** Where the next reply stands (`replyState`), as the core sends it to every client. */
  reply?: ChatReplyState | undefined;
  serverMessages: ChatMessage[];
  status: "idle" | "loading" | "ready" | "error";
  syncWarning: ChatSyncWarning | undefined;
  unreadThreadCount?: number | undefined;
  threadsIndexed?: boolean | undefined;
  appliedScope?: ChatThreadScope | undefined;
  /** A Task's Activity, as a window receives it; the core reads it from `serverMessages` when it projects. */
  taskActivity?: ChatTaskActivity | undefined;
  /** Originating user message(s) from the parent chat (e.g. Home) when Router opened this Task. */
  originMessages?: ChatMessage[] | undefined;
  /** Parent conversation id of `originMessages`. */
  originConversationId?: string | undefined;
};

/** Where the conversation's next reply stands: the one reading every client shows. */
export function replyState(
  state: Pick<
    ConversationChannelState,
    | "assistantDraft"
    | "awaitingReply"
    | "awaitingTimedOut"
    | "awaitingTurnKey"
    | "locallyAwaitingReply"
    | "participantStatus"
    | "pending"
  >
): ChatReplyState {
  const streaming = state.assistantDraft?.status === "streaming";
  const waiting =
    state.awaitingReply &&
    !state.awaitingTimedOut &&
    state.assistantDraft === undefined;
  // The send this client waits on failed: nothing is coming for it.
  const sendFailed =
    state.awaitingTurnKey !== undefined &&
    state.pending.some(
      (item) =>
        item.clientRequestId === state.awaitingTurnKey && item.status === "failed"
    );
  return {
    coming:
      state.pending.some((item) => item.status !== "failed") || waiting || streaming,
    thinking: waiting && state.locallyAwaitingReply === true && !sendFailed,
    streaming,
    working:
      state.participantStatus?.state === "active" &&
      state.participantStatus.loopWake !== true,
    failed: state.participantStatus?.state === "error",
    timedOut: state.awaitingReply && state.awaitingTimedOut,
  };
}

export type ConversationHistory = {
  hasOlder: boolean;
  loadingOlder: boolean;
  ranges: [number, number][];
};

/** Messages a page before the oldest held asks for, and how many such pages one call reads at most. */
const OLDER_PAGE = 100;
const MAX_OLDER_PAGES = 10;
/** An Activity history page; its messages are cut to a few fields, so it reads more than a transcript page. */
const ACTIVITY_PAGE = 200;
/** Messages a page that closes a gap asks for, and how many such pages one fill reads at most. */
const GAP_PAGE = 200;
const MAX_GAP_PAGES = 100;

export const idleConversationChannelState: ConversationChannelState = {
  activity: undefined,
  assistantDraft: undefined,
  awaitingReply: false,
  awaitingSince: undefined,
  awaitingTimedOut: false,
  awaitingTurnKey: undefined,
  connection: "idle",
  conversation: undefined,
  draft: "",
  draftAttachments: [],
  errorKind: undefined,
  lastBackoffMs: 0,
  locallyAwaitingReply: false,
  messages: [],
  pending: [],
  participantStatus: undefined,
  serverMessages: [],
  status: "idle",
  syncWarning: undefined,
};

/**
 * Ephemeral causal metadata owned by the channel that consumes the canonical
 * conversation log. It is deliberately kept out of the durable message model:
 * renderer surfaces use it only to materialize presentation projections such
 * as a surface's local Clear boundary.
 */
export type ConversationObservationState = {
  assistantDraftFirstObservedSequence: number | undefined;
  currentObservationSequence: number;
  messageFirstObservedSequences: ReadonlyMap<string, number>;
  pendingFirstObservedSequences: ReadonlyMap<string, number>;
};

export type ConversationVisibility = {
  isVisible(): boolean;
  subscribe(listener: () => void): () => void;
};

/** The channel's world: timers, the time and ids from the core (chat/env.ts); a host transcoder; visibility for a page. */
export type ConversationChannelEnv = {
  /** Where the channel's connection runs: the core's fibers on its Clock. */
  runner: Runner;
  createClientRequestId: () => string;
  jitterMs: (baseDelayMs: number) => number;
  now: () => number;
  transcodeAttachment: AttachmentTranscoder | undefined;
  visibility: ConversationVisibility | undefined;
};

/** The env a core gives a channel: its timers, time and randomness; always visible (a core is never a hidden page). */
export function channelEnv(
  env: ChatEnv,
  transcodeAttachment?: AttachmentTranscoder
): ConversationChannelEnv {
  return {
    createClientRequestId: () => env.uuid(),
    jitterMs: () => Math.floor(env.random() * 250),
    now: () => env.now(),
    runner: env.runner,
    transcodeAttachment,
    visibility: undefined,
  };
}

export type ConversationThreadEvent =
  | {
      kind: "message";
      message: ChatMessage;
      summary?: ChatThreadSummary | undefined;
    }
  | {
      kind: "snapshot";
      unreadThreadCount?: number | undefined;
      threadsIndexed?: boolean | undefined;
      appliedScope?: ChatThreadScope | undefined;
    }
  | {
      kind: "draft";
      draft: ChatAssistantDraft | undefined;
    };

export type ConversationChannelOptions = {
  api: CommaApiClient;
  findExternalQuestion?: (messageId: string) => ChatQuestionPart | undefined;
  getClientDeviceId?: () => string | undefined;
  conversationId: string;
  groupId: string;
  env: ConversationChannelEnv;
  initialKind?: CommaConversationKind;
  initialQd?: [readonly ChatMessage[], readonly string[] | undefined];
  initialScope?: ChatThreadScope | undefined;
  /** Seeded state; `initialState.serverMessages` must hold canonical server rows, never `getSnapshot().serverMessages`. */
  initialState?: ConversationChannelState;
  locale?: CommaLocale;
  onCanonicalMessagesAppended?: (input: {
    conversation: CommaConversation;
    messages: readonly ChatMessage[];
  }) => void;
  onInitialCanonicalSnapshot?: (input: {
    conversation: CommaConversation;
    messages: readonly ChatMessage[];
  }) => void;
  onLocalFilesCommitted?: (
    files: readonly CommaLocalFileRef[],
    committedAtMs: number | undefined
  ) => void;
  onThreadEvent?: (event: ConversationThreadEvent) => void;
  workspaceId: string;
};

type Listener = () => void;

/** Why an upload failed, as the person reads it. */
type UploadFailure = { message: string };

/** What wakes a channel's connection (`kick`: restart the poll under way, or poll if none is). */
type ConnectionInput = "now" | "refresh" | "restart" | "kick";
/** When to poll next: in ms, or only once woken. */
type PollDelay = number | "idle";
/** How a poll ended: the delay to the next one, none ("stale": it was stopped or outdated), or not to retry. */
type PollOutcome = number | "stale" | "fatal";

/** A question card that takes no more answers: its images go (`withoutClosedCardImages`). */
const CLOSED_CARD: ReadonlySet<ChatQuestionState["status"]> = new Set([
  "answered",
  "skipped",
  "replied",
  "replaced",
]);
const FINAL_CARD: ReadonlySet<ChatQuestionState["status"]> = new Set([
  "answered",
  "skipped",
]);

function rotSlice(arr: string[], n: number, cur: number): [string[], number] {
  if (n <= 0 || !arr.length) return [[], 0];
  if (arr.length <= n) return [arr, 0];
  const s = cur % arr.length;
  const out: string[] = [];
  for (let i = 0; i < n; i++) out.push(arr[(s + i) % arr.length]!);
  return [out, (s + n) % arr.length];
}

export class ConversationChannel {
  readonly conversationId: string;
  readonly groupId: string;
  readonly workspaceId: string;

  private readonly api: CommaApiClient;
  private readonly findExternalQuestion:
    | ((messageId: string) => ChatQuestionPart | undefined)
    | undefined;
  private readonly getClientDeviceId: (() => string | undefined) | undefined;
  private readonly env: ConversationChannelEnv;
  private readonly locale: CommaLocale;
  private readonly onCanonicalMessagesAppended:
    | ((input: {
        conversation: CommaConversation;
        messages: readonly ChatMessage[];
      }) => void)
    | undefined;
  private readonly onInitialCanonicalSnapshot:
    | ConversationChannelOptions["onInitialCanonicalSnapshot"]
    | undefined;
  private readonly onLocalFilesCommitted:
    | ((files: readonly CommaLocalFileRef[], committedAtMs: number | undefined) => void)
    | undefined;
  private readonly onThreadEvent:
    | ((event: ConversationThreadEvent) => void)
    | undefined;
  private messageScope: ChatThreadScope | undefined;
  private suppressNextInvalidation = false;
  /** Bounded set of folded thread reply IDs already reported via `onCanonicalMessagesAppended`. */
  private readonly seenFoldedReplyIds = new Set<string>();
  /** Target-keyed decider cache; >512 evicts only non-on-screen unloaded targets while protecting on-screen question cards. */
  private readonly qd = new Map<string, ChatMessage>();
  private readonly uqd = new Set<string>();
  private ql: ChatMessage[] = [];
  private qc: [ChatMessage[], PendingSend[], string[], ChatMessage[]] | undefined;
  /** Bounded set of muted Router thread root IDs, synced across snapshots, SSE, and local patches. */
  private readonly mutedThreadRoots = new Set<string>();
  /** Highest canonical seq observed across roots and folded replies, for notification dedupe. */
  private highestObservedSeq: number | undefined;
  /** Each attachment's upload under way: a fiber, stopped when the attachment is removed or the channel stops. */
  private readonly uploads = new Map<string, Fiber.Fiber<void>>();
  private readonly attachmentFiles = new Map<string, AttachmentUploadInput>();
  /** Each local file of the draft that uploads from the host (`ChatApi.uploadLocalFile`), by attachment id. */
  private readonly localUploadFiles = new Map<string, CommaLocalFileRef>();
  /** Each message attachment of the draft the server stores by reference (`ChatApi.storeConversationFile`), by id. */
  private readonly conversationFiles = new Map<string, ChatConversationFile>();
  /**
   * Messages that waited for their files or words and have not been answered yet: a message sent after one goes out
   * after it, so the server has them in the order the person sent them.
   */
  private readonly uploadingSends = new Set<string>();
  /**
   * Messages shown as being sent whose words are still being prepared (`hold`): none goes to the server until
   * `retry` sends it, and a message sent after one goes out after it.
   */
  private readonly heldSends = new Set<string>();
  private readonly clientRequestFirstObservedSequences = new Map<string, number>();
  private readonly draftFirstObservedSequences = new Map<string, number>();
  private readonly listeners = new Set<Listener>();
  private readonly messageFirstObservedSequences = new Map<string, number>();
  private readonly canonicalMessageIdsByClientRequestId = new Map<string, string>();
  /** The transcript's messages already recorded in the indexes above (each a message as normalized once). */
  private readonly observedMessages = new WeakSet<ChatMessage>();
  private readonly committedLocalFileRefs = new Set<string>();
  private readonly committingLocalFileRefs = new Set<string>();
  /** The poll under way's fence: aborted when it is stopped, which its callbacks check before they apply anything. */
  private abortController: AbortController | undefined;
  private active = false;
  /** The connection's worker and what wakes it, while the channel is started. */
  private connection:
    | { scoped: Scoped; inputs: Queue.Queue<ConnectionInput> }
    | undefined;
  private activityProducerEpoch: string | undefined;
  private activityProducerSequence: number | undefined;
  private activityRetiredProducerEpochs = new Set<string>();
  private activityCursorIncarnation: number | undefined;
  private activitySnapshotReadyIncarnation: number | undefined;
  private activityStreamIncarnation: number | undefined;
  private activityTimer: TimerHandle | undefined;
  private epoch = 0;
  private activeStreamIncarnation: number | undefined;
  private nextStreamIncarnation = 0;
  private observationSequence = 0;
  private locallyAwaitedClientRequestId: string | undefined;
  private locallyAwaitedSince: number | undefined;
  private localReplyTimer: TimerHandle | undefined;
  private visibleReplyPresentation: VisibleReplyPresentationState =
    idleVisibleReplyPresentationState;
  private taskDetailRefreshNeeded = true;
  /** The last poll was refused (403/404) after the conversation had loaded; the next refusal stands. */
  private refusedOnce = false;
  private taskEtag: string | undefined;
  private taskListVersion: string | undefined;
  private transportMode: "unknown" | "events" | "task-events";
  private releaseVisibility: (() => void) | undefined;
  private serverMessages: ChatMessage[] = [];
  /** The seq ranges read, hidden messages included: what a snapshot or a page proved, never what is displayed. */
  private coverage = SeqCoverage.EMPTY;
  /** The conversation's first seq, once the server said it: nothing is older. */
  private historyHead: number | undefined;
  private loadingOlder = false;
  private fillingGaps = false;
  private readingActivity = false;
  /** The first seq the Activity history holds; it reads the pages before it. */
  private activityBefore: number | undefined;
  private activityHistoryRead = false;
  // The opening snapshot is the conversation's history, not an arrival, so
  // appends are only reported once one canonical set has been observed.
  private hasObservedCanonicalSnapshot = false;
  // Cache upgrade needs a server read in this channel, even when cached rows supply the notification baseline.
  private receivedCanonicalSnapshot = false;
  private streamWaitMs: number | undefined;
  private state: ConversationChannelState = {
    activity: undefined,
    assistantDraft: undefined,
    awaitingReply: false,
    awaitingSince: undefined,
    awaitingTimedOut: false,
    awaitingTurnKey: undefined,
    connection: "idle",
    conversation: undefined,
    draft: "",
    draftAttachments: [],
    errorKind: undefined,
    lastBackoffMs: 0,
    locallyAwaitingReply: false,
    messages: [],
    pending: [],
    participantStatus: undefined,
    participantStatuses: undefined,
    workerSessions: undefined,
    boundWorker: undefined,
    taskRun: undefined,
    serverMessages: [],
    status: "idle",
    syncWarning: undefined,
  };

  constructor(options: ConversationChannelOptions) {
    this.api = options.api;
    this.findExternalQuestion = options.findExternalQuestion;
    this.getClientDeviceId = options.getClientDeviceId;
    this.locale = options.locale ?? baseLocale;
    this.groupId = options.groupId;
    this.workspaceId = options.workspaceId;
    this.conversationId = options.conversationId;
    this.onLocalFilesCommitted = options.onLocalFilesCommitted;
    this.onCanonicalMessagesAppended = options.onCanonicalMessagesAppended;
    this.onInitialCanonicalSnapshot = options.onInitialCanonicalSnapshot;
    this.onThreadEvent = options.onThreadEvent;
    this.messageScope = options.initialScope;
    this.env = normalizeEnv(options.env);
    if (options.initialQd?.[0].length) {
      this.recQd(options.initialQd[0], true, true);
      if (options.initialQd[1]?.length) {
        for (const id of options.initialQd[1]) {
          if (this.qd.has(id)) this.uqd.add(id);
        }
      }
    }
    if (options.initialState) {
      this.state = options.initialState;
      this.serverMessages = options.initialState.serverMessages;
      this.coverage = SeqCoverage.of(options.initialState.history?.ranges ?? []);
      this.hasObservedCanonicalSnapshot =
        options.initialState.serverMessages.length > 0;
      const reconciliationMessages =
        this.ql.length > 0 ? [...this.serverMessages, ...this.ql] : this.serverMessages;
      const reconciledPending = reconcilePending(
        this.state.pending,
        reconciliationMessages
      );
      if (reconciledPending !== this.state.pending) {
        this.state = { ...this.state, pending: reconciledPending };
      }
      this.rebuildState({ emit: false });
    }
    // A Task opened again shows where it ran last time at once; the detail and the stream then say where it runs now.
    const remembered = rememberedTaskRuns.get(
      taskRunKey(this.groupId, this.conversationId)
    );
    if (remembered && !this.state.taskRun)
      this.state = { ...this.state, taskRun: remembered };
    this.transportMode =
      options.initialKind === "agent_task"
        ? "task-events"
        : options.initialKind
          ? "events"
          : "unknown";
  }

  start() {
    if (this.active) {
      return;
    }

    this.active = true;
    // A connection that ended on an error the channel cannot retry (it stopped being active) is let go first.
    this.closeConnection();
    const { runner } = this.env;
    const scoped = runner.child();
    const inputs = Effect.runSync(Queue.unbounded<ConnectionInput>());
    this.connection = { scoped, inputs };
    this.releaseVisibility = this.env.visibility?.subscribe(() => {
      if (!this.active || !this.env.visibility?.isVisible()) {
        return;
      }
      this.wake("now");
    });
    // Transition out of `idle` synchronously before forking `connect()`: under
    // the live Effect scheduler, `ChatViews` reads the initial snapshot before
    // the forked fiber reaches `pollOnce()`, and must not publish `idle`.
    if (
      !this.state.conversation &&
      this.state.status === "idle" &&
      this.env.visibility?.isVisible() !== false
    ) {
      this.state = {
        ...this.state,
        connection: this.state.lastBackoffMs > 0 ? "reconnecting" : "connecting",
        status: "loading",
      };
      this.rebuildState({ emit: false });
    }
    runner.fork(this.connect(inputs), scoped);
  }

  stop() {
    this.active = false;
    this.epoch += 1;
    this.activeStreamIncarnation = undefined;
    this.activityStreamIncarnation = undefined;
    this.activitySnapshotReadyIncarnation = undefined;
    this.activityProducerEpoch = undefined;
    this.activityProducerSequence = undefined;
    this.activityRetiredProducerEpochs.clear();
    this.activityCursorIncarnation = undefined;
    this.closeConnection();
    this.abortUploads();
    this.taskDetailRefreshNeeded = true;
    this.taskListVersion = undefined;
    this.clearLocalReplyWait();
    this.clearActivityTimer();
    this.visibleReplyPresentation = idleVisibleReplyPresentationState;
    this.releaseVisibility?.();
    this.releaseVisibility = undefined;
    this.setState({
      activity: undefined,
      assistantDraft: undefined,
      connection: "idle",
      locallyAwaitingReply: false,
      participantStatus: undefined,
      participantStatuses: undefined,
      workerSessions: undefined,
      boundWorker: undefined,
      taskRun: undefined,
      syncWarning: this.syncWarningUnlessStale(),
    });
  }

  /** What sync says once its read stops trying: never still reconnecting; content in doubt stays in doubt. */
  private syncWarningUnlessStale(): ChatSyncWarning | undefined {
    return this.state.syncWarning === "stale" ? undefined : this.state.syncWarning;
  }

  acceptTaskReview(reviewVersion: number): Effect.Effect<void, Error> {
    return this.applyTaskCommand(() => this.api.acceptTaskReview(this, reviewVersion));
  }

  setTaskStatus(
    status: ManualTaskStatus,
    expectedUpdatedAt: number
  ): Effect.Effect<void, Error> {
    return this.applyTaskCommand(() =>
      this.api.setTaskStatus(this, status, expectedUpdatedAt)
    );
  }

  /** Runs the Task on another model, perhaps in another place (`PUT …/run`); its run comes with the stream again. */
  setTaskRun(run: ChatTaskRunChoice): Effect.Effect<void, Error> {
    return this.applyTaskCommand(() => this.api.setTaskRun(this, run));
  }

  private applyTaskCommand(
    command: () => Effect.Effect<CommaConversation, Error>
  ): Effect.Effect<void, Error> {
    return Effect.suspend(() => {
      if (!this.active)
        return Effect.fail(new ChatError("The chat session is no longer active."));
      const epoch = this.epoch;
      return command().pipe(
        Effect.tap((conversation) =>
          Effect.sync(() => {
            if (!this.active || this.epoch !== epoch) return;
            // Cancel any detail read captured before the mutation, then publish the
            // canonical command result before fetching subsequent invalidations.
            this.taskEtag = undefined;
            this.taskDetailRefreshNeeded = true;
            this.restartCurrentStreamOrPoll();
            if (
              !this.state.conversation ||
              (conversation.updated_at ?? 0) >=
                (this.state.conversation.updated_at ?? 0)
            ) {
              this.applyConversation(conversation);
            }
          })
        ),
        Effect.tapError(() =>
          Effect.sync(() => {
            if (this.active && this.epoch === epoch) this.refresh();
          })
        ),
        Effect.asVoid
      );
    });
  }

  refresh() {
    if (!this.active) {
      return;
    }

    if (this.transportMode === "task-events") {
      this.taskDetailRefreshNeeded = true;
    }

    this.wake("refresh");
  }

  subscribe(listener: Listener) {
    this.listeners.add(listener);
    return () => {
      this.listeners.delete(listener);
    };
  }

  getSnapshot() {
    return this.state;
  }

  /** Raw server messages before display-only question-answer hiding, for persistence. */
  getCanonicalServerMessages(): ChatMessage[] {
    return this.serverMessages;
  }

  hasReceivedCanonicalSnapshot(): boolean {
    return this.receivedCanonicalSnapshot;
  }

  getObservationState(): ConversationObservationState {
    const pendingFirstObservedSequences = new Map<string, number>();
    for (const pending of this.state.pending.slice(-PRESENTATION_INDEX_LIMIT)) {
      pendingFirstObservedSequences.set(
        pending.clientRequestId,
        this.clientRequestFirstObservedSequences.get(pending.clientRequestId) ?? 0
      );
    }

    const messageFirstObservedSequences = new Map<string, number>();
    for (const message of this.state.messages.slice(-PRESENTATION_INDEX_LIMIT)) {
      messageFirstObservedSequences.set(
        message.messageId,
        this.messageFirstObservedSequences.get(message.messageId) ??
          (message.clientRequestId
            ? this.clientRequestFirstObservedSequences.get(message.clientRequestId)
            : undefined) ??
          0
      );
    }
    for (const message of this.state.serverMessages.slice(-PRESENTATION_INDEX_LIMIT)) {
      if (!messageFirstObservedSequences.has(message.messageId)) {
        messageFirstObservedSequences.set(
          message.messageId,
          this.messageFirstObservedSequences.get(message.messageId) ?? 0
        );
      }
    }

    const assistantDraft = this.state.assistantDraft;
    return {
      assistantDraftFirstObservedSequence: assistantDraft
        ? (this.draftFirstObservedSequences.get(assistantDraft.draftId) ?? 0)
        : undefined,
      currentObservationSequence: this.observationSequence,
      messageFirstObservedSequences,
      pendingFirstObservedSequences,
    };
  }

  setDraft(draft: string) {
    // Draft-only fast path: no derived state (awaiting flags, combined
    // messages, activity presentation) reads the draft, so a keystroke must
    // not pay the full O(messages) rebuild pipeline. Every other field keeps
    // its identity, letting memoized subscribers skip the transcript.
    if (this.state.draft === draft) {
      return;
    }
    this.state = { ...this.state, draft };
    this.emit();
  }

  get transcodesImages() {
    return this.env.transcodeAttachment !== undefined;
  }

  /**
   * Adds files to the draft, or with `questionMessageId` to that question card's other answer: they upload at once
   * either way, and the card's stay apart from the draft (answering the card sends them, the composer's send does
   * not).
   */
  attachFiles(files: AttachmentUploadInput[], questionMessageId?: string) {
    if (files.length === 0) {
      return;
    }

    const nextAttachments: DraftAttachment[] = [];
    // The upload budget counts upload-class attachments only. Local refs have
    // their own 50-item budget, so a mixed selection admits identically
    // regardless of which class the dialog returned first.
    let projectedCount = this.attachmentsOf(questionMessageId).filter(
      (attachment) => !isLocalAttachment(attachment)
    ).length;

    for (const file of files) {
      const id = this.createClientRequestId();
      const validationError = validateAttachment(
        file,
        projectedCount,
        this.locale,
        this.env.transcodeAttachment !== undefined
      );
      const attachment: DraftAttachment = {
        error: validationError,
        id,
        isImage: isImageAttachment(file.name) || isTranscodedImageAttachment(file.name),
        name: file.name,
        path: undefined,
        size: file.size,
        status: validationError ? "failed" : "uploading",
        ...(refusesAttachment(file, this.env.transcodeAttachment !== undefined)
          ? { refused: true as const }
          : {}),
      };
      this.attachmentFiles.set(id, file);
      nextAttachments.push(attachment);
      projectedCount += 1;
    }

    this.setAttachmentsOf(questionMessageId, [
      ...this.attachmentsOf(questionMessageId),
      ...nextAttachments,
    ]);

    for (const attachment of nextAttachments) {
      if (attachment.status === "uploading") {
        this.startUpload(attachment.id);
      }
    }
  }

  attachLocalFiles(
    files: Array<{
      localFileRef: string;
      mediaType: string;
      name: string;
      size: number;
    }>
  ) {
    if (files.length === 0) return;

    const existingLocalFiles = this.state.draftAttachments.flatMap((attachment) =>
      attachment.localFile ? [attachment.localFile] : []
    );
    const existingRefs = new Set(
      existingLocalFiles.map((localFile) => localFile.localFileRef)
    );
    // The local-file budget counts local refs only; upload-class attachments
    // budget separately, keeping mixed admission order-independent.
    const projectedCount = existingLocalFiles.length + files.length;
    const projectedBytes = [
      ...existingLocalFiles.map((localFile) => localFile.size),
      ...files.map((file) => file.size),
    ].reduce((total, size) => total + size, 0);
    if (projectedCount > 50 || projectedBytes > 1024 * 1024 * 1024) {
      throw new Error("Local attachment draft limits exceeded.");
    }

    const additions = files.map<DraftAttachment>((file) => {
      if (existingRefs.has(file.localFileRef)) {
        throw new Error("Local attachment refs cannot be reused in one draft.");
      }
      existingRefs.add(file.localFileRef);
      return {
        error: undefined,
        id: file.localFileRef,
        isImage: isImageAttachment(file.name),
        localFile: {
          displayName: file.name,
          localFileRef: file.localFileRef,
          mediaType: file.mediaType,
          size: file.size,
        },
        name: file.name,
        path: undefined,
        size: file.size,
        // Uploaded from the host at once where it can (the message then names a file the server has); elsewhere sent
        // as a local ref the server reads from this device when it delivers the message.
        status: this.api.uploadLocalFile ? "uploading" : "uploaded",
      };
    });
    this.setState({
      draftAttachments: [...this.state.draftAttachments, ...additions],
    });
    if (!this.api.uploadLocalFile) return;
    for (const attachment of additions) {
      this.localUploadFiles.set(attachment.id, attachment.localFile!);
      this.startUpload(attachment.id);
    }
  }

  /**
   * Adds files the message names by their path on this computer: each is ready at once, nothing of it uploads, and the
   * message lists their paths for the agent to read them where they are. A path the draft names already is not added
   * again. They count toward the draft's 50 local files, not its uploads.
   */
  attachLocalPaths(files: ReadonlyArray<{ name: string; path: string; size: number }>) {
    if (files.length === 0) return;
    const named = new Set(
      this.state.draftAttachments.flatMap((attachment) =>
        attachment.localPath ? [attachment.localPath] : []
      )
    );
    const additions: DraftAttachment[] = [];
    for (const file of files) {
      if (named.has(file.path)) continue;
      named.add(file.path);
      additions.push({
        error: undefined,
        id: this.createClientRequestId(),
        isImage: false,
        localPath: file.path,
        name: file.name,
        path: undefined,
        size: file.size,
        status: "uploaded",
      });
    }
    if (
      this.state.draftAttachments.filter(isLocalAttachment).length + additions.length >
      50
    ) {
      throw new Error("Local attachment draft limits exceeded.");
    }
    if (additions.length === 0) return;
    this.setState({
      draftAttachments: [...this.state.draftAttachments, ...additions],
    });
  }

  /**
   * Adds attachments of messages in the Group to the draft, of any size: the server stores each as a composer file
   * by reference to its blob, so no bytes pass through here. They count toward the message's files as uploads do.
   */
  attachConversationFiles(files: ChatConversationFile[]) {
    if (files.length === 0) return;
    let projectedCount = this.state.draftAttachments.filter(
      (attachment) => !isLocalAttachment(attachment)
    ).length;
    const additions = files.map<DraftAttachment>((file) => {
      const id = this.createClientRequestId();
      const error = this.tooManyAttachments(projectedCount);
      projectedCount += 1;
      this.conversationFiles.set(id, file);
      return {
        byReference: true,
        error,
        id,
        isImage: isImageAttachment(file.name),
        name: file.name,
        path: undefined,
        size: file.size,
        status: error ? "failed" : "uploading",
      };
    });
    this.setState({
      draftAttachments: [...this.state.draftAttachments, ...additions],
    });
    for (const attachment of additions) {
      if (attachment.status === "uploading") this.startUpload(attachment.id);
    }
  }

  /** Why a message with `count` files already cannot take another, in the channel's locale; undefined when it can. */
  private tooManyAttachments(count: number) {
    return count >= MAX_ATTACHMENTS_PER_MESSAGE
      ? commaMessages.chat_too_many_attachments({}, { locale: this.locale })
      : undefined;
  }

  /** Removes an attachment from the draft, or from question card `questionMessageId`. */
  removeAttachment(id: string, questionMessageId?: string) {
    this.stopUpload(id);
    this.forgetFile(id);
    this.setAttachmentsOf(
      questionMessageId,
      this.attachmentsOf(questionMessageId).filter((attachment) => attachment.id !== id)
    );
  }

  /** Uploads a failed attachment of the draft, or of question card `questionMessageId`, again. */
  retryAttachment(id: string, questionMessageId?: string) {
    const attachments = this.attachmentsOf(questionMessageId);
    const existing = attachments.find((attachment) => attachment.id === id);
    if (!existing || existing.status !== "failed") {
      return;
    }
    if (this.localUploadFiles.has(id)) {
      this.setAttachmentsOf(
        questionMessageId,
        replaceAttachment(attachments, {
          ...existing,
          error: undefined,
          status: "uploading",
        })
      );
      this.startUpload(id);
      return;
    }
    if (this.conversationFiles.has(id)) {
      const error = this.tooManyAttachments(
        attachments.filter(
          (attachment) => attachment.id !== id && !isLocalAttachment(attachment)
        ).length
      );
      this.setAttachmentsOf(
        questionMessageId,
        replaceAttachment(attachments, {
          ...existing,
          error,
          status: error ? "failed" : "uploading",
        })
      );
      if (!error) this.startUpload(id);
      return;
    }

    const file = this.attachmentFiles.get(id);
    if (!file) {
      return;
    }

    // The retry re-validates against the upload-class count only — the same
    // per-class budget attachFiles admits under. Local refs must not consume
    // the image-upload allowance here either, or a retry could fail for a
    // selection that originally admitted.
    const validationError = validateAttachment(
      file,
      attachments.filter(
        (attachment) => attachment.id !== id && !isLocalAttachment(attachment)
      ).length,
      this.locale,
      this.env.transcodeAttachment !== undefined
    );
    this.setAttachmentsOf(
      questionMessageId,
      replaceAttachment(attachments, {
        ...existing,
        error: validationError,
        status: validationError ? "failed" : "uploading",
        refused: refusesAttachment(file, this.env.transcodeAttachment !== undefined)
          ? true
          : undefined,
      })
    );
    if (!validationError) this.startUpload(id);
  }

  /** The draft's attachments, or question card `questionMessageId`'s. */
  private attachmentsOf(questionMessageId: string | undefined) {
    return questionMessageId === undefined
      ? this.state.draftAttachments
      : this.questionAttachmentsOf(questionMessageId);
  }

  private setAttachmentsOf(
    questionMessageId: string | undefined,
    attachments: DraftAttachment[]
  ) {
    if (questionMessageId === undefined)
      this.setState({ draftAttachments: attachments });
    else this.setQuestionAttachments(questionMessageId, attachments);
  }

  /**
   * Puts the answer to a question card in the conversation as being sent: one message in the person's words that
   * replies to the question and says what was picked, with the images added to the card when it gives the other
   * answer. Its request id is the question's, so an answer another device already gave wins and this one is refused,
   * not added twice. An answer that failed is replaced. Undefined when the question is not in the conversation, an answer is on its way, an
   * image is not uploaded yet, or the answer says nothing.
   */
  enqueueAnswer(answer: QuestionAnswer): PendingSend | undefined {
    const question =
      this.state.messages
        .find((message) => message.messageId === answer.questionMessageId)
        ?.parts?.find((part) => part.kind === "question") ??
      this.findExternalQuestion?.(answer.questionMessageId);
    if (!question || question.kind !== "question") return undefined;
    const clientRequestId = `question-answer:${answer.questionMessageId}`;
    const earlier = this.state.pending.find(
      (item) => item.clientRequestId === clientRequestId
    );
    if (earlier?.status === "sending") return undefined;

    // The card's images belong to its other answer: an answer without one (a skip, or picks after the person left
    // Other) neither sends them nor waits for them.
    const attachments =
      answer.skipped || answer.other === undefined
        ? []
        : this.questionAttachmentsOf(answer.questionMessageId);
    if (attachments.some((attachment) => attachment.status !== "uploaded"))
      return undefined;
    const picked = question.choices.filter((choice) =>
      answer.choiceIds.includes(choice.id)
    );
    const other = answer.skipped ? undefined : answer.other?.trim() || undefined;
    if (!answer.skipped && picked.length === 0 && !other && attachments.length === 0) {
      return undefined;
    }

    // Several picks join with the locale's separator, not Intl.ListFormat: the Hermes that runs the core on Android
    // and iOS has no ListFormat.
    const words = answer.skipped
      ? question.skipBehavior === "dismiss"
        ? commaMessages.chat_question_dismiss_reply({}, { locale: this.locale })
        : commaMessages.chat_question_skip_reply({}, { locale: this.locale })
      : [
          picked.length === 1
            ? (picked[0]!.reply ?? picked[0]!.label)
            : picked
                .map((choice) => choice.label)
                .join(
                  commaMessages.chat_question_choice_separator(
                    {},
                    { locale: this.locale }
                  )
                ),
          other,
        ]
          .filter((part): part is string => Boolean(part))
          .join("\n\n");
    const text = composeMessageWithAttachments(
      words,
      attachments.flatMap((attachment) =>
        attachment.path ? [{ name: attachment.name, path: attachment.path }] : []
      )
    );
    const pending: PendingSend = {
      clientDeviceId: this.getClientDeviceId?.(),
      clientRequestId,
      createdAt: this.env.now(),
      error: undefined,
      questionAnswer: {
        questionMessageId: answer.questionMessageId,
        choiceIds: answer.skipped ? [] : picked.map((choice) => choice.id),
        ...(other !== undefined || (!answer.skipped && picked.length === 0)
          ? { other: other ?? "" }
          : {}),
        skipped: answer.skipped,
      },
      replyToMessageId: answer.questionMessageId,
      skills: undefined,
      status: "sending",
      text,
    };
    if (question.skipBehavior !== "dismiss" && !question.independent) {
      this.beginLocalReplyWait(clientRequestId);
    }
    const firstObservedSequence = this.nextObservationSequence();
    setBoundedObservation(
      this.clientRequestFirstObservedSequences,
      clientRequestId,
      firstObservedSequence
    );
    setBoundedObservation(
      this.messageFirstObservedSequences,
      `pending:${clientRequestId}`,
      firstObservedSequence
    );
    this.state = {
      ...this.state,
      activity: undefined,
      ...(this.state.participantStatus?.state !== "active"
        ? { participantStatus: undefined }
        : {}),
      pending: earlier
        ? replacePending(this.state.pending, pending)
        : [...this.state.pending, pending],
    };
    this.rebuildState({ emit: true });
    this.wake("now");
    return pending;
  }

  /**
   * Answers a question card (`enqueueAnswer`) and sends the answer. The card keeps its images while the answer is
   * on its way or failed, so a retry sends them again; they go when the card closes (`withoutClosedCardImages`).
   */
  answerQuestion(
    answer: QuestionAnswer
  ): Effect.Effect<CommaConversation | undefined, Error> {
    return Effect.suspend(() => {
      const pending = this.enqueueAnswer(answer);
      return pending ? this.transmit(pending) : Effect.succeed(this.state.conversation);
    });
  }

  /**
   * The cards' images without those of cards that closed however they closed: answered here or on another device,
   * skipped, answered by writing in the chat, or replaced by a later question. Their uploads stop and their bytes go.
   */
  private withoutClosedCardImages(
    messages: readonly ChatMessage[]
  ): ConversationChannelState["questionAttachments"] {
    const held = this.state.questionAttachments;
    if (!held) return held;
    let kept: Record<string, DraftAttachment[]> | undefined;
    const drop = (id: string) => {
      const images = held[id];
      if (!images || (kept && !(id in kept))) return;
      for (const image of images) {
        this.stopUpload(image.id);
        this.forgetFile(image.id);
      }
      kept ??= { ...held };
      delete kept[id];
    };
    const seen = new Set<string>();
    for (const m of messages) {
      const q = m.parts?.find((p) => p.kind === "question");
      if (q?.kind === "question") {
        seen.add(q.messageId);
        if (CLOSED_CARD.has(q.state.status)) drop(q.messageId);
      }
    }
    for (const id of Object.keys(held)) {
      if (!seen.has(id) && hasQuestionAnswerPart(this.qd.get(id))) drop(id);
    }
    if (!kept) return held;
    return Object.keys(kept).length > 0 ? kept : undefined;
  }

  private questionAttachmentsOf(questionMessageId: string) {
    return this.state.questionAttachments?.[questionMessageId] ?? [];
  }

  private setQuestionAttachments(
    questionMessageId: string,
    attachments: DraftAttachment[]
  ) {
    const next = { ...this.state.questionAttachments };
    if (attachments.length > 0) next[questionMessageId] = attachments;
    else delete next[questionMessageId];
    this.setState({
      questionAttachments: Object.keys(next).length > 0 ? next : undefined,
    });
  }

  refreshDerivedState() {
    this.rebuildState({ emit: true });
  }

  /**
   * Puts a message in the conversation as being sent (the draft consumed with it, unless `consumeDraft` is false), at
   * once: what the send is from that point. Undefined when there is nothing to send, or an attachment is not ready.
   * `transmit` sends it.
   */
  enqueueSend(
    text: string,
    options: {
      consumeDraft?: boolean;
      clientRequestId?: string;
      /** Files for this message alone, apart from the draft: they upload now and the message waits for them. */
      files?: AttachmentUploadInput[];
      messageType?: "quick_chat";
      localFiles?: CommaLocalFileRef[];
      screenContext?: import("@comma/chat-contract").ScreenContext;
      skills?: { location: string }[];
      replyToMessageId?: string;
    } = {}
  ): PendingSend | undefined {
    const consumeDraft = options.consumeDraft ?? true;
    const trimmed = text.trim();
    // A file still uploading goes with the message: it waits for the file, not the person.
    const draftUploads = consumeDraft
      ? this.state.draftAttachments.filter(
          (attachment) =>
            attachment.status === "uploading" ||
            (attachment.status === "uploaded" && attachment.path)
        )
      : [];
    // A file of the message's own that could never upload stays out of it; the rest of the message still goes.
    const ownUploads: { attachment: DraftAttachment; file: AttachmentUploadInput }[] =
      [];
    for (const file of options.files ?? []) {
      const invalid = validateAttachment(
        file,
        draftUploads.length + ownUploads.length,
        this.locale,
        this.env.transcodeAttachment !== undefined
      );
      if (invalid) continue;
      ownUploads.push({
        attachment: {
          error: undefined,
          id: this.createClientRequestId(),
          isImage:
            isImageAttachment(file.name) || isTranscodedImageAttachment(file.name),
          name: file.name,
          path: undefined,
          size: file.size,
          status: "uploading",
        },
        file,
      });
    }
    const hasBlockedAttachment =
      consumeDraft &&
      this.state.draftAttachments.some((attachment) => attachment.status === "failed");
    const uploads = [
      ...draftUploads,
      ...ownUploads.map(({ attachment }) => attachment),
    ];
    const uploading = uploads.some((attachment) => attachment.status === "uploading");
    // A local file the host could not upload goes as its ref.
    const localFiles = options.localFiles?.length
      ? options.localFiles.map((f) => ({ ...f }))
      : consumeDraft
        ? this.state.draftAttachments.flatMap((attachment) =>
            attachment.status === "uploaded" && attachment.localFile && !attachment.path
              ? [{ ...attachment.localFile }]
              : []
          )
        : [];
    // A file named by its path is listed now: the files still uploading are listed after it once they are up.
    const localPaths = consumeDraft
      ? this.state.draftAttachments.flatMap((attachment) =>
          attachment.localPath
            ? [
                {
                  name: attachment.name,
                  path: attachment.localPath,
                  local: true as const,
                },
              ]
            : []
        )
      : [];
    if (
      hasBlockedAttachment ||
      (!trimmed &&
        uploads.length === 0 &&
        localFiles.length === 0 &&
        localPaths.length === 0)
    ) {
      return undefined;
    }

    const withPaths = composeMessageWithAttachments(text, localPaths);
    const sendText = uploading ? withPaths : composeUploadedMessage(withPaths, uploads);
    const pending: PendingSend = {
      clientDeviceId: this.getClientDeviceId?.(),
      clientRequestId: options.clientRequestId ?? this.createClientRequestId(),
      createdAt: this.env.now(),
      error: undefined,
      localFiles: localFiles.length > 0 ? localFiles : undefined,
      screenContext: options.screenContext,
      messageType: options.messageType,
      skills: options.skills?.length ? options.skills : undefined,
      replyToMessageId: options.replyToMessageId,
      status: "sending",
      text: sendText,
      uploads: uploading ? uploads : undefined,
    };
    if (uploading) this.uploadingSends.add(pending.clientRequestId);
    const firstObservedSequence = this.nextObservationSequence();
    this.beginLocalReplyWait(pending.clientRequestId);
    setBoundedObservation(
      this.clientRequestFirstObservedSequences,
      pending.clientRequestId,
      firstObservedSequence
    );
    setBoundedObservation(
      this.messageFirstObservedSequences,
      `pending:${pending.clientRequestId}`,
      firstObservedSequence
    );
    if (consumeDraft) {
      for (const attachment of this.state.draftAttachments) {
        // A file the message waits for keeps its upload, and its bytes for a retry.
        if (uploading && pending.uploads?.includes(attachment)) continue;
        this.forgetFile(attachment.id);
        this.uploads.delete(attachment.id);
      }
    }
    this.state = {
      ...this.state,
      activity: undefined,
      draftAttachments: consumeDraft ? [] : this.state.draftAttachments,
      // The previous turn's terminal error describes a transcript position this
      // send just advanced, and the runtime clears it for the same reason. Held
      // until the next status arrives it reads as though the new message failed
      // too, so it goes out with the activity frame it mirrors.
      ...(this.state.participantStatus?.state !== "active"
        ? { participantStatus: undefined }
        : {}),
      pending: [...this.state.pending, pending],
      draft: consumeDraft ? "" : this.state.draft,
    };
    this.rebuildState({ emit: true });
    for (const { attachment, file } of ownUploads) {
      this.attachmentFiles.set(attachment.id, file);
      this.startUpload(attachment.id);
    }
    this.wake("now");
    return pending;
  }

  /** Enqueues a message and sends it: the conversation as the server has it then (as it was, with nothing to send). */
  send(
    text: string,
    options: {
      consumeDraft?: boolean;
      clientRequestId?: string;
      files?: AttachmentUploadInput[];
      messageType?: "quick_chat";
      localFiles?: CommaLocalFileRef[];
      screenContext?: import("@comma/chat-contract").ScreenContext;
      skills?: { location: string }[];
      replyToMessageId?: string;
    } = {}
  ): Effect.Effect<CommaConversation | undefined, Error> {
    return Effect.suspend(() => {
      const pending = this.enqueueSend(text, options);
      return pending ? this.transmit(pending) : Effect.succeed(this.state.conversation);
    });
  }

  /**
   * Shows a message in the conversation as being sent while its words are still being prepared: nothing goes to the
   * server until `retry` sends it with its final words, or `failHeld` ends it as a failed message. Called again
   * before that, it replaces the words. A message sent after it goes out after it.
   */
  hold(text: string, options: { clientRequestId: string; messageType?: "quick_chat" }) {
    const shown = this.state.pending.find(
      (item) => item.clientRequestId === options.clientRequestId
    );
    if (!shown) {
      if (this.enqueueSend(text, { ...options, consumeDraft: false }))
        this.heldSends.add(options.clientRequestId);
      return;
    }
    if (!this.heldSends.has(shown.clientRequestId) || !text.trim()) return;
    this.state = {
      ...this.state,
      pending: replacePending(this.state.pending, { ...shown, text }),
    };
    this.rebuildState({ emit: true });
  }

  /** Ends a held message as a failed one, which `retry` sends with the words it has. */
  failHeld(clientRequestId: string) {
    if (!this.heldSends.delete(clientRequestId)) return;
    const held = this.state.pending.find(
      (item) => item.clientRequestId === clientRequestId
    );
    if (!held) return;
    if (this.locallyAwaitedClientRequestId === clientRequestId) {
      this.clearLocalReplyWait();
    }
    this.state = {
      ...this.state,
      pending: replacePending(this.state.pending, {
        ...held,
        error: undefined,
        status: "failed",
      }),
    };
    this.rebuildState({ emit: true });
  }

  /** Sends a failed message again, or a held one, with its request id; `text` replaces its words. */
  retry(
    clientRequestId: string,
    text?: string
  ): Effect.Effect<CommaConversation | undefined, Error> {
    return Effect.suspend(() => this.#retry(clientRequestId, text));
  }

  #retry(
    clientRequestId: string,
    text: string | undefined
  ): Effect.Effect<CommaConversation | undefined, Error> {
    const pending = this.state.pending.find(
      (item) => item.clientRequestId === clientRequestId
    );
    if (!pending) {
      return Effect.succeed(this.state.conversation);
    }

    const retrying = {
      ...pending,
      ...(text === undefined ? {} : { text }),
      error: undefined,
      failureAction: undefined,
      status: "sending" as const,
      // A file that failed uploads again, if its bytes are still here; one that is not fails the send again.
      uploads: pending.uploads?.map((attachment) =>
        attachment.status === "failed" && this.holdsFile(attachment.id)
          ? { ...attachment, error: undefined, status: "uploading" as const }
          : attachment
      ),
    };
    this.beginLocalReplyWait(retrying.clientRequestId);
    this.state = {
      ...this.state,
      pending: replacePending(this.state.pending, retrying),
    };
    this.rebuildState({ emit: true });
    this.wake("now");
    // A message sent after a held one still waits until this one is answered.
    if (retrying.uploads || this.heldSends.delete(retrying.clientRequestId))
      this.uploadingSends.add(retrying.clientRequestId);
    for (const attachment of retrying.uploads ?? []) {
      if (attachment.status === "uploading" && !this.uploads.has(attachment.id)) {
        this.startUpload(attachment.id);
      }
    }

    return this.transmit(retrying);
  }

  discard(clientRequestId: string) {
    if (this.locallyAwaitedClientRequestId === clientRequestId) {
      this.clearLocalReplyWait();
    }
    const discarded = this.state.pending.find(
      (item) => item.clientRequestId === clientRequestId
    );
    for (const attachment of discarded?.uploads ?? []) {
      this.stopUpload(attachment.id);
      this.forgetFile(attachment.id);
    }
    this.heldSends.delete(clientRequestId);
    this.state = {
      ...this.state,
      pending: this.state.pending.filter(
        (pending) => pending.clientRequestId !== clientRequestId
      ),
    };
    this.rebuildState({ emit: true });
  }

  /** Sends an enqueued message: the conversation the server answered with; a failure marks the message failed. */
  transmit(pending: PendingSend): Effect.Effect<CommaConversation, Error> {
    return this.awaitUploads(pending).pipe(
      Effect.flatMap((ready) => this.transmitReady(ready)),
      Effect.tapError((error) =>
        Effect.sync(() => {
          const current = this.state.pending.find(
            (item) => item.clientRequestId === pending.clientRequestId
          );
          // A message discarded meanwhile stays gone.
          if (!current) return;
          if (this.locallyAwaitedClientRequestId === pending.clientRequestId) {
            this.clearLocalReplyWait();
          }
          const failed = {
            ...current,
            error: sendErrorDetail(error, this.locale),
            failureAction: sendFailureAction(error),
            status: "failed" as const,
          };
          this.state = {
            ...this.state,
            pending: replacePending(this.state.pending, failed),
          };
          this.rebuildState({ emit: true });
          if (
            pending.questionAnswer &&
            error instanceof CommaApiError &&
            error.status === 409 &&
            this.active
          ) {
            if (this.transportMode === "task-events") {
              this.taskDetailRefreshNeeded = true;
            }
            this.restartCurrentStreamOrPoll();
          }
        })
      ),
      Effect.ensuring(
        Effect.sync(() => {
          // A message held behind this one goes now.
          if (this.uploadingSends.delete(pending.clientRequestId)) this.emit();
        })
      )
    );
  }

  /**
   * The message once every file it waits for is uploaded and every message sent before it that waited for its own
   * files or words was answered; fails when one of its files failed, or the message went.
   */
  private awaitUploads(pending: PendingSend): Effect.Effect<PendingSend, Error> {
    return Effect.gen({ self: this }, function* () {
      for (;;) {
        const current = this.state.pending.find(
          (item) => item.clientRequestId === pending.clientRequestId
        );
        if (!current) {
          return yield* new ChatError("This message was discarded.");
        }
        if (!current.uploads) {
          const index = this.state.pending.indexOf(current);
          const behind = this.state.pending
            .slice(0, index)
            .some(
              (item) =>
                this.uploadingSends.has(item.clientRequestId) ||
                this.heldSends.has(item.clientRequestId)
            );
          if (!behind) return current;
          yield* this.changed();
          continue;
        }
        const failed = current.uploads.find(
          (attachment) => attachment.status === "failed"
        );
        if (failed) {
          return yield* new ChatError(
            failed.error ??
              commaMessages.chat_upload_failed({}, { locale: this.locale })
          );
        }
        if (
          !current.uploads.some(
            (attachment) =>
              attachment.status === "uploading" && this.uploads.has(attachment.id)
          )
        ) {
          // Nothing uploads any more (the channel stopped): nothing would end the wait.
          return yield* new ChatError(
            commaMessages.chat_upload_failed({}, { locale: this.locale })
          );
        }
        yield* this.changed();
      }
    });
  }

  /** Waits for the channel's next change. */
  private changed(): Effect.Effect<void> {
    return Effect.callback<void>((resume) => {
      const unsubscribe = this.subscribe(() => resume(Effect.void));
      return Effect.sync(unsubscribe);
    });
  }

  private transmitReady(pending: PendingSend): Effect.Effect<CommaConversation, Error> {
    const attrs: {
      clientRequestId: string;
      clientDeviceId?: string;
      localFiles?: CommaLocalFileRef[];
      screenContext?: import("@comma/chat-contract").ScreenContext;
      messageType?: "quick_chat";
      skills?: { location: string }[];
      replyToMessageId?: string;
      questionAnswer?: QuestionAnswer;
      text: string;
    } = {
      text: pending.text,
      clientRequestId: pending.clientRequestId,
    };
    if (pending.replyToMessageId) attrs.replyToMessageId = pending.replyToMessageId;
    if (pending.questionAnswer) attrs.questionAnswer = pending.questionAnswer;
    if (pending.clientDeviceId) attrs.clientDeviceId = pending.clientDeviceId;
    if (pending.messageType) attrs.messageType = pending.messageType;
    if (pending.skills?.length) {
      attrs.skills = pending.skills;
    }
    if (pending.localFiles?.length) {
      attrs.localFiles = pending.localFiles;
    }
    if (pending.screenContext) {
      attrs.screenContext = pending.screenContext;
    }
    return this.api.sendMessage(this, attrs).pipe(
      Effect.tap((conversation) =>
        Effect.sync(() => {
          if (conversation.kind === "agent_task") {
            this.transportMode = "task-events";
            this.taskEtag = undefined;
            this.taskDetailRefreshNeeded = true;
          }
          this.applyConversation(conversation);
          if (conversation.kind === "agent_task") this.restartCurrentStream();
          else this.wake("now");
        })
      )
    );
  }

  private startUpload(id: string) {
    this.stopUpload(id);
    // The upload can end before `fork` returns (a failure it meets at once): it is then never kept.
    let upload: Fiber.Fiber<void> | undefined;
    upload = this.env.runner.fork(
      this.upload(id).pipe(
        Effect.ensuring(
          Effect.sync(() => {
            if (upload !== undefined && this.uploads.get(id) === upload)
              this.uploads.delete(id);
          })
        )
      )
    );
    if (!upload.pollUnsafe()) this.uploads.set(id, upload);
  }

  private stopUpload(id: string) {
    const upload = this.uploads.get(id);
    if (!upload) return;
    this.uploads.delete(id);
    this.env.runner.interrupt(upload);
  }

  /** The bytes of a file the channel still uploads, or holds for its draft: what shows it before the server has it. */
  heldUpload(id: string): AttachmentUploadInput | undefined {
    return this.attachmentFiles.get(id);
  }

  /** Whether the channel still has what attachment `id` uploads from: its bytes, its local file or its message. */
  private holdsFile(id: string) {
    return (
      this.attachmentFiles.has(id) ||
      this.localUploadFiles.has(id) ||
      this.conversationFiles.has(id)
    );
  }

  private forgetFile(id: string) {
    this.attachmentFiles.delete(id);
    this.localUploadFiles.delete(id);
    this.conversationFiles.delete(id);
  }

  /** The attachment uploading as `id`: in the draft, added to a question card, or in a message that took it. */
  private findUpload(id: string): DraftAttachment | undefined {
    return (
      this.state.draftAttachments.find((item) => item.id === id) ??
      Object.values(this.state.questionAttachments ?? {})
        .flat()
        .find((item) => item.id === id) ??
      this.state.pending
        .flatMap((pending) => pending.uploads ?? [])
        .find((item) => item.id === id)
    );
  }

  /**
   * Records how an upload went, where the attachment is now. A message whose files are all uploaded lists them in
   * its text: it is then what it would have been had it been sent after the uploads.
   */
  private settleUpload(id: string, change: Partial<DraftAttachment>) {
    if (this.state.draftAttachments.some((item) => item.id === id)) {
      this.setState({
        draftAttachments: this.state.draftAttachments.map((item) =>
          item.id === id ? { ...item, ...change } : item
        ),
      });
      return;
    }
    const card = Object.entries(this.state.questionAttachments ?? {}).find(
      ([, attachments]) => attachments.some((item) => item.id === id)
    );
    if (card) {
      this.setQuestionAttachments(
        card[0],
        card[1].map((item) => (item.id === id ? { ...item, ...change } : item))
      );
      return;
    }
    const owner = this.state.pending.find((pending) =>
      pending.uploads?.some((item) => item.id === id)
    );
    if (!owner?.uploads) return;
    const uploads = owner.uploads.map((item) =>
      item.id === id ? { ...item, ...change } : item
    );
    const settled = uploads.every((item) => item.status === "uploaded");
    if (settled) for (const item of uploads) this.forgetFile(item.id);
    this.setState({
      pending: replacePending(
        this.state.pending,
        settled
          ? {
              ...owner,
              text: composeUploadedMessage(owner.text, uploads),
              uploads: undefined,
            }
          : { ...owner, uploads }
      ),
    });
  }

  /** Uploads an attachment (an image transcoded first, when it needs to be), and says how it went. */
  private upload(id: string): Effect.Effect<void> {
    return Effect.suspend(() => {
      const attachment = this.findUpload(id);
      if (!attachment || attachment.status !== "uploading") return Effect.void;
      const localFile = this.localUploadFiles.get(id);
      if (localFile && this.api.uploadLocalFile) {
        return this.settleUploaded(
          id,
          this.api.uploadLocalFile(this, {
            localFileRef: localFile.localFileRef,
            name: localFile.displayName,
            size: localFile.size,
          }),
          MAX_UPLOAD_BYTES
        );
      }
      const conversationFile = this.conversationFiles.get(id);
      if (conversationFile)
        return this.settleUploaded(
          id,
          this.api.storeConversationFile({
            ...conversationFile,
            groupId: this.groupId,
          }),
          MAX_UPLOAD_BYTES
        );
      const file = this.attachmentFiles.get(id);
      if (!file) return Effect.void;
      const transcode = this.env.transcodeAttachment;
      const source: Effect.Effect<AttachmentUploadInput, UploadFailure> =
        !isTranscodedImageAttachment(file.name)
          ? Effect.succeed(file)
          : transcode
            ? transcode(file).pipe(
                // A decoder failure is not an upload outcome the server named; the
                // user retries or removes the file either way.
                Effect.mapError(() => ({
                  message: commaMessages.chat_upload_failed(
                    {},
                    { locale: this.locale }
                  ),
                }))
              )
            : Effect.fail({
                message: commaMessages.chat_unsupported_attachment(
                  {},
                  { locale: this.locale }
                ),
              });
      return source.pipe(
        Effect.flatMap((ready) =>
          this.settleUploaded(
            id,
            this.api.uploadGroupFile(this, {
              data: ready.data,
              name: ready.name,
            }),
            MAX_ATTACHMENT_BYTES
          )
        ),
        Effect.catch((failure: UploadFailure) =>
          Effect.sync(() => {
            if (!this.holdsFile(id)) return;
            this.settleUpload(id, { error: failure.message, status: "failed" });
          })
        )
      );
    });
  }

  /** Records how upload `request` of attachment `id` went, if the channel still holds what it uploads. */
  private settleUploaded(
    id: string,
    request: Effect.Effect<CommaGroupFile, Error>,
    /** The most the route it went by takes, as a refusal for size tells it. */
    limit: number
  ): Effect.Effect<void> {
    return request.pipe(
      Effect.match({
        onSuccess: (uploaded) => {
          if (!this.holdsFile(id)) return;
          this.settleUpload(id, {
            error: undefined,
            refused: undefined,
            isImage: isImageAttachment(uploaded.name),
            name: uploaded.name,
            path: uploaded.path,
            size: uploaded.size,
            status: "uploaded",
          });
        },
        onFailure: (error) => {
          if (!this.holdsFile(id)) return;
          this.settleUpload(id, {
            error: uploadErrorMessage(error, this.locale, limit),
            status: "failed",
            refused: uploadRefused(error) ? true : undefined,
          });
        },
      })
    );
  }

  /** Wakes the connection: `now` polls at once if it waits; `refresh` also polls again once a poll under way ends. */
  private wake(input: "now" | "refresh") {
    if (this.connection) Effect.runSync(Queue.offer(this.connection.inputs, input));
  }

  /** Restarts the poll under way, or polls at once if none is. */
  private restartCurrentStreamOrPoll() {
    this.activeStreamIncarnation = undefined;
    if (this.connection) Effect.runSync(Queue.offer(this.connection.inputs, "kick"));
  }

  private closeConnection() {
    const connection = this.connection;
    if (!connection) return;
    this.connection = undefined;
    this.env.runner.close(connection.scoped);
  }

  /**
   * The connection: one fiber polls, one poll at a time, and waits between polls (the reconnect delay, a backoff
   * after a network error) until the delay passes or something wakes it. A restart stops the poll under way and
   * polls again at once; one that comes while it waits polls again right after the next poll. It ends with the
   * channel's scope, or on an error it cannot retry.
   */
  private connect(inputs: Queue.Queue<ConnectionInput>): Effect.Effect<void> {
    return Effect.gen({ self: this }, function* () {
      let delay: PollDelay = 0;
      let restartAfter = false;
      for (;;) {
        if (delay !== 0) {
          const until = delay === "idle" ? undefined : this.env.now() + delay;
          for (;;) {
            const wait =
              until === undefined
                ? Effect.never
                : Effect.sleep(Duration.millis(Math.max(0, until - this.env.now())));
            const woke = yield* Effect.raceFirst(
              wait.pipe(Effect.as("timer" as const)),
              Queue.take(inputs)
            );
            if (woke !== "restart") break;
            restartAfter = true;
          }
        }
        if (!this.active) return;
        if (!this.env.visibility?.isVisible()) {
          this.setState({ connection: "paused" });
          delay = "idle";
          continue;
        }
        let refreshAfter = false;
        // The poll's identity as well as its cancel: its callbacks check it (`abortController`), and a restart aborts it
        // before the fiber is stopped, so nothing the old poll still delivers lands.
        // @effect-diagnostics-next-line abortControllerInEffect:off
        const controller = new AbortController();
        const poll = yield* Effect.forkChild(
          this.pollOnce(controller),
          // The poll starts as it is asked for, as a call would: what it sends goes out now.
          { startImmediately: true }
        );
        let outcome: PollOutcome = "stale";
        for (;;) {
          const next = yield* Effect.raceFirst(
            Fiber.join(poll).pipe(Effect.map((done) => ({ done }))),
            Queue.take(inputs).pipe(Effect.map((input) => ({ input })))
          );
          if ("done" in next) {
            outcome = next.done;
            break;
          }
          if (next.input === "now") continue;
          if (next.input === "refresh") {
            refreshAfter = true;
            if (this.transportMode !== "task-events") continue;
          }
          // A restart (a kick, or a refresh of a task's detail): the poll under way stops (its callbacks fenced
          // first), and another starts at once. What else its caller asks in the same turn rides on that one poll.
          this.activeStreamIncarnation = undefined;
          controller.abort();
          yield* Effect.promise(() => Promise.resolve());
          for (const input of yield* Queue.clear(inputs))
            if (input === "refresh") refreshAfter = true;
          yield* Fiber.interrupt(poll);
          restartAfter = true;
          break;
        }
        if (outcome === "fatal") return;
        if (refreshAfter && this.transportMode === "task-events")
          this.taskDetailRefreshNeeded = true;
        delay =
          refreshAfter || restartAfter ? 0 : outcome === "stale" ? "idle" : outcome;
        restartAfter = false;
      }
    });
  }

  /** One poll: the conversation's detail and its stream; when to poll next, as far as it says. */
  private pollOnce(controller: AbortController): Effect.Effect<PollOutcome> {
    return Effect.suspend(() => {
      const pollEpoch = this.epoch;
      let streamIncarnation: number | undefined;
      this.abortController = controller;
      this.setState({
        connection:
          this.state.lastBackoffMs > 0
            ? "reconnecting"
            : this.state.connection === "live"
              ? "live"
              : "connecting",
        status: this.state.conversation ? "ready" : "loading",
      });

      return Effect.gen({ self: this }, function* () {
        if (this.transportMode !== "events") {
          const taskHandled =
            this.transportMode === "task-events" && !this.taskDetailRefreshNeeded
              ? true
              : yield* this.pollDetail(controller, pollEpoch);

          if (taskHandled) {
            if (controller.signal.aborted) return "stale" as const;
            yield* this.streamTaskInvalidations(controller, pollEpoch);

            if (this.active && pollEpoch === this.epoch && !controller.signal.aborted) {
              this.setState({
                connection: "live",
                errorKind: undefined,
                lastBackoffMs: 0,
                status: "ready",
              });
              // A task's invalidation stream ended: the next one opens at once.
              return 0;
            }
            return "stale" as const;
          }
        }

        const currentStreamIncarnation = ++this.nextStreamIncarnation;
        streamIncarnation = currentStreamIncarnation;
        this.activeStreamIncarnation = currentStreamIncarnation;
        this.activityStreamIncarnation = currentStreamIncarnation;
        this.activitySnapshotReadyIncarnation = undefined;
        this.suppressNextInvalidation = false;
        // The producer cursor is a high watermark that must survive reconnects:
        // clearing it here would let a stale same-epoch frame with a lower
        // sequence, or the first frame of a retired epoch, re-establish an old
        // baseline and roll the Activity presentation backwards.
        this.visibleReplyPresentation = beginVisibleReplyStream(
          this.visibleReplyPresentation,
          currentStreamIncarnation
        );

        const streamOpts: Parameters<CommaApiClient["streamConversationEvents"]>[1] = {
          onEvent: (event, eventName) => {
            if (
              this.active &&
              pollEpoch === this.epoch &&
              this.activeStreamIncarnation === currentStreamIncarnation &&
              !controller.signal.aborted
            ) {
              if (
                this.state.connection !== "live" ||
                this.state.lastBackoffMs !== 0 ||
                this.state.errorKind !== undefined ||
                (this.state.syncWarning !== undefined &&
                  this.state.syncWarning !== "suspect-empty")
              ) {
                this.setState({
                  connection: "live",
                  errorKind: undefined,
                  lastBackoffMs: 0,
                  status: "ready",
                  syncWarning:
                    this.state.syncWarning === "suspect-empty"
                      ? "suspect-empty"
                      : undefined,
                });
              }
              this.handleEvent(event, eventName, currentStreamIncarnation);
            }
          },
        };
        if (this.streamWaitMs !== undefined) {
          streamOpts.waitMs = this.streamWaitMs;
        }
        // Messages never change once written: what is held is not sent again, only what came after it.
        const heldThrough = this.coverage.tail?.[1];
        if (heldThrough !== undefined) streamOpts.afterSeq = heldThrough;
        if (
          this.messageScope !== undefined &&
          this.state.conversation?.kind !== "agent_task"
        ) {
          streamOpts.scope = this.messageScope;
          if (streamOpts.afterSeq !== undefined && this.messageScope === "main") {
            const openIds = this.qIds();
            if (openIds.length > 0) streamOpts.openQuestionIds = openIds;
          }
        }

        yield* this.api.streamConversationEvents(this, streamOpts);

        if (
          !this.active ||
          pollEpoch !== this.epoch ||
          this.activeStreamIncarnation !== currentStreamIncarnation
        ) {
          return "stale" as const;
        }

        this.setState({
          connection: "live",
          errorKind: undefined,
          lastBackoffMs: 0,
          status: "ready",
          syncWarning:
            this.state.syncWarning === "suspect-empty" ? "suspect-empty" : undefined,
        });
        return this.nextStreamDelay();
      }).pipe(
        Effect.tap(() =>
          Effect.sync(() => {
            this.refusedOnce = false;
          })
        ),
        Effect.catch((error: Error) =>
          Effect.sync(() =>
            !this.active || pollEpoch !== this.epoch || controller.signal.aborted
              ? ("stale" as const)
              : this.handlePollError(error)
          )
        ),
        Effect.ensuring(
          Effect.sync(() => {
            if (
              streamIncarnation !== undefined &&
              this.activeStreamIncarnation === streamIncarnation
            ) {
              this.activeStreamIncarnation = undefined;
            }
            if (this.abortController === controller) {
              this.abortController = undefined;
            }
          })
        )
      );
    });
  }

  private pollDetail(
    controller: AbortController,
    pollEpoch: number
  ): Effect.Effect<boolean, Error> {
    return Effect.gen({ self: this }, function* () {
      // What is held is not read again, only the messages after it.
      const heldThrough = this.coverage.tail?.[1];
      const result = yield* this.api.pollConversation(this, {
        ...(this.taskEtag ? { etag: this.taskEtag } : {}),
        ...(heldThrough !== undefined ? { afterSeq: heldThrough } : {}),
      });

      if (!this.active || pollEpoch !== this.epoch || controller.signal.aborted) {
        return true;
      }

      if (result.conversation) {
        this.transportMode =
          result.conversation.kind === "agent_task" ? "task-events" : "events";
        if (result.conversation.kind === "user_chat" && this.messageScope === "main") {
          // Do not populate main-timeline coverage with unfiltered messages; the SSE
          // stream immediately below opens with `scope=main` for the canonical window.
          this.state = {
            ...this.state,
            conversation: { ...result.conversation, messages: [] },
          };
          return false;
        }
        this.applyConversation(result.conversation, {
          emit: result.conversation.kind !== "agent_task",
          resumed: result.conversation.after_seq !== undefined,
        });
      }

      if (this.transportMode !== "task-events") {
        return false;
      }

      this.taskEtag = result.etag;
      this.taskDetailRefreshNeeded = false;
      this.setState({
        connection: "live",
        errorKind: undefined,
        lastBackoffMs: 0,
        status: "ready",
        syncWarning:
          this.state.syncWarning === "suspect-empty" ? "suspect-empty" : undefined,
      });

      return true;
    });
  }

  private streamTaskInvalidations(
    controller: AbortController,
    pollEpoch: number
  ): Effect.Effect<void, Error> {
    // Keep the last reliable snapshot through finite-wait EOF and reconnect.
    // Only this incarnation can replace it; stop/auth loss clears the scope.
    return this.api.streamConversationListEvents(this, {
      onParticipantStatuses: (event) => {
        if (
          !this.active ||
          this.abortController !== controller ||
          pollEpoch !== this.epoch ||
          controller.signal.aborted ||
          event.group_id !== this.groupId ||
          event.conversation_id !== this.conversationId
        )
          return;
        const nextBoundWorker: ChatBoundWorker | undefined = event.bound_worker
          ? {
              participantId: event.bound_worker.participant_id,
              actorId: event.bound_worker.actor_id,
              name: event.bound_worker.name,
            }
          : undefined;
        const boundWorker = sameBoundWorker(this.state.boundWorker, nextBoundWorker)
          ? this.state.boundWorker
          : nextBoundWorker;
        const nextParticipantStatuses: ChatParticipantStatus[] = event.participants.map(
          (p) => ({
            conversationId: p.conversation_id,
            participantId: p.participant_id,
            actorId: p.actor_id,
            actorRole: p.actor_role,
            name: p.name,
            state: p.state,
            status: p.status,
            updatedAt: p.updated_at,
            ...(p.state === "active" && p.wait_tool ? { waitTool: p.wait_tool } : {}),
            ...(p.state === "active" && p.wait_started_at !== undefined
              ? { waitStartedAt: p.wait_started_at }
              : {}),
            ...(p.state === "active" && p.tool_name ? { toolName: p.tool_name } : {}),
            ...(p.state === "active" && p.tool_goal ? { toolGoal: p.tool_goal } : {}),
            ...(p.state === "active" && p.tool_target
              ? { toolTarget: p.tool_target }
              : {}),
            ...(p.issue ? { issue: p.issue } : {}),
            ...(p.issue && participantIssueDetail(p.issue_detail)
              ? { issueDetail: participantIssueDetail(p.issue_detail) }
              : {}),
          })
        );
        const participantStatuses = sameParticipantStatuses(
          this.state.participantStatuses,
          nextParticipantStatuses
        )
          ? this.state.participantStatuses
          : nextParticipantStatuses;
        const nextWorkerSessions: ChatWorkerSession[] | undefined =
          event.worker_sessions && event.worker_sessions.length > 0
            ? event.worker_sessions.map((ws) => ({
                participantId: ws.participant_id,
                ...(ws.actor_id ? { actorId: ws.actor_id } : {}),
                slot: ws.slot,
                label: ws.label,
                ...(ws.model ? { model: ws.model } : {}),
                ...(ws.runtime ? { runtime: ws.runtime } : {}),
                isPrimary: ws.is_primary,
                ...(ws.subscribed !== undefined ? { subscribed: ws.subscribed } : {}),
                state: ws.state,
                status: ws.status,
                ...(ws.updated_at !== undefined ? { updatedAt: ws.updated_at } : {}),
                ...(ws.issue ? { issue: ws.issue } : {}),
                ...(ws.issue && participantIssueDetail(ws.issue_detail)
                  ? { issueDetail: participantIssueDetail(ws.issue_detail) }
                  : {}),
              }))
            : undefined;
        const workerSessions = sameWorkerSessions(
          this.state.workerSessions,
          nextWorkerSessions
        )
          ? this.state.workerSessions
          : nextWorkerSessions;
        const nextTaskRun = this.rememberTaskRun(taskRun(event.run));
        if (
          boundWorker === this.state.boundWorker &&
          participantStatuses === this.state.participantStatuses &&
          workerSessions === this.state.workerSessions &&
          nextTaskRun === this.state.taskRun
        ) {
          return;
        }
        this.setState({
          boundWorker,
          taskRun: nextTaskRun,
          participantStatuses,
          workerSessions,
        });
      },
      waitMs: TASK_EVENT_WAIT_MS,
      onEvent: (event) => {
        if (
          !this.active ||
          this.abortController !== controller ||
          pollEpoch !== this.epoch ||
          controller.signal.aborted ||
          event.group_id !== this.groupId ||
          event.kind !== "agent_task"
        ) {
          return;
        }

        if (this.state.connection !== "live" || this.state.lastBackoffMs !== 0) {
          this.setState({
            connection: "live",
            errorKind: undefined,
            lastBackoffMs: 0,
            status: "ready",
          });
        }

        if (event.version === this.taskListVersion) return;

        this.taskListVersion = event.version;
        this.taskDetailRefreshNeeded = true;
        this.restartCurrentStream();
      },
    });
  }

  private handleEvent(
    event: CommaConversationEvent,
    eventName: string,
    streamIncarnation: number
  ) {
    if (eventName === "participant_status" || event.type === "participant_status") {
      this.applyParticipantStatus(event, streamIncarnation);
      return;
    }

    if (
      eventName === "participant_status_cleared" ||
      event.type === "participant_status_cleared"
    ) {
      this.applyParticipantStatusClear(event, streamIncarnation);
      return;
    }

    if (eventName === "activity" || event.type === "activity") {
      this.applyActivity(event, streamIncarnation);
      return;
    }

    if (isAssistantDraftEvent(event, eventName)) {
      this.applyAssistantDraft(event, streamIncarnation);
      return;
    }

    if (
      (eventName === "message" || event.type === "message") &&
      event.message !== undefined &&
      typeof event.message === "object"
    ) {
      this.applyLiveMessageEvent(event, streamIncarnation);
      return;
    }

    if (isUserMessageCreated(event, eventName)) {
      this.recordMessageObservation(event);
      return;
    }

    if (isAssistantMessageCreated(event, eventName)) {
      this.recordMessageObservation(event);
      this.restartCurrentStream();
      return;
    }

    if (
      eventName === "conversation_invalidated" ||
      event.type === "conversation_invalidated"
    ) {
      if (this.suppressNextInvalidation) {
        this.suppressNextInvalidation = false;
        return;
      }
      this.restartCurrentStream();
      return;
    }

    if (eventName !== "snapshot" && event.type !== "snapshot") {
      return;
    }

    this.suppressNextInvalidation = false;
    const raw = event as CommaConversationEvent & Record<string, unknown>;
    this.detectStreamCapability(event);
    const nextConversation: CommaConversation = {
      group_id: event.group_id ?? this.state.conversation?.group_id ?? this.groupId,
      id: event.conversation_id ?? this.state.conversation?.id ?? this.conversationId,
      // `/events` is a user_chat-only contract; agent_task detail follows the
      // Group Task-list invalidation stream and exact conditional reads.
      kind: "user_chat",
      title: stringValue(raw.title) ?? this.state.conversation?.title ?? "",
      status: event.status ?? this.state.conversation?.status ?? "completed",
      activity_status:
        stringValue(raw.activity_status) ?? this.state.conversation?.activity_status,
      messages: event.messages ?? this.state.conversation?.messages ?? [],
      created_at: this.state.conversation?.created_at,
      updated_at: this.state.conversation?.updated_at,
    };

    const participantDraft = this.snapshotParticipantDraft(event);
    this.applyConversation(nextConversation, {
      eventStatus: event.status,
      resumed: event.after_seq !== undefined,
      streamIncarnation,
      participantDraft,
      participantStatus: participantStatusValue(
        event.participant_status,
        this.conversationId
      ),
      unreadThreadCount: event.unread_thread_count,
      threadsIndexed: event.threads_indexed,
      appliedScope: event.applied_scope,
      questionAnswers: event.question_answers,
    });
    this.onThreadEvent?.({
      kind: "snapshot",
      unreadThreadCount: event.unread_thread_count,
      threadsIndexed: event.threads_indexed,
      appliedScope: event.applied_scope,
    });
    this.onThreadEvent?.({
      kind: "draft",
      draft: this.visibleReplyPresentation.activeDraft,
    });
    this.activitySnapshotReadyIncarnation = streamIncarnation;
  }

  getMessageScope(): ChatThreadScope | undefined {
    return this.messageScope;
  }

  isFoldingThreadReplies(): boolean {
    return this.shouldFoldThreadReplies(this.state.conversation?.kind ?? "user_chat");
  }

  private shouldFoldThreadReplies(kind: CommaConversationKind): boolean {
    return kind === "user_chat" && this.messageScope === "main";
  }

  private filterVisibleRawMessages(
    raw: SalixMessage[],
    kind: CommaConversationKind
  ): SalixMessage[] {
    if (!this.shouldFoldThreadReplies(kind)) return raw;
    return raw.filter(
      (m) => !m.thread_root_message_id || m.thread_root_message_id === m.message_id
    );
  }

  private visibleMainPending(): PendingSend[] {
    const kind = this.state.conversation?.kind ?? "user_chat";
    if (!this.shouldFoldThreadReplies(kind)) return this.state.pending;
    if (
      !this.state.pending.some((item) =>
        Boolean(item.replyToMessageId || item.questionAnswer)
      )
    ) {
      return this.state.pending;
    }
    return this.state.pending.filter(
      (item) => !item.replyToMessageId && !item.questionAnswer
    );
  }

  /**
   * Switches the active message scope (`"main"` vs `"all"`) for a `user_chat` without
   * losing composer draft, attachments, pending sends, or runtime status.
   * Never folds or alters `agent_task` conversations.
   */
  setMessageScope(nextScope: ChatThreadScope | undefined) {
    if (
      this.state.conversation?.kind === "agent_task" ||
      this.transportMode === "task-events"
    ) {
      return;
    }
    const prevEffective: ChatThreadScope = this.messageScope ?? "all";
    const nextEffective: ChatThreadScope = nextScope ?? "all";
    this.messageScope = nextScope;
    if (prevEffective === nextEffective) return;

    this.epoch += 1;
    this.loadingOlder = false;
    this.fillingGaps = false;
    this.serverMessages = [];
    this.coverage = SeqCoverage.EMPTY;
    this.historyHead = undefined;
    this.suppressNextInvalidation = false;
    this.seenFoldedReplyIds.clear();
    this.qd.clear();
    this.uqd.clear();
    this.ql = [];
    this.qc = undefined;
    this.qCur = 0;
    this.qpCur = 0;
    this.highestObservedSeq = undefined;
    this.state = {
      ...this.state,
      serverMessages: [],
      history: undefined,
      appliedScope: nextScope,
    };
    this.rebuildState({ emit: true });
    if (this.active) {
      this.restartCurrentStreamOrPoll();
    }
  }

  private setThreadRootMuted(rootMessageId: string, muted: boolean) {
    if (muted) {
      this.mutedThreadRoots.delete(rootMessageId);
      this.mutedThreadRoots.add(rootMessageId);
      if (this.mutedThreadRoots.size > 512) {
        const oldest = this.mutedThreadRoots.values().next().value;
        if (oldest !== undefined) this.mutedThreadRoots.delete(oldest);
      }
    } else {
      this.mutedThreadRoots.delete(rootMessageId);
    }
  }

  private isMutedThreadReply(
    message: ChatMessage,
    incomingSummary?: ChatThreadSummary,
    rawMutedMessageIds?: ReadonlySet<string>
  ): boolean {
    const rootId = message.threadRootMessageId;
    if (!rootId || rootId === message.messageId) return false;
    if (incomingSummary !== undefined && incomingSummary.rootMessageId === rootId) {
      return incomingSummary.muted === true;
    }
    if (rawMutedMessageIds?.has(message.messageId)) {
      return true;
    }
    const root = this.serverMessages.find((m) => m.messageId === rootId);
    if (root?.threadSummary) {
      return root.threadSummary.muted === true;
    }
    return this.mutedThreadRoots.has(rootId);
  }

  private emitCanonicalMessagesAppended(
    conversation: CommaConversation,
    messages: readonly ChatMessage[],
    incomingSummary?: ChatThreadSummary,
    rawMutedMessageIds?: ReadonlySet<string>
  ) {
    if (!this.onCanonicalMessagesAppended || messages.length === 0) return;
    const delivered = messages.map((message) => {
      if (
        !message.notice ||
        !this.isMutedThreadReply(message, incomingSummary, rawMutedMessageIds)
      ) {
        return message;
      }
      const { notice: _mutedNotice, ...withoutNotice } = message;
      return withoutNotice;
    });
    this.onCanonicalMessagesAppended({ conversation, messages: delivered });
  }

  /** O(1) patches a single root message's `threadSummary` and optional `unreadThreadCount` in place. */
  applyThreadSummaryPatch(
    rootMessageId: string,
    patch: Partial<ChatThreadSummary>,
    unreadThreadCount?: number
  ) {
    if (patch.muted !== undefined) {
      this.setThreadRootMuted(rootMessageId, patch.muted);
    }
    let changed = false;
    let nextServerMessages = this.serverMessages;
    const index = this.serverMessages.findIndex((m) => m.messageId === rootMessageId);
    if (index >= 0) {
      const current = this.serverMessages[index]!;
      if (current.threadSummary) {
        const merged: ChatThreadSummary = { ...current.threadSummary, ...patch };
        if (!sameThreadSummary(current.threadSummary, merged)) {
          nextServerMessages = this.serverMessages.slice();
          nextServerMessages[index] = {
            ...current,
            threadSummary: share(current.threadSummary, merged),
          };
          this.serverMessages = nextServerMessages;
          changed = true;
        }
      }
    }
    const nextUnreadCount =
      unreadThreadCount !== undefined
        ? unreadThreadCount
        : this.state.unreadThreadCount;
    if (nextUnreadCount !== this.state.unreadThreadCount) {
      changed = true;
    }
    if (!changed) return;
    this.state = {
      ...this.state,
      serverMessages: this.serverMessages,
      ...(nextUnreadCount !== undefined ? { unreadThreadCount: nextUnreadCount } : {}),
    };
    this.rebuildState({ emit: true });
  }

  /** O(N_visible) marks all loaded root summaries read up to `threadsReadAllSeq`. */
  markAllThreadsReadLocal(threadsReadAllSeq: number, unreadThreadCount: number) {
    let changed = unreadThreadCount !== this.state.unreadThreadCount;
    const nextServerMessages = this.serverMessages.map((msg) => {
      const summary = msg.threadSummary;
      if (!summary) return msg;
      const nextReadSeq = Math.max(summary.readSeq, threadsReadAllSeq);
      const nextUnread = summary.muted ? false : summary.lastReplySeq > nextReadSeq;
      if (summary.readSeq === nextReadSeq && summary.unread === nextUnread) return msg;
      changed = true;
      return {
        ...msg,
        threadSummary: { ...summary, readSeq: nextReadSeq, unread: nextUnread },
      };
    });
    if (!changed) return;
    this.serverMessages = nextServerMessages;
    this.state = {
      ...this.state,
      serverMessages: this.serverMessages,
      unreadThreadCount,
    };
    this.rebuildState({ emit: true });
  }

  /**
   * 100x zero-reconnect SSE `event: message` hot path: incrementally merges one
   * committed `SalixMessage` (and optional `thread_summary`), reconciles pending/draft,
   * and suppresses the immediately following legacy `conversation_invalidated` frame.
   */
  private applyLiveMessageEvent(
    event: CommaConversationEvent,
    streamIncarnation: number
  ) {
    const rawMessage = event.message;
    if (!rawMessage || typeof rawMessage !== "object") return;
    // Never establish canonical baseline or suppress invalidation before the first snapshot arrives.
    if (!this.hasObservedCanonicalSnapshot) {
      return;
    }

    const kind: CommaConversationKind = this.state.conversation?.kind ?? "user_chat";
    const foldReplies = this.shouldFoldThreadReplies(kind);
    const liveDegraded =
      this.state.threadsIndexed === false || this.state.appliedScope === "all";
    const prevTail = this.coverage.tail?.[1];
    const seq = messageSeq(rawMessage);
    const existingById = this.serverMessages.find(
      (m) => m.messageId === rawMessage.message_id
    );
    const normalizedList = normalizeServerMessages(
      [rawMessage],
      existingById ? [existingById] : [],
      kind,
      this.conversationId
    );
    if (seq !== undefined) {
      this.coverage =
        foldReplies && !liveDegraded && prevTail !== undefined && seq > prevTail
          ? this.coverage.add(prevTail, seq)
          : this.coverage.addRuns([seq]);
    }
    const normalized = normalizedList[0];
    const incomingSummary = event.thread_summary
      ? normalizeThreadSummary(event.thread_summary)
      : undefined;

    if (!normalized) {
      if (
        foldReplies ||
        prevTail === undefined ||
        seq === undefined ||
        seq <= prevTail + 1
      ) {
        this.suppressNextInvalidation = true;
      }
      return;
    }

    this.recordConversationObservations([normalized]);
    this.settleLocallyAwaitedReplyFromTranscript([normalized]);
    this.notifyCommittedLocalFiles([rawMessage]);

    const rootId = normalized.threadRootMessageId ?? rawMessage.thread_root_message_id;
    const isThreadReply = Boolean(rootId && rootId !== normalized.messageId);
    if (incomingSummary !== undefined) {
      this.setThreadRootMuted(incomingSummary.rootMessageId, incomingSummary.muted);
    } else if (rootId && rawMessage.thread_muted !== undefined) {
      this.setThreadRootMuted(rootId, rawMessage.thread_muted);
    }
    const wasAlreadyKnown =
      existingById !== undefined || this.seenFoldedReplyIds.has(normalized.messageId);
    const newestKnownSeq = this.highestObservedSeq;
    if (
      seq !== undefined &&
      (this.highestObservedSeq === undefined || seq > this.highestObservedSeq)
    ) {
      this.highestObservedSeq = seq;
    }
    if (isThreadReply && foldReplies) {
      this.seenFoldedReplyIds.add(normalized.messageId);
      if (this.seenFoldedReplyIds.size > 256) {
        const oldest = this.seenFoldedReplyIds.values().next().value;
        if (oldest !== undefined) this.seenFoldedReplyIds.delete(oldest);
      }
    }

    let prevRootUnread: boolean | undefined;
    let nextServerMessages = this.serverMessages;
    if (isThreadReply && foldReplies) {
      // Main timeline folded mode: do NOT insert thread reply into main messages;
      // record folded user question deciders (always unverified until authoritative sidecar) and patch summary.
      const ownQa = Boolean(
        normalized.clientRequestId &&
        this.state.pending.some(
          (p) => p.questionAnswer && p.clientRequestId === normalized.clientRequestId
        )
      );
      if (normalized.role === "user" && (!liveDegraded || ownQa)) {
        this.recQd([normalized], ownQa, false);
      }
      if (incomingSummary) {
        const rootIdx = nextServerMessages.findIndex(
          (m) => m.messageId === incomingSummary.rootMessageId
        );
        if (rootIdx >= 0) {
          const rootMsg = nextServerMessages[rootIdx]!;
          prevRootUnread = rootMsg.threadSummary?.unread;
          const nextSummary = normalizeThreadSummary(
            event.thread_summary!,
            rootMsg.threadSummary
          );
          if (rootMsg.threadSummary !== nextSummary) {
            nextServerMessages = nextServerMessages.slice();
            nextServerMessages[rootIdx] = { ...rootMsg, threadSummary: nextSummary };
          }
        }
      }
    } else {
      // Root message or inline (`scope=all`) mode: incrementally upsert into serverMessages.
      const existingIdx = nextServerMessages.findIndex(
        (m) => m.messageId === normalized.messageId
      );
      if (existingIdx >= 0) {
        const existing = nextServerMessages[existingIdx]!;
        if (existing !== normalized && !sameMessage(existing, normalized)) {
          nextServerMessages = nextServerMessages.slice();
          nextServerMessages[existingIdx] = share(existing, normalized);
        }
      } else {
        const last = nextServerMessages[nextServerMessages.length - 1];
        if (
          !last ||
          last.seq === undefined ||
          normalized.seq === undefined ||
          normalized.seq >= last.seq
        ) {
          nextServerMessages = [...nextServerMessages, normalized];
        } else {
          nextServerMessages = bySeq([...nextServerMessages, normalized]);
        }
      }
      // Also update the root's threadSummary if this message carried one.
      if (incomingSummary) {
        const rootIdx = nextServerMessages.findIndex(
          (m) => m.messageId === incomingSummary.rootMessageId
        );
        if (rootIdx >= 0) {
          const rootMsg = nextServerMessages[rootIdx]!;
          prevRootUnread = rootMsg.threadSummary?.unread;
          const nextSummary = normalizeThreadSummary(
            event.thread_summary!,
            rootMsg.threadSummary
          );
          if (rootMsg.threadSummary !== nextSummary) {
            if (nextServerMessages === this.serverMessages) {
              nextServerMessages = nextServerMessages.slice();
            }
            nextServerMessages[rootIdx] = { ...rootMsg, threadSummary: nextSummary };
          }
        }
      }
    }

    this.serverMessages = nextServerMessages;

    const reconciledPending = reconcilePending(this.state.pending, [normalized]);

    // Retire the streaming assistant draft when the committed assistant message arrives.
    const activeDraft = this.visibleReplyPresentation.activeDraft;
    const activeDraftRootId = activeDraft?.threadRootMessageId;
    const messageThreadRootId = isThreadReply ? rootId : undefined;
    const sameSourceMessage = Boolean(
      normalized.replyToMessageId &&
      activeDraft?.sourceMessageIds.includes(normalized.replyToMessageId)
    );
    const isDifferentThreadDraft =
      this.state.conversation?.kind === "user_chat" &&
      activeDraft !== undefined &&
      !sameSourceMessage &&
      activeDraftRootId !== messageThreadRootId;
    if (normalized.role === "assistant" && activeDraft && !isDifferentThreadDraft) {
      this.visibleReplyPresentation = reconcileVisibleReplySnapshot(
        this.visibleReplyPresentation,
        streamIncarnation,
        [normalized],
        undefined
      );
      this.onThreadEvent?.({
        kind: "draft",
        draft: this.visibleReplyPresentation.activeDraft,
      });
    }

    if (
      this.onCanonicalMessagesAppended &&
      this.state.conversation &&
      !wasAlreadyKnown &&
      (newestKnownSeq === undefined ||
        normalized.seq === undefined ||
        normalized.seq > newestKnownSeq)
    ) {
      const rawMutedMessageIds =
        rawMessage.thread_muted === true ? new Set([normalized.messageId]) : undefined;
      this.emitCanonicalMessagesAppended(
        this.state.conversation,
        [normalized],
        incomingSummary,
        rawMutedMessageIds
      );
    }

    this.onThreadEvent?.({
      kind: "message",
      message: normalized,
      summary: incomingSummary,
    });

    let nextUnreadThreadCount = this.state.unreadThreadCount;
    if (event.unread_thread_count !== undefined) {
      nextUnreadThreadCount = event.unread_thread_count;
    } else if (incomingSummary && nextUnreadThreadCount !== undefined) {
      if (prevRootUnread !== undefined) {
        if (!prevRootUnread && incomingSummary.unread) {
          nextUnreadThreadCount += 1;
        } else if (prevRootUnread && !incomingSummary.unread) {
          nextUnreadThreadCount = Math.max(0, nextUnreadThreadCount - 1);
        }
      } else if (incomingSummary.replyCount === 1 && incomingSummary.unread) {
        // Brand-new thread receiving its first reply: increment; for older off-window threads (replyCount > 1), do not inflate.
        nextUnreadThreadCount += 1;
      }
    }

    this.state = {
      ...this.state,
      assistantDraft: this.visibleReplyPresentation.activeDraft,
      pending: reconciledPending,
      serverMessages: this.serverMessages,
      ...this.loopRunsOf([rawMessage]),
      history: this.historyState(),
      ...(nextUnreadThreadCount !== undefined
        ? { unreadThreadCount: nextUnreadThreadCount }
        : {}),
      status: "ready",
    };
    this.rebuildState({ emit: true });
    // In `scope=all`, if a seq gap was skipped, do not suppress `conversation_invalidated` so reconnect recovers it.
    if (
      foldReplies ||
      prevTail === undefined ||
      seq === undefined ||
      seq <= prevTail + 1
    ) {
      this.suppressNextInvalidation = true;
    }
  }

  private snapshotParticipantDraft(
    event: CommaConversationEvent
  ): VisibleReplyDraftFrame | null | undefined {
    const draft = event.participant_draft;
    if (!draft) return draft;
    const sourceMessageIds = exactOrderedStringArrayValue(draft.source_message_ids);
    if (
      draft.conversation_id !== this.conversationId ||
      sourceMessageIds.length === 0
    ) {
      return undefined;
    }
    return {
      conversationId: draft.conversation_id,
      draftId: draft.draft_id,
      responseKey: draft.response_key,
      revision: draft.revision,
      sourceMessageIds,
      kind: "started",
      text: draft.text,
      ...(draft.thread_root_message_id
        ? { threadRootMessageId: draft.thread_root_message_id }
        : {}),
      ...(draft.ui !== undefined ? { ui: draft.ui } : {}),
    };
  }

  private applyParticipantStatus(
    event: CommaConversationEvent,
    streamIncarnation: number
  ) {
    if (
      this.activityStreamIncarnation !== streamIncarnation ||
      this.activitySnapshotReadyIncarnation !== streamIncarnation
    ) {
      return;
    }
    const participantStatus = participantStatusValue(event, this.conversationId);
    if (participantStatus) this.setState({ participantStatus });
  }

  private applyParticipantStatusClear(
    event: CommaConversationEvent,
    streamIncarnation: number
  ) {
    const raw = event as CommaConversationEvent & Record<string, unknown>;
    const conversationId = stringValue(raw.conversation_id);
    const participantId = stringValue(raw.participant_id);

    if (
      this.activityStreamIncarnation !== streamIncarnation ||
      this.activitySnapshotReadyIncarnation !== streamIncarnation ||
      conversationId !== this.conversationId ||
      participantId === undefined ||
      raw.reason !== "owner_unavailable"
    ) {
      return;
    }

    this.clearActivity();
    if (this.state.participantStatus !== undefined) {
      this.setState({ participantStatus: undefined });
    }
  }

  private detectStreamCapability(event: CommaConversationEvent) {
    const raw = event as CommaConversationEvent & Record<string, unknown>;
    const stream = objectValue(raw.stream);
    if (!stream) {
      return;
    }

    const waitMs = numberValue(stream.window_ms);
    this.streamWaitMs =
      stream.drafts === true && waitMs !== undefined ? waitMs : undefined;
  }

  private applyAssistantDraft(
    event: CommaConversationEvent,
    streamIncarnation: number
  ) {
    const raw = event as CommaConversationEvent & Record<string, unknown>;
    const conversationId = stringValue(raw.conversation_id);
    if (conversationId && conversationId !== this.conversationId) {
      return;
    }

    const draftId = stringValue(raw.draft_id);
    const responseKey = stringValue(raw.response_key);
    const sourceMessageIds = exactOrderedStringArrayValue(raw.source_message_ids);
    const kind = visibleReplyDraftFrameKind(raw);
    if (!draftId || !responseKey || sourceMessageIds.length === 0 || !kind) {
      return;
    }

    const reduction = reduceVisibleReplyDraft(
      this.visibleReplyPresentation,
      streamIncarnation,
      {
        conversationId: conversationId ?? this.conversationId,
        delta: stringValue(raw.delta),
        draftId,
        kind,
        responseKey,
        revision: nonNegativeIntegerValue(raw.revision),
        sourceMessageIds,
        text: stringValue(raw.text) ?? "",
        threadRootMessageId: stringValue(raw.thread_root_message_id),
        ...(raw.ui !== undefined ? { ui: raw.ui } : {}),
      }
    );
    if (reduction.presentation !== this.visibleReplyPresentation) {
      const previousDraft = this.state.assistantDraft;
      const hadLocalWait = this.locallyAwaitedClientRequestId !== undefined;
      this.visibleReplyPresentation = reduction.presentation;
      this.settleLocallyAwaitedReplyForSources(sourceMessageIds);
      const nextDraft = this.visibleReplyPresentation.activeDraft;
      this.onThreadEvent?.({ kind: "draft", draft: nextDraft });
      if (nextDraft && !this.draftFirstObservedSequences.has(draftId)) {
        setBoundedObservation(
          this.draftFirstObservedSequences,
          draftId,
          this.nextObservationSequence()
        );
      }

      // Fast path for steady-state streaming deltas: once the draft is active
      // and local reply wait is settled, only `assistantDraft` changes.
      const awaitingTimeoutReached =
        this.state.awaitingReply &&
        !this.state.awaitingTimedOut &&
        this.state.awaitingSince !== undefined &&
        this.env.now() - this.state.awaitingSince >= AWAITING_TIMEOUT_MS;
      if (
        !hadLocalWait &&
        this.locallyAwaitedClientRequestId === undefined &&
        !awaitingTimeoutReached &&
        previousDraft?.status === "streaming" &&
        nextDraft?.status === "streaming" &&
        previousDraft.draftId === nextDraft.draftId
      ) {
        this.state = { ...this.state, assistantDraft: nextDraft };
        this.emit();
      } else {
        this.setState({
          assistantDraft: nextDraft,
        });
      }
    }

    if (reduction.restartStream) {
      this.restartCurrentStream();
    }
  }

  private applyActivity(event: CommaConversationEvent, streamIncarnation: number) {
    const raw = event as CommaConversationEvent & Record<string, unknown>;
    const conversationId = stringValue(raw.conversation_id);

    if (conversationId && conversationId !== this.conversationId) {
      return;
    }

    // Activity v2 is source-bound presentation state, not an aggregate hint.
    // The first conversation snapshot authorizes one local SSE incarnation;
    // callbacks from old streams are already fenced by handleEvent.
    if (
      this.activityStreamIncarnation !== streamIncarnation ||
      this.activitySnapshotReadyIncarnation !== streamIncarnation
    ) {
      return;
    }

    // Validate summary authority before accepting the producer cursor.
    const producerEpoch = stringValue(raw.producer_epoch);
    const responseKey = stringValue(raw.response_key);
    const sequence = positiveIntegerValue(raw.sequence);
    const sourceMessageIds = exactOrderedStringArrayValue(raw.source_message_ids);
    const summaryClass = activitySummaryClassValue(raw.summary_class);
    const payload =
      summaryClass === undefined ? undefined : activityPayloadValue(raw, summaryClass);
    if (
      producerEpoch === undefined ||
      responseKey === undefined ||
      sequence === undefined ||
      sourceMessageIds.length === 0 ||
      summaryClass === undefined ||
      payload === undefined
    ) {
      return;
    }

    if (
      !this.acceptActivityProducerCursor(producerEpoch, sequence, streamIncarnation)
    ) {
      return;
    }

    const responseIdentityKey = visibleReplyIdentityKey(responseKey, sourceMessageIds);
    const current = isBoundChatActivity(this.state.activity)
      ? this.state.activity
      : undefined;
    const sameResponse =
      current !== undefined &&
      visibleReplyIdentityKey(current.responseKey, current.sourceMessageIds) ===
        responseIdentityKey;
    const ownerTurnKey = sameResponse
      ? current.ownerTurnKey
      : initialResponseOwnerTurnKey(
          this.state.messages,
          responseIdentityKey,
          sourceMessageIds
        );

    // The local indicator bridges send admission to actual runtime feedback.
    // Only this exact source binding can hand it over; Participant stopped
    // replays and timestamps cannot identify which local send was handled.
    const handedOffLocalReply =
      this.settleLocallyAwaitedReplyForSources(sourceMessageIds);

    if (payload.status === "idle") {
      if (!sameResponse) {
        if (handedOffLocalReply) this.rebuildState({ emit: true });
        return;
      }
      // Preserve a failure frame emitted immediately before the terminal idle
      // signal. It is the only user-visible outcome when the model failed
      // before committing an assistant message.
      if (isFailedActivity(current)) {
        return;
      }
      this.clearActivity();
      if (handedOffLocalReply) this.rebuildState({ emit: true });
      return;
    }

    const activity: BoundChatActivity = {
      action: payload.action,
      conversationId: conversationId ?? this.conversationId,
      displayHoldMs: numberValue(raw.display_hold_ms),
      displayPriority: stringValue(raw.display_priority),
      displayStrength: stringValue(raw.display_strength),
      goal: payload.goal,
      ownerTurnKey,
      phase: payload.phase,
      producerEpoch,
      responseKey,
      sequence,
      sourceMessageIds,
      status: payload.status,
      streamIncarnation,
      summary: payload.summary,
      summaryClass,
      target: payload.target,
      toolName: payload.toolName,
      updatedAt: numberValue(raw.updated_at),
    };

    this.clearActivityTimer();
    if (isFailedActivity(activity)) {
      this.setState({ activity });
      return;
    }
    this.setState({ activity });
    this.activityTimer = after(this.env, ACTIVITY_TTL_MS, () => {
      this.activityTimer = undefined;
      this.clearActivity();
    });
  }

  private acceptActivityProducerCursor(
    producerEpoch: string,
    sequence: number,
    streamIncarnation: number
  ) {
    if (this.activityProducerEpoch === undefined) {
      this.activityProducerEpoch = producerEpoch;
      this.activityProducerSequence = sequence;
      this.activityCursorIncarnation = streamIncarnation;
      return true;
    }

    if (producerEpoch === this.activityProducerEpoch) {
      // Same epoch continuing (possibly across a reconnect): the sequence
      // watermark survives, so replayed or reordered frames cannot roll the
      // presentation backwards. A new snapshot-first incarnation may replay
      // the frame AT the watermark once — the local TTL can have cleared the
      // presentation while the frame is still the producer's current state,
      // and rejecting the equal-sequence replay would leave the surface
      // empty until the next producer step. Admission is commit-on-accept:
      // a rejected lower frame cannot consume this incarnation's one baseline
      // slot before the equal current frame arrives.
      const firstFrameOfIncarnation =
        streamIncarnation !== this.activityCursorIncarnation;
      if (
        this.activityProducerSequence !== undefined &&
        (firstFrameOfIncarnation
          ? sequence < this.activityProducerSequence
          : sequence <= this.activityProducerSequence)
      ) {
        return false;
      }
      this.activityCursorIncarnation = streamIncarnation;
      this.activityProducerSequence = sequence;
      return true;
    }

    if (this.activityRetiredProducerEpochs.has(producerEpoch)) {
      // A retired epoch can never re-establish a baseline, not even as the
      // first frame after a reconnect.
      return false;
    }

    if (streamIncarnation !== this.activityCursorIncarnation) {
      // First sight of a genuinely new producer epoch inside a new
      // snapshot-first incarnation: turn the cursor over and retire the old
      // epoch so its stale frames stay rejected.
      this.activityRetiredProducerEpochs.add(this.activityProducerEpoch);
      if (this.activityRetiredProducerEpochs.size > 32) {
        const oldest = this.activityRetiredProducerEpochs.values().next().value;
        if (oldest !== undefined) this.activityRetiredProducerEpochs.delete(oldest);
      }
      this.activityProducerEpoch = producerEpoch;
      this.activityProducerSequence = sequence;
      this.activityCursorIncarnation = streamIncarnation;
      return true;
    }

    // A mid-stream epoch change is authorized only by a new snapshot-first
    // SSE incarnation. Reject this frame and reconnect; the next
    // incarnation's first v2 activity turns the cursor over.
    this.restartCurrentStream();
    return false;
  }

  /** Keeps `run` for the next channel opened on this Task (the newest few dozen Tasks), and hands it back. */
  private rememberTaskRun(run: ChatTaskRun | undefined): ChatTaskRun | undefined {
    if (!run) return run;
    const key = taskRunKey(this.groupId, this.conversationId);
    const existing = this.state.taskRun ?? rememberedTaskRuns.get(key);
    const stable = sameTaskRun(existing, run) ? existing! : run;
    rememberedTaskRuns.delete(key);
    rememberedTaskRuns.set(key, stable);
    if (rememberedTaskRuns.size > REMEMBERED_TASK_RUNS) {
      const oldest = rememberedTaskRuns.keys().next().value;
      if (oldest !== undefined) rememberedTaskRuns.delete(oldest);
    }
    return stable;
  }

  private applyConversation(
    conversation: CommaConversation,
    opts: {
      emit?: boolean;
      eventStatus?: string | undefined;
      /** The messages are only those after what is held: none is no sign of a lost transcript. */
      resumed?: boolean;
      streamIncarnation?: number | undefined;
      participantDraft?: VisibleReplyDraftFrame | null | undefined;
      participantStatus?: ChatParticipantStatus | undefined;
      unreadThreadCount?: number | undefined;
      threadsIndexed?: boolean | undefined;
      appliedScope?: ChatThreadScope | undefined;
      questionAnswers?: SalixMessage[] | undefined;
    } = {}
  ) {
    if (
      conversation.group_id !== this.groupId ||
      conversation.id !== this.conversationId
    ) {
      throw new Error("Conversation response crossed its canonical Group boundary.");
    }
    const nextRawMessages = conversation.messages ?? [];
    const foldReplies = this.shouldFoldThreadReplies(conversation.kind);
    const degraded =
      foldReplies &&
      (opts.appliedScope === "all" ||
        opts.threadsIndexed === false ||
        (!opts.appliedScope &&
          (this.state.appliedScope === "all" || this.state.threadsIndexed === false)));
    const visibleRawMessages = this.filterVisibleRawMessages(
      nextRawMessages,
      conversation.kind
    );
    const suspiciousEmpty =
      opts.resumed !== true &&
      this.serverMessages.length > 0 &&
      nextRawMessages.length === 0;
    const nextServerMessages = suspiciousEmpty
      ? this.serverMessages
      : normalizeServerMessages(
          visibleRawMessages,
          this.serverMessages,
          conversation.kind,
          conversation.id
        );
    // When folded in main timeline, a reply returned by POST /messages still needs to
    // reconcile pending sends and local waits even though it is not added to serverMessages.
    const normalizedQuestionAnswers =
      foldReplies && opts.questionAnswers && opts.questionAnswers.length > 0
        ? normalizeServerMessages(
            opts.questionAnswers,
            [],
            conversation.kind,
            conversation.id
          )
        : undefined;
    const baseReconciliationMessages =
      foldReplies && visibleRawMessages.length < nextRawMessages.length
        ? normalizeServerMessages(
            nextRawMessages,
            [],
            conversation.kind,
            conversation.id
          )
        : nextServerMessages;
    const reconciliationMessages = normalizedQuestionAnswers
      ? [...baseReconciliationMessages, ...normalizedQuestionAnswers]
      : baseReconciliationMessages;

    // Streamed deltas live in the assistant draft, so a message id reaching
    // serverMessages is always a committed message. The baseline separates the
    // first history snapshot from later appends.
    const hadCanonicalBaseline = this.hasObservedCanonicalSnapshot;
    const previousServerMessages = this.serverMessages;

    if (!suspiciousEmpty) {
      this.recordConversationObservations(reconciliationMessages);
      this.settleLocallyAwaitedReplyFromTranscript(reconciliationMessages);
      this.notifyCommittedLocalFiles(nextRawMessages);
    }

    this.serverMessages = nextServerMessages;
    if (!degraded && normalizedQuestionAnswers) {
      this.recQd(normalizedQuestionAnswers, true, true);
    }
    let rawMutedMessageIds: Set<string> | undefined;
    if (!suspiciousEmpty) {
      for (const msg of nextServerMessages) {
        if (msg.threadSummary) {
          this.setThreadRootMuted(
            msg.threadSummary.rootMessageId,
            msg.threadSummary.muted
          );
        }
      }
      for (const raw of nextRawMessages) {
        if (raw.thread_muted === true) {
          (rawMutedMessageIds ??= new Set()).add(raw.message_id);
          if (raw.thread_root_message_id) {
            this.setThreadRootMuted(raw.thread_root_message_id, true);
          }
        } else if (raw.thread_muted === false && raw.thread_root_message_id) {
          this.setThreadRootMuted(raw.thread_root_message_id, false);
        }
      }
      this.hasObservedCanonicalSnapshot = true;
      this.receivedCanonicalSnapshot = true;
      const seqs = messageSeqs(nextRawMessages);
      if (seqs.length > 0) {
        const minSeq = seqs[0]!;
        const maxSeq = seqs[seqs.length - 1]!;
        if (this.highestObservedSeq === undefined || maxSeq > this.highestObservedSeq) {
          this.highestObservedSeq = maxSeq;
        }
        if (foldReplies && !degraded && opts.appliedScope === "main") {
          const prevTail = this.coverage.tail?.[1];
          this.coverage =
            opts.resumed && prevTail !== undefined && maxSeq > prevTail
              ? this.coverage.add(Math.min(prevTail, minSeq), maxSeq)
              : this.coverage.add(minSeq, maxSeq);
        } else {
          this.coverage = this.coverage.addRuns(seqs);
        }
      }
    }

    if (!suspiciousEmpty && hadCanonicalBaseline && this.onCanonicalMessagesAppended) {
      const knownMessageIds = new Set(
        previousServerMessages.map((message) => message.messageId)
      );
      // A message older than the newest one held is history the held transcript
      // did not reach (the device keeps 500 messages, a read returns up to
      // 1000), not one the conversation gained.
      const newestKnownSeq = previousServerMessages.reduce<number | undefined>(
        (newest, message) =>
          message.seq !== undefined && (newest === undefined || message.seq > newest)
            ? message.seq
            : newest,
        undefined
      );
      const appended = nextServerMessages.filter(
        (message) =>
          !knownMessageIds.has(message.messageId) &&
          (newestKnownSeq === undefined ||
            message.seq === undefined ||
            message.seq > newestKnownSeq)
      );
      if (appended.length > 0) {
        this.emitCanonicalMessagesAppended(
          conversation,
          appended,
          undefined,
          rawMutedMessageIds
        );
      }
    } else if (
      !suspiciousEmpty &&
      nextServerMessages.length > 0 &&
      this.onInitialCanonicalSnapshot
    ) {
      this.onInitialCanonicalSnapshot({
        conversation,
        messages: nextServerMessages,
      });
    }
    if (opts.streamIncarnation !== undefined) {
      this.visibleReplyPresentation = reconcileVisibleReplySnapshot(
        this.visibleReplyPresentation,
        opts.streamIncarnation,
        nextServerMessages,
        opts.participantDraft
      );
      const draft = this.visibleReplyPresentation.activeDraft;
      if (draft) {
        this.settleLocallyAwaitedReplyForSources(draft.sourceMessageIds);
        if (!this.draftFirstObservedSequences.has(draft.draftId)) {
          setBoundedObservation(
            this.draftFirstObservedSequences,
            draft.draftId,
            this.nextObservationSequence()
          );
        }
      }
    }

    const reconciledPending = reconcilePending(
      this.state.pending,
      reconciliationMessages
    );
    if (reconciledPending.length < this.state.pending.length) {
      const kept = new Set(reconciledPending.map((r) => r.clientRequestId));
      const seen = new Set<string>();
      for (const p of this.state.pending) {
        if (!p.questionAnswer || kept.has(p.clientRequestId)) continue;
        const m = reconciliationMessages.find(
          (x) =>
            x.clientRequestId === p.clientRequestId &&
            x.threadRootMessageId &&
            x.threadRootMessageId !== x.messageId
        );
        if (m && !seen.has(m.messageId)) {
          seen.add(m.messageId);
          this.onThreadEvent?.({ kind: "message", message: m, summary: undefined });
          if (foldReplies) this.recQd([m], true, false);
        }
      }
    }
    const snapshotSettledActivity = isSettledActivityStatus(
      conversation.activity_status
    );
    const preserveFailureActivity = isFailedActivity(this.state.activity);

    if (snapshotSettledActivity && !preserveFailureActivity) {
      this.clearActivityTimer();
    }

    const nextOriginConversationId =
      conversation.kind === "agent_task"
        ? (conversation.parent_conversation_id ?? this.state.originConversationId)
        : undefined;
    const rawOriginMessages =
      conversation.parent_messages && conversation.parent_messages.length > 0
        ? conversation.parent_messages
        : conversation.parent_message
          ? [conversation.parent_message]
          : undefined;
    const nextOriginMessages =
      conversation.kind !== "agent_task"
        ? undefined
        : rawOriginMessages
          ? (() => {
              const normalized = normalizeServerMessages(
                rawOriginMessages,
                this.state.originMessages ?? [],
                "user_chat",
                nextOriginConversationId
              ).filter((message) => message.role === "user");
              return normalized.length > 0 ? normalized : undefined;
            })()
          : this.state.originMessages;

    this.state = {
      ...this.state,
      activity:
        snapshotSettledActivity && !preserveFailureActivity
          ? undefined
          : this.state.activity,
      conversation,
      originConversationId: nextOriginConversationId,
      originMessages: nextOriginMessages,
      pending: reconciledPending,
      // The owner status and draft share the snapshot's Participant read. A
      // canonical reply must not inherit the previous feed's active owner
      // while its current stopped status waits in a separate SSE frame.
      participantStatus: opts.participantStatus ?? this.state.participantStatus,
      // A coding Task's detail carries its run: its sandbox shows with the transcript, before the stream's first frame.
      ...(conversation.run
        ? { taskRun: this.rememberTaskRun(taskRun(conversation.run)) }
        : {}),
      assistantDraft: this.visibleReplyPresentation.activeDraft,
      serverMessages: nextServerMessages,
      ...(suspiciousEmpty ? {} : this.loopRunsOf(nextRawMessages)),
      history: this.historyState(),
      status: "ready",
      syncWarning: suspiciousEmpty ? "suspect-empty" : undefined,
      ...(opts.unreadThreadCount !== undefined
        ? { unreadThreadCount: opts.unreadThreadCount }
        : {}),
      ...(opts.threadsIndexed !== undefined
        ? { threadsIndexed: opts.threadsIndexed }
        : {}),
      ...(opts.appliedScope !== undefined ? { appliedScope: opts.appliedScope } : {}),
    };
    this.rebuildState({ emit: opts.emit !== false });
    this.fillGaps();
  }

  // --- History: pages by seq --------------------------------------------------------------------------------------

  private historyState(): ConversationHistory | undefined {
    const ranges = this.coverage.ranges;
    if (ranges.length === 0) return undefined;
    const first = ranges[0]![0];
    // Made again after every snapshot: what did not change stays as it was (core-kernel keep.ts).
    return share(this.state.history, {
      hasOlder: this.historyHead === undefined ? first > 1 : first > this.historyHead,
      loadingOlder: this.loadingOlder,
      ranges: ranges.map(([from, to]) => [from, to]),
    });
  }

  /** Holds a page's messages and the seq it proves read. */
  private applyPage(
    page: CommaMessagePage,
    req?: { before?: number; after?: number; nextRangeStart?: number }
  ) {
    const kind = this.state.conversation?.kind ?? "user_chat";
    const foldReplies = this.shouldFoldThreadReplies(kind);
    const degraded =
      foldReplies && (page.appliedScope === "all" || page.threadsIndexed === false);
    const bounds = page.bounds;
    let coverage = this.coverage;
    // History before the server's first message is gone; the ranges cannot claim it.
    if (bounds && coverage.ranges.some((range) => range[0] < bounds.first))
      coverage = coverage.clip(bounds.first, Number.MAX_SAFE_INTEGER);
    if (degraded) {
      const seqs = messageSeqs(page.messages);
      if (seqs.length > 0) coverage = coverage.addRuns(seqs);
    } else if (page.covered) {
      if (foldReplies && req?.before !== undefined) {
        coverage = coverage.add(
          page.covered.first,
          Math.max(page.covered.last, req.before - 1)
        );
      } else if (foldReplies && req?.after !== undefined) {
        coverage = coverage.add(
          Math.min(page.covered.first, req.after + 1),
          page.covered.last
        );
      } else {
        coverage = coverage.add(page.covered.first, page.covered.last);
      }
    } else if (
      foldReplies &&
      req?.after !== undefined &&
      req.nextRangeStart !== undefined &&
      req.after + 1 <= req.nextRangeStart - 1
    ) {
      // Empty `scope=main` gap fill proves no root messages exist between the two ranges.
      coverage = coverage.add(req.after + 1, req.nextRangeStart - 1);
    }
    this.coverage = coverage;
    if (bounds) this.historyHead = bounds.first;
    const visibleRawMessages = this.filterVisibleRawMessages(page.messages, kind);
    this.serverMessages = normalizeServerMessages(
      visibleRawMessages,
      this.serverMessages,
      kind,
      this.conversationId
    );
    const normalizedPageQuestionAnswers =
      foldReplies &&
      !degraded &&
      page.questionAnswers &&
      page.questionAnswers.length > 0
        ? normalizeServerMessages(page.questionAnswers, [], kind, this.conversationId)
        : undefined;
    if (!degraded && normalizedPageQuestionAnswers) {
      this.recQd(normalizedPageQuestionAnswers, true, true);
    }
    const pageReconciliationMessages = normalizedPageQuestionAnswers
      ? [...this.serverMessages, ...normalizedPageQuestionAnswers]
      : this.serverMessages;
    this.state = {
      ...this.state,
      history: this.historyState(),
      pending: reconcilePending(this.state.pending, pageReconciliationMessages),
      serverMessages: this.serverMessages,
      ...(page.threadsIndexed !== undefined
        ? { threadsIndexed: page.threadsIndexed }
        : {}),
      ...(page.appliedScope !== undefined ? { appliedScope: page.appliedScope } : {}),
      ...this.loopRunsOf(page.messages),
    };
    this.rebuildState({ emit: true });
  }

  /** The Loop runs held, with those a page of raw messages adds; a Task holds them only once it has some. */
  private loopRunsOf(
    raw: readonly SalixMessage[]
  ): Pick<ConversationChannelState, "loopRuns"> {
    const held = this.state.loopRuns ?? [];
    const runs = withLoopRuns(held, raw);
    return runs.length === 0 ? {} : { loopRuns: runs };
  }

  /**
   * Reads the pages before the oldest message held until one adds a message the transcript shows: a page the
   * transcript hides whole (system events) would otherwise leave the reader at the top with nothing new and no scroll
   * to ask again. One read at a time, at most `MAX_OLDER_PAGES` pages a call; it stops, keeping what it read, when no
   * history is left, a page reaches no further back, a read fails, the conversation changes or `held` says the view
   * that asked has left it (its lease outlives it by the release delay), and the next call goes on from there.
   */
  loadOlder(held: () => boolean = () => true) {
    const first = this.coverage.ranges[0]?.[0];
    // An API given without pages (a test's) has none to read.
    if (typeof this.api.listMessages !== "function") return;
    if (this.loadingOlder || first === undefined || !this.historyState()?.hasOlder)
      return;
    const epoch = this.epoch;
    this.loadingOlder = true;
    this.state = { ...this.state, history: this.historyState() };
    this.rebuildState({ emit: true });
    const read = Effect.gen({ self: this }, function* () {
      let before = first;
      for (let pages = 0; pages < MAX_OLDER_PAGES; pages++) {
        const page = yield* this.api.listMessages(this, {
          before,
          limit: OLDER_PAGE,
          ...(this.messageScope !== undefined &&
          this.state.conversation?.kind !== "agent_task"
            ? { scope: this.messageScope }
            : {}),
        });
        if (this.epoch !== epoch) return;
        // An empty page means nothing precedes the oldest message held.
        if (!page.covered && !page.hasOlder && !page.bounds) this.historyHead = before;
        const shown = this.state.messages.length;
        this.applyPage(page, { before });
        if (this.state.messages.length > shown || !this.historyState()?.hasOlder)
          return;
        // A page that reaches no further back would read the same page forever.
        if (!page.covered || page.covered.first >= before) return;
        before = page.covered.first;
        if (!held()) return;
      }
    });
    this.env.runner.fork(
      read.pipe(
        Effect.ignore,
        Effect.ensuring(
          Effect.sync(() => {
            if (this.epoch !== epoch) return;
            this.loadingOlder = false;
            this.state = { ...this.state, history: this.historyState() };
            this.rebuildState({ emit: true });
          })
        )
      )
    );
  }

  /**
   * Reads a Task's history before the transcript held, for its Activity: pages cut to what it reads
   * (`view=activity`), newest first, back to the Task's first message. It is read only once it reaches that message.
   * One read at a time; a failure, or a page that reaches no further back, keeps what was read, and the next call
   * goes on from there.
   */
  readActivityHistory() {
    if (this.state.conversation?.kind !== "agent_task") return;
    if (typeof this.api.listMessages !== "function") return;
    if (this.readingActivity || this.activityHistoryRead) return;
    if (this.activityBefore === undefined && !this.historyState()?.hasOlder) return;
    const epoch = this.epoch;
    this.readingActivity = true;
    this.state = { ...this.state, activityEarlier: "reading" };
    this.rebuildState({ emit: true });
    const chunks: ChatMessage[][] = [];
    const flushChunks = (extra?: Partial<ConversationChannelState>) => {
      if (chunks.length === 0) {
        if (extra) this.state = { ...this.state, ...extra };
        return;
      }
      const added = chunks.toReversed().flat();
      chunks.length = 0;
      this.state = {
        ...this.state,
        activityHistory: [...added, ...(this.state.activityHistory ?? [])],
        ...extra,
      };
    };
    const read = Effect.gen({ self: this }, function* () {
      for (;;) {
        const before = this.activityBefore ?? this.coverage.ranges[0]?.[0];
        if (before === undefined) return;
        const page = yield* this.api.listMessages(this, {
          before,
          limit: ACTIVITY_PAGE,
          view: "activity",
        });
        if (this.epoch !== epoch) return;
        // A page that reaches no further back would read the same page forever.
        if (page.covered && page.covered.first >= before) return;
        if (page.covered) this.activityBefore = page.covered.first;
        const older = normalizeServerMessages(
          page.messages,
          [],
          "agent_task",
          this.conversationId
        );
        if (older.length > 0) chunks.push(older);
        const runs = this.loopRunsOf(page.messages);
        const runsChanged =
          runs.loopRuns !== undefined && runs.loopRuns !== this.state.loopRuns;
        const done = !page.covered || !page.hasOlder;
        const pageHasActivity =
          runsChanged ||
          older.some(
            (message) =>
              message.milestones !== undefined ||
              message.brief === true ||
              message.routerRequest === true ||
              (message.role === "user" && message.source === "server")
          );
        if (done) {
          this.activityHistoryRead = true;
          flushChunks({ ...runs, activityEarlier: undefined });
          this.rebuildState({ emit: true });
          return;
        }
        if (pageHasActivity) {
          flushChunks(runs);
          this.rebuildState({ emit: true });
        }
      }
    });
    this.env.runner.fork(
      read.pipe(
        Effect.ignore,
        Effect.ensuring(
          Effect.sync(() => {
            this.readingActivity = false;
            // Stopped short of the first message (failure, no progress, or channel stop):
            // keep any buffered pages and return to "unread" so a later call goes on from `activityBefore`.
            const stoppedEarly =
              !this.activityHistoryRead && this.state.activityEarlier === "reading";
            if (chunks.length > 0 || stoppedEarly) {
              flushChunks(stoppedEarly ? { activityEarlier: "unread" } : undefined);
              this.rebuildState({ emit: this.epoch === epoch || this.active });
            }
          })
        )
      )
    );
  }

  /**
   * Closes the gaps between the ranges read, newest first, by paging forward from the end of the range below each.
   * One fill at a time; the next snapshot starts another when a gap is left.
   */
  private fillGaps() {
    if (this.fillingGaps || this.coverage.beforeTail === undefined) return;
    if (typeof this.api.listMessages !== "function") return;
    const epoch = this.epoch;
    this.fillingGaps = true;
    const fill = Effect.gen({ self: this }, function* () {
      for (let pages = 0; pages < MAX_GAP_PAGES; pages++) {
        const watermark = this.coverage.beforeTail?.[1];
        const nextRangeStart = this.coverage.tail?.[0];
        if (watermark === undefined || this.epoch !== epoch) return;
        const scope =
          this.messageScope !== undefined &&
          this.state.conversation?.kind !== "agent_task"
            ? this.messageScope
            : undefined;
        const openIds = scope === "main" ? this.qIds() : [];
        const page = yield* this.api.listMessages(this, {
          after: watermark,
          limit: GAP_PAGE,
          ...(scope !== undefined ? { scope } : {}),
          ...(openIds.length > 0 ? { openQuestionIds: openIds } : {}),
        });
        if (this.epoch !== epoch) return;
        const before = this.coverage;
        this.applyPage(page, {
          after: watermark,
          ...(nextRangeStart !== undefined ? { nextRangeStart } : {}),
        });
        if (!page.covered || this.coverage.equals(before)) return;
      }
    });
    this.env.runner.fork(
      fill.pipe(
        Effect.catch((error: Error) =>
          Effect.sync(() => {
            // The watermark is outside what the server still has: only the newest range is kept as read.
            if (
              this.epoch === epoch &&
              error instanceof CommaApiError &&
              error.status === 404
            ) {
              const tail = this.coverage.tail;
              this.coverage = tail ? SeqCoverage.of([tail]) : SeqCoverage.EMPTY;
              this.state = { ...this.state, history: this.historyState() };
              this.rebuildState({ emit: true });
            }
          })
        ),
        Effect.ensuring(
          Effect.sync(() => {
            if (this.epoch === epoch) this.fillingGaps = false;
          })
        )
      )
    );
  }

  private notifyCommittedLocalFiles(messages: readonly SalixMessage[]) {
    if (!this.onLocalFilesCommitted) return;

    for (const message of messages) {
      if (message.actor_type !== "user") continue;
      const files = canonicalLocalFiles(message).filter(
        (file) =>
          !this.committedLocalFileRefs.has(file.localFileRef) &&
          !this.committingLocalFileRefs.has(file.localFileRef)
      );
      if (files.length === 0) continue;

      for (const file of files) {
        this.committingLocalFileRefs.add(file.localFileRef);
      }

      const settle = (committed: boolean) => {
        for (const file of files) {
          this.committingLocalFileRefs.delete(file.localFileRef);
          if (committed) {
            addBoundedSet(
              this.committedLocalFileRefs,
              file.localFileRef,
              PRESENTATION_INDEX_LIMIT
            );
          }
        }
      };

      try {
        this.onLocalFilesCommitted(files, canonicalMessageCreatedAtMs(message));
        settle(true);
      } catch {
        settle(false);
      }
    }
  }

  private nextStreamDelay(): number {
    const hot =
      (this.state.awaitingReply && !this.state.awaitingTimedOut) ||
      this.state.pending.some((pending) => pending.status === "sending");
    return hot ? HOT_STREAM_RECONNECT_MS : WARM_STREAM_RECONNECT_MS;
  }

  private handlePollError(error: unknown): number | "fatal" {
    const errorKind = classifyError(error);

    // A conversation that was open is refused once, as a server that is still starting answers: ask again before
    // the page says it cannot be opened (a Task's detail first). A second refusal in a row stands.
    if (
      (errorKind === "not-found" || errorKind === "forbidden") &&
      this.state.conversation &&
      !this.refusedOnce
    ) {
      this.refusedOnce = true;
      this.taskDetailRefreshNeeded = true;
      this.setState({ connection: "reconnecting", lastBackoffMs: INITIAL_BACKOFF_MS });
      return INITIAL_BACKOFF_MS + this.env.jitterMs(INITIAL_BACKOFF_MS);
    }

    if (errorKind !== "network") {
      this.refusedOnce = false;
      this.active = false;
      this.setState({
        connection: "paused",
        errorKind,
        participantStatuses: undefined,
        workerSessions: undefined,
        boundWorker: undefined,
        taskRun: undefined,
        status: "error",
        syncWarning: this.syncWarningUnlessStale(),
      });
      return "fatal";
    }

    const nextBackoffMs = Math.min(
      this.state.lastBackoffMs > 0 ? this.state.lastBackoffMs * 2 : INITIAL_BACKOFF_MS,
      MAX_BACKOFF_MS
    );
    this.setState({
      connection: "reconnecting",
      errorKind,
      lastBackoffMs: nextBackoffMs,
      status: this.state.conversation ? "ready" : "error",
      // (once out of date it stays so until a read goes live or the loop stops, whatever wait a refusal reset)
      syncWarning:
        this.state.conversation && nextBackoffMs >= STALE_WARNING_BACKOFF_MS
          ? "stale"
          : this.state.syncWarning,
    });
    return nextBackoffMs + this.env.jitterMs(nextBackoffMs);
  }

  private rebuildState({ emit }: { emit: boolean }) {
    const locallyPending = this.locallyAwaitedClientRequestId
      ? this.state.pending.find(
          (pending) =>
            pending.clientRequestId === this.locallyAwaitedClientRequestId &&
            pending.status === "sending"
        )
      : undefined;
    if (
      locallyPending &&
      this.env.now() - (this.locallyAwaitedSince ?? locallyPending.createdAt) >=
        AWAITING_TIMEOUT_MS
    ) {
      this.clearLocalReplyWait();
      this.state = {
        ...this.state,
        pending: replacePending(this.state.pending, {
          ...locallyPending,
          error: undefined,
          failureAction: undefined,
          status: "failed",
        }),
      };
    }

    const visiblePending = this.visibleMainPending();
    const locallyAwaitingMain =
      this.locallyAwaitedClientRequestId !== undefined &&
      (!this.shouldFoldThreadReplies(this.state.conversation?.kind ?? "user_chat") ||
        !this.state.pending.some(
          (item) =>
            item.clientRequestId === this.locallyAwaitedClientRequestId &&
            Boolean(item.replyToMessageId)
        ));
    const awaitingReply = isTerminalStatus(this.state.conversation?.status)
      ? false
      : locallyAwaitingMain
        ? true
        : activitySettlesCurrentTurn(this.state.activity, this.serverMessages)
          ? false
          : deriveAwaitingReply(
              this.state.conversation,
              visiblePending,
              this.serverMessages
            );
    const awaitingSince =
      awaitingReply && this.locallyAwaitedSince !== undefined
        ? this.locallyAwaitedSince
        : deriveAwaitingSince({
            awaitingReply,
            currentAwaitingReply: this.state.awaitingReply,
            currentAwaitingSince: this.state.awaitingSince,
            now: this.env.now(),
          });
    const awaitingTimedOut =
      awaitingReply &&
      awaitingSince !== undefined &&
      this.env.now() - awaitingSince >= AWAITING_TIMEOUT_MS;

    const messages = this.supersededCodes(
      this.questionStates.inTranscript(this.combineMessagesCached(), this.qDec())
    );
    const awaited = awaitedRequest(this.serverMessages);
    const awaitingTurnKey = awaitingReply
      ? ((locallyAwaitingMain ? this.locallyAwaitedClientRequestId : undefined) ??
        visiblePending.findLast((item) => item.status === "sending")?.clientRequestId ??
        (awaited ? conversationMessageTurnKey(awaited) : undefined))
      : undefined;
    this.state = {
      ...this.state,
      awaitingReply,
      awaitingSince,
      awaitingTimedOut,
      awaitingTurnKey,
      locallyAwaitingReply: locallyAwaitingMain && !awaitingTimedOut,
      messages,
      questionAttachments: this.withoutClosedCardImages(messages),
      serverMessages: this.questionStates.inServerMessages(
        this.serverMessages,
        messages
      ),
    };

    if (emit) {
      this.emit();
    }
  }

  getQd(): [ChatMessage[], string[]] {
    return [this.ql, this.uqd.size > 0 ? [...this.uqd] : []];
  }

  private recQd(
    messages: readonly ChatMessage[],
    acceptUnseen = false,
    verified = false
  ): void {
    let changed = false;
    for (const m of messages) {
      if (m.role !== "user") continue;
      const tid = questionDeciderTargetId(m);
      if (!tid) continue;
      if (
        !acceptUnseen &&
        !hasQuestionAnswerPart(m) &&
        !this.serverMessages.some(
          (s) => s.messageId === tid && s.parts?.some((p) => p.kind === "question")
        )
      )
        continue;
      const prev = this.qd.get(tid);
      const win = preferDecider(prev, m);
      if (prev && sameMessage(prev, win)) {
        if (verified && win.messageId === m.messageId && this.uqd.delete(tid)) {
          changed = true;
        }
        continue;
      }
      this.qd.delete(tid);
      this.qd.set(tid, win);
      if (verified && win.messageId === m.messageId) this.uqd.delete(tid);
      else if (!verified) this.uqd.add(tid);
      changed = true;
    }
    if (this.qd.size > 512) {
      const keep = new Set(
        this.serverMessages
          .filter((m) => m.parts?.some((p) => p.kind === "question"))
          .map((m) => m.messageId)
      );
      for (const k of this.qd.keys()) {
        if (this.qd.size <= 512) break;
        if (!keep.has(k)) {
          this.qd.delete(k);
          this.uqd.delete(k);
          changed = true;
        }
      }
    }
    if (changed) this.ql = [...this.qd.values()];
  }

  private qCur = 0;
  private qpCur = 0;

  private qIds(): string[] {
    const out: string[] = [];
    const active: string[] = [];
    const soft: string[] = [];
    const seen = new Set<string>();
    const add = (id: string, list: string[]) => {
      if (id && !seen.has(id)) {
        seen.add(id);
        list.push(id);
      }
    };
    for (const p of this.state.pending)
      if (p.questionAnswer) add(p.questionAnswer.questionMessageId, out);
    for (const m of this.state.messages) {
      const q = m.parts?.find((p) => p.kind === "question");
      if (
        q?.kind === "question" &&
        (!FINAL_CARD.has(q.state.status) || this.uqd.has(q.messageId))
      )
        add(q.messageId, CLOSED_CARD.has(q.state.status) ? soft : active);
    }
    const rest = [...active, ...soft];
    const [pSlice, nextP] = rotSlice(
      out,
      rest.length && out.length >= 200 ? 160 : 200,
      this.qpCur
    );
    this.qpCur = nextP;
    const [rSlice, nextR] = rotSlice(rest, 200 - pSlice.length, this.qCur);
    this.qCur = nextR;
    return [...pSlice, ...rSlice];
  }

  private qDec(): readonly ChatMessage[] | undefined {
    if (!this.shouldFoldThreadReplies(this.state.conversation?.kind ?? "user_chat")) {
      this.qc = undefined;
      return undefined;
    }
    const p = this.state.pending;
    const hidden = p.filter((i) => i.replyToMessageId || i.questionAnswer);
    if (hidden.length === 0) {
      this.qc = undefined;
      return this.ql.length > 0 ? this.ql : undefined;
    }
    const r = hidden.map(
      (i) =>
        this.canonicalMessageIdsByClientRequestId.get(i.clientRequestId) ??
        `pending:${i.clientRequestId}`
    );
    const c = this.qc;
    if (
      c &&
      c[0] === this.ql &&
      c[1] === p &&
      c[2].length === r.length &&
      c[2].every((id, i) => id === r[i])
    )
      return c[3];
    const pm = combineMessages([], hidden, r);
    const out = this.ql.length > 0 ? [...this.ql, ...pm] : pm;
    this.qc = [this.ql, p, r, out];
    return out;
  }

  private readonly questionStates = createQuestionStates();
  private readonly supersededCodes = createSupersededCodes();

  private combinedMessagesCache:
    | {
        pending: PendingSend[];
        resolvedIds: string[];
        result: ChatMessage[];
        serverMessages: ChatMessage[];
      }
    | undefined;

  // While a send is in flight, rebuildState runs on every stream chunk. The
  // combined rows (and the array itself) must keep their identities across
  // those rebuilds, or every memoized message row is invalidated during the
  // exact window where streaming makes renders most frequent. The canonical-id
  // map is mutated in place, so the cache compares the resolved ids by value.
  private combineMessagesCached() {
    const serverMessages = this.serverMessages;
    const pending = this.visibleMainPending();
    if (pending.length === 0) {
      this.combinedMessagesCache = undefined;
      return serverMessages;
    }

    const resolvedIds = pending.map(
      (item) =>
        this.canonicalMessageIdsByClientRequestId.get(item.clientRequestId) ??
        `pending:${item.clientRequestId}`
    );
    const cache = this.combinedMessagesCache;
    if (
      cache &&
      cache.serverMessages === serverMessages &&
      cache.pending === pending &&
      cache.resolvedIds.length === resolvedIds.length &&
      cache.resolvedIds.every((id, index) => id === resolvedIds[index])
    ) {
      return cache.result;
    }

    // A pending send's message is made again whenever any send moves: the ones that did not change stay as they were.
    const result = share(
      cache?.result,
      combineMessages(serverMessages, pending, resolvedIds),
      {
        key: ["messageId"],
      }
    );
    this.combinedMessagesCache = { pending, resolvedIds, result, serverMessages };
    return result;
  }

  private setState(patch: Partial<ConversationChannelState>) {
    this.state = { ...this.state, ...patch };
    // Out of date lasts through the retries themselves, so its quiet status
    // never blinks off for a try: a read gone live again ends it (as does the
    // loop stopping: `syncWarningUnlessStale`).
    if (patch.lastBackoffMs === 0 && this.state.syncWarning === "stale") {
      this.state = { ...this.state, syncWarning: undefined };
    }
    this.rebuildState({ emit: false });
    this.emit();
  }

  private emit() {
    // The listeners as they were: one that a listener adds (a waiter that waits again) hears the next change.
    for (const listener of Array.from(this.listeners)) {
      listener();
    }
  }

  private restartCurrentStream() {
    // Fence callbacks before the poll is stopped: the stream parser may still drain an
    // already-buffered SSE frame while the fetch cancellation is settling.
    this.activeStreamIncarnation = undefined;
    this.abortController?.abort();
    if (this.connection) Effect.runSync(Queue.offer(this.connection.inputs, "restart"));
  }

  private abortUploads() {
    for (const id of Array.from(this.uploads.keys())) this.stopUpload(id);
  }

  private clearActivity() {
    this.clearActivityTimer();

    if (this.state.activity !== undefined) {
      this.setState({ activity: undefined });
    }
  }

  private clearActivityTimer() {
    if (this.activityTimer) {
      cancel(this.env, this.activityTimer);
      this.activityTimer = undefined;
    }
  }

  private recordMessageObservation(event: CommaConversationEvent) {
    const raw = event as CommaConversationEvent & Record<string, unknown>;
    const messageId = stringValue(raw.message_id);
    if (!messageId) {
      return;
    }

    const clientRequestId = stringValue(raw.client_request_id);
    if (clientRequestId) {
      setBoundedValue(
        this.canonicalMessageIdsByClientRequestId,
        clientRequestId,
        messageId
      );
    }
    this.recordMessageFirstObservation(messageId, clientRequestId);
    if (
      raw.role === "assistant" &&
      !raw.platform_message &&
      !(Array.isArray(raw.content) && milestonesOfBlocks(raw.content)?.standalone) &&
      this.locallyAwaitedClientRequestId
    ) {
      const localUserMessageId = this.canonicalMessageIdsByClientRequestId.get(
        this.locallyAwaitedClientRequestId
      );
      if (localUserMessageId) {
        this.clearLocalReplyWait();
      }
    }
    this.rebuildState({ emit: true });
  }

  private recordConversationObservations(messages: readonly ChatMessage[]) {
    for (const message of messages) {
      // A message kept from the last snapshot was recorded then: only those new to the transcript cost anything.
      if (this.observedMessages.has(message)) continue;
      this.observedMessages.add(message);
      if (message.clientRequestId) {
        setBoundedValue(
          this.canonicalMessageIdsByClientRequestId,
          message.clientRequestId,
          message.messageId
        );
      }
      this.recordMessageFirstObservation(message.messageId, message.clientRequestId);
    }
  }

  private settleLocallyAwaitedReplyForSources(sourceMessageIds: readonly string[]) {
    const clientRequestId = this.locallyAwaitedClientRequestId;
    if (!clientRequestId) return;
    const messageId = this.canonicalMessageIdsByClientRequestId.get(clientRequestId);
    if (messageId && sourceMessageIds.includes(messageId)) {
      this.clearLocalReplyWait();
      return true;
    }
    return false;
  }

  private settleLocallyAwaitedReplyFromTranscript(messages: readonly ChatMessage[]) {
    const clientRequestId = this.locallyAwaitedClientRequestId;
    if (!clientRequestId) return;
    const messageId = this.canonicalMessageIdsByClientRequestId.get(clientRequestId);
    if (!messageId) return;
    const userIndex = messages.findIndex((message) => message.messageId === messageId);
    if (
      userIndex >= 0 &&
      messages.slice(userIndex + 1).some(
        (message) =>
          message.role === "assistant" &&
          !message.platformSource &&
          // A message that only records milestones is no reply anyone sees.
          shownInTranscript(message)
      )
    ) {
      this.clearLocalReplyWait();
    }
  }

  private beginLocalReplyWait(clientRequestId: string) {
    this.clearLocalReplyWait();
    this.locallyAwaitedClientRequestId = clientRequestId;
    this.locallyAwaitedSince = this.env.now();
    // At most one one-shot timer per channel, independent of message count.
    // It only updates local presentation and never performs network reads.
    this.localReplyTimer = after(this.env, AWAITING_TIMEOUT_MS, () => {
      this.localReplyTimer = undefined;
      this.rebuildState({ emit: true });
    });
  }

  private clearLocalReplyWait() {
    this.locallyAwaitedClientRequestId = undefined;
    this.locallyAwaitedSince = undefined;
    if (this.localReplyTimer !== undefined) {
      cancel(this.env, this.localReplyTimer);
      this.localReplyTimer = undefined;
    }
  }

  private nextObservationSequence() {
    this.observationSequence += 1;
    return this.observationSequence;
  }

  private recordMessageFirstObservation(messageId: string, clientRequestId?: string) {
    const relatedSequences = [
      this.messageFirstObservedSequences.get(messageId),
      clientRequestId
        ? this.clientRequestFirstObservedSequences.get(clientRequestId)
        : undefined,
    ].filter((sequence): sequence is number => sequence !== undefined);
    const sequence =
      relatedSequences.length > 0
        ? Math.min(...relatedSequences)
        : this.nextObservationSequence();

    setBoundedObservation(
      this.messageFirstObservedSequences,
      messageId,
      Math.min(this.messageFirstObservedSequences.get(messageId) ?? sequence, sequence)
    );
    if (clientRequestId) {
      setBoundedObservation(
        this.clientRequestFirstObservedSequences,
        clientRequestId,
        Math.min(
          this.clientRequestFirstObservedSequences.get(clientRequestId) ?? sequence,
          sequence
        )
      );
    }
  }

  private createClientRequestId() {
    return this.env.createClientRequestId();
  }
}

export function toConversationProjection(
  state: ConversationChannelState,
  context: { groupId: string; workspaceId: string }
): import("@comma/chat-contract").ConversationProjection {
  const conversation = state.conversation;
  const activity = isBoundChatActivity(state.activity) ? state.activity : undefined;
  return {
    ...(activity ? { activity } : {}),
    ...(state.assistantDraft
      ? {
          assistantDraft: {
            ...state.assistantDraft,
            // Parsed as it grows, once for every client.
            markdown: draftMarkdown(
              state.assistantDraft.draftId,
              state.assistantDraft.text,
              state.assistantDraft.status === "completed"
            ) as ContractChatMessage["markdown"],
          },
        }
      : {}),
    awaitingReply: state.awaitingReply,
    ...(state.awaitingSince === undefined
      ? {}
      : { awaitingSince: state.awaitingSince }),
    awaitingTimedOut: state.awaitingTimedOut,
    reply: replyState(state),
    ...(state.awaitingTurnKey === undefined
      ? {}
      : { awaitingTurnKey: state.awaitingTurnKey }),
    locallyAwaitingReply: state.locallyAwaitingReply === true,
    connection: state.connection,
    ...(conversation
      ? {
          conversation: {
            ...(conversation.created_at === undefined
              ? {}
              : { createdAt: conversation.created_at }),
            ...(conversation.client_platform === undefined
              ? {}
              : { clientPlatform: conversation.client_platform }),
            id: conversation.id,
            groupId: context.groupId,
            kind: conversation.kind,
            ...(conversation.labels === undefined
              ? {}
              : { labels: conversation.labels }),
            ...(conversation.origin === undefined
              ? {}
              : { origin: conversation.origin }),
            ...(conversation.review_version === undefined
              ? {}
              : { reviewVersion: conversation.review_version }),
            status: conversation.status,
            title: conversation.title,
            ...(conversation.updated_at === undefined
              ? {}
              : { updatedAt: conversation.updated_at }),
            workspaceId: context.workspaceId,
          },
        }
      : {}),
    draft: state.draft,
    draftAttachments: state.draftAttachments,
    ...(state.questionAttachments
      ? { questionAttachments: state.questionAttachments }
      : {}),
    ...(state.errorKind ? { errorKind: state.errorKind } : {}),
    ...(state.history ? { history: state.history } : {}),
    lastBackoffMs: state.lastBackoffMs,
    // A message that only records milestones is shown in the Task's Activity, not in any transcript.
    messages: transcriptMessages(state.messages),
    pending: state.pending,
    ...(state.participantStatus
      ? { participantStatus: { ...state.participantStatus } }
      : {}),
    ...(state.boundWorker ? { boundWorker: state.boundWorker } : {}),
    ...(state.taskRun ? { taskRun: state.taskRun } : {}),
    ...taskRunBlockedOf(conversation?.kind, state.serverMessages),
    ...taskTurnFailedOf(conversation?.kind, state.serverMessages),
    ...(state.participantStatuses
      ? { participantStatuses: state.participantStatuses }
      : {}),
    ...(state.workerSessions ? { workerSessions: state.workerSessions } : {}),
    serverMessages: transcriptMessages(state.serverMessages),
    status: state.status,
    ...(state.syncWarning ? { syncWarning: state.syncWarning } : {}),
    ...(state.unreadThreadCount !== undefined
      ? { unreadThreadCount: state.unreadThreadCount }
      : {}),
    ...(state.threadsIndexed !== undefined
      ? { threadsIndexed: state.threadsIndexed }
      : {}),
    ...(state.appliedScope !== undefined ? { appliedScope: state.appliedScope } : {}),
    ...taskActivityOf(
      conversation?.kind,
      withActivityHistory(state.activityHistory, state.serverMessages),
      state.loopRuns,
      state.activityEarlier
    ),
    ...(state.originMessages && state.originMessages.length > 0
      ? { originMessages: state.originMessages }
      : {}),
    ...(state.originConversationId
      ? { originConversationId: state.originConversationId }
      : {}),
  };
}

function taskActivityOf(
  kind: CommaConversationKind | undefined,
  serverMessages: readonly ChatMessage[],
  loopRuns: readonly TaskLoopRun[] | undefined,
  earlier: ChatTaskActivity["earlier"]
): { taskActivity?: ChatTaskActivity } {
  if (kind !== "agent_task") return {};
  const activity = withEarlier(taskActivity(serverMessages, loopRuns), earlier);
  return activity ? { taskActivity: activity } : {};
}

function normalizeEnv(env: ConversationChannelEnv): ConversationChannelEnv {
  return { ...env, visibility: env.visibility ?? alwaysVisible };
}

const alwaysVisible: ConversationVisibility = {
  isVisible: () => true,
  subscribe: () => () => {},
};

/** Canonical Comma Message to chat presentation projection for live and snapshot views. */
export function normalizeServerMessages(
  rawMessages: SalixMessage[],
  previous: ChatMessage[],
  conversationKind: CommaConversationKind,
  conversationId = ""
) {
  // Only messages after the newest one held (a stream resumed after it): none of them is held, so what is held is
  // not looked up again. A message held without a seq may be any of them.
  const newestHeld = newestSeq(previous);
  const onlyNewer =
    newestHeld !== undefined &&
    rawMessages.every((message) => (messageSeq(message) ?? 0) > newestHeld);
  const previousById = onlyNewer
    ? new Map<string, ChatMessage>()
    : new Map(previous.map((message) => [message.messageId, message]));
  const hiddenWatchReplies = new Map<
    string,
    { replyTo: string | undefined; threadRoot: string | undefined }
  >();
  for (const message of rawMessages) {
    if (
      !message.platform_message &&
      message.actor_type === "system" &&
      isHiddenTaskWatchMessage(message.metadata?.message_type)
    ) {
      const replyTo =
        message.reply_to_message_id &&
        message.reply_to_message_id !== message.message_id
          ? message.reply_to_message_id
          : undefined;
      const threadRoot =
        message.thread_root_message_id &&
        message.thread_root_message_id !== message.message_id
          ? message.thread_root_message_id
          : replyTo;
      hiddenWatchReplies.set(message.message_id, { replyTo, threadRoot });
    }
  }
  const normalizedTail = rawMessages.flatMap((message) => {
    const platformMessage = message.platform_message;
    if (
      !platformMessage &&
      message.actor_type === "system" &&
      (message.agent_input != null ||
        isHiddenTaskWatchMessage(message.metadata?.message_type) ||
        (message.kind === "app_event" &&
          internalEvent(String(message.metadata?.event_type ?? ""))))
    ) {
      return [];
    }
    const content = platformMessage
      ? platformMessage.content.map(legacyPlatformMediaBlock)
      : message.content;
    const text = contentBlocksToText(content);
    if (!platformMessage && isCommaContextMessage(text)) {
      return [];
    }

    const derivedBlockViews = deriveBlockViews(
      content,
      platformMessage
        ? platformMessage.agent_id
        : message.actor_type === "agent"
          ? message.agent_id
          : undefined,
      conversationId,
      message.message_id
    );
    // A platform send's image is bound to the sending Agent's blob so it can
    // show, but the message holds no attachment the download endpoint reads.
    const blockViews = platformMessage
      ? {
          ...derivedBlockViews,
          attachments: derivedBlockViews.attachments.map((attachment) => ({
            ...attachment,
            attachmentIndex: undefined,
          })),
        }
      : derivedBlockViews;
    const strippedText = platformMessage ? text : stripCommaProtocolMarkers(text);
    const role =
      platformMessage?.role ??
      (assistantActorType(message.actor_type) ? "assistant" : "user");
    const display =
      role === "user" && !platformMessage ? decodeUserMessage(strippedText) : undefined;
    const parts = blockViews.parts.some((part) => part.kind !== "markdown")
      ? blockViews.parts
      : display
        ? userParts(display)
        : [{ kind: "markdown" as const, text: strippedText }];
    const rawMessageType =
      stringValue(message.metadata?.message_type) ??
      noticeKindMessageType(message.metadata?.kind);
    const turnFailed = platformMessage
      ? undefined
      : parseSalixTurnFailure(message, rawMessageType, strippedText);
    const messageType = turnFailed ? TASK_TURN_FAILED : rawMessageType;
    const milestones =
      !platformMessage && message.actor_type === "agent"
        ? milestonesOfBlocks(content)
        : undefined;
    const current = previousById.get(message.message_id);
    const sourceMessageIds = exactOrderedStringArrayValue(
      message.metadata?.source_message_ids
    );
    const voiceCallId = stringValue(message.metadata?.voice_call_id);
    const proactiveReceiptEligible = platformMessage
      ? undefined
      : proactiveReceiptOf(message);
    const next: ChatMessage = {
      actorId: message.actor_type === "agent" ? message.agent_id : undefined,
      actorRole: messageActorRole(message, conversationKind),
      actorType: writerOf(message.actor_type),
      ...(message.participant_id ? { participantId: message.participant_id } : {}),
      attachments: blockViews.attachments,
      ...guestAuthorOf(message),
      blocksKey: blockViews.blocksKey,
      ...(isBrief(messageType, message.client_request_id, conversationId)
        ? { brief: true }
        : {}),
      clientRequestId: message.client_request_id,
      clientSource:
        role === "user" && !platformMessage ? messageClientSource(message) : undefined,
      createdAt: message.created_at,
      createdBy: message.user_id,
      delivery: "sent",
      ...(display ? { display } : {}),
      error: undefined,
      messageId: message.message_id,
      ...(sourceMessageIds.length ? { sourceMessageIds } : {}),
      messageType,
      ...runBlockedOf(messageType, message.metadata),
      ...(turnFailed ? { turnFailed } : {}),
      ...memberChangeOf(message),
      ...noticeOf(
        role,
        platformMessage,
        writerOf(message.actor_type),
        messageActorRole(message, conversationKind),
        conversationKind,
        strippedText,
        blockViews.attachments.length > 0,
        current,
        codeNoticeOf(message, strippedText)
      ),
      ...(milestones ? { milestones } : {}),
      ...(routerRequest(message, conversationKind)
        ? { routerRequest: true as const }
        : {}),
      ...(endsTurn(message) ? { endsTurn: true as const } : {}),
      ...(continuesTurn(message, messageType) ? { continuesTurn: true as const } : {}),
      ...(voiceCallId ? { voiceCallId } : {}),
      ...(proactiveReceiptEligible ? { proactiveReceiptEligible } : {}),
      ...normalizedReplyFields(message, hiddenWatchReplies),
      ...(message.thread_summary &&
      message.thread_summary.root_message_id === message.message_id
        ? {
            threadSummary: normalizeThreadSummary(
              message.thread_summary,
              current?.threadSummary
            ),
          }
        : {}),
      parts,
      refs: blockViews.refs,
      role,
      platformSource: platformMessage?.provider,
      ...(role === "user" && !platformMessage ? messageScreenAppField(message) : {}),
      seq: messageSeq(message),
      source: "server",
      status: "committed",
      text: strippedText,
    };
    // A message kept from before the core parsed messages, or before it read a person's Quick Chat or a code, is read
    // now.
    if (
      current &&
      sameMessage(current, next) &&
      (role !== "assistant" || current.markdown) &&
      (role !== "user" || !announcesTasks(next) || current.createdTasks) &&
      verificationCodesOf(current).length === verificationCodesOf(next).length
    )
      return [current];
    // Read once, when the message arrives or changes; what did not change in it stays as it was (keep.ts).
    return [share(current, { ...next, ...messageReading(next) })];
  });

  const tailById = new Map(
    normalizedTail.map((message) => [message.messageId, message] as const)
  );
  const knownIds = new Set(previousById.keys());
  const normalized = onlyNewer
    ? previous.slice()
    : previous.map((message) => tailById.get(message.messageId) ?? message);

  for (const message of normalizedTail) {
    if (knownIds.has(message.messageId)) continue;
    knownIds.add(message.messageId);
    normalized.push(message);
  }

  const ordered = withLatestSetupOffers(bySeq(normalized), rawMessages);
  if (
    ordered.length === previous.length &&
    ordered.every((message, index) => message === previous[index])
  ) {
    return previous;
  }

  return ordered;
}

const COLLABORATION_MEMBER_CHANGED = "collaboration.member_changed";
const DEVICE_SETUP_OFFER = "device_setup_offer";
const DEVICE_SETUP_OFFER_UPDATED = "device_setup_offer.updated";

/**
 * System events that carry no message for the transcript: delivery records, a
 * setup offer's later state, and `mail.*` changes to a Home mail interaction.
 */
/**
 * Internal runtime notes written for a Task's Router or Worker (watch nudges/alerts,
 * manual status changes, cancellation notices, and child Task reports); a person never reads them.
 */
const HIDDEN_TASK_WATCH_TYPES = new Set([
  "task_status_pending",
  "task_worker_nudge",
  "task_worker_stopped",
  "task_cancelled",
  "task_manual_status",
  "child_task_report",
]);

function isHiddenTaskWatchMessage(messageType: unknown): boolean {
  return typeof messageType === "string" && HIDDEN_TASK_WATCH_TYPES.has(messageType);
}

const NOTICE_KIND_MESSAGE_TYPES = new Set(["sandbox_notice", "cloud_vm_notice"]);

function noticeKindMessageType(value: unknown): string | undefined {
  const kind = stringValue(value);
  return kind && NOTICE_KIND_MESSAGE_TYPES.has(kind) ? kind : undefined;
}

function internalEvent(eventType: string) {
  return (
    eventType.startsWith("mail.") ||
    [
      "provider.output",
      "provider.status",
      "provider.message",
      "message.redelivery",
      DEVICE_SETUP_OFFER_UPDATED,
    ].includes(eventType)
  );
}

/** The newest seq of messages that each have one; undefined when one has none (or there are none). */
function newestSeq(messages: readonly ChatMessage[]): number | undefined {
  let newest: number | undefined;
  for (const message of messages) {
    if (message.seq === undefined) return undefined;
    if (newest === undefined || message.seq > newest) newest = message.seq;
  }
  return newest;
}

/** A canonical message's place in its conversation, when the server said it. */
function messageSeq(message: SalixMessage): number | undefined {
  const seq = (message as { seq?: unknown }).seq;
  return typeof seq === "number" && Number.isSafeInteger(seq) && seq > 0
    ? seq
    : undefined;
}

export function messageSeqs(messages: readonly SalixMessage[]): number[] {
  return messages.flatMap((message) => {
    const seq = messageSeq(message);
    return seq === undefined ? [] : [seq];
  });
}

/**
 * The messages by seq, once every one has its seq (a page of older history goes before what is held). A transcript
 * kept from before messages carried a seq stays in the order it has.
 */
function bySeq(messages: ChatMessage[]): ChatMessage[] {
  if (messages.some((message) => message.seq === undefined)) return messages;
  for (let index = 1; index < messages.length; index++)
    if (messages[index - 1]!.seq! > messages[index]!.seq!)
      return messages.toSorted((a, b) => a.seq! - b.seq!);
  return messages;
}

/**
 * Each device setup offer as its latest update says it. An offer's later state arrives as a hidden
 * `device_setup_offer.updated` event; the message that carried the offer shows that state.
 */
function withLatestSetupOffers(
  messages: ChatMessage[],
  rawMessages: readonly SalixMessage[]
): ChatMessage[] {
  const updates = new Map<string, ChatDeviceSetupOffer>();
  for (const message of rawMessages.toSorted(
    (a, b) => (messageSeq(a) ?? 0) - (messageSeq(b) ?? 0)
  )) {
    if (
      message.actor_type !== "system" ||
      message.kind !== "app_event" ||
      message.metadata?.event_type !== DEVICE_SETUP_OFFER_UPDATED
    )
      continue;
    const offer = deviceSetupOfferValue(
      (message.metadata as { offer?: unknown }).offer
    );
    if (!offer) continue;
    const held = updates.get(offer.offerId);
    if (!held || deviceSetupOfferReplaces(held, offer))
      updates.set(offer.offerId, offer);
  }
  if (updates.size === 0) return messages;
  let changed = false;
  const next = messages.map((message) => {
    if (!message.parts?.some((part) => part.kind === "device-setup-offer"))
      return message;
    let touched = false;
    const parts = message.parts.map((part) => {
      if (part.kind !== "device-setup-offer") return part;
      const update = updates.get(part.offer.offerId);
      if (!update || !deviceSetupOfferReplaces(part.offer, update)) return part;
      touched = true;
      return { ...part, offer: update };
    });
    if (!touched) return message;
    changed = true;
    return { ...message, parts };
  });
  return changed ? next : messages;
}

function canonicalLocalFiles(message: SalixMessage): CommaLocalFileRef[] {
  const refs = new Set<string>();
  const files: CommaLocalFileRef[] = [];

  for (const rawBlock of message.content) {
    if (rawBlock.type !== "local_file") continue;
    const block = rawBlock as Record<string, unknown>;
    const localFileRef = stringValue(block.local_file_ref);
    const displayName = stringValue(block.display_name);
    const mediaType = stringValue(block.media_type);
    const size = numberValue(block.size);
    if (
      !localFileRef ||
      !displayName ||
      !mediaType ||
      size === undefined ||
      refs.has(localFileRef)
    ) {
      continue;
    }
    refs.add(localFileRef);
    files.push({ displayName, localFileRef, mediaType, size });
  }

  return files;
}

function canonicalMessageCreatedAtMs(message: SalixMessage) {
  const seconds = message.created_at;
  return typeof seconds === "number" && Number.isSafeInteger(seconds) && seconds >= 0
    ? seconds * 1_000
    : undefined;
}

// The server stamps the sending session's client kind and platform on user
// messages. It is a display hint only: it names the Comma app the user typed in.
function messageClientSource(message: SalixMessage): ChatMessage["clientSource"] {
  const kind = message.metadata?.client_kind;
  if (kind === "ios") return "iphone";
  if (kind === "watch" || kind === "android" || kind === "web") return kind;
  if (kind !== "electron") return undefined;
  const platform = message.metadata?.client_platform;
  return platform === "macos"
    ? "mac"
    : platform === "windows" || platform === "linux"
      ? platform
      : undefined;
}

function messageScreenAppField(message: SalixMessage): {
  screenApp?: ChatMessage["screenApp"];
} {
  const metadata = objectValue(message.metadata);
  return metadata && Object.hasOwn(metadata, "screen_context")
    ? screenAppField(metadata.screen_context)
    : {};
}

function screenAppField(screenContext: unknown): {
  screenApp?: ChatMessage["screenApp"];
} {
  const sc = objectValue(screenContext);
  const app = sc && Object.hasOwn(sc, "app") ? objectValue(sc.app) : undefined;
  const bundleId =
    app && Object.hasOwn(app, "bundle_id") ? stringValue(app.bundle_id)?.trim() : "";
  const name = app && Object.hasOwn(app, "name") ? stringValue(app.name)?.trim() : "";
  return bundleId && name ? { screenApp: { bundleId, name } } : {};
}

function sameMessage(a: ChatMessage, b: ChatMessage) {
  return (
    a.actorId === b.actorId &&
    a.actorRole === b.actorRole &&
    a.actorType === b.actorType &&
    a.participantId === b.participantId &&
    a.messageType === b.messageType &&
    sameTurnFailed(a.turnFailed, b.turnFailed) &&
    a.brief === b.brief &&
    a.routerRequest === b.routerRequest &&
    a.endsTurn === b.endsTurn &&
    a.continuesTurn === b.continuesTurn &&
    a.proactiveReceiptEligible === b.proactiveReceiptEligible &&
    a.clientRequestId === b.clientRequestId &&
    a.clientSource === b.clientSource &&
    a.blocksKey === b.blocksKey &&
    a.createdAt === b.createdAt &&
    a.createdBy === b.createdBy &&
    a.authorName === b.authorName &&
    a.delivery === b.delivery &&
    a.error === b.error &&
    a.messageId === b.messageId &&
    a.sourceMessageIds?.length === b.sourceMessageIds?.length &&
    (a.sourceMessageIds?.every((id, i) => id === b.sourceMessageIds?.[i]) ?? true) &&
    a.replyToMessageId === b.replyToMessageId &&
    a.threadRootMessageId === b.threadRootMessageId &&
    sameThreadSummary(a.threadSummary, b.threadSummary) &&
    sameReplyPreview(a.replyPreview, b.replyPreview) &&
    a.role === b.role &&
    a.platformSource === b.platformSource &&
    a.screenApp?.bundleId === b.screenApp?.bundleId &&
    a.screenApp?.name === b.screenApp?.name &&
    a.seq === b.seq &&
    a.source === b.source &&
    a.status === b.status &&
    a.text === b.text
  );
}

// Platform rows written before typed media blocks carry `[File: name]` text,
// which Markdown would otherwise read as a display-math block.
const LEGACY_PLATFORM_MEDIA_LABEL = /^\[(File|Image)(?:: (.+))?\]$/;

function legacyPlatformMediaBlock(block: SalixContentBlock): SalixContentBlock {
  const match =
    block.type === "text"
      ? LEGACY_PLATFORM_MEDIA_LABEL.exec(String(block.text ?? ""))
      : null;
  if (!match) {
    return block;
  }
  return {
    type: match[1] === "Image" ? "image" : "file",
    ...(match[2] ? { file_name: match[2] } : {}),
  };
}

function contentBlocksToText(content: SalixContentBlock[]): string {
  return content
    .flatMap((block) => {
      const text = rawTextValue(block.text);
      return text === undefined ? [] : [text];
    })
    .join("\n");
}

function normalizedReplyFields(
  message: SalixMessage,
  hiddenWatchReplies: ReadonlyMap<
    string,
    { replyTo: string | undefined; threadRoot: string | undefined }
  >
): Pick<ChatMessage, "replyToMessageId" | "threadRootMessageId" | "replyPreview"> {
  const replyToMessageId =
    message.reply_to_message_id && hiddenWatchReplies.has(message.reply_to_message_id)
      ? hiddenWatchReplies.get(message.reply_to_message_id)?.replyTo
      : message.reply_to_message_id;
  const threadRootMessageId =
    message.thread_root_message_id &&
    hiddenWatchReplies.has(message.thread_root_message_id)
      ? hiddenWatchReplies.get(message.thread_root_message_id)?.threadRoot
      : message.thread_root_message_id;
  const expectedTargetId = threadRootMessageId ?? replyToMessageId;
  const rawPreview = message.reply_preview;
  const replyPreview: ChatMessage["replyPreview"] =
    rawPreview && expectedTargetId && rawPreview.message_id === expectedTargetId
      ? {
          messageId: rawPreview.message_id,
          role: rawPreview.role,
          actorType: rawPreview.actor_type,
          ...(rawPreview.actor_role ? { actorRole: rawPreview.actor_role } : {}),
          ...(rawPreview.user_id ? { createdBy: rawPreview.user_id } : {}),
          ...(rawPreview.author_name ? { authorName: rawPreview.author_name } : {}),
          text: rawPreview.text,
          ...(rawPreview.attachment_name
            ? { attachmentName: rawPreview.attachment_name }
            : {}),
        }
      : undefined;
  return {
    replyToMessageId,
    threadRootMessageId,
    ...(replyPreview ? { replyPreview } : {}),
  };
}

function sameReplyPreview(
  a: ChatMessage["replyPreview"],
  b: ChatMessage["replyPreview"]
): boolean {
  if (a === b) return true;
  if (!a || !b) return false;
  return (
    a.messageId === b.messageId &&
    a.role === b.role &&
    a.actorType === b.actorType &&
    a.actorRole === b.actorRole &&
    a.createdBy === b.createdBy &&
    a.authorName === b.authorName &&
    a.text === b.text &&
    a.attachmentName === b.attachmentName
  );
}

export function normalizeThreadSummary(
  raw: SalixThreadSummary,
  previous?: ChatThreadSummary
): ChatThreadSummary {
  const participants: ChatThreadParticipant[] = raw.participants.map((p) => {
    const authorName = p.author_name ?? p.name ?? undefined;
    return {
      actorType: p.actor_type,
      ...(p.user_id != null && p.user_id !== "" ? { userId: p.user_id } : {}),
      ...(p.agent_id != null && p.agent_id !== "" ? { agentId: p.agent_id } : {}),
      ...(authorName != null && authorName !== "" ? { authorName } : {}),
      ...(p.platform_source != null && p.platform_source !== ""
        ? { platformSource: p.platform_source }
        : {}),
    };
  });
  const taskConversationId = raw.task_conversation_id?.trim();
  const taskTitle = raw.task_title?.trim();
  const next: ChatThreadSummary = {
    rootMessageId: raw.root_message_id,
    rootSeq: raw.root_seq,
    ...(raw.root_preview != null ? { rootPreview: raw.root_preview } : {}),
    ...(raw.root_actor_type != null ? { rootActorType: raw.root_actor_type } : {}),
    ...(raw.root_platform_source != null
      ? { rootPlatformSource: raw.root_platform_source }
      : {}),
    ...(raw.root_created_at != null ? { rootCreatedAt: raw.root_created_at } : {}),
    replyCount: raw.reply_count,
    lastReplySeq: raw.last_reply_seq,
    lastReplyMessageId: raw.last_reply_message_id,
    lastReplyAt: raw.last_reply_at,
    ...(raw.last_reply_preview != null
      ? { lastReplyPreview: raw.last_reply_preview }
      : {}),
    ...(raw.last_reply_actor_type != null
      ? { lastReplyActorType: raw.last_reply_actor_type }
      : {}),
    ...(raw.last_reply_platform_source != null
      ? { lastReplyPlatformSource: raw.last_reply_platform_source }
      : {}),
    participants,
    hasPendingCard: raw.has_pending_card,
    unread: raw.unread,
    muted: raw.muted,
    readSeq: raw.read_seq,
    ...(taskConversationId ? { taskConversationId } : {}),
    ...(taskTitle ? { taskTitle } : {}),
  };
  return previous && sameThreadSummary(previous, next)
    ? previous
    : share(previous, next);
}

export function sameThreadSummary(
  a: ChatThreadSummary | undefined,
  b: ChatThreadSummary | undefined
): boolean {
  if (a === b) return true;
  if (!a || !b) return false;
  if (
    a.rootMessageId !== b.rootMessageId ||
    a.rootSeq !== b.rootSeq ||
    a.rootPreview !== b.rootPreview ||
    a.rootActorType !== b.rootActorType ||
    a.rootPlatformSource !== b.rootPlatformSource ||
    a.rootCreatedAt !== b.rootCreatedAt ||
    a.replyCount !== b.replyCount ||
    a.lastReplySeq !== b.lastReplySeq ||
    a.lastReplyMessageId !== b.lastReplyMessageId ||
    a.lastReplyAt !== b.lastReplyAt ||
    a.lastReplyPreview !== b.lastReplyPreview ||
    a.lastReplyActorType !== b.lastReplyActorType ||
    a.lastReplyPlatformSource !== b.lastReplyPlatformSource ||
    a.hasPendingCard !== b.hasPendingCard ||
    a.unread !== b.unread ||
    a.muted !== b.muted ||
    a.readSeq !== b.readSeq ||
    a.taskConversationId !== b.taskConversationId ||
    a.taskTitle !== b.taskTitle ||
    a.participants.length !== b.participants.length
  ) {
    return false;
  }
  for (let i = 0; i < a.participants.length; i++) {
    const left = a.participants[i]!;
    const right = b.participants[i]!;
    if (
      left.actorType !== right.actorType ||
      left.userId !== right.userId ||
      left.agentId !== right.agentId ||
      left.authorName !== right.authorName ||
      left.platformSource !== right.platformSource
    ) {
      return false;
    }
  }
  return true;
}

function writerOf(value: string): ChatMessage["actorType"] {
  return value === "user" || value === "agent" || value === "system"
    ? value
    : undefined;
}

function assistantActorType(actorType: string) {
  return actorType === "agent" || actorType === "system";
}

/**
 * A Router's message in a Task that hands it a request made elsewhere, such as in Home. The server marks it
 * (`metadata.task_request`) from the delivery that woke the Router.
 */
function routerRequest(message: SalixMessage, conversationKind: CommaConversationKind) {
  return (
    messageActorRole(message, conversationKind) === "router" &&
    message.metadata?.task_request === true
  );
}

/**
 * A station's Worker's message that ends its turn. The server marks a station Task's post with what its Session
 * declared (`SalixWeb.StationTasks.post/2`): `all_done` and `need_help` end the turn.
 */
function endsTurn(message: SalixMessage) {
  const declared = message.metadata?.declared;
  return (
    message.metadata?.kind === "station_task" &&
    (declared === "all_done" || declared === "need_help")
  );
}

/**
 * A station's Worker's mid-turn message (progress update or `waiting`), while its Session's turn continues.
 * Blocked runs (`task_run_blocked`), failed turns (`task_turn_failed`), and turn-ending posts
 * (`all_done`, `need_help`) do not continue the turn.
 */
function continuesTurn(message: SalixMessage, messageType: string | undefined) {
  return (
    message.metadata?.kind === "station_task" &&
    !endsTurn(message) &&
    messageType !== TASK_RUN_BLOCKED &&
    messageType !== TASK_TURN_FAILED
  );
}

function messageActorRole(
  message: SalixMessage,
  conversationKind: CommaConversationKind
): ChatMessage["actorRole"] {
  if (conversationKind !== "agent_task") {
    return undefined;
  }
  if (message.actor_type !== "agent") {
    return undefined;
  }
  return message.role_label === "delegator" ? "router" : "worker";
}

function deriveBlockViews(
  blocks: SalixContentBlock[] | undefined,
  sourceAgentId?: string,
  conversationId = "",
  messageId = ""
) {
  if (!blocks || blocks.length === 0) {
    return {
      attachments: [] as ChatAttachment[],
      blocksKey: undefined,
      parts: [] as ChatMessagePart[],
      refs: [] as ChatConversationRef[],
    };
  }

  const refs: ChatConversationRef[] = [];
  const attachments: ChatAttachment[] = [];
  const parts: ChatMessagePart[] = [];
  // The plain-text version of a question card, for clients that cannot draw the card: shown only when the card
  // cannot be read.
  const questionFallbacks: ChatMessagePart[] = [];
  let asksQuestion = false;
  // The plain-text version of Mac app cards: shown only when none of the cards can be read.
  const macAppFallbacks: ChatMessagePart[] = [];
  let macAppCards = 0;

  for (const [blockIndex, rawBlock] of blocks.entries()) {
    const block = objectValue(rawBlock);
    if (!block) {
      continue;
    }

    const type = stringValue(block.type);
    if (type === "text") {
      const text = rawTextValue(block.text);
      // Only an agent sends a code.
      const codeParts =
        text !== undefined && sourceAgentId && block.verification_code !== undefined
          ? verificationCodeParts(text, block.verification_code, messageId)
          : undefined;
      if (codeParts) {
        parts.push(...codeParts);
      } else if (text !== undefined) {
        (block.fallback_for === "question"
          ? questionFallbacks
          : block.fallback_for === "mac_app_item"
            ? macAppFallbacks
            : parts
        ).push({
          kind: "markdown",
          text,
        });
      }
      continue;
    }

    if (type === "question") {
      // Only an agent asks.
      const question = sourceAgentId
        ? questionPartValue(rawBlock, messageId)
        : undefined;
      if (question) {
        parts.push(question);
        asksQuestion = true;
      }
      continue;
    }

    if (type === "mac_app_item") {
      // Only an agent shows what it did on the user's Mac.
      const item = sourceAgentId ? macAppItemValue(block) : undefined;
      if (item) {
        parts.push({ kind: "mac-app-item", item });
        macAppCards += 1;
      }
      continue;
    }

    if (type === "question_answer") {
      // Only a person answers.
      const answer = sourceAgentId ? undefined : questionAnswerPartValue(rawBlock);
      if (answer) parts.push(answer);
      continue;
    }

    // Display-length bounds for embedded dynamic_ui / mini_app card metadata.
    const MAX_EMBEDDED_UI_TITLE_CHARS = 200;
    const MAX_EMBEDDED_UI_SUMMARY_CHARS = 4000;

    if (type === "dynamic_ui") {
      const blobRef = salixBlobRefValue(block.blob_ref);
      if (!sourceAgentId || !blobRef) {
        parts.push({
          kind: "markdown",
          text:
            stringValue(block.summary) ?? stringValue(block.text) ?? "UI unavailable",
        });
        continue;
      }
      const rawTitle = stringValue(block.title)?.replace(/\s+/g, " ").trim();
      const title = rawTitle
        ? rawTitle.slice(0, MAX_EMBEDDED_UI_TITLE_CHARS)
        : undefined;
      parts.push({
        kind: "dynamic-ui",
        contentId: blobRef.uuid,
        uiRef: stringValue(block.ui_ref) ?? "unavailable",
        ...(title ? { title } : {}),
        summary: (
          stringValue(block.summary) ??
          stringValue(block.text) ??
          "UI unavailable"
        ).slice(0, MAX_EMBEDDED_UI_SUMMARY_CHARS),
        originTaskId: stringValue(block.origin_task_id),
        version: numberValue(block.version) ?? 0,
        conversationId,
        messageId,
        attachmentIndex: blockIndex,
      });
      continue;
    }

    if (type === "mini_app") {
      // Only the Task's agent deploys an app; anything else shows as its summary.
      const summary = (
        stringValue(block.summary) ??
        stringValue(block.text) ??
        stringValue(block.name) ??
        "App unavailable"
      ).slice(0, MAX_EMBEDDED_UI_SUMMARY_CHARS);
      const appId = stringValue(block.app_id);
      const appVersion = numberValue(block.app_version);
      if (
        !sourceAgentId ||
        numberValue(block.version) !== 1 ||
        !appId ||
        appId.length > 256 ||
        appVersion === undefined ||
        !Number.isSafeInteger(appVersion) ||
        appVersion <= 0
      ) {
        parts.push({ kind: "markdown", text: summary });
        continue;
      }
      parts.push({
        kind: "mini-app",
        appId,
        appVersion,
        name: (stringValue(block.name) ?? summary).slice(
          0,
          MAX_EMBEDDED_UI_TITLE_CHARS
        ),
        summary,
        conversationId,
        messageId,
      });
      continue;
    }

    if (type === "conversation_ref") {
      const inlinePart = decodeInlineMessagePart(rawBlock);
      if (inlinePart) {
        parts.push(inlinePart);
        continue;
      }
      const referencedConversationId = stringValue(block.conversation_id);
      if (referencedConversationId) {
        const referencedGroupId = stringValue(block.group_id);
        refs.push({
          activityStatus: stringValue(block.activity_status),
          conversationId: referencedConversationId,
          ...(referencedGroupId === undefined ? {} : { groupId: referencedGroupId }),
          kind: conversationKindValue(block.kind),
          status: stringValue(block.status),
          title: stringValue(block.title),
        });
      }
      continue;
    }

    if (type === "file" || type === "image") {
      const blobRef = salixBlobRefValue(block.blob_ref);
      const downloadFileName = downloadableAttachmentFileName(block, sourceAgentId);
      attachments.push({
        agentId: blobRef ? sourceAgentId : undefined,
        attachmentIndex: downloadFileName !== undefined ? blockIndex : undefined,
        blockType: type,
        blobRef,
        fileName: downloadFileName ?? stringValue(block.file_name),
        height: pixelValue(block.height),
        mimeType: stringValue(block.mime_type),
        size: numberValue(block.size),
        title: stringValue(block.title),
        width: pixelValue(block.width),
        workspacePath: vfsPathValue(block),
      });
      continue;
    }

    if (type === DEVICE_SETUP_OFFER) {
      // Only an agent's message offers a setup.
      const offer = sourceAgentId ? decodeInlineMessagePart(rawBlock) : undefined;
      if (offer) parts.push(offer);
      continue;
    }

    if (type === "local_file") {
      const mediaType = stringValue(block.media_type);
      attachments.push({
        blockType: localFileAttachmentBlockType(mediaType),
        fileName: stringValue(block.display_name),
        localFileRef: localFileRefValue(block.local_file_ref),
        mimeType: mediaType,
        size: numberValue(block.size),
        title: undefined,
      });
      continue;
    }

    const fallbackText = rawTextValue(block.text);
    if (fallbackText !== undefined) {
      parts.push({
        kind: "markdown",
        text: fallbackText,
      });
    }
  }

  // A deployed app's message also carries its summary as text, for clients that cannot draw the card: the card shows
  // the summary, so the text is not shown twice.
  const appSummaries = new Set(
    parts.flatMap((part) => (part.kind === "mini-app" ? [part.summary.trim()] : []))
  );
  if (appSummaries.size > 0)
    for (let i = parts.length - 1; i >= 0; i--) {
      const part = parts[i]!;
      if (part.kind === "markdown" && appSummaries.has(part.text.trim()))
        parts.splice(i, 1);
    }

  return {
    attachments,
    blocksKey: JSON.stringify(blocks),
    parts: [
      ...(asksQuestion ? parts : [...parts, ...questionFallbacks]),
      ...(macAppCards > 0 ? [] : macAppFallbacks),
    ],
    refs,
  };
}

const MAC_APP_ITEM_APPS = new Set([
  "calendar",
  "reminders",
  "notes",
  "contacts",
  "maps",
]);

/** A `mac_app_item` block as a chat card's item, or undefined when it names no app or title. */
function macAppItemValue(block: Record<string, unknown>): ChatMacAppItem | undefined {
  const app = stringValue(block.app);
  const title = stringValue(block.title)?.trim();
  if (!app || !MAC_APP_ITEM_APPS.has(app) || !title) return undefined;
  const text = (key: string) => stringValue(block[key])?.trim() || undefined;
  const item: ChatMacAppItem = {
    app: app as ChatMacAppItem["app"],
    title,
    itemId: text("item_id"),
    start: text("start"),
    end: text("end"),
    allDay: block.all_day === true || undefined,
    calendar: text("calendar"),
    color: /^#[0-9A-Fa-f]{6}$/.test(text("color") ?? "") ? text("color") : undefined,
    location: text("location"),
    due: text("due"),
    completed: block.completed === true || undefined,
    list: text("list"),
    folder: text("folder"),
    detail: text("detail"),
    address: text("address"),
    latitude: numberValue(block.latitude),
    longitude: numberValue(block.longitude),
    category: text("category"),
  };
  return Object.fromEntries(
    Object.entries(item).filter(([, value]) => value !== undefined)
  ) as ChatMacAppItem;
}

/** A pixel count a block declares, within what an image can be. */
function pixelValue(value: unknown): number | undefined {
  const pixels = numberValue(value);
  return pixels !== undefined &&
    Number.isSafeInteger(pixels) &&
    pixels >= 1 &&
    pixels <= 100_000
    ? pixels
    : undefined;
}

function conversationKindValue(value: unknown): CommaConversationKind | undefined {
  return value === "user_chat" || value === "agent_task" ? value : undefined;
}

function hasQuestionAnswerPart(message?: ChatMessage): boolean {
  return message?.parts?.some((part) => part.kind === "question-answer") === true;
}

export function combineMessages(
  serverMessages: ChatMessage[],
  pending: readonly (Pick<
    PendingSend,
    "clientRequestId" | "createdAt" | "status" | "text"
  > &
    Partial<PendingSend>)[],
  resolvedMessageIds?: readonly string[]
) {
  if (pending.length === 0) {
    return serverMessages;
  }

  return [
    ...serverMessages,
    ...pending.map<ChatMessage>((item, index) => ({
      clientRequestId: item.clientRequestId,
      attachments: [
        ...(item.uploads?.map<ChatAttachment>((upload) => ({
          // An image shows as one still loading until it uploaded; one that failed shows as its file.
          blockType: upload.isImage && upload.status !== "failed" ? "image" : "file",
          fileName: upload.name,
          mimeType: undefined,
          size: upload.size,
          title: undefined,
          // A message's attachment stored by reference has no bytes here to show from before it is stored.
          ...(upload.status === "uploading" && !upload.byReference
            ? { uploadingId: upload.id }
            : {}),
          ...(upload.path ? { workspacePath: upload.path } : {}),
        })) ?? []),
        ...(item.localFiles?.map<ChatAttachment>((file) => ({
          blockType: localFileAttachmentBlockType(file.mediaType),
          fileName: file.displayName,
          localFileRef: file.localFileRef,
          mimeType: file.mediaType,
          size: file.size,
          title: undefined,
        })) ?? []),
      ],
      blocksKey: undefined,
      createdAt: item.createdAt,
      createdBy: undefined,
      delivery: item.status === "failed" ? "failed" : "sending",
      error: item.error,
      failureAction: item.failureAction,
      messageId: resolvedMessageIds?.[index] ?? `pending:${item.clientRequestId}`,
      display: decodeUserMessage(item.text),
      parts: item.questionAnswer
        ? [
            ...userParts(decodeUserMessage(item.text)),
            { kind: "question-answer" as const, ...item.questionAnswer },
          ]
        : userParts(decodeUserMessage(item.text)),
      refs: [],
      ...(item.replyToMessageId ? { replyToMessageId: item.replyToMessageId } : {}),
      ...screenAppField(item.screenContext),
      role: "user",
      source: "pending",
      status: item.status,
      text: item.text,
    })),
  ];
}

/** The `messageType` of a person's words said to Quick Chat, which Home shows over the Task they started. */
export const QUICK_CHAT_MESSAGE_TYPE = "quick_chat";

/** Whether a message announces the Tasks in its parts: any message not from a person, and a person's Quick Chat. */
export function announcesTasks(
  message: Pick<ChatMessage, "role" | "messageType">
): boolean {
  return message.role !== "user" || message.messageType === QUICK_CHAT_MESSAGE_TYPE;
}

/**
 * Whether a message is a request to the Router: a person's message, their Quick Chat included. The server delivers
 * a Quick Chat to the Router as it does typed words; the Router may reply or end its turn (its status frames settle
 * the thinking line either way), so the chat awaits it as any request.
 */
export function asksRouter(message: Pick<ChatMessage, "role">): boolean {
  return message.role === "user";
}

/**
 * What the core reads from a committed message's parts and sends with it: the Tasks a message announces
 * (`createdTasks`, see `announcesTasks`) and an assistant's parsed Markdown (`markdown`). A fixture that builds
 * messages by hand reads them with this, as the core does.
 */
export function messageReading(
  message: Pick<ChatMessage, "parts" | "refs" | "role" | "messageType">
): Pick<ChatMessage, "createdTasks" | "markdown"> {
  const parts = message.parts ?? [];
  return {
    // A person's Quick Chat always says which Tasks it announces, none included
    // (its Task can be unavailable): a kept copy with the field is known read.
    ...(announcesTasks(message)
      ? {
          ...(message.role === "user" ? { createdTasks: [] } : {}),
          ...createdTasksOf(parts, message.refs),
        }
      : {}),
    ...(message.role === "assistant"
      ? { markdown: messageMarkdown(parts) as ChatMessage["markdown"] }
      : {}),
  };
}

/** The Tasks a message announces (`ChatMessage.createdTasks`); none, no field. */
export function createdTasksOf(
  parts: readonly ChatMessagePart[],
  refs: ChatMessage["refs"]
): Pick<ChatMessage, "createdTasks"> {
  const seen = new Set<string>();
  const created: NonNullable<ChatMessage["createdTasks"]> = [];
  for (const part of parts) {
    if (part.kind !== "inline-task") continue;
    const id = part.task.conversationId;
    if (!id || part.task.unavailable || seen.has(id)) continue;
    seen.add(id);
    created.push({
      conversationId: id,
      ...(part.task.groupId === undefined ? {} : { groupId: part.task.groupId }),
      ...(part.task.title === undefined ? {} : { title: part.task.title }),
      ...(part.task.updatedAt === undefined ? {} : { updatedAt: part.task.updatedAt }),
    });
  }
  for (const ref of refs) {
    if (ref.kind !== "agent_task" || seen.has(ref.conversationId)) continue;
    seen.add(ref.conversationId);
    created.push({
      conversationId: ref.conversationId,
      ...(ref.groupId === undefined ? {} : { groupId: ref.groupId }),
      ...(ref.title === undefined ? {} : { title: ref.title }),
    });
  }
  return created.length === 0 ? {} : { createdTasks: created };
}

/**
 * Whether an agent's message is worth a notification (`ChatMessage.notice`): the Router speaking, in Home chat (where
 * no role is stamped) or a Task, in its own words. A worker's step, a system notice or another platform's message is
 * not.
 */
/** Why a `task_run_blocked` message's model could not start, as its station said. */
function runBlockedOf(
  messageType: string | undefined,
  metadata: SalixMessage["metadata"]
): Pick<ChatMessage, "runBlockedError"> {
  if (messageType !== TASK_RUN_BLOCKED) return {};
  const blocked = metadata?.[TASK_RUN_BLOCKED];
  const error =
    blocked && typeof blocked === "object" && !Array.isArray(blocked)
      ? stringValue((blocked as Record<string, unknown>).error)
      : undefined;
  return error ? { runBlockedError: error } : {};
}

/** A guest's message in a Task together: the name the server stamped on it, as its writer has no account. */
function guestAuthorOf(message: SalixMessage): Pick<ChatMessage, "authorName"> {
  if (message.actor_type !== "user" || !message.user_id?.startsWith("guest:"))
    return {};
  const name = stringValue(message.metadata?.author_name)?.trim();
  return name ? { authorName: name } : {};
}

/**
 * A Task together's line for its people when a member joined, left it or was taken out (a product event of the
 * server's). Any other status draws no line.
 */
function memberChangeOf(message: SalixMessage): Pick<ChatMessage, "memberChange"> {
  if (message.kind !== "app_event") return {};
  if (message.metadata?.event_type !== COLLABORATION_MEMBER_CHANGED) return {};
  const member = message.metadata.member as {
    user_id?: unknown;
    status?: unknown;
  } | null;
  const status = member?.status;
  const userId = member?.user_id;
  return (status === "joined" || status === "left" || status === "removed") &&
    typeof userId === "string"
    ? { memberChange: { status, userId } }
    : {};
}

/**
 * A Task whose model cannot start: the last word that counts is its station's `task_run_blocked` message, with no
 * switch to another model (`task_run_switched`) and no other word of its Worker after it.
 */
function taskRunBlockedOf(
  kind: CommaConversationKind | undefined,
  messages: readonly ChatMessage[]
): Pick<ConversationProjection, "taskRunBlocked"> {
  if (kind !== "agent_task") return {};
  for (let index = messages.length - 1; index >= 0; index--) {
    const message = messages[index]!;
    if (message.messageType === TASK_RUN_SWITCHED) return {};
    if (message.messageType === TASK_TURN_FAILED) return {};
    if (message.messageType === TASK_RUN_BLOCKED)
      return {
        taskRunBlocked: {
          messageId: message.messageId,
          ...(message.runBlockedError ? { error: message.runBlockedError } : {}),
        },
      };
    if (message.actorRole === "worker" && message.text.trim() !== "") return {};
  }
  return {};
}

function noticeOf(
  role: string,
  platformMessage: unknown,
  actorType: ChatMessage["actorType"],
  actorRole: ChatMessage["actorRole"],
  conversationKind: CommaConversationKind,
  text: string,
  attached: boolean,
  previous: ChatMessage | undefined,
  /** What it says in the place of a code: a notification never holds one. */
  codeNotice: string | undefined
): Pick<ChatMessage, "notice"> {
  if (role !== "assistant" || platformMessage || actorType === "system") return {};
  const router =
    actorRole === "router" ||
    (actorRole === undefined && conversationKind === "user_chat");
  // Only the Router's words are read for a preview: a Worker's are never shown in a banner.
  if (!router) return {};
  if (codeNotice) return { notice: { preview: codeNotice } };
  // The preview parses the text: a message read before with the same text keeps the one it has.
  const preview =
    previous?.notice && previous.text === text
      ? previous.notice.preview
      : previewText(text);
  // Files alone are worth a notice too; the preview is then empty.
  return preview || attached ? { notice: { preview } } : {};
}

/** Keeps a notification's payload small; it sits far past what a banner shows, which fades the rest itself. */
const NOTICE_PREVIEW_MAX = 500;
/** A run of inline nodes as the words it shows: marks dropped, a link or image as its text, code as written. */
function inlineWords(nodes: readonly MarkdownNode[] | undefined): string {
  return (nodes ?? [])
    .map((node) => {
      switch (node.type) {
        case "text":
          return String(node.content ?? "");
        case "inline_code":
          return String(node.code ?? "");
        case "math_inline":
          return String(node.content ?? "");
        case "image":
          return String(node.alt ?? "");
        case "hardbreak":
          return "\n";
        case "footnote_reference":
        case "checkbox_input":
          return "";
        default:
          return inlineWords(node.children);
      }
    })
    .join("");
}

/** A table row's cells as words, an empty cell as "—" so every cell stays under its column. */
function rowWords(row: MarkdownNode | undefined): string[] {
  return ((row?.cells as MarkdownNode[] | undefined) ?? []).map(
    (cell) => inlineWords(cell.children).replace(/\s+/g, " ").trim() || "—"
  );
}

/**
 * The lines a block shows in a banner: each paragraph, heading, list item and code line on its own line, an
 * admonition's title before its body, a table's rows (its header row first) as their cells joined by " · ", and rules,
 * footnotes and blank lines left out, since a banner shows only its first few lines.
 */
function blockLines(node: MarkdownNode): string[] {
  switch (node.type) {
    case "paragraph":
    case "heading":
      return inlineWords(node.children).split("\n");
    case "list":
      return ((node.items as MarkdownNode[] | undefined) ?? []).flatMap(blockLines);
    case "code_block":
      return String(node.code ?? "").split("\n");
    case "math_block":
      return String(node.content ?? "").split("\n");
    case "admonition":
      return [String(node.title ?? ""), ...(node.children ?? []).flatMap(blockLines)];
    case "table": {
      const rows = [
        node.header as MarkdownNode | undefined,
        ...((node.rows as MarkdownNode[] | undefined) ?? []),
      ];
      return rows.map((row) => rowWords(row).join(" · "));
    }
    case "html_block":
      return String(node.content ?? node.raw ?? "")
        .replace(/<[^>]*>/g, "")
        .split("\n");
    case "thematic_break":
    case "footnote":
      return [];
    default:
      return (node.children ?? []).flatMap(blockLines);
  }
}

/**
 * Text as plain words for a notification: the Markdown read as every client reads it, its marks dropped, one line per
 * paragraph, item, code line or table row and no blank lines, bounded without an ellipsis of its own.
 */
export function previewText(text: string): string {
  return parseMarkdown(text)
    .flatMap(blockLines)
    .map((line) => line.replace(/[ \t]+/g, " ").trim())
    .filter((line) => line !== "")
    .join("\n")
    .slice(0, NOTICE_PREVIEW_MAX);
}

/** A person's message as parts: the words shown, task mentions as chips, a model mention as `@name`. */
const BRIEF_TYPES = new Set(["task_command", "meeting_recording"]);

function isBrief(
  messageType: string | undefined,
  clientRequestId: string | undefined,
  conversationId: string
) {
  return (
    (messageType !== undefined && BRIEF_TYPES.has(messageType)) ||
    (conversationId !== "" && clientRequestId === `delegate-task-${conversationId}`)
  );
}

function localFileAttachmentBlockType(mediaType: string | undefined) {
  return inlineImageMediaTypeOf({ mimeType: mediaType })
    ? ("image" as const)
    : ("file" as const);
}

function localFileRefValue(value: unknown) {
  const ref = stringValue(value);
  return ref && /^lfi1_[A-Za-z0-9_-]{43}$/.test(ref) ? ref : undefined;
}

function salixBlobRefValue(value: unknown): ChatAttachment["blobRef"] {
  const ref = objectValue(value);
  if (!ref) return undefined;
  const kind = stringValue(ref.kind);
  const uuid = stringValue(ref.uuid);
  const hash = stringValue(ref.hash);
  const size = numberValue(ref.size);
  if (
    kind !== "blob" ||
    !uuid ||
    !/^[0-9a-f]{32}$/.test(uuid) ||
    !hash ||
    !/^[0-9a-f]{64}$/.test(hash) ||
    size === undefined ||
    !Number.isSafeInteger(size) ||
    size < 0
  ) {
    return undefined;
  }
  return { hash, kind, size, uuid };
}

/**
 * Match ConversationAttachments.downloadable?/1 for canonical string filenames
 * and open's sender requirement. Any size downloads: the endpoint streams.
 * This only suppresses known unusable actions; the attachment endpoint still
 * decides whether the caller can retrieve the bytes. Preview refs deliberately
 * keep their separate, stricter parsing contract above.
 */
function downloadableAttachmentFileName(
  block: Record<string, unknown>,
  sourceAgentId?: string
): string | undefined {
  const ref = objectValue(block.blob_ref);
  const size = numberValue(ref?.size);
  if (
    !sourceAgentId ||
    !stringValue(ref?.uuid) ||
    !stringValue(ref?.hash) ||
    size === undefined ||
    !Number.isInteger(size) ||
    size < 0
  ) {
    return undefined;
  }

  const explicit = attachmentBasename(stringValue(block.file_name));
  const source = attachmentBasename(vfsPathValue(block));
  // Match Salix's legacy convention using the complete source basename.
  // A terminal dot-token cannot distinguish a filename from a description.
  const legacyDescription =
    explicit &&
    source &&
    explicit !== source &&
    [" - ", " – ", " — "].some((separator) => {
      const prefix = source + separator;
      return explicit.startsWith(prefix) && explicit.slice(prefix.length).trim() !== "";
    });
  const fileName = (legacyDescription ? source : explicit) ?? source ?? "attachment";
  return new TextEncoder().encode(fileName).byteLength <=
    chatAttachmentDownloadMaxFileNameBytes
    ? fileName
    : undefined;
}

const attachmentBasename = (path: string | undefined) => {
  const name = path?.trim().replace(/\/+$/, "").split("/").at(-1);
  return name && ![".", ".."].includes(name) ? name : undefined;
};

function vfsPathValue(block: Record<string, unknown>) {
  // Images bind file_ref first. A file block requires its top-level path.
  if (block.type === "image") {
    const fileRef = objectValue(block.file_ref);
    if (fileRef?.environment_id === "vfs" && typeof fileRef.path === "string") {
      return fileRef.path.trim();
    }
  }
  return stringValue(block.path)?.trim();
}

export function reconcilePending(
  pending: PendingSend[],
  serverMessages: ChatMessage[]
) {
  // Nothing waits to be sent (the common case): the transcript is not walked.
  if (pending.length === 0) return pending;
  const seenClientRequestIds = new Set<string>();
  const answeredQuestionIds = new Set<string>();
  for (const message of serverMessages) {
    if (message.clientRequestId) {
      seenClientRequestIds.add(message.clientRequestId);
    }
    if (message.role === "user") {
      seenClientRequestIds.add(message.messageId);
    }
    if (message.parts) {
      for (const part of message.parts) {
        if (part.kind === "question-answer") {
          answeredQuestionIds.add(part.questionMessageId);
        }
      }
    }
  }
  const left = pending.filter(
    (item) =>
      !seenClientRequestIds.has(item.clientRequestId) &&
      !(
        item.questionAnswer &&
        answeredQuestionIds.has(item.questionAnswer.questionMessageId)
      )
  );
  return left.length === pending.length ? pending : left;
}

function replacePending(pending: PendingSend[], next: PendingSend) {
  const found = pending.some((item) => item.clientRequestId === next.clientRequestId);
  if (!found) {
    return [...pending, next];
  }

  return pending.map((item) =>
    item.clientRequestId === next.clientRequestId ? next : item
  );
}

/** The message's text with its uploaded files listed. */
function composeUploadedMessage(text: string, uploads: readonly DraftAttachment[]) {
  return composeMessageWithAttachments(
    text,
    uploads.map((attachment) => ({ name: attachment.name, path: attachment.path! }))
  );
}

/** A file the draft keeps on this computer (a local ref, or a path): it counts toward the local files, not the uploads. */
function isLocalAttachment(attachment: DraftAttachment) {
  return attachment.localFile !== undefined || attachment.localPath !== undefined;
}

function replaceAttachment(attachments: DraftAttachment[], next: DraftAttachment) {
  return attachments.map((attachment) =>
    attachment.id === next.id ? next : attachment
  );
}

function setBoundedObservation(
  observations: Map<string, number>,
  id: string,
  sequence: number
) {
  observations.delete(id);
  observations.set(id, sequence);
  while (observations.size > PRESENTATION_INDEX_LIMIT) {
    const oldest = observations.keys().next().value;
    if (oldest === undefined) {
      break;
    }
    observations.delete(oldest);
  }
}

function setBoundedValue<T>(values: Map<string, T>, id: string, value: T) {
  values.delete(id);
  values.set(id, value);
  while (values.size > PRESENTATION_INDEX_LIMIT) {
    const oldest = values.keys().next().value;
    if (oldest === undefined) {
      break;
    }
    values.delete(oldest);
  }
}

function addBoundedSet(values: Set<string>, value: string, limit: number) {
  values.delete(value);
  values.add(value);
  while (values.size > limit) {
    const oldest = values.values().next().value;
    if (oldest === undefined) break;
    values.delete(oldest);
  }
}

/** Whether `file` is one no upload takes, whatever else the message carries: too large, or of a type not taken. */
function refusesAttachment(file: AttachmentUploadInput, transcodesImages: boolean) {
  return (
    file.size > MAX_ATTACHMENT_BYTES ||
    (!isAllowedAttachment(file.name) &&
      !(transcodesImages && isTranscodedImageAttachment(file.name)))
  );
}

/** A byte limit as a person reads it: `10 MB`, `512 MB`. */
function formatLimit(bytes: number) {
  return bytes % (1024 * 1024) === 0
    ? `${bytes / (1024 * 1024)} MB`
    : `${bytes / 1_000_000} MB`;
}

/** Why `file` cannot go with a message that has `projectedCount` files already, in `locale`; undefined when it can. */
export function validateAttachment(
  file: AttachmentUploadInput,
  projectedCount: number,
  locale: CommaLocale,
  transcodesImages: boolean
): string | undefined {
  if (projectedCount >= MAX_ATTACHMENTS_PER_MESSAGE) {
    return commaMessages.chat_too_many_attachments({}, { locale });
  }

  if (file.size > MAX_ATTACHMENT_BYTES) {
    return commaMessages.chat_attachment_too_large(
      { limit: formatLimit(MAX_ATTACHMENT_BYTES) },
      { locale }
    );
  }

  if (
    !isAllowedAttachment(file.name) &&
    !(transcodesImages && isTranscodedImageAttachment(file.name))
  ) {
    return commaMessages.chat_unsupported_attachment({}, { locale });
  }

  return undefined;
}

/** The request a reply is owed to: the last message, when it asks the Router. */
function awaitedRequest(serverMessages: readonly ChatMessage[]) {
  const last = serverMessages.at(-1);
  if (!last || !asksRouter(last)) return undefined;
  const independentQuestionIds = new Set<string>();
  for (const message of serverMessages) {
    const question = message.parts?.find((part) => part.kind === "question");
    if (question?.kind === "question" && question.independent) {
      independentQuestionIds.add(question.messageId);
    }
  }
  if (isSilentQuestionAnswerMessage(last, independentQuestionIds)) return undefined;
  return last;
}

function deriveAwaitingReply(
  conversation: CommaConversation | undefined,
  pending: PendingSend[],
  serverMessages: ChatMessage[]
) {
  if (conversation?.kind === "agent_task") {
    return false;
  }

  if (isTerminalStatus(conversation?.status)) {
    return false;
  }

  if (pending.some((item) => item.status !== "failed")) {
    return true;
  }

  const responsePending =
    awaitedRequest(serverMessages) !== undefined || conversation?.status === "waiting";
  if (!responsePending) {
    return false;
  }

  // A user-tail transcript only means that no visible provider reply was
  // appended. The Router may already have ended its runtime turn without
  // calling the explicit IM delivery tool, so use the canonical activity
  // snapshot to avoid presenting an idle session as "still thinking".
  if (isSettledActivityStatus(conversation?.activity_status)) {
    return false;
  }

  return true;
}

function isSettledActivityStatus(status: string | undefined) {
  return ["idle", "paused", "failed"].includes(status ?? "");
}

function isFailedActivity(activity: ChatActivity | undefined) {
  return activity?.status === "failed" || activity?.status === "error";
}

function activitySettlesCurrentTurn(
  activity: ChatActivity | undefined,
  serverMessages: readonly ChatMessage[]
) {
  if (!isFailedActivity(activity) || !isBoundChatActivity(activity)) {
    return false;
  }
  const currentUserMessage = serverMessages.findLast(asksRouter);
  return Boolean(
    currentUserMessage &&
    activity.sourceMessageIds.includes(currentUserMessage.messageId)
  );
}

function isBoundChatActivity(
  activity: ChatActivity | undefined
): activity is BoundChatActivity {
  return Boolean(
    activity?.ownerTurnKey &&
    activity.producerEpoch &&
    activity.responseKey &&
    activity.sequence !== undefined &&
    activity.sourceMessageIds?.length &&
    activity.summaryClass &&
    activity.streamIncarnation !== undefined
  );
}

function deriveAwaitingSince({
  awaitingReply,
  currentAwaitingReply,
  currentAwaitingSince,
  now,
}: {
  awaitingReply: boolean;
  currentAwaitingReply: boolean;
  currentAwaitingSince: number | undefined;
  now: number;
}) {
  if (!awaitingReply) {
    return undefined;
  }

  if (currentAwaitingReply && currentAwaitingSince !== undefined) {
    return currentAwaitingSince;
  }

  return now;
}

function isTerminalStatus(status: string | undefined) {
  return status === "cancelled" || status === "failed";
}

function classifyError(error: unknown): ConversationErrorKind {
  if (error instanceof CommaApiError) {
    if (error.status === 401) {
      return "unauthorized";
    }
    if (error.status === 403) {
      return "forbidden";
    }
    if (error.status === 404) {
      return "not-found";
    }
  }

  return "network";
}

function isAssistantDraftEvent(event: CommaConversationEvent, eventName: string) {
  return (
    eventName.startsWith("message_draft_") || event.type.startsWith("message_draft_")
  );
}

function isAssistantMessageCreated(event: CommaConversationEvent, eventName: string) {
  const raw = event as CommaConversationEvent & Record<string, unknown>;
  return (
    (eventName === "message_created" || event.type === "message_created") &&
    raw.role === "assistant"
  );
}

function isUserMessageCreated(event: CommaConversationEvent, eventName: string) {
  const raw = event as CommaConversationEvent & Record<string, unknown>;
  return (
    (eventName === "message_created" || event.type === "message_created") &&
    raw.role === "user"
  );
}

function exactOrderedStringArrayValue(value: unknown) {
  if (
    !Array.isArray(value) ||
    !value.every((item): item is string => typeof item === "string" && item.length > 0)
  ) {
    return [];
  }

  return [...value];
}

function nonNegativeIntegerValue(value: unknown) {
  return typeof value === "number" && Number.isInteger(value) && value >= 0
    ? value
    : undefined;
}

function positiveIntegerValue(value: unknown) {
  return typeof value === "number" && Number.isInteger(value) && value > 0
    ? value
    : undefined;
}

function activitySummaryClassValue(value: unknown): ActivitySummaryClass | undefined {
  return value === "none" || value === "generic" || value === "public"
    ? value
    : undefined;
}

function participantActivityStateValue(
  value: unknown
): ChatParticipantStatus["state"] | undefined {
  return value === "active" || value === "error" || value === "stopped"
    ? value
    : undefined;
}

function participantStatusValue(
  raw: Record<string, unknown> | null | undefined,
  expectedConversationId: string
): ChatParticipantStatus | undefined {
  if (!raw) return undefined;
  const conversationId = stringValue(raw.conversation_id);
  const participantId = stringValue(raw.participant_id);
  const state = participantActivityStateValue(raw.state);
  const status = typeof raw.status === "string" ? raw.status : undefined;
  const updatedAt = numberValue(raw.updated_at);
  if (
    conversationId !== expectedConversationId ||
    participantId === undefined ||
    state === undefined ||
    status === undefined ||
    updatedAt === undefined
  ) {
    return undefined;
  }
  return {
    conversationId,
    participantId,
    state,
    status,
    updatedAt,
    ...(stringValue(raw.issue) ? { issue: stringValue(raw.issue) } : {}),
    ...(state === "error" &&
    stringValue(raw.issue) &&
    participantIssueDetail(raw.issue_detail)
      ? { issueDetail: participantIssueDetail(raw.issue_detail) }
      : {}),
    ...(state === "active" &&
    (raw.working_provider === "wechat" ||
      raw.working_provider === "telegram" ||
      raw.working_provider === "signal")
      ? { workingProvider: raw.working_provider }
      : {}),
    ...(state === "active" && raw.loop_wake === true ? { loopWake: true } : {}),
    ...(state === "active" && workingConversationIds(raw.working_conversation_ids)
      ? { workingConversationIds: workingConversationIds(raw.working_conversation_ids) }
      : {}),
    ...(state === "active" && raw.waiting === true ? { waiting: true } : {}),
    ...(state === "active" && stringValue(raw.wait_tool)
      ? { waitTool: stringValue(raw.wait_tool) }
      : {}),
    ...(state === "active" &&
    (raw.waiting === true || stringValue(raw.wait_tool)) &&
    numberValue(raw.wait_started_at)
      ? { waitStartedAt: numberValue(raw.wait_started_at) }
      : {}),
  };
}

/** The run each Task was last seen with, by Group and conversation, for the next channel opened on it. */
const rememberedTaskRuns = new Map<string, ChatTaskRun>();
const REMEMBERED_TASK_RUNS = 64;
const taskRunKey = (groupId: string, conversationId: string) =>
  `${groupId}\n${conversationId}`;

/** A Task's place, model and its model's maker as the Task status stream sent them; none before a server sends them. */
export function taskRun(run: CommaTaskRun | undefined): ChatTaskRun | undefined {
  if (!run) return undefined;
  const place: ChatTaskRun["place"] =
    run.place.kind === "station"
      ? {
          kind: "station",
          deviceId: run.place.device_id,
          ...(run.place.name ? { name: run.place.name } : {}),
        }
      : run.place.kind === "sandbox"
        ? {
            kind: "sandbox",
            ...(run.place.repo
              ? {
                  repo: {
                    owner: run.place.repo.owner,
                    name: run.place.repo.name,
                    ...(run.place.repo.base_ref
                      ? { baseRef: run.place.repo.base_ref }
                      : {}),
                    ...(run.place.repo.branch ? { branch: run.place.repo.branch } : {}),
                  },
                }
              : {}),
            state: run.place.state,
            ...(run.place.reason ? { reason: run.place.reason } : {}),
            ...(run.place.screen_owner ? { screenOwner: run.place.screen_owner } : {}),
            ...(run.place.screen_owner && run.place.screen_device
              ? { screenDevice: run.place.screen_device }
              : {}),
            ...(run.place.screen_owner && run.place.screen_active
              ? { screenActive: true }
              : {}),
            ...(run.place.task_models ? { taskModels: run.place.task_models } : {}),
          }
        : { kind: run.place.kind };
  const model: ChatTaskRun["model"] = !run.model
    ? undefined
    : run.model.kind === "runtime"
      ? {
          kind: "runtime",
          ...(run.model.provider ? { provider: run.model.provider } : {}),
          ...(run.model.name ? { name: run.model.name } : {}),
        }
      : run.model.kind === "catalog"
        ? { kind: "catalog", name: run.model.name }
        : { kind: "platform" };
  const vendor =
    run.model?.kind === "platform" ? "comma" : run.model?.vendor || undefined;
  return {
    place,
    ...(model ? { model } : {}),
    ...(vendor ? { vendor } : {}),
    ...(run.facts ? { facts: codingFacts(run.facts) } : {}),
  };
}

/** What a coding Task's sandbox and GitHub answered last, as the server kept it: each part once read. */
function codingFacts(facts: NonNullable<CommaTaskRun["facts"]>): ChatCodingFacts {
  return {
    ...(facts.usage !== undefined
      ? { usage: facts.usage ? toCodingUsage(facts.usage) : null }
      : {}),
    ...(facts.changes ? { changes: facts.changes } : {}),
    ...(facts.pull_request !== undefined
      ? {
          pullRequest: facts.pull_request
            ? { ...toPullRequest(facts.pull_request), body: null }
            : null,
        }
      : {}),
  };
}

function sameTaskRun(a: ChatTaskRun | undefined, b: ChatTaskRun | undefined): boolean {
  if (a === b) return true;
  if (!a || !b) return false;
  if (a.vendor !== b.vendor) return false;
  if (a.place !== b.place && JSON.stringify(a.place) !== JSON.stringify(b.place)) {
    return false;
  }
  if (a.model !== b.model && JSON.stringify(a.model) !== JSON.stringify(b.model)) {
    return false;
  }
  return sameCodingFacts(a.facts, b.facts);
}

function sameCodingFacts(
  a: ChatCodingFacts | undefined,
  b: ChatCodingFacts | undefined
): boolean {
  if (a === b) return true;
  if (!a || !b) return false;
  if ((a.usage === undefined) !== (b.usage === undefined)) return false;
  if ((a.changes === undefined) !== (b.changes === undefined)) return false;
  if ((a.pullRequest === undefined) !== (b.pullRequest === undefined)) return false;
  if (a.usage !== b.usage && JSON.stringify(a.usage) !== JSON.stringify(b.usage)) {
    return false;
  }
  if (
    a.changes !== b.changes &&
    JSON.stringify(a.changes) !== JSON.stringify(b.changes)
  ) {
    return false;
  }
  if (
    a.pullRequest !== b.pullRequest &&
    JSON.stringify(a.pullRequest) !== JSON.stringify(b.pullRequest)
  ) {
    return false;
  }
  return true;
}

function sameIssueDetail(
  a: ChatParticipantIssueDetail | undefined,
  b: ChatParticipantIssueDetail | undefined
): boolean {
  if (a === b) return true;
  if (!a || !b) return false;
  return (
    a.source === b.source &&
    a.profileId === b.profileId &&
    a.profileName === b.profileName &&
    a.resetAt === b.resetAt &&
    a.credits === b.credits &&
    a.trigger === b.trigger &&
    a.exhaustionScope === b.exhaustionScope &&
    a.workspaceId === b.workspaceId
  );
}

function sameBoundWorker(
  a: ChatBoundWorker | undefined,
  b: ChatBoundWorker | undefined
): boolean {
  if (a === b) return true;
  if (!a || !b) return false;
  return (
    a.participantId === b.participantId && a.actorId === b.actorId && a.name === b.name
  );
}

function sameParticipantStatuses(
  a: readonly ChatParticipantStatus[] | undefined,
  b: readonly ChatParticipantStatus[] | undefined
): boolean {
  if (a === b) return true;
  if (!a || !b || a.length !== b.length) return false;
  for (let i = 0; i < a.length; i += 1) {
    const x = a[i]!;
    const y = b[i]!;
    if (
      x.conversationId !== y.conversationId ||
      x.participantId !== y.participantId ||
      x.actorId !== y.actorId ||
      x.actorRole !== y.actorRole ||
      x.name !== y.name ||
      x.state !== y.state ||
      x.status !== y.status ||
      x.updatedAt !== y.updatedAt ||
      x.waitTool !== y.waitTool ||
      x.waitStartedAt !== y.waitStartedAt ||
      x.toolName !== y.toolName ||
      x.toolGoal !== y.toolGoal ||
      x.toolTarget !== y.toolTarget ||
      x.issue !== y.issue ||
      !sameIssueDetail(x.issueDetail, y.issueDetail)
    ) {
      return false;
    }
  }
  return true;
}

function sameWorkerSessions(
  a: readonly ChatWorkerSession[] | undefined,
  b: readonly ChatWorkerSession[] | undefined
): boolean {
  if (a === b) return true;
  if (!a || !b || a.length !== b.length) return false;
  for (let i = 0; i < a.length; i += 1) {
    const x = a[i]!;
    const y = b[i]!;
    if (
      x.participantId !== y.participantId ||
      x.actorId !== y.actorId ||
      x.slot !== y.slot ||
      x.label !== y.label ||
      x.model !== y.model ||
      x.runtime !== y.runtime ||
      x.isPrimary !== y.isPrimary ||
      x.subscribed !== y.subscribed ||
      x.state !== y.state ||
      x.status !== y.status ||
      x.updatedAt !== y.updatedAt ||
      x.issue !== y.issue ||
      !sameIssueDetail(x.issueDetail, y.issueDetail)
    ) {
      return false;
    }
  }
  return true;
}

export function participantIssueDetail(
  value: unknown
): ChatParticipantIssueDetail | undefined {
  if (!value || typeof value !== "object") return undefined;
  const raw = value as Record<string, unknown>;
  const resetAt = numberValue(raw.reset_at);
  const exhaustionScope =
    raw.exhaustion_scope === "team_member_cap" ||
    raw.exhaustion_scope === "team_pool_exhausted" ||
    raw.exhaustion_scope === "org_spend_cap_exceeded"
      ? raw.exhaustion_scope
      : undefined;
  const workspaceId = stringValue(raw.workspace_id);
  const detail: ChatParticipantIssueDetail = {
    ...(stringValue(raw.source) ? { source: stringValue(raw.source) } : {}),
    ...(stringValue(raw.profile_id) ? { profileId: stringValue(raw.profile_id) } : {}),
    ...(stringValue(raw.profile_name)
      ? { profileName: stringValue(raw.profile_name) }
      : {}),
    ...(resetAt !== undefined && resetAt > 0 ? { resetAt } : {}),
    ...(raw.credits === true ? { credits: true as const } : {}),
    ...(raw.trigger === "background" || raw.trigger === "voice_call"
      ? { trigger: raw.trigger }
      : {}),
    ...(exhaustionScope ? { exhaustionScope } : {}),
    ...(workspaceId ? { workspaceId } : {}),
  };
  return Object.keys(detail).length > 0 ? detail : undefined;
}

function workingConversationIds(value: unknown): string[] | undefined {
  if (!Array.isArray(value)) return undefined;
  const ids = [
    ...new Set(value.filter((id): id is string => typeof id === "string" && id !== "")),
  ];
  return ids.length > 0 ? ids : undefined;
}

function activityPayloadValue(
  raw: Record<string, unknown>,
  summaryClass: ActivitySummaryClass
):
  | {
      action: string | undefined;
      goal: string | undefined;
      phase: "execution" | "idle" | "messaging" | "thinking";
      status: "failed" | "idle" | "running";
      summary: string | undefined;
      target: string | undefined;
      toolName: string | undefined;
    }
  | undefined {
  const phase = stringValue(raw.phase);
  const status = stringValue(raw.status);

  if (summaryClass === "generic" && phase === "thinking" && status === "failed") {
    return {
      action: undefined,
      goal: undefined,
      phase,
      status,
      summary: undefined,
      target: undefined,
      toolName: undefined,
    };
  }

  if (
    summaryClass === "generic" &&
    status === "running" &&
    (phase === "thinking" || phase === "messaging")
  ) {
    const copy = phase === "thinking" ? "Thinking" : "Typing";
    return {
      action: copy,
      goal: undefined,
      phase,
      status,
      summary: copy,
      target: undefined,
      toolName: undefined,
    };
  }

  if (
    summaryClass === "public" &&
    ((phase === "thinking" && status === "running") ||
      (phase === "execution" && (status === "running" || status === "failed")))
  ) {
    const summary = publicActivityProseValue(raw.summary);
    const action = optionalPublicActivityProseValue(raw.action);
    const goal = optionalPublicActivityProseValue(raw.goal);
    const target = optionalPublicActivityProseValue(raw.target);
    const toolName = optionalPublicActivityProseValue(raw.tool_name);
    if (
      summary === undefined ||
      action === null ||
      goal === null ||
      target === null ||
      toolName === null
    ) {
      return undefined;
    }
    return {
      action,
      goal,
      phase,
      status,
      summary,
      target,
      toolName,
    };
  }

  if (summaryClass === "none" && phase === "idle" && status === "idle") {
    return {
      action: undefined,
      goal: undefined,
      phase,
      status,
      summary: undefined,
      target: undefined,
      toolName: undefined,
    };
  }

  return undefined;
}

function publicActivityProseValue(value: unknown): string | undefined {
  return typeof value === "string" &&
    value.trim() !== "" &&
    Array.from(value).length <= PUBLIC_ACTIVITY_PROSE_MAX_CODEPOINTS
    ? value
    : undefined;
}

function optionalPublicActivityProseValue(value: unknown): string | null | undefined {
  if (value === undefined || value === null) return undefined;
  return publicActivityProseValue(value) ?? null;
}

function visibleReplyDraftFrameKind(
  raw: Record<string, unknown>
): "cancelled" | "completed" | "delta" | "started" | undefined {
  const suffix =
    typeof raw.type === "string" && raw.type.startsWith("message_draft_")
      ? raw.type.slice("message_draft_".length)
      : raw.status;

  return suffix === "started" ||
    suffix === "delta" ||
    suffix === "completed" ||
    suffix === "cancelled"
    ? suffix
    : undefined;
}

function sendErrorDetail(error: unknown, locale: CommaLocale) {
  if (error instanceof CommaApiError) {
    if (error.body?.error === "billing_unavailable") {
      switch (error.body.reason) {
        case "insufficient_credits":
          if (error.body.exhaustion_scope === "team_member_cap")
            return commaMessages.billing_team_member_cap_detail({}, { locale });
          if (
            error.body.exhaustion_scope === "team_pool_exhausted" ||
            error.body.exhaustion_scope === "org_spend_cap_exceeded"
          )
            return commaMessages.billing_team_pool_exhausted_detail({}, { locale });
          return commaMessages.chat_insufficient_credits({}, { locale });
        case "account_inactive":
          return commaMessages.chat_billing_account_inactive({}, { locale });
        case "missing_account":
          return commaMessages.chat_billing_account_missing({}, { locale });
        case "model_not_in_plan":
          return commaMessages.chat_billing_model_not_in_plan({}, { locale });
        default:
          return commaMessages.chat_billing_unavailable({}, { locale });
      }
    }

    // API error codes are control-plane values, not user-facing prose. Unknown
    // codes deliberately fall back to the generic failed-send label in the UI.
    return undefined;
  }

  return error instanceof Error ? error.message : undefined;
}

function sendFailureAction(error: unknown): "billing" | "model" | undefined {
  if (!(error instanceof CommaApiError) || error.body?.error !== "billing_unavailable")
    return undefined;
  if (error.body.reason === "insufficient_credits") return "billing";
  if (error.body.reason === "model_not_in_plan") return "model";
  return undefined;
}

/** An upload the server turned away for what the file is: sending it again is turned away again. */
function uploadRefused(error: unknown) {
  return error instanceof CommaApiError && [404, 413, 415].includes(error.status);
}

function uploadErrorMessage(error: unknown, locale: CommaLocale, limit: number) {
  if (error instanceof CommaApiError) {
    if (error.status === 404) {
      return commaMessages.chat_server_unsupported_attachment({}, { locale });
    }
    if (error.status === 413) {
      return commaMessages.chat_attachment_too_large(
        { limit: formatLimit(limit) },
        { locale }
      );
    }
    if (error.status === 415) {
      return commaMessages.chat_unsupported_attachment({}, { locale });
    }
  }

  if (error instanceof CoreError) {
    if (error.code === "timeout") {
      return commaMessages.chat_upload_timed_out({}, { locale });
    }
    if (error.code === "network") {
      return commaMessages.chat_upload_network_failed({}, { locale });
    }
  }

  return error instanceof Error
    ? error.message
    : commaMessages.chat_upload_failed({}, { locale });
}

function stringValue(value: unknown) {
  return typeof value === "string" ? value : undefined;
}

// Message text is positional content: an empty or whitespace-only block can be
// the only separator between two inline elements and must not be normalized.
function rawTextValue(value: unknown) {
  return typeof value === "string" ? value : undefined;
}

function numberValue(value: unknown) {
  return typeof value === "number" ? value : undefined;
}

function objectValue(value: unknown) {
  if (!value || typeof value !== "object" || Array.isArray(value)) {
    return undefined;
  }

  return value as Record<string, unknown>;
}
