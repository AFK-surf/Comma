// Conversations kept on the device, per account (its database's `doc` "chat:<group>/<conversation>"): what each one
// showed last (its conversation, its last 500 messages, the draft); beside it (`doc` "chatPending:<group>/<conversation>")
// its unsent messages, written alone the moment they change, so a send does not wait on writing the whole transcript.
// A conversation opens from them at once, offline too, then reads the server again; a message being sent when the
// device stopped is sent again with the same request id (the server keeps one). While the account is signed in, each
// group with kept conversations has its change feed open (`?changes=1`): a kept conversation no window shows is read
// again when the server says it changed, so the next time it opens it is already current.
//
// Bounds: at most 64 conversations kept (the least recently shown goes), 500 messages each; a change is written once
// it has rested 1 s. One feed per group with kept conversations, reconnected after 1, 2, 4, 8 then 15 s; one read per
// changed conversation at a time (the scheduler's key, background priority), with its validator (a 304 costs nothing),
// asking only for the messages after the newest one kept.
// A feed's resync reads again only the group's kept conversations, at most 64.
import {
  chatMessageSchema,
  chatPendingSendSchema,
  lazySchema,
} from "@comma/chat-contract";
import { CoreError, Priority } from "@comma/core-kernel";
import { Effect, Result, type Fiber } from "effect";
import { z } from "zod";
import type { ChatTarget, ChatThreadScope } from "@comma/chat-contract";
import type { Account } from "../account.ts";
import { route } from "../api.ts";
import {
  commaConversationSchema,
  type CommaConversation,
} from "../comma/api-schemas.ts";
import { API_LANE, type Ctx } from "../ctx.ts";
import { readEvents } from "../sse.ts";
import type { ChatConversationStore } from "./coordinator/hostContract.ts";
import { after, cancel, type ChatEnv, type TimerHandle } from "./env.ts";
import { SeqCoverage } from "./model/seqCoverage.ts";
import {
  idleConversationChannelState,
  messageSeqs,
  normalizeServerMessages,
  reconcilePending,
  type ChatMessage,
  type ConversationChannelState,
  type PendingSend,
} from "./model/conversationChannel.ts";
import {
  createQuestionStates,
  preferDecider,
  questionDeciderTargetId,
} from "./model/questionStates.ts";
import { transcriptMessages } from "./model/taskActivity.ts";
import { TASK_TURN_FAILED } from "./model/turnFailure.ts";

const MAX_KEPT = 64;
const MAX_MESSAGES = 500;
const WRITE_MS = 1_000;
const RETRY_MS = [1_000, 2_000, 4_000, 8_000, 15_000];
const KEPT_META = "chatKept";

/** A conversation as the device keeps it. */
type Kept = {
  conversation: CommaConversation | undefined;
  /** Its messages, as a doc written before they moved to their own items (`messagesName`). */
  serverMessages: ChatMessage[];
  /** The seq ranges of the kept messages that were read whole (`ConversationChannelState.history`). */
  ranges?: [number, number][];
  /** The draft, as a doc written before it moved to its own (`draftName`). */
  draft?: string;
  /** The unsent messages, as a doc written before they moved to their own (`pendingName`). */
  pending?: PendingSend[];
  /** The validator of the last read, for a background read to cost a 304 when nothing changed. */
  etag?: string;
  /** Set once `serverMessages` keeps canonical server rows instead of display-projected rows. */
  canonical?: true;
  /** Set once `serverMessages` was normalized by a core that parses `worker_task_failure` reports. */
  workerFailureParsed?: true;
  /** Effective message scope (`"main"` | `"all"`) under which `serverMessages` and `ranges` were persisted. */
  scope?: ChatThreadScope;
  /** Winning folded user deciders for persisted `scope="main"` question roots. */
  questionDeciders?: ChatMessage[];
  /** Target question IDs whose persisted decider has not yet been confirmed by an authoritative server sidecar. */
  unverifiedQuestionIds?: string[];
};

