import { Header, MenuSection } from "react-aria-components";
import { LoadingIndicator } from "../LoadingIndicator";
import {
  createContext,
  memo,
  useContext,
  useEffect,
  useId,
  useMemo,
  useRef,
  useState,
  type ChangeEvent,
  type CSSProperties,
  type ReactNode,
} from "react";
import { Button, SegmentedIndicator, useSegmentedIndicator } from "../Button";
import { Badge, type BadgeColor } from "../Badge";
import { Collapse, CollapseContent } from "../collapse";
import { Dropdown, type DropdownItem } from "../dropdown";
import { selectRowHeightClassName } from "../dropdown/select-primitives";
import {
  Menu,
  MenuItem,
  MenuPopover,
  MenuSeparator,
  MenuTrigger,
  SubmenuTrigger,
  SharedSubmenu,
  SharedSubmenuScope,
} from "../menu";
import {
  ArrowUpRightIcon,
  BellIcon,
  ChevronDownIcon,
  ChevronRightSmallIcon,
  PlusSmallIcon,
} from "../icons";
import { ModelVendorIcon } from "../model-icons/ModelVendorIcon";
import { ScrollArea } from "../scroll-area";
import { Tooltip } from "../tooltip";
import {
  AppKeybindingShortcut,
  SettingsShortcut,
  SettingsShortcutKeycaps,
  type AppKeybinding,
  type SettingsModifierTapValue,
  type SettingsShortcutBinding,
  type SettingsShortcutValue,
} from "../settings-shortcut";
import { Toggle } from "../toggle";
import { isReducedMotionEnabled } from "../../tokens";
import {
  sameSettingsValue,
  useLatestCallback,
  withLatestCallbacks,
} from "./settingsIdentity";
import { cx, definedProps } from "../utils";
import {
  SettingsStatusText,
  settingsListIconClassName,
} from "../settings/SettingsDetailHeader";

export interface SettingsSegmentedItem {
  disabled?: boolean;
  id: string;
  label: string;
}

type ModelMenuChoice = {
  id: string;
  label: string;
  subtitle?: string;
  selectedLabel?: string;
};
type ModelMenuFamily = {
  id: string;
  label: string;
  efforts: readonly ModelMenuChoice[];
};

export type SettingsControl =
  | {
      type: "menu";
      label: string;
      /** Renders an icon-only trigger; `label` becomes its accessible name. */
      icon?: ReactNode;
      disabled?: boolean;
      items: readonly {
        id: string;
        label: string;
        tone?: "default" | "destructive";
        disabled?: boolean;
        /** Items of one group share it; a separator falls where the group changes. */
        group?: string;
        onPress: () => void;
      }[];
    }
  | {
      type: "dropdown";
      ariaLabel?: string;
      width?: "content" | "fixed";
      items: DropdownItem[];
      disabled?: boolean;
      /** Options are still arriving; a loading row follows the current ones. */
      loading?: boolean;
      /** Renders only the rows of a flat list in view; pair with `width: "fixed"`. */
      virtualized?: boolean;
      value?: string;
      placeholder?: string;
      onChange?: (id: string) => void;
      onOpenChange?: (isOpen: boolean) => void;
    }
  | {
      type: "model-menu";
      value?: string;
      placeholder: string;
      disabled?: boolean;
      items: readonly {
        id: string;
        label: string;
        disabled?: boolean;
        /** Leads the item, and the trigger while the item is chosen. */
        icon?: ReactNode;
      }[];
      groups: readonly {
        id: string;
        label: string;
        vendor?: string;
        section?: string;
        models: readonly (ModelMenuChoice | ModelMenuFamily)[];
      }[];
      onChange: (id: string) => void;
    }
  | {
      type: "toggle";
      checked?: boolean;
      defaultChecked?: boolean;
      disabled?: boolean;
      onChange?: (event: ChangeEvent<HTMLInputElement>) => void;
    }
  | {
      type: "segmented";
      items: readonly SettingsSegmentedItem[];
      value?: string;
      defaultValue?: string;
      onChange?: (id: string) => void;
    }
  | {
      type: "button";
      label: string;
      /** Names the button where its label alone repeats another row's (Rename, with its subject). */
      ariaLabel?: string;
      disabled?: boolean;
      /** The button opens and shuts the row's `content`: it says whether that is open. */
      expanded?: boolean;
      onPress?: () => void;
      tone?: "default" | "danger" | "quiet";
    }
  | {
      type: "shortcut";
      value: SettingsShortcutBinding | null;
      onClear?: () => Promise<void> | void;
      disabled?: boolean;
      errorMessage?: string;
      onChange?: (shortcut: SettingsShortcutValue) => Promise<void> | void;
      /** Modifiers that may be recorded alone, as a tap (a double tap of it). */
      modifierTaps?: readonly SettingsModifierTapValue["tap"][];
      onModifierTap?: (tap: SettingsModifierTapValue) => Promise<void> | void;
      recordingLabel?: string;
    }
  | {
      type: "keybinding";
      value: AppKeybinding | null;
      disabled?: boolean;
      errorMessage?: string;
      onChange?: (binding: AppKeybinding) => void;
      onClear?: () => void;
      recordingLabel?: string;
      clearLabel?: string;
    }
  | {
      type: "keycaps";
      keys: readonly string[];
    }
  | {
      type: "custom";
      content: ReactNode;
    };

