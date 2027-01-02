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

  test "cloud digest hashes rendered text so a rendering change re-delivers once then deduplicates" do
    set_decisions([decision("dec_1", "Standup", "Post before 10:00 JST", 100)])

    # Existing Cloud session whose prior digest came from an older rendering strategy
    # for the exact same decision entry and count.
    stale_session = %{
      context_provider_states: %{
        WorkspaceDecisionsContext.provider() => %{"digest" => "legacy_raw_digest", "count" => 1},
        "migration_notice" => %{"version" => MigrationNotice.version()}
      }
    }

    assert {:delta, delta} =
             ContextProviders.prepare_activation_delta(stale_session, router_config())

    assert [msg] = decision_messages(delta)

    expected_digest =
      :crypto.hash(:sha256, msg["content"])
      |> Base.url_encode64(padding: false)
      |> binary_part(0, 16)

    assert delta.provider_state[WorkspaceDecisionsContext.provider()]["digest"] == expected_digest

    # Subsequent activation with unchanged rendered text stays silent.
    updated_session = adopt(stale_session, delta)
    assert :none = ContextProviders.prepare_activation_delta(updated_session, router_config())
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
    assert big_msg["content"] =~ "additional decisions omitted"

    big_lines =
      big_msg["content"]
      |> String.split("\n")
      |> Enum.filter(&String.starts_with?(&1, "- "))

    assert Enum.all?(big_lines, &(String.valid?(&1) and byte_size(&1) <= 180))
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

  test "CMFT stateless cmft_render/1 returns active decisions, explicit cleared notice when raw rows == [], and nil when unavailable or filtered-empty" do
    # Confirmed empty workspace (raw rows == []) -> non-empty cleared signal.
    empty_signal = WorkspaceDecisionsContext.cmft_render(@project_id)
    assert is_binary(empty_signal) and empty_signal != ""

    # Non-empty -> rendered on every frame (survives station compaction and multi-pod).
    set_decisions([decision("dec_1", "Tables", "Always use tables", 100)])
    first = WorkspaceDecisionsContext.cmft_render(@project_id)
    assert is_binary(first)
    assert first =~ "- Tables: Always use tables"
    assert WorkspaceDecisionsContext.cmft_render(@project_id) == first
    assert first != empty_signal

    # Updated decision -> immediately reflects new content.
    set_decisions([decision("dec_1", "Tables", "Use tables + summary", 200)])
    updated = WorkspaceDecisionsContext.cmft_render(@project_id)
    assert is_binary(updated)
    assert updated =~ "Use tables + summary"

    # Store error or exception -> nil (fail-open; never falsely signals cleared).
    SystemsRuntime.put_env(:salix_agent, :decisions_test_store_answer, {:error, :unavailable})
    assert WorkspaceDecisionsContext.cmft_render(@project_id) == nil

    SystemsRuntime.put_env(:salix_agent, :decisions_test_store_answer, :raise)
    assert WorkspaceDecisionsContext.cmft_render(@project_id) == nil

    # Raw rows non-empty but all dropped by credential redaction -> nil (never falsely signals cleared).
    set_decisions([
      decision(
        "dec_secret_only",
        "API key",
        "Use sk-ant-api03-secretvalue12345678901234567890",
        300
      )
    ])

    assert WorkspaceDecisionsContext.cmft_render(@project_id) == nil

    # All decisions truly resolved (raw rows == []) -> explicit cleared signal (same as confirmed empty).
    set_decisions([])
    cleared = WorkspaceDecisionsContext.cmft_render(@project_id)
    assert cleared == empty_signal
    refute cleared =~ "Tables"
    refute cleared =~ "Use tables"
  end

  test "shares budget dynamically with 180B floor so long progress notes do not evict older short team habits" do
    long_zh = String.duplicate("阶段进展同步：本轮已完成核心链路压测与灰度回放，指标符合预期。", 14)

    long_en =
      String.duplicate(
        "Milestone rollout completed across staging pods with stable latency. ",
        18
      )

    long_entries =
      for i <- 1..14 do
        if rem(i, 2) == 1 do
          decision("dec_long_#{i}", "项目进展#{i}", long_zh, 2000 + i)
        else
          decision("dec_long_#{i}", "Progress #{i}", long_en, 2000 + i)
        end
      end

    habit = decision("dec_habit_15", "Naming", "Use monoid instead of still.fail", 1000)
    set_decisions(long_entries ++ [habit])

    rendered = WorkspaceDecisionsContext.cmft_render(@project_id)
    assert is_binary(rendered)
    assert byte_size(rendered) <= 4_096
    assert String.valid?(rendered)
    refute rendered =~ "additional decisions omitted"
    assert rendered =~ "some decisions truncated"

    for i <- 1..14 do
      expected_prefix = if rem(i, 2) == 1, do: "- 项目进展#{i}:", else: "- Progress #{i}:"
      assert rendered =~ expected_prefix
    end

    assert rendered =~ "- Naming: Use monoid instead of still.fail"

    decision_lines =
      rendered
      |> String.split("\n")
      |> Enum.filter(&String.starts_with?(&1, "- "))

    assert length(decision_lines) == 15

    # 15 entries share (4096 - 172 header - 91 tail) => div(3833, 15) - 1 = 254 bytes per entry.
    for line <- decision_lines do
      assert String.valid?(line)
      assert byte_size(line) <= 254
    end

    long_lines =
      Enum.reject(decision_lines, &(&1 == "- Naming: Use monoid instead of still.fail"))

    assert length(long_lines) == 14
    assert Enum.all?(long_lines, &String.ends_with?(&1, "..."))
  end

  test "keeps small workspaces verbatim without truncation and enforces exact entry_cap boundary" do
    # 1. Small workspace (3 x ~400B) fits within 4096B -> verbatim, no truncation, no footer.
    medium_value = String.duplicate("规则说明：交付前核对全量指标与回滚预案。", 7)

    set_decisions([
      decision("dec_m1", "Habit 1", medium_value, 300),
      decision("dec_m2", "Habit 2", medium_value, 200),
      decision("dec_m3", "Habit 3", medium_value, 100)
    ])

    small_rendered = WorkspaceDecisionsContext.cmft_render(@project_id)
    assert byte_size(small_rendered) <= 4_096
    assert small_rendered =~ "- Habit 1: #{medium_value}"
    assert small_rendered =~ "- Habit 2: #{medium_value}"
    assert small_rendered =~ "- Habit 3: #{medium_value}"
    refute small_rendered =~ "..."
    refute small_rendered =~ "knowledge.search"

    # 2. Exact entry_cap boundary for 3 entries: div(4096 - 172 - 91, 3) - 1 = 1276 bytes.
    exact_cap = 1_276
    exact_val = String.duplicate("a", exact_cap - byte_size("- Exact: "))
    over_val = String.duplicate("b", exact_cap + 1 - byte_size("- Over: "))
    long_val = String.duplicate("c", 2_000)

    set_decisions([
      decision("dec_exact", "Exact", exact_val, 300),
      decision("dec_over", "Over", over_val, 200),
      decision("dec_long", "Long", long_val, 100)
    ])

    boundary_rendered = WorkspaceDecisionsContext.cmft_render(@project_id)
    assert byte_size(boundary_rendered) <= 4_096
    assert String.valid?(boundary_rendered)
    assert boundary_rendered =~ "some decisions truncated"
    refute boundary_rendered =~ "additional decisions omitted"

    [exact_line, over_line, long_line] =
      boundary_rendered
      |> String.split("\n")
      |> Enum.filter(&String.starts_with?(&1, "- "))

    assert exact_line == "- Exact: #{exact_val}"
    assert byte_size(exact_line) == exact_cap
    refute String.ends_with?(exact_line, "...")

    assert byte_size(over_line) <= exact_cap
    assert String.ends_with?(over_line, "...")
    assert byte_size(long_line) <= exact_cap
    assert String.ends_with?(long_line, "...")
  end

  test "strips redundant leading Slack location prefixes while preserving semantic qualifiers and guardrails" do
    no_channel_id = "2026-12-24 #eng-release（DEMO-718，线程 20261224.000100）：保留无频道ID前缀"
    all_caps_word = "2026-12-24 #eng (CODEOWNERS): Keep uppercase token without digits"
    changelog_word = "2026-12-24 #eng (CHANGELOG): Keep changelog token without digits"
    cassandra_plain = "2026-12-24 (CASSANDRA4): 升级前必须做快照"
    cassandra_chan = "2026-12-24 #ops (CASSANDRA4): 升级前必须做快照"
    uncorroborated_c0 = "2026-12-24 (C07ABC12345): 保留无佐证前缀"
    empty_body = "2026-12-24 #eng（C07ABC12345，线程 1798300000.000100）：   "
    c07_ref = "https://example.slack.com/archives/C07ABC12345/p1798300000000100"

    set_decisions([
      decision(
        "dec_zh",
        "中文前缀",
        "2026-12-24 在 #eng-ops（C07ABC12345，线程 1798300000.000100）：发布前先跑冒烟测试",
        1100
      ),
      decision(
        "dec_zh_nospace",
        "紧凑在前缀",
        "2026-12-24 在#eng（C07ABC12345，线程 1798300000.000100）：合入前核对回滚步骤",
        1000
      ),
      decision(
        "dec_en",
        "English prefix",
        "2026-12-25T04:51Z in #eng-release (C09ABCDEF12, thread 1798300000.000100): Require two reviewers",
        900
      ),
      decision(
        "dec_range_zh",
        "区间保留定语",
        "2026-12-24～12-26 在 #cft-dev（C07ABC12345，p1798300000000100，据外部机器人汇报，未本机复核）：先查知识库再提问",
        800
      ),
      decision(
        "dec_range_dash",
        "连字符保留范围",
        "2026-12-24-12-26 #cft-dev（C07ABC12345，讨论发布配置自动同步期间）：固定版本号再发布",
        700,
        [c07_ref]
      ),
      decision(
        "dec_en_qual",
        "English qualifier",
        "2026-12-25 04:51Z in #ops (C09ABCDEF12, thread 1798300000.000100/1798300005.000200, unverified relay): Keep canary at 10%",
        600
      ),
      decision(
        "dec_preserve_comma",
        "保留定语逗号与大写词",
        "2026-12-24 #eng（C07ABC12345，线程 1798300000.000100，仅限 README,CODEOWNERS）：修改需双人复核",
        500
      ),
      decision(
        "dec_thread_number",
        "非时间戳thread保留",
        "2026-12-24 #eng (C07ABC12345, thread 2): Keep rule",
        450,
        [%{"ref" => c07_ref}]
      ),
      decision("dec_no_cid", "无频道ID", no_channel_id, 400),
      decision("dec_codeowners", "无数字CODEOWNERS", all_caps_word, 350),
      decision("dec_changelog", "无数字CHANGELOG", changelog_word, 300),
      decision("dec_cassandra_plain", "版本名不误删", cassandra_plain, 250),
      decision("dec_cassandra_chan", "带频道版本名不误删", cassandra_chan, 200),
      decision("dec_uncorroborated", "无佐证C0保留", uncorroborated_c0, 150),
      decision("dec_empty_body", "空正文", empty_body, 100)
    ])

    rendered = WorkspaceDecisionsContext.cmft_render(@project_id)
    assert rendered =~ "- 中文前缀: 发布前先跑冒烟测试"
    assert rendered =~ "- 紧凑在前缀: 合入前核对回滚步骤"
    assert rendered =~ "- English prefix: Require two reviewers"
    assert rendered =~ "- 区间保留定语: （据外部机器人汇报，未本机复核）先查知识库再提问"
    assert rendered =~ "- 连字符保留范围: （讨论发布配置自动同步期间）固定版本号再发布"
    assert rendered =~ "- English qualifier: (unverified relay) Keep canary at 10%"
    assert rendered =~ "- 保留定语逗号与大写词: （仅限 README,CODEOWNERS）修改需双人复核"
    assert rendered =~ "- 非时间戳thread保留: (thread 2) Keep rule"
    assert rendered =~ "- 无频道ID: #{no_channel_id}"
    assert rendered =~ "- 无数字CODEOWNERS: #{all_caps_word}"
    assert rendered =~ "- 无数字CHANGELOG: #{changelog_word}"
    assert rendered =~ "- 版本名不误删: #{cassandra_plain}"
    assert rendered =~ "- 带频道版本名不误删: #{cassandra_chan}"
    assert rendered =~ "- 无佐证C0保留: #{uncorroborated_c0}"
    assert rendered =~ "- 空正文: #{String.trim(empty_body)}"
    refute rendered =~ "C07ABC12345，线程 1798300000.000100）：发布前"
    refute rendered =~ "C09ABCDEF12"

    # Changing trailing uppercase qualifier after a corroborated channel ID changes Cloud digest and re-emits.
    set_decisions([
      decision(
        "dec_q",
        "Scope",
        "2026-12-24 #eng (C07ABC12345, CODEOWNERS): Require review",
        100,
        [c07_ref]
      )
    ])

    assert {:delta, d1} = ContextProviders.prepare_activation_delta(%{}, router_config())
    assert [m1] = decision_messages(d1)
    assert m1["content"] =~ "- Scope: (CODEOWNERS) Require review"
    session = adopt(%{}, d1)

    set_decisions([
      decision(
        "dec_q",
        "Scope",
        "2026-12-24 #eng (C07ABC12345, CHANGELOG): Require review",
        200,
        [c07_ref]
      )
    ])

    assert {:delta, d2} = ContextProviders.prepare_activation_delta(session, router_config())
    assert [m2] = decision_messages(d2)
    assert m2["content"] =~ "- Scope: (CHANGELOG) Require review"

    assert d2.provider_state[WorkspaceDecisionsContext.provider()]["digest"] !=
             d1.provider_state[WorkspaceDecisionsContext.provider()]["digest"]

    # Changing version scope CASSANDRA4 -> CASSANDRA5 keeps prefix verbatim and re-emits Cloud digest.
    set_decisions([decision("dec_cas", "DB", "2026-12-24 (CASSANDRA4): 升级前必须做快照", 300)])
    assert {:delta, c1} = ContextProviders.prepare_activation_delta(%{}, router_config())
    assert [cm1] = decision_messages(c1)
    assert cm1["content"] =~ "- DB: 2026-12-24 (CASSANDRA4): 升级前必须做快照"
    cas_session = adopt(%{}, c1)

    set_decisions([decision("dec_cas", "DB", "2026-12-24 (CASSANDRA5): 升级前必须做快照", 400)])
    assert {:delta, c2} = ContextProviders.prepare_activation_delta(cas_session, router_config())
    assert [cm2] = decision_messages(c2)
    assert cm2["content"] =~ "- DB: 2026-12-24 (CASSANDRA5): 升级前必须做快照"

    assert c2.provider_state[WorkspaceDecisionsContext.provider()]["digest"] !=
             c1.provider_state[WorkspaceDecisionsContext.provider()]["digest"]
  end

  test "reveals rule bodies across 21 prefix-heavy decisions within the 4096-byte budget" do
    entries =
      for i <- 1..21 do
        prefix =
          "2026-12-24～12-26 在 #eng-cft-proactive-ops（C07ABC12345，线程 1798300000.000100/1798300005.000200）："

        decision(
          "dec_prefix_#{i}",
          "规矩#{i}",
          prefix <> "核心规则正文#{i}：先核对主干状态与负责人再动作。",
          3000 + i
        )
      end

    set_decisions(entries)
    rendered = WorkspaceDecisionsContext.cmft_render(@project_id)
    assert is_binary(rendered)
    assert byte_size(rendered) <= 4_096
    assert String.valid?(rendered)
    refute rendered =~ "C07ABC12345"
    refute rendered =~ "1798300000.000100"

    for i <- 1..21 do
      assert rendered =~ "- 规矩#{i}: 核心规则正文#{i}：先核对主干状态与负责人再动作。"
    end
  end

  defp decision(id, subject, value, updated_at, source_refs \\ []) do
    %{
      entry_id: id,
      kind: "decision",
      updated_at: updated_at,
      payload: %{"subject" => subject, "value" => value, "source_refs" => source_refs}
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
