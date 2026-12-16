// Organizations: the paged directory of Comma for Teams Organizations and the page of one (kept in the URL as `org`),
// for platform operations (Comma.Admin.Organizations). Admin reads the Organization's identity, Team Workspace
// visibility, billing and shared pool, and funds the pool by UTC calendar month. It never manages the tenant: members,
// roles, names and caps belong to the Organization's own admins in CFT.
//
// The page and its Activity part have models in a Scope of their own: closing it stops their requests.
import {
  Clock,
  DateTime,
  Effect,
  Exit,
  FiberHandle,
  Scope,
  SubscriptionRef,
} from "effect";
import {
  AdminApi,
  AdminApiError,
  createIdempotencyKey,
  type AdminOrganization,
  type AdminOrganizationDetail,
  type AdminRequestError,
} from "./adminApi";
import { AdminBrowser } from "./adminBrowser";
import {
  AdminShellLinks,
  makeConfirmation,
  makeFailures,
  type Confirmation,
  type Failures,
} from "./adminModel";
import { makeAuditLogModel, type AuditLogModel } from "./AuditLogModel";
import {
  makeOrganizationSandboxesModel,
  type OrganizationSandboxesModel,
} from "./OrganizationSandboxesModel";
import {
  makeOrganizationHostedModelsModel,
  type OrganizationHostedModelsModel,
} from "./HostedModelsModel";
import { pageLocale } from "./adminUi";
import { messages } from "@comma/i18n";

export const organizationPageSize = 25;
export const maxGrantSeats = 10_000;
export const maxGrantMonths = 36;
export const defaultGrantMonths = 12;
/** How far ahead a grant may start, in months (billing's `@monthly_max_lead_months`). */
export const maxGrantLeadMonths = 24;
const creditsPerUsd = 1_000_000;

export type OrganizationsList =
  | { readonly status: "loading" }
  | { readonly status: "error"; readonly message: string }
  | {
      readonly status: "ready";
      readonly hasMore: boolean;
      readonly loadMoreError: string | undefined;
      readonly loadingMore: boolean;
      readonly nextCursor: string | undefined;
      readonly organizations: ReadonlyArray<AdminOrganization>;
    };

export interface OrganizationsState {
  readonly searchDraft: string;
  /** What the list is searched by (an id, a slug or name prefix); empty for every Organization. */
  readonly searchFilter: string;
  readonly list: OrganizationsList;
  /** The open Organization's page; it replaces the list. */
  readonly page: OrganizationDetailModel | undefined;
}

export interface OrganizationsModel {
  readonly state: SubscriptionRef.SubscriptionRef<OrganizationsState>;
  readonly reload: Effect.Effect<void>;
  readonly loadMore: Effect.Effect<void>;
  readonly setSearchDraft: (value: string) => Effect.Effect<void>;
  readonly submitFilter: Effect.Effect<void>;
  readonly clearFilter: Effect.Effect<void>;
  /** Opens the Organization's page as a new history entry. */
  readonly openOrganization: (orgId: string) => Effect.Effect<void>;
  /** Leaves the Organization's page for the list. */
  readonly closeOrganization: Effect.Effect<void>;
}

export type OrganizationRecord =
  | { readonly status: "loading" }
  | { readonly status: "error"; readonly message: string }
  | { readonly status: "ready"; readonly detail: AdminOrganizationDetail };

/** The Grant monthly pool form, as typed. */
export interface GrantDraft {
  readonly months: string;
  readonly seats: string;
  /** `YYYY-MM`, a UTC calendar month. */
  readonly startMonth: string;
}

export interface GrantForm {
  readonly draft: GrantDraft;
  /**
   * The grant's idempotency key. Every try of the same grant sends it, so a retry after a lost answer replays the
   * receipt; a change of seats, months or start month is another grant and gets a new key.
   */
  readonly key: string;
}

