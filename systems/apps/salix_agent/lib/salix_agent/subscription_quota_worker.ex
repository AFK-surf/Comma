defmodule SalixAgent.SubscriptionQuotaWorker do
  @moduledoc false
  use SystemsRuntime.Server
  alias SalixAgent.{AccountPool, SubscriptionStore}
  def start_link(opts), do: SystemsRuntime.Server.start_link(__MODULE__, opts, name: __MODULE__)
  def init(_), do: {:ok, schedule()}
  defp schedule, do: SystemsClock.send_after(SystemsRuntime.Proc.self(), :poll, 30_000)

  def handle_info(:poll, _state) do
    if SystemsRuntime.get_env(:salix_agent, :subscription_storage_key) do
      # Each node claims at most four due rows. The claim skips rows another
      # worker holds; network work occurs after the short transaction commits.
      # Profiles with managed_by='cmft_station' hand over their OAuth refresh
      # token exclusively to the CMFT Pion station after one-time handover, so
      # the cloud quota/refresh worker must never poll or refresh them.
      sql = """
      WITH due AS (
        SELECT tenant_id,id FROM subscription_accounts
        WHERE next_poll_at<=now() AND value->>'credential'='subscription'
          AND value->>'disabled'='false' AND value->>'status'='ok'
          AND COALESCE(value->>'managed_by', '') != 'cmft_station'
        ORDER BY next_poll_at,tenant_id,id LIMIT 4 FOR UPDATE SKIP LOCKED
      ) UPDATE subscription_accounts a SET next_poll_at=now()+interval '5 minutes'
        FROM due WHERE a.tenant_id=due.tenant_id AND a.id=due.id RETURNING a.tenant_id,a.id,a.version
      """

      case SubscriptionStore.query(sql, []) do
        {:ok, %{rows: rows}} ->
          succeeded =
            rows
            |> SystemsClock.async_stream(
              fn [tenant, id, version] ->
                claimed_edition = SubscriptionStore.edition(version)

                case AccountPool.quota(tenant, id) do
                  {:ok, _} ->
                    SubscriptionStore.query(
                      "UPDATE subscription_accounts SET poll_delay_seconds=0 WHERE tenant_id=$1 AND id=$2 AND split_part(version, '.', 1)=$3",
                      [tenant, id, claimed_edition]
                    )

                    {:ok, {tenant, id}}

                  _ ->
                    SubscriptionStore.query(
                      "UPDATE subscription_accounts SET poll_delay_seconds=LEAST(7200,GREATEST(900,poll_delay_seconds*2)), next_poll_at=now()+LEAST(7200,GREATEST(900,poll_delay_seconds*2))*interval '1 second' WHERE tenant_id=$1 AND id=$2 AND split_part(version, '.', 1)=$3",
                      [tenant, id, claimed_edition]
                    )

                    :error
                end
              end,
              max_concurrency: 4,
              timeout: 45_000,
              on_timeout: :kill_task
            )
            |> Enum.flat_map(fn
              {:ok, {:ok, pair}} -> [pair]
              _ -> []
            end)

          # Model discovery runs in its own bounded pass after quota polling so a
          # slow `/models` response never blocks or times out the 45s quota step.
          refresh_due_subscription_models(succeeded)

        _ ->
          :ok
      end

      SubscriptionStore.query(
        "DELETE FROM subscription_oauth_attempts WHERE (tenant_id,id) IN (SELECT tenant_id,id FROM subscription_oauth_attempts WHERE expires_at<now() ORDER BY expires_at LIMIT 100)",
        []
      )
    end

    {:noreply, schedule()}
  end

  defp refresh_due_subscription_models([]), do: :ok

  defp refresh_due_subscription_models(accounts) do
    accounts
    |> SystemsClock.async_stream(
      fn {tenant, id} -> AccountPool.refresh_due_models(tenant, id) end,
      max_concurrency: 4,
      timeout: 15_000,
      on_timeout: :kill_task
    )
    |> Stream.run()
  end
end
