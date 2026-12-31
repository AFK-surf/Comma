defmodule BillingCommerce.PackageCatalogTest do
  use SystemsClock.Case, async: false

  alias BillingCommerce.PackageCatalog

  setup do
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(BillingCore.Repo)
    seed_package("comma_monthly")
    :ok
  end

  test "package versions are immutable terms" do
    attrs = version_attrs("comma_monthly", "2026-06")

    assert {:ok, version} = PackageCatalog.create_package_version(attrs)
    assert version.grant_credits == 1_000
    assert version.usage_policy["llm_models"]["mode"] == "unrestricted"

    assert {:ok, duplicate} = PackageCatalog.create_package_version(attrs)
    assert duplicate.id == version.id
    assert duplicate.idempotent == true

    changed = %{attrs | grant_credits: 2_000}
    assert {:error, :package_version_immutable} = PackageCatalog.create_package_version(changed)
  end

  test "provider lookup keys and descriptions do not change immutable commercial terms" do
    attrs = version_attrs("comma_monthly", "2026-06")

    old = %{
      attrs
      | usage_policy:
          Map.merge(attrs.usage_policy, %{
            "stripe_lookup_key" => "cue_value_v1",
            "description" => "Old name"
          })
    }

    assert {:ok, version} = PackageCatalog.create_package_version(old)

    current = %{
      attrs
      | usage_policy:
          Map.merge(attrs.usage_policy, %{
            "stripe_lookup_key" => "comma_value_v1",
            "description" => "Comma name"
          })
    }

    assert {:ok, %{id: id}} = PackageCatalog.create_package_version(current)
    assert id == version.id
    assert {:ok, _} = BillingCommerce.sync_local_pricing_catalog(%{versions: [current]})
    assert {:ok, stored} = PackageCatalog.get_package_version(current)
    assert stored.usage_policy == old.usage_policy
    assert BillingCommerce.pricing_catalog_current?(%{versions: [current]})

    for changed <- [
          %{current | amount_minor: 3_000},
          %{current | grant_credits: 2_000},
          %{current | effective_at: ~U[2026-06-18 00:00:00Z]},
          Map.put(current, :expires_at, ~U[2026-07-01 00:00:00Z]),
          %{current | status: "inactive"}
        ] do
      refute BillingCommerce.pricing_catalog_current?(%{versions: [changed]})
      assert {:error, :package_version_immutable} = PackageCatalog.create_package_version(changed)
    end

    restricted = %{
      current
      | usage_policy:
          Map.put(current.usage_policy, "llm_models", %{
            "mode" => "allowlist",
            "models" => ["model_one"]
          })
    }

    refute BillingCommerce.pricing_catalog_current?(%{versions: [restricted]})

    assert {:error, :package_version_immutable} =
             PackageCatalog.create_package_version(restricted)
  end

  test "lists only latest issuable package versions" do
    assert {:ok, _} =
             PackageCatalog.create_package_version(version_attrs("comma_monthly", "2026-05"))

    assert {:ok, current} =
             PackageCatalog.create_package_version(version_attrs("comma_monthly", "2026-06"))

    seed_package("comma_expired")

    assert {:ok, _} =
             PackageCatalog.create_package_version(
               version_attrs("comma_expired", "2026-05")
               |> Map.put(:expires_at, ~U[2026-06-01 00:00:00Z])
             )

    assert {:ok, %{data: versions}} =
             PackageCatalog.list_package_versions(%{
               surface: "comma",
               issuable_only?: true,
               latest_per_package?: true,
               at: ~U[2026-06-18 00:00:00Z]
             })

    listed_versions = Map.new(versions, &{&1.package_code, &1})

    assert listed_versions["comma_monthly"].id == current.id
    assert listed_versions["comma_monthly"].package_name == "Comma Monthly"
    refute Map.has_key?(listed_versions, "comma_expired")
  end

  test "exact version filter keeps the joined catalog and issuance conditions" do
    assert {:ok, _} =
             PackageCatalog.create_package_version(
               version_attrs("comma_monthly", "old")
               |> Map.put(:expires_at, ~U[2026-06-19 00:00:00Z])
             )

    assert {:ok, _} =
             PackageCatalog.create_package_version(
               version_attrs("comma_monthly", "new")
               |> Map.put(:effective_at, ~U[2026-06-19 00:00:00Z])
             )

    filters = %{issuable_only?: true, at: ~U[2026-06-20 00:00:00Z], surface: "comma"}
    assert {:ok, %{data: rows}} = PackageCatalog.list_package_versions(filters)
    expected = Enum.filter(rows, &(&1.package_code == "comma_monthly" and &1.version == "new"))
    assert [%{package_name: "Comma Monthly"}] = expected

    assert {:ok, %{data: ^expected}} =
             PackageCatalog.list_package_versions(
               Map.put(filters, :version_key, {"comma_monthly", "new"})
             )

    assert {:ok, %{data: []}} =
             PackageCatalog.list_package_versions(
               Map.put(filters, :version_key, {"comma_monthly", "old"})
             )

    assert {:ok, _} =
             PackageCatalog.create_package(%{
               code: "comma_monthly",
               surface: "comma",
               status: "inactive"
             })

    assert {:ok, %{data: []}} =
             PackageCatalog.list_package_versions(
               Map.put(filters, :version_key, {"comma_monthly", "new"})
             )
  end

  defp seed_package(code) do
    {:ok, _} =
      PackageCatalog.create_package(%{
        code: code,
        surface: "comma",
        name: "Comma Monthly"
      })
  end

  defp version_attrs(package_code, version) do
    %{
      package_code: package_code,
      version: version,
      surface: "comma",
      kind: "subscription",
      billing_period: "month",
      grant_credits: 1_000,
      grant_period: "current_period",
      currency: "usd",
      amount_minor: 2_000,
      usage_policy: %{
        "llm_models" => %{"mode" => "unrestricted", "models" => []}
      },
      effective_at: ~U[2026-06-17 00:00:00Z],
      status: "active"
    }
  end
end
