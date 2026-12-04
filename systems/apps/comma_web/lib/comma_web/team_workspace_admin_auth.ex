defmodule CommaWeb.TeamWorkspaceAdminAuth do
  @moduledoc """
  Comma-side entry to CFT org authorization for a Team Workspace owner.

  Both entry points build the principal on the server and never read a role,
  org id, or source from the caller:

    * `authorize_client/5` for app requests (`source: "comma_client"`): the
      session's account, and `Comma.Workspaces.authorize/3` for the Workspace.
    * `authorize_agent/3` for tool calls (`source: "comma_agent"`): the sealed
      `{:comma_user, id}` principal (`CommaWeb.TrustedPrincipal`) and the
      Workspace that owns the calling Group.

  The account must be registered and active with a verified, non-guest email.
  The Workspace must be an active `kind: "team"` Workspace that the account
  owns. `Comma.Ports.CftBridge.authorize_org_action/4` then checks the live
  binding, membership, and role in CFT; it fails closed with
  `:bft_subsystem_unavailable`. `http_error/1` maps every refusal to a status.

  `verified_principal/2` gives the same principal for a request that has no
  Team Workspace yet, such as creating one.

  `leave_client/4` uses the same checks for the app's "Leave workspace": CFT
  authorizes `:leave_org` and leaves in one call (no separate authorize call).
  """

  alias Comma.Accounts.{Repository, User}
  alias Comma.{GuestMode, Workspaces}
  alias Comma.Ports.CftBridge

  @forbidden ~w(
    forbidden guest_not_allowed unverified_email inactive_account not_team_workspace
    team_workspace_inactive not_bound inactive_bft_user not_member insufficient_role
    invalid_principal invalid_source workspace_unavailable workspace_provisioning
    workspace_provisioning_failed
  )a

  @doc "Authorize an app request on `workspace_id` for `capability`."
  @spec authorize_client(map(), map(), String.t(), atom(), keyword()) ::
          {:ok, map()} | {:error, atom()}
  def authorize_client(user, session, workspace_id, capability, opts \\ []) do
    with {:ok, target} <- client_target(user, session, workspace_id, opts) do
      CftBridge.authorize_org_action(target.principal, target.org_ref, capability, target.request)
    end
  end

  @doc """
  The Comma-side checks of `authorize_client/5` without the CFT call: the
  server-built principal, the org reference of the caller's own active Team
  Workspace, and the request options. A CFT read callback takes these and
  authorizes the role itself.
  """
  @spec client_target(map(), map(), String.t(), keyword()) ::
          {:ok, %{principal: map(), org_ref: map(), request: map(), workspace: map()}}
          | {:error, atom()}
  def client_target(user, session, workspace_id, opts \\ []) do
    with {:ok, principal} <- principal(user["id"], "comma_client"),
         {:ok, workspace} <- Workspaces.authorize(user, session, workspace_id),
         {:ok, workspace} <- require_team_workspace(workspace, user["id"]) do
      {:ok,
       %{
         principal: principal,
         org_ref: org_ref(workspace),
         request: request(opts),
         workspace: workspace
       }}
    end
  end

  @doc """
  The session's account leaves the org of its Team Workspace `workspace_id`.
  The checks of `client_target/4`, then one CFT call that authorizes
  `:leave_org` and leaves in one transaction.
  """
  @spec leave_client(map(), map(), String.t(), keyword()) :: {:ok, map()} | {:error, atom()}
  def leave_client(user, session, workspace_id, opts \\ []) do
    with {:ok, target} <- client_target(user, session, workspace_id, opts) do
      CftBridge.leave_org(target.principal, target.org_ref, target.request)
    end
  end

  @doc "Authorize an Agent tool call (`ctx` holds `trusted_origin` and `group_id`)."
  @spec authorize_agent(map(), atom(), keyword()) :: {:ok, map()} | {:error, atom()}
  def authorize_agent(ctx, capability, opts \\ []) do
    with {:ok, target} <- agent_target(ctx, opts) do
      CftBridge.authorize_org_action(target.principal, target.org_ref, capability, target.request)
    end
  end

  @doc """
  The Comma-side checks of `authorize_agent/3` without the CFT call, for a
  CFT callback that authorizes the role itself (the `team_workspace.*` Agent
  tools, `CommaWeb.TeamWorkspaceAdminTools`).

  The person is the sealed `{:comma_user, id}` sender of the message the turn
  answers, and the Workspace is the one that owns the calling Group. Nothing
  comes from tool arguments. The Workspace must be the person's own active
  `kind: "team"` Workspace (`:not_team_workspace` for any other kind), and the
  principal carries `source: "comma_agent"`.
  """
  @spec agent_target(map(), keyword()) ::
          {:ok, %{principal: map(), org_ref: map(), request: map(), workspace: map()}}
          | {:error, atom()}
  def agent_target(ctx, opts \\ []) when is_map(ctx) do
    with {:comma_user, comma_user_id} <-
           CommaWeb.TrustedPrincipal.from_origin(SalixStore.ActingPerson.origin(ctx) || %{}),
         {:ok, principal} <- principal(comma_user_id, "comma_agent"),
         {:ok, workspace} <- Workspaces.get_by_group(ctx[:group_id]),
         {:ok, workspace} <- require_team_workspace(workspace, comma_user_id) do
      {:ok,
       %{
         principal: principal,
         org_ref: org_ref(workspace),
         request: request(opts),
         workspace: workspace
       }}
    else
      {:error, reason} when is_atom(reason) -> {:error, reason}
      _no_person_or_workspace -> {:error, :forbidden}
    end
  end

  @doc """
  The server-built principal of a registered, active account with a verified,
  non-guest email, for a request with no Team Workspace yet (for example,
  creating one). `source` is `"comma_client"` or `"comma_agent"`.
  """
  @spec verified_principal(String.t(), String.t()) :: {:ok, map()} | {:error, atom()}
  def verified_principal(user_id, source) when source in ["comma_client", "comma_agent"],
    do: principal(user_id, source)

  def verified_principal(_user_id, _source), do: {:error, :invalid_source}

  @doc "HTTP status and error code for an authorization refusal."
  @spec http_error(term()) :: {pos_integer(), atom()}
  def http_error(:not_found), do: {404, :not_found}
  def http_error(:sole_owner_must_transfer), do: {409, :sole_owner_must_transfer}
  def http_error(:bft_subsystem_unavailable), do: {503, :bft_subsystem_unavailable}
  def http_error(reason) when reason in @forbidden, do: {403, reason}
  def http_error(_reason), do: {403, :forbidden}

  defp org_ref(workspace), do: %{org_id: workspace["org_id"], workspace_id: workspace["id"]}

  defp request(opts) do
    request = %{
      request_id:
        case Keyword.get(opts, :request_id) do
          id when is_binary(id) and id != "" -> id
          _ -> SystemsRuntime.Proc.uuid()
        end
    }

    case Keyword.get(opts, :operation) do
      op when is_binary(op) and op != "" -> Map.put(request, :operation, op)
      _ -> request
    end
  end

  # Fresh account row: a session map or sealed id alone does not prove the
  # account is still registered, active, and verified.
  defp principal(user_id, source) when is_binary(user_id) do
    case Repository.get_user(user_id) do
      {:ok, %User{} = user} -> registered_principal(user, source)
      {:error, _} -> {:error, :forbidden}
    end
  end

  defp principal(_user_id, _source), do: {:error, :forbidden}

  defp registered_principal(%User{} = user, source) do
    cond do
      GuestMode.guest?(user) or user.kind != "registered" ->
        {:error, :guest_not_allowed}

      user.status != "active" or not is_nil(user.deleted_at) or
          not is_nil(user.deletion_scheduled_at) ->
        {:error, :inactive_account}

      not is_binary(user.email) or user.email == "" or GuestMode.guest_email?(user.email) ->
        {:error, :unverified_email}

      true ->
        # A registered account's email was verified at sign-in (OTP or OAuth).
        {:ok,
         %{
           comma_user_id: user.id,
           kind: "registered",
           email: user.email,
           email_verified: true,
           status: "active",
           source: source,
           name: user.name
         }}
    end
  end

  defp require_team_workspace(workspace, owner_id) do
    with :ok <- Comma.Workspaces.Capabilities.check(workspace["kind"], :team_admin) do
      cond do
        workspace["owner_user_id"] != owner_id -> {:error, :forbidden}
        workspace["status"] != "active" -> {:error, :team_workspace_inactive}
        not present?(workspace["org_id"]) -> {:error, :team_workspace_inactive}
        true -> {:ok, workspace}
      end
    end
  end

  defp present?(value), do: is_binary(value) and value != ""
end
