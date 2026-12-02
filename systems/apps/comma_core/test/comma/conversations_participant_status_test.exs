defmodule Comma.ConversationsParticipantStatusTest do
  @moduledoc """
  The Participant status is the durable half of a failed turn: when a model
  request dies before committing an assistant message the runtime settles the
  session's own activity to `error` with a stable reason code, and chat keys
  localized copy off that code. Publishing it is what lets the client say
  "could not connect to the model" instead of echoing the runtime's English
  text — or, before this, showing nothing at all.
  """
  use SystemsClock.Case, async: true

  @stream_context %{participant_id: "ptp_1", conversation_id: "cnv_1"}

  test "publishes a channel only for active work and supported providers" do
    for provider <- ["wechat", "telegram", "signal", "unknown"],
        state <- ["active", "stopped", "error"] do
      public =
        Comma.Conversations.public_participant_status(
          %{
            "state" => state,
            "status" => "status",
            "updated_at" => 1,
            "working_provider" => provider
          },
          @stream_context
        )

      assert public["working_provider"] ==
               if(state == "active" and provider in ["wechat", "telegram", "signal"],
                 do: provider,
                 else: nil
               )
    end
  end

  test "publishes bounded funding detail only for an error funding stop" do
    detail = %{
      "source" => "anthropic",
      "profile_id" => "prof_1-A",
      "profile_name" => "Team Claude key",
      "reset_at" => 1_790_000_000,
      "credits" => true,
      "message" => "provider text"
    }

    public =
      Comma.Conversations.public_participant_status(
        %{
          "state" => "error",
          "status" => "error",
          "updated_at" => 1,
          "issue" => "provider_quota_exhausted",
          "issue_detail" => detail
        },
        @stream_context
      )

    assert public["issue_detail"] == Map.delete(detail, "message")

    for {issue, bad} <- [
          {"model_connection_failed", detail},
          {"provider_quota_exhausted",
           %{"source" => "Bad Source!", "profile_name" => "line\nbreak", "reset_at" => -1}}
        ] do
      public =
        Comma.Conversations.public_participant_status(
          %{
            "state" => "error",
            "status" => "error",
            "updated_at" => 1,
            "issue" => issue,
            "issue_detail" => bad
          },
          @stream_context
        )

      refute Map.has_key?(public, "issue_detail")
    end
  end

  test "publishes the tool a call runs and when a wait began only for active work" do
    for state <- ["active", "stopped", "error"] do
      tool =
        Comma.Conversations.public_participant_status(
          %{
            "state" => state,
            "status" => "status",
            "updated_at" => 1,
            "wait_tool" => "cloud_vm.start",
            "wait_started_at" => 1_780_000_000_000
          },
          @stream_context
        )

      assert tool["wait_tool"] == if(state == "active", do: "cloud_vm.start")
      assert tool["wait_started_at"] == if(state == "active", do: 1_780_000_000_000)
      refute Map.has_key?(tool, "waiting")

      wait =
        Comma.Conversations.public_participant_status(
          %{
            "state" => state,
            "status" => "status",
            "updated_at" => 1,
            "waiting" => true,
            "wait_started_at" => 1_780_000_000_000
          },
          @stream_context
        )

      assert wait["wait_started_at"] == if(state == "active", do: 1_780_000_000_000)
    end

    # A start without a wait or a tool, or an oversized tool name, is not published.
    public =
      Comma.Conversations.public_participant_status(
        %{
          "state" => "active",
          "status" => "status",
          "updated_at" => 1,
          "wait_started_at" => 1,
          "wait_tool" => String.duplicate("a", 129)
        },
        @stream_context
      )

    refute Map.has_key?(public, "wait_started_at")
    refute Map.has_key?(public, "wait_tool")
  end

  test "publishes the reason code for an error activity" do
    public =
      Comma.Conversations.public_participant_status(
        %{
          "state" => "error",
          "status" => "error: the model request failed",
          "updated_at" => 1_780_000_000.0,
          "issue" => "model_connection_failed"
        },
        @stream_context
      )

    assert public["state"] == "error"
    assert public["issue"] == "model_connection_failed"
  end

  test "clears stale insufficient_credits error only when original funding account and settlement recover" do
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(BillingCore.Repo)
    account_id = "comma-ba-wsp_stale_credits_#{SystemsRuntime.Proc.unique_integer([:positive])}"
    other_account_id = "comma-ba-wsp_other_#{SystemsRuntime.Proc.unique_integer([:positive])}"

    for {acct, owner} <- [{account_id, "wsp_stale_credits"}, {other_account_id, "wsp_other"}] do
      :ok =
        BillingCore.Accounts.ensure_account(%{
          repo: BillingCore.Repo,
          billing_account_id: acct,
          surface: "comma",
          product_owner_type: "workspace",
          product_owner_id: owner
        })
    end

    activity = %{
      "state" => "error",
      "status" => "error: out of credits",
      "updated_at" => 1_780_000_000.0,
      "issue" => "insufficient_credits",
      "issue_detail" => %{
        "billing_account_id" => account_id,
        "settlement" => "default"
      }
    }

    context =
      Map.put(@stream_context, :workspace, %{
        "id" => "wsp_stale_credits",
        "billing_account_id" => account_id
      })

    # Still at 0 credits: keep insufficient_credits error.
    exhausted = Comma.Conversations.public_participant_status(activity, context)
    assert exhausted["state"] == "error"
    assert exhausted["issue"] == "insufficient_credits"
    refute Map.has_key?(exhausted, "issue_detail")

    # Unlimited entitlement with 0 spendable credits: default settlement recovers,
    # while a deduct-settled refusal stays blocked because a deduct retry would still fail.
    now = SystemsClock.utc_now()

    {:ok, _unlimited_grant} =
      BillingCore.Credits.issue_grant(%{
        repo: BillingCore.Repo,
        billing_account_id: account_id,
        credits: 0,
        valid_from: DateTime.add(now, -60, :second),
        expires_at: DateTime.add(now, 86_400, :second),
        source_type: "manual_contract",
        source_id: "sub_unlimited_test",
        source_event_id: "evt_unlimited_test",
        idempotency_key: "grant:#{account_id}:unlimited",
        policy_snapshot:
          BillingCore.Entitlements.Policy.normalize!(%{
            "usage_credits" => %{"mode" => "unlimited_metered"}
          })
      })

    deduct_activity =
      put_in(activity, ["issue_detail", "settlement"], "deduct")

    deduct_still_blocked = Comma.Conversations.public_participant_status(deduct_activity, context)
    assert deduct_still_blocked["state"] == "error"
    assert deduct_still_blocked["issue"] == "insufficient_credits"

    default_recovered_by_unlimited =
      Comma.Conversations.public_participant_status(activity, context)

    assert default_recovered_by_unlimited["state"] == "stopped"
    assert default_recovered_by_unlimited["status"] == ""
    refute Map.has_key?(default_recovered_by_unlimited, "issue")

    # Issue spendable LLM credits: deduct-settled refusal also recovers now.
    {:ok, _grant} =
      BillingCore.Credits.issue_grant(%{
        repo: BillingCore.Repo,
        billing_account_id: account_id,
        credits: 50_000_000,
        valid_from: DateTime.add(now, -60, :second),
        expires_at: DateTime.add(now, 86_400, :second),
        source_type: "redeem_subscription_cycle",
        source_id: "sub_stale_test",
        source_event_id: "evt_stale_test",
        idempotency_key: "grant:#{account_id}:1",
        policy_snapshot: %{"usage_mode" => "metered", "pays_for" => ["llm"]}
      })

    deduct_recovered = Comma.Conversations.public_participant_status(deduct_activity, context)
    assert deduct_recovered["state"] == "stopped"
    assert deduct_recovered["status"] == ""
    assert deduct_recovered["updated_at"] == 1_780_000_000.0
    refute Map.has_key?(deduct_recovered, "issue")
    refute Map.has_key?(deduct_recovered, "issue_detail")

    # Missing recheck conditions (missing issue_detail, billing_account_id, or settlement)
    # must fail closed and retain insufficient_credits even when workspace credits are positive.
    for incomplete <- [
          Map.delete(activity, "issue_detail"),
          Map.put(activity, "issue_detail", %{"workspace_id" => "wsp_stale_credits"}),
          Map.put(activity, "issue_detail", %{"billing_account_id" => account_id}),
          Map.put(activity, "issue_detail", %{"settlement" => "default"})
        ] do
      kept = Comma.Conversations.public_participant_status(incomplete, context)
      assert kept["state"] == "error"
      assert kept["issue"] == "insufficient_credits"
    end

    # Non-credits errors are never cleared even when workspace has credits.
    other_error =
      Comma.Conversations.public_participant_status(
        %{activity | "issue" => "provider_quota_exhausted"},
        context
      )

    assert other_error["state"] == "error"
    assert other_error["issue"] == "provider_quota_exhausted"

    # Task participant statuses recheck per unique {billing_account_id, settlement}:
    # recovered account clears while an exhausted original funding account stays in error.
    other_account_activity =
      put_in(activity, ["issue_detail", "billing_account_id"], other_account_id)

    task_payload =
      Comma.Conversations.task_participant_statuses(%{
        group_id: "grp_1",
        conversation_id: "cnv_1",
        workspace: %{"id" => "wsp_stale_credits", "billing_account_id" => account_id},
        task_participants: %{
          "ptp_1" => %{
            conversation_id: "cnv_1",
            participant_id: "ptp_1",
            actor_id: "actor_1",
            actor_role: "worker",
            name: "Worker",
            workspace: %{"id" => "wsp_stale_credits", "billing_account_id" => account_id},
            status: %{"activity" => deduct_activity}
          },
          "ptp_2" => %{
            conversation_id: "cnv_1",
            participant_id: "ptp_2",
            actor_id: "actor_2",
            actor_role: "worker",
            name: "Other Worker",
            workspace: %{"id" => "wsp_stale_credits", "billing_account_id" => account_id},
            status: %{"activity" => other_account_activity}
          }
        },
        worker_sessions: [
          %{
            conversation_id: "cnv_1",
            participant_id: "ptp_1",
            actor_id: "actor_1",
            slot: "lead",
            label: "Worker",
            name: "Worker",
            is_primary: true,
            owner_pid: self(),
            model: nil,
            runtime: nil,
            workspace: %{"id" => "wsp_stale_credits", "billing_account_id" => account_id},
            status: %{"activity" => deduct_activity}
          }
        ]
      })

    assert [
             %{"participant_id" => "ptp_1", "state" => "stopped", "status" => ""} = p1,
             %{
               "participant_id" => "ptp_2",
               "state" => "error",
               "issue" => "insufficient_credits"
             }
           ] = task_payload["participants"]

    refute Map.has_key?(p1, "issue")
    assert [%{"state" => "stopped", "status" => ""} = ws] = task_payload["worker_sessions"]
    refute Map.has_key?(ws, "issue")

    # Team workspace accounts without active cap/pool admission remain in insufficient_credits (fail-closed).
    team_account_id =
      BillingCore.TeamWorkspacePools.member_billing_account_id(
        "wsp_team_#{SystemsRuntime.Proc.unique_integer([:positive])}"
      )

    team_context =
      Map.put(@stream_context, :workspace, %{
        "id" => "wsp_team",
        "billing_account_id" => team_account_id
      })

    team_stop =
      Comma.Conversations.public_participant_status(
        Map.put(activity, "issue_detail", %{
          "exhaustion_scope" => "team_member_cap",
          "workspace_id" => "wsp_team",
          "billing_account_id" => team_account_id,
          "settlement" => "default"
        }),
        team_context
      )

    assert team_stop["state"] == "error"
    assert team_stop["issue"] == "insufficient_credits"
  end
end
