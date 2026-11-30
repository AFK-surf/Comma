// Guest mode: the policy that lets people try Comma without signing in, and the Salix tenant guests share.
import { Effect, FiberHandle, SubscriptionRef } from "effect";
import {
  AdminApi,
  AdminApiError,
  type GuestModePolicy,
  type GuestModeSettings,
} from "./adminApi";
import { AdminBrowser } from "./adminBrowser";
import {
  AdminShellLinks,
  makeConfirmation,
  makeFailures,
  type Confirmation,
  type ConfirmationChange,
} from "./adminModel";
import { messages } from "@comma/i18n";

export const updateGuestPolicyConfirmation = "update-guest-policy:comma";
export const createGuestTenantConfirmation = "create-guest-tenant:comma";
const secondsPerDay = 86_400;
const creditsPerUsd = 1_000_000;
const limits = {
  dailyCreation: { min: 0, max: 100_000 },
  tenantConcurrency: { min: 1, max: 512 },
  sessionTtlSeconds: { min: 3_600, max: 2_592_000 },
  powDifficulty: { min: 8, max: 24 },
  imDailyCreation: { min: 0, max: 100_000 },
  imHourlyCreation: { min: 0, max: 100_000 },
  imTrialCredits: { min: 0, max: 20_000_000 },
  imDailyBudgetCredits: { min: 0, max: 1_000_000_000 },
} as const;

export interface GuestModeNotice {
  readonly message: string;
  readonly tone: "error" | "success";
}

export interface GuestModeState {
  readonly concurrency: string;
  readonly copiedTenantId: string | undefined;
  readonly dailyLimit: string;
  readonly enabled: boolean;
  readonly error: string | undefined;
  readonly lifetimeDays: string;
  readonly notice: GuestModeNotice | undefined;
  /** The saved policy; undefined while it loads. */
  readonly policy: GuestModePolicy | undefined;
  readonly powDifficulty: string;
  readonly imEnabled: boolean;
  readonly imessageGuestEnabled: boolean;
  readonly telegramGuestEnabled: boolean;
  readonly imPauseExistingWhenDisabled: boolean;
  readonly telegramRequireEntryToken: boolean;
  readonly imDailyLimit: string;
  readonly imHourlyLimit: string;
  readonly imTrialUsd: string;
  readonly telegramTrialUsd: string;
  readonly telegramVerifiedTrialUsd: string;
  readonly telegramPremiumTrialUsd: string;
  readonly imessageDailyBudgetUsd: string;
  readonly telegramDailyBudgetUsd: string;
  readonly telegramVerifiedDailyBudgetUsd: string;
}

export type GuestModeField =
  | "concurrency"
  | "dailyLimit"
  | "lifetimeDays"
  | "powDifficulty"
  | "imDailyLimit"
  | "imHourlyLimit"
  | "imTrialUsd"
  | "telegramTrialUsd"
  | "telegramVerifiedTrialUsd"
  | "telegramPremiumTrialUsd"
  | "imessageDailyBudgetUsd"
  | "telegramDailyBudgetUsd"
  | "telegramVerifiedDailyBudgetUsd";

export type GuestModeBooleanField =
  | "enabled"
  | "imEnabled"
  | "imessageGuestEnabled"
  | "telegramGuestEnabled"
  | "imPauseExistingWhenDisabled"
  | "telegramRequireEntryToken";

export interface GuestModeModel {
  readonly state: SubscriptionRef.SubscriptionRef<GuestModeState>;
  readonly confirmation: Confirmation;
  readonly reload: Effect.Effect<void>;
  readonly setField: (field: GuestModeField, value: string) => Effect.Effect<void>;
  readonly setBoolean: (
    field: GuestModeBooleanField,
    value: boolean
  ) => Effect.Effect<void>;
  readonly setEnabled: (enabled: boolean) => Effect.Effect<void>;
  readonly dismissNotice: Effect.Effect<void>;
  readonly copyTenantId: Effect.Effect<void>;
  readonly openFreeRouterModels: Effect.Effect<void>;
  readonly reviewPolicy: Effect.Effect<void>;
  readonly reviewTenant: Effect.Effect<void>;
  /** Puts the form back to the saved policy. */
  readonly discard: Effect.Effect<void>;
}

