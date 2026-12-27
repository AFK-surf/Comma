// Collaborative Tasks another person hosts (`Comma.Collaborations` on the server): the account's invites and the Tasks
// it is a member of. Read while a surface shows them and after each answer; nothing is written to the device.
// Each workspace's domain has its own list (`?workspace_id=`): a surface shows the active workspace's list only, so
// a Personal invite never shows in a Team workspace and the other way round.
//
// Bounds: one read of at most 100 rows per shown topic, per answer and per switch of the active workspace; each
// answer is one request. One list is kept per workspace the account opened (a handful).
import { lazySchema } from "@comma/chat-contract";
import { CoreError, Priority, share, type Topic, type Value } from "@comma/core-kernel";
import { Effect, Option, Result } from "effect";
import { z } from "zod";
import { route } from "./api.ts";
import {
  COLLABORATION_MAX_ADDED_PEOPLE,
  type Collaboration,
  type CollaborationMember,
  type CollaborationMembership,
  type CollaborationsValue,
  type TaskDocImportAccess,
} from "./contract.ts";
import { API_LANE, type Ctx, Live } from "./ctx.ts";
import type { TaskRef } from "./task-ref.ts";
import type { Workspaces } from "./workspaces.ts";

const personSchema = lazySchema(() =>
  z
    .object({
      id: z.string(),
      name: z.string().nullable(),
      email: z.string().nullable().default(null),
      avatar_id: z.string().nullable().optional(),
    })
    .strip()
);

const memberSchema = lazySchema(() =>
  z
    .object({
      /** The seat's id: what the host's resend names. */
      id: z.string().optional(),
      person: personSchema.nullable(),
      /** The host's view of a seat no account took yet: the address it invited. */
      invited_email: z.string().max(254).optional(),
      /** The name a guest gave when they joined by the emailed link without an account. */
      guest_name: z.string().nullable().optional(),
      /** When the emailed link of a seat no account took stops opening (ISO 8601). */
      invite_expires_at: z.string().nullable().optional(),
      status: z.enum(["invited", "active", "declined", "left", "removed"]),
    })
    .strip()
);

const membershipSchema = lazySchema(() =>
  z
    .object({
      open: z.boolean(),
      limit: z.number().int().nonnegative(),
      count: z.number().int().nonnegative(),
    })
    .strip()
);

/** A hosted Task's people as `GET` and `POST …/members` answer them. */
const rosterSchema = lazySchema(() =>
  z
    .object({ data: z.array(memberSchema), membership: membershipSchema.optional() })
    .strip()
);

const membersKey = (topic: Topic) => `${String(topic.workspace)}/${String(topic.task)}`;

export const collaborationSchema = lazySchema(() =>
  z
    .object({
      id: z.string(),
      status: z.enum(["invited", "active"]),
      title: z.string(),
      task: z
        .object({ id: z.string(), group_id: z.string(), workspace_id: z.string() })
        .strip(),
      host: personSchema.nullable(),
      members: z.array(memberSchema),
      member_count: z.number().int().nonnegative().optional(),
      invited_at: z.number().nullable(),
      task_status: z.string().nullable().optional(),
    })
    .strip()
);

const empty: CollaborationsValue = { items: null, error: false };

/**
 * The Tasks a core's account is an active member of, but does not host: their transcript is read and written through
 * the member routes (`/v1/comma/collaborations/:group/:task`), never the host's Group routes.
 */
const memberTasks = new WeakMap<Ctx, ReadonlySet<string>>();
/** The host Groups of those Tasks: the account's own Groups are never among them. */
const memberGroups = new WeakMap<Ctx, ReadonlySet<string>>();

/**
 * The Tasks together the account hosts, as its Task lists name them (`together`), each with the Workspace whose list
 * named it: the Task lives in a collaboration Group of its own, not that Workspace's Group.
 */
const hostedTogether = new WeakMap<Ctx, Map<string, string>>();

const taskKey = ({ groupId, conversationId }: TaskRef) =>
  JSON.stringify([groupId, conversationId]);

/** Workspace `workspace`'s Task list says the account hosts this Task together. */
export function noteHostedTogether(ctx: Ctx, task: TaskRef, workspace: string) {
  let hosted = hostedTogether.get(ctx);
  if (!hosted) hostedTogether.set(ctx, (hosted = new Map()));
  hosted.set(taskKey(task), workspace);
}

