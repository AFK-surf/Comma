import { Button } from "@comma/ui/components/Button";
import { Checkbox } from "@comma/ui/components/checkbox";
import { ChevronDownIcon, ChevronRightSmallIcon } from "@comma/ui/components/icons";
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
import { useEffect, useId, useMemo, useRef, useState } from "react";
import type { BftModelOption, BftSettingsModels } from "./api";
import { messages } from "./messages";
import { AccountsSection } from "./ModelAccounts";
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
  add(data.default_task_model);
  add(data.default_router_model);
  return byKey;
};

const planName = (plan: string) =>
  t.accounts.providers[plan] ?? plan.charAt(0).toUpperCase() + plan.slice(1);

const names = (list: string[]) => list.join(", ");

/**
 * What can serve a choice, in a few words. A pay-per-use choice names the
 * key sources that may serve it; the account pool picks one per request.
 */
const sourceOf = (option: BftModelOption) => {
  switch (option.served_by) {
    case "subscription":
      return t.sources.subscription(names(option.plans.map(planName)));
    case "api_key":
      return t.sources.apiKey(names(option.key_sources));
    case "platform":
      return t.sources.platform;
    default:
      return t.sources.none;
  }
};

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

const vendorIdOf = (option: BftModelOption) => option.vendor ?? "other";

const vendorName = (vendor: string) =>
  vendor === "other"
    ? t.vendors.other
    : (vendorNames[vendor] ?? vendor.charAt(0).toUpperCase() + vendor.slice(1));

// Search ignores case, spaces and punctuation, and splits letters from
// digits, so "gpt6 astra", "astra6" and "sol 6.1" all find their models.
const squash = (text: string) => text.toLowerCase().replace(/[^\p{L}\p{N}]+/gu, "");

const termsOf = (query: string) =>
  query
    .toLowerCase()
    .split(/\s+/)
    .flatMap((word) => squash(word).match(/\p{L}+|\p{N}+/gu) ?? []);

const matches = (option: BftModelOption, terms: string[]) => {
  const text = squash(
    [
      option.label,
      option.vendor ?? "",
      vendorName(vendorIdOf(option)),
      String(option.choice.model ?? ""),
      option.served_by ? sourceOf(option) : "",
      ...option.key_sources,
    ].join(" ")
  );
  return terms.every((term) => text.includes(term));
};

/**
 * What serves a model, under its name, unless its vendor row already says so
 * for all its models. A model of both a subscription and pay-per-use keys is
 * two rows, one per source.
 */
const hintOf = (option: BftModelOption, said: string[]): { hint?: string } => {
  const hint =
    option.served_by === null
      ? option.choice.allow_paid
        ? t.sources.apiKey(names(option.key_sources))
        : undefined
      : sourceOf(option);
  return hint && !(said.length === 1 && said[0] === hint) ? { hint } : {};
};

interface Vendor {
  id: string;
  name: string;
  /** Its models, those an account serves first. */
  options: BftModelOption[];
  /** The keys of the models an account serves. */
  served: string[];
  /** What serves them, in a few words. */
  sources: string[];
}

