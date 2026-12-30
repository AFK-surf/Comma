// Coding sessions: Tasks that run on a cloud sandbox of their own with a GitHub repository checked out
// (`runs_on {kind: sandbox}`). Everything goes through the Comma API, which asks the sandbox's station through Salix,
// so web and desktop work the same and no station need be reached from here.
//
// - `coding.repos`, `coding.branches`: one page (100) of what the workspace's connected GitHub account reaches.
// - `coding.start`: a coding Task with its first message, owned by the person; made once per `key`. The files it
//   names (`chat.uploadTaskFile`) are listed in that message as the composer lists them: the server binds them to it and
//   the sandbox's station fetches them into its session's uploads, as for any message to the Task.
// - `coding.session`: where the session stands: its repository and branch, and its sandbox's state.
// - `coding.changes`: the session branch's changes, from the sandbox, or from GitHub once the sandbox is gone.
// - `coding.history`: a page of the Session's execution history and its token use, from the sandbox
//   (coding-history.ts makes the entries into items).
// - `coding.pullRequest`, `coding.updatePullRequest`, `coding.mergePullRequest`: open, edit and merge the branch's pull
//   request; what the core knows of it is the `codingPullRequest` topic (coding-pull-requests.ts).
// - `coding.terminal`: the link to the sandbox's web terminal on L4ES, which the member opens signed in with Comma.
// - `coding.keepalive`, `coding.releaseKeepalive`: the person's member sandbox keepalive, and releasing all its leases.
//
// - `coding.cachedRepos`, `coding.cachedBranches`: what the first page of each read last gave this account (kept as
//   account documents, so another account never sees it and every window of the account shares it), or null. A window
//   shows it at once and reads again behind. `coding.prefetchRepos` reads the repositories ahead of the window.
//
// Bounds: each call is one request, made when the person asks; reads of the same changes, repositories or branches asked
// while one is on its way (the Task's surfaces after a turn) share its answer. A prefetch asks nothing for a minute after
// a read and for 30 seconds after a failure. At most 40 first pages are kept per account, the least recently read go first.
import { lazySchema } from "@comma/chat-contract";
import { CoreError } from "@comma/core-kernel";
import { Deferred, Effect, Option } from "effect";
import { z } from "zod";
import { route } from "./api.ts";
import {
  composeMessageWithAttachments,
  MAX_ATTACHMENTS_PER_MESSAGE,
} from "./chat/model/protocol.ts";
import { historyItems } from "./coding-history.ts";
import { CODING_START_TEXT_MAX } from "./contract.ts";
import {
  pullRequestSchema,
  toCodingUsage,
  toPullRequest,
  usageSchema,
} from "./coding-wire.ts";
import { CodingPullRequests } from "./coding-pull-requests.ts";
import type {
  CodingChanges,
  CodingKeepalive,
  CodingHistory,
  CodingRepo,
  CodingSession,
} from "./contract.ts";
import type { Account } from "./account.ts";
import type { CommaLocale } from "@comma/i18n";
import type { Ctx } from "./ctx.ts";
import { refusedWithWhy } from "./refusal.ts";

const text = (raw: unknown, name: string, max = 256): string => {
  const v = (raw as Record<string, unknown> | null)?.[name];
  if (typeof v !== "string" || v.trim() === "" || v.length > max)
    throw CoreError.invalid(`${name} is required`);
  return v;
};

const PREFETCH_FRESH_MS = 60_000;
const PREFETCH_BACKOFF_MS = 30_000;
const KEPT_DOCS = 40;
const KEPT_INDEX = "codingKept";
const reposDoc = (workspace: string) => `codingRepos:${workspace}`;
const branchesDoc = (workspace: string, owner: string, name: string) =>
  `codingBranches:${workspace}/${owner}/${name}`;

/** A commit, named by its full sha. */
const SHA = /^[0-9a-f]{40}$/;

