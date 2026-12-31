defmodule SalixAgent.MeetingRuntimeTest do
  use SystemsClock.Case, async: false

  alias SalixAgent.{AgentActor, MeetingRuntime, Placement}
  alias SalixStore.{Ids, Keys, S3}

  setup do
    SalixAgent.TestSupport.stop_all_agents()
    prev_s3 = SystemsRuntime.get_env(:salix_store, :s3_backend)
    prev_timeout = SystemsRuntime.fetch_env(:salix_agent, :meeting_stage_delivery_timeout_ms)
    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)

    if is_nil(SystemsRuntime.Proc.whereis(SalixStore.S3.Fake)),
      do: start_supervised!(SalixStore.S3.Fake)

    SalixStore.S3.Fake.reset()

    on_exit(fn ->
      SalixAgent.TestSupport.stop_all_agents()

      if prev_s3,
        do: SystemsRuntime.put_env(:salix_store, :s3_backend, prev_s3),
        else: SystemsRuntime.delete_env(:salix_store, :s3_backend)

      case prev_timeout do
        {:ok, value} ->
          SystemsRuntime.put_env(:salix_agent, :meeting_stage_delivery_timeout_ms, value)

        :error ->
          SystemsRuntime.delete_env(:salix_agent, :meeting_stage_delivery_timeout_ms)
      end
    end)

    tenant_id = Ids.new_tenant_id()
    group_id = Ids.new_group_id(tenant_id)
    agent_id = Ids.new_agent_id(group_id)
    session_id = Ids.new_session_id()
    now = SystemsClock.system_time(:second)

    {:ok, _} =
      S3.put(
        Keys.ctl_group(group_id),
        Jason.encode!(%{
          "tenant_id" => tenant_id,
          "group_id" => group_id,
          "name" => "Meeting Runtime Group",
          "created_at" => now,
          "updated_at" => now
        }),
        if_none_match: "*"
      )

    %{
      tenant_id: tenant_id,
      group_id: group_id,
      agent_id: agent_id,
      session_id: session_id,
      now: now
    }
  end

  test "commit_event uses a bounded stage_delivery timeout instead of hanging indefinitely",
       ctx do
    assert :ok =
             MeetingRuntime.ensure_agent(%{
               "tenant_id" => ctx.tenant_id,
               "group_id" => ctx.group_id,
               "agent_id" => ctx.agent_id,
               "session_id" => ctx.session_id,
               "name" => "__internal_meeting_agent",
               "system_prompt" => "meeting",
               "now" => ctx.now
             })

    assert {:ok, _pid} = Placement.ensure_started(ctx.agent_id, create: false)

    [{role_actor_pid, _}] =
      SystemsRuntime.Registry.lookup(SalixAgent.Registry, AgentActor.key(ctx.agent_id))

    SystemsRuntime.put_env(:salix_agent, :meeting_stage_delivery_timeout_ms, 50)
    :erlang.suspend_process(role_actor_pid)

    result =
      try do
        MeetingRuntime.commit_event(%{
          "tenant_id" => ctx.tenant_id,
          "group_id" => ctx.group_id,
          "agent_id" => ctx.agent_id,
          "session_id" => ctx.session_id,
          "source_id" => "meeting-timeout-test-1",
          "event" => %{"type" => "meeting_trigger", "meeting_id" => "mtg-timeout"},
          "now" => ctx.now
        })
      after
        :erlang.resume_process(role_actor_pid)
      end

    assert {:error, :stage_timeout} = result
  end
end
