defmodule CommaWeb.ProactiveNotebookTest do
  use SystemsClock.Case, async: true
  alias Comma.Data.{MemberSourceItem, MemberSourceState}
  alias CommaWeb.ProactiveNotebook

  @now 1_790_750_000_000
  @hour 60 * 60 * 1000

  defp facts(overrides) do
    Map.merge(
      %{
        now: @now,
        locale: nil,
        timezone: "Asia/Shanghai",
        automatic: true,
        notifications: {:open, 5},
        urgent: {:open, 5},
        matters: [],
        monitors: [],
        sources: [],
        judged: [],
        briefing: nil
      },
      overrides
    )
  end

  defp matter(subject, attrs),
    do:
      Map.merge(
        %{
          "subject" => subject,
          "source_url" => "https://example.com/" <> subject,
          "state" => "active",
          "changed_at" => @now - @hour
        },
        attrs
      )

  defp section(notebook, heading) do
    notebook
    |> String.split("\n## ")
    |> Enum.find_value("", fn part ->
      if String.starts_with?(part, heading), do: part
    end)
  end

  test "a reminder held by quiet hours shows the owner's reason, never the stored code" do
    held = %{"state" => "snoozed", "run_at" => @now + 2 * @hour}

    later =
      %{
        matters: [
          matter(
            "kept",
            Map.merge(held, %{
              "followup_reason" => "before the review",
              "snooze_cause" => "quiet_hours"
            })
          ),
          matter("legacy", Map.put(held, "followup_reason", "quiet_hours"))
        ]
      }
      |> facts()
      |> ProactiveNotebook.render()

    assert later =~ "before the review"
    assert later =~ "legacy"
    refute later =~ "quiet_hours"
  end

  test "each matter lands where the owner looks for it, with Comma's reason" do
    notebook =
      ProactiveNotebook.render(
        facts(%{
          matters: [
            # A reminder the owner asked for came due.
            matter("due", %{"last_command" => %{"action" => "present"}}),
            # An automatic handoff the Router has not decided on yet.
            matter("undecided", %{
              "automatic" => true,
              "urgency" => "high",
              "last_command" => %{"action" => "present"}
            }),
            matter("later", %{
              "state" => "snoozed",
              "run_at" => @now + 2 * @hour,
              "followup_reason" => "before the\nreview"
            }),
            matter("task", %{"task_id" => "conv_1"}),
            matter("quiet", %{
              "state" => "quiet",
              "decision" => %{"decision" => "quiet", "reason" => "Milo owns it"}
            }),
            matter("done", %{"state" => "handled"}),
            matter("old", %{"state" => "handled", "changed_at" => @now - 8 * 24 * @hour})
          ],
          judged: [
            %MemberSourceItem{
              title: "newsletter",
              url: "https://example.com/n",
              attention: %{"outcome" => "quiet", "urgency" => "low", "at" => @now}
            },
            %MemberSourceItem{
              title: "routed",
              url: "https://example.com/r",
              attention: %{"outcome" => "routed", "urgency" => "high", "at" => @now}
            },
            %MemberSourceItem{
              title: "slides",
              url: "https://example.com/s",
              attention: %{
                "outcome" => "deferred",
                "role" => "act",
                "urgency" => "high",
                "reason" => "notification_budget",
                "next_at" => @now + @hour,
                "at" => @now
              }
            },
            %MemberSourceItem{
              title: "notes",
              url: "https://example.com/notes",
              attention: %{
                "outcome" => "quiet",
                "role" => "act",
                "urgency" => "normal",
                "at" => @now
              }
            },
            %MemberSourceItem{
              title: "own pr",
              url: "https://example.com/pr",
              attention: %{
                "outcome" => "waiting",
                "role" => "waiting",
                "urgency" => "normal",
                "at" => @now
              }
            },
            %MemberSourceItem{
              title: "unanswerable",
              url: "https://example.com/u",
              attention: %{
                "outcome" => "retry",
                "failures" => 3,
                "isolated" => true,
                "at" => @now
              }
            },
            %MemberSourceItem{
              title: "given up",
              url: "https://example.com/g",
              attention: %{"outcome" => "invalid", "at" => @now}
            },
            %MemberSourceItem{
              title: "teammate pr",
              url: "https://example.com/tpr",
              attention: %{
                "outcome" => "quiet",
                "role" => "reference",
                "urgency" => "low",
                "at" => @now
              }
            }
          ],
          sources: [
            %MemberSourceState{
              app: "Gmail",
              toolkit: "gmail",
              failure: nil,
              collected_at: ~U[2026-09-30 06:47:00Z],
              attempted_at: ~U[2026-09-30 06:47:00Z]
            },
            %MemberSourceState{
              app: "Slack",
              toolkit: "slack",
              failure: %{"reason" => "unauthorized"},
              collected_at: ~U[2026-09-30 05:00:00Z],
              attempted_at: ~U[2026-09-30 06:47:00Z]
            }
          ],
          monitors: [%{"name" => "PR #12 merges", "status" => "active"}]
        })
      )

    assert section(notebook, "Needs you") =~ "[due](https://example.com/due)"
    refute section(notebook, "Needs you") =~ "undecided"

    assert section(notebook, "Coming up") =~
             "[later](https://example.com/later) — checking again 09-30 16:33; before the review"

    # What is the owner's move but did not interrupt them comes up next.
    coming = section(notebook, "Coming up")

    assert coming =~
             "[slides](https://example.com/s) — important; waiting for recheck, checking again "

    # Legacy budget-deferral reasons render neutrally in both English and Chinese while keeping recheck time.
    for reason <- ~w(notification_budget handoff_budget budgets prep_budget screen_cap) do
      legacy_item = %MemberSourceItem{
        title: "legacy-#{reason}",
        url: "https://example.com/#{reason}",
        attention: %{
          "outcome" => "deferred",
          "role" => "act",
          "urgency" => "high",
          "reason" => reason,
          "next_at" => @now + @hour,
          "at" => @now
        }
      }

      en_nb = ProactiveNotebook.render(facts(%{locale: "en", judged: [legacy_item]}))
      assert section(en_nb, "Coming up") =~ "waiting for recheck, checking again 09-30 15:33"
      refute en_nb =~ "no automatic"
      refute en_nb =~ "limit reached"

      zh_nb = ProactiveNotebook.render(facts(%{locale: "zh-CN", judged: [legacy_item]}))
      assert section(zh_nb, "接下来") =~ "等待复查，09-30 15:33 再看"
      refute zh_nb =~ "额度"
    end

    assert coming =~ "[notes](https://example.com/notes)\n"

    waiting = section(notebook, "Waiting and in progress")
    assert waiting =~ "[own pr](https://example.com/pr) — waiting on someone else"
    assert waiting =~ "[task](https://example.com/task) — in a Task"
    assert waiting =~ "[undecided](https://example.com/undecided) — important"

    quiet = section(notebook, "Did not interrupt you")
    assert quiet =~ "[quiet](https://example.com/quiet) — stayed quiet: Milo owns it"
    assert quiet =~ "[newsletter](https://example.com/n) — rated low, stayed quiet"
    refute quiet =~ "routed"
    refute quiet =~ "notes"
    assert quiet =~ "[teammate pr](https://example.com/tpr) — information or someone else's work"

    assert quiet =~
             "[unanswerable](https://example.com/u) — the model could not judge this one yet"

    # The last attempt is used up: the notebook does not promise another one.
    assert quiet =~ "[given up](https://example.com/g) — could not be judged this time; skipped"

    assert section(notebook, "Recently done") =~ "[done]"
    refute notebook =~ "[old]"

    watching = section(notebook, "Watching")
    assert watching =~ "Watch: PR #12 merges — active"
    # Read times show the owner's hour, so each collection does not rewrite the file.
    assert watching =~ "Source: Gmail — last read around 09-30 14:00"
    assert watching =~ "Source: Slack — the last read failed"
  end

  test "open threads show five by priority and count the rest" do
    at = fn days -> DateTime.from_unix!(@now - days * 24 * @hour, :millisecond) end

    thread = fn summary, attrs ->
      struct(
        Comma.Data.OpenThread,
        Map.merge(
          %{
            summary: summary,
            url: "https://team.slack.com/archives/C1/p" <> summary,
            kind: "asked",
            status: "open",
            evidence_at: at.(1)
          },
          attrs
        )
      )
    end

    asked = for n <- 1..4, do: thread.("asked#{n}", %{evidence_at: at.(n)})

    notebook =
      ProactiveNotebook.render(
        facts(%{
          open_threads:
            asked ++
              [
                thread.("promise", %{kind: "promised", counterpart: "Lena", evidence_at: at.(6)}),
                thread.("stale_promise", %{
                  kind: "promised",
                  counterpart: "Zoe",
                  evidence_at: at.(9)
                }),
                thread.("past_due_stale", %{
                  due_on: ~D[2026-09-10],
                  evidence_at: at.(25)
                }),
                thread.("dated", %{due_on: ~D[2026-10-02], evidence_at: at.(20)}),
                thread.("dismissed", %{status: "dismissed"})
              ]
        })
      )

    open = section(notebook, "What you may have left open")
    # A due date first, then a fresh promise, then the newest questions; stale
    # undated or past-due threads (>7d) leave the notebook.
    assert open =~
             ~r/dated.*by 10-02; from 09-10\n.*promise.*you promised; with Lena; from 09-24\n.*asked1.*from 09-29\n.*asked2.*from 09-28\n.*asked3.*from 09-27/s

    refute open =~ "asked4"
    refute notebook =~ "stale_promise"
    refute notebook =~ "past_due_stale"
    assert open =~ "1 more not listed"
    refute notebook =~ "dismissed"
  end

  test "strip_open_threads/1 removes open threads in English and Chinese while keeping other sections" do
    at = fn days -> DateTime.from_unix!(@now - days * 24 * @hour, :millisecond) end

    thread = %Comma.Data.OpenThread{
      summary: "Upload chromium base to R2",
      url: "https://team.slack.com/archives/C1/p1",
      kind: "promised",
      status: "open",
      evidence_at: at.(1)
    }

    for locale <- ["en", "zh-CN"] do
      rendered =
        ProactiveNotebook.render(
          facts(%{
            locale: locale,
            open_threads: [thread],
            portrait: [%{"text" => "About you · duty: maintains browser builds · 2026-09-29"}]
          })
        )

      assert rendered =~ "Upload chromium base to R2"
      stripped = ProactiveNotebook.strip_open_threads(rendered)
      refute stripped =~ "Upload chromium base to R2"
      assert stripped =~ "maintains browser builds"
    end
  end

  test "proactive.state lists every open thread the notebook counts, then the latest resolved" do
    threads =
      for n <- 1..20,
          do: %Comma.Data.OpenThread{
            id: "o#{n}",
            kind: "asked",
            status: "open",
            summary: "o#{n}",
            url: "u"
          }

    resolved =
      for n <- 1..15,
          do: %Comma.Data.OpenThread{
            id: "r#{n}",
            kind: "asked",
            status: "resolved",
            summary: "r#{n}",
            url: "u"
          }

    dismissed = [
      %Comma.Data.OpenThread{id: "d", kind: "asked", status: "dismissed", summary: "d", url: "u"}
    ]

    rows = ProactiveNotebook.open_thread_rows(resolved ++ threads ++ dismissed)

    assert Enum.count(rows, &(&1["status"] == "open")) == 20
    assert Enum.count(rows, &(&1["status"] == "resolved")) == 12
    refute Enum.any?(rows, &(&1["id"] == "d"))
  end

  test "ProactiveNotebook.locate/2 returns the virtual notebook path only while the owner is the sole member" do
    solo = %{"members" => [%{"user_id" => "u1"}]}
    shared = %{"members" => [%{"user_id" => "u1"}, %{"user_id" => "u2"}]}

    assert ProactiveNotebook.private?(solo, "u1")
    assert ProactiveNotebook.locate(solo, "u1") == "/Comma/Notebook.md"

    refute ProactiveNotebook.private?(solo, "u2")
    assert ProactiveNotebook.locate(solo, "u2") == nil

    refute ProactiveNotebook.private?(shared, "u1")
    assert ProactiveNotebook.locate(shared, "u1") == nil
  end

  test "MemberSourceIngest.next_interval_s/4 backs off zero-source, billing-cooled, reconnect-broken, and webhook-backed profiles" do
    now = ~U[2026-12-05 12:00:00Z]

    profile = fn ids ->
      %Comma.Data.RecommendationProfile{
        sources: Enum.map(ids, &%{"connectionId" => &1, "enabled" => true})
      }
    end

    # Zero enabled sources -> 24h
    assert CommaWeb.MemberSourceIngest.next_interval_s(profile.([]), [], false, now) == 24 * 3_600

    # Billing cooldown active -> 2h boolean or explicit integer delay (even with enabled polling sources)
    assert CommaWeb.MemberSourceIngest.next_interval_s(profile.(["s1"]), [], true, now) ==
             2 * 3_600

    assert CommaWeb.MemberSourceIngest.next_interval_s(profile.(["s1"]), [], 6 * 3_600, now) ==
             6 * 3_600

    assert CommaWeb.MemberSourceIngest.next_interval_s(profile.(["s1"]), [], 20 * 3_600, now) ==
             20 * 3_600

    # All enabled sources failing with permanent reconnect/identity -> 1h / 6h / 24h backoff
    reconnect_30m = %MemberSourceState{
      source_id: "s1",
      failure: %{"class" => "reconnect", "message" => "401"},
      collected_at: DateTime.add(now, -30 * 60, :second)
    }

    assert CommaWeb.MemberSourceIngest.next_interval_s(
             profile.(["s1"]),
             [reconnect_30m],
             false,
             now
           ) == 3_600

    reconnect_4h = %{reconnect_30m | collected_at: DateTime.add(now, -4 * 3_600, :second)}

    assert CommaWeb.MemberSourceIngest.next_interval_s(
             profile.(["s1"]),
             [reconnect_4h],
             false,
             now
           ) == 6 * 3_600

    reconnect_18h = %{reconnect_30m | collected_at: DateTime.add(now, -18 * 3_600, :second)}

    assert CommaWeb.MemberSourceIngest.next_interval_s(
             profile.(["s1"]),
             [reconnect_18h],
             false,
             now
           ) == 24 * 3_600

    # Billing cooldown combined with longer permanent reconnect backoff keeps the longer interval.
    assert CommaWeb.MemberSourceIngest.next_interval_s(
             profile.(["s1"]),
             [reconnect_18h],
             true,
             now
           ) == 24 * 3_600

    assert CommaWeb.MemberSourceIngest.next_interval_s(
             profile.(["s1"]),
             [reconnect_30m],
             6 * 3_600,
             now
           ) == 6 * 3_600

    # All enabled sources healthy with active webhook triggers -> 60m fallback
    webhook_ok = %MemberSourceState{
      source_id: "s1",
      failure: nil,
      trigger_id: "trig_1",
      collected_at: now
    }

    assert CommaWeb.MemberSourceIngest.next_interval_s(
             profile.(["s1"]),
             [webhook_ok],
             false,
             now
           ) == 3_600

    # Partial-coverage triggers (Outlook trigger only watches inbox, not subfolders) stay on 15m;
    # Gmail stays on 60m fallback.
    outlook_ok = %{webhook_ok | toolkit: "outlook"}
    gmail_ok = %{webhook_ok | source_id: "s3", toolkit: "gmail"}

    assert CommaWeb.MemberSourceIngest.next_interval_s(
             profile.(["s1"]),
             [outlook_ok],
             false,
             now
           ) == 15 * 60

    assert CommaWeb.MemberSourceIngest.next_interval_s(
             profile.(["s3"]),
             [gmail_ok],
             false,
             now
           ) == 3_600

    # Mixed webhook + polling (no trigger) -> stays 15m
    polling_ok = %MemberSourceState{
      source_id: "s2",
      failure: nil,
      trigger_id: nil,
      collected_at: now
    }

    assert CommaWeb.MemberSourceIngest.next_interval_s(
             profile.(["s1", "s2"]),
             [webhook_ok, polling_ok],
             false,
             now
           ) == 15 * 60

    # Transient failure keeps normal 15m cadence for fast recovery
    transient_fail = %MemberSourceState{
      source_id: "s1",
      failure: %{"class" => "transient", "message" => "502"},
      collected_at: DateTime.add(now, -18 * 3_600, :second)
    }

    assert CommaWeb.MemberSourceIngest.next_interval_s(
             profile.(["s1"]),
             [transient_fail],
             false,
             now
           ) == 15 * 60
  end

  test "MemberSourceIngest.stale_source_ids/5 re-collects only missing, failed, expired, or rebound sources" do
    now = ~U[2026-12-05 12:00:00Z]

    profile = %Comma.Data.RecommendationProfile{
      sources: [
        %{"connectionId" => "fresh", "enabled" => true},
        %{"connectionId" => "failed", "enabled" => true},
        %{"connectionId" => "expired", "enabled" => true},
        %{"connectionId" => "missing", "enabled" => true}
      ]
    }

    sources = [
      %{
        collected: true,
        state: %MemberSourceState{
          source_id: "fresh",
          attempted_at: DateTime.add(now, -60, :second),
          subject: nil
        }
      },
      %{
        collected: false,
        state: %MemberSourceState{
          source_id: "failed",
          attempted_at: DateTime.add(now, -30, :second),
          failure: %{"class" => "transient"}
        }
      },
      %{
        collected: true,
        state: %MemberSourceState{
          source_id: "expired",
          attempted_at: DateTime.add(now, -20 * 60, :second),
          subject: nil
        }
      }
    ]

    assert CommaWeb.MemberSourceIngest.stale_source_ids(
             profile,
             ["fresh", "failed", "expired", "missing"],
             sources,
             15 * 60,
             now
           ) == ["failed", "expired", "missing"]
  end

  test "MemberSourceIngest.next_interval_s/4 handles first-ever reconnect without KeyError and ignores partial warnings" do
    now = ~U[2026-12-10 12:00:00Z]

    profile = %Comma.Data.RecommendationProfile{
      sources: [%{"connectionId" => "s1", "enabled" => true}]
    }

    # First-ever permanent reconnect failure has nil collected_at and nil baseline_at.
    first_reconnect_recent = %MemberSourceState{
      source_id: "s1",
      failure: %{"class" => "reconnect", "message" => "401"},
      collected_at: nil,
      baseline_at: nil,
      attempted_at: DateTime.add(now, -30 * 60, :second)
    }

    assert CommaWeb.MemberSourceIngest.next_interval_s(
             profile,
             [first_reconnect_recent],
             false,
             now
           ) == 3_600

    first_reconnect_old = %{
      first_reconnect_recent
      | attempted_at: DateTime.add(now, -14 * 3_600, :second)
    }

    assert CommaWeb.MemberSourceIngest.next_interval_s(
             profile,
             [first_reconnect_old],
             false,
             now
           ) == 24 * 3_600

    # Partial warning keeps collected_at == attempted_at: must stay on active 15m cadence.
    partial_warn = %MemberSourceState{
      source_id: "s1",
      failure: %{"class" => "reconnect", "message" => "missing_scope_optional"},
      collected_at: DateTime.add(now, -5 * 60, :second),
      attempted_at: DateTime.add(now, -5 * 60, :second)
    }

    assert CommaWeb.MemberSourceIngest.next_interval_s(
             profile,
             [partial_warn],
             false,
             now
           ) == 15 * 60
  end

  test "ProactiveNotebook.source_health/1 and render/1 surface reconnect and partial read status" do
    now = ~U[2026-12-10 12:00:00Z]

    states = [
      %MemberSourceState{
        source_id: "s-ok",
        toolkit: "gmail",
        app: "Gmail",
        collected_at: DateTime.add(now, -120, :second),
        attempted_at: DateTime.add(now, -120, :second),
        failure: nil
      },
      %MemberSourceState{
        source_id: "s-reconnect",
        toolkit: "slack",
        app: "Slack",
        collected_at: DateTime.add(now, -7_200, :second),
        attempted_at: DateTime.add(now, -60, :second),
        failure: %{"class" => "reconnect", "message" => "token_revoked"}
      },
      %MemberSourceState{
        source_id: "s-partial",
        toolkit: "feishu",
        app: "Feishu",
        collected_at: DateTime.add(now, -60, :second),
        attempted_at: DateTime.add(now, -60, :second),
        failure: %{"class" => "reconnect", "message" => "99991679"}
      }
    ]

    health = ProactiveNotebook.source_health(states) |> Map.new(&{&1["source_id"], &1["status"]})
    assert health == %{"s-ok" => "ok", "s-reconnect" => "reconnect", "s-partial" => "partial"}

    facts = %{
      now: DateTime.to_unix(now, :millisecond),
      locale: "zh-CN",
      timezone: "UTC",
      automatic: true,
      notifications: {:open, 3},
      urgent: {:open, 2},
      matters: [],
      monitors: [],
      sources: states,
      judged: [],
      briefing: nil,
      portrait: [],
      open_threads: []
    }

    zh = ProactiveNotebook.render(facts)
    assert zh =~ "Slack — 需要重新授权连接"
    assert zh =~ "Feishu — 上次读取约 12-10 11:00（部分读取受限）"

    en = ProactiveNotebook.render(%{facts | locale: "en"})
    assert en =~ "Slack — needs reconnection"
    assert en =~ "Feishu — last read around 12-10 11:00 (partial read error)"
  end

  test "ProactiveNotebook renders assigned/overdue open threads and due-dated next_actions from obligations" do
    now = ~U[2026-12-26 02:00:00Z]

    overdue_assigned = %Comma.Data.OpenThread{
      id: "ot-overdue",
      kind: "assigned",
      status: "open",
      summary: "Complete Vanta SOC 2 compliance tasks",
      counterpart: "Vanta",
      url: "https://mail.google.com/mail/u/0/#inbox/vanta",
      due_on: ~D[2026-12-24],
      evidence_at: ~U[2026-12-10 02:00:00Z]
    }

    obligation_item = %Comma.Data.MemberSourceItem{
      id: "item-due",
      title: "Submit Q4 security review",
      url: "https://mail.google.com/mail/u/0/#inbox/q4-sec",
      facts: %{},
      attention: %{
        "role" => "act",
        "outcome" => "quiet",
        "urgency" => "normal",
        "due_at" => DateTime.to_unix(~U[2026-12-28 10:00:00Z], :millisecond),
        "assessment" => %{"link" => "assigned", "due" => "2026-12-31T10:00:00Z"}
      }
    }

    facts = %{
      now: DateTime.to_unix(now, :millisecond),
      locale: "zh-CN",
      timezone: "Asia/Shanghai",
      automatic: true,
      notifications: {:open, 3},
      urgent: {:open, 2},
      matters: [],
      monitors: [],
      sources: [],
      judged: [],
      obligations: [obligation_item],
      briefing: nil,
      portrait: [],
      open_threads: [overdue_assigned]
    }

    zh = ProactiveNotebook.render(facts)
    assert zh =~ "Complete Vanta SOC 2 compliance tasks"
    assert zh =~ "待办任务"
    assert zh =~ "已逾期（12-24 截止）"
    assert zh =~ "Submit Q4 security review"
    assert zh =~ "12-31 截止"

    en = ProactiveNotebook.render(%{facts | locale: "en"})
    assert en =~ "assigned to you"
    assert en =~ "overdue (due 12-24)"
    assert en =~ "due 12-31"
  end

  test "strip_briefing/1 removes Latest briefing sections in EN/ZH and render labels quiet_hours deferrals" do
    deferred_quiet = %Comma.Data.MemberSourceItem{
      id: "item-qh",
      title: "Certum order proof",
      url: "https://mail.google.com/mail/u/0/#inbox/certum",
      facts: %{},
      attention: %{
        "role" => "act",
        "outcome" => "deferred",
        "urgency" => "high",
        "reason" => "quiet_hours",
        "next_at" => DateTime.to_unix(~U[2026-12-11 01:00:00Z], :millisecond),
        "assessment" => %{"link" => "account"}
      }
    }

    briefing = %{
      generated_at: DateTime.to_unix(~U[2026-12-11 00:00:00Z], :millisecond),
      items: [
        %{
          "title" => "Unpushed routine item",
          "url" => "https://example.com/r1",
          "matter" => nil
        }
      ]
    }

    for {locale, expected_reason} <- [{"en", "during quiet hours"}, {"zh-CN", "免打扰，"}] do
      rendered =
        ProactiveNotebook.render(
          facts(%{
            locale: locale,
            timezone: "Asia/Singapore",
            briefing: briefing,
            obligations: [deferred_quiet]
          })
        )

      assert rendered =~ "Unpushed routine item"
      assert rendered =~ expected_reason
      refute rendered =~ "夜间"

      stripped = ProactiveNotebook.strip_briefing(rendered)
      refute stripped =~ "Unpushed routine item"
      assert stripped =~ "Certum order proof"
    end
  end

  test "labels dismissed handled matters and briefing rows distinctly in English and Chinese" do
    dismissed_matter =
      matter("Weekly promo digest", %{
        "state" => "handled",
        "decision" => %{"decision" => "notify", "reason" => "Promo", "decided_at" => @now - @hour},
        "resolution" => %{
          "dismissed" => true,
          "kind" => "card_dismissed",
          "closed_at" => @now - 60_000
        }
      })

    handled_matter =
      matter("Approved invoice", %{
        "state" => "handled",
        "decision" => %{"decision" => "notify", "reason" => "Paid", "decided_at" => @now - @hour},
        "resolution" => %{"title" => "Paid"}
      })

    briefing = %{
      generated_at: @now - @hour,
      items: [
        %{
          "title" => "Weekly promo digest",
          "url" => "https://example.com/promo",
          "matter" => dismissed_matter
        },
        %{
          "title" => "Approved invoice",
          "url" => "https://example.com/inv",
          "matter" => handled_matter
        }
      ]
    }

    for {locale, done_h, today_h, brief_h, expected_dismissed, expected_handled} <- [
          {"en", "Recently done", "Needs you", "Latest briefing", "dismissed", "handled"},
          {"zh-CN", "最近完成", "今天先确认", "最新简报", "已忽略", "已处理"}
        ] do
      rendered =
        ProactiveNotebook.render(
          facts(%{
            locale: locale,
            matters: [dismissed_matter, handled_matter],
            briefing: briefing
          })
        )

      refute section(rendered, today_h) =~ "Weekly promo digest"
      done = section(rendered, done_h)

      assert done =~
               "[Weekly promo digest](https://example.com/Weekly%20promo%20digest) — #{expected_dismissed}"

      refute done =~
               "[Approved invoice](https://example.com/Approved%20invoice) — #{expected_dismissed}"

      brief = section(rendered, brief_h)
      assert brief =~ "Weekly promo digest](https://example.com/promo) — #{expected_dismissed}"
      assert brief =~ "Approved invoice](https://example.com/inv) — #{expected_handled}"
    end
  end

  test "renders active muted and brief_only scope rules in Watching without leaking raw Slack IDs and reads real assessment suppression flags" do
    rules = %{
      "slack_channel:C0BAJ7A71H8" => %{
        "mode" => "brief_only",
        "label" => "#comma-app",
        "updated_at" => @now - 1_000
      },
      "slack_channel:C0RAWID9999" => %{
        "mode" => "muted",
        "label" => "#ops (C0RAWID9999)",
        "updated_at" => @now - 2_000
      },
      "slack_channel:C0MARKUP999" => %{
        "mode" => "muted",
        "label" => "<#C0MARKUP999|release-ops>",
        "updated_at" => "legacy-non-int"
      },
      "slack_channel:C0ALLCAPS99" => %{
        "mode" => "brief_only",
        "label" => "#DATABASE",
        "updated_at" => @now - 2_500
      },
      "mail_sender:developer@cue.surf" => %{
        "mode" => "muted",
        "label" => "developer@cue.surf",
        "updated_at" => @now - 3_000
      }
    }

    # Add 10 extra rules (total 15 > @section_limit 12) to verify overflow count line.
    overflow_rules =
      for i <- 1..10, into: rules do
        {"mail_sender:extra#{i}@example.com",
         %{
           "mode" => "muted",
           "label" => "extra#{i}@example.com",
           "updated_at" => @now - 10_000 - i
         }}
      end

    judged = [
      %MemberSourceItem{
        title: "Muted alert",
        url: "https://example.com/m",
        attention: %{
          "outcome" => "quiet",
          "role" => "reference",
          "reason" => "Muted by owner scope rule (#ops)",
          "assessment" => %{"quietReason" => "scope_muted", "scope_muted" => true},
          "at" => @now
        }
      },
      %MemberSourceItem{
        title: "Brief-only digest",
        url: "https://example.com/b",
        attention: %{
          "outcome" => "quiet",
          "role" => "reference",
          "reason" => "Downgraded to daily brief by owner scope rule (#comma-app)",
          "assessment" => %{"quietReason" => "scope_brief_only", "scope_brief_only" => true},
          "at" => @now
        }
      },
      %MemberSourceItem{
        title: "Brief-only already in briefing",
        url: "https://example.com/b-in",
        attention: %{
          "outcome" => "quiet",
          "role" => "reference",
          "reason" => "Downgraded to daily brief by owner scope rule (#comma-app)",
          "assessment" => %{"quietReason" => "scope_brief_only", "scope_brief_only" => true},
          "at" => @now
        }
      }
    ]

    briefing = %{
      at: @now,
      items: [
        %{"title" => "Brief-only already in briefing", "url" => "https://example.com/b-in"}
      ]
    }

    en =
      ProactiveNotebook.render(
        facts(%{locale: "en", scope_rules: overflow_rules, judged: judged, briefing: briefing})
      )

    zh =
      ProactiveNotebook.render(
        facts(%{locale: "zh-CN", scope_rules: overflow_rules, judged: judged, briefing: briefing})
      )

    en_watch = section(en, "Watching")
    assert en_watch =~ "Rule: #comma-app — daily brief only"
    assert en_watch =~ "Rule: #DATABASE — daily brief only"
    assert en_watch =~ "Rule: developer@cue.surf — muted (no interruptions)"
    assert en_watch =~ "Rule: Slack channel — muted (no interruptions)"
    assert en_watch =~ "3 more scope rules not shown"
    refute en_watch =~ "C0BAJ7A71H8"
    refute en_watch =~ "C0RAWID9999"
    refute en_watch =~ "C0MARKUP999"

    # Also verify <#C...|name> directly when inside the top 12 rules.
    en_markup =
      ProactiveNotebook.render(facts(%{locale: "en", scope_rules: rules}))
      |> section("Watching")

    assert en_markup =~ "Rule: #release-ops — muted (no interruptions)"
    refute en_markup =~ "C0MARKUP999"

    en_quiet = section(en, "Did not interrupt you")
    assert en_quiet =~ "Muted alert](https://example.com/m) — muted by your scope rule"

    assert en_quiet =~
             "Brief-only digest](https://example.com/b) — routed to your daily brief by your scope rule"

    assert en_quiet =~
             "Brief-only already in briefing](https://example.com/b-in) — in the latest briefing"

    zh_watch = section(zh, "我在盯着")
    assert zh_watch =~ "规则：#comma-app — 仅放每日晨报"
    assert zh_watch =~ "规则：developer@cue.surf — 已静音（不再主动提醒）"
    assert zh_watch =~ "规则：Slack 频道 — 已静音（不再主动提醒）"
    assert zh_watch =~ "另有 3 条规则未展开"
    refute zh_watch =~ "C0BAJ7A71H8"
    refute zh_watch =~ "C0RAWID9999"
    refute zh_watch =~ "C0MARKUP999"

    zh_quiet = section(zh, "没打扰你的")
    assert zh_quiet =~ "Muted alert](https://example.com/m) — 按你的静音规则已忽略"
    assert zh_quiet =~ "Brief-only digest](https://example.com/b) — 按你的规则收入每日晨报"
    assert zh_quiet =~ "Brief-only already in briefing](https://example.com/b-in) — 在最新简报里"
  end

  test "renders feishu_chat and lark_chat scope rules with human labels and redacts raw IDs" do
    rules = %{
      "feishu_chat:oc_feishugroup1" => %{
        "mode" => "muted",
        "label" => "Release Room",
        "updated_at" => @now - 1_000
      },
      "feishu_chat:oc_feishuraw2" => %{
        "mode" => "brief_only",
        "label" => "Ops (oc_feishuraw2)",
        "updated_at" => @now - 2_000
      },
      "feishu_chat:oc_feishuonly3" => %{
        "mode" => "muted",
        "label" => "oc_feishuonly3",
        "updated_at" => @now - 3_000
      },
      "lark_chat:oc_larkgroup1" => %{
        "mode" => "brief_only",
        "label" => "Customer Escalations",
        "updated_at" => @now - 4_000
      },
      "lark_chat:oc_larkraw2" => %{
        "mode" => "muted",
        "label" => "feishu_chat:oc_larkraw2 ou_123 om_456",
        "updated_at" => @now - 5_000
      }
    }

    en_watch =
      ProactiveNotebook.render(facts(%{locale: "en", scope_rules: rules}))
      |> section("Watching")

    assert en_watch =~ "Rule: Release Room — muted (no interruptions)"
    assert en_watch =~ "Rule: Feishu chat — daily brief only"
    assert en_watch =~ "Rule: Feishu chat — muted (no interruptions)"
    assert en_watch =~ "Rule: Customer Escalations — daily brief only"
    assert en_watch =~ "Rule: Lark chat — muted (no interruptions)"
    refute en_watch =~ "oc_feishugroup1"
    refute en_watch =~ "oc_feishuraw2"
    refute en_watch =~ "oc_feishuonly3"
    refute en_watch =~ "oc_larkgroup1"
    refute en_watch =~ "oc_larkraw2"
    refute en_watch =~ "ou_123"
    refute en_watch =~ "om_456"

    zh_watch =
      ProactiveNotebook.render(facts(%{locale: "zh-CN", scope_rules: rules}))
      |> section("我在盯着")

    assert zh_watch =~ "规则：Release Room — 已静音（不再主动提醒）"
    assert zh_watch =~ "规则：飞书群聊 — 仅放每日晨报"
    assert zh_watch =~ "规则：飞书群聊 — 已静音（不再主动提醒）"
    assert zh_watch =~ "规则：Customer Escalations — 仅放每日晨报"
    assert zh_watch =~ "规则：Lark 群聊 — 已静音（不再主动提醒）"
    refute zh_watch =~ "oc_feishugroup1"
    refute zh_watch =~ "oc_feishuraw2"
    refute zh_watch =~ "oc_feishuonly3"
    refute zh_watch =~ "oc_larkgroup1"
    refute zh_watch =~ "oc_larkraw2"
    refute zh_watch =~ "ou_123"
    refute zh_watch =~ "om_456"
  end
end
