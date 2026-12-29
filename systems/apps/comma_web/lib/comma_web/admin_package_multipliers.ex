defmodule CommaWeb.AdminPackageMultipliers do
  @moduledoc false

  alias BillingCommerce.PackageCatalog
  alias Comma.Billing.PricingV1

  @values ~w(0.125 0.25 0.32 0.4 0.5 0.625 0.64 0.8 1)
  @fields ~w(package_code version credit_multipliers_override expected_revision reason idempotency_key confirmation)

  def list do
    with {:ok, %{data: rows}} <- PackageCatalog.list_package_versions(%{issuable_only?: true}) do
      current = current_versions()

      {:ok,
       %{
         "data" =>
           for row <- rows, MapSet.member?(current, {row.package_code, row.version}) do
             public(row)
           end
       }}
    end
  end

  def put(conn) do
    attrs = conn.body_params || %{}
    target = target(attrs)

    CommaWeb.AdminModelCommand.run(conn, attrs, "billing_policy", target, &prepare/1, &execute/2)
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
    if MapSet.member?(current_versions(), {key.package_code, key.version}) do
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
    personal =
      PricingV1.purchasable_keys()
      |> Enum.map(&PricingV1.version_for_key/1)
      |> Enum.map(&{&1.package_code, &1.version})

    {code, version, _lookup} = List.last(BillingCore.TeamsAccess.self_serve_seat_products())
    MapSet.new([{code, version} | personal])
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
