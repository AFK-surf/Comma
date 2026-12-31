defmodule CommaWeb.RecommendationOAuthSource do
  @moduledoc false

  alias CommaWeb.{RecommendationMemberRead, RecommendationSourceQuote}
  alias Salix.Control.OAuthBindings

  @managed_toolkits CommaWeb.RecommendationPreviewCatalog.managed_toolkits()
  @member_toolkits CommaWeb.RecommendationPreviewCatalog.member_toolkits()

  @doc """
  The Group's current access token for a managed OAuth source. The binding
  must be the provider's own alias in this Group; the resolver owns refresh.
  """
  def token(workspace, source) do
    with {:ok, token, _connection_id} <- group_token(workspace, source), do: {:ok, token}
  end

  defp group_token(workspace, source) do
    provider = source["appId"]
    tenant = workspace["salix_tenant_id"]
    group = workspace["default_group_id"]

    with true <- provider in @managed_toolkits,
         {:ok, binding} <- OAuthBindings.get(group, source["connectionId"]),
         true <- binding["provider"] == provider and binding["alias"] == provider,
         {:ok, %{"TOKEN" => token}} <-
           Salix.Bindings.MCPCredentials.resolve_internal(%{
             "tenant_id" => tenant,
             "group_id" => group,
             "oauth_binding_refs" => %{
               "TOKEN" => %{
                 "binding_id" => binding["binding_id"],
                 "provider" => provider,
                 "credential" => "access_token"
               }
             }
           }) do
      {:ok, token, binding["connection_id"]}
    else
      {:error, {:missing_oauth, reason}} when is_binary(reason) ->
        if CommaWeb.ProactiveSourceError.reconnect_credential_error?(reason),
          do: {:error, :reauthorization_required},
          else: {:error, :oauth_source_unavailable}

      _ ->
        {:error, :oauth_source_unavailable}
    end
  end

  # A preview is a requester-scoped read, not a group-source collection.
  # Resolve the owner's binding before and after the fixed GitHub requests so
  # a disconnect, rebind or changed owner cannot publish the fetched result.
  def preview_github_pull_request(workspace, user_id, source, owner, repo, number)
      when is_binary(user_id) and is_binary(owner) and is_binary(repo) and
             is_integer(number) and number > 0 do
    with true <- source["kind"] == "managed_oauth" and source["appId"] == "github",
         {:ok, identity} <-
           CommaWeb.RecommendationMemberIdentity.resolve(workspace, user_id, source),
         {:ok, token} <- member_token(workspace, identity, "github"),
         {:ok, %{"id" => id}} <-
           request("github_user", token, {:get, "https://api.github.com/user", []}),
         true <- Integer.to_string(id) == identity["provider_user_id"],
         {:ok, data} <-
           request("github_pull_request", token, {
             :get,
             "https://api.github.com/repos/#{owner}/#{repo}/pulls/#{number}",
             []
           }),
         {:ok, ^identity} <-
           CommaWeb.RecommendationMemberIdentity.resolve(workspace, user_id, source) do
      {:ok, data}
    else
      false -> {:error, :not_found}
      {:error, _} -> {:error, :not_found}
      _ -> {:error, :not_found}
    end
  end

  def preview_github_pull_request(_, _, _, _, _, _), do: {:error, :not_found}

  # A single authorization envelope for managed previews: resolve the Comma
  # member and pinned credential, read only a parsed fixed provider endpoint,
  # then re-resolve the binding before releasing any returned content.
  def preview_managed(workspace, user_id, source, target)
      when is_binary(user_id) and is_map(source) do
    provider = source["appId"]

    with true <-
           source["kind"] == "managed_oauth" and
             CommaWeb.RecommendationPreviewCatalog.managed?(provider),
         {:ok, identity} <-
           CommaWeb.RecommendationMemberIdentity.resolve(workspace, user_id, source),
         {:ok, token} <- member_token(workspace, identity, provider),
         {:ok, data} <- preview_request(provider, token, identity, target),
         {:ok, ^identity} <-
           CommaWeb.RecommendationMemberIdentity.resolve(workspace, user_id, source) do
      {:ok, data}
    else
      _ -> {:error, :not_found}
    end
  end

  def preview_managed(_, _, _, _), do: {:error, :not_found}

  @preview_linear_query """
  query CommaPreviewIssue($identifier: String!) {
    viewer { id }
    organization { id }
    issue(id: $identifier) {
      identifier title url priority priorityLabel updatedAt
      state { name type color }
      assignee { name displayName avatarUrl }
      team { key }
      project { name }
    }
  }
  """

  defp preview_request("linear", token, identity, {:linear_issue, identifier}) do
    with {:ok, data} <-
           request(
             "linear",
             token,
             {:post, "https://api.linear.app/graphql",
              [
                json: %{
                  "query" => @preview_linear_query,
                  "variables" => %{"identifier" => identifier}
                }
              ]}
           ),
         %{"id" => viewer} <- data["viewer"],
         %{"id" => organization} <- data["organization"],
         true <-
           viewer == identity["provider_user_id"] and
             organization == identity["provider_workspace_id"],
         %{"identifier" => ^identifier, "title" => title} = issue <- data["issue"],
         true <- is_binary(title) and String.trim(title) != "" do
      {:ok, issue}
    else
      _ -> {:error, :not_found}
    end
  end

  defp preview_request("notion", token, _identity, {:notion_page, uuid}) do
    # Notion's pages.retrieve enforces the integration's share/visibility ACL.
    # The token is tied to the exact member-bound connection, not a page URL.
    with true <- Regex.match?(~r/^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$/, uuid),
         {:ok, %{"object" => "page", "id" => ^uuid} = page} <-
           request(
             "notion_page",
             token,
             {:get, "https://api.notion.com/v1/pages/" <> uuid,
              [headers: [{"notion-version", "2022-06-28"}]]}
           ) do
      {:ok, page}
    else
      _ -> {:error, :not_found}
    end
  end

  defp preview_request(_, _, _, _), do: {:error, :not_found}

  @member_linear_query """
  query CommaMemberIssues($openSince: DateTimeOrDuration!) {
    organization { id }
    viewer {
      id
      assignedIssues(first: 40, orderBy: updatedAt,
        filter: {
          completedAt: { null: true },
          canceledAt: { null: true },
          updatedAt: { gte: $openSince }
        }) {
        nodes {
          id identifier title url priority dueDate updatedAt description
          state { name type }
          assignee { id }
        }
      }
    }
    notifications(first: 50) {
      nodes {
        type createdAt archivedAt
        ... on IssueNotification {
          issue { id identifier title url description state { name type } }
          comment { id body url user { name } }
        }
      }
    }
  }
  """

  # The member's Linear inbox. An archived notification is done.
  @linear_mentions ~w(issueMention issueCommentMention)
  @recent_seconds 7 * 86_400

  @member_github_authored_query """
  query CommaMemberPullRequests($query: String!) {
    search(query: $query, type: ISSUE, first: 20) {
      nodes {
        ... on PullRequest {
          databaseId number title url state isDraft updatedAt reviewDecision
          commits(last: 1) { nodes { commit { statusCheckRollup { state } } } }
        }
      }
    }
  }
  """

  # Bounded self-scoped reads, not a global first page filtered afterward.
  # The runtime will pass the returned subject through publication fencing.
  def read_member(workspace, user_id, source, deadline \\ RecommendationMemberRead.deadline())

  def read_member(workspace, user_id, %{"appId" => provider} = source, deadline)
      when provider in @member_toolkits do
    with {:ok, disabled_caps} <- check_lark_routine_policy(workspace, provider, ["routine"]),
         {:ok, identity} <-
           CommaWeb.RecommendationMemberIdentity.resolve(workspace, user_id, source),
         {:ok, token} <- member_token(workspace, identity, provider),
         # Each request ends by the source deadline, so a slow one cannot
         # consume the read that the others completed.
         http = fn kind, spec ->
           RecommendationMemberRead.request(deadline, fn ->
             request_with_refresh(kind, workspace, identity, provider, token, spec)
           end)
         end,
         {:ok, selected} <-
           member_request(
             provider,
             http,
             identity,
             source
             |> Map.put("salix_tenant_id", workspace["salix_tenant_id"])
             |> Map.put("salix_token_fingerprint", slack_token_fingerprint(token))
             |> Map.put("disabled_personal_im_capabilities", disabled_caps)
           ),
         {:ok, ^identity} <-
           CommaWeb.RecommendationMemberIdentity.resolve(workspace, user_id, source) do
      {:ok, selected, identity}
    else
      {:error, _} = error -> error
      _ -> {:error, :member_source_changed}
    end
  end

  def read_member(_workspace, _user_id, _source, _deadline),
    do: {:error, :member_source_unsupported}

  @doc """
  One GET of a GitHub or Slack API URL with the member's managed grant of
  `source`, bounded like a member read. The proactive check and Routine card
  authoring read the current state of a matter's links this way
  (`CommaWeb.ProactiveEvidence`).

  Option `:expected_subject` verifies that the live resolved identity still
  matches the subject recorded for the current run before consulting either
  `SlackLocalMirror` or the pinned OAuth token. `allow_mirror: false` skips
  the tenant-wide Slack mirror, so the member's own token reads the provider
  live (a desktop T/R read checks the member's private channel access and
  `has_more`). `kind: "github_comments"` reads a GitHub list of comments.
  """
  def member_get(
        workspace,
        user_id,
        %{"appId" => provider} = source,
        url,
        deadline \\ RecommendationMemberRead.deadline(),
        opts \\ []
      )
      when provider in ~w(github slack) do
    expected_subject = Keyword.fetch(opts, :expected_subject)

    with {:ok, identity} <-
           CommaWeb.RecommendationMemberIdentity.resolve(workspace, user_id, source),
         :ok <- verify_expected_subject(identity, expected_subject) do
      case (provider == "slack" and Keyword.get(opts, :allow_mirror, true)) &&
             CommaWeb.SlackLocalMirror.fetch_url(
               workspace["salix_tenant_id"],
               identity["provider_workspace_id"],
               url
             ) do
        {:ok, body} ->
          {:ok, body}

        _ ->
          with {:ok, token} <- member_token(workspace, identity, provider) do
            kind =
              case {provider, Keyword.get(opts, :kind)} do
                {"github", "github_comments"} -> "github_comments"
                {"github", _} -> "github_object"
                _ -> provider
              end

            fetch = fn -> request(kind, token, {:get, url, []}) end

            RecommendationMemberRead.call(deadline, fetch, Keyword.get(opts, :retry, true))
          end
      end
    end
  end

  @doc "Checks the member and reads one IM object with the same token and deadline."
  def member_lark_get(
        workspace,
        user_id,
        %{"appId" => provider} = source,
        expected,
        path,
        params,
        opts \\ []
      )
      when provider in ~w(feishu lark) do
    deadline = Keyword.get(opts, :deadline) || RecommendationMemberRead.deadline()
    retry? = Keyword.get(opts, :retry, true)
    resolve = fn -> CommaWeb.RecommendationMemberIdentity.resolve(workspace, user_id, source) end

    required_caps = lark_get_required_capabilities(path)

    with {:ok, _disabled} <- check_lark_routine_policy(workspace, provider, required_caps),
         {:ok, identity} <- resolve.(),
         :ok <- verify_expected_subject(identity, {:ok, expected}),
         {:ok, token} <- member_token(workspace, identity, provider) do
      get = fn req_path, req_params ->
        RecommendationMemberRead.call(
          deadline,
          fn ->
            request_with_refresh(
              provider,
              workspace,
              identity,
              provider,
              token,
              {:get, lark_url(provider, req_path), [params: req_params]}
            )
          end,
          retry?
        )
      end

      me = identity["provider_user_id"]
      tenant = identity["provider_workspace_id"]

      with {:ok, %{"open_id" => ^me} = info} <- get.("/authen/v1/user_info", []),
           true <- Map.get(info, "tenant_key", tenant) == tenant,
           {:ok, data} <- get.(path, params),
           {:ok, ^identity} <- resolve.() do
        {:ok, data}
      else
        {:error, _} = error -> error
        _ -> {:error, :member_source_identity_mismatch}
      end
    end
  end

  def member_graphql(
        workspace,
        user_id,
        %{"appId" => "linear"} = source,
        query,
        variables,
        deadline \\ RecommendationMemberRead.deadline(),
        opts \\ []
      )
      when is_binary(query) and is_map(variables) do
    expected_subject = Keyword.fetch(opts, :expected_subject)

    with {:ok, identity} <-
           CommaWeb.RecommendationMemberIdentity.resolve(workspace, user_id, source),
         :ok <- verify_expected_subject(identity, expected_subject),
         {:ok, token} <- member_token(workspace, identity, "linear") do
      RecommendationMemberRead.call(
        deadline,
        fn ->
          request(
            "linear",
            token,
            {:post, "https://api.linear.app/graphql",
             [json: %{"query" => query, "variables" => variables}]}
          )
        end,
        Keyword.get(opts, :retry, true)
      )
    end
  end

  defp verify_expected_subject(_identity, :error), do: :ok

  defp verify_expected_subject(identity, {:ok, expected})
       when is_map(expected) and identity == expected,
       do: :ok

  defp verify_expected_subject(_identity, {:ok, _expected}),
    do: {:error, :member_source_identity_mismatch}

  @github_segment_re ~r/^[A-Za-z0-9_.-]{1,100}$/
  @github_ref_re ~r/^[A-Za-z0-9_.\/-]{1,80}$/
  @github_max_file_bytes 65_536

  @doc """
  Reads recent workflow runs across ALL statuses (not only failures) for
  `owner/repo` (optionally scoped to a specific `workflow` filename or ID)
  using the owner's managed GitHub grant.
  """
  def github_workflow_runs(
        workspace,
        user_id,
        source,
        owner,
        repo,
        workflow \\ nil,
        deadline \\ RecommendationMemberRead.deadline()
      )

  def github_workflow_runs(
        workspace,
        user_id,
        %{"appId" => "github"} = source,
        owner,
        repo,
        workflow,
        deadline
      )
      when is_binary(owner) and is_binary(repo) do
    with true <- valid_github_repo?(owner, repo),
         {:ok, url} <- workflow_runs_url(owner, repo, workflow),
         {:ok, body} <-
           member_github_request(
             workspace,
             user_id,
             source,
             "github_runs",
             {:get, url, [params: [per_page: 8]]},
             deadline
           ) do
      {:ok, body}
    end
  end

  def github_workflow_runs(_, _, _, _, _, _, _), do: {:error, :invalid_github_query}

  @doc """
  Reads bounded job and step summaries for one GitHub Actions `run_id` using
  the owner's managed GitHub grant.
  """
  def github_run_jobs(
        workspace,
        user_id,
        source,
        owner,
        repo,
        run_id,
        deadline \\ RecommendationMemberRead.deadline()
      )

  def github_run_jobs(
        workspace,
        user_id,
        %{"appId" => "github"} = source,
        owner,
        repo,
        run_id,
        deadline
      )
      when is_binary(owner) and is_binary(repo) and (is_integer(run_id) or is_binary(run_id)) do
    run_str = to_string(run_id)

    with true <- valid_github_repo?(owner, repo),
         true <- Regex.match?(~r/^\d{1,20}$/, run_str),
         url = "https://api.github.com/repos/#{owner}/#{repo}/actions/runs/#{run_str}/jobs",
         {:ok, body} <-
           member_github_request(
             workspace,
             user_id,
             source,
             "github_jobs",
             {:get, url, [params: [per_page: 10]]},
             deadline
           ) do
      {:ok, body}
    else
      false -> {:error, :invalid_github_query}
      error -> error
    end
  end

  def github_run_jobs(_, _, _, _, _, _, _), do: {:error, :invalid_github_query}

  @doc """
  Reads a size-capped (`<= 64 KB`) UTF-8 repository file (such as a workflow
  YAML or release script) at an optional commit SHA or ref using the owner's
  managed GitHub grant.
  """
  def github_file(
        workspace,
        user_id,
        source,
        owner,
        repo,
        path,
        ref \\ nil,
        deadline \\ RecommendationMemberRead.deadline()
      )

  def github_file(
        workspace,
        user_id,
        %{"appId" => "github"} = source,
        owner,
        repo,
        path,
        ref,
        deadline
      )
      when is_binary(owner) and is_binary(repo) and is_binary(path) do
    with true <- valid_github_repo?(owner, repo),
         {:ok, clean_path} <- sanitize_github_path(path),
         {:ok, params} <- github_ref_params(ref),
         encoded_path =
           clean_path
           |> String.split("/")
           |> Enum.map_join("/", &URI.encode_www_form/1),
         url = "https://api.github.com/repos/#{owner}/#{repo}/contents/#{encoded_path}",
         {:ok, body} <-
           member_github_request(
             workspace,
             user_id,
             source,
             "github_contents",
             {:get, url, [params: params]},
             deadline
           ),
         {:ok, decoded} <- decode_github_file(body) do
      {:ok, decoded}
    else
      false -> {:error, :invalid_github_query}
      error -> error
    end
  end

  def github_file(_, _, _, _, _, _, _, _), do: {:error, :invalid_github_query}

  defp member_github_request(workspace, user_id, source, kind, req_spec, deadline) do
    with {:ok, identity} <-
           CommaWeb.RecommendationMemberIdentity.resolve(workspace, user_id, source),
         {:ok, token} <- member_token(workspace, identity, "github"),
         {:ok, data} <-
           RecommendationMemberRead.request(deadline, fn ->
             request(kind, token, req_spec)
           end),
         {:ok, ^identity} <-
           CommaWeb.RecommendationMemberIdentity.resolve(workspace, user_id, source) do
      {:ok, data}
    else
      {:error, _} = error -> error
      _ -> {:error, :member_source_changed}
    end
  end

  defp valid_github_repo?(owner, repo) do
    Regex.match?(@github_segment_re, owner) and Regex.match?(@github_segment_re, repo) and
      owner not in [".", ".."] and repo not in [".", ".."]
  end

  defp workflow_runs_url(owner, repo, nil),
    do: {:ok, "https://api.github.com/repos/#{owner}/#{repo}/actions/runs"}

  defp workflow_runs_url(owner, repo, workflow) when is_binary(workflow) do
    trimmed = String.trim(workflow)

    cond do
      trimmed == "" ->
        {:ok, "https://api.github.com/repos/#{owner}/#{repo}/actions/runs"}

      Regex.match?(~r/^[A-Za-z0-9_.-]{1,120}$/, trimmed) and trimmed not in [".", ".."] ->
        {:ok,
         "https://api.github.com/repos/#{owner}/#{repo}/actions/workflows/#{URI.encode_www_form(trimmed)}/runs"}

      true ->
        {:error, :invalid_github_query}
    end
  end

  defp workflow_runs_url(_owner, _repo, _other), do: {:error, :invalid_github_query}

  defp sanitize_github_path(path) do
    trimmed = path |> String.trim() |> String.trim_leading("/")
    segments = String.split(trimmed, "/")

    cond do
      trimmed == "" or byte_size(trimmed) > 240 ->
        {:error, :invalid_github_query}

      Enum.any?(segments, &(&1 in ["", ".", ".."])) ->
        {:error, :invalid_github_query}

      Regex.match?(~r/(?:^|\/)\.env(?:\.|$)|\.(?:pem|key|p12|jks|keystore|pfx)$/i, trimmed) ->
        {:error, :invalid_github_query}

      true ->
        {:ok, trimmed}
    end
  end

  defp github_ref_params(nil), do: {:ok, []}
  defp github_ref_params(""), do: {:ok, []}

  defp github_ref_params(ref) when is_binary(ref) do
    trimmed = String.trim(ref)

    if Regex.match?(@github_ref_re, trimmed) and not String.contains?(trimmed, ".."),
      do: {:ok, [ref: trimmed]},
      else: {:error, :invalid_github_query}
  end

  defp github_ref_params(_other), do: {:error, :invalid_github_query}

  defp decode_github_file(%{"type" => "file", "size" => size})
       when is_integer(size) and size > @github_max_file_bytes do
    {:error, :file_too_large}
  end

  defp decode_github_file(
         %{"type" => "file", "encoding" => "base64", "content" => encoded} = body
       )
       when is_binary(encoded) do
    cleaned = String.replace(encoded, ~r/\s+/, "")

    with true <- byte_size(cleaned) <= div(@github_max_file_bytes * 4, 3) + 8,
         {:ok, raw} <- Base.decode64(cleaned),
         true <- byte_size(raw) <= @github_max_file_bytes and String.valid?(raw) do
      {:ok,
       %{
         "path" => body["path"],
         "sha" => body["sha"],
         "size" => byte_size(raw),
         "html_url" => body["html_url"],
         "text" => raw
       }}
    else
      _ -> {:error, :invalid_provider_response}
    end
  end

  defp decode_github_file(_body), do: {:error, :invalid_provider_response}

  @doc """
  The member's own Slack messages through the source's managed grant, as
  `CommaWeb.RecommendationSlackMemberSource.own_messages/3` reads them.
  """
  def own_slack_messages(
        workspace,
        user_id,
        %{"appId" => "slack"} = source,
        deadline \\ RecommendationMemberRead.deadline(),
        opts \\ []
      ) do
    with {:ok, identity} <-
           CommaWeb.RecommendationMemberIdentity.resolve(workspace, user_id, source),
         {:ok, token} <- member_token(workspace, identity, "slack") do
      CommaWeb.RecommendationSlackMemberSource.own_messages(
        fn "GET", url, options ->
          RecommendationMemberRead.request(deadline, fn ->
            request("slack", token, {:get, url, options})
          end)
        end,
        SystemsClock.utc_now(),
        Map.take(identity, ~w(provider_user_id provider_workspace_id)),
        opts
        |> Keyword.put(:tenant_id, workspace["salix_tenant_id"])
        |> Keyword.put(:token_fingerprint, slack_token_fingerprint(token))
      )
    end
  end

  @slack_search_max_bytes 500_000
  @slack_search_count 6
  @slack_search_max_query_chars 140

  @doc """
  Runs one bounded read-only Slack `search.messages` query using the owner's
  managed Slack grant (`search:read`), scoped to the member's own Slack
  visibility, with cached `auth.test` verification and pre/post identity
  fencing.
  """
  def slack_search(
        workspace,
        user_id,
        source,
        query,
        deadline \\ RecommendationMemberRead.deadline(),
        opts \\ []
      )

  def slack_search(
        workspace,
        user_id,
        %{"kind" => "managed_oauth", "appId" => "slack"} = source,
        query,
        deadline,
        opts
      )
      when is_binary(user_id) and is_binary(query) and is_list(opts) do
    expected_subject = Keyword.fetch(opts, :expected_subject)

    clean_query =
      query
      |> String.replace(~r/[\x00-\x1F\x7F]+/u, " ")
      |> String.replace(~r/\s+/u, " ")
      |> String.trim()

    if clean_query == "" or String.length(clean_query) > @slack_search_max_query_chars do
      {:error, :invalid_slack_query}
    else
      with {:ok, identity} <-
             CommaWeb.RecommendationMemberIdentity.resolve(workspace, user_id, source),
           :ok <- verify_expected_subject(identity, expected_subject),
           {:ok, token} <- member_token(workspace, identity, "slack"),
           {:ok, auth} <-
             CommaWeb.SlackLocalMirror.auth_test(
               workspace["salix_tenant_id"],
               identity,
               slack_token_fingerprint(token),
               fn ->
                 RecommendationMemberRead.call(
                   deadline,
                   fn ->
                     request("slack", token, {:get, CommaWeb.SlackWebAPI.url("auth.test"), []})
                   end,
                   false
                 )
               end
             ),
           :ok <- verify_slack_search_auth(auth, identity),
           url =
             CommaWeb.SlackWebAPI.url("search.messages", %{
               "query" => clean_query,
               "count" => @slack_search_count,
               "page" => 1,
               "sort" => "timestamp",
               "sort_dir" => "desc",
               "highlight" => false
             }),
           {:ok, body} <-
             RecommendationMemberRead.call(
               deadline,
               fn ->
                 request("slack", token, {:get, url, max_bytes: @slack_search_max_bytes})
               end,
               false
             ),
           {:ok, matches} <- extract_slack_search_matches(body),
           {:ok, ^identity} <-
             CommaWeb.RecommendationMemberIdentity.resolve(workspace, user_id, source),
           :ok <- verify_expected_subject(identity, expected_subject) do
        {:ok, matches, identity["provider_workspace_id"]}
      else
        {:error, _} = error -> error
        _ -> {:error, :member_source_changed}
      end
    end
  end

  def slack_search(_, _, _, _, _, _), do: {:error, :invalid_slack_query}

  defp verify_slack_search_auth(
         %{"ok" => true, "user_id" => user_id, "team_id" => team_id} = auth,
         %{"provider_user_id" => user_id, "provider_workspace_id" => team_id}
       ) do
    if is_nil(auth["bot_id"]), do: :ok, else: {:error, :member_source_identity_mismatch}
  end

  defp verify_slack_search_auth(_auth, _identity), do: {:error, :member_source_identity_mismatch}

  defp extract_slack_search_matches(%{"messages" => %{"matches" => matches}})
       when is_list(matches),
       do: {:ok, matches}

  defp extract_slack_search_matches(_body), do: {:error, :invalid_provider_response}

  @doc """
  The member's own Feishu or Lark messages of the last 30 days through the
  source's managed grant, as `CommaWeb.RecommendationLarkMemberSource.own_messages/4`
  reads them.
  """
  def own_lark_messages(
        workspace,
        user_id,
        source,
        deadline \\ RecommendationMemberRead.deadline()
      )

  def own_lark_messages(
        workspace,
        user_id,
        %{"appId" => provider} = source,
        deadline
      )
      when provider in ~w(feishu lark) do
    with {:ok, _disabled} <-
           check_lark_routine_policy(workspace, provider, ["routine", "im_read"]),
         {:ok, identity} <-
           CommaWeb.RecommendationMemberIdentity.resolve(workspace, user_id, source),
         {:ok, token} <- member_token(workspace, identity, provider),
         {:ok, own, subject} <-
           CommaWeb.RecommendationLarkMemberSource.own_messages(
             provider,
             fn method, path, options ->
               RecommendationMemberRead.request(deadline, fn ->
                 request_with_refresh(
                   provider,
                   workspace,
                   identity,
                   provider,
                   token,
                   {method, lark_url(provider, path), options}
                 )
               end)
             end,
             SystemsClock.utc_now(),
             identity
           ),
         {:ok, ^identity} <-
           CommaWeb.RecommendationMemberIdentity.resolve(workspace, user_id, source) do
      {:ok, own, subject}
    else
      {:error, _} = error -> error
      _ -> {:error, :member_source_changed}
    end
  end

  def own_lark_messages(_workspace, _user_id, _source, _deadline),
    do: {:error, :member_source_unsupported}

  @doc """
  The new messages of tracked Slack threads through the source's managed
  grant, as `CommaWeb.RecommendationSlackMemberSource.thread_news/2` reads
  them.
  """
  def slack_thread_news(
        workspace,
        user_id,
        %{"appId" => "slack"} = source,
        threads,
        deadline \\ RecommendationMemberRead.deadline()
      ) do
    with {:ok, identity} <-
           CommaWeb.RecommendationMemberIdentity.resolve(workspace, user_id, source),
         {:ok, token} <- member_token(workspace, identity, "slack") do
      CommaWeb.RecommendationSlackMemberSource.thread_news(
        fn "GET", url, options ->
          RecommendationMemberRead.request(deadline, fn ->
            request("slack", token, {:get, url, options})
          end)
        end,
        threads,
        tenant_id: workspace["salix_tenant_id"],
        workspace_id: identity["provider_workspace_id"],
        user_id: identity["provider_user_id"],
        token_fingerprint: slack_token_fingerprint(token)
      )
    end
  end

  defp slack_token_fingerprint({raw_token, _connection_id}),
    do: slack_token_fingerprint(raw_token)

  defp slack_token_fingerprint(raw_token) when is_binary(raw_token) and raw_token != "",
    do: :crypto.hash(:sha256, raw_token) |> Base.encode16(case: :lower)

  defp slack_token_fingerprint(_other), do: nil

  defp check_lark_routine_policy(
         %{"kind" => "team", "org_id" => org_id},
         provider,
         required_caps
       )
       when provider in ~w(feishu lark) and is_binary(org_id) and org_id != "" do
    case Comma.PersonalIM.fetch_org_policy("team", org_id) do
      {:ok, %{disabled_personal_im_capabilities: disabled}} ->
        if Enum.any?(required_caps, &(&1 in disabled)),
          do: {:error, :capability_disabled_by_org_policy},
          else: {:ok, disabled}

      {:error, :org_policy_unavailable} ->
        {:error, :org_policy_unavailable}
    end
  end

  defp check_lark_routine_policy(_workspace, _provider, _required_caps), do: {:ok, []}

  defp lark_get_required_capabilities(path) when is_binary(path) do
    normalized_path =
      if String.starts_with?(path, "/open-apis/"),
        do: path,
        else: "/open-apis/" <> String.trim_leading(path, "/")

    case SalixStore.OAuth.LarkSuite.OrgPolicy.path_capability("GET", normalized_path) do
      cap when is_binary(cap) -> Enum.uniq(["routine", cap])
      _ -> ["routine"]
    end
  end

  defp lark_get_required_capabilities(_path), do: ["routine"]

  defp member_token(workspace, identity, provider) do
    owner =
      case workspace["owner_user_id"] do
        id when is_binary(id) and id != "" -> SalixAgent.Principal.encode!({:comma_user, id})
        _ -> nil
      end

    case Salix.Bindings.MCPCredentials.resolve_internal(%{
           "tenant_id" => workspace["salix_tenant_id"],
           "group_id" => workspace["default_group_id"],
           "owner" => owner,
           "oauth_binding_refs" => %{
             "TOKEN" => %{
               "binding_id" => identity["binding_id"],
               "expected_connection_id" => identity["connection_id"],
               "provider" => provider,
               "credential" => "access_token"
             }
           }
         }) do
      # The pinned connection goes with the token, so a refusal marks it.
      {:ok, %{"TOKEN" => token}} ->
        {:ok, {token, identity["connection_id"]}}

      {:error, {:missing_oauth, reason}} = error when is_binary(reason) ->
        if CommaWeb.ProactiveSourceError.reconnect_credential_error?(reason),
          do: {:error, :reauthorization_required},
          else: error

      {:error, _} = error ->
        error

      _ ->
        {:error, :member_source_changed}
    end
  end

  # Assigned issues stay open until someone closes them, so only those touched
  # within `open_work_since/0` count; mentions keep their 7-day window.
  defp member_request("linear", http, identity, _source) do
    open_since = DateTime.to_iso8601(open_work_since())

    with {:ok, data} <-
           http.(
             "linear",
             {:post, "https://api.linear.app/graphql",
              [
                json: %{
                  "query" => @member_linear_query,
                  "variables" => %{"openSince" => open_since}
                }
              ]}
           ),
         do: member_linear_data(data, identity)
  end

  # Assigned issues, requested reviews, mentions, the member's own pull
  # requests and their notification inbox are independent reads. One that
  # fails or that GitHub reports as incomplete leaves the others readable.
  # Assigned work, requested reviews and own pull requests stay open for as long
  # as nobody closes them, so only those touched within `open_work_since/0`
  # count: a request left untouched for months would otherwise return in every
  # Routine.
  defp member_request("github", http, identity, source) do
    with {:ok, %{"id" => id, "login" => login}} when is_integer(id) and is_binary(login) <-
           http.("github_user", {:get, "https://api.github.com/user", []}),
         true <-
           Integer.to_string(id) == identity["provider_user_id"] and
             Regex.match?(~r/^[A-Za-z0-9][A-Za-z0-9-]{0,38}$/, login) do
      search = fn query ->
        {"github_search",
         {:get, "https://api.github.com/search/issues",
          [params: [q: query, per_page: 20, page: 1, sort: "updated", order: "desc"]]}}
      end

      open_since = Date.to_iso8601(DateTime.to_date(open_work_since()))

      [issues, reviews, mentions, authored, notifications] =
        RecommendationMemberRead.map(
          [
            {"github_issues",
             {:get, "https://api.github.com/issues",
              [
                params: [
                  filter: "assigned",
                  state: "open",
                  sort: "updated",
                  direction: "desc",
                  since: DateTime.to_iso8601(open_work_since()),
                  per_page: 40,
                  page: 1
                ]
              ]}},
            search.("is:pr is:open review-requested:#{login} updated:>=#{open_since}"),
            search.("mentions:#{login} is:open updated:>=#{Date.to_iso8601(recent_date())}"),
            {"github_graphql",
             {:post, "https://api.github.com/graphql",
              [
                json: %{
                  "query" => @member_github_authored_query,
                  "variables" => %{
                    "query" => "is:pr is:open author:#{login} updated:>=#{open_since}"
                  }
                }
              ]}},
            {"github_notifications",
             {:get, "https://api.github.com/notifications",
              [
                params: [
                  all: true,
                  since: recent_date() |> DateTime.new!(~T[00:00:00]) |> DateTime.to_iso8601(),
                  per_page: 50,
                  page: 1
                ]
              ]}}
          ],
          fn {kind, spec} -> http.(kind, spec) end,
          5
        )

      reads = [issues, reviews, mentions, authored, notifications]

      failures =
        for({:error, reason} <- reads, do: reason) ++
          for {:ok, %{"incomplete_results" => true}} <- [reviews, mentions],
              do: :github_search_incomplete

      if Enum.all?(reads, &match?({:error, _}, &1)) do
        issues
      else
        {mention_items, mention_failures} =
          github_mentions(github_list(mentions, "items"), login, http)

        {notification_items, notification_failures} =
          github_notifications(github_list(notifications, "notifications"), login, http)

        warnings = failures ++ mention_failures ++ notification_failures

        # Skip watched-repo PR backfill when a direct read is degraded or
        # incomplete so a suppressed direct item (such as `notified_you`) is
        # not replaced by `open_in_your_repo` and flipped in the item pool.
        {failed_runs, repo_prs} =
          if direct_github_reads_degraded?(warnings) do
            {github_failed_runs(source, login, http), []}
          else
            RecommendationMemberRead.both(
              fn -> github_failed_runs(source, login, http) end,
              fn -> github_repo_pull_requests(source, id, http) end
            )
          end

        data =
          id
          |> github_items(
            github_list(issues, "issues"),
            github_list(reviews, "items"),
            mention_items,
            github_authored(authored),
            notification_items
          )
          |> Map.update!("issues", fn items ->
            (items ++ failed_runs ++ repo_prs)
            |> Enum.uniq_by(&String.downcase(&1["html_url"] || ""))
          end)

        {:ok, RecommendationMemberRead.warn(data, warnings)}
      end
    else
      false -> {:error, :member_source_identity_mismatch}
      {:error, _} = error -> error
      _ -> {:error, :invalid_provider_response}
    end
  end

  defp member_request("notion", http, identity, _source) do
    CommaWeb.RecommendationNotionMemberSource.read(identity, fn kind, method, url, options ->
      http.(kind, {method, url, options})
    end)
  end

  defp member_request(provider, http, identity, source) when provider in ~w(feishu lark) do
    CommaWeb.RecommendationLarkMemberSource.read(
      provider,
      fn method, path, options ->
        http.(provider, {method, lark_url(provider, path), options})
      end,
      SystemsClock.utc_now(),
      identity,
      disabled_capabilities: source["disabled_personal_im_capabilities"] || []
    )
  end

  defp member_request("slack", http, identity, source) do
    case CommaWeb.RecommendationSlackMemberSource.read(
           fn "GET", url, options -> http.("slack", {:get, url, options}) end,
           SystemsClock.utc_now(),
           Map.take(identity, ~w(provider_user_id provider_workspace_id)),
           targets: source["memberTargets"] || %{},
           tenant_id: source["salix_tenant_id"],
           token_fingerprint: source["salix_token_fingerprint"]
         ) do
      {:ok, data, _subject} -> {:ok, data}
      {:error, _} = error -> error
    end
  end

  defp github_list({:ok, body}, key) when is_map(body) do
    case body[key] do
      list when is_list(list) -> list
      _ -> []
    end
  end

  defp github_list(_response, _key), do: []

  @doc false
  def github_items(id, issues, reviews, mention_items, authored, notified) do
    assigned =
      issues
      |> Enum.filter(fn issue ->
        is_map(issue) and issue["state"] == "open" and
          is_integer(issue["id"]) and is_binary(issue["html_url"]) and
          is_list(issue["assignees"]) and
          Enum.any?(issue["assignees"], &(is_map(&1) and &1["id"] == id))
      end)
      |> Enum.uniq_by(& &1["id"])
      |> Enum.take(40)
      |> Enum.map(fn item ->
        item
        |> CommaWeb.RecommendationSourceContext.attach(~w(state body))
        |> Map.take(~w(id number title html_url state updated_at draft pull_request context))
        |> Map.put("memberRelation", "assigned_to_you")
        |> RecommendationSourceQuote.put(title: item["title"], body: {:markdown, item["body"]})
      end)

    review_items =
      reviews
      |> Enum.filter(fn item ->
        is_map(item) and item["state"] == "open" and is_map(item["pull_request"]) and
          is_integer(item["id"]) and is_binary(item["html_url"])
      end)
      |> Enum.take(20)
      |> Enum.map(fn item ->
        item
        |> CommaWeb.RecommendationSourceContext.attach(~w(state body))
        |> Map.take(~w(id number title html_url state updated_at draft pull_request context))
        |> Map.put("memberRelation", "review_requested_from_you")
        |> RecommendationSourceQuote.put(title: item["title"], body: {:markdown, item["body"]})
      end)

    # A direct request leads. A pull request or issue reached through several
    # reads keeps its first, most specific relationship, while merging draft=true
    # if any read reports the same PR as a draft.
    all_items = review_items ++ mention_items ++ authored ++ assigned ++ notified

    draft_ids =
      for item <- all_items,
          item["draft"] == true,
          not is_nil(item["id"]),
          into: MapSet.new(),
          do: item["id"]

    draft_urls =
      for item <- all_items,
          item["draft"] == true,
          is_binary(item["html_url"]),
          into: MapSet.new(),
          do: github_base_url(item["html_url"])

    merged_issues =
      all_items
      |> Enum.uniq_by(& &1["id"])
      |> Enum.uniq_by(& &1["html_url"])
      |> Enum.map(fn item ->
        if item["draft"] == true or
             MapSet.member?(draft_ids, item["id"]) or
             (is_binary(item["html_url"]) and
                MapSet.member?(draft_urls, github_base_url(item["html_url"]))) do
          Map.put(item, "draft", true)
        else
          item
        end
      end)

    %{
      "issues" => merged_issues,
      "memberRelation" => "assigned_review_requested_mentioned_authored_or_notified"
    }
  end

  defp github_base_url(url) when is_binary(url) do
    url |> String.split("#", parts: 2) |> hd()
  end

  # The last day's failed Actions runs of the repositories where the owner's
  # work is reported (`CommaWeb.MemberPortrait.targets/1`), at most three a
  # repository after filtering out merge-queue branches and unrelated feature
  # branches triggered by others. A repository the grant cannot read adds
  # nothing.
  defp github_failed_runs(%{"memberTargets" => %{"repos" => [_ | _] = repos}}, owner_login, http) do
    since = SystemsClock.utc_now() |> DateTime.add(-86_400, :second) |> DateTime.to_date()

    repos
    |> RecommendationMemberRead.map(
      fn repo ->
        {repo,
         http.(
           "github_runs",
           {:get, "https://api.github.com/repos/#{repo}/actions/runs",
            [params: [status: "failure", per_page: 10, created: ">=#{since}"]]}
         )}
      end,
      3
    )
    |> Enum.flat_map(fn
      {repo, {:ok, %{"workflow_runs" => runs}}} when is_list(runs) ->
        classified =
          Enum.flat_map(runs, fn
            %{"id" => id, "html_url" => url} = run when is_integer(id) and is_binary(url) ->
              [{classify_failed_run(run, owner_login), run}]

            _ ->
              []
          end)

        repo_default =
          if needs_repo_default_branch?(classified),
            do: fetch_github_default_branch(repo, http),
            else: :not_needed

        classified
        |> Stream.filter(fn
          {:keep, _run} ->
            true

          {:drop, _run} ->
            false

          {:needs_default_branch, run} ->
            case repo_default do
              {:ok, default_branch} -> branch_matches_default?(run["head_branch"], default_branch)
              :unknown -> true
              :not_needed -> false
            end
        end)
        |> Enum.take(3)
        |> Enum.map(fn {_, %{"id" => id, "html_url" => url} = run} ->
          %{
            "id" => id,
            "title" =>
              "#{run["name"]} failed on #{run["head_branch"]} (attempt #{run["run_attempt"]})",
            "html_url" => url,
            "state" => run["conclusion"],
            "updated_at" => run["updated_at"],
            "memberRelation" => "failed_in_your_repo"
          }
        end)

      _ ->
        []
    end)
  end

  defp github_failed_runs(_source, _owner_login, _http), do: []

  defp classify_failed_run(run, owner_login) do
    branch = run["head_branch"]
    payload_default = get_in(run, ["repository", "default_branch"])

    cond do
      merge_queue_branch?(branch) ->
        :drop

      common_primary_or_release_branch?(branch) ->
        :keep

      owner_triggered_run?(run, owner_login) ->
        :keep

      is_binary(payload_default) and String.trim(payload_default) != "" ->
        if branch_matches_default?(branch, payload_default), do: :keep, else: :drop

      is_binary(branch) and String.trim(branch) != "" ->
        :needs_default_branch

      true ->
        :drop
    end
  end

  defp needs_repo_default_branch?(classified) do
    classified
    |> Enum.reduce_while(0, fn
      {:keep, _}, kept when kept + 1 >= 3 -> {:halt, false}
      {:keep, _}, kept -> {:cont, kept + 1}
      {:needs_default_branch, _}, _kept -> {:halt, true}
      {:drop, _}, kept -> {:cont, kept}
    end)
    |> Kernel.==(true)
  end

  defp fetch_github_default_branch(repo, http) do
    case http.("github_repo", {:get, "https://api.github.com/repos/#{repo}", []}) do
      {:ok, %{"default_branch" => branch}} when is_binary(branch) ->
        case String.trim(branch) do
          "" -> :unknown
          trimmed -> {:ok, trimmed}
        end

      _ ->
        :unknown
    end
  end

  defp merge_queue_branch?(branch) when is_binary(branch) do
    lower = String.downcase(String.trim(branch))
    String.starts_with?(lower, "garden-mq/") or String.starts_with?(lower, "gh-readonly-queue/")
  end

  defp merge_queue_branch?(_), do: false

  @common_primary_branches ~w(main master prod production staging)
  @common_release_prefixes ~w(release/ releases/ prod/ prod- production/ production- staging/ staging-)

  defp common_primary_or_release_branch?(branch) when is_binary(branch) do
    lower = String.downcase(String.trim(branch))

    lower in @common_primary_branches or
      Enum.any?(@common_release_prefixes, &String.starts_with?(lower, &1))
  end

  defp common_primary_or_release_branch?(_), do: false

  defp branch_matches_default?(branch, default_branch)
       when is_binary(branch) and is_binary(default_branch) do
    trimmed_default = String.trim(default_branch)

    trimmed_default != "" and
      String.downcase(String.trim(branch)) == String.downcase(trimmed_default)
  end

  defp branch_matches_default?(_, _), do: false

  defp owner_triggered_run?(run, owner_login) when is_binary(owner_login) and owner_login != "" do
    actors =
      [get_in(run, ["actor", "login"]), get_in(run, ["triggering_actor", "login"])]
      |> Enum.filter(&(is_binary(&1) and String.trim(&1) != ""))

    case actors do
      [] ->
        false

      logins ->
        owner_down = String.downcase(String.trim(owner_login))
        Enum.any?(logins, &(String.downcase(String.trim(&1)) == owner_down))
    end
  end

  defp owner_triggered_run?(_run, _owner_login), do: false

  @repo_prs_max_repos 8
  @repo_prs_per_repo 3
  @repo_prs_total 12

  # Recent non-draft open pull requests authored by others (such as bot PRs
  # without a direct review request) in portrait-watched repositories.
  # Deduplicated by `html_url` behind direct relationships because GitHub's
  # pulls endpoint returns pull-request IDs rather than issue IDs.
  defp github_repo_pull_requests(
         %{"memberTargets" => %{"repos" => [_ | _] = repos}},
         owner_id,
         http
       ) do
    cutoff = DateTime.add(SystemsClock.utc_now(), -86_400, :second)

    repos
    |> Enum.filter(&valid_github_repo_slug?/1)
    |> Enum.uniq_by(&String.downcase/1)
    |> Enum.take(@repo_prs_max_repos)
    |> RecommendationMemberRead.map(
      fn repo ->
        http.(
          "github_pulls",
          {:get, "https://api.github.com/repos/#{repo}/pulls",
           [params: [state: "open", sort: "updated", direction: "desc", per_page: 5]]}
        )
      end,
      4
    )
    |> Enum.flat_map(fn
      {:ok, %{"pulls" => pulls}} when is_list(pulls) ->
        pulls
        |> Enum.filter(fn
          %{
            "state" => "open",
            "id" => pr_id,
            "html_url" => html_url,
            "updated_at" => updated_at,
            "user" => %{"id" => author_id}
          } = pr
          when is_integer(pr_id) and is_binary(html_url) and html_url != "" and
                 is_integer(author_id) and author_id != owner_id ->
            pr["draft"] != true and updated_since?(updated_at, cutoff)

          _ ->
            false
        end)
        |> Enum.take(@repo_prs_per_repo)
        |> Enum.map(fn %{"user" => user} = pr ->
          author = if is_binary(user["login"]), do: user["login"]

          %{
            "id" => pr["id"],
            "number" => pr["number"],
            "title" => pr["title"],
            "html_url" => pr["html_url"],
            "state" => pr["state"],
            "updated_at" => pr["updated_at"],
            "pull_request" => %{"url" => pr["url"]},
            "author" => author,
            "body" => pr["body"]
          }
          |> CommaWeb.RecommendationSourceContext.attach(~w(state author body))
          |> Map.take(~w(id number title html_url state updated_at pull_request context))
          |> Map.put("memberRelation", "open_in_your_repo")
          |> RecommendationSourceQuote.put(
            title: pr["title"],
            author: author,
            body: {:markdown, pr["body"]}
          )
        end)

      _ ->
        []
    end)
    |> Enum.sort_by(&(&1["updated_at"] || ""), :desc)
    |> Enum.take(@repo_prs_total)
  end

  defp github_repo_pull_requests(_source, _owner_id, _http), do: []

  defp direct_github_reads_degraded?(warnings) do
    Enum.any?(
      warnings,
      &(&1 == :github_search_incomplete or RecommendationMemberRead.transient?(&1))
    )
  end

  defp valid_github_repo_slug?(repo) when is_binary(repo) do
    case String.split(repo, "/") do
      [owner, name] -> valid_github_repo?(owner, name)
      _ -> false
    end
  end

  defp valid_github_repo_slug?(_repo), do: false

  defp updated_since?(timestamp, cutoff) when is_binary(timestamp) do
    case DateTime.from_iso8601(timestamp) do
      {:ok, dt, _offset} -> DateTime.compare(dt, cutoff) != :lt
      _ -> false
    end
  end

  defp updated_since?(_timestamp, _cutoff), do: false

  # The member's open pull requests with their checks and review outcome. A
  # new check or review result changes the item, so consumers judge it again.
  defp github_authored({:ok, %{"data" => %{"search" => %{"nodes" => nodes}}}})
       when is_list(nodes) do
    nodes
    |> Enum.filter(
      &(is_map(&1) and &1["state"] == "OPEN" and is_integer(&1["databaseId"]) and
          is_binary(&1["url"]))
    )
    |> Enum.take(20)
    |> Enum.map(fn pr ->
      checks =
        get_in(pr, ["commits", "nodes", Access.at(0), "commit", "statusCheckRollup", "state"])

      %{
        "id" => pr["databaseId"],
        "number" => pr["number"],
        "title" => pr["title"],
        "html_url" => pr["url"],
        "state" => "open",
        "updated_at" => pr["updatedAt"],
        "draft" => pr["isDraft"],
        "checks" => checks,
        "review" => pr["reviewDecision"]
      }
      |> CommaWeb.RecommendationSourceContext.attach(~w(state draft checks review))
      |> Map.take(~w(id number title html_url state updated_at draft context))
      |> Map.put("pull_request", %{})
      |> Map.put("memberRelation", "authored_by_you")
      |> RecommendationSourceQuote.put(
        title: pr["title"],
        facts: [
          checks: github_checks(checks),
          review: github_review(pr["reviewDecision"]),
          draft: pr["isDraft"]
        ]
      )
    end)
  end

  defp github_authored(_response), do: []

  defp github_checks("SUCCESS"), do: :passing
  defp github_checks(state) when state in ~w(FAILURE ERROR), do: :failing
  defp github_checks(state) when state in ~w(PENDING EXPECTED), do: :pending
  defp github_checks(_state), do: nil

  defp github_review("APPROVED"), do: :approved
  defp github_review("CHANGES_REQUESTED"), do: :changes_requested
  defp github_review("REVIEW_REQUIRED"), do: :review_required
  defp github_review(_decision), do: nil

  # GitHub decides which threads involve the member. Repository watching is not
  # a relationship, and the mention read already keeps the mentioning comment.
  @github_ignored_reasons ~w(subscribed mention)

  # A notification names only its thread and reason. The member's own merged
  # or closed pull request, for example, is no longer in the open pull request
  # read. One GraphQL request reads the state and latest comment of the issues
  # and pull requests that the kept notifications name, so the judge sees
  # resolved work and what happened. An unreadable subject keeps the
  # notification without them.
  @github_subject_fragment """
  fragment CommaSubject on IssueOrPullRequest {
    ... on PullRequest { state isDraft comments(last: 1) { nodes { author { login } body } } }
    ... on Issue { state comments(last: 1) { nodes { author { login } body } } }
  }
  """
  @github_comment_bytes 400

  defp github_notifications(notifications, login, http) do
    kept =
      notifications
      |> Enum.filter(
        &(is_map(&1) and is_binary(&1["id"]) and is_binary(&1["reason"]) and
            &1["reason"] not in @github_ignored_reasons and is_map(&1["subject"]) and
            is_binary(&1["subject"]["title"]) and is_map(&1["repository"]) and
            is_binary(&1["repository"]["html_url"]))
      )
      |> Enum.take(20)

    {subjects, subject_ids, subject_failures} =
      case github_subjects(kept, http) do
        {:ok, subjects, ids} -> {subjects, ids, []}
        {:error, reason, ids} -> {%{}, ids, [reason]}
      end

    # When the GraphQL subject lookup fails transiently, omit only the
    # notifications that depend on it so we do not strip `state` and
    # `latest_comment` and flip their pooled fingerprints twice.
    emitted =
      if subject_failures == [] do
        kept
      else
        Enum.reject(kept, &MapSet.member?(subject_ids, &1["id"]))
      end

    items =
      Enum.map(emitted, fn notification ->
        %{"subject" => subject, "repository" => repository} = notification
        found = subjects[notification["id"]] || %{}
        latest = github_latest_comment(found)

        %{
          "id" => notification["id"],
          "title" => subject["title"],
          "html_url" => github_subject_url(subject, repository["html_url"]),
          "updated_at" => notification["updated_at"],
          "reason" => notification["reason"],
          "type" => subject["type"],
          "repository" => repository["full_name"],
          "state" => if(is_binary(found["state"]), do: String.downcase(found["state"])),
          "draft" => found["isDraft"],
          "latest_comment" => github_comment_context(latest, login)
        }
        |> CommaWeb.RecommendationSourceContext.attach(
          ~w(reason type repository state latest_comment)
        )
        |> Map.take(~w(id title html_url updated_at draft context))
        |> Map.put("memberRelation", "notified_you")
        |> RecommendationSourceQuote.put(
          title: subject["title"],
          author: latest && latest.author,
          body: latest && {:markdown, latest.body}
        )
      end)

    {items, subject_failures}
  end

  # Notification ID => the issue or pull request that GitHub returned.
  defp github_subjects(notifications, http) do
    subjects =
      notifications
      |> Enum.flat_map(fn notification ->
        case Regex.run(
               ~r{^https://api\.github\.com/repos/([\w.-]+)/([\w.-]+)/(?:pulls|issues)/(\d+)$},
               notification["subject"]["url"] || ""
             ) do
          [_, owner, name, number] -> [{notification["id"], owner, name, number}]
          _ -> []
        end
      end)
      |> Enum.with_index()

    ids = MapSet.new(subjects, fn {{id, _owner, _name, _number}, _i} -> id end)

    if subjects == [] do
      {:ok, %{}, ids}
    else
      variables =
        subjects
        |> Enum.flat_map(fn {{_id, owner, name, number}, i} ->
          [{"o#{i}", owner}, {"n#{i}", name}, {"k#{i}", String.to_integer(number)}]
        end)
        |> Map.new()

      definitions =
        Enum.map_join(subjects, ", ", fn {_, i} ->
          "$o#{i}: String!, $n#{i}: String!, $k#{i}: Int!"
        end)

      selections =
        Enum.map_join(subjects, "\n", fn {_, i} ->
          "s#{i}: repository(owner: $o#{i}, name: $n#{i}) " <>
            "{ issueOrPullRequest(number: $k#{i}) { ...CommaSubject } }"
        end)

      query =
        "query CommaMemberNotificationSubjects(#{definitions}) {\n#{selections}\n}\n" <>
          @github_subject_fragment

      case http.(
             "github_subjects",
             {:post, "https://api.github.com/graphql",
              [json: %{"query" => query, "variables" => variables}]}
           ) do
        {:ok, %{"data" => data}} ->
          found =
            for {{id, _owner, _name, _number}, i} <- subjects,
                subject = get_in(data, ["s#{i}", "issueOrPullRequest"]),
                is_map(subject),
                into: %{},
                do: {id, subject}

          {:ok, found, ids}

        {:error, reason} ->
          if RecommendationMemberRead.transient?(reason),
            do: {:error, reason, ids},
            else: {:ok, %{}, ids}

        _unreadable ->
          {:ok, %{}, ids}
      end
    end
  end

  defp github_latest_comment(subject) do
    with %{"comments" => %{"nodes" => [%{"body" => body} = comment | _]}} <- subject,
         true <- is_binary(body) and body != "" do
      %{
        author: get_in(comment, ["author", "login"]),
        body: String.slice(body, 0, @github_comment_bytes)
      }
    else
      _ -> nil
    end
  end

  defp github_comment_context(nil, _login), do: nil

  defp github_comment_context(%{author: author, body: body}, login) do
    author =
      case author do
        ^login -> "you"
        other when is_binary(other) -> other
        _ -> "someone"
      end

    author <> ": " <> body
  end

  # Notifications name the API resource. Pull requests, issues and commits map
  # to their pages; other subjects, such as a failed workflow run, open the
  # repository page that lists them.
  defp github_subject_url(%{"url" => url, "type" => type}, repository) when is_binary(url) do
    case Regex.run(
           ~r{^https://api\.github\.com/repos/([\w.-]+/[\w.-]+)/(pulls|issues|commits)/(\w+)$},
           url
         ) do
      [_, repo, "pulls", number] ->
        "https://github.com/#{repo}/pull/#{number}"

      [_, repo, "issues", number] ->
        "https://github.com/#{repo}/issues/#{number}"

      [_, repo, "commits", sha] ->
        "https://github.com/#{repo}/commit/#{sha}"

      _ ->
        github_repository_page(type, repository)
    end
  end

  defp github_subject_url(subject, repository),
    do: github_repository_page(subject["type"], repository)

  defp github_repository_page("CheckSuite", repository), do: repository <> "/actions"
  defp github_repository_page("WorkflowRun", repository), do: repository <> "/actions"
  defp github_repository_page("Release", repository), do: repository <> "/releases"
  defp github_repository_page("Discussion", repository), do: repository <> "/discussions"
  defp github_repository_page(_type, repository), do: repository

  # The comment that names the member is the request: the issue body may predate it.
  # Read comments for every kept mention so a new mention shifting the list never
  # switches an older mention's URL between its comment link and its issue link.
  # A transient comment read error (including GitHub primary/secondary rate-limit
  # 403 responses normalized to 429 in `request/3`) skips that item with a warning
  # instead of emitting a duplicate issue-URL item; permanent 404/403 (such as SAML
  # SSO or OAuth app restrictions) keeps the issue body.
  defp github_mentions(items, login, http) do
    items =
      items
      |> Enum.filter(fn item ->
        is_map(item) and item["state"] == "open" and is_integer(item["id"]) and
          is_binary(item["html_url"]) and is_binary(item["comments_url"])
      end)
      |> Enum.take(10)

    since = recent_date() |> DateTime.new!(~T[00:00:00]) |> DateTime.to_iso8601()
    name = ~r/(^|[^A-Za-z0-9-])@#{Regex.escape(login)}(?![A-Za-z0-9-])/i

    {mentions, failures} =
      items
      |> RecommendationMemberRead.map(
        fn item ->
          {item,
           http.(
             "github_comments",
             {:get, item["comments_url"], [params: [since: since, per_page: 30]]}
           )}
        end,
        5
      )
      |> Enum.reduce({[], []}, fn
        {item, {:ok, %{"comments" => comments}}}, {acc, errs} ->
          comment =
            comments
            |> Enum.filter(
              &(is_map(&1) and is_binary(&1["body"]) and Regex.match?(name, &1["body"]))
            )
            |> List.last()

          {[github_mention(item, comment) | acc], errs}

        {item, {:error, reason}}, {acc, errs} ->
          if RecommendationMemberRead.transient?(reason) do
            {acc, [reason | errs]}
          else
            {[github_mention(item, nil) | acc], errs}
          end

        {item, _unreadable}, {acc, errs} ->
          {[github_mention(item, nil) | acc], errs}
      end)

    {Enum.reverse(mentions), Enum.reverse(failures)}
  end

  @doc false
  def github_mention(item, comment) do
    comment = if is_map(comment) and is_integer(comment["id"]), do: comment, else: %{}

    item
    |> Map.merge(%{
      "id" => comment["id"] || item["id"],
      "html_url" => comment["html_url"] || item["html_url"],
      "mention" => comment["body"] || item["body"]
    })
    |> CommaWeb.RecommendationSourceContext.attach(~w(state mention))
    |> Map.take(~w(id number title html_url state updated_at draft pull_request context))
    |> Map.put("memberRelation", "mentioned_you")
    |> RecommendationSourceQuote.put(
      title: item["title"],
      author: get_in(comment, ["user", "login"]),
      author_avatar_url: get_in(comment, ["user", "avatar_url"]),
      body: {:markdown, comment["body"] || item["body"]}
    )
  end

  defp recent_date, do: Date.add(Date.utc_today(), -7)

  @open_work_days 30
  defp open_work_since,
    do:
      SystemsClock.utc_now()
      |> DateTime.add(-@open_work_days * 86_400)
      |> DateTime.truncate(:second)

  defp member_linear_data(
         %{
           "viewer" => %{"id" => viewer, "assignedIssues" => %{"nodes" => nodes}},
           "organization" => %{"id" => organization},
           "notifications" => %{"nodes" => notifications}
         },
         identity
       )
       when is_list(nodes) and is_list(notifications) do
    if viewer == identity["provider_user_id"] and
         organization == identity["provider_workspace_id"] do
      issues =
        nodes
        |> Enum.filter(fn issue ->
          is_map(issue) and get_in(issue, ["assignee", "id"]) == viewer and
            get_in(issue, ["state", "type"]) in ~w(triage backlog unstarted started) and
            recent_open_work?(issue["updatedAt"]) and
            is_binary(issue["id"]) and is_binary(issue["url"])
        end)
        |> Enum.uniq_by(& &1["id"])
        |> Enum.sort_by(fn issue ->
          priority = if issue["priority"] in 1..4, do: issue["priority"], else: 5
          {issue["dueDate"] || "9999-12-31", priority, issue["id"]}
        end)
        |> Enum.take(40)
        |> Enum.map(fn item ->
          item
          |> CommaWeb.RecommendationSourceContext.attach(~w(state description))
          |> Map.delete("description")
          |> RecommendationSourceQuote.put(
            title: item["title"],
            facts: [status: get_in(item, ["state", "name"])],
            body: {:markdown, item["description"]}
          )
        end)

      # A mention is a direct request, so it leads the bounded source envelope.
      {:ok,
       %{
         "issues" => %{"nodes" => linear_mentions(notifications) ++ issues},
         "memberRelation" => "assigned_or_mentioned_you"
       }}
    else
      {:error, :member_source_identity_mismatch}
    end
  end

  defp member_linear_data(_data, _identity), do: {:error, :invalid_provider_response}

  # A comment mention keeps the comment link, so it stays a separate request
  # even when the member also owns the issue.
  defp linear_mentions(notifications) do
    notifications
    |> Enum.filter(fn notification ->
      is_map(notification) and notification["type"] in @linear_mentions and
        is_nil(notification["archivedAt"]) and recent?(notification["createdAt"]) and
        is_binary(get_in(notification, ["issue", "id"])) and
        is_binary(get_in(notification, ["issue", "url"]))
    end)
    |> Enum.map(fn %{"issue" => issue} = notification ->
      comment = notification["comment"] || %{}

      issue
      |> Map.merge(%{
        "id" => comment["id"] || issue["id"],
        "url" => comment["url"] || issue["url"],
        "updatedAt" => notification["createdAt"],
        "mention" => comment["body"] || issue["description"],
        "memberRelation" => "mentioned_you"
      })
      |> CommaWeb.RecommendationSourceContext.attach(~w(state mention))
      |> Map.drop(~w(description mention))
      |> RecommendationSourceQuote.put(
        title: issue["title"],
        author: get_in(comment, ["user", "name"]),
        facts: [status: get_in(issue, ["state", "name"])],
        body: {:markdown, comment["body"] || issue["description"]}
      )
    end)
    |> Enum.uniq_by(& &1["url"])
    |> Enum.take(10)
  end

  defp recent?(timestamp) when is_binary(timestamp) do
    case DateTime.from_iso8601(timestamp) do
      {:ok, time, _} -> DateTime.diff(SystemsClock.utc_now(), time) <= @recent_seconds
      _ -> false
    end
  end

  defp recent?(_timestamp), do: false

  defp recent_open_work?(timestamp) when is_binary(timestamp) do
    case DateTime.from_iso8601(timestamp) do
      {:ok, time, _} ->
        DateTime.diff(SystemsClock.utc_now(), time) in -300..(@open_work_days * 86_400)

      _ ->
        false
    end
  end

  defp recent_open_work?(_timestamp), do: false

  # Slack refusing the grant itself marks the connection for reauthorization so
  # Plugins asks the member to reconnect. Expired-access-token codes (`99991677`
  # on Feishu/Lark, `token_expired`) expire local `expires_at` via CAS when a
  # refresh token is present so the next resolution refreshes instead of
  # poisoning the grant; bare 401s keep `refreshable: :keep`.
  @refused_codes ~w(
    token_revoked invalid_auth account_inactive not_authed
    99991663 99991668
  )
  @refreshable_refused_codes ~w(token_expired 99991677)

  defp request_with_refresh(
         kind,
         workspace,
         identity,
         provider,
         {token, _conn_id} = token_ref,
         spec
       ) do
    case request(kind, token_ref, spec) do
      {:error, {:member_provider_error, code}} = err
      when code in @refreshable_refused_codes and elem(spec, 0) == :get ->
        case member_token(workspace, identity, provider) do
          {:ok, {fresh_token, _} = fresh_ref} when fresh_token != token ->
            request(kind, fresh_ref, spec)

          {:error, :reauthorization_required} = reauth_err ->
            reauth_err

          _ ->
            err
        end

      other ->
        other
    end
  end

  defp request(provider, {token, connection_id}, spec) do
    result = request(provider, token, spec)
    note_refused(result, connection_id, token)
    result
  end

  defp request(provider, token, {method, url, options}) do
    {limit, options} = Keyword.pop(options, :max_bytes, 512_000)

    options =
      Keyword.merge(
        [
          method: method,
          url: url,
          auth: {:bearer, token},
          headers: [{"user-agent", "Comma"}],
          retry: false,
          redirect: false,
          receive_timeout: 10_000,
          pool_timeout: 10_000,
          connect_options: [timeout: 10_000]
        ],
        options
      )

    options =
      Keyword.merge(
        options,
        SystemsRuntime.get_env(:comma_web, :recommendation_oauth_http_options, [])
      )

    options = if provider == "slack", do: bound_slack_response(options, limit), else: options

    case Req.request(options) do
      {:ok, %{status: status, body: body}} when status in 200..299 ->
        normalize(provider, body)

      # Feishu and Lark refuse a scope or a token with a 4xx and their own code.
      # Throttling stays a 429, which the member read waits out and retries.
      {:ok, %{status: status, body: %{"code" => code}}}
      when status in 400..499 and status != 429 and provider in ~w(feishu lark) and
             is_integer(code) ->
        {:error, {:member_provider_error, Integer.to_string(code)}}

      {:ok, %{status: 403, headers: headers, body: body}} when is_map(headers) ->
        if rate_limited_headers?(headers) or rate_limited_body?(body),
          do: {:error, {:oauth_provider_http, 429}},
          else: {:error, {:oauth_provider_http, 403}}

      {:ok, %{status: status}} ->
        {:error, {:oauth_provider_http, status}}

      {:error, _} ->
        {:error, :oauth_provider_unavailable}
    end
  end

  defp note_refused({:error, {:member_provider_error, code}}, connection_id, token)
       when code in @refused_codes and is_binary(connection_id),
       do: SalixStore.OAuth.mark_token_refused(connection_id, token)

  defp note_refused({:error, {:member_provider_error, code}}, connection_id, token)
       when code in @refreshable_refused_codes and is_binary(connection_id),
       do: SalixStore.OAuth.mark_token_expired(connection_id, token)

  defp note_refused({:error, {:oauth_provider_http, 401}}, connection_id, token)
       when is_binary(connection_id),
       do: SalixStore.OAuth.mark_token_refused(connection_id, token, refreshable: :keep)

  defp note_refused(_result, _connection_id, _token), do: :ok

  defp bound_slack_response(options, limit) do
    Keyword.merge(options,
      decode_body: false,
      into: fn {:data, data}, {req, resp} ->
        body = (resp.body || "") <> data

        if byte_size(body) > limit,
          do: {:halt, {req, %{resp | body: :response_too_large}}},
          else: {:cont, {req, %{resp | body: body}}}
      end
    )
  end

  # The same base URLs as the connect's own API calls (`SalixIM.Provider.Feishu.API`).
  defp lark_url("feishu", path),
    do:
      SystemsRuntime.get_env(:salix_im, :feishu_api_base_url, "https://open.feishu.cn/open-apis") <>
        path

  defp lark_url("lark", path),
    do:
      SystemsRuntime.get_env(
        :salix_im,
        :lark_api_base_url,
        "https://open.larksuite.com/open-apis"
      ) <>
        path

  defp normalize("slack", :response_too_large), do: {:error, :response_too_large}

  defp normalize("slack", body) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, decoded} -> normalize("slack", decoded)
      _ -> {:error, :invalid_provider_response}
    end
  end

  defp normalize("slack", %{"ok" => true} = body), do: {:ok, body}

  defp normalize("slack", %{"ok" => false, "error" => code}) when is_binary(code),
    do: {:error, {:member_provider_error, String.slice(code, 0, 64)}}

  defp normalize("github_search", %{"items" => items, "incomplete_results" => incomplete} = body)
       when is_list(items) and is_boolean(incomplete), do: {:ok, body}

  defp normalize("github_comments", body) when is_list(body), do: {:ok, %{"comments" => body}}

  defp normalize("github_user", %{"id" => id} = body) when is_integer(id), do: {:ok, body}

  defp normalize("github_runs", %{"workflow_runs" => runs} = body) when is_list(runs),
    do: {:ok, body}

  defp normalize("github_repo", %{"default_branch" => branch} = body) when is_binary(branch),
    do: {:ok, body}

  defp normalize("github_jobs", %{"jobs" => jobs} = body) when is_list(jobs),
    do: {:ok, body}

  defp normalize("github_contents", %{"type" => "file", "content" => content} = body)
       when is_binary(content),
       do: {:ok, body}

  defp normalize("github_object", %{"html_url" => url} = body) when is_binary(url),
    do: {:ok, body}

  defp normalize("github_pull_request", %{"number" => number, "title" => title} = body)
       when is_integer(number) and is_binary(title), do: {:ok, body}

  defp normalize("github_issues", body) when is_list(body), do: {:ok, %{"issues" => body}}

  defp normalize("github_pulls", body) when is_list(body), do: {:ok, %{"pulls" => body}}

  defp normalize("github_notifications", body) when is_list(body),
    do: {:ok, %{"notifications" => body}}

  defp normalize("github_graphql", %{"data" => %{"search" => %{"nodes" => nodes}}} = body)
       when is_list(nodes),
       do: {:ok, body}

  # GraphQL answers each lookup alone: one inaccessible repository leaves the
  # other subjects readable. A top-level error with no `data` map (such as
  # `RATE_LIMITED` returning HTTP 200 with `"data" => nil`) is a query error,
  # not an empty subject map.
  defp normalize("github_subjects", %{"data" => data}) when is_map(data),
    do: {:ok, %{"data" => data}}

  defp normalize("github_subjects", %{"errors" => [_ | _] = errors}) do
    if Enum.any?(errors, &github_rate_limited_error?/1),
      do: {:error, {:oauth_provider_http, 429}},
      else: {:error, :oauth_provider_query_failed}
  end

  defp normalize("github_graphql", %{"errors" => [_ | _]}),
    do: {:error, :oauth_provider_query_failed}

  defp normalize("linear", %{"errors" => [_ | _] = errors}) do
    cond do
      Enum.any?(errors, &linear_auth_error?/1) -> {:error, {:oauth_provider_http, 401}}
      Enum.any?(errors, &linear_access_denied_error?/1) -> {:error, :linear_access_denied}
      Enum.any?(errors, &linear_rate_limited_error?/1) -> {:error, {:oauth_provider_http, 429}}
      Enum.any?(errors, &linear_server_error?/1) -> {:error, {:oauth_provider_http, 503}}
      true -> {:error, :oauth_provider_query_failed}
    end
  end

  defp normalize("linear", %{"data" => data}) when is_map(data), do: {:ok, data}

  defp normalize("notion_page", %{"object" => "page", "id" => id} = body)
       when is_binary(id), do: {:ok, body}

  defp normalize("notion_self", body) when is_map(body), do: {:ok, body}

  defp normalize("notion", %{"results" => pages}) when is_list(pages),
    do: {:ok, %{"values" => pages}}

  # Feishu and Lark answer `code` 0 with the result under `data`.
  defp normalize(provider, %{"code" => 0} = body) when provider in ~w(feishu lark),
    do: {:ok, body["data"] || %{}}

  defp normalize(provider, %{"code" => code}) when provider in ~w(feishu lark),
    do: {:error, {:member_provider_error, to_string(code)}}

  defp normalize(_, _), do: {:error, :invalid_provider_response}

  defp linear_error_fields(error) when is_map(error) do
    ext = if is_map(error["extensions"]), do: error["extensions"], else: %{}
    {down_str(ext["code"]), down_str(ext["type"]), down_str(error["message"])}
  end

  defp linear_error_fields(_), do: {"", "", ""}

  defp down_str(v) when is_binary(v), do: String.downcase(v)
  defp down_str(_), do: ""

  defp linear_auth_error?(error) do
    {code, type, msg} = linear_error_fields(error)

    code in ["authentication_error", "unauthenticated"] or
      type in [
        "authentication error",
        "authentication_error",
        "authenticationerror",
        "unauthenticated"
      ] or
      String.contains?(msg, "authentication") or String.contains?(msg, "unauthorized")
  end

  defp linear_access_denied_error?(error) do
    {code, type, msg} = linear_error_fields(error)

    code in ["forbidden", "entity_not_found"] or
      type in ["forbidden", "entitynotfounderror", "entity_not_found", "entity not found"] or
      String.contains?(msg, "entity not found") or String.contains?(msg, "forbidden")
  end

  defp linear_rate_limited_error?(error) do
    {code, type, msg} = linear_error_fields(error)

    code in ["ratelimited", "rate_limited"] or type in ["ratelimited", "rate_limited"] or
      String.contains?(msg, "rate limit")
  end

  defp linear_server_error?(error) do
    {code, type, _msg} = linear_error_fields(error)
    servers = ["internal_server_error", "service_unavailable", "timeout"]
    code in servers or type in servers
  end

  defp rate_limited_headers?(headers) do
    remaining = header_values(headers, "x-ratelimit-remaining")
    retry_after = header_values(headers, "retry-after")
    "0" in remaining or retry_after != []
  end

  defp header_values(headers, name) do
    case Map.get(headers, name) do
      values when is_list(values) -> Enum.filter(values, &(is_binary(&1) and &1 != ""))
      value when is_binary(value) and value != "" -> [value]
      _ -> []
    end
  end

  defp rate_limited_body?(%{"message" => message}) when is_binary(message),
    do: String.contains?(String.downcase(message), "rate limit")

  defp rate_limited_body?(body) when is_binary(body),
    do: String.contains?(String.downcase(body), "rate limit")

  defp rate_limited_body?(_body), do: false

  defp github_rate_limited_error?(%{"type" => "RATE_LIMITED"}), do: true

  defp github_rate_limited_error?(%{"message" => message}) when is_binary(message),
    do: String.contains?(String.downcase(message), "rate limit")

  defp github_rate_limited_error?(_error), do: false
end
