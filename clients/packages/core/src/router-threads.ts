// Shared Router Chat Thread engine (`routerThreads` & `routerThreadMessages` topics + `routerThreads.*` calls):
// consumed identically by Web/Desktop, iOS (Hermes), and Android (Hermes).
//
// Bounds:
// - Bounded LRU cache of at most 16 thread detail transcripts (`MAX_CACHED_THREADS`), never evicting a live topic.
// - Bounded per-thread composer drafts of at most 64 entries (`MAX_THREAD_DRAFTS`).
// - Bounded read-seq dedupe & per-root unread caches of at most 512 entries (`MAX_WATERMARK_ENTRIES`).
// - Neighbor prefetcher bounded to at most 2 concurrent requests (`MAX_PREFETCH`), cancelling stale requests on rapid M/K.
// - Ref-counted background SSE keepalive per active conversation (`scope: "main"`) so Inbox / mobile Threads stay live even when Home is unmounted.
// - Strict isolation by `(workspace, group, conversation)` and full reset on account/session switch.
// - Never issues `/threads*` requests for non-`user_chat` (`agent_task`) conversations.
import {
  chatRetainInputSchema,
  type ChatAssistantDraft,
  type ChatMessage,
  type ChatPendingSend,
  type ChatQuestionPart,
  type ChatRetainInput,
  type ChatRuntimeSnapshot,
  type ChatTarget,
  type ChatThreadSummary,
} from "@comma/chat-contract";
import { CoreError, share, type Topic, type Value } from "@comma/core-kernel";
import { Effect, Fiber, Option, Result } from "effect";
import { z } from "zod";
import type { SalixMessage } from "./comma/api-schemas.ts";
import { CommaApiError } from "./chat/api.ts";
import { coreChatEnv } from "./chat/clock.ts";
import { createChatApi } from "./chat/http.ts";
import type { Chat } from "./chat/index.ts";
import {
  combineMessages,
  normalizeServerMessages,
  normalizeThreadSummary,
  sameThreadSummary,
  type ConversationThreadEvent,
} from "./chat/model/conversationChannel.ts";
import { transcriptMessages } from "./chat/model/taskActivity.ts";
import { createQuestionStates } from "./chat/model/questionStates.ts";
import type {
  RouterThreadMessagesValue,
  RouterThreadStateMutation,
  RouterThreadsValue,
} from "./contract.ts";
import { type Ctx, Live } from "./ctx.ts";
import { draftMarkdown } from "./markdown/stream.ts";

const MAX_CACHED_THREADS = 16;
const MAX_THREAD_DRAFTS = 64;
const MAX_WATERMARK_ENTRIES = 512;
const MAX_PREFETCH = 2;
const DEFAULT_THREADS_LIMIT = 50;
const DEFAULT_THREAD_MESSAGES_LIMIT = 50;

type ThreadListFilter = {
  workspace: string;
  group: string;
  conversation: string;
  unreadOnly: boolean;
  platform: string;
  includeMuted: boolean;
};

type ThreadListEntry = {
  filter: ThreadListFilter;
  convKey: string;
  status: "loading" | "ready" | "error";
  items: ChatThreadSummary[];
  itemsById: Map<string, ChatThreadSummary>;
  hasMore: boolean;
  nextCursor: string | null;
  loadingMore: boolean;
  unreadThreadCount: number;
  threadsReadAllSeq: number;
  threadsIndexed: boolean;
  syncedEpoch: number;
  syncedWhileLive: boolean;
  loadSeq: number;
  error?: string | undefined;
};

type ThreadDetailEntry = {
  target: ChatTarget;
  convKey: string;
  rootMessageId: string;
  status: "loading" | "ready" | "error" | "not-found";
  root: ChatMessage | null;
  summary: ChatThreadSummary | null;
  messages: ChatMessage[];
  pending: ChatPendingSend[];
  qd: ChatMessage[];
  oldestSeq: number | undefined;
  hasOlder: boolean;
  loadingOlder: boolean;
  syncedEpoch: number;
  syncedWhileLive: boolean;
  loadSeq: number;
  retry503?: boolean;
  error?: string | undefined;
  qStates: ReturnType<typeof createQuestionStates>;
  qCache?: [
    ChatMessage | null,
    ChatMessage[],
    ChatPendingSend[],
    ChatMessage[],
    readonly ChatPendingSend[] | undefined,
    ChatMessage | null,
    ChatMessage[],
  ];
};

type FeedRef = {
  target: ChatTarget;
  count: number;
  lease: ChatRetainInput | null;
};

const targetParamsSchema = z.object({
  workspace: z.string().min(1),
  group: z.string().min(1),
  conversation: z.string().min(1),
});

const listParamsSchema = targetParamsSchema.extend({
  unreadOnly: z.boolean().optional(),
  platform: z.string().optional(),
  includeMuted: z.boolean().optional(),
});

const rootParamsSchema = targetParamsSchema.extend({
  rootMessageId: z.string().min(1),
});

const prefetchParamsSchema = targetParamsSchema.extend({
  rootMessageIds: z.array(z.string().min(1)).max(16),
});

const setDraftParamsSchema = rootParamsSchema.extend({
  draft: z.string(),
});

const sendParamsSchema = rootParamsSchema.extend({
  text: z.string().optional(),
  clientRequestId: z.string().min(8).max(128).optional(),
});

const markReadParamsSchema = rootParamsSchema
  .extend({
    readSeq: z.number().int().nonnegative().optional(),
    unread: z.literal(true).optional(),
  })
  .refine((v) => v.unread === true || v.readSeq !== undefined, {
    message: "readSeq or unread is required",
  });

const setMutedParamsSchema = rootParamsSchema.extend({
  muted: z.boolean(),
});

const markAllReadParamsSchema = targetParamsSchema.extend({
  upToSeq: z.number().int().nonnegative().optional(),
});

function parseInput<S extends z.ZodType>(schema: S, raw: unknown): z.output<S> {
  const result = schema.safeParse(raw);
  if (!result.success) {
    throw CoreError.invalid(result.error.issues[0]?.message ?? "invalid parameters");
  }
  return result.data;
}

function convKeyOf(target: {
  workspace: string;
  group: string;
  conversation: string;
}): string {
  return `${target.workspace}\0${target.group}\0${target.conversation}`;
}

function threadKeyOf(
  target: { workspace: string; group: string; conversation: string },
  rootMessageId: string
): string {
  return `${convKeyOf(target)}\0${rootMessageId}`;
}

function listFilterOf(topic: Topic): ThreadListFilter {
  return {
    workspace: String(topic.workspace),
    group: String(topic.group),
    conversation: String(topic.conversation),
    unreadOnly: topic.unreadOnly === "true",
    platform: typeof topic.platform === "string" ? topic.platform : "",
    includeMuted: topic.includeMuted !== "false",
  };
}

function listKeyOf(filter: ThreadListFilter): string {
  return `${convKeyOf(filter)}\0${filter.unreadOnly ? "1" : "0"}\0${filter.platform}\0${filter.includeMuted ? "1" : "0"}`;
}

/** Deterministic codepoint comparison matching PG keyset ordering (`last_reply_at DESC, root_message_id DESC`). */
function sortSummaries(items: ChatThreadSummary[]): ChatThreadSummary[] {
  return items.toSorted(
    (a, b) =>
      b.lastReplyAt - a.lastReplyAt ||
      (a.rootMessageId < b.rootMessageId
        ? 1
        : a.rootMessageId > b.rootMessageId
          ? -1
          : 0)
  );
}

function normalizePlatformSource(platform: string | undefined): string {
  return platform?.trim().toLowerCase() ?? "";
}

function matchesFilter(summary: ChatThreadSummary, filter: ThreadListFilter): boolean {
  if (filter.unreadOnly && !summary.unread) return false;
  if (!filter.includeMuted && summary.muted) return false;
  const normalizedFilter = normalizePlatformSource(filter.platform);
  if (normalizedFilter) {
    const rootPlatform = normalizePlatformSource(summary.rootPlatformSource);
    if (normalizedFilter === "comma") {
      if (rootPlatform !== "" && rootPlatform !== "comma") return false;
    } else if (rootPlatform !== normalizedFilter) {
      return false;
    }
  }
  return true;
}

function mergeSummaryKeepingRoot(
  existing: ChatThreadSummary | null | undefined,
  incoming: ChatThreadSummary
): ChatThreadSummary {
  if (!existing) return incoming;
  const merged: ChatThreadSummary = {
    ...incoming,
    ...(incoming.rootPreview === undefined && existing.rootPreview !== undefined
      ? { rootPreview: existing.rootPreview }
      : {}),
    ...(incoming.rootActorType === undefined && existing.rootActorType !== undefined
      ? { rootActorType: existing.rootActorType }
      : {}),
    ...(!normalizePlatformSource(incoming.rootPlatformSource) &&
    existing.rootPlatformSource !== undefined
      ? { rootPlatformSource: existing.rootPlatformSource }
      : {}),
    ...(incoming.rootCreatedAt === undefined && existing.rootCreatedAt !== undefined
      ? { rootCreatedAt: existing.rootCreatedAt }
      : {}),
  };
  return sameThreadSummary(existing, merged) ? existing : share(existing, merged);
}