export interface SettingsPanelItem {
  id: string;
  title: string;
  onPressTitle?: () => void;
  /** Names the title button when the title alone repeats another control's name. */
  onPressTitleLabel?: string;
  /**
   * Opens the row's own page: the whole row presses (its title is the button), and a chevron ends it. Such a row
   * holds no control of its own; `controlLeading` and `status` only report.
   */
  onOpen?: () => void;
  /** `dense` is for a list of like rows, as an app's Versions: md above and below. */
  density?: "compact" | "dense";
  /** Decorative identity beside the row's searchable text. */
  icon?: ReactNode;
  /** Identity, state and account facts for a connected-service card. */
  integration?: {
    status: { label: string; color: BadgeColor; loading?: boolean };
    details: readonly {
      label: string;
      value: string;
      /** Describes a detail's action in its tooltip and accessible name. */
      actionLabel?: string;
      onPress?: () => void;
    }[];
    content?: ReactNode;
    note?: string;
  };
  description?: string;
  descriptionLoading?: boolean;
  /**
   * Shows the description whole: a row's description is otherwise cut to two lines. For copy
   * the reader must have in full, such as what a feature reads or sends. A word longer than
   * the line (a folder's path) breaks where it must, not past the row's edge.
   */
  wholeDescription?: boolean;
  errorMessage?: string;
  /**
   * Current state of the thing the row is about, reported as a dot in the
   * trailing edge the controls share, so states line up down a column of
   * rows. State the row reports; not something the reader can press.
   */
  status?: { label: string; color: BadgeColor; loading?: boolean };
  keywords?: readonly string[];
  /**
   * `stack` puts the control under the copy so large instruments can use the
   * full row, and leaves the title to assistive tech alone. `field` keeps the
   * title visible above a full-width control — the shape a form needs when its
   * rows live in a settings card.
   */
  layout?: "row" | "stack" | "field";
  control?: SettingsControl;
  /** Sits beside the control, for an action that acts on the setting itself. */
  controlLeading?: ReactNode;
  /**
   * The row's own overflow actions (rename) as an icon menu before its controls, so the
   * controls' trailing edges line up down the card. It shows while the row is hovered,
   * holds focus or has the menu open, and always on touch; hidden, it takes no press and
   * keeps its place, so nothing beside it moves.
   */
  overflow?: Extract<SettingsControl, { type: "menu" }> & { icon: ReactNode };
  /**
   * A labelled button before the control, for an action on the setting, such
   * as applying a choice that waits for a restart. It matches the row's
   * dropdown and button controls in height, radius, border and text.
   */
  action?: { label: string; onPress: () => void };
  /**
   * Full-width content under the row's copy and control, such as a live
   * preview of the setting. `null` keeps an empty slot, so content that
   * arrives later folds open and content that leaves folds shut; leave it out
   * on rows that never show any.
   */
  content?: ReactNode;
}

/** One choice of a section laid out as tiles (a provider to add): its mark, its name, and a quiet hint. */
export interface SettingsPanelTile {
  id: string;
  title: string;
  /** What else it is known by, under its name (a provider's subscription: OpenAI's ChatGPT). */
  hint?: string;
  icon?: ReactNode;
  onPress: () => void;
}

export interface SettingsPanelSection {
  id: string;
  title: string;
  titleAction?: ReactNode;
  items: SettingsPanelItem[];
  /**
   * Choices shown as a grid of tiles in place of the card of rows: one tile each, the same
   * border, radius, height and mark, two to a line where there is room.
   */
  tiles?: readonly SettingsPanelTile[];
  /** A caution at the foot of the section's card, in the warning colour. */
  note?: ReactNode;
  /** A plain explanation under the section's card. */
  description?: string;
}

export type SettingsPanelSurface = "embedded" | "standalone";

export interface SettingsPanelProps {
  activeItemId?: string;
  sections?: SettingsPanelSection[];
  className?: string;
  surface?: SettingsPanelSurface;
  title?: string;
  /** What the page is for, in one plain line under its title. */
  description?: string | undefined;
  titleAction?: ReactNode;
  emptyTitle?: string;
  emptyDescription?: string;
  /** Compact buttons (Drive's Transfer size) and statuses as coloured text. */
  compact?: boolean;
}

const defaultSections: SettingsPanelSection[] = [
  {
    id: "general",
    title: "General",
    items: [
      {
        id: "file-destination",
        title: "Default file open destination",
        description: "Where files and folders open by default",
        control: {
          type: "dropdown",
          value: "cursor",
          items: [
            { id: "cursor", label: "Cursor" },
            { id: "finder", label: "Finder" },
          ],
        },
      },
      {
        id: "language",
        title: "Language",
        description: "Language for the app UI",
        control: {
          type: "dropdown",
          value: "auto",
          items: [
            { id: "auto", label: "Auto detect" },
            { id: "en", label: "English" },
          ],
        },
      },
      {
        id: "menu-bar",
        title: "Show in menu bar",
        description: "Keep Comma in the macOS menu bar when the main window is closed",
        control: { type: "toggle" },
      },
    ],
  },
];

/**
 * A labelled button in a row's trailing edge stands as tall as the row's
 * dropdown (its `sm` select row), at every font size, so the two line up.
 */
const settingsButtonClassName = selectRowHeightClassName.sm;

/**
 * The compact button Drive's Transfer and the Devices pages use (`size="sm"`): 28px tall with 12px text. A
 * `compact` panel gives every labelled button of its rows this size.
 */
export const settingsCompactButtonClassName = "h-auto px-lg py-xs text-xs";

/**
 * An icon-only row overflow trigger (`···`): 28px square matching compact row controls, with a translucent
 * foreground hover wash that stays legible over both resting cards and hovered table rows in light and dark themes.
 */
