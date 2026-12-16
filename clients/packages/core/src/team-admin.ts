// Settings › Team Workspace: the org of a Team Workspace as its members see it (`team-admin/overview`, `members`) and
// the writes an owner or admin makes from Comma (org profile, model policy, members, self-serve seats), plus leaving the
// org.
//
// The server shapes every answer by the viewer's live CFT role; the core keeps what it read and never derives a role
// or capability itself. Writes answer the server's error code (`CoreError.code`) for the UI to word.
//
// Bounds: one read in flight per shown topic (`Live`); each write is one request, then one read of each shown topic of
// that workspace. The slug check is one request per call (the UI debounces it; the server rate limits it).
import { lazySchema } from "@comma/chat-contract";
import { CoreError, Priority, type Topic, type Value } from "@comma/core-kernel";
import { Effect, Result } from "effect";
import { z } from "zod";
import { route } from "./api.ts";
import type {
  TeamAdminGeneralSaved,
  TeamAdminMemberPage,
  TeamAdminMembersValue,
  TeamAdminMemberWrite,
  TeamAdminModelsSaved,
  TeamAdminOverview,
  TeamAdminValue,
  TeamOrgRole,
  TeamSeatChange,
  TeamSeatSession,
  TeamSlugAvailability,
  TeamWorkspaceLeft,
} from "./contract.ts";
import { type Ctx, Live } from "./ctx.ts";
import type { Workspaces } from "./workspaces.ts";

const adminPath = (workspace: string) =>
  route`/v1/comma/workspaces/${workspace}/team-admin`;
const memberPath = (workspace: string, bftUserId: string) =>
  `${adminPath(workspace)}${route`/members/${bftUserId}`}`;

// ---- answers, as `BridgeForTeams.TeamWorkspaceAdminRead` and `CommaWeb.TeamWorkspaceAdminEndpoints` give them ----

const role = z.enum(["owner", "admin", "member"]);
const tier = z.enum(["managed", "self_serve", "unmanaged"]).nullable();
const credits = z.number().int();

const modelOptionSchema = lazySchema(() =>
  z
    .object({
      key: z.string().nullable().optional().default(null),
      label: z.string().nullable().optional().default(null),
      choice: z.unknown(),
    })
    .strip()
);

