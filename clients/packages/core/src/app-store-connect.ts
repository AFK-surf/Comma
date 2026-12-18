// App Store Connect in the sidebar: the plugin's account in a workspace (`ascStatus`) and one view of it each tab shows
// (`ascView`: TestFlight, ASO, App Review, Sales Reports, Xcode Cloud, App Information, In-App Purchases, App Clips).
// Nothing is kept on the device: a view is read when a tab shows it and again on `asc.refresh` or after a change made
// from it (`asc.act`). A view without an app names reads the account's status first, for its default app.
// The New Tab page's launch readiness (`ascSummary`) is one line per view from the server's short-lived summary; it
// is read while it shows, and again (past the server's cache) after a change, a refresh or a new default app.
//
// Bounds: one status read in flight per workspace; one summary read in flight per shown summary (one per workspace
// and language); one read in flight per shown view; one change in flight per view;
// one Xcode Cloud build read in detail per `asc.xcodeCloud.build`: the newest run once it failed, another when opened.
import { CoreError, share, type Topic, type Value } from "@comma/core-kernel";
import { Effect, Result } from "effect";
import { z } from "zod";
import { route } from "./api.ts";
import type {
  AscAppClips,
  AscAppReview,
  AscAso,
  AscBetaGroup,
  AscBuild,
  AscTestflight,
  AscXcodeCloud,
  AscXcodeCloudBuild,
  AscViewData,
  AscProblem,
  AscStatus,
  AscStatusValue,
  AscScreenshots,
  AscScreenshotsValue,
  AscSummary,
  AscSummaryValue,
  AscViewName,
  AscViewValue,
} from "./contract.ts";
import { TOPIC_SPECS } from "./contract.ts";
import { type Ctx, Live } from "./ctx.ts";

const PLUGIN = "app-store-connect";
const VIEWS: readonly AscViewName[] = [
  "testflight",
  "aso",
  "app-review",
  "sales-reports",
  "xcode-cloud",
  "app-info",
  "iap",
  "app-clips",
];
/** The changes each view may make, by the path under the view (`""`: the view's own path). */
const OPS: Record<AscViewName, readonly string[]> = {
  testflight: ["builds", "groups", "testers"],
  aso: ["metadata", "reviews/reply", "analytics/enable", "keyword-ranks"],
  "app-review": [""],
  "sales-reports": [],
  "xcode-cloud": ["builds"],
  "app-info": [],
  iap: [],
  "app-clips": [""],
};
const PROBLEMS = new Set<string>([
  "plugin_disabled",
  "not_connected",
  "reauthorization_required",
]);

const base = (workspace: string) =>
  route`/v1/comma/workspaces/${workspace}/plugins/${PLUGIN}`;

const appSchema = z.object({
  id: z.string(),
  name: z.string(),
  bundle_id: z.string(),
  sku: z.string().nullish(),
  primary_locale: z.string().nullish(),
  icon_url: z.string().nullish(),
});
const statusSchema = z.object({
  plugin_enabled: z.boolean(),
  connected: z.boolean(),
  needs_reauthorization: z.boolean(),
  has_vendor_number: z.boolean(),
  default_app_id: z.string().nullable(),
  default_app_name: z.string().nullable(),
  default_bundle_id: z.string().nullable(),
  default_app_icon_url: z.string().nullish(),
  apps: z.array(appSchema),
});
const summarySchema = z.object({
  app_id: z.string(),
  cached: z.boolean(),
  generated_at: z.string().nullish(),
  items: z.array(
    z.object({
      view: z.enum(VIEWS as unknown as [AscViewName, ...AscViewName[]]),
      text: z.string(),
      tone: z.enum(["attention", "progress", "neutral"]),
    })
  ),
});
const connectSchema = z.object({
  status: z.string(),
  group_id: z.string().nullish(),
  conversation_id: z.string().nullish(),
});
// A view's body is the server's own shape (contract.ts `AscViewData`), read as it is.
const viewSchema = z.record(z.string(), z.unknown());
const anySchema = z.unknown();

const params = {
  string(raw: unknown, name: string, max = 256): string {
    const v = (raw as Record<string, unknown> | null)?.[name];
    if (typeof v !== "string" || v === "" || v.length > max)
      throw CoreError.invalid(`${name} is required`);
    return v;
  },
  optional(raw: unknown, name: string, max = 256): string {
    const v = (raw as Record<string, unknown> | null)?.[name];
    if (v === undefined || v === "") return "";
    if (typeof v !== "string" || v.length > max)
      throw CoreError.invalid(`${name} must be a string`);
    return v;
  },
  view(raw: unknown): AscViewName {
    const v = (raw as { view?: unknown } | null)?.view;
    if (!VIEWS.includes(v as AscViewName))
      throw CoreError.invalid(`view must be one of ${VIEWS.join(", ")}`);
    return v as AscViewName;
  },
};

