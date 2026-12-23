defmodule SalixAgent.BoundRequesterTest do
  # Tools run for the CMFT MCP gateway with the acting person bound apart
  # (`requester_source_message_ids`): IM delegation discovery and the owner RPC.
  use ExUnit.Case, async: false

  alias SalixAgent.AgentActor
  alias SalixAgent.Tools.ImRouter

  # The IM provider seam: a Task's delegated connect is listed only for the
  # Task command origin the discovery context carries, as
  # `SalixIM.TaskExecution` grants it.
  defmodule DelegatingProvider do
    @moduledoc false
    def list_connects(_agent_id, context) do
      send(self(), {:discovery_context, context})

      delegated =
        case SalixStore.ActingPerson.origin(context) do
          %{"conversation_kind" => "agent_task"} ->
            [
              %{
                "connect_id" => "sl_delegated",
                "provider" => "slack",
                "task_execution_requests" => [
                  %{"api" => "slack.post_message", "params" => %{"channel" => "C_SECRET"}}
                ]
              }
            ]

          _ ->
            []
        end

      {:ok, delegated ++ [%{"connect_id" => "internal", "provider" => "internal"}]}
    end
  end

  @task_origin %{
    "provider" => "internal",
    "conversation_kind" => "agent_task",
    "source_message_id" => "src_task"
  }
  @reply_origin %{"provider" => "slack", "source_message_id" => "src_reply"}

  setup do
    prev = SystemsRuntime.get_env(:salix_agent, :im_provider_mod)
    SystemsRuntime.put_env(:salix_agent, :im_provider_mod, DelegatingProvider)

    on_exit(fn ->
      if prev,
        do: SystemsRuntime.put_env(:salix_agent, :im_provider_mod, prev),
        else: SystemsRuntime.delete_env(:salix_agent, :im_provider_mod)
    end)

    :ok
  end

  defp connect_ids(ctx) do
    %{agent_id: "agt_w", session_id: "ses_w", role: "worker"}
    |> Map.merge(ctx)
    |> then(&ImRouter.list_im_connects(%{}, &1))
    |> Jason.decode!()
    |> Map.fetch!("connects")
    |> Enum.map(& &1["connect_id"])
  end

  test "with no bound input, delegation discovery never falls back to the reply origins" do
    unbound = %{
      source_message_ids: ["src_reply", "src_task"],
      trusted_origins: [@reply_origin, @task_origin],
      requester_source_message_ids: []
    }

    assert connect_ids(unbound) == ["internal"]

    # Bound to the Task command: its delegated connect is listed.
    bound =
      unbound
      |> Map.put(:requester_source_message_ids, ["src_task"])
      |> Map.put(:acting, {:person, @task_origin, "src_task"})

    assert connect_ids(bound) == ["sl_delegated", "internal"]

    # A context without a binding binds the activation's one source, never
    # the last of several.
    assert connect_ids(Map.delete(unbound, :requester_source_message_ids)) == ["internal"]

    assert connect_ids(%{source_message_ids: ["src_task"], trusted_origins: [@task_origin]}) ==
             ["sl_delegated", "internal"]
  end

  test "a bound call's default destination is its reply sources' one chat, never the person's" do
    a = %{
      "provider" => "qq",
      "provider_context" => %{"connect_id" => "c", "chat_id" => "group:A", "message_id" => "m1"}
    }

    a_later = put_in(a, ["provider_context", "message_id"], "m2")
    b = put_in(a, ["provider_context", "chat_id"], "group:B")

    bind = fn replies ->
      acting = SalixAgent.ToolCallProvenance.act_for(%{}, a, "src_a").acting

      SalixAgent.SessionToolExecution.bind_requester(
        %{trusted_origins: replies},
        ["src_a"],
        acting
      )
    end

    assert %{acting: {_kind, ^a, "src_a"}, reply_origin: ^b} = bind.([b])
    assert bind.([a, a_later]).reply_origin == a_later
    assert bind.([a, b]).reply_origin == nil
    assert bind.([]).reply_origin == nil

    # The provider context carries it, nil included, so a send never falls
    # back to the person's origin.
    _ =
      connect_ids(%{
        requester_source_message_ids: [],
        reply_origin: nil,
        acting: {:person, a, "src_a"}
      })

    assert_received {:discovery_context, %{"reply_origin" => nil}}
  end

  test "an owner without a versioned owner RPC is outdated, never a fallback" do
    assert {:error, :session_owner_outdated} =
             AgentActor.call_bound_owner(
               SystemsRuntime.Proc.node(),
               :commit_external_tool_events_from_a_later_release,
               ["agt", "ses", [], []],
               5_000
             )
  end
end
