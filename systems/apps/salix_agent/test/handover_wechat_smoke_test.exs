defmodule SalixAgent.HandoverWechatSmokeTest do
  # End-to-end smoke test reproducing the production WeChat + cold_cache handover
  # + unread proactive-direct-ctx flow through InternalSessionActor, Handover,
  # AgentDeliveryPayload, TerminalReply, SessionToolDispatch, and a scripted LLM.
  use SystemsClock.Case, async: false
  use SalixAgent.TestSupport.Settle
  require SystemsRuntime.Proc

  alias SalixAgent.{
    InternalSession,
    InternalSessionStore,
    LLM,
    ProviderReplyObligation
  }

  alias SalixIM.AgentDeliveryPayload
  alias SalixStore.Ids

  @connect_id "imc1_wx_smoke"

  defmodule ColdClaudeResolver do
    @behaviour SalixAgent.LlmResolver

    @impl true
    def resolve(_agent_id) do
      {:ok,
       %{
         "model" => "claude-fable-latest",
         "protocol" => "anthropic",
         "profile_id" => "prf_smoke",
         "context_tokens" => 200_000,
         "handover" => %{"cold_marginal_mode" => false}
       }}
    end
  end

  defmodule ScriptLLM do
    @behaviour LLM
    require SystemsRuntime.Proc
    @owner_key {__MODULE__, :owner}

    def set_owner(owner), do: SystemsRuntime.PersistentTerm.put(@owner_key, owner)
    def clear_owner, do: SystemsRuntime.PersistentTerm.erase(@owner_key)

    @impl true
    def complete(messages, tools) do
      owner = SystemsRuntime.PersistentTerm.get(@owner_key)

      SystemsRuntime.Proc.send(
        owner,
        {:smoke_llm_request, SystemsRuntime.Proc.self(), messages, tools}
      )

      SystemsRuntime.Proc.receive do
        {:smoke_llm_response, response} -> response
      end
    end
  end

  defmodule CaptureWeChat do
    @behaviour SalixAgent.Tools.ImRouter
    @owner_key {__MODULE__, :owner}

    def set_owner(owner), do: SystemsRuntime.PersistentTerm.put(@owner_key, owner)
    def clear_owner, do: SystemsRuntime.PersistentTerm.erase(@owner_key)

    @impl true
    def list_connects(_agent_id) do
      {:ok,
       [
         %{"connect_id" => "internal", "provider" => "internal"},
         %{"connect_id" => "imc1_wx_smoke", "provider" => "wechat"}
       ]}
    end

    @impl true
    def provider_manual(provider), do: SalixIM.Provider.Manuals.manual(provider)

    @impl true
    def call_api(agent_id, "wechat", operation, args) do
      SystemsRuntime.Proc.send(
        SystemsRuntime.PersistentTerm.get(@owner_key),
        {:smoke_wechat_send, agent_id, operation, args}
      )

      {:ok, %{"ok" => true, "message_id" => "wx_receipt_1"}}
    end

    def call_api(_agent_id, _provider, _operation, _args),
      do: {:error, "unexpected_provider_call"}
  end

  setup do
    SalixAgent.TestSupport.stop_all_agents()
    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)

    if SystemsRuntime.Proc.whereis(SalixStore.S3.Fake),
      do: SalixStore.S3.Fake.reset(),
      else: start_supervised!(SalixStore.S3.Fake)

    prev_llm = SystemsRuntime.get_env(:salix_agent, :llm)
    prev_resolver = SystemsRuntime.get_env(:salix_agent, :llm_resolver)
    prev_im = SystemsRuntime.get_env(:salix_agent, :im_provider_mod)

    ScriptLLM.set_owner(self())
    CaptureWeChat.set_owner(self())
    SystemsRuntime.put_env(:salix_agent, :llm, ScriptLLM)
    SystemsRuntime.put_env(:salix_agent, :llm_resolver, ColdClaudeResolver)
    SystemsRuntime.put_env(:salix_agent, :im_provider_mod, CaptureWeChat)

    agent_id = SalixAgent.TestSupport.new_agent_id()
    agent = SalixAgent.TestSupport.create_control_agent!(agent_id, %{"role" => "router"})
    {:ok, _} = SalixAgent.Placement.ensure_started(agent_id, process_on_init: false)
    :ok = SalixAgent.Fleet.await_ownership_installed(agent_id)
    {:ok, session_id} = SalixStore.RuntimeIds.persisted_router_session_id(agent)

    on_exit(fn ->
      :ok = SalixAgent.TestSupport.await_session_quiet(agent_id, session_id)
      SalixAgent.TestSupport.stop_all_agents()
      ScriptLLM.clear_owner()
      CaptureWeChat.clear_owner()
      restore(:llm, prev_llm)
      restore(:llm_resolver, prev_resolver)
      restore(:im_provider_mod, prev_im)
    end)

    {:ok, agent_id: agent_id, agent: agent, session_id: session_id}
  end

  defp restore(key, nil), do: SystemsRuntime.delete_env(:salix_agent, key)
  defp restore(key, value), do: SystemsRuntime.put_env(:salix_agent, key, value)

  defp seed_old_turn_and_proactive_ctx!(agent_id, session_id) do
    old_ts = SystemsClock.system_time(:second) - 3_600

    {:ok, _} =
      InternalSessionStore.prepare_commit(agent_id, session_id, [
        %{"type" => "session_created", "session_id" => session_id, "name" => "Comma"},
        %{
          "type" => "delivery",
          "from_queue" => true,
          "session_id" => session_id,
          "message_id" => 1,
          "role" => "user",
          "content" => "earlier discussion about quarterly roadmap"
        },
        %{
          "type" => "assistant",
          "session_id" => session_id,
          "message_id" => 2,
          "content" => "Summarized the quarterly roadmap.",
          "model" => "claude-fable-latest",
          "profile_id" => "prf_smoke",
          "protocol" => "anthropic",
          "input_tokens" => 90_000,
          "request_summary_sequence" => 0,
          "request_compacted_through" => 0,
          "created_at" => old_ts
        },
        %{"type" => "ack", "session_id" => session_id, "last_ack_message_id" => 2},
        %{
          "type" => "delivery",
          "from_queue" => true,
          "session_id" => session_id,
          "message_id" => 3,
          "role" => "user",
          "no_wake" => true,
          "source_message_id" => "proactive-direct-ctx:alert-shard-3",
          "content" => "ALERT: Prod DB CPU 98% on shard-3 since 14:00 UTC"
        }
      ])

    :ok
  end

  defp deliver_wechat_followup!(agent_id, agent, source_id, text) do
    group_id = agent["group_id"] || Ids.new_group_id(Ids.new_tenant_id())
    group = %{"group_id" => group_id, "router_agent_id" => agent_id}

    metadata = %{
      "provider" => "wechat",
      "connect_id" => @connect_id,
      "wechat_id" => "wx_user_lin"
    }

    assert {:ok, routed} =
             AgentDeliveryPayload.provider_router_delivery(group, agent, text, metadata,
               source_message_id: source_id,
               trusted_source_text: text
             )

    assert {:ok, :created} =
             SalixAgent.deliver(
               agent_id,
               %{
                 content: routed["content"],
                 role: "user",
                 trusted_origin: routed["trusted_origin"]
               },
               source_message_id: source_id
             )
  end

  defp messages_text(messages) do
    messages
    |> Enum.map(fn msg ->
      content = msg[:content] || msg["content"] || ""
      if is_binary(content), do: content, else: inspect(content)
    end)
    |> Enum.join("\n")
  end

  defp read_session!(agent_id, session_id) do
    {:ok, session} = InternalSessionStore.read(agent_id, session_id)
    session
  end

  test "Scenario A: cold_cache handover preserves unread proactive-direct-ctx and WeChat reply succeeds in one round",
       %{agent_id: agent_id, agent: agent, session_id: session_id} do
    :ok = seed_old_turn_and_proactive_ctx!(agent_id, session_id)

    deliver_wechat_followup!(
      agent_id,
      agent,
      "im_provider:wechat:imc1_wx_smoke:m1",
      "刚才那个告警怎么回事？"
    )

    settle_receive({:smoke_llm_request, llm_pid, messages, _tools})

    # Cold-cache handover occurred at message 2, keeping unread proactive-direct-ctx (3)
    # and the new WeChat user message (4).
    pre_reply = read_session!(agent_id, session_id) |> InternalSession.export()
    assert pre_reply.handover["reason"] == "cold_cache"
    assert pre_reply.compacted_through == 2

    prompt_text = messages_text(messages)
    assert prompt_text =~ "ALERT: Prod DB CPU 98% on shard-3 since 14:00 UTC"
    assert prompt_text =~ "im_api.wechat.reply_text"
    assert prompt_text =~ @connect_id

    # Model immediately calls end_turn with im_api.wechat.reply_text.
    SystemsRuntime.Proc.send(
      llm_pid,
      {:smoke_llm_response,
       {:assistant, "",
        [
          %{
            id: "call_wx_ok",
            name: "end_turn",
            args: %{
              "outcome" => "done",
              "reply" => %{
                "tool" => "im_api.wechat.reply_text",
                "params" => %{
                  "connect_id" => @connect_id,
                  "text" => "已确认：shard-3 Prod DB CPU 达到 98%，正在排查。"
                }
              }
            }
          }
        ]}}
    )

    settle_receive({:smoke_wechat_send, ^agent_id, "wechat.reply_text", send_args})

    assert send_args["connect_id"] == @connect_id
    assert send_args["params"]["text"] =~ "shard-3"

    assert settle_until(fn ->
             session = read_session!(agent_id, session_id)
             exported = InternalSession.export(session)

             exported.status == :idle and
               ProviderReplyObligation.pending(session) == [] and
               exported.last_ack_message_id >= 4
           end)

    final_exported = read_session!(agent_id, session_id) |> InternalSession.export()
    refute Enum.any?(final_exported.events, &(&1["kind"] == "visible_reply_repair_exhausted"))
  end

  test "Scenario B: wrong end_turn reply tool returns valid WeChat target hint after sanitizePublic and model self-heals on round 2",
       %{agent_id: agent_id, agent: agent, session_id: session_id} do
    :ok = seed_old_turn_and_proactive_ctx!(agent_id, session_id)
    deliver_wechat_followup!(agent_id, agent, "im_provider:wechat:imc1_wx_smoke:m2", "告警状态？")

    # Round 1: model mistakenly tries im_api.internal.send_message.
    settle_receive({:smoke_llm_request, llm_pid_1, _messages_1, _tools_1})

    SystemsRuntime.Proc.send(
      llm_pid_1,
      {:smoke_llm_response,
       {:assistant, "",
        [
          %{
            id: "call_wrong_route",
            name: "end_turn",
            args: %{
              "outcome" => "done",
              "reply" => %{
                "tool" => "im_api.internal.send_message",
                "params" => %{
                  "connect_id" => "internal",
                  "conversation_id" => "cnv1_wrong_home",
                  "text" => "wrong destination"
                }
              }
            }
          }
        ]}}
    )

    # Round 2: model receives the sanitized TerminalReply refusal containing the valid WeChat target.
    settle_receive({:smoke_llm_request, llm_pid_2, messages_2, _tools_2})

    round_2_text = messages_text(messages_2)
    assert round_2_text =~ "im_api.wechat.reply_text"
    assert round_2_text =~ @connect_id

    # Model self-heals and sends the reply via im_api.wechat.reply_text.
    SystemsRuntime.Proc.send(
      llm_pid_2,
      {:smoke_llm_response,
       {:assistant, "",
        [
          %{
            id: "call_wx_healed",
            name: "end_turn",
            args: %{
              "outcome" => "done",
              "reply" => %{
                "tool" => "im_api.wechat.reply_text",
                "params" => %{
                  "connect_id" => @connect_id,
                  "text" => "已自愈切回微信回复：shard-3 CPU 98% 告警已确认。"
                }
              }
            }
          }
        ]}}
    )

    settle_receive({:smoke_wechat_send, ^agent_id, "wechat.reply_text", send_args})

    assert send_args["connect_id"] == @connect_id
    assert send_args["params"]["text"] =~ "已自愈切回微信回复"

    assert settle_until(fn ->
             session = read_session!(agent_id, session_id)
             exported = InternalSession.export(session)

             exported.status == :idle and
               ProviderReplyObligation.pending(session) == [] and
               exported.last_ack_message_id >= 4
           end)
  end
end
