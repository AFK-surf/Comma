defmodule CommaWeb.ProactiveFileDecideEndpointsTest do
  use SystemsClock.Case, async: false

  @moduletag :capture_log

  alias Comma.{Accounts, Repo}
  alias Comma.Data.{Workspace, WorkspaceMembership}
  alias SalixAgent.DecideFixture
  alias SalixStore.Ids

  @path "/v1/comma/proactive/file-decide"

  setup do
    owner = CommaWeb.TestRepoSandbox.start_owner!(:transaction)
    on_exit(fn -> CommaWeb.TestRepoSandbox.stop_owner(owner) end)

    SalixAgent.TestSupport.configure_control_fixtures!()
    tenant = SalixAgent.TestSupport.new_tenant_id()
    group = Ids.new_group_id(tenant)
    SalixAgent.TestSupport.create_control_group!(group, %{"name" => "Proactive"})

    {ann, ann_session} = user!()
    {bob, bob_session} = user!()
    {cat, cat_session} = user!()
    workspace = workspace!(ann, tenant, group)
    member!(workspace, bob, "member")
    proactivity!(enabled: true, user_ids: [])

    %{
      workspace: workspace,
      ann: {ann, ann_session},
      bob: {bob, bob_session},
      cat: {cat, cat_session}
    }
  end

  defp body(ws, k, overrides \\ %{}) do
    candidates =
      for i <- 0..(k - 1) do
        %{
          "id" => "c#{i}",
          "name" => "report-#{i}",
          "ext" => "pdf",
          "age_sec" => 30 + i,
          "intent" => "download",
          "edge_match" => i == 0
        }
      end

    Map.merge(
      %{
        "workspace_id" => ws.id,
        "input_text" => "把报告发给你",
        "app_category" => "chat",
        "remaining_budget_ms" => 450,
        "candidates" => candidates
      },
      overrides
    )
  end

  test "a non-owner member gets the ranking of server-built questions, recorded on the Router",
       ctx do
    decision_provider!()
    workspace = router!(ctx.workspace)
    {:ok, router} = SalixAgent.Control.get_record(workspace.salix_router_agent_id)
    {:ok, session_id} = SalixStore.RuntimeIds.persisted_router_session_id(router)

    # k=1: c0 and none, the smallest legal choice.
    assert %{status: 200, body: one} = req(ctx, ctx.bob, body(workspace, 1))

    assert %{
             "ok" => true,
             "model" => "jev-fixture-resolved",
             "need_bp" => 9234,
             "pick" => "c0",
             "top1_bp" => 9000,
             "none_bp" => 1000,
             "margin_bp" => 8000
           } = one

    assert is_integer(one["elapsed_ms"])
    assert_received {:decision_request, _, _, request}
    assert Map.keys(request) |> Enum.sort() == ["model", "questions", "state"]
    assert request["state"]["input"] == "把报告发给你"
    assert request["questions"]["need"]["type"] == "noul"
    assert request["questions"]["pick"]["type"] == "choice"
    assert request["questions"]["pick"]["criteria"] |> Map.keys() |> Enum.sort() == ["c0", "none"]
    assert request["questions"]["pick"]["criteria"]["c0"] =~ "report-0"

    assert_received {:decision_meter_before, before}
    assert before.entrypoint == "proactive_file"
    assert before.actor_type == "user"
    assert before.settlement == "record"
    assert before.billing_context["billing_account_id"] == workspace.billing_owner_id
    assert before.billing_context["actor_user_id"] == elem(ctx.bob, 0)["id"]

    assert_received {:decision_archive, %{boundary: :llm_request} = archived}
    assert archived.agent_id == workspace.salix_router_agent_id
    assert archived.session_id == session_id
    assert archived.tenant_id == workspace.salix_tenant_id

    assert archived.payload["options"]["billing_context"]["salix_group_id"] ==
             workspace.salix_group_id

    assert Jason.decode!(archived.payload["request_body"]) == request

    # k=3: the fixture picks c0 (0.9) over c1, c2 and none (0.1 / 3 each).
    assert %{status: 200, body: three} = req(ctx, ctx.ann, body(workspace, 3))
    assert %{"pick" => "c0", "top1_bp" => 9000, "none_bp" => 333, "margin_bp" => 8667} = three
    assert_received {:decision_request, _, _, request}

    assert request["questions"]["pick"]["criteria"] |> Map.keys() |> Enum.sort() ==
             ["c0", "c1", "c2", "none"]
  end

  test "fields outside the schema are refused before any model call", ctx do
    decision_provider!()
    workspace = router!(ctx.workspace)

    candidate = hd(body(workspace, 1)["candidates"])

    for bad <- [
          Map.put(body(workspace, 1), "questions", %{}),
          Map.put(body(workspace, 1), "excerpt", "quarterly numbers"),
          Map.put(body(workspace, 1), "peer_hint", "Lin"),
          Map.put(body(workspace, 1), "content", "file bytes"),
          body(workspace, 1, %{"candidates" => [Map.put(candidate, "excerpt", "text")]}),
          body(workspace, 1, %{"candidates" => [candidate, candidate]}),
          body(workspace, 1, %{"candidates" => [Map.put(candidate, "id", "c8")]}),
          body(workspace, 2, %{
            "candidates" => [candidate, Map.put(candidate, "id", "c2")]
          }),
          body(workspace, 1, %{"input_text" => "x"}),
          body(workspace, 1, %{"app_category" => "terminal"}),
          body(workspace, 1, %{"remaining_budget_ms" => 501}),
          body(workspace, 1, %{"candidates" => []})
        ] do
      assert %{status: 400, body: %{"error" => "invalid"}} = req(ctx, ctx.bob, bad)
    end

    refute_received {:decision_request, _, _, _}
    refute_received {:decision_meter_before, _}
  end

  test "the member's own date and each file's dates reach the questions; an old body names no date",
       ctx do
    decision_provider!()
    workspace = router!(ctx.workspace)
    [candidate | _] = body(workspace, 2)["candidates"]

    dated =
      candidate
      |> Map.delete("age_sec")
      |> Map.merge(%{
        "intent" => "recent_doc",
        "modified_date" => "2026-08-14",
        "opened_date" => "2026-12-10",
        "front_ago_sec" => 7_200
      })

    assert %{status: 200, body: %{"ok" => true}} =
             req(
               ctx,
               ctx.bob,
               body(workspace, 1, %{"local_date" => "2026-12-11", "candidates" => [dated]})
             )

    assert_received {:decision_request, _, _, request}
    assert request["state"]["today"] == "2026-12-11 (2026 Q4, Friday)"

    assert request["questions"]["pick"]["criteria"]["c0"] ==
             "report-0 (.pdf; recent doc; modified 2026-08-14; opened 2026-12-10; " <>
               "in front 2 h ago; linked to the current context)"

    # A client that sends no date gets no server date: UTC can be another day or quarter.
    assert %{status: 200, body: %{"ok" => true}} = req(ctx, ctx.bob, body(workspace, 1))
    assert_received {:decision_request, _, _, request}
    refute Map.has_key?(request["state"], "today")
    assert request["questions"]["pick"]["criteria"]["c0"] =~ "30 s old"

    for bad <- [
          body(workspace, 1, %{"local_date" => "2026-02-30"}),
          body(workspace, 1, %{"local_date" => "2026-2-03"}),
          body(workspace, 1, %{"local_date" => 20_261_211}),
          body(workspace, 1, %{"candidates" => [Map.put(dated, "modified_date", "2026-13-01")]}),
          body(workspace, 1, %{"candidates" => [Map.put(dated, "opened_date", "")]}),
          body(workspace, 1, %{"candidates" => [Map.put(dated, "front_ago_sec", -1)]}),
          body(workspace, 1, %{"candidates" => [Map.put(dated, "age_sec", "30")]}),
          body(workspace, 1, %{"candidates" => [Map.put(dated, "path", "/Users/lin/a.pdf")]}),
          body(workspace, 1, %{"candidates" => [Map.delete(dated, "intent")]})
        ] do
      assert %{status: 400, body: %{"error" => "invalid"}} = req(ctx, ctx.bob, bad)
    end

    refute_received {:decision_request, _, _, _}
  end

  test "a budget under 150 ms is skipped without contacting the provider", ctx do
    decision_provider!()
    workspace = router!(ctx.workspace)

    assert %{status: 200, body: %{"ok" => false, "skipped_reason" => "budget_exhausted"}} =
             req(ctx, ctx.bob, body(workspace, 2, %{"remaining_budget_ms" => 80}))

    refute_received {:decision_request, _, _, _}
    refute_received {:decision_meter_before, _}
  end

  test "only signed-in members of the Workspace may call", ctx do
    decision_provider!()
    workspace = router!(ctx.workspace)

    assert %{status: 401} =
             CommaWeb.TestSupport.RouterClient.request!(
               :post,
               @path,
               json: body(workspace, 1),
               retry: false
             )

    assert %{status: 403} = req(ctx, ctx.cat, body(workspace, 1))
    assert %{status: 403} = req(ctx, ctx.cat, body(workspace, 1, %{"workspace_id" => "wsp_none"}))
    refute_received {:decision_request, _, _, _}

    assert %{status: 200, body: %{"ok" => true}} = req(ctx, ctx.bob, body(workspace, 1))
  end

  test "a Workspace without a Router skips as unavailable", ctx do
    decision_provider!()

    assert %{status: 200, body: %{"ok" => false, "skipped_reason" => "unavailable"}} =
             req(ctx, ctx.ann, body(ctx.workspace, 1))

    refute_received {:decision_request, _, _, _}
  end

  test "a User without Proactivity is refused before validation and any model call, while a listed User is ranked",
       ctx do
    decision_provider!()
    workspace = router!(ctx.workspace)
    {ann, _} = ctx.ann
    proactivity!(enabled: false, user_ids: [ann["id"]])
    # The workspace list tells each User's clients whether to offer Proactivity at all.
    assert proactivity_listed(ctx, ctx.ann) == true
    assert proactivity_listed(ctx, ctx.bob) == false

    unavailable = %{"error" => "proactivity_unavailable"}
    assert %{status: 403, body: ^unavailable} = req(ctx, ctx.bob, body(workspace, 1))

    assert %{status: 403, body: ^unavailable} =
             req(ctx, ctx.bob, Map.put(body(workspace, 1), "excerpt", "text"))

    refute_received {:decision_request, _, _, _}
    refute_received {:decision_meter_before, _}

    assert %{status: 200, body: %{"ok" => true, "pick" => "c0"}} =
             req(ctx, ctx.ann, body(workspace, 1))

    proactivity!(enabled: false, user_ids: [])
    assert %{status: 403, body: ^unavailable} = req(ctx, ctx.ann, body(workspace, 1))
  end

  defp proactivity!(enabled: enabled, user_ids: user_ids) do
    for {key, value} <- [proactivity_enabled: enabled, proactivity_user_ids: user_ids] do
      old = SystemsRuntime.get_env(:comma_core, key)
      SystemsRuntime.put_env(:comma_core, key, value)

      on_exit(fn ->
        if is_nil(old),
          do: SystemsRuntime.delete_env(:comma_core, key),
          else: SystemsRuntime.put_env(:comma_core, key, old)
      end)
    end
  end

  defp decision_provider! do
    server =
      start_supervised!(
        {Bandit,
         plug: {DecideFixture, self()},
         ip: {127, 0, 0, 1},
         port: 0,
         startup_log: false,
         thousand_island_options: [num_acceptors: 2]},
        id: :decision_provider
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(server)

    for {key, value} <- [
          decide: [
            endpoint: "http://127.0.0.1:#{port}/v1/systemone",
            api_key: "test-decide-secret",
            model: "jev-fixture"
          ],
          llm_metering_mod: DecideFixture.Meter,
          event_archive_mod: DecideFixture.Archive,
          decide_test_pid: self(),
          decide_test_deny: false
        ],
        do: DecideFixture.put_env(key, value)

    on_exit(fn -> SalixAgent.TestSupport.stop_all_agents() end)
  end

  defp router!(%Workspace{} = workspace) do
    router =
      SalixAgent.TestSupport.create_control_agent_in_group!(
        workspace.salix_tenant_id,
        workspace.salix_group_id,
        %{"name" => "Router", "role" => "router"}
      )

    workspace
    |> Ecto.Changeset.change(salix_router_agent_id: router["agent_id"])
    |> Repo.update!()
  end

  defp user! do
    {:ok, user} =
      Accounts.create_user(%{
        "email" => "proactive-#{SystemsRuntime.Proc.unique_integer([:positive])}@example.test"
      })

    {:ok, session} =
      Accounts.create_session(user["id"], client_kind: "electron", client_platform: "macos")

    {user, session}
  end

  defp workspace!(user, tenant, group) do
    id = "wsp_proactive_#{SystemsRuntime.Proc.unique_integer([:positive])}"

    workspace =
      Repo.insert!(%Workspace{
        id: id,
        owner_user_id: user["id"],
        salix_tenant_id: tenant,
        salix_group_id: group,
        group_generation: "proactive-test",
        salix_router_agent_id: Ids.new_agent_id(group),
        salix_worker_agent_id: Ids.new_agent_id(group),
        billing_owner_id: "acct_" <> id,
        name: "Team",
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

  defp proactivity_listed(_ctx, {_user, session}) do
    %{status: 200, body: body} =
      CommaWeb.TestSupport.RouterClient.request!(
        :get,
        "/v1/comma/workspaces",
        headers: [{"authorization", "Bearer " <> session["token"]}],
        retry: false
      )

    body["proactivity_enabled"]
  end

  defp req(_ctx, {_user, session}, body) do
    CommaWeb.TestSupport.RouterClient.request!(
      :post,
      @path,
      headers: [{"authorization", "Bearer " <> session["token"]}],
      json: body,
      retry: false
    )
  end
end