const overviewSchema = lazySchema(() =>
  z
    .object({
      workspace_id: z.string(),
      general: z
        .object({
          org_id: z.string(),
          name: z.string(),
          slug: z.string(),
          status: z.string().nullable().optional(),
          default_locale: z.string().nullable(),
          has_icon: z.boolean(),
          icon_hash: z.string().nullable(),
          icon_etag: z.string().nullable().optional(),
          my_role: role,
          member_count: z.number().int(),
          owner_count: z.number().int(),
          admin_count: z.number().int(),
          billing_tier: tier,
          billing_available: z.boolean(),
          subscription_active: z.boolean().nullable(),
          seat_limit: z.number().int().nullable(),
          cft_dashboard_url: z.string().nullable(),
        })
        .strip(),
      seats: z
        .object({
          seat_consumption_rule: z.string(),
          purchased_seats: z.number().int().nullable(),
          directory_member_count: z.number().int(),
          occupied_seats: z.number().int(),
          remaining_seats: z.number().int().nullable(),
          over_purchased_seats: z.boolean(),
          seat_limit: z.number().int().nullable().optional(),
          pending_target: z.number().int().nullable().optional(),
          pending_operation_key: z.string().nullable().optional(),
          active_bindings_count: z.number().int(),
          pending_bindings_count: z.number().int(),
        })
        .strip(),
      permissions: z
        .object({
          my_role: role,
          capabilities: z
            .object({
              can_update_org: z.boolean(),
              can_manage_members: z.boolean(),
              can_invite: z.boolean().optional(),
              can_manage_seats: z.boolean().optional(),
              can_topup: z.boolean().optional(),
              can_manage_models: z.boolean(),
              can_leave_org: z.boolean(),
              is_sole_owner: z.boolean(),
            })
            .strip(),
          model_policy: z
            .object({
              allowed_models: z.array(modelOptionSchema),
              default_router_model: modelOptionSchema.nullable(),
              default_task_model: modelOptionSchema.nullable(),
            })
            .strip()
            .nullable(),
          department_count: z.number().int().nullable(),
          search_grant_count: z.number().int().nullable(),
        })
        .strip(),
      security: z
        .object({
          sso_enabled: z.boolean(),
          provider: z.string().nullable().optional(),
          allowed_domains: z.array(z.string()).optional(),
          default_role: z.string().nullable().optional(),
          client_secret_configured: z.boolean().optional(),
          last_verified_at: z.string().nullable().optional(),
          cft_security_url: z.string().nullable().optional(),
        })
        .strip(),
      usage: z
        .object({
          billing_tier: tier,
          upgrade_placeholder: z.boolean().optional(),
          seat_subscription_status: z.string().nullable().optional(),
          can_topup: z.boolean().optional(),
          payer_label_kind: z.string(),
          available: z.boolean(),
          pool: z
            .object({
              status: z.enum([
                "not_provisioned",
                "no_active_window",
                "active",
                "exhausted",
              ]),
              period_start: z.string().nullable(),
              period_end: z.string().nullable(),
              granted_credits: credits.optional(),
              used_credits: credits.optional(),
              remaining_credits: credits.optional(),
              expiring_credits: credits.optional(),
              prepaid_credits: credits.optional(),
              default_member_cap_credits: credits.optional(),
            })
            .strip()
            .nullable(),
          me: z
            .object({
              status: z.string().nullable().optional(),
              cap_credits: credits.nullable(),
              cap_is_custom: z.boolean(),
              monthly_used_credits: credits,
              remaining_credits: credits.nullable(),
              effective_remaining_credits: credits.nullable().optional(),
            })
            .strip()
            .nullable(),
          exhaustion_state: z
            .enum(["none", "team_pool_exhausted", "member_cap_exhausted"])
            .nullable(),
        })
        .strip(),
      plugins: z
        .object({
          available: z.boolean(),
          catalog_count: z.number().int().optional(),
          installed_count: z.number().int().optional(),
          installed: z
            .array(
              z
                .object({
                  id: z.string(),
                  name: z.string(),
                  category: z.string().nullable().optional(),
                })
                .strip()
            )
            .optional(),
        })
        .strip(),
      skills: z
        .object({ available: z.boolean(), count: z.number().int().optional() })
        .strip(),
      mcp: z
        .object({
          available: z.boolean(),
          count: z.number().int().optional(),
          by_status: z
            .object({
              connected: z.number().int(),
              needs_authorization: z.number().int(),
              failed: z.number().int(),
            })
            .strip()
            .optional(),
          servers: z
            .array(
              z
                .object({
                  id: z.string(),
                  name: z.string(),
                  status: z.string(),
                  tools: z.number().int().optional(),
                })
                .strip()
            )
            .optional(),
        })
        .strip(),
    })
    .strip()
);

const memberPageSchema = lazySchema(() =>
  z
    .object({
      view: z.enum(["admin", "directory"]),
      members: z.array(
        z
          .object({
            bft_user_id: z.string(),
            name: z.string().nullable(),
            email: z.string().nullable(),
            role,
            joined_at: z.string().nullable(),
            is_self: z.boolean(),
            user_status: z.string().nullable().optional(),
            sso_provider: z.string().nullable().optional(),
            binding: z
              .object({
                binding_id: z.string(),
                binding_status: z.string(),
                binding_version: z.number().int(),
                comma_email: z.string().nullable(),
                team_workspace_id: z.string().nullable(),
              })
              .strip()
              .nullable()
              .optional(),
            usage: z
              .object({
                cap_credits: credits.nullable(),
                cap_is_custom: z.boolean(),
                monthly_used_credits: credits,
                remaining_credits: credits.nullable(),
              })
              .strip()
              .nullable()
              .optional(),
            avatar: z
              .object({ workspace_id: z.string(), avatar_id: z.string() })
              .strip()
              .nullable()
              .optional(),
          })
          .strip()
      ),
      total: z.number().int(),
      limit: z.number().int(),
      offset: z.number().int(),
      next_offset: z.number().int().nullable().optional().default(null),
      query: z.string().nullable().optional().default(null),
    })
    .strip()
);

const generalSavedSchema = lazySchema(() =>
  z
    .object({
      org_id: z.string(),
      name: z.string(),
      slug: z.string(),
      default_locale: z.string().nullable(),
      has_icon: z.boolean(),
      icon_hash: z.string().nullable(),
      team_projection_version: z.number().int(),
    })
    .strip()
);

