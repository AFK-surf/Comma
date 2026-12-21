import {
  useCall,
  useTopic,
  type PluginActivity,
  type PluginRow,
} from "@comma/core-client";
import { settingsCompactButtonClassName } from "@comma/ui/components/settings-panel";
import { Button } from "@comma/ui/components/Button";
import type { SettingsCategoryDefinition } from "@comma/ui/components/settings";
import type {
  SettingsPanelItem,
  SettingsPanelSection,
} from "@comma/ui/components/settings-panel";
import { useEffect, useState } from "react";
import { usePluginInstall } from "../plugins/pluginInstall";
import { PluginColabUninstallDialog } from "../plugins/PluginColabUninstallDialog";
import { PluginBrandArtwork } from "../plugins/PluginBrandArtwork";
import { PluginScanDialog } from "../plugins/PluginScanDialog";
import { TeamPluginConfiguration } from "./TeamPluginConfiguration";
import {
  teamCategoryIds,
  teamStateSections,
  type Messages,
  type TeamSettingsContext,
} from "./teamSettingsPrimitives";
import { useSettingsSubpage } from "../settingsPageTrail";

/** What an in-flight operation on a plugin row says; none while it is idle. */
function activityLabel(m: Messages, activity: PluginActivity): string | undefined {
  switch (activity) {
    case "authorizing":
      return m.team_settings_plugins_signing_in();
    case "installing":
    case "scanning":
    case "verifying":
      return m.team_settings_plugins_installing();
    case "reauthorizing":
      return m.team_settings_plugins_reconnecting();
    case "uninstalling":
      return m.team_settings_plugins_uninstalling();
    case "idle":
      return undefined;
  }
}

