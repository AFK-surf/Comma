defmodule CommaWeb.CollaborationTest do
  use Comma.DataCase, async: false
  use SalixAgent.TestSupport.Settle, scope: ["Elixir.CommaWeb", "Elixir.Comma"]
  use Oban.Testing, repo: Comma.Repo

  @moduletag :capture_log

  alias SalixAgent.LLM.Mock

  @admin_token "test-token"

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
            {:salix_agent, :im_provider_mod},
            {:salix_agent, :llm},
            {:comma_core, :salix_client},
            {:comma_web, :api_token}
          ],
          do: {app, key, SystemsRuntime.get_env(app, key)}

    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)
    SystemsRuntime.put_env(:comma_web, :api_token, @admin_token)
    SystemsRuntime.put_env(:comma_core, :salix_client, CommaWeb.SalixClient)
    SystemsRuntime.put_env(:salix_agent, :im_provider_mod, Salix.Bindings.AgentIMProvider)
    start_supervised!(Mock)
    SystemsRuntime.put_env(:salix_agent, :llm, Mock)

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

  test "a member reaches the one Task they joined, as data, until the host removes them" do
    host = person("host", workspace: true)
    member = person("member")
    stranger = person("stranger")
    linked!(host, member)
    # The Task's usage is the host Workspace's: a member writes on its credits.
    grant_credits!(host.workspace)
    home_group_id = host.workspace["default_group_id"]
    start = "/v1/comma/workspaces/#{host.workspace["id"]}/collaborations"

    # Only people of the host's People can be invited, and only by the host.
    req(host, :post, start, json: started([stranger.user["id"]], "c-1")) |> expect_status(400)
    req(member, :post, start, json: started([member.user["id"]], "c-2")) |> expect_status(403)

    %{"task" => %{"id" => task_id, "group_id" => group_id}} =
      req(host, :post, start, json: started([member.user["id"]], "c-3")) |> expect_status(201)

    # Each Collaborative Task gets its own dedicated hidden, router-less Salix Group.
    assert is_binary(group_id) and group_id != home_group_id
    {:ok, collab_group} = Salix.Control.Groups.get(group_id)
    assert collab_group["purpose"] == "collaboration"
    assert collab_group["hidden"] == true
    assert is_nil(collab_group["router_agent_id"])

    # The host's Workspace task list and task_summaries include hosted collaboration tasks
    # along with their resolved model (queried in the collaboration Task's own Group).
    %{"data" => host_tasks} =
      req(host, :get, "/v1/comma/groups/#{home_group_id}/conversations") |> expect_status(200)

    hosted_row = Enum.find(host_tasks, &(&1["id"] == task_id and &1["group_id"] == group_id))
    assert hosted_row != nil
    assert hosted_row["model"] == %{"kind" => "platform"}

    %{"data" => summaries} =
      req(host, :get, "/v1/comma/groups/#{home_group_id}/task-summaries?ids=#{task_id}")
      |> expect_status(200)

    summary_row = Enum.find(summaries, &(&1["id"] == task_id and &1["group_id"] == group_id))
    assert summary_row != nil
    assert summary_row["model"] == %{"kind" => "platform"}

    # A retried start answers the same Task and same isolated Group.
    assert %{"task" => %{"id" => ^task_id, "group_id" => ^group_id}} =
             req(host, :post, start, json: started([member.user["id"]], "c-3"))
             |> expect_status(201)

    # A retry cannot add anyone: the members are fixed when the Task starts.
    other = person("other")
    linked!(host, other)

    req(host, :post, start, json: started([member.user["id"], other.user["id"]], "c-3"))
    |> expect_status(409)

    # Its own Worker runs it, never the Group's Task agent, with the
    # collaboration tool policy; the host's Router receives nothing of it.
    {:ok, task} = SalixIM.Conversations.get_group_conversation_record(group_id, task_id)
    {:ok, task_agent} = SalixAgent.TaskAgent.get(home_group_id)
    worker = task["task_worker_agent_id"]
    assert is_binary(worker) and worker != task_agent
    {:ok, worker_record} = SalixAgent.Control.get_record(worker)
    assert worker_record["purpose"] == SalixAgent.CollaborationPolicy.purpose()
    assert %{"collaboration" => %{"host_user_id" => _}} = task["metadata"]

    # What the host started it with starts the Worker, though it names no one.
    {:ok, opened} = SalixIM.Conversations.list_group_conversation_messages(group_id, task_id)
    opening = Enum.find(opened, &(&1["user_id"] == host.user["id"]))
    assert opening["user_name"] == "host"
    assert get_in(opening, ["metadata", "task_command"]) == true
    refute get_in(opening, ["metadata", "context_only"])

    # Its host can neither move it off Comma's own model (onto their machine or
    # account, which its members' words would then drive) nor publish it.
    host_task_path = "/v1/comma/groups/#{group_id}/conversations/#{task_id}"

    assert %{"code" => "task_run_refused"} =
             req(host, :put, "#{host_task_path}/run",
               json: %{"runs_on" => %{"kind" => "salix"}, "model" => nil}
             ).body

    req(host, :put, "#{host_task_path}/share") |> expect_status(400)

    # Its purpose, which selects that policy, is fixed.
    assert {:error, {:bad_request, _}} =
             SalixAgent.Control.configure(
               worker,
               %{"purpose" => "anything"},
               worker_record["tenant_id"]
             )

    # It is no Agent of the Workspace's lists.
    {:ok, %{items: agents}} =
      SalixAgent.Control.page_agents(worker_record["tenant_id"], group_id)

    refute Enum.any?(agents, &(&1["agent_id"] == worker))

    {:ok, %{"participants" => participants}} =
      SalixIM.Conversations.list_group_conversation_participants(group_id, task_id)

    assert is_nil(Enum.find(participants, &(&1["role_label"] == "delegator")))

    # An invite gives no access until it is accepted.
    task_path = "/v1/comma/collaborations/#{group_id}/#{task_id}"
    req(member, :get, task_path) |> expect_status(404)

    assert %{"data" => [%{"id" => invite, "status" => "invited", "host" => %{"name" => "host"}}]} =
             req(member, :get, "/v1/comma/collaborations") |> expect_status(200)

    req(stranger, :post, "/v1/comma/collaborations/#{invite}/accept") |> expect_status(404)
    req(member, :post, "/v1/comma/collaborations/#{invite}/accept") |> expect_status(200)

    assert %{"id" => ^task_id} = req(member, :get, task_path) |> expect_status(200)

    # Words alone: nothing of the host's Workspace (its skills, devices or a
    # message type) comes with what a member writes.
    req(member, :post, "#{task_path}/messages",
      json: %{
        "content" => "My dates are 3-5 March",
        "client_request_id" => "m-1",
        "skills" => [%{"id" => "host-skill"}],
        "client_device_id" => "dev_host",
        "message_type" => "task_command"
      }
    )
    |> expect_status(202)

    # As the app sends it: a `message` (here content blocks). Its text passes;
    # a local file of the host's machine does not.
    req(member, :post, "#{task_path}/messages",
      json: %{
        "message" => %{
          "content" => [
            %{"type" => "text", "text" => "Under 300k yen please"},
            %{"type" => "local_file", "local_file_ref" => "lf_host", "display_name" => "a.txt"}
          ]
        },
        "client_request_id" => "m-app"
      }
    )
    |> expect_status(202)

    req(member, :post, "#{task_path}/messages",
      json: %{"message" => %{"type" => "text", "text" => " "}}
    )
    |> expect_status(400)

    # What a member writes is data the Worker reads, never a Task command.
    {:ok, messages} = SalixIM.Conversations.list_group_conversation_messages(group_id, task_id)

    assert Enum.find(
             messages,
             &(&1["content"] == [%{"type" => "text", "text" => "Under 300k yen please"}] and
                 &1["user_id"] == member.user["id"])
           )

    written =
      Enum.find(
        messages,
        &(&1["content"] == [%{"type" => "text", "text" => "My dates are 3-5 March"}])
      )

    assert written["actor_type"] == "user" and written["user_id"] == member.user["id"]
    assert written["user_name"] == "member"
    refute get_in(written, ["metadata", "task_command"])
    refute get_in(written, ["metadata", "message_type"])
    refute get_in(written, ["metadata", "skills"])
    refute get_in(written, ["metadata", "client_device"])

    # People talk among themselves: a Message that does not name the Worker
    # reaches it as context, without waking it.
    assert get_in(written, ["metadata", "context_only"]) == true

    # The member reaches nothing else of the host's Group: not its Group
    # routes, not the host's Router chat, not another Task.
    req(member, :get, "/v1/comma/groups/#{group_id}/conversations") |> expect_status(404)

    req(member, :get, "/v1/comma/groups/#{group_id}/conversations/#{task_id}")
    |> expect_status(404)

    req(member, :post, "/v1/comma/groups/#{group_id}/conversations/#{task_id}/accept")
    |> expect_status(404)

    router_chat = host.workspace["router_conversation_id"]
    req(member, :get, "/v1/comma/collaborations/#{group_id}/#{router_chat}") |> expect_status(404)

    %{"task" => %{"id" => other_id}} =
      req(host, :post, start, json: started([member.user["id"]], "c-4")) |> expect_status(201)

    req(member, :get, "/v1/comma/collaborations/#{group_id}/#{other_id}") |> expect_status(404)

    # Done, the host names the Worker again: the same work goes on, and the
    # Task is active again. A member naming it does not reopen it.
    host_task = "/v1/comma/groups/#{group_id}/conversations/#{task_id}"
    %{"updated_at" => version} = req(host, :get, host_task) |> expect_status(200)

    req(host, :post, "#{host_task}/status",
      json: %{"status" => "completed", "expected_updated_at" => version}
    )
    |> expect_status(200)

    req(member, :post, "#{task_path}/messages",
      json: %{"content" => "@Worker one more venue?", "client_request_id" => "m-3"}
    )
    |> expect_status(202)

    assert %{"status" => "completed"} = req(host, :get, host_task) |> expect_status(200)

    # ... nor wakes the Worker: in a done Task a member naming it is context.
    {:ok, after_done} = SalixIM.Conversations.list_group_conversation_messages(group_id, task_id)

    named =
      Enum.find(
        after_done,
        &(&1["content"] == [%{"type" => "text", "text" => "@Worker one more venue?"}])
      )

    assert get_in(named, ["metadata", "context_only"]) == true

    # Ending it by hand tells no Router: nothing of the host's Router shows
    # among the people's messages.
    {:ok, ended} = SalixIM.Conversations.list_group_conversation_messages(group_id, task_id)
    refute Enum.any?(ended, &(get_in(&1, ["metadata", "message_type"]) == "task_manual_status"))

    req(host, :post, "#{host_task}/messages",
      json: %{
        "message" => %{"type" => "text", "text" => "@Worker add a rainy-day option"},
        "client_request_id" => "h-2"
      }
    )
    |> expect_status(202)

    assert %{"status" => "active"} = req(host, :get, host_task) |> expect_status(200)

    # Cancelled behaves the same as completed: a member naming the Worker stays
    # context_only and never wakes or reopens it, while the host can reopen it.
    %{"updated_at" => cancel_version} = req(host, :get, host_task) |> expect_status(200)

    req(host, :post, "#{host_task}/status",
      json: %{"status" => "cancelled", "expected_updated_at" => cancel_version}
    )
    |> expect_status(200)

    req(member, :post, "#{task_path}/messages",
      json: %{"content" => "@Worker still cancelled?", "client_request_id" => "m-cancel"}
    )
    |> expect_status(202)

    assert %{"status" => "cancelled"} = req(host, :get, host_task) |> expect_status(200)

    {:ok, after_cancel} =
      SalixIM.Conversations.list_group_conversation_messages(group_id, task_id)

    cancelled_named =
      Enum.find(
        after_cancel,
        &(&1["content"] == [%{"type" => "text", "text" => "@Worker still cancelled?"}])
      )

    assert get_in(cancelled_named, ["metadata", "context_only"]) == true

    req(host, :post, "#{host_task}/messages",
      json: %{
        "message" => %{"type" => "text", "text" => "@Worker reopen after cancel"},
        "client_request_id" => "h-cancel-reopen"
      }
    )
    |> expect_status(202)

    assert %{"status" => "active"} = req(host, :get, host_task) |> expect_status(200)

    # A Loop is the host's to start: the host's words count as its command,
    # a member's do not.
    {:ok, said} = SalixIM.Conversations.list_group_conversation_messages(group_id, task_id)

    message_id = fn text ->
      Enum.find(said, &(&1["content"] == [%{"type" => "text", "text" => text}]))["message_id"]
    end

    origin = fn id ->
      %{
        group_id: group_id,
        acting: {:person, %{"conversation_id" => task_id, "message_id" => id}, nil}
      }
    end

    assert SalixIM.CollaborationCommand.host_command?(
             origin.(message_id.("@Worker add a rainy-day option"))
           )

    refute SalixIM.CollaborationCommand.host_command?(
             origin.(message_id.("@Worker one more venue?"))
           )

    # The host's words that asked no one are context only, and a round a member
    # also woke is not the host's alone.
    req(host, :post, "#{host_task}/messages",
      json: %{
        "message" => %{"type" => "text", "text" => "Lunch at noon?"},
        "client_request_id" => "h-3"
      }
    )
    |> expect_status(202)

    req(member, :post, "#{task_path}/messages",
      json: %{"content" => "@Worker check it every hour", "client_request_id" => "m-4"}
    )
    |> expect_status(202)

    {:ok, said} = SalixIM.Conversations.list_group_conversation_messages(group_id, task_id)

    wake = fn text ->
      Enum.find(said, &(&1["content"] == [%{"type" => "text", "text" => text}]))["message_id"]
    end

    refute SalixIM.CollaborationCommand.host_command?(
             origin.(wake.("@Worker check it every hour"))
           )

    aside =
      Enum.find(said, &(&1["content"] == [%{"type" => "text", "text" => "Lunch at noon?"}]))[
        "message_id"
      ]

    refute SalixIM.CollaborationCommand.host_command?(origin.(aside))

    refute SalixIM.CollaborationCommand.host_command?(
             Map.put(
               origin.(message_id.("@Worker add a rainy-day option")),
               :trusted_origins,
               [
                 %{
                   "conversation_id" => task_id,
                   "message_id" => wake.("@Worker check it every hour")
                 }
               ]
             )
           )

    # A member reads the Task's attachments by its own route: a message with
    # none has none to read, and no one else reads them there.
    [%{"message_id" => first_message} | _] = after_done

    req(member, :get, "#{task_path}/messages/#{first_message}/attachments/0")
    |> expect_status(404)

    req(stranger, :get, "#{task_path}/messages/#{first_message}/attachments/0")
    |> expect_status(404)

    # A file the Worker sends into the Task: its members read it as its host does.
    {:ok, _event} =
      SalixAgent.AgentWorkspace.prepare_write(worker, "/task/plan.pdf", "%PDF plan")
      |> then(fn {:ok, event} ->
        {:ok, _} =
          SalixAgent.AgentWorkspace.seed_operation(worker, "collab-file", %{}, [event])

        {:ok, event}
      end)

    {:ok, content} =
      SalixIM.ConversationAttachments.bind_sender_files(worker, [
        %{"type" => "file", "path" => "/task/plan.pdf", "file_name" => "plan.pdf"}
      ])

    {:ok, %{"message_id" => file_message}} =
      SalixIM.ConversationServer.append_group_conversation_agent_message(
        group_id,
        task_id,
        worker,
        %{"client_request_id" => "collab-file", "content" => content}
      )

    file_url = "#{task_path}/messages/#{file_message}/attachments/0"
    assert req(member, :get, file_url, decode_body: false).body == "%PDF plan"
    assert %{"url" => _} = req(member, :post, file_url <> "/media") |> expect_status(200)
    req(stranger, :get, file_url) |> expect_status(404)

    # A member puts a file in the Task's own folder: its host, its members and
    # its Worker read it there; no one else does, and nothing outside it.
    files = "#{task_path}/files"

    %{"path" => brief, "name" => "brief.pdf", "size" => 10} =
      req(member, :post, files <> "?name=brief.pdf",
        body: "%PDF brief",
        headers: [{"content-type", "application/octet-stream"}]
      )
      |> expect_status(201)

    assert String.starts_with?(brief, "/task/#{task_id}/uploads/")

    for reader <- [member, host] do
      assert req(reader, :get, files <> "?path=" <> URI.encode_www_form(brief),
               decode_body: false
             ).body ==
               "%PDF brief"
    end

    req(stranger, :get, files <> "?path=" <> URI.encode_www_form(brief)) |> expect_status(404)

    req(member, :get, files <> "?path=" <> URI.encode_www_form("/task/../notes.md"))
    |> expect_status(404)

    req(member, :get, files <> "?path=" <> URI.encode_www_form("/notes.md")) |> expect_status(404)
    assert {:ok, "%PDF brief"} = SalixAgent.Workspace.read(worker, brief)

    # A page or picture someone puts there never runs as this origin's page:
    # it downloads, unsniffed, with no script allowed.
    %{"path" => page} =
      req(member, :post, files <> "?name=steal.svg",
        body: "<svg onload='alert(1)'/>",
        headers: [{"content-type", "application/octet-stream"}]
      )
      |> expect_status(201)

    served = req(host, :get, files <> "?path=" <> URI.encode_www_form(page), decode_body: false)
    assert served.status == 200
    assert ["application/octet-stream" <> _] = Req.Response.get_header(served, "content-type")
    assert ["attachment" <> _] = Req.Response.get_header(served, "content-disposition")
    assert ["nosniff"] = Req.Response.get_header(served, "x-content-type-options")

    assert ["default-src 'none'; sandbox"] =
             Req.Response.get_header(served, "content-security-policy")

    # Both see what is in the folder, uploads by the names they were given,
    # newest first, and what its Worker wrote there; and both open the latter.
    {:ok, _} = SalixAgent.Workspace.write(worker, "/task/report.md", "# Venues")

    for reader <- [member, host] do
      %{"files" => listed} = req(reader, :get, files) |> expect_status(200)

      assert [%{"name" => "steal.svg"}, %{"name" => "brief.pdf", "path" => ^brief}] =
               Enum.filter(listed, & &1["uploaded"])

      assert Enum.any?(listed, &(&1["path"] == "/task/report.md" and &1["name"] == "report.md"))

      assert req(reader, :get, files <> "?path=" <> URI.encode_www_form("/task/report.md"),
               decode_body: false
             ).body == "# Venues"
    end

    req(stranger, :get, files) |> expect_status(404)

    # The host takes the member out: their access ends at once.
    req(member, :delete, "#{start}/#{task_id}/members/#{member.user["id"]}") |> expect_status(403)
    req(host, :delete, "#{start}/#{task_id}/members/#{member.user["id"]}") |> expect_status(200)
    req(member, :get, task_path) |> expect_status(404)
    req(member, :get, file_url) |> expect_status(404)

    req(member, :get, "#{task_path}/files?path=" <> URI.encode_www_form(brief))
    |> expect_status(404)

    req(member, :get, files) |> expect_status(404)

    req(member, :post, "#{task_path}/messages",
      json: %{"content" => "still here?", "client_request_id" => "m-2"}
    )
    |> expect_status(404)

    assert %{"data" => [%{"status" => "removed", "person" => person}]} =
             req(host, :get, "#{start}/#{task_id}/members") |> expect_status(200)

    # Members are shown by name and avatar, never by email.
    refute Map.has_key?(person, "email")

    # The Task says so to its people, as product state no Agent reads.
    assert member_changes(group_id, task_id) == [{member.user["id"], "removed"}]
  end

  test "a member who leaves, or declines, reads the Task no more" do
    host = person("host2", workspace: true)
    member = person("member2")
    linked!(host, member)
    start = "/v1/comma/workspaces/#{host.workspace["id"]}/collaborations"

    %{"task" => %{"id" => first, "group_id" => first_group}} =
      req(host, :post, start, json: started([member.user["id"]], "l-1")) |> expect_status(201)

    %{"task" => %{"id" => second, "group_id" => second_group}} =
      req(host, :post, start, json: started([member.user["id"]], "l-2")) |> expect_status(201)

    invites = req(member, :get, "/v1/comma/collaborations") |> expect_status(200)
    id_of = fn task -> Enum.find(invites["data"], &(&1["task"]["id"] == task))["id"] end

    req(member, :post, "/v1/comma/collaborations/#{id_of.(first)}/accept") |> expect_status(200)
    req(member, :post, "/v1/comma/collaborations/#{id_of.(first)}/leave") |> expect_status(200)
    req(member, :get, "/v1/comma/collaborations/#{first_group}/#{first}") |> expect_status(404)
    # Leaving is final: the invite cannot be accepted again.
    req(member, :post, "/v1/comma/collaborations/#{id_of.(first)}/accept") |> expect_status(409)
    assert member_changes(first_group, first) == [{member.user["id"], "left"}]

    req(member, :post, "/v1/comma/collaborations/#{id_of.(second)}/decline") |> expect_status(200)
    req(member, :post, "/v1/comma/collaborations/#{id_of.(second)}/accept") |> expect_status(409)
    req(member, :get, "/v1/comma/collaborations/#{second_group}/#{second}") |> expect_status(404)
  end

  test "the host's Router hears who left or declined a Task together, and reads none of it" do
    host = person("host5", workspace: true)
    member = person("member5", workspace: true)
    other = person("other5")
    linked!(host, member)
    linked!(host, other)
    grant_credits!(host.workspace)
    home_group_id = host.workspace["default_group_id"]
    start = "/v1/comma/workspaces/#{host.workspace["id"]}/collaborations"

    %{"task" => %{"id" => task_id, "group_id" => group_id}} =
      req(host, :post, start,
        json:
          Map.put(started([member.user["id"], other.user["id"]], "n-1"), "title", "Kyoto offsite")
      )
      |> expect_status(201)

    invites = fn person ->
      %{"data" => [%{"id" => id}]} =
        req(person, :get, "/v1/comma/collaborations") |> expect_status(200)

      id
    end

    member_invite = invites.(member)
    req(member, :post, "/v1/comma/collaborations/#{member_invite}/accept") |> expect_status(200)

    req(member, :post, "/v1/comma/collaborations/#{group_id}/#{task_id}/messages",
      json: %{"content" => "Keep it under 280k yen, quietly", "client_request_id" => "n-m"}
    )
    |> expect_status(202)

    # The host's Router lives in Home (a separate Group) and cannot read,
    # search, list the people of or change the Task; its own Worker still reads it.
    {:ok, task} = SalixIM.Conversations.get_group_conversation_record(group_id, task_id)
    {:ok, home} = SalixIM.RouterConversationInput.ensure(home_group_id)

    router = %{
      agent: %{"role" => "router"},
      agent_id: home["router_agent_id"],
      tenant_id: host.workspace["salix_tenant_id"],
      group_id: home_group_id
    }

    for {api, params} <- [
          {"internal.read_conversation", %{"conversation_id" => task_id}},
          {"internal.list_conversation_participants", %{"conversation_id" => task_id}},
          {"internal.update_conversation", %{"conversation_id" => task_id, "title" => "x"}}
        ] do
      assert {:error, _closed} = SalixIM.Provider.Internal.call(router, api, params), api
    end

    assert {:ok, %{"count" => 0, "files" => []}} =
             SalixIM.Provider.Internal.call(router, "internal.list_task_files", %{
               "conversation_id" => task_id
             })

    assert {:ok, %{"results" => []}} =
             SalixIM.Provider.Internal.call(router, "internal.search_conversations", %{
               "query" => "under 280k yen"
             })

    worker = %{
      router
      | agent: %{"role" => "worker"},
        agent_id: task["task_worker_agent_id"],
        group_id: group_id
    }

    assert {:ok, %{"messages" => read}} =
             SalixIM.Provider.Internal.call(worker, "internal.read_conversation", %{
               "conversation_id" => task_id
             })

    assert Enum.any?(read, &(inspect(&1["content"]) =~ "280k yen"))

    # Nor does it consult the Task's Worker about what it holds.
    {:ok, %{targets: []}} =
      Salix.Bindings.AgentConversations.search_worker_sessions(home_group_id, "280k yen", [], 5)

    # Collaborative Tasks stay active across ongoing replies: neither Router
    # nor Worker can put the Task into review.
    for caller <- [router, worker] do
      assert {:error, _} =
               SalixIM.Provider.Internal.call(caller, "internal.task.request_review", %{
                 "conversation_id" => task_id
               })
    end

    assert {:ok, %{"status" => "active"}} =
             SalixIM.Conversations.get_group_conversation_record(group_id, task_id)

    # When the host marks the Task done, its active member hears it in their
    # own Home in words alone (no reference to the isolated Group), while the
    # host is not told of what they marked themselves.
    host_task = "/v1/comma/groups/#{group_id}/conversations/#{task_id}"
    %{"updated_at" => version} = req(host, :get, host_task) |> expect_status(200)

    req(host, :post, "#{host_task}/status",
      json: %{"status" => "completed", "expected_updated_at" => version}
    )
    |> expect_status(200)

    drain_notices!()

    {:ok, home_messages} =
      SalixIM.Conversations.list_group_conversation_messages(
        home_group_id,
        home["conversation_id"]
      )

    refute Enum.any?(
             home_messages,
             &(get_in(&1, ["metadata", "message_type"]) == "collaboration_status")
           )

    member_group = member.workspace["default_group_id"]
    {:ok, member_home} = SalixIM.RouterConversationInput.ensure(member_group)

    {:ok, member_messages} =
      SalixIM.Conversations.list_group_conversation_messages(
        member_group,
        member_home["conversation_id"]
      )

    assert [[%{"type" => "text", "text" => ~s("Kyoto offsite" is done.)}]] =
             for(
               message <- member_messages,
               get_in(message, ["metadata", "message_type"]) == "collaboration_status",
               do: message["content"]
             )

    # A member who leaves, and one who declines, are told in Home with the
    # title the host gave and a reference to the Task (including its isolated
    # group_id); the Router gets the same status as context, and no word of the Task.
    req(member, :post, "/v1/comma/collaborations/#{member_invite}/leave") |> expect_status(200)
    req(other, :post, "/v1/comma/collaborations/#{invites.(other)}/decline") |> expect_status(200)

    drain_notices!()

    {:ok, said} =
      SalixIM.Conversations.list_group_conversation_messages(
        home_group_id,
        home["conversation_id"]
      )

    notices =
      Enum.filter(said, &(get_in(&1, ["metadata", "message_type"]) == "collaboration_status"))

    assert [
             %{"type" => "text", "text" => ~s(member5 left "Kyoto offsite".)},
             %{
               "type" => "conversation_ref",
               "conversation_id" => ^task_id,
               "group_id" => ^group_id
             }
           ] = Enum.find(notices, &(&1["metadata"]["status"] == "left"))["content"]

    assert [%{"text" => ~s(other5 declined "Kyoto offsite".)} | _] =
             Enum.find(notices, &(&1["metadata"]["status"] == "declined"))["content"]

    refute inspect(said) =~ "280k yen"
    assert inspect(said) =~ "This is its status only"

    # A retried notice is the same one.
    drain_notices!()

    {:ok, again} =
      SalixIM.Conversations.list_group_conversation_messages(
        home_group_id,
        home["conversation_id"]
      )

    assert length(again) == length(said)
  end

  test "people named in Home for a shared task are invited to it, without the Router's turn" do
    host = person("share-host", workspace: true)
    member = person("share-member")
    linked!(host, member)
    grant_credits!(host.workspace)
    group = host.workspace["default_group_id"]
    # The Router is never woken: nothing is scripted for it.
    Mock.script([])

    home =
      req(host, :post, "/v1/comma/groups/#{group}/assistant-chat", json: %{})
      |> expect_status(200)
      |> Map.fetch!("id")

    say = fn id, text ->
      req(host, :post, "/v1/comma/groups/#{group}/conversations/#{home}/messages",
        json: %{"client_request_id" => id, "message" => %{"type" => "text", "text" => text}}
      )
      |> expect_status(202)
    end

    shown = fn ->
      {:ok, messages} =
        SalixIM.Conversations.list_group_conversation_messages(group, home, limit: 20)

      Enum.reject(messages, &(&1["actor_type"] == "system"))
    end

    mention = "[share-member](comma:share/#{member.user["id"]})"
    said = say.("share-0000000001", mention <> " Plan the offsite.")
    settle()

    # Home: the words, delivered to no one, then the Router's line and the Task's card.
    assert [words, answer] = shown.()
    assert words["message_id"] == said["accepted_message_id"]
    assert words["delivery_filter"] == %{"participant_ids" => []}

    assert [
             %{"text" => "Started a collaboration with share-member." <> _},
             %{"type" => "conversation_ref", "conversation_id" => task_id}
           ] = answer["content"]

    # The member is invited, as from People, to that Task.
    assert %{"data" => [%{"status" => "invited", "host" => %{"name" => "share-host"}} = invite]} =
             req(member, :get, "/v1/comma/collaborations") |> expect_status(200)

    assert invite["task"]["id"] == task_id

    # The same send again is the same message: no second Task.
    say.("share-0000000001", mention <> " Plan the offsite.")
    settle()

    assert %{"data" => [_one]} =
             req(member, :get, "/v1/comma/collaborations") |> expect_status(200)

    # A shared task and a request in one message: neither runs, and Home says why.
    say.("share-0000000002", mention <> " [x](comma:request/trg_1) Book the room.")
    settle()

    assert %{"data" => [_one]} =
             req(member, :get, "/v1/comma/collaborations") |> expect_status(200)

    assert %{
             "content" => [
               %{"text" => "A collaboration and requests cannot share a message" <> _}
             ]
           } =
             List.last(shown.())
  end

  test "Home collaboration mention answers in zh-CN when the host's profile locale is Chinese" do
    host = person("share-host-zh", workspace: true)
    member = person("share-member-zh")
    linked!(host, member)
    grant_credits!(host.workspace)
    group = host.workspace["default_group_id"]
    Mock.script([])

    req(host, :patch, "/v1/comma/me/profile", json: %{"locale" => "zh-CN"})
    |> expect_status(200)

    home =
      req(host, :post, "/v1/comma/groups/#{group}/assistant-chat", json: %{})
      |> expect_status(200)
      |> Map.fetch!("id")

    say = fn id, text ->
      req(host, :post, "/v1/comma/groups/#{group}/conversations/#{home}/messages",
        json: %{"client_request_id" => id, "message" => %{"type" => "text", "text" => text}}
      )
      |> expect_status(202)
    end

    shown = fn ->
      {:ok, messages} =
        SalixIM.Conversations.list_group_conversation_messages(group, home, limit: 20)

      Enum.reject(messages, &(&1["actor_type"] == "system"))
    end

    mention = "[share-member-zh](comma:share/#{member.user["id"]})"
    say.("share-zh-00000001", mention <> " 一起整理方案")
    settle()

    assert [
             %{"text" => "已与 share-member-zh 发起协作任务，邀请已发送至对方收件箱。"},
             %{"type" => "conversation_ref"}
           ] = List.last(shown.())["content"]

    say.("share-zh-00000002", mention <> " [x](comma:request/trg_1) 一起整理")
    settle()

    assert %{
             "content" => [
               %{
                 "text" => "协作任务与请求不能放在同一条消息中，本次未发起协作也未发送请求，请分开发送。"
               }
             ]
           } = List.last(shown.())

    say.("share-zh-00000003", mention)
    settle()

    assert %{
             "content" => [
               %{"text" => "请在 share-member-zh 后写明要协作的内容。"}
             ]
           } = List.last(shown.())

    say.("share-zh-00000004", "[share-host-zh](comma:share/#{host.user["id"]}) 自己和自己协作")
    settle()

    assert %{
             "content" => [
               %{"text" => "无法与 share-host-zh 发起协作任务：只能邀请其他伙伴加入协作任务。"}
             ]
           } = List.last(shown.())
  end

  test "Home shared task carries uploaded images into the task folder and strips local-only paths" do
    host = person("share-upload-host", workspace: true)
    member = person("share-upload-member")
    stranger = person("share-upload-stranger")
    linked!(host, member)
    grant_credits!(host.workspace)
    group = host.workspace["default_group_id"]
    Mock.script([])

    home =
      req(host, :post, "/v1/comma/groups/#{group}/assistant-chat", json: %{})
      |> expect_status(200)
      |> Map.fetch!("id")

    {:ok, %{"router_agent_id" => router}} = SalixIM.GroupDirectory.get_group(group)

    # Token intentionally includes a hyphen to verify task_file_display_name preserves the real name.
    token = "AbCd-EfGhIjKlMnOpQrStU"
    upload_path = "/uploads/#{token}-avatar-bug.png"
    png_bytes = <<137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13>>
    assert {:ok, _} = SalixAgent.Workspace.write(router, upload_path, png_bytes)

    say = fn id, text ->
      req(host, :post, "/v1/comma/groups/#{group}/conversations/#{home}/messages",
        json: %{"client_request_id" => id, "message" => %{"type" => "text", "text" => text}}
      )
      |> expect_status(202)
    end

    shown = fn ->
      {:ok, messages} =
        SalixIM.Conversations.list_group_conversation_messages(group, home, limit: 30)

      Enum.reject(messages, &(&1["actor_type"] == "system"))
    end

    mention = "[share-upload-member](comma:share/#{member.user["id"]})"

    message_with_upload =
      mention <>
        " Avatar looks broken\n\nAttached files in your workspace:\n" <>
        "- avatar-bug.png (workspace file: #{upload_path})"

    say.("share-upload-000001", message_with_upload)
    settle()

    assert [
             %{"text" => reply_text},
             %{
               "type" => "conversation_ref",
               "conversation_id" => task_id,
               "group_id" => task_group
             }
           ] = List.last(shown.())["content"]

    assert reply_text ==
             "Started a collaboration with share-upload-member. They are invited to it in their Inbox."

    # The collaborative task's first message points to the task-isolated upload path, never the Router's /uploads/ path.
    {:ok, task_messages} =
      SalixIM.Conversations.list_group_conversation_messages(task_group, task_id, limit: 10)

    first_user_msg = Enum.find(task_messages, &(&1["actor_type"] == "user"))
    first_text = first_user_msg["content"] |> Enum.map_join("\n", &(&1["text"] || ""))
    assert first_text =~ "Avatar looks broken"
    refute first_text =~ upload_path

    [_, dest_path] =
      Regex.run(
        ~r/\(workspace file: (\/task\/#{Regex.escape(task_id)}\/uploads\/u_[0-9a-f]{20}-avatar-bug\.png)\)/,
        first_text
      )

    # The collaboration worker can read the image directly from its workspace.
    {:ok, %{"task_worker_agent_id" => worker}} =
      SalixIM.Conversations.get_group_conversation_record(task_group, task_id)

    assert {:ok, ^png_bytes} = SalixAgent.Workspace.read(worker, dest_path)

    # Member accepts the invite; both host and member list & download the image, stranger gets 404.
    %{"data" => [%{"id" => collab_id, "status" => "invited"}]} =
      req(member, :get, "/v1/comma/collaborations") |> expect_status(200)

    req(member, :post, "/v1/comma/collaborations/#{collab_id}/accept") |> expect_status(200)

    files_url = "/v1/comma/collaborations/#{task_group}/#{task_id}/files"

    for reader <- [host, member] do
      %{"files" => listed} = req(reader, :get, files_url) |> expect_status(200)

      assert [%{"name" => "avatar-bug.png", "path" => ^dest_path, "uploaded" => true}] =
               Enum.filter(listed, & &1["uploaded"])

      assert req(reader, :get, files_url <> "?path=" <> URI.encode_www_form(dest_path),
               decode_body: false
             ).body == png_bytes
    end

    req(stranger, :get, files_url <> "?path=" <> URI.encode_www_form(dest_path))
    |> expect_status(404)

    # Real idempotent retry through start_from_router re-enters create_collaborative_task
    # and carry_collaboration_uploads without creating a second task or duplicate upload.
    {:ok, home_msgs} =
      SalixIM.Conversations.list_group_conversation_messages(group, home, limit: 10)

    router_user_msg = Enum.find(home_msgs, &(&1["actor_type"] == "user"))
    router_msg_id = router_user_msg["message_id"] || router_user_msg["id"]
    assert is_binary(router_msg_id) and router_msg_id != ""

    retry_key =
      "router-share-" <>
        (:crypto.hash(:sha256, "#{home}\n#{router_msg_id}")
         |> Base.url_encode64(padding: false))

    retry_content =
      "Avatar looks broken\n\nAttached files in your workspace:\n" <>
        "- avatar-bug.png (workspace file: #{upload_path})"

    assert {:ok, %{"task_id" => ^task_id, "group_id" => ^task_group}} =
             CommaWeb.CollaborationEndpoints.start_from_router(
               group,
               host.user["id"],
               [member.user["id"]],
               retry_content,
               retry_key
             )

    %{"files" => listed_again} = req(host, :get, files_url) |> expect_status(200)
    assert length(Enum.filter(listed_again, & &1["uploaded"])) == 1

    # Image-only collaboration (no prose) uses the attached file name as title.
    say.(
      "share-upload-000002",
      mention <>
        "\n\nAttached files in your workspace:\n- avatar-bug.png (workspace file: #{upload_path})"
    )

    settle()

    assert [
             %{"text" => "Started a collaboration with share-upload-member." <> _},
             %{
               "type" => "conversation_ref",
               "conversation_id" => image_only_task_id,
               "group_id" => image_only_group
             }
           ] = List.last(shown.())["content"]

    {:ok, image_only_conv} =
      SalixIM.Conversations.get_group_conversation_record(image_only_group, image_only_task_id)

    assert image_only_conv["title"] == "avatar-bug.png"

    # Sender-local file block is stripped completely without leaking host paths, and Home says so.
    say.(
      "share-upload-000003",
      mention <>
        " Review this\n\nAttached local files on the sender's computer:\n" <>
        "- secret.png (local path: /Users/host/Desktop/secret.png)"
    )

    settle()

    assert [
             %{"text" => local_reply},
             %{
               "type" => "conversation_ref",
               "conversation_id" => local_task_id,
               "group_id" => local_task_group
             }
           ] = List.last(shown.())["content"]

    assert local_reply =~ "The file from your computer stays in Home: attach it to the Task."

    {:ok, local_task_msgs} =
      SalixIM.Conversations.list_group_conversation_messages(
        local_task_group,
        local_task_id,
        limit: 10
      )

    local_first_text =
      local_task_msgs
      |> Enum.find(&(&1["actor_type"] == "user"))
      |> Map.fetch!("content")
      |> Enum.map_join("\n", &(&1["text"] || ""))

    assert local_first_text == "Review this"
    refute local_first_text =~ "Attached local files"
    refute local_first_text =~ "secret.png"

    # Missing upload fails cleanly without creating a broken task.
    missing_path = "/uploads/BBBBBBBBBBBBBBBBBBBBBB-missing.png"

    say.(
      "share-upload-000004",
      mention <>
        " Check missing\n\nAttached files in your workspace:\n" <>
        "- missing.png (workspace file: #{missing_path})"
    )

    settle()

    assert [%{"text" => missing_reply}] = List.last(shown.())["content"]

    assert missing_reply ==
             "Could not start a collaboration with share-upload-member: missing.png could not be passed to it; attach it again."
  end

  test "a registered invitee receives the invitation in their own language" do
    host = person("sender", workspace: true)
    member = person("recipient")
    linked!(host, member)
    {:ok, _} = Comma.Accounts.update_user(host.user["id"], %{"locale" => "en"})
    {:ok, _} = Comma.Accounts.update_user(member.user["id"], %{"locale" => "zh-CN"})
    start = "/v1/comma/workspaces/#{host.workspace["id"]}/collaborations"
    req(host, :post, start, json: started([member.user["id"]], "localized")) |> expect_status(201)

    Process.register(SystemsRuntime.Proc.self(), :comma_email_delivery_test)

    for job <- all_enqueued(worker: Comma.Workers.CollaborationInvite),
        do: assert(:ok = perform_job(Comma.Workers.CollaborationInvite, job.args))

    assert_received {:comma_notice, "recipient-collaboration@example.com", "sender 邀请你一起协作", text}
    assert text =~ "收件箱"
    assert text =~ "Worker"
  end

  test "someone not yet on Comma is invited by email and takes the seat by signing in with it" do
    host = person("host3", workspace: true)
    start = "/v1/comma/workspaces/#{host.workspace["id"]}/collaborations"

    # Only addresses, a few, never the host's own.
    req(host, :post, start, json: emailed(["not an address"], "e-0")) |> expect_status(400)

    req(host, :post, start, json: emailed(["host3-collaboration@example.com"], "e-1"))
    |> expect_status(400)

    %{"task" => %{"id" => task_id, "group_id" => group_id}} =
      req(host, :post, start, json: emailed(["Newbie-Collaboration@Example.com"], "e-2"))
      |> expect_status(201)

    # The address gets an email naming the host and the Task, with a direct
    # guest link (`/c/<token>`); nothing of what is said in the Task.
    Process.register(SystemsRuntime.Proc.self(), :comma_email_delivery_test)

    for job <- all_enqueued(worker: Comma.Workers.CollaborationInvite),
        do: assert(:ok = perform_job(Comma.Workers.CollaborationInvite, job.args))

    # The job ran in this process: its email is already here.
    assert_received {:comma_notice, "newbie-collaboration@example.com",
                     "host3 invited you to collaborate", text}

    assert text =~ ~s("Plan the offsite")
    assert text =~ "/c/"
    refute text =~ "Venue, budget and agenda"

    {:ok, _} = Comma.Accounts.update_user(host.user["id"], %{"locale" => "zh-CN"})

    for job <- all_enqueued(worker: Comma.Workers.CollaborationInvite),
        do: assert(:ok = perform_job(Comma.Workers.CollaborationInvite, job.args))

    assert_received {:comma_notice, "newbie-collaboration@example.com", "host3 邀请你一起协作",
                     localized}

    assert localized =~ "打开共享任务"
    assert localized =~ "7 天"

    # The host sees the seat by the address it typed until someone takes it.
    assert %{
             "data" => [%{"person" => nil, "invited_email" => "newbie-collaboration@example.com"}]
           } =
             req(host, :get, "#{start}/#{task_id}/members") |> expect_status(200)

    # Someone else sees nothing of it; whoever signs in with the address gets the invite.
    other = person("other3")
    assert %{"data" => []} = req(other, :get, "/v1/comma/collaborations") |> expect_status(200)

    newbie = person("newbie")

    assert %{"data" => [%{"id" => invite, "task" => %{"id" => ^task_id}}]} =
             req(newbie, :get, "/v1/comma/collaborations") |> expect_status(200)

    req(newbie, :post, "/v1/comma/collaborations/#{invite}/accept") |> expect_status(200)

    req(newbie, :get, "/v1/comma/collaborations/#{group_id}/#{task_id}") |> expect_status(200)

    assert %{"data" => [%{"person" => %{"name" => "newbie"}, "status" => "active"}]} =
             req(host, :get, "#{start}/#{task_id}/members") |> expect_status(200)

    # A seat no one took yet is taken out by its address.
    %{"task" => %{"id" => second}} =
      req(host, :post, start, json: emailed(["later@example.com"], "e-3")) |> expect_status(201)

    req(host, :delete, "#{start}/#{second}/members/later@example.com") |> expect_status(200)

    assert %{"data" => [%{"status" => "removed"}]} =
             req(host, :get, "#{start}/#{second}/members") |> expect_status(200)
  end

  test "authenticated task file download supports HTTP Range streaming" do
    host = person("range-host", workspace: true)
    member = person("range-member")
    linked!(host, member)
    start = "/v1/comma/workspaces/#{host.workspace["id"]}/collaborations"

    %{"task" => %{"id" => task_id, "group_id" => group_id}} =
      req(host, :post, start, json: started([member.user["id"]], "r-1")) |> expect_status(201)

    %{"data" => [%{"id" => invite_id}]} =
      req(member, :get, "/v1/comma/collaborations") |> expect_status(200)

    req(member, :post, "/v1/comma/collaborations/#{invite_id}/accept") |> expect_status(200)

    payload = "0123456789abcdef"

    %{"path" => file_path} =
      req(member, :post, "/v1/comma/collaborations/#{group_id}/#{task_id}/files?name=sample.bin",
        body: payload,
        headers: [{"content-type", "application/octet-stream"}]
      )
      |> expect_status(201)

    download_url =
      "/v1/comma/collaborations/#{group_id}/#{task_id}/files?path=#{URI.encode_www_form(file_path)}"

    # Full download: 200 OK with Accept-Ranges and security headers (real Bandit transport).
    bandit_get = fn extra_headers ->
      Req.request!(
        method: :get,
        url: CommaWeb.Application.base_url() <> download_url,
        headers: [{"authorization", "Bearer " <> member.token} | extra_headers],
        retry: false
      )
    end

    full = bandit_get.([])
    assert full.status == 200
    assert full.body == payload
    assert Req.Response.get_header(full, "accept-ranges") == ["bytes"]
    assert Req.Response.get_header(full, "x-content-type-options") == ["nosniff"]

    assert Req.Response.get_header(full, "content-security-policy") == [
             "default-src 'none'; sandbox"
           ]

    # Partial download: 206 Partial Content.
    partial = bandit_get.([{"range", "bytes=2-5"}])

    assert partial.status == 206
    assert partial.body == "2345"
    assert Req.Response.get_header(partial, "content-range") == ["bytes 2-5/16"]
    assert Req.Response.get_header(partial, "accept-ranges") == ["bytes"]

    # Unsatisfiable range: 416.
    invalid = bandit_get.([{"range", "bytes=999-1000"}])

    assert invalid.status == 416
    assert Req.Response.get_header(invalid, "content-range") == ["bytes */16"]
  end

  test "host daily external invite email cap (20 / 24h) returns 429 invite_daily_limit_reached and allows retrying the 20th request" do
    host = person("quota-host", workspace: true)
    start = "/v1/comma/workspaces/#{host.workspace["id"]}/collaborations"

    last_batch =
      for batch <- 1..4 do
        emails = for i <- 1..5, do: "guest-#{batch}-#{i}@example.com"

        body =
          req(host, :post, start, json: emailed(emails, "q-#{batch}"))
          |> expect_status(201)

        {emails, body["task"]["id"]}
      end
      |> List.last()

    {batch4_emails, batch4_task_id} = last_batch

    # Retrying the 20th request with the same client_request_id must succeed idempotently (not 429).
    retried =
      req(host, :post, start, json: emailed(batch4_emails, "q-4"))
      |> expect_status(201)

    assert retried["task"]["id"] == batch4_task_id

    assert Repo.aggregate(
             from(s in Comma.Data.CollaborationInviteSend,
               where: s.host_user_id == ^host.user["id"]
             ),
             :count
           ) == 20

    # Retrying the 20th request with different recipients returns 409 conflict, not 429.
    req(host, :post, start, json: emailed(["guest-diff@example.com"], "q-4"))
    |> expect_status(409)

    # 21st external email invite in 24h is rejected with 429.
    limited =
      req(host, :post, start, json: emailed(["guest-21@example.com"], "q-5"))

    assert limited.status == 429
    assert limited.body["error"] == "invite_daily_limit_reached"
    assert limited.body["limit"] == 20

    assert is_integer(limited.body["retry_after_seconds"]) and
             limited.body["retry_after_seconds"] > 0
  end

  defp emailed(emails, request_id),
    do: %{
      "emails" => emails,
      "content" => "Plan the offsite\nVenue, budget and agenda",
      "client_request_id" => request_id
    }

  # Who left or was taken out, as the Task's product events say.
  # Runs every queued notice job, then the jobs those queued (a status change
  # queues one job per person to tell), until none is new.
  defp drain_notices!(done \\ MapSet.new()) do
    case Enum.reject(
           all_enqueued(worker: CommaWeb.CollaborationNotice),
           &MapSet.member?(done, &1.id)
         ) do
      [] ->
        :ok

      jobs ->
        for job <- jobs, do: assert(:ok = perform_job(CommaWeb.CollaborationNotice, job.args))
        drain_notices!(Enum.reduce(jobs, done, &MapSet.put(&2, &1.id)))
    end
  end

  defp member_changes(group_id, task_id) do
    {:ok, messages} = SalixIM.Conversations.list_group_conversation_messages(group_id, task_id)

    for %{
          "kind" => "app_event",
          "metadata" => %{"event_type" => "collaboration.member_changed", "member" => member}
        } <- messages,
        do: {member["user_id"], member["status"]}
  end

  defp grant_credits!(workspace) do
    :ok =
      BillingCore.Accounts.ensure_account(%{
        repo: BillingCore.Repo,
        billing_account_id: workspace["billing_account_id"],
        surface: "comma",
        product_owner_type: "workspace",
        product_owner_id: workspace["id"]
      })

    assert {:ok, _grant} =
             BillingCore.Credits.issue_grant(%{
               repo: BillingCore.Repo,
               billing_account_id: workspace["billing_account_id"],
               credits: 100,
               valid_from: DateTime.add(SystemsClock.utc_now(), -60, :second),
               expires_at: DateTime.add(SystemsClock.utc_now(), 1, :day),
               source_type: "manual_contract",
               source_id: "collaboration-test",
               source_event_id: workspace["id"],
               idempotency_key: workspace["id"]
             })
  end

  test "the host and members can reach a collaborator's avatar route, and outsiders cannot" do
    host = person("avatar-host", workspace: true)
    member = person("avatar-member")
    outsider = person("avatar-outsider")
    grant_credits!(host.workspace)
    linked!(host, member)

    %{"task" => %{"id" => task_id, "group_id" => group_id}} =
      req(host, :post, "/v1/comma/workspaces/#{host.workspace["id"]}/collaborations",
        json: started([member.user["id"]], "avatar-collab-1")
      )
      |> expect_status(201)

    path =
      "/v1/comma/collaborations/#{group_id}/#{task_id}/members/#{host.user["id"]}/avatar/avt_x"

    # Outsiders get 404 (not authorized); invited member reaches ProfileAvatar lookup (404 for unknown revision).
    req(outsider, :get, path) |> expect_status(404)
    req(member, :get, path) |> expect_status(404)
    req(host, :get, path) |> expect_status(404)
  end

  test "paginating the host's Task list merges home and isolated collaborative Tasks without dropping items" do
    host = person("page-host", workspace: true)
    member = person("page-member")
    grant_credits!(host.workspace)
    linked!(host, member)
    home_group_id = host.workspace["default_group_id"]

    home_ids =
      for idx <- 1..3 do
        {:ok, conv} =
          SalixIM.ConversationServer.create_group_conversation(home_group_id, %{
            "kind" => "agent_task",
            "title" => "Home Task #{idx}",
            "status" => "completed"
          })

        conv["conversation_id"]
      end

    collab_pairs =
      for idx <- 1..2 do
        %{"task" => %{"id" => task_id, "group_id" => collab_group_id}} =
          req(host, :post, "/v1/comma/workspaces/#{host.workspace["id"]}/collaborations",
            json: started([member.user["id"]], "page-collab-#{idx}")
          )
          |> expect_status(201)

        assert collab_group_id != home_group_id
        {task_id, collab_group_id}
      end

    # Paginate with limit=2 across all pages and confirm zero dropped or duplicated Tasks.
    collect_pages = fn collect_pages, cursor, acc ->
      query =
        if cursor,
          do:
            "/v1/comma/groups/#{home_group_id}/conversations?limit=2&cursor=#{URI.encode_www_form(cursor)}",
          else: "/v1/comma/groups/#{home_group_id}/conversations?limit=2"

      page = req(host, :get, query) |> expect_status(200)
      items = page["data"]
      assert length(items) <= 2

      if page["has_more"] do
        assert is_binary(page["next_cursor"]) and page["next_cursor"] != ""
        collect_pages.(collect_pages, page["next_cursor"], acc ++ items)
      else
        assert is_nil(page["next_cursor"])
        acc ++ items
      end
    end

    all_items = collect_pages.(collect_pages, nil, [])
    all_ids = Enum.map(all_items, & &1["id"])
    expected_ids = MapSet.new(home_ids ++ Enum.map(collab_pairs, &elem(&1, 0)))

    assert length(all_ids) == length(Enum.uniq(all_ids))
    assert MapSet.subset?(expected_ids, MapSet.new(all_ids))

    # Each collaborative Task preserves its isolated group_id in the merged list.
    by_id = Map.new(all_items, &{&1["id"], &1})

    for {task_id, collab_group_id} <- collab_pairs do
      assert by_id[task_id]["group_id"] == collab_group_id
    end
  end

  test "creating and updating an isolated collaborative Task invalidates the host home Group's Task list stream" do
    host = person("sse-host", workspace: true)
    member = person("sse-member")
    grant_credits!(host.workspace)
    linked!(host, member)
    home_group_id = host.workspace["default_group_id"]

    {:ok, _sub} =
      SalixIM.ConversationServer.subscribe_group_conversation_list(
        home_group_id,
        "agent_task",
        self()
      )

    %{"task" => %{"id" => task_id, "group_id" => collab_group_id}} =
      req(host, :post, "/v1/comma/workspaces/#{host.workspace["id"]}/collaborations",
        json: started([member.user["id"]], "sse-collab-1")
      )
      |> expect_status(201)

    assert collab_group_id != home_group_id

    assert_received {:group_conversation_list_invalidated, ^home_group_id, "agent_task", ^task_id,
                     version_after_create}

    {:messages, before_rename} = Process.info(self(), :messages)
    before_count = length(before_rename)

    req(host, :patch, "/v1/comma/groups/#{collab_group_id}/conversations/#{task_id}",
      json: %{"title" => "Renamed Collaborative Task"}
    )
    |> expect_status(200)

    # Flush cast queue on the home Group actor deterministically before checking mailbox.
    {:ok, %{"version" => latest_version}} =
      SalixIM.ConversationServer.subscribe_group_conversation_list(
        home_group_id,
        "agent_task",
        self()
      )

    assert latest_version != version_after_create

    {:messages, after_rename} = Process.info(self(), :messages)

    assert Enum.any?(Enum.drop(after_rename, before_count), fn
             {:group_conversation_list_invalidated, ^home_group_id, "agent_task", ^task_id,
              ^latest_version} ->
               true

             _ ->
               false
           end)
  end

  test "host retains isolated collaborative Group access and authorize_group_owner after sole collaborator row is deleted" do
    host = person("survive-host", workspace: true)
    member = person("survive-member")
    outsider = person("survive-outsider")
    grant_credits!(host.workspace)
    linked!(host, member)
    home_group_id = host.workspace["default_group_id"]

    %{"task" => %{"id" => task_id, "group_id" => collab_group_id}} =
      req(host, :post, "/v1/comma/workspaces/#{host.workspace["id"]}/collaborations",
        json: started([member.user["id"]], "survive-collab-1")
      )
      |> expect_status(201)

    assert {:ok, %{"default_group_id" => ^collab_group_id, "home_group_id" => ^home_group_id}} =
             Comma.Workspaces.authorize_group_owner(
               host.workspace["id"],
               collab_group_id,
               host.user["id"]
             )

    assert {:error, :not_found} =
             Comma.Workspaces.authorize_group_owner(
               host.workspace["id"],
               collab_group_id,
               outsider.user["id"]
             )

    # Simulate sole collaborator deleting their personal account (TaskCollaborator row removed).
    import Ecto.Query

    {deleted_count, _} =
      from(c in Comma.Data.TaskCollaborator, where: c.conversation_id == ^task_id)
      |> Comma.Repo.delete_all()

    assert deleted_count == 1

    # Host still opens the isolated Task (200, not 404) and share-owner auth still succeeds.
    conv =
      req(host, :get, "/v1/comma/groups/#{collab_group_id}/conversations/#{task_id}")
      |> expect_status(200)

    assert conv["id"] == task_id

    assert {:ok, %{"default_group_id" => ^collab_group_id, "home_group_id" => ^home_group_id}} =
             Comma.Workspaces.authorize_group_owner(
               host.workspace["id"],
               collab_group_id,
               host.user["id"]
             )

    req(outsider, :get, "/v1/comma/groups/#{collab_group_id}/conversations/#{task_id}")
    |> expect_status(404)
  end

  test "cancelling or archiving a collaborative task hides pending invites and blocks joining" do
    host = person("cancel-inv-host", workspace: true)
    grant_credits!(host.workspace)
    pending = person("cancel-inv-pending", workspace: true)
    joined = person("cancel-inv-joined", workspace: true)
    linked!(host, pending)
    linked!(host, joined)

    start = "/v1/comma/workspaces/#{host.workspace["id"]}/collaborations"

    %{"task" => %{"id" => task_id, "group_id" => group_id}} =
      req(host, :post, start,
        json: started([pending.user["id"], joined.user["id"]], "req-cancel-inv")
      )
      |> expect_status(201)

    %{"data" => [pending_invite]} =
      req(pending, :get, "/v1/comma/collaborations") |> expect_status(200)

    %{"data" => [joined_invite]} =
      req(joined, :get, "/v1/comma/collaborations") |> expect_status(200)

    # One invitee joins before cancellation; the other leaves the invite unanswered.
    req(joined, :post, "/v1/comma/collaborations/#{joined_invite["id"]}/accept")
    |> expect_status(200)

    :ok = Comma.Collaborations.subscribe(pending.user)
    :ok = Comma.Collaborations.subscribe(joined.user)

    host_task = "/v1/comma/groups/#{group_id}/conversations/#{task_id}"
    %{"updated_at" => cancel_version} = req(host, :get, host_task) |> expect_status(200)

    req(host, :post, "#{host_task}/status",
      json: %{"status" => "cancelled", "expected_updated_at" => cancel_version}
    )
    |> expect_status(200)

    # Both pending invitee and active member are notified once in real time (no double broadcast).
    assert_received :collaborations_changed
    assert_received :collaborations_changed
    refute_received :collaborations_changed

    %{"data" => pending_after_cancel} =
      req(pending, :get, "/v1/comma/collaborations") |> expect_status(200)

    refute Enum.any?(pending_after_cancel, &(&1["id"] == pending_invite["id"]))

    req(pending, :post, "/v1/comma/collaborations/#{pending_invite["id"]}/accept")
    |> expect_status(409)

    assert_received :collaborations_changed
    refute_received :collaborations_changed

    # Already-active member still keeps their membership in the list with updated task_status.
    %{"data" => joined_after_cancel} =
      req(joined, :get, "/v1/comma/collaborations") |> expect_status(200)

    assert Enum.any?(
             joined_after_cancel,
             &(&1["id"] == joined_invite["id"] and &1["status"] == "active" and
                 &1["task_status"] == "cancelled")
           )

    # Reopening the cancelled task restores the unanswered invite and updates task_status.
    req(host, :post, "#{host_task}/messages",
      json: %{
        "message" => %{"type" => "text", "text" => "@Worker reopen for invite"},
        "client_request_id" => "h-reopen-inv"
      }
    )
    |> expect_status(202)

    assert_received :collaborations_changed
    assert_received :collaborations_changed
    refute_received :collaborations_changed

    %{"data" => pending_after_reopen} =
      req(pending, :get, "/v1/comma/collaborations") |> expect_status(200)

    assert Enum.any?(
             pending_after_reopen,
             &(&1["id"] == pending_invite["id"] and &1["task_status"] == "active")
           )

    # Completing keeps the unanswered invite visible and notifies active members.
    %{"updated_at" => complete_version} = req(host, :get, host_task) |> expect_status(200)

    req(host, :post, "#{host_task}/status",
      json: %{"status" => "completed", "expected_updated_at" => complete_version}
    )
    |> expect_status(200)

    assert_received :collaborations_changed
    assert_received :collaborations_changed
    refute_received :collaborations_changed

    %{"data" => pending_after_complete} =
      req(pending, :get, "/v1/comma/collaborations") |> expect_status(200)

    assert Enum.any?(
             pending_after_complete,
             &(&1["id"] == pending_invite["id"] and &1["task_status"] == "completed")
           )

    %{"data" => joined_after_complete} =
      req(joined, :get, "/v1/comma/collaborations") |> expect_status(200)

    assert Enum.any?(
             joined_after_complete,
             &(&1["id"] == joined_invite["id"] and &1["task_status"] == "completed")
           )

    %{"updated_at" => archive_version} = req(host, :get, host_task) |> expect_status(200)

    req(host, :post, "#{host_task}/archive", json: %{"expected_updated_at" => archive_version})
    |> expect_status(200)

    assert_received :collaborations_changed
    assert_received :collaborations_changed
    refute_received :collaborations_changed

    %{"data" => pending_after_archive} =
      req(pending, :get, "/v1/comma/collaborations") |> expect_status(200)

    refute Enum.any?(pending_after_archive, &(&1["id"] == pending_invite["id"]))

    %{"data" => joined_after_archive} =
      req(joined, :get, "/v1/comma/collaborations") |> expect_status(200)

    assert Enum.any?(
             joined_after_archive,
             &(&1["id"] == joined_invite["id"] and &1["task_status"] == "archived")
           )

    req(pending, :post, "/v1/comma/collaborations/#{pending_invite["id"]}/accept")
    |> expect_status(409)

    assert_received :collaborations_changed
    refute_received :collaborations_changed

    # Unarchiving restores the task to completed and notifies both participants exactly once.
    %{"updated_at" => unarchive_version} = req(host, :get, host_task) |> expect_status(200)

    req(host, :post, "#{host_task}/unarchive",
      json: %{"expected_updated_at" => unarchive_version}
    )
    |> expect_status(200)

    assert_received :collaborations_changed
    assert_received :collaborations_changed
    refute_received :collaborations_changed

    %{"data" => pending_after_unarchive} =
      req(pending, :get, "/v1/comma/collaborations") |> expect_status(200)

    assert Enum.any?(
             pending_after_unarchive,
             &(&1["id"] == pending_invite["id"] and &1["task_status"] == "completed")
           )

    %{"data" => joined_after_unarchive} =
      req(joined, :get, "/v1/comma/collaborations") |> expect_status(200)

    assert Enum.any?(
             joined_after_unarchive,
             &(&1["id"] == joined_invite["id"] and &1["task_status"] == "completed")
           )

    # Observer notifies participants once for ready_for_review and escalated as well (e.g. unarchive targets).
    for status <- ["ready_for_review", "escalated"] do
      :ok =
        CommaWeb.TaskStatusObserver.task_status_changed(%{
          "collaboration" => true,
          "conversation_id" => task_id,
          "status" => status
        })

      assert_received :collaborations_changed
      assert_received :collaborations_changed
      refute_received :collaborations_changed
    end
  end

  test "start deduplicates emails against people before checking recipient limit and suspended host workspace hides collaborations" do
    host = person("dedup-host", workspace: true)
    members = for i <- 1..7, do: person("dedup-m#{i}")
    for m <- members, do: linked!(host, m)
    grant_credits!(host.workspace)

    # Passing 7 linked people PLUS one of their own emails must deduplicate to 7 (not fail with 8 > 7).
    %{"task" => %{"id" => task_id}} =
      req(host, :post, "/v1/comma/workspaces/#{host.workspace["id"]}/collaborations",
        json: %{
          "people" => Enum.map(members, & &1.user["id"]),
          "emails" => [hd(members).user["email"]],
          "content" => "Seven people with overlapping email",
          "client_request_id" => "dedup-limit-1"
        }
      )
      |> expect_status(201)

    first = hd(members)

    %{"data" => before_suspend} =
      req(first, :get, "/v1/comma/collaborations") |> expect_status(200)

    assert Enum.any?(before_suspend, &(&1["task"]["id"] == task_id))

    # Suspending the host workspace hides the task from the invitee's list.
    Repo.update_all(from(w in Comma.Data.Workspace, where: w.id == ^host.workspace["id"]),
      set: [status: "suspended"]
    )

    %{"data" => after_suspend} =
      req(first, :get, "/v1/comma/collaborations") |> expect_status(200)

    refute Enum.any?(after_suspend, &(&1["task"]["id"] == task_id))
  end

  test "collaborations list sorts chronologically across month boundaries without dropping newer invites" do
    host = person("month-host", workspace: true)
    member = person("month-member")
    linked!(host, member)
    grant_credits!(host.workspace)

    # Create a real invited collaboration and stamp it on Dec 1 (day = 1).
    %{"task" => %{"id" => dec_task_id}} =
      req(host, :post, "/v1/comma/workspaces/#{host.workspace["id"]}/collaborations",
        json: started([member.user["id"]], "month-dec-1")
      )
      |> expect_status(201)

    dec_at = ~U[2026-12-01 00:00:00.000000Z]
    nov_at = ~U[2026-11-30 12:00:00.000000Z]

    Repo.update_all(
      from(c in Comma.Data.TaskCollaborator, where: c.conversation_id == ^dec_task_id),
      set: [inserted_at: dec_at, updated_at: dec_at]
    )

    # Insert 100 active rows stamped on Nov 30 (day = 30 > 1).
    # Struct term order compares :day before :month and would drop the Dec 1 invite past the 100-row cap.
    nov_rows =
      for i <- 1..100 do
        %{
          id: "tcb_nov_#{String.pad_leading(Integer.to_string(i), 3, "0")}",
          workspace_id: host.workspace["id"],
          group_id: host.workspace["default_group_id"],
          conversation_id: "cnv_nov_#{i}",
          title: "Nov task #{i}",
          host_user_id: host.user["id"],
          user_id: member.user["id"],
          status: "active",
          open_membership: false,
          inserted_at: nov_at,
          updated_at: nov_at
        }
      end

    Repo.insert_all(Comma.Data.TaskCollaborator, nov_rows)

    %{"data" => items} = req(member, :get, "/v1/comma/collaborations") |> expect_status(200)
    assert length(items) == 100
    assert hd(items)["task"]["id"] == dec_task_id
  end

  test "starting a Collaborative Task from the window notifies the host Router without waking it or leaking its words or title" do
    host = person("win-collab-host", workspace: true)
    member = person("win-collab-member", workspace: true)
    linked!(host, member)
    grant_credits!(host.workspace)
    # The Router is never woken by the no_wake start notice.
    Mock.script([])

    home_group_id = host.workspace["default_group_id"]
    {:ok, home} = SalixIM.RouterConversationInput.ensure(home_group_id)
    start = "/v1/comma/workspaces/#{host.workspace["id"]}/collaborations"

    payload = %{
      "people" => [member.user["id"]],
      "title" => "Launch checklist",
      "content" => "Secret launch budget 999k",
      "client_request_id" => "win-collab-notice-1"
    }

    %{"task" => %{"id" => task_id, "group_id" => collab_group_id}} =
      req(host, :post, start, json: payload) |> expect_status(201)

    find_notices = fn ->
      {:ok, msgs} =
        SalixIM.Conversations.list_group_conversation_messages(
          home_group_id,
          home["conversation_id"]
        )

      Enum.filter(msgs, &(get_in(&1, ["metadata", "event_type"]) == "shared_task"))
    end

    assert settle_until(fn -> length(find_notices.()) == 1 end)

    [notice] = find_notices.()
    assert notice["actor_type"] == "system"
    assert get_in(notice, ["metadata", "provider"]) == "comma"
    # A title may be the first line of a forwarded message: only the Task's id.
    refute inspect(notice) =~ "Launch checklist"
    assert inspect(notice) =~ task_id
    assert inspect(notice) =~ "cannot read it"
    refute inspect(notice) =~ "Secret launch budget 999k"

    # Lost or not, the notice is not the Router's only way to know: each
    # person's own Router lists the Task together's metadata, never its words.
    assert [hosted] = SalixIM.Ports.Collaborations.list_for_router(home_group_id, host.user["id"])

    assert %{
             "conversation_id" => ^task_id,
             "role" => "host",
             "member_count" => 1
           } = hosted

    refute Map.has_key?(hosted, "title")

    member_group_id = member.workspace["default_group_id"]

    assert [invited] =
             SalixIM.Ports.Collaborations.list_for_router(member_group_id, member.user["id"])

    assert %{
             "conversation_id" => ^task_id,
             "role" => "member",
             "membership" => "invited",
             "member_count" => 1
           } = invited

    for entry <- [hosted, invited] do
      refute inspect(entry) =~ "Launch checklist"
      refute inspect(entry) =~ "Secret launch budget 999k"
    end

    # The host's Router finds it in im_api.internal.task.list, acting for the host.
    origin = %{
      "provider" => "internal",
      "source_actor_type" => "user",
      "participant_id" => host.user["id"]
    }

    assert {:ok, %{"collaborations" => [listed], "next_action" => next_action}} =
             SalixIM.Provider.call_api(
               host.workspace["router_agent_id"],
               "internal",
               "internal.task.list",
               %{
                 "connect_id" => "internal",
                 "params" => %{},
                 "tool_context" => %{
                   "acting" => SalixStore.ActingPerson.encode({:person, origin, nil}),
                   "trusted_origins" => [origin]
                 }
               }
             )

    assert listed["conversation_id"] == task_id
    assert next_action =~ "Tasks together"
    refute inspect(listed) =~ "Launch checklist"

    # Only the Workspace's owner hears of their own Tasks together through it.
    assert [] = SalixIM.Ports.Collaborations.list_for_router(home_group_id, member.user["id"])
    assert [] = SalixIM.Ports.Collaborations.list_for_router(member_group_id, host.user["id"])

    # Retrying with the same client_request_id is idempotent: no duplicate notice.
    assert %{"task" => %{"id" => ^task_id}} =
             req(host, :post, start, json: payload) |> expect_status(201)

    settle()
    assert length(find_notices.()) == 1

    # An unanswered invite to a Task the host cancelled leaves the invitee's
    # Router list, as it leaves their window's; the host still lists it.
    host_task = "/v1/comma/groups/#{collab_group_id}/conversations/#{task_id}"
    %{"updated_at" => version} = req(host, :get, host_task) |> expect_status(200)

    req(host, :post, "#{host_task}/status",
      json: %{"status" => "cancelled", "expected_updated_at" => version}
    )
    |> expect_status(200)

    assert [] = SalixIM.Ports.Collaborations.list_for_router(member_group_id, member.user["id"])

    assert [%{"conversation_id" => ^task_id, "status" => "cancelled"}] =
             SalixIM.Ports.Collaborations.list_for_router(home_group_id, host.user["id"])
  end

  defp started(people, request_id),
    do: %{
      "people" => people,
      "content" => "Plan the offsite\nVenue, budget and agenda",
      "client_request_id" => request_id
    }

  # The member accepts the host's invite: the two are in each other's People.
  defp linked!(host, member) do
    grants = "/v1/comma/workspaces/#{host.workspace["id"]}/task-request-grants"
    %{"invite_url" => url} = req(host, :post, grants, json: %{}) |> expect_status(201)
    [_, token] = String.split(url, "invite=")
    req(member, :post, "/v1/comma/task-request-invites/#{token}/accept") |> expect_status(200)
  end

  defp person(name, opts \\ []) do
    user =
      admin_req(:post, "/v1/comma/admin/users",
        json: %{"email" => "#{name}-collaboration@example.com", "name" => name}
      )
      |> expect_status(201)

    workspace =
      if opts[:workspace] do
        workspace = create_ready_workspace!(user["id"], %{"name" => "Host"})
        :ok = CommaWeb.TestConvergence.workspace!(workspace["id"])
        CommaWeb.TestWorkers.with_default_worker!(workspace)
      end

    session =
      admin_req(:post, "/v1/comma/admin/users/#{user["id"]}/sessions", json: %{})
      |> expect_status(201)

    %{user: user, workspace: workspace, token: session["token"]}
  end

  defp admin_req(method, path, opts),
    do: http([{"authorization", "Bearer " <> @admin_token}], method, path, opts)

  defp req(person, method, path, opts \\ []),
    do: http([{"authorization", "Bearer " <> person.token}], method, path, opts)

  defp http(headers, method, path, opts) do
    CommaWeb.TestSupport.RouterClient.request!(method, path, [headers: headers] ++ opts)
  end

  defp expect_status(resp, status, body \\ nil) do
    assert resp.status == status, inspect(resp.body)
    if body, do: assert(resp.body == body)
    resp.body
  end
end
