defmodule BillingCore.MediaJobs.Sweeper do
  @moduledoc """
  Periodically fails media jobs past their deadline, which releases their
  credits. It never acts on an expired lease: only a worker that can ask the
  provider for the result takes such a job over
  (`BillingCore.MediaJobs.claim_expired_leases/1`).

  Every node may run it: each job ends under its row lock.
  Configure `config :billing_core, media_job_sweeper: [interval_ms: 60_000, limit: 100]`.
  """

  use SystemsRuntime.Server

  require Logger

  @default_interval_ms 60_000
  @default_limit 100

  def start_link(opts \\ []) do
    SystemsRuntime.Server.start_link(__MODULE__, opts, name: opts[:name] || __MODULE__)
  end

  @impl true
  def init(opts) do
    config = SystemsRuntime.get_env(:billing_core, :media_job_sweeper, [])
    opts = Keyword.merge(config, opts)

    state = %{
      interval_ms: opts[:interval_ms] || @default_interval_ms,
      limit: opts[:limit] || @default_limit
    }

    schedule(state)
    {:ok, state}
  end

  @impl true
  def handle_info(:run, state) do
    sweep(state)
    schedule(state)
    {:noreply, state}
  end

  defp sweep(state) do
    case BillingCore.MediaJobs.expire_overdue(%{limit: state.limit}) do
      %{expired: 0, failed: 0} ->
        :ok

      %{expired: expired, failed: 0} ->
        Logger.info("billing media job sweep expired=#{expired} failed=0")

      %{expired: expired, failed: failed} ->
        Logger.warning("billing media job sweep expired=#{expired} failed=#{failed}")
    end
  rescue
    exception ->
      Logger.warning("billing media job sweep crashed: #{Exception.message(exception)}")
  catch
    kind, reason ->
      Logger.warning("billing media job sweep failed: #{inspect({kind, reason})}")
  end

  defp schedule(state),
    do: SystemsClock.send_after(SystemsRuntime.Proc.self(), :run, state.interval_ms)
end
