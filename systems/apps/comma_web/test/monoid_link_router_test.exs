defmodule CommaWeb.MonoidLinkRouterTest do
  use SystemsClock.Case, async: false

  alias Comma.Accounts
  alias CommaWeb.MonoidLink.Session
  alias CommaWeb.TestSupport.RouterClient

  @valid_invite "mlk3_router_test_invite_token_value_123456"

  defmodule FakeCLI do
    @behaviour CommaWeb.MonoidLink.CLI

    @impl true
    def join(_server, _home, _invite, _name, opts) do
      case Keyword.get(opts, :join_result) do
        nil -> {:ok, %{"room_number" => "dfrtz8"}}
        result -> result
      end
    end

    @impl true
    def open_wait(_server, _home, _room, _opts),
      do: {:ok, {:mock_wait, SystemsRuntime.Proc.make_ref()}}

    @impl true
    def close_wait(_handle), do: :ok

    @impl true
    def send_message(_server, _home, _room, _text, _opts), do: {:ok, %{"sent" => true}}

    @impl true
    def history(_server, _home, _room, _limit, _opts), do: {:ok, %{"messages" => []}}

    @impl true
    def status(_server, _home, _room, _opts), do: {:ok, %{"computers" => []}}

    @impl true
    def meeting_ticket(_server, _home, _room, _opts), do: {:error, :no_active_meeting}

    @impl true
    def leave(_server, _home, _room, opts), do: Keyword.get(opts, :leave_result, :ok)

    @impl true
    def computer(_server, _home, _room, _ref, _action, _opts), do: {:ok, %{"ok" => true}}
  end

  setup do
    comma_owner = CommaWeb.TestRepoSandbox.start_owner!(:transaction)
    test_pid = SystemsRuntime.Proc.self()

    tmp_root =
      Path.join(
        System.tmp_dir!(),
        "mlk-router-test-#{SystemsRuntime.Proc.unique_integer([:positive])}"
      )

    File.mkdir_p!(tmp_root)

    {:ok, user1} =
      Accounts.create_user(%{
        "email" => "mlk-alice-#{SystemsRuntime.Proc.unique_integer([:positive])}@example.test"
      })

    {:ok, session1} = Accounts.create_session(user1["id"])

    {:ok, user2} =
      Accounts.create_user(%{
        "email" => "mlk-bob-#{SystemsRuntime.Proc.unique_integer([:positive])}@example.test"
      })

    {:ok, session2} = Accounts.create_session(user2["id"])

    # Mirrors real WorkspaceBootstrap.ensure_default/1: returns ONLY public fields
    # (NO router_agent_id, salix_tenant_id, or default_group_id).
    default_opts = [
      bootstrap: fn uid ->
        {:ok,
         %{
           "status" => "ready",
           "workspace" => %{
             "id" => "ws-#{uid}",
             "status" => "ready",
             "billing_account_id" => "acct-#{uid}"
           }
         }}
      end,
      authorize_workspace: fn _user, _session, ws_id ->
        internal = %{
          "id" => ws_id,
          "status" => "active",
          "billing_account_id" => "acct-#{ws_id}",
          "salix_tenant_id" => "tenant-#{ws_id}",
          "default_group_id" => "group-#{ws_id}",
          "router_agent_id" => "agent-#{ws_id}"
        }

        SystemsRuntime.Proc.send(test_pid, {:authorized_internal_ws, internal})
        {:ok, internal}
      end,
      admit_billing: fn _acct, _key -> :ok end,
      cli_mod: FakeCLI,
      tmp_root: tmp_root
    ]

    SystemsRuntime.Test.put_env(:comma_web, :monoid_link_endpoint_opts, default_opts)

    on_exit(fn ->
      for u <- [user1, user2],
          s <- Session.list_for_user(u["id"]) do
        _ = Session.stop_for_user(u["id"], s["session_id"])
      end

      File.rm_rf!(tmp_root)
      CommaWeb.TestRepoSandbox.stop_owner(comma_owner)
    end)

    {:ok,
     user1: user1,
     token1: session1["token"],
     user2: user2,
     token2: session2["token"],
     default_opts: default_opts}
  end

  defp bearer(token), do: [{"authorization", "Bearer " <> token}]

  test "returns 401 when unauthenticated" do
    resp =
      RouterClient.request!(:post, "/v1/comma/monoid-link/join",
        json: %{"invite" => @valid_invite}
      )

    assert resp.status == 401

    resp = RouterClient.request!(:get, "/v1/comma/monoid-link/sessions")
    assert resp.status == 401

    resp = RouterClient.request!(:delete, "/v1/comma/monoid-link/sessions/mlk_missing")
    assert resp.status == 401
  end

  test "validates invite, bot_name, and server_url allowlist", ctx do
    resp =
      RouterClient.request!(:post, "/v1/comma/monoid-link/join",
        headers: bearer(ctx.token1),
        json: %{"invite" => "bad_invite"}
      )

    assert resp.status == 400

    resp =
      RouterClient.request!(:post, "/v1/comma/monoid-link/join",
        headers: bearer(ctx.token1),
        json: %{"invite" => @valid_invite, "bot_name" => "-flag"}
      )

    assert resp.status == 400

    resp =
      RouterClient.request!(:post, "/v1/comma/monoid-link/join",
        headers: bearer(ctx.token1),
        json: %{"invite" => @valid_invite, "server_url" => "https://evil.example"}
      )

    assert resp.status == 400
  end

  test "maps known CLI business errors to 400/410 instead of 502", ctx do
    for {cli_code, expected_status} <- [
          {"invalid_token", 400},
          {"expired", 410},
          {"revoked", 410},
          {"room_ended", 410},
          {"not_found", 410}
        ] do
      SystemsRuntime.Test.put_env(
        :comma_web,
        :monoid_link_endpoint_opts,
        Keyword.put(ctx.default_opts, :cli_opts,
          join_result: {:error, {:cli_error, cli_code, 2, nil}}
        )
      )

      resp =
        RouterClient.request!(:post, "/v1/comma/monoid-link/join",
          headers: bearer(ctx.token1),
          json: %{"invite" => @valid_invite}
        )

      assert resp.status == expected_status
    end
  end

  test "returns 402 insufficient_credits when out of credits", ctx do
    SystemsRuntime.Test.put_env(
      :comma_web,
      :monoid_link_endpoint_opts,
      Keyword.put(ctx.default_opts, :admit_billing, fn _acct, _key ->
        {:error, {:billing_unavailable, "insufficient_credits"}}
      end)
    )

    resp =
      RouterClient.request!(:post, "/v1/comma/monoid-link/join",
        headers: bearer(ctx.token1),
        json: %{"invite" => @valid_invite}
      )

    assert resp.status == 402
    assert resp.body["error"] == "insufficient_credits"
  end

  test "resolves internal workspace via authorize_workspace and keeps HTTP response public",
       ctx do
    join_resp =
      RouterClient.request!(:post, "/v1/comma/monoid-link/join",
        headers: bearer(ctx.token1),
        json: %{"invite" => @valid_invite, "bot_name" => "MyComma"}
      )

    assert join_resp.status == 200
    assert join_resp.body["status"] == "joined"
    assert join_resp.body["agent_name"] == "MyComma"
    assert join_resp.body["room_number"] == "dfrtz8"
    assert join_resp.body["workspace_id"] == "ws-#{ctx.user1["id"]}"
    refute Map.has_key?(join_resp.body, "router_agent_id")
    refute Map.has_key?(join_resp.body, "salix_tenant_id")
    session_id = join_resp.body["session_id"]

    # Confirm the Session actually received the full internal workspace fields!
    state = SystemsRuntime.Server.get_state(Session.whereis(session_id))
    assert state.workspace["router_agent_id"] == "agent-ws-#{ctx.user1["id"]}"
    assert state.workspace["salix_tenant_id"] == "tenant-ws-#{ctx.user1["id"]}"
    assert state.workspace["default_group_id"] == "group-ws-#{ctx.user1["id"]}"

    # Duplicate invite by same user returns 409 already_joined.
    dup =
      RouterClient.request!(:post, "/v1/comma/monoid-link/join",
        headers: bearer(ctx.token1),
        json: %{"invite" => @valid_invite}
      )

    assert dup.status == 409

    # Owner sees session without secrets.
    list1 =
      RouterClient.request!(:get, "/v1/comma/monoid-link/sessions", headers: bearer(ctx.token1))

    assert list1.status == 200
    assert [entry] = list1.body["sessions"]
    assert entry["session_id"] == session_id
    refute Map.has_key?(entry, "invite")
    refute Map.has_key?(entry, "home_dir")

    # Cross-user GET returns empty and DELETE returns 404 without killing owner's session.
    list2 =
      RouterClient.request!(:get, "/v1/comma/monoid-link/sessions", headers: bearer(ctx.token2))

    assert list2.status == 200
    assert list2.body["sessions"] == []

    cross_del =
      RouterClient.request!(:delete, "/v1/comma/monoid-link/sessions/#{session_id}",
        headers: bearer(ctx.token2)
      )

    assert cross_del.status == 404
    assert is_pid(Session.whereis(session_id))

    # Owner DELETE stops session cleanly.
    del =
      RouterClient.request!(:delete, "/v1/comma/monoid-link/sessions/#{session_id}",
        headers: bearer(ctx.token1)
      )

    assert del.status == 200
    assert del.body == %{"left" => true}
    assert is_nil(Session.whereis(session_id))
  end

  test "DELETE returns 504 stop_timeout on timeout and 502 leave_failed on other leave error",
       ctx do
    SystemsRuntime.Test.put_env(
      :comma_web,
      :monoid_link_endpoint_opts,
      Keyword.put(ctx.default_opts, :cli_opts, leave_result: {:error, :timeout})
    )

    join_resp =
      RouterClient.request!(:post, "/v1/comma/monoid-link/join",
        headers: bearer(ctx.token1),
        json: %{"invite" => @valid_invite}
      )

    assert join_resp.status == 200
    session_id = join_resp.body["session_id"]

    del =
      RouterClient.request!(:delete, "/v1/comma/monoid-link/sessions/#{session_id}",
        headers: bearer(ctx.token1)
      )

    assert del.status == 504

    SystemsRuntime.Test.put_env(
      :comma_web,
      :monoid_link_endpoint_opts,
      Keyword.put(ctx.default_opts, :cli_opts, leave_result: {:error, :leave_failed})
    )

    join_resp2 =
      RouterClient.request!(:post, "/v1/comma/monoid-link/join",
        headers: bearer(ctx.token1),
        json: %{"invite" => @valid_invite}
      )

    assert join_resp2.status == 200
    session_id2 = join_resp2.body["session_id"]

    del2 =
      RouterClient.request!(:delete, "/v1/comma/monoid-link/sessions/#{session_id2}",
        headers: bearer(ctx.token1)
      )

    assert del2.status == 502
  end
end