/** A description's longest: GitHub keeps 65 536 characters. */
const BODY_CHARS = 60_000;

const optional = (raw: unknown, name: string, max = 256): string | undefined => {
  const v = (raw as Record<string, unknown> | null)?.[name];
  return typeof v === "string" && v !== "" && v.length <= max ? v : undefined;
};

/** The workspace files `coding.start` names, at most a message's. */
const uploads = (raw: unknown): { name: string; path: string }[] => {
  const v = (raw as { uploads?: unknown } | null)?.uploads;
  if (v === undefined) return [];
  if (!Array.isArray(v) || v.length > MAX_ATTACHMENTS_PER_MESSAGE)
    throw CoreError.invalid("uploads are invalid");
  return v.map((u) => ({ name: text(u, "name", 1024), path: text(u, "path", 1024) }));
};

/** The first message `coding.start` sends: its words and the files it names, which may be them alone. */
const message = (raw: unknown): string => {
  const words = (raw as { text?: unknown } | null)?.text;
  const v = composeMessageWithAttachments(
    typeof words === "string" ? words : "",
    uploads(raw)
  );
  if (v.trim() === "" || v.length > CODING_START_TEXT_MAX)
    throw CoreError.invalid("text is required");
  return v;
};

const page = (raw: unknown): number => {
  const v = (raw as Record<string, unknown> | null)?.page;
  return typeof v === "number" && Number.isInteger(v) && v >= 1 && v <= 100 ? v : 1;
};

const browsePage = (raw: unknown): number => {
  const value = (raw as Record<string, unknown> | null)?.page;
  return typeof value === "number" && Number.isSafeInteger(value) && value >= 1
    ? value
    : 1;
};

const repoSchema = lazySchema(() =>
  z.object({
    owner: z.string(),
    name: z.string(),
    default_branch: z.string().nullish(),
    private: z.boolean().optional(),
    pushed_at: z.string().nullish(),
  })
);

const keepaliveQuotaSchema = lazySchema(() =>
  z.object({
    limit: z.number().int().min(0),
    occupied: z.number().int().min(0),
  })
);

const keepaliveFields = () => ({
  active: z.boolean(),
  until: z.string().nullable(),
  task_count: z.number().int().min(0),
  task_ids: z.array(z.string()),
  eligible: z.boolean().optional(),
  quota: keepaliveQuotaSchema.nullable().optional(),
  member_cap_credits: z.number().int().min(0).nullable().optional(),
  member_remaining_credits: z.number().int().min(0).nullable().optional(),
});

const keepaliveSchema = lazySchema(() => z.object(keepaliveFields()));

const releasedKeepaliveSchema = lazySchema(() =>
  z.object({ ...keepaliveFields(), released: z.number().int().min(0) })
);

const taskKeepaliveSchema = lazySchema(() =>
  z.object({
    keepalive_until: z.string().nullable(),
    quota: keepaliveQuotaSchema.nullable().optional(),
  })
);

const taskKeepaliveStatusSchema = lazySchema(() =>
  z.object({
    active: z.boolean(),
    keepalive_until: z.string().nullable(),
    sandbox_kind: z.enum(["member_coding_sandbox", "coding_sandbox"]).nullable(),
    eligible: z.boolean(),
    quota: keepaliveQuotaSchema.nullable().optional(),
    member_cap_credits: z.number().int().min(0).nullable().optional(),
    member_remaining_credits: z.number().int().min(0).nullable().optional(),
  })
);

const toKeepalive = (k: z.infer<typeof keepaliveSchema>): CodingKeepalive => ({
  active: k.active,
  until: k.until,
  taskCount: k.task_count,
  taskIds: k.task_ids,
  ...(k.eligible !== undefined ? { eligible: k.eligible } : {}),
  ...(k.quota !== undefined ? { quota: k.quota } : {}),
  ...(k.member_cap_credits !== undefined
    ? { memberCapCredits: k.member_cap_credits }
    : {}),
  ...(k.member_remaining_credits !== undefined
    ? { memberRemainingCredits: k.member_remaining_credits }
    : {}),
});

