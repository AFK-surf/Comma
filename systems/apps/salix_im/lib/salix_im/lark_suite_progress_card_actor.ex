defmodule SalixIM.LarkSuiteProgressCardActor do
  @moduledoc """
  One progress-card surface per Feishu or Lark chat, on the Router owner.

  The actor reads canonical Session Activity of the Router session and
  gates it by the source messages this chat handed to the Router, as
  `SalixIM.PrivateChatStatusActor` does. A turn starts when the Router's
  activation holds one of those sources and ends when it holds none of them.

  The card names a step only while every source of the Router's activation
  belongs to this chat. When the Router works on another chat's message in
  the same activation, the card shows generic work, so no step of another
  chat reaches this one.

  Bounds per actor: 32 accepted sources, each kept at most 30 minutes; one
  card per turn; a turn's card stops updating after 60 minutes; at most 18
  writes per card, one kept for the final state; at most one write every 5
  seconds for a new step, and one every 15, 30 or 60 seconds for the elapsed
  time as the turn grows; at most one activity read per second. There is one actor per
  chat with a pending source, at most 1024 per node.

  Nothing is durable. A crash or owner change loses the card updates; the
  next accepted message starts a new surface.
  """

  use SystemsRuntime.Server

  alias SalixIM.LarkSuiteProgressCardPlacement
  alias SalixIM.LarkSuiteProgressCardView, as: View
  alias SalixIM.Ports.SessionActivity

  @max_sources 32
  @source_ttl_ms 30 * 60_000
  @post_delay_ms 8_000
  @step_write_ms 5_000
  # Feishu and Lark cap how often one message can be edited. The card keeps
  # one write of its budget for the final state, and the elapsed time
  # refreshes less often as a turn grows long.
  @max_writes 18
  @kept_steps 10
  @read_interval_ms 1_000
  @retry_ms 5_000
  @max_turn_ms 60 * 60_000
  @final_attempts 3
  @realtime_key "_participant_realtime"

  def key(target), do: {target["group_id"], target["connect_id"], target["chat_id"]}

  def child_spec(opts),
    do: %{
      id: {__MODULE__, key(opts[:target])},
      start: {__MODULE__, :start_link, [opts]},
      restart: :temporary
    }

  def start_link(opts) do
    name =
      {:via, SystemsRuntime.Registry, {SalixIM.LarkSuiteProgressCardRegistry, key(opts[:target])}}

    SystemsRuntime.Server.start_link(__MODULE__, opts, name: name)
  end

  def activate(pid, source, session_id),
    do: SystemsRuntime.Server.cast(pid, {:activate, source, session_id})

  @impl true
  def init(opts) do
    target = Keyword.fetch!(opts, :target)

    {:ok,
     %{
       target: target,
       agent_id: Keyword.fetch!(opts, :agent_id),
       session_id: nil,
       sources: [],
       turn: nil,
       subscribed?: false,
       timer: nil,
       last_read_at: 0,
       backoff_until: 0,
       client: Keyword.get(opts, :client, client())
     }, {:continue, :arm}}
  end

  @impl true
  def handle_continue(:arm, state), do: {:noreply, schedule(state, now() + @post_delay_ms)}

  @impl true
  def handle_cast({:activate, source, session_id}, state) do
    prefix = "im_provider:#{state.target["provider"]}:#{state.target["connect_id"]}:"
    source_id = source["source_id"]

    if is_binary(source_id) and String.starts_with?(source_id, prefix) and
         is_binary(session_id) and session_id != "" do
      state = switch_session(state, session_id)
      entry = Map.put(source, "accepted_at", now())

      sources =
        [entry | Enum.reject(state.sources, &(&1["source_id"] == source_id))]
        |> Enum.take(@max_sources)

      {:noreply, state |> Map.put(:sources, sources) |> subscribe() |> schedule(now())}
    else
      {:noreply, state}
    end
  end

  def handle_cast({:adopt, sources, turn, session_id}, state) do
    state = switch_session(state, session_id)
    known = MapSet.new(state.sources, & &1["source_id"])
    sources = state.sources ++ Enum.reject(sources, &MapSet.member?(known, &1["source_id"]))

    state =
      %{state | sources: Enum.take(sources, @max_sources), turn: state.turn || turn}
      |> subscribe()

    {:noreply, schedule(state, now())}
  end

  @impl true
  def handle_info({:session_activity_updated, agent_id, session_id}, state)
      when agent_id == state.agent_id and session_id == state.session_id,
      do: {:noreply, schedule(state, max(now(), state.last_read_at + @read_interval_ms))}

  def handle_info({:tick, token}, %{timer: {_, token, _}} = state) do
    state = %{state | timer: nil}

    if LarkSuiteProgressCardPlacement.local_owner?(state.agent_id) do
      tick(state)
    else
      hand_off(state)
      {:stop, :normal, state}
    end
  end

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    if state.subscribed?, do: SessionActivity.unsubscribe(state.agent_id, state.session_id)
    :ok
  catch
    _, _ -> :ok
  end

  defp tick(state) do
    now = now()
    state = %{state | last_read_at: now}
    state = drop_stale_sources(state, now)

    state =
      if SalixIM.LarkSuiteProgressCard.enabled?(),
        do: advance(state, read(state), now),
        else: %{state | sources: [], turn: nil}

    if is_nil(state.turn) and state.sources == [] do
      {:stop, :normal, state}
    else
      {:noreply, schedule(state, next_at(state, now))}
    end
  rescue
    _ -> {:stop, :normal, state}
  catch
    _, _ -> {:stop, :normal, state}
  end

  defp read(%{session_id: nil}), do: :unknown

  defp read(state) do
    case SessionActivity.get(state.agent_id, state.session_id) do
      {:ok, snapshot} -> classify(snapshot, source_ids(state))
      _ -> :unknown
    end
  rescue
    _ -> :unknown
  catch
    _, _ -> :unknown
  end

  @doc false
  def classify(snapshot, ours) when is_map(snapshot) do
    active = snapshot["_active_source_message_ids"]
    mine = if is_list(active), do: Enum.filter(active, &MapSet.member?(ours, &1)), else: []

    cond do
      snapshot["state"] == "stopped" ->
        :idle

      snapshot["state"] not in ["active", "error"] or not is_list(active) ->
        :unknown

      mine == [] ->
        :idle

      snapshot["state"] == "error" ->
        {:error, mine, error_reason(snapshot["status"])}

      not Enum.all?(active, &MapSet.member?(ours, &1)) ->
        {:working, mine, :shared}

      true ->
        realtime = get_in(snapshot, [@realtime_key, "activity"])
        {:working, mine, if(is_map(realtime), do: realtime)}
    end
  end

  def classify(_snapshot, _ours), do: :unknown

  # `SalixAgent.SessionActivity` words an error as `error: <reason>`.
  defp error_reason("error: " <> reason), do: String.trim(reason)
  defp error_reason(_status), do: nil

  # ---- turn ----

  defp advance(state, :unknown, now), do: maybe_expire(state, now)

  defp advance(%{turn: nil} = state, :idle, _now), do: state
  defp advance(state, :idle, now), do: finish(state, :done, now)

  defp advance(%{turn: nil} = state, {:error, _mine, _reason}, _now), do: state

  defp advance(state, {:error, _mine, reason}, now),
    do: finish(%{state | turn: %{state.turn | error: reason}}, :error, now)

  defp advance(state, {:working, mine, realtime}, now) do
    state =
      case state.turn do
        nil ->
          start_turn(state, mine, now)

        %{final: final} when not is_nil(final) ->
          state

        turn ->
          if MapSet.disjoint?(turn.sources, MapSet.new(mine)),
            do: state |> finish(:done, now) |> start_turn(mine, now),
            else: %{state | turn: %{turn | sources: MapSet.union(turn.sources, MapSet.new(mine))}}
      end

    case state.turn do
      %{final: nil} = turn ->
        turn = record_step(turn, realtime, state.target["provider"])

        %{state | turn: turn}
        |> maybe_expire(now)
        |> write(now)

      _finishing ->
        write(state, now)
    end
  end

  defp start_turn(%{turn: %{final: final}} = state, _mine, _now) when not is_nil(final),
    do: state

  defp start_turn(state, mine, now) do
    reply =
      Enum.find(state.sources, &(&1["source_id"] in mine)) ||
        %{"source_id" => hd(mine), "message_id" => "", "thread" => false, "locale" => "en"}

    turn = %{
      sources: MapSet.new(mine),
      reply: reply,
      started_at: now,
      card_id: nil,
      abandoned?: false,
      current: nil,
      current_key: nil,
      steps: [],
      step_count: 0,
      written_key: nil,
      last_write_at: 0,
      final: nil,
      final_attempts: 0,
      writes: 0,
      error: nil
    }

    %{state | turn: turn}
  end

  defp record_step(turn, nil, _provider), do: turn

  # Another chat's message shares the activation: no step is named.
  defp record_step(turn, :shared, _provider), do: %{close_step(turn) | current: nil}

  defp record_step(turn, activity, provider) do
    locale = turn.reply["locale"]

    case View.step(activity, locale, product(provider, locale)) do
      nil ->
        turn

      {kind, label} ->
        step_key = activity["tool_call_id"] || activity["sequence"] || label

        cond do
          kind == :tool and turn.current_key == step_key ->
            turn

          kind == :tool ->
            %{
              close_step(turn)
              | current: label,
                current_key: step_key,
                step_count: turn.step_count + 1
            }

          true ->
            %{close_step(turn) | current: label, current_key: nil}
        end
    end
  end

  # A running tool step ends when the next frame arrives.
  defp close_step(%{current_key: nil} = turn), do: turn

  defp close_step(turn) do
    steps =
      if List.last(turn.steps) == turn.current,
        do: turn.steps,
        else: Enum.take(turn.steps ++ [turn.current], -@kept_steps)

    %{turn | steps: steps, current_key: nil}
  end

  defp maybe_expire(%{turn: %{final: nil, started_at: started}} = state, now)
       when now - started >= @max_turn_ms,
       do: finish(state, :expired, now)

  defp maybe_expire(state, _now), do: state

  defp finish(%{turn: %{final: final}} = state, _phase, now) when not is_nil(final),
    do: write(state, now)

  defp finish(state, phase, now) do
    turn = %{close_step(state.turn) | final: phase}
    write(%{state | turn: turn}, now)
  end

  # ---- card writes ----

  defp write(%{turn: %{abandoned?: true} = turn} = state, _now) do
    if turn.final, do: end_turn(state), else: state
  end

  defp write(%{turn: %{card_id: nil} = turn} = state, now) do
    cond do
      # A Router that answers within the delay leaves no card behind.
      turn.final ->
        end_turn(state)

      now < state.backoff_until ->
        state

      now - turn.started_at < @post_delay_ms ->
        state

      true ->
        post(state, now)
    end
  end

  defp write(%{turn: turn} = state, now) do
    cond do
      now < state.backoff_until ->
        state

      turn.final ->
        patch(state, now)

      turn.writes >= @max_writes - 1 ->
        state

      content_key(turn) != turn.written_key and now - turn.last_write_at >= @step_write_ms ->
        patch(state, now)

      now - turn.last_write_at >= elapsed_write_ms(turn, now) ->
        patch(state, now)

      true ->
        state
    end
  end

  defp post(state, now) do
    turn = state.turn
    card = View.render(view(turn, now))

    case state.client.post(write_target(state), turn.reply, card, post_uuid(state, turn)) do
      {:ok, card_id} ->
        observe(:posted)
        written(state, %{turn | card_id: card_id}, now)

      {:error, :retry} ->
        observe(:retry)
        %{state | backoff_until: now + @retry_ms}

      {:error, _reason} ->
        observe(:failed)
        %{state | turn: %{turn | abandoned?: true}}
    end
  end

  defp patch(state, now) do
    turn = state.turn
    card = View.render(view(turn, now))

    case state.client.patch(write_target(state), turn.card_id, card) do
      :ok ->
        state = written(state, turn, now)
        if turn.final, do: end_turn(state), else: state

      {:error, :retry} ->
        observe(:retry)
        state = %{state | backoff_until: now + @retry_ms}
        give_up_final(state)

      {:error, _reason} ->
        observe(:failed)
        if turn.final, do: end_turn(state), else: %{state | turn: %{turn | abandoned?: true}}
    end
  end

  defp write_target(state), do: Map.put(state.target, "agent_id", state.agent_id)

  defp written(state, turn, now),
    do: %{
      state
      | turn: %{
          turn
          | written_key: content_key(turn),
            last_write_at: now,
            writes: turn.writes + 1
        }
    }

  defp elapsed_write_ms(turn, now) do
    cond do
      now - turn.started_at < 2 * 60_000 -> 15_000
      now - turn.started_at < 5 * 60_000 -> 30_000
      true -> 60_000
    end
  end

  defp give_up_final(%{turn: %{final: nil}} = state), do: state

  defp give_up_final(%{turn: turn} = state) do
    attempts = turn.final_attempts + 1

    if attempts >= @final_attempts,
      do: end_turn(state),
      else: %{state | turn: %{turn | final_attempts: attempts}}
  end

  # The turn's sources are settled: a later activation does not reopen them.
  defp end_turn(%{turn: turn} = state) do
    sources = Enum.reject(state.sources, &MapSet.member?(turn.sources, &1["source_id"]))
    %{state | turn: nil, sources: sources}
  end

  defp content_key(turn), do: {turn.final, turn.current, turn.steps}

  defp view(turn, now) do
    %{
      phase: turn.final || :working,
      locale: turn.reply["locale"],
      elapsed_ms: now - turn.started_at,
      current: turn.current,
      steps: turn.steps,
      step_count: turn.step_count,
      error: turn.error
    }
  end

  # Feishu and Lark send at most one message per `uuid` in an hour, so a
  # retried post after an unknown outcome returns the card it already sent.
  # The limit is 50 characters.
  defp post_uuid(state, turn) do
    digest =
      :crypto.hash(
        :sha256,
        "progress-card:#{state.target["connect_id"]}:#{turn.reply["source_id"]}:#{turn.started_at}"
      )

    "pc-" <> String.slice(Base.encode16(digest, case: :lower), 0, 40)
  end

  defp product("lark", _locale), do: "Lark"
  defp product(_feishu, "zh"), do: "飞书"
  defp product(_feishu, _locale), do: "Feishu"

  # ---- scheduling ----

  defp next_at(%{turn: nil} = state, now) do
    case state.sources do
      [] -> now + @source_ttl_ms
      sources -> Enum.min(Enum.map(sources, & &1["accepted_at"])) + @source_ttl_ms
    end
  end

  defp next_at(%{turn: turn} = state, now) do
    at =
      cond do
        turn.final -> now + @retry_ms
        turn.abandoned? -> now + 60_000
        is_nil(turn.card_id) -> turn.started_at + @post_delay_ms
        turn.writes >= @max_writes - 1 -> now + 60_000
        content_key(turn) != turn.written_key -> turn.last_write_at + @step_write_ms
        true -> turn.last_write_at + elapsed_write_ms(turn, now)
      end

    at = max(at, state.backoff_until)
    min(at, turn.started_at + @max_turn_ms)
  end

  defp schedule(%{timer: {_ref, _token, at}} = state, wanted) when at <= wanted, do: state

  defp schedule(state, wanted) do
    case state.timer do
      {ref, _token, _at} -> SystemsClock.cancel_timer(ref)
      nil -> :ok
    end

    token = SystemsRuntime.Proc.make_ref()

    ref =
      SystemsClock.send_after(SystemsRuntime.Proc.self(), {:tick, token}, max(wanted - now(), 0))

    %{state | timer: {ref, token, wanted}}
  end

  # ---- sources and session ----

  defp source_ids(state) do
    ids = MapSet.new(state.sources, & &1["source_id"])
    if state.turn, do: MapSet.union(ids, state.turn.sources), else: ids
  end

  defp drop_stale_sources(state, now) do
    %{state | sources: Enum.filter(state.sources, &(now - &1["accepted_at"] < @source_ttl_ms))}
  end

  defp switch_session(%{session_id: session_id} = state, session_id), do: state

  defp switch_session(state, session_id) do
    if state.subscribed?, do: SessionActivity.unsubscribe(state.agent_id, state.session_id)
    %{state | session_id: session_id, sources: [], turn: nil, subscribed?: false}
  end

  defp subscribe(%{subscribed?: true} = state), do: state
  defp subscribe(%{session_id: nil} = state), do: state

  defp subscribe(state) do
    case SessionActivity.subscribe(state.agent_id, state.session_id) do
      :ok -> %{state | subscribed?: true}
      _ -> state
    end
  end

  # The ring placed the Router on another node: the actor there takes over
  # the sources and the card of the current turn.
  defp hand_off(%{session_id: nil}), do: :ok

  defp hand_off(state) do
    me = SystemsRuntime.Proc.self()

    case LarkSuiteProgressCardPlacement.ensure_started(state.agent_id, state.target) do
      {:ok, pid} when pid != me ->
        SystemsRuntime.Server.cast(pid, {:adopt, state.sources, state.turn, state.session_id})

      _ ->
        :ok
    end
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  defp observe(outcome),
    do: SalixIM.LarkSuiteProgressCard.observe(outcome, "lark_suite_progress_card_write")

  defp client,
    do:
      SystemsRuntime.get_env(
        :salix_im,
        :lark_suite_progress_card_client,
        SalixIM.LarkSuiteProgressCardClient
      )

  # Cards show wall-clock durations and move between nodes with the turn.
  defp now, do: SystemsClock.system_time(:millisecond)
end
