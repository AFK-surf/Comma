defmodule SalixIM.LarkSuiteProgressCardActor do
  @moduledoc """
  One progress-card surface per Feishu or Lark chat, on the Router owner.

  A turn starts as the Router takes a source message of this chat: its card
  is posted at once. The actor reads canonical Session Activity of the
  Router session and gates it by the source messages this chat handed to
  the Router, as `SalixIM.PrivateChatStatusActor` does. A source the Router
  takes while a turn runs joins it. The turn ends when the Router's
  activation, having held one of its sources, holds none of them, or when
  it never showed one of them within 10 seconds (a run too short to read).
  The card then shows the total time if the Router sent a message in this
  chat during the turn (`SalixIM.LarkSuiteProgressCard.record_outbound/5`),
  and is taken back if it did not.

  The card names a step only while every source of the Router's activation
  belongs to this chat. When the Router works on another chat's message in
  the same activation, the card shows generic work, so no step of another
  chat reaches this one.

  A turn lasts as long as the Router is live: each read that shows the
  Router working, here or on another message, renews the turn and its
  sources. A turn not renewed for 30 minutes ends, as
  `SalixAgent.ExternalTurnSources` drops a CMFT turn's inputs: the Router
  was lost without ending its turn. A CMFT machine's `working` heartbeat
  keeps its activity live (`SalixAgent.ActivitySurface`), however long its
  turn runs.

  Bounds per actor: 32 accepted sources, each dropped 30 minutes after the
  last read that showed the Router live; one card per turn; at most 18
  writes per card, one kept for the final state or the take-back, which
  waits 3 seconds for a send still on its way; at most one write every 5
  seconds for a new step, and one every 15, 30 or 60 seconds for the elapsed
  time as the turn grows; at most one activity read per second. There is one actor per
  chat with a pending source, at most 1024 per node.

  The actor also owns the `OnIt` reaction of each source it accepts, and of
  each request in a Task thread of the chat that the Router handed to a
  Worker (no card there: the Worker's step shows in the Task's own surfaces)
  (`SalixIM.LarkMessageAck`). It adds the reaction as the source arrives and
  removes it when that source's turn ends: the Router's activation held the
  source and then let it go (answered or not), or failed while it held it,
  or the Task thread's Worker stopped showing a status after it showed one;
  the Router went idle after the source arrived, or was idle 10 seconds
  after it, with no read that showed it (a Task thread whose Worker has not
  started keeps waiting); or no read showed the source held for 30 minutes. A source the Router has
  not reached yet keeps its reaction while an earlier turn ends. At most 32
  reactions wait per actor; the oldest is removed beyond that.

  Nothing is durable. An owner change removes the waiting reactions and
  hands the card over; a crash loses the card updates and leaves the
  reactions. The next accepted message starts a new surface.
  """

  use SystemsRuntime.Server

  alias SalixIM.LarkSuiteProgressCardPlacement
  alias SalixIM.LarkSuiteProgressCardView, as: View
  alias SalixIM.Ports.SessionActivity

  @max_sources 32
  # As `SalixAgent.ExternalTurnSources`: a record not renewed for this long
  # belongs to a lost Router.
  @live_window_ms 30 * 60_000
  @unseen_ms 10_000
  @answer_grace_ms 3_000
  @step_write_ms 5_000
  # Feishu and Lark cap how often one message can be edited. The card keeps
  # one write of its budget for the final state, and the elapsed time
  # refreshes less often as a turn grows long.
  @max_writes 18
  @kept_steps 10
  @read_interval_ms 1_000
  @retry_ms 5_000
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

  @doc "A request of a Task thread, for its `OnIt` alone. Call it on the actor's node."
  def activate_conversation(pid, source),
    do: SystemsRuntime.Server.cast(pid, {:activate_conversation, source})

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
       reactions: %{},
       conversation_sessions: MapSet.new(),
       timer: nil,
       last_read_at: 0,
       backoff_until: 0,
       client: Keyword.get(opts, :client, client())
     }, {:continue, :arm}}
  end

  @impl true
  # An actor no source reaches ends by itself.
  def handle_continue(:arm, state), do: {:noreply, schedule(state, now() + @unseen_ms)}

  @impl true
  def handle_cast({:activate, source, session_id}, state) do
    prefix = "im_provider:#{state.target["provider"]}:#{state.target["connect_id"]}:"
    source_id = source["source_id"]

    if is_binary(source_id) and String.starts_with?(source_id, prefix) and
         is_binary(session_id) and session_id != "" do
      state = switch_session(state, session_id)
      entry = Map.put(source, "live_at", now())

      sources =
        [entry | Enum.reject(state.sources, &(&1["source_id"] == source_id))]
        |> Enum.take(@max_sources)

      {:noreply,
       state
       |> Map.put(:sources, sources)
       |> add_reaction(source)
       |> subscribe()
       |> schedule(now())}
    else
      {:noreply, state}
    end
  end

  # A request in a Task thread the Router handed to a Worker: `OnIt` only, no
  # card. It is sent from this node (`activate_conversation_local/3`), never
  # across versions.
  def handle_cast({:activate_conversation, source}, state) do
    conversation_id = source["conversation_id"]

    if is_binary(conversation_id) and conversation_id != "" do
      state =
        state
        |> add_reaction(source)
        |> then(fn state ->
          case state.reactions[source["source_id"]] do
            %{} = reaction ->
              reactions =
                Map.put(
                  state.reactions,
                  source["source_id"],
                  Map.put(reaction, :conversation_id, conversation_id)
                )

              %{state | reactions: reactions}

            nil ->
              state
          end
        end)

      {:noreply, schedule(state, now())}
    else
      {:noreply, state}
    end
  end

  # The Router sent a message in this chat: the turn's card ends answered.
  def handle_cast(:answered, %{turn: %{} = turn} = state),
    do: {:noreply, %{state | turn: %{turn | answered?: true}} |> schedule(now())}

  def handle_cast(:answered, state), do: {:noreply, state}

  def handle_cast({:adopt, sources, turn, session_id}, state) do
    state = switch_session(state, session_id)
    known = MapSet.new(state.sources, & &1["source_id"])
    sources = state.sources ++ Enum.reject(sources, &MapSet.member?(known, &1["source_id"]))

    # A turn handed over by an older node lacks the fields it never kept.
    turn =
      if is_map(turn),
        do: Map.merge(%{seen?: true, answered?: false, ended_at: nil, live_at: now()}, turn)

    sources = Enum.map(sources, &Map.put_new(&1, "live_at", now()))

    state =
      %{state | sources: Enum.take(sources, @max_sources), turn: state.turn || turn}
      |> subscribe()

    {:noreply, schedule(state, now())}
  end

  @impl true
  def handle_info({:session_activity_updated, agent_id, session_id}, state) do
    if (agent_id == state.agent_id and session_id == state.session_id) or
         MapSet.member?(state.conversation_sessions, {agent_id, session_id}),
       do: {:noreply, schedule(state, max(now(), state.last_read_at + @read_interval_ms))},
       else: {:noreply, state}
  end

  def handle_info({:tick, token}, %{timer: {_, token, _}} = state) do
    state = %{state | timer: nil}

    if LarkSuiteProgressCardPlacement.local_owner?(state.agent_id) do
      tick(state)
    else
      # The new owner knows only the sources and the card: the reactions
      # this actor added end here.
      state = release_reactions(state)
      hand_off(state)
      {:stop, :normal, state}
    end
  end

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    if state.subscribed?, do: SessionActivity.unsubscribe(state.agent_id, state.session_id)
    release_conversation_sessions(state)
    :ok
  catch
    _, _ -> :ok
  end

  defp tick(state) do
    now = now()
    state = %{state | last_read_at: now}
    state = drop_stale_sources(state, now)

    {read, snapshot} = read(state)

    state =
      state
      |> take_sources(now)
      |> renew(read, now)
      |> advance(read, now)
      |> settle_reactions(snapshot, now)

    if is_nil(state.turn) and state.sources == [] and state.reactions == %{} do
      {:stop, :normal, state}
    else
      if System.get_env("PCDBG"),
        do:
          IO.puts(
            "TICK #{inspect(self())} d=#{next_at(state, now) - now} w=#{state.turn && state.turn.writes} f=#{inspect(state.turn && state.turn.final)} t=#{inspect(state.timer)}"
          )

      {:noreply, schedule(state, next_at(state, now))}
    end
  rescue
    _ -> {:stop, :normal, state}
  catch
    _, _ -> {:stop, :normal, state}
  end

  defp read(%{session_id: nil}), do: {:unknown, nil}

  defp read(state) do
    case SessionActivity.get(state.agent_id, state.session_id) do
      {:ok, snapshot} -> {classify(snapshot, source_ids(state)), snapshot}
      _ -> {:unknown, nil}
    end
  rescue
    _ -> {:unknown, nil}
  catch
    _, _ -> {:unknown, nil}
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

      # The Router works on other messages: a turn it held is over, one it
      # has not reached yet waits.
      mine == [] ->
        :elsewhere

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

  # A source taken while no turn runs starts one; one taken while a turn
  # runs joins it. The card goes out at once either way.
  defp take_sources(%{sources: []} = state, _now), do: state

  defp take_sources(%{turn: nil} = state, now),
    do: start_turn(state, Enum.map(state.sources, & &1["source_id"]), now)

  defp take_sources(%{turn: %{final: nil} = turn} = state, _now) do
    sources = MapSet.union(turn.sources, MapSet.new(state.sources, & &1["source_id"]))
    %{state | turn: %{turn | sources: sources}}
  end

  defp take_sources(state, _now), do: state

  # A read that shows the Router working, on this chat's message or on
  # another, renews the turn and the sources waiting for it.
  defp renew(state, read, now) when read == :elsewhere or is_tuple(read) do
    sources = Enum.map(state.sources, &Map.put(&1, "live_at", now))

    turn =
      case state.turn do
        %{final: nil} = turn -> %{turn | live_at: now}
        turn -> turn
      end

    %{state | sources: sources, turn: turn}
  end

  defp renew(state, _read, _now), do: state

  # An actor with only Task thread reactions has no Router read and no turn.
  defp advance(%{turn: nil} = state, :unknown, _now), do: state
  defp advance(state, :unknown, now), do: state |> maybe_expire(now) |> write(now)

  defp advance(%{turn: nil} = state, :idle, _now), do: state

  defp advance(%{turn: %{seen?: false} = turn} = state, :idle, now) do
    if now - turn.started_at >= @unseen_ms,
      do: finish(state, :done, now),
      else: state |> maybe_expire(now) |> write(now)
  end

  defp advance(state, :idle, now), do: finish(state, :done, now)

  defp advance(%{turn: nil} = state, :elsewhere, _now), do: state

  defp advance(%{turn: %{seen?: false}} = state, :elsewhere, now),
    do: state |> maybe_expire(now) |> write(now)

  defp advance(state, :elsewhere, now), do: finish(state, :done, now)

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
          if turn.seen? and MapSet.disjoint?(turn.sources, MapSet.new(mine)),
            do: state |> finish(:done, now) |> start_turn(mine, now),
            else: %{state | turn: %{turn | sources: MapSet.union(turn.sources, MapSet.new(mine))}}
      end

    case state.turn do
      %{final: nil} = turn ->
        turn = record_step(%{turn | seen?: true}, realtime, state.target["provider"])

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
      live_at: now,
      card_id: nil,
      # With the card turned off, a turn still runs for its reactions.
      abandoned?: not SalixIM.LarkSuiteProgressCard.enabled?(),
      seen?: false,
      answered?: false,
      ended_at: nil,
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

  # No read showed the Router live for the window: it was lost mid-turn.
  defp maybe_expire(%{turn: %{final: nil, live_at: live_at}} = state, now)
       when now - live_at >= @live_window_ms,
       do: finish(state, :expired, now)

  defp maybe_expire(state, _now), do: state

  defp finish(%{turn: %{final: final}} = state, _phase, now) when not is_nil(final),
    do: write(state, now)

  defp finish(state, phase, now) do
    turn = %{close_step(state.turn) | final: phase, ended_at: now}
    write(%{state | turn: turn}, now)
  end

  # A turn that ends done without a message of the Router in this chat takes
  # its card back, once a send still on its way has had time to arrive.
  defp take_back?(%{final: :done, answered?: false, card_id: card_id, ended_at: ended_at})
       when is_binary(card_id) and is_integer(ended_at),
       do: true

  defp take_back?(_turn), do: false

  # ---- card writes ----

  defp write(%{turn: %{abandoned?: true} = turn} = state, _now) do
    if turn.final, do: end_turn(state), else: state
  end

  defp write(%{turn: %{card_id: nil} = turn} = state, now) do
    cond do
      # The card never went out: nothing to settle.
      turn.final ->
        end_turn(state)

      now < state.backoff_until ->
        state

      true ->
        post(state, now)
    end
  end

  defp write(%{turn: turn} = state, now) do
    cond do
      now < state.backoff_until ->
        state

      take_back?(turn) and now - turn.ended_at < @answer_grace_ms ->
        state

      take_back?(turn) ->
        take_back(state, now)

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

  # A take-back that fails leaves the card showing the total time instead.
  defp take_back(state, now) do
    turn = state.turn

    case state.client.delete(write_target(state), turn.card_id) do
      :ok ->
        observe(:taken_back)
        end_turn(state)

      {:error, :retry} ->
        observe(:retry)
        attempts = turn.final_attempts + 1

        if attempts >= @final_attempts,
          do: patch(%{state | turn: %{turn | answered?: true}}, now),
          else: %{
            state
            | backoff_until: now + @retry_ms,
              turn: %{turn | final_attempts: attempts}
          }

      {:error, _reason} ->
        observe(:failed)
        patch(%{state | turn: %{turn | answered?: true}}, now)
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

  defp next_at(state, now), do: min(card_next_at(state, now), reactions_next_at(state, now))

  defp card_next_at(%{turn: nil} = state, now) do
    case state.sources do
      [] -> now + @live_window_ms
      sources -> Enum.min(Enum.map(sources, & &1["live_at"])) + @live_window_ms
    end
  end

  defp card_next_at(%{turn: turn} = state, now) do
    at =
      cond do
        take_back?(turn) -> max(turn.ended_at + @answer_grace_ms, now)
        turn.final -> now + @retry_ms
        turn.abandoned? -> now + 60_000
        is_nil(turn.card_id) -> now
        turn.writes >= @max_writes - 1 -> now + 60_000
        content_key(turn) != turn.written_key -> turn.last_write_at + @step_write_ms
        true -> turn.last_write_at + elapsed_write_ms(turn, now)
      end

    at = max(at, state.backoff_until)
    unseen_at = turn.started_at + @unseen_ms
    at = if turn.seen? or turn.final != nil or now >= unseen_at, do: at, else: min(at, unseen_at)
    if turn.final, do: at, else: min(at, turn.live_at + @live_window_ms)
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

  # ---- reactions ----

  defp add_reaction(state, source) do
    source_id = source["source_id"]
    message_id = source["message_id"]

    if Map.has_key?(state.reactions, source_id) or not is_binary(message_id) or message_id == "" do
      state
    else
      case react(state, :add, message_id, nil) do
        {:ok, reaction_id} ->
          now = now()

          reaction = %{
            message_id: message_id,
            reaction_id: reaction_id,
            seen?: false,
            added_at: now,
            live_at: now
          }

          state = %{state | reactions: Map.put(state.reactions, source_id, reaction)}
          bound_reactions(state)

        _failed ->
          state
      end
    end
  end

  defp bound_reactions(state) do
    if map_size(state.reactions) > @max_sources do
      {oldest, reaction} = Enum.min_by(state.reactions, fn {_id, r} -> r.added_at end)
      remove_reaction(state, reaction)
      bound_reactions(%{state | reactions: Map.delete(state.reactions, oldest)})
    else
      state
    end
  end

  # Each reaction ends with its own source's turn, not with the card's: a
  # source the Router has not reached yet keeps it while another turn ends.
  defp settle_reactions(%{reactions: reactions} = state, _snapshot, _now)
       when map_size(reactions) == 0,
       do: release_conversation_sessions(state)

  defp settle_reactions(state, snapshot, now) do
    router_view =
      case snapshot do
        %{"state" => "stopped"} ->
          :idle

        %{"state" => phase, "_active_source_message_ids" => active}
        when phase in ["active", "error"] and is_list(active) ->
          {phase, MapSet.new(active)}

        _unknown ->
          :unknown
      end

    {reactions, state} =
      Enum.reduce(state.reactions, {%{}, state}, fn {source_id, reaction}, {kept, state} ->
        {view, state} =
          case reaction do
            %{conversation_id: conversation_id} -> conversation_view(state, conversation_id)
            _router -> {router_view, state}
          end

        held? =
          case view do
            {_phase, %MapSet{} = active} -> MapSet.member?(active, source_id)
            :working -> true
            _other -> false
          end

        seen? = reaction.seen? or held?
        # Only a read that shows the source held renews it, never a failed one.
        live_at = if held? and not match?({"error", _}, view), do: now, else: reaction.live_at
        reaction = %{reaction | seen?: seen?, live_at: live_at}

        settled? =
          case view do
            {"error", _active} -> seen?
            {"active", _active} -> seen? and not held?
            # A turn too short to read: the idle Router took the source.
            :idle -> seen? or now - reaction.added_at >= @unseen_ms
            # A Task thread's Worker may take longer to start.
            :quiet -> seen?
            _unknown -> false
          end

        if settled? or now - reaction.live_at >= @live_window_ms do
          remove_reaction(state, reaction)
          {kept, state}
        else
          {Map.put(kept, source_id, reaction), state}
        end
      end)

    state = %{state | reactions: reactions}

    if Enum.any?(Map.values(reactions), &Map.has_key?(&1, :conversation_id)),
      do: state,
      else: release_conversation_sessions(state)
  end

  # A Task thread's request is held while its Worker shows a status
  # (`SalixIM.SlackConversationStatus`, the same projection a Slack Task
  # thread shows).
  defp conversation_view(state, conversation_id) do
    case SalixIM.SlackConversationStatus.project(
           state.target["group_id"],
           conversation_id,
           state.agent_id,
           state.conversation_sessions
         ) do
      {:ok, "", _refs, subscribed} ->
        {:quiet, %{state | conversation_sessions: subscribed}}

      {:ok, _status, _refs, subscribed} ->
        {:working, %{state | conversation_sessions: subscribed}}

      {:unknown, _refs, subscribed} ->
        {:unknown, %{state | conversation_sessions: subscribed}}
    end
  rescue
    _ -> {:unknown, state}
  catch
    _, _ -> {:unknown, state}
  end

  defp release_conversation_sessions(%{conversation_sessions: sessions} = state) do
    Enum.each(sessions, fn {agent_id, session_id} ->
      SessionActivity.unsubscribe(agent_id, session_id)
    end)

    %{state | conversation_sessions: MapSet.new()}
  rescue
    _ -> %{state | conversation_sessions: MapSet.new()}
  catch
    _, _ -> %{state | conversation_sessions: MapSet.new()}
  end

  defp reactions_next_at(%{reactions: reactions}, now) when map_size(reactions) == 0,
    do: now + @live_window_ms

  defp reactions_next_at(state, now) do
    state.reactions
    |> Map.values()
    |> Enum.map(fn reaction ->
      unseen_at = reaction.added_at + @unseen_ms

      if not reaction.seen? and unseen_at > now and not Map.has_key?(reaction, :conversation_id),
        do: unseen_at,
        else: reaction.live_at + @live_window_ms
    end)
    |> Enum.min()
  end

  defp release_reactions(state) do
    Enum.each(state.reactions, fn {_source_id, reaction} -> remove_reaction(state, reaction) end)
    %{state | reactions: %{}}
  end

  defp remove_reaction(state, reaction) do
    _ = react(state, :remove, reaction.message_id, reaction.reaction_id)
    :ok
  end

  defp react(state, action, message_id, reaction_id) do
    result =
      case action do
        :add -> state.client.react(write_target(state), message_id)
        :remove -> state.client.unreact(write_target(state), message_id, reaction_id)
      end

    observe(
      case {action, result} do
        {_action, {:error, _reason}} -> :reaction_failed
        {:add, _ok} -> :reaction_added
        {:remove, _ok} -> :reaction_removed
      end
    )

    result
  rescue
    _ -> {:error, :failed}
  catch
    _, _ -> {:error, :failed}
  end

  # ---- sources and session ----

  defp source_ids(state) do
    ids = MapSet.new(state.sources, & &1["source_id"])
    if state.turn, do: MapSet.union(ids, state.turn.sources), else: ids
  end

  defp drop_stale_sources(state, now) do
    %{state | sources: Enum.filter(state.sources, &(now - &1["live_at"] < @live_window_ms))}
  end

  defp switch_session(%{session_id: session_id} = state, session_id), do: state

  defp switch_session(state, session_id) do
    if state.subscribed?, do: SessionActivity.unsubscribe(state.agent_id, state.session_id)
    state = release_reactions(state)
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
