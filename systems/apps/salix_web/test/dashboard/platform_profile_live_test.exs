defmodule SalixWeb.Dashboard.PlatformProfileLiveTest do
  @moduledoc """
  The operator page for platform Profiles: an operator adds, edits, disables
  and deletes a key, never seeing it back; turns its models on and off; and
  sees, per model, which Profile serves it first and which fail over after.
  """
  use SystemsClock.Case, async: false

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest
  @endpoint SalixWeb.DashboardEndpoint

  alias SalixAgent.{AccountPool, PlatformModels}

  setup do
    on_exit(fn ->
      SalixStore.S3.delete(SalixStore.Keys.ctl_system_platform_models())

      SalixAgent.SubscriptionStore.query("DELETE FROM subscription_accounts WHERE tenant_id=$1", [
        AccountPool.platform_tenant()
      ])
    end)

    {:ok, tenant} = Salix.Control.Tenants.create(%{"name" => "Platform Profiles UI"})
    {:ok, tenant: tenant["tenant_id"]}
  end

  defp conn(tenant),
    do:
      build_conn()
      |> Plug.Test.init_test_session(%{"admin_authed" => true, "current_tenant" => tenant})

  defp platform_profiles do
    {:ok, %{"accounts" => accounts}} = AccountPool.list(AccountPool.platform_tenant())
    accounts
  end

  defp stored(id), do: Enum.find(platform_profiles(), &(&1["id"] == id))

  defp create(attrs) do
    {:ok, profile} =
      AccountPool.create(
        AccountPool.platform_tenant(),
        Map.put(attrs, "credential_kind", "provider_api_key")
      )

    profile
  end

  defp openrouter(extra \\ %{}),
    do:
      create(
        Map.merge(
          %{
            "source" => "openrouter",
            "name" => "Router Pool",
            "api_key" => "sk-or-v1-ui-0123456789"
          },
          extra
        )
      )

  defp cloudflare(extra \\ %{}),
    do:
      create(
        Map.merge(
          %{
            "source" => "cloudflare-ai-gateway",
            "name" => "Edge Gateway",
            "api_key" => "cf-ui-key-0123456789abcd",
            "base_url" => "https://gateway.ai.cloudflare.com/v1/acct/gw/compat",
            "protocol" => "chat_completions"
          },
          extra
        )
      )

  defp cell(view, model, column),
    do: view |> element("[id='model-order-#{model}'] td:nth-child(#{column})") |> render()

  test "an operator adds, disables and deletes a platform Profile", %{tenant: tenant} do
    {:ok, view, html} = live(conn(tenant), "/dash/platform-profiles")
    assert html =~ "No platform Profiles"

    # The page says what platform Profiles serve and in which order.
    html = render(view)
    assert html =~ "Platform model"
    assert html =~ "platform route table"
    assert html =~ "platform Router"
    assert html =~ "higher first, and by id at equal priority"
    refute html =~ "serve only the Comma model"

    view
    |> form("#platform-profile-form",
      profile: %{
        "source" => "openrouter",
        "api_key" => "sk-or-v1-platform-0123456789",
        "priority" => "3"
      }
    )
    |> render_submit()

    html = render(view)
    assert html =~ "Platform Profile added."
    assert html =~ "OpenRouter API Key"
    refute html =~ "sk-or-v1-platform-0123456789"

    assert [%{"id" => id, "disabled" => false, "source" => "openrouter", "priority" => 3}] =
             platform_profiles()

    # It shows the models it really serves, not its source's name.
    offered = Enum.count(SalixAgent.Models.list(), &Map.has_key?(&1["routes"], "openrouter"))
    serves = view |> element("#platform-profile-serves-#{id}") |> render()
    assert serves =~ "#{offered} / #{offered}"

    # A priority out of range is refused before anything is stored.
    view
    |> form("#platform-profile-form",
      profile: %{
        "source" => "openrouter",
        "api_key" => "sk-or-v1-other-0123456789",
        "priority" => "5000"
      }
    )
    |> render_submit()

    assert render(view) =~ "Priority is a whole number from -1000 to 1000"
    assert length(platform_profiles()) == 1

    # A Custom endpoint's models are not for members to choose.
    html =
      view |> form("#platform-profile-form", profile: %{"source" => "custom"}) |> render_change()

    assert html =~ "Members cannot choose these models"
    refute html =~ "Every Workspace can choose these models"

    view |> element("#platform-profile-#{id}") |> render_click()
    assert [%{"disabled" => true}] = platform_profiles()

    view |> element("button[phx-click='delete'][phx-value-id='#{id}']") |> render_click()
    assert render(view) =~ "Platform Profile deleted."

    assert {:ok, %{"accounts" => []}} = AccountPool.list(AccountPool.platform_tenant())
  end

  test "an operator renames a Profile, changes its priority and rotates its key in one save",
       %{tenant: tenant} do
    profile = openrouter()
    {:ok, view, _html} = live(conn(tenant), "/dash/platform-profiles")

    view
    |> element("button[phx-click='open-edit'][phx-value-id='#{profile["id"]}']")
    |> render_click()

    html = view |> element("#platform-profile-edit") |> render()
    assert html =~ "…6789"
    refute html =~ "sk-or-v1-ui-0123456789"

    view
    |> form("#platform-profile-edit-form",
      edit: %{
        "name" => "Primary pool",
        "priority" => "12",
        "api_key" => "sk-or-v1-rotated-key-9876"
      }
    )
    |> render_submit()

    html = render(view)
    assert html =~ "Platform Profile saved."
    assert html =~ "Primary pool"
    assert html =~ "…9876"
    refute html =~ "sk-or-v1-rotated-key-9876"
    refute html =~ "sk-or-v1-ui-0123456789"

    assert %{"name" => "Primary pool", "priority" => 12, "key_hint" => "…9876"} =
             stored(profile["id"])

    # A blank key keeps the key; a blank or bad field changes nothing and
    # says why in the dialog.
    view
    |> element("button[phx-click='open-edit'][phx-value-id='#{profile["id"]}']")
    |> render_click()

    for {edit, message} <- [
          {%{"name" => "", "priority" => "12"}, "Name cannot be blank."},
          {%{"name" => "Renamed", "priority" => ""}, "Priority is a whole number"},
          {%{"name" => String.duplicate("n", 81), "priority" => "12"},
           "Not saved. The name must be"}
        ] do
      view
      |> form("#platform-profile-edit-form", edit: Map.put(edit, "api_key", ""))
      |> render_submit()

      assert view |> element("#platform-profile-edit") |> render() =~ message
    end

    assert %{"name" => "Primary pool", "priority" => 12} = stored(profile["id"])

    view
    |> form("#platform-profile-edit-form",
      edit: %{"name" => "Renamed", "priority" => "abc", "api_key" => ""}
    )
    |> render_submit()

    assert render(view) =~ "Priority is a whole number"
    assert %{"name" => "Primary pool", "key_hint" => "…9876"} = stored(profile["id"])

    view
    |> form("#platform-profile-edit-form",
      edit: %{"name" => "Renamed", "priority" => "12", "api_key" => ""}
    )
    |> render_submit()

    assert %{"name" => "Renamed", "priority" => 12, "key_hint" => "…9876"} = stored(profile["id"])

    # The quick buttons step the priority.
    view
    |> element("button[phx-click='bump'][phx-value-id='#{profile["id"]}'][phx-value-by='-1']")
    |> render_click()

    assert %{"priority" => 11} = stored(profile["id"])
  end

  test "an operator turns models off and on: one, a family or the shown ones; a stale page reloads",
       %{tenant: tenant} do
    profile = cloudflare()

    offered =
      for m <- SalixAgent.Models.list(),
          match?(%{"protocol" => "chat_completions"}, m["routes"]["cloudflare-ai-gateway"]),
          do: m

    total = length(offered)
    {:ok, view, _html} = live(conn(tenant), "/dash/platform-profiles")

    view
    |> element("button[phx-click='open-models'][phx-value-id='#{profile["id"]}']")
    |> render_click()

    assert view |> element("#platform-profile-models-count") |> render() =~ "#{total} / #{total}"

    # One model off: it stays listed, so it can come back on.
    view |> element("[id='profile-model-toggle-gemini-2.5-pro']") |> render_click()
    assert stored(profile["id"])["disabled_models"] == ["gemini-2.5-pro"]

    assert view |> element("#platform-profile-models-count") |> render() =~
             "#{total - 1} / #{total}"

    assert view |> element("[id='profile-model-gemini-2.5-pro']") |> render() =~ "Off · unserved"

    view |> element("[id='profile-model-toggle-gemini-2.5-pro']") |> render_click()
    assert stored(profile["id"])["disabled_models"] == []

    # A family at once.
    {:ok, pro} = SalixAgent.Models.get("gemini-2.5-pro")
    family = for m <- offered, m["family"] == pro["family"], do: m["id"]

    view
    |> element("button[phx-value-family='#{pro["family"]}'][phx-value-on='false']")
    |> render_click()

    assert Enum.sort(stored(profile["id"])["disabled_models"]) == Enum.sort(family)

    view
    |> element("button[phx-value-family='#{pro["family"]}'][phx-value-on='true']")
    |> render_click()

    assert stored(profile["id"])["disabled_models"] == []

    # Narrowed by a search, a family's All off changes only what shows.
    [narrow | _] = family

    view
    |> form("#platform-profile-models-filter", %{"q" => narrow, "filter" => "all"})
    |> render_change()

    view
    |> element("button[phx-value-family='#{pro["family"]}'][phx-value-on='false']")
    |> render_click()

    shown = for m <- offered, m["id"] in family, String.contains?(m["id"], narrow), do: m["id"]
    assert length(family) > length(shown)
    assert Enum.sort(stored(profile["id"])["disabled_models"]) == Enum.sort(shown)

    view
    |> element("button[phx-value-family='#{pro["family"]}'][phx-value-on='true']")
    |> render_click()

    assert stored(profile["id"])["disabled_models"] == []

    # The shown ones: a search narrows them, then one click turns them off.
    view
    |> form("#platform-profile-models-filter", %{"q" => "gpt-oss", "filter" => "all"})
    |> render_change()

    view |> element("#platform-profile-models-disable-shown") |> render_click()
    oss = for m <- offered, String.contains?(m["id"], "gpt-oss"), do: m["id"]
    assert oss != []
    assert Enum.sort(stored(profile["id"])["disabled_models"]) == Enum.sort(oss)

    view
    |> form("#platform-profile-models-filter", %{"q" => "", "filter" => "disabled"})
    |> render_change()

    view |> element("#platform-profile-models-enable-shown") |> render_click()
    assert stored(profile["id"])["disabled_models"] == []

    view
    |> form("#platform-profile-models-filter", %{"q" => "", "filter" => "all"})
    |> render_change()

    # Someone else changed the Profile: the write is refused, and the page
    # shows the latest state.
    current = stored(profile["id"])

    {:ok, _} =
      AccountPool.update(AccountPool.platform_tenant(), profile["id"], %{
        "disabled_models" => ["gpt-oss-20b", "retired-model"],
        "version" => current["version"]
      })

    view |> element("[id='profile-model-toggle-gemini-2.5-pro']") |> render_click()
    html = render(view)
    assert html =~ "This Profile changed after the page loaded"
    assert stored(profile["id"])["disabled_models"] == ["gpt-oss-20b", "retired-model"]

    # A turned-off model the source no longer offers is named and can go.
    assert html =~ "no longer offered by this source"
    view |> element("button[phx-click='clear-stale']") |> render_click()
    assert stored(profile["id"])["disabled_models"] == ["gpt-oss-20b"]
  end

  test "the serving order shows each model's first Profile and its fallbacks; priority reorders them",
       %{tenant: tenant} do
    router = openrouter()
    edge = cloudflare()

    lmhub =
      create(%{
        "source" => "lmhub",
        "name" => "LMHub",
        "api_key" => "sk-lmhub-ui-0123456789",
        "base_url" => "http://lmhub.lmhub.svc.cluster.local/v1",
        "protocol" => "anthropic"
      })

    {:ok, _} =
      PlatformModels.put(%{
        "tiers" => %{"worker" => %{"profile_id" => lmhub["id"], "model" => "claude-opus-4.6"}}
      })

    {:ok, _} =
      PlatformModels.put_routing(PlatformModels.routing(), %{
        "mode" => "routes",
        "schema_version" => 2,
        "revision" => "r1",
        "entries" => [
          %{
            "key" => "x",
            "description" => "Gone",
            "model" => %{
              "kind" => "platform",
              "tier" => "worker",
              "model" => "no-key-serves-this"
            }
          }
        ]
      })

    {:ok, view, _html} = live(conn(tenant), "/dash/platform-profiles")

    # The page opens on models more than one Profile serves.
    assert render(view) =~ "Model serving order"
    {:ok, %{"accounts" => by_id}} = AccountPool.list(AccountPool.platform_tenant())
    [first, second] = for p <- by_id, p["id"] in [router["id"], edge["id"]], do: p["name"]
    assert cell(view, "gemini-2.5-flash", 2) =~ first
    assert cell(view, "gemini-2.5-flash", 3) =~ second

    # A search before any filter looks at every model, also one only
    # OpenRouter serves; under another filter, the empty state offers them.
    view |> form("#model-order-search", %{"q" => "deepseek-v4.1-flash"}) |> render_change()
    assert has_element?(view, "[id='model-order-deepseek-v4.1-flash']")
    view |> element("#model-order-filter-route") |> render_click()
    refute has_element?(view, "[id='model-order-deepseek-v4.1-flash']")
    view |> element("#model-order-show-all-matches") |> render_click()
    assert has_element?(view, "[id='model-order-deepseek-v4.1-flash']")

    # A higher priority moves the Gateway first for every model it shares.
    {:ok, _} =
      AccountPool.update(AccountPool.platform_tenant(), edge["id"], %{
        "priority" => 10,
        "version" => edge["version"]
      })

    {:ok, view, _html} = live(conn(tenant), "/dash/platform-profiles")
    assert cell(view, "gemini-2.5-flash", 2) =~ "Edge Gateway"
    assert cell(view, "gemini-2.5-flash", 3) =~ "Router Pool"

    # Turning the model off at the Gateway hands it to OpenRouter.
    view
    |> element("[id='order-#{edge["id"]}-gemini-2.5-flash']")
    |> render_click()

    assert stored(edge["id"])["disabled_models"] == ["gemini-2.5-flash"]
    assert cell(view, "gemini-2.5-flash", 2) =~ "Router Pool"
    assert cell(view, "gemini-2.5-flash", 4) =~ "model off"

    # And back on from the Off column.
    view |> element("[id='order-#{edge["id"]}-gemini-2.5-flash']") |> render_click()
    assert stored(edge["id"])["disabled_models"] == []

    # A route table model no Profile serves is a warning and a red row.
    html = render(view)
    assert html =~ "1 route table model has no enabled Profile: no-key-serves-this"
    view |> element("#model-order-filter-route") |> render_click()
    assert cell(view, "no-key-serves-this", 2) =~ "Unserved"

    # LMHub serves only the tier that pins it, and deleting it warns of that.
    serves = view |> element("#platform-profile-serves-#{lmhub["id"]}") |> render()
    assert serves =~ "Tier pins only"
    row = view |> element("#platform-profile-row-#{lmhub["id"]}") |> render()
    assert row =~ "Worker tier"
    assert row =~ "It serves the Worker tier (claude-opus-4.6)"

    # Disabling it stops the tier, and the page says so.
    view |> element("#platform-profile-#{lmhub["id"]}") |> render_click()
    assert render(view) =~ "LMHub is disabled, so the Worker tier has no model"

    assert view |> element("#platform-profile-row-#{lmhub["id"]}") |> render() =~
             "Worker tier · unavailable"

    # A disabled Profile's models say so, whatever their own switch shows.
    view |> element("#platform-profile-#{edge["id"]}") |> render_click()

    view
    |> element("button[phx-click='open-models'][phx-value-id='#{edge["id"]}']")
    |> render_click()

    assert view |> element("[id='profile-model-gemini-2.5-flash']") |> render() =~
             "Profile disabled · served by Router Pool"

    # With the route table off, its unserved models are a note, not an alarm.
    {:ok, _} =
      PlatformModels.put_routing(
        PlatformModels.routing(),
        Map.put(PlatformModels.routing(), "enabled", false)
      )

    {:ok, view, _html} = live(conn(tenant), "/dash/platform-profiles")
    notice = view |> element("#unserved-routes") |> render()
    assert notice =~ "The platform route table is off"
    refute notice =~ "fail"
  end
end
