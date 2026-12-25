defmodule SalixAgent.WorkspaceDecisionsContextTest do
  @moduledoc """
  Deterministic tests for `SalixAgent.WorkspaceDecisionsContext`:
  Cloud activation delta (`ContextProviders.prepare_activation_delta/2`) and
  CMFT stateless per-frame renderer (`cmft_render/1`).
  """
  use ExUnit.Case, async: false

  alias SalixAgent.{ContextProviders, MigrationNotice, WorkspaceDecisionsContext}

  @tid "ten1_decisions"
  @gid "grp1_decisions"
  @router "router-decisions"
  @worker "worker-decisions"
  @project_id "prj_decisions_1"

  defmodule FakeScope do
    @behaviour SalixAgent.Ports.WorkspaceKnowledgeScope

    @impl true
    def resolve_workspace_knowledge_scope(tid, gid, aid) do
      case SystemsRuntime.get_env(:salix_agent, :decisions_test_scope, :ok) do
        :ok
        when tid == "ten1_decisions" and gid == "grp1_decisions" and aid == "router-decisions" ->
          {:ok, %{project_id: "prj_decisions_1", agent_id: "bft_agent_1"}}

        {:error, :unavailable} ->
          {:error, :unavailable}

        _ ->
          :none
      end
    end

    @impl true
    def resolve_workspace_knowledge_read_scope(tid, gid) do
      case SystemsRuntime.get_env(:salix_agent, :decisions_test_scope, :ok) do
        :ok when tid == "ten1_decisions" and gid == "grp1_decisions" ->
          {:ok, %{project_id: "prj_decisions_1"}}

        {:error, :unavailable} ->
          {:error, :unavailable}

        _ ->
          :none
      end
    end
  end

  defmodule FakeStore do
    def list_active_context(_project_id, _opts) do
      case SystemsRuntime.get_env(:salix_agent, :decisions_test_store_answer, {:ok, []}) do
        :raise -> raise "db boom"
        other -> other
      end
    end
  end

  setup do
    prev_scope = SystemsRuntime.get_env(:salix_agent, :workspace_knowledge_scope)
    prev_store = SystemsRuntime.get_env(:salix_agent, :workspace_decisions_store)

    SystemsRuntime.put_env(:salix_agent, :workspace_knowledge_scope, FakeScope)
    SystemsRuntime.put_env(:salix_agent, :workspace_decisions_store, FakeStore)
    SystemsRuntime.put_env(:salix_agent, :decisions_test_scope, :ok)
    SystemsRuntime.put_env(:salix_agent, :decisions_test_store_answer, {:ok, []})

    on_exit(fn ->
      SystemsRuntime.delete_env(:salix_agent, :decisions_test_scope)
      SystemsRuntime.delete_env(:salix_agent, :decisions_test_store_answer)

      if prev_scope,
        do: SystemsRuntime.put_env(:salix_agent, :workspace_knowledge_scope, prev_scope),
        else: SystemsRuntime.delete_env(:salix_agent, :workspace_knowledge_scope)

      if prev_store,
        do: SystemsRuntime.put_env(:salix_agent, :workspace_decisions_store, prev_store),
        else: SystemsRuntime.delete_env(:salix_agent, :workspace_decisions_store)
    end)

    :ok
  end

  test "empty decisions send nothing; first decision sends once; unchanged digest sends nothing" do
    assert decision_messages(first_delta()) == []

    set_decisions([
      decision("dec_1", "Weekly report format", "Always lead with metrics table", 100),
      decision("dec_2", "PR review", "Require one backend reviewer", 200)
    ])

    assert {:delta, delta} = ContextProviders.prepare_activation_delta(%{}, router_config())
    assert [msg] = decision_messages(delta)
    assert msg["runtime_message_type"] == "runtime_guidance"
    assert msg["content_kind"] == "model_context"
    assert is_binary(msg["content"]) and msg["content"] != ""

    # Sorted by updated_at desc: dec_2 appears before dec_1.
    {idx2, _} = :binary.match(msg["content"], "- PR review: Require one backend reviewer")

    {idx1, _} =
      :binary.match(msg["content"], "- Weekly report format: Always lead with metrics table")

    assert idx2 < idx1

    session = adopt(%{}, delta)
    assert :none = ContextProviders.prepare_activation_delta(session, router_config())
  end

  test "decision update re-sends; compaction re-sends; clearing all sends cleared notice once" do
    set_decisions([decision("dec_1", "Standup", "Post before 10:00 JST", 100)])
    session = adopt(%{}, first_delta())

    # Update value -> re-sends.
    set_decisions([decision("dec_1", "Standup", "Post before 09:30 JST", 200)])
    assert {:delta, delta} = ContextProviders.prepare_activation_delta(session, router_config())
    assert [msg] = decision_messages(delta)
    assert msg["content"] =~ "Post before 09:30 JST"

    # Compaction -> re-sends even when decisions unchanged.
    session = adopt(session, delta)
    compacted = Map.put(session, "compacted_through", 77)

    assert {:delta, delta_c} =
             ContextProviders.prepare_activation_delta(compacted, router_config())

    assert [_msg_c] = decision_messages(delta_c)

    # All decisions resolved -> sends cleared notice once, then silent.
    session = adopt(compacted, delta_c)
    set_decisions([])

    assert {:delta, delta_empty} =
             ContextProviders.prepare_activation_delta(session, router_config())

    assert [cleared] = decision_messages(delta_empty)
    assert is_binary(cleared["content"]) and cleared["content"] != ""
    refute cleared["content"] =~ "Standup"
    refute cleared["content"] =~ "09:30"

    session = adopt(session, delta_empty)
    assert :none = ContextProviders.prepare_activation_delta(session, router_config())
  end

  test "empty workspace stays silent after compaction without emitting a cleared notice" do
    session = adopt(%{}, first_delta())
    compacted = Map.put(session, "compacted_through", 77)

    case ContextProviders.prepare_activation_delta(compacted, router_config()) do
      :none -> :ok
      {:delta, delta} -> assert decision_messages(delta) == []
    end
  end

  test "filters credential-bearing entries and caps output at 4096 UTF-8 bytes with more footer" do
    set_decisions([
      decision("dec_secret", "API key", "Use sk-ant-api03-secretvalue12345678901234567890", 300),
      decision("dec_safe", "Release notes", "Include rollback steps", 200)
    ])

    assert {:delta, delta} = ContextProviders.prepare_activation_delta(%{}, router_config())
    assert [msg] = decision_messages(delta)
    assert msg["content"] =~ "Release notes: Include rollback steps"
    refute msg["content"] =~ "sk-ant-"
    refute msg["content"] =~ "API key"

    # > 4096 bytes with multi-byte Chinese characters.
    many =
      for i <- 1..35 do
        decision("dec_#{i}", "团队规范#{i}", String.duplicate("交付必须包含对比表格与数据来源。", 10), 1000 + i)
      end

    set_decisions(many)
    assert {:delta, big_delta} = ContextProviders.prepare_activation_delta(%{}, router_config())
    assert [big_msg] = decision_messages(big_delta)
    assert byte_size(big_msg["content"]) <= 4_096
    assert String.valid?(big_msg["content"])
    assert big_msg["content"] =~ "- 团队规范35:"
    refute big_msg["content"] =~ "- 团队规范1:"
  end

  test "worker receives decisions; restricted policies and non-standard scope skip silently; store errors fail-open" do
    set_decisions([decision("dec_1", "Format", "Use markdown tables", 100)])

    # Standard worker receives decisions.
    worker_cfg = %{router_config() | role: "worker", agent_id: @worker}
    assert {:delta, w_delta} = ContextProviders.prepare_activation_delta(%{}, worker_cfg)
    assert [w_msg] = decision_messages(w_delta)
    assert w_msg["content"] =~ "Format: Use markdown tables"

    # Restricted policy skips silently.
    restricted_cfg = Map.put(router_config(), :guest_policy, :restricted)
    assert decision_messages(first_delta(restricted_cfg)) == []

    # Non-standard scope skips silently.
    SystemsRuntime.put_env(:salix_agent, :decisions_test_scope, :none)
    assert decision_messages(first_delta()) == []

    # Store error and exception fail-open and preserve previous state.
    SystemsRuntime.put_env(:salix_agent, :decisions_test_scope, :ok)
    session = adopt(%{}, first_delta())
    SystemsRuntime.put_env(:salix_agent, :decisions_test_store_answer, {:error, :unavailable})
    assert :none = ContextProviders.prepare_activation_delta(session, router_config())

    SystemsRuntime.put_env(:salix_agent, :decisions_test_store_answer, :raise)
    assert :none = ContextProviders.prepare_activation_delta(session, router_config())
  end

  test "CMFT stateless cmft_render/1 returns active decisions every frame, nil when empty, and fails open" do
    # Empty workspace -> nil (zero noise).
    assert WorkspaceDecisionsContext.cmft_render(@project_id) == nil

    # Non-empty -> rendered on every frame (survives station compaction and multi-pod).
    set_decisions([decision("dec_1", "Tables", "Always use tables", 100)])
    first = WorkspaceDecisionsContext.cmft_render(@project_id)
    assert is_binary(first)
    assert first =~ "- Tables: Always use tables"
    assert WorkspaceDecisionsContext.cmft_render(@project_id) == first

    # Updated decision -> immediately reflects new content.
    set_decisions([decision("dec_1", "Tables", "Use tables + summary", 200)])
    updated = WorkspaceDecisionsContext.cmft_render(@project_id)
    assert is_binary(updated)
    assert updated =~ "Use tables + summary"

    # Store error -> nil (fail-open).
    SystemsRuntime.put_env(:salix_agent, :decisions_test_store_answer, {:error, :unavailable})
    assert WorkspaceDecisionsContext.cmft_render(@project_id) == nil

    # All decisions resolved -> nil (omitted).
    set_decisions([])
    assert WorkspaceDecisionsContext.cmft_render(@project_id) == nil
  end

  defp decision(id, subject, value, updated_at) do
    %{
      entry_id: id,
      kind: "decision",
      updated_at: updated_at,
      payload: %{"subject" => subject, "value" => value, "source_refs" => []}
    }
  end

  defp set_decisions(rows),
    do: SystemsRuntime.put_env(:salix_agent, :decisions_test_store_answer, {:ok, rows})

  defp router_config do
    %{
      role: "router",
      agent_id: @router,
      tenant_id: @tid,
      group_id: @gid
    }
  end

  defp first_delta(cfg \\ router_config()) do
    case ContextProviders.prepare_activation_delta(%{}, cfg) do
      {:delta, delta} -> delta
      :none -> %{messages: [], provider_state: %{}}
    end
  end

  defp decision_messages(%{messages: messages}) do
    Enum.filter(messages, fn m ->
      get_in(m, ["source_refs", "providers"]) == [WorkspaceDecisionsContext.provider()] or
        get_in(m, [:source_refs, "providers"]) == [WorkspaceDecisionsContext.provider()]
    end)
  end

  defp adopt(session, %{provider_state: state}) do
    state = Map.put_new(state, "migration_notice", %{"version" => MigrationNotice.version()})
    Map.put(session, :context_provider_states, state)
  end
end
