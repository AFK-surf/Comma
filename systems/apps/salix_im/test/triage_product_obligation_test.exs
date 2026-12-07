defmodule SalixIM.TriageProductObligationTest do
  use SystemsClock.Case, async: false

  alias SalixIM.Triage.{
    ProductDecision,
    ProductObligation
  }

  alias SalixIM.Triage.RunFence.AuthorizedProductEffects

  defmodule ChannelBatchFresh do
    def check(_claim, _opts) do
      {:ok,
       %{
         status: :fresh,
         authority_ref: :same,
         message_roots: %{
           "100.000005" => "100.000001",
           "200.000005" => "200.000001"
         }
       }}
    end
  end

  defmodule ChannelBatchPort do
    def prepare(_claim, _delegation, request_id), do: {:ok, request_id}
    def commit(request_id), do: {:ok, %{"disposition" => "routed", "request_id" => request_id}}
  end

  test "only the domain assignment proof marks ordinary intake, never a model-selected Worker" do
    authorization =
      selected_worker_authorization()
      |> put_in(
        [Access.key(:fence), "terminal", "decision", "communication"],
        SalixIM.Triage.WorkerSelection.pending_communication()
      )
      |> put_in([Access.key(:fence), "terminal", "decision", "context_candidates"], [])
      |> put_in([Access.key(:fence), "terminal", "decision", "companion_reaction"], nil)

    assert {:ok, legacy} =
             ProductObligation.prepare("triage-shadow", "triage/fence.json", authorization)

    refute ProductObligation.ordinary_worker_assignment?(legacy)

    authorization =
      put_in(authorization, [Access.key(:fence), "terminal", "evaluator"], %{
        "schema" => "comma.triage-worker-assignment.v1"
      })

    assert {:ok, ordinary} =
             ProductObligation.prepare("triage-shadow", "triage/fence.json", authorization)

    assert ProductObligation.valid?(ordinary)
    assert ProductObligation.ordinary_worker_assignment?(ordinary)
    refute ordinary["obligation_id"] == legacy["obligation_id"]
    refute ProductObligation.valid?(Map.put(ordinary, "ordinary_worker_assignment", false))
  end

  test "a selected Worker withholds initial text and companion effects without losing sources" do
    authorization = selected_worker_authorization()

    assert {:ok, %{primary: primary, companion: nil}} =
             ProductObligation.prepare_all("triage-shadow", "triage/fence.json", authorization)

    assert ProductObligation.valid?(primary)
    assert primary["communication"]["kind"] == "silence"
    assert primary["communication"]["source_refs"] == ["slack://T1/C1/100/101"]
    assert hd(primary["delegations"])["worker_ref"] == "comma-agent://worker-1"
    assert primary["context_candidates"] != []
    assert authorization.fence["terminal"]["decision"]["communication"]["kind"] == "reply"
  end

  test "one terminal restores source authority for reply, context and delegation" do
    authorization = authorization()

    assert {:ok, obligation} =
             ProductObligation.prepare("triage-shadow", "triage/fence.json", authorization)

    assert ProductObligation.valid?(obligation)
    assert obligation["communication"]["source_refs"] == ["slack://T1/C1/100/101"]
    assert hd(obligation["context_candidates"])["source_refs"] == ["memory://P1/fact-1"]
    assert hd(obligation["delegations"])["source_refs"] == ["slack://T1/C1/100/101"]
    assert obligation["target"]["thread_ts"] == "100.000001"

    assert obligation["source_messages"] == [
             %{
               "actor_id" => "U_PENG",
               "actor_kind" => "human",
               "excerpt" => "Can you check the release?",
               "message_ts" => "101.000001"
             }
           ]

    assert String.starts_with?(obligation["obligation_id"], "triage-product-")
  end

  test "an unmappable projected ref refuses the whole obligation" do
    authorization =
      authorization()
      |> put_in(
        [Access.key(:fence), "terminal", "decision", "communication", "source_refs"],
        ["source://run/missing"]
      )

    assert {:error, :invalid_triage_product_obligation} =
             ProductObligation.prepare("triage-shadow", "triage/fence.json", authorization)
  end

  test "ChannelBatch prepare keeps storage-compatible source_messages while allowing target-thread replies and rejecting sibling threads" do
    reply_ref = "slack://T1/C1/channel/100.000005"
    sibling_ref = "slack://T1/C1/channel/200.000005"

    base_channel =
      authorization()
      |> put_in([Access.key(:raw_bundle), "source_authority"], %{
        "connect_id" => "connect-1",
        "connect_generation" => "generation-1",
        "workspace_id" => "T1",
        "channel_id" => "C1",
        "scope_kind" => "channel",
        "thread_ts" => "__channel__"
      })
      |> put_in([Access.key(:raw_bundle), "sealed_events"], [
        %{
          "message_ts" => "100.000005",
          "bucket" => %{"thread_ts" => "100.000001"}
        }
      ])
      |> put_in([Access.key(:raw_bundle), "raw_context", "slack_context"], %{
        "messages" => [
          %{
            "actor_id" => "U_PENG",
            "actor_kind" => "human",
            "message_ts" => "100.000005",
            "root_thread_ts" => "100.000001",
            "text" => "Please verify the release notes in this thread.",
            "source_ref" => reply_ref
          },
          %{
            "actor_id" => "U_OTHER",
            "actor_kind" => "human",
            "message_ts" => "200.000005",
            "root_thread_ts" => "200.000001",
            "text" => "Unrelated thread chatter.",
            "source_ref" => sibling_ref
          }
        ],
        "source_refs" => [reply_ref, sibling_ref]
      })
      |> put_in([Access.key(:raw_bundle), "target_cutoff"], %{
        "event_message_timestamps" => ["100.000005"]
      })
      |> put_in([Access.key(:alias_map), "sources"], %{
        reply_ref => "source://run/s001",
        sibling_ref => "source://run/s002",
        "memory://P1/fact-1" => "source://run/s003"
      })
      |> put_in(
        [Access.key(:fence), "terminal", "decision", "context_candidates"],
        []
      )

    # Target-thread reply delegation succeeds through prepare, valid?, and DelegationEffect.apply.
    assert {:ok, obligation} =
             ProductObligation.prepare("triage-shadow", "triage/fence.json", base_channel)

    assert ProductObligation.valid?(obligation)
    assert obligation["target"]["thread_ts"] == "100.000001"

    assert Enum.all?(obligation["source_messages"], &(not Map.has_key?(&1, "root_thread_ts")))
    assert Enum.any?(obligation["source_messages"], &(&1["message_ts"] == "100.000005"))

    claim = %{obligation_id: obligation["obligation_id"], payload: obligation}

    assert {:ok, [%{"index" => 0, "status" => "routed"}]} =
             SalixIM.Triage.DelegationEffect.apply(claim,
               freshness_port: __MODULE__.ChannelBatchFresh,
               delegation_port: __MODULE__.ChannelBatchPort
             )

    # Sibling-thread reply delegation is rejected at prepare.
    sibling_auth =
      put_in(
        base_channel,
        [Access.key(:fence), "terminal", "decision", "delegations", Access.at(0), "source_refs"],
        ["source://run/s002"]
      )

    assert {:error, :invalid_triage_product_obligation} =
             ProductObligation.prepare("triage-shadow", "triage/fence.json", sibling_auth)
  end

  test "per-thread ambient channel context excludes uncited sibling background from source_authority freshness" do
    sibling_ref = "slack://T1/C1/1000.000001/1000.000001"
    target_ref = "slack://T1/C1/1090.000000/1090.000000"

    per_thread =
      authorization()
      |> put_in([Access.key(:raw_bundle), "schema"], "comma.triage-private-source-bundle.v8")
      |> put_in([Access.key(:raw_bundle), "source_authority"], %{
        "connect_id" => "connect-1",
        "connect_generation" => "generation-1",
        "workspace_id" => "T1",
        "channel_id" => "C1",
        "thread_ts" => "1090.000000"
      })
      |> put_in([Access.key(:raw_bundle), "sealed_events"], [
        %{
          "message_ts" => "1090.000000",
          "source_mode" => "clickhouse_etl",
          "addressing_kind" => "ambient",
          "bucket" => %{
            "workspace_id" => "T1",
            "channel_id" => "C1",
            "thread_ts" => "1090.000000"
          }
        }
      ])
      |> put_in([Access.key(:raw_bundle), "raw_context", "slack_context"], %{
        "messages" => [
          %{
            "actor_id" => "U_OTHER",
            "actor_kind" => "human",
            "message_ts" => "1000.000001",
            "message_ts_us" => 1_000_000_001,
            "observed_version" => 10,
            "root_thread_ts" => "1000.000001",
            "text" => "Earlier unrelated chatter.",
            "source_ref" => sibling_ref
          },
          %{
            "actor_id" => "U_PENG",
            "actor_kind" => "human",
            "message_ts" => "1090.000000",
            "message_ts_us" => 1_090_000_000,
            "observed_version" => 20,
            "root_thread_ts" => "1090.000000",
            "text" => "Please verify the release notes.",
            "source_ref" => target_ref
          }
        ],
        "source_refs" => [sibling_ref, target_ref]
      })
      |> put_in([Access.key(:raw_bundle), "target_cutoff"], %{
        "event_message_timestamps" => ["1090.000000"]
      })
      |> put_in([Access.key(:alias_map), "sources"], %{
        target_ref => "source://run/s001",
        sibling_ref => "source://run/s002",
        "memory://P1/fact-1" => "source://run/s003"
      })
      |> put_in(
        [Access.key(:fence), "terminal", "decision", "context_candidates"],
        []
      )

    assert {:ok, obligation} =
             ProductObligation.prepare("triage-shadow", "triage/fence.json", per_thread)

    assert ProductObligation.valid?(obligation)
    assert obligation["target"]["thread_ts"] == "1090.000000"
    refute Map.has_key?(obligation, "source_window")

    # Uncited sibling-thread background must not enter source_authority, so an
    # edit to the sibling thread cannot invalidate the target thread's delegation.
    assert obligation["source_authority"] == [
             %{
               "message_ts" => "1090.000000",
               "message_ts_us" => 1_090_000_000,
               "observed_version" => 20
             }
           ]

    # When communication explicitly cites a sibling message, its exact version
    # enters source_authority without emitting a channel source_window, so
    # freshness checks the target thread via read_thread and the cited sibling
    # message by key via latest_states/2.
    cited_sibling =
      per_thread
      |> put_in(
        [Access.key(:fence), "terminal", "decision", "communication", "source_refs"],
        ["source://run/s001", "source://run/s002"]
      )
      |> put_in([Access.key(:fence), "terminal", "decision", "delegations"], [])

    assert {:ok, cited_obligation} =
             ProductObligation.prepare("triage-shadow", "triage/fence.json", cited_sibling)

    assert ProductObligation.valid?(cited_obligation)
    refute Map.has_key?(cited_obligation, "source_window")

    assert Enum.map(cited_obligation["source_authority"], & &1["message_ts"]) == [
             "1000.000001",
             "1090.000000"
           ]
  end

  test "v7 thread-only frozen bundles keep reply delegation anchoring and full same-thread source_authority" do
    root_ref = "slack://T1/C1/100.000001/100.000001"
    reply_ref = "slack://T1/C1/100.000001/101.000001"

    v7_reply_auth =
      authorization()
      |> put_in([Access.key(:raw_bundle), "schema"], "comma.triage-private-source-bundle.v7")
      |> put_in([Access.key(:raw_bundle), "sealed_events"], [
        %{
          "message_ts" => "101.000001",
          "bucket" => %{"thread_ts" => "100.000001"},
          "source_mode" => "clickhouse_etl",
          "addressing_kind" => "ambient"
        }
      ])
      |> put_in([Access.key(:raw_bundle), "raw_context", "slack_context"], %{
        "messages" => [
          %{
            "actor_id" => "U_PENG",
            "actor_kind" => "human",
            "message_ts" => "100.000001",
            "message_ts_us" => 100_000_001,
            "observed_version" => 1,
            "text" => "Root question",
            "source_ref" => root_ref
          },
          %{
            "actor_id" => "U_PENG",
            "actor_kind" => "human",
            "message_ts" => "101.000001",
            "message_ts_us" => 101_000_001,
            "observed_version" => 1,
            "text" => "Same-thread reply",
            "source_ref" => reply_ref
          }
        ],
        "source_refs" => [root_ref, reply_ref]
      })
      |> put_in([Access.key(:alias_map), "sources"], %{
        root_ref => "source://run/s001",
        reply_ref => "source://run/s002",
        "memory://P1/fact-1" => "source://run/s003"
      })
      |> put_in(
        [Access.key(:fence), "terminal", "decision", "delegations", Access.at(0), "source_refs"],
        ["source://run/s002"]
      )
      |> put_in([Access.key(:fence), "terminal", "decision", "context_candidates"], [])

    assert {:ok, %{primary: primary}} =
             ProductObligation.prepare_all("triage-shadow", "triage/fence.json", v7_reply_auth)

    assert ProductObligation.valid?(primary)
    refute Map.has_key?(primary, "source_window")

    assert Enum.map(primary["source_authority"], & &1["message_ts"]) == [
             "100.000001",
             "101.000001"
           ]

    # End-to-end v7 prepare_all/3 -> Freshness.check/2: editing the uncited
    # same-thread reply still invalidates the obligation as :source_state_changed.
    v7_root_auth =
      v7_reply_auth
      |> put_in(
        [Access.key(:fence), "terminal", "decision", "delegations", Access.at(0), "source_refs"],
        ["source://run/s001"]
      )

    assert {:ok, %{primary: root_primary}} =
             ProductObligation.prepare_all("triage-shadow", "triage/fence.json", v7_root_auth)

    refute Map.has_key?(root_primary, "source_window")
    assert length(root_primary["source_authority"]) == 2

    defmodule V7FreshnessStub do
      def get_group(_), do: {:ok, %{"tenant_id" => "tenant-1"}}
      def lookup_claim(_), do: {:ok, :triage, "route-v7"}

      def get_slack_triage_authority(_, _, _, _) do
        {:ok,
         %{
           "triage_enabled" => true,
           "connect_id" => "connect-1",
           "connect_generation" => "generation-1",
           "workspace_id" => "T1",
           "approved_channel_id" => "C1"
         }}
      end

      def read_thread(_, _, _) do
        {:ok,
         %{
           complete?: true,
           messages: [
             %{
               "message_ts" => "100.000001",
               "message_ts_us" => 100_000_001,
               "thread_ts" => "",
               "version" => 1,
               "actor_kind" => "user",
               "actor_id" => "U_PENG"
             },
             %{
               "message_ts" => "101.000001",
               "message_ts_us" => 101_000_001,
               "thread_ts" => "100.000001",
               "version" => 2,
               "actor_kind" => "user",
               "actor_id" => "U_PENG"
             }
           ]
         }}
      end
    end

    assert {:ok, %{status: :stale, reason: :source_state_changed}} =
             SalixIM.Triage.SlackEffectAdapter.Freshness.check(
               %{payload: root_primary},
               group_directory: V7FreshnessStub,
               provider_connects: V7FreshnessStub,
               route_owner: V7FreshnessStub,
               clickhouse_reader: V7FreshnessStub,
               purpose: :worker_intake
             )
  end

  test "a personal candidate without a human source cannot acquire a person owner" do
    authorization =
      authorization()
      |> put_in(
        [Access.key(:fence), "terminal", "decision", "context_candidates"],
        [
          %{
            "kind" => "decision",
            "subject" => "Codex workflow",
            "value" => "Prefer implementation first",
            "confidence" => "explicit",
            "knowledge_scope" => "person",
            "source_refs" => ["source://run/s001"]
          }
        ]
      )
      |> put_in(
        [
          Access.key(:raw_bundle),
          "raw_context",
          "slack_context",
          "messages",
          Access.at(0),
          "actor_kind"
        ],
        "agent"
      )

    assert {:ok, obligation} =
             ProductObligation.prepare("triage-shadow", "triage/fence.json", authorization)

    assert [candidate] = obligation["context_candidates"]
    assert candidate["knowledge_scope"] == "unattributed"
    refute Map.has_key?(candidate, "scope_owner")
  end

  test "a reply and companion reaction become two independently executable obligations" do
    authorization =
      authorization()
      |> put_in(
        [Access.key(:fence), "terminal", "decision", "schema"],
        "comma.triage-product-decision.v2"
      )
      |> put_in(
        [Access.key(:fence), "terminal", "decision", "companion_reaction"],
        %{
          "kind" => "reaction",
          "emoji" => "eyes",
          "source_refs" => ["source://run/s001"]
        }
      )

    assert {:ok, %{primary: primary, companion: companion}} =
             ProductObligation.prepare_all(
               "triage-shadow",
               "triage/fence.json",
               authorization
             )

    assert ProductObligation.valid?(primary)
    assert ProductObligation.valid?(companion)
    assert primary["communication"]["kind"] == "reply"
    assert primary["context_candidates"] != []
    assert primary["delegations"] != []

    assert companion["communication"] == %{
             "kind" => "reaction",
             "emoji" => "eyes",
             "source_refs" => ["slack://T1/C1/100/101"]
           }

    assert companion["context_candidates"] == []
    assert companion["delegations"] == []
    assert companion["obligation_id"] != primary["obligation_id"]
  end

  test "prepare rejects delegations citing only unrelated retained context and allows due scheduled rechecks" do
    unanchored =
      authorization()
      |> put_in(
        [Access.key(:fence), "terminal", "decision", "delegations"],
        [
          %{"task" => "Anchored current thread task", "source_refs" => ["source://run/s001"]},
          %{"task" => "Unrelated cross-thread follow-up", "source_refs" => ["source://run/s002"]}
        ]
      )

    assert {:error, :invalid_triage_product_obligation} =
             ProductObligation.prepare("triage-shadow", "triage/fence.json", unanchored)

    due_recheck =
      authorization()
      |> put_in(
        [Access.key(:alias_map), "sources", "triage-context://due-1"],
        "source://run/s004"
      )
      |> put_in(
        [Access.key(:raw_bundle), "sealed_events"],
        [
          %{
            "event_id" => "recheck:due-1",
            "source_mode" => "scheduled_recheck",
            "recheck_context_ref" => "triage-context://due-1"
          }
        ]
      )
      |> put_in(
        [Access.key(:fence), "terminal", "decision", "delegations"],
        [
          %{"task" => "Verify due follow-up", "source_refs" => ["source://run/s004"]}
        ]
      )

    assert {:ok, obligation} =
             ProductObligation.prepare("triage-shadow", "triage/fence.json", due_recheck)

    assert obligation["recheck_context_refs"] == ["triage-context://due-1"]
    assert hd(obligation["delegations"])["source_refs"] == ["triage-context://due-1"]
  end

  defp selected_worker_authorization do
    authorization()
    |> put_in([Access.key(:fence), "terminal", "decision", "schema"], ProductDecision.schema())
    |> put_in([Access.key(:fence), "terminal", "decision", "companion_reaction"], %{
      "kind" => "reaction",
      "emoji" => "eyes",
      "source_refs" => ["source://run/s001"]
    })
    |> put_in(
      [Access.key(:fence), "terminal", "decision", "delegations", Access.at(0), "worker_ref"],
      "source://run/s003"
    )
    |> put_in([Access.key(:alias_map), "sources", "comma-agent://worker-1"], "source://run/s003")
    |> put_in([Access.key(:raw_bundle), "product_context"], %{
      "facts" => [
        %{"kind" => "available_investigation_worker", "source_ref" => "comma-agent://worker-1"}
      ]
    })
  end

  defp authorization do
    source1 = "slack://T1/C1/100/101"
    source2 = "memory://P1/fact-1"

    decision = %{
      "schema" => "comma.triage-product-decision.v1",
      "communication" => %{
        "kind" => "reply",
        "text" => "I found the answer.",
        "source_refs" => ["source://run/s001"]
      },
      "context_candidates" => [
        %{
          "kind" => "project_fact",
          "subject" => "release owner",
          "value" => "Peng owns the release gate",
          "confidence" => "explicit",
          "source_refs" => ["source://run/s002"]
        }
      ],
      "delegations" => [
        %{
          "task" => "Check the release manifest",
          "source_refs" => ["source://run/s001"]
        }
      ],
      "identity_interpretation" => %{
        "topic" => "none",
        "referenced_principal_refs" => []
      }
    }

    %AuthorizedProductEffects{
      run_id: "run-1",
      fence: %{
        "terminal" => %{
          "status" => "evaluated",
          "decision" => decision,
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
                "actor_id" => "U_PENG",
                "actor_kind" => "human",
                "message_ts" => "101.000001",
                "text" => "Can you check the release?",
                "source_ref" => source1
              }
            ],
            "source_refs" => [source1]
          }
        },
        "target_cutoff" => %{"event_message_timestamps" => ["101.000001"]}
      },
      alias_map: %{
        "sources" => %{
          source1 => "source://run/s001",
          source2 => "source://run/s002"
        }
      }
    }
  end
end
