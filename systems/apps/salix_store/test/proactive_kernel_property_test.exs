defmodule SalixStore.ProactiveKernelPropertyTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias SalixStore.ProactiveKernel

  property "bounded deferral: next_at always advances past now and wakes at reserve window entry when sooner than budget reopen" do
    check all(
            now_ms <- integer(1_000_000..9_000_000),
            opens_delta <- integer(-5_000..500_000),
            reserve_delta <- one_of([constant(nil), integer(-5_000..500_000)]),
            due_delta <- one_of([constant(nil), integer(-5_000..800_000)]),
            busy_delta <- one_of([constant(nil), integer(-5_000..400_000)]),
            role <- member_of(["act", "waiting"])
          ) do
      opens_at = now_ms + opens_delta
      reserve_window_at = reserve_delta && now_ms + reserve_delta
      due_ms = due_delta && now_ms + due_delta
      busy_until_ms = busy_delta && now_ms + busy_delta

      scheduled =
        ProactiveKernel.schedule_deferral(
          %{
            opens_at: opens_at,
            busy_until_ms: busy_until_ms,
            role: role,
            due_ms: due_ms,
            reserve_window_at: reserve_window_at,
            lead_ms: 60_000
          },
          now_ms
        )

      assert scheduled.next_at > now_ms

      effective_open =
        if is_integer(busy_until_ms) and busy_until_ms > opens_at,
          do: busy_until_ms,
          else: opens_at

      if role == "act" and is_integer(reserve_window_at) and reserve_window_at > now_ms and
           effective_open > reserve_window_at do
        assert scheduled.next_at == reserve_window_at
      end

      if is_integer(scheduled.due_at) do
        assert scheduled.due_at > now_ms
      end
    end
  end

  property "two-tier grouping keeps busy strong anchors together while preventing shared-email cross-PR contamination" do
    check all(
            reply_count <- integer(7..16),
            noise_count <- integer(7..14)
          ) do
      # > 6 messages in the same Slack thread (including its root permalink) stay one matter
      root = %{
        "id" => "root",
        "url" => "https://acme.slack.com/archives/C01ABC/p1795000000000100",
        "excerpt" => "Deploy broke",
        "facts" => %{"ts" => "1795000000.000100"}
      }

      replies =
        for n <- 1..reply_count do
          %{
            "id" => "r#{n}",
            "url" =>
              "https://acme.slack.com/archives/C01ABC/p17950000#{10 + n}000100?thread_ts=1795000000.000100&cid=C01ABC",
            "excerpt" => "Reply #{n}",
            "facts" => %{"ts" => "17950000#{10 + n}.000100"}
          }
        end

      assert [single_thread] = ProactiveKernel.group_candidates([root | replies])
      assert length(single_thread["members"]) == reply_count + 1

      # > 6 notifications sharing only a weak email address never collapse
      burst =
        for n <- 1..noise_count do
          %{
            "id" => "m#{n}",
            "url" => "https://mail.example/#{n}",
            "excerpt" => "From notifications@github.com",
            "facts" => %{"ts" => "#{n}.0"}
          }
        end

      assert length(ProactiveKernel.group_candidates(burst)) == noise_count

      # Two distinct PRs mentioning the same email never merge
      pr_a = %{
        "id" => "pa",
        "url" => "https://github.com/acme/cue/pull/101",
        "excerpt" => "cc reviewer@acme.com",
        "facts" => %{"ts" => "1.0"}
      }

      pr_b = %{
        "id" => "pb",
        "url" => "https://github.com/acme/cue/pull/102",
        "excerpt" => "cc reviewer@acme.com",
        "facts" => %{"ts" => "2.0"}
      }

      assert length(ProactiveKernel.group_candidates([pr_a, pr_b])) == 2
    end
  end

  property "daily brief mine reconciliation preserves open followups, blocks closed resurrection, and drops partial only_mine asks" do
    check all(
            keep_open? <- boolean(),
            emit_only_mine_ask? <- boolean(),
            resurrect_closed? <- boolean(),
            emit_merged_open? <- boolean()
          ) do
      followup = %{
        "kind" => "promise",
        "what" => "补 #5286 名片测试",
        "owner" => "me",
        "status" => "open",
        "evidence" => ""
      }

      closed = [%{"what" => "默认橙色 #4612", "status" => "done", "on" => "2026-11-11"}]
      issues = [%{"ref" => "#7196", "state" => "merged"}]

      items = [
        %{
          "ref" => "m1",
          "in" => "#pm-tool",
          "by" => "你",
          "text" => "要个 agent POV",
          "only_mine" => true
        },
        %{
          "ref" => "m2",
          "in" => "#still-fail",
          "by" => "Alice",
          "text" => "Windows 挂了",
          "earlier" => true
        }
      ]

      listed =
        []
        |> then(&if(keep_open?, do: [Map.put(followup, "what", "跟进 #5286") | &1], else: &1))
        |> then(
          &if(emit_only_mine_ask?,
            do: [
              %{
                "kind" => "asked",
                "what" => "agent 工作 POV 还没发",
                "owner" => "me",
                "status" => "open",
                "evidence" => "m1"
              }
              | &1
            ],
            else: &1
          )
        )
        |> then(
          &if(resurrect_closed?,
            do: [
              %{
                "kind" => "decide",
                "what" => "定 #4612 橙色",
                "owner" => "me",
                "status" => "open",
                "evidence" => "m2"
              }
              | &1
            ],
            else: &1
          )
        )
        |> then(
          &if(emit_merged_open?,
            do: [
              %{
                "kind" => "decide",
                "what" => "回「合」合入 #7196",
                "owner" => "me",
                "status" => "open",
                "evidence" => ""
              }
              | &1
            ],
            else: &1
          )
        )

      reconciled =
        ProactiveKernel.reconcile_brief_mine(listed, %{
          "followups" => [followup],
          "closed" => closed,
          "issues" => issues,
          "items" => items
        })

      # 1. Open followup #5286 is never silently dropped
      assert Enum.any?(reconciled, &ProactiveKernel.same_matter?(&1, followup))

      # 2. Invented ask citing only an `only_mine` partial item is dropped
      refute Enum.any?(reconciled, &(&1["what"] == "agent 工作 POV 还没发"))

      # 3. Closed tombstone #4612 cannot resurrect without fresh non-earlier, non-only_mine ref
      refute Enum.any?(reconciled, fn e ->
               ProactiveKernel.same_matter?(e, hd(closed)) and
                 not String.starts_with?(e["status"] || "", "done")
             end)

      # 4. Merged PR #7196 cannot stay open without a fresh to_me ask
      if emit_merged_open? do
        merged_entry = Enum.find(reconciled, &String.contains?(&1["what"], "#7196"))
        assert merged_entry["status"] == "done (merged)"
      end
    end
  end

  test "active_meeting_end_ms bounds active meetings, ignores all-day/declined/cancelled/>=8h events, and composes with schedule_deferral" do
    now_ms = 1_795_000_000_000
    min_ms = 60_000
    hour_ms = 60 * min_ms

    # 30m active meeting ending in 20m -> busy until end + 2m
    active_30m = %{
      "start" => now_ms - 10 * min_ms,
      "end" => now_ms + 20 * min_ms,
      "status" => "confirmed"
    }

    assert {:busy, busy_until} = ProactiveKernel.active_meeting_end_ms([active_30m], now_ms)
    assert busy_until == now_ms + 22 * min_ms

    # Google Calendar & Microsoft Graph nested start/end shapes work identically
    gcal_iso = %{
      "start" => %{
        "dateTime" =>
          DateTime.from_unix!(now_ms - 5 * min_ms, :millisecond) |> DateTime.to_iso8601()
      },
      "end" => %{
        "dateTime" =>
          DateTime.from_unix!(now_ms + 25 * min_ms, :millisecond) |> DateTime.to_iso8601()
      }
    }

    graph_iso = %{
      "start" => %{
        "dateTime" =>
          now_ms
          |> Kernel.-(5 * min_ms)
          |> DateTime.from_unix!(:millisecond)
          |> DateTime.to_naive()
          |> NaiveDateTime.to_iso8601(),
        "timeZone" => "UTC"
      },
      "end" => %{
        "dateTime" =>
          now_ms
          |> Kernel.+(15 * min_ms)
          |> DateTime.from_unix!(:millisecond)
          |> DateTime.to_naive()
          |> NaiveDateTime.to_iso8601(),
        "timeZone" => "UTC"
      }
    }

    assert {:busy, max_busy} =
             ProactiveKernel.active_meeting_end_ms([gcal_iso, graph_iso], now_ms)

    assert max_busy == now_ms + 27 * min_ms

    # Ignored non-blocking calendar banners and statuses
    ignored = [
      %{"start" => now_ms - 10 * min_ms, "end" => now_ms + 20 * min_ms, "status" => "cancelled"},
      %{
        "start" => now_ms - 10 * min_ms,
        "end" => now_ms + 20 * min_ms,
        "responseStatus" => "declined"
      },
      %{"start" => now_ms - 10 * min_ms, "end" => now_ms + 20 * min_ms, "allDay" => true},
      %{"start" => "2026-11-18", "end" => "2026-11-19"},
      %{"start" => %{"date" => "2026-11-18"}, "end" => %{"date" => "2026-11-19"}},
      # 8-hour OOO / focus banner (>= 8h)
      %{"start" => now_ms - hour_ms, "end" => now_ms + 7 * hour_ms},
      # Past meeting (end == now_ms) and future meeting (start > now_ms)
      %{"start" => now_ms - 30 * min_ms, "end" => now_ms},
      %{"start" => now_ms + 5 * min_ms, "end" => now_ms + 35 * min_ms}
    ]

    assert ProactiveKernel.active_meeting_end_ms(ignored, now_ms) == :free

    # Marathon 4h meeting is capped at now_ms + max_defer_ms (default 2h)
    marathon = %{start: now_ms - 15 * min_ms, end: now_ms + 225 * min_ms}
    assert {:busy, capped} = ProactiveKernel.active_meeting_end_ms([marathon], now_ms)
    assert capped == now_ms + 2 * hour_ms

    # Feeds cleanly into schedule_deferral while waking early if reserve_window_at < busy_until
    deferred_after_meeting =
      ProactiveKernel.schedule_deferral(
        %{opens_at: now_ms, busy_until_ms: busy_until, role: "act"},
        now_ms
      )

    assert deferred_after_meeting.next_at == busy_until

    reserve_wake = now_ms + 8 * min_ms

    deferred_with_deadline =
      ProactiveKernel.schedule_deferral(
        %{
          opens_at: now_ms,
          busy_until_ms: busy_until,
          role: "act",
          reserve_window_at: reserve_wake,
          due_ms: now_ms + 68 * min_ms
        },
        now_ms
      )

    assert deferred_with_deadline.next_at == reserve_wake
  end

  property "active_meeting_end_ms never defers past now_ms + max_defer_ms for arbitrary event schedules" do
    check all(
            now_ms <- integer(1_000_000_000..9_000_000_000),
            offsets <-
              list_of(
                tuple({
                  integer((-10 * 3_600_000)..(4 * 3_600_000)),
                  integer(60_000..(12 * 3_600_000)),
                  member_of(["confirmed", "cancelled"]),
                  member_of(["accepted", "declined"]),
                  boolean()
                }),
                max_length: 15
              ),
            buffer_ms <- integer(0..600_000),
            max_defer_ms <- integer(60_000..7_200_000)
          ) do
      events =
        for {start_delta, duration, status, resp, all_day} <- offsets do
          start_ms = now_ms + start_delta

          %{
            "start" => start_ms,
            "end" => start_ms + duration,
            "status" => status,
            "responseStatus" => resp,
            "allDay" => all_day
          }
        end

      case ProactiveKernel.active_meeting_end_ms(events, now_ms,
             buffer_ms: buffer_ms,
             max_defer_ms: max_defer_ms
           ) do
        :free ->
          :ok

        {:busy, until_ms} ->
          assert until_ms > now_ms
          assert until_ms <= now_ms + max_defer_ms
      end
    end
  end

  property "coalesce_bursts collapses >= threshold workflow/template bursts while preserving items_of conservation and keeping PRs/threads distinct" do
    check all(
            run_count <- integer(3..8),
            alert_count <- integer(3..7),
            pr_count <- integer(3..6),
            slack_count <- integer(3..6)
          ) do
      runs =
        for n <- 1..run_count do
          %{
            "id" => "run-#{n}",
            "toolkit" => "github",
            "title" => "[acme/cue] Run failed: Systems CI - main (#{1_000_000 + n}abcdef)",
            "url" => "https://github.com/acme/cue/actions/runs/#{90_000 + n}",
            "excerpt" => "Workflow run ##{n} failed",
            "facts" => %{"ts" => "#{100 + n}.0"}
          }
        end

      alerts =
        for n <- 1..alert_count do
          %{
            "id" => "alert-#{n}",
            "toolkit" => "outlook",
            "title" => "APPLE-MACOS-#{n} - App Hanging for 2000 ms",
            "url" => "https://outlook.office.com/mail/id/alert-#{n}",
            "excerpt" => "Alert digest on 2026-11-19T0#{rem(n, 9)}:10:00Z",
            "facts" => %{"ts" => "#{200 + n}.0", "sender" => "Sentry Alerts"}
          }
        end

      prs =
        for n <- 1..pr_count do
          %{
            "id" => "pr-#{n}",
            "toolkit" => "github",
            "title" => "Bump dependency group ##{n}",
            "url" => "https://github.com/acme/cue/pull/#{500 + n}",
            "excerpt" => "Please review",
            "facts" => %{"ts" => "#{300 + n}.0"}
          }
        end

      threads =
        for n <- 1..slack_count do
          %{
            "id" => "slack-#{n}",
            "toolkit" => "slack",
            "title" => "Customer escalation ##{n}",
            "url" => "https://acme.slack.com/archives/C01ABC/p17950000#{10 + n}000100",
            "excerpt" => "Can someone take a look?",
            "facts" => %{"ts" => "17950000#{10 + n}.000100"}
          }
        end

      all_items = runs ++ alerts ++ prs ++ threads
      grouped = ProactiveKernel.group_candidates(all_items)
      # Before burst coalescing, every item has a distinct run/mail/PR/thread anchor
      assert length(grouped) == length(all_items)

      coalesced = ProactiveKernel.coalesce_bursts(grouped)

      # Runs collapse to 1 matter, alerts collapse to 1 matter, PRs and Slack threads stay distinct!
      assert length(coalesced) == 2 + pr_count + slack_count

      # Conservation invariant: every input item remains accounted for in items_of/1
      assert MapSet.new(ProactiveKernel.items_of(coalesced), & &1["id"]) ==
               MapSet.new(all_items, & &1["id"])

      run_matter = Enum.find(coalesced, &(&1["id"] == "run-#{run_count}"))
      assert run_matter["burst_count"] == run_count
      assert length(run_matter["members"]) == run_count

      alert_matter = Enum.find(coalesced, &(&1["id"] == "alert-#{alert_count}"))
      assert alert_matter["burst_count"] == alert_count
      assert length(alert_matter["members"]) == alert_count

      # Below threshold (2 runs), matters stay separate
      two_runs = ProactiveKernel.group_candidates(Enum.take(runs, 2))
      assert length(ProactiveKernel.coalesce_bursts(two_runs)) == 2
    end
  end

  property "group_candidates never transitively merges disjoint strong anchors through shared weak email bridges in any order" do
    check all(
            pr_count <- integer(2..4),
            bridge_count <- integer(1..3),
            seed <- integer(0..10_000)
          ) do
      prs =
        for n <- 1..pr_count do
          %{
            "id" => "pr-#{n}",
            "url" => "https://github.com/acme/cue/pull/#{100 + n}",
            "excerpt" => "cc reviewer@acme.com",
            "facts" => %{"ts" => "#{n}.0"}
          }
        end

      bridges =
        for n <- 1..bridge_count do
          %{
            "id" => "bridge-#{n}",
            "url" => "https://mail.example/thread/#{n}",
            "excerpt" => "From reviewer@acme.com following up",
            "facts" => %{"ts" => "#{100 + n}.0"}
          }
        end

      items = prs ++ bridges
      # Deterministic permutation from seed
      permuted =
        items
        |> Enum.with_index()
        |> Enum.sort_by(fn {_item, idx} -> rem(idx * 37 + seed, 97) end)
        |> Enum.map(&elem(&1, 0))

      grouped = ProactiveKernel.group_candidates(permuted)

      # Conservation: every input item appears exactly once
      assert MapSet.new(ProactiveKernel.items_of(grouped), & &1["id"]) ==
               MapSet.new(items, & &1["id"])

      # Hard invariant: no single grouped matter may ever contain two distinct PR strong anchors
      for matter <- grouped do
        pr_anchors =
          matter["members"]
          |> Enum.reduce(MapSet.new(), fn m, acc ->
            MapSet.union(acc, ProactiveKernel.strong_keys(ProactiveKernel.keys(m)))
          end)

        assert MapSet.size(pr_anchors) <= 1
      end

      # Single strong anchor + anchorless item sharing a non-ambiguous email still merge
      sole = [hd(prs), hd(bridges)]
      assert [merged] = ProactiveKernel.group_candidates(sole)
      assert MapSet.new(merged["members"], & &1["id"]) == MapSet.new(["pr-1", "bridge-1"])
    end
  end

  property "reconcile_brief_mine preserves all open followups even when listed items saturate max_items" do
    check all(
            max_items <- integer(2..6),
            open_count <- integer(1..max_items),
            new_count <- integer(max_items..(max_items + 6)),
            kept_fraction <- integer(0..open_count)
          ) do
      followups =
        for i <- 1..open_count do
          %{
            "kind" => "promise",
            "what" => "Follow up on ##{8000 + i}",
            "owner" => "me",
            "status" => "open",
            "evidence" => ""
          }
        end

      fresh =
        for i <- 1..new_count do
          %{
            "kind" => "asked",
            "what" => "Fresh item ##{9000 + i}",
            "owner" => "me",
            "status" => "open",
            "evidence" => ""
          }
        end

      kept_followups = Enum.take(followups, kept_fraction)
      # Place kept followups at the tail after `new_count >= max_items` fresh items
      listed = fresh ++ kept_followups

      reconciled =
        ProactiveKernel.reconcile_brief_mine(listed, %{
          "followups" => followups,
          "closed" => [],
          "issues" => [],
          "items" => [],
          "max" => max_items
        })

      assert length(reconciled) <= max_items

      for f <- followups do
        assert Enum.any?(reconciled, &ProactiveKernel.same_matter?(&1, f))
      end
    end
  end

  property "coalesce_bursts never absorbs a grouped matter when any member carries a direct human mention or DM" do
    check all(
            burst_size <- integer(3..6),
            direct_rel <- member_of(["mentioned_you", "direct_message_to_you"])
          ) do
      alerts =
        for n <- 1..burst_size do
          base = %{
            "id" => "alert-#{n}",
            "toolkit" => "outlook",
            "title" => "APPLE-MACOS-#{n} - App Hanging for 2000 ms",
            "url" => "https://outlook.office.com/mail/id/alert-#{n}",
            "relationship" => "posted_where_your_work_is",
            "facts" => %{"ts" => "#{200 + n}.0", "sender" => "Sentry Alerts"}
          }

          if n == 1 do
            # Grouped matter where lead is passive, but an earlier member is a direct human mention/DM
            direct_member =
              Map.merge(base, %{
                "id" => "alert-1-direct",
                "relationship" => direct_rel,
                "facts" => %{"ts" => "199.0", "sender" => "Sentry Alerts"}
              })

            Map.put(base, "members", [direct_member, base])
          else
            Map.put(base, "members", [base])
          end
        end

      coalesced = ProactiveKernel.coalesce_bursts(alerts)

      # alert-1 must stay uncoalesced as its own matter
      alert1 = Enum.find(coalesced, &(&1["id"] == "alert-1"))
      assert is_map(alert1)
      refute Map.has_key?(alert1, "burst_count")
      assert length(alert1["members"]) == 2
    end
  end
end
