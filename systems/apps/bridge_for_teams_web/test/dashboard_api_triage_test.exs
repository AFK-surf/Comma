defmodule BridgeForTeamsWeb.DashboardAPITriageTest do
  @moduledoc """
  The triage Knowledge API behind `/orgs/:org/triage/knowledge`. Owners and admins only.
  """
  use BridgeForTeamsWeb.DashboardCase, async: false

  alias BridgeForTeams.{Agents, Memberships}
  alias BridgeForTeams.TestSupport.KnowledgeFixtures
  alias BridgeForTeams.Salix.ReadCache

  defmodule Stub do
    @moduledoc "Scripted Salix responses plus a log of the calls that crossed the seam."
    use Agent

    def start_link(responses),
      do: Agent.start_link(fn -> %{responses: responses, calls: []} end, name: __MODULE__)

    def call(key, default) do
      Agent.get_and_update(__MODULE__, fn state ->
        {Map.get(state.responses, key, default), %{state | calls: [key | state.calls]}}
      end)
    end

    def calls, do: Agent.get(__MODULE__, &Enum.reverse(&1.calls))
  end

  defmodule TriageClient do
    @moduledoc """
    Overrides the Knowledge reads; every other `Client` callback goes to the
    real Erpc client, so org, project and Agent reads keep working.
    """
    alias BridgeForTeamsWeb.DashboardAPITriageTest.Stub

    @overridden [
      triage_knowledge_context: 4,
      list_project_knowledge_uses: 2,
      page_group_agents: 3
    ]

    for {name, arity} <- BridgeForTeams.Salix.Client.behaviour_info(:callbacks),
        {name, arity} not in @overridden do
      args = Macro.generate_arguments(arity, __MODULE__)

      def unquote(name)(unquote_splicing(args)),
        do: apply(BridgeForTeams.Salix.Erpc, unquote(name), unquote(args))
    end

    def page_group_agents(tenant_id, group_id, opts) do
      _ = Stub.call({:roster_page, group_id}, :recorded)
      BridgeForTeams.Salix.Erpc.page_group_agents(tenant_id, group_id, opts)
    end

    def triage_knowledge_context(_project_id, _group_id, _agent_id, _opts),
      do: Stub.call(:triage_knowledge, {:ok, %{items: [], complete: true}})

    def list_project_knowledge_uses(agent_id, _opts),
      do:
        Stub.call(
          {:knowledge_uses, agent_id},
          {:ok,
           %{
             "uses" => [],
             "complete" => true,
             "history_truncated" => false,
             "sessions_scanned" => 0
           }}
        )
  end

  setup %{conn: conn} do
    SalixAgent.TestSupport.configure_platform_models!()
    %{conn: conn, org: org, user: user} = register_and_log_in_user(%{conn: conn})

    {:ok, project} =
      BridgeForTeams.TestSupport.CanonicalAgentClient.create_provisioned_project(org.id, %{
        "name" => "Bridge",
        "slug" => "bridge-#{unique()}"
      })

    router = Enum.find(Agents.list_agents(project.id), &(&1.role == "router"))
    Process.put(:default_inbound_agent_id, router.salix_agent_id)
    if :ets.whereis(ReadCache) != :undefined, do: :ets.delete_all_objects(ReadCache)
    %{conn: conn, org: org, user: user, project: project, router: router}
  end

  describe "access" do
    test "only owners and admins reach triage knowledge; members get the non-member 404",
         %{conn: conn, org: org, router: router} do
      use_stub(%{})

      assert %{"status" => "ok"} =
               conn
               |> get(triage_path(org, "/knowledge", agent: router.id))
               |> json_response(200)
               |> data()

      member = user_fixture(email: "triage-member-#{unique()}@example.com")
      {:ok, _} = Memberships.put_org_member(org.id, member.id, "member")
      member_conn = log_in_user(build_conn(), member)

      assert %{"error" => %{"code" => "org_not_found"}} =
               member_conn
               |> get(triage_path(org, "/knowledge", agent: router.id))
               |> json_response(404)

      assert %{"error" => %{"code" => "agent_not_found"}} =
               conn
               |> get(triage_path(org, "/knowledge", agent: SystemsRuntime.Proc.uuid()))
               |> json_response(404)
    end
  end

  describe "Knowledge" do
    test "people, projects and decisions keep their sources and accepted Agent use",
         %{conn: conn, org: org, user: user, project: project, router: router} do
      {:ok, _} = Memberships.put_project_member(project.id, user.id, "user")

      fact =
        seed_assertion(
          project,
          user,
          "fact",
          "Dana owns the launch checklist",
          "s3://receipt-fact"
        )

      seed_assertion(project, user, "decision", "Ship on Friday", "s3://receipt-decision")

      use_stub(%{
        {:knowledge_uses, router.salix_agent_id} =>
          {:ok,
           %{
             "uses" =>
               for(
                 session <- ["ses-first", "ses-second"],
                 do: %{
                   "session_id" => session,
                   "retrieval_id" => "ret-shared",
                   "assistant_message_id" => "msg-#{session}",
                   "assistant_excerpt" => "I routed the launch checklist to Dana.",
                   "used_at" => 1_700_000_000,
                   "assertions" => [%{"id" => fact.id}]
                 }
               ),
             "complete" => true,
             "history_truncated" => false,
             "sessions_scanned" => 2
           }},
        :triage_knowledge =>
          {:ok,
           %{
             items: [
               %{
                 context_ref: "triage-active-decision",
                 kind: "decision",
                 state: :active,
                 subject: "Rollout owner",
                 value: "Peng owns the staging rollout",
                 confidence: "explicit",
                 source_count: 2,
                 inserted_at_ms: 1,
                 updated_at_ms: 2
               },
               %{
                 context_ref: "triage-active-fact",
                 kind: "project_fact",
                 state: :active,
                 subject: "Staging region",
                 value: "Staging runs in us-west1",
                 confidence: "inferred",
                 source_count: 1,
                 inserted_at_ms: 3,
                 updated_at_ms: 4
               },
               %{
                 context_ref: "triage-active-follow-up",
                 kind: "follow_up",
                 state: :active,
                 subject: "Launch review",
                 value: "Check the launch checklist with Dana",
                 confidence: nil,
                 source_count: 1,
                 next_check_at_ms: 1_700_000_500_000,
                 inserted_at_ms: 5,
                 updated_at_ms: 6
               }
             ],
             complete: true
           }}
      })

      data =
        conn
        |> get(triage_path(org, "/knowledge", agent: router.id))
        |> json_response(200)
        |> data()

      assert %{"status" => "ok", "usage" => "available", "retained_status" => "available"} = data
      assertions = Map.new(data["assertions"], &{&1["content"], &1})

      assert %{
               "kind" => "fact",
               "source" => %{"type" => "slack_receipt", "ref" => "s3://receipt-fact"},
               "uses" => uses
             } = assertions["Dana owns the launch checklist"]

      assert uses |> Enum.map(& &1["session_id"]) |> Enum.sort() == ["ses-first", "ses-second"]
      assert assertions["Ship on Friday"]["kind"] == "decision"
      assert [%{"id" => user_id, "role" => "user"}] = data["members"]
      assert user_id == user.id

      assert [
               %{
                 "id" => "triage-active-decision",
                 "kind" => "decision",
                 "source_kind" => "decision",
                 "name" => "Rollout owner",
                 "next_check_at_ms" => nil
               },
               %{
                 "id" => "triage-active-fact",
                 "kind" => "context",
                 "source_kind" => "project_fact",
                 "next_check_at_ms" => nil
               },
               %{
                 "id" => "triage-active-follow-up",
                 "kind" => "context",
                 "source_kind" => "follow_up",
                 "content" => "Check the launch checklist with Dana",
                 "next_check_at_ms" => 1_700_000_500_000
               }
             ] =
               data["retained"]

      assert data["imported"]["status"] in ["off", "ok"]
    end

    test "unavailable evidence is reported, and another project's knowledge never leaks",
         %{conn: conn, org: org, user: user, project: project, router: router} do
      seed_assertion(project, user, "fact", "Bridge-only knowledge", "s3://receipt-bridge")

      {:ok, other} =
        BridgeForTeams.TestSupport.CanonicalAgentClient.create_provisioned_project(org.id, %{
          "name" => "Atlas",
          "slug" => "atlas-#{unique()}"
        })

      other_router = Enum.find(Agents.list_agents(other.id), &(&1.role == "router"))
      seed_assertion(other, user, "fact", "Atlas-only knowledge", "s3://receipt-atlas")

      use_stub(%{
        {:knowledge_uses, router.salix_agent_id} => {:error, :unavailable},
        :triage_knowledge => {:error, :unavailable}
      })

      data =
        conn
        |> get(triage_path(org, "/knowledge", agent: router.id))
        |> json_response(200)
        |> data()

      assert %{"usage" => "unavailable", "retained_status" => "unavailable"} = data
      assert Enum.map(data["assertions"], & &1["content"]) == ["Bridge-only knowledge"]

      other_data =
        conn
        |> get(triage_path(org, "/knowledge", agent: other_router.id))
        |> json_response(200)
        |> data()

      assert Enum.map(other_data["assertions"], & &1["content"]) == ["Atlas-only knowledge"]
    end
  end

  defp triage_path(org, rest, params) do
    query = if params == [], do: "", else: "?" <> URI.encode_query(params)
    "/dashboard/api/v1/orgs/#{org.slug}/triage#{rest}#{query}"
  end

  defp data(%{"data" => data}), do: data
  defp unique, do: SystemsRuntime.Proc.unique_integer([:positive])

  defp use_stub(responses) do
    start_supervised!({Stub, responses})
    previous = SystemsRuntime.get_env(:bridge_for_teams_core, :salix_client)
    SystemsRuntime.put_env(:bridge_for_teams_core, :salix_client, TriageClient)
    on_exit(fn -> restore(:bridge_for_teams_core, :salix_client, previous) end)
    if :ets.whereis(ReadCache) != :undefined, do: :ets.delete_all_objects(ReadCache)
    :ok
  end

  defp restore(app, key, nil), do: SystemsRuntime.delete_env(app, key)
  defp restore(app, key, value), do: SystemsRuntime.put_env(app, key, value)

  defp seed_assertion(project, user, kind, content, ref) do
    source = %{type: "slack_receipt", ref: ref, observed_at: SystemsClock.utc_now()}
    _ = KnowledgeFixtures.register_alias(project.id, {:person, user.id}, user.name, source)
    _ = KnowledgeFixtures.register_alias(project.id, {:project, project.id}, project.name, source)

    {:ok, assertion} =
      KnowledgeFixtures.append_assertion(
        project.id,
        kind,
        content,
        [{:person, user.id}, {:project, project.id}],
        source
      )

    assertion
  end
end
