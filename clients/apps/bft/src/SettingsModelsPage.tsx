import { Button } from "@comma/ui/components/Button";
import { Checkbox } from "@comma/ui/components/checkbox";
import {
  ChevronDownIcon,
  ChevronRightSmallIcon,
  PlusSmallIcon,
} from "@comma/ui/components/icons";
import { InputField } from "@comma/ui/components/input";
import {
  Menu,
  MenuItem,
  MenuPopover,
  MenuSeparator,
  MenuTrigger,
  SubmenuTrigger,
} from "@comma/ui/components/menu";
import { ModelVendorIcon } from "@comma/ui/components/model-icons/ModelVendorIcon";
import { ScrollArea } from "@comma/ui/components/scroll-area";
import { Toggle } from "@comma/ui/components/toggle";
import { useEffect, useId, useMemo, useRef, useState } from "react";
import type { BftModelOption, BftSettingsModels } from "./api";
import { messages } from "./messages";
import { AccountsSection, type AccountStart } from "./ModelAccounts";
import { useApi } from "./resource";
import {
  FieldError,
  FormActions,
  FormSection,
  SaveButton,
  Unavailable,
  useWrite,
} from "./settingsForm";

const t = messages.settings.models;

type Role = "task" | "router";
/** `all` allows every model an account serves, those of accounts added later too. */
type Mode = "all" | "selected";

const fieldOf: Record<Role, "default_task_model" | "default_router_model"> = {
  task: "default_task_model",
  router: "default_router_model",
};

const keysOf = (options: BftModelOption[]) => options.map((option) => option.key);

const defaultsOf = (data: BftSettingsModels): Record<Role, string | null> => ({
  task: data.default_task_model?.key ?? null,
  router: data.default_router_model?.key ?? null,
});

/** Every option the page knows, by key, to send its choice back. */
const optionsByKey = (data: BftSettingsModels) => {
  const byKey = new Map<string, BftModelOption>();
  const add = (option: BftModelOption | null) => {
    if (option && !byKey.has(option.key)) byKey.set(option.key, option);
  };
  data.catalog.forEach(add);
  data.allowed_models.forEach(add);
  data.default_options.task.forEach(add);
  data.default_options.router.forEach(add);
  data.platform_options.task.forEach(add);
  data.platform_options.router.forEach(add);
  add(data.default_task_model);
  add(data.default_router_model);
  return byKey;
};

const planName = (plan: string) =>
  t.accounts.providers[plan] ?? plan.charAt(0).toUpperCase() + plan.slice(1);

const names = (list: string[]) => list.join(", ");

// The catalog's vendor ids, by display name. An unknown id reads as itself.
const vendorNames: Record<string, string> = {
  "ant-ling": "Ant Ling",
  anthropic: "Anthropic",
  deepseek: "DeepSeek",
  glm: "GLM",
  google: "Google",
  kimi: "Kimi",
  meta: "Meta",
  minimax: "MiniMax",
  mistral: "Mistral",
  nvidia: "NVIDIA",
  openai: "OpenAI",
  qwen: "Qwen",
  xai: "xAI",
  xiaomi: "Xiaomi",
};

// Vendors an admin looks for first. The rest follow by name.
const vendorOrder = [
  "anthropic",
  "openai",
  "deepseek",
  "google",
  "qwen",
  "kimi",
  "glm",
];

// Vendors no account serves that stay in view before "More vendors".
const lockedInView = 4;

// The way to add an account that unlocks a vendor's models.
const startFor = (vendor: string): AccountStart =>
  vendor === "anthropic" ? "claude" : vendor === "openai" ? "codex" : "key";

const vendorIdOf = (option: BftModelOption) => option.vendor ?? "other";

const vendorName = (vendor: string) =>
  vendor === "other"
    ? t.vendors.other
    : (vendorNames[vendor] ?? vendor.charAt(0).toUpperCase() + vendor.slice(1));

const vendorRank = (vendor: string) => {
  const at = vendorOrder.indexOf(vendor);
  return at < 0 ? vendorOrder.length : at;
};

// Search ignores case, spaces and punctuation, and splits letters from
// digits, so "gpt6 astra", "astra6" and "sol 6.1" all find their models.
const squash = (text: string) => text.toLowerCase().replace(/[^\p{L}\p{N}]+/gu, "");

