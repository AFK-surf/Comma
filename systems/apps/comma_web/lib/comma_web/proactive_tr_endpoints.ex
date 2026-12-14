defmodule CommaWeb.ProactiveTrEndpoints do
  @moduledoc "Desktop T/R checks availability before validation and never caches draft responses."
  import CommaWeb.ProactiveRequest
  alias Comma.Proactivity.Availability
  alias CommaWeb.ProactiveTr

  @breakpoints ~w(window_switch tab_switch copy_then_switch idle_pause)
  @runtimes ~w(claude codex cursor dsh agy)
  @anchor ~w(anchor_type anchor_key device_id auth_epoch client_ts)

  @trigger_fields ["breakpoint_kind" | @anchor]
  @context_fields ~w(companion_anchors local_docs local_writing)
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
      byte_size(Jason.encode!(docs)) <= 8192 and local_writing?(req)
  end

  defp local_writing?(%{"anchor_type" => "desktop_note", "local_writing" => %{} = w}) do
    line? =
      &(nul_free?(&1, &2) and not String.contains?(&1, ["\n", "\r"]) and String.trim(&1) != "")

    text = w["text"]

    closed?(w, ~w(app_name text), ~w(title)) and line?.(w["app_name"], 80) and
      (w["title"] in [nil, ""] or line?.(w["title"], 160)) and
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

  # A preview renewal names the revision it shows (`expected_draft_rev`).
  defp revision(nil), do: {:ok, nil}

  defp revision(value) when is_binary(value) do
    case Integer.parse(value) do
      {rev, ""} when rev > 0 -> {:ok, rev}
      _ -> {:error, :invalid}
    end
  end

  defp revision(_value), do: {:error, :invalid}

  defp lease_only(v, expected) do
    cond do
      v in [nil, "0", "false"] -> {:ok, false}
      v in ["1", "true"] and is_integer(expected) -> {:ok, true}
      true -> {:error, :invalid}
    end
  end

  defp valid(true), do: :ok
  defp valid(_), do: {:error, :invalid}

  defp positive?(value), do: is_integer(value) and value > 0

  defp epoch?(value) when is_integer(value), do: value >= 0
  defp epoch?(value), do: text?(value, 128)
end
