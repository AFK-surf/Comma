defmodule CommaWeb.RecommendationAscSource do
  @moduledoc """
  Bounded member source reader for App Store Connect Routine recommendations:
  fetches negative reviews (1–3★) and editable/live version status across up to
  5 apps within the caller's deadline.
  """

  alias CommaWeb.{RecommendationMemberIdentity, RecommendationMemberRead}

  @max_apps 5
  @max_negative_reviews 10
  @max_review_title_chars 120
  @max_review_body_chars 300
  @editable_states ~w(PREPARE_FOR_SUBMISSION DEVELOPER_REJECTED)
  @live_states ~w(READY_FOR_SALE PREORDER_READY_FOR_SALE)

  def read_member(workspace, user_id, source, deadline) do
    with {:ok, subject} <- RecommendationMemberIdentity.resolve(workspace, user_id, source),
         {:ok, data} <- collect(workspace, source, deadline) do
      {:ok, data, subject}
    end
  end

  def collect(workspace, source, deadline) do
    tenant_id = workspace["salix_tenant_id"]
    group_id = workspace["default_group_id"]

    with {:ok, loaded} <- asc_account_mod().load_credentials(tenant_id, group_id),
         :ok <- verify_binding(loaded, source["connectionId"]) do
      account = loaded[:account] || loaded["account"] || %{}
      creds = Map.take(loaded, [:key_type, :issuer_id, :key_id, :private_key])
      apps = target_apps(account)

      {app_summaries, all_negative_reviews, errors, any_success?} =
        Enum.reduce_while(apps, {[], [], [], false}, fn app, {summaries, reviews, errs, ok?} ->
          case request_opts(deadline, limit: 25) do
            :expired ->
              {:halt, {summaries, reviews, [:member_read_deadline | errs], ok?}}

            {:ok, review_opts} ->
              app_id = app["id"]
              app_name = app["name"] || app_id
              bundle_id = app["bundle_id"] || app["bundleId"]

              {next_reviews, errs, ok?} =
                case within(deadline, fn ->
                       asc_client_mod().list_reviews(creds, app_id, review_opts)
                     end) do
                  {:ok, raw_reviews} ->
                    neg =
                      raw_reviews
                      |> extract_review_list()
                      |> Enum.filter(&negative_review?/1)
                      |> Enum.map(&normalize_review(&1, app_id, app_name))

                    {reviews ++ neg, errs, true}

                  {:error, reason} ->
                    {reviews, [reason | errs], ok?}
                end

              case request_opts(deadline, []) do
                :expired ->
                  {:halt, {summaries, next_reviews, [:member_read_deadline | errs], ok?}}

                {:ok, meta_opts} ->
                  {next_summaries, errs, ok?} =
                    case within(deadline, fn ->
                           asc_client_mod().get_metadata(creds, app_id, meta_opts)
                         end) do
                      {:ok, metadata} when is_map(metadata) ->
                        {[
                           normalize_app_status(app_id, app_name, bundle_id, metadata) | summaries
                         ], errs, true}

                      {:error, reason} ->
                        {summaries, [reason | errs], ok?}

                      _other ->
                        {summaries, errs, ok?}
                    end

                  {:cont, {next_summaries, next_reviews, errs, ok?}}
              end
          end
        end)

      if Enum.member?(errors, :unauthorized) do
        maybe_mark_auth_failed(tenant_id, group_id, loaded)
      end

      if apps != [] and not any_success? and errors != [] do
        {:error, List.last(errors)}
      else
        bounded_reviews =
          all_negative_reviews
          |> Enum.sort_by(&(&1["createdDate"] || ""), :desc)
          |> Enum.take(@max_negative_reviews)

        result = %{
          "accountKeyId" => account["key_id"],
          "appCount" => account["app_count"] || length(apps),
          "apps" => Enum.reverse(app_summaries),
          "negativeReviews" => bounded_reviews,
          "partialErrors" => length(errors)
        }

        {:ok,
         if(errors != [],
           do: Map.put(result, :source_warnings, Enum.reverse(errors)),
           else: result
         )}
      end
    end
  end

  # ---- Internal helpers ----

  defp within(deadline, fun) when is_integer(deadline),
    do: RecommendationMemberRead.within(deadline, fun)

  defp within(_deadline, fun), do: fun.()

  defp request_opts(nil, base_opts), do: {:ok, base_opts}

  defp request_opts(deadline, base_opts) when is_integer(deadline) do
    remaining = deadline - SystemsClock.monotonic_time(:millisecond)

    if remaining <= 0 do
      :expired
    else
      {:ok,
       base_opts
       |> Keyword.put(:deadline_ms, deadline)
       |> Keyword.put(:receive_timeout, min(remaining, 8_000))}
    end
  end

  defp request_opts(_deadline, base_opts), do: {:ok, base_opts}

  defp maybe_mark_auth_failed(tenant_id, group_id, loaded) do
    mod = asc_account_mod()

    if Code.ensure_loaded?(mod) do
      opts =
        []
        |> maybe_put_opt(:key_id, loaded[:key_id] || get_in(loaded, [:account, "key_id"]))
        |> maybe_put_opt(
          :binding_id,
          loaded[:binding_id] || get_in(loaded, [:account, "binding_id"])
        )
        |> maybe_put_dt(:updated_at, loaded[:updated_at])

      cond do
        function_exported?(mod, :mark_auth_failed, 3) ->
          _ = mod.mark_auth_failed(tenant_id, group_id, opts)

        function_exported?(mod, :mark_auth_failed, 2) ->
          _ = mod.mark_auth_failed(tenant_id, group_id)

        true ->
          :ok
      end
    end

    :ok
  end

  defp maybe_put_opt(opts, key, val) when is_binary(val) and val != "",
    do: Keyword.put(opts, key, val)

  defp maybe_put_opt(opts, _key, _val), do: opts

  defp maybe_put_dt(opts, key, %DateTime{} = dt), do: Keyword.put(opts, key, dt)
  defp maybe_put_dt(opts, _key, _val), do: opts

  defp verify_binding(loaded, expected_binding_id) do
    binding_id =
      get_in(loaded, [:account, "binding_id"]) || get_in(loaded, ["account", "binding_id"])

    if is_binary(binding_id) and binding_id != "" and is_binary(expected_binding_id) and
         expected_binding_id != "" and binding_id != expected_binding_id do
      {:error, :asc_source_unavailable}
    else
      :ok
    end
  end

  defp target_apps(account) when is_map(account) do
    default_id = account["default_app_id"]

    discovered =
      account["discovered_apps"]
      |> List.wrap()
      |> Enum.filter(&(is_map(&1) and is_binary(&1["id"]) and String.trim(&1["id"]) != ""))

    apps =
      cond do
        discovered != [] ->
          {preferred, rest} = Enum.split_with(discovered, &(&1["id"] == default_id))
          preferred ++ rest

        is_binary(default_id) and String.trim(default_id) != "" ->
          [
            %{
              "id" => default_id,
              "name" => account["default_app_name"],
              "bundle_id" => account["default_bundle_id"]
            }
          ]

        true ->
          []
      end

    Enum.take(apps, @max_apps)
  end

  defp extract_review_list(%{"reviews" => list}) when is_list(list), do: list
  defp extract_review_list(%{"data" => list}) when is_list(list), do: list
  defp extract_review_list(list) when is_list(list), do: list
  defp extract_review_list(_), do: []

  defp negative_review?(%{} = review) do
    rating = review["rating"] || get_in(review, ["attributes", "rating"])
    is_integer(rating) and rating >= 1 and rating <= 3
  end

  defp negative_review?(_), do: false

  defp normalize_review(review, app_id, app_name) do
    attrs = review["attributes"] || %{}
    review_id = review["id"]

    %{
      "id" => review_id,
      "appId" => app_id,
      "appName" => app_name,
      "rating" => review["rating"] || attrs["rating"],
      "title" => truncate_text(review["title"] || attrs["title"], @max_review_title_chars),
      "body" => truncate_text(review["body"] || attrs["body"], @max_review_body_chars),
      "reviewer" =>
        review["reviewer_nickname"] || review["reviewerNickname"] || attrs["reviewerNickname"],
      "territory" => review["territory"] || attrs["territory"],
      "createdDate" => review["created_date"] || review["createdDate"] || attrs["createdDate"],
      "hasResponse" =>
        review["has_response"] == true or review["hasResponse"] == true or
          not is_nil(review["response"]),
      "webUrl" => review_web_url(app_id, review_id)
    }
  end

  defp normalize_app_status(app_id, app_name, bundle_id, metadata) do
    default_platform = metadata["platform"]

    versions =
      metadata["versions"]
      |> List.wrap()
      |> Enum.take(4)
      |> Enum.map(&normalize_version(&1, default_platform))

    editable_version =
      cond do
        Map.has_key?(metadata, "editable_version") ->
          normalize_version(metadata["editable_version"], default_platform)

        Map.has_key?(metadata, "editableVersion") ->
          normalize_version(metadata["editableVersion"], default_platform)

        true ->
          Enum.find(versions, &(is_map(&1) and &1["appStoreState"] in @editable_states))
      end

    live_version =
      cond do
        Map.has_key?(metadata, "live_version") ->
          normalize_version(metadata["live_version"], default_platform)

        Map.has_key?(metadata, "liveVersion") ->
          normalize_version(metadata["liveVersion"], default_platform)

        true ->
          Enum.find(versions, &(is_map(&1) and &1["appStoreState"] in @live_states))
      end

    %{
      "appId" => app_id,
      "name" => metadata["name"] || app_name,
      "bundleId" => metadata["bundle_id"] || metadata["bundleId"] || bundle_id,
      "platform" => default_platform,
      "editableVersion" => editable_version,
      "liveVersion" => live_version,
      "versions" => versions,
      "webUrl" => app_web_url(app_id)
    }
  end

  defp normalize_version(%{} = version, default_platform) do
    %{
      "id" => version["id"],
      "versionString" => version["version_string"] || version["versionString"],
      "appStoreState" => version["app_store_state"] || version["appStoreState"],
      "platform" => version["platform"] || default_platform
    }
  end

  defp normalize_version(nil, _default_platform), do: nil
  defp normalize_version(other, _default_platform), do: other

  defp review_web_url(app_id, review_id)
       when is_binary(app_id) and app_id != "" and is_binary(review_id) and review_id != "",
       do:
         "https://appstoreconnect.apple.com/apps/#{app_id}/distribution/activity/ios/ratingsResponses#review-#{review_id}"

  defp review_web_url(app_id, _review_id), do: app_web_url(app_id)

  defp app_web_url(app_id) when is_binary(app_id) and app_id != "",
    do: "https://appstoreconnect.apple.com/apps/#{app_id}/appstore"

  defp app_web_url(_), do: nil

  defp truncate_text(text, max_chars) when is_binary(text) do
    trimmed = String.trim(text)

    if String.length(trimmed) > max_chars,
      do: String.slice(trimmed, 0, max_chars) <> "…",
      else: trimmed
  end

  defp truncate_text(nil, _max_chars), do: nil
  defp truncate_text(other, max_chars), do: other |> to_string() |> truncate_text(max_chars)

  defp asc_account_mod,
    do:
      SystemsRuntime.get_env(
        :comma_web,
        :recommendation_asc_account_mod,
        SalixAgent.AppStoreConnect.Account
      )

  defp asc_client_mod,
    do:
      SystemsRuntime.get_env(
        :comma_web,
        :recommendation_asc_client_mod,
        SalixAgent.AppStoreConnect.Client
      )
end
