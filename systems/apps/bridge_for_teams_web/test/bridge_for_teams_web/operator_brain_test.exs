defmodule BridgeForTeamsWeb.OperatorBrainTest do
  @moduledoc """
  What a Swarm admin sees and corrects of an AI colleague at work, through
  the dashboard API against the in-process Salix: the data sources its role
  is recommended, what it learned (its memory, who owns what, its own
  playbooks), corrections of its plan and memory documents, and a playbook
  changed in place. Only the Swarm's admins read or change any of it.
  """
  use BridgeForTeamsWeb.DashboardCase, async: false

  alias BridgeForTeams.{Memberships, Observability, Operators, Projects, Repo}
  alias BridgeForTeams.Salix.{Erpc, Reconciler}
  alias BridgeForTeams.Schema.Project

  # Real Salix, except that the Router writes its own line into a document
  # just before any write of it from the badge.
  defmodule RouterWritesFirst do
    @moduledoc false
    for {name, arity} <- Erpc.__info__(:functions),
        {name, arity} not in [{:write_agent_file, 3}, {:replace_agent_file, 4}] do
      args = Macro.generate_arguments(arity, __MODULE__)
      def unquote(name)(unquote_splicing(args)), do: Erpc.unquote(name)(unquote_splicing(args))
    end

    defp router_writes(agent_id, path) do
      if :persistent_term.get({__MODULE__, :doc}, nil) == {agent_id, path},
        do: {:ok, _} = Erpc.write_agent_file(agent_id, path, "- one\n- the Router's")
    end

    def write_agent_file(agent_id, path, body) do
      router_writes(agent_id, path)
      Erpc.write_agent_file(agent_id, path, body)
    end

    def replace_agent_file(agent_id, path, body, base) do
      router_writes(agent_id, path)
      apply(Erpc, :replace_agent_file, [agent_id, path, body, base])
    end
  end

  # A Salix release from before `replace_if_hash/5`: its write takes no
  # hash condition.
  defmodule OlderWorkspace do
    @moduledoc false
    def write(agent_id, path, body, opts),
      do: SalixAgent.Workspace.write(agent_id, path, body, Keyword.delete(opts, :if_match_hash))
  end

  # Real Salix, except that no skill body can be read now.
  defmodule UnreadableSkills do
    @moduledoc false
    for {name, arity} <- Erpc.__info__(:functions), {name, arity} != {:list_agent_skills, 2} do
      args = Macro.generate_arguments(arity, __MODULE__)
      def unquote(name)(unquote_splicing(args)), do: Erpc.unquote(name)(unquote_splicing(args))
    end

    def list_agent_skills(agent_id, tenant_id) do
      with {:ok, %{"skills" => skills} = catalog} <- Erpc.list_agent_skills(agent_id, tenant_id) do
        {:ok, %{catalog | "skills" => Enum.map(skills, &Map.put(&1, "content", nil))}}
      end
    end
  end

  setup %{conn: conn} do
    SalixStore.S3.Fake.reset()
    %{conn: conn, user: owner, org: org} = register_and_log_in_user(%{conn: conn})
    drain_all()

    bystander = user_fixture()
    {:ok, _} = Memberships.put_org_member(org.id, bystander.id, "member")

    %{
      conn: conn,
      owner: owner,
      org: org,
      bystander: bystander,
      bystander_conn: log_in_user(build_conn(), bystander)
    }
  end

  test "the hire form and the badge recommend only the role's data sources the catalog has",
       ctx do
    %{conn: conn, org: org} = ctx

    %{"plugins" => plugins, "recommended_plugins" => recommended} =
      conn |> get(api(org, "/operators/hire-options")) |> json_response(200) |> data()

    catalog = Enum.map(plugins, & &1["plugin_id"])
    support = recommended["customer_support"]

    assert support != []
    assert Enum.all?(support, &(&1 in catalog))
    assert recommended["custom"] == []
    assert Operators.recommended_plugins("customer_support", ["linear", "absent"]) == ["linear"]

    # Picked at the hire: enabled, with no account connected yet.
    project = hire!(conn, org, "customer_support", %{"plugin_ids" => ["stripe", "hubspot"]})

    %{"plugins" => %{"status" => "ok", "enabled" => enabled, "recommended" => items}} =
      badge(conn, org, project)

    on = MapSet.new(enabled, & &1["plugin_id"])
    assert Enum.map(items, & &1["plugin_id"]) == support

    for item <- items do
      assert item["enabled"] == MapSet.member?(on, item["plugin_id"]), item["plugin_id"]
      assert is_binary(item["name"])
    end

    state = Map.new(items, &{&1["plugin_id"], {&1["enabled"], &1["state"]}})
    # Enabled is not connected: its OAuth and MCP server still wait.
    assert state["stripe"] == {true, "needs_setup"}
    # Kept by Composio, which is not read here: neither connected nor not.
    assert state["hubspot"] == {true, "external"}
    assert state["linear"] == {false, "off"}
  end

  test "only a Swarm admin reads what a colleague at work learned, and corrects it", ctx do
    %{conn: conn, org: org, bystander: bystander, bystander_conn: bystander_conn} = ctx
    project = hire!(conn, org, "customer_support")
    [memory_doc, people_doc] = Operators.memory_docs()
    rule = "Refunds over 500 need a second review."
    {:ok, _} = Erpc.write_agent_file(router_id(project), memory_doc, rule)

    {:ok, _} =
      Erpc.create_agent_skill(router_id(project), org.salix_tenant_id, %{
        "skill_id" => "refund-triage",
        "name" => "Refund triage",
        "description" => "Triage refunds",
        "content" => "Ask finance first."
      })

    assert %{
             "brain" => %{
               "status" => "ok",
               "memory" => %{"status" => "ready", "content" => ^rule, "revision" => revision},
               "people" => %{"status" => "pending", "revision" => nil},
               "skills" => %{"status" => "ok", "items" => [%{"skill_id" => "refund-triage"}]}
             }
           } = badge(conn, org, project)

    refute Map.has_key?(badge(conn, org, project), "handover")

    {:ok, _} = Memberships.put_project_member(project.id, bystander.id, "user")
    seen = badge(bystander_conn, org, project)
    assert seen["brain"] == %{"status" => "forbidden"}
    refute Jason.encode!(seen) =~ rule

    correction = rule <> "\n- 2026-12-14: VIP customers go to Lin first."

    assert %{"error" => %{"code" => "forbidden"}} =
             bystander_conn
             |> put(doc_path(org, project, "memory"), body(correction, revision))
             |> json_response(403)

    assert file(project, memory_doc) == rule

    # A path, a document outside the list, or no base revision is refused.
    for doc <- ["..%2FOPERATOR.md", "operator", "reports"] do
      assert %{"error" => %{"code" => "operator_doc_not_found"}} =
               conn |> put(doc_path(org, project, doc), body("x", nil)) |> json_response(404)
    end

    assert conn
           |> put(doc_path(org, project, "memory"), %{"content" => correction})
           |> json_response(422)

    assert %{"error" => %{"code" => "operator_doc_too_large"}} =
             conn
             |> put(
               doc_path(org, project, "memory"),
               body(String.duplicate("a", 65_537), revision)
             )
             |> json_response(422)

    assert {:error, {:invalid, "content"}} =
             Operators.update_doc(org, project, ctx.owner, "memory", <<0xFF>>, revision)

    assert %{"doc" => %{"status" => "ready", "content" => ^correction}} =
             conn
             |> put(doc_path(org, project, "memory"), body(correction, revision))
             |> json_response(200)
             |> data()

    assert file(project, memory_doc) == correction

    # The editor's revision is now stale: the newer text stays.
    assert %{"error" => %{"code" => "operator_doc_changed"}} =
             conn
             |> put(doc_path(org, project, "memory"), body("Overwrite.", revision))
             |> json_response(409)

    assert file(project, memory_doc) == correction

    # A document that does not exist yet is written from no revision.
    people = "Lin owns refunds."

    assert conn
           |> put(doc_path(org, project, "people"), body(people, nil))
           |> json_response(200)

    assert file(project, people_doc) == people

    audits =
      org.id
      |> Observability.list_audit_logs([])
      |> Enum.filter(&(&1.action == "project.operator_doc_updated"))

    assert Enum.map(audits, & &1.metadata) |> Enum.sort_by(& &1["doc"]) == [
             %{"project_id" => project.id, "doc" => "memory"},
             %{"project_id" => project.id, "doc" => "people"}
           ]

    refute Enum.any?(audits, &(inspect(&1) =~ "VIP customers"))

    {:ok, _archived} = Projects.archive_project(Repo.get!(Project, project.id))
    drain_all()

    assert conn
           |> put(doc_path(org, project, "memory"), body("After it left.", nil))
           |> json_response(404)

    assert file(project, memory_doc) == correction
  end

  test "a Swarm admin changes a playbook in place; others and read-only skills are refused",
       ctx do
    %{conn: conn, org: org, bystander: bystander, bystander_conn: bystander_conn} = ctx
    project = hire!(conn, org, "customer_support")

    # A name with no ASCII letter is a playbook too.
    assert conn
           |> post(skills_path(org, project), %{
             "name" => "退款处理",
             "description" => "客户要退款时",
             "instructions" => "先查订单。"
           })
           |> json_response(201)

    %{"custom" => [%{"id" => id, "name" => "退款处理"}], "system" => system} =
      conn |> get(skills_path(org, project)) |> json_response(200) |> data()

    opened = revision(conn, org, project, id)

    assert conn
           |> put(skills_path(org, project, id), %{
             "name" => "退款处理",
             "description" => "客户要求退款或部分退款时",
             "instructions" => "先查订单和付款记录，超过 500 元交给主管。",
             "base_revision" => opened
           })
           |> json_response(200)

    %{"skill" => %{"description" => description, "content" => content}} =
      conn |> get(skills_path(org, project, id)) |> json_response(200) |> data()

    assert description == "客户要求退款或部分退款时"
    assert content =~ "超过 500 元交给主管。"
    refute content =~ "先查订单。\n"
    assert content =~ "activation: regular"

    # A second editor still on the first version is refused, and changes nothing.
    assert %{"error" => %{"code" => "skill_changed"}} =
             conn
             |> put(skills_path(org, project, id), %{
               "name" => "退款处理",
               "instructions" => "Overwrite.",
               "base_revision" => opened
             })
             |> json_response(409)

    # No steps, or no version named, is refused and changes nothing.
    current = revision(conn, org, project, id)

    assert %{"error" => %{"details" => %{"fields" => %{"instructions" => _}}}} =
             conn
             |> put(skills_path(org, project, id), %{
               "name" => "退款处理",
               "instructions" => "  ",
               "base_revision" => current
             })
             |> json_response(422)

    assert conn
           |> put(skills_path(org, project, id), %{"name" => "退款处理", "instructions" => "x"})
           |> json_response(422)

    assert revision(conn, org, project, id) == current

    {:ok, _} = Memberships.put_project_member(project.id, bystander.id, "user")

    assert %{"error" => %{"code" => "forbidden"}} =
             bystander_conn
             |> put(skills_path(org, project, id), edit("退款处理", "x", current))
             |> json_response(403)

    assert %{"id" => system_id} = List.first(system)

    assert %{"error" => %{"code" => "skill_not_found"}} =
             conn
             |> put(skills_path(org, project, system_id), edit("Mine now", "x", current))
             |> json_response(404)

    assert conn
           |> post(skills_path(org, project), %{"name" => "Refunds", "instructions" => "x"})
           |> json_response(201)

    assert %{"error" => %{"code" => "duplicate_skill"}} =
             conn
             |> put(skills_path(org, project, id), edit("Refunds", "y", current))
             |> json_response(409)

    # A system skill's name too: a playbook of that name would hide it.
    assert %{"error" => %{"code" => "duplicate_skill"}} =
             conn
             |> put(skills_path(org, project, id), edit(List.first(system)["name"], "y", current))
             |> json_response(409)

    # Clearing when to use it clears it.
    assert conn
           |> put(
             skills_path(org, project, id),
             Map.put(edit("退款处理", "先查订单和付款记录。", current), "description", "")
           )
           |> json_response(200)

    assert %{"skill" => %{"description" => nil}} =
             conn |> get(skills_path(org, project, id)) |> json_response(200) |> data()

    assert [_first, _cleared] =
             org.id
             |> Observability.list_audit_logs([])
             |> Enum.filter(&(&1.action == "skill.group.updated"))

    # Deleted, the name is free again.
    assert conn |> delete(skills_path(org, project, id)) |> json_response(200)

    assert conn
           |> post(skills_path(org, project), %{"name" => "退款处理", "instructions" => "重新写。"})
           |> json_response(201)
  end

  test "an archived colleague's playbooks are not written by any route", ctx do
    %{conn: conn, org: org} = ctx
    project = hire!(conn, org, "customer_support")

    assert conn
           |> post(skills_path(org, project), %{"name" => "Refunds", "instructions" => "Ask."})
           |> json_response(201)

    %{"custom" => [%{"id" => id}]} =
      conn |> get(skills_path(org, project)) |> json_response(200) |> data()

    kept = revision(conn, org, project, id)
    {:ok, _archived} = Projects.archive_project(Repo.get!(Project, project.id))
    drain_all()

    assert conn
           |> post(skills_path(org, project), %{"name" => "New", "instructions" => "x"})
           |> json_response(404)

    assert conn
           |> post(skills_path(org, project, "upload"), %{
             "filename" => "SKILL.md",
             "content" => "---\nname: Uploaded\ndescription: d\n---\n\nx\n"
           })
           |> json_response(404)

    assert conn
           |> put(skills_path(org, project, id), edit("Refunds", "Changed.", kept))
           |> json_response(404)

    assert conn |> delete(skills_path(org, project, id)) |> json_response(404)

    assert %{"custom" => [%{"id" => ^id}]} =
             conn |> get(skills_path(org, project)) |> json_response(200) |> data()

    assert revision(conn, org, project, id) == kept
  end

  test "a playbook whose steps cannot be read is not opened as an empty one", ctx do
    %{conn: conn, org: org} = ctx
    project = hire!(conn, org, "customer_support")

    assert conn
           |> post(skills_path(org, project), %{"name" => "Refunds", "instructions" => "Ask."})
           |> json_response(201)

    %{"custom" => [%{"id" => id}]} =
      conn |> get(skills_path(org, project)) |> json_response(200) |> data()

    kept = revision(conn, org, project, id)

    with_client(UnreadableSkills, fn ->
      assert %{"error" => %{"code" => "runtime_unavailable"}} =
               conn |> get(skills_path(org, project, id)) |> json_response(503)

      assert conn
             |> put(skills_path(org, project, id), edit("Refunds", "Changed.", kept))
             |> json_response(503)
    end)

    assert revision(conn, org, project, id) == kept
  end

  test "a correction made while the Router writes the same document is refused, not lost",
       ctx do
    %{conn: conn, org: org} = ctx
    project = hire!(conn, org, "customer_support")
    [memory_doc, _people_doc] = Operators.memory_docs()
    {:ok, _} = Erpc.write_agent_file(router_id(project), memory_doc, "- one")
    %{"brain" => %{"memory" => %{"revision" => opened}}} = badge(conn, org, project)

    # The Router writes after the badge was read and before the correction lands.
    :persistent_term.put({RouterWritesFirst, :doc}, {router_id(project), memory_doc})
    on_exit(fn -> :persistent_term.erase({RouterWritesFirst, :doc}) end)

    with_client(RouterWritesFirst, fn ->
      assert %{"error" => %{"code" => "operator_doc_changed"}} =
               conn
               |> put(doc_path(org, project, "memory"), body("- one\n- mine", opened))
               |> json_response(409)
    end)

    assert file(project, memory_doc) == "- one\n- the Router's"

    # A document made since the badge saw none is not replaced either.
    people = "/memory/semantic/people.md"
    {:ok, _} = Erpc.write_agent_file(router_id(project), people, "Lin owns refunds.")

    assert conn
           |> put(doc_path(org, project, "people"), body("Mine.", nil))
           |> json_response(409)

    assert file(project, people) == "Lin owns refunds."
  end

  test "every correction is checked again: a repeat of an earlier one is neither skipped nor taken",
       ctx do
    %{conn: conn, org: org} = ctx
    project = hire!(conn, org, "customer_support")
    [memory_doc, people_doc] = Operators.memory_docs()
    agent = router_id(project)
    sha = &Base.encode16(:crypto.hash(:sha256, &1), case: :lower)

    # The Router's own writes, each one its own operation.
    router_writes = fn path, text ->
      {:ok, _} =
        SalixAgent.Workspace.write(agent, path, text,
          idempotency_key:
            "router:" <> Integer.to_string(SystemsRuntime.Proc.unique_integer([:positive]))
        )
    end

    # A, then B, then back to A, then B again: the second B lands too.
    router_writes.(memory_doc, "A")

    assert conn
           |> put(doc_path(org, project, "memory"), body("B", sha.("A")))
           |> json_response(200)

    router_writes.(memory_doc, "A")

    assert conn
           |> put(doc_path(org, project, "memory"), body("B", sha.("A")))
           |> json_response(200)

    assert file(project, memory_doc) == "B"

    # Made from nothing, changed by the Router, then the same make again from
    # nothing: refused, and the Router's text stays.
    assert conn |> put(doc_path(org, project, "people"), body("X", nil)) |> json_response(200)
    router_writes.(people_doc, "Y")

    assert %{"error" => %{"code" => "operator_doc_changed"}} =
             conn |> put(doc_path(org, project, "people"), body("X", nil)) |> json_response(409)

    assert file(project, people_doc) == "Y"
  end

  test "a document cut on the badge names no version, so nothing replaces it from the cut text",
       ctx do
    %{conn: conn, org: org} = ctx
    project = hire!(conn, org, "customer_support")
    [memory_doc, _people_doc] = Operators.memory_docs()
    long = String.duplicate("- a rule\n", 9_000)
    {:ok, _} = Erpc.write_agent_file(router_id(project), memory_doc, long)

    assert %{"brain" => %{"memory" => %{"truncated" => true, "revision" => nil} = cut}} =
             badge(conn, org, project)

    assert byte_size(cut["content"]) < byte_size(long)

    assert %{"error" => %{"code" => "operator_doc_changed"}} =
             conn
             |> put(
               doc_path(org, project, "memory"),
               body(binary_part(cut["content"], 0, 60_000), nil)
             )
             |> json_response(409)

    assert file(project, memory_doc) == long
  end

  test "a node or owner of an older release refuses a checked replace instead of writing it",
       ctx do
    %{conn: conn, org: org} = ctx
    project = hire!(conn, org, "customer_support")
    [memory_doc, _people_doc] = Operators.memory_docs()
    agent = router_id(project)
    {:ok, _} = Erpc.write_agent_file(agent, memory_doc, "- one")
    base = Base.encode16(:crypto.hash(:sha256, "- one"), case: :lower)

    # The node the call reaches has no `replace_if_hash/5`.
    assert {:error, :unavailable} =
             Erpc.replace_agent_file(agent, memory_doc, "- mine", base, OlderWorkspace)

    # The agent's owner has no conditional commit.
    {:ok, event} = SalixAgent.AgentWorkspace.prepare_write(agent, memory_doc, "- mine")
    event = Map.put(event, "if_match_hash", base)

    assert {:error, :session_owner_outdated} =
             SalixAgent.AgentActor.commit_conditional_workspace_operation(
               agent,
               "vfs:put:older-owner",
               %{},
               [event],
               [storage_authorized: true],
               :commit_conditional_workspace_operation_of_a_later_release
             )

    assert file(project, memory_doc) == "- one"
  end

  defp api(org, rest), do: "/dashboard/api/v1/orgs/#{org.slug}#{rest}"
  defp data(%{"data" => data}), do: data

  defp doc_path(org, project, doc),
    do: api(org, "/projects/#{project.id}/operator/docs/#{doc}")

  defp skills_path(org, project, id \\ nil),
    do: api(org, "/projects/#{project.id}/skills" <> if(id, do: "/" <> id, else: ""))

  defp body(content, revision), do: %{"content" => content, "base_revision" => revision}

  defp edit(name, steps, revision),
    do: %{"name" => name, "instructions" => steps, "base_revision" => revision}

  defp revision(conn, org, project, id) do
    %{"skill" => %{"revision" => revision}} =
      conn |> get(skills_path(org, project, id)) |> json_response(200) |> data()

    revision
  end

  defp with_client(client, fun) do
    previous = SystemsRuntime.get_env(:bridge_for_teams_core, :salix_client)
    SystemsRuntime.put_env(:bridge_for_teams_core, :salix_client, client)

    try do
      fun.()
    after
      SystemsRuntime.put_env(:bridge_for_teams_core, :salix_client, previous)
    end
  end

  defp hire!(conn, org, template, params \\ %{}) do
    %{"project" => %{"id" => id}} =
      conn
      |> post(
        api(org, "/operators/hire"),
        Map.merge(
          %{
            "name" => "Support colleague",
            "role_template" => template,
            "charter" => "Answer tickets. Never promise refunds."
          },
          params
        )
      )
      |> json_response(201)
      |> data()

    drain_all()
    Repo.get!(Project, id)
  end

  defp badge(conn, org, project) do
    conn
    |> get(api(org, "/projects/#{project.id}/operator"))
    |> json_response(200)
    |> data()
    |> Map.fetch!("operator")
  end

  defp router_id(project) do
    Enum.find(Repo.preload(project, :agents, force: true).agents, &(&1.role == "router")).salix_agent_id
  end

  defp file(project, path) do
    case Erpc.read_agent_file(router_id(project), path) do
      {:ok, body} -> body
      other -> other
    end
  end

  defp drain_all do
    case Reconciler.drain_once() do
      {:ok, 0} -> :ok
      {:ok, _} -> drain_all()
    end
  end
end
