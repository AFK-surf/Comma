defmodule SalixVoice.RouterPersonaTest do
  use SystemsClock.Case, async: false

  alias SalixAgent.{AgentWorkspace, InternalSession, InternalSessionStore}
  alias SalixVoice.RouterPersona

  setup do
    tenant_id = SalixAgent.TestSupport.new_tenant_id()
    group_id = SalixStore.Ids.new_group_id(tenant_id)
    router_id = SalixStore.Ids.new_agent_id(group_id)
    %{group_id: group_id, router_id: router_id, tenant_id: tenant_id}
  end

  defp seed!(ctx, agent_attrs, texts) do
    SalixAgent.TestSupport.create_control_agent!(
      ctx.router_id,
      Map.merge(
        %{
          "tenant_id" => ctx.tenant_id,
          "group_id" => ctx.group_id,
          "role" => "router",
          "runtime_config" => %{"kind" => "internal"}
        },
        agent_attrs
      )
    )

    SalixAgent.TestSupport.create_control_group!(ctx.group_id, %{
      "tenant_id" => ctx.tenant_id,
      "router_agent_id" => ctx.router_id
    })

    {:ok, %{"router_session_id" => session_id}} = SalixAgent.Control.get_record(ctx.router_id)

    events =
      texts
      |> Enum.with_index(1)
      |> Enum.map(fn
        {{:user, text}, id} ->
          %{
            "type" => "delivery",
            "from_queue" => true,
            "message_id" => id,
            "role" => "user",
            "content" => text,
            "source_message_id" => "source-#{id}",
            "created_at" => id
          }

        {{:assistant, text}, id} ->
          %{"type" => "assistant", "message_id" => id, "content" => text, "created_at" => id}
      end)

    state =
      ctx.router_id
      |> InternalSession.new(session_id, %{"created_at" => 0})
      |> InternalSession.apply_events(events)

    {:ok, server} =
      SalixAgent.Fleet.ensure_started(ctx.router_id, create: false, startup_mode: :passive)

    assert {:parked, _} = SalixAgent.Server.info(server)
    :ok = InternalSessionStore.prepare_seed(ctx.router_id, state)
  end

  test "a call speaks with the Router's name, own instructions, notes and newest texts", ctx do
    seed!(
      ctx,
      %{
        "name" => "Dot",
        "system_prompt" => "Shared Router rules.",
        "router_system_prompt" => "Shared Router rules.\n\nYou are cheerful; call the user boss."
      },
      [{:user, "Book the dentist for Friday."}, {:assistant, "Booked for 3 pm."}]
    )

    {:ok, write} =
      AgentWorkspace.prepare_write(ctx.router_id, "/memory/semantic/user.md", "Lives in Beijing.")

    {:ok, _} = AgentWorkspace.seed_operation(ctx.router_id, "seed-notes", %{}, [write])

    assert {:ok, persona} = RouterPersona.resolve(ctx.group_id)
    assert persona.name == "Dot"
    # The shared prompt the Router's own instructions start with is not persona.
    assert persona.persona == "You are cheerful; call the user boss."
    assert persona.notes == "Lives in Beijing."

    assert persona.input == [
             %{"role" => "user", "text" => "Book the dentist for Friday."},
             %{"role" => "assistant", "text" => "Booked for 3 pm."}
           ]
  end

  test "a Router nobody named speaks as Comma; history keeps the newest texts in bounds", ctx do
    old = String.duplicate("a", 1_400)

    seed!(
      ctx,
      %{"name" => "Default workspace Router"},
      List.duplicate({:user, old}, 20) ++ [{:assistant, "Newest."}]
    )

    assert {:ok, persona} = RouterPersona.resolve(ctx.group_id)
    assert persona.name == "Comma"
    assert persona.persona == nil
    assert persona.notes == nil
    assert List.last(persona.input) == %{"role" => "assistant", "text" => "Newest."}
    assert persona.input |> Enum.map(&byte_size(&1["text"])) |> Enum.sum() <= 10 * 1024
    assert length(persona.input) < 21
  end

  test "a call keeps the Router's identity when its history cannot be read", ctx do
    seed!(ctx, %{"name" => "Dot", "router_system_prompt" => "Call the user boss."}, [
      {:user, "Hello."}
    ])

    {:ok, %{"router_session_id" => session_id}} = SalixAgent.Control.get_record(ctx.router_id)

    SalixStore.Repo.query!("UPDATE salix_sessions SET deleted_at = now() WHERE session_id = $1", [
      session_id
    ])

    assert {:ok, persona} = RouterPersona.resolve(ctx.group_id)
    assert persona.name == "Dot"
    assert persona.persona == "Call the user boss."
    assert persona.input == []
  end

  test "a Group without a Router has no persona", ctx do
    assert {:error, "router_unavailable"} = RouterPersona.resolve(ctx.group_id)
  end
end
