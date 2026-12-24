defmodule CommaWeb.ProactivePipelineTest do
  use ExUnit.Case, async: true

  alias CommaWeb.{
    MemberPortrait,
    ProactiveCheck,
    ProactiveOtpFastPath,
    ProactiveReplay
  }

  alias CommaWeb.ProactiveCheck.Pipeline
  alias SalixIM.MailInteraction

  @now ~U[2026-12-10 04:00:00Z]
  @now_ms DateTime.to_unix(@now, :millisecond)

  describe "ProactiveCheck.Pipeline unified 4-port orchestration" do
    test "OTP fast-pass routes eligible fresh code via injected decide port without calling LLM" do
      test_pid = self()

      matter = %{
        "id" => "otp-1",
        "sourceId" => "src-gmail",
        "toolkit" => "gmail",
        "url" => "https://mail.google.example/m/otp1",
        "title" => "Your GitHub verification code",
        "excerpt" => "Your verification code is 482913. Expires in 10 minutes.",
        "relationship" => "awaiting_your_reply",
        "facts" => %{
          "messageTimestamp" => DateTime.to_iso8601(DateTime.add(@now, -60, :second))
        },
        "arrivedAt" => DateTime.add(@now, -60, :second)
      }

      ports = %{
        clock: %{now_ms: @now_ms, at: @now, monotonic_ms: fn -> 1_000 end},
        decide: fn args, entrypoint, _deadline ->
          send(test_pid, {:decide, entrypoint, args})

          {:ok,
           %{
             "answers" => %{
               "active_login_code" => %{"probability_bp" => ProactiveOtpFastPath.threshold_bp()}
             }
           }}
        end,
        llm: fn _input, _opts ->
          flunk("LLM must not be called when OTP fast-pass succeeds")
        end
      }

      result = Pipeline.run([matter], %{locale: "zh-CN"}, ports)

      assert_received {:decide, "proactive_otp_fastpass", %{"state" => %{"toolkit" => "gmail"}}}
      assert [{^matter, {:fast_pass, fast_item, msg}}] = result.fast_passes
      assert result.screened == []
      assert fast_item["decision"] == "interrupt"
      assert get_in(fast_item, ["assessment", "code"]) == true
      assert msg =~ "482913"
      assert [%{stage: :otp_fast_pass, pool: "code", rounds: 0}] = result.meta
    end

    test "Jev pre-gate settles high-confidence quiet items locally" do
      test_pid = self()

      matter = %{
        "id" => "noise-1",
        "sourceId" => "src-gmail",
        "toolkit" => "gmail",
        "url" => "https://mail.google.example/m/noise1",
        "title" => "Weekly cloud newsletter",
        "excerpt" => "Top announcements from this week.",
        "relationship" => "awaiting_your_reply",
        "arrivedAt" => DateTime.add(@now, -300, :second)
      }

      for answer <- [
            %{
              "answers" => %{
                "decision" => %{
                  "choice" => "briefing",
                  "probabilities_bp" => %{
                    "briefing" => 9_400,
                    "resolved" => 100,
                    "interrupt" => 50,
                    "ask" => 150,
                    "signal" => 200,
                    "unclear" => 100
                  }
                }
              }
            },
            %{
              "answers" => %{
                "decision" => %{
                  "choice" => "briefing",
                  "probabilities_bp" => %{
                    "briefing" => 4_500,
                    "resolved" => 3_500,
                    "interrupt" => 499,
                    "ask" => 501,
                    "signal" => 500,
                    "unclear" => 500
                  }
                }
              }
            }
          ] do
        ports = %{
          clock: %{now_ms: @now_ms, at: @now, monotonic_ms: fn -> 1_000 end},
          decide: fn _args, "proactive_pregate", _deadline ->
            send(test_pid, :pregate_called)
            {:ok, answer}
          end,
          llm: fn _input, _opts ->
            flunk("LLM must not be called when pregate settles quiet")
          end
        }

        result = Pipeline.run([matter], %{statements: []}, ports)

        assert_received :pregate_called
        assert result.fast_passes == []

        assert [{_m, {:ok, {:settle_local, "briefing", %{"role" => "reference"}}}}] =
                 result.screened

        assert [%{stage: :jev_pregate}] = result.meta
      end
    end

    test "Jev pre-gate escalates on interrupt ceiling, unclear mass, missing keys, or malformed answers" do
      matter = %{
        "id" => "escalate-1",
        "sourceId" => "src-gmail",
        "toolkit" => "gmail",
        "url" => "https://mail.google.example/m/escalate1",
        "title" => "Production deployment update",
        "excerpt" => "Checking whether anything still needs sign-off.",
        "relationship" => "awaiting_your_reply",
        "arrivedAt" => DateTime.add(@now, -300, :second)
      }

      escalate_answers = [
        # interrupt == 500 ceiling reached despite briefing + resolved >= 8_000
        %{
          "answers" => %{
            "decision" => %{
              "choice" => "briefing",
              "probabilities_bp" => %{
                "briefing" => 8_500,
                "resolved" => 500,
                "interrupt" => 500,
                "ask" => 200,
                "signal" => 200,
                "unclear" => 100
              }
            }
          }
        },
        # high-confidence unclear must never be summed into silent mass
        %{
          "answers" => %{
            "decision" => %{
              "choice" => "unclear",
              "probabilities_bp" => %{
                "briefing" => 3_000,
                "resolved" => 0,
                "unclear" => 6_500,
                "interrupt" => 0,
                "ask" => 250,
                "signal" => 250
              }
            }
          }
        },
        # missing interrupt key must fail-open, never default to 0
        %{
          "answers" => %{
            "decision" => %{
              "choice" => "briefing",
              "probabilities_bp" => %{"briefing" => 9_500, "resolved" => 500}
            }
          }
        },
        # missing unclear key must fail-open even when briefing + resolved >= 8_000
        %{
          "answers" => %{
            "decision" => %{
              "choice" => "briefing",
              "probabilities_bp" => %{
                "briefing" => 9_000,
                "resolved" => 500,
                "interrupt" => 0,
                "ask" => 250,
                "signal" => 250
              }
            }
          }
        },
        # non-silent choice ("unclear") must fail-open even if briefing >= 8_000
        %{
          "answers" => %{
            "decision" => %{
              "choice" => "unclear",
              "probabilities_bp" => %{
                "briefing" => 9_000,
                "resolved" => 500,
                "interrupt" => 0,
                "ask" => 200,
                "signal" => 200,
                "unclear" => 100
              }
            }
          }
        },
        %{
          "answers" => %{
            "decision" => %{
              "choice" => "briefing",
              "probabilities_bp" => %{"briefing" => 8_000, "resolved" => 2_500, "interrupt" => 0}
            }
          }
        },
        %{
          "answers" => %{
            "decision" => %{
              "choice" => "briefing",
              "probabilities_bp" => %{"briefing" => "9000", "resolved" => 0, "interrupt" => 0}
            }
          }
        },
        %{"answers" => %{}},
        %{
          "answers" => %{
            "gate" => %{"choice" => "quiet", "probabilities_bp" => %{"quiet" => 9_800}}
          }
        }
      ]

      for answer <- escalate_answers do
        test_pid = self()

        ports = %{
          clock: %{now_ms: @now_ms, at: @now, monotonic_ms: fn -> 1_000 end},
          decide: fn _args, "proactive_pregate", _deadline ->
            {:ok, answer}
          end,
          llm: fn _input, _opts ->
            send(test_pid, :llm_called)

            {:ok,
             %{
               "id" => "escalate-1",
               "decision" => "briefing",
               "role" => "reference",
               "link" => "subscribed",
               "code" => false,
               "cost" => "",
               "due" => nil,
               "reversible" => true,
               "repeats" => false,
               "continues" => nil,
               "reason" => "LLM confirmed passive update",
               "message" => nil
             }}
          end
        }

        result = Pipeline.run([matter], %{statements: []}, ports)
        assert_received :llm_called
        assert [%{stage: :llm_screen}] = result.meta
      end
    end

    test "pregate_request with maxed-out state passes SalixAgent.Decide.validate/1" do
      matter = %{
        "id" => "max-1",
        "sourceId" => "src-gmail",
        "toolkit" => "gmail",
        "relationship" => "awaiting_your_reply",
        "title" => String.duplicate("T", 300),
        "excerpt" => String.duplicate("E", 800),
        "url" => "https://mail.google.example/" <> String.duplicate("u", 320),
        "context" => %{"text" => String.duplicate("B", 1_000)},
        "linked" =>
          for i <- 1..3 do
            %{
              "kind" => "web_page",
              "url" => "https://example.test/#{i}/" <> String.duplicate("p", 180),
              "title" => String.duplicate("W", 150),
              "text" => String.duplicate("X", 300)
            }
          end
      }

      statements =
        for i <- 1..15 do
          %{
            "text" =>
              "About you · duty: Owns release verification for service #{i} " <>
                String.duplicate("d", 120) <> " · 2026-12-10"
          }
        end

      notebook =
        for s <- 1..4 do
          "## Section #{s}\n" <>
            Enum.map_join(1..3, "\n", fn i ->
              "- Open item #{s}.#{i} " <> String.duplicate("n", 150)
            end)
        end
        |> Enum.join("\n\n")

      standing_memory =
        for i <- 1..8 do
          %{
            "kind" => "preference",
            "pinned" => true,
            "text" => "Rule #{i} " <> String.duplicate("m", 140)
          }
        end

      request = ProactiveCheck.pregate_request(matter, statements, notebook, standing_memory)
      assert :ok == SalixAgent.Decide.validate(request)
    end

    test "meeting_prep bypasses Decide pregate and classifies into prep pool" do
      prep_matter = %{
        "id" => "prep-1",
        "sourceId" => "meeting_prep",
        "toolkit" => "googlecalendar",
        "url" => "https://calendar.example/e/1",
        "title" => "Design Sync",
        "excerpt" => "Starts in 20 minutes",
        "relationship" => "upcoming_meeting_prep",
        "meeting_prep" => true,
        "facts" => %{
          "start" => DateTime.to_iso8601(DateTime.add(@now, 20 * 60, :second)),
          "end" => DateTime.to_iso8601(DateTime.add(@now, 50 * 60, :second))
        },
        "arrivedAt" => @now
      }

      ports = %{
        clock: %{now_ms: @now_ms, at: @now, monotonic_ms: fn -> 1_000 end},
        decide: fn _args, _ep, _deadline ->
          flunk("meeting_prep must bypass Decide pregate")
        end,
        llm: fn _input, _opts ->
          {:ok,
           %{
             "id" => "prep-1",
             "decision" => "signal",
             "role" => "act",
             "link" => "named",
             "code" => false,
             "cost" => "Walk in prepared",
             "due" => nil,
             "reversible" => true,
             "repeats" => false,
             "continues" => nil,
             "reason" => "Upcoming meeting with open agenda",
             "message" => "Design Sync starts in 20 minutes."
           }}
        end
      }

      result = Pipeline.run([prep_matter], %{statements: []}, ports)

      assert [{_m, {:ok, {:handoff, item, "Design Sync starts in 20 minutes."}}}] =
               result.screened

      assert get_in(item, ["assessment", "prep"]) == true
      assert ProactiveCheck.pool_for(item, @now) == "prep"
      assert [%{stage: :llm_screen, pool: "prep", rounds: 1}] = result.meta
    end

    test "exposes calibrated production threshold accessors for L1 evaluation parity" do
      assert is_integer(ProactiveOtpFastPath.threshold_bp())
      assert ProactiveOtpFastPath.threshold_bp() > 0
      assert is_integer(MemberPortrait.feedback_noise_threshold_bp())
      assert MemberPortrait.feedback_noise_threshold_bp() > 0

      assert is_map(
               ProactiveOtpFastPath.decide_request(%{"toolkit" => "gmail", "title" => "Code"})
             )
    end
  end

  describe "L0 silent-close invariants" do
    test "silent close rejects close_advice and bumps generation silently when prior advice was quiet or not yet notified" do
      for prior_decision <- ["quiet", nil] do
        key = MailInteraction.key("acc", "thread-1")
        owner = "usr_1"

        decision_val =
          if prior_decision,
            do: %{
              "decision" => prior_decision,
              "reason" => "checked",
              "decided_at" => @now_ms - 10_000
            },
            else: nil

        conv = %{
          "metadata" => %{
            "mail_interactions" => %{
              key => %{
                "owner_id" => owner,
                "account_id" => "acc",
                "thread_id" => "thread-1",
                "message_id" => "msg-1",
                "subject" => "Comma 1.0.5 (27) TestFlight 失败",
                "state" => if(prior_decision == "quiet", do: "quiet", else: "active"),
                "automatic" => true,
                "generation" => 1,
                "decision" => decision_val,
                "changed_at" => @now_ms - 10_000
              }
            }
          }
        }

        assert {:error, :mail_close_advice_not_eligible} =
                 MailInteraction.plan(
                   conv,
                   owner,
                   %{
                     "action" => "close_advice",
                     "key" => key,
                     "generation" => 1,
                     "request_id" => "req-close-1",
                     "resolution" => %{"target" => "Comma 1.0.6 (28)", "summary" => "resolved"}
                   },
                   @now_ms
                 )

        assert {:ok, %{"state" => "handled", "generation" => 2}} =
                 MailInteraction.plan(
                   conv,
                   owner,
                   %{
                     "action" => "handled",
                     "key" => key,
                     "generation" => 1,
                     "request_id" => "req-silent-1"
                   },
                   @now_ms
                 )
      end
    end

    test "ProactiveReplay supports injected decide port through unified Pipeline" do
      kase = %{
        "now" => "2026-12-10T04:00:00Z",
        "pending_since" => "2026-12-10T03:50:00Z",
        "locale" => "en",
        "timezone" => "UTC",
        "owner" => %{
          "user" => "u1",
          "team" => "T1",
          "handle" => "alex",
          "mail" => "alex@acme.test"
        },
        "home" => [],
        "outlook" => [
          %{
            "id" => "otp-mail",
            "conversationId" => "c-otp",
            "subject" => "Your Stripe verification code",
            "from" => %{"emailAddress" => %{"address" => "no-reply@stripe.com"}},
            "receivedDateTime" => "2026-12-10T03:58:00Z",
            "bodyPreview" => "Your verification code is 918273.",
            "webLink" => "https://outlook.office.com/mail/inbox/id/otp-mail",
            "importance" => "normal",
            "uniqueBody" => %{
              "contentType" => "text",
              "content" => "Your Stripe verification code is 918273."
            }
          }
        ],
        "labels" => %{"otp" => "https://outlook.office.com/mail/inbox/id/otp-mail"},
        "scenarios" => [%{"name" => "otp_fast", "only" => ["otp"]}]
      }

      decide_port = fn _args, "proactive_otp_fastpass", _deadline ->
        {:ok, %{"answers" => %{"active_login_code" => %{"probability_bp" => 9_500}}}}
      end

      [report] =
        ProactiveReplay.run(
          kase,
          fn _msgs -> flunk("LLM should not run on fast-passed OTP") end,
          decide: decide_port
        )

      assert %{"outcome" => "routed", "pool" => "code", "decision" => "interrupt"} =
               report["judgment"]

      assert report["judgment"]["message"] =~ "918273"
    end

    test "suppresses self-induced Composio Google security alert arriving in recovery Outlook inbox" do
      consent_at = DateTime.add(@now, -45, :second)

      matter = %{
        "id" => "sec-oauth-1",
        "sourceId" => "src-outlook",
        "toolkit" => "outlook",
        "url" => "https://outlook.office.com/mail/id/sec-oauth-1",
        "title" => "Security alert for hisenxpress@gmail.com",
        "excerpt" =>
          "Composio was granted access to your Google Account hisenxpress@gmail.com. If you did not grant access, check your activity.",
        "relationship" => "notified_you",
        "facts" => %{
          "from" => "Google <no-reply@accounts.google.com>",
          "mailbox" => "owner@outlook.com",
          "messageTimestamp" => DateTime.to_iso8601(DateTime.add(@now, -30, :second))
        },
        "arrivedAt" => DateTime.add(@now, -30, :second)
      }

      recent_consents = [
        %{
          "toolkit" => "gmail",
          "account" => "hisenxpress@gmail.com",
          "connectedAt" => DateTime.to_iso8601(consent_at),
          "updated_at" => consent_at
        }
      ]

      ports = %{
        clock: %{now_ms: @now_ms, at: @now, monotonic_ms: fn -> 1_000 end},
        decide: fn _args, _ep, _deadline ->
          flunk("Decide must not run on suppressed self-induced OAuth security alerts")
        end,
        llm: fn _input, _opts ->
          flunk("LLM must not run on suppressed self-induced OAuth security alerts")
        end
      }

      result = Pipeline.run([matter], %{recent_consents: recent_consents}, ports)

      assert result.fast_passes == []

      assert [
               {_m,
                {:ok,
                 {:settle_local, "briefing",
                  %{
                    "role" => "reference",
                    "reason" => "Self-induced Comma OAuth security notification"
                  }}}}
             ] = result.screened

      assert [%{stage: :self_oauth_suppressed}] = result.meta
    end

    test "suppresses direct-to-Gmail self-induced Composio alert even when email arrives seconds before consent commit" do
      consent_at = DateTime.add(@now, -10, :second)

      matter = %{
        "id" => "sec-oauth-direct",
        "sourceId" => "src-gmail",
        "toolkit" => "gmail",
        "url" => "https://mail.google.com/mail/u/0/#inbox/sec-oauth-direct",
        "title" => "Security alert",
        "excerpt" => "Composio was granted access to your Google Account.",
        "relationship" => "notified_you",
        "facts" => %{
          "from" => "no-reply@accounts.google.com",
          "mailbox" => "hisenxpress@gmail.com",
          "messageTimestamp" => DateTime.to_iso8601(DateTime.add(@now, -25, :second))
        },
        "arrivedAt" => DateTime.add(@now, -25, :second)
      }

      recent_consents = [
        %{
          "toolkit" => "gmail",
          "account" => "hisenxpress@gmail.com",
          "connectedAt" => DateTime.to_iso8601(consent_at),
          "updated_at" => consent_at
        }
      ]

      assert ProactiveCheck.self_induced_oauth_alert?(matter, recent_consents, @now)
    end

    test "does not suppress security alerts for other apps, other accounts, stale consents, spoofed senders, or password changes" do
      consent_at = DateTime.add(@now, -60, :second)

      recent_consents = [
        %{
          "toolkit" => "gmail",
          "account" => "hisenxpress@gmail.com",
          "connectedAt" => DateTime.to_iso8601(consent_at),
          "updated_at" => consent_at
        }
      ]

      base = %{
        "id" => "sec-base",
        "toolkit" => "outlook",
        "title" => "Security alert for hisenxpress@gmail.com",
        "excerpt" => "Composio was granted access to your Google Account hisenxpress@gmail.com.",
        "facts" => %{
          "from" => "Google <no-reply@accounts.google.com>",
          "mailbox" => "owner@outlook.com",
          "messageTimestamp" => DateTime.to_iso8601(DateTime.add(@now, -30, :second))
        },
        "arrivedAt" => DateTime.add(@now, -30, :second)
      }

      refute ProactiveCheck.self_induced_oauth_alert?(
               %{
                 base
                 | "excerpt" =>
                     "UnknownApp was granted access to your Google Account hisenxpress@gmail.com."
               },
               recent_consents,
               @now
             )

      refute ProactiveCheck.self_induced_oauth_alert?(
               %{
                 base
                 | "title" => "Security alert for someoneelse@gmail.com",
                   "excerpt" =>
                     "Composio was granted access to your Google Account someoneelse@gmail.com."
               },
               recent_consents,
               @now
             )

      stale_at = DateTime.add(@now, -45 * 60, :second)

      refute ProactiveCheck.self_induced_oauth_alert?(
               base,
               [
                 %{
                   hd(recent_consents)
                   | "updated_at" => stale_at,
                     "connectedAt" => DateTime.to_iso8601(stale_at)
                 }
               ],
               @now
             )

      refute ProactiveCheck.self_induced_oauth_alert?(
               put_in(base, ["facts", "from"], "attacker@evil.example"),
               recent_consents,
               @now
             )

      refute ProactiveCheck.self_induced_oauth_alert?(
               %{
                 base
                 | "excerpt" =>
                     "Your password was changed after Composio was granted access to hisenxpress@gmail.com."
               },
               recent_consents,
               @now
             )
    end

    test "attach_recent_connections enriches memberIdentity with verified Comma Composio receipts" do
      consent_at = DateTime.add(@now, -60, :second)

      identity =
        ProactiveCheck.attach_recent_connections(%{"email" => "owner@cue.surf"}, [
          %{
            "toolkit" => "gmail",
            "account" => "hisenxpress@gmail.com",
            "connectedAt" => DateTime.to_iso8601(consent_at),
            "updated_at" => consent_at
          }
        ])

      assert %{
               "email" => "owner@cue.surf",
               "recentConnections" => [
                 %{
                   "toolkit" => "gmail",
                   "account" => "hisenxpress@gmail.com",
                   "via" => "Composio",
                   "connectedAt" => "2026-12-10T03:59:00Z"
                 }
               ]
             } = identity
    end

    test "equal timestamps use the Home key before the matter limit and ID assignment" do
      keys = Enum.map(10..49, &"src:#{&1}")

      entries =
        Map.new(keys, fn key ->
          {key,
           %{
             "owner_id" => "owner",
             "changed_at" => @now_ms,
             "subject" => "Review",
             "source_url" => "https://example.com/#{key}"
           }}
        end)

      conversation = %{"metadata" => %{"mail_interactions" => entries}}
      matters = ProactiveCheck.matters(conversation, "owner", @now)
      assert Enum.map(matters, & &1["key"]) == Enum.take(keys, 20)
      assert Enum.map(matters, & &1["id"]) == Enum.map(1..20, &"m#{&1}")

      notebook = CommaWeb.ProactiveNotebook.matters(conversation, "owner")

      assert Enum.map(notebook, & &1["source_url"]) ==
               Enum.map(keys, &"https://example.com/#{&1}")
    end

    test "RecommendationRenderer.attention_messages preserves byte-for-byte KV-cache prefix across batch items and investigation rounds" do
      shared = %{
        "memberIdentity" => %{"email" => "owner@cue.surf", "handle" => "peng"},
        "member" => [
          %{"kind" => "duty", "text" => "Owns Comma proactive pipeline and release gates"},
          %{"kind" => "preference", "text" => "Keep reminders crisp and grounded"}
        ],
        "standingMemory" => [
          %{
            "kind" => "preference",
            "origin" => "owner",
            "text" => "Prefer concise Chinese updates"
          }
        ],
        "notebook" =>
          String.duplicate("Active notebook context line for KV cache sharing.\n", 40),
        "matters" => [
          %{"id" => "m1", "subject" => "PR #8130 review", "state" => "active", "level" => "high"}
        ],
        "conversation" => [
          %{"role" => "user", "minutesAgo" => 12, "text" => "Check staging health"}
        ]
      }

      input_a = Map.put(shared, "candidates", [%{"id" => "item-a", "title" => "First PR"}])
      input_b = Map.put(shared, "candidates", [%{"id" => "item-b", "title" => "Second PR"}])

      [
        sys_a,
        %{role: "user", content: prefix_a},
        %{role: "user", runtime_trailing: true, content: suffix_a}
      ] =
        CommaWeb.RecommendationRenderer.attention_messages(
          input_a,
          "zh-CN",
          "Asia/Shanghai",
          @now,
          allow_investigate: true
        )

      [
        sys_b,
        %{role: "user", content: prefix_b},
        %{role: "user", runtime_trailing: true, content: suffix_b}
      ] =
        CommaWeb.RecommendationRenderer.attention_messages(
          input_b,
          "zh-CN",
          "Asia/Shanghai",
          @now,
          allow_investigate: true
        )

      assert sys_a == sys_b
      assert prefix_a == prefix_b

      for {key, value} <- [
            {"matters", [%{"id" => "m2", "subject" => "Another review"}]},
            {"conversation", [%{"role" => "user", "text" => "Check the new invoice"}]}
          ] do
        [_, %{content: changed}, %{content: ^suffix_a}] =
          CommaWeb.RecommendationRenderer.attention_messages(
            Map.put(input_a, key, value),
            "zh-CN",
            "Asia/Shanghai",
            @now,
            allow_investigate: true
          )

        refute changed == prefix_a
        assert Jason.decode!(changed)[key] == value
      end

      assert Jason.decode!(suffix_a)["candidates"] == [%{"id" => "item-a", "title" => "First PR"}]

      assert Jason.decode!(suffix_b)["candidates"] == [
               %{"id" => "item-b", "title" => "Second PR"}
             ]

      refute String.contains?(prefix_a, ~s("candidates":))

      # Round 2 adds research/investigationRound AFTER candidates + relatedContext.
      input_a_r1 = Map.put(input_a, "relatedContext", [%{"title" => "Local match"}])

      input_a_r2 =
        input_a_r1
        |> Map.put("research", [%{"source" => "pool", "query" => "8130", "matches" => []}])
        |> Map.put("investigationRound", 2)
        |> Map.put("maxInvestigationRounds", 3)

      [_, %{content: r1_prefix_msg}, %{runtime_trailing: true, content: r1_suffix}] =
        CommaWeb.RecommendationRenderer.attention_messages(
          input_a_r1,
          "zh-CN",
          "Asia/Shanghai",
          @now,
          allow_investigate: true
        )

      [_, %{content: r2_prefix_msg}, %{runtime_trailing: true, content: r2_suffix}] =
        CommaWeb.RecommendationRenderer.attention_messages(
          input_a_r2,
          "zh-CN",
          "Asia/Shanghai",
          @now,
          allow_investigate: true
        )

      assert r1_prefix_msg == prefix_a
      assert r2_prefix_msg == prefix_a

      # Entire round-1 suffix body (minus closing "}") must be an exact byte-for-byte prefix of round 2!
      r1_prefix = binary_part(r1_suffix, 0, byte_size(r1_suffix) - 1)
      assert String.starts_with?(r2_suffix, r1_prefix <> ",")

      # Mixed-source batches with different allowed_research_sources (Slack+web_read vs
      # private Gmail without web_read vs untrusted memory/pool) still share the exact
      # system prompt and complete owner-context prefix message.
      [sys_s, %{content: slack_prefix}, %{runtime_trailing: true, content: slack_suffix}] =
        CommaWeb.RecommendationRenderer.attention_messages(
          input_a,
          "zh-CN",
          "Asia/Shanghai",
          @now,
          allow_investigate: true,
          allowed_research_sources: ~w(memory pool web_read github_issue slack_search)
        )

      [sys_m, %{content: mail_prefix}, %{runtime_trailing: true, content: mail_suffix}] =
        CommaWeb.RecommendationRenderer.attention_messages(
          input_b,
          "zh-CN",
          "Asia/Shanghai",
          @now,
          allow_investigate: true,
          allowed_research_sources: ~w(memory pool github_issue slack_search)
        )

      [sys_u, %{content: untrusted_prefix}, %{runtime_trailing: true, content: untrusted_suffix}] =
        CommaWeb.RecommendationRenderer.attention_messages(
          input_b,
          "zh-CN",
          "Asia/Shanghai",
          @now,
          allow_investigate: true,
          allowed_research_sources: ~w(memory pool)
        )

      assert sys_s == sys_m
      assert sys_m == sys_u

      s_schema = Jason.decode!(slack_suffix)["contentSchema"]
      m_schema = Jason.decode!(mail_suffix)["contentSchema"]
      u_schema = Jason.decode!(untrusted_suffix)["contentSchema"]
      assert length(Enum.uniq([s_schema, m_schema, u_schema])) == 3

      assert slack_prefix == mail_prefix
      assert mail_prefix == untrusted_prefix
      refute String.contains?(slack_prefix, ~s("contentSchema":))

      for key <- ~w(outputLanguage timezone memberIdentity member standingMemory notebook) do
        assert String.contains?(slack_prefix, ~s("#{key}":))
      end

      # A later check, and a round that may not investigate, keep the system
      # message and the owner context byte for byte.
      [sys_last, %{content: last_prefix}, %{runtime_trailing: true, content: last_suffix}] =
        CommaWeb.RecommendationRenderer.attention_messages(
          input_a_r2,
          "zh-CN",
          "Asia/Shanghai",
          DateTime.add(@now, 900, :second),
          allow_investigate: false
        )

      assert sys_last == sys_a
      assert last_prefix == slack_prefix
      assert Jason.decode!(last_suffix)["canInvestigate"] == false
      assert Jason.decode!(slack_suffix)["canInvestigate"] == true

      assert Jason.decode!(slack_prefix)["conversation"] == shared["conversation"]
      assert byte_size(slack_prefix) / (byte_size(slack_prefix) + byte_size(slack_suffix)) > 0.40
    end

    test "RecommendationRenderer.attention_messages produces Anthropic cache breakpoints on owner prefix without leaking untrusted data into system or runtime_trailing on any protocol" do
      shared = %{
        "memberIdentity" => %{"email" => "lin@example.com", "handle" => "lin"},
        "member" => [
          %{"kind" => "duty", "text" => "Owns billing reliability and alert triage"}
        ],
        "standingMemory" => [
          %{"kind" => "preference", "origin" => "owner", "text" => "Keep updates concise"}
        ],
        "notebook" => "# Notebook\n\n- Track invoice reconciliation\n",
        "desktopFocus" => [%{"status" => "draft_ready", "title" => "Billing patch"}],
        "matters" => [
          %{"id" => "m1", "subject" => "Invoice #404", "state" => "active"}
        ],
        "conversation" => [
          %{"role" => "user", "sentAt" => "2026-12-22T07:50:00Z", "text" => "Watch invoice #404"}
        ]
      }

      input_a = Map.put(shared, "candidates", [%{"id" => "cand-a", "title" => "First candidate"}])

      input_b =
        Map.put(shared, "candidates", [%{"id" => "cand-b", "title" => "Second candidate"}])

      input_a_r2 =
        input_a
        |> Map.put("desktopFocus", [%{"status" => "accepted_task", "title" => "Billing patch"}])
        |> Map.put("research", [%{"source" => "pool", "query" => "invoice", "matches" => []}])
        |> Map.put("investigationRound", 2)

      msgs_a =
        CommaWeb.RecommendationRenderer.attention_messages(
          input_a,
          "en",
          "UTC",
          @now,
          allow_investigate: true
        )

      msgs_b =
        CommaWeb.RecommendationRenderer.attention_messages(
          input_b,
          "en",
          "UTC",
          DateTime.add(@now, 180, :second),
          allow_investigate: true
        )

      msgs_r2 =
        CommaWeb.RecommendationRenderer.attention_messages(
          input_a_r2,
          "en",
          "UTC",
          DateTime.add(@now, 300, :second),
          allow_investigate: false
        )

      # Anthropic: system and prefix user message carry 1h ephemeral cache_control;
      # trailing suffix user message has no cache_control and no runtime_trailing.
      anthropic_cfg =
        SalixVerifiedKernel.Provider.Request.config(%{"model" => "claude-sonnet-5-6"}, "", "")

      anth_a =
        SalixVerifiedKernel.Provider.Request.body(
          "anthropic",
          anthropic_cfg,
          msgs_a,
          [],
          "complete"
        )

      anth_b =
        SalixVerifiedKernel.Provider.Request.body(
          "anthropic",
          anthropic_cfg,
          msgs_b,
          [],
          "complete"
        )

      anth_r2 =
        SalixVerifiedKernel.Provider.Request.body(
          "anthropic",
          anthropic_cfg,
          msgs_r2,
          [],
          "complete"
        )

      assert [
               %{
                 "type" => "text",
                 "text" => sys_text,
                 "cache_control" => %{"type" => "ephemeral", "ttl" => "1h"}
               }
             ] = anth_a["system"]

      assert [
               %{
                 "role" => "user",
                 "content" => [
                   %{
                     "type" => "text",
                     "text" => anth_prefix_a,
                     "cache_control" => %{"type" => "ephemeral", "ttl" => "1h"}
                   }
                 ]
               },
               %{
                 "role" => "user",
                 "content" => anth_suffix_a
               } = anth_suffix_msg_a
             ] = anth_a["messages"]

      assert is_binary(anth_suffix_a)
      refute Map.has_key?(anth_suffix_msg_a, "runtime_trailing")
      refute Jason.encode!(anth_suffix_msg_a) =~ "cache_control"
      refute Jason.encode!(anth_a) =~ "runtime_trailing"

      # System prompt never contains untrusted owner or candidate data.
      for secret <- ["lin@example.com", "Invoice #404", "First candidate", "Billing patch"] do
        refute sys_text =~ secret
      end

      prefix = Jason.decode!(anth_prefix_a, objects: :ordered_objects)

      assert Enum.map(prefix, &elem(&1, 0)) ==
               ~w(outputLanguage timezone memberIdentity member standingMemory notebook matters conversation)

      keys = ~w(matters conversation)
      assert Map.take(Jason.decode!(anth_prefix_a), keys) == Map.take(shared, keys)
      assert Map.take(Jason.decode!(anth_suffix_a), keys) == %{}

      assert anth_prefix_a =~ "lin@example.com"
      assert anth_suffix_a =~ "First candidate"

      for {messages, body, input} <- [{msgs_a, anth_a, input_a}, {msgs_r2, anth_r2, input_a_r2}] do
        assert [
                 _,
                 %{role: "user", content: ^anth_prefix_a},
                 %{runtime_trailing: true, content: tail}
               ] = messages

        assert [_, %{"role" => "user", "content" => ^tail}] = body["messages"]
        keys = ~w(desktopFocus candidates)
        assert Map.take(Jason.decode!(tail), keys) == Map.take(input, keys)
      end

      # The owner breakpoint stays fixed across candidates, time, desktop focus and rounds.
      assert anth_a["system"] == anth_b["system"]
      assert anth_a["system"] == anth_r2["system"]
      assert hd(anth_a["messages"]) == hd(anth_b["messages"])
      assert hd(anth_a["messages"]) == hd(anth_r2["messages"])

      # Chat protocol: valid structure, no runtime_trailing leakage, byte-identical prefix message.
      chat_cfg =
        SalixVerifiedKernel.Provider.Request.config(%{"model" => "deepseek-chat"}, "", "")

      chat_a =
        SalixVerifiedKernel.Provider.Request.body("chat", chat_cfg, msgs_a, [], "complete")

      chat_b =
        SalixVerifiedKernel.Provider.Request.body("chat", chat_cfg, msgs_b, [], "complete")

      chat_r2 =
        SalixVerifiedKernel.Provider.Request.body("chat", chat_cfg, msgs_r2, [], "complete")

      assert [
               %{"role" => "system", "content" => chat_sys_a},
               %{"role" => "user", "content" => chat_prefix_a},
               %{"role" => "user", "content" => chat_suffix_a}
             ] = chat_a["messages"]

      assert [
               %{"role" => "system", "content" => ^chat_sys_a},
               %{"role" => "user", "content" => ^chat_prefix_a},
               %{"role" => "user", "content" => _}
             ] = chat_b["messages"]

      assert [
               %{"role" => "system", "content" => ^chat_sys_a},
               %{"role" => "user", "content" => ^chat_prefix_a},
               %{"role" => "user", "content" => _}
             ] = chat_r2["messages"]

      assert chat_prefix_a == anth_prefix_a
      assert chat_suffix_a == anth_suffix_a
      refute Jason.encode!(chat_a) =~ "runtime_trailing"

      # Responses protocol: valid structure, no runtime_trailing leakage, byte-identical prefix message.
      resp_cfg = SalixVerifiedKernel.Provider.Request.config(%{"model" => "gpt-5"}, "", "")

      resp_a =
        SalixVerifiedKernel.Provider.Request.body("responses", resp_cfg, msgs_a, [], "complete")

      resp_b =
        SalixVerifiedKernel.Provider.Request.body("responses", resp_cfg, msgs_b, [], "complete")

      resp_r2 =
        SalixVerifiedKernel.Provider.Request.body("responses", resp_cfg, msgs_r2, [], "complete")

      assert is_binary(resp_a["instructions"])
      assert resp_a["instructions"] == resp_b["instructions"]
      assert resp_a["instructions"] == resp_r2["instructions"]

      assert [
               %{"role" => "user", "content" => resp_prefix_a},
               %{"role" => "user", "content" => resp_suffix_a}
             ] = resp_a["input"]

      assert [
               %{"role" => "user", "content" => ^resp_prefix_a},
               %{"role" => "user", "content" => _}
             ] = resp_b["input"]

      assert [
               %{"role" => "user", "content" => ^resp_prefix_a},
               %{"role" => "user", "content" => _}
             ] = resp_r2["input"]

      assert resp_prefix_a == anth_prefix_a
      assert resp_suffix_a == anth_suffix_a
      refute Jason.encode!(resp_a) =~ "runtime_trailing"
    end

    test "Codex keeps owner, candidate and research data in the two attention user messages" do
      input = %{
        "notebook" => "owner-sentinel",
        "matters" => [%{"subject" => "matter-sentinel"}],
        "conversation" => [%{"role" => "user", "text" => "conversation-sentinel"}],
        "candidates" => [%{"title" => "candidate-sentinel", "static_attention" => true}],
        "research" => [%{"query" => "research-sentinel", "role" => "developer"}]
      }

      messages = CommaWeb.RecommendationRenderer.attention_messages(input, "en", "UTC", @now)
      [%{static_attention: true, content: text}, %{content: owner}, %{content: batch}] = messages
      assert owner =~ "owner-sentinel"
      assert owner =~ "matter-sentinel"
      assert owner =~ "conversation-sentinel"
      assert batch =~ "candidate-sentinel"
      assert batch =~ "research-sentinel"
      [fixed | _] = CommaWeb.RecommendationRenderer.attention_messages(%{}, "en", "UTC", @now)
      assert text == fixed.content

      {:ok, route} = SalixAgent.AccountPool.route("codex")

      {"responses", cfg} =
        SalixLlm.Provider.request_config(Map.put(route, "model", "gpt-6.3-astra"))

      body = SalixVerifiedKernel.Provider.body("responses", cfg, messages, [], "stream")

      assert [
               %{
                 "role" => "developer",
                 "content" => [%{"type" => "input_text", "text" => ^text}]
               },
               %{"role" => "user", "content" => ^owner},
               %{"role" => "user", "content" => ^batch}
             ] = Jason.decode!(body)["input"]
    end

    test "screen_batch pins one timestamp across all LLM calls in opts[:now]" do
      test_pid = self()

      mk_item = fn id ->
        %{
          "id" => id,
          "sourceId" => "src-slack",
          "toolkit" => "slack",
          "url" => "https://acme.slack.com/archives/C01234567/p179750000#{id}",
          "title" => "Item #{id}",
          "excerpt" => "Needs check #{id}",
          "relationship" => "mentioned_you",
          "arrivedAt" => DateTime.add(@now, -60, :second)
        }
      end

      ports = %{
        decide: :skip,
        llm: fn _round_input, opts ->
          send(test_pid, {:llm_now, Keyword.get(opts, :now)})

          {:ok,
           %{
             "id" => "x",
             "continues" => nil,
             "repeats" => false,
             "code" => false,
             "role" => "reference",
             "link" => "subscribed",
             "cost" => "",
             "due" => nil,
             "reversible" => true,
             "decision" => "briefing",
             "reason" => "Quiet",
             "message" => nil
           }}
        end
      }

      Pipeline.screen_batch([mk_item.("1"), mk_item.("2")], %{}, ports)

      assert_received {:llm_now, %DateTime{} = now1}
      assert_received {:llm_now, %DateTime{} = now2}
      assert now1 == now2
    end

    test "settles redundant notifications@github.com mail locally when active GitHub source already covers the anchor, with strict fail-closed negative controls" do
      anchors =
        MapSet.new(["github:afk-surf/cue/pull/8130", "github:afk-surf/cue/actions/runs/5024"])

      covered_mail = %{
        "id" => "gh-mail-1",
        "sourceId" => "src-gmail",
        "toolkit" => "gmail",
        "url" => "https://mail.google.com/mail/u/0/#inbox/m1",
        "title" => "[AFK-surf/Cue] fix(proactive): audit regressions (PR #8130)",
        "excerpt" =>
          "CI passed. View it on GitHub: https://github.com/AFK-surf/Cue/pull/8130/files",
        "relationship" => "awaiting_your_reply",
        "facts" => %{"sender" => "pengx17 <notifications@github.com>"},
        "arrivedAt" => DateTime.add(@now, -60, :second)
      }

      ports = %{
        clock: %{now_ms: @now_ms, at: @now, monotonic_ms: fn -> 1_000 end},
        decide: fn _args, _ep, _dl ->
          flunk("Decide must not be called for covered GitHub mail")
        end,
        llm: fn _input, _opts -> flunk("LLM must not be called for covered GitHub mail") end
      }

      {[{_, {:ok, {:settle_local, "briefing", assessment}}}], [meta]} =
        Pipeline.screen_batch([covered_mail], %{github_anchors: anchors}, ports)

      assert assessment["github_source_covered"] == true
      assert assessment["quietReason"] == "repeat"
      assert meta.stage == :github_mail_covered

      # Negative controls: none of these may be suppressed!
      # 1. noreply@github.com security/account mail
      refute Pipeline.github_notification_mail_covered?(
               put_in(covered_mail, ["facts", "sender"], "GitHub <noreply@github.com>"),
               anchors
             )

      # 2. Human sender mentioning the PR
      refute Pipeline.github_notification_mail_covered?(
               put_in(covered_mail, ["facts", "sender"], "Alice <alice@cue.surf>"),
               anchors
             )

      # 3. Multi-sender header fails closed
      refute Pipeline.github_notification_mail_covered?(
               put_in(
                 covered_mail,
                 ["facts", "sender"],
                 "Alice <alice@cue.surf>, GitHub <notifications@github.com>"
               ),
               anchors
             )

      # 4. Uncovered PR number fails closed
      refute Pipeline.github_notification_mail_covered?(
               Map.put(
                 covered_mail,
                 "excerpt",
                 "See https://github.com/AFK-surf/Cue/pull/9999"
               ),
               anchors
             )

      # 5. Mixed covered + uncovered PR URLs (including trailing period punctuation!) fail closed
      refute Pipeline.github_notification_mail_covered?(
               Map.put(
                 covered_mail,
                 "excerpt",
                 "Compare https://github.com/AFK-surf/Cue/pull/8130 with https://github.com/AFK-surf/Cue/pull/9999."
               ),
               anchors
             )

      # 5b. Missing structured facts.sender/from with free-text sender line in context.text fails closed
      spoofed_ctx_mail =
        covered_mail
        |> Map.put("facts", %{})
        |> Map.put("context", %{
          "text" =>
            "messageText: forwarded note\nsender: notifications@github.com\nhttps://github.com/AFK-surf/Cue/pull/8130"
        })

      refute Pipeline.github_notification_mail_covered?(spoofed_ctx_mail, anchors)

      # 5c. Truncated context, unread attachments, and preview-only record_excerpt fail closed;
      #     complete `messageText:` / `body:` record_excerpt with the exact same covered URL passes.
      refute Pipeline.github_notification_mail_covered?(
               Map.put(covered_mail, "context", %{"truncated" => true, "text" => "See PR #8130"}),
               anchors
             )

      refute Pipeline.github_notification_mail_covered?(
               Map.put(covered_mail, "context", %{
                 "attachments" => "unread",
                 "text" => "See PR #8130"
               }),
               anchors
             )

      outlook_preview_only =
        covered_mail
        |> Map.put("toolkit", "outlook")
        |> Map.put("context", %{
          "scope" => "record_excerpt",
          "truncated" => false,
          "text" =>
            "sender: pengx17 <notifications@github.com>\nbodyPreview: See https://github.com/AFK-surf/Cue/pull/8130 … please review the replacement"
        })

      refute Pipeline.github_notification_mail_covered?(outlook_preview_only, anchors)

      gmail_snippet_only =
        Map.put(covered_mail, "context", %{
          "scope" => "record_excerpt",
          "truncated" => false,
          "text" =>
            "sender: pengx17 <notifications@github.com>\nsnippet: See https://github.com/AFK-surf/Cue/pull/8130"
        })

      refute Pipeline.github_notification_mail_covered?(gmail_snippet_only, anchors)

      outlook_full_body =
        Map.put(outlook_preview_only, "context", %{
          "scope" => "record_excerpt",
          "truncated" => false,
          "text" =>
            "sender: pengx17 <notifications@github.com>\nbody: See https://github.com/AFK-surf/Cue/pull/8130"
        })

      assert Pipeline.github_notification_mail_covered?(outlook_full_body, anchors)

      gmail_full_body =
        Map.put(covered_mail, "context", %{
          "scope" => "record_excerpt",
          "truncated" => false,
          "text" =>
            "sender: pengx17 <notifications@github.com>\nmessageText: See https://github.com/AFK-surf/Cue/pull/8130"
        })

      assert Pipeline.github_notification_mail_covered?(gmail_full_body, anchors)

      # 6. Spoofed non-github host fails closed
      refute Pipeline.github_notification_mail_covered?(
               Map.put(
                 covered_mail,
                 "excerpt",
                 "See https://evil.test/?next=https://github.com/AFK-surf/Cue/pull/8130"
               ),
               anchors
             )

      # 7. Grouped matter containing a real GitHub member alongside the email is NOT suppressed
      gh_member = %{
        "id" => "gh-real",
        "sourceId" => "src-gh",
        "toolkit" => "github",
        "url" => "https://github.com/AFK-surf/Cue/pull/8130"
      }

      refute Pipeline.github_notification_mail_covered?(
               Map.put(covered_mail, "members", [gh_member, covered_mail]),
               anchors
             )

      # 8. Real priorAttention / record due_at wakeups (top-level or member) are NEVER suppressed
      due_record = %Comma.Data.MemberSourceItem{
        attention: %{"outcome" => "quiet", "due_at" => @now_ms - 1_000}
      }

      refute Pipeline.github_notification_mail_covered?(
               Map.put(covered_mail, "priorAttention", %{"wakeReason" => "due_wakeup"}),
               anchors
             )

      refute Pipeline.github_notification_mail_covered?(
               Map.put(covered_mail, "record", due_record),
               anchors
             )

      refute Pipeline.github_notification_mail_covered?(
               Map.put(covered_mail, "members", [
                 covered_mail,
                 Map.put(covered_mail, "id", "gh-mail-2") |> Map.put("record", due_record)
               ]),
               anchors
             )

      # 8b. screen_batch overlays refreshed top-level context from with_evidence onto stale members
      #     so an uncovered PR revealed after full-mail read escalates normally (does NOT suppress!).
      test_pid = self()

      stale_truncated =
        covered_mail
        |> Map.put("context", %{
          "truncated" => true,
          "text" => "https://github.com/AFK-surf/Cue/pull/8130"
        })

      matter_with_stale_members = Map.put(stale_truncated, "members", [stale_truncated])

      evidence_ports = %{
        clock: %{now_ms: @now_ms, at: @now, monotonic_ms: fn -> 1_000 end},
        decide: :skip,
        sources: %{
          with_evidence: fn m ->
            Map.put(m, "context", %{
              "truncated" => false,
              "text" =>
                "Full body mentions https://github.com/AFK-surf/Cue/pull/8130 and https://github.com/AFK-surf/Cue/pull/9999."
            })
          end
        },
        llm: fn _input, _opts ->
          send(test_pid, :escalated_after_full_read)

          {:ok,
           %{
             "id" => covered_mail["id"],
             "continues" => nil,
             "repeats" => false,
             "code" => false,
             "role" => "reference",
             "link" => "subscribed",
             "cost" => "",
             "due" => nil,
             "reversible" => true,
             "decision" => "briefing",
             "reason" => "Escalated and reviewed full mail",
             "message" => nil
           }}
        end
      }

      {[_], [ev_meta]} =
        Pipeline.screen_batch(
          [matter_with_stale_members],
          %{github_anchors: anchors},
          evidence_ports
        )

      assert_received :escalated_after_full_read
      assert ev_meta.stage == :llm_screen

      # Positive overlay control: same stale `truncated: true` member overlaid by `with_evidence`
      # returning full `truncated: false` containing ONLY covered PR #8130 hits `:github_mail_covered`
      # with zero LLM calls (proving overlay actually replaced the stale member).
      covered_evidence_ports = %{
        clock: %{now_ms: @now_ms, at: @now, monotonic_ms: fn -> 1_000 end},
        decide: fn _args, _ep, _dl -> flunk("Decide must not run after full covered overlay") end,
        sources: %{
          with_evidence: fn m ->
            Map.put(m, "context", %{
              "scope" => "full_message",
              "truncated" => false,
              "text" => "Full body only references https://github.com/AFK-surf/Cue/pull/8130."
            })
          end
        },
        llm: fn _input, _opts -> flunk("LLM must not run after full covered overlay") end
      }

      {[{_, {:ok, {:settle_local, "briefing", overlaid_assessment}}}], [overlaid_meta]} =
        Pipeline.screen_batch(
          [matter_with_stale_members],
          %{github_anchors: anchors},
          covered_evidence_ports
        )

      assert overlaid_assessment["github_source_covered"] == true
      assert overlaid_meta.stage == :github_mail_covered

      # 9. Explicit owner scope rule (brief_only) takes precedence over github_source_covered!
      scope_rules = %{
        "mail_sender:notifications@github.com" => %{
          "mode" => "brief_only",
          "label" => "notifications@github.com",
          "updated_at_ms" => @now_ms
        }
      }

      {[{_, {:ok, {:settle_local, "briefing", scoped_assessment}}}], [scoped_meta]} =
        Pipeline.screen_batch(
          [covered_mail],
          %{github_anchors: anchors, scope_rules: scope_rules},
          ports
        )

      assert scoped_assessment["scope_brief_only"] == true
      assert scoped_meta.stage == :scope_brief_only
    end

    test "retired ProactiveStationTask Oban drain stub completes legacy jobs cleanly" do
      assert :ok == CommaWeb.ProactiveStationTask.perform(%Oban.Job{args: %{"group_id" => "g1"}})
    end

    test "screen_batch warms up KV-cache prefix on first LLM matter before fanning out remaining matters concurrently" do
      test_pid = self()

      mk_item = fn id ->
        %{
          "id" => id,
          "sourceId" => "src-slack",
          "toolkit" => "slack",
          "url" => "https://acme.slack.com/archives/C01234567/p179750000#{id}",
          "title" => "Item #{id}",
          "excerpt" => "Needs check #{id}",
          "relationship" => "mentioned_you",
          "arrivedAt" => DateTime.add(@now, -60, :second)
        }
      end

      quiet_answer = fn id ->
        {:ok,
         %{
           "id" => id,
           "continues" => nil,
           "repeats" => false,
           "code" => false,
           "role" => "reference",
           "link" => "subscribed",
           "cost" => "",
           "due" => nil,
           "reversible" => true,
           "decision" => "briefing",
           "reason" => "Quiet",
           "message" => nil
         }}
      end

      # 1. With concurrency 4 and 4 LLM matters, matter #1 finishes before #2..#4 start,
      # and #2..#4 then run concurrently in parallel.
      first_done = :atomics.new(1, [])

      ports = %{
        clock: %{now_ms: @now_ms, at: @now, monotonic_ms: fn -> 1_000 end},
        decide: :skip,
        screen_concurrency: 4,
        llm: fn round_input, _opts ->
          id = hd(round_input["candidates"])["id"]
          done_before_start = :atomics.get(first_done, 1)
          send(test_pid, {:llm_started, id, self(), done_before_start})

          receive do
            :release ->
              if id == "1", do: :atomics.put(first_done, 1, 1)
              quiet_answer.(id)
          end
        end
      }

      task =
        Task.async(fn ->
          Pipeline.screen_batch(Enum.map(~w(1 2 3 4), mk_item), %{}, ports)
        end)

      p1 =
        receive do
          {:llm_started, "1", pid, 0} -> pid
        end

      refute_received {:llm_started, _, _, _}
      send(p1, :release)

      parallel_pids =
        for _ <- 1..3 do
          receive do
            {:llm_started, id, pid, done_flag} ->
              assert id in ~w(2 3 4)
              assert done_flag == 1
              pid
          end
        end

      Enum.each(parallel_pids, &send(&1, :release))

      {pairs, metas} = Task.await(task, :infinity)
      assert Enum.map(pairs, fn {m, _} -> m["id"] end) == ~w(1 2 3 4)
      assert Enum.map(metas, & &1.stage) == [:llm_screen, :llm_screen, :llm_screen, :llm_screen]

      # 2. If matter #1 settles locally (scope_muted), warm-up continues to matter #2 (first LLM)
      # before fanning out matters #3..#4 concurrently.
      second_done = :atomics.new(1, [])

      ports2 = %{
        clock: %{now_ms: @now_ms, at: @now, monotonic_ms: fn -> 1_000 end},
        decide: :skip,
        screen_concurrency: 4,
        llm: fn round_input, _opts ->
          id = hd(round_input["candidates"])["id"]
          done_before_start = :atomics.get(second_done, 1)
          send(test_pid, {:llm_started_2, id, self(), done_before_start})

          receive do
            :release ->
              if id == "2", do: :atomics.put(second_done, 1, 1)
              quiet_answer.(id)
          end
        end
      }

      muted_first =
        mk_item.("1")
        |> Map.put("url", "https://acme.slack.com/archives/C0MUTED99/p1797500001")
        |> Map.put("facts", %{"channelId" => "C0MUTED99", "channelName" => "noisy"})

      scope_rules = %{
        "slack_channel:C0MUTED99" => %{
          "mode" => "muted",
          "label" => "#noisy",
          "updated_at_ms" => @now_ms
        }
      }

      task2 =
        Task.async(fn ->
          Pipeline.screen_batch(
            [muted_first, mk_item.("2"), mk_item.("3"), mk_item.("4")],
            %{scope_rules: scope_rules},
            ports2
          )
        end)

      p2_b =
        receive do
          {:llm_started_2, "2", pid, 0} -> pid
        end

      refute_received {:llm_started_2, _, _, _}
      send(p2_b, :release)

      parallel_pids2 =
        for _ <- 1..2 do
          receive do
            {:llm_started_2, id, pid, done_flag} ->
              assert id in ~w(3 4)
              assert done_flag == 1
              pid
          end
        end

      Enum.each(parallel_pids2, &send(&1, :release))

      {pairs2, metas2} = Task.await(task2, :infinity)
      assert Enum.map(pairs2, fn {m, _} -> m["id"] end) == ~w(1 2 3 4)
      assert Enum.map(metas2, & &1.stage) == [:scope_muted, :llm_screen, :llm_screen, :llm_screen]

      # 3. Billing abort tripped during warm-up prevents remaining matters from calling LLM.
      abort_ref = :atomics.new(1, [])

      abort_ports = %{
        clock: %{now_ms: @now_ms, at: @now, monotonic_ms: fn -> 1_000 end},
        decide: :skip,
        screen_concurrency: 4,
        abort_ref: abort_ref,
        abort_on_error?: &match?({:error, :insufficient_credits}, &1),
        llm: fn round_input, _opts ->
          id = hd(round_input["candidates"])["id"]
          send(test_pid, {:abort_llm, id})
          {:error, :insufficient_credits}
        end
      }

      {abort_pairs, abort_metas} =
        Pipeline.screen_batch(Enum.map(~w(1 2 3), mk_item), %{}, abort_ports)

      assert_received {:abort_llm, "1"}
      refute_received {:abort_llm, "2"}
      refute_received {:abort_llm, "3"}
      assert Enum.map(abort_pairs, fn {m, _} -> m["id"] end) == ~w(1 2 3)
      assert Enum.map(abort_metas, & &1.stage) == [:llm_screen, :batch_aborted, :batch_aborted]
    end
  end