const settingsIconMenuButtonClassName =
  "h-[calc(var(--spacing-3xl)+var(--spacing-xs))] w-[calc(var(--spacing-3xl)+var(--spacing-xs))] aria-expanded:bg-[var(--comma-button-hover-bg)] aria-expanded:text-[var(--comma-button-hover-fg)]";

const settingsIconMenuButtonStyle = {
  "--comma-button-hover-bg":
    "color-mix(in srgb, var(--color-fg-primary) 10%, transparent)",
} as CSSProperties;

/**
 * A list's Add action, over the list as its section's `titleAction` (or a page's): the compact
 * button with a plus, the one Devices' Add device and Model & API's Add profile share.
 */
export const SettingsAddButton = ({
  label,
  disabled = false,
  onPress,
}: {
  label: string;
  disabled?: boolean;
  onPress: () => void;
}) => (
  <Button
    // It keeps a section header's 24px line: the 28px button hangs 2px past it each way.
    className={cx(settingsCompactButtonClassName, "-my-xxs pl-md")}
    hierarchy="secondary-gray"
    iconLeading={<PlusSmallIcon className="size-4" />}
    isDisabled={disabled}
    onPress={onPress}
    size="medium"
  >
    {label}
  </Button>
);

/** A tile of a section's grid: a card that is one button, its mark in the list tile. */
const SettingsTileView = ({ tile }: { tile: SettingsPanelTile }) => {
  const hintId = useId();
  return (
    <button
      type="button"
      {...(tile.hint ? { "aria-describedby": hintId } : {})}
      // A list row's inset and gaps, so a tile reads as one when the grid stacks on a narrow card;
      // one height, whether or not a hint is under the name.
      className="flex min-h-[calc(var(--spacing-5xl)+var(--spacing-xl))] w-full min-w-0 cursor-pointer items-center gap-xl rounded-2xl border-[0.5px] border-primary bg-main-panel-item-bg px-xl py-md text-left outline-none transition-colors duration-[var(--motion-duration-state-change)] ease-out hover:bg-secondary focus-visible:ring-2 focus-visible:ring-brand focus-visible:ring-inset"
      data-slot="settings-tile"
      onClick={tile.onPress}
    >
      {tile.icon ? (
        <span aria-hidden="true" className={settingsListIconClassName}>
          {tile.icon}
        </span>
      ) : null}
      <span className="flex min-w-0 flex-1 flex-col">
        <span className="text-pretty text-sm font-medium text-primary [overflow-wrap:anywhere]">
          {tile.title}
        </span>
        {tile.hint ? (
          <span aria-hidden="true" className="text-sm text-quaternary" id={hintId}>
            {tile.hint}
          </span>
        ) : null}
      </span>
    </button>
  );
};

/**
 * A compact panel: its buttons take the compact size and a row's status reads as coloured text, without a dot.
 */
const SettingsCompactContext = createContext(false);

const useSettingsButtonClassName = () =>
  useContext(SettingsCompactContext)
    ? settingsCompactButtonClassName
    : settingsButtonClassName;

