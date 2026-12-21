defmodule CommaWeb.ProactiveTrEndpoints do
  @moduledoc "Desktop T/R checks availability before validation and never caches draft responses."
  require SystemsRuntime.Proc
  import CommaWeb.ProactiveRequest
  alias Comma.Proactivity.Availability
  alias CommaWeb.ProactiveTr

  @breakpoints ~w(window_switch tab_switch copy_then_switch idle_pause selection_pause)
  @local_writing_anchor_types ~w(desktop_note notion drive)
  @intent_hints ~w(prd comparison summary reply_draft prototype)
  @runtimes ~w(claude codex cursor dsh agy)
  @anchor ~w(anchor_type anchor_key device_id auth_epoch client_ts)
  @stream_chunk_bytes 256
  @events_keepalive_ms 25_000
  @events_default_wait_ms 55_000
  @events_max_wait_ms 55_000

  @trigger_fields ["breakpoint_kind" | @anchor]
  @context_fields ~w(companion_anchors local_docs local_writing on_demand_draft)
  def trigger(conn, user, session) do
    gate = Availability.check_lane_tr(user)

    run(conn, gate, @trigger_fields, @context_fields, fn req ->
      with :ok <- anchor_fields(req),
           :ok <- valid(context?(req)),
           :ok <- valid(req["breakpoint_kind"] in @breakpoints),
           do: ProactiveTr.trigger(user, session, req, client_opts(conn))
    end)
  end

  def slack_channel(conn, user, session) do
    run(no_store(conn), Availability.check(user), ~w(team channel), [], fn req ->
      alias CommaWeb.RecommendationMemberRead
      id = req["workspace_id"]
      channel = req["channel"]

      with :ok <-
             valid(
               text?(req["team"], 32) and Regex.match?(~r/\AT[A-Z0-9]{6,31}\z/, req["team"]) and
                 text?(channel, 32) and
                 Regex.match?(~r/\AC[A-Z0-9]{6,31}\z/, channel)
             ),
           {:ok, ws} <- Comma.Workspaces.authorize(user, session, id) do
        RecommendationMemberRead.within(RecommendationMemberRead.deadline(2_000), fn ->
          c = %{workspace: ws, workspace_id: id, owner_id: user["id"]}

          with {:ok, scope} <- ProactiveTr.Drafts.scope_for(c, ProactiveTr.ports(c), "slack") do
            CommaWeb.ProactiveAnchorRead.Provider.slack_channel(scope, req["team"], channel)
          end
        end)
      end
    end)
  end

  def claim(conn, user, session) do
    run(conn, Availability.check_lane_tr(user), @anchor, [], fn req ->
      with :ok <- anchor_fields(req), do: ProactiveTr.claim(user, session, req, client_opts(conn))
    end)
  end

  def list_drafts(conn, user, session) do
    run(no_store(conn), Availability.check_lane_tr(user), [], [], fn req ->
      ProactiveTr.list_drafts(user, session, req["workspace_id"], client_opts(conn))
    end)
  end

  def preview(conn, user, session, id) do
    gate = Availability.check_lane_tr(user)

    run(no_store(conn), gate, [], ~w(expected_draft_rev lease_only), fn req ->
      with :ok <- valid(text?(id, 256)),
           {:ok, expected} <- revision(req["expected_draft_rev"]),
           {:ok, lease?} <- lease_only(req["lease_only"], expected) do
        opts = Keyword.put(client_opts(conn), :lease_only, lease?)
        ProactiveTr.preview(user, session, id, req["workspace_id"], expected, opts)
      end
    end)
  end

  def stream_draft(conn, user, session, id) do
    conn = no_store(conn)
    req = conn.query_params

    result =
      with :ok <- Availability.check_lane_tr(user),
           :ok <-
             valid(
               closed?(req, ["workspace_id"], ~w(expected_draft_rev)) and
                 text?(req["workspace_id"], 128) and text?(id, 256)
             ),
           {:ok, expected} <- revision(req["expected_draft_rev"]) do
        ProactiveTr.Drafts.prepare_stream(
          user,
          session,
          id,
          req["workspace_id"],
          expected,
          client_opts(conn)
        )
      end

    case result do
      {:ok, :ready, payload} ->
        SalixWeb.EventStream.open(conn, CommaWeb.EventStreams, fn conn ->
          stream_markdown_payload(conn, payload)
        end)

      {:ok, :expired} ->
        SalixWeb.EventStream.open(conn, CommaWeb.EventStreams, fn conn ->
          emit_stream_error(conn, :draft_expired)
        end)

      {:ok, :on_demand, intent_ctx} ->
        SalixWeb.EventStream.open(conn, CommaWeb.EventStreams, fn conn ->
          case Plug.Conn.chunk(conn, sse_frame("status", %{stage: "generating"})) do
            {:ok, conn} ->
              case ProactiveTr.Drafts.materialize_intent(intent_ctx) do
                {:ok, payload} -> stream_markdown_payload(conn, payload)
                {:error, reason} -> emit_stream_error(conn, reason)
              end

            {:error, _} ->
              conn
          end
        end)

      error ->
        respond(conn, error)
    end
  end

  def steer_draft(conn, user, session, id) do
    conn = no_store(conn)
    req = conn.body_params

    result =
      with :ok <- Availability.check_lane_tr(user),
           :ok <-
             valid(
               closed?(req, ~w(workspace_id draft_rev instruction), ~w(stream)) and
                 text?(req["workspace_id"], 128) and
                 text?(id, 256) and
                 positive?(req["draft_rev"]) and
                 nul_free?(req["instruction"], 500) and
                 String.trim(req["instruction"]) != "" and
                 (is_nil(req["stream"]) or is_boolean(req["stream"]))
             ) do
        ProactiveTr.steer(user, session, id, req, client_opts(conn))
      end

    case {req["stream"] == true, result} do
      {true, {:ok, payload}} ->
        SalixWeb.EventStream.open(conn, CommaWeb.EventStreams, fn conn ->
          stream_markdown_payload(conn, payload)
        end)

      {_, other} ->
        respond(conn, other)
    end
  end

  def events(conn, user, session) do
    conn = no_store(conn)
    req = conn.query_params

    with :ok <- Availability.check_lane_tr(user),
         :ok <-
           valid(
             closed?(req, ["workspace_id"], ~w(max_wait_ms)) and
               text?(req["workspace_id"], 128)
           ),
         {:ok, max_wait} <- optional_wait_ms(req["max_wait_ms"]),
         {:ok, c} <- ProactiveTr.load(user, session, req["workspace_id"]),
         true <- ProactiveTr.eligible?(c) || {:error, :not_eligible},
         true <- SystemsRuntime.Proc.whereis(SalixWeb.PubSub) != nil || {:error, :unavailable} do
      topic = ProactiveTr.events_topic(user["id"], req["workspace_id"])
      :ok = Phoenix.PubSub.subscribe(SalixWeb.PubSub, topic)

      try do
        SalixWeb.EventStream.open(conn, CommaWeb.EventStreams, fn conn ->
          case Plug.Conn.chunk(conn, sse_frame("connected", %{ok: true})) do
            {:ok, conn} ->
              keepalive_ref =
                SystemsClock.send_after(
                  SystemsRuntime.Proc.self(),
                  :proactive_events_keepalive,
                  @events_keepalive_ms
                )

              timeout_ref =
                SystemsClock.send_after(
                  SystemsRuntime.Proc.self(),
                  :proactive_events_timeout,
                  max_wait
                )

              try do
                events_loop(conn, user["id"], keepalive_ref)
              after
                SystemsClock.cancel_timer(timeout_ref)
                drain_event_timers()
              end

            {:error, _} ->
              conn
          end
        end)
      after
        Phoenix.PubSub.unsubscribe(SalixWeb.PubSub, topic)
      end
    else
      error -> respond(conn, error)
    end
  end

  def mute_scope(conn, user, session) do
    run(no_store(conn), Availability.check_lane_tr(user), ~w(scope_key mode), ~w(label), fn req ->
      with :ok <-
             valid(
               text?(req["scope_key"], 180) and
                 req["mode"] in ~w(muted brief_only clear) and
                 (is_nil(req["label"]) or nul_free?(req["label"], 160))
             ) do
        ProactiveTr.mute_scope(user, session, req)
      end
    end)
  end

  def discard(conn, user, session, id) do
    run(conn, Availability.check(user), ["draft_rev"], [], fn req ->
      with :ok <- valid(text?(id, 256) and positive?(req["draft_rev"])),
           do: ProactiveTr.discard(user, session, id, req)
    end)
  end

  def undo_discard(conn, user, session, id) do
    run(conn, Availability.check(user), ["row_generation"], [], fn req ->
      with :ok <- valid(text?(id, 256) and positive?(req["row_generation"])),
           do: ProactiveTr.undo_discard(user, session, id, req)
    end)
  end

  def apply(conn, user, session, key) do
    optional = ~w(draft_id draft_rev burn_after_save target)

    run(conn, Availability.check(user), ~w(lane intent_epoch mode), optional, fn req ->
      with :ok <- valid(text?(key, 600) and text?(req["intent_epoch"], 128)),
           :ok <- apply_shape(req),
           do: ProactiveTr.apply(user, session, key, req, client_opts(conn))
    end)
  end

  def dismiss(conn, user, session, key) do
    run(conn, Availability.check(user), ["intent_epoch"], ["draft_id"], fn req ->
      with :ok <- valid(text?(key, 600) and text?(req["intent_epoch"], 128)),
           :ok <- valid(is_nil(req["draft_id"]) or text?(req["draft_id"], 256)),
           do: ProactiveTr.dismiss(user, session, key, req)
    end)
  end

  defp no_store(conn), do: Plug.Conn.put_resp_header(conn, "cache-control", "no-store")

  defp run(conn, gate, required, optional, handle) do
    req = if conn.method == "GET", do: conn.query_params, else: conn.body_params

    result =
      with :ok <- gate,
           :ok <-
             valid(
               closed?(req, ["workspace_id" | required], optional) and
                 text?(req["workspace_id"], 128)
             ),
           do: handle.(req)

    respond(conn, result)
  end

  defp context?(req) do
    anchors = Map.get(req, "companion_anchors", [])
    docs = Map.get(req, "local_docs", [])

    is_list(anchors) and length(anchors) <= 3 and Enum.all?(anchors, &companion?/1) and
      is_list(docs) and length(docs) <= 2 and Enum.all?(docs, &doc?/1) and
      byte_size(Jason.encode!(docs)) <= 8192 and
      (is_nil(req["on_demand_draft"]) or is_boolean(req["on_demand_draft"])) and
      local_writing?(req)
  end

  defp local_writing?(%{"anchor_type" => type, "local_writing" => %{} = w})
       when type in @local_writing_anchor_types do
    line? =
      &(nul_free?(&1, &2) and not String.contains?(&1, ["\n", "\r"]) and String.trim(&1) != "")

    text = w["text"]

    closed?(w, ~w(app_name text), ~w(title selection_mode intent_hint page_origin)) and
      line?.(w["app_name"], 80) and
      (w["title"] in [nil, ""] or line?.(w["title"], 160)) and
      (is_nil(w["selection_mode"]) or is_boolean(w["selection_mode"])) and
      (is_nil(w["intent_hint"]) or w["intent_hint"] in @intent_hints) and
      (w["page_origin"] in [nil, ""] or
         (nul_free?(w["page_origin"], 512) and
            not String.contains?(w["page_origin"], ["\n", "\r"]))) and
      is_binary(text) and byte_size(text) in 12..2_000 and String.valid?(text) and
      not String.contains?(text, <<0>>) and String.trim(text) != ""
  end

  defp local_writing?(%{"local_writing" => _}), do: false
  defp local_writing?(_), do: true

  defp companion?(%{"anchor_type" => type, "anchor_key" => key} = item)
       when map_size(item) == 2 do
    text?(key, if(type == "outlook", do: 264, else: 256)) and not String.ends_with?(key, "\n") and
      not SalixStore.ProactiveKernel.document_anchor?(type) and
      match?({:ok, _}, SalixStore.ProactiveKernel.anchor_from_key(type, key))
  end

  defp companion?(_), do: false

  defp doc?(%{"name" => name, "excerpt" => excerpt} = doc) when map_size(doc) == 2 do
    nul_free?(name, 128) and nul_free?(excerpt, 4096)
  end

  defp doc?(_), do: false

  defp anchor_fields(req) do
    t = req["anchor_type"]
    k = req["anchor_key"]

    ok? =
      if t == "desktop_note",
        do: match?({:ok, _}, Comma.ProactiveRootIdentity.anchor(t, k)),
        else:
          t in SalixStore.ProactiveKernel.anchor_types() and
            text?(k, if(t == "outlook", do: 264, else: 256))

    valid(
      ok? and text?(req["device_id"], 256) and epoch?(req["auth_epoch"]) and
        is_integer(req["client_ts"]) and req["client_ts"] >= 0
    )
  end

  defp apply_shape(req) do
    draft? = text?(req["draft_id"], 256) and positive?(req["draft_rev"])
    burn = req["burn_after_save"]
    target = req["target"]

    case {req["mode"], req["lane"]} do
      {"task", "R"} ->
        valid(draft? and target?(target) and is_nil(burn))

      {"task", "T"} ->
        valid(
          is_nil(req["draft_id"]) and is_nil(req["draft_rev"]) and target?(target) and
            is_nil(burn)
        )

      {"save_local_ack", "R"} ->
        valid(draft? and is_nil(target) and (is_nil(burn) or is_boolean(burn)))

      _ ->
        {:error, :invalid}
    end
  end

  defp target?(nil), do: true
  defp target?(%{"kind" => "sandbox"} = target), do: map_size(target) == 1

  # `REQ-GOV-05`: a local station launch names the device, the runtime, the
  # exact directory and the one-time confirmation, or it is refused.
  defp target?(%{"kind" => "station"} = target) do
    closed?(target, ~w(kind device_id runtime target_dir action_generation)) and
      text?(target["device_id"], 256) and target["runtime"] in @runtimes and
      nul_free?(target["target_dir"], 4096) and
      text?(target["action_generation"], 256)
  end

  defp target?(_target), do: false

  # A preview or stream request may pass `expected_draft_rev=0` for an on-demand intent.
  # Lease-only renewals (`lease_only=1`) still require a materialized revision (`> 0`).
  defp revision(nil), do: {:ok, nil}

  defp revision(value) when is_binary(value) do
    case Integer.parse(value) do
      {rev, ""} when rev >= 0 -> {:ok, rev}
      _ -> {:error, :invalid}
    end
  end

  defp revision(_value), do: {:error, :invalid}

  defp lease_only(v, expected) do
    cond do
      v in [nil, "0", "false"] -> {:ok, false}
      v in ["1", "true"] and is_integer(expected) and expected > 0 -> {:ok, true}
      true -> {:error, :invalid}
    end
  end

  defp valid(true), do: :ok
  defp valid(_), do: {:error, :invalid}

  defp positive?(value), do: is_integer(value) and value > 0

  defp epoch?(value) when is_integer(value), do: value >= 0
  defp epoch?(value), do: text?(value, 128)

  defp optional_wait_ms(nil), do: {:ok, @events_default_wait_ms}

  defp optional_wait_ms(value) when is_binary(value) do
    case Integer.parse(value) do
      {ms, ""} when ms in 1..@events_max_wait_ms -> {:ok, ms}
      _ -> {:error, :invalid}
    end
  end

  defp optional_wait_ms(_), do: {:error, :invalid}

  defp drain_event_timers do
    SystemsRuntime.Proc.receive do
      :proactive_events_keepalive -> drain_event_timers()
      :proactive_events_timeout -> drain_event_timers()
    after
      0 -> :ok
    end
  end

  defp stream_markdown_payload(conn, payload) do
    markdown = Map.get(payload, :body_markdown) || ""

    chunks_result =
      Enum.reduce_while(chunk_utf8(markdown, @stream_chunk_bytes), {:ok, conn}, fn piece,
                                                                                   {:ok, c} ->
        case Plug.Conn.chunk(c, sse_frame("chunk", %{delta: piece})) do
          {:ok, c} -> {:cont, {:ok, c}}
          {:error, _} -> {:halt, {:error, c}}
        end
      end)

    case chunks_result do
      {:ok, conn} ->
        case Plug.Conn.chunk(conn, sse_frame("done", payload)) do
          {:ok, conn} -> conn
          {:error, _} -> conn
        end

      {:error, conn} ->
        conn
    end
  end

  defp chunk_utf8("", _max_bytes), do: []

  defp chunk_utf8(text, max_bytes) when is_binary(text) and max_bytes > 0 do
    text
    |> String.graphemes()
    |> Enum.reduce({[], "", 0}, fn g, {acc, cur, size} ->
      gs = byte_size(g)

      if size > 0 and size + gs > max_bytes do
        {[cur | acc], g, gs}
      else
        {acc, cur <> g, size + gs}
      end
    end)
    |> then(fn {acc, cur, _size} ->
      if cur == "", do: Enum.reverse(acc), else: Enum.reverse([cur | acc])
    end)
  end

  defp emit_stream_error(conn, reason) do
    code = if is_atom(reason), do: Atom.to_string(reason), else: "draft_failed"

    payload =
      if CommaWeb.ProactiveRequest.non_retryable?(reason),
        do: %{error: code, retryable: false},
        else: %{error: code}

    case Plug.Conn.chunk(conn, sse_frame("error", payload)) do
      {:ok, conn} -> conn
      {:error, _} -> conn
    end
  end

  defp sse_frame(event, data), do: "event: #{event}\ndata: #{Jason.encode!(data)}\n\n"

  defp events_loop(conn, owner_id, keepalive_ref) do
    SystemsRuntime.Proc.receive do
      {SalixWeb.EventStream, :draining} ->
        SystemsClock.cancel_timer(keepalive_ref)
        conn

      {:EXIT, _parent, :shutdown} = exit_message ->
        SystemsClock.cancel_timer(keepalive_ref)
        SalixWeb.EventStream.forward_shutdown(conn, exit_message)

      :proactive_events_timeout ->
        SystemsClock.cancel_timer(keepalive_ref)
        conn

      :proactive_events_keepalive ->
        if Availability.check_lane_tr(owner_id) == :ok do
          case Plug.Conn.chunk(conn, ": keepalive\n\n") do
            {:ok, conn} ->
              next_ref =
                SystemsClock.send_after(
                  SystemsRuntime.Proc.self(),
                  :proactive_events_keepalive,
                  @events_keepalive_ms
                )

              events_loop(conn, owner_id, next_ref)

            {:error, _} ->
              conn
          end
        else
          conn
        end

      {:proactive_draft_ready, payload} ->
        if Availability.check_lane_tr(owner_id) == :ok do
          case Plug.Conn.chunk(conn, sse_frame("draft_ready", payload)) do
            {:ok, conn} ->
              events_loop(conn, owner_id, keepalive_ref)

            {:error, _} ->
              SystemsClock.cancel_timer(keepalive_ref)
              conn
          end
        else
          SystemsClock.cancel_timer(keepalive_ref)
          conn
        end
    end
  end
end
