defmodule CommaWeb.TaskRequestPersonalTest do
  use Comma.DataCase, async: false
  use SalixAgent.TestSupport.Settle, scope: ["Elixir.CommaWeb", "Elixir.Comma"]
  use Oban.Testing, repo: Comma.Repo

  @moduletag :capture_log

  import CommaWeb.TestTaskRequestSupport,
    except: [all_enqueued: 1, perform_job: 2, perform_job: 3]

  alias CommaWeb.TestTaskRequestSupport.{
    RequestWorker,
    PersonalOrgBridge,
    TeamOnlyBridge,
    LarkThread,
    SlackThread
  }

  setup do: setup_task_request!()

  describe "a request from an organization's chat to the member's own personal Comma" do
    setup do
      SalixAgent.TestSupport.configure_platform_models!()
      me = person("cft-personal", workspace: true)
      grant_credits!(me.workspace)

      # The Agent Swarm's Group: a Salix Group with a Router, no Comma Workspace's.
      swarm = person("cft-personal-swarm", workspace: true)
      {:ok, cft} = CommaWeb.SalixClient.resolve_workspace_scope(swarm.workspace)
      group = cft["default_group_id"]

      Comma.Repo.update_all(
        from(w in Comma.Data.Workspace, where: w.id == ^swarm.workspace["id"]),
        set: [salix_group_id: "grp_moved_" <> swarm.workspace["id"]]
      )

      for {id, provider} <- [{"con_home", "lark"}, {"con_slack", "slack"}] do
        {:ok, _} =
          SalixStore.CasRecord.create(SalixStore.Keys.ctl_im_connect(group, id), %{
            "connect_id" => id,
            "group_id" => group,
            "provider" => provider,
            "tenant_id" => SalixStore.Ids.tenant_id_from_group!(group)
          })
      end

      # Even an owner who accepts their own requests automatically reviews
      # one from the organization.
      Comma.Repo.update_all(
        from(w in Comma.Data.Workspace, where: w.id == ^me.workspace["id"]),
        set: [own_request_mode: "auto_accept"]
      )

      for {app, key} <- [
            {:comma_web, :cft_personal},
            {:comma_web, :cft_calls},
            {:comma_web, :slack_thread},
            {:comma_web, :lark_thread},
            {:comma_core, :cft_to_personal_handoff_enabled},
            {:comma_core, :cft_to_personal_colleague_handoff_enabled},
            {:salix_im, :lark_direct_delivery_mod},
            {:salix_im, :slack_conversation_delivery_mod}
          ] do
        previous = SystemsRuntime.get_env(app, key)

        on_exit(fn ->
          if is_nil(previous),
            do: SystemsRuntime.delete_env(app, key),
            else: SystemsRuntime.put_env(app, key, previous)
        end)
      end

      SystemsRuntime.put_env(:comma_core, :cft_bridge_mod, PersonalOrgBridge)
      SystemsRuntime.put_env(:comma_core, :cft_to_personal_handoff_enabled, true)
      SystemsRuntime.put_env(:salix_im, :lark_direct_delivery_mod, LarkThread)
      SystemsRuntime.put_env(:salix_im, :slack_conversation_delivery_mod, SlackThread)
      SystemsRuntime.put_env(:comma_web, :slack_thread, %{posted: [], post: :ok})

      SystemsRuntime.put_env(:comma_web, :cft_personal, %{
        account: me.user["id"],
        version: 3,
        member?: true,
        allow: true,
        role: "user",
        identity: :organization,
        audience: :internal_only
      })

      origin = fn provider, connect, subject, context ->
        %{
          group_id: group,
          tenant_id: SalixStore.Ids.tenant_id_from_group!(group),
          acting:
            {:person,
             %{
               "provider" => provider,
               "agent_group_id" => group,
               "source_message_id" => "msg_" <> subject,
               "principal_ref" => %{"connect_id" => connect, "subject_id" => subject},
               "provider_context" => Map.put(context, "connect_id", connect)
             }, nil}
        }
      end

      %{
        me: me,
        ctx:
          origin.("lark", "con_home", "ou_alice", %{
            "chat_id" => "oc_home",
            "chat_type" => "group",
            "message_id" => "om_ask",
            "tenant_key" => "tenant_home"
          }),
        slack_ctx:
          origin.("slack", "con_slack", "U_ALICE", %{
            "channel_id" => "C_HOME",
            "message_ts" => "1700.1"
          }),
        origin: origin,
        cft: group,
        cft_router: cft["router_conversation_id"],
        incoming: "/v1/comma/workspaces/#{me.workspace["id"]}/task-requests"
      }
    end

    defp org_says(change),
      do:
        SystemsRuntime.put_env(
          :comma_web,
          :cft_personal,
          Map.merge(SystemsRuntime.get_env(:comma_web, :cft_personal), change)
        )

    defp slack_says(change),
      do:
        SystemsRuntime.put_env(
          :comma_web,
          :slack_thread,
          Map.merge(SystemsRuntime.get_env(:comma_web, :slack_thread), change)
        )

    defp home_ref(c), do: "personal_link:" <> c.me.workspace["id"]

    defp send_home!(c, content, ctx \\ nil) do
      ctx = ctx || c.ctx

      assert {:ok, %{"targets" => [%{"kind" => "personal_link", "target_ref" => ref} = target]}} =
               CommaWeb.TaskRequestTools.targets(ctx)

      assert %{"pays" => "personal", "workspace" => "Personal Comma"} = target

      assert {:ok, %{"status" => "sent", "request_status" => "pending"}} =
               CommaWeb.TaskRequestTools.send_request(
                 %{"target_ref" => ref, "kind" => "personal_link", "content" => content},
                 ctx
               )

      Comma.Repo.get_by!(Comma.Data.TaskRequest, content: content)
    end

    # The request accepted as a Task, and its Router's report kept as a draft.
    defp drafted!(c, content, draft, ctx \\ nil) do
      request = send_home!(c, content, ctx)

      assert %{"task" => %{"id" => task_id}} =
               req(c.me, :post, "#{c.incoming}/#{request.id}/accept") |> expect_status(200)

      settle()

      assert {:ok, _drafted} =
               CommaWeb.TaskRequestReceipts.report(
                 request.id,
                 c.me.workspace["default_group_id"],
                 %{"conversation_id" => task_id, "status" => "ready_for_review"},
                 draft
               )

      Comma.Repo.get!(Comma.Data.TaskRequest, request.id)
    end

    # The member marks the Task done by hand.
    defp put_done!(group, task_id, user_id) do
      {:ok, task} = SalixIM.Conversations.get_group_conversation_record(group, task_id)

      if task["status"] != "completed" do
        assert {:ok, _} =
                 SalixIM.ConversationServer.set_task_status(
                   group,
                   task_id,
                   "completed",
                   task["updated_at"],
                   user_id
                 )
      end
    end

    defp publish!(c, request, body \\ %{}) do
      req(c.me, :post, "#{c.incoming}/#{request.id}/cft-reply/publish", json: body)
      |> expect_status(200)
    end

    # Runs each queued delivery as Oban would, and leaves its job as Oban
    # would: done, cancelled, or (an error) queued again until the last
    # attempt.
    defp run_replies(opts \\ []) do
      for job <- all_enqueued(worker: CommaWeb.CftPersonalReplies) do
        state =
          case perform_job(CommaWeb.CftPersonalReplies, job.args, opts) do
            :ok ->
              "completed"

            {:cancel, _reason} ->
              "cancelled"

            {:error, _reason} ->
              if Keyword.get(opts, :attempt, 1) >= 5, do: "discarded", else: "available"
          end

        Comma.Repo.update_all(from(j in Oban.Job, where: j.id == ^job.id), set: [state: state])
      end
    end

    defp reply_status(request),
      do: Comma.Repo.get!(Comma.Data.TaskRequest, request.id).cft_reply_status

    defp insert_pending_backlog!(request, at, expires_at) do
      rows =
        for n <- 1..50 do
          %{
            id: "trq_backlog_#{n}",
            workspace_id: request.workspace_id,
            sender_user_id: request.sender_user_id,
            client_request_id: "backlog-#{n}",
            title: "Newer request #{n}",
            content: "A newer task request",
            status: "pending",
            expires_at: expires_at,
            inserted_at: at,
            updated_at: at
          }
        end

      assert {50, nil} = Comma.Repo.insert_all(Comma.Data.TaskRequest, rows)
    end

    test "a new reply draft keeps the oldest request in a full inbox page", c do
      request = send_home!(c, "Review the older incident")

      assert %{"task" => %{"id" => task_id}} =
               req(c.me, :post, "#{c.incoming}/#{request.id}/accept") |> expect_status(200)

      settle()
      old = DateTime.add(SystemsClock.utc_now(), -120, :second)
      newer = DateTime.add(old, 60, :second)

      Comma.Repo.update_all(from(r in Comma.Data.TaskRequest, where: r.id == ^request.id),
        set: [inserted_at: old]
      )

      insert_pending_backlog!(request, newer, request.expires_at)

      assert {:ok, _reply} =
               CommaWeb.TaskRequestReceipts.report(
                 request.id,
                 c.me.workspace["default_group_id"],
                 %{"conversation_id" => task_id, "status" => "ready_for_review"},
                 "The incident is resolved"
               )

      assert %{"data" => page} =
               req(c.me, :get, "#{c.incoming}?status=all") |> expect_status(200)

      assert length(page) == 50

      id = request.id

      assert %{"id" => ^id, "cft" => %{"reply" => %{"status" => "pending_review"}}} =
               Enum.find(page, &(&1["id"] == id))
    end

    test "a reply awaiting review stays ahead of pending requests received after the draft", c do
      draft = drafted!(c, "Review the earlier incident", "The incident is resolved")
      later = DateTime.add(draft.updated_at, 1, :second)
      insert_pending_backlog!(draft, later, draft.expires_at)

      assert %{"data" => page} =
               req(c.me, :get, "#{c.incoming}?status=all") |> expect_status(200)

      id = draft.id
      assert length(page) == 50
      assert [%{"id" => ^id, "cft" => %{"reply" => %{"status" => "pending_review"}}} | _] = page
    end

    test "expired pending requests do not outrank a recent answered request", c do
      recent = send_home!(c, "Review a recent incident")
      expired_at = DateTime.add(recent.inserted_at, -60, :second)
      older = DateTime.add(expired_at, -60, :second)
      insert_pending_backlog!(recent, older, expired_at)

      req(c.me, :post, "#{c.incoming}/#{recent.id}/decline") |> expect_status(200)

      assert %{"data" => page} =
               req(c.me, :get, "#{c.incoming}?status=all") |> expect_status(200)

      id = recent.id
      assert length(page) == 50
      assert [%{"id" => ^id, "status" => "declined"} | _] = page
    end

    defp fill_open_reply_page!(draft, copies) do
      fields =
        draft
        |> Map.take([
          :workspace_id,
          :sender_user_id,
          :title,
          :content,
          :status,
          :source,
          :cft_reply_status,
          :cft_reply_draft,
          :expires_at,
          :decided_at,
          :inserted_at,
          :updated_at
        ])

      rows =
        for n <- 1..copies,
            do:
              Map.merge(fields, %{id: "zz_open_reply_#{n}", client_request_id: "open-reply-#{n}"})

      assert {^copies, nil} = Comma.Repo.insert_all(Comma.Data.TaskRequest, rows)
    end

    test "a pending request behind 50 open replies can be paged to or opened directly", c do
      draft = drafted!(c, "Review the first incident", "The incident is resolved")
      fill_open_reply_page!(draft, 49)
      sender = person("inbox-sender")
      grants = "/v1/comma/workspaces/#{c.me.workspace["id"]}/task-request-grants"

      assert %{"invite_url" => url} =
               req(c.me, :post, grants, json: %{}) |> expect_status(201)

      [_, token] = String.split(url, "&invite=")

      assert %{"grant_id" => grant} =
               req(sender, :post, "/v1/comma/task-request-invites/#{token}/accept")
               |> expect_status(200)

      assert %{"id" => id} =
               req(sender, :post, "/v1/comma/task-request-targets/#{grant}/requests",
                 json: %{
                   "content" => "Review another incident",
                   "client_request_id" => "inbox-new"
                 }
               )
               |> expect_status(201)

      assert %{"data" => first, "next_cursor" => cursor} =
               req(c.me, :get, "#{c.incoming}?status=all") |> expect_status(200)

      assert length(first) == 50

      assert Enum.all?(
               first,
               &match?(%{"cft" => %{"reply" => %{"status" => "pending_review"}}}, &1)
             )

      assert is_binary(cursor) and cursor != ""

      assert %{"data" => [%{"id" => ^id, "status" => "pending"}], "next_cursor" => nil} =
               req(c.me, :get, "#{c.incoming}?status=all&cursor=#{cursor}") |> expect_status(200)

      assert %{"id" => ^id, "status" => "pending"} =
               req(c.me, :get, "#{c.incoming}/#{id}") |> expect_status(200)
    end

    test "the oldest of 51 open replies can be paged to and opened only by its owner", c do
      draft = drafted!(c, "Review the earlier incident", "The incident is resolved")
      fill_open_reply_page!(draft, 50)
      id = draft.id

      assert %{"data" => first, "next_cursor" => cursor} =
               req(c.me, :get, "#{c.incoming}?status=all") |> expect_status(200)

      assert length(first) == 50
      refute Enum.any?(first, &(&1["id"] == id))

      assert %{
               "data" => [%{"id" => ^id, "cft" => %{"reply" => %{"status" => "pending_review"}}}],
               "next_cursor" => nil
             } =
               req(c.me, :get, "#{c.incoming}?status=all&cursor=#{cursor}") |> expect_status(200)

      assert %{"id" => ^id, "cft" => %{"reply" => %{"status" => "pending_review"}}} =
               req(c.me, :get, "#{c.incoming}/#{id}") |> expect_status(200)

      other = person("inbox-other", workspace: true)
      assert req(other, :get, "#{c.incoming}/#{id}").status in [403, 404]

      req(other, :get, "/v1/comma/workspaces/#{other.workspace["id"]}/task-requests/#{id}")
      |> expect_status(404)
    end

    test "it waits for the member's review, and only the reply they publish goes back to the thread",
         c do
      # A personal account known by its email alone: neither that email nor
      # the Workspace's name may reach the organization's chat.
      Comma.Repo.update_all(
        from(u in Comma.Accounts.User, where: u.id == ^c.me.user["id"]),
        set: [name: nil]
      )

      email = c.me.user["email"]
      assert {:ok, listed} = CommaWeb.TaskRequestTools.targets(c.ctx)
      refute Jason.encode!(listed) =~ email
      refute Jason.encode!(listed) =~ c.me.workspace["name"]

      request = send_home!(c, "Summarise the incident for the channel")

      # Their personal Comma, never the organization's, and never accepted
      # automatically.
      assert %{org_id: nil, status: "pending", grant_id: nil} = request
      assert request.workspace_id == c.me.workspace["id"]

      assert %{"cft_origin" => true, "cft_kind" => "personal_link", "cft_org_id" => "org_home"} =
               request.source

      assert %{"cft_recipient_membership_id" => "mem_alice"} = request.source
      assert %{"cft_recipient_personal_link_version" => 3} = request.source
      assert %{"cft_provider_link_id" => nil} = request.source

      assert %{"data" => [%{"id" => id, "cft" => cft}]} =
               req(c.me, :get, c.incoming) |> expect_status(200)

      assert id == request.id

      assert %{
               "org_name" => "Acme",
               "swarm_name" => "Home Swarm",
               "reply" => nil,
               "destination" => %{
                 "provider" => "lark",
                 "chat_id" => "oc_home",
                 "thread_id" => "om_ask"
               }
             } = cft

      assert %{"task" => %{"id" => task_id}} =
               req(c.me, :post, "#{c.incoming}/#{id}/accept") |> expect_status(200)

      settle()
      task = %{"conversation_id" => task_id, "status" => "ready_for_review"}
      group = c.me.workspace["default_group_id"]

      # The Router's report is a draft: no task_reply, nothing told to anyone.
      assert {:ok, _} = CommaWeb.TaskRequestReceipts.report(id, group, task, "Draft: DB failover")
      assert {:ok, _} = CommaWeb.TaskRequestReceipts.report(id, group, task, "Draft: DB failover")

      assert {:error, :already_reported} =
               CommaWeb.TaskRequestReceipts.report(id, group, task, "Another draft")

      assert all_enqueued(worker: CommaWeb.TaskRequestReceipts, args: %{"tell" => true}) == []

      # Nor would the path that answers other requests in the chat.
      assert :ok =
               perform_job(CommaWeb.TaskRequestReceipts, %{"request_id" => id, "tell" => true})

      assert chat_results(c.cft, c.cft_router) == []
      refute_received {:thread_post, _, _, _, _, _}

      assert %{task_reply: nil, cft_reply_status: "pending_review"} =
               Comma.Repo.get!(Comma.Data.TaskRequest, id)

      assert %{"reply" => nil} =
               req(c.me, :get, "/v1/comma/sent-task-requests/#{id}") |> expect_status(200)

      assert %{
               "cft" => %{
                 "reply" => %{"status" => "pending_review", "draft" => "Draft: DB failover"}
               }
             } =
               req(c.me, :get, "#{c.incoming}?status=all")
               |> expect_status(200)
               |> Map.fetch!("data")
               |> Enum.find(&(&1["id"] == id))

      # The member edits it and publishes: the words alone go to the thread.
      assert %{"cft" => %{"reply" => %{"status" => "publishing"}}} =
               publish!(c, request, %{"content" => "The DB failed over at 09:12; no data lost."})

      run_replies()

      operation_ref = "cft-personal-reply:" <> id

      assert_received {:thread_post, "con_home", target,
                       "The DB failed over at 09:12; no data lost.", _mentions, ^operation_ref}

      assert %{"chat_id" => "oc_home", "root_message_id" => "om_ask"} = target

      assert %{
               task_reply: nil,
               cft_reply_status: "published",
               cft_reply_published_content: "The DB failed over at 09:12; no data lost."
             } = Comma.Repo.get!(Comma.Data.TaskRequest, id)

      # The Agent Swarm's Router has it as context, without a round, and
      # nothing of the personal account.
      settle()

      assert {:ok, messages} =
               SalixIM.Conversations.list_group_conversation_messages(c.cft, c.cft_router,
                 limit: 50
               )

      assert [context] =
               Enum.filter(messages, &(get_in(&1, ["metadata", "event_type"]) == "task_request"))

      assert Jason.encode!(context["content"]) =~ "no data lost"
      refute Jason.encode!(context) =~ email

      # Publishing again sends nothing more.
      publish!(c, request)
      run_replies()
      refute_received {:thread_post, _, _, _, _, _}

      # Nor does a later draft replace it.
      assert {:error, :already_reported} =
               CommaWeb.TaskRequestReceipts.report(id, group, task, "Draft: DB failover")
    end

    test "a draft is written once: a later or late result never takes its place", c do
      request = drafted!(c, "Sum up the incident", "First draft.")
      group = c.me.workspace["default_group_id"]
      task = %{"conversation_id" => request.task_id, "status" => "ready_for_review"}

      assert {:error, :already_reported} =
               Comma.TaskRequests.record_cft_draft(request, group, task, "Other words.")

      # A receipt that reads another result of the Task changes nothing either.
      take_receipt!(group, request.task_id)

      assert %{cft_reply_status: "pending_review", cft_reply_draft: "First draft."} =
               Comma.Repo.get!(Comma.Data.TaskRequest, request.id)
    end

    test "reopening a CFT personal Task before its ready_for_review receipt runs still drafts reply A",
         c do
      start_supervised!({RequestWorker, self()})
      {:ok, scope} = CommaWeb.SalixClient.resolve_workspace_scope(c.me.workspace)
      RequestWorker.watch_router(scope["router_conversation_id"])
      SystemsRuntime.put_env(:salix_agent, :llm, RequestWorker)
      group = c.me.workspace["default_group_id"]
      RequestWorker.answer("Summarize Q4", "Q4 draft A.")
      request = send_home!(c, "Summarize Q4", nil)

      assert %{"task" => %{"id" => task_id}} =
               req(c.me, :post, "#{c.incoming}/#{request.id}/accept") |> expect_status(200)

      SystemsClock.run_for(120_000)

      settle_until(fn ->
        match?(
          {:ok, %{"status" => "ready_for_review"}},
          SalixIM.Conversations.get_group_conversation_record(group, task_id)
        )
      end)

      # Owner immediately reopens the Task before the Oban receipt job runs.
      {:ok, owner} = SalixIM.ConversationPlacement.ensure_started(group, task_id)
      {:ok, watch} = SalixIM.ConversationActor.task_worker_watch(owner)
      :ok = :sys.suspend(watch)
      on_exit(fn -> if Process.alive?(watch), do: :sys.resume(watch) end)

      RequestWorker.answer("Also add risks", "Working on risks B...")

      assert {:ok, _} =
               SalixIM.ConversationServer.append_group_conversation_message(
                 group,
                 task_id,
                 %{
                   "actor_type" => "user",
                   "user_id" => c.me.user["id"],
                   "content" => "Also add risks",
                   "client_request_id" => "reopen-cft-before-receipt-" <> task_id
                 }
               )

      settle_until(fn ->
        match?(
          {:ok, %{"status" => "active"}},
          SalixIM.Conversations.get_group_conversation_record(group, task_id)
        )
      end)

      settle()

      Oban.drain_queue(Comma.Oban, queue: :comma_external)

      assert %{cft_reply_status: "pending_review", cft_reply_draft: "Q4 draft A."} =
               Comma.Repo.get!(Comma.Data.TaskRequest, request.id)

      :ok = :sys.resume(watch)
    end

    test "out-of-order Oban receipts across a reopened CFT personal round still draft reply A",
         c do
      start_supervised!({RequestWorker, self()})
      {:ok, scope} = CommaWeb.SalixClient.resolve_workspace_scope(c.me.workspace)
      RequestWorker.watch_router(scope["router_conversation_id"])
      SystemsRuntime.put_env(:salix_agent, :llm, RequestWorker)
      group = c.me.workspace["default_group_id"]
      RequestWorker.answer("Summarize Q4", "Q4 draft A.")
      request = send_home!(c, "Summarize Q4", nil)

      assert %{"task" => %{"id" => task_id}} =
               req(c.me, :post, "#{c.incoming}/#{request.id}/accept") |> expect_status(200)

      SystemsClock.run_for(120_000)

      settle_until(fn ->
        match?(
          {:ok, %{"status" => "ready_for_review"}},
          SalixIM.Conversations.get_group_conversation_record(group, task_id)
        )
      end)

      {:ok, round1_record} = SalixIM.Conversations.get_group_conversation_record(group, task_id)
      first_result_seq = get_in(round1_record, ["metadata", "task_request", "first_result_seq"])
      assert is_integer(first_result_seq) and first_result_seq > 0

      round1_review_job =
        all_enqueued(worker: CommaWeb.TaskRequestReceipts, args: %{"task_id" => task_id})
        |> Enum.find(&(&1.args["status"] == "ready_for_review"))

      assert round1_review_job != nil
      assert round1_review_job.args["result_seq"] == first_result_seq

      # Owner reopens the Task and round 2 also finishes before any Oban job runs.
      RequestWorker.answer("Also add risks", "Working on risks B...")

      assert {:ok, _} =
               SalixIM.ConversationServer.append_group_conversation_message(
                 group,
                 task_id,
                 %{
                   "actor_type" => "user",
                   "user_id" => c.me.user["id"],
                   "content" => "Also add risks",
                   "client_request_id" => "reopen-cft-out-of-order-" <> task_id
                 }
               )

      settle_until(fn ->
        match?(
          {:ok, %{"status" => "ready_for_review"}},
          SalixIM.Conversations.get_group_conversation_record(group, task_id)
        ) and
          Enum.count(
            all_enqueued(worker: CommaWeb.TaskRequestReceipts, args: %{"task_id" => task_id}),
            &(&1.args["status"] == "ready_for_review")
          ) >= 2
      end)

      round2_review_job =
        all_enqueued(worker: CommaWeb.TaskRequestReceipts, args: %{"task_id" => task_id})
        |> Enum.filter(&(&1.args["status"] == "ready_for_review"))
        |> Enum.max_by(&(&1.args["version"] || 0))

      assert round2_review_job.args["version"] > round1_review_job.args["version"]
      assert round2_review_job.args["result_seq"] == first_result_seq

      # Execute round 2 receipt BEFORE round 1 receipt.
      assert :ok = perform_job(CommaWeb.TaskRequestReceipts, round2_review_job.args)
      assert :ok = perform_job(CommaWeb.TaskRequestReceipts, round1_review_job.args)

      assert %{cft_reply_status: "pending_review", cft_reply_draft: "Q4 draft A."} =
               Comma.Repo.get!(Comma.Data.TaskRequest, request.id)
    end

    test "its Worker's result waits as the member's draft, never the Router's; a result of files alone is an empty draft",
         c do
      start_supervised!({RequestWorker, self()})
      {:ok, scope} = CommaWeb.SalixClient.resolve_workspace_scope(c.me.workspace)
      RequestWorker.watch_router(scope["router_conversation_id"])
      SystemsRuntime.put_env(:salix_agent, :llm, RequestWorker)
      group = c.me.workspace["default_group_id"]
      request = send_home!(c, "Plot the incident", nil)

      assert %{"task" => %{"id" => task_id}} =
               req(c.me, :post, "#{c.incoming}/#{request.id}/accept") |> expect_status(200)

      settle()

      # Its first result is a file with no words: a draft still waits, empty.
      :ok = files_only!(group, task_id)
      put_done!(group, task_id, c.me.user["id"])
      take_receipt!(group, task_id)
      refute_received :router_asked

      assert %{cft_reply_status: "pending_review", cft_reply_draft: ""} =
               Comma.Repo.get!(Comma.Data.TaskRequest, request.id)

      assert all_enqueued(worker: CommaWeb.TaskRequestReceipts, args: %{"tell" => true}) == []
      req(c.me, :post, "#{c.incoming}/#{request.id}/cft-reply/publish") |> expect_status(400)

      assert %{"cft" => %{"reply" => %{"status" => "publishing"}}} =
               publish!(c, Comma.Repo.get!(Comma.Data.TaskRequest, request.id), %{
                 "content" => "The incident chart is in the Task."
               })
    end

    test "a suppressed reply goes nowhere and its words reach no sent view", c do
      request = drafted!(c, "Check the on-call rota", "Private notes about the rota")

      assert %{"cft" => %{"reply" => %{"status" => "suppressed"}}} =
               req(c.me, :post, "#{c.incoming}/#{request.id}/cft-reply/suppress")
               |> expect_status(200)

      assert %{"error" => "cft_reply_not_pending"} =
               req(c.me, :post, "#{c.incoming}/#{request.id}/cft-reply/publish")
               |> expect_status(409)

      run_replies()
      refute_received {:thread_post, _, _, _, _, _}

      assert %{task_reply: nil, cft_reply_published_content: nil} =
               Comma.Repo.get!(Comma.Data.TaskRequest, request.id)

      assert %{"reply" => nil} =
               req(c.me, :get, "/v1/comma/sent-task-requests/#{request.id}")
               |> expect_status(200)

      refute req(c.me, :get, "/v1/comma/sent-task-requests")
             |> expect_status(200)
             |> Jason.encode!() =~ "Private notes"

      # A suppressed or published reply is never drafted over.
      assert {:error, :already_reported} =
               Comma.TaskRequests.record_cft_draft(
                 Comma.Repo.get!(Comma.Data.TaskRequest, request.id),
                 c.me.workspace["default_group_id"],
                 %{"conversation_id" => request.task_id, "status" => "completed"},
                 "New words"
               )
    end

    test "each live check refuses sending, accepting and publishing; a decision suppresses a queued reply, an unread audience retries it",
         c do
      # What changed, the refusal, whether a new request is refused too (a
      # new personal link is a new snapshot), and whether a later read may
      # lift it.
      refusals = [
        {%{allow: false}, "cft_to_personal_disabled", true, false},
        {%{version: 4}, "stale_personal_link", false, false},
        {%{member?: false}, "stale_personal_link", true, false},
        {%{role: nil}, "swarm_access_revoked", true, false},
        {%{audience: :external_or_mixed}, "external_audience_forbidden", true, false},
        {%{audience: :unknown}, "audience_unknown", true, true}
      ]

      allowed = SystemsRuntime.get_env(:comma_web, :cft_personal)

      for {{change, error, new_refused?, transient?}, n} <- Enum.with_index(refusals) do
        # Accepting.
        pending = send_home!(c, "Pending #{n}")
        org_says(change)

        assert %{"error" => ^error} =
                 req(c.me, :post, "#{c.incoming}/#{pending.id}/accept") |> expect_status(403)

        assert %{status: "pending", task_id: nil} =
                 Comma.Repo.get!(Comma.Data.TaskRequest, pending.id)

        # Sending: no target, and a send by an earlier target_ref is refused.
        if new_refused? do
          assert {:ok, %{"targets" => []}} =
                   CommaWeb.TaskRequestTools.targets(c.ctx) |> no_team()

          assert {:error, _refused} =
                   CommaWeb.TaskRequestTools.send_request(
                     %{"target_ref" => home_ref(c), "content" => "Refused #{n}"},
                     c.ctx
                   )

          refute Comma.Repo.get_by(Comma.Data.TaskRequest, content: "Refused #{n}")
        end

        # Publishing.
        SystemsRuntime.put_env(:comma_web, :cft_personal, allowed)
        drafted = drafted!(c, "Drafted #{n}", "Draft #{n}")
        org_says(change)

        assert %{"error" => ^error} =
                 req(c.me, :post, "#{c.incoming}/#{drafted.id}/cft-reply/publish")
                 |> expect_status(403)

        assert reply_status(drafted) == "pending_review"

        # A reply queued before the change: nothing goes out.
        SystemsRuntime.put_env(:comma_web, :cft_personal, allowed)
        publish!(c, drafted)
        org_says(change)
        run_replies()
        refute_received {:thread_post, _, _, _, _, _}

        if transient? do
          # Read again later; after the last attempt the owner decides again.
          assert reply_status(drafted) == "publishing"
          run_replies(attempt: 5)
          assert reply_status(drafted) == "pending_review"
          SystemsRuntime.put_env(:comma_web, :cft_personal, allowed)
          publish!(c, drafted)
          run_replies()
          assert_received {:thread_post, _, _, "Draft " <> _, _, _}
          assert reply_status(drafted) == "published"
        else
          assert reply_status(drafted) == "suppressed"
        end

        assert %{task_reply: nil} = Comma.Repo.get!(Comma.Data.TaskRequest, drafted.id)
        SystemsRuntime.put_env(:comma_web, :cft_personal, allowed)
      end

      # The Comma account stopped in Comma: refused before anything reaches it.
      drafted = drafted!(c, "Before stop", "Draft before stop")
      publish!(c, drafted)

      Comma.Repo.update_all(
        from(u in Comma.Accounts.User, where: u.id == ^c.me.user["id"]),
        set: [status: "disabled"]
      )

      assert {:error, :recipient_inactive} =
               CommaWeb.TaskRequestTools.send_request(
                 %{"target_ref" => home_ref(c), "content" => "Late"},
                 c.ctx
               )

      run_replies()
      refute_received {:thread_post, _, _, _, _, _}
      assert reply_status(drafted) == "suppressed"
    end

    test "known only by a privately confirmed chat link, the request stands only while the link does",
         c do
      org_says(%{identity: :chat_link})

      Comma.Repo.insert!(%Comma.Data.ProviderUserLink{
        id: "pul_home",
        provider: "lark",
        connect_id: "con_home",
        subject_id: "ou_alice",
        user_id: c.me.user["id"],
        status: "active",
        linked_at: SystemsClock.utc_now(),
        confirmed_privately_at: SystemsClock.utc_now()
      })

      pending = send_home!(c, "Asked through the link")
      assert %{"cft_provider_link_id" => "pul_home"} = pending.source
      drafted = drafted!(c, "Drafted through the link", "Its draft")
      publish!(c, drafted)

      # The chat user ends the link.
      Comma.Repo.delete!(Comma.Repo.get!(Comma.Data.ProviderUserLink, "pul_home"))

      assert %{"error" => "chat_link_revoked"} =
               req(c.me, :post, "#{c.incoming}/#{pending.id}/accept") |> expect_status(403)

      run_replies()
      refute_received {:thread_post, _, _, _, _, _}
      assert reply_status(drafted) == "suppressed"

      assert {:error, :chat_link_revoked} =
               CommaWeb.TaskRequestTools.send_request(
                 %{"target_ref" => home_ref(c), "content" => "After the link"},
                 c.ctx
               )
    end

    test "a link changed while the organization answers: the request never takes the new link for the one it asked about",
         c do
      link = fn id, account ->
        Comma.Repo.insert!(%Comma.Data.ProviderUserLink{
          id: id,
          provider: "lark",
          connect_id: "con_home",
          subject_id: "ou_alice",
          user_id: account,
          status: "active",
          linked_at: SystemsClock.utc_now(),
          confirmed_privately_at: SystemsClock.utc_now()
        })
      end

      link.("pul_first", c.me.user["id"])
      other = person("cft-personal-other")

      org_says(%{
        identity: :chat_link,
        rebind_while_resolving: fn ->
          case Comma.Repo.get(Comma.Data.ProviderUserLink, "pul_first") do
            nil ->
              :ok

            first ->
              Comma.Repo.delete!(first)
              link.("pul_second", other.user["id"])
          end
        end
      })

      # The organization was asked about the first link; the second never
      # stands in for it, so nothing is sent.
      assert {:error, :chat_link_revoked} =
               CommaWeb.TaskRequestTools.send_request(
                 %{"target_ref" => home_ref(c), "content" => "Asked while relinking"},
                 c.ctx
               )

      refute Comma.Repo.get_by(Comma.Data.TaskRequest, content: "Asked while relinking")
      assert Comma.Repo.get(Comma.Data.ProviderUserLink, "pul_second")
    end

    test "a reply answers only in the thread it was asked in, never at a channel's top level",
         c do
      # Asked where no thread can be told: nothing is sent.
      top_level = c.origin.("slack", "con_slack", "U_TOP", %{"channel_id" => "C_HOME"})

      assert {:error, :origin_thread_unknown} =
               CommaWeb.TaskRequestTools.send_request(
                 %{"target_ref" => home_ref(c), "content" => "Top level"},
                 top_level
               )

      refute Comma.Repo.get_by(Comma.Data.TaskRequest, content: "Top level")

      # A request whose thread is lost meanwhile: refused, and a queued reply
      # is suppressed without a word to the channel.
      drafted = drafted!(c, "Asked in a thread", "Thread draft", c.slack_ctx)
      queued = drafted!(c, "Queued in a thread", "Queued draft", c.slack_ctx)
      publish!(c, queued)

      for request <- [drafted, queued] do
        Comma.Repo.update_all(
          from(r in Comma.Data.TaskRequest, where: r.id == ^request.id),
          set: [
            source:
              put_in(request.source, ["context"], %{
                "connect_id" => "con_slack",
                "channel_id" => "C_HOME"
              })
          ]
        )
      end

      assert %{"error" => "origin_thread_unknown"} =
               req(c.me, :post, "#{c.incoming}/#{drafted.id}/cft-reply/publish")
               |> expect_status(403)

      run_replies()
      assert reply_status(queued) == "suppressed"
      assert SystemsRuntime.get_env(:comma_web, :slack_thread).posted == []
    end

    test "a write goes out at most once: a lost answer or a raise leaves it uncertain, never sent again",
         c do
      ref = fn request -> "cft-personal-reply:" <> request.id end

      # A first post in a long thread goes straight out: nothing reads the
      # thread back.
      first = drafted!(c, "First in a long thread", "First words", c.slack_ctx)
      publish!(c, first)
      run_replies()
      assert reply_status(first) == "published"
      first_ref = ref.(first)

      assert [{"C_HOME", "1700.1", "First words", ^first_ref}] =
               SystemsRuntime.get_env(:comma_web, :slack_thread).posted

      # Posted, but the answer was lost; or posted, then the connection
      # broke. Either may be in the chat: no attempt sends it again, a later
      # refusal changes nothing, and the owner cannot call it private.
      for {mode, n} <- [{:lost_answer, 1}, {:raise, 2}] do
        slack_says(%{post: mode})
        request = drafted!(c, "Uncertain #{n}", "Uncertain words #{n}", c.slack_ctx)
        publish!(c, request)
        run_replies()
        assert reply_status(request) == "publish_uncertain"

        org_says(%{allow: false})
        run_replies(attempt: 2)
        run_replies(attempt: 5)
        org_says(%{allow: true})
        assert reply_status(request) == "publish_uncertain"

        assert 1 ==
                 Enum.count(
                   SystemsRuntime.get_env(:comma_web, :slack_thread).posted,
                   &(elem(&1, 3) == ref.(request))
                 )

        assert %{"error" => "cft_reply_not_pending"} =
                 req(c.me, :post, "#{c.incoming}/#{request.id}/cft-reply/suppress")
                 |> expect_status(409)

        assert %{"error" => "cft_reply_uncertain"} =
                 req(c.me, :post, "#{c.incoming}/#{request.id}/cft-reply/publish")
                 |> expect_status(409)

        # Other words never: the first may be in the chat.
        assert %{"error" => "cft_reply_frozen"} =
                 req(c.me, :post, "#{c.incoming}/#{request.id}/cft-reply/publish",
                   json: %{"content" => "Other words", "confirm_posted" => true}
                 )
                 |> expect_status(409)

        # Nor again: no way to ask Comma to send it a second time.
        assert %{"error" => _never_again} =
                 req(c.me, :post, "#{c.incoming}/#{request.id}/cft-reply/publish",
                   json: %{"confirm_not_posted" => true}
                 )
                 |> expect_status(400)

        run_replies()

        assert 1 ==
                 Enum.count(
                   SystemsRuntime.get_env(:comma_web, :slack_thread).posted,
                   &(elem(&1, 3) == ref.(request))
                 )
      end
    end

    test "while a write may still be going out, the owner settles nothing; then it is published once",
         c do
      request = drafted!(c, "In flight", "In flight words", c.slack_ctx)
      publish!(c, request)

      # Frozen words, in every state after the first publish.
      assert %{"error" => "cft_reply_frozen"} =
               req(c.me, :post, "#{c.incoming}/#{request.id}/cft-reply/publish",
                 json: %{"content" => "Other words"}
               )
               |> expect_status(409)

      slack_says(%{post: :block})

      [job] =
        all_enqueued(worker: CommaWeb.CftPersonalReplies, args: %{"request_id" => request.id})

      writer = Task.async(fn -> perform_job(CommaWeb.CftPersonalReplies, job.args) end)

      posting =
        receive do
          {:posting, pid} -> pid
        end

      assert reply_status(request) == "publish_uncertain"

      assert %{"error" => "cft_reply_in_flight"} =
               req(c.me, :post, "#{c.incoming}/#{request.id}/cft-reply/publish",
                 json: %{"confirm_posted" => true}
               )
               |> expect_status(409)

      assert reply_status(request) == "publish_uncertain"
      send(posting, :release)
      assert :ok = Task.await(writer, :infinity)
      assert reply_status(request) == "published"

      assert 1 ==
               Enum.count(
                 SystemsRuntime.get_env(:comma_web, :slack_thread).posted,
                 &(elem(&1, 3) == "cft-personal-reply:" <> request.id)
               )
    end

    test "the owner closes an uncertain reply as posted: nothing sent or told, and it never holds a rollback",
         c do
      # Only an uncertain reply is closed so, and the ask is read first.
      pending = drafted!(c, "Still in review", "Review words", c.slack_ctx)

      for {body, status} <- [
            {%{"confirm_posted" => true}, 409},
            {%{"confirm_posted" => true, "confirm_not_posted" => true}, 400},
            {%{"confirm_posted" => "yes"}, 400},
            {%{"confirm_posted" => nil}, 400}
          ] do
        req(c.me, :post, "#{c.incoming}/#{pending.id}/cft-reply/publish", json: body)
        |> expect_status(status)
      end

      assert reply_status(pending) == "pending_review"
      assert all_enqueued(worker: CommaWeb.CftPersonalReplies) == []

      req(c.me, :post, "#{c.incoming}/#{pending.id}/cft-reply/suppress") |> expect_status(200)

      slack_says(%{post: :lost_answer})
      request = drafted!(c, "Seen in the chat", "Seen words", c.slack_ctx)
      publish!(c, request)
      [job] = all_enqueued(worker: CommaWeb.CftPersonalReplies)

      # A rollback waits while the reply waits to go out; a reply left
      # uncertain once its delivery is done does not hold one (nothing sends
      # it again).
      SystemsRuntime.put_env(:comma_core, :cft_to_personal_handoff_enabled, false)
      assert {:error, {:unfinished_requests, 1}} = Comma.CftPersonalHandoff.rollback_check()
      run_replies()
      assert reply_status(request) == "publish_uncertain"
      org_says(%{allow: false})
      assert :ok = Comma.CftPersonalHandoff.rollback_check()

      assert %{cft_reply_published_at: nil} =
               Comma.Repo.get!(Comma.Data.TaskRequest, request.id)

      # The organization ended it meanwhile; the owner can still close it.

      # A job that was left `executing` holds the owner back only while it
      # may still be writing.
      for {ago, status, rollback} <- [
            {60_000, 409, {:error, {:in_flight_replies, 1}}},
            {10 * 60_000, 200, :ok}
          ] do
        Comma.Repo.update_all(from(j in Oban.Job, where: j.id == ^job.id),
          set: [
            state: "executing",
            attempted_at: DateTime.add(SystemsClock.utc_now(), -ago, :millisecond)
          ]
        )

        assert rollback == Comma.CftPersonalHandoff.rollback_check()

        req(c.me, :post, "#{c.incoming}/#{request.id}/cft-reply/publish",
          json: %{"confirm_posted" => true}
        )
        |> expect_status(status)
      end

      assert reply_status(request) == "published_confirmed"

      assert %{cft_reply_published_at: %DateTime{}} =
               Comma.Repo.get!(Comma.Data.TaskRequest, request.id)

      run_replies()

      assert [{"C_HOME", "1700.1", "Seen words", _ref}] =
               SystemsRuntime.get_env(:comma_web, :slack_thread).posted

      # Nothing of it goes to the organization's Router.
      settle()

      case SalixIM.Conversations.list_group_conversation_messages(c.cft, c.cft_router, limit: 50) do
        {:ok, messages} -> refute Jason.encode!(messages) =~ "Seen words"
        {:error, :not_found} -> :ok
      end

      assert :ok = Comma.CftPersonalHandoff.rollback_check()
    end

    test "Lark forgets a uuid after an hour: an uncertain reply is not sent again a day later",
         c do
      SystemsRuntime.put_env(:comma_web, :lark_thread, :lost_answer)
      request = drafted!(c, "Lark uncertain", "Lark words")
      publish!(c, request)
      run_replies()
      assert_received {:thread_post, "con_home", _, "Lark words", _, _}
      assert reply_status(request) == "publish_uncertain"

      SystemsClock.advance(24 * 3_600_000)
      SystemsRuntime.put_env(:comma_web, :lark_thread, :ok)
      run_replies(attempt: 3)
      refute_received {:thread_post, _, _, _, _, _}
      assert reply_status(request) == "publish_uncertain"
    end

    test "the words freeze in the database: a stale publish of other words is refused", c do
      request = drafted!(c, "Frozen by another", "Router words")

      # Another publish froze other words meanwhile, then went back.
      Comma.Repo.update_all(
        from(r in Comma.Data.TaskRequest, where: r.id == ^request.id),
        set: [cft_reply_published_content: "Words frozen first"]
      )

      assert {:error, :cft_reply_frozen} =
               Comma.TaskRequests.claim_cft_reply(
                 request,
                 c.me.workspace["id"],
                 "Stale words",
                 "pending_review",
                 fn _ -> flunk("nothing is queued") end
               )

      assert %{
               cft_reply_status: "pending_review",
               cft_reply_published_content: "Words frozen first"
             } = Comma.Repo.get!(Comma.Data.TaskRequest, request.id)

      assert {:ok, %{"cft" => %{"reply" => %{"status" => "publishing"}}}} =
               Comma.TaskRequests.claim_cft_reply(
                 request,
                 c.me.workspace["id"],
                 "Words frozen first",
                 "pending_review",
                 fn claimed ->
                   %{"request_id" => claimed.id}
                   |> CommaWeb.CftPersonalReplies.new()
                   |> then(&Oban.insert(Comma.Oban, &1))
                 end
               )
    end

    test "a target is named one way only: mixed or mismatched names send nothing", c do
      for args <- [
            %{"target_ref" => home_ref(c), "workspace_id" => c.me.workspace["id"]},
            %{"target_ref" => home_ref(c), "grant_id" => "trg_x"},
            %{"target_ref" => home_ref(c), "kind" => "team_workspace"},
            %{"kind" => "personal_link", "workspace_id" => c.me.workspace["id"]},
            %{
              "target_ref" => "team_workspace:" <> c.me.workspace["id"],
              "kind" => "personal_link"
            },
            %{"target_ref" => "elsewhere:" <> c.me.workspace["id"]},
            %{"workspace_id" => c.me.workspace["id"], "grant_id" => "trg_x"}
          ] do
        assert {:error, :invalid_task_request} =
                 CommaWeb.TaskRequestTools.send_request(
                   Map.put(args, "content", "Mixed target"),
                   c.ctx
                 )
      end

      # No Team binding here: a Team target_ref never falls back to the
      # person's own personal Workspace.
      for kind <- [nil, "team_workspace"] do
        assert {:error, _not_a_team_target} =
                 CommaWeb.TaskRequestTools.send_request(
                   %{
                     "target_ref" => "team_workspace:" <> c.me.workspace["id"],
                     "content" => "Mixed target"
                   }
                   |> then(&if(kind, do: Map.put(&1, "kind", kind), else: &1)),
                   c.ctx
                 )
      end

      refute Comma.Repo.get_by(Comma.Data.TaskRequest, content: "Mixed target")
    end

    # Bob, a colleague in the organization, granted Alice's personal Comma
    # (even to accept automatically); Mallory, a private friend outside it,
    # did too.
    defp colleague!(c) do
      bob =
        person("cft-colleague-#{SystemsRuntime.Proc.unique_integer([:positive])}",
          workspace: true
        )

      grant_credits!(bob.workspace)

      %{grant_id: grant} =
        grant!(bob, c.me, %{"mode" => "auto_accept", "daily_limit" => 200, "pending_limit" => 50})

      org_says(%{
        colleagues: %{
          bob.user["id"] => %{
            bft: "bft_bob",
            membership: "mem_bob",
            version: 7,
            name: "Bob Chen",
            member?: true
          }
        }
      })

      %{
        bob: bob,
        grant: grant,
        ref: "personal_link_grant:" <> grant,
        incoming: "/v1/comma/workspaces/#{bob.workspace["id"]}/task-requests"
      }
    end

    # `n` more of the friend's grants to `grantee`, each from a Workspace of
    # its own and newer than any colleague's.
    defp crowd!(friend, grantee, n) do
      base = Comma.Repo.get!(Comma.Data.Workspace, friend.workspace["id"])
      later = DateTime.add(SystemsClock.utc_now(), 3_600, :second)

      for i <- 1..n do
        id = "#{base.id}_crowd_#{i}"

        Comma.Repo.insert!(
          Ecto.put_meta(
            %{base | id: id, salix_group_id: "grp_" <> id, salix_tenant_id: "ten_" <> id},
            state: :built
          )
        )

        Comma.Repo.insert!(%Comma.Data.TaskRequestGrant{
          id: "trg_" <> id,
          workspace_id: id,
          created_by: friend.user["id"],
          grantee_user_id: grantee.user["id"],
          status: "active",
          mode: "auto_accept",
          daily_limit: 20,
          pending_limit: 10,
          accepted_at: later
        })
      end
    end

    defp colleague_says(bob, change) do
      s = SystemsRuntime.get_env(:comma_web, :cft_personal)
      id = bob.user["id"]
      org_says(%{colleagues: %{id => Map.merge(s.colleagues[id], change)}})
    end

    defp send_colleague!(c, b, content, ctx \\ nil) do
      assert {:ok, %{"status" => "sent", "request_status" => "pending", "to" => "Bob Chen"}} =
               CommaWeb.TaskRequestTools.send_request(
                 %{"target_ref" => b.ref, "kind" => "personal_link_grant", "content" => content},
                 ctx || c.ctx
               )

      Comma.Repo.get_by!(Comma.Data.TaskRequest, content: content)
    end

    defp colleague_drafted!(c, b, content, draft, ctx \\ nil) do
      request = send_colleague!(c, b, content, ctx)

      assert %{"task" => %{"id" => task_id}} =
               req(b.bob, :post, "#{b.incoming}/#{request.id}/accept") |> expect_status(200)

      settle()

      assert {:ok, _drafted} =
               CommaWeb.TaskRequestReceipts.report(
                 request.id,
                 b.bob.workspace["default_group_id"],
                 %{"conversation_id" => task_id, "status" => "ready_for_review"},
                 draft
               )

      Comma.Repo.get!(Comma.Data.TaskRequest, request.id)
    end

    defp revoke!(b),
      do:
        req(
          b.bob,
          :delete,
          "/v1/comma/workspaces/#{b.bob.workspace["id"]}/task-request-grants/#{b.grant}"
        )
        |> expect_status(200)

    test "a colleague's personal Comma, by their grant: only an organization colleague is listed, each request waits for their review, and only what they publish goes back",
         c do
      SystemsRuntime.put_env(:comma_web, :cft_calls, [])
      b = colleague!(c)
      friend = person("cft-friend", workspace: true)
      %{grant_id: friend_grant} = grant!(friend, c.me, %{"mode" => "auto_accept"})
      crowd!(friend, c.me, 101)

      assert {:ok, %{"targets" => targets}} = CommaWeb.TaskRequestTools.targets(c.ctx)

      assert [
               %{"kind" => "personal_link"},
               %{
                 "kind" => "personal_link_grant",
                 "target_ref" => ref,
                 "person" => "Bob Chen",
                 "workspace" => "Personal Comma",
                 "pays" => "personal",
                 "review" => _review
               }
             ] = targets

      assert ref == b.ref
      listed = Jason.encode!(targets)
      refute listed =~ b.bob.user["email"]
      refute listed =~ friend.user["email"]
      refute listed =~ friend_grant

      # The friend outside the organization is never sent to, by target_ref
      # or by grant_id; nor is Bob's grant by grant_id.
      for args <- [
            %{"target_ref" => "personal_link_grant:" <> friend_grant, "content" => "Leak 1"},
            %{"grant_id" => friend_grant, "content" => "Leak 2"},
            %{"grant_id" => b.grant, "content" => "Leak 3"}
          ] do
        assert {:error, _refused} = CommaWeb.TaskRequestTools.send_request(args, c.ctx)
        refute Comma.Repo.get_by(Comma.Data.TaskRequest, content: args["content"])
      end

      request = send_colleague!(c, b, "Draft the release note for the channel")

      # Bob's personal Comma, through his grant, never accepted automatically.
      assert %{org_id: nil, status: "pending", task_id: nil} = request
      assert request.grant_id == b.grant
      assert request.workspace_id == b.bob.workspace["id"]
      assert request.sender_user_id == c.me.user["id"]

      assert %{
               "cft_origin" => true,
               "cft_kind" => "personal_link_grant",
               "cft_org_id" => "org_home",
               "cft_sender_membership_id" => "mem_alice",
               "cft_recipient_bft_user_id" => "bft_bob",
               "cft_recipient_membership_id" => "mem_bob",
               "cft_recipient_personal_link_version" => 7
             } = request.source

      assert request.source["cft_grant_id"] == b.grant

      assert %{"data" => [%{"id" => id, "cft" => cft}]} =
               req(b.bob, :get, b.incoming) |> expect_status(200)

      assert id == request.id
      assert %{"kind" => "personal_link_grant", "org_name" => "Acme", "reply" => nil} = cft

      assert %{"task" => %{"id" => task_id}} =
               req(b.bob, :post, "#{b.incoming}/#{id}/accept") |> expect_status(200)

      settle()
      group = b.bob.workspace["default_group_id"]
      task = %{"conversation_id" => task_id, "status" => "ready_for_review"}

      # Bob's Router reports a draft: no task_reply, nothing told to anyone.
      assert {:ok, _} = CommaWeb.TaskRequestReceipts.report(id, group, task, "Draft: v2 notes")
      assert all_enqueued(worker: CommaWeb.TaskRequestReceipts, args: %{"tell" => true}) == []

      assert :ok =
               perform_job(CommaWeb.TaskRequestReceipts, %{"request_id" => id, "tell" => true})

      assert chat_results(c.cft, c.cft_router) == []
      refute_received {:thread_post, _, _, _, _, _}

      assert %{task_reply: nil, cft_reply_status: "pending_review"} =
               Comma.Repo.get!(Comma.Data.TaskRequest, id)

      # Alice's personal Comma lists it as sent, without the draft.
      sent = req(c.me, :get, "/v1/comma/sent-task-requests") |> expect_status(200)
      assert %{"reply" => nil} = Enum.find(sent["data"], &(&1["id"] == id))
      refute Jason.encode!(sent) =~ "v2 notes"

      # Bob publishes his edit: the words alone go to the thread.
      assert %{"cft" => %{"reply" => %{"status" => "publishing"}}} =
               req(b.bob, :post, "#{b.incoming}/#{id}/cft-reply/publish",
                 json: %{"content" => "Release note is in the doc."}
               )
               |> expect_status(200)

      run_replies()
      operation_ref = "cft-personal-reply:" <> id

      assert_received {:thread_post, "con_home", %{"root_message_id" => "om_ask"},
                       "Release note is in the doc.", _mentions, ^operation_ref}

      assert %{task_reply: nil, cft_reply_status: "published"} =
               Comma.Repo.get!(Comma.Data.TaskRequest, id)

      settle()

      assert {:ok, messages} =
               SalixIM.Conversations.list_group_conversation_messages(c.cft, c.cft_router,
                 limit: 50
               )

      assert [context] =
               Enum.filter(messages, &(get_in(&1, ["metadata", "event_type"]) == "task_request"))

      assert Jason.encode!(context["content"]) =~ "The colleague a member asked"
      refute Jason.encode!(context) =~ b.bob.user["email"]

      # Nothing of the private friend ever reached the organization.
      calls = SystemsRuntime.get_env(:comma_web, :cft_calls)
      assert Enum.any?(calls, &match?({:list_org_personal_link_members, _}, &1))
      refute inspect(calls, limit: :infinity, printable_limit: :infinity) =~ friend.user["id"]
    end

    test "a colleague's request: a revoked grant refuses accepting and suppresses publishing; each live check refuses accepting and publishing",
         c do
      b = colleague!(c)

      # Revoked before it is accepted: declined, and no new request goes.
      pending = send_colleague!(c, b, "Before the revoke")
      revoke!(b)

      assert %{"error" => "task_request_closed"} =
               req(b.bob, :post, "#{b.incoming}/#{pending.id}/accept") |> expect_status(409)

      assert {:error, :not_found} =
               CommaWeb.TaskRequestTools.send_request(
                 %{"target_ref" => b.ref, "content" => "After the revoke"},
                 c.ctx
               )

      refute Comma.Repo.get_by(Comma.Data.TaskRequest, content: "After the revoke")

      assert {:ok, %{"targets" => [%{"kind" => "personal_link"}]}} =
               CommaWeb.TaskRequestTools.targets(c.ctx)

      # Revoked once drafted: Bob's publish is refused and suppresses the
      # reply; a reply queued before the revoke goes nowhere either.
      b = colleague!(c)
      drafted = colleague_drafted!(c, b, "Drafted before the revoke", "Draft A")
      queued = colleague_drafted!(c, b, "Queued before the revoke", "Draft B")

      req(b.bob, :post, "#{b.incoming}/#{queued.id}/cft-reply/publish") |> expect_status(200)
      revoke!(b)

      assert %{"error" => "grant_revoked"} =
               req(b.bob, :post, "#{b.incoming}/#{drafted.id}/cft-reply/publish")
               |> expect_status(403)

      run_replies()
      refute_received {:thread_post, _, _, _, _, _}
      assert reply_status(drafted) == "suppressed"
      assert reply_status(queued) == "suppressed"

      # The colleague left or relinked, the organization turned it off, the
      # asking member left, unlinked or lost the Agent Swarm, or the chat has
      # outsiders: accepting and publishing are refused, nothing goes out.
      b = colleague!(c)
      allowed = SystemsRuntime.get_env(:comma_web, :cft_personal)

      refusals = [
        {fn -> colleague_says(b.bob, %{member?: false}) end, "stale_personal_link"},
        {fn -> colleague_says(b.bob, %{version: 8}) end, "stale_personal_link"},
        {fn -> org_says(%{allow: false}) end, "cft_to_personal_disabled"},
        {fn -> org_says(%{member?: false}) end, "sender_inactive"},
        {fn -> org_says(%{account: "cu_alice_other"}) end, "sender_inactive"},
        # Alice unlinks and links the same account again.
        {fn -> org_says(%{version: 4}) end, "sender_inactive"},
        {fn -> org_says(%{role: nil}) end, "swarm_access_revoked"},
        {fn -> org_says(%{audience: :external_or_mixed}) end, "external_audience_forbidden"}
      ]

      for {{change, error}, n} <- Enum.with_index(refusals) do
        pending = send_colleague!(c, b, "Pending colleague #{n}")
        change.()

        assert %{"error" => ^error} =
                 req(b.bob, :post, "#{b.incoming}/#{pending.id}/accept") |> expect_status(403)

        assert %{status: "pending", task_id: nil} =
                 Comma.Repo.get!(Comma.Data.TaskRequest, pending.id)

        SystemsRuntime.put_env(:comma_web, :cft_personal, allowed)
        drafted = colleague_drafted!(c, b, "Drafted colleague #{n}", "Draft #{n}")
        change.()

        assert %{"error" => ^error} =
                 req(b.bob, :post, "#{b.incoming}/#{drafted.id}/cft-reply/publish")
                 |> expect_status(403)

        run_replies()
        refute_received {:thread_post, _, _, _, _, _}
        assert reply_status(drafted) == "pending_review"

        # A delivery queued before the change: nothing goes out.
        SystemsRuntime.put_env(:comma_web, :cft_personal, allowed)
        req(b.bob, :post, "#{b.incoming}/#{drafted.id}/cft-reply/publish") |> expect_status(200)
        change.()
        run_replies()
        refute_received {:thread_post, _, _, _, _, _}
        assert reply_status(drafted) == "suppressed"

        SystemsRuntime.put_env(:comma_web, :cft_personal, allowed)
        req(b.bob, :post, "#{b.incoming}/#{pending.id}/decline") |> expect_status(200)
      end

      # Relinked, Alice asks again: the new request stands.
      org_says(%{version: 4})
      allowed = SystemsRuntime.get_env(:comma_web, :cft_personal)
      relinked = send_colleague!(c, b, "After the relink")
      assert %{"cft_sender_personal_link_version" => 4} = relinked.source
      req(b.bob, :post, "#{b.incoming}/#{relinked.id}/accept") |> expect_status(200)
      SystemsRuntime.put_env(:comma_web, :cft_personal, allowed)
    end

    test "a colleague's grant revoked once the delivery checked it: the write never begins, and a later Router append of a published reply checks again",
         c do
      b = colleague!(c)

      # The delivery checked the request; the grant is revoked before its
      # write begins: suppressed, nothing written.
      publishing = colleague_drafted!(c, b, "Revoked mid-delivery", "Draft mid")
      req(b.bob, :post, "#{b.incoming}/#{publishing.id}/cft-reply/publish") |> expect_status(200)
      request = Comma.Repo.get!(Comma.Data.TaskRequest, publishing.id)
      assert :ok = Comma.CftPersonalHandoff.verify_request(request)
      revoke!(b)

      assert {:error, :grant_revoked} = Comma.TaskRequests.begin_cft_reply_write(request)
      assert reply_status(request) == "suppressed"
      run_replies()
      refute_received {:thread_post, _, _, _, _, _}

      # Posted, its Router context lost: appended again while it stands,
      # never once the grant is revoked, and it stays published.
      b = colleague!(c)
      standing = colleague_drafted!(c, b, "Posted and standing", "Draft standing")
      revoked = colleague_drafted!(c, b, "Posted then revoked", "Draft revoked")

      for r <- [standing, revoked] do
        Comma.Repo.update_all(
          from(t in Comma.Data.TaskRequest, where: t.id == ^r.id),
          set: [
            cft_reply_status: "published",
            cft_reply_published_content: "Posted: " <> r.content
          ]
        )
      end

      assert :ok =
               perform_job(CommaWeb.CftPersonalReplies, %{"request_id" => standing.id})

      revoke!(b)

      assert :ok =
               perform_job(CommaWeb.CftPersonalReplies, %{"request_id" => revoked.id})

      settle()
      told = Jason.encode!(router_context(c))
      assert told =~ "Posted: Posted and standing"
      refute told =~ "Posted then revoked"
      assert reply_status(revoked) == "published"
    end

    test "a colleague's grant revoked while the write is out: posted once, kept published, and nothing reaches the Agent Swarm's Router",
         c do
      b = colleague!(c)

      # Standing: the confirmed post reaches the Router.
      standing = colleague_drafted!(c, b, "Standing write", "Draft standing", c.slack_ctx)

      req(b.bob, :post, "#{b.incoming}/#{standing.id}/cft-reply/publish",
        json: %{"content" => "Words while standing"}
      )
      |> expect_status(200)

      run_replies()
      assert reply_status(standing) == "published"

      # Revoked while the provider has the write: it answers, and the reply
      # stays published without a word to the Router.
      revoked = colleague_drafted!(c, b, "Revoked write", "Draft revoked", c.slack_ctx)

      req(b.bob, :post, "#{b.incoming}/#{revoked.id}/cft-reply/publish",
        json: %{"content" => "Words while revoked"}
      )
      |> expect_status(200)

      slack_says(%{post: :block})

      [job] =
        all_enqueued(worker: CommaWeb.CftPersonalReplies, args: %{"request_id" => revoked.id})

      writer = Task.async(fn -> perform_job(CommaWeb.CftPersonalReplies, job.args) end)

      posting =
        receive do
          {:posting, pid} -> pid
        end

      revoke!(b)
      send(posting, :release)
      assert :ok = Task.await(writer, :infinity)
      assert reply_status(revoked) == "published"

      # Again later: nothing is posted again, nothing told.
      assert :ok = perform_job(CommaWeb.CftPersonalReplies, job.args)

      assert 1 ==
               Enum.count(
                 SystemsRuntime.get_env(:comma_web, :slack_thread).posted,
                 &(elem(&1, 3) == "cft-personal-reply:" <> revoked.id)
               )

      settle()
      told = Jason.encode!(router_context(c))
      assert told =~ "Words while standing"
      refute told =~ "Words while revoked"
    end

    test "a colleague's personal Comma waits for its own switch; the member's own does not",
         c do
      b = colleague!(c)
      SystemsRuntime.put_env(:comma_core, :cft_to_personal_colleague_handoff_enabled, false)

      assert {:ok, %{"targets" => [%{"kind" => "personal_link"}]}} =
               CommaWeb.TaskRequestTools.targets(c.ctx)

      assert {:error, :cft_to_personal_unavailable} =
               CommaWeb.TaskRequestTools.send_request(
                 %{"target_ref" => b.ref, "content" => "Switch off"},
                 c.ctx
               )

      refute Comma.Repo.get_by(Comma.Data.TaskRequest, content: "Switch off")
      send_home!(c, "Own personal Comma still")

      # A rollback to a release without colleagues waits for theirs only.
      SystemsRuntime.put_env(:comma_core, :cft_to_personal_colleague_handoff_enabled, true)
      pending = send_colleague!(c, b, "Open colleague request")

      assert {:error, :cft_to_personal_colleague_handoff_enabled} =
               Comma.CftPersonalHandoff.colleague_rollback_check()

      SystemsRuntime.put_env(:comma_core, :cft_to_personal_colleague_handoff_enabled, false)

      assert {:error, {:unfinished_requests, 1}} =
               Comma.CftPersonalHandoff.colleague_rollback_check()

      req(b.bob, :post, "#{b.incoming}/#{pending.id}/decline") |> expect_status(200)
      assert :ok = Comma.CftPersonalHandoff.colleague_rollback_check()
    end

    defp router_context(c) do
      case SalixIM.Conversations.list_group_conversation_messages(c.cft, c.cft_router, limit: 50) do
        {:ok, messages} ->
          Enum.filter(messages, &(get_in(&1, ["metadata", "event_type"]) == "task_request"))

        {:error, :not_found} ->
          []
      end
    end

    test "a BridgeForTeams from before fails closed for personal Comma and keeps the Team path",
         c do
      pending = send_home!(c, "Before the rollback")
      SystemsRuntime.put_env(:comma_core, :cft_bridge_mod, TeamOnlyBridge)

      # No personal target: the Team path answers as it did.
      assert {:error, :not_bound} = CommaWeb.TaskRequestTools.targets(c.ctx)

      assert {:error, :bft_subsystem_unavailable} =
               CommaWeb.TaskRequestTools.send_request(
                 %{"target_ref" => home_ref(c), "content" => "During the rollback"},
                 c.ctx
               )

      req(c.me, :post, "#{c.incoming}/#{pending.id}/accept") |> expect_status(503)

      assert %{status: "pending"} = Comma.Repo.get!(Comma.Data.TaskRequest, pending.id)
    end

    test "the release switch gates new requests, and a rollback waits for it and for every open request",
         c do
      pending = send_home!(c, "Open when the switch goes off")
      drafted = drafted!(c, "Drafted before the rollback", "Draft before the rollback")

      # A release from before reports through task_reply: a drafted request
      # gives it nothing to write.
      assert {:error, :already_reported} =
               Comma.TaskRequests.record_report(
                 drafted,
                 c.me.workspace["default_group_id"],
                 %{"conversation_id" => drafted.task_id, "status" => "completed"},
                 "Old path report"
               )

      assert %{task_reply: nil} = Comma.Repo.get!(Comma.Data.TaskRequest, drafted.id)

      assert {:error, :cft_to_personal_handoff_enabled} =
               Comma.CftPersonalHandoff.rollback_check()

      SystemsRuntime.put_env(:comma_core, :cft_to_personal_handoff_enabled, false)

      assert {:ok, %{"targets" => []}} = CommaWeb.TaskRequestTools.targets(c.ctx) |> no_team()

      assert {:error, :cft_to_personal_unavailable} =
               CommaWeb.TaskRequestTools.send_request(
                 %{"target_ref" => home_ref(c), "content" => "Switch off"},
                 c.ctx
               )

      refute Comma.Repo.get_by(Comma.Data.TaskRequest, content: "Switch off")
      assert {:error, {:unfinished_requests, 2}} = Comma.CftPersonalHandoff.rollback_check()

      req(c.me, :post, "#{c.incoming}/#{pending.id}/decline") |> expect_status(200)

      req(c.me, :post, "#{c.incoming}/#{drafted.id}/cft-reply/suppress")
      |> expect_status(200)

      assert :ok = Comma.CftPersonalHandoff.rollback_check()
    end
  end
end
