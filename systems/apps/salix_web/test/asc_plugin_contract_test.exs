defmodule Salix.Control.AscPluginContractTest do
  use SystemsClock.Case, async: false

  alias Salix.Control.{Groups, Plugins, PluginSetup, Tenants}

  setup do
    previous_store = SystemsRuntime.get_env(:salix_store, :s3_backend)
    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)

    if SystemsRuntime.Proc.whereis(SalixStore.S3.Fake) do
      SalixStore.S3.Fake.reset()
    else
      start_supervised!(SalixStore.S3.Fake)
    end

    {:ok, tenant} = Tenants.create(%{"name" => "ASC Contract Test"})
    {:ok, group} = Groups.create(%{"name" => "ASC Group"}, tenant["tenant_id"])

    on_exit(fn ->
      if previous_store,
        do: SystemsRuntime.put_env(:salix_store, :s3_backend, previous_store),
        else: SystemsRuntime.delete_env(:salix_store, :s3_backend)
    end)

    %{tenant_id: tenant["tenant_id"], group_id: group["group_id"]}
  end

  test "app-store-connect is a zero-form task-based system plugin with clean runtime projection",
       %{tenant_id: tenant_id, group_id: group_id} do
    assert {:ok, definition} = Plugins.get_definition(tenant_id, group_id, "app-store-connect")
    assert definition["name"] == "App Store Connect"
    assert definition["default_enabled"] == false
    assert definition["ui"]["brand"] == "app-store-connect"
    assert definition["ui"]["category"] == "Developer"
    refute Map.has_key?(definition["ui"], "requires")
    assert definition["setup"] == nil
    assert PluginSetup.credential_setup(definition) == nil

    plugin_tools = [
      "asc.connect_from_browser",
      "asc.list_apps",
      "asc.get_metadata",
      "asc.list_reviews",
      "asc.list_iap",
      "asc.get_analytics",
      "asc.update_draft_metadata",
      "asc.reply_review",
      "asc.upload_screenshot",
      "asc.list_builds",
      "asc.list_beta_groups",
      "asc.list_beta_testers",
      "asc.manage_testflight_build",
      "asc.manage_beta_group",
      "asc.manage_beta_testers",
      "asc.enable_analytics",
      "asc.list_review_submissions",
      "asc.manage_review_submission",
      "asc.get_sales_report",
      "asc.list_ci_workflows",
      "asc.get_ci_build_details",
      "asc.manage_ci_build",
      "asc.get_app_info",
      "asc.list_app_clips",
      "asc.update_app_clip"
    ]

    zero_config_tools = ["asc.public_market", "asc.status", "asc.aso_nudge"]

    assert get_in(definition, ["refs", "tool_refs"]) == plugin_tools
    assert get_in(definition, ["refs", "skill_refs"]) == ["ios-aso"]

    # When app-store-connect is not installed (default disabled), only the plugin-gated
    # tools are disabled; the 3 zero-config tools remain discoverable and callable.
    assert {:ok, disabled_projection} =
             Plugins.runtime_projection(%{"tenant_id" => tenant_id, "group_id" => group_id})

    refute "asc." in disabled_projection["disabled_tool_prefixes"]

    for tool <- plugin_tools do
      assert tool in disabled_projection["disabled_tools"]
    end

    for tool <- zero_config_tools do
      refute tool in disabled_projection["disabled_tools"]

      refute Enum.any?(
               disabled_projection["disabled_tool_prefixes"],
               &String.starts_with?(tool, &1)
             )
    end

    assert Plugins.plugin_enabled?(tenant_id, group_id, "app-store-connect") == false
    assert {:ok, _} = Plugins.enable_group(tenant_id, group_id, "app-store-connect")
    assert Plugins.plugin_enabled?(tenant_id, group_id, "app-store-connect") == true

    assert {:ok, enabled_projection} =
             Plugins.runtime_projection(%{"tenant_id" => tenant_id, "group_id" => group_id})

    for tool <- plugin_tools do
      assert tool in enabled_projection["allowed_tools"]
      refute tool in enabled_projection["disabled_tools"]
    end

    assert {:ok, _} = Plugins.disable_group(tenant_id, group_id, "app-store-connect")
    assert Plugins.plugin_enabled?(tenant_id, group_id, "app-store-connect") == false
  end
end
