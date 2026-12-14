// A member's changes to a Task from a list (archiving and unarchiving, a new title, accepting its review, stopping it,
// pinning it), Settings › Archived tasks, and the Tasks pinned in a Group (`taskPins`).
//
// A person's archive leaves every list at once (a `tasks` stage) and only the server's answer decides whether it stays
// gone: refused, the Task comes back. An answer is a fact (the summary cache keeps it); the list in focus reads that
// Task again to reconcile. A conflict (409: the Task changed since the version the person saw) makes the cached facts
// stale and reads the Task again. One change at a time per Task.
//
// The archived list reads 50 Tasks a page (the server's `archive=only` list), the next page when asked; a Task
// unarchived here leaves it. Another change is one request whose answer is the Task's fact, which the list in focus
// reads again. The pins are read while a surface shows them, and again after a pin changes.
//
// Bounds: one archive request per Task in flight; a list read per page asked, the newest one's answer kept; each other
// change is one request, then one read of the Task; one pins read per change or surface shown (at most 100 pins).
import { lazySchema } from "@comma/chat-contract";
import { taskStatusBucket } from "@comma/i18n";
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
import { groupConversationPath } from "./collaborations.ts";
import type { TaskRef } from "./task-ref.ts";
import { route } from "./api.ts";
import { taskPageSchema, taskSummarySchema } from "./comma/schemas.ts";
import type {
  ArchivedTasksValue,
  TaskPinsValue,
  TaskSummary,
  TaskWorkspace,
} from "./contract.ts";
import { type Ctx, Live } from "./ctx.ts";
import type { HostedTasks } from "./hosted-tasks.ts";
import type { TaskSummaries } from "./task-summaries.ts";
import type { Tasks } from "./tasks.ts";
import type { Workspaces } from "./workspaces.ts";

const PAGE = 50;
const pinsSchema = lazySchema(() =>
  z.object({
    data: z
      .array(
        z
          .object({
            conversation: z.object({ id: z.string(), group_id: z.string() }).strip(),
          })
          .strip()
      )
      .max(100),
  })
);

type Shown = {
  workspace: TaskWorkspace | null;
  tasks: TaskSummary[];
  cursor: string | null;
  loading: boolean;
  error: string | null;
  /** Counts up per read: only the newest read's answer is kept. */
  reads: number;
};

const string = (raw: unknown, name: string, max = 256): string => {
  const v = (raw as Record<string, unknown> | null)?.[name];
  if (typeof v !== "string" || v === "" || v.length > max)
    throw CoreError.invalid(`${name} is required`);
  return v;
};

const keyOf = (topic: Topic) => String(topic.workspace ?? "");

/** `hosted` (newest change first) among `tasks`, kept in the server's order: each before the first that changed earlier. */
function among(tasks: TaskSummary[], hosted: TaskSummary[]): TaskSummary[] {
  if (hosted.length === 0) return tasks;
  const out: TaskSummary[] = [];
  let next = 0;
  for (const task of tasks) {
    while (
      next < hosted.length &&
      (hosted[next]!.updated_at ?? 0) > (task.updated_at ?? 0)
    )
      out.push(hosted[next++]!);
    out.push(task);
  }
  return [...out, ...hosted.slice(next)];
}

/** An archived Task with the bucket it was archived from, made once per Task. */
const archivedRow = madeOnce((task: TaskSummary) => ({
  ...task,
  archived_from_bucket: taskStatusBucket(task.archived_from_status ?? task.status, {
    loopState: task.loop?.state,
  }),
}));

