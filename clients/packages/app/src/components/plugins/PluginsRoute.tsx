import { coreErrorMessage } from "@comma/core/request-failure";
import { PageLoading } from "@comma/ui/components/PageLoading";
import { useCommaMessages } from "@comma/i18n/react";
import { Button } from "@comma/ui/components/Button";
import {
  PluginCatalog,
  PluginDetail,
  PluginInstalledList,
  type PluginCatalogCopy,
  type PluginCatalogTab,
  type PluginCategory,
  type PluginDefinition,
  type PluginDetailCopy,
} from "@comma/ui/components/plugins";
import { messages as liveMessages } from "@comma/i18n";
import { toast } from "@comma/ui/components/toast";
import { useNavigate } from "@tanstack/react-router";
import { useCall, useTopic, type Plugin } from "@comma/core-client";
import type { CommaSkill } from "@comma/core/api-schemas";
import { useCallback, useEffect, useState, type ReactNode } from "react";
import {
  MacAppsDetail,
  MAC_APPS_PLUGIN_ID,
  macAppsPlugin,
  useMacApps,
} from "./MacApps";
import { BLENDER_PLUGIN_ID, BlenderDetail, useBlender } from "./Blender";
import { McpServers } from "./McpServers";
import { PluginBrandArtwork } from "./PluginBrandArtwork";
import { PluginColabUninstallDialog } from "./PluginColabUninstallDialog";
import { usePluginInstall } from "./pluginInstall";
import { PluginPersonalSources, withMcpGrants } from "./PluginPersonalSources";
import { PluginStations } from "./PluginStations";
import { PluginScanDialog } from "./PluginScanDialog";
import { PluginToolGroups } from "./PluginToolGroups";
import { SkillDetailPage } from "./SkillDetailPage";
import { usePluginPersonalSources } from "./usePluginPersonalSources";
import {
  useActiveWorkspace,
  useSelectWorkspace,
  useWorkspacePreference,
} from "../activeWorkspace";
import { useWorkspaceSkillsState } from "../chat/useWorkspaceSkills";
import {
  pluginsSidebarHost,
  useOptionalChatSidebarActions,
  useOptionalRegisterChatSidebarHost,
} from "../chat-sidebar/ChatSidebarContext";

