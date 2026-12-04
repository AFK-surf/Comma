// Follow-up suggestions for a settled chat turn (`chatSuggestions`): the server writes them with one model call for the
// turn's last assistant message, in the requested locale. Asked once per turn and locale while a chat shows it; a
// settled (`ready`) answer (including a genuine empty list) is kept for this account and conversation tail so
// revisiting costs no second model call. While the conversation is busy, cached suggestions are hidden without
// discarding them. When the raw tail advances (e.g. bookkeeping event, Task status change, new user turn, or hidden
// watch barrier), stale suggestions are hidden immediately and conditionally revalidated with `known_target_message_id`
// once idle: if Salix confirms `unchanged`, the cached items are reused with zero extra model calls; if a barrier
// superseded the turn, the cache is replaced with `[]`. A `deferred` answer stays uncached and retries once per idle
// transition (including when idle arrives while the request is still in flight); a transient `failed`/transport error
// shows `[]` while mounted and retries on the next show.
//
// Bounds: one read in flight per turn; at most 32 turns kept (the least recently shown go first, never one shown now).
import type { ChatRuntimeSnapshot } from "@comma/chat-contract";
import type { Topic, Value } from "@comma/core-kernel";
import { Effect, Option, Result } from "effect";
import { route } from "./api.ts";
import { commaChatSuggestionsResponseSchema } from "./comma/api-schemas.ts";
import type { ChatSuggestion } from "./contract.ts";
import { type Ctx, Live } from "./ctx.ts";

const MAX_KEPT = 32;

type KeptEntry = {
  readonly conversationKey: string;
  readonly items: ChatSuggestion[];
  validatedTail: string | null;
  readonly targetMessageId: string | null;
};

type ConversationSignalState = {
  tail: string | null;
  busy: boolean;
  idleEpoch: number;
};

export type ConversationSuggestionSignal = {
  readonly tail?: string | undefined;
  readonly busy?: boolean | undefined;
};

const conversationKeyOf = (group: unknown, conversation: unknown) =>
  `${String(group)} ${String(conversation)}`;

const keyOf = (topic: Topic) =>
  `${conversationKeyOf(topic.group, topic.conversation)} ${String(topic.message)} ${String(topic.locale)}`;

const activeNonWaiting = (
  participant:
    | { readonly state: string; readonly waiting?: boolean | undefined }
    | undefined
): boolean =>
  participant !== undefined &&
  participant.state === "active" &&
  participant.waiting !== true;

export class ChatSuggestions {
  readonly #ctx: Ctx;
  readonly #live: Live;
  /** Settled (`ready`) results in the order last shown: the first is the next to go. */
  readonly #kept = new Map<string, KeptEntry>();
  /** Topics that must be checked/revalidated once their conversation becomes idle. */
  readonly #recheck = new Set<string>();
  /** Topics whose latest read failed transiently (5xx/network/LLM error): shown as `[]`, cleared on stop. */
  readonly #failed = new Set<string>();
  /** Latest observed raw tail, busy state, and idle epoch per conversation (`group conversation`). */
  readonly #signals = new Map<string, ConversationSignalState>();
  /** Currently in-flight HTTP read token per topic key. */
  readonly #inFlight = new Map<string, number>();
  /** Latest idle epoch that already triggered an immediate retry after a `deferred` response. */
  readonly #deferredRetryEpoch = new Map<string, number>();
  #readToken = 0;
  #accountKey: string | null = null;

