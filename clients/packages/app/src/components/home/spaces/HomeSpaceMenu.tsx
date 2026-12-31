/* oxlint-disable jsx-a11y/no-autofocus -- a menu opened by a key starts on its first item. */
import { formatRelativeTime } from "@comma/i18n";
import { useCommaLocale, useCommaMessages } from "@comma/i18n/react";
import { uiClock } from "@comma/ui/clock";
import {
  ArrowRightIcon,
  ArrowUndoIcon,
  ChevronRightSmallIcon,
  EditBigIcon,
  LayoutGridIcon,
  PaintBrushIcon,
  ReloadIcon,
  ShareIcon,
  SparklesIcon,
  TrashCanIcon,
} from "@comma/ui/components/icons";
import {
  Menu,
  MenuItem,
  MenuPopover,
  MenuSeparator,
  menuSectionHeaderClasses,
  SubmenuTrigger,
  type MenuPointerOffsets,
} from "@comma/ui/components/menu";
import { motionDuration, spacing } from "@comma/ui/tokens";
import { Header, MenuSection } from "react-aria-components";
import { useAfterMenu } from "./afterMenu";
import {
  isMaking,
  type HomeSpaceRecord,
  type HomeWidgetRecord,
} from "./homeLayoutModel";
import { homeWidgetSizes, type HomeWidgetSize } from "./widgetGrid";
import { SpaceIcon } from "./spaceIcons";

export type HomeMenuTarget =
  | {
      kind: "space";
      space: HomeSpaceRecord;
      /** Nothing stands in it: there is no layout to edit. */
      bare: boolean;
    }
  | {
      kind: "widget";
      widget: HomeWidgetRecord;
      /** It has both sizes. */
      sized: boolean;
      /** When what it shows was last new; absent where nobody can say. */
      updatedAt?: number | undefined;
    };

/** One menu for the left side: a Space's opens at the pointer, a widget's under its card. */
export interface HomeMenuState {
  target: HomeMenuTarget;
  trigger: { current: HTMLElement | null };
  offsets: MenuPointerOffsets | null;
}

export interface HomeSpaceMenuActions {
  edit: (space: HomeSpaceRecord) => void;
  theme: (space: HomeSpaceRecord) => void;
  changeIcon: (space: HomeSpaceRecord) => void;
  rename: (space: HomeSpaceRecord) => void;
  deleteSpace: (space: HomeSpaceRecord) => void;
  /** Turns the composer to the widget. */
  reply?: ((widget: HomeWidgetRecord) => void) | undefined;
  /** Asks Comma to bring what the widget shows up to date. */
  refresh?: ((widget: HomeWidgetRecord) => void) | undefined;
  /** Opens the Share as Image poster dialog for a ready widget. */
  share?: ((widget: HomeWidgetRecord) => void) | undefined;
  resize: (widget: HomeWidgetRecord, size: HomeWidgetSize) => void;
  send: (widget: HomeWidgetRecord, spaceId: string) => void;
  remove: (widget: HomeWidgetRecord) => void;
}

export function HomeSpaceMenu({
  actions,
  editing,
  isOpen,
  onOpenChange,
  refreshingWidgetIds,
  spaces,
  state,
}: {
  actions: HomeSpaceMenuActions;
  /** The Space whose layout is being edited. */
  editing: string | undefined;
  isOpen: boolean;
  onOpenChange: (open: boolean) => void;
  refreshingWidgetIds?: ReadonlySet<string> | undefined;
  spaces: readonly HomeSpaceRecord[];
  state: HomeMenuState;
}) {
  const messages = useCommaMessages();
  const { offsets, target, trigger } = state;
  const close = () => onOpenChange(false);
  const afterMenu = useAfterMenu(isOpen);
  return (
    <MenuPopover
      className={
        target.kind === "widget" ? "min-w-48 comma-widget-menu-popover" : "min-w-48"
      }
      crossOffset={offsets?.crossOffset ?? 0}
      dismissControlledNonModalOnInteractOutside
      isNonModal
      isOpen={isOpen}
      offset={offsets?.offset ?? spacing.md}
      onOpenChange={onOpenChange}
      placement={
        offsets ? "right top" : target.kind === "space" ? "top" : "bottom start"
      }
      triggerRef={trigger}
    >
      {target.kind === "space" ? (
        <Menu
          aria-label={target.space.name || messages.nav_home()}
          autoFocus="first"
          data-testid="home-space-menu"
          onClose={close}
        >
          {target.bare && editing !== target.space.id ? null : (
            <MenuItem
              icon={<LayoutGridIcon />}
              id="edit"
              onAction={() => actions.edit(target.space)}
            >
              {editing === target.space.id
                ? messages.home_space_edit_done()
                : messages.home_space_edit()}
            </MenuItem>
          )}
          <MenuItem
            icon={<PaintBrushIcon />}
            id="theme"
            onAction={() => actions.theme(target.space)}
          >
            {messages.home_space_theme_open()}
          </MenuItem>
          <MenuItem
            icon={<SparklesIcon />}
            id="change-icon"
            onAction={() => afterMenu(() => actions.changeIcon(target.space))}
          >
            {messages.home_space_change_icon()}
          </MenuItem>
          <MenuItem
            icon={<EditBigIcon />}
            id="rename"
            onAction={() => afterMenu(() => actions.rename(target.space))}
          >
            {messages.home_space_rename()}
          </MenuItem>
          {target.space.isDefault ? null : (
            <MenuItem
              icon={<TrashCanIcon />}
              id="delete"
              onAction={() => actions.deleteSpace(target.space)}
              tone="destructive"
            >
              {messages.home_space_delete()}
            </MenuItem>
          )}
        </Menu>
      ) : (
        <WidgetMenu
          actions={actions}
          afterMenu={afterMenu}
          close={close}
          editing={editing === target.widget.spaceId}
          refreshing={refreshingWidgetIds?.has(target.widget.id) === true}
          spaces={spaces}
          target={target}
        />
      )}
    </MenuPopover>
  );
}

