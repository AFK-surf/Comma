import { getWorkspaceCapabilities } from "./workspace-capabilities.ts";
// Settings › Task requests: another person asks a workspace for a Task (`Comma.TaskRequests` on the server).
//
// One page shows both sides. As a workspace owner: the requests waiting for a decision, and who may send (open invites
// and grants). As a sender: the workspaces whose invites the person accepted, and what they sent. Read while the page
// shows them and after each change; nothing is written to the device.
//
// Bounds: one read of four bounded lists (at most 50 or 100 rows each) and the workspace's own-request mode per page
// shown (`prefer`) and per change; each change is one request.
import { lazySchema } from "@comma/chat-contract";
import {
  CoreError,
  Priority,
  share,
  type Topic,
  type Value,
  utf8,
} from "@comma/core-kernel";
import { Effect, Option } from "effect";
import { z } from "zod";
import { route } from "./api.ts";
import type {
  FileSource,
  ProviderUserLink,
  TaskRequestContact,
  TaskRequestPerson,
  TaskRequestRun,
  TaskRequestGrant,
  TaskRequestIncoming,
  TaskRequestSent,
  TaskRequestTarget,
  TaskRequestsValue,
} from "./contract.ts";
import { type Ctx, Live } from "./ctx.ts";
import type { Workspaces } from "./workspaces.ts";

const personSchema = lazySchema(() =>
  z
    .object({
      id: z.string(),
      name: z.string().nullable(),
      email: z.string().nullable(),
      avatar_id: z.string().nullable().optional(),
    })
    .strip()
);

const workspaceSchema = lazySchema(() =>
  z
    .object({
      id: z.string(),
      name: z.string().nullable(),
      owner: personSchema.nullable(),
    })
    .strip()
);

const modeSchema = lazySchema(() => z.enum(["review", "auto_accept"]));

const grantSchema = lazySchema(() =>
  z
    .object({
      id: z.string(),
      status: z.enum(["invited", "active", "revoked"]),
      mode: modeSchema,
      daily_limit: z.number(),
      pending_limit: z.number(),
      grantee: personSchema.nullable(),
      invite_url: z.string().optional(),
      invite_expires_at: z.number().nullable().optional(),
      created_at: z.number().nullable(),
      accepted_at: z.number().nullable().optional(),
      from_invite: z.boolean().optional(),
    })
    .strip()
);

const ownSchema = lazySchema(() => z.object({ mode: modeSchema }).strip());

const statusSchema = lazySchema(() =>
  z.enum(["pending", "accepted", "declined", "withdrawn", "expired"])
);

const cftSourceSchema = lazySchema(() =>
  z.object({
    kind: z.string(),
    org_name: z.string().nullable(),
    swarm_name: z.string().nullable(),
    destination: z
      .object({
        provider: z.string(),
        chat_id: z.string().nullable(),
        thread_id: z.string().nullable(),
      })
      .nullable(),
    reply: z
      .object({
        status: z.enum([
          "pending_review",
          "publishing",
          "published",
          "published_confirmed",
          "suppressed",
          "publish_uncertain",
        ]),
        draft: z.string().nullable(),
        published_content: z.string().nullable(),
        published_at: z.number().nullable(),
      })
      .nullable(),
  })
);

const senderStatusSchema = lazySchema(() =>
  z.enum([
    "pending",
    "accepted",
    "replied",
    "completed",
    "cancelled",
    "declined",
    "expired",
    "archived",
  ])
);

const incomingSchema = lazySchema(() =>
  z
    .object({
      id: z.string(),
      sender: personSchema.nullable(),
      title: z.string(),
      content: z.string(),
      status: statusSchema,
      decline_reason: z.string().nullable(),
      task: z
        .object({ group_id: z.string().nullable(), id: z.string() })
        .strip()
        .nullable(),
      task_status: z.string().nullable().optional(),
      sender_cancelled: z.boolean().optional(),
      recipient_archived_at: z.number().nullable().optional(),
      created_at: z.number().nullable(),
      expires_at: z.number().nullable(),
      cft: cftSourceSchema.optional(),
    })
    .strip()
);

const incomingPageSchema = lazySchema(() =>
  z.object({
    data: z.array(incomingSchema),
    next_cursor: z.string().nullable().optional(),
  })
);

const targetSchema = lazySchema(() =>
  z
    .object({
      grant_id: z.string(),
      workspace: workspaceSchema,
      mode: modeSchema,
      daily_limit: z.number(),
      pending_limit: z.number(),
      sent_today: z.number(),
      pending: z.number(),
    })
    .strip()
);

const sentSchema = lazySchema(() =>
  z
    .object({
      id: z.string(),
      workspace: workspaceSchema.nullable(),
      title: z.string(),
      content: z.string(),
      status: statusSchema,
      sender_status: senderStatusSchema.optional(),
      sender_archived_at: z.number().nullable().optional(),
      decline_reason: z.string().nullable(),
      task_status: z.string().nullable(),
      reply: z.string().nullable(),
      created_at: z.number().nullable(),
      decided_at: z.number().nullable().default(null),
      task_updated_at: z.number().nullable().default(null),
    })
    .strip()
);

const personalLinkPath = "/v1/comma/me/cft-personal-links";

/**
 * A workspace still being set up (a new member's Team Workspace) answers its reads with 202 `workspace_provisioning`.
 * A shown page then reads again after the server's `retry_after_seconds`, clamped to 1–10 s, until the workspace is
 * ready: one read at a time per shown page, none once the page closes.
 */
const provisioningSchema = z
  .object({
    error: z.literal("workspace_provisioning"),
    retry_after_seconds: z.number().optional(),
  })
  .strip();
const PROVISIONING_WAIT_S = { min: 1, max: 10 };
/**
 * After a failed read (not a workspace being set up) a shown page reads again by itself after 5 s, doubling to at most
 * 60 s while reads keep failing: at most one read a minute per shown page, none once it closes or a read succeeds.
 */
const FAILED_RETRY_S = { first: 5, max: 60 };