const termsOf = (query: string) =>
  query
    .toLowerCase()
    .split(/\s+/)
    .flatMap((word) => squash(word).match(/\p{L}+|\p{N}+/gu) ?? []);

/**
 * One model of the catalog, whatever serves it: its subscription choice
 * (`plain`) and its pay-per-use choice (`paid`, `allow_paid`), when the page
 * knows them. The account pool runs a pay-per-use choice on a subscription
 * first, then on an API key, request by request.
 */
interface Model {
  /** Its choices' key without `+paid`. */
  id: string;
  label: string;
  vendor: string;
  plain?: BftModelOption;
  paid?: BftModelOption;
  options: BftModelOption[];
  /** A subscription serves it. */
  subscription: boolean;
  /** An API key serves it. */
  keys: boolean;
  /** The plans of the subscriptions that serve it. */
  plans: string[];
  /** The sources of the keys that serve it. */
  keySources: string[];
}

const baseKey = (key: string) => key.replace("+paid", "");

/** The catalog's choices by model. Unknown servability counts as served. */
const modelsOf = (options: BftModelOption[], known: boolean): Model[] => {
  const byId = new Map<string, BftModelOption[]>();
  for (const option of options) {
    if (option.choice.kind !== "catalog") continue;
    const id = baseKey(option.key);
    byId.set(id, [...(byId.get(id) ?? []), option]);
  }
  return [...byId].map(([id, choices]) => {
    const paid = choices.find((option) => option.choice.allow_paid === true);
    const plain = choices.find((option) => option.choice.allow_paid !== true);
    const first = plain ?? paid ?? (choices[0] as BftModelOption);
    // A subscription serves both choices of its model; a key only the paid one.
    const subscription = choices.find((option) => option.served_by === "subscription");
    return {
      id,
      label: first.label,
      vendor: vendorIdOf(first),
      ...(plain ? { plain } : {}),
      ...(paid ? { paid } : {}),
      options: choices,
      subscription: known ? subscription !== undefined : Boolean(plain),
      keys: known ? paid?.served_by === "api_key" : Boolean(paid),
      plans: subscription?.plans ?? [],
      keySources: [...new Set(choices.flatMap((option) => option.key_sources))],
    };
  });
};

const servedModel = (model: Model) => model.subscription || model.keys;

/**
 * A subscription serves the model and the page knows both of its choices, so
 * the switch decides which one allows it. A pay-per-use choice stays served
 * by the subscription after the last key goes, so the switch stays too.
 */
const dual = (model: Model) =>
  model.subscription && model.plain !== undefined && model.paid !== undefined;

/**
 * The choice that allows `model`: pay-per-use when it has no subscription
 * choice, or when a subscription serves it too and may hand over to a key
 * once used up (`fallback`); the subscription choice otherwise.
 */
const choiceKey = (model: Model, fallback: boolean) => {
  if (!model.plain) return (model.paid ?? (model.options[0] as BftModelOption)).key;
  if (!model.paid) return model.plain.key;
  return fallback || !model.subscription ? model.paid.key : model.plain.key;
};

/**
 * How a model runs, in the same words wherever the page says it: on the
 * subscription first, then on a key (`paid`, the pay-per-use choice of a
 * model both serve); on the subscription only; or pay-per-use.
 */
const routeOf = (model: Model, paid: boolean, fallback: boolean) => {
  const plan = names(model.plans.map(planName));
  const keys = names(model.keySources);
  if (model.subscription && model.keys)
    return paid ? t.routes.fallback(keys) : t.routes.subscription(plan);
  if (model.subscription)
    return fallback ? t.routes.subscriptionOnly(plan) : t.routes.subscription(plan);
  if (model.keys || (model.paid && keys)) return t.routes.paid(keys);
  return t.routes.none;
};

