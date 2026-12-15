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
  `SalixAgent.AgentActor.participant_realtime_snapshot/3` reads `snapshot/2`
  (or `list/2` for IDs only) to report these inputs as the Session's active
  sources. Each ETS record also carries:

  - Loop `trusted_origin` metadata passed via `taken/4` (`trusted_origin:` opt)
    for `"loop:"` inputs, so Task loop wakes can still be matched to their
    originating conversation without scanning session history.
  - A `truncated?` flag set when more than 32 inputs were recorded in the same
    turn and older IDs were evicted, so callers can fail closed or avoid
    assuming the retained list is complete.

  The per-thread status surfaces (Slack thread status, Feishu and Lark progress
  card, Task participant activity) then show work only in the threads of these
  inputs.

  The inputs stay for as long as the machine reports the turn: each
  `"working"` report renews them (`touch/2`), however long the turn runs.
  The surfaces show them only while the turn's external activity is live
  (`SalixAgent.ActivitySurface`, which drops an activity not reported for a
  while), so a machine that stops reporting stops showing work there.

  Presentation only, like `SalixAgent.ActivitySurface`: nothing is durable, a
  lost owner loses the record, and a record neither renewed nor cleared for
  30 minutes (a machine lost without its `"idle"` report) is dropped. At most
  32 inputs per Session; the oldest goes first (setting `truncated?`).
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
  @spec taken(String.t(), String.t(), String.t(), keyword()) :: :ok
  def taken(agent_id, session_id, source_id, opts \\ [])

  def taken(agent_id, session_id, source_id, opts)
      when is_binary(agent_id) and is_binary(session_id) and is_binary(source_id) and
             source_id != "" and is_list(opts) do
    now = now_ms()

    {existing_sources, existing_origins, existing_truncated?} =
      live_entry(agent_id, session_id, now)

    updated = Enum.reject(existing_sources, &(&1 == source_id)) ++ [source_id]
    truncated? = existing_truncated? or length(updated) > @max_sources
    sources = Enum.take(updated, -@max_sources)
    origins = Map.take(existing_origins, sources)

    origins =
      case Keyword.get(opts, :trusted_origin) do
        %{} = origin ->
          if String.starts_with?(source_id, "loop:"),
            do: Map.put(origins, source_id, origin),
            else: origins

        _ ->
          origins
      end

    SystemsRuntime.ETS.insert(@table, {{agent_id, session_id}, sources, origins, truncated?, now})
    :ok
  rescue
    ArgumentError -> :ok
  end

  def taken(_agent_id, _session_id, _source_id, _opts), do: :ok

  @doc "Renews the Session's inputs: the machine reported its turn as working."
  @spec touch(String.t(), String.t()) :: :ok
  def touch(agent_id, session_id) when is_binary(agent_id) and is_binary(session_id) do
    now = now_ms()

    case live_entry(agent_id, session_id, now) do
      {[], _origins, _truncated?} ->
        :ok

      {sources, origins, truncated?} ->
        SystemsRuntime.ETS.insert(
          @table,
          {{agent_id, session_id}, sources, origins, truncated?, now}
        )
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
  def list(agent_id, session_id) when is_binary(agent_id) and is_binary(session_id) do
    {sources, _origins, _truncated?} = live_entry(agent_id, session_id, now_ms())
    sources
  end

  def list(_agent_id, _session_id), do: []

  @doc "The Session's taken inputs, loop trusted origins, and whether oldest inputs were truncated."
  @spec snapshot(String.t(), String.t()) :: {[String.t()], map(), boolean()}
  def snapshot(agent_id, session_id) when is_binary(agent_id) and is_binary(session_id),
    do: live_entry(agent_id, session_id, now_ms())

  def snapshot(_agent_id, _session_id), do: {[], %{}, false}

  # A record not renewed for `@max_idle_ms` belongs to a lost machine.
  defp live_entry(agent_id, session_id, now) do
    case SystemsRuntime.ETS.lookup(@table, {agent_id, session_id}) do
      [{_key, sources, origins, truncated?, touched_at}] when now - touched_at <= @max_idle_ms ->
        {sources, origins, truncated?}

      [{_key, sources, touched_at}] when now - touched_at <= @max_idle_ms ->
        {sources, %{}, false}

      [record] ->
        SystemsRuntime.ETS.delete(@table, elem(record, 0))
        {[], %{}, false}

      _none ->
        {[], %{}, false}
    end
  rescue
    ArgumentError -> {[], %{}, false}
  end

  defp now_ms, do: SystemsClock.monotonic_time(:millisecond)
end
