defmodule CommaWeb.CollaborationRepoSnapshots do
  @moduledoc """
  Read-only GitHub repository snapshots in a Team Workspace's Task together.

    * `POST /v1/comma/collaborations/:group_id/:task_id/repo-snapshots`
      `{owner, repo, ref}`: the host or an active member imports repository
      `owner/repo` at `ref` (a branch, a tag or a commit sha) with the GitHub
      account of their own Team Workspace (`Comma.Collaborations.team_import_scope/5`),
      never the host's or another member's. The ref is resolved to its commit
      (`base_sha`), and GitHub's tarball of that commit streams into the Task's
      read-only imports folder (`SalixAgent.CollaborationPolicy.imports_folder/1`)
      as `repo-<owner>__<repo>.tar.gz`, at most 50 MiB, beside
      `repo-<owner>__<repo>.json` (`provider`, `owner`, `repo`, `ref`,
      `base_sha`, `size_bytes`, `sha256`, `imported_by`, `imported_at`). The
      importer's Message in the Task says so to everyone in it, its Worker
      included. Importing the same repository again replaces the snapshot,
      with the account of the person who imports it now. Answers `201` with
      the metadata.
    * `DELETE …/repo-snapshots/:slug` (`<owner>__<repo>`): the person who
      imported the snapshot, or the host, removes both files.
    * `POST …/repo-snapshots/:slug/pr-preview` `{changes_path, deleted_path?,
      base_sha}`: the change a sandbox returned to the Task's folder, as a
      diff against the snapshot, with its `proposal_sha256`
      (`CommaWeb.RepoSnapshotProposal`). The server computes it from the
      snapshot's tarball and the sandbox's files, never from a patch.
    * `POST …/repo-snapshots/:slug/pull-requests` `{changes_path,
      deleted_path?, base_sha, proposal_sha256, branch, title, body?}`: the
      person opens a pull request of that change with their own GitHub account,
      never the host's or the importer's. The proposal is built again; a hash
      other than the one previewed is `409` `proposal_changed` before anything
      goes to GitHub. The change becomes one commit on `base_sha` on the new
      branch `branch` (`409` `branch_exists` when it is taken: nothing is
      force-pushed), the pull request goes into the snapshot's `ref` (`422`
      `base_ref_not_branch` when it is no branch), and the
      person's own Message in the Task links it.

  The Worker reads the snapshot and passes it to a repository-less sandbox
  sub-task (`files`), which unpacks it; that sandbox gets no GitHub account.
  To choose a repository and a branch, the client lists them with the
  person's own Workspace's routes (`CommaWeb.Coding.Endpoints`).

  Answers `404` to anyone who cannot reach the Task, `403` for a personal
  Workspace's Task, a person with no Team Workspace of its organization, or a
  removal by someone else, `409` `task_closed` for an import into a Task that
  is cancelled, archived or deleted (a removal still works there), and `409`
  `github_not_connected` (or
  `github_reauthorization_required`) when the person's own Workspace has no
  usable GitHub connection.
  """

  import Plug.Conn

  require Logger

  alias CommaWeb.RepoSnapshotProposal, as: Proposal
  alias SalixAgent.{CollaborationPolicy, Workspace}
  alias SalixStore.Blob

  @max_bytes 50 * 1024 * 1024
  @owner ~r/\A[A-Za-z0-9](?:[A-Za-z0-9-]{0,38})\z/
  @name ~r/\A[A-Za-z0-9._-]{1,100}\z/
  @ref_bytes 255
  @sha ~r/\A[0-9a-f]{40}\z/
  @title_bytes 256
  @body_bytes 65_536

  @doc "The most bytes one snapshot's tarball holds."
  def max_bytes, do: @max_bytes

  def import(conn, group_id, task_id) do
    run(conn, fn user, session ->
      body = body(conn)

      with {:ok, owner, name, ref} <- params(body),
           {:ok, scope} <-
             Comma.Collaborations.team_import_scope(user, session, group_id, task_id),
           {:ok, worker} <- task_worker(scope.workspace, task_id),
           {:ok, %{token: token}} <-
             github().token(scope.importer["salix_tenant_id"], scope.importer["salix_group_id"]),
           {:ok, sha} <- resolve(token, owner, name, ref),
           key = import_key(),
           {:ok, blob} <- download(worker, token, owner, name, sha),
           # Someone removed from the Task while it downloaded writes nothing.
           {:ok, _scope} <-
             Comma.Collaborations.team_import_scope(user, session, group_id, task_id),
           slug = slug(owner, name),
           meta = metadata(owner, name, ref, sha, blob, user),
           {:ok, _file} <- write_snapshot(worker, task_id, slug, blob, meta, key) do
        announce(user, session, scope, group_id, task_id, imported_text(meta, task_id, slug))
        {:ok, 201, Map.put(meta, "path", tarball_path(task_id, slug))}
      end
    end)
  end

  def remove(conn, group_id, task_id, slug) do
    run(conn, fn user, session ->
      with {:ok, slug} <- valid_slug(slug),
           {:ok, scope} <-
             Comma.Collaborations.team_import_scope(user, session, group_id, task_id,
               require_open: false
             ),
           {:ok, worker} <- task_worker(scope.workspace, task_id),
           {:ok, meta} <- read_metadata(worker, task_id, slug),
           :ok <- may_remove(scope, meta, user),
           :ok <- delete_files(worker, task_id, slug) do
        announce(user, session, scope, group_id, task_id, removed_text(meta))
        {:ok, 200, %{"removed" => true}}
      end
    end)
  end

  @doc false
  def preview(conn, group_id, task_id, slug) do
    run(conn, fn user, session ->
      body = body(conn)

      with {:ok, slug} <- valid_slug(slug),
           {:ok, source} <- source_params(body),
           {:ok, scope} <-
             Comma.Collaborations.team_import_scope(user, session, group_id, task_id),
           {:ok, worker} <- task_worker(scope.workspace, task_id),
           {:ok, meta} <- read_metadata(worker, task_id, slug),
           {:ok, proposal} <- Proposal.build(worker, source(task_id, slug, meta, source)) do
        {:ok, 200, Map.merge(snapshot_fields(slug, meta), Proposal.preview(proposal))}
      end
    end)
  end

  @doc false
  def open_pull_request(conn, group_id, task_id, slug) do
    run(conn, fn user, session ->
      body = body(conn)

      with {:ok, slug} <- valid_slug(slug),
           {:ok, source} <- source_params(body),
           {:ok, pr} <- pull_request_params(body),
           {:ok, scope} <-
             Comma.Collaborations.team_import_scope(user, session, group_id, task_id),
           {:ok, worker} <- task_worker(scope.workspace, task_id),
           # The person's own GitHub account, never the host's or the importer's.
           {:ok, %{token: token}} <-
             github().token(scope.importer["salix_tenant_id"], scope.importer["salix_group_id"]),
           {:ok, meta} <- read_metadata(worker, task_id, slug),
           :ok <- not_base_branch(pr.branch, meta),
           {:ok, proposal} <- Proposal.build(worker, source(task_id, slug, meta, source)),
           :ok <- same_proposal(proposal, pr.proposal_sha256),
           {:ok, commit} <- branch_commit(token, meta, pr, proposal),
           {:ok, made} <- open_pr(token, meta, pr) do
        result = %{
          "pr_url" => made.url,
          "pr_number" => made.number,
          "branch" => pr.branch,
          "commit_sha" => commit
        }

        announce(user, session, scope, group_id, task_id, opened_text(meta, result))
        {:ok, 201, result}
      end
    end)
  end

  defp branch_commit(token, meta, pr, proposal) do
    case github().create_branch_commit(
           token,
           meta["owner"],
           meta["repo"],
           meta["ref"],
           meta["base_sha"],
           pr.branch,
           Proposal.tree_changes(proposal),
           commit_message(pr)
         ) do
      {:error, :not_found} -> {:error, :repository_not_found}
      {:error, :write_forbidden} -> {:error, :github_write_forbidden}
      result -> result
    end
  end

  defp open_pr(token, meta, pr) do
    case github().create_pull_request(token, meta["owner"], meta["repo"], %{
           "head" => pr.branch,
           "base" => meta["ref"],
           "title" => pr.title,
           "body" => pr.body
         }) do
      {:ok, %{url: _, number: _} = made} -> {:ok, made}
      {:error, reason} -> {:error, {:pull_request_failed, pr.branch, reason}}
    end
  end

  defp same_proposal(%{hash: hash}, hash), do: :ok
  defp same_proposal(_proposal, _sent), do: {:error, {:conflict, "proposal_changed"}}

  defp not_base_branch(branch, %{"ref" => ref}) when is_binary(ref) do
    if String.downcase(branch) == String.downcase(String.replace_prefix(ref, "refs/heads/", "")),
      do: {:error, {:bad_request, "branch is the pull request's base"}},
      else: :ok
  end

  defp not_base_branch(_branch, _meta), do: :ok

  defp commit_message(%{title: title, body: body}) when body in [nil, ""], do: title
  defp commit_message(%{title: title, body: body}), do: title <> "\n\n" <> body

  defp source(task_id, slug, meta, source) do
    Map.merge(source, %{tarball: tarball_path(task_id, slug), meta: meta, slug: slug})
  end

  defp snapshot_fields(slug, meta) do
    %{
      "slug" => slug,
      "owner" => meta["owner"],
      "repo" => meta["repo"],
      "base_ref" => meta["ref"],
      "base_sha" => meta["base_sha"]
    }
  end

  # The tarball, then its metadata; metadata that cannot be written takes the
  # tarball with it, so no tarball stands without the metadata that names it.
  defp write_snapshot(worker, task_id, slug, blob, meta, key) do
    tarball = tarball_path(task_id, slug)

    with {:ok, _file} <- Workspace.write_prepared(worker, tarball, blob, idempotency_key: key) do
      case Workspace.write(worker, metadata_path(task_id, slug), Jason.encode!(meta),
             idempotency_key: key
           ) do
        {:ok, _file} = ok ->
          ok

        {:error, _reason} = error ->
          Workspace.delete(worker, tarball, idempotency_key: key <> "-undo")
          error
      end
    end
  end

  # The tarball first: metadata without its tarball can still be removed again.
  defp delete_files(worker, task_id, slug) do
    key = import_key()

    Enum.reduce_while([tarball_path(task_id, slug), metadata_path(task_id, slug)], :ok, fn
      path, :ok ->
        case Workspace.delete(worker, path, idempotency_key: key) do
          {:ok, _} -> {:cont, :ok}
          {:error, :not_found} -> {:cont, :ok}
          {:error, _reason} = error -> {:halt, error}
        end
    end)
  end

  # --- Input

  defp params(%{"owner" => owner, "repo" => name, "ref" => ref})
       when is_binary(owner) and is_binary(name) and is_binary(ref) do
    ref = String.trim(ref)

    cond do
      not Regex.match?(@owner, owner) ->
        {:error, {:bad_request, "owner is not a GitHub account name"}}

      not Regex.match?(@name, name) or name in [".", ".."] ->
        {:error, {:bad_request, "repo is not a GitHub repository name"}}

      ref == "" or byte_size(ref) > @ref_bytes or not String.valid?(ref) or
        String.match?(ref, ~r/[\x00-\x20\x7f~^:?*\[\\]/u) or String.contains?(ref, "..") ->
        {:error, {:bad_request, "ref is not a branch, tag or commit"}}

      true ->
        {:ok, owner, name, ref}
    end
  end

  defp params(_body), do: {:error, {:bad_request, "owner, repo and ref are required"}}

  # Files the sandbox returned to the Task's own folder, never its imports.
  defp source_params(%{"changes_path" => changes, "base_sha" => base} = body)
       when is_binary(changes) and is_binary(base) do
    deleted = body["deleted_path"]

    cond do
      not task_file?(changes) ->
        {:error, {:bad_request, "changes_path is not a file in the Task's folder"}}

      deleted not in [nil, ""] and not task_file?(deleted) ->
        {:error, {:bad_request, "deleted_path is not a file in the Task's folder"}}

      not Regex.match?(@sha, base) ->
        {:error, {:bad_request, "base_sha is not a commit sha"}}

      true ->
        {:ok,
         %{
           changes_path: changes,
           deleted_path: if(deleted in [nil, ""], do: nil, else: deleted),
           base_sha: base
         }}
    end
  end

  defp source_params(_body),
    do: {:error, {:bad_request, "changes_path and base_sha are required"}}

  defp task_file?(path) when is_binary(path) do
    String.starts_with?(path, CollaborationPolicy.task_root()) and byte_size(path) <= 4096 and
      String.valid?(path) and not String.match?(path, ~r/[\x00-\x1f\x7f\\]/) and
      Enum.all?(tl(String.split(path, "/")), &(&1 not in ["", ".", ".."])) and
      not CollaborationPolicy.import_path?(path)
  end

  defp task_file?(_path), do: false

  defp pull_request_params(body) do
    hash = body["proposal_sha256"]
    branch = body["branch"]
    title = if is_binary(body["title"]), do: String.trim(body["title"]), else: nil
    text = body["body"]

    cond do
      not (is_binary(hash) and Regex.match?(~r/\A[0-9a-f]{64}\z/, hash)) ->
        {:error, {:bad_request, "proposal_sha256 is required"}}

      not branch_name?(branch) ->
        {:error, {:bad_request, "branch is not a new branch name"}}

      title in [nil, ""] or byte_size(title) > @title_bytes or not String.valid?(title) ->
        {:error, {:bad_request, "title is required, at most #{@title_bytes} bytes"}}

      not (is_nil(text) or
               (is_binary(text) and byte_size(text) <= @body_bytes and String.valid?(text))) ->
        {:error, {:bad_request, "body is at most #{@body_bytes} bytes of text"}}

      true ->
        {:ok, %{proposal_sha256: hash, branch: branch, title: title, body: text}}
    end
  end

  # A branch name `git check-ref-format --branch` takes, in fewer characters.
  defp branch_name?(branch) when is_binary(branch) do
    byte_size(branch) in 1..200 and Regex.match?(~r/\A[A-Za-z0-9._\/-]+\z/, branch) and
      not String.starts_with?(branch, ["-", "/", "."]) and
      not String.ends_with?(branch, ["/", ".", ".lock"]) and
      not String.contains?(branch, ["..", "//", "/.", ".lock/"]) and
      branch != "HEAD" and not Regex.match?(@sha, branch)
  end

  defp branch_name?(_branch), do: false

  # GitHub names are case-insensitive, and an owner has no `_`: `<owner>__<repo>`
  # names one repository.
  defp slug(owner, name), do: String.downcase(owner) <> "__" <> String.downcase(name)

  defp valid_slug(slug) when is_binary(slug) do
    case String.split(slug, "__", parts: 2) do
      [owner, name] ->
        if Regex.match?(@owner, owner) and Regex.match?(@name, name) and name not in [".", ".."],
          do: {:ok, String.downcase(slug)},
          else: {:error, :not_found}

      _other ->
        {:error, :not_found}
    end
  end

  defp valid_slug(_slug), do: {:error, :not_found}

  defp tarball_path(task_id, slug),
    do: CollaborationPolicy.imports_folder(task_id) <> "repo-" <> slug <> ".tar.gz"

  defp metadata_path(task_id, slug),
    do: CollaborationPolicy.imports_folder(task_id) <> "repo-" <> slug <> ".json"

  # --- Storage

  # The tarball streams from GitHub into a prepared body, one chunk at a time:
  # nothing holds the whole archive. A body no write commits is left to the
  # prepared-blob sweeper.
  defp download(worker, token, owner, name, sha) do
    with {:ok, state} <- Blob.put_stream_init_prepared(worker) do
      step = fn chunk, state ->
        case Blob.put_stream_step(state, chunk) do
          {:ok, state} -> {:ok, state}
          {:error, reason, state} -> {:error, reason, state}
        end
      end

      case github().download_tarball(token, owner, name, sha, {state, step},
             max_bytes: @max_bytes
           ) do
        {:ok, state, _bytes} ->
          case Blob.put_stream_finish(state) do
            {:ok, blob} ->
              {:ok, blob}

            {:error, _reason} = error ->
              Blob.put_stream_abort(state)
              error
          end

        {:error, reason, state} ->
          Blob.put_stream_abort(state)
          {:error, if(reason == :not_found, do: :repository_not_found, else: reason)}
      end
    end
  end

  defp resolve(token, owner, name, ref) do
    case github().resolve_ref_sha(token, owner, name, ref) do
      {:error, :not_found} -> {:error, :repository_not_found}
      result -> result
    end
  end

  defp metadata(owner, name, ref, sha, blob, user) do
    %{
      "provider" => "github",
      "owner" => owner,
      "repo" => name,
      "ref" => ref,
      "base_sha" => sha,
      "size_bytes" => blob.size,
      # Provenance of the stored archive, as the store hashed it.
      "sha256" => blob.hash,
      "imported_by" => user["id"],
      "imported_at" =>
        SystemsClock.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()
    }
  end

  defp read_metadata(worker, task_id, slug) do
    with {:ok, body} <- Workspace.read(worker, metadata_path(task_id, slug)),
         {:ok, %{} = meta} <- Jason.decode(body) do
      {:ok, meta}
    else
      _ -> {:error, :not_found}
    end
  end

  defp may_remove(%{host?: true}, _meta, _user), do: :ok
  defp may_remove(_scope, %{"imported_by" => id}, %{"id" => id}) when is_binary(id), do: :ok
  defp may_remove(_scope, _meta, _user), do: {:error, :forbidden}

  # A Task together's own Worker: its workspace holds the Task's folder.
  defp task_worker(workspace, task_id) do
    case SalixIM.Conversations.get_group_conversation_record(
           workspace["default_group_id"],
           task_id
         ) do
      {:ok,
       %{
         "kind" => "agent_task",
         "metadata" => %{"collaboration" => %{}},
         "task_worker_agent_id" => worker
       }}
      when is_binary(worker) and worker != "" ->
        {:ok, worker}

      _other ->
        {:error, :not_found}
    end
  end

  defp import_key,
    do:
      "repo-snapshot-" <> Base.url_encode64(SystemsRuntime.Proc.random_bytes(12), padding: false)

  # --- Announcement

  # The person's own Message in the Task: everyone in it reads it, and its
  # Worker learns of the snapshot. The snapshot is kept whether or not it goes.
  defp announce(user, session, scope, group_id, task_id, text) do
    attrs = %{"content" => text, "client_request_id" => import_key()}

    result =
      if scope.host?,
        do: Comma.Conversations.send_message(user, session, group_id, task_id, attrs),
        else: Comma.Conversations.member_send_message(user, session, group_id, task_id, attrs)

    with {:error, reason} <- result do
      Logger.warning("repo snapshot announcement not sent reason=#{inspect(reason)}")
    end

    :ok
  end

  defp imported_text(meta, task_id, slug) do
    "Imported a read-only snapshot of GitHub repository #{meta["owner"]}/#{meta["repo"]} " <>
      "at #{unnamed(meta["ref"])} (commit #{String.slice(meta["base_sha"], 0, 12)}): " <>
      "#{tarball_path(task_id, slug)} with its details in #{metadata_path(task_id, slug)}."
  end

  defp opened_text(meta, result) do
    "Opened pull request ##{result["pr_number"]} on GitHub repository " <>
      "#{meta["owner"]}/#{meta["repo"]} from branch #{result["branch"]} " <>
      "(commit #{String.slice(result["commit_sha"], 0, 12)}): #{result["pr_url"]}"
  end

  # A ref is the importer's text in a host's or member's Message: an `@`
  # in it names no one (`SalixIM.ConversationActor.worker_named?/1`).
  defp unnamed(text), do: String.replace(to_string(text), "@", "＠")

  defp removed_text(meta),
    do:
      "Removed the snapshot of GitHub repository #{meta["owner"]}/#{meta["repo"]} " <>
        "(commit #{String.slice(to_string(meta["base_sha"]), 0, 12)})."

  # --- HTTP

  defp github, do: SalixWeb.CodingSandboxes.github()

  defp run(conn, fun) do
    case conn.assigns do
      %{comma_user: user, comma_session: session} when is_map(user) and is_map(session) ->
        case fun.(user, session) do
          {:ok, status, body} -> json(conn, status, body)
          {:error, reason} -> error(conn, reason)
        end

      _ ->
        json(conn, 401, %{error: "unauthorized"})
    end
  end

  defp error(conn, {:bad_request, message}), do: json(conn, 400, %{error: message})
  defp error(conn, {:conflict, code}), do: json(conn, 409, %{error: code})

  # The person's own GitHub account may read the repository but not push to it.
  defp error(conn, :github_write_forbidden),
    do: json(conn, 403, %{error: "github_write_forbidden"})

  # The snapshot's `ref` is a tag or a commit: no pull request goes into it.
  defp error(conn, :base_ref_not_branch), do: json(conn, 422, %{error: "base_ref_not_branch"})
  defp error(conn, :branch_exists), do: json(conn, 409, %{error: "branch_exists"})

  defp error(conn, :workflow_files_not_allowed),
    do: json(conn, 422, %{error: "workflow_files_not_allowed"})

  defp error(conn, {:invalid_changes, message}),
    do: json(conn, 422, %{error: "invalid_changes", message: message})

  defp error(conn, reason) when reason in [:no_changes, :changes_not_found],
    do: json(conn, 422, %{error: to_string(reason)})

  defp error(conn, :changes_too_large),
    do:
      json(conn, 413, %{
        error: "changes_too_large",
        limit_files: Proposal.max_change_files()
      })

  # The branch was made and stays: the person can open the pull request on GitHub.
  defp error(conn, {:pull_request_failed, branch, reason}) do
    body = %{error: "pull_request_failed", branch: branch}

    body =
      case reason do
        {:github, status, message} -> Map.merge(body, %{status: status, message: message})
        _other -> body
      end

    json(conn, 502, body)
  end

  defp error(conn, {:github, status, message}) when is_integer(status),
    do: json(conn, 502, %{error: "github_failed", status: status, message: message})

  defp error(conn, :forbidden), do: json(conn, 403, %{error: "forbidden"})

  defp error(conn, reason) when reason in [:not_found, :workspace_not_found],
    do: json(conn, 404, %{error: "not_found"})

  defp error(conn, reason)
       when reason in [:github_not_connected, :github_reauthorization_required],
       do: json(conn, 409, %{error: to_string(reason)})

  defp error(conn, :repository_not_found),
    do: json(conn, 422, %{error: "repository_not_found"})

  defp error(conn, :too_large),
    do: json(conn, 413, %{error: "repository_too_large", limit_bytes: @max_bytes})

  defp error(conn, {:billing_unavailable, decision}) do
    {status, body} = CommaWeb.BillingErrors.billing_response(decision)
    json(conn, status, body)
  end

  defp error(conn, reason) when reason in [:github_unavailable, :github_unexpected],
    do: json(conn, 502, %{error: "github_failed"})

  defp error(conn, {:github, status}) when is_integer(status),
    do: json(conn, 502, %{error: "github_failed", status: status})

  defp error(conn, reason) do
    Logger.warning("repo snapshot failed reason=#{inspect(reason)}")
    json(conn, 503, %{error: "collaborations_unavailable"})
  end

  defp body(conn) do
    case conn.body_params do
      %Plug.Conn.Unfetched{} -> %{}
      params when is_map(params) -> params
      _ -> %{}
    end
  end

  defp json(conn, status, body) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(body))
  end
end