function compareBySeq(a: ChatMessage, b: ChatMessage): number {
  const aSeq = a.seq ?? Number.MAX_SAFE_INTEGER;
  const bSeq = b.seq ?? Number.MAX_SAFE_INTEGER;
  if (aSeq !== bSeq) return aSeq - bSeq;
  return (a.createdAt ?? 0) - (b.createdAt ?? 0);
}

const apiErr = (e: unknown) =>
  e instanceof CommaApiError || e instanceof CoreError ? e : undefined;

const isNotFoundError = (e: unknown): boolean => apiErr(e)?.status === 404;

const isIndexing503 = (e: unknown): boolean => {
  const err = apiErr(e);
  return (
    err?.status === 503 &&
    (("code" in err && err.code === "question_state_indexing") ||
      err.message.includes("question_state_indexing"))
  );
};

function mergeQd(
  entry: ThreadDetailEntry,
  answers: SalixMessage[] | undefined,
  conversationId: string,
  replace: boolean
): void {
  if (answers?.length)
    entry.qd = normalizeServerMessages(
      answers,
      replace ? [] : entry.qd,
      "user_chat",
      conversationId
    );
  else if (replace) entry.qd = [];
}

function resolveThreadQuestionStates(
  entry: ThreadDetailEntry,
  mp: readonly ChatPendingSend[] | undefined
): [ChatMessage | null, ChatMessage[]] {
  const c = entry.qCache;
  if (
    c &&
    c[0] === entry.root &&
    c[1] === entry.messages &&
    c[2] === entry.pending &&
    c[3] === entry.qd &&
    c[4] === mp
  ) {
    return [c[5], c[6]];
  }

  let extra: ChatMessage[] | undefined = entry.qd.length > 0 ? entry.qd : undefined;
  if (entry.pending.length > 0 || mp?.length) {
    const matched: ChatPendingSend[] = [...entry.pending];
    if (mp?.length) {
      const ids = new Set(entry.messages.map((m) => m.messageId));
      if (entry.root) ids.add(entry.root.messageId);
      for (const item of mp)
        if (item.questionAnswer && ids.has(item.questionAnswer.questionMessageId))
          matched.push(item);
    }
    if (matched.length > 0) {
      const pm = combineMessages([], matched);
      extra = extra ? [...extra, ...pm] : pm;
    }
  }
  const combined = entry.root ? [entry.root, ...entry.messages] : entry.messages;
  const evaluated = entry.qStates.inTranscript(combined, extra);

  let rr = entry.root;
  let rm = entry.messages;
  if (evaluated !== combined) {
    const keepRoot =
      entry.root !== null && evaluated[0]?.messageId === entry.root.messageId;
    rr = keepRoot ? evaluated[0]! : entry.root;
    rm = keepRoot ? evaluated.slice(1) : evaluated;
  }

  entry.qCache = [entry.root, entry.messages, entry.pending, entry.qd, mp, rr, rm];
  return [rr, rm];
}

function setBounded<K, V>(map: Map<K, V>, key: K, value: V, limit: number): void {
  map.delete(key);
  map.set(key, value);
  if (map.size > limit) {
    const oldest = map.keys().next().value;
    if (oldest !== undefined) map.delete(oldest);
  }
}

export class RouterThreads {
  readonly #ctx: Ctx;
  readonly #chat: Chat;
  readonly #env;
  readonly #listLive: Live;
  readonly #detailLive: Live;
  /** Main channel pending `questionAnswer` sends by conversation key, for thread QuestionCard status. */
  readonly #qPending = new Map<string, readonly ChatPendingSend[]>();
  /** Thread lists by filter key. */
  readonly #lists = new Map<string, ThreadListEntry>();
  /** Bounded LRU cache (max 16) of thread detail transcripts by thread key. */
  readonly #threads = new Map<string, ThreadDetailEntry>();
  /** Bounded LRU map (max 64) of per-thread composer drafts by thread key. */
  readonly #drafts = new Map<string, string>();
  /** Bounded LRU map (max 512) of monotonic confirmed read_seq per thread key. */
  readonly #lastReadSeqSent = new Map<string, number>();
  /** Authoritative unread thread count per conversation key (avoids filtered-list drift). */
  readonly #unreadCountByConv = new Map<string, number>();
  /** Bounded LRU map (max 512) of known per-root unread state for incremental unread count updates. */
  readonly #unreadByRoot = new Map<string, boolean>();
  /** Monotonic snapshot epoch per conversation key for epoch-aware SWR. */
  readonly #convEpoch = new Map<string, number>();
  /** Ref-counted background SSE keepalive leases per conversation key. */
  readonly #feedRefs = new Map<string, FeedRef>();
  /** Active streaming assistant drafts indexed by conversation key. */
  readonly #activeDrafts = new Map<
    string,
    { raw: ChatAssistantDraft; projected: ChatAssistantDraft }
  >();
  /** Active neighbor prefetch fibers indexed by convKey -> (rootMessageId -> fiber). */
  readonly #prefetchFibers = new Map<string, Map<string, Fiber.Fiber<void>>>();
  #accountKey: string | null = null;
  #generation = 0;

  constructor(ctx: Ctx, chat: Chat) {
    this.#ctx = ctx;
    this.#chat = chat;
    this.#env = coreChatEnv(ctx);
    this.#listLive = new Live(ctx.runner);
    this.#detailLive = new Live(ctx.runner);

    ctx.kernel.source("routerThreads", {
      coalesce: false,
      start: (topic) => {
        const filter = listFilterOf(topic);
        const target: ChatTarget = {
          workspaceId: filter.workspace,
          groupId: filter.group,
          conversationId: filter.conversation,
        };
        this.#acquireFeed(target);
        const key = listKeyOf(filter);
        const cKey = convKeyOf(filter);
        const existing = this.#lists.get(key);
        const currentEpoch = this.#convEpoch.get(cKey) ?? 0;
        if (existing?.status === "ready") {
          if (existing.syncedEpoch === currentEpoch && existing.syncedWhileLive) {
            return;
          }
          // Epoch-aware SWR: show cached list immediately, silently revalidate in background.
          this.#listLive.run(topic, this.#loadList(topic, filter, false, true));
          return;
        }
        this.#ensureListEntry(filter);
        this.#listLive.run(topic, this.#loadList(topic, filter, false, false));
      },
      stop: (topic) => {
        const filter = listFilterOf(topic);
        this.#listLive.stop(topic);
        this.#releaseFeed({
          workspaceId: filter.workspace,
          groupId: filter.group,
          conversationId: filter.conversation,
        });
      },
      compute: (topic): Value => ({ ok: this.#listValue(topic) }),
    });

    ctx.kernel.source("routerThreadMessages", {
      coalesce: false,
      evictAfterMs: 0,
      start: (topic) => {
        const target: ChatTarget = {
          workspaceId: String(topic.workspace),
          groupId: String(topic.group),
          conversationId: String(topic.conversation),
        };
        const rootMessageId = String(topic.rootMessageId);
        this.#acquireFeed(target);
        const cKey = convKeyOf({
          workspace: target.workspaceId,
          group: target.groupId,
          conversation: target.conversationId,
        });
        const key = `${cKey}\0${rootMessageId}`;
        const existing = this.#threads.get(key);
        const currentEpoch = this.#convEpoch.get(cKey) ?? 0;
        if (existing) {
          this.#touchThread(key, existing);
          if (existing.status === "ready") {
            if (existing.syncedEpoch === currentEpoch && existing.syncedWhileLive) {
              return;
            }
            // Epoch-aware SWR: show cached thread immediately (0ms), catch up silently in background.
            this.#detailLive.run(topic, this.#catchUpThread(target, rootMessageId));
            return;
          }
        }
        this.#ensureThreadEntry(target, rootMessageId);
        this.#detailLive.run(
          topic,
          this.#loadThread(target, rootMessageId, { replace: false, background: false })
        );
      },
      stop: (topic) => {
        this.#detailLive.stop(topic);
        this.#releaseFeed({
          workspaceId: String(topic.workspace),
          groupId: String(topic.group),
          conversationId: String(topic.conversation),
        });
        this.#evictThreads();
      },
      compute: (topic): Value => ({ ok: this.#detailValue(topic) }),
    });