/** A settings row's control, for a surface that lays its own rows out (Devices). */
export const SettingsControlView = ({
  control,
  label,
  fullWidth = false,
}: {
  control?: SettingsControl;
  label: string;
  /** A form row's control spans the row rather than sizing to its content. */
  fullWidth?: boolean;
}) => {
  const controlId = useId();
  const buttonClassName = useSettingsButtonClassName();
  if (!control) return null;

  if (control.type === "menu") {
    return (
      <MenuTrigger>
        {control.icon ? (
          <Button
            aria-label={control.label}
            className={settingsIconMenuButtonClassName}
            hierarchy="tertiary-gray"
            iconLeading={control.icon}
            iconOnly
            size="small"
            style={settingsIconMenuButtonStyle}
            {...definedProps({ disabled: control.disabled })}
          />
        ) : (
          <Button
            className={buttonClassName}
            hierarchy="secondary-gray"
            size="medium"
            {...definedProps({ disabled: control.disabled })}
          >
            {control.label}
          </Button>
        )}
        <MenuPopover placement="bottom end">
          <Menu aria-label={`${label} ${control.label}`}>
            {control.items.flatMap((item, index) => {
              const previous = control.items[index - 1];
              const entry = (
                <MenuItem
                  key={item.id}
                  id={item.id}
                  onAction={item.onPress}
                  {...definedProps({ tone: item.tone, isDisabled: item.disabled })}
                >
                  {item.label}
                </MenuItem>
              );
              return previous && previous.group !== item.group
                ? [<MenuSeparator key={`${item.id}.separator`} />, entry]
                : [entry];
            })}
          </Menu>
        </MenuPopover>
      </MenuTrigger>
    );
  }

  if (control.type === "dropdown") {
    return (
      <Dropdown
        // `default` is what makes the trigger span its row; the `w-full`
        // override replaces that variant's fixed 20rem root with the row width.
        className={cx(
          "comma-settings-dropdown",
          control.width === "fixed" && "w-full",
          fullWidth && "w-full"
        )}
        items={control.items}
        placeholder={control.placeholder ?? "Select team member"}
        size="sm"
        width={fullWidth || control.width === "fixed" ? "default" : "content"}
        {...definedProps({
          ariaLabel: control.ariaLabel,
          disabled: control.disabled,
          loading: control.loading,
          virtualized: control.virtualized,
          value: control.value,
          onChange: control.onChange,
          onOpenChange: control.onOpenChange,
        })}
      />
    );
  }

  if (control.type === "model-menu") {
    const selected = [
      ...control.items,
      ...control.groups.flatMap((group) =>
        group.models.flatMap((model) => ("efforts" in model ? model.efforts : [model]))
      ),
    ].find((item) => item.id === control.value);
    const selectedLabel =
      selected && "selectedLabel" in selected
        ? selected.selectedLabel
        : selected?.label;
    // The maker's mark leads the chosen model, whoever serves it.
    const selectedGroup = control.groups.find((group) =>
      group.models.some((model) =>
        "efforts" in model
          ? model.efforts.some((effort) => effort.id === control.value)
          : model.id === control.value
      )
    );
    const selectedIcon = selectedGroup ? (
      <ModelVendorIcon vendor={selectedGroup.vendor ?? selectedGroup.id} />
    ) : (
      control.items.find((item) => item.id === control.value)?.icon
    );
    const renderChoice = (choice: ModelMenuChoice, descriptionId: string) => (
      <MenuItem
        aria-label={choice.label}
        {...definedProps({
          "aria-describedby": choice.subtitle ? descriptionId : undefined,
        })}
        id={choice.id}
        key={choice.id}
        onAction={() => control.onChange(choice.id)}
        textValue={choice.label}
      >
        <span className="block min-w-0 truncate">
          <span className="block truncate">{choice.label}</span>
          {choice.subtitle && (
            <span className="block truncate text-xs text-tertiary" id={descriptionId}>
              {choice.subtitle}
            </span>
          )}
        </span>
      </MenuItem>
    );
    return (
      <MenuTrigger>
        <Button
          aria-label={label}
          className="comma-settings-dropdown min-w-0 w-full justify-between truncate"
          data-slot="model-menu-trigger"
          hierarchy="secondary-gray"
          iconTrailing={<ChevronDownIcon className="size-4" />}
          size="medium"
          {...definedProps({ disabled: control.disabled })}
        >
          <span className="flex min-w-0 items-center gap-sm">
            {selectedIcon ?? null}
            <span className="min-w-0 truncate">
              {selectedLabel ?? control.placeholder}
            </span>
          </span>
        </Button>
        <MenuPopover closeSubmenusOnPointerLeave placement="bottom end">
          <Menu aria-label={label}>
            {control.items.map((item) => (
              <MenuItem
                id={item.id}
                {...definedProps({ isDisabled: item.disabled, icon: item.icon })}
                key={item.id}
                onAction={() => control.onChange(item.id)}
              >
                {item.label}
              </MenuItem>
            ))}
            {control.items.length > 0 && control.groups.length > 0 && <MenuSeparator />}
            {Array.from(new Set(control.groups.map((group) => group.section))).map(
              (section) => (
                <MenuSection
                  key={section ?? "models"}
                  {...definedProps({ "aria-label": section })}
                >
                  {section && (
                    <Header className="px-md py-sm text-xs font-medium text-tertiary">
                      {section}
                    </Header>
                  )}
                  {control.groups
                    .filter((group) => group.section === section)
                    .map((group) => (
                      <SubmenuTrigger key={group.id} delay={0}>
                        <MenuItem
                          icon={<ModelVendorIcon vendor={group.vendor ?? group.id} />}
                        >
                          {group.label}
                        </MenuItem>
                        <MenuPopover offset={0} placement="right top">
                          <SharedSubmenuScope>
                            <Menu aria-label={group.label}>
                              {group.models.map((model, index) =>
                                "efforts" in model ? (
                                  <SubmenuTrigger key={model.id} delay={0}>
                                    <MenuItem>{model.label}</MenuItem>
                                    <SharedSubmenu>
                                      <MenuPopover offset={0} placement="right top">
                                        <Menu aria-label={model.label}>
                                          {model.efforts.map((effort, effortIndex) =>
                                            renderChoice(
                                              effort,
                                              `${controlId}-${group.id}-model-${index}-effort-${effortIndex}-description`
                                            )
                                          )}
                                        </Menu>
                                      </MenuPopover>
                                    </SharedSubmenu>
                                  </SubmenuTrigger>
                                ) : (
                                  renderChoice(
                                    model,
                                    `${controlId}-${group.id}-model-${index}-description`
                                  )
                                )
                              )}
                            </Menu>
                          </SharedSubmenuScope>
                        </MenuPopover>
                      </SubmenuTrigger>
                    ))}
                </MenuSection>
              )
            )}
          </Menu>
        </MenuPopover>
      </MenuTrigger>
    );
  }

  if (control.type === "toggle") {
    return (
      <Toggle
        aria-label={label}
        size="md"
        slim
        {...definedProps({
          checked: control.checked,
          defaultChecked: control.defaultChecked,
          disabled: control.disabled,
          onChange: control.onChange,
        })}
      />
    );
  }

  if (control.type === "segmented") {
    return (
      <SettingsSegmentedControl
        buttonClassName={buttonClassName}
        control={control}
        label={label}
      />
    );
  }

  if (control.type === "button") {
    return (
      <Button
        // A quiet button is a link, with no box to line up.
        {...(control.tone === "quiet" ? {} : { className: buttonClassName })}
        hierarchy={
          control.tone === "danger"
            ? "destructive"
            : control.tone === "quiet"
              ? "link-gray"
              : "secondary-gray"
        }
        size="medium"
        {...definedProps({
          "aria-label": control.ariaLabel,
          "aria-expanded": control.expanded,
          disabled: control.disabled,
          onPress: control.onPress,
        })}
      >
        {control.label}
      </Button>
    );
  }

  if (control.type === "shortcut") {
    return (
      <SettingsShortcut
        ariaLabel={label}
        value={control.value}
        {...definedProps({
          disabled: control.disabled,
          errorMessage: control.errorMessage,
          onChange: control.onChange,
          onClear: control.onClear,
          modifierTaps: control.modifierTaps,
          onModifierTap: control.onModifierTap,
          recordingLabel: control.recordingLabel,
        })}
      />
    );
  }

  if (control.type === "keybinding") {
    return (
      <AppKeybindingShortcut
        ariaLabel={label}
        value={control.value}
        {...definedProps({
          clearLabel: control.clearLabel,
          disabled: control.disabled,
          errorMessage: control.errorMessage,
          onChange: control.onChange,
          onClear: control.onClear,
          recordingLabel: control.recordingLabel,
        })}
      />
    );
  }

  if (control.type === "keycaps") {
    return <SettingsShortcutKeycaps keys={control.keys} />;
  }

  return <>{control.content}</>;
};

