defmodule SalixWeb.StationTaskMemoryTest do
  use SystemsClock.Case, async: false

  alias SalixAgent.{AgentActor, AgentWorkspace}
  alias SalixWeb.StationTaskMemory

  defp setup_router_group(prefix) do
    {:ok, tenant} = Salix.Control.Tenants.create(%{"name" => "Memory #{prefix}"})

    {:ok, group} =
      Salix.Control.Groups.create(%{"name" => "Memory #{prefix}"}, tenant["tenant_id"])

    {:ok, router} =
      SalixAgent.Control.create(
        %{"group_id" => group["group_id"], "name" => "Router", "role" => "router"},
        tenant["tenant_id"]
      )

    {:ok, _} =
      Salix.Control.Groups.update(group["group_id"], %{"router_agent_id" => router["agent_id"]})

    {tenant["tenant_id"], group["group_id"], router["agent_id"]}
  end

  defp write_memory(agent_id, path, body) do
    {:ok, event} = AgentWorkspace.prepare_write(agent_id, path, body)

    {:ok, _} =
      AgentActor.commit_workspace_operation(
        agent_id,
        "mem-test:#{path}:#{SystemsRuntime.Proc.unique_integer([:positive])}",
        %{"ok" => true},
        [event],
        actor_type: "system"
      )

    :ok
  end

  test "assembles group router /memory/ in priority order and skips /memory/scoped/* and /memory/episodes/*" do
    {tenant_id, group_id, agent_id} = setup_router_group("order")

    write_memory(agent_id, "/memory/index.md", "Index summary")
    write_memory(agent_id, "/memory/semantic/user.md", "User prefers concise Chinese")
    write_memory(agent_id, "/memory/semantic/agent.md", "Agent style rules")
    write_memory(agent_id, "/memory/semantic/people.md", "Alice owns billing")
    write_memory(agent_id, "/memory/semantic/glossary.md", "CFT means Comma for Teams")
    write_memory(agent_id, "/memory/semantic/environments/prod.md", "Prod cluster in Tokyo")
    write_memory(agent_id, "/memory/episodes/2026-11-27.md", "Older episode")
    write_memory(agent_id, "/memory/episodes/2026-11-28.md", "Newest episode")
    write_memory(agent_id, "/memory/scoped/dm-secret.md", "PRIVATE DM SECRET")
    write_memory(agent_id, "/notes/other.md", "Unrelated file outside memory")

    snapshot = StationTaskMemory.snapshot(tenant_id, group_id)

    assert snapshot =~ "### /memory/index.md\nIndex summary"
    assert snapshot =~ "### /memory/semantic/user.md\nUser prefers concise Chinese"
    assert snapshot =~ "### /memory/semantic/agent.md\nAgent style rules"
    assert snapshot =~ "### /memory/semantic/people.md\nAlice owns billing"
    assert snapshot =~ "### /memory/semantic/glossary.md\nCFT means Comma for Teams"
    assert snapshot =~ "### /memory/semantic/environments/prod.md\nProd cluster in Tokyo"
    refute snapshot =~ "/memory/episodes/"
    refute snapshot =~ "Newest episode"
    refute snapshot =~ "Older episode"
    refute snapshot =~ "PRIVATE DM SECRET"
    refute snapshot =~ "/memory/scoped/"
    refute snapshot =~ "Unrelated file outside memory"

    {idx_pos, _} = :binary.match(snapshot, "### /memory/index.md")
    {user_pos, _} = :binary.match(snapshot, "### /memory/semantic/user.md")
    {env_pos, _} = :binary.match(snapshot, "### /memory/semantic/environments/prod.md")

    assert idx_pos < user_pos
    assert user_pos < env_pos
  end

  test "caps snapshot at 16 KB on a valid UTF-8 boundary" do
    {tenant_id, group_id, agent_id} = setup_router_group("cap")
    big_chinese = String.duplicate("中文记忆条目测试", 2_500)
    write_memory(agent_id, "/memory/semantic/user.md", big_chinese)

    snapshot = StationTaskMemory.snapshot(tenant_id, group_id)

    assert byte_size(snapshot) <= StationTaskMemory.max_bytes()
    assert byte_size(snapshot) > StationTaskMemory.max_bytes() - 64
    assert String.valid?(snapshot)
  end

  test "returns empty string when group or router memory is absent" do
    assert StationTaskMemory.snapshot("ten-missing", "grp-missing") == ""
  end

  test "strips portrait spans including multiline comments and hides malformed marker tails" do
    {tenant_id, group_id, agent_id} = setup_router_group("portrait")

    clean = """
    - Handwritten before.

    <!-- comma:portrait: meta -->
    - Secret portrait line
    <!-- /comma:portrait -->

    - Handwritten after.
    """

    write_memory(agent_id, "/memory/semantic/user.md", clean)
    snap = StationTaskMemory.snapshot(tenant_id, group_id)
    assert snap =~ "Handwritten before."
    assert snap =~ "Handwritten after."
    refute snap =~ "Secret portrait line"

    for bad <- [
          "- Prefix.\n\n<!--\ncomma:portrait -->\n- Secret\n<!-- /comma:portrait -->\n- Tail.\n",
          "- Prefix.\n\n<!-- comma:portrait -->\n- Secret unclosed\n",
          "- Prefix.\n\n<!-- comma:portrait -->\n<!-- comma:portrait -->\n- Secret nested\n<!-- /comma:portrait -->\n- Between\n<!-- /comma:portrait -->\n",
          "- Prefix.\n\n<!-- comma:portrait: unfinished\n<!-- comma:portrait -->\n- Secret inner\n<!-- /comma:portrait -->\n- Private outer\n",
          "- Prefix.\n\n<!-- comma:portrait: unfinished\n<!-- comma:portrait -->\n- Secret inner\n<!-- /comma:portrait -->\n- Private outer\n<!-- /comma:portrait -->\n",
          "- Prefix.\n\n<!-- /comma:portrait -->\n- After stray\n",
          "\uFEFF<!-- comma:portrait -->\n- Secret bom\n<!-- /comma:portrait -->\n",
          "- Prefix.\n\n- <!-- comma:portrait -->\n- Secret bullet\n<!-- /comma:portrait -->\n"
        ] do
      write_memory(agent_id, "/memory/semantic/user.md", bad)
      s = StationTaskMemory.snapshot(tenant_id, group_id)

      if String.contains?(bad, "Prefix."),
        do: assert(s =~ "Prefix."),
        else: assert(s == "")

      refute s =~ "Secret"
      refute s =~ "Between"
      refute s =~ "Private outer"
      refute s =~ "After stray"
    end
  end
end
