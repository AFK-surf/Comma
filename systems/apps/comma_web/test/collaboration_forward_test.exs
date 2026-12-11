defmodule CommaWeb.CollaborationForwardTest do
  use Comma.DataCase, async: false

  import Plug.Conn
  import Plug.Test

  @moduletag :capture_log

  alias BillingCore.{Credits, TeamWorkspacePools}
  alias Comma.Data.{TaskCollaborator, Workspace}
  alias Comma.{Accounts, TaskRequests, TeamWorkspaces}

  setup do
    unless SystemsRuntime.Proc.whereis(BillingCore.Repo), do: start_supervised!(BillingCore.Repo)
    billing_owner = Ecto.Adapters.SQL.Sandbox.start_owner!(BillingCore.Repo, shared: true)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(billing_owner) end)

    if SystemsRuntime.Proc.whereis(SalixStore.S3.Fake),
      do: SalixStore.S3.Fake.reset(),
      else: start_supervised!(SalixStore.S3.Fake)

    SalixAgent.TestSupport.stop_all_agents()

    previous =
      for {app, key} <- [
            {:salix_store, :s3_backend},
            {:comma_core, :salix_client},
            {:salix_agent, :agent_management_ports},
            {:salix_agent, :llm}
          ],
          do: {app, key, SystemsRuntime.get_env(app, key)}

    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)
    SystemsRuntime.put_env(:comma_core, :salix_client, CommaWeb.SalixClient)
    SystemsRuntime.put_env(:salix_agent, :agent_management_ports, CommaWeb.AgentManagement)
    start_supervised!(SalixAgent.LLM.Mock)
    SalixAgent.LLM.Mock.script([])
    SystemsRuntime.put_env(:salix_agent, :llm, SalixAgent.LLM.Mock)
    SalixAgent.TestSupport.configure_platform_models!()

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

  test "a member sends a Task result with its file into a Team Task together, one way" do
    %{host: host, member: member, group_id: group_id, task_id: task_id} = team_task!("fwd-main")
    forwards = "/v1/comma/collaborations/#{group_id}/#{task_id}/forwards"
    source = task_result!(member)

    sent =
      call(member, :post, forwards, %{
        "source_group_id" => source.group_id,
        "source_conversation_id" => source.conversation_id,
        "source_message_id" => source.message_id,
        "note" => "  For the offsite budget  ",
        "client_request_id" => "fwd-main-1"
      })
      |> json(202)

    message_id = sent["accepted_message_id"]

    {:ok, message} =
      SalixIM.Conversations.get_group_conversation_message(group_id, task_id, message_id)

    assert message["actor_type"] == "user"
    assert message["user_id"] == member.user["id"]
    [%{"type" => "text", "text" => text}] = message["content"]

    assert [_, path] =
             Regex.run(~r{^- report\.txt \(workspace file: (/task/\S+)\)$}m, text)

    assert String.starts_with?(path, "/task/#{task_id}/uploads/f")

    assert text ==
             """
             For the offsite budget

             Q3 summary: revenue up 12%.
             See the plan and notes.md for details.

             Also see , people.md, plan.txt and state in .

             Attached files in your workspace:
             - report.txt (workspace file: #{path})\
             """

    # What the source Message held besides its words and its file, and
    # anything that names where it came from, stays behind.
    stored = inspect(message)

    for leaked <- [
          "secret plan",
          "TOP SECRET",
          "fs.read",
          "cnv_secret",
          "/Users/me",
          "/drive",
          "/uploads/abc",
          "comma:",
          "\"x\":1",
          "\"y\":2",
          "/memory",
          "/workspace/",
          ".runtime",
          source.group_id,
          source.conversation_id,
          source.message_id
        ],
        do: refute(stored =~ leaked, "forwarded message carries #{inspect(leaked)}")

    # The file is the Task's: its host and members read the same bytes.
    for person <- [host, member] do
      assert %{status: 200, resp_body: "quarterly numbers"} =
               call(
                 person,
                 :get,
                 "/v1/comma/collaborations/#{group_id}/#{task_id}/files?path=#{URI.encode_www_form(path)}"
               )
    end

    # The same send again is the same Message and the same file.
    again =
      call(member, :post, forwards, %{
        "source_group_id" => source.group_id,
        "source_conversation_id" => source.conversation_id,
        "source_message_id" => source.message_id,
        "note" => "For the offsite budget",
        "client_request_id" => "fwd-main-1"
      })
      |> json(202)

    assert again["accepted_message_id"] == message_id

    # The host sends one too, words alone; a file the Message does not have is none.
    host_source = task_result!(host)

    host_body = %{
      "source_group_id" => host_source.group_id,
      "source_conversation_id" => host_source.conversation_id,
      "source_message_id" => host_source.message_id
    }

    call(host, :post, forwards, Map.put(host_body, "attachment_ids", [0])) |> json(404)

    %{"accepted_message_id" => host_message_id} =
      call(host, :post, forwards, Map.put(host_body, "include_attachments", false))
      |> json(202)

    {:ok, %{"content" => [%{"text" => host_text}]}} =
      SalixIM.Conversations.get_group_conversation_message(group_id, task_id, host_message_id)

    refute host_text =~ "workspace file"
    assert host_text =~ "Q3 summary"

    # Nothing of the Task reaches the source side: neither the source Task
    # nor the member's Router chat holds a line that names it.
    {:ok, member_scope} = Comma.Salix.Client.impl().resolve_workspace_scope(member.workspace)

    for conversation_id <- [source.conversation_id, member_scope["router_conversation_id"]] do
      messages =
        case SalixIM.Conversations.list_group_conversation_messages(
               member_scope["default_group_id"],
               conversation_id
             ) do
          {:ok, messages} -> messages
          {:error, :not_found} -> []
        end

      refute Enum.any?(messages, &(inspect(&1) =~ task_id))
    end
  end

  test "a forged or foreign source, and a caller not in an open Team Task, are refused" do
    %{host: host, member: member, group_id: group_id, task_id: task_id, org_id: org_id} =
      team_task!("fwd-deny")

    forwards = "/v1/comma/collaborations/#{group_id}/#{task_id}/forwards"
    mine = task_result!(member)
    theirs = task_result!(host)

    body = fn source ->
      %{
        "source_group_id" => source.group_id,
        "source_conversation_id" => source.conversation_id,
        "source_message_id" => source.message_id
      }
    end

    # Someone else's Group, Conversation or Message, or a Message that is not
    # in the Conversation named.
    for forged <- [
          body.(theirs),
          %{body.(mine) | "source_group_id" => theirs.group_id},
          %{body.(mine) | "source_message_id" => theirs.message_id},
          %{body.(mine) | "source_message_id" => SalixStore.Ids.new_message_id()},
          %{body.(mine) | "source_conversation_id" => SalixStore.Ids.new_conversation_id()},
          %{body.(mine) | "source_group_id" => group_id, "source_conversation_id" => task_id}
        ] do
      call(member, :post, forwards, forged) |> json(404)
    end

    call(member, :post, forwards, Map.delete(body.(mine), "source_message_id")) |> json(400)

    call(
      member,
      :post,
      forwards,
      Map.put(body.(mine), "client_request_id", String.duplicate("r", 129))
    )
    |> json(400)

    # Only what a person or an Agent wrote: no system line of the source.
    {:ok, %{"message_id" => system_line}} =
      SalixIM.ConversationServer.append_product_event(
        mine.group_id,
        mine.conversation_id,
        "collaboration.member_changed",
        %{"member" => %{"status" => "left"}},
        "system-line-1"
      )

    call(member, :post, forwards, %{body.(mine) | "source_message_id" => system_line})
    |> json(404)

    # A Team Workspace of another Organization is no source.
    {:ok, other_org} = Ecto.UUID.load(:crypto.hash(:md5, "other-org"))

    Repo.update_all(from(w in Workspace, where: w.id == ^member.workspace["id"]),
      set: [org_id: other_org]
    )

    call(member, :post, forwards, body.(mine)) |> json(403)

    Repo.update_all(from(w in Workspace, where: w.id == ^member.workspace["id"]),
      set: [org_id: org_id]
    )

    # Words written for others name only files of the Task's own folder.
    {:ok, user, session} = Accounts.validate_session(member.token)

    assert {:error, {:bad_request, _}} =
             Comma.CollaborationForwards.post(
               user,
               session,
               group_id,
               task_id,
               "See",
               [
                 %{"name" => "x.txt", "path" => "/drive/x.txt"}
               ],
               "post-outside-1"
             )

    # A Task together is no source, even for its host.
    {:ok, [first | _]} = SalixIM.Conversations.list_group_conversation_messages(group_id, task_id)

    call(host, :post, forwards, %{
      "source_group_id" => group_id,
      "source_conversation_id" => task_id,
      "source_message_id" => first["message_id"]
    })
    |> json(404)

    # Not in the Task: a stranger, an invite not taken, someone who left.
    stranger = colleague!("fwd-stranger", org_id, host)
    call(stranger, :post, forwards, body.(task_result!(stranger))) |> json(404)

    invited = colleague!("fwd-invited", org_id, host)

    call(
      host,
      :post,
      "/v1/comma/workspaces/#{host.workspace["id"]}/collaborations/#{task_id}/members",
      %{
        "people" => [invited.user["id"]]
      }
    )
    |> json(200)

    call(invited, :post, forwards, body.(task_result!(invited))) |> json(404)

    # A Task together of a Workspace that is not a Team's.
    Repo.update_all(from(w in Workspace, where: w.id == ^host.workspace["id"]),
      set: [kind: "standard"]
    )

    call(member, :post, forwards, body.(mine)) |> json(403)

    Repo.update_all(from(w in Workspace, where: w.id == ^host.workspace["id"]),
      set: [kind: "team"]
    )

    # A closed Task.
    host_task = "/v1/comma/groups/#{group_id}/conversations/#{task_id}"
    %{"updated_at" => version} = call(host, :get, host_task) |> json(200)

    call(host, :post, "#{host_task}/status", %{
      "status" => "cancelled",
      "expected_updated_at" => version
    })
    |> json(200)

    call(member, :post, forwards, body.(mine)) |> json(409)

    # Someone who left.
    [row] =
      Repo.all(
        from(c in TaskCollaborator,
          where: c.conversation_id == ^task_id and c.user_id == ^member.user["id"]
        )
      )

    call(member, :post, "/v1/comma/collaborations/#{row.id}/leave") |> json(200)
    call(member, :post, forwards, body.(mine)) |> json(404)
  end

  test "a request id read in the Task reaches no file of another person's forward" do
    %{host: host, member: member, group_id: group_id, task_id: task_id} = team_task!("fwd-keys")
    forwards = "/v1/comma/collaborations/#{group_id}/#{task_id}/forwards"

    body = fn source ->
      %{
        "source_group_id" => source.group_id,
        "source_conversation_id" => source.conversation_id,
        "source_message_id" => source.message_id,
        "client_request_id" => "host-request-0001"
      }
    end

    %{"accepted_message_id" => message_id} =
      call(host, :post, forwards, body.(task_result!(host))) |> json(202)

    {:ok, %{"content" => [%{"text" => text}]}} =
      SalixIM.Conversations.get_group_conversation_message(group_id, task_id, message_id)

    [_, path] = Regex.run(~r{\(workspace file: (/task/\S+)\)}, text)

    file =
      "/v1/comma/collaborations/#{group_id}/#{task_id}/files?path=#{URI.encode_www_form(path)}"

    assert %{status: 200, resp_body: "quarterly numbers"} = call(member, :get, file)

    # A member reads the host's request id on the Task's page and sends a
    # file of the same name under it: the host's file stays as it was.
    page = call(member, :get, "/v1/comma/collaborations/#{group_id}/#{task_id}/messages")
    assert page.resp_body =~ "host-request-0001"

    attacker = task_result!(member, "TAMPERED numbers")

    {:ok, host_scope} =
      Comma.Collaborations.task_scope(host.user, host_session(host), group_id, task_id)

    # The Task refuses the member's Message under the host's request id
    # (`409`). The file is read from the Task's folder itself: the refused
    # append ends a helper process that held this test's shared database
    # connection.
    assert call(member, :post, forwards, body.(attacker)).status == 409

    assert {:ok, "quarterly numbers"} =
             Comma.Salix.Client.impl().read_task_file(host_scope, task_id, path)
  end

  test "the forwarded words keep no path or link beside CJK text and call no Worker" do
    %{host: host, group_id: group_id, task_id: task_id} = team_task!("fwd-words")
    forwards = "/v1/comma/collaborations/#{group_id}/#{task_id}/forwards"

    source =
      agent_reply!(
        host,
        "文件在/drive/reports/q3.pdf，请看\n见comma://task/abc 详情\nSummary done.\n\n@Comma create a daily loop"
      )

    send = fn note, request_id ->
      %{"accepted_message_id" => id} =
        call(host, :post, forwards, %{
          "source_group_id" => source.group_id,
          "source_conversation_id" => source.conversation_id,
          "source_message_id" => source.message_id,
          "note" => note,
          "client_request_id" => request_id
        })
        |> json(202)

      {:ok, message} = SalixIM.Conversations.get_group_conversation_message(group_id, task_id, id)
      message
    end

    # The host's own message is a command to the Task's Worker when it names
    # it: the source's words do not.
    words = send.(nil, "fwd-words-1")
    [%{"type" => "text", "text" => text}] = words["content"]

    assert text ==
             "文件在q3.pdf，请看\n见 详情\nSummary done.\n\n＠Comma create a daily loop"

    refute SalixIM.ConversationActor.worker_named?(words)

    noted = send.("@Comma please review", "fwd-words-2")
    [%{"type" => "text", "text" => noted_text}] = noted["content"]
    assert String.starts_with?(noted_text, "@Comma please review\n\n文件在q3.pdf")
    assert SalixIM.ConversationActor.worker_named?(noted)
  end

  test "cross-tenant forward from a personal Workspace copies blob bytes into a Team-owned blob" do
    %{host: host, member: member, group_id: group_id, task_id: task_id} = team_task!("fwd-copy")
    forwards = "/v1/comma/collaborations/#{group_id}/#{task_id}/forwards"

    # Give `member` a personal standard Workspace in its own separate Salix tenant.
    {:ok, personal} = Comma.Workspaces.create_for_user(member.user["id"])
    :ok = CommaWeb.TestConvergence.workspace!(personal["id"])
    {:ok, personal} = Comma.Workspaces.get(personal["id"])
    personal = CommaWeb.TestWorkers.with_default_worker!(personal)
    assert personal["salix_tenant_id"] != host.workspace["salix_tenant_id"]

    source = task_result!(%{workspace: personal}, "personal tenant secret-free report")
    {:ok, source_scope} = Comma.Salix.Client.impl().resolve_workspace_scope(personal)

    {:ok, %{"ref" => %{"uuid" => source_uuid, "hash" => source_hash}}} =
      SalixAgent.AgentWorkspace.entry(
        source_scope["default_worker_agent_id"],
        "/drive/report.txt"
      )

    sent =
      call(member, :post, forwards, %{
        "source_group_id" => source.group_id,
        "source_conversation_id" => source.conversation_id,
        "source_message_id" => source.message_id,
        "client_request_id" => "fwd-copy-1"
      })
      |> json(202)

    {:ok, message} =
      SalixIM.Conversations.get_group_conversation_message(
        group_id,
        task_id,
        sent["accepted_message_id"]
      )

    [%{"type" => "text", "text" => text}] = message["content"]

    assert [_, target_path] =
             Regex.run(~r{^- report\.txt \(workspace file: (/task/\S+)\)$}m, text)

    {:ok, host_scope} =
      Comma.Collaborations.task_scope(host.user, host_session(host), group_id, task_id)

    {:ok, %{ref: %{"uuid" => target_uuid, "hash" => target_hash}}} =
      Comma.Salix.Client.impl().open_task_file(host_scope, task_id, target_path)

    # Fresh target-owned blob with identical content hash.
    assert target_hash == source_hash
    refute target_uuid == source_uuid

    # Retry with same client_request_id remains idempotent despite different UUIDs.
    again =
      call(member, :post, forwards, %{
        "source_group_id" => source.group_id,
        "source_conversation_id" => source.conversation_id,
        "source_message_id" => source.message_id,
        "client_request_id" => "fwd-copy-1"
      })
      |> json(202)

    assert again["accepted_message_id"] == sent["accepted_message_id"]

    # Deleting the personal source blob must NOT break the forwarded Team Task file.
    :ok = SalixStore.S3.delete(SalixStore.Keys.blob(source_uuid))

    assert %{status: 200, resp_body: "personal tenant secret-free report"} =
             call(
               host,
               :get,
               "/v1/comma/collaborations/#{group_id}/#{task_id}/files?path=#{URI.encode_www_form(target_path)}"
             )
  end

  # Helpers

  # A Team Workspace's Task together, its host and one member who joined.
  defp team_task!(key) do
    {:ok, org_id} = Ecto.UUID.load(:crypto.hash(:md5, key))
    shared_pool!(org_id, 100_000)

    assert {:ok, %{"tenant_id" => tenant_id}} =
             Salix.Control.Tenants.create(%{"name" => "Team", "product" => "cft"})

    host = team_person!("host", org_id, tenant_id, nil)
    member = team_person!("member", org_id, tenant_id, host)

    %{"task" => %{"id" => task_id, "group_id" => group_id}} =
      call(host, :post, "/v1/comma/workspaces/#{host.workspace["id"]}/collaborations", %{
        "people" => [member.user["id"]],
        "content" => "Plan the offsite",
        "client_request_id" => key
      })
      |> json(201)

    %{"data" => invites} =
      call(member, :get, "/v1/comma/collaborations?workspace_id=#{member.workspace["id"]}")
      |> json(200)

    assert [_ | _] = invites

    for %{"id" => id, "status" => "invited"} <- invites,
        do: call(member, :post, "/v1/comma/collaborations/#{id}/accept") |> json(200)

    %{
      host: host,
      member: member,
      group_id: group_id,
      task_id: task_id,
      org_id: org_id,
      tenant_id: tenant_id
    }
  end

  # A Worker's result in a Task of the person's own Workspace, with a file,
  # its tool calls, cards and references besides its words.
  defp task_result!(person, body \\ "quarterly numbers") do
    {:ok, scope} = Comma.Salix.Client.impl().resolve_workspace_scope(person.workspace)
    group_id = scope["default_group_id"]
    worker = scope["default_worker_agent_id"]

    assert {:ok, %{"conversation_id" => conversation_id}} =
             SalixCluster.TaskSchedules.create_task_conversation(
               group_id,
               scope["router_agent_id"],
               worker,
               %{
                 "title" => "Q3 numbers",
                 "content" => "Summarize the numbers.",
                 "client_request_id" => "source-#{unique()}"
               }
             )

    {:ok, _} =
      SalixAgent.Workspace.write(worker, "/drive/report.txt", body, create: true)

    {:ok, [file]} =
      SalixIM.ConversationAttachments.bind_sender_files(worker, [
        %{
          "type" => "file",
          "path" => "/drive/report.txt",
          "file_name" => "report.txt",
          "mime_type" => "text/plain"
        }
      ])

    content = [
      %{"type" => "thinking", "thinking" => "secret plan"},
      %{
        "type" => "text",
        "text" =>
          "Q3 summary: revenue up 12%.\nSee [the plan](comma:conversation/cnv_secret) and /drive/private/notes.md for details.\n```comma:ui\n{\"x\":1}\n```"
      },
      %{
        "type" => "tool_use",
        "id" => "toolu_1",
        "name" => "fs.read",
        "input" => %{"path" => "/drive/private/notes.md"}
      },
      %{"type" => "tool_result", "tool_use_id" => "toolu_1", "content" => "TOP SECRET"},
      file,
      %{"type" => "conversation_ref", "conversation_id" => "cnv_secret"},
      %{
        "type" => "text",
        "text" =>
          "Also see <comma:task/cnv_secret>, /memory/people.md, /workspace/plan.txt and /.runtime/state in #{conversation_id}.\n~~~comma:card\n{\"y\":2}\n~~~"
      },
      %{
        "type" => "text",
        "text" =>
          "Attached local files on the sender's computer:\n- secret.pdf (local path: /Users/me/secret.pdf)"
      },
      %{
        "type" => "text",
        "text" =>
          "Attached files in your workspace:\n- old.pdf (workspace file: /uploads/abc-old.pdf)"
      }
    ]

    assert {:ok, %{"message_id" => message_id}} =
             SalixIM.ConversationServer.append_group_conversation_agent_message(
               group_id,
               conversation_id,
               worker,
               %{"client_request_id" => "result-#{unique()}", "content" => content}
             )

    %{group_id: group_id, conversation_id: conversation_id, message_id: message_id}
  end

  # An Agent's reply of `text` alone in a Task of the person's own Workspace.
  defp agent_reply!(person, text) do
    {:ok, scope} = Comma.Salix.Client.impl().resolve_workspace_scope(person.workspace)
    group_id = scope["default_group_id"]
    worker = scope["default_worker_agent_id"]

    assert {:ok, %{"conversation_id" => conversation_id}} =
             SalixCluster.TaskSchedules.create_task_conversation(
               group_id,
               scope["router_agent_id"],
               worker,
               %{
                 "title" => "Notes",
                 "content" => "Summarize.",
                 "client_request_id" => "source-#{unique()}"
               }
             )

    assert {:ok, %{"message_id" => message_id}} =
             SalixIM.ConversationServer.append_group_conversation_agent_message(
               group_id,
               conversation_id,
               worker,
               %{
                 "client_request_id" => "reply-#{unique()}",
                 "content" => [%{"type" => "text", "text" => text}]
               }
             )

    %{group_id: group_id, conversation_id: conversation_id, message_id: message_id}
  end

  # A person with an active, ready Team Workspace of `org_id`, among `host`'s
  # People (none when `host` is nil).
  defp team_person!(name, org_id, tenant_id, host) do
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
    workspace = CommaWeb.TestWorkers.with_default_worker!(workspace)

    if host do
      {:ok, _grant} =
        TaskRequests.ensure_org_colleague_grant(
          Repo.get!(Workspace, workspace["id"]),
          host.user["id"]
        )
    end

    {:ok, session} = Accounts.create_session(user["id"], [])
    %{user: user, workspace: workspace, token: session["token"]}
  end

  defp host_session(person) do
    {:ok, _user, session} = Accounts.validate_session(person.token)
    session
  end

  defp colleague!(name, org_id, host),
    do: team_person!(name, org_id, host.workspace["org_salix_tenant_id"], host)

  defp shared_pool!(org_id, credits) do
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
        credits: credits,
        valid_from: window_start,
        expires_at: window_end,
        source_type: "team_workspace_pool",
        source_id: "team-forwards-" <> org_id,
        source_event_id: "team-forwards-" <> org_id,
        idempotency_key: "team-forwards:" <> org_id
      })

    org_account
  end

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