export class TasksArchive {
  readonly #ctx: Ctx;
  readonly #tasks: Tasks;
  readonly #workspaces: Workspaces;
  readonly #summaries: TaskSummaries;
  readonly #live: Live;
  readonly #shown = new Map<string, Shown>();
  /** Each shown Group's pins, by group. */
  readonly #pins = new Map<string, TaskPinsValue>();
  /** The Tasks with an archive or unarchive in flight. */
  readonly #changing = new Set<string>();
  #accountKey: string | null = null;
  /** Tasks Comma's server does not keep: changed where they are kept. */
  hosted: HostedTasks | undefined;
  /** Told as soon as an archive is staged optimistically before the server answers. */
  onArchiveStaged: ((groupId: string, conversationId: string) => void) | undefined;
  /** Told once a staged archive settles (committed or rolled back). */
  onArchiveSettled:
    | ((groupId: string, conversationId: string, committed: boolean) => void)
    | undefined;
  /** Told once the server commits archiving or unarchiving a Task. */
  onArchiveChanged:
    | ((
        groupId: string,
        conversationId: string,
        action: "archive" | "unarchive"
      ) => void)
    | undefined;

  constructor(
    ctx: Ctx,
    tasks: Tasks,
    workspaces: Workspaces,
    summaries: TaskSummaries
  ) {
    this.#ctx = ctx;
    this.#tasks = tasks;
    this.#workspaces = workspaces;
    this.#summaries = summaries;
    this.#live = new Live(ctx.runner);
    const { kernel } = ctx;
    kernel.source("archivedTasks", {
      start: (topic) => {
        const key = keyOf(topic);
        const shown = TasksArchive.#empty();
        const account = ctx.session.current();
        if (account) {
          const ws = this.#tasks.workspace(account, key);
          const cached = ws
            ? account.doc<{
                workspace: TaskWorkspace;
                tasks: TaskSummary[];
                cursor: string | null;
              }>(`archivedTasks:${ws.group_id}`)?.value
            : undefined;
          if (ws && cached && cached.workspace.id === ws.id) {
            shown.workspace = cached.workspace;
            shown.tasks = cached.tasks;
            shown.cursor = cached.cursor;
            shown.loading = false;
          }
        }
        this.#shown.set(key, shown);
        // The workspace's station-hosted Tasks are kept current while it shows their archived ones.
        this.#live.run(
          topic,
          Effect.all(
            [this.#read(topic, false), this.hosted?.keep(topic) ?? Effect.void],
            {
              concurrency: "unbounded",
              discard: true,
            }
          )
        );
      },
      stop: (topic) => {
        this.#live.stop(topic);
        this.hosted?.stop(topic);
        this.#shown.delete(keyOf(topic));
      },
      compute: (topic): Value => ({ ok: this.#value(topic) }),
    });
    kernel.source("taskPins", {
      start: (topic) => {
        const group = String(topic.group);
        const cached = ctx.session.current()?.doc<string[]>(`taskPins:${group}`)?.value;
        this.#pins.set(
          group,
          cached ? { status: "ready", ids: cached } : { status: "loading", ids: [] }
        );
        this.#live.run(topic, this.#readPins(group));
        this.hosted?.showPins(group);
      },
      stop: (topic) => {
        this.#live.stop(topic);
        this.hosted?.hidePins(String(topic.group));
        this.#pins.delete(String(topic.group));
      },
      compute: (topic): Value => ({ ok: this.#pinsOf(String(topic.group)) }),
    });
    ctx.session.onChange(() => {
      const key = ctx.session.accountKey();
      if (key === this.#accountKey) return;
      this.#accountKey = key;
      this.#changing.clear();
      for (const group of this.#pins.keys()) {
        this.#pins.set(group, { status: "loading", ids: [] });
        this.#pinsChanged(group);
        ctx.runner.fork(this.#readPins(group));
      }
      for (const topic of this.#topics()) {
        this.#live.stop(topic);
        this.#shown.set(keyOf(topic), TasksArchive.#empty());
        kernel.store.invalidate(topic);
        this.#live.run(topic, this.#read(topic, false));
      }
    });
    kernel.calls({
      "tasks.archive": {
        doing: true,
        run: (p) => {
          const group = string(p, "group");
          const conversation = string(p, "conversation");
          const raw = p as { action?: unknown; version?: unknown };
          if (raw.action !== "archive" && raw.action !== "unarchive")
            throw CoreError.invalid("action is archive or unarchive");
          if (typeof raw.version !== "number" || !Number.isFinite(raw.version))
            throw CoreError.invalid("version is required");
          // One a station hosts is archived on its station, every list showing it so at once.
          if (this.hosted?.owns(conversation))
            return this.hosted
              .archive(group, conversation, raw.action === "archive")
              .pipe(Effect.as(true));
          return this.#change(
            { groupId: group, conversationId: conversation },
            raw.action,
            raw.version
          );
        },
      },
      "tasks.setStatus": {
        doing: true,
        run: (p) => {
          const group = string(p, "group");
          const conversation = string(p, "conversation");
          const raw = p as { status?: unknown; version?: unknown };
          if (raw.status !== "completed" && raw.status !== "cancelled")
            throw CoreError.invalid("status is completed or cancelled");
          if (typeof raw.version !== "number" || !Number.isFinite(raw.version))
            throw CoreError.invalid("version is required");
          if (this.hosted?.owns(conversation))
            throw CoreError.invalid("station-hosted tasks do not support setStatus");
          return this.#setStatus(
            { groupId: group, conversationId: conversation },
            raw.status,
            raw.version
          );
        },
      },
      "tasks.rename": {
        doing: true,
        run: (p) => {
          const title = string(p, "title", 400).trim();
          if (!title || title.length > 200)
            throw CoreError.invalid("title is at most 200 characters");
          const conversation = string(p, "conversation");
          if (this.hosted?.owns(conversation))
            return this.hosted
              .rename(string(p, "group"), conversation, title)
              .pipe(Effect.as(null));
          return this.#task(
            { groupId: string(p, "group"), conversationId: conversation },
            "PATCH",
            "",
            { title }
          );
        },
      },
      "tasks.accept": {
        doing: true,
        run: (p) => {
          const version = (p as { reviewVersion?: unknown } | null)?.reviewVersion;
          if (typeof version !== "number" || !Number.isInteger(version) || version <= 0)
            throw CoreError.invalid("reviewVersion is required");
          const conversation = string(p, "conversation");
          // One a station hosts is done on its station.
          if (this.hosted?.owns(conversation))
            return this.hosted
              .accept(string(p, "group"), conversation)
              .pipe(Effect.as(null));
          return this.#task(
            { groupId: string(p, "group"), conversationId: conversation },
            "POST",
            "/accept",
            { review_version: version }
          );
        },
      },
      "tasks.cancel": {
        doing: true,
        run: (p) => {
          const conversation = string(p, "conversation");
          if (this.hosted?.owns(conversation))
            return this.hosted
              .cancel(string(p, "group"), conversation)
              .pipe(Effect.as(null));
          return this.#task(
            { groupId: string(p, "group"), conversationId: conversation },
            "POST",
            "/cancel",
            {}
          );
        },
      },
      "tasks.pin": {
        doing: true,
        run: (p) => {
          const group = string(p, "group");
          const conversation = string(p, "conversation");
          const pinned = (p as { pinned?: unknown } | null)?.pinned === true;
          // One a station hosts is pinned on its station, for the person, as its chats are there.
          if (this.hosted?.owns(conversation))
            return this.hosted.pin(group, conversation, pinned).pipe(Effect.as(null));
          const shown = this.#pins.get(group);
          // Shown at once; the pins read again after the server answered say what holds.
          if (shown) {
            const ids = shown.ids.filter((id) => id !== conversation);
            this.#pins.set(group, {
              ...shown,
              ids: pinned ? [...ids, conversation] : ids,
            });
            this.#pinsChanged(group);
          }
          const path = `${route`/v1/comma/groups/${group}/conversations/${conversation}`}/pin`;
          return ctx.session.account().pipe(
            Effect.flatMap((account) =>
              ctx.api
                .request(
                  account,
                  pinned ? "PUT" : "DELETE",
                  path,
                  z.unknown(),
                  pinned ? {} : undefined
                )
                .pipe(
                  Effect.tap(() =>
                    Effect.sync(() => {
                      account.updateDoc<string[]>(
                        `taskPins:${group}`,
                        (prev) => {
                          const rest = prev.filter((id) => id !== conversation);
                          return pinned ? [...rest, conversation] : rest;
                        },
                        ctx.now()
                      );
                    })
                  )
                )
            ),
            Effect.ensuring(
              this.#pins.has(group) ? this.#readPins(group) : Effect.void
            ),
            Effect.as(null)
          );
        },
      },
      "archivedTasks.refresh": {
        run: (p) => this.#each(p, (topic) => this.#read(topic, false)),
      },
      "archivedTasks.more": {
        run: (p) => this.#each(p, (topic) => this.#read(topic, true)),
      },
    });
  }

  static #empty(): Shown {
    return {
      workspace: null,
      tasks: [],
      cursor: null,
      loading: true,
      error: null,
      reads: 0,
    };
  }

  #topics(): Topic[] {
    return this.#ctx.kernel.store
      .liveTopics()
      .filter((t) => t.topic === "archivedTasks");
  }

  #changed(key: string): void {
    for (const topic of this.#topics())
      if (keyOf(topic) === key) this.#ctx.kernel.store.invalidate(topic);
  }

  /** Runs `work` for the shown lists of `workspace` (all of them when it is not given). */
  #each(p: unknown, work: (topic: Topic) => Effect.Effect<void>): Effect.Effect<null> {
    const workspace = (p as { workspace?: unknown } | null)?.workspace;
    const topics = this.#topics().filter(
      (t) => typeof workspace !== "string" || keyOf(t) === workspace
    );
    return Effect.forEach(topics, work).pipe(Effect.as(null));
  }

  #change(
    task: TaskRef,
    action: "archive" | "unarchive",
    version: number
  ): Effect.Effect<boolean, CoreError> {
    const ctx = this.#ctx;
    const { groupId: group, conversationId: conversation } = task;
    const key = `${group}\u0000${conversation}`;
    return Effect.suspend(() => {
      if (this.#changing.has(key)) return Effect.succeed(false);
      this.#changing.add(key);
      // The person decided: every list stops showing the Task now, and the answer only decides whether it stays gone.
      const stage =
        action === "archive"
          ? this.#tasks.stage({
              ...task,
              status: "archived",
              version,
            })
          : undefined;
      if (stage !== undefined) this.onArchiveStaged?.(group, conversation);
      let settled = false;
      return ctx.session.account().pipe(
        Effect.flatMap((account) =>
          ctx.api.request(
            account,
            "POST",
            `${groupConversationPath(task)}/${action}`,
            taskSummarySchema,
            { expected_updated_at: version }
          )
        ),
        Effect.tap((committed) =>
          Effect.sync(() => {
            if (stage !== undefined) {
              settled = true;
              this.#tasks.settle(stage, true);
              this.onArchiveSettled?.(group, conversation, true);
            }
            this.#summaries.invalidate();
            this.#summaries.record(committed);
            if (action === "unarchive") {
              this.#ctx.session.current()?.updateDoc<{
                workspace: TaskWorkspace;
                tasks: TaskSummary[];
                cursor: string | null;
              }>(
                `archivedTasks:${group}`,
                (prev) => ({
                  ...prev,
                  tasks: prev.tasks.filter((t) => t.id !== conversation),
                }),
                ctx.now()
              );
              this.#drop(conversation);
            } else {
              this.#ctx.session.current()?.deleteDoc(`archivedTasks:${group}`);
            }
            this.onArchiveChanged?.(group, conversation, action);
            this.#reconcile(conversation);
          })
        ),
        Effect.tapError((error) =>
          Effect.sync(() => {
            if (stage !== undefined) {
              settled = true;
              this.#tasks.settle(stage, false);
              this.onArchiveSettled?.(group, conversation, false);
            }
            if (error.status === 409) {
              this.#summaries.invalidate();
              this.#reconcile(conversation);
            }
          })
        ),
        Effect.ensuring(
          Effect.sync(() => {
            if (stage !== undefined && !settled) {
              this.#tasks.settle(stage, false);
              this.onArchiveSettled?.(group, conversation, false);
            }
            this.#changing.delete(key);
          })
        ),
        Effect.as(true)
      );
    });
  }

  #setStatus(
    task: TaskRef,
    status: "completed" | "cancelled",
    version: number
  ): Effect.Effect<boolean, CoreError> {
    const ctx = this.#ctx;
    const { groupId: group, conversationId: conversation } = task;
    const key = `${group}\u0000${conversation}`;
    return Effect.suspend(() => {
      if (this.#changing.has(key)) return Effect.succeed(false);
      this.#changing.add(key);
      const stage = this.#tasks.stage({
        ...task,
        status,
        version,
      });
      let settled = false;
      return ctx.session.account().pipe(
        Effect.flatMap((account) =>
          ctx.api.request(
            account,
            "POST",
            `${groupConversationPath(task)}/status`,
            taskSummarySchema,
            { status, expected_updated_at: version }
          )
        ),
        Effect.tap((committed) =>
          Effect.sync(() => {
            settled = true;
            this.#tasks.settle(stage, true);
            this.#summaries.invalidate();
            this.#summaries.record(committed);
            this.#reconcile(conversation);
          })
        ),
        Effect.tapError((error) =>
          Effect.sync(() => {
            settled = true;
            this.#tasks.settle(stage, false);
            if (error.status === 409) {
              this.#summaries.invalidate();
              this.#reconcile(conversation);
            }
          })
        ),
        Effect.ensuring(
          Effect.sync(() => {
            if (!settled) this.#tasks.settle(stage, false);
            this.#changing.delete(key);
          })
        ),
        Effect.as(true)
      );
    });
  }

  /** A change of one Task (`method` at its path and `tail`): its answer is the Task's fact, which the list reads again. */
  #task(
    task: TaskRef,
    method: "PATCH" | "POST",
    tail: string,
    body: unknown
  ): Effect.Effect<null, CoreError> {
    const ctx = this.#ctx;
    return ctx.session.account().pipe(
      Effect.flatMap((account) =>
        ctx.api.request(
          account,
          method,
          `${groupConversationPath(task)}${tail}`,
          taskSummarySchema,
          body
        )
      ),
      Effect.tap((committed) =>
        Effect.sync(() => {
          this.#ctx.session.current()?.deleteDoc(`archivedTasks:${task.groupId}`);
          this.#summaries.invalidate();
          this.#summaries.record(committed);
          this.#reconcile(task.conversationId);
        })
      ),
      Effect.as(null)
    );
  }

  /** A Group's pins: the server's, then those its stations keep (station-hosted Tasks), first pinned first. */
  #pinsOf(group: string): TaskPinsValue {
    const shown = this.#pins.get(group) ?? { status: "loading", ids: [] };
    const account = this.#ctx.session.current();
    const hosted = account && this.hosted ? this.hosted.pinned(account, group) : [];
    return hosted.length
      ? {
          ...shown,
          ids: [...shown.ids.filter((id) => !hosted.includes(id)), ...hosted],
        }
      : shown;
  }

  #pinsChanged(group: string): void {
    for (const topic of this.#ctx.kernel.store.liveTopics())
      if (topic.topic === "taskPins" && String(topic.group) === group)
        this.#ctx.kernel.store.invalidate(topic);
  }

  /** Reads a Group's pins; a failed read keeps the pins shown and says so. */
  #readPins(group: string): Effect.Effect<void> {
    const ctx = this.#ctx;
    return ctx.session.account().pipe(
      Effect.flatMap((account) =>
        ctx.api.request(
          account,
          "GET",
          route`/v1/comma/groups/${group}/conversation-pins`,
          pinsSchema
        )
      ),
      Effect.match({
        onSuccess: (answer) => {
          if (!this.#pins.has(group)) return;
          const ids = answer.data
            .filter((pin) => pin.conversation.group_id === group)
            .map((pin) => pin.conversation.id);
          this.#ctx.session
            .current()
            ?.putDoc(`taskPins:${group}`, ids, this.#ctx.now());
          this.#pins.set(group, {
            status: "ready",
            ids,
          });
          this.#pinsChanged(group);
        },
        onFailure: () => {
          const shown = this.#pins.get(group);
          if (!shown) return;
          this.#pins.set(group, { ...shown, status: "error" });
          this.#pinsChanged(group);
        },
      })
    );
  }

  /** The list in focus reads the Task again: from here on it carries the server's fact. */
  #reconcile(conversation: string): void {
    this.#ctx.runner.fork(this.#tasks.reread("", [conversation]).pipe(Effect.ignore));
  }

  /** An unarchived Task leaves every archived list. */
  #drop(conversation: string): void {
    for (const [key, shown] of this.#shown) {
      if (!shown.tasks.some((task) => task.id === conversation)) continue;
      shown.tasks = shown.tasks.filter((task) => task.id !== conversation);
      this.#changed(key);
    }
  }

  #workspaceOf(account: Account, wanted: string): Effect.Effect<TaskWorkspace | null> {
    return Effect.gen({ self: this }, function* () {
      const known = this.#tasks.workspace(account, wanted);
      if (known) return known;
      yield* this.#workspaces.refresh(Priority.shown).pipe(Effect.ignore);
      return this.#tasks.workspace(account, wanted);
    });
  }

  /** Reads the first page (replacing what is shown), or with `more` the next one. */
  #read(topic: Topic, more: boolean): Effect.Effect<void> {
    const key = keyOf(topic);
    const ctx = this.#ctx;
    return Effect.gen({ self: this }, function* () {
      const shown = this.#shown.get(key);
      if (!shown) return;
      const cursor = more ? shown.cursor : null;
      if (more && (shown.loading || !cursor)) return;
      const read = ++shown.reads;
      const hydrated = !more && shown.workspace !== null && !shown.loading;
      if (!hydrated) {
        shown.loading = true;
        shown.error = null;
        this.#changed(key);
      } else {
        shown.error = null;
      }
      const account = yield* ctx.session.account().pipe(Effect.option);
      if (Option.isNone(account)) return;
      const workspace = yield* this.#workspaceOf(account.value, key);
      if (this.#shown.get(key) !== shown || read !== shown.reads) return;
      if (!workspace) {
        Object.assign(shown, {
          workspace: null,
          tasks: [],
          cursor: null,
          loading: false,
        });
        this.#changed(key);
        return;
      }
      const query = new URLSearchParams({ archive: "only", limit: String(PAGE) });
      if (cursor) query.set("cursor", cursor);
      const page = yield* ctx.api
        .request(
          account.value,
          "GET",
          `${route`/v1/comma/groups/${workspace.group_id}/conversations`}?${query}`,
          taskPageSchema(taskSummarySchema)
        )
        .pipe(Effect.result);
      if (this.#shown.get(key) !== shown || read !== shown.reads) return;
      shown.loading = false;
      if (Result.isFailure(page)) {
        shown.error = page.failure.message;
        this.#changed(key);
        return;
      }
      const data = page.success.data.filter(
        (task) => task.group_id === workspace.group_id
      );
      const same = shown.workspace?.id === workspace.id;
      shown.workspace = workspace;
      shown.tasks = (cursor && same ? [...shown.tasks, ...data] : data).filter(
        (task, i, all) => all.findIndex((other) => other.id === task.id) === i
      );
      shown.cursor =
        page.success.has_more === true ? (page.success.next_cursor ?? null) : null;
      if (!cursor)
        account.value.putDoc(
          `archivedTasks:${workspace.group_id}`,
          { workspace, tasks: shown.tasks, cursor: shown.cursor },
          ctx.now()
        );
      this.#changed(key);
    });
  }

  #value(topic: Topic): ArchivedTasksValue {
    const shown = this.#shown.get(keyOf(topic)) ?? TasksArchive.#empty();
    const account = this.#ctx.session.current();
    // The station-hosted ones its stations keep archived, among the server's by their last change.
    const hosted =
      account && shown.workspace && this.hosted
        ? this.hosted.archived(account, shown.workspace.group_id)
        : [];
    const tasks = among(shown.tasks, hosted);
    return {
      workspace: shown.workspace,
      tasks: tasks.map(archivedRow),
      hasMore: shown.cursor !== null,
      loading: shown.loading,
      error: shown.error,
    };
  }
}
