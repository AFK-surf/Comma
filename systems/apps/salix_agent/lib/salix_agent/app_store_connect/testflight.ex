defmodule SalixAgent.AppStoreConnect.TestFlight do
  @moduledoc """
  App Store Connect TestFlight: builds, beta groups, beta testers, and
  build/group/tester management actions.
  """

  alias SalixAgent.AppStoreConnect.HTTP

  @valid_processing_states ~w(PROCESSING FAILED INVALID VALID)

  @spec list_builds(map(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def list_builds(credentials, app_id, opts \\ [])
      when is_map(credentials) and is_binary(app_id) and is_list(opts) do
    with :ok <- HTTP.validate_id(app_id, :invalid_app_id) do
      limit = HTTP.clamp_int(Keyword.get(opts, :limit), 20, 1, 100)

      query =
        [
          {"filter[app]", app_id},
          {"include",
           "preReleaseVersion,betaAppReviewSubmission,buildBetaDetail,betaGroups,betaBuildLocalizations"},
          {"sort", "-uploadedDate"},
          {"limit", Integer.to_string(limit)}
        ]
        |> HTTP.maybe_add_query("filter[preReleaseVersion.version]", Keyword.get(opts, :version))
        |> HTTP.maybe_add_allowed_query(
          "filter[processingState]",
          Keyword.get(opts, :processing_state),
          @valid_processing_states
        )
        |> HTTP.maybe_add_bool_query("filter[expired]", Keyword.get(opts, :expired))

      with {:ok, body} <- HTTP.asc_request(credentials, :get, "/builds", query, nil, opts) do
        pre_releases = HTTP.index_included(body, "preReleaseVersions")
        beta_details = HTTP.index_included(body, "buildBetaDetails")
        review_subs = HTTP.index_included(body, "betaAppReviewSubmissions")
        beta_groups = HTTP.index_included(body, "betaGroups")
        localizations = HTTP.index_included(body, "betaBuildLocalizations")
        now = SystemsClock.utc_now()

        builds =
          body
          |> Map.get("data", [])
          |> List.wrap()
          |> Enum.map(fn item ->
            attrs = Map.get(item, "attributes") || %{}

            pre_rel =
              Map.get(pre_releases, HTTP.relationship_id(item, "preReleaseVersion")) || %{}

            detail = Map.get(beta_details, HTTP.relationship_id(item, "buildBetaDetail")) || %{}

            review =
              Map.get(review_subs, HTTP.relationship_id(item, "betaAppReviewSubmission")) || %{}

            groups =
              item
              |> HTTP.relationship_ids("betaGroups")
              |> Enum.map(&Map.get(beta_groups, &1))
              |> Enum.reject(&is_nil/1)
              |> Enum.map(fn grp ->
                g_attrs = Map.get(grp, "attributes") || %{}

                %{
                  "id" => Map.get(grp, "id"),
                  "name" => Map.get(g_attrs, "name"),
                  "is_internal_group" => Map.get(g_attrs, "isInternalGroup", false)
                }
              end)

            what_to_test =
              item
              |> HTTP.relationship_ids("betaBuildLocalizations")
              |> Enum.map(&Map.get(localizations, &1))
              |> Enum.reject(&is_nil/1)
              |> Enum.map(fn loc ->
                l_attrs = Map.get(loc, "attributes") || %{}

                %{
                  "id" => Map.get(loc, "id"),
                  "locale" => Map.get(l_attrs, "locale"),
                  "whats_new" => Map.get(l_attrs, "whatsNew")
                }
              end)

            expired? = Map.get(attrs, "expired", false)
            expiration_date = Map.get(attrs, "expirationDate")
            uses_non_exempt = Map.get(attrs, "usesNonExemptEncryption")

            %{
              "id" => Map.get(item, "id"),
              "app_version" => get_in(pre_rel, ["attributes", "version"]),
              "build_number" => Map.get(attrs, "version"),
              "processing_state" => Map.get(attrs, "processingState"),
              "expired" => expired?,
              "expiration_date" => expiration_date,
              "expires_in_days" => compute_expires_in_days(expiration_date, expired?, now),
              "uploaded_date" => Map.get(attrs, "uploadedDate"),
              "uses_non_exempt_encryption" => uses_non_exempt,
              "export_compliance_missing" => is_nil(uses_non_exempt),
              "internal_build_state" => get_in(detail, ["attributes", "internalBuildState"]),
              "external_build_state" => get_in(detail, ["attributes", "externalBuildState"]),
              "beta_review_state" => get_in(review, ["attributes", "betaReviewState"]),
              "beta_groups" => groups,
              "what_to_test" => what_to_test
            }
          end)

        {:ok, %{"app_id" => app_id, "count" => length(builds), "builds" => builds}}
      end
    end
  end

  @spec list_beta_groups(map(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def list_beta_groups(credentials, app_id, opts \\ [])
      when is_map(credentials) and is_binary(app_id) and is_list(opts) do
    with :ok <- HTTP.validate_id(app_id, :invalid_app_id) do
      limit = HTTP.clamp_int(Keyword.get(opts, :limit), 50, 1, 200)

      query =
        [
          {"filter[app]", app_id},
          {"include", "betaTesters"},
          {"limit", Integer.to_string(limit)}
        ]
        |> HTTP.maybe_add_bool_query(
          "filter[isInternalGroup]",
          Keyword.get(opts, :is_internal_group)
        )

      with {:ok, body} <- HTTP.asc_request(credentials, :get, "/betaGroups", query, nil, opts) do
        team_id = HTTP.fetch_str(credentials, [:issuer_id, "issuer_id"])

        groups =
          body
          |> Map.get("data", [])
          |> List.wrap()
          |> Enum.map(fn item ->
            grp = normalize_beta_group(item)
            Map.put(grp, "asc_url", asc_beta_group_url(team_id, app_id, grp["id"]))
          end)

        {:ok, %{"app_id" => app_id, "count" => length(groups), "beta_groups" => groups}}
      end
    end
  end

  @spec list_beta_testers(map(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def list_beta_testers(credentials, app_id, opts \\ [])
      when is_map(credentials) and is_binary(app_id) and is_list(opts) do
    beta_group_id = Keyword.get(opts, :beta_group_id)

    with :ok <- HTTP.validate_id(app_id, :invalid_app_id),
         :ok <- HTTP.maybe_validate_id(beta_group_id, :invalid_beta_group_id) do
      limit = HTTP.clamp_int(Keyword.get(opts, :limit), 50, 1, 200)

      query =
        [
          {"filter[apps]", app_id},
          {"include", "betaGroups"},
          {"limit", Integer.to_string(limit)}
        ]
        |> HTTP.maybe_add_query("filter[betaGroups]", beta_group_id)
        |> HTTP.maybe_add_query("filter[email]", Keyword.get(opts, :email))

      with {:ok, body} <- HTTP.asc_request(credentials, :get, "/betaTesters", query, nil, opts) do
        groups_by_id = HTTP.index_included(body, "betaGroups")

        testers =
          body
          |> Map.get("data", [])
          |> List.wrap()
          |> Enum.map(&normalize_beta_tester(&1, groups_by_id))

        {:ok, %{"app_id" => app_id, "count" => length(testers), "beta_testers" => testers}}
      end
    end
  end

  @spec manage_testflight_build(map(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def manage_testflight_build(credentials, params, opts \\ [])
      when is_map(credentials) and is_map(params) and is_list(opts) do
    action = HTTP.fetch_str(params, ["action", :action])
    build_id = HTTP.fetch_str(params, ["build_id", :build_id])

    with :ok <- HTTP.validate_id(build_id || "", :invalid_build_id) do
      case action do
        "set_what_to_test" ->
          set_build_what_to_test(credentials, build_id, params, opts)

        "add_to_groups" ->
          update_build_beta_groups(credentials, build_id, params, :post, "add_to_groups", opts)

        "remove_from_groups" ->
          update_build_beta_groups(
            credentials,
            build_id,
            params,
            :delete,
            "remove_from_groups",
            opts
          )

        "submit_beta_review" ->
          submit_build_beta_review(credentials, build_id, opts)

        "set_export_compliance" ->
          set_build_export_compliance(credentials, build_id, params, opts)

        "expire" ->
          expire_build(credentials, build_id, opts)

        _ ->
          {:error, :invalid_action}
      end
    end
  end

  @spec manage_beta_group(map(), String.t(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def manage_beta_group(credentials, app_id, params, opts \\ [])
      when is_map(credentials) and is_binary(app_id) and is_map(params) and is_list(opts) do
    case HTTP.fetch_str(params, ["action", :action]) do
      "create" -> create_beta_group(credentials, app_id, params, opts)
      "update" -> update_beta_group(credentials, params, opts)
      "delete" -> delete_beta_group(credentials, params, opts)
      _ -> {:error, :invalid_action}
    end
  end

  @spec manage_beta_testers(map(), String.t(), map(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def manage_beta_testers(credentials, app_id, params, opts \\ [])
      when is_map(credentials) and is_binary(app_id) and is_map(params) and is_list(opts) do
    with :ok <- HTTP.validate_id(app_id, :invalid_app_id) do
      case HTTP.fetch_str(params, ["action", :action]) do
        "invite" -> invite_beta_tester(credentials, params, opts)
        "remove" -> remove_beta_tester(credentials, app_id, params, opts)
        _ -> {:error, :invalid_action}
      end
    end
  end

  # ---- Build mutations ----

  defp set_build_what_to_test(credentials, build_id, params, opts) do
    locale = HTTP.fetch_str(params, ["locale", :locale])
    whats_new = HTTP.fetch_str(params, ["whats_new", :whats_new])

    cond do
      is_nil(locale) or String.length(locale) > 32 ->
        {:error, :invalid_locale}

      is_nil(whats_new) ->
        {:error, :no_fields_to_update}

      nfc_len(whats_new) > 4_000 ->
        {:error, {:field_too_long, "whats_new", 4_000, nfc_len(whats_new)}}

      true ->
        with {:ok, list_resp} <-
               HTTP.asc_request(
                 credentials,
                 :get,
                 "/builds/#{build_id}/betaBuildLocalizations",
                 [{"limit", "50"}],
                 nil,
                 opts
               ) do
          existing =
            list_resp
            |> Map.get("data", [])
            |> List.wrap()
            |> Enum.find(&(get_in(&1, ["attributes", "locale"]) == locale))

          result =
            if is_map(existing) do
              loc_id = Map.get(existing, "id")

              payload = %{
                "data" => %{
                  "type" => "betaBuildLocalizations",
                  "id" => loc_id,
                  "attributes" => %{"whatsNew" => whats_new}
                }
              }

              HTTP.asc_request(
                credentials,
                :patch,
                "/betaBuildLocalizations/#{loc_id}",
                [],
                payload,
                opts
              )
            else
              payload = %{
                "data" => %{
                  "type" => "betaBuildLocalizations",
                  "attributes" => %{"locale" => locale, "whatsNew" => whats_new},
                  "relationships" => %{
                    "build" => %{"data" => %{"type" => "builds", "id" => build_id}}
                  }
                }
              }

              HTTP.asc_request(credentials, :post, "/betaBuildLocalizations", [], payload, opts)
            end

          with {:ok, saved} <- result do
            {:ok,
             %{
               "action" => "set_what_to_test",
               "build_id" => build_id,
               "localization_id" => get_in(saved, ["data", "id"]),
               "locale" => locale,
               "whats_new" => whats_new
             }}
          end
        end
    end
  end

  defp update_build_beta_groups(credentials, build_id, params, method, action_name, opts) do
    with {:ok, group_ids} <-
           HTTP.validate_id_list(
             HTTP.fetch_val(params, ["beta_group_ids", :beta_group_ids]),
             :missing_beta_group_ids,
             :invalid_beta_group_id
           ),
         payload = %{"data" => Enum.map(group_ids, &%{"type" => "betaGroups", "id" => &1})},
         {:ok, _resp} <-
           HTTP.asc_request(
             credentials,
             method,
             "/builds/#{build_id}/relationships/betaGroups",
             [],
             payload,
             opts
           ) do
      {:ok, %{"action" => action_name, "build_id" => build_id, "beta_group_ids" => group_ids}}
    end
  end

  defp submit_build_beta_review(credentials, build_id, opts) do
    payload = %{
      "data" => %{
        "type" => "betaAppReviewSubmissions",
        "relationships" => %{"build" => %{"data" => %{"type" => "builds", "id" => build_id}}}
      }
    }

    with {:ok, resp} <-
           HTTP.asc_request(credentials, :post, "/betaAppReviewSubmissions", [], payload, opts) do
      {:ok,
       %{
         "action" => "submit_beta_review",
         "build_id" => build_id,
         "submission_id" => get_in(resp, ["data", "id"]),
         "beta_review_state" => get_in(resp, ["data", "attributes", "betaReviewState"])
       }}
    end
  end

  defp set_build_export_compliance(credentials, build_id, params, opts) do
    uses_non_exempt =
      HTTP.fetch_val(params, ["uses_non_exempt_encryption", :uses_non_exempt_encryption])

    if is_boolean(uses_non_exempt) do
      payload = %{
        "data" => %{
          "type" => "builds",
          "id" => build_id,
          "attributes" => %{"usesNonExemptEncryption" => uses_non_exempt}
        }
      }

      with {:ok, resp} <-
             HTTP.asc_request(credentials, :patch, "/builds/#{build_id}", [], payload, opts) do
        saved = get_in(resp, ["data", "attributes", "usesNonExemptEncryption"])

        {:ok,
         %{
           "action" => "set_export_compliance",
           "build_id" => build_id,
           "uses_non_exempt_encryption" =>
             if(is_boolean(saved), do: saved, else: uses_non_exempt),
           "export_compliance_missing" => false
         }}
      end
    else
      {:error, :invalid_uses_non_exempt_encryption}
    end
  end

  defp expire_build(credentials, build_id, opts) do
    payload = %{
      "data" => %{"type" => "builds", "id" => build_id, "attributes" => %{"expired" => true}}
    }

    with {:ok, resp} <-
           HTTP.asc_request(credentials, :patch, "/builds/#{build_id}", [], payload, opts) do
      {:ok,
       %{
         "action" => "expire",
         "build_id" => build_id,
         "expired" => get_in(resp, ["data", "attributes", "expired"]) != false
       }}
    end
  end

  # ---- Beta Group mutations ----

  defp create_beta_group(credentials, app_id, params, opts) do
    name = HTTP.fetch_str(params, ["name", :name])

    with :ok <- HTTP.validate_id(app_id, :invalid_app_id),
         true <- (is_binary(name) and String.length(name) <= 255) || {:error, :invalid_group_name} do
      attrs =
        %{"name" => name}
        |> put_beta_group_attrs(params)

      payload = %{
        "data" => %{
          "type" => "betaGroups",
          "attributes" => attrs,
          "relationships" => %{"app" => %{"data" => %{"type" => "apps", "id" => app_id}}}
        }
      }

      with {:ok, resp} <- HTTP.asc_request(credentials, :post, "/betaGroups", [], payload, opts) do
        {:ok,
         %{
           "action" => "create",
           "beta_group" => normalize_beta_group(Map.get(resp, "data") || %{})
         }}
      end
    end
  end

  defp update_beta_group(credentials, params, opts) do
    group_id = HTTP.fetch_str(params, ["beta_group_id", :beta_group_id])

    with :ok <- HTTP.validate_id(group_id || "", :invalid_beta_group_id) do
      attrs =
        %{}
        |> HTTP.put_optional_str("name", HTTP.fetch_str(params, ["name", :name]))
        |> put_beta_group_attrs(params)

      if map_size(attrs) == 0 do
        {:error, :no_fields_to_update}
      else
        payload = %{"data" => %{"type" => "betaGroups", "id" => group_id, "attributes" => attrs}}

        with {:ok, resp} <-
               HTTP.asc_request(credentials, :patch, "/betaGroups/#{group_id}", [], payload, opts) do
          {:ok,
           %{
             "action" => "update",
             "beta_group" => normalize_beta_group(Map.get(resp, "data") || %{})
           }}
        end
      end
    end
  end

  defp put_beta_group_attrs(attrs, params) do
    attrs
    |> HTTP.put_optional_bool(
      "publicLinkEnabled",
      HTTP.fetch_val(params, ["public_link_enabled", :public_link_enabled])
    )
    |> HTTP.put_optional_bool(
      "publicLinkLimitEnabled",
      HTTP.fetch_val(params, ["public_link_limit_enabled", :public_link_limit_enabled])
    )
    |> HTTP.put_optional_int(
      "publicLinkLimit",
      HTTP.fetch_val(params, ["public_link_limit", :public_link_limit])
    )
    |> HTTP.put_optional_bool(
      "feedbackEnabled",
      HTTP.fetch_val(params, ["feedback_enabled", :feedback_enabled])
    )
  end

  defp delete_beta_group(credentials, params, opts) do
    group_id = HTTP.fetch_str(params, ["beta_group_id", :beta_group_id])

    with :ok <- HTTP.validate_id(group_id || "", :invalid_beta_group_id),
         {:ok, _resp} <-
           HTTP.asc_request(credentials, :delete, "/betaGroups/#{group_id}", [], nil, opts) do
      {:ok, %{"action" => "delete", "beta_group_id" => group_id, "deleted" => true}}
    end
  end

  # ---- Beta Tester mutations ----

  defp invite_beta_tester(credentials, params, opts) do
    email = HTTP.fetch_str(params, ["email", :email])

    with :ok <- HTTP.validate_email(email),
         {:ok, group_ids} <-
           HTTP.validate_id_list(
             HTTP.fetch_val(params, ["beta_group_ids", :beta_group_ids]),
             :missing_beta_group_ids,
             :invalid_beta_group_id
           ) do
      attrs =
        %{"email" => email}
        |> HTTP.put_optional_str("firstName", HTTP.fetch_str(params, ["first_name", :first_name]))
        |> HTTP.put_optional_str("lastName", HTTP.fetch_str(params, ["last_name", :last_name]))

      payload = %{
        "data" => %{
          "type" => "betaTesters",
          "attributes" => attrs,
          "relationships" => %{
            "betaGroups" => %{
              "data" => Enum.map(group_ids, &%{"type" => "betaGroups", "id" => &1})
            }
          }
        }
      }

      case HTTP.asc_request(credentials, :post, "/betaTesters", [], payload, opts) do
        {:ok, resp} ->
          {:ok,
           %{
             "action" => "invite",
             "tester" => normalize_beta_tester(Map.get(resp, "data") || %{}, %{}),
             "beta_group_ids" => group_ids,
             "already_existed" => false
           }}

        {:error, {:conflict, _detail}} ->
          add_existing_tester_to_groups(credentials, email, group_ids, opts)

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  defp add_existing_tester_to_groups(credentials, email, group_ids, opts) do
    with {:ok, search_resp} <-
           HTTP.asc_request(
             credentials,
             :get,
             "/betaTesters",
             [{"filter[email]", email}, {"limit", "5"}],
             nil,
             opts
           ),
         %{"id" => tester_id} = tester <-
           search_resp |> Map.get("data", []) |> List.wrap() |> List.first() ||
             {:error, :tester_not_found} do
      link_body = %{"data" => [%{"type" => "betaTesters", "id" => tester_id}]}

      link_result =
        Enum.reduce_while(group_ids, :ok, fn gid, :ok ->
          case HTTP.asc_request(
                 credentials,
                 :post,
                 "/betaGroups/#{gid}/relationships/betaTesters",
                 [],
                 link_body,
                 opts
               ) do
            {:ok, _} -> {:cont, :ok}
            {:error, reason} -> {:halt, {:error, reason}}
          end
        end)

      with :ok <- link_result do
        {:ok,
         %{
           "action" => "invite",
           "tester" => normalize_beta_tester(tester, %{}),
           "beta_group_ids" => group_ids,
           "already_existed" => true
         }}
      end
    end
  end

  defp remove_beta_tester(credentials, app_id, params, opts) do
    explicit_id = HTTP.fetch_str(params, ["tester_id", :tester_id])
    email = HTTP.fetch_str(params, ["email", :email])
    raw_group_ids = HTTP.fetch_val(params, ["beta_group_ids", :beta_group_ids])

    with {:ok, tester_id} <- resolve_tester_id(credentials, app_id, explicit_id, email, opts),
         {:ok, group_ids} <- HTTP.validate_optional_id_list(raw_group_ids, :invalid_beta_group_id) do
      link_body = %{"data" => [%{"type" => "betaTesters", "id" => tester_id}]}

      if group_ids == [] do
        with {:ok, _resp} <-
               HTTP.asc_request(
                 credentials,
                 :delete,
                 "/apps/#{app_id}/relationships/betaTesters",
                 [],
                 link_body,
                 opts
               ) do
          {:ok,
           %{
             "action" => "remove",
             "scope" => "app",
             "app_id" => app_id,
             "tester_id" => tester_id,
             "removed" => true
           }}
        end
      else
        remove_result =
          Enum.reduce_while(group_ids, :ok, fn gid, :ok ->
            case HTTP.asc_request(
                   credentials,
                   :delete,
                   "/betaGroups/#{gid}/relationships/betaTesters",
                   [],
                   link_body,
                   opts
                 ) do
              {:ok, _} -> {:cont, :ok}
              {:error, reason} -> {:halt, {:error, reason}}
            end
          end)

        with :ok <- remove_result do
          {:ok,
           %{
             "action" => "remove",
             "scope" => "beta_groups",
             "tester_id" => tester_id,
             "beta_group_ids" => group_ids,
             "removed" => true
           }}
        end
      end
    end
  end

  defp resolve_tester_id(_creds, _app_id, explicit_id, _email, _opts)
       when is_binary(explicit_id) and explicit_id != "" do
    with :ok <- HTTP.validate_id(explicit_id, :invalid_tester_id), do: {:ok, explicit_id}
  end

  defp resolve_tester_id(credentials, app_id, _explicit_id, email, opts) when is_binary(email) do
    with :ok <- HTTP.validate_email(email),
         {:ok, resp} <-
           HTTP.asc_request(
             credentials,
             :get,
             "/betaTesters",
             [{"filter[apps]", app_id}, {"filter[email]", email}, {"limit", "5"}],
             nil,
             opts
           ) do
      case resp |> Map.get("data", []) |> List.wrap() |> List.first() do
        %{"id" => id} when is_binary(id) -> {:ok, id}
        _ -> {:error, :tester_not_found}
      end
    end
  end

  defp resolve_tester_id(_, _, _, _, _), do: {:error, :invalid_tester_id}

  # ---- Normalization ----

  defp asc_beta_group_url(team_id, app_id, group_id)
       when is_binary(team_id) and team_id != "" and is_binary(app_id) and is_binary(group_id),
       do:
         "https://appstoreconnect.apple.com/teams/#{team_id}/apps/#{app_id}/testflight/groups/#{group_id}"

  defp asc_beta_group_url(_team_id, app_id, group_id)
       when is_binary(app_id) and is_binary(group_id),
       do: "https://appstoreconnect.apple.com/apps/#{app_id}/testflight/groups/#{group_id}"

  defp asc_beta_group_url(_, _, _), do: nil

  defp normalize_beta_group(item) when is_map(item) do
    attrs = Map.get(item, "attributes") || %{}

    tester_count =
      case get_in(item, ["relationships", "betaTesters", "meta", "paging", "total"]) do
        n when is_integer(n) -> n
        _ -> length(HTTP.relationship_ids(item, "betaTesters"))
      end

    %{
      "id" => Map.get(item, "id"),
      "name" => Map.get(attrs, "name"),
      "is_internal_group" => Map.get(attrs, "isInternalGroup", false),
      "has_access_to_all_builds" => Map.get(attrs, "hasAccessToAllBuilds", false),
      "public_link_enabled" => Map.get(attrs, "publicLinkEnabled", false),
      "public_link" => Map.get(attrs, "publicLink"),
      "public_link_limit_enabled" => Map.get(attrs, "publicLinkLimitEnabled", false),
      "public_link_limit" => Map.get(attrs, "publicLinkLimit"),
      "feedback_enabled" => Map.get(attrs, "feedbackEnabled", false),
      "created_date" => Map.get(attrs, "createdDate"),
      "tester_count" => tester_count
    }
  end

  defp normalize_beta_group(_), do: %{}

  defp normalize_beta_tester(item, groups_by_id) when is_map(item) do
    attrs = Map.get(item, "attributes") || %{}
    group_ids = HTTP.relationship_ids(item, "betaGroups")

    groups =
      group_ids
      |> Enum.map(&Map.get(groups_by_id, &1))
      |> Enum.reject(&is_nil/1)
      |> Enum.map(fn grp ->
        g_attrs = Map.get(grp, "attributes") || %{}

        %{
          "id" => Map.get(grp, "id"),
          "name" => Map.get(g_attrs, "name"),
          "is_internal_group" => Map.get(g_attrs, "isInternalGroup", false)
        }
      end)

    %{
      "id" => Map.get(item, "id"),
      "email" => Map.get(attrs, "email"),
      "first_name" => Map.get(attrs, "firstName"),
      "last_name" => Map.get(attrs, "lastName"),
      "invite_type" => Map.get(attrs, "inviteType"),
      "state" => Map.get(attrs, "state"),
      "beta_group_ids" => group_ids,
      "beta_groups" => groups
    }
  end

  defp normalize_beta_tester(_, _), do: %{}

  defp compute_expires_in_days(_expiration_date, true, _now), do: 0

  defp compute_expires_in_days(expiration_date, _expired, now) when is_binary(expiration_date) do
    case DateTime.from_iso8601(expiration_date) do
      {:ok, dt, _offset} -> max(0, div(DateTime.diff(dt, now, :second), 86_400))
      _ -> nil
    end
  end

  defp compute_expires_in_days(_, _, _), do: nil

  defp nfc_len(value) when is_binary(value) do
    case :unicode.characters_to_nfc_binary(value) do
      bin when is_binary(bin) -> bin |> String.to_charlist() |> length()
      _ -> value |> String.to_charlist() |> length()
    end
  end
end