  constructor(ctx: Ctx) {
    this.#ctx = ctx;
    this.#live = new Live(ctx.runner);
    const { kernel } = ctx;
    kernel.source("chatSuggestions", {
      start: (topic) => {
        const key = keyOf(topic);
        const convKey = conversationKeyOf(topic.group, topic.conversation);
        this.#failed.delete(key);
        this.#deferredRetryEpoch.delete(key);
        const signal = this.#signals.get(convKey);
        const currentTail = signal?.tail ?? null;
        const kept = this.#kept.get(key);
        const validKept =
          kept !== undefined &&
          (currentTail === null || kept.validatedTail === currentTail);

        if (validKept) {
          // Shown again with an unchanged tail: it goes to the back of the line.
          this.#kept.delete(key);
          this.#kept.set(key, kept);
          this.#recheck.delete(key);
          return;
        }

        if (signal?.busy) {
          this.#recheck.add(key);
          return;
        }

        this.#recheck.delete(key);
        this.#startRead(topic);
      },
      stop: (topic) => {
        const key = keyOf(topic);
        this.#stopRead(topic);
        this.#recheck.delete(key);
        this.#failed.delete(key);
        this.#deferredRetryEpoch.delete(key);
        this.#evict();
      },
      compute: (topic): Value => {
        const key = keyOf(topic);
        if (this.#failed.has(key)) return { ok: [] };
        const convKey = conversationKeyOf(topic.group, topic.conversation);
        const signal = this.#signals.get(convKey);
        const kept = this.#kept.get(key);
        if (signal?.busy) {
          return kept !== undefined && kept.items.length === 0
            ? { ok: [] }
            : { ok: null };
        }
        if (kept !== undefined) {
          const currentTail = signal?.tail ?? null;
          if (currentTail === null || kept.validatedTail === currentTail) {
            return { ok: kept.items };
          }
          return { ok: null };
        }
        return { ok: null };
      },
      evictAfterMs: 0,
    });
    ctx.session.onChange(() => {
      const key = ctx.session.accountKey();
      if (key === this.#accountKey) return;
      this.#accountKey = key;
      // Nothing one account was suggested is shown to another.
      this.#kept.clear();
      this.#recheck.clear();
      this.#failed.clear();
      this.#signals.clear();
      this.#inFlight.clear();
      this.#deferredRetryEpoch.clear();
      for (const topic of this.#shown()) {
        this.#stopRead(topic);
        kernel.store.invalidate(topic);
        this.#startRead(topic);
      }
    });
  }

  /**
   * Observes live conversation state published by `Chat`: hides cached
   * suggestions while a conversation is busy, conditionally revalidates when
   * its raw tail advances (preserving cached items across bookkeeping events),
   * and retries `deferred` topics in-place when activity settles.
   */
  observeSnapshot(snapshot: ChatRuntimeSnapshot): void {
    for (const { groupId, conversationId, state } of snapshot.sessions) {
      const highestHistorySeq =
        state.history?.ranges.reduce((max, [, end]) => (end > max ? end : max), 0) ?? 0;
      const lastServerMsgId = state.serverMessages.at(-1)?.messageId ?? "";
      const convStatus = state.conversation?.status ?? "";
      const tail = `${highestHistorySeq}:${lastServerMsgId}:${convStatus}`;
      const busy =
        state.assistantDraft !== undefined ||
        state.awaitingReply ||
        state.activity !== undefined ||
        state.pending.length > 0 ||
        activeNonWaiting(state.participantStatus) ||
        state.participantStatuses?.some((participant) =>
          activeNonWaiting(participant)
        ) === true;

      this.observeConversation(groupId, conversationId, { tail, busy });
    }
  }

  /** Updates the observed tail/busy signal for one conversation (`group`, `conversation`). */
  observeConversation(
    group: string,
    conversation: string,
    signal: ConversationSuggestionSignal
  ): void {
    const convKey = conversationKeyOf(group, conversation);
    const prev = this.#signals.get(convKey);
    const nextTail = signal.tail !== undefined ? signal.tail : (prev?.tail ?? null);
    const nextBusy = signal.busy !== undefined ? signal.busy : (prev?.busy ?? false);
    const hadTail = prev !== undefined && prev.tail !== null;
    const tailChanged = hadTail && nextTail !== null && prev.tail !== nextTail;
    const busyChanged = prev !== undefined ? prev.busy !== nextBusy : nextBusy;
    const becameIdle = !nextBusy && (prev === undefined || prev.busy);
    const prevIdleEpoch = prev?.idleEpoch ?? 0;
    const nextIdleEpoch = becameIdle ? prevIdleEpoch + 1 : prevIdleEpoch;

    this.#signals.set(convKey, {
      tail: nextTail,
      busy: nextBusy,
      idleEpoch: nextIdleEpoch,
    });

    if (!hadTail && nextTail !== null) {
      for (const entry of this.#kept.values()) {
        if (entry.conversationKey === convKey && entry.validatedTail === null) {
          entry.validatedTail = nextTail;
        }
      }
    }

    if (!tailChanged && !busyChanged && !becameIdle) {
      return;
    }

    for (const topic of this.#shown()) {
      if (conversationKeyOf(topic.group, topic.conversation) !== convKey) continue;
      const key = keyOf(topic);
      if (this.#failed.has(key)) continue;
      const kept = this.#kept.get(key);
      const keptStale =
        kept !== undefined && nextTail !== null && kept.validatedTail !== nextTail;

      if (tailChanged) {
        this.#deferredRetryEpoch.delete(key);
        this.#ctx.kernel.store.invalidate(topic);
        if (this.#inFlight.has(key)) {
          // Let an in-flight read finish so a cold generation's target_message_id
          // can drive one zero-LLM conditional revalidation against the latest tail.
          if (nextBusy) this.#recheck.add(key);
        } else if (nextBusy) {
          this.#recheck.add(key);
        } else {
          this.#recheck.delete(key);
          this.#startRead(topic);
        }
        continue;
      }

      if (busyChanged) {
        this.#ctx.kernel.store.invalidate(topic);
      }

      if (
        !nextBusy &&
        becameIdle &&
        !this.#inFlight.has(key) &&
        (this.#recheck.has(key) || keptStale)
      ) {
        this.#recheck.delete(key);
        this.#failed.delete(key);
        this.#startRead(topic);
      }
    }

    if (this.#signals.size > MAX_KEPT * 4) {
      this.#pruneSignals(convKey);
    }
  }

  #shown(): Topic[] {
    return this.#ctx.kernel.store
      .liveTopics()
      .filter((t) => t.topic === "chatSuggestions");
  }

  #startRead(topic: Topic): void {
    const key = keyOf(topic);
    const token = ++this.#readToken;
    this.#inFlight.set(key, token);
    this.#live.run(topic, this.#read(topic, token));
  }

