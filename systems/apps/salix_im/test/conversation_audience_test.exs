defmodule SalixIM.ConversationAudienceTest do
  @moduledoc """
  `SalixIM.ConversationAudience` against faked Slack, Feishu and Lark APIs:
  only a live provider answer that proves every reader internal gives
  `:internal_only`; an external reader gives `:external_or_mixed`; every
  missing, failed, partial or oversized answer gives `:unknown`.
  """

  use SystemsClock.Case, async: false

  alias SalixIM.ConversationAudience
  alias SalixStore.{CasRecord, Ids, Keys, S3}

  defmodule FakeProviders do
    @moduledoc "Slack Web API and the Feishu/Lark Open Platform, as far as the check reads them."
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, _opts) do
      conn = fetch_query_params(conn)
      {:ok, raw, conn} = read_body(conn)
      params = Map.merge(conn.query_params, decode(raw))
      path = "/" <> Enum.join(conn.path_info, "/")

      conn
      |> put_resp_content_type("application/json")
      |> send_resp(200, Jason.encode!(answer(conn.method, path, params)))
    end

    defp decode(""), do: %{}

    defp decode(raw) do
      case Jason.decode(raw) do
        {:ok, %{} = body} -> body
        _ -> URI.decode_query(raw)
      end
    end

    # ---- Slack ----

    defp answer("POST", "/api/conversations.info", %{"channel" => id}) do
      case slack_channel(id) do
        nil -> %{"ok" => false, "error" => "channel_not_found"}
        flags -> %{"ok" => true, "channel" => Map.put(flags, "id", id)}
      end
    end

    defp answer("POST", "/api/conversations.members", %{"channel" => "C_ENDLESS"} = params),
      do: %{
        "ok" => true,
        "members" => ["U1"],
        "response_metadata" => %{"next_cursor" => "c#{params["cursor"]}x"}
      }

    defp answer("POST", "/api/conversations.members", %{"channel" => "C_PAGED"} = params) do
      {members, next} = if params["cursor"] == "p2", do: {["U2"], ""}, else: {["U1"], "p2"}
      %{"ok" => true, "members" => members, "response_metadata" => %{"next_cursor" => next}}
    end

    # A direct message is not asked for its members: the check reads `user`.
    defp answer("POST", "/api/conversations.members", %{"channel" => "C_DM" <> _}),
      do: %{"ok" => false, "error" => "method_not_supported_for_channel_type"}

    defp answer("POST", "/api/conversations.members", %{"channel" => id}),
      do: %{
        "ok" => true,
        "members" => slack_members(id),
        "response_metadata" => %{"next_cursor" => ""}
      }

    # Fails once, then answers: a transient failure is not remembered.
    defp answer("POST", "/api/users.info", %{"user" => "UFLAKY"}) do
      if Agent.get_and_update(__MODULE__.Calls, &{&1, &1 + 1}) == 0,
        do: %{"ok" => false, "error" => "fatal_error"},
        else: %{"ok" => true, "user" => %{"id" => "UFLAKY", "team_id" => "T1"}}
    end

    defp answer("POST", "/api/users.info", %{"user" => "UNOSCOPE"}),
      do: %{"ok" => false, "error" => "missing_scope"}

    defp answer("POST", "/api/users.info", %{"user" => id}) do
      case slack_user(id) do
        nil -> %{"ok" => false, "error" => "user_not_found"}
        user -> %{"ok" => true, "user" => user}
      end
    end

    # ---- Feishu / Lark ----

    defp answer("POST", "/open-apis/auth/v3/tenant_access_token/internal", _),
      do: %{"code" => 0, "tenant_access_token" => "t", "expire" => 7200}

    defp answer("GET", "/open-apis/im/v1/chats/" <> rest, params) do
      case String.split(rest, "/") do
        [chat_id] ->
          case open_chat(chat_id) do
            nil -> %{"code" => 232_011, "msg" => "chat not found"}
            chat -> %{"code" => 0, "data" => chat}
          end

        [chat_id, "members"] ->
          open_members(chat_id, params["page_token"])
      end
    end

    defp answer("GET", "/open-apis/contact/v3/users/" <> open_id, _) do
      case open_user(open_id) do
        nil -> %{"code" => 41_050, "msg" => "no user authority error"}
        user -> %{"code" => 0, "data" => %{"user" => user}}
      end
    end

    defp answer(_method, _path, _params),
      do: %{"code" => 99_999, "ok" => false, "error" => "not_faked"}

    defp slack_channel("C_INTERNAL"), do: %{"is_private" => true}
    defp slack_channel("C_DM"), do: %{"is_im" => true, "user" => "U1"}
    defp slack_channel("C_DM_GUEST"), do: %{"is_im" => true, "user" => "UGUEST"}
    defp slack_channel("C_DM_NOBODY"), do: %{"is_im" => true}
    defp slack_channel("C_EXT_SHARED"), do: %{"is_ext_shared" => true}
    defp slack_channel("C_SHARED"), do: %{"is_shared" => true}
    defp slack_channel("C_ORG_SHARED"), do: %{"is_org_shared" => true}
    defp slack_channel("C_NOT_FOUND"), do: nil
    defp slack_channel(_id), do: %{"is_channel" => true}

    defp slack_members("C_INTERNAL"), do: ["U1", "U2", "UBOT"]
    defp slack_members("C_GRID"), do: ["U1", "UGRID"]
    defp slack_members("C_GUEST"), do: ["U1", "UGUEST"]
    defp slack_members("C_STRANGER"), do: ["U1", "USTRANGER"]
    defp slack_members("C_OTHER_TEAM"), do: ["U1", "UOTHER"]
    defp slack_members("C_GONE"), do: ["U1", "UGONE"]
    defp slack_members("C_DEACTIVATED"), do: ["U1", "UDELETED"]
    defp slack_members("C_INVITED"), do: ["U1", "UINVITED"]
    defp slack_members("C_TWENTY_ONE"), do: Enum.map(1..21, &"U#{&1}")
    defp slack_members("C_EMPTY"), do: []
    defp slack_members(_id), do: ["U1"]

    defp slack_user("UBOT"),
      do: Map.put(slack_user("U1"), "id", "UBOT") |> Map.put("is_bot", true)

    defp slack_user("UGRID"),
      do: %{"id" => "UGRID", "team_id" => "T2", "enterprise_user" => %{"enterprise_id" => "E1"}}

    defp slack_user("UGUEST"), do: %{"id" => "UGUEST", "team_id" => "T1", "is_restricted" => true}

    defp slack_user("USTRANGER"),
      do: %{"id" => "USTRANGER", "team_id" => "T9", "is_stranger" => true}

    defp slack_user("UOTHER"),
      do: %{"id" => "UOTHER", "team_id" => "T9", "enterprise_user" => %{"enterprise_id" => "E9"}}

    defp slack_user("UNOGRID"), do: %{"id" => "UNOGRID", "team_id" => "T9"}
    defp slack_user("UGONE"), do: nil
    defp slack_user("UDELETED"), do: %{"id" => "UDELETED", "team_id" => "T1", "deleted" => true}

    defp slack_user("UINVITED"),
      do: %{"id" => "UINVITED", "team_id" => "T1", "is_invited_user" => true}

    defp slack_user("U" <> _ = id), do: %{"id" => id, "team_id" => "T1"}

    defp open_chat("oc_internal"), do: %{"external" => false, "chat_mode" => "group"}
    defp open_chat("oc_external"), do: %{"external" => true, "chat_mode" => "group"}
    defp open_chat("oc_silent"), do: %{"chat_mode" => "group"}
    defp open_chat("oc_empty"), do: %{"external" => false, "chat_mode" => "group"}
    defp open_chat("oc_unpaged"), do: %{"external" => false, "chat_mode" => "group"}
    defp open_chat("oc_p2p_internal"), do: %{"external" => false, "chat_mode" => "p2p"}
    defp open_chat("oc_p2p_external"), do: %{"external" => true, "chat_mode" => "p2p"}
    defp open_chat("oc_p2p_silent"), do: %{"chat_mode" => "p2p"}
    defp open_chat(_chat_id), do: nil

    defp open_members("oc_internal", nil),
      do: page(["ou_1"], true, "p2")

    defp open_members("oc_internal", "p2"), do: page(["ou_2"], false, "")
    defp open_members("oc_empty", _), do: page([], false, "")
    defp open_members("oc_unpaged", _), do: page(["ou_1"], true, "")
    # The member list is a group endpoint: a private chat is refused.
    defp open_members("oc_p2p_" <> _, _), do: %{"code" => 232_033, "msg" => "not a group chat"}
    defp open_members(_chat_id, _token), do: %{"code" => 232_011, "msg" => "chat not found"}

    defp page(ids, more?, token),
      do: %{
        "code" => 0,
        "data" => %{
          "items" => Enum.map(ids, &%{"member_id" => &1, "member_id_type" => "open_id"}),
          "has_more" => more?,
          "page_token" => token
        }
      }

    defp open_user("ou_1"), do: %{"open_id" => "ou_1", "status" => %{"is_activated" => true}}

    defp open_user("ou_resigned"),
      do: %{"open_id" => "ou_resigned", "status" => %{"is_resigned" => true}}

    defp open_user(_open_id), do: nil
  end

  setup do
    previous =
      for key <- [:feishu_api_base_url, :lark_api_base_url, :slack_api_base_url],
          into: %{},
          do: {key, SystemsRuntime.get_env(:salix_im, key)}

    previous_s3 = SystemsRuntime.get_env(:salix_store, :s3_backend)

    SystemsRuntime.put_env(:salix_store, :s3_backend, S3.Fake)
    if SystemsRuntime.Proc.whereis(S3.Fake), do: S3.Fake.reset(), else: start_supervised!(S3.Fake)

    start_supervised!(%{
      id: FakeProviders.Calls,
      start: {Agent, :start_link, [fn -> 0 end, [name: FakeProviders.Calls]]}
    })

    bandit =
      start_supervised!(
        {Bandit,
         plug: FakeProviders,
         ip: {127, 0, 0, 1},
         port: 0,
         startup_log: false,
         thousand_island_options: [num_acceptors: 2]}
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(bandit)
    base = "http://127.0.0.1:#{port}"
    SystemsRuntime.put_env(:salix_im, :feishu_api_base_url, base <> "/open-apis")
    SystemsRuntime.put_env(:salix_im, :lark_api_base_url, base <> "/open-apis")
    SystemsRuntime.put_env(:salix_im, :slack_api_base_url, base <> "/api")
    SalixIM.Provider.Feishu.API.reset_token_cache()
    SalixIM.Provider.Lark.API.reset_token_cache()
    SystemsRuntime.ETS.delete_all_objects(:salix_im_conversation_audience_slack_users)

    on_exit(fn ->
      for {key, value} <- [{:s3_backend, previous_s3}] ++ Map.to_list(previous) do
        app = if key == :s3_backend, do: :salix_store, else: :salix_im

        if is_nil(value),
          do: SystemsRuntime.delete_env(app, key),
          else: SystemsRuntime.put_env(app, key, value)
      end

      SalixIM.Provider.Feishu.API.reset_token_cache()
      SalixIM.Provider.Lark.API.reset_token_cache()
    end)

    tenant = Ids.new_tenant_id()
    group = Ids.new_group_id(tenant)

    connect(tenant, group, "slack", %{
      "provider" => "slack",
      "bot_token" => "xoxb-test",
      "workspace_id" => "T1",
      "connect_generation" => "g1"
    })

    connect(tenant, group, "slack-grid", %{
      "provider" => "slack",
      "bot_token" => "xoxb-test",
      "workspace_id" => "T1",
      "enterprise_id" => "E1",
      "connect_generation" => "g1"
    })

    for provider <- ["feishu", "lark"] do
      connect(tenant, group, provider, %{
        "provider" => provider,
        "app_id" => "cli_x",
        "app_secret" => "s"
      })
    end

    connect(tenant, group, "telegram", %{"provider" => "telegram", "bot_token" => "1:x"})

    {:ok, tenant: tenant, group: group}
  end

  defp connect(tenant, group, connect_id, attrs) do
    record =
      Map.merge(
        %{
          "tenant_id" => tenant,
          "group_id" => group,
          "connect_id" => connect_id,
          "status" => "connected"
        },
        attrs
      )

    {:ok, _} = CasRecord.create(Keys.ctl_im_connect(group, connect_id), record)
  end

  defp verify(ctx, connect_id, scope_id) do
    ConversationAudience.verify_conversation_audience(
      %{tenant_id: ctx.tenant, group_id: ctx.group, connect_id: connect_id},
      scope_id
    )
  end

  describe "Slack" do
    test "internal only when every live member is proven a member of the workspace", ctx do
      # Bots of the workspace are internal readers too.
      assert {:ok, :internal_only} = verify(ctx, "slack", "C_INTERNAL")
      assert {:ok, :internal_only} = verify(ctx, "slack", "C_DM")
      assert {:ok, :internal_only} = verify(ctx, "slack", "C_PAGED")
      assert {:ok, :internal_only} = verify(ctx, "slack", "@U1")
      # Enterprise Grid: a user of another workspace of the same organization.
      assert {:ok, :internal_only} = verify(ctx, "slack-grid", "C_GRID")
    end

    test "external or mixed for a shared channel, a guest, a stranger or another workspace",
         ctx do
      for channel <- ~w(C_EXT_SHARED C_SHARED C_ORG_SHARED C_GUEST C_STRANGER C_OTHER_TEAM C_GRID) do
        assert {:ok, :external_or_mixed} = verify(ctx, "slack", channel), channel
      end

      assert {:ok, :external_or_mixed} = verify(ctx, "slack", "@UGUEST")
      assert {:ok, :external_or_mixed} = verify(ctx, "slack", "C_DM_GUEST")
    end

    test "unknown when a member cannot be proven, or the live read is missing or too large",
         ctx do
      for channel <-
            ~w(C_GONE C_DEACTIVATED C_INVITED C_TWENTY_ONE C_EMPTY C_ENDLESS C_NOT_FOUND) do
        assert {:ok, :unknown} = verify(ctx, "slack", channel), channel
      end

      assert {:ok, :unknown} = verify(ctx, "slack", "@UGONE")
      assert {:ok, :unknown} = verify(ctx, "slack", "@UNOSCOPE")
      assert {:ok, :unknown} = verify(ctx, "slack-grid", "@UNOGRID")
      assert {:ok, :unknown} = verify(ctx, "slack", "C_DM_NOBODY")
      assert {:ok, :unknown} = verify(ctx, "slack", "@")
      assert {:ok, :unknown} = verify(ctx, "slack", " ")
    end

    test "a failed users.info is asked again on the next call", ctx do
      assert {:ok, :unknown} = verify(ctx, "slack", "@UFLAKY")
      assert {:ok, :internal_only} = verify(ctx, "slack", "@UFLAKY")
    end
  end

  describe "Feishu and Lark" do
    test "a group chat is internal only when it says external: false and lists its members",
         ctx do
      for provider <- ["feishu", "lark"] do
        assert {:ok, :internal_only} = verify(ctx, provider, "oc_internal"), provider
        assert {:ok, :external_or_mixed} = verify(ctx, provider, "oc_external"), provider

        for chat <- ~w(oc_silent oc_empty oc_unpaged oc_missing) do
          assert {:ok, :unknown} = verify(ctx, provider, chat), "#{provider} #{chat}"
        end
      end
    end

    test "a private chat is internal only when it says external: false", ctx do
      for provider <- ["feishu", "lark"] do
        assert {:ok, :internal_only} = verify(ctx, provider, "oc_p2p_internal"), provider
        assert {:ok, :external_or_mixed} = verify(ctx, provider, "oc_p2p_external"), provider
        assert {:ok, :unknown} = verify(ctx, provider, "oc_p2p_silent"), provider
      end
    end

    test "a person named without a chat needs the tenant directory to return them as active",
         ctx do
      for provider <- ["feishu", "lark"] do
        assert {:ok, :internal_only} = verify(ctx, provider, "@ou_1"), provider

        for scope_id <- ~w(@ou_stranger @ou_resigned) do
          assert {:ok, :unknown} = verify(ctx, provider, scope_id), "#{provider} #{scope_id}"
        end
      end
    end
  end

  test "another provider is unknown, and a connect outside the scope is unavailable", ctx do
    assert {:ok, :unknown} = verify(ctx, "telegram", "-100123")
    assert {:error, :connect_unavailable} = verify(ctx, "missing", "C_INTERNAL")

    assert {:error, :connect_unavailable} =
             ConversationAudience.verify_conversation_audience(
               %{tenant_id: Ids.new_tenant_id(), group_id: ctx.group, connect_id: "slack"},
               "C_INTERNAL"
             )
  end
end