/** What serves a vendor's models, in a few words. */
const vendorRoute = (models: Model[], fallback: boolean) => {
  const plans = [
    ...new Set(models.filter((m) => m.subscription).flatMap((m) => m.plans)),
  ];
  const keyOnly = models.filter((model) => model.keys && !model.subscription);
  const keys = [...new Set(keyOnly.flatMap((model) => model.keySources))];
  const handsOver =
    fallback && models.some((model) => model.subscription && model.keys);
  return [
    ...(plans.length > 0
      ? [
          [
            t.routes.subscription(names(plans.map(planName))),
            handsOver ? t.routes.canFallback : "",
          ]
            .filter(Boolean)
            .join(" · "),
        ]
      : []),
    ...(keys.length > 0 ? [t.routes.paid(names(keys))] : []),
  ].join(" · ");
};

const matches = (model: Model, terms: string[]) => {
  const text = squash(
    [
      model.label,
      model.vendor,
      vendorName(model.vendor),
      String(model.options[0]?.choice.model ?? ""),
      ...model.plans.map(planName),
      ...model.keySources,
    ].join(" ")
  );
  return terms.every((term) => text.includes(term));
};

interface Vendor {
  id: string;
  name: string;
  /** Its models, those an account serves first. */
  models: Model[];
  /** How many an account serves. */
  served: number;
}

/** Models by vendor, in the order an admin looks for them. */
const vendorsOf = (models: Model[]): Vendor[] => {
  const byVendor = new Map<string, Model[]>();
  for (const model of models)
    byVendor.set(model.vendor, [...(byVendor.get(model.vendor) ?? []), model]);
  return [...byVendor]
    .map(([id, all]): Vendor => {
      const served = all.filter(servedModel);
      return {
        id,
        name: vendorName(id),
        models: [...served, ...all.filter((model) => !servedModel(model))],
        served: served.length,
      };
    })
    .toSorted(
      (a, b) =>
        vendorRank(a.id) - vendorRank(b.id) ||
        Number(a.id === "other") - Number(b.id === "other") ||
        a.name.localeCompare(b.name)
    );
};

