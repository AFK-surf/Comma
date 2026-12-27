import type { HTMLAttributes, Key, ReactNode } from "react";
import { TitleSwap } from "../title-swap";
import { cx } from "../utils";

/** Highlights a row on its own hover. */
export const inboxItemHover = "hover:bg-sidebar-bg-item";

export type InboxItemBadgeTone =
  | "gray"
  | "brand"
  | "success"
  | "warning"
  | "error"
  | "orange"
  | "purple"
  | "pink";

/**
 * How a badge's glyph makes the badge, always one solid shape, never a round glyph in a second disc. `disc`: a glyph of
 * any shape, small on a disc of the tone. `round`: a round filled glyph, the badge whole, its sign cut out of it. `bare`:
 * a glyph with no ground at all, a loader's spokes.
 */
export type InboxItemBadgeShape = "disc" | "round" | "bare";

const badgeShapeClasses: Record<InboxItemBadgeShape, string> = {
  disc: "size-[10px] text-bg-primary",
  // Its round fills 21 of its 24 box: 16px across. The sign shows the page's ground, whatever the row's is.
  round:
    "size-[18.286px] [background:radial-gradient(circle,var(--color-bg-primary)_6px,transparent_6.5px)]",
  bare: "size-[14px]",
};

/** A badge's one solid colour. A glyph on a disc is in the page's ground on it. */
const badgeToneClasses: Record<InboxItemBadgeTone, string> = {
  gray: "text-utility-gray-700",
  brand: "text-utility-brand-700",
  success: "text-fg-success-primary",
  warning: "text-fg-warning-primary",
  error: "text-fg-error-primary",
  orange: "text-utility-orange-700",
  purple: "text-utility-purple-700",
  pink: "text-utility-pink-700",
};

export interface InboxItemProps extends Omit<HTMLAttributes<HTMLDivElement>, "title"> {
  /** Who the notification is from, 32px: a person's avatar, or the mark of the app or Agent that did it. */
  avatar: ReactNode;
  /** Who the avatar is, shown when the pointer rests on it (the row's own name says it to assistive technology). */
  avatarLabel?: string | undefined;
  /** What happened, as a small glyph on the avatar's corner: a Task's status, a request, an invite, a join. */
  badge?: ReactNode;
  /** The badge's colour: its fill and glyph. */
  badgeTone?: InboxItemBadgeTone;
  badgeShape?: InboxItemBadgeShape;
  /** Unread: a dot before the title, and the title at full ink. Read rows go quiet. */
  unread?: boolean;
  title: ReactNode;
  /** What the row names: a text title renamed for the same one transitions in place (`TitleSwap`). */
  titleIdentity?: Key | undefined;
  /**
   * A small line over the title naming whose or what the notification is (a thread's Task, who spoke), with the time
   * at its end. The title under it is then the message itself, in full ink.
   */
  eyebrow?: ReactNode | undefined;
  /**
   * A small line under it all saying where the notification is (the thread, the Task together). Without an eyebrow or a
   * subtitle it is the second line itself, the time at its end.
   */
  footer?: ReactNode | undefined;
  /** The footer's own classes: room it keeps at its end for the row's actions while they show. */
  footerClassName?: string | undefined;
  /** The message reads quieter: a muted thread. */
  quiet?: boolean | undefined;
  /** The second line: what was said or what came of it. */
  subtitle?: ReactNode;
  /** The time on the second line, at the end. */
  time?: ReactNode;
  selected?: boolean;
}

/**
 * One notification in the Inbox, laid out the same for every kind: who it is from (avatar, with what happened as a
 * badge on it), the title over one line of what was said, and the time at the end.
 */