export interface OrganizationDetailState {
  /** Operations recorded on this Organization (the Audit log, narrowed to it). */
  readonly activity: AuditLogModel | undefined;
  readonly grant: GrantForm | undefined;
  readonly notice:
    | { readonly message: string; readonly tone: "error" | "success" }
    | undefined;
  readonly record: OrganizationRecord;
  /** The current UTC calendar month, `YYYY-MM`, as the grant form last read the clock. */
  readonly currentMonth: string;
}

export interface OrganizationDetailModel {
  readonly orgId: string;
  readonly state: SubscriptionRef.SubscriptionRef<OrganizationDetailState>;
  readonly confirmation: Confirmation;
  /** The Organization's always-on seats, live sandbox limit, and the sandboxes holding a seat. */
  readonly sandboxes: OrganizationSandboxesModel;
  /** The Organization's hosted model override (`account:ba_teams_<org_id>`). */
  readonly hostedModels: OrganizationHostedModelsModel;
  readonly reload: Effect.Effect<void>;
  readonly dismissNotice: Effect.Effect<void>;
  readonly openGrant: Effect.Effect<void>;
  /** Closes the form, unless its grant is under way. */
  readonly closeGrant: Effect.Effect<void>;
  readonly setGrant: (change: Partial<GrantDraft>) => Effect.Effect<void>;
  readonly reviewGrant: Effect.Effect<void>;
  /** Reviews voiding the future months of the Admin grant `commandId`. */
  readonly reviewVoid: (commandId: string) => Effect.Effect<void>;
  readonly openCmft: Effect.Effect<void>;
  /** Back to the list. */
  readonly back: Effect.Effect<void>;
}

// ---- formatting ----

/** Integer micro-credits (`1 USD = 1,000,000`) as US dollars. */
export function formatCreditsUsd(credits: number | null | undefined): string {
  if (credits === null || credits === undefined) return "—";
  return new Intl.NumberFormat(pageLocale(), {
    currency: "USD",
    maximumFractionDigits: 2,
    minimumFractionDigits: 2,
    style: "currency",
  }).format(credits / creditsPerUsd);
}

/** A whole number in the page's language (`10,000`). */
export function formatCount(value: number): string {
  return new Intl.NumberFormat(pageLocale()).format(value);
}

/** An instant as its UTC calendar date (`Dec 1, 2026`): pool periods start and end at UTC midnight. */
export function formatUtcDate(
  value: string | null | undefined,
  options: { readonly lastDay?: boolean } = {}
): string {
  if (!value) return "—";
  const parsed = Date.parse(value);
  // An exclusive end (the next period's first instant) reads as the day before it.
  const time = options.lastDay ? parsed - 1 : parsed;
  if (Number.isNaN(time)) return value;
  return new Intl.DateTimeFormat(pageLocale(), {
    dateStyle: "medium",
    timeZone: "UTC",
  }).format(time);
}

/** A UTC calendar month (`YYYY-MM`, or an instant) as `Dec 2026`. */
export function formatMonth(value: string | null | undefined): string {
  if (!value) return "—";
  const iso = /^\d{4}-\d{2}$/.test(value) ? `${value}-01T00:00:00Z` : value;
  const time = Date.parse(iso);
  if (Number.isNaN(time)) return value;
  return new Intl.DateTimeFormat(pageLocale(), {
    month: "short",
    timeZone: "UTC",
    year: "numeric",
  }).format(time);
}

/** `YYYY-MM` of the UTC calendar month `offset` months after `month`. */
export function addMonths(month: string, offset: number): string {
  const [year, index] = month.split("-").map(Number) as [number, number];
  const total = year * 12 + (index - 1) + offset;
  return `${Math.floor(total / 12)}-${String((total % 12) + 1).padStart(2, "0")}`;
}

export function utcMonth(millis: number): string {
  const date = DateTime.makeUnsafe(millis);
  const month = DateTime.getPartUtc(date, "month");
  return `${DateTime.getPartUtc(date, "year")}-${String(month).padStart(2, "0")}`;
}