/**
 * Older cores wrote display-projected `serverMessages`, which stripped silent `question_answer` rows while
 * keeping the seq ranges that covered them. Any un-upgraded cache (`canonical !== true`) drops its cached
 * `ranges` and `etag` so the next read fetches a full canonical window once; when the cached window also
 * holds a question card, its messages are withheld until that full read arrives so answered cards do not
 * reopen after restart.
 */
function isUnupgradedCache(kept: Kept | undefined): boolean {
  return Boolean(kept && kept.canonical !== true);
}

function hasQuestionCard(kept: Kept | undefined): boolean {
  if (!kept) return false;
  return kept.serverMessages.some((message) =>
    message.parts?.some((part) => part.kind === "question")
  );
}

function isMissingMainDeciders(kept: Kept | undefined): boolean {
  return Boolean(
    kept?.canonical === true &&
    kept.scope === "main" &&
    kept.questionDeciders === undefined &&
    hasQuestionCard(kept)
  );
}

function hasRawWorkerFailureText(kept: Kept | undefined): boolean {
  if (!kept) return false;
  return kept.serverMessages.some(
    (message) =>
      message.role === "assistant" &&
      message.messageType !== TASK_TURN_FAILED &&
      typeof message.text === "string" &&
      message.text.trimStart().startsWith("I stopped without a result:")
  );
}

function isStaleWorkerFailureCache(kept: Kept | undefined): boolean {
  return Boolean(
    kept && kept.workerFailureParsed !== true && hasRawWorkerFailureText(kept)
  );
}

function isReplyMsg(m: {
  thread_root_message_id?: string | null | undefined;
  message_id: string;
}) {
  return Boolean(m.thread_root_message_id && m.thread_root_message_id !== m.message_id);
}

const qdFields = (
  q: ChatMessage[] | undefined,
  u: string[] | undefined,
  keepEmpty = false
): Pick<Kept, "questionDeciders" | "unverifiedQuestionIds"> => ({
  ...(q && (keepEmpty || q.length > 0) ? { questionDeciders: q } : {}),
  ...(u?.length ? { unverifiedQuestionIds: u } : {}),
});

function pruneUnverified(
  ids: readonly string[] | undefined,
  deciders: readonly ChatMessage[]
): string[] {
  if (!ids?.length || !deciders.length) return [];
  const kept = new Set(deciders.map(questionDeciderTargetId));
  return ids.filter((id) => kept.has(id));
}

function pruneDeciders(
  deciders: readonly ChatMessage[],
  serverMessages: readonly ChatMessage[]
): ChatMessage[] {
  if (deciders.length === 0) return [];
  const keptIds = new Set(serverMessages.map((m) => m.messageId));
  const byTarget = new Map<string, ChatMessage>();
  for (const m of deciders) {
    if (m.role !== "user") continue;
    const tid = questionDeciderTargetId(m);
    if (tid && keptIds.has(tid)) byTarget.set(tid, preferDecider(byTarget.get(tid), m));
  }
  return [...byTarget.values()];
}

/**
 * A conversation as kept: its document, with its messages kept one by one (in the order of their seq; one without a
 * seq after those, by when it was made), or inside the document as an earlier core kept them.
 */
function keptOf(
  account: Account,
  target: { groupId: string; conversationId: string }
): Kept | undefined {
  const kept = account.doc<Kept>(docName(target))?.value;
  if (!kept) return undefined;
  const messages = account.items<ChatMessage>(messagesName(target));
  if (!messages) return kept;
  return {
    ...kept,
    serverMessages: messages.toSorted(
      (a, b) =>
        (a.seq ?? Number.MAX_SAFE_INTEGER) - (b.seq ?? Number.MAX_SAFE_INTEGER) ||
        (a.createdAt ?? 0) - (b.createdAt ?? 0) ||
        (a.messageId < b.messageId ? -1 : a.messageId > b.messageId ? 1 : 0)
    ),
  };
}

/**
 * A kept conversation's display snapshot for local-only prewarming (`chat.peekKept`):
 * canonical metadata and the newest visible transcript messages persisted on this
 * device, without hitting the network. Unupgraded caches and empty transcripts are
 * skipped so callers never seed an empty thread from local storage.
 */
