defmodule SalixAgent.SessionKernelProvenanceQueryTest do
  @moduledoc """
  Coverage for the provenance query catalog
  (`runtime/VerifiedKernel/Session/Query/Provenance.lean`).

  `SalixAgent.OrganizationScopes` reads these queries through the kernel from
  both a handle and a state map.
  """
  use SystemsClock.Case, async: false

  alias SalixAgent.InternalSession.State

  ## Fixtures ---------------------------------------------------------------

  defp base(attrs \\ %{}) do
    struct(State, Map.merge(%{agent_id: "agent-1", session_id: "session-1"}, attrs))
  end

  defp human_origin(extra \\ %{}) do
    Map.merge(
      %{
        "provider" => "internal",
        "conversation_kind" => "user_chat",
        "source_actor_type" => "user",
        "agent_group_id" => "group-1",
        "conversation_id" => "conv-1",
        "participant_id" => "participant-1",
        "message_id" => "m-1",
        "source_message_id" => "s1"
      },
      extra
    )
  end

  defp user(id, source_id, extra) do
    Map.merge(
      %{id: id, role: "user", content: "hello #{id}", source_message_id: source_id},
      extra
    )
  end

  ## `SalixAgent.OrganizationScopes` ---------------------------------------

  test "OrganizationScopes.of/3 goes through the kernel" do
    messages = [
      user(1, "s1", %{
        trusted_origin:
          human_origin(%{
            "authority" => %{"integrity" => "command"},
            "meeting_preparation" => %{"scope" => "team"}
          })
      })
    ]

    state = base(%{messages: messages})

    assert SalixAgent.OrganizationScopes.of(state, ["s1"]) == [%{"scope" => "team"}]

    assert SalixAgent.OrganizationScopes.of(SalixAgent.InternalSession.open(state), ["s1"]) ==
             [%{"scope" => "team"}]
  end
end