export function PluginsRoute() {
  const sidebarActions = useOptionalChatSidebarActions();
  const activeWorkspace = useActiveWorkspace();
  const installation = usePluginInstall();
  const call = useCall();
  const messages = useCommaMessages();
  const navigate = useNavigate();
  // Home's composer takes the text; the person finishes the message there.
  const tryInChat = (draft: string) => void navigate({ search: { draft }, to: "/" });
  const catalogCopy: PluginCatalogCopy = {
    addLabel: messages.plugins_add(),
    addPluginAriaLabel: (name) => messages.plugins_add_named({ name }),
    emptyLabel: messages.plugins_no_results(),
    installedLabel: messages.plugins_installed(),
    manageLabel: messages.plugins_manage(),
    mcpsSearchAriaLabel: messages.plugins_mcp_search(),
    mcpsSearchPlaceholder: messages.plugins_mcp_search_placeholder(),
    mcpsTitle: messages.plugins_mcps(),
    openPluginAriaLabel: (name) => messages.plugins_view_details({ name }),
    searchAriaLabel: messages.plugins_search(),
    searchPlaceholder: messages.plugins_search_placeholder(),
    showAllCategoryAriaLabel: (category) =>
      messages.plugins_show_all_category({ category }),
    showAllLabel: messages.plugins_show_all(),
    viewAllInstalledAriaLabel: messages.plugins_view_all_installed(),
    viewAllLabel: messages.plugins_view_all(),
    openSkillAriaLabel: (name) => messages.plugins_skills_view_details({ name }),
    skillCategoriesAriaLabel: messages.plugins_skills_categories(),
    skillsEmptyLabel: messages.plugins_skills_no_results(),
    skillsSearchAriaLabel: messages.plugins_skills_search(),
    skillsSearchPlaceholder: messages.plugins_skills_search_placeholder(),
    skillsTitle: messages.plugins_skills(),
    title: messages.plugins_title(),
  };
  const detailCopy: PluginDetailCopy = {
    backLabel: messages.plugins_back(),
    descriptionLabel: messages.plugins_description(),
    installLabel: messages.plugins_add_to_comma(),
    installPluginAriaLabel: (name) => messages.plugins_add_to_comma_named({ name }),
    manageLabel: messages.plugins_manage(),
    mcpsLabel: messages.plugins_mcps(),
    skillsLabel: messages.plugins_skills(),
    tryInChatLabel: messages.plugins_try_in_chat(),
    tryPluginInChatAriaLabel: (name) => messages.plugins_try_in_chat_named({ name }),
    uninstallLabel: messages.plugins_uninstall(),
    uninstallPluginAriaLabel: (name) => messages.plugins_uninstall_named({ name }),
  };
  // The core picks the workspace: the active one when it can have plugins, else the first that can.
  const preferredWorkspaceId = useWorkspacePreference();
  const selectWorkspace = useSelectWorkspace();
  const { value: state = { status: "loading" } } = useTopic(
    preferredWorkspaceId === undefined
      ? null
      : { topic: "plugins", prefer: preferredWorkspaceId }
  );
  const [selectedPluginId, setSelectedPluginId] = useState<string>();
  const [showAllInstalled, setShowAllInstalled] = useState(false);
  const [catalogTab, setCatalogTab] = useState<PluginCatalogTab>("plugins");
  const [searchQuery, setSearchQuery] = useState("");
  const [selectedSkillId, setSelectedSkillId] = useState<string>();
  const [skillCategoryId, setSkillCategoryId] = useState<string>();
  const [confirmUninstallColab, setConfirmUninstallColab] = useState(false);

  const workspaceId = state.status === "ready" ? state.workspace : undefined;
  const hostWorkspaceId = workspaceId || activeWorkspace?.workspace?.id || "";
  useOptionalRegisterChatSidebarHost(
    hostWorkspaceId ? pluginsSidebarHost(hostWorkspaceId) : undefined
  );
  // Only an account with no workspace selected yet works in the one the catalog picked: a selected one (a team
  // workspace still being set up, whose catalog falls back to another) stays the person's choice.
  useEffect(() => {
    if (workspaceId && !preferredWorkspaceId) selectWorkspace(workspaceId);
  }, [preferredWorkspaceId, workspaceId, selectWorkspace]);
  const retry = useCallback(
    () =>
      void call("plugins.refresh", {
        workspace: state.status === "error" ? (state.workspace ?? "") : "",
      }).catch(() => undefined),
    [call, state]
  );

  const selectedPlugin =
    state.status === "ready"
      ? state.plugins.find((plugin) => plugin.id === selectedPluginId)
      : undefined;
  const personalSources = usePluginPersonalSources({
    workspaceId,
    pluginId:
      selectedPlugin?.installed &&
      selectedPlugin.id !== MAC_APPS_PLUGIN_ID &&
      selectedPlugin.id !== BLENDER_PLUGIN_ID
        ? selectedPlugin.id
        : undefined,
  });

  const macAppsRow =
    state.status === "ready"
      ? state.plugins.find((plugin) => plugin.id === MAC_APPS_PLUGIN_ID)
      : undefined;
  const macApps = useMacApps({
    workspaceId,
    installed: macAppsRow?.installed === true,
  });

  const blender = useBlender({ workspaceId });

  const skillCatalog = useWorkspaceSkillsState(workspaceId ?? "");
  const skills = skillCatalog.skills;

  const mutatePlugin = (pluginId: string, installed: boolean) => {
    if (!workspaceId) return;
    if (pluginId === MAC_APPS_PLUGIN_ID) {
      void (installed ? macApps.install() : macApps.uninstall());
      return;
    }
    if (pluginId === BLENDER_PLUGIN_ID && blender.available) {
      void (installed ? blender.install() : blender.uninstall());
      return;
    }
    if (installed) {
      void installation.install({ pluginId, workspaceId });
      return;
    }
    if (pluginId === "google-colab") {
      setConfirmUninstallColab(true);
      return;
    }
    // The core stops an install under way first; a failure is its notice.
    void call("plugin.uninstall", { plugin: pluginId, workspace: workspaceId }).catch(
      () => undefined
    );
  };

  // Load failures ride the toast stack with a Retry action; the panel keeps a
  // quiet placeholder so the content area is never blank.
  const { code, status } = state.status === "error" ? state.error : {};
  useEffect(() => {
    if (state.status !== "error") return undefined;
    const id = toast(() => liveMessages.plugins_load_failed(), {
      intent: "error",
      description: () => coreErrorMessage({ code, status }),
      actions: [{ label: () => liveMessages.common_retry(), onPress: retry }],
      testId: "plugins-load-error",
    });
    return () => {
      toast.dismiss(id);
    };
  }, [code, status, retry, state.status]);

  if (state.status === "loading") {
    return (
      <PluginsRouteStatus label={messages.plugins_title()}>
        <PageLoading label={messages.common_loading()} />
      </PluginsRouteStatus>
    );
  }

  if (state.status === "empty") {
    return (
      <PluginsRouteStatus label={messages.plugins_title()}>
        {messages.plugins_no_workspace()}
      </PluginsRouteStatus>
    );
  }

  if (state.status === "error") {
    return (
      <PluginsRouteStatus label={messages.plugins_title()} role="alert">
        <span>{messages.plugins_load_failed()}</span>
        <Button hierarchy="secondary-gray" onPress={retry} size="medium">
          {messages.common_retry()}
        </Button>
      </PluginsRouteStatus>
    );
  }

  // An install by a scan (Lark, Feishu) shows its code until the member confirms.
  const scanning = state.plugins.find(
    (plugin) => plugin.activity === "scanning" && plugin.scan
  );
  const withScan = (page: ReactNode) => (
    <>
      {page}
      {scanning?.scan ? (
        <PluginScanDialog
          name={scanning.name}
          onCancel={() =>
            installation.cancel({ pluginId: scanning.id, workspaceId: state.workspace })
          }
          step={scanning.scan.step}
          url={scanning.scan.url}
        />
      ) : null}
      {confirmUninstallColab ? (
        <PluginColabUninstallDialog
          onClose={() => setConfirmUninstallColab(false)}
          onUninstall={() =>
            void call("plugin.uninstall", {
              plugin: "google-colab",
              workspace: state.workspace,
            }).catch(() => undefined)
          }
        />
      ) : null}
    </>
  );

  // A request in flight; an authorization waiting on the browser is not one.
  const pendingIds = new Set(
    state.plugins
      .filter(
        (plugin) =>
          plugin.activity === "installing" ||
          plugin.activity === "verifying" ||
          plugin.activity === "reauthorizing" ||
          plugin.activity === "uninstalling"
      )
      .map((plugin) => plugin.id)
  );
  const pluginDefinitions = state.plugins.map((plugin) =>
    toPluginDefinition(plugin, messages)
  );
  const definitionById = new Map(
    pluginDefinitions.map((plugin) => [plugin.id, plugin])
  );

  // Only Comma on a Mac lists the Mac apps; the core keeps them off every list.
  const macPlugin =
    macApps.available && macAppsRow
      ? macAppsPlugin(messages, macApps.icons)
      : undefined;

  if (macPlugin && macAppsRow && selectedPluginId === MAC_APPS_PLUGIN_ID) {
    return withScan(
      <MacAppsDetail
        copy={detailCopy}
        installed={macAppsRow.installed}
        installPending={pendingIds.has(MAC_APPS_PLUGIN_ID)}
        macApps={macApps}
        onBack={() => setSelectedPluginId(undefined)}
        onTryInChat={() =>
          tryInChat(messages.plugins_try_in_chat_prompt({ name: macPlugin.name }))
        }
        uninstallPending={macAppsRow.activity === "uninstalling"}
      />
    );
  }

  if (selectedPlugin?.id === BLENDER_PLUGIN_ID && blender.available) {
    return withScan(
      <BlenderDetail
        blender={blender}
        copy={detailCopy}
        definition={definitionById.get(selectedPlugin.id)!}
        installed={selectedPlugin.installed}
        installPending={pendingIds.has(BLENDER_PLUGIN_ID)}
        onBack={() => setSelectedPluginId(undefined)}
        onTryInChat={() =>
          tryInChat(messages.plugins_try_in_chat_prompt({ name: selectedPlugin.name }))
        }
        uninstallPending={selectedPlugin.activity === "uninstalling"}
      />
    );
  }

  if (selectedPlugin) {
    const reauthorizingConnectionId = selectedPlugin.reauthorizing;
    const reauthorize = (
      connectionId: string,
      bindingId?: string,
      options?: { mode?: "add" | "repair"; accountId?: string }
    ) => {
      personalSources.cancel();
      void installation.reauthorize({
        pluginId: selectedPlugin.id,
        workspaceId: state.workspace,
        connectionId,
        ...(bindingId ? { bindingId } : {}),
        ...(options?.mode ? { mode: options.mode } : {}),
        ...(options?.accountId ? { accountId: options.accountId } : {}),
      });
    };
    const plugin = withMcpGrants(
      withSkillSummaries(definitionById.get(selectedPlugin.id)!, skills),
      {
        onReauthorize: reauthorize,
        personalSources,
        pluginName: selectedPlugin.name,
        reauthorizingConnectionId,
      }
    );
    // (a line shown for the member to copy, still.fail's, is no credential of theirs)
    if (
      selectedPlugin.credentialSetup &&
      selectedPlugin.credentialSetup.format !== "show"
    ) {
      plugin.description = [
        plugin.description ?? plugin.summary,
        messages.plugins_credentials_description({
          name: selectedPlugin.name,
          credential: selectedPlugin.credentialSetup.label,
        }),
      ].join(" ");
      if (selectedPlugin.installed) {
        plugin.mcps = (plugin.mcps ?? []).map((resource) => ({
          ...resource,
          trailingContent: (
            <Button
              className="relative -my-xxs h-7 px-lg py-xs after:absolute after:inset-x-0 after:-inset-y-md"
              hierarchy="tertiary-gray"
              size="medium"
              isDisabled={pendingIds.has(selectedPlugin.id)}
              onPress={() => void mutatePlugin(selectedPlugin.id, true)}
            >
              {messages.plugins_credentials_update()}
            </Button>
          ),
        }));
      }
    }

    return withScan(
      <PluginDetail
        className="comma-plugins-route"
        copy={detailCopy}
        headerActions={
          selectedPlugin.installed &&
          selectedPlugin.id === "app-store-connect" &&
          sidebarActions ? (
            <Button
              aria-label={`${messages.common_open()} ${selectedPlugin.name}`}
              className="h-7 px-lg py-xs"
              hierarchy="secondary-gray"
              onPress={() => {
                const targetWorkspaceId = state.workspace || hostWorkspaceId;
                if (!targetWorkspaceId) return;
                sidebarActions.openAscPage(pluginsSidebarHost(targetWorkspaceId), {
                  workspaceId: targetWorkspaceId,
                });
              }}
              size="medium"
            >
              {messages.common_open()}
            </Button>
          ) : undefined
        }
        installed={selectedPlugin.installed}
        installPending={pendingIds.has(selectedPlugin.id)}
        onBack={() => setSelectedPluginId(undefined)}
        onInstall={() => mutatePlugin(selectedPlugin.id, true)}
        onTryInChat={() =>
          tryInChat(messages.plugins_try_in_chat_prompt({ name: selectedPlugin.name }))
        }
        plugin={plugin}
        {...(!selectedPlugin.locked
          ? {
              onUninstall: () => mutatePlugin(selectedPlugin.id, false),
              uninstallPending: selectedPlugin.activity === "uninstalling",
            }
          : {})}
      >
        {selectedPlugin.installed ? (
          <>
            {selectedPlugin.stations ? (
              <PluginStations
                plugin={selectedPlugin.id}
                workspace={state.workspace}
                onConnectAnother={() => void mutatePlugin(selectedPlugin.id, true)}
                connectPending={pendingIds.has(selectedPlugin.id)}
              />
            ) : null}
            {selectedPlugin.toolGroups ? (
              <PluginToolGroups
                icon={plugin.icon}
                plugin={selectedPlugin.id}
                workspace={state.workspace}
              />
            ) : null}
            <PluginPersonalSources
              onReauthorize={reauthorize}
              personalSources={personalSources}
              plugin={selectedPlugin}
              reauthorizingConnectionId={reauthorizingConnectionId}
            />
          </>
        ) : null}
      </PluginDetail>
    );
  }

  // Salix source families, in display order.
  const skillCategories = [
    { id: "custom", name: messages.plugins_skills_category_custom() },
    { id: "imported", name: messages.plugins_skills_category_imported() },
    { id: "system", name: messages.plugins_skills_category_system() },
  ];
  const selectedSkill = skills.find((skill) => skill.skill_id === selectedSkillId);

  if (selectedSkill) {
    return withScan(
      <SkillDetailPage
        categoryName={
          skillCategories.find((category) => category.id === selectedSkill.source)?.name
        }
        copy={detailCopy}
        onBack={() => setSelectedSkillId(undefined)}
        // The skill's mention, as the composer's "/" menu writes it, attaches it.
        onTryInChat={() => tryInChat(`/${selectedSkill.skill_id} `)}
        skill={selectedSkill}
        workspaceId={state.workspace}
      />
    );
  }

  const installedPlugins = state.installed.map((id) => definitionById.get(id)!);
  const categoryTitles = new Map<string, () => string>([
    ["integrations", messages.plugins_category_integrations],
    ["china-services", messages.plugins_category_china_services],
    ["design", messages.plugins_category_design],
    ["compute", messages.plugins_category_compute],
    ["developer", messages.plugins_category_developer],
    ["mac", messages.plugins_mac],
  ]);

  const categories: PluginCategory[] = state.categories.map((category) => ({
    id: category.id,
    name:
      categoryTitles.get(category.id)?.() ??
      category.name ??
      messages.plugins_category_integrations(),
    plugins: category.plugins.map((id) => definitionById.get(id)!),
  }));
  if (macPlugin && macAppsRow?.installed) installedPlugins.push(macPlugin);
  else if (macPlugin)
    categories.unshift({
      id: "mac",
      name: messages.plugins_mac(),
      plugins: [macPlugin],
    });

  if (showAllInstalled) {
    return withScan(
      <PluginInstalledList
        backLabel={detailCopy.backLabel}
        className="comma-plugins-route"
        emptyLabel={catalogCopy.emptyLabel}
        onBack={() => setShowAllInstalled(false)}
        onPluginOpen={(plugin) => setSelectedPluginId(plugin.id)}
        openPluginAriaLabel={catalogCopy.openPluginAriaLabel}
        plugins={installedPlugins}
        searchAriaLabel={catalogCopy.searchAriaLabel}
        searchPlaceholder={catalogCopy.searchPlaceholder}
        title={catalogCopy.installedLabel}
      />
    );
  }

  return withScan(
    <PluginCatalog
      className="comma-plugins-route"
      categories={categories}
      copy={catalogCopy}
      installedPlugins={installedPlugins}
      mcps={<McpServers searchQuery={searchQuery} workspace={state.workspace} />}
      onPluginInstall={(plugin) => mutatePlugin(plugin.id, true)}
      onPluginOpen={(plugin) => setSelectedPluginId(plugin.id)}
      onSearchQueryChange={setSearchQuery}
      onTabChange={setCatalogTab}
      onViewAllInstalled={() => setShowAllInstalled(true)}
      pendingPluginIds={pendingIds}
      searchQuery={searchQuery}
      onSkillCategoryChange={setSkillCategoryId}
      onSkillOpen={(skill) => setSelectedSkillId(skill.id)}
      skillsStatus={
        skillCatalog.status === "loading" ? (
          <PageLoading label={messages.common_loading()} />
        ) : skillCatalog.status === "error" ? (
          <div className="flex flex-col items-center gap-md px-md py-3xl">
            <p role="alert" className="m-0 text-sm text-secondary">
              {messages.plugins_skills_load_failed()}
            </p>
            <Button
              hierarchy="secondary-gray"
              onPress={skillCatalog.retry}
              size="medium"
            >
              {messages.common_retry()}
            </Button>
          </div>
        ) : null
      }
      skillCategories={skillCategories}
      {...(skillCategoryId ? { skillCategoryId } : {})}
      skills={skills.map((skill) => ({
        id: skill.skill_id,
        name: skill.name,
        ...(skill.description ? { description: skill.description } : {}),
        ...(skill.source ? { categoryId: skill.source } : {}),
      }))}
      tab={catalogTab}
    />
  );
}