/**
 * A row's `content` slot. Holds on to what it last showed while it folds
 * shut, since by then the row has already stopped passing it.
 *
 * Bleeds into the row's horizontal padding so `Collapse`'s `overflow: hidden`
 * does not clip hanging triggers or focus rings at the column edge, then
 * restores the same inset inside.
 */
const SettingsRowContent = ({
  content,
  inset,
}: {
  content: ReactNode;
  inset: "lg" | "xl";
}) => {
  const open = content !== null && content !== false;
  const [shown, setShown] = useState(content);
  if (open && shown !== content) setShown(content);

  return (
    <Collapse
      className={
        inset === "lg"
          ? "-mx-lg w-[calc(100%+var(--spacing-lg)*2)]"
          : "-mx-xl w-[calc(100%+var(--spacing-xl)*2)]"
      }
      open={open}
    >
      <CollapseContent className={inset === "lg" ? "px-lg pt-xl" : "px-xl pt-xl"}>
        {open ? content : shown}
      </CollapseContent>
    </Collapse>
  );
};

/**
 * One setting. It renders again only when its data changes, so a switch
 * flipped on one row leaves the rest of the page alone. Its callbacks call
 * the section's latest item when they run, not the one it last rendered.
 */
const SettingsRow = memo(
  function SettingsRow({
    active,
    item: renderedItem,
    latestItem,
  }: {
    active: boolean;
    item: SettingsPanelItem;
    latestItem: (id: string) => SettingsPanelItem | undefined;
  }) {
    const item = useMemo(
      () =>
        withLatestCallbacks(
          renderedItem,
          () => latestItem(renderedItem.id) ?? renderedItem
        ),
      [latestItem, renderedItem]
    );
    return <SettingsRowView active={active} item={item} />;
  },
  (previous, next) =>
    previous.active === next.active &&
    previous.latestItem === next.latestItem &&
    sameSettingsValue(previous.item, next.item)
);

