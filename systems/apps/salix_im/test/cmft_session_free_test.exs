defmodule SalixIM.CmftSessionFreeTest do
  # A Router its Swarm's CMFT machine runs takes its Conversation through the
  # real consumer without its Session: no actor, state, record, archive or
  # segment. Only the inputs' dedupe rows and the Conversation frontier are
  # kept, and the cloud takes over from that frontier.
  use SystemsClock.Case, async: false
  use SalixAgent.TestSupport.Settle

  alias SalixAgent.{
    AgentActor,
    ExternalToolCall,
    InternalSession,
    InternalSessionActor,
    InternalSessionStore
  }

  alias SalixAgent.AgentActor.{SessionCommand, SessionDelivery}
  alias SalixIM.{ConversationServer, ConversationSource, RouterConversationInput}
  alias SalixStore.{Ids, Keys, S3}

  # The Swarm's CMFT machine: it takes every input and acks at once while
  # the Swarm is in CMFT mode.
  defmodule Machine do
    def maybe_dispatch_staged_delivery(_agent_id, _entry, _opts) do
      if on?(), do: {:cmft_forward, fn -> {:ok, %{"ok" => true}} end}, else: :passthrough
    end

    def runs_on_cmft?(_agent_id, _session_id), do: on?()
    def cmft_group?(_group_id), do: on?()

    def on?, do: SystemsRuntime.PersistentTerm.get({__MODULE__, :on}, false)
    def turn(on), do: SystemsRuntime.PersistentTerm.put({__MODULE__, :on}, on)
  end

  setup do
    SalixAgent.TestSupport.stop_all_agents()
    SalixIM.TestSupport.Fleet.stop_all!()

    overrides = [
      {:salix_store, :s3_backend, S3.Fake},
      {:salix_im, :agent_delivery_mod, SalixIM.TestSupport.AgentDelivery},
      {:salix_im, :session_activity_mod, SalixIM.TestSupport.SessionActivity},
      {:salix_agent, :conversation_source_mod, ConversationSource},
      {:salix_agent, :cmft_inbound_dispatcher, Machine},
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
    Machine.turn(true)

    on_exit(fn ->
      SalixAgent.TestSupport.stop_all_agents()
      SalixIM.TestSupport.Fleet.stop_all!()
      SystemsRuntime.PersistentTerm.erase({Machine, :on})

      Enum.each(previous, fn
        {app, key, nil} -> SystemsRuntime.delete_env(app, key)
        {app, key, value} -> SystemsRuntime.put_env(app, key, value)
      end)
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

    %{
      group: group,
      agent: agent,
      agent_id: agent["agent_id"],
      session_id: agent["router_session_id"],
      conversation: conversation
    }
  end

  @rounds 42

  test "42 CMFT rounds of input, tool calls, drafts and replies leave the Router Session without state",
       ctx do
    for round <- 1..@rounds do
      {:ok, message} =
        RouterConversationInput.append_user_message(ctx.group, %{"content" => "round #{round}"})

      await_frontier(ctx, message["seq"])

      # The first accepted input stored the Session once, empty; no later
      # round moves its revision.
      assert [%{"revision" => 1, "stored" => true}] = session_row(ctx)
      source = source_id(ctx, message)

      # The input's origin is kept with its dedupe row, accepted.
      assert {:ok, %{^source => %{"role" => "user", "origin" => origin}}} =
               InternalSessionStore.PG.load_dedupe_provenance(ctx.agent_id, ctx.session_id, [
                 source
               ])

      assert {:ok, true} =
               InternalSessionStore.input_committed?(ctx.agent_id, ctx.session_id, source)

      # A tool call the machine makes for the input's person.
      assert {:ok, %{}} =
               ExternalToolCall.execute(
                 ctx.agent_id,
                 ctx.session_id,
                 "fs.list_files",
                 %{"prefix" => "/"},
                 role: "router",
                 source_message_ids: [source],
                 requester_source_message_ids: [source]
               )

      # Its draft shows where a cloud draft of the input would.
      assert {:ok, _} =
               SessionCommand.external_activity(
                 ctx.agent_id,
                 ctx.session_id,
                 "working",
                 "drafting #{round}",
                 source: {source, origin}
               )

      draft = SalixAgent.DraftSurface.get(ctx.agent_id, ctx.session_id)
      assert draft["text"] == "drafting #{round}"
      assert draft["conversation_id"] == ctx.conversation["conversation_id"]
      assert draft["source_message_ids"] == [source]

      # The same input offered again is a duplicate.
      assert {:ok, :duplicate} =
               SessionDelivery.stage(
                 ctx.agent_id,
                 %{
                   source_message_id: source,
                   payload: %{
                     session_id: ctx.session_id,
                     kind: "user",
                     role: "user",
                     content: "round #{round}",
                     trusted_origin: origin
                   }
                 },
                 cmft_check: true
               )

      # The machine's reply joins the Conversation; the Router is not its
      # target, so the next round's drain only moves the frontier past it.
      assert {:ok, %{"seq" => _reply_seq}} =
               ConversationServer.append_group_conversation_agent_message(
                 ctx.group,
                 ctx.conversation["conversation_id"],
                 ctx.agent_id,
                 %{"client_request_id" => "reply-#{round}", "content" => "answer #{round}"}
               )

      SessionCommand.external_activity(ctx.agent_id, ctx.session_id, "idle", nil)

      assert {:ok, _} =
               AgentActor.settle_external_turn(
                 ctx.agent_id,
                 ctx.session_id,
                 SystemsClock.system_time(:millisecond),
                 timeout: 5_000
               )
    end

    # A last input: the drain passes the last reply too.
    {:ok, last} = RouterConversationInput.append_user_message(ctx.group, %{"content" => "last"})
    await_frontier(ctx, last["seq"])

    assert count("salix_session_records", ctx) == 0
    assert count("salix_session_archives", ctx) == 0
    assert count("salix_session_inputs", ctx) == 0
    assert count("salix_session_contexts", ctx) == 1

    assert count("salix_session_input_dedupe", ctx, "AND accepted_revision IS NOT NULL") ==
             @rounds + 1

    assert [%{"revision" => 1, "stored" => true}] = session_row(ctx)

    # Any release's reader finds the empty Session, its frontier and its
    # accepted inputs.
    {:ok, session} = InternalSessionStore.read(ctx.agent_id, ctx.session_id)
    assert InternalSession.get(session, :messages) == []
    assert get_in(source_progress(session), ["seq"]) == last["seq"]

    assert {:ok, true} =
             InternalSessionStore.input_committed?(
               ctx.agent_id,
               ctx.session_id,
               source_id(ctx, last)
             )

    prefix = Keys.agent_internal_runtime_session_segments_prefix(ctx.agent_id, ctx.session_id)
    assert Enum.count(S3.Fake.dump(), fn {key, _} -> String.starts_with?(key, prefix) end) == 0
    refute InternalSessionActor.running?(ctx.agent_id, ctx.session_id)
    refute InternalSessionActor.resident_durable?(ctx.agent_id, ctx.session_id)
  end

  test "the cloud takes over from the CMFT frontier and replays none of it", ctx do
    cmft =
      for n <- 1..3 do
        {:ok, message} =
          RouterConversationInput.append_user_message(ctx.group, %{"content" => "cmft #{n}"})

        message
      end

    await_frontier(ctx, List.last(cmft)["seq"])
    refute InternalSessionActor.running?(ctx.agent_id, ctx.session_id)

    # The Swarm returns to the cloud.
    Machine.turn(false)

    {:ok, cloud} =
      RouterConversationInput.append_user_message(ctx.group, %{"content" => "cloud 1"})

    session =
      settle_until(fn ->
        case InternalSessionStore.read(ctx.agent_id, ctx.session_id) do
          {:ok, session} ->
            if get_in(source_progress(session), ["seq"]) == cloud["seq"], do: session

          _not_yet ->
            nil
        end
      end)

    contents =
      session
      |> InternalSession.export()
      |> Map.fetch!(:messages)
      |> Enum.map(&(&1[:content] || ""))

    assert Enum.count(contents, &String.ends_with?(&1, "cloud 1")) == 1
    refute Enum.any?(contents, &(&1 =~ "cmft "))

    # The cloud writes the Session the external runtime stored.
    assert [%{"revision" => revision, "stored" => true}] = session_row(ctx)
    assert revision > 1

    for message <- cmft ++ [cloud] do
      assert {:ok, true} =
               InternalSessionStore.input_committed?(
                 ctx.agent_id,
                 ctx.session_id,
                 source_id(ctx, message)
               )
    end
  end

  test "a Router Session switched after CMFT carries its frontier and replays none of it", ctx do
    cmft =
      for n <- 1..3 do
        {:ok, message} =
          RouterConversationInput.append_user_message(ctx.group, %{"content" => "cmft #{n}"})

        message
      end

    await_frontier(ctx, List.last(cmft)["seq"])

    # The Swarm returns to the cloud and the Router starts a new Session.
    Machine.turn(false)

    assert {:ok, %{"router_session_id" => new_session_id}} =
             AgentActor.switch_router_session(
               ctx.agent_id,
               ctx.agent["tenant_id"],
               ctx.session_id
             )

    assert new_session_id != ctx.session_id

    {:ok, cloud} =
      RouterConversationInput.append_user_message(ctx.group, %{"content" => "cloud after switch"})

    session =
      settle_until(fn ->
        case InternalSessionStore.read(ctx.agent_id, new_session_id) do
          {:ok, session} ->
            if get_in(source_progress(session), ["seq"]) == cloud["seq"], do: session

          _not_yet ->
            nil
        end
      end)

    contents =
      session
      |> InternalSession.export()
      |> Map.fetch!(:messages)
      |> Enum.map(&(&1[:content] || ""))

    assert Enum.count(contents, &String.ends_with?(&1, "cloud after switch")) == 1
    refute Enum.any?(contents, &(&1 =~ "cmft "))
  end

  defp await_frontier(ctx, seq) do
    settle_until(fn ->
      case InternalSessionStore.load_session_sources(ctx.agent_id, ctx.session_id) do
        {:ok, sources} ->
          if Enum.any?(Map.values(sources), &(&1["seq"] == seq)), do: true

        _ ->
          nil
      end
    end)
  end

  defp source_progress(session),
    do: session |> InternalSession.conversation_sources() |> Map.values() |> List.first()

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

  defp session_row(ctx),
    do:
      rows(
        "SELECT revision, control_payload IS NOT NULL AS stored FROM salix_sessions WHERE agent_id = $1 AND session_id = $2",
        [ctx.agent_id, ctx.session_id]
      )

  defp count(table, ctx, extra \\ "") do
    [%{"n" => n}] =
      rows(
        "SELECT count(*)::bigint AS n FROM #{table} WHERE agent_id = $1 AND session_id = $2 #{extra}",
        [ctx.agent_id, ctx.session_id]
      )

    n
  end

  defp rows(sql, params) do
    %{columns: columns, rows: rows} = SalixStore.Repo.query!(sql, params)
    Enum.map(rows, &(columns |> Enum.zip(&1) |> Map.new()))
  end
end
