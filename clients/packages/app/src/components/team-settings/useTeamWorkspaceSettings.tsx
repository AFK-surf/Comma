import {
  getWorkspaceCapabilities,
  type WorkspaceCapability,
} from "@comma/core/contract";
// Settings › Team Workspace: the one group that manages the org of the Team Workspace the app works in. It shows only
// while that workspace is a `kind: "team"` one; its overview is read only while one of its pages shows.
import { isTopicSubscribed, useCall, useCoreIfAny, useTopic } from "@comma/core-client";
import { useCommaI18n, useCommaMessages } from "@comma/i18n/react";
import type { SettingsCategoryGroupDefinition } from "@comma/ui/components/settings";
import { useCallback, useRef } from "react";
import { useActiveWorkspace } from "../activeWorkspace";
import { useTeamSettingsGeneralTab } from "./TeamSettingsGeneralTab";
import { useTeamSettingsMcpTab } from "./TeamSettingsMcpTab";
import { useTeamSettingsMembersTab } from "./TeamSettingsMembersTab";
import { useTeamSettingsPermissionsTab } from "./TeamSettingsPermissionsTab";
import { useTeamSettingsPluginsTab } from "./TeamSettingsPluginsTab";
import { useTeamSettingsSecurityTab } from "./TeamSettingsSecurityTab";
import { useTeamSettingsUsageTab } from "./TeamSettingsUsageTab";
import { teamCategoryIds, type TeamSettingsContext } from "./teamSettingsPrimitives";

const teamIds = new Set<string>(Object.values(teamCategoryIds));

export function isTeamSettingsCategory(id: string): boolean {
  return teamIds.has(id);
}

/** Settings with a Workspace requirement and the page opened when that grant is absent. */
const workspaceSettingsPolicy = new Map<string, [WorkspaceCapability, string]>([
  ["devices", ["localComputers", teamCategoryIds.security]],
  ["compute-node", ["localComputers", teamCategoryIds.security]],
  ["tailscale", ["localComputers", teamCategoryIds.security]],
  ["permissions", ["localComputers", teamCategoryIds.security]],
  ["models", ["personalLlmAccounts", teamCategoryIds.permissions]],
  ["usage-billing", ["personalBilling", teamCategoryIds.usage]],
  ["voice", ["voice", teamCategoryIds.general]],
  ["recommendations", ["personalRecommendations", "general"]],
  ["shared-tasks", ["publicShares", "general"]],
]);

export function unavailableWorkspaceSetting(
  id: string,
  grants: ReadonlySet<WorkspaceCapability>
): string | undefined {
  const rule = workspaceSettingsPolicy.get(id);
  return rule && !grants.has(rule[0]) ? rule[1] : undefined;
}

export function useTeamWorkspaceSettingsGroup({
  activeCategoryId,
  openCategory,
}: {
  activeCategoryId: string;
  openCategory: (id: string) => void;
}): SettingsCategoryGroupDefinition | null {
  const m = useCommaMessages();
  const { locale } = useCommaI18n();
  const call = useCall();
  const client = useCoreIfAny();
  const active = useActiveWorkspace()?.workspace;
  const workspace =
    active && getWorkspaceCapabilities(active).has("orgSettings") ? active.id : "";
  const shown = workspace !== "" && teamIds.has(activeCategoryId);
  const usageShown = shown && activeCategoryId === teamCategoryIds.usage;
  const activeUsageWs = usageShown ? workspace : null;
  const prevUsageWs = useRef<string | null>(null);
  const coldUsageSubscribe = useRef(false);
  if (prevUsageWs.current !== activeUsageWs) {
    prevUsageWs.current = activeUsageWs;
    coldUsageSubscribe.current =
      activeUsageWs !== null &&
      !isTopicSubscribed(client, { topic: "teamAdmin", workspace: activeUsageWs });
  }
  const { value } = useTopic(shown ? { topic: "teamAdmin", workspace } : null);
  const refresh = useCallback(() => {
    if (workspace) void call("teamAdmin.refresh", { workspace }).catch(() => undefined);
  }, [call, workspace]);
  const ctx: TeamSettingsContext = {
    workspace,
    value,
    m,
    locale,
    refresh,
    openCategory,
  };

  const general = useTeamSettingsGeneralTab(ctx);
  const members = useTeamSettingsMembersTab(
    ctx,
    shown && activeCategoryId === teamCategoryIds.members
  );
  const permissions = useTeamSettingsPermissionsTab(
    ctx,
    shown && activeCategoryId === teamCategoryIds.permissions
  );
  const security = useTeamSettingsSecurityTab(ctx);
  const plugins = useTeamSettingsPluginsTab(
    ctx,
    shown && activeCategoryId === teamCategoryIds.plugins
  );
  const mcp = useTeamSettingsMcpTab(
    ctx,
    shown && activeCategoryId === teamCategoryIds.mcp
  );
  const usage = useTeamSettingsUsageTab(ctx, usageShown, coldUsageSubscribe.current);

  if (!workspace) return null;
  return {
    id: "team-workspace",
    label: m.settings_group_team_workspace({
      name: active?.orgName || active?.name || m.workspace_team_badge(),
    }),
    categories: [general, members, permissions, security, plugins, mcp, usage],
  };
}
