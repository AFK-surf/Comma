defmodule SalixIM.GroupTriageDelegatorTest do
  @moduledoc """
  A triage delegation goes through the real `SalixIM.TaskPlacement`: a private
  Task of the Group's read-only triage Worker, named by its batch, with
  nothing written to the chat. The product ports (`SalixIM.Ports.TaskCreate`,
  `SalixIM.Ports.GroupTriageWorkers`) are stubs that record what they were
  asked.
  """

  use SystemsClock.Case, async: false

  alias SalixIM.GroupTriage.LarkSuite.TaskDelegator
  alias SalixStore.{Ids, Keys}

  defmodule Product do
    @moduledoc false
    @behaviour SalixIM.Ports.TaskCreate

    defp owner, do: SystemsRuntime.fetch_env!(:salix_im, :lark_delegator_test_owner)

    @impl true
    def task_worker(_scope), do: {:error, :not_asked}
    @impl true
    def runs_on(_scope, request), do: {:ok, request}
    @impl true
    def session_model(_scope, choice), do: {:ok, choice}

    @impl true
    def create_task_conversation(group_id, delegator, target, attrs) do
      SystemsRuntime.Proc.send(owner(), {:created, group_id, delegator, target, attrs})
      {:ok, %{"conversation_id" => "cnv1_lark_triage_task"}}
    end
  end

  defmodule Workers do
    @moduledoc false
    @behaviour SalixIM.Ports.GroupTriageWorkers

    @impl true
    def ensure_worker(tenant_id, group_id, agent_id) do
      SystemsRuntime.Proc.send(
        SystemsRuntime.fetch_env!(:salix_im, :lark_delegator_test_owner),
        {:worker, tenant_id, group_id, agent_id}
      )

      case SystemsRuntime.get_env(:salix_im, :lark_delegator_test_worker_result) do
        nil ->
          SalixAgent.Control.create_owned_preallocated(
            %{
              "group_id" => group_id,
              "role" => "worker",
              "name" => "Group chat investigation",
              "purpose" => SalixAgent.GroupTriagePolicy.purpose(),
              "hidden" => true,
              "runtime_config" => %{"kind" => "internal"}
            },
            tenant_id,
            agent_id
          )

        result ->
          result
      end
    end
  end

  setup do
    SalixAgent.TestSupport.stop_all_agents()

    keys = [
      {:salix_store, :s3_backend, SalixStore.S3.Fake},
      {:salix_im, :task_create_mod, Product},
      {:salix_im, :group_triage_workers_mod, Workers},
      {:salix_im, :lark_delegator_test_owner, SystemsRuntime.Proc.self()},
      {:salix_im, :lark_delegator_test_worker_result, nil}
    ]

    previous =
      Enum.map(keys, fn {app, key, _value} -> {app, key, SystemsRuntime.get_env(app, key)} end)

    Enum.each(keys, fn
      {app, key, nil} -> SystemsRuntime.delete_env(app, key)
      {app, key, value} -> SystemsRuntime.put_env(app, key, value)
    end)

    start_supervised!(SalixStore.S3.Fake)

    on_exit(fn ->
      SalixAgent.TestSupport.stop_all_agents()

      Enum.each(previous, fn
        {app, key, nil} -> SystemsRuntime.delete_env(app, key)
        {app, key, value} -> SystemsRuntime.put_env(app, key, value)
      end)
    end)

    tenant_id = SalixAgent.TestSupport.new_tenant_id()
    group_id = Ids.new_group_id(tenant_id)
    SalixAgent.TestSupport.create_control_group!(group_id, %{"name" => "研发部"})

    router =
      SalixAgent.TestSupport.create_control_agent_in_group!(tenant_id, group_id, %{
        "name" => "Router",
        "role" => "router"
      })

    {:ok, _group} =
      SalixStore.CasRecord.update(Keys.ctl_group(group_id), fn group ->
        Map.merge(group, %{
          "router_agent_id" => router["agent_id"],
          "default_task_place" => %{"kind" => "cloud_vm"}
        })
      end)

    batch = %{
      id: "ltb_delegate",
      tenant_id: tenant_id,
      group_id: group_id,
      provider: "feishu",
      connect_id: "con_feishu_rd",
      router_agent_id: router["agent_id"],
      chat_id: "oc_rd",
      chat_name: "研发群",
      thread_key: "",
      target_message_id: "om_target",
      messages_json: [%{"sender_name" => "王小明", "text" => "支付回调又超时了"}]
    }

    decision = %{kind: "delegate", task_title: "排查支付回调超时", task_prompt: "查回调超时的原因"}

    {:ok, batch: batch, decision: decision}
  end

  test "the investigation is told what a message quotes, up to a bound", ctx do
    quoted = "refund 20261 was approved " <> String.duplicate("x", 5_000) <> "END"

    message = %{
      "sender_name" => "Lin",
      "text" => "is this still true?",
      "reply_to" => %{"message_id" => "7", "sender_name" => "Relay", "text" => quoted}
    }

    batch = %{ctx.batch | provider: "telegram", thread_key: "77", messages_json: [message]}

    assert {:ok, _task} =
             TaskDelegator.delegate(batch, %{"provider" => "telegram"}, ctx.decision,
               external_chat: true
             )

    assert_received {:created, _group, _delegator, _worker, attrs}
    assert attrs["content"] =~ "refund 20261 was approved"
    refute attrs["content"] =~ "END"
    assert attrs["conversation_metadata"]["group_triage"]["thread_key"] == "77"
  end

  for provider <- ~w(feishu lark) do
    @provider provider

    test "#{provider}: the investigation is a private Task of the read-only Worker; the chat gets nothing",
         ctx do
      owner = SystemsRuntime.Proc.self()
      batch = %{ctx.batch | provider: @provider}

      # The chat has no outside members, as the platform tells it live.
      provider_call = fn _provider, _agent_id, _connect, op, params ->
        SystemsRuntime.Proc.send(owner, {:provider_call, op, params})
        {:ok, %{"chat_id" => "oc_rd", "external" => false}}
      end

      assert {:ok, "cnv1_lark_triage_task"} =
               TaskDelegator.delegate(batch, %{"provider" => @provider}, ctx.decision,
                 provider_call: provider_call
               )

      assert_received {:worker, _tenant, group_id, worker}
      assert_received {:created, ^group_id, delegator, ^worker, attrs}
      assert {group_id, delegator} == {batch.group_id, batch.router_agent_id}

      # Not the Group's Task agent: the Group's own triage Worker, inside Salix.
      assert worker != batch.router_agent_id
      refute attrs["runs_on"] == %{"kind" => "cloud_vm"}
      assert attrs["client_request_id"] == "group-triage:ltb_delegate"

      # The chat scope the Worker's tools are held to.
      assert attrs["conversation_metadata"] == %{
               "group_triage" => %{
                 "provider" => @provider,
                 "batch_id" => "ltb_delegate",
                 "connect_id" => "con_feishu_rd",
                 "chat_id" => "oc_rd",
                 "thread_key" => "",
                 "external" => false
               }
             }

      assert attrs["title"] == "排查支付回调超时"
      assert attrs["content"] =~ "查回调超时的原因"
      assert attrs["content"] =~ "王小明: 支付回调又超时了"
      assert attrs["content"] =~ "(chat_id oc_rd, connect_id con_feishu_rd), message om_target."

      # One live read of the chat; no receipt, card or thread binding.
      assert_received {:provider_call, "get_chat", %{"chat_id" => "oc_rd"}}
      refute_received {:provider_call, _op, _params}
    end
  end

  test "telegram: the investigation is a private Task held to an external chat", ctx do
    batch = %{ctx.batch | provider: "telegram", connect_id: "con_tg", chat_id: "-1001"}

    refused = fn _provider, _agent, _connect, op, _params ->
      flunk("no live read of a Telegram chat: #{op}")
    end

    assert {:ok, _task} =
             TaskDelegator.delegate(batch, %{"provider" => "telegram"}, ctx.decision,
               provider_call: refused,
               external_chat: true
             )

    assert_received {:created, _group_id, _delegator, worker, attrs}
    assert worker != batch.router_agent_id

    assert %{"provider" => "telegram", "chat_id" => "-1001", "external" => true} =
             attrs["conversation_metadata"]["group_triage"]
  end

  test "each delivery into an investigation's Task carries its chat scope to the Worker" do
    scope = %{"provider" => "lark", "batch_id" => "ltb_1", "chat_id" => "oc_rd"}

    record =
      SalixIM.ConversationMessage.delivery_record(
        %{
          "agent_group_id" => "grp",
          "conversation_id" => "cnv1_task",
          "kind" => "agent_task",
          "metadata" => %{"group_triage" => scope}
        },
        %{"message_id" => "msg_1", "seq" => 1},
        %{"participant_id" => "ptp_worker"},
        0
      )

    assert record["conversation_group_triage"] == scope
  end

  test "a chat that cannot be read counts as having outside members", ctx do
    unreadable = fn _provider, _agent_id, _connect, _op, _params -> {:error, :forbidden} end

    assert {:ok, _task} =
             TaskDelegator.delegate(ctx.batch, %{"provider" => "feishu"}, ctx.decision,
               provider_call: unreadable
             )

    assert_received {:created, _group_id, _delegator, _worker, attrs}
    assert attrs["conversation_metadata"]["group_triage"]["external"] == true
  end

  test "the delegation reuses the chat's live read from the batch's evaluation", ctx do
    refused = fn _provider, _agent, _connect, op, _params ->
      flunk("no second read of the chat: #{op}")
    end

    assert {:ok, _task} =
             TaskDelegator.delegate(ctx.batch, %{"provider" => "feishu"}, ctx.decision,
               provider_call: refused,
               external_chat: false
             )

    assert_received {:created, _group_id, _delegator, _worker, attrs}
    assert attrs["conversation_metadata"]["group_triage"]["external"] == false
  end

  test "a Group whose Worker cannot be made gets no Task", ctx do
    SystemsRuntime.put_env(
      :salix_im,
      :lark_delegator_test_worker_result,
      {:error, :agent_create_failed}
    )

    assert {:error, :agent_create_failed} =
             TaskDelegator.delegate(ctx.batch, %{}, ctx.decision,
               provider_call: fn _provider, _agent, _connect, _op, _params -> {:error, :no} end
             )

    refute_received {:created, _group_id, _delegator, _target, _attrs}
  end
end