const modelsSavedSchema = lazySchema(() =>
  z
    .object({
      org_id: z.string(),
      allowed_models: z.array(z.unknown()),
      default_router_model: z.unknown(),
      default_task_model: z.unknown(),
      team_projection_version: z.number().int(),
    })
    .strip()
);

const slugSchema = lazySchema(() =>
  z
    .object({
      slug: z.string(),
      available: z.boolean(),
      reason: z.enum(["invalid_format", "reserved", "taken"]).nullable(),
    })
    .strip()
);

const leftSchema = lazySchema(() =>
  z
    .object({
      status: z.string(),
      org_id: z.string(),
      workspace_id: z.string(),
      binding_version: z.number().int().nullable().optional().default(null),
      sync: z.string().nullable().optional().default(null),
    })
    .strip()
);

const memberWriteSchema = lazySchema(() => z.record(z.string(), z.unknown()));

const seatSessionSchema = lazySchema(() => z.object({ url: z.string() }).strip());

const seatChangeSchema = lazySchema(() =>
  z
    .object({
      operation_key: z.string(),
      quantity: z.number().int(),
      pending: z.boolean(),
    })
    .strip()
);

// ---- params ----

function text(raw: unknown, name: string, max = 256): string {
  const v = (raw as Record<string, unknown> | null)?.[name];
  if (typeof v !== "string" || v.trim() === "" || v.length > max)
    throw CoreError.invalid(`${name} is required`);
  return v.trim();
}

function has(raw: unknown, name: string): boolean {
  return (
    typeof raw === "object" &&
    raw !== null &&
    Object.prototype.hasOwnProperty.call(raw, name) &&
    (raw as Record<string, unknown>)[name] !== undefined
  );
}

function orgRole(raw: unknown, name: string): TeamOrgRole {
  const parsed = role.safeParse((raw as Record<string, unknown> | null)?.[name]);
  if (!parsed.success) throw CoreError.invalid(`${name} is owner, admin or member`);
  return parsed.data;
}

/** A seat count the server takes (`1..2^31-1`). */
function seatQuantity(raw: unknown): number {
  const v = (raw as Record<string, unknown> | null)?.quantity;
  if (typeof v !== "number" || !Number.isSafeInteger(v) || v < 1 || v > 2_147_483_647)
    throw CoreError.invalid("quantity is a whole number of seats, at least 1");
  return v;
}

/** One seat change intent's key, as the server takes it: 8–100 of `A-Za-z0-9_-`. */
function operationKey(raw: unknown): string {
  const v = (raw as Record<string, unknown> | null)?.operationKey;
  if (typeof v !== "string" || !/^[A-Za-z0-9_-]{8,100}$/.test(v))
    throw CoreError.invalid("operationKey is 8 to 100 letters, digits, _ or -");
  return v;
}

function nonNegativeInt(raw: unknown, name: string): number {
  const v = (raw as Record<string, unknown> | null)?.[name];
  if (typeof v !== "number" || !Number.isSafeInteger(v) || v < 0)
    throw CoreError.invalid(`${name} is a whole number of credits`);
  return v;
}

/** `PATCH …/general`: only the fields given, in the server's names. */
function generalBody(p: unknown): Record<string, unknown> {
  const body: Record<string, unknown> = {};
  if (has(p, "name")) body.name = text(p, "name", 200);
  if (has(p, "slug")) body.slug = text(p, "slug", 256).toLowerCase();
  if (has(p, "icon")) {
    const icon = (p as { icon: unknown }).icon;
    if (icon !== null && (typeof icon !== "string" || !icon.startsWith("data:image/")))
      throw CoreError.invalid("icon is an image data URL or null");
    body.icon = icon;
  }
  if (has(p, "defaultLocale")) {
    const locale = (p as { defaultLocale: unknown }).defaultLocale;
    if (locale !== null && typeof locale !== "string")
      throw CoreError.invalid("defaultLocale is a locale or null");
    body.default_locale = locale;
  }
  if (Object.keys(body).length === 0) throw CoreError.invalid("nothing to save");
  return body;
}

