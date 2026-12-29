// A workspace's tasks and chats (the product inbox). The list is kept on the device per account (`doc`
// "tasks:<workspace>", its pages as read), so it shows at once, offline too; while a UI shows it the core reads it
// again, keeps one event stream open on the workspace's group, and reads it again whenever that stream says it
// changed. A person's archive or status change shows on the list before the server has it (`tasks.stage`) and ends
// once the server reports it, or a later version of the task.
//
// Bounds: one read per workspace in flight (the scheduler's key), each request given up after 5 s; one event stream per
// shown workspace, reconnected after 1, 2, 4… up to 15 s, starting again at 1 s only after a stream stayed up 30 s; a
// failed read is tried again after 1, 2, 4… up to 15 s, except one its stream asked for, which starts the stream again.
// No polling of a list that reads. A workspace still being set
// up (a new team workspace answers 202 `workspace_provisioning`) is read again after the server's `retry_after_seconds`,
// clamped to 1–10 s, while a UI shows it: one read per shown workspace at a time, and the list stays loading meanwhile.
//
// A list asked with `hosted` takes in the Tasks the workspace's stations host (station-tasks.ts keeps them, while such
// a list is shown), each among the others by its last change: one list, whichever kept a Task.
import { taskStatusBucket, taskStatusFailed } from "@comma/i18n";
import {
  CoreError,
  madeOnce,
  Priority,
  type Topic,
  type Value,
} from "@comma/core-kernel";
import { Effect, Option, Result } from "effect";
import { z } from "zod";
import type { Account } from "./account.ts";
import { route } from "./api.ts";
import {
  taskConversationSchema,
  taskListEventSchema,
  taskPageSchema,
  type TaskConversation,
} from "./comma/schemas.ts";
import { noteHostedTogether } from "./collaborations.ts";
import { taskLoop } from "./comma/task-loop.ts";
import type {
  ProductInboxItem,
  ProductInboxListResult,
  TaskWorkspace,
} from "./contract.ts";
import { API_LANE, type Ctx, Live } from "./ctx.ts";
import { listErrorCode } from "./list-errors.ts";
import { readEvents } from "./sse.ts";
import { getWorkspaceCapabilities } from "./workspace-capabilities.ts";
import { WORKSPACES_DOC, type Workspaces } from "./workspaces.ts";

const LIMIT = 50;
const TIMEOUT_MS = 5_000;
const RETRY_MS = [1_000, 2_000, 4_000, 8_000, 15_000];
/** A stream that stayed up this long reconnects after the first wait again; one that ended sooner waits longer. */
const STREAM_STEADY_MS = 30_000;
/** What a workspace still being set up answers instead of its list. */
const provisioningSchema = z
  .object({
    error: z.literal("workspace_provisioning"),
    retry_after_seconds: z.number().optional(),
  })
  .strip();
const PROVISIONING = "workspace_provisioning";
const PROVISIONING_WAIT_S = { min: 1, max: 10 };

/** One page of a list as read. */
type Page = { items: ProductInboxItem[]; hasMore?: boolean; nextCursor?: string };
/** A workspace's list as kept. */
type Kept = { pages: Page[]; readAt: number };

type Stage = {
  groupId: string;
  conversationId: string;
  status: string;
  version?: number;
  /** The server accepted the change: only its own report of the task ends the stage. */
  settled: boolean;
};

/** What this run knows of a workspace's list beyond what is kept. */
type State = {
  /** Read from the server this run. */
  live: boolean;
  /** Why the last read failed. */
  error?: NonNullable<ProductInboxListResult["errorCode"]>;
  /** The HTTP status the server refused the last read with, if it answered. */
  errorStatus?: number;
  /** The workspace is still being set up: its list is read again after a wait, and shows as loading meanwhile. */
  provisioning?: boolean;
  /** The group whose event stream is open. */
  streaming?: string;
  retry: number;
};

const doc = (workspace: string) => `tasks:${workspace}`;

/** Seconds as some servers send them, or milliseconds. */
function epochMs(at: number | undefined): number | undefined {
  if (at === undefined) return undefined;
  return at > 0 && at < 10_000_000_000 ? at * 1_000 : at;
}

