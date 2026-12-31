defmodule SalixWeb.Application do
  @moduledoc """
  Web-layer supervision. Starts `Phoenix.PubSub` (the
  `agent.stream:*` fan-out), wires the agent runtime's notifier to broadcast over
  it, and serves the HTTP API on Bandit.
  """

  use Application

  @impl true
  def start(_type, _args) do
    sync_configured_im_public_base_url()
    :ok = SalixWeb.LocalOAuthMock.configure!()
    Salix.App.configure()
    SalixWeb.ConnectorTaskAdmission.initialize()
    SalixWeb.SiteFiles.create_table()
    SalixEnv.Registry.observe_device_connects(SalixAgent.Loops)

    opts = [strategy: :one_for_one, name: SalixWeb.Supervisor]
    SystemsRuntime.Supervisor.start_link(children(), opts)
  end

  @impl true
  def prep_stop(state) do
    SalixWeb.EventStream.drain(SalixWeb.EventStreams)
    SalixWeb.ExternalAPI.Calls.drain()
    state
  end

  @doc false
  def children do
    [
      {Phoenix.PubSub, name: SalixWeb.PubSub},
      SalixWeb.EventStream.registry_child(SalixWeb.EventStreams),
      SalixWeb.ExternalAPI.Calls,
      {SystemsRuntime.Registry, keys: :unique, name: SalixWeb.VoiceHTTP.Registry},
      {SystemsRuntime.Registry, keys: :duplicate, name: SalixWeb.LiveControl.AudioRegistry},
      Salix.RemoteShell.Registrations,
      {SystemsRuntime.TaskSupervisor,
       name: SalixWeb.ConnectorControlTaskSupervisor,
       max_children: SystemsRuntime.get_env(:salix_web, :connector_control_task_limit, 16)},
      SalixWeb.ConnectorDisconnectQueue,
      SalixWeb.StationRelay,
      SalixWeb.StationRelay.Gate,
      SalixWeb.StationVMM,
      SalixWeb.StationTaskIndex,
      background(SalixWeb.SubscriptionRuntimeWorker, :subscription_runtime_worker),
      background(SalixIM.GroupTriage.Worker, :group_triage_worker),
      {SystemsRuntime.TaskSupervisor,
       name: SalixWeb.ConnectorRequestTaskSupervisor,
       max_children: SystemsRuntime.get_env(:salix_web, :connector_request_task_limit, 64)},
      # Tasks kept here with Sessions of other stations taking part: one giver per Task and station on a node, and
      # once started, each given what it has not had (SalixWeb.StationTasks).
      {SystemsRuntime.Registry, keys: :unique, name: SalixWeb.StationTasks.Registry},
      SalixWeb.StationTasks.RefusalGuard,
      {SystemsRuntime.TaskSupervisor, name: SalixWeb.StationTasks.Supervisor},
      Supervisor.child_spec({Task, &give_station_tasks/0},
        id: :give_station_tasks,
        restart: :temporary
      ),
      {SystemsRuntime.TaskSupervisor,
       name: SalixWeb.ConnectorStreamTaskSupervisor,
       max_children: SystemsRuntime.get_env(:salix_web, :connector_stream_task_limit, 32)},
      {SystemsRuntime.TaskSupervisor, name: SalixWeb.OAuthMCPRefreshSupervisor, max_children: 16},
      # Personal remote MCP sign-ins under way: one per person and binding on a node.
      {SystemsRuntime.Registry,
       keys: :unique, name: Salix.Control.RemoteMCPDeviceSignIn.Registry},
      {SystemsRuntime.DynamicSupervisor,
       name: Salix.Control.RemoteMCPDeviceSignIn.Supervisor, strategy: :one_for_one},
      {SystemsRuntime.TaskSupervisor,
       name: Salix.TaskRoutingLearning.Supervisor, max_children: 16},
      {SystemsRuntime.TaskSupervisor, name: SalixWeb.SiteOgImage.Supervisor, max_children: 8},
      {SystemsRuntime.TaskSupervisor, name: Salix.Drive.Files.StreamSupervisor},
      # What this node recently made true in L4ES workspaces.
      background(SalixWeb.L4ESRecent, :l4es_recent),
      # Coding Tasks' sandboxes: a bounded check of the due ones on a timer.
      background(SalixWeb.CodingSandboxes, :coding_sandboxes),
      # Comma for Teams model usage by the hour, a day of ClickHouse at a time.
      background(SalixWeb.LLMUsageRollup, :llm_usage_rollup),
      # The platform Twilio account's prepaid balance, for its low-balance alert.
      background(SalixWeb.TwilioBalance, :twilio_balance),
      Salix.Control.PluginCatalogCache,
      # One supervised Redis connection for the Router post_message API's per-key / per-group windows.
      {Salix.App.RouterInbox.RateLimit,
       url: SystemsRuntime.fetch_env!(:salix_web, :site_rate_limit_redis_url)},
      # Site-API node-local _api.json config cache.
      SalixWeb.SiteAPI.State,
      # Admin dashboard Phoenix endpoint. Started in every env (so LiveViewTest
      # can drive it) with `server: false` (config) — it opens NO listener of
      # its own and is invoked as a plug by SalixWeb.Endpoint for `/dash/*`,
      # sharing the single Bandit listener below. Reuses SalixWeb.PubSub.
      SalixWeb.DashboardEndpoint
    ]
    |> List.flatten()
    |> Kernel.++([SalixWeb.MeetingIngressSupervisor])
  end

  # A worker that does its work on a timer starts unless its switch is off.
  # The test configuration turns each one off: a test calls the worker's work
  # itself, or starts the worker under its own supervisor.
  defp background(child, switch),
    do: if(SystemsRuntime.get_env(:salix_web, switch, true), do: [child], else: [])

  defp give_station_tasks do
    if Keyword.get(SystemsRuntime.get_env(:salix_web, :station_tasks, []), :give_at_start, true),
      do: SalixWeb.StationTasks.give_all()
  end

  @doc "HTTP listen port (app config / 4000)."
  def port do
    cond do
      v = SystemsRuntime.get_env(:salix_web, :port) -> v
      true -> 4000
    end
  end

  @doc "Actual HTTP listen port, including test runs configured with port 0."
  def http_port do
    case ThousandIsland.listener_info(SalixWeb.HTTPServer) do
      {:ok, {_address, bound_port}} -> bound_port
    end
  end

  @doc "Base URL for the running HTTP server."
  def base_url do
    "http://127.0.0.1:#{http_port()}"
  end

  @doc """
  Externally reachable base URL (willow's `server.api_base_url`): the
  `:salix_web, :public_base_url` app config, set from config.json `web.api_base_url`
  (`SalixStore.ConfigJson`). Falls back to the local listener when unset. Used
  for cloud-VM install links and the connector dial-back URL.
  """
  def public_base_url do
    case SystemsRuntime.get_env(:salix_web, :public_base_url) do
      v when is_binary(v) and v != "" -> String.trim_trailing(v, "/")
      _ -> base_url()
    end
  end

  @doc false
  def calendar_autojoin_children do
    SalixWeb.MeetingIngressSupervisor.calendar_autojoin_children()
  end

  @doc false
  def sync_im_public_base_url do
    SystemsRuntime.put_env(:salix_im, :public_base_url, public_base_url())
  end

  defp sync_configured_im_public_base_url do
    case SystemsRuntime.get_env(:salix_web, :public_base_url) do
      v when is_binary(v) and v != "" ->
        SystemsRuntime.put_env(:salix_im, :public_base_url, String.trim_trailing(v, "/"))

      _ ->
        :ok
    end
  end
end
