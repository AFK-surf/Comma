defmodule BridgeForTeams.SelfServeTeamWorkspaceTest do
  use BridgeForTeams.DataCase, async: false

  alias BridgeForTeams.{Accounts, Memberships, OrgSlug, Orgs, SelfServeTeamWorkspace}
  alias BridgeForTeams.TeamWorkspaceBridge
  alias BridgeForTeams.Schema.{AuditLog, Organization, OrgMemberCommaBinding, OrgMembership}

  defmodule StubComma do
    @moduledoc false
    use Agent
    @behaviour BridgeForTeams.Ports.CommaTeamWorkspace

    def start_link(_opts),
      do: Agent.start_link(fn -> %{error: nil, provisions: []} end, name: __MODULE__)

    def fail_with(reason), do: Agent.update(__MODULE__, &%{&1 | error: reason})
    def provisions, do: Agent.get(__MODULE__, &Enum.reverse(&1.provisions))

    @impl true
    def provision_member_workspace(params) do
      Agent.get_and_update(__MODULE__, fn state ->
        state = %{state | provisions: [params | state.provisions]}

        case state.error do
          nil ->
            # Comma reuses one Team Workspace per (org, BFT user, Comma user).
            ws_id = "wsp_" <> String.slice(params.org_id, 0, 8) <> "_" <> params.comma_user_id

            {{:ok,
              %{
                "id" => ws_id,
                "kind" => "team",
                "status" => "provisioning",
                "org_id" => params.org_id,
                "owner_user_id" => params.comma_user_id,
                "billing_account_id" =>
                  BillingCore.TeamWorkspacePools.member_billing_account_id(ws_id)
              }}, state}

          reason ->
            {{:error, reason}, state}
        end
      end)
    end

    @impl true
    def suspend_member_workspace(_params), do: :ok
  end

  setup do
    start_supervised!({StubComma, []})

    previous =
      for key <- [
            :comma_team_workspace_adapter,
            :self_serve_max_orgs_per_owner,
            :self_serve_create_rate_limit
          ],
          do: {key, SystemsRuntime.get_env(:bridge_for_teams_core, key)}

    SystemsRuntime.put_env(:bridge_for_teams_core, :comma_team_workspace_adapter, StubComma)

    on_exit(fn ->
      for {key, value} <- previous do
        if is_nil(value),
          do: SystemsRuntime.delete_env(:bridge_for_teams_core, key),
          else: SystemsRuntime.put_env(:bridge_for_teams_core, key, value)
      end
    end)

    :ok
  end

  defp uniq, do: SystemsRuntime.Proc.unique_integer([:positive])

  defp principal(overrides \\ %{}) do
    id = "usr_ss_#{uniq()}"

    Map.merge(
      %{
        comma_user_id: id,
        kind: "registered",
        email: "#{id}@comma.test",
        email_verified: true,
        status: "active",
        source: "comma_client",
        name: "Founder"
      },
      overrides
    )
  end

  defp create(principal, params) do
    TeamWorkspaceBridge.create_self_serve_team_workspace(
      principal,
      Map.put_new(params, :idempotency_key, "idem-key-#{uniq()}")
    )
  end

  defp binding!(org_id), do: Repo.get_by!(OrgMemberCommaBinding, org_id: org_id)

  defp self_serve_orgs_of(principal) do
    Repo.all(
      from(o in Organization,
        join: b in OrgMemberCommaBinding,
        on: b.org_id == o.id,
        where: b.comma_user_id == ^principal.comma_user_id,
        select: o.id
      )
    )
  end

  defp grant_count(account_id) do
    %{rows: [[count]]} =
      Ecto.Adapters.SQL.query!(
        BillingCore.Repo,
        "SELECT count(*) FROM credit_grants WHERE billing_account_id = $1",
        [account_id]
      )

    count
  end

  describe "create_team_workspace" do
    test "creates a zero-balance self-serve org with the creator as owner and an active Team Workspace" do
      p = principal()
      slug = "acme-#{uniq()}"

      assert {:ok, created} =
               create(p, %{name: "  Acme Labs ", slug: String.upcase(slug)})

      assert %{
               org_name: "Acme Labs",
               org_slug: ^slug,
               billing_tier: "self_serve",
               role: "owner",
               binding_version: 1
             } = created

      org = Repo.get!(Organization, created.org_id)
      assert org.billing_account_id == "ba_teams_" <> org.id
      assert grant_count(org.billing_account_id) == 0
      assert {:ok, :self_serve} = BillingCore.TeamsAccess.check(org.billing_account_id)

      binding = binding!(org.id)
      assert binding.status == "active"
      assert binding.comma_user_id == p.comma_user_id
      assert binding.comma_email == p.email
      assert binding.bound_by_user_id == binding.user_id
      assert binding.team_workspace_id == created.workspace_id
      assert Memberships.org_role(org.id, binding.user_id) == {:ok, "owner"}

      assert [provision] = StubComma.provisions()
      assert provision.comma_user_id == p.comma_user_id
      assert provision.idempotency_key == "bft:provision:#{binding.id}:v1"

      assert {:ok, pool} =
               BillingCore.TeamWorkspacePools.ensure_pool(org.id, org.billing_account_id)

      assert pool.org_billing_account_id == org.billing_account_id

      assert [audit] =
               Repo.all(
                 from(a in AuditLog,
                   where: a.org_id == ^org.id and a.action == "team_workspace.self_serve_created"
                 )
               )

      assert audit.actor_user_id == binding.user_id
      assert audit.metadata["source"] == "comma_client"
      assert audit.metadata["comma_user_id"] == p.comma_user_id
      assert audit.metadata["workspace_id"] == created.workspace_id

      # The creator can act on the org through the new Team Workspace at once.
      assert {:ok, %{role: "owner"}} =
               TeamWorkspaceBridge.authorize_org_action(
                 p,
                 %{workspace_id: created.workspace_id},
                 :manage_members,
                 %{}
               )
    end

    test "a repeated idempotency key returns the same org and workspace without a second org or audit" do
      p = principal()
      params = %{name: "Retry Co", slug: "retry-#{uniq()}", idempotency_key: "idem-key-#{uniq()}"}

      assert {:ok, first} = create(p, params)
      assert {:ok, again} = create(p, params)

      assert again.org_id == first.org_id
      assert again.workspace_id == first.workspace_id
      assert self_serve_orgs_of(p) == [first.org_id]

      assert Repo.aggregate(
               from(a in AuditLog,
                 where:
                   a.org_id == ^first.org_id and a.action == "team_workspace.self_serve_created"
               ),
               :count
             ) == 1

      # A key names the same org only for its own creator.
      other = principal()
      assert {:error, :slug_taken} = create(other, params)
    end

    test "explicit slugs are checked and a blank slug is generated from the name" do
      p = principal()
      taken = "taken-#{uniq()}"
      {:ok, _other} = Orgs.create_org(%{name: "Other", slug: taken})

      assert {:error, :slug_taken} = create(p, %{name: "Mine", slug: taken})
      assert {:error, :reserved_slug} = create(p, %{name: "Mine", slug: "pricing"})
      assert {:error, :invalid_slug} = create(p, %{name: "Mine", slug: "ac--me"})
      assert {:error, :invalid_name} = create(p, %{name: "A", slug: "fine-#{uniq()}"})
      assert {:error, :invalid_idempotency_key} = create(p, %{name: "Mine", idempotency_key: "x"})
      assert self_serve_orgs_of(p) == []

      name = "Generated #{uniq()}"
      assert {:ok, generated} = create(p, %{name: name, slug: "  "})
      assert generated.org_slug == OrgSlug.slugify(name)

      # A name without a usable slug, or whose slug is taken, still gets a valid one.
      assert {:ok, reserved_name} = create(p, %{name: "Pricing"})
      assert reserved_name.org_slug == "team-" <> String.replace(reserved_name.org_id, "-", "")

      assert {:ok, clash} = create(p, %{name: taken})
      assert clash.org_slug != taken
      assert OrgSlug.validate(clash.org_slug) == :ok
    end

    test "a failed provision keeps the slug for its creator and a later retry finishes the same org" do
      p = principal()
      slug = "flaky-#{uniq()}"
      key = "idem-key-#{uniq()}"

      StubComma.fail_with(:comma_subsystem_unavailable)

      assert {:error, :team_workspace_provisioning_failed} =
               create(p, %{name: "Flaky", slug: slug, idempotency_key: key})

      assert [org_id] = self_serve_orgs_of(p)
      assert binding!(org_id).status == "provisioning"
      refute Repo.exists?(from(a in AuditLog, where: a.org_id == ^org_id))

      # Another user cannot take the slug; Comma refuses outright this time.
      assert {:error, :slug_taken} = create(principal(), %{name: "Thief", slug: slug})
      StubComma.fail_with(:forbidden)

      assert {:error, :team_workspace_provisioning_failed} =
               create(p, %{name: "Flaky", slug: slug, idempotency_key: key})

      assert binding!(org_id).status == "pending_acceptance"

      # A new key (an edited form) with the same slug resumes the same org and takes the new name.
      StubComma.fail_with(nil)

      assert {:ok, done} =
               create(p, %{
                 name: "Flaky Renamed",
                 slug: slug,
                 idempotency_key: "idem-key-#{uniq()}"
               })

      assert done.org_id == org_id
      assert done.org_slug == slug
      assert done.org_name == "Flaky Renamed"
      assert binding!(org_id).status == "active"
      assert self_serve_orgs_of(p) == [org_id]

      # The original key also lands on it.
      assert {:ok, %{org_id: ^org_id}} =
               create(p, %{name: "Flaky", slug: slug, idempotency_key: key})
    end

    test "a new key never resumes the creator's active org, only an unfinished one" do
      p = principal()
      name = "Acme #{uniq()}"
      slug = OrgSlug.slugify(name)

      assert {:ok, active} = create(p, %{name: name})
      assert active.org_slug == slug

      # An explicit slug of the creator's active org is taken, as for anyone.
      assert {:error, :slug_taken} = create(p, %{name: name, slug: slug})

      # The same name with a generated slug makes a second org.
      assert {:ok, second} = create(p, %{name: name})
      assert second.org_id != active.org_id
      assert second.org_slug != slug
      assert OrgSlug.validate(second.org_slug) == :ok
      assert Enum.sort(self_serve_orgs_of(p)) == Enum.sort([active.org_id, second.org_id])

      # An unfinished (provisioning) org under the same slug is resumed by a new key.
      unfinished_slug = "unfinished-#{uniq()}"
      StubComma.fail_with(:comma_subsystem_unavailable)

      assert {:error, :team_workspace_provisioning_failed} =
               create(p, %{name: "Unfinished", slug: unfinished_slug})

      assert [unfinished_id] = self_serve_orgs_of(p) -- [active.org_id, second.org_id]
      assert binding!(unfinished_id).status == "provisioning"

      StubComma.fail_with(nil)
      assert {:ok, resumed} = create(p, %{name: "Unfinished", slug: unfinished_slug})
      assert resumed.org_id == unfinished_id
      assert binding!(unfinished_id).status == "active"
      assert length(self_serve_orgs_of(p)) == 3
    end

    test "the per-owner limit counts self-serve orgs the user owns" do
      SystemsRuntime.put_env(:bridge_for_teams_core, :self_serve_max_orgs_per_owner, 1)
      p = principal()
      params = %{name: "Only One", idempotency_key: "idem-key-#{uniq()}"}

      assert {:ok, first} = create(p, params)

      assert {:error, :self_serve_org_limit_reached} =
               create(p, %{name: "Second", slug: "second-#{uniq()}"})

      assert {:ok, %{org_id: org_id}} = create(p, params)
      assert org_id == first.org_id
    end

    test "creation is rate limited per Comma user" do
      SystemsRuntime.put_env(:bridge_for_teams_core, :self_serve_create_rate_limit,
        burst: 1,
        rate: 0
      )

      p = principal()
      assert {:ok, _created} = create(p, %{name: "Burst"})
      assert {:error, :rate_limited} = create(p, %{name: "Burst Two"})
      assert {:ok, _created} = create(principal(), %{name: "Someone Else"})
    end

    test "guest, unverified, and inactive Comma accounts cannot create one" do
      for {overrides, reason} <- [
            {%{kind: "guest"}, :guest_not_allowed},
            {%{email: "x@guest.invalid"}, :unverified_email},
            {%{status: "deleted"}, :inactive_account}
          ] do
        p = principal(overrides)
        assert {:error, ^reason} = create(p, %{name: "Nope"})
        assert self_serve_orgs_of(p) == []
      end

      assert StubComma.provisions() == []
    end
  end

  describe "sole_owner_orgs_for_comma_user" do
    test "lists orgs whose only active owner is this Comma user until a second owner joins" do
      p = principal()
      {:ok, created} = create(p, %{name: "Solo Org"})

      assert {:ok, [%{org_id: org_id, org_name: "Solo Org", org_slug: slug}]} =
               SelfServeTeamWorkspace.sole_owner_orgs_for_comma_user(p.comma_user_id)

      assert org_id == created.org_id
      assert slug == created.org_slug

      {:ok, inactive} = Accounts.create_user(%{email: "inactive-#{uniq()}@acme.test"})
      inactive |> Ecto.Changeset.change(status: "disabled") |> Repo.update!()
      {:ok, _} = Memberships.put_org_member(org_id, inactive.id, "owner")

      assert {:ok, [%{org_id: ^org_id}]} =
               TeamWorkspaceBridge.sole_owner_orgs_for_comma_user(p.comma_user_id)

      {:ok, co_owner} = Accounts.create_user(%{email: "co-owner-#{uniq()}@acme.test"})
      {:ok, _} = Memberships.put_org_member(org_id, co_owner.id, "owner")

      assert {:ok, []} = SelfServeTeamWorkspace.sole_owner_orgs_for_comma_user(p.comma_user_id)
    end

    test "ignores orgs where the user is not an owner or the binding is not active" do
      p = principal()
      {:ok, created} = create(p, %{name: "Demoted Org"})
      binding = binding!(created.org_id)

      from(m in OrgMembership,
        where: m.org_id == ^created.org_id and m.user_id == ^binding.user_id
      )
      |> Repo.update_all(set: [role: "admin"])

      assert {:ok, []} = SelfServeTeamWorkspace.sole_owner_orgs_for_comma_user(p.comma_user_id)

      from(m in OrgMembership,
        where: m.org_id == ^created.org_id and m.user_id == ^binding.user_id
      )
      |> Repo.update_all(set: [role: "owner"])

      binding |> Ecto.Changeset.change(status: "suspended") |> Repo.update!()
      assert {:ok, []} = SelfServeTeamWorkspace.sole_owner_orgs_for_comma_user(p.comma_user_id)
    end
  end
end