export function taskItem(
  conversation: TaskConversation,
  workspace: TaskWorkspace
): ProductInboxItem {
  const loop = taskLoop(conversation.loop);
  const originThreadPreview = conversation.origin_thread_preview?.trim();
  const originThreadRootMessageId = conversation.origin_thread_root_message_id?.trim();
  const latestCollabText = conversation.latest_collab_message?.text.trim();
  const latestCollabUserId = conversation.latest_collab_message?.user_id?.trim();
  const latestCollabUserName = conversation.latest_collab_message?.user_name?.trim();
  return {
    ...(conversation.meeting ? { meetingPhase: conversation.meeting.phase } : {}),
    ...(conversation.archive_availability
      ? { archiveAvailability: conversation.archive_availability }
      : {}),
    ...(conversation.updated_at === undefined
      ? {}
      : { archiveVersion: conversation.updated_at }),
    conversationId: conversation.id,
    groupId: conversation.group_id,
    id: `${conversation.group_id}:${conversation.id}`,
    kind: conversation.kind,
    ...(conversation.origin === undefined ? {} : { origin: conversation.origin }),
    ...(conversation.runs_on?.kind === "stillfail"
      ? {
          runsOn: {
            kind: "stillfail" as const,
            ...(conversation.runs_on.device_id
              ? { deviceId: conversation.runs_on.device_id }
              : {}),
            ...(conversation.runs_on.workspace
              ? { workspace: conversation.runs_on.workspace }
              : {}),
          },
        }
      : {}),
    ...(conversation.mini_app?.app_id
      ? {
          miniApp: {
            appId: conversation.mini_app.app_id,
            ...(conversation.mini_app.name ? { name: conversation.mini_app.name } : {}),
            ...(conversation.mini_app.latest_version !== undefined
              ? { latestVersion: conversation.mini_app.latest_version }
              : {}),
          },
        }
      : {}),
    ...(conversation.image_generation === true ? { imageGeneration: true } : {}),
    labels: conversation.labels ?? [],
    ...(conversation.pull_request ? { pullRequest: conversation.pull_request } : {}),
    ...(conversation.client_platform === undefined
      ? {}
      : { clientPlatform: conversation.client_platform }),
    ...(conversation.parent_message_id === undefined
      ? {}
      : { parentMessageId: conversation.parent_message_id }),
    ...(conversation.requested_by === undefined
      ? {}
      : {
          requestedBy: {
            name: conversation.requested_by,
            ...(conversation.requested_by_id === undefined
              ? {}
              : { id: conversation.requested_by_id }),
            ...(conversation.requested_by_avatar === undefined
              ? {}
              : { avatar: conversation.requested_by_avatar }),
          },
        }),
    ...(conversation.together?.length ? { together: conversation.together } : {}),
    ...(conversation.together?.length && conversation.together_count !== undefined
      ? { togetherCount: conversation.together_count }
      : {}),
    ...(conversation.review_version
      ? { reviewVersion: conversation.review_version }
      : {}),
    ...(loop ? { loop, ...(loop.state === "ended" ? {} : { scheduled: true }) } : {}),
    ...(conversation.model ? { model: conversation.model } : {}),
    ...(conversation.run_started_at === undefined
      ? {}
      : { runStartedAt: conversation.run_started_at }),
    ...(conversation.created_at === undefined
      ? {}
      : { createdAt: epochMs(conversation.created_at) }),
    ...(conversation.latest_agent_text
      ? { latestAgentText: conversation.latest_agent_text }
      : {}),
    ...(originThreadPreview ? { originThreadPreview } : {}),
    ...(originThreadRootMessageId ? { originThreadRootMessageId } : {}),
    ...(latestCollabText
      ? {
          latestCollabMessage: {
            ...(latestCollabUserId ? { userId: latestCollabUserId } : {}),
            ...(latestCollabUserName ? { userName: latestCollabUserName } : {}),
            text: latestCollabText,
          },
        }
      : {}),
    source: "salix.conversation",
    status: conversation.status,
    title: conversation.title,
    updatedAt:
      epochMs(conversation.updated_at) ?? epochMs(conversation.created_at) ?? 0,
    workspaceId: workspace.id,
    workspaceName: workspace.name,
  };
}

/** The item with the section its status folds into, as every client shows it. */
const withStatus = madeOnce(
  (item: ProductInboxItem): ProductInboxItem => ({
    ...item,
    statusBucket: taskStatusBucket(item.status, {
      loopState: item.loop?.state,
    }),
    statusFailed: taskStatusFailed(item.status),
  })
);

/** A task as a change a person made shows it, made once for the same task, status and pending state. */
const staged = madeOnce(
  (item: ProductInboxItem, status: string, pending: boolean): ProductInboxItem => ({
    ...item,
    status,
    ...(pending ? { statusPending: true } : {}),
  })
);

const taskWorkspace = madeOnce(
  (w: { group_id: string; id: string; name: string }): TaskWorkspace => ({
    group_id: w.group_id,
    id: w.id,
    name: w.name,
  })
);

/** How long to wait before reading a workspace still being set up again: the server's `retry_after_seconds`, clamped. */
function provisioningWaitMs(detail: unknown): number {
  const seconds = Number(
    (detail as { retry_after_seconds?: unknown } | undefined)?.retry_after_seconds ??
      PROVISIONING_WAIT_S.min
  );
  const clamped = Math.min(
    Math.max(
      Number.isFinite(seconds) ? seconds : PROVISIONING_WAIT_S.min,
      PROVISIONING_WAIT_S.min
    ),
    PROVISIONING_WAIT_S.max
  );
  return clamped * 1_000;
}

/**
 * A first page read again: the rest of what was loaded stays as read, without the tasks the new page has. The list is
 * newest change first, so a task that changed since moved onto the new first page; what stays behind did not change.
 */
function refreshed(pages: Page[], first: Page): Page[] {
  if (pages.length <= 1) return [first];
  const ids = new Set(first.items.map((item) => item.id));
  return [
    first,
    ...pages.slice(1).map((page) => ({
      ...page,
      items: page.items.filter((item) => !ids.has(item.id)),
    })),
  ];
}

