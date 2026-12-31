defmodule SalixWeb.Dashboard.PlatformModelsLiveTest do
  @moduledoc "The operator page for the platform model and its tiers."
  use SystemsClock.Case, async: false

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest
  @endpoint SalixWeb.DashboardEndpoint

  alias SalixAgent.{AccountPool, PlatformModels}

  defmodule Prices do
    def quote(
          %{
            resource_kind: "audio",
            provider: "openrouter",
            sku: "paid-audio",
            component: "model_seconds",
            meter_unit: "second"
          },
          _at
        ),
        do: {:ok, %{usd_micros_per_unit: Decimal.new(1)}}

    def quote(_route, _at), do: {:error, :missing_pricing}
  end

  setup do
    previous = SystemsRuntime.get_env(:salix_agent, :media_billing_mod)
    SystemsRuntime.put_env(:salix_agent, :media_billing_mod, Prices)

    on_exit(fn ->
      if previous,
        do: SystemsRuntime.put_env(:salix_agent, :media_billing_mod, previous),
        else: SystemsRuntime.delete_env(:salix_agent, :media_billing_mod)
    end)

    platform = AccountPool.platform_tenant()

    on_exit(fn ->
      SalixStore.S3.delete(SalixStore.Keys.ctl_system_platform_models())

      SalixAgent.SubscriptionStore.query("DELETE FROM subscription_accounts WHERE tenant_id=$1", [
        platform
      ])
    end)

    {:ok, profile} =
      AccountPool.create(platform, %{
        "credential_kind" => "provider_api_key",
        "source" => "openrouter",
        "api_key" => "sk-or-v1-platform-0123456789"
      })

    {:ok, tenant} = Salix.Control.Tenants.create(%{"name" => "Platform model UI"})

    conn =
      build_conn()
      |> Plug.Test.init_test_session(%{
        "admin_authed" => true,
        "current_tenant" => tenant["tenant_id"]
      })

    {:ok, conn: conn, profile: profile}
  end

  test "an operator sets the Worker tier and the name members see", %{
    conn: conn,
    profile: profile
  } do
    {:ok, view, _html} = live(conn, "/dash/platform-model")

    view
    |> form("#platform-models-form", %{
      "name" => "Comma",
      "tiers" => %{
        "worker" => %{
          "profile_id" => profile["id"],
          "model" => "openai/gpt-6-sol",
          "reasoning_effort" => "high",
          "context_tokens" => "200000",
          "images" => "true"
        }
      }
    })
    |> render_submit()

    assert render(view) =~ "Platform model saved."

    assert {:ok,
            %{
              "name" => "Comma",
              "tiers" =>
                %{
                  "worker" => %{
                    "profile_id" => id,
                    "model" => "openai/gpt-6-sol",
                    "context_tokens" => 200_000,
                    "images" => true
                  }
                } = tiers
            }} = PlatformModels.get()

    assert id == profile["id"]
    refute Map.has_key?(tiers, "router")

    # A tier needs a model id.
    view
    |> form("#platform-models-form", %{
      "tiers" => %{"router" => %{"profile_id" => profile["id"], "model" => ""}}
    })
    |> render_submit()

    assert render(view) =~ "Could not save"
  end

  test "only a priced or cleared transcription tier can be saved", %{conn: conn, profile: profile} do
    {:ok, view, _html} = live(conn, "/dash/platform-model")

    save = fn id, model ->
      view
      |> form("#platform-models-form", %{
        "tiers" => %{"transcription" => %{"profile_id" => id, "model" => model}}
      })
      |> render_submit()
    end

    save.(profile["id"], "unpriced-audio")
    assert render(view) =~ "transcription model needs an active positive price"
    refute PlatformModels.configured?("transcription")

    save.(profile["id"], "paid-audio")
    assert render(view) =~ "Platform model saved."

    assert {:ok, %{"provider" => "openrouter", "model" => "paid-audio"}} =
             PlatformModels.llm("transcription")

    save.("", "")
    assert render(view) =~ "Platform model saved."
    refute PlatformModels.configured?("transcription")
  end

  test "the platform route table routes to models the platform's keys serve", %{conn: conn} do
    {:ok, options} = SalixWeb.Dashboard.RoutingModels.platform_models()

    option =
      Enum.find(
        options,
        &(SalixWeb.Dashboard.RoutingForm.choice(&1["key"])["model"] == "gpt-6.1-terra")
      )

    assert "low" in option["routing_efforts"]
    {:ok, view, _html} = live(conn, "/dash/platform-model")

    view |> element("#model-routing-form button", "Add entry") |> render_click()

    rows = %{"0" => %{"key" => "code", "description" => "Write code", "model" => option["key"]}}

    view
    |> form("#model-routing-form", %{"routing" => %{"enabled" => "true", "rows" => rows}})
    |> render_change()

    rows = put_in(rows, ["0", "effort"], "low")

    view
    |> form("#model-routing-form", %{"routing" => %{"enabled" => "true", "rows" => rows}})
    |> render_submit()

    assert render(view) =~ "Platform routing saved."

    assert %{"entries" => [%{"key" => "code", "model" => model}]} = PlatformModels.routing()

    assert model ==
             Map.put(
               SalixWeb.Dashboard.RoutingForm.choice(option["key"]),
               "reasoning_effort",
               "low"
             )

    assert PlatformModels.routed_model?(model)
  end
end
