defmodule Comma.Workers.ClickHouseTenantPurge do
  @moduledoc """
  Periodic Oban worker that reconciles `salix_tenant_purge_queue` against
  ClickHouse via `Comma.Salix.Client.run_clickhouse_tenant_purge_batch/0`
  (`SalixAnalytics.TenantPurge.run_batch/0`).

  Runs on the single-concurrency `:comma_analytics` queue with global Oban
  uniqueness so at most one reconciliation tick executes across the cluster at
  a time.
  """

  use Oban.Worker,
    queue: :comma_analytics,
    max_attempts: 5,
    unique: [
      period: :infinity,
      states: :incomplete
    ]

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    case Comma.Salix.Client.run_clickhouse_tenant_purge_batch() do
      {:ok, _summary} -> :ok
      {:error, :salix_client_not_configured} -> :ok
      {:error, reason} -> {:error, "clickhouse_tenant_purge:" <> inspect(reason)}
    end
  end
end