export const seatsLabel = (count: number): string =>
  messages.admin_org_seats_count({ count, formatted: formatCount(count) });
export const monthsLabel = (count: number): string =>
  messages.admin_org_months_count({ count });

// ---- grant ----

export function grantConfirmation(
  slug: string,
  startMonth: string,
  months: number,
  seats: number
) {
  return `grant-org-monthly-pool:${slug}:${startMonth}:${months}:${seats}`;
}

export function voidConfirmation(slug: string, commandId: string) {
  return `void-org-monthly-pool:${slug}:${commandId}`;
}

const wholeIn = (text: string, max: number) => {
  const value = /^\d+$/.test(text.trim()) ? Number(text.trim()) : Number.NaN;
  return Number.isInteger(value) && value >= 1 && value <= max ? value : undefined;
};

export interface GrantPlan {
  readonly confirmation: string;
  readonly creditsPerMonth: number;
  readonly creditsPerSeat: number;
  readonly lastMonth: string;
  readonly months: number;
  readonly seats: number;
  readonly startMonth: string;
  readonly totalCredits: number;
}

/**
 * What the form would grant, or why it cannot: each month gets `seats × credits_per_seat` (the pool's own price), from
 * `startMonth` for `months` UTC calendar months.
 */
export function grantPlan(
  draft: GrantDraft,
  detail: AdminOrganizationDetail,
  currentMonth: string
):
  | { readonly ok: true; readonly plan: GrantPlan }
  | {
      readonly ok: false;
      readonly errors: Partial<Record<keyof GrantDraft, string>>;
      readonly creditsPerSeat: number | undefined;
    } {
  const creditsPerSeat = detail.pool?.credits_per_seat ?? undefined;
  const seats = wholeIn(draft.seats, maxGrantSeats);
  const months = wholeIn(draft.months, maxGrantMonths);
  const startMonth = draft.startMonth.trim();
  const errors: Partial<Record<keyof GrantDraft, string>> = {};
  if (seats === undefined)
    errors.seats = messages.admin_org_grant_seats_invalid({
      max: formatCount(maxGrantSeats),
    });
  if (months === undefined)
    errors.months = messages.admin_org_grant_months_invalid({ max: maxGrantMonths });
  if (!/^\d{4}-(0[1-9]|1[0-2])$/.test(startMonth))
    errors.startMonth = messages.admin_org_grant_month_invalid();
  else if (startMonth < currentMonth)
    errors.startMonth = messages.admin_org_grant_month_past({ month: currentMonth });
  else if (startMonth > addMonths(currentMonth, maxGrantLeadMonths))
    errors.startMonth = messages.admin_org_grant_month_too_far({
      month: addMonths(currentMonth, maxGrantLeadMonths),
    });
  if (
    seats === undefined ||
    months === undefined ||
    errors.startMonth ||
    !creditsPerSeat ||
    creditsPerSeat <= 0
  ) {
    return {
      creditsPerSeat: creditsPerSeat && creditsPerSeat > 0 ? creditsPerSeat : undefined,
      errors,
      ok: false,
    };
  }
  const creditsPerMonth = seats * creditsPerSeat;
  return {
    ok: true,
    plan: {
      confirmation: grantConfirmation(
        detail.organization.slug,
        startMonth,
        months,
        seats
      ),
      creditsPerMonth,
      creditsPerSeat,
      lastMonth: addMonths(startMonth, months - 1),
      months,
      seats,
      startMonth,
      totalCredits: creditsPerMonth * months,
    },
  };
}

// ---- server refusals ----

