defmodule SalixIM.Provider.InternalWorkerTaskFailureTest do
  use SystemsClock.Case, async: false

  alias SalixAgent.Tools.ImRouter
  alias SalixIM.{ConversationInput, Provider}
  alias SalixStore.{CasRecord, Ids, Keys}

  setup do
    start_supervised!(SalixStore.S3.Fake)
    start_supervised!(SalixIM.TestSupport.Fleet.Cleanup)

    for {app, key, value} <- [
          {:salix_store, :s3_backend, SalixStore.S3.Fake},
          {:salix_im, :agent_workspace_mod, SalixIM.TestSupport.AgentWorkspace},
          {:salix_agent, :im_provider_mod, Provider}
        ] do
      previous = SystemsRuntime.get_env(app, key)
      SystemsRuntime.put_env(app, key, value)

      on_exit(fn ->
        if previous == nil,
          do: SystemsRuntime.delete_env(app, key),
          else: SystemsRuntime.put_env(app, key, previous)
      end)
    end

    tenant = SalixAgent.TestSupport.new_tenant_id()
    group = Ids.new_group_id(tenant)

    router =
      SalixAgent.TestSupport.create_control_agent_in_group!(tenant, group, %{"role" => "router"})

    worker =
      SalixAgent.TestSupport.create_control_agent_in_group!(tenant, group, %{"role" => "worker"})

    assert {:ok, _} =
             CasRecord.update(Keys.ctl_group(group), fn record ->
               record
               |> Map.put("router_agent_id", router["agent_id"])
               |> Map.put("task_agent_id", worker["agent_id"])
               |> Map.put("owner_user_id", "fixture-user")
             end)

    %{group: group, router: router["agent_id"], worker: worker["agent_id"]}
  end

  test "internal.send_message persists worker_task_failure and worker_task_failure_detail in message metadata",
       ctx do
    assert {:ok, %{"conversation_id" => chat}} =
             ConversationInput.create_group_conversation(ctx.group, %{
               "kind" => "agent_task",
               "title" => "Failure metadata round-trip",
               "participants" => [
                 %{"actor_type" => "agent", "agent_id" => ctx.router, "role_label" => "router"},
                 %{"actor_type" => "agent", "agent_id" => ctx.worker, "role_label" => "worker"}
               ]
             })

    detail = %{
      "reason" => "rate_limit",
      "http_status" => 429,
      "cause" => "LLM provider returned HTTP 429"
    }

    assert {body, _effects} =
             ImRouter.call_dynamic_operation(
               "im_api.internal.send_message",
               %{
                 "connect_id" => "internal",
                 "conversation_id" => chat,
                 "content" => [
                   %{
                     "type" => "text",
                     "text" =>
                       "I stopped without a result: the model service could not continue this request (LLM provider returned HTTP 429). Nothing more will happen on this Task until it receives a new message."
                   }
                 ]
               },
               %{
                 agent_id: ctx.worker,
                 agent_group_id: ctx.group,
                 role: "worker",
                 worker_task_failure: true,
                 worker_task_failure_detail: detail
               }
             )

    assert %{"message_id" => message_id, "sent" => true} = Jason.decode!(body)

    assert {:ok, message} =
             SalixIM.Conversations.get_group_conversation_message(ctx.group, chat, message_id)

    assert message["metadata"]["worker_task_failure"] == true
    assert message["metadata"]["worker_task_failure_detail"] == detail
  end
end