export function readKeptPreparedConversation(
  account: Account,
  target: { groupId: string; conversationId: string },
  limit: number
): { conversation: CommaConversation; messages: ChatMessage[] } | undefined {
  const kept = keptOf(account, target);
  if (
    !kept?.conversation ||
    isUnupgradedCache(kept) ||
    isMissingMainDeciders(kept) ||
    isStaleWorkerFailureCache(kept)
  )
    return undefined;
  if (
    !kept.serverMessages.every((m) => chatMessageSchema.safeParse(m).success) ||
    !(kept.questionDeciders ?? []).every((m) => chatMessageSchema.safeParse(m).success)
  )
    return undefined;
  const messages = transcriptMessages(
    createQuestionStates().inTranscript(kept.serverMessages, kept.questionDeciders)
  ).slice(-limit);
  if (messages.length === 0) return undefined;
  return { conversation: withoutMessages(kept.conversation), messages };
}

/** Keeps a conversation: its messages one by one (those that did not change are not written again), the rest whole. */
function putKept(account: Account, target: ChatTarget, kept: Kept, now: number): void {
  const { serverMessages, ...rest } = kept;
  account.putItems(messagesName(target), serverMessages, (m) => m.messageId);
  account.putDoc(docName(target), rest, now);
}

/**
 * The newest messages to keep, and the ranges read among them: a range that reaches before the oldest kept message
 * starts at that message, and one wholly before it goes.
 */
function keptHistory(
  messages: ChatMessage[],
  ranges: readonly (readonly [number, number])[] | undefined
): Pick<Kept, "serverMessages" | "ranges"> {
  const serverMessages = messages.slice(-MAX_MESSAGES);
  const first = serverMessages[0]?.seq;
  if (!ranges?.length || first === undefined) return { serverMessages };
  return {
    serverMessages,
    ranges: SeqCoverage.of(ranges)
      .clip(first, Number.MAX_SAFE_INTEGER)
      .ranges.map(([from, to]): [number, number] => [from, to]),
  };
}

/** The kept conversations, most recently shown first. */
type KeptIndex = ChatTarget[];

const docName = (t: { groupId: string; conversationId: string }) =>
  `chat:${t.groupId}/${t.conversationId}`;
/** Where a kept conversation's unsent messages are. */
const pendingName = (t: { groupId: string; conversationId: string }) =>
  `chatPending:${t.groupId}/${t.conversationId}`;
/** Where its messages are, one by one: a message that came or changed writes that message alone. */
const messagesName = (t: { groupId: string; conversationId: string }) =>
  `chatMessages:${t.groupId}/${t.conversationId}`;
/** Where its draft is: apart from the conversation, so a keystroke writes the draft alone. */
const draftName = (t: { groupId: string; conversationId: string }) =>
  `chatDraft:${t.groupId}/${t.conversationId}`;
const sameTarget = (a: ChatTarget, b: { groupId: string; conversationId: string }) =>
  a.groupId === b.groupId && a.conversationId === b.conversationId;

/** What the group change feed says (`?changes=1`). */
const changeEventSchema = lazySchema(() =>
  z.discriminatedUnion("type", [
    z
      .object({
        type: z.literal("conversation_changes_resync_required"),
        group_id: z.string().min(1),
        version: z.string().min(1).max(128),
      })
      .strip(),
    z
      .object({
        type: z.literal("conversation_changed"),
        group_id: z.string().min(1),
        conversation_id: z.string().min(1),
        kind: z.string(),
        change: z.enum(["upsert", "delete", "message"]),
        seq: z.number().int().optional(),
        version: z.string().min(1).max(128),
      })
      .strip(),
  ])
);

