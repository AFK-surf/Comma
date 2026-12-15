defmodule SalixIM.ConversationParticipantActivityTest do
  use SystemsClock.Case, async: true

  alias SalixIM.ConversationParticipantActivity

  test "projects only the provider of the current active work without exposing source identities" do
    for provider <- ["wechat", "telegram", "signal"] do
      snapshot = %{
        "state" => "active",
        "status" => "is thinking...",
        "updated_at" => 1,
        "_active_source_message_ids" => [
          "im_provider:#{provider}:private-connect:event-one",
          "im_provider:#{provider}:private-connect:event-two"
        ]
      }

      assert project(snapshot) == %{
               "state" => "active",
               "status" => "is thinking...",
               "updated_at" => 1,
               "working_provider" => provider
             }

      for state <- ["stopped", "error"] do
        refute Map.has_key?(project(%{snapshot | "state" => state}), "working_provider")
      end

      # A local or mixed activation must replace the preceding channel label.
      for sources <- [
            [],
            ["groupconv:local:message:participant"],
            ["im_provider:wechat:c:1", "im_provider:telegram:c:2"],
            ["im_provider:signal:c:sender:1", "im_provider:telegram:c:2"],
            ["im_provider:wechat:c:1", "local"],
            ["im_provider:wechat::"]
          ] do
        refute Map.has_key?(
                 project(%{snapshot | "_active_source_message_ids" => sources}),
                 "working_provider"
               )
      end
    end
  end

  test "a running tool call names its tool; only another wait is waiting; both say when they began" do
    snapshot = %{"state" => "active", "status" => "is waiting...", "updated_at" => 1}

    tool =
      project(Map.put(snapshot, "wait", %{"tool_name" => "web.search", "started_at_ms" => 7}))

    assert tool["wait_tool"] == "web.search"
    assert tool["wait_started_at"] == 7
    refute Map.has_key?(tool, "waiting")

    wait = project(Map.put(snapshot, "wait", %{"reason" => "private", "started_at_ms" => 42}))
    assert wait["waiting"] == true
    assert wait["wait_started_at"] == 42
    refute Map.has_key?(wait, "wait_tool")
    refute inspect(wait) =~ "private"

    stopped =
      project(%{snapshot | "state" => "stopped"} |> Map.put("wait", %{"tool_name" => "x"}))

    refute Map.has_key?(stopped, "wait_tool")
  end

  test "status_result never leaks internal _conversation_sources to external clients" do
    snapshot = %{
      "state" => "error",
      "status" => "rate limited",
      "updated_at" => 123,
      "issue" => "rate_limited",
      "_active_source_message_ids" => ["groupconv:cnv1:msg1:ptp1"],
      "_conversation_sources" => %{
        "ptp1" => %{"conversation_id" => "cnv1", "seq" => 1}
      }
    }

    result = ConversationParticipantActivity.status_result("group", "cnv1", "ptp1", snapshot)
    refute Map.has_key?(result, "_conversation_sources")
    refute Map.has_key?(result["activity"], "_conversation_sources")
    refute Map.has_key?(result["activity"], "_active_source_message_ids")
    assert result["activity"]["state"] == "error"
    assert result["activity"]["issue"] == "rate_limited"
  end

  test "status_result computes active_sources_match_participant and projects scoped execution_activity without relaxing presentation_activity" do
    task_id = SalixStore.Ids.new_conversation_id()
    home_id = SalixStore.Ids.new_conversation_id()
    worker_ptp = SalixStore.Ids.new_participant_id()
    other_ptp = SalixStore.Ids.new_participant_id()
    msg_id = SalixStore.Ids.new_message_id()

    {:ok, task_source} =
      SalixIM.ConversationSourceIdentity.encode(task_id, msg_id, worker_ptp)

    {:ok, home_source} =
      SalixIM.ConversationSourceIdentity.encode(home_id, msg_id, worker_ptp)

    {:ok, other_ptp_source} =
      SalixIM.ConversationSourceIdentity.encode(task_id, msg_id, other_ptp)

    unscoped_exec = %{
      "phase" => "execution",
      "status" => "running",
      "summary_class" => "public",
      "tool_name" => "web.search",
      "goal" => "Searching release notes",
      "target" => "elixir otp 29",
      "updated_at" => 123
    }

    # Unscoped agent_task execution event is projected to execution_activity when active sources match,
    # while presentation_activity stays nil (exact_scope? untouched).
    matched =
      ConversationParticipantActivity.status_result(
        "grp_1",
        task_id,
        worker_ptp,
        ConversationParticipantActivity.session_snapshot(
          %{
            "state" => "active",
            "status" => "is executing a tool...",
            "updated_at" => 123,
            "_active_source_message_ids" => [task_source]
          },
          unscoped_exec,
          nil
        )
      )

    assert matched["active_sources_match_participant"] == true
    assert matched["presentation_activity"] == nil
    assert matched["execution_activity"]["tool_name"] == "web.search"
    assert matched["execution_activity"]["goal"] == "Searching release notes"
    assert matched["execution_activity"]["target"] == "elixir otp 29"

    # Explicit scope mismatch is rejected even when active_sources_match_participant is true.
    mismatched_scope =
      ConversationParticipantActivity.status_result(
        "grp_1",
        task_id,
        worker_ptp,
        ConversationParticipantActivity.session_snapshot(
          %{
            "state" => "active",
            "status" => "is executing a tool...",
            "updated_at" => 123,
            "_active_source_message_ids" => [task_source]
          },
          Map.put(unscoped_exec, "conversation_id", home_id),
          nil
        )
      )

    assert mismatched_scope["active_sources_match_participant"] == true
    refute Map.has_key?(mismatched_scope, "execution_activity")

    # Foreign, Telegram, other-participant, mixed, or empty sources never match and never expose execution_activity.
    for bad_sources <- [
          [],
          [home_source],
          [other_ptp_source],
          ["im_provider:telegram:conn_1:ev_1"],
          [task_source, home_source],
          [task_source, "im_provider:telegram:conn_1:ev_1"]
        ] do
      rejected =
        ConversationParticipantActivity.status_result(
          "grp_1",
          task_id,
          worker_ptp,
          ConversationParticipantActivity.session_snapshot(
            %{
              "state" => "active",
              "status" => "is executing a tool...",
              "updated_at" => 123,
              "_active_source_message_ids" => bad_sources
            },
            unscoped_exec,
            nil
          )
        )

      assert rejected["active_sources_match_participant"] == false
      refute Map.has_key?(rejected, "execution_activity")
    end

    truncated =
      ConversationParticipantActivity.status_result(
        "grp_1",
        task_id,
        worker_ptp,
        ConversationParticipantActivity.session_snapshot(
          %{
            "state" => "active",
            "status" => "is executing a tool...",
            "updated_at" => 123,
            "_active_source_message_ids" => [task_source],
            "_active_sources_truncated" => true
          },
          unscoped_exec,
          nil
        )
      )

    assert truncated["active_sources_match_participant"] == false
    refute Map.has_key?(truncated, "execution_activity")
  end

  defp project(snapshot, conversation_id \\ "conversation") do
    ConversationParticipantActivity.status_result(
      "group",
      conversation_id,
      "participant",
      snapshot
    )["activity"]
  end

  defp source(conversation_id, n) do
    {:ok, source} =
      SalixIM.ConversationSourceIdentity.encode(
        conversation_id,
        "msg1_#{1_000_000_000_000_000_000 + n}",
        "ptp1_1000000000000000001"
      )

    source
  end
end