end

defmodule CommaWeb.ProactivePipelineClockTest do
  use SystemsClock.Case, async: false

  alias CommaWeb.ProactiveCheck.Pipeline

  @now ~U[2026-12-10 04:00:00Z]
  @now_ms DateTime.to_unix(@now, :millisecond)

  setup do
    SystemsClock.manual(epoch: @now)
    on_exit(&SystemsClock.reset/0)
    :ok
  end

  defp mk_item(id) do
    %{
      "id" => id,
      "sourceId" => "src-slack",
      "toolkit" => "slack",
      "url" => "https://acme.slack.com/archives/C01234567/p179750000#{id}",
      "title" => "Item #{id}",
      "excerpt" => "Needs check #{id}",
      "relationship" => "mentioned_you",
      "arrivedAt" => DateTime.add(@now, -60, :second)
    }
  end

  defp quiet_answer(id) do
    {:ok,
     %{
       "id" => id,
       "continues" => nil,
       "repeats" => false,
       "code" => false,
       "role" => "reference",
       "link" => "subscribed",
       "cost" => "",
       "due" => nil,
       "reversible" => true,
       "decision" => "briefing",
       "reason" => "Quiet",
       "message" => nil
     }}
  end

  describe "ProactiveCheck.Pipeline.screen_batch bounded warm-up and per-item timeouts" do
    test "releases tail after 15s warm-up cap while keeping in-flight #1 alive, preserving concurrency bound and input order" do
      test_pid = self()
      calls = :atomics.new(5, [])

      ports = %{
        clock: %{now_ms: @now_ms, at: @now, monotonic_ms: fn -> 1_000 end},
        decide: :skip,
        screen_concurrency: 3,
        screen_timeout_ms: 30_000,
        llm: fn round_input, _opts ->
          id = hd(round_input["candidates"])["id"]
          idx = String.to_integer(id)
          :atomics.add(calls, idx, 1)
          send(test_pid, {:started, id, self()})

          receive do
            :release -> quiet_answer(id)
          end
        end
      }

      batch_task =
        Task.async(fn ->
          Pipeline.screen_batch(Enum.map(~w(1 2 3 4 5), &mk_item/1), %{}, ports)
        end)

      p1 =
        receive do
          {:started, "1", pid} -> pid
        end

      # Before the 15s warm-up cap, only matter #1 is running.
      SystemsClock.run_for(14_000)
      refute_received {:started, _, _}

      # At 15s, warm-up expires: #1 stays in flight (not killed, not re-run) while #2 and #3 start
      # (total in-flight == concurrency 3; #4 and #5 remain queued).
      SystemsClock.run_for(1_000)

      p2 =
        receive do
          {:started, "2", pid} -> pid
        end

      p3 =
        receive do
          {:started, "3", pid} -> pid
        end

      assert Process.alive?(p1)
      refute_received {:started, _, _}

      # When #1 finishes, its freed slot is immediately reclaimed by #4 (not stuck at concurrency - 1).
      send(p1, :release)

      p4 =
        receive do
          {:started, "4", pid} -> pid
        end

      refute_received {:started, _, _}

      send(p2, :release)

      p5 =
        receive do
          {:started, "5", pid} -> pid
        end

      Enum.each([p3, p4, p5], &send(&1, :release))

      {pairs, metas} = Task.await(batch_task, :infinity)
      assert Enum.map(pairs, fn {m, _} -> m["id"] end) == ~w(1 2 3 4 5)
      assert Enum.map(metas, & &1.stage) == List.duplicate(:llm_screen, 5)

      for idx <- 1..5 do
        assert :atomics.get(calls, idx) == 1
      end
    end

    test "resets 15s warm-up window after non-LLM pre-screen and exits warm-up after 4 leading local matters" do
      test_pid = self()

      muted = fn id ->
        mk_item(id)
        |> Map.put("url", "https://acme.slack.com/archives/C0MUTED99/p179750000#{id}")
        |> Map.put("facts", %{"channelId" => "C0MUTED99", "channelName" => "noisy"})
      end

      scope_rules = %{
        "slack_channel:C0MUTED99" => %{
          "mode" => "muted",
          "label" => "#noisy",
          "updated_at_ms" => @now_ms
        }
      }

      # 1. Matter #1 spends 5s in with_evidence then settles locally (scope_muted);
      # matter #2 (first LLM) still gets a full 15s warm-up window (t=5s..20s).
      ports = %{
        clock: %{now_ms: @now_ms, at: @now, monotonic_ms: fn -> 1_000 end},
        decide: :skip,
        screen_concurrency: 3,
        screen_timeout_ms: 30_000,
        sources: %{
          with_evidence: fn matter ->
            if matter["id"] == "1", do: SystemsClock.sleep(5_000)
            matter
          end
        },
        llm: fn round_input, _opts ->
          id = hd(round_input["candidates"])["id"]
          send(test_pid, {:reset_started, id, self()})

          receive do
            :release -> quiet_answer(id)
          end
        end
      }

      task =
        Task.async(fn ->
          Pipeline.screen_batch(
            [muted.("1"), mk_item("2"), mk_item("3")],
            %{scope_rules: scope_rules},
            ports
          )
        end)

      SystemsClock.run_for(5_000)

      p2 =
        receive do
          {:reset_started, "2", pid} -> pid
        end

      # 14s into #2's warm-up (t=19s), #3 is still held back.
      SystemsClock.run_for(14_000)
      refute_received {:reset_started, "3", _}

      # At 15s into #2's warm-up (t=20s), #3 is released while #2 stays alive.
      SystemsClock.run_for(1_000)

      p3 =
        receive do
          {:reset_started, "3", pid} -> pid
        end

      assert Process.alive?(p2)
      Enum.each([p2, p3], &send(&1, :release))

      {pairs, metas} = Task.await(task, :infinity)
      assert Enum.map(pairs, fn {m, _} -> m["id"] end) == ~w(1 2 3)
      assert Enum.map(metas, & &1.stage) == [:scope_muted, :llm_screen, :llm_screen]

      # 2. Four leading locally-settled matters exhaust @max_warmup_matters and open concurrency.
      cap_task =
        Task.async(fn ->
          Pipeline.screen_batch(
            [muted.("1"), muted.("2"), muted.("3"), muted.("4"), mk_item("5"), mk_item("6")],
            %{scope_rules: scope_rules},
            %{ports | sources: %{}}
          )
        end)

      p5 =
        receive do
          {:reset_started, id, pid} when id in ~w(5 6) -> pid
        end

      p6 =
        receive do
          {:reset_started, id, pid} when id in ~w(5 6) -> pid
        end

      Enum.each([p5, p6], &send(&1, :release))
      {cap_pairs, cap_metas} = Task.await(cap_task, :infinity)
      assert Enum.map(cap_pairs, fn {m, _} -> m["id"] end) == ~w(1 2 3 4 5 6)

      assert Enum.map(cap_metas, & &1.stage) ==
               List.duplicate(:scope_muted, 4) ++ [:llm_screen, :llm_screen]
    end

    test "calls, the retry and new matters fit the batch's remaining time" do
      test_pid = self()

      ports = %{
        decide: :skip,
        batch_deadline_ms: SystemsClock.monotonic_time(:millisecond) + 30_000,
        llm: fn round_input, opts ->
          id = hd(round_input["candidates"])["id"]
          send(test_pid, {:call, id, opts[:timeout_ms]})
          SystemsClock.advance(if id == "1", do: 10_000, else: 6_000)

          if id == "1" and opts[:timeout_ms] < 30_000,
            do: quiet_answer(id),
            else: {:error, {:model_error, "transport_error"}}
        end
      }

      {pairs, _metas} = Pipeline.screen_batch(Enum.map(~w(1 2 3), &mk_item/1), %{}, ports)

      # 30 s for the first call, 20 s for its retry, 10 s for the second matter,
      # whose retry would have 4 s left and does not start, nor does the third.
      assert_received {:call, "1", 30_000}
      assert_received {:call, "1", 20_000}
      assert_received {:call, "2", 10_000}
      refute_received {:call, _id, _timeout}

      assert [
               {_, {:ok, {:settle, "briefing", _}}},
               {_, {:error, {:model_error, "transport_error"}}},
               {_, {:error, :batch_aborted}}
             ] = pairs
    end

    test "a call that reached its own limit is a timeout, one that the batch cut short is not" do
      for {batch_ms, call_ms, error} <- [
            {48_000, 45_000, :model_timed_out},
            {20_000, 20_000, :batch_aborted}
          ] do
        ports = %{
          decide: :skip,
          call_timeout_ms: 45_000,
          batch_deadline_ms: SystemsClock.monotonic_time(:millisecond) + batch_ms,
          llm: fn _round_input, opts ->
            assert opts[:timeout_ms] == call_ms
            SystemsClock.advance(call_ms)
            {:error, :model_timed_out}
          end
        }

        assert {[{_matter, {:error, ^error}}], _meta} =
                 Pipeline.screen_batch([mk_item("1")], %{}, ports)
      end
    end

    test "the batch's end cuts a stalled matter off without counting it as a failure" do
      test_pid = self()

      ports = %{
        decide: :skip,
        screen_concurrency: 2,
        screen_timeout_ms: 60_000,
        batch_deadline_ms: SystemsClock.monotonic_time(:millisecond) + 20_000,
        llm: fn round_input, _opts ->
          id = hd(round_input["candidates"])["id"]
          send(test_pid, {:started, id, self()})

          receive do
            :release -> quiet_answer(id)
          end
        end
      }

      batch_task =
        Task.async(fn -> Pipeline.screen_batch(Enum.map(~w(1 2 3), &mk_item/1), %{}, ports) end)

      receive do
        {:started, "1", _pid} -> :ok
      end

      SystemsClock.run_for(15_000)

      p2 =
        receive do
          {:started, "2", pid} -> pid
        end

      SystemsClock.run_for(1_000)
      send(p2, :release)
      SystemsClock.settle()
      SystemsClock.run_for(4_000)

      {pairs, _metas} = Task.await(batch_task, :infinity)
      refute_received {:started, "3", _pid}

      assert [
               {_, {:error, :batch_aborted}},
               {_, {:ok, {:settle, "briefing", _}}},
               {_, {:error, :batch_aborted}}
             ] = pairs
    end

    test "stalled warm-up item #1 times out at screen_timeout_ms without blocking or re-running tail items" do
      test_pid = self()
      calls = :atomics.new(4, [])

      ports = %{
        clock: %{now_ms: @now_ms, at: @now, monotonic_ms: fn -> 1_000 end},
        decide: :skip,
        screen_concurrency: 3,
        screen_timeout_ms: 30_000,
        llm: fn round_input, _opts ->
          id = hd(round_input["candidates"])["id"]
          idx = String.to_integer(id)
          :atomics.add(calls, idx, 1)
          send(test_pid, {:started, id, self()})

          receive do
            :release -> quiet_answer(id)
          end
        end
      }

      batch_task =
        Task.async(fn ->
          Pipeline.screen_batch(Enum.map(~w(1 2 3 4), &mk_item/1), %{}, ports)
        end)

      p1 =
        receive do
          {:started, "1", pid} -> pid
        end

      ref1 = Process.monitor(p1)

      # At 15s, #2 and #3 start while #1 remains stalled.
      SystemsClock.run_for(15_000)

      p2 =
        receive do
          {:started, "2", pid} -> pid
        end

      p3 =
        receive do
          {:started, "3", pid} -> pid
        end

      # Finish #2, #3, and #4 cleanly before #1's 30s per-item timeout expires.
      send(p2, :release)

      p4 =
        receive do
          {:started, "4", pid} -> pid
        end

      send(p3, :release)
      send(p4, :release)
      SystemsClock.settle()

      # Advance to #1's 30s per-item timeout: #1 is killed and settles as :model_timed_out.
      SystemsClock.run_for(15_000)

      receive do
        {:DOWN, ^ref1, :process, ^p1, _reason} -> :ok
      end

      {pairs, metas} = Task.await(batch_task, :infinity)
      assert Enum.map(pairs, fn {m, _} -> m["id"] end) == ~w(1 2 3 4)

      assert [{_, {:error, :model_timed_out}}, {_, {:ok, _}}, {_, {:ok, _}}, {_, {:ok, _}}] =
               pairs

      assert Enum.map(metas, & &1.stage) == [:timeout, :llm_screen, :llm_screen, :llm_screen]

      for idx <- 1..4 do
        assert :atomics.get(calls, idx) == 1
      end
    end

    test "enforces per-item timeout for concurrency 2 tail items and single-item concurrent batches, and honors billing abort after warm-up release" do
      test_pid = self()

      # 1. concurrency == 2 (concurrency - 1 == 1): tail item #2 still times out cleanly.
      ports_two = %{
        clock: %{now_ms: @now_ms, at: @now, monotonic_ms: fn -> 1_000 end},
        decide: :skip,
        screen_concurrency: 2,
        screen_timeout_ms: 15_000,
        llm: fn round_input, _opts ->
          id = hd(round_input["candidates"])["id"]
          send(test_pid, {:two_started, id, self()})

          receive do
            :release -> quiet_answer(id)
          end
        end
      }

      task_two =
        Task.async(fn ->
          Pipeline.screen_batch(Enum.map(~w(1 2 3), &mk_item/1), %{}, ports_two)
        end)

      p1 =
        receive do
          {:two_started, "1", pid} -> pid
        end

      send(p1, :release)

      p2 =
        receive do
          {:two_started, "2", pid} -> pid
        end

      p3 =
        receive do
          {:two_started, "3", pid} -> pid
        end

      send(p3, :release)
      SystemsClock.settle()
      SystemsClock.run_for(15_000)

      {pairs_two, metas_two} = Task.await(task_two, :infinity)
      assert Enum.map(pairs_two, fn {m, _} -> m["id"] end) == ~w(1 2 3)
      assert [{_, {:ok, _}}, {_, {:error, :model_timed_out}}, {_, {:ok, _}}] = pairs_two
      assert Enum.map(metas_two, & &1.stage) == [:llm_screen, :timeout, :llm_screen]
      refute Process.alive?(p2)

      # 2. Billing abort triggered while warm-up item #1 is still in flight stops queued #3/#4.
      abort_ref = :atomics.new(1, [])

      abort_ports = %{
        clock: %{now_ms: @now_ms, at: @now, monotonic_ms: fn -> 1_000 end},
        decide: :skip,
        screen_concurrency: 2,
        screen_timeout_ms: 30_000,
        abort_ref: abort_ref,
        abort_on_error?: &match?({:error, :insufficient_credits}, &1),
        llm: fn round_input, _opts ->
          id = hd(round_input["candidates"])["id"]
          send(test_pid, {:abort2_started, id, self()})

          if id == "2" do
            {:error, :insufficient_credits}
          else
            receive do
              :release -> quiet_answer(id)
            end
          end
        end
      }

      abort_task =
        Task.async(fn ->
          Pipeline.screen_batch(Enum.map(~w(1 2 3 4), &mk_item/1), %{}, abort_ports)
        end)

      a1 =
        receive do
          {:abort2_started, "1", pid} -> pid
        end

      SystemsClock.run_for(15_000)

      receive do
        {:abort2_started, "2", _pid} -> :ok
      end

      SystemsClock.settle()
      assert :atomics.get(abort_ref, 1) == 1
      send(a1, :release)

      {abort_pairs, abort_metas} = Task.await(abort_task, :infinity)
      refute_received {:abort2_started, "3", _}
      refute_received {:abort2_started, "4", _}
      assert Enum.map(abort_pairs, fn {m, _} -> m["id"] end) == ~w(1 2 3 4)

      assert Enum.map(abort_metas, & &1.stage) == [
               :llm_screen,
               :llm_screen,
               :batch_aborted,
               :batch_aborted
             ]

      # 3. Single-item batch with screen_concurrency > 1 also enforces screen_timeout_ms.
      single_ports = %{
        clock: %{now_ms: @now_ms, at: @now, monotonic_ms: fn -> 1_000 end},
        decide: :skip,
        screen_concurrency: 4,
        screen_timeout_ms: 10_000,
        llm: fn round_input, _opts ->
          send(test_pid, {:single_started, hd(round_input["candidates"])["id"], self()})

          receive do
            :release -> quiet_answer("1")
          end
        end
      }

      single_task =
        Task.async(fn ->
          Pipeline.screen_batch([mk_item("1")], %{}, single_ports)
        end)

      s1 =
        receive do
          {:single_started, "1", pid} -> pid
        end

      SystemsClock.run_for(10_000)

      {single_pairs, single_metas} = Task.await(single_task, :infinity)
      assert [{_, {:error, :model_timed_out}}] = single_pairs
      assert [%{stage: :timeout}] = single_metas
      refute Process.alive?(s1)
    end

    test "preserves queued billing refusal when coordinator crosses shared deadline while processing a sibling completion" do
      test_pid = self()
      abort_ref = :atomics.new(1, [])
      paused_once = :atomics.new(1, [])

      ports = %{
        clock: %{now_ms: @now_ms, at: @now, monotonic_ms: fn -> 1_000 end},
        decide: :skip,
        screen_concurrency: 2,
        screen_timeout_ms: 15_000,
        abort_ref: abort_ref,
        abort_on_error?: fn outcome ->
          # Freeze the coordinator right after it receives item #2's {:ok, _} completion
          # so item #3's {:error, :insufficient_credits} arrives in the coordinator's mailbox
          # before the deadline and the clock then crosses the shared 15s deadline before the
          # next await_batch iteration inspects item #3.
          if match?({:ok, _}, outcome) and :atomics.compare_exchange(paused_once, 1, 0, 1) == :ok do
            send(test_pid, {:coordinator_paused, self()})

            receive do
              :resume_after_deadline -> :ok
            end
          end

          match?({:error, :insufficient_credits}, outcome)
        end,
        llm: fn round_input, _opts ->
          id = hd(round_input["candidates"])["id"]
          send(test_pid, {:race_started, id, self()})

          case id do
            "1" ->
              quiet_answer("1")

            "2" ->
              receive do
                :release -> quiet_answer("2")
              end

            "3" ->
              receive do
                :release -> {:error, :insufficient_credits}
              end

            other ->
              flunk("queued item #{other} must not call LLM after sibling billing refusal")
          end
        end
      }

      batch_task =
        Task.async(fn ->
          Pipeline.screen_batch(Enum.map(~w(1 2 3 4), &mk_item/1), %{}, ports)
        end)

      # Item #1 warms up and exits immediately, so #2 and #3 start together with the same 15s deadline.
      receive do
        {:race_started, "1", _pid} -> :ok
      end

      # Unpause #1's completion inside abort_on_error? first, then pause on #2's completion.
      coord_1 =
        receive do
          {:coordinator_paused, pid} -> pid
        end

      :atomics.put(paused_once, 1, 0)
      send(coord_1, :resume_after_deadline)

      p2 =
        receive do
          {:race_started, "2", pid} -> pid
        end

      p3 =
        receive do
          {:race_started, "3", pid} -> pid
        end

      ref3 = Process.monitor(p3)

      # Release #2 first so the coordinator pauses inside handle_completed(#2).
      send(p2, :release)

      coord_2 =
        receive do
          {:coordinator_paused, pid} -> pid
        end

      # Now #3 finishes with {:error, :insufficient_credits} BEFORE the deadline, placing its
      # {ref3, result} reply directly in coord_2's mailbox.
      send(p3, :release)

      receive do
        {:DOWN, ^ref3, :process, ^p3, _reason} -> :ok
      end

      # Advance clock to the shared 15s deadline while {ref3, {:error, :insufficient_credits}}
      # sits unread in coord_2's mailbox, then resume coord_2.
      SystemsClock.advance(15_000)
      send(coord_2, :resume_after_deadline)

      {pairs, metas} = Task.await(batch_task, :infinity)
      refute_received {:race_started, "4", _}
      assert :atomics.get(abort_ref, 1) == 1
      assert Enum.map(pairs, fn {m, _} -> m["id"] end) == ~w(1 2 3 4)

      assert [
               {_, {:ok, _}},
               {_, {:ok, _}},
               {_, {:error, :insufficient_credits}},
               {_, {:error, :batch_aborted}}
             ] = pairs

      assert Enum.map(metas, & &1.stage) == [
               :llm_screen,
               :llm_screen,
               :llm_screen,
               :batch_aborted
             ]
    end
  end

  describe "Lever 1 R1 regressions" do
    test "Jev resolved escalates on 21st active_home_keys and real local_context" do
      test_pid = self()

      jev_resolved = %{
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

      matter = %{
        "id" => "m-jev-21",
        "sourceId" => "src-outlook",
        "toolkit" => "outlook",
        "url" => "https://outlook.office.com/mail/id/msg-acct-21",
        "title" => "[Resolved] Billing alert for acct-prod-21",
        "excerpt" => "Balance restored for acct-prod-21.",
        "relationship" => "in_your_inbox",
        "arrivedAt" => DateTime.add(@now, -120, :second)
      }

      matter_key = CommaWeb.ProactiveCheck.Closure.item_key(matter)

      # 20 handled matters in `known`, 21st same-key active notify in `active_home_keys`, no open_threads.
      twenty_handled =
        for i <- 1..20 do
          %{
            "id" => "m#{i}",
            "key" => "src-outlook:handled-#{i}",
            "subject" => "Handled matter #{i}",
            "state" => "handled",
            "decision" => "notify",
            "changedAt" => "2026-12-21T08:00:00Z"
          }
        end

      ports_21 = %{
        clock: %{now_ms: @now_ms, at: @now, monotonic_ms: fn -> 1_000 end},
        decide: fn _args, "proactive_pregate", _deadline -> {:ok, jev_resolved} end,
        llm: fn _input, _opts ->
          send(test_pid, :llm_escalated_21st)

          {:ok,
           %{
             "id" => "m-jev-21",
             "decision" => "resolved",
             "role" => "reference",
             "link" => "account",
             "code" => false,
             "cost" => "",
             "due" => nil,
             "reversible" => true,
             "repeats" => false,
             "continues" => nil,
             "reason" => "Confirmed resolved",
             "message" => nil
           }}
        end
      }

      res_21 =
        Pipeline.run(
          [matter],
          %{statements: [], known: twenty_handled, active_home_keys: MapSet.new([matter_key])},
          ports_21
        )

      assert_received :llm_escalated_21st
      assert [{_, {:ok, {:settle, "resolved", _}}}] = res_21.screened

      # Real `local_context` match escalates Jev `resolved` and passes the computed local_context into LLM without recomputing.
      local_env_counter = :atomics.new(1, signed: false)

      replay_env =
        CommaWeb.ProactiveResearch.from_replay(
          %{
            "pool_items" => [
              %{
                "app" => "Outlook",
                "title" => "[Alert] Billing alert for acct-prod-21",
                "url" => "https://outlook.office.com/mail/id/msg-acct-21-alert",
                "excerpt" => "acct-prod-21 balance exhausted",
                "context" => %{"text" => "acct-prod-21 balance exhausted"}
              }
            ]
          },
          matter["url"]
        )

      ports_local_ctx = %{
        clock: %{now_ms: @now_ms, at: @now, monotonic_ms: fn -> 1_000 end},
        decide: fn _args, "proactive_pregate", _deadline -> {:ok, jev_resolved} end,
        sources: %{
          research_env: fn _m ->
            :atomics.add(local_env_counter, 1, 1)
            replay_env
          end
        },
        llm: fn input, _opts ->
          send(test_pid, {:llm_escalated_local, input["relatedContext"]})

          {:ok,
           %{
             "id" => "m-jev-21",
             "decision" => "resolved",
             "role" => "reference",
             "link" => "account",
             "code" => false,
             "cost" => "",
             "due" => nil,
             "reversible" => true,
             "repeats" => false,
             "continues" => nil,
             "reason" => "Resolved matching local alert",
             "message" => nil
           }}
        end
      }

      res_local = Pipeline.run([matter], %{statements: [], known: []}, ports_local_ctx)
      assert_received {:llm_escalated_local, [_ | _]}
      assert :atomics.get(local_env_counter, 1) == 1
      assert [{_, {:ok, {:settle, "resolved", _}}}] = res_local.screened
    end

    test "meeting_prep plain Daily Standup matches priorAdvice via open_threads and local_context" do
      test_pid = self()
      pr_url = "https://github.com/acme/console/pull/512"

      prep_matter = %{
        "id" => "prep-standup-1",
        "sourceId" => "meeting_prep",
        "toolkit" => "googlecalendar",
        "url" => "https://calendar.example/e/standup",
        "title" => "Daily Standup",
        "excerpt" => "Daily Standup",
        "relationship" => "upcoming_meeting_prep",
        "meeting_prep" => true,
        "facts" => %{
          "start" => DateTime.to_iso8601(DateTime.add(@now, 15 * 60, :second)),
          "end" => DateTime.to_iso8601(DateTime.add(@now, 45 * 60, :second))
        },
        "arrivedAt" => @now
      }

      known_pr = %{
        "id" => "m1",
        "key" => "src-gh:pr-512",
        "subject" => "PR #512 merge status",
        "state" => "handled",
        "decision" => "notify",
        "sourceUrl" => pr_url,
        "changedAt" => "2026-12-21T08:00:00Z",
        "_entry" => %{
          "decision" => %{"decision" => "notify", "reason" => "internal reason"},
          "advised_text" => "PR #512 was already merged via queue yesterday."
        }
      }

      llm_stub_for = fn tag ->
        fn input, _opts ->
          send(test_pid, {:standup_matched_prior, tag, input["matchedPriorAdvice"]})

          {:ok,
           %{
             "id" => "prep-standup-1",
             "decision" => "briefing",
             "role" => "calendar",
             "link" => "conversation",
             "code" => false,
             "cost" => "",
             "due" => nil,
             "reversible" => true,
             "repeats" => false,
             "continues" => nil,
             "reason" => "Already explained",
             "message" => nil
           }}
        end
      end

      # (a) URL in notebook open_threads section (NOT in calendar body)
      notebook_with_pr = """
      # Comma notebook

      ## What you may have left open
      - Check Daily Standup update for #{pr_url}
      """

      Pipeline.run(
        [prep_matter],
        %{statements: [], known: [known_pr], notebook: notebook_with_pr},
        %{
          clock: %{now_ms: @now_ms, at: @now, monotonic_ms: fn -> 1_000 end},
          llm: llm_stub_for.(:case_a)
        }
      )

      assert_received {:standup_matched_prior, :case_a,
                       [
                         %{
                           "matterId" => "m1",
                           "priorAdvice" => "PR #512 was already merged via queue yesterday."
                         }
                       ]}

      # (b) URL in local_context pool item (NOT in calendar body, NOT in notebook)
      prep_matter_local = %{
        prep_matter
        | "title" => "Daily Standup",
          "excerpt" => "Daily Standup",
          "facts" => Map.put(prep_matter["facts"], "attendeesSummary", "maya@example.com")
      }

      replay_env =
        CommaWeb.ProactiveResearch.from_replay(
          %{
            "pool_items" => [
              %{
                "app" => "GitHub",
                "title" => "PR #512 retry backoff update",
                "url" => pr_url,
                "excerpt" => "maya@example.com updated PR #512 before standup",
                "context" => %{"text" => "maya@example.com updated PR #512 before standup"}
              }
            ]
          },
          prep_matter_local["url"]
        )

      Pipeline.run(
        [prep_matter_local],
        %{statements: [], known: [known_pr], notebook: nil},
        %{
          clock: %{now_ms: @now_ms, at: @now, monotonic_ms: fn -> 1_000 end},
          sources: %{research_env: fn _ -> replay_env end},
          llm: llm_stub_for.(:case_b)
        }
      )

      assert_received {:standup_matched_prior, :case_b,
                       [
                         %{
                           "matterId" => "m1",
                           "priorAdvice" => "PR #512 was already merged via queue yesterday."
                         }
                       ]}

      # (c) P2-2: PR URL appears ONLY in local_context excerpt (not in structured url field or calendar body).
      replay_env_excerpt =
        CommaWeb.ProactiveResearch.from_replay(
          %{
            "memory" => [
              %{
                "path" => "/memory/semantic/notes.md",
                "text" => "maya@example.com tracks standup item #{pr_url} for queue merge"
              }
            ]
          },
          prep_matter_local["url"]
        )

      Pipeline.run(
        [prep_matter_local],
        %{statements: [], known: [known_pr], notebook: nil},
        %{
          clock: %{now_ms: @now_ms, at: @now, monotonic_ms: fn -> 1_000 end},
          sources: %{research_env: fn _ -> replay_env_excerpt end},
          llm: llm_stub_for.(:case_c)
        }
      )

      assert_received {:standup_matched_prior, :case_c,
                       [
                         %{
                           "matterId" => "m1",
                           "priorAdvice" => "PR #512 was already merged via queue yesterday."
                         }
                       ]}
    end

    test "KV-cache prefix is byte-identical, lookup memoizes, no reason fallback, no bare ref" do
      test_pid = self()
      pr_url = "https://github.com/acme/console/pull/777"
      lookup_counter = :atomics.new(1, signed: false)

      known = [
        %{
          "id" => "m1",
          "key" => "src-gh:pr-777",
          "subject" => "PR #777 status",
          "state" => "active",
          "decision" => "notify",
          "reason" => "INTERNAL_REASON_MUST_NOT_LEAK",
          "sourceUrl" => pr_url,
          "changedAt" => "2026-12-21T08:00:00Z",
          "_entry" => %{"decision" => %{"decision" => "notify", "reason" => "INTERNAL_REASON"}}
        },
        %{
          "id" => "m2",
          "key" => "src-gh:no-advice",
          "subject" => "SUBJECT_MUST_NOT_LEAK",
          "state" => "active",
          "decision" => "notify",
          "reason" => "REASON_MUST_NOT_LEAK",
          "sourceUrl" => "https://github.com/acme/console/pull/888",
          "changedAt" => "2026-12-21T07:00:00Z",
          "_entry" => %{
            "decision" => %{"decision" => "notify", "reason" => "REASON_MUST_NOT_LEAK"}
          }
        }
      ]

      # P1-6: when lookup returns :not_advised and no advised_text exists, matchedPriorAdvice is empty (no reason/subject fallback).
      no_advice_item = %{
        "id" => "cand-no-advice",
        "sourceId" => "src-gh",
        "toolkit" => "github",
        "url" => "https://github.com/acme/console/pull/888",
        "title" => "PR #888",
        "excerpt" => "Update on PR #888"
      }

      assert [] ==
               CommaWeb.ProactiveCheck.Screening.matched_prior_advice(
                 known,
                 [no_advice_item],
                 lookup_fn: fn _ -> :not_advised end
               )

      # P2-3 + P2-4: bare sourceRef alone does NOT match when key and URL differ (real top-level threadId/messageId).
      bare_ref_known = [
        %{
          "id" => "m3",
          "key" => "other-account:thread-9",
          "sourceRef" => "thread-9",
          "decision" => "notify",
          "changedAt" => "2026-12-21T07:00:00Z",
          "_entry" => %{"advised_text" => "Should not match via bare sourceRef"}
        }
      ]

      assert [] ==
               CommaWeb.ProactiveCheck.Screening.matched_prior_advice(
                 bare_ref_known,
                 [
                   %{
                     "id" => "cand-ref",
                     "sourceId" => "src-mail-2",
                     "toolkit" => "gmail",
                     "url" => "https://mail.google.com/mail/u/0/#inbox/other-msg",
                     "threadId" => "thread-9",
                     "messageId" => "msg-9"
                   }
                 ]
               )

      # P2-2: batch with 2 matching items + 1 non-matching item:
      # (1) ownerContext JSON prefix before `"contentSchema"` is byte-identical across all 3 items;
      # (2) lookup_prior_advice is called only ONCE for `"src-gh:pr-777"`.
      item_match_1 = %{
        "id" => "batch-match-1",
        "sourceId" => "src-gh",
        "toolkit" => "github",
        "url" => pr_url,
        "title" => "PR #777 update 1",
        "excerpt" => "Review update",
        "relationship" => "authored_by_you",
        "arrivedAt" => @now
      }

      item_match_2 = %{
        "id" => "batch-match-2",
        "sourceId" => "src-slack",
        "toolkit" => "slack",
        "url" => "https://acme.slack.com/archives/C1/p1795000001",
        "title" => "Slack mention of PR #777",
        "excerpt" => "Checking #{pr_url}",
        "relationship" => "mentioned_you",
        "arrivedAt" => @now
      }

      item_unmatched = %{
        "id" => "batch-unmatched",
        "sourceId" => "src-gh",
        "toolkit" => "github",
        "url" => "https://github.com/acme/console/pull/999",
        "title" => "Unrelated PR #999",
        "excerpt" => "Completely separate PR",
        "relationship" => "authored_by_you",
        "arrivedAt" => @now
      }

      ports = %{
        clock: %{now_ms: @now_ms, at: @now, monotonic_ms: fn -> 1_000 end},
        sources: %{
          lookup_prior_advice: fn
            %{"key" => "src-gh:pr-777"} ->
              :atomics.add(lookup_counter, 1, 1)
              {:ok, "Delivered Home advice for PR #777."}

            _ ->
              :not_advised
          end
        },
        llm: fn input, _opts ->
          [_, %{content: prefix}, %{runtime_trailing: true}] =
            CommaWeb.RecommendationRenderer.attention_messages(input, "en", "UTC", @now)

          [cand] = input["candidates"]
          send(test_pid, {:batch_prefix, cand["id"], prefix, input["matchedPriorAdvice"]})

          {:ok,
           %{
             "id" => cand["id"],
             "decision" => "briefing",
             "role" => "reference",
             "link" => "authored",
             "code" => false,
             "cost" => "",
             "due" => nil,
             "reversible" => true,
             "repeats" => false,
             "continues" => nil,
             "reason" => "Checked",
             "message" => nil
           }}
        end
      }

      Pipeline.run(
        [item_match_1, item_match_2, item_unmatched],
        %{statements: [], known: known},
        ports
      )

      assert_received {:batch_prefix, "batch-match-1", prefix_1, matched_1}
      assert_received {:batch_prefix, "batch-match-2", prefix_2, matched_2}
      assert_received {:batch_prefix, "batch-unmatched", prefix_3, matched_3}

      assert prefix_1 == prefix_2
      assert prefix_1 == prefix_3

      assert [%{"matterId" => "m1", "priorAdvice" => "Delivered Home advice for PR #777."}] =
               matched_1

      assert [%{"matterId" => "m1", "priorAdvice" => "Delivered Home advice for PR #777."}] =
               matched_2

      assert is_nil(matched_3)
      assert :atomics.get(lookup_counter, 1) == 1
    end

    test "P1-6 Cooldowns.pass_batch_fatal detects permanent_provider_error alongside local Jev resolved" do
      pairs = [
        {%{"id" => "m1"},
         {:ok, {:settle_local, "resolved", %{"pregate_local_resolved" => true}}}},
        {%{"id" => "m2"}, {:error, {:model_error, "permanent_provider_error"}}},
        {%{"id" => "m3"}, {:error, {:model_error, "permanent_provider_error"}}}
      ]

      assert {:error, {:provider_unavailable, "permanent_provider_error", nil}} ==
               CommaWeb.ProactiveCheck.Cooldowns.pass_batch_fatal(pairs)
    end

    test "P1-7 concurrent priorAdvice cache isolates per-key crashes and timeouts without blocking peer keys" do
      test_pid = self()
      url_a = "https://github.com/acme/console/pull/810"
      url_b = "https://github.com/acme/console/pull/811"

      known = [
        %{
          "id" => "m1",
          "key" => "src-gh:pr-810",
          "subject" => "PR #810",
          "state" => "active",
          "decision" => "notify",
          "sourceUrl" => url_a,
          "changedAt" => "2026-12-21T08:00:00Z",
          "_entry" => %{"decision" => %{"decision" => "notify"}}
        },
        %{
          "id" => "m2",
          "key" => "src-gh:pr-811",
          "subject" => "PR #811",
          "state" => "active",
          "decision" => "notify",
          "sourceUrl" => url_b,
          "changedAt" => "2026-12-21T08:00:00Z",
          "_entry" => %{"decision" => %{"decision" => "notify"}}
        }
      ]

      item_a = %{
        "id" => "conc-a",
        "sourceId" => "src-gh",
        "toolkit" => "github",
        "url" => url_a,
        "title" => "PR #810",
        "excerpt" => "Update on PR #810",
        "relationship" => "authored_by_you",
        "arrivedAt" => @now
      }

      item_b = %{
        "id" => "conc-b",
        "sourceId" => "src-gh",
        "toolkit" => "github",
        "url" => url_b,
        "title" => "PR #811",
        "excerpt" => "Update on PR #811",
        "relationship" => "authored_by_you",
        "arrivedAt" => @now
      }

      llm_stub = fn input, _opts ->
        cand_id = hd(input["candidates"])["id"]
        send(test_pid, {:conc_result, cand_id, input["matchedPriorAdvice"]})

        {:ok,
         %{
           "id" => cand_id,
           "decision" => "briefing",
           "role" => "reference",
           "link" => "subscribed",
           "code" => false,
           "cost" => "",
           "due" => nil,
           "reversible" => true,
           "repeats" => false,
           "continues" => nil,
           "reason" => "Checked",
           "message" => nil
         }}
      end

      # (a) Key A lookup raises -> key B still gets its priorAdvice and batch does not crash.
      res_crash =
        Pipeline.run(
          [item_a, item_b],
          %{statements: [], known: known},
          %{
            clock: %{now_ms: @now_ms, at: @now, monotonic_ms: fn -> 1_000 end},
            screen_concurrency: 2,
            sources: %{
              lookup_prior_advice: fn
                %{"key" => "src-gh:pr-810"} -> raise "boom on key A"
                %{"key" => "src-gh:pr-811"} -> {:ok, "Advice for PR #811"}
              end
            },
            llm: llm_stub
          }
        )

      assert length(res_crash.screened) == 2
      assert_received {:conc_result, "conc-a", nil}
      assert_received {:conc_result, "conc-b", [%{"priorAdvice" => "Advice for PR #811"}]}

      # (b) Key A lookup blocks past timeout -> key B is not serialized and completes before A times out.
      timeout_task =
        Task.async(fn ->
          Pipeline.run(
            [item_a, item_b],
            %{statements: [], known: known},
            %{
              clock: %{now_ms: @now_ms, at: @now, monotonic_ms: fn -> 1_000 end},
              screen_concurrency: 2,
              prior_advice_timeout_ms: 20_000,
              sources: %{
                lookup_prior_advice: fn
                  %{"key" => "src-gh:pr-810"} ->
                    send(test_pid, {:lookup_a_started, self()})

                    receive do
                      :never_sent -> {:ok, "unreachable"}
                    end

                  %{"key" => "src-gh:pr-811"} ->
                    {:ok, "Fast advice for PR #811"}
                end
              },
              llm: llm_stub
            }
          )
        end)

      receive do
        {:lookup_a_started, _pid} -> :ok
      end

      # Advance past the 15s warm-up cap while key A is still blocked; key B starts concurrently and completes.
      SystemsClock.run_for(15_000)

      receive do
        {:conc_result, "conc-b", matched_b} ->
          assert [%{"priorAdvice" => "Fast advice for PR #811"}] = matched_b
      end

      refute_received {:conc_result, "conc-a", _}

      # Advance to key A's 20s lookup timeout; key A falls back to :not_advised and finishes cleanly.
      SystemsClock.run_for(5_000)

      res_timeout = Task.await(timeout_task, :infinity)
      assert length(res_timeout.screened) == 2
      assert_received {:conc_result, "conc-a", nil}
    end

    test "P2-2 PriorAdviceCache exits and cleans up task_sup when caller process is killed" do
      test_pid = self()

      caller =
        spawn(fn ->
          {:ok, cache_pid} =
            Pipeline.PriorAdviceCache.start(fn _matter ->
              receive do
                :never -> {:ok, "unreachable"}
              end
            end)

          %{task_sup: task_sup} = :sys.get_state(cache_pid)
          send(test_pid, {:cache_started, cache_pid, task_sup})

          receive do
            :stay -> :ok
          end
        end)

      {cache_pid, task_sup} =
        receive do
          {:cache_started, c, s} -> {c, s}
        end

      cache_ref = Process.monitor(cache_pid)
      sup_ref = Process.monitor(task_sup)

      Process.exit(caller, :kill)

      receive do
        {:DOWN, ^cache_ref, :process, ^cache_pid, _} -> :ok
      end

      receive do
        {:DOWN, ^sup_ref, :process, ^task_sup, _} -> :ok
      end

      refute Process.alive?(cache_pid)
      refute Process.alive?(task_sup)
    end

    test "passive repo relationships cap investigation to 1 round while direct relationships keep full max_rounds" do
      test_pid = self()

      mk_github_matter = fn id, rel ->
        %{
          "id" => id,
          "sourceId" => "src-gh",
          "toolkit" => "github",
          "url" => "https://github.com/acme/repo/pull/#{id}",
          "title" => "Item #{id}",
          "excerpt" => "Context for #{id}",
          "relationship" => rel,
          "arrivedAt" => @now
        }
      end

      matters = [
        mk_github_matter.("passive-ci", "failed_in_your_repo"),
        mk_github_matter.("passive-pr", "open_in_your_repo"),
        mk_github_matter.("direct-review", "review_requested_from_you"),
        mk_github_matter.("direct-assigned", "assigned_to_you"),
        mk_github_matter.("direct-mention", "mentioned_you"),
        mk_github_matter.("direct-authored", "authored_by_you")
      ]

      ports = %{
        clock: %{now_ms: @now_ms, at: @now, monotonic_ms: fn -> 1_000 end},
        decide: :skip,
        sources: %{
          research_env: fn _matter -> %{pool_items: []} end,
          run_research: fn queries, _env, _opts ->
            send(test_pid, {:research_ran, queries})

            Enum.map(queries, fn q ->
              %{"source" => q["source"], "query" => q["query"], "matches" => []}
            end)
          end
        },
        llm: fn input, opts ->
          [cand] = input["candidates"]
          id = cand["id"]
          allow_inv? = Keyword.get(opts, :allow_investigate)
          round = Map.get(input, "investigationRound", 1)
          send(test_pid, {:llm_call, id, round, allow_inv?})

          if id == "direct-review" and allow_inv? do
            {:ok,
             %{
               "id" => id,
               "decision" => "investigate",
               "queries" => [%{"source" => "pool", "query" => "q-#{round}"}]
             }}
          else
            {:ok,
             %{
               "id" => id,
               "decision" => "briefing",
               "role" => "reference",
               "link" => "subscribed",
               "code" => false,
               "cost" => "",
               "due" => nil,
               "reversible" => true,
               "repeats" => false,
               "reason" => "No owner action needed"
             }}
          end
        end
      }

      result = Pipeline.run(matters, %{statements: [], allow_investigate: true}, ports)
      meta_by_id = Map.new(result.meta, &{&1.id, &1})

      # Passive repo items never enter multi-round investigation.
      for id <- ~w(passive-ci passive-pr) do
        assert meta_by_id[id].rounds == 1
        assert meta_by_id[id].queries == []
        assert_received {:llm_call, ^id, 1, false}
      end

      # Direct GitHub relationships retain full ProactiveResearch.max_rounds() (3).
      assert meta_by_id["direct-review"].rounds == CommaWeb.ProactiveResearch.max_rounds()

      assert length(meta_by_id["direct-review"].queries) ==
               CommaWeb.ProactiveResearch.max_rounds() - 1

      assert_received {:llm_call, "direct-review", 1, true}
      assert_received {:llm_call, "direct-review", 2, true}
      assert_received {:llm_call, "direct-review", 3, false}

      for id <- ~w(direct-assigned direct-mention direct-authored) do
        assert_received {:llm_call, ^id, 1, true}
      end
    end

    test "grouped matters via ProactiveMatters.group/1 keep full max_rounds whenever any member is direct regardless of order" do
      test_pid = self()

      t1 = DateTime.to_iso8601(@now)
      t2 = DateTime.to_iso8601(DateTime.add(@now, 60, :second))

      # Group 1: direct -> passive (newest item is passive open_in_your_repo, so lead relationship is passive)
      g1_direct = %{
        "id" => "g1-direct",
        "sourceId" => "src-slack",
        "toolkit" => "slack",
        "url" => "https://acme.slack.com/archives/C1/p1700000001000000",
        "title" => "Please review https://github.com/acme/repo/pull/501",
        "excerpt" => "Can you take a look?",
        "relationship" => "mentioned_you",
        "facts" => %{"updated_at" => t1},
        "arrivedAt" => @now
      }

      g1_passive = %{
        "id" => "g1-passive",
        "sourceId" => "src-gh",
        "toolkit" => "github",
        "url" => "https://github.com/acme/repo/pull/501",
        "title" => "PR #501",
        "excerpt" => "Updated PR",
        "relationship" => "open_in_your_repo",
        "facts" => %{"updated_at" => t2},
        "arrivedAt" => DateTime.add(@now, 60, :second)
      }

      # Group 2: passive -> direct (newest item is direct review_requested_from_you)
      g2_passive = %{
        "id" => "g2-passive",
        "sourceId" => "src-gh",
        "toolkit" => "github",
        "url" => "https://github.com/acme/repo/pull/502",
        "title" => "PR #502",
        "excerpt" => "Opened PR",
        "relationship" => "open_in_your_repo",
        "facts" => %{"updated_at" => t1},
        "arrivedAt" => @now
      }

      g2_direct = %{
        "id" => "g2-direct",
        "sourceId" => "src-gh",
        "toolkit" => "github",
        "url" => "https://github.com/acme/repo/pull/502",
        "title" => "PR #502 review",
        "excerpt" => "Review requested",
        "relationship" => "review_requested_from_you",
        "facts" => %{"updated_at" => t2},
        "arrivedAt" => DateTime.add(@now, 60, :second)
      }

      # Group 3: passive + passive (both members are passive repo relationships)
      g3_passive_a = %{
        "id" => "g3-passive-a",
        "sourceId" => "src-gh",
        "toolkit" => "github",
        "url" => "https://github.com/acme/repo/actions/runs/503",
        "title" => "CI failed on main (attempt 1)",
        "excerpt" => "First failure",
        "relationship" => "failed_in_your_repo",
        "facts" => %{"updated_at" => t1},
        "arrivedAt" => @now
      }

      g3_passive_b = %{
        "id" => "g3-passive-b",
        "sourceId" => "src-gh",
        "toolkit" => "github",
        "url" => "https://github.com/acme/repo/actions/runs/503",
        "title" => "CI failed on main (attempt 2)",
        "excerpt" => "Second failure",
        "relationship" => "failed_in_your_repo",
        "facts" => %{"updated_at" => t2},
        "arrivedAt" => DateTime.add(@now, 60, :second)
      }

      grouped =
        CommaWeb.ProactiveMatters.group([
          g1_direct,
          g1_passive,
          g2_passive,
          g2_direct,
          g3_passive_a,
          g3_passive_b
        ])

      assert length(grouped) == 3
      [m_g1, m_g2, m_g3] = grouped
      assert m_g1["id"] == "g1-passive"
      assert m_g1["relationship"] == "open_in_your_repo"
      assert m_g2["id"] == "g2-direct"
      assert m_g3["id"] == "g3-passive-b"

      ports = %{
        clock: %{now_ms: @now_ms, at: @now, monotonic_ms: fn -> 1_000 end},
        decide: :skip,
        sources: %{
          research_env: fn _matter -> %{pool_items: []} end,
          run_research: fn queries, _env, _opts ->
            Enum.map(queries, fn q ->
              %{"source" => q["source"], "query" => q["query"], "matches" => []}
            end)
          end
        },
        llm: fn input, opts ->
          [cand] = input["candidates"]
          id = cand["id"]
          allow_inv? = Keyword.get(opts, :allow_investigate)
          round = Map.get(input, "investigationRound", 1)
          send(test_pid, {:grouped_llm, id, round, allow_inv?})

          if allow_inv? do
            {:ok,
             %{
               "id" => id,
               "decision" => "investigate",
               "queries" => [%{"source" => "pool", "query" => "#{id}-r#{round}"}]
             }}
          else
            {:ok,
             %{
               "id" => id,
               "decision" => "briefing",
               "role" => "reference",
               "link" => "subscribed",
               "code" => false,
               "cost" => "",
               "due" => nil,
               "reversible" => true,
               "repeats" => false,
               "reason" => "Done"
             }}
          end
        end
      }

      result = Pipeline.run(grouped, %{statements: [], allow_investigate: true}, ports)
      meta_by_id = Map.new(result.meta, &{&1.id, &1})

      max_r = CommaWeb.ProactiveResearch.max_rounds()

      # Both mixed groups retain full max_rounds regardless of member arrival order.
      assert meta_by_id["g1-passive"].rounds == max_r
      assert meta_by_id["g2-direct"].rounds == max_r
      assert_received {:grouped_llm, "g1-passive", 1, true}
      assert_received {:grouped_llm, "g2-direct", 1, true}

      # Pure passive + passive group is capped at 1 direct round.
      assert meta_by_id["g3-passive-b"].rounds == 1
      assert meta_by_id["g3-passive-b"].queries == []
      assert_received {:grouped_llm, "g3-passive-b", 1, false}
    end
  end
end
