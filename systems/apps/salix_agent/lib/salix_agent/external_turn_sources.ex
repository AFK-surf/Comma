defmodule SalixAgent.ExternalTurnSources do
  @moduledoc """
  Agent-owner-local record of the inputs an external runtime (a CMFT machine)
  took for a Session and has not finished a turn on.

  A cloud round names the inputs it works on in its activation
  (`_active_source_message_ids` of the Session's activity). An external turn
  runs no round of the owner, so the owner records each input the machine
  acknowledged (`SalixAgent.AgentActor.SessionDelivery`) and the turn's
  `"idle"` report clears them (`SalixAgent.AgentActor.SessionCommand`).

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

  The owner drops a display record after 30 minutes without renewal. It
  keeps at most 32 inputs per Session and evicts the oldest first.

  A separate record tracks human inputs for redelivery. If the provider
  reports no mention of the bot, only one-to-one chats qualify.
  A text reply without a mention in a group thread does not qualify,
  even if only one person and the bot participate.
  If the provider omits the mention flag, the input stays eligible.

  The station confirms delivery to
  this turn in a tool call's `_meta` or the idle draft's `source_message_ids`.
  If the station omits the optional idle field, only tool calls confirm inputs.
  Unconfirmed inputs wait until the next idle report. Entries expire after
  six hours. Each Session keeps at most 64 entries and evicts the oldest first.
  A late or duplicate idle report can trigger early redelivery during work.

  Any send in a thread settles all pending inputs in that thread, regardless
  of the addressee, per the kernel's `egress_answers?` rule. Only successful
  `task.create` calls without `own_work: true` count as handoffs. Sending a
  message to an existing Task does not settle an input.

  Redelivery is best effort, at most once. The owner removes due inputs before
  dispatch. Owner loss, exhausted compare-and-swap retries or dispatch failure
  can lose a redelivery. The dispatcher skips inputs beyond eight per idle.
  A replay of an `agent_input` carries the original content without a reminder.
  """

  use SystemsRuntime.Server

  require Logger

  @table __MODULE__
  @max_sources 32
  @max_idle_ms 30 * 60_000
  @max_owed 64
  @max_owed_age_ms 6 * 60 * 60_000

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

  @doc """
  Records a qualifying human input as owed an outcome in the Session's
  external turn ledger (separate from the presentation record cleared by
  `clear/2`).
  """
  @spec owe(String.t(), String.t(), String.t(), map(), map()) :: :ok
  def owe(agent_id, session_id, source_id, entry, redelivery_ref)
      when is_binary(agent_id) and is_binary(session_id) and is_binary(source_id) and
             source_id != "" and is_map(entry) and is_map(redelivery_ref) do
    dropped =
      update_owed(agent_id, session_id, 0, fn gen, order, entries ->
        item = %{
          entry: entry,
          redelivery: redelivery_ref,
          gen: gen,
          seen?: false,
          owed_at: now_ms(),
          order: order
        }

        {kept, dropped} = entries |> Map.put_new(source_id, item) |> cap_owed()
        {gen, order + 1, kept, dropped}
      end)

    if dropped > 0 do
      Salix.Telemetry.emit_operation("salix_agent", "cmft_owed_evicted", "bft", "evicted", 0)
    end

    :ok
  end

  def owe(_agent_id, _session_id, _source_id, _entry, _redelivery_ref), do: :ok

  @doc "Marks `source_ids` as confirmed delivered into the current external turn."
  @spec seen(String.t(), String.t(), [String.t()]) :: :ok
  def seen(agent_id, session_id, source_ids)
      when is_binary(agent_id) and is_binary(session_id) and is_list(source_ids) do
    update_owed(agent_id, session_id, :ok, fn gen, order, entries ->
      marked =
        Map.new(entries, fn {id, item} ->
          {id, if(id in source_ids, do: %{item | seen?: true}, else: item)}
        end)

      {gen, order, marked, :ok}
    end)
  end

  def seen(_agent_id, _session_id, _source_ids), do: :ok

  @doc """
  Removes owed entries answered by an external tool outcome fact (provider
  egress or Task handoff).
  """
  @spec settle(String.t(), String.t(), map(), [String.t()]) :: :ok
  def settle(agent_id, session_id, outcome_event, requester_source_ids \\ [])

  def settle(agent_id, session_id, %{} = event, requester_source_ids)
      when is_binary(agent_id) and is_binary(session_id) and is_list(requester_source_ids) do
    update_owed(agent_id, session_id, :ok, fn gen, order, entries ->
      {gen, order, apply_settlement(entries, event, requester_source_ids), :ok}
    end)
  end

  def settle(_agent_id, _session_id, _outcome_event, _requester_source_ids), do: :ok

  @doc """
  Ends an external turn: returns and removes owed entries that were either
  confirmed seen in this turn or recorded in an earlier turn, and advances the
  turn generation so remaining unseen entries become due on the next turn end.
  """
  @spec turn_ended(String.t(), String.t()) :: [map()]
  def turn_ended(agent_id, session_id) when is_binary(agent_id) and is_binary(session_id) do
    update_owed(agent_id, session_id, [], fn gen, order, entries ->
      {due, kept} = Enum.split_with(entries, fn {_, item} -> item.seen? or item.gen < gen end)
      {gen + 1, order, Map.new(kept), due}
    end)
    |> Enum.sort_by(fn {_source_id, item} -> item.order end)
    |> Enum.map(fn {source_id, item} ->
      %{
        "source_message_id" => source_id,
        "group_id" => item.redelivery.group_id,
        "conversation_id" => item.redelivery.conversation_id,
        "message_id" => item.redelivery.message_id,
        "participant_id" => item.redelivery.participant_id
      }
    end)
  end

  def turn_ended(_agent_id, _session_id), do: []

  defp apply_settlement(
         entries,
         %{"type" => "provider_reply_obligation_resolved", "egress" => %{} = egress},
         _requester_source_ids
       ) do
    entries
    |> Enum.reject(fn {_source_id, item} ->
      SalixAgent.InternalSession.egress_answers?(item.entry, egress)
    end)
    |> Map.new()
  end

  defp apply_settlement(
         entries,
         %{"type" => "provider_reply_obligation_resolved", "handed_off" => true} = event,
         requester_source_ids
       ) do
    case Map.get(event, "source_message_id") do
      source_id when is_binary(source_id) and source_id != "" ->
        Map.delete(entries, source_id)

      _ ->
        Map.drop(entries, requester_source_ids)
    end
  end

  defp apply_settlement(entries, _event, _requester_source_ids), do: entries

  # Delivery, tool results and idle reports can run in different processes
  # on the owner. Only the caller that replaced the exact row may return due inputs.
  defp update_owed(agent_id, session_id, fallback, change) do
    change_owed({:owed, agent_id, session_id}, change, 8, fallback)
  rescue
    ArgumentError ->
      Logger.warning("CMFT external turn record unavailable")
      fallback
  end

  defp change_owed(_key, _change, 0, fallback) do
    Logger.warning("CMFT external turn record contention")
    fallback
  end

  defp change_owed(key, change, attempts, fallback) do
    old = SystemsRuntime.ETS.lookup(@table, key)

    {gen, order, entries} =
      case old do
        [] -> {0, 0, %{}}
        [{^key, g, n, items}] -> {g, n, items}
      end

    now = now_ms()
    live = Map.reject(entries, fn {_, item} -> now - item.owed_at > @max_owed_age_ms end)
    {next_gen, next_order, kept, result} = change.(gen, order, live)
    row = {key, next_gen, next_order, kept}

    committed =
      case old do
        [] when map_size(kept) == 0 ->
          true

        [] ->
          SystemsRuntime.ETS.insert_new(@table, row)

        [previous] ->
          guard = [{:"=:=", :"$_", {:const, previous}}]

          if map_size(kept) == 0 do
            SystemsRuntime.ETS.select_delete(@table, [{{key, :_, :_, :_}, guard, [true]}]) == 1
          else
            SystemsRuntime.ETS.select_replace(@table, [
              {{key, :_, :_, :_}, guard, [{:const, row}]}
            ]) == 1
          end
      end

    if committed, do: result, else: change_owed(key, change, attempts - 1, fallback)
  end

  defp cap_owed(entries) when map_size(entries) <= @max_owed, do: {entries, 0}

  defp cap_owed(entries) do
    sorted = Enum.sort_by(entries, fn {_id, item} -> item.order end)
    drop_count = map_size(entries) - @max_owed
    kept = sorted |> Enum.drop(drop_count) |> Map.new()
    {kept, drop_count}
  end

  # A record not renewed for `@max_idle_ms` belongs to a lost machine.
  defp live_entry(agent_id, session_id, now) do
    case SystemsRuntime.ETS.lookup(@table, {agent_id, session_id}) do
      [record] -> resolve_entry(record, now)
      _none -> {[], %{}, false}
    end
  rescue
    ArgumentError -> {[], %{}, false}
  end

  @doc false
  def resolve_entry({_, s, o, t, at}, now) when now - at <= @max_idle_ms, do: {s, o, t}
  def resolve_entry({_, s, at}, now) when now - at <= @max_idle_ms, do: {s, %{}, false}

  def resolve_entry(record, _now) do
    SystemsRuntime.ETS.delete_object(@table, record)
    {[], %{}, false}
  end

  defp now_ms, do: SystemsClock.monotonic_time(:millisecond)
end