/** The catalog's models by vendor: vendors an account serves first. */
const vendorsOf = (data: BftSettingsModels): Vendor[] => {
  const known = data.servable_status === "ok";
  const byVendor = new Map<string, BftModelOption[]>();
  for (const option of data.catalog) {
    if (option.choice.kind !== "catalog") continue;
    const id = vendorIdOf(option);
    byVendor.set(id, [...(byVendor.get(id) ?? []), option]);
  }
  const vendors = [...byVendor].map(([id, options]): Vendor => {
    const served = known
      ? options.filter((option) => option.served_by !== null)
      : options;
    return {
      id,
      name: vendorName(id),
      options: known
        ? [...served, ...options.filter((option) => option.served_by === null)]
        : options,
      served: keysOf(served),
      sources: known ? [...new Set(served.map(sourceOf))] : [],
    };
  });
  const rank = (vendor: Vendor) => {
    const at = vendorOrder.indexOf(vendor.id);
    return at < 0 ? vendorOrder.length : at;
  };
  return vendors.toSorted(
    (a, b) =>
      Number(b.served.length > 0) - Number(a.served.length > 0) ||
      rank(a) - rank(b) ||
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
  const [query, setQuery] = useState("");
  const write = useWrite();
  const unavailable = data.catalog_status === "unavailable";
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
  const vendors = useMemo(() => vendorsOf(shown), [shown]);
  const empty = mode === "selected" && allowed.length === 0;
  // While every served model is allowed, the list shows them all checked.
  const checked = useMemo(
    () => (mode === "all" ? vendors.flatMap((vendor) => vendor.served) : allowed),
    [mode, vendors, allowed]
  );

  // Retired Settings addresses land on their section.
  useEffect(() => {
    const section = window.location.hash.slice(1);
    if (section) document.getElementById(section)?.scrollIntoView({ block: "start" });
  }, []);

  // A default no enabled account serves: what runs it stops.
  const unserved = (key: string | null) =>
    data.servable_status === "ok" && key !== null && byKey.get(key)?.served_by === null;

  const choiceOf = (key: string | null) =>
    key === null ? null : (byKey.get(key)?.choice ?? null);

  // Unchecking a model while every served model is allowed starts a list of
  // the ones still checked.
  const toggle = (keys: string[], on: boolean) => {
    setMode("selected");
    setAllowed(
      on
        ? [...checked, ...keys.filter((key) => !checked.includes(key))]
        : checked.filter((key) => !keys.includes(key))
    );
  };

  const setAuto = (on: boolean) => {
    if (on) setMode("all");
    else {
      setAllowed(checked);
      setMode("selected");
    }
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
      }
    );

  return (
    <>
      <AccountsSection
        org={org}
        // An account change changes what serves each model; unsaved choices stay.
        onChange={() => void api.settingsModels(org).then(setData, () => undefined)}
      />
      <FormSection
        action={
          unavailable || data.catalog.length === 0 ? null : (
            <Checkbox
              checked={mode === "all"}
              label={t.autoAllow}
              onChange={(event) => setAuto(event.target.checked)}
              size="sm"
            />
          )
        }
        description={t.allowedHint}
        id="allowed"
        title={t.allowedTitle}
      >
        {unavailable ? (
          <Unavailable />
        ) : data.catalog.length === 0 ? (
          <p className="bft-quiet bft-quiet-inline">{t.catalogEmpty}</p>
        ) : (
          <VendorList
            checked={checked}
            data={data}
            onQuery={setQuery}
            onToggle={toggle}
            query={query}
            vendors={vendors}
          />
        )}
      </FormSection>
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
              key={role}
              onChange={(value) =>
                setDefaults((current) => ({ ...current, [role]: value }))
              }
              role={role}
              unserved={unserved(defaults[role])}
              value={defaults[role]}
            />
          )
        )}
        <FormActions write={write}>
          {empty ? <p className="bft-form-section-note">{t.pickOne}</p> : null}
          <SaveButton
            busy={write.busy}
            disabled={unavailable || empty}
            onPress={submit}
          />
        </FormActions>
      </FormSection>
    </>
  );
}

function VendorList({
  data,
  vendors,
  checked,
  onToggle,
  query,
  onQuery,
}: {
  data: BftSettingsModels;
  vendors: Vendor[];
  checked: string[];
  onToggle: (keys: string[], on: boolean) => void;
  query: string;
  onQuery: (query: string) => void;
}) {
  const [showAll, setShowAll] = useState(false);
  const terms = termsOf(query);
  const searching = terms.length > 0;
  const known = data.servable_status === "ok";
  // A search looks through every vendor and opens those it finds models in.
  const found = searching
    ? vendors.flatMap((vendor) => {
        const options = vendor.options.filter((option) => matches(option, terms));
        return options.length > 0 ? [{ ...vendor, options }] : [];
      })
    : vendors;
  // Vendors no account serves wait behind "More vendors", except a few and
  // any with a model still checked.
  const inView = (vendor: Vendor, index: number) =>
    vendor.served.length > 0 ||
    vendor.options.some((option) => checked.includes(option.key)) ||
    index < vendors.filter((each) => each.served.length > 0).length + lockedInView;
  const listed =
    searching || showAll
      ? found
      : found.filter((vendor, index) => inView(vendor, index));
  const hidden = found.length - listed.length;

  return (
    <div className="bft-vendors">
      {known ? null : <p className="bft-form-section-note">{t.servableUnavailable}</p>}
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
      <ul className="bft-vendor-list">
        <PlatformRow data={data} />
        {listed.map((vendor) => (
          <VendorRow
            checked={checked}
            // A search opens every vendor it finds models in.
            key={`${vendor.id}:${searching ? "search" : "browse"}`}
            locked={known && vendor.served.length === 0}
            onToggle={onToggle}
            open={searching ? true : undefined}
            vendor={vendor}
          />
        ))}
        {searching && found.length === 0 ? (
          <li className="bft-vendor-foot">{t.noMatches}</li>
        ) : null}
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
    </div>
  );
}

/** The platform's own models: listed for what they cost, never allowed or not. */
function PlatformRow({ data }: { data: BftSettingsModels }) {
  const labels = [
    ...new Set(
      [data.platform_defaults.router?.label, data.platform_defaults.task?.label].filter(
        (label): label is string => Boolean(label)
      )
    ),
  ];
  if (labels.length === 0) return null;
  return (
    <li className="bft-vendor">
      <div className="bft-vendor-row">
        <span className="bft-vendor-check" />
        <span className="bft-vendor-logo" />
        <span className="bft-vendor-name">{t.vendors.platform}</span>
        <span className="bft-vendor-meta">
          {[...labels, t.vendors.platformNote].join(" · ")}
        </span>
        <span className="bft-vendor-chevron" />
      </div>
    </li>
  );
}

