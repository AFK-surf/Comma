import { cancel } from "../../env";
import { ChatError } from "../../api";
import type {
  ChatLeasedTarget,
  ChatMessage as ContractChatMessage,
  ChatTarget,
  ChatThreadScope,
} from "@comma/chat-contract";
import { baseLocale } from "@comma/i18n";
import { draftMarkdown } from "../../../markdown/stream";
import { isDraftOnlyChange, isStreamingAssistantDraftOnlyChange } from "../../runtime";
import type { ChatCoordinatorOptions } from "../hostContract";
import {
  withSessionAssistantDraft,
  withSessionDraft,
} from "../projection/draftProjection";
import {
  chatKey,
  createChatEntry,
  type ChatChannelHost,
  type ChatEntry,
} from "./chatEntry";
import { ChatPublisher } from "./ChatPublisher";
import {
  isSameLiveBoundary,
  StaleChatSessionError,
  type ChatSessionBoundary,
} from "./sessionBoundary";

const MAX_RETAINED_CHAT_SESSIONS = 32;

/**
 * The retained entries, each bound to the session boundary it was opened
 * under, and the publisher that reads them. An entry
 * whose session is no longer current is quarantined: disposed and published
 * away.
 */
export class ChatEntries {
  readonly #channelHost: ChatChannelHost;
  readonly #entries = new Map<string, ChatEntry>();
  readonly openBoundary: () => ChatSessionBoundary;
  readonly publisher: ChatPublisher;

  constructor(
    openBoundary: () => ChatSessionBoundary,
    options: Pick<
      ChatCoordinatorOptions,
      | "env"
      | "findExternalQuestion"
      | "getClientDeviceId"
      | "locale"
      | "onCanonicalMessagesAppended"
      | "onInitialCanonicalSnapshot"
      | "onLocalFilesCommitted"
      | "onStateChanged"
      | "onThreadEvent"
      | "store"
      | "transcodeAttachment"
    >
  ) {
    const {
      findExternalQuestion,
      getClientDeviceId,
      onCanonicalMessagesAppended,
      onInitialCanonicalSnapshot,
      onLocalFilesCommitted,
      onStateChanged,
      onThreadEvent,
      transcodeAttachment,
    } = options;
    this.#channelHost = {
      env: options.env,
      findExternalQuestion,
      getClientDeviceId,
      // Read when an entry opens: a host whose language can change (Electron
      // Main follows the account language) exposes it as a getter.
      get locale() {
        return options.locale ?? baseLocale;
      },
      onCanonicalMessagesAppended,
      onInitialCanonicalSnapshot,
      onLocalFilesCommitted,
      onThreadEvent,
      transcodeAttachment,
      store: options.store,
    };
    this.openBoundary = openBoundary;
    this.publisher = new ChatPublisher(this.#entries, onStateChanged);
  }

  get(key: string) {
    return this.#entries.get(key);
  }

  values() {
    return this.#entries.values();
  }

  ensure(target: ChatTarget, initialScope?: ChatThreadScope) {
    const key = chatKey(target);
    const boundary = this.openBoundary();
    boundary.assertCurrent();
    const existing = this.#entries.get(key);
    if (existing && isSameLiveBoundary(existing.boundary, boundary)) {
      existing.boundary.assertCurrent();
      return existing;
    }
    if (existing) this.dispose(key, existing);
    if (this.#entries.size >= MAX_RETAINED_CHAT_SESSIONS) {
      throw new Error(
        `Chat retains at most ${MAX_RETAINED_CHAT_SESSIONS} active sessions.`
      );
    }

    const entry = createChatEntry(
      target,
      boundary,
      this.#channelHost,
      (changed) => this.#onChannelChanged(changed),
      initialScope
    );
    this.#entries.set(key, entry);
    boundary.assertCurrent();
    return entry;
  }

  required(target: ChatLeasedTarget) {
    const key = chatKey(target);
    const boundary = this.openBoundary();
    boundary.assertCurrent();
    const entry = this.#entries.get(key);
    if (!entry) {
      throw new ChatError(
        `Chat session ${target.groupId}/${target.conversationId} is not retained.`,
        { code: "chat_not_retained" }
      );
    }
    if (!isSameLiveBoundary(entry.boundary, boundary)) {
      this.quarantine(key, entry);
      throw new StaleChatSessionError();
    }
    if (entry.subscribers.get(target.subscriberId) !== target.leaseId) {
      throw new ChatError(
        `The stale chat lease for ${target.groupId}/${target.conversationId} is no longer current.`,
        { code: "stale_lease" }
      );
    }
    entry.boundary.assertCurrent();
    return entry;
  }

  dispose(key: string, entry: ChatEntry) {
    if (this.#entries.get(key) !== entry) return;
    cancel(entry.env, entry.releaseTimer);
    entry.releaseTimer = undefined;
    entry.releaseSubscription();
    entry.channel.stop();
    this.#entries.delete(key);
  }

  /** Disposes every entry, then publishes. */
  reset() {
    for (const [key, entry] of this.#entries) {
      this.dispose(key, entry);
    }
    this.publisher.publish();
  }

  quarantine(key: string, entry: ChatEntry) {
    if (this.#entries.get(key) !== entry) return;
    this.dispose(key, entry);
    this.publisher.publish();
  }

  touch(entry: ChatEntry) {
    if (!entry.boundary.isCurrent()) {
      this.quarantine(entry.key, entry);
      return;
    }
    entry.revision += 1;
    entry.projection = undefined;
    entry.runtimeProjection = undefined;
    this.publisher.publish();
    if (!entry.boundary.isCurrent()) {
      this.quarantine(entry.key, entry);
    }
  }

  /**
   * A keystroke is a draft-only emit: it patches the draft into the cached
   * projections, keeping state() exact, and publishes drafts alone. Anything
   * else moved conversation content and republishes the runtime snapshot.
   */
  #onChannelChanged(entry: ChatEntry) {
    const previous = entry.observedState;
    const next = entry.channel.getSnapshot();
    entry.observedState = next;
    if (entry.boundary.isCurrent() && isDraftOnlyChange(previous, next)) {
      if (entry.projection)
        entry.projection = { ...entry.projection, draft: next.draft };
      if (entry.runtimeProjection) {
        entry.runtimeProjection = withSessionDraft(
          entry.runtimeProjection,
          next.draft,
          entry.draftEpoch
        );
      }
      this.publisher.publishDrafts();
      return;
    }
    if (
      entry.boundary.isCurrent() &&
      entry.projection &&
      isStreamingAssistantDraftOnlyChange(previous, next)
    ) {
      const nextDraft = next.assistantDraft!;
      const assistantDraft = {
        ...nextDraft,
        markdown: draftMarkdown(
          nextDraft.draftId,
          nextDraft.text,
          false
        ) as ContractChatMessage["markdown"],
      };
      entry.revision += 1;
      entry.projection = { ...entry.projection, assistantDraft };
      if (entry.runtimeProjection) {
        entry.runtimeProjection = withSessionAssistantDraft(
          entry.runtimeProjection,
          assistantDraft,
          entry.revision
        );
      }
      this.publisher.publish();
      if (!entry.boundary.isCurrent()) {
        this.quarantine(entry.key, entry);
      }
      return;
    }
    this.touch(entry);
    if (previous.draft !== next.draft) this.publisher.publishDrafts();
  }
}