/** A page's running read: the workspace it reads (null before one resolves), and whether it was asked for again. */
type Reading = { target: string | null; again: { ask: boolean } | null };
const personalLinkSchema = lazySchema(() =>
  z.object({
    org_id: z.string(),
    org_name: z.string(),
    linked_at: z.string().nullable(),
  })
);

const swarmRequestSchema = lazySchema(() =>
  z.object({
    id: z.string(),
    title: z.string(),
    content: z.string(),
    status: z.enum([
      "pending",
      "queued",
      "running",
      "completed",
      "failed",
      "cancelled",
      "dispatch_uncertain",
    ]),
    report_content: z.string().nullable(),
    created_at: z.number(),
    recipient: z.object({
      org_name: z.string(),
      swarm_name: z.string(),
      dashboard_url: z.string().nullable(),
    }),
  })
);
const swarmSentSchema = lazySchema(() =>
  z.object({ data: z.array(swarmRequestSchema), next_cursor: z.string().nullable() })
);
const swarmTargetsSchema = lazySchema(() =>
  z.object({
    data: z.array(
      z.object({
        org_id: z.string(),
        org_name: z.string(),
        swarms: z.array(z.object({ swarm_id: z.string(), name: z.string() })),
      })
    ),
  })
);
const linkSchema = lazySchema(() =>
  z
    .object({
      id: z.string(),
      provider: z.string(),
      name: z.string().nullable(),
      email: z.string().nullable().default(null),
      workspace: z.string().nullable().default(null),
      bot: z.string().nullable().default(null),
      linked_at: z.number().nullable(),
    })
    .strip()
);

const page = <S extends z.ZodType>(row: S) => z.object({ data: z.array(row) }).strip();

const ownerPath = (workspace: string, rest: string) =>
  `${route`/v1/comma/workspaces/${workspace}`}${rest}`;

const params = {
  string(raw: unknown, name: string, max = 256): string {
    const v = (raw as Record<string, unknown> | null)?.[name];
    if (typeof v !== "string" || v === "" || v.length > max)
      throw CoreError.invalid(`${name} is required`);
    return v;
  },
  optional(raw: unknown, name: string, max: number): string | undefined {
    const v = (raw as Record<string, unknown> | null)?.[name];
    if (v === undefined || v === null) return undefined;
    if (typeof v !== "string" || v.length > max * 4)
      throw CoreError.invalid(`${name} is invalid`);
    const trimmed = v.trim();
    if (trimmed === "") return undefined;
    if (utf8(trimmed).length > max) throw CoreError.invalid(`${name} is invalid`);
    return trimmed;
  },
  mode(raw: unknown): "review" | "auto_accept" {
    const v = (raw as Record<string, unknown> | null)?.mode;
    if (v !== "review" && v !== "auto_accept")
      throw CoreError.invalid("mode is review or auto_accept");
    return v;
  },
};

/** A model of a runtime (Codex or Claude Code) for its default, or one it names. */
const runtime = (provider: string, model?: string, effort?: string) => ({
  kind: "runtime",
  provider,
  ...(model ? { model } : {}),
  ...(effort ? { reasoning_effort: effort } : {}),
});

/** The server's place and model for a chosen run, as a Task create takes them (`SalixIM.TaskPlacement`). */
function placement(
  run: TaskRequestRun,
  personalBilling: boolean
): Record<string, unknown> {
  switch (run.kind) {
    case "cloud":
      if (run.model === null) return { model: { kind: "platform", tier: "worker" } };
      return run.model
        ? {
            model: {
              kind: "catalog",
              model: run.model,
              ...(run.effort ? { reasoning_effort: run.effort } : {}),
              ...(personalBilling ? { allow_paid: true } : {}),
            },
          }
        : { runs_on: { kind: "salix" } };
    case "sandbox":
      return {
        runs_on: { kind: "sandbox" },
        repo: {
          owner: run.repo.owner,
          name: run.repo.name,
          ...(run.repo.baseRef ? { base_ref: run.repo.baseRef } : {}),
        },
        model: runtime(run.provider, run.model, run.effort),
        ...(run.accountId ? { account_id: run.accountId } : {}),
      };
    case "station":
      return {
        runs_on: { kind: "station", device_id: run.station },
        model: runtime(run.provider, run.model, run.effort),
      };
  }
}