/** True when the backend exposes IM guest policy fields. */
export function hasImGuestPolicy(policy: GuestModePolicy | undefined): boolean {
  return (
    policy !== undefined &&
    policy.im_enabled !== undefined &&
    policy.imessage_guest_enabled !== undefined &&
    policy.telegram_guest_enabled !== undefined &&
    policy.im_pause_existing_when_disabled !== undefined &&
    policy.telegram_require_entry_token !== undefined &&
    policy.im_daily_creation_limit !== undefined &&
    policy.im_hourly_creation_limit !== undefined &&
    policy.im_trial_credits !== undefined &&
    policy.telegram_trial_credits !== undefined &&
    policy.telegram_verified_trial_credits !== undefined &&
    policy.telegram_premium_trial_credits !== undefined &&
    policy.imessage_daily_budget_credits !== undefined &&
    policy.telegram_daily_budget_credits !== undefined &&
    policy.telegram_verified_daily_budget_credits !== undefined
  );
}

/** Formats integer micro-credits (`1 USD = 1_000_000`) as a plain decimal USD string. */
export function formatCreditsAsUsd(credits: number): string {
  const whole = Math.floor(credits / creditsPerUsd);
  const remainder = credits % creditsPerUsd;
  if (remainder === 0) return String(whole);
  const frac = String(remainder).padStart(6, "0").replace(/0+$/, "");
  return `${whole}.${frac}`;
}

/** Parses a plain non-negative USD decimal string (up to 6 decimal places) to integer micro-credits. */
export function parseUsdToCredits(text: string): number {
  const trimmed = text.trim();
  const match = /^(\d+)(?:\.(\d{1,6}))?$/.exec(trimmed);
  if (!match) return Number.NaN;
  const whole = Number(match[1]);
  const frac = match[2] ? Number(match[2].padEnd(6, "0")) : 0;
  return whole * creditsPerUsd + frac;
}

