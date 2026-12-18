defmodule SalixAgent.AppStoreConnect.Metadata do
  @moduledoc """
  App Store version & localization metadata reads, guarded draft writes,
  server-side field length validation, screenshot reads, 3-step screenshot uploads, and
  guarded screenshot deletes.

  Safety & security invariants:
  - Draft metadata and screenshot writes require the target version to belong
    to `app_id`, be `IOS`, and have `appStoreState` in `PREPARE_FOR_SUBMISSION`
    or `DEVELOPER_REJECTED`.
  - Screenshot uploads enforce `<= 10 MiB`, validate every `uploadOperations`
    URL (`https` + non-private/loopback), never mark the ASC account as
    reauth-required on presigned chunk 401/403, and issue best-effort
    `DELETE /v1/appScreenshots/{id}` orphan cleanup on upload/commit failure.
  - A screenshot delete first walks the screenshot up to its version and app and refuses
    one of another app or of a version that cannot change.
  """

  alias SalixAgent.AppStoreConnect.HTTP

  @editable_version_states ~w(PREPARE_FOR_SUBMISSION DEVELOPER_REJECTED)
  @max_screenshot_bytes 10 * 1024 * 1024

  @field_limits %{
    "name" => 30,
    "subtitle" => 30,
    "keywords" => 100,
    "promotionalText" => 170,
    "description" => 4_000,
    "whatsNew" => 4_000
  }

  def editable_version_states, do: @editable_version_states
  def field_limits, do: @field_limits
  def max_screenshot_bytes, do: @max_screenshot_bytes

  @spec validate_metadata_fields(map()) ::
          :ok
          | {:error,
             {:field_too_long, String.t(), pos_integer(), non_neg_integer()} | :invalid_params}
  def validate_metadata_fields(params) when is_map(params) do
    normalized = normalize_metadata_params(params)

    Enum.reduce_while(@field_limits, :ok, fn {field, max_len}, :ok ->
      case Map.get(normalized, field) do
        value when is_binary(value) ->
          actual = field_length(field, value)

          if actual > max_len do
            {:halt, {:error, {:field_too_long, field, max_len, actual}}}
          else
            {:cont, :ok}
          end

        _ ->
          {:cont, :ok}
      end
    end)
  end

  def validate_metadata_fields(_), do: {:error, :invalid_params}

  @spec get_metadata(map(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def get_metadata(credentials, app_id, opts \\ [])
      when is_map(credentials) and is_binary(app_id) and is_list(opts) do
    with :ok <- HTTP.validate_id(app_id, :invalid_app_id),
         {:ok, app_infos_resp} <-
           HTTP.asc_request(
             credentials,
             :get,
             "/apps/#{app_id}/appInfos",
             [
               {"include", "appInfoLocalizations"},
               {"limit", "5"},
               {"limit[appInfoLocalizations]", "50"}
             ],
             nil,
             opts
           ),
         {:ok, versions_resp} <-
           HTTP.asc_request(
             credentials,
             :get,
             "/apps/#{app_id}/appStoreVersions",
             [
               {"filter[platform]", "IOS"},
               {"include", "appStoreVersionLocalizations"},
               {"limit", "5"},
               {"limit[appStoreVersionLocalizations]", "50"}
             ],
             nil,
             opts
           ) do
      app_info_locs = HTTP.index_included(app_infos_resp, "appInfoLocalizations")
      version_locs = HTTP.index_included(versions_resp, "appStoreVersionLocalizations")

      app_infos =
        app_infos_resp
        |> Map.get("data", [])
        |> List.wrap()
        |> Enum.map(fn info ->
          attrs = Map.get(info, "attributes") || %{}

          %{
            "id" => Map.get(info, "id"),
            "app_store_state" => Map.get(attrs, "appStoreState"),
            "localizations" =>
              info
              |> HTTP.relationship_ids("appInfoLocalizations")
              |> Enum.map(&Map.get(app_info_locs, &1))
              |> Enum.reject(&is_nil/1)
              |> Enum.map(&normalize_app_info_localization/1)
          }
        end)

      versions =
        versions_resp
        |> Map.get("data", [])
        |> List.wrap()
        |> Enum.map(fn ver ->
          attrs = Map.get(ver, "attributes") || %{}
          state = Map.get(attrs, "appStoreState")

          %{
            "id" => Map.get(ver, "id"),
            "version_string" => Map.get(attrs, "versionString"),
            "app_store_state" => state,
            "editable" => state in @editable_version_states,
            "localizations" =>
              ver
              |> HTTP.relationship_ids("appStoreVersionLocalizations")
              |> Enum.map(&Map.get(version_locs, &1))
              |> Enum.reject(&is_nil/1)
              |> Enum.map(&normalize_version_localization/1)
          }
        end)

      {:ok,
       %{
         "app_id" => app_id,
         "platform" => "IOS",
         "editable_version" => Enum.find(versions, &(&1["editable"] == true)),
         "live_version" => Enum.find(versions, &(&1["app_store_state"] == "READY_FOR_SALE")),
         "app_infos" => app_infos,
         "versions" => versions
       }}
    end
  end

  @spec update_draft_metadata(map(), String.t(), map(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def update_draft_metadata(credentials, app_id, params, opts \\ [])
      when is_map(credentials) and is_binary(app_id) and is_map(params) and is_list(opts) do
    normalized = normalize_metadata_params(params)
    locale = HTTP.fetch_str(params, [:locale, "locale"]) || "en-US"
    requested_version_id = HTTP.fetch_str(params, [:version_id, "version_id"])

    version_attrs =
      Map.take(normalized, [
        "description",
        "keywords",
        "promotionalText",
        "whatsNew",
        "supportUrl",
        "marketingUrl"
      ])

    app_info_attrs = Map.take(normalized, ["name", "subtitle"])

    with :ok <- HTTP.validate_id(app_id, :invalid_app_id),
         :ok <- validate_metadata_fields(params),
         :ok <- ensure_non_empty_updates(version_attrs, app_info_attrs),
         {:ok, %{id: version_id, state: state}} <-
           ensure_editable_version(credentials, app_id, requested_version_id, opts),
         {:ok, version_loc_id} <-
           maybe_resolve_version_localization_id(
             credentials,
             version_id,
             locale,
             HTTP.fetch_str(params, [:version_localization_id, "version_localization_id"]),
             version_attrs,
             opts
           ),
         {:ok, app_info_loc_id} <-
           maybe_resolve_app_info_localization_id(
             credentials,
             app_id,
             locale,
             HTTP.fetch_str(params, [:app_info_localization_id, "app_info_localization_id"]),
             app_info_attrs,
             opts
           ),
         {:ok, updated_version_fields} <-
           maybe_patch_version_localization(credentials, version_loc_id, version_attrs, opts),
         {:ok, updated_app_info_fields} <-
           maybe_patch_app_info_localization(
             credentials,
             app_info_loc_id,
             app_info_attrs,
             updated_version_fields,
             opts
           ) do
      {:ok,
       %{
         "app_id" => app_id,
         "version_id" => version_id,
         "app_store_state" => state,
         "locale" => locale,
         "updated_fields" => updated_version_fields ++ updated_app_info_fields
       }}
    end
  end

  @spec upload_screenshot(map(), String.t(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def upload_screenshot(credentials, app_id, params, opts \\ [])
      when is_map(credentials) and is_binary(app_id) and is_map(params) and is_list(opts) do
    requested_version_id = HTTP.fetch_str(params, [:version_id, "version_id"])
    locale = HTTP.fetch_str(params, [:locale, "locale"]) || "en-US"
    display_type = HTTP.fetch_str(params, [:display_type, "display_type"])
    file_name = HTTP.fetch_str(params, [:file_name, "file_name"])
    file_bytes = HTTP.fetch_val(params, [:file_bytes, "file_bytes"])

    with :ok <- HTTP.validate_id(app_id, :invalid_app_id),
         :ok <- validate_screenshot_params(display_type, file_name, file_bytes),
         {:ok, %{id: version_id, state: state}} <-
           ensure_editable_version(credentials, app_id, requested_version_id, opts),
         {:ok, loc_id} <-
           resolve_version_localization_id(
             credentials,
             version_id,
             locale,
             HTTP.fetch_str(params, [:version_localization_id, "version_localization_id"]),
             opts
           ),
         {:ok, set_id} <-
           resolve_or_create_screenshot_set(credentials, loc_id, display_type, opts),
         {:ok, reservation} <-
           reserve_screenshot(credentials, set_id, file_name, byte_size(file_bytes), opts),
         {:ok, md5_hex, committed} <-
           upload_and_commit_screenshot(credentials, reservation, file_bytes, opts) do
      {:ok,
       %{
         "app_id" => app_id,
         "version_id" => version_id,
         "app_store_state" => state,
         "locale" => locale,
         "display_type" => display_type,
         "screenshot_set_id" => set_id,
         "screenshot_id" => reservation.id,
         "file_name" => file_name,
         "file_size" => byte_size(file_bytes),
         "checksum" => md5_hex,
         "uploaded" => true,
         "asset_delivery_state" =>
           get_in(committed, ["data", "attributes", "assetDeliveryState", "state"])
       }}
    end
  end

  @doc """
  Reads the screenshot sets of one version localization, each with its screenshots in order.

  The version is `opts[:version_id]` when given (it must belong to `app_id`), else the version
  being prepared, else the newest one; `editable` says whether its screenshots can change. The
  localization is `opts[:version_localization_id]` (it must belong to that version) or the one
  of `opts[:locale]`; a version without that locale reads as having no screenshots.
  """
  @spec list_screenshots(map(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def list_screenshots(credentials, app_id, opts \\ [])
      when is_map(credentials) and is_binary(app_id) and is_list(opts) do
    requested_version_id = Keyword.get(opts, :version_id)
    explicit_loc_id = Keyword.get(opts, :version_localization_id)
    locale = Keyword.get(opts, :locale) || "en-US"

    with :ok <- HTTP.validate_id(app_id, :invalid_app_id),
         :ok <- HTTP.maybe_validate_id(requested_version_id, :invalid_version_id),
         :ok <- HTTP.maybe_validate_id(explicit_loc_id, :invalid_localization_id),
         {:ok, version} <- screenshot_version(credentials, app_id, requested_version_id, opts),
         {:ok, loc_id} <-
           screenshot_localization(credentials, version.id, locale, explicit_loc_id, opts),
         {:ok, sets} <- read_screenshot_sets(credentials, loc_id, opts) do
      {:ok,
       %{
         "app_id" => app_id,
         "version_id" => version.id,
         "version_string" => version.version_string,
         "app_store_state" => version.state,
         "editable" => version.state in @editable_version_states,
         "version_localization_id" => loc_id,
         "locale" => locale,
         "max_per_set" => 10,
         "sets" => sets
       }}
    end
  end

  @doc """
  Deletes one screenshot, only when it belongs to `app_id` and to a version that can still change.

  Ownership is read upward from the screenshot itself (its set, the set's localization, the
  localization's version, the version's app) before anything is deleted, so a screenshot of
  another app or of a version Apple has accepted is refused without a write.
  """
  @spec delete_screenshot(map(), String.t(), String.t(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def delete_screenshot(credentials, app_id, screenshot_id, opts \\ [])
      when is_map(credentials) and is_binary(app_id) and is_list(opts) do
    with :ok <- HTTP.validate_id(app_id, :invalid_app_id),
         :ok <- HTTP.validate_id(screenshot_id, :invalid_screenshot_id),
         {:ok, set_id} <-
           related_id(
             credentials,
             "/appScreenshots/#{screenshot_id}",
             "appScreenshotSet",
             opts
           ),
         {:ok, loc_id} <-
           related_id(
             credentials,
             "/appScreenshotSets/#{set_id}",
             "appStoreVersionLocalization",
             opts
           ),
         {:ok, version_id} <-
           related_id(
             credentials,
             "/appStoreVersionLocalizations/#{loc_id}",
             "appStoreVersion",
             opts
           ),
         {:ok, _version} <- ensure_editable_version(credentials, app_id, version_id, opts),
         {:ok, _} <-
           HTTP.asc_request(
             credentials,
             :delete,
             "/appScreenshots/#{screenshot_id}",
             [],
             nil,
             opts
           ) do
      {:ok, %{"deleted" => true, "screenshot_id" => screenshot_id, "version_id" => version_id}}
    end
  end

  # ---- Screenshot reads & ownership ----

  defp screenshot_version(credentials, app_id, version_id, opts)
       when is_binary(version_id) and version_id != "" do
    with {:ok, body} <-
           HTTP.asc_request(
             credentials,
             :get,
             "/appStoreVersions/#{version_id}",
             [{"include", "app"}],
             nil,
             opts
           ) do
      data = Map.get(body, "data") || %{}

      if get_in(data, ["relationships", "app", "data", "id"]) == app_id,
        do: {:ok, version_summary(data)},
        else: {:error, :version_app_mismatch}
    end
  end

  defp screenshot_version(credentials, app_id, _version_id, opts) do
    with {:ok, body} <-
           HTTP.asc_request(
             credentials,
             :get,
             "/apps/#{app_id}/appStoreVersions",
             [{"filter[platform]", "IOS"}, {"limit", "5"}],
             nil,
             opts
           ) do
      versions = body |> Map.get("data", []) |> List.wrap()

      case Enum.find(
             versions,
             &(get_in(&1, ["attributes", "appStoreState"]) in @editable_version_states)
           ) ||
             List.first(versions) do
        %{"id" => id} = version when is_binary(id) -> {:ok, version_summary(version)}
        _ -> {:error, :not_found}
      end
    end
  end

  defp version_summary(version) do
    attrs = Map.get(version, "attributes") || %{}

    %{
      id: Map.get(version, "id"),
      version_string: Map.get(attrs, "versionString"),
      state: Map.get(attrs, "appStoreState")
    }
  end

  defp screenshot_localization(credentials, version_id, locale, explicit_loc_id, opts) do
    with {:ok, body} <-
           HTTP.asc_request(
             credentials,
             :get,
             "/appStoreVersions/#{version_id}/appStoreVersionLocalizations",
             [{"limit", "50"}],
             nil,
             opts
           ) do
      locs = body |> Map.get("data", []) |> List.wrap()

      found =
        if is_binary(explicit_loc_id) and explicit_loc_id != "",
          do: Enum.find(locs, &(Map.get(&1, "id") == explicit_loc_id)),
          else: Enum.find(locs, &(get_in(&1, ["attributes", "locale"]) == locale))

      cond do
        is_binary(explicit_loc_id) and explicit_loc_id != "" and is_nil(found) ->
          {:error, :localization_not_found}

        is_nil(found) ->
          {:ok, nil}

        true ->
          {:ok, Map.get(found, "id")}
      end
    end
  end

  defp read_screenshot_sets(_credentials, nil, _opts), do: {:ok, []}

  defp read_screenshot_sets(credentials, loc_id, opts) do
    with {:ok, body} <-
           HTTP.asc_request(
             credentials,
             :get,
             "/appStoreVersionLocalizations/#{loc_id}/appScreenshotSets",
             [
               {"include", "appScreenshots"},
               {"limit", "50"},
               {"limit[appScreenshots]", "10"}
             ],
             nil,
             opts
           ) do
      screenshots = HTTP.index_included(body, "appScreenshots")

      sets =
        body
        |> Map.get("data", [])
        |> List.wrap()
        |> Enum.map(fn set ->
          %{
            "id" => Map.get(set, "id"),
            "display_type" => get_in(set, ["attributes", "screenshotDisplayType"]),
            "screenshots" =>
              set
              |> HTTP.relationship_ids("appScreenshots")
              |> Enum.map(&Map.get(screenshots, &1))
              |> Enum.reject(&is_nil/1)
              |> Enum.map(&normalize_screenshot/1)
          }
        end)

      {:ok, sets}
    end
  end

  # The thumbnail the views show: Apple's template URL at a bounded width, kept only when it is
  # an https URL, so a view never loads an image from anywhere else.
  @thumbnail_width 600

  defp normalize_screenshot(item) do
    attrs = Map.get(item, "attributes") || %{}
    asset = Map.get(attrs, "imageAsset") || %{}
    width = Map.get(asset, "width")
    height = Map.get(asset, "height")

    %{
      "id" => Map.get(item, "id"),
      "file_name" => Map.get(attrs, "fileName"),
      "file_size" => Map.get(attrs, "fileSize"),
      "width" => width,
      "height" => height,
      "state" => get_in(attrs, ["assetDeliveryState", "state"]),
      "image_url" => thumbnail_url(Map.get(asset, "templateUrl"), width, height)
    }
  end

  defp thumbnail_url(template, width, height)
       when is_binary(template) and is_integer(width) and is_integer(height) and width > 0 and
              height > 0 do
    w = min(width, @thumbnail_width)
    h = round(height * w / width)

    url =
      template
      |> String.replace("{w}", Integer.to_string(w))
      |> String.replace("{h}", Integer.to_string(h))
      |> String.replace("{f}", "png")

    case URI.parse(url) do
      %URI{scheme: "https", host: host} when is_binary(host) and host != "" -> url
      _ -> nil
    end
  end

  defp thumbnail_url(_template, _width, _height), do: nil

  # The id an App Store Connect object names in one to-one relationship.
  defp related_id(credentials, path, relationship, opts) do
    with {:ok, body} <-
           HTTP.asc_request(credentials, :get, path, [{"include", relationship}], nil, opts) do
      case get_in(body, ["data", "relationships", relationship, "data", "id"]) do
        id when is_binary(id) and id != "" ->
          with :ok <- HTTP.validate_id(id, :invalid_response), do: {:ok, id}

        _ ->
          {:error, :not_found}
      end
    end
  end

  # ---- Editable version & localization guards ----

  defp ensure_editable_version(credentials, app_id, version_id, opts)
       when is_binary(version_id) and version_id != "" do
    with :ok <- HTTP.validate_id(version_id, :invalid_version_id),
         {:ok, body} <-
           HTTP.asc_request(
             credentials,
             :get,
             "/appStoreVersions/#{version_id}",
             [{"include", "app"}],
             nil,
             opts
           ) do
      owner_app_id = get_in(body, ["data", "relationships", "app", "data", "id"])
      platform = get_in(body, ["data", "attributes", "platform"])
      state = get_in(body, ["data", "attributes", "appStoreState"])

      cond do
        owner_app_id != app_id -> {:error, :version_app_mismatch}
        platform != "IOS" -> {:error, :unsupported_platform}
        state not in @editable_version_states -> {:error, :version_not_editable}
        true -> {:ok, %{id: version_id, state: state}}
      end
    end
  end

  defp ensure_editable_version(credentials, app_id, _nil_version_id, opts) do
    with {:ok, body} <-
           HTTP.asc_request(
             credentials,
             :get,
             "/apps/#{app_id}/appStoreVersions",
             [{"filter[platform]", "IOS"}, {"limit", "5"}],
             nil,
             opts
           ) do
      versions = body |> Map.get("data", []) |> List.wrap()

      case Enum.find(versions, fn v ->
             platform = get_in(v, ["attributes", "platform"])
             state = get_in(v, ["attributes", "appStoreState"])
             (is_nil(platform) or platform == "IOS") and state in @editable_version_states
           end) do
        %{"id" => vid, "attributes" => %{"appStoreState" => state}} ->
          {:ok, %{id: vid, state: state}}

        nil ->
          if versions == [], do: {:error, :not_found}, else: {:error, :version_not_editable}
      end
    end
  end

  defp ensure_non_empty_updates(version_attrs, app_info_attrs) do
    if map_size(version_attrs) == 0 and map_size(app_info_attrs) == 0,
      do: {:error, :no_fields_to_update},
      else: :ok
  end

  defp maybe_resolve_version_localization_id(_creds, _vid, _locale, _loc_id, attrs, _opts)
       when map_size(attrs) == 0,
       do: {:ok, nil}

  defp maybe_resolve_version_localization_id(creds, vid, locale, explicit_loc_id, _attrs, opts),
    do: resolve_version_localization_id(creds, vid, locale, explicit_loc_id, opts)

  defp maybe_resolve_app_info_localization_id(_creds, _app_id, _locale, _loc_id, attrs, _opts)
       when map_size(attrs) == 0,
       do: {:ok, nil}

  defp maybe_resolve_app_info_localization_id(
         creds,
         app_id,
         locale,
         explicit_loc_id,
         _attrs,
         opts
       ),
       do: resolve_editable_app_info_localization_id(creds, app_id, locale, explicit_loc_id, opts)

  defp maybe_patch_version_localization(_creds, nil, _attrs, _opts), do: {:ok, []}

  defp maybe_patch_version_localization(credentials, loc_id, attrs, opts) do
    payload = %{
      "data" => %{
        "type" => "appStoreVersionLocalizations",
        "id" => loc_id,
        "attributes" => attrs
      }
    }

    with {:ok, _} <-
           HTTP.asc_request(
             credentials,
             :patch,
             "/appStoreVersionLocalizations/#{loc_id}",
             [],
             payload,
             opts
           ) do
      {:ok, Map.keys(attrs)}
    end
  end

  defp maybe_patch_app_info_localization(_creds, nil, _attrs, _already, _opts), do: {:ok, []}

  defp maybe_patch_app_info_localization(credentials, loc_id, attrs, already_updated, opts) do
    payload = %{
      "data" => %{"type" => "appInfoLocalizations", "id" => loc_id, "attributes" => attrs}
    }

    case HTTP.asc_request(
           credentials,
           :patch,
           "/appInfoLocalizations/#{loc_id}",
           [],
           payload,
           opts
         ) do
      {:ok, _} ->
        {:ok, Map.keys(attrs)}

      {:error, reason} when already_updated != [] ->
        {:error,
         {:partial_update, %{updated: already_updated, failed: Map.keys(attrs), reason: reason}}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp resolve_version_localization_id(credentials, version_id, locale, explicit_loc_id, opts) do
    with :ok <- HTTP.maybe_validate_id(explicit_loc_id, :invalid_localization_id),
         {:ok, body} <-
           HTTP.asc_request(
             credentials,
             :get,
             "/appStoreVersions/#{version_id}/appStoreVersionLocalizations",
             [{"limit", "50"}],
             nil,
             opts
           ) do
      locs = body |> Map.get("data", []) |> List.wrap()

      if is_binary(explicit_loc_id) and explicit_loc_id != "" do
        case Enum.find(locs, &(Map.get(&1, "id") == explicit_loc_id)) do
          nil ->
            {:error, :localization_not_editable}

          loc ->
            if get_in(loc, ["attributes", "locale"]) == locale,
              do: {:ok, explicit_loc_id},
              else: {:error, :localization_locale_mismatch}
        end
      else
        case Enum.find(locs, &(get_in(&1, ["attributes", "locale"]) == locale)) do
          %{"id" => id} when is_binary(id) -> {:ok, id}
          _ -> {:error, {:localization_not_found, locale}}
        end
      end
    end
  end

  defp resolve_editable_app_info_localization_id(
         credentials,
         app_id,
         locale,
         explicit_loc_id,
         opts
       ) do
    with :ok <- HTTP.maybe_validate_id(explicit_loc_id, :invalid_localization_id),
         {:ok, body} <-
           HTTP.asc_request(
             credentials,
             :get,
             "/apps/#{app_id}/appInfos",
             [
               {"include", "appInfoLocalizations"},
               {"limit", "5"},
               {"limit[appInfoLocalizations]", "50"}
             ],
             nil,
             opts
           ) do
      app_infos = body |> Map.get("data", []) |> List.wrap()

      case Enum.find(
             app_infos,
             &(get_in(&1, ["attributes", "appStoreState"]) in @editable_version_states)
           ) do
        nil ->
          {:error, :app_info_not_editable}

        editable_info ->
          editable_loc_ids =
            editable_info |> HTTP.relationship_ids("appInfoLocalizations") |> MapSet.new()

          included = body |> Map.get("included", []) |> List.wrap()

          if is_binary(explicit_loc_id) and explicit_loc_id != "" do
            if MapSet.member?(editable_loc_ids, explicit_loc_id) do
              case Enum.find(included, fn item ->
                     item["type"] == "appInfoLocalizations" and
                       Map.get(item, "id") == explicit_loc_id
                   end) do
                nil ->
                  {:error, :localization_not_editable}

                item ->
                  if get_in(item, ["attributes", "locale"]) == locale,
                    do: {:ok, explicit_loc_id},
                    else: {:error, :localization_locale_mismatch}
              end
            else
              {:error, :localization_not_editable}
            end
          else
            case Enum.find(included, fn item ->
                   item["type"] == "appInfoLocalizations" and
                     MapSet.member?(editable_loc_ids, Map.get(item, "id")) and
                     get_in(item, ["attributes", "locale"]) == locale
                 end) do
              %{"id" => id} when is_binary(id) -> {:ok, id}
              _ -> {:error, {:localization_not_found, locale}}
            end
          end
      end
    end
  end

  # ---- 3-step screenshot upload with URL validation & orphan cleanup ----

  defp validate_screenshot_params(display_type, file_name, file_bytes) do
    cond do
      not is_binary(display_type) or display_type == "" -> {:error, :invalid_display_type}
      not is_binary(file_name) or file_name == "" -> {:error, :invalid_file_name}
      not is_binary(file_bytes) or byte_size(file_bytes) == 0 -> {:error, :empty_file}
      byte_size(file_bytes) > @max_screenshot_bytes -> {:error, :file_too_large}
      true -> :ok
    end
  end

  defp resolve_or_create_screenshot_set(credentials, loc_id, display_type, opts) do
    with {:ok, body} <-
           HTTP.asc_request(
             credentials,
             :get,
             "/appStoreVersionLocalizations/#{loc_id}/appScreenshotSets",
             [{"limit", "50"}],
             nil,
             opts
           ) do
      sets = body |> Map.get("data", []) |> List.wrap()

      case Enum.find(sets, &(get_in(&1, ["attributes", "screenshotDisplayType"]) == display_type)) do
        %{"id" => set_id} when is_binary(set_id) ->
          {:ok, set_id}

        nil ->
          payload = %{
            "data" => %{
              "type" => "appScreenshotSets",
              "attributes" => %{"screenshotDisplayType" => display_type},
              "relationships" => %{
                "appStoreVersionLocalization" => %{
                  "data" => %{"type" => "appStoreVersionLocalizations", "id" => loc_id}
                }
              }
            }
          }

          with {:ok, created} <-
                 HTTP.asc_request(credentials, :post, "/appScreenshotSets", [], payload, opts),
               id when is_binary(id) <- get_in(created, ["data", "id"]) do
            {:ok, id}
          else
            {:error, reason} -> {:error, reason}
            _ -> {:error, :invalid_response}
          end
      end
    end
  end

  defp reserve_screenshot(credentials, set_id, file_name, file_size, opts) do
    payload = %{
      "data" => %{
        "type" => "appScreenshots",
        "attributes" => %{"fileName" => file_name, "fileSize" => file_size},
        "relationships" => %{
          "appScreenshotSet" => %{"data" => %{"type" => "appScreenshotSets", "id" => set_id}}
        }
      }
    }

    with {:ok, body} <- HTTP.asc_request(credentials, :post, "/appScreenshots", [], payload, opts),
         id when is_binary(id) <- get_in(body, ["data", "id"]),
         ops when is_list(ops) <- get_in(body, ["data", "attributes", "uploadOperations"]) do
      {:ok, %{id: id, upload_operations: ops}}
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, :invalid_response}
    end
  end

  defp upload_and_commit_screenshot(credentials, reservation, file_bytes, opts) do
    with :ok <- upload_chunks(reservation.upload_operations, file_bytes, opts),
         md5_hex = :crypto.hash(:md5, file_bytes) |> Base.encode16(case: :lower),
         {:ok, committed} <- commit_screenshot(credentials, reservation.id, md5_hex, opts) do
      {:ok, md5_hex, committed}
    else
      {:error, reason} ->
        cleanup_orphan_screenshot(credentials, reservation.id, reason, opts)
        {:error, {:screenshot_upload_failed, %{screenshot_id: reservation.id, reason: reason}}}
    end
  end

  defp cleanup_orphan_screenshot(_creds, _id, reason, _opts)
       when reason in [:unauthorized, :deadline_exceeded],
       do: :ok

  defp cleanup_orphan_screenshot(credentials, screenshot_id, _reason, opts) do
    if HTTP.validate_id(screenshot_id, :invalid_screenshot_id) == :ok do
      _ =
        HTTP.asc_request(credentials, :delete, "/appScreenshots/#{screenshot_id}", [], nil, opts)
    end

    :ok
  rescue
    _ -> :ok
  end

  defp upload_chunks(operations, file_bytes, opts) do
    Enum.reduce_while(operations, :ok, fn op, :ok ->
      url = Map.get(op, "url")
      offset = Map.get(op, "offset", 0)
      length = Map.get(op, "length", byte_size(file_bytes) - offset)

      headers =
        op
        |> Map.get("requestHeaders", [])
        |> List.wrap()
        |> Enum.map(fn h -> {to_string(h["name"]), to_string(h["value"])} end)

      cond do
        not is_integer(offset) or not is_integer(length) or offset < 0 or length < 0 or
            offset + length > byte_size(file_bytes) ->
          {:halt, {:error, :invalid_upload_operation}}

        true ->
          case HTTP.validate_upload_url(url) do
            {:ok, safe_url} ->
              chunk = binary_part(file_bytes, offset, length)

              case HTTP.http_raw(:put, safe_url, headers, chunk, opts) do
                {:ok, _} -> {:cont, :ok}
                {:error, reason} -> {:halt, {:error, {:chunk_upload_failed, reason}}}
              end

            {:error, :invalid_upload_url} ->
              {:halt, {:error, :invalid_upload_url}}
          end
      end
    end)
  end

  defp commit_screenshot(credentials, screenshot_id, md5_hex, opts) do
    payload = %{
      "data" => %{
        "type" => "appScreenshots",
        "id" => screenshot_id,
        "attributes" => %{"uploaded" => true, "sourceFileChecksum" => md5_hex}
      }
    }

    HTTP.asc_request(credentials, :patch, "/appScreenshots/#{screenshot_id}", [], payload, opts)
  end

  # ---- Normalization & length helpers ----

  defp normalize_metadata_params(params) do
    key_map = %{
      "name" => "name",
      :name => "name",
      "subtitle" => "subtitle",
      :subtitle => "subtitle",
      "keywords" => "keywords",
      :keywords => "keywords",
      "promotionalText" => "promotionalText",
      "promotional_text" => "promotionalText",
      :promotional_text => "promotionalText",
      "description" => "description",
      :description => "description",
      "whatsNew" => "whatsNew",
      "whats_new" => "whatsNew",
      :whats_new => "whatsNew",
      "supportUrl" => "supportUrl",
      "support_url" => "supportUrl",
      :support_url => "supportUrl",
      "marketingUrl" => "marketingUrl",
      "marketing_url" => "marketingUrl",
      :marketing_url => "marketingUrl"
    }

    Enum.reduce(params, %{}, fn {k, v}, acc ->
      case Map.fetch(key_map, k) do
        {:ok, canonical} when is_binary(v) -> Map.put(acc, canonical, v)
        _ -> acc
      end
    end)
  end

  defp normalize_app_info_localization(item) do
    attrs = Map.get(item, "attributes") || %{}

    %{
      "id" => Map.get(item, "id"),
      "locale" => Map.get(attrs, "locale"),
      "name" => Map.get(attrs, "name"),
      "subtitle" => Map.get(attrs, "subtitle"),
      "privacy_policy_url" => Map.get(attrs, "privacyPolicyUrl")
    }
  end

  defp normalize_version_localization(item) do
    attrs = Map.get(item, "attributes") || %{}

    %{
      "id" => Map.get(item, "id"),
      "locale" => Map.get(attrs, "locale"),
      "description" => Map.get(attrs, "description"),
      "keywords" => Map.get(attrs, "keywords"),
      "promotional_text" => Map.get(attrs, "promotionalText"),
      "whats_new" => Map.get(attrs, "whatsNew"),
      "support_url" => Map.get(attrs, "supportUrl"),
      "marketing_url" => Map.get(attrs, "marketingUrl")
    }
  end

  defp field_length("keywords", value) when is_binary(value), do: byte_size(value)

  defp field_length(_field, value) when is_binary(value) do
    case :unicode.characters_to_nfc_binary(value) do
      bin when is_binary(bin) -> bin |> String.to_charlist() |> length()
      _ -> value |> String.to_charlist() |> length()
    end
  end
end
