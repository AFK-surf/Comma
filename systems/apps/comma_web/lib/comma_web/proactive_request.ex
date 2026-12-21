defmodule CommaWeb.ProactiveRequest do
  @moduledoc false
  import Ecto.Query
  import Plug.Conn
  alias Comma.Data.{Workspace, WorkspaceMembership}
  alias Comma.Repo

  def member_workspace(user, session, workspace_id) do
    with %Workspace{} = workspace <- Repo.get(Workspace, workspace_id),
         :ok <- Comma.Workspaces.session_scope(session, workspace_id, nil),
         true <- active_member?(workspace_id, user["id"]),
         :ok <- Comma.TeamWorkspaces.Availability.check(user, workspace) do
      {:ok, workspace}
    else
      _ -> {:error, :forbidden}
    end
  end

  defp active_member?(workspace_id, user_id) when is_binary(user_id) do
    Repo.exists?(
      from(m in WorkspaceMembership,
        where: m.workspace_id == ^workspace_id and m.user_id == ^user_id and m.status == "active"
      )
    )
  end

  defp active_member?(_workspace_id, _user_id), do: false

  def closed?(params, required, optional \\ []) do
    is_map(params) and Enum.all?(required, &Map.has_key?(params, &1)) and
      Enum.all?(Map.keys(params), &(&1 in required or &1 in optional))
  end

  # File ranking counts graphemes. Desktop proposals specify UTF-8 byte budgets.
  def text?(value, max),
    do: is_binary(value) and byte_size(value) in 1..max//1 and String.valid?(value)

  def text?(value, min, max),
    do: is_binary(value) and String.valid?(value) and String.length(value) in min..max//1

  def nul_free?(value, max), do: text?(value, max) and not String.contains?(value, <<0>>)

  def client_opts(conn) do
    client = List.first(get_req_header(conn, "x-comma-client"))
    flags = List.first(get_req_header(conn, "x-comma-client-capabilities"))
    [capabilities: Comma.ClientCapabilities.from_headers(client, flags)]
  end

  @conflicts ~w(already_accepted already_dispatched burn_window_elapsed draft_rev_changed
    intent_epoch_changed proposal_dismissed scope_muted source_closed source_revoked
    daily_budget_exhausted image_budget_exhausted demo_budget_exhausted
    draft_mismatch unsupported_artifact_kind
    tr_rewrite_limit tr_draft_changed tr_already_accepted tr_already_delivered
    mail_source_changed mail_source_handled profile_reset)a

  @denied ~w(proactivity_unavailable forbidden not_eligible consent_revoked object_access_denied local_cli_consent_required)a
  @missing [:draft_unavailable, :proposal_unavailable]
  @gone [:draft_expired]
  @unprocessable [:invalid_draft, :draft_too_large]

  @statuses [
    {400, [:invalid]},
    {403, @denied},
    {404, @missing},
    {409, @conflicts},
    {410, @gone},
    {422, @unprocessable}
  ]
  @status for {status, codes} <- @statuses, code <- codes, into: %{}, do: {code, status}

  @non_retryable @conflicts ++ @denied ++ @missing ++ @gone ++ @unprocessable
  def non_retryable?(code), do: code in @non_retryable

  def respond(conn, {:ok, body}), do: json(conn, 200, body)

  def respond(conn, {:error, code}) when code in [:scope_muted, :already_dispatched],
    do: json(conn, 409, %{error: code, retryable: false})

  def respond(conn, {:error, code}) when is_map_key(@status, code),
    do: json(conn, @status[code], %{error: code})

  def respond(conn, {:error, :rate_limited}),
    do: json(conn, 429, %{error: :rate_limited, retryable: true})

  def respond(conn, {:error, {:already_accepted, %{} = info}}),
    do: json(conn, 409, Map.put(info, :error, "already_accepted"))

  def respond(conn, {:error, :permission_unverifiable}),
    do: unavailable(conn, :permission_unverifiable)

  def respond(conn, {:error, {:task_unavailable, _}}), do: unavailable(conn, :task_unavailable)
  def respond(conn, _), do: unavailable(conn, :unavailable)

  defp unavailable(conn, reason), do: json(conn, 503, %{error: reason, retryable: true})

  def json(conn, status, body) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(body))
  end
end