export function useTeamSettingsPluginsTab(
  ctx: TeamSettingsContext,
  active: boolean
): SettingsCategoryDefinition {
  const { m, workspace } = ctx;
  const call = useCall();
  const install = usePluginInstall();
  const overview = ctx.value?.overview;
  const { value } = useTopic(
    active && overview ? { topic: "plugins", workspace } : null
  );
  const [selected, setSelected] = useState<string>();
  const [confirmColab, setConfirmColab] = useState(false);
  useEffect(() => {
    setSelected(undefined);
    setConfirmColab(false);
  }, [active, workspace]);

  const base = {
    compact: true,
    id: teamCategoryIds.plugins,
    icon: "team-plugins" as const,
    label: m.team_settings_plugins(),
    keywords: ["plugins", "skills", "插件", "技能"],
  };
  // A plugin's page is a step back and forward go through.
  useSettingsSubpage(
    teamCategoryIds.plugins,
    "team-plugins.plugin",
    selected,
    selected,
    setSelected
  );
  const state = teamStateSections(ctx, "team.plugins");
  if (!active || state || !overview) return { ...base, sections: state ?? [] };

  const ready = value?.status === "ready" && value.workspace === workspace;
  if (!ready && value?.status !== "empty") {
    const failed = value?.status === "error" && value.workspace === workspace;
    return {
      ...base,
      sections: [
        {
          id: "team.plugins.status",
          title: "",
          items: [
            failed
              ? {
                  id: "team.plugins.catalog-status",
                  title: m.team_settings_plugins(),
                  status: { label: m.plugins_load_failed(), color: "error" },
                  control: {
                    type: "button",
                    label: m.common_retry(),
                    onPress: () =>
                      void call("plugins.refresh", { workspace }).catch(
                        () => undefined
                      ),
                  },
                }
              : {
                  id: "team.plugins.catalog-status",
                  title: m.team_settings_plugins_loading(),
                  status: { label: m.common_loading(), color: "gray", loading: true },
                },
          ],
        },
      ],
    };
  }

  // The topic's visible ids already apply its Team Workspace catalog policy.
  const catalog = ready ? value : undefined;
  const byId = new Map((catalog?.plugins ?? []).map((plugin) => [plugin.id, plugin]));
  const rows = (ids: string[]) => ids.flatMap((id) => byId.get(id) ?? []);
  const installed = rows(catalog?.installed ?? []);
  const available = rows(
    (catalog?.categories ?? []).flatMap((category) => category.plugins)
  );
  const chosen = installed.find((plugin) => plugin.id === selected);
  const scanning = [...installed, ...available].find(
    (plugin) => plugin.activity === "scanning" && plugin.scan
  );
  const add = (plugin: PluginRow) =>
    void install.install({ workspaceId: workspace, pluginId: plugin.id });
  const uninstall = (plugin: PluginRow) =>
    void call("plugin.uninstall", { workspace, plugin: plugin.id }).catch(
      () => undefined
    );

  const items = (plugins: PluginRow[], inWorkspace: boolean): SettingsPanelItem[] =>
    plugins.map((plugin) => {
      const progress = activityLabel(m, plugin.activity);
      return {
        id: `team.plugins.${plugin.id}`,
        title: plugin.name,
        icon: <PluginBrandArtwork brand={plugin.brand} name={plugin.name} />,
        density: "dense",
        ...(plugin.summary ? { description: plugin.summary } : {}),
        ...(progress
          ? { status: { label: progress, color: "gray", loading: true } }
          : {}),
        ...(inWorkspace ? { onPressTitle: () => setSelected(plugin.id) } : {}),
        control: {
          type: "button",
          label: inWorkspace ? m.plugins_manage() : m.team_settings_plugins_install(),
          ...(inWorkspace ? { tone: "quiet" as const } : {}),
          disabled: plugin.activity !== "idle" && plugin.activity !== "authorizing",
          onPress: () => (inWorkspace ? setSelected(plugin.id) : add(plugin)),
        },
      };
    });

  const sections: SettingsPanelSection[] = [
    {
      id: "team.plugins.workspace",
      title: m.team_settings_plugins_workspace(),
      items: installed.length
        ? items(installed, true)
        : [{ id: "team.plugins.none", title: m.team_settings_plugins_none() }],
    },
    {
      id: "team.plugins.catalog",
      title: m.team_settings_plugins_catalog(),
      items: available.length
        ? items(available, false)
        : [
            {
              id: "team.plugins.catalog-empty",
              title: installed.length
                ? m.team_settings_plugins_catalog_empty()
                : m.team_settings_plugins_catalog_none(),
            },
          ],
    },
  ];

  const detail: SettingsCategoryDefinition["detail"] = chosen
    ? {
        id: chosen.id,
        title: chosen.name,
        backLabel: m.plugins_back(),
        onBack: () => setSelected(undefined),
        ...(chosen.summary ? { description: chosen.summary } : {}),
        ...(!chosen.locked
          ? {
              titleAction: (
                <Button
                  className={settingsCompactButtonClassName}
                  hierarchy="secondary-gray"
                  size="medium"
                  isDisabled={
                    chosen.activity !== "idle" && chosen.activity !== "authorizing"
                  }
                  onPress={() => {
                    if (chosen.id === "google-colab") setConfirmColab(true);
                    else uninstall(chosen);
                  }}
                >
                  {m.plugins_uninstall()}
                </Button>
              ),
            }
          : {}),
        content: (
          <TeamPluginConfiguration
            key={chosen.id}
            plugin={chosen}
            workspace={workspace}
          />
        ),
      }
    : undefined;

  let overlay;
  if (scanning?.scan) {
    overlay = (
      <PluginScanDialog
        name={scanning.name}
        url={scanning.scan.url}
        step={scanning.scan.step}
        onCancel={() =>
          install.cancel({ workspaceId: workspace, pluginId: scanning.id })
        }
      />
    );
  } else if (confirmColab && chosen?.id === "google-colab") {
    overlay = (
      <PluginColabUninstallDialog
        onClose={() => setConfirmColab(false)}
        onUninstall={() => uninstall(chosen)}
      />
    );
  }

  return {
    ...base,
    sections,
    ...(detail ? { detail } : {}),
    ...(overlay ? { overlay } : {}),
  };
}