export function SettingsModelsPage({
  org,
  data: initial,
}: {
  org: string;
  data: BftSettingsModels;
}) {
  const api = useApi();
  const [data, setData] = useState(initial);
  const [allowed, setAllowed] = useState(() => keysOf(data.allowed_models));
  const [mode, setMode] = useState<Mode>(() =>
    data.allowed_models.length > 0 ? "selected" : "all"
  );
  const [defaults, setDefaults] = useState(() => defaultsOf(data));
  const [fallback, setFallbackState] = useState(() => data.pay_per_use_fallback);
  const [query, setQuery] = useState("");
  const opener = useRef<((start: AccountStart) => void) | null>(null);
  const write = useWrite();
  const unavailable = data.catalog_status === "unavailable";
  const known = data.servable_status === "ok";
  // Every choice the page has shown. A choice the server stops offering, such
  // as one whose only key was disabled, keeps its data while it is selected:
  // it is listed as one no account serves, can be unselected, and is saved as
  // it is.
  const seen = useRef(new Map<string, BftModelOption>());
  const shown = useMemo(() => {
    const offered = optionsByKey(data);
    offered.forEach((option, key) => seen.current.set(key, option));
    const kept = [...new Set([...allowed, defaults.task, defaults.router])].flatMap(
      (key) => {
        const option = key && !offered.has(key) ? seen.current.get(key) : undefined;
        return option ? [{ ...option, served_by: null, plans: [] }] : [];
      }
    );
    return kept.length === 0
      ? data
      : {
          ...data,
          catalog: [...data.catalog, ...kept],
          default_options: {
            router: [...data.default_options.router, ...kept],
            task: [...data.default_options.task, ...kept],
          },
        };
  }, [data, allowed, defaults]);
  const byKey = useMemo(() => optionsByKey(shown), [shown]);
  const models = useMemo(() => modelsOf([...byKey.values()], known), [byKey, known]);
  const modelOf = useMemo(() => {
    const byOption = new Map<string, Model>();
    for (const model of models)
      for (const option of model.options) byOption.set(option.key, model);
    return byOption;
  }, [models]);
  const vendors = useMemo(() => vendorsOf(models), [models]);
  const servedCount = models.filter(servedModel).length;
  const empty = mode === "selected" && allowed.length === 0;
  // While every served model is allowed, the list shows them all checked.
  const checked = useMemo(
    () =>
      mode === "all"
        ? models.filter(servedModel).map((model) => choiceKey(model, fallback))
        : allowed,
    [mode, models, allowed, fallback]
  );
  const isOn = (model: Model) => model.options.some(({ key }) => checked.includes(key));
  // The switch matters only for a model a subscription and a key both serve,
  // or one whose stored pay-per-use choice now runs on its subscription.
  const switchable =
    fallback || models.some((model) => model.subscription && model.keys);

  // Retired Settings addresses land on their section.
  useEffect(() => {
    const section = window.location.hash.slice(1);
    if (section) document.getElementById(section)?.scrollIntoView({ block: "start" });
  }, []);

  // A default no enabled account serves: what runs it stops.
  const unserved = (key: string | null) =>
    known && key !== null && byKey.get(key)?.served_by === null;

  const choiceOf = (key: string | null) =>
    key === null ? null : (byKey.get(key)?.choice ?? null);

  // Unchecking a model while every served model is allowed starts a list of
  // the ones still checked.
  const toggle = (picked: Model[], on: boolean) => {
    const keys = new Set(
      picked.flatMap((model) => model.options.map(({ key }) => key))
    );
    const rest = checked.filter((key) => !keys.has(key));
    setMode("selected");
    setAllowed(
      on ? [...rest, ...picked.map((model) => choiceKey(model, fallback))] : rest
    );
  };

  // The stored choices of a model the switch decides follow it. An empty
  // list stays empty: it allows both choices of every model.
  const setFallback = (on: boolean) => {
    const follow = (key: string) => {
      const model = modelOf.get(key);
      return model && dual(model) ? choiceKey(model, on) : key;
    };
    setFallbackState(on);
    setAllowed((current) => [...new Set(current.map(follow))]);
    setDefaults((current) => ({
      task: current.task && follow(current.task),
      router: current.router && follow(current.router),
    }));
  };

  const submit = () =>
    write.run(
      () =>
        api.updateSettingsModels(org, {
          allowed_models:
            mode === "all"
              ? []
              : allowed.flatMap((key) => {
                  const choice = byKey.get(key)?.choice;
                  return choice ? [choice] : [];
                }),
          default_task_model: choiceOf(defaults.task),
          pay_per_use_fallback: fallback,
          // New Routers take the platform Router; the server keeps this one.
          ...(data.platform_router
            ? {}
            : { default_router_model: choiceOf(defaults.router) }),
        }),
      (next) => {
        setData(next);
        setAllowed(keysOf(next.allowed_models));
        setMode(next.allowed_models.length > 0 ? "selected" : "all");
        setDefaults(defaultsOf(next));
        setFallbackState(next.pay_per_use_fallback);
      }
    );

  const servedVendors = vendors.filter((vendor) => vendor.served > 0);

  return (
    <>
      <AccountsSection
        footer={
          switchable ? (
            <div className="bft-model-fallback">
              <span className="bft-model-fallback-text">
                <span className="bft-model-fallback-title">{t.fallback}</span>
                <span className="bft-model-fallback-hint">{t.fallbackHint}</span>
              </span>
              <Toggle
                aria-label={t.fallback}
                checked={fallback}
                disabled={unavailable}
                onChange={(event) => setFallback(event.target.checked)}
                size="sm"
              />
            </div>
          ) : null
        }
        // An account change changes what serves each model; unsaved choices stay.
        onChange={() => void api.settingsModels(org).then(setData, () => undefined)}
        opener={opener}
        org={org}
      />
      <FormSection description={t.defaultsHint} title={t.defaultsTitle}>
        {(["task", "router"] as const).map((role) =>
          role === "router" && data.platform_router ? (
            <div className="bft-form-field" key={role}>
              <p className="bft-field-label">{t.defaultLabels.router}</p>
              <p className="bft-quiet bft-quiet-inline">
                {t.platformRouter(data.platform_router.label)}
              </p>
            </div>
          ) : (
            <DefaultModelField
              data={shown}
              destructive={Boolean(write.fields[fieldOf[role]])}
              disabled={unavailable}
              error={write.fields[fieldOf[role]]}
              fallback={fallback}
              key={role}
              locked={role === "task" && known && servedCount === 0}
              modelOf={modelOf}
              onChange={(value) =>
                setDefaults((current) => ({ ...current, [role]: value }))
              }
              optionOf={byKey}
              role={role}
              unserved={unserved(defaults[role])}
              value={defaults[role]}
            />
          )
        )}
      </FormSection>
      <FormSection
        action={
          unavailable || servedCount === 0 ? null : mode === "all" ? (
            <span className="bft-model-scope">{t.openAll(servedCount)}</span>
          ) : (
            <span className="bft-model-scope">
              {t.picked(
                models.filter((model) => servedModel(model) && isOn(model)).length,
                servedCount
              )}
              <Button
                hierarchy="link-color"
                onPress={() => setMode("all")}
                size="small"
              >
                {t.restoreAll}
              </Button>
            </span>
          )
        }
        description={servedCount === 0 ? t.allowedHintEmpty : t.allowedHint}
        id="allowed"
        title={t.allowedTitle}
      >
        {unavailable ? (
          <Unavailable />
        ) : data.catalog.length === 0 ? (
          <p className="bft-quiet bft-quiet-inline">{t.catalogEmpty}</p>
        ) : (
          <ModelLists
            data={data}
            fallback={fallback}
            isOn={isOn}
            onAdd={(vendor) => opener.current?.(startFor(vendor))}
            onQuery={setQuery}
            onToggle={toggle}
            query={query}
            servedVendors={servedVendors}
            vendors={vendors}
          />
        )}
      </FormSection>
      <FormActions write={write}>
        <p className="bft-form-section-note">{empty ? t.pickOne : t.saveNote}</p>
        <SaveButton
          busy={write.busy}
          disabled={unavailable || empty}
          label={t.saveLabel}
          onPress={submit}
        />
      </FormActions>
    </>
  );
}