/** The edited policy as the form reads it: each field's error, and whether it can be saved. */
export function guestModeForm(state: GuestModeState, busy: boolean) {
  const { policy } = state;
  const imSupported = hasImGuestPolicy(policy);
  const daily = parseWhole(state.dailyLimit);
  const tenantConcurrency = parseWhole(state.concurrency);
  const ttlSeconds = policy ? lifetimeSeconds(state.lifetimeDays, policy) : Number.NaN;
  const difficulty = parseWhole(state.powDifficulty);
  const dailyError: string | undefined = inRange(daily, limits.dailyCreation)
    ? undefined
    : messages.admin_guest_daily_invalid();
  const concurrencyError: string | undefined = inRange(
    tenantConcurrency,
    limits.tenantConcurrency
  )
    ? undefined
    : messages.admin_guest_concurrency_invalid();
  const lifetimeError: string | undefined = inRange(
    ttlSeconds,
    limits.sessionTtlSeconds
  )
    ? undefined
    : messages.admin_guest_lifetime_invalid();
  const difficultyError: string | undefined = inRange(difficulty, limits.powDifficulty)
    ? undefined
    : messages.admin_guest_pow_invalid();

  const imDaily = parseWhole(state.imDailyLimit);
  const imHourly = parseWhole(state.imHourlyLimit);
  const imTrialCredits = parseUsdToCredits(state.imTrialUsd);
  const telegramTrialCredits = parseUsdToCredits(state.telegramTrialUsd);
  const telegramVerifiedTrialCredits = parseUsdToCredits(
    state.telegramVerifiedTrialUsd
  );
  const telegramPremiumTrialCredits = parseUsdToCredits(state.telegramPremiumTrialUsd);
  const imessageDailyBudgetCredits = parseUsdToCredits(state.imessageDailyBudgetUsd);
  const telegramDailyBudgetCredits = parseUsdToCredits(state.telegramDailyBudgetUsd);
  const telegramVerifiedDailyBudgetCredits = parseUsdToCredits(
    state.telegramVerifiedDailyBudgetUsd
  );

  const imDailyError: string | undefined =
    !imSupported || inRange(imDaily, limits.imDailyCreation)
      ? undefined
      : messages.admin_im_guest_limit_invalid();
  const imHourlyError: string | undefined =
    !imSupported || inRange(imHourly, limits.imHourlyCreation)
      ? undefined
      : messages.admin_im_guest_limit_invalid();
  const imTrialError: string | undefined =
    !imSupported || inRange(imTrialCredits, limits.imTrialCredits)
      ? undefined
      : messages.admin_im_guest_trial_invalid();
  const telegramTrialError: string | undefined =
    !imSupported || inRange(telegramTrialCredits, limits.imTrialCredits)
      ? undefined
      : messages.admin_im_guest_trial_invalid();
  const telegramVerifiedTrialError: string | undefined =
    !imSupported || inRange(telegramVerifiedTrialCredits, limits.imTrialCredits)
      ? undefined
      : messages.admin_im_guest_trial_invalid();
  const telegramPremiumTrialError: string | undefined =
    !imSupported || inRange(telegramPremiumTrialCredits, limits.imTrialCredits)
      ? undefined
      : messages.admin_im_guest_trial_invalid();
  const imessageBudgetError: string | undefined =
    !imSupported || inRange(imessageDailyBudgetCredits, limits.imDailyBudgetCredits)
      ? undefined
      : messages.admin_im_guest_budget_invalid();
  const telegramBudgetError: string | undefined =
    !imSupported || inRange(telegramDailyBudgetCredits, limits.imDailyBudgetCredits)
      ? undefined
      : messages.admin_im_guest_budget_invalid();
  const telegramVerifiedBudgetError: string | undefined =
    !imSupported ||
    inRange(telegramVerifiedDailyBudgetCredits, limits.imDailyBudgetCredits)
      ? undefined
      : messages.admin_im_guest_budget_invalid();

  const tenantId = policy?.salix_tenant_id ?? null;
  const tenantMissing =
    (state.enabled || (imSupported && state.imEnabled)) && !tenantId;
  const webChanged =
    policy !== undefined &&
    (state.enabled !== policy.enabled ||
      daily !== policy.daily_creation_limit ||
      tenantConcurrency !== policy.tenant_concurrency ||
      ttlSeconds !== policy.session_ttl_seconds ||
      difficulty !== policy.pow_difficulty);
  const imChanged =
    imSupported &&
    policy !== undefined &&
    (state.imEnabled !== policy.im_enabled ||
      state.imessageGuestEnabled !== policy.imessage_guest_enabled ||
      state.telegramGuestEnabled !== policy.telegram_guest_enabled ||
      state.imPauseExistingWhenDisabled !== policy.im_pause_existing_when_disabled ||
      state.telegramRequireEntryToken !== policy.telegram_require_entry_token ||
      imDaily !== policy.im_daily_creation_limit ||
      imHourly !== policy.im_hourly_creation_limit ||
      imTrialCredits !== policy.im_trial_credits ||
      telegramTrialCredits !== policy.telegram_trial_credits ||
      telegramVerifiedTrialCredits !== policy.telegram_verified_trial_credits ||
      telegramPremiumTrialCredits !== policy.telegram_premium_trial_credits ||
      imessageDailyBudgetCredits !== policy.imessage_daily_budget_credits ||
      telegramDailyBudgetCredits !== policy.telegram_daily_budget_credits ||
      telegramVerifiedDailyBudgetCredits !==
        policy.telegram_verified_daily_budget_credits);
  const changed = webChanged || imChanged;
  const hasErrors = Boolean(
    dailyError ||
    concurrencyError ||
    lifetimeError ||
    difficultyError ||
    imDailyError ||
    imHourlyError ||
    imTrialError ||
    telegramTrialError ||
    telegramVerifiedTrialError ||
    telegramPremiumTrialError ||
    imessageBudgetError ||
    telegramBudgetError ||
    telegramVerifiedBudgetError
  );
  const canSave = changed && !busy && !hasErrors && !tenantMissing;
  return {
    canSave,
    changed,
    concurrencyError,
    daily,
    dailyError,
    difficulty,
    difficultyError,
    imDaily,
    imDailyError,
    imHourly,
    imHourlyError,
    imSupported,
    imTrialCredits,
    imTrialError,
    imessageBudgetError,
    imessageDailyBudgetCredits,
    lifetimeError,
    telegramBudgetError,
    telegramDailyBudgetCredits,
    telegramPremiumTrialCredits,
    telegramPremiumTrialError,
    telegramTrialCredits,
    telegramTrialError,
    telegramVerifiedBudgetError,
    telegramVerifiedDailyBudgetCredits,
    telegramVerifiedTrialCredits,
    telegramVerifiedTrialError,
    tenantConcurrency,
    tenantId,
    tenantMissing,
    ttlSeconds,
  };
}

