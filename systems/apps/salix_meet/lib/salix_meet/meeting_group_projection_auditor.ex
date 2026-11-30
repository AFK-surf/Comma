defmodule SalixMeet.MeetingGroupProjectionAuditor do
  @moduledoc """
  Bounded, read-only drift detector for the sealed meeting group projection.

  Each tick checks at most one S3 LIST page against the projection rows in
  the same key range and never repairs PostgreSQL. A failed page is checked
  again on the next tick, so a real mismatch remains visible until a newly
  versioned online release backfill is deliberately run.
  """

  use SystemsRuntime.Server

  require Logger

  alias SalixMeet.Release

  @default_interval_ms 300_000
  @default_page_size 50

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    case Keyword.get(opts, :name, __MODULE__) do
      nil -> SystemsRuntime.Server.start_link(__MODULE__, opts)
      name -> SystemsRuntime.Server.start_link(__MODULE__, opts, name: name)
    end
  end

  @spec audit_now(GenServer.server()) :: :ok | {:error, term()}
  def audit_now(server \\ __MODULE__), do: SystemsRuntime.Server.call(server, :audit_now)

  @impl true
  def init(opts) do
    state = %{
      interval_ms: Keyword.get(opts, :interval_ms, @default_interval_ms),
      page_size: Keyword.get(opts, :page_size, @default_page_size),
      continuation_token: nil,
      after_meeting_id: nil,
      timer_ref: nil
    }

    {:ok, schedule(state)}
  end

  @impl true
  def handle_call(:audit_now, _from, state) do
    {result, state} = audit_page(state)
    observe(result)
    {:reply, result, state}
  end

  @impl true
  def handle_info(:audit, state) do
    state = %{state | timer_ref: nil}
    {result, state} = audit_page(state)
    observe(result)
    {:noreply, schedule(state)}
  end

  defp audit_page(state) do
    opts =
      [page_size: state.page_size]
      |> maybe_put(:continuation_token, state.continuation_token)
      |> maybe_put(:after_meeting_id, state.after_meeting_id)

    case Release.audit_group_projection_page(opts) do
      {:ok, %{continuation_token: nil}} ->
        {:ok, %{state | continuation_token: nil, after_meeting_id: nil}}

      {:ok, page} ->
        {:ok,
         %{
           state
           | continuation_token: page.continuation_token,
             after_meeting_id: page.after_meeting_id
         }}

      {:error, :meeting_source_unsealed} ->
        {:ok, %{state | continuation_token: nil, after_meeting_id: nil}}

      {:error, _reason} = error ->
        {error, state}
    end
  end

  defp schedule(%{timer_ref: nil, interval_ms: interval_ms} = state)
       when is_integer(interval_ms) and interval_ms > 0 do
    %{state | timer_ref: SystemsClock.send_after(SystemsRuntime.Proc.self(), :audit, interval_ms)}
  end

  defp maybe_put(opts, _key, nil), do: opts
  defp maybe_put(opts, key, value), do: Keyword.put(opts, key, value)

  defp observe(:ok) do
    SystemsRuntime.Telemetry.execute(
      [:salix_meet, :meeting_group_projection, :audit],
      %{drift_count: 0},
      %{outcome: :ok}
    )
  end

  defp observe({:error, reason}) do
    Logger.error("meeting group projection audit detected drift: #{inspect(reason)}")

    SystemsRuntime.Telemetry.execute(
      [:salix_meet, :meeting_group_projection, :audit],
      %{drift_count: 1},
      %{outcome: :error, reason: reason}
    )
  end
end
