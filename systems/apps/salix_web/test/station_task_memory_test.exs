defmodule SalixWeb.StationTaskMemoryTest do
  use SystemsClock.Case, async: false

  alias SalixAgent.{AgentActor, AgentWorkspace}
  alias SalixIFC.{Codec, Label}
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

  defp write_memory(agent_id, path, body, ifc_label \\ nil) do
    {:ok, event} = AgentWorkspace.prepare_write(agent_id, path, body)

    event =
      if is_list(ifc_label),
        do: Map.put(event, "ifc_label", ifc_label),
        else: event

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

  test "assembles group router /memory/ in priority order and skips /memory/scoped/*" do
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
    assert snapshot =~ "### /memory/episodes/2026-11-28.md\nNewest episode"
    assert snapshot =~ "### /memory/episodes/2026-11-27.md\nOlder episode"
    refute snapshot =~ "PRIVATE DM SECRET"
    refute snapshot =~ "/memory/scoped/"
    refute snapshot =~ "Unrelated file outside memory"

    {idx_pos, _} = :binary.match(snapshot, "### /memory/index.md")
    {user_pos, _} = :binary.match(snapshot, "### /memory/semantic/user.md")
    {env_pos, _} = :binary.match(snapshot, "### /memory/semantic/environments/prod.md")
    {new_ep_pos, _} = :binary.match(snapshot, "### /memory/episodes/2026-11-28.md")
    {old_ep_pos, _} = :binary.match(snapshot, "### /memory/episodes/2026-11-27.md")

    assert idx_pos < user_pos
    assert user_pos < env_pos
    assert env_pos < new_ep_pos
    assert new_ep_pos < old_ep_pos
  end

  test "excludes files with restricted IFC labels even when IFC mode is off" do
    {tenant_id, group_id, agent_id} = setup_router_group("ifc")
    group_label = Codec.encode_label(Label.new([{:group, group_id}]))
    private_label = Codec.encode_label(Label.new([:agent_private]))

    write_memory(agent_id, "/memory/semantic/user.md", "Group-visible user fact", group_label)
    write_memory(agent_id, "/memory/semantic/people.md", "Agent-private secret", private_label)

    snapshot = StationTaskMemory.snapshot(tenant_id, group_id)

    assert snapshot =~ "Group-visible user fact"
    refute snapshot =~ "Agent-private secret"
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
end