/** Effective last-update timestamp of a conversation in epoch milliseconds. */
function conversationUpdatedAt(conversation: TaskConversation): number {
  return epochMs(conversation.updated_at) ?? epochMs(conversation.created_at) ?? 0;
}

/**
 * Merges exact reread conversations back into a server-ordered page without breaking descending `updated_at`
 * order: entries whose timestamp did not change stay in place, and entries that moved or were off-page are
 * merged in descending `updated_at` order (matching `among`).
 */
function mergeExactConversations(
  pageData: TaskConversation[],
  requestedIds: ReadonlySet<string>,
  exactData: TaskConversation[]
): TaskConversation[] {
  const exactById = new Map<string, TaskConversation>();
  for (const conversation of exactData) exactById.set(conversation.id, conversation);
  const remaining = new Map(exactById);
  const base: TaskConversation[] = [];
  for (const conversation of pageData) {
    if (!requestedIds.has(conversation.id) && !exactById.has(conversation.id)) {
      base.push(conversation);
      continue;
    }
    const fresh = exactById.get(conversation.id);
    if (!fresh) continue;
    if (!remaining.has(conversation.id)) continue;
    if (conversationUpdatedAt(fresh) === conversationUpdatedAt(conversation)) {
      base.push(fresh);
      remaining.delete(conversation.id);
    }
  }
  if (remaining.size === 0) return base;
  const rest = [...remaining.values()].toSorted(
    (a, b) => conversationUpdatedAt(b) - conversationUpdatedAt(a)
  );
  const out: TaskConversation[] = [];
  let next = 0;
  for (const item of base) {
    const itemAt = conversationUpdatedAt(item);
    while (next < rest.length && conversationUpdatedAt(rest[next]!) > itemAt)
      out.push(rest[next++]!);
    out.push(item);
  }
  return [...out, ...rest.slice(next)];
}

/** `hosted` among `items`, which are newest change first: each before the first that changed earlier. */
function among(
  items: ProductInboxItem[],
  hosted: ProductInboxItem[]
): ProductInboxItem[] {
  if (hosted.length === 0) return items;
  const out: ProductInboxItem[] = [];
  const rest = hosted.toSorted((a, b) => b.updatedAt - a.updatedAt);
  let next = 0;
  for (const item of items) {
    while (next < rest.length && rest[next]!.updatedAt > item.updatedAt)
      out.push(rest[next++]!);
    out.push(item);
  }
  return [...out, ...rest.slice(next)];
}

/** A next page: what it has leaves the earlier pages. */
function appended(pages: Page[], next: Page): Page[] {
  const ids = new Set(next.items.map((item) => item.id));
  return [
    ...pages.map((page) => ({
      ...page,
      items: page.items.filter((item) => !ids.has(item.id)),
    })),
    next,
  ];
}

export class Tasks {
  readonly #ctx: Ctx;

  /** A Task together of the list is noted as one the account hosts, so its files go in its own folder. */
  #noted(item: ProductInboxItem): ProductInboxItem {
    if (item.together?.length) noteHostedTogether(this.#ctx, item, item.workspaceId);
    return item;
  }
  readonly #workspaces: Workspaces;
  readonly #live: Live;
  /**
   * What keeps a workspace's list current for as long as any topic shows it (its group's event stream, a read tried
   * again later), in a scope of the workspace's own: a topic that stops takes nothing from the others.
   */
  readonly #kept: Live;
  readonly #keptWorkspaces = new Set<string>();
  readonly #states = new Map<string, State>();
  /** Validators of the reads this run made, and what they answered: a 304 answers with it. */
  readonly #etags = new Map<string, { etag: string; value: unknown }>();
  readonly #stages = new Map<number, Stage>();
  #nextStage = 0;
  /** Told when a workspace's task stream says its stations changed their Tasks. */
  onStationTasksChanged: ((workspace: string) => void) | undefined;
  /** Told when a workspace's task stream says a request to it came or was withdrawn. */
  onTaskRequestsChanged: ((workspace: string) => void) | undefined;
  /** Told when a team workspace's task stream says its org's members changed (one joined or left). */
  onTeamColleaguesChanged: ((workspace: string) => void) | undefined;
  /** Told when the focused workspace changed (`tasks.focus`). */
  onFocusChanged: (() => void) | undefined;
  /** Told when a workspace's task list refreshed from the server. */
  onListChanged:
    | ((
        workspace: string,
        archivedConversationIds?: ReadonlySet<string>,
        streamed?: boolean
      ) => void)
    | undefined;
  /** The Tasks a workspace's stations host, as the list shows them (`hosted`), and what keeps them current while shown. */
  hosted:
    | {
        items(account: Account, workspace: string): ProductInboxItem[];
        keep(topic: Topic): Effect.Effect<void>;
        stop(topic: Topic): void;
      }
    | undefined;
  #focus: string | null = null;
  #accountKey: string | null = null;

