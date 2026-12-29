import { useCommaMessages } from "@comma/i18n/react";
import { Button } from "@comma/ui/components/Button";
import {
  ArrowLeftIcon,
  ChevronDownIcon,
  PaintBucketFilledIcon,
  PaintBucketIcon,
  SearchIcon,
  XIcon,
} from "@comma/ui/components/icons";
import { Menu, MenuItem, MenuPopover, MenuTrigger } from "@comma/ui/components/menu";
import { Tooltip } from "@comma/ui/components/tooltip";
import {
  memo,
  useEffect,
  useLayoutEffect,
  useRef,
  useState,
  type FormEvent,
  type KeyboardEvent,
  type ReactNode,
  type RefObject,
} from "react";
import { Button as AriaButton, Dialog as AriaDialog } from "react-aria-components";
import { useOptionalCommaClientSettingsOwner } from "../../commaClientSettings";
import {
  cleanSpaceName,
  homeSpaceNameLimit,
  type HomeSpaceRecord,
} from "./homeLayoutModel";
import type { PaneTravel } from "./paneTravel";
import {
  filterSpaceEmojis,
  filterSpaceIcons,
  isSpaceEmoji,
  SpaceIcon,
} from "./spaceIcons";

/** On its way out a pane stays as it was left: what was in it is over already. */
const AsLeft = memo(
  ({ children }: { children: ReactNode; leaving: boolean }) => children,
  (_, next) => next.leaving
);

/**
 * One level under the left side's pages (PaneTravel); the bar stays. Esc and
 * its back button close it.
 */
export function HomeSpacePane({
  children,
  label,
  leaving,
  onClose,
  title,
  trailing,
  testId,
  travel,
}: {
  children: ReactNode;
  label: string;
  leaving: boolean;
  onClose: () => void;
  /** With one the pane has a back button and this name over it. */
  title?: ReactNode;
  /** In-flow controls aligned to the end of the pane header. */
  trailing?: ReactNode;
  testId: string;
  travel: PaneTravel;
}) {
  const node = useRef<HTMLElement>(null);
  useLayoutEffect(() => {
    travel.attachPane(node.current);
    return () => travel.attachPane(null);
  }, [travel]);
  // Focus comes in with the pane, unless something in it took it, and goes back.
  useEffect(() => {
    if (leaving) return undefined;
    const here = node.current!;
    const before = here.ownerDocument.activeElement as HTMLElement | null;
    if (!here.contains(before)) here.focus({ preventScroll: true });
    return () => {
      const { activeElement } = here.ownerDocument;
      if (activeElement === here.ownerDocument.body || here.contains(activeElement))
        before?.focus({ preventScroll: true });
    };
  }, [leaving]);
  const onKeyDown = (event: KeyboardEvent) => {
    if (event.key !== "Escape" || event.defaultPrevented) return;
    event.preventDefault();
    event.stopPropagation();
    onClose();
  };
  // A press on something that takes no focus leaves the keys with the page.
  const close = useRef(onClose);
  useEffect(() => {
    close.current = onClose;
  });
  useEffect(() => {
    // On its way out it is closed already: the key is for what comes under it.
    if (leaving) return undefined;
    const { body } = node.current!.ownerDocument;
    const onEscape = (event: globalThis.KeyboardEvent) => {
      if (event.key === "Escape" && !event.defaultPrevented && event.target === body)
        close.current();
    };
    body.addEventListener("keydown", onEscape);
    return () => body.removeEventListener("keydown", onEscape);
  }, [leaving]);
  return (
    // oxlint-disable-next-line jsx-a11y/no-noninteractive-element-interactions -- Esc closes the pane from anything in it.
    <section
      aria-label={label}
      className="comma-space-pane"
      data-testid={testId}
      inert={leaving}
      onKeyDown={onKeyDown}
      ref={node}
      tabIndex={-1}
    >
      {title === undefined ? null : (
        <header className="comma-space-pane-head">
          <h2 className="comma-space-pane-title">
            <button
              className="comma-space-back"
              data-testid="home-space-back"
              onClick={onClose}
              type="button"
            >
              <ArrowLeftIcon aria-hidden="true" />
              <span className="comma-space-back-label">{title}</span>
            </button>
          </h2>
          {trailing || leaving ? (
            <div className="comma-space-pane-trailing">
              <AsLeft leaving={leaving}>{trailing}</AsLeft>
            </div>
          ) : null}
        </header>
      )}
      <AsLeft leaving={leaving}>{children}</AsLeft>
    </section>
  );
}