const commandMessages: Record<string, () => string> = {
  admin_audit_unavailable: messages.admin_org_error_audit_unavailable,
  admin_command_already_failed: messages.admin_org_error_already_failed,
  admin_command_already_succeeded: messages.admin_org_error_already_succeeded,
  admin_command_in_progress: messages.admin_org_error_in_progress,
  admin_idempotency_key_conflict: messages.admin_org_error_key_conflict,
  ambiguous_org_billing_account: messages.admin_org_error_ambiguous_account,
  bft_subsystem_unavailable: messages.admin_org_error_cft_unavailable,
  billing_unavailable: messages.admin_org_error_billing_unavailable,
  idempotency_conflict: messages.admin_org_error_key_conflict,
  invalid_admin_confirmation: messages.admin_org_error_confirmation,
  invalid_credits_per_seat: messages.admin_org_error_credits_per_seat,
  invalid_months: messages.admin_org_error_invalid_input,
  invalid_org_pool_grant: messages.admin_org_error_invalid_input,
  invalid_seats: messages.admin_org_error_invalid_input,
  invalid_start_month: messages.admin_org_error_invalid_input,
  month_already_funded: messages.admin_org_error_month_funded,
  not_found: messages.admin_org_error_not_found,
  org_billing_account_mismatch: messages.admin_org_error_account_mismatch,
  org_has_paid_coverage: messages.admin_org_error_paid_coverage,
  overlapping_pool_window: messages.admin_org_error_month_funded,
  start_month_in_past: messages.admin_org_error_month_past,
  start_month_too_far: messages.admin_org_error_month_too_far,
};

/** What a refused Organization command or read means for the operator; undefined for a code this page does not name. */
export function organizationErrorMessage(error: unknown): string | undefined {
  if (!(error instanceof AdminApiError) || !error.code) return undefined;
  return commandMessages[error.code]?.();
}

/**
 * Whether another try of a failed command may send the same idempotency key. The server records a command's outcome
 * once it runs: a refusal it decided (another 409, a 422, a 404) finishes the key, and a new try is a new command. When
 * the outcome is unknown (no answer, an answer that could not be read, the service unavailable, the command still
 * running), the same key lets the server replay its receipt instead of running the command twice.
 */
export function retriesWithSameKey(error: unknown): boolean {
  if (!(error instanceof AdminApiError)) return true;
  if (error.code === "admin_command_in_progress") return true;
  return error.status >= 500 || error.status === 429;
}

/** Why a monthly pool grant is not allowed now, in words. */
export function blockedReasonLabel(reason: string | null | undefined): string {
  switch (reason) {
    case "billing_unavailable":
      return messages.admin_org_blocked_billing_unavailable();
    case "org_has_paid_coverage":
      return messages.admin_org_blocked_paid_coverage();
    case "invalid_credits_per_seat":
      return messages.admin_org_blocked_credits_per_seat();
    case "org_billing_account_mismatch":
    case "ambiguous_org_billing_account":
    case "billing_account_not_found":
      return messages.admin_org_blocked_account({ code: reason });
    default:
      return messages.admin_org_blocked_other({ code: reason ?? "unknown" });
  }
}

type Services = AdminApi | AdminBrowser | AdminShellLinks;

/** A failed read: the page's own words for the refusals it names, else the shared handling. */
const readFailure = (
  failures: Failures,
  error: AdminRequestError,
  fallback: string
) => {
  const named = organizationErrorMessage(error);
  return named && !(error instanceof AdminApiError && error.status === 403)
    ? Effect.succeed<string | undefined>(named)
    : failures.read(error, fallback);
};

/** Fails a command with the message its confirmation shows. */
const commandIn =
  (failures: Failures) =>
  <A>(effect: Effect.Effect<A, AdminRequestError>) =>
    effect.pipe(
      Effect.catch((error) =>
        failures
          .command(error)
          .pipe(
            Effect.flatMap((message) =>
              Effect.fail(organizationErrorMessage(error) ?? message)
            )
          )
      )
    );