    this.#registerCalls();

    ctx.session.onChange(() => {
      const key = ctx.session.accountKey();
      if (key === this.#accountKey) return;
      this.#accountKey = key;
      this.#resetForAccountChange();
    });
  }

  /** Looks up a `QuestionCard` part from loaded thread entries so `chatView.answerQuestion` works inside threads. */
  findQuestion(target: ChatTarget, messageId: string): ChatQuestionPart | undefined {
    const cKey = convKeyOf({
      workspace: target.workspaceId,
      group: target.groupId,
      conversation: target.conversationId,
    });
    for (const e of this.#threads.values()) {
      if (e.convKey !== cKey) continue;
      const msg =
        e.root?.messageId === messageId
          ? e.root
          : e.messages.find((m) => m.messageId === messageId);
      const part = msg?.parts?.find((p) => p.kind === "question");
      if (part?.kind === "question") return part;
    }
    return undefined;
  }

  /** Syncs pending `questionAnswer` sends from the main `ConversationChannel` into loaded thread details. */
  observeChatSnapshot(snapshot: ChatRuntimeSnapshot): void {
    const seen = new Set<string>();
    const inv = (cKey: string, aff?: Set<string>) => {
      for (const e of this.#threads.values())
        if (
          e.convKey === cKey &&
          (!aff ||
            (e.root && aff.has(e.root.messageId)) ||
            e.messages.some((m) => aff.has(m.messageId)))
        )
          this.#invalidateThread(e.target, e.rootMessageId);
    };
    for (const s of snapshot.sessions) {
      const cKey = convKeyOf({
        workspace: s.workspaceId,
        group: s.groupId,
        conversation: s.conversationId,
      });
      seen.add(cKey);
      const next = s.state.pending.filter((i) => i.questionAnswer);
      const prev = this.#qPending.get(cKey);
      if (
        (prev?.length ?? 0) === next.length &&
        (!prev ||
          prev.every(
            (p, i) =>
              p.clientRequestId === next[i]!.clientRequestId &&
              p.status === next[i]!.status &&
              p.error === next[i]!.error
          ))
      )
        continue;
      if (next.length) this.#qPending.set(cKey, next);
      else this.#qPending.delete(cKey);
      inv(
        cKey,
        new Set(
          [...(prev ?? []), ...next].map((i) => i.questionAnswer!.questionMessageId)
        )
      );
    }
    for (const cKey of this.#qPending.keys())
      if (!seen.has(cKey)) {
        this.#qPending.delete(cKey);
        inv(cKey);
      }
  }

  /** Receives live SSE message, summary, snapshot, and draft events from `Chat`. */
  observeThreadEvent(input: {
    target: ChatTarget;
    event: ConversationThreadEvent;
  }): void {
    const { target, event } = input;
    const cKey = convKeyOf({
      workspace: target.workspaceId,
      group: target.groupId,
      conversation: target.conversationId,
    });

    if (event.kind === "snapshot") {
      const nextEpoch = (this.#convEpoch.get(cKey) ?? 0) + 1;
      this.#convEpoch.set(cKey, nextEpoch);
      if (event.unreadThreadCount !== undefined) {
        this.#unreadCountByConv.set(cKey, event.unreadThreadCount);
      }
      for (const entry of this.#lists.values()) {
        if (entry.convKey !== cKey) continue;
        let changed = false;
        if (
          event.unreadThreadCount !== undefined &&
          entry.unreadThreadCount !== event.unreadThreadCount
        ) {
          entry.unreadThreadCount = event.unreadThreadCount;
          changed = true;
        }
        if (
          event.threadsIndexed !== undefined &&
          entry.threadsIndexed !== event.threadsIndexed
        ) {
          entry.threadsIndexed = event.threadsIndexed;
          changed = true;
        }
        if (changed) this.#invalidateList(entry.filter);
      }
      // On snapshot / reconnect: silently catch up any currently live list or thread detail.
      for (const topic of this.#ctx.kernel.store.liveTopics()) {
        if (topic.topic === "routerThreads") {
          const filter = listFilterOf(topic);
          if (convKeyOf(filter) !== cKey) continue;
          const entry = this.#lists.get(listKeyOf(filter));
          if (entry?.status === "ready" && entry.syncedEpoch < nextEpoch) {
            this.#listLive.run(topic, this.#loadList(topic, filter, false, true));
          }
        } else if (topic.topic === "routerThreadMessages") {
          const tConv = convKeyOf({
            workspace: String(topic.workspace),
            group: String(topic.group),
            conversation: String(topic.conversation),
          });
          if (tConv !== cKey) continue;
          const rootId = String(topic.rootMessageId);
          const detail = this.#threads.get(`${cKey}\0${rootId}`);
          if (
            detail?.status === "error" &&
            detail.retry503 &&
            event.threadsIndexed === true
          ) {
            this.#detailLive.run(
              topic,
              this.#loadThread(target, rootId, { replace: true, background: false })
            );
          } else if (detail?.status === "ready" && detail.syncedEpoch < nextEpoch) {
            this.#detailLive.run(topic, this.#catchUpThread(target, rootId));
          }
        }
      }
      return;
    }

    if (event.kind === "draft") {
      const prev = this.#activeDrafts.get(cKey)?.raw;
      const prevRoot = prev?.threadRootMessageId;
      const next = event.draft;
      const nextRoot = next?.threadRootMessageId;
      if (next && nextRoot) {
        const projected: ChatAssistantDraft =
          prev &&
          prev.draftId === next.draftId &&
          prev.text === next.text &&
          prev.status === next.status &&
          prev.threadRootMessageId === next.threadRootMessageId
            ? this.#activeDrafts.get(cKey)!.projected
            : {
                ...next,
                markdown: draftMarkdown(
                  next.draftId,
                  next.text,
                  next.status === "completed"
                ) as ChatMessage["markdown"],
              };
        this.#activeDrafts.set(cKey, { raw: next, projected });
      } else {
        this.#activeDrafts.delete(cKey);
      }
      if (prevRoot && prevRoot !== nextRoot) {
        this.#invalidateThread(target, prevRoot);
      }
      if (nextRoot) {
        this.#invalidateThread(target, nextRoot);
      }
      return;
    }

    // event.kind === "message"
    const message = event.message;
    const summary = event.summary;
    const rootId = summary?.rootMessageId ?? message.threadRootMessageId;
    if (!rootId) return;

    const tKey = `${cKey}\0${rootId}`;

    // Incrementally maintain unreadThreadCount when live message flips a root's unread bit,
    // or when a brand-new thread receives its very first unread reply (never inflate off-window replyCount > 1).
    if (summary) {
      const prevUnread = this.#unreadByRoot.get(tKey);
      setBounded(this.#unreadByRoot, tKey, summary.unread, MAX_WATERMARK_ENTRIES);
      const currentCount = this.#unreadCountByConv.get(cKey);
      if (currentCount !== undefined) {
        let nextCount = currentCount;
        if (prevUnread !== undefined) {
          if (!prevUnread && summary.unread) {
            nextCount = currentCount + 1;
          } else if (prevUnread && !summary.unread) {
            nextCount = Math.max(0, currentCount - 1);
          }
        } else if (summary.replyCount === 1 && summary.unread) {
          nextCount = currentCount + 1;
        }
        if (nextCount !== currentCount) {
          this.#unreadCountByConv.set(cKey, nextCount);
          for (const entry of this.#lists.values()) {
            if (entry.convKey !== cKey) continue;
            if (entry.unreadThreadCount !== nextCount) {
              entry.unreadThreadCount = nextCount;
              this.#invalidateList(entry.filter);
            }
          }
        }
      }
    }

    // 1. Incrementally update cached thread detail if present.
    const detail = this.#threads.get(tKey);
    if (detail) {
      let detailChanged = false;
      if (message.messageId === rootId) {
        detail.root = share(detail.root ?? undefined, message);
        detailChanged = true;
      } else {
        const idx = detail.messages.findIndex((m) => m.messageId === message.messageId);
        if (idx >= 0) {
          if (detail.messages[idx] !== message) {
            const next = detail.messages.slice();
            next[idx] = share(detail.messages[idx], message);
            detail.messages = next;
            detailChanged = true;
          }
        } else {
          const last = detail.messages[detail.messages.length - 1];
          detail.messages =
            !last || compareBySeq(last, message) <= 0
              ? [...detail.messages, message]
              : [...detail.messages, message].toSorted(compareBySeq);
          detailChanged = true;
        }
      }
      if (message.clientRequestId && detail.pending.length > 0) {
        const nextPending = detail.pending.filter(
          (p) => p.clientRequestId !== message.clientRequestId
        );
        if (nextPending.length !== detail.pending.length) {
          detail.pending = nextPending;
          detailChanged = true;
        }
      }
      if (summary) {
        const merged = mergeSummaryKeepingRoot(detail.summary, summary);
        if (merged !== detail.summary) {
          detail.summary = merged;
          detailChanged = true;
        }
      }
      if (detailChanged) {
        this.#invalidateThread(target, rootId);
      }
    }

    // 2. O(1) upsert into matching thread lists for this conversation.
    if (summary) {
      for (const entry of this.#lists.values()) {
        if (entry.convKey !== cKey) continue;
        this.#upsertListSummary(entry, summary);
      }
    }
  }

  #acquireFeed(target: ChatTarget): void {
    if (this.#chat.conversationKind(target) === "agent_task") return;
    const cKey = convKeyOf({
      workspace: target.workspaceId,
      group: target.groupId,
      conversation: target.conversationId,
    });
    const existing = this.#feedRefs.get(cKey);
    if (existing) {
      existing.count += 1;
      return;
    }
    const lease = chatRetainInputSchema.parse({
      workspaceId: target.workspaceId,
      groupId: target.groupId,
      conversationId: target.conversationId,
      leaseId: this.#env.uuid(),
      subscriberId: `router-threads/${cKey}`,
      scope: "main",
    });
    const retained = this.#chat.retainThreadFeed(lease);
    this.#feedRefs.set(cKey, { target, count: 1, lease: retained ? lease : null });
  }

  #releaseFeed(target: ChatTarget): void {
    const cKey = convKeyOf({
      workspace: target.workspaceId,
      group: target.groupId,
      conversation: target.conversationId,
    });
    const existing = this.#feedRefs.get(cKey);
    if (!existing) return;
    existing.count -= 1;
    if (existing.count > 0) return;
    this.#feedRefs.delete(cKey);
    if (existing.lease) {
      this.#chat.releaseThreadFeed(existing.lease);
    }
  }

  #assertUserChat(target: ChatTarget): void {
    if (this.#chat.conversationKind(target) === "agent_task") {
      throw CoreError.invalid("Threads are only available on Router Chat.");
    }
  }

  #apiFor(account: import("./account.ts").Account) {
    return createChatApi(this.#ctx, account, this.#env);
  }

  #ensureListEntry(filter: ThreadListFilter): ThreadListEntry {
    const key = listKeyOf(filter);
    let entry = this.#lists.get(key);
    if (!entry) {
      const cKey = convKeyOf(filter);
      entry = {
        filter,
        convKey: cKey,
        status: "loading",
        items: [],
        itemsById: new Map(),
        hasMore: false,
        nextCursor: null,
        loadingMore: false,
        unreadThreadCount: this.#unreadCountByConv.get(cKey) ?? 0,
        threadsReadAllSeq: 0,
        threadsIndexed: true,
        syncedEpoch: -1,
        syncedWhileLive: false,
        loadSeq: 0,
      };
      this.#lists.set(key, entry);
    }
    return entry;
  }