const toTaskKeepalive = (k: z.infer<typeof taskKeepaliveSchema>) => ({
  keepaliveUntil: k.keepalive_until,
  ...(k.quota !== undefined ? { quota: k.quota } : {}),
});

const toTaskKeepaliveStatus = (k: z.infer<typeof taskKeepaliveStatusSchema>) => ({
  active: k.active,
  keepaliveUntil: k.keepalive_until,
  sandboxKind: k.sandbox_kind,
  eligible: k.eligible,
  ...(k.quota !== undefined ? { quota: k.quota } : {}),
  ...(k.member_cap_credits !== undefined
    ? { memberCapCredits: k.member_cap_credits }
    : {}),
  ...(k.member_remaining_credits !== undefined
    ? { memberRemainingCredits: k.member_remaining_credits }
    : {}),
});

const pullRequestAnswer = lazySchema(() =>
  z.object({ pull_request: pullRequestSchema.nullable() })
);

const changesSchema = lazySchema(() =>
  z.object({
    source: z.enum(["sandbox", "github"]),
    base: z.string().optional(),
    branch: z.string().optional(),
    truncated: z.boolean().optional(),
    files: z
      .array(
        z.object({
          path: z.string(),
          status: z.string(),
          additions: z.number().nullish(),
          deletions: z.number().nullish(),
          patch: z.string().nullish(),
        })
      )
      .max(1000),
    pull_request: pullRequestSchema.nullish(),
    commits: z
      .array(
        z.object({
          sha: z.string(),
          title: z.string(),
          author: z.string().nullish(),
          at: z.string().nullish(),
        })
      )
      .max(250)
      .optional(),
    uncommitted: z.boolean().optional(),
  })
);

const historySchema = lazySchema(() =>
  z.object({
    available: z.boolean(),
    start: z.number().int().min(0),
    total: z.number().int().min(0),
    entries: z
      .array(
        z.object({
          at: z.string().nullable(),
          kind: z.string(),
          text: z.string(),
          tool: z.string().optional(),
          ok: z.boolean().optional(),
          callId: z.string().optional(),
          subagent: z.boolean().optional(),
        })
      )
      .max(200),
    usage: usageSchema.nullish(),
  })
);

const sessionSchema = lazySchema(() =>
  z.object({
    repo: z.object({
      owner: z.string(),
      name: z.string(),
      base_ref: z.string().nullish(),
      branch: z.string().nullish(),
    }),
    state: z.enum(["starting", "ready", "stopped", "lost", "failed", "ended"]),
    reason: z.string().nullish(),
  })
);

const base = (workspace: string) => route`/v1/comma/workspaces/${workspace}/coding`;

/**
 * Asks Task `taskId`'s sandbox to show its screen to the Task's owner, and gives the Device the sandbox runs as
 * (`coding.screen`). The sandbox shows it for three minutes from each ask (systems/station/src/mesh/device-mesh.ts
 * `STALE_MS`), so a view of that screen asks as it opens and again while it is open (screen-views.ts): nothing else
 * ends the showing, and a view that closed asks no more.
 */
export const askSandboxScreen = (ctx: Ctx, workspaceId: string, taskId: string) =>
  ctx.session.account().pipe(
    Effect.flatMap((account) =>
      ctx.api.request(
        account,
        "POST",
        `${base(workspaceId)}${route`/sessions/${taskId}`}/screen`,
        z.object({ device_id: z.string().min(1).max(256) }),
        {}
      )
    ),
    Effect.map(({ device_id }) => ({ deviceId: device_id }))
  );

/** How often an open view of a sandbox's screen asks again: three asks within what the station lets stand. */
export const SANDBOX_SCREEN_EVERY_MS = 60_000;