const emptyState: GuestModeState = {
  concurrency: "",
  copiedTenantId: undefined,
  dailyLimit: "",
  enabled: false,
  error: undefined,
  lifetimeDays: "",
  notice: undefined,
  policy: undefined,
  powDifficulty: "",
  imEnabled: false,
  imessageGuestEnabled: false,
  telegramGuestEnabled: false,
  imPauseExistingWhenDisabled: true,
  telegramRequireEntryToken: false,
  imDailyLimit: "",
  imHourlyLimit: "",
  imTrialUsd: "",
  telegramTrialUsd: "",
  telegramVerifiedTrialUsd: "",
  telegramPremiumTrialUsd: "",
  imessageDailyBudgetUsd: "",
  telegramDailyBudgetUsd: "",
  telegramVerifiedDailyBudgetUsd: "",
};

const withPolicy = (
  state: GuestModeState,
  policy: GuestModePolicy
): GuestModeState => ({
  ...state,
  concurrency: String(policy.tenant_concurrency),
  dailyLimit: String(policy.daily_creation_limit),
  enabled: policy.enabled,
  lifetimeDays: formatDays(policy.session_ttl_seconds),
  policy,
  powDifficulty: String(policy.pow_difficulty),
  imEnabled: policy.im_enabled ?? false,
  imessageGuestEnabled: policy.imessage_guest_enabled ?? false,
  telegramGuestEnabled: policy.telegram_guest_enabled ?? false,
  imPauseExistingWhenDisabled: policy.im_pause_existing_when_disabled ?? true,
  telegramRequireEntryToken: policy.telegram_require_entry_token ?? false,
  imDailyLimit:
    policy.im_daily_creation_limit !== undefined
      ? String(policy.im_daily_creation_limit)
      : "",
  imHourlyLimit:
    policy.im_hourly_creation_limit !== undefined
      ? String(policy.im_hourly_creation_limit)
      : "",
  imTrialUsd:
    policy.im_trial_credits !== undefined
      ? formatCreditsAsUsd(policy.im_trial_credits)
      : "",
  telegramTrialUsd:
    policy.telegram_trial_credits !== undefined
      ? formatCreditsAsUsd(policy.telegram_trial_credits)
      : "",
  telegramVerifiedTrialUsd:
    policy.telegram_verified_trial_credits !== undefined
      ? formatCreditsAsUsd(policy.telegram_verified_trial_credits)
      : "",
  telegramPremiumTrialUsd:
    policy.telegram_premium_trial_credits !== undefined
      ? formatCreditsAsUsd(policy.telegram_premium_trial_credits)
      : "",
  imessageDailyBudgetUsd:
    policy.imessage_daily_budget_credits !== undefined
      ? formatCreditsAsUsd(policy.imessage_daily_budget_credits)
      : "",
  telegramDailyBudgetUsd:
    policy.telegram_daily_budget_credits !== undefined
      ? formatCreditsAsUsd(policy.telegram_daily_budget_credits)
      : "",
  telegramVerifiedDailyBudgetUsd:
    policy.telegram_verified_daily_budget_credits !== undefined
      ? formatCreditsAsUsd(policy.telegram_verified_daily_budget_credits)
      : "",
});

