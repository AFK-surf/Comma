import type { WorkspaceSummary } from "@comma/core/contract";
import { Avatar } from "@comma/ui/components/avatar";
import {
  blue,
  blueLight,
  cyan,
  fuchsia,
  green,
  indigo,
  orangeDark,
  pink,
  purple,
  rose,
  teal,
  violet,
} from "@comma/ui/tokens";
import { useAvatarUrl } from "./useProfileAvatarUrl";

// The colours a team workspace without an icon takes by its name, as Linear's do: saturated, under white initials.
const workspaceTints = [
  blue[500],
  indigo[500],
  violet[500],
  purple[500],
  fuchsia[500],
  pink[500],
  rose[500],
  orangeDark[500],
  green[600],
  teal[600],
  cyan[600],
  blueLight[600],
] as const;

// A face in a menu or dropdown row is 20 px, so the label sits the row's own gap away.
export const menuFaceClasses = "[&>img]:size-5 [&>span]:size-5";

/** The same colour for the same name on every device. */
export function workspaceTint(name: string): string {
  let hash = 0;
  for (const char of name) hash = (Math.imul(hash, 31) + char.codePointAt(0)!) >>> 0;
  return workspaceTints[hash % workspaceTints.length]!;
}

/**
 * A team or guest workspace's face on a rounded square: its org icon where it has one
 * (Settings › Team Workspace › General), else its initials in white on a colour taken from its name.
 */
export function TeamWorkspaceAvatar({
  workspace,
  size,
}: {
  workspace: Pick<WorkspaceSummary, "id" | "kind" | "name" | "orgName" | "orgIconHash">;
  /** `compact`: in a menu or dropdown row (20 px); `sm`: on the rail. */
  size: "compact" | "sm";
}) {
  const team = workspace.kind === "team";
  const iconUrl = useAvatarUrl(
    team && workspace.orgIconHash
      ? { source: "org-icon", workspace: workspace.id, revision: workspace.orgIconHash }
      : undefined
  );
  const name = workspace.orgName || workspace.name;
  return (
    <Avatar
      alt={name}
      name={name}
      shape="square"
      size={size === "compact" ? "xs" : "sm"}
      {...(size === "compact" ? { className: menuFaceClasses } : {})}
      {...(iconUrl ? { src: iconUrl } : {})}
      {...(team ? { tint: workspaceTint(name) } : {})}
    />
  );
}