function PluginsRouteStatus({
  children,
  label,
  role,
}: {
  children: ReactNode;
  label: string;
  role?: "alert";
}) {
  return (
    <section
      aria-label={label}
      className="flex size-full min-h-0 flex-col items-center justify-center gap-md bg-primary p-3xl text-sm text-secondary"
      role={role}
    >
      {children}
    </section>
  );
}

/**
 * A plugin's skills with what each does, from the workspace's skill catalog: the plugin
 * names a skill only by its id, which says little to someone who has not read it.
 */
function withSkillSummaries(
  plugin: PluginDefinition,
  skills: readonly CommaSkill[]
): PluginDefinition {
  if (!plugin.skills?.length || !skills.length) return plugin;
  const byId = new Map(skills.map((skill) => [skill.skill_id, skill]));
  return {
    ...plugin,
    skills: plugin.skills.map((resource) => {
      const skill = byId.get(resource.id);
      return skill?.description ? { ...resource, detail: skill.description } : resource;
    }),
  };
}

function toPluginDefinition(
  plugin: Plugin,
  messages: ReturnType<typeof useCommaMessages>
): PluginDefinition {
  // MCPs carry no brand of their own; they show their plugin's product logo.
  const icon = <PluginBrandArtwork brand={plugin.brand} name={plugin.name} />;
  const summary =
    plugin.id === "stillfail" ? messages.plugins_stillfail_summary() : plugin.summary;
  const description =
    plugin.id === "stillfail"
      ? messages.plugins_stillfail_description()
      : plugin.description;
  return {
    icon,
    id: plugin.id,
    mcps: plugin.mcps.map((resource) => ({ ...resource, icon })),
    name: plugin.name,
    skills: plugin.skills,
    summary,
    ...(description ? { description } : {}),
  };
}
