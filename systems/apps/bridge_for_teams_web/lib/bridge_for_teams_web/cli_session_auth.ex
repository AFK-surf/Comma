defmodule BridgeForTeamsWeb.CLISessionAuth do
  @moduledoc """
  The BFT CLI Bearer session check. The `/v1/cli` API, the dashboard API
  (`/dashboard/api/v1`, through `BridgeForTeamsWeb.DashboardRouter`) and the
  remote MCP server (`BridgeForTeamsWeb.MCP.Server`) use this one check.

  A request passes only with `Authorization: Bearer <token>` where the token
  names a live `BridgeForTeams.Auth.Sessions` session of the `bft-cli` device
  and an active user. Each pass extends the session's idle expiry. Any other
  request fails: there is no fallback to the browser cookie.
  """

  alias BridgeForTeams.Accounts
  alias BridgeForTeams.Auth.Sessions
  alias BridgeForTeams.CLI.Login, as: CLILogin

  @type identity :: %{user: map(), token: String.t(), session: map()}

  @doc "The Bearer token of the request's first `Authorization` header."
  @spec bearer_token(Plug.Conn.t()) :: {:ok, String.t()} | {:error, :missing_bearer_token}
  def bearer_token(conn) do
    case Plug.Conn.get_req_header(conn, "authorization") do
      ["Bearer " <> token | _] -> {:ok, String.trim(token)}
      _ -> {:error, :missing_bearer_token}
    end
  end

  @doc """
  Authenticates the request's BFT CLI Bearer session and refreshes its idle
  expiry. `{:error, :refresh_failed}` means the session is valid but the
  refresh write failed.
  """
  @spec authenticate(Plug.Conn.t()) ::
          {:ok, identity()} | {:error, :unauthenticated | :refresh_failed}
  def authenticate(conn) do
    with {:ok, token} <- bearer_token(conn),
         {:ok, session} <- Sessions.fetch(token, touch: false),
         :ok <- CLILogin.validate_cli_session(session),
         {:ok, user} <- Accounts.get_user(session.user_id),
         "active" <- user.status,
         {:ok, _session} <- CLILogin.refresh_cli_session(session) do
      {:ok, %{user: user, token: token, session: session}}
    else
      {:error, {:cli_session_refresh_failed, _reason}} -> {:error, :refresh_failed}
      _ -> {:error, :unauthenticated}
    end
  end
end
