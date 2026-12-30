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
        SalixAgent.ToolCallProvenance.activation_acting([origins["src_b"]])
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

  describe "meeting preparation external source refs" do
    defmodule MeetingPrepResolver do
      def resolve(_agent_id), do: {:ok, %{"model" => "review-test"}}
    end

    defmodule MeetingPrepModel do
      def complete(messages, tools), do: complete(messages, tools, %{})

      def complete(messages, _tools, _opts) do
        if pid = SystemsRuntime.get_env(:salix_agent, :external_meeting_prep_test_pid) do
          SystemsRuntime.Proc.send(pid, {:review_called, messages})
        end

        {:final, Jason.encode!(%{"outcome" => "ready", "report" => "Reviewed personal prep"})}
      end
    end

    defmodule MeetingPrepDomain do
      def authorize_organization_call(_call, _ctx), do: :ok

      def read_recipient(_group, _plan, _revision, "U_FAIL", _agent, _session),
        do: {:error, :recipient_not_found}

      def read_recipient(_group, _plan, _revision, "U_ARRAY", _agent, _session),
        do: {:ok, [%{"user_id" => "U_ARRAY"}]}

      def read_recipient(_group, _plan, _revision, "U_STOP_DURING_READ", agent_id, _session) do
        {:ok, record} = SalixAgent.Control.get_record(agent_id)
        {:ok, _} = SalixAgent.Control.archive_any(agent_id, record["tenant_id"])

        {:ok,
         %{
           "connect_id" => "connect_1",
           "recipient" => %{"user_id" => "U_STOP_DURING_READ", "name" => "Lin"},
           "source_label" => ["scope|connect_1|@U_STOP_DURING_READ"]
         }}
      end

      def read_recipient(_group, _plan, _revision, user_id, _agent, _session) do
        {:ok,
         %{
           "connect_id" => "connect_1",
           "recipient" => %{"user_id" => user_id, "name" => "Lin"},
           "source_label" => ["scope|connect_1|@" <> user_id],
           "tool_call_id" => "spoofed_id"
         }}
      end

      def read_shared_source(
            _group,
            _plan,
            _revision,
            %{"channel" => "C_FAIL"},
            _agent,
            _session
          ),
          do: {:error, :channel_not_found}

      def read_shared_source(
            _group,
            _plan,
            _revision,
            %{"channel" => "C_OVERSIZED"},
            _agent,
            _session
          ) do
        {:ok,
         %{
           "channel" => "C_OVERSIZED",
           "operation" => "history",
           "source_label" => ["scope|connect_1|C_OVERSIZED"],
           "messages" => [
             %{
               "user" => "U_LIN",
               "text" => String.duplicate("\\", 128_500),
               "ts" => "1700000100.000100"
             }
           ]
         }}
      end

      def read_shared_source(
            _group,
            _plan,
            _revision,
            %{"channel" => "C_FILE_BOUNDARY", "file_id" => file_id},
            _agent,
            _session
          ) do
        filler_len = String.to_integer(file_id)

        {:ok,
         %{
           "channel" => "C_FILE_BOUNDARY",
           "operation" => "file",
           "file_id" => file_id,
           "source_file" => %{
             "connect_id" => "connect_1",
             "channel" => "C_FILE_BOUNDARY",
             "file_id" => file_id
           },
           "source_label" => ["scope|connect_1|C_FILE_BOUNDARY"],
           "text" => String.duplicate("\\", 127_500) <> String.duplicate("a", filler_len)
         }}
      end

      def read_shared_source(
            _group,
            _plan,
            _revision,
            %{"channel" => "C_BOUNDARY", "query" => filler_len_str},
            _agent,
            _session
          ) do
        filler_len = String.to_integer(filler_len_str)

        {:ok,
         %{
           "channel" => "C_BOUNDARY",
           "operation" => "search",
           "source_label" => ["scope|connect_1|C_BOUNDARY"],
           "messages" => [
             %{
               "user" => "U_LIN",
               "text" => "Boundary hit",
               "ts" => "1700000100.000100"
             },
             %{
               "user" => "U_OTHER",
               "text" => String.duplicate("a", filler_len),
               "ts" => "1700000200.000100"
             }
           ]
         }}
      end

      def read_shared_source(_group, _plan, _revision, _args, _agent, _session) do
        {:ok,
         %{
           "channel" => "C_PUBLIC",
           "operation" => "history",
           "source_label" => ["scope|connect_1|C_PUBLIC"],
           "messages" => [
             %{
               "user" => "U_LIN",
               "text" => "Lin finished the release checklist.",
               "ts" => "1700000100.000100"
             },
             %{
               "user" => "U_OTHER",
               "text" => "Unrelated sibling message.",
               "ts" => "1700000200.000100"
             }
           ]
         }}
      end

      def read_status(_group, _plan, _revision, _agent, _session) do
        {:ok, %{"shared_report_saved" => true, "personal_research_complete" => false}}
      end

      def publish_personal_report(
            _group,
            _plan,
            _revision,
            connect_id,
            user_id,
            report,
            evidence,
            _agent,
            _session
          ) do
        if pid = SystemsRuntime.get_env(:salix_agent, :external_meeting_prep_test_pid) do
          SystemsRuntime.Proc.send(
            pid,
            {:personal_report_saved, connect_id, user_id, report, evidence}
          )
        end

        {:ok, %{"status" => "saved"}}
      end
    end

    defp setup_meeting_prep_env do
      replacements = [
        {:salix_agent, :meeting_preparation_mod, MeetingPrepDomain},
        {:salix_agent, :llm, MeetingPrepModel},
        {:salix_agent, :llm_resolver, MeetingPrepResolver},
        {:salix_agent, :external_meeting_prep_test_pid, SystemsRuntime.Proc.self()}
      ]

      previous =
        Enum.map(replacements, fn {app, key, value} ->
          old = SystemsRuntime.get_env(app, key)
          SystemsRuntime.put_env(app, key, value)
          {app, key, old}
        end)

      on_exit(fn ->
        Enum.each(previous, fn {app, key, old} ->
          if is_nil(old),
            do: SystemsRuntime.delete_env(app, key),
            else: SystemsRuntime.put_env(app, key, old)
        end)
      end)
    end

    defp meeting_prep_origin(source_id) do
      %{
        "provider" => "internal",
        "source_message_id" => source_id,
        "authority" => %{"integrity" => "command"},
        "meeting_preparation" => %{
          "meeting_plan_id" => "mpl1_0000000000000000001",
          "dispatch_revision" => "rev1"
        }
      }
    end

    defp stored_tool_results(agent_id, session_id) do
      case InternalSessionStore.read(agent_id, session_id) do
        {:ok, session} ->
          (InternalSession.get(session, :async_results) || [])
          |> Enum.filter(&(&1["kind"] == "tool_result"))

        {:error, :not_found} ->
          []
      end
    end

    test "stores source refs for external read_recipient and read_shared_source and passes PersonalPreparationReview for whole-page and indexed refs without waking the cloud loop",
         %{agent_id: agent_id} do
      setup_meeting_prep_env()
      source_id = "meeting_prep:trigger:1"
      prep_origin = meeting_prep_origin(source_id)
      stage(agent_id, source_id, nil, origin: prep_origin)

      opts = [
        role: "worker",
        source_message_ids: [source_id],
        requester_source_message_ids: [],
        origins: %{source_id => prep_origin}
      ]

      base_args = %{
        "meeting_plan_id" => "mpl1_0000000000000000001",
        "dispatch_revision" => "rev1"
      }

      # 1. read_recipient stores original result and returns a server-minted trf1_ tool_call_id
      assert {:ok, %{error: false, content: recipient_json}} =
               ExternalToolCall.execute(
                 agent_id,
                 @session,
                 "meeting.preparation.read_recipient",
                 Map.put(base_args, "user_id", "U_LIN"),
                 opts
               )

      recipient_decoded = Jason.decode!(recipient_json)
      recipient_ref = recipient_decoded["tool_call_id"]
      assert is_binary(recipient_ref)
      assert String.starts_with?(recipient_ref, "trf1_")
      refute recipient_ref == "spoofed_id"

      # Stored result keeps the original unmodified content (without injected tool_call_id overwrite)
      assert {:ok, stored_recipient} =
               InternalSessionStore.fetch_result(agent_id, @session, recipient_ref)

      assert stored_recipient["tool_name"] == "meeting.preparation.read_recipient"

      stored_recipient_payload =
        stored_recipient
        |> SalixAgent.AsyncToolResults.canonical_result_json()
        |> Jason.decode!()
        |> Jason.decode!()

      assert stored_recipient_payload["tool_call_id"] == "spoofed_id"

      # 2. read_shared_source stores original result and returns a server-minted trf1_ tool_call_id
      assert {:ok, %{error: false, content: shared_json}} =
               ExternalToolCall.execute(
                 agent_id,
                 @session,
                 "meeting.preparation.read_shared_source",
                 Map.merge(base_args, %{"channel" => "C_PUBLIC", "operation" => "history"}),
                 opts
               )

      shared_decoded = Jason.decode!(shared_json)
      shared_ref = shared_decoded["tool_call_id"]
      assert is_binary(shared_ref)
      assert String.starts_with?(shared_ref, "trf1_")
      refute shared_ref == recipient_ref

      assert {:ok, stored_shared} =
               InternalSessionStore.fetch_result(agent_id, @session, shared_ref)

      stored_shared_payload =
        stored_shared
        |> SalixAgent.AsyncToolResults.canonical_result_json()
        |> Jason.decode!()
        |> Jason.decode!()

      refute Map.has_key?(stored_shared_payload, "tool_call_id")

      # Exact set of persisted tool_result records matches the two reads
      assert stored_tool_results(agent_id, @session)
             |> Enum.map(& &1["result_ref"])
             |> Enum.sort() == Enum.sort([recipient_ref, shared_ref])

      # Neither read wakes the cloud loop
      assert {:ok, session} = InternalSessionStore.read(agent_id, @session)
      refute InternalSession.has_unprocessed_stable_work?(session)

      # 3. publish_personal_report passes review with whole-page ref
      assert {:ok, %{error: false}} =
               ExternalToolCall.execute(
                 agent_id,
                 @session,
                 "meeting.preparation.publish_personal_report",
                 Map.merge(base_args, %{
                   "connect_id" => "connect_1",
                   "user_id" => "U_LIN",
                   "report" => "Draft for Lin",
                   "sources" => [recipient_ref, shared_ref]
                 }),
                 opts
               )

      assert_received {:review_called, _messages}

      assert_received {:personal_report_saved, "connect_1", "U_LIN", "Reviewed personal prep",
                       evidence_page}

      assert evidence_page["decision"]["sources"] == [
               %{"ref" => recipient_ref},
               %{"ref" => shared_ref}
             ]

      # 4. publish_personal_report also passes review with indexed ref (<tool_call_id>#0)
      indexed_ref = "#{shared_ref}#0"

      assert {:ok, %{error: false}} =
               ExternalToolCall.execute(
                 agent_id,
                 @session,
                 "meeting.preparation.publish_personal_report",
                 Map.merge(base_args, %{
                   "connect_id" => "connect_1",
                   "user_id" => "U_LIN",
                   "report" => "Draft for Lin indexed",
                   "sources" => [recipient_ref, indexed_ref]
                 }),
                 opts
               )

      assert_received {:review_called, review_messages}
      review_payload = Jason.encode!(review_messages)
      assert review_payload =~ "Lin finished the release checklist."
      refute review_payload =~ "Unrelated sibling message."

      assert_received {:personal_report_saved, "connect_1", "U_LIN", "Reviewed personal prep",
                       evidence_indexed}

      assert evidence_indexed["decision"]["sources"] == [
               %{"ref" => recipient_ref},
               %{"ref" => indexed_ref}
             ]
    end

    test "failed meeting preparation reads and ordinary tools do not store tool_result_stored or inject tool_call_id",
         %{agent_id: agent_id} do
      setup_meeting_prep_env()
      source_id = "meeting_prep:trigger:2"
      prep_origin = meeting_prep_origin(source_id)
      stage(agent_id, source_id, nil, origin: prep_origin)

      opts = [
        role: "worker",
        source_message_ids: [source_id],
        requester_source_message_ids: [],
        origins: %{source_id => prep_origin}
      ]

      base_args = %{
        "meeting_plan_id" => "mpl1_0000000000000000001",
        "dispatch_revision" => "rev1"
      }

      # Failed read_recipient
      assert {:ok, %{error: true, content: err_recipient}} =
               ExternalToolCall.execute(
                 agent_id,
                 @session,
                 "meeting.preparation.read_recipient",
                 Map.put(base_args, "user_id", "U_FAIL"),
                 opts
               )

      refute err_recipient =~ "trf1_"

      # Failed read_shared_source
      assert {:ok, %{error: true, content: err_shared}} =
               ExternalToolCall.execute(
                 agent_id,
                 @session,
                 "meeting.preparation.read_shared_source",
                 Map.merge(base_args, %{"channel" => "C_FAIL", "operation" => "history"}),
                 opts
               )

      refute err_shared =~ "trf1_"

      # Ordinary external tool (read_status)
      assert {:ok, %{error: false, content: status_json}} =
               ExternalToolCall.execute(
                 agent_id,
                 @session,
                 "meeting.preparation.read_status",
                 base_args,
                 opts
               )

      refute Map.has_key?(Jason.decode!(status_json), "tool_call_id")

      # Zero tool_result_stored entries were committed
      assert stored_tool_results(agent_id, @session) == []
    end

    test "fails closed on non-object JSON payload and invalid session_id without storing results",
         %{agent_id: agent_id} do
      setup_meeting_prep_env()
      source_id = "meeting_prep:trigger:3"
      prep_origin = meeting_prep_origin(source_id)
      stage(agent_id, source_id, nil, origin: prep_origin)

      opts = [
        role: "worker",
        source_message_ids: [source_id],
        requester_source_message_ids: [],
        origins: %{source_id => prep_origin}
      ]

      base_args = %{
        "meeting_plan_id" => "mpl1_0000000000000000001",
        "dispatch_revision" => "rev1"
      }

      # Non-object JSON array payload fails closed
      assert {:error, :meeting_preparation_source_unavailable} =
               ExternalToolCall.execute(
                 agent_id,
                 @session,
                 "meeting.preparation.read_recipient",
                 Map.put(base_args, "user_id", "U_ARRAY"),
                 opts
               )

      assert stored_tool_results(agent_id, @session) == []

      # Invalid non-ses1 session_id fails closed
      assert {:error, :meeting_preparation_source_unavailable} =
               ExternalToolCall.execute(
                 agent_id,
                 "router:legacy",
                 "meeting.preparation.read_recipient",
                 Map.put(base_args, "user_id", "U_LIN"),
                 opts
               )

      assert stored_tool_results(agent_id, "router:legacy") == []
    end

    test "rejects double-encoded payloads over the 512 KB review limit and accepts exact-boundary payloads",
         %{agent_id: agent_id} do
      setup_meeting_prep_env()
      source_id = "meeting_prep:trigger:4"
      prep_origin = meeting_prep_origin(source_id)
      stage(agent_id, source_id, nil, origin: prep_origin)

      opts = [
        role: "worker",
        source_message_ids: [source_id],
        requester_source_message_ids: [],
        origins: %{source_id => prep_origin}
      ]

      base_args = %{
        "meeting_plan_id" => "mpl1_0000000000000000001",
        "dispatch_revision" => "rev1"
      }

      # Backslash-heavy payload: raw content < 256 KiB, but double-encoded result_json > 512,000 bytes
      {:ok, oversized_map} =
        MeetingPrepDomain.read_shared_source(
          nil,
          nil,
          nil,
          %{"channel" => "C_OVERSIZED"},
          nil,
          nil
        )

      oversized_content = Jason.encode!(oversized_map)
      assert byte_size(oversized_content) < 256 * 1024

      assert byte_size(Jason.encode!(oversized_content)) >
               SalixAgent.PersonalPreparationReview.max_evidence_bytes()

      assert {:error, {:bad_request, msg}} =
               ExternalToolCall.execute(
                 agent_id,
                 @session,
                 "meeting.preparation.read_shared_source",
                 Map.merge(base_args, %{"channel" => "C_OVERSIZED", "operation" => "history"}),
                 opts
               )

      assert msg =~ "512000"
      assert msg =~ "narrow the read range or fetch a smaller page"
      assert stored_tool_results(agent_id, @session) == []

      # Non-splittable file payload (no "messages" list): raw < 256 KiB, double-encoded
      # result_json == 512,000 B, but evidence_bytes == 512,060 B > 512,000 B -> rejected.
      {:ok, zero_file_map} =
        MeetingPrepDomain.read_shared_source(
          nil,
          nil,
          nil,
          %{"channel" => "C_FILE_BOUNDARY", "file_id" => "000000"},
          nil,
          nil
        )

      base_file_encoded_bytes =
        zero_file_map |> Jason.encode!() |> Jason.encode!() |> byte_size()

      file_filler_len =
        SalixAgent.PersonalPreparationReview.max_evidence_bytes() - base_file_encoded_bytes

      file_id = file_filler_len |> Integer.to_string() |> String.pad_leading(6, "0")

      {:ok, exact_file_map} =
        MeetingPrepDomain.read_shared_source(
          nil,
          nil,
          nil,
          %{"channel" => "C_FILE_BOUNDARY", "file_id" => file_id},
          nil,
          nil
        )

      exact_file_content = Jason.encode!(exact_file_map)
      assert byte_size(exact_file_content) < 256 * 1024

      assert byte_size(Jason.encode!(exact_file_content)) ==
               SalixAgent.PersonalPreparationReview.max_evidence_bytes()

      assert SalixAgent.PersonalPreparationReview.evidence_bytes(
               "meeting.preparation.read_shared_source",
               exact_file_content
             ) > SalixAgent.PersonalPreparationReview.max_evidence_bytes()

      assert {:error, {:bad_request, file_msg}} =
               ExternalToolCall.execute(
                 agent_id,
                 @session,
                 "meeting.preparation.read_shared_source",
                 Map.merge(base_args, %{
                   "channel" => "C_FILE_BOUNDARY",
                   "operation" => "file",
                   "file_id" => file_id
                 }),
                 opts
               )

      assert file_msg =~ "512000"
      assert file_msg =~ "narrow the read range or fetch a smaller page"
      assert stored_tool_results(agent_id, @session) == []

      # Exact boundary payload: double-encoded result_json == 512,000 bytes
      assert {:ok, %{error: false, content: recipient_json}} =
               ExternalToolCall.execute(
                 agent_id,
                 @session,
                 "meeting.preparation.read_recipient",
                 Map.put(base_args, "user_id", "U_LIN"),
                 opts
               )

      recipient_ref = Jason.decode!(recipient_json)["tool_call_id"]

      {:ok, zero_filler_map} =
        MeetingPrepDomain.read_shared_source(
          nil,
          nil,
          nil,
          %{"channel" => "C_BOUNDARY", "query" => "0"},
          nil,
          nil
        )

      base_encoded_bytes = zero_filler_map |> Jason.encode!() |> Jason.encode!() |> byte_size()

      filler_len =
        SalixAgent.PersonalPreparationReview.max_evidence_bytes() - base_encoded_bytes

      assert {:ok, %{error: false, content: boundary_json}} =
               ExternalToolCall.execute(
                 agent_id,
                 @session,
                 "meeting.preparation.read_shared_source",
                 Map.merge(base_args, %{
                   "channel" => "C_BOUNDARY",
                   "operation" => "search",
                   "query" => Integer.to_string(filler_len)
                 }),
                 opts
               )

      boundary_ref = Jason.decode!(boundary_json)["tool_call_id"]
      assert String.starts_with?(boundary_ref, "trf1_")

      assert {:ok, stored_boundary} =
               InternalSessionStore.fetch_result(agent_id, @session, boundary_ref)

      assert byte_size(SalixAgent.AsyncToolResults.canonical_result_json(stored_boundary)) ==
               SalixAgent.PersonalPreparationReview.max_evidence_bytes()

      assert {:ok, %{error: false}} =
               ExternalToolCall.execute(
                 agent_id,
                 @session,
                 "meeting.preparation.publish_personal_report",
                 Map.merge(base_args, %{
                   "connect_id" => "connect_1",
                   "user_id" => "U_LIN",
                   "report" => "Boundary draft",
                   "sources" => [recipient_ref, "#{boundary_ref}#0"]
                 }),
                 opts
               )

      assert_received {:personal_report_saved, "connect_1", "U_LIN", "Reviewed personal prep", _}
    end

    test "fails closed without leaking tool_call_id when commit_external_tool_events fails",
         %{agent_id: agent_id} do
      setup_meeting_prep_env()
      source_id = "meeting_prep:trigger:5"
      prep_origin = meeting_prep_origin(source_id)
      stage(agent_id, source_id, nil, origin: prep_origin)

      opts = [
        role: "worker",
        source_message_ids: [source_id],
        requester_source_message_ids: [],
        origins: %{source_id => prep_origin}
      ]

      base_args = %{
        "meeting_plan_id" => "mpl1_0000000000000000001",
        "dispatch_revision" => "rev1"
      }

      assert {:error, {:bad_request, "agent is archived"}} =
               ExternalToolCall.execute(
                 agent_id,
                 @session,
                 "meeting.preparation.read_recipient",
                 Map.put(base_args, "user_id", "U_STOP_DURING_READ"),
                 opts
               )

      assert stored_tool_results(agent_id, @session) == []
    end

    test "publish_personal_report reads the session once even when citing multiple refs on the same page",
         %{agent_id: agent_id} do
      setup_meeting_prep_env()
      source_id = "meeting_prep:trigger:6"
      prep_origin = meeting_prep_origin(source_id)
      stage(agent_id, source_id, nil, origin: prep_origin)

      opts = [
        role: "worker",
        source_message_ids: [source_id],
        requester_source_message_ids: [],
        origins: %{source_id => prep_origin}
      ]

      base_args = %{
        "meeting_plan_id" => "mpl1_0000000000000000001",
        "dispatch_revision" => "rev1"
      }

      assert {:ok, %{error: false, content: recipient_json}} =
               ExternalToolCall.execute(
                 agent_id,
                 @session,
                 "meeting.preparation.read_recipient",
                 Map.put(base_args, "user_id", "U_LIN"),
                 opts
               )

      recipient_ref = Jason.decode!(recipient_json)["tool_call_id"]

      assert {:ok, %{error: false, content: shared_json}} =
               ExternalToolCall.execute(
                 agent_id,
                 @session,
                 "meeting.preparation.read_shared_source",
                 Map.merge(base_args, %{"channel" => "C_PUBLIC", "operation" => "history"}),
                 opts
               )

      shared_ref = Jason.decode!(shared_json)["tool_call_id"]

      {{:ok, _session}, single_read_queries} =
        session_reads(fn -> InternalSessionStore.read(agent_id, @session) end)

      assert single_read_queries > 0

      {{:ok, %{error: false}}, review_queries} =
        session_reads(fn ->
          ExternalToolCall.execute(
            agent_id,
            @session,
            "meeting.preparation.publish_personal_report",
            Map.merge(base_args, %{
              "connect_id" => "connect_1",
              "user_id" => "U_LIN",
              "report" => "Multi-ref draft",
              "sources" => [recipient_ref, "#{shared_ref}#0", "#{shared_ref}#1"]
            }),
            opts
          )
        end)

      assert review_queries == single_read_queries
      assert_received {:personal_report_saved, "connect_1", "U_LIN", "Reviewed personal prep", _}
    end
  end

  describe "multi-requester CMFT acting derivation" do
    defmodule MultiRequesterSchedules do
      def create(id, params) do
        if pid = SystemsRuntime.get_env(:salix_agent, :external_tool_call_test_pid) do
          SystemsRuntime.Proc.send(pid, {:schedule_created, id, params})
        end

        {:ok, %{"id" => id, "status" => "active"}}
      end
    end

    defmodule MultiRequesterTaskRequests do
      def targets(ctx) do
        if pid = SystemsRuntime.get_env(:salix_agent, :external_tool_call_test_pid) do
          SystemsRuntime.Proc.send(
            pid,
            {:task_request_targets, SalixStore.ActingPerson.get(ctx),
             SalixStore.ActingPerson.origin(ctx)}
          )
        end

        case SalixStore.ActingPerson.origin(ctx) do
          %{} -> {:ok, %{"status" => "ok", "targets" => []}}
          nil -> {:error, :requester_unknown}
        end
      end
    end

    defp with_env(app, key, value) do
      prev = SystemsRuntime.fetch_env(app, key)
      SystemsRuntime.put_env(app, key, value)

      on_exit(fn ->
        case prev do
          {:ok, v} -> SystemsRuntime.put_env(app, key, v)
          :error -> SystemsRuntime.delete_env(app, key)
        end
      end)
    end

    test "human plus later non-human requester binds the human with backfilled source_message_id and allows oauth and schedule.create",
         %{agent_id: agent_id} do
      use_task_provider()
      with_env(:salix_agent, :schedules_mod, MultiRequesterSchedules)
      with_env(:salix_agent, :task_request_adapter_mod, MultiRequesterTaskRequests)

      human_id = "slack:C_A:1700000100.000100"
      worker_id = "worker:tsk_1:1700000200"

      # Omit source_message_id from the stored origin map to verify key backfill.
      human_origin =
        agent_id
        |> group_origin(human_id, "T_A", "U_ALICE")
        |> Map.delete("source_message_id")

      worker_origin = %{
        "provider" => "internal",
        "source_actor_type" => "agent",
        "source_participant_id" => "ptp_worker",
        "agent_group_id" => human_origin["agent_group_id"]
      }

      stage(agent_id, human_id, "T_A", origin: human_origin)
      stage(agent_id, worker_id, nil, origin: worker_origin)

      opts = [
        role: "router",
        source_message_ids: [human_id, worker_id],
        requester_source_message_ids: [human_id, worker_id]
      ]

      # oauth.* runs for human A instead of failing or binding the later non-human source.
      assert {:ok, %{error: false}} =
               ExternalToolCall.execute(agent_id, @session, "oauth.list_credentials", %{}, opts)

      # schedule.create runs and seals human A's creator identity (not nil or worker).
      assert {:ok, %{error: false}} =
               ExternalToolCall.execute(
                 agent_id,
                 @session,
                 "schedule.create",
                 %{"interval_minutes" => 60, "prompt" => "Check build", "title" => "Build"},
                 opts
               )

      assert_received {:schedule_created, _id, sched_params}
      assert sched_params[:ifc_creator] == "provider_user|sl_1|U_ALICE"

      # own_work schedule.create clears human A's identity and sends no receipt.
      assert {:ok, %{error: false, content: own_sched_content}} =
               ExternalToolCall.execute(
                 agent_id,
                 @session,
                 "schedule.create",
                 %{
                   "run_at" => "2026-12-28T10:10:00Z",
                   "prompt" => "Check unanswered question",
                   "own_work" => true,
                   "dedupe_key" => "checkback:C_A:T_A"
                 },
                 opts
               )

      assert_received {:schedule_created, _id, own_sched_params}
      assert own_sched_params[:ifc_creator] == nil
      assert %{"receipt" => %{"status" => "not_sent"}} = Jason.decode!(own_sched_content)

      # task_request.targets sees human A bound with human A's own backfilled source_message_id.
      assert {:ok, %{error: false}} =
               ExternalToolCall.execute(agent_id, @session, "task_request.targets", %{}, opts)

      assert_received {:task_request_targets, {:person, bound_origin, ^human_id}, bound_origin}
      assert bound_origin["source_message_id"] == human_id

      # Explicit task.create(source_message_id: human_id) also sees the backfilled
      # source_message_id on trusted_origins (does not fail with task_source_unknown).
      assert {:ok, %{error: false}} =
               create_task(agent_id, %{"source_message_id" => human_id}, opts)

      assert_received {:mixed_turn_task_create, task_args}
      assert task_args["tool_context"]["acting"]["kind"] == "person"
      assert task_args["tool_context"]["acting"]["source_message_id"] == human_id
      assert task_args["tool_context"]["source_message_ids"] == [human_id]
      assert [task_origin] = task_args["tool_context"]["trusted_origins"]
      assert task_origin["source_message_id"] == human_id
      assert task_origin["provider_context"] == human_origin["provider_context"]

      # Unnamed task.create in the mixed turn fails closed and includes backfilled human_id in guidance.
      assert {:ok, %{error: true, error_class: "acting_source_required", content: mixed_guidance}} =
               create_task(agent_id, %{}, opts)

      assert mixed_guidance =~ human_id
      refute mixed_guidance =~ "call envelope"
      refute_received {:mixed_turn_task_create, _}

      # Whitespace-only source_message_id on stored origin is also backfilled.
      blank_id = "slack:C_BLANK:1700000300.000100"

      blank_origin =
        agent_id
        |> group_origin(blank_id, "T_BLANK", "U_CAROL")
        |> Map.put("source_message_id", "   ")

      stage(agent_id, blank_id, "T_BLANK", origin: blank_origin)

      blank_opts = [
        role: "router",
        source_message_ids: [blank_id, worker_id],
        requester_source_message_ids: [blank_id, worker_id]
      ]

      assert {:ok, %{error: false}} =
               create_task(agent_id, %{"source_message_id" => blank_id}, blank_opts)

      assert_received {:mixed_turn_task_create, blank_args}
      assert blank_args["tool_context"]["acting"]["source_message_id"] == blank_id
      assert [%{"source_message_id" => ^blank_id}] = blank_args["tool_context"]["trusted_origins"]
    end

    test "two distinct humans in requester_source_message_ids stay :unnamed and fail closed across person-bound tools while allowing explicit task.create and own_work",
         %{agent_id: agent_id} do
      use_task_provider()
      with_env(:salix_agent, :schedules_mod, MultiRequesterSchedules)
      with_env(:salix_agent, :task_request_adapter_mod, MultiRequesterTaskRequests)

      id_a = "slack:C_A:1700000100.000100"
      id_b = "slack:C_B:1700000200.000200"
      origin_a = group_origin(agent_id, id_a, "T_A", "U_ALICE")
      origin_b = group_origin(agent_id, id_b, "T_B", "U_BOB")
      stage(agent_id, id_a, "T_A", origin: origin_a)
      stage(agent_id, id_b, "T_B", origin: origin_b)

      opts = [
        role: "router",
        source_message_ids: [id_a, id_b],
        requester_source_message_ids: [id_a, id_b]
      ]

      for {tool, args} <- [
            {"oauth.list_credentials", %{}},
            {"calendar.list_items",
             %{
               "calendar_id" => "primary",
               "range_start_ms" => 1_700_000_000_000,
               "range_end_ms" => 1_700_086_400_000
             }},
            {"device.list", %{}},
            {"schedule.create", %{"interval_minutes" => 60, "prompt" => "hi"}},
            {"loop.create", %{"path" => "/watch.c"}}
          ] do
        assert {:ok, %{error: true, error_class: "acting_source_required", content: guidance}} =
                 ExternalToolCall.execute(agent_id, @session, tool, args, opts),
               "expected acting_source_required for #{tool}"

        refute guidance =~ "call envelope",
               "CMFT guidance must not mention call envelope: #{guidance}"

        refute guidance =~ "call {tool, params, source_message_id}"
      end

      refute_received {:schedule_created, _, _}

      # task_request.* sees :unnamed (origin nil) and fails closed.
      assert {:ok, %{error: true}} =
               ExternalToolCall.execute(agent_id, @session, "task_request.targets", %{}, opts)

      assert_received {:task_request_targets, :unnamed, nil}

      # Unnamed task.create fails closed and lists both signed people + own_work.
      assert {:ok, %{error: true, error_class: "acting_source_required", content: task_guidance}} =
               create_task(agent_id, %{}, opts)

      assert task_guidance =~ id_a
      assert task_guidance =~ id_b
      assert task_guidance =~ "own_work: true"
      refute task_guidance =~ "call envelope"
      refute_received {:mixed_turn_task_create, _}

      # Explicit source_message_id for human A succeeds and binds human A.
      assert {:ok, %{error: false}} =
               create_task(agent_id, %{"source_message_id" => id_a}, opts)

      assert_received {:mixed_turn_task_create, args_a}
      assert args_a["tool_context"]["acting"]["kind"] == "person"
      assert args_a["tool_context"]["acting"]["source_message_id"] == id_a

      # Explicit own_work: true succeeds and clears people.
      assert {:ok, %{error: false}} = create_task(agent_id, %{"own_work" => true}, opts)
      assert_received {:mixed_turn_task_create, own_args}
      assert own_args["tool_context"]["acting"] == %{"kind" => "none"}

      # Explicit own_work: true schedule.create succeeds in multi-person batch,
      # binds no creator, and sends no receipt.
      assert {:ok, %{error: false, content: multi_own_sched_content}} =
               ExternalToolCall.execute(
                 agent_id,
                 @session,
                 "schedule.create",
                 %{
                   "run_at" => "2026-12-28T10:10:00Z",
                   "prompt" => "Check unanswered question",
                   "own_work" => true,
                   "dedupe_key" => "checkback:C_MULTI:T_1"
                 },
                 opts
               )

      assert_received {:schedule_created, _id, multi_own_sched_params}
      assert multi_own_sched_params[:ifc_creator] == nil
      assert %{"receipt" => %{"status" => "not_sent"}} = Jason.decode!(multi_own_sched_content)

      # own_work: true with cron is rejected and never creates a schedule.
      assert {:ok, %{error: true, content: cron_err}} =
               ExternalToolCall.execute(
                 agent_id,
                 @session,
                 "schedule.create",
                 %{
                   "cron" => "*/5 * * * *",
                   "prompt" => "Hidden recurring check",
                   "own_work" => true,
                   "dedupe_key" => "checkback:C_MULTI:cron"
                 },
                 opts
               )

      assert cron_err =~ "one-shot 'run_at'"
      refute_received {:schedule_created, _, _}
    end
  end

  defmodule SettlementImProvider do
    @behaviour SalixAgent.Tools.ImRouter

    @impl true
    def list_connects(_agent_id) do
      {:ok,
       [
         %{"provider" => "internal", "connect_id" => "internal"},
         %{"provider" => "slack", "connect_id" => "sl_1"}
       ]}
    end

    @impl true
    def provider_manual("internal"), do: MixedTurnTaskProvider.provider_manual("internal")

    def provider_manual("slack") do
      {:ok,
       %{
         "provider" => "slack",
         "apis" => [
           %{
             "name" => "slack.reply_message",
             "roles" => ["router", "worker"],
             "safety" => "write",
             "description" => "Reply in a Slack thread.",
             "required_params" => ["channel", "thread_ts", "text"],
             "parameters" => %{
               "connect_id" => "Slack connect id",
               "channel" => "Channel id",
               "thread_ts" => "Thread ts",
               "text" => "Reply text"
             }
           }
         ]
       }}
    end

    def provider_manual(_), do: {:error, :unsupported}

    @impl true
    def call_api(_agent_id, _connect_id, "internal.task.create", params) do
      if pid = SystemsRuntime.get_env(:salix_agent, :external_tool_call_test_pid) do
        SystemsRuntime.Proc.send(pid, {:external_im_call, "internal.task.create", params})
      end

      {:ok, %{"created" => true, "conversation_id" => "cnv_settled_task"}}
    end

    def call_api(_agent_id, _connect_id, "slack.reply_message", params) do
      {:ok,
       %{
         "ok" => true,
         "channel" => params["channel"],
         "thread_ts" => params["thread_ts"],
         "ts" => "1700000009.000100"
       }}
    end
  end

  describe "external turn owed settlement via ExternalToolCall" do
    test "same-thread reply and named task handoff settle owed input; other-thread reply does not",
         %{agent_id: agent_id} do
      prev_im = SystemsRuntime.fetch_env(:salix_agent, :im_provider_mod)
      SystemsRuntime.put_env(:salix_agent, :im_provider_mod, SettlementImProvider)

      on_exit(fn ->
        case prev_im do
          {:ok, v} -> SystemsRuntime.put_env(:salix_agent, :im_provider_mod, v)
          :error -> SystemsRuntime.delete_env(:salix_agent, :im_provider_mod)
        end
      end)

      {:ok, agent} = SalixAgent.AgentControl.get_record(agent_id)
      group_id = agent["group_id"]

      stage_owed = fn source, thread, seq ->
        src_origin =
          origin(source, thread)
          |> Map.put("agent_group_id", group_id)
          |> Map.put("principal_ref", %{
            "version" => 1,
            "kind" => "connected",
            "provider" => "slack",
            "subject_id" => "U_#{seq}",
            "group_id" => group_id,
            "connect_id" => "sl_1"
          })

        entry = %{
          source_message_id: source,
          conversation_message_id: "msg1_settle_#{seq}",
          conversation_source: %{
            "group_id" => group_id,
            "conversation_id" => "cnv1_settle",
            "participant_id" => "ptp1_settle",
            "generation" => @session,
            "start_seq" => 0,
            "seq" => seq
          },
          payload: %{
            session_id: @session,
            kind: "user",
            role: "user",
            content: "input " <> source,
            trusted_origin: src_origin
          }
        }

        assert {:ok, :committed, []} = SessionDelivery.stage(agent_id, entry, cmft_check: true)
        src_origin
      end

      # 1. Reply in X's thread settles X; reply in another thread leaves X unsettled.
      origin_x = stage_owed.("src_reply_x", "T1", 1)
      origin_z = stage_owed.("src_reply_z", "T3", 2)

      assert :ok =
               SalixAgent.ExternalTurnSources.seen(agent_id, @session, [
                 "src_reply_x",
                 "src_reply_z"
               ])

      assert {:ok, %{error: false}} =
               ExternalToolCall.execute(
                 agent_id,
                 @session,
                 "im_api.slack.reply_message",
                 %{
                   "connect_id" => "sl_1",
                   "channel" => "C1",
                   "thread_ts" => "T1",
                   "text" => "Got it"
                 },
                 role: "router",
                 source_message_ids: ["src_reply_x", "src_reply_z"],
                 requester_source_message_ids: ["src_reply_x"],
                 origins: %{"src_reply_x" => origin_x, "src_reply_z" => origin_z}
               )

      assert {:ok, %{"status" => "idle", "unsettled" => [remaining]}} =
               AgentActor.external_activity(agent_id, @session, "idle", nil)

      assert remaining["source_message_id"] == "src_reply_z"

      # 2. Named im_api.internal.task.create (non own_work) settles the named source.
      origin_task = stage_owed.("src_task_x", "T4", 3)
      assert :ok = SalixAgent.ExternalTurnSources.seen(agent_id, @session, ["src_task_x"])

      assert {:ok, %{error: false}} =
               ExternalToolCall.execute(
                 agent_id,
                 @session,
                 "im_api.internal.task.create",
                 %{
                   "connect_id" => "internal",
                   "content" => "Investigate alert",
                   "source_message_id" => "src_task_x"
                 },
                 role: "router",
                 source_message_ids: ["src_task_x"],
                 requester_source_message_ids: ["src_task_x"],
                 origins: %{"src_task_x" => origin_task}
               )

      assert {:ok, %{"status" => "idle", "unsettled" => []}} =
               AgentActor.external_activity(agent_id, @session, "idle", nil)
    end

    test "ExternalToolCall router propagates target_widget_ids and target_widget_id into im_api.internal.task.create tool_context",
         %{agent_id: agent_id} do
      prev_im = SystemsRuntime.fetch_env(:salix_agent, :im_provider_mod)
      prev_pid = SystemsRuntime.get_env(:salix_agent, :external_tool_call_test_pid)
      SystemsRuntime.put_env(:salix_agent, :im_provider_mod, SettlementImProvider)
      SystemsRuntime.put_env(:salix_agent, :external_tool_call_test_pid, self())

      on_exit(fn ->
        case prev_im do
          {:ok, v} -> SystemsRuntime.put_env(:salix_agent, :im_provider_mod, v)
          :error -> SystemsRuntime.delete_env(:salix_agent, :im_provider_mod)
        end

        if prev_pid,
          do: SystemsRuntime.put_env(:salix_agent, :external_tool_call_test_pid, prev_pid),
          else: SystemsRuntime.delete_env(:salix_agent, :external_tool_call_test_pid)
      end)

      {:ok, agent} = SalixAgent.AgentControl.get_record(agent_id)
      group_id = agent["group_id"]
      widget_id = "hwg_00000000-0000-4000-8000-000000000123"

      internal_origin = %{
        "provider" => "internal",
        "source_actor_type" => "user",
        "source_message_id" => "src_ext_widget_1",
        "agent_group_id" => group_id,
        "target_widget_id" => widget_id
      }

      stage(agent_id, "src_ext_widget_1", "T_ext", origin: internal_origin)

      assert {:ok, %{error: false}} =
               ExternalToolCall.execute(
                 agent_id,
                 @session,
                 "im_api.internal.task.create",
                 %{
                   "connect_id" => "internal",
                   "content" => "Monitor card every 15m"
                 },
                 role: "router",
                 source_message_ids: ["src_ext_widget_1"],
                 requester_source_message_ids: ["src_ext_widget_1"],
                 origins: %{"src_ext_widget_1" => internal_origin}
               )

      assert_received {:external_im_call, "internal.task.create", call_params}
      assert call_params["tool_context"]["target_widget_id"] == widget_id
      assert call_params["tool_context"]["target_widget_ids"] == [widget_id]

      # Multi-widget origin sealed by ConversationDelivery propagates full target_widget_ids without forcing a single target_widget_id
      widget_id_2 = "hwg_00000000-0000-4000-8000-000000000456"

      multi_origin = %{
        "provider" => "internal",
        "source_actor_type" => "user",
        "source_message_id" => "src_ext_widget_multi",
        "agent_group_id" => group_id,
        "target_widget_ids" => [widget_id, widget_id_2]
      }

      stage(agent_id, "src_ext_widget_multi", "T_ext_multi", origin: multi_origin)

      assert {:ok, %{error: false}} =
               ExternalToolCall.execute(
                 agent_id,
                 @session,
                 "im_api.internal.task.create",
                 %{
                   "connect_id" => "internal",
                   "content" => "Monitor cards every 15m"
                 },
                 role: "router",
                 source_message_ids: ["src_ext_widget_multi"],
                 requester_source_message_ids: ["src_ext_widget_multi"],
                 origins: %{"src_ext_widget_multi" => multi_origin}
               )

      assert_received {:external_im_call, "internal.task.create", multi_params}
      assert is_nil(multi_params["tool_context"]["target_widget_id"])
      assert multi_params["tool_context"]["target_widget_ids"] == [widget_id, widget_id_2]
    end
  end
end
