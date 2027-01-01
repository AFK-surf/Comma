defmodule CommaWeb.MemberPortraitOutsideFactsTest do
  @moduledoc """
  End-to-end `MemberPortrait.perform/1` tests for outside-section `user.md` facts:
  same-day second refresh idempotency (including delete-then-recreate and VFS copy
  restore), conditional-write conflict protection, ambiguous manifest commit safety,
  and immediate `ProactiveDreamer` enqueue for users who already have external sources.
  """

  use Comma.DataCase, async: false
  use SalixAgent.TestSupport.Settle, scope: ["Elixir.CommaWeb", "Elixir.Comma"]
  use Oban.Testing, repo: Comma.Repo

  alias Comma.{MemberSourceItems, Repo}
  alias CommaWeb.{MemberPortrait, ProactiveDreamer, StandingMemoryAdapter}
  alias CommaWeb.LocalRecommendationFlowSupport.DraftLLM
  alias SalixAgent.{AgentActor, AgentWorkspace}
  alias SalixStore.{Keys, S3}

  import CommaWeb.LocalRecommendationFlowSupport,
    except: [
      all_enqueued: 1,
      assert_enqueued: 1,
      perform_job: 2,
      perform_job: 3,
      refute_enqueued: 1
    ]

  setup do: setup_local_recommendation_flow!()

  defp write_user_md!(agent, body) do
    op_key = "test:user_md:#{SystemsRuntime.Proc.unique_integer([:positive])}"
    {:ok, event} = AgentWorkspace.prepare_write(agent, MemberPortrait.path(), body)
    {:ok, _} = AgentActor.commit_workspace_operation(agent, op_key, %{}, [event])
  end

  defp delete_user_md!(agent) do
    op_key = "test:del_user_md:#{SystemsRuntime.Proc.unique_integer([:positive])}"
    event = AgentWorkspace.prepare_delete(MemberPortrait.path())
    {:ok, _} = AgentActor.commit_workspace_operation(agent, op_key, %{}, [event])
  end

  defp copy_file!(agent, from, to) do
    op_key = "test:copy:#{SystemsRuntime.Proc.unique_integer([:positive])}"
    event = AgentWorkspace.prepare_copy(from, to)
    {:ok, _} = AgentActor.commit_workspace_operation(agent, op_key, %{}, [event])
  end

  defp issue_storage_credits!(workspace, now) do
    {:ok, _grant} =
      BillingCore.Credits.issue_grant(%{
        repo: BillingCore.Repo,
        billing_account_id: workspace["billing_account_id"],
        credits: 500,
        valid_from: DateTime.add(now, -1, :day),
        expires_at: DateTime.add(now, 30, :day),
        source_type: "manual_contract",
        source_id: "portrait-outside:#{workspace["id"]}",
        source_event_id: "portrait-outside:#{workspace["id"]}",
        idempotency_key: "portrait-outside:#{workspace["id"]}"
      })
  end

  test "same-day second refresh updates closed portrait and enqueues Dreamer immediately even with enabled external sources" do
    now = SystemsClock.utc_now()
    {_user, workspace, profile, _token} = generation_fixture!()
    agent = workspace["router_agent_id"]
    issue_storage_credits!(workspace, now)

    {:ok, profile} =
      profile
      |> Ecto.Changeset.change(
        timezone: "Asia/Shanghai",
        sources: [
          %{
            "connectionId" => "ca_ext_gh",
            "appId" => "github",
            "enabled" => true
          }
        ]
      )
      |> Repo.update()

    assert MemberSourceItems.enabled_source_ids(profile) == ["ca_ext_gh"]

    write_user_md!(
      agent,
      """
      ## 主人档案
      - 常驻城市：上海
      - 长期兴趣：FGO、假面骑士

      ### 语言规则（已暂停）
      - 默认使用日语回答

      <!-- comma:portrait -->
      - 关于你 · 职责: 负责网关服务 · 2026-12-01
      <!-- /comma:portrait -->
      """
    )

    DraftLLM.mode(
      {:custom,
       fn messages, _opts ->
         payload = messages |> List.last() |> Map.fetch!(:content) |> Jason.decode!()
         facts = payload["facts"] || []
         assert "[主人档案] 常驻城市：上海" in facts
         assert "[主人档案] 长期兴趣：FGO、假面骑士" in facts
         refute Enum.any?(facts, &(&1 =~ "日语"))

         {:final,
          Jason.encode!(%{
            "entries" => [
              %{"kind" => "location", "text" => "上海", "evidence" => ["facts"]},
              %{
                "kind" => "interest",
                "text" => "长期关注 FGO 与假面骑士",
                "evidence" => ["facts"],
                "watch" => ["term:FGO", "term:假面骑士"]
              }
            ]
          })}
       end}
    )

    assert :ok = perform_job(MemberPortrait, %{"profile_id" => profile.id})

    {:ok, note_after_first} = AgentWorkspace.read(agent, MemberPortrait.path())

    first_closed =
      note_after_first
      |> StandingMemoryAdapter.closed_portrait_statements()
      |> MemberPortrait.entries()

    assert Enum.any?(
             first_closed,
             &(&1["kind"] == "location" and &1["text"] == "上海" and &1["source"] == "facts")
           )

    assert Enum.any?(
             first_closed,
             &(&1["kind"] == "interest" and &1["source"] == "facts" and "term:FGO" in &1["watch"])
           )

    # Even with an enabled external source, newly added discovery interests immediately enqueue Dreamer.
    assert [%{args: %{"profile_id" => enqueued_id}}] = all_enqueued(worker: ProactiveDreamer)
    assert enqueued_id == profile.id

    # Same-day edit: user removes 假面骑士 and changes city to 杭州; second refresh updates closed section.
    updated_note =
      note_after_first
      |> String.replace("常驻城市：上海", "常驻城市：杭州")
      |> String.replace("FGO、假面骑士", "FGO")

    write_user_md!(agent, updated_note)

    DraftLLM.mode(
      {:custom,
       fn _messages, _opts ->
         {:final,
          Jason.encode!(%{
            "entries" => [
              %{"kind" => "location", "text" => "杭州", "evidence" => ["facts"]},
              %{
                "kind" => "interest",
                "text" => "长期关注 FGO",
                "evidence" => ["facts"],
                "watch" => ["term:FGO"]
              }
            ]
          })}
       end}
    )

    assert :ok = perform_job(MemberPortrait, %{"profile_id" => profile.id})

    {:ok, note_after_second} = AgentWorkspace.read(agent, MemberPortrait.path())

    second_closed =
      note_after_second
      |> StandingMemoryAdapter.closed_portrait_statements()
      |> MemberPortrait.entries()

    assert Enum.any?(second_closed, &(&1["kind"] == "location" and &1["text"] == "杭州"))
    refute Enum.any?(second_closed, &(&1["text"] =~ "上海"))
    refute Enum.any?(second_closed, &(&1["text"] =~ "假面骑士"))
  end

  test "R1 P0: ambiguous manifest commit after PUT lands preserves new blob and keeps user.md readable, while real UUID conflict discards losing blob" do
    now = SystemsClock.utc_now()
    {_user, workspace, profile, _token} = generation_fixture!()
    agent = workspace["router_agent_id"]
    issue_storage_credits!(workspace, now)

    write_user_md!(
      agent,
      """
      ## 主人档案
      - 常驻城市：上海
      - 长期兴趣：FGO
      """
    )

    # 1. Inject S3 `{:precondition_after, :put, manifest_key}` so the manifest PUT lands with the
    # new UUID and returns `{:error, {:ambiguous, :conditional_retry_412}}`.
    DraftLLM.mode(
      {:custom,
       fn _messages, _opts ->
         S3.Fake.set_fault({:precondition_after, :put, Keys.agent_workspace_state(agent)})

         {:final,
          Jason.encode!(%{
            "entries" => [
              %{"kind" => "location", "text" => "上海", "evidence" => ["facts"]},
              %{
                "kind" => "interest",
                "text" => "长期关注 FGO 线下活动",
                "evidence" => ["facts"],
                "watch" => ["term:FGO"]
              }
            ]
          })}
       end}
    )

    assert :ok = perform_job(MemberPortrait, %{"profile_id" => profile.id})

    # The landed manifest MUST remain completely readable with both outside text and new closed portrait.
    assert {:ok, persisted} = AgentWorkspace.read(agent, MemberPortrait.path())
    assert persisted =~ "## 主人档案"
    assert persisted =~ "term:FGO"

    # 2. Real concurrent edit causes `:uuid_mismatch`, preserves user edit, and deletes losing prepared blob.
    concurrent_user_edit = """
    ## 主人档案
    - 常驻城市：杭州
    - 长期兴趣：Switch 2
    - 刚刚手写的重要补充，绝对不能被旧快照覆盖
    """

    DraftLLM.mode(
      {:custom,
       fn _messages, _opts ->
         write_user_md!(agent, concurrent_user_edit)

         {:final,
          Jason.encode!(%{
            "entries" => [
              %{"kind" => "location", "text" => "上海", "evidence" => ["facts"]},
              %{
                "kind" => "interest",
                "text" => "长期关注 FGO 最新联动",
                "evidence" => ["facts"],
                "watch" => ["term:FGO"]
              }
            ]
          })}
       end}
    )

    blobs_before =
      S3.Fake.dump()
      |> Map.keys()
      |> Enum.filter(&String.starts_with?(&1, "blobs/"))
      |> MapSet.new()

    assert {:error, :uuid_mismatch} = perform_job(MemberPortrait, %{"profile_id" => profile.id})

    assert {:ok, persisted_after_conflict} = AgentWorkspace.read(agent, MemberPortrait.path())
    assert persisted_after_conflict == concurrent_user_edit

    # Only the concurrent user edit's blob (created inside the callback) was added; the losing prepared blob was discarded.
    {:ok, winning_entry} = AgentWorkspace.entry(agent, MemberPortrait.path())
    winning_blob_key = Keys.blob(winning_entry["ref"]["uuid"])

    blobs_after =
      S3.Fake.dump()
      |> Map.keys()
      |> Enum.filter(&String.starts_with?(&1, "blobs/"))
      |> MapSet.new()

    assert MapSet.difference(blobs_after, blobs_before) == MapSet.new([winning_blob_key])
  end

  test "R1 P1-4: same-day delete-then-recreate and VFS copy restore of an older UUID still persist updated portrait" do
    now = SystemsClock.utc_now()
    {_user, workspace, profile, _token} = generation_fixture!()
    agent = workspace["router_agent_id"]
    issue_storage_credits!(workspace, now)

    # Case A: missing -> write B -> delete -> same-day refresh again MUST actually write user.md on disk.
    write_user_md!(
      agent,
      """
      ## 主人档案
      - 常驻城市：上海
      - 长期兴趣：FGO
      """
    )

    # Keep a backup copy with the exact original UUID before refresh mutates user.md.
    copy_file!(agent, MemberPortrait.path(), "/memory/semantic/user.bak.md")
    {:ok, original_entry} = AgentWorkspace.entry(agent, MemberPortrait.path())

    fgo_llm =
      {:custom,
       fn _messages, _opts ->
         {:final,
          Jason.encode!(%{
            "entries" => [
              %{"kind" => "location", "text" => "上海", "evidence" => ["facts"]},
              %{
                "kind" => "interest",
                "text" => "长期关注 FGO 线下活动",
                "evidence" => ["facts"],
                "watch" => ["term:FGO"]
              }
            ]
          })}
       end}

    DraftLLM.mode(fgo_llm)
    assert :ok = perform_job(MemberPortrait, %{"profile_id" => profile.id})
    assert {:ok, first_body} = AgentWorkspace.read(agent, MemberPortrait.path())
    assert first_body =~ "term:FGO"

    # Restore exact same UUID snapshot A via VFS copy -> same-day A -> B refresh MUST NOT be swallowed.
    copy_file!(agent, "/memory/semantic/user.bak.md", MemberPortrait.path())
    {:ok, restored_entry} = AgentWorkspace.entry(agent, MemberPortrait.path())
    assert restored_entry["ref"]["uuid"] == original_entry["ref"]["uuid"]

    DraftLLM.mode(fgo_llm)
    assert :ok = perform_job(MemberPortrait, %{"profile_id" => profile.id})
    assert {:ok, after_restore_body} = AgentWorkspace.read(agent, MemberPortrait.path())
    assert after_restore_body =~ "<!-- comma:portrait"
    assert after_restore_body =~ "term:FGO"

    # Case B: delete user.md completely (missing) and write from persona evidence twice on the same day.
    delete_user_md!(agent)
    assert {:error, :not_found} = AgentWorkspace.read(agent, MemberPortrait.path())

    op_persona = "test:agent_md:#{SystemsRuntime.Proc.unique_integer([:positive])}"

    {:ok, persona_ev} =
      AgentWorkspace.prepare_write(agent, "/memory/semantic/agent.md", "你的设定围绕 Switch 2 展开")

    {:ok, _} = AgentActor.commit_workspace_operation(agent, op_persona, %{}, [persona_ev])

    persona_llm =
      {:custom,
       fn _messages, _opts ->
         {:final,
          Jason.encode!(%{
            "entries" => [
              %{
                "kind" => "interest",
                "text" => "喜欢 Switch 2",
                "evidence" => ["persona"],
                "watch" => ["term:Switch 2"]
              }
            ]
          })}
       end}

    DraftLLM.mode(persona_llm)
    assert :ok = perform_job(MemberPortrait, %{"profile_id" => profile.id})
    assert {:ok, created_once} = AgentWorkspace.read(agent, MemberPortrait.path())
    assert created_once =~ "term:Switch 2"

    # Delete user.md again on the same day and refresh -> MUST recreate user.md instead of returning cached ok.
    delete_user_md!(agent)
    assert {:error, :not_found} = AgentWorkspace.read(agent, MemberPortrait.path())

    DraftLLM.mode(persona_llm)
    assert :ok = perform_job(MemberPortrait, %{"profile_id" => profile.id})
    assert {:ok, recreated} = AgentWorkspace.read(agent, MemberPortrait.path())
    assert recreated =~ "<!-- comma:portrait"
    assert recreated =~ "term:Switch 2"
  end
end
