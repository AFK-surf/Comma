import {
  useCallback,
  useEffect,
  useMemo,
  useRef,
  useState,
  useSyncExternalStore,
} from "react";
import { useCommaLocale, useCommaMessages } from "@comma/i18n/react";
import { getNativeBridge } from "@comma/native-bridge";
import { Button } from "@comma/ui/components/Button";
import { ChoiceList } from "@comma/ui/components/choice-list";
import { Dialog } from "@comma/ui/components/dialog";
import { InputField } from "@comma/ui/components/input";
import {
  ModelPicker,
  type ModelPickerAccount,
  type ModelPickerModel,
  type ModelPickerValue,
} from "@comma/ui/components/model-picker";
import { ModelVendorIcon } from "@comma/ui/components/model-icons/ModelVendorIcon";
import { MoreHorizontalIcon, ReloadIcon } from "@comma/ui/components/icons";
import { Checkbox } from "@comma/ui/components/checkbox";
import { COPY_FEEDBACK_TOAST_ID, toast } from "@comma/ui/components/toast";
import { Tooltip } from "@comma/ui/components/tooltip";
import {
  SettingsBanner,
  type SettingsCategoryDefinition,
  type SettingsCategoryDetail,
  type SettingsDetailStatus,
} from "@comma/ui/components/settings";
import {
  SettingsAddButton,
  settingsCompactButtonClassName,
  type SettingsPanelItem,
  type SettingsPanelTile,
} from "@comma/ui/components/settings-panel";
import {
  useCall,
  useTopic,
  type AgentSelection,
  type CatalogModel,
  type ModelProtocol,
  type ProviderPreset,
  type QuotaResetKind,
  type QuotaResetOffer,
  type SettingsAgent,
  type ShownModel,
  type ShownProfile,
  type TaskModelSelection,
} from "@comma/core-client";
import {
  nativePlatformClipboard,
  openNativePlatformExternalUrlFromUserAction,
} from "../../nativePlatformActions";
import { useWorkspacePreference } from "../activeWorkspace";
import { CommaProductMark } from "../CommaProductMark";
import { ProviderMark, QuotaMeters } from "./ProviderMarks";
import { useRouterRenamed } from "../router-identity/RouterIdentityProvider";
import {
  requestedProviderReconnect,
  subscribeProviderReconnect,
  takeProviderReconnect,
} from "./providerReconnect";
import { useSubscriptionSignIn } from "./useSubscriptionSignIn";
import { tokenDanceAvailable, useTokenDanceConnect } from "./useTokenDanceConnect";
import {
  LOCAL_MODEL_RUNTIMES,
  type LocalModelRuntime,
  useLocalModelServers,
} from "./useLocalModelServers";
import { useSettingsSubpage } from "../settingsPageTrail";

type ConnectMethod = "api_key" | "subscription";

type View =
  | { kind: "pick" }
  | {
      kind: "connect";
      preset: string;
      /** Unset until the reader chooses, for a provider offering both. */
      method?: ConnectMethod;
      key: string;
      baseUrl: string;
      /** The wire protocol of an endpoint outside the catalog. */
      protocol?: ModelProtocol;
      busy: boolean;
      error?: string | undefined;
      /** The subscription this sign-in renews, instead of adding another. */
      reconnect?: { id: string; version: string };
    }
  | { kind: "tokendance" }
  | { kind: "profile"; id: string }
  | { kind: "local-model"; runtime: LocalModelRuntime }
  | {
      kind: "local-model-connect";
      runtime: LocalModelRuntime;
      address: string;
      key: string;
      /** The station already has a key for this runtime: an empty field keeps it. */
      keyed: boolean;
      editing: boolean;
      /** Set once the reader types an address, so switching runtime keeps their input. */
      addressEdited: boolean;
      busy: boolean;
      error?: string | undefined;
    }
  | {
      kind: "replace-key";
      id: string;
      key: string;
      busy: boolean;
      error?: string | undefined;
    };

/** Which page a view is, apart from what is typed into it. */
const modelsPage = (view: View) =>
  view.kind === "connect"
    ? `connect:${view.preset}`
    : view.kind === "local-model"
      ? `local-model:${view.runtime}`
      : view.kind === "local-model-connect"
        ? `local-model-connect:${view.editing ? view.runtime : "new"}`
        : view.kind === "profile" || view.kind === "replace-key"
          ? `${view.kind}:${view.id}`
          : view.kind;

const protocolLabels: Record<ModelProtocol, string> = {
  chat_completions: "OpenAI Chat Completions",
  responses: "OpenAI Responses",
  anthropic: "Anthropic Messages",
};

const localModelAgentName = (runtime: LocalModelRuntime) =>
  runtime === "codex" ? "Codex" : "Claude Code";

const localModelProtocol = (runtime: LocalModelRuntime) =>
  runtime === "codex" ? protocolLabels.responses : protocolLabels.anthropic;

const tokenDanceName = "TokenDance";
/** Plans the catalog no longer lists, which existing profiles still name. */
const retiredSourceNames: Record<string, string> = { gemini: "Gemini" };
/** The resets a plan holds, a kind each (a ChatGPT plan's reset credits, one kind). */
const resetOffers = (account: ShownProfile): QuotaResetOffer[] => {
  if (account.quota?.resets?.length) return account.quota.resets;
  const credits = account.quota?.reset_credits?.available_count ?? 0;
  return credits > 0 ? [{ kind: "credit", left: credits, usable: true }] : [];
};

/** How many resets a plan has left in all, where known. */
const resetsLeft = (account: ShownProfile): number | undefined =>
  account.quota?.resets?.length
    ? account.quota.resets.reduce((sum, offer) => sum + offer.left, 0)
    : (account.quota?.reset_credits?.available_count ?? undefined);

/** When a kind's first reset expires, in ms; one with no known expiry sorts last. */
const firstExpiry = (offer: QuotaResetOffer) =>
  Math.min(...(offer.expiries ?? []).map((time) => Date.parse(time)), Infinity);

/** The kind the reset dialog opens on: of those usable now, the one that expires first; else the first. */
const defaultResetOffer = (offers: QuotaResetOffer[]) =>
  offers
    .filter((offer) => offer.usable)
    .reduce<
      QuotaResetOffer | undefined
    >((soonest, offer) => (soonest && firstExpiry(soonest) <= firstExpiry(offer) ? soonest : offer), undefined) ??
  offers[0];

const expiryTimeFormatters = new Map<string, Intl.DateTimeFormat>();
function expiryTime(locale: string) {
  let formatter = expiryTimeFormatters.get(locale);
  if (!formatter) {
    formatter = new Intl.DateTimeFormat(locale, {
      month: "short",
      day: "numeric",
      hour: "2-digit",
      minute: "2-digit",
    });
    expiryTimeFormatters.set(locale, formatter);
  }
  return formatter;
}

/** Each time a kind's resets expire, soonest first, with how many end then where more than one does. */
const expiryTimes = (offer: QuotaResetOffer, locale: string) => {
  const counts = new Map<number, number>();
  for (const time of offer.expiries ?? []) {
    const at = Date.parse(time);
    counts.set(at, (counts.get(at) ?? 0) + 1);
  }
  return [...counts]
    .toSorted(([a], [b]) => a - b)
    .map(
      ([at, count]) => expiryTime(locale).format(at) + (count > 1 ? ` ×${count}` : "")
    );
};

/** Which form a view is, whatever its field values. */
const formKey = (view: View) =>
  `${view.kind}:${
    "preset" in view
      ? view.preset
      : "id" in view
        ? view.id
        : "runtime" in view
          ? view.kind === "local-model-connect" && !view.editing
            ? "new"
            : view.runtime
          : ""
  }`;

/**
 * Whether a pasted value is a whole callback: an address carrying `code=`, or
 * a `code#state` pair as Claude shows it.
 */
