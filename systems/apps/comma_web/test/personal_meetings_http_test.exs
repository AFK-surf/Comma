defmodule CommaWeb.PersonalMeetingsHttpTest do
  use Comma.DataCase, async: false
  import Plug.Test
  import Plug.Conn

  alias Comma.{Accounts, Repo}
  alias Comma.Data.{Workspace, WorkspaceMembership}
  alias SalixStore.Ids

  defmodule FakeSalixClient do
    use Agent

    def start_link(_opts) do
      Agent.start_link(fn -> %{join_result: nil} end, name: __MODULE__)
    end

    def set_join_result(result),
      do: Agent.update(__MODULE__, &Map.put(&1, :join_result, result))

    def resolve_workspace_scope(workspace), do: {:ok, workspace}

    def join_personal_meeting(_workspace, _user, params) do
      case Agent.get(__MODULE__, & &1.join_result) do
        nil ->
          {:ok,
           %{
             "meeting_id" => "mtg-http-1",
             "task_id" => "cnv1_task_1",
             "status" => "joining",
             "provider" => "comma",
             "bot_name" => params["bot_name"],
             "meet_url" => params["meet_url"]
           }}

        override ->
          override
      end
    end

    def leave_personal_meeting(_workspace, meeting_id) do
      {:ok, %{"meeting_id" => meeting_id, "status" => "leaving"}}
    end

    def list_personal_meetings(_workspace, opts) do
      {:ok,
       %{
         "meetings" => [
           %{
             "meeting_id" => "mtg-http-1",
             "title" => "Design Sync",
             "status" => "active",
             "provider" => "comma",
             "task_id" => "cnv1_task_1"
           }
         ],
         "status_filter" => opts[:status]
       }}
    end
  end

  setup do
    prev_client = SystemsRuntime.get_env(:comma_core, :salix_client)
    SystemsRuntime.put_env(:comma_core, :salix_client, FakeSalixClient)
    start_supervised!(FakeSalixClient)

    on_exit(fn ->
      SystemsRuntime.put_env(:comma_core, :salix_client, prev_client)
    end)

    {:ok, user} =
      Accounts.create_user(%{
        "email" => "lin-http-#{SystemsRuntime.Proc.unique_integer([:positive])}@example.test",
        "name" => "Lin",
        "locale" => "en"
      })

    {:ok, session} =
      Accounts.create_session(user["id"], client_kind: "web", client_platform: "macos")

    personal = insert_workspace(user["id"], "standard")
    team = insert_workspace(user["id"], "team")

    %{token: session["token"], personal: personal, team: team}
  end

  test "GET/PUT settings, POST join/leave, and GET list work on personal workspaces",
       %{token: token, personal: personal} do
    group_id = personal.salix_group_id

    conn = request(:get, "/v1/comma/groups/#{group_id}/personal-meetings/settings", token)
    assert conn.status == 200
    body = Jason.decode!(conn.resp_body)
    assert body["enabled"] == false
    assert body["effective_bot_name"] == "Lin's Comma"
    assert body["revision"] == 0

    conn =
      request(:post, "/v1/comma/groups/#{group_id}/personal-meetings/join", token, %{
        "meet_url" => "https://meet.google.com/abc-defg-hij",
        "title" => "Design Sync"
      })

    assert conn.status == 403
    assert Jason.decode!(conn.resp_body)["error"] == "personal_meeting_bot_disabled"

    conn =
      request(:put, "/v1/comma/groups/#{group_id}/personal-meetings/settings", token, %{
        "enabled" => true,
        "bot_name" => "Lin Notetaker",
        "caption_language" => "en-US",
        "retain_audio" => false,
        "revision" => 0
      })

    assert conn.status == 200
    saved = Jason.decode!(conn.resp_body)
    assert saved["enabled"] == true
    assert saved["bot_name"] == "Lin Notetaker"
    assert saved["revision"] == 1

    conn =
      request(:put, "/v1/comma/groups/#{group_id}/personal-meetings/settings", token, %{
        "bot_name" => "Stale",
        "revision" => 0
      })

    assert conn.status == 409

    conn =
      request(:post, "/v1/comma/groups/#{group_id}/personal-meetings/join", token, %{
        "meet_url" => "https://meet.google.com/abc-defg-hij",
        "title" => "Design Sync"
      })

    assert conn.status == 200
    joined = Jason.decode!(conn.resp_body)
    assert joined["meeting_id"] == "mtg-http-1"
    assert joined["bot_name"] == "Lin Notetaker"

    conn = request(:get, "/v1/comma/groups/#{group_id}/personal-meetings?status=active", token)
    assert conn.status == 200
    listed = Jason.decode!(conn.resp_body)
    assert [%{"meeting_id" => "mtg-http-1"}] = listed["meetings"]

    conn =
      request(
        :post,
        "/v1/comma/groups/#{group_id}/personal-meetings/mtg-http-1/leave",
        token,
        %{}
      )

    assert conn.status == 200
    assert %{"status" => "leaving"} = Jason.decode!(conn.resp_body)
  end

  test "returns 403 on team workspace and 429 on concurrency limit",
       %{token: token, personal: personal, team: team} do
    conn =
      request(:get, "/v1/comma/groups/#{team.salix_group_id}/personal-meetings/settings", token)

    assert conn.status == 403

    conn =
      request(
        :put,
        "/v1/comma/groups/#{personal.salix_group_id}/personal-meetings/settings",
        token,
        %{"enabled" => true}
      )

    assert conn.status == 200

    FakeSalixClient.set_join_result({:error, :personal_meeting_concurrency_limit})

    conn =
      request(
        :post,
        "/v1/comma/groups/#{personal.salix_group_id}/personal-meetings/join",
        token,
        %{"meet_url" => "https://meet.google.com/abc-defg-hij"}
      )

    assert conn.status == 429
    assert Jason.decode!(conn.resp_body)["error"] == "personal_meeting_concurrency_limit"
  end

  defp request(method, path, token, body \\ nil) do
    conn =
      case body do
        nil ->
          conn(method, path)

        map ->
          conn(method, path, Jason.encode!(map))
          |> put_req_header("content-type", "application/json")
      end

    conn
    |> put_req_header("authorization", "Bearer " <> token)
    |> CommaWeb.Router.call(CommaWeb.Router.init([]))
  end

  defp insert_workspace(user_id, kind) do
    tenant = Ids.new_tenant_id()
    group = Ids.new_group_id(tenant)

    ws =
      Repo.insert!(%Workspace{
        id: "wsp_pmh_#{kind}_#{SystemsRuntime.Proc.unique_integer([:positive])}",
        owner_user_id: user_id,
        kind: kind,
        org_id:
          if(kind == "team", do: "org_pmh_#{SystemsRuntime.Proc.unique_integer([:positive])}"),
        salix_tenant_id: tenant,
        salix_group_id: group,
        group_generation: "pmh-test",
        salix_router_agent_id: Ids.new_agent_id(group),
        salix_worker_agent_id: if(kind == "guest", do: nil, else: Ids.new_agent_id(group)),
        billing_owner_id: "pmh-test",
        name: "PM HTTP #{kind}",
        status: "active"
      })

    Repo.insert!(%WorkspaceMembership{
      workspace_id: ws.id,
      user_id: user_id,
      role: "owner",
      status: "active"
    })

    ws
  end
end
