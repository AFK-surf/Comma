import { useCall, useTopic, type PluginRow } from "@comma/core-client";
import { Button } from "@comma/ui/components/Button";
import type { SettingsCategoryDefinition } from "@comma/ui/components/settings";
import type {
  SettingsPanelItem,
  SettingsPanelSection,
} from "@comma/ui/components/settings-panel";
import { useEffect, useState } from "react";
import { usePluginInstall } from "../plugins/pluginInstall";
import { PluginColabUninstallDialog } from "../plugins/PluginColabUninstallDialog";
import { PluginScanDialog } from "../plugins/PluginScanDialog";
import { TeamPluginConfiguration } from "./TeamPluginConfiguration";
import {
  factItem,
  formatCount,
  teamCategoryIds,
  teamStateSections,
  type TeamSettingsContext,
} from "./teamSettingsPrimitives";

export function useTeamSettingsPluginsTab(
  ctx: TeamSettingsContext,
  active: boolean
): SettingsCategoryDefinition {
  const { m, locale, workspace } = ctx;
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
    id: teamCategoryIds.plugins,
    icon: "team-plugins" as const,
    label: m.team_settings_plugins(),
    keywords: ["plugins", "skills", "插件", "技能"],
  };
  const state = teamStateSections(ctx, "team.plugins");
  if (!active || state || !overview) return { ...base, sections: state ?? [] };

  if (value?.status !== "ready" || value.workspace !== workspace) {
    const failed = value?.status === "error" || value?.status === "empty";
    return {
      ...base,
      sections: [
        {
          id: "team.plugins.status",
          title: "",
          items: [
            {
              id: "team.plugins.catalog-status",
              title: failed ? m.plugins_load_failed() : m.team_settings_loading(),
              ...(failed
                ? {
                    control: {
                      type: "button",
                      label: m.common_retry(),
                      onPress: () =>
                        void call("plugins.refresh", { workspace }).catch(
                          () => undefined
                        ),
                    },
                  }
                : {}),
            },
          ],
        },
      ],
    };
  }

  // The topic's visible ids already apply its Team Workspace catalog policy.
  const byId = new Map(value.plugins.map((plugin) => [plugin.id, plugin]));
  const rows = (ids: string[]) => ids.flatMap((id) => byId.get(id) ?? []);
  const installed = rows(value.installed);
  const available = rows(value.categories.flatMap((category) => category.plugins));
  const chosen = installed.find((plugin) => plugin.id === selected);
  const scanning = [...installed, ...available].find(
    (plugin) => plugin.activity === "scanning" && plugin.scan
  );
  const count = (n: number) => formatCount(locale, n);
  const add = (plugin: PluginRow) =>
    void install.install({ workspaceId: workspace, pluginId: plugin.id });
  const uninstall = (plugin: PluginRow) =>
    void call("plugin.uninstall", { workspace, plugin: plugin.id }).catch(
      () => undefined
    );

  const items = (plugins: PluginRow[], inWorkspace: boolean): SettingsPanelItem[] =>
    plugins.map((plugin) => ({
      id: `team.plugins.${plugin.id}`,
      title: plugin.name,
      density: "dense",
      ...(plugin.summary ? { description: plugin.summary } : {}),
      ...(plugin.activity === "authorizing"
        ? {
            status: {
              label: m.team_settings_mcp_needs_authorization(),
              color: "warning",
            },
          }
        : {}),
      control: {
        type: "button",
        label: inWorkspace ? m.plugins_manage() : m.team_settings_plugins_install(),
        disabled: plugin.activity !== "idle" && plugin.activity !== "authorizing",
        onPress: () => (inWorkspace ? setSelected(plugin.id) : add(plugin)),
      },
    }));

  const sections: SettingsPanelSection[] = [
    {
      id: "team.plugins.workspace",
      title: m.team_settings_plugins_workspace(),
      items: [
        {
          ...factItem(
            "team.plugins.count",
            m.team_settings_plugins_count(),
            m.team_settings_plugins_count_value({
              installed: count(installed.length),
              total: count(installed.length + available.length),
            })
          ),
          density: "dense",
        },
        {
          ...factItem(
            "team.plugins.skills",
            m.team_settings_skills_count(),
            overview.skills.available
              ? count(overview.skills.count ?? 0)
              : m.team_settings_unavailable()
          ),
          density: "dense",
        },
        ...(installed.length
          ? items(installed, true)
          : [{ id: "team.plugins.none", title: m.team_settings_plugins_none() }]),
      ],
    },
    {
      id: "team.plugins.catalog",
      title: m.team_settings_plugins_catalog(),
      description: m.team_settings_plugins_catalog_description(),
      items: available.length
        ? items(available, false)
        : [
            {
              id: "team.plugins.catalog-empty",
              title: m.team_settings_plugins_catalog_empty(),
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
              actions: (
                <Button
                  hierarchy="secondary-gray"
                  size="sm"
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
