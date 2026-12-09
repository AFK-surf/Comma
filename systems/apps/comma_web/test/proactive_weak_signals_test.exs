defmodule CommaWeb.ProactiveWeakSignalsTest do
  use SystemsClock.Case, async: false

  alias Comma.Data.MemberSourceItem
  alias CommaWeb.{MemberPortrait, ProactiveCheck, ProactiveNotebook, ProactiveWeakSignals}

  @now 1_796_700_000_000
  @hour 60 * 60 * 1000

  defp item(attrs) do
    dt = DateTime.from_unix!(@now - 2 * @hour, :millisecond)

    struct(
      MemberSourceItem,
      Map.merge(
        %{
          id: "item_" <> Integer.to_string(SystemsRuntime.Proc.unique_integer([:positive])),
          source_id: "src_1",
          toolkit: "gmail",
          app: "Gmail",
          title: "Untitled",
          excerpt: "",
          url: "https://example.com/item",
          relationship: "awaiting_your_reply",
          facts: %{},
          provider_ids: %{},
          baseline: false,
          first_seen_at: dt,
          changed_at: dt,
          attention: %{"outcome" => "quiet", "decision" => "briefing", "weak_signal_bp" => 8_600}
        },
        attrs
      )
    )
  end

  test "detect/3 aggregates cross-source high weak-signal items and rejects duty umbrella terms, resolved alerts, single-source mail, and decoys" do
    portrait = [
      %{
        "text" =>
          "About you · duty: Owns Comma and Cue client work · 2026-12-01 · watch: repo:AFK-surf/Cue, term:Comma, term:Cue"
      },
      %{
        "text" =>
          "About you · ongoing: Maple Elementary enrollment · 2026-12-01 · watch: term:Maple Elementary"
      }
    ]

    items = [
      # True cross-source cluster 1: Gmail + Slack + Calendar for Northstar Bio (specific entity)
      item(%{
        toolkit: "gmail",
        title: "Re: Northstar Bio annual plan questions",
        excerpt: "Finance asked us to benchmark two lighter alternatives before Q1 renewal.",
        url: "https://mail.google.com/mail/u/0/#inbox/ns1",
        attention: %{"outcome" => "quiet", "decision" => "briefing", "weak_signal_bp" => 8_600}
      }),
      item(%{
        toolkit: "slack",
        title: "#support-triage",
        excerpt: "Northstar Bio has 3 open export tickets sitting in L2 since Thursday.",
        url: "https://acme.slack.com/archives/C100/p1001",
        attention: %{"outcome" => "quiet", "decision" => "briefing", "weak_signal_bp" => 8_900}
      }),
      item(%{
        toolkit: "googlecalendar",
        title: "Northstar Bio Q1 QBR",
        excerpt: "Renewal review with ops and finance.",
        url: "https://calendar.google.com/event?eid=ns_qbr",
        attention: %{"outcome" => "waiting", "decision" => "briefing", "weak_signal_bp" => 8_200}
      }),
      # True personal cross-source cluster matching ongoing portrait term (Gmail + Calendar)
      item(%{
        toolkit: "gmail",
        title: "Maple Elementary December Bulletin",
        excerpt: "District immunization records audit starts Jan 8.",
        url: "https://mail.google.com/mail/u/0/#inbox/sch1",
        facts: %{"from" => "Office <office@maple-school.example>"},
        provider_ids: %{"threadId" => "th_sch1"},
        attention: %{"outcome" => "quiet", "decision" => "briefing", "weak_signal_bp" => 8_800}
      }),
      item(%{
        toolkit: "googlecalendar",
        title: "Maple Elementary booster shot deadline",
        excerpt: "Pediatrician clinic is backed up 3 weeks right now.",
        url: "https://calendar.google.com/event?eid=sch2",
        attention: %{"outcome" => "quiet", "decision" => "briefing", "weak_signal_bp" => 8_700}
      }),
      # Regression 1: broad duty term ("Comma") across two unrelated sources MUST NOT cluster
      item(%{
        toolkit: "gmail",
        title: "[Security] Comma bft.ifc Feishu access widened",
        excerpt: "Workspace access policy changed.",
        url: "https://mail.google.com/mail/u/0/#inbox/comma_sec",
        attention: %{"outcome" => "quiet", "decision" => "briefing", "weak_signal_bp" => 8_800}
      }),
      item(%{
        toolkit: "slack",
        title: "#comma-ops",
        excerpt: "Comma staging sandbox cold-start latency rose slightly.",
        url: "https://acme.slack.com/archives/C200/p2001",
        attention: %{"outcome" => "quiet", "decision" => "briefing", "weak_signal_bp" => 8_900}
      }),
      # Regression 2: same-source Gmail-only items (even distinct senders + portrait match) MUST NOT cluster
      item(%{
        toolkit: "gmail",
        title: "Oakridge Permit update A",
        excerpt: "Oakridge Permit notice one.",
        url: "https://mail.google.com/mail/u/0/#inbox/oak1",
        facts: %{"from" => "Clerk <clerk@city.example>"},
        provider_ids: %{"threadId" => "th_oak1"},
        attention: %{"outcome" => "quiet", "decision" => "briefing", "weak_signal_bp" => 8_800}
      }),
      item(%{
        toolkit: "gmail",
        title: "Oakridge Permit update B",
        excerpt: "Oakridge Permit notice two.",
        url: "https://mail.google.com/mail/u/0/#inbox/oak2",
        facts: %{"from" => "Agent <agent@realtor.example>"},
        provider_ids: %{"threadId" => "th_oak2"},
        attention: %{"outcome" => "quiet", "decision" => "briefing", "weak_signal_bp" => 8_700}
      }),
      # Regression 3: [RESOLVED - Warning] recovery alert MUST be excluded from emerging signals
      item(%{
        toolkit: "gmail",
        title: "[RESOLVED - Warning] [P3][STG] KestrelQueue wakeup slow",
        excerpt: "KestrelQueue alert recovered automatically.",
        url: "https://mail.google.com/mail/u/0/#inbox/res1",
        attention: %{"outcome" => "quiet", "decision" => "briefing", "weak_signal_bp" => 8_900}
      }),
      item(%{
        toolkit: "slack",
        title: "#ops",
        excerpt: "KestrelQueue alert fired briefly earlier.",
        url: "https://acme.slack.com/archives/C201/p1",
        attention: %{"outcome" => "quiet", "decision" => "briefing", "weak_signal_bp" => 8_800}
      }),
      # Decoy 1: routine deploy + dependabot with low weak_signal_bp (< 7500)
      item(%{
        toolkit: "slack",
        title: "#deploy-bot",
        excerpt: "Comma staging deploy #1482 succeeded cleanly.",
        url: "https://acme.slack.com/archives/C900/p9001",
        attention: %{"outcome" => "quiet", "decision" => "briefing", "weak_signal_bp" => 500}
      }),
      item(%{
        toolkit: "github",
        title: "Bump eslint in Comma",
        excerpt: "Dependabot update passed.",
        url: "https://github.com/acme/comma/pull/9102",
        attention: %{"outcome" => "quiet", "decision" => "briefing", "weak_signal_bp" => 600}
      }),
      # Decoy 2: two messages from the SAME Slack channel only (not cross-source)
      item(%{
        toolkit: "slack",
        title: "#random",
        excerpt: "Helios FinTech mentioned in passing #1",
        url: "https://acme.slack.com/archives/C901/p1",
        attention: %{"outcome" => "quiet", "decision" => "briefing", "weak_signal_bp" => 8_500}
      }),
      item(%{
        toolkit: "slack",
        title: "#random",
        excerpt: "Helios FinTech mentioned in passing #2",
        url: "https://acme.slack.com/archives/C901/p2",
        attention: %{"outcome" => "quiet", "decision" => "briefing", "weak_signal_bp" => 8_600}
      }),
      # Decoy 3: junk mail + already-routed item + stale (>5d) item
      item(%{
        toolkit: "gmail",
        relationship: "in_your_junk_folder",
        title: "Helios FinTech spam offer",
        url: "https://mail.google.com/mail/u/0/#spam/1",
        attention: %{"outcome" => "quiet", "decision" => "briefing", "weak_signal_bp" => 9_000}
      }),
      item(%{
        toolkit: "gmail",
        title: "Helios FinTech routed alert",
        url: "https://mail.google.com/mail/u/0/#inbox/routed",
        attention: %{"outcome" => "routed", "decision" => "interrupt", "weak_signal_bp" => 9_500}
      }),
      item(%{
        toolkit: "gmail",
        title: "Helios FinTech old email",
        url: "https://mail.google.com/mail/u/0/#inbox/old",
        changed_at: DateTime.from_unix!(@now - 6 * 24 * @hour, :millisecond),
        first_seen_at: DateTime.from_unix!(@now - 6 * 24 * @hour, :millisecond),
        attention: %{"outcome" => "quiet", "decision" => "briefing", "weak_signal_bp" => 9_000}
      })
    ]

    patterns = ProactiveWeakSignals.detect(items, portrait, @now)
    anchors = Enum.map(patterns, & &1["anchor"])

    assert "Northstar Bio" in anchors
    assert "Maple Elementary" in anchors
    refute "Comma" in anchors
    refute "Oakridge Permit" in anchors
    refute "KestrelQueue" in anchors
    refute "Helios FinTech" in anchors

    ns = Enum.find(patterns, &(&1["anchor"] == "Northstar Bio"))
    assert ns["score_bp"] == 8_750
    assert Enum.sort(ns["sources"]) == ["gmail", "googlecalendar", "slack"]
    assert length(ns["items"]) == 3
  end

  test "detect/3 drops high document-frequency umbrella anchors while keeping specific cross-source risks" do
    portrait = [
      %{
        "text" =>
          "About you · ongoing: Rebuilding native UI in Invar · 2026-12-01 · watch: term:Invar"
      }
    ]

    # 10 recent items mentioning Invar (workspace umbrella term) plus 2 specific Hypershell items
    umbrella_noise =
      for i <- 1..10 do
        item(%{
          toolkit: if(rem(i, 2) == 0, do: "github", else: "slack"),
          title: "Invar routine topic #{i}",
          excerpt: "Invar update #{i}",
          url: "https://example.com/invar/#{i}",
          attention: %{
            "outcome" => "quiet",
            "decision" => "briefing",
            "weak_signal_bp" => if(i <= 2, do: 8_800, else: 400)
          }
        })
      end

    specific = [
      item(%{
        toolkit: "slack",
        title: "Hypershell Hub Connector review",
        excerpt: "Hypershell Connector needs 5 checks before rollout.",
        url: "https://acme.slack.com/archives/C300/p1",
        attention: %{"outcome" => "quiet", "decision" => "briefing", "weak_signal_bp" => 9_100}
      }),
      item(%{
        toolkit: "gmail",
        title: "Re: Hypershell Hub onboarding",
        excerpt: "Hypershell Connector OAuth redirect pending.",
        url: "https://mail.google.com/mail/u/0/#inbox/hs1",
        attention: %{"outcome" => "quiet", "decision" => "briefing", "weak_signal_bp" => 8_700}
      })
    ]

    patterns = ProactiveWeakSignals.detect(umbrella_noise ++ specific, portrait, @now)
    anchors = Enum.map(patterns, & &1["anchor"])

    assert Enum.any?(anchors, &String.starts_with?(&1, "Hypershell"))
    refute "Invar" in anchors
  end

  defmodule SameIssueDecidePlug do
    @behaviour Plug
    def init(opts), do: opts

    def call(conn, _opts) do
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      req = Jason.decode!(body)
      text_a = get_in(req, ["state", "itemA", "text"]) || ""
      text_b = get_in(req, ["state", "itemB", "text"]) || ""

      p =
        if String.contains?(text_a, "Northstar Bio") and String.contains?(text_b, "Northstar Bio"),
          do: 0.84,
          else: 0.02

      resp = %{
        "model" => "fixture",
        "answers" => %{
          "same_issue" => %{"type" => "noul", "noul" => p}
        },
        "usage" => %{"input_tokens" => 10, "output_tokens" => 1}
      }

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, Jason.encode!(resp))
    end
  end

  test "detect/4 with decide_ctx confirms same_issue via Jev, rejects unrelated collisions, and fails closed when unavailable" do
    items = [
      # True same-issue pair
      item(%{
        toolkit: "gmail",
        title: "Northstar Bio renewal delay",
        excerpt: "Northstar Bio finance evaluating cheaper tier.",
        url: "https://mail.google.com/mail/u/0/#inbox/ns_a",
        attention: %{"outcome" => "quiet", "decision" => "briefing", "weak_signal_bp" => 8_600}
      }),
      item(%{
        toolkit: "slack",
        title: "#cs-triage",
        excerpt: "Northstar Bio export tickets stalled in L2.",
        url: "https://acme.slack.com/archives/C400/p1",
        attention: %{"outcome" => "quiet", "decision" => "briefing", "weak_signal_bp" => 8_900}
      }),
      # Unrelated cross-source collision sharing a rare proper-noun phrase
      item(%{
        toolkit: "gmail",
        title: "Aurora Labs invoice receipt",
        excerpt: "Aurora Labs office supplies paid.",
        url: "https://mail.google.com/mail/u/0/#inbox/au_a",
        attention: %{"outcome" => "quiet", "decision" => "briefing", "weak_signal_bp" => 8_500}
      }),
      item(%{
        toolkit: "slack",
        title: "#infra",
        excerpt: "Aurora Labs staging webhook returned 502.",
        url: "https://acme.slack.com/archives/C401/p1",
        attention: %{"outcome" => "quiet", "decision" => "briefing", "weak_signal_bp" => 8_700}
      })
    ]

    ctx = %{
      agent_id: "agt_1",
      session_id: "ses_1",
      tenant_id: "ten_1",
      group_id: "grp_1",
      billing_context: %{}
    }

    prev = SystemsRuntime.get_env(:salix_agent, :decide)

    # 1. Decide unconfigured -> fail-closed returns []
    SystemsRuntime.delete_env(:salix_agent, :decide)

    try do
      assert ProactiveWeakSignals.detect(items, [], @now, decide_ctx: ctx) == []

      # 2. Decide configured -> Northstar Bio passes (8400 bp), Aurora Labs rejected (200 bp)
      {:ok, server} =
        Bandit.start_link(plug: {SameIssueDecidePlug, []}, ip: {127, 0, 0, 1}, port: 0)

      {:ok, {_ip, port}} = ThousandIsland.listener_info(server)

      try do
        SystemsRuntime.put_env(:salix_agent, :decide,
          endpoint: "http://127.0.0.1:#{port}/v1/decisions",
          api_key: "test-key",
          model: "typesafe/jev-1.13",
          provider: "typesafe"
        )

        patterns = ProactiveWeakSignals.detect(items, [], @now, decide_ctx: ctx)
        anchors = Enum.map(patterns, & &1["anchor"])
        assert anchors == ["Northstar Bio"]
      after
        Supervisor.stop(server)
      end
    after
      if is_nil(prev),
        do: SystemsRuntime.delete_env(:salix_agent, :decide),
        else: SystemsRuntime.put_env(:salix_agent, :decide, prev)
    end
  end

  test "ProactiveNotebook renders emerging patterns section in English and Chinese and omits it when empty" do
    base = %{
      now: @now,
      locale: "en",
      timezone: "Asia/Shanghai",
      automatic: true,
      notifications: {:open, 5},
      urgent: {:open, 5},
      matters: [],
      monitors: [],
      sources: [],
      judged: [],
      briefing: nil
    }

    empty_nb = ProactiveNotebook.render(base)
    refute empty_nb =~ "Emerging cross-source patterns"

    pattern = %{
      "anchor" => "Northstar Bio",
      "score_bp" => 8_750,
      "sources" => ["gmail", "slack"],
      "items" => [
        %{
          "title" => "Renewal questions",
          "toolkit" => "gmail",
          "url" => "https://mail.google.com/mail/u/0/#inbox/ns1",
          "weak_signal_bp" => 8_600
        },
        %{
          "title" => "#support-triage",
          "toolkit" => "slack",
          "url" => "https://acme.slack.com/archives/C100/p1001",
          "weak_signal_bp" => 8_900
        }
      ]
    }

    en_nb = ProactiveNotebook.render(Map.put(base, :weak_signals, [pattern]))
    assert en_nb =~ "## Emerging cross-source patterns"
    assert en_nb =~ "- Northstar Bio (Gmail + Slack): [Renewal questions]"

    zh_nb = ProactiveNotebook.render(Map.merge(base, %{locale: "zh-CN", weak_signals: [pattern]}))
    assert zh_nb =~ "## 值得留意的跨源苗头"
    assert zh_nb =~ "- Northstar Bio (Gmail + Slack)：[Renewal questions]"
  end

  test "ProactiveCheck.pregate_request/3 includes both gate and weak_signal questions" do
    req =
      ProactiveCheck.pregate_request(
        %{"title" => "Latency drift", "excerpt" => "P95 crept up", "toolkit" => "slack"},
        []
      )

    assert Map.has_key?(req["questions"], "gate")
    assert Map.has_key?(req["questions"], "weak_signal")
    assert req["questions"]["weak_signal"]["type"] == "noul"
  end

  test "MemberPortrait.feedback_signals/5 never buckets webmail by host, protects irreversible/dated/named items, and requires >=3 silent ignores" do
    url1 = "https://mail.google.com/mail/u/0/#inbox/m1"
    url2 = "https://mail.google.com/mail/u/0/#inbox/m2"
    url3 = "https://mail.google.com/mail/u/0/#inbox/m3"
    url_bank = "https://mail.google.com/mail/u/0/#inbox/bank1"
    url_bank2 = "https://mail.google.com/mail/u/0/#inbox/bank2"
    url_bank3 = "https://mail.google.com/mail/u/0/#inbox/bank3"

    pool = [
      item(%{url: url1, facts: %{"from" => "Digest <news@techdigest.example>"}}),
      item(%{url: url2, facts: %{"from" => "Digest <news@techdigest.example>"}}),
      item(%{url: url3, facts: %{"from" => "Digest <news@techdigest.example>"}}),
      item(%{url: url_bank, facts: %{"from" => "Fraud <fraud@bank.example>"}}),
      item(%{url: url_bank2, facts: %{"from" => "Fraud <fraud@bank.example>"}}),
      item(%{url: url_bank3, facts: %{"from" => "Fraud <fraud@bank.example>"}})
    ]

    mk = fn key, overrides ->
      {key,
       Map.merge(
         %{
           "automatic" => true,
           "account_id" => "ca-gmail",
           "state" => "active",
           "decision" => %{"decision" => "notify"},
           "task_id" => nil,
           "schedule_id" => nil,
           "changed_at" => @now - 60 * @hour,
           "assessment" => %{"reversible" => true, "due" => nil, "link" => "account"}
         },
         overrides
       )}
    end

    interactions =
      Map.new([
        # 3 ignored digests from same resolved sender -> bucketed as sender:news@techdigest.example
        mk.("d1", %{"subject" => "Weekly Digest #1", "source_url" => url1}),
        mk.("d2", %{"subject" => "Weekly Digest #2", "source_url" => url2}),
        mk.("d3", %{"subject" => "Weekly Digest #3", "source_url" => url3}),
        # 3 unresolved Gmail URLs (no sender in pool/entry) -> MUST NOT lump into mail.google.com!
        mk.("u1", %{
          "subject" => "Unrelated mail A",
          "source_url" => "https://mail.google.com/mail/u/0/#inbox/unknown1"
        }),
        mk.("u2", %{
          "subject" => "Unrelated mail B",
          "source_url" => "https://mail.google.com/mail/u/0/#inbox/unknown2"
        }),
        mk.("u3", %{
          "subject" => "Unrelated mail C",
          "source_url" => "https://mail.google.com/mail/u/0/#inbox/unknown3"
        }),
        # 3 irreversible fraud alerts -> MUST be excluded by reversible: false
        mk.("b1", %{
          "subject" => "Card alert #1",
          "source_url" => url_bank,
          "assessment" => %{"reversible" => false, "link" => "account"}
        }),
        mk.("b2", %{
          "subject" => "Card alert #2",
          "source_url" => url_bank2,
          "assessment" => %{"reversible" => false, "link" => "account"}
        }),
        mk.("b3", %{
          "subject" => "Card alert #3",
          "source_url" => url_bank3,
          "assessment" => %{"reversible" => false, "link" => "account"}
        }),
        # 3 dated deadline notices -> MUST be excluded by due != nil
        mk.("due1", %{
          "subject" => "Invoice due tomorrow #1",
          "channel" => "#billing-alerts",
          "assessment" => %{"reversible" => true, "due" => "2026-12-09T17:00:00Z"}
        }),
        mk.("due2", %{
          "subject" => "Invoice due tomorrow #2",
          "channel" => "#billing-alerts",
          "assessment" => %{"reversible" => true, "due" => "2026-12-10T17:00:00Z"}
        }),
        mk.("due3", %{
          "subject" => "Invoice due tomorrow #3",
          "channel" => "#billing-alerts",
          "assessment" => %{"reversible" => true, "due" => "2026-12-11T17:00:00Z"}
        }),
        # 3 direct human mentions (`link: "named"`) -> MUST be excluded
        mk.("h1", %{
          "subject" => "Can you check PR #1?",
          "channel" => "#core-eng",
          "assessment" => %{"reversible" => true, "link" => "named"}
        }),
        mk.("h2", %{
          "subject" => "Can you check PR #2?",
          "channel" => "#core-eng",
          "assessment" => %{"reversible" => true, "link" => "named"}
        }),
        mk.("h3", %{
          "subject" => "Can you check PR #3?",
          "channel" => "#core-eng",
          "assessment" => %{"reversible" => true, "link" => "named"}
        }),
        # Only 2 ignored messages in #deploy-bot -> below raised threshold of 3
        mk.("two1", %{"subject" => "Deploy #1", "channel" => "#deploy-two"}),
        mk.("two2", %{"subject" => "Deploy #2", "channel" => "#deploy-two"}),
        # 2 router_quiet items in #noisy -> still captured at threshold 2
        mk.("q1", %{"state" => "quiet", "subject" => "Chatter 1", "channel" => "#noisy"}),
        mk.("q2", %{"state" => "quiet", "subject" => "Chatter 2", "channel" => "#noisy"})
      ])

    signals = MemberPortrait.feedback_signals(nil, pool, interactions, [], @now)
    buckets = Enum.map(signals, &{&1["signal"], &1["bucket"]})

    assert {"ignored_automatic", "sender:news@techdigest.example"} in buckets
    assert {"router_quiet", "#noisy"} in buckets
    refute Enum.any?(buckets, fn {_s, b} -> b == "mail.google.com" end)
    refute Enum.any?(buckets, fn {_s, b} -> b == "sender:fraud@bank.example" end)
    refute Enum.any?(buckets, fn {_s, b} -> b == "#billing-alerts" end)
    refute Enum.any?(buckets, fn {_s, b} -> b == "#core-eng" end)
    refute Enum.any?(buckets, fn {_s, b} -> b == "#deploy-two" end)

    # Fail-closed Jev gate: when Decide is unconfigured, explicit/router_quiet survive
    # while unverified ignored_automatic buckets are dropped.
    prev = SystemsRuntime.get_env(:salix_agent, :decide)
    SystemsRuntime.delete_env(:salix_agent, :decide)

    try do
      gated =
        MemberPortrait.filter_feedback_signals_with_jev(signals, %{
          agent_id: "agt_1",
          session_id: "ses_1",
          tenant_id: "ten_1",
          group_id: "grp_1",
          billing_context: %{}
        })

      assert Enum.any?(gated, &(&1["signal"] == "router_quiet" and &1["bucket"] == "#noisy"))
      refute Enum.any?(gated, &(&1["signal"] == "ignored_automatic"))
    after
      if is_nil(prev),
        do: SystemsRuntime.delete_env(:salix_agent, :decide),
        else: SystemsRuntime.put_env(:salix_agent, :decide, prev)
    end
  end

  defmodule FeedbackDecidePlug do
    @behaviour Plug
    def init(opts), do: opts

    def call(conn, _opts) do
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      req = Jason.decode!(body)
      bucket = get_in(req, ["state", "bucket"]) || ""

      {choice, noise_p} =
        if String.contains?(bucket, "techdigest"),
          do: {"automated_noise", 0.94},
          else: {"legitimate_or_protected", 0.02}

      resp = %{
        "model" => "fixture",
        "answers" => %{
          "category" => %{
            "type" => "choice",
            "choice" => choice,
            "confidence" => max(noise_p, 1.0 - noise_p),
            "probabilities" => %{
              "automated_noise" => noise_p,
              "legitimate_or_protected" => 1.0 - noise_p
            }
          }
        },
        "usage" => %{"input_tokens" => 10, "output_tokens" => 1}
      }

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, Jason.encode!(resp))
    end
  end

  test "MemberPortrait.filter_feedback_signals_with_jev/2 passes confirmed automated_noise and blocks protected buckets" do
    {:ok, server} = Bandit.start_link(plug: {FeedbackDecidePlug, []}, ip: {127, 0, 0, 1}, port: 0)
    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)
    prev = SystemsRuntime.get_env(:salix_agent, :decide)

    SystemsRuntime.put_env(:salix_agent, :decide,
      endpoint: "http://127.0.0.1:#{port}/v1/decisions",
      api_key: "test-key",
      model: "typesafe/jev-1.13",
      provider: "typesafe"
    )

    try do
      signals = [
        %{
          "signal" => "ignored_automatic",
          "bucket" => "sender:news@techdigest.example",
          "count" => 3,
          "samples" => ["Weekly Roundup #1", "Weekly Roundup #2", "Weekly Roundup #3"]
        },
        %{
          "signal" => "ignored_automatic",
          "bucket" => "sender:ops@client.example",
          "count" => 3,
          "samples" => ["Prod export failed", "Need DPA signed", "SSO escalation"]
        },
        %{
          "signal" => "dismissed",
          "title" => "Promo blast",
          "url" => "https://mail.google.com/mail/u/0/#inbox/p1"
        }
      ]

      ctx = %{
        agent_id: "agt_1",
        session_id: "ses_1",
        tenant_id: "ten_1",
        group_id: "grp_1",
        billing_context: %{}
      }

      gated = MemberPortrait.filter_feedback_signals_with_jev(signals, ctx)
      assert Enum.any?(gated, &(&1["bucket"] == "sender:news@techdigest.example"))
      refute Enum.any?(gated, &(&1["bucket"] == "sender:ops@client.example"))
      assert Enum.any?(gated, &(&1["signal"] == "dismissed"))
    after
      Supervisor.stop(server)

      if is_nil(prev),
        do: SystemsRuntime.delete_env(:salix_agent, :decide),
        else: SystemsRuntime.put_env(:salix_agent, :decide, prev)
    end
  end
end
