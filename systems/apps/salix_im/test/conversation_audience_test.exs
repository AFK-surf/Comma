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

    defmodule UsersListGate do
      @moduledoc false
      use GenServer

      def start_link(_ \\ []), do: GenServer.start_link(__MODULE__, :ok, name: __MODULE__)

      def arm(notify_pid),
        do: GenServer.call(__MODULE__, {:arm, notify_pid}, :infinity)

      def block_if_armed,
        do: GenServer.call(__MODULE__, :enter, :infinity)

      def release,
        do: GenServer.call(__MODULE__, :release, :infinity)

      @impl true
      def init(:ok), do: {:ok, %{armed: false, notify: nil, blocked: nil}}

      @impl true
      def handle_call({:arm, notify_pid}, _from, _state),
        do: {:reply, :ok, %{armed: true, notify: notify_pid, blocked: nil}}

      def handle_call(:enter, from, %{armed: true, notify: notify_pid, blocked: nil} = state) do
        send(notify_pid, :users_list_entered)
        {:noreply, %{state | blocked: from}}
      end

      def handle_call(:enter, _from, state), do: {:reply, :ok, state}

      def handle_call(:release, _from, %{blocked: blocked} = state) do
        if blocked, do: GenServer.reply(blocked, :ok)
        {:reply, :ok, %{state | armed: false, notify: nil, blocked: nil}}
      end
    end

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

    defp answer("POST", "/api/users.list", params) do
      case Agent.get(__MODULE__.UsersListMode, & &1) do
        :disabled ->
          %{"ok" => false, "error" => "not_faked"}

        :single_page ->
          if is_nil(params["cursor"]) do
            Agent.update(__MODULE__.UsersListCalls, &(&1 + 1))
            UsersListGate.block_if_armed()

            members =
              Enum.map(1..20, &%{"id" => "UL#{&1}", "team_id" => "T_DIR"}) ++
                Enum.map(1..10, &%{"id" => "UBOT#{&1}", "team_id" => "T_DIR", "is_bot" => true}) ++
                [%{"id" => "UDELETED_DIR", "team_id" => "T_DIR", "deleted" => true}]

            %{
              "ok" => true,
              "members" => members,
              "response_metadata" => %{"next_cursor" => ""}
            }
          else
            %{"ok" => false, "error" => "not_faked"}
          end

        :over_five_pages ->
          Agent.update(__MODULE__.UsersListCalls, &(&1 + 1))

          {members, next} =
            case params["cursor"] do
              nil ->
                {Enum.map(1..20, &%{"id" => "UL#{&1}", "team_id" => "T_DIR"}), "p2"}

              "p2" ->
                {Enum.map(1..10, &%{"id" => "UBOT#{&1}", "team_id" => "T_DIR", "is_bot" => true}),
                 "p3"}

              "p3" ->
                {[
                   %{"id" => "UP3", "team_id" => "T_DIR"},
                   %{"id" => "UDELETED_DIR", "team_id" => "T_DIR", "deleted" => true}
                 ], "p4"}

              "p4" ->
                {[%{"id" => "UP4", "team_id" => "T_DIR"}], "p5"}

              "p5" ->
                {[%{"id" => "UP5", "team_id" => "T_DIR"}], "p6"}

              _other ->
                {[], ""}
            end

          %{
            "ok" => true,
            "members" => members,
            "response_metadata" => %{"next_cursor" => next}
          }
      end
    end

    # Fails once, then answers: a transient failure is not remembered.
    defp answer("POST", "/api/users.info", %{"user" => "UFLAKY"}) do
      if Agent.get_and_update(__MODULE__.Calls, &{&1, &1 + 1}) == 0,
        do: %{"ok" => false, "error" => "fatal_error"},
        else: %{"ok" => true, "user" => %{"id" => "UFLAKY", "team_id" => "T1"}}
    end

    defp answer("POST", "/api/users.info", %{"user" => "UNOSCOPE"}),
      do: %{"ok" => false, "error" => "missing_scope"}

    defp answer("POST", "/api/users.info", %{"user" => id}) do
      Agent.update(__MODULE__.UsersInfoCalls, &(&1 + 1))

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
      Agent.update(__MODULE__.LarkContactCalls, &(&1 + 1))

      case open_user(open_id) do
        nil -> %{"code" => 41_050, "msg" => "no user authority error"}
        user -> %{"code" => 0, "data" => %{"user" => user}}
      end
    end

    defp answer(_method, _path, _params),
      do: %{"code" => 99_999, "ok" => false, "error" => "not_faked"}

    defp slack_channel("C_INTERNAL"), do: %{"is_private" => true}
    defp slack_channel("C_LARGE_INTERNAL"), do: %{"is_private" => true}
    defp slack_channel("C_DM"), do: %{"is_im" => true, "user" => "U1"}
    defp slack_channel("C_DM_GUEST"), do: %{"is_im" => true, "user" => "UGUEST"}
    defp slack_channel("C_DM_DEACTIVATED"), do: %{"is_im" => true, "user" => "UDELETED"}
    defp slack_channel("C_DM_NOBODY"), do: %{"is_im" => true}
    defp slack_channel("C_EXT_SHARED"), do: %{"is_ext_shared" => true}
    defp slack_channel("C_EXT_SHARED_TRUSTED"), do: %{"is_ext_shared" => true}
    defp slack_channel("C_EXT_SHARED_MIXED"), do: %{"is_ext_shared" => true}
    defp slack_channel("C_SHARED"), do: %{"is_shared" => true}
    defp slack_channel("C_ORG_SHARED"), do: %{"is_org_shared" => true}
    defp slack_channel("C_NOT_FOUND"), do: nil
    defp slack_channel(_id), do: %{"is_channel" => true}

    defp slack_members("C_INTERNAL"), do: ["U1", "U2", "UBOT"]

    defp slack_members("C_LARGE_INTERNAL"),
      do:
        Enum.map(1..20, &"UL#{&1}") ++
          Enum.map(1..10, &"UBOT#{&1}") ++ ["UDELETED_DIR"]

    defp slack_members("C_LARGE_TWENTY_ONE_MISSES"),
      do: Enum.map(1..21, &"UMISS#{&1}")

    defp slack_members("C_DEACTIVATED_GUEST"), do: ["U1", "UDELETED_GUEST"]
    defp slack_members("C_GRID"), do: ["U1", "UGRID"]
    defp slack_members("C_GUEST"), do: ["U1", "UGUEST"]
    defp slack_members("C_EXT_SHARED_TRUSTED"), do: ["U1", "UGUEST"]
    defp slack_members("C_EXT_SHARED_MIXED"), do: ["U1", "UGUEST", "USTRANGER"]
    defp slack_members("C_STRANGER"), do: ["U1", "USTRANGER"]
    defp slack_members("C_OTHER_TEAM"), do: ["U1", "UOTHER"]
    defp slack_members("C_GONE"), do: ["U1", "UGONE"]
    defp slack_members("C_DEACTIVATED"), do: ["U1", "UDELETED"]
    defp slack_members("C_ALL_DEACTIVATED"), do: ["UDELETED"]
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

    defp slack_user("UDELETED_GUEST"),
      do: %{
        "id" => "UDELETED_GUEST",
        "team_id" => "T1",
        "deleted" => true,
        "is_restricted" => true
      }

    defp slack_user("UINVITED"),
      do: %{"id" => "UINVITED", "team_id" => "T1", "is_invited_user" => true}

    defp slack_user("U" <> _ = id), do: %{"id" => id, "team_id" => "T1"}

    defp open_chat("oc_internal"), do: %{"external" => false, "chat_mode" => "group"}
    defp open_chat("oc_external"), do: %{"external" => true, "chat_mode" => "group"}
    defp open_chat("oc_external_trusted"), do: %{"external" => true, "chat_mode" => "group"}
    defp open_chat("oc_external_mixed"), do: %{"external" => true, "chat_mode" => "group"}
    defp open_chat("oc_external_99_tenant"), do: %{"external" => true, "chat_mode" => "group"}
    defp open_chat("oc_external_11_no_tenant"), do: %{"external" => true, "chat_mode" => "group"}
    defp open_chat("oc_external_sec_limit"), do: %{"external" => true, "chat_mode" => "group"}
    defp open_chat("oc_external_total_short"), do: %{"external" => true, "chat_mode" => "group"}
    defp open_chat("oc_external_no_has_more"), do: %{"external" => true, "chat_mode" => "group"}

    defp open_chat("oc_external_paged_total_short"),
      do: %{"external" => true, "chat_mode" => "group"}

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
    defp open_members("oc_external_trusted", nil), do: page(["ou_1", "ou_stranger"], false, "")

    defp open_members("oc_external_mixed", nil),
      do: page(["ou_1", "ou_stranger", "ou_other_ext"], false, "")

    defp open_members("oc_external_99_tenant", nil) do
      items =
        Enum.map(1..99, fn idx ->
          %{
            "member_id" => "ou_home_#{idx}",
            "member_id_type" => "open_id",
            "tenant_key" => "tk_home"
          }
        end) ++
          [
            %{
              "member_id" => "ou_stranger",
              "member_id_type" => "open_id",
              "tenant_key" => "tk_other"
            }
          ]

      %{"code" => 0, "data" => %{"items" => items, "has_more" => false, "page_token" => ""}}
    end

    defp open_members("oc_external_11_no_tenant", nil),
      do: page(Enum.map(1..11, &"ou_notenant_#{&1}") ++ ["ou_stranger"], false, "")

    defp open_members("oc_external_sec_limit", nil) do
      %{
        "code" => 0,
        "data" => %{
          "items" => [
            %{"member_id" => "ou_1", "member_id_type" => "open_id", "tenant_key" => "tk_home"},
            %{
              "member_id" => "ou_stranger",
              "member_id_type" => "open_id",
              "tenant_key" => "tk_other"
            }
          ],
          "has_more" => false,
          "trigger_security_conf_limit" => true,
          "page_token" => ""
        }
      }
    end

    defp open_members("oc_external_total_short", nil) do
      %{
        "code" => 0,
        "data" => %{
          "items" => [
            %{"member_id" => "ou_1", "member_id_type" => "open_id", "tenant_key" => "tk_home"},
            %{
              "member_id" => "ou_stranger",
              "member_id_type" => "open_id",
              "tenant_key" => "tk_other"
            }
          ],
          "has_more" => false,
          "member_total" => 3,
          "page_token" => ""
        }
      }
    end

    defp open_members("oc_external_no_has_more", nil) do
      %{
        "code" => 0,
        "data" => %{
          "items" => [
            %{"member_id" => "ou_1", "member_id_type" => "open_id", "tenant_key" => "tk_home"},
            %{
              "member_id" => "ou_stranger",
              "member_id_type" => "open_id",
              "tenant_key" => "tk_other"
            }
          ],
          "page_token" => ""
        }
      }
    end

    defp open_members("oc_external_paged_total_short", nil) do
      %{
        "code" => 0,
        "data" => %{
          "items" => [
            %{"member_id" => "ou_1", "member_id_type" => "open_id", "tenant_key" => "tk_home"}
          ],
          "member_total" => 3,
          "has_more" => true,
          "page_token" => "p2"
        }
      }
    end

    defp open_members("oc_external_paged_total_short", "p2") do
      %{
        "code" => 0,
        "data" => %{
          "items" => [
            %{
              "member_id" => "ou_stranger",
              "member_id_type" => "open_id",
              "tenant_key" => "tk_other"
            }
          ],
          "has_more" => false,
          "page_token" => ""
        }
      }
    end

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

    start_supervised!(%{
      id: FakeProviders.UsersListMode,
      start: {Agent, :start_link, [fn -> :disabled end, [name: FakeProviders.UsersListMode]]}
    })

    start_supervised!(FakeProviders.UsersListGate)

    start_supervised!(%{
      id: FakeProviders.UsersListCalls,
      start: {Agent, :start_link, [fn -> 0 end, [name: FakeProviders.UsersListCalls]]}
    })

    start_supervised!(%{
      id: FakeProviders.UsersInfoCalls,
      start: {Agent, :start_link, [fn -> 0 end, [name: FakeProviders.UsersInfoCalls]]}
    })

    start_supervised!(%{
      id: FakeProviders.LarkContactCalls,
      start: {Agent, :start_link, [fn -> 0 end, [name: FakeProviders.LarkContactCalls]]}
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
    SystemsRuntime.ETS.delete_all_objects(:salix_im_conversation_audience_slack_directory)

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
            ~w(C_GONE C_ALL_DEACTIVATED C_INVITED C_TWENTY_ONE C_EMPTY C_ENDLESS C_NOT_FOUND) do
        assert {:ok, :unknown} = verify(ctx, "slack", channel), channel
      end

      assert {:ok, :internal_only} = verify(ctx, "slack", "C_DEACTIVATED")
      assert {:ok, :internal_only} = verify(ctx, "slack", "C_DEACTIVATED_GUEST")
      assert {:ok, :external_or_mixed} = verify(ctx, "slack", "C_GUEST")
      assert {:ok, :unknown} = verify(ctx, "slack", "C_DM_DEACTIVATED")
      assert {:ok, :unknown} = verify(ctx, "slack", "@UDELETED")
      assert {:ok, :unknown} = verify(ctx, "slack", "@UGONE")
      assert {:ok, :unknown} = verify(ctx, "slack", "@UNOSCOPE")
      assert {:ok, :unknown} = verify(ctx, "slack-grid", "@UNOGRID")
      assert {:ok, :unknown} = verify(ctx, "slack", "C_DM_NOBODY")
      assert {:ok, :unknown} = verify(ctx, "slack", "@")
      assert {:ok, :unknown} = verify(ctx, "slack", " ")
    end

    test "30-member internal channel with workspace bots and deactivated users passes via users.list cache",
         ctx do
      connect(ctx.tenant, ctx.group, "slack-dir", %{
        "provider" => "slack",
        "bot_token" => "xoxb-test",
        "workspace_id" => "T_DIR",
        "connect_generation" => "g1"
      })

      Agent.update(FakeProviders.UsersListMode, fn _ -> :single_page end)
      assert {:ok, :internal_only} = verify(ctx, "slack-dir", "C_LARGE_INTERNAL")
      assert Agent.get(FakeProviders.UsersListCalls, & &1) == 1

      # Second call within 60s reuses the ETS directory cache.
      assert {:ok, :internal_only} = verify(ctx, "slack-dir", "C_LARGE_INTERNAL")
      assert Agent.get(FakeProviders.UsersListCalls, & &1) == 1
    end

    test "over-5-page workspace retains first 5 pages, fails closed on >20 misses, and single-flights concurrent cold reads",
         ctx do
      connect(ctx.tenant, ctx.group, "slack-huge", %{
        "provider" => "slack",
        "bot_token" => "xoxb-test",
        "workspace_id" => "T_DIR",
        "connect_generation" => "g_huge"
      })

      Agent.update(FakeProviders.UsersListMode, fn _ -> :over_five_pages end)
      Agent.update(FakeProviders.UsersInfoCalls, fn _ -> 0 end)

      # 30-member channel whose members are all in the first 5 pages passes with 0 users.info calls.
      assert {:ok, :internal_only} = verify(ctx, "slack-huge", "C_LARGE_INTERNAL")
      assert Agent.get(FakeProviders.UsersListCalls, & &1) == 5
      assert Agent.get(FakeProviders.UsersInfoCalls, & &1) == 0

      # 21 members outside the first 5 pages fail closed as :unknown with 0 users.info fan-out.
      assert {:ok, :unknown} = verify(ctx, "slack-huge", "C_LARGE_TWENTY_ONE_MISSES")
      assert Agent.get(FakeProviders.UsersInfoCalls, & &1) == 0

      # 10 concurrent cold reads on the same connect coalesce in-flight into 1 users.list call.
      SystemsRuntime.ETS.delete_all_objects(:salix_im_conversation_audience_slack_directory)
      Agent.update(FakeProviders.UsersListMode, fn _ -> :single_page end)
      Agent.update(FakeProviders.UsersListCalls, fn _ -> 0 end)
      :ok = FakeProviders.UsersListGate.arm(self())

      tasks =
        1..10
        |> Enum.map(fn _ ->
          Task.async(fn -> verify(ctx, "slack-huge", "C_LARGE_INTERNAL") end)
        end)

      receive do
        :users_list_entered -> :ok
      end

      assert wait_for_inflight_waiters(10) == 10
      :ok = FakeProviders.UsersListGate.release()

      results = Task.await_many(tasks, :infinity)

      assert Enum.all?(results, &(&1 == {:ok, :internal_only}))
      assert Agent.get(FakeProviders.UsersListCalls, & &1) == 1
    end

    test "Slack directory TTL starts at fetch start (started_at) and server-side 15s timeout never caches stale results",
         ctx do
      SystemsClock.manual()
      on_exit(fn -> SystemsClock.reset() end)

      connect(ctx.tenant, ctx.group, "slack-ttl", %{
        "provider" => "slack",
        "bot_token" => "xoxb-test",
        "workspace_id" => "T_DIR",
        "connect_generation" => "g_ttl"
      })

      Agent.update(FakeProviders.UsersListMode, fn _ -> :single_page end)
      Agent.update(FakeProviders.UsersListCalls, fn _ -> 0 end)
      :ok = FakeProviders.UsersListGate.arm(self())

      task = Task.async(fn -> verify(ctx, "slack-ttl", "C_LARGE_INTERNAL") end)

      receive do
        :users_list_entered -> :ok
      end

      # Simulate a 10s slow multi-page fetch: TTL must expire at started_at + 60s (50s after finish).
      SystemsClock.advance(10_000)
      :ok = FakeProviders.UsersListGate.release()
      assert {:ok, :internal_only} = Task.await(task, :infinity)
      assert Agent.get(FakeProviders.UsersListCalls, & &1) == 1

      # At t=59s (49s after finish), still cached.
      SystemsClock.advance(49_000)
      assert {:ok, :internal_only} = verify(ctx, "slack-ttl", "C_LARGE_INTERNAL")
      assert Agent.get(FakeProviders.UsersListCalls, & &1) == 1

      # At t=61s (51s after finish, >60s after started_at), cache expired and refetches.
      SystemsClock.advance(2_000)
      assert {:ok, :internal_only} = verify(ctx, "slack-ttl", "C_LARGE_INTERNAL")
      assert Agent.get(FakeProviders.UsersListCalls, & &1) == 2

      # A fetch that exceeds the 15s server deadline fails closed and never writes to ETS.
      SystemsRuntime.ETS.delete_all_objects(:salix_im_conversation_audience_slack_directory)
      :ok = FakeProviders.UsersListGate.arm(self())
      stalled = Task.async(fn -> verify(ctx, "slack-ttl", "C_LARGE_INTERNAL") end)

      receive do
        :users_list_entered -> :ok
      end

      SystemsClock.advance(16_000)
      assert {:ok, :unknown} = Task.await(stalled, :infinity)
      :ok = FakeProviders.UsersListGate.release()
      assert :ets.tab2list(:salix_im_conversation_audience_slack_directory) == []
    end

    defp wait_for_inflight_waiters(expected) do
      state = :sys.get_state(SalixIM.Provider.Slack.AudiencePlacement)

      count =
        state.inflight
        |> Map.values()
        |> Enum.map(&length(&1.waiters))
        |> Enum.max(fn -> 0 end)

      if count >= expected do
        count
      else
        :erlang.yield()
        wait_for_inflight_waiters(expected)
      end
    end

    test "per-user and per-chat exemptions allow trusted external guests/chats while failing closed on untrusted strangers",
         ctx do
      connect(ctx.tenant, ctx.group, "slack-trusted-user", %{
        "provider" => "slack",
        "bot_token" => "xoxb-test",
        "workspace_id" => "T1",
        "connect_generation" => "g1",
        "trusted_external_user_ids" => ["UGUEST"]
      })

      connect(ctx.tenant, ctx.group, "slack-trusted-chat", %{
        "provider" => "slack",
        "bot_token" => "xoxb-test",
        "workspace_id" => "T1",
        "connect_generation" => "g1",
        "trusted_internal_chat_ids" => ["C_EXT_SHARED", "C_DM"]
      })

      # Default connect still blocks guest and Slack Connect channels.
      assert {:ok, :external_or_mixed} = verify(ctx, "slack", "C_GUEST")
      assert {:ok, :external_or_mixed} = verify(ctx, "slack", "C_EXT_SHARED_TRUSTED")

      # Trusting UGUEST allows channels and Slack Connect containing only workspace + UGUEST.
      assert {:ok, :internal_only} = verify(ctx, "slack-trusted-user", "C_GUEST")
      assert {:ok, :internal_only} = verify(ctx, "slack-trusted-user", "C_EXT_SHARED_TRUSTED")
      assert {:ok, :internal_only} = verify(ctx, "slack-trusted-user", "C_DM_GUEST")
      assert {:ok, :internal_only} = verify(ctx, "slack-trusted-user", "@UGUEST")

      # Adding one untrusted stranger fails closed immediately.
      assert {:ok, :external_or_mixed} = verify(ctx, "slack-trusted-user", "C_EXT_SHARED_MIXED")

      # Trusting a channel bypasses shared/member checks, but channels_only still rejects DMs.
      assert {:ok, :internal_only} = verify(ctx, "slack-trusted-chat", "C_EXT_SHARED")

      {:ok, trusted_chat_connect} =
        SalixIM.ProviderConnects.get_active_connect_by_id(ctx.group, "slack-trusted-chat")

      assert :internal_only =
               ConversationAudience.verify_slack_channel(
                 trusted_chat_connect,
                 "C_EXT_SHARED",
                 channels_only: true
               )

      assert :unknown =
               ConversationAudience.verify_slack_channel(
                 trusted_chat_connect,
                 "C_DM",
                 channels_only: true
               )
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

    test "per-chat and per-user exemptions apply to Feishu and Lark while failing closed on untrusted members",
         ctx do
      for provider <- ["feishu", "lark"] do
        connect(ctx.tenant, ctx.group, "#{provider}-trusted-chat", %{
          "provider" => provider,
          "app_id" => "cli_x",
          "app_secret" => "s",
          "trusted_internal_chat_ids" => ["oc_external"]
        })

        connect(ctx.tenant, ctx.group, "#{provider}-trusted-user", %{
          "provider" => provider,
          "app_id" => "cli_x",
          "app_secret" => "s",
          "tenant_key" => "tk_home",
          "trusted_external_user_ids" => ["ou_stranger"]
        })

        assert {:ok, :internal_only} = verify(ctx, "#{provider}-trusted-chat", "oc_external")
        assert {:ok, :internal_only} = verify(ctx, "#{provider}-trusted-user", "@ou_stranger")

        assert {:ok, :internal_only} =
                 verify(ctx, "#{provider}-trusted-user", "oc_external_trusted")

        assert {:ok, :external_or_mixed} =
                 verify(ctx, "#{provider}-trusted-user", "oc_external_mixed")

        # 99 same-tenant members + 1 trusted external user pass with 0 /contact/v3/users calls.
        Agent.update(FakeProviders.LarkContactCalls, fn _ -> 0 end)

        assert {:ok, :internal_only} =
                 verify(ctx, "#{provider}-trusted-user", "oc_external_99_tenant")

        assert Agent.get(FakeProviders.LarkContactCalls, & &1) == 0

        # >10 members missing tenant_key fail closed with 0 /contact/v3/users fan-out.
        assert {:ok, :external_or_mixed} =
                 verify(ctx, "#{provider}-trusted-user", "oc_external_11_no_tenant")

        assert Agent.get(FakeProviders.LarkContactCalls, & &1) == 0

        # Incomplete member lists (security limit, short member_total, missing has_more,
        # cross-page member_total shortfall) fail closed.
        for incomplete_chat <-
              ~w(oc_external_sec_limit oc_external_total_short oc_external_no_has_more oc_external_paged_total_short) do
          assert {:ok, :external_or_mixed} =
                   verify(ctx, "#{provider}-trusted-user", incomplete_chat),
                 "#{provider} #{incomplete_chat}"
        end

        {:ok, chat_conn} =
          SalixIM.ProviderConnects.get_active_connect_by_id(ctx.group, "#{provider}-trusted-chat")

        {:ok, user_conn} =
          SalixIM.ProviderConnects.get_active_connect_by_id(ctx.group, "#{provider}-trusted-user")

        assert SalixIM.LarkAudience.chat_external(chat_conn, "oc_external") == false
        assert SalixIM.LarkAudience.person_external(user_conn, "ou_stranger") == false
        assert SalixIM.LarkAudience.chat_external(user_conn, "oc_external_trusted") == false
        assert SalixIM.LarkAudience.chat_external(user_conn, "oc_external_mixed") == true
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