function WidgetMenu({
  actions,
  afterMenu,
  close,
  editing,
  refreshing,
  spaces,
  target: { sized, updatedAt, widget },
}: {
  actions: HomeSpaceMenuActions;
  afterMenu: (run: () => void) => void;
  close: () => void;
  editing: boolean;
  refreshing: boolean;
  spaces: readonly HomeSpaceRecord[];
  target: Extract<HomeMenuTarget, { kind: "widget" }>;
}) {
  const messages = useCommaMessages();
  const locale = useCommaLocale();
  const now = uiClock.now();
  const others = spaces.filter((space) => space.id !== widget.spaceId);
  const { edit } = actions;
  const reply = isMaking(widget) ? undefined : actions.reply;
  const isPureTaskCard =
    (widget.kind === "loop_ui" || widget.kind === "schedule_ui") && !widget.ui;
  const refresh =
    isMaking(widget) || widget.kind === "builtin" || isPureTaskCard
      ? undefined
      : actions.refresh;
  const share = isMaking(widget) ? undefined : actions.share;
  const hasTopActions = Boolean(reply || refresh || share);
  return (
    <Menu
      aria-label={messages.home_widget_menu()}
      autoFocus="first"
      data-testid="home-widget-menu"
      onClose={close}
    >
      {hasTopActions ? (
        <MenuSection aria-label={messages.home_widget_menu()}>
          {updatedAt === undefined ? null : (
            <Header className={menuSectionHeaderClasses}>
              {now - updatedAt < 60_000
                ? messages.home_widget_updated_now()
                : messages.home_widget_updated({
                    time: formatRelativeTime(updatedAt, locale, now),
                  })}
            </Header>
          )}
          {reply ? (
            <MenuItem
              icon={<ArrowUndoIcon />}
              id="reply"
              onAction={() => afterMenu(() => reply(widget))}
            >
              {messages.home_widget_reply()}
            </MenuItem>
          ) : null}
          {refresh ? (
            <MenuItem
              icon={<ReloadIcon />}
              id="refresh"
              isDisabled={refreshing}
              onAction={() => {
                if (!refreshing) refresh(widget);
              }}
            >
              {messages.home_widget_refresh()}
            </MenuItem>
          ) : null}
          {share ? (
            <MenuItem
              icon={<ShareIcon />}
              id="share"
              onAction={() => afterMenu(() => share(widget))}
            >
              {messages.chat_share_image_dialog_title()}
            </MenuItem>
          ) : null}
        </MenuSection>
      ) : null}
      {hasTopActions ? <MenuSeparator /> : null}
      {sized ? (
        <MenuSection
          aria-label={messages.home_widget_size()}
          disallowEmptySelection
          onSelectionChange={(keys) => {
            const size = homeWidgetSizes.find((one) => keys !== "all" && keys.has(one));
            if (size && size !== widget.size) actions.resize(widget, size);
          }}
          selectedKeys={[widget.size]}
          selectionMode="single"
        >
          <Header className={menuSectionHeaderClasses}>
            {messages.home_widget_size()}
          </Header>
          {homeWidgetSizes.map((size) => (
            <MenuItem id={size} key={size} selectionIndicator="check">
              {size === "large"
                ? messages.home_widget_size_large()
                : size === "medium"
                  ? messages.home_widget_size_medium()
                  : messages.home_widget_size_small()}
            </MenuItem>
          ))}
        </MenuSection>
      ) : null}
      {sized ? <MenuSeparator /> : null}
      {others.length > 0 ? (
        <SubmenuTrigger delay={motionDuration.submenuOpenDelay}>
          <MenuItem
            icon={<ArrowRightIcon />}
            id="move"
            shortcut={<ChevronRightSmallIcon className="size-4" />}
          >
            {messages.home_widget_move()}
          </MenuItem>
          <MenuPopover offset={0} placement="right top">
            <Menu aria-label={messages.home_widget_move()}>
              {others.map((space) => (
                <MenuItem
                  icon={<SpaceIcon icon={space.icon} isDefault={space.isDefault} />}
                  id={space.id}
                  key={space.id}
                  onAction={() => actions.send(widget, space.id)}
                >
                  {space.name || messages.nav_home()}
                </MenuItem>
              ))}
            </Menu>
          </MenuPopover>
        </SubmenuTrigger>
      ) : null}
      <MenuItem
        icon={<LayoutGridIcon />}
        id="edit"
        onAction={() => {
          const space = spaces.find(({ id }) => id === widget.spaceId);
          if (space) edit(space);
        }}
      >
        {editing ? messages.home_space_edit_done() : messages.home_space_edit()}
      </MenuItem>
      <MenuSeparator />
      <MenuItem
        icon={<TrashCanIcon />}
        id="remove"
        onAction={() => actions.remove(widget)}
        tone="destructive"
      >
        {messages.common_remove()}
      </MenuItem>
    </Menu>
  );
}
