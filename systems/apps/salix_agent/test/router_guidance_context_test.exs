defmodule SalixAgent.RouterGuidanceContextTest do
  @moduledoc """
  Session-level Router static guidance (`SalixAgent.RouterGuidanceContext`)
  through `ContextProviders.prepare_activation_delta/2`.
  """
  use ExUnit.Case, async: true

  alias SalixAgent.{ContextProviders, MigrationNotice, RouterGuidanceContext}

  test "fresh and legacy Routers emit one router_guidance runtime message with digest state, then :none" do
    config = router_config()

    assert {:delta, delta} = ContextProviders.prepare_activation_delta(%{}, config)
    assert [message] = router_guidance_messages(delta)

    assert message["runtime_message_type"] == "runtime_guidance"
    assert message["content_kind"] == "model_context"
    assert message["source_refs"] == %{"providers" => [RouterGuidanceContext.provider()]}
    assert is_binary(message["content"]) and byte_size(message["content"]) > 0

    assert %{"digest" => digest} = delta.provider_state[RouterGuidanceContext.provider()]
    assert is_binary(digest) and byte_size(digest) == 64

    # Second turn with adopted state emits nothing.
    session = adopt(%{}, delta)
    assert :none = ContextProviders.prepare_activation_delta(session, config)

    # Legacy session missing model_context also emits router_guidance once, then :none.
    legacy = %{
      "context_provider_states" => %{"migration_notice" => %{"version" => 0}},
      "messages" => [%{"role" => "assistant", "content" => "earlier reply"}]
    }

    assert {:delta, legacy_delta} = ContextProviders.prepare_activation_delta(legacy, config)
    assert [legacy_msg] = router_guidance_messages(legacy_delta)
    assert legacy_msg["runtime_message_type"] == "runtime_guidance"
    assert legacy_msg["content_kind"] == "model_context"
    assert legacy_msg["source_refs"] == %{"providers" => [RouterGuidanceContext.provider()]}
    assert byte_size(legacy_msg["content"]) > 0

    assert legacy_delta.provider_state[RouterGuidanceContext.provider()]["digest"] == digest

    legacy_adopted = adopt(legacy, legacy_delta)
    assert :none = ContextProviders.prepare_activation_delta(legacy_adopted, config)
  end

  test "advancing compacted_through re-emits router_guidance once and then returns :none" do
    config = router_config()

    assert {:delta, delta1} = ContextProviders.prepare_activation_delta(%{}, config)
    assert [_msg1] = router_guidance_messages(delta1)
    digest = delta1.provider_state[RouterGuidanceContext.provider()]["digest"]

    session = adopt(%{}, delta1)
    assert :none = ContextProviders.prepare_activation_delta(session, config)

    compacted = Map.put(session, "compacted_through", 42)
    assert {:delta, delta2} = ContextProviders.prepare_activation_delta(compacted, config)
    assert [msg2] = router_guidance_messages(delta2)
    assert msg2["runtime_message_type"] == "runtime_guidance"
    assert msg2["content_kind"] == "model_context"
    assert byte_size(msg2["content"]) > 0

    assert delta2.provider_state[RouterGuidanceContext.provider()] == %{
             "digest" => digest,
             "compacted_through" => 42
           }

    compacted_adopted = adopt(compacted, delta2)
    assert :none = ContextProviders.prepare_activation_delta(compacted_adopted, config)
  end

  test "existing long session with an older router_guidance digest re-emits router_guidance once with the new digest, then returns :none" do
    config = router_config()
    provider = RouterGuidanceContext.provider()
    stale_digest = String.duplicate("0", 64)

    assert {:delta, initial_delta} = ContextProviders.prepare_activation_delta(%{}, config)
    current_digest = initial_delta.provider_state[provider]["digest"]
    assert is_binary(current_digest) and byte_size(current_digest) == 64
    assert current_digest != stale_digest

    session = adopt(%{}, initial_delta)
    assert is_map(session["context_provider_states"]["model_context"])
    assert :none = ContextProviders.prepare_activation_delta(session, config)

    stale_session =
      put_in(session, ["context_provider_states", provider, "digest"], stale_digest)

    assert {:delta, delta} = ContextProviders.prepare_activation_delta(stale_session, config)
    assert [message] = delta.messages
    assert [^message] = router_guidance_messages(delta)
    assert message["runtime_message_type"] == "runtime_guidance"
    assert message["content_kind"] == "model_context"
    assert message["source_refs"] == %{"providers" => [provider]}
    assert byte_size(message["content"]) > 0
    assert delta.provider_state[provider]["digest"] == current_digest

    adopted = adopt(stale_session, delta)
    assert :none = ContextProviders.prepare_activation_delta(adopted, config)
  end

  test "Workers receive no router_guidance state or message" do
    worker_config = %{router_config() | role: "worker"}

    case ContextProviders.prepare_activation_delta(%{}, worker_config) do
      :none ->
        :ok

      {:delta, delta} ->
        assert router_guidance_messages(delta) == []
        refute Map.has_key?(delta.provider_state, RouterGuidanceContext.provider())
    end
  end

  defp adopt(session, delta) do
    Map.merge(session, %{
      "context_provider_states" => ContextProviders.adopted_provider_state(delta),
      "messages" => [%{"role" => "assistant", "content" => "earlier reply"}]
    })
  end

  defp router_guidance_messages(delta) do
    provider = RouterGuidanceContext.provider()

    delta.messages
    |> Enum.filter(&(get_in(&1, ["source_refs", "providers"]) == [provider]))
  end

  defp router_config do
    %{
      role: "router",
      agent_id: "agt1_router",
      tenant_id: "ten1",
      group_id: "grp1",
      tool_disclosure: %{"tools" => []},
      migration_notice_version: MigrationNotice.version()
    }
  end
end
