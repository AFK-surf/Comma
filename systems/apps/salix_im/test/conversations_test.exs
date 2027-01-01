defmodule SalixIM.ConversationsTest do
  require SystemsRuntime.Proc

  use SystemsClock.Case, async: false
  use SalixStore.QueueCase, queues: [:conversation_search_jobs]

  use SalixAgent.TestSupport.Settle
  @participant_identity_slots_field "_participant_identity_slots"

  alias SalixIM.{
    ConversationParticipantActivity,
    ConversationParticipantPGStore,
    ConversationPGStore,
    ConversationPlacement,
    ConversationSearchProjection,
    ConversationServer,
    Conversations,
    RouterConversationInput
  }

  alias SalixIM.Provider.Slack.ConversationIngress, as: SlackConversationIngress
  alias SalixIM.ConversationSeedInput
  alias SalixStore.{CasRecord, ConversationSearch, Ids, Keys, Repo, S3}
  alias SalixAgent.InternalSessionStore.PGCodec

  defmodule RealtimeSessionActivity do
    @moduledoc false
    @behaviour SalixIM.Ports.SessionActivity

    @state_key {__MODULE__, :state}

    def configure(owner, agent_id, session_id, snapshot) do
      SystemsRuntime.PersistentTerm.put(@state_key, %{
        owner: owner,
        default_ref: {agent_id, session_id},
        fail_next_gets: %{},
        snapshots: %{{agent_id, session_id} => snapshot},
        subscribers: %{}
      })
    end

    def track_gets do
      state = SystemsRuntime.PersistentTerm.get(@state_key)
      SystemsRuntime.PersistentTerm.put(@state_key, Map.put(state, :track_gets, true))
    end

    def block_next_get do
      state = SystemsRuntime.PersistentTerm.get(@state_key)
      SystemsRuntime.PersistentTerm.put(@state_key, Map.put(state, :block_next_get, true))
    end

    def fail_next_get(agent_id, session_id) do
      state = SystemsRuntime.PersistentTerm.get(@state_key)
      ref = {agent_id, session_id}

      SystemsRuntime.PersistentTerm.put(@state_key, %{
        state
        | fail_next_gets: Map.update(state.fail_next_gets, ref, 1, &(&1 + 1))
      })
    end

    def publish(snapshot) do
      state = SystemsRuntime.PersistentTerm.get(@state_key)
      {agent_id, session_id} = state.default_ref
      publish(agent_id, session_id, snapshot)
    end

    def replace_without_notify(snapshot) do
      state = SystemsRuntime.PersistentTerm.get(@state_key)
      ref = state.default_ref

      SystemsRuntime.PersistentTerm.put(@state_key, %{
        state
        | snapshots: Map.put(state.snapshots, ref, snapshot)
      })

      :ok
    end

    def publish(agent_id, session_id, snapshot) do
      state = SystemsRuntime.PersistentTerm.get(@state_key)
      ref = {agent_id, session_id}
      next_state = %{state | snapshots: Map.put(state.snapshots, ref, snapshot)}
      SystemsRuntime.PersistentTerm.put(@state_key, next_state)

      state.subscribers
      |> Map.get(ref, MapSet.new())
      |> Enum.each(&send(&1, {:session_activity_updated, agent_id, session_id}))

      :ok
    end

    def clear, do: SystemsRuntime.PersistentTerm.erase(@state_key)

    @impl true
    def get(agent_id, session_id) do
      state = SystemsRuntime.PersistentTerm.get(@state_key)
      ref = {agent_id, session_id}

      if state[:block_next_get] do
        SystemsRuntime.PersistentTerm.put(@state_key, Map.delete(state, :block_next_get))

        SystemsRuntime.Proc.send(
          state.owner,
          {:session_activity_blocked, SystemsRuntime.Proc.self()}
        )

        SystemsRuntime.Proc.receive do
          :release_session_activity -> :ok
        end
      end

      if state[:track_gets],
        do:
          SystemsRuntime.Proc.send(
            state.owner,
            {:participant_activity_read, SystemsRuntime.Proc.self()}
          )

      case Map.get(state.fail_next_gets, ref, 0) do
        remaining when remaining > 0 ->
          next_failures =
            if remaining == 1,
              do: Map.delete(state.fail_next_gets, ref),
              else: Map.put(state.fail_next_gets, ref, remaining - 1)

          SystemsRuntime.PersistentTerm.put(@state_key, %{state | fail_next_gets: next_failures})
          {:error, :temporary_session_activity_unavailable}

        _none ->
          Map.fetch(state.snapshots, ref)
      end
    end

    @impl true
    def subscribe(agent_id, session_id) do
      state = SystemsRuntime.PersistentTerm.get(@state_key)
      ref = {agent_id, session_id}

      SystemsRuntime.PersistentTerm.put(@state_key, %{
        state
        | subscribers:
            Map.update(
              state.subscribers,
              ref,
              MapSet.new([SystemsRuntime.Proc.self()]),
              &MapSet.put(&1, SystemsRuntime.Proc.self())
            )
      })

      SystemsRuntime.Proc.send(
        state.owner,
        {:participant_session_subscription, SystemsRuntime.Proc.self(), agent_id, session_id}
      )

      :ok
    end

    @impl true
    def unsubscribe(agent_id, session_id) do
      state = SystemsRuntime.PersistentTerm.get(@state_key)
      ref = {agent_id, session_id}

      remaining =
        state.subscribers
        |> Map.get(ref, MapSet.new())
        |> MapSet.delete(SystemsRuntime.Proc.self())

      subscribers =
        if MapSet.size(remaining) == 0,
          do: Map.delete(state.subscribers, ref),
          else: Map.put(state.subscribers, ref, remaining)

      SystemsRuntime.PersistentTerm.put(@state_key, %{state | subscribers: subscribers})

      SystemsRuntime.Proc.send(
        state.owner,
        {:participant_session_unsubscription, SystemsRuntime.Proc.self(), agent_id, session_id}
      )

      :ok
    end
  end

  defmodule BlockingAgentDelivery do
    @moduledoc false
    @behaviour SalixIM.Ports.AgentDelivery

    @impl true
    def notify_conversation(agent, source),
      do: SalixIM.TestSupport.ConversationDelivery.notify(__MODULE__, agent, source)

    def deliver(_agent_id, _payload, _opts) do
      test_pid = SystemsRuntime.fetch_env!(:salix_im, :blocking_agent_delivery_test_pid)
      owner_ref = SystemsRuntime.Proc.monitor(test_pid)
      SystemsRuntime.Proc.send(test_pid, {:agent_delivery_blocked, SystemsRuntime.Proc.self()})

      SystemsRuntime.Proc.receive do
        :release_agent_delivery ->
          SystemsRuntime.Proc.demonitor(owner_ref, [:flush])
          {:ok, :created}

        {:DOWN, ^owner_ref, :process, _, _} ->
          exit(:shutdown)
      end
    end

    @impl true
    defdelegate get_session(agent_id, session_id, opts),
      to: SalixIM.TestSupport.AgentDelivery

    @impl true
    defdelegate get_session_messages(agent_id, session_id),
      to: SalixIM.TestSupport.AgentDelivery
  end

  defmodule BlockingProviderDelivery do
    def post_message(_, _, _, _), do: BlockingAgentDelivery.deliver(nil, nil, [])
    def find_message(_, _, _, _, _), do: {:ok, nil}
  end

  defmodule LostConversationHints do
    def notify_conversation(_, _), do: :ok
  end

  defmodule CaptureAgentDelivery do
    @moduledoc false
    @behaviour SalixIM.Ports.AgentDelivery

    @impl true
    def notify_conversation(agent, source),
      do: SalixIM.TestSupport.ConversationDelivery.notify(__MODULE__, agent, source)

    @impl true
    def conversation_progress(_, _, participant),
      do: CasRecord.get("test/conversation-delivery/#{participant}")

    def deliver(agent_id, payload, opts) do
      SystemsRuntime.Proc.send(
        SystemsRuntime.fetch_env!(:salix_im, :capture_agent_delivery_test_pid),
        {:captured_agent_delivery, agent_id, payload, opts}
      )

      {:ok, :created}
    end

    @impl true
    def get_session(_agent_id, _session_id, _opts), do: {:error, :not_implemented}

    @impl true
    def get_session_messages(_agent_id, _session_id), do: {:error, :not_implemented}
  end

  defmodule TaskSessionActivity do
    @moduledoc false
    @behaviour SalixIM.Ports.SessionActivity

    use Agent

    def start_link(_opts),
      do:
        Agent.start_link(
          fn ->
            %{
              activities: %{},
              subscriptions: MapSet.new(),
              get_failures: %{},
              get_counts: %{}
            }
          end,
          name: __MODULE__
        )

    def fail_next_gets(agent_id, session_id, count) when is_integer(count) and count > 0 do
      Agent.update(
        __MODULE__,
        &put_in(&1, [:get_failures, {agent_id, session_id}], count)
      )
    end

    def get_count(agent_id, session_id),
      do: Agent.get(__MODULE__, &Map.get(&1.get_counts, {agent_id, session_id}, 0))

    def set(agent_id, session_id, state, updated_at, issue \\ nil, version \\ nil, status \\ "") do
      version = if version == :missing, do: nil, else: version || Integer.to_string(updated_at)

      activity =
        %{
          "state" => state,
          "status" => status,
          "updated_at" => updated_at
        }
        |> then(fn activity ->
          if is_binary(version), do: Map.put(activity, "version", version), else: activity
        end)
        |> then(fn activity ->
          if is_binary(issue), do: Map.put(activity, "issue", issue), else: activity
        end)

      Agent.update(
        __MODULE__,
        &put_in(&1, [:activities, {agent_id, session_id}], activity)
      )
    end

    def notify(agent_id, session_id) do
      __MODULE__
      |> Agent.get(
        &Enum.filter(&1.subscriptions, fn {id, sid, _pid} ->
          id == agent_id and sid == session_id
        end)
      )
      |> Enum.each(fn {_id, _sid, pid} ->
        SystemsRuntime.Proc.send(pid, {:session_activity_updated, agent_id, session_id})
      end)
    end

    def subscribed?(agent_id, session_id, pid),
      do:
        Agent.get(
          __MODULE__,
          &MapSet.member?(&1.subscriptions, {agent_id, session_id, pid})
        )

    @impl true
    def get(agent_id, session_id) do
      session_ref = {agent_id, session_id}

      Agent.get_and_update(__MODULE__, fn state ->
        failures = Map.get(state.get_failures, session_ref, 0)

        state =
          update_in(
            state,
            [:get_counts],
            &Map.update(&1, session_ref, 1, fn count -> count + 1 end)
          )

        if failures > 0 do
          state = put_in(state, [:get_failures, session_ref], failures - 1)
          {{:error, :injected_activity_read_failure}, state}
        else
          case Map.get(state.activities, session_ref) do
            nil -> {{:error, :not_found}, state}
            activity -> {{:ok, activity}, state}
          end
        end
      end)
    end

    @impl true
    def subscribe(agent_id, session_id) do
      subscriber = SystemsRuntime.Proc.self()

      Agent.update(
        __MODULE__,
        &Map.update!(&1, :subscriptions, fn subscriptions ->
          MapSet.put(subscriptions, {agent_id, session_id, subscriber})
        end)
      )

      :ok
    end

    @impl true
    def unsubscribe(agent_id, session_id) do
      subscriber = SystemsRuntime.Proc.self()

      Agent.update(
        __MODULE__,
        &Map.update!(&1, :subscriptions, fn subscriptions ->
          MapSet.delete(subscriptions, {agent_id, session_id, subscriber})
        end)
      )

      :ok
    end
  end

  setup do
    SalixAgent.TestSupport.stop_all_agents()
    SalixIM.TestSupport.Fleet.stop_all!()

    prev_s3 = SystemsRuntime.get_env(:salix_store, :s3_backend)
    prev_llm = SystemsRuntime.get_env(:salix_agent, :llm)
    prev_agent_delivery = SystemsRuntime.get_env(:salix_im, :agent_delivery_mod)
    prev_session_activity = SystemsRuntime.get_env(:salix_im, :session_activity_mod)

    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)
    SystemsRuntime.put_env(:salix_agent, :llm, SalixAgent.LLM.Mock)
    SystemsRuntime.put_env(:salix_im, :agent_delivery_mod, SalixIM.TestSupport.AgentDelivery)

    SystemsRuntime.put_env(
      :salix_im,
      :session_activity_mod,
      SalixIM.TestSupport.SessionActivity
    )

    start_supervised!(SalixStore.S3.Fake)
    start_supervised!(SalixAgent.LLM.Mock)

    on_exit(fn ->
      try do
        SalixAgent.TestSupport.stop_all_agents()
        SalixIM.TestSupport.Fleet.stop_all!()
      after
        restore(:salix_store, :s3_backend, prev_s3)
        restore(:salix_agent, :llm, prev_llm)
        restore(:salix_im, :agent_delivery_mod, prev_agent_delivery)
        restore(:salix_im, :session_activity_mod, prev_session_activity)
        SystemsRuntime.delete_env(:salix_im, :blocking_agent_delivery_test_pid)
      end
    end)

    tenant_id = SalixAgent.TestSupport.new_tenant_id()
    group_id = SalixStore.Ids.new_group_id(tenant_id)
    SalixAgent.TestSupport.create_control_group!(group_id, %{"name" => "IM"})

    router =
      SalixAgent.TestSupport.create_control_agent_in_group!(tenant_id, group_id, %{
        "name" => "Router",
        "role" => "router"
      })

    worker =
      SalixAgent.TestSupport.create_control_agent_in_group!(tenant_id, group_id, %{
        "name" => "Worker",
        "role" => "worker"
      })

    router_id = router["agent_id"]
    worker_id = worker["agent_id"]

    {:ok, group} =
      SalixStore.CasRecord.update(Keys.ctl_group(group_id), fn group ->
        Map.put(group, "router_agent_id", router_id)
      end)

    {:ok,
     %{
       tenant_id: tenant_id,
       group_id: group_id,
       router: router,
       router_id: router_id,
       router_session_id: router["router_session_id"],
       router_conversation_id: group["router_conversation_id"],
       worker: worker,
       worker_id: worker_id
     }}
  end

  @tag :desktop_meeting
  test "meeting entry waits, reuses its Task and archives an unrecorded reminder", ctx do
    entry = %{
      "occurrence_id" => "meeting-occurrence-test-1",
      "name" => "Zoom",
      "started_at" => 1_000,
      "archive_date" => "2026-09-09"
    }

    assert {:ok, task} =
             SalixIM.DesktopMeetingInput.ensure(
               ctx.group_id,
               ctx.router_id,
               ctx.worker_id,
               "owner-user-1",
               entry
             )

    id = task["conversation_id"]
    assert task["metadata"]["desktop_meeting"]["phase"] == "awaiting_recording"

    assert {:ok, again} =
             SalixIM.DesktopMeetingInput.ensure(
               ctx.group_id,
               ctx.router_id,
               ctx.worker_id,
               "owner-user-1",
               entry
             )

    assert again["conversation_id"] == id

    assert {:ok, [context]} =
             Conversations.list_group_conversation_messages(ctx.group_id, id, limit: 10)

    assert context["delivery_filter"] == %{"participant_ids" => []}

    assert {:ok, archived} =
             ConversationServer.desktop_meeting(ctx.group_id, id, "owner-user-1", %{
               "action" => "dismiss",
               "version" => 1
             })

    assert archived["status"] == "archived"
    assert archived["archived_from_status"] == "cancelled"

    assert {:error, :not_found} =
             ConversationServer.desktop_meeting(ctx.group_id, id, "another-user", %{
               "action" => "recording",
               "version" => 2
             })

    assert {:ok, same} =
             ConversationServer.desktop_meeting(ctx.group_id, id, "owner-user-1", %{
               "action" => "recording",
               "version" => 1
             })

    assert same["status"] == "archived"

    assert {:ok, recovered} =
             SalixIM.DesktopMeetingInput.ensure(
               ctx.group_id,
               ctx.router_id,
               ctx.worker_id,
               "owner-user-1",
               entry
             )

    assert recovered["status"] == "archived"
    assert recovered["metadata"]["desktop_meeting"]["phase"] == "dismissed"
  end

  test "generic create cannot persist product-owned source refs", %{
    group_id: group_id
  } do
    protected_ref = "task-protected-authz"

    case SalixIM.ConversationInput.create_group_conversation(group_id, %{
           "title" => "Reject protected source refs",
           "source_refs" => %{"parent_task_id" => protected_ref}
         }) do
      {:error, {:bad_request, "parent_task_id are product-owned"}} ->
        :ok

      {:ok, %{"conversation_id" => conversation_id}} ->
        assert {:ok, persisted} =
                 Conversations.get_group_conversation(group_id, conversation_id)

        assert persisted["source_refs"]["parent_task_id"] == protected_ref

        flunk("generic conversation create persisted product-owned parent_task_id")

      other ->
        flunk("generic conversation create returned unexpected result: #{inspect(other)}")
    end

    assert {:error, {:bad_request, "parent_task_id are product-owned"}} =
             SalixIM.ConversationInput.create_group_conversation_with_id(
               group_id,
               Ids.new_conversation_id(),
               %{
                 "title" => "Reject protected source refs with id",
                 "source_refs" => %{"parent_task_id" => protected_ref}
               }
             )
  end

  test "message pages are positioned by seq, bounded, and report the span they read", %{
    group_id: group_id
  } do
    assert {:ok, %{"conversation_id" => conversation_id}} =
             SalixIM.ConversationInput.create_group_conversation(group_id, %{
               "title" => "Message page reads",
               "participants" => [user_participant(SystemsClock.system_time(:millisecond))]
             })

    page = fn opts ->
      Conversations.list_group_conversation_message_page(group_id, conversation_id, opts)
    end

    # An empty Conversation has an empty tail page and no bounds; no seq exists
    # to position on.
    assert {:ok,
            %{
              "messages" => [],
              "covered" => nil,
              "bounds" => nil,
              "has_older" => false,
              "has_newer" => false
            }} = page.([])

    assert {:error, :not_found} = page.(before: 1)

    for index <- 1..12 do
      assert {:ok, %{"seq" => ^index}} =
               ConversationServer.append_group_conversation_message(
                 group_id,
                 conversation_id,
                 %{"content" => "page #{index}", "client_request_id" => "page-#{index}"}
               )
    end

    seqs = fn %{"messages" => messages} -> Enum.map(messages, & &1["seq"]) end
    bounds = %{"head_seq" => 1, "tail_seq" => 12}

    assert {:ok, tail} = page.(limit: 5)
    assert seqs.(tail) == [8, 9, 10, 11, 12]

    assert %{
             "covered" => %{"first_seq" => 8, "last_seq" => 12},
             "has_older" => true,
             "has_newer" => false,
             "bounds" => ^bounds
           } = tail

    assert {:ok, before} = page.(before: 8, limit: 5)
    assert seqs.(before) == [3, 4, 5, 6, 7]
    assert %{"has_older" => true, "has_newer" => true, "bounds" => ^bounds} = before

    # A page that reaches the head is short and says there is nothing older.
    assert {:ok, head} = page.(before: "3", limit: "5")
    assert seqs.(head) == [1, 2]
    assert %{"covered" => %{"first_seq" => 1, "last_seq" => 2}, "has_older" => false} = head

    assert {:ok, %{"messages" => [], "covered" => nil, "has_older" => false, "has_newer" => true}} =
             page.(before: 1)

    assert {:ok, after_page} = page.(after: 10, limit: 5)
    assert seqs.(after_page) == [11, 12]
    assert %{"has_older" => true, "has_newer" => false} = after_page

    assert {:ok, %{"messages" => [], "covered" => nil, "has_older" => true, "has_newer" => false}} =
             page.(after: 12)

    assert {:ok, around} = page.(around: 6, limit: 5)
    assert seqs.(around) == [4, 5, 6, 7, 8]
    assert %{"has_older" => true, "has_newer" => true} = around

    # Near an end, an around page fills toward the other end.
    assert {:ok, around_tail} = page.(around: 12, limit: 5)
    assert seqs.(around_tail) == [8, 9, 10, 11, 12]

    # Without a limit, a page holds every later message here.
    assert {:ok, default_page} = page.(after: 1)
    assert seqs.(default_page) == Enum.to_list(2..12)

    # A seq outside this Conversation's head and tail is not a position.
    assert {:error, :not_found} = page.(around: 206)
    assert {:error, :not_found} = page.(after: 9_999)

    for bad <- [
          [before: 8, after: 2],
          [before: 0],
          [around: "six"],
          [after: Ids.new_message_id()],
          [limit: 0],
          [limit: "ten"]
        ] do
      assert {:error, {:bad_request, _message}} = page.(bad)
    end
  end

  test "a message page never reads another Conversation's Messages", %{group_id: group_id} do
    # Same Group. The other Conversation is longer, so its tail seq and its
    # Message ids are well formed but are not positions in the reader.
    [reader, other] =
      for {title, count} <- [{"Page reader", 3}, {"Other Conversation", 6}] do
        assert {:ok, %{"conversation_id" => conversation_id}} =
                 SalixIM.ConversationInput.create_group_conversation(group_id, %{
                   "title" => title,
                   "participants" => [user_participant(SystemsClock.system_time(:millisecond))]
                 })

        for index <- 1..count do
          assert {:ok, _} =
                   ConversationServer.append_group_conversation_message(
                     group_id,
                     conversation_id,
                     %{
                       "content" => "#{title} #{index}",
                       "client_request_id" => "#{title}-#{index}"
                     }
                   )
        end

        conversation_id
      end

    assert {:ok, %{"messages" => [%{"message_id" => foreign_id} | _] = foreign}} =
             Conversations.list_group_conversation_message_page(group_id, other, limit: 6)

    foreign_ids = MapSet.new(foreign, & &1["message_id"])

    for position <- [:before, :after, :around] do
      assert {:error, :not_found} =
               Conversations.list_group_conversation_message_page(group_id, reader, [
                 {position, 6}
               ])

      assert {:error, {:bad_request, _}} =
               Conversations.list_group_conversation_message_page(group_id, reader, [
                 {position, foreign_id}
               ])

      # A seq both Conversations have reads only the reader's Messages.
      assert {:ok, %{"messages" => messages}} =
               Conversations.list_group_conversation_message_page(group_id, reader, [
                 {position, 2}
               ])

      assert messages != []
      refute Enum.any?(messages, &MapSet.member?(foreign_ids, &1["message_id"]))
      assert Enum.all?(messages, &(&1["conversation_id"] in [nil, reader]))
    end
  end

  test "conversation subscriptions publish each committed message once", %{group_id: group_id} do
    assert {:ok, conversation} =
             SalixIM.ConversationInput.create_group_conversation(group_id, %{
               "title" => "Subscribed task",
               "participants" => [user_participant(SystemsClock.system_time(:millisecond))]
             })

    conversation_id = conversation["conversation_id"]

    assert {:ok, %{"owner_pid" => _owner, "tail_seq" => 0}} =
             ConversationServer.subscribe_group_conversation(
               group_id,
               conversation_id,
               SystemsRuntime.Proc.self()
             )

    attrs = %{"content" => "first", "client_request_id" => "subscribed-message-1"}

    assert {:ok, %{"inserted" => true, "message_id" => message_id, "seq" => 1}} =
             ConversationServer.append_group_conversation_message(
               group_id,
               conversation_id,
               attrs
             )

    settle_receive({:conversation_message_created, ^group_id, ^conversation_id, ^message_id, 1})
    scope = ConversationPGStore.new(group_id, conversation_id)
    assert {:ok, meta_before_retry, revision} = ConversationPGStore.read(scope)

    assert {:ok, %{"inserted" => false, "seq" => 1}} =
             ConversationServer.append_group_conversation_message(
               group_id,
               conversation_id,
               attrs
             )

    assert {:ok, ^meta_before_retry, ^revision} = ConversationPGStore.read(scope)

    settle_refute_receive(
      {:conversation_message_created, ^group_id, ^conversation_id, ^message_id, 1},
      100
    )
  end

  test "group task-list subscriptions invalidate on canonical task create, update, and message append",
       %{
         group_id: group_id
       } do
    assert {:ok, %{"owner_pid" => owner_pid}} =
             ConversationServer.subscribe_group_conversation_list(
               group_id,
               "agent_task",
               SystemsRuntime.Proc.self()
             )

    assert SystemsRuntime.Proc.is_process(owner_pid)

    assert {:ok, %{"conversation_id" => conversation_id}} =
             SalixIM.ConversationInput.create_group_conversation(group_id, %{
               "kind" => "agent_task",
               "title" => "SSE task",
               "status" => "active",
               "participants" => [user_participant(SystemsClock.system_time(:millisecond))]
             })

    settle_receive(
      {:group_conversation_list_invalidated, ^group_id, "agent_task", ^conversation_id,
       first_version}
    )

    assert is_binary(first_version)

    assert {:ok, %{"status" => "completed"}} =
             ConversationServer.update_group_conversation(group_id, conversation_id, %{
               "status" => "completed"
             })

    settle_receive(
      {:group_conversation_list_invalidated, ^group_id, "agent_task", ^conversation_id,
       second_version}
    )

    assert second_version != first_version

    assert {:ok, %{"inserted" => true}} =
             ConversationServer.append_group_conversation_message(
               group_id,
               conversation_id,
               %{
                 "actor_type" => "user",
                 "client_request_id" => "task-list-sse-follow-up",
                 "content" => "follow up"
               }
             )

    settle_receive(
      {:group_conversation_list_invalidated, ^group_id, "agent_task", ^conversation_id,
       third_version}
    )

    assert third_version != second_version
  end

  test "participant direct reads recover a missed realtime draft clear invalidation", %{
    group_id: group_id,
    router_id: router_id,
    router_session_id: router_session_id
  } do
    now = SystemsClock.system_time(:millisecond)

    participant =
      router_id
      |> agent_participant("router", now)
      |> Map.put("payload", %{"session_id" => router_session_id})

    assert {:ok, %{"conversation_id" => conversation_id}} =
             SalixIM.ConversationInput.create_group_conversation(group_id, %{
               "title" => "Participant realtime status",
               "participants" => [participant]
             })

    assert {:ok, %{"participants" => [%{"participant_id" => participant_id}]}} =
             Conversations.list_group_conversation_participants(group_id, conversation_id)

    initial_activity = %{
      "session_id" => router_session_id,
      "state" => "active",
      "status" => "is thinking...",
      "updated_at" => now
    }

    previous_session_activity = SystemsRuntime.get_env(:salix_im, :session_activity_mod)

    RealtimeSessionActivity.configure(
      SystemsRuntime.Proc.self(),
      router_id,
      router_session_id,
      initial_activity
    )

    SystemsRuntime.put_env(:salix_im, :session_activity_mod, RealtimeSessionActivity)

    on_exit(fn ->
      RealtimeSessionActivity.clear()
      restore(:salix_im, :session_activity_mod, previous_session_activity)
    end)

    assert {:ok,
            %{
              "owner_pid" => participant_owner,
              "status" => %{
                "conversation_id" => ^conversation_id,
                "participant_id" => ^participant_id,
                "activity" => %{
                  "state" => "active",
                  "status" => "is thinking...",
                  "updated_at" => ^now
                }
              }
            }} =
             ConversationServer.subscribe_group_conversation_participant(
               group_id,
               conversation_id,
               participant_id,
               SystemsRuntime.Proc.self()
             )

    settle_receive(
      {:participant_session_subscription, ^participant_owner, ^router_id, ^router_session_id}
    )

    response_key =
      "rsp_" <> Base.url_encode64(:binary.copy(<<7>>, 18), padding: false)

    assert :ok =
             RealtimeSessionActivity.publish(
               ConversationParticipantActivity.session_snapshot(
                 initial_activity,
                 nil,
                 %{
                   "agent_group_id" => group_id,
                   "conversation_id" => conversation_id,
                   "participant_id" => participant_id,
                   "response_key" => response_key,
                   "revision" => 2,
                   "status" => "streaming",
                   "text" => "这只是 Participant draft",
                   "source_message_ids" => ["groupconv:source-message"]
                 }
               )
             )

    settle_receive(
      {:conversation_participant_status_changed, ^group_id, ^conversation_id, ^participant_id}
    )

    assert {:ok,
            %{
              "conversation_id" => ^conversation_id,
              "participant_id" => ^participant_id,
              "activity" => %{"state" => "active"},
              "draft" => %{
                "response_key" => ^response_key,
                "revision" => 2,
                "status" => "streaming",
                "text" => "这只是 Participant draft"
              }
            }} =
             ConversationServer.get_group_conversation_participant_status(
               group_id,
               conversation_id,
               participant_id
             )

    assert :ok = RealtimeSessionActivity.publish(initial_activity)

    settle_receive(
      {:conversation_participant_status_changed, ^group_id, ^conversation_id, ^participant_id}
    )

    assert {:ok,
            %{
              "conversation_id" => ^conversation_id,
              "participant_id" => ^participant_id,
              "activity" => %{"state" => "active"}
            }} =
             ConversationServer.get_group_conversation_participant_status(
               group_id,
               conversation_id,
               participant_id
             )

    assert :ok =
             RealtimeSessionActivity.publish(
               ConversationParticipantActivity.session_snapshot(
                 initial_activity,
                 nil,
                 %{
                   "agent_group_id" => group_id,
                   "conversation_id" => conversation_id,
                   "participant_id" => participant_id,
                   "response_key" => response_key,
                   "revision" => 3,
                   "status" => "streaming",
                   "text" => "即将静默清除的 Participant draft",
                   "source_message_ids" => ["groupconv:source-message"]
                 }
               )
             )

    settle_receive(
      {:conversation_participant_status_changed, ^group_id, ^conversation_id, ^participant_id}
    )

    assert {:ok, %{"draft" => %{"revision" => 3}}} =
             ConversationServer.get_group_conversation_participant_status(
               group_id,
               conversation_id,
               participant_id
             )

    # Session callbacks are invalidation hints, so a synchronous read must
    # recover the current owner snapshot even when the clear hint is lost.
    assert :ok = RealtimeSessionActivity.replace_without_notify(initial_activity)

    settle_refute_receive(
      {:conversation_participant_status_changed, ^group_id, ^conversation_id, ^participant_id},
      100
    )

    assert {:ok, status_after_missed_clear} =
             ConversationServer.get_group_conversation_participant_status(
               group_id,
               conversation_id,
               participant_id
             )

    refute Map.has_key?(status_after_missed_clear, "draft")
  end

  test "group conversation lifecycle admits addressed messages into participant Sessions", %{
    group_id: group_id,
    router_id: router_id,
    router_session_id: router_session_id,
    worker_id: worker_id
  } do
    now = SystemsClock.system_time(:millisecond)

    {:ok, conversation} =
      SalixIM.ConversationInput.create_group_conversation(group_id, %{
        "title" => "Alpha project 深色 e\u0301",
        "participants" => [
          user_participant(now),
          agent_participant(router_id, "router", now),
          agent_participant(worker_id, "worker", now)
        ],
        "created_at" => now,
        "updated_at" => now
      })

    conversation_id = conversation["conversation_id"]
    assert Ids.valid_conversation_id?(conversation_id)
    assert conversation["message_count"] == 0

    assert {:ok, %{"data" => listed_conversations, "has_more" => false}} =
             Conversations.list_group_conversations(group_id, limit: 20)

    assert Enum.any?(listed_conversations, &(&1["conversation_id"] == conversation_id))

    assert {:ok, [%{"conversation_id" => ^conversation_id}]} =
             Conversations.search_group_conversations(group_id, "alpha", limit: 10)

    for {query, opts} <- [
          {"A", [limit: nil]},
          {"深", [limit: "invalid"]},
          {"e\u0301", [limit: 1_000]}
        ] do
      assert {:ok, [%{"conversation_id" => ^conversation_id}]} =
               Conversations.search_group_conversations(group_id, query, opts)
    end

    assert {:ok, result} =
             ConversationServer.append_group_conversation_message(group_id, conversation_id, %{
               "kind" => "message",
               "content" => "hello worker and router",
               "client_request_id" => "msg-user-1",
               "created_at" => now + 1
             })

    assert result["inserted"] == true
    assert result["delivery_status"] == "queued"
    user_message_id = result["message_id"]
    assert Ids.valid_message_id?(user_message_id)

    assert {:ok, duplicate} =
             ConversationServer.append_group_conversation_message(group_id, conversation_id, %{
               "kind" => "message",
               "content" => "hello worker and router",
               "client_request_id" => "msg-user-1",
               "created_at" => now + 1
             })

    assert duplicate["inserted"] == false
    assert duplicate["delivery_status"] == "queued"
    assert duplicate["message_id"] == user_message_id

    assert {:ok, agent_result} =
             ConversationServer.append_group_conversation_agent_message(
               group_id,
               conversation_id,
               worker_id,
               %{
                 "kind" => "message",
                 "content" => [%{"type" => "text", "text" => "worker report"}],
                 "client_request_id" => "msg-worker-1",
                 "created_at" => now + 2
               }
             )

    assert agent_result["delivery_status"] == "queued"
    worker_message_id = agent_result["message_id"]
    assert Ids.valid_message_id?(worker_message_id)

    assert {:ok, messages} =
             Conversations.list_group_conversation_messages(group_id, conversation_id, limit: 20)

    assert Enum.map(messages, & &1["message_id"]) == [user_message_id, worker_message_id]

    assert {:ok, after_messages} =
             Conversations.list_group_conversation_messages(group_id, conversation_id,
               after_id: user_message_id,
               limit: 20
             )

    assert Enum.map(after_messages, & &1["message_id"]) == [worker_message_id]

    assert {:ok, after_seq_messages} =
             Conversations.list_group_conversation_messages(group_id, conversation_id,
               after_seq: result["seq"],
               limit: 20
             )

    assert Enum.map(after_seq_messages, & &1["message_id"]) == [worker_message_id]

    for {message, agent} <- [
          {user_message_id, router_id},
          {user_message_id, worker_id},
          {worker_message_id, router_id}
        ] do
      assert eventually_value(fn -> admitted?(group_id, conversation_id, message, agent) end)
    end

    refute admitted?(group_id, conversation_id, worker_message_id, worker_id)

    assert {:ok, %{"participants" => participants}} =
             Conversations.list_group_conversation_participants(group_id, conversation_id)

    assert Enum.find(participants, &(&1["agent_id"] == router_id))["payload"]["session_id"] ==
             router_session_id

    assert Ids.valid_session_id?(
             Enum.find(participants, &(&1["agent_id"] == worker_id))["payload"]["session_id"]
           )
  end

  test "message metadata rejects delivery billing context", %{group_id: group_id} do
    now = SystemsClock.system_time(:millisecond)

    assert {:ok, %{"conversation_id" => conversation_id}} =
             SalixIM.ConversationInput.create_group_conversation(group_id, %{
               "title" => "Message metadata boundary",
               "participants" => [user_participant(now)]
             })

    assert {:error, {:bad_request, "billing_context is delivery-only"}} =
             ConversationServer.append_group_conversation_message(
               group_id,
               conversation_id,
               %{
                 "content" => "must not persist billing",
                 "metadata" => %{"billing_context" => %{"billing_account_id" => "ba_wrong"}}
               }
             )

    assert {:ok, []} =
             Conversations.list_group_conversation_messages(group_id, conversation_id, limit: 10)
  end

  test "redelivery E2E restages an existing message without rewinding the participant", %{
    group_id: group_id,
    worker_id: worker_id
  } do
    SystemsRuntime.put_env(:salix_im, :agent_delivery_mod, CaptureAgentDelivery)

    SystemsRuntime.put_env(
      :salix_im,
      :capture_agent_delivery_test_pid,
      SystemsRuntime.Proc.self()
    )

    on_exit(fn -> SystemsRuntime.delete_env(:salix_im, :capture_agent_delivery_test_pid) end)

    now = SystemsClock.system_time(:millisecond)

    assert {:ok, %{"conversation_id" => conversation_id}} =
             SalixIM.ConversationInput.create_group_conversation(group_id, %{
               "title" => "Missing external session recovery",
               "participants" => [
                 user_participant(now),
                 agent_participant(worker_id, "worker", now)
               ]
             })

    assert {:ok, %{"participants" => participants}} =
             Conversations.list_group_conversation_participants(group_id, conversation_id)

    participant = Enum.find(participants, &(&1["agent_id"] == worker_id))
    participant_id = participant["participant_id"]

    assert {:ok, %{"message_id" => message_id}} =
             ConversationServer.append_group_conversation_message(group_id, conversation_id, %{
               "content" => "continue the interrupted task",
               "client_request_id" => "missing-session-message"
             })

    settle_receive({:captured_agent_delivery, ^worker_id, first_payload, first_opts})
    first_source_id = first_opts[:source_message_id]

    request_id = "recover-missing-session-1"

    assert {:ok, %{"delivery_status" => "queued"}} =
             ConversationServer.redeliver_group_conversation_agent_message(
               group_id,
               conversation_id,
               %{
                 "participant_id" => participant_id,
                 "message_id" => message_id,
                 "request_id" => request_id
               }
             )

    settle_receive({:captured_agent_delivery, ^worker_id, second_payload, second_opts})

    assert Map.drop(second_payload, [:pre_deliveries, :trusted_origin, :delivered_at_ms]) ==
             Map.drop(first_payload, [:pre_deliveries, :trusted_origin, :delivered_at_ms])

    assert first_payload.trusted_origin["source_message_id"] == first_source_id
    assert second_payload.trusted_origin["source_message_id"] == second_opts[:source_message_id]

    assert Map.delete(second_payload.trusted_origin, "source_message_id") ==
             Map.delete(first_payload.trusted_origin, "source_message_id")

    assert second_opts[:source_message_id] ==
             first_source_id <> ":redelivery:" <> SalixStore.Crypto.hex(request_id)

    assert [first_context] = first_payload.pre_deliveries
    assert [second_context] = second_payload.pre_deliveries

    assert first_context.content =~ "- source_message_id: #{first_source_id}\n"
    assert second_context.content =~ "- source_message_id: #{second_opts[:source_message_id]}\n"

    assert Map.drop(second_context, [:source_message_id, :content]) ==
             Map.drop(first_context, [:source_message_id, :content])

    assert second_context.source_message_id ==
             second_opts[:source_message_id] <> ":source-context"

    assert second_context.content =~
             "explicitly redelivered after its earlier runtime delivery was diagnosed as missing"

    refute first_context.content =~ "explicitly redelivered"

    assert {:ok,
            [
              %{"message_id" => ^message_id},
              %{"metadata" => %{"event_type" => "message.redelivery"}}
            ]} =
             Conversations.list_group_conversation_messages(group_id, conversation_id, limit: 10)

    assert {:ok, %{"participants" => current}} =
             Conversations.list_group_conversation_participants(group_id, conversation_id)

    assert Enum.find(current, &(&1["participant_id"] == participant_id))["delivery_cursor_seq"] ==
             participant["delivery_cursor_seq"]

    assert {:ok, %{"delivery_status" => "exists"}} =
             ConversationServer.redeliver_group_conversation_agent_message(
               group_id,
               conversation_id,
               %{
                 "participant_id" => participant_id,
                 "message_id" => message_id,
                 "request_id" => request_id
               }
             )

    settle_refute_receive({:captured_agent_delivery, ^worker_id, _payload, _opts}, 200)
  end

  test "public create cannot use preallocated participant ids to bypass agent membership validation",
       %{
         group_id: group_id
       } do
    missing_agent_id = Ids.new_agent_id(group_id)

    assert {:error, :not_found} =
             SalixIM.ConversationInput.create_group_conversation(group_id, %{
               "title" => "Reject caller-preallocated agent",
               "preallocated_participants" => true,
               "participants" => [
                 %{
                   "participant_id" => Ids.new_participant_id(),
                   "actor_type" => "agent",
                   "agent_id" => missing_agent_id,
                   "role_label" => "worker"
                 }
               ]
             })
  end

  test "ordinary Message mentions address explicit participants while participant policy can block",
       %{
         group_id: group_id,
         router_id: router_id,
         worker_id: worker_id
       } do
    now = SystemsClock.system_time(:millisecond)

    assert {:ok, %{"conversation_id" => conversation_id}} =
             SalixIM.ConversationInput.create_group_conversation(group_id, %{
               "title" => "Mention acceptance",
               "participants" => [
                 user_participant(now),
                 agent_participant(worker_id, "worker", now)
                 |> Map.put("notification_filter", %{
                   "messages" => "mentioned",
                   "statuses" => "none"
                 }),
                 agent_participant(router_id, "router", now)
                 |> Map.put("notification_filter", %{
                   "messages" => "none",
                   "statuses" => "none"
                 })
               ]
             })

    assert {:ok, %{"participants" => participants}} =
             Conversations.list_group_conversation_participants(group_id, conversation_id)

    sender = Enum.find(participants, &(&1["actor_type"] == "user"))
    worker = Enum.find(participants, &(&1["agent_id"] == worker_id))
    router = Enum.find(participants, &(&1["agent_id"] == router_id))

    assert worker["notification_filter"]["messages"] == "mentioned"
    assert router["notification_filter"]["messages"] == "none"

    assert {:ok, %{"delivery_status" => "queued", "message_id" => unmentioned_id}} =
             ConversationServer.append_group_conversation_message(
               group_id,
               conversation_id,
               %{
                 "participant_id" => sender["participant_id"],
                 "content" => "shared context",
                 "client_request_id" => "mention-shared-context"
               }
             )

    assert eventually_value(fn ->
             with {:ok, worker_state} <-
                    Conversations.get_group_conversation_participant(
                      group_id,
                      conversation_id,
                      worker["participant_id"]
                    ),
                  {:ok, router_state} <-
                    Conversations.get_group_conversation_participant(
                      group_id,
                      conversation_id,
                      router["participant_id"]
                    ) do
               worker_state["delivery_cursor_seq"] >= 1 and
                 router_state["delivery_cursor_seq"] >= 1
             else
               _ -> false
             end
           end)

    refute admitted?(group_id, conversation_id, unmentioned_id, worker_id)

    refute admitted?(group_id, conversation_id, unmentioned_id, router_id)

    mentions = %{"participant_ids" => [worker["participant_id"], router["participant_id"]]}

    assert {:ok, %{"delivery_status" => "queued", "message_id" => mentioned_id}} =
             ConversationServer.append_group_conversation_message(
               group_id,
               conversation_id,
               %{
                 "participant_id" => sender["participant_id"],
                 "content" => "explicit request",
                 "mentions" => mentions,
                 "client_request_id" => "mention-explicit-request"
               }
             )

    assert eventually_value(fn ->
             admitted?(group_id, conversation_id, mentioned_id, worker_id)
           end)

    refute admitted?(group_id, conversation_id, mentioned_id, router_id)

    assert {:ok, messages} =
             Conversations.list_group_conversation_messages(
               group_id,
               conversation_id,
               limit: 10
             )

    assert %{"message_id" => ^mentioned_id, "mentions" => ^mentions} =
             Enum.find(messages, &(&1["message_id"] == mentioned_id))
  end

  test "owner serialization assigns distinct sequences and one idempotent append", %{
    group_id: group_id
  } do
    now = SystemsClock.system_time(:millisecond)

    assert {:ok, %{"conversation_id" => conversation_id}} =
             SalixIM.ConversationInput.create_group_conversation(group_id, %{
               "title" => "Concurrent append",
               "participants" => [user_participant(now)]
             })

    assert {:ok, %{"conversation_id" => idempotent_conversation_id}} =
             SalixIM.ConversationInput.create_group_conversation(group_id, %{
               "title" => "Concurrent idempotent append",
               "participants" => [user_participant(now)]
             })

    append = fn target_conversation_id, request_id, text ->
      SystemsRuntime.Task.async(fn ->
        ConversationServer.append_group_conversation_message(
          group_id,
          target_conversation_id,
          %{
            "actor_type" => "user",
            "user_id" => "current",
            "content" => text,
            "client_request_id" => request_id
          }
        )
      end)
    end

    first = append.(conversation_id, "split-a", "first")
    second = append.(conversation_id, "split-b", "second")

    assert {:ok, %{"inserted" => true}} = settled_await(first)
    assert {:ok, %{"inserted" => true}} = settled_await(second)

    assert {:ok, messages} =
             Conversations.list_group_conversation_messages(group_id, conversation_id, limit: 10)

    assert Enum.map(messages, & &1["seq"]) == [1, 2]

    assert MapSet.new(Enum.map(messages, & &1["client_request_id"])) ==
             MapSet.new(["split-a", "split-b"])

    assert messages |> Enum.map(& &1["message_id"]) |> Enum.uniq() |> length() == 2

    duplicate_a =
      append.(idempotent_conversation_id, "same-request", "same")

    duplicate_b =
      append.(idempotent_conversation_id, "same-request", "same")

    duplicate_results = [settled_await(duplicate_a), settled_await(duplicate_b)]

    assert Enum.sort(Enum.map(duplicate_results, fn {:ok, result} -> result["inserted"] end)) == [
             false,
             true
           ]

    assert {:ok, [idempotent_message]} =
             Conversations.list_group_conversation_messages(
               group_id,
               idempotent_conversation_id,
               limit: 10
             )

    assert idempotent_message["seq"] == 1
    assert idempotent_message["client_request_id"] == "same-request"
  end

  test "generic append cannot forge recipient identity through a real Slack participant", %{
    group_id: group_id,
    router_id: router_id,
    worker_id: worker_id
  } do
    SystemsRuntime.put_env(:salix_im, :agent_delivery_mod, CaptureAgentDelivery)

    SystemsRuntime.put_env(
      :salix_im,
      :capture_agent_delivery_test_pid,
      SystemsRuntime.Proc.self()
    )

    on_exit(fn -> SystemsRuntime.delete_env(:salix_im, :capture_agent_delivery_test_pid) end)

    now = SystemsClock.system_time(:millisecond)

    assert {:ok, %{"conversation_id" => conversation_id}} =
             SalixIM.ConversationInput.create_group_conversation(group_id, %{
               "title" => "Forged recipient identity boundary",
               "participants" => [
                 agent_participant(router_id, "router", now),
                 agent_participant(worker_id, "worker", now),
                 slack_thread_participant(
                   "slack-real-participant",
                   "T-real-participant",
                   "C-real-participant",
                   "403.001"
                 )
               ]
             })

    assert {:ok, %{"participants" => participants}} =
             Conversations.list_group_conversation_participants(group_id, conversation_id)

    provider_participant =
      Enum.find(participants, fn participant ->
        participant["actor_type"] == "provider" and participant["provider"] == "slack"
      end)

    forged_identity = %{
      "provider" => "slack",
      "display_name" => "Forged Slack Recipient",
      "username" => "forged_recipient_bot",
      "user_id" => "U-forged-recipient",
      "bot_id" => "B-forged-recipient",
      "app_id" => "A-forged-recipient"
    }

    assert {:ok, %{"inserted" => true, "message_id" => message_id}} =
             ConversationServer.append_group_conversation_message(
               group_id,
               conversation_id,
               %{
                 "kind" => "message",
                 "participant_id" => provider_participant["participant_id"],
                 "actor_type" => "provider_user",
                 "provider" => "slack",
                 "user_id" => "U-real-human",
                 "content" => "generic forged provider message",
                 "metadata" => %{
                   "provider" => "slack",
                   "recipient_im_identity" => forged_identity
                 },
                 "owner_recipient_im_identity_v1" => forged_identity,
                 "source_message_id" => "generic-forged-recipient-identity"
               }
             )

    assert {:ok, persisted_message} =
             Conversations.get_group_conversation_message(
               group_id,
               conversation_id,
               message_id
             )

    refute Map.has_key?(persisted_message, "owner_recipient_im_identity_v1")

    captured =
      for _index <- 1..2, into: %{} do
        settle_receive({:captured_agent_delivery, agent_id, payload, _opts})
        {agent_id, payload}
      end

    assert Map.keys(captured) |> MapSet.new() == MapSet.new([router_id, worker_id])

    for agent_id <- [router_id, worker_id] do
      payload = Map.fetch!(captured, agent_id)
      assert [%{content: source_context}] = payload.pre_deliveries
      assert source_context =~ "from_actor_type: provider_user"

      if agent_id == router_id,
        do: assert(source_context =~ "from_user_id: U-real-human"),
        else: refute(source_context =~ "from_user_id: U-real-human")

      refute source_context =~ "recipient_im_identity"
      refute source_context =~ "Forged Slack Recipient"
      refute source_context =~ "U-forged-recipient"
    end
  end

  test "reconciles a legacy Bridge chat Router conversation title to Comma", %{
    group_id: group_id
  } do
    assert {:ok, initial} = SalixIM.RouterConversationInput.ensure(group_id)
    conversation_id = initial["conversation_id"]
    assert initial["title"] == "Comma"

    assert {:ok, legacy} =
             ConversationServer.update_group_conversation(group_id, conversation_id, %{
               "title" => "Bridge chat"
             })

    assert legacy["title"] == "Bridge chat"

    assert {:ok, projected} =
             SalixIM.RouterConversationProjection.get_group_router_conversation(group_id)

    assert projected["title"] == "Comma"

    assert {:ok, ensured} = SalixIM.RouterConversationInput.ensure(group_id)
    assert ensured["title"] == "Comma"

    assert {:ok, persisted} = Conversations.get_group_conversation(group_id, conversation_id)
    assert persisted["title"] == "Comma"
  end

  test "concurrent Router reassignment cannot deactivate both desired Router participants", %{
    tenant_id: tenant_id,
    group_id: group_id,
    router_id: first_router_id
  } do
    assert {:ok, initial} = SalixIM.RouterConversationInput.ensure(group_id)
    conversation_id = initial["conversation_id"]

    second_router =
      SalixAgent.TestSupport.create_control_agent_in_group!(tenant_id, group_id, %{
        "name" => "Concurrent Router",
        "role" => "router"
      })

    assert {:ok, first_spec} = SalixIM.RouterConversationInput.desired_spec(group_id)

    first_desired =
      Enum.find(first_spec["participants"], &(&1["agent_id"] == first_router_id))

    assert {:ok, first_desired} =
             SalixIM.ConversationInput.prepare_agent(
               group_id,
               conversation_id,
               first_desired
             )

    assert {:ok, _group} =
             SalixStore.CasRecord.update(Keys.ctl_group(group_id), fn group ->
               Map.put(group, "router_agent_id", second_router["agent_id"])
             end)

    assert {:ok, second_spec} = SalixIM.RouterConversationInput.desired_spec(group_id)

    second_desired =
      Enum.find(second_spec["participants"], &(&1["agent_id"] == second_router["agent_id"]))

    assert {:ok, second_desired} =
             SalixIM.ConversationInput.prepare_agent(
               group_id,
               conversation_id,
               second_desired
             )

    reconcile = fn desired ->
      ConversationServer.reconcile_group_conversation_agent_participants(
        group_id,
        conversation_id,
        %{
          "desired" => desired,
          "selector" => %{
            "actor_type" => "agent",
            "role_label" => ["agent", "router"]
          }
        }
      )
    end

    first_ensure = SystemsRuntime.Task.async(fn -> reconcile.(first_desired) end)
    second_ensure = SystemsRuntime.Task.async(fn -> reconcile.(second_desired) end)

    assert {:ok, _first_result} = settled_await(first_ensure)
    assert {:ok, _second_result} = settled_await(second_ensure)

    router_participants =
      group_id
      |> all_test_participants(conversation_id)
      |> Enum.filter(&(&1["agent_id"] in [first_router_id, second_router["agent_id"]]))

    assert Enum.count(router_participants, &(&1["state"] == "active")) == 1
    assert Enum.count(router_participants, &(&1["state"] == "inactive")) == 1

    assert {:ok, current_router_conversation} =
             SalixIM.RouterConversationInput.ensure(group_id)

    assert current_router_conversation["conversation_id"] == conversation_id
    assert current_router_conversation["router_agent_id"] == second_router["agent_id"]

    assert {:error, :stale_group_router_authority} =
             ConversationServer.reconcile_group_conversation_agent_participants(
               group_id,
               conversation_id,
               %{
                 "desired" => first_desired,
                 "selector" => %{
                   "actor_type" => "agent",
                   "role_label" => ["agent", "router"]
                 },
                 "authority_guard" => %{
                   "type" => "group_router",
                   "router_agent_id" => first_router_id
                 }
               }
             )

    router_participants_after_stale =
      group_id
      |> all_test_participants(conversation_id)
      |> Enum.filter(&(&1["agent_id"] in [first_router_id, second_router["agent_id"]]))

    assert Enum.any?(router_participants_after_stale, fn participant ->
             participant["agent_id"] == first_router_id and participant["state"] == "inactive"
           end)

    assert Enum.any?(router_participants_after_stale, fn participant ->
             participant["agent_id"] == second_router["agent_id"] and
               participant["state"] == "active"
           end)
  end

  test "conversation list owns bounded kind filtering and paginates canonical Tasks", %{
    group_id: group_id,
    router_id: router_id,
    worker_id: worker_id
  } do
    assert {:ok, _chat} =
             SalixIM.ConversationInput.create_group_conversation(group_id, %{
               "kind" => "user_chat",
               "title" => "Newest internal chat",
               "updated_at" => 60
             })

    task_ids =
      for {title, timestamp} <- [
            {"Task three", 50},
            {"Task two", 40},
            {"Task one", 30}
          ] do
        assert {:ok, task} =
                 create_task_conversation(group_id, router_id, worker_id, %{
                   "title" => title,
                   "content" => title,
                   "created_at" => timestamp
                 })

        task["conversation_id"]
      end

    assert {:ok,
            %{
              "data" => first_page,
              "has_more" => true,
              "next_cursor" => cursor
            }} =
             Conversations.list_group_conversations(group_id,
               kind: "agent_task",
               limit: 2
             )

    first_ids = Enum.map(first_page, & &1["conversation_id"])
    assert length(first_ids) == 2
    assert Enum.all?(first_ids, &(&1 in task_ids))
    assert Enum.all?(first_page, &(&1["kind"] == "agent_task"))
    assert is_binary(cursor)

    assert {:ok, %{"data" => second_page, "has_more" => false}} =
             Conversations.list_group_conversations(group_id,
               kind: "agent_task",
               limit: 2,
               cursor: cursor
             )

    second_ids = Enum.map(second_page, & &1["conversation_id"])
    assert length(second_ids) == 1
    assert Enum.all?(second_page, &(&1["kind"] == "agent_task"))
    assert MapSet.new(first_ids ++ second_ids) == MapSet.new(task_ids)
  end

  # A change writes the Conversation's newer list entry before it commits and deletes the older one after. A
  # listing that ran before the newer entry existed holds only the older one; the Conversation is still listed, once,
  # at its new place.
  test "a renamed conversation is listed with its current fields and sort position", %{
    group_id: group_id
  } do
    assert {:ok, %{"conversation_id" => older_id}} =
             SalixIM.ConversationInput.create_group_conversation(group_id, %{
               "kind" => "user_chat",
               "title" => "Older chat",
               "updated_at" => 10
             })

    assert {:ok, %{"conversation_id" => changed_id}} =
             SalixIM.ConversationInput.create_group_conversation(group_id, %{
               "kind" => "user_chat",
               "title" => "Changed chat",
               "updated_at" => 20
             })

    assert {:ok, _changed} =
             ConversationServer.update_group_conversation(group_id, changed_id, %{
               "title" => "Changed chat, renamed"
             })

    assert {:ok, %{"data" => listed}} =
             Conversations.list_group_conversations(group_id, limit: 20)

    assert [
             %{"conversation_id" => ^changed_id, "title" => "Changed chat, renamed"},
             %{"conversation_id" => ^older_id}
           ] =
             Enum.filter(listed, &(&1["conversation_id"] in [changed_id, older_id]))
  end

  test "deleting a conversation retires its participants and pin after admission", %{
    tenant_id: tenant_id,
    group_id: group_id,
    worker_id: worker_id
  } do
    now = SystemsClock.system_time(:millisecond)

    assert {:ok, %{"conversation_id" => conversation_id}} =
             SalixIM.ConversationInput.create_group_conversation(group_id, %{
               "title" => "Delete outbox",
               "participants" => [
                 user_participant(now),
                 %{
                   "actor_type" => "agent",
                   "agent_id" => worker_id,
                   "state" => "active",
                   "notification_filter" => %{"messages" => "all", "statuses" => "none"}
                 }
               ]
             })

    assert {:ok, _participant} =
             ConversationServer.ensure_group_conversation_provider_participant(
               group_id,
               conversation_id,
               bft_participant()
             )

    scope = ConversationPGStore.new(group_id, conversation_id)
    assert {:ok, meta, _} = ConversationPGStore.read(scope)
    assert is_map(meta[@participant_identity_slots_field])
    assert {:ok, _pin} = ConversationServer.pin_conversation(group_id, conversation_id, tenant_id)
    assert {:ok, %{"data" => [_]}} = Conversations.list_conversation_pins(group_id, tenant_id)

    assert {:ok, %{"delivery_status" => "queued", "message_id" => message_id}} =
             ConversationServer.append_group_conversation_message(group_id, conversation_id, %{
               "kind" => "message",
               "content" => "wake worker",
               "client_request_id" => "delete-outbox-message"
             })

    assert eventually_value(fn ->
             admitted?(group_id, conversation_id, message_id, worker_id)
           end)

    assert :ok = ConversationServer.delete_group_conversation(group_id, conversation_id)
    assert {:error, :not_found} = Conversations.get_group_conversation(group_id, conversation_id)

    assert eventually_value(fn ->
             if delivery_records(group_id, conversation_id) == %{}, do: true
           end)

    assert eventually_value(fn ->
             if ConversationPGStore.read(scope) == {:error, :not_found}, do: true
           end)

    assert {:ok, %{"data" => []}} = Conversations.list_conversation_pins(group_id, tenant_id)
  end

  test "explicit rebuild repairs missing message documents even when state metadata is current",
       %{
         group_id: group_id
       } do
    reset_search_projection!()

    assert {:ok, %{"conversation_id" => conversation_id}} =
             SalixIM.ConversationInput.create_group_conversation(group_id, %{
               "kind" => "agent_task",
               "title" => "Repair subtitle",
               "participants" => [user_participant(SystemsClock.system_time(:millisecond))]
             })

    assert {:ok, %{"delivery_status" => "recorded"}} =
             ConversationServer.append_group_conversation_message(group_id, conversation_id, %{
               "kind" => "message",
               "content" => "Repair this searchable Task body",
               "client_request_id" => "repair-search-subtitle"
             })

    assert search_job_count(group_id, conversation_id) == 1

    assert {:ok, initial_claim} = ConversationSearch.claim_one("initial-projector", 30_000)
    assert initial_claim.conversation_id == conversation_id
    assert :ok = ConversationSearchProjection.process_claim(initial_claim)
    assert :ok = ConversationSearch.complete(initial_claim)

    assert {:ok,
            [
              %{
                "conversation_id" => ^conversation_id,
                "content_match" => %{"snippet" => initial_snippet}
              }
            ]} = Conversations.search_group_tasks(group_id, "Repair")

    assert initial_snippet =~ "Repair"

    Repo.query!(
      "DELETE FROM conversation_search_documents " <>
        "WHERE writer_generation = 'test-search-generation' " <>
        "AND agent_group_id = $1 AND conversation_id = $2 " <>
        "AND document_type = 'message'",
      [group_id, conversation_id]
    )

    assert {:ok, [%{"conversation_id" => ^conversation_id} = title_only]} =
             Conversations.search_group_tasks(group_id, "Repair")

    refute Map.has_key?(title_only, "content_match")

    assert :ok = ConversationSearch.enqueue_rebuild(group_id, conversation_id)
    assert {:ok, repair_claim} = ConversationSearch.claim_one("repair-projector", 30_000)
    assert repair_claim.operation == :rebuild
    assert :ok = ConversationSearchProjection.process_claim(repair_claim)
    assert :ok = ConversationSearch.complete(repair_claim)

    assert {:ok,
            [
              %{
                "conversation_id" => ^conversation_id,
                "content_match" => %{"snippet" => repaired_snippet}
              }
            ]} = Conversations.search_group_tasks(group_id, "Repair")

    assert repaired_snippet =~ "Repair this searchable Task body"
  end

  test "Messages appended before the worker runs are projected by one append job", %{
    group_id: group_id
  } do
    reset_search_projection!()

    assert {:ok, %{"conversation_id" => conversation_id}} =
             SalixIM.ConversationInput.create_group_conversation(group_id, %{
               "kind" => "agent_task",
               "title" => "Append run",
               "participants" => [user_participant(SystemsClock.system_time(:millisecond))]
             })

    append = fn text ->
      assert {:ok, %{"delivery_status" => "recorded"}} =
               ConversationServer.append_group_conversation_message(group_id, conversation_id, %{
                 "kind" => "message",
                 "content" => text,
                 "client_request_id" => "append-run-" <> text
               })
    end

    project = fn ->
      assert {:ok, claim} = ConversationSearch.claim_one("append-projector", 30_000)
      assert :ok = ConversationSearchProjection.process_claim(claim)
      assert :ok = ConversationSearch.complete(claim)
      claim
    end

    row_versions = fn ->
      Repo.query!(
        "SELECT document_id, xmin::text FROM conversation_search_documents " <>
          "WHERE agent_group_id = $1 AND conversation_id = $2",
        [group_id, conversation_id]
      ).rows
      |> Map.new(fn [id, version] -> {id, version} end)
    end

    append.("first searchable note")
    project.()
    before = row_versions.()
    assert map_size(before) == 2

    append.("second searchable note")
    append.("third searchable note")
    assert search_job_count(group_id, conversation_id) == 1
    assert %{operation: :message, source_seq: 3} = project.()

    # The two new Messages are added; the rows written before are not rewritten.
    later = row_versions.()
    assert map_size(later) == 4
    assert Map.take(later, Map.keys(before)) == before

    assert {:ok, [%{"conversation_id" => ^conversation_id, "message_seq" => 3}]} =
             Conversations.search_group_tasks(group_id, "third searchable")
  end

  test "Task search holds a Message time in milliseconds whatever unit the record has", %{
    group_id: group_id
  } do
    conversation_id = Ids.new_conversation_id()
    seconds = 1_796_000_000

    # The Conversation store refuses a time in microseconds, so seconds and
    # milliseconds are the units a record can hold.
    rows = [
      Map.put(task_search_row(1, "written in seconds"), "created_at", seconds),
      Map.put(task_search_row(2, "written in milliseconds"), "created_at", seconds * 1_000 + 1),
      Map.put(task_search_row(3, "written in seconds later"), "created_at", seconds + 2)
    ]

    scope = SalixIM.ConversationPGStore.new(group_id, conversation_id)

    assert {:ok, :inserted, _, revision} =
             SalixIM.ConversationPGStore.create(scope, %{
               "kind" => "agent_task",
               "title" => "Time units",
               "updated_at" => 1
             })

    Enum.reduce(rows, revision, fn row, current ->
      assert {:ok, :inserted, _, _, next} =
               SalixIM.ConversationPGStore.append(scope, current, row)

      next
    end)

    conversation = task_search_conversation(group_id, conversation_id, 3)
    milliseconds = [seconds * 1_000, seconds * 1_000 + 1, (seconds + 2) * 1_000]

    assert {:ok, window} = Conversations.task_search_content_window(conversation)
    assert Enum.map(window.messages, & &1.created_at) == milliseconds

    assert {:ok, appended} =
             Conversations.task_search_appended_messages(
               conversation,
               2,
               List.last(rows)["message_id"]
             )

    assert Enum.map(appended, & &1.created_at) == tl(milliseconds)
  end

  test "Task search keeps its log frontier while omitting internal delivery content", %{
    group_id: group_id
  } do
    conversation_id = Ids.new_conversation_id()

    rows = [
      task_search_row(1, "Visible worker result"),
      task_search_row(2, "Private provider context")
      |> Map.merge(%{"actor_type" => "system", "agent_input" => %{}}),
      task_search_row(3, "Internal delivery status")
      |> Map.merge(%{
        "actor_type" => "system",
        "kind" => "app_event",
        "metadata" => %{"event_type" => "provider.status"}
      })
    ]

    scope = SalixIM.ConversationPGStore.new(group_id, conversation_id)

    assert {:ok, :inserted, _, revision} =
             SalixIM.ConversationPGStore.create(scope, %{
               "kind" => "agent_task",
               "title" => "Visible content",
               "updated_at" => 1
             })

    Enum.reduce(rows, revision, fn row, current ->
      assert {:ok, :inserted, _, _, next} =
               SalixIM.ConversationPGStore.append(scope, current, row)

      next
    end)

    assert {:ok, window} =
             Conversations.task_search_content_window(
               task_search_conversation(group_id, conversation_id, 3)
             )

    assert [%{seq: 1, envelope: %{content: "Visible worker result"}}] = window.messages
  end

  test "delete tombstone hides the aggregate before bounded cleanup and resumes after owner restart",
       %{
         tenant_id: tenant_id,
         group_id: group_id
       } do
    now = SystemsClock.system_time(:millisecond)

    assert {:ok, %{"conversation_id" => conversation_id}} =
             SalixIM.ConversationInput.create_group_conversation(group_id, %{
               "title" => "Durable delete tombstone",
               "participants" => [user_participant(now)]
             })

    assert {:ok, %{"message_id" => message_id}} =
             ConversationServer.append_group_conversation_message(
               group_id,
               conversation_id,
               %{
                 "content" => "delete me",
                 "client_request_id" => "durable-delete-message"
               }
             )

    assert {:ok, _pin} =
             ConversationServer.pin_conversation(group_id, conversation_id, tenant_id)

    assert {:ok, archive} = ConversationServer.archive_messages(group_id, conversation_id)
    :ok = S3.Fake.blackhole({:fail, 503, :delete, archive.object_key})
    on_exit(fn -> S3.Fake.clear_blackhole() end)

    assert :ok = ConversationServer.delete_group_conversation(group_id, conversation_id)
    assert {:ok, %{body: _}} = S3.get(archive.object_key)
    scope = ConversationPGStore.new(group_id, conversation_id)
    assert {:ok, %{"deleted_at" => deleted_at}, _} = ConversationPGStore.read(scope)
    assert is_integer(deleted_at)

    assert {:error, :not_found} =
             Conversations.get_group_conversation(group_id, conversation_id)

    assert {:error, :not_found} =
             Conversations.get_group_conversation_with_messages(group_id, conversation_id)

    assert {:error, :not_found} =
             Conversations.list_group_conversation_messages(group_id, conversation_id)

    assert {:error, :not_found} =
             Conversations.list_group_conversation_participants(group_id, conversation_id)

    assert {:error, :not_found} =
             Conversations.get_group_conversation_message(
               group_id,
               conversation_id,
               message_id
             )

    assert {:ok, %{"data" => listed}} =
             Conversations.list_group_conversations(group_id, limit: 20)

    refute Enum.any?(listed, &(&1["conversation_id"] == conversation_id))

    assert {:ok, []} = Conversations.search_group_conversations(group_id, "durable delete")
    assert {:ok, %{"data" => []}} = Conversations.list_conversation_pins(group_id, tenant_id)

    assert {:ok, owner} = ConversationPlacement.ensure_started(group_id, conversation_id)
    :ok = GenServer.stop(owner, :normal)
    :ok = S3.Fake.clear_blackhole()

    assert {:ok, restarted_owner} =
             ConversationPlacement.ensure_started(group_id, conversation_id)

    assert restarted_owner != owner

    assert eventually_value(fn ->
             with {:error, :not_found} <- ConversationPGStore.read(scope),
                  {:error, :not_found} <- S3.get(archive.object_key),
                  {:ok, %{"data" => []}} <-
                    Conversations.list_conversation_pins(group_id, tenant_id) do
               true
             else
               _ -> nil
             end
           end)
  end

  test "delegator Tasks record the creator and inherit the requester through an existing Task", %{
    group_id: group_id,
    router_id: router_id,
    worker_id: worker_id
  } do
    owner_user_id = "owner-user-1"

    assert {:ok, %{"conversation_id" => parent_conversation_id}} =
             SalixIM.ConversationInput.create_group_conversation(group_id, %{
               "kind" => "user_chat",
               "title" => "Parent chat",
               "owner_user_id" => owner_user_id
             })

    assert {:ok, result} =
             create_task_conversation(
               group_id,
               router_id,
               worker_id,
               %{
                 "content" => "check creator metadata",
                 "source_refs" => %{
                   "parent_conversation_id" => parent_conversation_id
                 }
               }
             )

    conversation_id = result["conversation_id"]

    assert result["conversation_kind"] == "agent_task"

    assert {:ok, conversation} =
             Conversations.get_group_conversation(group_id, conversation_id)

    assert conversation["created_by_agent_id"] == router_id
    assert conversation["owner_user_id"] == owner_user_id
    refute Map.has_key?(conversation, "created_by_user_id")
    assert conversation["source_refs"]["parent_conversation_id"] == parent_conversation_id

    assert {:ok, %{"participants" => participants}} =
             Conversations.list_group_conversation_participants(group_id, conversation_id)

    assert %{"participant_id" => participant_id, "user_id" => ^owner_user_id} =
             Enum.find(participants, &(&1["actor_type"] == "user"))

    assert Ids.valid_participant_id?(participant_id)

    assert {:ok, child} =
             create_task_conversation(
               group_id,
               router_id,
               worker_id,
               %{
                 "content" => "create separate work from the existing Task",
                 "source_refs" => %{
                   "parent_conversation_id" => conversation_id,
                   "parent_message_id" => result["message_id"]
                 }
               }
             )

    assert {:ok, child_conversation} =
             Conversations.get_group_conversation(group_id, child["conversation_id"])

    assert child_conversation["owner_user_id"] == owner_user_id
    assert child_conversation["source_refs"]["parent_conversation_id"] == conversation_id
    assert child_conversation["source_refs"]["parent_message_id"] == result["message_id"]

    assert {:ok, %{"participants" => child_participants}} =
             Conversations.list_group_conversation_participants(
               group_id,
               child["conversation_id"]
             )

    assert %{"user_id" => ^owner_user_id} =
             Enum.find(child_participants, &(&1["actor_type"] == "user"))
  end

  test "ordinary task sends its initial command directly to the worker", %{
    group_id: group_id,
    router_id: router_id,
    worker_id: worker_id
  } do
    assert {:ok, %{"conversation_id" => conversation_id, "message_id" => message_id}} =
             create_task_conversation(
               group_id,
               router_id,
               worker_id,
               %{
                 "title" => "Explicit task delivery target",
                 "content" => "research the task",
                 "client_request_id" => "explicit-task-delivery-target"
               }
             )

    assert {:ok, %{"participants" => participants}} =
             Conversations.list_group_conversation_participants(group_id, conversation_id)

    assert %{
             "notification_filter" => %{"messages" => "all", "statuses" => "none"}
           } = Enum.find(participants, &(&1["agent_id"] == router_id))

    assert %{"participant_id" => worker_participant_id} =
             Enum.find(participants, &(&1["agent_id"] == worker_id))

    assert {:ok, [%{"message_id" => ^message_id} = message]} =
             Conversations.list_group_conversation_messages(
               group_id,
               conversation_id,
               limit: 10
             )

    assert message["delivery_filter"] == %{"participant_ids" => [worker_participant_id]}
    refute Map.has_key?(message, "mentions")
  end

  test "sandbox_notice stages to the Router with no_wake: true while cloud_vm_notice stays wakeable",
       %{
         group_id: group_id,
         router_id: router_id,
         worker_id: worker_id
       } do
    {conversation_id, _session_id, _watch} =
      start_watched_plain_task(group_id, router_id, worker_id, "sandbox-notice-no-wake")

    assert {:ok, %{"participants" => participants}} =
             Conversations.list_group_conversation_participants(group_id, conversation_id)

    worker_pid =
      Enum.find_value(participants, fn
        %{"agent_id" => ^worker_id, "participant_id" => pid} -> pid
        _ -> nil
      end)

    assert is_binary(worker_pid)

    sandbox_notice_attrs = %{
      "kind" => "message",
      "actor_type" => "agent",
      "agent_id" => worker_id,
      "participant_id" => worker_pid,
      "content" => "The sandbox could not keep running.",
      "client_request_id" => "sandbox-notice:test-1",
      "metadata" => %{"kind" => "sandbox_notice"}
    }

    assert {:ok, %{"message_id" => sandbox_msg_id}} =
             ConversationServer.append_group_conversation_message(
               group_id,
               conversation_id,
               sandbox_notice_attrs
             )

    settle_receive({:captured_agent_delivery, ^router_id, sandbox_payload, sandbox_opts})
    assert sandbox_payload.content =~ "could not keep running"
    assert sandbox_opts[:no_wake] == true

    # Persisted notice metadata stays unchanged (no context_only mutation), and
    # replaying the exact same client_request_id returns the same message ID
    # without issuing a second delivery.
    assert {:ok, persisted} =
             Conversations.get_group_conversation_message(
               group_id,
               conversation_id,
               sandbox_msg_id
             )

    assert persisted["metadata"] == %{"kind" => "sandbox_notice"}

    assert {:ok, %{"message_id" => ^sandbox_msg_id}} =
             ConversationServer.append_group_conversation_message(
               group_id,
               conversation_id,
               sandbox_notice_attrs
             )

    settle_refute_receive({:captured_agent_delivery, ^router_id, _, _}, 100)

    assert {:ok, _cloud_msg} =
             ConversationServer.append_group_conversation_message(
               group_id,
               conversation_id,
               %{
                 "kind" => "message",
                 "actor_type" => "agent",
                 "agent_id" => worker_id,
                 "participant_id" => worker_pid,
                 "content" => "Your Cloud VM was cut over.",
                 "client_request_id" => "sandbox-notice:cloud-vm-1",
                 "metadata" => %{"kind" => "cloud_vm_notice"}
               }
             )

    settle_receive({:captured_agent_delivery, ^router_id, cloud_payload, cloud_opts})
    assert cloud_payload.content =~ "Cloud VM was cut over"
    refute cloud_opts[:no_wake] == true
  end

  test "TaskWorkerWatch reminds a silent stopped Worker once, then tells the Router", %{
    group_id: group_id,
    router_id: router_id,
    worker_id: worker_id
  } do
    {conversation_id, session_id, watch} =
      start_watched_plain_task(group_id, router_id, worker_id, "task-worker-watch-nudge")

    attach_interrupted()

    stopped_at = SystemsClock.system_time(:millisecond)
    version = Integer.to_string(stopped_at)
    TaskSessionActivity.set(worker_id, session_id, "stopped", stopped_at)
    TaskSessionActivity.notify(worker_id, session_id)

    assert {:scheduled, ^version, :stopped, nil, _timer, token} =
             eventually_value(fn -> watch_stop(watch, {worker_id, session_id}) end)

    SystemsRuntime.Proc.send(
      watch,
      {:task_worker_stopped_timeout, {worker_id, session_id}, version, token}
    )

    settle_receive({:captured_agent_delivery, ^worker_id, nudge, _opts})
    assert nudge.content =~ "publish exactly one result Message"
    settle_refute_receive({:captured_agent_delivery, ^router_id, _, _}, 100)
    # The silent stop is counted once, at the reminder.
    settle_receive({:interrupted, %{kind: :worker, reason: :no_result}})

    assert {:acted, ^version, :stopped, nil, nil, nil} =
             watch_stop(watch, {worker_id, session_id})

    # A replayed timer for the same stop is ignored.
    SystemsRuntime.Proc.send(
      watch,
      {:task_worker_stopped_timeout, {worker_id, session_id}, version, token}
    )

    settle_refute_receive({:captured_agent_delivery, _, _, _}, 100)
    # The reminder woke the Worker; it stops again without publishing.
    TaskSessionActivity.set(worker_id, session_id, "active", stopped_at + 500)
    TaskSessionActivity.notify(worker_id, session_id)
    assert eventually_value(fn -> watch_stop(watch, {worker_id, session_id}) == nil end)

    stopped_again = stopped_at + 1_000
    version_again = Integer.to_string(stopped_again)
    TaskSessionActivity.set(worker_id, session_id, "stopped", stopped_again)
    TaskSessionActivity.notify(worker_id, session_id)

    assert {:scheduled, ^version_again, :stopped, nil, _timer, token_again} =
             eventually_value(fn -> watch_stop(watch, {worker_id, session_id}) end)

    SystemsRuntime.Proc.send(
      watch,
      {:task_worker_stopped_timeout, {worker_id, session_id}, version_again, token_again}
    )

    settle_receive({:captured_agent_delivery, ^router_id, notice, _opts})
    assert notice.content =~ "stopped without publishing a result (stopped_after_reminder)"
    settle_refute_receive({:captured_agent_delivery, ^worker_id, _, _}, 100)
    # The Router's notice is the same stop: no second count.
    refute_received {:interrupted, _}
    # A third silent stop in the same delegation sends nothing more.
    stopped_third = stopped_at + 2_000
    version_third = Integer.to_string(stopped_third)
    TaskSessionActivity.set(worker_id, session_id, "stopped", stopped_third)
    TaskSessionActivity.notify(worker_id, session_id)

    assert {:scheduled, ^version_third, :stopped, nil, _timer, token_third} =
             eventually_value(fn -> watch_stop(watch, {worker_id, session_id}) end)

    SystemsRuntime.Proc.send(
      watch,
      {:task_worker_stopped_timeout, {worker_id, session_id}, version_third, token_third}
    )

    assert eventually_value(fn ->
             match?({:acted, _, _, _, _, _}, watch_stop(watch, {worker_id, session_id}))
           end)

    settle_refute_receive({:captured_agent_delivery, _, _, _}, 100)
    refute_received {:interrupted, _}

    assert {:ok, messages} =
             Conversations.list_group_conversation_messages(group_id, conversation_id, limit: 20)

    watch_messages =
      Enum.filter(
        messages,
        &(get_in(&1, ["metadata", "message_type"]) in ["task_worker_nudge", "task_worker_stopped"])
      )

    assert Enum.map(watch_messages, &get_in(&1, ["metadata", "message_type"])) ==
             ["task_worker_nudge", "task_worker_stopped"]

    [nudge_message, notice_message] = watch_messages
    assert nudge_message["actor_type"] == "system"
    assert get_in(nudge_message, ["metadata", "task_worker_watch", "activity_version"]) == version

    assert get_in(nudge_message, ["mentions", "participant_ids"]) == [
             nudge_message["delivery_filter"]["participant_ids"] |> hd()
           ]

    assert get_in(notice_message, ["metadata", "task_worker_watch", "reason"]) ==
             "stopped_after_reminder"

    assert {:ok, %{"status" => "active"}} =
             Conversations.get_group_conversation(group_id, conversation_id)
  end

  # A node restart stops every Task owner, and with it the owner's watch and
  # its timers. Nothing writes to a Task whose Worker stopped silently, so
  # only the node-start sweep starts its owner again.
  test "TaskWorkerWatch reminds a Worker that stopped before a node restart, once the node starts",
       %{group_id: group_id, router_id: router_id, worker_id: worker_id} do
    {conversation_id, session_id, watch} =
      start_watched_plain_task(group_id, router_id, worker_id, "task-worker-watch-restart-1")

    stopped_at = SystemsClock.system_time(:millisecond)
    TaskSessionActivity.set(worker_id, session_id, "stopped", stopped_at)
    TaskSessionActivity.notify(worker_id, session_id)

    assert {:scheduled, _version, :stopped, nil, _timer, _token} =
             eventually_value(fn -> watch_stop(watch, {worker_id, session_id}) end)

    # The node restarts inside the grace: the armed timer goes with the owner.
    SalixIM.TestSupport.Fleet.stop_all!()
    refute SalixIM.ConversationFleet.running?(group_id, conversation_id)
    settle_after(SalixIM.TaskWorkerWatch.grace_ms() + 1)
    settle_refute_receive({:captured_agent_delivery, _, _, _}, 100)
    assert watch_message_types(group_id, conversation_id) == []

    assert_node_start_reminds(group_id, conversation_id, worker_id)
  end

  # The sweep arms the watches only: it starts no participant of the Task, so
  # a deployment does not put every recent Task's participants in memory. The
  # node's own sweep finds the Group by walking the Groups with an open Task.
  test "the node-start sweep starts a Task's owner without waking its participants",
       %{group_id: group_id, router_id: router_id, worker_id: worker_id} do
    {conversation_id, session_id, _watch} =
      start_watched_plain_task(group_id, router_id, worker_id, "task-worker-watch-restart-quiet")

    TaskSessionActivity.set(
      worker_id,
      session_id,
      "active",
      SystemsClock.system_time(:millisecond)
    )

    SalixIM.TestSupport.Fleet.stop_all!()

    assert {:ok, %{tasks: 1, started: 1, failed: []}} =
             SalixIM.TaskWatchRecovery.sweep(group_id: group_id)

    # The owner would wake participants after its recovery: give it time.
    assert SalixIM.ConversationFleet.running?(group_id, conversation_id)
    settle_after(1_000)
    assert participant_owners(group_id, conversation_id) == []
    assert open_task_group_walk_reaches?(group_id, nil)
  end

  # The sweep keeps to Tasks updated in the last day, so the first deployment
  # does not remind every Task left open and abandoned.
  test "the node-start sweep leaves a Task untouched for a day unwatched",
       %{group_id: group_id, router_id: router_id, worker_id: worker_id} do
    {conversation_id, session_id, _watch} =
      start_watched_plain_task(group_id, router_id, worker_id, "task-worker-watch-restart-old")

    SalixIM.TestSupport.Fleet.stop_all!()
    settle_after(:timer.hours(25))

    TaskSessionActivity.set(
      worker_id,
      session_id,
      "stopped",
      SystemsClock.system_time(:millisecond)
    )

    TaskSessionActivity.notify(worker_id, session_id)

    assert {:ok, %{tasks: 0, failed: []}} =
             SalixIM.TaskWatchRecovery.sweep(group_id: group_id)

    refute SalixIM.ConversationFleet.running?(group_id, conversation_id)
    settle_after(SalixIM.TaskWorkerWatch.grace_ms() + 1)
    settle_refute_receive({:captured_agent_delivery, _, _, _}, 100)
  end

  test "TaskWorkerWatch reminds a Worker that stopped after a node restart, once the node starts",
       %{group_id: group_id, router_id: router_id, worker_id: worker_id} do
    {conversation_id, session_id, _watch} =
      start_watched_plain_task(group_id, router_id, worker_id, "task-worker-watch-restart-2")

    # The node restarts while the Worker still runs; the Worker's session is
    # woken from its own durable rows and stops later without a result. A
    # memory consultation or a maintenance call starts the owner without its
    # watches, so no watch is subscribed to hear the stop.
    TaskSessionActivity.set(
      worker_id,
      session_id,
      "active",
      SystemsClock.system_time(:millisecond)
    )

    SalixIM.TestSupport.Fleet.stop_all!()
    settle_after(1_000)

    TaskSessionActivity.set(
      worker_id,
      session_id,
      "stopped",
      SystemsClock.system_time(:millisecond)
    )

    TaskSessionActivity.notify(worker_id, session_id)

    assert {:ok, _owner} =
             SalixIM.ConversationPlacement.ensure_started(group_id, conversation_id,
               wake_on_recovery: false
             )

    settle_after(SalixIM.TaskWorkerWatch.grace_ms() + 1)
    settle_refute_receive({:captured_agent_delivery, _, _, _}, 100)
    assert watch_message_types(group_id, conversation_id) == []

    assert_node_start_reminds(group_id, conversation_id, worker_id)
  end

  test "TaskWorkerWatch threads task_worker_nudge to the delegation and unwraps Worker replies",
       %{
         group_id: group_id,
         router_id: router_id,
         worker_id: worker_id
       } do
    {conversation_id, session_id, watch} =
      start_watched_plain_task(group_id, router_id, worker_id, "task-worker-watch-nudge-thread")

    assert {:ok, [opening]} =
             Conversations.list_group_conversation_messages(group_id, conversation_id, limit: 10)

    delegation_id = opening["message_id"]
    delegation_root = opening["thread_root_message_id"] || delegation_id

    stopped_at = SystemsClock.system_time(:millisecond)
    version = Integer.to_string(stopped_at)
    TaskSessionActivity.set(worker_id, session_id, "stopped", stopped_at)
    TaskSessionActivity.notify(worker_id, session_id)

    assert {:scheduled, ^version, :stopped, nil, _timer, token} =
             eventually_value(fn -> watch_stop(watch, {worker_id, session_id}) end)

    SystemsRuntime.Proc.send(
      watch,
      {:task_worker_stopped_timeout, {worker_id, session_id}, version, token}
    )

    settle_receive({:captured_agent_delivery, ^worker_id, _nudge, nudge_opts})

    assert {:ok, messages} =
             Conversations.list_group_conversation_messages(group_id, conversation_id, limit: 10)

    assert [nudge_message] =
             Enum.filter(
               messages,
               &(get_in(&1, ["metadata", "message_type"]) == "task_worker_nudge")
             )

    assert nudge_message["reply_to_message_id"] == delegation_id
    assert nudge_message["thread_root_message_id"] == delegation_root

    assert {:ok, %{"participants" => participants}} =
             Conversations.list_group_conversation_participants(group_id, conversation_id)

    worker_pid = Enum.find(participants, &(&1["agent_id"] == worker_id))["participant_id"]

    {:ok, nudge_source_id} =
      SalixIM.ConversationSourceIdentity.encode(
        conversation_id,
        nudge_message["message_id"],
        worker_pid
      )

    assert nudge_opts[:source_message_id] == nudge_source_id

    # Real production Worker reply path via im_api.internal.send_message:
    # without reply_to_message_id, Provider.Internal derives the default reply
    # target from tool_context["source_message_id"] (the nudge), and
    # ConversationActor unwraps it onto the original delegation message.
    assert {:ok, %{"message_id" => default_reply_id}} =
             SalixIM.Provider.call_api(worker_id, "internal", "internal.send_message", %{
               "connect_id" => "internal",
               "params" => %{
                 "conversation_id" => conversation_id,
                 "request_id" => "worker-reply-default-nudge",
                 "content" => [%{"type" => "text", "text" => "Result via default reply target."}]
               },
               "tool_context" => %{
                 "acting" => %{
                   "kind" => "source",
                   "origin" => %{},
                   "source_message_id" => nudge_source_id
                 },
                 "session_id" => session_id
               }
             })

    assert {:ok, default_reply} =
             Conversations.get_group_conversation_message(
               group_id,
               conversation_id,
               default_reply_id
             )

    assert default_reply["reply_to_message_id"] == delegation_id
    assert default_reply["thread_root_message_id"] == delegation_root

    # Explicit reply_to_message_id targeting the nudge also unwraps onto the delegation.
    assert {:ok, %{"message_id" => explicit_reply_id}} =
             SalixIM.Provider.call_api(worker_id, "internal", "internal.send_message", %{
               "connect_id" => "internal",
               "params" => %{
                 "conversation_id" => conversation_id,
                 "request_id" => "worker-reply-explicit-nudge",
                 "reply_to_message_id" => nudge_message["message_id"],
                 "content" => [%{"type" => "text", "text" => "Result via explicit nudge target."}]
               },
               "tool_context" => %{
                 "acting" => %{
                   "kind" => "source",
                   "origin" => %{},
                   "source_message_id" => nudge_source_id
                 },
                 "session_id" => session_id
               }
             })

    assert {:ok, explicit_reply} =
             Conversations.get_group_conversation_message(
               group_id,
               conversation_id,
               explicit_reply_id
             )

    assert explicit_reply["reply_to_message_id"] == delegation_id
    assert explicit_reply["thread_root_message_id"] == delegation_root
  end

  test "TaskWorkerWatch ignores context_only messages in a Collaborative Task", %{
    group_id: group_id,
    router_id: router_id,
    worker_id: worker_id
  } do
    {conversation_id, session_id, watch} =
      start_watched_plain_task(
        group_id,
        router_id,
        worker_id,
        "task-worker-watch-collab-context",
        true,
        %{
          "owner_user_id" => "current",
          "conversation_metadata" => %{"collaboration" => %{"host_user_id" => "current"}},
          "initial_message_attrs" => %{
            "kind" => "message",
            "actor_type" => "user",
            "user_id" => "current",
            "content" => "Summarize the thread and report back.",
            "metadata" => %{"message_type" => "task_command"},
            "client_request_id" => "task-worker-watch-collab-opening",
            "created_at" => SystemsClock.system_time(:millisecond)
          }
        }
      )

    # Worker answers the opening delegation.
    assert {:ok, _reply} =
             append_task_result_message(
               group_id,
               conversation_id,
               worker_id,
               "task-worker-watch-collab-reply",
               "Initial answer."
             )

    # Members post passive context without mentioning the Worker.
    assert {:ok, %{"message_id" => ctx_msg_id}} =
             ConversationServer.append_group_conversation_message(
               group_id,
               conversation_id,
               %{
                 "kind" => "message",
                 "content" => "just chatting without mentioning worker",
                 "client_request_id" => "task-worker-watch-collab-ctx-1"
               }
             )

    assert {:ok, ctx_msg} =
             Conversations.get_group_conversation_message(group_id, conversation_id, ctx_msg_id)

    assert get_in(ctx_msg, ["metadata", "context_only"]) == true

    # Passive context still reaches the Worker with no_wake: true; drain it before
    # checking that stopping the Worker does not trigger a nudge.
    settle_receive({:captured_agent_delivery, ^worker_id, _ctx_delivery, ctx_opts})
    assert ctx_opts[:no_wake] == true

    stopped_at = SystemsClock.system_time(:millisecond)
    version = Integer.to_string(stopped_at)
    TaskSessionActivity.set(worker_id, session_id, "stopped", stopped_at)
    TaskSessionActivity.notify(worker_id, session_id)

    assert {:scheduled, ^version, :stopped, nil, _timer, token} =
             eventually_value(fn -> watch_stop(watch, {worker_id, session_id}) end)

    SystemsRuntime.Proc.send(
      watch,
      {:task_worker_stopped_timeout, {worker_id, session_id}, version, token}
    )

    assert eventually_value(fn ->
             match?(
               {:acted, ^version, :stopped, nil, nil, nil},
               watch_stop(watch, {worker_id, session_id})
             )
           end)

    settle_refute_receive({:captured_agent_delivery, ^worker_id, _, _}, 100)

    assert {:ok, messages} =
             Conversations.list_group_conversation_messages(group_id, conversation_id, limit: 20)

    refute Enum.any?(
             messages,
             &(get_in(&1, ["metadata", "message_type"]) in [
                 "task_worker_nudge",
                 "task_worker_stopped"
               ])
           )
  end

  defmodule FakeCollabWakeGate do
    @behaviour SalixIM.Ports.CollaborationWakeGate

    @impl true
    def evaluate(request, identity) do
      pid = SystemsRuntime.get_env(:salix_im, :fake_collab_wake_gate_pid)

      if pid do
        SystemsRuntime.Proc.send(pid, {:collab_wake_gate_evaluated, request, identity})
      end

      if pid && SystemsRuntime.get_env(:salix_im, :fake_collab_wake_gate_hold, false) do
        SystemsRuntime.Proc.send(pid, {:collab_wake_gate_held, SystemsRuntime.Proc.self()})

        receive do
          {:release_fake_collab_wake_gate, decision} -> {:ok, decision}
        end
      else
        {:ok, SystemsRuntime.get_env(:salix_im, :fake_collab_wake_gate_decision, :silence)}
      end
    end
  end

  test "CollaborationWakeGate wakes Worker via hidden system app_event without granting host_command? and direct reply to Worker wakes immediately",
       %{
         group_id: group_id,
         router_id: router_id,
         worker_id: worker_id
       } do
    prev =
      for key <- [
            :collaboration_wake_gate_enabled,
            :collaboration_wake_gate_mod,
            :collaboration_wake_gate_debounce_ms,
            :fake_collab_wake_gate_pid,
            :fake_collab_wake_gate_decision
          ],
          do: {key, SystemsRuntime.get_env(:salix_im, key)}

    SystemsRuntime.put_env(:salix_im, :collaboration_wake_gate_enabled, true)
    SystemsRuntime.put_env(:salix_im, :collaboration_wake_gate_mod, FakeCollabWakeGate)
    SystemsRuntime.put_env(:salix_im, :collaboration_wake_gate_debounce_ms, 50)
    SystemsRuntime.put_env(:salix_im, :fake_collab_wake_gate_pid, SystemsRuntime.Proc.self())
    SystemsRuntime.put_env(:salix_im, :fake_collab_wake_gate_decision, :wake)

    on_exit(fn ->
      Enum.each(prev, fn
        {k, nil} -> SystemsRuntime.delete_env(:salix_im, k)
        {k, v} -> SystemsRuntime.put_env(:salix_im, k, v)
      end)
    end)

    {conversation_id, session_id, _watch} =
      start_watched_plain_task(
        group_id,
        router_id,
        worker_id,
        "collab-wake-gate-e2e",
        true,
        %{
          "owner_user_id" => "current",
          "conversation_metadata" => %{"collaboration" => %{"host_user_id" => "current"}},
          "initial_message_attrs" => %{
            "kind" => "message",
            "actor_type" => "user",
            "user_id" => "current",
            "content" => "Summarize the thread.",
            "metadata" => %{"message_type" => "task_command"},
            "client_request_id" => "collab-wake-gate-opening",
            "created_at" => SystemsClock.system_time(:millisecond)
          }
        }
      )

    assert {:ok, %{"message_id" => worker_reply_id}} =
             append_task_result_message(
               group_id,
               conversation_id,
               worker_id,
               "collab-wake-gate-worker-reply",
               "Initial summary ready."
             )

    TaskSessionActivity.set(
      worker_id,
      session_id,
      "stopped",
      SystemsClock.system_time(:millisecond)
    )

    # 1. Unmentioned message commits as context_only, then gate wakes Worker via hidden app_event
    assert {:ok, %{"message_id" => unmentioned_id}} =
             ConversationServer.append_group_conversation_message(
               group_id,
               conversation_id,
               %{
                 "kind" => "message",
                 "content" => "那你看看昨天 anthropic 的更新，写个文档",
                 "client_request_id" => "collab-wake-gate-unmentioned-1"
               }
             )

    assert {:ok, unmentioned_msg} =
             Conversations.get_group_conversation_message(
               group_id,
               conversation_id,
               unmentioned_id
             )

    assert get_in(unmentioned_msg, ["metadata", "context_only"]) == true

    # Drain no_wake context delivery first
    settle_receive({:captured_agent_delivery, ^worker_id, _ctx_payload, ctx_opts})
    assert ctx_opts[:no_wake] == true

    # Advance virtual clock past debounce
    SystemsClock.advance(100)

    settle_receive({:collab_wake_gate_evaluated, gate_request, gate_identity})
    assert gate_identity.agent_id == worker_id
    assert [%{"text" => "那你看看昨天 anthropic 的更新，写个文档"}] = gate_request["new_messages"]

    # Gate appends invisible collaboration.wake app_event and wakes Worker with no_wake: false
    settle_receive({:captured_agent_delivery, ^worker_id, wake_payload, wake_opts})
    assert wake_opts[:no_wake] == false
    assert wake_payload.trusted_origin["provider"] == "collaboration_wake_gate"
    assert wake_payload.trusted_origin["source_actor_type"] == "system"
    wake_msg_id = wake_payload.trusted_origin["message_id"]
    assert is_binary(wake_msg_id) and wake_msg_id != ""

    assert {:ok, wake_msg} =
             Conversations.get_group_conversation_message(group_id, conversation_id, wake_msg_id)

    assert wake_msg["kind"] == "app_event"
    assert wake_msg["actor_type"] == "system"
    assert get_in(wake_msg, ["metadata", "context_only"]) == true
    assert get_in(wake_msg, ["metadata", "event_type"]) == "collaboration.wake"
    assert SalixIM.ConversationMessage.internal_delivery?(wake_msg)

    # Pure gate wake NEVER satisfies host_command?
    refute SalixIM.CollaborationCommand.host_command?(%{
             group_id: group_id,
             acting: {:person, wake_payload.trusted_origin, nil}
           })

    # Host explicit @Comma combined with gate wake STILL satisfies host_command?
    assert {:ok, %{"message_id" => host_explicit_id}} =
             ConversationServer.append_group_conversation_message(
               group_id,
               conversation_id,
               %{
                 "kind" => "message",
                 "content" => "@Comma confirm loop",
                 "client_request_id" => "collab-wake-gate-host-explicit"
               }
             )

    assert SalixIM.CollaborationCommand.host_command?(%{
             group_id: group_id,
             trusted_origins: [
               %{"conversation_id" => conversation_id, "message_id" => host_explicit_id}
             ],
             acting: {:person, wake_payload.trusted_origin, nil}
           })

    settle_receive({:captured_agent_delivery, ^worker_id, _host_payload, host_opts})
    refute host_opts[:no_wake] == true

    # 2. Direct reply to Worker message wakes immediately without invoking the gate
    assert {:ok, %{"message_id" => direct_reply_id}} =
             ConversationServer.append_group_conversation_message(
               group_id,
               conversation_id,
               %{
                 "kind" => "message",
                 "content" => "按 PDF 输出吧",
                 "reply_to_message_id" => worker_reply_id,
                 "client_request_id" => "collab-wake-gate-direct-reply"
               }
             )

    assert {:ok, direct_reply_msg} =
             Conversations.get_group_conversation_message(
               group_id,
               conversation_id,
               direct_reply_id
             )

    refute get_in(direct_reply_msg, ["metadata", "context_only"]) == true
    settle_receive({:captured_agent_delivery, ^worker_id, _reply_payload, reply_opts})
    refute reply_opts[:no_wake] == true

    SystemsClock.advance(200)
    settle_refute_receive({:collab_wake_gate_evaluated, _, _}, 100)
  end

  test "CollaborationWakeGate evaluates and queues unmentioned messages immediately while the Worker is busy, even across concurrent Worker progress replies",
       %{group_id: group_id, router_id: router_id, worker_id: worker_id} do
    prev =
      for key <- [
            :collaboration_wake_gate_enabled,
            :collaboration_wake_gate_mod,
            :collaboration_wake_gate_debounce_ms,
            :collaboration_wake_gate_max_evals_per_window,
            :fake_collab_wake_gate_pid,
            :fake_collab_wake_gate_hold,
            :fake_collab_wake_gate_decision
          ],
          do: {key, SystemsRuntime.get_env(:salix_im, key)}

    SystemsRuntime.put_env(:salix_im, :collaboration_wake_gate_enabled, true)
    SystemsRuntime.put_env(:salix_im, :collaboration_wake_gate_mod, FakeCollabWakeGate)
    SystemsRuntime.put_env(:salix_im, :collaboration_wake_gate_debounce_ms, 50)
    SystemsRuntime.put_env(:salix_im, :collaboration_wake_gate_max_evals_per_window, 12)
    SystemsRuntime.put_env(:salix_im, :fake_collab_wake_gate_pid, SystemsRuntime.Proc.self())
    SystemsRuntime.put_env(:salix_im, :fake_collab_wake_gate_hold, true)
    SystemsRuntime.put_env(:salix_im, :fake_collab_wake_gate_decision, :wake)

    on_exit(fn ->
      Enum.each(prev, fn
        {k, nil} -> SystemsRuntime.delete_env(:salix_im, k)
        {k, v} -> SystemsRuntime.put_env(:salix_im, k, v)
      end)
    end)

    {conversation_id, session_id, _watch} =
      start_watched_plain_task(
        group_id,
        router_id,
        worker_id,
        "collab-wake-gate-busy",
        true,
        %{
          "owner_user_id" => "current",
          "conversation_metadata" => %{"collaboration" => %{"host_user_id" => "current"}},
          "initial_message_attrs" => %{
            "kind" => "message",
            "actor_type" => "user",
            "user_id" => "current",
            "content" => "Summarize the thread.",
            "metadata" => %{"message_type" => "task_command"},
            "client_request_id" => "collab-wake-gate-busy-opening",
            "created_at" => SystemsClock.system_time(:millisecond)
          }
        }
      )

    TaskSessionActivity.set(
      worker_id,
      session_id,
      "active",
      SystemsClock.system_time(:millisecond)
    )

    assert {:ok, %{"message_id" => steer_id}} =
             ConversationServer.append_group_conversation_message(
               group_id,
               conversation_id,
               %{
                 "kind" => "message",
                 "content" => "你先去调研一下像素风塔防的配色，再重做高清版",
                 "client_request_id" => "collab-wake-gate-busy-steer"
               }
             )

    settle_receive({:captured_agent_delivery, ^worker_id, _ctx_payload, ctx_opts})
    assert ctx_opts[:no_wake] == true

    # Even while the Worker is still active, debounce fires and evaluates immediately.
    SystemsClock.advance(60)

    settle_receive({:collab_wake_gate_evaluated, gate_request, _identity})
    settle_receive({:collab_wake_gate_held, eval_pid})
    assert gate_request["assistant"]["state"] == "working"
    assert gate_request["addressed_by_name"] == false
    assert [%{"text" => "你先去调研一下像素风塔防的配色，再重做高清版"}] = gate_request["new_messages"]

    # Commit a real Worker progress reply while the classifier is still in flight (bumping updated_at).
    assert {:ok, _progress} =
             append_task_result_message(
               group_id,
               conversation_id,
               worker_id,
               "collab-wake-gate-busy-progress",
               "正在检查当前素材文件。"
             )

    SystemsRuntime.Proc.send(eval_pid, {:release_fake_collab_wake_gate, :wake})

    settle_receive({:captured_agent_delivery, ^worker_id, wake_payload, wake_opts})
    assert wake_opts[:no_wake] == false
    assert wake_payload.trusted_origin["provider"] == "collaboration_wake_gate"
    assert wake_payload.trusted_origin["triggered_message_ids"] == [steer_id]
    settle_refute_receive({:captured_agent_delivery, ^worker_id, _, _}, 50)
  end

  test "CollaborationWakeGate hydrates archived history into recent_context and assistant.last_message after actor cold-start",
       %{group_id: group_id, router_id: router_id, worker_id: worker_id} do
    prev =
      for key <- [
            :collaboration_wake_gate_enabled,
            :collaboration_wake_gate_mod,
            :collaboration_wake_gate_debounce_ms,
            :fake_collab_wake_gate_pid,
            :fake_collab_wake_gate_decision
          ],
          do: {key, SystemsRuntime.get_env(:salix_im, key)}

    SystemsRuntime.put_env(:salix_im, :collaboration_wake_gate_enabled, true)
    SystemsRuntime.put_env(:salix_im, :collaboration_wake_gate_mod, FakeCollabWakeGate)
    SystemsRuntime.put_env(:salix_im, :collaboration_wake_gate_debounce_ms, 50)
    SystemsRuntime.put_env(:salix_im, :fake_collab_wake_gate_pid, SystemsRuntime.Proc.self())
    SystemsRuntime.put_env(:salix_im, :fake_collab_wake_gate_decision, :wake)

    on_exit(fn ->
      Enum.each(prev, fn
        {k, nil} -> SystemsRuntime.delete_env(:salix_im, k)
        {k, v} -> SystemsRuntime.put_env(:salix_im, k, v)
      end)
    end)

    {conversation_id, _session_id, _watch} =
      start_watched_plain_task(
        group_id,
        router_id,
        worker_id,
        "collab-wake-gate-archive",
        true,
        %{
          "owner_user_id" => "current",
          "conversation_metadata" => %{"collaboration" => %{"host_user_id" => "current"}},
          "initial_message_attrs" => %{
            "kind" => "message",
            "actor_type" => "user",
            "user_id" => "current",
            "content" => "做一个像素风塔防小游戏",
            "metadata" => %{"message_type" => "task_command"},
            "client_request_id" => "collab-wake-gate-archive-opening",
            "created_at" => SystemsClock.system_time(:millisecond)
          }
        }
      )

    assert {:ok, _old_chatter} =
             ConversationServer.append_group_conversation_message(
               group_id,
               conversation_id,
               %{
                 "kind" => "message",
                 "content" => "先随便聊一句旧上下文",
                 "client_request_id" => "collab-wake-gate-archive-old-chatter"
               }
             )

    settle_receive({:captured_agent_delivery, ^worker_id, _old_ctx, _old_opts})

    assert {:ok, _reply} =
             append_task_result_message(
               group_id,
               conversation_id,
               worker_id,
               "collab-wake-gate-archive-worker-reply",
               "塔防小游戏第一版已经做好了，可以直接试玩。"
             )

    # Archive and evict hot bodies so seq 1..3 have payload=NULL in PostgreSQL,
    # then stop the actor so the next message hits a cold-started wake_gate (nil).
    assert {:ok, _descriptor} = ConversationServer.archive_messages(group_id, conversation_id, 10)
    assert {:ok, owner} = ConversationPlacement.ensure_started(group_id, conversation_id)
    :ok = GenServer.stop(owner, :normal)

    assert {:ok, %{"message_id" => feedback_id}} =
             ConversationServer.append_group_conversation_message(
               group_id,
               conversation_id,
               %{
                 "kind" => "message",
                 "content" => "这版画质也差太多了",
                 "client_request_id" => "collab-wake-gate-archive-feedback"
               }
             )

    settle_receive({:captured_agent_delivery, ^worker_id, _ctx_payload, ctx_opts})
    assert ctx_opts[:no_wake] == true

    SystemsClock.advance(60)

    settle_receive({:collab_wake_gate_evaluated, gate_request, _identity})
    # Cold-start watermark keeps archived old chatter in recent_context, not new_messages.
    assert [%{"text" => "这版画质也差太多了"}] = gate_request["new_messages"]

    assert Enum.any?(
             gate_request["recent_context"],
             &(&1["from"] == "assistant" and
                 String.contains?(&1["text"], "塔防小游戏第一版已经做好了"))
           )

    assert Enum.any?(
             gate_request["recent_context"],
             &String.contains?(&1["text"], "先随便聊一句旧上下文")
           )

    assert String.contains?(
             get_in(gate_request, ["assistant", "last_message", "text_tail"]) || "",
             "塔防小游戏第一版已经做好了"
           )

    settle_receive({:captured_agent_delivery, ^worker_id, wake_payload, wake_opts})
    assert wake_opts[:no_wake] == false
    assert wake_payload.trusted_origin["provider"] == "collaboration_wake_gate"
    assert wake_payload.trusted_origin["triggered_message_ids"] == [feedback_id]
  end

  test "CollaborationWakeGate result never touches archive S3 and suppresses idle-dispatched wake after an archived Worker reply",
       %{group_id: group_id, router_id: router_id, worker_id: worker_id} do
    prev =
      for key <- [
            :collaboration_wake_gate_enabled,
            :collaboration_wake_gate_mod,
            :collaboration_wake_gate_debounce_ms,
            :fake_collab_wake_gate_pid,
            :fake_collab_wake_gate_hold,
            :fake_collab_wake_gate_decision
          ],
          do: {key, SystemsRuntime.get_env(:salix_im, key)}

    SystemsRuntime.put_env(:salix_im, :collaboration_wake_gate_enabled, true)
    SystemsRuntime.put_env(:salix_im, :collaboration_wake_gate_mod, FakeCollabWakeGate)
    SystemsRuntime.put_env(:salix_im, :collaboration_wake_gate_debounce_ms, 50)
    SystemsRuntime.put_env(:salix_im, :fake_collab_wake_gate_pid, SystemsRuntime.Proc.self())
    SystemsRuntime.put_env(:salix_im, :fake_collab_wake_gate_hold, true)
    SystemsRuntime.put_env(:salix_im, :fake_collab_wake_gate_decision, :wake)

    on_exit(fn ->
      S3.Fake.clear_blackhole()

      Enum.each(prev, fn
        {k, nil} -> SystemsRuntime.delete_env(:salix_im, k)
        {k, v} -> SystemsRuntime.put_env(:salix_im, k, v)
      end)
    end)

    {conversation_id, _session_id, _watch} =
      start_watched_plain_task(
        group_id,
        router_id,
        worker_id,
        "collab-wake-gate-result-archive",
        true,
        %{
          "owner_user_id" => "current",
          "conversation_metadata" => %{"collaboration" => %{"host_user_id" => "current"}},
          "initial_message_attrs" => %{
            "kind" => "message",
            "actor_type" => "user",
            "user_id" => "current",
            "content" => "起草一个发布清单",
            "metadata" => %{"message_type" => "task_command"},
            "client_request_id" => "collab-wake-gate-result-archive-opening",
            "created_at" => SystemsClock.system_time(:millisecond)
          }
        }
      )

    # Case 1: triggering message is archived while classifier is in flight, and archive GET fails.
    # Result path must NOT call S3 on the Conversation actor and still wakes using pre-captured ids.
    assert {:ok, %{"message_id" => first_id}} =
             ConversationServer.append_group_conversation_message(
               group_id,
               conversation_id,
               %{
                 "kind" => "message",
                 "content" => "顺便把回滚步骤也加上",
                 "client_request_id" => "collab-wake-gate-result-archive-1"
               }
             )

    settle_receive({:captured_agent_delivery, ^worker_id, _, ctx_opts})
    assert ctx_opts[:no_wake] == true

    SystemsClock.advance(60)
    settle_receive({:collab_wake_gate_evaluated, _, _})
    settle_receive({:collab_wake_gate_held, eval_pid_1})

    assert {:ok, descriptor_1} =
             ConversationServer.archive_messages(group_id, conversation_id, 10)

    :ok = S3.Fake.blackhole({:fail, 503, :get, descriptor_1.object_key})

    SystemsRuntime.Proc.send(eval_pid_1, {:release_fake_collab_wake_gate, :wake})

    settle_receive({:captured_agent_delivery, ^worker_id, wake_payload, wake_opts})
    assert wake_opts[:no_wake] == false
    assert wake_payload.trusted_origin["triggered_message_ids"] == [first_id]
    :ok = S3.Fake.clear_blackhole()

    # Case 2: Worker was idle at dispatch, a newer unmentioned user message arms the next batch,
    # then the Worker posts a reply and everything is archived before batch 1's :wake returns.
    # Batch 1's stale :wake must be suppressed while batch 2 still evaluates with only the new msg.
    assert {:ok, _msg_batch_1} =
             ConversationServer.append_group_conversation_message(
               group_id,
               conversation_id,
               %{
                 "kind" => "message",
                 "content" => "再补一下告警阈值",
                 "client_request_id" => "collab-wake-gate-result-archive-2"
               }
             )

    settle_receive({:captured_agent_delivery, ^worker_id, _, _})

    SystemsClock.advance(60)
    settle_receive({:collab_wake_gate_evaluated, _, _})
    settle_receive({:collab_wake_gate_held, eval_pid_2})

    assert {:ok, %{"message_id" => next_batch_id}} =
             ConversationServer.append_group_conversation_message(
               group_id,
               conversation_id,
               %{
                 "kind" => "message",
                 "content" => "顺便把负责人也列一下",
                 "client_request_id" => "collab-wake-gate-result-archive-3"
               }
             )

    settle_receive({:captured_agent_delivery, ^worker_id, _, _})

    assert {:ok, _worker_reply} =
             append_task_result_message(
               group_id,
               conversation_id,
               worker_id,
               "collab-wake-gate-result-archive-reply",
               "已补全回滚步骤和告警阈值。"
             )

    assert {:ok, _descriptor_2} =
             ConversationServer.archive_messages(group_id, conversation_id, 10)

    # Batch 1 returns :wake before batch 2's debounce fires -> suppressed.
    SystemsRuntime.Proc.send(eval_pid_2, {:release_fake_collab_wake_gate, :wake})
    settle_refute_receive({:captured_agent_delivery, ^worker_id, _, _}, 30)

    # Batch 2's debounce fires -> evaluates ONLY the newer user message with Worker reply in context.
    SystemsClock.advance(60)
    settle_receive({:collab_wake_gate_evaluated, batch_2_req, _})
    settle_receive({:collab_wake_gate_held, eval_pid_3})
    assert [%{"text" => "顺便把负责人也列一下"}] = batch_2_req["new_messages"]

    assert Enum.any?(
             batch_2_req["recent_context"],
             &(&1["from"] == "assistant" and
                 String.contains?(&1["text"], "已补全回滚步骤和告警阈值"))
           )

    SystemsRuntime.Proc.send(eval_pid_3, {:release_fake_collab_wake_gate, :wake})
    settle_receive({:captured_agent_delivery, ^worker_id, wake_2_payload, wake_2_opts})
    assert wake_2_opts[:no_wake] == false
    assert wake_2_payload.trusted_origin["triggered_message_ids"] == [next_batch_id]
  end

  test "CollaborationWakeGate dispatch fails closed on archive S3 error without advancing watermark",
       %{group_id: group_id, router_id: router_id, worker_id: worker_id} do
    prev =
      for key <- [
            :collaboration_wake_gate_enabled,
            :collaboration_wake_gate_mod,
            :collaboration_wake_gate_debounce_ms,
            :fake_collab_wake_gate_pid,
            :fake_collab_wake_gate_hold,
            :fake_collab_wake_gate_decision
          ],
          do: {key, SystemsRuntime.get_env(:salix_im, key)}

    SystemsRuntime.put_env(:salix_im, :collaboration_wake_gate_enabled, true)
    SystemsRuntime.put_env(:salix_im, :collaboration_wake_gate_mod, FakeCollabWakeGate)
    SystemsRuntime.put_env(:salix_im, :collaboration_wake_gate_debounce_ms, 50)
    SystemsRuntime.put_env(:salix_im, :fake_collab_wake_gate_pid, SystemsRuntime.Proc.self())
    SystemsRuntime.put_env(:salix_im, :fake_collab_wake_gate_hold, false)
    SystemsRuntime.put_env(:salix_im, :fake_collab_wake_gate_decision, :wake)

    on_exit(fn ->
      S3.Fake.clear_blackhole()

      Enum.each(prev, fn
        {k, nil} -> SystemsRuntime.delete_env(:salix_im, k)
        {k, v} -> SystemsRuntime.put_env(:salix_im, k, v)
      end)
    end)

    {conversation_id, _session_id, _watch} =
      start_watched_plain_task(
        group_id,
        router_id,
        worker_id,
        "collab-wake-gate-archive-fail-closed",
        true,
        %{
          "owner_user_id" => "current",
          "conversation_metadata" => %{"collaboration" => %{"host_user_id" => "current"}},
          "initial_message_attrs" => %{
            "kind" => "message",
            "actor_type" => "user",
            "user_id" => "current",
            "content" => "整理一份上线检查表",
            "metadata" => %{"message_type" => "task_command"},
            "client_request_id" => "collab-wake-gate-archive-fail-closed-opening",
            "created_at" => SystemsClock.system_time(:millisecond)
          }
        }
      )

    assert {:ok, _worker_reply} =
             append_task_result_message(
               group_id,
               conversation_id,
               worker_id,
               "collab-wake-gate-archive-fail-closed-reply",
               "已整理初稿。"
             )

    assert {:ok, descriptor} =
             ConversationServer.archive_messages(group_id, conversation_id, 10)

    assert {:ok, %{"message_id" => first_id}} =
             ConversationServer.append_group_conversation_message(
               group_id,
               conversation_id,
               %{
                 "kind" => "message",
                 "content" => "再补上灰度验证步骤",
                 "client_request_id" => "collab-wake-gate-archive-fail-closed-1"
               }
             )

    settle_receive({:captured_agent_delivery, ^worker_id, _, ctx_opts})
    assert ctx_opts[:no_wake] == true

    # Fail archive S3 GET right before the wake-gate debounce dispatches.
    :ok = S3.Fake.blackhole({:fail, 503, :get, descriptor.object_key})

    # Archive GET fails -> classifier is NOT called, no wake emitted, inflight_token cleared,
    # and evaluated_watermark_seq does NOT advance.
    SystemsClock.advance(60)
    settle_refute_receive({:collab_wake_gate_evaluated, _, _}, 30)
    settle_refute_receive({:captured_agent_delivery, ^worker_id, _, _}, 30)

    # Once archive recovers, the next unmentioned message evaluates BOTH messages with context.
    :ok = S3.Fake.clear_blackhole()

    assert {:ok, %{"message_id" => second_id}} =
             ConversationServer.append_group_conversation_message(
               group_id,
               conversation_id,
               %{
                 "kind" => "message",
                 "content" => "还有回滚负责人",
                 "client_request_id" => "collab-wake-gate-archive-fail-closed-2"
               }
             )

    settle_receive({:captured_agent_delivery, ^worker_id, _, _})

    SystemsClock.advance(60)
    settle_receive({:collab_wake_gate_evaluated, req, _})
    assert Enum.map(req["new_messages"], & &1["text"]) == ["再补上灰度验证步骤", "还有回滚负责人"]
    assert Enum.any?(req["recent_context"], &(&1["from"] == "assistant"))

    settle_receive({:captured_agent_delivery, ^worker_id, wake_payload, wake_opts})
    assert wake_opts[:no_wake] == false
    assert wake_payload.trusted_origin["triggered_message_ids"] == [first_id, second_id]
  end

  test "CollaborationWakeGate fences an in-flight wake across Task close and reopen via lifecycle_epoch",
       %{group_id: group_id, router_id: router_id, worker_id: worker_id} do
    prev =
      for key <- [
            :collaboration_wake_gate_enabled,
            :collaboration_wake_gate_mod,
            :collaboration_wake_gate_debounce_ms,
            :fake_collab_wake_gate_pid,
            :fake_collab_wake_gate_hold,
            :fake_collab_wake_gate_decision
          ],
          do: {key, SystemsRuntime.get_env(:salix_im, key)}

    SystemsRuntime.put_env(:salix_im, :collaboration_wake_gate_enabled, true)
    SystemsRuntime.put_env(:salix_im, :collaboration_wake_gate_mod, FakeCollabWakeGate)
    SystemsRuntime.put_env(:salix_im, :collaboration_wake_gate_debounce_ms, 50)
    SystemsRuntime.put_env(:salix_im, :fake_collab_wake_gate_pid, SystemsRuntime.Proc.self())
    SystemsRuntime.put_env(:salix_im, :fake_collab_wake_gate_hold, true)
    SystemsRuntime.put_env(:salix_im, :fake_collab_wake_gate_decision, :wake)

    on_exit(fn ->
      Enum.each(prev, fn
        {k, nil} -> SystemsRuntime.delete_env(:salix_im, k)
        {k, v} -> SystemsRuntime.put_env(:salix_im, k, v)
      end)
    end)

    {conversation_id, _session_id, _watch} =
      start_watched_plain_task(
        group_id,
        router_id,
        worker_id,
        "collab-wake-gate-reopen-fence",
        true,
        %{
          "owner_user_id" => "current",
          "conversation_metadata" => %{"collaboration" => %{"host_user_id" => "current"}},
          "initial_message_attrs" => %{
            "kind" => "message",
            "actor_type" => "user",
            "user_id" => "current",
            "content" => "写一份接口变更说明",
            "metadata" => %{"message_type" => "task_command"},
            "client_request_id" => "collab-wake-gate-reopen-fence-opening",
            "created_at" => SystemsClock.system_time(:millisecond)
          }
        }
      )

    assert {:ok, %{"message_id" => first_msg_id}} =
             ConversationServer.append_group_conversation_message(
               group_id,
               conversation_id,
               %{
                 "kind" => "message",
                 "content" => "补一下兼容策略",
                 "client_request_id" => "collab-wake-gate-reopen-fence-1"
               }
             )

    settle_receive({:captured_agent_delivery, ^worker_id, _, ctx_opts})
    assert ctx_opts[:no_wake] == true

    SystemsClock.advance(60)
    settle_receive({:collab_wake_gate_evaluated, _, _})
    settle_receive({:collab_wake_gate_held, stale_eval_pid})

    # Close and reopen the Task while the evaluation is still in flight.
    assert {:ok, %{"status" => "completed"}} =
             ConversationServer.update_group_conversation(group_id, conversation_id, %{
               "status" => "completed"
             })

    assert {:ok, %{"status" => "active"}} =
             ConversationServer.update_group_conversation(group_id, conversation_id, %{
               "status" => "active"
             })

    # Releasing the pre-close evaluation must be fenced by lifecycle_epoch and emit no wake.
    SystemsRuntime.Proc.send(stale_eval_pid, {:release_fake_collab_wake_gate, :wake})
    settle_refute_receive({:captured_agent_delivery, ^worker_id, _, _}, 30)

    # A new unmentioned message after reopen still evaluates and wakes cleanly.
    assert {:ok, %{"message_id" => reopened_msg_id}} =
             ConversationServer.append_group_conversation_message(
               group_id,
               conversation_id,
               %{
                 "kind" => "message",
                 "content" => "重新帮我整理一份新版说明",
                 "client_request_id" => "collab-wake-gate-reopen-fence-2"
               }
             )

    settle_receive({:captured_agent_delivery, ^worker_id, _, _})

    SystemsClock.advance(60)
    settle_receive({:collab_wake_gate_evaluated, _, _})
    settle_receive({:collab_wake_gate_held, fresh_eval_pid})
    SystemsRuntime.Proc.send(fresh_eval_pid, {:release_fake_collab_wake_gate, :wake})

    settle_receive({:captured_agent_delivery, ^worker_id, wake_payload, wake_opts})
    assert wake_opts[:no_wake] == false
    assert wake_payload.trusted_origin["triggered_message_ids"] == [first_msg_id, reopened_msg_id]
  end

  test "TaskWorkerWatch reminds a Worker that recorded only milestones before it stopped", %{
    group_id: group_id,
    router_id: router_id,
    worker_id: worker_id
  } do
    {conversation_id, session_id, watch} =
      start_watched_plain_task(group_id, router_id, worker_id, "task-worker-watch-milestone")

    # A step the Worker finished is progress, not the result it owes.
    assert {:ok, _message} =
             append_task_result_message(
               group_id,
               conversation_id,
               worker_id,
               "task-worker-watch-milestone-step",
               [%{"type" => "milestone", "title" => "Read the thread"}]
             )

    stopped_at = SystemsClock.system_time(:millisecond)
    version = Integer.to_string(stopped_at)
    TaskSessionActivity.set(worker_id, session_id, "stopped", stopped_at)
    TaskSessionActivity.notify(worker_id, session_id)

    assert {:scheduled, ^version, :stopped, nil, _timer, token} =
             eventually_value(fn -> watch_stop(watch, {worker_id, session_id}) end)

    SystemsRuntime.Proc.send(
      watch,
      {:task_worker_stopped_timeout, {worker_id, session_id}, version, token}
    )

    settle_receive({:captured_agent_delivery, ^worker_id, nudge, _opts})
    assert nudge.content =~ "publish exactly one result Message"
    settle_refute_receive({:captured_agent_delivery, ^router_id, _, _}, 100)
    assert :sys.get_state(watch, :infinity).review == nil
  end

  @tag :desktop_meeting
  test "TaskWorkerWatch leaves a meeting Task's Worker alone until its recording arrives", %{
    group_id: group_id,
    router_id: router_id,
    worker_id: worker_id
  } do
    configure_task_worker_watch()

    assert {:ok, %{"conversation_id" => id}} =
             SalixIM.DesktopMeetingInput.ensure(group_id, router_id, worker_id, "owner-user-1", %{
               "occurrence_id" => "meeting-worker-watch",
               "name" => "Zoom",
               "started_at" => 1_000,
               "archive_date" => "2026-09-09"
             })

    {session_id, watch} = watched_worker_session(group_id, id, worker_id)

    stop = fn stopped_at ->
      version = Integer.to_string(stopped_at)
      TaskSessionActivity.set(worker_id, session_id, "stopped", stopped_at)
      TaskSessionActivity.notify(worker_id, session_id)

      assert {:scheduled, ^version, :stopped, nil, _timer, token} =
               eventually_value(fn -> watch_stop(watch, {worker_id, session_id}) end)

      SystemsRuntime.Proc.send(
        watch,
        {:task_worker_stopped_timeout, {worker_id, session_id}, version, token}
      )

      assert eventually_value(fn ->
               match?({:acted, ^version, _, _, _, _}, watch_stop(watch, {worker_id, session_id}))
             end)
    end

    # The entry went to no participant: a stop before the recording owes nothing.
    stop.(SystemsClock.system_time(:millisecond))
    settle_refute_receive({:captured_agent_delivery, _, _, _}, 100)

    assert {:ok, [_entry]} =
             Conversations.list_group_conversation_messages(group_id, id, limit: 10)

    assert {:ok, %{"status" => "active"}} =
             ConversationServer.desktop_meeting(
               group_id,
               id,
               "owner-user-1",
               %{
                 "action" => "finalize",
                 "version" => 1,
                 "smart_summary" => true,
                 "recording" => %{"recording_id" => "watched-audio"}
               },
               %{
                 "actor_type" => "user",
                 "user_id" => "owner-user-1",
                 "content" => "Process this saved meeting recording.",
                 "client_request_id" => "meeting-audio:watched-audio"
               }
             )

    settle_receive({:captured_agent_delivery, ^worker_id, _recording, _opts})

    # The recording is the Worker's delegation: a silent stop is reminded as in any Task.
    stop.(SystemsClock.system_time(:millisecond) + 1_000)
    settle_receive({:captured_agent_delivery, ^worker_id, nudge, _opts})
    assert nudge.content =~ "publish exactly one result Message"
  end

  @tag :desktop_meeting
  test "desktop meeting Task preserves session_model on scan-only seq=1 and reveals title, task_kind, and recording excerpt to delegator",
       %{
         group_id: group_id,
         router_id: router_id,
         worker_id: worker_id
       } do
    default_model = %{"kind" => "platform", "tier" => "worker"}

    assert {:ok, _group} =
             CasRecord.update(Keys.ctl_group(group_id), fn group ->
               Map.put(group, "default_task_model", default_model)
             end)

    assert {:ok, %{"conversation_id" => id}} =
             SalixIM.DesktopMeetingInput.ensure(group_id, router_id, worker_id, "owner-user-1", %{
               "occurrence_id" => "meeting-scan-and-callback-context",
               "name" => "Meeting · Nov 24, 10:59 AM",
               "started_at" => 1_000,
               "archive_date" => "2026-11-24"
             })

    assert {:ok, participants} =
             SalixIM.ConversationParticipantProjection.list_bounded(group_id, id)

    worker_part = Enum.find(participants, &(&1["agent_id"] == worker_id))
    router_part = Enum.find(participants, &(&1["agent_id"] == router_id))
    assert worker_part["payload"]["session_model"] == nil
    refute Map.has_key?(worker_part["payload"], "session_model_explicit")

    # Worker scanning context-only seq=1 produces conversation_scan_only; an
    # explicit session_model on the Worker participant stays intact on birth.
    {:ok, worker_binding} =
      SalixIM.ConversationSource.binding(worker_id, %{
        group_id: group_id,
        conversation_id: id,
        participant_id: worker_part["participant_id"]
      })

    assert {:ok, [seq1]} = Conversations.list_group_conversation_messages(group_id, id, limit: 10)
    assert {:ok, scan_entry} = SalixIM.ConversationSource.entry(worker_binding, seq1)
    assert scan_entry.conversation_scan_only == true
    refute Map.has_key?(scan_entry.payload, :model)
    assert scan_entry.payload.name == "Meeting · Nov 24, 10:59 AM"

    explicit_binding =
      put_in(worker_binding, [:participant, "payload", "session_model"], default_model)

    assert {:ok, explicit_scan_entry} = SalixIM.ConversationSource.entry(explicit_binding, seq1)
    assert explicit_scan_entry.conversation_scan_only == true
    assert explicit_scan_entry.payload.model == default_model

    # Finalize appends the meeting recording addressed only to the Worker.
    assert {:ok, %{"status" => "active"}} =
             ConversationServer.desktop_meeting(
               group_id,
               id,
               "owner-user-1",
               %{
                 "action" => "finalize",
                 "version" => 1,
                 "smart_summary" => true,
                 "recording" => %{"recording_id" => "ctx-audio-1"}
               },
               %{
                 "actor_type" => "user",
                 "user_id" => "owner-user-1",
                 "content" => "Process this saved meeting recording in THIS Task.",
                 "client_request_id" => "meeting-audio:ctx-audio-1"
               }
             )

    assert {:ok, messages} =
             Conversations.list_group_conversation_messages(group_id, id, limit: 10)

    recording_msg = Enum.find(messages, &(&1["seq"] == 2))

    assert recording_msg["delivery_filter"] == %{
             "participant_ids" => [worker_part["participant_id"]]
           }

    # Worker replies (e.g. model_unavailable report) targeting the recording message.
    assert {:ok, appended} =
             ConversationServer.append_group_conversation_agent_message(
               group_id,
               id,
               worker_id,
               %{
                 "content" => "I stopped without a result: this Task cannot run.",
                 "reply_to_message_id" => recording_msg["message_id"]
               }
             )

    assert {:ok, reply_msg} =
             Conversations.get_group_conversation_message(group_id, id, appended["message_id"])

    {:ok, router_binding} =
      SalixIM.ConversationSource.binding(router_id, %{
        group_id: group_id,
        conversation_id: id,
        participant_id: router_part["participant_id"]
      })

    assert {:ok, router_entry} = SalixIM.ConversationSource.entry(router_binding, reply_msg)
    assert [%{content: source_context}] = router_entry.payload.pre_deliveries
    assert source_context =~ ~s(- conversation_title: "Meeting · Nov 24, 10:59 AM")
    assert source_context =~ "- task_kind: desktop_meeting"
    assert source_context =~ "- task_status: active"
    assert source_context =~ "Process this saved meeting recording in THIS Task."
    refute source_context =~ "excerpt: withheld"

    assert {:ok, _} =
             ConversationServer.update_group_conversation(group_id, id, %{
               "status" => "ready_for_review"
             })

    assert {:ok, %{"message_id" => review_user_msg_id}} =
             ConversationServer.append_group_conversation_message(group_id, id, %{
               "actor_type" => "user",
               "user_id" => "owner-user-1",
               "content" => "Looks good as is.",
               "client_request_id" => "meeting-review-close"
             })

    assert {:ok, review_user_msg} =
             Conversations.get_group_conversation_message(group_id, id, review_user_msg_id)

    {:ok, review_router_binding} =
      SalixIM.ConversationSource.binding(router_id, %{
        group_id: group_id,
        conversation_id: id,
        participant_id: router_part["participant_id"]
      })

    assert {:ok, review_router_entry} =
             SalixIM.ConversationSource.entry(review_router_binding, review_user_msg)

    assert [%{content: review_source_context}] = review_router_entry.payload.pre_deliveries
    assert review_source_context =~ "- task_status: ready_for_review"

    {:ok, review_worker_binding} =
      SalixIM.ConversationSource.binding(worker_id, %{
        group_id: group_id,
        conversation_id: id,
        participant_id: worker_part["participant_id"]
      })

    assert {:ok, review_worker_entry} =
             SalixIM.ConversationSource.entry(review_worker_binding, review_user_msg)

    assert [%{content: worker_source_context}] = review_worker_entry.payload.pre_deliveries
    refute worker_source_context =~ "- task_status:"

    # A reply authored by someone outside the target's delivery_filter remains withheld.
    other_sender_context =
      SalixIM.ReplyTargetContext.content(%{
        "agent_group_id" => group_id,
        "conversation_id" => id,
        "conversation_kind" => "agent_task",
        "participant_id" => router_part["participant_id"],
        "participant_role_label" => "delegator",
        "source_participant_id" => "ptp1_other_sender",
        "reply_to_message_id" => recording_msg["message_id"]
      })

    assert other_sender_context =~ "excerpt: withheld"
  end

  test "TaskWorkerWatch tells the Router once when it settles after a Worker result without deciding the status",
       %{group_id: group_id, router_id: router_id, worker_id: worker_id} do
    {conversation_id, watch, router_session_id} =
      watched_task_with_worker_result(group_id, router_id, worker_id, "task-status-pending")

    # The Worker already published, so it is not reminded; the Router is still
    # busy, so it is not woken a second time either.
    settle_refute_receive({:captured_agent_delivery, _, _, _}, 100)

    assert %{phase: :waiting, result_seq: result_seq, result_at: result_at} =
             :sys.get_state(watch, :infinity).review

    assert eventually_value(fn ->
             TaskSessionActivity.subscribed?(router_id, router_session_id, watch)
           end)

    # A stop from before the result is an earlier turn that never saw it.
    TaskSessionActivity.set(router_id, router_session_id, "stopped", result_at - 2_000)
    TaskSessionActivity.notify(router_id, router_session_id)
    assert %{phase: :waiting} = :sys.get_state(watch, :infinity).review

    # The Router ends its turn and leaves the Task active.
    router_stopped = SystemsClock.system_time(:millisecond) + 1
    router_version = Integer.to_string(router_stopped)
    TaskSessionActivity.set(router_id, router_session_id, "stopped", router_stopped)
    TaskSessionActivity.notify(router_id, router_session_id)

    assert %{phase: {:scheduled, ^router_version, _timer, token}} =
             eventually_value(fn -> :sys.get_state(watch, :infinity).review end)

    SystemsRuntime.Proc.send(
      watch,
      {:task_status_pending_timeout, {router_id, router_session_id}, router_version, token}
    )

    settle_receive({:captured_agent_delivery, ^router_id, notice, _opts})
    assert notice.content =~ "Decide its status now"
    settle_refute_receive({:captured_agent_delivery, ^worker_id, _, _}, 100)

    # Once notified, the Router session is no longer followed.
    assert %{phase: :acted, result_seq: ^result_seq} = :sys.get_state(watch, :infinity).review
    refute TaskSessionActivity.subscribed?(router_id, router_session_id, watch)

    # A replayed timer or a later Router turn sends nothing more for this result.
    SystemsRuntime.Proc.send(
      watch,
      {:task_status_pending_timeout, {router_id, router_session_id}, router_version, token}
    )

    TaskSessionActivity.set(router_id, router_session_id, "stopped", router_stopped + 1_000)
    TaskSessionActivity.notify(router_id, router_session_id)
    settle_refute_receive({:captured_agent_delivery, _, _, _}, 100)

    assert {:ok, messages} =
             Conversations.list_group_conversation_messages(group_id, conversation_id, limit: 20)

    assert [status_message] =
             Enum.filter(messages, &(&1["actor_type"] == "system"))

    assert get_in(status_message, ["metadata", "message_type"]) == "task_status_pending"
    assert get_in(status_message, ["metadata", "task_worker_watch", "result_seq"]) == result_seq

    # A restarted watch finds the notice in the Task and does not review the
    # same result again.
    worker_session_id = watch_worker_session_id(watch, worker_id)
    assert is_binary(worker_session_id)
    :ok = SalixIM.ConversationFleet.stop(group_id, conversation_id)
    assert {:ok, owner} = ConversationPlacement.ensure_started(group_id, conversation_id)
    assert {:ok, restarted} = SalixIM.ConversationActor.task_worker_watch(owner)
    refute restarted == watch

    assert {:scheduled, worker_version, :stopped, nil, _timer, worker_token} =
             eventually_value(fn -> watch_stop(restarted, {worker_id, worker_session_id}) end)

    SystemsRuntime.Proc.send(
      restarted,
      {:task_worker_stopped_timeout, {worker_id, worker_session_id}, worker_version, worker_token}
    )

    assert eventually_value(fn ->
             match?(
               {:acted, ^worker_version, _, _, _, _},
               watch_stop(restarted, {worker_id, worker_session_id})
             )
           end)

    assert :sys.get_state(restarted, :infinity).review == nil
    refute TaskSessionActivity.subscribed?(router_id, router_session_id, restarted)

    assert {:ok, messages} =
             Conversations.list_group_conversation_messages(group_id, conversation_id, limit: 20)

    assert [_one] =
             Enum.filter(
               messages,
               &(get_in(&1, ["metadata", "message_type"]) == "task_status_pending")
             )

    assert {:ok, %{"status" => "active"}} =
             Conversations.get_group_conversation(group_id, conversation_id)
  end

  # A Worker's Task inside Salix, and the source refs of a child Task it made
  # that reports back to it (`SalixIM.Provider.Internal`).
  defp worker_parent_task(group_id, router_id, worker_id, request_id) do
    configure_task_worker_watch()

    assert {:ok, %{"conversation_id" => parent}} =
             create_task_conversation(group_id, router_id, worker_id, %{
               "content" => "Write the release notes.",
               "client_request_id" => request_id
             })

    settle_receive({:captured_agent_delivery, ^worker_id, _command, _opts})

    {parent,
     %{
       "worker_child_task" => %{
         "origin_task_conversation_id" => parent,
         "report_to" => "parent_task"
       },
       "source_refs" => %{
         "report_to" => "parent_task",
         "origin_task_conversation_id" => parent,
         "origin_agent_id" => worker_id
       }
     }}
  end

  test "a child Task that reports to its parent Task goes into review after its Worker's result, and the parent's Worker is told, not the Router",
       %{group_id: group_id, router_id: router_id, worker_id: worker_id} do
    {parent, child_attrs} = worker_parent_task(group_id, router_id, worker_id, "child-parent")

    {child, watch, _router_session_id} =
      watched_task_with_worker_result(
        group_id,
        router_id,
        worker_id,
        "child-result",
        child_attrs,
        false
      )

    # No Router review: the Task is in review once its Worker is idle after its result.
    assert {:ok, %{"status" => "ready_for_review"}} =
             Conversations.get_group_conversation(group_id, child)

    assert :sys.get_state(watch, :infinity).review == nil

    settle_receive({:captured_agent_delivery, ^worker_id, report, _opts})
    assert report.content =~ "is now ready_for_review"
    assert report.content =~ "Here is the summary."
    settle_refute_receive({:captured_agent_delivery, ^router_id, _, _}, 100)

    assert {:ok, %{"participants" => parent_participants}} =
             Conversations.list_group_conversation_participants(group_id, parent)

    parent_worker = Enum.find(parent_participants, &SalixIM.TaskSessionSlots.primary_worker?/1)

    assert {:ok, messages} =
             Conversations.list_group_conversation_messages(group_id, parent, limit: 20)

    assert [message] = Enum.filter(messages, &(&1["actor_type"] == "system"))

    assert %{
             "message_type" => "child_task_report",
             "child_task_conversation_id" => ^child,
             "child_task_status" => "ready_for_review"
           } = message["metadata"]

    assert message["delivery_filter"]["participant_ids"] == [parent_worker["participant_id"]]

    # The status published again (recovery) appends no second report, also
    # when the child's Messages read differently by then.
    scope = SalixIM.ConversationPGStore.new(group_id, child)
    assert {:ok, raw, _revision} = SalixIM.ConversationPGStore.read(scope)

    child_messages = fn ->
      {:ok, messages} =
        Conversations.list_group_conversation_messages(group_id, child, limit: 50)

      {:ok, Enum.reverse(messages)}
    end

    assert :ok = SalixIM.ChildTaskReport.notify_parent(raw, child_messages)
    assert :ok = SalixIM.ChildTaskReport.notify_parent(raw, fn -> {:ok, []} end)

    assert {:ok, messages} =
             Conversations.list_group_conversation_messages(group_id, parent, limit: 20)

    assert [_one] = Enum.filter(messages, &(&1["actor_type"] == "system"))

    # The child Task's own Messages reached neither the Router nor its status.
    assert {:ok, child_messages} =
             Conversations.list_group_conversation_messages(group_id, child, limit: 20)

    refute Enum.any?(
             child_messages,
             &(get_in(&1, ["metadata", "message_type"]) == "task_status_pending")
           )

    # A delegator follow-up reopens a parent-reported Salix child Task from
    # ready_for_review back to active so a subsequent result triggers a new report.
    assert {:ok, _followup} =
             ConversationServer.append_group_conversation_agent_message(
               group_id,
               child,
               router_id,
               %{
                 "content" => [%{"type" => "text", "text" => "Polish the summary."}],
                 "client_request_id" => "child-followup-reopen"
               }
             )

    assert {:ok, %{"status" => "active"}} =
             Conversations.get_group_conversation(group_id, child)
  end

  test "direct QCC Tasks stay readable by ID but drop out of filtered pages and activity",
       %{group_id: group_id, router_id: router_id, worker_id: worker_id} do
    assert {:ok, %{"conversation_id" => regular}} =
             create_task_conversation(group_id, router_id, worker_id, %{
               "content" => "Write a summary.",
               "client_request_id" => "regular-task"
             })

    assert {:ok, %{"conversation_id" => direct}} =
             create_task_conversation(group_id, router_id, worker_id, %{
               "content" => "Open the calendar.",
               "client_request_id" => "direct-task",
               "conversation_metadata" => %{"quick_cua_direct" => true}
             })

    assert {:ok, %{"data" => all}} =
             Conversations.list_group_conversations(group_id, kind: "agent_task")

    assert Enum.any?(all, &(&1["conversation_id"] == direct))

    assert {:ok, %{"data" => [%{"conversation_id" => ^regular}], "has_more" => false}} =
             Conversations.list_group_conversations(group_id,
               kind: "agent_task",
               limit: 1,
               exclude_quick_cua: true
             )

    assert {:ok, %{"data" => [%{"conversation_id" => ^regular}]}} =
             SalixIM.TaskActivityProjection.list(group_id)

    assert {:ok, record} = Conversations.get_group_conversation_record(group_id, direct)
    assert Conversations.quick_cua_task?(record)
  end

  test "list_group_conversations with exclude_parent_reported_children and TaskActivityProjection omit report_to parent_task child Tasks while keeping router-reported children",
       %{group_id: group_id, router_id: router_id, worker_id: worker_id} do
    {parent, parent_reported_attrs} =
      worker_parent_task(group_id, router_id, worker_id, "list-filter-parent")

    assert {:ok, %{"conversation_id" => hidden_child}} =
             create_task_conversation(
               group_id,
               router_id,
               worker_id,
               Map.merge(
                 %{
                   "content" => "Internal sandbox subtask.",
                   "client_request_id" => "list-filter-hidden-child"
                 },
                 parent_reported_attrs
               )
             )

    assert {:ok, %{"conversation_id" => router_child}} =
             create_task_conversation(group_id, router_id, worker_id, %{
               "content" => "Router-reported child task.",
               "client_request_id" => "list-filter-router-child",
               "worker_child_task" => %{
                 "origin_task_conversation_id" => parent,
                 "report_to" => "router"
               }
             })

    assert {:ok, %{"conversation_id" => sibling_root}} =
             create_task_conversation(group_id, router_id, worker_id, %{
               "content" => "Independent root task.",
               "client_request_id" => "list-filter-sibling-root"
             })

    # Unfiltered list retains every agent_task, including hidden_child.
    assert {:ok, %{"data" => all_tasks}} =
             Conversations.list_group_conversations(group_id, kind: "agent_task", limit: 20)

    all_ids = Enum.map(all_tasks, & &1["conversation_id"])
    assert hidden_child in all_ids
    assert parent in all_ids
    assert router_child in all_ids
    assert sibling_root in all_ids

    # Filtered keyset pagination excludes hidden_child without losing visible items across pages.
    assert {:ok, %{"data" => page1, "has_more" => true, "next_cursor" => cursor1}} =
             Conversations.list_group_conversations(group_id,
               kind: "agent_task",
               limit: 2,
               exclude_parent_reported_children: true
             )

    assert length(page1) == 2

    assert {:ok, %{"data" => page2, "has_more" => false}} =
             Conversations.list_group_conversations(group_id,
               kind: "agent_task",
               limit: 2,
               cursor: cursor1,
               exclude_parent_reported_children: true
             )

    visible_ids = Enum.map(page1 ++ page2, & &1["conversation_id"])
    refute hidden_child in visible_ids
    assert Enum.sort(visible_ids) == Enum.sort([parent, router_child, sibling_root])

    # Activity projection also omits report_to parent_task child Tasks.
    assert {:ok, %{"data" => activity}} = SalixIM.TaskActivityProjection.list(group_id, 2)
    activity_ids = Enum.map(activity, & &1["conversation_id"])
    assert length(activity_ids) == 2
    refute hidden_child in activity_ids
  end

  test "a child Task that did not go into review is checked again, and goes in then",
       %{group_id: group_id, router_id: router_id, worker_id: worker_id} do
    {_parent, child_attrs} = worker_parent_task(group_id, router_id, worker_id, "retry-parent")
    SystemsRuntime.put_env(:salix_im, :task_worker_watch_fail_next_review, true)
    on_exit(fn -> SystemsRuntime.delete_env(:salix_im, :task_worker_watch_fail_next_review) end)

    {child, session_id, watch} =
      start_watched_plain_task(group_id, router_id, worker_id, "retry-child", false, child_attrs)

    assert {:ok, _message} =
             append_task_result_message(group_id, child, worker_id, "retry-result", "Done.")

    stopped_at = SystemsClock.system_time(:millisecond) + 1
    first = Integer.to_string(stopped_at)
    TaskSessionActivity.set(worker_id, session_id, "stopped", stopped_at)
    TaskSessionActivity.notify(worker_id, session_id)

    assert {:scheduled, ^first, :stopped, nil, _timer, first_token} =
             eventually_value(fn -> watch_stop(watch, {worker_id, session_id}) end)

    SystemsRuntime.Proc.send(
      watch,
      {:task_worker_stopped_timeout, {worker_id, session_id}, first, first_token}
    )

    # The first try failed: the stop waits for another check, the Task is active.
    assert {:retry, version, :stopped, nil, _timer, token} =
             eventually_value(fn ->
               case watch_stop(watch, {worker_id, session_id}) do
                 {:retry, _, _, _, _, _} = retry -> retry
                 _ -> nil
               end
             end)

    assert {:ok, %{"status" => "active"}} = Conversations.get_group_conversation(group_id, child)

    SystemsRuntime.Proc.send(
      watch,
      {:task_worker_stopped_timeout, {worker_id, session_id}, version, token}
    )

    assert eventually_value(fn ->
             match?(
               {:ok, %{"status" => "ready_for_review"}},
               Conversations.get_group_conversation(group_id, child)
             )
           end)
  end

  test "a parent Task that ended is told nothing of its child Task",
       %{group_id: group_id, router_id: router_id, worker_id: worker_id} do
    {parent, child_attrs} = worker_parent_task(group_id, router_id, worker_id, "ended-parent")

    assert {:ok, _} =
             ConversationServer.update_group_conversation(group_id, parent, %{
               "status" => "completed"
             })

    {child, _watch, _router_session_id} =
      watched_task_with_worker_result(
        group_id,
        router_id,
        worker_id,
        "ended-parent-child",
        child_attrs,
        false
      )

    assert {:ok, %{"status" => "ready_for_review"}} =
             Conversations.get_group_conversation(group_id, child)

    assert {:ok, messages} =
             Conversations.list_group_conversation_messages(group_id, parent, limit: 20)

    refute Enum.any?(
             messages,
             &(get_in(&1, ["metadata", "message_type"]) == "child_task_report")
           )
  end

  test "a child Task whose Worker stops without a result after the reminder tells its parent's Worker, not the Router",
       %{group_id: group_id, router_id: router_id, worker_id: worker_id} do
    {parent, child_attrs} = worker_parent_task(group_id, router_id, worker_id, "stopped-parent")

    {child, session_id, watch} =
      start_watched_plain_task(
        group_id,
        router_id,
        worker_id,
        "stopped-child",
        false,
        child_attrs
      )

    stop = fn at ->
      version = Integer.to_string(at)
      TaskSessionActivity.set(worker_id, session_id, "stopped", at)
      TaskSessionActivity.notify(worker_id, session_id)

      assert {:scheduled, ^version, :stopped, nil, _timer, token} =
               eventually_value(fn -> watch_stop(watch, {worker_id, session_id}) end)

      SystemsRuntime.Proc.send(
        watch,
        {:task_worker_stopped_timeout, {worker_id, session_id}, version, token}
      )
    end

    stopped_at = SystemsClock.system_time(:millisecond)
    stop.(stopped_at)
    settle_receive({:captured_agent_delivery, ^worker_id, nudge, _opts})
    assert nudge.content =~ "publish exactly one result Message"

    TaskSessionActivity.set(worker_id, session_id, "active", stopped_at + 500)
    TaskSessionActivity.notify(worker_id, session_id)
    assert eventually_value(fn -> watch_stop(watch, {worker_id, session_id}) == nil end)
    stop.(stopped_at + 1_000)

    settle_receive({:captured_agent_delivery, ^worker_id, report, _opts})
    assert report.content =~ "stopped without a result (stopped_after_reminder)"
    settle_refute_receive({:captured_agent_delivery, ^router_id, _, _}, 100)

    assert {:ok, messages} =
             Conversations.list_group_conversation_messages(group_id, parent, limit: 20)

    assert [%{"metadata" => %{"child_task_conversation_id" => ^child}}] =
             Enum.filter(
               messages,
               &(get_in(&1, ["metadata", "message_type"]) == "child_task_report")
             )

    assert {:ok, %{"status" => "active"}} = Conversations.get_group_conversation(group_id, child)
  end

  test "a child Task whose Worker billing refuses again counts the interruption once",
       %{group_id: group_id, router_id: router_id, worker_id: worker_id} do
    {parent, child_attrs} = worker_parent_task(group_id, router_id, worker_id, "blocked-parent")

    {_child, session_id, watch} =
      start_watched_plain_task(
        group_id,
        router_id,
        worker_id,
        "blocked-child",
        false,
        child_attrs
      )

    attach_interrupted()

    # The child Task records nothing of its report to the parent, so each
    # stop is decided anew: only the first appends, and only it counts.
    fail = fn at ->
      version = Integer.to_string(at)

      TaskSessionActivity.set(
        worker_id,
        session_id,
        "error",
        at,
        "insufficient_credits",
        nil,
        "error: not enough credits; add credits and try again"
      )

      TaskSessionActivity.notify(worker_id, session_id)

      assert {:scheduled, ^version, :error, "insufficient_credits", _timer, token} =
               eventually_value(fn -> watch_stop(watch, {worker_id, session_id}) end)

      SystemsRuntime.Proc.send(
        watch,
        {:task_worker_stopped_timeout, {worker_id, session_id}, version, token}
      )

      assert eventually_value(fn ->
               match?({:acted, ^version, _, _, _, _}, watch_stop(watch, {worker_id, session_id}))
             end)
    end

    failed_at = SystemsClock.system_time(:millisecond)
    fail.(failed_at)
    settle_receive({:captured_agent_delivery, ^worker_id, report, _opts})
    assert report.content =~ "insufficient_credits"
    settle_receive({:interrupted, %{kind: :worker, reason: :runtime_blocked}})

    TaskSessionActivity.set(worker_id, session_id, "active", failed_at + 500)
    TaskSessionActivity.notify(worker_id, session_id)
    assert eventually_value(fn -> watch_stop(watch, {worker_id, session_id}) == nil end)
    fail.(failed_at + 1_000)
    refute_received {:interrupted, _}

    assert {:ok, messages} =
             Conversations.list_group_conversation_messages(group_id, parent, limit: 20)

    assert [_one_report] =
             Enum.filter(
               messages,
               &(get_in(&1, ["metadata", "message_type"]) == "child_task_report")
             )
  end

  test "TaskWorkerWatch leaves a Loop Task's results to its running Loop and reviews them once it stopped",
       %{group_id: group_id, router_id: router_id, worker_id: worker_id} do
    SalixIM.TestSupport.TaskLoops.install(
      {:all, %{"status" => "active", "trigger" => %{"every_minutes" => 60}}}
    )

    # Each result of a Loop Task is one run: while its Loop runs, the Router is
    # not asked to decide the status after it.
    {_conversation_id, watch, _router_session_id} =
      watched_task_with_worker_result(
        group_id,
        router_id,
        worker_id,
        "loop-task-review",
        %{"loop" => %{"cadence" => %{"every_minutes" => 60}}}
      )

    assert :sys.get_state(watch, :infinity).review == nil

    # The Loop stopped on its own: the Worker's next stop is reviewed as in
    # any Task.
    SalixIM.TestSupport.TaskLoops.put_views(
      {:all,
       %{"status" => "paused", "paused_by" => "budget", "trigger" => %{"every_minutes" => 60}}}
    )

    session_id = watch_worker_session_id(watch, worker_id)
    assert is_binary(session_id)
    stopped_at = SystemsClock.system_time(:millisecond) + 5_000
    version = Integer.to_string(stopped_at)
    TaskSessionActivity.set(worker_id, session_id, "stopped", stopped_at)
    TaskSessionActivity.notify(worker_id, session_id)

    assert {:scheduled, ^version, :stopped, nil, _timer, token} =
             eventually_value(fn -> watch_stop(watch, {worker_id, session_id}) end)

    SystemsRuntime.Proc.send(
      watch,
      {:task_worker_stopped_timeout, {worker_id, session_id}, version, token}
    )

    assert %{phase: :waiting} =
             eventually_value(fn -> :sys.get_state(watch, :infinity).review end)
  end

  # Production, 2026-12-16: a Worker published its result, the Router sent a
  # follow-up, and the Worker settled it with end_turn(outcome: "done",
  # no_reply: true). The watch reminded the Worker to publish a result it had
  # already published, 60 s later, in 19 of 26 such reminders.
  test "TaskWorkerWatch asks the Router for the status when the Worker settles its follow-up silently",
       %{group_id: group_id, router_id: router_id, worker_id: worker_id} do
    {conversation_id, watch, router_session_id} =
      watched_task_with_worker_result(group_id, router_id, worker_id, "router-follow-up")

    assert %{phase: :waiting, result_seq: result_seq} = :sys.get_state(watch, :infinity).review

    assert {:ok, follow_up} =
             ConversationServer.append_group_conversation_agent_message(
               group_id,
               conversation_id,
               router_id,
               %{"content" => "Thanks, looks good.", "client_request_id" => "router-follow-up-1"}
             )

    settle_receive({:captured_agent_delivery, ^worker_id, _follow_up, opts})
    source = opts[:source_message_id]
    session_id = watch_worker_session_id(watch, worker_id)
    assert is_binary(session_id)

    # The Worker's Round reports the accepted silent end_turn for this activation.
    follow_up_seq = follow_up["seq"]

    assert {:ok, ^follow_up_seq} =
             quiet_loop_run(group_id, conversation_id, worker_id, session_id, [source])

    stopped_at = SystemsClock.system_time(:millisecond) + 5_000
    version = Integer.to_string(stopped_at)
    TaskSessionActivity.set(worker_id, session_id, "stopped", stopped_at)
    TaskSessionActivity.notify(worker_id, session_id)

    assert {:scheduled, ^version, :stopped, nil, _timer, token} =
             eventually_value(fn -> watch_stop(watch, {worker_id, session_id}) end)

    SystemsRuntime.Proc.send(
      watch,
      {:task_worker_stopped_timeout, {worker_id, session_id}, version, token}
    )

    assert eventually_value(fn ->
             match?({:acted, ^version, _, _, _, _}, watch_stop(watch, {worker_id, session_id}))
           end)

    # No reminder to the Worker: the Router decides the status of its result.
    settle_refute_receive({:captured_agent_delivery, ^worker_id, _, _}, 100)
    assert %{result_seq: ^result_seq} = :sys.get_state(watch, :infinity).review

    router_stopped = SystemsClock.system_time(:millisecond) + 6_000
    router_version = Integer.to_string(router_stopped)
    TaskSessionActivity.set(router_id, router_session_id, "stopped", router_stopped)
    TaskSessionActivity.notify(router_id, router_session_id)

    assert %{phase: {:scheduled, ^router_version, _timer, review_token}} =
             eventually_value(fn -> :sys.get_state(watch, :infinity).review end)

    SystemsRuntime.Proc.send(
      watch,
      {:task_status_pending_timeout, {router_id, router_session_id}, router_version, review_token}
    )

    settle_receive({:captured_agent_delivery, ^router_id, notice, _opts})
    assert notice.content =~ "Decide its status now"
    assert watch_message_types(group_id, conversation_id) == ["task_status_pending"]

    # Only the Worker the follow-up was given to may settle it: the same
    # Message under another participant's source records nothing.
    router_pid = task_worker_participant_id(group_id, conversation_id, router_id)

    {:ok, foreign_source} =
      SalixIM.ConversationSourceIdentity.encode(
        conversation_id,
        follow_up["message_id"],
        router_pid
      )

    assert {:error, :not_quiet} =
             quiet_loop_run(group_id, conversation_id, worker_id, session_id, [foreign_source])
  end

  test "TaskWorkerWatch still reminds a Worker that settles a mail follow-up silently",
       %{group_id: group_id, router_id: router_id, worker_id: worker_id} do
    {conversation_id, watch, _router_session_id} =
      watched_task_with_worker_result(group_id, router_id, worker_id, "mail-follow-up")

    assert {:ok, _} =
             ConversationServer.link_task_mail(group_id, conversation_id, router_id, %{
               "connection_id" => "conn-mail-follow-up",
               "thread_id" => "thread-mail-follow-up",
               "message_id" => "msg-mail-follow-up",
               "url" => "https://mail.example.test/thread-mail-follow-up"
             })

    # Salix writes this prompt under the Router's name: it asks for a new result.
    assert {:ok, %{"seq" => _}} =
             ConversationServer.deliver_task_mail_followup(
               group_id,
               conversation_id,
               router_id,
               %{
                 "account_id" => "conn-mail-follow-up",
                 "thread_id" => "thread-mail-follow-up",
                 "source_url" => "https://mail.example.test/thread-mail-follow-up"
               },
               "mail-follow-up-1"
             )

    settle_receive({:captured_agent_delivery, ^worker_id, _follow_up, opts})
    source = opts[:source_message_id]
    session_id = watch_worker_session_id(watch, worker_id)

    assert {:error, :not_quiet} =
             quiet_loop_run(group_id, conversation_id, worker_id, session_id, [source])

    stopped_at = SystemsClock.system_time(:millisecond) + 5_000
    version = Integer.to_string(stopped_at)
    TaskSessionActivity.set(worker_id, session_id, "stopped", stopped_at)
    TaskSessionActivity.notify(worker_id, session_id)

    assert {:scheduled, ^version, :stopped, nil, _timer, token} =
             eventually_value(fn -> watch_stop(watch, {worker_id, session_id}) end)

    SystemsRuntime.Proc.send(
      watch,
      {:task_worker_stopped_timeout, {worker_id, session_id}, version, token}
    )

    settle_receive({:captured_agent_delivery, ^worker_id, _nudge, _opts})
    assert watch_message_types(group_id, conversation_id) == ["task_worker_nudge"]
  end

  test "TaskWorkerWatch does not remind a running Loop's Worker after a Router note in the Task",
       %{group_id: group_id, router_id: router_id, worker_id: worker_id} do
    SalixIM.TestSupport.TaskLoops.install(
      {:all, %{"status" => "active", "trigger" => %{"every_minutes" => 1440}}}
    )

    assert {:ok, %{"conversation_id" => parent_id}} =
             SalixIM.ConversationInput.create_group_conversation(group_id, %{
               "kind" => "user_chat",
               "title" => "Home",
               "owner_user_id" => "owner-user-1"
             })

    {conversation_id, watch, _router_session_id} =
      watched_task_with_worker_result(
        group_id,
        router_id,
        worker_id,
        "loop-task-router-note",
        %{
          "loop" => %{"cadence" => %{"every_minutes" => 1440}},
          "source_refs" => %{"parent_conversation_id" => parent_id}
        }
      )

    # After a run's result the Router leaves a note in the Task. It reaches the
    # Worker, which has nothing to answer and stops.
    assert {:ok, _note} =
             ConversationServer.append_group_conversation_agent_message(
               group_id,
               conversation_id,
               router_id,
               %{"content" => "Forwarded to Home.", "client_request_id" => "router-note"}
             )

    settle_receive({:captured_agent_delivery, ^worker_id, _note, _opts})
    session_id = watch_worker_session_id(watch, worker_id)
    assert is_binary(session_id)
    stopped_at = SystemsClock.system_time(:millisecond) + 5_000
    version = Integer.to_string(stopped_at)
    TaskSessionActivity.set(worker_id, session_id, "stopped", stopped_at)
    TaskSessionActivity.notify(worker_id, session_id)

    assert {:scheduled, ^version, :stopped, nil, _timer, token} =
             eventually_value(fn -> watch_stop(watch, {worker_id, session_id}) end)

    SystemsRuntime.Proc.send(
      watch,
      {:task_worker_stopped_timeout, {worker_id, session_id}, version, token}
    )

    assert eventually_value(fn ->
             match?({:acted, ^version, _, _, _, _}, watch_stop(watch, {worker_id, session_id}))
           end)

    settle_refute_receive({:captured_agent_delivery, _, _, _}, 100)

    assert {:ok, messages} =
             Conversations.list_group_conversation_messages(group_id, conversation_id, limit: 20)

    refute Enum.any?(messages, &(&1["actor_type"] == "system"))

    # A person's question is the Worker's to answer, Loop or not.
    assert {:ok, _question} =
             ConversationServer.append_group_conversation_message(group_id, conversation_id, %{
               "actor_type" => "user",
               "user_id" => "owner-user-1",
               "content" => "Why is today's data missing?",
               "client_request_id" => "loop-task-person-question"
             })

    settle_receive({:captured_agent_delivery, ^worker_id, _question, _opts})
    stopped_again = stopped_at + 5_000
    version_again = Integer.to_string(stopped_again)
    TaskSessionActivity.set(worker_id, session_id, "stopped", stopped_again)
    TaskSessionActivity.notify(worker_id, session_id)

    assert {:scheduled, ^version_again, :stopped, nil, _timer, token_again} =
             eventually_value(fn -> watch_stop(watch, {worker_id, session_id}) end)

    SystemsRuntime.Proc.send(
      watch,
      {:task_worker_stopped_timeout, {worker_id, session_id}, version_again, token_again}
    )

    settle_receive({:captured_agent_delivery, ^worker_id, nudge, _opts})
    assert nudge.content =~ "publish exactly one result Message"
  end

  test "TaskWorkerWatch leaves a Loop run that its Worker settled silently, also after a restart",
       %{group_id: group_id, router_id: router_id, worker_id: worker_id} do
    {conversation_id, watch, session_id} =
      quiet_loop_task(group_id, router_id, worker_id, "quiet")

    source = quiet_loop_wake!(group_id, conversation_id, worker_id, session_id, "run-1")

    # The Worker checked, found nothing to report and ended its turn with
    # end_turn(outcome: "done", no_reply: true).
    worker_pid = task_worker_participant_id(group_id, conversation_id, worker_id)
    wake_seq = loop_wake_seq(group_id, conversation_id, source)

    assert {:ok, ^wake_seq} =
             quiet_loop_run(group_id, conversation_id, worker_id, session_id, [source])

    assert {:ok, %{"metadata" => %{"task_loop_quiet" => %{^worker_pid => ^wake_seq}}}} =
             Conversations.get_group_conversation(group_id, conversation_id)

    stopped_at = SystemsClock.system_time(:millisecond)
    version = Integer.to_string(stopped_at)
    TaskSessionActivity.set(worker_id, session_id, "stopped", stopped_at)
    TaskSessionActivity.notify(worker_id, session_id)

    assert {:scheduled, ^version, :stopped, nil, _timer, _token} =
             eventually_value(fn -> watch_stop(watch, {worker_id, session_id}) end)

    # The grace passes: no reminder to the Worker and nothing to the Router.
    settle_after(SalixIM.TaskWorkerWatch.grace_ms() + 1)

    assert eventually_value(fn ->
             match?({:acted, ^version, _, _, _, _}, watch_stop(watch, {worker_id, session_id}))
           end)

    settle_refute_receive({:captured_agent_delivery, ^router_id, _, _}, 100)
    assert watch_message_types(group_id, conversation_id) == []

    # A restarted owner decides from the Task alone and still sends nothing.
    :ok = SalixIM.ConversationFleet.stop(group_id, conversation_id)
    assert {:ok, owner} = ConversationPlacement.ensure_started(group_id, conversation_id)
    assert {:ok, restarted} = SalixIM.ConversationActor.task_worker_watch(owner)
    refute restarted == watch
    assert eventually_value(fn -> watch_stop(restarted, {worker_id, session_id}) end)
    settle_after(SalixIM.TaskWorkerWatch.grace_ms() + 1)

    assert eventually_value(fn ->
             match?(
               {:acted, ^version, _, _, _, _},
               watch_stop(restarted, {worker_id, session_id})
             )
           end)

    settle_refute_receive({:captured_agent_delivery, ^router_id, _, _}, 100)
    assert watch_message_types(group_id, conversation_id) == []
  end

  # A quiet record covers only the wakes up to its `seq`: a later wake that
  # the Worker left unsettled is reminded and then reported as before.
  test "TaskWorkerWatch reminds a Worker that left a Loop run unsettled after a quiet one, then tells the Router",
       %{group_id: group_id, router_id: router_id, worker_id: worker_id} do
    {conversation_id, watch, session_id} =
      quiet_loop_task(group_id, router_id, worker_id, "unsettled")

    first = quiet_loop_wake!(group_id, conversation_id, worker_id, session_id, "run-1")
    first_seq = loop_wake_seq(group_id, conversation_id, first)

    assert {:ok, ^first_seq} =
             quiet_loop_run(group_id, conversation_id, worker_id, session_id, [first])

    second = quiet_loop_wake!(group_id, conversation_id, worker_id, session_id, "run-2")
    assert loop_wake_seq(group_id, conversation_id, second) > first_seq

    # The runtime parked the Worker on its round budget before it settled.
    stopped_at = SystemsClock.system_time(:millisecond)
    version = Integer.to_string(stopped_at)

    TaskSessionActivity.set(
      worker_id,
      session_id,
      "error",
      stopped_at,
      "input_round_budget_parked"
    )

    TaskSessionActivity.notify(worker_id, session_id)

    assert {:scheduled, ^version, :error, "input_round_budget_parked", _timer, _token} =
             eventually_value(fn -> watch_stop(watch, {worker_id, session_id}) end)

    settle_after(SalixIM.TaskWorkerWatch.grace_ms() + 1)
    settle_receive({:captured_agent_delivery, ^worker_id, nudge, _opts})
    assert nudge.content =~ "used its whole round budget"

    # Woken by the reminder, it stops again without a result.
    stop_worker_again!(watch, worker_id, session_id, stopped_at)
    settle_receive({:captured_agent_delivery, ^router_id, notice, _opts})
    assert notice.content =~ "stopped_after_reminder"

    assert watch_message_types(group_id, conversation_id) == [
             "task_worker_nudge",
             "task_worker_stopped"
           ]
  end

  test "TaskWorkerWatch reminds a Worker whose silence also covered a person's Message",
       %{group_id: group_id, router_id: router_id, worker_id: worker_id} do
    {conversation_id, watch, session_id} =
      quiet_loop_task(group_id, router_id, worker_id, "mixed")

    assert {:ok, _question} =
             ConversationServer.append_group_conversation_message(group_id, conversation_id, %{
               "actor_type" => "user",
               "user_id" => "owner-user-1",
               "content" => "Why is today's data missing?",
               "client_request_id" => "quiet-loop-person-question"
             })

    settle_receive({:captured_agent_delivery, ^worker_id, _question, question_opts})
    question_source = question_opts[:source_message_id]
    assert is_binary(question_source)
    source = quiet_loop_wake!(group_id, conversation_id, worker_id, session_id, "run-1")

    # An activation that held the person's Message as well settles nothing.
    assert {:error, :not_quiet} =
             quiet_loop_run(group_id, conversation_id, worker_id, session_id, [
               source,
               question_source
             ])

    # A later activation of the wake alone records it, but the person's
    # Message before it still owes a result.
    assert {:ok, _seq} =
             quiet_loop_run(group_id, conversation_id, worker_id, session_id, [source])

    stopped_at = SystemsClock.system_time(:millisecond)
    version = Integer.to_string(stopped_at)
    TaskSessionActivity.set(worker_id, session_id, "stopped", stopped_at)
    TaskSessionActivity.notify(worker_id, session_id)

    assert {:scheduled, ^version, :stopped, nil, _timer, _token} =
             eventually_value(fn -> watch_stop(watch, {worker_id, session_id}) end)

    settle_after(SalixIM.TaskWorkerWatch.grace_ms() + 1)
    settle_receive({:captured_agent_delivery, ^worker_id, nudge, _opts})
    assert nudge.content =~ "Do not stay silent."

    # It stops again: the Router hears of the person's Message once.
    stop_worker_again!(watch, worker_id, session_id, stopped_at)

    assert watch_message_types(group_id, conversation_id) == [
             "task_worker_nudge",
             "task_worker_stopped"
           ]

    # The Router was told, so that Message no longer keeps later quiet runs
    # from settling: the next run settled silently sends nothing more.
    later = quiet_loop_wake!(group_id, conversation_id, worker_id, session_id, "run-2")
    assert {:ok, _seq} = quiet_loop_run(group_id, conversation_id, worker_id, session_id, [later])
    stopped_later = SystemsClock.system_time(:millisecond)
    later_version = Integer.to_string(stopped_later)
    TaskSessionActivity.set(worker_id, session_id, "active", stopped_later - 1)
    TaskSessionActivity.notify(worker_id, session_id)
    assert eventually_value(fn -> watch_stop(watch, {worker_id, session_id}) == nil end)
    TaskSessionActivity.set(worker_id, session_id, "stopped", stopped_later)
    TaskSessionActivity.notify(worker_id, session_id)

    assert {:scheduled, ^later_version, :stopped, nil, _timer, _token} =
             eventually_value(fn -> watch_stop(watch, {worker_id, session_id}) end)

    settle_after(SalixIM.TaskWorkerWatch.grace_ms() + 1)

    assert eventually_value(fn ->
             match?(
               {:acted, ^later_version, _, _, _, _},
               watch_stop(watch, {worker_id, session_id})
             )
           end)

    settle_refute_receive({:captured_agent_delivery, ^worker_id, _, _}, 100)

    assert watch_message_types(group_id, conversation_id) == [
             "task_worker_nudge",
             "task_worker_stopped"
           ]

    # A lifecycle notice of the Loop is the Worker's to report in the Task.
    lifecycle =
      quiet_loop_wake!(group_id, conversation_id, worker_id, session_id, "lifecycle:failed")

    assert {:error, :not_quiet} =
             quiet_loop_run(group_id, conversation_id, worker_id, session_id, [lifecycle])
  end

  test "TaskWorkerWatch tells the Router at once when billing refuses the Worker", %{
    group_id: group_id,
    router_id: router_id,
    worker_id: worker_id
  } do
    {conversation_id, session_id, watch} =
      start_watched_plain_task(group_id, router_id, worker_id, "task-worker-watch-billing")

    attach_interrupted()

    failed_at = SystemsClock.system_time(:millisecond)
    version = Integer.to_string(failed_at)

    TaskSessionActivity.set(
      worker_id,
      session_id,
      "error",
      failed_at,
      "insufficient_credits",
      nil,
      "error: not enough credits; add credits and try again"
    )

    TaskSessionActivity.notify(worker_id, session_id)

    assert {:scheduled, ^version, :error, "insufficient_credits", _timer, token} =
             eventually_value(fn -> watch_stop(watch, {worker_id, session_id}) end)

    SystemsRuntime.Proc.send(
      watch,
      {:task_worker_stopped_timeout, {worker_id, session_id}, version, token}
    )

    settle_receive({:captured_agent_delivery, ^router_id, notice, _opts})
    assert notice.content =~ "blocked by billing (insufficient_credits)"
    assert notice.content =~ "add credits"
    assert notice.content =~ "not a platform outage"
    settle_refute_receive({:captured_agent_delivery, ^worker_id, _, _}, 100)
    settle_receive({:interrupted, %{kind: :worker, reason: :runtime_blocked}})
    refute_received {:interrupted, _}

    assert {:ok, messages} =
             Conversations.list_group_conversation_messages(group_id, conversation_id, limit: 20)

    refute Enum.any?(
             messages,
             &(get_in(&1, ["metadata", "message_type"]) == "task_worker_nudge")
           )

    assert [notice_message] =
             Enum.filter(
               messages,
               &(get_in(&1, ["metadata", "message_type"]) == "task_worker_stopped")
             )

    assert get_in(notice_message, ["metadata", "task_worker_watch", "issue"]) ==
             "insufficient_credits"
  end

  test "TaskWorkerWatch nudges instead of failing when subscription_authentication_required recovered during grace",
       %{
         group_id: group_id,
         router_id: router_id,
         worker_id: worker_id
       } do
    defmodule RecoveredSubSessionActivity do
      @behaviour SalixIM.Ports.SessionActivity

      @impl true
      def get(agent_id, session_id), do: TaskSessionActivity.get(agent_id, session_id)

      @impl true
      def subscribe(agent_id, session_id), do: TaskSessionActivity.subscribe(agent_id, session_id)

      @impl true
      def unsubscribe(agent_id, session_id),
        do: TaskSessionActivity.unsubscribe(agent_id, session_id)

      @impl true
      def subscription_auth_recovered?(
            _agent_id,
            %{"issue" => "subscription_authentication_required"}
          ),
          do: true

      def subscription_auth_recovered?(_agent_id, _activity), do: false
    end

    {conversation_id, session_id, watch} =
      start_watched_plain_task(group_id, router_id, worker_id, "task-worker-watch-sub-recovered")

    SystemsRuntime.put_env(:salix_im, :session_activity_mod, RecoveredSubSessionActivity)

    failed_at = SystemsClock.system_time(:millisecond)
    version = Integer.to_string(failed_at)

    TaskSessionActivity.set(
      worker_id,
      session_id,
      "error",
      failed_at,
      "subscription_authentication_required",
      nil,
      "error: the model subscription needs reauthorization in Settings > Model & API"
    )

    TaskSessionActivity.notify(worker_id, session_id)

    assert {:scheduled, ^version, :error, "subscription_authentication_required", _timer, token} =
             eventually_value(fn -> watch_stop(watch, {worker_id, session_id}) end)

    SystemsRuntime.Proc.send(
      watch,
      {:task_worker_stopped_timeout, {worker_id, session_id}, version, token}
    )

    settle_receive({:captured_agent_delivery, ^worker_id, nudge, _opts})
    assert nudge.content =~ "Continue the work"
    settle_refute_receive({:captured_agent_delivery, ^router_id, _, _}, 100)

    assert {:ok, messages} =
             Conversations.list_group_conversation_messages(group_id, conversation_id, limit: 20)

    assert Enum.any?(
             messages,
             &(get_in(&1, ["metadata", "message_type"]) == "task_worker_nudge")
           )

    refute Enum.any?(
             messages,
             &(get_in(&1, ["metadata", "message_type"]) == "task_worker_stopped")
           )
  end

  test "TaskWorkerWatch keeps a running Loop Task active on billing blocks and notes ended Loops on status_pending",
       %{
         group_id: group_id,
         router_id: router_id,
         worker_id: worker_id
       } do
    SalixIM.TestSupport.TaskLoops.install(
      {:all,
       %{
         "status" => "active",
         "trigger" => %{"cron" => "0 8 * * *", "timezone" => "Asia/Singapore"}
       }}
    )

    {conversation_id, session_id, watch} =
      start_watched_plain_task(group_id, router_id, worker_id, "loop-task-watch-billing")

    failed_at = SystemsClock.system_time(:millisecond)
    version = Integer.to_string(failed_at)

    TaskSessionActivity.set(
      worker_id,
      session_id,
      "error",
      failed_at,
      "insufficient_credits",
      nil,
      "error: not enough credits"
    )

    TaskSessionActivity.notify(worker_id, session_id)

    assert {:scheduled, ^version, :error, "insufficient_credits", _timer, token} =
             eventually_value(fn -> watch_stop(watch, {worker_id, session_id}) end)

    SystemsRuntime.Proc.send(
      watch,
      {:task_worker_stopped_timeout, {worker_id, session_id}, version, token}
    )

    settle_receive({:captured_agent_delivery, ^router_id, notice, _opts})

    assert notice.content =~ "insufficient_credits"
    assert notice.content =~ "stays scheduled"
    refute notice.content =~ "use im_api.internal.update_conversation to mark it failed."

    # Once the Loop has ended, a later Worker result triggers status_pending
    # stating that the Loop ended and pointing to task.update to restore automation.
    SalixIM.TestSupport.TaskLoops.put_views(
      {:all,
       %{
         "status" => "ended",
         "ended_reason" => "failed",
         "trigger" => %{"cron" => "0 8 * * *", "timezone" => "Asia/Singapore"}
       }}
    )

    assert {:ok, %{"message_id" => _}} =
             ConversationServer.append_group_conversation_agent_message(
               group_id,
               conversation_id,
               worker_id,
               %{"content" => "Retry report delivered.", "client_request_id" => "loop-retry-res"}
             )

    settle_receive({:captured_agent_delivery, ^router_id, _result, _opts})
    stopped_at = failed_at + 5_000
    w_version = Integer.to_string(stopped_at)
    TaskSessionActivity.set(worker_id, session_id, "stopped", stopped_at)
    TaskSessionActivity.notify(worker_id, session_id)

    assert {:scheduled, ^w_version, :stopped, nil, _timer, w_token} =
             eventually_value(fn -> watch_stop(watch, {worker_id, session_id}) end)

    SystemsRuntime.Proc.send(
      watch,
      {:task_worker_stopped_timeout, {worker_id, session_id}, w_version, w_token}
    )

    assert %{phase: :waiting} =
             eventually_value(fn -> :sys.get_state(watch, :infinity).review end)

    {:ok, %{"participants" => participants}} =
      Conversations.list_group_conversation_participants(group_id, conversation_id)

    router_session_id =
      Enum.find(participants, &(&1["agent_id"] == router_id))["payload"]["session_id"]

    r_stopped = stopped_at + 2_000
    r_version = Integer.to_string(r_stopped)
    TaskSessionActivity.set(router_id, router_session_id, "stopped", r_stopped)
    TaskSessionActivity.notify(router_id, router_session_id)

    assert %{phase: {:scheduled, ^r_version, _timer, r_token}} =
             eventually_value(fn -> :sys.get_state(watch, :infinity).review end)

    SystemsRuntime.Proc.send(
      watch,
      {:task_status_pending_timeout, {router_id, router_session_id}, r_version, r_token}
    )

    settle_receive({:captured_agent_delivery, ^router_id, status_notice, _opts})
    assert status_notice.content =~ "ended (failed)"
    assert status_notice.content =~ "im_api.internal.task.update"
  end

  test "TaskWorkerWatch warns that a pending Loop was never created when billing blocks setup",
       %{
         group_id: group_id,
         router_id: router_id,
         worker_id: worker_id
       } do
    SalixIM.TestSupport.TaskLoops.install(
      {:all,
       %{
         "status" => "pending",
         "trigger" => %{"cron" => "0 8 * * *", "timezone" => "Asia/Singapore"}
       }}
    )

    {_conversation_id, session_id, watch} =
      start_watched_plain_task(group_id, router_id, worker_id, "pending-loop-watch-billing")

    failed_at = SystemsClock.system_time(:millisecond)
    version = Integer.to_string(failed_at)

    TaskSessionActivity.set(
      worker_id,
      session_id,
      "error",
      failed_at,
      "insufficient_credits",
      nil,
      "error: not enough credits"
    )

    TaskSessionActivity.notify(worker_id, session_id)

    assert {:scheduled, ^version, :error, "insufficient_credits", _timer, token} =
             eventually_value(fn -> watch_stop(watch, {worker_id, session_id}) end)

    SystemsRuntime.Proc.send(
      watch,
      {:task_worker_stopped_timeout, {worker_id, session_id}, version, token}
    )

    settle_receive({:captured_agent_delivery, ^router_id, notice, _opts})

    assert notice.content =~ "insufficient_credits"
    assert notice.content =~ "still pending (never created)"
    assert notice.content =~ "im_api.internal.send_message"
    refute notice.content =~ "stays scheduled"
  end

  @tag :task_archive
  test "a Task's latest run starts when it becomes active, and only then", %{
    group_id: group_id,
    router_id: router_id,
    worker_id: worker_id
  } do
    assert {:ok, %{"conversation_id" => id}} =
             create_task_conversation(group_id, router_id, worker_id, %{
               "title" => "Run start",
               "content" => "work",
               "client_request_id" => "run-start"
             })

    assert {:ok, %{"run_started_at" => first}} =
             Conversations.get_group_conversation(group_id, id)

    assert is_integer(first) and first > 0

    # A rename, a review and its acceptance start no run.
    assert {:ok, %{"run_started_at" => ^first}} =
             ConversationServer.update_group_conversation(group_id, id, %{"title" => "Renamed"})

    assert {:ok, %{"run_started_at" => ^first, "updated_at" => review_version}} =
             ConversationServer.update_group_conversation(group_id, id, %{
               "status" => "ready_for_review"
             })

    assert {:ok, %{"run_ended_seq" => ended_seq}} =
             Conversations.get_group_conversation(group_id, id)

    assert is_integer(ended_seq) and ended_seq >= 1

    assert {:ok,
            %{"status" => "completed", "run_started_at" => ^first, "run_ended_seq" => ^ended_seq}} =
             ConversationServer.accept_task_review(group_id, id, review_version)

    # Running again does.
    SystemsClock.sleep(2)

    assert {:ok, %{"run_started_at" => again, "run_ended_seq" => ^ended_seq}} =
             ConversationServer.update_group_conversation(group_id, id, %{"status" => "active"})

    assert again > first

    assert {:ok, %{"run_started_at" => ^again}} =
             ConversationServer.update_group_conversation(group_id, id, %{
               "title" => "Still running"
             })
  end

  test "a Task carries the text of its latest Agent Message, the Router's or the Worker's", %{
    group_id: group_id,
    router_id: router_id,
    worker_id: worker_id
  } do
    # A person's Task: its owner may write in it.
    assert {:ok, %{"conversation_id" => parent_id}} =
             SalixIM.ConversationInput.create_group_conversation(group_id, %{
               "kind" => "user_chat",
               "title" => "Home",
               "owner_user_id" => "owner-user-1"
             })

    assert {:ok, %{"conversation_id" => id}} =
             create_task_conversation(group_id, router_id, worker_id, %{
               "title" => "Plans",
               "content" => "Compare the three plans.",
               "client_request_id" => "latest-text",
               "source_refs" => %{"parent_conversation_id" => parent_id}
             })

    assert {:ok, %{"latest_agent_text" => "Compare the three plans."}} =
             Conversations.get_group_conversation(group_id, id)

    assert {:ok, _reply} =
             append_task_result_message(
               group_id,
               id,
               worker_id,
               "latest-text-reply",
               "## Result\n\n**Team** is the [cheapest](https://example.com/plans), see `plan_price`.\n" <>
                 "```comma:state\n{\"hidden\": true}\n```\n[[comma-protocol]]\nmodel-only tail"
             )

    assert {:ok, %{"data" => listed}} =
             Conversations.list_group_conversations(group_id, limit: 20)

    assert %{"latest_agent_text" => "Result Team is the cheapest, see plan_price."} =
             Enum.find(listed, &(&1["conversation_id"] == id))

    # A Message without text keeps the text before it, and a person's Message is not Agent text.
    assert {:ok, _milestone} =
             append_task_result_message(group_id, id, worker_id, "latest-text-milestone", [
               %{"type" => "milestone", "title" => "Checked the prices"}
             ])

    assert {:ok, _message} =
             ConversationServer.append_group_conversation_message(group_id, id, %{
               "actor_type" => "user",
               "user_id" => "owner-user-1",
               "content" => "And the yearly price?",
               "client_request_id" => "latest-text-person"
             })

    assert {:ok, %{"latest_agent_text" => "Result Team is the cheapest, see plan_price."}} =
             Conversations.get_group_conversation(group_id, id)

    assert {:ok, _request} =
             append_task_result_message(
               group_id,
               id,
               router_id,
               "latest-text-request",
               "Add the yearly price."
             )

    assert {:ok, %{"latest_agent_text" => "Add the yearly price."}} =
             Conversations.get_group_conversation(group_id, id)
  end

  test "a Task from before Salix kept the latest Agent text shows its Task Feed reply, and keeps it",
       %{
         group_id: group_id,
         router_id: router_id,
         worker_id: worker_id
       } do
    # A person's Task: its owner may write in it.
    assert {:ok, %{"conversation_id" => parent_id}} =
             SalixIM.ConversationInput.create_group_conversation(group_id, %{
               "kind" => "user_chat",
               "title" => "Home",
               "owner_user_id" => "owner-user-1"
             })

    assert {:ok, %{"conversation_id" => id}} =
             create_task_conversation(group_id, router_id, worker_id, %{
               "content" => "Compare the three plans.",
               "client_request_id" => "latest-text-old",
               "source_refs" => %{"parent_conversation_id" => parent_id}
             })

    assert {:ok, _reply} =
             append_task_result_message(group_id, id, worker_id, "latest-text-old-reply", "Done.")

    scope = ConversationPGStore.new(group_id, id)
    assert {:ok, _record, revision} = ConversationPGStore.read(scope)

    assert {:ok, _previous, _updated, _next} =
             ConversationPGStore.update(scope, revision, &Map.delete(&1, "latest_agent_text"))

    assert {:ok, %{"latest_agent_text" => "Done."} = task} =
             Conversations.get_group_conversation(group_id, id)

    refute Map.has_key?(task, "_task_feed_cluster")

    # The person's next Message starts a new Task Feed round. The reply stays.
    assert {:ok, _question} =
             ConversationServer.append_group_conversation_message(group_id, id, %{
               "actor_type" => "user",
               "user_id" => "owner-user-1",
               "content" => "And the yearly price?",
               "client_request_id" => "latest-text-old-question"
             })

    assert {:ok, %{"latest_agent_text" => "Done."}} =
             Conversations.get_group_conversation(group_id, id)
  end

  test "Task archive survives owner restart and rejects stale mutations", %{
    group_id: group_id,
    router_id: router_id,
    worker_id: worker_id
  } do
    assert {:ok, %{"conversation_id" => id}} =
             create_task_conversation(group_id, router_id, worker_id, %{
               "title" => "Archive regression",
               "content" => "work",
               "client_request_id" => "archive-regression"
             })

    assert {:ok, _} =
             ConversationServer.ensure_group_conversation_user_participant(
               group_id,
               id,
               %{"user_id" => "current"}
             )

    assert {:ok, ready} =
             ConversationServer.update_group_conversation(group_id, id, %{
               "status" => "ready_for_review"
             })

    assert {:ok, archived} =
             ConversationServer.set_task_archived(group_id, id, :archive, ready["updated_at"])

    assert archived["status"] == "archived"
    assert archived["archived_from_status"] == "ready_for_review"

    assert {:ok, %{"migrated" => false, "status" => "archived"}} =
             ConversationServer.migrate_legacy_task_status(group_id, id)

    assert {:error, {:conflict, _}} =
             ConversationServer.append_group_conversation_message(group_id, id, %{
               "content" => "new archived instruction",
               "client_request_id" => "archive-new-command"
             })

    assert {:error, {:conflict, _}} =
             ConversationServer.update_group_conversation(group_id, id, %{"status" => "active"})

    assert {:error, {:conflict, _}} =
             ConversationServer.update_group_conversation(group_id, id, %{
               "title" => "hidden edit"
             })

    assert {:error, {:conflict, _}} =
             ConversationServer.accept_task_review(group_id, id, ready["updated_at"])

    assert {:ok, ^archived} =
             ConversationServer.set_task_archived(group_id, id, :archive, ready["updated_at"])

    SalixIM.TestSupport.Fleet.stop_all!()
    assert {:ok, read_back} = Conversations.get_group_conversation(group_id, id)
    assert read_back["archived_from_status"] == "ready_for_review"

    assert {:error, {:conflict, _}} =
             ConversationServer.set_task_archived(group_id, id, :unarchive, ready["updated_at"])

    assert {:ok, restored} =
             ConversationServer.set_task_archived(
               group_id,
               id,
               :unarchive,
               archived["updated_at"]
             )

    assert restored["status"] == "ready_for_review"
    refute Map.has_key?(restored, "archived_from_status")
  end

  test "Conversation owner rejects non-canonical Task statuses without mutating status or version",
       %{
         group_id: group_id,
         router_id: router_id,
         worker_id: worker_id
       } do
    assert {:ok, %{"conversation_id" => id}} =
             create_task_conversation(group_id, router_id, worker_id, %{
               "title" => "Status guard",
               "content" => "work",
               "client_request_id" => "status-guard"
             })

    assert {:ok, completed} =
             ConversationServer.update_group_conversation(group_id, id, %{
               "status" => "completed"
             })

    for bad <- ["archive", "done", "closed"] do
      assert {:error, {:bad_request, message}} =
               ConversationServer.update_group_conversation(group_id, id, %{"status" => bad})

      assert message =~ "im_api.internal.task.archive"
    end

    assert {:error, {:conflict, conflict_msg}} =
             ConversationServer.update_group_conversation(group_id, id, %{"status" => "archived"})

    assert conflict_msg =~ "im_api.internal.task.archive"

    assert {:ok, unchanged} = Conversations.get_group_conversation(group_id, id)
    assert unchanged["status"] == "completed"
    assert unchanged["updated_at"] == completed["updated_at"]
  end

  test "list_group_conversations pushes archive and status filters into SQL pagination", %{
    group_id: group_id,
    router_id: router_id,
    worker_id: worker_id
  } do
    create_task = fn key, status ->
      assert {:ok, %{"conversation_id" => id}} =
               create_task_conversation(group_id, router_id, worker_id, %{
                 "title" => "Filter #{key}",
                 "content" => "work",
                 "client_request_id" => "list-filter-#{key}"
               })

      if status != "active" do
        assert {:ok, updated} =
                 ConversationServer.update_group_conversation(group_id, id, %{
                   "status" => status
                 })

        {id, updated}
      else
        {:ok, current} = Conversations.get_group_conversation(group_id, id)
        {id, current}
      end
    end

    {archived_id, archived_before} = create_task.("archived", "completed")
    SystemsClock.sleep(2)
    {completed_id, _} = create_task.("completed", "completed")
    SystemsClock.sleep(2)
    {active_id, _} = create_task.("active", "active")

    assert {:ok, _} =
             ConversationServer.set_task_archived(
               group_id,
               archived_id,
               :archive,
               archived_before["updated_at"]
             )

    assert {:ok, %{"data" => excluded}} =
             Conversations.list_group_conversations(group_id,
               kind: "agent_task",
               archive: "exclude",
               limit: 10
             )

    excluded_ids = Enum.map(excluded, & &1["conversation_id"])
    assert completed_id in excluded_ids
    assert active_id in excluded_ids
    refute archived_id in excluded_ids

    assert {:ok, %{"data" => [%{"conversation_id" => ^archived_id}], "has_more" => false}} =
             Conversations.list_group_conversations(group_id,
               kind: "agent_task",
               archive: "only",
               limit: 1
             )

    assert {:ok, %{"data" => [%{"conversation_id" => ^completed_id}], "has_more" => false}} =
             Conversations.list_group_conversations(group_id,
               kind: "agent_task",
               status: "completed",
               limit: 10
             )

    assert {:error, {:bad_request, "invalid archive filter"}} =
             Conversations.list_group_conversations(group_id, archive: "bogus")

    assert {:error, {:bad_request, "invalid status filter"}} =
             Conversations.list_group_conversations(group_id, status: "archive")
  end

  test "a group triage investigation's Task is its Worker's alone: no list or read shows it to the Router",
       %{group_id: group_id, router_id: router_id, worker_id: worker_id} do
    ids =
      for key <- ~w(visible investigation) do
        assert {:ok, %{"conversation_id" => id}} =
                 create_task_conversation(group_id, router_id, worker_id, %{
                   "title" => "Triage #{key}",
                   "content" => "work",
                   "client_request_id" => "triage-visibility-#{key}"
                 })

        SystemsClock.sleep(2)
        id
      end

    [visible_id, investigation_id] = ids

    {:ok, _} =
      ConversationServer.update_group_conversation_metadata_key(
        group_id,
        investigation_id,
        "group_triage",
        %{"provider" => "feishu", "batch_id" => "ltb_visibility"}
      )

    # The newest Task is the investigation: a one-item page skips it and stays exact.
    assert {:ok, %{"data" => [%{"conversation_id" => ^visible_id}], "has_more" => false}} =
             Conversations.list_group_conversations(group_id, kind: "agent_task", limit: 1)

    assert {:ok, %{"tasks" => tasks}} =
             SalixIM.Provider.call_api(router_id, "internal", "internal.task.list", %{
               "connect_id" => "internal",
               "params" => %{}
             })

    refute Enum.any?(tasks, &(&1["task_id"] == investigation_id))

    read = fn agent_id ->
      SalixIM.Provider.call_api(agent_id, "internal", "internal.read_conversation", %{
        "connect_id" => "internal",
        "params" => %{"conversation_id" => investigation_id}
      })
    end

    assert {:error, _not_found} = read.(router_id)
    assert {:ok, %{"conversation_id" => ^investigation_id}} = read.(worker_id)

    # Nor may the Router list its participants or change it.
    for {api, params} <- [
          {"internal.list_conversation_participants", %{"conversation_id" => investigation_id}},
          {"internal.task.dismiss", %{"conversation_id" => investigation_id}},
          {"internal.task.update", %{"conversation_id" => investigation_id, "model" => "x"}}
        ] do
      assert {:error, _closed} =
               SalixIM.Provider.call_api(router_id, "internal", api, %{
                 "connect_id" => "internal",
                 "params" => params
               }),
             api
    end
  end

  test "a user ends a Task by hand, its Agents are told once, and only a human turn reopens it",
       %{group_id: group_id, router_id: router_id, worker_id: worker_id} do
    manual_notices = fn id ->
      {:ok, messages} = Conversations.list_group_conversation_messages(group_id, id, limit: 50)
      Enum.filter(messages, &(get_in(&1, ["metadata", "message_type"]) == "task_manual_status"))
    end

    agent_participant = fn id, agent_id ->
      {:ok, %{"participants" => participants}} =
        Conversations.list_group_conversation_participants(group_id, id)

      Enum.find(participants, &(&1["agent_id"] == agent_id))["participant_id"]
    end

    assert {:ok, %{"conversation_id" => id}} =
             create_task_conversation(group_id, router_id, worker_id, %{
               "title" => "Manual cancel",
               "content" => "work",
               "client_request_id" => "manual-cancel"
             })

    assert {:ok, current} = Conversations.get_group_conversation(group_id, id)
    assert current["status"] == "active"

    assert {:error, {:conflict, _}} =
             ConversationServer.set_task_status(
               group_id,
               id,
               "cancelled",
               current["updated_at"] - 1,
               "user-1"
             )

    assert {:ok, cancelled} =
             ConversationServer.set_task_status(
               group_id,
               id,
               "cancelled",
               current["updated_at"],
               "user-1"
             )

    assert cancelled["status"] == "cancelled"
    assert cancelled["manual_status_change"]["from_status"] == "active"

    notices = manual_notices.(id)
    assert length(notices) == 2

    targets =
      notices
      |> Enum.map(&(&1["delivery_filter"]["participant_ids"] |> List.first()))
      |> MapSet.new()

    assert targets ==
             MapSet.new([agent_participant.(id, router_id), agent_participant.(id, worker_id)])

    assert Enum.all?(notices, &(&1["actor_type"] == "system"))

    # The same version cannot apply twice; the notices stay single.
    assert {:error, {:conflict, _}} =
             ConversationServer.set_task_status(
               group_id,
               id,
               "completed",
               current["updated_at"],
               "user-1"
             )

    assert length(manual_notices.(id)) == 2

    reopen = %{"status" => "active", router_agent_id: router_id}

    ended_at = cancelled["manual_status_change"]["at"]

    for turn_at <- [nil, ended_at] do
      assert {:error, {:forbidden, _}} =
               ConversationServer.update_group_conversation(
                 group_id,
                 id,
                 Map.put(reopen, :router_human_turn_at, turn_at)
               )
    end

    assert {:ok, %{"status" => "active"} = reopened} =
             ConversationServer.update_group_conversation(
               group_id,
               id,
               Map.put(reopen, :router_human_turn_at, ended_at + 1)
             )

    refute Map.has_key?(reopened, "manual_status_change")

    # A review acceptance tells only the Router.
    assert {:ok, ready} =
             ConversationServer.update_group_conversation(group_id, id, %{
               "status" => "ready_for_review"
             })

    assert {:ok, %{"status" => "completed"}} =
             ConversationServer.set_task_status(
               group_id,
               id,
               "completed",
               ready["updated_at"],
               "user-1"
             )

    assert [_, _, accepted] = manual_notices.(id)

    assert accepted["delivery_filter"]["participant_ids"] == [
             agent_participant.(id, router_id)
           ]

    assert accepted["metadata"]["task_manual_status"] == %{
             "status" => "completed",
             "from_status" => "ready_for_review",
             "user_id" => "user-1"
           }
  end

  test "Router cancelling an active Task tells its Worker to stop once, and does not wake an idle ready_for_review Worker",
       %{group_id: group_id, router_id: router_id, worker_id: worker_id} do
    cancel_notices = fn id ->
      {:ok, messages} = Conversations.list_group_conversation_messages(group_id, id, limit: 50)
      Enum.filter(messages, &(get_in(&1, ["metadata", "message_type"]) == "task_cancelled"))
    end

    agent_participant = fn id, agent_id ->
      {:ok, %{"participants" => participants}} =
        Conversations.list_group_conversation_participants(group_id, id)

      Enum.find(participants, &(&1["agent_id"] == agent_id))["participant_id"]
    end

    assert {:ok, %{"conversation_id" => id}} =
             create_task_conversation(group_id, router_id, worker_id, %{
               "title" => "Router cancel active",
               "content" => "work",
               "client_request_id" => "router-cancel-active"
             })

    assert {:ok, %{"status" => "cancelled"}} =
             ConversationServer.update_group_conversation(group_id, id, %{
               "status" => "cancelled",
               router_agent_id: router_id
             })

    assert [notice] = cancel_notices.(id)
    assert notice["actor_type"] == "system"
    assert notice["role_label"] == "runtime"
    assert notice["delivery_filter"]["participant_ids"] == [agent_participant.(id, worker_id)]

    assert notice["metadata"]["task_cancelled"] == %{
             "status" => "cancelled",
             "from_status" => "active"
           }

    # Re-cancelling an already cancelled Task does not append another stop notice.
    assert {:ok, %{"status" => "cancelled"}} =
             ConversationServer.update_group_conversation(group_id, id, %{
               "status" => "cancelled",
               router_agent_id: router_id
             })

    assert length(cancel_notices.(id)) == 1

    # Cancelling an already-finished ready_for_review Task does not wake the idle Worker.
    assert {:ok, %{"conversation_id" => review_id}} =
             create_task_conversation(group_id, router_id, worker_id, %{
               "title" => "Router cancel review",
               "content" => "work",
               "client_request_id" => "router-cancel-review"
             })

    assert {:ok, %{"status" => "ready_for_review"}} =
             ConversationServer.update_group_conversation(group_id, review_id, %{
               "status" => "ready_for_review",
               router_agent_id: router_id
             })

    assert {:ok, %{"status" => "cancelled"}} =
             ConversationServer.update_group_conversation(group_id, review_id, %{
               "status" => "cancelled",
               router_agent_id: router_id
             })

    assert cancel_notices.(review_id) == []
  end

  test "an ordinary Task changes lifecycle only through the Conversation API",
       %{
         tenant_id: tenant_id,
         group_id: group_id,
         router_id: router_id,
         worker_id: worker_id
       } do
    assert {:ok, %{"conversation_id" => conversation_id}} =
             create_task_conversation(
               group_id,
               router_id,
               worker_id,
               %{
                 "title" => "Completion fact",
                 "content" => "build the requested artifact",
                 "client_request_id" => "completion-fact-task"
               }
             )

    assert {:ok, initial} =
             Conversations.get_group_conversation(group_id, conversation_id)

    assert initial["status"] == "active"
    refute Map.has_key?(initial, "task_completion")
    refute Map.has_key?(initial, "task_last_command_seq")

    task_completion = %{
      "outcome" => "succeeded",
      "unexpected" => ["arbitrary", %{"nested" => true}]
    }

    assert {:ok, %{"inserted" => true, "message_id" => legacy_message_id, "seq" => 2}} =
             ConversationServer.append_group_conversation_agent_message(
               group_id,
               conversation_id,
               worker_id,
               %{
                 "content" => "ordinary Message with inert historical metadata",
                 "client_request_id" => "legacy-task-completion",
                 "metadata" => %{"task_completion" => task_completion},
                 "delivery_filter" => %{"participant_ids" => []}
               }
             )

    assert {:ok, after_legacy_message} =
             Conversations.get_group_conversation(group_id, conversation_id)

    assert after_legacy_message["status"] == "active"
    refute Map.has_key?(after_legacy_message, "task_completion")
    refute Map.has_key?(after_legacy_message, "task_last_command_seq")

    assert {:ok, legacy_message} =
             Conversations.get_group_conversation_message(
               group_id,
               conversation_id,
               legacy_message_id
             )

    assert legacy_message["metadata"]["task_completion"] == task_completion

    result_attrs = %{
      "content" => "The artifact is ready.",
      "client_request_id" => "worker-result",
      "delivery_filter" => %{"participant_ids" => []}
    }

    assert {:ok, %{"inserted" => true, "message_id" => result_message_id, "seq" => 3}} =
             ConversationServer.append_group_conversation_agent_message(
               group_id,
               conversation_id,
               worker_id,
               result_attrs
             )

    assert {:ok, after_result} =
             Conversations.get_group_conversation(group_id, conversation_id)

    assert after_result["status"] == "active"
    refute Map.has_key?(after_result, "task_completion")
    refute Map.has_key?(after_result, "task_last_command_seq")

    assert {:ok, %{"status" => "ready_for_review", "updated_at" => review_version}} =
             ConversationServer.update_group_conversation(group_id, conversation_id, %{
               "status" => "ready_for_review"
             })

    assert is_integer(review_version) and review_version > after_result["updated_at"]

    assert {:error, {:conflict, "Task review changed"}} =
             ConversationServer.accept_task_review(group_id, conversation_id, review_version - 1)

    assert {:ok, %{"tail_seq" => 3}} =
             ConversationServer.subscribe_group_conversation(
               group_id,
               conversation_id,
               SystemsRuntime.Proc.self()
             )

    assert {:ok, %{"status" => "completed"}} =
             ConversationServer.accept_task_review(group_id, conversation_id, review_version)

    settle_receive({:conversation_status_changed, ^group_id, ^conversation_id, "completed"})

    assert {:ok, %{"status" => "completed"}} =
             ConversationServer.accept_task_review(group_id, conversation_id, review_version)

    settle_refute_receive(
      {:conversation_status_changed, ^group_id, ^conversation_id, "completed"},
      100
    )

    peer =
      SalixAgent.TestSupport.create_control_agent_in_group!(tenant_id, group_id, %{
        "name" => "Peer context agent",
        "role" => "worker"
      })

    assert {:ok, _peer_participant} =
             SalixIM.ConversationInput.ensure_group_conversation_agent_participant(
               group_id,
               conversation_id,
               %{"agent_id" => peer["agent_id"], "role_label" => "researcher"}
             )

    assert {:ok, %{"inserted" => true, "seq" => 4}} =
             ConversationServer.append_group_conversation_agent_message(
               group_id,
               conversation_id,
               peer["agent_id"],
               %{
                 "content" => "Supporting context, not a new command.",
                 "client_request_id" => "peer-task-context",
                 "delivery_filter" => %{"participant_ids" => []}
               }
             )

    assert {:ok, context_only} =
             Conversations.get_group_conversation(group_id, conversation_id)

    assert context_only["status"] == "completed"

    assert {:ok, %{"inserted" => false, "message_id" => ^result_message_id, "seq" => 3}} =
             ConversationServer.append_group_conversation_agent_message(
               group_id,
               conversation_id,
               worker_id,
               result_attrs
             )

    assert {:ok, %{"inserted" => true, "seq" => 5}} =
             ConversationServer.append_group_conversation_agent_message(
               group_id,
               conversation_id,
               router_id,
               %{
                 "content" => "Please add keyboard controls.",
                 "client_request_id" => "task-follow-up",
                 "delivery_filter" => %{"participant_ids" => []}
               }
             )

    assert {:ok, reopened} =
             Conversations.get_group_conversation(group_id, conversation_id)

    assert reopened["status"] == "completed"
    refute Map.has_key?(reopened, "task_completion")
    refute Map.has_key?(reopened, "task_last_command_seq")

    assert {:ok, %{"status" => "active"}} =
             ConversationServer.update_group_conversation(group_id, conversation_id, %{
               "status" => "active"
             })

    assert {:error, {:conflict, "Task review changed"}} =
             ConversationServer.accept_task_review(group_id, conversation_id, review_version)

    assert {:ok, messages} =
             Conversations.list_group_conversation_messages(
               group_id,
               conversation_id,
               limit: 10
             )

    assert Enum.map(messages, & &1["seq"]) == [1, 2, 3, 4, 5]
  end

  test "trusted ingress task retry rejects different content", %{
    group_id: group_id,
    worker_id: worker_id
  } do
    conversation_id = Ids.new_conversation_id()
    created_at = SystemsClock.system_time(:millisecond)

    assert {:ok, %{"conversation_id" => ^conversation_id}} =
             SalixIM.TaskConversationInput.ensure_with_id(
               group_id,
               conversation_id,
               worker_id,
               %{
                 "title" => "First external task",
                 "command" => "Handle the first external request",
                 "created_at" => created_at
               }
             )

    assert {:ok, %{"conversation_id" => ^conversation_id}} =
             SalixIM.TaskConversationInput.ensure_with_id(
               group_id,
               conversation_id,
               worker_id,
               %{
                 "title" => "First external task",
                 "command" => "Handle the first external request",
                 "created_at" => created_at
               }
             )

    assert {:error, {:conflict, _reason}} =
             SalixIM.TaskConversationInput.ensure_with_id(
               group_id,
               conversation_id,
               worker_id,
               %{
                 "title" => "Different external task",
                 "command" => "Handle a different external request",
                 "created_at" => created_at + 1
               }
             )
  end

  test "trusted ingress task materialization cannot be overwritten by generic update", %{
    group_id: group_id,
    worker_id: worker_id
  } do
    conversation_id = Ids.new_conversation_id()
    created_at = SystemsClock.system_time(:millisecond)

    original = %{
      "title" => "Immutable external task",
      "command" => "Keep the original external command",
      "created_at" => created_at
    }

    assert {:ok, %{"conversation_id" => ^conversation_id}} =
             SalixIM.TaskConversationInput.ensure_with_id(
               group_id,
               conversation_id,
               worker_id,
               original
             )

    assert {:error, {:conflict, _reason}} =
             ConversationServer.update_group_conversation(
               group_id,
               conversation_id,
               %{
                 "task_materialization" => %{
                   "title" => "Replacement task",
                   "command" => "Replace the canonical external command",
                   "created_at" => created_at + 1
                 }
               }
             )

    assert {:ok, %{"task_materialization" => ^original}} =
             Conversations.get_group_conversation(group_id, conversation_id)
  end

  test "router fixed conversation materializes through Router input and admits its committed log",
       %{
         group_id: group_id,
         router_id: router_id,
         router_conversation_id: router_conversation_id,
         router_session_id: router_session_id,
         worker_id: worker_id
       } do
    Repo.query!(
      "DELETE FROM salix_conversations WHERE group_id=$1 AND conversation_id=$2",
      [group_id, router_conversation_id]
    )

    assert {:error, :not_found} =
             SalixIM.RouterConversationProjection.get_group_router_conversation(group_id)

    assert {:error, :not_found} =
             Conversations.list_group_conversation_messages(group_id, router_conversation_id)

    assert {:error, :not_found} =
             Conversations.get_group_conversation_with_messages(
               group_id,
               router_conversation_id
             )

    assert {:ok, projection} = RouterConversationInput.ensure(group_id)
    assert projection["conversation_id"] == router_conversation_id
    assert projection["kind"] == "user_chat"
    assert projection["message_count"] == 0

    assert {:ok, same_projection} =
             Conversations.get_group_conversation(group_id, projection["conversation_id"])

    assert same_projection["conversation_id"] == projection["conversation_id"]

    assert {:ok, worker_participant} =
             SalixIM.ConversationInput.ensure_group_conversation_agent_participant(
               group_id,
               router_conversation_id,
               %{"agent_id" => worker_id, "role_label" => "worker"}
             )

    assert {:ok, result} =
             RouterConversationInput.append_user_message(group_id, %{
               "kind" => "message",
               "content" => "route this",
               "client_request_id" => "msg-router-user"
             })

    assert result["conversation_id"] == projection["conversation_id"]
    assert result["delivery_status"] == "queued"
    router_message_id = result["message_id"]

    assert [%{"participant_id" => user_participant_id}] =
             group_id
             |> all_test_participants(router_conversation_id)
             |> Enum.filter(&(&1["actor_type"] == "user" and &1["role_label"] == "user"))

    assert {:ok, [%{"participant_id" => ^user_participant_id}]} =
             Conversations.list_group_conversation_messages(
               group_id,
               router_conversation_id,
               limit: 10
             )

    assert eventually_value(fn ->
             with {:ok, session} <-
                    SalixAgent.InternalSessionStore.read(router_id, router_session_id),
                  %{"seq" => seq} <-
                    SalixAgent.InternalSession.conversation_sources(session)[
                      projection["router_participant_id"]
                    ] do
               seq >= result["seq"]
             else
               _ -> false
             end
           end)

    {:ok, source} =
      SalixIM.ConversationSourceIdentity.encode(
        router_conversation_id,
        router_message_id,
        projection["router_participant_id"],
        nil
      )

    assert session_input_admitted?(router_id, router_session_id, source)
    assert delivery_records(group_id, projection["conversation_id"]) == %{}

    assert {:ok, %{"state" => "active"}} =
             Conversations.get_group_conversation_participant(
               group_id,
               router_conversation_id,
               worker_participant["participant_id"]
             )
  end

  test "conversation transcript seed materializes router conversation without dispatch", %{
    group_id: group_id,
    router_id: router_id,
    router_conversation_id: conversation_id,
    router_session_id: router_session_id
  } do
    seed = %{
      "created_at" => "2026-07-01T00:00:00Z",
      "conversation" => %{
        "kind" => "user_chat",
        "title" => "Comma",
        "participants" => [
          %{
            "actor_type" => "user",
            "user_id" => "current",
            "role_label" => "user"
          },
          %{
            "actor_type" => "agent",
            "agent_id" => router_id,
            "role_label" => "agent",
            "payload" => %{"session_id" => router_session_id}
          }
        ]
      },
      "messages" => [
        %{
          "client_request_id" => "seed-user-1",
          "actor_type" => "user",
          "user_id" => "current",
          "content" => [%{"type" => "text", "text" => "remember project Lyra"}],
          "created_at" => "2026-07-01T00:00:01Z"
        },
        %{
          "client_request_id" => "seed-agent-1",
          "actor_type" => "agent",
          "agent_id" => router_id,
          "role_label" => "agent",
          "content" => [%{"type" => "text", "text" => "noted"}],
          "created_at" => "2026-07-01T00:00:02Z"
        }
      ]
    }

    assert {:ok,
            %{
              "requested_count" => 2,
              "appended_count" => 2,
              "skipped_count" => 0,
              "message_count" => 2
            }} =
             seed_group_conversation_transcript(
               group_id,
               conversation_id,
               seed
             )

    assert length(all_test_participants(group_id, conversation_id)) == 2

    assert {:ok, durable_meta, _} =
             ConversationPGStore.read(ConversationPGStore.new(group_id, conversation_id))

    refute Map.has_key?(durable_meta, "participant_count")

    assert {:error, :not_found} =
             SalixAgent.InternalSessionStore.read(router_id, router_session_id)

    assert {:ok, router_conversation} =
             SalixIM.RouterConversationProjection.get_group_router_conversation(group_id)

    assert router_conversation["conversation_id"] == conversation_id
    assert router_conversation["message_count"] == 2
    assert router_conversation["kind"] == "user_chat"

    assert {:ok, %{"data" => listed}} = Conversations.list_group_conversations(group_id)
    assert Enum.any?(listed, &(&1["conversation_id"] == conversation_id))

    assert {:ok, messages} =
             Conversations.list_group_conversation_messages(group_id, conversation_id)

    seeded_message_ids = Enum.map(messages, & &1["message_id"])
    assert Enum.all?(seeded_message_ids, &Ids.valid_message_id?/1)
    refute Enum.any?(messages, &Map.has_key?(&1, "dispatch_targets"))

    assert {:ok,
            %{
              "conversation" => %{"conversation_id" => ^conversation_id},
              "messages" => snapshot_messages
            }} =
             Conversations.get_group_conversation_with_messages(group_id, conversation_id)

    assert Enum.map(snapshot_messages, & &1["message_id"]) == seeded_message_ids

    assert {:ok, %{"appended_count" => 0, "skipped_count" => 2, "message_count" => 2}} =
             seed_group_conversation_transcript(
               group_id,
               conversation_id,
               seed
             )

    changed_seed = put_in(seed, ["conversation", "title"], "A different conversation")

    assert {:error, {:conflict, _reason}} =
             seed_group_conversation_transcript(
               group_id,
               conversation_id,
               changed_seed
             )
  end

  test "Slack Task bindings enforce explicit choices only before the first commit", %{
    tenant_id: tenant_id,
    group_id: group_id,
    worker_id: worker_id
  } do
    choice = %{
      "kind" => "catalog",
      "model" => "gpt-6-sol",
      "reasoning_effort" => "medium",
      "profile_id" => "required-profile"
    }

    policy = %{
      "mode" => "explicit",
      "profile_id" => "required-profile",
      "actions" => [Map.take(choice, ~w(model reasoning_effort))]
    }

    {:ok, _} =
      CasRecord.update(Keys.ctl_group(group_id), &Map.put(&1, "task_model_selection", policy))

    connect = slack_connect(tenant_id, group_id, worker_id)

    attrs = %{
      "channel_id" => "C-explicit",
      "thread_ts" => "123.456",
      "message_ts" => "123.456",
      "source_message_id" => "slack-explicit-1",
      "user_id" => "U-slack-user",
      "content" => [%{"type" => "text", "text" => "please fix this"}],
      "created_at" => SystemsClock.system_time(:millisecond)
    }

    for model <- [
          nil,
          Map.delete(choice, "profile_id"),
          Map.put(choice, "reasoning_effort", "high")
        ] do
      assert {:error, {:bad_request, message}} =
               SlackConversationIngress.append_worker_thread_message(
                 Map.put(connect, "inbound_tasks", %{"model" => model}),
                 worker_id,
                 attrs
               )

      assert message =~ "choose an allowed model"
    end

    {:ok, binding} =
      SlackConversationIngress.get_thread_binding(
        group_id,
        connect["connect_id"],
        "C-explicit",
        "123.456"
      )

    task_id = binding["conversation_id"]
    assert {:error, :not_found} = Conversations.get_group_conversation(group_id, task_id)

    assert {:ok, %{"conversation_id" => ^task_id}} =
             SlackConversationIngress.append_worker_thread_message(
               Map.put(connect, "inbound_tasks", %{"model" => choice}),
               worker_id,
               attrs
             )

    {:ok, %{"participants" => participants}} =
      Conversations.list_group_conversation_participants(group_id, task_id)

    worker = Enum.find(participants, &(&1["agent_id"] == worker_id))
    assert worker["payload"]["session_model"] == choice

    # A policy update cannot block redelivery or replace a committed Session choice.
    changed =
      Map.put(policy, "actions", [%{"model" => "gpt-6-luna", "reasoning_effort" => "low"}])

    {:ok, _} =
      CasRecord.update(Keys.ctl_group(group_id), &Map.put(&1, "task_model_selection", changed))

    assert {:ok, %{"conversation_id" => ^task_id}} =
             SlackConversationIngress.append_worker_thread_message(connect, worker_id, attrs)

    {:ok, %{"participants" => participants}} =
      Conversations.list_group_conversation_participants(group_id, task_id)

    assert Enum.find(participants, &(&1["agent_id"] == worker_id))["payload"]["session_model"] ==
             choice
  end

  test "slack worker thread creates a task and sends one provider-only supervision link", %{
    tenant_id: tenant_id,
    group_id: group_id,
    worker_id: worker_id
  } do
    template =
      "https://teams.example.test/tasks/{tenant_id}/{group_id}/{conversation_id}"

    put_conversation_links_config(tenant_id, template)

    connect = slack_connect(tenant_id, group_id, worker_id)
    now = SystemsClock.system_time(:millisecond)

    attrs =
      %{
        "channel_id" => "C-supervision",
        "thread_ts" => "123.456",
        "message_ts" => "123.456",
        "source_message_id" => "slack-msg-1",
        "user_id" => "U-slack-user",
        "content" => [%{"type" => "text", "text" => "please fix this"}],
        "created_at" => now
      }

    assert {:ok, first} =
             SlackConversationIngress.append_worker_thread_message(connect, worker_id, attrs)

    conversation_id = first["conversation_id"]

    expected_url =
      "https://teams.example.test/tasks/#{tenant_id}/#{group_id}/#{conversation_id}"

    assert first["conversation_kind"] == "agent_task"
    assert first["worker_agent_id"] == worker_id

    assert {:ok, %{"participants" => participants}} =
             Conversations.list_group_conversation_participants(group_id, conversation_id)

    assert %{"payload" => %{"thread_url" => thread_url}} =
             provider_participant =
             Enum.find(participants, fn participant ->
               participant["actor_type"] == "provider" and
                 get_in(participant, ["payload", "connect_id"]) == connect["connect_id"] and
                 get_in(participant, ["payload", "channel_id"]) == "C-supervision" and
                 get_in(participant, ["payload", "thread_ts"]) == "123.456"
             end)

    assert Ids.valid_participant_id?(provider_participant["participant_id"])

    assert thread_url ==
             "https://app.slack.com/client/T-supervision/C-supervision/thread/C-supervision-123.456"

    assert {:ok, messages} =
             Conversations.list_group_conversation_messages(group_id, conversation_id, limit: 10)

    message = Enum.find(messages, &(&1["actor_type"] == "provider_user"))

    first_message_id = message["message_id"]
    assert first_message_id == first["message_id"]
    assert Ids.valid_message_id?(first_message_id)
    assert message["actor_type"] == "provider_user"
    assert message["participant_id"] == provider_participant["participant_id"]
    assert message["user_id"] == "U-slack-user"

    deliveries =
      eventually_value(fn ->
        deliveries = delivery_records(group_id, conversation_id) |> Map.values()

        has_link? = Enum.any?(deliveries, &(&1["notification_kind"] == "conversation_link"))

        has_worker? = admitted?(group_id, conversation_id, first_message_id, worker_id)

        if has_link? and has_worker?, do: deliveries
      end)

    assert [link_delivery] =
             Enum.filter(deliveries, &(&1["notification_kind"] == "conversation_link"))

    assert link_delivery["delivery_kind"] == "participant_notification"
    assert link_delivery["participant_actor_type"] == "provider"
    assert get_in(link_delivery, ["participant_payload", "connect_id"]) == connect["connect_id"]
    assert get_in(link_delivery, ["participant_payload", "channel_id"]) == "C-supervision"
    assert get_in(link_delivery, ["participant_payload", "thread_ts"]) == "123.456"
    assert link_delivery["source_actor_type"] == "product"
    assert link_delivery["message_metadata"]["source"] == "conversation_link"
    assert link_delivery["message_metadata"]["url"] == expected_url

    assert link_delivery["message_content"] == [
             %{"type" => "text", "text" => expected_url}
           ]

    binding_key =
      Keys.ctl_im_slack_thread_binding(
        group_id,
        connect["connect_id"],
        attrs["channel_id"],
        attrs["thread_ts"]
      )

    assert {:ok,
            %{
              "version" => 2,
              "task_materialization" => %{"command" => "please fix this"}
            }} = CasRecord.get(binding_key)

    assert {:ok, %{"version" => 1}} =
             CasRecord.update(binding_key, fn binding ->
               binding
               |> Map.put("version", 1)
               |> Map.delete("task_materialization")
             end)

    SalixIM.TestSupport.Fleet.stop_all!()
    scope = ConversationPGStore.new(group_id, conversation_id)
    assert {:ok, _, revision} = ConversationPGStore.read(scope)

    assert {:ok, _, _, _} =
             ConversationPGStore.update(scope, revision, &Map.delete(&1, "task_materialization"))

    assert {:ok, second} =
             SlackConversationIngress.append_worker_thread_message(
               connect,
               worker_id,
               %{
                 attrs
                 | "source_message_id" => "slack-msg-2",
                   "message_ts" => "123.457",
                   "content" => [%{"type" => "text", "text" => "more context"}],
                   "created_at" => now + 1
               }
             )

    assert second["conversation_id"] == conversation_id

    assert {:ok, %{"version" => 1}} = CasRecord.get(binding_key)

    assert {:ok, %{"task_materialization" => %{"command" => "please fix this"}}} =
             Conversations.get_group_conversation(group_id, conversation_id)

    assert {:ok, messages} =
             Conversations.list_group_conversation_messages(group_id, conversation_id, limit: 10)

    assert Enum.map(
             Enum.filter(messages, &(&1["actor_type"] == "provider_user")),
             & &1["message_id"]
           ) == [
             first_message_id,
             second["message_id"]
           ]

    assert Ids.valid_message_id?(second["message_id"])

    link_deliveries =
      delivery_records(group_id, conversation_id)
      |> Map.values()
      |> Enum.filter(&(&1["notification_kind"] == "conversation_link"))

    assert length(link_deliveries) == 1
  end

  test "provider participant message command writes provider-only delivery", %{
    group_id: group_id
  } do
    assert {:ok, %{"conversation_id" => conversation_id}} =
             SalixIM.ConversationInput.create_group_conversation(group_id, %{
               "kind" => "agent_task",
               "title" => "Provider command",
               "participants" => [
                 slack_thread_participant("sl-command", "T-command", "C-command", "333.000")
               ]
             })

    assert {:ok, %{"participants" => [provider_participant]}} =
             Conversations.list_group_conversation_participants(group_id, conversation_id)

    participant_id = provider_participant["participant_id"]

    assert {:ok, result} =
             ConversationServer.send_provider_participant_message(
               group_id,
               conversation_id,
               participant_id,
               %{
                 "idempotency_key" => "provider-command-link",
                 "content" => [%{"type" => "text", "text" => "Task: https://task.example"}],
                 "metadata" => %{"source" => "test_command"}
               }
             )

    assert result["delivery_status"] == "queued"
    assert result["participant_id"] == participant_id
    assert Ids.valid_message_id?(result["message_id"])

    assert {:ok, [command]} =
             Conversations.list_group_conversation_messages(group_id, conversation_id, limit: 10)

    assert command["delivery_filter"] == %{"participant_ids" => [participant_id]}
    assert eventually_value(fn -> map_size(delivery_records(group_id, conversation_id)) == 1 end)

    deliveries = delivery_records(group_id, conversation_id) |> Map.values()

    assert [delivery] =
             Enum.filter(deliveries, &(&1["notification_kind"] == "provider_participant_message"))

    assert delivery["delivery_kind"] == "participant_notification"
    assert delivery["participant_actor_type"] == "provider"
    assert get_in(delivery, ["participant_payload", "connect_id"]) == "sl-command"
    assert get_in(delivery, ["participant_payload", "channel_id"]) == "C-command"
    assert get_in(delivery, ["participant_payload", "thread_ts"]) == "333.000"

    assert delivery["message_content"] == [
             %{"type" => "text", "text" => "Task: https://task.example"}
           ]
  end

  test "pins are group-owned while activity surface dismissal is conversation-owned", %{
    tenant_id: tenant_id,
    group_id: group_id
  } do
    assert {:ok, %{"conversation_id" => conversation_id}} =
             SalixIM.ConversationInput.create_group_conversation(group_id, %{
               "kind" => "agent_task",
               "title" => "Pinned task"
             })

    assert {:ok, dismissal} =
             ConversationServer.dismiss_group_conversation_activity_surface(
               group_id,
               conversation_id
             )

    assert is_integer(dismissal["activity_surface_dismissed_at"])

    assert {:ok, pin} = ConversationServer.pin_conversation(group_id, conversation_id, tenant_id)
    assert pin["conversation_id"] == conversation_id

    assert {:ok, %{"data" => [listed_pin]}} =
             Conversations.list_conversation_pins(group_id, tenant_id)

    assert listed_pin["conversation_id"] == conversation_id

    assert :ok = ConversationServer.unpin_conversation(group_id, conversation_id, tenant_id)
    assert {:ok, %{"data" => []}} = Conversations.list_conversation_pins(group_id, tenant_id)
  end

  test "ignores late egress archive reservation replies without crashing owner", %{
    group_id: group_id
  } do
    attrs = %{
      "title" => "Late egress reply",
      "client_request_id" => "late-egress-reply",
      "participants" => [user_participant(SystemsClock.system_time(:millisecond))]
    }

    assert {:ok, %{"conversation_id" => conversation_id}} =
             SalixIM.ConversationInput.create_group_conversation(group_id, attrs)

    assert {:ok, owner} = ConversationPlacement.ensure_started(group_id, conversation_id)
    token = SystemsRuntime.Proc.make_ref()
    request_ref = SystemsRuntime.Proc.make_ref()

    SystemsRuntime.Proc.send(
      owner,
      {:salix_egress_archive_reserved, token, request_ref, nil}
    )

    assert {:ok, _watch} = SalixIM.ConversationActor.task_worker_watch(owner)
    assert Process.alive?(owner)
    assert {:ok, ^owner} = ConversationPlacement.ensure_started(group_id, conversation_id)
  end

  test "concurrent creates share one client request identity across owner restart", %{
    group_id: group_id
  } do
    attrs = %{
      "title" => "One logical create",
      "client_request_id" => "concurrent-create-request",
      "participants" => [user_participant(SystemsClock.system_time(:millisecond))]
    }

    results =
      1..10
      |> Task.async_stream(
        fn _ -> SalixIM.ConversationInput.create_group_conversation(group_id, attrs) end,
        ordered: false,
        max_concurrency: 10,
        timeout: 5_000
      )
      |> Enum.map(fn {:ok, {:ok, conversation}} -> conversation end)

    assert [conversation_id] =
             results
             |> Enum.map(& &1["conversation_id"])
             |> Enum.uniq()

    assert {:ok, %{"participants" => [participant]}} =
             Conversations.list_group_conversation_participants(group_id, conversation_id)

    assert {:ok, owner} = ConversationPlacement.ensure_started(group_id, conversation_id)
    :ok = GenServer.stop(owner, :normal)

    assert {:ok, %{"conversation_id" => ^conversation_id}} =
             SalixIM.ConversationInput.create_group_conversation(group_id, attrs)

    assert {:ok, %{"participants" => [same_participant]}} =
             Conversations.list_group_conversation_participants(group_id, conversation_id)

    assert same_participant["participant_id"] == participant["participant_id"]

    assert {:ok, %{"data" => listed}} =
             Conversations.list_group_conversations(group_id, limit: 20)

    assert Enum.count(listed, &(&1["conversation_id"] == conversation_id)) == 1

    assert {:error, {:conflict, _reason}} =
             SalixIM.ConversationInput.create_group_conversation(
               group_id,
               Map.put(attrs, "title", "Conflicting create")
             )
  end

  test "delivery filters survive owner restart without widening or replaying", %{
    group_id: group_id,
    router_id: router_id,
    worker_id: worker_id
  } do
    SystemsRuntime.put_env(:salix_im, :agent_delivery_mod, CaptureAgentDelivery)

    SystemsRuntime.put_env(
      :salix_im,
      :capture_agent_delivery_test_pid,
      SystemsRuntime.Proc.self()
    )

    on_exit(fn -> SystemsRuntime.delete_env(:salix_im, :capture_agent_delivery_test_pid) end)

    now = SystemsClock.system_time(:millisecond)

    assert {:ok, %{"conversation_id" => conversation_id}} =
             SalixIM.ConversationInput.create_group_conversation(group_id, %{
               "title" => "Filtered restart",
               "participants" => [
                 user_participant(now),
                 agent_participant(router_id, "router", now),
                 agent_participant(worker_id, "worker", now)
               ]
             })

    assert {:ok, %{"participants" => participants}} =
             Conversations.list_group_conversation_participants(group_id, conversation_id)

    worker_participant = Enum.find(participants, &(&1["agent_id"] == worker_id))
    router_participant = Enum.find(participants, &(&1["agent_id"] == router_id))

    attrs = %{
      "content" => "worker only after restart",
      "client_request_id" => "filtered-owner-restart",
      "delivery_filter" => %{
        "participant_ids" => [worker_participant["participant_id"]]
      }
    }

    assert {:ok, %{"inserted" => true, "message_id" => message_id}} =
             ConversationServer.append_group_conversation_message(
               group_id,
               conversation_id,
               attrs
             )

    settle_receive({:captured_agent_delivery, ^worker_id, _payload, _opts})
    settle_refute_receive({:captured_agent_delivery, ^router_id, _payload, _opts}, 200)

    assert eventually_value(fn ->
             case Conversations.group_conversation_delivery_status(
                    group_id,
                    conversation_id,
                    participant_id: worker_participant["participant_id"],
                    message_id: message_id,
                    limit: 1
                  ) do
               {:ok, %{"source_progress" => %{"seq" => 1} = progress}} -> progress
               _ -> nil
             end
           end)

    assert {:ok, %{"deliveries" => []}} =
             Conversations.group_conversation_delivery_status(
               group_id,
               conversation_id,
               participant_id: router_participant["participant_id"],
               message_id: message_id,
               limit: 1
             )

    assert {:ok, owner} = ConversationPlacement.ensure_started(group_id, conversation_id)
    :ok = GenServer.stop(owner, :normal)

    assert {:ok, %{"inserted" => false, "message_id" => ^message_id}} =
             ConversationServer.append_group_conversation_message(
               group_id,
               conversation_id,
               attrs
             )

    settle_refute_receive({:captured_agent_delivery, _agent_id, _payload, _opts}, 300)

    assert {:ok, [%{"delivery_filter" => delivery_filter}]} =
             Conversations.list_group_conversation_messages(
               group_id,
               conversation_id,
               limit: 10
             )

    assert delivery_filter == attrs["delivery_filter"]
  end

  test "multipage membership recovers completely and public delete removes the aggregate", %{
    group_id: group_id
  } do
    now = SystemsClock.system_time(:millisecond)

    participants =
      for index <- 1..101 do
        user_participant(now)
        |> Map.put("user_id", "multipage-delete-user-#{index}")
        |> Map.put("notification_filter", %{"messages" => "none", "statuses" => "none"})
      end

    assert {:ok, %{"conversation_id" => conversation_id}} =
             SalixIM.ConversationInput.create_group_conversation(group_id, %{
               "title" => "Multipage delete",
               "participants" => participants
             })

    all_participants = all_test_participants(group_id, conversation_id)
    first_participant_id = hd(all_participants)["participant_id"]

    assert {:ok, %{"inserted" => true}} =
             ConversationServer.append_group_conversation_message(
               group_id,
               conversation_id,
               %{
                 "participant_id" => first_participant_id,
                 "content" => "delete the whole aggregate",
                 "client_request_id" => "multipage-delete-message"
               }
             )

    assert {:ok, owner} = ConversationPlacement.ensure_started(group_id, conversation_id)
    :ok = GenServer.stop(owner, :normal)

    assert {:ok, %{"message_count" => 1}} =
             Conversations.get_group_conversation(group_id, conversation_id)

    assert length(all_participants) == 101
    assert :ok = ConversationServer.delete_group_conversation(group_id, conversation_id)

    assert {:error, :not_found} =
             Conversations.get_group_conversation(group_id, conversation_id)

    assert {:error, :not_found} =
             Conversations.list_group_conversation_participants(
               group_id,
               conversation_id,
               limit: 100
             )

    assert {:error, :not_found} =
             Conversations.list_group_conversation_messages(
               group_id,
               conversation_id,
               limit: 10
             )

    assert {:ok, %{"data" => listed}} =
             Conversations.list_group_conversations(group_id, limit: 20)

    refute Enum.any?(listed, &(&1["conversation_id"] == conversation_id))
  end

  defp restore(app, key, nil), do: SystemsRuntime.delete_env(app, key)
  defp restore(app, key, value), do: SystemsRuntime.put_env(app, key, value)

  defp user_participant(now) do
    %{
      "actor_type" => "user",
      "user_id" => "current",
      "state" => "active",
      "notification_filter" => %{"messages" => "all", "statuses" => "none"},
      "created_at" => now,
      "updated_at" => now
    }
  end

  defp bft_participant do
    %{
      "actor_type" => "provider",
      "provider" => "bft",
      "target_key" => "bft",
      "role_label" => "bridge_for_teams",
      "state" => "active",
      "notification_filter" => %{"messages" => "none", "statuses" => "none"},
      "payload" => %{"surface" => "dashboard"}
    }
  end

  defp all_test_participants(group_id, conversation_id, cursor \\ nil, acc \\ []) do
    opts = [limit: 100]
    opts = if cursor, do: Keyword.put(opts, :cursor, cursor), else: opts

    {:ok, page} =
      Conversations.list_group_conversation_participants(group_id, conversation_id, opts)

    acc = acc ++ page["participants"]

    if page["next_cursor"],
      do: all_test_participants(group_id, conversation_id, page["next_cursor"], acc),
      else: acc
  end

  defp agent_participant(agent_id, role_label, now) do
    %{
      "actor_type" => "agent",
      "agent_id" => agent_id,
      "agent_name" => agent_id,
      "role_label" => role_label,
      "state" => "active",
      "notification_filter" => %{"messages" => "all", "statuses" => "none"},
      "created_at" => now,
      "updated_at" => now
    }
  end

  # Session activity and agent deliveries as the TaskWorkerWatch tests set and read them.
  defp configure_task_worker_watch do
    start_supervised!(TaskSessionActivity)
    start_supervised!(SalixIM.TestSupport.Fleet.Cleanup)
    SystemsRuntime.put_env(:salix_im, :session_activity_mod, TaskSessionActivity)
    SystemsRuntime.put_env(:salix_im, :agent_delivery_mod, CaptureAgentDelivery)

    SystemsRuntime.put_env(
      :salix_im,
      :capture_agent_delivery_test_pid,
      SystemsRuntime.Proc.self()
    )

    on_exit(fn ->
      SalixIM.TestSupport.Fleet.stop_all!()
      SystemsRuntime.delete_env(:salix_im, :capture_agent_delivery_test_pid)
      SystemsRuntime.delete_env(:salix_im, :task_worker_watch_fail_next_append)
    end)
  end

  # A plain Task whose Worker session the TaskWorkerWatch is
  # already subscribed to; returns the ids the watch tests key on.
  defp start_watched_plain_task(
         group_id,
         router_id,
         worker_id,
         request_id,
         configure \\ true,
         attrs \\ %{}
       ) do
    if configure, do: configure_task_worker_watch()

    assert {:ok, %{"conversation_id" => conversation_id}} =
             create_task_conversation(
               group_id,
               router_id,
               worker_id,
               Map.merge(attrs, %{
                 "content" => "Summarize the thread and report back.",
                 "client_request_id" => request_id
               })
             )

    settle_receive({:captured_agent_delivery, ^worker_id, _command, _opts})
    {session_id, watch} = watched_worker_session(group_id, conversation_id, worker_id)
    {conversation_id, session_id, watch}
  end

  # The Task's Worker session, once its TaskWorkerWatch is subscribed to it.
  defp watched_worker_session(group_id, conversation_id, worker_id) do
    assert {:ok, %{"participants" => participants}} =
             Conversations.list_group_conversation_participants(group_id, conversation_id)

    worker = Enum.find(participants, &(&1["agent_id"] == worker_id))
    session_id = get_in(worker, ["payload", "session_id"])
    assert {:ok, owner} = ConversationPlacement.ensure_started(group_id, conversation_id)
    assert {:ok, watch} = SalixIM.ConversationActor.task_worker_watch(owner)

    assert eventually_value(fn ->
             TaskSessionActivity.subscribed?(worker_id, session_id, watch)
           end)

    {session_id, watch}
  end

  # A watched plain Task whose Worker published a result and stopped while
  # its Router was still busy; returns the ids the status tests key on.
  defp watched_task_with_worker_result(
         group_id,
         router_id,
         worker_id,
         request_id,
         attrs \\ %{},
         configure \\ true
       ) do
    {conversation_id, session_id, watch} =
      start_watched_plain_task(group_id, router_id, worker_id, request_id, configure, attrs)

    assert {:ok, %{"participants" => participants}} =
             Conversations.list_group_conversation_participants(group_id, conversation_id)

    router_session_id =
      participants
      |> Enum.find(&(&1["agent_id"] == router_id))
      |> get_in(["payload", "session_id"])

    assert is_binary(router_session_id)
    busy_since = SystemsClock.system_time(:millisecond)
    TaskSessionActivity.set(router_id, router_session_id, "active", busy_since)

    assert {:ok, _message} =
             append_task_result_message(
               group_id,
               conversation_id,
               worker_id,
               request_id <> "-result",
               "Here is the summary."
             )

    stopped_at = SystemsClock.system_time(:millisecond) + 1
    version = Integer.to_string(stopped_at)
    TaskSessionActivity.set(worker_id, session_id, "stopped", stopped_at)
    TaskSessionActivity.notify(worker_id, session_id)

    assert {:scheduled, ^version, :stopped, nil, _timer, token} =
             eventually_value(fn -> watch_stop(watch, {worker_id, session_id}) end)

    SystemsRuntime.Proc.send(
      watch,
      {:task_worker_stopped_timeout, {worker_id, session_id}, version, token}
    )

    assert eventually_value(fn ->
             match?({:acted, ^version, _, _, _, _}, watch_stop(watch, {worker_id, session_id}))
           end)

    {conversation_id, watch, router_session_id}
  end

  # A Loop Task whose Loop runs, whose Worker answered its command; returns
  # the Task, its watch and the Worker's session.
  defp quiet_loop_task(group_id, router_id, worker_id, request_id) do
    SalixIM.TestSupport.TaskLoops.install(
      {:all, %{"status" => "active", "trigger" => %{"every_minutes" => 15}}}
    )

    # A person's Task: its owner may write in it.
    assert {:ok, %{"conversation_id" => parent_id}} =
             SalixIM.ConversationInput.create_group_conversation(group_id, %{
               "kind" => "user_chat",
               "title" => "Home",
               "owner_user_id" => "owner-user-1"
             })

    {conversation_id, watch, _router_session_id} =
      watched_task_with_worker_result(
        group_id,
        router_id,
        worker_id,
        "quiet-loop-" <> request_id,
        %{
          "loop" => %{"cadence" => %{"every_minutes" => 15}},
          "source_refs" => %{"parent_conversation_id" => parent_id}
        }
      )

    session_id = watch_worker_session_id(watch, worker_id)
    assert is_binary(session_id)
    {conversation_id, watch, session_id}
  end

  # A wake of the Task's Loop; answers the source the Worker was given it
  # with, as its delivery carried it.
  defp quiet_loop_wake!(group_id, conversation_id, worker_id, session_id, key) do
    assert {:ok, :created} =
             ConversationServer.task_loop_wake(
               group_id,
               conversation_id,
               %{"loop_id" => "lop1_quiet", "agent_id" => worker_id, "session_id" => session_id},
               %{content: "Background loop run"},
               "loop:lop1_quiet:" <> key
             )

    settle_receive({:captured_agent_delivery, ^worker_id, _wake, opts})
    assert is_binary(opts[:source_message_id])
    opts[:source_message_id]
  end

  # What the Worker's Round reports through `SalixAgent.Loops.TaskOwner`
  # after it committed an accepted end_turn(outcome: "done", no_reply: true)
  # for an activation of these sources.
  defp quiet_loop_run(group_id, conversation_id, worker_id, session_id, source_ids),
    do:
      ConversationServer.task_loop_quiet(
        group_id,
        conversation_id,
        worker_id,
        session_id,
        source_ids
      )

  # Woken by the reminder, the Worker stops again without a result.
  defp stop_worker_again!(watch, worker_id, session_id, stopped_at) do
    TaskSessionActivity.set(worker_id, session_id, "active", stopped_at + 500)
    TaskSessionActivity.notify(worker_id, session_id)
    assert eventually_value(fn -> watch_stop(watch, {worker_id, session_id}) == nil end)

    TaskSessionActivity.set(
      worker_id,
      session_id,
      "stopped",
      SystemsClock.system_time(:millisecond)
    )

    TaskSessionActivity.notify(worker_id, session_id)
    settle_after(SalixIM.TaskWorkerWatch.grace_ms() + 1)
  end

  defp task_worker_participant_id(group_id, conversation_id, worker_id) do
    assert {:ok, %{"participants" => participants}} =
             Conversations.list_group_conversation_participants(group_id, conversation_id)

    Enum.find(participants, &(&1["agent_id"] == worker_id))["participant_id"]
  end

  defp loop_wake_seq(group_id, conversation_id, source) do
    assert {:ok, messages} =
             Conversations.list_group_conversation_messages(group_id, conversation_id, limit: 50)

    Enum.find(messages, &(&1["source_message_id"] == source))["seq"]
  end

  defp watch_message_types(group_id, conversation_id) do
    assert {:ok, messages} =
             Conversations.list_group_conversation_messages(group_id, conversation_id, limit: 50)

    watch_types = ~w(task_worker_nudge task_worker_stopped task_status_pending)

    messages
    |> Enum.map(&get_in(&1, ["metadata", "message_type"]))
    |> Enum.filter(&(&1 in watch_types))
  end

  # `salix.tasks.interrupted.total` events, to this test process.
  defp attach_interrupted do
    handler = "interrupted-#{SystemsRuntime.Proc.unique_integer([:positive])}"

    :ok =
      :telemetry.attach(
        handler,
        [:salix, :task, :interrupted],
        fn _event, _measurements, metadata, pid ->
          SystemsRuntime.Proc.send(pid, {:interrupted, metadata})
        end,
        SystemsRuntime.Proc.self()
      )

    on_exit(fn -> :telemetry.detach(handler) end)
  end

  # The node-start sweep starts the Task's owner again, or asks a running one
  # to arm its watches; the watch finds the silent stop and reminds the
  # Worker once.
  defp assert_node_start_reminds(group_id, conversation_id, worker_id) do
    # One Task a page, so the sweep reads a second page after the cursor.
    assert {:ok, %{tasks: 1, started: 1, failed: []}} =
             SalixIM.TaskWatchRecovery.sweep(group_id: group_id, page_size: 1)

    assert SalixIM.ConversationFleet.running?(group_id, conversation_id)

    settle_after(SalixIM.TaskWorkerWatch.grace_ms() + 1)
    settle_receive({:captured_agent_delivery, ^worker_id, nudge, _opts})
    assert nudge.content =~ "publish exactly one result Message"
    assert watch_message_types(group_id, conversation_id) == ["task_worker_nudge"]
  end

  defp participant_owners(group_id, conversation_id) do
    for {{:conversation_participant, ^group_id, ^conversation_id, id}, _pid} <-
          SalixIM.ConversationFleet.local_owners(),
        do: id
  end

  # Reads only: the walk the node's own sweep takes, up to this Group.
  defp open_task_group_walk_reaches?(group_id, after_group) do
    case SalixIM.ConversationPGStore.next_open_task_group(after_group) do
      {:ok, ^group_id} ->
        true

      {:ok, next} when is_binary(next) and next < group_id ->
        open_task_group_walk_reaches?(group_id, next)

      _ ->
        false
    end
  end

  defp watch_stop(watch, key) do
    case :sys.get_state(watch, :infinity).workers do
      %{^key => %{stop: stop}} -> stop
      _ -> nil
    end
  end

  defp watch_worker_session_id(watch, worker_id) do
    :sys.get_state(watch, :infinity).workers
    |> Map.keys()
    |> Enum.find_value(fn
      {^worker_id, session_id} -> session_id
      _ -> nil
    end)
  end

  defp create_task_conversation(group_id, delegator_agent_id, worker_agent_id, attrs) do
    command = String.trim(attrs["content"])
    created_at = attrs["created_at"] || SystemsClock.system_time(:millisecond)

    with {:ok, conversation_id} <-
           ConversationServer.reserve_task_conversation_id(
             group_id,
             delegator_agent_id,
             worker_agent_id,
             attrs
           ) do
      SalixIM.TaskConversationInput.create_with_id(
        group_id,
        conversation_id,
        delegator_agent_id,
        worker_agent_id,
        attrs
        |> Map.put("schedule", %{"schedule_id" => nil, "command" => command})
        |> Map.put_new("initial_message_attrs", %{
          "kind" => "message",
          "actor_type" => "agent",
          "agent_id" => delegator_agent_id,
          "content" => command,
          "metadata" => %{"message_type" => "task_command"},
          "client_request_id" => "delegate-task-" <> conversation_id,
          "created_at" => created_at
        })
      )
    end
  end

  defp append_task_result_message(
         group_id,
         conversation_id,
         agent_id,
         client_request_id,
         content
       ) do
    ConversationServer.append_group_conversation_agent_message(
      group_id,
      conversation_id,
      agent_id,
      %{
        "content" => content,
        "client_request_id" => client_request_id,
        "delivery_filter" => %{"participant_ids" => []}
      }
    )
  end

  defp seed_group_conversation_transcript(group_id, conversation_id, attrs) do
    with {:ok, seed} <-
           ConversationSeedInput.prepare(group_id, conversation_id, attrs) do
      ConversationServer.seed_group_conversation_transcript(group_id, conversation_id, seed)
    end
  end

  defp slack_connect(tenant_id, group_id, worker_id) do
    app_id = "A-supervision-#{SystemsRuntime.Proc.unique_integer([:positive])}"

    assert {:ok, pending} =
             SalixIM.ProviderConnects.create_slack_im_connect(tenant_id, group_id, %{
               "app_id" => app_id,
               "client_id" => "client-supervision",
               "client_secret" => "secret-supervision",
               "signing_secret" => "signing-supervision",
               "inbound_agent_id" => worker_id
             })

    assert {:ok, connected} =
             SalixIM.ProviderConnects.complete_slack_im_connect_oauth(pending, %{
               "bot_token" => "xoxb-supervision",
               "bot_user_id" => "B-supervision",
               "workspace_id" => "T-supervision",
               "workspace_name" => "Supervision",
               "enterprise_id" => "",
               "owner_user_id" => "U-owner"
             })

    connected
  end

  defp slack_thread_participant(connect_id, workspace_id, channel_id, thread_ts) do
    %{
      "actor_type" => "provider",
      "provider" => "slack",
      "role_label" => "slack_thread",
      "state" => "active",
      "notification_filter" => %{"messages" => "all", "statuses" => "none"},
      "payload" => %{
        "connect_id" => connect_id,
        "workspace_id" => workspace_id,
        "channel_id" => channel_id,
        "thread_ts" => thread_ts
      }
    }
  end

  defp put_conversation_links_config(tenant_id, template) do
    # Discrete tenant configs live in Postgres now
    # (docs/storage-search.md); seed through the same data
    # module the runtime writer (Salix.Control.Tenants.update_config) uses.
    assert {:ok, _} =
             SalixStore.TenantConfigs.put(%{
               "tenant_id" => tenant_id,
               "name" => "conversation_links",
               "value" => %{"conversation_url_template" => template},
               "updated_at" => SystemsClock.system_time(:second)
             })
  end

  defp admitted?(group, conversation, message, agent) do
    with {:ok, %{"participants" => participants}} <-
           Conversations.list_group_conversation_participants(group, conversation),
         %{} = participant <- Enum.find(participants, &(&1["agent_id"] == agent)),
         {:ok, source} <-
           SalixIM.ConversationSourceIdentity.encode(
             conversation,
             message,
             participant["participant_id"],
             nil
           ),
         session_id when is_binary(session_id) <- participant["payload"]["session_id"] do
      session_input_admitted?(agent, session_id, source)
    else
      _ -> false
    end
  end

  defp session_input_admitted?(agent_id, session_id, source) do
    %{rows: rows} =
      Repo.query!(
        "SELECT 1 FROM salix_session_input_dedupe WHERE agent_id=$1 AND session_id=$2 AND dedupe_key=$3 LIMIT 1",
        [agent_id, session_id, PGCodec.identity(source)]
      )

    rows == [[1]]
  end

  defp delivery_records(group_id, conversation_id) do
    participant_delivery_records(group_id, conversation_id)
    |> Map.new(fn {_key, rec, _etag} ->
      participant_key = rec["participant_agent_id"] || rec["participant_id"]
      {{rec["conversation_id"], rec["message_id"], participant_key}, rec}
    end)
  end

  defp participant_delivery_records(group_id, conversation_id) do
    %{rows: ids} =
      Repo.query!(
        "SELECT participant_id,delivery_id FROM salix_conversation_deliveries WHERE group_id=$1 AND conversation_id=$2 ORDER BY participant_id,delivery_id LIMIT 1000",
        [group_id, conversation_id]
      )

    Enum.flat_map(ids, fn [participant_id, delivery_id] ->
      scope = ConversationParticipantPGStore.new(group_id, conversation_id, participant_id)

      case ConversationParticipantPGStore.read_delivery(scope, delivery_id) do
        {:ok, record, revision} -> [{{participant_id, delivery_id}, record, revision}]
        {:error, :not_found} -> []
      end
    end)
  end

  defp task_search_row(seq, text) when is_binary(text) do
    %{
      "message_id" => Ids.new_message_id(),
      "seq" => seq,
      "actor_type" => "user",
      "kind" => "message",
      "content" => [%{"type" => "text", "text" => text}],
      "metadata" => %{},
      "request_fingerprint" => "task-search-fixture-#{seq}",
      "created_at" => seq
    }
  end

  defp task_search_conversation(group_id, conversation_id, tail_seq) do
    %{
      "kind" => "agent_task",
      "agent_group_id" => group_id,
      "conversation_id" => conversation_id,
      "message_head_seq" => if(tail_seq > 0, do: 1, else: 0),
      "message_tail_seq" => tail_seq
    }
  end

  defp reset_search_projection! do
    Repo.query!(
      "DO $$ BEGIN DELETE FROM conversation_search_documents; DELETE FROM conversation_search_gc_runs; DELETE FROM conversation_search_jobs; DELETE FROM conversation_search_states; DELETE FROM conversation_search_backfill_runs; END $$;"
    )

    Repo.query!(
      "DELETE FROM salix_cutover_markers " <>
        "WHERE name = 'conversation_search_projection_v1'"
    )

    Repo.query!("""
    INSERT INTO conversation_search_backfill_runs
      (writer_generation, writer_barrier_authority, writer_barrier_at,
       scan_completed_at, sealed_at, inserted_at, updated_at)
    VALUES ('test-search-generation', 'conversation-test-fixture', now(),
            now(), now(), now(), now())
    """)

    Repo.query!("""
    INSERT INTO salix_cutover_markers (name, completed_at, evidence)
    VALUES ('conversation_search_projection_v1', now(),
            jsonb_build_object(
              'writer_generation', 'test-search-generation',
              'mode', 'conversation-test-fixture'
            ))
    """)
  end

  defp search_job_count(group_id, conversation_id) do
    %{rows: [[count]]} =
      Repo.query!(
        "SELECT count(*) FROM conversation_search_jobs " <>
          "WHERE writer_generation = 'test-search-generation' " <>
          "AND agent_group_id = $1 AND conversation_id = $2",
        [group_id, conversation_id]
      )

    count
  end

  defp eventually_value(fun, retries \\ 1500)
  defp eventually_value(_fun, 0), do: nil

  defp eventually_value(fun, retries) do
    case fun.() do
      nil ->
        SystemsClock.sleep(20)
        eventually_value(fun, retries - 1)

      false ->
        SystemsClock.sleep(20)
        eventually_value(fun, retries - 1)

      value ->
        value
    end
  end
end
