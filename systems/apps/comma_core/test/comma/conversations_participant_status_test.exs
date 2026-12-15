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

  test "publishes subscription_authentication_required detail and clears it once reauthorized" do
    tenant = SalixStore.Ids.new_tenant_id()
    account_id = SalixAgent.SubscriptionStore.id()
    other_id = SalixAgent.SubscriptionStore.id()

    {:ok, expired} =
      SalixAgent.SubscriptionStore.create(tenant, %{
        "id" => account_id,
        "credential" => "subscription",
        "source" => "claude",
        "name" => "Team Claude",
        "email" => "lin@example.com",
        "status" => "login",
        "disabled" => false
      })

    {:ok, _other_expired} =
      SalixAgent.SubscriptionStore.create(tenant, %{
        "id" => other_id,
        "credential" => "subscription",
        "source" => "codex",
        "name" => "Team Codex",
        "email" => "sam@example.com",
        "status" => "login",
        "disabled" => false
      })

    activity = %{
      "state" => "error",
      "status" => "error: the model subscription needs reauthorization in Settings > Model & API",
      "updated_at" => 1_780_000_000.0,
      "issue" => "subscription_authentication_required",
      "issue_detail" => %{
        "source" => "claude",
        "profile_id" => account_id,
        "profile_name" => "Team Claude"
      }
    }

    workspace = %{"id" => "wsp_sub_reauth", "salix_tenant_id" => tenant}
    context = Map.put(@stream_context, :workspace, workspace)

    # While still requiring sign-in: keep error and expose bounded funding detail.
    still_expired = Comma.Conversations.public_participant_status(activity, context)
    assert still_expired["state"] == "error"
    assert still_expired["issue"] == "subscription_authentication_required"

    assert still_expired["issue_detail"] == %{
             "source" => "claude",
             "profile_id" => account_id,
             "profile_name" => "Team Claude"
           }

    # Reauthorized while disabled: fail closed and keep error.
    {:ok, disabled_ok} =
      SalixAgent.SubscriptionStore.update(
        tenant,
        Map.merge(expired, %{"status" => "ok", "disabled" => true}),
        expired["version"]
      )

    disabled_status = Comma.Conversations.public_participant_status(activity, context)
    assert disabled_status["state"] == "error"
    assert disabled_status["issue"] == "subscription_authentication_required"

    # Reauthorized and enabled: clear stale error to stopped.
    {:ok, _active} =
      SalixAgent.SubscriptionStore.update(
        tenant,
        Map.merge(disabled_ok, %{"status" => "ok", "disabled" => false}),
        disabled_ok["version"]
      )

    recovered = Comma.Conversations.public_participant_status(activity, context)
    assert recovered["state"] == "stopped"
    assert recovered["status"] == ""
    assert recovered["updated_at"] == 1_780_000_000.0
    refute Map.has_key?(recovered, "issue")
    refute Map.has_key?(recovered, "issue_detail")

    # Missing profile_id or tenant fails closed.
    for {incomplete_activity, incomplete_ctx} <- [
          {Map.delete(activity, "issue_detail"), context},
          {Map.put(activity, "issue_detail", %{"source" => "claude"}), context},
          {activity, @stream_context}
        ] do
      kept = Comma.Conversations.public_participant_status(incomplete_activity, incomplete_ctx)
      assert kept["state"] == "error"
      assert kept["issue"] == "subscription_authentication_required"
    end

    # Task participant statuses recheck per unique {tenant_id, profile_id}:
    # recovered account clears while another still-expired account stays in error.
    other_activity =
      put_in(activity, ["issue_detail"], %{
        "source" => "codex",
        "profile_id" => other_id,
        "profile_name" => "Team Codex"
      })

    stream_ctx = %{
      group_id: "grp_1",
      conversation_id: "cnv_1",
      workspace: workspace,
      task_participants: %{
        "ptp_1" => %{
          conversation_id: "cnv_1",
          participant_id: "ptp_1",
          actor_id: "actor_1",
          actor_role: "worker",
          name: "Worker",
          workspace: workspace,
          status: %{"activity" => activity}
        },
        "ptp_2" => %{
          conversation_id: "cnv_1",
          participant_id: "ptp_2",
          actor_id: "actor_2",
          actor_role: "worker",
          name: "Other Worker",
          workspace: workspace,
          status: %{"activity" => other_activity}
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
          workspace: workspace,
          status: %{"activity" => activity}
        }
      ]
    }

    task_payload = Comma.Conversations.task_participant_statuses(stream_ctx)

    assert [
             %{"participant_id" => "ptp_1", "state" => "stopped", "status" => ""} = p1,
             %{
               "participant_id" => "ptp_2",
               "state" => "error",
               "issue" => "subscription_authentication_required",
               "issue_detail" => %{"profile_id" => ^other_id}
             }
           ] = task_payload["participants"]

    refute Map.has_key?(p1, "issue")
    assert [%{"state" => "stopped", "status" => ""} = ws] = task_payload["worker_sessions"]
    refute Map.has_key?(ws, "issue")

    # recheck_subscription_auth/1 reports transition once and is a no-op until recovery state changes again.
    {next_ctx, true} = Comma.Conversations.recheck_subscription_auth(stream_ctx)
    {emitted, next_ctx} = Comma.Conversations.task_participant_statuses_with_state(next_ctx)

    assert [
             %{"participant_id" => "ptp_1", "state" => "stopped"},
             %{"participant_id" => "ptp_2", "issue" => "subscription_authentication_required"}
           ] = emitted["participants"]

    assert {^next_ctx, false} = Comma.Conversations.recheck_subscription_auth(next_ctx)
  end

  test "unpinned subscription_authentication_required clears when sibling account recovers or refreshes without leaking scope" do
    tenant = SalixStore.Ids.new_tenant_id()
    account_a = SalixAgent.SubscriptionStore.id()
    account_b = SalixAgent.SubscriptionStore.id()

    {:ok, _} =
      SalixAgent.SubscriptionStore.create(tenant, %{
        "id" => account_a,
        "credential" => "subscription",
        "source" => "claude",
        "name" => "Claude A",
        "email" => "lin@example.com",
        "status" => "login",
        "disabled" => false
      })

    {:ok, expired_b} =
      SalixAgent.SubscriptionStore.create(tenant, %{
        "id" => account_b,
        "credential" => "subscription",
        "source" => "claude",
        "name" => "Claude B",
        "email" => "sam@example.com",
        "status" => "login",
        "disabled" => false
      })

    base_activity = %{
      "state" => "error",
      "status" => "error: the model subscription needs reauthorization in Settings > Model & API",
      "updated_at" => 1_780_000_000.0,
      "issue" => "subscription_authentication_required",
      "issue_detail" => %{
        "source" => "claude",
        "profile_id" => account_a,
        "profile_name" => "Claude A"
      }
    }

    unpinned_activity =
      Map.put(base_activity, "subscription_auth_scope", %{"pinned" => false})

    pinned_activity =
      Map.put(base_activity, "subscription_auth_scope", %{"pinned" => true})

    context =
      Map.put(@stream_context, :workspace, %{"id" => "wsp_pool", "salix_tenant_id" => tenant})

    still_err = Comma.Conversations.public_participant_status(unpinned_activity, context)
    assert still_err["state"] == "error"
    refute Map.has_key?(still_err, "subscription_auth_scope")
    refute Map.has_key?(still_err["issue_detail"], "pinned")

    {:ok, ok_b} =
      SalixAgent.SubscriptionStore.update(
        tenant,
        Map.put(expired_b, "status", "ok"),
        expired_b["version"]
      )

    {:ok, _refreshing_b} =
      SalixAgent.SubscriptionStore.update_background(
        tenant,
        Map.merge(ok_b, %{
          "status" => "login",
          "refresh_deadline" => SystemsClock.system_time(:second) + 60
        }),
        ok_b["version"]
      )

    recovered_unpinned = Comma.Conversations.public_participant_status(unpinned_activity, context)
    assert recovered_unpinned["state"] == "stopped"
    assert recovered_unpinned["status"] == ""
    refute Map.has_key?(recovered_unpinned, "issue")

    kept_pinned = Comma.Conversations.public_participant_status(pinned_activity, context)
    assert kept_pinned["state"] == "error"
    assert kept_pinned["issue"] == "subscription_authentication_required"
  end

  test "Participant projection preserves subscription_auth_scope and open SSE re-surfaces error after rejected refresh" do
    tenant = SalixStore.Ids.new_tenant_id()
    account_a = SalixAgent.SubscriptionStore.id()
    account_b = SalixAgent.SubscriptionStore.id()

    {:ok, _} =
      SalixAgent.SubscriptionStore.create(tenant, %{
        "id" => account_a,
        "credential" => "subscription",
        "source" => "codex",
        "name" => "Codex A",
        "email" => "lin@example.com",
        "status" => "login",
        "disabled" => false
      })

    {:ok, expired_b} =
      SalixAgent.SubscriptionStore.create(tenant, %{
        "id" => account_b,
        "credential" => "subscription",
        "source" => "codex",
        "name" => "Codex B",
        "email" => "sam@example.com",
        "status" => "login",
        "disabled" => false
      })

    session_activity =
      SalixAgent.SessionActivity.project(%{
        "status" => "failed",
        "updated_at" => 1_780_000_000.0,
        "issue" => "subscription_authentication_required",
        "funding" => %{
          "source" => "codex",
          "profile_id" => account_a,
          "profile_name" => "Codex A",
          "pinned" => false,
          "model" => "gpt-5"
        }
      })

    participant_status =
      SalixIM.ConversationParticipantActivity.status_result(
        "grp_1",
        "cnv_1",
        "ptp_1",
        session_activity
      )

    assert participant_status["activity"]["subscription_auth_scope"] == %{
             "pinned" => false,
             "model" => "gpt-5"
           }

    stream_ctx = %{
      group_id: "grp_1",
      conversation_id: "cnv_1",
      task_participants: %{
        "ptp_1" => %{
          group_id: "grp_1",
          conversation_id: "cnv_1",
          participant_id: "ptp_1",
          name: "Worker",
          actor_id: "agt_1",
          actor_role: "worker",
          workspace: %{"id" => "wsp_sse", "salix_tenant_id" => tenant},
          status: participant_status
        }
      },
      worker_sessions: []
    }

    # Initial SSE snapshot: error (both A and B signed out).
    {initial_payload, sse_ctx} =
      Comma.Conversations.task_participant_statuses_with_state(stream_ctx)

    assert hd(initial_payload["participants"])["state"] == "error"
    assert hd(initial_payload["participants"])["issue"] == "subscription_authentication_required"
    refute Map.has_key?(hd(initial_payload["participants"]), "subscription_auth_scope")

    # Reauthorize B and enter in-flight refresh (status: "login" + future refresh_deadline).
    {:ok, ok_b} =
      SalixAgent.SubscriptionStore.update(
        tenant,
        Map.put(expired_b, "status", "ok"),
        expired_b["version"]
      )

    {:ok, refreshing_b} =
      SalixAgent.SubscriptionStore.update_background(
        tenant,
        Map.merge(ok_b, %{
          "status" => "login",
          "refresh_deadline" => SystemsClock.system_time(:second) + 60
        }),
        ok_b["version"]
      )

    {sse_ctx, true} = Comma.Conversations.recheck_subscription_auth(sse_ctx)

    {recovered_payload, sse_ctx} =
      Comma.Conversations.task_participant_statuses_with_state(sse_ctx)

    assert hd(recovered_payload["participants"])["state"] == "stopped"
    assert {^sse_ctx, false} = Comma.Conversations.recheck_subscription_auth(sse_ctx)

    # Background refresh is rejected: open SSE MUST transition back to error, matching a fresh read!
    {:ok, _failed_b} =
      SalixAgent.SubscriptionStore.update_background(
        tenant,
        Map.merge(refreshing_b, %{"status" => "login", "refresh_deadline" => nil}),
        refreshing_b["version"]
      )

    {sse_ctx, true} = Comma.Conversations.recheck_subscription_auth(sse_ctx)

    {re_errored_payload, sse_ctx} =
      Comma.Conversations.task_participant_statuses_with_state(sse_ctx)

    fresh_payload = Comma.Conversations.task_participant_statuses(stream_ctx)

    assert hd(re_errored_payload["participants"])["state"] == "error"

    assert hd(re_errored_payload["participants"])["issue"] ==
             "subscription_authentication_required"

    assert re_errored_payload == fresh_payload
    assert {^sse_ctx, false} = Comma.Conversations.recheck_subscription_auth(sse_ctx)
  end

  test "task_participant_statuses keeps async-tool workers active and exposes bounded public tool fields" do
    started_at = 1_780_000_000_000
    task_id = SalixStore.Ids.new_conversation_id()
    worker_ptp = SalixStore.Ids.new_participant_id()
    wait_ptp = SalixStore.Ids.new_participant_id()
    msg_id = SalixStore.Ids.new_message_id()

    {:ok, worker_source} =
      SalixIM.ConversationSourceIdentity.encode(task_id, msg_id, worker_ptp)

    worker_status =
      SalixIM.ConversationParticipantActivity.status_result(
        "grp_1",
        task_id,
        worker_ptp,
        %{
          "state" => "active",
          "status" => "Running tool",
          "updated_at" => 10,
          "_active_source_message_ids" => [worker_source],
          "_wait_tool_call_id" => "call_read_1",
          "wait" => %{
            "tool_name" => "web.read_pages",
            "tool_call_id" => "call_read_1",
            "started_at_ms" => started_at
          },
          "_participant_realtime" => %{
            "activity" => %{
              "agent_group_id" => "grp_1",
              "conversation_id" => task_id,
              "participant_id" => worker_ptp,
              "phase" => "execution",
              "status" => "running",
              "summary_class" => "public",
              "tool_name" => "web.read_pages",
              "tool_call_id" => "call_read_1",
              "goal" => "Reading release notes",
              "target" => "docs.example.com"
            }
          }
        }
      )

    waiting_worker_status =
      SalixIM.ConversationParticipantActivity.status_result(
        "grp_1",
        task_id,
        wait_ptp,
        %{
          "state" => "active",
          "status" => "Waiting",
          "updated_at" => 11,
          "wait" => %{"reason" => "waiting for user", "started_at_ms" => started_at}
        }
      )

    payload =
      Comma.Conversations.task_participant_statuses(%{
        group_id: "grp_1",
        conversation_id: task_id,
        task_participants: %{
          worker_ptp => %{
            conversation_id: task_id,
            participant_id: worker_ptp,
            actor_id: "agt_1",
            actor_role: "worker",
            name: "Worker",
            status: worker_status
          },
          wait_ptp => %{
            conversation_id: task_id,
            participant_id: wait_ptp,
            actor_id: "agt_2",
            actor_role: "worker",
            name: "Waiter",
            status: waiting_worker_status
          }
        },
        worker_sessions: [
          %{
            conversation_id: task_id,
            participant_id: worker_ptp,
            actor_id: "agt_1",
            slot: "lead",
            label: "Worker",
            name: "Worker",
            is_primary: true,
            owner_pid: self(),
            model: nil,
            runtime: nil,
            status: worker_status
          },
          %{
            conversation_id: task_id,
            participant_id: wait_ptp,
            actor_id: "agt_2",
            slot: "helper",
            label: "Waiter",
            name: "Waiter",
            is_primary: false,
            owner_pid: self(),
            model: nil,
            runtime: nil,
            status: waiting_worker_status
          }
        ]
      })

    assert [worker] = payload["participants"]
    assert worker["participant_id"] == worker_ptp
    assert worker["state"] == "active"
    assert worker["wait_tool"] == "web.read_pages"
    assert worker["wait_started_at"] == started_at
    assert worker["tool_name"] == "web.read_pages"
    assert worker["tool_goal"] == "Reading release notes"
    assert worker["tool_target"] == "docs.example.com"

    assert [
             %{"participant_id" => ^worker_ptp, "state" => "active"},
             %{"participant_id" => ^wait_ptp, "state" => "waiting"}
           ] = payload["worker_sessions"]
  end

  test "task_participant_statuses enforces privacy, scope, prose bounds, and state boundaries on tool fields" do
    started_at = 1_780_000_000_000
    too_long = String.duplicate("a", 513)

    router_shared_status = %{
      "activity" => %{
        "state" => "active",
        "status" => "Working",
        "updated_at" => 10,
        "wait_tool" => "web.search",
        "wait_started_at" => started_at,
        "working_conversation_ids" => ["cnv_home"]
      }
    }

    router_payload =
      Comma.Conversations.task_participant_statuses(%{
        group_id: "grp_1",
        conversation_id: "cnv_task",
        task_participants: %{
          "ptp_router" => %{
            conversation_id: "cnv_task",
            source_conversation_id: "cnv_task",
            participant_id: "ptp_router",
            actor_id: "agt_router",
            actor_role: "router",
            name: "Comma",
            status: router_shared_status
          }
        },
        worker_sessions: []
      })

    assert [router] = router_payload["participants"]
    assert router["state"] == "active"
    refute Map.has_key?(router, "wait_tool")
    refute Map.has_key?(router, "wait_started_at")

    for bad_presentation <- [
          %{
            "phase" => "execution",
            "status" => "running",
            "summary_class" => "generic",
            "tool_name" => "env.exec"
          },
          %{
            "phase" => "execution",
            "status" => "running",
            "summary_class" => "none",
            "tool_name" => "env.exec"
          },
          %{
            "phase" => "thinking",
            "status" => "running",
            "summary_class" => "public",
            "tool_name" => "env.exec"
          },
          %{
            "phase" => "execution",
            "status" => "completed",
            "summary_class" => "public",
            "tool_name" => "env.exec"
          },
          %{
            "phase" => "execution",
            "status" => "running",
            "summary_class" => "public",
            "tool_name" => "   "
          },
          %{
            "phase" => "execution",
            "status" => "running",
            "summary_class" => "public",
            "tool_name" => "env.exec",
            "goal" => too_long
          },
          %{
            "phase" => "execution",
            "status" => "running",
            "summary_class" => "public",
            "tool_name" => "env.exec",
            "target" => too_long
          }
        ] do
      payload =
        Comma.Conversations.task_participant_statuses(%{
          group_id: "grp_1",
          conversation_id: "cnv_task",
          task_participants: %{
            "ptp_1" => %{
              conversation_id: "cnv_task",
              participant_id: "ptp_1",
              actor_id: "agt_1",
              actor_role: "worker",
              name: "Worker",
              status: %{
                "activity" => %{"state" => "active", "status" => "Working", "updated_at" => 10},
                "presentation_activity" => bad_presentation
              }
            }
          },
          worker_sessions: []
        })

      assert [p] = payload["participants"]
      refute Map.has_key?(p, "tool_name")
      refute Map.has_key?(p, "tool_goal")
      refute Map.has_key?(p, "tool_target")
    end

    for state <- ["stopped", "error"] do
      payload =
        Comma.Conversations.task_participant_statuses(%{
          group_id: "grp_1",
          conversation_id: "cnv_task",
          task_participants: %{
            "ptp_1" => %{
              conversation_id: "cnv_task",
              participant_id: "ptp_1",
              actor_id: "agt_1",
              actor_role: "worker",
              name: "Worker",
              status: %{
                "activity" => %{
                  "state" => state,
                  "status" => state,
                  "updated_at" => 10,
                  "wait_tool" => "env.exec",
                  "wait_started_at" => started_at
                },
                "presentation_activity" => %{
                  "phase" => "execution",
                  "status" => "running",
                  "summary_class" => "public",
                  "tool_name" => "env.exec",
                  "goal" => "Running tests",
                  "target" => "mix test"
                }
              }
            }
          },
          worker_sessions: []
        })

      assert [p] = payload["participants"]
      assert p["state"] == state
      refute Map.has_key?(p, "wait_tool")
      refute Map.has_key?(p, "wait_started_at")
      refute Map.has_key?(p, "tool_name")
      refute Map.has_key?(p, "tool_goal")
      refute Map.has_key?(p, "tool_target")
    end
  end

  test "real ActivityEvent and SessionActivity producers flow to task_participant_statuses for workers and stay isolated for shared router" do
    group_id = "grp_prod_e2e"
    task_id = SalixStore.Ids.new_conversation_id()
    home_id = SalixStore.Ids.new_conversation_id()
    worker_ptp = SalixStore.Ids.new_participant_id()
    router_ptp = SalixStore.Ids.new_participant_id()
    msg_id = SalixStore.Ids.new_message_id()
    started_at = 1_780_000_000_000

    {:ok, task_worker_source} =
      SalixIM.ConversationSourceIdentity.encode(task_id, msg_id, worker_ptp)

    {:ok, task_router_source} =
      SalixIM.ConversationSourceIdentity.encode(task_id, msg_id, router_ptp)

    {:ok, home_router_source} =
      SalixIM.ConversationSourceIdentity.encode(home_id, msg_id, router_ptp)

    # (a) Real cloud agent_task Worker without wait running env.exec (activation_scope == nil)
    cloud_agent = "agt_cloud_#{SystemsRuntime.Proc.unique_integer([:positive])}"
    cloud_session = "ses_cloud_#{SystemsRuntime.Proc.unique_integer([:positive])}"

    :ok =
      SalixAgent.ActivityEvent.tool_calls_started(
        cloud_agent,
        cloud_session,
        [
          %{
            "id" => "call_1",
            "name" => "env.exec",
            "args" => %{"command" => "mix test", "description" => "Running backend tests"}
          }
        ],
        nil
      )

    cloud_realtime = SalixAgent.ActivitySurface.get_session(cloud_agent, cloud_session)
    assert is_map(cloud_realtime)

    cloud_canonical =
      SalixAgent.SessionActivity.project(%{
        "status" => "active",
        "activity_status" => "execution",
        "updated_at" => 100
      })
      |> Map.put("_active_source_message_ids", [task_worker_source])

    cloud_status =
      SalixIM.ConversationParticipantActivity.status_result(
        group_id,
        task_id,
        worker_ptp,
        SalixIM.ConversationParticipantActivity.session_snapshot(
          cloud_canonical,
          cloud_realtime,
          nil
        )
      )

    cloud_payload =
      Comma.Conversations.task_participant_statuses(%{
        group_id: group_id,
        conversation_id: task_id,
        task_participants: %{
          worker_ptp => %{
            conversation_id: task_id,
            participant_id: worker_ptp,
            actor_id: cloud_agent,
            actor_role: "worker",
            name: "Worker",
            status: cloud_status
          }
        },
        worker_sessions: []
      })

    assert [cloud_p] = cloud_payload["participants"]
    assert cloud_p["state"] == "active"
    assert cloud_p["tool_name"] == "env.exec"
    assert cloud_p["tool_goal"] == "Running backend tests"

    # (b) Real external runtime Worker emitting {:tool, call}
    ext_agent = "agt_ext_#{SystemsRuntime.Proc.unique_integer([:positive])}"
    ext_session = "ses_ext_#{SystemsRuntime.Proc.unique_integer([:positive])}"

    :ok =
      SalixAgent.ActivityEvent.external(
        ext_agent,
        ext_session,
        {:tool, %{"id" => "call_ext", "name" => "web.search", "args" => %{"query" => "otp 29"}}}
      )

    ext_realtime = SalixAgent.ActivitySurface.get_session(ext_agent, ext_session)
    assert is_map(ext_realtime)

    ext_status =
      SalixIM.ConversationParticipantActivity.status_result(
        group_id,
        task_id,
        worker_ptp,
        SalixIM.ConversationParticipantActivity.session_snapshot(
          %{
            "state" => "active",
            "status" => "is working...",
            "updated_at" => 101,
            "_active_source_message_ids" => [task_worker_source]
          },
          ext_realtime,
          nil
        )
      )

    ext_payload =
      Comma.Conversations.task_participant_statuses(%{
        group_id: group_id,
        conversation_id: task_id,
        task_participants: %{
          worker_ptp => %{
            conversation_id: task_id,
            participant_id: worker_ptp,
            actor_id: ext_agent,
            actor_role: "worker",
            name: "Worker",
            status: ext_status
          }
        },
        worker_sessions: []
      })

    assert [ext_p] = ext_payload["participants"]
    assert ext_p["tool_name"] == "web.search"
    assert ext_p["tool_target"] == "otp 29"

    # (c) Real agent_task Worker with async wait: P2-1 tool_call_id correlation matrix
    make_wait_payload = fn wait_call_id, realtime ->
      wait_canonical =
        SalixAgent.SessionActivity.project(%{
          "status" => "active",
          "activity_status" => "waiting",
          "updated_at" => 102,
          "wait" => %{
            "reason" => "running web.read_pages",
            "tool_name" => "web.read_pages",
            "started_at_ms" => started_at
          }
        })
        |> Map.put("_active_source_message_ids", [task_worker_source])
        |> then(fn m ->
          if wait_call_id, do: Map.put(m, "_wait_tool_call_id", wait_call_id), else: m
        end)

      wait_status =
        SalixIM.ConversationParticipantActivity.status_result(
          group_id,
          task_id,
          worker_ptp,
          SalixIM.ConversationParticipantActivity.session_snapshot(wait_canonical, realtime, nil)
        )

      Comma.Conversations.task_participant_statuses(%{
        group_id: group_id,
        conversation_id: task_id,
        task_participants: %{
          worker_ptp => %{
            conversation_id: task_id,
            participant_id: worker_ptp,
            actor_id: cloud_agent,
            actor_role: "worker",
            name: "Worker",
            status: wait_status
          }
        },
        worker_sessions: [
          %{
            conversation_id: task_id,
            participant_id: worker_ptp,
            actor_id: cloud_agent,
            slot: "lead",
            label: "Worker",
            name: "Worker",
            is_primary: true,
            owner_pid: self(),
            model: nil,
            runtime: nil,
            status: wait_status
          }
        ]
      })
    end

    # (c1) Different tool + different tool_call_id -> only wait_tool/wait_started_at, no mismatched tool_*
    diff_tool_payload = make_wait_payload.("call_wait_a", cloud_realtime)
    assert [diff_p] = diff_tool_payload["participants"]
    assert diff_p["state"] == "active"
    assert diff_p["wait_tool"] == "web.read_pages"
    assert diff_p["wait_started_at"] == started_at
    refute Map.has_key?(diff_p, "tool_name")
    refute Map.has_key?(diff_p, "tool_goal")
    assert [%{"state" => "active"}] = diff_tool_payload["worker_sessions"]

    # (c2) Same tool name, different tool_call_id, different target -> only wait_tool/wait_started_at
    other_read_realtime = %{
      "phase" => "execution",
      "status" => "running",
      "summary_class" => "public",
      "tool_name" => "web.read_pages",
      "tool_call_id" => "call_wait_b",
      "target" => "other.example.com"
    }

    same_tool_diff_id = make_wait_payload.("call_wait_a", other_read_realtime)
    assert [same_tool_p] = same_tool_diff_id["participants"]
    assert same_tool_p["wait_tool"] == "web.read_pages"
    refute Map.has_key?(same_tool_p, "tool_name")
    refute Map.has_key?(same_tool_p, "tool_target")

    # (c3) Matching tool_call_id -> exposes both wait_* and tool_*
    matched_read_realtime = Map.put(other_read_realtime, "tool_call_id", "call_wait_a")
    matched_wait = make_wait_payload.("call_wait_a", matched_read_realtime)
    assert [matched_p] = matched_wait["participants"]
    assert matched_p["wait_tool"] == "web.read_pages"
    assert matched_p["wait_started_at"] == started_at
    assert matched_p["tool_name"] == "web.read_pages"
    assert matched_p["tool_target"] == "other.example.com"

    # (c4) Missing tool_call_id on either side -> only wait_tool/wait_started_at
    missing_wait_id = make_wait_payload.(nil, matched_read_realtime)
    assert [no_wid_p] = missing_wait_id["participants"]
    assert no_wid_p["wait_tool"] == "web.read_pages"
    refute Map.has_key?(no_wid_p, "tool_name")

    missing_cand_id =
      make_wait_payload.("call_wait_a", Map.delete(matched_read_realtime, "tool_call_id"))

    assert [no_cid_p] = missing_cand_id["participants"]
    assert no_cid_p["wait_tool"] == "web.read_pages"
    refute Map.has_key?(no_cid_p, "tool_name")

    # (d) Shared Router running async tool on Home, Telegram, or Home+Task mixed sources
    for foreign_sources <- [
          [home_router_source],
          ["im_provider:telegram:conn_secret:ev_1"],
          [home_router_source, task_router_source]
        ] do
      router_canonical =
        SalixAgent.SessionActivity.project(%{
          "status" => "active",
          "activity_status" => "waiting",
          "updated_at" => 103,
          "wait" => %{
            "reason" => "running secret_foreign_tool",
            "tool_name" => "secret_foreign_tool",
            "started_at_ms" => started_at
          }
        })
        |> Map.put("_active_source_message_ids", foreign_sources)

      router_status =
        SalixIM.ConversationParticipantActivity.status_result(
          group_id,
          task_id,
          router_ptp,
          SalixIM.ConversationParticipantActivity.session_snapshot(
            router_canonical,
            ext_realtime,
            nil
          )
        )

      router_payload =
        Comma.Conversations.task_participant_statuses(%{
          group_id: group_id,
          conversation_id: task_id,
          task_participants: %{
            router_ptp => %{
              conversation_id: task_id,
              source_conversation_id: task_id,
              participant_id: router_ptp,
              actor_id: "agt_router",
              actor_role: "router",
              name: "Comma",
              status: router_status
            }
          },
          worker_sessions: []
        })

      assert router_payload["participants"] == []
      refute inspect(router_payload) =~ "secret_foreign_tool"
      refute inspect(router_payload) =~ "web.search"
    end
  end

  test "real InternalSession Loop Worker keeps live tool progress and async wait while rejecting mismatched loop origins" do
    group_id = "grp_loop_e2e"
    task_id = SalixStore.Ids.new_conversation_id()
    other_task_id = SalixStore.Ids.new_conversation_id()
    worker_ptp = SalixStore.Ids.new_participant_id()
    other_ptp = SalixStore.Ids.new_participant_id()
    agent_id = "agt_loop_#{SystemsRuntime.Proc.unique_integer([:positive])}"
    session_id = SalixStore.Ids.new_session_id()
    loop_source = "loop:lop1_run_1"
    started_at = 1_780_000_000_000

    trusted_origin = %{
      "provider" => "loop",
      "loop_id" => "lop1_test",
      "conversation_kind" => "agent_task",
      "conversation_id" => task_id,
      "agent_group_id" => group_id,
      "participant_id" => worker_ptp
    }

    base_exported =
      agent_id
      |> SalixAgent.InternalSession.new(session_id, %{})
      |> SalixAgent.InternalSession.export()

    loop_msg = %{
      "id" => 1,
      "type" => "delivery",
      "from_queue" => true,
      "message_id" => "m_loop_1",
      "role" => "user",
      "source_message_id" => loop_source,
      "trusted_origin" => trusted_origin,
      "content" => "Run scheduled check"
    }

    loop_exported = %{
      base_exported
      | status: :active,
        activity_status: :execution,
        active_source_message_ids: [loop_source],
        messages: [loop_msg]
    }

    {:ok, loop_session} =
      SalixAgent.InternalSession.load(:erlang.term_to_binary(loop_exported))

    # 1. Loop Worker sync tool execution via InternalAgentRuntime.project_session_activity
    :ok =
      SalixAgent.ActivityEvent.tool_calls_started(
        agent_id,
        session_id,
        [
          %{
            "id" => "call_loop_1",
            "name" => "env.exec",
            "args" => %{"command" => "check", "description" => "Checking loop status"}
          }
        ],
        nil
      )

    loop_realtime = SalixAgent.ActivitySurface.get_session(agent_id, session_id)

    sync_canonical =
      SalixAgent.InternalAgentRuntime.project_session_activity(agent_id, loop_session)

    sync_status =
      SalixIM.ConversationParticipantActivity.status_result(
        group_id,
        task_id,
        worker_ptp,
        SalixIM.ConversationParticipantActivity.session_snapshot(
          sync_canonical,
          loop_realtime,
          nil
        )
      )

    assert sync_status["active_sources_match_participant"] == true
    assert sync_status["activity"]["loop_wake"] == true

    sync_payload =
      Comma.Conversations.task_participant_statuses(%{
        group_id: group_id,
        conversation_id: task_id,
        task_participants: %{
          worker_ptp => %{
            conversation_id: task_id,
            participant_id: worker_ptp,
            actor_id: agent_id,
            actor_role: "worker",
            name: "Loop Worker",
            status: sync_status
          }
        },
        worker_sessions: []
      })

    assert [lp] = sync_payload["participants"]
    assert lp["state"] == "active"
    assert lp["loop_wake"] == true
    assert lp["tool_name"] == "env.exec"
    assert lp["tool_goal"] == "Checking loop status"

    # 2. Loop Worker async auto-wait tool with matching tool_call_id
    {:ok, waiting_session} =
      SalixAgent.InternalSession.load(
        :erlang.term_to_binary(%{
          loop_exported
          | activity_status: :waiting,
            wait: %{
              "reason" => "running env.exec",
              "tool_name" => "env.exec",
              "tool_call_id" => "call_loop_1",
              "started_at_ms" => started_at
            }
        })
      )

    wait_canonical =
      SalixAgent.InternalAgentRuntime.project_session_activity(agent_id, waiting_session)

    wait_status =
      SalixIM.ConversationParticipantActivity.status_result(
        group_id,
        task_id,
        worker_ptp,
        SalixIM.ConversationParticipantActivity.session_snapshot(
          wait_canonical,
          loop_realtime,
          nil
        )
      )

    wait_payload =
      Comma.Conversations.task_participant_statuses(%{
        group_id: group_id,
        conversation_id: task_id,
        task_participants: %{
          worker_ptp => %{
            conversation_id: task_id,
            participant_id: worker_ptp,
            actor_id: agent_id,
            actor_role: "worker",
            name: "Loop Worker",
            status: wait_status
          }
        },
        worker_sessions: [
          %{
            conversation_id: task_id,
            participant_id: worker_ptp,
            actor_id: agent_id,
            slot: "lead",
            label: "Loop Worker",
            name: "Loop Worker",
            is_primary: true,
            owner_pid: self(),
            model: nil,
            runtime: nil,
            status: wait_status
          }
        ]
      })

    assert [wp] = wait_payload["participants"]
    assert wp["state"] == "active"
    assert wp["wait_tool"] == "env.exec"
    assert wp["wait_started_at"] == started_at
    assert wp["tool_name"] == "env.exec"
    assert wp["tool_goal"] == "Checking loop status"
    assert [%{"state" => "active"}] = wait_payload["worker_sessions"]

    # 3. Negative cases: mismatched group_id / conversation_id / participant_id or bare loop: without origin
    for {g, c, p, canon} <- [
          {"grp_other", task_id, worker_ptp, wait_canonical},
          {group_id, other_task_id, worker_ptp, wait_canonical},
          {group_id, task_id, other_ptp, wait_canonical},
          {group_id, task_id, worker_ptp, Map.delete(wait_canonical, "_active_loop_origins")}
        ] do
      bad_status =
        SalixIM.ConversationParticipantActivity.status_result(
          g,
          c,
          p,
          SalixIM.ConversationParticipantActivity.session_snapshot(canon, loop_realtime, nil)
        )

      assert bad_status["active_sources_match_participant"] == false
      refute Map.has_key?(bad_status, "execution_activity")

      bad_payload =
        Comma.Conversations.task_participant_statuses(%{
          group_id: g,
          conversation_id: c,
          task_participants: %{
            p => %{
              conversation_id: c,
              participant_id: p,
              actor_id: agent_id,
              actor_role: "worker",
              name: "Loop Worker",
              status: bad_status
            }
          },
          worker_sessions: []
        })

      assert bad_payload["participants"] == []
    end
  end

  test "shared Router requires exact_scope for execution_activity" do
    group_id = "grp_iso"
    task_id = SalixStore.Ids.new_conversation_id()
    router_ptp = SalixStore.Ids.new_participant_id()
    msg_id = SalixStore.Ids.new_message_id()

    {:ok, task_router_source} =
      SalixIM.ConversationSourceIdentity.encode(task_id, msg_id, router_ptp)

    # 1. Shared Router with unscoped ActivityEvent on Task -> must NOT expose tool_* even when active sources match
    unscoped_exec = %{
      "phase" => "execution",
      "status" => "running",
      "summary_class" => "public",
      "tool_name" => "web.search",
      "goal" => "Previous turn tool"
    }

    router_unscoped_status =
      SalixIM.ConversationParticipantActivity.status_result(
        group_id,
        task_id,
        router_ptp,
        SalixIM.ConversationParticipantActivity.session_snapshot(
          %{
            "state" => "active",
            "status" => "is thinking...",
            "updated_at" => 200,
            "_active_source_message_ids" => [task_router_source]
          },
          unscoped_exec,
          nil
        )
      )

    router_unscoped_payload =
      Comma.Conversations.task_participant_statuses(%{
        group_id: group_id,
        conversation_id: task_id,
        task_participants: %{
          router_ptp => %{
            conversation_id: task_id,
            participant_id: router_ptp,
            actor_id: "agt_router",
            actor_role: "router",
            name: "Comma",
            status: router_unscoped_status
          }
        },
        worker_sessions: []
      })

    assert [rp_unscoped] = router_unscoped_payload["participants"]
    refute Map.has_key?(rp_unscoped, "tool_name")
    refute Map.has_key?(rp_unscoped, "tool_goal")

    # 2. Router event with exact_scope DOES expose tool_*
    scoped_exec =
      Map.merge(unscoped_exec, %{
        "agent_group_id" => group_id,
        "conversation_id" => task_id,
        "participant_id" => router_ptp
      })

    router_scoped_status =
      SalixIM.ConversationParticipantActivity.status_result(
        group_id,
        task_id,
        router_ptp,
        SalixIM.ConversationParticipantActivity.session_snapshot(
          %{
            "state" => "active",
            "status" => "is thinking...",
            "updated_at" => 201,
            "_active_source_message_ids" => [task_router_source]
          },
          scoped_exec,
          nil
        )
      )

    router_scoped_payload =
      Comma.Conversations.task_participant_statuses(%{
        group_id: group_id,
        conversation_id: task_id,
        task_participants: %{
          router_ptp => %{
            conversation_id: task_id,
            participant_id: router_ptp,
            actor_id: "agt_router",
            actor_role: "router",
            name: "Comma",
            status: router_scoped_status
          }
        },
        worker_sessions: []
      })

    assert [rp_scoped] = router_scoped_payload["participants"]
    assert rp_scoped["tool_name"] == "web.search"
    assert rp_scoped["tool_goal"] == "Previous turn tool"
    refute Map.has_key?(rp_scoped, "exact_scope")
  end
end