function VendorRow({
  vendor,
  checked,
  locked,
  onToggle,
  open: forced,
}: {
  vendor: Vendor;
  checked: string[];
  /** No account serves any of its models. */
  locked: boolean;
  onToggle: (keys: string[], on: boolean) => void;
  open: boolean | undefined;
}) {
  const [toggled, setOpen] = useState(false);
  const open = forced ?? toggled;
  const bodyId = useId();
  const keys = vendor.options.map((option) => option.key);
  const selected = keys.filter((key) => checked.includes(key));
  // A model no account serves can only be unchecked.
  const choosable = [...new Set([...vendor.served, ...selected])].filter((key) =>
    keys.includes(key)
  );
  const all = choosable.length > 0 && choosable.every((key) => checked.includes(key));

  return (
    <li className="bft-vendor" data-locked={locked ? true : undefined}>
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
            <span className="bft-vendor-source">
              {locked ? t.vendors.locked : vendor.sources.join(" · ")}
            </span>
          </span>
          <span className="bft-vendor-meta">
            {locked
              ? t.vendors.models(keys.length)
              : t.vendors.count(selected.length, vendor.served.length)}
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
            {vendor.options.map((option) => {
              const on = checked.includes(option.key);
              return (
                <Checkbox
                  checked={on}
                  disabled={!on && !choosable.includes(option.key)}
                  {...hintOf(option, vendor.sources)}
                  key={option.key}
                  label={option.label}
                  onChange={(event) => onToggle([option.key], event.target.checked)}
                  size="sm"
                />
              );
            })}
          </div>
        </ScrollArea>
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
  role,
  value,
  onChange,
  unserved,
  disabled,
  destructive,
  error,
}: {
  data: BftSettingsModels;
  role: Role;
  value: string | null;
  onChange: (value: string | null) => void;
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
  const byVendor = new Map<string, BftModelOption[]>();
  for (const option of offered) {
    const id = vendorIdOf(option);
    byVendor.set(id, [...(byVendor.get(id) ?? []), option]);
  }
  const groups = [...byVendor].toSorted(
    ([a], [b]) =>
      (vendorOrder.indexOf(a) + 1 || vendorOrder.length + 1) -
        (vendorOrder.indexOf(b) + 1 || vendorOrder.length + 1) ||
      vendorName(a).localeCompare(vendorName(b))
  );
  const current =
    value === null ? null : offered.find((option) => option.key === value);
  const platformLabel = t.platformDefault(data.platform_defaults[role]?.label);
  const hint = unserved
    ? t.defaultUnserved[role]
    : offered.length === 0
      ? t.defaultsLocked
      : t.defaultHints[role];

  return (
    <div className="bft-form-field">
      <p className="bft-field-label" id={labelId}>
        {t.defaultLabels[role]}
      </p>
      <MenuTrigger>
        <Button
          aria-describedby={hintId}
          aria-labelledby={labelId}
          className="bft-model-menu-trigger"
          data-destructive={destructive ? true : undefined}
          hierarchy="secondary-gray"
          iconTrailing={<ChevronDownIcon className="size-4" />}
          isDisabled={disabled}
          size="sm"
        >
          <span className="bft-model-menu-value">
            {current ? <ModelVendorIcon vendor={vendorIdOf(current)} /> : null}
            <span className="bft-model-menu-label">
              {current ? current.label : platformLabel}
            </span>
            {current && known ? (
              <span className="bft-model-menu-source">{sourceOf(current)}</span>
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
              onAction={() => onChange(null)}
              selected={value === null}
              textValue={platformLabel}
            >
              {platformLabel}
            </MenuItem>
            {groups.length > 0 ? <MenuSeparator /> : null}
            {groups.map(([vendor, options]) => (
              <SubmenuTrigger delay={0} key={vendor}>
                <MenuItem
                  icon={<ModelVendorIcon vendor={vendor} />}
                  selected={options.some((option) => option.key === value)}
                  textValue={vendorName(vendor)}
                >
                  {vendorName(vendor)}
                </MenuItem>
                <MenuPopover
                  className="bft-menu-popover"
                  offset={0}
                  placement="right top"
                >
                  <Menu aria-label={vendorName(vendor)}>
                    {options.map((option) => (
                      <MenuItem
                        id={option.key}
                        key={option.key}
                        {...(known ? { note: sourceOf(option) } : {})}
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
            ))}
          </Menu>
        </MenuPopover>
      </MenuTrigger>
      <p
        className="bft-field-hint"
        data-warning={unserved ? true : undefined}
        id={hintId}
      >
        {hint}
      </p>
      <FieldError message={error} />
    </div>
  );
}
