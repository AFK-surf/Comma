import { useId, useLayoutEffect, useRef, useState, type ReactNode } from "react";
import {
  Button as AriaButton,
  Dialog as AriaDialog,
  DialogTrigger,
} from "react-aria-components";
import { Button } from "../Button";
import { settingsCompactButtonClassName } from "../settings-panel/SettingsPanel";
import { ChevronDownIcon, ChevronRightSmallIcon, PlusSmallIcon } from "../icons";
import { LoadingIndicator } from "../LoadingIndicator";
import { MenuPopover } from "../menu";
import { ScrollArea } from "../scroll-area";
import { Toggle } from "../toggle";
import { cx } from "../utils";
import { spacing } from "../../tokens";

export interface ModelPickerModel {
  id: string;
  name: string;
  /** The line it belongs to, such as "Opus"; models are listed under it. */
  family?: string;
  icon: ReactNode;
  efforts: readonly string[];
}

export interface ModelPickerAccount {
  id: string;
  name: string;
  icon?: ReactNode;
  /** A short state, such as what quota is left. */
  note?: string;
  tone?: "default" | "warning";
}

export interface ModelPickerValue {
  /** `null` is the built-in model. */
  model: string | null;
  /** `null` is the model's default effort. */
  effort: string | null;
  /** `null` lets the system choose the account. */
  profile: string | null;
  /** With an automatic account: may it use pay-per-use keys. */
  allowPaid: boolean;
}

export interface ModelPickerLabels {
  models: string;
  search: string;
  noMatch: string;
  effort: string;
  defaultEffort: string;
  account: string;
  auto: string;
  autoNote: string;
  allowPaid: string;
  allowPaidHint: string;
  /** Says the panel turned pay-per-use on because only API keys serve the model. */
  allowPaidAuto: string;
}

export interface ModelPickerProps {
  /** Names the trigger and its panel. */
  label: string;
  value: ModelPickerValue;
  /** The first choice in the list and the trigger's name while it is chosen. Omit where it is no choice. */
  builtin?: { label: string; icon: ReactNode };
  /**
   * An action button opens the panel instead of the current choice, as a picker that adds a model to a list does
   * ("Add model"). `loading` names the busy state while the models still arrive.
   */
  trigger?: { label: string; icon: ReactNode; loading?: string };
  /** `fixed` gives the trigger the settings column's width, so pickers down a card line up. */
  width?: "content" | "fixed";
  /** Names a current choice that is not among `models`, such as an older setting. */
  currentLabel?: string;
  /** Marks that choice's maker; the built-in's mark would misname it. */
  currentIcon?: ReactNode;
  models: readonly ModelPickerModel[];
  /** Profiles that can serve a model, in the order to offer them. */
  accountsFor: (model: string) => readonly ModelPickerAccount[];
  labels: ModelPickerLabels;
  disabled?: boolean;
  /** Off when the model runs on its own sign-in, so there is no account to choose. */
  chooseAccount?: boolean;
  /**
   * Whether only pay-per-use keys serve a model. Picking such a model with an
   * automatic account turns pay-per-use on, since nothing else can run it.
   */
  paidOnly?: (model: string) => boolean;
  /** Secondary action in the model list (for example, adding a profile). */
  action?: { label: string; onPress: () => void };
  /** Each choice takes effect at once. */
  onChange: (value: ModelPickerValue) => void;
}

const optionClass = (selected: boolean) =>
  cx(
    "flex w-full min-w-0 cursor-pointer items-center gap-sm rounded-md px-md py-xs text-left text-sm text-primary outline-none",
    "hover:bg-secondary focus-visible:bg-secondary",
    selected && "bg-secondary font-medium"
  );

/**
 * One way to choose what an Agent runs: the model, how hard it thinks and
 * which account runs it, side by side in one panel. Each choice takes effect
 * as it is made.
 */
