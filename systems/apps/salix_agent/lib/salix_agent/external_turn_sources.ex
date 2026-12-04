defmodule SalixAgent.ExternalTurnSources do
  @moduledoc """
  Agent-owner-local record of the inputs an external runtime (a CMFT machine)
  took for a Session and has not finished a turn on.

  A cloud round names the inputs it works on in its activation
  (`_active_source_message_ids` of the Session's activity). An external turn
  runs no round of the owner, so the owner records each input the machine
  acknowledged (`SalixAgent.AgentActor.SessionDelivery`) and the turn's
  `"idle"` report clears them (`SalixAgent.AgentActor.SessionCommand`). The
  machine steers an input that arrives during a turn into that turn, so every
  input taken before `"idle"` belongs to the turn that ends.

  While the external turn's activity is live,
  `SalixAgent.AgentActor.participant_realtime_snapshot/3` reports these inputs
  as the Session's active sources. The per-thread status surfaces (Slack
  thread status, Feishu and Lark progress card) then show work only in the
  threads of these inputs.

  The inputs stay for as long as the machine reports the turn: each
  `"working"` report renews them (`touch/2`), however long the turn runs.
  The surfaces show them only while the turn's external activity is live
  (`SalixAgent.ActivitySurface`, which drops an activity not reported for a
  while), so a machine that stops reporting stops showing work there.

  Presentation only, like `SalixAgent.ActivitySurface`: nothing is durable, a
  lost owner loses the record, and a record neither renewed nor cleared for
  30 minutes (a machine lost without its `"idle"` report) is dropped. At most
  32 inputs per Session; the oldest goes first.
  """

  use SystemsRuntime.Server

  @table __MODULE__
  @max_sources 32
  @max_idle_ms 30 * 60_000

  def start_link(opts \\ []),
    do: SystemsRuntime.Server.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_opts) do
    _ = SystemsRuntime.ETS.new(@table, [:named_table, :public, :set, read_concurrency: true])
    {:ok, %{}}
  end

  @doc "Records `source_id` as taken by the external runtime for the Session."
  @spec taken(String.t(), String.t(), String.t()) :: :ok
  def taken(agent_id, session_id, source_id)
      when is_binary(agent_id) and is_binary(session_id) and is_binary(source_id) and
             source_id != "" do
    now = now_ms()

    sources =
      (Enum.reject(live(agent_id, session_id, now), &(&1 == source_id)) ++ [source_id])
      |> Enum.take(-@max_sources)

    SystemsRuntime.ETS.insert(@table, {{agent_id, session_id}, sources, now})
    :ok
  rescue
    ArgumentError -> :ok
  end

  def taken(_agent_id, _session_id, _source_id), do: :ok

  @doc "Renews the Session's inputs: the machine reported its turn as working."
  @spec touch(String.t(), String.t()) :: :ok
  def touch(agent_id, session_id) when is_binary(agent_id) and is_binary(session_id) do
    now = now_ms()

    case live(agent_id, session_id, now) do
      [] -> :ok
      sources -> SystemsRuntime.ETS.insert(@table, {{agent_id, session_id}, sources, now})
    end

    :ok
  rescue
    ArgumentError -> :ok
  end

  def touch(_agent_id, _session_id), do: :ok

  @doc "Forgets the Session's inputs: its external turn ended."
  @spec clear(String.t(), String.t()) :: :ok
  def clear(agent_id, session_id) when is_binary(agent_id) and is_binary(session_id) do
    SystemsRuntime.ETS.delete(@table, {agent_id, session_id})
    :ok
  rescue
    ArgumentError -> :ok
  end

  def clear(_agent_id, _session_id), do: :ok

  @doc "The Session's taken inputs, oldest first."
  @spec list(String.t(), String.t()) :: [String.t()]
  def list(agent_id, session_id) when is_binary(agent_id) and is_binary(session_id),
    do: live(agent_id, session_id, now_ms())

  def list(_agent_id, _session_id), do: []

  # A record not renewed for `@max_idle_ms` belongs to a lost machine.
  defp live(agent_id, session_id, now) do
    case SystemsRuntime.ETS.lookup(@table, {agent_id, session_id}) do
      [{_key, sources, touched_at}] when now - touched_at <= @max_idle_ms ->
        sources

      [{key, _sources, _touched_at}] ->
        SystemsRuntime.ETS.delete(@table, key)
        []

      _none ->
        []
    end
  rescue
    ArgumentError -> []
  end

  defp now_ms, do: SystemsClock.monotonic_time(:millisecond)
end