  #stopRead(topic: Topic): void {
    const key = keyOf(topic);
    this.#inFlight.delete(key);
    this.#live.stop(topic);
  }

  #read(topic: Topic, token: number): Effect.Effect<void> {
    const ctx = this.#ctx;
    const key = keyOf(topic);
    const convKey = conversationKeyOf(topic.group, topic.conversation);
    const startSignal = this.#signals.get(convKey);
    const readTail = startSignal?.tail ?? null;
    const startIdleEpoch = startSignal?.idleEpoch ?? 0;
    const topicMessageId =
      typeof topic.message === "string" && topic.message.length > 0
        ? topic.message
        : null;
    const existingKept = this.#kept.get(key);
    const knownTargetId =
      existingKept !== undefined &&
      existingKept.targetMessageId !== null &&
      existingKept.targetMessageId === topicMessageId
        ? existingKept.targetMessageId
        : null;

    const query = new URLSearchParams({ locale: String(topic.locale) });
    if (topicMessageId !== null) {
      query.set("message_id", topicMessageId);
    }
    if (knownTargetId !== null) {
      query.set("known_target_message_id", knownTargetId);
    }

    return Effect.gen({ self: this }, function* () {
      const account = yield* ctx.session.account().pipe(Effect.option);
      if (Option.isNone(account)) {
        if (this.#inFlight.get(key) === token) this.#inFlight.delete(key);
        return;
      }
      const page = yield* ctx.api
        .request(
          account.value,
          "POST",
          `${route`/v1/comma/groups/${String(topic.group)}/conversations/${String(topic.conversation)}/suggestions`}?${query}`,
          commaChatSuggestionsResponseSchema,
          {}
        )
        .pipe(Effect.result);

      if (this.#inFlight.get(key) !== token) {
        return;
      }
      this.#inFlight.delete(key);

      const currentSignal = this.#signals.get(convKey);
      const currentTail = currentSignal?.tail ?? null;
      const tailStale =
        readTail !== null && currentTail !== null && currentTail !== readTail;

      if (tailStale) {
        // Tail moved while this request was in flight. Preserve a settled target's
        // items under its old `readTail` (kept hidden by `compute`) so we can
        // conditionally revalidate against `currentTail` with zero extra LLM calls.
        if (
          Result.isSuccess(page) &&
          page.success.status !== "failed" &&
          page.success.status !== "deferred" &&
          page.success.status !== "unchanged"
        ) {
          const confirmedTargetId =
            page.success.target_message_id !== undefined
              ? page.success.target_message_id
              : topicMessageId;
          if (confirmedTargetId !== null) {
            this.#kept.delete(key);
            this.#kept.set(key, {
              conversationKey: convKey,
              items: page.success.data.map(({ id, label, prompt }) => ({
                id,
                label,
                prompt,
              })),
              validatedTail: readTail,
              targetMessageId: confirmedTargetId,
            });
            this.#evict();
          }
        }
        this.#failed.delete(key);
        this.#deferredRetryEpoch.delete(key);
        if (currentSignal?.busy) {
          this.#recheck.add(key);
        } else {
          this.#recheck.delete(key);
          this.#startRead(topic);
        }
        return;
      }

      if (Result.isFailure(page) || page.success.status === "failed") {
        this.#recheck.delete(key);
        this.#failed.add(key);
        ctx.kernel.store.invalidate(topic);
        return;
      }

      if (page.success.status === "deferred") {
        this.#failed.delete(key);
        if (
          currentSignal !== undefined &&
          !currentSignal.busy &&
          currentSignal.idleEpoch > startIdleEpoch &&
          this.#deferredRetryEpoch.get(key) !== currentSignal.idleEpoch
        ) {
          this.#deferredRetryEpoch.set(key, currentSignal.idleEpoch);
          this.#recheck.delete(key);
          this.#startRead(topic);
          return;
        }
        this.#recheck.add(key);
        ctx.kernel.store.invalidate(topic);
        return;
      }

      if (page.success.status === "unchanged") {
        const kept = this.#kept.get(key);
        const unchangedTarget = page.success.target_message_id ?? topicMessageId;
        if (
          kept !== undefined &&
          kept.targetMessageId !== null &&
          kept.targetMessageId === unchangedTarget
        ) {
          this.#recheck.delete(key);
          this.#failed.delete(key);
          this.#deferredRetryEpoch.delete(key);
          this.#kept.delete(key);
          this.#kept.set(key, {
            ...kept,
            validatedTail: currentTail,
          });
          this.#evict();
          ctx.kernel.store.invalidate(topic);
          return;
        }
        // Cache entry was evicted while revalidating: fetch once without `known_target_message_id`.
        this.#kept.delete(key);
        this.#recheck.delete(key);
        this.#failed.delete(key);
        this.#startRead(topic);
        return;
      }

      const confirmedTargetId =
        page.success.target_message_id !== undefined
          ? page.success.target_message_id
          : topicMessageId;
      this.#recheck.delete(key);
      this.#failed.delete(key);
      this.#deferredRetryEpoch.delete(key);
      this.#kept.delete(key);
      this.#kept.set(key, {
        conversationKey: convKey,
        items: page.success.data.map(({ id, label, prompt }) => ({
          id,
          label,
          prompt,
        })),
        validatedTail: currentTail,
        targetMessageId: confirmedTargetId,
      });
      this.#evict();
      ctx.kernel.store.invalidate(topic);
    });
  }

  /** Drops the least recently shown beyond 32, never one shown now, and prunes unreferenced signals. */
  #evict(): void {
    const shownTopics = this.#shown();
    const shownKeys = new Set(shownTopics.map(keyOf));
    if (this.#kept.size > MAX_KEPT) {
      for (const key of this.#kept.keys()) {
        if (this.#kept.size <= MAX_KEPT) break;
        if (!shownKeys.has(key)) this.#kept.delete(key);
      }
    }
    this.#pruneSignals();
  }

  #pruneSignals(keepConvKey?: string): void {
    const referenced = new Set<string>();
    if (keepConvKey !== undefined) referenced.add(keepConvKey);
    for (const topic of this.#shown()) {
      referenced.add(conversationKeyOf(topic.group, topic.conversation));
    }
    for (const entry of this.#kept.values()) {
      referenced.add(entry.conversationKey);
    }
    for (const convKey of this.#signals.keys()) {
      if (!referenced.has(convKey)) {
        this.#signals.delete(convKey);
      }
    }
  }
}
