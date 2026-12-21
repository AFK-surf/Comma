defmodule CommaWeb.ProactiveExecutionTest do
  use SystemsClock.Case, async: true

  alias CommaWeb.ProactiveExecution
  alias SalixIM.ConversationQuestion

  @now_ms DateTime.to_unix(~U[2026-11-25 06:00:00Z], :millisecond)

  @stations [
    %{
      "id" => "dev_mini",
      "name" => "Pengs-Mac-Mini-2",
      "connected" => true,
      "workspace" => %{"name" => "Peng", "station" => "Pengs-Mac-Mini-2"}
    },
    %{
      "id" => "dev_offline",
      "name" => "Offline-Win",
      "connected" => false,
      "workspace" => %{"name" => "Peng", "station" => "Offline-Win"}
    }
  ]

  describe "ProactiveExecution.extract_github_target/3" do
    test "uses canonical item URL, structured GitHub linked/research URLs, or portrait-watched repos; ignores arbitrary body links" do
      # Arbitrary third-party GitHub URL inside email body or web_page must NOT be adopted as a repo target.
      random_body = %{
        "url" => "https://mail.google.com/mail/u/0/#inbox/m1",
        "excerpt" => "Check vendor library https://github.com/vendor/lib/pull/99"
      }

      assert ProactiveExecution.extract_github_target(random_body, %{}) == nil

      # Structured GitHub linked PR is accepted.
      linked_ev = %{
        "linked" => [
          %{
            "kind" => "github_pull_request",
            "url" => "https://github.com/AFK-surf/Cue/pull/5590"
          }
        ]
      }

      assert ProactiveExecution.extract_github_target(random_body, linked_ev) == %{
               "owner" => "AFK-surf",
               "name" => "Cue",
               "pull_request" => 5590
             }

      # Portrait-watched repo in excerpt IS accepted, including trailing sentence punctuation.
      assert ProactiveExecution.extract_github_target(
               %{
                 "url" => "https://example.slack.com/archives/C1/p1",
                 "excerpt" => "Check https://github.com/AFK-surf/Cue/pull/5590."
               },
               %{},
               ["AFK-surf/Cue"]
             ) == %{"owner" => "AFK-surf", "name" => "Cue", "pull_request" => 5590}

      repo_only = %{
        "url" => "https://github.com/motion-space/medalsmith/issues/42"
      }

      assert ProactiveExecution.extract_github_target(repo_only, %{}) == %{
               "owner" => "motion-space",
               "name" => "medalsmith"
             }

      assert ProactiveExecution.extract_github_target(
               %{"url" => "https://github.com/notifications"},
               %{}
             ) ==
               nil

      # Speculative research matches (such as local_context pool snippets) never bind sandbox_pr.
      research_only_ev = %{
        "research" => [
          %{
            "source" => "local_context",
            "matches" => [
              %{
                "app" => "GitHub",
                "url" => "https://github.com/AFK-surf/Cue/pull/5590"
              }
            ]
          }
        ]
      }

      assert ProactiveExecution.extract_github_target(random_body, research_only_ev) == nil
    end
  end

  describe "ProactiveExecution.build/3" do
    test "grounds GitHub PR sandbox and connected station actions while excluding offline stations" do
      item = %{
        "decision" => "interrupt",
        "role" => "act",
        "toolkit" => "github",
        "title" => "Alex asked about staging smoke-test allowlist on PR #5590",
        "url" => "https://github.com/AFK-surf/Cue/pull/5590",
        "excerpt" => "Can we allowlist staging bot accounts in Cue PR #5590?",
        "assessment" => %{"role" => "act", "code" => false, "cost" => "Blocks 1.0.4 release"}
      }

      exec =
        ProactiveExecution.build(item, %{}, %{
          stations: @stations
        })

      assert exec["actionable"] == true

      assert exec["github_repo"] == %{
               "owner" => "AFK-surf",
               "name" => "Cue",
               "pull_request" => 5590
             }

      assert [%{"device_id" => "dev_mini", "name" => "Pengs-Mac-Mini-2"}] =
               exec["connected_stations"]

      refute Map.has_key?(exec, "station_tasks")

      assert [
               %{
                 "kind" => "sandbox_pr",
                 "tool" => "im_api.internal.task.create",
                 "runs_on" => %{"kind" => "sandbox"},
                 "repo" => %{"owner" => "AFK-surf", "name" => "Cue", "pull_request" => 5590}
               },
               %{
                 "kind" => "new_station_task",
                 "tool" => "im_api.internal.task.create",
                 "runs_on" => %{"kind" => "station", "device_id" => "dev_mini"},
                 "station" => "Pengs-Mac-Mini-2"
               }
             ] = exec["suggested_actions"]
    end

    test "returns nil for pure read-only product praise signal (including '无'/'none' cost) without leaking stations" do
      for cost <- ["", "无", "none", "N/A"] do
        item = %{
          "decision" => "signal",
          "role" => "reference",
          "relationship" => "mentions_your_work",
          "toolkit" => "gmail",
          "title" => "DEX #373 features Medalsmith",
          "url" => "https://dexweekly.example/issues/373",
          "assessment" => %{
            "role" => "reference",
            "signal" => true,
            "code" => false,
            "cost" => cost
          }
        }

        assert ProactiveExecution.build(item, %{}, %{stations: @stations}) == nil
      end
    end

    test "returns nil for all signal items (including PR #8409 reference+cost+PR, meeting prep, and act+cost) and non-act roles" do
      pr_8409_signal = %{
        "decision" => "signal",
        "role" => "reference",
        "toolkit" => "github",
        "title" => "Customer deletion PR #8409 updated",
        "url" => "https://github.com/AFK-surf/Cue/pull/8409",
        "assessment" => %{
          "role" => "reference",
          "signal" => true,
          "code" => false,
          "cost" => "Blocks customer deletion deadline"
        }
      }

      open_pr_evidence = %{
        "linked" => [
          %{
            "kind" => "github_pull_request",
            "url" => "https://github.com/AFK-surf/Cue/pull/8409",
            "state" => "open",
            "merged" => false
          }
        ]
      }

      refute ProactiveExecution.actionable?(pr_8409_signal)

      assert ProactiveExecution.build(pr_8409_signal, open_pr_evidence, %{stations: @stations}) ==
               nil

      meeting = %{
        "decision" => "signal",
        "role" => "calendar",
        "relationship" => "upcoming_meeting_prep",
        "title" => "Medalsmith x Acme sync",
        "url" => "https://calendar.google.com/event/evt_acme_sync",
        "assessment" => %{"role" => "calendar", "signal" => true, "code" => false, "cost" => ""}
      }

      refute ProactiveExecution.actionable?(meeting)
      assert ProactiveExecution.build(meeting, %{}, %{stations: @stations}) == nil

      conflict = %{
        "decision" => "signal",
        "role" => "act",
        "title" => "Webhook auth changed from Bearer to HMAC",
        "url" => "https://example.slack.com/archives/C1/p123",
        "assessment" => %{
          "role" => "act",
          "signal" => true,
          "code" => false,
          "cost" => "Invalidates draft"
        }
      }

      refute ProactiveExecution.actionable?(conflict)
      assert ProactiveExecution.build(conflict, %{}, %{stations: @stations}) == nil

      for role <- ~w(reference someday calendar waiting),
          decision <- ~w(interrupt ask) do
        non_act = %{
          "decision" => decision,
          "role" => role,
          "toolkit" => "github",
          "url" => "https://github.com/AFK-surf/Cue/pull/8409",
          "assessment" => %{"role" => role, "code" => false, "cost" => "Some cost"}
        }

        refute ProactiveExecution.actionable?(non_act)
        assert ProactiveExecution.build(non_act, open_pr_evidence, %{stations: @stations}) == nil
      end
    end

    test "returns nil for verification codes" do
      otp = %{
        "decision" => "interrupt",
        "role" => "act",
        "title" => "Your sign-in code is 849201",
        "assessment" => %{"role" => "act", "code" => true, "cost" => "Expires in 10 minutes"}
      }

      assert ProactiveExecution.build(otp, %{}, %{stations: @stations}) == nil
    end

    test "ConversationQuestion validates a Router-authored one-tap execution card" do
      content = [
        %{"type" => "text", "text" => "Alex 在 PR #5590 问是否把 staging bot 加入白名单。"},
        %{
          "type" => "question",
          "prompt" => "要怎么推进 PR #5590？",
          "choices" => [
            %{
              "label" => "继续 Mac Mini 会话处理",
              "description" => "发到现有 still.fail 会话 Fix Cue PR #5590",
              "recommended" => true
            },
            %{
              "label" => "云端 Sandbox 修 PR",
              "description" => "在 AFK-surf/Cue PR #5590 分支起编码任务"
            },
            %{
              "label" => "先不用",
              "action" => "close"
            }
          ],
          "multi_select" => false,
          "allow_other" => true,
          "skip_behavior" => "dismiss"
        }
      ]

      assert {:ok, normalized} = ConversationQuestion.normalize_agent_content(content)
      assert :ok = ConversationQuestion.validate_blocks(normalized)
    end

    test "strict URI-parsed GitHub target rejects embedded non-GitHub redirect URLs, userinfo, and invalid path suffixes" do
      for bad_url <- [
            "https://evil.example/redirect/https://github.com/attacker/repo/pull/123",
            "https://user@github.com/AFK-surf/Cue/pull/5590",
            "https://github.com/AFK-surf/Cue/pull/5590/evil",
            "http://github.com/AFK-surf/Cue/pull/5590",
            "https://github.com/settings/tokens"
          ] do
        item = %{
          "decision" => "interrupt",
          "role" => "act",
          "toolkit" => "github",
          "title" => "Check PR",
          "url" => bad_url,
          "excerpt" => "Review #{bad_url}",
          "assessment" => %{"role" => "act", "code" => false, "cost" => "Blocks release"}
        }

        assert ProactiveExecution.extract_github_target(item, %{}, ["attacker/repo"]) == nil
      end

      # Canonical GitHub PR subpaths (/files) and trailing-dot host parse cleanly.
      good = %{
        "url" => "https://github.com/AFK-surf/Cue/pull/5590/files?w=1#diff-1"
      }

      assert ProactiveExecution.extract_github_target(good, %{}, []) == %{
               "owner" => "AFK-surf",
               "name" => "Cue",
               "pull_request" => 5590
             }
    end

    test "skips closed and merged GitHub PRs in linked evidence and watched excerpts instead of offering sandbox_pr" do
      pr_item = %{
        "decision" => "interrupt",
        "role" => "act",
        "toolkit" => "slack",
        "title" => "Follow up on merged PRs",
        "url" => "https://example.slack.com/archives/C1/p123",
        "excerpt" =>
          "Agenda links: https://github.com/AFK-surf/synchronicity/pull/156 and https://github.com/AFK-surf/Cue/pull/1717",
        "assessment" => %{"role" => "act", "code" => false, "cost" => "Blocked on status"}
      }

      closed_evidence = %{
        "linked" => [
          %{
            "kind" => "github_pull_request",
            "url" => "https://github.com/AFK-surf/synchronicity/pull/156",
            "state" => "closed",
            "merged" => true,
            "author" => "akinazuki",
            "merged_at" => "2026-09-13T17:19:19Z"
          },
          %{
            "kind" => "github_pull_request",
            "url" => "https://github.com/AFK-surf/Cue/pull/1717",
            "state" => "closed",
            "merged" => true,
            "author" => "akinazuki",
            "merged_at" => "2026-09-14T01:34:16Z"
          }
        ]
      }

      assert ProactiveExecution.extract_github_target(pr_item, closed_evidence, [
               "AFK-surf/Cue",
               "AFK-surf/synchronicity"
             ]) == nil

      exec =
        ProactiveExecution.build(pr_item, closed_evidence, %{
          stations: @stations,
          station_rows: [],
          owner_email: "kai@example.com",
          portrait_repos: ["AFK-surf/Cue", "AFK-surf/synchronicity"],
          now_ms: @now_ms
        })

      refute Map.has_key?(exec, "github_repo")
      refute Enum.any?(exec["suggested_actions"], &(&1["kind"] == "sandbox_pr"))

      # When an open PR accompanies closed PRs, only the open PR is selected.
      mixed_evidence = %{
        "linked" =>
          closed_evidence["linked"] ++
            [
              %{
                "kind" => "github_pull_request",
                "url" => "https://github.com/AFK-surf/Cue/pull/6114",
                "state" => "open",
                "merged" => false,
                "author" => "pengx17"
              }
            ]
      }

      assert ProactiveExecution.extract_github_target(pr_item, mixed_evidence, [
               "AFK-surf/Cue"
             ]) == %{"owner" => "AFK-surf", "name" => "Cue", "pull_request" => 6114}
    end
  end
end