/** Names a Space, picks its icon and theme, where the Space itself will stand. */
export function CreateSpaceForm({
  draft,
  onCancel,
  onChange,
  onCreate,
  onTheme,
  themeName,
}: {
  draft: HomeSpaceRecord;
  onCancel: () => void;
  onChange: (change: Partial<HomeSpaceRecord>) => void;
  onCreate: () => void;
  onTheme: (trigger: HTMLElement) => void;
  themeName: string;
}) {
  const messages = useCommaMessages();
  const theme = useRef<HTMLButtonElement>(null);
  const ready = cleanSpaceName(draft.name) !== "";
  const submit = (event: FormEvent) => {
    event.preventDefault();
    if (ready) onCreate();
  };
  return (
    <form className="comma-space-form" onSubmit={submit}>
      <div className="comma-space-form-body">
        <div aria-hidden className="comma-space-form-mark">
          <SpaceIcon icon={draft.icon} isDefault={false} />
        </div>
        <h2 className="comma-space-form-title">{messages.home_space_create_title()}</h2>
        <p className="comma-space-form-text">{messages.home_space_create_body()}</p>
        <div className="comma-space-field">
          <SpaceIconPicker icon={draft.icon} onChange={(icon) => onChange({ icon })} />
          <input
            aria-label={messages.home_space_name()}
            // oxlint-disable-next-line jsx-a11y/no-autofocus -- the reader asked for a new Space: its name is what comes first.
            autoFocus
            data-testid="home-space-name"
            maxLength={homeSpaceNameLimit}
            onChange={(event) => onChange({ name: event.target.value })}
            placeholder={messages.home_space_name()}
            value={draft.name}
          />
        </div>
        <button
          className="comma-space-field comma-space-theme-field"
          data-testid="home-space-theme"
          onClick={() => onTheme(theme.current!)}
          ref={theme}
          type="button"
        >
          <span>{messages.home_space_theme()}</span>
          <span className="comma-space-field-value">
            {themeName}
            <ChevronDownIcon />
          </span>
        </button>
      </div>
      <footer className="comma-space-form-foot">
        <Button
          className="w-full"
          hierarchy="primary-gray"
          isDisabled={!ready}
          type="submit"
        >
          {messages.home_space_create()}
        </Button>
        <Button className="w-full" hierarchy="tertiary-gray" onPress={onCancel}>
          {messages.people_cancel()}
        </Button>
      </footer>
    </form>
  );
}

/** Every Space's icon filled, or in outline: one preference for all of them. */
function FilledIconsToggle({ isDisabled }: { isDisabled: boolean }) {
  const messages = useCommaMessages();
  const owner = useOptionalCommaClientSettingsOwner();
  if (!owner) return null;
  const filled = owner.settings.spaceIconsFilled;
  return (
    <Tooltip content={messages.home_space_icon_filled()} placement="top">
      <AriaButton
        aria-label={messages.home_space_icon_filled()}
        aria-pressed={filled}
        className="comma-space-icon-filled"
        isDisabled={isDisabled}
        onPress={() => void owner.update({ spaceIconsFilled: !filled })}
      >
        {filled ? <PaintBucketFilledIcon /> : <PaintBucketIcon />}
      </AriaButton>
    </Tooltip>
  );
}

