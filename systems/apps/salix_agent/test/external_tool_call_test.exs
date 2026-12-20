defmodule SalixAgent.ExternalToolCallTest do
  # A CMFT tool call resolves its inputs' provenance without the Session:
  # each input's dedupe row keeps its trusted origin when the input is staged.
  use SystemsClock.Case, async: false

  alias SalixAgent.{AgentActor, ExternalToolCall, InternalSession, InternalSessionStore}
  alias SalixAgent.AgentActor.SessionDelivery

  # The CMFT inbound dispatcher of the test: the station acks at once.
  defmodule Dispatcher do
    def maybe_dispatch_staged_delivery(_agent_id, _entry, _opts),
      do: {:cmft_forward, fn -> {:ok, %{"ok" => true}} end}
  end

  @session "ses1_0000000000000092011"

  setup do
    previous = SystemsRuntime.get_env(:salix_agent, :cmft_inbound_dispatcher)
    SystemsRuntime.put_env(:salix_agent, :cmft_inbound_dispatcher, Dispatcher)

    on_exit(fn ->
      if previous,
        do: SystemsRuntime.put_env(:salix_agent, :cmft_inbound_dispatcher, previous),
        else: SystemsRuntime.delete_env(:salix_agent, :cmft_inbound_dispatcher)
    end)

    SalixAgent.TestSupport.stop_all_agents()
    agent_id = SalixAgent.TestSupport.new_agent_id()
    SalixAgent.TestSupport.create_control_agent!(agent_id)
    %{agent_id: agent_id}
  end

  defp origin(source, thread) do
    %{
      "provider" => "slack",
      "source_message_id" => source,
      "source_actor_type" => "provider_user",
      "provider_context" => %{"connect_id" => "sl_1", "channel_id" => "C1", "thread_ts" => thread}
    }
  end

  # A CMFT input; `via: :session` stages it on the Session's owner, as
  # inputs were before CMFT stopped writing the Session: such a Session holds
  # the current turn that rows written before they kept provenance fall back
  # to.
  defp stage(agent_id, source, thread, opts \\ []) do
    payload = %{
      session_id: @session,
      kind: "user",
      role: Keyword.get(opts, :role, "user"),
      content: "input " <> source,
      trusted_origin: Keyword.get(opts, :origin, origin(source, thread))
    }

    case Keyword.get(opts, :via) do
      :session ->
        entry = %{
          source_message_id: source,
          activate_on_admission: false,
          payload: Map.merge(payload, %{no_wake: true, cmft_handled: true})
        }

        assert {:ok, :committed} =
                 SalixAgent.InternalSessionFleet.stage_delivery(agent_id, @session, entry)

        {:ok, _} = SalixAgent.TestSupport.SessionFixture.absorb_queued(agent_id, @session)

      nil ->
        assert {:ok, :committed, []} =
                 SessionDelivery.stage(
                   agent_id,
                   %{source_message_id: source, payload: payload},
                   cmft_check: true
                 )
    end
  end

  # A capability request store that reports the Session's record of the call
  # at the moment the request a callback completes is created.
  defmodule ObservingCapabilityStore do
    def create_capability_request(attrs) do
      agent_id = attrs["source_agent_id"] || attrs[:source_agent_id]
      session_id = attrs["source_session_id"] || attrs[:source_session_id]
      id = attrs["tool_call_id"] || attrs[:tool_call_id]
      {:ok, session} = SalixAgent.InternalSessionStore.read(agent_id, session_id)
      record = SalixAgent.InternalSession.lookup_async_call(session, id)
      {:ok, request} = SalixAgent.CapabilityRequests.create_capability_request(attrs)
      owner = SystemsRuntime.get_env(:salix_agent, :external_tool_call_test_pid)
      SystemsRuntime.Proc.send(owner, {:capability_created, record, request})
      {:ok, request}
    end

    def reconcile_capability_request(agent_id, session_id, id, result),
      do:
        SalixAgent.CapabilityRequests.reconcile_capability_request(
          agent_id,
          session_id,
          id,
          result
        )
  end

  # Queries that read the Session itself: its row or its records.
  defp session_reads(fun) do
    counter = :counters.new(1, [])
    handler = {__MODULE__, SystemsRuntime.Proc.make_ref()}

    :telemetry.attach(
      handler,
      [:salix_store, :repo, :query],
      fn _event, _measurements, metadata, counter ->
        if (metadata.query || "") =~ ~r/\bsalix_session(s|_records)\b/,
          do: :counters.add(counter, 1, 1)
      end,
      counter
    )

    try do
      result = fun.()
      {result, :counters.get(counter, 1)}
    after
      :telemetry.detach(handler)
    end
  end

  test "a batch resolves each staged input's origin from its dedupe row; a foreign id has none",
       %{agent_id: agent_id} do
    stage(agent_id, "src_a", "T1")
    stage(agent_id, "src_b", "T1")
    stage(agent_id, "src_c", "T2")

    {{:ok, origins, info}, reads} =
      session_reads(fn ->
        ExternalToolCall.resolve_origins(agent_id, @session, ["src_a", "src_c", "src_forged"])
      end)

    assert reads == 0
    assert origins == %{"src_a" => origin("src_a", "T1"), "src_c" => origin("src_c", "T2")}

    assert info == %{inputs: ["src_a", "src_c"], session_read: false}

    # Another Session's input is foreign here.
    assert {:ok, %{}, %{inputs: []}} =
             ExternalToolCall.resolve_origins(agent_id, "ses1_0000000000000092099", ["src_a"])

    # An origin the caller already holds is taken as is.
    inline = %{"src_b" => %{"provider" => "internal", "source_message_id" => "src_b"}}

    assert {:ok, %{"src_b" => %{"provider" => "internal"}}, _} =
             ExternalToolCall.resolve_origins(agent_id, @session, ["src_b"], inline)

    # The person and the reply destination as a Session tool call binds them:
    # one thread names its latest origin, two threads none.
    bind = fn ids ->
      {:ok, origins, _} = ExternalToolCall.resolve_origins(agent_id, @session, ids)

      SalixAgent.SessionToolExecution.bind_requester(
        %{trusted_origins: Enum.map(ids, &origins[&1])},
        ["src_b"],
        origins["src_b"]
      )
    end

    assert bind.(["src_a", "src_b"]).reply_origin == origin("src_b", "T1")
    assert bind.(["src_a", "src_b", "src_c"]).reply_origin == nil
    assert SalixStore.ActingPerson.origin(bind.(["src_b", "src_c"])) == origin("src_b", "T1")
  end

  test "an input accepted before its row kept provenance falls back to the Session's current turn",
       %{agent_id: agent_id} do
    stage(agent_id, "src_old", "T1", via: :session)

    SalixStore.Repo.query!(
      "UPDATE salix_session_input_dedupe SET provenance = NULL WHERE agent_id = $1 AND session_id = $2",
      [agent_id, @session]
    )

    assert {:ok, %{"src_old" => nil}} =
             InternalSessionStore.PG.load_dedupe_provenance(agent_id, @session, ["src_old"])

    assert {:ok, %{"src_old" => origin}, %{inputs: ["src_old"], session_read: true}} =
             ExternalToolCall.resolve_origins(agent_id, @session, ["src_old", "src_forged"])

    assert origin == origin("src_old", "T1")
  end

  test "rows that kept no provenance resolve from one read of the Session, however many",
       %{agent_id: agent_id} do
    ids = for n <- 1..4, do: "src_old_#{n}"
    Enum.each(ids, &stage(agent_id, &1, "T1", via: :session))

    SalixStore.Repo.query!(
      "UPDATE salix_session_input_dedupe SET provenance = NULL WHERE agent_id = $1 AND session_id = $2",
      [agent_id, @session]
    )

    {{:ok, one, _}, one_reads} =
      session_reads(fn -> ExternalToolCall.resolve_origins(agent_id, @session, ["src_old_1"]) end)

    {{:ok, all, _}, all_reads} =
      session_reads(fn -> ExternalToolCall.resolve_origins(agent_id, @session, ids) end)

    assert Map.keys(one) == ["src_old_1"]
    assert all == Map.new(ids, &{&1, origin(&1, "T1")})
    assert one_reads > 0 and all_reads == one_reads
  end

  test "a long message keeps its whole origin, and resolves after its turn is acknowledged",
       %{agent_id: agent_id} do
    long = Map.put(origin("src_long", "T1"), "source_text", String.duplicate("x", 19_000))
    stage(agent_id, "src_long", "T1", origin: long, via: :session)

    # Past a row's 256 KiB, the text is cut on a character boundary.
    huge = Map.put(origin("src_huge", "T1"), "source_text", String.duplicate("é", 140_000))
    stage(agent_id, "src_huge", "T1", origin: huge, via: :session)

    assert {:ok, %{"src_long" => %{"origin" => ^long}, "src_huge" => %{"origin" => cut}}} =
             InternalSessionStore.PG.load_dedupe_provenance(agent_id, @session, [
               "src_long",
               "src_huge"
             ])

    assert String.valid?(cut["source_text"]) and byte_size(cut["source_text"]) <= 4_096
    assert byte_size(cut["source_text"]) >= 4_095
    assert Map.delete(cut, "source_text") == Map.delete(huge, "source_text")

    # The external turn ends: the inputs are acknowledged and leave the
    # Session's current turn. Their provenance stays.
    future = SystemsClock.system_time(:millisecond) + 60_000

    assert {:ok, _} =
             SalixAgent.InternalSessionFleet.ack_external_input(agent_id, @session, %{
               before_ms: future
             })

    {:ok, session} = InternalSessionStore.read(agent_id, @session)
    assert InternalSession.current_turn_trusted_origins(session, ["src_long"]) == []

    {{:ok, origins, %{session_read: false}}, 0} =
      session_reads(fn ->
        ExternalToolCall.resolve_origins(agent_id, @session, ["src_long", "src_huge"])
      end)

    assert origins == %{"src_long" => long, "src_huge" => cut}
  end

  test "a row that kept no provenance resolves by its envelope id, even when its origin names none",
       %{agent_id: agent_id} do
    bare = %{"provider" => "internal", "conversation_id" => "c1"}
    stage(agent_id, "src_bare", "T1", origin: bare, via: :session)

    SalixStore.Repo.query!(
      "UPDATE salix_session_input_dedupe SET provenance = NULL WHERE agent_id = $1 AND session_id = $2",
      [agent_id, @session]
    )

    assert {:ok, %{"src_bare" => ^bare}, %{session_read: true}} =
             ExternalToolCall.resolve_origins(agent_id, @session, ["src_bare"])
  end

  test "only a user input's kept origin is used, so only its command authority grants organization scopes",
       %{agent_id: agent_id} do
    commanded = fn source ->
      %{
        "provider" => "internal",
        "source_message_id" => source,
        "authority" => %{"integrity" => "command"},
        "meeting_preparation" => %{"meeting_plan_id" => "mp_1"}
      }
    end

    stage(agent_id, "src_user", "T1", origin: commanded.("src_user"))
    stage(agent_id, "src_other", "T1", origin: commanded.("src_other"))

    assert {:ok, %{"src_user" => %{"role" => "user", "origin" => %{}}}} =
             InternalSessionStore.PG.load_dedupe_provenance(agent_id, @session, ["src_user"])

    # A row of an input in another role (the kernel stages only `user` and
    # `summary` messages; the Session gives only `user` ones an origin).
    SalixStore.Repo.query!(
      "UPDATE salix_session_input_dedupe SET provenance = jsonb_set(provenance, '{role}', '\"summary\"') WHERE agent_id = $1 AND session_id = $2 AND provenance->'origin'->>'source_message_id' = 'src_other'",
      [agent_id, @session]
    )

    {{:ok, origins, info}, reads} =
      session_reads(fn ->
        ExternalToolCall.resolve_origins(agent_id, @session, ["src_user", "src_other"])
      end)

    assert reads == 0
    assert Map.keys(origins) == ["src_user"]
    assert info.inputs == ["src_user", "src_other"]

    assert ExternalToolCall.organization_scopes(Map.values(origins), "meeting_preparation") ==
             [%{"meeting_plan_id" => "mp_1"}]

    plain = Map.delete(commanded.("x"), "authority")
    assert ExternalToolCall.organization_scopes([plain], "meeting_preparation") == []
  end

  test "a provenance or Session read that fails ends the call before the tool runs",
       %{agent_id: agent_id} do
    # A key Postgres refuses: the dedupe read fails.
    assert {:error, {:provenance_unavailable, _}} =
             ExternalToolCall.resolve_origins("agt\0bad", @session, ["src_a"])

    # No input named and no Session to take its current turn from.
    assert {:error, {:provenance_unavailable, _}} =
             ExternalToolCall.execute(
               agent_id,
               "ses1_0000000000000092077",
               "fs.write_file",
               %{"path" => "/never.md", "content" => "x"},
               role: "router",
               requester_source_message_ids: []
             )

    assert {:error, _} = SalixAgent.FileBackend.stat(%{agent_id: agent_id}, "/never.md")
  end

  test "a call during the machine's turn is the turn's step; a send reads as composing",
       %{agent_id: agent_id} do
    stage(agent_id, "src_a", "T1")

    call = fn tool, args ->
      ExternalToolCall.execute(agent_id, @session, tool, args,
        role: "router",
        source_message_ids: ["src_a"],
        requester_source_message_ids: ["src_a"]
      )
    end

    activity = fn ->
      {:ok, snapshot} = AgentActor.participant_realtime_snapshot(agent_id, @session)
      snapshot["activity"]
    end

    # Outside a turn a call shows nothing.
    assert {:ok, _} = call.("fs.write_file", %{"path" => "/a.md", "content" => "x"})
    assert activity.() == nil

    {:ok, _} = AgentActor.external_activity(agent_id, @session, "working", nil)

    _ = call.("fs.read_file", %{"path" => "/notes/plan.md"})

    assert %{
             "phase" => "execution",
             "status" => "running",
             "summary_class" => "public",
             "runtime_kind" => "external",
             "tool_name" => "fs.read_file",
             "tool_call_id" => "http-tool:" <> _,
             "target" => "plan.md"
           } = activity.()

    # The machine's reply goes out through a send tool: the turn composes.
    _ = call.("im_api.slack.reply_message", %{"text" => "done"})
    assert %{"phase" => "messaging", "runtime_kind" => "external"} = activity.()

    {:ok, _} = AgentActor.external_activity(agent_id, @session, "idle", nil)
    assert {:ok, _} = call.("fs.write_file", %{"path" => "/b.md", "content" => "x"})
    assert activity.() == nil
  end

  test "a call in a turn with a finished meeting origin can create a schedule",
       %{agent_id: agent_id} do
    source = "meeting-activation:mtg_cmft"

    stage(agent_id, source, nil,
      origin: %{
        "provider" => "feishu",
        "source_message_id" => source,
        "source_actor_type" => "provider_system",
        "provider_context" => %{"connect_id" => "fs_1", "chat_id" => "oc_1"}
      }
    )

    assert {:ok, result} =
             ExternalToolCall.execute(
               agent_id,
               @session,
               "schedule.create",
               %{"run_at" => "2027-01-02T09:50:00+08:00", "prompt" => "send elsewhere"},
               role: "router",
               source_message_ids: [source],
               requester_source_message_ids: []
             )

    assert result.error == false
    assert {:ok, [sched]} = SalixCluster.Schedules.list_by_agents([agent_id])
    assert sched["prompt"] == "send elsewhere"
  end

  test "a direct capability call has its direct-poll record before the request a callback completes",
       %{agent_id: agent_id} do
    # A Comma (internal) input: its source can show a location prompt.
    stage(agent_id, "src_a", "T1",
      origin: %{"provider" => "internal", "source_message_id" => "src_a"}
    )

    SystemsRuntime.put_env(:salix_agent, :capability_request_store_mod, ObservingCapabilityStore)
    SystemsRuntime.put_env(:salix_agent, :external_tool_call_test_pid, SystemsRuntime.Proc.self())

    on_exit(fn ->
      SystemsRuntime.delete_env(:salix_agent, :capability_request_store_mod)
      SystemsRuntime.delete_env(:salix_agent, :external_tool_call_test_pid)
    end)

    assert {:ok, %{status: "async_running"}} =
             ExternalToolCall.execute(agent_id, @session, "location.request", %{"reason" => "w"},
               role: "router",
               source_message_ids: ["src_a"],
               requester_source_message_ids: ["src_a"]
             )

    assert_received {:capability_created, {:ok, admission}, request}
    SalixAgent.TestSupport.cleanup_capability_request_on_exit(request)
    assert admission["status"] == "running"
    assert admission["completion_owner"] == "direct_poll"

    assert {:ok, %{"completion_owner" => "direct_poll"}} =
             SalixAgent.Runtime.get_async_tool_call(agent_id, @session, admission["tool_call_id"])
  end

  test "a handoff a tool ran outside the Session commits on its owner, owned by the caller's poll",
       %{agent_id: agent_id} do
    stage(agent_id, "src_a", "T1")
    tool_call_id = "http-tool:handoff"

    wait =
      SalixAgent.Waits.build("sign-in", 120, "auto_wait", %{
        "tool_call_id" => tool_call_id,
        "tool_name" => "oauth.request_authorization"
      })

    events =
      SalixAgent.SessionToolExecution.direct_poll_events([
        %{
          "type" => "async_tool_call_started",
          "session_id" => @session,
          "tool_call_id" => tool_call_id,
          "tool_name" => "oauth.request_authorization",
          "input" => "{}",
          "status" => "running",
          "completion_mode" => "external_callback",
          "started_at" => SystemsClock.system_time(:millisecond),
          "auto_wait_seconds" => 120
        },
        SalixAgent.Waits.event(@session, wait)
      ])

    assert [%{"type" => "async_tool_call_started", "completion_owner" => "direct_poll"}] = events

    assert {:ok, :committed} =
             AgentActor.commit_external_tool_events(agent_id, @session, events, timeout: 5_000)

    assert {:ok, %{"status" => "running", "completion_owner" => "direct_poll"}} =
             SalixAgent.Runtime.get_async_tool_call(agent_id, @session, tool_call_id)

    {:ok, session} = InternalSessionStore.read(agent_id, @session)
    assert InternalSession.get(session, :wait) == nil
    refute InternalSession.has_unprocessed_stable_work?(session)
  end

  defmodule MixedTurnTaskProvider do
    @behaviour SalixAgent.Tools.ImRouter

    @impl true
    def list_connects(_agent_id),
      do: {:ok, [%{"provider" => "internal", "connect_id" => "internal"}]}

    @impl true
    def provider_manual("internal") do
      {:ok,
       %{
         "provider" => "internal",
         "apis" => [
           %{
             "name" => "internal.task.create",
             "roles" => ["router", "worker"],
             "safety" => "write",
             "description" => "Create a Task.",
             "required_params" => ["content"],
             "parameters" => %{
               "content" => "Task command",
               "own_work" => "Router own work flag",
               "source_message_id" => "Human source selector"
             }
           }
         ]
       }}
    end

    def provider_manual(_), do: {:error, :unsupported}

    @impl true
    def call_api(_agent_id, "internal", "internal.task.create", args) do
      if owner = SystemsRuntime.get_env(:salix_agent, :external_tool_call_test_pid) do
        SystemsRuntime.Proc.send(owner, {:mixed_turn_task_create, args})
      end

      {:ok, %{"conversation_id" => "cnv_mixed_turn"}}
    end
  end

  test "mixed CMFT Router turn with overwritten token allows signed human source and own_work while blocking unsigned human impersonation",
       %{agent_id: agent_id} do
    {:ok, agent} = SalixAgent.AgentControl.get_record(agent_id)
    group_id = agent["group_id"]

    schedule_id = "schedule:sch_brief:1700000000"
    human_1_id = "slack:C_EARLY:1700000000.000100"
    human_id = "slack:C_LATER:1700000001.000100"

    human_1_origin =
      origin(human_1_id, "T_EARLY")
      |> Map.put("agent_group_id", group_id)

    human_origin =
      origin(human_id, "T_LATER")
      |> Map.put("agent_group_id", group_id)

    stage(agent_id, schedule_id, nil, origin: nil)
    stage(agent_id, human_1_id, "T_EARLY", origin: human_1_origin)
    stage(agent_id, human_id, "T_LATER", origin: human_origin)

    prev_im = SystemsRuntime.fetch_env(:salix_agent, :im_provider_mod)
    prev_pid = SystemsRuntime.fetch_env(:salix_agent, :external_tool_call_test_pid)
    SystemsRuntime.put_env(:salix_agent, :im_provider_mod, MixedTurnTaskProvider)
    SystemsRuntime.put_env(:salix_agent, :external_tool_call_test_pid, SystemsRuntime.Proc.self())

    on_exit(fn ->
      case prev_im do
        {:ok, v} -> SystemsRuntime.put_env(:salix_agent, :im_provider_mod, v)
        :error -> SystemsRuntime.delete_env(:salix_agent, :im_provider_mod)
      end

      case prev_pid do
        {:ok, v} -> SystemsRuntime.put_env(:salix_agent, :external_tool_call_test_pid, v)
        :error -> SystemsRuntime.delete_env(:salix_agent, :external_tool_call_test_pid)
      end
    end)

    # Active MCP token only signs `human_id` (the newest dispatch), while `_meta` carries the batch.
    mixed_opts = [
      role: "router",
      source_message_ids: [schedule_id, human_1_id, human_id],
      requester_source_message_ids: [human_id],
      origins: %{human_id => human_origin}
    ]

    # Selecting the signed human source in the mixed batch succeeds.
    assert {:ok, %{error: false, content: human_content}} =
             ExternalToolCall.execute(
               agent_id,
               @session,
               "im_api.internal.task.create",
               %{
                 "connect_id" => "internal",
                 "content" => "Handle human ask",
                 "source_message_id" => human_id
               },
               mixed_opts
             )

    assert human_content =~ "cnv_mixed_turn"
    assert_received {:mixed_turn_task_create, human_args}
    assert human_args["tool_context"]["acting"]["kind"] == "person"
    assert human_args["tool_context"]["source_message_ids"] == [human_id]
    assert human_args["tool_context"]["trusted_origins"] == [human_origin]

    # Unsigned human source in the same batch cannot be impersonated.
    assert {:ok, %{error: true, error_class: "task_source_invalid"}} =
             ExternalToolCall.execute(
               agent_id,
               @session,
               "im_api.internal.task.create",
               %{
                 "connect_id" => "internal",
                 "content" => "Impersonate unsigned human",
                 "source_message_id" => human_1_id
               },
               mixed_opts
             )

    refute_received {:mixed_turn_task_create, _}

    # Scheduled own_work Task in the same mixed batch clears person provenance.
    assert {:ok, %{error: false, content: own_work_content}} =
             ExternalToolCall.execute(
               agent_id,
               @session,
               "im_api.internal.task.create",
               %{"connect_id" => "internal", "content" => "PR merge brief", "own_work" => true},
               mixed_opts
             )

    assert own_work_content =~ "cnv_mixed_turn"
    assert_received {:mixed_turn_task_create, own_work_args}
    assert own_work_args["tool_context"]["person_source_superseded"] == true
    assert own_work_args["tool_context"]["acting"] == %{"kind" => "none"}
    assert List.wrap(own_work_args["tool_context"]["trusted_origins"]) == []
  end

  defp use_task_provider do
    prev_im = SystemsRuntime.fetch_env(:salix_agent, :im_provider_mod)
    prev_pid = SystemsRuntime.fetch_env(:salix_agent, :external_tool_call_test_pid)
    SystemsRuntime.put_env(:salix_agent, :im_provider_mod, MixedTurnTaskProvider)
    SystemsRuntime.put_env(:salix_agent, :external_tool_call_test_pid, SystemsRuntime.Proc.self())

    on_exit(fn ->
      case prev_im do
        {:ok, v} -> SystemsRuntime.put_env(:salix_agent, :im_provider_mod, v)
        :error -> SystemsRuntime.delete_env(:salix_agent, :im_provider_mod)
      end

      case prev_pid do
        {:ok, v} -> SystemsRuntime.put_env(:salix_agent, :external_tool_call_test_pid, v)
        :error -> SystemsRuntime.delete_env(:salix_agent, :external_tool_call_test_pid)
      end
    end)
  end

  defp group_origin(agent_id, source, thread, person \\ nil) do
    {:ok, agent} = SalixAgent.AgentControl.get_record(agent_id)
    origin = source |> origin(thread) |> Map.put("agent_group_id", agent["group_id"])

    if person,
      do: Map.put(origin, "principal_ref", %{"connect_id" => "sl_1", "subject_id" => person}),
      else: origin
  end

  defp create_task(agent_id, args, opts) do
    ExternalToolCall.execute(
      agent_id,
      @session,
      "im_api.internal.task.create",
      Map.merge(%{"connect_id" => "internal", "content" => "Do it"}, args),
      opts
    )
  end

  # The Router's turn holds a schedule fire and one person's untagged message;
  # its token signs only the person. A Task that names nobody must not be
  # created for the person nor post its card in their thread.
  for {label, order, schedule_origin?} <- [
        {"schedule without origin first", :schedule_first, false},
        {"schedule with origin first", :schedule_first, true},
        {"person first", :person_first, true}
      ] do
    test "mixed schedule and person batch refuses an unnamed Task (#{label})",
         %{agent_id: agent_id} do
      use_task_provider()
      schedule_id = "schedule:sch_brief:1700000000"
      human_id = "slack:C_LATER:1700000001.000100"
      other_id = "slack:C_OTHER:1700000002.000100"
      human_origin = group_origin(agent_id, human_id, "T_LATER")
      other_origin = group_origin(agent_id, other_id, "T_OTHER")

      schedule_origin =
        if unquote(schedule_origin?),
          do: %{
            "provider" => "internal",
            "source_message_id" => schedule_id,
            "source_actor_type" => "schedule",
            "agent_group_id" => human_origin["agent_group_id"]
          }

      stage(agent_id, schedule_id, nil, origin: schedule_origin)
      stage(agent_id, human_id, "T_LATER", origin: human_origin)
      stage(agent_id, other_id, "T_OTHER", origin: other_origin)

      ids =
        if unquote(order) == :schedule_first,
          do: [schedule_id, human_id],
          else: [human_id, schedule_id]

      opts = [
        role: "router",
        source_message_ids: ids,
        requester_source_message_ids: [human_id],
        origins: %{human_id => human_origin}
      ]

      assert {:ok, %{error: true, error_class: "acting_source_required", content: guidance}} =
               create_task(agent_id, %{}, opts)

      refute_received {:mixed_turn_task_create, _}
      assert guidance =~ human_id
      assert guidance =~ "own_work: true"
      refute guidance =~ schedule_id

      # A source the token does not sign, or no person's, is refused.
      for source <- [schedule_id, other_id] do
        assert {:ok, %{error: true}} =
                 create_task(
                   agent_id,
                   %{"source_message_id" => source},
                   Keyword.update!(opts, :source_message_ids, &(&1 ++ [other_id]))
                 )
      end

      refute_received {:mixed_turn_task_create, _}

      # Naming the signed person binds the Task to them only.
      assert {:ok, %{error: false}} =
               create_task(agent_id, %{"source_message_id" => human_id}, opts)

      assert_received {:mixed_turn_task_create, human_args}
      assert human_args["tool_context"]["acting"]["kind"] == "person"
      assert human_args["tool_context"]["source_message_ids"] == [human_id]

      # The Router's own work carries no person.
      assert {:ok, %{error: false}} = create_task(agent_id, %{"own_work" => true}, opts)
      assert_received {:mixed_turn_task_create, own_args}
      assert own_args["tool_context"]["person_source_superseded"] == true
      assert own_args["tool_context"]["acting"] == %{"kind" => "none"}

      own_origins = List.wrap(own_args["tool_context"]["trusted_origins"])
      refute Enum.any?(own_origins, &(&1["source_actor_type"] == "provider_user"))

      if schedule_origin do
        assert schedule_origin in own_origins
      end
    end
  end

  test "an unnamed Task in a two-person batch lists only the signed person",
       %{agent_id: agent_id} do
    use_task_provider()
    unsigned_id = "slack:C_EARLY:1700000000.000100"
    signed_id = "slack:C_LATER:1700000001.000100"
    unsigned_origin = group_origin(agent_id, unsigned_id, "T_EARLY")
    signed_origin = group_origin(agent_id, signed_id, "T_LATER")
    stage(agent_id, unsigned_id, "T_EARLY", origin: unsigned_origin)
    stage(agent_id, signed_id, "T_LATER", origin: signed_origin)

    opts = [
      role: "router",
      source_message_ids: [unsigned_id, signed_id],
      requester_source_message_ids: [signed_id],
      origins: %{signed_id => signed_origin}
    ]

    assert {:ok, %{error: true, error_class: "acting_source_required", content: guidance}} =
             create_task(agent_id, %{}, opts)

    refute_received {:mixed_turn_task_create, _}
    assert guidance =~ signed_id
    refute guidance =~ unsigned_id
  end

  test "a delegated schedule fire alone creates its unnamed Task for its creator, mixed with a person it does not",
       %{agent_id: agent_id} do
    use_task_provider()
    {:ok, agent} = SalixAgent.AgentControl.get_record(agent_id)
    schedule_id = "schedule:sch_daily:1700000000"
    human_id = "slack:C_LATER:1700000001.000100"
    human_origin = group_origin(agent_id, human_id, "T_LATER")

    schedule_origin =
      "sch_daily"
      |> SalixAgent.Principal.schedule_origin("comma_user|u_owner")
      |> Map.merge(%{"source_message_id" => schedule_id, "agent_group_id" => agent["group_id"]})

    stage(agent_id, schedule_id, nil, origin: schedule_origin)
    stage(agent_id, human_id, "T_LATER", origin: human_origin)

    assert {:ok, %{error: false}} =
             create_task(agent_id, %{},
               role: "router",
               source_message_ids: [schedule_id],
               requester_source_message_ids: [schedule_id],
               origins: %{schedule_id => schedule_origin}
             )

    assert_received {:mixed_turn_task_create, args}
    assert args["tool_context"]["acting"]["kind"] == "person"
    assert args["tool_context"]["acting"]["origin"]["authority"] == schedule_origin["authority"]

    assert {:ok, %{error: true, error_class: "acting_source_required"}} =
             create_task(agent_id, %{},
               role: "router",
               source_message_ids: [schedule_id, human_id],
               requester_source_message_ids: [human_id],
               origins: %{human_id => human_origin}
             )

    refute_received {:mixed_turn_task_create, _}
  end

  test "a Worker's unnamed sub-Task is not held to the Router's source rule",
       %{agent_id: agent_id} do
    use_task_provider()
    schedule_id = "schedule:sch_brief:1700000000"
    human_id = "slack:C_LATER:1700000001.000100"
    human_origin = group_origin(agent_id, human_id, "T_LATER")
    stage(agent_id, schedule_id, nil, origin: nil)
    stage(agent_id, human_id, "T_LATER", origin: human_origin)

    for extra <- [[], [source_message_ids_truncated: true]] do
      opts =
        [
          role: "worker",
          source_message_ids: [schedule_id, human_id],
          requester_source_message_ids: [human_id],
          origins: %{human_id => human_origin}
        ] ++ extra

      assert {:ok, %{error: false}} = create_task(agent_id, %{}, opts)
      assert_received {:mixed_turn_task_create, _}
    end
  end

  test "a truncated batch refuses an unnamed Task but admits a named or own Task",
       %{agent_id: agent_id} do
    use_task_provider()
    human_id = "slack:C_LATER:1700000001.000100"
    human_origin = group_origin(agent_id, human_id, "T_LATER")
    stage(agent_id, human_id, "T_LATER", origin: human_origin)

    opts = [
      role: "router",
      source_message_ids: [human_id],
      requester_source_message_ids: [human_id],
      origins: %{human_id => human_origin},
      source_message_ids_truncated: true
    ]

    assert {:ok, %{error: true, error_class: "acting_source_required"}} =
             create_task(agent_id, %{}, opts)

    refute_received {:mixed_turn_task_create, _}

    assert {:ok, %{error: false}} =
             create_task(agent_id, %{"source_message_id" => human_id}, opts)

    assert_received {:mixed_turn_task_create, _}
    assert {:ok, %{error: false}} = create_task(agent_id, %{"own_work" => true}, opts)
    assert_received {:mixed_turn_task_create, _}
  end

  test "one person's turn still creates an unnamed Task for that person",
       %{agent_id: agent_id} do
    use_task_provider()
    first_id = "slack:C_LATER:1700000001.000100"
    second_id = "slack:C_LATER:1700000002.000100"
    first_origin = group_origin(agent_id, first_id, "T_LATER", "U_LIN")
    second_origin = group_origin(agent_id, second_id, "T_LATER", "U_LIN")
    stage(agent_id, first_id, "T_LATER", origin: first_origin)
    stage(agent_id, second_id, "T_LATER", origin: second_origin)

    for ids <- [[second_id], [first_id, second_id]] do
      opts = [
        role: "router",
        source_message_ids: ids,
        requester_source_message_ids: [second_id],
        origins: %{second_id => second_origin}
      ]

      assert {:ok, %{error: false}} = create_task(agent_id, %{}, opts)
      assert_received {:mixed_turn_task_create, args}
      assert args["tool_context"]["acting"]["kind"] == "person"
    end
  end
end
