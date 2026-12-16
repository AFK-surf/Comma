defmodule BridgeForTeamsWeb.DashboardAPIMemberImPolicyTest do
  use BridgeForTeamsWeb.DashboardCase, async: false

  use SystemsClock.Test,
    scope: ["Elixir.SalixStore", "Elixir.BridgeForTeamsWeb", "Elixir.BridgeForTeams"]

  alias BridgeForTeams.{Memberships, Observability}

  setup %{conn: conn} do
    owner = user_fixture(%{email: "owner-policy@example.com"})
    org = org_fixture()
    {:ok, _} = Memberships.put_org_member(org.id, owner.id, "owner")
    %{conn: log_in_user(conn, owner), org: org, owner: owner}
  end

  test "owner can read and toggle standing_memory_enabled without polluting IM capabilities", %{
    conn: conn,
    org: org
  } do
    path = "/dashboard/api/v1/orgs/#{org.slug}/settings/member-im-policy"

    assert %{
             "standing_memory_enabled" => false,
             "disabled_personal_im_capabilities" => []
           } =
             conn
             |> put(path, %{"standing_memory_enabled" => false})
             |> json_response(200)
             |> Map.fetch!("data")

    assert %{
             "standing_memory_enabled" => false,
             "disabled_personal_im_capabilities" => []
           } = conn |> get(path) |> json_response(200) |> Map.fetch!("data")
  end

  test "owner and admin read and update member-im-policy; regular member gets 403", %{
    conn: conn,
    org: org
  } do
    path = "/dashboard/api/v1/orgs/#{org.slug}/settings/member-im-policy"

    admin = user_fixture(%{email: "admin-policy@example.com"})
    {:ok, _} = Memberships.put_org_member(org.id, admin.id, "admin")
    admin_conn = log_in_user(build_conn(), admin)

    member = user_fixture(%{email: "member-policy@example.com"})
    {:ok, _} = Memberships.put_org_member(org.id, member.id, "member")
    member_conn = log_in_user(build_conn(), member)

    assert %{
             "require_directory_email_match" => false,
             "personal_im_attribution_suffix" => false,
             "standing_memory_enabled" => true
           } = conn |> get(path) |> json_response(200) |> Map.fetch!("data")

    assert %{
             "require_directory_email_match" => false,
             "personal_im_attribution_suffix" => false
           } = admin_conn |> get(path) |> json_response(200) |> Map.fetch!("data")

    assert %{"error" => %{"code" => "forbidden"}} =
             member_conn |> get(path) |> json_response(403)

    assert %{"error" => %{"code" => "forbidden"}} =
             member_conn
             |> put(path, %{"require_directory_email_match" => true})
             |> json_response(403)

    assert %{
             "require_directory_email_match" => true,
             "personal_im_attribution_suffix" => false
           } =
             conn
             |> put(path, %{"require_directory_email_match" => true})
             |> json_response(200)
             |> Map.fetch!("data")

    assert %{
             "require_directory_email_match" => true,
             "personal_im_attribution_suffix" => true
           } =
             admin_conn
             |> put(path, %{"personal_im_attribution_suffix" => true})
             |> json_response(200)
             |> Map.fetch!("data")

    assert %{"error" => %{"code" => "invalid_policy"}} =
             conn
             |> put(path, %{"personal_im_attribution_suffix" => "nope"})
             |> json_response(422)

    assert length(
             Observability.list_audit_logs(org.id,
               action: "org.member_im_policy.updated",
               result: "ok"
             )
           ) == 2

    assert [_denied] =
             Observability.list_audit_logs(org.id,
               action: "org.member_im_policy.updated",
               result: "denied"
             )
  end

  defmodule FakeHealthSalixClient do
    def oauth_app_health(tenant_id, provider, opts) do
      if pid = :persistent_term.get({__MODULE__, :test_pid}, nil) do
        send(pid, {:health_called, tenant_id, provider, opts})
      end

      {:ok,
       %{
         "provider" => provider,
         "configured" => provider == "feishu",
         "probe_status" => if(provider == "feishu", do: "ok", else: "not_configured"),
         "client_id" => if(provider == "feishu", do: "cli_org_feishu", else: nil),
         "all_ok" => provider == "feishu",
         "capabilities" => [],
         "directory_lookup" => nil,
         "missing_batch_import_json" => nil
       }}
    end
  end

  test "updates disabled_personal_im_capabilities and serves on-demand health check for owner/admin",
       %{
         conn: conn,
         org: org
       } do
    path = "/dashboard/api/v1/orgs/#{org.slug}/settings/member-im-policy"
    health_path = path <> "/health"

    member = user_fixture(%{email: "member-health@example.com"})
    {:ok, _} = Memberships.put_org_member(org.id, member.id, "member")
    member_conn = log_in_user(build_conn(), member)

    assert %{
             "disabled_personal_im_capabilities" => ["docs_write", "im_speak"]
           } =
             conn
             |> put(path, %{"disabled_personal_im_capabilities" => ["im_speak", "docs_write"]})
             |> json_response(200)
             |> Map.fetch!("data")

    assert %{"error" => %{"code" => "invalid_policy"}} =
             conn
             |> put(path, %{"disabled_personal_im_capabilities" => ["bogus_cap"]})
             |> json_response(422)

    prev_client = SystemsRuntime.get_env(:bridge_for_teams_core, :salix_client)
    :persistent_term.put({FakeHealthSalixClient, :test_pid}, self())
    SystemsRuntime.put_env(:bridge_for_teams_core, :salix_client, FakeHealthSalixClient)

    on_exit(fn ->
      :persistent_term.erase({FakeHealthSalixClient, :test_pid})

      if is_nil(prev_client),
        do: SystemsRuntime.delete_env(:bridge_for_teams_core, :salix_client),
        else: SystemsRuntime.put_env(:bridge_for_teams_core, :salix_client, prev_client)
    end)

    assert %{"error" => %{"code" => "forbidden"}} =
             member_conn |> get(health_path) |> json_response(403)

    assert %{
             "providers" => [
               %{"provider" => "feishu", "probe_status" => "ok"},
               %{"provider" => "lark", "probe_status" => "not_configured"}
             ]
           } =
             conn |> get(health_path) |> json_response(200) |> Map.fetch!("data")

    assert_received {:health_called, _, "feishu", opts_f}
    assert opts_f[:refresh] == false
    assert opts_f[:disabled_capabilities] == ["docs_write", "im_speak"]
    assert_received {:health_called, _, "lark", _}

    assert %{"providers" => [%{"provider" => "feishu"}]} =
             conn
             |> get(health_path <> "?provider=feishu&refresh=true")
             |> json_response(200)
             |> Map.fetch!("data")

    assert_received {:health_called, _, "feishu", opts_r}
    assert opts_r[:refresh] == true

    assert %{"error" => %{"code" => "invalid_provider"}} =
             conn |> get(health_path <> "?provider=slack") |> json_response(400)
  end
end