const makeOrganizationDetailModel = (
  orgId: string,
  options: {
    readonly back: Effect.Effect<void>;
    /** A command changed the Organization: the list shows stale figures. */
    readonly onChanged: Effect.Effect<void>;
  }
) =>
  Effect.gen(function* () {
    const api = yield* AdminApi;
    const links = yield* AdminShellLinks;
    const services = yield* Effect.context<Services>();
    const failures = yield* makeFailures;
    const command = commandIn(failures);
    const confirmation = yield* makeConfirmation;
    const loading = yield* FiberHandle.make();
    const currentMonth = utcMonth(yield* Clock.currentTimeMillis);
    const activity = yield* makeAuditLogModel({
      targetId: orgId,
      targetType: "organization",
    }).pipe(Effect.provideContext(services));
    const state = yield* SubscriptionRef.make<OrganizationDetailState>({
      activity,
      currentMonth,
      grant: undefined,
      notice: undefined,
      record: { status: "loading" },
    });
    /** The void key of each grant: every try of one void sends the same key. */
    const voidKeys = new Map<string, string>();

    const update = (
      change: (current: OrganizationDetailState) => OrganizationDetailState
    ) => SubscriptionRef.update(state, change);

    const load = Effect.gen(function* () {
      yield* update((current) =>
        current.record.status === "ready"
          ? current
          : { ...current, record: { status: "loading" } }
      );
      yield* api.getOrganization(orgId).pipe(
        Effect.matchEffect({
          onFailure: (error) =>
            readFailure(failures, error, messages.admin_org_load_failed()).pipe(
              Effect.flatMap((message) =>
                message
                  ? update((current) => ({
                      ...current,
                      record: { status: "error", message },
                    }))
                  : Effect.void
              )
            ),
          onSuccess: (detail) =>
            update((current) => ({ ...current, record: { status: "ready", detail } })),
        })
      );
    });
    const reload = FiberHandle.run(loading, load).pipe(Effect.asVoid);
    yield* reload;

    /** After a command: the page and its Activity read again. */
    const refreshAfter = (message: string) =>
      Effect.gen(function* () {
        yield* update((current) => ({
          ...current,
          grant: undefined,
          notice: { message, tone: "success" },
        }));
        yield* options.onChanged;
        yield* reload;
        yield* activity.reload;
      });

    const newGrantKey = Effect.sync(() =>
      createIdempotencyKey("grant-org-monthly-pool")
    );
    const newVoidKey = Effect.sync(() => createIdempotencyKey("void-org-monthly-pool"));

    /** Reads the clock again: a page left open across midnight UTC on the last day of a month moves on. */
    const sampleMonth = Effect.gen(function* () {
      const month = utcMonth(yield* Clock.currentTimeMillis);
      yield* update((current) =>
        current.currentMonth === month ? current : { ...current, currentMonth: month }
      );
      return month;
    });

    /**
     * Runs a command; a refusal the server decided finishes its key, so `rotate` gives the next try a new one (and the
     * open review with it).
     */
    const commandWithKey = <A>(
      effect: Effect.Effect<A, AdminRequestError>,
      rotate: Effect.Effect<string>
    ) =>
      effect.pipe(
        Effect.tapError((error) =>
          retriesWithSameKey(error)
            ? Effect.void
            : Effect.flatMap(rotate, (key) => confirmation.rekey(key))
        ),
        command
      );

    const ready = Effect.map(SubscriptionRef.get(state), (current) =>
      current.record.status === "ready" ? current.record.detail : undefined
    );

    const sandboxes = yield* makeOrganizationSandboxesModel(orgId, {
      onChanged: activity.reload,
      poolRemaining: Effect.map(ready, (detail) =>
        detail?.pool?.exists ? detail.pool.remaining_credits : undefined
      ),
    }).pipe(Effect.provideContext(services));

    const hostedModels = yield* makeOrganizationHostedModelsModel(orgId).pipe(
      Effect.provideContext(services)
    );

    const model: OrganizationDetailModel = {
      orgId,
      state,
      confirmation,
      sandboxes,
      hostedModels,
      reload,
      dismissNotice: update((current) => ({ ...current, notice: undefined })),
      openGrant: Effect.gen(function* () {
        const detail = yield* ready;
        if (!detail?.monthly_pool_grant_eligibility.allowed) return;
        yield* sampleMonth;
        const key = yield* newGrantKey;
        yield* update((current) => ({
          ...current,
          grant: {
            draft: {
              months: String(defaultGrantMonths),
              seats: "",
              startMonth: current.currentMonth,
            },
            key,
          },
        }));
      }),
      closeGrant: Effect.gen(function* () {
        const review = yield* SubscriptionRef.get(confirmation.state);
        if (review?.open || review?.busy) return;
        yield* update((current) => ({ ...current, grant: undefined }));
      }),
      setGrant: (change) =>
        Effect.gen(function* () {
          const { grant } = yield* SubscriptionRef.get(state);
          if (!grant) return;
          const draft = { ...grant.draft, ...change };
          const changed =
            draft.seats.trim() !== grant.draft.seats.trim() ||
            draft.months.trim() !== grant.draft.months.trim() ||
            draft.startMonth.trim() !== grant.draft.startMonth.trim();
          const key = changed ? yield* newGrantKey : grant.key;
          yield* update((current) =>
            current.grant ? { ...current, grant: { draft, key } } : current
          );
        }),
      reviewGrant: Effect.gen(function* () {
        const month = yield* sampleMonth;
        const { grant } = yield* SubscriptionRef.get(state);
        const detail = yield* ready;
        if (!grant || !detail) return;
        const result = grantPlan(grant.draft, detail, month);
        if (!result.ok) return;
        const { plan } = result;
        yield* confirmation.open({
          changes: [
            {
              after: messages.admin_org_grant_months_range({
                first: formatMonth(plan.startMonth),
                last: formatMonth(plan.lastMonth),
                months: monthsLabel(plan.months),
              }),
              before: "—",
              label: messages.admin_org_grant_period(),
            },
            {
              after: messages.admin_org_grant_monthly_value({
                credits: formatCreditsUsd(plan.creditsPerMonth),
                seats: seatsLabel(plan.seats),
              }),
              before: "—",
              label: messages.admin_org_grant_each_month(),
            },
            {
              after: formatCreditsUsd(plan.totalCredits),
              before: "—",
              label: messages.admin_org_grant_total(),
            },
          ],
          explanation: messages.admin_org_grant_explanation({
            name: detail.organization.name,
          }),
          key: grant.key,
          keyPrefix: "grant-org-monthly-pool",
          run: (key, reason) =>
            Effect.gen(function* () {
              const granted = yield* commandWithKey(
                api.grantOrganizationPool(orgId, {
                  confirmation: plan.confirmation,
                  idempotencyKey: key,
                  months: plan.months,
                  reason,
                  seats: plan.seats,
                  startMonth: plan.startMonth,
                }),
                Effect.gen(function* () {
                  const next = yield* newGrantKey;
                  yield* update((current) =>
                    current.grant
                      ? { ...current, grant: { ...current.grant, key: next } }
                      : current
                  );
                  return next;
                })
              );
              yield* refreshAfter(
                messages.admin_org_granted({
                  credits: formatCreditsUsd(granted.credits_per_month),
                  first: formatMonth(granted.start_month),
                  months: monthsLabel(granted.months),
                  seats: seatsLabel(granted.seats),
                })
              );
            }),
          title: messages.admin_org_grant_review_title(),
          typed: plan.confirmation,
        });
      }),
      reviewVoid: (commandId) =>
        Effect.gen(function* () {
          const detail = yield* ready;
          const batch = detail?.pool_grant_batches.find(
            (candidate) => candidate.command_id === commandId
          );
          if (!detail || !batch || batch.voidable_months_count <= 0) return;
          const key = voidKeys.get(commandId) ?? (yield* newVoidKey);
          voidKeys.set(commandId, key);
          const expected = voidConfirmation(detail.organization.slug, commandId);
          yield* confirmation.open({
            changes: [
              {
                after: messages.admin_org_void_after(),
                before: messages.admin_org_void_before({
                  count: batch.voidable_months_count,
                }),
                label: messages.admin_org_void_future_months(),
              },
            ],
            destructive: true,
            explanation: messages.admin_org_void_explanation(),
            key,
            keyPrefix: "void-org-monthly-pool",
            run: (idempotencyKey, reason) =>
              Effect.gen(function* () {
                const result = yield* commandWithKey(
                  api.voidOrganizationPoolGrant(orgId, commandId, {
                    confirmation: expected,
                    idempotencyKey,
                    reason,
                  }),
                  Effect.gen(function* () {
                    const next = yield* newVoidKey;
                    voidKeys.set(commandId, next);
                    return next;
                  })
                );
                voidKeys.delete(commandId);
                // A replay of a void whose answer was lost voids nothing new: `voided` is every month it voided.
                yield* refreshAfter(
                  messages.admin_org_voided({
                    count: result.voided.length,
                    kept: messages.admin_org_issued_months_kept({
                      count: result.preserved_active.length,
                    }),
                  })
                );
              }),
            title: messages.admin_org_void_review_title(),
            typed: expected,
          });
        }),
      openCmft: links.openCmftOrganization(orgId),
      back: options.back,
    };
    return model;
  });