export const makeGuestModeModel = Effect.gen(function* () {
  const api = yield* AdminApi;
  const browser = yield* AdminBrowser;
  const links = yield* AdminShellLinks;
  const failures = yield* makeFailures;
  const state = yield* SubscriptionRef.make(emptyState);
  const confirmation = yield* makeConfirmation;
  const loading = yield* FiberHandle.make();

  const update = (change: (current: GuestModeState) => GuestModeState) =>
    SubscriptionRef.update(state, change);

  const load = Effect.gen(function* () {
    yield* update((current) => ({ ...current, error: undefined, policy: undefined }));
    yield* api.getGuestMode.pipe(
      Effect.matchEffect({
        onFailure: (error) =>
          failures
            .read(error, messages.admin_guest_load_error())
            .pipe(
              Effect.flatMap((message) =>
                message
                  ? update((current) => ({ ...current, error: message }))
                  : Effect.void
              )
            ),
        onSuccess: (policy) => update((current) => withPolicy(current, policy)),
      })
    );
  });
  const reload = FiberHandle.run(loading, load).pipe(Effect.asVoid);
  yield* reload;

  const reloadAfterConflict = Effect.gen(function* () {
    yield* update((current) => ({
      ...current,
      notice: {
        message: messages.admin_guest_conflict(),
        tone: "error",
      },
    }));
    yield* reload;
  });

  /** Runs a guest-mode command; a stale revision shows the latest policy instead of failing. */
  const guestCommand = (command: Effect.Effect<void, unknown>) =>
    command.pipe(
      Effect.catch((error) => {
        if (isGuestPolicyConflict(error)) return reloadAfterConflict;
        const message = guestCommandMessage(error);
        return (message ? Effect.succeed(message) : failures.command(error)).pipe(
          Effect.flatMap((shown) => Effect.fail(shown))
        );
      })
    );

  const savePolicy = (key: string, reason: string) =>
    guestCommand(
      Effect.gen(function* () {
        const current = yield* SubscriptionRef.get(state);
        const { policy } = current;
        if (!policy) return;
        const form = guestModeForm(current, false);
        const settings: GuestModeSettings = {
          enabled: current.enabled,
          daily_creation_limit: form.daily,
          tenant_concurrency: form.tenantConcurrency,
          session_ttl_seconds: form.ttlSeconds,
          pow_difficulty: form.difficulty,
          revision: policy.revision,
          ...(form.imSupported
            ? {
                im_enabled: current.imEnabled,
                imessage_guest_enabled: current.imessageGuestEnabled,
                telegram_guest_enabled: current.telegramGuestEnabled,
                im_pause_existing_when_disabled: current.imPauseExistingWhenDisabled,
                telegram_require_entry_token: current.telegramRequireEntryToken,
                im_daily_creation_limit: form.imDaily,
                im_hourly_creation_limit: form.imHourly,
                im_trial_credits: form.imTrialCredits,
                telegram_trial_credits: form.telegramTrialCredits,
                telegram_verified_trial_credits: form.telegramVerifiedTrialCredits,
                telegram_premium_trial_credits: form.telegramPremiumTrialCredits,
                imessage_daily_budget_credits: form.imessageDailyBudgetCredits,
                telegram_daily_budget_credits: form.telegramDailyBudgetCredits,
                telegram_verified_daily_budget_credits:
                  form.telegramVerifiedDailyBudgetCredits,
              }
            : {}),
        };
        const saved = yield* api.updateGuestMode(settings, {
          confirmation: updateGuestPolicyConfirmation,
          idempotencyKey: key,
          reason,
        });
        yield* update((value) => ({
          ...withPolicy(value, saved),
          notice: {
            message: messages.admin_guest_saved(),
            tone: "success",
          },
        }));
      })
    );

  const createTenant = (key: string, reason: string) =>
    guestCommand(
      Effect.gen(function* () {
        const current = yield* SubscriptionRef.get(state);
        if (!current.policy) return;
        const saved = yield* api.createGuestTenant(current.policy.revision, {
          confirmation: createGuestTenantConfirmation,
          idempotencyKey: key,
          reason,
        });
        // Keep unsaved policy edits; they save against the new revision.
        yield* update((value) => ({
          ...value,
          notice: {
            message: messages.admin_guest_tenant_created(),
            tone: "success",
          },
          policy: saved,
        }));
      })
    );

  const model: GuestModeModel = {
    state,
    confirmation,
    reload,
    setField: (field, value) => update((current) => ({ ...current, [field]: value })),
    setBoolean: (field, value) => update((current) => ({ ...current, [field]: value })),
    setEnabled: (enabled) => update((current) => ({ ...current, enabled })),
    dismissNotice: update((current) => ({ ...current, notice: undefined })),
    copyTenantId: Effect.gen(function* () {
      const tenantId = (yield* SubscriptionRef.get(state)).policy?.salix_tenant_id;
      if (!tenantId) return;
      yield* browser.copy(tenantId);
      yield* update((current) => ({ ...current, copiedTenantId: tenantId }));
    }).pipe(Effect.ignore),
    openFreeRouterModels: links.select("free-models"),
    reviewPolicy: Effect.gen(function* () {
      const current = yield* SubscriptionRef.get(state);
      if (!current.policy) return;
      yield* confirmation.open({
        changes: guestPolicyChanges(current, current.policy),
        explanation: messages.admin_guest_save_explanation(),
        keyPrefix: "guest-policy",
        run: savePolicy,
        title: messages.admin_guest_save_title(),
        typed: "guest mode",
      });
    }),
    reviewTenant: confirmation.open({
      explanation: messages.admin_guest_tenant_explanation(),
      keyPrefix: "create-guest-tenant",
      run: createTenant,
      title: messages.admin_guest_tenant_title(),
      typed: "guest mode",
    }),
    discard: update((current) =>
      current.policy ? withPolicy(current, current.policy) : current
    ),
  };
  return model;
});

