import { Effect } from "effect";
import type { ChatEnv, TimerHandle } from "../../env";
import type {
  ChatRuntimeSession,
  ChatTarget,
  ChatThreadScope,
  ConversationProjection,
} from "@comma/chat-contract";
import type { CommaLocale } from "@comma/i18n";
import {
  ConversationChannel,
  channelEnv,
  type ConversationChannelState,
} from "../../runtime";
import type { ChatCoordinatorOptions } from "../hostContract";
import type {
  ChatAttachmentIntakeFailure,
  ChatEntryAttachmentIntake,
} from "../intake/intakeOutcomes";
import type { ChatSessionBoundary } from "./sessionBoundary";

/** One retained conversation: its channel and everything Main owns about it. */
export type ChatEntry = {
  attachmentIntakes: Map<string, ChatEntryAttachmentIntake>;
  attachmentIntakeFailures: Map<string, ChatAttachmentIntakeFailure>;
  activeSendIntent: ChatSendIntentReservation | undefined;
  committedSendIntents: Set<string>;
  inFlightSendIntents: Set<string>;
  boundary: ChatSessionBoundary;
  channel: ConversationChannel;
  conversationId: string;
  groupId: string;
  draftEpoch: number;
  draftOwnerSurfaceId: string | undefined;
  key: string;
  /** The channel state last projected, to tell a draft-only emit apart. */
  observedState: ConversationChannelState;
  projection: ConversationProjection | undefined;
  runtimeProjection: ChatRuntimeSession | undefined;
  releaseTimer: TimerHandle | undefined;
  /** Timers and time for what this entry waits on. */
  env: ChatEnv;
  releaseSubscription: () => void;
  revision: number;
  subscribers: Map<string, string>;
  subscriberScopes: Map<string, ChatThreadScope | undefined>;
  surfaceProjections: Map<string, SurfaceProjectionState>;
  workspaceId: string;
};

export type ChatSendIntentReservation = {
  committing: boolean;
  draftEpoch: number;
  leaseId: string;
  sendIntentId: string;
  subscriberId: string;
  surfaceId: string;
};

export type SurfaceProjectionState = {
  generation: number;
  lastUsed: number;
  minVisibleObservationSequence: number;
};

/** The host hooks every retained conversation channel is built with. */
export type ChatChannelHost = {
  env: ChatEnv;
  findExternalQuestion: ChatCoordinatorOptions["findExternalQuestion"];
  getClientDeviceId: ChatCoordinatorOptions["getClientDeviceId"];
  locale: CommaLocale;
  onCanonicalMessagesAppended: ChatCoordinatorOptions["onCanonicalMessagesAppended"];
  onInitialCanonicalSnapshot: ChatCoordinatorOptions["onInitialCanonicalSnapshot"];
  onLocalFilesCommitted: ChatCoordinatorOptions["onLocalFilesCommitted"];
  onThreadEvent: ChatCoordinatorOptions["onThreadEvent"];
  transcodeAttachment: ChatCoordinatorOptions["transcodeAttachment"];
  store: ChatCoordinatorOptions["store"];
};

export function chatKey(target: ChatTarget) {
  return `${target.groupId}/${target.conversationId}`;
}

/** A new entry whose channel reports every change to `onChanged`. */
export function createChatEntry(
  target: ChatTarget,
  boundary: ChatSessionBoundary,
  host: ChatChannelHost,
  onChanged: (entry: ChatEntry) => void,
  initialScope?: ChatThreadScope
): ChatEntry {
  const kept = host.store?.seed(target, initialScope);
  const channel = new ConversationChannel({
    api: boundary.api,
    ...(host.findExternalQuestion
      ? {
          findExternalQuestion: (messageId) =>
            host.findExternalQuestion?.(target, messageId),
        }
      : {}),
    getClientDeviceId: () => host.getClientDeviceId?.(target.workspaceId),
    conversationId: target.conversationId,
    groupId: target.groupId,
    env: channelEnv(host.env, host.transcodeAttachment),
    ...(initialScope ? { initialScope } : {}),
    ...(kept ? { initialState: kept.state } : {}),
    ...(kept?.questionDeciders?.length
      ? { initialQd: [kept.questionDeciders, kept.unverifiedQuestionIds] as const }
      : {}),
    getLocale: () => host.locale,
    ...(host.onLocalFilesCommitted
      ? { onLocalFilesCommitted: host.onLocalFilesCommitted }
      : {}),
    ...(host.onCanonicalMessagesAppended
      ? {
          onCanonicalMessagesAppended: (input) =>
            host.onCanonicalMessagesAppended?.({ ...input, target }),
        }
      : {}),
    ...(host.onInitialCanonicalSnapshot
      ? {
          onInitialCanonicalSnapshot: (input) =>
            host.onInitialCanonicalSnapshot?.({ ...input, target }),
        }
      : {}),
    ...(host.onThreadEvent
      ? {
          onThreadEvent: (event) => host.onThreadEvent?.({ target, event }),
        }
      : {}),
    workspaceId: target.workspaceId,
  });
  const entry: ChatEntry = {
    attachmentIntakes: new Map(),
    attachmentIntakeFailures: new Map(),
    activeSendIntent: undefined,
    committedSendIntents: new Set(),
    inFlightSendIntents: new Set(),
    boundary,
    channel,
    conversationId: target.conversationId,
    groupId: target.groupId,
    draftEpoch: 0,
    draftOwnerSurfaceId: undefined,
    key: chatKey(target),
    observedState: channel.getSnapshot(),
    projection: undefined,
    runtimeProjection: undefined,
    releaseSubscription: () => {},
    releaseTimer: undefined,
    env: host.env,
    revision: 0,
    subscribers: new Map(),
    subscriberScopes: new Map(),
    surfaceProjections: new Map(),
    workspaceId: target.workspaceId,
  };
  entry.releaseSubscription = channel.subscribe(() => {
    const [qd, uqd] = channel.getQd();
    host.store?.changed(
      target,
      channel.getSnapshot(),
      channel.getCanonicalServerMessages(),
      channel.hasReceivedCanonicalSnapshot(),
      channel.getMessageScope(),
      qd,
      uqd
    );
    onChanged(entry);
  });
  // What was being sent when the device stopped goes again, with the same request id: the server keeps it once.
  for (const clientRequestId of kept?.resend ?? [])
    host.env.runner.fork(Effect.ignore(channel.retry(clientRequestId)));
  return entry;
}