/** Why a read failed, in the plugin's own words where it gave them. */
export function ascProblem(error: CoreError): AscProblem {
  if (PROBLEMS.has(error.code)) return error.code as AscProblem;
  const detail = (error.detail as { code?: unknown } | null)?.code;
  if (typeof detail === "string" && PROBLEMS.has(detail)) return detail as AscProblem;
  return "load_failed";
}

/**
 * What a TestFlight change makes of its read: a build given to or taken back from groups, sent to Beta review or
 * expired; a group's public link or limit; a tester out of a group. `null` for the changes this does not cover.
 */
function testflightOptimistic(
  op: string,
  body: Record<string, unknown>,
  tf: AscTestflight
): AscTestflight | null {
  const ids = Array.isArray(body.beta_group_ids) ? body.beta_group_ids.map(String) : [];
  if (op === "builds") {
    const change = (build: AscBuild): AscBuild | null => {
      switch (body.action) {
        case "add_to_groups": {
          const added = tf.beta_groups
            .filter(
              (group) =>
                ids.includes(group.id) &&
                !build.beta_groups.some((ref) => ref.id === group.id)
            )
            .map((group) => ({
              id: group.id,
              name: group.name,
              is_internal_group: group.is_internal_group,
            }));
          const external =
            added.some((group) => !group.is_internal_group) &&
            !build.beta_groups.some((group) => !group.is_internal_group);
          return {
            ...build,
            beta_groups: [...build.beta_groups, ...added],
            // A build's first external group waits for it to be sent to Beta review, unless Apple approved it.
            ...(external && build.beta_review_state !== "APPROVED"
              ? { external_build_state: "READY_FOR_BETA_SUBMISSION" }
              : {}),
          };
        }
        case "remove_from_groups":
          return {
            ...build,
            beta_groups: build.beta_groups.filter((group) => !ids.includes(group.id)),
          };
        case "submit_beta_review":
          return {
            ...build,
            beta_review_state: "WAITING_FOR_REVIEW",
            external_build_state: "WAITING_FOR_BETA_REVIEW",
          };
        case "expire":
          return {
            ...build,
            expired: true,
            expires_in_days: 0,
            internal_build_state: "EXPIRED",
            external_build_state: "EXPIRED",
          };
        default:
          return null;
      }
    };
    const target = tf.builds.find((build) => build.id === body.build_id);
    const next = target ? change(target) : null;
    if (!next) return null;
    return {
      ...tf,
      builds: tf.builds.map((build) => (build.id === next.id ? next : build)),
    };
  }
  if (op === "groups" && body.action === "update") {
    const patch: Partial<AscBetaGroup> = {};
    if (typeof body.public_link_enabled === "boolean")
      patch.public_link_enabled = body.public_link_enabled;
    if (typeof body.public_link_limit_enabled === "boolean")
      patch.public_link_limit_enabled = body.public_link_limit_enabled;
    if (typeof body.public_link_limit === "number")
      patch.public_link_limit = body.public_link_limit;
    return {
      ...tf,
      beta_groups: tf.beta_groups.map((group) =>
        group.id === body.beta_group_id ? { ...group, ...patch } : group
      ),
    };
  }
  if (op === "testers" && body.action === "remove" && ids.length) {
    const tester = tf.beta_testers.find((one) => one.id === body.tester_id);
    if (!tester) return null;
    const left = ids.filter((id) => tester.beta_group_ids.includes(id));
    return {
      ...tf,
      beta_testers: tf.beta_testers.map((one) =>
        one.id === tester.id
          ? {
              ...one,
              beta_group_ids: one.beta_group_ids.filter((id) => !left.includes(id)),
            }
          : one
      ),
      beta_groups: tf.beta_groups.map((group) =>
        left.includes(group.id)
          ? { ...group, tester_count: Math.max(0, group.tester_count - 1) }
          : group
      ),
    };
  }
  return null;
}

/**
 * What a change makes of a view's read, before App Store Connect answers: a build's new notes for testers, one more
 * tester in a group, a reply under a review, a language's page text, analytics turned on, a submission sent to
 * App Review or withdrawn, its review information. Other changes leave the read as it is until it is read again.
 */
