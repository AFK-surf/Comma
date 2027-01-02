defmodule CommaWeb.AdminPackageMultipliers do
  @moduledoc false

  alias BillingCommerce.{PackageCatalog, ProviderPrices}
  alias Comma.Billing.PricingV1

  @values ~w(0.125 0.25 0.32 0.4 0.5 0.625 0.64 0.8 1)
  @fields ~w(package_code version credit_multipliers_override expected_revision reason idempotency_key confirmation)

  @sale_fields ~w(package_code version purchasable reason idempotency_key confirmation)

  def list do
    with {:ok, %{data: rows}} <- list_issuable_versions() do
      current = current_versions()

      prices =
        current
        |> Map.values()
        |> ProviderPrices.list_stripe_prices()
        |> Map.new(&{&1.provider_lookup_key, &1})

      {:ok,
       %{
         "data" =>
           for row <- rows, key = {row.package_code, row.version}, Map.has_key?(current, key) do
             case prices[current[key]] do
               %{package_code: code, package_version: version} = price
               when {code, version} == key ->
                 public_sale(row, price)

               _ ->
                 public_sale(row, nil)
             end
           end
       }}
    end
  end

  def put(conn) do
    attrs = conn.body_params || %{}
    target = target(attrs)

    CommaWeb.AdminModelCommand.run(conn, attrs, "billing_policy", target, &prepare/1, &execute/2)
  end

  def put_purchasable(conn) do
    attrs = conn.body_params || %{}

    CommaWeb.AdminModelCommand.run(
      conn,
      attrs,
      "billing_policy",
      target(attrs),
      &prepare_purchasable/1,
      &execute_purchasable/2,
      {:package_sale, &reserve_purchasable/1}
    )
  end

  defp prepare_purchasable(attrs) do
    with [] <- Map.keys(attrs) -- @sale_fields,
         %{"package_code" => code, "version" => version, "purchasable" => purchasable} <- attrs,
         true <- is_binary(code) and is_binary(version) and is_boolean(purchasable) do
      target = target(attrs)

      {:ok,
       %{
         command: {{code, version}, purchasable},
         target_type: "billing_policy",
         target_id: target,
         expected_confirmation: "update-package-purchasable:#{target}",
         fingerprint: Map.take(attrs, ~w(package_code version purchasable))
       }}
    else
      _ -> {:error, :invalid_package_purchasable}
    end
  end

  defp reserve_purchasable({{code, version} = key, _purchasable}) do
    with {:ok, lookup_key} <- Map.fetch(current_versions(), key),
         {:ok, _row} <- issuable_version(key),
         [%{package_code: ^code, package_version: ^version} = price] <-
           ProviderPrices.list_stripe_prices([lookup_key]) do
      {:ok, %{"lookup_key" => lookup_key, "provider_price_id" => price.provider_price_id}}
    else
      :error -> {:error, :historical_package_version}
      {:error, _} = error -> error
      _ -> {:error, :provider_price_not_synced}
    end
  end

  defp execute_purchasable(command_id, {{key, purchasable}, effect}) do
    with :ok <-
           BillingStripe.update_purchasable(
             effect["provider_price_id"],
             purchasable,
             command_id,
             effect["attempt"]
           ) do
      {:ok, fn -> commit_purchasable(key, purchasable, effect) end}
    end
  end

  defp commit_purchasable(
         {code, version} = key,
         purchasable,
         %{"lookup_key" => lookup, "provider_price_id" => price_id}
       ) do
    started = SystemsClock.monotonic_time()

    result =
      with {:ok, %{data: [row]}} <- PackageCatalog.list_package_versions(%{version_key: key}) do
        ProviderPrices.with_locked_stripe_price(lookup, fn
          %{package_code: ^code, package_version: ^version, provider_price_id: ^price_id} = price ->
            with {:ok, updated} <- ProviderPrices.put_locked_sale_flag(price, purchasable),
                 do: {:ok, public_sale(row, updated)}

          _ ->
            {:error, :provider_price_not_synced}
        end)
      else
        _ -> {:error, :billing_policy_unavailable}
      end

    outcome =
      case result do
        {:ok, _} -> :ok
        {:error, _} -> :error
      end

    CommaProduct.Telemetry.emit_operation(
      :admin_package_sale_writeback,
      outcome,
      SystemsClock.monotonic_time() - started
    )

    result
  end

  defp list_issuable_versions do
    case PackageCatalog.list_package_versions(%{issuable_only?: true}) do
      {:ok, _} = result -> result
      {:error, _} -> {:error, :billing_policy_unavailable}
    end
  end

  defp issuable_version({code, version} = key) do
    case PackageCatalog.list_package_versions(%{issuable_only?: true, version_key: key}) do
      {:ok, %{data: [row]}} ->
        case PackageCatalog.ensure_issuable(row, SystemsClock.utc_now()) do
          :ok -> {:ok, row}
          {:error, _} -> {:error, :historical_package_version}
        end

      {:ok, %{data: []}} ->
        case PackageCatalog.get_package_version(%{package_code: code, version: version}) do
          {:error, :not_found} -> {:error, :provider_price_not_synced}
          {:ok, _} -> {:error, :historical_package_version}
        end

      {:error, _} ->
        {:error, :billing_policy_unavailable}
    end
  end

  defp prepare(attrs) do
    with [] <- Map.keys(attrs) -- @fields,
         %{
           "package_code" => code,
           "version" => version,
           "expected_revision" => revision,
           "credit_multipliers_override" => override
         } <- attrs,
         true <- is_binary(code) and is_binary(version),
         true <- is_integer(revision) and revision in 0..9_223_372_036_854_775_806,
         {:ok, override} <- normalize_override(override) do
      target = target(attrs)

      {:ok,
       %{
         command: {%{package_code: code, version: version}, override, revision},
         target_type: "billing_policy",
         target_id: target,
         expected_confirmation: "update-package-multipliers:#{target}",
         fingerprint:
           Map.put(
             Map.take(attrs, ~w(package_code version expected_revision)),
             "credit_multipliers_override",
             override
           )
       }}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_package_multiplier_override}
    end
  end

  defp target(%{"package_code" => code, "version" => version})
       when is_binary(code) and is_binary(version),
       do: "#{code}:#{version}"

  defp target(_), do: "package-multipliers"

  defp execute(command_id, {key, override, revision}) do
    with {:ok, existing} <- authorized_version(key),
         {:ok, row} <- apply_override(existing, key, override, revision, command_id) do
      result = public(row)

      with :ok <- Comma.Admin.record_receipt(command_id, %{"result" => result}) do
        {:ok, result}
      end
    end
  end

  defp authorized_version(key) do
    if Map.has_key?(current_versions(), {key.package_code, key.version}) do
      case PackageCatalog.get_package_version(key) do
        {:ok, %{kind: "subscription"} = row} ->
          case PackageCatalog.ensure_issuable(row, SystemsClock.utc_now()) do
            :ok -> {:ok, row}
            {:error, _} -> {:error, :historical_package_version}
          end

        {:ok, _} ->
          {:error, :one_time_package}

        {:error, _} ->
          {:error, :historical_package_version}
      end
    else
      {:error, :historical_package_version}
    end
  end

  defp apply_override(
         %{override_updated_by_command_id: command_id} = row,
         _key,
         _override,
         _revision,
         command_id
       ),
       do: {:ok, row}

  defp apply_override(_row, key, override, revision, command_id),
    do: PackageCatalog.put_multiplier_override(key, override, revision, command_id)

  defp current_versions do
    purchasable = MapSet.new(PricingV1.purchasable_keys())

    personal =
      for version <- PricingV1.catalog().versions,
          MapSet.member?(purchasable, version.provider_lookup_key),
          into: %{} do
        {{version.package_code, version.version}, version.provider_lookup_key}
      end

    {code, version, lookup} = List.last(BillingCore.TeamsAccess.self_serve_seat_products())
    Map.put(personal, {code, version}, lookup)
  end

  defp public_sale(row, price) do
    synced? = price != nil

    Map.merge(public(row), %{
      "surface" => row.surface,
      "package_name" => row.package_name,
      "billing_period" => row.billing_period,
      "amount_minor" => row.amount_minor,
      "currency" => row.currency,
      "grant_credits" => row.grant_credits,
      "stripe_synced" => synced?,
      "provider_price_id" => price && price.provider_price_id,
      "purchasable" => synced? and price.metadata["comma_purchasable"] == true,
      "purchasable_editable" => synced?
    })
  end

  defp public(row) do
    %{
      "package_code" => row.package_code,
      "version" => row.version,
      "kind" => row.kind,
      "editable" => row.kind == "subscription",
      "default_multiplier" => "1",
      "baseline_credit_multipliers" => multipliers(row.usage_policy),
      "credit_multipliers_override" => row.credit_multipliers_override,
      "effective_credit_multipliers" => multipliers(PackageCatalog.effective_usage_policy(row)),
      "override_revision" => row.override_revision,
      "override_updated_at" => row.override_updated_at,
      "override_updated_by_command_id" => row.override_updated_by_command_id
    }
  end

  def multipliers(policy), do: get_in(policy, ["usage_credits", "credit_multipliers"]) || %{}

  defp normalize_override(nil), do: {:ok, nil}

  defp normalize_override(override) when is_map(override) do
    Enum.reduce_while(override, {:ok, %{}}, fn {key, raw}, {:ok, acc} ->
      with :ok <- validate_key(key),
           {:ok, multiplier} <- normalize_value(raw),
           true <- multiplier == "1" or not protected_resource?(key) do
        {:cont, {:ok, Map.put(acc, key, multiplier)}}
      else
        false -> {:halt, {:error, :protected_resource_multiplier}}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp normalize_override(_), do: {:error, :invalid_package_multiplier_override}

  defp validate_key("llm:*"), do: :ok

  defp validate_key(key) when is_binary(key) do
    cond do
      String.contains?(key, "*") -> {:error, :invalid_multiplier_wildcard}
      key =~ ~r/\A[^\s:*]+:[^\s*]+\z/u -> :ok
      true -> {:error, :invalid_package_multiplier_override}
    end
  end

  defp validate_key(_), do: {:error, :invalid_package_multiplier_override}

  defp protected_resource?("vm:" <> _), do: true
  defp protected_resource?("storage:" <> _), do: true
  defp protected_resource?(_), do: false

  defp normalize_value(raw) when is_number(raw), do: normalize_value(to_string(raw))

  defp normalize_value(raw) when is_binary(raw) and byte_size(raw) <= 24 do
    with true <- raw =~ ~r/\A[01](?:\.\d+)?\z/,
         {value, ""} <- Decimal.parse(raw),
         canonical <- value |> Decimal.normalize() |> Decimal.to_string(:normal),
         true <- canonical in @values do
      {:ok, canonical}
    else
      _ -> {:error, :invalid_multiplier_value}
    end
  end

  defp normalize_value(_), do: {:error, :invalid_multiplier_value}
end