const SettingsRowView = ({
  active,
  item,
}: {
  active: boolean;
  item: SettingsPanelItem;
}) => {
  const compact = useContext(SettingsCompactContext);
  const field = item.layout === "field";
  const stacked = item.layout === "stack" || field;
  const hasContent = item.content !== undefined;
  const fixedDropdown =
    item.control?.type === "model-menu" ||
    (item.control?.type === "dropdown" && item.control.width === "fixed");

  if (item.integration) {
    const { integration } = item;
    const hasIcon = item.icon !== undefined && item.icon !== null;
    // A neutral state needs no signal; any other reads in its dot's colour.
    const neutral = integration.status.color === "gray";
    const hasSubtitle = Boolean(item.descriptionLoading || item.description);
    return (
      <div
        className="@container/integration w-full scroll-m-7xl outline-none"
        data-active={active ? "true" : "false"}
        data-setting-id={item.id}
        data-slot="settings-row"
        tabIndex={-1}
      >
        {/* The header names the service, its state and its action. Everything
            under it hangs off the title's text edge: who is connected, the
            service's own settings, then the fine print. One hairline parts the
            header from the rest; space parts the groups, and an empty group
            takes no room. The inset is the other settings rows' inset, so the
            mark lines up with the page title. */}
        <div
          className={cx(
            // Rows part by the grid's gap: the control that drops under a
            // narrow title and the body below each sit one gap down.
            "grid items-center gap-x-lg gap-y-md p-xl",
            hasIcon
              ? "grid-cols-[var(--spacing-3xl)_minmax(0,1fr)_auto]"
              : "grid-cols-[minmax(0,1fr)_auto]"
          )}
          data-slot="settings-integration"
        >
          {hasIcon ? (
            <span
              aria-hidden="true"
              className="inline-flex size-3xl items-center justify-center [&_svg]:size-full"
            >
              {item.icon}
            </span>
          ) : null}
          <div className="min-w-0">
            <div className="flex flex-wrap items-center gap-x-md gap-y-xxs">
              <p className="text-md font-medium text-primary">{item.title}</p>
              <Badge
                className={cx(
                  "border-0 bg-transparent p-0 font-normal",
                  neutral && "text-tertiary"
                )}
                color={integration.status.color}
                dot={!neutral}
                size="sm"
              >
                {integration.status.loading ? (
                  <LoadingIndicator label={integration.status.label} />
                ) : (
                  integration.status.label
                )}
              </Badge>
            </div>
            {/* Only trouble or progress fills the subtitle. It stays mounted while
                empty so its live region announces what arrives. */}
            <output
              className={cx(
                "block text-pretty text-sm text-tertiary",
                hasSubtitle && "mt-xxs"
              )}
            >
              {item.descriptionLoading ? (
                <LoadingIndicator label={item.description ?? item.title} />
              ) : (
                item.description
              )}
            </output>
          </div>
          {item.control ? (
            <div
              className={cx(
                "justify-self-end @max-[360px]/integration:col-span-2 @max-[360px]/integration:justify-self-start",
                hasIcon && "@max-[360px]/integration:col-start-2"
              )}
            >
              <SettingsControlView control={item.control} label={item.title} />
            </div>
          ) : null}
          <div
            className={cx(
              "col-span-2 mt-md flex min-w-0 flex-col gap-xl border-t-[0.5px] border-primary pt-xl",
              hasIcon && "col-start-2"
            )}
          >
            {integration.details.length > 0 ? (
              <dl className="m-0 grid min-w-0 grid-cols-[repeat(auto-fit,minmax(min(100%,200px),1fr))] gap-x-xl gap-y-lg">
                {integration.details.map((detail) => {
                  // A link keeps a 24px target; its margin gives back the extra height so
                  // its text sits on the same line as a plain value beside it.
                  const value = detail.onPress ? (
                    <Button
                      aria-label={
                        detail.actionLabel
                          ? `${detail.actionLabel} (${detail.value})`
                          : detail.value
                      }
                      className="-my-xxs min-h-6 max-w-full justify-start gap-xs rounded-xs text-left font-normal whitespace-normal text-primary underline-offset-2 hover:text-primary hover:underline [&>span:first-child]:min-w-0 [&>span:first-child]:px-0 [&>span:first-child]:[overflow-wrap:anywhere]"
                      hierarchy="link-gray"
                      iconTrailing={<ArrowUpRightIcon className="text-quaternary" />}
                      onPress={detail.onPress}
                      size="medium"
                    >
                      {detail.value}
                    </Button>
                  ) : (
                    <span className="[overflow-wrap:anywhere]">{detail.value}</span>
                  );
                  return (
                    <div key={detail.label} className="flex min-w-0 flex-col gap-xxs">
                      <dt className="text-xs text-quaternary">{detail.label}</dt>
                      <dd className="m-0 flex min-w-0 text-sm text-primary">
                        {detail.onPress && detail.actionLabel ? (
                          <Tooltip content={detail.actionLabel}>{value}</Tooltip>
                        ) : (
                          value
                        )}
                      </dd>
                    </div>
                  );
                })}
              </dl>
            ) : null}
            {integration.content ? (
              <div className="min-w-0">{integration.content}</div>
            ) : null}
            {integration.note ? (
              <p className="text-pretty text-xs text-quaternary">{integration.note}</p>
            ) : null}
          </div>
        </div>
      </div>
    );
  }

  // A row that opens its subject's page is a list row (a device's, a profile's): a settings row of
  // the native height and rule, with its mark in the list tile and a chevron, as the Devices list's.
  const listRow = Boolean(item.onOpen);
  return (
    <div
      className={cx(
        "group/settings-row flex w-full scroll-m-7xl border-b-[0.5px] border-primary bg-main-panel-item-bg outline-none last:border-b-0",
        listRow &&
          "relative cursor-pointer transition-colors duration-[var(--motion-duration-state-change)] ease-out hover:bg-secondary",
        // A field row shares a card with plain rows, so it keeps their inset.
        field
          ? "flex-col items-stretch gap-md px-xl py-xl"
          : stacked
            ? "flex-col items-stretch gap-md px-lg py-lg"
            : item.density === "dense"
              ? "items-center gap-xl px-xl py-md"
              : "min-h-[calc(var(--spacing-7xl)+var(--spacing-lg))] items-center gap-xl px-xl py-xl",
        // The slot's own padding opens with it, so a shut slot adds no gap.
        hasContent && !stacked && "flex-wrap gap-y-0",
        fixedDropdown &&
          !stacked &&
          "@max-[500px]/settings-section:flex-col @max-[500px]/settings-section:items-stretch",
        item.errorMessage && !stacked && "flex-wrap gap-y-sm",
        item.density === "compact" && "min-h-0 py-[15px]"
      )}
      data-active={active ? "true" : "false"}
      data-setting-id={item.id}
      data-slot="settings-row"
      data-opens={item.onOpen ? "true" : undefined}
      tabIndex={-1}
    >
      {field ? (
        <div className="flex min-w-0 flex-col gap-xxs" data-slot="settings-copy">
          <p className="text-sm font-medium text-primary">{item.title}</p>
          {item.description ? (
            <p className="text-pretty text-sm text-tertiary">
              {item.descriptionLoading ? (
                <LoadingIndicator label={item.description ?? item.title} />
              ) : (
                item.description
              )}
            </p>
          ) : null}
        </div>
      ) : null}
      {item.icon && !stacked ? (
        <span
          aria-hidden="true"
          className={
            listRow
              ? settingsListIconClassName
              : "inline-flex size-xl shrink-0 items-center justify-center [&_svg]:size-full"
          }
        >
          {item.icon}
        </span>
      ) : null}
      {stacked ? (
        field ? null : (
          <span className="sr-only">{item.title}</span>
        )
      ) : (
        <div
          className="flex min-w-0 flex-1 flex-col gap-xxs text-sm leading-5 tracking-normal"
          data-slot="settings-copy"
        >
          {item.onOpen ? (
            <button
              type="button"
              // Global press feedback sets `scale: 1`, which makes the button a containing block
              // and traps `after:inset-0` inside the title line instead of covering the whole row.
              data-no-press-feedback=""
              className="max-w-full truncate text-left font-medium text-primary outline-none after:absolute after:inset-0 after:rounded-[inherit] after:content-[''] focus-visible:after:ring-2 focus-visible:after:ring-brand focus-visible:after:ring-inset"
              onClick={item.onOpen}
              {...(item.onPressTitleLabel
                ? { "aria-label": item.onPressTitleLabel }
                : {})}
            >
              {item.title}
            </button>
          ) : item.onPressTitle ? (
            <button
              type="button"
              className="w-fit max-w-full truncate text-left text-primary outline-none focus-visible:ring-2 focus-visible:ring-brand"
              onClick={item.onPressTitle}
              {...(item.onPressTitleLabel
                ? { "aria-label": item.onPressTitleLabel }
                : {})}
            >
              {item.title}
            </button>
          ) : (
            <p className="truncate text-primary">{item.title}</p>
          )}
          {item.description && (
            <p
              className={cx(
                item.wholeDescription ? "[overflow-wrap:anywhere]" : "line-clamp-2",
                "text-pretty text-quaternary"
              )}
            >
              {item.descriptionLoading ? (
                <LoadingIndicator label={item.description ?? item.title} />
              ) : (
                item.description
              )}
            </p>
          )}
        </div>
      )}
      {item.control ||
      item.controlLeading ||
      item.overflow ||
      item.action ||
      item.status ? (
        <div
          className={cx(
            "flex max-w-full items-center gap-md",
            // Its own buttons (a meter's tooltip) stand over the title's row-wide press target; its
            // words and the gaps between them still open the row.
            listRow && "[&_button]:relative",
            stacked ? "w-full" : "shrink-0 justify-end",
            fixedDropdown && !stacked && "w-64 @max-[500px]/settings-section:w-full"
          )}
          data-slot="settings-control"
        >
          {item.status ? (
            listRow ? (
              // A list row reports as the Devices list does: a dot, and a word that is quiet
              // unless it asks something of the reader.
              <SettingsStatusText
                status={{
                  label: item.status.label,
                  tone:
                    item.status.color === "success"
                      ? "good"
                      : item.status.color === "warning" || item.status.color === "error"
                        ? "warning"
                        : "neutral",
                  ...(item.status.loading ? { loading: true } : {}),
                }}
              />
            ) : compact ? (
              <Badge
                className="gap-xs text-xs"
                color={item.status.color}
                data-slot="settings-status"
                type="status"
              >
                {item.status.loading ? (
                  <LoadingIndicator label={item.status.label} />
                ) : null}
                {item.status.label}
              </Badge>
            ) : (
              <Badge
                className="border-0 bg-transparent p-0 font-normal text-tertiary"
                color={item.status.color}
                data-slot="settings-status"
                dot
                size="sm"
              >
                {item.status.loading ? (
                  <LoadingIndicator label={item.status.label} />
                ) : (
                  item.status.label
                )}
              </Badge>
            )
          ) : null}
          {item.overflow ? (
            <span
              className="comma-settings-row-overflow"
              data-slot="settings-row-overflow"
            >
              <SettingsControlView control={item.overflow} label={item.title} />
            </span>
          ) : null}
          {item.controlLeading}
          {item.action ? (
            <Button
              className={
                compact ? settingsCompactButtonClassName : settingsButtonClassName
              }
              hierarchy="secondary-gray"
              onPress={item.action.onPress}
              size="medium"
            >
              {item.action.label}
            </Button>
          ) : null}
          {item.control ? (
            <SettingsControlView
              control={item.control}
              label={item.title}
              fullWidth={field}
            />
          ) : null}
        </div>
      ) : null}
      {item.onOpen ? (
        <span
          aria-hidden="true"
          className="pointer-events-none flex shrink-0 text-fg-quaternary"
          data-slot="settings-row-chevron"
        >
          <ChevronRightSmallIcon className="size-4" />
        </span>
      ) : null}
      {item.errorMessage ? (
        <p
          className="w-full min-w-0 text-left text-xs text-error-primary [overflow-wrap:anywhere]"
          id={`settings-error-${item.id}`}
          role="alert"
        >
          {item.errorMessage}
        </p>
      ) : null}
      {hasContent ? (
        <SettingsRowContent
          content={item.content}
          inset={stacked && !field ? "lg" : "xl"}
        />
      ) : null}
    </div>
  );
};

