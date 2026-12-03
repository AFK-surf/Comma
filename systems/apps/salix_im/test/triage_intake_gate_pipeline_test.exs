defmodule SalixIM.TriageIntakeGatePipelineTest do
  use SystemsClock.Case, async: true

  alias SalixIM.Triage.{
    DelegationEffect,
    ProductDecision,
    ProductObligation,
    RunFence,
    SlackEffectAdapter,
    WorkerSelection
  }

  alias SalixIM.Triage.RunFence.AuthorizedProductEffects

  @sha String.duplicate("a", 64)
  @refs_sha String.duplicate("b", 64)

  test "pregate silence decision passes intake validation, proof validation, and settles with zero external writes or Tasks" do
    context = %{
      "identity_context" => %{"source_mode" => "clickhouse_etl"},
      "slack_context" => %{
        "decision_target" => %{
          "source_ref" => "source://run/s001",
          "syntactic_addressee" => "none"
        },
        "messages" => [
          %{"source_ref" => "source://run/s001", "actor_kind" => "human"}
        ]
      },
      "team_project_memory" => %{
        "facts" => [
          %{"kind" => "available_investigation_worker", "source_ref" => "source://run/w001"}
        ]
      }
    }

    assert WorkerSelection.intake?(context)

    decision =
      WorkerSelection.pregate_silence_decision(
        "no_actionable_request",
        "Routine daily status broadcast with no open question."
      )

    assert WorkerSelection.pregate_silence_decision?(decision)
    assert :ok == WorkerSelection.validate_intake(decision, context)
    assert :ok == ProductDecision.validate(decision, ["source://run/s001"], [])

    # Invalid reasons or non-empty delegations cannot masquerade as pregate silence.
    refute WorkerSelection.pregate_silence_decision?(
             put_in(decision, ["communication", "reason"], "worker_pending")
           )

    assert {:error, :invalid_triage_worker_assignment} =
             WorkerSelection.validate_intake(
               put_in(decision, ["communication", "reason"], "insufficient_evidence"),
               context
             )

    proof = %{
      "schema" => "comma.triage-intake-gate.v1",
      "provider" => "typesafe",
      "model" => "jev-1.13.0",
      "canonical_snapshot_sha256" => @sha,
      "source_refs_sha256" => @refs_sha,
      "request_count" => 1
    }

    assert RunFence.valid_model_proof?(proof)
    refute RunFence.valid_model_proof?(Map.put(proof, "request_count", 0))
    refute RunFence.valid_model_proof?(Map.put(proof, "model", ""))

    # Materialize obligation and apply both Slack and Delegation effects: zero writes, zero Tasks.
    authorization = %AuthorizedProductEffects{
      run_id: "run-gate-1",
      fence: %{
        "terminal" => %{
          "status" => "evaluated",
          "decision" => decision,
          "evaluator" => proof,
          "settled_at" => 1_787_900_000_000
        }
      },
      raw_bundle: %{
        "source_authority" => %{
          "connect_id" => "connect-1",
          "connect_generation" => "generation-1",
          "workspace_id" => "T1",
          "channel_id" => "C1",
          "thread_ts" => "100.000001"
        },
        "product_identity" => %{
          "project_id" => "project-1",
          "project_salix_group_id" => "group-1",
          "agent_id" => "agent-1",
          "salix_agent_id" => "agt1_shadow"
        },
        "raw_context" => %{
          "slack_context" => %{
            "messages" => [
              %{
                "actor_id" => "U_USER",
                "actor_kind" => "human",
                "message_ts" => "101.000001",
                "text" => "thanks everyone!",
                "source_ref" => "slack://T1/C1/100/101"
              }
            ],
            "source_refs" => ["slack://T1/C1/100/101"]
          }
        },
        "target_cutoff" => %{"event_message_timestamps" => ["101.000001"]}
      },
      alias_map: %{
        "sources" => %{"slack://T1/C1/100/101" => "source://run/s001"}
      }
    }

    assert {:ok, obligation} =
             ProductObligation.prepare("triage-shadow", "triage/fence.json", authorization)

    assert ProductObligation.valid?(obligation)
    refute ProductObligation.ordinary_worker_assignment?(obligation)
    assert obligation["delegations"] == []
    assert obligation["communication"]["kind"] == "silence"

    claim = %{obligation_id: obligation["obligation_id"], payload: obligation}

    assert {:ok,
            %{
              outcome: :applied,
              external_writes: 0,
              communication: %{
                "kind" => "silence",
                "status" => "recorded",
                "reason" => "no_actionable_request"
              }
            }} = SlackEffectAdapter.apply(claim)

    assert {:ok, []} = DelegationEffect.apply(claim)
  end
end
