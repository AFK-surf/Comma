defmodule SalixStore.Application do
  @moduledoc """
  Storage-kernel supervision root.

  Starts the shared `SalixStore.Finch` default pool used by the S3 backend and
  other Salix HTTP paths, and the PubSub station changes are told through
  (`SalixStore.Stations.Events`). The fake backend needs an ETS table owner, which is
  started only when that backend is selected.
  """

  use Application

  @impl true
  def start(_type, _args) do
    # Owned by the application master: no separately crashable state holder
    # (the in-flight gauges must survive any worker's crash loop).
    _ = SalixStore.Inflight.create_table()
    _ = SalixStore.OAuth.LarkSuite.AppScopes.create_cache()

    children =
      repo_children() ++
        [
          # Station changes are told through it from every node that can write
          # the roster (SalixStore.Stations.Events).
          {Phoenix.PubSub, name: SalixStore.Stations.Events.pubsub()},
          SalixStore.Ids,
          SalixStore.Inflight.Poller,
          # Where each node's Agent VMM worker is found (SalixStore.AgentVMM.Worker).
          %{
            id: SalixStore.AgentVMM.Worker.pg_scope(),
            start: {:pg, :start_link, [SalixStore.AgentVMM.Worker.pg_scope()]}
          }
        ] ++ transport_children() ++ fake_children() ++ agent_vmm_worker_children()

    opts = [strategy: :one_for_one, name: SalixStore.Supervisor]
    SystemsRuntime.Supervisor.start_link(children, opts)
  end

  # The control-plane Postgres repo (docs/storage-search.md).
  # `config/runtime.exs` sets :start_repo only when `salix.database.url` is
  # configured, so nodes without the control database run S3-only as before.
  # The whereis guard covers release-migration contexts where Ecto.Migrator's
  # with_repo already started the repo before this application boots.
  #
  # The readiness probes start right after the repo: they are the signals
  # `Comma.PodLifecycle.ready(:salix)` consults, so the pod stays out of service
  # until each control-metadata cutover marker exists (mirrors how comma_core
  # starts Comma.SchemaReadiness after Comma.Repo). One probe per migrated dataset.
  defp repo_children do
    if SystemsRuntime.get_env(:salix_store, :start_repo, false) and
         is_nil(SystemsRuntime.Proc.whereis(SalixStore.Repo)) do
      [
        SalixStore.Repo,
        SalixStore.TenantApiKeyReadiness,
        SalixStore.ProviderCredentialsReadiness,
        SalixStore.TenantConfigsReadiness,
        SalixStore.SchedulesReadiness,
        SalixStore.OAuthAppsReadiness,
        SalixStore.MeetingGroupProjectionReadiness,
        SalixStore.SlackRouterThreadParticipationSweeper,
        {SalixStore.AgentVMMSettlementSweeper,
         interval_ms:
           SystemsRuntime.get_env(:salix_store, :agent_vmm_settlement_sweep_interval_ms, 5_000)}
      ] ++ triage_context_sweeper_children()
    else
      []
    end
  end

  defp triage_context_sweeper_children do
    if SystemsRuntime.get_env(:salix_store, SalixStore.TriageContextSweeper, [])
       |> Keyword.get(:enabled, true) do
      [SalixStore.TriageContextSweeper]
    else
      []
    end
  end

  @default_finch_pool [size: 64, count: 2]

  # Historical migrations can start this application after the release command
  # has started its transport. Keep that transport under its existing owner.
  defp transport_children do
    if SystemsRuntime.Proc.whereis(SalixStore.Finch) do
      []
    else
      [{Finch, name: SalixStore.Finch, pools: %{default: finch_pool_opts()}}]
    end
  end

  @doc false
  @spec finch_pool_opts() :: [size: pos_integer(), count: pos_integer()]
  def finch_pool_opts do
    configured = SystemsRuntime.get_env(:salix_store, :finch_pool, [])

    size = positive_pool_opt(configured, :size, Keyword.fetch!(@default_finch_pool, :size))
    count = positive_pool_opt(configured, :count, Keyword.fetch!(@default_finch_pool, :count))

    [size: size, count: count]
  end

  defp positive_pool_opt(configured, key, default) when is_list(configured) do
    case Keyword.get(configured, key) do
      value when is_integer(value) and value > 0 -> value
      _ -> default
    end
  end

  defp positive_pool_opt(_configured, _key, default), do: default

  # The node holds Agent VMM Host connections only where it is configured to
  # (config/runtime.exs, SALIX_AGENT_VMM_GATEWAY_ENABLED).
  defp agent_vmm_worker_children do
    if SalixStore.AgentVMM.Worker.enabled?(), do: [SalixStore.AgentVMM.Worker], else: []
  end

  defp fake_children do
    if SalixStore.Config.backend() == SalixStore.S3.Fake do
      [SalixStore.S3.Fake]
    else
      []
    end
  end
end