export function ascOptimistic(
  view: AscViewName,
  op: string,
  body: Record<string, unknown>,
  data: AscViewData[AscViewName]
): AscViewData[AscViewName] {
  if (view === "testflight") {
    const next = testflightOptimistic(op, body, data as AscTestflight);
    if (next) return next;
  }
  if (view === "testflight" && op === "builds" && body.action === "set_what_to_test") {
    const tf = data as AscTestflight;
    const locale = String(body.locale ?? "");
    const whatsNew = String(body.whats_new ?? "");
    return {
      ...tf,
      builds: tf.builds.map((build) => {
        if (build.id !== body.build_id) return build;
        const has = build.what_to_test.some((note) => note.locale === locale);
        return {
          ...build,
          what_to_test: has
            ? build.what_to_test.map((note) =>
                note.locale === locale ? { ...note, whats_new: whatsNew } : note
              )
            : [
                ...build.what_to_test,
                { id: `pending-${locale}`, locale, whats_new: whatsNew },
              ],
        };
      }),
    };
  }
  if (view === "testflight" && op === "testers" && body.action === "invite") {
    const tf = data as AscTestflight;
    const groups = Array.isArray(body.beta_group_ids) ? body.beta_group_ids : [];
    return {
      ...tf,
      beta_groups: tf.beta_groups.map((group) =>
        groups.includes(group.id)
          ? { ...group, tester_count: group.tester_count + 1 }
          : group
      ),
    };
  }
  if (view === "aso" && op === "reviews/reply") {
    const aso = data as AscAso;
    if (!aso.reviews) return aso;
    return {
      ...aso,
      reviews: {
        ...aso.reviews,
        reviews: aso.reviews.reviews.map((review) =>
          review.id === body.review_id
            ? {
                ...review,
                response: {
                  id: "pending",
                  response_body: String(body.response_body ?? ""),
                  state: "PENDING_PUBLISH",
                  last_modified_date: null,
                },
              }
            : review
        ),
      },
    };
  }
  if (view === "xcode-cloud" && op === "builds") {
    // A build started or run again takes the top of the list, waiting, until App Store Connect numbers it.
    const xc = data as AscXcodeCloud;
    const source = xc.build_runs.find((run) => run.id === body.build_run_id);
    const workflowId =
      body.action === "rerun" ? source?.workflow_id : String(body.workflow_id ?? "");
    const ref =
      body.action === "rerun"
        ? { name: source?.git_reference, kind: source?.git_reference_kind }
        : xc.git_references?.find((r) => r.id === body.git_reference_id);
    if ((body.action !== "rerun" && body.action !== "start") || !workflowId)
      return data;
    return {
      ...xc,
      build_runs: [
        {
          id: `pending-${String(body.build_run_id ?? workflowId)}`,
          number: null,
          execution_progress: "PENDING",
          completion_status: null,
          workflow_id: workflowId,
          workflow_name: xc.workflows.find((w) => w.id === workflowId)?.name ?? null,
          git_reference: ref?.name ?? null,
          git_reference_kind: ref?.kind ?? null,
          source_commit:
            body.action === "rerun" ? (source?.source_commit ?? null) : null,
        },
        ...xc.build_runs,
      ],
    };
  }
  if (view === "app-clips" && op === "") {
    // The card's new subtitle and button show at once.
    const clips = data as AscAppClips;
    return {
      ...clips,
      app_clips: clips.app_clips.map((clip) => ({
        ...clip,
        default_experiences: clip.default_experiences.map((experience) =>
          experience.id !== body.experience_id
            ? experience
            : {
                ...experience,
                action:
                  typeof body.clip_action === "string"
                    ? body.clip_action
                    : experience.action,
                localizations: experience.localizations.map((localization) =>
                  localization.id === body.localization_id &&
                  typeof body.subtitle === "string"
                    ? { ...localization, subtitle: body.subtitle }
                    : localization
                ),
              }
        ),
      })),
    };
  }
  if (view === "aso" && op === "analytics/enable") {
    // Apple makes the first reports in a day or two: until then they are being made.
    const aso = data as AscAso;
    return {
      ...aso,
      analytics: { ...aso.analytics, ongoing_enabled: true, status: "generating" },
    };
  }
  if (view === "aso" && op === "metadata") {
    // The version's keywords and the app's name and subtitle in the language changed.
    const aso = data as AscAso;
    if (!aso.metadata) return aso;
    const locale = String(body.locale ?? "");
    const text = (field: string) =>
      typeof body[field] === "string" ? { [field]: body[field] as string } : {};
    return {
      ...aso,
      metadata: {
        ...aso.metadata,
        versions: aso.metadata.versions.map((version) =>
          version.id === body.version_id
            ? {
                ...version,
                localizations: version.localizations.map((l) =>
                  l.locale === locale ? { ...l, ...text("keywords") } : l
                ),
              }
            : version
        ),
        app_infos: aso.metadata.app_infos.map((info, index) =>
          index === 0
            ? {
                ...info,
                localizations: info.localizations.map((l) =>
                  l.locale === locale
                    ? { ...l, ...text("name"), ...text("subtitle") }
                    : l
                ),
              }
            : info
        ),
      },
    };
  }
  if (view === "app-review" && op === "") {
    const review = data as AscAppReview;
    const action = body.action;
    if (action === "submit" || action === "cancel")
      return {
        ...review,
        submissions: review.submissions.map((submission) =>
          submission.id === body.submission_id
            ? {
                ...submission,
                state: action === "submit" ? "WAITING_FOR_REVIEW" : "CANCELING",
                unresolved_issues: false,
              }
            : submission
        ),
      };
    if (action === "update_review_detail" && review.review_detail) {
      const fields = [
        "contact_first_name",
        "contact_last_name",
        "contact_phone",
        "contact_email",
        "demo_account_name",
        "notes",
      ] as const;
      const detail = { ...review.review_detail };
      for (const field of fields)
        if (typeof body[field] === "string") detail[field] = body[field];
      if (typeof body.demo_account_required === "boolean")
        detail.demo_account_required = body.demo_account_required;
      if (typeof body.demo_account_password === "string" && body.demo_account_password)
        detail.has_demo_password = true;
      return { ...review, review_detail: detail };
    }
  }
  return data;
}

