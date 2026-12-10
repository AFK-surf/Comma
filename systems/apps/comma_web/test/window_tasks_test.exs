defmodule CommaWeb.WindowTasksTest do
  use SystemsClock.Case, async: false

  alias Comma.{Accounts, Repo}
  alias Comma.Data.{Workspace, WorkspaceMembership}
  alias SalixStore.Ids

  setup do
    owner = CommaWeb.TestRepoSandbox.start_owner!(:transaction)
    on_exit(fn -> CommaWeb.TestRepoSandbox.stop_owner(owner) end)

    {owner_user, owner_session} = user!()
    {viewer, viewer_session} = user!()
    workspace = workspace!(owner_user)
    member!(workspace, viewer, "viewer")

    server =
      start_supervised!(
        {Bandit, plug: CommaWeb.Router, ip: {127, 0, 0, 1}, port: 0, startup_log: false}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(server)

    %{
      url: "http://127.0.0.1:#{port}/v1/comma/workspaces/#{workspace.id}/tasks",
      workspace: workspace,
      owner_user: owner_user,
      owner: owner_session,
      viewer: viewer_session
    }
  end

  test "a read-only member starts no Task, and a start needs its words, a request id and a model it can name",
       ctx do
    body = %{
      "text" => "fix the build",
      "client_request_id" => "k1",
      "model" => %{"id" => "claude-opus-5-5"}
    }

    assert %{status: 401} = Req.post!(ctx.url, json: body, retry: false)
    assert %{status: 403} = post(ctx.url, ctx.viewer, body)

    assert %{status: 400, body: %{"message" => "text is required"}} =
             post(ctx.url, ctx.owner, Map.put(body, "text", " "))

    assert %{status: 400, body: %{"message" => "client_request_id is required"}} =
             post(ctx.url, ctx.owner, Map.delete(body, "client_request_id"))

    assert %{status: 400, body: %{"message" => "model must name a catalog model id"}} =
             post(ctx.url, ctx.owner, Map.put(body, "model", "claude-opus-5-5"))

    assert %{status: 400} =
             post(
               ctx.url,
               ctx.owner,
               Map.put(body, "model", %{"id" => "claude-opus-5-5", "effort" => 3})
             )

    assert %{status: 400, body: %{"error" => "bad_request"}} =
             post(ctx.url, ctx.owner, Map.put(body, "runs_on", %{"kind" => "sandbox"}))

    assert %{status: 400, body: %{"error" => "bad_request"}} =
             post(
               ctx.url,
               ctx.owner,
               Map.put(body, "runs_on", %{"kind" => "station", "device_id" => " "})
             )

    # A Monoid workspace's station is named by a non-empty id, and nothing else rides along.
    for station <- [" ", 7, String.duplicate("s", 257)] do
      assert %{status: 400, body: %{"error" => "bad_request"}} =
               post(
                 ctx.url,
                 ctx.owner,
                 body
                 |> Map.delete("model")
                 |> Map.put("runs_on", %{
                   "kind" => "station",
                   "device_id" => "dev_1",
                   "station" => station
                 })
               )
    end

    assert %{status: 400, body: %{"error" => "bad_request"}} =
             post(
               ctx.url,
               ctx.owner,
               body
               |> Map.delete("model")
               |> Map.put("runs_on", %{
                 "kind" => "station",
                 "device_id" => "dev_1",
                 "station" => "st_1",
                 "extra" => true
               })
             )

    # Catalog model is mutually exclusive with station runs_on.
    assert %{status: 400, body: %{"error" => "bad_request"}} =
             post(
               ctx.url,
               ctx.owner,
               Map.put(body, "runs_on", %{"kind" => "station", "device_id" => "dev_1"})
             )

    assert %{status: 400, body: %{"error" => "bad_request"}} =
             post(
               ctx.url,
               ctx.owner,
               body
               |> Map.put("runs_on", %{"kind" => "station", "device_id" => "dev_1"})
               |> Map.put("model", %{"kind" => "runtime", "provider" => ""})
             )
  end

  test "station runs_on rejects devices outside the group, non-stillfail devices, and offline Monoid workspaces",
       ctx do
    other_owner = elem(user!(), 0)
    other_ws = workspace!(other_owner)

    other_stillfail =
      connect_device!(other_ws, "dev-other-stillfail", %{"device_kind" => "stillfail"})

    normal_station =
      connect_device!(ctx.workspace, "dev-normal-station", %{"device_kind" => "desktop"})

    {offline_stillfail, offline_run} =
      connect_device_run!(ctx.workspace, "dev-offline-stillfail", %{"device_kind" => "stillfail"})

    {:ok, _} = SalixEnv.Registry.mark_disconnected(offline_run)

    base = %{"text" => "run on monoid", "client_request_id" => "k-monoid-1"}

    # Device in another group is refused.
    assert %{status: 409, body: %{"error" => "refused"}} =
             post(
               ctx.url,
               ctx.owner,
               Map.put(base, "runs_on", %{"kind" => "station", "device_id" => other_stillfail})
             )

    # Non-stillfail device in the same group is refused, with or without a station named.
    for runs_on <- [
          %{"kind" => "station", "device_id" => normal_station},
          %{"kind" => "station", "device_id" => normal_station, "station" => "st_1"}
        ] do
      assert %{status: 409, body: %{"error" => "refused"}} =
               post(ctx.url, ctx.owner, Map.put(base, "runs_on", runs_on))
    end

    # Offline stillfail device returns 409 machine_offline, whichever of its stations is named.
    assert %{status: 409, body: %{"error" => "machine_offline", "message" => message}} =
             post(
               ctx.url,
               ctx.owner,
               Map.put(base, "runs_on", %{
                 "kind" => "station",
                 "device_id" => offline_stillfail,
                 "station" => "st_1"
               })
             )

    assert is_binary(message) and message != ""
  end

  test "work_device names only the caller's own connected computer, for a Task in the cloud",
       ctx do
    {member, member_session} = user!()
    member!(ctx.workspace, member, "member")
    owner_id = ctx.owner_user["id"]

    others =
      connect_device!(ctx.workspace, "dev-others-mac", %{
        "device_kind" => "desktop",
        "owner_user_id" => member["id"]
      })

    unowned = connect_device!(ctx.workspace, "dev-cloud-vm", %{"device_kind" => "desktop"})

    {offline, offline_run} =
      connect_device_run!(ctx.workspace, "dev-own-offline", %{
        "device_kind" => "desktop",
        "owner_user_id" => owner_id
      })

    {:ok, _} = SalixEnv.Registry.mark_disconnected(offline_run)

    base = %{"text" => "open my folder", "client_request_id" => "k-work-device-1"}
    at = &Map.put(base, "work_device", %{"device_id" => &1})

    # Another member's computer and a computer nobody owns are refused.
    for device <- [others, unowned, "dev-unknown"] do
      assert %{status: 409, body: %{"error" => "refused"}} =
               post(ctx.url, ctx.owner, at.(device))
    end

    # Their owner gets past this check (on to the Group, which this test does not make).
    refute match?(
             %{status: 409, body: %{"error" => "refused"}},
             post(ctx.url, member_session, at.(others))
           )

    assert %{status: 409, body: %{"error" => "machine_offline"}} =
             post(ctx.url, ctx.owner, at.(offline))

    # A Task on a station is not a cloud Task: it takes no work device.
    assert %{status: 400, body: %{"error" => "bad_request"}} =
             post(
               ctx.url,
               ctx.owner,
               base
               |> Map.put("runs_on", %{"kind" => "station", "device_id" => "dev_1"})
               |> Map.put("work_device", %{"device_id" => offline})
             )

    assert %{status: 400, body: %{"error" => "bad_request"}} =
             post(
               ctx.url,
               ctx.owner,
               Map.put(base, "work_device", %{"device_id" => " ", "x" => 1})
             )
  end

  defp connect_device!(workspace, prefix, meta) do
    workspace |> connect_device_run!(prefix, meta) |> elem(0)
  end

  defp connect_device_run!(workspace, prefix, meta) do
    device_id = "#{prefix}-#{SystemsRuntime.Proc.unique_integer([:positive])}"
    transport_id = "tr-#{SystemsRuntime.Proc.unique_integer([:positive])}"

    {:ok, ^transport_id, record} =
      SalixEnv.Registry.connect(
        "test-node",
        %{
          "tenant_id" => workspace.salix_tenant_id,
          "group_id" => workspace.salix_group_id,
          "device_id" => device_id,
          "connector_id" => "conn-" <> transport_id,
          "name" => "Monoid"
        },
        transport_id: transport_id
      )

    {:ok, _} = SalixEnv.Registry.update_meta(record["connector_run_id"], &Map.merge(&1, meta))
    {device_id, record["connector_run_id"]}
  end

  defp user! do
    {:ok, user} =
      Accounts.create_user(%{
        "email" => "window-task-#{SystemsRuntime.Proc.unique_integer([:positive])}@example.test"
      })

    {:ok, session} =
      Accounts.create_session(user["id"], client_kind: "ios", client_platform: "ios")

    {user, session}
  end

  defp workspace!(user) do
    tenant = Ids.new_tenant_id()
    group = Ids.new_group_id(tenant)

    workspace =
      Repo.insert!(%Workspace{
        id: "wsp_window_task_#{SystemsRuntime.Proc.unique_integer([:positive])}",
        owner_user_id: user["id"],
        salix_tenant_id: tenant,
        salix_group_id: group,
        group_generation: "window-task-test",
        salix_router_agent_id: Ids.new_agent_id(group),
        salix_worker_agent_id: Ids.new_agent_id(group),
        billing_owner_id: "window-task-test",
        name: "Window team",
        status: "active"
      })

    member!(workspace, user, "owner")
    workspace
  end

  defp member!(workspace, user, role) do
    Repo.insert!(%WorkspaceMembership{
      workspace_id: workspace.id,
      user_id: user["id"],
      role: role,
      status: "active"
    })
  end

  defp auth(session), do: [{"authorization", "Bearer " <> session["token"]}]

  defp post(url, session, body),
    do: Req.post!(url, json: body, headers: auth(session), retry: false)
end