function ModelLists({
  data,
  vendors,
  servedVendors,
  isOn,
  fallback,
  onToggle,
  onAdd,
  query,
  onQuery,
}: {
  data: BftSettingsModels;
  vendors: Vendor[];
  servedVendors: Vendor[];
  isOn: (model: Model) => boolean;
  fallback: boolean;
  onToggle: (models: Model[], on: boolean) => void;
  onAdd: (vendor: string) => void;
  query: string;
  onQuery: (query: string) => void;
}) {
  const [showAll, setShowAll] = useState(false);
  const terms = termsOf(query);
  const searching = terms.length > 0;
  const known = data.servable_status === "ok";
  // A search looks through every vendor and opens those it finds models in.
  const find = (list: Vendor[]) =>
    searching
      ? list.flatMap((vendor) => {
          const models = vendor.models.filter((model) => matches(model, terms));
          return models.length > 0 ? [{ ...vendor, models }] : [];
        })
      : list;
  // A vendor with a model still checked stays among the unlocked ones.
  const open = known
    ? vendors.filter((vendor) => vendor.served > 0 || vendor.models.some(isOn))
    : vendors;
  const unlocked = find(open);
  const lockedAll = find(vendors.filter((vendor) => !open.includes(vendor)));
  const locked = searching || showAll ? lockedAll : lockedAll.slice(0, lockedInView);
  const hidden = lockedAll.length - locked.length;
  const platform = [
    ...new Set(
      [data.platform_defaults.router?.label, data.platform_defaults.task?.label].filter(
        (label): label is string => Boolean(label)
      )
    ),
  ];

  return (
    <div className="bft-vendors">
      {known ? null : <p className="bft-form-section-note">{t.servableUnavailable}</p>}
      {servedVendors.length > 0 || !known ? (
        <InputField
          aria-label={t.filter}
          autoComplete="off"
          fieldSize="sm"
          onChange={(event) => onQuery(event.target.value)}
          placeholder={t.filterHint}
          type="search"
          value={query}
          wrapperClassName="bft-model-filter"
        />
      ) : null}
      {unlocked.length > 0 ? (
        <ul className="bft-vendor-list">
          {unlocked.map((vendor) => (
            <VendorRow
              fallback={fallback}
              isOn={isOn}
              // A search opens every vendor it finds models in.
              key={`${vendor.id}:${searching ? "search" : "browse"}`}
              onToggle={onToggle}
              open={searching ? true : undefined}
              vendor={vendor}
            />
          ))}
        </ul>
      ) : null}
      {searching && unlocked.length === 0 && lockedAll.length === 0 ? (
        <p className="bft-quiet bft-quiet-inline">{t.noMatches}</p>
      ) : null}
      {platform.length > 0 ? (
        <div className="bft-model-platform">
          <span>
            <strong>{t.vendors.platform}</strong> ·{" "}
            {t.vendors.platformBody(platform.join(", "))}
          </span>
          <span className="bft-model-platform-note">{t.vendors.platformNote}</span>
        </div>
      ) : null}
      {lockedAll.length > 0 ? (
        <>
          <p className="bft-vendor-group-title">{t.vendors.lockedTitle}</p>
          <ul className="bft-vendor-list">
            {locked.map((vendor) => (
              <LockedVendorRow
                key={`${vendor.id}:${searching ? "search" : "browse"}`}
                onAdd={() => onAdd(vendor.id)}
                open={searching ? true : undefined}
                vendor={vendor}
              />
            ))}
            {!searching && (hidden > 0 || showAll) ? (
              <li className="bft-vendor-foot">
                <button
                  className="bft-link-button"
                  onClick={() => setShowAll((value) => !value)}
                  type="button"
                >
                  {showAll ? t.vendors.fewer : t.vendors.more(hidden)}
                </button>
              </li>
            ) : null}
          </ul>
        </>
      ) : null}
    </div>
  );
}

