defmodule CommaWeb.CollaborationRepoSnapshotTest do
  use Comma.DataCase, async: false

  import Plug.Conn
  import Plug.Test

  @moduletag :capture_log

  alias BillingCore.{Credits, TeamWorkspacePools}
  alias Comma.{Accounts, TaskRequests, TeamWorkspaces}
  alias Comma.Data.{TaskCollaborator, Workspace}
  alias SalixAgent.CollaborationPolicy
  alias SalixStore.Blob

  @sha "0123456789abcdef0123456789abcdef01234567"
  # Past the 10 MiB whole-body cap of `SalixStore.Blob.put/2`.
  @tarball_bytes 20 * 1024 * 1024
  @commit "c0ffee0123456789abcdef0123456789abcdef01"

  # The person's own Group's GitHub connection: a token only for the Groups
  # the test connected, each its own; every ask is recorded.
  defmodule GitHub do
    @moduledoc false
    use Agent

    def start_link(_),
      do:
        Agent.start_link(fn -> %{connected: [], asked: [], downloading: nil, writes: []} end,
          name: __MODULE__
        )

    def wrote(write), do: Agent.update(__MODULE__, &%{&1 | writes: [write | &1.writes]})

    def take_writes,
      do: Agent.get_and_update(__MODULE__, &{Enum.reverse(&1.writes), %{&1 | writes: []}})

    # What happens while a snapshot downloads.
    def on_download(fun), do: Agent.update(__MODULE__, &%{&1 | downloading: fun})

    def downloading do
      case Agent.get(__MODULE__, & &1.downloading) do
        nil -> :ok
        fun -> fun.()
      end
    end

    def connect(group), do: Agent.update(__MODULE__, &%{&1 | connected: [group | &1.connected]})
    def asked, do: Agent.get(__MODULE__, &Enum.reverse(&1.asked))

    def token(_tenant, group) do
      Agent.get_and_update(__MODULE__, fn state ->
        answer =
          if group in state.connected,
            do: {:ok, %{token: "ghu_" <> group, expires_at: nil}},
            else: {:error, :github_not_connected}

        {answer, %{state | asked: [group | state.asked]}}
      end)
    end

    defdelegate resolve_ref_sha(token, owner, name, ref), to: SalixWeb.GitHub
    defdelegate download_tarball(token, owner, name, sha, sink, opts), to: SalixWeb.GitHub

    defdelegate create_branch_commit(token, owner, name, ref, base, branch, changes, message),
      to: SalixWeb.GitHub

    defdelegate create_pull_request(token, owner, name, pr), to: SalixWeb.GitHub
  end

  defmodule Places do
    @moduledoc false
    @behaviour SalixIM.Ports.TaskCreate

    @impl true
    def create_task_conversation(group_id, delegator, target, attrs),
      do:
        Salix.Bindings.AgentConversations.create_task_conversation(
          group_id,
          delegator,
          target,
          attrs
        )

    @impl true
    def runs_on(_scope, request), do: {:ok, request}
    @impl true
    def session_model(_scope, choice), do: {:ok, choice}
    @impl true
    def task_worker(scope), do: SalixAgent.TaskAgent.ensure(scope)
  end

  defmodule Stations do
    @moduledoc false
    @behaviour SalixIM.Ports.TaskStations

    @impl true
    def invite(_invitation), do: {:ok, "ember:c-snapshot"}
    @impl true
    def joined(_row), do: :ok
    @impl true
    def moved(_move), do: :ok
    @impl true
    def sessions(_group_id, _conversation_id), do: {:ok, %{}}
    @impl true
    def sandbox(_reservation), do: :ok
    @impl true
    def task_status(_group_id, _conversation_id, _status), do: :ok
    @impl true
    def appended(_group_id, _conversation_id), do: :ok
    @impl true
    def standing(_group_id, _conversation_id), do: :not_station
    @impl true
    def session_status(_group_id, _conversation_id), do: :unknown
  end

  setup_all do
    {:ok, tarball_body: build_tarball_body(), base_tarball: gzip_tar(base_entries())}
  end

  setup %{tarball_body: tarball_body, base_tarball: base_tarball} do
    unless SystemsRuntime.Proc.whereis(BillingCore.Repo), do: start_supervised!(BillingCore.Repo)
    billing_owner = Ecto.Adapters.SQL.Sandbox.start_owner!(BillingCore.Repo, shared: true)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(billing_owner) end)

    if SystemsRuntime.Proc.whereis(SalixStore.S3.Fake),
      do: SalixStore.S3.Fake.reset(),
      else: start_supervised!(SalixStore.S3.Fake)

    SalixAgent.TestSupport.stop_all_agents()
    start_supervised!(GitHub)
    start_supervised!(SalixAgent.LLM.Mock)

    previous =
      for {app, key} <- [
            {:salix_store, :s3_backend},
            {:comma_core, :salix_client},
            {:salix_agent, :agent_management_ports},
            {:salix_agent, :im_provider_mod},
            {:salix_agent, :llm},
            {:salix_web, :coding_github},
            {:salix_web, :github_http_options},
            {:salix_im, :task_create_mod},
            {:salix_im, :task_stations_mod}
          ],
          do: {app, key, SystemsRuntime.get_env(app, key)}

    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)
    SystemsRuntime.put_env(:comma_core, :salix_client, CommaWeb.SalixClient)
    SystemsRuntime.put_env(:salix_agent, :agent_management_ports, CommaWeb.AgentManagement)
    SystemsRuntime.put_env(:salix_agent, :im_provider_mod, Salix.Bindings.AgentIMProvider)
    SystemsRuntime.put_env(:salix_agent, :llm, SalixAgent.LLM.Mock)
    SystemsRuntime.put_env(:salix_web, :coding_github, GitHub)
    SystemsRuntime.put_env(:salix_im, :task_create_mod, Places)
    SystemsRuntime.put_env(:salix_im, :task_stations_mod, Stations)
    SalixAgent.TestSupport.configure_platform_models!()
    github_stub!(tarball_body, base_tarball)

    on_exit(fn ->
      SalixAgent.TestSupport.stop_all_agents()

      for {app, key, value} <- previous do
        if is_nil(value),
          do: SystemsRuntime.delete_env(app, key),
          else: SystemsRuntime.put_env(app, key, value)
      end
    end)

    :ok
  end

  test "a member imports a repository with their own GitHub account; its Worker only reads it and hands it to a sandbox with no GitHub",
       %{tarball_body: tarball_body} do
    %{host: host, member: member, task_id: task_id, group_id: group_id} = team_task!("ok")
    GitHub.connect(member.group_id)
    snapshots = "/v1/comma/collaborations/#{group_id}/#{task_id}/repo-snapshots"

    meta =
      call(member, :post, snapshots, %{"owner" => "Acme", "repo" => "site", "ref" => "main"})
      |> json(201)

    tarball = "/task/#{task_id}/imports/repo-acme__site.tar.gz"
    details = "/task/#{task_id}/imports/repo-acme__site.json"
    member_id = member.user["id"]

    assert %{
             "provider" => "github",
             "owner" => "Acme",
             "repo" => "site",
             "ref" => "main",
             "base_sha" => @sha,
             "size_bytes" => @tarball_bytes,
             "imported_by" => ^member_id,
             "path" => ^tarball
           } = meta

    # Only the member's own Group was asked for a token, and GitHub saw only it;
    # the download link was read with no token.
    assert GitHub.asked() == [member.group_id]

    assert_received {:github, "/repos/Acme/site/commits/main", "Bearer ghu_" <> asked_commit}
    assert_received {:github, "/repos/Acme/site/tarball/" <> @sha, "Bearer ghu_" <> asked_link}
    assert_received {:github, "/Acme/site/legacy.tar.gz/" <> @sha, nil}
    assert asked_commit == member.group_id and asked_link == member.group_id

    # The archive streamed in whole, and its details sit beside it.
    {:ok, task} = SalixIM.Conversations.get_group_conversation_record(group_id, task_id)
    worker = task["task_worker_agent_id"]
    assert {:ok, stream, @tarball_bytes} = SalixAgent.AgentWorkspace.stream(worker, tarball)
    expected_sha = sha256([tarball_body])
    assert sha256(stream) == expected_sha
    assert meta["sha256"] == expected_sha
    assert {:ok, saved} = SalixAgent.Workspace.read(worker, details)
    assert Jason.decode!(saved)["base_sha"] == @sha

    # Everyone in the Task reads that it was imported, in the member's words.
    {:ok, messages} = SalixIM.Conversations.list_group_conversation_messages(group_id, task_id)

    assert Enum.any?(messages, fn message ->
             message["user_id"] == member_id and inspect(message["content"]) =~ tarball
           end)

    # Its Worker reads the snapshot and never writes, moves or deletes it.
    ctx = %{collaboration_policy: :team_restricted}
    assert CollaborationPolicy.authorize_call(ctx, "fs.read_file", %{"path" => tarball}) == :ok

    assert CollaborationPolicy.authorize_call(ctx, "fs.copy_file", %{
             "from" => tarball,
             "to" => "/task/#{task_id}/work.tar.gz"
           }) == :ok

    for {tool, args} <- [
          {"fs.write_file", %{"path" => tarball, "content" => "x"}},
          {"fs.edit_file", %{"path" => details}},
          {"fs.delete_file", %{"path" => tarball}},
          {"fs.delete_file", %{"path" => "/task/#{task_id}/imports"}},
          {"fs.move_file", %{"from" => tarball, "to" => "/task/#{task_id}/moved.tar.gz"}},
          {"fs.copy_file", %{"from" => "/task/#{task_id}/x", "to" => details}},
          {"fs.write_file", %{"path" => "/task/#{task_id}//imports/./repo-acme__site.json"}}
        ] do
      assert CollaborationPolicy.authorize_call(ctx, tool, args) == {:error, :blocked},
             inspect({tool, args})
    end

    # It hands both files to a repository-less sandbox sub-task: the sandbox
    # reads the archive past 10 MiB a part at a time, and gets no GitHub.
    assert {:ok, %{"conversation_id" => subtask_id}} =
             SalixIM.Provider.call_api(worker, "internal", "internal.task.create", %{
               "connect_id" => "internal",
               "params" => %{
                 "title" => "Run the site's tests",
                 "content" => "Unpack the snapshot, run its tests, return the changes",
                 "runs_on" => %{"kind" => "sandbox"},
                 "files" => [tarball, details]
               },
               "tool_context" => host_command_context(group_id, task_id, host.user["id"])
             })

    {:ok, [opening | _]} =
      SalixIM.Conversations.list_group_conversation_messages(group_id, subtask_id)

    assert %{"blob_ref" => %{"size" => @tarball_bytes} = ref} =
             Enum.find(opening["content"], &(&1["path"] == tarball))

    part = 256 * 1024
    offset = 15 * 1024 * 1024
    assert {:ok, data} = Blob.read_range(opening["agent_id"], ref, offset, part)
    assert data == binary_part(tarball_body, offset, part)

    {:ok, subtask} = SalixIM.Conversations.get_group_conversation_record(group_id, subtask_id)
    assert is_nil(subtask["repo"])
    assert SalixStore.CodingSandboxes.GitHubACL.fragment(subtask) == false
    assert GitHub.asked() == [member.group_id]
  end

  test "imports and removals stay with the people of the Task and their own accounts" do
    %{host: host, member: member, other: other, task_id: task_id, group_id: group_id} =
      team_task!("auth")

    snapshots = "/v1/comma/collaborations/#{group_id}/#{task_id}/repo-snapshots"
    params = %{"owner" => "acme", "repo" => "app", "ref" => "main"}

    # The host's connection is no one else's: a member without their own is refused.
    GitHub.connect(host.group_id)

    assert %{"error" => "github_not_connected"} =
             call(member, :post, snapshots, params) |> json(409)

    assert GitHub.asked() == [member.group_id]

    # Nor does anyone outside the Task reach it.
    stranger = colleague!("stranger", host.org_id, host)
    call(stranger, :post, snapshots, params) |> json(404)
    call(stranger, :delete, snapshots <> "/acme__app") |> json(404)

    # A repository past 50 MiB stops at the cap and leaves nothing.
    assert %{"error" => "repository_too_large"} =
             call(host, :post, snapshots, %{params | "repo" => "huge"}) |> json(413)

    {:ok, task} = SalixIM.Conversations.get_group_conversation_record(group_id, task_id)
    worker = task["task_worker_agent_id"]
    imports = CollaborationPolicy.imports_folder(task_id)
    assert SalixAgent.AgentWorkspace.list(worker, imports) == []

    # The host imports; only the host or the importer removes it.
    call(host, :post, snapshots, params) |> json(201)
    GitHub.connect(member.group_id)
    call(member, :post, snapshots, params) |> json(201)
    call(other, :delete, snapshots <> "/acme__app") |> json(403)
    call(member, :delete, snapshots <> "/acme__app") |> json(200)
    assert SalixAgent.AgentWorkspace.list(worker, imports) == []

    call(member, :post, snapshots, params) |> json(201)
    call(host, :delete, snapshots <> "/acme__app") |> json(200)
    call(host, :delete, snapshots <> "/acme__app") |> json(404)

    # A closed Task takes no import, and what it holds is still taken back.
    call(member, :post, snapshots, params) |> json(201)
    host_task = "/v1/comma/groups/#{group_id}/conversations/#{task_id}"
    %{"updated_at" => version} = call(host, :get, host_task) |> json(200)

    call(host, :post, "#{host_task}/status", %{
      "status" => "cancelled",
      "expected_updated_at" => version
    })
    |> json(200)

    assert %{"error" => "task_closed"} = call(member, :post, snapshots, params) |> json(409)
    call(member, :delete, snapshots <> "/acme__app") |> json(200)
    assert SalixAgent.AgentWorkspace.list(worker, imports) == []

    # A member who left reaches it no more.
    [%{"id" => membership}] = memberships(member)
    call(member, :post, "/v1/comma/collaborations/#{membership}/leave") |> json(200)
    call(member, :post, snapshots, params) |> json(404)
  end

  test "a member reviews a sandbox's change as a diff and opens its pull request with their own GitHub account" do
    %{host: host, member: member, task_id: task_id, group_id: group_id} = team_task!("pr")
    GitHub.connect(host.group_id)
    GitHub.connect(member.group_id)
    snapshot = import_app!(host, group_id, task_id)
    worker = worker!(group_id, task_id)

    # The sandbox's files, as the Worker copied them into the Task's folder: a
    # modified file, a new nested one, one it left as it was, and a deletion.
    changes =
      put_changes!(worker, task_id, [
        {"./README.md", "# App\nnew line\n"},
        {"./src/new/deep.ex", "defmodule Deep do\nend\n", 0o755},
        {"./lib/same.ex", "same\n"},
        {:dir, "./src/"}
      ])

    deleted = put_file!(worker, task_id, "deleted.txt", "old.txt\n\n")
    source = %{"changes_path" => changes, "deleted_path" => deleted, "base_sha" => @sha}

    preview = call(member, :post, snapshot <> "/pr-preview", source) |> json(200)

    assert %{
             "owner" => "Acme",
             "repo" => "app",
             "base_ref" => "main",
             "base_sha" => @sha,
             "ci_secrets_notice" => true,
             "proposal_sha256" => hash,
             "files" => [
               %{"path" => "README.md", "status" => "modified", "additions" => 1} = readme,
               %{"path" => "old.txt", "status" => "deleted", "deletions" => 1},
               %{"path" => "src/new/deep.ex", "status" => "added", "mode" => "100755"}
             ]
           } = preview

    assert readme["patch"] == "@@ -1,2 +1,2 @@\n # App\n-old line\n+new line\n"
    assert byte_size(hash) == 64

    # Previewing writes nothing to GitHub.
    assert github_writes() == []

    pr =
      call(
        member,
        :post,
        snapshot <> "/pull-requests",
        Map.merge(source, %{
          "proposal_sha256" => hash,
          "branch" => "comma/fix-readme",
          "title" => "Fix the readme",
          "body" => "From the Task"
        })
      )
      |> json(201)

    assert pr == %{
             "pr_url" => "https://github.com/Acme/app/pull/7",
             "pr_number" => 7,
             "branch" => "comma/fix-readme",
             "commit_sha" => @commit
           }

    # Only the member's own token went to GitHub, through the Git Data API:
    # blobs, a tree on the base with a `sha: nil` deletion, a commit on
    # `base_sha`, a new ref, then the pull request into the snapshot's ref.
    auth = "Bearer ghu_" <> member.group_id
    writes = github_writes()
    assert Enum.all?(writes, fn {_method, _path, sent_auth, _body} -> sent_auth == auth end)

    assert [
             {"POST", "/repos/Acme/app/git/blobs", _, %{"content" => readme_blob}},
             {"POST", "/repos/Acme/app/git/blobs", _, %{"content" => deep_blob}},
             {"POST", "/repos/Acme/app/git/trees", _, tree},
             {"POST", "/repos/Acme/app/git/commits", _, commit},
             {"POST", "/repos/Acme/app/git/refs", _, ref},
             {"POST", "/repos/Acme/app/pulls", _, pull}
           ] = writes

    assert Base.decode64!(readme_blob) == "# App\nnew line\n"
    assert Base.decode64!(deep_blob) == "defmodule Deep do\nend\n"

    assert tree == %{
             "base_tree" => "base-tree",
             "tree" => [
               %{
                 "path" => "README.md",
                 "mode" => "100644",
                 "type" => "blob",
                 "sha" => "blob-" <> readme_blob
               },
               %{
                 "path" => "src/new/deep.ex",
                 "mode" => "100755",
                 "type" => "blob",
                 "sha" => "blob-" <> deep_blob
               },
               %{"path" => "old.txt", "mode" => "100644", "type" => "blob", "sha" => nil}
             ]
           }

    assert %{
             "tree" => "new-tree",
             "parents" => [@sha],
             "message" => "Fix the readme\n\nFrom the Task"
           } =
             commit

    assert ref == %{"ref" => "refs/heads/comma/fix-readme", "sha" => @commit}
    assert %{"head" => "comma/fix-readme", "base" => "main", "title" => "Fix the readme"} = pull

    # Everyone in the Task reads the link, in the member's words.
    {:ok, messages} = SalixIM.Conversations.list_group_conversation_messages(group_id, task_id)
    member_id = member.user["id"]

    assert Enum.any?(messages, fn message ->
             message["user_id"] == member_id and
               inspect(message["content"]) =~ "https://github.com/Acme/app/pull/7"
           end)
  end

  test "a change made after its preview is never what lands" do
    %{host: host, task_id: task_id, group_id: group_id} = team_task!("toctou")
    GitHub.connect(host.group_id)
    snapshot = import_app!(host, group_id, task_id)
    worker = worker!(group_id, task_id)
    changes = put_changes!(worker, task_id, [{"README.md", "# App\nreviewed\n"}])
    source = %{"changes_path" => changes, "base_sha" => @sha}

    %{"proposal_sha256" => hash} =
      call(host, :post, snapshot <> "/pr-preview", source) |> json(200)

    # The file is replaced after the person reviewed it.
    ^changes = put_changes!(worker, task_id, [{"README.md", "# App\nsomething else\n"}])

    assert %{"error" => "proposal_changed"} =
             call(host, :post, snapshot <> "/pull-requests", pr_params(source, hash))
             |> json(409)

    assert github_writes() == []
  end

  test "a change that leaves the repository, touches workflows or does not match its snapshot is refused" do
    %{host: host, task_id: task_id, group_id: group_id} = team_task!("unsafe")
    GitHub.connect(host.group_id)
    snapshot = import_app!(host, group_id, task_id)
    worker = worker!(group_id, task_id)
    preview = snapshot <> "/pr-preview"

    for entries <- [
          [{"../evil", "x"}],
          [{"/etc/evil", "x"}],
          [{"src/../../evil", "x"}],
          [{".git/config", "[core]\n"}],
          [{"src/.GIT/hooks/post-checkout", "x"}],
          [{:symlink, "README.md", "/etc/passwd"}],
          [{:dir, "../outside/"}]
        ] do
      changes = put_changes!(worker, task_id, entries)

      assert %{"error" => "invalid_changes"} =
               call(host, :post, preview, %{"changes_path" => changes, "base_sha" => @sha})
               |> json(422),
             inspect(entries)
    end

    changes = put_changes!(worker, task_id, [{"README.md", "# App\nchanged\n"}])

    for list <- ["../evil\n", "/etc/passwd\n", ".git/HEAD\n", "missing.txt\n"] do
      deleted = put_file!(worker, task_id, "deleted.txt", list)

      assert %{"error" => "invalid_changes"} =
               call(host, :post, preview, %{
                 "changes_path" => changes,
                 "deleted_path" => deleted,
                 "base_sha" => @sha
               })
               |> json(422),
             list
    end

    # A file under what the snapshot holds as a file, unless the change deletes it.
    nested = put_file!(worker, task_id, "nested.tar.gz", gzip_tar([{"old.txt/inner.txt", "x\n"}]))

    assert %{"error" => "invalid_changes"} =
             call(host, :post, preview, %{"changes_path" => nested, "base_sha" => @sha})
             |> json(422)

    replaced = put_file!(worker, task_id, "deleted.txt", "old.txt\n")

    assert %{
             "files" => [
               %{"path" => "old.txt", "status" => "deleted"},
               %{"path" => "old.txt/inner.txt"}
             ]
           } =
             call(host, :post, preview, %{
               "changes_path" => nested,
               "deleted_path" => replaced,
               "base_sha" => @sha
             })
             |> json(200)

    # A tar header with a negative size is no archive.
    negative =
      put_file!(
        worker,
        task_id,
        "negative.tar.gz",
        :zlib.gzip([raw_entry("a.txt", "-0000000001"), <<0::size(1024 * 8)>>])
      )

    assert %{"error" => "invalid_changes"} =
             call(host, :post, preview, %{"changes_path" => negative, "base_sha" => @sha})
             |> json(422)

    # A change that only deletes comes with an empty archive.
    empty = put_file!(worker, task_id, "empty.tar.gz", gzip_tar([]))

    assert %{"files" => [%{"path" => "old.txt", "status" => "deleted"}]} =
             call(host, :post, preview, %{
               "changes_path" => empty,
               "deleted_path" => replaced,
               "base_sha" => @sha
             })
             |> json(200)

    # A connection has no `workflow` scope: workflow files are refused, written or deleted.
    workflow =
      put_file!(
        worker,
        task_id,
        "workflow.tar.gz",
        gzip_tar([{".github/workflows/ci.yml", "on: push\n"}])
      )

    source = %{"changes_path" => workflow, "base_sha" => @sha}

    assert %{"error" => "workflow_files_not_allowed"} =
             call(host, :post, preview, source) |> json(422)

    assert %{"error" => "workflow_files_not_allowed"} =
             call(
               host,
               :post,
               snapshot <> "/pull-requests",
               pr_params(source, String.duplicate("0", 64))
             )
             |> json(422)

    deleted = put_file!(worker, task_id, "deleted.txt", ".github/workflows/ci.yml\n")

    assert %{"error" => "workflow_files_not_allowed"} =
             call(host, :post, preview, %{
               "changes_path" => changes,
               "deleted_path" => deleted,
               "base_sha" => @sha
             })
             |> json(422)

    # The sandbox worked on another commit.
    assert %{"error" => "base_sha_mismatch"} =
             call(host, :post, preview, %{
               "changes_path" => changes,
               "base_sha" => String.duplicate("a", 40)
             })
             |> json(409)

    # A tarball that no longer hashes to its metadata's `sha256` (a half-done
    # import of another archive) is read as nothing.
    details = "/task/#{task_id}/imports/repo-acme__app.json"
    {:ok, saved} = SalixAgent.Workspace.read(worker, details)
    tampered = Jason.encode!(%{Jason.decode!(saved) | "sha256" => String.duplicate("b", 64)})
    {:ok, _} = SalixAgent.Workspace.write(worker, details, tampered)

    assert %{"error" => "snapshot_changed"} =
             call(host, :post, preview, %{"changes_path" => changes, "base_sha" => @sha})
             |> json(409)

    assert github_writes() == []
  end

  test "a pull request uses only the person's own GitHub account, in an open Task, on a new branch" do
    %{host: host, member: member, other: other, task_id: task_id, group_id: group_id} =
      team_task!("pr-auth")

    GitHub.connect(host.group_id)
    snapshot = import_app!(host, group_id, task_id)
    worker = worker!(group_id, task_id)
    changes = put_changes!(worker, task_id, [{"README.md", "# App\nchanged\n"}])
    source = %{"changes_path" => changes, "base_sha" => @sha}

    %{"proposal_sha256" => hash} =
      call(other, :post, snapshot <> "/pr-preview", source) |> json(200)

    pulls = snapshot <> "/pull-requests"

    # The host's connection is no one else's.
    asked = length(GitHub.asked())

    assert %{"error" => "github_not_connected"} =
             call(other, :post, pulls, pr_params(source, hash)) |> json(409)

    assert Enum.drop(GitHub.asked(), asked) == [other.group_id]

    # Nor does anyone outside the Task reach it.
    stranger = colleague!("stranger", host.org_id, host)
    call(stranger, :post, snapshot <> "/pr-preview", source) |> json(404)
    call(stranger, :post, pulls, pr_params(source, hash)) |> json(404)

    # A taken branch is never moved, and no pull request is opened.
    GitHub.connect(member.group_id)

    assert %{"error" => "branch_exists"} =
             call(member, :post, pulls, %{pr_params(source, hash) | "branch" => "taken"})
             |> json(409)

    assert [{"POST", "/repos/Acme/app/git/refs", _, %{"ref" => "refs/heads/taken"}}] =
             Enum.filter(github_writes(), &(elem(&1, 1) =~ ~r/refs|pulls/))

    # An account that reads the repository but cannot push to it is told so.
    assert %{"error" => "github_write_forbidden"} =
             call(member, :post, pulls, %{pr_params(source, hash) | "branch" => "read-only"})
             |> json(403)

    # The snapshot imported again at a tag of the same commit: the reviewed
    # proposal named another base, and a tag takes no pull request.
    call(member, :post, "/v1/comma/collaborations/#{group_id}/#{task_id}/repo-snapshots", %{
      "owner" => "Acme",
      "repo" => "app",
      "ref" => "v1"
    })
    |> json(201)

    flush_github()

    assert %{"error" => "proposal_changed"} =
             call(member, :post, pulls, pr_params(source, hash)) |> json(409)

    %{"proposal_sha256" => tagged, "base_ref" => "v1"} =
      call(member, :post, snapshot <> "/pr-preview", source) |> json(200)

    assert %{"error" => "base_ref_not_branch"} =
             call(member, :post, pulls, pr_params(source, tagged)) |> json(422)

    assert github_writes() == []

    # A repository the person's account does not reach (GitHub answers 404 to
    # every read) is not found, whatever its ref.
    call(host, :post, "/v1/comma/collaborations/#{group_id}/#{task_id}/repo-snapshots", %{
      "owner" => "Acme",
      "repo" => "private",
      "ref" => "main"
    })
    |> json(201)

    private = "/v1/comma/collaborations/#{group_id}/#{task_id}/repo-snapshots/acme__private"
    flush_github()

    %{"proposal_sha256" => unreachable} =
      call(member, :post, private <> "/pr-preview", source) |> json(200)

    assert %{"error" => "repository_not_found"} =
             call(member, :post, private <> "/pull-requests", pr_params(source, unreachable))
             |> json(422)

    assert github_writes() == []

    # The pull request's base is no new branch.
    call(member, :post, pulls, %{pr_params(source, tagged) | "branch" => "v1"}) |> json(400)

    # A cancelled Task takes no snapshot and no pull request.
    host_task = "/v1/comma/groups/#{group_id}/conversations/#{task_id}"
    %{"updated_at" => version} = call(host, :get, host_task) |> json(200)

    call(host, :post, "#{host_task}/status", %{
      "status" => "cancelled",
      "expected_updated_at" => version
    })
    |> json(200)

    flush_github()

    for {path, body} <- [
          {snapshot <> "/pr-preview", source},
          {pulls, pr_params(source, hash)},
          {"/v1/comma/collaborations/#{group_id}/#{task_id}/repo-snapshots",
           %{"owner" => "Acme", "repo" => "app", "ref" => "main"}}
        ] do
      assert %{"error" => "task_closed"} = call(host, :post, path, body) |> json(409)
    end

    assert github_writes() == []
  end

  test "a snapshot downloads only from GitHub's download host and lands only for who is still in the Task" do
    %{host: host, member: member, task_id: task_id, group_id: group_id} = team_task!("hardening")
    GitHub.connect(host.group_id)
    GitHub.connect(member.group_id)
    snapshots = "/v1/comma/collaborations/#{group_id}/#{task_id}/repo-snapshots"
    worker = worker!(group_id, task_id)
    imports = CollaborationPolicy.imports_folder(task_id)

    # A download link to any other host is not followed.
    assert %{"error" => "github_failed"} =
             call(host, :post, snapshots, %{
               "owner" => "acme",
               "repo" => "elsewhere",
               "ref" => "main"
             })
             |> json(502)

    refute_received {:github, "/elsewhere.tar.gz", _}
    assert SalixAgent.AgentWorkspace.list(worker, imports) == []

    # A member removed while the archive downloads writes nothing.
    member_id = member.user["id"]

    GitHub.on_download(fn ->
      Repo.update_all(
        from(c in TaskCollaborator,
          where: c.conversation_id == ^task_id and c.user_id == ^member_id
        ),
        set: [status: "removed"]
      )
    end)

    call(member, :post, snapshots, %{"owner" => "acme", "repo" => "app", "ref" => "main"})
    |> json(404)

    assert SalixAgent.AgentWorkspace.list(worker, imports) == []
  end

  test "a preview diffs only what fits its budget, and diffs the changed middle of a large file" do
    %{host: host, task_id: task_id, group_id: group_id} = team_task!("budget")
    GitHub.connect(host.group_id)
    snapshot = import_app!(host, group_id, task_id)
    worker = worker!(group_id, task_id)

    rewritten = Enum.map_join(1..4000, "", &"new line #{&1}\n")
    one_changed = String.replace(big_file(), "old line 2000\n", "changed 2000\n")

    changes =
      put_changes!(worker, task_id, [
        {"big1.txt", rewritten},
        {"big2.txt", one_changed},
        {"big3.txt", rewritten},
        {"src/added.txt", rewritten <> rewritten}
      ])

    assert %{
             "files" => [
               %{"path" => "big1.txt", "truncated" => true, "patch" => nil, "additions" => nil},
               %{"path" => "big2.txt", "truncated" => false, "additions" => 1, "deletions" => 1} =
                 middle,
               %{"path" => "big3.txt", "truncated" => true, "patch" => nil},
               # A new file needs no Myers: it is diffed whole, past the line limit.
               %{
                 "path" => "src/added.txt",
                 "truncated" => false,
                 "additions" => 8000,
                 "deletions" => 0
               }
             ]
           } =
             call(host, :post, snapshot <> "/pr-preview", %{
               "changes_path" => changes,
               "base_sha" => @sha
             })
             |> json(200)

    assert middle["patch"] ==
             "@@ -1997,7 +1997,7 @@\n old line 1997\n old line 1998\n old line 1999\n" <>
               "-old line 2000\n+changed 2000\n old line 2001\n old line 2002\n old line 2003\n"
  end

  test "a preview splits no file into lines before its bytes fit" do
    %{host: host, task_id: task_id, group_id: group_id} = team_task!("newlines")
    GitHub.connect(host.group_id)
    snapshot = import_app!(host, group_id, task_id)
    worker = worker!(group_id, task_id)

    # Newlines only: the most lines a byte can make.
    changes =
      put_changes!(worker, task_id, [{"newlines.txt", String.duplicate("\n", 4 * 1024 * 1024)}])

    deleted = put_file!(worker, task_id, "deleted.txt", "blank.txt\n")

    assert %{
             "files" => [
               %{
                 "path" => "blank.txt",
                 "status" => "deleted",
                 "truncated" => true,
                 "patch" => nil
               },
               %{
                 "path" => "newlines.txt",
                 "status" => "added",
                 "truncated" => true,
                 "patch" => nil
               }
             ]
           } =
             call(host, :post, snapshot <> "/pr-preview", %{
               "changes_path" => changes,
               "deleted_path" => deleted,
               "base_sha" => @sha
             })
             |> json(200)
  end

  test "a personal Workspace's Task together takes no repository snapshot" do
    host = personal_host!()
    member = personal_member!(host)

    %{"task" => %{"id" => task_id, "group_id" => group_id}} =
      call(host, :post, "/v1/comma/workspaces/#{host.workspace["id"]}/collaborations", %{
        "people" => [member.user["id"]],
        "content" => "Plan the offsite",
        "client_request_id" => "personal-snapshot"
      })
      |> json(201)

    GitHub.connect(host.workspace["default_group_id"])

    call(host, :post, "/v1/comma/collaborations/#{group_id}/#{task_id}/repo-snapshots", %{
      "owner" => "acme",
      "repo" => "site",
      "ref" => "main"
    })
    |> json(403)

    call(
      host,
      :post,
      "/v1/comma/collaborations/#{group_id}/#{task_id}/repo-snapshots/acme__site/pull-requests",
      %{
        "changes_path" => "/task/#{task_id}/changes.tar.gz",
        "base_sha" => @sha,
        "proposal_sha256" => String.duplicate("0", 64),
        "branch" => "fix",
        "title" => "Fix"
      }
    )
    |> json(403)

    assert GitHub.asked() == []
  end

  # --- GitHub

  defp github_stub!(tarball_body, base_tarball) do
    test = self()

    SystemsRuntime.put_env(:salix_web, :github_http_options,
      plug: fn conn ->
        auth = conn |> get_req_header("authorization") |> List.first()
        send(test, {:github, conn.request_path, auth})

        {conn, written} =
          if conn.method == "GET" do
            {conn, nil}
          else
            {:ok, raw, conn} = read_body(conn)
            written = Jason.decode!(raw)
            GitHub.wrote({conn.method, conn.request_path, auth, written})
            {conn, written}
          end

        case String.split(conn.request_path, "/", trim: true) do
          ["repos", _owner, repo, "commits", "main"]
          when repo in ["site", "huge", "app", "elsewhere", "private"] ->
            send_resp(conn, 200, @sha)

          # A tag at the same commit.
          ["repos", _owner, "app", "commits", "v1"] ->
            send_resp(conn, 200, @sha)

          ["repos", _owner, "app", "git", "ref", "heads", "main"] ->
            reply(conn, 200, %{"ref" => "refs/heads/main", "object" => %{"sha" => @sha}})

          ["repos", _owner, "app", "git", "commits", @sha] ->
            reply(conn, 200, %{"sha" => @sha, "tree" => %{"sha" => "base-tree"}})

          ["repos", _owner, "app", "git", "blobs"] ->
            reply(conn, 201, %{"sha" => "blob-" <> written["content"]})

          ["repos", _owner, "app", "git", "trees"] ->
            reply(conn, 201, %{"sha" => "new-tree"})

          ["repos", _owner, "app", "git", "commits"] ->
            reply(conn, 201, %{"sha" => @commit})

          ["repos", _owner, "app", "git", "refs"] ->
            case written["ref"] do
              "refs/heads/taken" ->
                reply(conn, 422, %{"message" => "Reference already exists"})

              "refs/heads/read-only" ->
                reply(conn, 403, %{"message" => "Resource not accessible by integration"})

              ref ->
                reply(conn, 201, %{"ref" => ref})
            end

          ["repos", owner, "app", "pulls"] ->
            reply(conn, 201, %{
              "html_url" => "https://github.com/#{owner}/app/pull/7",
              "number" => 7,
              "title" => written["title"]
            })

          ["repos", _owner, "elsewhere", "tarball", @sha] ->
            conn
            |> put_resp_header("location", "https://downloads.example.com/elsewhere.tar.gz")
            |> send_resp(302, "")

          [_owner, repo, "legacy.tar.gz", @sha] when repo in ["app", "private"] ->
            GitHub.downloading()
            send_resp(conn, 200, base_tarball)

          ["repos", owner, repo, "tarball", @sha] ->
            conn
            |> put_resp_header(
              "location",
              "https://codeload.github.com/#{owner}/#{repo}/legacy.tar.gz/#{@sha}"
            )
            |> send_resp(302, "")

          [_owner, "site", "legacy.tar.gz", @sha] ->
            send_resp(conn, 200, tarball_body)

          [_owner, "huge", "legacy.tar.gz", @sha] ->
            send_resp(
              conn,
              200,
              :binary.copy(<<0>>, CommaWeb.CollaborationRepoSnapshots.max_bytes() + 1)
            )

          _other ->
            send_resp(conn, 404, ~s({"message":"Not Found"}))
        end
      end
    )
  end

  defp reply(conn, status, body) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(body))
  end

  defp build_tarball_body do
    for(i <- 0..(div(@tarball_bytes, 32) - 1), into: <<>>, do: :crypto.hash(:sha256, <<i::32>>))
  end

  defp sha256(chunks) do
    chunks
    |> Enum.reduce(:crypto.hash_init(:sha256), &:crypto.hash_update(&2, &1))
    |> :crypto.hash_final()
    |> Base.encode16(case: :lower)
  end

  # --- Snapshots and changes

  defp import_app!(person, group_id, task_id) do
    snapshots = "/v1/comma/collaborations/#{group_id}/#{task_id}/repo-snapshots"

    call(person, :post, snapshots, %{"owner" => "Acme", "repo" => "app", "ref" => "main"})
    |> json(201)

    flush_github()
    snapshots <> "/acme__app"
  end

  defp worker!(group_id, task_id) do
    {:ok, task} = SalixIM.Conversations.get_group_conversation_record(group_id, task_id)
    task["task_worker_agent_id"]
  end

  # GitHub's tarball of the snapshot: one top-level folder.
  defp base_entries do
    top = "Acme-app-0123456/"

    [
      {:dir, top},
      {top <> "README.md", "# App\nold line\n"},
      {top <> "old.txt", "bye\n"},
      {top <> "lib/same.ex", "same\n"},
      {top <> ".github/workflows/ci.yml", "on: pull_request\n"}
    ] ++
      for(i <- 1..3, do: {top <> "big#{i}.txt", big_file()}) ++
      [{top <> "blank.txt", String.duplicate("\n", 2 * 1024 * 1024)}]
  end

  defp big_file, do: Enum.map_join(1..4000, "", &"old line #{&1}\n")

  # A tar header whose size field is given as is.
  defp raw_entry(name, size_field) do
    field = fn value, size -> value <> :binary.copy(<<0>>, size - byte_size(value)) end

    head = fn sum ->
      field.(name, 100) <>
        "0000644\0" <>
        "0000000\0" <>
        "0000000\0" <>
        field.(size_field, 12) <>
        "00000000000\0" <>
        sum <>
        "0" <>
        field.("", 100) <> "ustar\0" <> "00" <> :binary.copy(<<0>>, 32 + 32 + 8 + 8 + 155 + 12)
    end

    sum = for <<b <- head.("        ")>>, reduce: 0, do: (acc -> acc + b)
    head.(String.pad_leading(Integer.to_string(sum, 8), 6, "0") <> <<0, ?\s>>)
  end

  defp put_changes!(worker, task_id, entries),
    do: put_file!(worker, task_id, "changes.tar.gz", gzip_tar(entries))

  defp put_file!(worker, task_id, name, body) do
    path = "/task/#{task_id}/sandbox/#{name}"
    {:ok, _} = SalixAgent.Workspace.write(worker, path, body)
    path
  end

  defp pr_params(source, hash),
    do:
      Map.merge(source, %{
        "proposal_sha256" => hash,
        "branch" => "comma/change",
        "title" => "A change"
      })

  defp gzip_tar(entries) do
    blocks =
      Enum.map(entries, fn
        {:dir, name} -> tar_entry(name, "", "5", 0o755, "")
        {:symlink, name, target} -> tar_entry(name, "", "2", 0o777, target)
        {name, body} -> tar_entry(name, body, "0", 0o644, "")
        {name, body, mode} -> tar_entry(name, body, "0", mode, "")
      end)

    :zlib.gzip([blocks, <<0::size(1024 * 8)>>])
  end

  defp tar_entry(name, body, type, mode, link) do
    field = fn value, size -> value <> :binary.copy(<<0>>, size - byte_size(value)) end
    octal = fn n, size -> String.pad_leading(Integer.to_string(n, 8), size - 1, "0") <> <<0>> end

    head = fn sum ->
      field.(name, 100) <>
        octal.(mode, 8) <>
        octal.(0, 8) <>
        octal.(0, 8) <>
        octal.(byte_size(body), 12) <>
        octal.(0, 12) <>
        sum <>
        type <>
        field.(link, 100) <> "ustar\0" <> "00" <> :binary.copy(<<0>>, 32 + 32 + 8 + 8 + 155 + 12)
    end

    sum = for <<b <- head.("        ")>>, reduce: 0, do: (acc -> acc + b)
    header = head.(String.pad_leading(Integer.to_string(sum, 8), 6, "0") <> <<0, ?\s>>)
    pad = rem(512 - rem(byte_size(body), 512), 512)
    [header, body, :binary.copy(<<0>>, pad)]
  end

  # The writes GitHub received since the last look, oldest first.
  defp github_writes, do: GitHub.take_writes()

  defp flush_github, do: GitHub.take_writes()

  # --- People

  defp team_task!(key) do
    org_id = "7c0d8f5e-1b1a-4c3e-9d55-" <> String.pad_leading("#{unique()}", 12, "0")
    shared_pool!(org_id)

    assert {:ok, %{"tenant_id" => tenant_id}} =
             Salix.Control.Tenants.create(%{"name" => "Team", "product" => "cft"})

    host = member!("host", org_id, tenant_id, nil)
    member = member!("member", org_id, tenant_id, host)
    other = member!("other", org_id, tenant_id, host)

    %{"task" => %{"id" => task_id, "group_id" => group_id}} =
      call(host, :post, "/v1/comma/workspaces/#{host.workspace["id"]}/collaborations", %{
        "people" => [member.user["id"], other.user["id"]],
        "content" => "Fix the site's flaky test",
        "client_request_id" => "snapshot-" <> key
      })
      |> json(201)

    for person <- [member, other], do: join!(person)
    %{host: host, member: member, other: other, task_id: task_id, group_id: group_id}
  end

  defp member!(name, org_id, tenant_id, host) do
    {:ok, user} =
      Accounts.create_user(%{"email" => "#{name}-#{unique()}@example.com", "name" => name})

    assert {:ok, workspace} =
             TeamWorkspaces.provision_for_member(%{
               org_id: org_id,
               org_name: "Team",
               org_salix_tenant_id: tenant_id,
               bft_user_id: user["id"],
               comma_user_id: user["id"],
               binding_id: user["id"],
               binding_version: 1,
               cap_credits: 100_000
             })

    :ok = CommaWeb.TestConvergence.workspace!(workspace["id"])
    {:ok, workspace} = Comma.Workspaces.get(workspace["id"])

    if host do
      {:ok, _grant} =
        TaskRequests.ensure_org_colleague_grant(
          Repo.get!(Workspace, workspace["id"]),
          host.user["id"]
        )
    end

    {:ok, session} = Accounts.create_session(user["id"], [])

    %{
      user: user,
      workspace: workspace,
      group_id: workspace["default_group_id"],
      org_id: org_id,
      token: session["token"]
    }
  end

  # A colleague with an active Team Workspace but no Salix Group, among the host's People.
  defp colleague!(name, org_id, host) do
    {:ok, user} = Accounts.create_user(%{"email" => "#{name}-#{unique()}@example.com"})

    {:ok, workspace} =
      TeamWorkspaces.provision_for_member(%{
        org_id: org_id,
        org_name: "Team",
        org_salix_tenant_id: SalixStore.Ids.new_tenant_id(),
        bft_user_id: user["id"],
        comma_user_id: user["id"],
        binding_id: user["id"],
        binding_version: 1
      })

    Repo.update_all(from(w in Workspace, where: w.id == ^workspace["id"]),
      set: [status: "active"]
    )

    {:ok, _grant} =
      TaskRequests.ensure_org_colleague_grant(
        Repo.get!(Workspace, workspace["id"]),
        host.user["id"]
      )

    {:ok, session} = Accounts.create_session(user["id"], [])
    %{user: user, token: session["token"]}
  end

  defp personal_host! do
    {:ok, user} = Accounts.create_user(%{"email" => "personal-host-#{unique()}@example.com"})
    workspace = create_ready_workspace!(user["id"], %{"name" => "Host"})
    :ok = CommaWeb.TestConvergence.workspace!(workspace["id"])
    workspace = CommaWeb.TestWorkers.with_default_worker!(workspace)
    {:ok, session} = Accounts.create_session(user["id"], [])
    %{user: user, workspace: workspace, token: session["token"]}
  end

  defp personal_member!(host) do
    {:ok, user} = Accounts.create_user(%{"email" => "personal-member-#{unique()}@example.com"})
    {:ok, session} = Accounts.create_session(user["id"], [])
    person = %{user: user, token: session["token"]}
    grants = "/v1/comma/workspaces/#{host.workspace["id"]}/task-request-grants"
    %{"invite_url" => url} = call(host, :post, grants, %{}) |> json(201)
    [_, token] = String.split(url, "invite=")
    call(person, :post, "/v1/comma/task-request-invites/#{token}/accept") |> json(200)
    person
  end

  defp join!(person) do
    for %{"id" => id, "status" => "invited"} <- memberships(person),
        do: call(person, :post, "/v1/comma/collaborations/#{id}/accept") |> json(200)
  end

  defp memberships(person) do
    query = if person[:workspace], do: "?workspace_id=#{person.workspace["id"]}", else: ""
    %{"data" => rows} = call(person, :get, "/v1/comma/collaborations" <> query) |> json(200)
    rows
  end

  # The tool context of a Worker round that the host's opening command woke.
  defp host_command_context(group_id, task_id, host_user_id) do
    {:ok, messages} = SalixIM.Conversations.list_group_conversation_messages(group_id, task_id)
    opening = Enum.find(messages, &(&1["user_id"] == host_user_id))

    %{
      "group_id" => group_id,
      "task_conversation_id" => task_id,
      "trusted_origin" => %{
        "provider" => "internal",
        "conversation_kind" => "agent_task",
        "conversation_id" => task_id,
        "message_id" => opening["message_id"]
      }
    }
  end

  defp shared_pool!(org_id) do
    org_account = TeamWorkspacePools.org_billing_account_id(org_id)
    now = SystemsClock.utc_now() |> DateTime.truncate(:second)
    window_start = DateTime.add(now, -3600, :second)
    window_end = DateTime.add(now, 30 * 86_400, :second)

    :ok =
      BillingCore.Accounts.ensure_account(%{
        repo: BillingCore.Repo,
        billing_account_id: org_account,
        surface: "bridge",
        product_owner_type: "organization",
        product_owner_id: org_id
      })

    {:ok, pool} = TeamWorkspacePools.ensure_pool(org_id, org_account, repo: BillingCore.Repo)

    Ecto.Adapters.SQL.query!(
      BillingCore.Repo,
      """
      INSERT INTO team_workspace_pool_windows (
        id, org_id, pool_billing_account_id, window_index, period_start, period_end, inserted_at
      ) VALUES ($1, $2, $3, 0, $4, $5, now())
      """,
      ["tpw_" <> org_id, org_id, pool.pool_billing_account_id, window_start, window_end]
    )

    {:ok, _grant} =
      Credits.issue_grant(%{
        repo: BillingCore.Repo,
        billing_account_id: pool.pool_billing_account_id,
        credits: 100_000,
        valid_from: window_start,
        expires_at: window_end,
        source_type: "team_workspace_pool",
        source_id: "snapshot-" <> org_id,
        source_event_id: "snapshot-" <> org_id,
        idempotency_key: "snapshot:" <> org_id
      })

    org_account
  end

  # --- HTTP

  defp call(person, method, path, body \\ nil),
    do:
      conn(method, path, if(body, do: Jason.encode!(body), else: ""))
      |> put_req_header("authorization", "Bearer " <> person.token)
      |> put_req_header("content-type", "application/json")
      |> CommaWeb.Router.call(CommaWeb.Router.init([]))

  defp json(conn, status) do
    assert conn.status == status, "expected #{status}, got #{conn.status}: #{conn.resp_body}"
    Jason.decode!(conn.resp_body)
  end

  defp unique, do: SystemsRuntime.Proc.unique_integer([:positive])
end