/** The token of a chat account link (`…&link=<token>`) or a bare token. */
export function providerLinkToken(input: string): string | null {
  const match = /(?:^|[?&]link=)([A-Za-z0-9_-]{43})(?:[&#]|$)/.exec(input.trim());
  return match?.[1] ?? null;
}

/** The token of an invite link (`…/#/settings?category=task-requests&invite=<token>`) or a bare token. */
export function taskRequestInviteToken(input: string): string | null {
  const match = /(?:^|[?&]invite=)([A-Za-z0-9_-]{43})(?:[&#]|$)/.exec(input.trim());
  return match?.[1] ?? null;
}

/** What a read answered, else what the page had: a failed read keeps the last list on screen. */
const value = <T>(read: Option.Option<T>, kept: T | null): T | null =>
  Option.isSome(read) ? read.value : kept;

type Shown = TaskRequestsValue;

const empty: Shown = {
  workspace: null,
  incoming: null,
  received: null,
  grants: null,
  targets: null,
  sent: null,
  links: null,
  own: null,
  people: null,
  error: false,
};

const targetFull = (target: TaskRequestTarget) =>
  target.sent_today >= target.daily_limit || target.pending >= target.pending_limit;

/** The later of two times (seconds), either of which may be unknown. */
const later = (a: number | null, b: number | null | undefined) =>
  b != null && (a === null || b > a) ? b : a;

const contactName = (c: TaskRequestContact) => c.name || c.email || "";

/**
 * The people of a page's lists (People): each grantee and each target's owner once, by user id, with what either may
 * send the other and when the two last had to do with each other. The latest first, then by name.
 */
export function contactsOf(
  workspace: string | null,
  grants: readonly TaskRequestGrant[],
  targets: readonly TaskRequestTarget[],
  incoming: readonly TaskRequestIncoming[],
  sent: readonly TaskRequestSent[],
  blocked: readonly TaskRequestPerson[] = []
): TaskRequestContact[] {
  const byId = new Map<string, TaskRequestContact>();
  const of = (person: TaskRequestPerson) => {
    let contact = byId.get(person.id);
    if (!contact) {
      contact = {
        id: person.id,
        name: person.name,
        email: person.email,
        avatar: null,
        sends: null,
        receives: [],
        waiting: null,
        lastAt: null,
        lastTitle: null,
      };
      byId.set(person.id, contact);
    }
    contact.name ??= person.name;
    contact.email ??= person.email;
    return contact;
  };
  for (const target of targets) {
    const owner = target.workspace.owner;
    if (!owner) continue;
    const contact = of(owner);
    contact.receives.push({
      grant: target.grant_id,
      workspace: target.workspace.name,
      full: targetFull(target),
    });
    // A target's avatar is read through its grant, which the person holds.
    if (owner.avatar_id && !contact.avatar)
      contact.avatar = {
        source: "target-avatar",
        grant: target.grant_id,
        revision: owner.avatar_id,
        ...(workspace ? { workspace } : {}),
      };
  }
  for (const grant of grants) {
    if (grant.status !== "active" || !grant.grantee) continue;
    const contact = of(grant.grantee);
    contact.sends = { grant: grant.id, mode: grant.mode };
    contact.lastAt = later(contact.lastAt, grant.created_at);
    if (!contact.avatar && workspace && grant.grantee.avatar_id)
      contact.avatar = {
        source: "grant-avatar",
        workspace,
        grant: grant.id,
        revision: grant.grantee.avatar_id,
      };
  }
  // A colleague the owner blocked stays in People, marked, so the owner can unblock them.
  for (const person of blocked) of(person).blocked = true;
  // The latest request either way names what the two last had to do with each other.
  const latest = new Map<string, number>();
  const note = (contact: TaskRequestContact, at: number | null, title: string) => {
    if (at === null || (latest.get(contact.id) ?? -1) >= at) return;
    latest.set(contact.id, at);
    contact.lastTitle = title;
  };
  // Requests either way: only of people still in the lists.
  for (const request of incoming) {
    const contact = request.sender && byId.get(request.sender.id);
    if (!contact) continue;
    if (request.status === "pending")
      contact.waiting = {
        count: (contact.waiting?.count ?? 0) + 1,
        // The list is the latest first: the last pending one came first.
        first: request.id,
      };
    contact.lastAt = later(contact.lastAt, request.created_at);
    note(contact, request.created_at, request.title);
    if (!contact.avatar && workspace && request.sender?.avatar_id) {
      const avatar: FileSource = {
        source: "sender-avatar",
        workspace,
        request: request.id,
        revision: request.sender.avatar_id,
      };
      contact.avatar = avatar;
    }
  }
  for (const request of sent) {
    const contact = request.workspace?.owner && byId.get(request.workspace.owner.id);
    if (!contact) continue;
    const at = request.task_updated_at ?? request.decided_at ?? request.created_at;
    contact.lastAt = later(contact.lastAt, at);
    note(contact, at, request.title);
  }
  return [...byId.values()].toSorted(
    (a, b) =>
      (b.lastAt ?? 0) - (a.lastAt ?? 0) || contactName(a).localeCompare(contactName(b))
  );
}

/** The server's answer while Swarm requests are switched off for the deployment. */
const SWARM_OFF = "swarm_task_requests_disabled";
/** How long a workspace's Swarm lists are not asked for after the server said they are off. */
const SWARM_OFF_RECHECK_MS = 10 * 60_000;
export class TaskRequests {
  readonly #ctx: Ctx;
  readonly #workspaces: Workspaces;
  readonly #live: Live;
  /** What each shown page (`prefer`) has. */
  readonly #shown = new Map<string, Shown>();
  readonly #incomingExtras = new Map<string, Map<string, TaskRequestIncoming>>();
  /** Monotonic per-prefer sequence so stale in-flight responses from a previous workspace never overwrite newer state. */
  readonly #loadSeq = new Map<string, number>();
  /** The read running for a page (`prefer`), and whether it was asked for again meanwhile. */
  readonly #reading = new Map<string, Reading>();
  /** Failed reads in a row, by page (`prefer`): how long the next retry waits. */
  readonly #failures = new Map<string, number>();
  #accountKey: string | null = null;
  /**
   * When the server last said Swarm requests are switched off (`503 swarm_task_requests_disabled`, a rollout flag),
   * by workspace: its Swarm lists are not asked for again for `SWARM_OFF_RECHECK_MS`, instead of on every read.
   */
  readonly #swarmOffAt = new Map<string, number>();

  constructor(ctx: Ctx, workspaces: Workspaces) {
    this.#ctx = ctx;
    this.#workspaces = workspaces;
    this.#live = new Live(ctx.runner);
    const { kernel } = ctx;
    kernel.source("taskRequests", {
      start: (topic) => this.#live.run(topic, this.#load(topic)),
      stop: (topic) => {
        this.#live.stop(topic);
        const prefer = String(topic.prefer ?? "");
        const workspace = this.#shown.get(prefer)?.workspace;
        this.#shown.delete(prefer);
        this.#failures.delete(prefer);
        if (
          workspace &&
          ![...this.#shown.values()].some((shown) => shown.workspace === workspace)
        )
          this.#incomingExtras.delete(workspace);
      },
      compute: (topic): Value => ({
        ok: this.#shown.get(String(topic.prefer ?? "")) ?? empty,
      }),
    });
    ctx.session.onChange(() => {
      const key = ctx.session.accountKey();
      if (key === this.#accountKey) return;
      this.#accountKey = key;
      this.#failures.clear();
      this.#shown.clear();
      this.#incomingExtras.clear();
      this.#swarmOffAt.clear();
      for (const topic of this.#topics()) {
        this.#live.stop(topic);
        kernel.store.invalidate(topic);
        this.#live.run(topic, this.#load(topic));
      }
    });

    // A new account's Workspace is made after sign-in, or the active workspace switches:
    // reload unscoped taskRequests topics (clearing stale data from the previous workspace)
    // and any topic that previously had no resolved workspace.
    workspaces.onChange(() => {
      const activeId = workspaces.resolve("").workspace?.id ?? null;
      for (const topic of this.#topics()) {
        const prefer = String(topic.prefer ?? "");
        const shown = this.#shown.get(prefer);
        if (!shown?.workspace || (!prefer && shown.workspace !== activeId)) {
          if (!prefer && shown?.workspace && shown.workspace !== activeId) {
            this.#bumpSeq(prefer);
            this.#shown.delete(prefer);
            kernel.store.invalidate(topic);
          }
          // Read without asking for the list again: that asking is what tells this listener.
          this.#live.run(topic, this.#load(topic, false));
        }
      }
    });

    const change = <S extends z.ZodType>(
      method: "POST" | "PATCH" | "DELETE",
      path: string,
      schema: S,
      body?: unknown
    ) =>
      ctx.session.account().pipe(
        Effect.flatMap((account) =>
          ctx.api.request(account, method, path, schema, body)
        ),
        Effect.tap(() => this.#reread())
      );

    const readOwner = <S extends z.ZodType>(
      workspace: string,
      path: string,
      schema: S
    ) =>
      ctx.session
        .account()
        .pipe(
          Effect.flatMap((account) =>
            ctx.api.request(account, "GET", ownerPath(workspace, path), schema)
          )
        );

    kernel.calls({
      "taskRequests.refresh": {
        run: () => this.#reread().pipe(Effect.as(null)),
      },
      "taskRequests.moreIncoming": {
        run: (p) => {
          const workspace = params.string(p, "workspace");
          const cursor = [...this.#shown.values()].find(
            (shown) => shown.workspace === workspace && shown.incomingNextCursor
          )?.incomingNextCursor;
          if (!cursor) return Effect.succeed(null);
          const key = this.#accountKey;
          return readOwner(
            workspace,
            `/task-requests?status=all&cursor=${encodeURIComponent(cursor)}`,
            incomingPageSchema
          ).pipe(
            Effect.map((batch) => {
              if (key === this.#accountKey)
                this.#updateIncoming(workspace, batch.data, {
                  cursor,
                  next: batch.next_cursor ?? null,
                });
              return null;
            })
          );
        },
      },
      "taskRequests.getIncoming": {
        run: (p) => {
          const workspace = params.string(p, "workspace");
          const request = params.string(p, "request");
          const key = this.#accountKey;
          return readOwner(
            workspace,
            route`/task-requests/${request}`,
            incomingSchema
          ).pipe(
            Effect.flatMap((row) => {
              if (key !== this.#accountKey)
                return Effect.fail(CoreError.invalid("account changed"));
              this.#updateIncoming(workspace, [row]);
              return Effect.succeed(row);
            })
          );
        },
      },
      "taskRequests.createInvite": {
        doing: true,
        run: (p) => {
          const workspace = params.string(p, "workspace");
          return change(
            "POST",
            ownerPath(workspace, "/task-request-grants"),
            grantSchema,
            { mode: params.mode(p) }
          ).pipe(Effect.map((grant) => ({ inviteUrl: grant.invite_url ?? "" })));
        },
      },
      "taskRequests.setMode": {
        doing: true,
        run: (p) => {
          const workspace = params.string(p, "workspace");
          const grant = params.string(p, "grant");
          return change(
            "PATCH",
            ownerPath(workspace, route`/task-request-grants/${grant}`),
            grantSchema,
            { mode: params.mode(p) }
          ).pipe(Effect.as(null));
        },
      },
      "taskRequests.setOwnMode": {
        doing: true,
        run: (p) => {
          const workspace = params.string(p, "workspace");
          return change("PATCH", ownerPath(workspace, "/task-request-own"), ownSchema, {
            mode: params.mode(p),
          }).pipe(Effect.as(null));
        },
      },
      "taskRequests.revokeGrant": {
        doing: true,
        run: (p) => {
          const workspace = params.string(p, "workspace");
          const grant = params.string(p, "grant");
          return change(
            "DELETE",
            ownerPath(workspace, route`/task-request-grants/${grant}`),
            z.object({ revoked: z.literal(true) }).strip()
          ).pipe(Effect.as(null));
        },
      },
      "taskRequests.block": {
        doing: true,
        run: (p) => {
          const workspace = params.string(p, "workspace");
          const user = params.string(p, "user");
          return change(
            "POST",
            ownerPath(workspace, "/task-request-blocks"),
            z.object({ blocked: z.literal(true) }).strip(),
            { user_id: user }
          ).pipe(Effect.as(null));
        },
      },
      "taskRequests.unblock": {
        doing: true,
        run: (p) => {
          const workspace = params.string(p, "workspace");
          const user = params.string(p, "user");
          return change(
            "DELETE",
            ownerPath(workspace, route`/task-request-blocks/${user}`),
            z.object({ blocked: z.literal(false) }).strip()
          ).pipe(Effect.as(null));
        },
      },
      "taskRequests.accept": {
        doing: true,
        run: (p) => {
          const workspace = params.string(p, "workspace");
          const request = params.string(p, "request");
          const title = params.optional(p, "title", 200);
          const content = params.optional(p, "content", 16_000);
          const run = (p as { run?: TaskRequestRun } | null)?.run;
          const personalBilling = getWorkspaceCapabilities(
            this.#workspaces.resolve(workspace).workspace ?? {}
          ).has("personalBilling");
          return change(
            "POST",
            ownerPath(workspace, route`/task-requests/${request}/accept`),
            incomingSchema,
            {
              to: "task",
              ...(title === undefined ? {} : { title }),
              ...(content === undefined ? {} : { content }),
              ...(run ? placement(run, personalBilling) : {}),
            }
          ).pipe(
            Effect.map((accepted) => {
              if (this.#incomingExtras.get(workspace)?.has(accepted.id))
                this.#updateIncoming(workspace, [accepted]);
              return { task: accepted.task };
            })
          );
        },
      },
      "taskRequests.cftReply": {
        doing: true,
        run: (p) => {
          const workspace = params.string(p, "workspace");
          const request = params.string(p, "request");
          const action = (p as { action?: unknown } | null)?.action;
          const content = (p as { content?: unknown } | null)?.content;
          if (action !== "publish" && action !== "suppress" && action !== "confirm")
            throw CoreError.invalid("invalid reply action");
          if (
            content !== undefined &&
            (action !== "publish" || typeof content !== "string")
          )
            throw CoreError.invalid("invalid reply content");
          const endpoint = action === "suppress" ? "suppress" : "publish";
          return change(
            "POST",
            ownerPath(
              workspace,
              route`/task-requests/${request}/cft-reply/${endpoint}`
            ),
            incomingSchema,
            action === "confirm"
              ? { confirm_posted: true }
              : content === undefined
                ? {}
                : { content }
          ).pipe(
            Effect.tapError(() =>
              this.#incomingExtras.get(workspace)?.has(request)
                ? readOwner(
                    workspace,
                    route`/task-requests/${request}`,
                    incomingSchema
                  ).pipe(
                    Effect.tap((row) =>
                      Effect.sync(() => this.#updateIncoming(workspace, [row]))
                    ),
                    Effect.ignore
                  )
                : this.#reread()
            ),
            Effect.map((row) => {
              if (this.#incomingExtras.get(workspace)?.has(row.id))
                this.#updateIncoming(workspace, [row]);
              return null;
            })
          );
        },
      },
      "taskRequests.decline": {
        doing: true,
        run: (p) => {
          const workspace = params.string(p, "workspace");
          const request = params.string(p, "request");
          const reason = params.optional(p, "reason", 1000);
          return change(
            "POST",
            ownerPath(workspace, route`/task-requests/${request}/decline`),
            incomingSchema,
            reason === undefined ? {} : { reason }
          ).pipe(
            Effect.map((row) => {
              if (this.#incomingExtras.get(workspace)?.has(row.id))
                this.#updateIncoming(workspace, [row]);
              return null;
            })
          );
        },
      },
      "taskRequests.invitePreview": {
        run: (p) => {
          const token = taskRequestInviteToken(params.string(p, "invite", 2048));
          if (!token) throw CoreError.invalid("invite is not an invite link");
          const workspace = params.optional(p, "workspace", 256);
          return ctx.session.account().pipe(
            Effect.flatMap((account) =>
              ctx.api.request(
                account,
                "GET",
                `${route`/v1/comma/task-request-invites/${token}`}${
                  workspace === undefined
                    ? ""
                    : `?workspace_id=${encodeURIComponent(workspace)}`
                }`,
                z
                  .object({
                    workspace: workspaceSchema,
                    own: z.boolean(),
                    back: z
                      .object({
                        workspace: z
                          .object({ id: z.string(), name: z.string().nullable() })
                          .strip(),
                        mode: modeSchema,
                      })
                      .strip()
                      .nullable()
                      .default(null),
                    expires_at: z.number().nullable(),
                  })
                  .strip()
              )
            ),
            Effect.map((preview) => ({
              workspace: preview.workspace,
              own: preview.own,
              back: preview.back,
              expiresAt: preview.expires_at,
            }))
          );
        },
      },
      "taskRequests.acceptInvite": {
        doing: true,
        run: (p) => {
          const token = taskRequestInviteToken(params.string(p, "invite", 2048));
          if (!token) throw CoreError.invalid("invite is not an invite link");
          // The workspace the preview named, where the inviter may send back.
          const workspace = params.optional(p, "workspace", 256);
          return change(
            "POST",
            route`/v1/comma/task-request-invites/${token}/accept`,
            targetSchema.extend({ reciprocal: z.boolean().default(false) }),
            workspace === undefined ? {} : { workspace_id: workspace }
          ).pipe(Effect.map((target) => ({ reciprocal: target.reciprocal })));
        },
      },
      "taskRequests.send": {
        doing: true,
        run: (p) => {
          const grant = params.string(p, "grant");
          const content = params.string(p, "content", 16_000).trim();
          if (!content) throw CoreError.invalid("content is required");
          const title = params.optional(p, "title", 200);
          const workspace = params.optional(p, "workspace", 256);
          return change(
            "POST",
            route`/v1/comma/task-request-targets/${grant}/requests`,
            sentSchema,
            {
              content,
              client_request_id: params.string(p, "key", 128),
              ...(title === undefined ? {} : { title }),
              ...(workspace === undefined ? {} : { sender_workspace_id: workspace }),
            }
          ).pipe(Effect.map((sent) => ({ status: sent.status })));
        },
      },
      "taskRequests.startCftLink": {
        run: (p) =>
          change(
            "POST",
            `${personalLinkPath}/requests`,
            z.object({ request: z.string() }),
            { code_challenge: params.string(p, "challenge", 43) }
          ),
      },
      "taskRequests.completeCftLink": {
        doing: true,
        run: (p) =>
          change("POST", personalLinkPath, z.object({ link: personalLinkSchema }), {
            grant: params.string(p, "grant", 4096),
            code_verifier: params.string(p, "verifier", 128),
          }),
      },
      "taskRequests.unlinkCft": {
        doing: true,
        run: (p) =>
          change(
            "DELETE",
            route`/v1/comma/me/cft-personal-links/${params.string(p, "org")}`,
            z.object({ status: z.literal("unlinked") })
          ).pipe(Effect.as(null)),
      },
      "taskRequests.sendSwarm": {
        doing: true,
        run: (p) =>
          change(
            "POST",
            ownerPath(params.string(p, "workspace"), "/swarm-requests"),
            swarmRequestSchema,
            {
              org_id: params.string(p, "org"),
              project_id: params.string(p, "swarm"),
              title: params.string(p, "title", 800),
              content: params.string(p, "content", 64_000),
              client_request_id: params.string(p, "key", 128),
            }
          ).pipe(
            // A Swarm the server no longer offers (hidden or gone) is refused: read the targets again so it leaves
            // the list. A whitelist refusal keeps it listed, as the server still does.
            Effect.tapError((e) =>
              e.code === "forbidden" || e.code === "not_found"
                ? this.#reread()
                : Effect.void
            ),
            Effect.map(({ id }) => ({ id }))
          ),
      },
      "taskRequests.swarmDetail": {
        run: (p) =>
          readOwner(
            params.string(p, "workspace"),
            route`/swarm-requests/${params.string(p, "request")}`,
            swarmRequestSchema
          ),
      },
      "taskRequests.moreSwarmSent": {
        run: (p) =>
          readOwner(
            params.string(p, "workspace"),
            `/swarm-requests?before=${encodeURIComponent(params.string(p, "before"))}`,
            swarmSentSchema
          ),
      },
      "taskRequests.linkPreview": {
        run: (p) => {
          const token = providerLinkToken(params.string(p, "link", 2048));
          if (!token) throw CoreError.invalid("link is not a Comma link");
          return ctx.session
            .account()
            .pipe(
              Effect.flatMap((account) =>
                ctx.api.request(
                  account,
                  "GET",
                  route`/v1/comma/provider-link-requests/${token}`,
                  z
                    .object({ provider: z.string(), name: z.string().nullable() })
                    .strip()
                )
              )
            );
        },
      },
      "taskRequests.acceptLink": {
        doing: true,
        run: (p) => {
          const token = providerLinkToken(params.string(p, "link", 2048));
          if (!token) throw CoreError.invalid("link is not a Comma link");
          return change(
            "POST",
            route`/v1/comma/provider-link-requests/${token}/accept`,
            linkSchema
          ).pipe(Effect.as(null));
        },
      },
      "taskRequests.removeLink": {
        doing: true,
        run: (p) => {
          const id = params.string(p, "id");
          return change(
            "DELETE",
            route`/v1/comma/provider-links/${id}`,
            z.object({ removed: z.literal(true) }).strip()
          ).pipe(Effect.as(null));
        },
      },
      "collaborations.start": {
        doing: true,
        run: (p) => {
          const workspace = params.string(p, "workspace");
          const people = (p as { people?: unknown } | null)?.people ?? [];
          const emails = (p as { emails?: unknown } | null)?.emails ?? [];
          if (
            !Array.isArray(people) ||
            !Array.isArray(emails) ||
            people.length + emails.length === 0 ||
            people.some((id) => typeof id !== "string" || id === "") ||
            emails.some((email) => typeof email !== "string" || !email.includes("@"))
          )
            throw CoreError.invalid("people is required");
          const content = params.string(p, "content", 16_000).trim();
          if (!content) throw CoreError.invalid("content is required");
          const title = params.optional(p, "title", 200)?.trim();
          // The server takes letters, digits, `_` and `-` only, and refuses the start otherwise.
          const key = params.string(p, "key", 128);
          if (!/^[A-Za-z0-9_-]+$/.test(key)) throw CoreError.invalid("key is invalid");
          return change(
            "POST",
            ownerPath(workspace, "/collaborations"),
            z
              .object({
                task: z.object({ id: z.string(), group_id: z.string() }).strip(),
              })
              .strip(),
            {
              people,
              ...(emails.length > 0 ? { emails } : {}),
              content,
              ...(title ? { title } : {}),
              client_request_id: key,
            }
          );
        },
      },
      "taskRequests.withdraw": {
        doing: true,
        run: (p) => {
          const request = params.string(p, "request");
          const workspace =
            params.optional(p, "workspace", 256) ??
            this.#workspaces.resolve("").workspace?.id;
          const path = `${route`/v1/comma/sent-task-requests/${request}/withdraw`}${workspace ? `?workspace_id=${encodeURIComponent(workspace)}` : ""}`;
          return change("POST", path, sentSchema).pipe(Effect.as(null));
        },
      },
      "taskRequests.updateSent": {
        doing: true,
        run: (p) => {
          const request = params.string(p, "request");
          const action = (p as { action?: unknown } | null)?.action;
          if (
            action !== "complete" &&
            action !== "cancel" &&
            action !== "archive" &&
            action !== "unarchive"
          ) {
            throw CoreError.invalid(
              "action must be complete, cancel, archive, or unarchive"
            );
          }
          const workspace =
            params.optional(p, "workspace", 256) ??
            this.#workspaces.resolve("").workspace?.id;
          const path = `${route`/v1/comma/sent-task-requests/${request}`}${workspace ? `?workspace_id=${encodeURIComponent(workspace)}` : ""}`;
          return change("PATCH", path, sentSchema, { action }).pipe(
            Effect.map((updated) => updated as TaskRequestSent)
          );
        },
      },
      "taskRequests.archiveIncoming": {
        doing: true,
        run: (p) => {
          const workspace = params.string(p, "workspace");
          const request = params.string(p, "request");
          return ctx.session.account().pipe(
            Effect.flatMap((account) =>
              ctx.api.request(
                account,
                "POST",
                ownerPath(workspace, route`/task-requests/${request}/archive`),
                incomingSchema
              )
            ),
            Effect.tap((row) =>
              Effect.sync(() => {
                const extras = this.#incomingExtras.get(workspace);
                extras?.delete(row.id);
                extras?.delete(request);
              })
            ),
            Effect.tap(() => this.#reread()),
            Effect.as(null)
          );
        },
      },
      "taskRequests.hide": {
        doing: true,
        run: (p) => {
          const request = params.string(p, "request");
          const workspace =
            params.optional(p, "workspace", 256) ??
            this.#workspaces.resolve("").workspace?.id;
          const path = `${route`/v1/comma/sent-task-requests/${request}`}${workspace ? `?workspace_id=${encodeURIComponent(workspace)}` : ""}`;
          return change(
            "DELETE",
            path,
            z.object({ hidden: z.literal(true) }).strip()
          ).pipe(Effect.as(null));
        },
      },
    });
  }

  /** A request to a workspace came or was withdrawn (the owner's task stream says so): every shown page reads again. */
  changed(): void {
    for (const topic of this.#topics()) this.#live.run(topic, this.#load(topic));
  }

  #topics(): Topic[] {
    return this.#ctx.kernel.store
      .liveTopics()
      .filter((t) => t.topic === "taskRequests");
  }

  /** After a change: every shown page reads again; a failed read shows on the page. */
  #reread(): Effect.Effect<void> {
    return Effect.forEach(this.#topics(), (topic) => this.#load(topic)).pipe(
      Effect.asVoid
    );
  }

  #updateIncoming(
    workspace: string,
    rows: TaskRequestIncoming[],
    pagination?: { cursor: string; next: string | null }
  ): void {
    for (const topic of this.#topics()) {
      const prefer = String(topic.prefer ?? "");
      const was = this.#shown.get(prefer);
      if (
        !was ||
        was.workspace !== workspace ||
        (pagination && was.incomingNextCursor !== pagination.cursor)
      )
        continue;
      let extras = this.#incomingExtras.get(workspace);
      if (!extras) this.#incomingExtras.set(workspace, (extras = new Map()));
      const byId = new Map(was.received?.map((row) => [row.id, row]));
      for (const row of rows) {
        if (byId.has(row.id) && !extras.has(row.id)) {
          if (pagination) continue;
        } else {
          extras.set(row.id, row);
        }
        byId.set(row.id, row);
      }
      const received = [...byId.values()];
      this.#shown.set(
        prefer,
        share(was, {
          ...was,
          received,
          incoming: received.filter((row) => row.status === "pending"),
          ...(pagination ? { incomingNextCursor: pagination.next } : {}),
        })
      );
      this.#ctx.kernel.store.invalidate(topic);
    }
  }

  #bumpSeq(prefer: string): number {
    const next = (this.#loadSeq.get(prefer) ?? 0) + 1;
    this.#loadSeq.set(prefer, next);
    return next;
  }

  /** The workspace a page prefers (the one it is in), else the first; then both sides' lists. */
  /**
   * One read per page at a time. Asked again while one runs (the task stream resyncs on every reconnect), it reads once
   * more after it, instead of starting a newer read that discards the running one's answer: reads asked faster than
   * they answer would otherwise never show anything.
   */
  #load(topic: Topic, askWorkspaces = true): Effect.Effect<void> {
    const prefer = String(topic.prefer ?? "");
    return Effect.suspend(() => {
      // The workspace the page reads now: a read of another one (the workspace switched) is not waited for.
      const account = this.#ctx.session.current();
      const target =
        (account &&
          this.#workspaces.resolveForAccount(
            account,
            prefer,
            prefer ? { strict: true } : undefined
          )?.id) ??
        null;
      const running = this.#reading.get(prefer);
      if (running && running.target === target) {
        running.again = { ask: (running.again?.ask ?? true) && askWorkspaces };
        return Effect.void;
      }
      const reading: Reading = { target, again: null };
      this.#reading.set(prefer, reading);
      return this.#read(topic, askWorkspaces).pipe(
        Effect.ensuring(
          Effect.sync(() => {
            if (this.#reading.get(prefer) === reading) this.#reading.delete(prefer);
            if (reading.again && this.#live.live(topic))
              this.#live.run(topic, this.#load(topic, reading.again.ask));
          })
        )
      );
    });
  }

  #read(topic: Topic, askWorkspaces: boolean): Effect.Effect<void> {
    const prefer = String(topic.prefer ?? "");
    const seq = this.#bumpSeq(prefer);
    return Effect.gen({ self: this }, function* () {
      const ctx = this.#ctx;
      const account = yield* ctx.session.account().pipe(Effect.option);
      if (Option.isNone(account) || this.#loadSeq.get(prefer) !== seq) return;
      const resolved = askWorkspaces
        ? yield* this.#workspaces.resolveOrRefresh(
            account.value,
            prefer,
            Priority.shown,
            prefer ? { strict: true } : undefined
          )
        : (this.#workspaces.resolveForAccount(
            account.value,
            prefer,
            prefer ? { strict: true } : undefined
          ) ?? null);
      if (this.#loadSeq.get(prefer) !== seq) return;
      const workspace = resolved?.id ?? null;
      const swarmEnabled =
        workspace !== null &&
        getWorkspaceCapabilities(resolved).has("cftSwarmRequests");
      const swarmOffAt = workspace ? this.#swarmOffAt.get(workspace) : undefined;
      const swarmTargetsAsked =
        swarmEnabled &&
        (swarmOffAt === undefined || ctx.now() - swarmOffAt >= SWARM_OFF_RECHECK_MS);
      if (prefer && !workspace) {
        if (this.#loadSeq.get(prefer) !== seq) return;
        this.#shown.set(prefer, { ...empty, workspace: null });
        this.#ctx.kernel.store.invalidate(topic);
        return;
      }
      const wsQuery = workspace ? `?workspace_id=${encodeURIComponent(workspace)}` : "";
      // Seconds until a workspace still being set up is asked again; null when no read said so.
      let provisioningWait: number | null = null;
      const get = <S extends z.ZodType>(path: string, schema: S) =>
        ctx.api
          .request(account.value, "GET", path, z.union([provisioningSchema, schema]))
          .pipe(
            Effect.flatMap((answer) => {
              const provisioning = provisioningSchema.safeParse(answer);
              if (!provisioning.success) return Effect.succeed(answer as z.output<S>);
              const wait = Math.min(
                Math.max(
                  provisioning.data.retry_after_seconds ?? PROVISIONING_WAIT_S.min,
                  PROVISIONING_WAIT_S.min
                ),
                PROVISIONING_WAIT_S.max
              );
              provisioningWait = Math.max(provisioningWait ?? 0, wait);
              return Effect.fail(
                new CoreError(
                  "workspace_provisioning",
                  "the workspace is being set up",
                  202
                )
              );
            }),
            Effect.option
          );
      const [
        incoming,
        grants,
        targets,
        sent,
        links,
        own,
        swarmSent,
        swarmTargets,
        cftPersonalLinks,
        blocks,
      ] = yield* Effect.all(
        [
          workspace
            ? // Every status: a person's page keeps what they asked after it is answered.
              get(ownerPath(workspace, "/task-requests?status=all"), incomingPageSchema)
            : Effect.succeedNone,
          workspace
            ? get(ownerPath(workspace, "/task-request-grants"), z.array(grantSchema))
            : Effect.succeedNone,
          get(`/v1/comma/task-request-targets${wsQuery}`, page(targetSchema)),
          get(`/v1/comma/sent-task-requests${wsQuery}`, page(sentSchema)),
          get("/v1/comma/provider-links", page(linkSchema)),
          workspace
            ? get(ownerPath(workspace, "/task-request-own"), ownSchema)
            : Effect.succeedNone,
          swarmEnabled
            ? get(ownerPath(workspace, "/swarm-requests"), swarmSentSchema)
            : Effect.succeedNone,
          swarmTargetsAsked
            ? ctx.api
                .request(
                  account.value,
                  "GET",
                  ownerPath(workspace, "/cft-swarm-targets"),
                  swarmTargetsSchema
                )
                .pipe(
                  Effect.tap(() =>
                    Effect.sync(() => this.#swarmOffAt.delete(workspace))
                  ),
                  Effect.tapError((error) =>
                    Effect.sync(() => {
                      if (error.code === SWARM_OFF)
                        this.#swarmOffAt.set(workspace, ctx.now());
                    })
                  ),
                  Effect.option
                )
            : Effect.succeedNone,
          resolved?.kind === "standard"
            ? get(personalLinkPath, z.object({ links: z.array(personalLinkSchema) }))
            : Effect.succeedNone,
          workspace && resolved?.kind === "team"
            ? get(ownerPath(workspace, "/task-request-blocks"), page(personSchema))
            : Effect.succeedNone,
        ],
        { concurrency: "unbounded" }
      );
      if (this.#loadSeq.get(prefer) !== seq) return;
      const was = this.#shown.get(prefer) ?? empty;
      const shownReceived = value(
        Option.map(incoming, ({ data }) => {
          const extras = workspace ? this.#incomingExtras.get(workspace) : undefined;
          if (!extras?.size) return data;
          const ids = new Set(data.map((row) => row.id));
          for (const id of ids) extras.delete(id);
          return [...data, ...extras.values()];
        }),
        was.received
      );
      const shownIncoming =
        shownReceived &&
        shownReceived.filter((request) => request.status === "pending");
      const shownGrants = value(
        grants as Option.Option<TaskRequestGrant[]>,
        was.grants
      );
      const shownTargets = value(
        Option.map(targets, (p) => p.data as TaskRequestTarget[]),
        was.targets
      );
      const shownBlocked =
        resolved?.kind === "team"
          ? value(
              Option.map(blocks, (p) => p.data as TaskRequestPerson[]),
              was.blocked ?? null
            )
          : null;
      const shownSent = value(
        Option.map(sent, (p) => p.data as TaskRequestSent[]),
        was.sent
      );
      // Read again whole: what did not change stays as it was (keep.ts).
      const next = share(was, {
        workspace,
        incoming: shownIncoming,
        received: shownReceived,
        incomingNextCursor: Option.isSome(incoming)
          ? (incoming.value.next_cursor ?? null)
          : was.incomingNextCursor,
        incomingPageCount: Option.isSome(incoming)
          ? incoming.value.data.filter((row) => row.status === "pending").length
          : was.incomingPageCount,
        grants: shownGrants,
        targets: shownTargets,
        sent: shownSent,
        ...(Option.isSome(swarmSent) ? { swarmSent: swarmSent.value } : {}),
        ...(Option.isSome(swarmTargets)
          ? { swarmTargets: swarmTargets.value.data }
          : {}),
        ...(Option.isSome(cftPersonalLinks)
          ? { cftPersonalLinks: cftPersonalLinks.value.links }
          : {}),
        // Without a workspace there are no grants: its people are those it may send to.
        people:
          shownTargets && (shownGrants || !workspace)
            ? contactsOf(
                workspace,
                shownGrants ?? [],
                shownTargets,
                shownReceived ?? [],
                shownSent ?? [],
                shownBlocked ?? []
              )
            : null,
        // Only a Team Workspace has blocks: other pages' values stay as they were.
        ...(shownBlocked === null ? {} : { blocked: shownBlocked }),
        links: value(
          Option.map(links, (p) => p.data as ProviderUserLink[]),
          was.links
        ),
        own: value(
          Option.map(own, (o) => o.mode),
          was.own
        ),
        error:
          // A workspace still being set up is not a failure: the page waits and reads again.
          provisioningWait === null &&
          // The own-request mode is not among them: a server without it leaves the switch out.
          ((workspace !== null && (Option.isNone(incoming) || Option.isNone(grants))) ||
            Option.isNone(targets) ||
            Option.isNone(sent) ||
            Option.isNone(links)),
      });
      this.#shown.set(prefer, next);
      ctx.kernel.store.invalidate(topic);
      let wait: number | null = provisioningWait;
      if (this.#shown.get(prefer)?.error) {
        const failures = (this.#failures.get(prefer) ?? 0) + 1;
        this.#failures.set(prefer, failures);
        wait = Math.min(FAILED_RETRY_S.first * 2 ** (failures - 1), FAILED_RETRY_S.max);
      } else this.#failures.delete(prefer);
      if (wait !== null && this.#live.live(topic))
        this.#live.run(
          topic,
          Effect.sleep(wait * 1000).pipe(
            Effect.andThen(
              Effect.suspend(() =>
                // Another read started meanwhile: it asks again itself if it must.
                this.#loadSeq.get(prefer) === seq ? this.#load(topic) : Effect.void
              )
            )
          )
        );
    });
  }
}
