defmodule CommaWeb.TrustedPrincipalParityTest do
  use ExUnit.Case, async: true

  alias CommaWeb.TrustedPrincipal
  alias SalixAgent.Principal

  test "Principal and TrustedPrincipal agree on string and atom integrity keys" do
    cases = [
      %{
        "provider" => "internal",
        "participant_id" => "usr_1",
        "source_actor_type" => "user",
        "authority" => %{"integrity" => "data"}
      },
      %{
        "provider" => "internal",
        "participant_id" => "usr_1",
        "source_actor_type" => "user",
        "authority" => %{integrity: "data"}
      },
      %{
        provider: "internal",
        participant_id: "usr_1",
        source_actor_type: "user",
        authority: %{integrity: :data}
      },
      %{
        "provider" => "internal",
        "participant_id" => "usr_1",
        "source_actor_type" => "agent",
        "authority" => %{integrity: "command"}
      },
      %{
        "provider" => "internal",
        "participant_id" => "usr_1",
        "source_actor_type" => "user"
      }
    ]

    for origin <- cases do
      assert Principal.human_authored?(origin) == TrustedPrincipal.human_authored?(origin),
             "human_authored? mismatch for #{inspect(origin)}"

      assert Principal.from_origin(origin) == TrustedPrincipal.from_origin(origin),
             "from_origin mismatch for #{inspect(origin)}"
    end

    # Atom-keyed data integrity blocks must NOT fall through to source_actor_type: "user".
    atom_data = %{
      "provider" => "internal",
      "participant_id" => "usr_1",
      "source_actor_type" => "user",
      "authority" => %{integrity: "data"}
    }

    refute Principal.human_authored?(atom_data)
    assert Principal.from_origin(atom_data) == nil

    atom_command = %{
      "provider" => "internal",
      "participant_id" => "usr_1",
      "source_actor_type" => "agent",
      "authority" => %{integrity: "command"}
    }

    assert Principal.human_authored?(atom_command)
    assert Principal.from_origin(atom_command) == {:comma_user, "usr_1"}
  end
end