export const InboxItem = ({
  avatar,
  avatarLabel,
  badge,
  badgeTone = "gray",
  badgeShape = "disc",
  unread = false,
  title,
  titleIdentity,
  eyebrow,
  footer,
  footerClassName,
  quiet = false,
  subtitle,
  time,
  selected = false,
  className,
  ...rest
}: InboxItemProps) => {
  // Three lines: an eyebrow over the title and a footer under it. Else two: the title over its second line.
  const layered = Boolean(eyebrow);
  const footerLine = footer ? (
    <span
      className={cx(
        "flex min-w-0 items-center gap-xs text-xs leading-4 font-normal text-tertiary",
        // Under a third line, set back a little further from the message than the eyebrow is; as the second, beside the
        // time.
        layered ? "mt-[2px]" : "flex-1",
        footerClassName
      )}
      data-slot="inbox-item-footer"
    >
      {footer}
    </span>
  ) : null;
  // Two lines: the footer takes the subtitle's place when there is none.
  const footerIsSecondLine = !layered && subtitle === undefined && footerLine !== null;
  // The title is the message under an eyebrow: full ink, read or not. Else it reads quiet once read.
  const titleTone = eyebrow
    ? cx(
        unread ? "font-medium" : "font-normal",
        quiet ? "text-secondary" : "text-primary"
      )
    : unread
      ? "font-medium text-primary"
      : "font-normal text-secondary";
  const timeSlot = time ? (
    <span
      className="shrink-0 whitespace-nowrap font-normal text-quaternary tabular-nums"
      data-slot="inbox-item-time"
    >
      {time}
    </span>
  ) : null;
  return (
    <div
      className={cx(
        "comma-inbox-item flex w-full gap-lg overflow-hidden rounded-[var(--comma-inbox-item-radius,var(--radius-xl))] px-lg text-sm leading-5 tracking-[-0.14px] outline-none",
        // A row of three lines takes a little more room above and below.
        layered
          ? "py-[10px]"
          : "py-[var(--comma-inbox-item-padding,var(--spacing-md))]",
        // Lines over or under the title hang from the top, the avatar level with the first; two sit centred.
        layered ? "items-start" : "items-center",
        // Unread, it sits on a soft ground of its own, between the panel's and a hovered or selected row's (dark has no
        // token between them: half of each); hovered or selected, the row's own ground takes over.
        selected
          ? "bg-sidebar-bg-item"
          : unread &&
              "bg-(--comma-inbox-unread-bg) [--comma-inbox-unread-bg:var(--color-bg-tertiary)] dark:[--comma-inbox-unread-bg:color-mix(in_oklab,var(--color-main-panel-bg),var(--color-sidebar-bg-item))]",
        className
      )}
      data-selected={selected ? "true" : undefined}
      data-slot="inbox-item"
      data-unread={unread ? "true" : undefined}
      {...rest}
    >
      <span
        aria-hidden
        // Initials sit on a deeper gray than elsewhere, in secondary ink to keep their contrast, and avatars draw no
        // hairline ring: rows are not white.
        className={cx(
          "relative inline-flex size-8 shrink-0 items-center justify-center [--color-avatar-bg:var(--color-utility-gray-300)] [--color-avatar-profile-photo-border:transparent] [--color-text-tertiary:var(--color-text-secondary)]",
          layered ? "mt-[2px]" : undefined
        )}
        data-slot="inbox-item-avatar"
        title={avatarLabel}
      >
        {/* The badge sits in a hole cut out of the avatar, so whatever is behind the row shows around it: no
          painted ring to match the row's background. The cutout box takes in the avatar's hairline ring. */}
        <span
          className={cx(
            "-m-px inline-flex p-px",
            Boolean(badge) &&
              "[mask-image:radial-gradient(circle_at_calc(100%_-_4px)_calc(100%_-_4px),transparent_9.5px,#000_10px)]"
          )}
        >
          {avatar}
        </span>
        {badge ? (
          <span
            className={cx(
              "absolute -right-[5px] -bottom-[5px] inline-flex size-[16px] items-center justify-center rounded-full",
              badgeToneClasses[badgeTone],
              badgeShape === "disc" && "bg-current"
            )}
            data-slot="inbox-item-badge"
            data-tone={badgeTone}
          >
            <span
              className={cx(
                "comma-icon-slot inline-flex shrink-0 [&_svg]:size-full [&_svg]:!text-current",
                badgeShapeClasses[badgeShape]
              )}
            >
              {badge}
            </span>
          </span>
        ) : null}
      </span>
      <span className="flex min-w-0 flex-1 flex-col gap-xxs">
        {eyebrow ? (
          <span
            className="flex min-w-0 items-center gap-lg text-xs leading-4 font-normal text-tertiary"
            data-slot="inbox-item-eyebrow"
          >
            <span className="min-w-0 flex-1 truncate">{eyebrow}</span>
            {timeSlot}
          </span>
        ) : null}
        <span className="flex min-w-0 items-center">
          <span className="flex min-w-0 flex-1 items-center overflow-clip">
            {/* Unread: a dot just before the title, which steps aside for it; read, the dot folds away. */}
            <span
              aria-hidden
              className="task-list-item-dot-track inline-flex shrink-0 items-center"
              data-slot="task-list-item-dot"
              data-state={unread ? "visible" : "hidden"}
            >
              <span className="task-list-item-dot-inner inline-flex shrink-0 items-center">
                <span className="size-2 shrink-0 rounded-full bg-brand-solid" />
              </span>
            </span>
            {typeof title === "string" ? (
              <TitleSwap
                className={cx("min-w-0 flex-1 truncate text-left", titleTone)}
                data-slot="task-list-item-title"
                identity={titleIdentity}
                text={title}
              />
            ) : (
              <span
                className={cx("min-w-0 flex-1 truncate text-left", titleTone)}
                data-slot="task-list-item-title"
              >
                {title}
              </span>
            )}
          </span>
        </span>
        {layered && !subtitle ? null : (
          <span className="flex min-w-0 items-center gap-lg">
            {footerIsSecondLine ? (
              footerLine
            ) : (
              <span
                className="min-w-0 flex-1 truncate text-left font-normal text-tertiary"
                data-slot="inbox-item-subtitle"
              >
                {subtitle}
              </span>
            )}
            {layered ? null : timeSlot}
          </span>
        )}
        {footerIsSecondLine ? null : footerLine}
      </span>
    </div>
  );
};
