import { useTopic, type PluginRow } from "@comma/core-client";
import { settingsCompactButtonClassName } from "@comma/ui/components/settings-panel";
import { useCommaMessages } from "@comma/i18n/react";
import { Button } from "@comma/ui/components/Button";
import { PluginDetailSection, PluginResourceRow } from "@comma/ui/components/plugins";
import { PersonalImSettingsSection } from "../plugins/PersonalImSettingsSection";
import { PluginBrandArtwork } from "../plugins/PluginBrandArtwork";
import { usePluginInstall } from "../plugins/pluginInstall";
import { PluginPersonalSources, withMcpGrants } from "../plugins/PluginPersonalSources";
import { PluginToolGroups } from "../plugins/PluginToolGroups";
import { usePluginPersonalSources } from "../plugins/usePluginPersonalSources";

export function TeamPluginConfiguration({
  plugin,
  workspace,
}: {
  plugin: PluginRow;
  workspace: string;
}) {
  const m = useCommaMessages();
  const install = usePluginInstall();
  const personalSources = usePluginPersonalSources({
    pluginId: plugin.id,
    workspaceId: workspace,
  });
  const { value: workspacesState } = useTopic({ topic: "workspaces" });
  const groupId = workspacesState?.workspaces.find((w) => w.id === workspace)?.groupId;
  const reauthorize = (
    connectionId: string,
    bindingId?: string,
    options?: { mode?: "add" | "repair"; accountId?: string }
  ) => {
    personalSources.cancel();
    void install.reauthorize({
      pluginId: plugin.id,
      workspaceId: workspace,
      connectionId,
      ...(bindingId ? { bindingId } : {}),
      ...(options?.mode ? { mode: options.mode } : {}),
      ...(options?.accountId ? { accountId: options.accountId } : {}),
    });
  };

  const icon = <PluginBrandArtwork brand={plugin.brand} name={plugin.name} />;
  const { mcps } = withMcpGrants(
    {
      id: plugin.id,
      name: plugin.name,
      summary: plugin.summary,
      mcps: plugin.mcps,
      icon,
    },
    {
      onReauthorize: reauthorize,
      personalSources,
      pluginName: plugin.name,
      reauthorizingConnectionId: plugin.reauthorizing,
    }
  );

  return (
    <div className="flex flex-col gap-2xl">
      {mcps?.length ? (
        <PluginDetailSection title={m.plugins_mcps()}>
          <ul className="m-0 flex list-none flex-col gap-xs p-0">
            {mcps.map((resource) => (
              <PluginResourceRow key={resource.id} resource={{ ...resource, icon }} />
            ))}
          </ul>
        </PluginDetailSection>
      ) : null}
      {plugin.skills.length ? (
        <PluginDetailSection title={m.plugins_skills()}>
          <ul className="m-0 flex list-none flex-col gap-xs p-0">
            {plugin.skills.map((resource) => (
              <PluginResourceRow key={resource.id} resource={{ ...resource, icon }} />
            ))}
          </ul>
        </PluginDetailSection>
      ) : null}
      {plugin.credentialSetup && plugin.credentialSetup.format !== "show" ? (
        <Button
          className={`w-fit ${settingsCompactButtonClassName}`}
          hierarchy="secondary-gray"
          size="sm"
          isDisabled={plugin.activity !== "idle"}
          onPress={() =>
            void install.install({ pluginId: plugin.id, workspaceId: workspace })
          }
        >
          {m.plugins_credentials_update()}
        </Button>
      ) : null}
      {plugin.toolGroups ? (
        <PluginToolGroups icon={icon} plugin={plugin.id} workspace={workspace} />
      ) : null}
      <PluginPersonalSources
        onReauthorize={reauthorize}
        personalSources={personalSources}
        plugin={plugin}
        reauthorizingConnectionId={plugin.reauthorizing}
      />
      {plugin.id === "feishu" || plugin.id === "lark" || plugin.id === "slack" ? (
        <PersonalImSettingsSection groupId={groupId} provider={plugin.id} />
      ) : null}
    </div>
  );
}