const onOff = (enabled: boolean) =>
  enabled ? messages.admin_enabled() : messages.admin_disabled();

const usd = (credits: number) => `$${formatCreditsAsUsd(credits)}`;

/** The policy fields the form changes, as the review shows them. */
export function guestPolicyChanges(
  state: GuestModeState,
  policy: GuestModePolicy
): ConfirmationChange[] {
  const form = guestModeForm(state, false);
  const changes: ConfirmationChange[] = [];
  const add = (label: string, before: string, after: string) => {
    if (before !== after) changes.push({ label, before, after });
  };
  add(messages.admin_guest_mode(), onOff(policy.enabled), onOff(state.enabled));
  add(
    messages.admin_guest_daily(),
    String(policy.daily_creation_limit),
    String(form.daily)
  );
  add(
    messages.admin_guest_concurrency(),
    String(policy.tenant_concurrency),
    String(form.tenantConcurrency)
  );
  add(
    messages.admin_guest_lifetime(),
    messages.admin_days({ count: formatDays(policy.session_ttl_seconds) }),
    messages.admin_days({ count: formatDays(form.ttlSeconds) })
  );
  add(
    messages.admin_guest_pow(),
    messages.admin_bits({ count: policy.pow_difficulty }),
    messages.admin_bits({ count: form.difficulty })
  );
  if (form.imSupported) {
    add(
      messages.admin_im_guest_enabled(),
      onOff(policy.im_enabled!),
      onOff(state.imEnabled)
    );
    add(
      messages.admin_im_guest_imessage(),
      onOff(policy.imessage_guest_enabled!),
      onOff(state.imessageGuestEnabled)
    );
    add(
      messages.admin_im_guest_telegram(),
      onOff(policy.telegram_guest_enabled!),
      onOff(state.telegramGuestEnabled)
    );
    add(
      messages.admin_im_guest_pause_existing(),
      onOff(policy.im_pause_existing_when_disabled!),
      onOff(state.imPauseExistingWhenDisabled)
    );
    add(
      messages.admin_im_guest_tg_require_entry(),
      onOff(policy.telegram_require_entry_token!),
      onOff(state.telegramRequireEntryToken)
    );
    add(
      messages.admin_im_guest_daily_limit(),
      String(policy.im_daily_creation_limit!),
      String(form.imDaily)
    );
    add(
      messages.admin_im_guest_hourly_limit(),
      String(policy.im_hourly_creation_limit!),
      String(form.imHourly)
    );
    add(
      messages.admin_im_guest_imessage_trial(),
      usd(policy.im_trial_credits!),
      usd(form.imTrialCredits)
    );
    add(
      messages.admin_im_guest_tg_trial(),
      usd(policy.telegram_trial_credits!),
      usd(form.telegramTrialCredits)
    );
    add(
      messages.admin_im_guest_tg_verified_trial(),
      usd(policy.telegram_verified_trial_credits!),
      usd(form.telegramVerifiedTrialCredits)
    );
    add(
      messages.admin_im_guest_tg_premium_trial(),
      usd(policy.telegram_premium_trial_credits!),
      usd(form.telegramPremiumTrialCredits)
    );
    add(
      messages.admin_im_guest_imessage_budget(),
      usd(policy.imessage_daily_budget_credits!),
      usd(form.imessageDailyBudgetCredits)
    );
    add(
      messages.admin_im_guest_tg_budget(),
      usd(policy.telegram_daily_budget_credits!),
      usd(form.telegramDailyBudgetCredits)
    );
    add(
      messages.admin_im_guest_tg_verified_budget(),
      usd(policy.telegram_verified_daily_budget_credits!),
      usd(form.telegramVerifiedDailyBudgetCredits)
    );
  }
  return changes;
}

