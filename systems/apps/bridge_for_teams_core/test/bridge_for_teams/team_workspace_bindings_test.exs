defmodule BridgeForTeams.TeamWorkspaceBindingsTest do
  use BridgeForTeams.DataCase, async: false

  alias BillingCore.TeamWorkspacePools
  alias BridgeForTeams.{Accounts, Agents, Memberships, Orgs, Projects, Repo}
  alias BridgeForTeams.Comma.TeamWorkspaceAdapter
  alias BridgeForTeams.Salix.Reconciler
  alias BridgeForTeams.Schema.{AuditLog, OrgSsoIdentity, ReconcileOutbox}
  alias BridgeForTeams.{TeamWorkspaceBindings, TeamWorkspaceBridge}

  defmodule StubCommaAdapter do
    use Agent
    @behaviour BridgeForTeams.Ports.CommaTeamWorkspace

    def start_link(_opts) do
      Agent.start_link(
        fn ->
          %{
            offline: false,
            provision_error: nil,
            on_provision: nil,
            ws_by_key: %{},
            provisions: [],
            suspensions: [],
            next_ws: 1
          }
        end,
        name: __MODULE__
      )
    end

    def set_offline(flag), do: Agent.update(__MODULE__, &Map.put(&1, :offline, flag))

    def set_provision_error(err),
      do: Agent.update(__MODULE__, &Map.put(&1, :provision_error, err))

    def set_on_provision(fun),
      do: Agent.update(__MODULE__, &Map.put(&1, :on_provision, fun))

    def clear_suspensions, do: Agent.update(__MODULE__, &Map.put(&1, :suspensions, []))
    def provisions, do: Agent.get(__MODULE__, &Enum.reverse(&1.provisions))
    def suspensions, do: Agent.get(__MODULE__, &Enum.reverse(&1.suspensions))

    @impl true
    def provision_member_workspace(params) do
      on_provision =
        Agent.get_and_update(__MODULE__, fn state ->
          {state.on_provision, %{state | on_provision: nil}}
        end)

      if is_function(on_provision, 1), do: on_provision.(params)

      Agent.get_and_update(__MODULE__, fn state ->
        cond do
          not is_nil(state.provision_error) ->
            {{:error, state.provision_error}, state}

          state.offline ->
            {{:error, :comma_subsystem_unavailable}, state}

          true ->
            # Reuse the same workspace_id for the same (org_id, bft_user_id, comma_user_id)
            # matching production T2 workspace reuse semantics.
            ws_key = {params.org_id, params.bft_user_id, params.comma_user_id}

            {ws_id, next_ws, ws_by_key} =
              case Map.fetch(state.ws_by_key, ws_key) do
                {:ok, existing_id} ->
                  {existing_id, state.next_ws, state.ws_by_key}

                :error ->
                  new_id = "ws_team_#{state.next_ws}"
                  {new_id, state.next_ws + 1, Map.put(state.ws_by_key, ws_key, new_id)}
              end

            ba_id = TeamWorkspacePools.member_billing_account_id(ws_id)

            ws = %{
              "id" => ws_id,
              "kind" => "team",
              "org_id" => params.org_id,
              "owner_user_id" => params.comma_user_id,
              "billing_account_id" => ba_id
            }

            new_state = %{
              state
              | next_ws: next_ws,
                ws_by_key: ws_by_key,
                provisions: [params | state.provisions]
            }

            {{:ok, ws}, new_state}
        end
      end)
    end

    @impl true
    def suspend_member_workspace(params) do
      Agent.get_and_update(__MODULE__, fn state ->
        if state.offline do
          {{:error, :comma_subsystem_unavailable}, state}
        else
          {:ok, %{state | suspensions: [params | state.suspensions]}}
        end
      end)
    end
  end

  defmodule StubSalixClient do
    use Agent

    def start_link(_opts) do
      Agent.start_link(fn -> %{connects: %{}, audiences: %{}, deliveries: [], groups: %{}} end,
        name: __MODULE__
      )
    end

    def put_group(group_id, group),
      do: Agent.update(__MODULE__, &put_in(&1, [:groups, group_id], group))

    def get_group(group_id), do: {:ok, Agent.get(__MODULE__, &Map.get(&1.groups, group_id, %{}))}

    def put_connects(group_id, connects) do
      Agent.update(__MODULE__, &put_in(&1, [:connects, group_id], connects))
    end

    def put_audience(connect_id, scope_id, result) do
      Agent.update(__MODULE__, &put_in(&1, [:audiences, {connect_id, scope_id}], result))
    end

    def deliveries, do: Agent.get(__MODULE__, &Enum.reverse(&1.deliveries))

    def create_tenant(_attrs), do: {:ok, %{}}
    def get_tenant_config(_tenant_id, _name, default), do: {:ok, default}
    def update_tenant_config(_tenant_id, _name, value), do: {:ok, value}

    def list_group_im_connects(group_id, _provider) do
      {:ok, Agent.get(__MODULE__, &Map.get(&1.connects, group_id, []))}
    end

    def verify_conversation_audience(_tenant_id, _group_id, connect_id, scope_id) do
      Agent.get(__MODULE__, &Map.get(&1.audiences, {connect_id, scope_id}, {:ok, :unknown}))
    end

    # Real SalixAgent.deliver/3 returns `{:ok, :created | :duplicate}`.
    def deliver(agent_id, payload, opts) do
      Agent.update(__MODULE__, fn s ->
        %{s | deliveries: [%{agent_id: agent_id, payload: payload, opts: opts} | s.deliveries]}
      end)

      {:ok, :created}
    end
  end

  setup do
    start_supervised!({StubCommaAdapter, []})
    start_supervised!({StubSalixClient, []})

    old_adapter = SystemsRuntime.get_env(:bridge_for_teams_core, :comma_team_workspace_adapter)
    old_salix = SystemsRuntime.get_env(:bridge_for_teams_core, :salix_client)

    SystemsRuntime.put_env(
      :bridge_for_teams_core,
      :comma_team_workspace_adapter,
      StubCommaAdapter
    )

    SystemsRuntime.put_env(:bridge_for_teams_core, :salix_client, StubSalixClient)

    on_exit(fn ->
      if is_nil(old_adapter),
        do: SystemsRuntime.delete_env(:bridge_for_teams_core, :comma_team_workspace_adapter),
        else:
          SystemsRuntime.put_env(
            :bridge_for_teams_core,
            :comma_team_workspace_adapter,
            old_adapter
          )

      if is_nil(old_salix),
        do: SystemsRuntime.delete_env(:bridge_for_teams_core, :salix_client),
        else: SystemsRuntime.put_env(:bridge_for_teams_core, :salix_client, old_salix)
    end)

    {:ok, org} =
      Orgs.create_org(%{
        name: "Acme Team",
        slug: "acme-team-#{SystemsRuntime.Proc.unique_integer([:positive])}"
      })

    {:ok, owner} =
      Accounts.create_user(%{
        email: "owner-#{SystemsRuntime.Proc.unique_integer([:positive])}@acme.test",
        name: "Owner"
      })

    {:ok, member} =
      Accounts.create_user(%{
        email: "alice-#{SystemsRuntime.Proc.unique_integer([:positive])}@acme.test",
        name: "Alice"
      })

    {:ok, _} = Memberships.put_org_member(org.id, owner.id, "owner")
    {:ok, _} = Memberships.put_org_member(org.id, member.id, "member")

    %{org: org, owner: owner, member: member}
  end

  describe "consent-gated binding lifecycle" do
    test "pending_signup -> claim -> pending_acceptance -> accept provisions with exact comma_user_id and real BillingCore cap",
         %{org: org, owner: owner, member: member} do
      assert {:ok, binding, :bound} =
               TeamWorkspaceBindings.bind_member(org, member.id, "  Alice.Comma@Example.COM ",
                 actor_user_id: owner.id
               )

      assert binding.status == "pending_signup"
      assert binding.comma_email == "alice.comma@example.com"
      assert binding.comma_user_id == nil
      assert binding.binding_version == 1

      # Comma claims pending bindings after signup/verification
      assert {:ok, [claimed]} =
               TeamWorkspaceBridge.claim_pending_bindings("cu_alice_1", "ALICE.COMMA@example.com")

      assert claimed["binding_id"] == binding.id
      assert claimed["org_id"] == org.id
      assert claimed["org_name"] == org.name

      assert {:ok, [inv]} = TeamWorkspaceBridge.list_pending_invitations("cu_alice_1")
      assert inv["binding_id"] == binding.id
      assert inv["binding_version"] == 1

      # Stale version rejected
      assert {:error, :stale_binding_version} =
               TeamWorkspaceBridge.accept_member_binding(%{
                 comma_user_id: "cu_alice_1",
                 binding_id: binding.id,
                 binding_version: 99
               })

      # Accept locks exact comma_user_id and provisions workspace + BillingCore cap
      assert {:ok, %{binding: active_dto, workspace: ws}} =
               TeamWorkspaceBridge.accept_member_binding(%{
                 comma_user_id: "cu_alice_1",
                 binding_id: binding.id,
                 binding_version: 1
               })

      assert active_dto.status == "active"
      assert active_dto.team_workspace_id == ws["id"]
      assert [provision_call] = StubCommaAdapter.provisions()
      assert provision_call.comma_user_id == "cu_alice_1"
      assert provision_call.binding_id == binding.id
      assert provision_call.binding_version == 1

      # Idempotent retry at same version when already active returns existing workspace without re-provisioning
      assert {:ok, %{binding: idem_dto, workspace: idem_ws}} =
               TeamWorkspaceBridge.accept_member_binding(%{
                 comma_user_id: "cu_alice_1",
                 binding_id: binding.id,
                 binding_version: 1
               })

      assert idem_dto.status == "active"
      assert idem_ws["id"] == ws["id"]
      assert length(StubCommaAdapter.provisions()) == 1

      # Verify real BillingCore member cap exists with default $80 cap
      assert {:ok, summary} = TeamWorkspacePools.get_member_summary(ws["billing_account_id"])
      assert summary.cap_credits == 80_000_000
      assert summary.status == "active"
      assert summary.comma_user_id == "cu_alice_1"
      assert summary.bft_user_id == member.id
    end

    test "accept_member_binding stays provisioning on transient offline error, reverts on pre-creation refusal, and succeeds on same-version retry",
         %{org: org, owner: owner, member: member} do
      assert {:ok, binding, :bound} =
               TeamWorkspaceBindings.bind_member(org, member.id, "retry@example.com",
                 comma_user_id: "cu_retry_1",
                 actor_user_id: owner.id
               )

      # Transient/offline error keeps status "provisioning" and keeps invitation visible for retry
      StubCommaAdapter.set_offline(true)

      assert {:error, :comma_subsystem_unavailable} =
               TeamWorkspaceBridge.accept_member_binding(%{
                 comma_user_id: "cu_retry_1",
                 binding_id: binding.id,
                 binding_version: 1
               })

      assert {:ok, in_flight} = TeamWorkspaceBindings.get_binding(org.id, member.id)
      assert in_flight.status == "provisioning"
      assert in_flight.binding_version == 1
      assert {:ok, [_]} = TeamWorkspaceBridge.list_pending_invitations("cu_retry_1")

      # Explicit pre-creation refusal reverts to pending_acceptance
      StubCommaAdapter.set_offline(false)
      StubCommaAdapter.set_provision_error(:forbidden)

      assert {:error, :forbidden} =
               TeamWorkspaceBridge.accept_member_binding(%{
                 comma_user_id: "cu_retry_1",
                 binding_id: binding.id,
                 binding_version: 1
               })

      assert {:ok, reverted} = TeamWorkspaceBindings.get_binding(org.id, member.id)
      assert reverted.status == "pending_acceptance"
      assert reverted.binding_version == 1

      # Once Comma recovers, same-version retry succeeds
      StubCommaAdapter.set_provision_error(nil)

      assert {:ok, %{binding: active_dto, workspace: ws}} =
               TeamWorkspaceBridge.accept_member_binding(%{
                 comma_user_id: "cu_retry_1",
                 binding_id: binding.id,
                 binding_version: 1
               })

      assert active_dto.status == "active"
      assert active_dto.team_workspace_id == ws["id"]
    end

    test "concurrent re-entrant accept_member_binding converges to active with zero spurious suspend",
         %{org: org, owner: owner, member: member} do
      assert {:ok, binding, :bound} =
               TeamWorkspaceBindings.bind_member(org, member.id, "reenter@example.com",
                 comma_user_id: "cu_reenter_1",
                 actor_user_id: owner.id
               )

      # Re-enter accept_member_binding deterministically while outer provision is in flight
      StubCommaAdapter.set_on_provision(fn params ->
        assert {:ok, %{binding: inner_dto}} =
                 TeamWorkspaceBridge.accept_member_binding(%{
                   comma_user_id: params.comma_user_id,
                   binding_id: params.binding_id,
                   binding_version: params.binding_version
                 })

        assert inner_dto.status == "active"
      end)

      assert {:ok, %{binding: outer_dto, workspace: ws}} =
               TeamWorkspaceBridge.accept_member_binding(%{
                 comma_user_id: "cu_reenter_1",
                 binding_id: binding.id,
                 binding_version: 1
               })

      assert outer_dto.status == "active"
      assert outer_dto.binding_version == 1
      assert outer_dto.team_workspace_id == ws["id"]
      assert StubCommaAdapter.suspensions() == []

      assert {:ok, final_binding} = TeamWorkspaceBindings.get_binding(org.id, member.id)
      assert final_binding.status == "active"
      assert final_binding.binding_version == 1
    end

    test "late compensation after v1 -> suspend v2 -> invite v3 reuses v2 and never poisons v3",
         %{org: org, owner: owner, member: member} do
      assert {:ok, binding, :bound} =
               TeamWorkspaceBindings.bind_member(org, member.id, "v1@example.com",
                 comma_user_id: "cu_v1",
                 actor_user_id: owner.id
               )

      # While v1 provision is in flight, unbind (v2) then invite new account (v3)
      StubCommaAdapter.set_on_provision(fn _params ->
        assert {:ok, unbound, :converged} =
                 TeamWorkspaceBindings.unbind_member(org, member.id, actor_user_id: owner.id)

        assert unbound.binding_version == 2

        assert {:ok, reinvited, :bound} =
                 TeamWorkspaceBindings.bind_member(org, member.id, "v3@example.com",
                   comma_user_id: "cu_v3",
                   actor_user_id: owner.id
                 )

        assert reinvited.binding_version == 3
        StubCommaAdapter.clear_suspensions()
      end)

      assert {:error, :stale_binding_version} =
               TeamWorkspaceBridge.accept_member_binding(%{
                 comma_user_id: "cu_v1",
                 binding_id: binding.id,
                 binding_version: 1
               })

      # Compensation suspended ws_v1 at exact revocation version 2 (never v3!)
      assert [comp_call] = StubCommaAdapter.suspensions()
      assert comp_call.binding_version == 2
      assert comp_call.comma_user_id == "cu_v1"

      # New invitation at v3 can still be accepted cleanly with unpoisoned watermark
      assert {:ok, %{binding: active_v3, workspace: ws_v3}} =
               TeamWorkspaceBridge.accept_member_binding(%{
                 comma_user_id: "cu_v3",
                 binding_id: binding.id,
                 binding_version: 3
               })

      assert active_v3.status == "active"
      assert active_v3.binding_version == 3

      assert {:ok, summary_v3} =
               TeamWorkspacePools.get_member_summary(ws_v3["billing_account_id"])

      assert summary_v3.status == "active"
    end

    test "late v1 compensation after v1 -> suspend v2 -> bind+accept v3 -> suspend v4 reuses v2 for ws_A and never borrows v4 from ws_B",
         %{org: org, owner: owner, member: member} do
      assert {:ok, binding, :bound} =
               TeamWorkspaceBindings.bind_member(org, member.id, "v1-chain@example.com",
                 comma_user_id: "cu_chain_v1",
                 actor_user_id: owner.id
               )

      {:ok, ws_b_holder} = Agent.start_link(fn -> nil end)

      # While v1 provision for cu_chain_v1 is in flight:
      #   suspend v2 -> bind+accept v3 (cu_chain_v3, ws_B) -> suspend v4 (ws_B)
      StubCommaAdapter.set_on_provision(fn _params ->
        assert {:ok, unbound_v2, :converged} =
                 TeamWorkspaceBindings.unbind_member(org, member.id, actor_user_id: owner.id)

        assert unbound_v2.binding_version == 2

        assert {:ok, bound_v3, :bound} =
                 TeamWorkspaceBindings.bind_member(org, member.id, "v3-chain@example.com",
                   comma_user_id: "cu_chain_v3",
                   actor_user_id: owner.id
                 )

        assert bound_v3.binding_version == 3

        assert {:ok, %{workspace: ws_b}} =
                 TeamWorkspaceBridge.accept_member_binding(%{
                   comma_user_id: "cu_chain_v3",
                   binding_id: binding.id,
                   binding_version: 3
                 })

        Agent.update(ws_b_holder, fn _ -> ws_b end)

        assert {:ok, unbound_v4, :converged} =
                 TeamWorkspaceBindings.unbind_member(org, member.id, actor_user_id: owner.id)

        assert unbound_v4.binding_version == 4
        StubCommaAdapter.clear_suspensions()
      end)

      assert {:error, :stale_binding_version} =
               TeamWorkspaceBridge.accept_member_binding(%{
                 comma_user_id: "cu_chain_v1",
                 binding_id: binding.id,
                 binding_version: 1
               })

      # Late compensation MUST replay v2 for cu_chain_v1 (ws_A), NEVER v4!
      assert [comp_call] = StubCommaAdapter.suspensions()
      assert comp_call.binding_version == 2
      assert comp_call.comma_user_id == "cu_chain_v1"

      ws_b = Agent.get(ws_b_holder, & &1)
      Agent.stop(ws_b_holder)
      assert comp_call.workspace_id != ws_b["id"]

      # BillingCore watermark (already at v4) rejected stale v1 cap creation, so ws_A never became active,
      # while ws_B remains suspended at v4 and Comma received ws_A suspension at exact v2.
      ws_a_ba = TeamWorkspacePools.member_billing_account_id(comp_call.workspace_id)
      assert :not_team_member = TeamWorkspacePools.get_member_summary(ws_a_ba)

      assert {:ok, summary_b} =
               TeamWorkspacePools.get_member_summary(ws_b["billing_account_id"])

      assert summary_b.status == "suspended"
    end

    test "same-account workspace reuse (v1 -> suspend v2 -> bind+accept v3 same ws -> suspend v4) matches revoked_from_version == 1 and never borrows v4",
         %{org: org, owner: owner, member: member} do
      assert {:ok, binding, :bound} =
               TeamWorkspaceBindings.bind_member(org, member.id, "reuse@example.com",
                 comma_user_id: "cu_reuse_1",
                 actor_user_id: owner.id
               )

      {:ok, ws_v3_holder} = Agent.start_link(fn -> nil end)

      StubCommaAdapter.set_on_provision(fn _params ->
        assert {:ok, unbound_v2, :converged} =
                 TeamWorkspaceBindings.unbind_member(org, member.id, actor_user_id: owner.id)

        assert unbound_v2.binding_version == 2

        assert {:ok, bound_v3, :bound} =
                 TeamWorkspaceBindings.bind_member(org, member.id, "reuse@example.com",
                   comma_user_id: "cu_reuse_1",
                   actor_user_id: owner.id
                 )

        assert bound_v3.binding_version == 3

        assert {:ok, %{workspace: ws_v3}} =
                 TeamWorkspaceBridge.accept_member_binding(%{
                   comma_user_id: "cu_reuse_1",
                   binding_id: binding.id,
                   binding_version: 3
                 })

        Agent.update(ws_v3_holder, fn _ -> ws_v3["id"] end)

        assert {:ok, unbound_v4, :converged} =
                 TeamWorkspaceBindings.unbind_member(org, member.id, actor_user_id: owner.id)

        assert unbound_v4.binding_version == 4
        StubCommaAdapter.clear_suspensions()
      end)

      assert {:error, :stale_binding_version} =
               TeamWorkspaceBridge.accept_member_binding(%{
                 comma_user_id: "cu_reuse_1",
                 binding_id: binding.id,
                 binding_version: 1
               })

      ws_v3_id = Agent.get(ws_v3_holder, & &1)
      Agent.stop(ws_v3_holder)

      # Same workspace_id reused for same comma_user_id; revoked_from_version == 1 STILL matches ONLY v2 (never v4!)
      assert [comp_call] = StubCommaAdapter.suspensions()
      assert comp_call.workspace_id == ws_v3_id
      assert comp_call.binding_version == 2
      assert comp_call.comma_user_id == "cu_reuse_1"
    end

    test "decline_member_binding transitions pending_acceptance to unbound and bumps version",
         %{org: org, owner: owner, member: member} do
      assert {:ok, binding, :bound} =
               TeamWorkspaceBindings.bind_member(org, member.id, "decline@example.com",
                 comma_user_id: "cu_decline_1",
                 actor_user_id: owner.id
               )

      assert binding.status == "pending_acceptance"

      assert :ok =
               TeamWorkspaceBridge.decline_member_binding(%{
                 comma_user_id: "cu_decline_1",
                 binding_id: binding.id,
                 binding_version: 1
               })

      assert {:ok, updated} = TeamWorkspaceBindings.get_binding(org.id, member.id)
      assert updated.status == "unbound"
      assert updated.binding_version == 2
      assert updated.revoked_at != nil
      assert {:ok, []} = TeamWorkspaceBridge.list_pending_invitations("cu_decline_1")
    end
  end

  describe "crash-recoverable revocation and rebind" do
    test "unbind_member suspends BillingCore cap immediately and retries Comma via Reconciler when Comma is offline",
         %{org: org, owner: owner, member: member} do
      {:ok, binding, :bound} =
        TeamWorkspaceBindings.bind_member(org, member.id, "revoke@example.com",
          comma_user_id: "cu_revoke_1",
          actor_user_id: owner.id
        )

      {:ok, %{workspace: ws}} =
        TeamWorkspaceBridge.accept_member_binding(%{
          comma_user_id: "cu_revoke_1",
          binding_id: binding.id,
          binding_version: 1
        })

      # Simulate Comma subsystem offline during unbind
      StubCommaAdapter.set_offline(true)

      assert {:ok, unbound, :pending_sync} =
               TeamWorkspaceBindings.unbind_member(org, member.id, actor_user_id: owner.id)

      assert unbound.status == "unbound"
      assert unbound.binding_version == 2

      # BillingCore cap was already suspended online
      assert {:ok, summary} = TeamWorkspacePools.get_member_summary(ws["billing_account_id"])
      assert summary.status == "suspended"

      # Durable outbox row remains pending for crash/offline recovery
      assert [outbox] =
               Repo.all(
                 from(r in ReconcileOutbox,
                   where:
                     r.aggregate == "team_workspace_binding" and
                       r.aggregate_id == ^binding.id and r.op == "team_workspace_sync" and
                       r.status == "pending"
                 )
               )

      assert outbox.payload["binding_version"] == 2
      assert outbox.payload["target_workspace_id"] == ws["id"]

      # Comma comes back online -> Reconciler converges and marks done
      StubCommaAdapter.set_offline(false)
      assert {:ok, count} = Reconciler.drain_once()
      assert count >= 1

      assert [suspend_call] = StubCommaAdapter.suspensions()
      assert suspend_call.workspace_id == ws["id"]
      assert suspend_call.binding_version == 2

      assert Repo.get!(ReconcileOutbox, outbox.id).status == "done"
    end

    test "rebinding to another Comma account bumps version, suspends old workspace, and preserves monthly usage",
         %{org: org, owner: owner, member: member} do
      {:ok, binding, :bound} =
        TeamWorkspaceBindings.bind_member(org, member.id, "old@example.com",
          comma_user_id: "cu_old_1",
          actor_user_id: owner.id
        )

      {:ok, %{workspace: old_ws}} =
        TeamWorkspaceBridge.accept_member_binding(%{
          comma_user_id: "cu_old_1",
          binding_id: binding.id,
          binding_version: 1
        })

      # Seed an active pool window and current-month usage for this (org_id, bft_user_id)
      now = SystemsClock.utc_now()
      period_start = DateTime.add(now, -3600, :second)
      period_end = DateTime.add(now, 86_400 * 25, :second)
      pool_id = TeamWorkspacePools.pool_billing_account_id(org.id)

      Ecto.Adapters.SQL.query!(
        BillingCore.Repo,
        """
        INSERT INTO team_workspace_pool_windows (id, org_id, pool_billing_account_id, window_index, period_start, period_end, inserted_at)
        VALUES ($1, $2, $3, 0, $4, $5, $6)
        """,
        ["tpw_rebind_test", org.id, pool_id, period_start, period_end, now]
      )

      Ecto.Adapters.SQL.query!(
        BillingCore.Repo,
        """
        INSERT INTO team_workspace_member_usage_windows
          (org_id, bft_user_id, window_id, member_billing_account_id, period_start, period_end, used_credits, pool_debited_credits, updated_at)
        VALUES ($1, $2, $3, $4, $5, $6, 25000000, 25000000, $7)
        """,
        [
          org.id,
          member.id,
          "tpw_rebind_test",
          old_ws["billing_account_id"],
          period_start,
          period_end,
          now
        ]
      )

      # Rebind to a new Comma account
      assert {:ok, rebound, :rebound} =
               TeamWorkspaceBindings.bind_member(org, member.id, "new@example.com",
                 comma_user_id: "cu_new_2",
                 actor_user_id: owner.id
               )

      assert rebound.status == "pending_acceptance"
      assert rebound.binding_version == 3
      assert rebound.comma_email == "new@example.com"

      # Old workspace suspended at version 2
      assert [suspend_call] = StubCommaAdapter.suspensions()
      assert suspend_call.workspace_id == old_ws["id"]
      assert suspend_call.binding_version == 2

      assert {:ok, old_summary} =
               TeamWorkspacePools.get_member_summary(old_ws["billing_account_id"])

      assert old_summary.status == "suspended"

      # Accept new account at version 3
      assert {:ok, %{workspace: new_ws}} =
               TeamWorkspaceBridge.accept_member_binding(%{
                 comma_user_id: "cu_new_2",
                 binding_id: rebound.id,
                 binding_version: 3
               })

      assert new_ws["id"] != old_ws["id"]

      assert {:ok, new_summary} =
               TeamWorkspacePools.get_member_summary(new_ws["billing_account_id"])

      assert new_summary.status == "active"
      # Current-month usage preserved!
      assert new_summary.used_credits == 25_000_000
      assert new_summary.member_remaining_credits == 55_000_000
    end

    test "notify_member_account_deleted enforces exact identity/version, is idempotent on repeat, and rejects future versions",
         %{org: org, owner: owner, member: member} do
      {:ok, binding, :bound} =
        TeamWorkspaceBindings.bind_member(org, member.id, "del@example.com",
          comma_user_id: "cu_del_1",
          actor_user_id: owner.id
        )

      {:ok, %{workspace: ws}} =
        TeamWorkspaceBridge.accept_member_binding(%{
          comma_user_id: "cu_del_1",
          binding_id: binding.id,
          binding_version: 1
        })

      # Rejects wrong comma_user_id
      assert {:error, :forbidden} =
               TeamWorkspaceBridge.notify_member_account_deleted(%{
                 org_id: org.id,
                 bft_user_id: member.id,
                 comma_user_id: "cu_other_999",
                 workspace_id: ws["id"],
                 binding_id: binding.id,
                 binding_version: 1
               })

      # Rejects mismatched workspace_id
      assert {:error, :forbidden} =
               TeamWorkspaceBridge.notify_member_account_deleted(%{
                 org_id: org.id,
                 bft_user_id: member.id,
                 comma_user_id: "cu_del_1",
                 workspace_id: "ws_wrong_999",
                 binding_id: binding.id,
                 binding_version: 1
               })

      # Rejects future binding_version > current
      assert {:error, :stale_binding_version} =
               TeamWorkspaceBridge.notify_member_account_deleted(%{
                 org_id: org.id,
                 bft_user_id: member.id,
                 comma_user_id: "cu_del_1",
                 workspace_id: ws["id"],
                 binding_id: binding.id,
                 binding_version: 99
               })

      # Exact version succeeds and returns authoritative new version + status
      assert {:ok, %{binding_version: 2, status: "suspended"}} =
               TeamWorkspaceBridge.notify_member_account_deleted(%{
                 org_id: org.id,
                 bft_user_id: member.id,
                 comma_user_id: "cu_del_1",
                 workspace_id: ws["id"],
                 binding_id: binding.id,
                 binding_version: 1
               })

      assert {:ok, updated} = TeamWorkspaceBindings.get_binding(org.id, member.id)
      assert updated.status == "suspended"
      assert updated.binding_version == 2
      assert {:ok, summary} = TeamWorkspacePools.get_member_summary(ws["billing_account_id"])
      assert summary.status == "suspended"

      # Idempotent replay for the same deleted account returns authoritative version + status
      assert {:ok, %{binding_version: 2, status: "suspended"}} =
               TeamWorkspaceBridge.notify_member_account_deleted(%{
                 org_id: org.id,
                 bft_user_id: member.id,
                 comma_user_id: "cu_del_1",
                 workspace_id: ws["id"],
                 binding_id: binding.id,
                 binding_version: 1
               })

      # Rejects nil team_workspace_id when not in provisioning (e.g. pending_acceptance)
      {:ok, pending_b, :bound} =
        TeamWorkspaceBindings.bind_member(org, owner.id, "pending-del@example.com",
          comma_user_id: "cu_pending_del",
          actor_user_id: owner.id
        )

      assert {:error, :invalid_binding_state} =
               TeamWorkspaceBridge.notify_member_account_deleted(%{
                 org_id: org.id,
                 bft_user_id: owner.id,
                 comma_user_id: "cu_pending_del",
                 workspace_id: "ws_forged",
                 binding_id: pending_b.id,
                 binding_version: 1
               })

      # Provisioning binding (nil team_workspace_id) persists workspace_id on delete so retry is idempotent
      {:ok, prov_user} =
        Accounts.create_user(%{
          email: "prov-del-#{SystemsRuntime.Proc.unique_integer([:positive])}@acme.test",
          name: "ProvDel"
        })

      {:ok, _} = Memberships.put_org_member(org.id, prov_user.id, "member")

      {:ok, prov_b, :bound} =
        TeamWorkspaceBindings.bind_member(org, prov_user.id, "prov-del@example.com",
          comma_user_id: "cu_prov_del",
          actor_user_id: owner.id
        )

      StubCommaAdapter.set_offline(true)

      assert {:error, :comma_subsystem_unavailable} =
               TeamWorkspaceBridge.accept_member_binding(%{
                 comma_user_id: "cu_prov_del",
                 binding_id: prov_b.id,
                 binding_version: 1
               })

      StubCommaAdapter.set_offline(false)

      assert {:ok, %{binding_version: 2, status: "suspended"}} =
               TeamWorkspaceBridge.notify_member_account_deleted(%{
                 org_id: org.id,
                 bft_user_id: prov_user.id,
                 comma_user_id: "cu_prov_del",
                 workspace_id: "ws_prov_deleted_1",
                 binding_id: prov_b.id,
                 binding_version: 1
               })

      assert {:ok, persisted} = TeamWorkspaceBindings.get_binding(org.id, prov_user.id)
      assert persisted.team_workspace_id == "ws_prov_deleted_1"

      # Idempotent retry after response loss returns the exact same authoritative result
      assert {:ok, %{binding_version: 2, status: "suspended"}} =
               TeamWorkspaceBridge.notify_member_account_deleted(%{
                 org_id: org.id,
                 bft_user_id: prov_user.id,
                 comma_user_id: "cu_prov_del",
                 workspace_id: "ws_prov_deleted_1",
                 binding_id: prov_b.id,
                 binding_version: 1
               })
    end

    test "update_member_credit_cap FIFO outbox recovers crashed O1 before O2, rejects false :ok on audit failure, and leaves zero audit on permanent errors",
         %{org: org, owner: owner, member: member} do
      {:ok, binding, :bound} =
        TeamWorkspaceBindings.bind_member(org, member.id, "cap-saga@example.com",
          comma_user_id: "cu_cap_saga",
          actor_user_id: owner.id
        )

      {:ok, %{workspace: ws}} =
        TeamWorkspaceBridge.accept_member_binding(%{
          comma_user_id: "cu_cap_saga",
          binding_id: binding.id,
          binding_version: 1
        })

      # 1. Simulate crash after O1 ($500) was enqueued (and even already applied to BillingCore)
      # before BFT could record audit_logs and mark the outbox row done.
      {:ok, _} =
        TeamWorkspacePools.update_member_cap(org.id, member.id,
          cap_credits: 500_000_000,
          actor_user_id: owner.id
        )

      {:ok, o1_outbox} =
        BridgeForTeams.Outbox.enqueue(
          "team_workspace_credit_cap",
          binding.id,
          "update_member_credit_cap",
          %{
            "op_id" => "cap_o1_500",
            "org_id" => org.id,
            "user_id" => member.id,
            "binding_version" => 1,
            "cap_credits" => 500_000_000,
            "reset_to_default" => false,
            "actor_user_id" => owner.id,
            "actor_label" => nil,
            "audit" => true
          }
        )

      # 2. Enqueue O2 ($20) via update_member_credit_cap -> FIFO settles O1 first, then O2!
      assert {:ok, updated_cap} =
               TeamWorkspaceBindings.update_member_credit_cap(
                 org,
                 member.id,
                 %{"cap_usd" => "20.00"},
                 actor_user_id: owner.id,
                 request_id: "cap_o2_20"
               )

      assert updated_cap.cap_credits == 20_000_000
      assert Repo.get!(ReconcileOutbox, o1_outbox.id).status == "done"

      assert {:ok, summary} = TeamWorkspacePools.get_member_summary(ws["billing_account_id"])
      assert summary.cap_credits == 20_000_000

      # Both O1 ($500) and O2 ($20) have exact, deduplicated audit rows
      o1_audit =
        Repo.one!(
          from(a in AuditLog,
            where:
              a.org_id == ^org.id and a.action == "org_member.credit_cap_updated" and
                a.request_id == "cap_o1_500"
          )
        )

      o2_audit =
        Repo.one!(
          from(a in AuditLog,
            where:
              a.org_id == ^org.id and a.action == "org_member.credit_cap_updated" and
                a.request_id == "cap_o2_20"
          )
        )

      assert o1_audit.metadata["cap_credits"] == 500_000_000
      assert o2_audit.metadata["cap_credits"] == 20_000_000

      # 3. Audit write failure MUST return {:error, {:transient, _}} (never false {:ok, _}) and leave row pending;
      #    once audit store recovers, Reconciler.drain_once() settles it and writes exact 1 audit row.
      old_recorder =
        SystemsRuntime.get_env(:bridge_for_teams_core, :team_workspace_audit_recorder)

      on_exit(fn ->
        if is_nil(old_recorder),
          do: SystemsRuntime.delete_env(:bridge_for_teams_core, :team_workspace_audit_recorder),
          else:
            SystemsRuntime.put_env(
              :bridge_for_teams_core,
              :team_workspace_audit_recorder,
              old_recorder
            )
      end)

      SystemsRuntime.put_env(
        :bridge_for_teams_core,
        :team_workspace_audit_recorder,
        fn _attrs -> {:error, :audit_store_down} end
      )

      assert {:error, {:transient, :audit_store_down}} =
               TeamWorkspaceBindings.update_member_credit_cap(
                 org,
                 member.id,
                 %{"cap_usd" => "35.00"},
                 actor_user_id: owner.id,
                 request_id: "cap_audit_fail_35"
               )

      assert Repo.aggregate(
               from(a in AuditLog,
                 where:
                   a.org_id == ^org.id and a.action == "org_member.credit_cap_updated" and
                     a.request_id == "cap_audit_fail_35"
               ),
               :count
             ) == 0

      SystemsRuntime.delete_env(:bridge_for_teams_core, :team_workspace_audit_recorder)

      assert {:ok, count} = Reconciler.drain_once()
      assert count >= 1

      recovered_audit =
        Repo.one!(
          from(a in AuditLog,
            where:
              a.org_id == ^org.id and a.action == "org_member.credit_cap_updated" and
                a.request_id == "cap_audit_fail_35"
          )
        )

      assert recovered_audit.metadata["cap_credits"] == 35_000_000

      # 4. reset_to_default: true records real resolved default cap_credits (80_000_000), not nil
      assert {:ok, reset_cap} =
               TeamWorkspaceBindings.update_member_credit_cap(
                 org,
                 member.id,
                 %{"reset_to_default" => true},
                 actor_user_id: owner.id,
                 request_id: "cap_reset_default_1"
               )

      assert reset_cap.cap_credits == 80_000_000
      assert reset_cap.cap_is_custom == false

      reset_audit =
        Repo.one!(
          from(a in AuditLog,
            where:
              a.org_id == ^org.id and a.action == "org_member.credit_cap_updated" and
                a.request_id == "cap_reset_default_1"
          )
        )

      assert reset_audit.metadata["cap_credits"] == 80_000_000
      assert reset_audit.metadata["reset_to_default"] in [true, "true"]

      # 5. Invalid cap (negative or huge exponent) returns :invalid_cap with zero outbox & zero audit
      assert {:error, :invalid_cap} =
               TeamWorkspaceBindings.update_member_credit_cap(
                 org,
                 member.id,
                 %{"cap_usd" => "-10"},
                 actor_user_id: owner.id,
                 request_id: "cap_failed_invalid"
               )

      assert {:error, :invalid_cap} =
               TeamWorkspaceBindings.update_member_credit_cap(
                 org,
                 member.id,
                 %{"cap_usd" => "1e100"},
                 actor_user_id: owner.id,
                 request_id: "cap_failed_exp"
               )

      assert Repo.aggregate(
               from(a in AuditLog,
                 where:
                   a.org_id == ^org.id and a.action == "org_member.credit_cap_updated" and
                     a.request_id in ["cap_failed_invalid", "cap_failed_exp"]
               ),
               :count
             ) == 0

      # 6. Permanent Billing :not_found marks outbox row "failed" (not pending) with zero "ok" audit
      {:ok, perm_fail_row} =
        BridgeForTeams.Outbox.enqueue(
          "team_workspace_credit_cap",
          "00000000-0000-4000-8000-000000000001",
          "update_member_credit_cap",
          %{
            "op_id" => "cap_perm_not_found",
            "org_id" => org.id,
            "user_id" => "00000000-0000-4000-8000-000000000002",
            "binding_version" => 1,
            "cap_credits" => 50_000_000,
            "reset_to_default" => false,
            "actor_user_id" => owner.id,
            "actor_label" => nil,
            "audit" => true
          }
        )

      assert {:ok, 1} = Reconciler.drain_once()
      assert Repo.get!(ReconcileOutbox, perm_fail_row.id).status == "failed"

      assert Repo.aggregate(
               from(a in AuditLog,
                 where:
                   a.org_id == ^org.id and a.action == "org_member.credit_cap_updated" and
                     a.request_id == "cap_perm_not_found"
               ),
               :count
             ) == 0
    end

    test "Reconciler limit: 1 head-of-line fairness neither executes O2 out of order nor starves another member",
         %{org: org, owner: owner, member: member} do
      {:ok, binding_a, :bound} =
        TeamWorkspaceBindings.bind_member(org, member.id, "rr-a@example.com",
          comma_user_id: "cu_rr_a",
          actor_user_id: owner.id
        )

      {:ok, _} =
        TeamWorkspaceBridge.accept_member_binding(%{
          comma_user_id: "cu_rr_a",
          binding_id: binding_a.id,
          binding_version: 1
        })

      {:ok, binding_b, :bound} =
        TeamWorkspaceBindings.bind_member(org, owner.id, "rr-b@example.com",
          comma_user_id: "cu_rr_b",
          actor_user_id: owner.id
        )

      {:ok, _} =
        TeamWorkspaceBridge.accept_member_binding(%{
          comma_user_id: "cu_rr_b",
          binding_id: binding_b.id,
          binding_version: 1
        })

      assert {:ok, _} = Reconciler.drain_once()

      old_ms = SystemsClock.system_time(:millisecond) - 60_000

      # Member A has O1 (persistently failing audit) and O2 queued behind O1
      {:ok, a_o1} =
        BridgeForTeams.Outbox.enqueue(
          "team_workspace_credit_cap",
          binding_a.id,
          "update_member_credit_cap",
          %{
            "op_id" => "cap_a_o1_blocked",
            "org_id" => org.id,
            "user_id" => member.id,
            "binding_version" => 1,
            "cap_credits" => 55_000_000,
            "reset_to_default" => false,
            "actor_user_id" => owner.id,
            "actor_label" => nil,
            "audit" => true,
            "last_tried_at_ms" => old_ms
          }
        )

      {:ok, a_o2} =
        BridgeForTeams.Outbox.enqueue(
          "team_workspace_credit_cap",
          binding_a.id,
          "update_member_credit_cap",
          %{
            "op_id" => "cap_a_o2_queued",
            "seq" => 2,
            "org_id" => org.id,
            "user_id" => member.id,
            "binding_version" => 1,
            "cap_credits" => 65_000_000,
            "reset_to_default" => false,
            "actor_user_id" => owner.id,
            "actor_label" => nil,
            "audit" => true
          }
        )

      # Member B has a healthy pending cap update (older last_tried_at_ms so it drains before fresh a_o2)
      {:ok, b_o1} =
        BridgeForTeams.Outbox.enqueue(
          "team_workspace_credit_cap",
          binding_b.id,
          "update_member_credit_cap",
          %{
            "op_id" => "cap_b_o1_healthy",
            "seq" => 1,
            "org_id" => org.id,
            "user_id" => owner.id,
            "binding_version" => 1,
            "cap_credits" => 75_000_000,
            "reset_to_default" => false,
            "actor_user_id" => owner.id,
            "actor_label" => nil,
            "audit" => true,
            "last_tried_at_ms" => old_ms + 1
          }
        )

      old_recorder =
        SystemsRuntime.get_env(:bridge_for_teams_core, :team_workspace_audit_recorder)

      on_exit(fn ->
        if is_nil(old_recorder),
          do: SystemsRuntime.delete_env(:bridge_for_teams_core, :team_workspace_audit_recorder),
          else:
            SystemsRuntime.put_env(
              :bridge_for_teams_core,
              :team_workspace_audit_recorder,
              old_recorder
            )
      end)

      # Fail only Member A's O1 audit, allow Member B's audit
      SystemsRuntime.put_env(
        :bridge_for_teams_core,
        :team_workspace_audit_recorder,
        fn attrs ->
          if attrs.request_id == "cap_a_o1_blocked",
            do: {:error, :transient_audit_err},
            else: BridgeForTeams.Observability.record_audit(attrs)
        end
      )

      # Round 1 (limit: 1): picks Member A's head O1 (fails transiently and bumps last_tried_at_ms); O2 NOT touched
      assert {:ok, 0} = Reconciler.drain_once(limit: 1)
      assert Repo.get!(ReconcileOutbox, a_o1.id).status == "pending"
      assert Repo.get!(ReconcileOutbox, a_o2.id).status == "pending"
      assert Repo.get!(ReconcileOutbox, a_o2.id).attempts == 0

      # Round 2 (limit: 1): skips Member A's queued O2 (not head!) and drains Member B's O1!
      assert {:ok, 1} = Reconciler.drain_once(limit: 1)
      assert Repo.get!(ReconcileOutbox, b_o1.id).status == "done"
      assert Repo.get!(ReconcileOutbox, a_o2.id).status == "pending"
      assert Repo.get!(ReconcileOutbox, a_o2.id).attempts == 0
    end

    test "Reconciler round-robins retrying rows via last_tried_at_ms so 50 failing rows never starve row 51",
         %{org: org, owner: owner, member: member} do
      {:ok, binding, :bound} =
        TeamWorkspaceBindings.bind_member(org, member.id, "rr-reconciler@example.com",
          comma_user_id: "cu_rr_1",
          actor_user_id: owner.id
        )

      {:ok, _} =
        TeamWorkspaceBridge.accept_member_binding(%{
          comma_user_id: "cu_rr_1",
          binding_id: binding.id,
          binding_version: 1
        })

      {:ok, binding_2, :bound} =
        TeamWorkspaceBindings.bind_member(org, owner.id, "rr-reconciler-2@example.com",
          comma_user_id: "cu_rr_2",
          actor_user_id: owner.id
        )

      {:ok, _} =
        TeamWorkspaceBridge.accept_member_binding(%{
          comma_user_id: "cu_rr_2",
          binding_id: binding_2.id,
          binding_version: 1
        })

      # Drain setup outbox rows (e.g. create_tenant / ensure_tenant_config) before seeding 51 retry rows
      assert {:ok, _} = Reconciler.drain_once()

      # Insert 50 persistently failing retry rows (attempts: 1) + 1 healthy retry row (51st, attempts: 1)
      StubCommaAdapter.set_offline(true)

      for i <- 1..50 do
        {:ok, row} =
          BridgeForTeams.Outbox.enqueue(
            "team_workspace_binding",
            binding.id,
            "team_workspace_sync",
            %{
              "op" => "suspend",
              "binding_id" => binding.id,
              "binding_version" => 100 + i,
              "org_id" => org.id,
              "bft_user_id" => member.id,
              "target_workspace_id" => "ws_offline_#{i}",
              "target_comma_user_id" => "cu_rr_1"
            }
          )

        Repo.update!(ReconcileOutbox.changeset(row, %{attempts: 1}))
      end

      {:ok, row_51} =
        BridgeForTeams.Outbox.enqueue(
          "team_workspace_credit_cap",
          binding_2.id,
          "update_member_credit_cap",
          %{
            "op_id" => "cap_row_51_rr",
            "org_id" => org.id,
            "user_id" => owner.id,
            "binding_version" => 1,
            "cap_credits" => 42_000_000,
            "reset_to_default" => false,
            "actor_user_id" => owner.id,
            "actor_label" => nil,
            "audit" => true
          }
        )

      Repo.update!(ReconcileOutbox.changeset(row_51, %{attempts: 1}))

      # Round 1 tries the first 50 (all fail transiently and stamp last_tried_at_ms)
      assert {:ok, 0} = Reconciler.drain_once(limit: 50)
      assert Repo.get!(ReconcileOutbox, row_51.id).status == "pending"

      # Round 2 MUST pick row 51 (still has last_tried_at_ms == 0) and mark it done!
      assert {:ok, 1} = Reconciler.drain_once(limit: 50)
      assert Repo.get!(ReconcileOutbox, row_51.id).status == "done"
    end

    test "credit-cap billing_committed backfills audit across unbind/rebind while stale uncommitted v1 row never overwrites v2 cap",
         %{org: org, owner: owner, member: member} do
      {:ok, binding_v1, :bound} =
        TeamWorkspaceBindings.bind_member(org, member.id, "p1-1@example.com",
          comma_user_id: "cu_p1_1_v1",
          actor_user_id: owner.id
        )

      {:ok, _} =
        TeamWorkspaceBridge.accept_member_binding(%{
          comma_user_id: "cu_p1_1_v1",
          binding_id: binding_v1.id,
          binding_version: 1
        })

      old_recorder =
        SystemsRuntime.get_env(:bridge_for_teams_core, :team_workspace_audit_recorder)

      on_exit(fn ->
        if is_nil(old_recorder),
          do: SystemsRuntime.delete_env(:bridge_for_teams_core, :team_workspace_audit_recorder),
          else:
            SystemsRuntime.put_env(
              :bridge_for_teams_core,
              :team_workspace_audit_recorder,
              old_recorder
            )
      end)

      # Fail only the credit-cap audit write so BillingCore commits ($35) and outbox persists billing_committed: true
      SystemsRuntime.put_env(
        :bridge_for_teams_core,
        :team_workspace_audit_recorder,
        fn attrs ->
          if attrs.action == "org_member.credit_cap_updated",
            do: {:error, :audit_down},
            else: BridgeForTeams.Observability.record_audit(attrs)
        end
      )

      assert {:error, {:transient, :audit_down}} =
               TeamWorkspaceBindings.update_member_credit_cap(
                 org,
                 member.id,
                 %{"cap_usd" => "35.00"},
                 actor_user_id: owner.id,
                 request_id: "cap_p1_1_committed_35"
               )

      committed_row =
        Repo.one!(
          from(r in ReconcileOutbox,
            where:
              r.aggregate == "team_workspace_credit_cap" and r.aggregate_id == ^binding_v1.id and
                fragment("?->>'op_id' = 'cap_p1_1_committed_35'", r.payload)
          )
        )

      assert committed_row.status == "pending"
      assert committed_row.payload["billing_committed"] == true
      assert committed_row.payload["resolved_cap_credits"] == 35_000_000

      # Unbind and rebind to a new active generation (v3) while O1 is still pending audit backfill
      assert {:ok, _unbound, :converged} =
               TeamWorkspaceBindings.unbind_member(org, member.id, actor_user_id: owner.id)

      {:ok, binding_v3, :bound} =
        TeamWorkspaceBindings.bind_member(org, member.id, "p1-1-v3@example.com",
          comma_user_id: "cu_p1_1_v3",
          actor_user_id: owner.id
        )

      {:ok, %{workspace: ws_v3}} =
        TeamWorkspaceBridge.accept_member_binding(%{
          comma_user_id: "cu_p1_1_v3",
          binding_id: binding_v3.id,
          binding_version: binding_v3.binding_version
        })

      # Seed an uncommitted v1 row queued after O1 (simulating a stale cap update from v1)
      {:ok, stale_v1_row} =
        BridgeForTeams.Outbox.enqueue(
          "team_workspace_credit_cap",
          binding_v1.id,
          "update_member_credit_cap",
          %{
            "op_id" => "cap_p1_1_stale_v1_99",
            "seq" => 2,
            "org_id" => org.id,
            "user_id" => member.id,
            "binding_version" => 1,
            "cap_credits" => 99_000_000,
            "reset_to_default" => false,
            "actor_user_id" => owner.id,
            "actor_label" => nil,
            "audit" => true
          }
        )

      # Audit store recovers -> drain both rows
      SystemsRuntime.delete_env(:bridge_for_teams_core, :team_workspace_audit_recorder)
      assert {:ok, _} = Reconciler.drain_once()
      assert {:ok, _} = Reconciler.drain_once()

      # O1 (billing_committed: true) MUST backfill exact $35 audit and mark "done" (never "failed")
      assert Repo.get!(ReconcileOutbox, committed_row.id).status == "done"

      o1_audit =
        Repo.one!(
          from(a in AuditLog,
            where:
              a.org_id == ^org.id and a.action == "org_member.credit_cap_updated" and
                a.request_id == "cap_p1_1_committed_35"
          )
        )

      assert o1_audit.metadata["cap_credits"] == 35_000_000

      # Uncommitted v1 row MUST be marked "failed" (:stale_binding_version), zero audit, and v3 cap untouched (80_000_000)
      stale_after = Repo.get!(ReconcileOutbox, stale_v1_row.id)
      assert stale_after.status == "failed"
      assert stale_after.last_error == ":stale_binding_version"

      assert Repo.aggregate(
               from(a in AuditLog,
                 where:
                   a.org_id == ^org.id and a.action == "org_member.credit_cap_updated" and
                     a.request_id == "cap_p1_1_stale_v1_99"
               ),
               :count
             ) == 0

      assert {:ok, v3_summary} =
               TeamWorkspacePools.get_member_summary(ws_v3["billing_account_id"])

      assert v3_summary.cap_credits == 80_000_000
    end

    test "credit-cap FIFO orders strictly by monotonic seq even under cross-node created_at clock skew",
         %{org: org, owner: owner, member: member} do
      {:ok, binding, :bound} =
        TeamWorkspaceBindings.bind_member(org, member.id, "p1-2-seq@example.com",
          comma_user_id: "cu_p1_2_seq",
          actor_user_id: owner.id
        )

      {:ok, %{workspace: ws}} =
        TeamWorkspaceBridge.accept_member_binding(%{
          comma_user_id: "cu_p1_2_seq",
          binding_id: binding.id,
          binding_version: 1
        })

      assert {:ok, _} = Reconciler.drain_once()

      now = SystemsClock.utc_now()
      newer_ts = DateTime.add(now, 60, :second)
      older_ts = DateTime.add(now, -60, :second)

      # O1 has seq=1 but newer created_at; O2 has seq=2 but older created_at (clock skew)
      {:ok, o1} =
        BridgeForTeams.Outbox.enqueue(
          "team_workspace_credit_cap",
          binding.id,
          "update_member_credit_cap",
          %{
            "op_id" => "cap_p1_2_o1",
            "seq" => 1,
            "org_id" => org.id,
            "user_id" => member.id,
            "binding_version" => 1,
            "cap_credits" => 45_000_000,
            "reset_to_default" => false,
            "actor_user_id" => owner.id,
            "actor_label" => nil,
            "audit" => true
          }
        )

      {:ok, o2} =
        BridgeForTeams.Outbox.enqueue(
          "team_workspace_credit_cap",
          binding.id,
          "update_member_credit_cap",
          %{
            "op_id" => "cap_p1_2_o2",
            "seq" => 2,
            "org_id" => org.id,
            "user_id" => member.id,
            "binding_version" => 1,
            "cap_credits" => 25_000_000,
            "reset_to_default" => false,
            "actor_user_id" => owner.id,
            "actor_label" => nil,
            "audit" => true
          }
        )

      from(r in ReconcileOutbox, where: r.id == ^o1.id)
      |> Repo.update_all(set: [created_at: newer_ts])

      from(r in ReconcileOutbox, where: r.id == ^o2.id)
      |> Repo.update_all(set: [created_at: older_ts])

      # First limit: 1 drain MUST execute O1 (seq=1), leaving O2 pending
      assert {:ok, 1} = Reconciler.drain_once(limit: 1)
      assert Repo.get!(ReconcileOutbox, o1.id).status == "done"
      assert Repo.get!(ReconcileOutbox, o2.id).status == "pending"

      assert {:ok, mid_summary} = TeamWorkspacePools.get_member_summary(ws["billing_account_id"])
      assert mid_summary.cap_credits == 45_000_000

      # Second limit: 1 drain executes O2 (seq=2), leaving final BillingCore cap at $25
      assert {:ok, 1} = Reconciler.drain_once(limit: 1)
      assert Repo.get!(ReconcileOutbox, o2.id).status == "done"

      assert {:ok, final_summary} =
               TeamWorkspacePools.get_member_summary(ws["billing_account_id"])

      assert final_summary.cap_credits == 25_000_000
    end

    test "settle_credit_cap_aggregate returns already-done reset_to_default resolved cap even when a newer O2 fails at head",
         %{org: org, owner: owner, member: member} do
      {:ok, binding, :bound} =
        TeamWorkspaceBindings.bind_member(org, member.id, "p1-3-settled@example.com",
          comma_user_id: "cu_p1_3_settled",
          actor_user_id: owner.id
        )

      {:ok, _} =
        TeamWorkspaceBridge.accept_member_binding(%{
          comma_user_id: "cu_p1_3_settled",
          binding_id: binding.id,
          binding_version: 1
        })

      assert {:ok, %{cap_credits: 80_000_000, cap_is_custom: false}} =
               TeamWorkspaceBindings.update_member_credit_cap(
                 org,
                 member.id,
                 %{"reset_to_default" => true},
                 actor_user_id: owner.id,
                 request_id: "cap_p1_3_o1_reset"
               )

      old_recorder =
        SystemsRuntime.get_env(:bridge_for_teams_core, :team_workspace_audit_recorder)

      on_exit(fn ->
        if is_nil(old_recorder),
          do: SystemsRuntime.delete_env(:bridge_for_teams_core, :team_workspace_audit_recorder),
          else:
            SystemsRuntime.put_env(
              :bridge_for_teams_core,
              :team_workspace_audit_recorder,
              old_recorder
            )
      end)

      SystemsRuntime.put_env(
        :bridge_for_teams_core,
        :team_workspace_audit_recorder,
        fn _attrs -> {:error, :o2_audit_down} end
      )

      assert {:error, {:transient, :o2_audit_down}} =
               TeamWorkspaceBindings.update_member_credit_cap(
                 org,
                 member.id,
                 %{"cap_usd" => "30.00"},
                 actor_user_id: owner.id,
                 request_id: "cap_p1_3_o2_blocked"
               )

      # Even while O2 is transiently failing at head, settling O1 returns its persisted resolved cap (never 503 or nil)
      assert {:ok, %{cap_credits: 80_000_000, cap_is_custom: false}} =
               TeamWorkspaceBindings.settle_credit_cap_aggregate(
                 binding.id,
                 "cap_p1_3_o1_reset"
               )
    end

    test "audit exception during credit-cap settlement is caught, defers with billing_committed, preserves Reconciler fairness, and backfills audit on recovery",
         %{org: org, owner: owner, member: member} do
      {:ok, binding_a, :bound} =
        TeamWorkspaceBindings.bind_member(org, member.id, "p1-4-a@example.com",
          comma_user_id: "cu_p1_4_a",
          actor_user_id: owner.id
        )

      {:ok, _} =
        TeamWorkspaceBridge.accept_member_binding(%{
          comma_user_id: "cu_p1_4_a",
          binding_id: binding_a.id,
          binding_version: 1
        })

      {:ok, binding_b, :bound} =
        TeamWorkspaceBindings.bind_member(org, owner.id, "p1-4-b@example.com",
          comma_user_id: "cu_p1_4_b",
          actor_user_id: owner.id
        )

      {:ok, _} =
        TeamWorkspaceBridge.accept_member_binding(%{
          comma_user_id: "cu_p1_4_b",
          binding_id: binding_b.id,
          binding_version: 1
        })

      assert {:ok, _} = Reconciler.drain_once()

      old_recorder =
        SystemsRuntime.get_env(:bridge_for_teams_core, :team_workspace_audit_recorder)

      on_exit(fn ->
        if is_nil(old_recorder),
          do: SystemsRuntime.delete_env(:bridge_for_teams_core, :team_workspace_audit_recorder),
          else:
            SystemsRuntime.put_env(
              :bridge_for_teams_core,
              :team_workspace_audit_recorder,
              old_recorder
            )
      end)

      SystemsRuntime.put_env(
        :bridge_for_teams_core,
        :team_workspace_audit_recorder,
        fn attrs ->
          if attrs.request_id == "cap_p1_4_crash_35",
            do: raise(RuntimeError, "audit db crash"),
            else: BridgeForTeams.Observability.record_audit(attrs)
        end
      )

      assert {:error, {:transient, {:credit_cap_tx_exception, RuntimeError}}} =
               TeamWorkspaceBindings.update_member_credit_cap(
                 org,
                 member.id,
                 %{"cap_usd" => "35.00"},
                 actor_user_id: owner.id,
                 request_id: "cap_p1_4_crash_35"
               )

      a_row =
        Repo.one!(
          from(r in ReconcileOutbox,
            where:
              r.aggregate == "team_workspace_credit_cap" and r.aggregate_id == ^binding_a.id and
                fragment("?->>'op_id' = 'cap_p1_4_crash_35'", r.payload)
          )
        )

      assert a_row.status == "pending"
      assert a_row.attempts >= 1
      assert a_row.payload["billing_committed"] == true
      assert is_integer(a_row.payload["last_tried_at_ms"])

      # Seed healthy member B row with older created_at (or fresh) -> Reconciler limit: 1 advances B without crashing!
      {:ok, b_row} =
        BridgeForTeams.Outbox.enqueue(
          "team_workspace_credit_cap",
          binding_b.id,
          "update_member_credit_cap",
          %{
            "op_id" => "cap_p1_4_b_ok",
            "seq" => 1,
            "org_id" => org.id,
            "user_id" => owner.id,
            "binding_version" => 1,
            "cap_credits" => 50_000_000,
            "reset_to_default" => false,
            "actor_user_id" => owner.id,
            "actor_label" => nil,
            "audit" => true
          }
        )

      # Round 1 (limit: 1) picks A first (last_tried_at_ms < B.created_at), catches the exception
      # without crashing Reconciler, and bumps A's last_tried_at_ms past B.created_at.
      assert {:ok, 0} = Reconciler.drain_once(limit: 1)
      assert Repo.get!(ReconcileOutbox, a_row.id).status == "pending"
      assert Repo.get!(ReconcileOutbox, a_row.id).attempts >= 2

      # Round 2 (limit: 1) skips A and advances healthy member B!
      assert {:ok, 1} = Reconciler.drain_once(limit: 1)
      assert Repo.get!(ReconcileOutbox, b_row.id).status == "done"

      # Restore recorder -> Reconciler backfills A's $35 audit and marks A done
      SystemsRuntime.delete_env(:bridge_for_teams_core, :team_workspace_audit_recorder)
      assert {:ok, 1} = Reconciler.drain_once()
      assert Repo.get!(ReconcileOutbox, a_row.id).status == "done"

      recovered =
        Repo.one!(
          from(a in AuditLog,
            where:
              a.org_id == ^org.id and a.action == "org_member.credit_cap_updated" and
                a.request_id == "cap_p1_4_crash_35"
          )
        )

      assert recovered.metadata["cap_credits"] == 35_000_000
    end

    test "credit-cap crash after Billing commit before BFT billing_committed flag recovers via commit_at_us across unbind",
         %{org: org, owner: owner, member: member} do
      {:ok, binding, :bound} =
        TeamWorkspaceBindings.bind_member(org, member.id, "r10-p1-1@example.com",
          comma_user_id: "cu_r10_p1_1",
          actor_user_id: owner.id
        )

      {:ok, _} =
        TeamWorkspaceBridge.accept_member_binding(%{
          comma_user_id: "cu_r10_p1_1",
          binding_id: binding.id,
          binding_version: 1
        })

      assert {:ok, _} = Reconciler.drain_once()

      commit_at_us = DateTime.to_unix(SystemsClock.utc_now(), :microsecond) + 100
      commit_at_dt = DateTime.from_unix!(commit_at_us, :microsecond)

      # 1. Enqueue O1 with commit_at_us (no billing_committed flag yet)
      {:ok, o1} =
        BridgeForTeams.Outbox.enqueue(
          "team_workspace_credit_cap",
          binding.id,
          "update_member_credit_cap",
          %{
            "op_id" => "cap_r10_crash_35",
            "seq" => 1,
            "commit_at_us" => commit_at_us,
            "org_id" => org.id,
            "user_id" => member.id,
            "binding_version" => 1,
            "cap_credits" => 35_000_000,
            "reset_to_default" => false,
            "actor_user_id" => owner.id,
            "actor_label" => nil,
            "audit" => true
          }
        )

      # 2. Simulate original process committing $35 to BillingCore (updated_at = commit_at_dt)
      #    and crashing immediately before BFT could mark billing_committed or write audit!
      assert {:ok, _} =
               TeamWorkspacePools.update_member_cap(org.id, member.id,
                 cap_credits: 35_000_000,
                 actor_user_id: owner.id,
                 at: commit_at_dt
               )

      # 3. Member is unbound (bumping binding_version to 2 and calling settle_pending_credit_caps)
      assert {:ok, _unbound, :converged} =
               TeamWorkspaceBindings.unbind_member(org, member.id, actor_user_id: owner.id)

      assert {:ok, _} = Reconciler.drain_once()

      # 4. System MUST have detected commit_at_us in BillingCore, marked O1 "done" (never "failed"),
      #    and written exact $35 audit log!
      o1_after = Repo.get!(ReconcileOutbox, o1.id)
      assert o1_after.status == "done"
      assert o1_after.payload["billing_committed"] == true
      assert o1_after.payload["resolved_cap_credits"] == 35_000_000

      audit =
        Repo.one!(
          from(a in AuditLog,
            where:
              a.org_id == ^org.id and a.action == "org_member.credit_cap_updated" and
                a.request_id == "cap_r10_crash_35"
          )
        )

      assert audit.metadata["cap_credits"] == 35_000_000
    end

    test "audit-blocked billing_committed O1 never blocks unbind_member or stale O2 rejection, and backfills O1 audit on recovery",
         %{org: org, owner: owner, member: member} do
      {:ok, binding, :bound} =
        TeamWorkspaceBindings.bind_member(org, member.id, "r10-p1-2@example.com",
          comma_user_id: "cu_r10_p1_2",
          actor_user_id: owner.id
        )

      {:ok, %{workspace: ws}} =
        TeamWorkspaceBridge.accept_member_binding(%{
          comma_user_id: "cu_r10_p1_2",
          binding_id: binding.id,
          binding_version: 1
        })

      assert {:ok, _} = Reconciler.drain_once()

      old_recorder =
        SystemsRuntime.get_env(:bridge_for_teams_core, :team_workspace_audit_recorder)

      on_exit(fn ->
        if is_nil(old_recorder),
          do: SystemsRuntime.delete_env(:bridge_for_teams_core, :team_workspace_audit_recorder),
          else:
            SystemsRuntime.put_env(
              :bridge_for_teams_core,
              :team_workspace_audit_recorder,
              old_recorder
            )
      end)

      # Audit store fails for credit_cap_updated only
      SystemsRuntime.put_env(
        :bridge_for_teams_core,
        :team_workspace_audit_recorder,
        fn attrs ->
          if attrs.action == "org_member.credit_cap_updated",
            do: {:error, :audit_down},
            else: BridgeForTeams.Observability.record_audit(attrs)
        end
      )

      # 1. O1 ($35) commits BillingCore, fails audit -> billing_committed: true
      assert {:error, {:transient, :audit_down}} =
               TeamWorkspaceBindings.update_member_credit_cap(
                 org,
                 member.id,
                 %{"cap_usd" => "35.00"},
                 actor_user_id: owner.id,
                 request_id: "cap_r10_p1_2_o1"
               )

      o1_row =
        Repo.one!(
          from(r in ReconcileOutbox,
            where:
              r.aggregate == "team_workspace_credit_cap" and r.aggregate_id == ^binding.id and
                fragment("?->>'op_id' = 'cap_r10_p1_2_o1'", r.payload)
          )
        )

      assert o1_row.payload["billing_committed"] == true

      # 2. Enqueue uncommitted O2 ($50) behind O1
      {:ok, o2_row} =
        BridgeForTeams.Outbox.enqueue(
          "team_workspace_credit_cap",
          binding.id,
          "update_member_credit_cap",
          %{
            "op_id" => "cap_r10_p1_2_o2",
            "seq" => 2,
            "org_id" => org.id,
            "user_id" => member.id,
            "binding_version" => 1,
            "cap_credits" => 50_000_000,
            "reset_to_default" => false,
            "actor_user_id" => owner.id,
            "actor_label" => nil,
            "audit" => true
          }
        )

      # 3. unbind_member MUST immediately converge (Billing + Comma both suspended), marking stale O2 failed
      assert {:ok, unbound, :converged} =
               TeamWorkspaceBindings.unbind_member(org, member.id, actor_user_id: owner.id)

      assert unbound.status == "unbound"
      assert {:ok, summary} = TeamWorkspacePools.get_member_summary(ws["billing_account_id"])
      assert summary.status == "suspended"

      o2_after = Repo.get!(ReconcileOutbox, o2_row.id)
      assert o2_after.status == "failed"
      assert o2_after.last_error == ":stale_binding_version"

      # 4. Restore audit store -> Reconciler backfills O1's $35 audit and marks O1 "done"
      SystemsRuntime.delete_env(:bridge_for_teams_core, :team_workspace_audit_recorder)
      assert {:ok, 1} = Reconciler.drain_once()
      assert Repo.get!(ReconcileOutbox, o1_row.id).status == "done"

      o1_audit =
        Repo.one!(
          from(a in AuditLog,
            where:
              a.org_id == ^org.id and a.action == "org_member.credit_cap_updated" and
                a.request_id == "cap_r10_p1_2_o1"
          )
        )

      assert o1_audit.metadata["cap_credits"] == 35_000_000
    end

    test "update_member_credit_cap deduplicates by op_id so retrying request_id A after B never overwrites B",
         %{org: org, owner: owner, member: member} do
      {:ok, binding, :bound} =
        TeamWorkspaceBindings.bind_member(org, member.id, "r10-p1-3@example.com",
          comma_user_id: "cu_r10_p1_3",
          actor_user_id: owner.id
        )

      {:ok, %{workspace: ws}} =
        TeamWorkspaceBridge.accept_member_binding(%{
          comma_user_id: "cu_r10_p1_3",
          binding_id: binding.id,
          binding_version: 1
        })

      assert {:ok, %{cap_credits: 35_000_000, cap_is_custom: true}} =
               TeamWorkspaceBindings.update_member_credit_cap(
                 org,
                 member.id,
                 %{"cap_usd" => "35.00"},
                 actor_user_id: owner.id,
                 request_id: "req_r10_a"
               )

      assert {:ok, %{cap_credits: 50_000_000, cap_is_custom: true}} =
               TeamWorkspaceBindings.update_member_credit_cap(
                 org,
                 member.id,
                 %{"cap_usd" => "50.00"},
                 actor_user_id: owner.id,
                 request_id: "req_r10_b"
               )

      # Retrying request_id A MUST reuse original outbox row, return A's result ($35), and NEVER overwrite B ($50)!
      assert {:ok, %{cap_credits: 35_000_000, cap_is_custom: true}} =
               TeamWorkspaceBindings.update_member_credit_cap(
                 org,
                 member.id,
                 %{"cap_usd" => "35.00"},
                 actor_user_id: owner.id,
                 request_id: "req_r10_a"
               )

      assert {:ok, _} = Reconciler.drain_once()

      assert Repo.aggregate(
               from(r in ReconcileOutbox,
                 where:
                   r.aggregate == "team_workspace_credit_cap" and r.aggregate_id == ^binding.id and
                     fragment("?->>'op_id' = 'req_r10_a'", r.payload)
               ),
               :count
             ) == 1

      assert {:ok, summary} = TeamWorkspacePools.get_member_summary(ws["billing_account_id"])
      assert summary.cap_credits == 50_000_000
    end

    test "notify_member_account_deleted replay on already-suspended V2 settles uncommitted O1 via commit_at_us before returning V2",
         %{org: org, owner: owner, member: member} do
      {:ok, binding, :bound} =
        TeamWorkspaceBindings.bind_member(org, member.id, "r11-p1-1a@example.com",
          comma_user_id: "cu_r11_p1_1a",
          actor_user_id: owner.id
        )

      {:ok, %{workspace: ws}} =
        TeamWorkspaceBridge.accept_member_binding(%{
          comma_user_id: "cu_r11_p1_1a",
          binding_id: binding.id,
          binding_version: 1
        })

      assert {:ok, _} = Reconciler.drain_once()

      commit_at_us = DateTime.to_unix(SystemsClock.utc_now(), :microsecond) + 100
      commit_at_dt = DateTime.from_unix!(commit_at_us, :microsecond)

      # 1. Enqueue O1 with commit_at_us and commit $35 to BillingCore (simulating crash before BFT update)
      {:ok, o1} =
        BridgeForTeams.Outbox.enqueue(
          "team_workspace_credit_cap",
          binding.id,
          "update_member_credit_cap",
          %{
            "op_id" => "cap_r11_del_replay_35",
            "seq" => 1,
            "commit_at_us" => commit_at_us,
            "org_id" => org.id,
            "user_id" => member.id,
            "binding_version" => 1,
            "cap_credits" => 35_000_000,
            "reset_to_default" => false,
            "actor_user_id" => owner.id,
            "actor_label" => nil,
            "audit" => true
          }
        )

      assert {:ok, _} =
               TeamWorkspacePools.update_member_cap(org.id, member.id,
                 cap_credits: 35_000_000,
                 actor_user_id: owner.id,
                 at: commit_at_dt
               )

      # 2. Simulate BFT binding already bumped to suspended V2 (prior notify crashed after DB commit, before settling)
      from(b in BridgeForTeams.Schema.OrgMemberCommaBinding, where: b.id == ^binding.id)
      |> Repo.update_all(set: [status: "suspended", binding_version: 2])

      # 3. Replay notify_member_account_deleted on already-suspended V2 -> MUST settle O1 via commit_at_us BEFORE returning V2!
      assert {:ok, %{binding_version: 2, status: "suspended"}} =
               TeamWorkspaceBridge.notify_member_account_deleted(%{
                 org_id: org.id,
                 bft_user_id: member.id,
                 comma_user_id: "cu_r11_p1_1a",
                 workspace_id: ws["id"],
                 binding_id: binding.id,
                 binding_version: 1
               })

      assert Repo.get!(ReconcileOutbox, o1.id).status == "done"

      audit =
        Repo.one!(
          from(a in AuditLog,
            where:
              a.org_id == ^org.id and a.action == "org_member.credit_cap_updated" and
                a.request_id == "cap_r11_del_replay_35"
          )
        )

      assert audit.metadata["cap_credits"] == 35_000_000
    end

    test "enqueue_credit_cap_update assigns commit_at_us strictly greater than Billing activation updated_at even under frozen clock",
         %{org: org, owner: owner, member: member} do
      {:ok, binding, :bound} =
        TeamWorkspaceBindings.bind_member(org, member.id, "r11-p1-1b@example.com",
          comma_user_id: "cu_r11_p1_1b",
          actor_user_id: owner.id
        )

      {:ok, %{workspace: ws}} =
        TeamWorkspaceBridge.accept_member_binding(%{
          comma_user_id: "cu_r11_p1_1b",
          binding_id: binding.id,
          binding_version: 1
        })

      # Push BillingCore activation updated_at into the future so SystemsClock.utc_now() <= updated_at
      # (reproduces frozen/same-microsecond clock T between activation and first cap update!)
      frozen_t_us = DateTime.to_unix(SystemsClock.utc_now(), :microsecond) + 60_000_000
      frozen_t_dt = DateTime.from_unix!(frozen_t_us, :microsecond)

      Ecto.Adapters.SQL.query!(
        BillingCore.Repo,
        """
        UPDATE team_workspace_member_caps
        SET updated_at = $1
        WHERE org_id = $2 AND bft_user_id = $3 AND binding_id = $4 AND binding_version = 1
        """,
        [frozen_t_dt, org.id, member.id, binding.id]
      )

      assert {:ok, %{cap_credits: 35_000_000, cap_is_custom: true}} =
               TeamWorkspaceBindings.update_member_credit_cap(
                 org,
                 member.id,
                 %{"cap_usd" => "35.00"},
                 actor_user_id: owner.id,
                 request_id: "cap_r11_frozen_35"
               )

      outbox_row =
        Repo.one!(
          from(r in ReconcileOutbox,
            where:
              r.aggregate == "team_workspace_credit_cap" and r.aggregate_id == ^binding.id and
                fragment("?->>'op_id' = 'cap_r11_frozen_35'", r.payload)
          )
        )

      assert outbox_row.status == "done"
      assert outbox_row.payload["commit_at_us"] > frozen_t_us

      assert {:ok, summary} = TeamWorkspacePools.get_member_summary(ws["billing_account_id"])
      assert summary.cap_credits == 35_000_000

      audit =
        Repo.one!(
          from(a in AuditLog,
            where:
              a.org_id == ^org.id and a.action == "org_member.credit_cap_updated" and
                a.request_id == "cap_r11_frozen_35"
          )
        )

      assert audit.metadata["cap_credits"] == 35_000_000
    end

    test "rebind to V3 and accept_member_binding before V2 suspend settles crashed V1 O1 via commit_at_us before provisioning V3",
         %{org: org, owner: owner, member: member} do
      {:ok, binding_v1, :bound} =
        TeamWorkspaceBindings.bind_member(org, member.id, "r12-v1@example.com",
          comma_user_id: "cu_r12_v1",
          actor_user_id: owner.id
        )

      {:ok, _} =
        TeamWorkspaceBridge.accept_member_binding(%{
          comma_user_id: "cu_r12_v1",
          binding_id: binding_v1.id,
          binding_version: 1
        })

      assert {:ok, _} = Reconciler.drain_once()

      commit_at_us = DateTime.to_unix(SystemsClock.utc_now(), :microsecond) + 100
      commit_at_dt = DateTime.from_unix!(commit_at_us, :microsecond)

      # 1. Enqueue V1 O1 ($35) with commit_at_us and commit directly to BillingCore (crash before BFT update)
      {:ok, o1} =
        BridgeForTeams.Outbox.enqueue(
          "team_workspace_credit_cap",
          binding_v1.id,
          "update_member_credit_cap",
          %{
            "op_id" => "cap_r12_v1_crash_35",
            "seq" => 1,
            "commit_at_us" => commit_at_us,
            "org_id" => org.id,
            "user_id" => member.id,
            "binding_version" => 1,
            "cap_credits" => 35_000_000,
            "reset_to_default" => false,
            "actor_user_id" => owner.id,
            "actor_label" => nil,
            "audit" => true
          }
        )

      assert {:ok, _} =
               TeamWorkspacePools.update_member_cap(org.id, member.id,
                 cap_credits: 35_000_000,
                 actor_user_id: owner.id,
                 at: commit_at_dt
               )

      # 2. Rebind member to a different Comma account (V3 pending_acceptance) while V2 suspend has NOT executed
      from(b in BridgeForTeams.Schema.OrgMemberCommaBinding, where: b.id == ^binding_v1.id)
      |> Repo.update_all(
        set: [
          comma_email: "r12-v3@example.com",
          comma_user_id: "cu_r12_v3",
          team_workspace_id: nil,
          team_billing_account_id: nil,
          binding_version: 3,
          status: "pending_acceptance"
        ]
      )

      # 3. Install on_provision hook to prove O1 is already settled BEFORE provision_member_workspace
      #    RPC runs, and also simulate production Comma overwriting V1's updated_at inside the RPC
      #    so any post-RPC settlement order would fail deterministically.
      test_pid = self()

      on_exit(fn ->
        if Process.whereis(StubCommaAdapter), do: StubCommaAdapter.set_on_provision(nil)
      end)

      StubCommaAdapter.set_on_provision(fn _params ->
        o1_before_rpc = Repo.get!(ReconcileOutbox, o1.id)
        send(test_pid, {:provision_hook_ran, o1_before_rpc.status})
        assert o1_before_rpc.status == "done"

        pre_rpc_audit =
          Repo.one!(
            from(a in AuditLog,
              where:
                a.org_id == ^org.id and a.action == "org_member.credit_cap_updated" and
                  a.request_id == "cap_r12_v1_crash_35"
            )
          )

        assert pre_rpc_audit.metadata["cap_credits"] == 35_000_000

        Ecto.Adapters.SQL.query!(
          BillingCore.Repo,
          """
          UPDATE team_workspace_member_caps
          SET status = 'suspended', updated_at = $1
          WHERE org_id = $2 AND bft_user_id = $3 AND binding_id = $4 AND binding_version = 1
          """,
          [DateTime.add(commit_at_dt, 5, :second), org.id, member.id, binding_v1.id]
        )
      end)

      # New Comma account directly accepts V3 BEFORE any V2 suspend reconciler runs
      assert {:ok, %{binding: v3_dto, workspace: ws_v3}} =
               TeamWorkspaceBridge.accept_member_binding(%{
                 comma_user_id: "cu_r12_v3",
                 binding_id: binding_v1.id,
                 binding_version: 3
               })

      assert_received {:provision_hook_ran, "done"}
      assert v3_dto.status == "active"
      assert v3_dto.binding_version == 3

      # 4. O1 MUST have been settled via commit_at_us BEFORE V3 provision overwrote V1's updated_at
      assert Repo.get!(ReconcileOutbox, o1.id).status == "done"

      o1_audit =
        Repo.one!(
          from(a in AuditLog,
            where:
              a.org_id == ^org.id and a.action == "org_member.credit_cap_updated" and
                a.request_id == "cap_r12_v1_crash_35"
          )
        )

      assert o1_audit.metadata["cap_credits"] == 35_000_000

      # 5. V3 keeps its own default active cap (80_000_000)
      assert {:ok, v3_summary} =
               TeamWorkspacePools.get_member_summary(ws_v3["billing_account_id"])

      assert v3_summary.status == "active"
      assert v3_summary.cap_credits == 80_000_000
      assert v3_summary.cap_is_custom == false
    end
  end

  describe "TeamWorkspaceAdapter offline safety" do
    test "returns {:error, :comma_subsystem_unavailable} without raising when no Comma node is available" do
      old_override = SystemsRuntime.get_env(:bridge_for_teams_core, :comma_nodes_override)
      SystemsRuntime.put_env(:bridge_for_teams_core, :comma_nodes_override, [])

      on_exit(fn ->
        if is_nil(old_override),
          do: SystemsRuntime.delete_env(:bridge_for_teams_core, :comma_nodes_override),
          else:
            SystemsRuntime.put_env(:bridge_for_teams_core, :comma_nodes_override, old_override)
      end)

      assert {:error, :comma_subsystem_unavailable} =
               TeamWorkspaceAdapter.provision_member_workspace(%{
                 org_id: "org_1",
                 org_name: "Org",
                 org_salix_tenant_id: "ten_1",
                 bft_user_id: "u_1",
                 comma_user_id: "cu_1",
                 binding_id: "b_1",
                 binding_version: 1,
                 idempotency_key: "k_1"
               })

      assert {:error, :comma_subsystem_unavailable} =
               TeamWorkspaceAdapter.suspend_member_workspace(%{
                 org_id: "org_1",
                 bft_user_id: "u_1",
                 comma_user_id: "cu_1",
                 workspace_id: "ws_1",
                 binding_id: "b_1",
                 binding_version: 2,
                 idempotency_key: "k_2"
               })
    end
  end

  describe "CFT <-> Team Workspace bridge (live Salix audience_scope, receipt verification, RBAC)" do
    test "the organization's identity of a chat user decides; a link that disagrees is an identity conflict",
         %{org: org, owner: owner, member: member} do
      {:ok, colleague} =
        Accounts.create_user(%{
          email: "carol-#{SystemsRuntime.Proc.unique_integer([:positive])}@acme.test",
          name: "Carol"
        })

      {:ok, _} = Memberships.put_org_member(org.id, colleague.id, "member")
      {:ok, project} = Projects.create_project(org.id, %{name: "Ops Swarm", slug: "ops-swarm"})
      {:ok, _} = Memberships.put_project_member(project.id, member.id, "user")

      bind! = fn user, comma_user_id ->
        {:ok, binding, :bound} =
          TeamWorkspaceBindings.bind_member(org, user.id, "#{comma_user_id}@example.com",
            comma_user_id: comma_user_id,
            actor_user_id: owner.id
          )

        {:ok, _} =
          TeamWorkspaceBridge.accept_member_binding(%{
            comma_user_id: comma_user_id,
            binding_id: binding.id,
            binding_version: 1
          })

        binding
      end

      alice_binding = bind!.(member, "cu_alice_own")
      carol_binding = bind!.(colleague, "cu_carol_own")
      alice_binding_id = alice_binding.id
      carol_binding_id = carol_binding.id

      {:ok, _} =
        %OrgSsoIdentity{}
        |> OrgSsoIdentity.changeset(%{
          org_id: org.id,
          user_id: member.id,
          provider: "feishu",
          provider_subject_type: "open_id",
          provider_subject: "ou_alice_own"
        })
        |> Repo.insert()

      StubSalixClient.put_connects(project.salix_group_id, [
        %{"connect_id" => "conn_fs", "provider" => "feishu", "member_scope" => "organization"},
        %{"connect_id" => "conn_sl", "provider" => "slack", "member_scope" => "organization"},
        %{"connect_id" => "conn_sl_ext", "provider" => "slack", "member_scope" => "external"},
        %{
          "connect_id" => "conn_fs_off",
          "provider" => "feishu",
          "member_scope" => "organization",
          "disabled_at" => 1_796_000_000_000
        }
      ])

      {:ok, _} =
        %OrgSsoIdentity{}
        |> OrgSsoIdentity.changeset(%{
          org_id: org.id,
          user_id: member.id,
          provider: "feishu",
          provider_subject_type: "user_id",
          provider_subject: "a1b2c3"
        })
        |> Repo.insert()

      feishu = %{
        org_salix_tenant_id: org.salix_tenant_id,
        group_id: project.salix_group_id,
        connect_id: "conn_fs",
        provider: "feishu",
        provider_subject_type: nil,
        subject: "ou_alice_own",
        comma_user_id: nil,
        origin_message_ref: %{
          "group_id" => project.salix_group_id,
          "provider" => "feishu",
          "context" => %{"connect_id" => "conn_fs", "chat_id" => "oc_room"}
        },
        origin_thread_id: nil
      }

      resolve = &TeamWorkspaceBridge.resolve_verified_member_binding/1

      # The SSO identity alone names Alice; a link to her own account agrees.
      assert {:ok, %{binding_id: ^alice_binding_id}} = resolve.(feishu)

      assert {:ok, %{binding_id: ^alice_binding_id}} =
               resolve.(%{feishu | comma_user_id: "cu_alice_own"})

      # A link naming another account never overrides her, confirmed or not: a
      # colleague's account, or one no member is bound to.
      for account <- ["cu_carol_own", "cu_unknown"], confirmed <- [true, false] do
        assert {:error, :identity_conflict} =
                 resolve.(Map.merge(feishu, %{comma_user_id: account, link_confirmed: confirmed}))
      end

      # Confirming such a link is refused, and the organization audits it.
      link = Map.take(feishu, [:org_salix_tenant_id, :group_id, :connect_id, :provider, :subject])

      assert {:error, :identity_conflict} =
               TeamWorkspaceBridge.verify_provider_link(
                 Map.put(link, :comma_user_id, "cu_carol_own")
               )

      assert Repo.exists?(
               from(a in AuditLog,
                 where:
                   a.org_id == ^org.id and a.action == "cft.chat_link.confirm" and
                     a.result == "denied" and a.actor_user_id == ^member.id
               )
             )

      member_id = member.id

      assert {:ok, %{member_user_id: ^member_id}} =
               TeamWorkspaceBridge.verify_provider_link(
                 Map.put(link, :comma_user_id, "cu_alice_own")
               )

      # A chat user the organization does not know: a link from before, not
      # confirmed privately, is not their identity; a confirmed one is.
      stranger = %{feishu | subject: "ou_not_in_org", comma_user_id: "cu_carol_own"}
      assert {:error, :link_required} = resolve.(stranger)
      assert {:error, :link_required} = resolve.(Map.put(stranger, :link_confirmed, false))

      assert {:ok, %{binding_id: ^carol_binding_id}} =
               resolve.(Map.put(stranger, :link_confirmed, true))

      assert {:ok, %{member_user_id: nil}} =
               TeamWorkspaceBridge.verify_provider_link(
                 Map.merge(link, %{subject: "ou_not_in_org", comma_user_id: "cu_carol_own"})
               )

      # Slack: a full member's email names the member (case-insensitively).
      slack = %{
        feishu
        | connect_id: "conn_sl",
          provider: "slack",
          subject: "U_ALICE",
          origin_message_ref: %{
            "group_id" => project.salix_group_id,
            "provider" => "slack",
            "context" => %{"connect_id" => "conn_sl", "channel_id" => "C_ROOM"}
          }
      }

      assert {:error, :link_required} = resolve.(slack)

      assert {:ok, %{binding_id: ^alice_binding_id}} =
               resolve.(Map.put(slack, :verified_email, String.upcase(member.email)))

      assert {:error, :identity_conflict} =
               resolve.(
                 Map.merge(slack, %{
                   verified_email: member.email,
                   comma_user_id: "cu_carol_own",
                   link_confirmed: true
                 })
               )

      # An external connect's people are not the organization's: their email
      # names no member.
      assert {:error, :link_required} =
               resolve.(
                 Map.merge(slack, %{connect_id: "conn_sl_ext", verified_email: member.email})
               )

      # A Feishu user_id has no prefix: only its sealed kind finds the member.
      user_id_subject = %{feishu | subject: "a1b2c3", comma_user_id: "cu_carol_own"}

      assert {:error, :identity_conflict} =
               resolve.(Map.put(user_id_subject, :provider_subject_type, "user_id"))

      assert {:error, :identity_conflict} =
               TeamWorkspaceBridge.verify_provider_link(
                 Map.merge(link, %{
                   subject: "a1b2c3",
                   provider_subject_type: "user_id",
                   comma_user_id: "cu_carol_own"
                 })
               )

      # Without its kind it cannot be told: refused, never "not a member".
      assert {:error, :identity_unavailable} = resolve.(user_id_subject)

      # An identity that cannot be read is refused, never taken for "not a
      # member": Comma could not read it, or the connect is gone or disabled.
      for unread <- [
            Map.put(feishu, :identity_unavailable, true),
            %{feishu | connect_id: "conn_gone"},
            %{feishu | connect_id: "conn_fs_off"}
          ] do
        assert {:error, :identity_unavailable} = resolve.(unread)

        assert {:error, :identity_unavailable} =
                 TeamWorkspaceBridge.verify_provider_link(
                   unread
                   |> Map.take([
                     :org_salix_tenant_id,
                     :group_id,
                     :connect_id,
                     :provider,
                     :subject
                   ])
                   |> Map.merge(%{
                     comma_user_id: "cu_alice_own",
                     identity_unavailable: Map.get(unread, :identity_unavailable, false)
                   })
                 )
      end
    end

    test "a member whose user stopped is refused at both chat entries, never taken for an unknown chat user",
         %{org: org, owner: owner, member: member} do
      {:ok, project} = Projects.create_project(org.id, %{name: "Stop Swarm", slug: "stop-swarm"})

      {:ok, binding, :bound} =
        TeamWorkspaceBindings.bind_member(org, member.id, "alice-work@example.com",
          comma_user_id: "cu_alice_work",
          actor_user_id: owner.id
        )

      {:ok, _} =
        TeamWorkspaceBridge.accept_member_binding(%{
          comma_user_id: "cu_alice_work",
          binding_id: binding.id,
          binding_version: 1
        })

      # Her private account is her personal link.
      {:ok, _} =
        BridgeForTeams.Schema.OrgMembership
        |> Repo.get_by!(org_id: org.id, user_id: member.id)
        |> BridgeForTeams.Schema.OrgMembership.personal_link_changeset(
          "cu_alice_private",
          SystemsClock.utc_now()
        )
        |> Repo.update()

      {:ok, _} =
        %OrgSsoIdentity{}
        |> OrgSsoIdentity.changeset(%{
          org_id: org.id,
          user_id: member.id,
          provider: "feishu",
          provider_subject_type: "open_id",
          provider_subject: "ou_alice_stop"
        })
        |> Repo.insert()

      StubSalixClient.put_connects(project.salix_group_id, [
        %{"connect_id" => "conn_fs", "provider" => "feishu", "member_scope" => "organization"}
      ])

      params = %{
        org_salix_tenant_id: org.salix_tenant_id,
        group_id: project.salix_group_id,
        connect_id: "conn_fs",
        provider: "feishu",
        provider_subject_type: "open_id",
        subject: "ou_alice_stop",
        comma_user_id: "cu_alice_private",
        link_confirmed: true,
        origin_message_ref: %{
          "group_id" => project.salix_group_id,
          "provider" => "feishu",
          "context" => %{"connect_id" => "conn_fs", "chat_id" => "oc_room"}
        },
        origin_thread_id: nil
      }

      member_id = member.id

      assert {:ok, %{member_user_id: ^member_id}} =
               TeamWorkspaceBridge.verify_provider_link(params)

      Repo.update_all(
        from(u in BridgeForTeams.Schema.User, where: u.id == ^member.id),
        set: [status: "disabled"]
      )

      assert {:error, :member_inactive} = TeamWorkspaceBridge.verify_provider_link(params)

      assert {:error, :member_inactive} =
               TeamWorkspaceBridge.resolve_verified_member_binding(params)

      assert {:error, :member_inactive} =
               TeamWorkspaceBridge.resolve_verified_member_binding(%{
                 params
                 | comma_user_id: "cu_alice_work"
               })
    end

    test "resolve_member_binding & verify_receipt_delivery use live Salix member_scope and ConversationAudience",
         %{org: org, owner: owner, member: member} do
      {:ok, colleague} =
        Accounts.create_user(%{
          email: "bob-#{SystemsRuntime.Proc.unique_integer([:positive])}@acme.test",
          name: "Bob"
        })

      {:ok, _} = Memberships.put_org_member(org.id, colleague.id, "member")
      {:ok, project} = Projects.create_project(org.id, %{name: "Eng Swarm", slug: "eng-swarm"})
      {:ok, _} = Memberships.put_project_member(project.id, member.id, "user")

      {:ok, alice_binding, :bound} =
        TeamWorkspaceBindings.bind_member(org, member.id, "alice@example.com",
          comma_user_id: "cu_alice_bridge",
          actor_user_id: owner.id
        )

      {:ok, %{workspace: alice_ws}} =
        TeamWorkspaceBridge.accept_member_binding(%{
          comma_user_id: "cu_alice_bridge",
          binding_id: alice_binding.id,
          binding_version: 1
        })

      {:ok, bob_binding, :bound} =
        TeamWorkspaceBindings.bind_member(org, colleague.id, "bob@example.com",
          comma_user_id: "cu_bob_bridge",
          actor_user_id: owner.id
        )

      {:ok, _} =
        TeamWorkspaceBridge.accept_member_binding(%{
          comma_user_id: "cu_bob_bridge",
          binding_id: bob_binding.id,
          binding_version: 1
        })

      # Link Feishu OrgSsoIdentity for subject-based resolution
      {:ok, _} =
        %OrgSsoIdentity{}
        |> OrgSsoIdentity.changeset(%{
          org_id: org.id,
          user_id: member.id,
          provider: "feishu",
          provider_subject_type: "open_id",
          provider_subject: "ou_alice_123"
        })
        |> Repo.insert()

      # Real Salix connect shapes: explicit "organization", Telegram without member_scope, and "external"
      StubSalixClient.put_connects(project.salix_group_id, [
        %{"connect_id" => "conn_org", "provider" => "feishu", "member_scope" => "organization"},
        %{
          "connect_id" => "conn_slack_org",
          "provider" => "slack",
          "member_scope" => "organization"
        },
        %{"connect_id" => "conn_telegram", "provider" => "telegram"},
        %{"connect_id" => "conn_ext", "provider" => "slack", "member_scope" => "external"}
      ])

      # Real single-hop SalixIM.ConversationAudience.verify_conversation_audience/2 verdicts
      StubSalixClient.put_audience("conn_org", "oc_internal_room", {:ok, :internal_only})
      StubSalixClient.put_audience("conn_slack_org", "C_INT_ROOM", {:ok, :internal_only})
      StubSalixClient.put_audience("conn_slack_org", "C_SLACK_GUEST", {:ok, :external_or_mixed})
      StubSalixClient.put_audience("conn_org", "oc_unknown_members", {:ok, :unknown})

      StubSalixClient.put_audience(
        "conn_org",
        "oc_refresh_failed",
        {:error, :connect_unavailable}
      )

      StubSalixClient.put_audience("conn_telegram", "tg_pub_room", {:ok, :internal_only})
      StubSalixClient.put_audience("conn_org", "oc_vamo_shared", {:ok, :external_or_mixed})
      StubSalixClient.put_audience("conn_org", "oc_unobserved", {:ok, :unknown})
      StubSalixClient.put_audience("conn_org", "c2c:unobserved_dm", {:ok, :unknown})

      internal_ref = %{
        "group_id" => project.salix_group_id,
        "provider" => "feishu",
        "context" => %{
          "connect_id" => "conn_org",
          "chat_id" => "oc_internal_room",
          "thread_ts" => "1700000.0001"
        }
      }

      slack_org_ref = %{
        "group_id" => project.salix_group_id,
        "provider" => "slack",
        "context" => %{"connect_id" => "conn_slack_org", "channel_id" => "C_INT_ROOM"}
      }

      telegram_room_ref = %{
        "group_id" => project.salix_group_id,
        "provider" => "telegram",
        "context" => %{"connect_id" => "conn_telegram", "chat_id" => "tg_pub_room"}
      }

      unobserved_c2c_ref = %{
        "group_id" => project.salix_group_id,
        "provider" => "feishu",
        "context" => %{
          "connect_id" => "conn_org",
          "chat_id" => "c2c:unobserved_dm",
          "chat_type" => "p2p"
        }
      }

      # Even if origin_message_ref tries to spoof audience_scope: "internal_only", live Salix kind: "shared" wins!
      mixed_vamo_ref = %{
        "group_id" => project.salix_group_id,
        "provider" => "feishu",
        "audience_scope" => "internal_only",
        "context" => %{"connect_id" => "conn_org", "chat_id" => "oc_vamo_shared"}
      }

      unobserved_ref = %{
        "group_id" => project.salix_group_id,
        "provider" => "feishu",
        "context" => %{"connect_id" => "conn_org", "chat_id" => "oc_unobserved"}
      }

      # 0. Non-CFT tenant returns {:error, :not_cft_org} (not :not_member) for T2 personal fallback
      assert {:error, :not_cft_org} =
               TeamWorkspaceBridge.resolve_member_binding(%{
                 org_salix_tenant_id: "ten_non_cft_unknown",
                 comma_user_id: nil,
                 connect_id: "conn_org",
                 provider_subject_type: "open_id",
                 subject: "ou_alice_123",
                 group_id: project.salix_group_id,
                 origin_message_ref: internal_ref,
                 origin_thread_id: "1700000.0001"
               })

      # 0b. Unknown provider_subject_type is strictly rejected (never drops type filter):
      # an id whose kind cannot be told is refused, never taken for "not a member".
      assert {:error, :identity_unavailable} =
               TeamWorkspaceBridge.resolve_member_binding(%{
                 org_salix_tenant_id: org.salix_tenant_id,
                 comma_user_id: nil,
                 connect_id: "conn_org",
                 provider_subject_type: "bogus_type",
                 subject: "ou_alice_123",
                 group_id: project.salix_group_id,
                 origin_message_ref: internal_ref,
                 origin_thread_id: "1700000.0001"
               })

      # 1. Organization connect + kind: "room" + known members + fresh observation -> :internal_only
      # (Feishu canonical "ou_" prefix resolves to "open_id" when provider_subject_type is nil)
      assert {:ok, resolved} =
               TeamWorkspaceBridge.resolve_member_binding(%{
                 org_salix_tenant_id: org.salix_tenant_id,
                 comma_user_id: nil,
                 connect_id: "conn_org",
                 provider_subject_type: nil,
                 subject: "ou_alice_123",
                 group_id: project.salix_group_id,
                 origin_message_ref: internal_ref,
                 origin_thread_id: "1700000.0001"
               })

      assert resolved.audience_scope == :internal_only
      assert resolved.can_access_group == true
      assert resolved.team_workspace_id == alice_ws["id"]

      # 2. Explicit member_scope: "organization" + Slack all-internal members -> :internal_only
      assert {:ok, slack_resolved} =
               TeamWorkspaceBridge.resolve_member_binding(%{
                 org_salix_tenant_id: org.salix_tenant_id,
                 comma_user_id: "cu_alice_bridge",
                 link_confirmed: true,
                 connect_id: "conn_slack_org",
                 provider_subject_type: nil,
                 subject: nil,
                 group_id: project.salix_group_id,
                 origin_message_ref: slack_org_ref,
                 origin_thread_id: nil
               })

      assert slack_resolved.audience_scope == :internal_only

      # 2a. Slack guest (placement: "external") -> :external_or_mixed
      slack_guest_ref = %{
        "group_id" => project.salix_group_id,
        "provider" => "slack",
        "context" => %{"connect_id" => "conn_slack_org", "channel_id" => "C_SLACK_GUEST"}
      }

      assert {:ok, guest_resolved} =
               TeamWorkspaceBridge.resolve_member_binding(%{
                 org_salix_tenant_id: org.salix_tenant_id,
                 comma_user_id: "cu_alice_bridge",
                 link_confirmed: true,
                 connect_id: "conn_slack_org",
                 provider_subject_type: nil,
                 subject: nil,
                 group_id: project.salix_group_id,
                 origin_message_ref: slack_guest_ref,
                 origin_thread_id: nil
               })

      assert guest_resolved.audience_scope == :external_or_mixed

      # 2a2. Known kind: "room" but members: :unknown -> :unknown
      unknown_members_ref = %{
        "group_id" => project.salix_group_id,
        "provider" => "feishu",
        "context" => %{"connect_id" => "conn_org", "chat_id" => "oc_unknown_members"}
      }

      assert {:ok, unk_mem_resolved} =
               TeamWorkspaceBridge.resolve_member_binding(%{
                 org_salix_tenant_id: org.salix_tenant_id,
                 comma_user_id: "cu_alice_bridge",
                 link_confirmed: true,
                 connect_id: "conn_org",
                 provider_subject_type: nil,
                 subject: nil,
                 group_id: project.salix_group_id,
                 origin_message_ref: unknown_members_ref,
                 origin_thread_id: nil
               })

      assert unk_mem_resolved.audience_scope == :unknown

      # 2a3. Provider refresh failed (stale observed_at_ms) -> :unknown
      refresh_failed_ref = %{
        "group_id" => project.salix_group_id,
        "provider" => "feishu",
        "context" => %{"connect_id" => "conn_org", "chat_id" => "oc_refresh_failed"}
      }

      assert {:ok, stale_resolved} =
               TeamWorkspaceBridge.resolve_member_binding(%{
                 org_salix_tenant_id: org.salix_tenant_id,
                 comma_user_id: "cu_alice_bridge",
                 link_confirmed: true,
                 connect_id: "conn_org",
                 provider_subject_type: nil,
                 subject: nil,
                 group_id: project.salix_group_id,
                 origin_message_ref: refresh_failed_ref,
                 origin_thread_id: nil
               })

      assert stale_resolved.audience_scope == :unknown

      # 2b. Telegram connect (no member_scope) + kind: "room" -> MUST fail closed (:unknown, never :internal_only)
      assert {:ok, tg_resolved} =
               TeamWorkspaceBridge.resolve_member_binding(%{
                 org_salix_tenant_id: org.salix_tenant_id,
                 comma_user_id: "cu_alice_bridge",
                 link_confirmed: true,
                 connect_id: "conn_telegram",
                 provider_subject_type: nil,
                 subject: nil,
                 group_id: project.salix_group_id,
                 origin_message_ref: telegram_room_ref,
                 origin_thread_id: nil
               })

      assert tg_resolved.audience_scope == :unknown

      # 2c. Unobserved/nil kind + c2c: / p2p ref -> MUST fail closed (:unknown, never :internal_only)
      assert {:ok, c2c_resolved} =
               TeamWorkspaceBridge.resolve_member_binding(%{
                 org_salix_tenant_id: org.salix_tenant_id,
                 comma_user_id: "cu_alice_bridge",
                 link_confirmed: true,
                 connect_id: "conn_org",
                 provider_subject_type: nil,
                 subject: nil,
                 group_id: project.salix_group_id,
                 origin_message_ref: unobserved_c2c_ref,
                 origin_thread_id: nil
               })

      assert c2c_resolved.audience_scope == :unknown

      # 3. Thread ID mismatch (including missing origin_thread_id when ref names thread_ts) fails closed to :unknown
      assert {:ok, thread_mismatch} =
               TeamWorkspaceBridge.resolve_member_binding(%{
                 org_salix_tenant_id: org.salix_tenant_id,
                 comma_user_id: "cu_alice_bridge",
                 link_confirmed: true,
                 connect_id: "conn_org",
                 provider_subject_type: nil,
                 subject: nil,
                 group_id: project.salix_group_id,
                 origin_message_ref: internal_ref,
                 origin_thread_id: "1700000.WRONG"
               })

      assert thread_mismatch.audience_scope == :unknown

      assert {:ok, thread_missing} =
               TeamWorkspaceBridge.resolve_member_binding(%{
                 org_salix_tenant_id: org.salix_tenant_id,
                 comma_user_id: "cu_alice_bridge",
                 link_confirmed: true,
                 connect_id: "conn_org",
                 provider_subject_type: nil,
                 subject: nil,
                 group_id: project.salix_group_id,
                 origin_message_ref: internal_ref,
                 origin_thread_id: nil
               })

      assert thread_missing.audience_scope == :unknown

      # 4. Live kind: "shared" (Vamo mixed external group) -> :external_or_mixed + receipt denied
      assert {:ok, vamo_resolved} =
               TeamWorkspaceBridge.resolve_member_binding(%{
                 org_salix_tenant_id: org.salix_tenant_id,
                 comma_user_id: "cu_alice_bridge",
                 link_confirmed: true,
                 connect_id: "conn_org",
                 provider_subject_type: nil,
                 subject: nil,
                 group_id: project.salix_group_id,
                 origin_message_ref: mixed_vamo_ref,
                 origin_thread_id: nil
               })

      assert vamo_resolved.audience_scope == :external_or_mixed

      assert {:ok, %{allowed: false, reason: :external_audience}} =
               TeamWorkspaceBridge.verify_receipt_delivery(%{
                 org_id: org.id,
                 sender_bft_user_id: member.id,
                 sender_binding_id: alice_binding.id,
                 sender_binding_version: 1,
                 recipient_bft_user_id: colleague.id,
                 binding_id: bob_binding.id,
                 binding_version: 1,
                 origin_group_id: project.salix_group_id,
                 origin_message_ref: mixed_vamo_ref,
                 origin_thread_id: nil
               })

      # 5. Unobserved conversation (kind: nil) fails closed to :unknown + receipt denied
      assert {:ok, unknown_resolved} =
               TeamWorkspaceBridge.resolve_member_binding(%{
                 org_salix_tenant_id: org.salix_tenant_id,
                 comma_user_id: "cu_alice_bridge",
                 link_confirmed: true,
                 connect_id: "conn_org",
                 provider_subject_type: nil,
                 subject: nil,
                 group_id: project.salix_group_id,
                 origin_message_ref: unobserved_ref,
                 origin_thread_id: nil
               })

      assert unknown_resolved.audience_scope == :unknown

      assert {:ok, %{allowed: false, reason: :unknown_audience}} =
               TeamWorkspaceBridge.verify_receipt_delivery(%{
                 org_id: org.id,
                 sender_bft_user_id: member.id,
                 sender_binding_id: alice_binding.id,
                 sender_binding_version: 1,
                 recipient_bft_user_id: colleague.id,
                 binding_id: bob_binding.id,
                 binding_version: 1,
                 origin_group_id: project.salix_group_id,
                 origin_message_ref: unobserved_ref,
                 origin_thread_id: nil
               })

      # 5b. Omitting sender_binding_id / sender_binding_version fails closed (never skips sender version check)
      assert {:ok, %{allowed: false, reason: :sender_binding_inactive_or_stale}} =
               TeamWorkspaceBridge.verify_receipt_delivery(%{
                 org_id: org.id,
                 sender_bft_user_id: member.id,
                 recipient_bft_user_id: colleague.id,
                 binding_id: bob_binding.id,
                 binding_version: 1,
                 origin_group_id: project.salix_group_id,
                 origin_message_ref: internal_ref,
                 origin_thread_id: "1700000.0001"
               })

      # 6. Sender != recipient (Alice delegates to Bob): both active + internal room -> allowed!
      assert {:ok, %{allowed: true, reason: nil}} =
               TeamWorkspaceBridge.verify_receipt_delivery(%{
                 org_id: org.id,
                 sender_bft_user_id: member.id,
                 sender_binding_id: alice_binding.id,
                 sender_binding_version: 1,
                 recipient_bft_user_id: colleague.id,
                 binding_id: bob_binding.id,
                 binding_version: 1,
                 origin_group_id: project.salix_group_id,
                 origin_message_ref: internal_ref,
                 origin_thread_id: "1700000.0001"
               })

      # Revoking sender's project role denies late receipt
      assert :ok = Memberships.remove_project_member(project.id, member.id)

      assert {:ok, %{allowed: false, reason: :sender_project_access_revoked}} =
               TeamWorkspaceBridge.verify_receipt_delivery(%{
                 org_id: org.id,
                 sender_bft_user_id: member.id,
                 sender_binding_id: alice_binding.id,
                 sender_binding_version: 1,
                 recipient_bft_user_id: colleague.id,
                 binding_id: bob_binding.id,
                 binding_version: 1,
                 origin_group_id: project.salix_group_id,
                 origin_message_ref: internal_ref,
                 origin_thread_id: "1700000.0001"
               })

      # Restore project access, then unbind Alice (sender) -> late receipt denied
      {:ok, _} = Memberships.put_project_member(project.id, member.id, "user")
      {:ok, _, :converged} = TeamWorkspaceBindings.unbind_member(org, member.id)

      assert {:ok, %{allowed: false, reason: :sender_binding_inactive_or_stale}} =
               TeamWorkspaceBridge.verify_receipt_delivery(%{
                 org_id: org.id,
                 sender_bft_user_id: member.id,
                 sender_binding_id: alice_binding.id,
                 sender_binding_version: 1,
                 recipient_bft_user_id: colleague.id,
                 binding_id: bob_binding.id,
                 binding_version: 1,
                 origin_group_id: project.salix_group_id,
                 origin_message_ref: internal_ref,
                 origin_thread_id: "1700000.0001"
               })

      # Re-bind & activate Alice, then unbind Bob (recipient) -> stale recipient binding_version denies receipt
      {:ok, alice_v3, :bound} =
        TeamWorkspaceBindings.bind_member(org, member.id, "alice-v3@example.com",
          comma_user_id: "cu_alice_bridge",
          actor_user_id: owner.id
        )

      {:ok, _} =
        TeamWorkspaceBridge.accept_member_binding(%{
          comma_user_id: "cu_alice_bridge",
          binding_id: alice_v3.id,
          binding_version: alice_v3.binding_version
        })

      {:ok, _, :converged} = TeamWorkspaceBindings.unbind_member(org, colleague.id)

      assert {:ok, %{allowed: false, reason: :binding_inactive_or_stale}} =
               TeamWorkspaceBridge.verify_receipt_delivery(%{
                 org_id: org.id,
                 sender_bft_user_id: member.id,
                 sender_binding_id: alice_v3.id,
                 sender_binding_version: alice_v3.binding_version,
                 recipient_bft_user_id: colleague.id,
                 binding_id: bob_binding.id,
                 binding_version: 1,
                 origin_group_id: project.salix_group_id,
                 origin_message_ref: internal_ref,
                 origin_thread_id: "1700000.0001"
               })
    end

    # `BridgeForTeams.SwarmGovernance`: under strict Swarm governance an org
    # admin who is not an owner lists only the Swarms granted to them.
    test "list_accessible_swarms: a non-owner org admin sees ungranted Swarms only while governance is off",
         %{org: org, owner: owner, member: admin} do
      {:ok, _} = Memberships.put_org_member(org.id, admin.id, "admin")
      {:ok, granted} = Projects.create_project(org.id, %{name: "Granted", slug: "granted-gov"})
      {:ok, other} = Projects.create_project(org.id, %{name: "Other", slug: "other-gov"})
      {:ok, _} = Memberships.put_project_member(granted.id, admin.id, "user")

      for {user, cu} <- [{admin, "cu_a_gov"}, {owner, "cu_o_gov"}] do
        {:ok, binding, :bound} =
          TeamWorkspaceBindings.bind_member(org, user.id, "#{cu}@example.com",
            comma_user_id: cu,
            actor_user_id: owner.id
          )

        {:ok, _} =
          TeamWorkspaceBridge.accept_member_binding(%{
            comma_user_id: cu,
            binding_id: binding.id,
            binding_version: 1
          })
      end

      ids = fn user ->
        {:ok, swarms} = TeamWorkspaceBridge.list_accessible_swarms(org.id, user.id)
        swarms |> Enum.map(& &1.swarm_id) |> Enum.sort()
      end

      assert ids.(admin) == Enum.sort([granted.id, other.id])

      {:ok, _} = BridgeForTeams.SwarmGovernance.set(org, true, actor_user_id: owner.id)

      assert ids.(admin) == [granted.id]
      assert ids.(owner) == Enum.sort([granted.id, other.id])
    end

    test "list_accessible_swarms and send_to_swarm require active binding, enforce project_role RBAC, normalize {:ok, :created}, and bill to ba_teams_<org.id>",
         %{org: org, owner: owner, member: member} do
      {:ok, p_allowed} =
        Projects.create_project(org.id, %{name: "Allowed Swarm", slug: "allowed-swarm"})

      {:ok, p_secret} =
        Projects.create_project(org.id, %{name: "Secret Swarm", slug: "secret-swarm"})

      {:ok, _} = Memberships.put_project_member(p_allowed.id, member.id, "user")
      {:ok, _router} = Agents.create_agent(p_allowed.id, %{role: "router", name: "Router"})

      {:ok, _secret_router} =
        Agents.create_agent(p_secret.id, %{role: "router", name: "Secret Router"})

      # Missing source_message_id is rejected
      assert {:error, :missing_source_message_id} =
               TeamWorkspaceBridge.send_to_swarm(org.id, member.id, p_allowed.id, %{
                 "content" => "no idempotency key"
               })

      # Unbound member/owner cannot call list_accessible_swarms or send_to_swarm
      assert {:error, :not_bound} = TeamWorkspaceBridge.list_accessible_swarms(org.id, member.id)

      assert {:error, :not_bound} =
               TeamWorkspaceBridge.send_to_swarm(org.id, member.id, p_allowed.id, %{
                 "content" => "blocked",
                 "source_message_id" => "msg_blocked_1"
               })

      # Bind and activate member & owner
      {:ok, mb, :bound} =
        TeamWorkspaceBindings.bind_member(org, member.id, "m-swarm@example.com",
          comma_user_id: "cu_m_swarm",
          actor_user_id: owner.id
        )

      {:ok, _} =
        TeamWorkspaceBridge.accept_member_binding(%{
          comma_user_id: "cu_m_swarm",
          binding_id: mb.id,
          binding_version: 1
        })

      {:ok, ob, :bound} =
        TeamWorkspaceBindings.bind_member(org, owner.id, "o-swarm@example.com",
          comma_user_id: "cu_o_swarm",
          actor_user_id: owner.id
        )

      {:ok, _} =
        TeamWorkspaceBridge.accept_member_binding(%{
          comma_user_id: "cu_o_swarm",
          binding_id: ob.id,
          binding_version: 1
        })

      # Member only sees p_allowed; owner sees both
      assert {:ok, [%{swarm_id: allowed_id, role: "user"}]} =
               TeamWorkspaceBridge.list_accessible_swarms(org.id, member.id)

      assert allowed_id == p_allowed.id

      assert {:ok, owner_swarms} = TeamWorkspaceBridge.list_accessible_swarms(org.id, owner.id)

      assert MapSet.new(Enum.map(owner_swarms, & &1.swarm_id)) ==
               MapSet.new([p_allowed.id, p_secret.id])

      assert Enum.all?(owner_swarms, &(&1.role == "admin"))

      # Member cannot send to p_secret
      assert {:error, :forbidden} =
               TeamWorkspaceBridge.send_to_swarm(org.id, member.id, p_secret.id, %{
                 "content" => "hi",
                 "source_message_id" => "msg_secret_1"
               })

      # Member can send to p_allowed: {:ok, :created} normalized to map, source_message_id forwarded, ba_teams_<org.id> billed
      assert {:ok,
              %{
                "delivered" => true,
                "status" => "created",
                "swarm_id" => swarm_id,
                "source_message_id" => "msg_idem_1"
              }} =
               TeamWorkspaceBridge.send_to_swarm(org.id, member.id, p_allowed.id, %{
                 "content" => "hello",
                 "source_message_id" => "msg_idem_1"
               })

      assert swarm_id == p_allowed.id

      assert [delivery] = StubSalixClient.deliveries()
      assert delivery.payload["billing_context"]["billing_account_id"] == org.billing_account_id
      assert delivery.payload["billing_context"]["surface"] == "bridge"
      # The turn's metered usage names the member who sent it.
      assert delivery.payload["billing_context"]["bft_user_id"] == member.id
      assert delivery.payload["source_message_id"] == "msg_idem_1"
      assert Keyword.get(delivery.opts, :source_message_id) == "msg_idem_1"
    end

    test "send_to_swarm to a Swarm whose inbound whitelist is on takes only an owner or an explicit grant",
         %{org: org, owner: owner, member: member} do
      {:ok, project} = Projects.create_project(org.id, %{name: "Locked Swarm", slug: "locked"})
      {:ok, _router} = Agents.create_agent(project.id, %{role: "router", name: "Router"})
      {:ok, _} = Memberships.put_org_member(org.id, member.id, "admin")

      StubSalixClient.put_group(project.salix_group_id, %{
        "inbound_whitelist" => %{"restricted" => true, "members" => []}
      })

      for {user, key} <- [{member, "cu_admin_locked"}, {owner, "cu_owner_locked"}] do
        {:ok, binding, :bound} =
          TeamWorkspaceBindings.bind_member(org, user.id, "#{key}@example.com",
            comma_user_id: key,
            actor_user_id: owner.id
          )

        {:ok, _} =
          TeamWorkspaceBridge.accept_member_binding(%{
            comma_user_id: key,
            binding_id: binding.id,
            binding_version: 1
          })
      end

      send = fn user, id ->
        TeamWorkspaceBridge.send_to_swarm(org.id, user.id, project.id, %{
          "content" => "hello",
          "source_message_id" => id
        })
      end

      # An org admin's derived role is not enough while the whitelist is on.
      assert {:error, :inbound_whitelist_denied} = send.(member, "msg_locked_admin")
      assert StubSalixClient.deliveries() == []

      assert {:ok, %{"delivered" => true}} = send.(owner, "msg_locked_owner")

      {:ok, _} = Memberships.put_project_member(project.id, member.id, "user")
      assert {:ok, %{"delivered" => true}} = send.(member, "msg_locked_granted")
      assert length(StubSalixClient.deliveries()) == 2
    end

    test "a member with no Team binding is still the member asking for their own personal Comma",
         %{org: org, member: member} do
      {:ok, project} = Projects.create_project(org.id, %{name: "Home Swarm", slug: "home-swarm"})
      {:ok, _} = Memberships.put_project_member(project.id, member.id, "user")

      {:ok, _} =
        %OrgSsoIdentity{}
        |> OrgSsoIdentity.changeset(%{
          org_id: org.id,
          user_id: member.id,
          provider: "feishu",
          provider_subject_type: "open_id",
          provider_subject: "ou_alice_home"
        })
        |> Repo.insert()

      {1, _} =
        from(m in BridgeForTeams.Schema.OrgMembership,
          where: m.org_id == ^org.id and m.user_id == ^member.id
        )
        |> Repo.update_all(set: [personal_comma_user_id: "cu_alice_private"])

      {1, _} =
        from(o in BridgeForTeams.Schema.Organization, where: o.id == ^org.id)
        |> Repo.update_all(set: [allow_cft_to_personal: true])

      StubSalixClient.put_connects(project.salix_group_id, [
        %{"connect_id" => "conn_home", "provider" => "feishu", "member_scope" => "organization"}
      ])

      StubSalixClient.put_audience("conn_home", "oc_home", {:ok, :internal_only})

      params = %{
        org_salix_tenant_id: org.salix_tenant_id,
        group_id: project.salix_group_id,
        connect_id: "conn_home",
        provider: "feishu",
        provider_subject_type: "open_id",
        subject: "ou_alice_home",
        comma_user_id: nil,
        link_confirmed: false,
        origin_message_ref: %{
          "group_id" => project.salix_group_id,
          "provider" => "feishu",
          "context" => %{"connect_id" => "conn_home", "chat_id" => "oc_home"}
        },
        origin_thread_id: nil
      }

      # The Team path still wants a Team binding.
      assert {:error, :not_bound} = TeamWorkspaceBridge.resolve_verified_member_binding(params)

      member_id = member.id
      project_id = project.id

      assert {:ok,
              %{
                bft_user_id: ^member_id,
                personal_comma_user_id: "cu_alice_private",
                allow_cft_to_personal: true,
                project_id: ^project_id,
                project_role: "user",
                identity_source: :organization,
                audience_scope: :internal_only,
                team_binding: nil
              }} = BridgeForTeams.PersonalBridge.resolve_personal_sender(params)

      # A link naming another account than hers never overrides her.
      assert {:error, :identity_conflict} =
               BridgeForTeams.PersonalBridge.resolve_personal_sender(%{
                 params
                 | comma_user_id: "cu_someone_else",
                   link_confirmed: true
               })

      # A chat user the organization does not know is the member only through
      # a privately confirmed link to her personal account.
      unknown = %{params | subject: "ou_not_in_sso", comma_user_id: "cu_alice_private"}

      assert {:error, :link_required} =
               BridgeForTeams.PersonalBridge.resolve_personal_sender(unknown)

      assert {:ok, %{bft_user_id: ^member_id, identity_source: :chat_link}} =
               BridgeForTeams.PersonalBridge.resolve_personal_sender(%{
                 unknown
                 | link_confirmed: true
               })

      assert {:error, :not_member} =
               BridgeForTeams.PersonalBridge.resolve_personal_sender(%{
                 unknown
                 | comma_user_id: "cu_nobody",
                   link_confirmed: true
               })
    end
  end
end