export class ChatStore implements ChatConversationStore {
  readonly #ctx: Ctx;
  readonly #env: ChatEnv;
  /** Whether a window shows the conversation now (the coordinator retains it): its channel keeps it current. */
  readonly #shown: (target: ChatTarget) => boolean;
  readonly #dirty = new Map<
    string,
    {
      t: ChatTarget;
      s: ConversationChannelState;
      c: ChatMessage[];
      r: boolean;
      m: ChatThreadScope | undefined;
      q: ChatMessage[];
      u: string[];
    }
  >();
  #timer: TimerHandle | undefined;
  /** Each open group feed (one per group with kept conversations), to stop when its group has none left. */
  readonly #feeds = new Map<string, { fiber?: Fiber.Fiber<unknown, unknown> }>();
  /** The unsent sends last written for each kept conversation: a change of them is written at once. */
  readonly #writtenPending = new Map<string, string>();
  /** The state each kept conversation was last written from: a change of none of what is kept writes nothing. */
  readonly #written = new Map<string, KeptSource>();
  #account: Account | null = null;

  constructor(ctx: Ctx, env: ChatEnv, shown: (target: ChatTarget) => boolean) {
    this.#ctx = ctx;
    this.#env = env;
    this.#shown = shown;
    ctx.session.onChange(() => {
      const account = ctx.session.current();
      if (account === this.#account) return;
      // The account before is already gone from this device (the session deletes an account it lets go, before
      // telling anyone): what it had not written goes with it.
      if (this.#timer !== undefined) {
        cancel(this.#env, this.#timer);
        this.#timer = undefined;
      }
      this.#dirty.clear();
      this.#account = account;
      this.#writtenPending.clear();
      this.#written.clear();
      for (const feed of this.#feeds.values())
        if (feed.fiber) ctx.runner.interrupt(feed.fiber);
      this.#feeds.clear();
      if (account)
        for (const group of this.#groups(account)) this.#follow(account, group);
    });
  }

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
    | undefined {
    const account = this.#ctx.session.current();
    if (!account) return undefined;
    const kept = keptOf(account, target);
    const keptPending = account.doc<PendingSend[]>(pendingName(target))?.value;
    const keptDraft = account.doc<string>(draftName(target))?.value;
    if (!kept && !keptPending && keptDraft === undefined) return undefined;
    const unupgraded = isUnupgradedCache(kept);
    const missingMainDeciders = isMissingMainDeciders(kept);
    const staleWorkerFailure = isStaleWorkerFailureCache(kept);
    const staleQuestions = (unupgraded && hasQuestionCard(kept)) || missingMainDeciders;
    const staleTranscript = staleQuestions || staleWorkerFailure;
    const scopeMatches = (kept?.scope ?? "all") === (scope ?? "all");
    const rawPending = keptPending ?? kept?.pending ?? [];
    const serverMessages =
      staleTranscript || !scopeMatches ? [] : (kept?.serverMessages ?? []);
    const questionDeciders =
      staleTranscript || !scopeMatches ? [] : (kept?.questionDeciders ?? []);
    const unverifiedQuestionIds =
      staleTranscript || !scopeMatches
        ? []
        : (kept?.unverifiedQuestionIds ?? []).filter((id) => typeof id === "string");
    const ranges =
      unupgraded || missingMainDeciders || staleWorkerFailure || !scopeMatches
        ? undefined
        : kept?.ranges;
    // What an earlier core kept is checked as it comes back in, once: a conversation the chat contract no longer
    // takes is not shown, and is read from the server as one never kept.
    if (
      !serverMessages.every((m) => chatMessageSchema.safeParse(m).success) ||
      !questionDeciders.every((m) => chatMessageSchema.safeParse(m).success) ||
      !rawPending.every((p) => chatPendingSendSchema.safeParse(p).success)
    )
      return undefined;
    const draft = keptDraft ?? kept?.draft ?? "";
    const pending = reconcilePending(
      rawPending,
      questionDeciders.length > 0
        ? [...serverMessages, ...questionDeciders]
        : serverMessages
    );
    if ((staleTranscript || !scopeMatches) && pending.length === 0 && draft === "")
      return undefined;
    const conversation = staleTranscript ? undefined : kept?.conversation;
    this.#remember(account, target);
    return {
      state: {
        ...idleConversationChannelState,
        conversation,
        serverMessages,
        messages: serverMessages,
        ...(ranges?.length
          ? { history: { hasOlder: true, loadingOlder: false, ranges } }
          : {}),
        draft,
        pending,
        status: conversation || serverMessages.length > 0 ? "ready" : "idle",
      },
      resend: pending
        .filter((item) => item.status === "sending")
        .map((item) => item.clientRequestId),
      ...qdFields(questionDeciders, unverifiedQuestionIds),
    };
  }

  changed(
    target: ChatTarget,
    state: ConversationChannelState,
    canonicalServerMessages: ChatMessage[],
    receivedCanonicalSnapshot: boolean,
    scope?: ChatThreadScope,
    questionDeciders: ChatMessage[] = [],
    unverifiedQuestionIds: string[] = []
  ): void {
    // A conversation the server refused (gone, forbidden) is not kept.
    if (state.errorKind && state.errorKind !== "network") return;
    // A reply streaming in changes the conversation many times a second and none of what is kept.
    const next: KeptSource = {
      s: state,
      c: canonicalServerMessages,
      q: questionDeciders,
      u: unverifiedQuestionIds,
    };
    const written = this.#written.get(docName(target));
    if (!this.#dirty.has(docName(target)) && written && sameKept(written, next)) return;
    this.#dirty.set(docName(target), {
      t: target,
      s: state,
      c: canonicalServerMessages,
      r: receivedCanonicalSnapshot,
      m: scope,
      q: questionDeciders,
      u: unverifiedQuestionIds,
    });
    // An unsent send is written at once, alone: a device that stops right after sends it again (same request id), and
    // a send that ended is not sent again. The rest waits to rest like any change.
    const account = this.#account;
    if (account && !account.closed) this.#keepPending(account, target, state.pending);
    if (this.#timer !== undefined) return;
    this.#timer = after(this.#env, WRITE_MS, () => {
      this.#timer = undefined;
      this.flush();
    });
  }

  /**
   * Writes every change not yet written: at once for an unsent send, and when the core is closed in order
   * (`Core.close`). A core that is stopped without it (its process or tab ends) loses at most the last second of
   * draft edits; an unsent send is already written.
   */
  flush(): void {
    if (this.#timer !== undefined) {
      cancel(this.#env, this.#timer);
      this.#timer = undefined;
    }
    const account = this.#account;
    const dirty = [...this.#dirty.values()];
    this.#dirty.clear();
    if (!account || account.closed) return;
    for (const {
      t: target,
      s: state,
      c: canonicalServerMessages,
      r: receivedCanonicalSnapshot,
      m: scope,
      q: questionDeciders,
      u: unverifiedQuestionIds,
    } of dirty) {
      const next: KeptSource = {
        s: state,
        c: canonicalServerMessages,
        q: questionDeciders,
        u: unverifiedQuestionIds,
      };
      const wrote = this.#written.get(docName(target));
      const pending = state.pending;
      if (
        !state.conversation &&
        canonicalServerMessages.length === 0 &&
        !state.draft &&
        !pending.length
      ) {
        // Nothing left to keep: what was kept goes, so no send ended here comes back.
        if (
          account.doc(docName(target)) ||
          account.doc(pendingName(target)) ||
          account.doc(draftName(target))
        )
          this.#forget(account, target);
        this.#written.set(docName(target), next);
        continue;
      }
      this.#keepPending(account, target, pending);
      account.putDoc(draftName(target), state.draft, this.#ctx.now());
      const was = keptOf(account, target);
      // Keep the existing transcript untouched until a real canonical server snapshot has arrived.
      if (
        (!state.conversation && canonicalServerMessages.length === 0) ||
        ((isUnupgradedCache(was) || isStaleWorkerFailureCache(was)) &&
          !receivedCanonicalSnapshot)
      ) {
        continue;
      }
      this.#written.set(docName(target), next);
      // A draft written alone leaves the conversation as it was: its messages are not written again for a keystroke.
      if (
        was?.canonical === true &&
        wrote &&
        sameKept({ ...wrote, s: { ...wrote.s, draft: state.draft } }, next)
      )
        continue;
      const hist = keptHistory(canonicalServerMessages, state.history?.ranges);
      const keptDeciders = pruneDeciders(questionDeciders, hist.serverMessages);
      const keptUnv = pruneUnverified(unverifiedQuestionIds, keptDeciders);
      this.#keep(account, target, {
        conversation: state.conversation
          ? withoutMessages(state.conversation)
          : was?.conversation,
        ...hist,
        canonical: true,
        workerFailureParsed: true,
        ...(scope ? { scope } : {}),
        ...qdFields(keptDeciders, keptUnv, scope === "main"),
        ...(was?.canonical === true && !isStaleWorkerFailureCache(was) && was.etag
          ? { etag: was.etag }
          : {}),
      });
    }
  }

  #keep(account: Account, target: ChatTarget, kept: Kept): void {
    putKept(account, target, kept, this.#ctx.now());
    this.#remember(account, target);
  }

  /**
   * Writes the unsent messages when a send starts, ends or changes status. An empty list is written too, not dropped:
   * it stands over the messages an older doc still holds itself, so a send that ended is not sent again.
   */
  #keepPending(account: Account, target: ChatTarget, pending: PendingSend[]): void {
    const key = pendingKey(pending);
    if (key === (this.#writtenPending.get(docName(target)) ?? "[]")) return;
    this.#writtenPending.set(docName(target), key);
    account.putDoc(pendingName(target), pending, this.#ctx.now());
    this.#remember(account, target);
  }

  /** `target` is the most recently shown; past 64, the least recently shown is let go. */
  #remember(account: Account, target: ChatTarget): void {
    const index = account.meta<KeptIndex>(KEPT_META) ?? [];
    const next = [
      {
        workspaceId: target.workspaceId,
        groupId: target.groupId,
        conversationId: target.conversationId,
      },
      ...index.filter((item) => !sameTarget(item, target)),
    ];
    const gone = next.splice(MAX_KEPT);
    for (const item of gone) {
      account.deleteDoc(docName(item));
      account.deleteDoc(pendingName(item));
    }
    account.setMeta(KEPT_META, next);
    for (const item of gone) this.#unfollowIfNone(account, item.groupId);
    if (!this.#feeds.has(target.groupId)) this.#follow(account, target.groupId);
  }

  #forget(account: Account, target: { groupId: string; conversationId: string }): void {
    account.deleteDoc(docName(target));
    account.deleteDoc(pendingName(target));
    account.deleteDoc(draftName(target));
    account.deleteItems(messagesName(target));
    this.#writtenPending.delete(docName(target));
    this.#written.delete(docName(target));
    const index = account.meta<KeptIndex>(KEPT_META) ?? [];
    account.setMeta(
      KEPT_META,
      index.filter((item) => !sameTarget(item, target))
    );
    this.#unfollowIfNone(account, target.groupId);
  }

  /** A group with no kept conversation left has no feed. */
  #unfollowIfNone(account: Account, group: string): void {
    if (this.#groups(account).includes(group)) return;
    const feed = this.#feeds.get(group);
    this.#feeds.delete(group);
    if (feed?.fiber) this.#ctx.runner.interrupt(feed.fiber);
  }

  /** The group is gone or no longer the account's (403/404): nothing of it is kept, and its feed ends. */
  #forgetGroup(account: Account, group: string): void {
    // The feed calling this ends by itself: it is no longer the group's, so forgetting does not interrupt it.
    this.#feeds.delete(group);
    for (const kept of account.meta<KeptIndex>(KEPT_META) ?? [])
      if (kept.groupId === group) this.#forget(account, kept);
  }

  #groups(account: Account): string[] {
    return [
      ...new Set(
        (account.meta<KeptIndex>(KEPT_META) ?? []).map((item) => item.groupId)
      ),
    ];
  }

  /** The group's change feed while the account is signed in: each change reads a kept conversation again. */
  #follow(account: Account, group: string): void {
    if (this.#feeds.has(group)) return;
    const ctx = this.#ctx;
    const once = Effect.scoped(
      Effect.gen({ self: this }, function* () {
        const body = yield* ctx.api.stream(
          account,
          `${route`/v1/comma/groups/${group}/conversations/events`}?changes=1`
        );
        backoff = 0;
        yield* readEvents(body, (value) =>
          Effect.gen({ self: this }, function* () {
            const event = changeEventSchema.safeParse(value);
            if (!event.success)
              return yield* Effect.fail(
                new CoreError("bad_response", "an event outside the feed")
              );
            if (event.data.group_id !== group)
              return yield* Effect.fail(
                new CoreError("bad_response", "an event of another group")
              );
            if (event.data.type === "conversation_changes_resync_required") {
              // What changed while no feed was open is unknown: the kept ones of this group are read again.
              for (const kept of account.meta<KeptIndex>(KEPT_META) ?? [])
                if (kept.groupId === group) this.#refresh(account, kept);
              return;
            }
            const change = event.data;
            const kept = (account.meta<KeptIndex>(KEPT_META) ?? []).find((item) =>
              sameTarget(item, {
                groupId: group,
                conversationId: change.conversation_id,
              })
            );
            if (!kept) return;
            if (change.change === "delete") this.#forget(account, kept);
            else this.#refresh(account, kept);
          })
        );
      })
    );
    let backoff = 0;
    const feed: { fiber?: Fiber.Fiber<unknown, unknown> } = {};
    this.#feeds.set(group, feed);
    feed.fiber = ctx.runner.fork(
      Effect.gen({ self: this }, function* () {
        for (;;) {
          const ended = yield* Effect.result(once);
          if (
            account.closed ||
            this.#account !== account ||
            this.#feeds.get(group) !== feed
          )
            return;
          if (
            Result.isFailure(ended) &&
            (ended.failure.status === 403 || ended.failure.status === 404)
          ) {
            this.#forgetGroup(account, group);
            return;
          }
          yield* Effect.sleep(RETRY_MS[Math.min(backoff, RETRY_MS.length - 1)]!);
          backoff++;
        }
      })
    );
  }

  /** Reads a kept conversation no window shows again, in the background; one shown keeps itself current. */
  #refresh(account: Account, target: ChatTarget): void {
    if (this.#shown(target)) return;
    const ctx = this.#ctx;
    const path = route`/v1/comma/groups/${target.groupId}/conversations/${target.conversationId}`;
    const read = Effect.gen({ self: this }, function* () {
      const was = keptOf(account, target);
      if (!was) return;
      const resync =
        isUnupgradedCache(was) ||
        isMissingMainDeciders(was) ||
        isStaleWorkerFailureCache(was);
      // Only the messages after the newest one kept: those kept are not read again.
      const heldThrough = resync
        ? undefined
        : SeqCoverage.of(was.ranges ?? []).tail?.[1];
      const resume = heldThrough === undefined ? "" : `&after_seq=${heldThrough}`;
      const answer = yield* Effect.result(
        ctx.api.get(
          account,
          `${path}?message_limit=${MAX_MESSAGES}${resume}`,
          commaConversationSchema,
          resync ? undefined : was.etag
        )
      );
      if (account.closed || this.#shown(target)) return;
      if (Result.isFailure(answer)) {
        // Gone or no longer this account's: not kept. Anything else is tried at the next change.
        if (answer.failure.status === 404 || answer.failure.status === 403)
          this.#forget(account, target);
        return;
      }
      if (answer.success.notModified) return;
      const conversation = answer.success.value;
      const rawMessages = conversation.messages ?? [];
      const foldMain = was.scope === "main" && conversation.kind === "user_chat";
      const serverMessages = normalizeServerMessages(
        foldMain ? rawMessages.filter((m) => !isReplyMsg(m)) : rawMessages,
        resync ? [] : was.serverMessages,
        conversation.kind,
        target.conversationId
      );
      const seqs = messageSeqs(rawMessages);
      const minSeq = seqs[0];
      const continuous =
        minSeq !== undefined &&
        (resync
          ? minSeq <= 1
          : (was.ranges?.length ?? 0) === 1 &&
            heldThrough !== undefined &&
            minSeq <= heldThrough + 1);
      const hist = keptHistory(
        serverMessages,
        SeqCoverage.of(resync ? [] : (was.ranges ?? []))
          .addRuns(seqs)
          .ranges.map(([first, last]): [number, number] => [first, last])
      );
      const prevDeciders = resync ? [] : (was.questionDeciders ?? []);
      const nextQuestionDeciders = foldMain
        ? continuous
          ? pruneDeciders(
              [
                ...prevDeciders,
                ...normalizeServerMessages(
                  rawMessages.filter((m) => m.actor_type === "user" && isReplyMsg(m)),
                  [],
                  conversation.kind,
                  target.conversationId
                ),
              ],
              hist.serverMessages
            )
          : resync
            ? undefined
            : pruneDeciders(prevDeciders, hist.serverMessages)
        : undefined;
      const nextUnv: string[] = [];
      if (nextQuestionDeciders?.length) {
        if (continuous) {
          const prevUnv = new Set(resync ? [] : (was.unverifiedQuestionIds ?? []));
          const prevByTarget = new Map<string, string>();
          for (const d of prevDeciders) {
            const tid = questionDeciderTargetId(d);
            if (tid) prevByTarget.set(tid, d.messageId);
          }
          for (const d of nextQuestionDeciders) {
            const tid = questionDeciderTargetId(d);
            if (tid && (prevUnv.has(tid) || prevByTarget.get(tid) !== d.messageId))
              nextUnv.push(tid);
          }
        } else {
          nextUnv.push(
            ...pruneUnverified(was.unverifiedQuestionIds, nextQuestionDeciders)
          );
        }
      }
      // Kept anew from the server: a later change of the conversation writes what it shows over it.
      this.#written.delete(docName(target));
      const { etag: prevEtag, unverifiedQuestionIds: _prevUnv, ...wasRest } = was;
      putKept(
        account,
        target,
        {
          ...wasRest,
          conversation: withoutMessages(conversation),
          ...hist,
          ...qdFields(nextQuestionDeciders, nextUnv, true),
          canonical: true,
          workerFailureParsed: true,
          ...(answer.success.etag
            ? { etag: answer.success.etag }
            : !resync && prevEtag
              ? { etag: prevEtag }
              : {}),
        },
        ctx.now()
      );
    });
    ctx.runner.fork(
      ctx.scheduler.ask(
        API_LANE,
        `${account.dbName}:${docName(target)}`,
        Priority.background,
        read
      )
    );
  }
}

function withoutMessages(conversation: CommaConversation): CommaConversation {
  const { after_seq: _read, ...rest } = conversation;
  return { ...rest, messages: [] };
}

/** The unsent sends' identity and state: what changing writes the conversation at once. */
function pendingKey(pending: readonly PendingSend[]): string {
  return JSON.stringify(pending.map((item) => [item.clientRequestId, item.status]));
}

type KeptSource = {
  s: ConversationChannelState;
  c: ChatMessage[];
  q: ChatMessage[];
  u: string[];
};

const sameList = <T>(a: readonly T[], b: readonly T[]) =>
  a === b || (a.length === b.length && a.every((v, i) => v === b[i]));

/** Whether `a` and `b` keep the same: the conversation, its messages and read ranges, the draft and unsent sends. */
function sameKept(a: KeptSource, b: KeptSource): boolean {
  const ra = a.s.history?.ranges ?? [];
  const rb = b.s.history?.ranges ?? [];
  return (
    a.s.conversation === b.s.conversation &&
    a.s.draft === b.s.draft &&
    a.s.pending === b.s.pending &&
    sameList(a.c, b.c) &&
    sameList(a.q, b.q) &&
    sameList(a.u, b.u) &&
    ra.length === rb.length &&
    ra.every(([from, to], i) => from === rb[i]![0] && to === rb[i]![1])
  );
}
