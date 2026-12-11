defmodule CommaWeb.LarkProgressCardCmftTest do
  # A Lark message a CMFT machine works on, end to end: the provider inbound
  # funnel, the machine's ack (the input committed), the machine's step and
  # reply reports on its station socket, and the progress card's requests to
  # the Lark Open API.
  require SystemsRuntime.Proc

  use SystemsClock.Case, async: false
  use SalixAgent.TestSupport.Settle, scope: ["Elixir.CommaWeb"]

  alias BridgeForTeams.Cmft
  alias BridgeForTeams.Schema.{Agent, Organization, Project}
  alias Comma.Ports.CmftControl.Cache
  alias Comma.Stations
  alias Comma.Stations.Signature
  alias CommaWeb.StationSocket

  @origin "https://api.comma.test"

  defmodule FakeL4ES do
    @behaviour BridgeForTeams.Cmft.L4ESClient

    @impl true
    def create_sandbox(_group_id, name, opts) do
      if pid = SystemsRuntime.get_env(:comma_web, :lark_card_test_pid),
        do: send(pid, {:l4es_create, opts})

      {:ok, %{"name" => name, "state" => "running"}}
    end

    @impl true
    def get_sandbox(_group_id, name), do: {:ok, %{"name" => name, "state" => "running"}}

    @impl true
    def stop_sandbox(_group_id, _name), do: :ok

    @impl true
    def delete_sandbox(_group_id, _name), do: :ok
  end

  # The Lark Open API: every request goes to the test as it arrived.
  defmodule LarkApi do
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, _opts) do
      {:ok, raw, conn} = read_body(conn)
      body = if raw == "", do: %{}, else: Jason.decode!(raw)

      if pid = SystemsRuntime.get_env(:comma_web, :lark_card_test_pid),
        do: send(pid, {:lark_api, conn.method, conn.request_path, body})

      data =
        case {conn.method, body["msg_type"]} do
          {"POST", "interactive"} -> %{"message_id" => "om_card_1", "chat_id" => "oc_card"}
          {"POST", _text} -> %{"message_id" => "om_reply_1", "chat_id" => "oc_card"}
          _other -> %{}
        end

      conn
      |> put_resp_content_type("application/json")
      |> send_resp(200, Jason.encode!(%{"code" => 0, "msg" => "success", "data" => data}))
    end
  end

  @envs [
    {:bridge_for_teams_core, :cmft_l4es_client},
    {:salix_agent, :cmft_inbound_dispatcher},
    {:salix_agent, :subscription_storage_key},
    {:salix_store, :stations},
    {:comma_core, :stations},
    {:comma_web, :lark_card_test_pid},
    {:salix_im, :lark_api_base_url},
    {:salix_im, :lark_suite_progress_card}
  ]

  setup do
    comma_owner = CommaWeb.TestRepoSandbox.start_owner!(:transaction)
    saved = Map.new(@envs, fn {app, key} -> {{app, key}, SystemsRuntime.get_env(app, key)} end)

    SystemsRuntime.put_env(:bridge_for_teams_core, :cmft_l4es_client, FakeL4ES)
    SystemsRuntime.put_env(:salix_agent, :cmft_inbound_dispatcher, CommaWeb.ChannelBridge)
    SystemsRuntime.put_env(:comma_web, :lark_card_test_pid, self())

    SystemsRuntime.put_env(
      :salix_agent,
      :subscription_storage_key,
      SystemsRuntime.Proc.random_bytes(32)
    )

    SalixStore.Repo.delete_all(SalixStore.Stations.SigningKeys.Key)
    SystemsRuntime.put_env(:salix_store, :stations, kek: SystemsRuntime.Proc.random_bytes(32))

    SystemsRuntime.put_env(:comma_core, :stations,
      origin: @origin,
      relay_urls: ["https://relay.comma.test"],
      gateway_keys: [String.duplicate("cd", 32)]
    )

    base_url = SalixIM.TestSupport.BanditServer.serve_shared_plug!(LarkApi)
    SalixIM.Provider.Lark.API.reset_token_cache()
    SystemsRuntime.put_env(:salix_im, :lark_api_base_url, base_url <> "/open-apis")
    SystemsRuntime.put_env(:salix_im, :lark_suite_progress_card, true)

    # The test config leaves the card's processes out of the application.
    for {name, child} <- [
          {SalixIM.LarkSuiteProgressCardRegistry,
           {SystemsRuntime.Registry, keys: :unique, name: SalixIM.LarkSuiteProgressCardRegistry}},
          {SalixIM.LarkSuiteProgressCardFleetSup,
           {SystemsRuntime.DynamicSupervisor,
            name: SalixIM.LarkSuiteProgressCardFleetSup, strategy: :one_for_one}},
          {SalixIM.LarkSuiteProgressCardTaskSupervisor,
           {SystemsRuntime.TaskSupervisor, name: SalixIM.LarkSuiteProgressCardTaskSupervisor}}
        ],
        is_nil(Process.whereis(name)),
        do: start_supervised!(Supervisor.child_spec(child, id: name))

    Cache.reset_all()
    org = insert_org!("lark-card")
    project = insert_project!(org, "lark-card")
    router = insert_router_agent!(org, project)
    connect_id = insert_lark_connect!(org, project)

    on_exit(fn ->
      Enum.each(saved, fn
        {{app, key}, nil} -> SystemsRuntime.delete_env(app, key)
        {{app, key}, value} -> SystemsRuntime.put_env(app, key, value)
      end)

      Cache.reset_all()
      BridgeForTeams.Repo.delete(org)
      CommaWeb.TestRepoSandbox.stop_owner(comma_owner)
    end)

    {:ok, project: project, router: router, connect_id: connect_id}
  end

  test "a Lark message the machine takes gets its card at once, then its steps, then the total time once answered",
       c do
    sock = setup_cmft_station!(c.project)
    {sock, _frame} = send_lark_message!(c, sock, "om_card_src", "查一下 Q4 渠道转化率和环比")

    # The card answers the message as soon as the machine took it.
    settle_receive({:lark_api, "POST", "/open-apis/im/v1/messages/om_card_src/reply", post})

    assert post["msg_type"] == "interactive"
    assert String.starts_with?(post["uuid"], "pc-")
    assert card_text(post) =~ "正在处理…"

    # The machine runs a web search on its own machine: the card names it.
    sock =
      draft!(sock, c, %{"status" => "working", "step" => %{"name" => "WebSearch", "id" => "t1"}})

    settle_receive({:lark_api, "PATCH", "/open-apis/im/v1/messages/om_card_1", patch})

    assert card_text(patch) =~ "搜索网页"
    refute card_text(patch) =~ "WebSearch"

    # The machine answers in the chat and ends its turn.
    {:push, {:text, ack}, sock} =
      StationSocket.handle_in(
        {Jason.encode!(%{
           "type" => "channel_outbound",
           "id" => "out_card_1",
           "thread_key" => "cmft:router:" <> c.project.id,
           "text" => "Q4 转化率 3.2%，环比 +0.4pt。"
         }), opcode: :text},
        sock
      )

    assert %{"ok" => true} = Jason.decode!(ack)

    settle_receive({:lark_api, "POST", "/open-apis/im/v1/messages/om_card_src/reply", reply})

    refute reply["msg_type"] == "interactive"

    _sock = draft!(sock, c, %{"status" => "idle"})

    settle_receive({:lark_api, "PATCH", "/open-apis/im/v1/messages/om_card_1", done})

    assert card_text(done) =~ ~r/已完成 · 用时 \d+秒 · 共 1 步/
    settle_after(30_000)
    refute_received {:lark_api, "DELETE", _, _}
  end

  test "a machine that stays silent in the chat collapses its card, never takes it back", c do
    sock = setup_cmft_station!(c.project)
    {sock, _frame} = send_lark_message!(c, sock, "om_quiet_src", "收到")

    settle_receive({:lark_api, "POST", "/open-apis/im/v1/messages/om_quiet_src/reply", _})
    sock = draft!(sock, c, %{"status" => "working"})
    _sock = draft!(sock, c, %{"status" => "idle"})

    done =
      settle_until(fn ->
        receive do
          {:lark_api, "PATCH", "/open-apis/im/v1/messages/om_card_1", body} ->
            if card_text(body) =~ "已完成", do: body
        after
          0 -> nil
        end
      end)

    assert card_text(done) =~ "已完成"
    refute_received {:lark_api, "DELETE", _, _}
  end

  test "a machine's working heartbeat keeps a long silent turn's card live", c do
    sock = setup_cmft_station!(c.project)
    {sock, _frame} = send_lark_message!(c, sock, "om_long_src", "把上季度的日志全部过一遍")

    settle_receive({:lark_api, "POST", "/open-apis/im/v1/messages/om_long_src/reply", _})

    sock =
      draft!(sock, c, %{"status" => "working", "step" => %{"name" => "Bash", "id" => "t1"}})

    # 25 minutes of tools without text, past the 10 minutes an unreported
    # turn's activity lasts: the station repeats `working` every 2 minutes.
    sock =
      Enum.reduce(1..12, sock, fn _beat, sock ->
        settle_after(2 * 60_000)
        draft!(sock, c, %{"status" => "working"})
      end)

    settle_after(60_000)
    refute_received {:lark_api, "DELETE", _, _}

    {:push, {:text, _ack}, sock} =
      StationSocket.handle_in(
        {Jason.encode!(%{
           "type" => "channel_outbound",
           "id" => "out_long_1",
           "thread_key" => "cmft:router:" <> c.project.id,
           "text" => "过完了，没有异常。"
         }), opcode: :text},
        sock
      )

    _sock = draft!(sock, c, %{"status" => "idle"})

    done =
      settle_until(fn ->
        receive do
          {:lark_api, "PATCH", "/open-apis/im/v1/messages/om_card_1", body} ->
            if card_text(body) =~ "已完成", do: body
        after
          0 -> nil
        end
      end)

    assert card_text(done) =~ ~r/已完成 · 用时 2[56]分/
    refute_received {:lark_api, "DELETE", _, _}
  end

  defp send_lark_message!(c, sock, message_id, text) do
    metadata = %{
      "provider" => "lark",
      "connect_id" => c.connect_id,
      "chat_id" => "oc_card",
      "chat_type" => "p2p",
      "message_id" => message_id,
      "user_id" => "ou_lin",
      "sender_type" => "user",
      "event_type" => "im.message.receive_v1"
    }

    source = "im_provider:lark:#{c.connect_id}:#{message_id}"

    assert {:ok, _} =
             SalixIM.ProviderConnects.enqueue_group_router_im_provider_message(
               c.project.salix_group_id,
               text,
               metadata,
               source,
               trusted_source_text: text
             )

    accept_inbound_frame!(sock)
  end

  defp draft!(sock, c, fields) do
    frame =
      Map.merge(
        %{
          "type" => "cmft_draft",
          "thread_key" => "cmft:router:" <> c.project.id,
          "project_id" => c.project.id,
          "agent_id" => c.router.salix_agent_id,
          "preview" => ""
        },
        fields
      )

    {:ok, sock} = StationSocket.handle_in({Jason.encode!(frame), opcode: :text}, sock)
    sock
  end

  defp card_text(body) do
    body["content"]
    |> Jason.decode!()
    |> get_in(["body", "elements"])
    |> Enum.map_join("\n", & &1["content"])
  end

  defp setup_cmft_station!(project) do
    {:ok, sbx} = Cmft.create_sandbox(project.id, %{"cloud_origin" => @origin})
    assert_received {:l4es_create, l4es_opts}
    enroll_token = l4es_opts[:secrets]["CMFT_ENROLL_TOKEN"]
    {pub, priv} = SystemsRuntime.Proc.generate_key(:eddsa, :ed25519)
    station_id = Base.encode16(pub, case: :lower)

    sig =
      SystemsRuntime.Proc.sign(
        :eddsa,
        :none,
        Signature.enroll_message(@origin, enroll_token, station_id),
        [priv, :ed25519]
      )
      |> Base.encode16(case: :lower)

    assert {:ok, _} =
             Stations.enroll(
               %{
                 "token" => enroll_token,
                 "station" => station_id,
                 "signature" => sig,
                 "version" => "0.3.0"
               },
               @origin
             )

    label = "lark-card-#{SystemsRuntime.Proc.unique_integer([:positive])}"
    {:ok, pool} = Cmft.create_pool(%{"name" => "Pool " <> label, "provider" => "anthropic"})

    {:ok, _acct} =
      Cmft.add_account(pool["id"], %{
        "label" => label,
        "auth_kind" => "api_key",
        "credential" => "sk-ant-" <> label,
        "sandbox_id" => sbx["id"]
      })

    {:ok, _} = Cmft.set_execution_mode(project.id, "cmft", force: true)

    {:push, _frames, sock} =
      StationSocket.init(%{station_id: station_id, version: "0.3.0", origin: @origin})

    sock
  end

  defp accept_inbound_frame!(sock) do
    {ref, pid, frame} =
      SystemsRuntime.Proc.receive do
        {:comma_station_channel_inbound, r, p, f} -> {r, p, f}
      end

    mon = SystemsRuntime.Proc.monitor(pid)

    {:push, {:text, _}, sock} =
      StationSocket.handle_info({:comma_station_channel_inbound, ref, pid, frame}, sock)

    {:ok, sock} =
      StationSocket.handle_in(
        {Jason.encode!(%{"type" => "channel_inbound_ack", "id" => frame["id"], "ok" => true}),
         opcode: :text},
        sock
      )

    # The dispatch commits the input once the ack reaches it.
    SystemsRuntime.Proc.receive do
      {:DOWN, ^mon, :process, ^pid, _reason} -> :ok
    end

    {sock, frame}
  end

  defp insert_lark_connect!(org, project) do
    connect_id = "lk_card_#{SystemsRuntime.Proc.unique_integer([:positive])}"
    now_ms = SystemsClock.system_time(:millisecond)

    {:ok, _} =
      SalixStore.CasRecord.create(
        SalixStore.Keys.ctl_im_connect(project.salix_group_id, connect_id),
        %{
          "tenant_id" => org.salix_tenant_id,
          "group_id" => project.salix_group_id,
          "connect_id" => connect_id,
          "provider" => "lark",
          "status" => "connected",
          "app_id" => "cli_lark_card",
          "app_secret" => "sec_lark_card",
          "tenant_access_token" => "t-lark-card",
          "created_at" => now_ms,
          "updated_at" => now_ms
        }
      )

    connect_id
  end

  defp insert_org!(slug) do
    {:ok, %{"tenant_id" => tenant_id}} = Salix.Control.Tenants.create(%{"name" => "Org #{slug}"})

    %Organization{}
    |> Organization.changeset(%{
      name: "Org #{slug}",
      slug: "#{slug}-#{SystemsRuntime.Proc.unique_integer([:positive])}",
      status: "active",
      billing_account_id: SystemsRuntime.Proc.uuid(),
      salix_tenant_id: tenant_id
    })
    |> BridgeForTeams.Repo.insert!()
  end

  defp insert_project!(org, slug) do
    {:ok, %{"group_id" => group_id}} =
      Salix.Control.Groups.create(%{"name" => "Swarm #{slug}"}, org.salix_tenant_id)

    %Project{}
    |> Project.changeset(%{
      org_id: org.id,
      name: "Swarm #{slug}",
      slug: "#{slug}-#{SystemsRuntime.Proc.unique_integer([:positive])}",
      status: "active",
      salix_group_id: group_id
    })
    |> BridgeForTeams.Repo.insert!()
  end

  defp insert_router_agent!(org, project) do
    {:ok, %{"agent_id" => agent_id}} =
      SalixAgent.AgentControl.create(
        %{"name" => "Router", "role" => "router", "group_id" => project.salix_group_id},
        org.salix_tenant_id
      )

    {:ok, _} =
      SalixStore.CasRecord.update(SalixStore.Keys.ctl_group(project.salix_group_id), fn group ->
        Map.put(group, "router_agent_id", agent_id)
      end)

    %Agent{}
    |> Agent.changeset(%{
      project_id: project.id,
      salix_agent_id: agent_id,
      name: "Router",
      role: "router"
    })
    |> BridgeForTeams.Repo.insert!()
  end
end
