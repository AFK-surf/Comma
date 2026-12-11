defmodule SalixIM.SlackRouterStatusActor do
  @moduledoc """
  Per-thread Slack assistant status and request marks for one Slack connect,
  on the Router owner. This actor is the only writer of both.

  Ingress hands every delivered message here with what it knows of it
  (`assignment`): `direct` (a DM), `mention` (it mentions the bot), `card`
  (it answers an open question card of the thread, by the card's decider),
  `thread` (a reply in a thread the bot takes part in, with neither) or
  `none` (an app's message, or one that is not for the bot), and whether the
  thread is one person's alone with the bot (`one_on_one`, from
  `SalixIM.ThreadPeople`). A message is a request for the bot when it is
  `direct`, `mention` or `card`, or a `thread` reply in a one-to-one thread
  that mentions no one else. Every other message is delivered to the Router
  as it was and gets neither a mark nor a status.

  The status is a short, fixed phrase: "is queued...", "is thinking...", "is
  working on it...", "is writing a reply..." or "is still working on it..."
  (any wait). It never names a tool, a wait reason or an id. A thread shows a
  status only for its requests: "is queued..." while the Router works on
  other messages and its activation does not hold the request yet, then the
  phrase of the step. When the activation also holds a source of another
  thread or chat, the thread shows only the generic "is working on it...",
  so no step of another thread reaches it. A Task thread shows its Worker's
  status (`SalixIM.SlackConversationStatus`).

  A request in a DM or a one-to-one thread shows the status only. Any other
  request (a top-level mention in a channel, a mention or a card answer in a
  thread of several people) gets an `:eyes:` reaction as it is queued,
  before any status write. A request whose status Slack refuses, fails to
  show, or cannot show yet because writes wait for a retry, gets `:eyes:` in
  the same pass. Each request keeps its own mark, removed when that request
  ends:

    * A visible reply was sent in the thread (`provider_reply_sent/3`): the
      requests the activation held end. If it held none of them, the Router
      answered before any read, and every request of the thread ends. The
      status is cleared and set again only while the Router keeps working on
      the thread.
    * The request left the Router's activation, or the Task thread's Worker
      stopped showing a status after it showed one: the request ends.
    * The Router is idle 10 seconds after the request with no read that
      showed it held (a turn too short to read): the request ends. A Task
      thread whose Worker has not shown a status yet keeps waiting.
    * The session reports `error` after it held the request: the request
      ends, and the thread's last source message gets one `:warning:`
      reaction, at most once per source message.
    * No read showed the request held for 30 minutes: the request ends.
    * The same status text is shown for 30 minutes with no change: the status
      is cleared and stays cleared until the projected text changes or the
      thread gets a new message.

  A request queued while the Router answers an older one of the same thread
  is not ended by that answer.

  Provider writes settle as follows. A transient Slack status failure
  retries after Slack's `Retry-After` or 5 seconds. A permanent
  `invalid_arguments` rejection is kept for that exact status, so the same
  arguments are not retried. A reaction is sent once and not retried. No
  TLA+ model covers this projection; implementation tests do.

  Bounds per connect: one actor, at most 20 threads (the oldest thread is
  evicted, its status cleared and its marks removed), at most 8 remembered
  source ids and 8 open requests per thread, one activity subscription per
  source session, one refresh timer. A tick writes at most one status per
  thread, so at most 20 `setStatus` calls; a shown status is refreshed every
  90 seconds.
  """

  use SystemsRuntime.Server

  require Logger

  alias SalixIM.Ports.SessionActivity
  alias SalixIM.Provider.Slack
  alias SalixIM.{SlackConversationStatus, SlackStatusText}
  alias SalixIM.SlackRouterStatusPlacement
  alias SalixIM.{GroupDirectory, ProviderConnects}
  alias SalixStore.{CasRecord, Keys}

  import SalixIM.Provider.Util, only: [int_or: 2, str: 1]

  @router_source "router_session"
  @conversation_source "conversation"
  # Keep the moduledoc bounds in sync with these values.
  @max_targets 20
  @max_thread_sources 8
  @max_requests 8
  @default_unseen_ms 10_000
  @default_request_live_ms 30 * 60_000
  @reaction "eyes"
  @assignments ~w(direct mention card thread none)
  @default_refresh_ms 90_000
  @default_retry_ms 5_000
  @default_stale_ms 30 * 60_000
  @reaction_request_options [timeout_ms: 4_000, pool_retries: 0]

  @record_fields ~w(record_type tenant_id group_id connect_id agent_id session_id last_inbound_at targets created_at updated_at)
  @target_fields ~w(channel_id thread_ts last_message_ts last_source_message_id last_inbound_at source_kind source_agent_id source_session_id source_sessions conversation_id excluded_agent_id last_status last_status_at status_since stale_status source_message_ids warned_source_message_id rejected_projection requests)

  defstruct connect_id: nil,
            record: %{},
            persisted?: false,
            tick_ref: nil,
            retry_at: 0,
            subscribed_sessions: MapSet.new()

  def child_spec(opts) do
    connect_id = Keyword.fetch!(opts, :connect_id)

    %{
      id: key(connect_id),
      start: {__MODULE__, :start_link, [opts]},
      restart: :transient,
      type: :worker
    }
  end

  def start_link(opts) do
    connect_id = Keyword.fetch!(opts, :connect_id)
    SystemsRuntime.Server.start_link(__MODULE__, opts, name: via(connect_id))
  end

  def key(connect_id), do: {:slack_router_status, connect_id}

  def activate(pid, connect, message, router_agent_id, session_id) do
    SystemsRuntime.Server.cast(
      pid,
      {:activate, router_activation(connect, message, router_agent_id, session_id)}
    )
  end

  def activate_conversation(
        pid,
        connect,
        message,
        owner_agent_id,
        conversation_id
      ) do
    SystemsRuntime.Server.cast(
      pid,
      {:activate,
       conversation_activation(
         connect,
         message,
         owner_agent_id,
         conversation_id
       )}
    )
  end

  def provider_reply_sent(pid, channel_id, thread_ts),
    do: SystemsRuntime.Server.cast(pid, {:provider_reply_sent, {str(channel_id), str(thread_ts)}})

  @impl true
  def init(opts) do
    connect_id = Keyword.fetch!(opts, :connect_id)
    owner_agent_id = opts |> Keyword.get(:owner_agent_id) |> str()

    case load_window(connect_id) do
      {:ok, record, persisted?} ->
        state = %__MODULE__{connect_id: connect_id, record: record, persisted?: persisted?}

        if persisted? and str(record["agent_id"]) != "" and
             (owner_agent_id == "" or owner_agent_id == str(record["agent_id"])) do
          {:ok, state, {:continue, :recover}}
        else
          {:ok, state}
        end

      {:error, reason} ->
        {:stop, {:window_read_failed, reason}}
    end
  end

  @impl true
  def handle_continue(:recover, state) do
    state = sync_window(state)

    if local_owner?(state.record) do
      force = target_keys(state.record)
      {:noreply, state |> run_tick(force) |> schedule_tick()}
    else
      handoff(state)
      {:stop, :normal, state}
    end
  end

  @impl true
  def handle_cast({:provider_reply_sent, key}, state) do
    state = sync_window(state)

    cond do
      not valid_key?(key) ->
        {:noreply, state}

      local_owner?(state.record) and target_present?(state.record, key) ->
        selected = MapSet.new([key])
        {:noreply, state |> run_tick(MapSet.new(), selected, selected) |> schedule_tick()}

      local_owner?(state.record) ->
        {:noreply, state}

      true ->
        forward_provider_reply(state, key)
        {:stop, :normal, state}
    end
  end

  def handle_cast({:activate, attrs}, state) do
    state = sync_window(state)
    owner_agent_id = str(attrs["agent_id"])

    cond do
      not valid_activation?(attrs) ->
        Logger.warning("slack status activation ignored: missing window fields")
        {:noreply, state}

      not SlackRouterStatusPlacement.local_owner?(owner_agent_id) ->
        forward_activation(state, attrs)
        {:stop, :normal, state}

      stale_inbound?(state.record, attrs["target"]) ->
        {:noreply, state}

      true ->
        {:noreply, activate_window(state, attrs)}
    end
  end

  @impl true
  def handle_info({:tick, token}, %{tick_ref: {_timer_ref, token}} = state) do
    state = state |> Map.put(:tick_ref, nil) |> sync_window()

    if local_owner?(state.record) do
      {:noreply,
       state
       |> run_tick(MapSet.new(), tick_target_keys(state))
       |> schedule_tick()}
    else
      handoff(state)
      {:stop, :normal, state}
    end
  end

  def handle_info({:tick, _token}, state), do: {:noreply, state}

  def handle_info({:session_activity_updated, agent_id, session_id}, state) do
    session_ref = {str(agent_id), str(session_id)}
    state = sync_window(state)
    affected_targets = target_keys_for_session(state.record, session_ref)

    if MapSet.member?(state.subscribed_sessions, session_ref) and
         MapSet.size(affected_targets) > 0 do
      if local_owner?(state.record) do
        {:noreply,
         state
         |> run_tick(MapSet.new(), affected_targets)
         |> schedule_tick()}
      else
        handoff(state)
        {:stop, :normal, state}
      end
    else
      {:noreply, state}
    end
  end

  defp activate_window(state, attrs) do
    timestamp = now()
    incoming = Map.put(attrs["target"], "last_inbound_at", timestamp)

    case admit(incoming, timestamp) do
      :skip -> state
      {:track, incoming} -> track_inbound(state, attrs, incoming, timestamp)
    end
  end

  # Whether one delivered message is a request (`:track`) or thread talk the
  # window keeps nothing of (`:skip`). A message without `assignment` comes
  # from an older ingress and is tracked as before.
  defp admit(incoming, timestamp) do
    assignment = str(incoming["assignment"])
    one_on_one? = incoming["one_on_one"] == true
    mentions_others? = incoming["mentions_others"] == true
    incoming = Map.drop(incoming, ["assignment", "one_on_one", "mentions_others"])

    assigned? =
      assignment in ~w(direct mention card) or
        (assignment == "thread" and one_on_one? and not mentions_others?)

    cond do
      assignment not in @assignments ->
        {:track, incoming}

      assigned? ->
        thread_reply? = str(incoming["last_message_ts"]) != str(incoming["thread_ts"])

        mode =
          if assignment == "direct" or (thread_reply? and one_on_one?),
            do: "status",
            else: "eyes"

        request = %{
          "source_message_id" => str(incoming["last_source_message_id"]),
          "message_ts" => str(incoming["last_message_ts"]),
          "mode" => mode,
          "queued_at" => timestamp,
          "live_at" => timestamp
        }

        {:track, Map.put(incoming, "requests", [request])}

      true ->
        :skip
    end
  end

  defp track_inbound(state, attrs, incoming, timestamp) do
    {targets, evicted} = upsert_target(window_targets(state.record), incoming)
    {targets, dropped} = bound_requests(targets, target_key(incoming))

    record =
      state.record
      |> Map.merge(Map.drop(attrs, ["target"]))
      |> Map.put("record_type", "slack_router_status_window")
      |> Map.put("last_inbound_at", timestamp)
      |> Map.put("targets", targets)
      |> Map.put_new("created_at", timestamp)

    case persist(state, record) do
      {:ok, state} ->
        clear_evicted(state.record, evicted)
        clear_evicted(state.record, dropped)

        # Only the new message forces a write. Eviction clears the evicted
        # thread alone, so it does not rewrite every kept thread.
        state |> run_tick(MapSet.new([target_key(incoming)])) |> schedule_tick()

      {:error, state, reason} ->
        Logger.warning(
          "slack status activation not persisted connect=#{state.connect_id}: #{inspect(reason)}"
        )

        schedule_tick(state)
    end
  end

  defp run_tick(state, force_targets),
    do: run_tick(state, force_targets, :all, MapSet.new())

  defp run_tick(state, force_targets, selected_targets),
    do: run_tick(state, force_targets, selected_targets, MapSet.new())

  defp run_tick(state, force_targets, selected_targets, cleared_targets) do
    previous = state.record

    {projections, subscribed_sessions} =
      project_targets(previous, selected_targets, state.subscribed_sessions)

    record = Map.put(previous, "targets", Enum.map(projections, &elem(&1, 0)))

    state =
      state
      |> Map.put(:record, record)
      |> Map.put(:subscribed_sessions, subscribed_sessions)
      |> sync_subscriptions(record_source_sessions(record))
      |> write_targets(projections, force_targets, cleared_targets)

    if state.record == previous do
      state
    else
      case persist(state, state.record) do
        {:ok, state} -> state
        {:error, state, _reason} -> state
      end
    end
  end

  defp project_targets(record, selected_targets, subscribed_sessions) do
    record
    |> window_targets()
    |> Enum.map_reduce(subscribed_sessions, fn target, subscribed ->
      if target_selected?(target, selected_targets) do
        {projection, projected_sessions, subscribed} =
          project_target(record, target, subscribed)

        target = put_source_sessions(target, projected_sessions)
        {{target, projection}, subscribed}
      else
        {{target, :skip}, subscribed}
      end
    end)
  end

  defp project_target(record, target, subscribed_sessions) do
    case source_kind(target) do
      @conversation_source ->
        case SlackConversationStatus.project(
               record["group_id"],
               target["conversation_id"],
               target["excluded_agent_id"],
               subscribed_sessions
             ) do
          # A Task thread's status is the Worker's: a shown step holds every
          # request of the thread, and none shown holds none.
          {:ok, "", session_refs, subscribed} ->
            {{"", :quiet}, session_refs, subscribed}

          {:ok, status, session_refs, subscribed} ->
            {{status, :working}, session_refs, subscribed}

          {:unknown, session_refs, subscribed} ->
            {{:unknown, :unknown}, session_refs, subscribed}
        end

      @router_source ->
        router_status(record, target, subscribed_sessions)
    end
  end

  defp router_status(record, target, subscribed_sessions) do
    agent_id = str(target["source_agent_id"] || record["agent_id"])
    session_id = str(target["source_session_id"] || record["session_id"])
    session_ref = {agent_id, session_id}
    projected_sessions = session_refs([session_ref])

    case subscribe_session(session_ref, subscribed_sessions) do
      {:ok, subscribed} ->
        case SessionActivity.get(agent_id, session_id) do
          {:ok, activity} when is_map(activity) ->
            {{visible_router_status(activity, target), request_view(activity)},
             projected_sessions, subscribed}

          _unavailable ->
            {{:unknown, :unknown}, projected_sessions, subscribed}
        end

      {:error, _reason} ->
        {{:unknown, :unknown}, projected_sessions, subscribed_sessions}
    end
  end

  # What the Router's activity says of requests: which sources it holds.
  defp request_view(%{"state" => "stopped"}), do: :idle

  defp request_view(%{"state" => state} = activity) when state in ["active", "error"] do
    if is_list(activity["_active_source_message_ids"]) do
      active = MapSet.new(active_sources(activity))
      if state == "error", do: {:error, active}, else: {:active, active}
    else
      :unknown
    end
  end

  defp request_view(_activity), do: :unknown

  defp subscribe_session(session_ref, subscribed_sessions) do
    if MapSet.member?(subscribed_sessions, session_ref) do
      {:ok, subscribed_sessions}
    else
      {agent_id, session_id} = session_ref

      case SessionActivity.subscribe(agent_id, session_id) do
        :ok -> {:ok, MapSet.put(subscribed_sessions, session_ref)}
        {:error, _reason} = error -> error
      end
    end
  end

  defp visible_router_status(%{"state" => "stopped"}, _target), do: ""

  defp visible_router_status(%{"state" => "error"} = activity, target) do
    if Enum.any?(active_sources(activity), &MapSet.member?(thread_sources(target), &1)),
      do: :error,
      else: ""
  end

  defp visible_router_status(%{"state" => "active", "status" => status} = activity, target)
       when is_binary(status) and status != "" do
    ours = thread_sources(target)
    active = active_sources(activity)

    cond do
      not Enum.any?(active, &MapSet.member?(ours, &1)) -> ""
      Enum.all?(active, &MapSet.member?(ours, &1)) -> SlackStatusText.phrase(activity)
      # The activation also works on another thread or chat. Its step may
      # belong to that other source, so show only generic work.
      true -> SlackStatusText.working()
    end
  end

  defp visible_router_status(_activity, _target), do: :unknown

  defp active_sources(activity) do
    activity["_active_source_message_ids"]
    |> List.wrap()
    |> Enum.map(&str/1)
    |> Enum.reject(&(&1 == ""))
  end

  defp thread_sources(target) do
    target["source_message_ids"]
    |> List.wrap()
    |> Enum.map(&str/1)
    |> MapSet.new()
    |> MapSet.put(str(target["last_source_message_id"]))
    |> MapSet.delete("")
  end

  defp write_targets(state, projections, force_targets, cleared_targets) do
    timestamp = now()

    {targets, retry_at} =
      Enum.map_reduce(projections, state.retry_at, fn
        {target, :skip}, retry_at ->
          {target, retry_at}

        {target, {desired, view}}, retry_at ->
          replied? = MapSet.member?(cleared_targets, target_key(target))

          target =
            if replied?,
              do: abandon_assertion(target, timestamp),
              else: target

          target = settle_requests(state.record, target, view, replied?, timestamp)
          # A request shown by `:eyes:` gets it before any status write.
          target = mark_requests(state.record, target, false)
          {target, desired} = settle_error(state.record, target, desired)
          desired = queued_status(target, desired, view)
          {target, desired} = apply_stale_bound(state.record, target, desired, timestamp)
          {target, rejected?} = reconcile_rejected_projection(target, desired)

          last = str(target["last_status"])
          force? = MapSet.member?(force_targets, target_key(target))

          # A status Slack will not show now (rejected, or every write waits
          # for a retry) leaves a request shown by status to `:eyes:`.
          blocked? =
            rejected? or
              (retry_at > timestamp and is_binary(desired) and desired != "" and desired != last)

          {target, retry_at} =
            cond do
              rejected? ->
                {target, retry_at}

              retry_at > timestamp ->
                {target, retry_at}

              desired == :unknown and last != "" and
                  (force? or
                     timestamp - int_or(target["last_status_at"], 0) >= refresh_ms()) ->
                write_target(state.record, target, "", timestamp)

              desired == :unknown ->
                {target, retry_at}

              desired == "" and last == "" ->
                {target, retry_at}

              not force? and desired == last and
                  timestamp - int_or(target["last_status_at"], 0) < refresh_ms() ->
                {target, retry_at}

              true ->
                write_target(state.record, target, desired, timestamp)
            end

          {status_failed?, target} = Map.pop(target, "status_failed", false)
          {mark_requests(state.record, target, blocked? or status_failed?), retry_at}
      end)

    %{state | record: Map.put(state.record, "targets", targets), retry_at: retry_at}
  end

  # Each request ends on its own (see the moduledoc); an ended request loses
  # its mark. A reply ends the requests the activation held. When it held
  # none of them, the Router answered before any read: every request queued
  # before the reply ends. A request queued while the Router answers another
  # one of the thread was never held, so that answer does not end it.
  defp settle_requests(record, target, view, replied?, timestamp) do
    requests = Enum.map(requests(target), &observe_request(&1, view, timestamp))

    reply =
      cond do
        not replied? -> :none
        Enum.any?(requests, &(&1["seen"] == true)) -> :held
        true -> :all
      end

    {kept, ended} =
      Enum.split_with(requests, &(not request_ended?(&1, view, reply, timestamp)))

    Enum.each(ended, &remove_mark(record, target, &1))
    Map.put(target, "requests", kept)
  end

  # Only a read that shows the request held renews it: a request that waits
  # behind other work, or one held by a failed session, still expires.
  defp observe_request(request, view, timestamp) do
    if held?(request, view) do
      request = Map.put(request, "seen", true)

      if match?({:error, _active}, view),
        do: request,
        else: Map.put(request, "live_at", timestamp)
    else
      request
    end
  end

  defp held?(request, {state, %MapSet{} = active}) when state in [:active, :error],
    do: MapSet.member?(active, request["source_message_id"])

  defp held?(_request, :working), do: true
  defp held?(_request, _view), do: false

  defp request_ended?(request, view, reply, timestamp) do
    seen? = request["seen"] == true

    cond do
      reply == :all -> true
      reply == :held and seen? -> true
      match?({:error, _active}, view) and seen? -> true
      match?({:active, _active}, view) and seen? and not held?(request, view) -> true
      view in [:idle, :quiet] and seen? -> true
      # An idle Router took a request it never showed held: a turn too short
      # to read. A Task thread's Worker may take longer to start, so a quiet
      # Task thread keeps waiting.
      view == :idle and timestamp - int_or(request["queued_at"], 0) >= unseen_ms() -> true
      true -> timestamp - int_or(request["live_at"], 0) >= request_live_ms()
    end
  end

  # A request waits behind the Router's work on other messages.
  defp queued_status(target, "", {:active, _active}) do
    if Enum.any?(requests(target), &(&1["seen"] != true)),
      do: SlackStatusText.queued(),
      else: ""
  end

  defp queued_status(_target, desired, _view), do: desired

  # A request that shows by `:eyes:` gets it once; a request that shows by
  # status gets it only when Slack did not show the status.
  defp mark_requests(record, target, status_failed?) do
    requests =
      Enum.map(requests(target), fn request ->
        if is_nil(request["eyes"]) and (request["mode"] == "eyes" or status_failed?) do
          Map.put(request, "eyes", add_mark(record, target, request))
        else
          request
        end
      end)

    Map.put(target, "requests", requests)
  end

  defp add_mark(record, target, request) do
    case react(record, target, request["message_ts"], :add) do
      {:ok, _response} -> "added"
      {:error, _error} -> "failed"
    end
  end

  defp remove_mark(record, target, %{"eyes" => "added"} = request) do
    _ = react(record, target, request["message_ts"], :remove)
    :ok
  end

  defp remove_mark(_record, _target, _request), do: :ok

  defp react(record, target, message_ts, action) do
    result =
      with_connect(record, target, fn connect ->
        Slack.react(connect, target["channel_id"], message_ts, @reaction, action)
      end)

    case result do
      {:ok, _response} ->
        result

      {:error, error} ->
        Logger.warning(
          "slack request mark #{action} failed connect=#{record["connect_id"]} channel=#{target["channel_id"]} thread=#{target["thread_ts"]}: #{error_message(error)}"
        )

        result
    end
  end

  defp requests(target), do: target["requests"] |> List.wrap() |> Enum.filter(&is_map/1)

  # The session failed while it held this thread's source. The thread loses
  # its status and the last source message gets one warning reaction.
  defp settle_error(record, target, :error) do
    source_message_id = str(target["last_source_message_id"])

    if source_message_id == str(target["warned_source_message_id"]) do
      {target, ""}
    else
      add_warning_reaction(record, target)
      {Map.put(target, "warned_source_message_id", source_message_id), ""}
    end
  end

  defp settle_error(_record, target, desired), do: {target, desired}

  # A status that has not changed for the stale bound is cleared and kept
  # cleared until the projected text changes or the thread gets a new message.
  defp apply_stale_bound(record, target, desired, timestamp)
       when is_binary(desired) and desired != "" do
    last = str(target["last_status"])
    since = int_or(target["status_since"], 0)

    cond do
      desired == str(target["stale_status"]) ->
        {target, ""}

      desired == last and since > 0 and timestamp - since >= stale_ms() ->
        Logger.info(
          "slack status stale, clearing connect=#{record["connect_id"]} channel=#{target["channel_id"]} thread=#{target["thread_ts"]}"
        )

        {Map.put(target, "stale_status", desired), ""}

      true ->
        {Map.delete(target, "stale_status"), desired}
    end
  end

  defp apply_stale_bound(_record, target, "", _timestamp),
    do: {Map.delete(target, "stale_status"), ""}

  defp apply_stale_bound(_record, target, desired, _timestamp), do: {target, desired}

  defp abandon_assertion(target, timestamp) do
    target
    |> Map.put("last_status", "")
    |> Map.put("last_status_at", timestamp)
  end

  defp write_target(record, target, status, timestamp) do
    case call_slack(record, target, status) do
      {:ok, _response} ->
        Logger.info(
          "slack status updated connect=#{record["connect_id"]} channel=#{target["channel_id"]} thread=#{target["thread_ts"]} status=#{inspect(status)}"
        )

        {target
         |> Map.put("status_since", status_since(target, status, timestamp))
         |> Map.put("last_status", status)
         |> Map.put("last_status_at", timestamp)
         |> Map.delete("rejected_projection"), 0}

      {:error, error} ->
        Logger.warning(
          "slack status update failed connect=#{record["connect_id"]} channel=#{target["channel_id"]} thread=#{target["thread_ts"]} operation=#{if(status == "", do: "clear", else: "set")} status_chars=#{String.length(status)} status_bytes=#{byte_size(status)} validation=#{inspect(if(is_map(error), do: Map.get(error, :validation, []), else: []))}: #{error_message(error)}"
        )

        target = Map.put(target, "status_failed", status != "")

        if permanent_status_rejection?(error) do
          # Slack rejected this exact projection target. Retrying the same
          # immutable arguments cannot converge and creates an unbounded loop.
          {Map.put(target, "rejected_projection", %{"status" => status}), 0}
        else
          # A transient failure retries the same projection after the delay.
          {target, timestamp + retry_delay(error)}
        end
    end
  end

  defp status_since(_target, "", _timestamp), do: 0

  defp status_since(target, status, timestamp) do
    since = int_or(target["status_since"], 0)
    if status == str(target["last_status"]) and since > 0, do: since, else: timestamp
  end

  defp call_slack(record, target, status) do
    with_connect(record, target, fn connect ->
      Slack.set_assistant_thread_status(
        connect["tenant_id"],
        connect,
        target["channel_id"],
        target["thread_ts"],
        status
      )
    end)
  end

  # Best effort and sent once per source message: a failure is logged and not
  # retried. Slack's `already_reacted` counts as success.
  defp add_warning_reaction(record, target) do
    result =
      with_connect(record, target, fn connect ->
        Slack.call(
          nil,
          connect["tenant_id"],
          connect,
          "slack.add_reaction",
          %{
            "channel" => target["channel_id"],
            "ts" => target["last_message_ts"],
            "name" => "warning"
          },
          request_options: @reaction_request_options
        )
      end)

    case result do
      {:ok, _response} ->
        :ok

      {:error, error} ->
        Logger.warning(
          "slack status warning reaction failed connect=#{record["connect_id"]} channel=#{target["channel_id"]} thread=#{target["thread_ts"]}: #{error_message(error)}"
        )
    end
  end

  defp with_connect(record, target, fun) do
    with true <- local_owner?(record),
         {:ok, connect} <-
           ProviderConnects.get_active_connect_by_id(
             record["group_id"],
             record["connect_id"],
             "slack"
           ),
         :ok <-
           SalixIM.OperatorAudience.authorize_delivery(
             record["group_id"],
             connect,
             "slack",
             target
           ) do
      fun.(connect)
    else
      false -> {:error, "status writer lost ownership"}
      {:error, reason} -> {:error, reason}
    end
  end

  defp clear_evicted(_record, []), do: :ok

  defp clear_evicted(record, targets) do
    Enum.each(targets, fn target ->
      Enum.each(requests(target), &remove_mark(record, target, &1))

      if str(target["last_status"]) != "" do
        case call_slack(record, target, "") do
          {:ok, _response} ->
            :ok

          {:error, error} ->
            Logger.warning("slack evicted status clear failed: #{error_message(error)}")
        end
      end
    end)
  end

  defp sync_subscriptions(state, desired) do
    desired = MapSet.new(desired)
    removed = MapSet.difference(state.subscribed_sessions, desired)

    Enum.each(removed, fn {agent_id, session_id} ->
      SessionActivity.unsubscribe(agent_id, session_id)
    end)

    %{state | subscribed_sessions: MapSet.intersection(state.subscribed_sessions, desired)}
  end

  defp schedule_tick(state) do
    case next_tick_delay(state) do
      nil ->
        cancel_tick(state)

      delay ->
        token = SystemsRuntime.Proc.make_ref()
        state = cancel_tick(state)

        %{
          state
          | tick_ref:
              {SystemsClock.send_after(SystemsRuntime.Proc.self(), {:tick, token}, delay), token}
        }
    end
  end

  defp next_tick_delay(state) do
    timestamp = now()

    deadlines =
      state.record
      |> window_targets()
      |> Enum.flat_map(&target_deadlines(&1, timestamp))

    cond do
      state.retry_at > timestamp ->
        max(state.retry_at - timestamp, 1)

      deadlines == [] ->
        nil

      true ->
        deadlines
        |> Enum.min()
        |> then(&max(&1 - timestamp, 1))
    end
  end

  defp target_deadlines(target, timestamp) do
    refresh =
      if refreshable_assertion?(target),
        do: [int_or(target["last_status_at"], 0) + refresh_ms()],
        else: []

    refresh ++ Enum.map(requests(target), &request_deadline(&1, timestamp))
  end

  # An unseen request is checked once the Router could have left it unread;
  # every request is checked when it would expire.
  defp request_deadline(request, timestamp) do
    unseen_at = int_or(request["queued_at"], 0) + unseen_ms()

    if request["seen"] != true and unseen_at > timestamp,
      do: unseen_at,
      else: int_or(request["live_at"], 0) + request_live_ms()
  end

  defp cancel_tick(%{tick_ref: nil} = state), do: state

  defp cancel_tick(state) do
    {timer_ref, _token} = state.tick_ref
    SystemsClock.cancel_timer(timer_ref)
    %{state | tick_ref: nil}
  end

  defp router_activation(connect, message, router_agent_id, session_id) do
    %{
      "tenant_id" => str(connect["tenant_id"]),
      "group_id" => str(connect["group_id"]),
      "connect_id" => str(connect["connect_id"]),
      "agent_id" => str(router_agent_id),
      "session_id" => str(session_id),
      "target" =>
        target_from_message(message)
        |> Map.merge(%{
          "source_kind" => @router_source,
          "source_agent_id" => str(router_agent_id),
          "source_session_id" => str(session_id)
        })
    }
  end

  defp conversation_activation(
         connect,
         message,
         owner_agent_id,
         conversation_id
       ) do
    group_id = str(connect["group_id"])

    %{
      "tenant_id" => str(connect["tenant_id"]),
      "group_id" => group_id,
      "connect_id" => str(connect["connect_id"]),
      "agent_id" => str(owner_agent_id),
      "session_id" => "",
      "target" =>
        target_from_message(message)
        |> Map.merge(%{
          "source_kind" => @conversation_source,
          "conversation_id" => str(conversation_id),
          "excluded_agent_id" => group_router_agent_id(group_id)
        })
    }
  end

  defp target_from_message(message) do
    %{
      "channel_id" => message_value(message, :channel_id, "channel_id"),
      "thread_ts" => message_value(message, :thread_ts, "thread_ts"),
      "last_message_ts" => message_value(message, :message_ts, "message_ts"),
      "last_source_message_id" => message_value(message, :source_message_id, "source_message_id")
    }
    |> put_assignment(message)
  end

  # What ingress knows of the message (see the moduledoc). Absent from an
  # older ingress, which leaves the message tracked as before.
  defp put_assignment(target, message) do
    case message_value(message, :assignment, "assignment") do
      "" ->
        target

      assignment ->
        target
        |> Map.put("assignment", assignment)
        |> Map.put("one_on_one", message_field(message, :one_on_one, "one_on_one") == true)
        |> Map.put(
          "mentions_others",
          message_field(message, :mentions_others, "mentions_others") == true
        )
    end
  end

  defp message_field(message, atom_key, string_key) when is_map(message),
    do: Map.get(message, atom_key, Map.get(message, string_key))

  defp message_field(_message, _atom_key, _string_key), do: nil

  defp group_router_agent_id(group_id) do
    case GroupDirectory.get_group(group_id) do
      {:ok, group} -> str(group["router_agent_id"])
      {:error, _reason} -> ""
    end
  end

  defp message_value(message, atom_key, string_key) when is_map(message),
    do: str(Map.get(message, atom_key) || Map.get(message, string_key))

  defp message_value(_message, _atom_key, _string_key), do: ""

  defp valid_activation?(attrs) do
    target = attrs["target"] || %{}

    Enum.all?(~w(tenant_id group_id connect_id agent_id), &(str(attrs[&1]) != "")) and
      Enum.all?(~w(channel_id thread_ts last_message_ts), &(str(target[&1]) != "")) and
      case source_kind(target) do
        @conversation_source -> str(target["conversation_id"]) != ""
        @router_source -> str(target["source_session_id"] || attrs["session_id"]) != ""
      end
  end

  defp stale_inbound?(record, incoming) do
    case Enum.find(window_targets(record), &(target_key(&1) == target_key(incoming))) do
      nil ->
        false

      current ->
        source_id = str(incoming["last_source_message_id"])

        (source_id != "" and source_id == str(current["last_source_message_id"])) or
          str(incoming["last_message_ts"]) <= str(current["last_message_ts"])
    end
  end

  defp upsert_target(targets, incoming) do
    key = target_key(incoming)

    target =
      case Enum.find(targets, &(target_key(&1) == key)) do
        nil ->
          normalize_target(incoming)

        current ->
          sources =
            List.wrap(current["source_message_ids"]) ++ [incoming["last_source_message_id"]]

          current
          |> Map.merge(incoming)
          |> Map.put("source_message_ids", sources)
          |> Map.put("requests", requests(current) ++ requests(incoming))
          |> Map.delete("stale_status")
          |> restart_status_since(incoming["last_inbound_at"])
          |> normalize_target()
      end

    [target | Enum.reject(targets, &(target_key(&1) == key))]
    |> Enum.sort_by(&{str(&1["last_message_ts"]), int_or(&1["last_inbound_at"], 0)}, :desc)
    |> Enum.split(@max_targets)
  end

  # A thread keeps its newest requests; an older one beyond the bound ends
  # and loses its mark (returned as a thread with no status to clear).
  defp bound_requests(targets, key) do
    Enum.map_reduce(targets, [], fn target, dropped ->
      requests = requests(target)
      overflow = length(requests) - @max_requests

      if target_key(target) == key and overflow > 0 do
        {Map.put(target, "requests", Enum.drop(requests, overflow)),
         [
           target
           |> Map.put("requests", Enum.take(requests, overflow))
           |> Map.put("last_status", "")
           | dropped
         ]}
      else
        {target, dropped}
      end
    end)
  end

  # A new message in the thread restarts the stale bound of a shown status.
  defp restart_status_since(target, timestamp) do
    if str(target["last_status"]) != "",
      do: Map.put(target, "status_since", int_or(timestamp, 0)),
      else: target
  end

  defp target_key(target), do: {str(target["channel_id"]), str(target["thread_ts"])}
  defp valid_key?({channel_id, thread_ts}), do: channel_id != "" and thread_ts != ""

  defp target_selected?(_target, :all), do: true

  defp target_selected?(target, %MapSet{} = selected),
    do: MapSet.member?(selected, target_key(target))

  defp target_keys_for_session(record, session_ref) do
    record
    |> window_targets()
    |> Enum.filter(&MapSet.member?(target_source_sessions(&1), session_ref))
    |> MapSet.new(&target_key/1)
  end

  defp put_source_sessions(target, :preserve), do: target

  defp put_source_sessions(target, session_refs) do
    Map.put(
      target,
      "source_sessions",
      session_refs
      |> MapSet.new()
      |> Enum.sort()
      |> Enum.map(fn {agent_id, session_id} ->
        %{"agent_id" => agent_id, "session_id" => session_id}
      end)
    )
  end

  defp target_source_sessions(target) do
    target["source_sessions"]
    |> List.wrap()
    |> Enum.map(fn
      %{"agent_id" => agent_id, "session_id" => session_id} ->
        {str(agent_id), str(session_id)}

      _other ->
        {"", ""}
    end)
    |> MapSet.new()
    |> MapSet.delete({"", ""})
  end

  defp record_source_sessions(record) do
    record
    |> window_targets()
    |> Enum.reduce(MapSet.new(), &MapSet.union(target_source_sessions(&1), &2))
  end

  defp session_refs(refs) do
    refs
    |> Enum.filter(fn {agent_id, session_id} -> agent_id != "" and session_id != "" end)
    |> MapSet.new()
  end

  defp target_present?(record, key),
    do: Enum.any?(window_targets(record), &(target_key(&1) == key))

  defp active_target_keys(record) do
    record
    |> window_targets()
    |> Enum.filter(&(refreshable_assertion?(&1) or requests(&1) != []))
    |> MapSet.new(&target_key/1)
  end

  defp tick_target_keys(%{retry_at: retry_at, record: record}) when retry_at > 0,
    do: target_keys(record)

  defp tick_target_keys(%{record: record}), do: active_target_keys(record)

  defp target_keys(record), do: record |> window_targets() |> MapSet.new(&target_key/1)
  defp window_targets(record), do: record["targets"] |> List.wrap() |> Enum.filter(&is_map/1)

  defp source_kind(target) do
    if str(target["source_kind"]) == @conversation_source or
         str(target["conversation_id"]) != "",
       do: @conversation_source,
       else: @router_source
  end

  defp normalize_target(target) do
    last_status = str(target["last_status"])
    last_status_at = int_or(target["last_status_at"], 0)

    target
    |> Map.take(@target_fields)
    |> Map.merge(%{
      "channel_id" => str(target["channel_id"]),
      "thread_ts" => str(target["thread_ts"]),
      "last_message_ts" => str(target["last_message_ts"]),
      "last_source_message_id" => str(target["last_source_message_id"]),
      "last_inbound_at" => int_or(target["last_inbound_at"], 0),
      "source_kind" => source_kind(target),
      "source_sessions" =>
        target_source_sessions(target)
        |> Enum.sort()
        |> Enum.map(fn {agent_id, session_id} ->
          %{"agent_id" => agent_id, "session_id" => session_id}
        end),
      "last_status" => last_status,
      "last_status_at" => last_status_at,
      "status_since" => if(last_status == "", do: 0, else: int_or(target["status_since"], 0)),
      "source_message_ids" => normalize_source_ids(target),
      "requests" => normalize_requests(target)
    })
    |> normalize_optional_text("stale_status")
    |> normalize_optional_text("warned_source_message_id")
    |> normalize_rejected_projection(target["rejected_projection"])
  end

  defp normalize_requests(target) do
    target
    |> requests()
    |> Enum.map(fn request ->
      %{
        "source_message_id" => str(request["source_message_id"]),
        "message_ts" => str(request["message_ts"]),
        "mode" => if(request["mode"] == "status", do: "status", else: "eyes"),
        "queued_at" => int_or(request["queued_at"], 0),
        "live_at" => int_or(request["live_at"], 0),
        "seen" => request["seen"] == true
      }
      |> then(fn normalized ->
        if request["eyes"] in ["added", "failed"],
          do: Map.put(normalized, "eyes", request["eyes"]),
          else: normalized
      end)
    end)
    |> Enum.reject(&(&1["source_message_id"] == "" or &1["message_ts"] == ""))
    |> Enum.uniq_by(& &1["source_message_id"])
  end

  defp normalize_source_ids(target) do
    (List.wrap(target["source_message_ids"]) ++ [target["last_source_message_id"]])
    |> Enum.map(&str/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.reverse()
    |> Enum.uniq()
    |> Enum.take(@max_thread_sources)
    |> Enum.reverse()
  end

  defp normalize_optional_text(target, key) do
    case str(target[key]) do
      "" -> Map.delete(target, key)
      value -> Map.put(target, key, value)
    end
  end

  defp reconcile_rejected_projection(target, desired) when is_binary(desired) do
    case target["rejected_projection"] do
      %{"status" => ^desired} -> {target, true}
      %{"status" => _previous} -> {Map.delete(target, "rejected_projection"), false}
      _none -> {target, false}
    end
  end

  defp reconcile_rejected_projection(target, _desired), do: {target, false}

  defp refreshable_assertion?(target) do
    str(target["last_status"]) != "" and not is_map(target["rejected_projection"])
  end

  defp normalize_rejected_projection(target, %{"status" => status}) when is_binary(status),
    do: Map.put(target, "rejected_projection", %{"status" => status})

  defp normalize_rejected_projection(target, _invalid),
    do: Map.delete(target, "rejected_projection")

  defp normalize_record(record, connect_id) do
    targets =
      record
      |> window_targets()
      |> Enum.map(&normalize_target/1)
      |> Enum.filter(&valid_key?(target_key(&1)))
      |> Enum.sort_by(&{str(&1["last_message_ts"]), int_or(&1["last_inbound_at"], 0)}, :desc)
      |> Enum.uniq_by(&target_key/1)
      |> Enum.take(@max_targets)

    record
    |> Map.take(@record_fields)
    |> Map.merge(%{
      "record_type" => "slack_router_status_window",
      "tenant_id" => str(record["tenant_id"]),
      "group_id" => str(record["group_id"]),
      "connect_id" => str(record["connect_id"] || connect_id),
      "agent_id" => str(record["agent_id"]),
      "session_id" => str(record["session_id"]),
      "last_inbound_at" => int_or(record["last_inbound_at"], 0),
      "targets" => targets,
      "created_at" => int_or(record["created_at"], now()),
      "updated_at" => int_or(record["updated_at"], now())
    })
  end

  defp load_window(connect_id) do
    case CasRecord.get(window_key(connect_id)) do
      {:ok, record} -> {:ok, normalize_record(record, connect_id), true}
      {:error, :not_found} -> {:ok, new_record(connect_id), false}
      {:error, reason} -> {:error, reason}
    end
  end

  defp sync_window(state) do
    case CasRecord.get(window_key(state.connect_id)) do
      {:ok, record} ->
        %{state | record: normalize_record(record, state.connect_id), persisted?: true}

      {:error, _reason} ->
        state
    end
  end

  defp persist(state, record) do
    record = record |> normalize_record(state.connect_id) |> Map.put("updated_at", now())

    case CasRecord.update(window_key(state.connect_id), fn _current -> record end) do
      {:ok, saved} ->
        {:ok, %{state | record: saved, persisted?: true}}

      {:error, reason} ->
        {:error, %{state | record: record}, reason}
    end
  end

  defp local_owner?(record) do
    owner_agent_id = str(record["agent_id"])
    owner_agent_id != "" and SlackRouterStatusPlacement.local_owner?(owner_agent_id)
  end

  defp forward_activation(state, attrs) do
    case SlackRouterStatusPlacement.ensure_started(attrs["agent_id"], state.connect_id) do
      {:ok, pid} -> SystemsRuntime.Server.cast(pid, {:activate, attrs})
      {:error, reason} -> Logger.warning("slack status owner unavailable: #{inspect(reason)}")
    end
  end

  defp forward_provider_reply(state, {channel_id, thread_ts}) do
    case SlackRouterStatusPlacement.ensure_started(state.record["agent_id"], state.connect_id) do
      {:ok, pid} -> provider_reply_sent(pid, channel_id, thread_ts)
      {:error, reason} -> Logger.warning("slack status owner unavailable: #{inspect(reason)}")
    end
  end

  defp handoff(state) do
    owner_agent_id = str(state.record["agent_id"])

    if owner_agent_id != "" do
      case SlackRouterStatusPlacement.ensure_started(owner_agent_id, state.connect_id) do
        {:ok, _pid} -> :ok
        {:error, reason} -> Logger.warning("slack status handoff failed: #{inspect(reason)}")
      end
    end
  end

  defp retry_delay(%{retry_after_ms: value}) when is_integer(value) and value > 0, do: value
  defp retry_delay(%{"retry_after_ms" => value}) when is_integer(value) and value > 0, do: value
  defp retry_delay(_error), do: @default_retry_ms

  defp permanent_status_rejection?(%{code: "invalid_arguments"}), do: true
  defp permanent_status_rejection?(%{"code" => "invalid_arguments"}), do: true
  defp permanent_status_rejection?(:external_chat), do: true
  defp permanent_status_rejection?(:audience_unknown), do: true
  defp permanent_status_rejection?(_error), do: false

  defp error_message(%{message: message}), do: str(message)
  defp error_message(%{"message" => message}), do: str(message)
  defp error_message(error), do: inspect(error)

  defp new_record(connect_id) do
    normalize_record(%{"connect_id" => connect_id, "targets" => []}, connect_id)
  end

  defp window_key(connect_id), do: Keys.ctl_im_slack_router_status_window(connect_id)

  defp via(connect_id),
    do: {:via, SystemsRuntime.Registry, {SalixIM.SlackRouterStatusRegistry, key(connect_id)}}

  defp refresh_ms, do: config_ms(:slack_router_status_refresh_ms, @default_refresh_ms)
  defp stale_ms, do: config_ms(:slack_router_status_stale_ms, @default_stale_ms)
  defp unseen_ms, do: config_ms(:slack_router_status_unseen_ms, @default_unseen_ms)

  defp request_live_ms,
    do: config_ms(:slack_router_status_request_live_ms, @default_request_live_ms)

  defp config_ms(key, default) do
    case SystemsRuntime.get_env(:salix_im, key, default) do
      value when is_integer(value) and value > 0 -> value
      _other -> default
    end
  end

  defp now, do: SystemsClock.system_time(:millisecond)
end