export const SettingsSectionView = ({
  activeItemId,
  section,
  appearance = "grouped",
}: {
  activeItemId?: string;
  section: SettingsPanelSection;
  appearance?: "grouped" | "plain";
}) => {
  const titleId = `settings-section-${section.id}`;
  const labelledBy = section.title ? titleId : undefined;
  const latestItem = useLatestCallback((id: string) =>
    section.items.find((item) => item.id === id)
  );
  return (
    <section
      aria-labelledby={labelledBy}
      aria-label={section.title ? undefined : section.items[0]?.title}
      className="@container/settings-section flex w-full flex-col gap-md"
    >
      {section.title ? (
        <div className="flex min-h-6 w-full flex-wrap items-center gap-sm px-xl">
          <h2
            className="min-w-24 flex-1 text-balance text-sm font-medium text-quaternary"
            id={titleId}
          >
            {section.title}
          </h2>
          {section.titleAction}
        </div>
      ) : null}
      {section.tiles ? (
        <div
          className="grid w-full grid-cols-1 gap-md @[30rem]/settings-section:grid-cols-2"
          data-slot="settings-tiles"
        >
          {section.tiles.map((tile) => (
            <SettingsTileView key={tile.id} tile={tile} />
          ))}
        </div>
      ) : null}
      <div
        className={cx(
          appearance === "plain"
            ? "flex w-full flex-col"
            : "flex w-full flex-col overflow-hidden rounded-2xl border-[0.5px] border-primary bg-main-panel-item-bg",
          section.tiles && section.items.length === 0 && "hidden"
        )}
      >
        {section.items.map((item) => (
          <SettingsRow
            active={item.id === activeItemId}
            item={item}
            key={item.id}
            latestItem={latestItem}
          />
        ))}
        {section.note ? (
          <p
            className="m-0 flex items-start gap-sm px-xl py-lg text-pretty text-xs text-warning-primary"
            data-slot="settings-section-note"
          >
            <BellIcon aria-hidden className="mt-px size-4 shrink-0" />
            <span>{section.note}</span>
          </p>
        ) : null}
      </div>
      {section.description ? (
        <p className="m-0 px-xl text-xs text-pretty text-tertiary">
          {section.description}
        </p>
      ) : null}
    </section>
  );
};