type ViewKey = { workspace: string; view: AscViewName; app: string; country: string };
const viewKeyOf = (topic: Topic): ViewKey => ({
  workspace: String(topic.workspace),
  view: topic.view as AscViewName,
  app: String(topic.app ?? ""),
  country: String(topic.country ?? ""),
});
const viewId = (k: ViewKey) => `${k.workspace}\n${k.view}\n${k.app}\n${k.country}`;

type SummaryKey = { workspace: string; locale: string };
const summaryKeyOf = (topic: Topic): SummaryKey => ({
  workspace: String(topic.workspace),
  locale: String(topic.locale ?? ""),
});
const summaryId = (k: SummaryKey) => `${k.workspace}\n${k.locale}`;

/** The screenshots of one app, version and language (`ascScreenshots`). */
type ShotsKey = { workspace: string; app: string; version: string; locale: string };
const shotsKeyOf = (p: Record<string, unknown>): ShotsKey => ({
  workspace: String(p.workspace ?? ""),
  app: String(p.app ?? ""),
  version: String(p.version ?? ""),
  locale: String(p.locale ?? ""),
});
const shotsId = (k: ShotsKey) => [k.workspace, k.app, k.version, k.locale].join("\n");
/** What App Store Connect takes as a screenshot file. */
const MAX_SCREENSHOT_BYTES = 10 * 1024 * 1024;
const SCREENSHOT_TYPES = new Set(["image/png", "image/jpeg"]);
/** An upload carries up to 10 MB: it gets longer than a read. */
const UPLOAD_TIMEOUT_MS = 120_000;

export class AppStoreConnect {
  readonly #ctx: Ctx;
  readonly #live: Live;
  readonly #status = new Map<string, AscStatusValue>();
  readonly #views = new Map<string, AscViewValue>();
  readonly #summaries = new Map<string, AscSummaryValue>();
  readonly #shots = new Map<string, AscScreenshotsValue>();
  /** Reads under way, by view. */
  readonly #reads = new Map<string, number>();
  #accountKey: string | null = null;