function VendorRow({
  vendor,
  isOn,
  fallback,
  onToggle,
  open: forced,
}: {
  vendor: Vendor;
  isOn: (model: Model) => boolean;
  fallback: boolean;
  onToggle: (models: Model[], on: boolean) => void;
  open: boolean | undefined;
}) {
  const [toggled, setOpen] = useState(false);
  const open = forced ?? toggled;
  const bodyId = useId();
  const selected = vendor.models.filter(isOn);
  // A model no account serves can only be unchecked.
  const choosable = vendor.models.filter((model) => servedModel(model) || isOn(model));
  const all = choosable.length > 0 && choosable.every(isOn);
  const served = vendor.models.filter(servedModel);

  return (
    <li className="bft-vendor">
      <div className="bft-vendor-row" data-open={open ? true : undefined}>
        <span className="bft-vendor-check">
          <Checkbox
            aria-label={t.vendors.selectAll(vendor.name)}
            checked={all}
            disabled={choosable.length === 0}
            indeterminate={!all && selected.length > 0}
            onChange={(event) => onToggle(choosable, event.target.checked)}
            size="sm"
          />
        </span>
        <button
          aria-controls={bodyId}
          aria-expanded={open}
          aria-label={
            open ? t.vendors.collapse(vendor.name) : t.vendors.expand(vendor.name)
          }
          className="bft-vendor-toggle"
          onClick={() => setOpen(!open)}
          type="button"
        >
          <span className="bft-vendor-logo">
            <ModelVendorIcon vendor={vendor.id} />
          </span>
          <span className="bft-vendor-name">
            {vendor.name}
            <span className="bft-vendor-source">{vendorRoute(served, fallback)}</span>
          </span>
          <span className="bft-vendor-meta">
            {t.vendors.count(selected.length, served.length)}
          </span>
          <span className="bft-vendor-chevron" data-open={open ? true : undefined}>
            <ChevronRightSmallIcon />
          </span>
        </button>
      </div>
      {open ? (
        <ScrollArea
          edgeEffect="none"
          orientation="vertical"
          scrollbarVisibility="hover"
          viewportClassName="bft-vendor-models-viewport"
        >
          <div className="bft-vendor-models" id={bodyId}>
            {vendor.models.map((model) => {
              const on = isOn(model);
              return (
                <div className="bft-vendor-model" key={model.id}>
                  <Checkbox
                    checked={on}
                    disabled={!on && !servedModel(model)}
                    label={model.label}
                    onChange={(event) => onToggle([model], event.target.checked)}
                    size="sm"
                  />
                  <span className="bft-vendor-model-route">
                    {routeOf(model, fallback, fallback)}
                  </span>
                </div>
              );
            })}
          </div>
        </ScrollArea>
      ) : null}
    </li>
  );
}

