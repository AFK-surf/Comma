defmodule CommaWeb.ProactiveTrEndpoints do
  @moduledoc """
  HTTP surface of desktop T/R proposals (`CommaWeb.ProactiveTr`):

    * `POST /v1/comma/proactive/anchor-trigger`
    * `POST /v1/comma/proactive/proposals/claim`
    * `GET  /v1/comma/proactive/drafts?workspace_id=`
    * `GET  /v1/comma/proactive/drafts/:id/preview?workspace_id=&expected_draft_rev=`
    * `POST /v1/comma/proactive/drafts/:id/discard`
    * `POST /v1/comma/proactive/drafts/:id/undo-discard`
    * `POST /v1/comma/proactive/proposals/:key/apply`
    * `POST /v1/comma/proactive/proposals/:key/dismiss`

  A User without Proactivity (`Comma.Proactivity.Availability`) gets 403
  `proactivity_unavailable` before the request is validated or used: no
  read, no model request, no metering, no write.

  Every body is a closed schema: an unknown key, a screen text or excerpt
  field, or a wrong type is refused with 400 before any read. Draft answers
  carry `cache-control: no-store`. The sole-member and automatic-messages
  scope is checked by `CommaWeb.ProactiveTr` on every call.
  """

  import Plug.Conn

  alias CommaWeb.ProactiveTr

  @anchor_types ~w(slack github github_run linear notion drive)
  @breakpoints ~w(window_switch tab_switch copy_then_switch idle_pause)
  # Local CLI runtimes a proactive Task may run on the owner's own computer
  # (`dsh` is DeepSeek Harness, `agy` Antigravity), each confirmed per launch (`REQ-GOV-05`).
  @runtimes ~w(claude codex cursor dsh agy)

  def trigger(conn, user, session) do
    with :ok <- Comma.Proactivity.Availability.check_lane_tr(user),
         {:ok, req} <-
           closed(
             conn.body_params,
             ~w(workspace_id anchor_type anchor_key breakpoint_kind device_id auth_epoch client_ts),
             []
           ),
         :ok <- anchor_fields(req),
         :ok <- valid(req["breakpoint_kind"] in @breakpoints),
         {:ok, result} <- ProactiveTr.trigger(user, session, req, client_opts(conn)) do
      json(conn, 200, result)
    else
      error -> error(conn, error)
    end
  end

  def claim(conn, user, session) do
    with :ok <- Comma.Proactivity.Availability.check_lane_tr(user),
         {:ok, req} <-
           closed(
             conn.body_params,
             ~w(workspace_id anchor_type anchor_key device_id auth_epoch client_ts),
             []
           ),
         :ok <- anchor_fields(req),
         {:ok, result} <- ProactiveTr.claim(user, session, req, client_opts(conn)) do
      json(conn, 200, result)
    else
      error -> error(conn, error)
    end
  end

  def list_drafts(conn, user, session) do
    with :ok <- Comma.Proactivity.Availability.check_lane_tr(user),
         {:ok, req} <- closed(conn.query_params, ~w(workspace_id), []),
         {:ok, result} <-
           ProactiveTr.list_drafts(user, session, req["workspace_id"], client_opts(conn)) do
      no_store(conn) |> json(200, result)
    else
      error -> no_store(conn) |> error(error)
    end
  end

  def preview(conn, user, session, id) do
    with :ok <- Comma.Proactivity.Availability.check_lane_tr(user),
         {:ok, req} <-
           closed(conn.query_params, ~w(workspace_id), ~w(expected_draft_rev lease_only)),
         :ok <- valid(text?(id, 256)),
         {:ok, expected} <- revision(req["expected_draft_rev"]),
         {:ok, lease_only?} <- lease_only(req["lease_only"], expected),
         {:ok, result} <-
           ProactiveTr.preview(
             user,
             session,
             id,
             req["workspace_id"],
             expected,
             Keyword.put(client_opts(conn), :lease_only, lease_only?)
           ) do
      no_store(conn) |> json(200, result)
    else
      error -> no_store(conn) |> error(error)
    end
  end

  def discard(conn, user, session, id) do
    with :ok <- Comma.Proactivity.Availability.check(user),
         {:ok, req} <- closed(conn.body_params, ~w(workspace_id draft_rev), []),
         :ok <- valid(text?(id, 256) and positive?(req["draft_rev"])),
         {:ok, result} <- ProactiveTr.discard(user, session, id, req) do
      json(conn, 200, result)
    else
      error -> error(conn, error)
    end
  end

  def undo_discard(conn, user, session, id) do
    with :ok <- Comma.Proactivity.Availability.check(user),
         {:ok, req} <- closed(conn.body_params, ~w(workspace_id row_generation), []),
         :ok <- valid(text?(id, 256) and positive?(req["row_generation"])),
         {:ok, result} <- ProactiveTr.undo_discard(user, session, id, req) do
      json(conn, 200, result)
    else
      error -> error(conn, error)
    end
  end

  def apply(conn, user, session, key) do
    with :ok <- Comma.Proactivity.Availability.check(user),
         {:ok, req} <-
           closed(
             conn.body_params,
             ~w(workspace_id lane intent_epoch mode),
             ~w(draft_id draft_rev burn_after_save target)
           ),
         :ok <- valid(text?(key, 600) and text?(req["intent_epoch"], 128)),
         :ok <- apply_shape(req),
         {:ok, result} <- ProactiveTr.apply(user, session, key, req, client_opts(conn)) do
      json(conn, 200, result)
    else
      error -> error(conn, error)
    end
  end

  def dismiss(conn, user, session, key) do
    with :ok <- Comma.Proactivity.Availability.check(user),
         {:ok, req} <- closed(conn.body_params, ~w(workspace_id intent_epoch), ~w(draft_id)),
         :ok <-
           valid(
             text?(key, 600) and text?(req["intent_epoch"], 128) and
               (is_nil(req["draft_id"]) or text?(req["draft_id"], 256))
           ),
         {:ok, result} <- ProactiveTr.dismiss(user, session, key, req) do
      json(conn, 200, result)
    else
      error -> error(conn, error)
    end
  end

  # --- Input

  defp closed(%{} = params, required, optional) do
    keys = Map.keys(params)

    if Enum.all?(required, &Map.has_key?(params, &1)) and
         Enum.all?(keys, &(&1 in required or &1 in optional)) and
         text?(params["workspace_id"], 128),
       do: {:ok, params},
       else: {:error, :invalid}
  end

  defp closed(_params, _required, _optional), do: {:error, :invalid}

  defp anchor_fields(req) do
    valid(
      req["anchor_type"] in @anchor_types and text?(req["anchor_key"], 256) and
        text?(req["device_id"], 256) and epoch?(req["auth_epoch"]) and
        is_integer(req["client_ts"]) and req["client_ts"] >= 0
    )
  end

  defp apply_shape(%{"mode" => "task", "lane" => "R"} = req),
    do:
      valid(
        text?(req["draft_id"], 256) and positive?(req["draft_rev"]) and target?(req["target"]) and
          is_nil(req["burn_after_save"])
      )

  defp apply_shape(%{"mode" => "task", "lane" => "T"} = req),
    do:
      valid(
        is_nil(req["draft_id"]) and is_nil(req["draft_rev"]) and target?(req["target"]) and
          is_nil(req["burn_after_save"])
      )

  defp apply_shape(%{"mode" => "save_local_ack", "lane" => "R"} = req),
    do:
      valid(
        text?(req["draft_id"], 256) and positive?(req["draft_rev"]) and is_nil(req["target"]) and
          (is_nil(req["burn_after_save"]) or is_boolean(req["burn_after_save"]))
      )

  defp apply_shape(_req), do: {:error, :invalid}

  defp target?(nil), do: true
  defp target?(%{"kind" => "sandbox"} = target), do: map_size(target) == 1

  # `REQ-GOV-05`: a local station launch names the device, the runtime, the
  # exact directory and the one-time confirmation, or it is refused.
  defp target?(%{"kind" => "station"} = target) do
    Enum.sort(Map.keys(target)) ==
      Enum.sort(~w(kind device_id runtime target_dir action_generation)) and
      text?(target["device_id"], 256) and target["runtime"] in @runtimes and
      text?(target["target_dir"], 4_096) and not String.contains?(target["target_dir"], <<0>>) and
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

  defp client_opts(conn),
    do: [
      capabilities:
        Comma.ClientCapabilities.from_headers(
          List.first(get_req_header(conn, "x-comma-client")),
          List.first(get_req_header(conn, "x-comma-client-capabilities"))
        )
    ]

  defp valid(true), do: :ok
  defp valid(_), do: {:error, :invalid}

  defp text?(value, max),
    do: is_binary(value) and byte_size(value) in 1..max//1 and String.valid?(value)

  defp positive?(value), do: is_integer(value) and value > 0

  defp epoch?(value) when is_integer(value), do: value >= 0
  defp epoch?(value), do: text?(value, 128)

  # --- Output

  defp no_store(conn), do: put_resp_header(conn, "cache-control", "no-store")

  @conflicts ~w(already_accepted burn_window_elapsed draft_rev_changed
    intent_epoch_changed proposal_dismissed source_closed source_revoked
    daily_budget_exhausted draft_mismatch unsupported_artifact_kind)a

  defp error(conn, {:error, :proactivity_unavailable}),
    do: json(conn, 403, %{error: "proactivity_unavailable"})

  defp error(conn, {:error, :invalid}), do: json(conn, 400, %{error: "invalid"})
  defp error(conn, {:error, :forbidden}), do: json(conn, 403, %{error: "forbidden"})
  defp error(conn, {:error, :not_eligible}), do: json(conn, 403, %{error: "not_eligible"})

  defp error(conn, {:error, reason}) when reason in [:consent_revoked, :object_access_denied],
    do: json(conn, 403, %{error: Atom.to_string(reason)})

  defp error(conn, {:error, :local_cli_consent_required}),
    do: json(conn, 403, %{error: "local_cli_consent_required"})

  defp error(conn, {:error, reason}) when reason in [:draft_unavailable, :proposal_unavailable],
    do: json(conn, 404, %{error: Atom.to_string(reason)})

  defp error(conn, {:error, :permission_unverifiable}),
    do: json(conn, 503, %{error: "permission_unverifiable", retryable: true})

  defp error(conn, {:error, {:already_accepted, %{} = info}}),
    do: json(conn, 409, Map.put(info, :error, "already_accepted"))

  defp error(conn, {:error, reason}) when reason in @conflicts,
    do: json(conn, 409, %{error: Atom.to_string(reason)})

  defp error(conn, {:error, {:task_unavailable, _reason}}),
    do: json(conn, 503, %{error: "task_unavailable", retryable: true})

  defp error(conn, _error), do: json(conn, 503, %{error: "unavailable", retryable: true})

  defp json(conn, status, body) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(body))
  end
end