function SpaceIconPickerDialog({
  icon,
  onPick,
}: {
  icon: string | undefined;
  onPick: (icon: string) => void;
}) {
  const messages = useCommaMessages();
  const [tab, setTab] = useState<"icons" | "emoji">(() =>
    isSpaceEmoji(icon) ? "emoji" : "icons"
  );
  const [query, setQuery] = useState("");
  const icons = filterSpaceIcons(query);
  const emojis = filterSpaceEmojis(query);

  return (
    <AriaDialog
      aria-label={messages.home_space_icon()}
      className="comma-space-icon-picker"
    >
      <div className="comma-space-icon-picker-head">
        <div
          aria-label={messages.home_space_icon()}
          className="comma-space-icon-tabs"
          data-active-tab={tab}
          onKeyDown={(e) => {
            if (e.key === "ArrowLeft" || e.key === "ArrowRight") {
              e.preventDefault();
              const next = e.key === "ArrowLeft" ? "icons" : "emoji";
              setTab(next);
              const nextBtn = e.currentTarget.querySelector<HTMLButtonElement>(
                `button[data-tab="${next}"]`
              );
              nextBtn?.focus();
            }
          }}
          role="tablist"
          tabIndex={-1}
        >
          <span aria-hidden className="comma-space-icon-tabs-thumb" />
          <button
            aria-selected={tab === "icons"}
            className="comma-space-icon-tab"
            data-tab="icons"
            onClick={() => setTab("icons")}
            role="tab"
            type="button"
          >
            {messages.home_space_icon_tab_icons()}
          </button>
          <button
            aria-selected={tab === "emoji"}
            className="comma-space-icon-tab"
            data-tab="emoji"
            onClick={() => setTab("emoji")}
            role="tab"
            type="button"
          >
            {messages.home_space_icon_tab_emoji()}
          </button>
        </div>
        <div className="comma-space-icon-tools">
          <div className="comma-space-icon-search">
            <SearchIcon className="comma-space-icon-search-glyph" />
            <input
              aria-label={messages.home_space_icon_search()}
              onChange={(event) => setQuery(event.target.value)}
              placeholder={messages.home_space_icon_search()}
              type="text"
              value={query}
            />
            {query ? (
              <button
                aria-label={messages.common_close()}
                className="comma-space-icon-search-clear"
                onClick={() => setQuery("")}
                type="button"
              >
                <XIcon className="size-3" />
              </button>
            ) : null}
          </div>
          {/* Among the emoji it keeps its place, with nothing to fill. */}
          <FilledIconsToggle isDisabled={tab !== "icons"} />
        </div>
      </div>
      <div className="comma-space-icon-scroll">
        {tab === "icons" ? (
          icons.length > 0 ? (
            <div className="comma-space-icons">
              {icons.map((entry) => (
                <button
                  aria-label={entry.key}
                  aria-pressed={entry.key === icon}
                  key={entry.key}
                  onClick={() => onPick(entry.key)}
                  type="button"
                >
                  <SpaceIcon icon={entry.key} isDefault={false} />
                </button>
              ))}
            </div>
          ) : (
            <p className="comma-space-icon-empty">{messages.home_space_icon_empty()}</p>
          )
        ) : emojis.length > 0 ? (
          <div className="comma-space-icons">
            {emojis.map((entry) => (
              <button
                aria-label={entry.emoji}
                aria-pressed={entry.emoji === icon}
                key={entry.emoji}
                onClick={() => onPick(entry.emoji)}
                type="button"
              >
                <SpaceIcon icon={entry.emoji} isDefault={false} />
              </button>
            ))}
          </div>
        ) : (
          <p className="comma-space-icon-empty">{messages.home_space_icon_empty()}</p>
        )}
      </div>
    </AriaDialog>
  );
}

export function SpaceIconPickerPopover({
  icon,
  isOpen,
  onChange,
  onOpenChange,
  placement = "top",
  triggerRef,
}: {
  icon: string | undefined;
  isOpen: boolean;
  onChange: (icon: string) => void;
  onOpenChange: (open: boolean) => void;
  placement?: "top" | "bottom start";
  triggerRef: RefObject<HTMLElement | null>;
}) {
  return (
    <MenuPopover
      isOpen={isOpen}
      onOpenChange={onOpenChange}
      placement={placement}
      triggerRef={triggerRef}
    >
      {isOpen ? (
        <SpaceIconPickerDialog
          icon={icon}
          onPick={(next) => {
            onChange(next);
            onOpenChange(false);
          }}
        />
      ) : null}
    </MenuPopover>
  );
}

