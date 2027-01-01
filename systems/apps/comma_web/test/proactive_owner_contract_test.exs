defmodule CommaWeb.ProactiveOwnerContractTest do
  @moduledoc """
  Cross-consumer contract test (T3) for owner station-row visibility and
  fail-closed isolation.

  Verifies end-to-end against real database rows that personal `still.fail`
  chats and owned Comma station Tasks flow through `ProactiveOwner` into both
  `MemberPortrait` and `ProactiveResearch`, survive high-volume teammate rows
  exceeding the query limit, stay strictly isolated from teammate/other-group/
  revoked/nil-creator rows and shared/team workspace aliases, keep
  `StationTaskIndex.list_for_members/1` Comma-only for client lists, and report
  explicit errors instead of silent empty lists on lookup failure.
  """

  use SystemsClock.Case, async: false

  import Comma.WorkspaceTestSupport

  alias Comma.{Accounts, Repo}
  alias Comma.Data.RecommendationProfile
  alias CommaWeb.{HomeMail, MemberPortrait, ProactiveOwner, ProactiveResearch}
  alias SalixStore.{StationTaskIndex, Stations, StillfailStations}

  setup_all do
    unless SystemsRuntime.Proc.whereis(BillingCore.Repo), do: start_supervised!(BillingCore.Repo)
    Ecto.Adapters.SQL.Sandbox.mode(BillingCore.Repo, :manual)
    :ok
  end

  setup do
    comma_owner = CommaWeb.TestRepoSandbox.start_owner!(:transaction)
    billing_owner = Ecto.Adapters.SQL.Sandbox.start_owner!(BillingCore.Repo, shared: true)

    on_exit(fn ->
      CommaWeb.TestRepoSandbox.stop_owner(comma_owner)
      Ecto.Adapters.SQL.Sandbox.stop_owner(billing_owner)
    end)

    if SystemsRuntime.Proc.whereis(SalixStore.S3.Fake),
      do: SalixStore.S3.Fake.reset(),
      else: start_supervised!(SalixStore.S3.Fake)

    {:ok, owner} =
      Accounts.create_user(%{
        "email" => "owner-#{SystemsRuntime.Proc.unique_integer([:positive])}@comma.test"
      })

    {:ok, other_user} =
      Accounts.create_user(%{
        "email" => "other-#{SystemsRuntime.Proc.unique_integer([:positive])}@comma.test"
      })

    workspace = create_ready_workspace!(owner, %{"name" => "Owner Contract Test"})
    other_ws = create_ready_workspace!(other_user, %{"name" => "Other Group Workspace"})

    {:ok, workspace, ctx, _home} =
      HomeMail.context(owner, %{}, workspace["default_group_id"])

    profile =
      Repo.insert!(%RecommendationProfile{
        workspace_id: workspace["id"],
        user_id: owner["id"]
      })

    %{
      owner: owner,
      other_user: other_user,
      workspace: workspace,
      other_ws: other_ws,
      ctx: ctx,
      profile: profile
    }
  end

  test "personal still.fail and owned Comma rows flow to Portrait and Research while isolating teammates, revoked stations, and client lists",
       c do
    now = SystemsClock.system_time(:millisecond)
    group_id = c.ctx.group_id
    tenant_id = c.ctx.tenant_id
    other_group = c.other_ws["default_group_id"]
    other_tenant = c.other_ws["salix_tenant_id"]

    # 1. Active Comma station in owner's group
    comma_st_id =
      SystemsRuntime.Proc.unique_integer([:positive])
      |> Integer.to_string(16)
      |> String.downcase()
      |> String.pad_leading(64, "0")

    {:ok, comma_st, nil} = Stations.admit(tenant_id, group_id, comma_st_id)

    assert {:ok, _} =
             StationTaskIndex.apply_page(comma_st, "dev_comma_main", %{
               "epoch" => "e1",
               "since" => 0,
               "reset" => true,
               "rows" => [
                 task_row("comma-own", 1, "Comma Build Pipeline", c.owner["email"], now - 60_000,
                   note: "Release automation"
                 ),
                 task_row(
                   "comma-peer",
                   2,
                   "Teammate Secret Comma Task",
                   "peer@co.test",
                   now + 90_000,
                   note: "Do not leak"
                 )
               ]
             })

    # 2. Bound personal still.fail station with distinct personal email alias
    {:ok, bound_token} =
      SalixEnv.ConnectorTokens.create_group_connector_token(group_id, tenant_id, %{
        "meta" => %{"surface" => "comma", "device_kind" => "stillfail"}
      })

    {:ok, _transport, _device} =
      SalixEnv.Registry.connect(
        to_string(node()),
        %{
          "tenant_id" => tenant_id,
          "group_id" => group_id,
          "device_id" => bound_token["device_id"],
          "connector_id" => bound_token["connector_id"],
          "capabilities" => %{
            "tasks" => 2,
            "stillfail_owner_email" => "  Personal-Alias@Stillfail.Test "
          }
        },
        connection_generation: 0,
        credential_generation: bound_token["credential_generation"],
        transport_id: "t3-bound-#{SystemsRuntime.Proc.unique_integer([:positive])}"
      )

    bound_device = bound_token["device_id"]
    {:ok, sf_bound} = StillfailStations.ensure(tenant_id, group_id, bound_device)

    # Seed 25 newer teammate rows (> MemberPortrait's 20-row limit) to prove SQL pushdown.
    peer_flood =
      for i <- 1..25 do
        task_row(
          "sf-peer-#{i}",
          i,
          "Colleague Flood Chat #{i}",
          "colleague@co.test",
          now + 10_000 + i * 100,
          url: "https://still.fail/c/peer-#{i}"
        )
      end

    owner_sf_rows = [
      task_row(
        "sf-live2d",
        101,
        "V3.1 Live2D Route B Workflow",
        "personal-alias@stillfail.test",
        now - 30_000,
        note: "Nano Banana 3 61-layer rig",
        url: "https://still.fail/c/sf-live2d"
      ),
      task_row(
        "sf-direct",
        102,
        "Direct Email Stillfail Chat",
        c.owner["email"],
        now - 40_000,
        note: "Direct email ownership",
        url: "https://still.fail/c/sf-direct"
      ),
      task_row(
        "sf-nil",
        103,
        "Anonymous Unowned Chat",
        nil,
        now + 80_000,
        url: "https://still.fail/c/sf-nil"
      )
    ]

    assert {:ok, _} =
             StationTaskIndex.apply_page(sf_bound, bound_device, %{
               "epoch" => "e1",
               "since" => 0,
               "reset" => true,
               "rows" => peer_flood ++ owner_sf_rows
             })

    # 3. Revoked still.fail station owned by owner (must NOT appear after removal)
    revoked_device = "dev_revoked_#{SystemsRuntime.Proc.unique_integer([:positive])}"
    {:ok, sf_revoked} = StillfailStations.ensure(tenant_id, group_id, revoked_device)

    assert {:ok, _} =
             StationTaskIndex.apply_page(sf_revoked, revoked_device, %{
               "epoch" => "e1",
               "since" => 0,
               "reset" => true,
               "rows" => [
                 task_row(
                   "sf-revoked",
                   1,
                   "Revoked Station Chat",
                   c.owner["email"],
                   now + 70_000,
                   url: "https://still.fail/c/sf-revoked"
                 )
               ]
             })

    assert :ok = StillfailStations.remove(revoked_device)

    # 4. Another group's still.fail station with owner's email (must NOT cross groups)
    other_device = "dev_other_grp_#{SystemsRuntime.Proc.unique_integer([:positive])}"
    {:ok, sf_other} = StillfailStations.ensure(other_tenant, other_group, other_device)

    assert {:ok, _} =
             StationTaskIndex.apply_page(sf_other, other_device, %{
               "epoch" => "e1",
               "since" => 0,
               "reset" => true,
               "rows" => [
                 task_row(
                   "sf-other-group",
                   1,
                   "Other Group Leak Chat",
                   c.owner["email"],
                   now + 75_000,
                   url: "https://still.fail/c/sf-other-group"
                 )
               ]
             })

    # Assert 1: ProactiveOwner returns exact owned rows (surviving 25 newer colleague rows).
    assert {:ok, owner_rows} =
             ProactiveOwner.owner_station_rows_result(group_id, c.owner["id"], 20, c.workspace)

    assert Enum.map(owner_rows, & &1.thread) == ["sf-live2d", "sf-direct", "comma-own"]

    for n <- 1..2 do
      {:ok, _} =
        SalixIM.ConversationServer.create_group_conversation(group_id, %{
          "kind" => "agent_task",
          "title" => "Owner build #{n}",
          "owner_user_id" => c.owner["id"],
          "created_by_agent_id" => c.ctx.agent_id
        })
    end

    # Assert 2: MemberPortrait consumer sees personal still.fail & Comma rows, zero leaks.
    portrait_tasks = MemberPortrait.recent_tasks(group_id, c.owner["id"], c.workspace)

    assert [
             %{"source" => "comma_task"},
             %{"source" => "station_task"},
             %{"source" => "comma_task"} | _
           ] = portrait_tasks

    portrait_titles = Enum.map(portrait_tasks, & &1["title"])
    assert "V3.1 Live2D Route B Workflow" in portrait_titles
    assert "Direct Email Stillfail Chat" in portrait_titles
    assert "Comma Build Pipeline" in portrait_titles
    refute Enum.any?(portrait_titles, &String.contains?(&1, "Colleague Flood"))
    refute "Teammate Secret Comma Task" in portrait_titles
    refute "Anonymous Unowned Chat" in portrait_titles
    refute "Revoked Station Chat" in portrait_titles
    refute "Other Group Leak Chat" in portrait_titles

    # Assert 3: ProactiveResearch & ProactiveOwnerContext see personal still.fail chats & expose ok status.
    owner_ctx =
      CommaWeb.ProactiveOwnerContext.load(
        c.workspace,
        c.ctx,
        "conv_home_t3",
        c.profile,
        %{"metadata" => %{}},
        SystemsClock.utc_now()
      )

    assert owner_ctx.personal? == true
    assert owner_ctx.status.station_tasks == {:ok, 3}
    assert {:ok, _} = owner_ctx.status.pool
    assert is_map(CommaWeb.ProactiveOwnerContext.to_pipeline_ctx(owner_ctx, []))

    snap = owner_ctx.research_snapshot
    assert snap.station_docs_status == {:ok, 3}
    research_titles = Enum.map(snap.station_docs, & &1["title"])
    assert "V3.1 Live2D Route B Workflow" in research_titles
    assert "Direct Email Stillfail Chat" in research_titles
    assert "Comma Build Pipeline" in research_titles
    refute Enum.any?(research_titles, &String.contains?(&1, "Colleague Flood"))
    refute "Revoked Station Chat" in research_titles
    refute "Other Group Leak Chat" in research_titles

    env = ProactiveResearch.from_runtime(c.workspace, c.ctx, c.profile, nil, snap)
    [pool_res] = ProactiveResearch.run([%{"source" => "pool", "query" => "Live2D Route B"}], env)
    assert Enum.any?(pool_res["matches"], &(&1["title"] == "V3.1 Live2D Route B Workflow"))

    # Assert 4: Single-owner team workspace and multi-member shared workspace deny device aliases.
    team_ws = Map.put(c.workspace, "kind", "team")

    shared_ws =
      Map.put(c.workspace, "members", [
        %{"user_id" => c.owner["id"]},
        %{"user_id" => c.other_user["id"]}
      ])

    assert {:ok, team_rows} =
             ProactiveOwner.owner_station_rows_result(group_id, c.owner["id"], 20, team_ws)

    assert Enum.map(team_rows, & &1.thread) == ["sf-direct", "comma-own"]

    assert {:ok, shared_rows} =
             ProactiveOwner.owner_station_rows_result(group_id, c.owner["id"], 20, shared_ws)

    assert Enum.map(shared_rows, & &1.thread) == ["sf-direct", "comma-own"]

    # Assert 5: Client Comma Tasks list (list_for_members/1) still excludes still.fail rows.
    client_threads = StationTaskIndex.list_for_members(group_id) |> Enum.map(& &1.thread)
    assert "comma-own" in client_threads
    refute "sf-live2d" in client_threads
    refute "sf-direct" in client_threads

    # Assert 6: Lookup failure surfaces explicit error instead of silent empty {:ok, 0}.
    assert {:error, :owner_email_unavailable} =
             ProactiveOwner.owner_station_rows_result(
               group_id,
               "usr_nonexistent_t3",
               20,
               c.workspace
             )

    missing_owner_ws =
      c.workspace
      |> Map.put("owner_user_id", "usr_nonexistent_t3")
      |> Map.put("members", [%{"user_id" => "usr_nonexistent_t3", "role" => "owner"}])

    missing_profile = %{c.profile | user_id: "usr_nonexistent_t3"}

    err_snap =
      ProactiveResearch.snapshot(missing_owner_ws, c.ctx, missing_profile, SystemsClock.utc_now())

    assert err_snap.station_docs == []
    assert err_snap.station_docs_status == {:error, :owner_email_unavailable}
  end

  defp task_row(thread, rev, title, created_by, at, opts) do
    %{
      "thread" => thread,
      "rev" => rev,
      "title" => title,
      "status" => Keyword.get(opts, :status, "in_progress"),
      "created_by" => created_by,
      "created_at" => at - 1_000,
      "last_activity_at" => at,
      "note" => Keyword.get(opts, :note),
      "url" => Keyword.get(opts, :url)
    }
  end
end
