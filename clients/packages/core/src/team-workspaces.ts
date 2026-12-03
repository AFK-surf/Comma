import { getWorkspaceCapabilities } from "./workspace-capabilities.ts";
// Pending team workspace invitations, same-org colleague discovery/connect (§4.3), and creating a self-serve Team
// Workspace (`teamWorkspaces.checkSlug`, `teamWorkspaces.create`).
import { lazySchema } from "@comma/chat-contract";
import { CoreError, Priority, type Topic, type Value } from "@comma/core-kernel";
import { Effect, Option } from "effect";
import { z } from "zod";
import type { Account } from "./account.ts";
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
      avatar_id: z.string().nullable().optional(),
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

/**
 * A workspace still being set up (the account's own new Team Workspace) answers 202 `workspace_provisioning`: a shown
 * colleagues page stays loading and reads again after `retry_after_seconds`, clamped to 1–10 s, one read at a time.
 */
const provisioningSchema = lazySchema(() =>
  z
    .object({
      error: z.literal("workspace_provisioning"),
      retry_after_seconds: z.number().optional(),
    })
    .strip()
);
const PROVISIONING_WAIT_S = { min: 1, max: 10 };
const colleaguesAnswerSchema = lazySchema(() =>
  z.union([provisioningSchema, colleaguesResponseSchema])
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

/** A page whose colleagues are being read, waiting for the workspace list it asked for. */
const READING_COLLEAGUES = "reading";
export class TeamWorkspaces {
  readonly #ctx: Ctx;
  readonly #workspaces: Workspaces;
  readonly #taskRequests: TaskRequests;
  readonly #live: Live;
  #invitations: TeamWorkspaceInvitationsValue = emptyInvitations;
  #lastInvitationsRefreshAt = Number.NEGATIVE_INFINITY;
  readonly #colleagues = new Map<string, TeamColleaguesValue>();
  readonly #colleaguesReadFor = new Map<string, string>();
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
        this.#colleaguesReadFor.delete(String(topic.workspace ?? ""));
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
      this.#colleaguesReadFor.clear();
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

    // The list changed: a shown page reads again only when the workspace it resolves to is another one (or it never
    // resolved). Every session change also tells this listener, so reading on each would refetch the same list.
    workspaces.onChange(() => {
      const account = ctx.session.current();
      for (const topic of this.#colleagueTopics()) {
        const key = String(topic.workspace ?? "");
        const read = this.#colleaguesReadFor.get(key);
        if (
          read === READING_COLLEAGUES ||
          (read !== undefined &&
            account &&
            read === this.#colleaguesSource(account, key))
        )
          continue;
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

  /**
   * The workspace's task stream said a member of its org joined or left: each shown page of that workspace's
   * colleagues reads them again (one read per shown page; nothing when People is not shown).
   */
  colleaguesChanged(workspaceId: string): void {
    const account = this.#ctx.session.current();
    if (!account) return;
    for (const topic of this.#colleagueTopics()) {
      const key = String(topic.workspace ?? "");
      const resolved = this.#workspaces.resolveForAccount(account, key, {
        strict: key !== "",
      });
      if (resolved?.id === workspaceId)
        this.#live.run(topic, this.#loadColleagues(topic));
    }
  }

  /** A new create's idempotency key: 128 random bits, hex. */
  #idempotencyKey(): string {
    const bytes = new Uint8Array(16);
    this.#ctx.host.randomBytes(bytes);
    return [...bytes].map((b) => b.toString(16).padStart(2, "0")).join("");
  }

  /**
   * Which workspace a page's colleagues were read for, and whether it has org settings: the list is read again only
   * when that changes.
   */
  #colleaguesSource(account: Account, key: string): string {
    const workspace = this.#workspaces.resolveForAccount(account, key, {
      strict: key !== "",
    });
    return workspace
      ? `${workspace.id}:${getWorkspaceCapabilities(workspace).has("orgSettings")}`
      : "";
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
        // The list this read asks for tells the listener too: it leaves this read to finish.
        this.#colleaguesReadFor.set(key, READING_COLLEAGUES);
        yield* this.#workspaces.refresh(Priority.shown).pipe(Effect.ignore);
      }
      const workspace = this.#workspaces.resolveForAccount(account.value, key, {
        strict: key !== "",
      });
      this.#colleaguesReadFor.set(key, this.#colleaguesSource(account.value, key));
      if (!workspace || !getWorkspaceCapabilities(workspace).has("orgSettings")) {
        this.#colleagues.set(key, {
          status: "ready",
          workspaceId: workspace?.id ?? null,
          colleagues: [],
        });
        this.#ctx.kernel.store.invalidate(topic);
        return;
      }
      const answer = yield* this.#ctx.api
        .request(
          account.value,
          "GET",
          route`/v1/comma/workspaces/${workspace.id}/team-colleagues`,
          colleaguesAnswerSchema
        )
        .pipe(Effect.option);
      const provisioning = Option.isSome(answer)
        ? provisioningSchema.safeParse(answer.value)
        : null;
      if (provisioning?.success) {
        const wait = Math.min(
          Math.max(
            provisioning.data.retry_after_seconds ?? PROVISIONING_WAIT_S.min,
            PROVISIONING_WAIT_S.min
          ),
          PROVISIONING_WAIT_S.max
        );
        this.#colleagues.set(key, {
          status: "loading",
          workspaceId: workspace.id,
          colleagues: this.#colleagues.get(key)?.colleagues ?? [],
        });
        this.#ctx.kernel.store.invalidate(topic);
        if (this.#live.live(topic))
          this.#live.run(
            topic,
            Effect.sleep(wait * 1000).pipe(Effect.andThen(this.#loadColleagues(topic)))
          );
        return;
      }
      const result = Option.map(
        answer,
        (value) => value as z.output<typeof colleaguesResponseSchema>
      );
      if (Option.isSome(result)) {
        const rows = result.value.colleagues ?? result.value.data ?? [];
        const colleagues: TeamColleague[] = rows.map((row) => ({
          bftUserId: row.bft_user_id,
          commaUserId: row.comma_user_id ?? row.user_id ?? null,
          workspaceId: row.workspace_id ?? null,
          name: row.name ?? null,
          email: row.email ?? null,
          // Read through the colleague's workspace, so it shows before a connect.
          avatar:
            row.avatar_id && row.workspace_id
              ? {
                  source: "colleague-avatar",
                  workspace: workspace.id,
                  colleague: row.workspace_id,
                  revision: row.avatar_id,
                }
              : null,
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