function isGuestPolicyConflict(error: unknown) {
  return (
    error instanceof AdminApiError &&
    error.status === 409 &&
    error.code === "guest_policy_conflict"
  );
}

function guestCommandMessage(error: unknown) {
  if (error instanceof AdminApiError) {
    if (error.code === "guest_tenant_required") {
      return messages.admin_guest_tenant_required();
    }
    if (error.code === "invalid_guest_policy") {
      return messages.admin_guest_invalid();
    }
  }
  return undefined;
}

function parseWhole(text: string) {
  return /^\d+$/.test(text.trim()) ? Number(text.trim()) : Number.NaN;
}

function inRange(value: number, range: { max: number; min: number }) {
  return Number.isInteger(value) && value >= range.min && value <= range.max;
}

function formatDays(seconds: number) {
  return String(Number((seconds / secondsPerDay).toFixed(4)));
}

function lifetimeSeconds(daysText: string, policy: GuestModePolicy) {
  // A rounded display value keeps the exact saved lifetime until it is edited.
  if (daysText === formatDays(policy.session_ttl_seconds)) {
    return policy.session_ttl_seconds;
  }
  const days = daysText.trim() ? Number(daysText) : Number.NaN;
  return Number.isFinite(days) ? Math.round(days * secondsPerDay) : Number.NaN;
}
