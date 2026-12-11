defmodule SalixIM.SlackWorkspaceMemberIdentityTest do
  @moduledoc """
  What Slack says of a person for an organization's identity check
  (`SalixIM.Provider.Slack.WorkspaceMember.identity/2`): a settled "not a
  member" stays apart from an answer Slack could not give, which the caller
  refuses.
  """

  use SystemsClock.Case, async: false

  alias SalixIM.Provider.Slack.WorkspaceMember

  defmodule FakeSlack do
    @moduledoc "Slack's users.info, as far as the check reads it."
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, _opts) do
      {:ok, raw, conn} = read_body(conn)
      params = URI.decode_query(raw)

      conn
      |> put_resp_content_type("application/json")
      |> send_resp(200, Jason.encode!(answer(params["user"])))
    end

    defp answer("U_MEMBER"), do: %{"ok" => true, "user" => user("U_MEMBER", "me@acme.test")}

    defp answer("U_GUEST"),
      do: %{
        "ok" => true,
        "user" => Map.put(user("U_GUEST", "g@acme.test"), "is_restricted", true)
      }

    defp answer("U_OTHER_TEAM"),
      do: %{
        "ok" => true,
        "user" => Map.put(user("U_OTHER_TEAM", "o@other.test"), "team_id", "T2")
      }

    defp answer("U_NO_EMAIL"), do: %{"ok" => true, "user" => user("U_NO_EMAIL", nil)}

    defp answer("U_BOT"),
      do: %{"ok" => true, "user" => Map.put(user("U_BOT", "bot@acme.test"), "is_bot", true)}

    defp answer("U_NO_TEAM"),
      do: %{"ok" => true, "user" => Map.delete(user("U_NO_TEAM", "nt@acme.test"), "team_id")}

    defp answer("U_GRID_NO_ENTERPRISE"),
      do: %{"ok" => true, "user" => grid("U_GRID_NO_ENTERPRISE", nil)}

    defp answer("U_GRID_E1"), do: %{"ok" => true, "user" => grid("U_GRID_E1", "E1")}
    defp answer("U_GRID_E2"), do: %{"ok" => true, "user" => grid("U_GRID_E2", "E2")}

    defp answer("U_DELETED"),
      do: %{"ok" => true, "user" => Map.put(user("U_DELETED", "d@acme.test"), "deleted", true)}

    defp answer(_hidden), do: %{"ok" => false, "error" => "user_not_visible"}

    # A person of another workspace (T2) of an Enterprise Grid.
    defp grid(id, nil), do: Map.put(user(id, "#{id}@acme.test"), "team_id", "T2")

    defp grid(id, enterprise),
      do: Map.put(grid(id, nil), "enterprise_user", %{"enterprise_id" => enterprise})

    defp user(id, email),
      do: %{"id" => id, "team_id" => "T1", "name" => id, "profile" => %{"email" => email}}
  end

  setup do
    previous = SystemsRuntime.get_env(:salix_im, :slack_api_base_url)

    bandit =
      start_supervised!(
        {Bandit,
         plug: FakeSlack,
         ip: {127, 0, 0, 1},
         port: 0,
         startup_log: false,
         thousand_island_options: [num_acceptors: 2]}
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(bandit)
    SystemsRuntime.put_env(:salix_im, :slack_api_base_url, "http://127.0.0.1:#{port}/api")

    on_exit(fn ->
      if is_nil(previous),
        do: SystemsRuntime.delete_env(:salix_im, :slack_api_base_url),
        else: SystemsRuntime.put_env(:salix_im, :slack_api_base_url, previous)
    end)

    {:ok, connect: %{"bot_token" => "xoxb-test", "workspace_id" => "T1"}}
  end

  test "a full member with an email, a settled non-member, and what Slack could not say", %{
    connect: connect
  } do
    assert {:member, "me@acme.test"} = WorkspaceMember.identity(connect, "U_MEMBER")
    assert :not_member = WorkspaceMember.identity(connect, "U_GUEST")
    assert :not_member = WorkspaceMember.identity(connect, "U_OTHER_TEAM")
    assert :not_member = WorkspaceMember.identity(connect, "U_BOT")
    assert {:error, :no_email} = WorkspaceMember.identity(connect, "U_NO_EMAIL")
    assert {:error, :not_available} = WorkspaceMember.identity(connect, "U_HIDDEN")

    # Nothing to compare, or an account that is not settled, says nothing.
    assert {:error, :identity_unavailable} = WorkspaceMember.identity(connect, "U_NO_TEAM")
    assert {:error, :identity_unavailable} = WorkspaceMember.identity(connect, "U_DELETED")

    # An Enterprise Grid connect: another workspace of the same enterprise is
    # a member, of another enterprise is not, and without one says nothing.
    grid = Map.put(connect, "enterprise_id", "E1")

    assert {:error, :identity_unavailable} =
             WorkspaceMember.identity(grid, "U_GRID_NO_ENTERPRISE")

    assert {:member, "U_GRID_E1@acme.test"} = WorkspaceMember.identity(grid, "U_GRID_E1")
    assert :not_member = WorkspaceMember.identity(grid, "U_GRID_E2")
  end
end
