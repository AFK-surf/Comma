defmodule CommaWeb.MemberPortraitDesktopFeedbackTest do
  @moduledoc """
  Focused tests for `CommaWeb.MemberPortrait` reading explicit owner decisions
  (`accepted_task`, `draft_steered`, `dismissed`) from the SSOT
  `ProactiveOwnerContext.desktop_focus/6` projection.
  """

  use Comma.DataCase, async: false
  use SalixAgent.TestSupport.Settle, scope: ["Elixir.CommaWeb", "Elixir.Comma"]
  use Oban.Testing, repo: Comma.Repo

  alias Comma.{ProactiveDrafts, Recommendations, Repo}
  alias CommaWeb.{HomeMail, MemberPortrait, ProactiveOwnerContext}
  alias CommaWeb.LocalRecommendationFlowSupport.DraftLLM
  alias SalixIM.{ConversationServer, MailInteraction}

  import CommaWeb.LocalRecommendationFlowSupport,
    except: [
      all_enqueued: 1,
      assert_enqueued: 1,
      perform_job: 2,
      perform_job: 3,
      refute_enqueued: 1
    ]

  setup do: setup_local_recommendation_flow!()

  @accepted_url "https://github.com/acme/payments/pull/42"
  @steered_url "https://acme.slack.com/archives/C0PAY01/p1797760000000100"
  @dismissed_url "https://mail.google.com/mail/u/0/#inbox/vendor-digest-9"
  @ready_url "https://github.com/acme/payments/pull/99"
  @today ~D[2026-12-23]

  describe "MemberPortrait.input/6, has_evidence?/1, and build/3 positive vs negative desktopFeedback authorization" do
    test "positive accepted_task and draft_steered ground ongoing/duty/watch while dismissed grounds only exclusion/preference" do
      desktop_feedback = [
        %{
          "status" => "accepted_task",
          "title" => "Stabilize checkout retry worker",
          "url" => @accepted_url,
          "toolkit" => "github",
          "updatedAt" => "2026-12-23T08:00:00Z"
        },
        %{
          "status" => "draft_steered",
          "title" => "Billing migration checklist",
          "url" => @steered_url,
          "toolkit" => "slack",
          "kind" => "prd",
          "updatedAt" => "2026-12-23T09:00:00Z"
        },
        %{
          "status" => "dismissed",
          "title" => "AcmeVendor weekly marketing newsletter",
          "url" => @dismissed_url,
          "toolkit" => "gmail",
          "updatedAt" => "2026-12-23T07:00:00Z"
        },
        # Passive unacknowledged draft must be stripped even if passed directly in extra.
        %{
          "status" => "draft_ready",
          "title" => "Unacknowledged passive draft",
          "url" => @ready_url,
          "toolkit" => "github",
          "kind" => "prd",
          "updatedAt" => "2026-12-23T09:30:00Z"
        }
      ]

      input =
        MemberPortrait.input([], [], [], nil, [], %{"desktopFeedback" => desktop_feedback})

      assert MemberPortrait.has_evidence?(input)

      assert Enum.map(input["desktopFeedback"], & &1["status"]) == [
               "accepted_task",
               "draft_steered",
               "dismissed"
             ]

      answer = %{
        "entries" => [
          %{
            "kind" => "ongoing",
            "text" => "Stabilizing checkout retry worker in acme/payments",
            "evidence" => [@accepted_url],
            "watch" => ["repo:acme/payments"]
          },
          %{
            "kind" => "duty",
            "text" => "Driving Billing migration checklist",
            "evidence" => [@steered_url],
            "watch" => ["term:Billing"]
          },
          %{
            "kind" => "exclusion",
            "text" => "Skip AcmeVendor weekly marketing newsletters",
            "evidence" => [@dismissed_url],
            "watch" => ["term:AcmeVendor"]
          },
          %{
            "kind" => "preference",
            "text" => "Do not surface vendor newsletter drafts",
            "evidence" => ["desktopFeedback"]
          },
          # Must be rejected: dismissed URL cannot ground ongoing, duty, or interest.
          %{
            "kind" => "ongoing",
            "text" => "Tracking AcmeVendor weekly marketing newsletter",
            "evidence" => [@dismissed_url]
          },
          %{
            "kind" => "duty",
            "text" => "Owns AcmeVendor weekly marketing newsletter",
            "evidence" => [@dismissed_url]
          },
          %{
            "kind" => "interest",
            "text" => "Follows AcmeVendor newsletters",
            "evidence" => [@dismissed_url]
          },
          # Must be rejected: passive draft_ready URL was stripped.
          %{
            "kind" => "ongoing",
            "text" => "Unacknowledged passive draft work",
            "evidence" => [@ready_url]
          },
          # Positive entry must not inherit watch terms from dismissed items into active_corpus.
          %{
            "kind" => "ongoing",
            "text" => "Checkout retry follow-up",
            "evidence" => [@accepted_url],
            "watch" => ["term:AcmeVendor"]
          },
          # Coarse "desktopFeedback" section tag must NOT ground ongoing, duty, or interest
          # even when positive items are present (positive items must cite their specific URL).
          %{
            "kind" => "ongoing",
            "text" => "Ongoing via coarse desktopFeedback tag",
            "evidence" => ["desktopFeedback"]
          },
          %{
            "kind" => "duty",
            "text" => "Duty via coarse desktopFeedback tag",
            "evidence" => ["desktopFeedback"]
          },
          %{
            "kind" => "interest",
            "text" => "Interest via coarse desktopFeedback tag",
            "evidence" => ["desktopFeedback"],
            "watch" => ["term:AcmeVendor"]
          }
        ]
      }

      assert {:ok, entries} = MemberPortrait.build(answer, input, @today)

      by_text = Map.new(entries, &{&1["text"], &1})

      assert by_text["Stabilizing checkout retry worker in acme/payments"]["kind"] == "ongoing"

      assert by_text["Stabilizing checkout retry worker in acme/payments"]["watch"] == [
               "repo:acme/payments"
             ]

      assert by_text["Driving Billing migration checklist"]["kind"] == "duty"
      assert by_text["Driving Billing migration checklist"]["watch"] == ["term:Billing"]
      assert by_text["Skip AcmeVendor weekly marketing newsletters"]["kind"] == "exclusion"

      assert by_text["Skip AcmeVendor weekly marketing newsletters"]["watch"] == [
               "term:AcmeVendor"
             ]

      assert by_text["Do not surface vendor newsletter drafts"]["kind"] == "preference"

      refute Map.has_key?(by_text, "Tracking AcmeVendor weekly marketing newsletter")
      refute Map.has_key?(by_text, "Owns AcmeVendor weekly marketing newsletter")
      refute Map.has_key?(by_text, "Follows AcmeVendor newsletters")
      refute Map.has_key?(by_text, "Unacknowledged passive draft work")

      # Dismissed text did not pollute active_corpus (and entry itself survived).
      assert %{"kind" => "ongoing"} = checkout_followup = by_text["Checkout retry follow-up"]
      assert checkout_followup["watch"] == nil

      # Coarse "desktopFeedback" section tag cannot ground ongoing, duty, or interest.
      refute Map.has_key?(by_text, "Ongoing via coarse desktopFeedback tag")
      refute Map.has_key?(by_text, "Duty via coarse desktopFeedback tag")
      refute Map.has_key?(by_text, "Interest via coarse desktopFeedback tag")
    end

    test "same URL in ownWork and dismissed desktopFeedback keeps dismissed title out of interest watch corpus" do
      shared_url = "https://github.com/acme/payments/pull/777"

      own_work = [
        %{
          "app" => "GitHub",
          "title" => "Billing retry worker refactor",
          "url" => shared_url,
          "relationship" => "authored_by_you"
        }
      ]

      desktop_feedback = [
        %{
          "status" => "dismissed",
          "title" => "AcmeVendor marketing digest",
          "url" => shared_url,
          "toolkit" => "github",
          "updatedAt" => "2026-12-23T07:00:00Z"
        }
      ]

      input =
        MemberPortrait.input([], [], [], nil, own_work, %{
          "desktopFeedback" => desktop_feedback
        })

      answer = %{
        "entries" => [
          %{
            "kind" => "interest",
            "text" => "Follows Billing retry tooling",
            "evidence" => [shared_url],
            "watch" => ["term:Billing", "term:AcmeVendor"]
          },
          %{
            "kind" => "exclusion",
            "text" => "Skip AcmeVendor marketing digests",
            "evidence" => [shared_url],
            "watch" => ["term:AcmeVendor"]
          }
        ]
      }

      assert {:ok, entries} = MemberPortrait.build(answer, input, @today)
      by_text = Map.new(entries, &{&1["text"], &1})

      assert %{"kind" => "interest", "watch" => ["term:Billing"]} =
               by_text["Follows Billing retry tooling"]

      assert %{"kind" => "exclusion", "watch" => ["term:AcmeVendor"]} =
               by_text["Skip AcmeVendor marketing digests"]
    end

    test "dismissed-only desktopFeedback triggers has_evidence?/1 and blocks desktopFeedback tag from grounding ongoing or duty" do
      input =
        MemberPortrait.input([], [], [], nil, [], %{
          "desktopFeedback" => [
            %{
              "status" => "dismissed",
              "title" => "Quarterly promo blast",
              "url" => @dismissed_url,
              "toolkit" => "gmail",
              "updatedAt" => "2026-12-23T07:00:00Z"
            }
          ]
        })

      assert MemberPortrait.has_evidence?(input)

      answer = %{
        "entries" => [
          %{
            "kind" => "ongoing",
            "text" => "Should not learn dismissed item via section tag",
            "evidence" => ["desktopFeedback"]
          },
          %{
            "kind" => "duty",
            "text" => "Should not learn dismissed duty via section tag",
            "evidence" => ["desktopFeedback"]
          },
          %{
            "kind" => "exclusion",
            "text" => "Ignore quarterly promo blasts",
            "evidence" => ["desktopFeedback"]
          },
          %{
            "kind" => "preference",
            "text" => "Keep quarterly promo blasts out of desktop suggestions",
            "evidence" => [@dismissed_url]
          }
        ]
      }

      assert {:ok, entries} = MemberPortrait.build(answer, input, @today)
      texts = Enum.map(entries, & &1["text"])

      assert "Ignore quarterly promo blasts" in texts
      assert "Keep quarterly promo blasts out of desktop suggestions" in texts
      refute "Should not learn dismissed item via section tag" in texts
      refute "Should not learn dismissed duty via section tag" in texts
    end
  end

  describe "MemberPortrait.desktop_feedback/5 and MemberPortrait.perform/1 end-to-end filtering" do
    test "reads only authorized explicit remote decisions through ProactiveOwnerContext.desktop_focus/6 and persists portrait" do
      {user, workspace, profile, _token} = generation_fixture!()
      owner = user["id"]
      group = workspace["default_group_id"]
      agent = workspace["router_agent_id"]

      connect_github!(user, workspace)
      assert :ok = CommaWeb.RecommendationRuntime.sync_sources(profile.id)
      assert {:ok, profile} = Recommendations.get_runtime_profile(workspace["id"], owner)
      gh_source = Enum.find(profile.sources, &(&1["appId"] == "github"))
      {:ok, profile} = Recommendations.reconcile_discovered_sources(profile.id, [gh_source])
      {:ok, _} = Recommendations.set_relevance_mode(user, %{}, workspace["id"], "member")
      profile = Repo.get!(Comma.Data.RecommendationProfile, profile.id)

      {:ok, ws_map, _home_ctx, home} = HomeMail.context(user, %{}, group)

      {:ok, gh_id} = CommaWeb.RecommendationMemberIdentity.resolve(ws_map, owner, gh_source)
      gh_subj = Comma.ProactiveRootIdentity.subject("github", gh_id)
      gh_ref = %{"id" => gh_source["connectionId"], "toolkit" => "github", "subject" => gh_subj}

      now = SystemsClock.utc_now()
      now_ms = DateTime.to_unix(now, :millisecond)

      apply_tr = fn actor, action, root, ts_ms, extra ->
        {:ok, conv} = SalixIM.Conversations.get_group_conversation_record(group, home)
        existing = MailInteraction.tr_entries(conv)[MailInteraction.tr_key(root)] || %{}

        cmd =
          Map.merge(
            %{
              "action" => action,
              "key" => MailInteraction.tr_key(root),
              "root_key" => root,
              "anchor" => "github:acme/payments/pull/#{root}",
              "title" => "PR #{root}",
              "source_url" => "https://github.com/acme/payments/pull/#{root}",
              "request_id" => "req-#{action}-#{root}-#{ts_ms}",
              "evidence_rev" => "ev1:#{root}",
              "intent_epoch" => existing["message_id"]
            },
            extra
          )

        assert {:ok, _} = ConversationServer.mail_tr(group, home, actor, cmd)
      end

      # 0. Expired (>24h) dismissed item recorded before advancing clock -> MUST be excluded.
      apply_tr.(owner, "tr_observe", "expired1", now_ms - 5_000, %{
        "anchor" => "github:acme/payments/pull/503",
        "source_url" => "https://github.com/acme/payments/pull/503",
        "title" => "Expired dismissed PR",
        "source_refs" => [gh_ref]
      })

      apply_tr.(owner, "tr_dismiss", "expired1", now_ms - 4_000, %{})

      SystemsClock.advance(25 * 3_600_000)
      now = SystemsClock.utc_now()
      now_ms = DateTime.to_unix(now, :millisecond)

      # 1. Authorized remote accepted_task -> MUST be included.
      apply_tr.(owner, "tr_observe", "42", now_ms - 60_000, %{
        "anchor" => "github:acme/payments/pull/42",
        "source_url" => @accepted_url,
        "title" => "Stabilize checkout retry worker",
        "source_refs" => [gh_ref]
      })

      apply_tr.(owner, "tr_accept", "42", now_ms - 50_000, %{
        "lane" => "T",
        "target" => %{"kind" => "sandbox"}
      })

      {:ok, conv_after_accept} = SalixIM.Conversations.get_group_conversation_record(group, home)

      acc_receipt =
        MailInteraction.tr_entries(conv_after_accept)[MailInteraction.tr_key("42")][
          "acceptance_receipt"
        ]

      apply_tr.(owner, "tr_link_task", "42", now_ms - 45_000, %{
        "task_id" => "task_desktop_42",
        "delegate_request_id" => acc_receipt["delegate_request_id"]
      })

      # 2. Authorized remote draft_steered -> MUST be included.
      apply_tr.(owner, "tr_observe", "43", now_ms - 40_000, %{
        "anchor" => "github:acme/payments/pull/43",
        "source_url" => "https://github.com/acme/payments/pull/43",
        "title" => "Payment ledger migration",
        "source_refs" => [gh_ref]
      })

      {:ok, conv_43} = SalixIM.Conversations.get_group_conversation_record(group, home)
      epoch_43 = MailInteraction.tr_entries(conv_43)[MailInteraction.tr_key("43")]["message_id"]

      {:ok, steered_draft} =
        ProactiveDrafts.put(
          %{
            profile_id: profile.id,
            owner_user_id: owner,
            workspace_id: workspace["id"],
            root_key: "43",
            mail_key: MailInteraction.tr_key("43"),
            intent_epoch: epoch_43,
            evidence_rev: "ev1:43",
            title: "Payment ledger migration plan",
            body_markdown: "Steered plan body",
            artifact_kind: "prd",
            contributing_sources: [
              %{
                "source_id" => gh_source["connectionId"],
                "toolkit" => "github",
                "account_subject" => gh_subj
              }
            ]
          },
          now,
          fn _handle -> :ok end
        )

      {:ok, steered_draft} =
        steered_draft
        |> Ecto.Changeset.change(draft_rev: 2)
        |> Repo.update()

      apply_tr.(owner, "tr_draft", "43", now_ms - 35_000, %{
        "draft_id" => steered_draft.id,
        "draft_rev" => 1,
        "source_refs" => [gh_ref]
      })

      apply_tr.(owner, "tr_draft", "43", now_ms - 30_000, %{
        "draft_id" => steered_draft.id,
        "draft_rev" => 2,
        "steer" => true,
        "source_refs" => [gh_ref]
      })

      # 3. Authorized remote dismissed -> MUST be included (for exclusion/preference only).
      apply_tr.(owner, "tr_observe", "44", now_ms - 25_000, %{
        "anchor" => "github:acme/payments/pull/44",
        "source_url" => "https://github.com/acme/payments/pull/44",
        "title" => "Noisy Dependabot bump",
        "source_refs" => [gh_ref]
      })

      apply_tr.(owner, "tr_dismiss", "44", now_ms - 20_000, %{})

      # 4. Passive draft_ready (unacknowledged) -> MUST be excluded from desktopFeedback.
      apply_tr.(owner, "tr_observe", "99", now_ms - 18_000, %{
        "anchor" => "github:acme/payments/pull/99",
        "source_url" => @ready_url,
        "title" => "Passive unacknowledged draft",
        "source_refs" => [gh_ref]
      })

      {:ok, conv_99} = SalixIM.Conversations.get_group_conversation_record(group, home)
      epoch_99 = MailInteraction.tr_entries(conv_99)[MailInteraction.tr_key("99")]["message_id"]

      {:ok, ready_draft} =
        ProactiveDrafts.put(
          %{
            profile_id: profile.id,
            owner_user_id: owner,
            workspace_id: workspace["id"],
            root_key: "99",
            mail_key: MailInteraction.tr_key("99"),
            intent_epoch: epoch_99,
            evidence_rev: "ev1:99",
            title: "Passive unacknowledged draft",
            body_markdown: "Draft body",
            artifact_kind: "prd",
            contributing_sources: [
              %{
                "source_id" => gh_source["connectionId"],
                "toolkit" => "github",
                "account_subject" => gh_subj
              }
            ]
          },
          now,
          fn _handle -> :ok end
        )

      apply_tr.(owner, "tr_draft", "99", now_ms - 15_000, %{
        "draft_id" => ready_draft.id,
        "draft_rev" => 1,
        "source_refs" => [gh_ref]
      })

      # 5. Local desktop_note -> MUST be excluded.
      apply_tr.(owner, "tr_observe", "local1", now_ms - 12_000, %{
        "anchor" => "desktop_note:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
        "source_url" => @accepted_url,
        "title" => "Private scratchpad note",
        "source_refs" => [gh_ref]
      })

      apply_tr.(owner, "tr_dismiss", "local1", now_ms - 11_000, %{})

      # 6. Revoked/unknown source ref -> MUST be excluded.
      apply_tr.(owner, "tr_observe", "revoked1", now_ms - 10_000, %{
        "anchor" => "github:acme/payments/pull/501",
        "source_url" => "https://github.com/acme/payments/pull/501",
        "title" => "Revoked source PR",
        "source_refs" => [
          %{"id" => "revoked-conn", "toolkit" => "github", "subject" => "gh:revoked"}
        ]
      })

      apply_tr.(owner, "tr_dismiss", "revoked1", now_ms - 9_000, %{})

      # 7. Other owner's entry -> MUST be excluded.
      apply_tr.("other-user-id", "tr_observe", "other1", now_ms - 8_000, %{
        "anchor" => "github:acme/payments/pull/502",
        "source_url" => "https://github.com/acme/payments/pull/502",
        "title" => "Other owner PR",
        "source_refs" => [gh_ref]
      })

      apply_tr.("other-user-id", "tr_dismiss", "other1", now_ms - 7_000, %{})

      # 8. Muted scope -> MUST be excluded.
      assert {:ok, _} =
               ConversationServer.configure_proactive_scope_rule(
                 group,
                 home,
                 owner,
                 "github_repo:acme/muted",
                 "muted",
                 "acme/muted",
                 "req-mute-acme-muted"
               )

      apply_tr.(owner, "tr_observe", "muted1", now_ms - 6_000, %{
        "anchor" => "github:acme/muted/pull/1",
        "source_url" => "https://github.com/acme/muted/pull/1",
        "title" => "Muted repo PR",
        "source_refs" => [gh_ref]
      })

      apply_tr.(owner, "tr_dismiss", "muted1", now_ms - 5_000, %{})

      # Verify MemberPortrait.desktop_feedback/4 directly against the real Home conversation.
      {:ok, final_conv} = SalixIM.Conversations.get_group_conversation_record(group, home)
      feedback = MemberPortrait.desktop_feedback(ws_map, profile, final_conv, now_ms)

      assert Enum.map(feedback, &{&1["status"], &1["title"]}) |> Enum.sort() == [
               {"accepted_task", "Stabilize checkout retry worker"},
               {"dismissed", "Noisy Dependabot bump"},
               {"draft_steered", "Payment ledger migration plan"}
             ]

      # Issue storage credits so real MemberPortrait.perform/1 can write `/memory/semantic/user.md`.
      {:ok, _grant} =
        BillingCore.Credits.issue_grant(%{
          repo: BillingCore.Repo,
          billing_account_id: workspace["billing_account_id"],
          credits: 100,
          valid_from: DateTime.add(now, -1, :day),
          expires_at: DateTime.add(now, 30, :day),
          source_type: "manual_contract",
          source_id: "portrait-desktop-fb:#{workspace["id"]}",
          source_event_id: "portrait-desktop-fb:#{workspace["id"]}",
          idempotency_key: "portrait-desktop-fb:#{workspace["id"]}"
        })

      DraftLLM.mode(
        {:custom,
         fn messages, _opts ->
           payload = messages |> List.last() |> Map.fetch!(:content) |> Jason.decode!()
           df = payload["desktopFeedback"] || []

           assert Enum.map(df, &Map.take(&1, ["status", "title", "url", "toolkit"]))
                  |> Enum.sort_by(& &1["status"]) == [
                    %{
                      "status" => "accepted_task",
                      "title" => "Stabilize checkout retry worker",
                      "url" => @accepted_url,
                      "toolkit" => "github"
                    },
                    %{
                      "status" => "dismissed",
                      "title" => "Noisy Dependabot bump",
                      "url" => "https://github.com/acme/payments/pull/44",
                      "toolkit" => "github"
                    },
                    %{
                      "status" => "draft_steered",
                      "title" => "Payment ledger migration plan",
                      "url" => "https://github.com/acme/payments/pull/43",
                      "toolkit" => "github"
                    }
                  ]

           encoded_payload = Jason.encode!(payload)

           for forbidden <- [
                 "Private scratchpad note",
                 "Passive unacknowledged draft",
                 "Steered plan body",
                 "Expired dismissed PR",
                 "Revoked source PR",
                 "Other owner PR",
                 "Muted repo PR"
               ] do
             refute encoded_payload =~ forbidden
           end

           {:final,
            Jason.encode!(%{
              "entries" => [
                %{
                  "kind" => "ongoing",
                  "text" => "Stabilizing checkout retry worker",
                  "evidence" => [@accepted_url]
                },
                %{
                  "kind" => "exclusion",
                  "text" => "Ignore noisy Dependabot bumps",
                  "evidence" => ["https://github.com/acme/payments/pull/44"]
                },
                %{
                  "kind" => "ongoing",
                  "text" => "Must not learn dismissed Dependabot bump as ongoing",
                  "evidence" => ["https://github.com/acme/payments/pull/44"]
                }
              ]
            })}
         end}
      )

      assert :ok = perform_job(CommaWeb.MemberPortrait, %{"profile_id" => profile.id})

      {:ok, note} = SalixAgent.AgentWorkspace.read(agent, "/memory/semantic/user.md")
      assert note =~ "About you · ongoing: Stabilizing checkout retry worker"
      assert note =~ "About you · exclusion: Ignore noisy Dependabot bumps"
      refute note =~ "Must not learn dismissed Dependabot bump as ongoing"
      refute note =~ "Passive unacknowledged draft"
      refute note =~ "Private scratchpad note"
    end
  end

  describe "prefilter before truncation, 10/2000B budget reachability, and whitelist enforcement" do
    @prefilter_owner "usr_prefilter_owner"
    @prefilter_ws %{
      "id" => "ws_prefilter",
      "owner_user_id" => @prefilter_owner,
      "kind" => "standard",
      "members" => [%{"user_id" => @prefilter_owner}]
    }
    @prefilter_profile %{
      id: "prof_prefilter",
      user_id: @prefilter_owner,
      timezone: "UTC",
      sources: [
        %{
          "id" => "ca_gh",
          "connectionId" => "ca_gh",
          "toolkit" => "github",
          "subject" => "gh:101",
          "enabled" => true
        }
      ]
    }
    @gh_ref %{"id" => "ca_gh", "toolkit" => "github", "subject" => "gh:101"}

    defp tr_apply!(conv, action, root, ts_ms, extra \\ %{}) do
      existing = MailInteraction.tr_entries(conv)[MailInteraction.tr_key(root)] || %{}

      cmd =
        Map.merge(
          %{
            "action" => action,
            "key" => MailInteraction.tr_key(root),
            "root_key" => root,
            "anchor" => "github:acme/payments/pull/#{root}",
            "title" => "PR #{root}",
            "source_url" => "https://github.com/acme/payments/pull/#{root}",
            "request_id" => "req-#{action}-#{root}-#{ts_ms}",
            "evidence_rev" => "ev1:#{root}",
            "intent_epoch" => existing["message_id"]
          },
          extra
        )

      %{} = MailInteraction.tr_apply(conv, @prefilter_owner, cmd, ts_ms, "df")
    end

    defp add_accepted_task!(conv, root, title, ts_ms) do
      conv
      |> tr_apply!("tr_observe", root, ts_ms - 200, %{
        "title" => title,
        "source_refs" => [@gh_ref]
      })
      |> tr_apply!("tr_accept", root, ts_ms - 100, %{
        "lane" => "T",
        "target" => %{"kind" => "sandbox"}
      })
      |> then(fn c ->
        rec = MailInteraction.tr_entries(c)[MailInteraction.tr_key(root)]["acceptance_receipt"]

        tr_apply!(c, "tr_link_task", root, ts_ms, %{
          "task_id" => "task_#{root}",
          "delegate_request_id" => rec["delegate_request_id"]
        })
      end)
    end

    defp make_draft_row(conv, root, draft_id, draft_rev, title, now) do
      epoch = MailInteraction.tr_entries(conv)[MailInteraction.tr_key(root)]["message_id"]

      %{
        id: draft_id,
        draft_rev: draft_rev,
        root_key: root,
        mail_key: MailInteraction.tr_key(root),
        title: title,
        artifact_kind: "prd",
        expires_at: DateTime.add(now, 3_600, :second),
        intent_epoch: epoch,
        contributing_sources: [
          %{"source_id" => "ca_gh", "toolkit" => "github", "account_subject" => "gh:101"}
        ]
      }
    end

    defp mixed_conv_and_drafts(now, now_ms) do
      conv =
        %{}
        |> add_accepted_task!("acc1", "Accepted checkout task", now_ms - 60_000)
        |> tr_apply!("tr_observe", "dis1", now_ms - 56_000, %{
          "title" => "Dismissed vendor alert",
          "source_refs" => [@gh_ref]
        })
        |> tr_apply!("tr_dismiss", "dis1", now_ms - 55_000)
        |> tr_apply!("tr_observe", "str1", now_ms - 52_000, %{
          "title" => "Steered migration plan",
          "source_refs" => [@gh_ref]
        })
        |> tr_apply!("tr_draft", "str1", now_ms - 51_000, %{
          "draft_id" => "pdr_steered",
          "draft_rev" => 1,
          "source_refs" => [@gh_ref]
        })
        |> tr_apply!("tr_draft", "str1", now_ms - 50_000, %{
          "draft_id" => "pdr_steered",
          "draft_rev" => 2,
          "steer" => true,
          "source_refs" => [@gh_ref]
        })

      {conv, ready_rows} =
        Enum.reduce(1..10, {conv, []}, fn i, {c, rows} ->
          root = "r#{i}"
          draft_id = "pdr_ready_#{i}"
          ts = now_ms - 40_000 + i * 1_000

          c =
            c
            |> tr_apply!("tr_observe", root, ts - 200, %{
              "title" => "D#{i}",
              "source_url" => "https://a.co/#{i}",
              "source_refs" => [@gh_ref]
            })
            |> tr_apply!("tr_draft", root, ts, %{
              "draft_id" => draft_id,
              "draft_rev" => 1,
              "source_refs" => [@gh_ref]
            })

          {c, [make_draft_row(c, root, draft_id, 1, "D#{i}", now) | rows]}
        end)

      steered_row =
        make_draft_row(conv, "str1", "pdr_steered", 2, "Steered migration plan", now)

      drafts_by_id = Map.new([steered_row | ready_rows], &{&1.id, &1})
      {conv, drafts_by_id}
    end

    test "10 newer passive draft_ready items do not crowd out older explicit decisions or trigger DB reads for passive drafts" do
      now = ~U[2026-12-23 12:00:00Z]
      now_ms = DateTime.to_unix(now, :millisecond)
      {conv, drafts_by_id} = mixed_conv_and_drafts(now, now_ms)
      test_pid = self()

      base_opts = [
        resolve_source_subject_fn: fn _ws, _owner, _src -> {:ok, "gh:101"} end,
        list_readable_by_ids_fn: fn _owner, _ws_id, ids, _at ->
          send(test_pid, {:queried_draft_ids, Enum.sort(ids)})
          Enum.flat_map(ids, &List.wrap(Map.get(drafts_by_id, &1)))
        end
      ]

      # Default desktop_focus preserves the 8-item / 1,200-byte contract while reserving
      # priority slots for all 3 explicit decisions alongside the newest passive drafts.
      default_focus =
        ProactiveOwnerContext.desktop_focus(
          @prefilter_ws,
          @prefilter_owner,
          conv,
          @prefilter_profile,
          now,
          base_opts
        )

      assert length(default_focus) == 8
      assert byte_size(Jason.encode!(default_focus)) <= 1_200

      assert Enum.map(default_focus, & &1["status"]) == [
               "draft_ready",
               "draft_ready",
               "draft_ready",
               "draft_ready",
               "draft_ready",
               "draft_steered",
               "dismissed",
               "accepted_task"
             ]

      assert Enum.take(default_focus, 5) |> Enum.map(& &1["title"]) == [
               "D10",
               "D9",
               "D8",
               "D7",
               "D6"
             ]

      assert_received {:queried_draft_ids, default_ids}
      assert length(default_ids) == 11

      # MemberPortrait.desktop_feedback prefilters before truncation, preserves recency order,
      # and only queries steered draft IDs.
      feedback =
        MemberPortrait.desktop_feedback(
          @prefilter_ws,
          @prefilter_profile,
          conv,
          now_ms,
          base_opts
        )

      assert Enum.map(feedback, & &1["status"]) == [
               "draft_steered",
               "dismissed",
               "accepted_task"
             ]

      assert_received {:queried_draft_ids, ["pdr_steered"]}

      # Malformed / empty opts fail closed or fall back to defaults without extra DB queries.
      assert [] =
               ProactiveOwnerContext.desktop_focus(
                 @prefilter_ws,
                 @prefilter_owner,
                 conv,
                 @prefilter_profile,
                 now,
                 Keyword.put(base_opts, :statuses, [])
               )

      refute_received {:queried_draft_ids, _}

      assert [] =
               ProactiveOwnerContext.desktop_focus(
                 @prefilter_ws,
                 @prefilter_owner,
                 conv,
                 @prefilter_profile,
                 now,
                 Keyword.put(base_opts, :statuses, "accepted_task")
               )

      refute_received {:queried_draft_ids, _}

      accepted_only =
        ProactiveOwnerContext.desktop_focus(
          @prefilter_ws,
          @prefilter_owner,
          conv,
          @prefilter_profile,
          now,
          Keyword.put(base_opts, :statuses, ["accepted_task"])
        )

      assert Enum.map(accepted_only, & &1["status"]) == ["accepted_task"]
      refute_received {:queried_draft_ids, _}

      malformed_bounds =
        ProactiveOwnerContext.desktop_focus(
          @prefilter_ws,
          @prefilter_owner,
          conv,
          @prefilter_profile,
          now,
          Keyword.merge(base_opts, max_items: 0, max_bytes: -5)
        )

      assert length(malformed_bounds) == 8
      assert_received {:queried_draft_ids, _}
    end

    test "MemberPortrait.desktop_feedback reaches its 10-item and 2000B budget above the 8/1200B desktop_focus default" do
      now = ~U[2026-12-23 12:00:00Z]
      now_ms = DateTime.to_unix(now, :millisecond)
      opts = [resolve_source_subject_fn: fn _ws, _owner, _src -> {:ok, "gh:101"} end]

      conv_12 =
        Enum.reduce(1..12, %{}, fn i, acc ->
          title = "Explicit checkout decision item #{String.pad_leading("#{i}", 2, "0")}"
          add_accepted_task!(acc, "m#{i}", title, now_ms - 20_000 + i * 1_000)
        end)

      feedback_10 =
        MemberPortrait.desktop_feedback(@prefilter_ws, @prefilter_profile, conv_12, now_ms, opts)

      assert length(feedback_10) == 10
      bytes_10 = byte_size(Jason.encode!(feedback_10))
      assert bytes_10 > 1_200 and bytes_10 <= 2_000

      conv_long =
        Enum.reduce(1..10, %{}, fn i, acc ->
          title = "Long decision #{i} " <> String.duplicate("x", 95)
          add_accepted_task!(acc, "l#{i}", title, now_ms - 20_000 + i * 1_000)
        end)

      feedback_long =
        MemberPortrait.desktop_feedback(
          @prefilter_ws,
          @prefilter_profile,
          conv_long,
          now_ms,
          opts
        )

      assert length(feedback_long) < 10
      bytes_long = byte_size(Jason.encode!(feedback_long))
      assert bytes_long > 1_200 and bytes_long <= 2_000

      # Oversized caller bounds are clamped to 10 items / 2,000 full JSON bytes.
      feedback_clamped_items =
        MemberPortrait.desktop_feedback(
          @prefilter_ws,
          @prefilter_profile,
          conv_12,
          now_ms,
          Keyword.merge(opts, max_items: 50, max_bytes: 10_000)
        )

      assert length(feedback_clamped_items) == 10
      assert byte_size(Jason.encode!(feedback_clamped_items)) <= 2_000

      feedback_clamped_bytes =
        MemberPortrait.desktop_feedback(
          @prefilter_ws,
          @prefilter_profile,
          conv_long,
          now_ms,
          Keyword.merge(opts, max_items: 50, max_bytes: 10_000)
        )

      assert length(feedback_clamped_bytes) < 10
      assert byte_size(Jason.encode!(feedback_clamped_bytes)) <= 2_000

      # Non-positive caller bounds fall back to 10 / 2,000 rather than shrinking to 8 / 1,200.
      feedback_non_positive =
        MemberPortrait.desktop_feedback(
          @prefilter_ws,
          @prefilter_profile,
          conv_12,
          now_ms,
          Keyword.merge(opts, max_items: 0, max_bytes: -1)
        )

      assert length(feedback_non_positive) == 10
      bytes_non_positive = byte_size(Jason.encode!(feedback_non_positive))
      assert bytes_non_positive > 1_200 and bytes_non_positive <= 2_000

      # Smaller positive caller bounds remain honored.
      feedback_smaller =
        MemberPortrait.desktop_feedback(
          @prefilter_ws,
          @prefilter_profile,
          conv_12,
          now_ms,
          Keyword.put(opts, :max_items, 3)
        )

      assert length(feedback_smaller) == 3
    end

    test "caller cannot bypass MemberPortrait.desktop_feedback status whitelist with statuses opt" do
      now = ~U[2026-12-23 12:00:00Z]
      now_ms = DateTime.to_unix(now, :millisecond)
      {conv, drafts_by_id} = mixed_conv_and_drafts(now, now_ms)
      test_pid = self()

      opts = [
        statuses: ["draft_ready", "accepted_task"],
        resolve_source_subject_fn: fn _ws, _owner, _src -> {:ok, "gh:101"} end,
        list_readable_by_ids_fn: fn _owner, _ws_id, ids, _at ->
          send(test_pid, {:queried_draft_ids, Enum.sort(ids)})
          Enum.flat_map(ids, &List.wrap(Map.get(drafts_by_id, &1)))
        end
      ]

      feedback =
        MemberPortrait.desktop_feedback(@prefilter_ws, @prefilter_profile, conv, now_ms, opts)

      refute Enum.any?(feedback, &(&1["status"] == "draft_ready"))

      assert Enum.map(feedback, & &1["status"]) |> Enum.sort() == [
               "accepted_task",
               "dismissed",
               "draft_steered"
             ]

      assert_received {:queried_draft_ids, ["pdr_steered"]}
    end
  end
end