export function registerCoding(ctx: Ctx, locale: () => CommaLocale): void {
  const request = <S extends z.ZodType>(
    method: "GET" | "POST" | "PUT" | "PATCH" | "DELETE",
    path: string,
    schema: S,
    body?: unknown
  ) =>
    ctx.session
      .account()
      .pipe(
        Effect.flatMap((account) =>
          ctx.api.request(account, method, path, schema, body)
        )
      );

  const pullRequests = new CodingPullRequests(ctx, (workspaceId, taskId) =>
    request(
      "GET",
      `${base(workspaceId)}${route`/sessions/${taskId}`}/pull-request`,
      pullRequestAnswer
    ).pipe(
      Effect.map(({ pull_request }) =>
        pull_request ? toPullRequest(pull_request) : null
      )
    )
  );
  // The changes reads on their way, by what they read: one asked again meanwhile waits for the same answer.
  const changesReads = new Map<string, Deferred.Deferred<CodingChanges, CoreError>>();
  // The first-page reads of repositories and branches on their way, by account and what they read.
  const listReads = new Map<string, Deferred.Deferred<unknown, CoreError>>();
  const prefetchFailedAt = new Map<string, number>();

  /** Keeps a first page as an account document; beyond 40, the least recently read go. */
  const remember = (account: Account, name: string, value: unknown) => {
    const now = ctx.now();
    account.putDoc(name, value, now);
    const index = (account.doc<string[]>(KEPT_INDEX)?.value ?? []).filter(
      (n) => n !== name
    );
    index.push(name);
    for (const old of index.splice(0, Math.max(0, index.length - KEPT_DOCS)))
      account.deleteDoc(old);
    account.putDoc(KEPT_INDEX, index, now);
  };

  /** Runs `read` once for whoever asks the same `key` meanwhile, to its end even if the first asker lets go. */
  const once = <A>(key: string, read: Effect.Effect<A, CoreError>) =>
    Effect.gen(function* () {
      const shared = listReads.get(key);
      if (shared) return (yield* Deferred.await(shared)) as A;
      const answer = yield* Deferred.make<unknown, CoreError>();
      listReads.set(key, answer);
      ctx.runner.fork(
        read.pipe(
          Effect.exit,
          Effect.flatMap((exit) => Deferred.done(answer, exit)),
          Effect.ensuring(Effect.sync(() => listReads.delete(key)))
        )
      );
      return (yield* Deferred.await(answer)) as A;
    });

  const readRepos = (workspace: string) =>
    ctx.session.account().pipe(
      Effect.flatMap((account) =>
        once(
          `${account.dbName}\trepos\t${workspace}`,
          request(
            "GET",
            `${base(workspace)}/repos?page=1`,
            z.object({ repos: z.array(repoSchema).max(100) })
          ).pipe(
            Effect.map(({ repos }) =>
              repos.map(
                (r): CodingRepo => ({
                  owner: r.owner,
                  name: r.name,
                  defaultBranch: r.default_branch ?? null,
                  private: r.private ?? false,
                })
              )
            ),
            Effect.tap((repos) =>
              Effect.sync(() => remember(account, reposDoc(workspace), repos))
            )
          )
        )
      )
    );

  const readBranches = (workspace: string, owner: string, name: string) =>
    ctx.session.account().pipe(
      Effect.flatMap((account) =>
        once(
          `${account.dbName}\tbranches\t${workspace}/${owner}/${name}`,
          request(
            "GET",
            `${base(workspace)}${route`/repos/${owner}/${name}/branches`}?page=1`,
            z.object({ branches: z.array(z.string()).max(100) })
          ).pipe(
            Effect.map(({ branches }) => branches),
            Effect.tap((branches) =>
              Effect.sync(() =>
                remember(account, branchesDoc(workspace, owner, name), branches)
              )
            )
          )
        )
      )
    );

  ctx.kernel.calls({
    "coding.repos": {
      run: (p) => {
        const workspace = text(p, "workspaceId");
        if (page(p) === 1) return readRepos(workspace);
        return request(
          "GET",
          `${base(workspace)}/repos?page=${page(p)}`,
          z.object({ repos: z.array(repoSchema).max(100) })
        ).pipe(
          Effect.map(({ repos }) =>
            repos.map(
              (r): CodingRepo => ({
                owner: r.owner,
                name: r.name,
                defaultBranch: r.default_branch ?? null,
                private: r.private ?? false,
              })
            )
          )
        );
      },
    },
    "coding.cachedRepos": {
      run: (p) =>
        ctx.session.account().pipe(
          Effect.option,
          Effect.map(
            (account) =>
              (Option.isSome(account)
                ? account.value.doc<CodingRepo[]>(reposDoc(text(p, "workspaceId")))
                    ?.value
                : null) ?? null
          )
        ),
    },
    "coding.prefetchRepos": {
      run: (p) => {
        const workspace = text(p, "workspaceId");
        return ctx.session.account().pipe(
          Effect.flatMap((account) => {
            const now = ctx.now();
            const readAt = account.doc(reposDoc(workspace))?.readAt ?? 0;
            const key = `${account.dbName}\t${workspace}`;
            if (
              now - readAt < PREFETCH_FRESH_MS ||
              now - (prefetchFailedAt.get(key) ?? 0) < PREFETCH_BACKOFF_MS
            )
              return Effect.void;
            return readRepos(workspace).pipe(
              Effect.tapError(() =>
                Effect.sync(() => prefetchFailedAt.set(key, ctx.now()))
              ),
              Effect.ignore
            );
          }),
          Effect.ignore,
          Effect.as(null)
        );
      },
    },
    "coding.repoOwners": {
      run: (p) =>
        request(
          "GET",
          `${base(text(p, "workspaceId"))}/repo-owners?page=${browsePage(p)}`,
          z.object({
            owners: z
              .array(
                z.object({
                  login: z.string(),
                  kind: z.enum(["user", "organization"]),
                  avatar_url: z.string().nullish(),
                  avatar_ref: z.string().nullish(),
                })
              )
              .max(101),
            has_more: z.boolean(),
          })
        ).pipe(
          Effect.map((r) => ({
            owners: r.owners.map((owner) => ({
              login: owner.login,
              kind: owner.kind,
              avatarUrl: owner.avatar_url ?? null,
              avatarRef: owner.avatar_ref ?? null,
            })),
            hasMore: r.has_more,
          }))
        ),
    },
    "coding.repoSearch": {
      run: (p) => {
        const owner = text(p, "owner", 100);
        const kind = text(p, "kind");
        if (kind !== "user" && kind !== "organization")
          throw CoreError.invalid("Invalid repository owner kind");
        const term = (p as { query?: unknown }).query ?? "";
        if (typeof term !== "string" || term.length > 100)
          throw CoreError.invalid("Repository search is too long");
        const query = new URLSearchParams({
          owner,
          kind,
          q: term,
          page: String(browsePage(p)),
        });
        return request(
          "GET",
          `${base(text(p, "workspaceId"))}/repo-search?${query}`,
          z.object({
            repos: z.array(repoSchema).max(100),
            has_more: z.boolean(),
            limited: z.boolean(),
          })
        ).pipe(
          Effect.map((r) => ({
            repos: r.repos.map(
              (repo): CodingRepo => ({
                owner: repo.owner,
                name: repo.name,
                defaultBranch: repo.default_branch ?? null,
                private: repo.private ?? false,
              })
            ),
            hasMore: r.has_more,
            limited: r.limited,
          }))
        );
      },
    },
    "coding.branches": {
      run: (p) => {
        const workspace = text(p, "workspaceId");
        const owner = text(p, "owner", 100);
        const name = text(p, "name", 100);
        if (page(p) === 1) return readBranches(workspace, owner, name);
        return request(
          "GET",
          `${base(workspace)}${route`/repos/${owner}/${name}/branches`}?page=${page(p)}`,
          z.object({ branches: z.array(z.string()).max(100) })
        ).pipe(Effect.map(({ branches }) => branches));
      },
    },
    "coding.cachedBranches": {
      run: (p) =>
        ctx.session.account().pipe(
          Effect.option,
          Effect.map(
            (account) =>
              (Option.isSome(account)
                ? account.value.doc<string[]>(
                    branchesDoc(
                      text(p, "workspaceId"),
                      text(p, "owner", 100),
                      text(p, "name", 100)
                    )
                  )?.value
                : null) ?? null
          )
        ),
    },
    "coding.start": {
      doing: true,
      run: (p) => {
        const repo = (p as { repo?: Record<string, unknown> } | null)?.repo;
        const provider = (p as { model?: { provider?: unknown } } | null)?.model
          ?.provider;
        const model = (p as { model?: Record<string, unknown> } | null)?.model;
        const body = {
          client_request_id: text(p, "key", 128),
          text: message(p),
          // Without a repository the Task is a plain sandbox Task: the same sandbox, nothing checked out.
          ...(repo
            ? {
                repo: {
                  owner: text(repo, "owner", 100),
                  name: text(repo, "name", 100),
                  ...(optional(repo, "baseRef")
                    ? { base_ref: optional(repo, "baseRef") }
                    : {}),
                },
              }
            : {}),
          ...(provider === "claude" || provider === "codex"
            ? {
                model: {
                  provider,
                  ...(optional(model, "model")
                    ? { model: optional(model, "model") }
                    : {}),
                  ...(optional(model, "effort", 32)
                    ? { effort: optional(model, "effort", 32) }
                    : {}),
                },
              }
            : {}),
          ...(optional(p, "accountId", 128)
            ? { account_id: optional(p, "accountId", 128) }
            : {}),
        };
        return request(
          "POST",
          `${base(text(p, "workspaceId"))}/sessions`,
          z.object({ task_id: z.string(), group_id: z.string() }),
          body
        ).pipe(
          Effect.map((made) => ({ taskId: made.task_id, groupId: made.group_id })),
          // A refusal says why in the server's words, as a Task made anywhere else does.
          Effect.mapError((failure) => refusedWithWhy(failure, locale()))
        );
      },
    },
    "coding.session": {
      run: (p) =>
        request(
          "GET",
          `${base(text(p, "workspaceId"))}${route`/sessions/${text(p, "taskId")}`}`,
          sessionSchema
        ).pipe(
          Effect.map(
            (s): CodingSession => ({
              repo: {
                owner: s.repo.owner,
                name: s.repo.name,
                baseRef: s.repo.base_ref ?? null,
                branch: s.repo.branch ?? null,
              },
              state: s.state,
              reason: s.reason ?? null,
            })
          )
        ),
    },
    "coding.changes": {
      run: (p) => {
        const scope = p as { commit?: unknown; uncommitted?: unknown } | null;
        const query =
          typeof scope?.commit === "string" && SHA.test(scope.commit)
            ? `?commit=${scope.commit}`
            : scope?.uncommitted === true
              ? "?uncommitted=1"
              : "";
        const workspaceId = text(p, "workspaceId");
        const taskId = text(p, "taskId");
        const key = JSON.stringify([workspaceId, taskId, query]);
        // The whole branch's read carries its pull request, learned for every surface of the Task.
        const ticket = query === "" ? pullRequests.ticket() : null;
        const read = request(
          "GET",
          `${base(workspaceId)}${route`/sessions/${taskId}`}/changes${query}`,
          changesSchema
        ).pipe(
          Effect.map(
            (c): CodingChanges => ({
              source: c.source,
              base: c.base ?? null,
              branch: c.branch ?? null,
              truncated: c.truncated ?? false,
              files: c.files.map((f) => ({
                path: f.path,
                status: f.status,
                additions: f.additions ?? 0,
                deletions: f.deletions ?? 0,
                patch: f.patch ?? null,
              })),
              pullRequest: c.pull_request ? toPullRequest(c.pull_request) : null,
              commits: (c.commits ?? []).map((k) => ({
                sha: k.sha,
                title: k.title,
                author: k.author ?? "",
                at: k.at ?? null,
              })),
              uncommitted: c.uncommitted ?? false,
            })
          ),
          Effect.tap((changes) =>
            Effect.sync(() => {
              if (ticket !== null)
                pullRequests.learn(workspaceId, taskId, ticket, changes.pullRequest);
            })
          )
        );
        return Effect.gen(function* () {
          const shared = changesReads.get(key);
          if (shared) return yield* Deferred.await(shared);
          const answer = yield* Deferred.make<CodingChanges, CoreError>();
          changesReads.set(key, answer);
          // It runs to its end for whoever waits on it, even if the one that asked first lets go.
          ctx.runner.fork(
            read.pipe(
              Effect.exit,
              Effect.flatMap((exit) => Deferred.done(answer, exit)),
              Effect.ensuring(Effect.sync(() => changesReads.delete(key)))
            )
          );
          return yield* Deferred.await(answer);
        });
      },
    },
    "coding.history": {
      run: (p) => {
        const before = (p as { before?: unknown } | null)?.before;
        const query =
          typeof before === "number" && Number.isInteger(before) && before >= 0
            ? `?before=${before}`
            : "";
        return request(
          "GET",
          `${base(text(p, "workspaceId"))}${route`/sessions/${text(p, "taskId")}`}/history${query}`,
          historySchema
        ).pipe(
          Effect.map(
            (h): CodingHistory => ({
              available: h.available,
              start: h.start,
              total: h.total,
              items: historyItems(h.entries, h.start),
              usage: toCodingUsage(h.usage),
            })
          )
        );
      },
    },
    "coding.pullRequest": {
      doing: true,
      run: (p) => {
        const workspaceId = text(p, "workspaceId");
        const taskId = text(p, "taskId");
        const draft = (p as { draft?: unknown } | null)?.draft === true;
        const made = request(
          "POST",
          `${base(workspaceId)}${route`/sessions/${taskId}`}/pull-request`,
          z.object({
            url: z.string(),
            number: z.number().nullish(),
            title: z.string().nullish(),
          }),
          {
            draft,
            ...(optional(p, "title") ? { title: optional(p, "title") } : {}),
            ...(optional(p, "body", BODY_CHARS)
              ? { body: optional(p, "body", BODY_CHARS) }
              : {}),
          }
        ).pipe(
          Effect.map((pr) => ({
            url: pr.url,
            number: pr.number ?? null,
            title: pr.title ?? null,
          }))
        );
        return pullRequests
          .act(workspaceId, taskId, made, (pr) => ({
            // Made just now: open (or a draft); how it merges, its head and its checks come with the read that follows.
            url: pr.url,
            number: pr.number,
            title: pr.title,
            body: null,
            headSha: null,
            state: draft ? "draft" : "open",
            mergeable: "unknown",
            checks: null,
            newCommits: false,
          }))
          .pipe(
            Effect.tap(() =>
              Effect.sync(() =>
                ctx.runner.fork(
                  pullRequests.read(workspaceId, taskId).pipe(Effect.ignore)
                )
              )
            )
          );
      },
    },
    "coding.updatePullRequest": {
      doing: true,
      run: (p) => {
        const raw = p as { body?: unknown; ready?: unknown } | null;
        // A description may be cleared, so an empty one is sent as it is.
        const body =
          typeof raw?.body === "string" && raw.body.length <= BODY_CHARS
            ? raw.body
            : undefined;
        const workspaceId = text(p, "workspaceId");
        const taskId = text(p, "taskId");
        return pullRequests.act(
          workspaceId,
          taskId,
          request(
            "PATCH",
            `${base(workspaceId)}${route`/sessions/${taskId}`}/pull-request`,
            pullRequestAnswer,
            {
              ...(optional(p, "title") ? { title: optional(p, "title") } : {}),
              ...(body === undefined ? {} : { body }),
              ...(raw?.ready === true ? { ready: true } : {}),
            }
          ).pipe(
            Effect.map(({ pull_request }) =>
              pull_request ? toPullRequest(pull_request) : null
            )
          ),
          (pr) => pr
        );
      },
    },
    "coding.mergePullRequest": {
      doing: true,
      run: (p) => {
        const number = (p as { number?: unknown } | null)?.number;
        if (typeof number !== "number" || !Number.isSafeInteger(number) || number <= 0)
          throw CoreError.invalid("number must name the pull request");
        const headSha = text(p, "headSha", 40);
        if (!SHA.test(headSha))
          throw CoreError.invalid("headSha must be a full commit sha");
        const workspaceId = text(p, "workspaceId");
        const taskId = text(p, "taskId");
        return pullRequests.act(
          workspaceId,
          taskId,
          request(
            "POST",
            `${base(workspaceId)}${route`/sessions/${taskId}`}/pull-request/merge`,
            z.object({
              method: z.string(),
              pull_request: pullRequestSchema.nullable(),
            }),
            { number, head_sha: headSha }
          ).pipe(
            Effect.map(({ method, pull_request }) => ({
              method,
              pullRequest: pull_request ? toPullRequest(pull_request) : null,
            }))
          ),
          (merged) => merged.pullRequest
        );
      },
    },
    "coding.terminal": {
      doing: true,
      run: (p) =>
        request(
          "POST",
          `${base(text(p, "workspaceId"))}${route`/sessions/${text(p, "taskId")}`}/terminal`,
          z.object({ url: z.string().url() }),
          {}
        ).pipe(Effect.map(({ url }) => ({ url }))),
    },
    "coding.screen": {
      run: (p) => askSandboxScreen(ctx, text(p, "workspaceId"), text(p, "taskId")),
    },
    "coding.keepalive": {
      run: (p) =>
        request(
          "GET",
          `${base(text(p, "workspaceId"))}/sandbox/keepalive`,
          keepaliveSchema
        ).pipe(Effect.map(toKeepalive)),
    },
    "coding.releaseKeepalive": {
      doing: true,
      run: (p) =>
        request(
          "POST",
          `${base(text(p, "workspaceId"))}/sandbox/keepalive/release`,
          releasedKeepaliveSchema,
          {}
        ).pipe(Effect.map((k) => ({ ...toKeepalive(k), released: k.released }))),
    },
    "coding.taskKeepalive": {
      run: (p) =>
        request(
          "GET",
          `${base(text(p, "workspaceId"))}${route`/tasks/${text(p, "taskId")}`}/keepalive`,
          taskKeepaliveStatusSchema
        ).pipe(Effect.map(toTaskKeepaliveStatus)),
    },
    "coding.setTaskKeepalive": {
      doing: true,
      run: (p) => {
        const days = (p as { days?: unknown } | null)?.days;
        if (
          days !== undefined &&
          (typeof days !== "number" || !Number.isInteger(days) || days < 1 || days > 30)
        ) {
          throw CoreError.invalid("days must be an integer between 1 and 30");
        }
        return request(
          "PUT",
          `${base(text(p, "workspaceId"))}${route`/tasks/${text(p, "taskId")}`}/keepalive`,
          taskKeepaliveSchema,
          days === undefined ? {} : { days }
        ).pipe(Effect.map(toTaskKeepalive));
      },
    },
    "coding.deleteTaskKeepalive": {
      doing: true,
      run: (p) =>
        request(
          "DELETE",
          `${base(text(p, "workspaceId"))}${route`/tasks/${text(p, "taskId")}`}/keepalive`,
          taskKeepaliveSchema
        ).pipe(Effect.map(toTaskKeepalive)),
    },
  });
}