export function ModelPicker({
  label,
  value,
  builtin,
  trigger,
  width = "content",
  currentLabel,
  currentIcon,
  models,
  accountsFor,
  labels,
  disabled,
  chooseAccount = true,
  paidOnly,
  action,
  onChange,
}: ModelPickerProps) {
  const valueId = useId();
  const [open, setOpen] = useState(false);
  const [draft, setDraft] = useState(value);
  const [filter, setFilter] = useState("");
  const [accountsOpen, setAccountsOpen] = useState(false);
  const accountButton = useRef<HTMLButtonElement>(null);
  const accountChosen = useRef(false);
  // Whether the panel, not the member, turned pay-per-use on: picking a
  // model only an API key serves does so and says so under the account row.
  // Picking another model undoes it; the member's own switch or key keeps it.
  const [autoPaid, setAutoPaid] = useState(false);
  // Choosing an account closes its panel and puts focus back on the Account
  // button in the same commit. The panel's own restore waits a frame, and
  // until then focus rests on the page, where an enclosing dialog may take it.
  useLayoutEffect(() => {
    if (accountsOpen || !accountChosen.current) return;
    accountChosen.current = false;
    accountButton.current?.focus();
  }, [accountsOpen]);

  const current = models.find((model) => model.id === value.model);
  const chosen = models.find((model) => model.id === draft.model);
  const accounts = draft.model ? accountsFor(draft.model) : [];
  const account = accounts.find((entry) => entry.id === draft.profile);
  const valueAccount = value.model
    ? accountsFor(value.model).find((entry) => entry.id === value.profile)
    : undefined;

  const words = filter.trim().toLowerCase();
  const listed = models.filter(
    (model) =>
      !words || model.name.toLowerCase().includes(words) || model.id.includes(words)
  );
  const families = new Map<string, ModelPickerModel[]>();
  for (const model of listed) {
    const family = model.family ?? model.name;
    families.set(family, [...(families.get(family) ?? []), model]);
  }

  // A new model waits for its effort before anything is saved; an effort,
  // or an account for the model in effect, is saved at once. Closing the
  // panel before an effort is chosen saves the new model at its default
  // effort, so the choice the panel showed is the one that holds.
  const [awaitingEffort, setAwaitingEffort] = useState(false);
  const choose = (patch: Partial<ModelPickerValue>) => {
    const next = { ...draft, ...patch };
    if ("allowPaid" in patch || patch.profile) setAutoPaid(false);
    setDraft(next);
    if (!awaitingEffort || "effort" in patch) {
      setAwaitingEffort(false);
      onChange(next);
    }
  };
  const pickModel = (id: string | null) => {
    if (id === draft.model) return;
    const next = models.find((model) => model.id === id);
    // An account the new model cannot use is dropped.
    const profile =
      id && draft.profile && accountsFor(id).some((entry) => entry.id === draft.profile)
        ? draft.profile
        : null;
    const allowed = draft.allowPaid && !autoPaid;
    const auto =
      !allowed && id !== null && profile === null && (paidOnly?.(id) ?? false);
    setAutoPaid(auto);
    const picked = {
      ...draft,
      model: id,
      effort: null,
      profile,
      allowPaid: allowed || auto,
    };
    setDraft(picked);
    if (next && next.efforts.length > 0) {
      setAwaitingEffort(true);
    } else {
      setAwaitingEffort(false);
      onChange(picked);
      // Nothing is left to choose for a model with no efforts and no account.
      if (!chooseAccount) setOpen(false);
    }
  };

  const runAction = () => {
    if (!action) return;
    setAwaitingEffort(false);
    setOpen(false);
    action.onPress();
  };

  return (
    <DialogTrigger
      isOpen={open}
      onOpenChange={(next) => {
        setOpen(next);
        if (!next && awaitingEffort) {
          setAwaitingEffort(false);
          onChange(draft);
        }
        if (next) {
          setAutoPaid(false);
          setDraft(value);
          setAwaitingEffort(false);
          setFilter("");
          setAccountsOpen(false);
        }
      }}
    >
      {trigger ? (
        <Button
          className={settingsCompactButtonClassName}
          data-slot="model-picker-trigger"
          hierarchy="secondary-gray"
          iconLeading={
            trigger.loading ? (
              <LoadingIndicator label={trigger.loading} />
            ) : (
              trigger.icon
            )
          }
          isDisabled={disabled ?? false}
          size="medium"
        >
          {trigger.label}
        </Button>
      ) : (
        <AriaButton
          aria-label={label}
          // The name is the Agent; the current choice is read after it.
          aria-describedby={valueId}
          isDisabled={disabled ?? false}
          data-slot="model-picker-trigger"
          className={cx(
            "comma-settings-dropdown flex h-9 min-w-0 max-w-full cursor-pointer items-center gap-sm rounded-lg bg-primary ps-md pe-sm text-sm text-primary shadow-xs ring-1 ring-primary ring-inset outline-none",
            "hover:bg-primary_hover focus-visible:ring-2 disabled:cursor-not-allowed disabled:opacity-60",
            width === "fixed" && "w-64"
          )}
        >
          {value.model ? (current?.icon ?? currentIcon) : builtin?.icon}
          <span
            id={valueId}
            className={cx(
              "flex min-w-0 items-center gap-sm",
              width === "fixed" && "flex-1"
            )}
          >
            <span className="min-w-0 truncate font-medium">
              {value.model
                ? (current?.name ?? currentLabel ?? value.model)
                : builtin?.label}
            </span>
            {current ? (
              <>
                {/* A model with no effort to choose reads by its name alone. */}
                {current.efforts.length > 0 || value.effort ? (
                  <span className="shrink-0 text-tertiary">
                    {value.effort ?? labels.defaultEffort}
                  </span>
                ) : null}
                {chooseAccount ? (
                  <span className="min-w-0 truncate text-tertiary">
                    {valueAccount?.name ?? labels.auto}
                  </span>
                ) : null}
              </>
            ) : null}
          </span>
          <ChevronDownIcon className="size-4 shrink-0 text-quaternary" />
        </AriaButton>
      )}
      <MenuPopover offset={spacing.xs} placement="bottom end">
        <AriaDialog
          aria-label={label}
          data-slot="model-picker-panel"
          className="flex flex-col rounded-xl bg-popup-secondary p-sm shadow-xs ring-1 ring-primary ring-inset outline-none"
        >
          <div className="flex min-h-0 gap-sm">
            <section
              className="flex w-64 min-w-0 flex-col gap-xs"
              aria-label={labels.models}
            >
              <h4 className="px-md pt-xs text-xs font-medium text-tertiary">
                {labels.models}
              </h4>
              {models.length > 8 ? (
                <input
                  aria-label={labels.search}
                  placeholder={labels.search}
                  value={filter}
                  onChange={(event) => setFilter(event.target.value)}
                  className="mx-xs rounded-md bg-primary px-md py-xs text-sm text-primary ring-1 ring-primary ring-inset outline-none placeholder:text-placeholder focus:ring-2"
                />
              ) : null}
              <ScrollArea className="max-h-80" edgeEffect="mask">
                <div className="flex flex-col gap-xxs">
                  {builtin ? (
                    <button
                      type="button"
                      aria-pressed={draft.model === null}
                      className={optionClass(draft.model === null)}
                      onClick={() => pickModel(null)}
                    >
                      {builtin.icon}
                      <span className="truncate">{builtin.label}</span>
                    </button>
                  ) : null}
                  {[...families].map(([family, members]) => (
                    <fieldset
                      key={family}
                      className="m-0 flex min-w-0 flex-col border-0 p-0"
                    >
                      <legend
                        className={cx(
                          "px-md pt-sm pb-xxs text-xs text-quaternary",
                          families.size < 2 && "sr-only"
                        )}
                      >
                        {family}
                      </legend>
                      {members.map((model) => (
                        <button
                          key={model.id}
                          type="button"
                          aria-pressed={draft.model === model.id}
                          title={model.id}
                          className={optionClass(draft.model === model.id)}
                          onClick={() => pickModel(model.id)}
                        >
                          {model.icon}
                          <span className="truncate">{model.name}</span>
                        </button>
                      ))}
                    </fieldset>
                  ))}
                  {words && listed.length === 0 ? (
                    <p className="px-md py-xs text-xs text-tertiary">
                      {labels.noMatch}
                    </p>
                  ) : null}
                </div>
              </ScrollArea>
              {action ? (
                <div
                  className={cx(
                    "pt-xs",
                    !(chosen && chooseAccount) && "border-t border-secondary"
                  )}
                >
                  <button
                    type="button"
                    className="flex w-full min-w-0 cursor-pointer items-center gap-sm rounded-md px-md py-xs text-left text-sm text-secondary outline-none hover:bg-secondary hover:text-primary focus-visible:bg-secondary focus-visible:text-primary"
                    onClick={runAction}
                  >
                    <PlusSmallIcon className="size-4 shrink-0 text-tertiary" />
                    <span className="truncate">{action.label}</span>
                  </button>
                </div>
              ) : null}
            </section>
            {chosen && chosen.efforts.length > 0 ? (
              <section
                className="flex w-36 flex-col gap-xxs"
                aria-label={labels.effort}
              >
                <h4 className="px-md pt-xs pb-xxs text-xs font-medium text-tertiary">
                  {labels.effort}
                </h4>
                {[null, ...chosen.efforts].map((effort) => (
                  <button
                    key={effort ?? ""}
                    type="button"
                    aria-pressed={!awaitingEffort && draft.effort === effort}
                    className={optionClass(!awaitingEffort && draft.effort === effort)}
                    onClick={() => choose({ effort })}
                  >
                    {effort ?? labels.defaultEffort}
                  </button>
                ))}
              </section>
            ) : null}
          </div>
          {chosen && chooseAccount ? (
            <div className="mt-sm flex items-center gap-sm border-t border-secondary pt-sm">
              <DialogTrigger isOpen={accountsOpen} onOpenChange={setAccountsOpen}>
                <AriaButton
                  ref={accountButton}
                  aria-label={labels.account}
                  className="flex min-w-0 flex-1 cursor-pointer items-center gap-xs rounded-md px-md py-xs text-left text-sm text-secondary outline-none hover:bg-secondary focus-visible:bg-secondary"
                >
                  <span className="text-tertiary">{labels.account}</span>
                  <span className="min-w-0 truncate text-primary">
                    {account?.name ?? labels.auto}
                  </span>
                  <ChevronRightSmallIcon className="size-4 shrink-0 text-quaternary" />
                </AriaButton>
                <MenuPopover offset={spacing.md} placement="right bottom">
                  <AriaDialog
                    aria-label={labels.account}
                    data-slot="model-picker-accounts"
                    className="flex w-72 flex-col gap-xxs rounded-xl bg-popup-secondary p-sm shadow-xs ring-1 ring-primary ring-inset outline-none"
                  >
                    <h4 className="px-md pt-xs pb-xxs text-xs font-medium text-tertiary">
                      {labels.account}
                    </h4>
                    <button
                      type="button"
                      aria-pressed={draft.profile === null}
                      className={cx(
                        optionClass(draft.profile === null),
                        "flex-col items-start"
                      )}
                      onClick={() => choose({ profile: null })}
                    >
                      <span>{labels.auto}</span>
                      <span className="text-xs font-normal text-tertiary">
                        {labels.autoNote}
                      </span>
                    </button>
                    {draft.profile === null ? (
                      <div className="px-md py-xs">
                        <Toggle
                          size="sm"
                          label={labels.allowPaid}
                          checked={draft.allowPaid}
                          onChange={(event) =>
                            choose({ allowPaid: event.target.checked })
                          }
                        />
                        {/* The switch sizes to its label; the hint wraps in the panel. */}
                        <p className="mt-xxs pl-10 text-xs text-pretty text-tertiary">
                          {labels.allowPaidHint}
                        </p>
                      </div>
                    ) : null}
                    {accounts.map((entry) => (
                      <button
                        key={entry.id}
                        type="button"
                        aria-pressed={draft.profile === entry.id}
                        className={optionClass(draft.profile === entry.id)}
                        onClick={() => {
                          choose({ profile: entry.id });
                          accountChosen.current = true;
                          setAccountsOpen(false);
                        }}
                      >
                        {entry.icon}
                        <span className="flex min-w-0 flex-col">
                          <span className="truncate">{entry.name}</span>
                          {entry.note ? (
                            <span
                              className={cx(
                                "truncate text-xs font-normal",
                                entry.tone === "warning"
                                  ? "text-warning-primary"
                                  : "text-tertiary"
                              )}
                            >
                              {entry.note}
                            </span>
                          ) : null}
                        </span>
                      </button>
                    ))}
                  </AriaDialog>
                </MenuPopover>
              </DialogTrigger>
            </div>
          ) : null}
          {autoPaid ? (
            <output className="block px-md pt-xs text-xs text-pretty text-tertiary">
              {labels.allowPaidAuto}
            </output>
          ) : null}
        </AriaDialog>
      </MenuPopover>
    </DialogTrigger>
  );
}
