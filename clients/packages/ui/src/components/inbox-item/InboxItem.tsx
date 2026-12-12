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
  | "orange";

/** A badge's fill and glyph colour, from the utility scales. The glyph's own colour is overridden. */
const badgeToneClasses: Record<InboxItemBadgeTone, string> = {
  gray: "bg-utility-gray-50 [&_svg]:!text-utility-gray-700",
  brand: "bg-utility-brand-50 [&_svg]:!text-utility-brand-700",
  success: "bg-utility-success-50 [&_svg]:!text-utility-success-700",
  warning: "bg-utility-warning-50 [&_svg]:!text-utility-warning-700",
  error: "bg-utility-error-50 [&_svg]:!text-utility-error-700",
  orange: "bg-utility-orange-50 [&_svg]:!text-utility-orange-700",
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
  /** Unread: a dot before the title, and the title at full ink. Read rows go quiet. */
  unread?: boolean;
  title: ReactNode;
  /** What the row names: a text title renamed for the same one transitions in place (`TitleSwap`). */
  titleIdentity?: Key | undefined;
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
  unread = false,
  title,
  titleIdentity,
  subtitle,
  time,
  selected = false,
  className,
  ...rest
}: InboxItemProps) => (
  <div
    className={cx(
      "comma-inbox-item flex w-full items-center gap-lg overflow-hidden rounded-xl px-lg py-md text-sm leading-5 tracking-[-0.14px] outline-none",
      selected && "bg-sidebar-bg-item",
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
      className="relative inline-flex size-8 shrink-0 items-center justify-center [--color-avatar-bg:var(--color-utility-gray-300)] [--color-avatar-profile-photo-border:transparent] [--color-text-tertiary:var(--color-text-secondary)]"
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
            badgeToneClasses[badgeTone]
          )}
          data-slot="inbox-item-badge"
          data-tone={badgeTone}
        >
          <span className="comma-icon-slot inline-flex size-[14px] [&_svg]:size-full">
            {badge}
          </span>
        </span>
      ) : null}
    </span>
    <span className="flex min-w-0 flex-1 flex-col gap-xxs">
      <span className="flex min-w-0 items-center">
        <span className="flex min-w-0 flex-1 items-center overflow-clip">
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
              className={cx(
                "min-w-0 flex-1 truncate text-left",
                unread ? "font-medium text-primary" : "font-normal text-secondary"
              )}
              data-slot="task-list-item-title"
              identity={titleIdentity}
              text={title}
            />
          ) : (
            <span
              className={cx(
                "min-w-0 flex-1 truncate text-left",
                unread ? "font-medium text-primary" : "font-normal text-secondary"
              )}
              data-slot="task-list-item-title"
            >
              {title}
            </span>
          )}
        </span>
      </span>
      <span className="flex min-w-0 items-center gap-lg">
        <span
          className="min-w-0 flex-1 truncate text-left font-normal text-tertiary"
          data-slot="inbox-item-subtitle"
        >
          {subtitle}
        </span>
        {time ? (
          <span
            className="shrink-0 whitespace-nowrap font-normal text-quaternary tabular-nums"
            data-slot="inbox-item-time"
          >
            {time}
          </span>
        ) : null}
      </span>
    </span>
  </div>
);