  constructor(ctx: Ctx, workspaces: Workspaces) {
    this.#ctx = ctx;
    this.#workspaces = workspaces;
    this.#live = new Live(ctx.runner);
    this.#kept = new Live(ctx.runner);
    ctx.kernel.source("tasks", {
      start: (topic) =>
        this.#live.run(
          topic,
          topic.hosted === "1" && this.hosted
            ? Effect.all([this.#keep(topic), this.hosted.keep(topic)], {
                concurrency: "unbounded",
                discard: true,
              })
            : this.#keep(topic)
        ),
      stop: (topic) => {
        this.#live.stop(topic);
        if (topic.hosted === "1") this.hosted?.stop(topic);
        this.#settleKept();
      },
      compute: (topic): Value => ({ ok: this.#value(topic) }),
      // Nothing kept and nothing read yet is `null` (see `#value`).
      pending: (topic) => this.#value(topic) === null,
    });
    workspaces.onChange(() => this.#invalidate());
    ctx.session.onChange(() => {
      const key = ctx.session.accountKey();
      if (key === this.#accountKey) return;
      this.#accountKey = key;
      this.#kept.stopAll();
      this.#keptWorkspaces.clear();
      this.#states.clear();
      this.#etags.clear();
      this.#stages.clear();
      this.#focus = ctx.session.current()?.meta<string>("tasksFocus") ?? null;
      if (key) ctx.runner.fork(this.#importLegacy());
      for (const topic of ctx.kernel.store.liveTopics()) {
        if (topic.topic !== "tasks") continue;
        this.#live.stop(topic);
        ctx.kernel.store.invalidate(topic);
        this.#live.run(topic, this.#keep(topic));
      }
    });
    ctx.kernel.calls({
      "tasks.focus": {
        run: (p) =>
          Effect.sync(() => {
            const workspace = (p as { workspace?: unknown } | null)?.workspace;
            if (typeof workspace !== "string" || !workspace)
              throw CoreError.invalid("workspace is required");
            if (workspace === this.#focus) return null;
            this.#focus = workspace;
            ctx.session.current()?.setMeta("tasksFocus", workspace);
            // The lists that follow the focus show another workspace now.
            for (const topic of ctx.kernel.store.liveTopics()) {
              if (topic.topic !== "tasks" || topic.workspace) continue;
              this.#live.stop(topic);
              ctx.kernel.store.invalidate(topic);
              this.#live.run(topic, this.#keep(topic));
            }
            this.#settleKept();
            this.onFocusChanged?.();
            return null;
          }),
      },
      "tasks.refresh": {
        run: (p) => {
          const params = p as { workspace?: unknown; conversations?: unknown } | null;
          const conversations = Array.isArray(params?.conversations)
            ? [
                ...new Set(
                  params.conversations.filter(
                    (id): id is string => typeof id === "string" && id !== ""
                  )
                ),
              ]
                .slice(0, 50)
                .toSorted()
            : [];
          return this.#account().pipe(
            Effect.flatMap((account) =>
              this.#refresh(
                account,
                this.#workspaceOf(account, params?.workspace),
                Priority.asked,
                conversations
              )
            ),
            Effect.as(null)
          );
        },
      },
      "tasks.more": {
        run: (p) =>
          this.#account().pipe(
            Effect.flatMap((account) =>
              this.#more(
                account,
                this.#workspaceOf(
                  account,
                  (p as { workspace?: unknown } | null)?.workspace
                )
              )
            ),
            Effect.as(null)
          ),
      },
      "tasks.stage": {
        run: (p) =>
          Effect.sync(() => {
            const params = p as Partial<Stage> | null;
            if (
              typeof params?.groupId !== "string" ||
              typeof params.conversationId !== "string" ||
              typeof params.status !== "string"
            )
              throw CoreError.invalid(
                "groupId, conversationId and status are required"
              );
            return {
              stage: this.stage({
                groupId: params.groupId,
                conversationId: params.conversationId,
                status: params.status,
                ...(typeof params.version === "number"
                  ? { version: params.version }
                  : {}),
              }),
            };
          }),
      },
      "tasks.stage.settle": {
        run: (p) =>
          Effect.sync(() => {
            const params = p as { stage?: unknown; accepted?: unknown } | null;
            this.settle(params?.stage as number, params?.accepted === true);
            return null;
          }),
      },
    });
  }

