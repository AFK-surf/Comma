defmodule CommaWeb.RecommendationCardAuthorTest do
  use ExUnit.Case, async: false

  alias Comma.{RecommendationContract, RecommendationDraft}
  alias CommaWeb.{ProactiveRoutine, RecommendationCardAuthor}

  describe "delivery_mode_for_source/3" do
    test "maps verified OAuth scopes honestly across Slack, Gmail, Outlook, Feishu, and unverified sources" do
      assert RecommendationCardAuthor.delivery_mode_for_source(
               %{"kind" => "managed_oauth", "toolkit" => "slack"},
               ["search:read", "chat:write"],
               %{"authed_user_id" => "U1"}
             ) == "send"

      assert RecommendationCardAuthor.delivery_mode_for_source(
               %{"kind" => "managed_oauth", "toolkit" => "slack"},
               ["chat:write"],
               %{"bot_user_id" => "B1"}
             ) == "send_as_bot"

      assert RecommendationCardAuthor.delivery_mode_for_source(
               %{"kind" => "im_connect", "toolkit" => "slack"},
               ["chat:write"]
             ) == "send_as_bot"

      assert RecommendationCardAuthor.delivery_mode_for_source(
               %{"kind" => "managed_oauth", "toolkit" => "slack"},
               ["search:read"]
             ) == "prepare"

      assert RecommendationCardAuthor.delivery_mode_for_source(
               %{"kind" => "managed_oauth", "toolkit" => "gmail"},
               ["https://www.googleapis.com/auth/gmail.send"]
             ) == "send"

      assert RecommendationCardAuthor.delivery_mode_for_source(
               %{"kind" => "managed_oauth", "toolkit" => "gmail"},
               ["https://www.googleapis.com/auth/gmail.drafts.create"]
             ) == "draft"

      assert RecommendationCardAuthor.delivery_mode_for_source(
               %{"kind" => "managed_oauth", "toolkit" => "gmail"},
               ["https://www.googleapis.com/auth/gmail.readonly"]
             ) == "prepare"

      assert RecommendationCardAuthor.delivery_mode_for_source(
               %{"kind" => "composio", "toolkit" => "gmail"},
               []
             ) == "prepare"

      assert RecommendationCardAuthor.delivery_mode_for_source(
               %{"kind" => "managed_oauth", "toolkit" => "outlook"},
               ["Mail.ReadWrite"]
             ) == "draft"

      assert RecommendationCardAuthor.delivery_mode_for_source(
               %{"kind" => "managed_oauth", "toolkit" => "outlook"},
               ["Mail.Send"]
             ) == "send"

      assert RecommendationCardAuthor.delivery_mode_for_source(
               %{"kind" => "managed_oauth", "toolkit" => "feishu"},
               ["im:message:send_as_bot"]
             ) == "send_as_bot"
    end
  end

  describe "parse_response/5" do
    test "parses valid briefs, suppresses explicit non-decision items, and drops only invalid or un-evidenced items" do
      slack_url = "https://acme.slack.com/archives/C1/p1796376540000100"
      fyi_url = "https://acme.slack.com/archives/C2/p1796376540000200"
      mail_url = "https://mail.google.com/mail/u/0/#inbox/msg-9"
      bad_url_item = "https://github.com/acme/app/pull/42"

      facts = [
        %{
          "sourceId" => "slack-1",
          "toolkit" => "slack",
          "appName" => "Slack",
          "data" => %{
            "messages" => %{
              "matches" => [
                %{
                  "text" => "Ship today or wait?",
                  "permalink" => slack_url,
                  "channelName" => "app",
                  "ts" => "1796376540.000100"
                },
                %{
                  "text" => "FYI deploy finished",
                  "permalink" => fyi_url,
                  "channelName" => "ops",
                  "ts" => "1796376540.000200"
                }
              ]
            }
          }
        },
        %{
          "sourceId" => "gmail-1",
          "toolkit" => "gmail",
          "appName" => "Gmail",
          "data" => %{
            "messages" => [
              %{"subject" => "Schedule", "text" => "Confirm Friday?", "webUrl" => mail_url}
            ]
          }
        },
        %{
          "sourceId" => "gh-1",
          "toolkit" => "github",
          "appName" => "GitHub",
          "data" => %{
            "issues" => [
              %{"title" => "CI red on #42", "url" => bad_url_item}
            ]
          }
        }
      ]

      evidence = %{
        "slack-1" => [slack_url, fyi_url],
        "gmail-1" => [mail_url],
        "gh-1" => [bad_url_item]
      }

      context = RecommendationDraft.prepare(facts, evidence, "member")
      selected_ids = MapSet.new(["s1r1", "s1r2", "s2r1", "s3r1"])

      delivery_modes = %{
        "slack-1" => "send",
        "gmail-1" => "draft",
        "gh-1" => "prepare"
      }

      response =
        Jason.encode!(%{
          "briefs" => [
            %{
              "id" => "s1r1",
              "decisionNeeded" => true,
              "deliveryMode" => "send_as_bot",
              "understanding" => "Lin asked whether to ship v0.4 today or wait for the fix.",
              "options" => [
                %{"label" => "Ship today", "effect" => "reply", "draft" => "Ship v0.4 today."},
                %{"label" => "Wait for fix", "effect" => "reply", "draft" => "Wait for the fix."}
              ]
            },
            %{
              "id" => "s1r2",
              "decisionNeeded" => false,
              "options" => []
            },
            %{
              "id" => "s2r1",
              "decisionNeeded" => true,
              "understanding" => "Alex asked to confirm the Friday slot.",
              "options" => [
                %{
                  "label" => "Confirm Friday",
                  "effect" => "reply",
                  "draft" => "Friday works for me."
                }
              ]
            },
            %{
              "id" => "s3r1",
              "decisionNeeded" => true,
              "understanding" => "Check https://unverified.example/build before merging.",
              "options" => [%{"label" => "Inspect CI", "effect" => "task"}]
            }
          ]
        })

      assert {:ok, %{briefs: briefs, suppressed_ids: suppressed}} =
               RecommendationCardAuthor.parse_response(
                 response,
                 selected_ids,
                 context,
                 delivery_modes,
                 evidence
               )

      # Server stamps verified deliveryMode ("send"), overriding model attempt ("send_as_bot").
      assert briefs["s1r1"]["deliveryMode"] == "send"
      assert length(briefs["s1r1"]["options"]) == 2
      assert briefs["s2r1"]["deliveryMode"] == "draft"

      # Pure FYI item is explicitly suppressed.
      assert MapSet.member?(suppressed, "s1r2")
      refute Map.has_key?(briefs, "s1r2")

      # Item with hallucinated URL drops ONLY its brief and is NOT suppressed (fails open to PR1 card).
      refute Map.has_key?(briefs, "s3r1")
      refute MapSet.member?(suppressed, "s3r1")
    end

    test "returns error on malformed top-level JSON so caller falls back cleanly" do
      assert {:error, :invalid_brief_response} =
               RecommendationCardAuthor.parse_response(
                 "not json",
                 MapSet.new(["s1r1"]),
                 %{references: %{}},
                 %{},
                 %{}
               )
    end
  end

  describe "ProactiveRoutine.items/1 alignment" do
    test "exposes understanding, delivery_mode, and options from snapshot briefs on attention items" do
      slack_url = "https://acme.slack.com/archives/C1/p1796376540000100"

      facts = [
        %{
          "sourceId" => "slack-1",
          "toolkit" => "slack",
          "appName" => "Slack",
          "data" => %{
            "messages" => %{
              "matches" => [
                %{
                  "text" => "Ship today or wait?",
                  "permalink" => slack_url,
                  "channelName" => "app",
                  "ts" => "1796376540.000100"
                }
              ]
            }
          }
        }
      ]

      evidence = %{"slack-1" => [slack_url]}
      context = RecommendationDraft.prepare(facts, evidence, "member")

      briefs = %{
        "s1r1" => %{
          "understanding" => "Decide whether to ship today or wait for the fix.",
          "deliveryMode" => "send",
          "options" => [
            %{"label" => "Ship today", "effect" => "reply", "draft" => "Ship today."}
          ]
        }
      }

      {:ok, snapshot} =
        RecommendationDraft.compile(
          %{"selected" => [%{"id" => "s1r1", "recommendation" => "Decide release timing"}]},
          context,
          %{generation: 1, source_revision: 1, relevance_mode: "member"},
          [],
          briefs: briefs
        )

      snapshot = ProactiveRoutine.attach(snapshot, facts)
      assert :ok = RecommendationContract.validate(snapshot, evidence, [])

      [item] = ProactiveRoutine.items(snapshot)
      assert item["understanding"] == "Decide whether to ship today or wait for the fix."
      assert item["delivery_mode"] == "send"
      assert item["options"] == briefs["s1r1"]["options"]
    end
  end

  describe "settled_by_linked?/2" do
    test "does not deterministically drop cross-source Slack mentions referencing a merged PR" do
      pre_merge_review = %{
        "toolkit" => "slack",
        "relationship" => "mentioned_you",
        "url" =>
          "https://acme.slack.com/archives/C1/p1796407680000100?thread_ts=1796407000.000000",
        "excerpt" =>
          "<@UMEMBER> Please review screenshots for PR #42 (https://github.com/Acme/App/pull/42)",
        "facts" => %{"ts" => "1796407680.000100"}
      }

      pre_merge_release_followup = %{
        "toolkit" => "slack",
        "relationship" => "mentioned_you",
        "url" => "https://acme.slack.com/archives/C1/p1796407680000200",
        "excerpt" =>
          "<@UMEMBER> Once https://github.com/acme/app/pull/42 merges, decide whether to release today",
        "facts" => %{"ts" => "1796407680.000200"}
      }

      linked = [
        %{
          "kind" => "github_pull_request",
          "url" => "https://github.com/acme/app/pull/42",
          "title" => "Simplify settings UI",
          "state" => "closed",
          "merged" => true,
          "merged_at" => "2026-12-04T19:42:18Z",
          "closed_at" => "2026-12-04T19:42:18Z"
        }
      ]

      refute RecommendationCardAuthor.settled_by_linked?(pre_merge_review, linked)
      refute RecommendationCardAuthor.settled_by_linked?(pre_merge_release_followup, linked)
    end

    test "suppresses direct GitHub open-work PRs once merged/closed and passing CI reruns" do
      pr_candidate = %{
        "toolkit" => "github",
        "relationship" => "review_requested_from_you",
        "url" => "https://github.com/acme/app/pull/42",
        "excerpt" => "Simplify settings UI"
      }

      assert RecommendationCardAuthor.settled_by_linked?(pr_candidate, [
               %{
                 "kind" => "github_pull_request",
                 "url" => "https://github.com/acme/app/pull/42",
                 "state" => "closed",
                 "merged" => true
               }
             ])

      refute RecommendationCardAuthor.settled_by_linked?(
               Map.put(pr_candidate, "relationship", "notified_you"),
               [
                 %{
                   "kind" => "github_pull_request",
                   "url" => "https://github.com/acme/app/pull/42",
                   "state" => "closed",
                   "merged" => true
                 }
               ]
             )

      run_candidate = %{
        "toolkit" => "github",
        "relationship" => "failed_in_your_repo",
        "url" => "https://github.com/acme/app/actions/runs/99",
        "excerpt" => "Client Checks failed on feat/x"
      }

      assert RecommendationCardAuthor.settled_by_linked?(run_candidate, [
               %{
                 "kind" => "github_actions_run",
                 "url" => "https://github.com/acme/app/actions/runs/99",
                 "status" => "completed",
                 "conclusion" => "success",
                 "attempt" => 2
               }
             ])

      refute RecommendationCardAuthor.settled_by_linked?(run_candidate, [
               %{
                 "kind" => "github_actions_run",
                 "url" => "https://github.com/acme/app/actions/runs/99",
                 "status" => "completed",
                 "conclusion" => "failure",
                 "attempt" => 1
               }
             ])
    end
  end

  describe "live_evidence_sources/2" do
    test "restricts live link reads to enabled managed GitHub/Slack sources recorded in run.member_subjects" do
      slack = %{
        "appId" => "slack",
        "kind" => "managed_oauth",
        "enabled" => true,
        "connectionId" => "slack-1"
      }

      github_recorded = %{
        "appId" => "github",
        "kind" => "managed_oauth",
        "enabled" => true,
        "connectionId" => "gh-1"
      }

      github_failed_collection = %{
        "appId" => "github",
        "kind" => "managed_oauth",
        "enabled" => true,
        "connectionId" => "gh-unrecorded"
      }

      disabled_slack = %{
        "appId" => "slack",
        "kind" => "managed_oauth",
        "enabled" => false,
        "connectionId" => "slack-disabled"
      }

      linear = %{
        "appId" => "linear",
        "kind" => "managed_oauth",
        "enabled" => true,
        "connectionId" => "lin-1"
      }

      profile = %{
        sources: [slack, github_recorded, github_failed_collection, disabled_slack, linear]
      }

      run = %{
        member_subjects: %{
          "slack-1" => %{"provider_user_id" => "U1", "provider_workspace_id" => "T1"},
          "gh-1" => %{"provider_user_id" => "42"},
          "slack-disabled" => %{"provider_user_id" => "U2", "provider_workspace_id" => "T2"},
          "lin-1" => %{"provider_user_id" => "V1"}
        }
      }

      assert RecommendationCardAuthor.live_evidence_sources(profile, run) == [
               slack,
               github_recorded
             ]
    end
  end

  describe "format_linked_for_model/1" do
    test "retains live status and truncation flags while stripping raw cross-source URLs" do
      formatted =
        RecommendationCardAuthor.format_linked_for_model([
          %{
            "kind" => "github_pull_request",
            "url" => "https://github.com/acme/app/pull/42",
            "title" => "Simplify UI",
            "state" => "closed",
            "merged" => true,
            "merged_at" => "2026-12-04T19:42:18Z"
          },
          %{
            "kind" => "slack_thread",
            "channel" => "#app",
            "replies" => 50,
            "owner_replied" => false,
            "truncated" => true,
            "latest" => [%{"from" => "Lin", "ts" => "1796408000.000100", "text" => "Merged!"}]
          },
          %{
            "kind" => "slack_channel_after",
            "channel" => "#app",
            "messages" => 100,
            "owner_replied" => false,
            "truncated" => true,
            "first" => [%{"from" => "Alex", "ts" => "1796408100.000100", "text" => "Update"}]
          }
        ])

      assert [pr, thread, channel_after] = formatted
      assert pr["ref"] == "acme/app#42"
      assert pr["merged"] == true
      refute Map.has_key?(pr, "url")
      assert thread["truncated"] == true
      assert thread["channel"] == "#app"
      assert channel_after["truncated"] == true
    end
  end

  describe "messages/3" do
    test "keeps system and pre-currentTime user prefix byte-identical across timestamps and items" do
      t0 = ~U[2026-12-22 08:00:00Z]
      t1 = DateTime.add(t0, 185, :second)

      [sys1, user1] =
        RecommendationCardAuthor.messages(
          [%{"id" => "s1r1", "excerpt" => "Ship v0.4 today?"}],
          "en",
          t0
        )

      [sys2, user2] =
        RecommendationCardAuthor.messages(
          [%{"id" => "s2r1", "excerpt" => "Confirm Friday agenda?"}],
          "en",
          t1
        )

      assert sys1.content == sys2.content

      [prefix1, tail1] = String.split(user1.content, ~s("currentTime":), parts: 2)
      [prefix2, tail2] = String.split(user2.content, ~s("currentTime":), parts: 2)

      assert prefix1 == prefix2
      assert prefix1 =~ ~s("outputLanguage":)
      assert prefix1 =~ ~s("contentSchema":)
      assert tail1 != tail2

      decoded = Jason.decode!(user1.content)
      assert decoded["outputLanguage"] == "en"
      assert is_map(decoded["contentSchema"])
      assert decoded["currentTime"] == "2026-12-22T08:00:00Z"
      assert decoded["items"] == [%{"id" => "s1r1", "excerpt" => "Ship v0.4 today?"}]
    end
  end

  describe "author/9 cache stickiness and prompt_caching" do
    defmodule RecordingLLM do
      @moduledoc false
      def complete_stream(_messages, _tools, _on_delta, opts) do
        Agent.update(:card_author_cache_recorder, &[opts | &1])

        {:final,
         Jason.encode!(%{
           "briefs" => [
             %{
               "id" => "s1r1",
               "decisionNeeded" => true,
               "understanding" => "Decide whether to ship today.",
               "options" => [
                 %{"label" => "Ship today", "effect" => "reply", "draft" => "Ship today."}
               ]
             }
           ]
         }), %{"usage" => %{"prompt_tokens" => 120, "completion_tokens" => 30}}}
      end
    end

    defmodule StubGroupContext do
      @moduledoc false
      def get(group_id, _tenant_id) do
        {:ok,
         %{
           "id" => group_id,
           "billing_owner" => %{
             "billing_account_id" => "acct_card_author_1",
             "surface" => "comma"
           }
         }}
      end
    end

    test "injects workspace-isolated prompt_cache_key and disables Anthropic prompt_caching" do
      sandbox_owner = CommaWeb.TestRepoSandbox.start_owner!(:transaction)
      on_exit(fn -> CommaWeb.TestRepoSandbox.stop_owner(sandbox_owner) end)

      start_supervised!(%{
        id: :card_author_cache_recorder,
        start: {Agent, :start_link, [fn -> [] end, [name: :card_author_cache_recorder]]}
      })

      prev_llm = SystemsRuntime.get_env(:salix_agent, :llm)
      prev_gc = SystemsRuntime.get_env(:salix_agent, :group_context_mod)
      tenant_id = SalixStore.Ids.new_tenant_id()

      SystemsRuntime.put_env(:salix_agent, :llm, RecordingLLM)
      SystemsRuntime.put_env(:salix_agent, :group_context_mod, StubGroupContext)

      on_exit(fn ->
        if is_nil(prev_llm),
          do: SystemsRuntime.delete_env(:salix_agent, :llm),
          else: SystemsRuntime.put_env(:salix_agent, :llm, prev_llm)

        if is_nil(prev_gc),
          do: SystemsRuntime.delete_env(:salix_agent, :group_context_mod),
          else: SystemsRuntime.put_env(:salix_agent, :group_context_mod, prev_gc)

        SalixStore.Repo.query!("DELETE FROM subscription_accounts WHERE tenant_id = $1", [
          tenant_id
        ])
      end)

      {:ok, _account} =
        SalixAgent.AccountPool.create(tenant_id, %{
          "credential_kind" => "provider_api_key",
          "source" => "openai",
          "api_key" => "sk-test-card-author-cache"
        })

      slack_url = "https://acme.slack.com/archives/C1/p1796376540000100"

      facts = [
        %{
          "sourceId" => "slack-1",
          "toolkit" => "slack",
          "appName" => "Slack",
          "data" => %{
            "messages" => %{
              "matches" => [
                %{
                  "text" => "Ship today or wait?",
                  "permalink" => slack_url,
                  "channelName" => "app",
                  "ts" => "1796376540.000100"
                }
              ]
            }
          }
        }
      ]

      evidence = %{"slack-1" => [slack_url]}
      context = RecommendationDraft.prepare(facts, evidence, "member")
      draft = %{"selected" => [%{"id" => "s1r1", "recommendation" => "Decide release timing"}]}
      delivery_modes = %{"slack-1" => "send"}
      profile = %{user_id: "usr_card_author_1", sources: []}
      run = %{id: "run_card_author_1", member_subjects: %{}}
      model = %{"kind" => "catalog", "model" => "gpt-5.4", "allow_paid" => true}

      ws1 = %{
        "id" => "ws_card_author_1",
        "router_agent_id" => "agt_card_author_1",
        "default_group_id" => "grp_card_author_1",
        "salix_tenant_id" => tenant_id
      }

      ws2 = %{
        "id" => "ws_card_author_2",
        "router_agent_id" => "agt_card_author_2",
        "default_group_id" => "grp_card_author_2",
        "salix_tenant_id" => tenant_id
      }

      assert {:ok, %{briefs: %{"s1r1" => _}}, _meta} =
               RecommendationCardAuthor.author(
                 ws1,
                 model,
                 profile,
                 run,
                 context,
                 draft,
                 delivery_modes,
                 evidence,
                 15_000
               )

      assert {:ok, %{briefs: %{"s1r1" => _}}, _meta} =
               RecommendationCardAuthor.author(
                 ws1,
                 model,
                 profile,
                 run,
                 context,
                 draft,
                 delivery_modes,
                 evidence,
                 15_000
               )

      assert {:ok, %{briefs: %{"s1r1" => _}}, _meta} =
               RecommendationCardAuthor.author(
                 ws2,
                 model,
                 profile,
                 run,
                 context,
                 draft,
                 delivery_modes,
                 evidence,
                 15_000
               )

      recorded = Agent.get(:card_author_cache_recorder, &Enum.reverse/1)
      assert [opts1, opts2, opts3] = recorded

      assert opts1["prompt_caching"] == false
      assert opts2["prompt_caching"] == false
      assert opts3["prompt_caching"] == false

      expected_ws1 = SalixAgent.LLM.prompt_cache_key("proactive:card_author:ws_card_author_1")
      expected_ws2 = SalixAgent.LLM.prompt_cache_key("proactive:card_author:ws_card_author_2")

      assert opts1["prompt_cache_key"] == expected_ws1
      assert opts2["prompt_cache_key"] == expected_ws1
      assert opts3["prompt_cache_key"] == expected_ws2
      assert expected_ws1 != expected_ws2

      assert opts1["billing_context"]["billing_account_id"] == "acct_card_author_1"
      assert opts1["entrypoint"] == "comma_recommendation_briefs"
      assert opts1["actor_type"] == "system"
    end
  end
end
