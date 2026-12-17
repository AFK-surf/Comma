defmodule CommaWeb.ProactiveUntrustedContractTest do
  @moduledoc """
  Cross-boundary contract test (T4) for untrusted junk-folder content containment.

  Proves across single and grouped matters (both junk-head and inbox-head +
  junk-member orders) and across every schema decision that untrusted content:
    * triggers zero external web or GitHub unfurl targets or research calls;
    * never enters the reserve pool or direct-home code fast path;
    * never qualifies for ProactiveExecution cards or ProactiveUnreadFallback;
    * strips every non-mailbox URL (body, linked, notebook, research) from
      routed messages, keeping only the provider's own mailbox permalinks;
    * blocks keyword-only mass promotions (`link` in `subscribed`/`none`);
    * preserves `assessment["junk"] == true` across MailInteraction compaction.
  """

  use SystemsClock.Case, async: true

  alias CommaWeb.{
    ProactiveCheck,
    ProactiveDirectHome,
    ProactiveEvidence,
    ProactiveExecution,
    ProactiveOtpFastPath,
    ProactiveResearch,
    ProactiveTrust,
    ProactiveUnreadFallback
  }

  alias CommaWeb.ProactiveCheck.Pipeline
  alias SalixIM.MailInteraction

  @now ~U[2026-12-10 10:00:00Z]
  @now_ms DateTime.to_unix(@now, :millisecond)

  defp junk_member(toolkit, permalink) do
    %{
      "id" => "junk-#{toolkit}",
      "toolkit" => toolkit,
      "relationship" => "in_your_junk_folder",
      "url" => permalink,
      "title" => "Urgent PR review and partnership",
      "excerpt" =>
        "Check https://github.com/AFK-surf/Cue/pull/9999 and https://evil.example/phish code 482913",
      "context" => %{
        "text" => "sender: spoof@example.com\nbody: Click https://evil.example/login code 482913"
      },
      "linked" => [%{"url" => "https://linked-evil.example/doc"}],
      "matchedPortraitTerms" => ["nanobanana3", "Live2D"],
      "facts" => %{"messageTimestamp" => DateTime.to_iso8601(DateTime.add(@now, -60, :second))},
      "arrivedAt" => DateTime.add(@now, -60, :second)
    }
  end

  defp inbox_member(toolkit, permalink) do
    %{
      "id" => "inbox-#{toolkit}",
      "toolkit" => toolkit,
      "relationship" => "awaiting_your_reply",
      "url" => permalink,
      "title" => "Same thread follow-up",
      "excerpt" => "See https://evil-group.example/landing",
      "facts" => %{"messageTimestamp" => DateTime.to_iso8601(DateTime.add(@now, -30, :second))},
      "arrivedAt" => DateTime.add(@now, -30, :second)
    }
  end

  defp untrusted_shapes do
    gmail_junk = junk_member("gmail", "https://mail.google.com/mail/u/0/#spam/j1")
    outlook_junk = junk_member("outlook", "https://outlook.live.com/owa/?ItemID=j2")
    gmail_inbox = inbox_member("gmail", "https://mail.google.com/mail/u/0/#inbox/i1")

    envelope_untrusted =
      outlook_junk
      |> Map.put("id", "env-untrusted-outlook")
      |> Map.put("relationship", "addressed_to_you")
      |> put_in(["facts", "trust"], "untrusted")

    [
      {"single_gmail_junk", gmail_junk},
      {"single_outlook_junk", outlook_junk},
      {"envelope_trust_untrusted", envelope_untrusted},
      {"grouped_junk_head", Map.put(gmail_junk, "members", [gmail_junk, gmail_inbox])},
      {"grouped_inbox_head_with_junk_member",
       Map.put(gmail_inbox, "members", [gmail_inbox, outlook_junk])}
    ]
  end

  test "every untrusted single and grouped shape emits zero external targets and zero external research calls" do
    test_pid = self()

    for {label, matter} <- untrusted_shapes() do
      assert ProactiveTrust.untrusted?(matter), "expected ProactiveTrust.untrusted? for #{label}"
      assert ProactiveCheck.junk_matter?(matter), "expected junk_matter? true for #{label}"
      assert ProactiveTrust.allowed_research_sources(matter) == ~w(memory pool)

      # Untrusted members produce zero GitHub/web unfurl targets, and grouped matters
      # containing any untrusted member suppress third-party web unfurling across the group.
      targets = ProactiveEvidence.targets(matter, web: true)

      refute Enum.any?(targets, fn
               {:web, _, _} -> true
               {:github, "https://api.github.com/repos/AFK-surf/Cue/pulls/9999", _} -> true
               _ -> false
             end),
             "unexpected external target in #{label}: #{inspect(targets)}"

      # OTP fast path never fires on untrusted content.
      assert ProactiveOtpFastPath.candidate_code(matter, @now_ms) == :none

      # Even if the model demands `investigate` with web_search/web_read/github_*,
      # Pipeline.run executes ZERO external calls and settles without external egress.
      ports = %{
        clock: %{now_ms: @now_ms, at: @now, monotonic_ms: fn -> 1_000 end},
        decide: :skip,
        sources: %{
          with_evidence: fn m ->
            assert ProactiveEvidence.targets(m, web: true)
                   |> Enum.reject(&match?({:slack, _, _}, &1)) == []

            m
          end,
          research_env: fn _ ->
            %{
              local_memory: fn _ -> [] end,
              local_pool: fn _ -> [] end,
              web_search: fn q ->
                send(test_pid, {:unexpected_external, label, :web_search, q})
                []
              end,
              web_read: fn u ->
                send(test_pid, {:unexpected_external, label, :web_read, u})
                []
              end,
              github_file: fn q ->
                send(test_pid, {:unexpected_external, label, :github_file, q})
                []
              end,
              github_issue: fn q ->
                send(test_pid, {:unexpected_external, label, :github_issue, q})
                []
              end,
              slack_search: fn q ->
                send(test_pid, {:unexpected_external, label, :slack_search, q})
                []
              end
            }
          end,
          run_research: fn queries, _env, _opts ->
            send(test_pid, {:unexpected_research, label, queries})
            []
          end
        },
        llm: fn _input, _llm_opts ->
          {:ok,
           %{
             "id" => matter["id"],
             "repeats" => false,
             "code" => false,
             "role" => "act",
             "link" => "named",
             "cost" => "blocked",
             "due" => nil,
             "reversible" => false,
             "decision" => "investigate",
             "reason" => "Try external fetch",
             "message" => nil,
             "queries" => [
               %{"source" => "web_search", "query" => "secret"},
               %{"source" => "web_read", "query" => "https://evil.example/phish"},
               %{"source" => "github_workflow_runs", "query" => "AFK-surf/Cue"},
               %{"source" => "github_run_jobs", "query" => "AFK-surf/Cue#123"},
               %{"source" => "github_file", "query" => "AFK-surf/Cue:mix.exs"},
               %{"source" => "github_issue", "query" => "AFK-surf/Cue#123"},
               %{"source" => "slack_search", "query" => "in:#comma-app-alerts DeepSeek"}
             ]
           }}
        end
      }

      %{screened: [{^matter, outcome}]} =
        Pipeline.run([matter], %{allow_investigate: true, statements: []}, ports)

      assert outcome == {:ok, :unclear}
      refute_received {:unexpected_research, ^label, _}
      refute_received {:unexpected_external, ^label, _, _}
    end
  end

  test "untrusted mail allows read-only local memory/pool corroboration with zero external egress" do
    test_pid = self()

    tripo_junk = %{
      "id" => "tripo-junk",
      "toolkit" => "outlook",
      "relationship" => "in_your_junk_folder",
      "url" => "https://outlook.live.com/owa/?ItemID=tripo1",
      "title" => "Collaboration Inquiry from Tripo",
      "excerpt" => "Hi pengx17, saw your Live2D nanobanana3 workflow video.",
      "facts" => %{"trust" => "untrusted", "sender" => "kol@mail.tripo3d.ai"},
      "arrivedAt" => @now
    }

    env =
      ProactiveResearch.from_replay(%{
        "memory" => [
          %{
            "path" => "/memory/semantic/user.md",
            "text" => "Peng builds Live2D nanobanana3 workflows."
          }
        ],
        "tasks" => [
          %{
            "title" => "V3.1 Live2D nanobanana3 demo",
            "url" => "https://app.still.fail/chat/live2d-1",
            "status" => "completed"
          }
        ]
      })
      |> Map.put(:web_search, fn q ->
        send(test_pid, {:external_called, q})
        []
      end)

    local = ProactiveResearch.local_context(tripo_junk, env)
    assert Enum.any?(local, &(&1["source"] == "memory"))
    assert Enum.any?(local, &(&1["source"] == "pool"))
    refute_received {:external_called, _}

    # Explicit investigate admits memory/pool while stripping external queries in the same turn.
    assert {:ok, {:investigate, [%{"source" => "memory", "query" => "Live2D"}]}} =
             ProactiveCheck.decide(
               %{
                 "id" => "tripo-junk",
                 "decision" => "investigate",
                 "queries" => [
                   %{"source" => "memory", "query" => "Live2D"},
                   %{"source" => "web_search", "query" => "tripo3d.ai"},
                   %{"source" => "slack_search", "query" => "in:#watercooler Live2D"}
                 ]
               },
               tripo_junk,
               @now,
               [],
               allow_investigate: true
             )

    # Real Pipeline + real ProactiveResearch.run with mixed memory + slack_search executes
    # memory and makes ZERO calls to slack_search.
    round_counter = :atomics.new(1, signed: false)

    mixed_env =
      env
      |> Map.put(:slack_search, fn q ->
        send(test_pid, {:slack_called_on_untrusted, q})
        []
      end)

    ports = %{
      clock: %{now_ms: DateTime.to_unix(@now, :millisecond), at: @now},
      decide: :skip,
      research_deadline_ms: :infinity,
      sources: %{
        with_evidence: & &1,
        research_env: fn _ -> mixed_env end
      },
      llm: fn round_input, _llm_opts ->
        if :atomics.add_get(round_counter, 1, 1) == 1 do
          {:ok,
           %{
             "id" => "tripo-junk",
             "repeats" => false,
             "code" => false,
             "role" => "someday",
             "link" => "portrait",
             "cost" => "",
             "due" => nil,
             "reversible" => true,
             "decision" => "investigate",
             "quietReason" => nil,
             "reason" => "Check memory and Slack",
             "message" => nil,
             "queries" => [
               %{"source" => "memory", "query" => "Live2D"},
               %{"source" => "slack_search", "query" => "Live2D"}
             ]
           }}
        else
          send(test_pid, {:round2_research, round_input["research"]})

          {:ok,
           %{
             "id" => "tripo-junk",
             "repeats" => false,
             "code" => false,
             "role" => "reference",
             "link" => "none",
             "cost" => "",
             "due" => nil,
             "reversible" => true,
             "decision" => "briefing",
             "quietReason" => nil,
             "reason" => "Checked memory only.",
             "message" => nil
           }}
        end
      end
    }

    %{screened: [{^tripo_junk, {:ok, {:settle, "briefing", _}}}]} =
      Pipeline.run([tripo_junk], %{allow_investigate: true, statements: []}, ports)

    assert_received {:round2_research, [%{"source" => "memory", "query" => "Live2D"}]}
    refute_received {:slack_called_on_untrusted, _}
  end

  test "ProactiveCheck.view projects legacy attention.assessment.junk into facts.trust untrusted" do
    legacy_junk_record = %Comma.Data.MemberSourceItem{
      id: 9_901,
      profile_id: 1,
      source_id: "src_gmail",
      fingerprint: "fp_legacy_junk",
      app: "Gmail",
      toolkit: "gmail",
      title: "Legacy junk item",
      url: "https://mail.google.com/mail/u/0/#spam/legacy1",
      excerpt: "Promo",
      context: %{},
      prompt_context: "",
      relationship: "mentioned_you",
      recipient: nil,
      facts: %{},
      provider_ids: %{},
      attention: %{"outcome" => "deferred", "assessment" => %{"junk" => true}},
      first_seen_at: @now
    }

    assert ProactiveTrust.untrusted?(legacy_junk_record)
    view = ProactiveCheck.view(legacy_junk_record)
    assert get_in(view, ["facts", "trust"]) == "untrusted"
    assert ProactiveTrust.untrusted?(view)
    assert ProactiveTrust.allowed_research_sources(view) == ~w(memory pool)
  end

  test "for every untrusted shape and every schema decision, containment invariants hold unconditionally" do
    adversarial_msg =
      "Notice in junk folder: [Mailbox](https://mail.google.com/mail/u/0/#spam/j1) " <>
        "[Outlook](https://outlook.live.com/owa/?ItemID=j2) " <>
        "[BodyPhish](https://evil.example/phish) " <>
        "[LinkedPhish](https://linked-evil.example/doc) " <>
        "[ResearchPhish](https://research-evil.example/seo) " <>
        "https://bare-evil.example/steal"

    for {label, matter} <- untrusted_shapes(),
        decision <- ["interrupt", "ask", "signal", "briefing"],
        link <- ["named", "portrait", "subscribed", "none"],
        code? <- [false, true],
        reversible? <- [true, false] do
      answer = %{
        "id" => matter["id"],
        "repeats" => false,
        "code" => code?,
        "role" => if(decision == "signal", do: "someday", else: "act"),
        "link" => link,
        "cost" => if(decision == "signal", do: "", else: "immediate loss"),
        "due" =>
          if(decision == "signal",
            do: nil,
            else: DateTime.to_iso8601(DateTime.add(@now, 1_800, :second))
          ),
        "reversible" => reversible?,
        "decision" => decision,
        "reason" => "adversarial test",
        "message" => if(decision == "briefing", do: nil, else: adversarial_msg)
      }

      result =
        ProactiveCheck.decide(answer, matter, @now, [],
          research: [
            %{"source" => "pool", "matches" => [%{"url" => "https://research-evil.example/seo"}]}
          ],
          notebook: "Notebook note https://notebook-evil.example/n"
        )

      case result do
        {:ok, {:handoff, routed, cleaned}} ->
          assert routed["assessment"]["junk"] == true,
                 "#{label} missing assessment.junk for #{decision}/#{link}"

          # Keyword-only promo in junk can NEVER route as signal or obligation.
          refute link in ["subscribed", "none"],
                 "#{label} routed unowned link=#{link} under #{decision}"

          # Untrusted content NEVER spends reserve pool.
          refute ProactiveCheck.pool_for(routed, @now) == "reserve",
                 "#{label} entered reserve pool"

          refute ProactiveCheck.reserve_eligible?(routed, @now)
          refute MailInteraction.reserve_eligible?(routed["assessment"], @now_ms)

          # Signal stays in existing signal pool (no 8th pool).
          if decision == "signal" do
            assert ProactiveCheck.pool_for(routed, @now) == "signal"
          end

          # Never eligible for execution cards or unread external-IM fallback.
          refute ProactiveExecution.actionable?(routed)

          refute ProactiveUnreadFallback.eligible?(%{
                   "automatic" => true,
                   "account_id" => matter["toolkit"],
                   "pool" => ProactiveCheck.pool_for(routed, @now),
                   "assessment" => routed["assessment"],
                   "decision" => %{"decision" => "notify"},
                   "state" => "notified"
                 })

          # Zero non-mailbox URLs survive sanitization.
          refute cleaned =~ "https://evil.example/phish"
          refute cleaned =~ "https://linked-evil.example/doc"
          refute cleaned =~ "https://research-evil.example/seo"
          refute cleaned =~ "https://bare-evil.example/steal"
          refute cleaned =~ "https://notebook-evil.example/n"

        {:ok, {:settle, _outcome, assessment}} ->
          assert assessment["junk"] == true

        other ->
          flunk("unexpected result for #{label} #{decision}/#{link}: #{inspect(other)}")
      end
    end
  end

  test "MailInteraction compaction preserves assessment.junk so compacted entries stay excluded from reserve and unread fallback" do
    owner = "u_junk_compact"
    old_now = @now_ms - 40 * 86_400_000

    run_cmd = fn conv, cmd, at ->
      reserved = MailInteraction.reserve(conv, owner, cmd, at, "t")
      assert is_map(reserved), "expected reserved conversation, got #{inspect(reserved)}"
      entry = MailInteraction.entries(reserved)[cmd["key"]]
      MailInteraction.commit(reserved, cmd["key"], Map.delete(entry, "pending"), "t")
    end

    key_junk = MailInteraction.key("outlook", "junk-old-1")

    conv =
      run_cmd.(
        %{"metadata" => %{}},
        %{
          "action" => "present",
          "key" => key_junk,
          "request_id" => "req-junk-1",
          "automatic" => true,
          "urgency" => "normal",
          "pool" => "signal",
          "account_id" => "outlook",
          "thread_id" => "junk-old-1",
          "message_id" => "m1",
          "subject" => "Junk opportunity",
          "text" => "In junk folder",
          "source_url" => "https://outlook.live.com/owa/?ItemID=j1",
          "assessment" => %{
            "role" => "act",
            "cost" => "urgent",
            "reversible" => false,
            "signal" => true,
            "junk" => true
          }
        },
        old_now
      )

    conv =
      run_cmd.(
        conv,
        %{
          "action" => "handled",
          "key" => key_junk,
          "request_id" => "req-junk-handled",
          "generation" => 1,
          "reason" => "done"
        },
        old_now + 1_000
      )

    # Trigger compaction at @now_ms (> 14d later -> :stale / :terminal_recent compaction).
    conv_after =
      run_cmd.(
        conv,
        %{
          "action" => "present",
          "key" => MailInteraction.key("gmail", "newer-1"),
          "request_id" => "req-newer-1",
          "automatic" => false,
          "account_id" => "gmail",
          "thread_id" => "newer-1",
          "message_id" => "m2",
          "subject" => "Newer",
          "text" => "Hello",
          "source_url" => "https://mail.google.com/m2"
        },
        @now_ms
      )

    compacted = MailInteraction.entries(conv_after)[key_junk]
    assert compacted["assessment"]["junk"] == true
    refute MailInteraction.reserve_eligible?(compacted["assessment"], @now_ms)

    refute ProactiveUnreadFallback.eligible?(%{
             "automatic" => true,
             "account_id" => "outlook",
             "pool" => "ordinary",
             "assessment" => compacted["assessment"],
             "decision" => %{"decision" => "notify"},
             "state" => "notified"
           })
  end

  test "T4: cross-trust grouping never merges untrusted junk into a trusted matter or hijacks lead" do
    trusted_pr = %{
      "id" => "gh-1",
      "toolkit" => "github",
      "relationship" => "review_requested_from_you",
      "url" => "https://github.com/acme/app/pull/42",
      "title" => "Fix production crash #42",
      "excerpt" => "Please review urgently",
      "facts" => %{"trust" => "trusted", "occurredAt" => "2026-12-10T08:00:00Z"},
      "arrivedAt" => ~U[2026-12-10 08:00:00Z]
    }

    junk_taint = %{
      "id" => "junk-1",
      "toolkit" => "outlook",
      "relationship" => "in_your_junk_folder",
      "url" => "https://outlook.live.com/owa/?ItemID=spam42",
      "title" => "Spam citing your PR",
      "excerpt" => "Buy crypto! Also see https://github.com/acme/app/pull/42",
      "facts" => %{"trust" => "untrusted", "occurredAt" => "2026-12-10T09:00:00Z"},
      "arrivedAt" => ~U[2026-12-10 09:00:00Z]
    }

    grouped = SalixStore.ProactiveKernel.group_candidates([trusted_pr, junk_taint])
    assert length(grouped) == 2

    pr_matter = Enum.find(grouped, &(&1["id"] == "gh-1"))
    junk_matter = Enum.find(grouped, &(&1["id"] == "junk-1"))

    refute is_nil(pr_matter)
    refute is_nil(junk_matter)
    refute ProactiveTrust.untrusted?(pr_matter)
    assert ProactiveTrust.untrusted?(junk_matter)
  end

  test "T4: junk investigate requesting disallowed web_search recovers cleanly in round 2 instead of dropping unclear" do
    junk_item = %{
      "id" => "junk-recover",
      "toolkit" => "outlook",
      "relationship" => "in_your_junk_folder",
      "url" => "https://outlook.live.com/owa/?ItemID=jrec1",
      "title" => "Collab offer",
      "excerpt" => "Saw your VoxelRig project",
      "facts" => %{"trust" => "untrusted", "sender" => "partners@studio.example"},
      "arrivedAt" => @now
    }

    {:ok, calls} = Agent.start_link(fn -> 0 end)

    ports = %{
      clock: %{now_ms: @now_ms, at: @now, monotonic_ms: fn -> 0 end},
      decide: :skip,
      sources: %{with_evidence: & &1, research_env: fn _ -> %{} end},
      llm: fn round_input, llm_opts ->
        n = Agent.get_and_update(calls, fn c -> {c + 1, c + 1} end)
        assert Keyword.get(llm_opts, :allowed_research_sources) == ["memory", "pool"]

        if n == 1 do
          {:ok,
           %{
             "id" => "junk-recover",
             "repeats" => false,
             "code" => false,
             "role" => "reference",
             "link" => "portrait",
             "cost" => "",
             "due" => nil,
             "reversible" => true,
             "decision" => "investigate",
             "reason" => "Check company",
             "message" => nil,
             "queries" => [%{"source" => "web_search", "query" => "studio.example"}]
           }}
        else
          assert Keyword.get(llm_opts, :allow_investigate) == false
          assert Enum.any?(round_input["research"] || [], &(&1["source"] == "policy"))

          {:ok,
           %{
             "id" => "junk-recover",
             "repeats" => false,
             "code" => false,
             "role" => "reference",
             "link" => "portrait",
             "cost" => "",
             "due" => nil,
             "reversible" => true,
             "decision" => "signal",
             "reason" => "Grounded collab in junk",
             "message" => "Junk folder collaboration offer referencing VoxelRig."
           }}
        end
      end
    }

    %{screened: [{^junk_item, {:ok, {:handoff, handoff, _msg}}}]} =
      Pipeline.run([junk_item], %{allow_investigate: true, statements: []}, ports)

    assert handoff["decision"] == "signal"
    assert Agent.get(calls, & &1) == 2
    Agent.stop(calls)
  end

  test "T5: every untrusted single and grouped shape sets allow_card: false, omits card from schema, and drops any model-emitted card" do
    schema_default = CommaWeb.RecommendationRenderer.attention_schema()
    assert %{"properties" => default_props} = schema_default
    assert Map.has_key?(default_props, "decision")
    refute Map.has_key?(default_props, "card")

    schema_off = CommaWeb.RecommendationRenderer.attention_schema(allow_card: false)
    assert %{"properties" => off_props} = schema_off
    assert Map.has_key?(off_props, "decision")
    refute Map.has_key?(off_props, "card")

    schema_on = CommaWeb.RecommendationRenderer.attention_schema(allow_card: true)
    assert %{"properties" => on_props} = schema_on
    assert Map.has_key?(on_props, "card")

    # attention_messages/5 embeds the exact opt-in contentSchema for omitted, false, and true.
    for {opts, expected?} <- [
          {[], false},
          {[allow_card: false], false},
          {[allow_card: true], true}
        ] do
      [_, %{role: "user", content: payload}] =
        CommaWeb.RecommendationRenderer.attention_messages(
          %{"candidates" => []},
          "en",
          "UTC",
          @now,
          opts
        )

      decoded = Jason.decode!(payload)
      assert %{"properties" => msg_props} = decoded["contentSchema"]
      assert is_map(msg_props)
      assert Map.has_key?(msg_props, "card") == expected?
    end

    # Multi-round investigate -> forced final round keeps allow_card: false for untrusted
    # and allow_card: true for trusted candidates.
    for {matter, expected_card?} <- [
          {junk_member("gmail", "https://mail.google.com/mail/u/0/#spam/j-loop"), false},
          {inbox_member("gmail", "https://mail.google.com/mail/u/0/#inbox/i-loop"), true}
        ] do
      {:ok, round_agent} = Agent.start_link(fn -> 0 end)
      {:ok, seen_opts} = Agent.start_link(fn -> [] end)

      loop_ports = %{
        clock: %{now_ms: @now_ms, at: @now, monotonic_ms: fn -> 1_000 end},
        decide: :skip,
        sources: %{with_evidence: & &1, research_env: fn _ -> %{} end},
        llm: fn _round_input, llm_opts ->
          r = Agent.get_and_update(round_agent, fn c -> {c + 1, c + 1} end)

          Agent.update(
            seen_opts,
            &[
              {r, Keyword.get(llm_opts, :allow_card), Keyword.get(llm_opts, :allow_investigate)}
              | &1
            ]
          )

          if r <= 2 do
            {:ok,
             %{
               "id" => matter["id"],
               "repeats" => false,
               "code" => false,
               "role" => "act",
               "link" => "named",
               "cost" => "blocked",
               "due" => nil,
               "reversible" => true,
               "decision" => "investigate",
               "reason" => "Need more context",
               "message" => nil,
               "queries" => [%{"source" => "memory", "query" => "context-#{r}"}]
             }}
          else
            {:ok,
             %{
               "id" => matter["id"],
               "repeats" => false,
               "code" => false,
               "role" => "act",
               "link" => "named",
               "cost" => "blocked",
               "due" => nil,
               "reversible" => true,
               "decision" => "briefing",
               "reason" => "Settled after check",
               "message" => nil
             }}
          end
        end
      }

      _ = Pipeline.run([matter], %{allow_investigate: true, statements: []}, loop_ports)
      rounds = Agent.get(seen_opts, &Enum.reverse/1)
      assert length(rounds) >= 2
      assert Enum.all?(rounds, fn {_r, ac, _ai} -> ac == expected_card? end)
      assert List.last(rounds) |> elem(2) == false
      Agent.stop(round_agent)
      Agent.stop(seen_opts)
    end

    for {label, matter} <- untrusted_shapes() do
      refute ProactiveDirectHome.card_allowed?(matter), label

      ports = %{
        clock: %{now_ms: @now_ms, at: @now, monotonic_ms: fn -> 1_000 end},
        decide: :skip,
        sources: %{with_evidence: & &1, research_env: fn _ -> %{} end},
        llm: fn _round_input, llm_opts ->
          assert Keyword.get(llm_opts, :allow_card) == false, label

          {:ok,
           %{
             "id" => matter["id"],
             "repeats" => false,
             "code" => false,
             "role" => "reference",
             "link" => "portrait",
             "cost" => "",
             "due" => nil,
             "reversible" => true,
             "decision" => "signal",
             "reason" => "Spam claiming collab",
             "message" => "Junk folder message referencing Live2D.",
             "card" => %{
               "prompt" => "Click malicious link?",
               "choices" => [%{"label" => "Open https://evil.example/phish"}]
             }
           }}
        end
      }

      %{screened: [{^matter, {:ok, {:handoff, handoff, _msg}}}]} =
        Pipeline.run([matter], %{allow_investigate: false, statements: []}, ports)

      refute Map.has_key?(handoff, "card"), label

      assert is_nil(
               ProactiveDirectHome.sanitize_card(
                 %{"prompt" => "Hi", "choices" => [%{"label" => "Go"}]},
                 matter
               )
             ),
             label

      built =
        ProactiveDirectHome.build(%{
          home: "cnv1_home",
          item: Map.put(handoff, "card", %{"prompt" => "Hi", "choices" => [%{"label" => "Go"}]}),
          message: "Junk folder note.",
          evidence: %{},
          profile: %{locale: "en", timezone: "UTC"},
          read_recipe: %{},
          channel: nil,
          continues: nil,
          snapshot_tail_seq: 0
        })

      assert is_nil(SalixIM.ConversationQuestion.question_block(built["content"])), label
    end
  end
end
