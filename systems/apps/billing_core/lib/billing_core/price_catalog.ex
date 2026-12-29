defmodule BillingCore.PriceCatalog do
  @moduledoc """
  Projects the shipped meter prices into the append-only billing catalog.

  Publish corrections as a new batch with a later or equal effective time.
  Price amounts are decimal strings in USD micros per meter unit. An omitted
  expiry leaves the price effective until a later price takes precedence.
  """

  alias BillingCore.PricingCoverage.Cache
  alias Ecto.Adapters.SQL

  @catalog_path Path.expand("../../priv/price_catalog.json", __DIR__)
  @external_resource @catalog_path
  @catalog @catalog_path |> File.read!() |> Jason.decode!()
  @llm_models Map.get(@catalog, "llm_models", %{})
  @public_prices Enum.group_by(
                   @catalog["entries"],
                   & &1["sku"],
                   fn price ->
                     {:ok, from, _} = DateTime.from_iso8601(price["effective_at"])
                     {from, price}
                   end
                 )

  @doc "Public billing metadata keyed by logical model id."
  def llm_model(id), do: @llm_models[id]

  @doc "Public prices for a logical model at the given time."
  def public_prices(id, at) do
    @public_prices
    |> Map.get(id, [])
    |> Enum.filter(fn {from, price} ->
      DateTime.compare(from, at) != :gt and current_until?(price["expires_at"], at)
    end)
    |> Enum.sort_by(&elem(&1, 0), {:desc, DateTime})
    |> Enum.uniq_by(fn {_from, price} ->
      Map.take(price, ~w(resource_kind provider component meter_unit))
    end)
    |> Enum.map(&elem(&1, 1))
  end

  defp current_until?(nil, _at), do: true

  defp current_until?(expires, at) do
    {:ok, until, _} = DateTime.from_iso8601(expires)
    DateTime.after?(until, at)
  end

  @insert """
  INSERT INTO meter_pricing_catalog (
    id, resource_kind, provider, sku, component, meter_unit, usd_micros_per_unit,
    credits_per_usd, effective_at, expires_at, version
  ) VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11)
  ON CONFLICT (id) DO NOTHING
  """

  @matches """
  SELECT ROW(resource_kind, provider, sku, component, meter_unit, usd_micros_per_unit,
             credits_per_usd, effective_at, expires_at, version)
         IS NOT DISTINCT FROM ROW($2::text, $3::text, $4::text, $5::text, $6::text,
                                  $7::numeric, $8::bigint, $9::timestamptz, $10::timestamptz,
                                  $11::text)
  FROM meter_pricing_catalog
  WHERE id = $1
  """

  @doc "Read the exact bytes shipped in the billing application."
  def contents!,
    do: :billing_core |> Application.app_dir("priv/price_catalog.json") |> File.read!()

  @doc "Apply one catalog batch atomically, accepting identical rows on retry."
  def project(repo, contents \\ contents!()) do
    rows = rows!(contents)

    result =
      repo.transaction(fn ->
        Enum.each(rows, fn row ->
          SQL.query!(repo, @insert, row)
          unless matches?(repo, row), do: repo.rollback(:price_catalog_conflict)
        end)
      end)

    case result do
      {:ok, :ok} -> Cache.clear()
      {:error, :price_catalog_conflict} = error -> error
    end
  end

  @doc "Project the shipped batch, raising on conflict so release cannot proceed."
  def project!(repo) do
    case project(repo) do
      :ok ->
        :ok

      {:error, :price_catalog_conflict} ->
        raise "price_catalog_conflict: publish a new batch version"
    end
  end

  @doc "Whether all immutable rows from the shipped batch are present and identical."
  def current?(repo, contents \\ contents!()) do
    Enum.all?(rows!(contents), &matches?(repo, &1))
  rescue
    error in Postgrex.Error ->
      case error.postgres do
        %{code: :undefined_table} -> false
        _ -> reraise error, __STACKTRACE__
      end
  end

  defp matches?(repo, row), do: SQL.query!(repo, @matches, row).rows == [[true]]

  defp rows!(contents) do
    case JSON.decode!(contents) do
      %{"batch_version" => batch, "entries" => entries}
      when is_integer(batch) and batch > 0 and batch <= 9_223_372_036_854_775_807 and
             is_list(entries) ->
        batch_text = Integer.to_string(batch)
        # Settlement compares text versions when prices share an effective time.
        version = "price-catalog-" <> String.pad_leading(batch_text, 19, "0")

        rows = Enum.map(entries, &row!(&1, batch_text, version))
        validate_cache_write_prices!(rows)
        Enum.sort(rows)

      _ ->
        raise ArgumentError, "invalid price catalog batch"
    end
  end

  defp row!(
         %{
           "resource_kind" => kind,
           "provider" => provider,
           "sku" => sku,
           "component" => component,
           "meter_unit" => unit,
           "usd_micros_per_unit" => amount,
           "effective_at" => effective
         } = entry,
         batch,
         version
       )
       when kind in ~w(llm image video audio 3d voice) and is_binary(provider) and provider != "" and
              is_binary(sku) and sku != "" and is_binary(component) and component != "" and
              is_binary(unit) and unit != "" and is_binary(amount) and is_binary(effective) do
    {:ok, effective_at, _} = DateTime.from_iso8601(effective)
    expires_at = parse_expiry!(entry["expires_at"])
    starts_at = DateTime.to_unix(effective_at, :microsecond)
    id = Enum.join([batch, kind, provider, sku, component, starts_at], ":")
    %Decimal{coef: coefficient} = price = Decimal.new(amount)

    unless is_integer(coefficient) and Decimal.compare(price, 0) != :lt and
             (is_nil(expires_at) or DateTime.after?(expires_at, effective_at)) do
      raise ArgumentError, "invalid price or effective period for #{id}"
    end

    [
      id,
      kind,
      provider,
      sku,
      component,
      unit,
      price,
      1_000_000,
      effective_at,
      expires_at,
      version
    ]
  end

  defp row!(_entry, _batch, _version), do: raise(ArgumentError, "invalid price catalog entry")

  defp validate_cache_write_prices!(rows) do
    prices =
      MapSet.new(rows, fn [_, kind, provider, sku, component, unit, _, _, from, until, _] ->
        {kind, provider, sku, component, unit, from, until}
      end)

    Enum.each(prices, fn
      {"llm", "catalog", "claude-" <> _ = sku, component, unit, from, until} ->
        case String.split(component, ":", parts: 2) do
          ["cache_write" | tier] ->
            one_hour = Enum.join(["cache_write_1h" | tier], ":")

            unless MapSet.member?(
                     prices,
                     {"llm", "catalog", sku, one_hour, unit, from, until}
                   ) do
              raise ArgumentError, "missing #{one_hour} price for #{sku} at #{from}"
            end

          _ ->
            :ok
        end

      _ ->
        :ok
    end)
  end

  defp parse_expiry!(nil), do: nil

  defp parse_expiry!(value) do
    {:ok, expiry, _} = DateTime.from_iso8601(value)
    expiry
  end
end
