defmodule CommaWeb.ProactiveResearchTest do
  use SystemsClock.Case, async: true

  alias CommaWeb.{MemberPortrait, ProactiveCheck, ProactiveEvidence, ProactiveResearch}
  alias SalixAgent.Tools.Web

  test "web reads inherit the caller deadline and one-argument replay readers still work" do
    url = "https://dexweekly.example/issues/373"
    queries = [%{"source" => "web_read", "query" => url}]
    owner = self()

    env = %{
      web_read: fn ^url, deadline ->
        send(owner, {:deadline, deadline})
        [%{"title" => "News"}]
      end
    }

    for {opts, limit} <- [{[], 12_000}, {[timeout_ms: 2_000], 2_000}] do
      start = SystemsClock.monotonic_time(:millisecond)
      assert [%{"matches" => [%{"title" => "News"}]}] = ProactiveResearch.run(queries, env, opts)
      assert_received {:deadline, deadline}
      assert deadline >= start + limit
      assert deadline <= SystemsClock.monotonic_time(:millisecond) + limit
    end

    earlier = SystemsClock.monotonic_time(:millisecond) + 1_000
    ProactiveResearch.run(queries, env, timeout_ms: 2_000, deadline_ms: earlier)
    assert_received {:deadline, ^earlier}

    start = SystemsClock.monotonic_time(:millisecond)

    assert %{findings: [%{"matches" => [%{"title" => "News"}]}]} =
             CommaWeb.ProactiveBriefing.run_research(queries, env, timeout_ms: 3_000)

    assert_received {:deadline, outer}
    assert outer >= start + 3_000
    assert outer <= SystemsClock.monotonic_time(:millisecond) + 3_000

    replay = %{web_read: fn ^url -> [%{"title" => "Replay"}] end}
    assert [%{"matches" => [%{"title" => "Replay"}]}] = ProactiveResearch.run(queries, replay)
  end

  test "Web.public_url?/1 rejects private, loopback, internal names and userinfo URLs" do
    assert Web.public_url?("https://developer.apple.com/testflight/in-app-purchases")
    assert Web.public_url?("https://dexweekly.example/issues/373")

    refute Web.public_url?("http://localhost:8080/secret")
    refute Web.public_url?("https://127.0.0.1/admin")
    refute Web.public_url?("https://169.254.169.254/latest/meta-data/")
    refute Web.public_url?("https://10.0.0.5/internal")
    refute Web.public_url?("https://192.168.1.1/")
    refute Web.public_url?("https://service.internal/api")
    refute Web.public_url?("https://user:pass@example.com/path")
    refute Web.public_url?("ftp://example.com/file")
    refute Web.public_url?("")
  end

  test "Web.contents/2 returns :not_configured without API key and parses mocked Exa responses" do
    assert {:error, :invalid} = Web.contents(["https://127.0.0.1/nope"])

    prev_key = SystemsRuntime.get_env(:salix_agent, :exa_api_key)

    try do
      SystemsRuntime.delete_env(:salix_agent, :exa_api_key)
      assert {:error, :not_configured} = Web.contents(["https://dexweekly.example/issues/373"])

      SystemsRuntime.put_env(:salix_agent, :exa_api_key, "test-exa-key")

      plug = fn conn ->
        assert conn.request_path == "/contents"
        assert Plug.Conn.get_req_header(conn, "x-api-key") == ["test-exa-key"]

        Req.Test.json(conn, %{
          "results" => [
            %{
              "url" => "https://dexweekly.example/issues/373",
              "title" => "  DEX #373  ",
              "text" => "  Medalsmith featured by dingyi.  "
            }
          ]
        })
      end

      assert {:ok,
              [
                %{
                  "url" => "https://dexweekly.example/issues/373",
                  "title" => "DEX #373",
                  "text" => "Medalsmith featured by dingyi."
                }
              ]} =
               Web.contents(["https://dexweekly.example/issues/373"], plug: plug)
    after
      if is_nil(prev_key),
        do: SystemsRuntime.delete_env(:salix_agent, :exa_api_key),
        else: SystemsRuntime.put_env(:salix_agent, :exa_api_key, prev_key)
    end
  end

  test "ProactiveEvidence.external_urls/1 keeps content links and drops query, capability, provider, root, asset and tracking URLs" do
    text = """
    Check <https://dexweekly.example/issues/373|DEX #373>, https://docs.example.com/spec. and https://developer.apple.com/testflight/in-app-purchases).
    Ignore https://api.bridge.example https://github.com/acme/repo/pull/1
    https://example.slack.com/archives/C1/p123 https://cdn.example.com/logo.png
    https://newsletter.example/unsubscribe?id=1 https://10.0.0.1/internal
    https://docs.example.com/report?token=secret123
    https://app.example.com/auth/magic-link/abc
    https://app.example.com/reset/9a8b7c6d5e4f3a2b1c0d9e8f1234
    https://billing.example.com/invoices/2026-11
    https://vendor.example.com/invite/team-secret
    https://vendor.example.com/share/Ab12Cd34Ef56Gh78Ij90Kl12Mn34
    """

    assert ProactiveEvidence.external_urls(text) == [
             "https://dexweekly.example/issues/373",
             "https://docs.example.com/spec",
             "https://developer.apple.com/testflight/in-app-purchases"
           ]
  end

  test "ProactiveEvidence.targets/1 unfurls Slack and mentions_your_work items only, never private mail or junk" do
    slack_matter = %{
      "toolkit" => "slack",
      "url" => "https://example.slack.com/archives/C0WATER01/p1795575600000100",
      "relationship" => "posted_where_your_work_is",
      "excerpt" => "Share <https://dexweekly.example/issues/373>"
    }

    assert Enum.any?(
             ProactiveEvidence.targets(slack_matter),
             &match?({:web, "https://dexweekly.example/issues/373", :web_page}, &1)
           )

    newsletter = %{
      "toolkit" => "gmail",
      "url" => "https://mail.google.com/mail/u/0/#inbox/n1",
      "relationship" => "mentions_your_work",
      "excerpt" => "Featured in https://dexweekly.example/issues/373"
    }

    assert Enum.any?(
             ProactiveEvidence.targets(newsletter),
             &match?({:web, "https://dexweekly.example/issues/373", :web_page}, &1)
           )

    # Private emails (awaiting_your_reply, direct mail, etc.) must never send links to third-party Exa.
    private_mail = %{
      "toolkit" => "gmail",
      "url" => "https://mail.google.com/mail/u/0/#inbox/p1",
      "relationship" => "awaiting_your_reply",
      "excerpt" => "Please review https://dexweekly.example/issues/373 before signing."
    }

    refute Enum.any?(ProactiveEvidence.targets(private_mail), &match?({:web, _, :web_page}, &1))

    junk = Map.put(slack_matter, "relationship", "in_your_junk_folder")

    refute Enum.any?(ProactiveEvidence.targets(junk), &match?({:web, _, :web_page}, &1))
  end

  test "ProactiveResearch.normalize_queries/1 enforces source allowlist, SSRF guard, and max 3 cap" do
    queries = [
      %{"source" => "memory", "query" => "Comma 1.0.4 sandbox 规则"},
      %{"source" => "memory", "query" => "comma 1.0.4 sandbox 规则"},
      %{"source" => "pool", "query" => "cue.surf credit fulfillment"},
      %{"source" => "web_read", "query" => "https://127.0.0.1/secret"},
      %{"source" => "shell", "query" => "rm -rf /"},
      %{"source" => "web_search", "query" => "TestFlight in-app purchases sandbox billing"},
      %{"source" => "web_read", "query" => "https://developer.apple.com/testflight/help"}
    ]

    assert ProactiveResearch.normalize_queries(queries) == [
             %{"source" => "memory", "query" => "Comma 1.0.4 sandbox 规则"},
             %{"source" => "pool", "query" => "cue.surf credit fulfillment"},
             %{"source" => "web_search", "query" => "TestFlight in-app purchases sandbox billing"}
           ]
  end

  test "ProactiveResearch.run/3 searches Chinese and English memory, pool, web_search and web_read deterministically" do
    kase = %{
      "now" => "2026-11-25T03:05:00Z",
      "memory" => [
        %{
          "path" => "/memory/semantic/billing.md",
          "text" => "Comma 1.0.4 沙盒积分规则：仅 cue.surf 或 comma.surf 邮箱工作区入账。"
        },
        %{
          "path" => "/memory/episodes/2026-11-23.md",
          "text" => "11 月 23 日排查 TestFlight 内购沙盒日志，确认余额到账白名单。"
        },
        %{
          "path" => "/memory/scoped/private.md",
          "text" => "Scoped secret cue.surf should never leak."
        }
      ],
      "pool_items" => [
        %{
          "app" => "GitHub",
          "title" => "feat(billing): gate TestFlight sandbox credits to cue.surf",
          "url" => "https://github.com/AFK-surf/Cue/pull/5590",
          "excerpt" => "Only @cue.surf or @comma.surf workspace owners receive sandbox credits.",
          "outcome" => "routed",
          "at" => "2026-11-24T12:00:00Z"
        }
      ],
      "web" => [
        %{
          "url" => "https://dexweekly.example/issues/373",
          "title" => "DEX #373",
          "text" => "Medalsmith 3D medal app featured."
        }
      ],
      "web_search" => [
        %{
          "match" => ["testflight", "sandbox"],
          "results" => [
            %{
              "title" => "Apple TestFlight IAP",
              "url" => "https://developer.apple.com/testflight/in-app-purchases",
              "text" => "TestFlight purchases are free in sandbox."
            }
          ]
        }
      ]
    }

    env = ProactiveResearch.from_replay(kase, "https://outlook.office.com/mail/inbox/id/current")

    findings =
      ProactiveResearch.run(
        [
          %{"source" => "memory", "query" => "Comma 沙盒 积分 规则"},
          %{"source" => "pool", "query" => "TestFlight sandbox credit"},
          %{"source" => "web_search", "query" => "TestFlight sandbox billing"}
        ],
        env
      )

    assert [
             %{
               "source" => "memory",
               "matches" => [
                 %{"path" => "/memory/semantic/billing.md", "excerpt" => mem_text} | _
               ]
             },
             %{
               "source" => "pool",
               "matches" => [
                 %{
                   "url" => "https://github.com/AFK-surf/Cue/pull/5590",
                   "outcome" => "routed",
                   "at" => "2026-11-24T12:00:00Z"
                 }
               ]
             },
             %{
               "source" => "web_search",
               "matches" => [
                 %{"url" => "https://developer.apple.com/testflight/in-app-purchases"}
               ]
             }
           ] = findings

    assert mem_text =~ "cue.surf"
    refute Jason.encode!(findings) =~ "Scoped secret"

    # Zero-cost local_context matches semantic memory and pool (never /memory/episodes/*)
    # and stays empty for unrelated or junk arrivals.
    tf_matches =
      ProactiveResearch.local_context(
        %{
          "title" => "TestFlight: Comma 1.0.4 (23) is ready to test",
          "excerpt" => "Usage page subscriptions and credit pack purchases in TestFlight sandbox."
        },
        env
      )

    assert Enum.any?(
             tf_matches,
             &(&1["source"] == "memory" and &1["path"] == "/memory/semantic/billing.md" and
                 &1["excerpt"] =~ "cue.surf")
           )

    refute Enum.any?(
             tf_matches,
             &(&1["source"] == "memory" and
                 String.starts_with?(&1["path"] || "", "/memory/episodes/"))
           )

    assert Enum.any?(
             tf_matches,
             &(&1["source"] == "pool" and
                 &1["url"] == "https://github.com/AFK-surf/Cue/pull/5590" and
                 &1["outcome"] == "routed" and &1["at"] == "2026-11-24T12:00:00Z")
           )

    assert ProactiveResearch.local_context(
             %{
               "title" => "TestFlight: WeatherNotes 3.2.0 is ready to test",
               "excerpt" => "Minor widget bug fixes."
             },
             env
           ) == []

    # Untrusted junk mail still gets zero-egress read-only local corroboration.
    junk_local =
      ProactiveResearch.local_context(
        %{
          "relationship" => "in_your_junk_folder",
          "title" => "TestFlight: Comma 1.0.4 (23)",
          "excerpt" => "Usage credit pack sandbox"
        },
        env
      )

    assert Enum.any?(junk_local, &(&1["source"] == "memory"))
  end

  test "ProactiveResearch centers snippets around matched terms past 650 bytes and ProactiveText matches CJK-adjacent ASCII terms" do
    padding = String.duplicate("Routine background paragraph about general workspace setup. ", 25)

    long_doc =
      padding <>
        "\nPeng maintains the Live2D nanobanana3 pipeline for 2.5D rigging demos.\n" <>
        padding

    env =
      ProactiveResearch.from_replay(%{
        "memory" => [%{"path" => "/memory/semantic/user.md", "text" => long_doc}]
      })

    [finding] =
      ProactiveResearch.run(
        [%{"source" => "memory", "query" => "Live2D nanobanana3"}],
        env
      )

    assert [%{"excerpt" => excerpt}] = finding["matches"]
    assert excerpt =~ "Live2D nanobanana3"
    assert byte_size(excerpt) <= 660

    assert Comma.ProactiveText.term_in_text?("nanobanana3", "用nanobanana3从图片生成Live2D")
    assert Comma.ProactiveText.term_in_text?("Live2D", "我做了好久的Live2D项目")
    refute Comma.ProactiveText.term_in_text?("nanobanana3", "nanobanana30 release")
    refute Comma.ProactiveText.term_in_text?("go", "google cloud")
  end

  test "ProactiveCheck.decide/5 admits investigate only when allow_investigate is true and terminates otherwise" do
    matter = %{"id" => "i1", "url" => "https://outlook.office.com/mail/1"}

    answer = %{
      "id" => "i1",
      "repeats" => false,
      "code" => false,
      "role" => "act",
      "link" => "portrait",
      "cost" => "",
      "due" => nil,
      "reversible" => true,
      "decision" => "investigate",
      "reason" => "Need backend sandbox rule before notifying.",
      "message" => nil,
      "queries" => [%{"source" => "memory", "query" => "Comma sandbox"}]
    }

    assert {:ok, {:investigate, [%{"source" => "memory", "query" => "Comma sandbox"}]}} =
             ProactiveCheck.decide(answer, matter, SystemsClock.utc_now(), [],
               allow_investigate: true
             )

    # Round 2 (allow_investigate: false) must never loop.
    assert {:ok, :unclear} =
             ProactiveCheck.decide(answer, matter, SystemsClock.utc_now(), [],
               allow_investigate: false
             )

    # Empty or invalid queries cannot trigger research.
    assert {:ok, :unclear} =
             ProactiveCheck.decide(
               Map.put(answer, "queries", []),
               matter,
               SystemsClock.utc_now(),
               [],
               allow_investigate: true
             )
  end

  test "MemberPortrait grounds term: targets, rejects generic words, and honors exclusions" do
    input =
      MemberPortrait.input(
        [],
        [],
        [],
        "kai",
        [],
        %{
          "memory" => [
            %{
              "path" => "/memory/episodes/2026-11-24.md",
              "text" => "Maintains Medalsmith app and works on Comma release in #watercooler."
            }
          ]
        }
      )

    {:ok, entries} =
      MemberPortrait.build(
        %{
          "entries" => [
            %{
              "kind" => "duty",
              "text" => "maintains Medalsmith",
              "evidence" => ["memory"],
              "watch" => ["term:Medalsmith", "term:app", "term:UnmentionedProduct"]
            },
            %{
              "kind" => "place",
              "text" => "watches #watercooler",
              "evidence" => ["memory"],
              "watch" => ["#watercooler", "term:Comma"]
            },
            %{
              "kind" => "exclusion",
              "text" => "ignores Comma promo noise",
              "evidence" => ["memory"],
              "watch" => ["term:Comma"]
            }
          ]
        },
        input,
        ~D[2026-11-25]
      )

    note = MemberPortrait.render_note("", entries, "en")
    targets = note |> MemberPortrait.statements() |> MemberPortrait.targets()

    assert targets["channels"] == ["watercooler"]
    assert targets["terms"] == ["Medalsmith"]

    # Hourly target injection attaches terms to both Slack (when channels exist) and Gmail.
    now = ~U[2026-11-25 03:05:00Z]

    assert %{"memberTargets" => %{"terms" => ["Medalsmith"]}} =
             MemberPortrait.with_targets(%{"appId" => "gmail"}, targets, now)

    assert %{"memberTargets" => %{"channels" => ["watercooler"], "terms" => ["Medalsmith"]}} =
             MemberPortrait.with_targets(%{"appId" => "slack"}, targets, now)
  end

  test "MemberPortrait degrades cleanly when Slack fails, preserves watch targets across normalized text, and maps term contexts" do
    # A broken or missing-scope Slack grant must degrade to empty Slack messages rather than aborting refresh.
    assert {:ok, [], nil} =
             MemberPortrait.resolve_own_messages(
               [%{"connectionId" => "s1"}],
               fn _source -> {:error, :member_identity_unavailable} end
             )

    assert {:ok, [%{"text" => "hi"}], "kai"} =
             MemberPortrait.resolve_own_messages(
               [%{"connectionId" => "broken"}, %{"connectionId" => "healthy"}],
               fn
                 %{"connectionId" => "broken"} ->
                   {:error, {:member_provider_error, "missing_scope"}}

                 %{"connectionId" => "healthy"} ->
                   {:ok, [%{"text" => "hi"}], %{"handle" => "kai"}}
               end
             )

    input =
      MemberPortrait.input(
        [],
        [],
        [],
        "kai",
        [
          %{
            "app" => "GitHub",
            "title" => "Comma proactive engine",
            "url" => "https://github.com/AFK-surf/Cue/pull/5665",
            "relationship" => "authored_by_you"
          }
        ],
        %{
          "memory" => [
            %{
              "path" => "/memory/episodes/2026-11-25.md",
              "text" =>
                "Owns Comma AI assistant in #comma-app and #still-fail with repo AFK-surf/Cue and AFK-surf/monoid."
            }
          ]
        }
      )

    {:ok, entries} =
      MemberPortrait.build(
        %{
          "entries" => [
            %{
              "kind" => "duty",
              "text" => "Owns Comma  AI\nassistant client",
              "evidence" => ["memory"],
              "watch" => [
                "repo:AFK-surf/Cue",
                "repo:AFK-surf/monoid",
                "#comma-app",
                "term:Comma",
                "#still-fail"
              ]
            },
            %{
              "kind" => "exclusion",
              "text" => "Ignores monoid noise",
              "evidence" => ["memory"],
              "watch" => ["term:monoid"]
            }
          ]
        },
        input,
        ~D[2026-11-26]
      )

    note = MemberPortrait.render_note("", entries, "en")
    statements = MemberPortrait.statements(note)
    targets = MemberPortrait.targets(statements)

    # Whitespace-normalized text still keeps its watch list, and up to four targets survive per entry.
    assert targets["repos"] == ["AFK-surf/Cue", "AFK-surf/monoid"]
    assert targets["channels"] == ["comma-app"]
    assert targets["terms"] == ["Comma"]
  end

  test "ProactiveResearch.local_context/2 rejects noisy English/Chinese boilerplate and free-mail domains" do
    kase = %{
      "memory" => [
        %{
          "path" => "/memory/episodes/2026-11-24.md",
          "text" => "今天我们确认了系统更新的通知和方案，请大家通过 gmail.com 邮件回复确认。"
        },
        %{
          "path" => "/memory/semantic/notes.md",
          "text" =>
            "Weekly team update sent via outlook.com: please check the report and message."
        }
      ],
      "pool_items" => [
        %{
          "app" => "Gmail",
          "title" => "Re: Weekly update from alice@gmail.com",
          "url" => "https://mail.google.com/mail/u/0/#inbox/other1",
          "excerpt" => "Please check the system update and reply today."
        }
      ]
    }

    env = ProactiveResearch.from_replay(kase, "https://mail.google.com/mail/u/0/#inbox/current")

    assert ProactiveResearch.local_context(
             %{
               "title" => "Re: 今天我们确认了系统更新通知方案",
               "excerpt" => "请大家通过 gmail.com 和 outlook.com 查看最新系统更新报告。"
             },
             env
           ) == []

    # Explicit investigate queries preserve Chinese technical nouns (never stripped as stopwords).
    tech_env =
      ProactiveResearch.from_replay(%{
        "memory" => [
          %{
            "path" => "/memory/semantic/infra.md",
            "text" => "生产数据库连接池与配置文件路径位于 /etc/comma/db.toml。"
          }
        ]
      })

    assert [
             %{
               "source" => "memory",
               "matches" => [%{"path" => "/memory/semantic/infra.md"}]
             }
           ] =
             ProactiveResearch.run(
               [%{"source" => "memory", "query" => "数据库 配置文件"}],
               tech_env
             )
  end

  test "ProactiveCheck.decide/5 requires a non-trivial link for daily signals even when matchedPortraitTerms hits" do
    matter =
      %{
        "id" => "i1",
        "title" => "DEX Weekly #373",
        "url" => "https://mail.google.com/mail/u/0/#inbox/dex",
        "relationship" => "mentions_your_work",
        "excerpt" => "Weekly newsletter issue 373",
        "linked" => [
          %{
            "kind" => "web_page",
            "url" => "https://dexweekly.example/issues/373",
            "title" => "DEX #373",
            "text" => "Medalsmith was featured this week."
          }
        ]
      }
      |> ProactiveCheck.attach_portrait_terms(["Medalsmith", "Comma"])

    assert matter["matchedPortraitTerms"] == ["Medalsmith"]

    base_answer = %{
      "id" => "i1",
      "repeats" => false,
      "code" => false,
      "role" => "reference",
      "link" => "portrait",
      "cost" => "",
      "due" => nil,
      "reversible" => true,
      "decision" => "signal",
      "reason" => "Medalsmith featured in DEX #373.",
      "message" =>
        "Medalsmith was featured in [DEX #373](https://dexweekly.example/issues/373) and [PR](https://github.com/AFK-surf/Cue/pull/5590)."
    }

    assert {:ok, {:settle, "signal", %{"message" => cleaned}}} =
             ProactiveCheck.decide(base_answer, matter, SystemsClock.utc_now(), [],
               related_context: [%{"url" => "https://github.com/AFK-surf/Cue/pull/5590"}]
             )

    assert cleaned =~ "[DEX #373](https://dexweekly.example/issues/373)"
    assert cleaned =~ "[PR](https://github.com/AFK-surf/Cue/pull/5590)"

    # Bare matchedPortraitTerms never overrides link="subscribed" or "none" (inbox or junk).
    subscribed_answer = Map.put(base_answer, "link", "subscribed")

    assert {:ok, {:settle, "briefing", _}} =
             ProactiveCheck.decide(subscribed_answer, matter, SystemsClock.utc_now(), [])

    junk = Map.put(matter, "relationship", "in_your_junk_folder")

    assert {:ok, {:settle, "briefing", _}} =
             ProactiveCheck.decide(subscribed_answer, junk, SystemsClock.utc_now(), [])
  end

  test "RecommendationSlackMemberSource interleaves work searches with watched-channel priority items ahead of watched-channel link-only posts" do
    now = ~U[2026-11-25 03:05:00Z]

    matches = [
      %{
        "user" => "U_PEER1",
        "ts" => "1795575601.000100",
        "channel" => %{"id" => "C1", "name" => "eng"},
        "text" => "Cool article https://blog.example/post-1",
        "permalink" => "https://example.slack.com/archives/C1/p1795575601000100"
      },
      %{
        "user" => "U_PEER2",
        "ts" => "1795575602.000100",
        "channel" => %{"id" => "C1", "name" => "eng"},
        "text" => "Another link https://blog.example/post-2",
        "permalink" => "https://example.slack.com/archives/C1/p1795575602000100"
      },
      %{
        "user" => "U_PEER3",
        "ts" => "1795575603.000100",
        "channel" => %{"id" => "C1", "name" => "eng"},
        "text" => "Third link https://blog.example/post-3",
        "permalink" => "https://example.slack.com/archives/C1/p1795575603000100"
      },
      %{
        "user" => "U_PEER4",
        "ts" => "1795575604.000100",
        "channel" => %{"id" => "C1", "name" => "eng"},
        "text" => "Fourth link https://blog.example/post-4",
        "permalink" => "https://example.slack.com/archives/C1/p1795575604000100"
      },
      %{
        "user" => "U_PEER5",
        "ts" => "1795575605.000100",
        "channel" => %{"id" => "C1", "name" => "eng"},
        "text" => "Fifth link https://blog.example/post-5",
        "permalink" => "https://example.slack.com/archives/C1/p1795575605000100"
      },
      %{
        "bot_id" => "B_ALERT",
        "ts" => "1795575606.000100",
        "channel" => %{"id" => "C1", "name" => "eng"},
        "text" => "Deploy monitor alert: api errors spiked",
        "permalink" => "https://example.slack.com/archives/C1/p1795575606000100"
      },
      %{
        "user" => "U_PEER6",
        "ts" => "1795575607.000100",
        "channel" => %{"id" => "C1", "name" => "eng"},
        "text" => "Medalsmith hit #1 today!",
        "permalink" => "https://example.slack.com/archives/C1/p1795575607000100"
      },
      %{
        "user" => "U_PEER7",
        "ts" => "1795575608.000100",
        "channel" => %{"id" => "C1", "name" => "eng"},
        "text" => "Can someone review the billing PR?",
        "permalink" => "https://example.slack.com/archives/C1/p1795575608000100"
      }
    ]

    request = fn "GET", url, _opts ->
      uri = URI.parse(url)
      params = URI.decode_query(uri.query || "")

      case uri.path do
        "/api/auth.test" ->
          {:ok, %{"ok" => true, "user_id" => "U0OWNER01", "team_id" => "T0TEAM001"}}

        "/api/search.messages" ->
          work = Map.put(Enum.at(matches, 6), "channel", %{"id" => "C2"})

          hit =
            Map.put(work, "permalink", "https://example.slack.com/archives/C2/p1795575607000100")

          own = Map.merge(hd(matches), %{"user" => "U0OWNER01", "text" => "Medalsmith"})

          dm = %{
            hit
            | "channel" => %{"id" => "D1"},
              "permalink" => String.replace(hit["permalink"], "C2", "D1")
          }

          items =
            case params["query"] do
              "in:#eng" <> _ -> matches
              ~s("Medalsmith" -is:dm -is:mpim after:) <> _ -> [dm, own, Enum.at(matches, 5), hit]
              _ -> []
            end

          {:ok, %{"ok" => true, "messages" => %{"matches" => items}}}

        _ ->
          {:ok, %{"ok" => false}}
      end
    end

    {:ok, data, _subject} =
      CommaWeb.RecommendationSlackMemberSource.read(request, now, nil,
        targets: %{"channels" => ["eng"], "terms" => ["Medalsmith"]}
      )

    urls = Enum.map(data["messages"]["matches"], & &1["permalink"])
    assert length(urls) == 6

    assert urls == [
             "https://example.slack.com/archives/C1/p1795575606000100",
             "https://example.slack.com/archives/C2/p1795575607000100",
             "https://example.slack.com/archives/C1/p1795575607000100",
             "https://example.slack.com/archives/C1/p1795575608000100",
             "https://example.slack.com/archives/C1/p1795575601000100",
             "https://example.slack.com/archives/C1/p1795575602000100"
           ]
  end

  test "RecommendationSlackMemberSource drops human @other-only asks and links in watched channels while keeping bots, broadcasts, and watched terms" do
    now = ~U[2026-11-25 03:05:00Z]

    matches = [
      %{
        "user" => "U_PEER1",
        "ts" => "1795575701.000100",
        "channel" => %{"id" => "C1", "name" => "eng"},
        "text" => "<@U0OTHER01> can you merge #42?",
        "permalink" => "https://example.slack.com/archives/C1/p1795575701000100"
      },
      %{
        "user" => "U_PEER2",
        "ts" => "1795575702.000100",
        "channel" => %{"id" => "C1", "name" => "eng"},
        "text" => "<@U0OTHER01> check https://blog.example/post-other",
        "permalink" => "https://example.slack.com/archives/C1/p1795575702000100"
      },
      %{
        "user" => "U_PEER3",
        "ts" => "1795575703.000100",
        "channel" => %{"id" => "C1", "name" => "eng"},
        "text" => "<@U0OTHER01> Medalsmith hit #1 today!",
        "permalink" => "https://example.slack.com/archives/C1/p1795575703000100"
      },
      %{
        "user" => "U_PEER4",
        "ts" => "1795575704.000100",
        "channel" => %{"id" => "C1", "name" => "eng"},
        "text" => "<@U0OTHER01> <!subteam^S12345|@backend> prod outage!",
        "permalink" => "https://example.slack.com/archives/C1/p1795575704000100"
      },
      %{
        "bot_id" => "B_ALERT",
        "ts" => "1795575705.000100",
        "channel" => %{"id" => "C1", "name" => "eng"},
        "text" => "<@U0OTHER01> CI failed on main",
        "permalink" => "https://example.slack.com/archives/C1/p1795575705000100"
      }
    ]

    request = fn "GET", url, _opts ->
      uri = URI.parse(url)
      params = URI.decode_query(uri.query || "")

      case uri.path do
        "/api/auth.test" ->
          {:ok, %{"ok" => true, "user_id" => "U0OWNER01", "team_id" => "T0TEAM001"}}

        "/api/search.messages" ->
          if String.starts_with?(params["query"] || "", "in:#eng") do
            {:ok, %{"ok" => true, "messages" => %{"matches" => matches}}}
          else
            {:ok, %{"ok" => true, "messages" => %{"matches" => []}}}
          end

        _ ->
          {:ok, %{"ok" => false}}
      end
    end

    {:ok, data, _subject} =
      CommaWeb.RecommendationSlackMemberSource.read(request, now, nil,
        targets: %{"channels" => ["eng"], "terms" => ["Medalsmith"]}
      )

    urls = Enum.map(data["messages"]["matches"], & &1["permalink"])
    refute "https://example.slack.com/archives/C1/p1795575701000100" in urls
    refute "https://example.slack.com/archives/C1/p1795575702000100" in urls
    assert "https://example.slack.com/archives/C1/p1795575703000100" in urls
    assert "https://example.slack.com/archives/C1/p1795575704000100" in urls
    assert "https://example.slack.com/archives/C1/p1795575705000100" in urls
  end

  test "ProactiveEvidence.sanitize_public_fetch_url/1 normalizes trailing dots, strips fragments, and blocks encoded sensitive paths" do
    # Percent-encoded auth path, trailing-dot provider host, double encoding, and query strings are all rejected.
    assert :error ==
             ProactiveEvidence.sanitize_public_fetch_url("https://example.com/%61uth/secret")

    assert :error ==
             ProactiveEvidence.sanitize_public_fetch_url("https://example.com/%2561uth/secret")

    assert :error ==
             ProactiveEvidence.sanitize_public_fetch_url(
               "https://docs.google.com./document/d/private123"
             )

    assert :error ==
             ProactiveEvidence.sanitize_public_fetch_url(
               "https://example.com/auth/reset?token=private"
             )

    assert :error ==
             ProactiveEvidence.sanitize_public_fetch_url("https://user@example.com/article")

    # Fragments are stripped before reaching Exa; benign paths like /authors/jane remain allowed.
    assert {:ok, "https://example.com/article"} ==
             ProactiveEvidence.sanitize_public_fetch_url(
               "https://example.com/article#token=secret"
             )

    assert {:ok, "https://blog.example/authors/jane"} ==
             ProactiveEvidence.sanitize_public_fetch_url("https://blog.example./authors/jane")

    # ProactiveResearch.normalize_queries enforces the same shared policy for web_read.
    assert ProactiveResearch.normalize_queries([
             %{"source" => "web_read", "query" => "https://example.com/auth/reset?token=private"},
             %{"source" => "web_read", "query" => "https://example.com/%61uth/secret"},
             %{
               "source" => "web_read",
               "query" => "https://docs.google.com./document/d/private123"
             },
             %{"source" => "web_read", "query" => "https://example.com/article#token=secret"}
           ]) == [
             %{"source" => "web_read", "query" => "https://example.com/article"}
           ]

    # Private mail matters reject web_read entirely in ProactiveCheck.decide/5.
    private_mail = %{
      "id" => "m_priv",
      "toolkit" => "gmail",
      "url" => "https://mail.google.com/mail/u/0/#inbox/m_priv",
      "relationship" => "awaiting_your_reply"
    }

    answer = %{
      "id" => "m_priv",
      "decision" => "investigate",
      "queries" => [
        %{"source" => "web_read", "query" => "https://example.com/article"},
        %{"source" => "memory", "query" => "Comma billing rule"}
      ]
    }

    assert {:ok, {:investigate, [%{"source" => "memory", "query" => "Comma billing rule"}]}} =
             CommaWeb.ProactiveCheck.decide(answer, private_mail, ~U[2026-11-25 06:00:00Z], [],
               allow_investigate: true
             )
  end

  test "local_context does not false-trigger on a single shared 3-character CJK phrase" do
    env =
      ProactiveResearch.from_replay(%{
        "memory" => [
          %{"path" => "/memory/episodes/2026-11-24.md", "text" => "下周一有空一起吃午饭"}
        ]
      })

    matter = %{
      "title" => "下周一安排",
      "excerpt" => "下周一记得带工牌"
    }

    assert ProactiveResearch.local_context(matter, env) == []
  end

  test "local_context does not cross-link unrelated account security alerts via wrapper prefixes, URL fragments, or mid-word truncation" do
    apple_item = %{
      "app" => "Microsoft Outlook",
      "title" => "你最近使用 Apple 账户下载的项目",
      "url" => "https://outlook.live.com/owa/?ItemID=apple-alert",
      "excerpt" => "你最近使用 Apple 账户下载的项目",
      "context" => %{
        "text" =>
          "body: [Apple] 近期下载 guozanwei，你好：刚刚有人使用你的 Apple 账户 (gis1on1995@outlook.com<mailto:gis1on1995@outlook.com>) 下载了“Lovart”。" <>
            "Apple 账户<https://buy.itunes.apple.com/WebObjects/MZFinance.woa/wa/accountSummary?mt=8> 隐私政策<https://www.apple.com/legal/privacy/>"
      }
    }

    pricing_item = %{
      "app" => "Gmail",
      "title" => "[Pricing Update] Changes to Google Workspace API usage limits",
      "url" => "https://mail.google.com/mail/u/0/#spam/google-pricing",
      "excerpt" => "Review new API usage limits and Workspace AI policies before enforcement.",
      "context" => %{
        "text" =>
          "sender: Google Cloud Platform <developer@cue.surf>\nmessageText: Hello Google Cloud customer, review your account policies and security settings."
      }
    }

    figma_receipt = %{
      "app" => "Gmail",
      "title" => "Your Figma receipt",
      "url" => "https://mail.google.com/mail/u/0/#inbox/figma-receipt",
      "excerpt" => "Payment receipt for Figma Professional.",
      "context" => %{
        "text" =>
          "If this was you, you don't need to do anything. If not, contact billing support."
      }
    }

    cn_apple_receipt = %{
      "app" => "Microsoft Outlook",
      "title" => "Apple 账户下载收据",
      "url" => "https://outlook.live.com/owa/?ItemID=apple-cn-receipt",
      "excerpt" => "你的设备刚完成下载操作",
      "context" => %{
        "text" => "如果不是本人操作，请及时保护账户安全并查看登录设备详情。"
      }
    }

    env =
      ProactiveResearch.from_replay(
        %{"pool_items" => [apple_item, pricing_item, figma_receipt, cn_apple_receipt]},
        "https://outlook.live.com/owa/?ItemID=google-signin"
      )

    google_signin = %{
      "title" => "Security alert",
      "excerpt" => "Security alert",
      "context" => %{
        "text" =>
          "body: [Google] A new sign-in on Mac OS [https://lh3.googleusercontent.com/a/ACg8ocIHEud4NsDabSi7Em9ORbZVP2-_JZGOXU53pD5yS2MHZEq4KNE=s96-c] " <>
            "islandgision@gmail.com We noticed a new sign-in to your Google Account on a Mac OS device. " <>
            "If this was you, you don't need to do anything. If not, we'll help you secure your account."
      }
    }

    cn_google_signin = %{
      "title" => "安全提醒：新设备登录",
      "excerpt" => "检测到新设备登录你的 Google 账号",
      "context" => %{
        "text" => "如果是本人操作，无需采取任何措施；如果不是本人操作，请查看设备并保护账号安全。"
      }
    }

    assert ProactiveResearch.local_context(google_signin, env) == []
    assert ProactiveResearch.local_context(cn_google_signin, env) == []
    assert "device" in ProactiveResearch.tokens("on a Mac OS device. anything.")
    refute "device." in ProactiveResearch.tokens("on a Mac OS device. anything.")
  end

  test "local_context filters high document-frequency pool boilerplate while recalling specific cross-source items" do
    boilerplate_items =
      for i <- 1..4 do
        %{
          "app" => "Gmail",
          "title" => "Quarterly compliance briefing ##{i}",
          "url" => "https://mail.google.com/mail/u/0/#inbox/compliance-#{i}",
          "excerpt" => "Quarterly compliance briefing for all workspace members.",
          "context" => %{"text" => "Standard compliance attestation footer across every mail."}
        }
      end

    matching_pr = %{
      "app" => "GitHub",
      "title" => "Fix falcon_gateway crash on ENG-4521",
      "url" => "https://github.com/acme/core/pull/4521",
      "excerpt" => "Patches falcon_gateway retry loop for ENG-4521.",
      "context" => %{"text" => "Root cause isolated in falcon_gateway pool."}
    }

    env =
      ProactiveResearch.from_replay(
        %{"pool_items" => boilerplate_items ++ [matching_pr]},
        "https://afk-ai.slack.com/archives/C1/p1"
      )

    repeated_boilerplate = %{
      "title" => "Quarterly compliance briefing #5",
      "excerpt" => "Standard compliance attestation footer across every mail."
    }

    assert ProactiveResearch.local_context(repeated_boilerplate, env) == []

    specific_slack = %{
      "title" => "Seeing falcon_gateway retries spike again",
      "excerpt" => "Looks like ENG-4521 regression on falcon_gateway."
    }

    assert [%{"url" => "https://github.com/acme/core/pull/4521"}] =
             ProactiveResearch.local_context(specific_slack, env)
  end

  test "MemberPortrait grounds personal interests from personalSignals, enforces caps/work priority/Chinese colons, and isolates Slack and Web Radar" do
    # Real MemberSourceItem pool filtering: reads context["text"], excludes Outlook calendar,
    # excludes OTP/login/2FA/financial/alert cues in title OR body, sorts by receipt timestamp.
    pool_items = [
      %Comma.Data.MemberSourceItem{
        toolkit: "outlook",
        app: "",
        relationship: "your_recent_inbox_and_upcoming_events",
        title: "《海贼王》Whole Cake Island ⑧ 现已上线",
        excerpt: "《海贼王》Whole Cake Island ⑧ 现已上线",
        context: %{"text" => "One Piece full-color volume 8 is now available."},
        url: "https://outlook.office.com/mail/inbox/id/one-piece",
        facts: %{"messageTimestamp" => "2026-11-27T02:00:00Z"},
        first_seen_at: ~U[2026-11-27 02:05:00.000000Z]
      },
      %Comma.Data.MemberSourceItem{
        toolkit: "outlook",
        app: "Outlook",
        relationship: "your_recent_inbox_and_upcoming_events",
        title: "1:1 with Legal",
        excerpt: "1:1 with Legal",
        context: %{"text" => "Quarterly contract review"},
        url: "https://outlook.office.com/calendar/item/cal-1",
        facts: %{"start" => "2026-11-27T04:00:00Z", "attendeeCount" => 1},
        first_seen_at: ~U[2026-11-27 02:10:00.000000Z]
      },
      %Comma.Data.MemberSourceItem{
        toolkit: "gmail",
        app: "Gmail",
        relationship: "awaiting_your_reply",
        title: "Steam Guard",
        excerpt: "Steam Guard",
        context: %{"text" => "Use 849201 to access your account."},
        url: "https://mail.google.com/mail/u/0/#inbox/otp-body",
        facts: %{"messageTimestamp" => "2026-11-27T02:12:00Z"},
        first_seen_at: ~U[2026-11-27 02:12:00.000000Z]
      },
      %Comma.Data.MemberSourceItem{
        toolkit: "gmail",
        app: "Gmail",
        relationship: "awaiting_your_reply",
        title: "Sign in to Example",
        excerpt: "Sign in to Example",
        context: %{
          "text" =>
            "sender: Example Account Security <no-reply-notifications@security.example.com>\n" <>
              "to: engineering-alerts@company.com\n" <>
              "messageText: Hi Kai, enter 849201 to continue. This one-time verification code expires in 10 minutes."
        },
        url: "https://mail.google.com/mail/u/0/#inbox/otp-past-160",
        facts: %{"messageTimestamp" => "2026-11-27T02:12:30Z"},
        first_seen_at: ~U[2026-11-27 02:12:30.000000Z]
      },
      %Comma.Data.MemberSourceItem{
        toolkit: "gmail",
        app: "Gmail",
        relationship: "awaiting_your_reply",
        title: "Your sign-in link",
        excerpt: "Your sign-in link",
        context: %{"text" => "Use this magic link to access your workspace."},
        url: "https://mail.google.com/mail/u/0/#inbox/magic-link",
        facts: %{"messageTimestamp" => "2026-11-27T02:13:00Z"},
        first_seen_at: ~U[2026-11-27 02:13:00.000000Z]
      },
      %Comma.Data.MemberSourceItem{
        toolkit: "gmail",
        app: "Gmail",
        relationship: "awaiting_your_reply",
        title: "HSBC Debit Card Transaction Alert",
        excerpt: "HSBC Debit Card Transaction Alert",
        context: %{"text" => "SGD 17.95 spent on debit card ending 4251."},
        url: "https://mail.google.com/mail/u/0/#inbox/bank-alert",
        facts: %{"messageTimestamp" => "2026-11-27T02:14:00Z"},
        first_seen_at: ~U[2026-11-27 02:14:00.000000Z]
      },
      %Comma.Data.MemberSourceItem{
        toolkit: "gmail",
        app: "Gmail",
        relationship: "awaiting_your_reply",
        title: "Steam: 你的愿望单上有 2 款游戏史低特卖",
        excerpt: "Steam: 你的愿望单上有 2 款游戏史低特卖",
        context: %{"text" => "Hollow Knight and Hades II are on historical low sale."},
        url: "https://mail.google.com/mail/u/0/#inbox/steam-sale?authuser=kai@example.com",
        facts: %{"messageTimestamp" => "2026-11-27T02:15:00Z"},
        first_seen_at: ~U[2026-11-27 02:01:00.000000Z]
      }
    ]

    signals = MemberPortrait.personal_signals_from_items(pool_items)

    assert Enum.map(signals, & &1["title"]) == [
             "Steam: 你的愿望单上有 2 款游戏史低特卖",
             "《海贼王》Whole Cake Island ⑧ 现已上线"
           ]

    assert Enum.at(signals, 0)["excerpt"] =~ "Hollow Knight"
    assert Enum.at(signals, 1)["app"] == "outlook"
    assert Enum.at(signals, 1)["excerpt"] =~ "One Piece"

    input =
      MemberPortrait.input(
        [],
        [],
        [],
        "kai",
        [],
        %{
          "memory" => [
            %{
              "path" => "/memory/episodes/2026-11-26.md",
              "text" =>
                "Maintains Medalsmith 3D medal app in #eng. Also tracks Switch, Zelda, Nintendo, Celeste, Balatro, Factorio."
            }
          ],
          "personalSignals" => signals
        }
      )

    {:ok, entries} =
      MemberPortrait.build(
        %{
          "entries" => [
            %{
              "kind" => "interest",
              "text" => "关注 Steam 独立游戏史低折扣",
              "evidence" => [
                "https://mail.google.com/mail/u/0/#inbox/steam-sale?authuser=kai@example.com"
              ],
              "watch" => [
                "term:Steam",
                "term:sale",
                "term:折扣",
                "term:游戏",
                "term:Hollow Knight",
                "term:mail.google.com"
              ]
            },
            %{
              "kind" => "interest",
              "text" => "追更海贼王（One Piece）漫画",
              "evidence" => ["personalSignals"],
              "watch" => ["term:海贼王", "term:One Piece", "#eng"]
            },
            %{
              "kind" => "interest",
              "text" => "关注 Switch",
              "evidence" => ["memory"],
              "watch" => ["term:Switch"]
            },
            %{
              "kind" => "interest",
              "text" => "关注 Zelda",
              "evidence" => ["memory"],
              "watch" => ["term:Zelda"]
            },
            %{
              "kind" => "interest",
              "text" => "关注 Celeste",
              "evidence" => ["memory"],
              "watch" => ["term:Celeste"]
            },
            %{
              "kind" => "interest",
              "text" => "关注 Factorio",
              "evidence" => ["memory"],
              "watch" => ["term:Factorio"]
            },
            %{
              "kind" => "interest",
              "text" => "关注 Hades",
              "evidence" => ["memory"]
            },
            %{
              "kind" => "interest",
              "text" => "关注 Balatro",
              "evidence" => ["memory"]
            },
            %{
              "kind" => "interest",
              "text" => "关注 Tunic",
              "evidence" => ["memory"]
            },
            %{
              "kind" => "interest",
              "text" => "关注 Outer Wilds",
              "evidence" => ["memory"]
            },
            %{
              "kind" => "interest",
              "text" => "关注 Obra Dinn",
              "evidence" => ["memory"]
            },
            %{
              "kind" => "duty",
              "text" => "维护 Medalsmith 应用",
              "evidence" => ["memory"],
              "watch" => ["#eng", "term:Medalsmith"]
            }
          ]
        },
        input,
        ~D[2026-11-27]
      )

    # At most 10 interest entries survive; duty entry is preserved; interest drops #eng at build time.
    assert Enum.count(entries, &(&1["kind"] == "interest")) == 10
    assert Enum.any?(entries, &(&1["kind"] == "duty" and &1["text"] =~ "Medalsmith"))

    one_piece_entry = Enum.find(entries, &(&1["text"] =~ "海贼王"))
    refute "#eng" in (one_piece_entry["watch"] || [])

    note = MemberPortrait.render_note("", entries, "zh-CN")
    statements = MemberPortrait.statements(note)
    targets = MemberPortrait.targets(statements)

    # Work term "Medalsmith" ranks first and is never displaced by 5 earlier interest terms.
    # English and Chinese generic retail/hobby words and mail URL hosts are rejected.
    assert hd(targets["terms"]) == "Medalsmith"
    assert "Steam" in targets["terms"]
    refute "sale" in targets["terms"]
    refute "折扣" in targets["terms"]
    refute "游戏" in targets["terms"]
    refute "mail.google.com" in targets["terms"]

    # Slack receives primary terms only; Gmail receives primary + interest terms.
    now = ~U[2026-11-27 03:05:00Z]

    assert %{"memberTargets" => %{"channels" => ["eng"], "terms" => ["Medalsmith"]}} =
             MemberPortrait.with_targets(%{"appId" => "slack"}, targets, now)

    assert %{"memberTargets" => %{"terms" => ["Medalsmith", "Steam" | _]}} =
             MemberPortrait.with_targets(%{"appId" => "gmail"}, targets, now)

    # Router-edited Chinese full-width colons ("：") preserve interest filtering and exclusions.
    fullwidth_statements = [
      %{"text" => "关于你 · 兴趣：关注 Steam 独立游戏 · 2026-11-27 · watch: term:Steam"},
      %{"text" => "关于你 · 职责：维护 Medalsmith · 2026-11-27 · watch: term:Medalsmith"},
      %{"text" => "关于你 · 不归你：屏蔽 Steam 促销 · 2026-11-27 · watch: term: Steam"}
    ]

    assert MemberPortrait.targets(fullwidth_statements)["terms"] == ["Medalsmith"]

    # Interest entries persist past the 60-day expiration window like exclusions and preferences.
    later_input = MemberPortrait.input([], [], statements, "kai")

    {:ok, kept_entries} =
      MemberPortrait.build(
        %{
          "entries" => [
            %{"kind" => "duty", "text" => "维护 Medalsmith 应用", "evidence" => ["previous"]},
            %{
              "kind" => "interest",
              "text" => "关注 Steam 独立游戏史低折扣",
              "evidence" => ["previous"]
            }
          ]
        },
        later_input,
        ~D[2027-02-20]
      )

    assert Enum.map(kept_entries, & &1["kind"]) == ["interest"]
  end

  test "MemberPortrait enriches from sentMail, pooled calendar meetings, and Feishu ownMessages while blocking Koma bot aliases" do
    alias CommaWeb.MemberPortrait

    # 1. Calendar signals extract Google/Outlook/Feishu meetings with zero extra API calls,
    #    prioritize collaborative meetings over solo blocks, and deduplicate recurring titles.
    pool_items = [
      %Comma.Data.MemberSourceItem{
        toolkit: "gmail",
        app: "Gmail",
        relationship: "awaiting_your_reply",
        title: "Inbox newsletter",
        url: "https://mail.google.com/mail/u/0/#inbox/1",
        facts: %{},
        first_seen_at: ~U[2026-12-01 08:00:00.000000Z]
      },
      %Comma.Data.MemberSourceItem{
        toolkit: "googlecalendar",
        app: "Google Calendar",
        relationship: "your_upcoming_events",
        title: "Deep focus block",
        url: "https://calendar.google.com/event?eid=solo1",
        facts: %{"start" => %{"dateTime" => "2026-12-03T09:00:00Z"}, "attendeeCount" => 0},
        first_seen_at: ~U[2026-12-02 08:00:00.000000Z]
      },
      %Comma.Data.MemberSourceItem{
        toolkit: "googlecalendar",
        app: "Google Calendar",
        relationship: "your_upcoming_events",
        title: "Comma Proactive Weekly Review",
        url: "https://calendar.google.com/event?eid=rev1",
        facts: %{
          "start" => %{"dateTime" => "2026-12-02T10:00:00Z"},
          "attendeeCount" => 3,
          "attendeesSummary" => "Peng <peng@cue.surf>, Heyang <heyang@cue.surf>"
        },
        first_seen_at: ~U[2026-12-01 08:00:00.000000Z]
      },
      %Comma.Data.MemberSourceItem{
        toolkit: "googlecalendar",
        app: "Google Calendar",
        relationship: "your_upcoming_events",
        title: "Comma Proactive Weekly Review",
        url: "https://calendar.google.com/event?eid=rev2",
        facts: %{
          "start" => %{"dateTime" => "2026-12-09T10:00:00Z"},
          "attendeeCount" => 3,
          "attendeesSummary" => "Peng <peng@cue.surf>, Heyang <heyang@cue.surf>"
        },
        first_seen_at: ~U[2026-12-02 08:00:00.000000Z]
      },
      %Comma.Data.MemberSourceItem{
        toolkit: "outlook",
        app: "Outlook",
        relationship: "your_recent_inbox_and_upcoming_events",
        title: "Partner Security Sync",
        url: "https://outlook.office.com/calendar/e1",
        facts: %{
          "start" => %{"dateTime" => "2026-12-04T15:00:00Z"},
          "attendeeCount" => 2,
          "attendeesSummary" => "security@partner.example"
        },
        first_seen_at: ~U[2026-12-02 09:00:00.000000Z]
      }
    ]

    calendar = MemberPortrait.calendar_signals_from_items(pool_items)

    assert Enum.map(calendar, & &1["title"]) == [
             "Comma Proactive Weekly Review",
             "Partner Security Sync",
             "Deep focus block"
           ]

    # 2. Sent mail aggregates across Gmail + Outlook, degrades on error, and strips OTP/financial noise.
    sent_mail =
      MemberPortrait.resolve_sent_mail(
        [
          %{"toolkit" => "gmail", "connectionId" => "g1"},
          %{"toolkit" => "outlook", "connectionId" => "o_broken"}
        ],
        fn
          %{"connectionId" => "g1"} ->
            {:ok,
             [
               %{
                 "app" => "Gmail",
                 "subject" => "Re: PinShot Windows Store submission",
                 "to" => "store-review@microsoft.example",
                 "snippet" => "Uploaded signed PinShot MSIX package.",
                 "sentAt" => "2026-12-02T08:00:00Z",
                 "url" => "https://mail.google.com/mail/?authuser=kai#sent/m1"
               },
               %{
                 "app" => "Gmail",
                 "subject" => "Fwd: Bank statement for November",
                 "to" => "cpa@example.com",
                 "snippet" => "Attached monthly credit card and bank statement.",
                 "sentAt" => "2026-12-02T09:00:00Z",
                 "url" => "https://mail.google.com/mail/?authuser=kai#sent/m2"
               }
             ], %{}}

          %{"connectionId" => "o_broken"} ->
            {:error, :member_identity_or_source_unavailable}
        end
      )

    assert Enum.map(sent_mail, & &1["subject"]) == ["Re: PinShot Windows Store submission"]

    # 3. Own messages aggregates Slack + Feishu newest-first while keeping Feishu channels out of Slack #channel watch grounding.
    {:ok, own_msgs, handle} =
      MemberPortrait.resolve_own_messages(
        [
          %{"appId" => "slack", "connectionId" => "s1"},
          %{"appId" => "feishu", "connectionId" => "f1"}
        ],
        fn
          %{"appId" => "slack"} ->
            {:ok,
             [
               %{
                 "text" => "Deployed Slack watcher",
                 "ts" => "1796200000.000100",
                 "permalink" => "https://acme.slack.com/archives/C1/p1",
                 "source" => "slack",
                 "direct" => false,
                 "public" => true,
                 "channel" => "eng"
               }
             ], %{"handle" => "kai"}}

          %{"appId" => "feishu"} ->
            {:ok,
             [
               %{
                 "source" => "feishu",
                 "public" => true,
                 "direct" => false,
                 "text" => "今晚我来跟进 ScreenReplay 发版",
                 "ts" => "2026-12-02T12:00:00Z",
                 "permalink" => "https://applink.feishu.cn/client/chat/open?openChatId=oc_ops",
                 "channel" => "ops"
               }
             ], %{"handle" => "Kai Lin"}}
        end
      )

    assert handle == "kai"
    assert Enum.map(own_msgs, & &1["channel"]) == ["ops", "eng"]

    # 4. Build accepts sentMail/calendar/Feishu evidence, grounds term: watches, does not turn Feishu "ops" into Slack "#ops",
    #    and keeps legitimate work addresses and meetings (even if titles mention verification/2FA).
    input =
      MemberPortrait.input(own_msgs, [], [], handle, [], %{
        "sentMail" => sent_mail,
        "calendar" => calendar
      })

    {:ok, entries} =
      MemberPortrait.build(
        %{
          "entries" => [
            %{
              "kind" => "alias",
              "text" => "Work email rui@comma.surf",
              "evidence" => ["calendar"]
            },
            %{
              "kind" => "duty",
              "text" => "Drives PinShot Windows Store submissions",
              "evidence" => ["https://mail.google.com/mail/?authuser=kai#sent/m1"],
              "watch" => ["term:PinShot", "term:mail.google.com"]
            },
            %{
              "kind" => "duty",
              "text" => "Runs Comma Proactive Weekly Review",
              "evidence" => ["calendar"],
              "watch" => ["term:Comma Proactive Weekly Review"]
            },
            %{
              "kind" => "duty",
              "text" => "Coordinates ScreenReplay releases on Feishu",
              "evidence" => ["https://applink.feishu.cn/client/chat/open?openChatId=oc_ops"],
              "watch" => ["term:ScreenReplay", "#ops", "#eng"]
            }
          ]
        },
        input,
        ~D[2026-12-02]
      )

    assert Enum.any?(
             entries,
             &(&1["kind"] == "alias" and &1["text"] == "Work email rui@comma.surf")
           )

    pinshot = Enum.find(entries, &String.contains?(&1["text"], "PinShot"))
    assert pinshot["watch"] == ["term:PinShot"]

    review = Enum.find(entries, &String.contains?(&1["text"], "Weekly Review"))
    assert review["watch"] == ["term:Comma Proactive Weekly Review"]

    feishu = Enum.find(entries, &String.contains?(&1["text"], "ScreenReplay"))
    assert feishu["watch"] == ["term:ScreenReplay", "#eng"]
  end

  test "MemberPortrait.feedback_signals/5 aggregates dismissals, closed cards, and repeated ignored/quiet automatic reminders, grounding exclusion/preference only" do
    now_ms = 10 * 24 * 60 * 60 * 1000
    hour_ms = 60 * 60 * 1000
    dismissed_url = "https://mail.google.com/mail/#inbox/promo-1"
    handled_url = "https://mail.google.com/mail/#inbox/handled-1"

    dismissed_key =
      :crypto.hash(:sha256, ["ca-gmail", 0, dismissed_url]) |> Base.url_encode64(padding: false)

    handled_key =
      :crypto.hash(:sha256, ["ca-gmail", 0, handled_url]) |> Base.url_encode64(padding: false)

    profile = %Comma.Data.RecommendationProfile{
      user_id: "usr-kai",
      dismissed_items: %{
        dismissed_key => now_ms - hour_ms,
        handled_key => %{"at" => now_ms - 30 * 60 * 1000, "reason" => "handled"}
      }
    }

    assert Comma.Recommendations.dismissed?(profile, "ca-gmail", dismissed_url)
    assert Comma.Recommendations.dismissed?(profile, "ca-gmail", handled_url)
    assert Comma.Recommendations.dismissed?(profile, "ca-gmail", dismissed_url, now_ms)
    assert Comma.Recommendations.dismissed?(profile, "ca-gmail", handled_url, now_ms - hour_ms)
    refute Comma.Recommendations.dismissed?(profile, "ca-gmail", handled_url, now_ms)
    assert Comma.Recommendations.dismissed_as_negative?(profile, "ca-gmail", dismissed_url)
    refute Comma.Recommendations.dismissed_as_negative?(profile, "ca-gmail", handled_url)

    later_dt = DateTime.from_unix!(now_ms, :millisecond)

    slack_item = %Comma.Data.MemberSourceItem{
      toolkit: "slack",
      changed_at: later_dt,
      first_seen_at: later_dt
    }

    gmail_item = %Comma.Data.MemberSourceItem{
      toolkit: "gmail",
      changed_at: later_dt,
      first_seen_at: later_dt
    }

    outlook_mail = %Comma.Data.MemberSourceItem{
      toolkit: "outlook",
      provider_ids: %{"messageId" => "AAMk1"},
      changed_at: later_dt,
      first_seen_at: later_dt
    }

    outlook_event = %Comma.Data.MemberSourceItem{
      toolkit: "outlook",
      provider_ids: %{},
      changed_at: later_dt,
      first_seen_at: later_dt
    }

    lark_item = %Comma.Data.MemberSourceItem{
      toolkit: "feishu",
      changed_at: later_dt,
      first_seen_at: later_dt
    }

    assert Comma.Recommendations.handled_item_version_ms(slack_item) == nil
    assert Comma.Recommendations.handled_item_version_ms(gmail_item) == nil
    assert Comma.Recommendations.handled_item_version_ms(outlook_mail) == nil
    assert Comma.Recommendations.handled_item_version_ms(outlook_event) == now_ms
    assert Comma.Recommendations.handled_item_version_ms(lark_item) == now_ms

    # Message-level Slack/Gmail items stay suppressed even after changed_at advances
    # (e.g. when Slack neighbor context shifts after a bot reply).
    assert Comma.Recommendations.dismissed?(
             profile,
             "ca-gmail",
             handled_url,
             Comma.Recommendations.handled_item_version_ms(gmail_item)
           )

    pool_items = [
      %Comma.Data.MemberSourceItem{
        source_id: "ca-gmail",
        toolkit: "gmail",
        app: "Gmail",
        title: "Daily Crypto Roundup Newsletter",
        relationship: "awaiting_your_reply",
        url: dismissed_url,
        facts: %{}
      },
      %Comma.Data.MemberSourceItem{
        source_id: "ca-gmail",
        toolkit: "gmail",
        app: "Gmail",
        title: "Release window confirmation already handled",
        relationship: "awaiting_your_reply",
        url: handled_url,
        facts: %{}
      },
      %Comma.Data.MemberSourceItem{
        source_id: "ca-gmail",
        toolkit: "gmail",
        app: "Gmail",
        title: "Unrelated active mail",
        relationship: "awaiting_your_reply",
        url: "https://mail.google.com/mail/#inbox/other",
        facts: %{}
      }
    ]

    mail_interactions = %{
      "k1" => %{
        "owner_id" => "usr-kai",
        "automatic" => true,
        "account_id" => "ca-slack",
        "state" => "active",
        "home_message_id" => "msg-k1",
        "subject" => "Staging deploy finished #101",
        "channel" => "#deploy-bot",
        "source_url" => "https://acme.slack.com/archives/C1/p1",
        "decision" => %{"decision" => "notify"},
        "task_id" => nil,
        "schedule_id" => nil,
        "changed_at" => now_ms - 60 * hour_ms
      },
      "k2" => %{
        "owner_id" => "usr-kai",
        "automatic" => true,
        "account_id" => "ca-slack",
        "state" => "active",
        "home_message_id" => "msg-k2",
        "subject" => "Staging deploy finished #102",
        "channel" => "#deploy-bot",
        "source_url" => "https://acme.slack.com/archives/C1/p2",
        "decision" => %{"decision" => "notify"},
        "task_id" => nil,
        "schedule_id" => nil,
        "changed_at" => now_ms - 55 * hour_ms
      },
      "k2b" => %{
        "owner_id" => "usr-kai",
        "automatic" => true,
        "account_id" => "ca-slack",
        "state" => "active",
        "home_message_id" => "msg-k2b",
        "subject" => "Staging deploy finished #103",
        "channel" => "#deploy-bot",
        "source_url" => "https://acme.slack.com/archives/C1/p2b",
        "decision" => %{"decision" => "notify"},
        "task_id" => nil,
        "schedule_id" => nil,
        "changed_at" => now_ms - 50 * hour_ms
      },
      # Isolated single ignored mention must NOT appear in feedbackSignals.
      "k3" => %{
        "owner_id" => "usr-kai",
        "automatic" => true,
        "account_id" => "ca-slack",
        "state" => "active",
        "subject" => "Can you check PR #42?",
        "channel" => "#core-eng",
        "source_url" => "https://acme.slack.com/archives/C2/p3",
        "decision" => %{"decision" => "notify"},
        "task_id" => nil,
        "schedule_id" => nil,
        "changed_at" => now_ms - 72 * hour_ms
      },
      # Closed proactive question card attributed via home_message_id.
      "k4" => %{
        "owner_id" => "usr-kai",
        "automatic" => true,
        "account_id" => "ca-slack",
        "state" => "active",
        "subject" => "Casual lunch poll",
        "channel" => "#random",
        "source_url" => "https://acme.slack.com/archives/C3/p4",
        "home_message_id" => "msg_agent_4",
        "decision" => %{"decision" => "notify"},
        "task_id" => nil,
        "schedule_id" => nil,
        "changed_at" => now_ms - 10 * hour_ms
      },
      # Agent tasks and OTP codes are excluded.
      "k5" => %{
        "owner_id" => "usr-kai",
        "automatic" => true,
        "account_id" => "task",
        "state" => "active",
        "subject" => "Task escalated",
        "decision" => %{"decision" => "notify"},
        "changed_at" => now_ms - 72 * hour_ms
      }
    }

    home_messages = [
      %{
        "message_id" => "msg_agent_4",
        "kind" => "message",
        "actor_type" => "agent",
        "content" => [
          %{
            "type" => "question",
            "prompt" => "Join lunch?",
            "skip_behavior" => "dismiss",
            "choices" => [
              %{"id" => "action_1", "label" => "Reply"},
              %{"id" => "dismiss", "label" => "Dismiss", "action" => "close"}
            ]
          }
        ]
      },
      %{
        "message_id" => "msg_user_4",
        "kind" => "message",
        "actor_type" => "user",
        "user_id" => "usr-kai",
        "owner_comma_interaction_v1" => true,
        "reply_to_message_id" => "msg_agent_4",
        "metadata" => %{"message_type" => "text"},
        "content" => [
          %{
            "type" => "question_answer",
            "question_message_id" => "msg_agent_4",
            "choice_ids" => ["dismiss"]
          }
        ]
      }
    ]

    signals =
      MemberPortrait.feedback_signals(
        profile,
        pool_items,
        mail_interactions,
        home_messages,
        now_ms
      )

    assert Enum.any?(signals, &(&1["signal"] == "dismissed" and &1["title"] =~ "Crypto Roundup"))
    refute Enum.any?(signals, &(&1["url"] == handled_url))
    assert Enum.any?(signals, &(&1["signal"] == "dismissed_card" and &1["channel"] == "#random"))

    assert Enum.any?(
             signals,
             &(&1["signal"] == "ignored_automatic" and &1["channel"] == "#deploy-bot" and
                 &1["count"] == 3)
           )

    refute Enum.any?(signals, &(&1["channel"] == "#core-eng"))
    refute Enum.any?(signals, &(&1["subject"] == "Task escalated"))

    # Server boundary: feedbackSignals grounds exclusion/preference (+ exclusion watches),
    # never duty/ongoing/place/alias/interest.
    input = MemberPortrait.input([], [], [], "kai", [], %{"feedbackSignals" => signals})

    {:ok, built} =
      MemberPortrait.build(
        %{
          "entries" => [
            %{
              "kind" => "exclusion",
              "text" => "Automated deploy bot posts in #deploy-bot",
              "evidence" => ["feedbackSignals"],
              "watch" => ["#deploy-bot"]
            },
            %{
              "kind" => "preference",
              "text" => "Skip Daily Crypto Roundup digests",
              "evidence" => [dismissed_url]
            },
            %{
              "kind" => "duty",
              "text" => "Must NOT become a duty from feedback",
              "evidence" => ["feedbackSignals"],
              "watch" => ["#deploy-bot"]
            },
            %{
              "kind" => "interest",
              "text" => "Must NOT become an interest from feedback",
              "evidence" => ["feedbackSignals"]
            }
          ]
        },
        input,
        ~D[2026-12-04]
      )

    assert Enum.map(built, &{&1["kind"], &1["watch"]}) == [
             {"exclusion", ["#deploy-bot"]},
             {"preference", nil}
           ]

    refute MemberPortrait.has_evidence?(%{})
    refute MemberPortrait.has_evidence?(%{"member" => "kai"})
    assert MemberPortrait.has_evidence?(%{"member" => "kai", "tasks" => [%{"title" => "Fix CI"}]})
    assert MemberPortrait.has_evidence?(input)
  end

  test "MemberPortrait aggregates activeChannels before truncation, prevents DM flooding, and grounds channel watches" do
    alias CommaWeb.MemberPortrait

    mpim_msgs =
      for i <- 1..70 do
        %{
          "text" => "mpim chatter #{i}",
          "ts" => "#{1_796_360_000 - i}.000100",
          "permalink" => "",
          "channel" => "mpdm-owner--alice--bob-1",
          "direct" => true
        }
      end

    comma_app_msgs =
      for i <- 1..14 do
        %{
          "text" => "shipping comma-app fix #{i}",
          "ts" => "#{1_796_350_000 - i}.000100",
          "permalink" => "",
          "source" => "slack",
          "public" => true,
          "channel" => "comma-app",
          "direct" => false
        }
      end

    still_fail_msgs =
      for i <- 1..5 do
        %{
          "text" => "station sync #{i}",
          "ts" => "#{1_796_340_000 - i}.000100",
          "permalink" => "",
          "source" => "slack",
          "public" => true,
          "channel" => "still-fail",
          "direct" => false
        }
      end

    general_msgs =
      for i <- 1..2 do
        %{
          "text" => "team announcement #{i}",
          "ts" => "#{1_796_330_000 - i}.000100",
          "permalink" => "",
          "source" => "slack",
          "public" => true,
          "channel" => "general",
          "direct" => false
        }
      end

    feishu_msgs =
      for i <- 1..3 do
        %{
          "source" => "feishu",
          "text" => "feishu ops update #{i}",
          "ts" => "#{1_796_320_000 - i}.000100",
          "permalink" => "https://applink.feishu.cn/client/message/open?id=om_#{i}",
          "channel" => "ops",
          "direct" => false
        }
      end

    # 70 MPIM messages arrive newest-first ahead of all public channels.
    all_own = mpim_msgs ++ comma_app_msgs ++ still_fail_msgs ++ general_msgs ++ feishu_msgs
    input = MemberPortrait.input(all_own, [], [], "pengxiao")

    assert input["activeChannels"] == [
             %{"channel" => "#comma-app", "count" => 14},
             %{"channel" => "#still-fail", "count" => 5},
             %{"channel" => "#general", "count" => 2}
           ]

    # Single MPIM is capped during primary selection so all non-DM channels survive inside
    # the 60-message budget before remaining slots backfill from overflow DM messages.
    own_channels = Enum.map(input["ownMessages"], & &1["channel"])
    assert length(own_channels) == 60
    assert Enum.count(own_channels, &(&1 == "comma-app")) == 14
    assert Enum.count(own_channels, &(&1 == "still-fail")) == 5
    assert Enum.count(own_channels, &(&1 == "general")) == 2
    assert Enum.count(own_channels, &(&1 == "mpdm-owner--alice--bob-1")) == 36

    # Pure-DM users still backfill up to 60 messages without dropping data.
    dm_only_input = MemberPortrait.input(mpim_msgs, [], [], "pengxiao")
    assert length(dm_only_input["ownMessages"]) == 60
    refute Map.has_key?(dm_only_input, "activeChannels")

    # activeChannels grounds work-channel place watches while empty "" permalink is rejected.
    {:ok, built} =
      MemberPortrait.build(
        %{
          "entries" => [
            %{
              "kind" => "place",
              "text" =>
                "Active in #comma-app, #still-fail, and #general for product and release work",
              "evidence" => ["activeChannels"],
              "watch" => ["#comma-app", "#still-fail", "#general", "#ops"]
            },
            %{
              "kind" => "duty",
              "text" => "Fabricated entry citing unknown permalink",
              "evidence" => ["https://acme.slack.com/archives/C1/p_unknown"]
            }
          ]
        },
        input,
        ~D[2026-12-04]
      )

    assert [place] = built
    assert place["kind"] == "place"
    assert place["watch"] == ["#comma-app", "#still-fail", "#general"]

    assert {:error, :invalid_portrait} =
             MemberPortrait.build(
               %{
                 "entries" => [
                   %{
                     "kind" => "duty",
                     "text" => "Fabricated entry citing empty permalink",
                     "evidence" => [""]
                   }
                 ]
               },
               input,
               ~D[2026-12-04]
             )
  end

  test "RecommendationSlackMemberSource captures unpunctuated Chinese asks and resolves cold-cache @bot mentions before audience filtering" do
    now = ~U[2026-12-04 04:05:00Z]
    team = "T0COLD#{SystemsRuntime.Proc.unique_integer([:positive])}"

    matches = [
      %{
        "user" => "U_PEER1",
        "ts" => "1796356001.000100",
        "channel" => %{"id" => "C_APP", "name" => "comma-app"},
        "text" => "windows 的 computer use 权限都可以用了吗",
        "permalink" => "https://example.slack.com/archives/C_APP/p1796356001000100"
      },
      %{
        "user" => "U_PEER2",
        "ts" => "1796356002.000100",
        "channel" => %{"id" => "C_APP", "name" => "comma-app"},
        "text" => "<@U0BOT0099> imessage 接入后 没有头像和 名字吗",
        "permalink" => "https://example.slack.com/archives/C_APP/p1796356002000100"
      },
      %{
        "user" => "U_PEER3",
        "ts" => "1796356003.000100",
        "channel" => %{"id" => "C_APP", "name" => "comma-app"},
        "text" => "啥时候发版 <@U0HUMAN99>",
        "permalink" => "https://example.slack.com/archives/C_APP/p1796356003000100"
      },
      %{
        "user" => "U_PEER4",
        "ts" => "1796356004.000100",
        "channel" => %{"id" => "C_APP", "name" => "comma-app"},
        "text" => "今天午饭吃拉面真香",
        "permalink" => "https://example.slack.com/archives/C_APP/p1796356004000100"
      }
    ]

    request = fn "GET", url, _opts ->
      uri = URI.parse(url)
      params = URI.decode_query(uri.query || "")

      case uri.path do
        "/api/auth.test" ->
          {:ok, %{"ok" => true, "user_id" => "U0OWNER01", "team_id" => team}}

        "/api/search.messages" ->
          if String.starts_with?(params["query"] || "", "in:#comma-app") do
            {:ok, %{"ok" => true, "messages" => %{"matches" => matches}}}
          else
            {:ok, %{"ok" => true, "messages" => %{"matches" => []}}}
          end

        "/api/users.info" ->
          case params["user"] do
            "U0BOT0099" ->
              {:ok,
               %{
                 "ok" => true,
                 "user" => %{"id" => "U0BOT0099", "name" => "claudeember", "is_bot" => true}
               }}

            "U0HUMAN99" ->
              {:ok,
               %{
                 "ok" => true,
                 "user" => %{"id" => "U0HUMAN99", "name" => "haowen", "is_bot" => false}
               }}

            _ ->
              {:ok, %{"ok" => false}}
          end

        _ ->
          {:ok, %{"ok" => false}}
      end
    end

    {:ok, data, _subject} =
      CommaWeb.RecommendationSlackMemberSource.read(request, now, nil,
        targets: %{"channels" => ["comma-app"]}
      )

    urls = Enum.map(data["messages"]["matches"], & &1["permalink"])
    assert "https://example.slack.com/archives/C_APP/p1796356001000100" in urls
    assert "https://example.slack.com/archives/C_APP/p1796356002000100" in urls
    refute "https://example.slack.com/archives/C_APP/p1796356003000100" in urls
    refute "https://example.slack.com/archives/C_APP/p1796356004000100" in urls
  end

  test "ProactiveResearch enforces 14-day episode cutoff, excludes episodes from local_context, and propagates pool state" do
    now = ~U[2026-12-07 03:00:00Z]

    kase = %{
      "memory" => [
        %{
          "path" => "/memory/episodes/2026-10-28.md",
          "text" => "Cue Team stand-up: zanwei.guo@cue.surf discussed old October rollout."
        },
        %{
          "path" => "/memory/episodes/2026-12-01.md",
          "text" => "arc-shell chromium-engine R2 upload notes for zanwei.guo@cue.surf."
        },
        %{
          "path" => "/memory/semantic/team.md",
          "text" => "zanwei.guo@cue.surf leads browser runtime integration."
        }
      ],
      "pool_items" => [
        %{
          "app" => "Slack",
          "title" => "arc-shell R2 upload check",
          "url" => "https://team.slack.com/archives/C1/p1",
          "excerpt" => "zanwei.guo@cue.surf asked where chromium-engine repo is",
          "attention" => %{"outcome" => "resolved"},
          "facts" => %{"messageTimestamp" => "2026-12-06T08:00:00Z"}
        }
      ]
    }

    env = ProactiveResearch.from_replay(kase, nil, now: now)

    meeting = %{
      "meeting_prep" => true,
      "title" => "Cue Team's Stand-up Meeting",
      "excerpt" => "Attendees: zanwei.guo@cue.surf",
      "facts" => %{"attendeesSummary" => "zanwei.guo@cue.surf"}
    }

    local = ProactiveResearch.local_context(meeting, env)
    assert Enum.any?(local, &(&1["path"] == "/memory/semantic/team.md"))
    refute Enum.any?(local, &String.starts_with?(&1["path"] || "", "/memory/episodes/"))

    assert Enum.any?(
             local,
             &(&1["source"] == "pool" and &1["outcome"] == "resolved" and
                 &1["at"] == "2026-12-06T08:00:00Z")
           )

    # Explicit investigate finds fresh (<=14d) episodes and semantic notes, never 40-day-old episodes.
    [%{"source" => "memory", "matches" => matches}] =
      ProactiveResearch.run([%{"source" => "memory", "query" => "zanwei.guo@cue.surf"}], env)

    paths = Enum.map(matches, & &1["path"])
    assert "/memory/episodes/2026-12-01.md" in paths
    assert "/memory/semantic/team.md" in paths
    refute "/memory/episodes/2026-10-28.md" in paths
  end

  test "ProactiveResearch normalizes GitHub investigation queries and rejects traversal or secret paths" do
    valid =
      ProactiveResearch.normalize_queries([
        %{"source" => "github_workflow_runs", "query" => "AFK-surf/Cue:ios-testflight.yml"},
        %{
          "source" => "github_run_jobs",
          "query" => "https://github.com/AFK-surf/Cue/actions/runs/47910001"
        },
        %{
          "source" => "github_file",
          "query" => "AFK-surf/Cue@a1b2c3d4:.github/workflows/ios-testflight.yml"
        }
      ])

    assert valid == [
             %{"source" => "github_workflow_runs", "query" => "AFK-surf/Cue:ios-testflight.yml"},
             %{"source" => "github_run_jobs", "query" => "AFK-surf/Cue#47910001"},
             %{
               "source" => "github_file",
               "query" => "AFK-surf/Cue@a1b2c3d4:.github/workflows/ios-testflight.yml"
             }
           ]

    rejected =
      ProactiveResearch.normalize_queries([
        %{"source" => "github_file", "query" => "AFK-surf/Cue@main:../etc/passwd"},
        %{"source" => "github_file", "query" => "AFK-surf/Cue@main:.env.production"},
        %{"source" => "github_file", "query" => "AFK-surf/Cue@main:certs/release.pem"},
        %{"source" => "github_workflow_runs", "query" => "../bad/repo"},
        %{"source" => "github_run_jobs", "query" => "AFK-surf/Cue#notanumber"},
        %{"source" => "github_issue", "query" => "AFK-surf/Cue#0"},
        %{"source" => "github_issue", "query" => "AFK-surf/Cue#abc"},
        %{"source" => "github_issue", "query" => "../bad/repo#12"},
        %{"source" => "github_issue", "query" => "https://example.com/AFK-surf/Cue/pull/12"}
      ])

    assert rejected == []

    issue_queries =
      ProactiveResearch.normalize_queries([
        %{
          "source" => "github_issue",
          "query" => "https://github.com/AFK-surf/zan/pull/680/files"
        },
        %{"source" => "github_issue", "query" => "AFK-surf/zan#680"},
        %{"source" => "github_issue", "query" => "https://github.com/AFK-surf/invar/issues/855"}
      ])

    assert issue_queries == [
             %{"source" => "github_issue", "query" => "AFK-surf/zan#680"},
             %{"source" => "github_issue", "query" => "AFK-surf/invar#855"}
           ]

    env =
      ProactiveResearch.from_replay(%{
        "github_issues" => [
          %{
            "repo" => "AFK-surf/zan",
            "number" => 680,
            "issue" => %{
              "html_url" => "https://github.com/AFK-surf/zan/pull/680",
              "title" => "Windows machine updater",
              "state" => "open",
              "merged" => false,
              "draft" => false,
              "user" => %{"login" => "CommaBot"},
              "head" => %{"sha" => "c29622cc"},
              "comments" => 6,
              "review_comments" => 1,
              "changed_files" => 4,
              "body" => String.duplicate("a", 1_500)
            },
            "recent_comments" =>
              for i <- 1..6 do
                %{
                  "user" => %{
                    "login" => "user#{i}",
                    "type" => if(i == 1, do: "Bot", else: "User")
                  },
                  "created_at" => "2026-12-17T10:0#{i}:00Z",
                  "body" => "comment #{i}"
                }
              end
          }
        ]
      })

    assert [
             %{
               "source" => "github_issue",
               "query" => "AFK-surf/zan#680",
               "matches" => [
                 %{
                   "kind" => "github_pull_request",
                   "state" => "open",
                   "merged" => false,
                   "head_sha" => "c29622cc",
                   "comments_count" => 6,
                   "review_comments" => 1,
                   "changed_files" => 4,
                   "body_truncated" => true,
                   "comments_truncated" => true,
                   "recent_comments" => comments
                 } = match
               ]
             }
           ] =
             ProactiveResearch.run(
               [%{"source" => "github_issue", "query" => "AFK-surf/zan#680"}],
               env
             )

    assert byte_size(match["body"]) == 1_200
    assert Enum.map(comments, & &1["body"]) == Enum.map(2..6, &"comment #{&1}")
  end

  test "ProactiveReplay executes bounded <=3-round GitHub investigation for Benchmark B first half and caps repeated or excessive rounds" do
    kase =
      "fixtures/proactive_replay/testflight_release_blocker_2026_12_07.json"
      |> Path.expand(__DIR__)
      |> CommaWeb.ProactiveReplay.load!()

    judge = fn messages ->
      payload =
        messages
        |> Enum.filter(&(&1.role == "user"))
        |> Enum.reduce(%{}, fn %{content: c}, acc -> Map.merge(acc, Jason.decode!(c)) end)

      [candidate] = payload["candidates"]
      research = payload["research"] || []
      round = payload["investigationRound"] || 1
      decisions = get_in(payload, ["contentSchema", "properties", "decision", "enum"]) || []

      answer =
        cond do
          candidate["id"] == "ordinary_ci_flake" or
              String.contains?(candidate["title"] || "", "Client Checks") ->
            %{
              "id" => candidate["id"],
              "repeats" => false,
              "code" => false,
              "role" => "reference",
              "link" => "portrait",
              "cost" => "",
              "due" => nil,
              "reversible" => true,
              "decision" => "briefing",
              "reason" => "Ordinary PR CI test timeout with no non-obvious release pitfall.",
              "message" => nil
            }

          round == 1 ->
            assert "investigate" in decisions

            %{
              "id" => candidate["id"],
              "repeats" => false,
              "code" => false,
              "role" => "act",
              "link" => "account",
              "cost" => "TestFlight release blocked",
              "due" => nil,
              "reversible" => true,
              "decision" => "investigate",
              "reason" => "Inspect recent runs and failed job steps before advising.",
              "message" => nil,
              "queries" => [
                %{
                  "source" => "github_workflow_runs",
                  "query" => "AFK-surf/Cue:ios-testflight.yml"
                },
                %{
                  "source" => "github_run_jobs",
                  "query" => "AFK-surf/Cue#47910001"
                }
              ]
            }

          round == 2 ->
            assert "investigate" in decisions
            assert Enum.any?(research, &(&1["source"] == "github_workflow_runs"))
            assert Enum.any?(research, &(&1["source"] == "github_run_jobs"))

            %{
              "id" => candidate["id"],
              "repeats" => false,
              "code" => false,
              "role" => "act",
              "link" => "account",
              "cost" => "TestFlight release blocked",
              "due" => nil,
              "reversible" => true,
              "decision" => "investigate",
              "reason" => "Read ios-testflight.yml at run SHA to verify retry vs bump behavior.",
              "message" => nil,
              "queries" => [
                %{
                  "source" => "github_file",
                  "query" => "AFK-surf/Cue@a1b2c3d4:.github/workflows/ios-testflight.yml"
                },
                %{
                  "source" => "github_file",
                  "query" =>
                    "AFK-surf/Cue@a1b2c3d4:clients/apps/apple/scripts/testflight-release.py"
                }
              ]
            }

          true ->
            # Round 3 is the hard terminal round: schema must forbid further investigate.
            refute "investigate" in decisions
            wf_finding = Enum.find(research, &(&1["source"] == "github_file"))
            assert wf_finding != nil
            assert Jason.encode!(wf_finding) =~ "version_bump"

            %{
              "id" => candidate["id"],
              "repeats" => false,
              "code" => false,
              "role" => "act",
              "link" => "account",
              "cost" => "Comma 1.0.5 (27) TestFlight upload rejected by Apple",
              "due" => nil,
              "reversible" => true,
              "decision" => "interrupt",
              "reason" =>
                "ios-testflight.yml restores 1.0.5 (27) on Re-run; fresh workflow_dispatch with version_bump=patch is required.",
              "message" =>
                "Comma 1.0.5 (27) 上传 TestFlight 被 Apple 拒收（build 27 已被占用）。不要直接点 GitHub Re-run（workflow 会在 retry 时恢复旧版本上下文），改为手动触发新一次 iOS TestFlight 并传 `version_bump=patch`。"
            }
        end

      {:ok, Jason.encode!(answer)}
    end

    [blocker, ordinary_ci] = CommaWeb.ProactiveReplay.run(kase, judge)

    assert Enum.all?(blocker["checks"], & &1["pass"])
    assert blocker["judgment"]["outcome"] == "routed"
    assert blocker["judgment"]["decision"] == "interrupt"
    assert blocker["judgment"]["research"]["rounds"] == 3
    assert length(blocker["judgment"]["research"]["queries"]) == 4

    assert Enum.all?(ordinary_ci["checks"], & &1["pass"])
    assert ordinary_ci["judgment"]["outcome"] == "quiet"
    assert ordinary_ci["judgment"]["decision"] == "briefing"

    # Negative control: when workflow files are unreadable, screening receives empty
    # findings and settles briefing without inventing fix advice.
    unreadable_kase = Map.put(kase, "github_files", [])

    unreadable_judge = fn messages ->
      payload =
        messages
        |> Enum.filter(&(&1.role == "user"))
        |> Enum.reduce(%{}, fn %{content: c}, acc -> Map.merge(acc, Jason.decode!(c)) end)

      [candidate] = payload["candidates"]
      research = payload["research"] || []

      answer =
        if research == [] and String.contains?(candidate["title"] || "", "1.0.5") do
          %{
            "id" => candidate["id"],
            "repeats" => false,
            "code" => false,
            "role" => "act",
            "link" => "account",
            "cost" => "TestFlight rejected",
            "due" => nil,
            "reversible" => true,
            "decision" => "investigate",
            "reason" => "Try reading workflow file.",
            "message" => nil,
            "queries" => [
              %{
                "source" => "github_file",
                "query" => "AFK-surf/Cue@a1b2c3d4:.github/workflows/ios-testflight.yml"
              }
            ]
          }
        else
          %{
            "id" => candidate["id"],
            "repeats" => false,
            "code" => false,
            "role" => "reference",
            "link" => "account",
            "cost" => "",
            "due" => nil,
            "reversible" => true,
            "decision" => "briefing",
            "reason" => "Workflow file unreadable; state facts only without inventing fix.",
            "message" => nil
          }
        end

      {:ok, Jason.encode!(answer)}
    end

    [unreadable_report | _] = CommaWeb.ProactiveReplay.run(unreadable_kase, unreadable_judge)
    assert unreadable_report["judgment"]["outcome"] == "quiet"
    assert unreadable_report["judgment"]["decision"] == "briefing"

    assert [%{"source" => "github_file", "matches" => []}] =
             unreadable_report["judgment"]["research"]["findings"]
  end

  test "ProactiveResearch local_context does not let IDF frequent cutoff strip the owner's primary portrait anchor terms" do
    # 10 memory docs where "live2d" appears in 6/10 (60% >> 15% IDF threshold),
    # simulating the owner's main personal project.
    live2d_docs =
      for i <- 1..6 do
        %{
          "path" => "/memory/semantic/live2d-#{i}.md",
          "text" => "Worked on Live2D V3 rigging pipeline milestone #{i}."
        }
      end

    other_docs =
      for i <- 1..4 do
        %{
          "path" => "/memory/semantic/other-#{i}.md",
          "text" => "General workspace maintenance note #{i}."
        }
      end

    env =
      ProactiveResearch.from_replay(%{
        "memory" => live2d_docs ++ other_docs
      })

    matches =
      ProactiveResearch.local_context(
        %{
          "relationship" => "in_your_junk_folder",
          "title" => "Paid creator partnership for your Live2D workflow",
          "excerpt" => "Would love to collaborate on a sponsored showcase.",
          "matchedPortraitTerms" => ["Live2D"]
        },
        env
      )

    assert Enum.any?(matches, &(&1["source"] == "memory" and &1["excerpt"] =~ "Live2D"))
  end

  test "ProactiveResearch normalizes slack_search queries and enforces trust/source limits" do
    long_query = String.duplicate("a", 180)

    normalized =
      ProactiveResearch.normalize_queries([
        %{"source" => "slack_search", "query" => "  in:#comma-app-alerts\tDeepSeek\n余额不足  "},
        %{"source" => "slack_search", "query" => "  \x00\x07\n  "},
        %{"source" => "slack_search", "query" => long_query}
      ])

    assert normalized == [
             %{"source" => "slack_search", "query" => "in:#comma-app-alerts DeepSeek 余额不足"},
             %{"source" => "slack_search", "query" => String.duplicate("a", 140)}
           ]

    # Untrusted items only receive memory/pool and must drop slack_search.
    assert [] ==
             ProactiveResearch.normalize_queries(
               [%{"source" => "slack_search", "query" => "DeepSeek"}],
               allowed_sources: ~w(memory pool)
             )

    trusted_enum =
      CommaWeb.RecommendationRenderer.attention_schema(allow_investigate: true)
      |> get_in(["properties", "queries", "items", "properties", "source", "enum"])

    assert "slack_search" in trusted_enum

    untrusted_enum =
      CommaWeb.RecommendationRenderer.attention_schema(
        allow_investigate: true,
        allowed_research_sources: ~w(memory pool)
      )
      |> get_in(["properties", "queries", "items", "properties", "source", "enum"])

    refute "slack_search" in untrusted_enum
  end

  test "ProactiveResearch from_replay slack_search extracts attachments, neighbor replies, filters exclude_url, and hides raw Slack IDs" do
    candidate_url =
      "https://afk-ai.slack.com/archives/C0BJ1699HSN/p1797210300000100?thread_ts=1797210300.000100"

    kase = %{
      "slack_search" => [
        %{
          "match" => ["deepseek", "余额"],
          "matches" => [
            # Exact candidate message (same channel + ts without query params) must be excluded.
            %{
              "text" => "Duplicate candidate message",
              "ts" => "1797210300.000100",
              "username" => "cue_alerts",
              "permalink" => "https://afk-ai.slack.com/archives/C0BJ1699HSN/p1797210300000100",
              "channel" => %{"id" => "C0BJ1699HSN", "name" => "comma-app-alerts"}
            },
            # Bot alert with empty text and payload inside attachments.
            %{
              "text" => "",
              "ts" => "1797210360.000200",
              "username" => "Google Cloud Monitoring",
              "permalink" => "https://afk-ai.slack.com/archives/C0BJ1699HSN/p1797210360000200",
              "channel" => %{"id" => "C0BJ1699HSN", "name" => "comma-app-alerts"},
              "attachments" => [
                %{
                  "title" => "Alert open: [P2][PROD] 平台模型账户余额不足",
                  "text" => "DeepSeek balance dropped to 994.8 CNY (< 1000 CNY)"
                }
              ]
            },
            # Human message whose short follow-up ("充了") lives in Slack's `next` neighbor.
            %{
              "text" => "DeepSeek 更新了，我们这个能充上钱用用吗？",
              "ts" => "1797221940.000300",
              "username" => "zuozijian",
              "permalink" => "https://afk-ai.slack.com/archives/C0WATER/p1797221940000300",
              "channel" => %{"id" => "C0WATER", "name" => "watercooler"},
              "next" => %{
                "username" => "heyang",
                "text" => "充了",
                "ts" => "1797222420.000400"
              }
            },
            # DM with raw user ID as channel name and raw user ID as username must never leak IDs.
            %{
              "text" => "Checked DeepSeek key in <#C0BJ1699HSN|comma-app-alerts>",
              "ts" => "1797222500.000500",
              "user" => "U09LYKJ382U",
              "username" => "U09LYKJ382U",
              "permalink" => "https://afk-ai.slack.com/archives/D09DM1234/p1797222500000500",
              "channel" => %{"id" => "D09DM1234", "name" => "U09LYKJ382U", "is_im" => true}
            }
          ]
        }
      ],
      "slack" => %{
        "search" => [
          %{
            "query" => "in:#comma-app-alerts",
            "matches" => [
              %{
                "text" => "",
                "ts" => "1797210000.000100",
                "username" => "cue_alerts",
                "permalink" => "https://afk-ai.slack.com/archives/C0BJ1699HSN/p1797210000000100",
                "channel" => %{"id" => "C0BJ1699HSN", "name" => "comma-app-alerts"},
                "blocks" => [
                  %{"type" => "header", "text" => %{"text" => "Alert open: Redis latency"}}
                ]
              },
              %{
                "text" => "",
                "ts" => "1797230000.000200",
                "username" => "cue_alerts",
                "permalink" => "https://afk-ai.slack.com/archives/C0BJ1699HSN/p1797230000000200",
                "channel" => %{"id" => "C0BJ1699HSN", "name" => "comma-app-alerts"},
                "attachments" => [
                  %{"fallback" => "Alert closed: Redis latency recovered"}
                ]
              }
            ]
          }
        ]
      }
    }

    env = ProactiveResearch.from_replay(kase, candidate_url)

    [%{"source" => "slack_search", "matches" => matches}] =
      ProactiveResearch.run([%{"source" => "slack_search", "query" => "DeepSeek 余额"}], env)

    assert length(matches) == 3

    refute Enum.any?(
             matches,
             &(&1["url"] == "https://afk-ai.slack.com/archives/C0BJ1699HSN/p1797210300000100")
           )

    [dm_match, chat_match, alert_match] = matches

    assert alert_match["channel"] == "#comma-app-alerts"
    assert alert_match["author"] == "Google Cloud Monitoring"
    assert alert_match["text"] =~ "Alert open: [P2][PROD] 平台模型账户余额不足"
    assert alert_match["text"] =~ "994.8 CNY"
    assert alert_match["at"] =~ ~r/^\d{4}-\d{2}-\d{2}T/

    assert chat_match["channel"] == "#watercooler"
    assert chat_match["author"] == "zuozijian"
    assert chat_match["context"] == ["[next] heyang: 充了"]

    assert dm_match["channel"] == "DM"
    refute Map.has_key?(dm_match, "author")
    assert dm_match["text"] == "Checked DeepSeek key in #comma-app-alerts"

    # Fallback corpus search supports channel-only `in:#channel` sorted newest-first.
    [%{"source" => "slack_search", "matches" => channel_matches}] =
      ProactiveResearch.run(
        [%{"source" => "slack_search", "query" => "in:#comma-app-alerts"}],
        env
      )

    assert [newest, older] = channel_matches
    assert newest["text"] =~ "Alert closed: Redis latency recovered"
    assert older["text"] =~ "Alert open: Redis latency"
  end

  test "ProactiveResearch slack_search neutralizes cold-cache and bare raw IDs, excludes candidate matches/neighbors by channel+ts, and allowlists only verified Slack permalinks" do
    candidate_url =
      "https://afk-ai.slack.com/archives/C0ALERTS1/p1797210300000100?thread_ts=1797210300.000100"

    kase = %{
      "slack_search" => [
        %{
          "match" => ["deepseek"],
          "matches" => [
            # Candidate without permalink, matched solely via {channel.id, ts}: must be excluded.
            %{
              "text" => "Candidate without permalink",
              "ts" => "1797210300.000100",
              "username" => "cue_alerts",
              "channel" => %{"id" => "C0ALERTS1", "name" => "comma-app-alerts"}
            },
            # Non-Slack spoofed permalink + raw IDs everywhere (including letter-2nd-char ID and
            # embedded ID in author) + uppercase alert words preserved + candidate echoed in `previous`.
            %{
              "text" =>
                "CRITICAL DOWNTIME: Ping <@U09COLDUSER>, UAB12CD34EF, <@U09RAWLBL|U09RAWLBL> in <#C0UNLABELED>, <#C0RAWLBL|C0RAWLBL>, #C0BARECHAN, D09BAREDM1, see <https://afk-ai.slack.com/archives/C0ALERTS1/p1797210400000200|alert>",
              "ts" => "1797210400.000200",
              "username" => "Ops (U09AUTHORID)",
              "permalink" => "https://evil.example/archives/C0ALERTS1/p1797210400000200",
              "channel" => %{"id" => "C0ALERTS1", "name" => "comma-app-alerts"},
              "previous" => %{
                "ts" => "1797210300.000100",
                "username" => "cue_alerts",
                "text" => "Candidate echoed as previous neighbor must be excluded"
              },
              "next" => %{
                "ts" => "1797210450.000300",
                "username" => "Oncall (U09NEIGHBOR)",
                "text" => "cc <@U09NEIGHBOR> in <#C0OTHERCH>"
              }
            },
            # Userinfo spoofed Slack URL must NOT be promoted to structured `url`.
            %{
              "text" => "DeepSeek follow-up with userinfo url",
              "ts" => "1797210500.000400",
              "username" => "ops",
              "permalink" =>
                "https://user:pass@afk-ai.slack.com/archives/C0ALERTS1/p1797210500000400",
              "channel" => %{"id" => "C0ALERTS1", "name" => "comma-app-alerts"}
            }
          ]
        }
      ]
    }

    env = ProactiveResearch.from_replay(kase, candidate_url)

    [%{"source" => "slack_search", "query" => displayed_query, "matches" => _}] =
      ProactiveResearch.run(
        [%{"source" => "slack_search", "query" => "in:#C0ALERTS1 DeepSeek"}],
        env
      )

    refute displayed_query =~ "C0ALERTS1"
    assert displayed_query == "in:#channel DeepSeek"

    [%{"source" => "slack_search", "matches" => matches}] =
      ProactiveResearch.run([%{"source" => "slack_search", "query" => "DeepSeek"}], env)

    assert [userinfo_match, sanitized_match] = matches

    refute Map.has_key?(userinfo_match, "url")
    refute Map.has_key?(sanitized_match, "url")
    assert sanitized_match["author"] == "Ops (@teammate)"

    # No raw Slack IDs leak outside the preserved Slack permalink URL, while uppercase words stay intact.
    text = sanitized_match["text"]
    assert text =~ "CRITICAL DOWNTIME"
    assert text =~ "https://afk-ai.slack.com/archives/C0ALERTS1/p1797210400000200"

    for leaked <-
          ~w(U09COLDUSER UAB12CD34EF U09RAWLBL C0UNLABELED C0RAWLBL C0BARECHAN D09BAREDM1 U09NEIGHBOR C0OTHERCH U09AUTHORID) do
      refute text =~ leaked
      refute (sanitized_match["author"] || "") =~ leaked
      refute Enum.any?(sanitized_match["context"] || [], &(&1 =~ leaked))
    end

    # Candidate echoed in `previous` neighbor (without channel/permalink) was excluded.
    assert sanitized_match["context"] == ["[next] Oncall (@teammate): cc @teammate in #channel"]

    # Non-Slack spoofed permalink is never allowlisted by ProactiveCheck.decide.
    gmail_candidate = %{
      "id" => "g1",
      "toolkit" => "gmail",
      "relationship" => "mentioned_you",
      "url" => "https://mail.google.com/mail/u/0/#inbox/alert1",
      "title" => "[ALERT - Error] DeepSeek balance low",
      "excerpt" => "DeepSeek balance 994.8 CNY",
      "facts" => %{},
      "arrivedAt" => ~U[2026-12-15 02:47:00Z]
    }

    {:ok, {:handoff, _item, msg}} =
      CommaWeb.ProactiveCheck.decide(
        %{
          "id" => "g1",
          "repeats" => false,
          "code" => false,
          "role" => "act",
          "link" => "account",
          "cost" => "DeepSeek API outage if exhausted",
          "due" => nil,
          "reversible" => false,
          "decision" => "interrupt",
          "quietReason" => nil,
          "reason" => "Alert still open.",
          "message" =>
            "DeepSeek alert is still active [bad](https://evil.example/archives/C0ALERTS1/p1797210400000200). Want me to check?"
        },
        gmail_candidate,
        ~U[2026-12-15 02:47:00Z],
        [],
        research: [%{"source" => "slack_search", "query" => "DeepSeek", "matches" => matches}]
      )

    refute msg =~ "evil.example"
  end

  test "ProactiveResearch from_replay enforces now cutoff, honors explicit empty recordings, handles punctuation in in:#channel, sorts keyword hits newest-first, merges blocks with text, and survives malformed payloads" do
    now = ~U[2026-12-15 03:05:00Z]
    now_s = DateTime.to_unix(now, :second)

    # Non-map `slack` section must never crash from_replay.
    env_bad = ProactiveResearch.from_replay(%{"slack" => "corrupt"}, nil, now: now)

    assert [%{"source" => "slack_search", "matches" => []}] =
             ProactiveResearch.run(
               [%{"source" => "slack_search", "query" => "DeepSeek"}],
               env_bad
             )

    kase = %{
      "now" => DateTime.to_iso8601(now),
      "slack_search" => [
        %{
          "match" => ["explicit_empty_probe"],
          "matches" => []
        },
        %{
          "match" => ["channel_filtered_recorded"],
          "matches" => [
            %{
              "text" => "Recorded hit in watercooler",
              "ts" => "#{now_s - 60}.000100",
              "username" => "alice",
              "permalink" => "https://afk-ai.slack.com/archives/C0WATER1/p#{now_s - 60}000100",
              "channel" => %{"id" => "C0WATER1", "name" => "watercooler"}
            },
            %{
              "text" => "Recorded hit in alerts",
              "ts" => "#{now_s - 30}.000200",
              "username" => "cue_alerts",
              "permalink" => "https://afk-ai.slack.com/archives/C0ALERTS1/p#{now_s - 30}000200",
              "channel" => %{"id" => "C0ALERTS1", "name" => "comma-app-alerts"}
            }
          ]
        }
      ],
      "slack" => %{
        "search" => [
          %{
            "query" => "in:#comma-app-alerts",
            "matches" => [
              # Future message (+120s after now) MUST be excluded by scenario `now`.
              %{
                "text" => "Future Alert closed for DeepSeek",
                "ts" => "#{now_s + 120}.000100",
                "username" => "cue_alerts",
                "permalink" =>
                  "https://afk-ai.slack.com/archives/C0ALERTS1/p#{now_s + 120}000100",
                "channel" => %{"id" => "C0ALERTS1", "name" => "comma-app-alerts"}
              },
              # Older match with higher keyword repetition ("DeepSeek DeepSeek DeepSeek").
              %{
                "text" => "DeepSeek DeepSeek DeepSeek older notice",
                "ts" => "#{now_s - 300}.000100",
                "username" => "cue_alerts",
                "permalink" =>
                  "https://afk-ai.slack.com/archives/C0ALERTS1/p#{now_s - 300}000100",
                "channel" => %{"id" => "C0ALERTS1", "name" => "comma-app-alerts"}
              },
              # Newer match with generic text + recovery details inside blocks + future `next` neighbor.
              %{
                "text" => "DeepSeek notification",
                "ts" => "#{now_s - 60}.000200",
                "username" => "cue_alerts",
                "permalink" => "https://afk-ai.slack.com/archives/C0ALERTS1/p#{now_s - 60}000200",
                "channel" => %{"id" => "C0ALERTS1", "name" => "comma-app-alerts"},
                "blocks" => [
                  %{
                    "type" => "section",
                    "text" => %{"text" => "Alert closed: DeepSeek recovered"}
                  },
                  %{"type" => "section", "text" => 12345}
                ],
                "next" => %{
                  "ts" => "#{now_s + 90}.000300",
                  "username" => "future_user",
                  "text" => "Future neighbor must not leak"
                }
              },
              # Malformed channel + out-of-range ts must degrade gracefully without dropping healthy peers.
              %{
                "text" => "DeepSeek malformed peer",
                "ts" => "999999999999999999",
                "channel" => "not-a-map",
                "blocks" => "not-a-list"
              }
            ]
          }
        ]
      }
    }

    env = ProactiveResearch.from_replay(kase, nil, now: now)

    # Explicit empty recording returns [] instead of falling back to corpus.
    [%{"source" => "slack_search", "matches" => []}] =
      ProactiveResearch.run(
        [%{"source" => "slack_search", "query" => "explicit_empty_probe DeepSeek"}],
        env
      )

    # Recorded trigger hit respects `in:#channel` filter.
    [%{"source" => "slack_search", "matches" => [recorded_alert]}] =
      ProactiveResearch.run(
        [
          %{
            "source" => "slack_search",
            "query" => "in:#comma-app-alerts channel_filtered_recorded"
          }
        ],
        env
      )

    assert recorded_alert["channel"] == "#comma-app-alerts"
    assert recorded_alert["text"] == "Recorded hit in alerts"

    # Trailing punctuation after `in:#channel,` is stripped, future matches/neighbors are cut off,
    # keyword hits sort newest-first (ts desc), and `blocks` merge alongside non-empty `text`.
    [%{"source" => "slack_search", "matches" => [newer, older]}] =
      ProactiveResearch.run(
        [%{"source" => "slack_search", "query" => "in:#comma-app-alerts, DeepSeek"}],
        env
      )

    assert newer["text"] =~ "DeepSeek notification"
    assert newer["text"] =~ "Alert closed: DeepSeek recovered"
    refute Map.has_key?(newer, "context")
    assert older["text"] =~ "older notice"
    refute Enum.any?([newer, older], &(&1["text"] =~ "Future Alert closed"))

    # Short/numeric/CJK keywords (`429`, `DB`, `充了`) must NOT silently degrade to channel browsing,
    # ISO `ts` and `at`-only items follow `now` cutoff + timestamp sorting, and explicit `now: %Date{}`
    # preserves episode freshness precedence over `kase["now"]`.
    iso_kase = %{
      "now" => "2026-12-15T03:05:00Z",
      "memory" => [
        %{"path" => "/memory/episodes/2026-11-25.md", "text" => "Episode from Nov 25"}
      ],
      "slack" => %{
        "search" => [
          %{
            "query" => "in:#ops",
            "matches" => [
              %{
                "text" => "Future ISO ts must be excluded",
                "ts" => "2026-12-15T03:10:00Z",
                "username" => "ops",
                "channel" => %{"id" => "C0OPS1111", "name" => "ops"}
              },
              %{
                "text" => "HTTP 429 rate limit spike on gateway",
                "at" => "2026-12-15T03:04:00Z",
                "username" => "ops",
                "channel" => %{"id" => "C0OPS1111", "name" => "ops"}
              },
              %{
                "text" => "Unrelated lunch chatter",
                "at" => "2026-12-15T03:04:30Z",
                "username" => "alice",
                "channel" => %{"id" => "C0OPS1111", "name" => "ops"}
              }
            ]
          }
        ]
      }
    }

    env_iso = ProactiveResearch.from_replay(iso_kase, nil, now: ~D[2026-11-26])

    # Explicit `%Date{}` kept the Nov 25 episode fresh even though `kase["now"]` is Dec 15.
    [%{"source" => "memory", "matches" => [%{"path" => "/memory/episodes/2026-11-25.md"}]}] =
      ProactiveResearch.run([%{"source" => "memory", "query" => "Nov 25"}], env_iso)

    # `in:#ops 429` matches ONLY the 429 message (never unrelated newer lunch chatter);
    # `in:#ops 503` returns empty (never falls back to channel browsing).
    [%{"source" => "slack_search", "matches" => [only_429]}] =
      ProactiveResearch.run([%{"source" => "slack_search", "query" => "in:#ops 429"}], env_iso)

    assert only_429["text"] =~ "HTTP 429"

    [%{"source" => "slack_search", "matches" => []}] =
      ProactiveResearch.run([%{"source" => "slack_search", "query" => "in:#ops 503"}], env_iso)

    # Channel-only browse excludes future ISO ts and sorts `at`-only items newest-first.
    [%{"source" => "slack_search", "matches" => [newest_at, older_at]}] =
      ProactiveResearch.run([%{"source" => "slack_search", "query" => "in:#ops"}], env_iso)

    assert newest_at["text"] =~ "Unrelated lunch chatter"
    assert older_at["text"] =~ "HTTP 429"
  end

  test "paired multi-round replay delivers Slack research to forced terminal round, routes interrupt vs resolved, and forwards untrusted schema bounds" do
    now = ~U[2026-12-15 03:05:00Z]
    now_s = DateTime.to_unix(now, :second)

    alert_mail = %{
      "id" => "msg-alert-1",
      "conversationId" => "c-msg-alert-1",
      "subject" => "[ALERT - Error] [P2][PROD] 平台模型账户余额不足",
      "bodyPreview" => "DeepSeek balance 994.8 CNY (< 1000 CNY)",
      "importance" => "normal",
      "uniqueBody" => %{
        "contentType" => "text",
        "content" => "DeepSeek balance 994.8 CNY (< 1000 CNY)"
      },
      "receivedDateTime" => DateTime.to_iso8601(DateTime.add(now, -3600, :second)),
      "webLink" => "https://outlook.office.com/mail/inbox/id/deepseek-alert",
      "from" => %{"emailAddress" => %{"name" => "GCP Alerts", "address" => "alerts@google.com"}},
      "toRecipients" => [%{"emailAddress" => %{"address" => "owner@acme.com"}}]
    }

    base_case = %{
      "now" => DateTime.to_iso8601(now),
      "pending_since" => DateTime.to_iso8601(DateTime.add(now, -7200, :second)),
      "timezone" => "Asia/Shanghai",
      "locale" => "zh-CN",
      "owner" => %{
        "user" => "u1",
        "team" => "T0TEAM0001",
        "mail" => "owner@acme.com",
        "handle" => "peng"
      },
      "outlook" => [alert_mail]
    }

    ambiguous_case =
      Map.put(base_case, "slack_search", [
        %{
          "match" => ["deepseek"],
          "matches" => [
            %{
              "text" => "DeepSeek 更新了，能充上钱用用吗？",
              "ts" => "#{now_s - 600}.000100",
              "username" => "zuozijian",
              "permalink" => "https://afk-ai.slack.com/archives/C0WATER1/p#{now_s - 600}000100",
              "channel" => %{"id" => "C0WATER1", "name" => "watercooler"},
              "next" => %{
                "username" => "heyang",
                "text" => "充了",
                "ts" => "#{now_s - 500}.000200"
              }
            }
          ]
        }
      ])

    resolved_case =
      Map.put(base_case, "slack_search", [
        %{
          "match" => ["deepseek"],
          "matches" => [
            %{
              "text" => "",
              "ts" => "#{now_s - 300}.000100",
              "username" => "Google Cloud Monitoring",
              "permalink" => "https://afk-ai.slack.com/archives/C0ALERTS1/p#{now_s - 300}000100",
              "channel" => %{"id" => "C0ALERTS1", "name" => "comma-app-alerts"},
              "attachments" => [
                %{
                  "title" => "Alert closed: [P2][PROD] 平台模型账户余额不足",
                  "text" => "DeepSeek platform balance recovered to 5000 CNY"
                }
              ]
            }
          ]
        }
      ])

    # Drive 2-round investigate -> forced terminal round (duplicate query forces allow_investigate: false)
    # through real ProactiveReplay.run/2 and verify the terminal round carries both Slack findings and
    # the permanent alert corroboration instructions.
    run_pair = fn kase ->
      test_pid = self()
      round_counter = :atomics.new(1, signed: false)

      judge = fn messages ->
        round = :atomics.add_get(round_counter, 1, 1)

        [
          %{role: "system", content: _sys},
          %{role: "user", content: prefix_json},
          %{role: "user", runtime_trailing: true, content: suffix_json}
        ] = messages

        payload = Map.merge(Jason.decode!(prefix_json), Jason.decode!(suffix_json))
        [%{"id" => cand_id}] = payload["candidates"]
        decisions = get_in(payload, ["contentSchema", "properties", "decision", "enum"]) || []

        cond do
          round in [1, 2] and "investigate" in decisions ->
            {:ok,
             Jason.encode!(%{
               "id" => cand_id,
               "continues" => nil,
               "repeats" => false,
               "code" => false,
               "role" => "act",
               "link" => "account",
               "cost" => "DeepSeek balance low",
               "due" => nil,
               "reversible" => false,
               "decision" => "investigate",
               "quietReason" => nil,
               "reason" => "Check Slack for live alert status.",
               "message" => nil,
               "queries" => [%{"source" => "slack_search", "query" => "DeepSeek"}]
             })}

          true ->
            send(test_pid, {:terminal_round, decisions, payload["research"]})
            research_blob = Jason.encode!(payload["research"] || [])

            if String.contains?(research_blob, "Alert closed") do
              {:ok,
               Jason.encode!(%{
                 "id" => cand_id,
                 "continues" => nil,
                 "repeats" => false,
                 "code" => false,
                 "role" => "act",
                 "link" => "account",
                 "cost" => "Recovered",
                 "due" => nil,
                 "reversible" => false,
                 "decision" => "resolved",
                 "quietReason" => nil,
                 "reason" => "Alert closed in #comma-app-alerts.",
                 "message" => nil
               })}
            else
              {:ok,
               Jason.encode!(%{
                 "id" => cand_id,
                 "continues" => nil,
                 "repeats" => false,
                 "code" => false,
                 "role" => "act",
                 "link" => "account",
                 "cost" => "DeepSeek balance still unconfirmed",
                 "due" => nil,
                 "reversible" => false,
                 "decision" => "interrupt",
                 "quietReason" => nil,
                 "reason" =>
                   "Casual reply without explicit alert closure does not resolve alert.",
                 "message" => "DeepSeek 余额告警仍未看到恢复通知，虽然 #watercooler 有人提到「充了」，建议确认是否已充对账号？"
               })}
            end
        end
      end

      [report] = CommaWeb.ProactiveReplay.run(kase, judge)
      report
    end

    res_ambig = run_pair.(ambiguous_case)
    assert res_ambig["judgment"]["outcome"] == "routed"
    assert res_ambig["judgment"]["decision"] == "interrupt"
    assert_received {:terminal_round, ambig_decisions, ambig_research}
    refute "investigate" in ambig_decisions
    assert Jason.encode!(ambig_research) =~ "充了"

    res_closed = run_pair.(resolved_case)
    assert res_closed["judgment"]["outcome"] == "quiet"
    assert res_closed["judgment"]["decision"] == "resolved"
    assert_received {:terminal_round, closed_decisions, closed_research}
    refute "investigate" in closed_decisions
    assert Jason.encode!(closed_research) =~ "Alert closed"

    # Untrusted replay case must NOT expose slack_search in replay contentSchema.
    untrusted_case =
      base_case
      |> Map.put("outlook", [])
      |> Map.put("outlook_junk", [alert_mail])

    test_pid = self()

    [_report] =
      CommaWeb.ProactiveReplay.run(untrusted_case, fn [
                                                        _,
                                                        %{role: "user", content: prefix_json},
                                                        %{
                                                          role: "user",
                                                          runtime_trailing: true,
                                                          content: suffix_json
                                                        }
                                                      ] ->
        payload = Map.merge(Jason.decode!(prefix_json), Jason.decode!(suffix_json))
        [%{"id" => cand_id}] = payload["candidates"]

        sources =
          get_in(payload, [
            "contentSchema",
            "properties",
            "queries",
            "items",
            "properties",
            "source",
            "enum"
          ])

        send(test_pid, {:untrusted_replay_sources, sources})

        {:ok,
         Jason.encode!(%{
           "id" => cand_id,
           "continues" => nil,
           "repeats" => false,
           "code" => false,
           "role" => "reference",
           "link" => "none",
           "cost" => "",
           "due" => nil,
           "reversible" => true,
           "decision" => "briefing",
           "quietReason" => nil,
           "reason" => "Unverified junk.",
           "message" => nil
         })}
      end)

    assert_received {:untrusted_replay_sources, sources}
    assert is_list(sources)
    assert Enum.sort(sources) == ["memory", "pool"]
    refute "slack_search" in sources
  end

  test "unfurl_allowed_matter? blocks web_read when a Slack matter groups a private mail member" do
    slack = %{
      "id" => "s1",
      "toolkit" => "slack",
      "relationship" => "mentioned_you",
      "url" => "https://team.slack.com/archives/C1/p1795140000000100"
    }

    private_mail = %{
      "id" => "m1",
      "toolkit" => "outlook",
      "relationship" => "in_your_mail_folder",
      "url" => "https://outlook.office.com/mail/m1"
    }

    promo_rescue = %{
      "id" => "m2",
      "toolkit" => "gmail",
      "relationship" => "mentions_your_work",
      "url" => "https://mail.google.com/mail/?authuser=me#inbox/m2"
    }

    github_pr = %{
      "id" => "g1",
      "toolkit" => "github",
      "relationship" => "review_requested_from_you",
      "url" => "https://github.com/AFK-surf/Cue/pull/1"
    }

    assert CommaWeb.ProactiveEvidence.unfurl_allowed_matter?(slack)

    assert CommaWeb.ProactiveEvidence.unfurl_allowed_matter?(
             Map.put(slack, "members", [slack, github_pr])
           )

    assert CommaWeb.ProactiveEvidence.unfurl_allowed_matter?(
             Map.put(slack, "members", [slack, promo_rescue])
           )

    refute CommaWeb.ProactiveEvidence.unfurl_allowed_matter?(
             Map.put(slack, "members", [slack, private_mail])
           )

    grouped = Map.put(slack, "members", [slack, private_mail])

    assert {:ok, :unclear} =
             CommaWeb.ProactiveCheck.decide(
               %{
                 "id" => "s1",
                 "decision" => "investigate",
                 "queries" => [
                   %{"source" => "web_read", "query" => "https://example.com/public-doc"}
                 ]
               },
               grouped,
               ~U[2026-12-15 10:00:00Z],
               [],
               allow_investigate: true
             )

    # Same-URL positive control: Slack + GitHub PR still permits web_read.
    assert {:ok, {:investigate, [%{"source" => "web_read"}]}} =
             CommaWeb.ProactiveCheck.decide(
               %{
                 "id" => "s1",
                 "decision" => "investigate",
                 "queries" => [
                   %{"source" => "web_read", "query" => "https://example.com/public-doc"}
                 ]
               },
               Map.put(slack, "members", [slack, github_pr]),
               ~U[2026-12-15 10:00:00Z],
               [],
               allow_investigate: true
             )

    # Real Pipeline.screen_one with mixed memory + web_read runs zero web_read calls.
    test_pid = self()

    env = %{
      memory: fn q ->
        send(test_pid, {:memory_called, q})
        [%{"source" => "memory", "text" => "ok"}]
      end,
      local_memory: fn _ -> [] end,
      pool: fn _ -> [] end,
      local_pool: fn _ -> [] end,
      web_search: fn _ -> [] end,
      web_read: fn url ->
        send(test_pid, {:web_read_called, url})
        []
      end,
      github_workflow_runs: fn _ -> [] end,
      github_run_jobs: fn _ -> [] end,
      github_file: fn _ -> [] end,
      slack_search: fn _ -> [] end,
      slack_search_telemetry: false
    }

    pipeline_matter =
      grouped
      |> Map.put("title", "PR #1")
      |> Map.put("excerpt", "See https://example.com/public-doc")

    round_ref = :atomics.new(1, [])

    ports = %{
      sources: %{research_env: fn _ -> env end},
      llm: fn _input, opts ->
        if :atomics.add_get(round_ref, 1, 1) == 1 do
          send(test_pid, {:allowed_sources, opts[:allowed_research_sources]})

          {:ok,
           %{
             "id" => "s1",
             "decision" => "investigate",
             "queries" => [
               %{"source" => "memory", "query" => "PR #1"},
               %{"source" => "web_read", "query" => "https://example.com/public-doc"}
             ]
           }}
        else
          {:ok,
           %{
             "id" => "s1",
             "continues" => nil,
             "repeats" => false,
             "code" => false,
             "role" => "reference",
             "link" => "none",
             "cost" => "",
             "due" => nil,
             "reversible" => true,
             "decision" => "briefing",
             "quietReason" => nil,
             "reason" => "Checked memory.",
             "message" => nil
           }}
        end
      end
    }

    assert {{_, {:ok, _}}, %{rounds: 2}} =
             CommaWeb.ProactiveCheck.Pipeline.screen_one(
               pipeline_matter,
               %{allow_investigate: true, history: [], statements: [], known: []},
               ports,
               [],
               false
             )

    assert_received {:allowed_sources, allowed_sources}
    refute "web_read" in List.wrap(allowed_sources)
    assert_received {:memory_called, "PR #1"}
    refute_received {:web_read_called, _}
  end

  test "ProactiveResearch projects GitHub assignees and ProactiveEvidence.changed_entries detects head_sha, comments_count, and assignees changes" do
    # 1. ProactiveEvidence.read/2 projects assignees and comments_count on GitHub issues/PRs.
    pr_url = "https://github.com/acme/console/pull/404"

    targets =
      ProactiveEvidence.targets(%{
        "url" => pr_url,
        "toolkit" => "github",
        "title" => "Fix retry backoff"
      })

    [pr_entry] =
      ProactiveEvidence.read(targets, fn :github, _req_url ->
        {:ok,
         %{
           "html_url" => pr_url,
           "title" => "Fix retry backoff",
           "state" => "open",
           "merged" => false,
           "draft" => false,
           "user" => %{"login" => "maya"},
           "assignees" => [%{"login" => "lin"}, %{"login" => "sam"}],
           "head" => %{"sha" => "sha-aaa111"},
           "comments" => 2
         }}
      end)

    assert pr_entry["assignees"] == ["lin", "sam"]
    assert pr_entry["comments_count"] == 2
    assert pr_entry["head_sha"] == "sha-aaa111"

    # Unchanged signature (including reordered assignees) produces no diff.
    assert ProactiveEvidence.changed_entries([pr_entry], [pr_entry]) == []

    assert ProactiveEvidence.changed_entries(
             [pr_entry],
             [Map.put(pr_entry, "assignees", ["sam", "lin"])]
           ) == []

    # Detecting head_sha, synchronized comment count, and assignee set mutations.
    assert [_] =
             ProactiveEvidence.changed_entries(
               [pr_entry],
               [Map.put(pr_entry, "head_sha", "sha-bbb222")]
             )

    assert [_] =
             ProactiveEvidence.changed_entries(
               [pr_entry],
               [pr_entry |> Map.put("comments_count", 3) |> Map.put("comments", 3)]
             )

    assert [_] =
             ProactiveEvidence.changed_entries(
               [pr_entry],
               [Map.put(pr_entry, "assignees", ["lin"])]
             )

    # Fallback to single `assignee.login` when `assignees` is empty.
    [issue_entry] =
      ProactiveEvidence.read(
        ProactiveEvidence.targets(%{
          "url" => "https://github.com/acme/console/issues/405",
          "toolkit" => "github",
          "title" => "Track quota"
        }),
        fn :github, _req_url ->
          {:ok,
           %{
             "html_url" => "https://github.com/acme/console/issues/405",
             "title" => "Track quota",
             "state" => "open",
             "user" => %{"login" => "maya"},
             "assignee" => %{"login" => "lin"},
             "comments" => 1
           }}
        end
      )

    assert issue_entry["assignees"] == ["lin"]
    assert issue_entry["comments_count"] == 1

    # 2. ProactiveResearch.from_replay/1 exercises format_github_issue/3 for assignees list and assignee.login fallback.
    replay_env =
      ProactiveResearch.from_replay(%{
        "github_issues" => [
          %{
            "repo" => "acme/console",
            "number" => 404,
            "issue" => %{
              "html_url" => pr_url,
              "title" => "Fix retry backoff",
              "state" => "open",
              "merged" => false,
              "user" => %{"login" => "maya"},
              "assignees" => [%{"login" => "lin"}, %{"login" => "sam"}],
              "head" => %{"sha" => "sha-aaa111"},
              "comments" => 2
            },
            "recent_comments" => []
          },
          %{
            "repo" => "acme/console",
            "number" => 405,
            "issue" => %{
              "html_url" => "https://github.com/acme/console/issues/405",
              "title" => "Track quota",
              "state" => "open",
              "user" => %{"login" => "maya"},
              "assignee" => %{"login" => "lin"},
              "comments" => 1
            },
            "recent_comments" => []
          }
        ]
      })

    assert [
             %{"source" => "github_issue", "matches" => [%{"assignees" => ["lin", "sam"]}]},
             %{"source" => "github_issue", "matches" => [%{"assignees" => ["lin"]}]}
           ] =
             ProactiveResearch.run(
               [
                 %{"source" => "github_issue", "query" => "acme/console#404"},
                 %{"source" => "github_issue", "query" => "acme/console#405"}
               ],
               replay_env,
               allowed_sources: ~w(github_issue)
             )
  end
end
