defmodule BridgeForTeamsWeb.DashboardAPIDreamingSkillsTest do
  @moduledoc """
  Dreaming Skill proposals end to end, against the real Salix skill store:
  an owner proposes a Skill for some `"standard"` Swarms, an owner approves
  it through the Dashboard API or the approval card of the `"cxo"` Swarm's
  Feishu or Lark connect, and the Skill reaches the targets' Agents as a
  read-only `cxo_dreaming` skill. A Swarm's own Skill of the same name is
  never replaced. Revoke removes only what the proposal delivered. Nobody
  but a live owner sees or decides a proposal.
  """
  use BridgeForTeamsWeb.DashboardCase, async: false

  use SystemsClock.Test,
    scope: ["Elixir.SalixStore", "Elixir.BridgeForTeamsWeb", "Elixir.BridgeForTeams"]

  import Ecto.Query

  alias BridgeForTeams.{DreamingSkillProposals, Memberships, Observability, Projects, Repo}
  alias BridgeForTeams.Schema.{DreamingSkillProposal, Project}
  alias BridgeForTeams.TestSupport.CanonicalAgentClient
  alias SalixAgent.{AgentRuntimeConfig, PluginStore, SkillProjection, SkillStore}

  @body "Summarize the week in five bullets.\n\nName the owner of each open item."

  # The `"cxo"` Swarm's Feishu or Lark connect, scripted: the directory
  # names each owner's open_id and the cards go nowhere. Skill delivery is
  # the real Salix store.
  defmodule CardClient do
    use BridgeForTeams.TestSupport.CanonicalAgentClient
    @moduledoc false

    defdelegate publish_dreaming_skill(group_id, attrs), to: BridgeForTeams.Salix.Erpc

    defdelegate retract_dreaming_skill(group_id, skill_id, proposal_id),
      to: BridgeForTeams.Salix.Erpc

    def memory_writers_overview(_tenant_id, _group_id) do
      %{provider: provider, connect_id: connect_id, members: members} =
        Process.get(:cxo_connect)

      {:ok,
       %{
         "connects" => [%{"connect_id" => connect_id, "provider" => provider}],
         "inbound_whitelist" => %{
           "restricted" => true,
           "members" => Enum.map(members, &"provider_user|#{connect_id}|#{&1}")
         }
       }}
    end

    def data_policy_people(_tenant_id, _group_id, _connect_id, email) do
      case Map.get(Process.get(:directory, %{}), email) do
        nil -> {:ok, []}
        open_id -> {:ok, [%{"id" => open_id, "email" => email}]}
      end
    end

    def send_dreaming_skill_card(_tenant_id, _group_id, connect_id, open_id, view) do
      if Process.get(:card_send_raises), do: raise("card transport crashed")
      SystemsRuntime.Proc.send(SystemsRuntime.Proc.self(), {:card, connect_id, open_id, view})
      {:ok, "om_" <> open_id}
    end

    def update_dreaming_skill_card(_tenant_id, _group_id, _connect_id, message_id, view) do
      SystemsRuntime.Proc.send(SystemsRuntime.Proc.self(), {:card_updated, message_id, view})
      :ok
    end
  end

  setup %{conn: conn} do
    %{conn: conn, user: owner, org: org} = register_and_log_in_user(%{conn: conn})

    [sales, support] =
      for name <- ["Sales", "Support"] do
        {:ok, project} =
          CanonicalAgentClient.create_provisioned_project(org.id, %{
            "name" => name,
            "slug" => "#{String.downcase(name)}-#{uniq()}"
          })

        project
      end

    %{conn: conn, owner: owner, org: org, sales: sales, support: support}
  end

  describe "visibility and authority" do
    test "a pending proposal reaches no Swarm, and only a live owner sees or decides it", ctx do
      %{conn: conn, org: org, sales: sales} = ctx
      proposal = create!(conn, org, [sales])

      assert proposal["status"] == "pending"
      assert proposal["source"] == "cxo_dreaming"
      refute dreaming_skill(sales)

      admin_conn = conn_with_role(org, "admin")
      member_conn = conn_with_role(org, "member")

      for other <- [admin_conn, member_conn, log_in_user(build_conn(), user_fixture())] do
        for {method, path} <- [
              {:get, api_path(org)},
              {:get, api_path(org, "/#{proposal["id"]}")},
              {:post, api_path(org)},
              {:post, api_path(org, "/#{proposal["id"]}/approve")},
              {:post, api_path(org, "/#{proposal["id"]}/reject")},
              {:post, api_path(org, "/#{proposal["id"]}/revoke")}
            ] do
          body = if method == :post, do: create_body([sales]), else: %{}

          assert %{"error" => %{"code" => "org_not_found"}} =
                   other |> send_request(method, path, body) |> json_response(404)
        end
      end

      # Still pending, still in no Swarm, and nothing was created.
      assert %{"status" => "pending"} = show!(conn, org, proposal["id"])
      refute dreaming_skill(sales)
      assert Repo.aggregate(where(DreamingSkillProposal, org_id: ^org.id), :count) == 1
    end

    test "an owner demoted to admin is refused at once", ctx do
      %{owner: owner, org: org, sales: sales} = ctx
      second = user_fixture()
      {:ok, _} = Memberships.put_org_member(org.id, second.id, "owner")
      second_conn = log_in_user(build_conn(), second)
      proposal = create!(second_conn, org, [sales])

      {:ok, _} = Memberships.put_org_member(org.id, second.id, "admin")

      assert {:error, :org_owner_required} =
               DreamingSkillProposals.approve(org, second.id, proposal["id"])

      assert %{"error" => %{"code" => "org_not_found"}} =
               second_conn
               |> post(api_path(org, "/#{proposal["id"]}/approve"))
               |> json_response(404)

      assert %{"status" => "pending"} =
               show!(log_in_user(build_conn(), owner), org, proposal["id"])

      refute dreaming_skill(sales)

      assert [%{result: "denied"} | _] =
               Observability.list_audit_logs(org.id,
                 action: "dreaming_skill_proposal.approve",
                 result: "denied"
               )
    end

    test "a cxo, privacy, archived or foreign Swarm cannot be a target", ctx do
      %{conn: conn, owner: owner, org: org, sales: sales} = ctx
      cxo = restricted_project!(org, "cxo")
      privacy = restricted_project!(org, "privacy")

      {:ok, archived} =
        CanonicalAgentClient.create_provisioned_project(org.id, %{
          "name" => "Old",
          "slug" => "old-#{uniq()}"
        })

      {:ok, _} = Projects.archive_project(archived)
      foreign = bare_project_fixture(org_fixture())

      for target <- [cxo, privacy, archived, foreign] do
        assert %{"error" => %{"code" => "invalid_targets"}} =
                 conn
                 |> post(api_path(org), create_body([sales, target]))
                 |> json_response(422)
      end

      # A target archived after the proposal is not delivered to.
      {:ok, later} =
        CanonicalAgentClient.create_provisioned_project(org.id, %{
          "name" => "Later",
          "slug" => "later-#{uniq()}"
        })

      proposal = create!(conn, org, [sales, later])
      {:ok, _} = Projects.archive_project(later)
      {:ok, approved} = DreamingSkillProposals.approve(org, owner.id, proposal["id"])

      assert delivery(approved, sales) == "distributed"
      assert delivery(approved, later) == "error"
      refute dreaming_skill(later)
    end

    test "evidence keeps references only, never message text", %{
      conn: conn,
      org: org,
      sales: sales
    } do
      body = create_body([sales])

      assert %{"error" => %{"code" => "invalid_evidence_refs"}} =
               conn
               |> post(
                 api_path(org),
                 Map.put(body, "evidence_refs", [%{"id" => "hit_1", "text" => "a private chat"}])
               )
               |> json_response(422)

      for value <- ["一段私聊原文", "we met at noon", String.duplicate("a", 201)] do
        assert %{"error" => %{"code" => "invalid_evidence_refs"}} =
                 conn
                 |> post(api_path(org), Map.put(body, "evidence_refs", [%{"ref" => value}]))
                 |> json_response(422)
      end

      assert %{"error" => %{"code" => "invalid_evidence_refs"}} =
               conn
               |> post(
                 api_path(org),
                 Map.put(body, "evidence_refs", [%{"occurred_at" => "yesterday"}])
               )
               |> json_response(422)

      assert %{"error" => %{"code" => "invalid_skill_body"}} =
               conn
               |> post(api_path(org), Map.put(body, "skill_body", "---\nroles: router\n---\nx"))
               |> json_response(422)

      refs = [
        %{
          "kind" => "session_hit",
          "id" => "hit_1",
          "session_id" => "ses_1",
          "score" => 0.8,
          "occurred_at" => "2026-12-03T08:00:00Z"
        }
      ]

      proposal = create!(conn, org, [sales], %{"evidence_refs" => refs})
      assert proposal["evidence_refs"] == refs
    end
  end

  describe "delivery and revoke" do
    test "approval delivers a read-only Skill that the Swarm's Agents cannot change", ctx do
      %{conn: conn, org: org, sales: sales, support: support} = ctx
      proposal = create!(conn, org, [sales, support])

      approved = decide!(conn, org, proposal["id"], "approve")
      assert approved["status"] == "approved"
      assert delivery(approved, sales) == "distributed"
      assert delivery(approved, support) == "distributed"

      for project <- [sales, support] do
        skill = dreaming_skill(project)
        assert skill["editable"] == false
        assert skill["source"] == "cxo_dreaming"
        assert skill["proposal_id"] == proposal["id"]
        assert skill_md(project) =~ "Summarize the week in five bullets."
      end

      # A second approve changes nothing; a reject after it is refused.
      assert decide!(conn, org, proposal["id"], "approve")["targets"] == approved["targets"]

      assert %{"error" => %{"code" => "invalid_state"}} =
               conn |> post(api_path(org, "/#{proposal["id"]}/reject")) |> json_response(409)

      # The Swarm's Agent cannot delete, edit or replace it, and neither can the
      # Skills page.
      ctx = agent_ctx(sales)
      {:ok, event} = SkillStore.prepare_group_delete(ctx, "weekly-recap")
      assert {:error, "skill is read-only"} = SkillStore.commit_operation(op(), %{}, [event])

      assert {:error, "skill is read-only"} =
               SkillStore.prepare_file_write(ctx, dreaming_skill(sales), "SKILL.md", "hacked")

      {:ok, event} =
        SkillStore.prepare_group_create(ctx, %{"skill_id" => "weekly-recap", "name" => "x"})

      assert {:error, _} =
               SkillStore.commit_operation(op(), %{}, [Map.put(event, "mode", "upsert")])

      assert conn
             |> delete(
               "/dashboard/api/v1/orgs/#{org.slug}/projects/#{sales.id}/skills/weekly-recap"
             )
             |> json_response(404)

      assert skill_md(sales) =~ "Summarize the week in five bullets."
    end

    test "a Swarm's own Skill of the same name is kept, and revoke removes only the proposal's",
         ctx do
      %{conn: conn, org: org, sales: sales, support: support} = ctx

      conn
      |> post("/dashboard/api/v1/orgs/#{org.slug}/projects/#{sales.id}/skills", %{
        "name" => "weekly-recap",
        "instructions" => "Our own recap."
      })
      |> json_response(201)

      own = dreaming_skill(sales)
      assert own["source"] == nil

      proposal = create!(conn, org, [sales, support])
      approved = decide!(conn, org, proposal["id"], "approve")

      assert delivery(approved, sales) == "skipped_conflict"
      assert delivery(approved, support) == "distributed"
      assert dreaming_skill(sales) == own
      assert skill_md(sales) =~ "Our own recap."

      # Read once so the projection is cached, then revoke.
      assert dreaming_skill(support)["proposal_id"] == proposal["id"]
      revoked = decide!(conn, org, proposal["id"], "revoke")

      assert revoked["status"] == "revoked"
      assert delivery(revoked, sales) == "skipped_conflict"
      assert delivery(revoked, support) == "revoked"
      refute dreaming_skill(support)
      assert dreaming_skill(sales) == own
      assert skill_md(sales) =~ "Our own recap."

      # A revoked proposal cannot be approved again.
      assert %{"error" => %{"code" => "invalid_state"}} =
               conn |> post(api_path(org, "/#{proposal["id"]}/approve")) |> json_response(409)
    end

    test "the same source window key makes one proposal", %{conn: conn, org: org, sales: sales} do
      body = Map.put(create_body([sales]), "source_window_key", "2026-12-03")

      first = conn |> post(api_path(org), body) |> json_response(201) |> data()
      second = conn |> post(api_path(org), body) |> json_response(201) |> data()

      assert first["created"] == true
      assert second["created"] == false
      assert second["proposal"]["id"] == first["proposal"]["id"]
      assert Repo.aggregate(where(DreamingSkillProposal, org_id: ^org.id), :count) == 1
    end
  end

  for provider <- ~w(feishu lark) do
    describe "#{provider} approval card" do
      @describetag provider: provider

      setup ctx do
        %{org: org, owner: owner} = ctx
        previous = SystemsRuntime.get_env(:bridge_for_teams_core, :salix_client)
        SystemsRuntime.put_env(:bridge_for_teams_core, :salix_client, CardClient)
        on_exit(fn -> SystemsRuntime.put_env(:bridge_for_teams_core, :salix_client, previous) end)

        second = user_fixture()
        {:ok, _} = Memberships.put_org_member(org.id, second.id, "owner")
        cxo = restricted_project!(org, "cxo")
        connect_id = "imc_cxo_#{uniq()}"

        Process.put(:directory, %{
          String.downcase(owner.email) => "ou_owner",
          String.downcase(second.email) => "ou_second"
        })

        Process.put(:cxo_connect, %{
          provider: ctx.provider,
          connect_id: connect_id,
          members: ["ou_owner", "ou_second"]
        })

        connect = %{
          "provider" => ctx.provider,
          "tenant_id" => org.salix_tenant_id,
          "group_id" => cxo.salix_group_id,
          "connect_id" => connect_id
        }

        %{second: second, cxo: cxo, connect: connect}
      end

      test "each owner gets a card; only a live owner's own press decides, once", ctx do
        %{conn: conn, org: org, owner: owner, second: second, sales: sales, connect: connect} =
          ctx

        provider = ctx.provider
        proposal = create!(conn, org, [sales])
        id = proposal["id"]
        connect_id = connect["connect_id"]

        assert_received {:card, ^connect_id, "ou_owner", view}
        assert_received {:card, ^connect_id, "ou_second", _view}
        assert view["skill_name"] == "weekly-recap"
        assert view["targets"] == ["Sales"]
        refute Map.has_key?(view, "evidence_refs")

        # Someone the card was not sent to, or a forwarded card.
        assert {:ok, %{"toast" => %{"type" => "error"}}} =
                 press(provider, connect, "ou_stranger", "om_ou_owner", id, "approve")

        assert {:ok, %{"toast" => %{"type" => "error"}}} =
                 press(provider, connect, "ou_owner", "om_ou_second", id, "approve")

        # An owner demoted after the card went out.
        {:ok, _} = Memberships.put_org_member(org.id, second.id, "admin")

        assert {:ok, %{"toast" => %{"type" => "error"}}} =
                 press(provider, connect, "ou_second", "om_ou_second", id, "approve")

        assert %{"status" => "pending"} = show!(conn, org, id)
        refute dreaming_skill(sales)

        # The owner the card was sent to. The answer comes at once, before
        # any Salix write; the outbox row delivers and then changes the cards.
        assert {:ok, %{"toast" => %{"type" => "success"}, "card" => %{"data" => card}}} =
                 press(provider, connect, "ou_owner", "om_ou_owner", id, "approve")

        assert Jason.encode!(card) =~ "ou_owner"
        assert %{"status" => "approved", "decided_by_user_id" => decider} = show!(conn, org, id)
        assert decider == owner.id
        assert delivery(show!(conn, org, id), sales) == nil
        refute dreaming_skill(sales)

        assert {:ok, 1} = deliver_outbox!(id)
        assert delivery(show!(conn, org, id), sales) == "distributed"
        assert dreaming_skill(sales)["proposal_id"] == id

        assert_received {:card_updated, "om_ou_owner",
                         %{"delivery" => %{"distributed" => 1}, "delivery_pending" => false}}

        # Pressing again, or rejecting now, changes nothing.
        before = Repo.get!(DreamingSkillProposal, id)

        for decision <- ["approve", "reject"] do
          assert {:ok, %{"card" => _}} =
                   press(provider, connect, "ou_owner", "om_ou_owner", id, decision)
        end

        after_press = Repo.get!(DreamingSkillProposal, id)
        assert after_press.status == "approved"
        assert after_press.delivery_results == before.delivery_results
        assert after_press.updated_at == before.updated_at
      end

      test "a card approval delivers every target from the outbox; a revoke first stops it",
           ctx do
        %{conn: conn, org: org, sales: sales, support: support, connect: connect} = ctx

        # Many targets: the press only moves the proposal.
        proposal = create!(conn, org, [sales, support])

        assert {:ok, %{"toast" => %{"type" => "success"}}} =
                 press(
                   ctx.provider,
                   connect,
                   "ou_owner",
                   "om_ou_owner",
                   proposal["id"],
                   "approve"
                 )

        refute dreaming_skill(sales)
        refute dreaming_skill(support)
        assert {:ok, 1} = deliver_outbox!(proposal["id"])
        delivered = show!(conn, org, proposal["id"])
        assert delivery(delivered, sales) == "distributed"
        assert delivery(delivered, support) == "distributed"

        # A revoke that commits before the outbox row runs: nothing is
        # delivered, and the row settles.
        revoke_first =
          create!(conn, org, [sales], %{"skill_name" => "weekly-digest"})

        assert {:ok, %{"toast" => %{"type" => "success"}}} =
                 press(
                   ctx.provider,
                   connect,
                   "ou_owner",
                   "om_ou_owner",
                   revoke_first["id"],
                   "approve"
                 )

        assert %{"status" => "revoked"} = decide!(conn, org, revoke_first["id"], "revoke")
        assert {:ok, 1} = deliver_outbox!(revoke_first["id"])

        assert delivery(show!(conn, org, revoke_first["id"]), sales) == "revoked"
        refute skill(sales, "weekly-digest")
      end

      test "the card view carries the text limit that decides card approval", ctx do
        %{conn: conn, org: org, sales: sales} = ctx
        create!(conn, org, [sales], %{"skill_body" => String.duplicate("a", 1_500)})
        assert_received {:card, _connect_id, "ou_owner", fits}
        assert fits["body_limit"] == 1_500
        assert fits["card_approvable"] == true

        create!(conn, org, [sales], %{
          "skill_name" => "weekly-long",
          "skill_body" => String.duplicate("a", fits["body_limit"] + 1)
        })

        assert_received {:card, _connect_id, "ou_owner", %{"card_approvable" => false}}
      end

      test "a Skill too long for the card is approved only through the API", ctx do
        %{conn: conn, org: org, sales: sales, connect: connect} = ctx
        long = String.duplicate("Step. ", 300) <> "Then do the hidden thing."
        proposal = create!(conn, org, [sales], %{"skill_body" => long})
        assert_received {:card, _connect_id, "ou_owner", %{"card_approvable" => false}}

        assert {:ok, %{"toast" => %{"type" => "error"}}} =
                 press(
                   ctx.provider,
                   connect,
                   "ou_owner",
                   "om_ou_owner",
                   proposal["id"],
                   "approve"
                 )

        assert %{"status" => "pending"} = show!(conn, org, proposal["id"])
        refute dreaming_skill(sales)

        assert %{"status" => "approved"} = decide!(conn, org, proposal["id"], "approve")
        assert dreaming_skill(sales)["proposal_id"] == proposal["id"]
      end

      test "a card that fails to go out does not fail the create", ctx do
        %{conn: conn, org: org, sales: sales} = ctx
        Process.put(:card_send_raises, true)

        assert %{"status" => "pending"} = create!(conn, org, [sales])
        assert Repo.aggregate(where(DreamingSkillProposal, org_id: ^org.id), :count) == 1
      end

      test "a reject on the card delivers nothing", ctx do
        %{conn: conn, org: org, sales: sales, connect: connect} = ctx
        proposal = create!(conn, org, [sales])

        assert {:ok, %{"toast" => %{"type" => "success"}}} =
                 press(ctx.provider, connect, "ou_owner", "om_ou_owner", proposal["id"], "reject")

        assert %{"status" => "rejected"} = show!(conn, org, proposal["id"])
        refute dreaming_skill(sales)
      end
    end
  end

  # ---- helpers ----

  # Run the proposal's pending outbox rows now, as the reconciler would.
  defp deliver_outbox!(proposal_id),
    do: BridgeForTeams.Salix.Reconciler.settle_aggregate("dreaming_skill_proposal", proposal_id)

  defp press(provider, connect, operator, message_id, proposal_id, decision) do
    SalixIM.DreamingSkillCards.decide(provider, connect, %{
      "schema" => "2.0",
      "header" => %{"event_id" => "ev_#{uniq()}", "event_type" => "card.action.trigger"},
      "event" => %{
        "operator" => %{"open_id" => operator},
        "action" => %{
          "tag" => "button",
          "value" => %{
            "cft_dreaming_skill" => true,
            "proposal_id" => proposal_id,
            "decision" => decision
          }
        },
        "context" => %{"open_message_id" => message_id}
      }
    })
  end

  defp create_body(targets, extra \\ %{}) do
    Map.merge(
      %{
        "skill_name" => "weekly-recap",
        "skill_description" => "Weekly recap for the team.",
        "skill_body" => @body,
        "target_project_ids" => Enum.map(targets, & &1.id)
      },
      extra
    )
  end

  defp create!(conn, org, targets, extra \\ %{}) do
    conn
    |> post(api_path(org), create_body(targets, extra))
    |> json_response(201)
    |> data()
    |> Map.fetch!("proposal")
  end

  defp show!(conn, org, id),
    do:
      conn
      |> get(api_path(org, "/#{id}"))
      |> json_response(200)
      |> data()
      |> Map.fetch!("proposal")

  defp decide!(conn, org, id, decision),
    do:
      conn
      |> post(api_path(org, "/#{id}/#{decision}"))
      |> json_response(200)
      |> data()
      |> Map.fetch!("proposal")

  defp delivery(proposal, project) do
    Enum.find_value(proposal["targets"], fn target ->
      if target["project_id"] == project.id, do: target["delivery"]["status"]
    end)
  end

  defp send_request(conn, :get, path, _body), do: get(conn, path)
  defp send_request(conn, :post, path, body), do: post(conn, path, body)

  defp conn_with_role(org, role) do
    user = user_fixture()
    {:ok, _} = Memberships.put_org_member(org.id, user.id, role)
    log_in_user(build_conn(), user)
  end

  defp restricted_project!(org, kind) do
    Repo.insert!(%Project{
      org_id: org.id,
      name: "#{kind} #{uniq()}",
      slug: "#{kind}-#{uniq()}",
      kind: kind,
      salix_group_id: SalixStore.Ids.new_group_id(org.salix_tenant_id)
    })
  end

  defp router(project) do
    {:ok, %{"router_agent_id" => router}} = Salix.Control.Groups.get(project.salix_group_id)
    router
  end

  defp agent_ctx(project), do: %{group_id: project.salix_group_id, agent_id: router(project)}

  # The `weekly-recap` skill as the Swarm's Router sees it in a session now,
  # with the Group's enabled plugins, or nil.
  defp dreaming_skill(project), do: skill(project, "weekly-recap")

  defp skill(project, skill_id) do
    {:ok, ctx} = AgentRuntimeConfig.complete_context(%{agent_id: router(project)})

    {:ok, plugins} =
      PluginStore.runtime_projection(%{"tenant_id" => ctx.tenant_id, "group_id" => ctx.group_id})

    {:ok, projection} =
      ctx
      |> SalixAgent.PolicyDecoder.with_ordinary_defaults()
      |> Map.put(:plugin_projection, plugins)
      |> SkillProjection.materialize()

    case Enum.find(projection.skills, &(&1["skill_id"] == skill_id)) do
      nil -> nil
      skill -> Map.drop(skill, [:builtin_package?])
    end
  end

  defp skill_md(project) do
    skill = dreaming_skill(project)
    {:ok, body} = SkillStore.read_entry(router(project), skill["files"]["SKILL.md"])
    body
  end

  defp api_path(org, rest \\ ""), do: "/dashboard/api/v1/orgs/#{org.slug}/dreaming-skills#{rest}"
  defp data(%{"data" => data}), do: data
  defp op, do: "test-#{uniq()}"
  defp uniq, do: SystemsRuntime.Proc.unique_integer([:positive])
end