const orgParam = "org";

export const makeOrganizationsModel = Effect.gen(function* () {
  const api = yield* AdminApi;
  const browser = yield* AdminBrowser;
  const services = yield* Effect.context<Services>();
  const viewScope = yield* Effect.scope;
  const failures = yield* makeFailures;
  const loading = yield* FiberHandle.make();
  const state = yield* SubscriptionRef.make<OrganizationsState>({
    list: { status: "loading" },
    page: undefined,
    searchDraft: "",
    searchFilter: "",
  });
  let pageScope: Scope.Closeable | undefined;
  /** A command on an Organization's page changed figures the list shows. */
  let listStale = false;

  const update = (change: (current: OrganizationsState) => OrganizationsState) =>
    SubscriptionRef.update(state, change);
  const updateReady = (
    change: (
      current: Extract<OrganizationsList, { status: "ready" }>
    ) => OrganizationsList
  ) =>
    update((current) =>
      current.list.status === "ready"
        ? { ...current, list: change(current.list) }
        : current
    );
  const filterOptions = Effect.map(SubscriptionRef.get(state), ({ searchFilter }) =>
    searchFilter ? { query: searchFilter } : {}
  );

  const load = Effect.gen(function* () {
    yield* update((current) => ({ ...current, list: { status: "loading" } }));
    const filter = yield* filterOptions;
    yield* api.listOrganizations({ ...filter, limit: organizationPageSize }).pipe(
      Effect.matchEffect({
        // CFT unreachable is an error with a retry, never an empty list.
        onFailure: (error) =>
          readFailure(failures, error, messages.admin_orgs_load_error()).pipe(
            Effect.flatMap((message) =>
              message
                ? update((current) => ({
                    ...current,
                    list: { status: "error", message },
                  }))
                : Effect.void
            )
          ),
        onSuccess: (page) =>
          update((current) => ({
            ...current,
            list: {
              status: "ready",
              hasMore: page.hasMore,
              loadMoreError: undefined,
              loadingMore: false,
              nextCursor: page.nextCursor,
              organizations: page.data,
            },
          })),
      })
    );
  });
  const reload = FiberHandle.run(loading, load).pipe(Effect.asVoid);

  const fetchMore = (cursor: string) =>
    Effect.gen(function* () {
      const filter = yield* filterOptions;
      yield* api
        .listOrganizations({ cursor, ...filter, limit: organizationPageSize })
        .pipe(
          Effect.matchEffect({
            onFailure: (error) => {
              // A cursor the server no longer accepts starts the list again from its first page.
              if (error instanceof AdminApiError && error.code === "invalid_cursor")
                return load;
              return readFailure(
                failures,
                error,
                messages.admin_orgs_load_error()
              ).pipe(
                Effect.flatMap((message) =>
                  message
                    ? updateReady((list) => ({
                        ...list,
                        loadMoreError: message,
                        loadingMore: false,
                      }))
                    : Effect.void
                )
              );
            },
            onSuccess: (page) =>
              updateReady((list) => ({
                status: "ready",
                hasMore: page.hasMore,
                loadMoreError: undefined,
                loadingMore: false,
                nextCursor: page.nextCursor,
                organizations: [...list.organizations, ...page.data],
              })),
          })
        );
    });

  const dropPage = Effect.gen(function* () {
    const scope = pageScope;
    pageScope = undefined;
    yield* update((current) => ({ ...current, page: undefined }));
    if (scope) yield* Scope.close(scope, Exit.void);
  });

  const hrefWithOrg = (orgId: string | undefined) =>
    Effect.map(browser.href, (href) => {
      const url = new URL(href);
      if (orgId) url.searchParams.set(orgParam, orgId);
      else url.searchParams.delete(orgParam);
      return `${url.pathname}${url.search}${url.hash}`;
    });

  const showPage = (orgId: string) =>
    Effect.gen(function* () {
      yield* dropPage;
      const scope = yield* Scope.fork(viewScope);
      pageScope = scope;
      const page = yield* makeOrganizationDetailModel(orgId, {
        back: closeOrganization,
        onChanged: Effect.sync(() => {
          listStale = true;
        }),
      }).pipe(Scope.provide(scope), Effect.provideContext(services));
      yield* update((current) => ({ ...current, page }));
    });

  const closeOrganization: Effect.Effect<void> = Effect.gen(function* () {
    yield* browser.push(yield* hrefWithOrg(undefined));
    yield* dropPage;
    const { list } = yield* SubscriptionRef.get(state);
    // The list reads again, with its search, when it was never read or a command changed it.
    if (list.status === "loading" || listStale) {
      listStale = false;
      yield* reload;
    }
  });

  const initialOrg = new URL(yield* browser.href).searchParams.get(orgParam);
  if (initialOrg) yield* showPage(initialOrg);
  else yield* reload;

  const applyFilter = (searchFilter: string) =>
    Effect.gen(function* () {
      const previous = yield* SubscriptionRef.getAndUpdate(state, (current) => ({
        ...current,
        searchFilter,
      }));
      if (previous.searchFilter !== searchFilter || previous.list.status === "error")
        yield* reload;
    });

  const model: OrganizationsModel = {
    state,
    reload,
    loadMore: Effect.gen(function* () {
      const { list } = yield* SubscriptionRef.get(state);
      if (
        list.status !== "ready" ||
        list.loadingMore ||
        !list.hasMore ||
        !list.nextCursor
      )
        return;
      const cursor = list.nextCursor;
      yield* updateReady((current) => ({
        ...current,
        loadMoreError: undefined,
        loadingMore: true,
      }));
      yield* FiberHandle.run(loading, fetchMore(cursor));
    }),
    setSearchDraft: (searchDraft) => update((current) => ({ ...current, searchDraft })),
    submitFilter: Effect.gen(function* () {
      yield* applyFilter((yield* SubscriptionRef.get(state)).searchDraft.trim());
    }),
    clearFilter: Effect.gen(function* () {
      yield* update((current) => ({ ...current, searchDraft: "" }));
      yield* applyFilter("");
    }),
    openOrganization: (orgId) =>
      Effect.gen(function* () {
        yield* browser.push(yield* hrefWithOrg(orgId));
        yield* showPage(orgId);
      }),
    closeOrganization,
  };
  return model;
});