export function SpaceIconPicker({
  icon,
  onChange,
}: {
  icon: string | undefined;
  onChange: (icon: string) => void;
}) {
  const messages = useCommaMessages();
  const [open, setOpen] = useState(false);
  const trigger = useRef<HTMLButtonElement>(null);

  return (
    <>
      <AriaButton
        aria-expanded={open}
        aria-haspopup="dialog"
        aria-label={messages.home_space_icon()}
        className="comma-space-icon-field"
        onPress={() => setOpen((was) => !was)}
        ref={trigger}
      >
        <SpaceIcon icon={icon} isDefault={false} />
      </AriaButton>
      <SpaceIconPickerPopover
        icon={icon}
        isOpen={open}
        onChange={onChange}
        onOpenChange={setOpen}
        placement="bottom start"
        triggerRef={trigger}
      />
    </>
  );
}

/** Which Space a widget goes to: "In Today", or a split-pill chevron trigger. */
const spaceInToken = "\u0000";

/**
 * Renders "In [icon] Home" (or locale-ordered equivalent) directly from the live
 * Space record using the single-source `SpaceIcon`, so icon/name/deletion changes
 * propagate immediately without any cached snapshot.
 */
export function SpaceInLabel({ space }: { space: HomeSpaceRecord | undefined }) {
  const messages = useCommaMessages();
  const name = space?.name || messages.nav_home();
  const parts = messages
    .home_widget_in_space({ space: spaceInToken })
    .split(spaceInToken);
  const before = (parts[0] ?? "").trim();
  const after = parts.slice(1).join("").trim();
  return (
    <>
      {before ? <span className="comma-space-select-affix">{before}</span> : null}
      <SpaceIcon icon={space?.icon} isDefault={space?.isDefault ?? true} />
      <span className="comma-space-select-name">{name}</span>
      {after ? <span className="comma-space-select-affix">{after}</span> : null}
    </>
  );
}

export function SpaceSelect({
  onChange,
  spaceId,
  spaces,
  trigger = "label",
}: {
  onChange: (spaceId: string) => void;
  spaceId: string;
  spaces: readonly HomeSpaceRecord[];
  trigger?: "label" | "chevron" | undefined;
}) {
  const messages = useCommaMessages();
  const nameOf = (space: HomeSpaceRecord | undefined) =>
    space?.name || messages.nav_home();
  const current =
    spaces.find((space) => space.id === spaceId) ??
    spaces.find((space) => space.isDefault) ??
    spaces[0];
  const name = nameOf(current);
  const selectedId = current?.id ?? spaceId;
  return (
    <MenuTrigger>
      {trigger === "chevron" ? (
        <AriaButton
          aria-label={messages.home_space_region()}
          className="comma-widget-to-home-trigger"
          data-testid="home-widget-space"
        >
          <ChevronDownIcon />
        </AriaButton>
      ) : (
        <AriaButton
          aria-label={messages.home_widget_in_space({ space: name })}
          className="comma-space-select"
          data-testid="home-widget-space"
        >
          <SpaceInLabel space={current} />
          <ChevronDownIcon />
        </AriaButton>
      )}
      <MenuPopover placement={trigger === "chevron" ? "top end" : "top start"}>
        <Menu
          aria-label={messages.home_space_region()}
          onSelectionChange={(keys) => {
            const [key] = keys === "all" ? [] : keys;
            if (key) onChange(String(key));
          }}
          selectedKeys={[selectedId]}
          selectionMode="single"
        >
          {spaces.map((space) => (
            <MenuItem
              icon={<SpaceIcon icon={space.icon} isDefault={space.isDefault} />}
              id={space.id}
              key={space.id}
              selectionIndicator="check"
            >
              {nameOf(space)}
            </MenuItem>
          ))}
        </Menu>
      </MenuPopover>
    </MenuTrigger>
  );
}