const pastedCallback = (value: string) => {
  const text = value.trim();
  return /[?&#]code=[^&#\s]+/.test(text) || /^[^\s#]{8,}#[^\s#]{8,}$/.test(text);
};

const familyKey = (model: CatalogModel) =>
  `${model.vendor}:${model.family ?? model.id}`;

// A sign-in without an email is identified by "id:<subject>"; show the
// provider instead of that raw id.
const shown = (value: string | null | undefined) =>
  value?.trim() && !value.startsWith("id:") ? value.trim() : undefined;

const titleCase = (value: string) => value.charAt(0).toUpperCase() + value.slice(1);

/**
 * How much of a quota window is left, as a bar and "62% left" in tabular figures, so the bars and figures of a
 * profile's windows line up; a window that reports none shows a dash.
 */
function QuotaBar({ percent }: { percent: number | undefined }) {
  const m = useCommaMessages();
  return (
    <span className="flex items-center gap-md" data-slot="quota-bar">
      <span
        className="h-1.5 w-11xl overflow-hidden rounded-full bg-fg-senary"
        data-slot="quota-track"
      >
        <span
          className={
            "block h-full rounded-full " +
            (percent !== undefined && percent <= 10
              ? "bg-fg-warning-secondary"
              : "bg-brand-solid")
          }
          style={{ width: `${percent ?? 0}%` }}
        />
      </span>
      <span className="min-w-[9ch] text-left text-sm tabular-nums text-secondary">
        {percent === undefined ? "—" : m.settings_providers_quota_left({ percent })}
      </span>
    </span>
  );
}

/** A labelled text field on a detail page. */
const nameField = (
  id: string,
  label: string,
  value: string,
  onChange: (value: string) => void,
  extra: {
    description?: string;
    type?: string;
    placeholder?: string;
    error?: string | undefined;
    disabled?: boolean;
  } = {}
): SettingsPanelItem => ({
  id,
  title: label,
  ...(extra.description ? { description: extra.description } : {}),
  ...(extra.error ? { errorMessage: extra.error } : {}),
  layout: "field",
  control: {
    type: "custom",
    content: (
      <InputField
        className="w-full"
        fieldSize="sm"
        aria-label={label}
        type={extra.type ?? "text"}
        autoComplete="off"
        placeholder={extra.placeholder}
        value={value}
        disabled={extra.disabled ?? false}
        onChange={(event) => onChange(event.target.value)}
      />
    ),
  },
});

/**
 * Settings → Model & API: the model the Router runs on, the model a Task runs
 * when it names none (the Worker), and the profiles (subscriptions and API
 * keys) the system may route through.
 */
export function useModelsCategory(enabled: boolean): {
  category: SettingsCategoryDefinition;
  openProfile: (id: string) => void;
} {
  const locale = useCommaLocale();
  const m = useCommaMessages();
  const call = useCall();
  const bridge = getNativeBridge();
  const isElectron = bridge.platform === "electron";
  // A renamed Router's name shows in this window's chats at once.
  const routerRenamed = useRouterRenamed();
  const prefer = useWorkspacePreference();
  // The core reads the page while it shows; what it read for the workspace
  // stays across a tab switch, so the page does not collapse and grow back.
  const { value: shownPage } = useTopic(
    enabled && prefer !== undefined ? { topic: "models", prefer } : null
  );
  const [checking, setChecking] = useState<ReadonlySet<string>>(new Set());
  const [checkingLocalModel, setCheckingLocalModel] = useState<
    ReadonlySet<LocalModelRuntime>
  >(new Set());
  const [actionError, setActionError] = useState<string>();
  const [agentErrors, setAgentErrors] = useState<Record<string, string>>({});
  const [taskModelError, setTaskModelError] = useState<string>();
  const [view, setView] = useState<View>();
  /** A profile page's model list, opened from its summary row; shut again for each page. */
  const [modelsOpen, setModelsOpen] = useState(false);
  const [removing, setRemoving] = useState<{ id: string; busy: boolean }>();
  const [removingLocalModel, setRemovingLocalModel] = useState<{
    runtime: LocalModelRuntime;
    busy: boolean;
  }>();
  /** A name being edited in the rename dialog: an Agent's or a profile's. */
  const [rename, setRename] = useState<{
    kind: "agent" | "profile";
    id: string;
    name: string;
    busy: boolean;
    error?: string | undefined;
  }>();
  const [resetting, setResetting] = useState<{
    id: string;
    busy: boolean;
    /** The kind of reset picked (an account with more than one kind). */
    kind?: QuotaResetKind | undefined;
    outcome?: string;
    /** The provider answered; nothing is left to retry. */
    settled?: boolean;
  }>();
  // Answers that arrive after the workspace changed are not shown.
  const generation = useRef(0);
  /** Whether there was no profile yet when the sign-in now under way started. */
  const firstProfile = useRef(false);

  const message = useCallback(
    (reason: unknown) => {
      const code =
        (reason as { code?: unknown } | null)?.code ??
        (reason instanceof Error ? reason.message : "");
      if (code === "conflict") return m.settings_providers_conflict();
      if (code === "authorization_port_in_use")
        return m.settings_providers_port_in_use();
      if (code === "authorization_expired")
        return m.settings_providers_signin_expired();
      if (code === "model_not_served") return m.settings_providers_no_profile();
      if (code === "pay_per_use_required")
        return m.settings_providers_allow_paid_required();
      return m.settings_providers_error();
    },
    [m]
  );

  // Another workspace: its own page.
  const shownPrefer = useRef(prefer);
  useEffect(() => {
    if (shownPrefer.current === prefer) return;
    shownPrefer.current = prefer;
    generation.current += 1;
    setTaskModelError(undefined);
    setView(undefined);
    setRemovingLocalModel(undefined);
    setCheckingLocalModel(new Set());
    setRename(undefined);
    setResetting(undefined);
    setActionError(undefined);
  }, [prefer]);

  // Entering the page reads it again: the menu-bar item can hold this topic,
  // which then does not start (and read) as the page opens.
  const [reread, setReread] = useState(false);
  useEffect(() => {
    if (!enabled) return;
    let here = true;
    void call("models.refresh", {})
      .catch(() => null)
      .finally(() => {
        if (here) setReread(true);
      });
    return () => {
      here = false;
      setReread(false);
    };
  }, [call, enabled]);

  const workspace = shownPage?.workspace ?? undefined;
  const localModels = useLocalModelServers(
    enabled && isElectron ? workspace : undefined
  );
  const activeLocalModels = isElectron
    ? LOCAL_MODEL_RUNTIMES.filter(
        (runtime) => localModels.accounts?.[runtime]?.source === "endpoint"
      )
    : [];
  const catalog = shownPage?.catalog ?? undefined;
  const profiles = useMemo(() => shownPage?.profiles ?? [], [shownPage]);
  const agents = shownPage?.agents ?? undefined;
  const presets = shownPage?.presets ?? [];
  const anyProfile = profiles.length > 0 || activeLocalModels.length > 0;
  const error =
    actionError ?? (shownPage?.error ? m.settings_providers_error() : undefined);
  // Models a Custom endpoint lists that the catalog does not know form one group.
  const models = useMemo(
    () =>
      (shownPage?.models ?? []).map((model) =>
        model.custom ? { ...model, family: m.settings_providers_custom() } : model
      ),
    [shownPage, m]
  );
  const modelById = useMemo(
    () => new Map(models.map((model) => [model.id, model])),
    [models]
  );
  const profileById = useMemo(
    () => new Map(profiles.map((account) => [account.id, account])),
    [profiles]
  );

  /** Runs a change; a failure shows on the page, a success clears it. */
  const write = (operation: () => Promise<unknown>) => {
    const current = generation.current;
    return operation().then(
      () => {
        if (current === generation.current) setActionError(undefined);
      },
      (reason: unknown) => {
        if (current === generation.current) setActionError(message(reason));
      }
    );
  };

  // A subscription is named for its account; the reader may rename it later.
  const signIn = useSubscriptionSignIn(workspace, () => {
    setActionError(undefined);
    const connect = view?.kind === "connect" ? view : undefined;
    if (!connect?.reconnect && firstProfile.current) confirmFirstProfile();
    setView(undefined);
  });

  /** Says once that nothing else is needed: Agents pick profiles themselves. */
  const confirmFirstProfile = () => toast.success(m.settings_providers_first_added());

  // The core saved the key as a profile and read the profiles again.
  const tokenDance = useTokenDanceConnect(workspace, tokenDanceName, () => {
    setActionError(undefined);
    if (firstProfile.current) confirmFirstProfile();
    setView(undefined);
  });

  /** Starts a plan's sign-in; `reconnect` renews that profile. */
  const beginSignIn = (
    entry: ProviderPreset,
    reconnect?: { account_id: string; version: string }
  ) => {
    setActionError(undefined);
    firstProfile.current = profiles.length === 0;
    signIn.begin(entry.subscriptionSource!, {
      device: !!entry.deviceSignIn,
      ...(reconnect ? { reconnect } : {}),
    });
  };

  const presetById = (id: string | null | undefined) =>
    presets.find((entry) => entry.id === id);
  const presetName = (entry: ProviderPreset | undefined, fallback = "") => {
    if (!entry) return fallback;
    if (entry.id === "custom") return m.settings_providers_custom();
    if (entry.name) return entry.name;
    const source = entry.keySource ?? entry.subscriptionSource ?? "";
    return catalog?.sources[source]?.name ?? entry.name ?? source;
  };
  const sourceName = (source: string) =>
    catalog?.sources[source]?.name ?? retiredSourceNames[source] ?? source;
  const providerName = (account: ShownProfile) => {
    if (account.tokenDance) return tokenDanceName;
    const entry = presetById(account.preset);
    return entry ? presetName(entry) : sourceName(account.source);
  };
  const profileName = (account: ShownProfile) =>
    shown(account.name) || shown(account.email) || providerName(account);
  const profileSummary = (account: ShownProfile) => {
    if (account.subscription) {
      const plan = account.quota?.plan_type?.trim();
      return m.settings_providers_row_sub({
        provider: providerName(account),
        plan: [sourceName(account.source), plan ? titleCase(plan) : ""]
          .filter(Boolean)
          .join(" "),
      });
    }
    return m.settings_providers_row_key({
      provider: providerName(account),
      hint: account.key_hint?.trim() || "—",
    });
  };
  const profileStatus = (account: ShownProfile) => {
    if (account.disabled)
      return { label: m.settings_providers_off(), color: "gray" as const };
    if (checking.has(account.id) || account.status === "checking")
      return {
        label: m.settings_providers_checking(),
        color: "gray" as const,
        loading: true,
      };
    if (account.status === "active" || account.status === "connected")
      return { label: m.settings_providers_connected(), color: "success" as const };
    return { label: m.settings_providers_failed(), color: "error" as const };
  };
  /**
   * Settles a form's save: `next` replaces the form only while the reader is
   * still on it, so a late answer does not reopen a form they left.
   */
  const settleForm = (form: View, next: View | undefined) =>
    setView((open) => (open && formKey(open) === formKey(form) ? next : open));

  const close = () => {
    signIn.reset();
    tokenDance.reset();
    setModelsOpen(false);
    setView(undefined);
  };

  const setProfileOn = (account: ShownProfile, on: boolean) => {
    if (!workspace) return;
    void write(() =>
      call("models.updateProfile", {
        workspace,
        profile: account.id,
        disabled: !on,
      })
    );
  };
  // A ChatGPT plan going on with its credits once its quota runs out.
  const setUseCredits = (account: ShownProfile, on: boolean) => {
    if (!workspace) return;
    void write(() =>
      call("models.updateProfile", { workspace, profile: account.id, use_credits: on })
    );
  };
  /** Turns models on or off for a profile: shown at once, saved in order by the core. */
  const offerModels = (account: ShownProfile, ids: string[], on: boolean) => {
    if (!workspace) return;
    void write(() =>
      call("models.offer", { workspace, profile: account.id, models: ids, on })
    );
  };

  const refreshProfile = (account: ShownProfile) => {
    if (!workspace || checking.has(account.id)) return;
    setChecking((previous) => new Set(previous).add(account.id));
    void write(() =>
      call("models.refreshQuota", { workspace, profile: account.id })
    ).finally(() =>
      setChecking((previous) => {
        const next = new Set(previous);
        next.delete(account.id);
        return next;
      })
    );
  };

  const removeProfile = (account: ShownProfile) => {
    if (!workspace) return;
    setRemoving({ id: account.id, busy: true });
    void write(async () => {
      await call("models.deleteProfile", { workspace, profile: account.id });
      setView((open) =>
        open && "id" in open && open.id === account.id ? undefined : open
      );
    }).finally(() => setRemoving(undefined));
  };

  const reauthorize = (account: ShownProfile, begin = true): boolean => {
    const entry = presetById(account.preset);
    if (!entry?.subscriptionSource) return false;
    signIn.reset();
    setView({
      kind: "connect",
      preset: entry.id,
      method: "subscription",
      key: "",
      baseUrl: "",
      busy: false,
      reconnect: { id: account.id, version: account.version },
    });
    // Renewing has nothing to fill in either: sign in at once.
    if (begin) beginSignIn(entry, { account_id: account.id, version: account.version });
    return true;
  };

  // A plan that names its kinds lists each, even one; reset credits alone pick nothing.
  const openReset = (account: ShownProfile) => {
    setResetting({
      id: account.id,
      busy: false,
      kind: account.quota?.resets?.length
        ? defaultResetOffer(account.quota.resets)?.kind
        : undefined,
    });
  };

  const resetOfferLabel = (offer: QuotaResetOffer) => {
    const model = offer.model?.trim() || "Fable";
    switch (offer.kind) {
      case "session":
        return [
          m.settings_providers_reset_kind_session(),
          m.settings_providers_reset_kind_session_hint(),
        ];
      case "weekly":
        return [
          m.settings_providers_reset_kind_weekly(),
          m.settings_providers_reset_kind_weekly_hint(),
        ];
      case "full":
        return [
          m.settings_providers_reset_kind_full(),
          m.settings_providers_reset_kind_full_hint(),
        ];
      case "model":
        return [
          m.settings_providers_reset_kind_model({ model }),
          m.settings_providers_reset_kind_model_hint({ model }),
        ];
      default:
        return [m.settings_providers_reset_kind_credit(), ""];
    }
  };

  const resetOfferDetail = (offer: QuotaResetOffer) => {
    const [, hint] = resetOfferLabel(offer);
    const times = expiryTimes(offer, locale);
    return [
      hint,
      [
        m.settings_providers_reset_left({ count: offer.left }),
        times.length
          ? m.settings_providers_reset_expiries({
              times: times.join(m.settings_providers_reset_expiries_separator()),
            })
          : "",
        offer.usable ? "" : m.settings_providers_reset_at_limit(),
      ]
        .filter(Boolean)
        .join(" · "),
    ]
      .filter(Boolean)
      .join(" ");
  };

  const resetQuota = (account: ShownProfile, kind: QuotaResetKind | undefined) => {
    if (!workspace || resetting?.busy) return;
    const current = generation.current;
    setResetting({ id: account.id, busy: true, kind });
    call("models.resetQuota", {
      workspace,
      profile: account.id,
      ...(kind ? { kind } : {}),
    }).then(
      (result) => {
        if (current !== generation.current) return;
        const outcomes = {
          reset: m.settings_providers_reset_done(),
          already_redeemed: m.settings_providers_reset_redeemed(),
          nothing_to_reset: m.settings_providers_reset_unneeded(),
          no_credit: m.settings_providers_reset_no_credit(),
          unavailable: m.settings_providers_reset_unavailable(),
        };
        setResetting({
          id: account.id,
          busy: false,
          kind,
          settled: true,
          outcome:
            outcomes[result.outcome] +
            (result.quota_refreshed ? "" : ` ${m.settings_providers_reset_stale()}`),
        });
      },
      (reason: unknown) => {
        if (current !== generation.current) return;
        const { code, status = 0 } = (reason ?? {}) as {
          code?: string;
          status?: number;
        };
        // The profile changed or another reset holds it: the core shows the
        // current state, then the reader may try again with it.
        if (status === 409) {
          setResetting({
            id: account.id,
            busy: false,
            kind,
            outcome:
              code === "reset_in_progress"
                ? m.settings_providers_reset_in_progress()
                : m.settings_providers_conflict(),
          });
          return;
        }
        // Refused outright, for example a sign-in that has expired: nothing ran.
        if (status >= 400 && status < 500) {
          setResetting({
            id: account.id,
            busy: false,
            kind,
            settled: true,
            outcome: m.settings_providers_reset_refused(),
          });
          return;
        }
        // No answer: the reset may have run, so a retry reuses the request.
        setResetting({
          id: account.id,
          busy: false,
          kind,
          outcome: m.settings_providers_reset_pending(),
        });
      }
    );
  };

  const loadMoreProfiles = () => {
    if (!workspace) return;
    void write(() => call("models.moreProfiles", { workspace }));
  };

  /** Whether a plan's sign-in lapsed: it serves nothing, on or off, until it is renewed. */
  const expiredSignIn = (account: ShownProfile) =>
    account.subscription &&
    !["active", "connected"].includes(account.status) &&
    account.status !== "checking" &&
    !checking.has(account.id);
  const fixLabel = (account: ShownProfile) =>
    account.subscription
      ? m.settings_providers_reauth()
      : m.settings_providers_replace_key();
  const fixProfile = (account: ShownProfile) =>
    account.subscription
      ? reauthorize(account)
      : setView({ kind: "replace-key", id: account.id, key: "", busy: false });
  /**
   * What needs the person on a profile, if anything: a plan only a Station serves, a lapsed sign-in, a key the
   * provider refused, a quota used up.
   * `fix` is the one action that answers it.
   */
  const profileProblem = (
    account: ShownProfile
  ): { title: string; description: string; fix?: boolean } | undefined => {
    // The cloud stopped serving Gemini plans: an existing one stays to view or remove, and is added on a Station.
    if (account.subscription && account.source === "gemini")
      return {
        title: m.settings_providers_problem_station_only(),
        description: m.settings_providers_problem_station_only_hint(),
      };
    if (account.disabled) return undefined;
    if (expiredSignIn(account))
      return {
        title: m.settings_providers_problem_expired(),
        description: m.settings_providers_problem_expired_hint(),
        fix: true,
      };
    const settled =
      account.status !== "checking" &&
      !checking.has(account.id) &&
      !["active", "connected"].includes(account.status);
    if (!account.subscription && settled)
      return {
        title: m.settings_providers_problem_key(),
        description: m.settings_providers_problem_key_hint(),
        fix: true,
      };
    if (account.subscription && account.meters.some((meter) => meter.percent <= 0))
      return {
        title: m.settings_providers_problem_quota(),
        description: m.settings_providers_problem_quota_hint(),
      };
    return undefined;
  };
  /** A quota window as people know it: 5-hour or Weekly, and the model a one-model window is of. */
  const windowLabel = (window: {
    period: string;
    model?: string | null | undefined;
  }) => {
    const period = window.period.trim().toLowerCase();
    const base = ["5h", "five_hour", "short", "primary", "session"].includes(period)
      ? m.settings_providers_window_5h()
      : ["week", "weekly", "7d", "seven_day", "secondary"].includes(period)
        ? m.settings_providers_quota_week()
        : titleCase(window.period.trim());
    const model = window.model?.trim();
    return model ? `${titleCase(model)} · ${base}` : base;
  };
  /**
   * What a profile is, in a line: its provider and plan, or that it is an API key. The list says only that;
   * the profile's own page adds the key's last characters, for the reader telling two keys apart.
   */
  const profileLine = (account: ShownProfile, keyHint = false) =>
    [
      account.subscription
        ? m.settings_providers_row_plan({
            provider: providerName(account),
            plan: account.quota?.plan_type?.trim()
              ? titleCase(account.quota.plan_type.trim())
              : sourceName(account.source),
          })
        : keyHint
          ? m.settings_providers_row_key({
              provider: providerName(account),
              hint: account.key_hint?.trim() || "—",
            })
          : m.settings_providers_row_key_short({ provider: providerName(account) }),
    ]
      .filter(Boolean)
      .join(" · ");

  /**
   * A compact row: its mark, its name and plan, its quota left, and what needs the person. Turning it on or off,
   * its models and every other action are on its page.
   */
  const profileRow = (account: ShownProfile): SettingsPanelItem => {
    const name = profileName(account);
    const entry = presetById(account.preset);
    const problem = profileProblem(account);
    const busy = checking.has(account.id) || account.status === "checking";
    const meters =
      account.subscription && !account.disabled && !expiredSignIn(account)
        ? account.meters
        : [];
    return {
      id: `models.profile.${account.id}`,
      title: name,
      onPressTitleLabel: m.settings_providers_open_named({ name }),
      icon: (
        <ProviderMark
          brand={account.tokenDance ? "tokendance" : (entry?.brand ?? account.source)}
          name={providerName(account)}
          tile
        />
      ),
      description: profileLine(account),
      // What needs the person, or that it is being checked or turned off; a working profile says nothing.
      ...(problem
        ? { status: { label: problem.title, color: "warning" as const } }
        : busy || account.disabled
          ? { status: profileStatus(account) }
          : {}),
      ...(meters.length ? { controlLeading: <QuotaMeters meters={meters} /> } : {}),
      onOpen: () => {
        setModelsOpen(false);
        setView({ kind: "profile", id: account.id });
      },
    };
  };

  const localModelTitle = (runtime: LocalModelRuntime) =>
    m.settings_providers_local_model_named({ agent: localModelAgentName(runtime) });

  const localModelProblem = (
    runtime: LocalModelRuntime
  ): { title: string; description: string } | undefined => {
    const endpoint = localModels.accounts?.[runtime]?.endpoint ?? null;
    if (!endpoint)
      return {
        title: m.settings_providers_local_model_missing(),
        description: m.settings_providers_local_model_missing_hint(),
      };
    if (endpoint.state === "unknown")
      return {
        title: m.settings_providers_local_model_unverified(),
        description: m.settings_providers_local_model_unverified_hint({
          address: endpoint.address,
        }),
      };
    if (endpoint.state !== "ok") {
      const detail = endpoint.detail?.trim();
      return {
        title: m.settings_providers_local_model_unreachable(),
        description: detail
          ? m.settings_providers_local_model_failed_detail({
              address: endpoint.address,
              detail,
            })
          : m.settings_providers_local_model_failed({
              address: endpoint.address,
            }),
      };
    }
    if (endpoint.models.length === 0)
      return {
        title: m.settings_providers_local_model_no_models(),
        description: m.settings_providers_local_model_no_models_hint({
          address: endpoint.address,
        }),
      };
    return undefined;
  };

  const openLocalModelForm = (runtime: LocalModelRuntime, editing: boolean) => {
    const saved = localModels.accounts?.[runtime]?.endpoint ?? null;
    setView({
      kind: "local-model-connect",
      runtime,
      address: saved?.address ?? "",
      key: "",
      keyed: saved?.keyed ?? false,
      editing,
      addressEdited: false,
      busy: false,
    });
  };

  const checkLocalModel = (runtime: LocalModelRuntime) => {
    const endpoint = localModels.accounts?.[runtime]?.endpoint;
    if (!endpoint?.address || checkingLocalModel.has(runtime) || localModels.pending)
      return;
    const requested = generation.current;
    setCheckingLocalModel((previous) => new Set(previous).add(runtime));
    void localModels
      .setEndpoint(runtime, endpoint.address, "")
      .then((updated) => {
        if (requested !== generation.current) return;
        if (updated) {
          setActionError(undefined);
          void call("devices.refresh", {}).catch(() => null);
        } else {
          setActionError(m.settings_providers_local_model_save_failed());
        }
      })
      .finally(() => {
        setCheckingLocalModel((previous) => {
          const next = new Set(previous);
          next.delete(runtime);
          return next;
        });
      });
  };

  const removeLocalModel = (runtime: LocalModelRuntime) => {
    const requested = generation.current;
    setRemovingLocalModel({ runtime, busy: true });
    void localModels
      .disable(runtime)
      .then((ok) => {
        if (requested !== generation.current) return;
        if (ok) {
          setActionError(undefined);
          void call("devices.refresh", {}).catch(() => null);
          setView((open) =>
            open?.kind === "local-model" && open.runtime === runtime ? undefined : open
          );
        } else {
          setActionError(m.settings_providers_local_model_save_failed());
        }
      })
      .finally(() => {
        if (requested === generation.current) setRemovingLocalModel(undefined);
      });
  };

  const localModelRow = (runtime: LocalModelRuntime): SettingsPanelItem => {
    const title = localModelTitle(runtime);
    const endpoint = localModels.accounts?.[runtime]?.endpoint ?? null;
    const problem = localModelProblem(runtime);
    const busy = checkingLocalModel.has(runtime);
    const description =
      endpoint?.state === "ok" && endpoint.models.length > 0
        ? m.settings_providers_local_model_row({
            address: endpoint.address,
            count: endpoint.models.length,
          })
        : endpoint?.address
          ? m.settings_providers_local_model_row_address({ address: endpoint.address })
          : m.settings_providers_local_model_missing();
    return {
      id: `models.local-model.${runtime}`,
      title,
      onPressTitleLabel: m.settings_providers_open_named({ name: title }),
      icon: <ProviderMark brand="local-model" name={title} tile />,
      description,
      ...(busy
        ? {
            status: {
              label: m.settings_providers_checking(),
              color: "gray" as const,
              loading: true,
            },
          }
        : problem
          ? { status: { label: problem.title, color: "warning" as const } }
          : {}),
      onOpen: () => {
        setModelsOpen(false);
        setView({ kind: "local-model", runtime });
      },
    };
  };

  // ---- Agents ----

  // The core shows a choice at once and saves one Agent's choices in order; a
  // failed save reads the Agents again, so the page shows what holds.
  const selectAgentModel = (agent: SettingsAgent, selection: AgentSelection) => {
    if (!workspace) return;
    const current = generation.current;
    setAgentErrors(({ [agent.agent_id]: _cleared, ...rest }) => rest);
    call("models.setAgentModel", {
      workspace,
      agent: agent.agent_id,
      selection,
    }).catch((reason: unknown) => {
      if (current !== generation.current) return;
      setAgentErrors((previous) => ({
        ...previous,
        [agent.agent_id]: message(reason),
      }));
    });
  };

  /** The usable profiles that serve a model, in the page's order. */
  const servingOf = (model: ShownModel) =>
    model.serving.flatMap((id) => {
      const account = profileById.get(id);
      return account ? [account] : [];
    });

  /**
   * Catalog models some enabled profile serves, as the picker lists them:
   * families in catalog order, the newest model of each first.
   */
  const pickerModels = (chosen: string | undefined): ModelPickerModel[] => {
    const served = models.filter(
      (model) =>
        model.id === chosen || (model.serving.length > 0 && model.listed !== false)
    );
    const families = [...new Set(served.map((model) => familyKey(model)))];
    return families.flatMap((key) =>
      served
        .filter((model) => familyKey(model) === key)
        .toReversed()
        .map((model) => ({
          id: model.id,
          name: model.name,
          ...(model.family ? { family: model.family } : {}),
          icon: <ModelVendorIcon vendor={model.vendor} />,
          efforts: model.efforts,
        }))
    );
  };

  /**
   * Profiles that can serve a model, with what is left of their quota. A
   * profile the agent keeps to stays listed when it is off or gone, so the
   * picker says so instead of reading as automatic.
   */
  const pickerAccounts = (
    modelId: string,
    pinned?: string | null
  ): ModelPickerAccount[] => {
    const model = modelById.get(modelId);
    if (!model) return [];
    const serving = servingOf(model);
    const lost =
      pinned && !serving.some((account) => account.id === pinned)
        ? [
            {
              id: pinned,
              name: (() => {
                const account = profileById.get(pinned);
                return account
                  ? profileName(account)
                  : m.settings_providers_pinned_removed();
              })(),
              note: m.settings_providers_pinned_unavailable_short(),
              tone: "warning" as const,
            },
          ]
        : [];
    return [
      ...lost,
      ...serving.map((account) => {
        const meters = account.subscription ? account.meters : [];
        const low = meters.some((meter) => meter.percent <= 10);
        return {
          id: account.id,
          name: profileName(account),
          icon: (
            <ProviderMark
              brand={presetById(account.preset)?.brand ?? account.source}
              name={providerName(account)}
            />
          ),
          note: meters.length
            ? meters
                .map(
                  (meter) =>
                    `${meter.window === "5h" ? m.settings_providers_quota_5h() : meter.window === "model" && meter.model ? meter.model : m.settings_providers_quota_week()} ${meter.percent}%`
                )
                .join(" · ")
            : profileSummary(account),
          tone: low ? ("warning" as const) : ("default" as const),
        };
      }),
    ];
  };

  /** Whether only API keys serve the model: then it runs only with pay-per-use. */
  const paidOnly = (id: string) => {
    const model = modelById.get(id);
    const serving = model ? servingOf(model) : [];
    return serving.length > 0 && !serving.some((account) => account.subscription);
  };

  /** Why this agent's choice cannot run, if it cannot. */
  const runWarning = (
    model: ShownModel | undefined,
    paid: boolean,
    pinned: string | null | undefined
  ) => {
    const serving = model ? servingOf(model) : [];
    if (pinned)
      return serving.some((account) => account.id === pinned)
        ? undefined
        : m.settings_providers_pinned_unavailable();
    if (!serving.length) return m.settings_providers_no_profile();
    if (paid || serving.some((account) => account.subscription)) return undefined;
    // Only API keys serve it: name them, so the member sees that pay-per-use
    // means their own key, not Comma's billing.
    return m.settings_providers_allow_paid_none({
      names: serving.map((account) => profileName(account)).join(", "),
    });
  };

  const pickerLabels = {
    models: m.settings_providers_picker_models(),
    search: m.settings_providers_picker_search(),
    noMatch: m.settings_providers_picker_no_match(),
    effort: m.settings_providers_picker_effort(),
    defaultEffort: m.settings_providers_picker_default_effort(),
    account: m.settings_providers_picker_account(),
    auto: m.settings_providers_picker_auto(),
    autoNote: m.settings_providers_picker_auto_note(),
    allowPaid: m.settings_providers_allow_paid(),
    allowPaidHint: m.settings_providers_allow_paid_on(),
    allowPaidAuto: m.settings_providers_allow_paid_auto(),
  };

  /**
   * The model picker for a choice, and why that choice cannot run if it
   * cannot. A choice outside the catalog reads as Comma's own.
   */
  const choice = (
    label: string,
    selection: AgentSelection,
    onChange: (next: TaskModelSelection) => void
  ) => {
    const model =
      selection.kind === "catalog" ? modelById.get(selection.model) : undefined;
    const value: ModelPickerValue =
      selection.kind === "catalog"
        ? {
            model: selection.model,
            effort: selection.reasoning_effort,
            profile: selection.profile_id ?? null,
            allowPaid: selection.allow_paid,
          }
        : { model: null, effort: null, profile: null, allowPaid: false };
    const warning =
      selection.kind === "catalog"
        ? runWarning(model, selection.allow_paid, selection.profile_id)
        : undefined;
    return {
      controlLeading: (
        <ModelPicker
          label={label}
          value={value}
          builtin={{
            label: m.settings_providers_builtin(),
            icon: <CommaProductMark className="size-4 shrink-0" />,
          }}
          models={pickerModels(
            selection.kind === "catalog" ? selection.model : undefined
          )}
          accountsFor={(id) =>
            pickerAccounts(
              id,
              selection.kind === "catalog" && id === selection.model
                ? selection.profile_id
                : null
            )
          }
          labels={pickerLabels}
          paidOnly={paidOnly}
          disabled={!workspace || !catalog}
          action={{
            label: m.settings_providers_add_profile(),
            onPress: () => setView({ kind: "pick" }),
          }}
          onChange={(next) =>
            onChange(
              next.model === null
                ? { kind: "builtin" }
                : {
                    kind: "catalog",
                    model: next.model,
                    reasoning_effort: next.effort,
                    allow_paid: next.allowPaid,
                    profile_id: next.profile,
                  }
            )
          }
        />
      ),
      content: warning ? (
        <p role="alert" className="text-pretty text-xs text-warning-primary">
          {warning}
        </p>
      ) : null,
    };
  };

  // The same for the model a Task runs when it names none: the Worker beside the Router.
  const selectTaskModel = (selection: TaskModelSelection) => {
    if (!workspace) return;
    const current = generation.current;
    setTaskModelError(undefined);
    call("models.setTaskModel", { workspace, selection }).catch((reason: unknown) => {
      if (current === generation.current) setTaskModelError(message(reason));
    });
  };

  const routerRow = (agent: SettingsAgent): SettingsPanelItem => {
    const errorMessage = agentErrors[agent.agent_id];
    const picked = choice(
      agent.name,
      agent.selection ?? { kind: "builtin" },
      (selection) => selectAgentModel(agent, selection)
    );
    // Its role in a line; "Router ·" only where it has a name of its own, so "Router" is not said twice.
    const named = agent.name.trim().toLowerCase() !== "router";
    return {
      id: `models.agent.${agent.agent_id}`,
      title: agent.name,
      description: named
        ? m.settings_providers_router_role()
        : m.settings_providers_router_role_plain(),
      ...(errorMessage ? { errorMessage } : {}),
      content: picked.content,
      controlLeading: picked.controlLeading,
      // Its rename is the row's own overflow action, before the picker, so the Router's and the
      // Worker's pickers end on one edge.
      overflow: {
        type: "menu",
        label: m.settings_providers_actions({ name: agent.name }),
        icon: <MoreHorizontalIcon className="size-4" />,
        items: [
          {
            id: "rename",
            label: m.settings_providers_rename(),
            onPress: () =>
              setRename({
                kind: "agent",
                id: agent.agent_id,
                name: agent.name,
                busy: false,
              }),
          },
        ],
      },
    };
  };

  const agentItems: SettingsPanelItem[] = agents
    ? [
        routerRow(agents.agents.router),
        {
          id: "models.task-model",
          title: m.settings_providers_worker(),
          description: m.settings_providers_worker_role(),
          ...(taskModelError ? { errorMessage: taskModelError } : {}),
          ...choice(
            m.settings_providers_worker(),
            agents.task_model.selection,
            selectTaskModel
          ),
        },
      ]
    : [
        {
          id: "models.agents.loading",
          title: m.settings_providers_agents(),
          descriptionLoading: !error,
        },
      ];

  const removingProfile =
    removing && profiles.find((entry) => entry.id === removing.id);
  const resettingProfile =
    resetting && profiles.find((entry) => entry.id === resetting.id);
  const resetPickId = `models-reset-kind-${resetting?.id ?? ""}`;
  const resetSettled = !!resetting?.settled;
  const renamingAgent =
    rename?.kind === "agent" && agents?.agents.router.agent_id === rename.id
      ? agents.agents.router
      : undefined;
  const renamingProfile =
    rename?.kind === "profile"
      ? profiles.find((entry) => entry.id === rename.id)
      : undefined;
  const nameBefore =
    renamingAgent?.name ?? (renamingProfile && profileName(renamingProfile));
  const renamedTo = rename?.name.trim() ?? "";
  const canRename =
    nameBefore !== undefined &&
    !!renamedTo &&
    renamedTo !== nameBefore &&
    !rename?.busy;
  const saveRename = () => {
    if (!rename || !workspace || !canRename) return;
    const form = rename;
    const requested = generation.current;
    setRename({ ...form, busy: true, error: undefined });
    const saved = renamingAgent
      ? call("models.renameAgent", {
          workspace,
          agent: renamingAgent.agent_id,
          name: renamedTo,
        }).then(() => {
          if (requested !== generation.current) return;
          routerRenamed(renamedTo, workspace);
        })
      : call("models.updateProfile", { workspace, profile: form.id, name: renamedTo });
    void saved
      .then(() => {
        if (requested === generation.current) setRename(undefined);
      })
      .catch((reason: unknown) => {
        if (requested === generation.current)
          setRename((open) =>
            open?.kind === form.kind && open.id === form.id
              ? { ...open, busy: false, error: message(reason) }
              : open
          );
      });
  };

  const category: SettingsCategoryDefinition = {
    id: "models",
    icon: "models-api-keys",
    label: m.settings_models_title(),
    description: m.settings_models_description(),
    keywords: [
      "BYOK",
      "API Key",
      "Codex",
      "Claude",
      "OAuth",
      "Provider",
      "Profile",
      "Local model",
      "本地模型",
      "Ollama",
      "LM Studio",
    ],
    // What runs comes first: the Agents run Comma built-in unless set
    // otherwise, and a profile only spends its allowance when a Task runs
    // one of its models.
    sections: [
      {
        id: "models.agents",
        title: m.settings_providers_agents(),
        items: agentItems,
      },
      {
        id: "models.profiles",
        title: m.settings_providers_profiles(),
        // Adding one is the list's action, over it as Devices' Add device is; the card holds only profiles.
        // With none yet, the card itself says what one is for and offers it.
        ...(anyProfile
          ? {
              titleAction: (
                <SettingsAddButton
                  label={m.settings_providers_add_profile()}
                  disabled={!workspace || !catalog}
                  onPress={() => setView({ kind: "pick" })}
                />
              ),
            }
          : {}),
        items: [
          ...(anyProfile
            ? error
              ? [
                  {
                    id: "models.profiles.error",
                    title: m.settings_providers_profiles(),
                    errorMessage: error,
                  },
                ]
              : []
            : [
                {
                  id: "models.profiles.add",
                  title: shownPage?.profiles
                    ? m.settings_providers_empty_title()
                    : m.settings_providers_profiles(),
                  description: m.settings_providers_empty_hint(),
                  descriptionLoading: !shownPage?.profiles && !error,
                  ...(error ? { errorMessage: error } : {}),
                  control: {
                    type: "button" as const,
                    label: m.settings_providers_add_profile(),
                    disabled: !workspace || !catalog,
                    onPress: () => setView({ kind: "pick" }),
                  },
                },
              ]),
          ...profiles.map(profileRow),
          ...(shownPage?.moreProfiles
            ? [
                {
                  id: "models.profiles.more",
                  title: m.settings_providers_more_profiles(),
                  control: {
                    type: "button" as const,
                    label: m.settings_providers_more_profiles(),
                    onPress: loadMoreProfiles,
                  },
                },
              ]
            : []),
          ...activeLocalModels.map(localModelRow),
        ],
      },
    ],
    ...(removingLocalModel
      ? {
          overlay: (
            <Dialog
              isOpen
              isDismissable={!removingLocalModel.busy}
              onOpenChange={(open) => {
                if (!open && !removingLocalModel.busy) setRemovingLocalModel(undefined);
              }}
              title={m.settings_providers_remove_title({
                name: localModelTitle(removingLocalModel.runtime),
              })}
              description={m.settings_providers_local_model_remove_hint()}
              actions={[
                {
                  label: m.settings_providers_cancel(),
                  hierarchy: "secondary-gray",
                  disabled: removingLocalModel.busy,
                  onPress: () => setRemovingLocalModel(undefined),
                },
                {
                  label: m.settings_providers_remove(),
                  hierarchy: "destructive",
                  disabled: removingLocalModel.busy,
                  onPress: () => removeLocalModel(removingLocalModel.runtime),
                },
              ]}
            />
          ),
        }
      : removingProfile
        ? {
            overlay: (
              <Dialog
                isOpen
                isDismissable={!removing.busy}
                onOpenChange={(open) => {
                  if (!open && !removing.busy) setRemoving(undefined);
                }}
                title={m.settings_providers_remove_title({
                  name: profileName(removingProfile),
                })}
                description={m.settings_providers_remove_hint()}
                actions={[
                  {
                    label: m.settings_providers_cancel(),
                    hierarchy: "secondary-gray",
                    disabled: removing.busy,
                    onPress: () => setRemoving(undefined),
                  },
                  {
                    label: m.settings_providers_remove(),
                    hierarchy: "destructive",
                    disabled: removing.busy,
                    onPress: () => removeProfile(removingProfile),
                  },
                ]}
              />
            ),
          }
        : resettingProfile
          ? {
              overlay: (
                <Dialog
                  isOpen
                  isDismissable={!resetting.busy}
                  onOpenChange={(open) => {
                    if (!open && !resetting.busy) setResetting(undefined);
                  }}
                  title={m.settings_providers_reset_title({
                    name: profileName(resettingProfile),
                  })}
                  description={m.settings_providers_reset_hint()}
                  actions={[
                    {
                      label: resetSettled
                        ? m.settings_providers_close()
                        : m.settings_providers_cancel(),
                      hierarchy: resetSettled ? "primary" : "secondary-gray",
                      disabled: resetting.busy,
                      onPress: () => setResetting(undefined),
                    },
                    ...(resetSettled
                      ? []
                      : [
                          {
                            label: resetting.busy
                              ? m.settings_providers_resetting()
                              : m.settings_providers_reset_confirm(),
                            disabled: resetting.busy,
                            onPress: () => resetQuota(resettingProfile, resetting.kind),
                          },
                        ]),
                  ]}
                >
                  {resetting.kind && resetOffers(resettingProfile).length ? (
                    <>
                      <span id={resetPickId} className="text-sm text-secondary">
                        {m.settings_providers_reset_pick()}
                      </span>
                      <ChoiceList
                        name={resetPickId}
                        labelledBy={resetPickId}
                        disabled={resetting.busy || resetSettled}
                        options={resetOffers(resettingProfile).map((offer) => ({
                          id: offer.kind,
                          label: resetOfferLabel(offer)[0],
                          description: resetOfferDetail(offer),
                        }))}
                        value={[resetting.kind]}
                        onChange={([kind]) =>
                          setResetting((open) => {
                            if (!open || !kind) return open;
                            // A new choice clears the last answer.
                            const { outcome: _outcome, ...rest } = open;
                            return { ...rest, kind: kind as QuotaResetKind };
                          })
                        }
                      />
                    </>
                  ) : null}
                  {resetting.outcome ? (
                    <output className="text-sm text-secondary">
                      {resetting.outcome}
                    </output>
                  ) : null}
                </Dialog>
              ),
            }
          : rename && nameBefore !== undefined
            ? {
                overlay: (
                  <Dialog
                    isOpen
                    isDismissable={!rename.busy}
                    onOpenChange={(open) => {
                      if (!open && !rename.busy) setRename(undefined);
                    }}
                    title={
                      rename.kind === "agent"
                        ? m.settings_providers_rename_agent()
                        : m.settings_providers_rename_title()
                    }
                    variant="input"
                    input={{
                      label:
                        rename.kind === "agent"
                          ? m.settings_providers_agent_name()
                          : m.settings_providers_profile_name(),
                      autoFocus: true,
                      value: rename.name,
                      disabled: rename.busy,
                      ...(rename.error ? { errorMessage: rename.error } : {}),
                      onChange: (event) =>
                        setRename({
                          ...rename,
                          name: event.target.value,
                          error: undefined,
                        }),
                    }}
                    actions={[
                      {
                        label: m.settings_providers_cancel(),
                        hierarchy: "secondary-gray",
                        disabled: rename.busy,
                        onPress: () => setRename(undefined),
                      },
                      {
                        label: m.settings_providers_save(),
                        hierarchy: "primary",
                        disabled: !canRename,
                        onPress: saveRename,
                      },
                    ]}
                  />
                ),
              }
            : {}),
  };

  const openProfile = (id: string) => {
    setModelsOpen(false);
    setView({ kind: "profile", id });
  };
  // A plan's sign-in asked for elsewhere (its toast, the account menu, a stopped chat): its workspace's profiles are
  // read again for it, and begun where the plan reads as signed out now. One that by then is not shows its page.
  const reconnect = useSyncExternalStore(
    subscribeProviderReconnect,
    requestedProviderReconnect
  );
  const answerReconnect = (account: ShownProfile) => {
    // A browser opens the sign-in's window only for a recent press; without one the page waits for its own button.
    const pressed = isElectron || (navigator.userActivation?.isActive ?? true);
    if (!expiredSignIn(account) || !reauthorize(account, pressed))
      openProfile(account.id);
  };
  const answer = useRef({ account: answerReconnect, failure: message });
  answer.current = { account: answerReconnect, failure: message };
  // Once what the page read as it opened is in, so that read does not end over this one.
  const readable = reread && Boolean(catalog);
  const unreadable = reread && !catalog && Boolean(shownPage?.error);
  useEffect(() => {
    if (!enabled || !reconnect) return;
    const { profile, source } = reconnect;
    const elsewhere = prefer !== undefined && prefer !== reconnect.workspace;
    if (elsewhere || unreadable || !(profile || source)) {
      takeProviderReconnect();
      return;
    }
    // The page is still being read, or shows the workspace before.
    if (workspace !== reconnect.workspace || !readable) return;
    const controller = new AbortController();
    const { signal } = controller;
    call("models.findProfile", { workspace, profile, source }, signal).then(
      (account) => {
        if (signal.aborted) return;
        takeProviderReconnect();
        if (account) answer.current.account(account);
      },
      (reason: unknown) => {
        if (signal.aborted) return;
        takeProviderReconnect();
        setActionError(answer.current.failure(reason));
      }
    );
    return () => controller.abort();
  }, [call, enabled, prefer, readable, reconnect, unreadable, workspace]);
  // Left before it was answered, it is not kept for the next visit.
  useEffect(() => (enabled ? takeProviderReconnect : undefined), [enabled]);
  // Adding a model, a Profile and a key's replacement are pages of their own:
  // a step back and forward go through them.
  useSettingsSubpage(
    "models",
    "models.view",
    view ? modelsPage(view) : undefined,
    view,
    setView
  );
  if (!view) return { category, openProfile };
  const detail = detailView(view);
  return {
    category: detail ? { ...category, detail } : category,
    openProfile,
  };

  function detailView(current: View): SettingsCategoryDetail | undefined {
    const back = m.settings_models_title();
    if (current.kind === "pick") {
      const inGroup = (...groups: ProviderPreset["group"][]) =>
        presets.filter(
          (entry) => groups.includes(entry.group) && entry.id !== "custom"
        );
      const choose = (entry: ProviderPreset) => {
        const only = !entry.keySource
          ? "subscription"
          : !entry.subscriptionSource
            ? "api_key"
            : undefined;
        setView({
          kind: "connect",
          preset: entry.id,
          ...(only ? { method: only } : {}),
          key: "",
          baseUrl: "",
          busy: false,
        });
        // A plan alone has nothing to fill in: its sign-in starts now.
        if (only === "subscription") beginSignIn(entry);
      };
      // A provider's tile; the plan people know it by (OpenAI's ChatGPT, Anthropic's Claude) under its name.
      const tile = (entry: ProviderPreset): SettingsPanelTile => {
        const name = presetName(entry);
        const plan = entry.subscriptionSource
          ? sourceName(entry.subscriptionSource)
          : undefined;
        return {
          id: entry.id,
          title: name,
          ...(plan && plan !== name ? { hint: plan } : {}),
          icon: <ProviderMark brand={entry.brand} name={name} tile />,
          onPress: () => choose(entry),
        };
      };
      const tokenDanceTile: SettingsPanelTile = {
        id: "tokendance",
        title: tokenDanceName,
        icon: <ProviderMark brand="tokendance" name={tokenDanceName} tile />,
        onPress: () => {
          setView({ kind: "tokendance" });
          firstProfile.current = profiles.length === 0;
          tokenDance.start();
        },
      };
      const localModelTile: SettingsPanelTile = {
        id: "local-model",
        title: m.settings_providers_local_model(),
        hint: m.settings_providers_local_model_tile_hint(),
        icon: (
          <ProviderMark
            brand="local-model"
            name={m.settings_providers_local_model()}
            tile
          />
        ),
        onPress: () => {
          const defaultRuntime: LocalModelRuntime =
            LOCAL_MODEL_RUNTIMES.find((rt) => {
              const source = localModels.accounts?.[rt]?.source;
              return source !== "endpoint" && source !== "local";
            }) ??
            LOCAL_MODEL_RUNTIMES.find(
              (rt) => localModels.accounts?.[rt]?.source !== "endpoint"
            ) ??
            LOCAL_MODEL_RUNTIMES[0];
          openLocalModelForm(defaultRuntime, false);
        },
      };
      // What most people add leads: the model labs, Custom, and (on desktop) Local model for a server on this computer.
      // China's labs and the cloud platforms follow; gateways and remote endpoints close the page as Other.
      const shelves: { id: string; title: string; tiles: SettingsPanelTile[] }[] = [
        {
          id: "popular",
          title: m.settings_providers_group_popular(),
          tiles: [
            ...inGroup("labs").map(tile),
            ...presets.filter((entry) => entry.id === "custom").map(tile),
            ...(isElectron ? [localModelTile] : []),
          ],
        },
        {
          id: "china",
          title: m.settings_providers_group_china(),
          tiles: inGroup("china").map(tile),
        },
        {
          id: "cloud",
          title: m.settings_providers_group_cloud(),
          tiles: inGroup("cloud", "inference").map(tile),
        },
        {
          id: "other",
          title: m.settings_providers_group_other(),
          tiles: [
            ...(tokenDanceAvailable() ? [tokenDanceTile] : []),
            ...inGroup("gateways", "local").map(tile),
          ],
        },
      ];
      return {
        id: "models.pick",
        title: m.settings_providers_pick(),
        description: [
          m.settings_providers_pick_hint(),
          m.settings_providers_enable_hint(),
        ].join(" "),
        backLabel: back,
        onBack: close,
        sections: shelves
          .filter((shelf) => shelf.tiles.length)
          .map((shelf) => ({
            id: `models.pick.${shelf.id}`,
            title: shelf.title,
            items: [],
            tiles: shelf.tiles,
          })),
      };
    }

    if (current.kind === "tokendance") {
      const state = tokenDance.state;
      return {
        id: "models.tokendance",
        title: m.settings_providers_connect_title({ name: tokenDanceName }),
        description: [
          m.settings_providers_tokendance_hint(),
          m.settings_providers_enable_hint(),
        ].join(" "),
        backLabel: m.settings_providers_pick(),
        onBack: () => {
          tokenDance.reset();
          setView({ kind: "pick" });
        },
        actions:
          state.status === "failed" ? (
            <Button size="medium" onPress={tokenDance.start}>
              {m.settings_providers_tokendance_retry()}
            </Button>
          ) : null,
        content:
          state.status === "failed" ? (
            <p role="alert" className="text-pretty text-sm text-error-primary">
              {message(new Error(state.error))}
            </p>
          ) : (
            <output className="text-sm text-secondary">
              {m.settings_providers_tokendance_waiting()}
            </output>
          ),
      };
    }

    if (current.kind === "connect") {
      const entry = presetById(current.preset);
      if (!entry) return undefined;
      const name = presetName(entry);
      const method: ConnectMethod | undefined = !entry.keySource
        ? "subscription"
        : !entry.subscriptionSource
          ? "api_key"
          : current.method;
      const isKey = method === "api_key";
      const busy = current.busy || signIn.state.busy;
      const fields: SettingsPanelItem[] = [];
      const renewed = current.reconnect
        ? profiles.find((account) => account.id === current.reconnect?.id)
        : undefined;
      // A provider with both: two choices, and the plan starts signing in.
      if (!method) {
        const plan = sourceName(entry.subscriptionSource!);
        return {
          id: `models.connect.${entry.id}`,
          title: m.settings_providers_connect_title({ name }),
          description: m.settings_providers_enable_hint(),
          backLabel: m.settings_providers_pick(),
          onBack: () => setView({ kind: "pick" }),
          // The two ways in, as the same tiles as the providers on the page before.
          sections: [
            {
              id: "models.connect.method",
              title: "",
              items: [],
              tiles: [
                {
                  id: "subscription",
                  title: m.settings_providers_method_subscription_named({ plan }),
                  hint: m.settings_providers_method_subscription_hint({ plan }),
                  onPress: () => {
                    setView({ ...current, method: "subscription" });
                    beginSignIn(entry);
                  },
                },
                {
                  id: "api_key",
                  title: m.settings_providers_method_api(),
                  hint: entry.keyUsesPlan
                    ? m.settings_providers_method_api_plan_hint({ plan })
                    : m.settings_providers_method_api_hint({ name }),
                  onPress: () => setView({ ...current, method: "api_key" }),
                },
              ],
            },
          ],
        };
      }
      if (isKey && entry.baseUrl)
        fields.push(
          nameField(
            "models.connect.base-url",
            m.settings_providers_base_url(),
            current.baseUrl,
            (baseUrl) => setView({ ...current, baseUrl, error: undefined }),
            {
              placeholder: entry.discover?.placeholder ?? "https://api.example.com/v1",
              ...(entry.discover
                ? { description: m.settings_providers_endpoint_hint() }
                : {}),
              disabled: busy,
            }
          )
        );
      // An endpoint of the reader's own speaks one protocol: chosen here when
      // the source speaks several, as Cloudflare AI Gateway does.
      const protocols: readonly ModelProtocol[] = entry.discover
        ? entry.discover.protocol
          ? [entry.discover.protocol]
          : ["chat_completions", "responses", "anthropic"]
        : entry.baseUrl
          ? (catalog?.sources[entry.keySource ?? ""]?.protocols ?? [])
          : [];
      const protocol: ModelProtocol | undefined =
        current.protocol && protocols.includes(current.protocol)
          ? current.protocol
          : protocols[0];
      if (isKey && protocols.length > 1)
        fields.push({
          id: "models.connect.protocol",
          title: m.settings_providers_protocol(),
          control: {
            type: "dropdown",
            ariaLabel: m.settings_providers_protocol(),
            ...(protocol ? { value: protocol } : {}),
            disabled: busy,
            items: protocols.map((id) => ({ id, label: protocolLabels[id] })),
            onChange: (id) =>
              setView({ ...current, protocol: id as ModelProtocol, error: undefined }),
          },
        });
      if (isKey)
        fields.push(
          nameField(
            "models.connect.key",
            entry.keyOptional
              ? m.settings_providers_key_optional()
              : m.settings_providers_key(),
            current.key,
            (key) => setView({ ...current, key, error: undefined }),
            {
              description: m.settings_providers_key_notice(),
              type: "password",
              error: current.error,
              disabled: busy,
            }
          )
        );

      const attempt = signIn.state.attempt;
      // A browser sign-in that hands back a code is two steps, one row each:
      // open the page, then paste what it shows.
      if (!isKey && attempt && attempt.mode !== "device" && !signIn.state.native)
        fields.push(
          {
            id: "models.connect.signin",
            title: m.settings_providers_callback_step({ name }),
            description: m.settings_providers_callback_hint({ name }),
            control: {
              type: "button",
              label: m.settings_providers_open_signin({ name }),
              onPress: signIn.openAuthorization,
            },
          },
          {
            id: "models.connect.code",
            title: m.settings_providers_callback_code(),
            description: m.settings_providers_callback_code_hint(),
            layout: "field",
            control: {
              type: "custom",
              content: (
                <InputField
                  className="w-full"
                  fieldSize="sm"
                  aria-label={m.settings_providers_callback_code()}
                  autoComplete="off"
                  type="password"
                  disabled={busy}
                  value={signIn.state.code}
                  onChange={(event) => signIn.setCode(event.target.value)}
                  onPaste={(event) => {
                    // A pasted callback address or code finishes on its own;
                    // typing still waits for "Finish sign-in".
                    const value = event.clipboardData.getData("text");
                    if (pastedCallback(value)) signIn.complete(value);
                  }}
                />
              ),
            },
          }
        );
      else if (!isKey && attempt) {
        fields.push({
          id: "models.connect.signin",
          title:
            attempt.mode === "device"
              ? m.settings_providers_device_code()
              : m.settings_providers_signin_waiting(),
          layout: "stack",
          control: {
            type: "custom",
            content: signIn.state.native ? (
              <output className="text-sm text-secondary">
                {m.settings_providers_callback_wait()}
              </output>
            ) : attempt.mode === "device" ? (
              <div className="flex flex-col items-start gap-md">
                <p className="text-sm text-secondary">
                  {m.settings_providers_device_hint()}
                </p>
                <output
                  aria-label={m.settings_providers_device_code()}
                  className="select-all font-mono text-2xl font-semibold tracking-widest text-primary"
                >
                  {attempt.user_code}
                </output>
                <Button
                  size="medium"
                  onPress={() => {
                    // Start the copy before the browser opens the sign-in tab:
                    // that tab takes focus, and a write started after it never
                    // settles, which leaves the tab on about:blank.
                    const copied = nativePlatformClipboard.writeText(
                      attempt.user_code ?? ""
                    );
                    void openNativePlatformExternalUrlFromUserAction(async () => {
                      await copied;
                      toast.success(m.common_copied(), { id: COPY_FEEDBACK_TOAST_ID });
                      return attempt.url;
                    }).catch(() => {
                      // Replaces the confirmation when the code was copied
                      // but the sign-in page did not open.
                      toast.error(m.settings_providers_copy_and_open_failed(), {
                        id: COPY_FEEDBACK_TOAST_ID,
                      });
                    });
                  }}
                >
                  {m.settings_providers_copy_and_open({ name })}
                </Button>
                <output className="text-xs text-tertiary">
                  {m.settings_providers_device_waiting()}
                </output>
              </div>
            ) : null,
          },
        });
      }

      const signInError = signIn.state.error ? message(signIn.state.error) : undefined;
      const waiting = !!attempt && (attempt.mode === "device" || signIn.state.native);
      const canSubmit = isKey
        ? !busy &&
          (entry.keyOptional || !!current.key.trim()) &&
          (!entry.baseUrl || !!current.baseUrl.trim())
        : !busy && !waiting && (!attempt || !!signIn.state.code.trim());
      const submit = () => {
        if (!canSubmit || !workspace) return;
        if (!isKey) {
          if (attempt) signIn.complete();
          else
            beginSignIn(
              entry,
              current.reconnect && {
                account_id: current.reconnect.id,
                version: current.reconnect.version,
              }
            );
          return;
        }
        const requested = generation.current;
        const key = current.key.trim();
        const baseUrl = current.baseUrl.trim();
        const first = profiles.length === 0;
        setView({ ...current, busy: true, error: undefined });
        call("models.createProfile", {
          workspace,
          source: entry.keySource!,
          ...(key ? { api_key: key } : {}),
          // A key is named for its provider, and a Custom endpoint (by the
          // core) for its host; the reader may rename it later.
          ...(entry.id === "custom" ? {} : { name }),
          ...(entry.baseUrl ? { base_url: baseUrl } : {}),
          ...(protocol ? { protocol } : {}),
          // An endpoint outside the catalog lists its models first; the
          // profile serves those ids.
          ...(entry.discover && protocol ? { discover: true } : {}),
        }).then(
          () => {
            if (requested !== generation.current) return;
            setActionError(undefined);
            if (first) confirmFirstProfile();
            settleForm(current, undefined);
          },
          (reason: unknown) => {
            if (requested !== generation.current) return;
            const { code, status } = (reason ?? {}) as {
              code?: string;
              status?: number;
            };
            settleForm(current, {
              ...current,
              busy: false,
              error:
                code === "no_models"
                  ? m.settings_providers_discover_none()
                  : status === 400 || status === 422
                    ? entry.discover
                      ? m.settings_providers_discover_error()
                      : m.settings_providers_key_error({ name })
                    : message(reason),
            });
          }
        );
      };
      return {
        id: `models.connect.${entry.id}`,
        title: current.reconnect
          ? m.settings_providers_reauth_title({
              name: renewed ? profileName(renewed) : name,
            })
          : m.settings_providers_connect_title({ name }),
        description: current.reconnect
          ? m.settings_providers_reauth_hint()
          : [
              isKey
                ? m.settings_providers_connect_hint()
                : m.settings_providers_signin_hint(),
              m.settings_providers_enable_hint(),
            ].join(" "),
        backLabel: current.reconnect ? back : m.settings_providers_pick(),
        onBack: () => {
          signIn.reset();
          setView(current.reconnect ? undefined : { kind: "pick" });
        },
        onSubmit: submit,
        actions: waiting ? null : (
          <Button size="medium" disabled={!canSubmit} onPress={submit}>
            {busy
              ? m.settings_providers_connecting()
              : isKey
                ? m.settings_providers_connect()
                : attempt
                  ? m.settings_providers_finish_signin()
                  : current.reconnect
                    ? m.settings_providers_reauth()
                    : m.settings_providers_signin()}
          </Button>
        ),
        sections: [{ id: "models.connect", title: "", items: fields }],
        ...(signInError
          ? {
              content: (
                <p role="alert" className="text-pretty text-sm text-error-primary">
                  {signInError}
                </p>
              ),
            }
          : {}),
      };
    }

    if (current.kind === "local-model-connect") {
      const agent = localModelAgentName(current.runtime);
      const protocol = localModelProtocol(current.runtime);
      const busy = current.busy || localModels.pending;
      const stationBlocked = localModels.readFailed || localModels.missing;
      const replacesLocalSignIn =
        !current.editing && localModels.accounts?.[current.runtime]?.source === "local";
      const canSubmit =
        !busy && !stationBlocked && !!workspace && !!current.address.trim();
      const submit = () => {
        if (!canSubmit || !workspace) return;
        const address = current.address.trim();
        if (!/^https?:\/\/\S+$/i.test(address)) {
          setView({
            ...current,
            error: m.settings_providers_local_model_invalid(),
          });
          return;
        }
        const requested = generation.current;
        const hadAny = anyProfile;
        setView({ ...current, busy: true, error: undefined });
        void localModels
          .setEndpoint(current.runtime, address, current.key.trim())
          .then((updated) => {
            if (requested !== generation.current) return;
            if (!updated) {
              settleForm(current, {
                ...current,
                busy: false,
                error: m.settings_providers_local_model_save_failed(),
              });
              return;
            }
            setActionError(undefined);
            void call("devices.refresh", {}).catch(() => null);
            const healthy =
              updated.endpoint?.state === "ok" && updated.endpoint.models.length > 0;
            if (!current.editing && !hadAny && healthy) confirmFirstProfile();
            settleForm(
              current,
              current.editing || !healthy
                ? { kind: "local-model", runtime: current.runtime }
                : undefined
            );
          });
      };
      const fields: SettingsPanelItem[] = [
        ...(!current.editing
          ? [
              {
                id: "models.local-model.agent",
                title: m.settings_providers_local_model_agent(),
                description: m.settings_providers_local_model_agent_hint(),
                control: {
                  type: "dropdown" as const,
                  ariaLabel: m.settings_providers_local_model_agent(),
                  value: current.runtime,
                  disabled: busy,
                  items: LOCAL_MODEL_RUNTIMES.map((rt) => ({
                    id: rt,
                    label: localModelAgentName(rt),
                    subtitle: localModelProtocol(rt),
                  })),
                  onChange: (id: string) => {
                    const next = id as LocalModelRuntime;
                    if (next === current.runtime) return;
                    const saved = localModels.accounts?.[next]?.endpoint ?? null;
                    setView({
                      ...current,
                      runtime: next,
                      address: current.addressEdited
                        ? current.address
                        : (saved?.address ?? ""),
                      keyed: saved?.keyed ?? false,
                      error: undefined,
                    });
                  },
                },
              },
            ]
          : []),
        nameField(
          "models.local-model.address",
          m.settings_providers_local_model_address(),
          current.address,
          (address) =>
            setView({
              ...current,
              address,
              addressEdited: true,
              error: undefined,
            }),
          {
            placeholder: "http://localhost:11434",
            description: m.settings_providers_local_model_address_hint(),
            disabled: busy,
          }
        ),
        nameField(
          "models.local-model.key",
          m.settings_providers_key_optional(),
          current.key,
          (key) => setView({ ...current, key, error: undefined }),
          {
            description: m.settings_providers_local_model_key_hint(),
            ...(current.keyed
              ? { placeholder: m.settings_providers_local_model_key_kept() }
              : {}),
            type: "password",
            error: current.error,
            disabled: busy,
          }
        ),
      ];
      return {
        id: `models.local-model.connect.${current.editing ? current.runtime : "new"}`,
        title: current.editing
          ? m.settings_providers_local_model_edit_title()
          : m.settings_providers_local_model_connect_title(),
        description: current.editing
          ? m.settings_providers_local_model_edit_hint({ agent, protocol })
          : m.settings_providers_local_model_connect_hint(),
        backLabel: current.editing
          ? localModelTitle(current.runtime)
          : m.settings_providers_pick(),
        onBack: () =>
          setView(
            current.editing
              ? { kind: "local-model", runtime: current.runtime }
              : { kind: "pick" }
          ),
        onSubmit: submit,
        actions: (
          <Button size="medium" disabled={!canSubmit} onPress={submit}>
            {busy
              ? m.settings_providers_connecting()
              : current.editing
                ? m.settings_providers_save()
                : m.settings_providers_connect()}
          </Button>
        ),
        sections: [{ id: "models.local-model.form", title: "", items: fields }],
        ...(replacesLocalSignIn
          ? {
              banner: (
                <SettingsBanner
                  title={m.settings_providers_local_model_replaces_local_title({
                    agent,
                  })}
                  description={m.settings_providers_local_model_replaces_local_hint({
                    agent,
                  })}
                />
              ),
            }
          : {}),
        ...(localModels.readFailed
          ? {
              content: (
                <div className="flex flex-wrap items-center justify-between gap-md">
                  <p role="alert" className="text-pretty text-sm text-error-primary">
                    {m.settings_providers_local_model_station_unavailable()}
                  </p>
                  <Button
                    size="medium"
                    hierarchy="secondary-gray"
                    onPress={localModels.retry}
                  >
                    {m.common_retry()}
                  </Button>
                </div>
              ),
            }
          : localModels.missing
            ? {
                content: (
                  <output className="text-pretty text-sm text-secondary">
                    {m.settings_providers_local_model_workspace_missing()}
                  </output>
                ),
              }
            : {}),
      };
    }

    if (current.kind === "local-model") {
      const account = localModels.accounts?.[current.runtime];
      if (!account || account.source !== "endpoint") return undefined;
      const endpoint = account.endpoint ?? null;
      const title = localModelTitle(current.runtime);
      const protocol = localModelProtocol(current.runtime);
      const problem = localModelProblem(current.runtime);
      const busy = checkingLocalModel.has(current.runtime) || localModels.pending;
      const headStatus: SettingsDetailStatus | undefined = problem
        ? undefined
        : {
            label: busy
              ? m.settings_providers_checking()
              : m.settings_providers_connected(),
            tone: busy ? "neutral" : "good",
            ...(busy ? { loading: true } : {}),
          };
      const addressSummary = endpoint?.address
        ? [
            endpoint.address,
            endpoint.keyed ? m.settings_providers_local_model_key_saved() : "",
          ]
            .filter(Boolean)
            .join(" · ")
        : m.settings_providers_local_model_missing();
      const modelsSection = {
        id: "models.local-model.models",
        title: m.settings_providers_available_models(),
        items: endpoint?.models.length
          ? [
              {
                id: "models.local-model.models.list",
                title: m.settings_providers_local_model_models_available({
                  count: endpoint.models.length,
                }),
                description: m.settings_providers_local_model_runs_here(),
                content: (
                  <ul
                    className="m-0 flex w-full list-none flex-wrap gap-xs p-0"
                    data-slot="local-model-list"
                  >
                    {endpoint.models.map((modelId) => (
                      <li
                        key={modelId}
                        className="rounded-sm border border-primary bg-secondary px-md py-xxs font-mono text-xs text-secondary"
                      >
                        {modelId}
                      </li>
                    ))}
                  </ul>
                ),
              },
            ]
          : [
              {
                id: "models.local-model.models.empty",
                title: m.settings_providers_models(),
                description: m.settings_providers_local_model_no_models_list(),
              },
            ],
      };
      const manageSection = {
        id: "models.local-model.manage",
        title: m.settings_providers_manage(),
        items: [
          {
            id: "models.local-model.manage.address",
            title: m.settings_providers_local_model_address(),
            description: addressSummary,
            control: {
              type: "button" as const,
              label: m.settings_providers_local_model_edit(),
              onPress: () => openLocalModelForm(current.runtime, true),
            },
          },
          {
            id: "models.local-model.manage.remove",
            title: m.settings_providers_remove(),
            description: m.settings_providers_local_model_remove_hint(),
            control: {
              type: "button" as const,
              label: m.settings_providers_remove(),
              tone: "danger" as const,
              onPress: () =>
                setRemovingLocalModel({ runtime: current.runtime, busy: false }),
            },
          },
        ],
      };
      return {
        id: `models.local-model.${current.runtime}`,
        title,
        icon: <ProviderMark brand="local-model" name={title} tile />,
        description: m.settings_providers_local_model_detail_subtitle({ protocol }),
        ...(headStatus ? { status: headStatus } : {}),
        ...(endpoint?.address
          ? {
              titleAction: (
                <Button
                  className={settingsCompactButtonClassName}
                  hierarchy="secondary-gray"
                  iconLeading={<ReloadIcon className="size-3.5" />}
                  isDisabled={busy}
                  onPress={() => checkLocalModel(current.runtime)}
                  size="medium"
                >
                  {m.settings_providers_check_now()}
                </Button>
              ),
            }
          : {}),
        ...(problem
          ? {
              banner: (
                <SettingsBanner
                  title={problem.title}
                  description={problem.description}
                  action={
                    <Button
                      className={settingsCompactButtonClassName}
                      hierarchy="secondary-gray"
                      onPress={() => openLocalModelForm(current.runtime, true)}
                      size="medium"
                    >
                      {m.settings_providers_local_model_edit_address()}
                    </Button>
                  }
                />
              ),
            }
          : {}),
        backLabel: back,
        onBack: close,
        ...(error
          ? {
              content: (
                <p role="alert" className="text-pretty text-sm text-error-primary">
                  {error}
                </p>
              ),
            }
          : {}),
        sections: [modelsSection, manageSection],
      };
    }

    if (current.kind === "profile") {
      const account = profileById.get(current.id);
      if (!account) return undefined;
      const name = profileName(account);
      const entry = presetById(account.preset);
      const problem = profileProblem(account);
      const busy = checking.has(account.id) || account.status === "checking";
      const turnedOff = (id: string) => !!account.disabled_models?.includes(id);
      const activeChosen = new Set(
        [
          agents?.agents?.router?.selection?.kind === "catalog"
            ? agents.agents.router.selection.model
            : undefined,
          agents?.task_model?.selection?.kind === "catalog"
            ? agents.task_model.selection.model
            : undefined,
        ].filter((id): id is string => !!id)
      );
      // Every listed model the profile can serve (plus any older model still chosen or turned off),
      // in the picker's families: catalog order, the newest model of each first.
      const servable = account.servable.flatMap(({ model: id, request }) => {
        const model = modelById.get(id);
        return model &&
          (model.listed !== false || activeChosen.has(id) || turnedOff(id))
          ? [{ model, request }]
          : [];
      });
      const onCount = servable.filter(({ model }) => !turnedOff(model.id)).length;
      const allOn = onCount === servable.length;
      const noneOn = onCount === 0;
      // A profile that serves several makers' models (a gateway's) names each by its maker's mark.
      const multiVendor = new Set(servable.map(({ model }) => model.vendor)).size > 1;
      const families = [...new Set(servable.map(({ model }) => familyKey(model)))].map(
        (key) => {
          const inFamily = servable.filter(({ model }) => familyKey(model) === key);
          // Catalog families list newest first; listed Custom ids keep their order.
          const members =
            inFamily[0]!.model.vendor === "custom" ? inFamily : inFamily.toReversed();
          return {
            key,
            name: members[0]!.model.family ?? members[0]!.model.name,
            members,
          };
        }
      );
      // Every model in the order the list shows them: by family, the newest of each first.
      const allIds = families.flatMap(({ members }) =>
        members.map(({ model }) => model.id)
      );
      // One checkbox per model, under its family's own (all, some or none of it) where there are families to tell
      // apart, and one for all of them first: no Select all, Deselect all or Clear all links beside them.
      const modelBox = ({ model, request }: (typeof servable)[number]) => {
        const on = !turnedOff(model.id);
        return (
          <li
            key={model.id}
            className="min-w-0"
            // The ids are for the curious: shown on hover.
            title={
              request === model.id
                ? model.id
                : m.settings_providers_model_ids_hover({ id: model.id, request })
            }
          >
            <Checkbox
              size="sm"
              className="min-w-0 py-xs"
              checked={on}
              onChange={() => offerModels(account, [model.id], !on)}
              label={
                <span className="flex min-w-0 items-center gap-sm font-normal text-primary">
                  {multiVendor ? <ModelVendorIcon vendor={model.vendor} /> : null}
                  <span className="truncate">{model.name}</span>
                </span>
              }
            />
          </li>
        );
      };
      const grid = (members: typeof servable) => (
        <ul className="m-0 grid w-full list-none grid-cols-[repeat(auto-fill,minmax(10rem,1fr))] gap-x-xl p-0">
          {members.map(modelBox)}
        </ul>
      );
      const checklist = (
        <div className="flex w-full min-w-0 flex-col gap-md" data-slot="profile-models">
          {allIds.length > 1 ? (
            <Checkbox
              size="sm"
              checked={allOn}
              indeterminate={!allOn && !noneOn}
              // Clears a partial choice in one step; only from none does it turn every model on, so a
              // click never offers a model the person turned off while others stay on.
              onChange={() => offerModels(account, allIds, noneOn)}
              label={
                <span className="font-normal text-primary">
                  {m.settings_providers_models_all()}
                </span>
              }
            />
          ) : null}
          {families.length > 1
            ? families.map(({ key, name: family, members }) => {
                const ids = members.map(({ model }) => model.id);
                const familyOn = ids.filter((id) => !turnedOff(id)).length;
                return (
                  <div key={key} className="flex flex-col gap-xxs">
                    {members.length > 1 ? (
                      <Checkbox
                        size="sm"
                        checked={familyOn === ids.length}
                        indeterminate={familyOn > 0 && familyOn < ids.length}
                        onChange={() => offerModels(account, ids, familyOn === 0)}
                        label={
                          <span className="text-xs font-medium text-tertiary">
                            {family}
                          </span>
                        }
                      />
                    ) : (
                      <p className="m-0 text-xs font-medium text-tertiary">{family}</p>
                    )}
                    {grid(members)}
                  </div>
                );
              })
            : grid(families[0]?.members ?? [])}
        </div>
      );
      const modelsSection = {
        id: "models.profile.models",
        title: m.settings_providers_available_models(),
        items: allIds.length
          ? [
              {
                // What it serves now, in a line; the list opens in place when the reader wants to change it.
                id: "models.profile.models.summary",
                title: allOn
                  ? m.settings_providers_models_all_on({ count: allIds.length })
                  : noneOn
                    ? m.settings_providers_models_none_on()
                    : m.settings_providers_models_some_on({
                        on: onCount,
                        count: allIds.length,
                      }),
                description: m.settings_providers_profile_models_hint(),
                control: {
                  type: "button" as const,
                  label: modelsOpen
                    ? m.settings_providers_models_hide()
                    : m.settings_providers_models_choose(),
                  expanded: modelsOpen,
                  onPress: () => setModelsOpen((open) => !open),
                },
                content: modelsOpen ? checklist : null,
              },
            ]
          : [
              {
                id: "models.profile.models.empty",
                title: m.settings_providers_models(),
                description: m.settings_providers_profile_models_empty(),
              },
            ],
      };

      // How it stands goes in the page's head, beside its name; what needs the reader goes in the banner
      // instead, said once. Reading it again is the head's one action; when it was last read is its hint.
      const observed = account.quota?.observed_at;
      const checkedAt = observed
        ? m.settings_providers_checked_at({
            time: expiryTime(locale).format(new Date(observed)),
          })
        : undefined;
      const shownStatus = profileStatus(account);
      const headStatus: SettingsDetailStatus | undefined = problem
        ? undefined
        : {
            label: shownStatus.label,
            tone:
              shownStatus.color === "success"
                ? "good"
                : shownStatus.color === "error"
                  ? "warning"
                  : "neutral",
            ...(shownStatus.loading ? { loading: true } : {}),
          };
      const checkNow = (
        <Button
          className={settingsCompactButtonClassName}
          hierarchy="secondary-gray"
          iconLeading={<ReloadIcon className="size-3.5" />}
          isDisabled={busy || !workspace}
          onPress={() => refreshProfile(account)}
          size="medium"
        >
          {m.settings_providers_check_now()}
        </Button>
      );

      // Every window the provider reported, as it reported it: what is left, and when it resets.
      const windows = account.quota?.windows ?? [];
      const offers = resetOffers(account);
      const canReset = account.source === "codex" || account.source === "claude";
      const quotaItems: SettingsPanelItem[] = [
        ...windows.map((window, index) => {
          const percent =
            window.remaining_percent == null
              ? undefined
              : Math.max(0, Math.min(100, Math.round(window.remaining_percent)));
          return {
            id: `models.profile.quota.${index}`,
            title: windowLabel(window),
            ...(window.reset_at
              ? {
                  description: m.settings_providers_window_resets({
                    time: expiryTime(locale).format(new Date(window.reset_at)),
                  }),
                }
              : {}),
            controlLeading: <QuotaBar percent={percent} />,
          };
        }),
        ...(account.subscription && canReset && (offers.length || account.reset_attempt)
          ? [
              {
                id: "models.profile.quota.reset",
                title: m.settings_providers_reset_row(),
                description: offers.length
                  ? offers
                      .map(
                        (offer) =>
                          `${resetOfferLabel(offer)[0]}: ${resetOfferDetail(offer)}`
                      )
                      .join(" ")
                  : m.settings_providers_reset_menu_unknown(),
                control: {
                  type: "button" as const,
                  label:
                    resetsLeft(account) == null
                      ? m.settings_providers_reset_menu_unknown()
                      : m.settings_providers_reset_menu({
                          count: resetsLeft(account) ?? 0,
                        }),
                  // A pending reset stays open so it can be confirmed.
                  disabled:
                    account.disabled ||
                    !["active", "connected"].includes(account.status) ||
                    (account.reset_attempt?.outcome !== "pending" &&
                      !resetsLeft(account)),
                  onPress: () => openReset(account),
                },
              },
            ]
          : []),
      ];
      const quotaSection = quotaItems.length
        ? [
            {
              id: "models.profile.quota",
              title: m.settings_providers_quota_usage(),
              items: quotaItems,
              ...(checkedAt ? { description: checkedAt } : {}),
            },
          ]
        : [];

      // A ChatGPT plan may go on with its credits: its owner's choice.
      const credits = account.quota?.credits;
      const balance = credits?.balance;
      const creditsState =
        credits && !credits.has_credits && !credits.unlimited
          ? m.settings_providers_credits_none()
          : balance
            ? m.settings_providers_credits_balance({
                balance: Number.isFinite(Number(balance))
                  ? Math.floor(Number(balance)).toLocaleString()
                  : balance,
              })
            : undefined;
      const creditsSection =
        account.subscription && account.source === "codex"
          ? [
              {
                id: "models.profile.credits",
                title: m.settings_providers_credits(),
                items: [
                  {
                    id: "models.profile.credits.use",
                    title: m.settings_providers_use_credits(),
                    description: [m.settings_providers_use_credits_hint(), creditsState]
                      .filter(Boolean)
                      .join(" "),
                    control: {
                      type: "toggle" as const,
                      checked: account.use_credits === true,
                      onChange: () =>
                        setUseCredits(account, account.use_credits !== true),
                    },
                  },
                ],
              },
            ]
          : [];

      // Turning it on or off, its name, its sign-in or key, and removing it.
      const expired = expiredSignIn(account);
      const manageSection = {
        id: "models.profile.manage",
        title: m.settings_providers_manage(),
        items: [
          {
            id: "models.profile.manage.enabled",
            title: m.settings_providers_enabled(),
            description: m.settings_providers_enabled_hint(),
            control: {
              type: "toggle" as const,
              checked: !account.disabled && !expired,
              disabled: expired,
              onChange: () => setProfileOn(account, account.disabled),
            },
          },
          {
            id: "models.profile.manage.rename",
            title: m.settings_providers_rename(),
            description: name,
            control: {
              type: "button" as const,
              label: m.settings_providers_rename(),
              onPress: () =>
                setRename({ kind: "profile", id: account.id, name, busy: false }),
            },
          },
          // The fix lives in the banner while there is something to fix: said once, not twice.
          ...((!account.subscription || entry?.subscriptionSource) && !problem?.fix
            ? [
                {
                  id: "models.profile.manage.fix",
                  title: fixLabel(account),
                  description: account.subscription
                    ? m.settings_providers_reauth_hint()
                    : m.settings_providers_key_notice(),
                  control: {
                    type: "button" as const,
                    label: fixLabel(account),
                    onPress: () => fixProfile(account),
                  },
                },
              ]
            : []),
          {
            id: "models.profile.manage.remove",
            title: m.settings_providers_remove(),
            description: m.settings_providers_remove_hint(),
            control: {
              type: "button" as const,
              label: m.settings_providers_remove(),
              tone: "danger" as const,
              onPress: () => setRemoving({ id: account.id, busy: false }),
            },
          },
        ],
      };

      return {
        id: `models.profile.${account.id}`,
        title: name,
        icon: (
          <ProviderMark
            brand={account.tokenDance ? "tokendance" : (entry?.brand ?? account.source)}
            name={providerName(account)}
            tile
          />
        ),
        description: profileLine(account, true),
        ...(headStatus ? { status: headStatus } : {}),
        titleAction: checkedAt ? (
          <Tooltip content={checkedAt}>{checkNow}</Tooltip>
        ) : (
          checkNow
        ),
        ...(problem
          ? {
              banner: (
                <SettingsBanner
                  title={problem.title}
                  description={problem.description}
                  {...(problem.fix
                    ? {
                        action: (
                          <Button
                            className={settingsCompactButtonClassName}
                            hierarchy="secondary-gray"
                            onPress={() => fixProfile(account)}
                            size="medium"
                          >
                            {fixLabel(account)}
                          </Button>
                        ),
                      }
                    : {})}
                />
              ),
            }
          : {}),
        backLabel: back,
        onBack: close,
        // A save that failed says so where the reader made it.
        ...(error
          ? {
              content: (
                <p role="alert" className="text-pretty text-sm text-error-primary">
                  {error}
                </p>
              ),
            }
          : {}),
        sections: [...quotaSection, ...creditsSection, modelsSection, manageSection],
      };
    }

    const account = profileById.get(current.id);
    if (!account || !workspace) return undefined;
    const save = () => {
      const key = current.key.trim();
      if (!key || current.busy) return;
      const requested = generation.current;
      setView({ ...current, busy: true, error: undefined });
      call("models.updateProfile", {
        workspace,
        profile: account.id,
        api_key: key,
      }).then(
        () => {
          if (requested === generation.current) {
            setActionError(undefined);
            settleForm(current, undefined);
          }
        },
        (reason: unknown) => {
          if (requested !== generation.current) return;
          const status = (reason as { status?: number } | null)?.status;
          settleForm(current, {
            ...current,
            busy: false,
            error:
              status === 400 || status === 422
                ? m.settings_providers_key_error({ name: providerName(account) })
                : message(reason),
          });
        }
      );
    };
    return {
      id: `models.replace-key.${account.id}`,
      title: m.settings_providers_replace_key(),
      description: profileName(account),
      backLabel: back,
      onBack: close,
      onSubmit: save,
      actions: (
        <Button
          size="medium"
          disabled={!current.key.trim() || current.busy}
          onPress={save}
        >
          {m.settings_providers_save()}
        </Button>
      ),
      sections: [
        {
          id: "models.replace-key",
          title: "",
          items: [
            nameField(
              "models.replace-key.field",
              m.settings_providers_key(),
              current.key,
              (key) => setView({ ...current, key, error: undefined }),
              {
                error: current.error,
                disabled: current.busy,
                type: "password",
                description: m.settings_providers_key_notice(),
              }
            ),
          ],
        },
      ],
    };
  }
}
