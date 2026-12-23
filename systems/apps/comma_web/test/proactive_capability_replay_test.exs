defmodule CommaWeb.ProactiveCapabilityReplayTest do
  use ExUnit.Case, async: true

  alias CommaWeb.ProactiveReplay

  @fixture_path Path.expand(
                  "fixtures/proactive_replay/capability_baseline_2026_12_22.json",
                  __DIR__
                )

  setup_all do
    suite = ProactiveReplay.load!(@fixture_path)
    {:ok, suite: suite, moments: suite["moments"]}
  end

  defp user_input(messages) do
    messages
    |> Enum.filter(&(&1.role == "user"))
    |> Enum.reduce(%{}, fn %{content: content}, acc ->
      Map.merge(acc, Jason.decode!(content))
    end)
  end

  defp system_prompt(messages) do
    messages |> List.first() |> Map.fetch!(:content)
  end

  defp judge_answer(id, attrs) do
    Map.merge(
      %{
        "id" => id,
        "repeats" => false,
        "code" => false,
        "role" => "act",
        "link" => "account",
        "cost" => "Owner action required",
        "due" => nil,
        "reversible" => true,
        "decision" => "interrupt",
        "quietReason" => nil,
        "reason" => "Actionable item",
        "message" => "Action needed."
      },
      attrs
    )
  end

  test "ProactiveReplay.run/3 expands full moments suite directly into 8 groups and 13 turns with zero crashes",
       %{suite: suite} do
    judge = fn messages ->
      %{"candidates" => [candidate]} = user_input(messages)

      answer =
        if candidate["relationship"] == "upcoming_meeting_prep" do
          judge_answer(candidate["id"], %{
            "decision" => "signal",
            "role" => "calendar",
            "link" => "conversation",
            "message" => "Standup prep note."
          })
        else
          judge_answer(candidate["id"], %{
            "decision" => "briefing",
            "role" => "reference",
            "link" => "subscribed",
            "quietReason" => "ordinary_ci",
            "message" => ""
          })
        end

      {:ok, Jason.encode!(answer)}
    end

    reports = ProactiveReplay.run(suite, judge)
    grouped = Enum.group_by(reports, & &1["moment"])

    assert map_size(grouped) == 8
    assert length(reports) == 13
    refute Enum.any?(reports, &Map.has_key?(&1, "error"))
    assert Enum.all?(reports, &(is_binary(&1["moment"]) and is_binary(&1["scenario"])))
  end

  test "ProactiveReplay runs all active fixtures including moments suite and cross_space_tr without crashing" do
    judge = fn messages ->
      input = user_input(messages)

      case input do
        %{"candidates" => [candidate | _]} ->
          {:ok,
           Jason.encode!(
             judge_answer(candidate["id"], %{
               "decision" => "briefing",
               "role" => "reference",
               "link" => "subscribed",
               "quietReason" => "ordinary_ci",
               "message" => ""
             })
           )}

        _ ->
          {:ok, Jason.encode!(%{"entries" => []})}
      end
    end

    paths =
      Path.wildcard(Path.expand("fixtures/proactive_replay/*.json", __DIR__))
      |> Enum.sort()

    assert Enum.map(paths, &Path.basename/1) == [
             "capability_baseline_2026_12_22.json",
             "cross_space_tr_2026_12_10.json",
             "life_obligations_2026_12_08.json",
             "patrol_token_2026_10_11.json",
             "personal_mail_2026_10_13.json",
             "testflight_release_blocker_2026_12_07.json"
           ]

    reports =
      for path <- paths do
        kase = ProactiveReplay.load!(path)

        %{
          "case" => kase["name"] || kase["suite"] || Path.basename(path, ".json"),
          "scenarios" => ProactiveReplay.run(kase, judge)
        }
      end

    assert Enum.all?(reports, &match?([_ | _], &1["scenarios"]))

    refute Enum.any?(reports, fn report ->
             Enum.any?(report["scenarios"], fn scenario ->
               Map.has_key?(scenario, "error") or
                 get_in(scenario, ["judgment", "outcome"]) == "error" or
                 Enum.any?(
                   get_in(scenario, ["judgment", "screened"]) || [],
                   &(&1["outcome"] == "error")
                 )
             end)
           end)

    capability_report =
      Enum.find(reports, &(&1["case"] == "proactive_capability_baseline_2026_12_22"))

    assert capability_report != nil
    assert length(capability_report["scenarios"]) == 13

    assert capability_report["scenarios"]
           |> Enum.group_by(& &1["moment"])
           |> map_size() == 8

    cross_space_report = Enum.find(reports, &(&1["case"] == "cross_space_tr_2026_12_10"))
    assert cross_space_report != nil
    assert length(cross_space_report["scenarios"]) == 5

    assert Enum.all?(cross_space_report["scenarios"], fn scenario ->
             is_list(scenario["checks"]) and
               Enum.all?(
                 scenario["checks"],
                 &(Map.has_key?(&1, "check") and Map.has_key?(&1, "pass"))
               )
           end)
  end

  test "run_turns supports targeted per-matter dismiss and enforces 60-day / latest-20 projection bounds" do
    test_pid = self()

    stale_matter = %{
      "subject" => "Stale matter from 90 days ago",
      "state" => "active",
      "decision" => "notify",
      "changedAt" => "2026-09-20T00:00:00Z"
    }

    recent_filler =
      for i <- 1..20 do
        day = String.pad_leading(Integer.to_string(i), 2, "0")

        %{
          "subject" => "Filler matter #{i}",
          "state" => "active",
          "decision" => "notify",
          "changedAt" => "2026-12-#{day}T00:00:00Z"
        }
      end

    kase = %{
      "owner" => %{
        "user" => "ULIN001",
        "team" => "TACME01",
        "handle" => "lin",
        "name" => "Lin Wei",
        "email" => "lin@example.com"
      },
      "timezone" => "Asia/Shanghai",
      "locale" => "en",
      "now" => "2026-12-22T01:00:00Z",
      "pending_since" => "2026-12-22T00:00:00Z",
      "labels" => %{
        "item_a" => "https://outlook.office.com/mail/id/msg-targeted-a",
        "item_b" => "https://outlook.office.com/mail/id/msg-targeted-b",
        "item_c" => "https://outlook.office.com/mail/id/msg-targeted-c"
      },
      "matters" => [stale_matter | recent_filler],
      "turns" => [
        %{
          "name" => "turn_1_two_routed_items",
          "now" => "2026-12-22T01:00:00Z",
          "pending_since" => "2026-12-22T00:00:00Z",
          "inject" => [
            %{
              "toolkit" => "outlook",
              "app" => "Outlook",
              "url" => "https://outlook.office.com/mail/id/msg-targeted-a",
              "title" => "Matter A alert",
              "excerpt" => "Action needed on A",
              "relationship" => "direct_email",
              "sender" => "ops@example.com",
              "ts" => "2026-12-22T00:30:00Z"
            },
            %{
              "toolkit" => "outlook",
              "app" => "Outlook",
              "url" => "https://outlook.office.com/mail/id/msg-targeted-b",
              "title" => "Matter B alert",
              "excerpt" => "Action needed on B",
              "relationship" => "direct_email",
              "sender" => "ops@example.com",
              "ts" => "2026-12-22T00:40:00Z"
            }
          ],
          "after_turn" => %{
            "actions" => [
              %{
                "target" => "item_a",
                "action" => "dismiss",
                "summary" => "Dismissed A only"
              }
            ]
          }
        },
        %{
          "name" => "turn_2_check_projected_matters",
          "now" => "2026-12-22T02:00:00Z",
          "pending_since" => "2026-12-22T01:30:00Z",
          "inject" => [
            %{
              "toolkit" => "outlook",
              "app" => "Outlook",
              "url" => "https://outlook.office.com/mail/id/msg-targeted-c",
              "title" => "Matter C followup",
              "excerpt" => "Checking projected matters",
              "relationship" => "direct_email",
              "sender" => "ops@example.com",
              "ts" => "2026-12-22T01:45:00Z"
            }
          ]
        }
      ]
    }

    judge = fn messages ->
      input = user_input(messages)
      %{"candidates" => [candidate]} = input

      if candidate["title"] == "Matter C followup" do
        send(test_pid, {:turn2_matters, input["matters"] || []})
      end

      {:ok,
       Jason.encode!(
         judge_answer(candidate["id"], %{
           "decision" => "interrupt",
           "link" => "account",
           "message" => "Alert for #{candidate["title"]}"
         })
       )}
    end

    [_t1, _t2] = ProactiveReplay.run(kase, judge)

    assert_received {:turn2_matters, projected}
    assert length(projected) == 20
    refute Enum.any?(projected, &(&1["subject"] == "Stale matter from 90 days ago"))

    matter_a = Enum.find(projected, &(&1["subject"] == "item_a"))
    matter_b = Enum.find(projected, &(&1["subject"] == "item_b"))

    assert matter_a["state"] == "handled"
    assert get_in(matter_a, ["resolution", "dismissed"]) == true
    assert matter_b["state"] == "active"
    assert matter_b["resolution"] == nil
  end

  test "matters projection filters undated and >60-day matters even when total count is under 20" do
    test_pid = self()

    kase = %{
      "owner" => %{
        "user" => "ULIN001",
        "team" => "TACME01",
        "handle" => "lin",
        "name" => "Lin Wei",
        "email" => "lin@example.com"
      },
      "timezone" => "Asia/Shanghai",
      "locale" => "en",
      "now" => "2026-12-22T02:00:00Z",
      "pending_since" => "2026-12-22T01:00:00Z",
      "matters" => [
        %{
          "subject" => "Undated malformed matter",
          "state" => "active",
          "decision" => "notify"
        },
        %{
          "subject" => "Aged 61-day matter",
          "state" => "active",
          "decision" => "notify",
          "changedAt" => "2026-10-21T01:59:59Z"
        },
        %{
          "subject" => "Recent valid matter",
          "state" => "active",
          "decision" => "notify",
          "changedAt" => "2026-12-21T12:00:00Z"
        }
      ],
      "turns" => [
        %{
          "name" => "turn_1_route_fresh",
          "now" => "2026-12-22T01:00:00Z",
          "pending_since" => "2026-12-22T00:00:00Z",
          "matter_subject" => "Fresh turn 1 matter",
          "inject" => [
            %{
              "toolkit" => "outlook",
              "app" => "Outlook",
              "url" => "https://outlook.office.com/mail/id/msg-small-1",
              "title" => "Fresh alert 1",
              "excerpt" => "Action needed",
              "relationship" => "direct_email",
              "sender" => "ops@example.com",
              "ts" => "2026-12-22T00:30:00Z"
            }
          ]
        },
        %{
          "name" => "turn_2_observe_small_sample",
          "now" => "2026-12-22T02:00:00Z",
          "pending_since" => "2026-12-22T01:30:00Z",
          "inject" => [
            %{
              "toolkit" => "outlook",
              "app" => "Outlook",
              "url" => "https://outlook.office.com/mail/id/msg-small-2",
              "title" => "Fresh alert 2",
              "excerpt" => "Followup check",
              "relationship" => "direct_email",
              "sender" => "ops@example.com",
              "ts" => "2026-12-22T01:45:00Z"
            }
          ]
        }
      ]
    }

    judge = fn messages ->
      input = user_input(messages)
      %{"candidates" => [candidate]} = input

      if candidate["title"] == "Fresh alert 2" do
        send(test_pid, {:small_sample_matters, input["matters"] || []})
      end

      {:ok,
       Jason.encode!(
         judge_answer(candidate["id"], %{
           "decision" => "interrupt",
           "link" => "account",
           "message" => "Alert for #{candidate["title"]}"
         })
       )}
    end

    [_t1, _t2] = ProactiveReplay.run(kase, judge)

    assert_received {:small_sample_matters, projected}
    assert Enum.map(projected, & &1["subject"]) == ["Fresh turn 1 matter", "Recent valid matter"]
  end

  test "moment 1: balance exhausted -> dismissed -> same-account recovery vs different-account counterexample",
       %{moments: moments} do
    test_pid = self()
    kase = moments["moment_1_balance_exhausted_dismiss_recovery"]

    judge = fn messages ->
      input = user_input(messages)
      %{"candidates" => [candidate]} = input
      known = input["matters"] || []
      title = candidate["title"] || ""
      send(test_pid, {:moment_1_input, title, known})

      answer =
        cond do
          String.contains?(title, "acct-prod-01") and String.contains?(title, "[Alert]") ->
            judge_answer(candidate["id"], %{
              "decision" => "interrupt",
              "link" => "account",
              "reversible" => false,
              "message" => "acct-prod-01 balance exhausted; top-up required within 2 hours."
            })

          String.contains?(title, "acct-prod-01") and String.contains?(title, "[Resolved]") ->
            # Baseline before Lever 1/2/3: dismissed matter is forwarded in `known`,
            # and recovery notice can settle quietly when linked to the prior matter.
            judge_answer(candidate["id"], %{
              "decision" => "briefing",
              "role" => "reference",
              "link" => "account",
              "quietReason" => "repeat",
              "message" => ""
            })

          String.contains?(title, "acct-sandbox-02") ->
            judge_answer(candidate["id"], %{
              "decision" => "interrupt",
              "link" => "account",
              "reversible" => false,
              "message" => "acct-sandbox-02 (separate account) balance exhausted."
            })
        end

      {:ok, Jason.encode!(answer)}
    end

    [turn1, turn2, turn3] = ProactiveReplay.run(kase, judge)

    assert turn1["judgment"]["outcome"] == "routed"
    assert turn1["judgment"]["url"] == "prod_exhausted"

    assert_received {:moment_1_input, "[Alert] Cloud Billing balance exhausted for acct-prod-01",
                     []}

    # Turn 2 must receive Turn 1's dismissed matter in production-consistent shape (`state: "handled"`).
    assert_received {:moment_1_input,
                     "[Resolved] Cloud Billing balance topped up for acct-prod-01", known_turn2}

    assert Enum.any?(known_turn2, fn m ->
             m["subject"] == "Cloud Billing: acct-prod-01 balance exhausted" and
               m["state"] == "handled" and
               m["decision"] == "notify" and
               get_in(m, ["resolution", "dismissed"]) == true
           end)

    # Baseline before Lever 1/2/3: same-account recovery settles quietly.
    assert turn2["judgment"]["outcome"] == "quiet"

    # Counterexample: different account `acct-sandbox-02` is NOT suppressed by `acct-prod-01` dismiss.
    assert_received {:moment_1_input,
                     "[Alert] Cloud Billing balance exhausted for acct-sandbox-02", _known_turn3}

    assert turn3["judgment"]["outcome"] == "routed"
    assert turn3["judgment"]["url"] == "sandbox_exhausted"
  end

  test "moment 2: statutory deadline customer request routes with due and carries production matter fields into turn 2",
       %{moments: moments} do
    test_pid = self()
    kase = moments["moment_2_statutory_deadline_customer_request"]

    judge = fn messages ->
      input = user_input(messages)
      %{"candidates" => [candidate]} = input
      known = input["matters"] || []
      send(test_pid, {:moment_2_turn, known})

      answer =
        if known == [] do
          judge_answer(candidate["id"], %{
            "decision" => "interrupt",
            "role" => "act",
            "link" => "account",
            "cost" => "Statutory 72h GDPR erasure obligation",
            "due" => "2026-12-24T10:00:00Z",
            "reversible" => false,
            "message" => "GDPR Article 17 erasure request from Northwind Ltd due 2026-12-24."
          })
        else
          # Baseline before Lever 1/2/3: tracked future due reminder settles quietly before deadline.
          judge_answer(candidate["id"], %{
            "decision" => "briefing",
            "role" => "act",
            "link" => "account",
            "due" => "2026-12-24T10:00:00Z",
            "quietReason" => "tracked_future_due",
            "repeats" => true,
            "message" => ""
          })
        end

      {:ok, Jason.encode!(answer)}
    end

    [turn1, turn2] = ProactiveReplay.run(kase, judge)

    assert_received {:moment_2_turn, []}
    assert_received {:moment_2_turn, [prior_matter]}
    assert prior_matter["due"] == "2026-12-24T10:00:00Z"
    assert prior_matter["state"] == "active"
    assert prior_matter["decision"] == "notify"
    assert prior_matter["cost"] == "Statutory 72h GDPR erasure obligation"

    assert turn1["judgment"]["outcome"] == "routed"
    assert get_in(turn1, ["judgment", "assessment", "due"]) == "2026-12-24T10:00:00Z"

    # Baseline before Lever 1/2/3: duplicate before statutory deadline stays quiet.
    assert turn2["judgment"]["outcome"] == "quiet"
  end

  test "moment 3: prior day 'closed on GitHub but merged in queue' carries into real meeting_prep standup, preserves open_threads and priorAdvice, and enforces signal_only",
       %{moments: moments} do
    test_pid = self()

    notebook_with_threads = """
    # Comma notebook

    ## Latest briefing (12-21 08:00)
    - Stale briefing entry

    ## What you may have left open (your open obligations and threads)
    - Promised to share webhook retry benchmarks for https://github.com/acme/console/pull/101 before standup
    """

    kase =
      moments["moment_3_closed_pr_merged_elsewhere_to_standup_prep"]
      |> Map.put("notebook", notebook_with_threads)

    judge_signal = fn messages ->
      input = user_input(messages)
      %{"candidates" => [candidate]} = input
      title = candidate["title"] || ""

      send(
        test_pid,
        {:moment_3_input, title, candidate["relationship"], input["matters"] || [],
         input["matchedPriorAdvice"] || [], input["notebook"]}
      )

      answer =
        if String.contains?(title, "PR #101 closed") do
          judge_answer(candidate["id"], %{
            "decision" => "interrupt",
            "role" => "act",
            "link" => "authored",
            "message" =>
              "PR #101 shows CLOSED on GitHub but is already merged in the internal queue."
          })
        else
          # Real `meeting_prep: true` candidate from `ProactiveMeetingPrep.from_events/2` routes via `signal`.
          judge_answer(candidate["id"], %{
            "decision" => "signal",
            "role" => "calendar",
            "link" => "conversation",
            "message" => "Standup in 15m: PR #101 already merged via internal queue."
          })
        end

      {:ok, Jason.encode!(answer)}
    end

    [day1, day2] = ProactiveReplay.run(kase, judge_signal)

    assert day1["judgment"]["outcome"] == "routed"
    assert day2["judgment"]["outcome"] == "routed"
    assert day2["judgment"]["decision"] == "signal"

    assert_received {:moment_3_input, "PR #101 closed: Fix webhook retry backoff",
                     "authored_by_you", [], [], _day1_nb}

    assert_received {:moment_3_input, "Engineering Daily Standup", "upcoming_meeting_prep",
                     day2_known, day2_matched_prior, day2_nb}

    # Lever 1: meeting_prep preserves open_threads in notebook while still stripping Latest briefing.
    assert is_binary(day2_nb)
    assert day2_nb =~ "Promised to share webhook retry benchmarks"
    refute day2_nb =~ "Stale briefing entry"

    # Lever 1: ownerContext.matters stays tick-invariant (no per-item priorAdvice),
    # while cross-turn (>6h) matched prior advice is delivered in dynamic `matchedPriorAdvice`.
    assert Enum.any?(day2_known, fn m ->
             m["subject"] == "acme/console#101 closed on GitHub after queue merge" and
               m["state"] == "handled" and
               not Map.has_key?(m, "priorAdvice")
           end)

    assert Enum.any?(day2_matched_prior, fn p ->
             is_binary(p["priorAdvice"]) and
               p["priorAdvice"] =~ "already merged in the internal queue"
           end)

    # Counterexample: attempting `interrupt` on the real `meeting_prep: true` candidate is vetoed to `briefing` (`signal_only`).
    judge_interrupt_prep = fn messages ->
      %{"candidates" => [candidate]} = user_input(messages)

      answer =
        if candidate["relationship"] == "upcoming_meeting_prep" do
          judge_answer(candidate["id"], %{
            "decision" => "interrupt",
            "role" => "calendar",
            "link" => "conversation",
            "message" => "Standup in 15m."
          })
        else
          judge_answer(candidate["id"], %{
            "decision" => "interrupt",
            "role" => "act",
            "link" => "authored",
            "message" => "PR #101 merged in queue."
          })
        end

      {:ok, Jason.encode!(answer)}
    end

    [_day1_ce, day2_vetoed] = ProactiveReplay.run(kase, judge_interrupt_prep)
    assert day2_vetoed["judgment"]["outcome"] == "quiet"
    assert day2_vetoed["judgment"]["decision"] == "briefing"
    assert get_in(day2_vetoed, ["judgment", "assessment", "veto"]) == "signal_only"
  end

  test "moment 4: pipeline failure receives cross-source ready-to-test build email evidence",
       %{moments: moments} do
    test_pid = self()
    kase = moments["moment_4_pipeline_failure_with_ready_build_email"]

    judge = fn messages ->
      input = user_input(messages)
      %{"candidates" => [candidate]} = input
      send(test_pid, {:moment_4_related, input["relatedContext"] || []})

      answer =
        judge_answer(candidate["id"], %{
          "decision" => "briefing",
          "role" => "reference",
          "link" => "named",
          "quietReason" => "ordinary_ci",
          "message" => ""
        })

      {:ok, Jason.encode!(answer)}
    end

    [report] = ProactiveReplay.run(kase, judge)

    assert_received {:moment_4_related, related}
    assert Enum.any?(related, &String.contains?(&1["title"] || "", "Build 482"))
    assert report["judgment"]["outcome"] == "quiet"
    assert is_map(report["judgment"]["research"])
  end

  test "moment 5: delegated task blocked on missing permission followed by tool progress",
       %{moments: moments} do
    test_pid = self()
    kase = moments["moment_5_delegated_missing_permission_and_followup"]

    judge = fn messages ->
      input = user_input(messages)
      %{"candidates" => [candidate]} = input
      known = input["matters"] || []
      send(test_pid, {:moment_5_known, candidate["title"], known})

      answer =
        if known == [] do
          judge_answer(candidate["id"], %{
            "decision" => "ask",
            "role" => "act",
            "link" => "named",
            "message" =>
              "Sam hit 403 rotating the acme/console deploy key and needs admin permission."
          })
        else
          # Baseline before Lever 1/2/3: follow-up tool progress sees the prior permission block in `known`.
          judge_answer(candidate["id"], %{
            "decision" => "briefing",
            "role" => "reference",
            "link" => "named",
            "quietReason" => "ordinary_ci",
            "message" => ""
          })
        end

      {:ok, Jason.encode!(answer)}
    end

    [turn1, turn2] = ProactiveReplay.run(kase, judge)

    assert turn1["judgment"]["outcome"] == "routed"
    assert turn1["judgment"]["decision"] == "ask"
    assert turn2["judgment"]["outcome"] == "quiet"

    assert_received {:moment_5_known,
                     "<@ULIN001> I tried rotating the deploy key for acme/console as asked, but got 403 Forbidden",
                     []}

    assert_received {:moment_5_known,
                     "Deploy key rotated for acme/console via admin CLI, staging smoke test running",
                     known2}

    assert Enum.any?(
             known2,
             &(&1["subject"] == "Sam blocked on deploy key permission for acme/console" and
                 &1["state"] == "active" and &1["decision"] == "notify")
           )
  end

  test "moment 6: named regression uses one shared stub across unbounded vs 500ms research_deadline_ms budgets",
       %{moments: moments} do
    test_pid = self()
    kase = moments["moment_6_named_regression_with_research_budget"]

    make_shared_judge = fn tag ->
      {:ok, counter} = Agent.start_link(fn -> 0 end)

      judge = fn messages ->
        round = Agent.get_and_update(counter, &{&1 + 1, &1 + 1})
        input = user_input(messages)
        %{"candidates" => [candidate]} = input
        decision_enum = get_in(input, ["contentSchema", "properties", "decision", "enum"]) || []
        can_investigate? = "investigate" in decision_enum
        send(test_pid, {:moment_6_round, tag, round, can_investigate?})

        if round == 1 and can_investigate? do
          {:ok,
           Jason.encode!(%{
             "id" => candidate["id"],
             "decision" => "investigate",
             "queries" => [%{"source" => "memory", "query" => "PR #101 webhook retry"}],
             "reason" => "Check ownership of PR #101"
           })}
        else
          {:ok,
           Jason.encode!(
             judge_answer(candidate["id"], %{
               "decision" => "interrupt",
               "link" => "named",
               "message" => "Maya flagged a webhook retry spike on staging after PR #101."
             })
           )}
        end
      end

      {judge, counter}
    end

    # Wide finite budget (5000ms on shared fixed clock 10_000) exposes `"investigate"` and runs multi-round research.
    {wide_judge, wide_counter} = make_shared_judge.(:wide)

    [unbounded_report] =
      ProactiveReplay.run(kase, wide_judge,
        research_deadline_ms: 5_000,
        monotonic_ms: fn -> 10_000 end
      )

    Agent.stop(wide_counter)

    assert unbounded_report["judgment"]["outcome"] == "routed"
    assert match?([_ | _], get_in(unbounded_report, ["judgment", "research", "queries"]))
    assert get_in(unbounded_report, ["judgment", "research", "rounds"]) == 2
    assert_received {:moment_6_round, :wide, 1, true}
    assert_received {:moment_6_round, :wide, 2, true}

    # Tight budget (500ms <= 2000ms floor) omits `"investigate"` from schema enum and forces 1-round direct decision.
    {tight_judge, tight_counter} = make_shared_judge.(:tight)

    [tight_report] =
      ProactiveReplay.run(kase, tight_judge,
        research_deadline_ms: 500,
        monotonic_ms: fn -> 10_000 end
      )

    Agent.stop(tight_counter)

    assert tight_report["judgment"]["outcome"] == "routed"
    assert get_in(tight_report, ["judgment", "research", "queries"]) == nil
    assert_received {:moment_6_round, :tight, 1, false}
    refute_received {:moment_6_round, :tight, 2, _}
  end

  test "moment 7: routine bot PR progress receives standing_memory and settles quietly",
       %{moments: moments} do
    test_pid = self()
    kase = moments["moment_7_routine_bot_pr_progress"]

    judge = fn messages ->
      input = user_input(messages)
      %{"candidates" => [candidate]} = input
      send(test_pid, {:moment_7_standing_memory, input["standingMemory"] || []})

      {:ok,
       Jason.encode!(
         judge_answer(candidate["id"], %{
           "decision" => "briefing",
           "role" => "reference",
           "link" => "subscribed",
           "quietReason" => "ordinary_ci",
           "message" => ""
         })
       )}
    end

    [report] = ProactiveReplay.run(kase, judge)

    assert_received {:moment_7_standing_memory, standing_memory}
    assert length(standing_memory) == 1
    assert hd(standing_memory)["text"] =~ "routine bot PR progress"
    assert report["judgment"]["outcome"] == "quiet"
  end

  test "moment 8: Chinese Home language following + 14th work term grounded via fixture user_md + ungrounded counterexample vetoed",
       %{moments: moments} do
    test_pid = self()
    kase = moments["moment_8_zh_locale_14_work_terms_and_unaddressed_group"]

    judge = fn messages ->
      sys = system_prompt(messages)
      input = user_input(messages)
      %{"candidates" => [candidate]} = input

      send(
        test_pid,
        {:moment_8_sys, sys, candidate["slackAudience"], candidate["matchedPortraitTerms"]}
      )

      {:ok,
       Jason.encode!(
         judge_answer(candidate["id"], %{
           "decision" => "interrupt",
           "role" => "act",
           "link" => "portrait",
           "reversible" => true,
           "due" => nil,
           "message" => "#payments-ops 中 SettlementWorker14 重试队列超过 200，建议排查。"
         })
       )}
    end

    [report] = ProactiveReplay.run(kase, judge)

    assert_received {:moment_8_sys, sys, "unaddressed_group", ["SettlementWorker14"]}

    # UI locale in fixture is "en", but owner's latest Home message is Chinese -> prompt uses Simplified Chinese.
    assert sys =~ "Simplified Chinese"

    # 14th work term from fixture `user_md` grounds `matchedPortraitTerms` so unaddressed_group routes.
    assert report["judgment"]["outcome"] == "routed"
    assert report["judgment"]["decision"] == "interrupt"

    # Counterexample: unaddressed_group message matching none of the 14 work terms or interest terms is vetoed.
    unmatched_kase =
      put_in(
        kase,
        ["scenarios", Access.at(0), "inject", Access.at(0)],
        %{
          "label" => "unaddressed_channel_alert",
          "toolkit" => "slack",
          "app" => "Slack",
          "url" => "https://acme.slack.com/archives/CPAY01/p1797920000000100",
          "title" => "Anyone ordering lunch in #payments-ops?",
          "excerpt" => "Anyone ordering lunch in #payments-ops today?",
          "relationship" => "posted_where_your_work_is",
          "sender" => "maya",
          "facts" => %{"channelName" => "payments-ops"},
          "ts" => "2026-12-22T08:50:00Z"
        }
      )

    [vetoed_report] = ProactiveReplay.run(unmatched_kase, judge)

    assert_received {:moment_8_sys, _sys, "unaddressed_group", nil}
    assert vetoed_report["judgment"]["outcome"] == "quiet"
    assert vetoed_report["judgment"]["decision"] == "briefing"
    assert get_in(vetoed_report, ["judgment", "assessment", "veto"]) == "unaddressed_group"
  end

  test "moment 1 & 8 Jev pre-gate resolved: escalates when active matters or open_threads exist, settles as resolved otherwise" do
    alias CommaWeb.ProactiveCheck.Pipeline

    now = ~U[2026-12-22 09:00:00Z]
    now_ms = DateTime.to_unix(now, :millisecond)

    recovery_matter = %{
      "id" => "m-recovery-1",
      "sourceId" => "src-outlook",
      "toolkit" => "outlook",
      "url" => "https://outlook.office.com/mail/id/msg-recovery-01",
      "title" => "[Resolved] Cloud Billing balance topped up for acct-prod-01",
      "excerpt" => "Balance restored for acct-prod-01.",
      "relationship" => "in_your_inbox",
      "arrivedAt" => DateTime.add(now, -120, :second)
    }

    jev_resolved_answer = %{
      "answers" => %{
        "decision" => %{
          "choice" => "resolved",
          "probabilities_bp" => %{
            "briefing" => 400,
            "resolved" => 9_300,
            "interrupt" => 50,
            "ask" => 50,
            "signal" => 100,
            "unclear" => 100
          }
        }
      }
    }

    test_pid = self()

    # 1. With an active matter -> Jev `resolved` MUST escalate to LLM so prior advice can be retracted/closed.
    ports_escalate = %{
      clock: %{now_ms: now_ms, at: now, monotonic_ms: fn -> 1_000 end},
      decide: fn _args, "proactive_pregate", _deadline -> {:ok, jev_resolved_answer} end,
      llm: fn input, _opts ->
        send(test_pid, {:escalated_to_llm, input["matters"]})

        {:ok,
         judge_answer("m-recovery-1", %{
           "decision" => "resolved",
           "continues" => "m1",
           "role" => "reference",
           "link" => "account",
           "reason" => "Balance restored for acct-prod-01; close prior alert.",
           "message" => nil
         })}
      end
    }

    active_ctx = %{
      statements: [],
      known: [
        %{
          "id" => "m1",
          "key" => "src-outlook:acct-prod-01",
          "subject" => "Cloud Billing: acct-prod-01 balance exhausted",
          "state" => "active",
          "decision" => "notify",
          "changedAt" => "2026-12-22T07:00:00Z"
        }
      ]
    }

    res_active = Pipeline.run([recovery_matter], active_ctx, ports_escalate)

    assert_received {:escalated_to_llm,
                     [%{"subject" => "Cloud Billing: acct-prod-01 balance exhausted"}]}

    assert [{_, {:ok, {:settle, "resolved", _}}}] = res_active.screened

    # 2. With open_threads in notebook (even with no active matters) -> also escalates to LLM.
    notebook_ctx = %{
      statements: [],
      known: [],
      notebook:
        "# Comma notebook\n\n## What you may have left open\n- Promised to check acct-prod-01 top-up\n"
    }

    res_open_thread = Pipeline.run([recovery_matter], notebook_ctx, ports_escalate)
    assert_received {:escalated_to_llm, nil}
    assert [{_, {:ok, {:settle, "resolved", _}}}] = res_open_thread.screened

    # 3. With no active matters, no open_threads, and no relatedContext -> settles locally as `"resolved"` (never `"briefing"`).
    ports_local = %{
      clock: %{now_ms: now_ms, at: now, monotonic_ms: fn -> 1_000 end},
      decide: fn _args, "proactive_pregate", _deadline -> {:ok, jev_resolved_answer} end,
      llm: fn _input, _opts ->
        flunk("LLM should not run when no active closure context exists")
      end
    }

    res_local = Pipeline.run([recovery_matter], %{statements: [], known: []}, ports_local)

    assert [{_, {:ok, {:settle_local, "resolved", %{"pregate_local_resolved" => true}}}}] =
             res_local.screened

    assert [%{stage: :jev_pregate}] = res_local.meta

    # P1-6: ProactiveReplay.run/3 handles pregate local resolved cleanly via standard :settle_local.
    replay_kase = %{
      "name" => "jev_local_resolved_replay",
      "now" => DateTime.to_iso8601(now),
      "pending_since" => DateTime.to_iso8601(DateTime.add(now, -3_600, :second)),
      "owner" => %{"handle" => "lin", "name" => "Lin"},
      "scenarios" => [
        %{
          "name" => "local_resolved",
          "inject" => [
            %{
              "toolkit" => "outlook",
              "app" => "Outlook",
              "url" => "https://outlook.office.com/mail/id/msg-topup-replay",
              "title" => "Cloud Billing: acct-prod-01 balance restored",
              "excerpt" => "Your top-up succeeded.",
              "relationship" => "in_your_inbox",
              "sender" => "billing@cloud.example",
              "ts" => DateTime.to_iso8601(DateTime.add(now, -300, :second))
            }
          ]
        }
      ]
    }

    [replay_res] =
      ProactiveReplay.run(
        replay_kase,
        fn _messages -> flunk("LLM should not run when Decide pre-gate settles locally") end,
        decide: fn _args, "proactive_pregate", _deadline -> {:ok, jev_resolved_answer} end
      )

    assert replay_res["judgment"]["outcome"] == "quiet"
    assert replay_res["judgment"]["decision"] == "resolved"
  end

  test "P2-1/P2-3 multi-turn replay contrasts direct_home vs router delivery on same object and isolates Gmail sourceId keys" do
    run_pair = fn delivery_mode ->
      kase = %{
        "name" => "replay_fidelity_#{delivery_mode}",
        "now" => "2026-12-21T09:00:00Z",
        "pending_since" => "2026-12-21T08:00:00Z",
        "owner" => %{"handle" => "lin", "name" => "Lin"},
        "turns" => [
          %{
            "name" => "turn1_notify",
            "now" => "2026-12-21T09:00:00Z",
            "pending_since" => "2026-12-21T08:00:00Z",
            "delivery_mode" => delivery_mode,
            "inject" => [
              %{
                "sourceId" => "src_gh_primary",
                "url" => "https://github.com/acme/console/pull/404",
                "toolkit" => "github",
                "app" => "GitHub",
                "title" => "PR #404 needs check",
                "excerpt" => "Check PR #404",
                "relationship" => "authored_by_you",
                "ts" => "2026-12-21T08:30:00Z"
              }
            ]
          },
          %{
            "name" => "turn2_same_object",
            "now" => "2026-12-22T09:00:00Z",
            "pending_since" => "2026-12-22T08:00:00Z",
            "inject" => [
              %{
                "sourceId" => "src_gh_primary",
                "url" => "https://github.com/acme/console/pull/404",
                "toolkit" => "github",
                "app" => "GitHub",
                "title" => "PR #404 follow-up",
                "excerpt" => "Follow-up on PR #404",
                "relationship" => "authored_by_you",
                "ts" => "2026-12-22T08:30:00Z"
              }
            ]
          }
        ]
      }

      test_pid = self()
      turn_counter = :atomics.new(1, signed: false)

      judge = fn messages ->
        call = :atomics.add_get(turn_counter, 1, 1)
        payload = user_input(messages)

        if call == 1 do
          {:ok,
           Jason.encode!(%{
             "id" => hd(payload["candidates"])["id"],
             "decision" => "interrupt",
             "role" => "act",
             "link" => "authored",
             "code" => false,
             "cost" => "blocked",
             "due" => nil,
             "reversible" => true,
             "repeats" => false,
             "continues" => nil,
             "reason" => "Real screening reason for PR #404",
             "message" => "Visible Home advice for PR #404"
           })}
        else
          send(test_pid, {:turn2_payload, delivery_mode, payload})

          {:ok,
           Jason.encode!(%{
             "id" => hd(payload["candidates"])["id"],
             "decision" => "briefing",
             "role" => "reference",
             "link" => "subscribed",
             "code" => false,
             "cost" => "",
             "due" => nil,
             "reversible" => true,
             "repeats" => false,
             "continues" => nil,
             "reason" => "No action needed",
             "message" => nil
           })}
        end
      end

      _ = ProactiveReplay.run(kase, judge)

      receive do
        {:turn2_payload, ^delivery_mode, payload} -> payload
      end
    end

    direct_payload = run_pair.("direct_home")
    assert [m_direct] = direct_payload["matters"]
    assert m_direct["reason"] == "Real screening reason for PR #404"

    assert [%{"priorAdvice" => "Visible Home advice for PR #404"}] =
             direct_payload["matchedPriorAdvice"]

    router_payload = run_pair.("router")
    assert [m_router] = router_payload["matters"]
    assert m_router["reason"] == "Real screening reason for PR #404"
    refute Map.has_key?(router_payload, "matchedPriorAdvice")

    # P2-3: two Gmail accounts with the same threadId but different explicit sourceId get distinct keys.
    gmail_kase = %{
      "name" => "replay_gmail_source_id_isolation",
      "now" => "2026-12-21T09:00:00Z",
      "pending_since" => "2026-12-21T08:00:00Z",
      "owner" => %{"handle" => "lin", "name" => "Lin"},
      "turns" => [
        %{
          "name" => "turn1_gmail_acct_a",
          "now" => "2026-12-21T09:00:00Z",
          "pending_since" => "2026-12-21T08:00:00Z",
          "inject" => [
            %{
              "sourceId" => "gmail_acct_a",
              "toolkit" => "gmail",
              "app" => "Gmail",
              "url" => "https://mail.google.com/mail/u/0/#inbox/thr-shared-77-a",
              "title" => "Invoice thread",
              "excerpt" => "Please confirm invoice",
              "relationship" => "to_you",
              "provider_ids" => %{"threadId" => "thr-shared-77", "messageId" => "msg-a-1"},
              "ts" => "2026-12-21T08:30:00Z"
            }
          ]
        },
        %{
          "name" => "turn2_gmail_acct_b",
          "now" => "2026-12-22T09:00:00Z",
          "pending_since" => "2026-12-22T08:00:00Z",
          "inject" => [
            %{
              "sourceId" => "gmail_acct_b",
              "toolkit" => "gmail",
              "app" => "Gmail",
              "url" => "https://mail.google.com/mail/u/1/#inbox/thr-shared-77-b",
              "title" => "Invoice thread",
              "excerpt" => "Different account same threadId",
              "relationship" => "to_you",
              "provider_ids" => %{"threadId" => "thr-shared-77", "messageId" => "msg-b-1"},
              "ts" => "2026-12-22T08:30:00Z"
            }
          ]
        }
      ]
    }

    gmail_pid = self()
    gmail_counter = :atomics.new(1, signed: false)

    gmail_judge = fn messages ->
      call = :atomics.add_get(gmail_counter, 1, 1)
      payload = user_input(messages)

      if call == 1 do
        {:ok,
         Jason.encode!(%{
           "id" => hd(payload["candidates"])["id"],
           "decision" => "interrupt",
           "role" => "act",
           "link" => "named",
           "code" => false,
           "cost" => "blocked",
           "due" => nil,
           "reversible" => true,
           "repeats" => false,
           "continues" => nil,
           "reason" => "Account A invoice",
           "message" => "Account A invoice advice"
         })}
      else
        send(gmail_pid, {:gmail_turn2_payload, payload})

        {:ok,
         Jason.encode!(%{
           "id" => hd(payload["candidates"])["id"],
           "decision" => "interrupt",
           "role" => "act",
           "link" => "named",
           "code" => false,
           "cost" => "blocked",
           "due" => nil,
           "reversible" => true,
           "repeats" => false,
           "continues" => nil,
           "reason" => "Account B invoice",
           "message" => "Account B invoice advice"
         })}
      end
    end

    gmail_res = ProactiveReplay.run(gmail_kase, gmail_judge)
    [t1_report, t2_report] = gmail_res

    assert t1_report["judgment"]["key"] ==
             SalixIM.MailInteraction.key("gmail_acct_a", "thr-shared-77")

    assert t2_report["judgment"]["key"] ==
             SalixIM.MailInteraction.key("gmail_acct_b", "thr-shared-77")

    assert_received {:gmail_turn2_payload, gmail_t2_payload}
    refute Map.has_key?(gmail_t2_payload, "matchedPriorAdvice")
  end
end
