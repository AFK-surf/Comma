defmodule SalixIM.LegacyAppNameTest do
  @moduledoc """
  `SalixIM.ProviderConnects.replace_legacy_app_name/5` and its release entry
  (#5912): one CAS that replaces a Feishu or Lark connect's legacy `"Bridge"`
  `app_name` and leaves every other field of the record as it was.
  """
  use SystemsClock.Case, async: false

  alias SalixStore.{CasRecord, Keys}
  alias SalixIM.ProviderConnects

  import SalixIM.TestSupport.ProviderFixture, only: [seed_raw_connect: 4]

  setup do
    prev_s3 = SystemsRuntime.get_env(:salix_store, :s3_backend)
    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)
    start_supervised!(SalixStore.S3.Fake)

    on_exit(fn ->
      if prev_s3,
        do: SystemsRuntime.put_env(:salix_store, :s3_backend, prev_s3),
        else: SystemsRuntime.delete_env(:salix_store, :s3_backend)
    end)

    tenant = SalixAgent.TestSupport.new_tenant_id()
    group_id = SalixStore.Ids.new_group_id(tenant)

    legacy =
      seed_raw_connect(group_id, "imc-legacy", "feishu", %{
        "tenant_id" => tenant,
        "app_name" => "Bridge",
        "app_id" => "cli_legacy",
        "bot_open_id" => "ou_legacy",
        "events" => "socket",
        "owner_only" => true,
        "owner_open_id" => "ou_owner",
        "member_scope" => %{"mode" => "owner"},
        "status" => "connected",
        "last_error" => "",
        "connected_at" => 1,
        "webhook_url" => "",
        "disabled_at" => 2
      })

    {:ok, tenant: tenant, group_id: group_id, legacy: legacy}
  end

  defp key(group_id, connect_id), do: Keys.ctl_im_connect(group_id, connect_id)

  test "defaults to a dry run that writes nothing", %{
    tenant: tenant,
    group_id: group_id,
    legacy: legacy
  } do
    puts = length(SalixStore.S3.Fake.put_log())

    assert {:ok, %{result: :would_rename, provider: "feishu"}} =
             ProviderConnects.replace_legacy_app_name(tenant, group_id, "imc-legacy", "Acme Bot")

    assert CasRecord.get(key(group_id, "imc-legacy")) == {:ok, legacy}
    assert length(SalixStore.S3.Fake.put_log()) == puts
  end

  test "an applied run changes app_name and updated_at only, and a rerun writes nothing", %{
    tenant: tenant,
    group_id: group_id,
    legacy: legacy
  } do
    assert {:ok, %{result: :renamed, provider: "feishu"}} =
             ProviderConnects.replace_legacy_app_name(
               tenant,
               group_id,
               "imc-legacy",
               " Acme Bot ",
               dry_run: false
             )

    {:ok, renamed} = CasRecord.get(key(group_id, "imc-legacy"))
    assert renamed["app_name"] == "Acme Bot"

    assert Map.drop(renamed, ["app_name", "updated_at"]) ==
             Map.drop(legacy, ["app_name", "updated_at"])

    puts = length(SalixStore.S3.Fake.put_log())

    assert {:ok, %{result: :unchanged}} =
             ProviderConnects.replace_legacy_app_name(
               tenant,
               group_id,
               "imc-legacy",
               "Acme Bot",
               dry_run: false
             )

    assert length(SalixStore.S3.Fake.put_log()) == puts
    assert CasRecord.get(key(group_id, "imc-legacy")) == {:ok, renamed}
  end

  test "renames a Lark connect the same way", %{tenant: tenant, group_id: group_id} do
    seed_raw_connect(group_id, "imc-lark", "lark", %{
      "tenant_id" => tenant,
      "app_name" => "Bridge"
    })

    assert {:ok, %{result: :renamed, provider: "lark"}} =
             ProviderConnects.replace_legacy_app_name(tenant, group_id, "imc-lark", "Comma",
               dry_run: false
             )

    assert {:ok, %{"app_name" => "Comma"}} = CasRecord.get(key(group_id, "imc-lark"))
  end

  test "refuses every record it must not touch, and writes nothing", %{
    tenant: tenant,
    group_id: group_id
  } do
    custom =
      seed_raw_connect(group_id, "imc-custom", "feishu", %{
        "tenant_id" => tenant,
        "app_name" => "Custom Name"
      })

    deleted =
      seed_raw_connect(group_id, "imc-deleted", "feishu", %{
        "tenant_id" => tenant,
        "app_name" => "Bridge",
        "deleted_at" => 3
      })

    slack =
      seed_raw_connect(group_id, "imc-slack", "slack", %{
        "tenant_id" => tenant,
        "app_name" => "Bridge"
      })

    apply = [dry_run: false]

    assert {:error, :app_name_mismatch} =
             ProviderConnects.replace_legacy_app_name(tenant, group_id, "imc-custom", "X", apply)

    assert {:error, :deleted} =
             ProviderConnects.replace_legacy_app_name(tenant, group_id, "imc-deleted", "X", apply)

    assert {:error, :unsupported_provider} =
             ProviderConnects.replace_legacy_app_name(tenant, group_id, "imc-slack", "X", apply)

    assert {:error, :not_found} =
             ProviderConnects.replace_legacy_app_name(
               SalixAgent.TestSupport.new_tenant_id(),
               group_id,
               "imc-custom",
               "X",
               apply
             )

    assert {:error, :not_found} =
             ProviderConnects.replace_legacy_app_name(tenant, group_id, "imc-missing", "X", apply)

    for name <- ["", "  ", "Bridge", String.duplicate("a", 257)] do
      assert {:error, :invalid_app_name} =
               ProviderConnects.replace_legacy_app_name(
                 tenant,
                 group_id,
                 "imc-legacy",
                 name,
                 apply
               )
    end

    assert {:error, :invalid_options} =
             ProviderConnects.replace_legacy_app_name(tenant, group_id, "imc-legacy", "X",
               dry_run: "no"
             )

    assert CasRecord.get(key(group_id, "imc-custom")) == {:ok, custom}
    assert CasRecord.get(key(group_id, "imc-deleted")) == {:ok, deleted}
    assert CasRecord.get(key(group_id, "imc-slack")) == {:ok, slack}
    assert {:ok, %{"app_name" => "Bridge"}} = CasRecord.get(key(group_id, "imc-legacy"))
  end

  test "the release entry dry-runs unless apply: true and raises on a refusal", %{
    tenant: tenant,
    group_id: group_id
  } do
    started = [ensure_started: fn :salix_store -> {:ok, []} end]

    assert %{result: :would_rename} =
             SalixIM.Release.replace_legacy_app_name(
               tenant,
               group_id,
               "imc-legacy",
               "Acme Bot",
               started
             )

    assert {:ok, %{"app_name" => "Bridge"}} = CasRecord.get(key(group_id, "imc-legacy"))

    assert %{result: :renamed} =
             SalixIM.Release.replace_legacy_app_name(
               tenant,
               group_id,
               "imc-legacy",
               "Acme Bot",
               [apply: true] ++ started
             )

    assert {:ok, %{"app_name" => "Acme Bot"}} = CasRecord.get(key(group_id, "imc-legacy"))

    assert_raise RuntimeError, ~r/app_name_mismatch/, fn ->
      SalixIM.Release.replace_legacy_app_name(
        tenant,
        group_id,
        "imc-legacy",
        "Other",
        [apply: true] ++ started
      )
    end
  end
end
