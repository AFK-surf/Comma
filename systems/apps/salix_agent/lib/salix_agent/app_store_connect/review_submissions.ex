defmodule SalixAgent.AppStoreConnect.ReviewSubmissions do
  @moduledoc """
  App Store Connect App Review submissions, review details, and item management
  (preserving all supported `item_type` relationship targets).
  """

  alias SalixAgent.AppStoreConnect.HTTP

  @valid_platforms ~w(IOS MAC_OS TV_OS VISION_OS)
  @valid_states ~w(READY_FOR_REVIEW WAITING_FOR_REVIEW IN_REVIEW UNRESOLVED_ISSUES CANCELING COMPLETING COMPLETE)
  @submittable_version_states ~w(PREPARE_FOR_SUBMISSION DEVELOPER_REJECTED REJECTED METADATA_REJECTED INVALID_BINARY)

  @review_item_rel_types %{
    "appStoreVersion" => {"appStoreVersion", "appStoreVersions"},
    "appCustomProductPageVersion" =>
      {"appCustomProductPageVersion", "appCustomProductPageVersions"},
    "appStoreVersionExperiment" => {"appStoreVersionExperiment", "appStoreVersionExperiments"},
    "appStoreVersionExperimentV2" =>
      {"appStoreVersionExperimentV2", "appStoreVersionExperiments"},
    "appEvent" => {"appEvent", "appEvents"},
    "backgroundAssetVersion" => {"backgroundAssetVersion", "backgroundAssetVersions"}
  }

  @spec list_review_submissions(map(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def list_review_submissions(credentials, app_id, opts \\ [])
      when is_map(credentials) and is_binary(app_id) and is_list(opts) do
    version_id = Keyword.get(opts, :version_id)

    with :ok <- HTTP.validate_id(app_id, :invalid_app_id),
         :ok <- HTTP.maybe_validate_id(version_id, :invalid_version_id) do
      limit = HTTP.clamp_int(Keyword.get(opts, :limit), 20, 1, 50)

      query =
        [{"include", "items,appStoreVersionForReview"}, {"limit", Integer.to_string(limit)}]
        |> HTTP.maybe_add_allowed_query(
          "filter[platform]",
          Keyword.get(opts, :platform),
          @valid_platforms
        )
        |> HTTP.maybe_add_allowed_query("filter[state]", Keyword.get(opts, :state), @valid_states)

      with {:ok, body} <-
             HTTP.asc_request(
               credentials,
               :get,
               "/apps/#{app_id}/reviewSubmissions",
               query,
               nil,
               opts
             ) do
        items_by_id = HTTP.index_included(body, "reviewSubmissionItems")
        versions_by_id = HTTP.index_included(body, "appStoreVersions")

        submissions =
          body
          |> Map.get("data", [])
          |> List.wrap()
          |> Enum.map(fn sub ->
            attrs = Map.get(sub, "attributes") || %{}
            ver_id = HTTP.relationship_id(sub, "appStoreVersionForReview")
            ver = ver_id && Map.get(versions_by_id, ver_id)
            ver_attrs = (ver && Map.get(ver, "attributes")) || %{}

            sub_items =
              sub
              |> HTTP.relationship_ids("items")
              |> Enum.map(&Map.get(items_by_id, &1))
              |> Enum.reject(&is_nil/1)
              |> Enum.map(&normalize_item/1)

            state = Map.get(attrs, "state")

            %{
              "id" => Map.get(sub, "id"),
              "platform" => Map.get(attrs, "platform"),
              "state" => state,
              "submitted_date" => Map.get(attrs, "submittedDate"),
              "unresolved_issues" => state == "UNRESOLVED_ISSUES",
              "app_store_version" =>
                if(is_map(ver),
                  do: %{
                    "id" => Map.get(ver, "id"),
                    "version_string" => Map.get(ver_attrs, "versionString"),
                    "app_store_state" => Map.get(ver_attrs, "appStoreState")
                  }
                ),
              "items" => sub_items
            }
          end)

        detail_version_id =
          version_id || Enum.find_value(submissions, &get_in(&1, ["app_store_version", "id"]))

        review_detail =
          if is_binary(detail_version_id) and Keyword.get(opts, :include_review_detail, true),
            do: fetch_review_detail(credentials, detail_version_id, opts)

        next_submittable_version =
          if Keyword.get(opts, :include_next_submittable_version, true),
            do: fetch_next_submittable_version(credentials, app_id, opts)

        {:ok,
         %{
           "app_id" => app_id,
           "count" => length(submissions),
           "submissions" => submissions,
           "review_detail" => review_detail,
           "next_submittable_version" => next_submittable_version
         }}
      end
    end
  end

  @spec manage_review_submission(map(), String.t(), map(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def manage_review_submission(credentials, app_id, params, opts \\ [])
      when is_map(credentials) and is_binary(app_id) and is_map(params) and is_list(opts) do
    case HTTP.fetch_str(params, ["action", :action]) do
      "update_review_detail" -> update_review_detail(credentials, params, opts)
      "create_submission" -> create_submission(credentials, app_id, params, opts)
      "add_item" -> add_item(credentials, params, opts)
      "remove_item" -> remove_item(credentials, params, opts)
      "submit" -> patch_submission_flag(credentials, params, "submitted", "submit", opts)
      "cancel" -> patch_submission_flag(credentials, params, "canceled", "cancel", opts)
      _ -> {:error, :invalid_action}
    end
  end

  # ---- Internal helpers ----

  defp fetch_next_submittable_version(credentials, app_id, opts) do
    case HTTP.asc_request(
           credentials,
           :get,
           "/apps/#{app_id}/appStoreVersions",
           [{"include", "build"}, {"limit", "10"}],
           nil,
           opts
         ) do
      {:ok, resp} ->
        builds_by_id = HTTP.index_included(resp, "builds")

        candidates =
          resp
          |> Map.get("data", [])
          |> List.wrap()
          |> Enum.filter(
            &(get_in(&1, ["attributes", "appStoreState"]) in @submittable_version_states)
          )

        chosen =
          Enum.find(
            candidates,
            &(get_in(&1, ["attributes", "appStoreState"]) == "PREPARE_FOR_SUBMISSION")
          ) ||
            List.first(candidates)

        case chosen do
          %{"id" => ver_id} = ver ->
            attrs = Map.get(ver, "attributes") || %{}
            build_id = HTTP.relationship_id(ver, "build")
            build_obj = build_id && Map.get(builds_by_id, build_id)

            %{
              "id" => ver_id,
              "version_string" => Map.get(attrs, "versionString"),
              "app_store_state" => Map.get(attrs, "appStoreState"),
              "platform" => Map.get(attrs, "platform"),
              "has_build" => is_binary(build_id),
              "build_id" => build_id,
              "build_number" => build_obj && get_in(build_obj, ["attributes", "version"])
            }

          _ ->
            nil
        end

      _ ->
        nil
    end
  end

  defp fetch_review_detail(credentials, version_id, opts) do
    case HTTP.asc_request(
           credentials,
           :get,
           "/appStoreVersions/#{version_id}/appStoreReviewDetail",
           [],
           nil,
           opts
         ) do
      {:ok, %{"data" => data}} when is_map(data) -> normalize_review_detail(data, version_id)
      _ -> nil
    end
  end

  defp update_review_detail(credentials, params, opts) do
    explicit_detail_id = HTTP.fetch_str(params, ["review_detail_id", :review_detail_id])
    version_id = HTTP.fetch_str(params, ["version_id", :version_id])

    attrs =
      %{}
      |> HTTP.put_optional_str(
        "contactFirstName",
        HTTP.fetch_str(params, ["contact_first_name", :contact_first_name])
      )
      |> HTTP.put_optional_str(
        "contactLastName",
        HTTP.fetch_str(params, ["contact_last_name", :contact_last_name])
      )
      |> HTTP.put_optional_str(
        "contactPhone",
        HTTP.fetch_str(params, ["contact_phone", :contact_phone])
      )
      |> HTTP.put_optional_str(
        "contactEmail",
        HTTP.fetch_str(params, ["contact_email", :contact_email])
      )
      |> HTTP.put_optional_str(
        "demoAccountName",
        HTTP.fetch_str(params, ["demo_account_name", :demo_account_name])
      )
      |> HTTP.put_optional_str(
        "demoAccountPassword",
        HTTP.fetch_str(params, ["demo_account_password", :demo_account_password])
      )
      |> HTTP.put_optional_bool(
        "demoAccountRequired",
        HTTP.fetch_val(params, ["demo_account_required", :demo_account_required])
      )
      |> HTTP.put_optional_str("notes", HTTP.fetch_str(params, ["notes", :notes]))

    cond do
      map_size(attrs) == 0 ->
        {:error, :no_fields_to_update}

      is_binary(explicit_detail_id) ->
        with :ok <- HTTP.validate_id(explicit_detail_id, :invalid_review_detail_id) do
          patch_review_detail(credentials, explicit_detail_id, version_id, attrs, opts)
        end

      is_binary(version_id) ->
        with :ok <- HTTP.validate_id(version_id, :invalid_version_id) do
          case fetch_review_detail(credentials, version_id, opts) do
            %{"id" => detail_id} when is_binary(detail_id) ->
              patch_review_detail(credentials, detail_id, version_id, attrs, opts)

            _ ->
              payload = %{
                "data" => %{
                  "type" => "appStoreReviewDetails",
                  "attributes" => attrs,
                  "relationships" => %{
                    "appStoreVersion" => %{
                      "data" => %{"type" => "appStoreVersions", "id" => version_id}
                    }
                  }
                }
              }

              with {:ok, resp} <-
                     HTTP.asc_request(
                       credentials,
                       :post,
                       "/appStoreReviewDetails",
                       [],
                       payload,
                       opts
                     ) do
                {:ok,
                 %{
                   "action" => "update_review_detail",
                   "review_detail" =>
                     normalize_review_detail(Map.get(resp, "data") || %{}, version_id)
                 }}
              end
          end
        end

      true ->
        {:error, :invalid_version_id}
    end
  end

  defp patch_review_detail(credentials, detail_id, version_id, attrs, opts) do
    payload = %{
      "data" => %{"type" => "appStoreReviewDetails", "id" => detail_id, "attributes" => attrs}
    }

    with {:ok, resp} <-
           HTTP.asc_request(
             credentials,
             :patch,
             "/appStoreReviewDetails/#{detail_id}",
             [],
             payload,
             opts
           ) do
      {:ok,
       %{
         "action" => "update_review_detail",
         "review_detail" => normalize_review_detail(Map.get(resp, "data") || %{}, version_id)
       }}
    end
  end

  defp create_submission(credentials, app_id, params, opts) do
    platform = HTTP.fetch_str(params, ["platform", :platform]) || "IOS"
    version_id = HTTP.fetch_str(params, ["version_id", :version_id])

    with :ok <- HTTP.validate_id(app_id, :invalid_app_id),
         true <- platform in @valid_platforms || {:error, :unsupported_platform},
         :ok <- HTTP.maybe_validate_id(version_id, :invalid_version_id) do
      payload = %{
        "data" => %{
          "type" => "reviewSubmissions",
          "attributes" => %{"platform" => platform},
          "relationships" => %{"app" => %{"data" => %{"type" => "apps", "id" => app_id}}}
        }
      }

      with {:ok, resp} <-
             HTTP.asc_request(credentials, :post, "/reviewSubmissions", [], payload, opts) do
        sub_data = Map.get(resp, "data") || %{}
        sub_id = Map.get(sub_data, "id")

        item_result =
          if is_binary(version_id) and is_binary(sub_id) do
            add_item(
              credentials,
              %{
                "submission_id" => sub_id,
                "item_type" => "appStoreVersion",
                "item_id" => version_id
              },
              opts
            )
          else
            {:ok, nil}
          end

        with {:ok, added_item} <- item_result do
          {:ok,
           %{
             "action" => "create_submission",
             "submission_id" => sub_id,
             "platform" => get_in(sub_data, ["attributes", "platform"]) || platform,
             "state" => get_in(sub_data, ["attributes", "state"]),
             "added_item" => added_item && added_item["item"]
           }}
        end
      end
    end
  end

  defp add_item(credentials, params, opts) do
    submission_id = HTTP.fetch_str(params, ["submission_id", :submission_id])
    item_type = HTTP.fetch_str(params, ["item_type", :item_type]) || "appStoreVersion"
    item_id = HTTP.fetch_str(params, ["item_id", :item_id, "version_id", :version_id])

    with :ok <- HTTP.validate_id(submission_id || "", :invalid_submission_id),
         {:ok, {rel_key, res_type}} <-
           Map.fetch(@review_item_rel_types, item_type) |> HTTP.ok_or(:invalid_item_type),
         :ok <- HTTP.validate_id(item_id || "", :invalid_item_id) do
      payload = %{
        "data" => %{
          "type" => "reviewSubmissionItems",
          "relationships" => %{
            "reviewSubmission" => %{
              "data" => %{"type" => "reviewSubmissions", "id" => submission_id}
            },
            rel_key => %{"data" => %{"type" => res_type, "id" => item_id}}
          }
        }
      }

      with {:ok, resp} <-
             HTTP.asc_request(credentials, :post, "/reviewSubmissionItems", [], payload, opts) do
        {:ok,
         %{
           "action" => "add_item",
           "submission_id" => submission_id,
           "item" => normalize_item(Map.get(resp, "data") || %{})
         }}
      end
    end
  end

  defp remove_item(credentials, params, opts) do
    item_id = HTTP.fetch_str(params, ["item_id", :item_id])

    with :ok <- HTTP.validate_id(item_id || "", :invalid_item_id),
         {:ok, _resp} <-
           HTTP.asc_request(
             credentials,
             :delete,
             "/reviewSubmissionItems/#{item_id}",
             [],
             nil,
             opts
           ) do
      {:ok, %{"action" => "remove_item", "item_id" => item_id, "removed" => true}}
    end
  end

  defp patch_submission_flag(credentials, params, attr_key, action_name, opts) do
    submission_id = HTTP.fetch_str(params, ["submission_id", :submission_id])

    with :ok <- HTTP.validate_id(submission_id || "", :invalid_submission_id) do
      payload = %{
        "data" => %{
          "type" => "reviewSubmissions",
          "id" => submission_id,
          "attributes" => %{attr_key => true}
        }
      }

      with {:ok, resp} <-
             HTTP.asc_request(
               credentials,
               :patch,
               "/reviewSubmissions/#{submission_id}",
               [],
               payload,
               opts
             ) do
        data = Map.get(resp, "data") || %{}
        attrs = Map.get(data, "attributes") || %{}

        {:ok,
         %{
           "action" => action_name,
           "submission_id" => submission_id,
           "state" => Map.get(attrs, "state"),
           "submitted_date" => Map.get(attrs, "submittedDate")
         }}
      end
    end
  end

  defp normalize_item(item) when is_map(item) do
    attrs = Map.get(item, "attributes") || %{}
    rels = Map.get(item, "relationships") || %{}

    {item_type, target_id} =
      rels
      |> Map.drop(["reviewSubmission"])
      |> Enum.find_value({nil, nil}, fn {rel_key, rel_val} ->
        case get_in(rel_val, ["data", "id"]) do
          id when is_binary(id) -> {rel_key, id}
          _ -> nil
        end
      end)

    %{
      "id" => Map.get(item, "id"),
      "state" => Map.get(attrs, "state"),
      "item_type" => item_type,
      "target_id" => target_id
    }
  end

  defp normalize_item(_), do: %{}

  defp normalize_review_detail(item, version_id) when is_map(item) do
    attrs = Map.get(item, "attributes") || %{}
    pw = Map.get(attrs, "demoAccountPassword")

    %{
      "id" => Map.get(item, "id"),
      "version_id" => version_id,
      "contact_first_name" => Map.get(attrs, "contactFirstName"),
      "contact_last_name" => Map.get(attrs, "contactLastName"),
      "contact_phone" => Map.get(attrs, "contactPhone"),
      "contact_email" => Map.get(attrs, "contactEmail"),
      "demo_account_required" => Map.get(attrs, "demoAccountRequired", false),
      "demo_account_name" => Map.get(attrs, "demoAccountName"),
      "has_demo_password" => is_binary(pw) and pw != "",
      "notes" => Map.get(attrs, "notes")
    }
  end

  defp normalize_review_detail(_, _), do: nil
end
