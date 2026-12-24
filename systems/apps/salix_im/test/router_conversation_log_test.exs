defmodule SalixIM.RouterConversationLogTest do
  use SystemsClock.Case, async: false
  use SalixStore.QueueCase, queues: [:conversation_log_recovery]
  require SystemsClock
  require SystemsRuntime.Proc

  use SalixAgent.TestSupport.Settle
  alias SalixIM.{RouterConversationInput, ConversationSource}
  alias SalixAgent.{AgentActor, InternalSession, InternalSessionStore}
  alias SalixStore.{Ids, Keys, S3}

  defmodule DiagnosticLog do
    require SystemsRuntime.Proc

    def log(%{meta: %{diagnostic: event}}, %{config: %{owner: owner}}),
      do: SystemsRuntime.Proc.send(owner, {:diagnostic, event})

    def log(_, _), do: :ok
  end

  defmodule LostNotification do
    def notify_conversation(_, _), do: :ok
  end

  defmodule DeliveryRecorder do
    def record(%{boundary: :delivery} = fact) do
      SystemsRuntime.Proc.send(
        SystemsRuntime.fetch_env!(:salix_im, :router_delivery_test_pid),
        {:delivery_attempt, fact}
      )

      :ok
    end

    def record(_), do: :ok
  end

  defmodule RetiredDuringAdmission do
    defdelegate prefetch(agent_id), to: SalixIM.ConversationSource
    defdelegate binding(agent_id, source), to: SalixIM.ConversationSource
    defdelegate batch(binding, progress), to: SalixIM.ConversationSource
    defdelegate reject(binding, message, reason), to: SalixIM.ConversationSource
    defdelegate retire(binding), to: SalixIM.ConversationSource

    def entry(binding, message) do
      SalixAgent.TestSupport.RetiredSessionFixture.put!(binding.agent, binding.session_id)
      SalixIM.ConversationSource.entry(binding, message)
    end
  end

  defmodule ObservedLLM do
    def complete(messages, tools) do
      SystemsRuntime.Proc.send(
        SystemsRuntime.fetch_env!(:salix_im, :router_delivery_test_pid),
        :model_request_started
      )

      SalixAgent.LLM.Mock.complete(messages, tools)
    end
  end

  defmodule RevisionConflictSource do
    defdelegate prefetch(agent_id), to: SalixIM.ConversationSource
    defdelegate binding(agent_id, source), to: SalixIM.ConversationSource
    defdelegate batch(binding, progress), to: SalixIM.ConversationSource
    defdelegate retire(binding), to: SalixIM.ConversationSource

    def entry(binding, message) do
      if SystemsRuntime.get_env(:salix_im, :revision_conflict_enabled, false) do
        notify(:revision_conflict_attempt)
        {:error, {:stale_revision, 1}}
      else
        SalixIM.ConversationSource.entry(binding, message)
      end
    end

    def reject(binding, message, reason) do
      notify(:revision_conflict_rejected)
      SalixIM.ConversationSource.reject(binding, message, reason)
    end

    defp notify(event),
      do:
        SystemsRuntime.Proc.send(
          SystemsRuntime.fetch_env!(:salix_im, :router_delivery_test_pid),
          event
        )
  end

  defmodule PausedLLM do
    def complete(messages, _tools) do
      SystemsRuntime.Proc.send(
        SystemsRuntime.fetch_env!(:salix_im, :router_delivery_test_pid),
        {:model_computing, SystemsRuntime.Proc.self(), messages}
      )

      # It answers nobody, so its done declares the silence.
      SystemsClock.vreceive do
        :finish ->
          {:assistant, "",
           [
             %{
               id: "finish",
               name: "end_turn",
               args: %{"outcome" => "done", "no_reply" => true}
             }
           ]}
      after
        5_000 -> {:error, :test_timeout}
      end
    end
  end

  # The test's AgentReplyTask timeout. Production uses 120 s.
  @reply_task_timeout_ms 4_000

  # A local-file import that spends its whole read lease (half the reply-task
  # timeout, as 60 s is of 120 s in production) and fails retryably, as a large
  # upload over a slow Connector does.
  defmodule SlowLocalFileSource do
    @import_ms 2_000

    defdelegate prefetch(agent_id), to: SalixIM.ConversationSource
    defdelegate binding(agent_id, source), to: SalixIM.ConversationSource
    defdelegate batch(binding, progress), to: SalixIM.ConversationSource
    defdelegate reject(binding, message, reason), to: SalixIM.ConversationSource
    defdelegate retire(binding), to: SalixIM.ConversationSource

    def entry(_binding, %{"content" => [%{"text" => "slow attachment"}]}) do
      SystemsClock.sleep(@import_ms)
      {:error, :local_file_unavailable, true}
    end

    def entry(binding, message), do: SalixIM.ConversationSource.entry(binding, message)
  end

  # An input its source cannot give yet: a meeting recording whose Mac is away.
  defmodule UnreadySource do
    defdelegate prefetch(agent_id), to: SalixIM.ConversationSource
    defdelegate binding(agent_id, source), to: SalixIM.ConversationSource
    defdelegate batch(binding, progress), to: SalixIM.ConversationSource
    defdelegate reject(binding, message, reason), to: SalixIM.ConversationSource
    defdelegate retire(binding), to: SalixIM.ConversationSource

    def entry(binding, %{"content" => [%{"text" => "recording"}]} = message) do
      SystemsRuntime.Proc.send(SystemsRuntime.PersistentTerm.get({__MODULE__, :owner}), :asked)

      if SystemsRuntime.PersistentTerm.get({__MODULE__, :ready}, false),
        do: SalixIM.ConversationSource.entry(binding, message),
        else: {:error, {:source_unready, :local_file_device_disconnected}}
    end

    def entry(binding, message), do: SalixIM.ConversationSource.entry(binding, message)
  end

  # A CMFT ownership owner that cannot answer yet.
  defmodule UnreadableCmftOwner do
    def maybe_dispatch_staged_delivery(_agent_id, _entry, _opts) do
      SystemsRuntime.Proc.send(SystemsRuntime.PersistentTerm.get({__MODULE__, :owner}), :asked)

      if SystemsRuntime.PersistentTerm.get({__MODULE__, :ready}, false),
        do: :passthrough,
        else: {:error, :cmft_identity_unavailable}
    end
  end

  defmodule TelegramPhotoAPI do
    import Plug.Conn
    def init(opts), do: opts

    def call(%{path_info: ["botphoto-token", "sendPhoto"]} = conn, _opts) do
      conn
      |> put_resp_content_type("application/json")
      |> send_resp(200, Jason.encode!(%{"ok" => true, "result" => %{"message_id" => 451}}))
    end

    def call(conn, _opts), do: send_resp(conn, 404, "")
  end

  setup do
    SalixAgent.TestSupport.stop_all_agents()
    SalixIM.TestSupport.Fleet.stop_all!()

    overrides = [
      {:salix_store, :s3_backend, S3.Fake},
      {:salix_im, :agent_delivery_mod, LostNotification},
      {:salix_im, :session_activity_mod, SalixIM.TestSupport.SessionActivity},
      {:salix_im, :router_delivery_test_pid, SystemsRuntime.Proc.self()},
      {:salix_agent, :conversation_source_mod, nil},
      {:salix_agent, :llm, SalixAgent.LLM.Mock}
    ]

    previous =
      for {app, key, value} <- overrides do
        old = SystemsRuntime.get_env(app, key)
        SystemsRuntime.put_env(app, key, value)
        {app, key, old}
      end

    start_supervised!(S3.Fake)
    start_supervised!(SalixAgent.LLM.Mock)

    on_exit(fn ->
      SalixAgent.TestSupport.stop_all_agents()
      SalixIM.TestSupport.Fleet.stop_all!()
      Enum.each(previous, fn {app, key, value} -> SystemsRuntime.put_env(app, key, value) end)
    end)

    tenant = Ids.new_tenant_id()
    group = Ids.new_group_id(tenant)
    SalixAgent.TestSupport.create_control_group!(group)

    agent =
      SalixAgent.TestSupport.create_control_agent_in_group!(tenant, group, %{
        "role" => "router",
        "name" => "Router",
        "runtime_config" => %{"kind" => "internal"}
      })

    {:ok, _} =
      SalixStore.CasRecord.update(
        Keys.ctl_group(group),
        &Map.put(&1, "router_agent_id", agent["agent_id"])
      )

    {:ok, conversation} = RouterConversationInput.ensure(group)
    %{group: group, agent: agent, conversation: conversation}
  end

  defp admitted?(session, source) do
    {:ok, committed?} =
      InternalSessionStore.input_committed?(
        InternalSession.agent_id(session),
        InternalSession.session_id(session),
        source
      )

    committed?
  end

  defp source_id(ctx, message) do
    {:ok, source} =
      SalixIM.ConversationSourceIdentity.encode(
        ctx.conversation["conversation_id"],
        message["message_id"],
        ctx.conversation["router_participant_id"],
        nil
      )

    source
  end

  test "a running model admits the burst durably and batches reports and human turns",
       ctx do
    SystemsRuntime.put_env(:salix_agent, :llm, PausedLLM)
    SystemsRuntime.put_env(:salix_agent, :conversation_source_mod, ConversationSource)
    SystemsRuntime.put_env(:salix_im, :agent_delivery_mod, SalixIM.TestSupport.AgentDelivery)

    {:ok, _} =
      RouterConversationInput.append_user_message(ctx.group, %{"content" => "first request"})

    settle_receive({:model_computing, first_model, _})

    for index <- 1..9 do
      source = "burst-report-#{index}"

      assert {:ok, _} =
               RouterConversationInput.append_provider_input(ctx.group, source, %{
                 content: "Worker report #{index}",
                 role: "user",
                 session_id: ctx.agent["router_session_id"],
                 trusted_origin: %{
                   "provider" => "internal",
                   "source_actor_type" => "agent",
                   "source_message_id" => source,
                   "agent_group_id" => ctx.group,
                   "conversation_id" => ctx.conversation["conversation_id"]
                 }
               })
    end

    {:ok, _} =
      RouterConversationInput.append_user_message(ctx.group, %{"content" => "second request"})

    {:ok, last} =
      RouterConversationInput.append_user_message(ctx.group, %{"content" => "third request"})

    # Admission runs on retries and ownership timers: settle through them
    # until the Router holds the suffix.
    queued = settled_session(ctx, &(source_progress(&1)["seq"] == last["seq"]))

    refute Enum.any?(
             InternalSession.export(queued).messages,
             &String.ends_with?(&1[:content] || "", "second request")
           )

    settle_refute_receive({:model_computing, _, _})

    SystemsRuntime.Proc.send(first_model, :finish)
    settle_receive({:model_computing, second_model, messages})

    for index <- 1..9,
        do: assert(Enum.any?(messages, &(&1[:content] == "Worker report #{index}")))

    # Every human turn queued meanwhile joins the same next round.
    assert Enum.any?(messages, &String.ends_with?(&1[:content] || "", "second request"))
    assert Enum.any?(messages, &String.ends_with?(&1[:content] || "", "third request"))

    SystemsRuntime.Proc.send(second_model, :finish)
    settle()
    settle_refute_receive({:model_computing, _, _})
  end

  test "provider input joins committed admission and model dispatch without exporting content",
       ctx do
    SystemsRuntime.put_env(:salix_im, :agent_delivery_mod, SalixIM.TestSupport.AgentDelivery)
    SystemsRuntime.put_env(:salix_agent, :llm, PausedLLM)
    SystemsRuntime.put_env(:salix_agent, :conversation_source_mod, ConversationSource)
    SystemsRuntime.ETS.delete_all_objects(SalixAgent.DeliveryTelemetry.Buffer)
    worker = start_supervised!(SalixAgent.DeliveryTelemetry)

    :ok =
      :logger.add_handler(:router_diagnostic_test, DiagnosticLog, %{
        config: %{owner: SystemsRuntime.Proc.self()}
      })

    on_exit(fn -> :logger.remove_handler(:router_diagnostic_test) end)

    source = "im_provider:slack:diagnostic-source"
    source_key = SalixAgent.DeliveryTelemetry.source_key(source)

    assert {:ok, _} =
             RouterConversationInput.append_provider_input(
               ctx.group,
               source,
               %{
                 content: "private diagnostic probe",
                 role: "user",
                 session_id: ctx.agent["router_session_id"]
               },
               %{"thread_ts" => "123.456"}
             )

    settle_receive({:model_computing, model, _})
    SystemsRuntime.Proc.send(worker, :flush)

    settle_receive(
      {:diagnostic, %{phase: "conversation_committed", source_key: ^source_key} = ingress}
    )

    settle_receive(
      {:diagnostic, %{phase: "admission_committed", source_key: ^source_key} = committed}
    )

    settle_receive({:diagnostic, %{phase: "model_started", source_key: ^source_key} = dispatched})
    assert ingress.thread_key == SalixAgent.DeliveryTelemetry.source_key("123.456")
    assert is_integer(committed.observed_at_ms)
    assert is_binary(dispatched.request_key)
    refute inspect([ingress, committed, dispatched]) =~ "private diagnostic probe"
    SystemsRuntime.Proc.send(model, :finish)
  end

  test "archive publication cannot strand a Conversation input behind a resident revision", ctx do
    observe_delivery_events()
    SystemsRuntime.put_env(:salix_agent, :llm, PausedLLM)
    SystemsRuntime.put_env(:salix_agent, :conversation_source_mod, ConversationSource)
    SystemsRuntime.put_env(:salix_im, :agent_delivery_mod, SalixIM.TestSupport.AgentDelivery)

    {:ok, first} =
      RouterConversationInput.append_user_message(ctx.group, %{"content" => "first request"})

    settle_receive({:model_computing, first_model, _})

    settled_session(ctx, &(source_progress(&1)["seq"] == first["seq"]))

    agent_id = ctx.agent["agent_id"]
    session_id = ctx.agent["router_session_id"]
    {:ok, before_archive} = InternalSessionStore.read_revision(agent_id, session_id)
    {:ok, head} = InternalSessionStore.PG.archive_head(agent_id, session_id)
    assert {:ok, :archived} = InternalSessionStore.archive_captured(head)
    {:ok, after_archive} = InternalSessionStore.read_revision(agent_id, session_id)
    assert after_archive.revision > before_archive.revision
    settle_receive({:delivery_observation, %{phase: "archive_published", outcome: "ok"}})

    # The model keeps its prompt snapshot while the resident Session must reload
    # the revision changed by archive publication before it admits another input.
    {:ok, second} =
      RouterConversationInput.append_user_message(ctx.group, %{"content" => "after archive"})

    queued = settled_session(ctx, &(source_progress(&1)["seq"] == second["seq"]))
    assert admitted?(queued, source_id(ctx, second))
    assert SystemsRuntime.Proc.alive?(first_model)

    settle_receive(
      {:delivery_observation, %{phase: "revision_conflict", outcome: "stale_revision"}}
    )

    settle_receive({:delivery_observation, %{phase: "admission_committed", reason: "llm"}})
    settle_refute_receive({:model_computing, _, _})

    assert :ok = AgentActor.notify_conversation(agent_id, source_ref(ctx))
    SystemsRuntime.Proc.send(first_model, :finish)
    settle_receive({:model_computing, second_model, messages})
    assert Enum.count(messages, &String.ends_with?(&1[:content] || "", "after archive")) == 1
    SystemsRuntime.Proc.send(second_model, :finish)
    settle()
    settle_refute_receive({:model_computing, _, _})
  end

  test "revision contention exhausts a retry budget without rejecting the input", ctx do
    observe_delivery_events()
    SystemsRuntime.put_env(:salix_agent, :llm, PausedLLM)
    SystemsRuntime.put_env(:salix_agent, :conversation_source_mod, RevisionConflictSource)
    SystemsRuntime.put_env(:salix_im, :revision_conflict_enabled, true)

    {:ok, message} =
      RouterConversationInput.append_user_message(ctx.group, %{"content" => "keep this input"})

    assert :ok = AgentActor.notify_conversation(ctx.agent["agent_id"], source_ref(ctx))
    for _ <- 1..3, do: settle_receive(:revision_conflict_attempt)

    settle_receive(
      {:delivery_observation, %{phase: "retry_exhausted", outcome: "stale_revision"}}
    )

    settle_refute_receive(:revision_conflict_rejected, 100)
    settle_refute_receive({:model_computing, _, _}, 100)

    SystemsRuntime.put_env(:salix_im, :revision_conflict_enabled, false)
    assert :ok = AgentActor.notify_conversation(ctx.agent["agent_id"], source_ref(ctx))
    settle_receive({:model_computing, model, messages})
    assert Enum.count(messages, &String.ends_with?(&1[:content] || "", "keep this input")) == 1
    session = await_source(ctx, message["seq"])
    assert admitted?(session, source_id(ctx, message))
    SystemsRuntime.Proc.send(model, :finish)
    settle()
  end

  test "model capacity backoff admits Home messages and Worker reports before a slot is free",
       ctx do
    previous_limit = SystemsRuntime.get_env(:salix_agent, :dependency_max_children_per_tenant)
    SystemsRuntime.put_env(:salix_agent, :dependency_max_children_per_tenant, 1)

    on_exit(fn ->
      if is_nil(previous_limit),
        do: SystemsRuntime.delete_env(:salix_agent, :dependency_max_children_per_tenant),
        else:
          SystemsRuntime.put_env(
            :salix_agent,
            :dependency_max_children_per_tenant,
            previous_limit
          )
    end)

    SystemsRuntime.put_env(:salix_agent, :llm, PausedLLM)
    SystemsRuntime.put_env(:salix_agent, :conversation_source_mod, ConversationSource)
    SystemsRuntime.put_env(:salix_im, :agent_delivery_mod, SalixIM.TestSupport.AgentDelivery)

    {:ok, occupied} =
      SalixAgent.DependencyJob.start(
        :llm,
        ctx.agent["tenant_id"],
        fn ->
          SystemsRuntime.Proc.receive do
            :release -> :ok
          end
        end,
        timeout_ms: 60_000
      )

    on_exit(fn -> SalixAgent.DependencyJob.cancel(occupied) end)

    {:ok, first} =
      RouterConversationInput.append_user_message(ctx.group, %{"content" => "first request"})

    # The session lands through ownership and admission retries, which wait
    # on the clock: settle through them until the backoff is recorded.
    waiting =
      settled_session(ctx, fn session ->
        Enum.any?(InternalSession.get(session, :events), fn event ->
          event["kind"] == "llm_call_failed" and
            String.contains?(inspect(event), "dependency_saturated")
        end)
      end)

    assert source_progress(waiting)["seq"] == first["seq"]

    {:ok, _report} =
      RouterConversationInput.append_provider_input(ctx.group, "capacity-report", %{
        content: "Worker report during capacity backoff",
        role: "user",
        session_id: ctx.agent["router_session_id"],
        trusted_origin: %{
          "provider" => "internal",
          "source_actor_type" => "agent",
          "source_message_id" => "capacity-report",
          "agent_group_id" => ctx.group,
          "conversation_id" => ctx.conversation["conversation_id"]
        }
      })

    {:ok, last} =
      RouterConversationInput.append_user_message(ctx.group, %{"content" => "second request"})

    queued =
      settled_session(ctx, fn session ->
        source_progress(session)["seq"] == last["seq"] and
          admitted?(session, "capacity-report")
      end)

    for message <- [first, last],
        do: assert(admitted?(queued, source_id(ctx, message)))

    assert admitted?(queued, "capacity-report")

    refute_received {:model_computing, _, _}

    SalixAgent.DependencyJob.cancel(occupied)
    # Everything admitted during the backoff is one activation.
    settle_receive({:model_computing, first_model, messages})
    assert Enum.count(messages, &(&1[:content] == "Worker report during capacity backoff")) == 1
    assert Enum.count(messages, &String.ends_with?(&1[:content] || "", "first request")) == 1
    assert Enum.count(messages, &String.ends_with?(&1[:content] || "", "second request")) == 1

    SystemsRuntime.Proc.send(first_model, :finish)
    settle()
    settle_refute_receive({:model_computing, _, _})
  end

  test "lost notifications recover from the committed log without participant delivery records",
       ctx do
    S3.Fake.reset_put_log()

    {:ok, message} =
      RouterConversationInput.append_user_message(
        ctx.group,
        %{
          "content" => [%{"type" => "text", "text" => "hello"}],
          "client_request_id" => "lost-hint"
        }
      )

    refute Enum.any?(S3.Fake.put_log(), fn key ->
             String.contains?(key, "/deliveries/") or String.contains?(key, "delivery_wakeups") or
               String.contains?(key, "/outbox/")
           end)

    SystemsRuntime.put_env(:salix_agent, :conversation_source_mod, ConversationSource)
    SystemsRuntime.put_env(:salix_im, :agent_delivery_mod, SalixIM.TestSupport.AgentDelivery)

    for _ <- 1..3,
        do:
          assert(
            {:ok, _} =
              SalixIM.ConversationLogRecovery.sweep(
                SystemsClock.system_time(:millisecond) + 60_000
              )
          )

    session = await_source(ctx, message["seq"])

    {:ok, source} =
      SalixIM.ConversationSourceIdentity.encode(
        ctx.conversation["conversation_id"],
        message["message_id"],
        ctx.conversation["router_participant_id"],
        nil
      )

    assert admitted?(session, source)

    for _ <- 1..3 do
      assert :ok = AgentActor.notify_conversation(ctx.agent["agent_id"], source_ref(ctx))
    end

    assert source_progress(await_source(ctx, message["seq"]))["seq"] ==
             message["seq"]
  end

  test "a message whose admission keeps failing slowly is rejected instead of blocking the Conversation",
       ctx do
    previous_timeout = SystemsRuntime.get_env(:salix_agent, :agent_reply_task_timeout_ms)
    SystemsRuntime.put_env(:salix_agent, :agent_reply_task_timeout_ms, @reply_task_timeout_ms)

    on_exit(fn ->
      if is_nil(previous_timeout),
        do: SystemsRuntime.delete_env(:salix_agent, :agent_reply_task_timeout_ms),
        else: SystemsRuntime.put_env(:salix_agent, :agent_reply_task_timeout_ms, previous_timeout)
    end)

    SystemsRuntime.put_env(:salix_agent, :conversation_source_mod, SlowLocalFileSource)
    SystemsRuntime.put_env(:salix_im, :agent_delivery_mod, SalixIM.TestSupport.AgentDelivery)

    {:ok, slow} =
      RouterConversationInput.append_user_message(ctx.group, %{
        "content" => [%{"type" => "text", "text" => "slow attachment"}]
      })

    {:ok, next} =
      RouterConversationInput.append_user_message(ctx.group, %{
        "content" => [%{"type" => "text", "text" => "message after the attachment"}]
      })

    session = await_source(ctx, next["seq"])

    assert admitted?(session, source_id(ctx, next))
    refute admitted?(session, source_id(ctx, slow))
  end

  test "an input its source cannot give yet keeps the frontier until it can", ctx do
    on_exit(fn ->
      SystemsRuntime.PersistentTerm.erase({UnreadySource, :ready})
      SystemsRuntime.PersistentTerm.erase({UnreadySource, :owner})
    end)

    SystemsRuntime.PersistentTerm.put({UnreadySource, :owner}, SystemsRuntime.Proc.self())
    SystemsRuntime.put_env(:salix_agent, :conversation_source_mod, UnreadySource)
    SystemsRuntime.put_env(:salix_im, :agent_delivery_mod, SalixIM.TestSupport.AgentDelivery)

    {:ok, recording} =
      RouterConversationInput.append_user_message(ctx.group, %{
        "content" => [%{"type" => "text", "text" => "recording"}]
      })

    assert :ok = AgentActor.notify_conversation(ctx.agent["agent_id"], source_ref(ctx))

    # More often than a drain's three attempts: a rejected input would not be asked again.
    for _ <- 1..4, do: settle_receive(:asked)

    SystemsRuntime.PersistentTerm.put({UnreadySource, :ready}, true)
    session = await_source(ctx, recording["seq"])

    assert admitted?(session, source_id(ctx, recording))
    refute source_progress(session)["last_rejection"]
  end

  test "an input whose CMFT owner cannot be read keeps the frontier instead of running or being rejected",
       ctx do
    previous = SystemsRuntime.get_env(:salix_agent, :cmft_inbound_dispatcher)

    on_exit(fn ->
      SystemsRuntime.PersistentTerm.erase({UnreadableCmftOwner, :ready})
      SystemsRuntime.PersistentTerm.erase({UnreadableCmftOwner, :owner})

      if previous,
        do: SystemsRuntime.put_env(:salix_agent, :cmft_inbound_dispatcher, previous),
        else: SystemsRuntime.delete_env(:salix_agent, :cmft_inbound_dispatcher)
    end)

    SystemsRuntime.PersistentTerm.put({UnreadableCmftOwner, :owner}, SystemsRuntime.Proc.self())
    SystemsRuntime.put_env(:salix_agent, :cmft_inbound_dispatcher, UnreadableCmftOwner)
    SystemsRuntime.put_env(:salix_agent, :conversation_source_mod, ConversationSource)
    SystemsRuntime.put_env(:salix_im, :agent_delivery_mod, SalixIM.TestSupport.AgentDelivery)

    {:ok, message} =
      RouterConversationInput.append_user_message(ctx.group, %{"content" => "during an outage"})

    assert :ok = AgentActor.notify_conversation(ctx.agent["agent_id"], source_ref(ctx))

    # More often than a drain's three attempts: a rejected input would not be asked again.
    for _ <- 1..4, do: settle_receive(:asked)

    SystemsRuntime.PersistentTerm.put({UnreadableCmftOwner, :ready}, true)
    session = await_source(ctx, message["seq"])

    assert admitted?(session, source_id(ctx, message))
    refute source_progress(session)["last_rejection"]
  end

  test "reset carries the admitted frontier and admits only the new suffix", ctx do
    {:ok, first} =
      RouterConversationInput.append_user_message(
        ctx.group,
        %{"content" => [%{"type" => "text", "text" => "before reset"}]}
      )

    SystemsRuntime.put_env(:salix_agent, :conversation_source_mod, ConversationSource)
    assert :ok = AgentActor.notify_conversation(ctx.agent["agent_id"], source_ref(ctx))
    await_source(ctx, first["seq"])

    assert {:ok, updated} =
             AgentActor.switch_router_session(
               ctx.agent["agent_id"],
               ctx.agent["tenant_id"],
               ctx.agent["router_session_id"]
             )

    new_ctx = %{
      ctx
      | agent: Map.put(ctx.agent, "router_session_id", updated["router_session_id"])
    }

    new_session = await_source(new_ctx, first["seq"])

    assert source_progress(new_session)["generation"] ==
             updated["router_session_id"]

    assert MapSet.size(InternalSession.export(new_session).input_dedupe) == 0

    {:ok, second} =
      RouterConversationInput.append_user_message(
        ctx.group,
        %{"content" => [%{"type" => "text", "text" => "after reset"}]}
      )

    assert :ok = AgentActor.notify_conversation(ctx.agent["agent_id"], source_ref(ctx))
    new_session = await_source(new_ctx, second["seq"])

    {:ok, old_source} =
      SalixIM.ConversationSourceIdentity.encode(
        ctx.conversation["conversation_id"],
        first["message_id"],
        ctx.conversation["router_participant_id"],
        nil
      )

    {:ok, new_source} =
      SalixIM.ConversationSourceIdentity.encode(
        ctx.conversation["conversation_id"],
        second["message_id"],
        ctx.conversation["router_participant_id"],
        nil
      )

    refute admitted?(new_session, old_source)
    assert admitted?(new_session, new_source)
  end

  test "reset replaces a retired Router Session and resumes Conversation delivery", ctx do
    agent_id = ctx.agent["agent_id"]
    old_session_id = ctx.agent["router_session_id"]
    SalixAgent.TestSupport.RetiredSessionFixture.put!(ctx.agent, old_session_id)

    assert {:ok, updated} =
             AgentActor.switch_router_session(agent_id, ctx.agent["tenant_id"], old_session_id)

    new_session_id = updated["router_session_id"]
    refute new_session_id == old_session_id
    assert {:ok, session} = InternalSessionStore.read(agent_id, new_session_id)
    assert InternalSession.conversation_sources(session) == %{}

    SystemsRuntime.put_env(:salix_agent, :conversation_source_mod, ConversationSource)

    {:ok, message} =
      RouterConversationInput.append_user_message(ctx.group, %{
        "content" => [%{"type" => "text", "text" => "after retired Router reset"}]
      })

    assert :ok = AgentActor.notify_conversation(agent_id, source_ref(ctx))
    new_ctx = %{ctx | agent: Map.put(ctx.agent, "router_session_id", new_session_id)}
    session = await_source(new_ctx, message["seq"])
    assert admitted?(session, source_id(new_ctx, message))

    assert {:ok, %{"read_only" => true}} =
             SalixAgent.RetiredSessions.get_summary(ctx.agent, old_session_id)

    assert {:error, :session_read_only} = InternalSessionStore.read(agent_id, old_session_id)
  end

  test "an old recovery completion cannot remove a concurrent append", ctx do
    append = fn text ->
      RouterConversationInput.append_user_message(ctx.group, %{
        "content" => [%{"type" => "text", "text" => text}]
      })
    end

    assert {:ok, _} = append.("first")
    assert {:ok, [old]} = SalixStore.ConversationLogRecovery.claim(8)
    assert {:ok, _} = append.("second")
    assert :ok = SalixStore.ConversationLogRecovery.complete(old)

    assert {:ok, [new]} =
             SalixStore.ConversationLogRecovery.claim(
               8,
               SystemsClock.system_time(:millisecond) + 60_000
             )

    assert new.target_seq == 2

    SystemsRuntime.put_env(:salix_im, :agent_delivery_mod, SalixIM.TestSupport.AgentDelivery)
    SystemsRuntime.put_env(:salix_agent, :conversation_source_mod, ConversationSource)
    assert {:ok, :pending} = ConversationSource.recover(new)
    await_source(ctx, 2)
    assert :ok = ConversationSource.recover(new)
  end

  for evidence <- [:history, :birth_only] do
    @retired_evidence evidence
    test "a Worker with retired #{evidence} stops consumption and completes log recovery", ctx do
      {worker, source, session_id} = worker_source(ctx)

      case @retired_evidence do
        :history ->
          SalixAgent.TestSupport.RetiredSessionFixture.put!(worker, session_id)

        :birth_only ->
          SalixStore.Repo.query!(
            "INSERT INTO salix_sessions (agent_id,session_id,birth_kind,revision) VALUES ($1,$2,'retired',0)",
            [worker["agent_id"], session_id]
          )
      end

      append_worker_command(source)
      SystemsRuntime.Test.put_env(:salix_agent, :conversation_source_mod, ConversationSource)

      SystemsRuntime.Test.put_env(
        :salix_im,
        :agent_delivery_mod,
        SalixIM.TestSupport.AgentDelivery
      )

      assert :ok = AgentActor.notify_conversation(worker["agent_id"], source)
      settle()
      assert_retired_source_recovered(worker, source, session_id)
      settle_refute_receive({:delivery_attempt, _}, 6_000)

      assert {:ok, %{"source_progress" => %{"status" => "retired"}}} =
               SalixIM.Conversations.group_conversation_delivery_status(
                 source.group_id,
                 source.conversation_id,
                 participant_id: source.participant_id
               )

      case @retired_evidence do
        :history ->
          assert {:ok, %{"session_id" => ^session_id, "read_only" => true}} =
                   SalixAgent.RetiredSessions.get_summary(worker, session_id)

        :birth_only ->
          assert {:ok, :retired} = InternalSessionStore.birth(worker["agent_id"], session_id)
      end
    end
  end

  test "retired PG identity ends recovery even when historical S3 state is unavailable", ctx do
    {worker, source, session_id} = worker_source(ctx)
    SalixAgent.TestSupport.RetiredSessionFixture.put!(worker, session_id)
    append_worker_command(source)
    SystemsRuntime.Test.put_env(:salix_im, :agent_delivery_mod, SalixIM.TestSupport.AgentDelivery)

    key = Keys.agent_external_runtime_session(worker["agent_id"], session_id)
    S3.Fake.blackhole({:fail, 503, :get, key})
    on_exit(fn -> S3.Fake.clear_blackhole() end)

    assert {:error, _} = SalixAgent.RetiredSessions.get_summary(worker, session_id)

    assert {:error, :conversation_source_retired} =
             SalixAgent.ConversationConsumer.progress(worker["agent_id"], session_id)

    assert {:ok, %{"source_progress" => %{"status" => "retired"}}} =
             SalixIM.Conversations.group_conversation_delivery_status(
               source.group_id,
               source.conversation_id,
               participant_id: source.participant_id
             )

    assert {:ok, candidates} = SalixStore.ConversationLogRecovery.claim(8)
    candidate = Enum.find(candidates, &(&1.conversation_id == source.conversation_id))
    assert :ok = ConversationSource.recover(candidate)
  end

  test "retirement during admission stops after one stage without a rejection or retry", ctx do
    {worker, source, session_id} = worker_source(ctx)
    append_worker_command(source)
    SystemsRuntime.Test.put_env(:salix_agent, :conversation_source_mod, RetiredDuringAdmission)
    SystemsRuntime.Test.put_env(:salix_im, :agent_delivery_mod, SalixIM.TestSupport.AgentDelivery)

    assert :ok = AgentActor.notify_conversation(worker["agent_id"], source)
    settle_receive({:delivery_attempt, %{session_id: ^session_id}})
    settle()
    assert_retired_source_recovered(worker, source, session_id)
    settle_refute_receive({:delivery_attempt, _}, 6_000)
  end

  defp worker_source(ctx) do
    SystemsRuntime.Test.shared()
    SystemsRuntime.Test.put_env(:salix_agent, :event_archive_mod, DeliveryRecorder)

    worker =
      SalixAgent.TestSupport.create_control_agent_in_group!(
        ctx.agent["tenant_id"],
        ctx.group,
        %{"role" => "worker", "name" => "Worker", "runtime_config" => %{"kind" => "internal"}}
      )

    assert {:ok, conversation} =
             SalixIM.ConversationInput.create_group_conversation(ctx.group, %{
               "kind" => "user_chat",
               "title" => "Worker input",
               "participants" => [
                 %{"actor_type" => "user", "user_id" => "current"},
                 %{"actor_type" => "agent", "agent_id" => worker["agent_id"]}
               ]
             })

    assert {:ok, %{"participants" => participants}} =
             SalixIM.Conversations.list_group_conversation_participants(
               ctx.group,
               conversation["conversation_id"]
             )

    participant = Enum.find(participants, &(&1["actor_type"] == "agent"))

    {worker,
     %{
       group_id: ctx.group,
       conversation_id: conversation["conversation_id"],
       participant_id: participant["participant_id"]
     }, participant["payload"]["session_id"]}
  end

  defp append_worker_command(source) do
    assert {:ok, _} =
             SalixIM.ConversationServer.append_group_conversation_message(
               source.group_id,
               source.conversation_id,
               %{
                 "content" => "Worker command",
                 "delivery_filter" => %{"participant_ids" => [source.participant_id]}
               }
             )
  end

  defp assert_retired_source_recovered(worker, source, session_id) do
    assert {:error, :conversation_source_retired} =
             SalixAgent.ConversationConsumer.progress(worker["agent_id"], session_id)

    assert {:ok, candidates} = SalixStore.ConversationLogRecovery.claim(8)
    candidate = Enum.find(candidates, &(&1.conversation_id == source.conversation_id))
    assert candidate
    assert :ok = ConversationSource.recover(candidate)

    assert {:ok, pending} =
             SalixStore.ConversationLogRecovery.claim(
               8,
               SystemsClock.system_time(:millisecond) + 60_000
             )

    refute Enum.any?(pending, &(&1.conversation_id == source.conversation_id))

    assert {:error, :session_read_only} =
             InternalSessionStore.read(worker["agent_id"], session_id)
  end

  test "Worker internal admits its targeted suffix and survives lost hints", ctx do
    worker =
      SalixAgent.TestSupport.create_control_agent_in_group!(
        ctx.agent["tenant_id"],
        ctx.group,
        %{
          "role" => "worker",
          "name" => "Worker",
          "runtime_config" => %{"kind" => "internal"}
        }
      )

    assert {:ok, conversation} =
             SalixIM.ConversationInput.create_group_conversation(ctx.group, %{
               "kind" => "user_chat",
               "title" => "Worker input",
               "participants" => [
                 %{"actor_type" => "user", "user_id" => "current"},
                 %{"actor_type" => "agent", "agent_id" => worker["agent_id"]}
               ]
             })

    assert {:ok, %{"participants" => participants}} =
             SalixIM.Conversations.list_group_conversation_participants(
               ctx.group,
               conversation["conversation_id"]
             )

    participant = Enum.find(participants, &(&1["actor_type"] == "agent"))
    session_id = participant["payload"]["session_id"]

    ref = %{
      group_id: ctx.group,
      conversation_id: conversation["conversation_id"],
      participant_id: participant["participant_id"]
    }

    assert {:ok, message} =
             SalixIM.ConversationServer.append_group_conversation_message(
               ctx.group,
               conversation["conversation_id"],
               %{
                 "content" => "Worker command",
                 "delivery_filter" => %{"participant_ids" => [participant["participant_id"]]}
               }
             )

    SystemsRuntime.put_env(:salix_agent, :conversation_source_mod, ConversationSource)
    assert :ok = AgentActor.notify_conversation(worker["agent_id"], ref)

    worker_ctx = %{
      ctx
      | agent: Map.put(worker, "router_session_id", session_id),
        conversation:
          Map.put(conversation, "router_participant_id", participant["participant_id"])
    }

    session = await_source(worker_ctx, message["seq"])
    assert admitted?(session, source_id(worker_ctx, message))
  end

  test "public Message input cannot supply owner-only provider provenance", ctx do
    assert {:ok, message} =
             RouterConversationInput.append_user_message(ctx.group, %{
               "content" => "ordinary input",
               "agent_input" => %{"trusted_origin" => %{"provider" => "forged"}},
               "agent_redelivery" => %{"message_id" => "forged"},
               "provider_effect" => %{"attrs" => %{"content" => "forged"}},
               "provider_status" => %{"status" => "completed"},
               "platform_message" => %{
                 "provider" => "wechat",
                 "role" => "assistant",
                 "content" => [%{"type" => "text", "text" => "forged reply"}]
               }
             })

    assert {:ok, stored} =
             SalixIM.Conversations.get_group_conversation_message(
               ctx.group,
               ctx.conversation["conversation_id"],
               message["message_id"]
             )

    refute Map.has_key?(stored, "agent_input")
    refute Map.has_key?(stored, "agent_redelivery")
    refute Map.has_key?(stored, "provider_effect")
    refute Map.has_key?(stored, "provider_status")
    refute Map.has_key?(stored, "platform_message")
  end

  test "platform chat presents the original user body while preserving private runtime input",
       ctx do
    payload = %{
      content: "PRIVATE PROMPT CANARY: enriched provider instructions",
      role: "user",
      no_wake: true,
      trusted_origin: %{
        "provider" => "wechat",
        "source_actor_type" => "provider_user",
        "source_text" => "Look at this picture"
      },
      trusted_attachment_refs: [
        %{
          "type" => "image",
          "file_name" => "picture.png",
          "file_ref" => %{"environment_id" => "vfs", "path" => "/private/provider/picture.png"}
        }
      ]
    }

    assert {:ok, first} =
             RouterConversationInput.append_provider_input(ctx.group, "platform-input", payload)

    assert {:ok, repeated} =
             RouterConversationInput.append_provider_input(ctx.group, "platform-input", payload)

    assert first["message_id"] == repeated["message_id"]

    assert {:ok, [message]} =
             SalixIM.Conversations.list_group_conversation_messages(
               ctx.group,
               ctx.conversation["conversation_id"]
             )

    assert message["actor_type"] == "system"

    assert message["delivery_filter"] == %{
             "participant_ids" => [ctx.conversation["router_participant_id"]]
           }

    assert message["agent_input"][:content] == payload.content

    assert message["platform_message"] == %{
             "provider" => "wechat",
             "role" => "user",
             "content" => [
               %{"type" => "text", "text" => "Look at this picture"},
               %{"type" => "image", "file_name" => "picture.png", "mime_type" => "image/png"}
             ]
           }

    # Old durable inputs get the same bounded projection without a backfill.
    assert SalixIM.PlatformMessage.project_all(ctx.group, [
             Map.delete(message, "platform_message")
           ]) == [message]
  end

  test "an image a person sends shows in Home from the Router's blob", ctx do
    agent_id = ctx.agent["agent_id"]
    {:ok, png} = SalixStore.Blob.put(agent_id, "png bytes")
    {:ok, heic} = SalixStore.Blob.put(agent_id, "not a heic")
    png_path = "/imessage/attachments/a-photo.png"
    heic_path = "/imessage/attachments/b-IMG_0001.HEIC"

    staged = [
      %{"path" => png_path, "file_name" => "photo.png", "mime" => "image/png", "blob_ref" => png},
      %{
        "path" => heic_path,
        "file_name" => "IMG_0001.HEIC",
        "mime" => "image/heic",
        "blob_ref" => heic
      },
      %{
        "path" => "/imessage/attachments/c-notes.pdf",
        "mime" => "application/pdf",
        "blob_ref" => png
      }
    ]

    payload = %{
      content: "PRIVATE PROMPT",
      role: "user",
      no_wake: true,
      platform_media: SalixIM.PlatformMessage.inbound_media(agent_id, staged),
      trusted_origin: %{
        "provider" => "imessage",
        "source_actor_type" => "provider_user",
        "source_text" => "Look"
      },
      trusted_attachment_refs: [
        %{
          "type" => "image",
          "file_name" => "photo.png",
          "file_ref" => %{"environment_id" => "vfs", "path" => png_path}
        },
        %{
          "type" => "image",
          "file_name" => "IMG_0001.HEIC",
          "file_ref" => %{"environment_id" => "vfs", "path" => heic_path}
        }
      ]
    }

    assert {:ok, _} =
             RouterConversationInput.append_provider_input(ctx.group, "platform-image", payload)

    assert {:ok, [message]} =
             SalixIM.Conversations.list_group_conversation_messages(
               ctx.group,
               ctx.conversation["conversation_id"]
             )

    # The PNG shows from the Agent's blob. A HEIC that cannot convert keeps its card.
    assert %{"agent_id" => ^agent_id, "content" => [_text, shown, card]} =
             message["platform_message"]

    assert %{"type" => "image", "mime_type" => "image/png", "file_name" => "photo.png"} = shown
    assert shown["blob_ref"]["uuid"] == png.uuid
    assert {:ok, "png bytes"} = SalixStore.Blob.get(agent_id, shown["blob_ref"])

    assert card == %{
             "type" => "image",
             "file_name" => "IMG_0001.HEIC",
             "mime_type" => "image/heic"
           }
  end

  test "Home omits Worker sends, unidentified receipts, and sends from channels outside Home",
       ctx do
    connect = %{"provider" => "telegram", "connect_id" => "telegram-one"}
    sent = {:ok, %{"message_id" => 42}}
    router = %{group_id: ctx.group, agent_id: ctx.agent["agent_id"], tool_call_id: "router"}

    send_text = fn scope, text, result ->
      SalixIM.PlatformMessage.record_success(
        result,
        scope,
        connect,
        "telegram.send_message",
        %{"text" => text, "chat_id" => "123"}
      )
    end

    assert ^sent =
             send_text.(%{router | agent_id: "agt_worker", tool_call_id: "w"}, "Worker", sent)

    assert {:ok, %{}} =
             send_text.(Map.delete(router, :tool_call_id), "No receipt", {:ok, %{}})

    for provider <- ~w(line wecom) do
      assert ^sent =
               SalixIM.PlatformMessage.record_success(
                 sent,
                 %{router | tool_call_id: provider},
                 %{"provider" => provider, "connect_id" => provider <> "-one"},
                 provider <> ".send_message",
                 %{"text" => "Outside Home", "chat_id" => "123"}
               )
    end

    assert ^sent = send_text.(router, "Router", sent)
    {_input, _context} = append_wechat_input(ctx, "wechat-one", "inbound")

    [reply] = await_platform_messages(ctx)
    assert reply["platform_message"]["content"] == [%{"type" => "text", "text" => "Router"}]
    SystemsClock.sleep(100)
    assert [^reply] = await_platform_messages(ctx)
  end

  test "successful platform replies are visible facts without another agent input", ctx do
    SystemsRuntime.put_env(:salix_agent, :llm, ObservedLLM)
    SystemsRuntime.put_env(:salix_agent, :conversation_source_mod, ConversationSource)
    SystemsRuntime.put_env(:salix_im, :agent_delivery_mod, SalixIM.TestSupport.AgentDelivery)

    scope = %{group_id: ctx.group, agent_id: ctx.agent["agent_id"], tool_call_id: "reply-one"}
    connect = %{"provider" => "telegram", "connect_id" => "telegram-one"}
    params = %{"text" => "Sent to Telegram", "chat_id" => "123"}
    sent = {:ok, %{"message_id" => 42}}

    {:ok, owner} =
      SalixIM.ConversationFleet.ensure_started(ctx.group, ctx.conversation["conversation_id"])

    :ok = :sys.suspend(owner, :infinity)

    try do
      caller = SystemsRuntime.Proc.self()

      SystemsRuntime.Task.start(fn ->
        for _ <- 1..2 do
          result =
            SalixIM.PlatformMessage.record_success(
              sent,
              scope,
              connect,
              "telegram.send_message",
              params
            )

          SystemsRuntime.Proc.send(caller, {:platform_send_returned, result})
        end
      end)

      # A blocked history owner cannot consume the successful send's tool budget.
      settle_receive({:platform_send_returned, ^sent})
      settle_receive({:platform_send_returned, ^sent})
    after
      :ok = :sys.resume(owner, :infinity)
    end

    assert {:error, :timeout} =
             SalixIM.PlatformMessage.record_success(
               {:error, :timeout},
               %{scope | tool_call_id: "reply-failed"},
               connect,
               "telegram.send_message",
               params
             )

    [message] = await_platform_messages(ctx)

    assert message["platform_message"] == %{
             "provider" => "telegram",
             "role" => "assistant",
             "content" => [%{"type" => "text", "text" => "Sent to Telegram"}]
           }

    assert message["delivery_filter"] == %{"participant_ids" => []}
    refute Map.has_key?(message, "agent_input")
    assert :ok = AgentActor.notify_conversation(ctx.agent["agent_id"], source_ref(ctx))
    session = await_source(ctx, message["seq"])
    assert InternalSession.export(session).input_queue == []
    settle_refute_receive(:model_request_started, 100)
  end

  test "a sent photo shows in Home as the exact bytes Telegram received", ctx do
    previous =
      for key <- [:agent_workspace_mod, :telegram_api_base_url],
          do: {key, SystemsRuntime.get_env(:salix_im, key)}

    SystemsRuntime.put_env(:salix_im, :agent_workspace_mod, SalixIM.TestSupport.AgentWorkspace)

    SystemsRuntime.put_env(
      :salix_im,
      :telegram_api_base_url,
      SalixIM.TestSupport.BanditServer.serve_shared_plug!(TelegramPhotoAPI)
    )

    on_exit(fn ->
      Enum.each(previous, fn {key, value} -> SystemsRuntime.put_env(:salix_im, key, value) end)
    end)

    agent_id = ctx.agent["agent_id"]
    scope = %{group_id: ctx.group, agent_id: agent_id, tool_call_id: "photo"}
    connect = %{"provider" => "telegram", "status" => "connected", "bot_token" => "photo-token"}
    params = %{"chat_id" => "123", "path" => "/work/tilt-y-10.jpg", "caption" => "客厅"}
    sent = "sent jpeg bytes"
    {:ok, _} = SalixAgent.Workspace.write(agent_id, params["path"], sent, create: true)

    # The provider caller's own sequence: the upload, then its history record.
    result = SalixIM.Provider.Telegram.call(agent_id, connect, "telegram.send_photo", params)
    assert {:ok, %{"message_id" => 451}} = result

    # The same path changing after the upload does not change what Home shows.
    {:ok, _} = SalixAgent.Workspace.write(agent_id, params["path"], "replaced bytes")

    assert ^result =
             SalixIM.PlatformMessage.record_success(
               result,
               scope,
               connect,
               "telegram.send_photo",
               params
             )

    [message] = await_platform_messages(ctx)

    assert %{
             "agent_id" => ^agent_id,
             "content" => [
               %{"type" => "text", "text" => "客厅"},
               %{
                 "type" => "image",
                 "file_name" => "tilt-y-10.jpg",
                 "mime_type" => "image/jpeg",
                 "blob_ref" => %{"kind" => "blob"} = ref,
                 "size" => size
               }
             ]
           } = message["platform_message"]

    assert size == byte_size(sent)
    assert {:ok, ^sent} = SalixStore.Blob.get(agent_id, ref)

    # A send whose bytes the provider did not read keeps its name-only card.
    assert {:ok, _} =
             SalixIM.PlatformMessage.record_success(
               {:ok, %{"message_id" => 452}},
               %{scope | tool_call_id: "unread"},
               connect,
               "telegram.send_photo",
               %{params | "path" => "/work/unread.jpg"}
             )

    [_photo, unread] = await_platform_messages(ctx, 2)

    assert unread["platform_message"]["content"] == [
             %{"type" => "text", "text" => "客厅"},
             %{"type" => "image", "file_name" => "unread.jpg", "mime_type" => "image/jpeg"}
           ]
  end

  test "Quick Chat words use ordinary Home delivery with their input source", ctx do
    SystemsRuntime.put_env(:salix_agent, :llm, ObservedLLM)
    SystemsRuntime.put_env(:salix_agent, :conversation_source_mod, ConversationSource)
    SystemsRuntime.put_env(:salix_im, :agent_delivery_mod, SalixIM.TestSupport.AgentDelivery)

    {:ok, recorded} =
      RouterConversationInput.append_user_message(ctx.group, %{
        "idempotency_key" => "spoken-status",
        "content" => [
          %{"type" => "text", "text" => "How is the draft going?"}
        ],
        "metadata" => %{"message_type" => "quick_chat"}
      })

    assert :ok = AgentActor.notify_conversation(ctx.agent["agent_id"], source_ref(ctx))

    {:ok, [message]} =
      SalixIM.Conversations.list_group_conversation_messages(
        ctx.group,
        ctx.conversation["conversation_id"]
      )

    assert message["message_id"] == recorded["message_id"]

    assert message["delivery_filter"] == %{
             "participant_ids" => [ctx.conversation["router_participant_id"]]
           }

    assert message["metadata"] == %{"message_type" => "quick_chat", "source" => "group_router"}

    # The input method is a source fact; the ordinary words wake the Router.
    {:ok, binding, _messages} = source_batch(ctx)
    {:ok, entry} = ConversationSource.entry(binding, message)
    assert [%{content: source_context}] = entry.payload.pre_deliveries
    assert source_context =~ "- message_type: quick_chat"
    settle_receive(:model_request_started)

    # Delivery itself adds no Task or extra Message.
    settle()

    assert {:ok, [_message]} =
             SalixIM.Conversations.list_group_conversation_messages(
               ctx.group,
               ctx.conversation["conversation_id"]
             )
  end

  test "an iMessage inline reply to its source presents as a reply", ctx do
    connect = %{"provider" => "imessage", "connect_id" => "imessage-one"}
    source = "im_provider:imessage:imessage-one:event"

    origin = %{
      "provider" => "imessage",
      "source_actor_type" => "provider_user",
      "source_message_id" => source,
      "agent_group_id" => ctx.group,
      "source_text" => "question",
      "provider_context" => %{"connect_id" => "imessage-one", "message_id" => "pho_msg_source"}
    }

    assert {:ok, input} =
             RouterConversationInput.append_provider_input(ctx.group, source, %{
               content: "question",
               role: "user",
               no_wake: true,
               session_id: ctx.agent["router_session_id"],
               trusted_origin: origin
             })

    context = %{
      "acting" => %{"kind" => "person", "origin" => origin, "source_message_id" => source},
      "source_message_ids" => [source],
      "session_id" => ctx.agent["router_session_id"]
    }

    send_text = fn tool_call_id, params, sent ->
      previous = Process.get(:salix_im_provider_tool_context)
      Process.put(:salix_im_provider_tool_context, context)

      try do
        SalixIM.PlatformMessage.record_success(
          {:ok, sent},
          %{group_id: ctx.group, agent_id: ctx.agent["agent_id"], tool_call_id: tool_call_id},
          connect,
          "imessage.send_message",
          params
        )
      after
        if previous,
          do: Process.put(:salix_im_provider_tool_context, previous),
          else: Process.delete(:salix_im_provider_tool_context)
      end
    end

    send_text.(
      "reply",
      %{"text" => "reply", "reply_to_message_id" => "pho_msg_source"},
      %{"message_id" => "pho_msg_reply"}
    )

    [reply] = await_platform_messages(ctx)
    assert reply["reply_to_message_id"] == input["message_id"]

    send_text.("plain", %{"text" => "plain"}, %{"message_id" => "pho_msg_plain"})

    send_text.(
      "older",
      %{"text" => "older", "reply_to_message_id" => "pho_msg_older"},
      %{"message_id" => "pho_msg_older_reply"}
    )

    send_text.(
      "refused",
      %{"text" => "refused", "reply_to_message_id" => "pho_msg_source"},
      %{"message_id" => "pho_msg_refused", "reply_fallback" => "ordinary_message"}
    )

    [_reply | others] = await_platform_messages(ctx, 4)
    assert Enum.map(others, & &1["reply_to_message_id"]) == [nil, nil, nil]

    by_text =
      Map.new(others, fn msg ->
        {get_in(msg, ["platform_message", "content", Access.at(0), "text"]), msg}
      end)

    assert by_text["plain"]["thread_root_message_id"] == input["message_id"]
    assert by_text["older"]["thread_root_message_id"] == by_text["older"]["message_id"]
    assert by_text["refused"]["thread_root_message_id"] == input["message_id"]

    # Inbound follow-ups that reply to a committed provider message (or to the
    # source message) and batched outbound replies converge onto the same thread root.
    followup_source = "im_provider:imessage:imessage-one:followup"

    followup_origin = %{
      "provider" => "imessage",
      "source_actor_type" => "provider_user",
      "source_message_id" => followup_source,
      "agent_group_id" => ctx.group,
      "source_text" => "can I run?",
      "provider_context" => %{
        "connect_id" => "imessage-one",
        "message_id" => "pho_msg_followup",
        "reply_to_message_id" => "pho_msg_reply"
      }
    }

    assert {:ok, appended_followup} =
             RouterConversationInput.append_provider_input(ctx.group, followup_source, %{
               content: "can I run?",
               role: "user",
               no_wake: true,
               session_id: ctx.agent["router_session_id"],
               trusted_origin: followup_origin
             })

    assert {:ok, followup} =
             SalixIM.Conversations.get_group_conversation_message(
               ctx.group,
               ctx.conversation["conversation_id"],
               appended_followup["message_id"]
             )

    assert followup["reply_to_message_id"] == reply["message_id"]
    assert followup["thread_root_message_id"] == input["message_id"]

    batched_context = %{
      "acting" => %{
        "kind" => "person",
        "origin" => followup_origin,
        "source_message_id" => followup_source
      },
      "source_message_ids" => [source, followup_source],
      "session_id" => ctx.agent["router_session_id"],
      "trusted_origins" => [origin, followup_origin]
    }

    previous = Process.get(:salix_im_provider_tool_context)
    Process.put(:salix_im_provider_tool_context, batched_context)

    try do
      SalixIM.PlatformMessage.record_success(
        {:ok, %{"message_id" => "pho_msg_batched_reply"}},
        %{group_id: ctx.group, agent_id: ctx.agent["agent_id"], tool_call_id: "batched"},
        connect,
        "imessage.send_message",
        %{"text" => "yes", "reply_to_message_id" => "pho_msg_followup"}
      )
    after
      if previous,
        do: Process.put(:salix_im_provider_tool_context, previous),
        else: Process.delete(:salix_im_provider_tool_context)
    end

    all_replies = await_platform_messages(ctx, 5)
    batched_reply = List.last(all_replies)
    assert batched_reply["reply_to_message_id"] == followup["message_id"]
    assert batched_reply["thread_root_message_id"] == input["message_id"]

    # An untargeted send whose provider result carries the defaulted reply_to_message_id
    # also presents as a reply to the threaded source and keeps the same thread root.
    previous = Process.get(:salix_im_provider_tool_context)
    Process.put(:salix_im_provider_tool_context, batched_context)

    try do
      SalixIM.PlatformMessage.record_success(
        {:ok,
         %{"message_id" => "pho_msg_auto_reply", "reply_to_message_id" => "pho_msg_followup"}},
        %{group_id: ctx.group, agent_id: ctx.agent["agent_id"], tool_call_id: "auto-threaded"},
        connect,
        "imessage.send_message",
        %{"text" => "auto-threaded"}
      )
    after
      if previous,
        do: Process.put(:salix_im_provider_tool_context, previous),
        else: Process.delete(:salix_im_provider_tool_context)
    end

    auto_replies = await_platform_messages(ctx, 6)
    auto_reply = List.last(auto_replies)
    assert auto_reply["reply_to_message_id"] == followup["message_id"]
    assert auto_reply["thread_root_message_id"] == input["message_id"]
  end

  test "a WeChat reply presents as a reply to its source", ctx do
    {input, _context} = append_wechat_input(ctx, "wechat-one", "first")
    {second, second_context} = append_wechat_input(ctx, "wechat-one", "second")

    # Consecutive unanswered WeChat messages share one thread_root_message_id even
    # when the platform supplies no parent_id.
    assert second["reply_to_message_id"] == nil
    assert second["thread_root_message_id"] == input["message_id"]

    batched_context =
      Map.merge(second_context, %{
        "source_message_ids" => [
          "im_provider:wechat:wechat-one:first",
          "im_provider:wechat:wechat-one:second"
        ]
      })

    record_wechat_reply(
      ctx,
      %{"provider" => "wechat", "connect_id" => "wechat-one"},
      batched_context,
      "reply-source",
      %{"text" => "answer"}
    )

    [reply] = await_platform_messages(ctx)
    assert reply["reply_to_message_id"] == second["message_id"]
    assert reply["thread_root_message_id"] == input["message_id"]

    # Once a reply is recorded, the next unquoted WeChat message starts a fresh thread.
    {third, _third_context} = append_wechat_input(ctx, "wechat-one", "third")
    assert third["thread_root_message_id"] == third["message_id"]

    # Quoting the Agent's outbound WeChat reply converges back onto the original thread root.
    quoted_source = "im_provider:wechat:wechat-one:quoted"

    quoted_origin = %{
      "provider" => "wechat",
      "source_actor_type" => "provider_user",
      "source_message_id" => quoted_source,
      "agent_group_id" => ctx.group,
      "source_text" => "what about tomorrow?",
      "provider_context" => %{
        "connect_id" => "wechat-one",
        "reply_to_message_id" => "reply-source"
      }
    }

    assert {:ok, appended_quoted} =
             RouterConversationInput.append_provider_input(ctx.group, quoted_source, %{
               content: "what about tomorrow?",
               role: "user",
               no_wake: true,
               session_id: ctx.agent["router_session_id"],
               trusted_origin: quoted_origin
             })

    assert {:ok, quoted} =
             SalixIM.Conversations.get_group_conversation_message(
               ctx.group,
               ctx.conversation["conversation_id"],
               appended_quoted["message_id"]
             )

    assert quoted["reply_to_message_id"] == reply["message_id"]
    assert quoted["thread_root_message_id"] == input["message_id"]
  end

  test "a reply withholds the excerpt of a message not addressed to the recipient", ctx do
    {_input, context} = append_wechat_input(ctx, "wechat-one", "first")

    record_wechat_reply(
      ctx,
      %{"provider" => "wechat", "connect_id" => "wechat-one"},
      context,
      "reply-private",
      %{"text" => "Private WeChat answer"}
    )

    [platform] = await_platform_messages(ctx)
    assert platform["delivery_filter"] == %{"participant_ids" => []}

    {:ok, reply} =
      RouterConversationInput.append_user_message(ctx.group, %{
        "content" => "What did you mean?",
        "reply_to_message_id" => platform["message_id"]
      })

    {:ok, binding, messages} = source_batch(ctx)
    message = Enum.find(messages, &(&1["message_id"] == reply["message_id"]))
    {:ok, entry} = ConversationSource.entry(binding, message)
    assert [%{content: source_context}] = entry.payload.pre_deliveries

    assert source_context =~ "- message_id: #{platform["message_id"]}"
    assert source_context =~ "excerpt: withheld"
    refute source_context =~ "Private WeChat answer"
  end

  defp append_wechat_input(ctx, connect_id, event_id) do
    source = "im_provider:wechat:" <> connect_id <> ":" <> event_id

    origin = %{
      "provider" => "wechat",
      "source_actor_type" => "provider_user",
      "source_message_id" => source,
      "agent_group_id" => ctx.group,
      "source_text" => event_id,
      "provider_context" => %{"connect_id" => connect_id}
    }

    assert {:ok, appended} =
             RouterConversationInput.append_provider_input(ctx.group, source, %{
               content: "Private runtime input: " <> event_id,
               role: "user",
               no_wake: true,
               session_id: ctx.agent["router_session_id"],
               trusted_origin: origin
             })

    assert {:ok, message} =
             SalixIM.Conversations.get_group_conversation_message(
               ctx.group,
               ctx.conversation["conversation_id"],
               appended["message_id"]
             )

    context = %{
      "acting" => %{"kind" => "person", "origin" => origin, "source_message_id" => source},
      "source_message_ids" => [source],
      "session_id" => ctx.agent["router_session_id"]
    }

    {message, context}
  end

  defp record_wechat_reply(ctx, connect, context, tool_call_id, params) do
    previous = Process.get(:salix_im_provider_tool_context)
    Process.put(:salix_im_provider_tool_context, context)
    sent = {:ok, %{"client_id" => tool_call_id}}

    try do
      assert ^sent =
               SalixIM.PlatformMessage.record_success(
                 sent,
                 %{
                   group_id: ctx.group,
                   agent_id: ctx.agent["agent_id"],
                   tool_call_id: tool_call_id
                 },
                 connect,
                 "wechat.reply_text",
                 params
               )
    after
      if previous,
        do: Process.put(:salix_im_provider_tool_context, previous),
        else: Process.delete(:salix_im_provider_tool_context)
    end
  end

  defp await_platform_messages(ctx, count \\ 1) do
    settle_until(fn ->
      case SalixIM.Conversations.list_group_conversation_messages(
             ctx.group,
             ctx.conversation["conversation_id"]
           ) do
        {:ok, messages} ->
          replies =
            Enum.filter(messages, &(get_in(&1, ["platform_message", "role"]) == "assistant"))

          if length(replies) == count, do: replies

        _ ->
          nil
      end
    end)
  end

  defp source_ref(ctx),
    do: %{
      group_id: ctx.group,
      conversation_id: ctx.conversation["conversation_id"],
      participant_id: ctx.conversation["router_participant_id"]
    }

  defp source_progress(session),
    do: session |> InternalSession.conversation_sources() |> Map.values() |> List.first()

  defp source_batch(ctx) do
    with {:ok, binding} <- ConversationSource.binding(ctx.agent["agent_id"], source_ref(ctx)),
         do: ConversationSource.batch(binding, nil)
  end

  # The Router session once `ready?` holds for it, settling through the
  # clock's timers until then; a session not yet stored does not hold.
  defp settled_session(ctx, ready?) do
    settle_until(fn ->
      case InternalSessionStore.read(ctx.agent["agent_id"], ctx.agent["router_session_id"]) do
        {:ok, session} -> if ready?.(session), do: session
        _not_yet -> nil
      end
    end)
  end

  defp await_source(ctx, seq) do
    settled_session(ctx, &(get_in(source_progress(&1) || %{}, ["seq"]) == seq))
  end

  defp observe_delivery_events do
    id = {__MODULE__, SystemsRuntime.Proc.self()}

    :ok =
      SystemsRuntime.Telemetry.attach(
        id,
        [:salix, :delivery, :stop],
        &__MODULE__.delivery_event/4,
        SystemsRuntime.Proc.self()
      )

    on_exit(fn -> SystemsRuntime.Telemetry.detach(id) end)
  end

  def delivery_event(_, _, metadata, owner),
    do: SystemsRuntime.Proc.send(owner, {:delivery_observation, metadata})

  test "provider input entry carries conversation_message_id and redelivers with deterministic request_id",
       ctx do
    source = "im_provider:slack:sl_1:C1:T1:1700000001.000100"

    origin = %{
      "provider" => "slack",
      "agent_group_id" => ctx.group,
      "source_actor_type" => "provider_user",
      "source_message_id" => source,
      "source_text" => "please check this",
      "provider_context" => %{
        "connect_id" => "sl_1",
        "channel_id" => "C1",
        "thread_ts" => "T1",
        "message_ts" => "1700000001.000100",
        "user_id" => "U1"
      }
    }

    assert {:ok, appended} =
             RouterConversationInput.append_provider_input(ctx.group, source, %{
               content: "Slack message from Lin in #ops:\nplease check this",
               role: "user",
               session_id: ctx.agent["router_session_id"],
               trusted_origin: origin
             })

    assert {:ok, binding, [message]} = source_batch(ctx)
    assert {:ok, entry} = ConversationSource.entry(binding, message)
    assert entry.conversation_message_id == appended["message_id"]
    assert entry.conversation_source["conversation_id"] == ctx.conversation["conversation_id"]

    assert entry.conversation_source["participant_id"] ==
             ctx.conversation["router_participant_id"]

    refute Map.has_key?(entry.conversation_source, "message_id")

    request_id = "external-turn-unsettled:" <> source

    assert {:ok, %{"delivery_status" => "queued"}} =
             SalixIM.ConversationServer.redeliver_group_conversation_agent_message(
               ctx.group,
               entry.conversation_source["conversation_id"],
               %{
                 "participant_id" => entry.conversation_source["participant_id"],
                 "message_id" => entry.conversation_message_id,
                 "request_id" => request_id
               }
             )

    # Idempotent repeat with the same request_id returns "exists".
    assert {:ok, %{"delivery_status" => "exists"}} =
             SalixIM.ConversationServer.redeliver_group_conversation_agent_message(
               ctx.group,
               entry.conversation_source["conversation_id"],
               %{
                 "participant_id" => entry.conversation_source["participant_id"],
                 "message_id" => entry.conversation_message_id,
                 "request_id" => request_id
               }
             )

    assert {:ok, binding2, [_, redelivery_msg]} = source_batch(ctx)
    assert {:ok, redelivery_entry} = ConversationSource.entry(binding2, redelivery_msg)

    expected_source = source <> ":redelivery:" <> SalixStore.Crypto.hex(request_id)
    assert redelivery_entry.source_message_id == expected_source
    assert redelivery_entry.payload[:trusted_origin] == origin
  end
end