/** A Task together that the account hosts or joined keeps its files in its own folder. */
export function isTaskTogether(ctx: Ctx, task: TaskRef): boolean {
  const key = taskKey(task);
  return (
    memberTasks.get(ctx)?.has(key) === true ||
    hostedTogether.get(ctx)?.has(key) === true
  );
}

/** Each core's reader of its account's memberships, for the chat API to wait on before it names a Task's route. */
const readers = new WeakMap<Ctx, (force?: boolean) => Effect.Effect<void>>();
/** Each core's workspace registry, so own-workspace group requests skip waiting on collaborations. */
const workspaceRegistries = new WeakMap<Ctx, Workspaces>();

/**
 * Settles once the account's memberships for the active workspace were read at least once, so a Task opened first
 * (a deep link, a reload, or after switching workspaces) goes to the right route. A failed read settles too: the
 * Group's route then answers as it would.
 * When `groupId` is already one of the account's own workspace groups, it can never be a member collaboration group,
 * so no network wait is needed.
 */
export function membershipsKnown(ctx: Ctx, groupId?: string): Effect.Effect<void> {
  if (groupId) {
    const account = ctx.session.current();
    const ownGroups = account ? workspaceRegistries.get(ctx)?.list(account) : null;
    if (ownGroups?.some((w) => w.group_id === groupId)) return Effect.void;
  }
  return readers.get(ctx)?.(false) ?? Effect.void;
}

/**
 * A member route of Task `conversation` answered that the Task is not there (404): the account left it or was taken
 * out, so its memberships are read again and the Task's view learns it at once. Any other Task is left alone.
 */
export function memberRouteGone(ctx: Ctx, task: TaskRef): Effect.Effect<void> {
  if (!memberTasks.get(ctx)?.has(taskKey(task))) return Effect.void;
  return readers.get(ctx)?.(true) ?? Effect.void;
}

/** The base path of a Task's transcript: a member's own route for a Task they joined, else the Group's. */
export function conversationBasePath(ctx: Ctx, task: TaskRef): string {
  return memberTasks.get(ctx)?.has(taskKey(task))
    ? collaborationTaskPath(task)
    : groupConversationPath(task);
}

/** The host's Group route, used for Task operations that only the host can perform. */
export function groupConversationPath({ groupId, conversationId }: TaskRef): string {
  return route`/v1/comma/groups/${groupId}/conversations/${conversationId}`;
}

/** A Task together's route, also used for its folder by hosts and members. */
export function collaborationTaskPath({ groupId, conversationId }: TaskRef): string {
  return route`/v1/comma/collaborations/${groupId}/${conversationId}`;
}

/**
 * Whether a Task's `/uploads/<name>` whiteboard asset belongs to a foreign host Group (cross-workspace
 * collaborator), so reads must go through `/v1/comma/collaborations/:group/:task/whiteboard/uploads/:name`
 * instead of the host's `/v1/comma/groups/:group/uploads/:name`.
 */
export function isCollaboratorWhiteboardUpload(
  ctx: Ctx,
  task: TaskRef,
  activeWorkspaceId?: () => string | undefined
): boolean {
  const key = taskKey(task);
  if (memberTasks.get(ctx)?.has(key)) return true;
  if (hostedTogether.get(ctx)?.has(key)) return false;
  const account = ctx.session.current();
  const workspaces = workspaceRegistries.get(ctx);
  if (!account || !workspaces) return false;
  const activeWs = workspaces.resolve(activeWorkspaceId?.() ?? "").workspace;
  if (!activeWs) return false;
  if (activeWs.groupId === task.groupId) return false;
  const ownGroups = workspaces.list(account);
  if (ownGroups?.some((w) => w.group_id === task.groupId)) return false;
  return true;
}

export class Collaborations {
  readonly #ctx: Ctx;
  readonly #live: Live;
  readonly #workspaces: Workspaces;
  /** Each workspace's list, by the workspace it was read for. */
  readonly #shown = new Map<string, CollaborationsValue>();
  /** The workspace the shown topics were last computed for. */
  #active: string | null = null;
  /** A read found no workspace to ask for: the next known one is read. */
  #awaitingWorkspace = false;
  /**
   * The server's default (Personal) list, read only to route a Task opened before the workspaces were known; never
   * shown.
   */
  #unscoped: readonly Collaboration[] = [];
  #unscopedKnown = false;
  readonly #members = new Map<string, CollaborationMember[]>();
  readonly #membership = new Map<string, CollaborationMembership>();
  #accountKey: string | null = null;
  /** Bumped on every membership mutation or account switch so older in-flight GETs cannot overwrite newer state. */
  #mutationEpoch = 0;

