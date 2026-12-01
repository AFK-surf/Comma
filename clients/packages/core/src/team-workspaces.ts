import { getWorkspaceCapabilities } from "./workspace-capabilities.ts";
// Pending team workspace invitations, same-org colleague discovery/connect (§4.3), and creating a self-serve Team
// Workspace (`teamWorkspaces.checkSlug`, `teamWorkspaces.create`).
import { lazySchema } from "@comma/chat-contract";
import { CoreError, Priority, type Topic, type Value } from "@comma/core-kernel";
import { Effect, Option } from "effect";
import { z } from "zod";
import { route } from "./api.ts";
import { workspaceSchema } from "./comma/schemas.ts";
import type {
  CreatedTeamWorkspace,
  TeamColleague,
  TeamColleaguesValue,
  TeamWorkspaceInvitation,
  TeamWorkspaceInvitationsValue,
  TeamWorkspaceSlugAvailability,
} from "./contract.ts";
import { type Ctx, Live } from "./ctx.ts";
import type { TaskRequests } from "./task-requests.ts";
import {
  TEAM_NAME_MAX,
  TEAM_SLUG_MAX,
  teamSlugFormatValid,
} from "./team-workspace-slug.ts";
import { toWorkspaceSummary, type Workspaces } from "./workspaces.ts";

const invitationSchema = lazySchema(() =>
  z
    .object({
      binding_id: z.string(),
      binding_version: z.number().int().nonnegative(),
      org_id: z.string(),
      org_name: z.string(),
      comma_email: z.string(),
      invited_at: z.string().nullable().optional(),
      invited_by_name: z.string().nullable().optional(),
      invited_by_email: z.string().nullable().optional(),
    })
    .strip()
);

const invitationsResponseSchema = lazySchema(() =>
  z
    .object({
      invitations: z.array(invitationSchema),
      degraded: z.boolean().optional(),
    })
    .strip()
);

const acceptInvitationResponseSchema = lazySchema(() =>
  z
    .object({
      workspace: workspaceSchema,
    })
    .strip()
);

const declineInvitationResponseSchema = lazySchema(() =>
  z
    .object({
      status: z.literal("declined"),
    })
    .strip()
);

const slugAvailabilitySchema = lazySchema(() =>
  z
    .object({
      slug: z.string(),
      available: z.boolean(),
      reason: z.enum(["invalid_format", "reserved", "taken"]).nullable().catch(null),
    })
    .strip()
);

const createdTeamWorkspaceSchema = lazySchema(() =>
  z
    .object({
      workspace: workspaceSchema,
      organization: z
        .object({ id: z.string(), name: z.string(), slug: z.string() })
        .strip(),
    })
    .strip()
);

/** The last create that did not succeed: a repeat of it sends its key again, so the server resumes it. */
type CreateAttempt = { name: string; slug: string; key: string };

const colleagueSchema = lazySchema(() =>
  z
    .object({
      bft_user_id: z.string(),
      comma_user_id: z.string().nullable().optional(),
      user_id: z.string().nullable().optional(),
      workspace_id: z.string().nullable().optional(),
      name: z.string().nullable().optional(),
      email: z.string().nullable().optional(),
      connected: z.boolean().optional(),
    })
    .strip()
);

const colleaguesResponseSchema = lazySchema(() =>
  z
    .object({
      colleagues: z.array(colleagueSchema).optional(),
      data: z.array(colleagueSchema).optional(),
    })
    .strip()
);

const connectColleagueResponseSchema = lazySchema(() => z.object({}).passthrough());

const INVITATIONS_TOPIC: Topic = { topic: "teamWorkspaceInvitations" };

const emptyInvitations: TeamWorkspaceInvitationsValue = {
  status: "loading",
  degraded: false,
  invitations: [],
};

const emptyColleagues: TeamColleaguesValue = {
  status: "loading",
  workspaceId: null,
  colleagues: [],
};

function requireString(raw: unknown, name: string): string {
  const value = (raw as Record<string, unknown> | null)?.[name];
  if (typeof value !== "string" || value.trim() === "" || value.length > 256) {
    throw CoreError.invalid(`${name} is required`);
  }
  return value.trim();
}