  constructor(ctx: Ctx) {
    this.#ctx = ctx;
    this.#live = new Live(ctx.runner);
    const { kernel } = ctx;
    kernel.source("ascStatus", {
      start: (topic) =>
        this.#live.run(topic, this.#readStatus(String(topic.workspace))),
      stop: (topic) => this.#live.stop(topic),
      compute: (topic): Value => ({
        ok: this.#status.get(String(topic.workspace)) ?? { status: "loading" },
      }),
    });
    kernel.source("ascSummary", {
      start: (topic) =>
        this.#live.run(topic, this.#readSummary(summaryKeyOf(topic), false)),
      stop: (topic) => this.#live.stop(topic),
      compute: (topic): Value => ({
        ok: this.#summaries.get(summaryId(summaryKeyOf(topic))) ?? {
          status: "loading",
        },
      }),
    });
    kernel.source("ascView", {
      start: (topic) => {
        if (!VIEWS.includes(topic.view as AscViewName)) return;
        this.#live.run(topic, this.#readView(viewKeyOf(topic)));
      },
      stop: (topic) => this.#live.stop(topic),
      compute: (topic): Value => ({ ok: this.#viewValue(viewKeyOf(topic)) }),
    });
    kernel.source("ascScreenshots", {
      start: (topic) => this.#live.run(topic, this.#readShots(shotsKeyOf(topic))),
      stop: (topic) => this.#live.stop(topic),
      compute: (topic): Value => ({
        ok: this.#shots.get(shotsId(shotsKeyOf(topic))) ?? { status: "loading" },
      }),
    });
    kernel.calls({
      "asc.screenshots.upload": {
        doing: true,
        run: (p) => {
          const key = shotsKeyOf({
            workspace: params.string(p, "workspace"),
            app: params.optional(p, "app"),
            version: params.optional(p, "version"),
            locale: params.optional(p, "locale", 32),
          });
          const displayType = params.string(p, "displayType", 64);
          const file = (p ?? {}) as { bytes?: unknown; type?: unknown; name?: unknown };
          if (
            !(file.bytes instanceof Uint8Array) ||
            file.bytes.length === 0 ||
            file.bytes.length > MAX_SCREENSHOT_BYTES
          )
            throw CoreError.invalid("bytes must be an image of at most 10 MB");
          if (typeof file.type !== "string" || !SCREENSHOT_TYPES.has(file.type))
            throw CoreError.invalid("type must be image/png or image/jpeg");
          const name =
            typeof file.name === "string" && file.name
              ? file.name.slice(0, 200)
              : "screenshot";
          return this.#uploadShot(key, displayType, {
            name,
            type: file.type,
            bytes: file.bytes,
          });
        },
      },
      "asc.screenshots.delete": {
        doing: true,
        run: (p) =>
          this.#deleteShot(
            shotsKeyOf({
              workspace: params.string(p, "workspace"),
              app: params.optional(p, "app"),
              version: params.optional(p, "version"),
              locale: params.optional(p, "locale", 32),
            }),
            params.string(p, "screenshot", 128)
          ),
      },
      "asc.refresh": {
        run: (p) => {
          const workspace = params.string(p, "workspace");
          const view = (p as { view?: unknown } | null)?.view;
          if (view === undefined)
            return this.#readStatus(workspace).pipe(
              Effect.tap(() =>
                Effect.sync(() => this.#rereadSummaries(workspace, true))
              ),
              Effect.as(null)
            );
          const viewName = params.view(p);
          // Refreshing ASO reads its screenshots again too: they are part of the listing it shows.
          if (viewName === "aso")
            for (const topic of ctx.kernel.store.liveTopics())
              if (topic.topic === "ascScreenshots" && topic.workspace === workspace)
                this.#live.run(topic, this.#readShots(shotsKeyOf(topic)));
          return this.#readView({
            workspace,
            view: viewName,
            app: params.optional(p, "app"),
            country: params.optional(p, "country", 8),
          }).pipe(Effect.as(null));
        },
      },
      "asc.xcodeCloud.build": {
        run: (p) => {
          const workspace = params.string(p, "workspace");
          const build = params.string(p, "build", 128);
          return ctx.session.account().pipe(
            Effect.flatMap((account) =>
              ctx.api.request(
                account,
                "GET",
                `${base(workspace)}/xcode-cloud/builds/${encodeURIComponent(build)}`,
                viewSchema
              )
            ),
            Effect.map((answer) => answer as unknown as AscXcodeCloudBuild)
          );
        },
      },
      "asc.defaultApp.set": {
        doing: true,
        run: (p) => {
          const workspace = params.string(p, "workspace");
          const app = params.string(p, "app");
          return ctx.session.account().pipe(
            Effect.flatMap((account) =>
              ctx.api.request(
                account,
                "POST",
                `${base(workspace)}/default-app`,
                anySchema,
                { app_id: app }
              )
            ),
            Effect.flatMap(() => this.#readStatus(workspace)),
            Effect.tap(() => Effect.sync(() => this.#rereadViews(workspace))),
            Effect.as(null)
          );
        },
      },
      "asc.connect": {
        doing: true,
        run: (p) => {
          const workspace = params.string(p, "workspace");
          const locale = params.optional(p, "locale", 16);
          return ctx.session.account().pipe(
            Effect.flatMap((account) =>
              ctx.api.request(
                account,
                "POST",
                `${base(workspace)}/connect`,
                connectSchema,
                locale ? { locale } : {}
              )
            ),
            Effect.map((answer) =>
              answer.status === "task_started" &&
              answer.conversation_id &&
              answer.group_id
                ? {
                    status: "task_started" as const,
                    groupId: answer.group_id,
                    conversationId: answer.conversation_id,
                  }
                : { status: "connected" as const }
            ),
            Effect.tap((answer) =>
              answer.status === "connected"
                ? this.#readStatus(workspace).pipe(
                    Effect.tap(() => Effect.sync(() => this.#rereadViews(workspace)))
                  )
                : Effect.void
            )
          );
        },
      },
      "asc.act": {
        doing: true,
        run: (p) => {
          const key: ViewKey = {
            workspace: params.string(p, "workspace"),
            view: params.view(p),
            app: params.optional(p, "app"),
            country: "",
          };
          const op = params.optional(p, "op", 64);
          if (!OPS[key.view].includes(op))
            throw CoreError.invalid(`${key.view} has no change ${op || "(view)"}`);
          const body = (p as { body?: unknown } | null)?.body;
          if (typeof body !== "object" || body === null || Array.isArray(body))
            throw CoreError.invalid("body must be an object");
          return this.#act(key, op, body as Record<string, unknown>);
        },
      },
    });
    ctx.session.onChange(() => {
      const accountKey = ctx.session.accountKey();
      if (accountKey === this.#accountKey) return;
      // Another account (or none): nothing of the one before is shown.
      this.#accountKey = accountKey;
      this.#status.clear();
      this.#views.clear();
      this.#reads.clear();
      for (const topic of kernel.store.liveTopics()) {
        if (topic.topic !== "ascStatus" && topic.topic !== "ascView") continue;
        this.#live.stop(topic);
        kernel.store.invalidate(topic);
        this.#live.run(
          topic,
          topic.topic === "ascStatus"
            ? this.#readStatus(String(topic.workspace))
            : this.#readView(viewKeyOf(topic))
        );
      }
    });
  }

  #setStatus(workspace: string, value: AscStatusValue): void {
    const was = this.#status.get(workspace);
    this.#status.set(
      workspace,
      was ? share(was, value, TOPIC_SPECS.ascStatus ?? null) : value
    );
    this.#ctx.kernel.store.invalidate({ topic: "ascStatus", workspace });
  }

  #viewValue(key: ViewKey): AscViewValue {
    return (
      this.#views.get(viewId(key)) ??
      ({
        view: key.view,
        status: "loading",
        data: null,
        problem: null,
        readAt: null,
        reading: false,
        acting: null,
      } as AscViewValue)
    );
  }

  #setView(key: ViewKey, change: Partial<AscViewValue>): void {
    const was = this.#viewValue(key);
    this.#views.set(viewId(key), share(was, { ...was, ...change } as AscViewValue));
    this.#ctx.kernel.store.invalidate({
      topic: "ascView",
      workspace: key.workspace,
      view: key.view,
      app: key.app,
      country: key.country,
    });
  }

  /** Reads the account's status; answers it, or the problem that kept it from being read. */
  #readStatus(workspace: string): Effect.Effect<AscStatus | AscProblem> {
    const ctx = this.#ctx;
    return ctx.session.account().pipe(
      Effect.flatMap((account) =>
        ctx.api.request(account, "GET", `${base(workspace)}/status`, statusSchema).pipe(
          Effect.map((status): AscStatus | AscProblem => {
            if (account.closed) return "load_failed";
            const problem: AscProblem | null = !status.plugin_enabled
              ? "plugin_disabled"
              : status.needs_reauthorization
                ? "reauthorization_required"
                : !status.connected
                  ? "not_connected"
                  : null;
            this.#setStatus(workspace, { status: "ready", data: status });
            return problem ?? status;
          }),
          Effect.catch((error: CoreError) =>
            Effect.sync((): AscProblem => {
              const problem = ascProblem(error);
              if (!account.closed)
                this.#setStatus(workspace, { status: "error", problem });
              return problem;
            })
          )
        )
      ),
      Effect.orElseSucceed((): AscProblem => "load_failed")
    );
  }

  #query(key: ViewKey, app: string): string {
    const query = new URLSearchParams({ app_id: app });
    // The server ranks the keywords of the app's metadata for the market.
    if (key.view === "aso") query.set("country", key.country || "us");
    if (key.view === "app-review") query.set("platform", "IOS");
    if (key.view === "sales-reports") query.set("days", "30");
    return query.toString();
  }

  /** Reads one view: its app is the one named, or the account's default app. */
  #readView(key: ViewKey): Effect.Effect<void> {
    const ctx = this.#ctx;
    // Reads of one view may overlap (a refresh while a change's read runs): it is reading until the last ends.
    const id = viewId(key);
    const begin = Effect.sync(() => {
      this.#reads.set(id, (this.#reads.get(id) ?? 0) + 1);
      this.#setView(key, { reading: true });
    });
    const end = Effect.sync(() => {
      const left = (this.#reads.get(id) ?? 1) - 1;
      if (left > 0) this.#reads.set(id, left);
      else this.#reads.delete(id);
      this.#setView(key, { reading: left > 0 });
    });
    return Effect.gen({ self: this }, function* () {
      yield* begin;
      let app = key.app;
      if (!app) {
        const status = yield* this.#readStatus(key.workspace);
        if (typeof status === "string") {
          this.#setView(key, { status: "error", problem: status, data: null });
          return;
        }
        app = status.default_app_id ?? status.apps[0]?.id ?? "";
        if (!app) {
          this.#setView(key, { status: "error", problem: "load_failed", data: null });
          return;
        }
      }
      const account = yield* ctx.session.account();
      const read = () =>
        ctx.api
          .request(
            account,
            "GET",
            `${base(key.workspace)}/${key.view}?${this.#query(key, app)}`,
            viewSchema
          )
          .pipe(Effect.result);
      const answer = yield* read();
      if (account.closed) return;
      if (Result.isSuccess(answer))
        this.#setView(key, {
          status: "ready",
          data: answer.success as never,
          problem: null,
          readAt: ctx.now(),
        });
      else
        this.#setView(key, {
          status: "error",
          problem: ascProblem(answer.failure),
        });
    }).pipe(Effect.ensuring(end), Effect.ignore);
  }

  /** Reads again every shown view of the workspace (its default app changed), and its readiness summary. */
  #rereadViews(workspace: string): void {
    for (const topic of this.#ctx.kernel.store.liveTopics()) {
      if (topic.topic !== "ascView" || topic.workspace !== workspace) continue;
      this.#live.run(topic, this.#readView(viewKeyOf(topic)));
    }
    this.#rereadSummaries(workspace, true);
  }

  /** Reads again the shown readiness summaries of the workspace; `fresh` asks past the server's short cache. */
  #rereadSummaries(workspace: string, fresh: boolean): void {
    for (const topic of this.#ctx.kernel.store.liveTopics()) {
      if (topic.topic !== "ascSummary" || topic.workspace !== workspace) continue;
      this.#live.run(topic, this.#readSummary(summaryKeyOf(topic), fresh));
    }
  }

  #setSummary(key: SummaryKey, value: AscSummaryValue): void {
    const id = summaryId(key);
    const was = this.#summaries.get(id);
    this.#summaries.set(
      id,
      was ? share(was, value, TOPIC_SPECS.ascSummary ?? null) : value
    );
    this.#ctx.kernel.store.invalidate({
      topic: "ascSummary",
      workspace: key.workspace,
      locale: key.locale,
    });
  }

  /**
   * Reads the default app's readiness summary. What it read stays while it reads again; a failed read after one that
   * worked keeps the lines it had.
   */
  #readSummary(key: SummaryKey, fresh: boolean): Effect.Effect<void> {
    const ctx = this.#ctx;
    return Effect.gen({ self: this }, function* () {
      const was = this.#summaries.get(summaryId(key));
      if (was?.status === "ready") this.#setSummary(key, { ...was, reading: true });
      const known = this.#status.get(key.workspace);
      let app =
        known?.status === "ready"
          ? (known.data.default_app_id ?? known.data.apps[0]?.id ?? "")
          : "";
      if (!app) {
        const status = yield* this.#readStatus(key.workspace);
        if (typeof status === "string") {
          this.#setSummary(key, { status: "error", problem: status });
          return;
        }
        app = status.default_app_id ?? status.apps[0]?.id ?? "";
      }
      if (!app) {
        this.#setSummary(key, { status: "error", problem: "load_failed" });
        return;
      }
      const account = yield* ctx.session.account();
      const query = new URLSearchParams({ app_id: app, locale: key.locale || "en" });
      if (fresh) query.set("refresh", "1");
      const answer = yield* ctx.api
        .request(
          account,
          "GET",
          `${base(key.workspace)}/summary?${query.toString()}`,
          summarySchema
        )
        .pipe(Effect.result);
      if (account.closed) return;
      if (Result.isSuccess(answer))
        this.#setSummary(key, {
          status: "ready",
          data: answer.success as AscSummary,
          reading: false,
        });
      else {
        const now = this.#summaries.get(summaryId(key));
        this.#setSummary(
          key,
          now?.status === "ready"
            ? { ...now, reading: false }
            : { status: "error", problem: ascProblem(answer.failure) }
        );
      }
    }).pipe(Effect.ignore);
  }

  #setShots(key: ShotsKey, value: AscScreenshotsValue): void {
    const id = shotsId(key);
    const was = this.#shots.get(id);
    this.#shots.set(
      id,
      was ? share(was, value, TOPIC_SPECS.ascScreenshots ?? null) : value
    );
    this.#ctx.kernel.store.invalidate({
      topic: "ascScreenshots",
      workspace: key.workspace,
      app: key.app,
      version: key.version,
      locale: key.locale,
    });
  }

  /** The app a key names, or the account's default app. */
  #appOf(workspace: string, app: string): Effect.Effect<string, CoreError> {
    return Effect.gen({ self: this }, function* () {
      if (app) return app;
      const known = this.#status.get(workspace);
      if (known?.status === "ready")
        return known.data.default_app_id ?? known.data.apps[0]?.id ?? "";
      const status = yield* this.#readStatus(workspace);
      if (typeof status === "string")
        return yield* Effect.fail(new CoreError(status, status));
      return status.default_app_id ?? status.apps[0]?.id ?? "";
    });
  }

  #shotsQuery(key: ShotsKey, app: string): string {
    const query = new URLSearchParams({ app_id: app });
    if (key.version) query.set("version_id", key.version);
    if (key.locale) query.set("locale", key.locale);
    return query.toString();
  }

  /** Reads the screenshots; what was read stays while it reads again, and a failed read after one that worked keeps it. */
  #readShots(key: ShotsKey): Effect.Effect<void> {
    const ctx = this.#ctx;
    return Effect.gen({ self: this }, function* () {
      const was = this.#shots.get(shotsId(key));
      if (was?.status === "ready") this.#setShots(key, { ...was, reading: true });
      const app = yield* this.#appOf(key.workspace, key.app).pipe(Effect.result);
      if (Result.isFailure(app) || !app.success) {
        this.#setShots(key, {
          status: "error",
          problem: Result.isFailure(app) ? ascProblem(app.failure) : "load_failed",
        });
        return;
      }
      const account = yield* ctx.session.account();
      const answer = yield* ctx.api
        .request(
          account,
          "GET",
          `${base(key.workspace)}/aso/screenshots?${this.#shotsQuery(key, app.success)}`,
          viewSchema
        )
        .pipe(Effect.result);
      if (account.closed) return;
      const now = this.#shots.get(shotsId(key));
      if (Result.isSuccess(answer))
        this.#setShots(key, {
          status: "ready",
          data: answer.success as unknown as AscScreenshots,
          reading: false,
          uploading: now?.status === "ready" ? now.uploading : 0,
        });
      else
        this.#setShots(
          key,
          now?.status === "ready"
            ? { ...now, reading: false }
            : { status: "error", problem: ascProblem(answer.failure) }
        );
    }).pipe(Effect.ignore);
  }

  /** Reads the shown screenshots of `key` again (after an upload or a removal), and the readiness summaries. */
  #rereadShots(key: ShotsKey): void {
    for (const topic of this.#ctx.kernel.store.liveTopics())
      if (
        topic.topic === "ascScreenshots" &&
        shotsId(shotsKeyOf(topic)) === shotsId(key)
      )
        this.#live.run(topic, this.#readShots(key));
    this.#rereadSummaries(key.workspace, true);
  }

  #uploadShot(
    key: ShotsKey,
    displayType: string,
    file: { name: string; type: string; bytes: Uint8Array }
  ): Effect.Effect<null, CoreError> {
    const ctx = this.#ctx;
    const count = (step: number) =>
      Effect.sync(() => {
        const now = this.#shots.get(shotsId(key));
        if (now?.status === "ready")
          this.#setShots(key, { ...now, uploading: Math.max(0, now.uploading + step) });
      });
    return Effect.gen({ self: this }, function* () {
      const app = yield* this.#appOf(key.workspace, key.app);
      const query = new URLSearchParams(this.#shotsQuery(key, app));
      query.set("display_type", displayType);
      const account = yield* ctx.session.account();
      yield* count(1);
      yield* ctx.api
        .upload(
          account,
          "POST",
          `${base(key.workspace)}/aso/screenshots?${query.toString()}`,
          anySchema,
          { field: "file", ...file },
          UPLOAD_TIMEOUT_MS
        )
        .pipe(
          Effect.ensuring(
            count(-1).pipe(Effect.andThen(Effect.sync(() => this.#rereadShots(key))))
          )
        );
      return null;
    });
  }

  /** Takes the screenshot out of what shows at once; a refusal brings it back with the read that follows. */
  #deleteShot(key: ShotsKey, screenshot: string): Effect.Effect<null, CoreError> {
    const ctx = this.#ctx;
    return Effect.gen({ self: this }, function* () {
      const app = yield* this.#appOf(key.workspace, key.app);
      const now = this.#shots.get(shotsId(key));
      if (now?.status === "ready")
        this.#setShots(key, {
          ...now,
          data: {
            ...now.data,
            sets: now.data.sets.map((set) => ({
              ...set,
              screenshots: set.screenshots.filter((shot) => shot.id !== screenshot),
            })),
          },
        });
      const account = yield* ctx.session.account();
      yield* ctx.api
        .request(
          account,
          "DELETE",
          `${base(key.workspace)}/aso/screenshots/${encodeURIComponent(screenshot)}?${new URLSearchParams({ app_id: app }).toString()}`,
          anySchema
        )
        .pipe(Effect.ensuring(Effect.sync(() => this.#rereadShots(key))));
      return null;
    });
  }

  #act(
    key: ViewKey,
    op: string,
    body: Record<string, unknown>
  ): Effect.Effect<null, CoreError> {
    const ctx = this.#ctx;
    const shown = (k: ViewKey) =>
      ctx.kernel.store
        .liveTopics()
        .filter(
          (t) =>
            t.topic === "ascView" &&
            t.workspace === k.workspace &&
            t.view === k.view &&
            (!k.app || t.app === k.app)
        );
    return Effect.gen({ self: this }, function* () {
      // The account's status shown already names the default app; only a change made before it was read waits for it.
      let app = key.app;
      const known = this.#status.get(key.workspace);
      if (!app && known?.status === "ready")
        app = known.data.default_app_id ?? known.data.apps[0]?.id ?? "";
      if (!app) {
        const status = yield* this.#readStatus(key.workspace);
        if (typeof status === "string")
          return yield* Effect.fail(new CoreError(status, status));
        app = status.default_app_id ?? status.apps[0]?.id ?? "";
      }
      // What the change will make of each shown read shows at once; a refusal puts the read back as it was.
      const target = String(
        body.build_id ?? body.review_id ?? body.submission_id ?? body.workflow_id ?? ""
      );
      const before = new Map<string, AscViewValue>();
      for (const t of shown(key)) {
        const k = viewKeyOf(t);
        const was = this.#viewValue(k);
        before.set(viewId(k), was);
        this.#setView(k, {
          acting: target || op || key.view,
          ...(was.data
            ? { data: ascOptimistic(key.view, op, body, was.data) as never }
            : {}),
        });
      }
      const account = yield* ctx.session.account();
      yield* ctx.api
        .request(
          account,
          "POST",
          `${base(key.workspace)}/${key.view}${op ? `/${op}` : ""}`,
          anySchema,
          { ...body, app_id: app }
        )
        .pipe(
          Effect.tapError(() =>
            Effect.sync(() => {
              for (const t of shown(key)) {
                const k = viewKeyOf(t);
                const was = before.get(viewId(k));
                if (was) this.#setView(k, { data: was.data as never });
              }
            })
          ),
          Effect.ensuring(
            Effect.sync(() => {
              for (const t of shown(key)) {
                this.#setView(viewKeyOf(t), { acting: null });
                this.#live.run(t, this.#readView(viewKeyOf(t)));
              }
              this.#rereadSummaries(key.workspace, true);
            })
          )
        );
      return null;
    });
  }
}
