defmodule CommaWeb.Coding.Endpoints do
  @moduledoc """
  Coding sessions (Tasks that run `{kind: sandbox}`) for a Workspace's members:

    * `GET …/coding/repo-owners?page=`: the connected account and one page of its organizations,
      each with its avatar's signed reference (`avatar_ref`, `CommaWeb.LinkPreviewAvatar`);
    * `GET …/coding/repo-search?owner=&kind=&q=&page=`: one page within an owner, with server-side name search;
    * `GET  /v1/comma/workspaces/:ws/coding/repos?page=` and
      `GET  …/coding/repos/:owner/:name/branches?page=`: one page (100) of what
      the Workspace's connected GitHub account reaches;
    * `POST …/coding/sessions` `{text, repo: {owner, name, base_ref?},
      model?: {provider, model?, effort?}, account_id?, client_request_id}`:
      starts a coding Task, owned by the caller, through the Workspace's Task
      placement (`SalixIM.TaskPlacement`). `text` is the caller's first
      Message: the composer uploads it names (`(workspace file: /uploads/…)`)
      are bound to it (`SalixIM.ConversationAttachments`) and reach the
      sandbox's session as its uploads;
    * `GET  …/coding/sessions/:task`: its repository, branch and sandbox state;
    * `GET  …/coding/sessions/:task/changes?commit=&uncommitted=`: the
      session branch's changes and its commits past the base, from its
      sandbox's worktree, or from GitHub once the sandbox is gone. Without a
      scope, everything against the base, with the branch's pull request as
      GitHub has it; `commit` (a full sha), what one of its commits changed;
      `uncommitted=1`, what the sandbox has not committed (nothing once it is
      gone);
    * `GET  …/coding/sessions/:task/history?before=&limit=`: a page of its
      Session's execution history (transcript entries, the latest first by
      page) and the tokens its model calls used, from its sandbox; `available`
      false, and nothing, while the sandbox is not running;
    * what the whole branch's changes, its pull request and the token use
      come to is kept for the Task's panel (`SalixWeb.CodingSandboxes.remember/4`),
      which shows it with the Task before its next read;
    * `GET  …/coding/sessions/:task/pull-request`: the branch's pull request
      as GitHub has it (`{pull_request}`, null where it has none);
    * `POST …/coding/sessions/:task/pull-request` `{title?, body?, draft?}`:
      opens a pull request of the branch into its base, titled for the Task
      and described with what it was asked unless given. While the sandbox
      runs, it pushes the branch and opens it; once it is gone, Comma opens it
      on GitHub with the Group's GitHub account (the sandbox pushed the branch
      before it stopped);
    * `PATCH …/coding/sessions/:task/pull-request` `{title?, body?, ready?}`:
      changes the open pull request's title and description, and marks a
      draft ready for review;
    * `POST …/coding/sessions/:task/pull-request/merge` `{number, head_sha}`:
      merges the open pull request the member confirmed, the first way the
      repository allows of squash, merge commit and rebase. Refused when the
      branch's open pull request is another one, or its head moved past
      `head_sha`;
    * `GET …/coding/sandbox/keepalive`: the caller's member sandbox
      keepalive; `POST …/coding/sandbox/keepalive/release` `{member_user_id?}`
      releases all its leases (another member's: a Workspace manager only);
    * `POST …/coding/sessions/:task/terminal`: the sandbox's L4ES web
      terminal, `<L4ES>/t/comma:<group>/<sandbox>`. The Workspace's members
      are made L4ES members first (`SalixWeb.L4ES.set_members/2`); signed
      in to L4ES with Comma, the member opens it there. The link is no
      credential: anyone may share it.

  Every member reads; a read-only member (`viewer`) changes nothing.
  """

  import Plug.Conn
  require Logger

  alias SalixWeb.StationTasks

  @text_bytes 16_000
  # GitHub keeps 65 536 characters of a description.
  @body_bytes 60_000
  # The branch's pull request is two to five GitHub reads, each bounded by SalixWeb.GitHub's own timeout.
  @pull_request_read_ms 60_000

  def repos(conn, workspace_id) do
    with_workspace(conn, workspace_id, :read, fn workspace, _user ->
      with {:ok, %{token: token}} <- github(workspace),
           {:ok, repos} <- github_client().repos(token, page(conn)) do
        json(conn, 200, %{repos: repos})
      end
    end)
  end

  def repo_owners(conn, workspace_id) do
    with_workspace(conn, workspace_id, :read, fn workspace, _user ->
      with {:ok, %{token: token}} <- github(workspace),
           {:ok, result} <- github_client().repo_owners(token, browse_page(conn)) do
        json(conn, 200, %{result | owners: Enum.map(result.owners, &with_avatar_ref/1)})
      end
    end)
  end

  def repo_search(conn, workspace_id) do
    with_workspace(conn, workspace_id, :read, fn workspace, _user ->
      owner = conn.query_params["owner"] || ""
      kind = conn.query_params["kind"]
      query = String.trim(conn.query_params["q"] || "")

      if Regex.match?(~r/\A[a-zA-Z0-9][a-zA-Z0-9-]{0,99}\z/, owner) and
           kind in ["user", "organization"] and String.length(query) <= 100 do
        with {:ok, %{token: token}} <- github(workspace),
             {:ok, result} <-
               github_client().repo_search(token, owner, kind, query, browse_page(conn)) do
          json(conn, 200, result)
        end
      else
        {:error, {:bad_request, "invalid repository search"}}
      end
    end)
  end

  def branches(conn, workspace_id, owner, name) do
    with_workspace(conn, workspace_id, :read, fn workspace, _user ->
      with {:ok, %{token: token}} <- github(workspace),
           {:ok, branches} <- github_client().branches(token, owner, name, page(conn)) do
        json(conn, 200, %{branches: branches})
      end
    end)
  end

  def start(conn, workspace_id) do
    with_workspace(conn, workspace_id, :write, fn workspace, user ->
      body = conn.body_params || %{}

      with {:ok, text} <- text(body["text"]),
           {:ok, request_id} <- request_id(body["client_request_id"]),
           {:ok, model} <- model(body["model"]),
           group = workspace.salix_group_id,
           {:ok, %{"router_agent_id" => router}} when is_binary(router) <-
             SalixIM.GroupDirectory.get_group(group),
           {:ok, created} <-
             SalixIM.TaskPlacement.create_task_conversation(
               group,
               router,
               %{
                 "runs_on" => %{"kind" => "sandbox"},
                 "repo" => body["repo"],
                 "content" => text,
                 "title" => title(text),
                 "client_request_id" => "comma-coding:" <> user["id"] <> ":" <> request_id,
                 "owner_user_id" => user["id"],
                 "initial_author" => "owner",
                 "source_refs" => %{"origin_agent_id" => router}
               }
               |> put_present("model", model)
               |> put_present("account_id", account(body["account_id"])),
               %{requester_user_id: user["id"]}
             ) do
        SalixIM.ModelMentionTask.tell_router_later(
          group,
          "coding-task:" <> user["id"] <> ":" <> request_id,
          coding_router_context(created["conversation_id"], text, body["repo"]),
          "coding_task"
        )

        json(conn, 201, %{task_id: created["conversation_id"], group_id: group})
      end
    end)
  end

  defp coding_router_context(task_id, text, %{"owner" => owner, "name" => name})
       when is_binary(owner) and owner != "" and is_binary(name) and name != "" do
    "The person started a coding Task from the New task window, so you were not asked: " <>
      "\"#{title(text)}\" (conversation #{task_id}) on #{owner}/#{name}. " <>
      "It is in your Task list; their words were its first message. This is context only, not a request."
  end

  defp coding_router_context(task_id, text, _repo) do
    "The person started a coding Task from the New task window, so you were not asked: " <>
      "\"#{title(text)}\" (conversation #{task_id}). " <>
      "It is in your Task list; their words were its first message. This is context only, not a request."
  end

  def show(conn, workspace_id, task) do
    with_workspace(conn, workspace_id, :read, fn workspace, _user ->
      with {:ok, conversation} <- coding_task(workspace, task) do
        spec =
          case SalixStore.CodingSandboxes.get_by_conversation(workspace.salix_tenant_id, task) do
            {:ok, workload} -> workload.spec
            {:error, _} -> %{}
          end

        json(conn, 200, %{
          repo:
            Map.take(conversation["repo"] || spec["repo"] || %{}, ~w(owner name base_ref branch)),
          state: spec["state"] || "starting",
          reason: spec["reason"]
        })
      end
    end)
  end

  def changes(conn, workspace_id, task) do
    with_workspace(conn, workspace_id, :read, fn workspace, _user ->
      with {:ok, conversation} <- coding_task(workspace, task),
           {:ok, scope} <- changes_scope(conn.query_params) do
        at = SystemsClock.utc_now()

        # The whole branch's changes come with its pull request as GitHub has it, sandbox or not: it is read beside
        # the diff, so a slow GitHub does not hold the diff up behind it.
        read =
          if scope == %{},
            do: SystemsRuntime.Task.async(fn -> branch_pull_request(workspace, conversation) end)

        pull_request = fn -> read_answer(read) end

        try do
          case StationTasks.ask(workspace.salix_group_id, task, "task.diff", scope, 20_000) do
            {:ok, diff} ->
              answer = pull_request.()
              if scope == %{}, do: remember_changes(workspace, task, diff["files"], answer, at)

              json(
                conn,
                200,
                diff
                |> Map.put("source", "sandbox")
                |> Map.put("pull_request", pull_request_value(answer))
              )

            {:error, _not_reachable} ->
              pushed_changes(conn, workspace, task, conversation, scope, pull_request, at)
          end
        after
          # An answer not waited for (no branch on GitHub, a failed read) is let go with the request.
          if read, do: SystemsRuntime.Task.shutdown(read, :brutal_kill)
        end
      end
    end)
  end

  # What the read beside the diff found: `{:ok, pull_request}` (nil where the branch has none), or `:error` when none
  # was read, or it did not answer within its bound.
  defp read_answer(nil), do: :error

  defp read_answer(read) do
    case SystemsRuntime.Task.yield(read, @pull_request_read_ms) ||
           SystemsRuntime.Task.shutdown(read, :brutal_kill) do
      {:ok, {:ok, _pull_request} = answer} -> answer
      _none -> :error
    end
  end

  defp pull_request_value({:ok, pull_request}), do: pull_request
  defp pull_request_value(:error), do: nil

  # The whole branch's change totals and its pull request, for the Task's panel. A pull request GitHub did not say
  # leaves the one kept as it is.
  defp remember_changes(workspace, task, files, pull_request, at) when is_list(files) do
    SalixWeb.CodingSandboxes.remember(
      workspace.salix_tenant_id,
      task,
      %{
        "changes" => {:ok, SalixWeb.CodingSandboxes.change_totals(files)},
        "pull_request" => pull_request_part(pull_request)
      },
      at
    )
  end

  defp remember_changes(_workspace, _task, _files, _pull_request, _at), do: :ok

  defp pull_request_part({:ok, found}),
    do: {:ok, SalixWeb.CodingSandboxes.pull_request_fact(found)}

  defp pull_request_part(:error), do: :error

  # What the changes are read of: the whole branch (no scope), one of its commits, or what is not committed.
  defp changes_scope(%{"commit" => sha}) when is_binary(sha) and sha != "" do
    if Regex.match?(~r/\A[0-9a-f]{40}\z/, sha),
      do: {:ok, %{"commit" => sha}},
      else: {:error, {:bad_request, "a commit is named by its full sha"}}
  end

  defp changes_scope(%{"uncommitted" => "1"}), do: {:ok, %{"uncommitted" => true}}
  defp changes_scope(_params), do: {:ok, %{}}

  def history(conn, workspace_id, task) do
    with_workspace(conn, workspace_id, :read, fn workspace, _user ->
      with {:ok, _conversation} <- coding_task(workspace, task) do
        at = SystemsClock.utc_now()

        params =
          %{}
          |> put_present("before", count(conn.query_params["before"]))
          |> put_present("limit", count(conn.query_params["limit"]))

        case StationTasks.ask(workspace.salix_group_id, task, "task.history", params, 20_000) do
          {:ok, page} ->
            # A page carries the token use: it is kept for the Task's panel.
            usage_part = SalixWeb.CodingSandboxes.usage_part(page)

            SalixWeb.CodingSandboxes.remember(
              workspace.salix_tenant_id,
              task,
              %{"usage" => usage_part},
              at
            )

            merged_usage =
              case SalixStore.CodingSandboxes.get_by_conversation(
                     workspace.salix_tenant_id,
                     task
                   ) do
                {:ok, workload} ->
                  get_in(workload.spec, ["facts", "usage", "value"]) ||
                    case usage_part do
                      {:ok, value} -> value
                      _ -> nil
                    end

                _ ->
                  case usage_part do
                    {:ok, value} -> value
                    _ -> nil
                  end
              end

            json(conn, 200, public_history_page(page, merged_usage))

          {:error, _not_reachable} ->
            json(conn, 200, %{
              "available" => false,
              "start" => 0,
              "total" => 0,
              "entries" => [],
              "usage" => nil
            })
        end
      end
    end)
  end

  @doc false
  def public_history_page(page, merged_usage) when is_map(page) do
    entries =
      case page["entries"] do
        list when is_list(list) ->
          Enum.flat_map(list, &public_history_entry/1)

        _ ->
          []
      end

    %{
      "available" => true,
      "start" => non_negative_int(page["start"]),
      "total" => non_negative_int(page["total"]),
      "entries" => entries,
      "usage" => CommaWeb.Coding.Usage.public_usage(merged_usage)
    }
  end

  defp non_negative_int(v) when is_integer(v) and v >= 0, do: v
  defp non_negative_int(_), do: 0

  defp public_history_entry(%{"kind" => kind, "text" => text} = entry)
       when is_binary(kind) and is_binary(text) do
    at = if is_binary(entry["at"]), do: entry["at"], else: nil

    base = %{"at" => at, "kind" => kind, "text" => text}
    base = if is_binary(entry["tool"]), do: Map.put(base, "tool", entry["tool"]), else: base
    base = if is_boolean(entry["ok"]), do: Map.put(base, "ok", entry["ok"]), else: base
    base = if is_binary(entry["callId"]), do: Map.put(base, "callId", entry["callId"]), else: base

    base =
      if is_boolean(entry["subagent"]),
        do: Map.put(base, "subagent", entry["subagent"]),
        else: base

    [base]
  end

  defp public_history_entry(_), do: []

  defp count(value) when is_binary(value) do
    case Integer.parse(value) do
      {n, ""} when n >= 0 -> n
      _ -> nil
    end
  end

  defp count(_value), do: nil

  # The sandbox is gone: the pushed branch against its base, from GitHub, with its commits. One commit's changes
  # are GitHub's too; nothing is uncommitted once the sandbox has stopped (it committed and pushed before).
  defp pushed_changes(conn, workspace, task, conversation, scope, pull_request, at) do
    repo = conversation["repo"] || %{}

    with {:ok, %{token: token}} <- github(workspace) do
      case github_client().compare(
             token,
             repo["owner"],
             repo["name"],
             repo["base_ref"],
             repo["branch"]
           ) do
        {:ok, compare} ->
          case pushed_scope(token, repo, compare, scope, pull_request) do
            {:ok, files, answer} ->
              if scope == %{},
                do: remember_changes(workspace, task, files, answer, at)

              json(conn, 200, %{
                source: "github",
                files:
                  Enum.map(files, &Map.take(&1, [:path, :status, :additions, :deletions, :patch])),
                truncated: false,
                commits: Map.get(compare, :commits, []),
                uncommitted: false,
                pull_request: pull_request_value(answer)
              })

            error ->
              error
          end

        {:error, :not_found} ->
          json(conn, 200, %{
            source: "github",
            files: [],
            truncated: false,
            commits: [],
            uncommitted: false,
            pushed: false,
            pull_request: nil
          })

        error ->
          error
      end
    end
  end

  defp pushed_scope(token, repo, compare, %{"commit" => sha}, _pull_request) do
    if Enum.any?(Map.get(compare, :commits, []), &(&1.sha == sha)) do
      with {:ok, %{files: files}} <-
             github_client().commit(token, repo["owner"], repo["name"], sha),
           do: {:ok, files, :error}
    else
      {:error, :not_found}
    end
  end

  defp pushed_scope(_token, _repo, _compare, %{"uncommitted" => true}, _pull_request),
    do: {:ok, [], :error}

  defp pushed_scope(_token, _repo, compare, _all, pull_request),
    do: {:ok, compare.files, pull_request.()}

  # The branch's pull request on GitHub: `{:ok, pull_request}`, nil where it has none. A lookup that fails answers
  # `:error`, and the changes go without it.
  defp branch_pull_request(workspace, conversation) do
    repo = conversation["repo"] || %{}

    with {:ok, %{token: token}} <- github(workspace),
         {:ok, pull_request} <-
           github_client().pull_request(token, repo["owner"], repo["name"], repo["branch"]) do
      {:ok, pull_request}
    else
      _error -> :error
    end
  end

  def pull_request_status(conn, workspace_id, task) do
    with_workspace(conn, workspace_id, :read, fn workspace, _user ->
      with {:ok, conversation} <- coding_task(workspace, task),
           {:ok, %{token: token}} <- github(workspace),
           repo = conversation["repo"] || %{},
           {:ok, pull_request} <-
             github_client().pull_request(token, repo["owner"], repo["name"], repo["branch"]) do
        json(conn, 200, %{pull_request: pull_request})
      end
    end)
  end

  def pull_request(conn, workspace_id, task) do
    with_workspace(conn, workspace_id, :write, fn workspace, _user ->
      body = conn.body_params || %{}

      with {:ok, conversation} <- coding_task(workspace, task) do
        params = %{
          "draft" => body["draft"] == true,
          "title" =>
            short(body["title"], 256) || short(conversation["title"], 256) ||
              get_in(conversation, ["repo", "branch"]) || "Changes",
          "body" => short(body["body"], @body_bytes) || default_body(workspace, task)
        }

        # The station pushes first, so the pull request it answers or opens holds all the Task's work.
        case StationTasks.ask(workspace.salix_group_id, task, "task.pull_request", params, 60_000) do
          {:ok, %{"url" => url} = pr} when is_binary(url) ->
            json(conn, 200, pr)

          {:ok, _} ->
            json(conn, 502, %{error: "pull_request_failed"})

          {:error, {:station, why}} ->
            json(conn, 422, %{error: "pull_request_failed", detail: why})

          # No sandbox runs to push and open it: the branch it pushed before stopping is opened on GitHub.
          {:error, _not_running} ->
            open_on_github(conn, workspace, conversation, params)
        end
      end
    end)
  end

  defp open_on_github(conn, workspace, conversation, params) do
    with {:ok, %{token: token}} <- github(workspace),
         {:ok, pr} <- open_or_create(token, conversation["repo"] || %{}, params) do
      json(conn, 200, pr)
    end
  end

  @doc """
  The coding Task's open pull request as GitHub reads it now: `{:ok, pull_request}`. A branch without one gets one,
  opened on GitHub from what the branch holds. Mini App Publish merges through it: a Mini App Task's agent pushes and
  deploys, and opens no pull request.
  """
  def ensure_pull_request(workspace, task) do
    with {:ok, conversation} <- coding_task(workspace, task),
         {:ok, %{token: token}} <- github(workspace),
         repo = conversation["repo"] || %{},
         {:ok, _pr} <-
           open_or_create(token, repo, %{
             "draft" => false,
             "title" =>
               short(conversation["title"], 256) || get_in(conversation, ["repo", "branch"]) ||
                 "Changes",
             "body" => default_body(workspace, task)
           }) do
      open_pull_request(token, repo)
    end
  end

  # The branch's open pull request, else a new one from the branch it pushed: `{:ok, %{url, number, title}}`.
  defp open_or_create(token, repo, params) do
    with {:ok, branch} <- branch(repo),
         {:ok, existing} <-
           github_client().pull_request(token, repo["owner"], repo["name"], branch) do
      case existing do
        # One open already: that is the branch's pull request, as the sandbox answers too.
        %{state: state, url: url, number: number} = pr when state in ["open", "draft"] ->
          {:ok, %{url: url, number: number, title: pr.title}}

        # Merged with all the branch holds (its own, or one it carries): a new one would propose it again.
        %{state: "merged", new_commits: false, number: number} ->
          {:error, {:conflict, "the branch's work is merged already, in ##{number}"}}

        _none ->
          github_client().create_pull_request(
            token,
            repo["owner"],
            repo["name"],
            %{
              "head" => branch,
              "base" => repo["base_ref"],
              "title" => params["title"],
              "body" => params["body"],
              "draft" => params["draft"]
            }
          )
      end
    end
  end

  def update_pull_request(conn, workspace_id, task) do
    with_workspace(conn, workspace_id, :write, fn workspace, _user ->
      body = conn.body_params || %{}

      changes =
        %{}
        |> put_present("title", short(body["title"], 256))
        |> put_present(
          "body",
          if(is_binary(body["body"]), do: short_or_empty(body["body"], @body_bytes))
        )

      with {:ok, conversation} <- coding_task(workspace, task),
           {:ok, %{token: token}} <- github(workspace),
           repo = conversation["repo"] || %{},
           {:ok, pr} <- open_pull_request(token, repo),
           :ok <-
             if(changes == %{},
               do: :ok,
               else:
                 github_client().update_pull_request(
                   token,
                   repo["owner"],
                   repo["name"],
                   pr.number,
                   changes
                 )
             ),
           :ok <-
             if(body["ready"] == true and pr.state == "draft",
               do:
                 github_client().ready_for_review(token, repo["owner"], repo["name"], pr.number),
               else: :ok
             ),
           {:ok, now} <-
             github_client().pull_request(token, repo["owner"], repo["name"], repo["branch"]) do
        json(conn, 200, %{pull_request: now})
      end
    end)
  end

  def merge_pull_request(conn, workspace_id, task) do
    with_workspace(conn, workspace_id, :write, fn workspace, _user ->
      with {:ok, number, head_sha} <- merge_target(conn.body_params || %{}),
           {:ok, merged} <- merge(workspace, task, number, head_sha) do
        json(conn, 200, merged)
      end
    end)
  end

  @doc """
  Merges the coding Task's open pull request `number` at `head_sha` (what a member confirmed): `{:ok, %{method,
  pull_request}}`. Refused when the branch's open pull request is another one, is a draft, or its head moved
  past `head_sha`. Mini App Publish merges through here too.
  """
  def merge(workspace, task, number, head_sha) do
    with {:ok, conversation} <- coding_task(workspace, task),
         {:ok, %{token: token}} <- github(workspace),
         repo = conversation["repo"] || %{},
         {:ok, pr} <- open_pull_request(token, repo),
         :ok <-
           if(pr.number == number,
             do: :ok,
             else:
               {:error, {:conflict, "the branch's open pull request is not the one confirmed"}}
           ),
         :ok <-
           if(pr.state == "draft",
             do:
               {:error,
                {:conflict, "a draft pull request is marked ready for review before it merges"}},
             else: :ok
           ),
         {:ok, method} <- github_client().merge_method(token, repo["owner"], repo["name"]),
         :ok <-
           github_client().merge_pull_request(
             token,
             repo["owner"],
             repo["name"],
             pr.number,
             method,
             head_sha
           ),
         {:ok, now} <-
           github_client().pull_request(token, repo["owner"], repo["name"], repo["branch"]) do
      {:ok, %{method: method, pull_request: now}}
    end
  end

  # What the member confirmed merging: the pull request by its number, at the head they saw. Commits pushed after it
  # (a Worker still in its turn) are not merged unseen: GitHub refuses a merge whose head moved.
  defp merge_target(%{"number" => number, "head_sha" => sha})
       when is_integer(number) and number > 0 and is_binary(sha) do
    if Regex.match?(~r/\A[0-9a-f]{40}\z/, sha),
      do: {:ok, number, sha},
      else: {:error, {:bad_request, "head_sha is a full commit sha"}}
  end

  defp merge_target(_body),
    do: {:error, {:bad_request, "a merge names the pull request's number and head_sha"}}

  # The branch's pull request, open or a draft: what an edit or a merge acts on.
  defp open_pull_request(token, repo) do
    with {:ok, branch} <- branch(repo) do
      case github_client().pull_request(token, repo["owner"], repo["name"], branch) do
        {:ok, %{state: state} = pr} when state in ["open", "draft"] -> {:ok, pr}
        {:ok, _none_open} -> {:error, {:conflict, "the branch has no open pull request"}}
        error -> error
      end
    end
  end

  defp branch(%{"branch" => branch}) when is_binary(branch) and branch != "", do: {:ok, branch}
  defp branch(_repo), do: {:error, {:conflict, "the session has no branch yet"}}

  # What the Task was asked, as the pull request's description, and where it was made.
  defp default_body(workspace, task) do
    footer = "Opened from a Comma coding Task."

    request =
      case SalixIM.Conversations.get_group_conversation_with_messages(
             workspace.salix_group_id,
             task,
             after_seq: 0,
             limit: 1
           ) do
        {:ok, %{"messages" => [first | _]}} -> message_text(first)
        _ -> nil
      end

    if request, do: request <> "\n\n---\n" <> footer, else: footer
  end

  defp message_text(%{"content" => content}) when is_binary(content),
    do: message_text(%{"content" => [%{"type" => "text", "text" => content}]})

  defp message_text(%{"content" => content}) when is_list(content) do
    text =
      content
      |> Enum.flat_map(fn
        %{"type" => "text", "text" => text} when is_binary(text) -> [text]
        _ -> []
      end)
      |> Enum.join("\n")
      |> String.trim()

    if text == "", do: nil, else: short(text, @body_bytes - 64)
  end

  defp message_text(_message), do: nil

  def terminal(conn, workspace_id, task) do
    with_workspace(conn, workspace_id, :write, fn workspace, user ->
      with {:ok, _conversation} <- coding_task(workspace, task),
           %{url: url} <- SalixWeb.L4ES.config() || {:error, :sandbox_unavailable},
           {:ok, workload} <-
             SalixStore.CodingSandboxes.get_by_conversation(workspace.salix_tenant_id, task),
           :ok <- terminal_owner(workspace.salix_group_id, workload.spec, user["id"]),
           %{"state" => "ready", "sandbox" => name} when is_binary(name) <-
             workload.spec do
        sync_members(workspace)

        json(conn, 200, %{
          url:
            url <> "/t/" <> SalixWeb.L4ES.workspace_ref(workspace.salix_group_id) <> "/" <> name
        })
      else
        {:error, :forbidden} -> json(conn, 403, %{error: "forbidden"})
        %{} -> json(conn, 409, %{error: "sandbox_not_running"})
        other -> other
      end
    end)
  end

  @doc """
  The caller's member sandbox keepalive in the Workspace
  (`SalixWeb.CodingSandboxes.Keepalive.status/3`): `active` while the
  sandbox runs and an active Task holds an unexpired lease, `until` (ISO
  8601, the latest expiry), how many Tasks hold one (`task_count`) and the
  first 200 of them (`task_ids`). Also includes `eligible` (true for an active
  Team Workspace or an admin-enabled personal `standard` Workspace with
  `limit > 0` or `occupied > 0`, when the caller manages its stations),
  `quota` (`%{limit, occupied}` via `canonical_quota_tenant` when eligible,
  else nil), and optional member monthly cap reference (Team Workspaces only).
  """
  def keepalive(conn, workspace_id) do
    with_workspace(conn, workspace_id, :read, fn workspace, user ->
      status =
        SalixWeb.CodingSandboxes.Keepalive.status(
          workspace.salix_tenant_id,
          workspace.salix_group_id,
          user["id"]
        )

      context = keepalive_context(workspace, user)
      json(conn, 200, Map.merge(keepalive_view(status), context))
    end)
  end

  @doc """
  Reads a single Task's always-on keepalive status (`active`, `keepalive_until`,
  `sandbox_kind`) along with Workspace eligibility, organization quota, and
  optional member monthly cap reference. Covers both shared
  `member_coding_sandbox` and isolated `coding_sandbox` workloads.
  """
  def task_keepalive(conn, workspace_id, task_id) do
    with_workspace(conn, workspace_id, :read, fn workspace, user ->
      with {:ok, _conversation} <- coding_task(workspace, task_id) do
        task_status = read_task_keepalive(workspace, task_id)
        context = keepalive_context(workspace, user)
        json(conn, 200, Map.merge(task_status, context))
      end
    end)
  end

  @doc """
  Grants or renews a Task-level always-on keepalive lease (`days` in 1..30,
  default 7) in the Workspace.
  """
  def set_task_keepalive(conn, workspace_id, task_id) do
    with_workspace(conn, workspace_id, :write, fn workspace, user ->
      with {:ok, days} <- keepalive_days(conn.body_params),
           {:ok, _conversation} <- coding_task(workspace, task_id),
           {:ok, lease} <-
             SalixWeb.CodingSandboxes.Keepalive.set(
               workspace.salix_group_id,
               task_id,
               days,
               actor: user["id"]
             ) do
        json(conn, 200, %{
          keepalive_until: lease["keepalive_until"],
          quota: team_quota_for_workspace(workspace)
        })
      end
    end)
  end

  @doc """
  Releases a Task-level always-on keepalive lease in the Workspace.
  """
  def delete_task_keepalive(conn, workspace_id, task_id) do
    with_workspace(conn, workspace_id, :write, fn workspace, user ->
      with {:ok, _conversation} <- coding_task(workspace, task_id),
           :ok <- require_keepalive_manager(workspace, user),
           {:ok, lease} <-
             SalixWeb.CodingSandboxes.Keepalive.set(
               workspace.salix_group_id,
               task_id,
               false
             ) do
        json(conn, 200, %{
          keepalive_until: lease["keepalive_until"],
          quota: team_quota_for_workspace(workspace)
        })
      end
    end)
  end

  @doc """
  Releases every keepalive lease of a member sandbox: the caller's own, or
  with `member_user_id` another member's, which only a Workspace manager may
  release. The sandbox then stops by its usual idle rules. Answers the
  keepalive as `keepalive/2` does, with `released` (how many leases).
  """
  def release_keepalive(conn, workspace_id) do
    with_workspace(conn, workspace_id, :write, fn workspace, user ->
      tenant = workspace.salix_tenant_id
      group = workspace.salix_group_id

      member =
        case conn.body_params do
          %{"member_user_id" => id} when is_binary(id) and id != "" -> id
          _ -> user["id"]
        end

      if member == user["id"] or SalixStore.StationMembers.manager?(tenant, group, user["id"]) do
        context = keepalive_context(workspace, user)

        case SalixWeb.CodingSandboxes.Keepalive.release_all(tenant, group, member) do
          {:ok, released} ->
            status = SalixWeb.CodingSandboxes.Keepalive.status(tenant, group, member)

            json(
              conn,
              200,
              keepalive_view(status) |> Map.merge(context) |> Map.put(:released, released)
            )

          {:error, :not_found} ->
            status = SalixWeb.CodingSandboxes.Keepalive.status(tenant, group, member)

            json(
              conn,
              200,
              keepalive_view(status) |> Map.merge(context) |> Map.put(:released, 0)
            )

          {:error, reason} ->
            Logger.warning("sandbox keepalive not released: #{inspect(reason)}")
            json(conn, 503, %{error: "unavailable"})
        end
      else
        json(conn, 403, %{error: "forbidden"})
      end
    end)
  end

  defp keepalive_view(status) do
    %{
      active: status.active,
      until:
        status.until &&
          status.until |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601(),
      task_count: status.task_count,
      task_ids: status.task_ids
    }
  end

  defp keepalive_context(workspace, user) do
    tenant = workspace.salix_tenant_id
    group = workspace.salix_group_id

    with {:ok, quota_tenant} <- SalixStore.StationMembers.canonical_quota_tenant(tenant, group),
         true <- SalixStore.StationMembers.manager?(tenant, group, user["id"]) do
      quota = read_always_on_quota(quota_tenant)

      eligible =
        case workspace.kind do
          "team" ->
            true

          "standard" ->
            match?(%{limit: limit} when is_integer(limit) and limit > 0, quota) or
              match?(%{occupied: occupied} when is_integer(occupied) and occupied > 0, quota)

          _ ->
            false
        end

      {cap_credits, remaining_credits} =
        if workspace.kind == "team", do: read_member_cap(workspace.id), else: {nil, nil}

      %{
        eligible: eligible,
        quota: if(eligible, do: quota, else: nil),
        member_cap_credits: cap_credits,
        member_remaining_credits: remaining_credits
      }
    else
      _ ->
        %{
          eligible: false,
          quota: nil,
          member_cap_credits: nil,
          member_remaining_credits: nil
        }
    end
  end

  defp team_quota_for_workspace(workspace) do
    case SalixStore.StationMembers.canonical_quota_tenant(
           workspace.salix_tenant_id,
           workspace.salix_group_id
         ) do
      {:ok, quota_tenant} -> read_always_on_quota(quota_tenant)
      _ -> nil
    end
  end

  defp read_task_keepalive(workspace, task_id) do
    case SalixStore.CodingSandboxes.get_by_conversation(workspace.salix_tenant_id, task_id) do
      {:ok, %{kind: kind, spec: %{"group_id" => group} = spec}}
      when group == workspace.salix_group_id ->
        until_ms = spec["keepalive_until"]
        now_ms = SystemsClock.system_time(:millisecond)
        running? = spec["state"] in ~w(starting ready)
        unexpired? = is_integer(until_ms) and until_ms > now_ms

        %{
          active: running? and unexpired?,
          keepalive_until:
            if(unexpired?,
              do: until_ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()
            ),
          sandbox_kind: kind
        }

      _ ->
        %{active: false, keepalive_until: nil, sandbox_kind: nil}
    end
  end

  defp read_always_on_quota(quota_tenant) do
    usage = SalixWeb.CodingSandboxes.Keepalive.usage(quota_tenant)
    %{limit: usage["limit"], occupied: usage["occupied"]}
  rescue
    error ->
      Logger.warning("always-on quota not read: #{Exception.message(error)}")
      nil
  end

  defp read_member_cap(workspace_id) do
    account_id = BillingCore.TeamWorkspacePools.member_billing_account_id(workspace_id)

    case BillingCore.TeamWorkspacePools.get_member_summary(account_id, SystemsClock.utc_now()) do
      {:ok, summary} -> {summary.cap_credits, summary.member_remaining_credits}
      _ -> {nil, nil}
    end
  rescue
    error ->
      Logger.warning("member billing cap not read: #{Exception.message(error)}")
      {nil, nil}
  end

  defp require_keepalive_manager(workspace, user) do
    if SalixStore.StationMembers.manager?(
         workspace.salix_tenant_id,
         workspace.salix_group_id,
         user["id"]
       ) do
      :ok
    else
      {:error, :keepalive_forbidden}
    end
  end

  defp keepalive_days(nil), do: {:ok, 7}
  defp keepalive_days(%{"days" => nil}), do: {:ok, 7}
  defp keepalive_days(%{"days" => days}) when is_integer(days) and days in 1..30, do: {:ok, days}
  defp keepalive_days(%{"days" => _}), do: {:error, :invalid_days}
  defp keepalive_days(%{}), do: {:ok, 7}

  defp terminal_owner(group, %{"group_id" => group, "member_user_id" => user}, user), do: :ok

  defp terminal_owner(group, %{"group_id" => group} = spec, _user)
       when not is_map_key(spec, "member_user_id"),
       do: :ok

  defp terminal_owner(_group, _spec, _user), do: {:error, :forbidden}

  @doc """
  The Task's owner asks to see its sandbox's screen
  (`SalixWeb.CodingSandboxes.show_screen/4`): the sandbox's station is told to
  admit them for a few minutes, and the Device the sandbox runs as is given. A
  client views that Device's display as a computer's, and asks again while it
  views. Another member is `forbidden`. `sandbox_not_running` when no sandbox
  is ready, `sandbox_has_no_screen` when its station serves none, and
  `sandbox_unreachable` when the station could not be told.
  """
  def screen(conn, workspace_id, task) do
    with_workspace(conn, workspace_id, :write, fn workspace, user ->
      with {:ok, _conversation} <- coding_task(workspace, task) do
        case SalixWeb.CodingSandboxes.show_screen(
               workspace.salix_tenant_id,
               workspace.salix_group_id,
               task,
               user["id"]
             ) do
          {:ok, device} -> json(conn, 200, %{device_id: device})
          {:error, :forbidden} -> json(conn, 403, %{error: "forbidden"})
          {:error, :station_unreachable} -> json(conn, 503, %{error: "sandbox_unreachable"})
          {:error, reason} -> json(conn, 409, %{error: to_string(reason)})
        end
      end
    end)
  end

  # A Workspace whose sandboxes all started before its members were synced
  # gets them now. Not synced, the member finds no workspace in L4ES: the
  # link is answered still, and the next sandbox syncs again.
  # The epoch is read before the members, and the write names it: members
  # read before a suspension are refused after it.
  defp sync_members(workspace) do
    with {:ok, epoch} <- SalixWeb.L4ES.workspace_epoch(workspace.salix_group_id),
         {:ok, members} <-
           CommaWeb.Coding.Members.members(workspace.salix_tenant_id, workspace.salix_group_id),
         :ok <- SalixWeb.L4ES.set_members(workspace.salix_group_id, members, epoch: epoch) do
      :ok
    else
      error -> Logger.warning("coding terminal: members not synced: #{inspect(error)}")
    end
  end

  # --- Access

  defp with_workspace(conn, workspace_id, access, fun) do
    case conn.assigns do
      %{comma_user: user, comma_session: session} when is_map(user) and is_map(session) ->
        case Comma.Stations.member(user, session, workspace_id) do
          {:ok, _workspace, "viewer"} when access == :write ->
            json(conn, 403, %{error: "forbidden"})

          {:ok, workspace, _role} ->
            case fun.(workspace, user) do
              %Plug.Conn{} = done -> done
              error -> error(conn, error)
            end

          {:error, :forbidden} ->
            json(conn, 403, %{error: "forbidden"})

          _ ->
            json(conn, 404, %{error: "not_found"})
        end

      _ ->
        json(conn, 401, %{error: "unauthorized"})
    end
  end

  defp github(workspace),
    do: github_client().token(workspace.salix_tenant_id, workspace.salix_group_id)

  defp github_client, do: SalixWeb.CodingSandboxes.github()

  defp coding_task(workspace, task) do
    case SalixIM.Conversations.get_group_conversation(workspace.salix_group_id, task) do
      {:ok, %{"kind" => "agent_task", "runs_on" => %{"kind" => "sandbox"}} = conversation} ->
        {:ok, conversation}

      _ ->
        {:error, :not_found}
    end
  end

  # --- Input

  defp text(text) when is_binary(text) do
    text = String.trim(text)

    cond do
      text == "" -> {:error, {:bad_request, "text is required"}}
      byte_size(text) > @text_bytes -> {:error, {:bad_request, "text is too long"}}
      true -> {:ok, text}
    end
  end

  defp text(_text), do: {:error, {:bad_request, "text is required"}}

  defp request_id(id) when is_binary(id) and byte_size(id) in 1..128, do: {:ok, id}
  defp request_id(_id), do: {:error, {:bad_request, "client_request_id is required"}}

  defp model(nil), do: {:ok, nil}

  defp model(%{"provider" => provider} = model) when provider in ~w(claude codex) do
    {:ok,
     %{"kind" => "runtime", "provider" => provider}
     |> put_present("model", short(model["model"], 256))
     |> put_present("reasoning_effort", short(model["effort"], 32))}
  end

  defp model(_model), do: {:error, {:bad_request, "model must name provider claude or codex"}}

  defp account(id) when is_binary(id) and byte_size(id) in 1..128, do: id
  defp account(_id), do: nil

  defp title(text) do
    line = text |> String.split("\n", parts: 2) |> hd() |> String.trim()
    if String.length(line) <= 80, do: line, else: String.slice(line, 0, 79) <> "…"
  end

  # Web and desktop read an owner's avatar through this server, by its signed reference.
  defp with_avatar_ref(owner),
    do: Map.put(owner, :avatar_ref, CommaWeb.LinkPreviewAvatar.ref(owner[:avatar_url]))

  defp browse_page(conn) do
    case Integer.parse(conn.query_params["page"] || "1") do
      {n, ""} when n >= 1 -> n
      _ -> 1
    end
  end

  defp page(conn) do
    case Integer.parse(conn.query_params["page"] || "1") do
      {n, ""} when n in 1..100 -> n
      _ -> 1
    end
  end

  # At most `max` bytes, cut at a character's end: a cut inside one leaves text JSON cannot carry.
  defp short(value, max) when is_binary(value) and value != "" do
    if byte_size(value) <= max do
      value
    else
      case :unicode.characters_to_binary(binary_part(value, 0, max)) do
        {:incomplete, whole, _cut} -> whole
        whole when is_binary(whole) -> whole
        {:error, whole, _invalid} -> whole
      end
    end
  end

  defp short(_value, _max), do: nil

  # A description may be cleared: an empty one stands.
  defp short_or_empty("", _max), do: ""
  defp short_or_empty(value, max), do: short(value, max)

  # --- Answers

  defp error(conn, {:error, {:bad_request, message}}),
    do: json(conn, 400, %{error: "bad_request", message: message})

  defp error(conn, {:error, :invalid_days}),
    do:
      json(conn, 400, %{
        error: "invalid_days",
        message: "days must be an integer between 1 and 30"
      })

  defp error(conn, {:error, :not_found}), do: json(conn, 404, %{error: "not_found"})

  defp error(conn, {:error, :keepalive_forbidden}),
    do:
      json(conn, 403, %{
        error: "keepalive_forbidden",
        message: "Only workspace managers can manage always-on sandboxes"
      })

  defp error(conn, {:error, :keepalive_enterprise_only}),
    do:
      json(conn, 403, %{
        error: "keepalive_enterprise_only",
        message: "Always-on sandboxes are only available in Team Workspaces"
      })

  defp error(conn, {:error, :keepalive_workspace_inactive}),
    do:
      json(conn, 403, %{
        error: "keepalive_workspace_inactive",
        message: "Workspace is not active"
      })

  defp error(conn, {:error, :keepalive_disallowed_in_privacy_swarm}),
    do:
      json(conn, 403, %{
        error: "keepalive_disallowed_in_privacy_swarm",
        message: "Always-on sandboxes are not supported in Privacy Swarm"
      })

  defp error(conn, {:error, :keepalive_unknown_workspace}),
    do:
      json(conn, 403, %{
        error: "keepalive_unknown_workspace",
        message: "Workspace is not recognized for always-on sandboxes"
      })

  defp error(conn, {:error, {:keepalive_limit_reached, limit}}),
    do:
      json(conn, 409, %{
        error: "keepalive_limit_reached",
        limit: limit,
        message: "Always-on sandbox seat limit reached (#{limit})"
      })

  defp error(conn, {:error, :keepalive_requires_metered_billing}),
    do:
      json(conn, 402, %{
        error: "keepalive_requires_metered_billing",
        message: "Always-on sandboxes require metered billing"
      })

  defp error(conn, {:error, reason})
       when reason in [
              :github_not_connected,
              :github_reauthorization_required,
              :sandbox_unavailable,
              :sandbox_not_running,
              :no_sandbox,
              :task_detached,
              :pool_grant_pending,
              :keepalive_not_supported_in_collaboration
            ],
       do: json(conn, 409, %{error: to_string(reason)})

  defp error(conn, {:error, reason})
       when reason in [:keepalive_metering_unconfigured, :quota_tenant_unavailable],
       do: json(conn, 503, %{error: to_string(reason)})

  defp error(conn, {:error, {:runs_on, {:billing_unavailable, decision}, _source}}) do
    {status, body} = CommaWeb.BillingErrors.billing_response(decision)
    json(conn, status, body)
  end

  defp error(conn, {:error, {:billing_unavailable, decision}}) do
    {status, body} = CommaWeb.BillingErrors.billing_response(decision)
    json(conn, status, body)
  end

  defp error(conn, {:error, {:task_model_selection_failed, message}}) do
    {status, body} = CommaWeb.BillingErrors.task_model_selection_response(message)
    json(conn, status, body)
  end

  defp error(conn, {:error, {:runs_on, _reason, _source} = refusal}) do
    locale = Comma.Locale.resolve(conn.assigns[:comma_user], conn)

    json(conn, 409, %{
      error: "refused",
      message: SalixIM.TaskPlacement.user_message(refusal, locale: locale)
    })
  end

  defp error(conn, {:error, {:model, _reason} = refusal}) do
    locale = Comma.Locale.resolve(conn.assigns[:comma_user], conn)

    json(conn, 409, %{
      error: "refused",
      message: SalixIM.TaskPlacement.user_message(refusal, locale: locale)
    })
  end

  defp error(conn, {:error, {:conflict, message}}),
    do: json(conn, 409, %{error: "conflict", message: message})

  # GitHub refused a change and said why (no commits, checks, reviews, conflicts): the member reads it as it is.
  defp error(conn, {:error, {:github, status, message}}),
    do: json(conn, 422, %{error: "github_refused", status: status, message: message})

  defp error(conn, {:error, {:github, status}}),
    do: json(conn, 502, %{error: "github_failed", status: status})

  defp error(conn, _error), do: json(conn, 503, %{error: "coding_unavailable"})

  defp json(conn, status, body) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(body))
  end

  defp put_present(map, _key, nil), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)
end