function modelsBody(p: unknown): Record<string, unknown> {
  const body: Record<string, unknown> = {};
  if (has(p, "allowedModels")) {
    const allowed = (p as { allowedModels: unknown }).allowedModels;
    if (!Array.isArray(allowed)) throw CoreError.invalid("allowedModels is a list");
    body.allowed_models = allowed;
  }
  if (has(p, "defaultRouterModel"))
    body.default_router_model = (
      p as { defaultRouterModel: unknown }
    ).defaultRouterModel;
  if (has(p, "defaultTaskModel"))
    body.default_task_model = (p as { defaultTaskModel: unknown }).defaultTaskModel;
  if (Object.keys(body).length === 0) throw CoreError.invalid("nothing to save");
  return body;
}

function pageQuery(topic: Topic): string {
  const params = new URLSearchParams();
  const limit = Number(topic.limit ?? "");
  const offset = Number(topic.offset ?? "");
  const query = String(topic.query ?? "").trim();
  params.set(
    "limit",
    String(Number.isInteger(limit) && limit >= 1 && limit <= 100 ? limit : 50)
  );
  if (Number.isInteger(offset) && offset > 0) params.set("offset", String(offset));
  if (query) params.set("query", query.slice(0, 100));
  return params.toString();
}

const loading = (workspace: string): TeamAdminValue => ({
  status: "loading",
  workspace,
  overview: null,
  error: null,
});

const loadingMembers = (workspace: string): TeamAdminMembersValue => ({
  status: "loading",
  workspace,
  page: null,
  error: null,
});

const errorCode = (error: unknown) =>
  error instanceof CoreError ? error.code : "unavailable";

export class TeamAdmin {
  readonly #ctx: Ctx;
  readonly #workspaces: Workspaces;
  readonly #live: Live;
  readonly #overviews = new Map<string, TeamAdminValue>();
  readonly #pages = new Map<string, TeamAdminMembersValue>();
  #accountKey: string | null = null;

