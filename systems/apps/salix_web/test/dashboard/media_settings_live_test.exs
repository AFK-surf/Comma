defmodule SalixWeb.Dashboard.MediaSettingsLiveTest do
  @moduledoc "The operator page for the platform's media settings."
  use SystemsClock.Case, async: false

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest
  @endpoint SalixWeb.DashboardEndpoint

  defmodule Prices do
    def quote(
          %{
            resource_kind: "image",
            provider: "openai_images",
            canonical_provider: "openai",
            sku: "paid-image",
            component: component,
            meter_unit: "image"
          },
          _at
        )
        when component in ~w(image:low image:medium image:high),
        do: {:ok, %{usd_micros_per_unit: Decimal.new(1)}}

    def quote(
          %{
            resource_kind: "video",
            provider: "volcengine",
            canonical_provider: "seedance",
            sku: "paid-video",
            component: component,
            meter_unit: "second"
          },
          _at
        )
        when component in ~w(video_second:480p video_second:720p video_second:1080p),
        do: {:ok, %{usd_micros_per_unit: Decimal.new(1)}}

    def quote(
          %{
            resource_kind: "image",
            provider: "openai-images",
            canonical_provider: "openai",
            sku: "high-only",
            component: "image:high",
            meter_unit: "image"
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

    on_exit(fn -> SalixStore.S3.delete(SalixStore.Keys.ctl_system_media_settings()) end)
    {:ok, tenant} = Salix.Control.Tenants.create(%{"name" => "Media settings UI"})

    conn =
      build_conn()
      |> Plug.Test.init_test_session(%{
        "admin_authed" => true,
        "current_tenant" => tenant["tenant_id"]
      })

    {:ok, conn: conn}
  end

  test "an operator saves a media model and is told about bad JSON", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/dash/media-settings")

    view
    |> form("#media-settings-form", %{"video_config" => "{not json"})
    |> render_submit()

    assert render(view) =~ "Enter a JSON object"
    assert SalixAgent.MediaSettings.get() == {:ok, %{}}

    empty = %{"image_config" => "", "video_config" => "", "image_ops_config" => ""}

    for {slot, config} <- [
          {"image_config", %{"provider" => "openai-images", "model" => "high-only"}},
          {"video_config", %{"provider" => "volcengine", "model" => "unpriced"}},
          {"image_ops_config",
           %{"quick_edit" => %{"provider" => "openai_images", "model" => "unpriced"}}}
        ] do
      view
      |> form("#media-settings-form", Map.put(empty, slot, Jason.encode!(config)))
      |> render_submit()

      assert render(view) =~ "needs an active positive price"
      assert SalixAgent.MediaSettings.get() == {:ok, %{}}
    end

    image = %{"provider" => "openai_images", "model" => "paid-image"}
    video = %{"provider" => "volcengine", "model" => "paid-video"}

    ops = %{
      "quick_edit" => %{
        "provider" => "openai-images",
        "model" => "high-only",
        "quality" => "high"
      },
      "remove_bg" => image
    }

    view
    |> form("#media-settings-form", %{
      "image_config" => Jason.encode!(image),
      "video_config" => Jason.encode!(video),
      "image_ops_config" => Jason.encode!(ops)
    })
    |> render_submit()

    assert render(view) =~ "Media settings saved."

    assert {:ok,
            %{"image_config" => ^image, "video_config" => ^video, "image_ops_config" => ^ops}} =
             SalixAgent.MediaSettings.get()

    view |> form("#media-settings-form", empty) |> render_submit()

    assert render(view) =~ "Media settings saved."
    assert SalixAgent.MediaSettings.get() == {:ok, %{}}

    byok = %{image | "model" => "tenant-image"} |> Map.put("credential_scope", "tenant")

    view
    |> form("#media-settings-form", %{"image_config" => Jason.encode!(byok)})
    |> render_submit()

    assert render(view) =~ "Media settings saved."
    assert {:ok, %{"image_config" => ^byok}} = SalixAgent.MediaSettings.get()
  end

  test "an operator can save media settings without a billing adapter", %{conn: conn} do
    SystemsRuntime.delete_env(:salix_agent, :media_billing_mod)
    {:ok, view, _html} = live(conn, "/dash/media-settings")
    image = %{"provider" => "openai", "model" => "standalone-image"}

    view
    |> form("#media-settings-form", %{"image_config" => Jason.encode!(image)})
    |> render_submit()

    assert render(view) =~ "Media settings saved."
    assert {:ok, %{"image_config" => ^image}} = SalixAgent.MediaSettings.get()
  end
end
