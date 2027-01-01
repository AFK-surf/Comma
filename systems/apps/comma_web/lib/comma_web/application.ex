defmodule CommaWeb.Application do
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    :ok = CommaWeb.ClientSurface.validate_configuration!()
    register_notifier(CommaWeb.PubSubNotifier)
    register_im_notifier()
    SystemsRuntime.put_env(:salix_im, :product_activity_observer, Comma.Analytics)

    SystemsRuntime.put_env(
      :salix_im,
      :photon_delivery_guard_redis,
      Comma.MiniApps.RateLimit.Redis
    )

    SystemsRuntime.put_env(:salix_im, :wechat_command_handler, CommaWeb.WeChatCommands)
    SystemsRuntime.put_env(:comma_core, :salix_client, CommaWeb.SalixClient)
    SystemsRuntime.put_env(:salix_agent, :agent_management_ports, CommaWeb.AgentManagement)

    SystemsRuntime.put_env(
      :salix_agent,
      :telegram_interaction_mod,
      CommaWeb.AgentTelegramInteraction
    )

    SystemsRuntime.put_env(
      :salix_agent,
      :recommendation_adapter_mod,
      CommaWeb.RecommendationRuntime
    )

    SystemsRuntime.put_env(:salix_agent, :task_request_adapter_mod, CommaWeb.TaskRequestTools)
    SystemsRuntime.put_env(:salix_agent, :collaboration_adapter_mod, CommaWeb.CollaborationTools)

    SystemsRuntime.put_env(
      :salix_web,
      :team_organization_drive_access,
      CommaWeb.TeamOrganizationDriveAccess
    )

    SystemsRuntime.put_env(:salix_web, :drive_binding_healer, Comma.Synchronicity)

    unless SystemsRuntime.get_env(:comma_core, :cft_bridge_mod) do
      SystemsRuntime.put_env(:comma_core, :cft_bridge_mod, Comma.Ports.CftBridge.Erpc)
    end

    unless SystemsRuntime.get_env(:salix_agent, :cft_bridge_adapter_mod) do
      SystemsRuntime.put_env(:salix_agent, :cft_bridge_adapter_mod, CommaWeb.CftBridgeTools)
    end

    unless SystemsRuntime.get_env(:salix_voice, :metering_retry_mod) do
      SystemsRuntime.put_env(:salix_voice, :metering_retry_mod, Comma.Workers.VoiceMeteringRetry)
    end

    SystemsRuntime.put_env(
      :salix_agent,
      :team_workspace_admin_adapter_mod,
      CommaWeb.TeamWorkspaceAdminTools
    )

    SystemsRuntime.put_env(
      :salix_agent,
      :tenant_config_writes_adapter_mod,
      CommaWeb.TenantConfigWrites
    )

    SystemsRuntime.put_env(:salix_agent, :channel_link_adapter_mod, CommaWeb.ChannelLinkTools)
    SystemsRuntime.put_env(:salix_agent, :plugin_install_adapter_mod, CommaWeb.PluginInstallTools)
    SystemsRuntime.put_env(:salix_agent, :personal_im_send_mod, CommaWeb.PersonalIMSendAdapter)

    SystemsRuntime.put_env(
      :salix_agent,
      :standing_memory_port_mod,
      CommaWeb.StandingMemoryAdapter
    )

    SystemsRuntime.put_env(:salix_im, :channel_links, CommaWeb.ChannelLinkTools)
    SystemsRuntime.put_env(:salix_agent, :proactive_mail_adapter, CommaWeb.ProactiveMail)
    SystemsRuntime.put_env(:salix_agent, :proactive_adapter, CommaWeb.Proactive)
    SystemsRuntime.put_env(:salix_agent, :live_activity_adapter, CommaWeb.LiveActivityTools)
    SystemsRuntime.put_env(:salix_im, :task_status_personal_adapter, CommaWeb.TelegramTaskCards)
    SystemsRuntime.put_env(:salix_im, :linear_agent_session_adapter, CommaWeb.LinearAgentSession)

    SystemsRuntime.put_env(
      :salix_im,
      :origin_provider_participants_adapter,
      CommaWeb.LinearAgentSession
    )

    SystemsRuntime.put_env(:salix_im, :task_status_observer, CommaWeb.TaskStatusObserver)
    SalixEnv.Registry.observe_device_connects(CommaWeb.DeviceSetupOffers)
    SystemsRuntime.put_env(:salix_agent, :stations, CommaWeb.Stations)
    SystemsRuntime.put_env(:salix_agent, :cmft_inbound_dispatcher, CommaWeb.ChannelBridge)
    SystemsRuntime.put_env(:salix_im, :cmft_model_label_mod, CommaWeb.ChannelBridge)
    # A bound Monoid workspace reports CMFT usage and drafts over /v1/connect.
    SystemsRuntime.put_env(:salix_web, :cmft_runtime_events, CommaWeb.CmftRuntimeEvents)
    # The Mac apps MCP runs only for the requests of the member whose Mac it is.
    SystemsRuntime.put_env(:salix_mcp, :requester_mod, CommaWeb.MacAppsRequester)
    SystemsRuntime.put_env(:salix_env, :station_install, CommaWeb.Stations.DeviceInstall)
    SystemsRuntime.put_env(:salix_web, :station_control_plane, CommaWeb.Stations.CloudStation)
    # Coding sandboxes on L4ES are admitted with assertions the IdP signs.
    SystemsRuntime.put_env(:salix_web, :l4es_assertion_signer, CommaWeb.Coding.L4ESAssertions)
    # A coding sandbox commits as the Comma user who owns its Task.
    SystemsRuntime.put_env(:salix_web, :coding_git_author, CommaWeb.Coding.GitAuthor)
    SystemsRuntime.put_env(:salix_web, :coding_members, CommaWeb.Coding.Members)
    SystemsRuntime.put_env(:salix_web, :sandbox_admission, CommaWeb.Coding.SandboxAdmission)
    SalixStore.StationMembers.register(Comma.Stations.Members)

    unless SystemsRuntime.get_env(:comma_web, :station_directory),
      do:
        SystemsRuntime.put_env(
          :comma_web,
          :station_directory,
          CommaWeb.Stations.GroupDirectory
        )

    SystemsRuntime.put_env(
      :comma_core,
      :recommendation_runtime_mod,
      CommaWeb.RecommendationRuntime
    )

    SystemsRuntime.put_env(:salix_web, :comma_oauth_commit_mod, CommaWeb.OAuthCommit)
    # Salix reaches the Mini App owner through these ports (CommaWeb.MiniAppPort).
    SystemsRuntime.put_env(:salix_im, :mini_apps, CommaWeb.MiniAppPort)
    SystemsRuntime.put_env(:salix_im, :task_panel_dismissals, CommaWeb.TaskPanelDismissalPort)
    SystemsRuntime.put_env(:salix_im, :task_requests, CommaWeb.TaskRequestTools)
    SystemsRuntime.put_env(:salix_im, :collaborations, CommaWeb.CollaborationEndpoints)
    SystemsRuntime.put_env(:salix_web, :mini_app_deploys, CommaWeb.MiniAppPort)
    # Salix gives stations the links of the Tasks they take part in (CommaWeb.TaskLinkPort).
    SystemsRuntime.put_env(:salix_web, :task_links, CommaWeb.TaskLinkPort)
    SystemsRuntime.put_env(:salix_web, :composio_signal_mod, CommaWeb.MemberSourceTriggers)

    SystemsRuntime.put_env(
      :salix_agent,
      :composio_connection_observer,
      CommaWeb.PluginConnections
    )

    SystemsRuntime.put_env(
      :salix_agent,
      :asc_cache_invalidator,
      CommaWeb.AppStoreConnectStudio.SummaryCache
    )

    SystemsRuntime.put_env(:salix_meet, :comma_chat_mod, CommaWeb.PersonalMeetingPort)

    children =
      maybe_pubsub_child(pubsub_server()) ++
        [
          CommaWeb.StationPresence,
          CommaWeb.StationReleases,
          CommaWeb.AppStoreConnectStudio.SummaryCache,
          CommaWeb.DictationSocket,
          CommaWeb.WhiteboardRealtimeSocket
        ] ++
        [
          CommaWeb.ProactiveFileThread,
          {SystemsRuntime.TaskSupervisor, name: CommaWeb.ProactiveFileThread.Tasks},
          {SystemsRuntime.TaskSupervisor, name: CommaWeb.ProactiveEvidence.Tasks},
          CommaWeb.HomeWidgetRefresh
        ] ++
        if(SystemsRuntime.get_env(:comma_web, :home_monoid_observer_enabled, true),
          do: [CommaWeb.HomeMonoidObserver],
          else: []
        ) ++
        [{SystemsRuntime.TaskSupervisor, name: CommaWeb.LinearAgent.TaskSupervisor}] ++
        [
          {SystemsRuntime.TaskSupervisor,
           name: CommaWeb.IMessageGroupReply.Tasks, max_children: 16}
        ] ++
        [CommaWeb.MonoidLink.Supervisor] ++
        [{SystemsRuntime.DynamicSupervisor, name: CommaWeb.ChannelLinkWatches}] ++
        CommaWeb.TelegramOIDC.child_specs() ++
        CommaWeb.IMessageRuntime.child_specs() ++
        CommaWeb.IMessagePhotonRuntime.child_specs() ++
        CommaWeb.NativePushListener.child_specs() ++
        maybe_colab_install_reconciler() ++
        [
          SalixWeb.EventStream.registry_child(CommaWeb.EventStreams),
          {Bandit,
           plug: CommaWeb.Router,
           port: port(),
           startup_log: false,
           http_options: [
             log_exceptions_with_status_codes: 500..599,
             log_protocol_errors: false
           ],
           thousand_island_options: [supervisor_options: [name: CommaWeb.HTTPServer]]}
        ]

    case SystemsRuntime.Supervisor.start_link(children,
           strategy: :one_for_one,
           name: CommaWeb.Supervisor
         ) do
      {:ok, pid} ->
        Code.ensure_loaded?(CommaWeb.ProactiveWatch)
        SystemsRuntime.put_env(:salix_agent, :loop_authorization_adapter, CommaWeb.ProactiveWatch)
        SalixAgent.Loops.Reconciler.adopt_local()
        {:ok, pid}

      error ->
        error
    end
  end

  @impl true
  def prep_stop(state) do
    SalixWeb.EventStream.drain(CommaWeb.EventStreams)
    state
  end

  defp maybe_pubsub_child(name) when is_atom(name) do
    if SystemsRuntime.Proc.whereis(name) do
      []
    else
      [{Phoenix.PubSub, name: name}]
    end
  end

  defp maybe_pubsub_child(_name), do: []

  defp maybe_colab_install_reconciler do
    if SystemsRuntime.get_env(:comma_web, :colab_install_reconciler_enabled, true) do
      [CommaWeb.ColabInstallReconciler]
    else
      []
    end
  end

  defp pubsub_server do
    SystemsRuntime.get_env(:comma_core, :pubsub_server, CommaWeb.PubSub)
  end

  defp register_notifier(module) do
    notifiers =
      :salix_agent
      |> SystemsRuntime.get_env(:notifiers, [])
      |> List.wrap()
      |> Kernel.++([module])
      |> Enum.uniq()

    SystemsRuntime.put_env(:salix_agent, :notifiers, notifiers)
  end

  def register_im_notifier(module \\ CommaWeb.IMNotifier) do
    SystemsRuntime.put_env(:salix_im, :conversation_notifier, &module.notify/2)
  end

  def port do
    cond do
      v = SystemsRuntime.get_env(:comma_web, :port) -> v
      v = System.get_env("COMMA_WEB_HTTP_PORT") -> String.to_integer(v)
      true -> 4200
    end
  end

  def http_port do
    case ThousandIsland.listener_info(CommaWeb.HTTPServer) do
      {:ok, {_address, bound_port}} -> bound_port
    end
  end

  def base_url, do: "http://127.0.0.1:#{http_port()}"
end
