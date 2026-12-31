defmodule CommaWeb.AdminModels do
  @moduledoc false

  alias BillingCommerce.PackageCatalog
  alias BillingCore.{HostedModels, PriceCatalog, Pricing, PricingCoverage}
  alias BillingCore.Entitlements.Policy
  alias Comma.Billing.{PricingV1, RouterModels}

  alias SalixAgent.{
    AccountPool,
    MediaBilling,
    MediaSettings,
    Models,
    PlatformModels,
    SubscriptionStore
  }

  @envelope ~w(reason idempotency_key confirmation)
  @media_slots %{"image" => "image_config", "video" => "video_config", "3d" => "3d_config"}
  @personal_plans ~w(comma_personal comma_plus comma_pro comma_ultra)
  @fixed_plans %{
    "free" => {"class:personal_free", nil},
    "cft" => {"class:cft", nil}
  }

  def providers do
    with {:ok, snapshot} <- snapshot() do
      {:ok, Map.take(snapshot, ["profiles", "truncated"])}
    end
  end

  def provider(id),
    do: with({:ok, record} <- api_key(id), do: {:ok, SubscriptionStore.public(record)})

  def write_provider(conn, operation, id \\ nil) do
    attrs = conn.body_params || %{}
    target = id || "platform"

    run(conn, attrs, "provider_profile", target, "#{operation}-provider:#{target}", fn command_id,
                                                                                       data ->
      case operation do
        :create -> create_profile(command_id, data)
        :update -> edit_profile(id, data)
        :delete -> delete_profile(id, data)
      end
    end)
  end

  defp create_profile(command_id, %{"source" => source} = data) when is_binary(source) do
    AccountPool.create_platform_key(
      command_id,
      Map.put(data, "credential_kind", "provider_api_key")
    )
  end

  defp create_profile(_, _), do: {:error, :invalid_input}

  defp edit_profile(id, data) do
    with {:ok, record} <- api_key(id),
         {:ok, disabled_models} <- models_to_remove(data, record),
         :ok <- check_removal(id, disabled_models) do
      AccountPool.update(tenant(), id, data)
    end
  end

  defp models_to_remove(%{"disabled" => true}, _record), do: {:ok, :all}

  defp models_to_remove(%{"disabled_models" => models}, record) when is_list(models) do
    if Enum.all?(models, &is_binary/1),
      do: {:ok, models -- List.wrap(record["disabled_models"])},
      else: {:error, :invalid_input}
  end

  defp models_to_remove(%{"disabled_models" => _}, _record), do: {:error, :invalid_input}

  defp models_to_remove(%{"route_overrides" => overrides}, record) when is_map(overrides) do
    after_update = Map.put(record, "route_overrides", overrides)
    {:ok, AccountPool.profile_models(record) -- AccountPool.profile_models(after_update)}
  end

  defp models_to_remove(_data, _record), do: {:ok, []}

  defp delete_profile(id, %{"version" => version} = data) when map_size(data) == 1 do
    with {:ok, _record} <- api_key(id),
         :ok <- check_removal(id, :all),
         {:ok, _} <- AccountPool.delete(tenant(), id, version) do
      {:ok, %{"id" => id, "deleted" => true}}
    end
  end

  defp delete_profile(_id, _data), do: {:error, :invalid_input}

  defp check_removal(_id, []), do: :ok

  defp check_removal(id, removed) do
    with {:ok, settings} <- PlatformModels.get(),
         {:ok, snapshot} <- AccountPool.platform_snapshot(settings),
         {:ok, defaults} <- CommaWeb.AdminHostedModelEndpoints.default_models() do
      pins = Map.values(settings["tiers"] || %{})

      pinned? =
        Enum.any?(pins, fn entry ->
          entry["profile_id"] == id and
            (removed == :all or entry["model"] in removed or entry["fallback_model"] in removed)
        end)

      last_route? =
        Enum.any?(snapshot["models"], fn row ->
          active? =
            (snapshot["route_table"]["enabled"] and row["in_route_table"]) or
              row["id"] in defaults

          active? and (removed == :all or row["id"] in removed) and
            match?([%{"profile_id" => ^id}], row["serving"])
        end)

      if pinned? or last_route?, do: {:error, :model_in_use}, else: :ok
    end
  end

  def defaults do
    with {:ok, settings} <- PlatformModels.get(),
         {:ok, media} <- MediaSettings.get(),
         {:ok, voice} <- SalixVoice.Settings.redacted(),
         {:ok, free} <- RouterModels.get() do
      {:ok,
       settings
       |> Map.put_new("tiers", %{})
       |> Map.put("media_defaults", public_media_defaults(media, voice, settings))
       |> Map.put("free_router_models", free)}
    end
  end

  def put_defaults(conn) do
    run(
      conn,
      conn.body_params || %{},
      "platform_defaults",
      "platform",
      "update-platform-defaults:platform",
      fn _, data ->
        with {:ok, _} <- update_defaults(data), do: defaults()
      end
    )
  end

  defp update_defaults(%{"free_router_models" => free} = data)
       when map_size(data) == 1 and is_map(free) do
    RouterModels.update(free)
  end

  defp update_defaults(%{"media_defaults" => %{"voice" => model} = slots} = data)
       when map_size(data) == 1 and map_size(slots) == 1 and is_binary(model) and
              byte_size(model) <= 256 do
    case String.trim(model) do
      "" -> {:error, :invalid_platform_models}
      model -> SalixVoice.Settings.update(%{"gpt_live_model" => model})
    end
  end

  defp update_defaults(%{"media_defaults" => %{"audio" => entry} = slots} = data)
       when map_size(data) == 1 and map_size(slots) == 1 do
    with {:ok, current} <- PlatformModels.get() do
      tiers = Map.put(current["tiers"] || %{}, "transcription", entry)
      put_platform_defaults(current, Map.put(current, "tiers", tiers))
    end
  end

  defp update_defaults(%{"media_defaults" => slots} = data)
       when map_size(data) == 1 and is_map(slots) and map_size(slots) > 0 do
    if Enum.all?(slots, fn {slot, model} ->
         Map.has_key?(@media_slots, slot) and
           (is_nil(model) or (is_binary(model) and byte_size(model) in 1..200))
       end) do
      models = Map.new(slots, fn {slot, model} -> {Map.fetch!(@media_slots, slot), model} end)

      with {:ok, current} <- MediaSettings.get(),
           next = MediaSettings.with_models(current, models),
           :ok <- MediaBilling.validate_settings(current, next) do
        MediaSettings.update_models(models, current)
      end
    else
      {:error, :invalid_platform_models}
    end
  end

  defp update_defaults(data) do
    with true <- map_size(data) > 0 and Map.keys(data) -- ~w(name tiers) == [],
         {:ok, current} <- PlatformModels.get() do
      put_platform_defaults(current, Map.merge(current, data))
    else
      false -> {:error, :invalid_platform_models}
      {:error, _} = error -> error
    end
  end

  defp put_platform_defaults(current, next) do
    with :ok <- validate_pins(Map.get(next, "tiers", %{})),
         :ok <-
           MediaBilling.validate_transcription(
             get_in(current, ["tiers", "transcription"]),
             get_in(next, ["tiers", "transcription"])
           ) do
      PlatformModels.put(next, current)
    end
  end

  defp public_media_defaults(media, voice, settings) do
    @media_slots
    |> Map.new(fn {slot, key} -> {slot, get_in(media, [key, "model"])} end)
    |> Map.put("voice", voice["gpt_live_model"])
    |> Map.put("audio", get_in(settings, ["tiers", "transcription"]))
  end

  defp validate_pins(pins) when is_map(pins) do
    if Enum.all?(pins, fn
         {_slot, nil} ->
           true

         {_slot, %{"profile_id" => id, "model" => model} = entry}
         when is_binary(id) and is_binary(model) ->
           with {:ok, %{"disabled" => false} = record} <- api_key(id) do
             not Enum.any?(
               List.wrap(record["disabled_models"]),
               &(&1 in [model, entry["fallback_model"]])
             )
           else
             _ -> false
           end

         _ ->
           false
       end),
       do: :ok,
       else: {:error, :invalid_platform_models}
  end

  defp validate_pins(_), do: {:error, :invalid_platform_models}

  def catalog do
    with {:ok, snapshot} <- snapshot() do
      by_model = Map.new(snapshot["models"], &{&1["id"], &1})
      routes = Map.new(snapshot["profiles"], &{&1["id"], &1["route_overrides"] || %{}})
      at = SystemsClock.utc_now()

      data =
        Enum.map(Models.list(), fn model ->
          id = model["id"]
          availability = by_model[id] || %{}
          serving = availability["serving"] || []
          off = availability["off"] || []
          public = Map.take(model, ~w(id name vendor family capabilities input output))

          Map.merge(public, %{
            "logical_model_id" => id,
            "prices" => PriceCatalog.public_prices(id, at),
            "routes" =>
              Enum.map(
                serving ++ off,
                &Map.put(&1, "route_override", get_in(routes, [&1["profile_id"], id]))
              )
          })
        end)

      {:ok, %{"data" => data, "truncated" => snapshot["truncated"]}}
    end
  end

  def preview(%{"plan_code" => code, "logical_model_id" => model}) do
    with {:ok, {policy_key, version}} <- plan(code),
         {:ok, model_meta} <- Models.get(model),
         {:ok, policy} <- plan_policy(policy_key),
         {:ok, usage} <- usage_policy(version),
         {:ok, routes} <- AccountPool.platform_routes(model),
         now = SystemsClock.utc_now(),
         {:ok, priced_routes} <- priced_routes(routes, model, model_meta, now) do
      allowed = Models.policy_allows?(policy, model)

      multiplier =
        Policy.credit_multiplier(usage, "llm", billing_sku(priced_routes, model), model)

      {:ok,
       %{
         "plan_code" => code,
         "logical_model_id" => model,
         "allowed" => allowed,
         "admitted" => allowed and priced_routes != [],
         "credit_multiplier" => Decimal.to_string(multiplier, :normal),
         "prices" => PriceCatalog.public_prices(model, now),
         "provider_chain" => if(allowed, do: priced_routes, else: [])
       }}
    else
      :error -> {:error, :not_found}
      {:error, _} = error -> error
    end
  end

  def preview(_), do: {:error, :invalid_input}

  defp plan(code) when code in ["team", "bridge_team_workspace_seat"] do
    {package, version, _lookup} = List.last(BillingCore.TeamsAccess.self_serve_seat_products())
    {:ok, {"class:team_workspace", {package, version}}}
  end

  defp plan(code) when is_binary(code) do
    normalized = if String.starts_with?(code, "comma_"), do: code, else: "comma_" <> code

    cond do
      Map.has_key?(@fixed_plans, code) ->
        Map.fetch(@fixed_plans, code)

      normalized in @personal_plans ->
        version =
          PricingV1.purchasable_keys()
          |> Enum.map(&PricingV1.version_for_key/1)
          |> Enum.find(&(&1.package_code == normalized))

        if version,
          do: {:ok, {"package:" <> normalized, {normalized, version.version}}},
          else: :error

      true ->
        :error
    end
  end

  defp plan(_), do: :error

  defp plan_policy(key) do
    case HostedModels.get(key) do
      {:ok, row} ->
        HostedModels.normalize(row.policy)

      {:error, :not_found}
      when key in ["package:comma_plus", "package:comma_pro", "package:comma_ultra"] ->
        {:ok, HostedModels.unrestricted()}

      {:error, :not_found} ->
        {:error, :hosted_model_policy_unavailable}

      error ->
        error
    end
  end

  defp usage_policy(nil), do: {:ok, %{}}

  defp usage_policy({code, version}) do
    with {:ok, row} <- PackageCatalog.get_package_version(%{package_code: code, version: version}),
         do: {:ok, PackageCatalog.effective_usage_policy(row)}
  end

  defp priced_routes(routes, model, model_meta, at) do
    Enum.reduce_while(routes, {:ok, []}, fn route, {:ok, priced} ->
      {provider, sku, _vendor} = Pricing.llm_identity(model, route["provider"], route["sku"])

      case PricingCoverage.check_llm_route(provider, sku, at: at, model_meta: model_meta) do
        {:ok, %{complete?: true}} -> {:cont, {:ok, [route | priced]}}
        {:ok, %{complete?: false}} -> {:cont, {:ok, priced}}
        {:error, _} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, priced} -> {:ok, Enum.reverse(priced)}
      {:error, _} = error -> error
    end
  end

  defp billing_sku([%{"provider" => provider, "sku" => sku} | _], model) do
    {_provider, billing_sku, _vendor} = Pricing.llm_identity(model, provider, sku)
    billing_sku
  end

  defp billing_sku(_, _), do: nil

  defp snapshot do
    with {:ok, settings} <- PlatformModels.get(), do: AccountPool.platform_snapshot(settings)
  end

  defp api_key(id) do
    case SubscriptionStore.get(tenant(), id) do
      {:ok, %{"credential" => "api_key"} = record} -> {:ok, record}
      {:ok, _} -> {:error, :not_found}
      error -> error
    end
  end

  defp tenant, do: AccountPool.platform_tenant()

  defp run(conn, attrs, target_type, target, confirmation, write) do
    CommaWeb.AdminModelCommand.run(
      conn,
      attrs,
      target_type,
      target,
      fn attrs ->
        data = Map.drop(attrs, @envelope)

        {:ok,
         %{
           command: data,
           target_type: target_type,
           target_id: target,
           expected_confirmation: confirmation,
           fingerprint: Map.put(data, "operation", confirmation)
         }}
      end,
      fn command_id, data ->
        # Serialize changes to Profiles and defaults across admin requests.
        Ecto.Adapters.SQL.query!(Comma.Repo, "SELECT pg_advisory_xact_lock($1)", [2_708_215_165])

        with {:ok, value} <- write.(command_id, data),
             :ok <- Comma.Admin.record_receipt(command_id, %{"result" => value}) do
          {:ok, value}
        else
          {:error, :account_in_use} -> {:error, :model_in_use}
          {:error, _} = error -> error
        end
      end
    )
  end
end