/** A vendor no account serves: its models to preview and a way to unlock them. */
function LockedVendorRow({
  vendor,
  onAdd,
  open: forced,
}: {
  vendor: Vendor;
  onAdd: () => void;
  open: boolean | undefined;
}) {
  const [toggled, setOpen] = useState(false);
  const open = forced ?? toggled;
  const bodyId = useId();
  const needs = t.vendors.needs[vendor.id] ?? t.vendors.needs.key;

  return (
    <li className="bft-vendor" data-locked>
      <div
        className="bft-vendor-row bft-vendor-row-locked"
        data-open={open ? true : undefined}
      >
        <button
          aria-controls={bodyId}
          aria-expanded={open}
          aria-label={
            open ? t.vendors.collapse(vendor.name) : t.vendors.expand(vendor.name)
          }
          className="bft-vendor-toggle bft-vendor-toggle-locked"
          onClick={() => setOpen(!open)}
          type="button"
        >
          <span className="bft-vendor-logo">
            <ModelVendorIcon vendor={vendor.id} />
          </span>
          <span className="bft-vendor-name">
            {vendor.name}
            <span className="bft-vendor-source">
              {t.vendors.models(vendor.models.length)}
            </span>
          </span>
        </button>
        <Button
          aria-label={t.vendors.addFor(vendor.name)}
          hierarchy="link-color"
          iconLeading={<PlusSmallIcon />}
          onPress={onAdd}
          size="small"
        >
          {t.vendors.add}
        </Button>
        <span className="bft-vendor-chevron" data-open={open ? true : undefined}>
          <ChevronRightSmallIcon />
        </span>
      </div>
      {open ? (
        <ul className="bft-vendor-preview" id={bodyId}>
          {vendor.models.map((model) => (
            <li key={model.id}>
              <span>{model.label}</span>
              <span className="bft-vendor-model-route">{needs}</span>
            </li>
          ))}
        </ul>
      ) : null}
    </li>
  );
}

/**
 * A role's default model: the platform first, then each vendor's models an
 * account serves in a submenu, and the current choice even when nothing
 * serves it any more.
 */