export const SettingsPanel = ({
  activeItemId,
  sections = defaultSections,
  className,
  surface = "standalone",
  title = "General",
  description,
  titleAction,
  emptyTitle = "No settings available",
  emptyDescription,
  compact = false,
}: SettingsPanelProps) => {
  const panelRef = useRef<HTMLDivElement>(null);

  useEffect(() => {
    if (!activeItemId) return;
    const target = Array.from(
      panelRef.current?.querySelectorAll<HTMLElement>("[data-setting-id]") ?? []
    ).find((element) => element.dataset.settingId === activeItemId);
    if (!target) return;

    target.scrollIntoView?.({
      behavior: isReducedMotionEnabled() ? "auto" : "smooth",
      block: "center",
    });
    target.focus({ preventScroll: true });
  }, [activeItemId]);

  return (
    <div
      className={cx(
        "size-full min-h-0 overflow-hidden",
        surface === "standalone" &&
          "rounded-2xl border-[0.5px] border-primary bg-main-panel-bg shadow-sm",
        className
      )}
      data-slot="settings-panel"
      data-surface={surface}
      ref={panelRef}
    >
      <SettingsCompactContext.Provider value={compact}>
        <ScrollArea
          className="size-full"
          edgeEffect="mask"
          edgeMask={{ endSize: 96, startSize: 48 }}
          orientation="vertical"
          scrollbarVisibility="hover"
          viewportClassName="size-full"
        >
          <div
            // The column keeps a gutter of its own, so a card too narrow to hold
            // its full width never runs the rows into the card's edge.
            className="mx-auto grid w-[640px] max-w-full grid-cols-[minmax(0,1fr)_auto] items-center gap-3xl gap-x-0 px-xl py-3xl"
            data-slot="settings-panel-content"
          >
            <h1 className="m-0 min-w-0 px-xl text-balance text-xl font-medium text-primary">
              {title}
            </h1>
            {titleAction ? (
              <div className="shrink-0 pr-xl" data-slot="settings-panel-title-action">
                {titleAction}
              </div>
            ) : null}
            {/* What the page is for, in a line under its title. The column's row gap is the
                space between title and cards, so the line pulls up to sit 2px under the title. */}
            {description ? (
              <p
                className="col-span-2 m-0 -mt-[calc(var(--spacing-3xl)-var(--spacing-xxs))] px-xl text-pretty text-sm text-tertiary"
                data-slot="settings-panel-description"
              >
                {description}
              </p>
            ) : null}
            {sections.length > 0 ? (
              <div className="col-span-2 flex w-full flex-col gap-3xl">
                {sections.map((section) => (
                  <SettingsSectionView
                    key={section.id}
                    section={section}
                    {...definedProps({ activeItemId })}
                  />
                ))}
              </div>
            ) : (
              <div
                className="col-span-2 flex min-h-48 w-full flex-col items-center justify-center gap-xs rounded-2xl border-[0.5px] border-primary bg-main-panel-item-bg px-3xl py-7xl text-center"
                data-slot="settings-empty-state"
              >
                <p className="m-0 text-sm font-medium text-primary">{emptyTitle}</p>
                {emptyDescription ? (
                  <p className="m-0 max-w-(--container-sm) text-sm text-quaternary">
                    {emptyDescription}
                  </p>
                ) : null}
              </div>
            )}
          </div>
        </ScrollArea>
      </SettingsCompactContext.Provider>
    </div>
  );
};

function SettingsSegmentedControl({
  buttonClassName,
  control,
  label,
}: {
  buttonClassName: string;
  control: Extract<SettingsControl, { type: "segmented" }>;
  label: string;
}) {
  const selected = control.value ?? control.defaultValue ?? control.items[0]?.id;
  const { containerRef, indicatorRef, ready } =
    useSegmentedIndicator<HTMLFieldSetElement>(selected);

  return (
    <fieldset
      aria-label={label}
      className="comma-segmented-track m-0 flex items-center gap-xs border-0 p-0"
      data-segmented-ready={ready ? "true" : undefined}
      ref={containerRef}
    >
      <SegmentedIndicator
        className="rounded-md bg-sidebar-bg-item"
        indicatorRef={indicatorRef}
      />
      {control.items.map((item) => {
        const isCurrent = item.id === selected;
        return (
          <Button
            aria-pressed={isCurrent}
            className={cx(
              buttonClassName === settingsCompactButtonClassName
                ? settingsCompactButtonClassName
                : "min-h-9 px-lg",
              isCurrent
                ? ready
                  ? "bg-transparent [--comma-button-hover-bg:transparent]"
                  : "bg-sidebar-bg-item"
                : undefined
            )}
            hierarchy="tertiary-gray"
            key={item.id}
            onPress={() => control.onChange?.(item.id)}
            size="medium"
            {...definedProps({ disabled: item.disabled })}
          >
            {item.label}
          </Button>
        );
      })}
    </fieldset>
  );
}