  constructor(ctx: Ctx, workspaces: Workspaces) {
    this.#ctx = ctx;
    this.#workspaces = workspaces;
    this.#live = new Live(ctx.runner);
    readers.set(ctx, (force = false) => this.#readForRoutes(force));
    workspaceRegistries.set(ctx, workspaces);
    // The host's Group routes of a Task the account joined are the host's: the panels a Task view opens (its files,
    // labels, suggestions, the Group's change feed) are refused here, not asked of a server that refuses them.
    ctx.api.refuse((path) => {
      const groups = memberGroups.get(ctx);
      if (!groups || !path.startsWith("/v1/comma/groups/")) return false;
      const group = decodeURIComponent(
        path.slice("/v1/comma/groups/".length).split(/[/?]/)[0] ?? ""
      );
      return groups.has(group);
    });
    const { kernel } = ctx;
    kernel.source("collaborations", {
      start: (topic) => this.#live.run(topic, this.#load()),
      stop: (topic) => this.#live.stop(topic),
      compute: (): Value => {
        const active = this.#activeWorkspace();
        return { ok: (active && this.#shown.get(active)) || empty };
      },
    });
    ctx.session.onChange(() => {
      const key = ctx.session.accountKey();
      if (key === this.#accountKey) return;
      this.#accountKey = key;
      this.#mutationEpoch += 1;
      this.#shown.clear();
      this.#active = null;
      this.#awaitingWorkspace = false;
      this.#unscoped = [];
      this.#unscopedKnown = false;
      memberTasks.delete(ctx);
      memberGroups.delete(ctx);
      this.#invalidate();
    });
    // The active workspace switched (or the list arrived): the shown lists show the new workspace's at once (what
    // was read for it before, else nothing yet) and read it.
    workspaces.onChange(() => {
      const active = this.#activeWorkspace();
      if (active === this.#active) return;
      const switched = this.#active !== null || this.#awaitingWorkspace;
      this.#active = active;
      this.#invalidate();
      // The first list a shown topic waits on is read by that topic's own start.
      if (!switched || !active) return;
      this.#awaitingWorkspace = false;
      for (const topic of this.#topics()) this.#live.run(topic, this.#load(false));
    });
    // The people of a Task the account hosts, read when its details show: one indexed read per Task opened.
    kernel.source("taskMembers", {
      start: (topic) => this.#live.run(topic, this.#loadMembers(topic)),
      stop: (topic) => {
        this.#live.stop(topic);
        this.#members.delete(membersKey(topic));
        this.#membership.delete(membersKey(topic));
      },
      compute: (topic): Value => ({
        ok: {
          members: this.#members.get(membersKey(topic)) ?? null,
          membership: this.#membership.get(membersKey(topic)) ?? null,
        },
      }),
    });
    kernel.calls({
      // The people of a hosted Task read again: the Task view asks on each change of its conversation (a member who
      // joined writes, the Worker answers), so their standing follows without a poll.
      "taskMembers.refresh": {
        run: (p) => {
          const task = (p as { task?: unknown } | null)?.task;
          return Effect.forEach(
            ctx.kernel.store
              .liveTopics()
              .filter((topic) => topic.topic === "taskMembers" && topic.task === task),
            (topic) => this.#loadMembers(topic)
          ).pipe(Effect.as(null));
        },
      },
      "collaborations.remove": {
        doing: true,
        run: (p) => {
          const given = (p ?? {}) as Record<string, unknown>;
          const [workspace, task, person] = (
            ["workspace", "task", "person"] as const
          ).map((key) => {
            const value = given[key];
            if (typeof value !== "string" || value === "")
              throw CoreError.invalid(`${key} is required`);
            return value;
          }) as [string, string, string];
          return ctx.session.account().pipe(
            Effect.flatMap((account) =>
              ctx.api.request(
                account,
                "DELETE",
                route`/v1/comma/workspaces/${workspace}/collaborations/${task}/members/${person}`,
                z.object({ removed: z.boolean() }).strip()
              )
            ),
            Effect.tap(() =>
              Effect.forEach(
                ctx.kernel.store
                  .liveTopics()
                  .filter(
                    (topic) => topic.topic === "taskMembers" && topic.task === task
                  ),
                (topic) => this.#loadMembers(topic)
              )
            ),
            Effect.as(null)
          );
        },
      },
      // The host adds people after the Task started; the answer is its people as they are now, shown at once.
      "collaborations.add": {
        doing: true,
        run: (p) => {
          const given = (p ?? {}) as Record<string, unknown>;
          const [workspace, task] = (["workspace", "task"] as const).map((key) => {
            const value = given[key];
            if (typeof value !== "string" || value === "")
              throw CoreError.invalid(`${key} is required`);
            return value;
          }) as [string, string];
          const people = given.people;
          if (
            !Array.isArray(people) ||
            people.length === 0 ||
            people.length > COLLABORATION_MAX_ADDED_PEOPLE ||
            people.some((id) => typeof id !== "string" || id === "")
          )
            throw CoreError.invalid(
              `people is 1 to ${COLLABORATION_MAX_ADDED_PEOPLE} user ids`
            );
          return ctx.session.account().pipe(
            Effect.flatMap((account) =>
              ctx.api.request(
                account,
                "POST",
                route`/v1/comma/workspaces/${workspace}/collaborations/${task}/members`,
                rosterSchema,
                { people }
              )
            ),
            Effect.tap((roster) =>
              Effect.sync(() => {
                for (const live of ctx.kernel.store
                  .liveTopics()
                  .filter(
                    (topic) =>
                      topic.topic === "taskMembers" &&
                      topic.task === task &&
                      topic.workspace === workspace
                  ))
                  this.#keepRoster(live, roster);
              })
            ),
            Effect.as(null)
          );
        },
      },
      // The host sends a seat given by email a fresh link (the last one may have expired): it counts toward the
      // host's invite emails of the day, as starting a Task does.
      "collaborations.resend": {
        doing: true,
        run: (p) => {
          const given = (p ?? {}) as Record<string, unknown>;
          const [workspace, task, member] = (
            ["workspace", "task", "member"] as const
          ).map((key) => {
            const value = given[key];
            if (typeof value !== "string" || value === "")
              throw CoreError.invalid(`${key} is required`);
            return value;
          }) as [string, string, string];
          return ctx.session.account().pipe(
            Effect.flatMap((account) =>
              ctx.api.request(
                account,
                "POST",
                route`/v1/comma/workspaces/${workspace}/collaborations/${task}/members/${member}/resend`,
                z.object({ id: z.string() }).strip()
              )
            ),
            Effect.tap(() =>
              Effect.forEach(
                ctx.kernel.store
                  .liveTopics()
                  .filter(
                    (topic) => topic.topic === "taskMembers" && topic.task === task
                  ),
                (topic) => this.#loadMembers(topic)
              )
            ),
            Effect.as(null)
          );
        },
      },
      "collaborations.refresh": { run: () => this.#load().pipe(Effect.as(null)) },
      // Only a Team Workspace's Task together takes document snapshots: a personal one never offers it.
      "collaborations.docImportAccess": {
        run: (p) => {
          const given = (p ?? {}) as { group?: unknown; task?: unknown };
          if (typeof given.group !== "string" || given.group === "")
            throw CoreError.invalid("group is required");
          if (typeof given.task !== "string" || given.task === "")
            throw CoreError.invalid("task is required");
          const task = { groupId: given.group, conversationId: given.task };
          return membershipsKnown(ctx).pipe(
            Effect.map((): TaskDocImportAccess | null => {
              const scope = this.teamImportScope(task);
              return scope ? { host: scope.host } : null;
            })
          );
        },
      },
      "collaborations.answer": {
        doing: true,
        run: (p) => {
          const id = (p as { id?: unknown } | null)?.id;
          const answer = (p as { answer?: unknown } | null)?.answer;
          if (typeof id !== "string" || id === "")
            throw CoreError.invalid("id is required");
          if (answer !== "accept" && answer !== "decline" && answer !== "leave")
            throw CoreError.invalid("answer is accept, decline or leave");
          return ctx.session.account().pipe(
            Effect.flatMap((account) =>
              ctx.api.request(
                account,
                "POST",
                route`/v1/comma/collaborations/${id}/${answer}`,
                z.object({ id: z.string(), status: z.string() }).strip()
              )
            ),
            Effect.tap(() =>
              Effect.sync(() => {
                this.#mutationEpoch += 1;
                if (answer === "leave" || answer === "decline") {
                  this.#drop(id);
                }
              })
            ),
            Effect.tap(() => this.#load()),
            Effect.as(null)
          );
        },
      },
    });
  }

  /** The Task of a membership the account holds, by its id: a member reads it through `/v1/comma/collaborations`. */
  memberTask(task: TaskRef): Collaboration | undefined {
    const known = (item: Collaboration) =>
      item.status === "active" &&
      item.task.group_id === task.groupId &&
      item.task.id === task.conversationId;
    for (const shown of this.#shown.values()) {
      const found = shown.items?.find(known);
      if (found) return found;
    }
    return this.#unscoped.find(known);
  }

  /**
   * Where the person imports read-only snapshots (repositories, Feishu or Lark documents) into Task `task` from: a Task
   * together of a Team Workspace, the one the person hosts (named by that Workspace's Task list) or joined in their Team
   * Workspace's list. Their own Team Workspace and whether they host it; null for any other Task (a personal
   * Workspace's Task together has none).
   */
  teamImportScope(task: TaskRef): { workspace: string; host: boolean } | null {
    const account = this.#ctx.session.current();
    const list = account ? this.#workspaces.list(account) : null;
    if (!list || !isTaskTogether(this.#ctx, task)) return null;
    const hosting = hostedTogether.get(this.#ctx)?.get(taskKey(task));
    if (hosting !== undefined) {
      const own = list.find((workspace) => workspace.id === hosting);
      return own?.kind === "team" ? { workspace: own.id, host: true } : null;
    }
    const joined = (item: Collaboration) =>
      item.status === "active" &&
      item.task.group_id === task.groupId &&
      item.task.id === task.conversationId;
    for (const [workspace, shown] of this.#shown) {
      if (!shown.items?.some(joined)) continue;
      const mine = list.find((candidate) => candidate.id === workspace);
      return mine?.kind === "team" ? { workspace, host: false } : null;
    }
    return null;
  }

  /** The workspace the app works in now; null before the list was read. */
  #activeWorkspace(): string | null {
    const account = this.#ctx.session.current();
    return account
      ? (this.#workspaces.resolveForAccount(account, "")?.id ?? null)
      : null;
  }

  #topics(): Topic[] {
    return this.#ctx.kernel.store
      .liveTopics()
      .filter((topic) => topic.topic === "collaborations");
  }

  #loadMembers(topic: Topic): Effect.Effect<void> {
    const ctx = this.#ctx;
    return Effect.gen({ self: this }, function* () {
      const account = yield* ctx.session.account().pipe(Effect.option);
      if (Option.isNone(account)) return;
      const read = yield* ctx.api
        .request(
          account.value,
          "GET",
          route`/v1/comma/workspaces/${String(topic.workspace)}/collaborations/${String(topic.task)}/members`,
          rosterSchema
        )
        .pipe(Effect.result);
      if (Result.isSuccess(read)) this.#keepRoster(topic, read.success);
      else if (read.failure.status === 403 || read.failure.status === 404) {
        this.#members.set(membersKey(topic), []);
        this.#membership.delete(membersKey(topic));
        ctx.kernel.store.invalidate(topic);
      }
    });
  }

  /** A hosted Task's people as the server answered them, kept for its topic. */
  #keepRoster(
    topic: Topic,
    roster: { data: unknown[]; membership?: CollaborationMembership | undefined }
  ): void {
    const key = membersKey(topic);
    this.#members.set(key, roster.data as CollaborationMember[]);
    if (roster.membership) this.#membership.set(key, roster.membership);
    else this.#membership.delete(key);
    this.#ctx.kernel.store.invalidate(topic);
  }

  #invalidate(): void {
    for (const topic of this.#topics()) this.#ctx.kernel.store.invalidate(topic);
  }

  #drop(id: string): void {
    let changed = false;
    for (const [workspace, shown] of this.#shown) {
      if (!shown.items?.some((item) => item.id === id)) continue;
      this.#shown.set(
        workspace,
        share(shown, {
          items: shown.items.filter((item) => item.id !== id),
          error: shown.error,
        })
      );
      changed = true;
    }
    if (this.#unscoped.some((item) => item.id === id)) {
      this.#unscoped = this.#unscoped.filter((item) => item.id !== id);
      changed = true;
    }
    if (changed) {
      this.#noteMemberships();
      this.#invalidate();
    }
  }

  /**
   * One read of the active workspace's list; a failed read keeps what that workspace had and says so. Without a
   * workspace (its list cannot be read) nothing is asked: the server's default domain is Personal's, which a Team
   * workspace must never show.
   */
  #load(askWorkspaces = true): Effect.Effect<void> {
    return Effect.gen({ self: this }, function* () {
      const ctx = this.#ctx;
      const account = yield* ctx.session.account().pipe(Effect.option);
      if (Option.isNone(account)) return;
      const accountKey = ctx.session.accountKey();
      if (askWorkspaces && this.#workspaces.list(account.value) === null)
        yield* this.#workspaces.refresh(Priority.shown).pipe(Effect.ignore);
      const workspace =
        this.#workspaces.resolveForAccount(account.value, "")?.id ?? null;
      if (!workspace) {
        this.#awaitingWorkspace = true;
        return;
      }
      const epoch = this.#mutationEpoch;
      const ok = yield* ctx.scheduler
        .ask(
          API_LANE,
          `${account.value.dbName}:collaborations:${workspace}:${epoch}`,
          Priority.shown,
          ctx.api
            .request(
              account.value,
              "GET",
              route`/v1/comma/collaborations?workspace_id=${workspace}`,
              z.object({ data: z.array(collaborationSchema) }).strip()
            )
            .pipe(
              Effect.tap((page) =>
                Effect.sync(() => {
                  // Another account signed in or a membership mutation landed while the list was read.
                  if (
                    ctx.session.accountKey() !== accountKey ||
                    this.#mutationEpoch !== epoch
                  )
                    return;
                  const was = this.#shown.get(workspace) ?? empty;
                  // Read again whole: what did not change stays as it was (keep.ts).
                  this.#shown.set(
                    workspace,
                    share(was, { items: page.data as Collaboration[], error: false })
                  );
                  this.#noteMemberships();
                  this.#invalidate();
                })
              ),
              Effect.asVoid
            )
        )
        .pipe(
          Effect.as(true),
          Effect.orElseSucceed(() => false)
        );
      if (
        ok ||
        ctx.session.accountKey() !== accountKey ||
        this.#mutationEpoch !== epoch
      )
        return;
      const was = this.#shown.get(workspace) ?? empty;
      this.#shown.set(workspace, share(was, { items: was.items, error: true }));
      this.#invalidate();
    });
  }

  /**
   * What a Task's route waits on (`membershipsKnown`): resolves the workspaces first when not yet loaded so cold-start
   * deep links to Team collaborative tasks read the active Team workspace's list (`?workspace_id=`), falling back to
   * the server's default list only when workspaces cannot be loaded.
   */
  #readForRoutes(force = false): Effect.Effect<void> {
    return Effect.gen({ self: this }, function* () {
      const ctx = this.#ctx;
      const account = yield* ctx.session.account().pipe(Effect.option);
      if (Option.isNone(account)) return;
      if (this.#workspaces.list(account.value) === null) {
        yield* this.#workspaces.refresh(Priority.shown).pipe(Effect.ignore);
      }
      const workspace =
        this.#workspaces.resolveForAccount(account.value, "")?.id ?? null;
      if (workspace) {
        if (!force && this.#shown.get(workspace)?.items != null) return;
        return yield* this.#load(false);
      }
      if (!force && this.#unscopedKnown) return;
      const accountKey = ctx.session.accountKey();
      const epoch = this.#mutationEpoch;
      yield* ctx.scheduler
        .ask(
          API_LANE,
          `${account.value.dbName}:collaborations:unscoped:${epoch}`,
          Priority.shown,
          ctx.api
            .request(
              account.value,
              "GET",
              "/v1/comma/collaborations",
              z.object({ data: z.array(collaborationSchema) }).strip()
            )
            .pipe(
              Effect.tap((page) =>
                Effect.sync(() => {
                  if (
                    ctx.session.accountKey() !== accountKey ||
                    this.#mutationEpoch !== epoch
                  )
                    return;
                  this.#unscoped = page.data as Collaboration[];
                  this.#unscopedKnown = true;
                  this.#noteMemberships();
                })
              ),
              Effect.asVoid
            )
        )
        .pipe(Effect.ignore);
    });
  }

  /** The Tasks the account joined, in any workspace's domain: their transcripts go through the member routes. */
  #noteMemberships(): void {
    const active = [
      ...this.#unscoped,
      ...[...this.#shown.values()].flatMap((shown) => shown.items ?? []),
    ].filter((item) => item.status === "active");
    memberGroups.set(this.#ctx, new Set(active.map((item) => item.task.group_id)));
    memberTasks.set(
      this.#ctx,
      new Set(
        active.map(({ task }) =>
          taskKey({ groupId: task.group_id, conversationId: task.id })
        )
      )
    );
  }
}
