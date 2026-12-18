defmodule SalixAgent.AppStoreConnect.Catalog do
  @moduledoc """
  App Store Connect app catalog, App Information, In-App Purchases / Subscriptions,
  and App Clips.
  """

  alias SalixAgent.AppStoreConnect.HTTP

  @valid_app_clip_actions ~w(OPEN VIEW PLAY)

  @doc "List apps accessible to the API key (`GET /v1/apps`)."
  @spec list_apps(map(), keyword()) :: {:ok, [map()]} | {:error, term()}
  def list_apps(credentials, opts \\ []) when is_map(credentials) and is_list(opts) do
    limit = HTTP.clamp_int(Keyword.get(opts, :limit), 200, 1, 200)

    query = [
      {"fields[apps]", "name,bundleId,sku,primaryLocale"},
      {"limit", Integer.to_string(limit)}
    ]

    with {:ok, body} <- HTTP.asc_request(credentials, :get, "/apps", query, nil, opts) do
      apps =
        body
        |> Map.get("data", [])
        |> List.wrap()
        |> Enum.map(fn item ->
          attrs = Map.get(item, "attributes") || %{}

          %{
            "id" => Map.get(item, "id"),
            "name" => Map.get(attrs, "name"),
            "bundle_id" => Map.get(attrs, "bundleId"),
            "sku" => Map.get(attrs, "sku"),
            "primary_locale" => Map.get(attrs, "primaryLocale")
          }
        end)

      {:ok, apps}
    end
  end

  @doc "Inspect App Information (categories, age rating, availability, price schedule) for `app_id`."
  @spec get_app_info(map(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def get_app_info(credentials, app_id, opts \\ [])
      when is_map(credentials) and is_binary(app_id) and is_list(opts) do
    with :ok <- HTTP.validate_id(app_id, :invalid_app_id),
         {:ok, infos_resp} <-
           HTTP.asc_request(
             credentials,
             :get,
             "/apps/#{app_id}/appInfos",
             [
               {"include", "primaryCategory,secondaryCategory,ageRatingDeclaration"},
               {"limit", "5"}
             ],
             nil,
             opts
           ) do
      categories_by_id = HTTP.index_included(infos_resp, "appCategories")
      age_by_id = HTTP.index_included(infos_resp, "ageRatingDeclarations")

      app_infos =
        infos_resp
        |> Map.get("data", [])
        |> List.wrap()
        |> Enum.map(fn info ->
          attrs = Map.get(info, "attributes") || %{}
          pri_id = HTTP.relationship_id(info, "primaryCategory")
          sec_id = HTTP.relationship_id(info, "secondaryCategory")
          age_id = HTTP.relationship_id(info, "ageRatingDeclaration")
          age_obj = age_id && Map.get(age_by_id, age_id)

          %{
            "id" => Map.get(info, "id"),
            "app_store_state" => Map.get(attrs, "appStoreState"),
            "primary_category" =>
              pri_id && Map.get(categories_by_id, pri_id) |> category_id_or_self(pri_id),
            "secondary_category" =>
              sec_id && Map.get(categories_by_id, sec_id) |> category_id_or_self(sec_id),
            "age_rating_declaration" => age_obj && Map.get(age_obj, "attributes")
          }
        end)

      {:ok,
       %{
         "app_id" => app_id,
         "app_infos" => app_infos,
         "availability" => fetch_availability_summary(credentials, app_id, opts),
         "price_schedule" => fetch_price_schedule_summary(credentials, app_id, opts)
       }}
    end
  end

  @doc "List In-App Purchases (v2) and Subscription Groups for `app_id`."
  @spec list_iap(map(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def list_iap(credentials, app_id, opts \\ [])
      when is_map(credentials) and is_binary(app_id) and is_list(opts) do
    with :ok <- HTTP.validate_id(app_id, :invalid_app_id),
         {:ok, iap_resp} <-
           HTTP.asc_request(
             credentials,
             :get,
             "/apps/#{app_id}/inAppPurchasesV2",
             [{"limit", "200"}],
             nil,
             opts
           ),
         {:ok, sub_resp} <-
           HTTP.asc_request(
             credentials,
             :get,
             "/apps/#{app_id}/subscriptionGroups",
             [{"include", "subscriptions"}, {"limit", "50"}],
             nil,
             opts
           ) do
      in_app_purchases =
        iap_resp
        |> Map.get("data", [])
        |> List.wrap()
        |> Enum.map(fn item ->
          attrs = Map.get(item, "attributes") || %{}
          iap_id = Map.get(item, "id")

          %{
            "id" => iap_id,
            "name" => Map.get(attrs, "name"),
            "product_id" => Map.get(attrs, "productId"),
            "in_app_purchase_type" => Map.get(attrs, "inAppPurchaseType"),
            "state" => Map.get(attrs, "state"),
            "asc_url" => asc_iap_url(app_id, iap_id)
          }
        end)
        |> enrich_base_prices(&fetch_iap_base_price(credentials, &1, opts))

      included_subs = HTTP.index_included(sub_resp, "subscriptions")

      subscription_groups =
        sub_resp
        |> Map.get("data", [])
        |> List.wrap()
        |> Enum.map(fn group ->
          attrs = Map.get(group, "attributes") || %{}

          subs =
            group
            |> HTTP.relationship_ids("subscriptions")
            |> Enum.map(&Map.get(included_subs, &1))
            |> Enum.reject(&is_nil/1)
            |> Enum.map(fn sub ->
              s_attrs = Map.get(sub, "attributes") || %{}
              sub_id = Map.get(sub, "id")

              %{
                "id" => sub_id,
                "name" => Map.get(s_attrs, "name"),
                "product_id" => Map.get(s_attrs, "productId"),
                "subscription_period" => Map.get(s_attrs, "subscriptionPeriod"),
                "group_level" => Map.get(s_attrs, "groupLevel"),
                "state" => Map.get(s_attrs, "state"),
                "asc_url" => asc_subscription_url(app_id, sub_id)
              }
            end)
            |> enrich_base_prices(&fetch_subscription_base_price(credentials, &1, opts))
            |> Enum.sort_by(fn sub ->
              level = sub["group_level"]
              {if(is_integer(level), do: 0, else: 1), level || 0, sub["name"] || ""}
            end)

          %{
            "id" => Map.get(group, "id"),
            "reference_name" => Map.get(attrs, "referenceName"),
            "subscriptions" => subs
          }
        end)

      {:ok,
       %{
         "app_id" => app_id,
         "in_app_purchases" => in_app_purchases,
         "subscription_groups" => subscription_groups
       }}
    end
  end

  @doc "List App Clips and default App Clip experience cards/localizations for `app_id`."
  @spec list_app_clips(map(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def list_app_clips(credentials, app_id, opts \\ [])
      when is_map(credentials) and is_binary(app_id) and is_list(opts) do
    with :ok <- HTTP.validate_id(app_id, :invalid_app_id),
         {:ok, resp} <-
           HTTP.asc_request(
             credentials,
             :get,
             "/apps/#{app_id}/appClips",
             [{"include", "appClipDefaultExperiences"}, {"limit", "20"}],
             nil,
             opts
           ) do
      exps_by_id = HTTP.index_included(resp, "appClipDefaultExperiences")

      app_clips =
        resp
        |> Map.get("data", [])
        |> List.wrap()
        |> Enum.map(fn clip ->
          attrs = Map.get(clip, "attributes") || %{}

          experiences =
            clip
            |> HTTP.relationship_ids("appClipDefaultExperiences")
            |> Enum.map(&Map.get(exps_by_id, &1))
            |> Enum.reject(&is_nil/1)
            |> Enum.map(fn exp ->
              exp_id = Map.get(exp, "id")
              e_attrs = Map.get(exp, "attributes") || %{}
              locs = fetch_app_clip_localizations(credentials, exp_id, opts)

              primary_header =
                Enum.find_value(locs, fn loc ->
                  if loc["has_header_image"], do: loc["header_image_url"]
                end)

              %{
                "id" => exp_id,
                "action" => Map.get(e_attrs, "action"),
                "header_image_url" => primary_header,
                "has_header_image" => is_binary(primary_header),
                "localizations" => locs
              }
            end)

          %{
            "id" => Map.get(clip, "id"),
            "bundle_id" => Map.get(attrs, "bundleId"),
            "default_experiences" => experiences
          }
        end)

      {:ok, %{"app_id" => app_id, "count" => length(app_clips), "app_clips" => app_clips}}
    end
  end

  @doc "Update an App Clip default experience action and/or localized subtitle."
  @spec update_app_clip(map(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def update_app_clip(credentials, params, opts \\ [])
      when is_map(credentials) and is_map(params) and is_list(opts) do
    exp_id = HTTP.fetch_str(params, ["experience_id", :experience_id])
    loc_id = HTTP.fetch_str(params, ["localization_id", :localization_id])
    locale = HTTP.fetch_str(params, ["locale", :locale])
    clip_action = HTTP.fetch_str(params, ["clip_action", :clip_action, "action", :action])
    subtitle = HTTP.fetch_str(params, ["subtitle", :subtitle])

    cond do
      is_nil(clip_action) and is_nil(subtitle) ->
        {:error, :no_fields_to_update}

      is_binary(clip_action) and clip_action not in @valid_app_clip_actions ->
        {:error, :invalid_app_clip_action}

      is_binary(subtitle) and nfc_len(subtitle) > 56 ->
        {:error, {:field_too_long, "subtitle", 56, nfc_len(subtitle)}}

      is_binary(clip_action) and HTTP.validate_id(exp_id || "", :invalid_experience_id) != :ok ->
        {:error, :invalid_experience_id}

      true ->
        with {:ok, updated_exp} <- maybe_patch_experience(credentials, exp_id, clip_action, opts),
             {:ok, updated_loc} <-
               maybe_upsert_localization(credentials, exp_id, loc_id, locale, subtitle, opts) do
          {:ok, %{"experience" => updated_exp, "localization" => updated_loc}}
        end
    end
  end

  # ---- Internal helpers ----

  defp category_id_or_self(%{"id" => id}, _fallback), do: id
  defp category_id_or_self(_, fallback), do: fallback

  defp asc_iap_url(app_id, iap_id) when is_binary(app_id) and is_binary(iap_id),
    do: "https://appstoreconnect.apple.com/apps/#{app_id}/distribution/inapppurchases/#{iap_id}"

  defp asc_iap_url(_, _), do: nil

  defp asc_subscription_url(app_id, sub_id) when is_binary(app_id) and is_binary(sub_id),
    do: "https://appstoreconnect.apple.com/apps/#{app_id}/distribution/subscriptions/#{sub_id}"

  defp asc_subscription_url(_, _), do: nil

  defp enrich_base_prices(items, fetcher) do
    {to_fetch, rest} = Enum.split(items, 25)

    fetched =
      to_fetch
      |> SystemsClock.async_stream(
        fn item -> Map.put(item, "base_price", fetcher.(item["id"])) end,
        max_concurrency: 6,
        timeout: 6_000,
        on_timeout: :kill_task,
        ordered: true
      )
      |> Enum.zip(to_fetch)
      |> Enum.map(fn
        {{:ok, updated}, _orig} -> updated
        {{:exit, _reason}, orig} -> Map.put(orig, "base_price", nil)
      end)

    fetched ++ Enum.map(rest, &Map.put(&1, "base_price", nil))
  end

  defp fetch_iap_base_price(credentials, iap_id, opts) when is_binary(iap_id) do
    case HTTP.asc_request(
           credentials,
           :get,
           "/inAppPurchases/#{iap_id}/iapPriceSchedule/manualPrices",
           [{"include", "inAppPurchasePricePoint,territory"}, {"limit", "5"}],
           nil,
           opts
         ) do
      {:ok, resp} ->
        extract_price_from_schedule_response(
          resp,
          "inAppPurchasePricePoint",
          "inAppPurchasePricePoints"
        )

      _ ->
        nil
    end
  end

  defp fetch_iap_base_price(_, _, _), do: nil

  defp fetch_subscription_base_price(credentials, sub_id, opts) when is_binary(sub_id) do
    case HTTP.asc_request(
           credentials,
           :get,
           "/subscriptions/#{sub_id}/prices",
           [{"include", "subscriptionPricePoint,territory"}, {"limit", "5"}],
           nil,
           opts
         ) do
      {:ok, resp} ->
        extract_price_from_schedule_response(
          resp,
          "subscriptionPricePoint",
          "subscriptionPricePoints"
        )

      _ ->
        nil
    end
  end

  defp fetch_subscription_base_price(_, _, _), do: nil

  defp extract_price_from_schedule_response(resp, rel_key, included_type) when is_map(resp) do
    prices = resp |> Map.get("data", []) |> List.wrap()
    points_by_id = HTTP.index_included(resp, included_type)
    territories_by_id = HTTP.index_included(resp, "territories")

    Enum.find_value(prices, fn entry ->
      pt = HTTP.relationship_id(entry, rel_key) |> then(&(&1 && Map.get(points_by_id, &1)))
      ter_id = HTTP.relationship_id(entry, "territory")
      ter = ter_id && Map.get(territories_by_id, ter_id)
      customer_price = pt && get_in(pt, ["attributes", "customerPrice"])

      currency =
        (ter && get_in(ter, ["attributes", "currency"])) ||
          (pt && get_in(pt, ["attributes", "currency"]))

      if is_binary(customer_price) and customer_price != "" do
        %{"customer_price" => customer_price, "currency" => currency, "territory" => ter_id}
      end
    end)
  end

  defp extract_price_from_schedule_response(_, _, _), do: nil

  defp fetch_availability_summary(credentials, app_id, opts) do
    case HTTP.asc_request(
           credentials,
           :get,
           "/apps/#{app_id}/appAvailabilityV2",
           [{"include", "territoryAvailabilities"}, {"limit[territoryAvailabilities]", "200"}],
           nil,
           opts
         ) do
      {:ok, resp} ->
        data = Map.get(resp, "data") || %{}
        attrs = Map.get(data, "attributes") || %{}
        territories = HTTP.index_included(resp, "territoryAvailabilities") |> Map.values()

        %{
          "id" => Map.get(data, "id"),
          "available_in_new_territories" => Map.get(attrs, "availableInNewTerritories"),
          "available_territory_count" =>
            Enum.count(territories, &(get_in(&1, ["attributes", "available"]) == true)),
          "total_territory_count" => length(territories),
          "unavailable_territories" =>
            territories
            |> Enum.filter(&(get_in(&1, ["attributes", "available"]) == false))
            |> Enum.map(&extract_territory_code/1)
            |> Enum.reject(&is_nil/1)
            |> Enum.uniq()
            |> Enum.sort()
        }

      _ ->
        nil
    end
  end

  defp extract_territory_code(item) when is_map(item) do
    case HTTP.relationship_id(item, "territory") do
      code when is_binary(code) and code != "" ->
        code

      _ ->
        case Map.get(item, "id") do
          id when is_binary(id) and id != "" ->
            id |> String.split(~r/[_-]/) |> List.last() |> String.upcase()

          _ ->
            nil
        end
    end
  end

  defp extract_territory_code(_), do: nil

  defp fetch_price_schedule_summary(credentials, app_id, opts) do
    case HTTP.asc_request(
           credentials,
           :get,
           "/apps/#{app_id}/appPriceSchedule",
           [{"include", "baseTerritory,manualPrices"}],
           nil,
           opts
         ) do
      {:ok, resp} ->
        data = Map.get(resp, "data") || %{}
        schedule_id = Map.get(data, "id")
        base_territory = HTTP.relationship_id(data, "baseTerritory")
        manual_prices = HTTP.relationship_ids(data, "manualPrices")
        territories_by_id = HTTP.index_included(resp, "territories")

        base_currency =
          base_territory &&
            get_in(Map.get(territories_by_id, base_territory) || %{}, ["attributes", "currency"])

        %{
          "id" => schedule_id,
          "base_territory" => base_territory,
          "manual_price_count" => length(manual_prices),
          "base_price" => fetch_schedule_base_price(credentials, schedule_id, base_currency, opts)
        }

      _ ->
        nil
    end
  end

  defp fetch_schedule_base_price(credentials, schedule_id, fallback_currency, opts)
       when is_binary(schedule_id) do
    case HTTP.asc_request(
           credentials,
           :get,
           "/appPriceSchedules/#{schedule_id}/manualPrices",
           [{"include", "appPricePoint,territory"}, {"limit", "5"}],
           nil,
           opts
         ) do
      {:ok, resp} ->
        case extract_price_from_schedule_response(resp, "appPricePoint", "appPricePoints") do
          %{"customer_price" => price} = bp ->
            %{"customer_price" => price, "currency" => bp["currency"] || fallback_currency}

          _ ->
            nil
        end

      _ ->
        nil
    end
  end

  defp fetch_schedule_base_price(_, _, _, _), do: nil

  defp fetch_app_clip_localizations(credentials, exp_id, opts) when is_binary(exp_id) do
    case HTTP.asc_request(
           credentials,
           :get,
           "/appClipDefaultExperiences/#{exp_id}/appClipDefaultExperienceLocalizations",
           [{"include", "appClipHeaderImage"}, {"limit", "50"}],
           nil,
           opts
         ) do
      {:ok, resp} ->
        headers_by_id = HTTP.index_included(resp, "appClipHeaderImages")

        resp
        |> Map.get("data", [])
        |> List.wrap()
        |> Enum.map(fn loc ->
          l_attrs = Map.get(loc, "attributes") || %{}
          img_id = HTTP.relationship_id(loc, "appClipHeaderImage")

          {img_url, img_state} =
            extract_header_image_info(img_id && Map.get(headers_by_id, img_id))

          %{
            "id" => Map.get(loc, "id"),
            "locale" => Map.get(l_attrs, "locale"),
            "subtitle" => Map.get(l_attrs, "subtitle"),
            "header_image_url" => img_url,
            "has_header_image" => is_binary(img_url),
            "header_image_state" => img_state
          }
        end)

      _ ->
        []
    end
  end

  defp fetch_app_clip_localizations(_, _, _), do: []

  defp extract_header_image_info(img_obj) when is_map(img_obj) do
    attrs = Map.get(img_obj, "attributes") || %{}
    asset = Map.get(attrs, "imageAsset") || %{}
    state = get_in(attrs, ["assetDeliveryState", "state"])

    url =
      case Map.get(asset, "templateUrl") do
        tpl when is_binary(tpl) and tpl != "" ->
          tpl
          |> String.replace("{w}", to_string(Map.get(asset, "width") || 1800))
          |> String.replace("{h}", to_string(Map.get(asset, "height") || 1200))
          |> String.replace("{f}", "png")

        _ ->
          case Map.get(asset, "url") do
            u when is_binary(u) and u != "" -> u
            _ -> nil
          end
      end

    cond do
      is_binary(url) -> {url, state || "COMPLETE"}
      is_binary(state) -> {nil, state}
      true -> {nil, "NOT_SET"}
    end
  end

  defp extract_header_image_info(_), do: {nil, "NOT_SET"}

  defp maybe_patch_experience(_creds, _exp_id, nil, _opts), do: {:ok, nil}

  defp maybe_patch_experience(credentials, exp_id, clip_action, opts) do
    payload = %{
      "data" => %{
        "type" => "appClipDefaultExperiences",
        "id" => exp_id,
        "attributes" => %{"action" => clip_action}
      }
    }

    with {:ok, resp} <-
           HTTP.asc_request(
             credentials,
             :patch,
             "/appClipDefaultExperiences/#{exp_id}",
             [],
             payload,
             opts
           ) do
      data = Map.get(resp, "data") || %{}

      {:ok,
       %{
         "id" => Map.get(data, "id") || exp_id,
         "action" => get_in(data, ["attributes", "action"]) || clip_action
       }}
    end
  end

  defp maybe_upsert_localization(_creds, _exp_id, _loc_id, _locale, nil, _opts), do: {:ok, nil}

  defp maybe_upsert_localization(credentials, _exp_id, loc_id, _locale, subtitle, opts)
       when is_binary(loc_id) and loc_id != "" do
    with :ok <- HTTP.validate_id(loc_id, :invalid_localization_id) do
      payload = %{
        "data" => %{
          "type" => "appClipDefaultExperienceLocalizations",
          "id" => loc_id,
          "attributes" => %{"subtitle" => subtitle}
        }
      }

      with {:ok, resp} <-
             HTTP.asc_request(
               credentials,
               :patch,
               "/appClipDefaultExperienceLocalizations/#{loc_id}",
               [],
               payload,
               opts
             ) do
        data = Map.get(resp, "data") || %{}
        attrs = Map.get(data, "attributes") || %{}

        {:ok,
         %{
           "id" => Map.get(data, "id") || loc_id,
           "locale" => Map.get(attrs, "locale"),
           "subtitle" => Map.get(attrs, "subtitle") || subtitle
         }}
      end
    end
  end

  defp maybe_upsert_localization(credentials, exp_id, _loc_id, locale, subtitle, opts) do
    with :ok <- HTTP.validate_id(exp_id || "", :invalid_experience_id),
         true <- (is_binary(locale) and String.length(locale) <= 32) || {:error, :invalid_locale} do
      existing =
        fetch_app_clip_localizations(credentials, exp_id, opts)
        |> Enum.find(&(&1["locale"] == locale))

      if is_map(existing) and is_binary(existing["id"]) do
        maybe_upsert_localization(credentials, exp_id, existing["id"], locale, subtitle, opts)
      else
        payload = %{
          "data" => %{
            "type" => "appClipDefaultExperienceLocalizations",
            "attributes" => %{"locale" => locale, "subtitle" => subtitle},
            "relationships" => %{
              "appClipDefaultExperience" => %{
                "data" => %{"type" => "appClipDefaultExperiences", "id" => exp_id}
              }
            }
          }
        }

        with {:ok, resp} <-
               HTTP.asc_request(
                 credentials,
                 :post,
                 "/appClipDefaultExperienceLocalizations",
                 [],
                 payload,
                 opts
               ) do
          data = Map.get(resp, "data") || %{}
          attrs = Map.get(data, "attributes") || %{}

          {:ok,
           %{
             "id" => Map.get(data, "id"),
             "locale" => Map.get(attrs, "locale") || locale,
             "subtitle" => Map.get(attrs, "subtitle") || subtitle
           }}
        end
      end
    end
  end

  defp nfc_len(value) when is_binary(value) do
    case :unicode.characters_to_nfc_binary(value) do
      bin when is_binary(bin) -> bin |> String.to_charlist() |> length()
      _ -> value |> String.to_charlist() |> length()
    end
  end
end
