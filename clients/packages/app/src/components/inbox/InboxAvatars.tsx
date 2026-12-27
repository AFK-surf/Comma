import type { FileSource } from "@comma/core-client";
import { UserAvatar } from "../UserAvatar";
import { useAvatarUrl } from "../useProfileAvatarUrl";
import { commaProductMarkPathData } from "@comma/config";
import { cx } from "@comma/ui/components/utils";
import type { TaskStatusBucket } from "@comma/i18n";
import type { ReactNode } from "react";
import type {
  InboxItemBadgeShape,
  InboxItemBadgeTone,
} from "@comma/ui/components/inbox-item";
import {
  ArchiveFilledIcon,
  CircleCheckFilledIcon,
  CircleXFilledIcon,
  InfinityFilledIcon,
  LoaderFilledIcon,
  LinearBrandIcon,
  SlackBrandIcon,
  TelegramBrandIcon,
  ToastWarningIcon,
  WechatBrandIcon,
} from "@comma/ui/components/icons";
import {
  FeishuProviderLogo,
  IMessageProviderMark,
  LarkProviderLogo,
  SignalProviderLogo,
  StillfailProviderLogo,
  WeComProviderLogo,
} from "@comma/ui/components/provider-brand-logos";
import type { useCommaMessages } from "@comma/i18n/react";
import {
  taskOriginKey,
  taskOriginLabel,
  type TaskOriginKey,
} from "../tasks/taskOrigin";

type CommaMessages = ReturnType<typeof useCommaMessages>;

/** A person an Inbox row is from, 32px: their avatar, read through `source`; their initials until it arrives or without one. */
export function InboxPersonAvatar({
  email,
  name,
  source,
}: {
  email?: string | null | undefined;
  name?: string | null | undefined;
  source?: FileSource | undefined;
}) {
  const url = useAvatarUrl(source);
  return (
    <UserAvatar
      {...(url ? { avatarUrl: url } : {})}
      displayName={name ?? undefined}
      email={email ?? ""}
      size="sm"
    />
  );
}

/**
 * The apps' own brand colours, from their brand guidelines (and the provider logos' artwork): an app's avatar is its
 * white mark on this disc. Brand assets, not theme tokens: they stay the same in light and dark.
 */
const originBrandColor: Partial<Record<InboxOrigin, string>> = {
  slack: "#4A154B",
  linear: "#5E6AD2",
  telegram: "#26A5E4",
  wechat: "#07C160",
  signal: "#3B45FD",
  feishu: "#3370FF",
  lark: "#3370FF",
  wecom: "#0082EF",
  monoid: "#1C1D20",
};

/**
 * Where a Task's notification comes from when no person sent it, 32px: the chat app or tool it was asked from, a
 * white mark on its brand colour; or Comma, a white mark on a dark disc.
 */
/** The apps a Task's `origin` names that have a mark here: the Tasks filter's platforms, and other chat apps. */
export type InboxOrigin = TaskOriginKey | "imessage" | "wecom";

export const inboxOrigin = (origin: string | undefined): InboxOrigin | undefined =>
  origin === "imessage" || origin === "wecom" ? origin : taskOriginKey(origin);

export function InboxOriginAvatar({ origin }: { origin: string | undefined }) {
  const key = inboxOrigin(origin);
  if (key === "imessage") {
    return (
      <span className="inline-flex size-8 items-center justify-center rounded-full">
        <IMessageProviderMark className="size-8" />
      </span>
    );
  }
  const brand = key ? originBrandColor[key] : undefined;
  return (
    <span
      className={cx(
        "inline-flex size-8 items-center justify-center rounded-full",
        // A brand's white mark on its colour; Comma's in the page's ground on its ink, in either theme.
        brand ? "text-fg-white" : "bg-fg-primary text-bg-primary"
      )}
      {...(brand ? { style: { backgroundColor: brand } } : {})}
    >
      <OriginMark origin={key} />
    </span>
  );
}

function OriginMark({ origin }: { origin: InboxOrigin | undefined }) {
  switch (origin) {
    case "slack":
      return <SlackBrandIcon className="size-[18px]" />;
    case "linear":
      return <LinearBrandIcon className="size-[18px]" />;
    case "telegram":
      return <TelegramBrandIcon className="size-[18px]" />;
    case "wechat":
      return <WechatBrandIcon className="size-[18px]" />;
    case "signal":
    case "feishu":
    case "lark":
    case "wecom": {
      // No one-colour glyph of these: their own logo, as a white silhouette.
      const Logo = {
        signal: SignalProviderLogo,
        feishu: FeishuProviderLogo,
        lark: LarkProviderLogo,
        wecom: WeComProviderLogo,
      }[origin];
      return <Logo className="size-[18px] brightness-0 invert" />;
    }
    case "monoid":
      // still.fail's mark is already white on dark.
      return <StillfailProviderLogo className="size-5" />;
    default:
      return (
        <svg
          aria-hidden
          className="size-[18px]"
          fill="currentColor"
          viewBox="2 2 16 16"
        >
          <path d={commaProductMarkPathData} />
        </svg>
      );
  }
}

/** A Task's status as an Inbox badge: the status's filled glyph and its colour; what waits for the reader, a round "!". */
export function inboxStatusBadge(bucket: TaskStatusBucket): {
  badge: ReactNode;
  badgeTone: InboxItemBadgeTone;
  badgeShape?: InboxItemBadgeShape;
} {
  switch (bucket) {
    case "in_progress":
      return {
        badge: <LoaderFilledIcon className="comma-task-status-spin" />,
        badgeTone: "gray",
        badgeShape: "bare",
      };
    case "needs_review":
      return {
        badge: <ToastWarningIcon />,
        badgeTone: "warning",
        badgeShape: "round",
      };
    case "done":
      return {
        badge: <CircleCheckFilledIcon />,
        badgeTone: "success",
        badgeShape: "round",
      };
    case "cancelled":
      return {
        badge: <CircleXFilledIcon />,
        badgeTone: "error",
        badgeShape: "round",
      };
    case "loops":
      return { badge: <InfinityFilledIcon />, badgeTone: "brand" };
    case "archived":
      return { badge: <ArchiveFilledIcon />, badgeTone: "gray" };
  }
}

/** The name of where a Task came from, as its avatar's hover label says it. */
export function inboxOriginLabel(messages: CommaMessages, origin: string | undefined) {
  const key = inboxOrigin(origin);
  if (key === "imessage") return messages.task_panel_origin_imessage();
  if (key === "wecom") return messages.task_panel_origin_wecom();
  return taskOriginLabel(messages, key ?? "comma");
}