function DefaultModelField({
  data,
  fallback,
  modelOf,
  optionOf,
  role,
  value,
  onChange,
  locked,
  unserved,
  disabled,
  destructive,
  error,
}: {
  data: BftSettingsModels;
  /** Whether pay-per-use takes over a used-up subscription. */
  fallback: boolean;
  /**
   * The page's model of each choice and each choice by key. With an allowed
   * list the server offers only its stored choices, and the switch can turn a
   * default into the model's other choice.
   */
  modelOf: Map<string, Model>;
  optionOf: Map<string, BftModelOption>;
  role: Role;
  value: string | null;
  onChange: (value: string | null) => void;
  /** No account serves a model yet: say how to get more. */
  locked: boolean;
  unserved: boolean;
  disabled: boolean;
  destructive: boolean;
  error: string | undefined;
}) {
  const labelId = useId();
  const hintId = useId();
  const known = data.servable_status === "ok";
  const offered = data.default_options[role].filter(
    (option) =>
      option.choice.kind !== "platform" &&
      (!known || option.served_by !== null || option.key === value)
  );
  // One row per model: choosing it stores the choice the switch says.
  const models = [
    ...new Set(
      offered.flatMap((option) => {
        const model = modelOf.get(option.key);
        return model ? [model] : [];
      })
    ),
  ];
  const byVendor = new Map<string, Model[]>();
  for (const model of models)
    byVendor.set(model.vendor, [...(byVendor.get(model.vendor) ?? []), model]);
  const groups = [...byVendor].toSorted(
    ([a], [b]) =>
      vendorRank(a) - vendorRank(b) || vendorName(a).localeCompare(vendorName(b))
  );
  const platformOptions = data.platform_options[role].toSorted(
    (a, b) =>
      vendorRank(vendorIdOf(a)) - vendorRank(vendorIdOf(b)) ||
      a.label.localeCompare(b.label)
  );
  const current = value === null ? undefined : optionOf.get(value);
  const currentModel = value === null ? undefined : modelOf.get(value);
  const isPlatformChoice = current?.choice.kind === "platform";
  const platformLabel = t.platformDefault(data.platform_defaults[role]?.label);
  const hint = unserved ? t.defaultUnserved[role] : locked ? t.defaultsLocked : null;
  const route = isPlatformChoice
    ? known && current.served_by === null
      ? t.routes.none
      : t.routes.platformApi
    : currentModel
      ? routeOf(currentModel, current?.choice.allow_paid === true, fallback)
      : current
        ? t.routes.none
        : t.routes.platform;

  return (
    <div className="bft-form-field">
      <p className="bft-field-label" id={labelId}>
        {t.defaultLabels[role]}
      </p>
      <MenuTrigger>
        <Button
          aria-labelledby={labelId}
          {...(hint ? { "aria-describedby": hintId } : {})}
          className="bft-model-menu-trigger"
          data-destructive={destructive ? true : undefined}
          hierarchy="secondary-gray"
          iconTrailing={<ChevronDownIcon className="size-4" />}
          isDisabled={disabled}
          size="medium"
        >
          <span className="bft-model-menu-value">
            {current ? <ModelVendorIcon vendor={vendorIdOf(current)} /> : null}
            <span className="bft-model-menu-label">
              {current ? current.label : platformLabel}
            </span>
            {known || !current ? (
              <span className="bft-model-menu-source">{route}</span>
            ) : null}
          </span>
        </Button>
        <MenuPopover
          className="bft-menu-popover"
          closeSubmenusOnPointerLeave
          placement="bottom start"
        >
          <Menu aria-label={t.defaultLabels[role]}>
            <MenuItem
              id="platform"
              note={t.routes.platform}
              onAction={() => onChange(null)}
              selected={value === null}
              textValue={platformLabel}
            >
              {platformLabel}
            </MenuItem>
            {platformOptions.length > 0 ? (
              <SubmenuTrigger delay={0}>
                <MenuItem selected={isPlatformChoice} textValue={t.platformProvided}>
                  {t.platformProvided}
                </MenuItem>
                <MenuPopover
                  className="bft-menu-popover bft-model-submenu"
                  offset={0}
                  placement="right top"
                >
                  <Menu aria-label={t.platformProvided}>
                    {platformOptions.map((option) => (
                      <MenuItem
                        icon={<ModelVendorIcon vendor={vendorIdOf(option)} />}
                        id={option.key}
                        key={option.key}
                        note={t.routes.platformApi}
                        onAction={() => onChange(option.key)}
                        selected={option.key === value}
                        textValue={option.label}
                      >
                        {option.label}
                      </MenuItem>
                    ))}
                  </Menu>
                </MenuPopover>
              </SubmenuTrigger>
            ) : null}
            {groups.length > 0 ? <MenuSeparator /> : null}
            {groups.map(([vendor, vendorModels]) => (
              <SubmenuTrigger delay={0} key={vendor}>
                <MenuItem
                  icon={<ModelVendorIcon vendor={vendor} />}
                  selected={
                    currentModel !== undefined && vendorModels.includes(currentModel)
                  }
                  textValue={vendorName(vendor)}
                >
                  {vendorName(vendor)}
                </MenuItem>
                <MenuPopover
                  className="bft-menu-popover bft-model-submenu"
                  offset={0}
                  placement="right top"
                >
                  <Menu aria-label={vendorName(vendor)}>
                    {vendorModels.map((model) => (
                      <MenuItem
                        id={model.id}
                        key={model.id}
                        {...(known ? { note: routeOf(model, fallback, fallback) } : {})}
                        onAction={() => onChange(choiceKey(model, fallback))}
                        selected={model === currentModel}
                        textValue={model.label}
                      >
                        {model.label}
                      </MenuItem>
                    ))}
                  </Menu>
                </MenuPopover>
              </SubmenuTrigger>
            ))}
          </Menu>
        </MenuPopover>
      </MenuTrigger>
      {hint ? (
        <p
          className="bft-field-hint"
          data-warning={unserved ? true : undefined}
          id={hintId}
        >
          {hint}
        </p>
      ) : null}
      <FieldError message={error} />
    </div>
  );
}
