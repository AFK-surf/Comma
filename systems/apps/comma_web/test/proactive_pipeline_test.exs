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

      ports = %{
        clock: %{now_ms: @now_ms, at: @now, monotonic_ms: fn -> 1_000 end},
        decide: fn _args, "proactive_pregate", _deadline ->
          send(test_pid, :pregate_called)

          {:ok,
           %{
             "answers" => %{
               "gate" => %{"choice" => "quiet", "probabilities_bp" => %{"quiet" => 9_400}}
             }
           }}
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
  end
end