  #ensureThreadEntry(target: ChatTarget, rootMessageId: string): ThreadDetailEntry {
    const cKey = convKeyOf({
      workspace: target.workspaceId,
      group: target.groupId,
      conversation: target.conversationId,
    });
    const key = `${cKey}\0${rootMessageId}`;
    let entry = this.#threads.get(key);
    if (!entry) {
      entry = {
        target,
        convKey: cKey,
        rootMessageId,
        status: "loading",
        root: null,
        summary: null,
        messages: [],
        pending: [],
        qd: [],
        oldestSeq: undefined,
        hasOlder: false,
        loadingOlder: false,
        syncedEpoch: -1,
        syncedWhileLive: false,
        loadSeq: 0,
        qStates: createQuestionStates(),
      };
      this.#threads.set(key, entry);
      this.#evictThreads();
    } else {
      this.#touchThread(key, entry);
    }
    return entry;
  }

  #touchThread(key: string, entry: ThreadDetailEntry): void {
    this.#threads.delete(key);
    this.#threads.set(key, entry);
  }

  #evictThreads(): void {
    if (this.#threads.size <= MAX_CACHED_THREADS) return;
    const liveKeys = new Set<string>();
    for (const topic of this.#ctx.kernel.store.liveTopics()) {
      if (topic.topic !== "routerThreadMessages") continue;
      liveKeys.add(
        threadKeyOf(
          {
            workspace: String(topic.workspace),
            group: String(topic.group),
            conversation: String(topic.conversation),
          },
          String(topic.rootMessageId)
        )
      );
    }
    for (const key of this.#threads.keys()) {
      if (this.#threads.size <= MAX_CACHED_THREADS) return;
      if (!liveKeys.has(key)) {
        this.#threads.delete(key);
      }
    }
  }

  #isThreadLive(target: ChatTarget, rootMessageId: string): boolean {
    const targetKey = threadKeyOf(
      {
        workspace: target.workspaceId,
        group: target.groupId,
        conversation: target.conversationId,
      },
      rootMessageId
    );
    for (const topic of this.#ctx.kernel.store.liveTopics()) {
      if (topic.topic !== "routerThreadMessages") continue;
      const key = threadKeyOf(
        {
          workspace: String(topic.workspace),
          group: String(topic.group),
          conversation: String(topic.conversation),
        },
        String(topic.rootMessageId)
      );
      if (key === targetKey) return true;
    }
    return false;
  }

  #listTopic(filter: ThreadListFilter): Topic {
    return {
      topic: "routerThreads",
      workspace: filter.workspace,
      group: filter.group,
      conversation: filter.conversation,
      unreadOnly: filter.unreadOnly ? "true" : "",
      platform: filter.platform,
      includeMuted: filter.includeMuted ? "" : "false",
    };
  }

  #invalidateList(filter: ThreadListFilter): void {
    const targetKey = listKeyOf(filter);
    for (const topic of this.#ctx.kernel.store.liveTopics()) {
      if (topic.topic !== "routerThreads") continue;
      if (listKeyOf(listFilterOf(topic)) === targetKey) {
        this.#ctx.kernel.store.invalidate(topic);
      }
    }
  }

  #invalidateThread(target: ChatTarget, rootMessageId: string): void {
    this.#ctx.kernel.store.invalidate({
      topic: "routerThreadMessages",
      workspace: target.workspaceId,
      group: target.groupId,
      conversation: target.conversationId,
      rootMessageId,
    });
  }

  #listValue(topic: Topic): RouterThreadsValue {
    const filter = listFilterOf(topic);
    const entry = this.#lists.get(listKeyOf(filter));
    if (!entry) {
      return {
        status: "loading",
        items: [],
        hasMore: false,
        nextCursor: null,
        loadingMore: false,
        unreadThreadCount: this.#unreadCountByConv.get(convKeyOf(filter)) ?? 0,
        threadsReadAllSeq: 0,
        threadsIndexed: true,
      };
    }
    return {
      status: entry.status,
      items: entry.items,
      hasMore: entry.hasMore,
      nextCursor: entry.nextCursor,
      loadingMore: entry.loadingMore,
      unreadThreadCount: entry.unreadThreadCount,
      threadsReadAllSeq: entry.threadsReadAllSeq,
      threadsIndexed: entry.threadsIndexed,
      ...(entry.error ? { error: entry.error } : {}),
    };
  }

  #detailValue(topic: Topic): RouterThreadMessagesValue {
    const target: ChatTarget = {
      workspaceId: String(topic.workspace),
      groupId: String(topic.group),
      conversationId: String(topic.conversation),
    };
    const rootMessageId = String(topic.rootMessageId);
    const cKey = convKeyOf({
      workspace: target.workspaceId,
      group: target.groupId,
      conversation: target.conversationId,
    });
    const tKey = `${cKey}\0${rootMessageId}`;
    const entry = this.#threads.get(tKey);
    const draft = this.#drafts.get(tKey) ?? "";
    const activeDraft = this.#activeDrafts.get(cKey)?.projected;
    const matchingDraft =
      activeDraft?.threadRootMessageId === rootMessageId ? activeDraft : undefined;
    if (!entry) {
      return {
        status: "loading",
        root: null,
        summary: null,
        messages: [],
        pending: [],
        ...(matchingDraft ? { assistantDraft: matchingDraft } : {}),
        hasOlder: false,
        loadingOlder: false,
        draft,
      };
    }
    const [root, messages] = resolveThreadQuestionStates(
      entry,
      this.#qPending.get(cKey)
    );
    return {
      status: entry.status,
      root,
      summary: entry.summary,
      messages,
      pending: entry.pending,
      ...(matchingDraft ? { assistantDraft: matchingDraft } : {}),
      hasOlder: entry.hasOlder,
      loadingOlder: entry.loadingOlder,
      draft,
      ...(entry.error ? { error: entry.error } : {}),
    };
  }

  #upsertListSummary(entry: ThreadListEntry, incoming: ChatThreadSummary): void {
    const existing = entry.itemsById.get(incoming.rootMessageId);
    const merged = mergeSummaryKeepingRoot(existing, incoming);
    const include = matchesFilter(merged, entry.filter);
    if (!include) {
      if (!existing) return;
      entry.itemsById.delete(incoming.rootMessageId);
      entry.items = entry.items.filter(
        (i) => i.rootMessageId !== incoming.rootMessageId
      );
      this.#invalidateList(entry.filter);
      return;
    }
    if (existing === merged) return;
    entry.itemsById.set(merged.rootMessageId, merged);
    const next = existing
      ? entry.items.map((item) =>
          item.rootMessageId === merged.rootMessageId ? merged : item
        )
      : [...entry.items, merged];
    entry.items = sortSummaries(next);
    this.#invalidateList(entry.filter);
  }

  #loadList(
    _topic: Topic | null,
    filter: ThreadListFilter,
    append: boolean,
    background = false
  ): Effect.Effect<void> {
    const ctx = this.#ctx;
    const generation = this.#generation;
    const entry = this.#ensureListEntry(filter);
    const target: ChatTarget = {
      workspaceId: filter.workspace,
      groupId: filter.group,
      conversationId: filter.conversation,
    };
    const cKey = entry.convKey;
    return Effect.gen({ self: this }, function* () {
      if (this.#chat.conversationKind(target) === "agent_task") {
        entry.status = "ready";
        entry.items = [];
        entry.itemsById.clear();
        entry.hasMore = false;
        entry.nextCursor = null;
        entry.loadingMore = false;
        this.#invalidateList(filter);
        return;
      }
      const account = yield* ctx.session.account().pipe(Effect.option);
      if (Option.isNone(account) || generation !== this.#generation) return;
      const cursor = append ? (entry.nextCursor ?? undefined) : undefined;
      if (append) {
        if (!entry.hasMore || !cursor || entry.loadingMore) return;
        entry.loadingMore = true;
        this.#invalidateList(filter);
      }
      const reqSeq = ++entry.loadSeq;
      const startEpoch = this.#convEpoch.get(cKey) ?? 0;
      const api = this.#apiFor(account.value);
      const normalizedPlatform = normalizePlatformSource(filter.platform);
      const answer = yield* api.listThreads!(
        { groupId: filter.group, conversationId: filter.conversation },
        {
          limit: DEFAULT_THREADS_LIMIT,
          ...(cursor ? { cursor } : {}),
          ...(filter.unreadOnly ? { unreadOnly: true } : {}),
          ...(normalizedPlatform ? { platform: normalizedPlatform } : {}),
          includeMuted: filter.includeMuted,
        }
      ).pipe(Effect.result);
      if (generation !== this.#generation || entry.loadSeq !== reqSeq) return;
      entry.loadingMore = false;
      if (Result.isFailure(answer)) {
        entry.status = background || entry.items.length > 0 ? "ready" : "error";
        entry.error = answer.failure.message;
        this.#invalidateList(filter);
        return;
      }
      const page = answer.success;
      const normalized = page.data.map((raw) => {
        const item = normalizeThreadSummary(
          raw,
          entry.itemsById.get(raw.root_message_id)
        );
        setBounded(
          this.#unreadByRoot,
          `${cKey}\0${item.rootMessageId}`,
          item.unread,
          MAX_WATERMARK_ENTRIES
        );
        return item;
      });
      if (!append) {
        entry.itemsById.clear();
        for (const item of normalized) entry.itemsById.set(item.rootMessageId, item);
        entry.items = sortSummaries(normalized);
      } else {
        const merged = entry.items.slice();
        for (const item of normalized) {
          const prev = entry.itemsById.get(item.rootMessageId);
          entry.itemsById.set(item.rootMessageId, item);
          if (prev) {
            const idx = merged.findIndex((m) => m.rootMessageId === item.rootMessageId);
            if (idx >= 0) merged[idx] = item;
          } else {
            merged.push(item);
          }
        }
        entry.items = sortSummaries(merged);
      }
      entry.hasMore = page.has_more;
      entry.nextCursor = page.next_cursor ?? null;
      entry.unreadThreadCount = page.unread_thread_count;
      this.#unreadCountByConv.set(cKey, page.unread_thread_count);
      entry.threadsReadAllSeq = page.threads_read_all_seq;
      entry.threadsIndexed = page.threads_indexed ?? true;
      entry.syncedEpoch = startEpoch;
      entry.syncedWhileLive = this.#chat.isLive(target);
      entry.status = "ready";
      entry.error = undefined;
      this.#invalidateList(filter);
    });
  }

  #loadThread(
    target: ChatTarget,
    rootMessageId: string,
    opts: { replace: boolean; background: boolean }
  ): Effect.Effect<void> {
    const ctx = this.#ctx;
    const generation = this.#generation;
    const entry = this.#ensureThreadEntry(target, rootMessageId);
    const reqSeq = ++entry.loadSeq;
    const cKey = entry.convKey;
    return Effect.gen({ self: this }, function* () {
      if (this.#chat.conversationKind(target) === "agent_task") {
        entry.status = "not-found";
        this.#invalidateThread(target, rootMessageId);
        return;
      }
      const account = yield* ctx.session.account().pipe(Effect.option);
      if (Option.isNone(account) || generation !== this.#generation) return;
      const startEpoch = this.#convEpoch.get(cKey) ?? 0;
      const api = this.#apiFor(account.value);
      const answer = yield* api.listThreadMessages!(
        { groupId: target.groupId, conversationId: target.conversationId },
        rootMessageId,
        { limit: DEFAULT_THREAD_MESSAGES_LIMIT }
      ).pipe(Effect.result);
      if (generation !== this.#generation || entry.loadSeq !== reqSeq) return;
      if (Result.isFailure(answer)) {
        entry.retry503 = isIndexing503(answer.failure);
        if (isNotFoundError(answer.failure)) {
          entry.status = "not-found";
        } else {
          entry.status = opts.background || entry.root ? "ready" : "error";
        }
        entry.error = answer.failure.message;
        this.#invalidateThread(target, rootMessageId);
        return;
      }
      entry.retry503 = false;
      const page = answer.success;
      const normalizedRoot =
        transcriptMessages(
          normalizeServerMessages(
            [page.root],
            entry.root ? [entry.root] : [],
            "user_chat",
            target.conversationId
          )
        )[0] ?? null;
      const normalizedReplies = transcriptMessages(
        normalizeServerMessages(
          page.data.filter((m) => m.message_id !== page.root.message_id),
          opts.replace ? [] : entry.messages,
          "user_chat",
          target.conversationId
        )
      );
      entry.root = normalizedRoot;
      entry.messages = normalizedReplies;
      mergeQd(entry, page.question_answers, target.conversationId, opts.replace);
      entry.summary = page.thread_summary
        ? normalizeThreadSummary(page.thread_summary, entry.summary ?? undefined)
        : entry.summary;
      if (entry.summary) {
        setBounded(
          this.#unreadByRoot,
          `${cKey}\0${rootMessageId}`,
          entry.summary.unread,
          MAX_WATERMARK_ENTRIES
        );
      }
      entry.hasOlder = page.has_older;
      entry.oldestSeq =
        page.covered?.first ?? normalizedReplies[0]?.seq ?? normalizedRoot?.seq;
      if (entry.pending.length > 0) {
        const seen = new Set(
          normalizedReplies
            .map((m) => m.clientRequestId)
            .filter((id): id is string => Boolean(id))
        );
        entry.pending = entry.pending.filter((p) => !seen.has(p.clientRequestId));
      }
      entry.syncedEpoch = startEpoch;
      entry.syncedWhileLive = this.#chat.isLive(target);
      entry.status = "ready";
      entry.error = undefined;
      this.#invalidateThread(target, rootMessageId);
    });
  }

  /**
   * Incremental catch-up for a cached thread after reconnect or epoch drift:
   * fetches `after: lastCommittedSeq` without overwriting `oldestSeq`/`hasOlder`.
   * If `page.has_newer` indicates >50 missed replies, falls back to a full replace load
   * so there is never a silent gap in the middle of the thread.
   */
  #catchUpThread(target: ChatTarget, rootMessageId: string): Effect.Effect<void> {
    const ctx = this.#ctx;
    const generation = this.#generation;
    const cKey = convKeyOf({
      workspace: target.workspaceId,
      group: target.groupId,
      conversation: target.conversationId,
    });
    const entry = this.#threads.get(`${cKey}\0${rootMessageId}`);
    if (!entry) {
      return this.#loadThread(target, rootMessageId, {
        replace: false,
        background: true,
      });
    }
    const lastCommittedSeq =
      entry.messages[entry.messages.length - 1]?.seq ?? entry.root?.seq;
    if (lastCommittedSeq === undefined) {
      return this.#loadThread(target, rootMessageId, {
        replace: true,
        background: true,
      });
    }
    const reqSeq = ++entry.loadSeq;
    return Effect.gen({ self: this }, function* () {
      if (this.#chat.conversationKind(target) === "agent_task") return;
      const account = yield* ctx.session.account().pipe(Effect.option);
      if (Option.isNone(account) || generation !== this.#generation) return;
      const startEpoch = this.#convEpoch.get(cKey) ?? 0;
      const api = this.#apiFor(account.value);
      const answer = yield* api.listThreadMessages!(
        { groupId: target.groupId, conversationId: target.conversationId },
        rootMessageId,
        { after: lastCommittedSeq, limit: DEFAULT_THREAD_MESSAGES_LIMIT }
      ).pipe(Effect.result);
      if (generation !== this.#generation || entry.loadSeq !== reqSeq) return;
      if (Result.isFailure(answer)) {
        if (isNotFoundError(answer.failure)) {
          entry.status = "not-found";
        }
        entry.error = answer.failure.message;
        this.#invalidateThread(target, rootMessageId);
        return;
      }
      const page = answer.success;
      if (page.has_newer) {
        // More than 50 new replies arrived while disconnected: replace cleanly to avoid a middle gap.
        yield* this.#loadThread(target, rootMessageId, {
          replace: true,
          background: true,
        });
        return;
      }
      const normalizedReplies = transcriptMessages(
        normalizeServerMessages(
          page.data.filter((m) => m.message_id !== page.root.message_id),
          entry.messages,
          "user_chat",
          target.conversationId
        )
      );
      entry.messages = normalizedReplies;
      mergeQd(entry, page.question_answers, target.conversationId, false);
      if (page.thread_summary) {
        entry.summary = normalizeThreadSummary(
          page.thread_summary,
          entry.summary ?? undefined
        );
        setBounded(
          this.#unreadByRoot,
          `${cKey}\0${rootMessageId}`,
          entry.summary.unread,
          MAX_WATERMARK_ENTRIES
        );
      }
      if (entry.pending.length > 0) {
        const seen = new Set(
          normalizedReplies
            .map((m) => m.clientRequestId)
            .filter((id): id is string => Boolean(id))
        );
        entry.pending = entry.pending.filter((p) => !seen.has(p.clientRequestId));
      }
      entry.syncedEpoch = startEpoch;
      entry.syncedWhileLive = this.#chat.isLive(target);
      entry.status = "ready";
      entry.error = undefined;
      this.#invalidateThread(target, rootMessageId);
    });
  }

  #loadOlderThread(target: ChatTarget, rootMessageId: string): Effect.Effect<void> {
    const ctx = this.#ctx;
    const generation = this.#generation;
    const key = threadKeyOf(
      {
        workspace: target.workspaceId,
        group: target.groupId,
        conversation: target.conversationId,
      },
      rootMessageId
    );
    const entry = this.#threads.get(key);
    if (
      !entry ||
      entry.loadingOlder ||
      !entry.hasOlder ||
      entry.oldestSeq === undefined
    ) {
      return Effect.void;
    }
    const before = entry.oldestSeq;
    entry.loadingOlder = true;
    this.#invalidateThread(target, rootMessageId);
    return Effect.gen({ self: this }, function* () {
      const account = yield* ctx.session.account().pipe(Effect.option);
      if (Option.isNone(account) || generation !== this.#generation) {
        entry.loadingOlder = false;
        return;
      }
      const api = this.#apiFor(account.value);
      const answer = yield* api.listThreadMessages!(
        { groupId: target.groupId, conversationId: target.conversationId },
        rootMessageId,
        { before, limit: DEFAULT_THREAD_MESSAGES_LIMIT }
      ).pipe(Effect.result);
      if (generation !== this.#generation) return;
      entry.loadingOlder = false;
      if (Result.isFailure(answer)) {
        entry.error = answer.failure.message;
        this.#invalidateThread(target, rootMessageId);
        return;
      }
      const page = answer.success;
      const replies = transcriptMessages(
        normalizeServerMessages(
          page.data.filter((m) => m.message_id !== page.root.message_id),
          entry.messages,
          "user_chat",
          target.conversationId
        )
      );
      entry.messages = replies;
      mergeQd(entry, page.question_answers, target.conversationId, false);
      entry.hasOlder = page.has_older;
      const nextOldest = page.covered?.first ?? replies[0]?.seq;
      if (nextOldest !== undefined && nextOldest < before) {
        entry.oldestSeq = nextOldest;
      } else {
        entry.hasOlder = false;
      }
      entry.error = undefined;
      this.#invalidateThread(target, rootMessageId);
    }).pipe(
      Effect.onInterrupt(() =>
        Effect.sync(() => {
          entry.loadingOlder = false;
        })
      )
    );
  }

  #cancelPrefetches(convKey: string, keep?: ReadonlySet<string>): void {
    const active = this.#prefetchFibers.get(convKey);
    if (!active) return;
    for (const [rootId, fiber] of Array.from(active.entries())) {
      if (keep?.has(rootId)) continue;
      active.delete(rootId);
      this.#ctx.runner.fork(Fiber.interrupt(fiber));
    }
    if (active.size === 0) this.#prefetchFibers.delete(convKey);
  }

  #applyStateMutation(
    target: ChatTarget,
    rootMessageId: string,
    mutation: RouterThreadStateMutation
  ): void {
    const cKey = convKeyOf({
      workspace: target.workspaceId,
      group: target.groupId,
      conversation: target.conversationId,
    });
    const tKey = `${cKey}\0${rootMessageId}`;
    this.#unreadCountByConv.set(cKey, mutation.unreadThreadCount);
    setBounded(this.#unreadByRoot, tKey, mutation.unread, MAX_WATERMARK_ENTRIES);
    const patch = {
      readSeq: mutation.readSeq,
      unread: mutation.unread,
      muted: mutation.muted,
    };

    const detail = this.#threads.get(tKey);
    if (detail?.summary) {
      const nextSummary = share(detail.summary, { ...detail.summary, ...patch });
      if (nextSummary !== detail.summary) {
        detail.summary = nextSummary;
        this.#invalidateThread(target, rootMessageId);
      }
    }

    let knownSummary: ChatThreadSummary | undefined = detail?.summary ?? undefined;
    if (!knownSummary) {
      for (const entry of this.#lists.values()) {
        if (entry.convKey !== cKey) continue;
        const found = entry.itemsById.get(rootMessageId);
        if (found) {
          knownSummary = share(found, { ...found, ...patch });
          break;
        }
      }
    }

    for (const entry of this.#lists.values()) {
      if (entry.convKey !== cKey) continue;
      let changed = false;
      if (entry.unreadThreadCount !== mutation.unreadThreadCount) {
        entry.unreadThreadCount = mutation.unreadThreadCount;
        changed = true;
      }
      const existing = entry.itemsById.get(rootMessageId);
      if (existing) {
        const updated = share(existing, { ...existing, ...patch });
        if (!matchesFilter(updated, entry.filter)) {
          entry.itemsById.delete(rootMessageId);
          entry.items = entry.items.filter((i) => i.rootMessageId !== rootMessageId);
          changed = true;
        } else if (updated !== existing) {
          entry.itemsById.set(rootMessageId, updated);
          entry.items = entry.items.map((i) =>
            i.rootMessageId === rootMessageId ? updated : i
          );
          changed = true;
        }
      } else if (
        knownSummary &&
        entry.status === "ready" &&
        matchesFilter(knownSummary, entry.filter)
      ) {
        const tail = entry.items.at(-1);
        const withinPage =
          !entry.hasMore ||
          !tail ||
          knownSummary.lastReplyAt > tail.lastReplyAt ||
          (knownSummary.lastReplyAt === tail.lastReplyAt &&
            knownSummary.rootMessageId >= tail.rootMessageId);
        if (withinPage) {
          entry.itemsById.set(rootMessageId, knownSummary);
          entry.items = sortSummaries([...entry.items, knownSummary]);
          changed = true;
        }
      }
      if (changed) this.#invalidateList(entry.filter);
    }

    this.#chat.applyThreadSummaryPatch(
      target,
      rootMessageId,
      patch,
      mutation.unreadThreadCount
    );
  }

  #resetForAccountChange(): void {
    this.#generation += 1;
    for (const convKey of Array.from(this.#prefetchFibers.keys())) {
      this.#cancelPrefetches(convKey);
    }
    for (const feed of this.#feedRefs.values()) {
      if (feed.lease) this.#chat.releaseThreadFeed(feed.lease);
    }
    this.#feedRefs.clear();
    this.#lists.clear();
    this.#threads.clear();
    this.#qPending.clear();
    this.#drafts.clear();
    this.#lastReadSeqSent.clear();
    this.#unreadCountByConv.clear();
    this.#unreadByRoot.clear();
    this.#convEpoch.clear();
    this.#activeDrafts.clear();
    for (const topic of this.#ctx.kernel.store.liveTopics()) {
      if (topic.topic === "routerThreads") {
        this.#listLive.stop(topic);
        const filter = listFilterOf(topic);
        this.#acquireFeed({
          workspaceId: filter.workspace,
          groupId: filter.group,
          conversationId: filter.conversation,
        });
        this.#ensureListEntry(filter);
        this.#ctx.kernel.store.invalidate(topic);
        this.#listLive.run(topic, this.#loadList(topic, filter, false, false));
      } else if (topic.topic === "routerThreadMessages") {
        this.#detailLive.stop(topic);
        const target: ChatTarget = {
          workspaceId: String(topic.workspace),
          groupId: String(topic.group),
          conversationId: String(topic.conversation),
        };
        const rootMessageId = String(topic.rootMessageId);
        this.#acquireFeed(target);
        this.#ensureThreadEntry(target, rootMessageId);
        this.#ctx.kernel.store.invalidate(topic);
        this.#detailLive.run(
          topic,
          this.#loadThread(target, rootMessageId, { replace: false, background: false })
        );
      }
    }
  }

  #registerCalls(): void {
    const ctx = this.#ctx;
    ctx.kernel.calls({
      "routerThreads.refresh": {
        run: (raw) => {
          const p = parseInput(listParamsSchema, raw);
          const filter: ThreadListFilter = {
            workspace: p.workspace,
            group: p.group,
            conversation: p.conversation,
            unreadOnly: p.unreadOnly === true,
            platform: p.platform ?? "",
            includeMuted: p.includeMuted !== false,
          };
          this.#assertUserChat({
            workspaceId: p.workspace,
            groupId: p.group,
            conversationId: p.conversation,
          });
          return this.#loadList(this.#listTopic(filter), filter, false, false).pipe(
            Effect.as(null)
          );
        },
      },
      "routerThreads.loadMore": {
        run: (raw) => {
          const p = parseInput(listParamsSchema, raw);
          const filter: ThreadListFilter = {
            workspace: p.workspace,
            group: p.group,
            conversation: p.conversation,
            unreadOnly: p.unreadOnly === true,
            platform: p.platform ?? "",
            includeMuted: p.includeMuted !== false,
          };
          this.#assertUserChat({
            workspaceId: p.workspace,
            groupId: p.group,
            conversationId: p.conversation,
          });
          return this.#loadList(this.#listTopic(filter), filter, true, false).pipe(
            Effect.as(null)
          );
        },
      },
      "routerThreads.loadOlder": {
        run: (raw) => {
          const p = parseInput(rootParamsSchema, raw);
          const target: ChatTarget = {
            workspaceId: p.workspace,
            groupId: p.group,
            conversationId: p.conversation,
          };
          this.#assertUserChat(target);
          return this.#loadOlderThread(target, p.rootMessageId).pipe(Effect.as(null));
        },
      },
      "routerThreads.prefetch": {
        run: (raw) => {
          const p = parseInput(prefetchParamsSchema, raw);
          const target: ChatTarget = {
            workspaceId: p.workspace,
            groupId: p.group,
            conversationId: p.conversation,
          };
          if (this.#chat.conversationKind(target) === "agent_task") {
            return Effect.succeed(null);
          }
          const cKey = convKeyOf(p);
          const bounded: string[] = [];
          const wanted = new Set<string>();
          for (const id of p.rootMessageIds) {
            if (wanted.has(id)) continue;
            wanted.add(id);
            bounded.push(id);
            if (bounded.length >= MAX_PREFETCH) break;
          }
          this.#cancelPrefetches(cKey, wanted);

          let active = this.#prefetchFibers.get(cKey);
          const currentEpoch = this.#convEpoch.get(cKey) ?? 0;
          for (const rootMessageId of bounded) {
            const tKey = `${cKey}\0${rootMessageId}`;
            const cached = this.#threads.get(tKey);
            if (
              cached?.status === "ready" &&
              cached.syncedEpoch === currentEpoch &&
              cached.syncedWhileLive
            ) {
              this.#touchThread(tKey, cached);
              continue;
            }
            if (active?.has(rootMessageId)) continue;
            if (!active) {
              active = new Map();
              this.#prefetchFibers.set(cKey, active);
            }
            const fiber = ctx.runner.fork(
              this.#loadThread(target, rootMessageId, {
                replace: false,
                background: true,
              }).pipe(
                Effect.onInterrupt(() =>
                  Effect.sync(() => {
                    // Clean up empty loading shell so cancelled prefetches never occupy LRU slots.
                    const shell = this.#threads.get(tKey);
                    if (
                      shell &&
                      shell.status === "loading" &&
                      !shell.root &&
                      shell.messages.length === 0 &&
                      shell.pending.length === 0 &&
                      !this.#isThreadLive(target, rootMessageId)
                    ) {
                      this.#threads.delete(tKey);
                    }
                  })
                ),
                Effect.ensuring(
                  Effect.sync(() => {
                    const current = this.#prefetchFibers.get(cKey);
                    if (current?.get(rootMessageId) === fiber) {
                      current.delete(rootMessageId);
                      if (current.size === 0) this.#prefetchFibers.delete(cKey);
                    }
                  })
                )
              )
            );
            active.set(rootMessageId, fiber);
          }
          return Effect.succeed(null);
        },
      },
      "routerThreads.setDraft": {
        run: (raw) => {
          const p = parseInput(setDraftParamsSchema, raw);
          const target: ChatTarget = {
            workspaceId: p.workspace,
            groupId: p.group,
            conversationId: p.conversation,
          };
          const tKey = threadKeyOf(p, p.rootMessageId);
          if (p.draft === "") {
            if (!this.#drafts.has(tKey)) return Effect.succeed(null);
            this.#drafts.delete(tKey);
          } else {
            if (this.#drafts.get(tKey) === p.draft) return Effect.succeed(null);
            setBounded(this.#drafts, tKey, p.draft, MAX_THREAD_DRAFTS);
          }
          this.#invalidateThread(target, p.rootMessageId);
          return Effect.succeed(null);
        },
      },
      "routerThreads.send": {
        run: (raw) => {
          const p = parseInput(sendParamsSchema, raw);
          const target: ChatTarget = {
            workspaceId: p.workspace,
            groupId: p.group,
            conversationId: p.conversation,
          };
          this.#assertUserChat(target);
          const tKey = threadKeyOf(p, p.rootMessageId);
          const text = (p.text ?? this.#drafts.get(tKey) ?? "").trim();
          if (!text) {
            throw CoreError.invalid("Message text is required.");
          }
          const clientRequestId = p.clientRequestId ?? this.#env.uuid();
          const entry = this.#ensureThreadEntry(target, p.rootMessageId);
          const latestCommitted = entry.messages[entry.messages.length - 1];
          const replyToMessageId = latestCommitted?.messageId ?? p.rootMessageId;

          // Clear thread draft and append optimistic pending reply.
          this.#drafts.delete(tKey);
          const optimistic: ChatPendingSend = {
            clientRequestId,
            createdAt: ctx.now(),
            replyToMessageId,
            status: "sending",
            text,
          };
          entry.pending = [...entry.pending, optimistic];
          const prevSummary = entry.summary;
          let optimisticSummary: ChatThreadSummary | null = null;
          if (prevSummary) {
            optimisticSummary = {
              ...prevSummary,
              replyCount: prevSummary.replyCount + 1,
              lastReplyAt: ctx.now(),
              lastReplyPreview: text.slice(0, 200),
              lastReplyActorType: "user",
            };
            entry.summary = optimisticSummary;
            for (const list of this.#lists.values()) {
              if (list.convKey === entry.convKey) {
                this.#upsertListSummary(list, optimisticSummary);
              }
            }
          }
          this.#invalidateThread(target, p.rootMessageId);

          const generation = this.#generation;
          return ctx.session.account().pipe(
            Effect.flatMap((account) =>
              this.#chat.sendRequest(
                account,
                target,
                text,
                clientRequestId,
                undefined,
                { replyToMessageId }
              )
            ),
            Effect.tap(() =>
              Effect.sync(() => {
                if (generation !== this.#generation) return;
                // Keep `entry.pending` until SSE `event: message` echoes the committed row;
                // when no SSE stream is live, trigger an incremental catch-up so pending settles cleanly.
                if (!this.#chat.isLive(target)) {
                  this.#ctx.runner.fork(this.#catchUpThread(target, p.rootMessageId));
                }
              })
            ),
            Effect.tapError(() =>
              Effect.sync(() => {
                if (generation !== this.#generation) return;
                const current = this.#threads.get(tKey);
                if (!current) return;
                current.pending = current.pending.filter(
                  (item) => item.clientRequestId !== clientRequestId
                );
                // Roll back optimistic summary increment if no newer server summary superseded it.
                if (optimisticSummary && current.summary === optimisticSummary) {
                  current.summary = prevSummary;
                  if (prevSummary) {
                    for (const list of this.#lists.values()) {
                      if (list.convKey === current.convKey) {
                        this.#upsertListSummary(list, prevSummary);
                      }
                    }
                  }
                }
                this.#invalidateThread(target, p.rootMessageId);
              })
            ),
            Effect.map((messageId) => ({ messageId }))
          );
        },
      },
      "routerThreads.markRead": {
        run: (raw) => {
          const p = parseInput(markReadParamsSchema, raw);
          const target: ChatTarget = {
            workspaceId: p.workspace,
            groupId: p.group,
            conversationId: p.conversation,
          };
          this.#assertUserChat(target);
          const cKey = convKeyOf(p);
          const tKey = `${cKey}\0${p.rootMessageId}`;
          const detail = this.#threads.get(tKey);

          // Check unread state across both detail and cached lists / unread map.
          const knownUnread = this.#isKnownUnread(cKey, p.rootMessageId, detail);

          // Monotonic dedupe for markRead(readSeq): skip duplicate/stale watermarks only after prior success.
          if (p.unread !== true && p.readSeq !== undefined) {
            const lastSent = this.#lastReadSeqSent.get(tKey);
            if (
              lastSent !== undefined &&
              p.readSeq <= lastSent &&
              knownUnread === false
            ) {
              return Effect.succeed({
                rootMessageId: p.rootMessageId,
                readSeq: Math.max(detail?.summary?.readSeq ?? lastSent, p.readSeq),
                unread: false,
                muted: detail?.summary?.muted ?? false,
                unreadThreadCount: this.#unreadCountFor(cKey),
              } satisfies RouterThreadStateMutation);
            }
          }

          const generation = this.#generation;
          return ctx.session.account().pipe(
            Effect.flatMap((account) =>
              this.#apiFor(account).markThreadRead!(
                { groupId: p.group, conversationId: p.conversation },
                p.rootMessageId,
                p.unread === true ? { unread: true } : { readSeq: p.readSeq! }
              ).pipe(
                Effect.mapError((error) =>
                  error instanceof CoreError
                    ? error
                    : new CoreError("network", error.message)
                )
              )
            ),
            Effect.map((answer): RouterThreadStateMutation => {
              const mutation: RouterThreadStateMutation = {
                rootMessageId: answer.root_message_id,
                readSeq: answer.read_seq,
                unread: answer.unread,
                muted: answer.muted,
                unreadThreadCount: answer.unread_thread_count,
              };
              if (generation === this.#generation) {
                // Advance watermark ONLY after confirmed server success.
                if (p.unread === true) {
                  this.#lastReadSeqSent.delete(tKey);
                } else if (p.readSeq !== undefined) {
                  const prev = this.#lastReadSeqSent.get(tKey) ?? 0;
                  setBounded(
                    this.#lastReadSeqSent,
                    tKey,
                    Math.max(prev, answer.read_seq, p.readSeq),
                    MAX_WATERMARK_ENTRIES
                  );
                }
                this.#applyStateMutation(target, p.rootMessageId, mutation);
              }
              return mutation;
            })
          );
        },
      },
      "routerThreads.setMuted": {
        run: (raw) => {
          const p = parseInput(setMutedParamsSchema, raw);
          const target: ChatTarget = {
            workspaceId: p.workspace,
            groupId: p.group,
            conversationId: p.conversation,
          };
          this.#assertUserChat(target);
          const generation = this.#generation;
          return ctx.session.account().pipe(
            Effect.flatMap((account) =>
              this.#apiFor(account).setThreadMuted!(
                { groupId: p.group, conversationId: p.conversation },
                p.rootMessageId,
                p.muted
              ).pipe(
                Effect.mapError((error) =>
                  error instanceof CoreError
                    ? error
                    : new CoreError("network", error.message)
                )
              )
            ),
            Effect.map((answer): RouterThreadStateMutation => {
              const mutation: RouterThreadStateMutation = {
                rootMessageId: answer.root_message_id,
                readSeq: answer.read_seq,
                unread: answer.unread,
                muted: answer.muted,
                unreadThreadCount: answer.unread_thread_count,
              };
              if (generation === this.#generation) {
                this.#applyStateMutation(target, p.rootMessageId, mutation);
              }
              return mutation;
            })
          );
        },
      },
      "routerThreads.markAllRead": {
        run: (raw) => {
          const p = parseInput(markAllReadParamsSchema, raw);
          const target: ChatTarget = {
            workspaceId: p.workspace,
            groupId: p.group,
            conversationId: p.conversation,
          };
          this.#assertUserChat(target);
          const cKey = convKeyOf(p);
          const generation = this.#generation;
          return ctx.session.account().pipe(
            Effect.flatMap((account) =>
              this.#apiFor(account).markAllThreadsRead!(
                { groupId: p.group, conversationId: p.conversation },
                p.upToSeq !== undefined ? { upToSeq: p.upToSeq } : {}
              ).pipe(
                Effect.mapError((error) =>
                  error instanceof CoreError
                    ? error
                    : new CoreError("network", error.message)
                )
              )
            ),
            Effect.map((answer) => {
              const result = {
                threadsReadAllSeq: answer.threads_read_all_seq,
                unreadThreadCount: answer.unread_thread_count,
              };
              if (generation === this.#generation) {
                this.#unreadCountByConv.set(cKey, result.unreadThreadCount);
                for (const entry of this.#lists.values()) {
                  if (entry.convKey !== cKey) continue;
                  entry.threadsReadAllSeq = result.threadsReadAllSeq;
                  entry.unreadThreadCount = result.unreadThreadCount;
                  const nextItems: ChatThreadSummary[] = [];
                  entry.itemsById.clear();
                  for (const item of entry.items) {
                    const nextReadSeq = Math.max(
                      item.readSeq,
                      result.threadsReadAllSeq
                    );
                    const nextUnread = item.muted
                      ? false
                      : item.lastReplySeq > nextReadSeq;
                    setBounded(
                      this.#unreadByRoot,
                      `${cKey}\0${item.rootMessageId}`,
                      nextUnread,
                      MAX_WATERMARK_ENTRIES
                    );
                    const updated = share(item, {
                      ...item,
                      readSeq: nextReadSeq,
                      unread: nextUnread,
                    });
                    if (matchesFilter(updated, entry.filter)) {
                      entry.itemsById.set(updated.rootMessageId, updated);
                      nextItems.push(updated);
                    }
                  }
                  entry.items = nextItems;
                  this.#invalidateList(entry.filter);
                }
                for (const detail of this.#threads.values()) {
                  if (detail.convKey !== cKey || !detail.summary) continue;
                  const nextReadSeq = Math.max(
                    detail.summary.readSeq,
                    result.threadsReadAllSeq
                  );
                  const nextUnread = detail.summary.muted
                    ? false
                    : detail.summary.lastReplySeq > nextReadSeq;
                  setBounded(
                    this.#unreadByRoot,
                    `${cKey}\0${detail.rootMessageId}`,
                    nextUnread,
                    MAX_WATERMARK_ENTRIES
                  );
                  const updated = share(detail.summary, {
                    ...detail.summary,
                    readSeq: nextReadSeq,
                    unread: nextUnread,
                  });
                  if (updated !== detail.summary) {
                    detail.summary = updated;
                    this.#invalidateThread(detail.target, detail.rootMessageId);
                  }
                }
                this.#chat.markAllThreadsReadLocal(
                  target,
                  result.threadsReadAllSeq,
                  result.unreadThreadCount
                );
              }
              return result;
            })
          );
        },
      },
    });
  }

  #isKnownUnread(
    convKey: string,
    rootMessageId: string,
    detail: ThreadDetailEntry | undefined
  ): boolean | undefined {
    if (detail?.summary) return detail.summary.unread;
    const tKey = `${convKey}\0${rootMessageId}`;
    const tracked = this.#unreadByRoot.get(tKey);
    if (tracked !== undefined) return tracked;
    for (const entry of this.#lists.values()) {
      if (entry.convKey !== convKey) continue;
      const item = entry.itemsById.get(rootMessageId);
      if (item) return item.unread;
    }
    return undefined;
  }

  #unreadCountFor(convKey: string): number {
    return this.#unreadCountByConv.get(convKey) ?? 0;
  }
}