  constructor(ctx: Ctx, workspaces: Workspaces) {
    this.#ctx = ctx;
    this.#workspaces = workspaces;
    this.#live = new Live(ctx.runner);
    const { kernel } = ctx;

    kernel.source("teamAdmin", {
      start: (topic) => this.#live.run(topic, this.#loadOverview(topic)),
      stop: (topic) => {
        this.#live.stop(topic);
        this.#overviews.delete(String(topic.workspace));
      },
      compute: (topic): Value => ({
        ok:
          this.#overviews.get(String(topic.workspace)) ??
          loading(String(topic.workspace)),
      }),
    });

    kernel.source("teamAdminMembers", {
      start: (topic) => this.#live.run(topic, this.#loadMembers(topic)),
      stop: (topic) => {
        this.#live.stop(topic);
        this.#pages.delete(pageKey(topic));
      },
      compute: (topic): Value => ({
        ok: this.#pages.get(pageKey(topic)) ?? loadingMembers(String(topic.workspace)),
      }),
    });

    ctx.session.onChange(() => {
      const key = ctx.session.accountKey();
      if (key === this.#accountKey) return;
      this.#accountKey = key;
      this.#overviews.clear();
      this.#pages.clear();
      for (const topic of this.#topics()) {
        this.#live.stop(topic);
        kernel.store.invalidate(topic);
        this.#live.run(topic, this.#load(topic));
      }
    });

    const write = <S extends z.ZodType>(
      method: "POST" | "PATCH" | "DELETE",
      path: string,
      schema: S,
      body: unknown,
      workspace: string
    ) =>
      this.#request(method, path, schema, body).pipe(
        Effect.tap(() => this.#reread(workspace)),
        // A refused write may mean the org changed under the page (a role, a member): read what is true now.
        Effect.tapError(() => this.#reread(workspace))
      );

    kernel.calls({
      "teamAdmin.refresh": {
        run: (p) => this.#reread(text(p, "workspace")).pipe(Effect.as(null)),
      },
      "teamAdmin.updateGeneral": {
        doing: true,
        run: (p) => {
          const workspace = text(p, "workspace");
          const body = generalBody(p);
          return write(
            "PATCH",
            `${adminPath(workspace)}/general`,
            generalSavedSchema,
            body,
            workspace
          ).pipe(
            // The org's name shows in the workspace switcher too.
            Effect.tap(() =>
              this.#workspaces.refresh(Priority.asked, true).pipe(Effect.ignore)
            ),
            Effect.map((saved): TeamAdminGeneralSaved => saved)
          );
        },
      },
      "teamAdmin.updateModels": {
        doing: true,
        run: (p) => {
          const workspace = text(p, "workspace");
          return write(
            "PATCH",
            `${adminPath(workspace)}/models`,
            modelsSavedSchema,
            modelsBody(p),
            workspace
          ).pipe(Effect.map((saved): TeamAdminModelsSaved => saved));
        },
      },
      "teamAdmin.checkSlug": {
        cancellable: true,
        run: (p) => {
          const slug = text(p, "slug", 256);
          return this.#request(
            "GET",
            `/v1/comma/me/team-workspaces/slug-availability?${new URLSearchParams({ slug })}`,
            slugSchema
          ).pipe(Effect.map((answer): TeamSlugAvailability => answer));
        },
      },
      "teamAdmin.leave": {
        doing: true,
        run: (p) => {
          const workspace = text(p, "workspace");
          return this.#request(
            "POST",
            route`/v1/comma/workspaces/${workspace}/leave`,
            leftSchema,
            {}
          ).pipe(
            Effect.tap(() =>
              this.#workspaces.refresh(Priority.asked, true).pipe(Effect.ignore)
            ),
            Effect.map((left): TeamWorkspaceLeft => left)
          );
        },
      },
      "teamAdmin.inviteMember": {
        doing: true,
        run: (p) => {
          const workspace = text(p, "workspace");
          const body: Record<string, unknown> = { email: text(p, "email", 320) };
          if (has(p, "role")) body.role = orgRole(p, "role");
          if (has(p, "commaEmail")) body.comma_email = text(p, "commaEmail", 320);
          if (has(p, "capCredits")) body.cap_credits = nonNegativeInt(p, "capCredits");
          return write(
            "POST",
            `${adminPath(workspace)}/members`,
            memberWriteSchema,
            body,
            workspace
          ).pipe(Effect.map((answer): TeamAdminMemberWrite => answer));
        },
      },
      "teamAdmin.updateMemberRole": {
        doing: true,
        run: (p) => {
          const workspace = text(p, "workspace");
          const member = text(p, "bftUserId");
          return write(
            "PATCH",
            `${memberPath(workspace, member)}/role`,
            memberWriteSchema,
            { role: orgRole(p, "role") },
            workspace
          ).pipe(Effect.map((answer): TeamAdminMemberWrite => answer));
        },
      },
      "teamAdmin.updateMemberCap": {
        doing: true,
        run: (p) => {
          const workspace = text(p, "workspace");
          const member = text(p, "bftUserId");
          const reset =
            (p as { resetToDefault?: unknown } | null)?.resetToDefault === true;
          const body = reset
            ? { reset_to_default: true }
            : { cap_credits: nonNegativeInt(p, "capCredits") };
          return write(
            "PATCH",
            `${memberPath(workspace, member)}/cap`,
            memberWriteSchema,
            body,
            workspace
          ).pipe(Effect.map((answer): TeamAdminMemberWrite => answer));
        },
      },
      "teamAdmin.unbindMember": {
        doing: true,
        run: (p) => {
          const workspace = text(p, "workspace");
          const member = text(p, "bftUserId");
          return write(
            "DELETE",
            `${memberPath(workspace, member)}/binding`,
            memberWriteSchema,
            undefined,
            workspace
          ).pipe(Effect.map((answer): TeamAdminMemberWrite => answer));
        },
      },
      "teamAdmin.removeMember": {
        doing: true,
        run: (p) => {
          const workspace = text(p, "workspace");
          const member = text(p, "bftUserId");
          return write(
            "DELETE",
            memberPath(workspace, member),
            memberWriteSchema,
            undefined,
            workspace
          ).pipe(Effect.map((answer): TeamAdminMemberWrite => answer));
        },
      },
      // Seats: each write is one request, then the org is read again (the seat limit, a change under way).
      "teamAdmin.seatCheckout": {
        doing: true,
        run: (p) => {
          const workspace = text(p, "workspace");
          return write(
            "POST",
            `${adminPath(workspace)}/seats/checkout`,
            seatSessionSchema,
            { quantity: seatQuantity(p) },
            workspace
          ).pipe(Effect.map((session): TeamSeatSession => ({ url: session.url })));
        },
      },
      "teamAdmin.changeSeats": {
        doing: true,
        run: (p) => {
          const workspace = text(p, "workspace");
          return write(
            "PATCH",
            `${adminPath(workspace)}/seats`,
            seatChangeSchema,
            { quantity: seatQuantity(p), operation_key: operationKey(p) },
            workspace
          ).pipe(Effect.map((change): TeamSeatChange => change));
        },
      },
      "teamAdmin.seatPortal": {
        doing: true,
        run: (p) => {
          const workspace = text(p, "workspace");
          return this.#request(
            "POST",
            `${adminPath(workspace)}/seats/portal`,
            seatSessionSchema,
            {}
          ).pipe(Effect.map((session): TeamSeatSession => ({ url: session.url })));
        },
      },
    });
  }

  #topics(): Topic[] {
    return this.#ctx.kernel.store
      .liveTopics()
      .filter((t) => t.topic === "teamAdmin" || t.topic === "teamAdminMembers");
  }

  #load(topic: Topic): Effect.Effect<void> {
    return topic.topic === "teamAdmin"
      ? this.#loadOverview(topic)
      : this.#loadMembers(topic);
  }

  /** Every shown topic of `workspace` reads again; a failed read shows on its page. */
  #reread(workspace: string): Effect.Effect<void> {
    return Effect.forEach(
      this.#topics().filter((t) => String(t.workspace) === workspace),
      (topic) => this.#load(topic),
      { concurrency: "unbounded" }
    ).pipe(Effect.asVoid);
  }

  #request<S extends z.ZodType>(
    method: "GET" | "POST" | "PATCH" | "DELETE",
    path: string,
    schema: S,
    body?: unknown
  ) {
    const ctx = this.#ctx;
    return ctx.session
      .account()
      .pipe(
        Effect.flatMap((account) =>
          ctx.api.request(account, method, path, schema, body)
        )
      );
  }

  #loadOverview(topic: Topic): Effect.Effect<void> {
    const workspace = String(topic.workspace);
    return Effect.gen({ self: this }, function* () {
      const read = yield* this.#request(
        "GET",
        `${adminPath(workspace)}/overview`,
        overviewSchema
      ).pipe(Effect.result);
      if (!this.#live.live(topic)) return;
      const was = this.#overviews.get(workspace);
      const next: TeamAdminValue = Result.isSuccess(read)
        ? {
            status: "ready",
            workspace,
            overview: read.success as TeamAdminOverview,
            error: null,
          }
        : {
            status: was?.overview ? "ready" : "error",
            workspace,
            overview: was?.overview ?? null,
            error: errorCode(read.failure),
          };
      this.#overviews.set(workspace, next);
      this.#ctx.kernel.store.invalidate(topic);
    });
  }

  #loadMembers(topic: Topic): Effect.Effect<void> {
    const workspace = String(topic.workspace);
    const key = pageKey(topic);
    return Effect.gen({ self: this }, function* () {
      const read = yield* this.#request(
        "GET",
        `${adminPath(workspace)}/members?${pageQuery(topic)}`,
        memberPageSchema
      ).pipe(Effect.result);
      if (!this.#live.live(topic)) return;
      const was = this.#pages.get(key);
      const next: TeamAdminMembersValue = Result.isSuccess(read)
        ? {
            status: "ready",
            workspace,
            page: memberPage(workspace, read.success),
            error: null,
          }
        : {
            status: was?.page ? "ready" : "error",
            workspace,
            page: was?.page ?? null,
            error: errorCode(read.failure),
          };
      this.#pages.set(key, next);
      this.#ctx.kernel.store.invalidate(topic);
    });
  }
}

/**
 * A read page with each member's avatar as a `FileSource`: the viewer's own as their profile avatar, a colleague's
 * through their active Team Workspace (`colleague-avatar`, as People reads it).
 */
function memberPage(
  workspace: string,
  read: z.output<typeof memberPageSchema>
): TeamAdminMemberPage {
  return {
    ...read,
    members: read.members.map(({ avatar, ...member }) => ({
      ...member,
      avatar: !avatar
        ? null
        : member.is_self
          ? { source: "avatar", revision: avatar.avatar_id }
          : {
              source: "colleague-avatar",
              workspace,
              colleague: avatar.workspace_id,
              revision: avatar.avatar_id,
            },
    })),
  };
}

function pageKey(topic: Topic): string {
  return `${String(topic.workspace)}\n${pageQuery(topic)}`;
}
