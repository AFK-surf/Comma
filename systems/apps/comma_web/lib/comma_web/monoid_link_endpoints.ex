defmodule CommaWeb.MonoidLinkEndpoints do
  @moduledoc """
  Authenticated HTTP handlers for `/v1/comma/monoid-link/*`.

  Users can pull their Comma bot into a `monoid.link` E2EE room without booting
  a Cloud VM and without requiring a paid subscription (newly registered
  `class:personal_free` users with signup credits are admitted cleanly).

  Resolves the full internal workspace via `Comma.Workspaces.authorize/3` after
  `Comma.WorkspaceBootstrap.ensure_default/1` so `Session`/`Agent` receive
  `router_agent_id`, `salix_tenant_id`, and `default_group_id`, while HTTP
  responses expose only public fields.
  """

  alias Comma.{WorkspaceBootstrap, Workspaces}
  alias CommaWeb.MonoidLink.{Agent, CLI, Session}

  @spec join(map(), map(), map(), keyword()) :: {:ok, map()} | {:error, {pos_integer(), atom()}}
  def join(user, session, params, opts \\ [])
      when is_map(user) and is_map(session) and is_map(params) do
    bootstrap = Keyword.get(opts, :bootstrap, &WorkspaceBootstrap.ensure_default/1)
    authorize = Keyword.get(opts, :authorize_workspace, &Workspaces.authorize/3)
    admit = Keyword.get(opts, :admit_billing)

    llm_resolver =
      Keyword.get(opts, :llm_resolver) ||
        case opts[:agent_opts] do
          agent_opts when is_list(agent_opts) -> Keyword.get(agent_opts, :llm_resolver)
          _ -> nil
        end

    start_session = Keyword.get(opts, :start_session, &Session.start_session/1)

    with :ok <- check_full_workspace_session(session),
         {:ok, invite} <- CLI.validate_invite(params["invite"]),
         {:ok, bot_name} <- CLI.validate_bot_name(params["bot_name"]),
         {:ok, server_url} <- CLI.validate_server_url(params["server_url"]),
         {:ok, public_workspace} <- ensure_workspace(bootstrap, user["id"]),
         {:ok, internal_workspace} <-
           authorize_workspace(authorize, user, session, public_workspace["id"]),
         :ok <- check_admission(internal_workspace, user["id"], admit, llm_resolver),
         {:ok, view} <-
           start_session.(%{
             user: user,
             workspace: internal_workspace,
             invite: invite,
             bot_name: bot_name,
             server_url: server_url,
             cli_mod: opts[:cli_mod],
             cli_opts: opts[:cli_opts] || [],
             agent_opts: opts[:agent_opts] || [],
             supervisor: opts[:supervisor],
             task_supervisor: opts[:task_supervisor],
             pg_scope: opts[:pg_scope],
             tmp_root: opts[:tmp_root],
             join_timeout_ms: opts[:join_timeout_ms],
             computer_reply_timeout_ms: opts[:computer_reply_timeout_ms],
             max_sessions_per_user: opts[:max_sessions_per_user]
           }) do
      {:ok, Map.take(view, ~w(session_id workspace_id agent_name room_number status))}
    else
      {:error, reason} -> {:error, map_error(reason)}
    end
  end

  @spec list_sessions(map()) :: {:ok, map()}
  def list_sessions(user) when is_map(user) do
    {:ok, %{"sessions" => Session.list_for_user(user["id"])}}
  end

  @spec leave_session(map(), String.t()) ::
          {:ok, map()} | {:error, {404, :not_found} | {504, :stop_timeout} | {502, :leave_failed}}
  def leave_session(user, session_id) when is_map(user) and is_binary(session_id) do
    case Session.stop_for_user(user["id"], session_id) do
      :ok -> {:ok, %{"left" => true}}
      {:error, :stop_timeout} -> {:error, {504, :stop_timeout}}
      {:error, :leave_failed} -> {:error, {502, :leave_failed}}
      {:error, :not_found} -> {:error, {404, :not_found}}
    end
  end

  defp check_full_workspace_session(%{"restricted" => true}), do: {:error, :forbidden}
  defp check_full_workspace_session(_session), do: :ok

  defp ensure_workspace(bootstrap, user_id) do
    case bootstrap.(user_id) do
      {:ok, %{"status" => "ready", "workspace" => workspace}} when is_map(workspace) ->
        {:ok, workspace}

      {:ok, %{"status" => "provisioning"}} ->
        {:error, :workspace_provisioning}

      {:error, :disabled} ->
        {:error, :disabled}

      {:error, _reason} ->
        {:error, :workspace_unavailable}

      _ ->
        {:error, :workspace_unavailable}
    end
  end

  defp authorize_workspace(authorize, user, session, workspace_id) when is_binary(workspace_id) do
    case authorize.(user, session, workspace_id) do
      {:ok, workspace} when is_map(workspace) -> {:ok, workspace}
      {:error, :forbidden} -> {:error, :forbidden}
      {:error, :not_found} -> {:error, :workspace_unavailable}
      {:error, _reason} -> {:error, :workspace_unavailable}
    end
  end

  defp authorize_workspace(_authorize, _user, _session, _workspace_id),
    do: {:error, :workspace_unavailable}

  defp check_admission(workspace, user_id, admit_fun, llm_resolver) do
    source_key =
      "monoid_link_bot:join:#{user_id}:#{SystemsRuntime.Proc.unique_integer([:positive])}"

    opts =
      []
      |> then(fn list ->
        if is_function(admit_fun, 2),
          do: Keyword.put(list, :admit_billing, admit_fun),
          else: list
      end)
      |> then(fn list ->
        if is_function(llm_resolver, 1),
          do: Keyword.put(list, :llm_resolver, llm_resolver),
          else: list
      end)

    Agent.check_billing_admission(workspace, source_key, opts)
  end

  defp map_error(reason)
       when reason in [
              :invalid_invite,
              :invalid_bot_name,
              :invalid_server_url,
              :invalid_token,
              :wrong_token_kind
            ],
       do: {400, reason}

  defp map_error(reason)
       when reason in [:expired, :revoked, :room_ended, :unknown_room, :not_found],
       do: {410, reason}

  defp map_error({:cli_error, code, _status}), do: map_cli_error_code(code)
  defp map_error({:cli_error, code, _status, _req_id}), do: map_cli_error_code(code)
  defp map_error(:already_joined), do: {409, :already_joined}
  defp map_error(:disabled), do: {403, :disabled}
  defp map_error(:forbidden), do: {403, :forbidden}
  defp map_error(:workspace_provisioning), do: {503, :workspace_provisioning}
  defp map_error(:workspace_unavailable), do: {503, :workspace_unavailable}
  defp map_error(:too_many_sessions), do: {429, :too_many_sessions}

  defp map_error({:billing_unavailable, decision}) do
    if Agent.insufficient_credits?(decision),
      do: {402, :insufficient_credits},
      else: {402, :billing_refused}
  end

  defp map_error(:temporarily_unavailable), do: {503, :billing_unavailable}
  defp map_error(_reason), do: {502, :monoid_link_unavailable}

  defp map_cli_error_code(code)
       when code in ~w(invalid_invite invalid_token wrong_token_kind invalid_args),
       do: {400, :invalid_invite}

  defp map_cli_error_code(code) when code in ~w(expired invite_expired), do: {410, :expired}
  defp map_cli_error_code(code) when code in ~w(revoked disconnected), do: {410, :revoked}
  defp map_cli_error_code(code) when code in ~w(room_ended unknown_room), do: {410, :room_ended}
  defp map_cli_error_code("not_found"), do: {410, :not_found}
  defp map_cli_error_code(_other), do: {502, :monoid_link_unavailable}
end