  /** Shows a person's change on every list before the server has it; a newer one about the same task replaces it. */
  stage(change: Omit<Stage, "settled">): number {
    for (const [id, stage] of this.#stages)
      if (
        stage.groupId === change.groupId &&
        stage.conversationId === change.conversationId
      )
        this.#stages.delete(id);
    const id = ++this.#nextStage;
    this.#stages.set(id, { ...change, settled: false });
    this.#invalidate();
    return id;
  }

  /** Ends a stage: accepted, it lasts until the server's own report of the task; refused, at once. */
  settle(id: number, accepted: boolean): void {
    const stage = this.#stages.get(id);
    if (!stage) return;
    if (accepted) stage.settled = true;
    else this.#stages.delete(id);
    this.#invalidate();
  }

  /** Reads a workspace's list again now (`conversations` exactly): the one named, else the one in focus. */
  reread(workspace: string, conversations: string[]): Effect.Effect<void, CoreError> {
    return this.#account().pipe(
      Effect.flatMap((account) =>
        this.#refresh(
          account,
          this.#workspaceOf(account, workspace),
          Priority.asked,
          [...new Set(conversations)].slice(0, 50).toSorted()
        )
      )
    );
  }

  /** The workspace a surface means: the one named, else the one in focus, else the first known; null while none is. */
  workspace(account: Account, wanted: string): TaskWorkspace | null {
    const id = this.#workspaceOf(account, wanted);
    return this.#known(account).find((w) => w.id === id) ?? null;
  }

  /**
   * Brings over, once per account, the Tasks the host kept before the core (Electron's `comma.sqlite`), for the
   * workspaces the core has not read itself: the list shows offline on the first start after the update too.
   */
  #importLegacy(): Effect.Effect<void> {
    const ctx = this.#ctx;
    const legacy = ctx.host.legacyTasks?.bind(ctx.host);
    if (!legacy) return Effect.void;
    return Effect.gen({ self: this }, function* () {
      const account = yield* this.#account();
      if (account.meta<boolean>("legacyTasksImported")) return;
      const kept = yield* legacy(account.lease.audience, account.userId).pipe(
        Effect.mapError((e) => CoreError.host(e))
      );
      if (account.closed) return;
      for (const { workspace, conversations } of kept) {
        if (account.doc(doc(workspace.id))) continue;
        const items = conversations.flatMap((raw) => {
          const parsed = taskConversationSchema.safeParse(raw);
          return parsed.success &&
            (parsed.data.group_id === workspace.group_id ||
              Boolean(parsed.data.together?.length))
            ? [this.#noted(taskItem(parsed.data, workspace))]
            : [];
        });
        this.#putKept(account, workspace.id, { pages: [{ items }], readAt: 0 });
      }
      if (kept.length > 0 && !this.#workspaces.list(account))
        account.putDoc(
          WORKSPACES_DOC,
          kept.map((k) => k.workspace),
          0
        );
      account.setMeta("legacyTasksImported", true);
      this.#invalidate();
    }).pipe(Effect.ignore);
  }

  /** A workspace's list as kept (the account holds it as read, the same objects while it does not change). */
  #keptList(account: Account, workspace: string): Kept | undefined {
    return account.doc<Kept>(doc(workspace))?.value;
  }

  /** Keeps a list read again (the account keeps the tasks that did not change as they were). */
  #putKept(account: Account, workspace: string, kept: Kept): boolean {
    return account.putDoc(doc(workspace), kept, this.#ctx.now());
  }

  #invalidate(): void {
    this.#ctx.kernel.store.invalidateAll((topic) => topic.topic === "tasks");
  }

  #account(): Effect.Effect<Account, CoreError> {
    return this.#ctx.session.account();
  }

  #state(workspace: string): State {
    let state = this.#states.get(workspace);
    if (!state) {
      state = { live: false, retry: 0 };
      this.#states.set(workspace, state);
    }
    return state;
  }

  /** The workspaces the list knows: as last read (the workspaces' own list). */
  #known(account: Account): TaskWorkspace[] {
    return (this.#workspaces.list(account) ?? []).map(taskWorkspace);
  }

  /** A topic's or call's workspace: its own (strict), else the one in focus, else active/first known; "" while none is known. */
  #workspaceOf(account: Account, wanted: unknown): string {
    if (typeof wanted === "string" && wanted) {
      return (
        this.#workspaces.resolveForAccount(account, wanted, { strict: true })?.id ??
        wanted
      );
    }
    const resolved = this.#workspaces.resolveForAccount(account, this.#focus ?? "");
    return resolved?.id ?? "";
  }

  /**
   * Keeps a shown list current: read now, then as its stream says. A list another topic shows already, read and with
   * its stream open, is current as it is.
   */
  #keep(topic: Topic): Effect.Effect<void> {
    return Effect.gen({ self: this }, function* () {
      const account = yield* this.#account().pipe(Effect.option);
      if (Option.isNone(account)) return;
      let workspace = this.#workspaceOf(account.value, topic.workspace);
      if (!workspace) {
        // No workspace known yet: the list of them comes first.
        yield* this.#workspaces.refresh().pipe(Effect.ignore);
        workspace = this.#workspaceOf(account.value, topic.workspace);
      }
      const state = this.#state(workspace);
      if (!(state.live && state.streaming && state.error === undefined))
        yield* this.#refresh(account.value, workspace, Priority.shown, []).pipe(
          Effect.ignore
        );
      return yield* Effect.never;
    });
  }

  /**
   * Reads a workspace's first page again (and `conversations` exactly), keeps it, and keeps its stream open. A failed
   * read is tried again after a while: a stream that stays up says nothing until the list changes. `streamed` is a read
   * its stream asked for, whose failure starts the stream again, and the new stream's resync reads again.
   */
  #refresh(
    account: Account,
    wanted: string,
    priority: number,
    conversations: string[],
    streamed = false
  ): Effect.Effect<void, CoreError> {
    const ctx = this.#ctx;
    const key = `${account.dbName}:${doc(wanted)}${conversations.length ? `:${conversations.join(",")}` : ""}`;
    const read = Effect.gen({ self: this }, function* () {
      // The workspaces are read again only for one they do not name yet.
      if (!this.#known(account).some((w) => w.id === wanted))
        yield* this.#workspaces.refresh(priority);
      const resolved = this.#workspaces.resolveForAccount(
        account,
        wanted,
        wanted ? { strict: true } : undefined
      );
      const workspace = resolved ? taskWorkspace(resolved) : undefined;
      if (!workspace) {
        this.#state(wanted).live = true;
        this.#invalidate();
        return;
      }
      const path = `${route`/v1/comma/groups/${workspace.group_id}/conversations`}?archive=include&limit=${LIMIT}`;
      const answer = yield* this.#get(
        account,
        path,
        z.union([provisioningSchema, taskPageSchema(taskConversationSchema)])
      );
      if ("error" in answer)
        return yield* Effect.fail(
          new CoreError(PROVISIONING, "the workspace is being set up", 202, {
            retry_after_seconds: answer.retry_after_seconds,
          })
        );
      const page = answer;
      let data = page.data;
      if (conversations.length > 0) {
        const exact = yield* this.#get(
          account,
          `${route`/v1/comma/groups/${workspace.group_id}/task-summaries`}?ids=${encodeURIComponent(conversations.join(","))}`,
          taskPageSchema(taskConversationSchema)
        );
        data = mergeExactConversations(data, new Set(conversations), exact.data);
      }
      if (data.some((c) => c.group_id !== workspace.group_id && !c.together?.length))
        return yield* Effect.fail(
          new CoreError("bad_response", "a conversation of another group")
        );
      if (page.has_more === true && !page.next_cursor)
        return yield* Effect.fail(
          new CoreError("bad_response", "a next page without its cursor")
        );
      const first: Page = {
        items: data.map((c) => this.#noted(taskItem(c, workspace))),
        ...(page.has_more === undefined ? {} : { hasMore: page.has_more }),
        ...(page.next_cursor ? { nextCursor: page.next_cursor } : {}),
      };
      const kept = this.#keptList(account, workspace.id);
      if (
        !this.#putKept(account, workspace.id, {
          pages: refreshed(kept?.pages ?? [], first),
          readAt: ctx.now(),
        })
      )
        return;
      const state = this.#state(workspace.id);
      state.live = true;
      delete state.error;
      delete state.errorStatus;
      delete state.provisioning;
      state.retry = 0;
      this.#invalidate();
      const archivedIds = new Set<string>();
      for (const conversation of data) {
        if (conversation.status === "archived") archivedIds.add(conversation.id);
      }
      this.onListChanged?.(
        workspace.id,
        archivedIds.size > 0 ? archivedIds : undefined,
        streamed
      );
      this.#stream(account, workspace);
    }).pipe(
      Effect.tapError((error) =>
        Effect.sync(() => {
          if (account.closed) return;
          const state = this.#state(wanted);
          if (error.code === PROVISIONING) {
            // Not ready yet: the list stays loading and is read again after the server's wait.
            delete state.error;
            delete state.errorStatus;
            state.provisioning = true;
            this.#invalidate();
            this.#later(wanted, provisioningWaitMs(error.detail));
            return;
          }
          delete state.provisioning;
          state.error = listErrorCode(error);
          // Only a refusal carries its status: a 2xx the core could not read is a protocol mismatch, and no answer
          // has none.
          if (
            state.error !== "network_unavailable" &&
            error.status !== undefined &&
            error.status >= 400
          )
            state.errorStatus = error.status;
          else delete state.errorStatus;
          this.#invalidate();
          if (!streamed) {
            const delay = RETRY_MS[Math.min(state.retry, RETRY_MS.length - 1)]!;
            state.retry++;
            this.#later(wanted, delay);
          }
        })
      )
    );
    return ctx.scheduler.ask(API_LANE, key, priority, read);
  }

  /** A read after `ms`, kept while a topic shows the workspace (gone with the last of them). */
  #later(workspace: string, ms: number): void {
    const account = this.#ctx.session.current();
    if (!account || !this.#shown(account, workspace)) return;
    this.#keepFor(
      workspace,
      Effect.sleep(ms).pipe(
        Effect.andThen(this.#refresh(account, workspace, Priority.background, [])),
        Effect.ignore
      )
    );
  }

  /** Whether a live topic shows the workspace's list. */
  #shown(account: Account, workspace: string): boolean {
    return this.#ctx.kernel.store
      .liveTopics()
      .some(
        (t) =>
          t.topic === "tasks" && this.#workspaceOf(account, t.workspace) === workspace
      );
  }

  /** The scope of what keeps a workspace's list current: one per workspace, not one per topic. */
  static #keptOf(workspace: string): Topic {
    return { topic: "tasks", workspace, kept: "1" };
  }

  /** Runs `work` in the workspace's own scope: it lives while any topic shows the workspace. */
  #keepFor(workspace: string, work: Effect.Effect<unknown, unknown>): void {
    this.#keptWorkspaces.add(workspace);
    this.#kept.run(Tasks.#keptOf(workspace), work);
  }

  /** Ends what kept a workspace's list current once no topic shows the workspace any more. */
  #settleKept(): void {
    const account = this.#ctx.session.current();
    for (const workspace of this.#keptWorkspaces) {
      if (account && this.#shown(account, workspace)) continue;
      this.#keptWorkspaces.delete(workspace);
      this.#kept.stop(Tasks.#keptOf(workspace));
    }
  }

  #get<T>(
    account: Account,
    path: string,
    schema: import("zod").ZodType<T>
  ): Effect.Effect<T, CoreError> {
    const held = this.#etags.get(path);
    return this.#ctx.api.get(account, path, schema, held?.etag, TIMEOUT_MS).pipe(
      Effect.flatMap((answer) => {
        if (answer.notModified)
          return held
            ? Effect.succeed(held.value as T)
            : Effect.fail(new CoreError("bad_response", "304 without a kept answer"));
        if (answer.etag) {
          if (this.#etags.size >= 64)
            this.#etags.delete(this.#etags.keys().next().value!);
          this.#etags.set(path, { etag: answer.etag, value: answer.value });
        }
        return Effect.succeed(answer.value);
      })
    );
  }

  /** The next page of a workspace's list, after what is kept. */
  #more(account: Account, wanted: string): Effect.Effect<void, CoreError> {
    const ctx = this.#ctx;
    return Effect.gen({ self: this }, function* () {
      const workspace = this.#known(account).find((w) => w.id === wanted);
      const kept = this.#keptList(account, wanted);
      const cursor = kept?.pages.at(-1)?.nextCursor;
      if (!workspace || !kept || !cursor) return;
      const path = `${route`/v1/comma/groups/${workspace.group_id}/conversations`}?archive=include&limit=${LIMIT}&cursor=${encodeURIComponent(cursor)}`;
      const page = yield* ctx.api.request(
        account,
        "GET",
        path,
        taskPageSchema(taskConversationSchema),
        undefined,
        TIMEOUT_MS
      );
      const next: Page = {
        items: page.data.map((c) => this.#noted(taskItem(c, workspace))),
        ...(page.has_more === undefined ? {} : { hasMore: page.has_more }),
        ...(page.next_cursor ? { nextCursor: page.next_cursor } : {}),
      };
      // The list moved on meanwhile (read again from its start): this page is not its next one any more.
      if (this.#keptList(account, wanted)?.pages.at(-1)?.nextCursor !== cursor) return;
      this.#putKept(account, wanted, {
        pages: appended(kept.pages, next),
        readAt: kept.readAt,
      });
      this.#invalidate();
    }).pipe(
      // Said as the list says it (its error codes), for the page that asked.
      Effect.mapError(
        (error) => new CoreError(listErrorCode(error), error.message, error.status)
      ),
      (read) =>
        ctx.scheduler.ask(
          API_LANE,
          `${account.dbName}:${doc(wanted)}:more`,
          Priority.asked,
          read
        )
    );
  }

  /**
   * Keeps the workspace's group's event stream open while any topic shows the list: each change it says reads the
   * list again. The stream is the workspace's, not one topic's: the Inbox closing leaves Home's list current.
   */
  #stream(account: Account, workspace: TaskWorkspace): void {
    const state = this.#state(workspace.id);
    if (state.streaming === workspace.group_id) return;
    if (!this.#shown(account, workspace.id)) return;
    state.streaming = workspace.group_id;
    const ctx = this.#ctx;
    // `with=`: the stream also says when the group's stations changed their Tasks (station-tasks.ts), to the
    // workspace's owner when a request to it came or was withdrawn (task-requests.ts), and in a team workspace when its
    // org profile or members changed (team-workspaces.ts).
    const resolved = this.#workspaces.resolveForAccount(account, workspace.id, {
      strict: true,
    });
    const capabilities = getWorkspaceCapabilities(resolved);
    const swarm = capabilities.has("cftSwarmRequests");
    const team = capabilities.has("orgSettings");
    const path = `${route`/v1/comma/groups/${workspace.group_id}/conversations/events`}?with=station_tasks,task_requests${swarm ? ",swarm_task_requests" : ""}${team ? ",team_colleagues,team_org" : ""}`;
    let lastVersion: string | undefined;
    let backoff = 0;
    /** When the stream open now opened: one that stayed up `STREAM_STEADY_MS` starts the wait over. */
    let openedAt: number | undefined;
    const once = Effect.scoped(
      Effect.gen({ self: this }, function* () {
        const body = yield* ctx.api.stream(account, path);
        openedAt = ctx.now();
        yield* readEvents(body, (value) =>
          Effect.gen({ self: this }, function* () {
            if (
              swarm &&
              typeof value === "object" &&
              value !== null &&
              "type" in value &&
              value.type === "swarm_task_requests_invalidated"
            ) {
              this.onTaskRequestsChanged?.(workspace.id);
              return;
            }
            const event = taskListEventSchema.safeParse(value);
            if (!event.success)
              return yield* Effect.fail(
                new CoreError("bad_response", "an event outside the list's contract")
              );
            if (event.data.group_id !== workspace.group_id)
              return yield* Effect.fail(
                new CoreError("bad_response", "an event of another group")
              );
            if (event.data.type === "station_tasks_invalidated") {
              this.onStationTasksChanged?.(workspace.id);
              return;
            }
            if (event.data.type === "task_requests_invalidated") {
              this.onTaskRequestsChanged?.(workspace.id);
              return;
            }
            if (event.data.type === "team_colleagues_invalidated") {
              this.onTeamColleaguesChanged?.(workspace.id);
              return;
            }
            if (event.data.type === "team_org_invalidated") {
              this.#workspaces.orgChanged();
              return;
            }
            // A (re)connected stream starts with a resync: a request, member, or org hint sent while it was down is
            // lost, so they are read again too.
            if (event.data.type === "conversation_list_resync_required") {
              this.onTaskRequestsChanged?.(workspace.id);
              if (team) {
                this.onTeamColleaguesChanged?.(workspace.id);
                this.#workspaces.orgChanged();
              }
            }
            if (
              event.data.type !== "conversation_list_resync_required" &&
              event.data.version === lastVersion
            )
              return;
            lastVersion = event.data.version;
            // A version is only a hint: a read that does not settle starts the stream again, whose resync replays it.
            const read = yield* Effect.result(
              this.#refresh(account, workspace.id, Priority.shown, [], true)
            );
            if (Result.isFailure(read)) return yield* Effect.fail(read.failure);
          })
        );
      })
    );
    this.#keepFor(
      workspace.id,
      Effect.gen(function* () {
        for (;;) {
          const ended = yield* Effect.result(once);
          if (account.closed) return;
          // An end the server chose waits too: a stream that keeps ending at once must not spin.
          if (Result.isFailure(ended)) lastVersion = undefined;
          // Each open says resync, which reads the list and the requests again: one that ends at once waits longer.
          if (openedAt !== undefined && ctx.now() - openedAt >= STREAM_STEADY_MS)
            backoff = 0;
          openedAt = undefined;
          yield* Effect.sleep(RETRY_MS[Math.min(backoff, RETRY_MS.length - 1)]!);
          backoff++;
        }
      }).pipe(Effect.ensuring(Effect.sync(() => void delete state.streaming)))
    );
  }

  #value(topic: Topic): ProductInboxListResult | null {
    const account = this.#ctx.session.current();
    if (!account)
      return {
        items: [],
        source: "unavailable",
        errorCode: "session_product_lease_unavailable",
      };
    const workspaces = this.#known(account);
    const workspace = this.#workspaceOf(account, topic.workspace);
    const state = this.#state(workspace);
    const kept = workspace ? this.#keptList(account, workspace) : undefined;
    const hosted =
      topic.hosted === "1" && workspace && this.hosted
        ? this.hosted.items(account, workspace)
        : [];
    const base = {
      ...(workspace ? { activeWorkspaceId: workspace } : {}),
      ...(workspaces.length > 0 ? { workspaces } : {}),
    };
    const failed = state.error
      ? {
          errorCode: state.error,
          ...(state.errorStatus === undefined
            ? {}
            : { errorStatus: state.errorStatus }),
        }
      : {};
    if (!kept) {
      if (state.error) return { ...base, ...failed, items: [], source: "error" };
      // A workspace still being set up has no list yet: loading, as before its first read.
      if (state.provisioning) return null;
      if (state.live)
        return {
          ...base,
          items: hosted.map(withStatus),
          lastSyncedAt: this.#ctx.now(),
          source: "live-sync",
        };
      // Nothing kept and nothing read yet: still loading. An empty list here
      // would show "no Tasks" and then animate every card in as new.
      return null;
    }
    const last = kept.pages.at(-1);
    return {
      ...base,
      ...failed,
      ...(last?.hasMore === undefined ? {} : { hasMore: last.hasMore }),
      items: among(this.#staged(kept.pages.flatMap((page) => page.items)), hosted).map(
        withStatus
      ),
      lastSyncedAt: kept.readAt,
      ...(last?.hasMore && last.nextCursor ? { nextCursor: last.nextCursor } : {}),
      source: state.live && !state.error ? "live-sync" : "cache",
    };
  }

  /** The list with the changes people made that the server does not show yet; a stage it shows (or outran) ends. */
  #staged(items: ProductInboxItem[]): ProductInboxItem[] {
    if (this.#stages.size === 0) return items;
    const byTask = new Map(
      items.map((item) => [`${item.groupId}\n${item.conversationId}`, item])
    );
    const shown = new Map<string, { status: string; pending: boolean }>();
    for (const [id, stage] of this.#stages) {
      const item = byTask.get(`${stage.groupId}\n${stage.conversationId}`);
      if (!item) {
        if (stage.settled) this.#stages.delete(id);
        continue;
      }
      if (
        item.status === stage.status ||
        (stage.version !== undefined && (item.archiveVersion ?? 0) > stage.version)
      ) {
        this.#stages.delete(id);
        continue;
      }
      shown.set(item.id, { status: stage.status, pending: !stage.settled });
    }
    return shown.size === 0
      ? items
      : items.map((item) => {
          const next = shown.get(item.id);
          return next ? staged(item, next.status, next.pending) : item;
        });
  }
}
