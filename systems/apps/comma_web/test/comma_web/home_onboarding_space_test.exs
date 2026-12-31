defmodule CommaWeb.HomeOnboardingSpaceTest do
  use Comma.DataCase, async: false
  import Plug.Test
  alias Comma.{HomeOnboarding, PluginInstallations}
  alias CommaWeb.HomeLayoutEndpoints
  alias SalixStore.{HomeEvents, HomeSpaces, HomeWidgets, Ids}

  setup do
    tenant = Ids.new_tenant_id()
    group = Ids.new_group_id(tenant)
    id = "wsp_" <> group
    %{ws: %{"id" => id, "default_group_id" => group}, group: group, tenant: tenant}
  end

  defp post(ws, params) do
    response =
      conn(:post, "/v1/comma/workspaces/#{ws["id"]}/home/spaces")
      |> HomeLayoutEndpoints.create_space(ws, params)

    {response.status, Jason.decode!(response.resp_body)}
  end

  defp request(group, slugs, first \\ true) do
    n = SystemsRuntime.Proc.unique_integer([:positive, :monotonic])

    %{
      "id" => "hsp_" <> String.slice(group, -16, 16) <> "_#{n}",
      "name" => "Focus",
      "onboarding" => %{"plugin_slugs" => slugs, "only_if_first_custom_space" => first}
    }
  end

  test "free creation still returns just the space and can undo delete", %{ws: ws, group: group} do
    params = Map.delete(request(group, []), "onboarding")
    assert {201, %{"space" => space} = body} = post(ws, params)
    assert map_size(body) == 1
    assert {:ok, _} = HomeSpaces.delete(group, space["id"])
    assert {201, %{"space" => restored}} = post(ws, params)
    assert restored["id"] == space["id"]
  end

  test "only accepts a fixed id and whitelisted onboarding fields and integrations", %{
    ws: ws,
    group: group
  } do
    params = request(group, [])

    for invalid <- [
          nil,
          [],
          %{"plugin_slugs" => ["compute"]},
          %{"plugin_slugs" => [42]},
          %{"plugin_slugs" => List.duplicate("github", 33)},
          %{"plugin_slugs" => [], "seed_key" => "builtin:meetings"},
          %{"plugin_slugs" => [], "only_if_first_custom_space" => "false"}
        ] do
      assert {400, _} = post(ws, %{params | "onboarding" => invalid})
    end

    assert {400, _} = post(ws, Map.delete(params, "id"))
  end

  test "two first-space requests converge, replay does not write and archive fences replay",
       %{ws: ws, group: group} do
    params = [request(group, []), request(group, [])]

    tasks = Enum.map(params, fn p -> SystemsRuntime.Task.async(fn -> post(ws, p) end) end)
    [{200, loser}, {201, winner}] = Enum.sort(SystemsRuntime.Task.await_many(tasks, :infinity))

    assert loser["already_exists"]
    assert loser["space"] == winner["space"]
    assert loser["layout"] == winner["layout"]
    assert length(winner["layout"]["spaces"]) == 2
    id = winner["space"]["id"]
    replay = Enum.find(params, &(&1["id"] == id))
    assert {200, again} = post(ws, replay)
    refute again["already_exists"]
    assert again["layout"] == winner["layout"]
    assert {:ok, _} = HomeSpaces.delete(group, id)
    assert {409, %{"error" => "conflict"}} = post(ws, replay)
    assert {:error, :not_found} = HomeSpaces.get(group, id)
  end

  defp register_workspace(ws, group, tenant) do
    {:ok, user} = Comma.Accounts.create_user(%{"email" => "home-#{group}@example.test"})

    Repo.insert!(%Comma.Data.Workspace{
      id: ws["id"],
      owner_user_id: user["id"],
      salix_tenant_id: tenant,
      salix_group_id: group,
      group_generation: "home",
      salix_router_agent_id: Ids.new_agent_id(group),
      salix_worker_agent_id: Ids.new_agent_id(group),
      billing_owner_id: "home",
      status: "active",
      name: "Home"
    })

    user
  end

  test "router uses the account language without Accept-Language for storage and the whole layout",
       %{ws: ws, group: group, tenant: tenant} do
    user = register_workspace(ws, group, tenant)

    Repo.insert!(%Comma.Data.WorkspaceMembership{
      workspace_id: ws["id"],
      user_id: user["id"],
      role: "owner",
      status: "active"
    })

    {:ok, _} = Comma.Accounts.update_user(user["id"], %{"locale" => "zh-CN"})
    {:ok, session} = Comma.Accounts.create_session(user["id"])
    :ok = PluginInstallations.mark_installed(ws["id"], "feishu")
    {:ok, [_]} = HomeWidgets.seed_widgets(group, HomeOnboarding.plugin_specs("github"))

    response =
      CommaWeb.TestSupport.RouterClient.request!(
        :post,
        "/v1/comma/workspaces/#{ws["id"]}/home/spaces",
        headers: [{"authorization", "Bearer " <> session["token"]}],
        json: request(group, ["feishu"])
      )

    assert %{status: 201, body: %{"layout" => layout}} = response
    widgets = Map.new(layout["widgets"], &{&1["seed_key"], &1})
    assert widgets["app:feishu"]["title"] == "飞书"
    assert {:ok, %{"title" => "飞书"}} = HomeWidgets.get(group, widgets["app:feishu"]["id"])
    assert Jason.encode!(widgets["app:github"]["ui_payload"]) =~ "立即更新"
  end

  test "a space id owned by another workspace conflicts", %{ws: ws, group: group, tenant: tenant} do
    params = request(group, [])
    assert {201, _} = post(ws, params)
    other = Ids.new_group_id(tenant)

    assert {409, %{"error" => "conflict"}} =
             post(%{"id" => "wsp_" <> other, "default_group_id" => other}, params)
  end

  test "automatic slot shifts preserve eligibility, records and completed cards prevent moves",
       %{ws: ws, group: group} do
    {:ok, [home]} = HomeSpaces.list(group)
    specs = Enum.flat_map(~w(github slack linear), &HomeOnboarding.plugin_specs/1)
    {:ok, cards} = HomeWidgets.seed_widgets(group, specs)
    by_key = Map.new(cards, &{&1["seed_key"], &1})
    github = by_key["app:github"]

    {:ok, _} =
      HomeWidgets.create(group, %{
        "kind" => "custom_ui",
        "title" => "Top",
        "sort_order" => 0,
        "size" => "large"
      })

    {:ok, shifted} = HomeWidgets.get(group, github["id"])
    assert shifted["sort_order"] > github["sort_order"]
    {:ok, _} = HomeWidgets.upsert_records(group, by_key["app:slack"]["id"], %{"read" => true})
    {:ok, _} = HomeWidgets.update(group, by_key["app:linear"]["id"], %{"phase" => "done"})

    params = request(group, ~w(github slack linear))
    assert {201, %{"widget_outcomes" => outcomes, "space" => space}} = post(ws, params)
    assert Enum.map(outcomes, & &1["status"]) == ~w(moved edited dismissed)
    {:ok, moved} = HomeWidgets.get(group, github["id"])
    assert moved["space_id"] == space["id"]
    {:ok, edited} = HomeWidgets.get(group, by_key["app:slack"]["id"])
    assert edited["space_id"] == home["id"]
    assert {200, %{"widget_outcomes" => replay}} = post(ws, params)
    assert List.last(replay) == List.last(outcomes)
  end

  test "normalizes integration names before deduplicating", %{ws: ws, group: group} do
    assert {201, %{"widget_outcomes" => [%{"seed_key" => "app:github"}]}} =
             post(ws, request(group, [" GitHub " | List.duplicate("github", 31)]))
  end

  test "moves only untouched cards, seeds connected missing apps and reports each decision",
       %{ws: ws, group: group, tenant: tenant} do
    register_workspace(ws, group, tenant)

    for slug <- ~w(google-workspace github slack linear notion) do
      assert :ok = PluginInstallations.mark_installed(ws["id"], slug)
    end

    {:ok, [default]} = HomeSpaces.list(group)
    {:ok, other} = HomeSpaces.create(group, %{"name" => "Other"})
    specs = Enum.flat_map(~w(github slack linear notion figma), &HomeOnboarding.plugin_specs/1)
    {:ok, rows} = HomeWidgets.seed_widgets(group, specs)
    ids = Map.new(rows, &{&1["seed_key"], &1["id"]})
    {:ok, _} = HomeWidgets.update(group, ids["app:slack"], %{"title" => "My channels"})
    {:ok, _} = HomeWidgets.update(group, ids["app:linear"], %{"space_id" => other["id"]})
    :ok = HomeWidgets.delete(group, ids["app:notion"])
    :ok = HomeEvents.subscribe(group)
    params = request(group, ~w(google github slack linear notion zoom google-workspace), false)

    assert {201, %{"space" => space, "layout" => layout, "widget_outcomes" => outcomes}} =
             post(ws, params)

    assert Enum.map(outcomes, & &1["status"]) ==
             ~w(created moved edited moved_elsewhere dismissed not_connected)

    assert Enum.map(outcomes, & &1["seed_key"]) ==
             ~w(app:gmail app:github app:slack app:linear app:notion app:zoom)

    assert Enum.all?(layout["widgets"] ++ layout["spaces"], &(&1["workspace_id"] == ws["id"]))
    widgets = Map.new(layout["widgets"], &{&1["seed_key"], &1})
    assert widgets["app:github"]["id"] == ids["app:github"]
    assert widgets["app:gmail"]["space_id"] == space["id"]
    assert widgets["app:github"]["space_id"] == space["id"]
    assert widgets["app:gmail"]["sort_order"] == 0
    assert widgets["app:github"]["sort_order"] == 1
    assert widgets["app:github"]["revision"] == layout["revision"]
    assert widgets["app:slack"]["title"] == "My channels"

    for key <- ~w(builtin:meetings app:figma app:slack),
        do: assert(widgets[key]["space_id"] == default["id"])

    assert widgets["app:linear"]["space_id"] == other["id"]
    refute widgets["app:notion"]
    refute widgets["app:zoom"]
    assert_received {:home_layout_changed, %{"type" => "space.created"}}
    assert_received {:home_layout_changed, %{"type" => "widget.created"}}
    assert_received {:home_layout_changed, %{"type" => "widget.updated"}}
    assert {200, replay} = post(ws, params)
    assert replay["layout"] == layout
    refute_received {:home_layout_changed, _}
  end

  test "an unavailable installation lookup matters only for new seeds", %{group: group} do
    [github] = HomeOnboarding.plugin_specs("github")
    [slack] = HomeOnboarding.plugin_specs("slack")
    [linear] = HomeOnboarding.plugin_specs("linear")
    {:ok, rows} = HomeWidgets.seed_widgets(group, [github, slack])
    :ok = HomeWidgets.delete(group, Enum.find(rows, &(&1["seed_key"] == "app:slack"))["id"])
    {:ok, before} = HomeWidgets.get_layout(group)
    params = request(group, ~w(github slack))

    create = fn attrs, specs ->
      HomeWidgets.create_onboarding_space(
        group,
        attrs,
        true,
        specs,
        {:error, :plugins_unavailable}
      )
    end

    assert {:error, :unavailable} = create.(params, [github, slack, linear])
    assert {:ok, ^before} = HomeWidgets.get_layout(group)
    assert {:ok, {:created, body}} = create.(params, [github, slack])
    assert Enum.map(body["widget_outcomes"], & &1["status"]) == ~w(moved dismissed)
    assert {:ok, {:existing, _}} = create.(params, [linear])
    assert {:ok, {:already_exists, _}} = create.(request(group, ["linear"]), [linear])
  end

  test "widget capacity rolls back the space, moves and inserts before any events", %{
    group: group
  } do
    [github] = HomeOnboarding.plugin_specs("github")
    {:ok, [_]} = HomeWidgets.seed_widgets(group, [github])
    {:ok, before} = HomeWidgets.get_layout(group)
    :ok = HomeEvents.subscribe(group)

    # Exercise the store limit independently of the smaller HTTP integration whitelist.
    more =
      for n <- 1..HomeWidgets.max_widgets_per_space(),
          do: %{github | "seed_key" => "app:extra#{n}"}

    connected = {:ok, MapSet.new(more, & &1["seed_key"])}
    params = request(group, ["github"])

    assert {:error, :widget_limit_reached} =
             HomeWidgets.create_onboarding_space(group, params, true, [github | more], connected)

    assert {:ok, ^before} = HomeWidgets.get_layout(group)
    assert {:error, :not_found} = HomeSpaces.get(group, params["id"])
    refute_received {:home_layout_changed, _}
  end

  test "space limit leaves the old layout unchanged", %{ws: ws, group: group} do
    for i <- 2..HomeSpaces.max_spaces_per_workspace() do
      assert {:ok, _} = HomeSpaces.create(group, %{"name" => "S#{i}"})
    end

    {:ok, _} = HomeWidgets.seed_widgets(group, HomeOnboarding.plugin_specs("github"))
    {:ok, before} = HomeWidgets.get_layout(group)

    assert {422, %{"error" => "space_limit_reached"}} =
             post(ws, request(group, ["github"], false))

    assert {:ok, ^before} = HomeWidgets.get_layout(group)
  end
end
