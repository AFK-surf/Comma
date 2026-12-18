defmodule BridgeForTeamsWeb.OperatorChatTest do
  @moduledoc """
  An existing AI colleague in chat: a pause is reported only once its Group is
  marked, and a paused colleague's Router ignores inbound person messages.
  """
  use BridgeForTeamsWeb.DashboardCase, async: false

  use SystemsClock.Test,
    scope: ["Elixir.SalixStore", "Elixir.BridgeForTeamsWeb", "Elixir.BridgeForTeams"]

  alias BridgeForTeams.{Operators, Repo}
  alias BridgeForTeams.Salix.Erpc
  alias BridgeForTeams.Schema.Project
  alias BridgeForTeams.TestSupport.CanonicalAgentClient

  @connect "imc_colleague"

  defmodule UnavailableGroupMark do
    def get_group(_id), do: {:error, :unavailable}
    def update_group(_id, _tenant, _attrs), do: {:error, :unavailable}
  end

  defmodule InternalFeishuAppStore do
    @moduledoc false
    def get_feishu_tenant_app(_tenant_id),
      do: {:ok, %{"app_id" => "cli_ops_pause", "app_secret" => "ops-secret"}}
  end

  defmodule InternalFeishuAPI do
    @moduledoc false
    import Plug.Conn

    def init(opts), do: opts

    def call(%{request_path: "/open-apis/auth/v3/tenant_access_token/internal"} = conn, _opts),
      do: json(conn, %{"code" => 0, "tenant_access_token" => "ops-token"})

    def call(%{method: "GET", request_path: "/open-apis/im/v1/chats/" <> chat_id} = conn, _opts),
      do:
        json(conn, %{
          "code" => 0,
          "data" => %{"chat_id" => chat_id, "external" => false, "chat_mode" => "p2p"}
        })

    def call(
          %{method: "GET", request_path: "/open-apis/contact/v3/users/" <> open_id} = conn,
          _opts
        ) do
      json(conn, %{
        "code" => 0,
        "data" => %{
          "user" => %{
            "open_id" => open_id,
            "name" => "Lin",
            "status" => %{"is_activated" => true, "is_frozen" => false}
          }
        }
      })
    end

    def call(conn, _opts), do: send_resp(conn, 404, "")

    defp json(conn, body),
      do: conn |> put_resp_content_type("application/json") |> send_resp(200, Jason.encode!(body))
  end

  setup %{conn: conn} do
    %{user: owner, org: org} = register_and_log_in_user(%{conn: conn})
    group_context = SystemsRuntime.get_env(:salix_agent, :group_context_mod)
    SystemsRuntime.put_env(:salix_agent, :group_context_mod, Salix.Bindings.AgentGroupContext)

    on_exit(fn ->
      if group_context,
        do: SystemsRuntime.put_env(:salix_agent, :group_context_mod, group_context),
        else: SystemsRuntime.delete_env(:salix_agent, :group_context_mod)
    end)

    %{org: org, owner: owner}
  end

  test "a failed first Group mark fails closed instead of reporting paused", %{
    org: org,
    owner: owner
  } do
    {plain, upgraded} = upgraded_project!(org, owner)

    with_erpc(fn ->
      SystemsRuntime.put_env(:bridge_for_teams_core, :salix_client, UnavailableGroupMark)

      reason =
        try do
          BridgeForTeamsWeb.DashboardOperators.pause(org, owner, upgraded, %{"paused" => true})
        after
          SystemsRuntime.put_env(:bridge_for_teams_core, :salix_client, Erpc)
        end

      assert {:error, _, _, _, _} = reason
      {:ok, badge} = Operators.overview(org, Repo.get!(Project, plain.id), owner)

      intake =
        SalixIM.ProviderConnects.enqueue_group_router_im_provider_message(
          plain.salix_group_id,
          "Feishu message from Lin: hi",
          %{
            "provider" => "feishu",
            "connect_id" => @connect,
            "chat_type" => "p2p",
            "sender_open_id" => "ou_lin"
          },
          "om_pause_mark_unavailable"
        )

      refute {badge["operator"]["status"], intake} == {"paused", {:ok, :queued}}
    end)
  end

  test "a Swarm made an Operator and paused before its first row hears no person", %{
    org: org,
    owner: owner
  } do
    {plain, upgraded} = upgraded_project!(org, owner)

    with_erpc(fn ->
      {:ok, group} = Salix.Control.Groups.get(upgraded.salix_group_id)
      refute group["operator"]
      assert {:ok, %{"paused" => true}} = Operators.set_paused(org, upgraded, owner, true)
    end)

    assert {:ok, %{"operator" => true}} = Salix.Control.Groups.get(plain.salix_group_id)

    prev_feishu_api = SystemsRuntime.get_env(:salix_im, :feishu_api_base_url)
    prev_app_store = SystemsRuntime.get_env(:salix_im, :provider_app_store_mod)
    feishu_base = SalixIM.TestSupport.BanditServer.serve_shared_plug!(InternalFeishuAPI)
    SalixIM.Provider.Feishu.API.reset_token_cache()
    SystemsRuntime.put_env(:salix_im, :feishu_api_base_url, "#{feishu_base}/open-apis")
    SystemsRuntime.put_env(:salix_im, :provider_app_store_mod, InternalFeishuAppStore)

    on_exit(fn ->
      if prev_feishu_api,
        do: SystemsRuntime.put_env(:salix_im, :feishu_api_base_url, prev_feishu_api),
        else: SystemsRuntime.delete_env(:salix_im, :feishu_api_base_url)

      if prev_app_store,
        do: SystemsRuntime.put_env(:salix_im, :provider_app_store_mod, prev_app_store),
        else: SystemsRuntime.delete_env(:salix_im, :provider_app_store_mod)
    end)

    now = SystemsClock.system_time(:millisecond)

    {:ok, _} =
      SalixStore.CasRecord.create(
        SalixStore.Keys.ctl_im_connect(plain.salix_group_id, @connect),
        %{
          "tenant_id" => org.salix_tenant_id,
          "group_id" => plain.salix_group_id,
          "connect_id" => @connect,
          "provider" => "feishu",
          "app_id" => "cli_ops_pause",
          "tenant_key" => "tk_ops",
          "created_at" => now,
          "updated_at" => now
        }
      )

    assert {:error, {:ignored, :swarm_paused}} =
             SalixIM.ProviderConnects.enqueue_group_router_im_provider_message(
               plain.salix_group_id,
               "Feishu message from Lin:\nhi",
               %{
                 "provider" => "feishu",
                 "connect_id" => @connect,
                 "chat_id" => "oc_dm",
                 "chat_type" => "p2p",
                 "tenant_key" => "tk_ops",
                 "sender_tenant_key" => "tk_ops",
                 "sender_open_id" => "ou_lin"
               },
               "om_paused_upgrade"
             )
  end

  defp upgraded_project!(org, owner) do
    {:ok, plain} =
      BridgeForTeams.Projects.create_project(org.id, %{"name" => "Ops desk"},
        creator_user_id: owner.id
      )

    CanonicalAgentClient.drain()
    plain = Repo.get!(Project, plain.id)

    upgraded =
      with_erpc(fn ->
        plain
        |> Ecto.Changeset.change()
        |> Project.put_operator(%{
          "operator_role_template" => "custom",
          "operator_charter" => "Watch the ops desk.",
          "operator_lead_user_id" => owner.id
        })
        |> Repo.update!()
      end)

    {plain, upgraded}
  end

  defp with_erpc(fun) do
    previous = SystemsRuntime.get_env(:bridge_for_teams_core, :salix_client)
    SystemsRuntime.put_env(:bridge_for_teams_core, :salix_client, Erpc)
    try do: fun.(), after: SystemsRuntime.put_env(:bridge_for_teams_core, :salix_client, previous)
  end
end
