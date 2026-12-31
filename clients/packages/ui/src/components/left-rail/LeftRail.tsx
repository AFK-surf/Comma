import { useCommaMessages } from "@comma/i18n/react";
import type { ReactNode, RefObject } from "react";
import { Button as AriaButton, Focusable } from "react-aria-components";
import {
  HomeFilledIcon,
  InboxIcon,
  ListChecksIcon,
  PuzzleIcon,
  SettingsIcon,
} from "../icons";
import { cx, definedProps } from "../utils";

/**
 * Rendered width of the icon rail. The product shell publishes it as
 * `--comma-sidebar-rail-width` so the layout slot and the shell's width math
 * read one value.
 */
export const LEFT_RAIL_WIDTH = 44;

export interface LeftRailItem {
  id: string;
  label: string;
  /** SVG glyphs are sized to 18px; other content, such as avatars, keeps its size. */
  icon: ReactNode;
  /**
   * Circular unread pip at the top-right of the icon slot. Same blue as Inbox
   * row attention dots.
   */
  badge?: boolean;
  className?: string;
  href?: string;
  /** Anchors an item tooltip on the visible icon slot, not the full-width row. */
  iconRef?: RefObject<HTMLSpanElement | null>;
  /** Shape of the 28px hover/selected icon slot. Defaults to `"square"`. */
  iconShape?: "circle" | "square";
  selected?: boolean;
  /** Owns the press; a linked item then navigates through this, not its href. */
  onPress?: () => void;
  /** Called on hover or focus so the destination can warm its data before a press lands. */
  onPrepare?: () => void;
}

export interface LeftRailProps {
  items?: LeftRailItem[];
  /** The item pinned to the foot of the rail (the product puts Settings there). */
  footerItem?: LeftRailItem;
  navLabel?: string;
}

export const leftRailNavClassName = "flex w-full min-w-0 flex-col items-center gap-xs";

const leftRailItemClassName = (item: LeftRailItem) =>
  cx(
    "group/left-rail-item flex w-full min-w-0 flex-col items-center justify-center overflow-hidden rounded-lg border-0 bg-transparent px-xs py-0 no-underline outline-none",
    item.className
  );

const LeftRailItemContent = ({ item }: { item: LeftRailItem }) => (
  <span className="flex w-full min-w-0 flex-col items-center">
    {/* The selected and hovered states paint a uniform 28x28 slot (rounded square
        by default, circle when `iconShape="circle"`), matching the wide sidebar's highlight. */}
    <span
      className={cx(
        "relative flex size-7 shrink-0 items-center justify-center text-sidebar-icon-primary transition-colors duration-[50ms] [&_svg]:size-[var(--comma-left-rail-glyph-size,18px)]",
        item.iconShape === "circle"
          ? "rounded-full"
          : "rounded-[var(--comma-left-rail-icon-radius,var(--radius-sm))]",
        item.selected
          ? "bg-sidebar-bg-item"
          : "group-hover/left-rail-item:bg-sidebar-bg-item"
      )}
      data-slot="left-rail-item-icon"
      {...(item.iconRef ? { ref: item.iconRef } : {})}
    >
      {item.icon}
      {item.badge ? (
        <span
          aria-hidden="true"
          className="pointer-events-none absolute right-1 top-0.5 size-[7.2px] rounded-full bg-brand-solid shadow-[0_0_0_1.5px_var(--color-bg-window)]"
          data-slot="left-rail-item-badge"
        />
      ) : null}
    </span>
    <span className="sr-only" data-slot="left-rail-item-label">
      {item.label}
    </span>
  </span>
);

/** Icon-only rail item shared by the product shell and the specimen. */
export const LeftRailItemControl = ({ item }: { item: LeftRailItem }) => {
  const className = leftRailItemClassName(item);
  const stateProps = {
    "data-selected": item.selected ? "true" : "false",
    "data-slot": "left-rail-item",
  } as const;

  if (item.href) {
    return (
      <Focusable>
        <a
          aria-current={item.selected ? "page" : undefined}
          className={cx(className, "focus-visible:shadow-focus-gray")}
          href={item.href}
          onClick={(event) => {
            if (!item.onPress) return;
            // The product routes the press through its router so window
            // history stays in step; the href keeps the item a link.
            event.preventDefault();
            item.onPress();
          }}
          {...(item.onPrepare
            ? { onPointerEnter: item.onPrepare, onFocus: item.onPrepare }
            : {})}
          {...stateProps}
        >
          <LeftRailItemContent item={item} />
        </a>
      </Focusable>
    );
  }

  return (
    <AriaButton
      {...definedProps({
        onPress: item.onPress,
        onHoverStart: item.onPrepare,
        onFocus: item.onPrepare,
      })}
      {...(item.selected ? { "aria-current": "page" as const } : {})}
      // React Aria's own modality, not the browser's: a menu handing focus back to its trigger after a pointer pick
      // still matches native :focus-visible in Chromium, which left a ring round the account item after a
      // workspace switch.
      className={cx(className, "data-[focus-visible]:shadow-focus-gray")}
      {...stateProps}
    >
      <LeftRailItemContent item={item} />
    </AriaButton>
  );
};

const defaultLeftRailItems = (
  m: ReturnType<typeof useCommaMessages>
): LeftRailItem[] => [
  { icon: <HomeFilledIcon />, id: "home", label: m.nav_home(), selected: true },
  { icon: <InboxIcon />, id: "inbox", label: m.nav_inbox() },
  { icon: <ListChecksIcon mode="raw" />, id: "tasks", label: m.nav_tasks() },
  { icon: <PuzzleIcon />, id: "plugins", label: m.nav_plugins() },
];

const defaultLeftRailFooterItem = (
  m: ReturnType<typeof useCommaMessages>
): LeftRailItem => ({
  icon: <SettingsIcon />,
  id: "settings",
  label: m.nav_settings(),
});

/** The narrow app sidebar: a column of icon items with one item pinned to its foot. */
export const LeftRail = ({ items, footerItem, navLabel }: LeftRailProps) => {
  const m = useCommaMessages();
  return (
    <aside
      className="flex h-full shrink-0 flex-col items-center justify-between py-md"
      style={{ width: LEFT_RAIL_WIDTH }}
    >
      <nav aria-label={navLabel ?? m.nav_primary()} className={leftRailNavClassName}>
        {(items ?? defaultLeftRailItems(m)).map((item) => (
          <LeftRailItemControl item={item} key={item.id} />
        ))}
      </nav>
      <LeftRailItemControl item={footerItem ?? defaultLeftRailFooterItem(m)} />
    </aside>
  );
};
