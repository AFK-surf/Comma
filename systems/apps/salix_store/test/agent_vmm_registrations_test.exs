defmodule SalixStore.AgentVMMRegistrationsTest do
  use SystemsClock.Case, async: false
  use SystemsClock.Test, scope: ["Elixir.SalixStore"]
  alias SalixStore.{AgentVMM, AgentVMMConnectionConfig, AgentVMMRegistrations, Compute, Repo}
  alias AgentVMM.Registration

  setup do
    SalixStore.RepoTestSetup.exclusively(fn ->
      Repo.query!("""
      DO $$
      BEGIN
        DELETE FROM agent_vmm_registration_observations;
        DELETE FROM agent_vmm_sessions;
        DELETE FROM agent_vmm_registrations;
        DELETE FROM coding_sandbox_attachments;
        DELETE FROM compute_commands;
        DELETE FROM compute_grants;
        DELETE FROM compute_runtime_inputs;
        DELETE FROM compute_runtime_instances;
        DELETE FROM external_worker_bindings;
        DELETE FROM external_worker_operations;
        DELETE FROM service_routes;
        DELETE FROM service_exports;
        DELETE FROM service_imports;
        DELETE FROM compute_workloads;
        DELETE FROM compute_allocations;
        DELETE FROM compute_provider_bindings;
        DELETE FROM compute_environments;
        DELETE FROM compute_pools;
      END $$;
      """)
    end)

    {:ok, pool} = Compute.ensure_managed_default_pool("tenant", "agent_vmm")

    {:ok, _} =
      Compute.create_environment(%{
        id: "environment",
        tenant_id: "tenant",
        owner_type: "project",
        owner_id: "project",
        pool_id: pool.id
      })

    SystemsRuntime.Test.put_env(:salix_web, :public_base_url, "https://api.example.test")

    :ok
  end

  test "registration projections expose the bound device and current connection for both surfaces" do
    for surface <- ["comma", "bft"] do
      registration = %Registration{
        surface: surface,
        device_id: nil,
        connected: false,
        desired_enabled: false
      }

      assert %{device_id: nil, connected: false, status: "stopped"} =
               AgentVMMRegistrations.project(registration)

      assert %{device_id: "host-1", connected: true} =
               AgentVMMRegistrations.project(%{
                 registration
                 | device_id: "host-1",
                   connected: true
               })
    end
  end

  test "legacy :7443 registration claim and connection config issue return :legacy_gateway_retired without mutating state" do
    {:ok, d} = request()
    before = Repo.get!(Registration, d.registration.id)

    assert {:error, :legacy_gateway_retired} =
             AgentVMMRegistrations.claim(
               d.registration.id,
               d.ticket,
               identity(),
               String.duplicate("e", 43),
               authorize: fn -> :ok end
             )

    assert {:error, :legacy_gateway_retired} = AgentVMMConnectionConfig.issue(before)

    after_row = Repo.get!(Registration, d.registration.id)
    assert after_row.revision == before.revision
    assert is_nil(after_row.credential_hash)
    assert is_nil(after_row.host_identity_digest)
    assert Repo.aggregate(Compute.ProviderBinding, :count) == 0
  end

  test "BFT occupancy belongs to stable Project even after its Group changes" do
    {:ok, d} = AgentVMMRegistrations.request(attrs())

    assert {:error, :scope_host_bound} =
             AgentVMMRegistrations.request(%{
               attrs()
               | client_request_id: "second",
                 group_id: "another-group"
             })

    {:ok, _} = AgentVMMRegistrations.revoke(d.registration.id)

    assert {:ok, _} =
             AgentVMMRegistrations.request(%{
               attrs()
               | client_request_id: "second",
                 group_id: "another-group"
             })
  end

  test "current authorization is checked again inside retry mutation" do
    {:ok, d} = request()

    assert {:error, :authorization_changed} =
             AgentVMMRegistrations.retry(d.registration.id,
               authorize: fn -> {:error, :forbidden} end
             )
  end

  defp attrs do
    %{
      tenant_id: "tenant",
      group_id: "group",
      surface: "bft",
      owner_id: "project",
      client_request_id: "request",
      environment_id: "environment",
      delivery_target_type: "bft_runner",
      delivery_target_id: "runner"
    }
  end

  defp request(opts \\ []), do: AgentVMMRegistrations.request(attrs(), opts)

  defp identity do
    %{
      device_id: "host-1",
      root_public_key: <<2>> <> :binary.copy(<<1>>, 32),
      root_key_revision: 1
    }
  end
end
