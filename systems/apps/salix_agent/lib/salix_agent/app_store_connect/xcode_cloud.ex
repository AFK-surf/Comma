defmodule SalixAgent.AppStoreConnect.XcodeCloud do
  @moduledoc """
  App Store Connect Xcode Cloud: workflows, build runs, failure/test details,
  and starting/rerunning build runs.
  """

  alias SalixAgent.AppStoreConnect.HTTP

  @spec list_ci_workflows(map(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def list_ci_workflows(credentials, app_id, opts \\ [])
      when is_map(credentials) and is_binary(app_id) and is_list(opts) do
    limit = HTTP.clamp_int(Keyword.get(opts, :limit), 20, 1, 50)
    team_id = HTTP.fetch_str(credentials, [:issuer_id, "issuer_id"])

    with :ok <- HTTP.validate_id(app_id, :invalid_app_id) do
      case HTTP.asc_request(credentials, :get, "/apps/#{app_id}/ciProduct", [], nil, opts) do
        {:ok, %{"data" => %{"id" => product_id} = product}} when is_binary(product_id) ->
          with {:ok, wf_resp} <-
                 HTTP.asc_request(
                   credentials,
                   :get,
                   "/ciProducts/#{product_id}/workflows",
                   [{"limit", "50"}],
                   nil,
                   opts
                 ),
               {:ok, runs_resp} <-
                 HTTP.asc_request(
                   credentials,
                   :get,
                   "/ciProducts/#{product_id}/buildRuns",
                   [
                     {"include", "workflow,sourceBranchOrTag"},
                     {"sort", "-number"},
                     {"limit", Integer.to_string(limit)}
                   ],
                   nil,
                   opts
                 ) do
            workflows =
              wf_resp
              |> Map.get("data", [])
              |> List.wrap()
              |> Enum.map(fn wf ->
                attrs = Map.get(wf, "attributes") || %{}

                %{
                  "id" => Map.get(wf, "id"),
                  "name" => Map.get(attrs, "name"),
                  "description" => Map.get(attrs, "description"),
                  "is_enabled" => Map.get(attrs, "isEnabled", false),
                  "is_locked_for_editing" => Map.get(attrs, "isLockedForEditing", false),
                  "clean" => Map.get(attrs, "clean", false),
                  "last_modified_date" => Map.get(attrs, "lastModifiedDate")
                }
              end)

            wf_by_id = HTTP.index_included(runs_resp, "ciWorkflows")
            refs_by_id = HTTP.index_included(runs_resp, "scmGitReferences")

            build_runs =
              runs_resp
              |> Map.get("data", [])
              |> List.wrap()
              |> Enum.map(&normalize_build_run(&1, wf_by_id, refs_by_id, team_id, app_id))

            {repositories, git_references} =
              fetch_repositories_and_refs(credentials, product_id, opts)

            {:ok,
             %{
               "app_id" => app_id,
               "configured" => true,
               "ci_product_id" => product_id,
               "ci_product_name" => get_in(product, ["attributes", "name"]),
               "asc_url" => asc_ci_builds_url(team_id, app_id),
               "workflows" => workflows,
               "build_runs" => build_runs,
               "repositories" => repositories,
               "git_references" => git_references
             }}
          end

        {:ok, _} ->
          {:ok, unconfigured_payload(app_id, team_id)}

        {:error, :not_found} ->
          {:ok, unconfigured_payload(app_id, team_id)}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  @spec get_ci_build_details(map(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def get_ci_build_details(credentials, build_run_id, opts \\ [])
      when is_map(credentials) and is_binary(build_run_id) and is_list(opts) do
    with :ok <- HTTP.validate_id(build_run_id, :invalid_build_run_id),
         {:ok, run_resp} <-
           HTTP.asc_request(
             credentials,
             :get,
             "/ciBuildRuns/#{build_run_id}",
             [{"include", "workflow,sourceBranchOrTag"}],
             nil,
             opts
           ),
         {:ok, actions_resp} <-
           HTTP.asc_request(
             credentials,
             :get,
             "/ciBuildRuns/#{build_run_id}/actions",
             [{"limit", "50"}],
             nil,
             opts
           ) do
      wf_by_id = HTTP.index_included(run_resp, "ciWorkflows")
      refs_by_id = HTTP.index_included(run_resp, "scmGitReferences")
      team_id = HTTP.fetch_str(credentials, [:issuer_id, "issuer_id"])
      app_id = Keyword.get(opts, :app_id)

      build_run =
        normalize_build_run(
          Map.get(run_resp, "data") || %{},
          wf_by_id,
          refs_by_id,
          team_id,
          app_id
        )

      actions =
        actions_resp
        |> Map.get("data", [])
        |> List.wrap()
        |> Enum.with_index()
        |> Enum.map(fn {action, idx} ->
          normalized = normalize_build_action(action)
          inspect? = idx < 8

          issues =
            if inspect? and action_needs_issues?(normalized),
              do: fetch_action_issues(credentials, normalized["id"], opts),
              else: []

          test_results =
            if inspect? and action_needs_test_results?(normalized),
              do: fetch_action_test_results(credentials, normalized["id"], opts),
              else: []

          normalized |> Map.put("issues", issues) |> Map.put("test_results", test_results)
        end)

      {:ok,
       %{
         "build_run" => build_run,
         "actions" => actions,
         "failed_action_count" =>
           Enum.count(actions, &(&1["completion_status"] in ["FAILED", "ERRORED"])),
         "error_count" =>
           Enum.reduce(actions, 0, &(&2 + ci_issue_count(&1["issue_counts"], "errors"))),
         "test_failure_count" =>
           Enum.reduce(actions, 0, &(&2 + ci_issue_count(&1["issue_counts"], "testFailures")))
       }}
    end
  end

  @spec manage_ci_build(map(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def manage_ci_build(credentials, params, opts \\ [])
      when is_map(credentials) and is_map(params) and is_list(opts) do
    case HTTP.fetch_str(params, ["action", :action]) do
      "start" ->
        workflow_id = HTTP.fetch_str(params, ["workflow_id", :workflow_id])
        git_ref_id = HTTP.fetch_str(params, ["git_reference_id", :git_reference_id])
        clean = HTTP.fetch_val(params, ["clean", :clean])

        with :ok <- HTTP.validate_id(workflow_id || "", :invalid_workflow_id),
             :ok <- HTTP.maybe_validate_id(git_ref_id, :invalid_git_reference_id) do
          rels =
            %{"workflow" => %{"data" => %{"type" => "ciWorkflows", "id" => workflow_id}}}
            |> HTTP.maybe_put_rel("sourceBranchOrTag", "scmGitReferences", git_ref_id)

          payload = %{
            "data" => %{
              "type" => "ciBuildRuns",
              "attributes" => HTTP.put_optional_bool(%{}, "clean", clean),
              "relationships" => rels
            }
          }

          with {:ok, resp} <-
                 HTTP.asc_request(credentials, :post, "/ciBuildRuns", [], payload, opts) do
            data = Map.get(resp, "data") || %{}
            r_attrs = Map.get(data, "attributes") || %{}

            {:ok,
             %{
               "action" => "start",
               "build_run_id" => Map.get(data, "id"),
               "workflow_id" => workflow_id,
               "git_reference_id" => git_ref_id,
               "number" => Map.get(r_attrs, "number"),
               "execution_progress" => Map.get(r_attrs, "executionProgress")
             }}
          end
        end

      "rerun" ->
        source_id = HTTP.fetch_str(params, ["build_run_id", :build_run_id])
        clean = HTTP.fetch_val(params, ["clean", :clean])

        with :ok <- HTTP.validate_id(source_id || "", :invalid_build_run_id) do
          payload = %{
            "data" => %{
              "type" => "ciBuildRuns",
              "attributes" => HTTP.put_optional_bool(%{}, "clean", clean),
              "relationships" => %{
                "buildRun" => %{"data" => %{"type" => "ciBuildRuns", "id" => source_id}}
              }
            }
          }

          with {:ok, resp} <-
                 HTTP.asc_request(credentials, :post, "/ciBuildRuns", [], payload, opts) do
            data = Map.get(resp, "data") || %{}
            r_attrs = Map.get(data, "attributes") || %{}

            {:ok,
             %{
               "action" => "rerun",
               "source_build_run_id" => source_id,
               "build_run_id" => Map.get(data, "id"),
               "number" => Map.get(r_attrs, "number"),
               "execution_progress" => Map.get(r_attrs, "executionProgress")
             }}
          end
        end

      "cancel" ->
        {:error, :cancel_not_supported_by_apple}

      _ ->
        {:error, :invalid_action}
    end
  end

  # ---- Internal helpers ----

  defp unconfigured_payload(app_id, team_id) do
    %{
      "app_id" => app_id,
      "configured" => false,
      "asc_url" => asc_ci_builds_url(team_id, app_id),
      "workflows" => [],
      "build_runs" => [],
      "repositories" => [],
      "git_references" => []
    }
  end

  defp normalize_build_run(run, wf_by_id, refs_by_id, team_id, app_id) when is_map(run) do
    attrs = Map.get(run, "attributes") || %{}
    run_id = Map.get(run, "id")
    wf_id = HTTP.relationship_id(run, "workflow")
    ref_id = HTTP.relationship_id(run, "sourceBranchOrTag")
    wf_obj = wf_id && Map.get(wf_by_id, wf_id)
    ref_obj = ref_id && Map.get(refs_by_id, ref_id)

    %{
      "id" => run_id,
      "number" => Map.get(attrs, "number"),
      "execution_progress" => Map.get(attrs, "executionProgress"),
      "completion_status" => Map.get(attrs, "completionStatus"),
      "start_reason" => Map.get(attrs, "startReason"),
      "cancel_reason" => Map.get(attrs, "cancelReason"),
      "is_pull_request_build" => Map.get(attrs, "isPullRequestBuild", false),
      "created_date" => Map.get(attrs, "createdDate"),
      "started_date" => Map.get(attrs, "startedDate"),
      "finished_date" => Map.get(attrs, "finishedDate"),
      "issue_counts" => Map.get(attrs, "issueCounts"),
      "source_commit" => normalize_commit(Map.get(attrs, "sourceCommit")),
      "workflow_id" => wf_id,
      "workflow_name" => wf_obj && get_in(wf_obj, ["attributes", "name"]),
      "source_branch_or_tag_id" => ref_id,
      "git_reference" => ref_obj && get_in(ref_obj, ["attributes", "name"]),
      "git_reference_kind" => ref_obj && get_in(ref_obj, ["attributes", "kind"]),
      "asc_url" => asc_ci_build_run_url(team_id, app_id, run_id)
    }
  end

  defp normalize_build_run(_, _, _, _, _), do: %{}

  defp asc_ci_builds_url(team_id, app_id)
       when is_binary(team_id) and team_id != "" and is_binary(app_id),
       do: "https://appstoreconnect.apple.com/teams/#{team_id}/apps/#{app_id}/ci/builds"

  defp asc_ci_builds_url(_team_id, app_id) when is_binary(app_id),
    do: "https://appstoreconnect.apple.com/apps/#{app_id}/ci/builds"

  defp asc_ci_builds_url(_, _), do: nil

  defp asc_ci_build_run_url(team_id, app_id, run_id) when is_binary(run_id) do
    case asc_ci_builds_url(team_id, app_id) do
      base when is_binary(base) -> "#{base}/#{run_id}"
      _ -> nil
    end
  end

  defp asc_ci_build_run_url(_, _, _), do: nil

  defp normalize_commit(commit) when is_map(commit) do
    %{
      "sha" => Map.get(commit, "commitSha"),
      "message" => Map.get(commit, "message"),
      "author" => get_in(commit, ["author", "displayName"]),
      "html_url" => Map.get(commit, "htmlUrl")
    }
  end

  defp normalize_commit(_), do: nil

  defp fetch_repositories_and_refs(credentials, product_id, opts) do
    case HTTP.asc_request(
           credentials,
           :get,
           "/ciProducts/#{product_id}/primaryRepositories",
           [{"limit", "10"}],
           nil,
           opts
         ) do
      {:ok, repos_resp} ->
        repos =
          repos_resp
          |> Map.get("data", [])
          |> List.wrap()
          |> Enum.map(fn repo ->
            attrs = Map.get(repo, "attributes") || %{}

            %{
              "id" => Map.get(repo, "id"),
              "owner_name" => Map.get(attrs, "ownerName"),
              "repository_name" => Map.get(attrs, "repositoryName"),
              "http_clone_url" => Map.get(attrs, "httpCloneUrl")
            }
          end)

        refs =
          case List.first(repos) do
            %{"id" => repo_id} when is_binary(repo_id) ->
              fetch_git_references(credentials, repo_id, opts)

            _ ->
              []
          end

        {repos, refs}

      _ ->
        {[], []}
    end
  end

  defp fetch_git_references(credentials, repo_id, opts) do
    case HTTP.asc_request(
           credentials,
           :get,
           "/scmRepositories/#{repo_id}/gitReferences",
           [{"limit", "100"}],
           nil,
           opts
         ) do
      {:ok, refs_resp} ->
        refs_resp
        |> Map.get("data", [])
        |> List.wrap()
        |> Enum.reject(&(get_in(&1, ["attributes", "isDeleted"]) == true))
        |> Enum.map(fn ref ->
          attrs = Map.get(ref, "attributes") || %{}

          %{
            "id" => Map.get(ref, "id"),
            "name" => Map.get(attrs, "name"),
            "canonical_name" => Map.get(attrs, "canonicalName"),
            "kind" => Map.get(attrs, "kind")
          }
        end)
        |> Enum.sort_by(fn ref ->
          kind_rank = if ref["kind"] == "BRANCH", do: 0, else: 1
          default_rank = if ref["name"] in ["main", "master"], do: 0, else: 1
          {kind_rank, default_rank, ref["name"] || ""}
        end)

      _ ->
        []
    end
  end

  defp normalize_build_action(action) when is_map(action) do
    attrs = Map.get(action, "attributes") || %{}

    %{
      "id" => Map.get(action, "id"),
      "name" => Map.get(attrs, "name"),
      "action_type" => Map.get(attrs, "actionType"),
      "execution_progress" => Map.get(attrs, "executionProgress"),
      "completion_status" => Map.get(attrs, "completionStatus"),
      "is_required_to_pass" => Map.get(attrs, "isRequiredToPass", false),
      "started_date" => Map.get(attrs, "startedDate"),
      "finished_date" => Map.get(attrs, "finishedDate"),
      "issue_counts" => Map.get(attrs, "issueCounts")
    }
  end

  defp normalize_build_action(_), do: %{}

  defp action_needs_issues?(action) when is_map(action) do
    counts = action["issue_counts"]

    action["completion_status"] in ["FAILED", "ERRORED"] or
      ci_issue_count(counts, "errors") > 0 or
      ci_issue_count(counts, "warnings") > 0 or
      ci_issue_count(counts, "analyzerWarnings") > 0 or
      ci_issue_count(counts, "testFailures") > 0
  end

  defp action_needs_test_results?(action) when is_map(action) do
    action["action_type"] == "TEST" or ci_issue_count(action["issue_counts"], "testFailures") > 0
  end

  defp ci_issue_count(counts, key) when is_map(counts) do
    case Map.get(counts, key) do
      n when is_integer(n) and n > 0 -> n
      _ -> 0
    end
  end

  defp ci_issue_count(_, _), do: 0

  defp fetch_action_issues(credentials, action_id, opts) when is_binary(action_id) do
    case HTTP.asc_request(
           credentials,
           :get,
           "/ciBuildActions/#{action_id}/issues",
           [{"limit", "50"}],
           nil,
           opts
         ) do
      {:ok, resp} ->
        resp
        |> Map.get("data", [])
        |> List.wrap()
        |> Enum.map(fn item ->
          attrs = Map.get(item, "attributes") || %{}
          file_source = Map.get(attrs, "fileSource") || %{}

          %{
            "id" => Map.get(item, "id"),
            "issue_type" => Map.get(attrs, "issueType"),
            "category" => Map.get(attrs, "category"),
            "message" => Map.get(attrs, "message"),
            "file_path" => Map.get(file_source, "path"),
            "line_number" => Map.get(file_source, "lineNumber")
          }
        end)

      _ ->
        []
    end
  end

  defp fetch_action_issues(_, _, _), do: []

  defp fetch_action_test_results(credentials, action_id, opts) when is_binary(action_id) do
    case HTTP.asc_request(
           credentials,
           :get,
           "/ciBuildActions/#{action_id}/testResults",
           [{"limit", "50"}],
           nil,
           opts
         ) do
      {:ok, resp} ->
        resp
        |> Map.get("data", [])
        |> List.wrap()
        |> Enum.map(fn item ->
          attrs = Map.get(item, "attributes") || %{}
          file_source = Map.get(attrs, "fileSource") || %{}

          %{
            "id" => Map.get(item, "id"),
            "class_name" => Map.get(attrs, "className"),
            "name" => Map.get(attrs, "name"),
            "status" => Map.get(attrs, "status"),
            "message" => Map.get(attrs, "message"),
            "file_path" => Map.get(file_source, "path"),
            "line_number" => Map.get(file_source, "lineNumber"),
            "destination_results" => Map.get(attrs, "destinationTestResults") || []
          }
        end)
        |> Enum.sort_by(fn tr ->
          rank =
            case tr["status"] do
              "FAILURE" -> 0
              "MIXED" -> 1
              "EXPECTED_FAILURE" -> 2
              "SKIPPED" -> 3
              _ -> 4
            end

          {rank, tr["class_name"] || "", tr["name"] || ""}
        end)

      _ ->
        []
    end
  end

  defp fetch_action_test_results(_, _, _), do: []
end
