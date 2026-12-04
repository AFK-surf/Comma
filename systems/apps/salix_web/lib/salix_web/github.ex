defmodule SalixWeb.GitHub do
  @moduledoc """
  The GitHub REST calls coding sessions make with their Group's connected
  GitHub account: the Group's managed OAuth binding (provider and alias
  `github`), whose token `Salix.Bindings.MCPCredentials` resolves and
  refreshes. Every call reads one page, with a 10-second budget.

  `config :salix_web, :github_http_options` merges into each request (tests
  point it at a stub).
  """

  require Logger

  @api "https://api.github.com"
  @timeout_ms 10_000
  @page 100

  @doc """
  The Group's GitHub token: `{:ok, %{token, expires_at}}` (`expires_at` in
  milliseconds, nil for a token that does not expire), or
  `:github_not_connected` / `:github_reauthorization_required` /
  `:github_unavailable`.
  """
  def token(tenant, group) do
    oauth_group = SalixWeb.CodingSandboxes.github_group_id(group)

    with {:ok, binding} <- github_binding(oauth_group),
         {:ok, %{"TOKEN" => token}} <-
           Salix.Bindings.MCPCredentials.resolve(%{
             "tenant_id" => tenant,
             "group_id" => oauth_group,
             "oauth_binding_refs" => %{
               "TOKEN" => %{
                 "binding_id" => binding["binding_id"],
                 "provider" => "github",
                 "credential" => "access_token"
               }
             }
           }) do
      remember_connection(token, binding["connection_id"])
      {:ok, %{token: token, expires_at: expires_at(binding)}}
    else
      {:error, reason} when reason in [:github_not_connected, :github_unavailable] ->
        {:error, reason}

      {:error, {:missing_oauth, reason}} ->
        classify_missing_oauth(to_string(reason))

      _ ->
        {:error, :github_unavailable}
    end
  end

  defp classify_missing_oauth(reason) do
    cond do
      String.contains?(reason, "authoriz") ->
        {:error, :github_reauthorization_required}

      transient_oauth_error?(reason) ->
        {:error, :github_unavailable}

      true ->
        {:error, :github_not_connected}
    end
  end

  defp transient_oauth_error?(reason) do
    String.starts_with?(reason, "refresh OAuth connection:") or
      (String.starts_with?(reason, "load OAuth connection:") and
         reason != "load OAuth connection: :not_found") or
      String.contains?(reason, "Retry the request.")
  end

  # The calls below take a bare token. The process that resolved it keeps
  # (one slot) which connection its latest token came from, so a 401 for that
  # token marks the connection for reauthorization and Plugins asks for a
  # reconnect. A token resolved in another process is not marked.
  defp remember_connection(token, connection_id) when is_binary(connection_id),
    do: Process.put({__MODULE__, :connection}, {:crypto.hash(:sha256, token), connection_id})

  defp remember_connection(_token, _connection_id), do: :ok

  defp refused(token) do
    hash = :crypto.hash(:sha256, token)

    case Process.get({__MODULE__, :connection}) do
      {^hash, connection_id} ->
        SalixStore.OAuth.mark_token_refused(connection_id, token, refreshable: :keep)

      _ ->
        :ok
    end

    {:error, :github_reauthorization_required}
  end

  defp github_binding(group) do
    case Salix.Control.OAuthBindings.select_provider_record(group, "github", "github") do
      {:ok, %{"enabled" => false}} ->
        {:error, :github_not_connected}

      {:ok, binding} ->
        {:ok, binding}

      {:error, reason}
      when reason in [:not_found, :ambiguous_oauth_accounts, :oauth_binding_lookup_incomplete] ->
        {:error, :github_not_connected}

      _ ->
        {:error, :github_unavailable}
    end
  end

  defp expires_at(%{"connection_id" => id}) when is_binary(id) do
    case SalixStore.OAuth.get(id) do
      {:ok, %{"expires_at" => at}} when is_integer(at) -> at
      _ -> nil
    end
  end

  defp expires_at(_binding), do: nil

  @doc "The account a token is for: `%{login, id, email}` (its no-reply address)."
  def user(token) do
    case get(token, "/user", []) do
      {:ok, %{"login" => login, "id" => id}} ->
        {:ok, %{login: login, id: id, email: "#{id}+#{login}@users.noreply.github.com"}}

      error ->
        error
    end
  end

  @doc "Repository `owner/name`: `%{full_name, default_branch, private, push}`."
  def repo(token, owner, name) do
    case get(token, "/repos/#{seg(owner)}/#{seg(name)}", []) do
      {:ok, %{"full_name" => full, "default_branch" => default} = repo} ->
        {:ok,
         %{
           full_name: full,
           default_branch: default,
           private: repo["private"] == true,
           push: get_in(repo, ["permissions", "push"]) == true
         }}

      {:error, {:github, 404}} ->
        {:error, :not_found}

      error ->
        error
    end
  end

  @doc "One page (100) of the repositories the account can reach, recently pushed first."
  def repos(token, page \\ 1) do
    case get(token, "/user/repos", sort: "pushed", per_page: @page, page: max(page, 1)) do
      {:ok, repos} when is_list(repos) ->
        {:ok,
         Enum.flat_map(repos, fn
           %{"owner" => %{"login" => owner}, "name" => name} = r ->
             [
               %{
                 owner: owner,
                 name: name,
                 default_branch: r["default_branch"],
                 private: r["private"] == true,
                 pushed_at: r["pushed_at"]
               }
             ]

           _ ->
             []
         end)}

      {:ok, _} ->
        {:error, :github_unexpected}

      error ->
        error
    end
  end

  @doc "The connected account and one page of its organizations; at most two GitHub reads."
  def repo_owners(token, page) do
    with {:ok, orgs} when is_list(orgs) <- get(token, "/user/orgs", per_page: @page, page: page),
         {:ok, personal} <- personal_owner(token, page) do
      owners =
        for %{"login" => login} = org <- orgs,
            do: %{login: login, kind: "organization", avatar_url: org["avatar_url"]}

      {:ok, %{owners: personal ++ owners, has_more: length(orgs) == @page}}
    else
      {:ok, _} -> {:error, :github_unexpected}
      error -> error
    end
  end

  defp personal_owner(token, 1) do
    with {:ok, %{"login" => login} = account} <- get(token, "/user", []),
         do: {:ok, [%{login: login, kind: "user", avatar_url: account["avatar_url"]}]}
  end

  defp personal_owner(_token, _page), do: {:ok, []}

  @doc "One page within an owner. Name queries use GitHub search, including forks and private repositories."
  def repo_search(token, owner, kind, query, page) do
    if query == "" do
      {path, params} =
        if kind == "organization",
          do: {"/orgs/#{seg(owner)}/repos", [sort: "pushed"]},
          else: {"/user/repos", [sort: "pushed", affiliation: "owner"]}

      with {:ok, repos} when is_list(repos) <-
             get(token, path, params ++ [per_page: @page, page: page]) do
        {:ok, %{repos: repo_rows(repos, owner), has_more: length(repos) == @page, limited: false}}
      else
        {:ok, _} -> {:error, :github_unexpected}
        error -> error
      end
    else
      # Accept repository-name words, never user-supplied GitHub qualifiers that could escape the selected owner.
      words = Regex.scan(~r/[\p{L}\p{N}_.-]+/u, query) |> List.flatten() |> Enum.join(" ")

      if words == "" do
        {:ok, %{repos: [], has_more: false, limited: false}}
      else
        q = "user:#{owner} in:name fork:true " <> words

        case get(token, "/search/repositories",
               q: q,
               sort: "updated",
               per_page: @page,
               page: page
             ) do
          {:ok, %{"items" => repos, "total_count" => total} = result} when is_list(repos) ->
            {:ok,
             %{
               repos: repo_rows(repos, owner),
               has_more: page * @page < min(total, 1000),
               limited: total > 1000 or result["incomplete_results"] == true
             }}

          {:ok, _} ->
            {:error, :github_unexpected}

          error ->
            error
        end
      end
    end
  end

  defp repo_rows(repos, owner) do
    for %{"owner" => %{"login" => login}, "name" => name} = repo <- repos,
        String.downcase(login) == String.downcase(owner) do
      %{
        owner: login,
        name: name,
        default_branch: repo["default_branch"],
        private: repo["private"] == true
      }
    end
  end

  @doc "One page (100) of a repository's branch names."
  def branches(token, owner, name, page \\ 1) do
    case get(token, "/repos/#{seg(owner)}/#{seg(name)}/branches",
           per_page: @page,
           page: max(page, 1)
         ) do
      {:ok, branches} when is_list(branches) ->
        {:ok, for(%{"name" => b} <- branches, do: b)}

      {:error, {:github, 404}} ->
        {:error, :not_found}

      {:ok, _} ->
        {:error, :github_unexpected}

      error ->
        error
    end
  end

  @doc """
  The pushed branch's changes against `base`, for a session whose sandbox is
  gone: files (at most 300, as GitHub answers) with their patches, and the
  branch's commits past `base`, newest first (the first #{@page} GitHub lists).
  """
  def compare(token, owner, name, base, head) do
    path = "/repos/#{seg(owner)}/#{seg(name)}/compare/#{seg(base)}...#{seg(head)}"

    case get(token, path, per_page: @page) do
      {:ok, %{"files" => files} = c} when is_list(files) ->
        {:ok,
         %{
           ahead_by: c["ahead_by"],
           files: Enum.map(files, &file_change/1),
           commits: c |> Map.get("commits", []) |> Enum.map(&commit_entry/1) |> Enum.reverse()
         }}

      {:error, {:github, 404}} ->
        {:error, :not_found}

      {:ok, _} ->
        {:error, :github_unexpected}

      error ->
        error
    end
  end

  @doc """
  What one commit changed: its files (at most 300, as GitHub answers) with their patches.
  """
  def commit(token, owner, name, sha) do
    case get(token, "/repos/#{seg(owner)}/#{seg(name)}/commits/#{seg(sha)}", per_page: @page) do
      {:ok, %{"files" => files}} when is_list(files) ->
        {:ok, %{files: Enum.map(files, &file_change/1)}}

      {:error, {:github, status}} when status in [404, 422] ->
        {:error, :not_found}

      {:ok, _} ->
        {:error, :github_unexpected}

      error ->
        error
    end
  end

  defp file_change(f) do
    %{
      path: f["filename"],
      status: f["status"],
      additions: f["additions"],
      deletions: f["deletions"],
      patch: f["patch"]
    }
  end

  # A commit as Comma lists it: the full sha, the message's first line, its author's name, and when it was committed.
  defp commit_entry(c) do
    commit = c["commit"] || %{}
    message = commit["message"] || ""

    %{
      sha: c["sha"],
      title: message |> String.split("\n", parts: 2) |> hd(),
      author: get_in(commit, ["author", "name"]) || get_in(c, ["author", "login"]) || "",
      at: get_in(commit, ["committer", "date"]) || get_in(commit, ["author", "date"])
    }
  end

  @doc """
  The pull request of `branch` in the repository, the latest where it has had several, as GitHub has it: its url,
  number, title and description; the commit its head is at (`head_sha`), which a merge names; where it stands (`open`, `draft`, `merged`, `closed`); whether it merges cleanly
  (`mergeable`, `conflicting`, `unknown` until GitHub has computed it); its checks while open (`%{passed, failed,
  skipped, total}`: `skipped` counts the passed ones GitHub skipped, the rest of `total` still run; nil where it has
  none); and, once merged, whether the branch has commits made after
  its last one (`new_commits`), which a new pull request would propose. `{:ok, nil}` where the branch has none.

  Where no open pull request has `branch` as its head, one of another head whose head is the branch's last commit
  is the branch's, open or merged: a Task that continues a pull request works on its own branch, and that pull
  request proposes (or merged) what the branch holds. Two to six reads.
  """
  def pull_request(token, owner, name, branch) do
    listing = [
      head: "#{owner}:#{branch}",
      state: "all",
      sort: "created",
      direction: "desc",
      per_page: 1
    ]

    case get(token, pulls(owner, name), listing) do
      {:ok, [%{"number" => number} = listed | _]} when is_integer(number) ->
        # Its own pull request closed or merged: one it carries now is the branch's.
        if pull_request_state(listed) in ["open", "draft"] do
          pull_request_status(token, owner, name, branch, listed)
        else
          with {:ok, carried} <- carried_pull_request(token, owner, name, branch) do
            pull_request_status(token, owner, name, branch, carried || listed)
          end
        end

      {:ok, []} ->
        case carried_pull_request(token, owner, name, branch) do
          {:ok, %{} = carried} -> pull_request_status(token, owner, name, branch, carried)
          other -> other
        end

      {:error, {:github, 404}} ->
        {:ok, nil}

      {:ok, _} ->
        {:error, :github_unexpected}

      error ->
        error
    end
  end

  # A pull request of another head whose last commit is the branch's: it proposes exactly what the branch holds, or
  # merged it. An open one first: a merged one stays the branch's, so the branch is not proposed again. `{:ok, nil}`
  # where none does, or the branch is not pushed; an error where GitHub cannot say, so none is opened beside one.
  defp carried_pull_request(token, owner, name, branch) do
    repo = "/repos/#{seg(owner)}/#{seg(name)}"

    with {:ok, %{"commit" => %{"sha" => sha}}} when is_binary(sha) <-
           get(token, "#{repo}/branches/#{seg(branch)}", []),
         {:ok, pulls} when is_list(pulls) <-
           get(token, "#{repo}/commits/#{seg(sha)}/pulls", per_page: @page) do
      carried =
        Enum.filter(pulls, fn pr ->
          get_in(pr, ["head", "sha"]) == sha and get_in(pr, ["head", "ref"]) != branch
        end)

      {:ok,
       Enum.find(carried, &(pull_request_state(&1) in ["open", "draft"])) ||
         Enum.find(carried, &(pull_request_state(&1) == "merged"))}
    else
      {:error, {:github, status}} when status in [404, 422] -> {:ok, nil}
      {:ok, _} -> {:error, :github_unexpected}
      error -> error
    end
  end

  defp pull_request_status(token, owner, name, branch, listed) do
    state = pull_request_state(listed)

    # Only GitHub's own read of one pull request says whether it merges cleanly: an open one is read again.
    pr =
      if state in ["open", "draft"] do
        case get(token, "#{pulls(owner, name)}/#{listed["number"]}", []) do
          {:ok, %{"number" => _} = detail} -> detail
          _ -> listed
        end
      else
        listed
      end

    head = get_in(pr, ["head", "sha"])

    {:ok,
     %{
       url: pr["html_url"],
       number: pr["number"],
       title: pr["title"],
       body: pr["body"],
       head_sha: head,
       state: state,
       mergeable: pull_request_mergeable(pr),
       checks: if(state in ["open", "draft"], do: check_counts(token, owner, name, head)),
       new_commits: state == "merged" and new_commits?(token, owner, name, branch, head)
     }}
  end

  defp pull_request_state(%{"merged" => true}), do: "merged"
  defp pull_request_state(%{"merged_at" => at}) when is_binary(at), do: "merged"
  defp pull_request_state(%{"state" => "closed"}), do: "closed"
  defp pull_request_state(%{"draft" => true}), do: "draft"
  defp pull_request_state(_pr), do: "open"

  # GitHub computes mergeability after the fact: nil until it has.
  defp pull_request_mergeable(%{"mergeable" => true}), do: "mergeable"
  defp pull_request_mergeable(%{"mergeable" => false}), do: "conflicting"
  defp pull_request_mergeable(_pr), do: "unknown"

  # A commit's check runs (the latest of each) and commit statuses. A run GitHub counts as passed (success, neutral,
  # skipped) passed, and the skipped ones are counted again on their own; one that ended any other way failed, the
  # rest still run. Nil where it has none, or they cannot be read.
  defp check_counts(token, owner, name, sha) when is_binary(sha) do
    commit = "/repos/#{seg(owner)}/#{seg(name)}/commits/#{seg(sha)}"

    with {:ok, %{"check_runs" => runs}} when is_list(runs) <-
           get(token, commit <> "/check-runs", per_page: @page),
         {:ok, %{"statuses" => statuses}} when is_list(statuses) <-
           get(token, commit <> "/status", per_page: @page) do
      outcomes = Enum.map(runs, &run_outcome/1) ++ Enum.map(statuses, &status_outcome/1)

      if outcomes == [] do
        nil
      else
        %{
          passed: Enum.count(outcomes, &(&1 == :passed)),
          failed: Enum.count(outcomes, &(&1 == :failed)),
          skipped: Enum.count(runs, &match?(%{"conclusion" => "skipped"}, &1)),
          total: length(outcomes)
        }
      end
    else
      _ -> nil
    end
  end

  defp check_counts(_token, _owner, _name, _sha), do: nil

  defp run_outcome(%{"conclusion" => c}) when c in ["success", "neutral", "skipped"], do: :passed
  defp run_outcome(%{"conclusion" => c}) when is_binary(c) and c != "", do: :failed
  defp run_outcome(_run), do: :pending

  defp status_outcome(%{"state" => "success"}), do: :passed
  defp status_outcome(%{"state" => state}) when state in ["failure", "error"], do: :failed
  defp status_outcome(_status), do: :pending

  # The branch moved past the merged pull request's last commit: there is work it does not have.
  defp new_commits?(token, owner, name, branch, head) when is_binary(head) do
    case get(token, "/repos/#{seg(owner)}/#{seg(name)}/branches/#{seg(branch)}", []) do
      {:ok, %{"commit" => %{"sha" => sha}}} when is_binary(sha) -> sha != head
      _ -> false
    end
  end

  defp new_commits?(_token, _owner, _name, _branch, _head), do: false

  @doc """
  Where pull request `number` stands and its branches: `{:ok, %{state, head_ref, head_repo, base_ref}}`, `head_repo`
  the `owner/name` its head branch is in (nil where that repository is gone), or `{:error, :not_found}`.
  """
  def pull_request_refs(token, owner, name, number) do
    case get(token, "#{pulls(owner, name)}/#{seg(number)}", []) do
      {:ok, %{"head" => %{"ref" => head}, "base" => %{"ref" => base}} = pr}
      when is_binary(head) and is_binary(base) ->
        {:ok,
         %{
           state: pull_request_state(pr),
           head_ref: head,
           head_repo: get_in(pr, ["head", "repo", "full_name"]),
           base_ref: base
         }}

      {:error, {:github, 404}} ->
        {:error, :not_found}

      {:ok, _} ->
        {:error, :github_unexpected}

      error ->
        error
    end
  end

  @doc """
  Opens a pull request of `head` into `base`: `{:ok, %{url, number, title}}`, or `{:error, {:github, status,
  message}}` with what GitHub says (no commits between them, one open already, …).
  """
  def create_pull_request(token, owner, name, %{} = pr) do
    body = Map.take(pr, ["head", "base", "title", "body", "draft"])

    case send_json(:post, token, pulls(owner, name), body) do
      {:ok, %{"html_url" => url, "number" => number} = made} when is_binary(url) ->
        {:ok, %{url: url, number: number, title: made["title"]}}

      {:ok, _} ->
        {:error, :github_unexpected}

      error ->
        error
    end
  end

  @doc """
  Commits `changes` onto commit `base_sha` of repository `owner/name` as one new
  commit on the new branch `branch`, for a pull request into branch `base_ref`,
  through the Git Data API. It reads `base_sha`, then checks that `base_ref` is
  a branch (`{:error, :base_ref_not_branch}`: no branch is made for a pull
  request that cannot open). Then it makes a blob for each
  written file, a tree on `base_sha`'s tree with those files and a `sha: nil`
  entry for each deleted path, the commit (its author is the token's account),
  then the ref. An existing branch is never moved: `{:error, :branch_exists}`.

  `changes` is `%{write: [{path, content, mode}], delete: [{path, mode}]}`.
  Answers `{:ok, commit_sha}`, `{:error, :not_found}` when the token does
  not reach the repository or `base_sha`, or `{:error, :write_forbidden}` when
  the token's account may read it but not write to it.
  """
  def create_branch_commit(token, owner, name, base_ref, base_sha, branch, changes, message) do
    git = "/repos/#{seg(owner)}/#{seg(name)}/git"
    %{write: write, delete: delete} = changes

    deletions =
      Enum.map(delete, fn {path, mode} ->
        %{"path" => path, "mode" => mode, "type" => "blob", "sha" => nil}
      end)

    # Both reads come before any write. The commit first: a repository the
    # token does not reach answers 404 to both, and is `:not_found`.
    with {:ok, %{"tree" => %{"sha" => base_tree}}} <-
           get(token, "#{git}/commits/#{seg(base_sha)}", []),
         :ok <- branch_ref(token, git, base_ref),
         {:ok, blobs} <- push_blobs(token, git, write),
         {:ok, %{"sha" => tree}} <-
           send_json(:post, token, "#{git}/trees", %{
             "base_tree" => base_tree,
             "tree" => blobs ++ deletions
           }),
         {:ok, %{"sha" => commit}} <-
           send_json(:post, token, "#{git}/commits", %{
             "message" => message,
             "tree" => tree,
             "parents" => [base_sha]
           }),
         {:ok, _ref} <- new_branch(token, git, branch, commit) do
      {:ok, commit}
    else
      {:ok, _} -> {:error, :github_unexpected}
      {:error, {:github, 404}} -> {:error, :not_found}
      {:error, {:github, status}} when status in [409, 422] -> {:error, :not_found}
      {:error, {:github, 404, _message}} -> {:error, :not_found}
      {:error, {:github, 403}} -> {:error, :write_forbidden}
      {:error, {:github, 403, _message}} -> {:error, :write_forbidden}
      error -> error
    end
  end

  # `GET /git/ref/heads/<name>` answers only an exact branch.
  defp branch_ref(token, git, ref) when is_binary(ref) and ref != "" do
    case get(
           token,
           "#{git}/ref/heads/#{path_segs(String.replace_prefix(ref, "refs/heads/", ""))}",
           []
         ) do
      {:ok, %{"ref" => "refs/heads/" <> _}} -> :ok
      {:ok, _other} -> {:error, :base_ref_not_branch}
      {:error, {:github, 404}} -> {:error, :base_ref_not_branch}
      error -> error
    end
  end

  defp branch_ref(_token, _git, _ref), do: {:error, :base_ref_not_branch}

  defp push_blobs(token, git, files) do
    Enum.reduce_while(files, {:ok, []}, fn {path, content, mode}, {:ok, entries} ->
      case send_json(:post, token, "#{git}/blobs", %{
             "content" => Base.encode64(content),
             "encoding" => "base64"
           }) do
        {:ok, %{"sha" => sha}} ->
          {:cont,
           {:ok, [%{"path" => path, "mode" => mode, "type" => "blob", "sha" => sha} | entries]}}

        {:ok, _} ->
          {:halt, {:error, :github_unexpected}}

        error ->
          {:halt, error}
      end
    end)
    |> case do
      {:ok, entries} -> {:ok, Enum.reverse(entries)}
      error -> error
    end
  end

  # `POST /git/refs` makes a ref and never moves one: GitHub answers 422
  # `Reference already exists` for a taken name.
  defp new_branch(token, git, branch, commit) do
    case send_json(:post, token, "#{git}/refs", %{
           "ref" => "refs/heads/" <> branch,
           "sha" => commit
         }) do
      {:error, {:github, 422, message}} = error ->
        if String.contains?(String.downcase(message), "already exists"),
          do: {:error, :branch_exists},
          else: error

      result ->
        result
    end
  end

  @doc "Changes pull request `number`'s `title` and `body`, those given."
  def update_pull_request(token, owner, name, number, %{} = changes) do
    case send_json(
           :patch,
           token,
           "#{pulls(owner, name)}/#{number}",
           Map.take(changes, ["title", "body"])
         ) do
      {:ok, %{"number" => _}} -> :ok
      {:ok, _} -> {:error, :github_unexpected}
      error -> error
    end
  end

  @ready_for_review """
  mutation($id: ID!) {
    markPullRequestReadyForReview(input: {pullRequestId: $id}) { pullRequest { isDraft } }
  }
  """

  @doc "Marks draft pull request `number` ready for review: GitHub does it in GraphQL only."
  def ready_for_review(token, owner, name, number) do
    with {:ok, %{"node_id" => id}} when is_binary(id) <-
           get(token, "#{pulls(owner, name)}/#{number}", []),
         {:ok, %{"data" => %{"markPullRequestReadyForReview" => %{}}}} <-
           send_json(:post, token, "/graphql", %{
             "query" => @ready_for_review,
             "variables" => %{"id" => id}
           }) do
      :ok
    else
      {:ok, %{"errors" => [%{"message" => message} | _]}} -> {:error, {:github, 422, message}}
      {:ok, _} -> {:error, :github_unexpected}
      error -> error
    end
  end

  @doc """
  How the repository lets pull requests merge, the first it allows of squash, merge commit and rebase; a merge
  commit where it does not say.
  """
  def merge_method(token, owner, name) do
    case get(token, "/repos/#{seg(owner)}/#{seg(name)}", []) do
      {:ok, %{} = repo} ->
        {:ok,
         cond do
           repo["allow_squash_merge"] == true -> "squash"
           repo["allow_merge_commit"] == true -> "merge"
           repo["allow_rebase_merge"] == true -> "rebase"
           true -> "merge"
         end}

      {:error, {:github, 404}} ->
        {:error, :not_found}

      error ->
        error
    end
  end

  @doc """
  Merges pull request `number` by `method`, only while its head is at `sha`: GitHub refuses it once the branch moved.
  GitHub's refusal (checks, reviews, conflicts, a moved head) comes back as it says it.
  """
  def merge_pull_request(token, owner, name, number, method, sha) do
    case send_json(:put, token, "#{pulls(owner, name)}/#{number}/merge", %{
           "merge_method" => method,
           "sha" => sha
         }) do
      {:ok, %{"merged" => true}} -> :ok
      {:ok, %{"message" => message}} when is_binary(message) -> {:error, {:github, 405, message}}
      {:ok, _} -> {:error, :github_unexpected}
      error -> error
    end
  end

  @doc """
  Whether commit `sha` is on `branch` (the branch's head or one of its ancestors): `:ok`, or
  `{:error, :commit_not_on_branch}`. One compare read.
  """
  def commit_on_branch(token, owner, name, sha, branch) do
    path = "/repos/#{seg(owner)}/#{seg(name)}/compare/#{seg(sha)}...#{seg(branch)}"

    case get(token, path, per_page: 1) do
      {:ok, %{"status" => status}} when status in ["ahead", "identical"] -> :ok
      {:ok, %{"status" => _diverged_or_behind}} -> {:error, :commit_not_on_branch}
      {:error, {:github, status}} when status in [404, 422] -> {:error, :commit_not_on_branch}
      {:ok, _} -> {:error, :github_unexpected}
      error -> error
    end
  end

  @doc """
  Makes repository `owner/name`, private, from the template repository `template` (`"owner/name"`), with only its
  default branch: `{:ok, %{owner, name, default_branch}}`. `owner` is the token's account.
  """
  def generate_from_template(token, template, owner, name) do
    with [template_owner, template_name] <- String.split(template, "/", parts: 2),
         {:ok, %{"name" => made, "owner" => %{"login" => login}} = repo} <-
           send_json(
             :post,
             token,
             "/repos/#{seg(template_owner)}/#{seg(template_name)}/generate",
             %{
               "owner" => owner,
               "name" => name,
               "private" => true,
               "include_all_branches" => false
             }
           ) do
      {:ok, %{owner: login, name: made, default_branch: repo["default_branch"] || "main"}}
    else
      {:ok, _} -> {:error, :github_unexpected}
      [_] -> {:error, :invalid_template}
      error -> error
    end
  end

  @doc "Whether `path` exists in the repository at its default branch: `:ok` or `{:error, :not_found}`."
  def file_exists(token, owner, name, path) do
    case get(token, "/repos/#{seg(owner)}/#{seg(name)}/contents/#{path_segs(path)}", []) do
      {:ok, %{"type" => "file"}} -> :ok
      {:ok, _} -> {:error, :not_found}
      {:error, {:github, 404}} -> {:error, :not_found}
      error -> error
    end
  end

  @doc """
  The commit `ref` (a branch, a tag or a commit sha) of repository
  `owner/name` names now: `{:ok, sha}` with its full 40-character sha, or
  `{:error, :not_found}` when the repository or the ref is not one the token
  reaches.
  """
  def resolve_ref_sha(token, owner, name, ref) when is_binary(ref) and ref != "" do
    [
      method: :get,
      url: @api <> "/repos/#{seg(owner)}/#{seg(name)}/commits/#{seg(ref)}",
      auth: {:bearer, token},
      headers: [
        {"user-agent", "Comma"},
        {"accept", "application/vnd.github.sha"},
        {"x-github-api-version", "2022-11-28"}
      ],
      decode_body: false,
      retry: false,
      redirect: false,
      receive_timeout: @timeout_ms,
      pool_timeout: @timeout_ms,
      connect_options: [timeout: @timeout_ms]
    ]
    |> Keyword.merge(SystemsRuntime.get_env(:salix_web, :github_http_options, []))
    |> Req.request()
    |> case do
      {:ok, %Req.Response{status: 200, body: body}} when is_binary(body) ->
        sha = body |> String.trim() |> String.downcase()

        if Regex.match?(~r/\A[0-9a-f]{40}\z/, sha),
          do: {:ok, sha},
          else: {:error, :github_unexpected}

      {:ok, %Req.Response{status: 401}} ->
        refused(token)

      {:ok, %Req.Response{status: status}} when status in [404, 409, 422] ->
        {:error, :not_found}

      {:ok, %Req.Response{status: status}} ->
        {:error, {:github, status}}

      {:error, reason} ->
        Logger.warning("github: ref resolve failed: #{Exception.message(reason)}")
        {:error, :github_unavailable}
    end
  end

  def resolve_ref_sha(_token, _owner, _name, _ref), do: {:error, :not_found}

  @tarball_max_bytes 50 * 1024 * 1024
  @tarball_receive_ms 60_000
  @tarball_hosts ["codeload.github.com"]

  @doc """
  Streams the gzipped tarball of repository `owner/name` at commit `sha` into
  `sink`, a chunk at a time, without holding the archive: `sink` is
  `{acc, fun}`, and `fun.(chunk, acc)` answers `{:ok, acc}` to go on or
  `{:error, reason}` (or `{:error, reason, acc}`) to stop. GitHub answers the API request with a
  short-lived download link on `codeload.github.com`, which is read without
  the token.

  Answers `{:ok, acc, bytes}`, or `{:error, reason, acc}` with the last
  accumulator so the caller can discard what `fun` stored: `:too_large`
  once the archive passes `max_bytes` (default #{div(@tarball_max_bytes, 1024 * 1024)} MiB), and the
  download stops there.
  """
  def download_tarball(token, owner, name, sha, {acc, fun}, opts \\ [])
      when is_function(fun, 2) do
    max_bytes = Keyword.get(opts, :max_bytes, @tarball_max_bytes)

    if Regex.match?(~r/\A[0-9a-f]{40}\z/, sha || "") do
      case tarball_link(token, owner, name, sha) do
        {:ok, url} -> stream_tarball(url, acc, fun, max_bytes)
        {:error, reason} -> {:error, reason, acc}
      end
    else
      {:error, :not_found, acc}
    end
  end

  defp tarball_link(token, owner, name, sha) do
    [
      method: :get,
      url: @api <> "/repos/#{seg(owner)}/#{seg(name)}/tarball/#{sha}",
      auth: {:bearer, token},
      headers: [
        {"user-agent", "Comma"},
        {"accept", "application/vnd.github+json"},
        {"x-github-api-version", "2022-11-28"}
      ],
      decode_body: false,
      retry: false,
      redirect: false,
      receive_timeout: @timeout_ms,
      pool_timeout: @timeout_ms,
      connect_options: [timeout: @timeout_ms]
    ]
    |> Keyword.merge(SystemsRuntime.get_env(:salix_web, :github_http_options, []))
    |> Req.request()
    |> case do
      {:ok, %Req.Response{status: status} = response} when status in [301, 302, 303, 307] ->
        case Req.Response.get_header(response, "location") do
          [location | _] -> tarball_location(location)
          [] -> {:error, :github_unexpected}
        end

      {:ok, %Req.Response{status: 401}} ->
        refused(token)

      {:ok, %Req.Response{status: status}} when status in [404, 409, 422] ->
        {:error, :not_found}

      {:ok, %Req.Response{status: status}} ->
        {:error, {:github, status}}

      {:error, reason} ->
        Logger.warning("github: tarball link failed: #{Exception.message(reason)}")
        {:error, :github_unavailable}
    end
  end

  # Only GitHub's own download host is followed: the link carries its own
  # short-lived grant, so no token goes with it.
  defp tarball_location(location) do
    case URI.parse(location) do
      %URI{scheme: "https", host: host} when host in @tarball_hosts -> {:ok, location}
      _other -> {:error, :github_unexpected}
    end
  end

  defp stream_tarball(url, acc, fun, max_bytes) do
    into = fn {:data, chunk}, {req, resp} ->
      state = Req.Response.get_private(resp, :tarball, {:ok, acc, 0})

      case tarball_chunk(state, resp.status, chunk, fun, max_bytes) do
        {:ok, _acc, _size} = state ->
          {:cont, {req, Req.Response.put_private(resp, :tarball, state)}}

        {:error, _reason, _acc} = state ->
          {:halt, {req, Req.Response.put_private(resp, :tarball, state)}}
      end
    end

    [
      method: :get,
      url: url,
      headers: [{"user-agent", "Comma"}],
      into: into,
      retry: false,
      redirect: false,
      compressed: false,
      decode_body: false,
      receive_timeout: @tarball_receive_ms,
      pool_timeout: @timeout_ms,
      connect_options: [timeout: @timeout_ms]
    ]
    |> Keyword.merge(SystemsRuntime.get_env(:salix_web, :github_http_options, []))
    |> Req.request()
    |> case do
      {:ok, %Req.Response{status: 200} = response} ->
        Req.Response.get_private(response, :tarball, {:ok, acc, 0})

      {:ok, %Req.Response{status: status} = response} ->
        case Req.Response.get_private(response, :tarball, {:ok, acc, 0}) do
          {:error, _reason, _acc} = error -> error
          {:ok, acc, _size} -> {:error, tarball_status(status), acc}
        end

      {:error, reason} ->
        Logger.warning("github: tarball download failed: #{Exception.message(reason)}")
        {:error, :github_unavailable, acc}
    end
  end

  defp tarball_status(status) when status in [404, 410], do: :not_found
  defp tarball_status(status), do: {:github, status}

  # A refused download's body is not the archive: it is dropped.
  defp tarball_chunk(state, status, _chunk, _fun, _max_bytes) when status != 200, do: state

  defp tarball_chunk({:ok, acc, size}, 200, chunk, fun, max_bytes) do
    size = size + byte_size(chunk)

    if size > max_bytes do
      {:error, :too_large, acc}
    else
      case fun.(chunk, acc) do
        {:ok, acc} -> {:ok, acc, size}
        {:error, reason, acc} -> {:error, reason, acc}
        {:error, reason} -> {:error, reason, acc}
      end
    end
  end

  defp tarball_chunk(state, _status, _chunk, _fun, _max_bytes), do: state

  @max_push_files 500
  @max_push_bytes 20 * 1024 * 1024

  @doc """
  Makes a private repository `name` in the token's account and commits `files` (`[{path, content, executable?}]`,
  at most #{@max_push_files} files and 20 MiB) as one commit on branch `main`, its default branch, through the Git
  Data API (blobs, tree, commit, ref): `{:ok, %{owner, name, default_branch: "main"}}`.
  """
  def create_repo_with_files(token, name, files, message) when is_list(files) do
    total = files |> Enum.map(fn {_path, content, _exec} -> byte_size(content) end) |> Enum.sum()

    cond do
      length(files) > @max_push_files ->
        {:error, {:too_large, "the source has more than #{@max_push_files} files"}}

      total > @max_push_bytes ->
        {:error, {:too_large, "the source is larger than 20 MiB"}}

      true ->
        with {:ok, %{"name" => made, "owner" => %{"login" => owner}} = repo} <-
               send_json(:post, token, "/user/repos", %{
                 "name" => name,
                 "private" => true,
                 "auto_init" => true
               }),
             default = repo["default_branch"] || "main",
             git = "/repos/#{seg(owner)}/#{seg(made)}/git",
             {:ok, %{"object" => %{"sha" => parent}}} <-
               get(token, "#{git}/ref/heads/#{seg(default)}", []),
             {:ok, tree} <- push_tree(token, git, files),
             {:ok, %{"sha" => commit}} <-
               send_json(:post, token, "#{git}/commits", %{
                 "message" => message,
                 "tree" => tree,
                 "parents" => [parent]
               }),
             :ok <- point_main(token, owner, made, git, default, commit) do
          {:ok, %{owner: owner, name: made, default_branch: "main"}}
        else
          {:ok, _} -> {:error, :github_unexpected}
          error -> error
        end
    end
  end

  defp push_tree(token, git, files) do
    files
    |> Enum.reduce_while({:ok, []}, fn {path, content, executable?}, {:ok, entries} ->
      case send_json(:post, token, "#{git}/blobs", %{
             "content" => Base.encode64(content),
             "encoding" => "base64"
           }) do
        {:ok, %{"sha" => sha}} ->
          mode = if executable?, do: "100755", else: "100644"

          {:cont,
           {:ok, [%{"path" => path, "mode" => mode, "type" => "blob", "sha" => sha} | entries]}}

        {:ok, _} ->
          {:halt, {:error, :github_unexpected}}

        error ->
          {:halt, error}
      end
    end)
    |> case do
      {:ok, entries} ->
        case send_json(:post, token, "#{git}/trees", %{"tree" => Enum.reverse(entries)}) do
          {:ok, %{"sha" => tree}} -> {:ok, tree}
          {:ok, _} -> {:error, :github_unexpected}
          error -> error
        end

      error ->
        error
    end
  end

  # The commit goes on `main`, the repository's default branch: where the account names another default, `main` is
  # made and becomes the default.
  defp point_main(token, _owner, _name, git, "main", commit) do
    case send_json(:patch, token, "#{git}/refs/heads/main", %{"sha" => commit, "force" => true}) do
      {:ok, _} -> :ok
      error -> error
    end
  end

  defp point_main(token, owner, name, git, _other, commit) do
    with {:ok, _} <-
           send_json(:post, token, "#{git}/refs", %{"ref" => "refs/heads/main", "sha" => commit}),
         {:ok, _} <-
           send_json(:patch, token, "/repos/#{seg(owner)}/#{seg(name)}", %{
             "default_branch" => "main"
           }) do
      :ok
    end
  end

  defp path_segs(path), do: path |> String.split("/") |> Enum.map_join("/", &seg/1)

  defp pulls(owner, name), do: "/repos/#{seg(owner)}/#{seg(name)}/pulls"

  defp get(token, path, params) do
    [
      method: :get,
      url: @api <> path,
      params: params,
      auth: {:bearer, token},
      headers: [
        {"user-agent", "Comma"},
        {"accept", "application/vnd.github+json"},
        {"x-github-api-version", "2022-11-28"}
      ],
      retry: false,
      redirect: false,
      receive_timeout: @timeout_ms,
      pool_timeout: @timeout_ms,
      connect_options: [timeout: @timeout_ms]
    ]
    |> Keyword.merge(SystemsRuntime.get_env(:salix_web, :github_http_options, []))
    |> Req.request()
    |> case do
      {:ok, %Req.Response{status: 200, body: body}} ->
        {:ok, body}

      {:ok, %Req.Response{status: 401}} ->
        refused(token)

      {:ok, %Req.Response{status: status}} ->
        {:error, {:github, status}}

      {:error, reason} ->
        Logger.warning("github: GET failed: #{Exception.message(reason)}")
        {:error, :github_unavailable}
    end
  end

  # A write: its answer on 200 or 201, else what GitHub says went wrong (`{:github, status, message}`).
  defp send_json(method, token, path, body) do
    [
      method: method,
      url: @api <> path,
      json: body,
      auth: {:bearer, token},
      headers: [
        {"user-agent", "Comma"},
        {"accept", "application/vnd.github+json"},
        {"x-github-api-version", "2022-11-28"}
      ],
      retry: false,
      redirect: false,
      receive_timeout: @timeout_ms,
      pool_timeout: @timeout_ms,
      connect_options: [timeout: @timeout_ms]
    ]
    |> Keyword.merge(SystemsRuntime.get_env(:salix_web, :github_http_options, []))
    |> Req.request()
    |> case do
      {:ok, %Req.Response{status: status, body: body}} when status in [200, 201] ->
        {:ok, body}

      {:ok, %Req.Response{status: 401}} ->
        refused(token)

      {:ok, %Req.Response{status: status, body: body}} ->
        {:error, {:github, status, github_message(body)}}

      {:error, reason} ->
        Logger.warning("github: #{method} failed: #{Exception.message(reason)}")
        {:error, :github_unavailable}
    end
  end

  # GitHub's own words for a refused write: its message, and the first of the errors it lists.
  defp github_message(%{"message" => message} = body) when is_binary(message) do
    case body["errors"] do
      [%{"message" => detail} | _] when is_binary(detail) -> message <> ": " <> detail
      _ -> message
    end
  end

  defp github_message(_body), do: "GitHub refused the change"

  defp seg(value), do: URI.encode(to_string(value), &URI.char_unreserved?/1)
end