function requirePositiveInt(raw: unknown, name: string): number {
  const value = (raw as Record<string, unknown> | null)?.[name];
  if (typeof value !== "number" || !Number.isInteger(value) || value <= 0) {
    throw CoreError.invalid(`${name} must be a positive integer`);
  }
  return value;
}

export class TeamWorkspaces {
  readonly #ctx: Ctx;
  readonly #workspaces: Workspaces;
  readonly #taskRequests: TaskRequests;
  readonly #live: Live;
  #invitations: TeamWorkspaceInvitationsValue = emptyInvitations;
  #lastInvitationsRefreshAt = Number.NEGATIVE_INFINITY;
  readonly #colleagues = new Map<string, TeamColleaguesValue>();
  #accountKey: string | null = null;
  #lastCreate: CreateAttempt | null = null;

  constructor(ctx: Ctx, workspaces: Workspaces, taskRequests: TaskRequests) {
    this.#ctx = ctx;
    this.#workspaces = workspaces;
    this.#taskRequests = taskRequests;
    this.#live = new Live(ctx.runner);
    const { kernel } = ctx;

    kernel.source("teamWorkspaceInvitations", {
      start: (topic) => this.#live.run(topic, this.#loadInvitations()),
      stop: (topic) => this.#live.stop(topic),
      compute: (): Value => ({ ok: this.#invitations }),
    });

    kernel.source("teamColleagues", {
      start: (topic) => this.#live.run(topic, this.#loadColleagues(topic)),
      stop: (topic) => {
        this.#live.stop(topic);
        this.#colleagues.delete(String(topic.workspace ?? ""));
      },
      compute: (topic): Value => ({
        ok: this.#colleagues.get(String(topic.workspace ?? "")) ?? emptyColleagues,
      }),
    });

    ctx.session.onChange(() => {
      const key = ctx.session.accountKey();
      if (key === this.#accountKey) return;
      this.#accountKey = key;
      this.#lastCreate = null;
      this.#invitations = emptyInvitations;
      this.#lastInvitationsRefreshAt = Number.NEGATIVE_INFINITY;
      this.#colleagues.clear();
      if (this.#live.live(INVITATIONS_TOPIC)) {
        this.#live.stop(INVITATIONS_TOPIC);
        kernel.store.invalidate(INVITATIONS_TOPIC);
        this.#live.run(INVITATIONS_TOPIC, this.#loadInvitations());
      }
      for (const topic of this.#colleagueTopics()) {
        this.#live.stop(topic);
        kernel.store.invalidate(topic);
        this.#live.run(topic, this.#loadColleagues(topic));
      }
    });

    workspaces.onChange(() => {
      for (const topic of this.#colleagueTopics()) {
        this.#live.run(topic, this.#loadColleagues(topic));
      }
    });

    kernel.calls({
      "teamWorkspaceInvitations.refresh": {
        run: (p) => {
          const minIntervalMs = (p as { minIntervalMs?: unknown } | null)
            ?.minIntervalMs;
          if (
            minIntervalMs !== undefined &&
            (typeof minIntervalMs !== "number" ||
              !Number.isFinite(minIntervalMs) ||
              minIntervalMs < 0)
          ) {
            throw CoreError.invalid("minIntervalMs must be a non-negative number");
          }
          const now = ctx.now();
          if (
            typeof minIntervalMs === "number" &&
            now - this.#lastInvitationsRefreshAt < minIntervalMs
          ) {
            return Effect.succeed(null);
          }
          this.#lastInvitationsRefreshAt = now;
          return this.#loadInvitations().pipe(Effect.as(null));
        },
      },
      "teamWorkspaceInvitations.accept": {
        doing: true,
        run: (p) => {
          const bindingId = requireString(p, "bindingId");
          const bindingVersion = requirePositiveInt(p, "bindingVersion");
          return ctx.session.account().pipe(
            Effect.flatMap((account) =>
              ctx.api.request(
                account,
                "POST",
                route`/v1/comma/me/team-workspace-invitations/${bindingId}/accept`,
                acceptInvitationResponseSchema,
                { binding_version: bindingVersion }
              )
            ),
            Effect.tap(() =>
              Effect.all(
                [
                  this.#workspaces.refresh(Priority.asked, true).pipe(Effect.ignore),
                  this.#loadInvitations(),
                ],
                { concurrency: "unbounded" }
              )
            ),
            Effect.tapError(() => this.#loadInvitations().pipe(Effect.ignore)),
            Effect.map((response) => ({
              workspace: response.workspace
                ? toWorkspaceSummary(response.workspace)
                : null,
            }))
          );
        },
      },
      "teamWorkspaceInvitations.decline": {
        doing: true,
        run: (p) => {
          const bindingId = requireString(p, "bindingId");
          const bindingVersion = requirePositiveInt(p, "bindingVersion");
          return ctx.session.account().pipe(
            Effect.flatMap((account) =>
              ctx.api.request(
                account,
                "POST",
                route`/v1/comma/me/team-workspace-invitations/${bindingId}/decline`,
                declineInvitationResponseSchema,
                { binding_version: bindingVersion }
              )
            ),
            Effect.tap(() => this.#loadInvitations()),
            Effect.tapError(() => this.#loadInvitations().pipe(Effect.ignore)),
            Effect.as(null)
          );
        },
      },
      "teamWorkspaces.checkSlug": {
        run: (p) => {
          const raw = (p as { slug?: unknown } | null)?.slug;
          if (typeof raw !== "string" || raw.length > 256)
            throw CoreError.invalid("slug is required");
          const slug = raw.trim().toLowerCase();
          // Out of format the server answers the same, from its own policy: no request for it.
          if (!teamSlugFormatValid(slug))
            return Effect.succeed<TeamWorkspaceSlugAvailability>({
              available: false,
              normalizedSlug: slug,
              reason: "invalid_format",
            });
          return ctx.session.account().pipe(
            Effect.flatMap((account) =>
              ctx.api.request(
                account,
                "GET",
                `/v1/comma/me/team-workspaces/slug-availability?slug=${encodeURIComponent(slug)}`,
                slugAvailabilitySchema
              )
            ),
            Effect.map(
              (answer): TeamWorkspaceSlugAvailability => ({
                available: answer.available,
                normalizedSlug: answer.slug,
                reason: answer.available ? null : (answer.reason ?? "taken"),
              })
            )
          );
        },
      },
      "teamWorkspaces.create": {
        doing: true,
        run: (p) => {
          const params = p as { name?: unknown; slug?: unknown } | null;
          const name = typeof params?.name === "string" ? params.name.trim() : "";
          if (!name || name.length > TEAM_NAME_MAX)
            throw CoreError.invalid("name is required");
          const rawSlug = params?.slug;
          if (rawSlug !== undefined && typeof rawSlug !== "string")
            throw CoreError.invalid("slug must be a string");
          const slug = (rawSlug ?? "").trim().toLowerCase();
          if (slug.length > TEAM_SLUG_MAX) throw CoreError.invalid("slug is too long");
          const last = this.#lastCreate;
          const attempt: CreateAttempt =
            last && last.name === name && last.slug === slug
              ? last
              : { name, slug, key: this.#idempotencyKey() };
          this.#lastCreate = attempt;
          return ctx.session.account().pipe(
            Effect.flatMap((account) =>
              ctx.api
                .request(
                  account,
                  "POST",
                  "/v1/comma/me/team-workspaces",
                  createdTeamWorkspaceSchema,
                  {
                    name,
                    ...(slug ? { slug } : {}),
                    idempotency_key: attempt.key,
                  }
                )
                .pipe(
                  Effect.flatMap((created) =>
                    Effect.gen({ self: this }, function* () {
                      if (this.#lastCreate === attempt) this.#lastCreate = null;
                      // The new workspace is in the list before it is selected; a failed read still selects it, and
                      // the next read shows it.
                      yield* this.#workspaces
                        .refresh(Priority.asked, true)
                        .pipe(Effect.ignore);
                      if (!account.closed)
                        this.#workspaces.select(account, created.workspace.id);
                      return {
                        workspace: toWorkspaceSummary(created.workspace),
                        organization: created.organization,
                      } satisfies CreatedTeamWorkspace;
                    })
                  )
                )
            )
          );
        },
      },
      "teamColleagues.connect": {
        doing: true,
        run: (p) => {
          const workspace = requireString(p, "workspace");
          const targetWorkspaceId = requireString(p, "targetWorkspaceId");
          return ctx.session.account().pipe(
            Effect.flatMap((account) => {
              const resolved = this.#workspaces.resolveForAccount(account, workspace, {
                strict: true,
              });
              if (!resolved) {
                return Effect.fail(
                  CoreError.invalid("workspace is not in active list")
                );
              }
              return ctx.api.request(
                account,
                "POST",
                route`/v1/comma/workspaces/${resolved.id}/team-colleagues/connect`,
                connectColleagueResponseSchema,
                { colleague_workspace_id: targetWorkspaceId }
              );
            }),
            Effect.tap(() =>
              Effect.sync(() => {
                for (const topic of this.#colleagueTopics()) {
                  this.#live.run(topic, this.#loadColleagues(topic));
                }
                this.#taskRequests.changed();
              })
            ),
            Effect.as(null)
          );
        },
      },
    });
  }

  /** A new create's idempotency key: 128 random bits, hex. */
  #idempotencyKey(): string {
    const bytes = new Uint8Array(16);
    this.#ctx.host.randomBytes(bytes);
    return [...bytes].map((b) => b.toString(16).padStart(2, "0")).join("");
  }

  #colleagueTopics(): Topic[] {
    return this.#ctx.kernel.store
      .liveTopics()
      .filter((topic) => topic.topic === "teamColleagues");
  }

  #loadInvitations(): Effect.Effect<void> {
    return Effect.gen({ self: this }, function* () {
      const account = yield* this.#ctx.session.account().pipe(Effect.option);
      if (Option.isNone(account)) return;
      const result = yield* this.#ctx.api
        .request(
          account.value,
          "GET",
          "/v1/comma/me/team-workspace-invitations",
          invitationsResponseSchema
        )
        .pipe(Effect.option);
      if (Option.isSome(result)) {
        const invitations: TeamWorkspaceInvitation[] = result.value.invitations.map(
          (item) => ({
            bindingId: item.binding_id,
            bindingVersion: item.binding_version,
            orgId: item.org_id,
            orgName: item.org_name,
            commaEmail: item.comma_email,
            invitedAt: item.invited_at ?? null,
            invitedByName: item.invited_by_name ?? null,
            invitedByEmail: item.invited_by_email ?? null,
          })
        );
        this.#invitations = {
          status: "ready",
          degraded: result.value.degraded === true,
          invitations,
        };
      } else {
        this.#invitations = {
          status: "error",
          degraded: true,
          invitations: this.#invitations.invitations,
        };
      }
      this.#ctx.kernel.store.invalidate(INVITATIONS_TOPIC);
    });
  }

  #loadColleagues(topic: Topic): Effect.Effect<void> {
    const key = String(topic.workspace ?? "");
    return Effect.gen({ self: this }, function* () {
      const account = yield* this.#ctx.session.account().pipe(Effect.option);
      if (Option.isNone(account)) return;
      if (!this.#workspaces.list(account.value)) {
        yield* this.#workspaces.refresh(Priority.shown).pipe(Effect.ignore);
      }
      const workspace = this.#workspaces.resolveForAccount(account.value, key, {
        strict: key !== "",
      });
      if (!workspace || !getWorkspaceCapabilities(workspace).has("orgSettings")) {
        this.#colleagues.set(key, {
          status: "ready",
          workspaceId: workspace?.id ?? null,
          colleagues: [],
        });
        this.#ctx.kernel.store.invalidate(topic);
        return;
      }
      const result = yield* this.#ctx.api
        .request(
          account.value,
          "GET",
          route`/v1/comma/workspaces/${workspace.id}/team-colleagues`,
          colleaguesResponseSchema
        )
        .pipe(Effect.option);
      if (Option.isSome(result)) {
        const rows = result.value.colleagues ?? result.value.data ?? [];
        const colleagues: TeamColleague[] = rows.map((row) => ({
          bftUserId: row.bft_user_id,
          commaUserId: row.comma_user_id ?? row.user_id ?? null,
          workspaceId: row.workspace_id ?? null,
          name: row.name ?? null,
          email: row.email ?? null,
          connected: row.connected === true,
        }));
        this.#colleagues.set(key, {
          status: "ready",
          workspaceId: workspace.id,
          colleagues,
        });
      } else {
        const previous = this.#colleagues.get(key);
        this.#colleagues.set(key, {
          status: "error",
          workspaceId: workspace.id,
          colleagues: previous?.colleagues ?? [],
        });
      }
      this.#ctx.kernel.store.invalidate(topic);
    });
  }
}
