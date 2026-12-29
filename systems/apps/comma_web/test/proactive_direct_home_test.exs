defmodule CommaWeb.ProactiveDirectHomeTest do
  use SystemsClock.Case, async: false
  use SalixAgent.TestSupport.Settle, scope: ["Elixir.CommaWeb", "Elixir.Comma"]

  import Comma.WorkspaceTestSupport
  import Ecto.Query

  alias Comma.{Accounts, MemberSourceItems, Recommendations, Repo, TelegramLinks}
  alias Comma.Data.MemberSourceItem

  alias CommaWeb.{
    HomeMail,
    Proactive,
    ProactiveCheck,
    ProactiveDirectHome,
    ProactiveUnreadFallback
  }

  alias SalixIM.{
    ConversationQuestion,
    ConversationServer,
    Conversations,
    MailInteraction,
    ProviderConnects,
    RouterConversationInput
  }

  alias SalixIM.TestSupport.BanditServer

  defmodule TelegramAPI do
    @moduledoc false
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, _opts) do
      case {conn.method, conn.path_info} do
        {"GET", ["bot" <> _token, "getMe"]} ->
          conn
          |> put_resp_content_type("application/json")
          |> send_resp(
            200,
            Jason.encode!(%{
              "ok" => true,
              "result" => %{
                "id" => 901,
                "is_bot" => true,
                "first_name" => "Comma",
                "username" => "comma_product_bot"
              }
            })
          )

        {"POST", ["bot" <> _token, "sendMessage"]} ->
          {:ok, raw, conn} = read_body(conn)

          SystemsRuntime.Proc.send(
            SystemsRuntime.fetch_env!(:comma_web, :direct_home_test_pid),
            {:telegram_sent, Jason.decode!(raw)}
          )

          conn
          |> put_resp_content_type("application/json")
          |> send_resp(200, Jason.encode!(%{"ok" => true, "result" => %{"message_id" => 88}}))

        _ ->
          send_resp(conn, 404, "{}")
      end
    end
  end

  setup_all do
    unless SystemsRuntime.Proc.whereis(BillingCore.Repo), do: start_supervised!(BillingCore.Repo)
    Ecto.Adapters.SQL.Sandbox.mode(BillingCore.Repo, :manual)
    :ok
  end

  setup do
    comma_owner = CommaWeb.TestRepoSandbox.start_owner!(:transaction)
    billing_owner = Ecto.Adapters.SQL.Sandbox.start_owner!(BillingCore.Repo, shared: true)

    previous =
      for {app, key} <- [
            {:salix_im, :telegram_api_base_url},
            {:comma_web, :direct_home_test_pid},
            {:comma_web, :proactive_direct_home_enabled}
          ],
          do: {app, key, SystemsRuntime.get_env(app, key)}

    on_exit(fn ->
      CommaWeb.TestRepoSandbox.stop_owner(comma_owner)
      Ecto.Adapters.SQL.Sandbox.stop_owner(billing_owner)

      for {app, key, value} <- previous do
        if is_nil(value),
          do: SystemsRuntime.delete_env(app, key),
          else: SystemsRuntime.put_env(app, key, value)
      end
    end)

    if SystemsRuntime.Proc.whereis(SalixStore.S3.Fake),
      do: SalixStore.S3.Fake.reset(),
      else: start_supervised!(SalixStore.S3.Fake)

    Repo.delete_all(from(job in Oban.Job, where: job.queue == "comma_external"))

    SystemsRuntime.put_env(
      :salix_im,
      :telegram_api_base_url,
      BanditServer.serve_shared_plug!(TelegramAPI)
    )

    SystemsRuntime.put_env(:comma_web, :direct_home_test_pid, SystemsRuntime.Proc.self())
    SystemsRuntime.delete_env(:comma_web, :proactive_direct_home_enabled)

    {:ok, user} =
      Accounts.create_user(%{
        "email" => "direct-home-#{SystemsRuntime.Proc.unique_integer([:positive])}@comma.test"
      })

    assert :adopted = Accounts.adopt_locale(user["id"], "zh-CN")

    workspace = create_ready_workspace!(user, %{"name" => "Direct Home Test"})
    {:ok, desktop_session} = Accounts.create_session(user["id"], client_kind: "electron")
    assert :ok = Accounts.Sessions.touch_active(desktop_session)

    {:ok, profile} = Recommendations.ensure_runtime_profile(workspace["id"], user["id"])
    daytime_tz = pick_daytime_timezone(SystemsClock.utc_now())
    profile = Repo.update!(Ecto.Changeset.change(profile, timezone: daytime_tz))

    {:ok, workspace, ctx, home} = HomeMail.context(user, %{}, workspace["default_group_id"])
    connect_id = bind_telegram!(workspace, user["id"], "43001")

    %{
      user: user,
      session: desktop_session,
      workspace: workspace,
      profile: profile,
      daytime_tz: daytime_tz,
      ctx: ctx,
      home: home,
      connect_id: connect_id
    }
  end

  describe "unit: build/1" do
    test "builds localized ordinary direct_home with a PR link, no Notebook footer, grounded sandbox_pr card, and compact router_context" do
      item = %{
        "sourceId" => "src_gh",
        "toolkit" => "github",
        "app" => "GitHub",
        "pool" => "ordinary",
        "decision" => "interrupt",
        "reason" => "zanwei requested your review on PR #7650",
        "relationship" => "review_requested",
        "recipient" => "pengxiao@cue.surf",
        "title" => "Fix <@U123> timeout on proactive check",
        "url" => "https://github.com/AFK-surf/Cue/pull/7650",
        "facts" => %{
          "author" => "zanwei",
          "repo" => "AFK-surf/Cue",
          "userNames" => %{"U123" => "Alice"}
        },
        "assessment" => %{
          "role" => "act",
          "link" => "review_requested",
          "cost" => "PR blocked",
          "reversible" => true
        }
      }

      evidence = %{
        "delivery" => %{"notebook" => "/Comma/Notebook.md"},
        "linked" => [
          %{
            "kind" => "github_pull_request",
            "url" => "https://github.com/AFK-surf/Cue/pull/7650",
            "title" => "Fix timeout",
            "state" => "open",
            "merged" => false
          }
        ],
        "execution" => %{
          "actionable" => true,
          "github_repo" => %{"owner" => "AFK-surf", "name" => "Cue", "pull_request" => 7650},
          "connected_stations" => [%{"device_id" => "dev-1", "name" => "Mac-Mini"}],
          "suggested_actions" => [
            %{
              "kind" => "sandbox_pr",
              "runs_on" => %{"kind" => "sandbox"},
              "repo" => %{"owner" => "AFK-surf", "name" => "Cue", "pull_request" => 7650}
            }
          ]
        }
      }

      payload =
        ProactiveDirectHome.build(%{
          home: "cnv1_home",
          item: item,
          message: "zanwei 请你评审 PR #7650。",
          evidence: evidence,
          profile: %{locale: "zh-CN", timezone: "Asia/Shanghai"},
          read_recipe: %{"tool" => "recommendation.read", "arguments" => %{}},
          channel: nil,
          continues: nil,
          snapshot_tail_seq: 12
        })

      assert payload["if_no_owner_after_seq"] == 12
      assert payload["require_clean_state"] == true
      assert payload["kind"] == "ordinary"
      assert payload["advise_router"] == false

      assert [text_block | _] = payload["content"]
      assert text_block["type"] == "text"

      assert text_block["text"] ==
               "zanwei 请你评审 PR #7650。 [PR #7650](https://github.com/AFK-surf/Cue/pull/7650)"

      assert ProactiveDirectHome.source_message(item, "请评审。", "zh") ==
               "请评审。 [PR #7650](https://github.com/AFK-surf/Cue/pull/7650)"

      refute text_block["text"] =~ "Notebook.md"

      question = ConversationQuestion.question_block(payload["content"])
      assert is_map(question)
      assert question["independent"] == true
      assert question["prompt"] == "需要我怎么跟进？"

      assert [
               %{
                 "id" => "action_1",
                 "label" => "在沙箱排查 AFK-surf/Cue #7650",
                 "description" => "启动沙箱查清 PR 并推进到可拍板",
                 "recommended" => true
               },
               %{
                 "id" => "dismiss",
                 "label" => "先不用",
                 "action" => "close"
               }
             ] =
               Enum.map(
                 question["choices"],
                 &Map.take(&1, ["id", "label", "description", "recommended", "action"])
               )

      ctx = payload["router_context"]
      assert ctx["home_conversation_id"] == "cnv1_home"
      assert ctx["timezone"] == "Asia/Shanghai"
      assert ctx["subject"] == "Fix @Alice timeout on proactive check"
      assert ctx["facts"] == %{"author" => "zanwei", "repo" => "AFK-surf/Cue"}
      assert ctx["execution"]["github_repo"]["pull_request"] == 7650
      assert [%{"device_id" => "dev-1"}] = ctx["execution"]["connected_stations"]
      assert is_binary(ctx["instruction"]) and ctx["instruction"] != ""
    end

    test "prep omits Notebook footer and question card" do
      item = %{
        "sourceId" => "src_cal",
        "toolkit" => "googlecalendar",
        "app" => "Calendar",
        "pool" => "prep",
        "decision" => "signal",
        "reason" => "Meeting in 15 minutes",
        "title" => "Weekly Architecture Sync",
        "url" => "https://calendar.google.com/event/1",
        "facts" => %{},
        "assessment" => %{"role" => "calendar", "prep" => true, "signal" => true}
      }

      payload =
        ProactiveDirectHome.build(%{
          home: "cnv1_home",
          item: item,
          message: "15 分钟后是 Weekly Architecture Sync。",
          evidence: %{
            "delivery" => %{"notebook" => "/Comma/Notebook.md"},
            "execution" => %{
              "actionable" => true,
              "suggested_actions" => [%{"kind" => "draft_task"}]
            }
          },
          profile: %{locale: "en", timezone: "America/Los_Angeles"},
          read_recipe: %{"tool" => "recommendation.read", "arguments" => %{}},
          channel: nil,
          continues: nil,
          snapshot_tail_seq: 4
        })

      assert [%{"type" => "text", "text" => text}] = payload["content"]
      refute text =~ "Notebook.md"
      assert payload["kind"] == "prep"
    end

    test "omits question card when only generic draft_task is suggested and keeps sequential ids for grounded actions" do
      alert_item = %{
        "sourceId" => "src_mail",
        "toolkit" => "gmail",
        "app" => "Gmail",
        "pool" => "ordinary",
        "decision" => "interrupt",
        "reason" => "DeepSeek platform balance below 1000 CNY",
        "title" => "[ALERT - Error] [P2][PROD] 平台模型账户余额不足",
        "url" => "https://mail.google.com/mail/#inbox/1a273cd399a1f082",
        "facts" => %{"sender" => "Google Cloud Alerting <developer@cue.surf>"},
        "assessment" => %{"role" => "act", "link" => "portrait", "reversible" => true}
      }

      alert_payload =
        ProactiveDirectHome.build(%{
          home: "cnv1_home",
          item: alert_item,
          message:
            "DeepSeek balance is 994.8 CNY. Do you want me to keep a reminder until the alert clears?",
          evidence: %{
            "delivery" => %{"notebook" => "/Comma/Notebook.md"},
            "execution" => %{
              "actionable" => true,
              "suggested_actions" => [
                %{"kind" => "draft_task", "tool" => "proactive.act", "action" => "draft"}
              ]
            }
          },
          profile: %{locale: "en", timezone: "Asia/Singapore"},
          read_recipe: %{"tool" => "composio.execute", "arguments" => %{}},
          channel: nil,
          continues: nil,
          snapshot_tail_seq: 9
        })

      assert [%{"type" => "text", "text" => text}] = alert_payload["content"]

      refute text =~ "Notebook.md"
      assert is_nil(ConversationQuestion.question_block(alert_payload["content"]))
      assert alert_payload["router_context"]["execution"]["actionable"] == true

      # Grounded coding/station actions (`sandbox_pr`, `sandbox_repo`, `new_station_task`)
      # render as 1-tap question card options (skipping generic `draft_task`, capped at 2 slots + dismiss).
      coding_only_payload =
        ProactiveDirectHome.build(%{
          home: "cnv1_home",
          item: alert_item,
          message: "Please inspect PR #7720.",
          evidence: %{
            "execution" => %{
              "actionable" => true,
              "suggested_actions" => [
                %{"kind" => "draft_task"},
                %{
                  "kind" => "sandbox_pr",
                  "runs_on" => %{"kind" => "sandbox"},
                  "repo" => %{"owner" => "acme", "name" => "app", "pull_request" => 7720}
                },
                %{
                  "kind" => "sandbox_repo",
                  "runs_on" => %{"kind" => "sandbox"},
                  "repo" => %{"owner" => "acme", "name" => "app"}
                },
                %{
                  "kind" => "new_station_task",
                  "station" => "Mac-Mini",
                  "runs_on" => %{"kind" => "station", "device_id" => "dev_station_1"}
                }
              ]
            }
          },
          profile: %{locale: "en", timezone: "Asia/Singapore"},
          read_recipe: %{"tool" => "recommendation.read", "arguments" => %{}},
          channel: nil,
          continues: nil,
          snapshot_tail_seq: 9
        })

      coding_q = ConversationQuestion.question_block(coding_only_payload["content"])
      assert is_map(coding_q)

      assert [
               %{
                 "id" => "action_1",
                 "label" => "Investigate acme/app #7720 in sandbox",
                 "description" =>
                   "Start a sandbox task to investigate and prep a ready-to-approve fix",
                 "recommended" => true
               },
               %{
                 "id" => "action_2",
                 "label" => "Investigate acme/app in sandbox",
                 "description" => "Start a sandbox task to investigate and prepare next steps"
               },
               %{"id" => "dismiss", "label" => "Dismiss", "action" => "close"}
             ] =
               Enum.map(
                 coding_q["choices"],
                 &Map.take(&1, ["id", "label", "description", "recommended", "action"])
               )

      assert coding_only_payload["router_context"]["execution"]["actionable"] == true

      # Dual coding targets (`sandbox_pr` + `new_station_task`) render 2 slots + dismiss.
      dual_coding_payload =
        ProactiveDirectHome.build(%{
          home: "cnv1_home",
          item: alert_item,
          message: "Please inspect PR #7720.",
          evidence: %{
            "execution" => %{
              "actionable" => true,
              "suggested_actions" => [
                %{
                  "kind" => "sandbox_pr",
                  "runs_on" => %{"kind" => "sandbox"},
                  "repo" => %{"owner" => "acme", "name" => "app", "pull_request" => 7720}
                },
                %{
                  "kind" => "new_station_task",
                  "station" => "Mac-Mini",
                  "runs_on" => %{"kind" => "station", "device_id" => "dev_station_1"}
                }
              ]
            }
          },
          profile: %{locale: "zh-CN", timezone: "Asia/Singapore"},
          read_recipe: %{"tool" => "recommendation.read", "arguments" => %{}},
          channel: nil,
          continues: nil,
          snapshot_tail_seq: 9
        })

      dual_q = ConversationQuestion.question_block(dual_coding_payload["content"])
      assert is_map(dual_q)

      assert [
               %{
                 "id" => "action_1",
                 "label" => "在沙箱排查 acme/app #7720",
                 "recommended" => true
               },
               %{
                 "id" => "action_2",
                 "label" => "在 Mac-Mini 上跟进"
               },
               %{"id" => "dismiss", "label" => "先不用", "action" => "close"}
             ] =
               Enum.map(
                 dual_q["choices"],
                 &Map.take(&1, ["id", "label", "recommended", "action"])
               )

      # Localized zh-CN & en rendering for sandbox_repo and new_station_task individually.
      for {locale, action, expected_label, expected_desc} <- [
            {
              "zh-CN",
              %{
                "kind" => "sandbox_repo",
                "runs_on" => %{"kind" => "sandbox"},
                "repo" => %{"owner" => "acme", "name" => "app"}
              },
              "在沙箱排查 acme/app",
              "启动沙箱调查并推进到可拍板"
            },
            {
              "en",
              %{
                "kind" => "sandbox_repo",
                "runs_on" => %{"kind" => "sandbox"},
                "repo" => %{"owner" => "acme", "name" => "app"}
              },
              "Investigate acme/app in sandbox",
              "Start a sandbox task to investigate and prepare next steps"
            },
            {
              "zh-CN",
              %{
                "kind" => "new_station_task",
                "station" => "Mac-Mini",
                "runs_on" => %{"kind" => "station", "device_id" => "dev_station_1"}
              },
              "在 Mac-Mini 上跟进",
              "在已连接工作站直接拉起任务推进"
            },
            {
              "en",
              %{
                "kind" => "new_station_task",
                "station" => "Mac-Mini",
                "runs_on" => %{"kind" => "station", "device_id" => "dev_station_1"}
              },
              "Follow up on Mac-Mini",
              "Start a task directly on the connected station"
            }
          ] do
        single_payload =
          ProactiveDirectHome.build(%{
            home: "cnv1_home",
            item: alert_item,
            message: "Follow up needed.",
            evidence: %{"execution" => %{"actionable" => true, "suggested_actions" => [action]}},
            profile: %{locale: locale, timezone: "Asia/Singapore"},
            read_recipe: %{"tool" => "recommendation.read", "arguments" => %{}},
            channel: nil,
            continues: nil,
            snapshot_tail_seq: 9
          })

        single_q = ConversationQuestion.question_block(single_payload["content"])
        assert is_map(single_q)

        assert [
                 %{
                   "id" => "action_1",
                   "label" => ^expected_label,
                   "description" => ^expected_desc,
                   "recommended" => true
                 },
                 %{"id" => "dismiss", "action" => "close"}
               ] =
                 Enum.map(
                   single_q["choices"],
                   &Map.take(&1, ["id", "label", "description", "recommended", "action"])
                 )
      end

      mixed_reply_payload =
        ProactiveDirectHome.build(%{
          home: "cnv1_home",
          item: alert_item,
          message: "Please reply to confirm PR #7720.",
          evidence: %{
            "execution" => %{
              "actionable" => true,
              "suggested_actions" => [
                %{
                  "kind" => "draft_gmail",
                  "to" => "alex@example.com",
                  "subject" => "Re: PR #7720",
                  "body" => "Looks good to ship."
                },
                %{
                  "kind" => "sandbox_pr",
                  "runs_on" => %{"kind" => "sandbox"},
                  "repo" => %{"owner" => "acme", "name" => "app", "pull_request" => 7720}
                },
                %{
                  "kind" => "new_station_task",
                  "station" => "Mac-Mini",
                  "runs_on" => %{"kind" => "station", "device_id" => "dev_station_1"}
                }
              ]
            }
          },
          profile: %{locale: "en", timezone: "Asia/Singapore"},
          read_recipe: %{"tool" => "recommendation.read", "arguments" => %{}},
          channel: nil,
          continues: nil,
          snapshot_tail_seq: 9
        })

      question = ConversationQuestion.question_block(mixed_reply_payload["content"])
      assert is_map(question)

      assert [
               %{
                 "id" => "action_1",
                 "label" => "Save Gmail reply draft",
                 "recommended" => true
               },
               %{
                 "id" => "action_2",
                 "label" => "Investigate acme/app #7720 in sandbox"
               },
               %{"id" => "dismiss", "action" => "close"}
             ] =
               Enum.map(
                 question["choices"],
                 &Map.take(&1, ["id", "label", "recommended", "action"])
               )

      # Malformed or ungrounded reply/execution targets are dropped cleanly without crashing.
      malformed_payload =
        ProactiveDirectHome.build(%{
          home: "cnv1_home",
          item: alert_item,
          message: "Check malformed suggestions.",
          evidence: %{
            "execution" => %{
              "actionable" => true,
              "suggested_actions" => [
                %{"kind" => "reply_slack", "body" => "   "},
                %{"kind" => "reply_slack", "body" => "ok", "channel_id" => "C1"},
                %{"kind" => "draft_gmail", "body" => "hi", "to" => "a@b.com"},
                %{"kind" => "sandbox_pr", "repo" => "not-a-map"},
                %{
                  "kind" => "sandbox_pr",
                  "repo" => %{"owner" => "acme", "name" => "app", "pull_request" => 7720}
                },
                %{
                  "kind" => "sandbox_pr",
                  "runs_on" => %{"kind" => "station"},
                  "repo" => %{"owner" => "acme", "name" => "app", "pull_request" => 7720}
                },
                %{
                  "kind" => "sandbox_pr",
                  "runs_on" => %{"kind" => "sandbox"},
                  "repo" => %{"owner" => "acme", "name" => "app", "pull_request" => 0}
                },
                %{
                  "kind" => "sandbox_pr",
                  "runs_on" => %{"kind" => "sandbox"},
                  "repo" => %{"owner" => "  ", "name" => "app", "pull_request" => 12}
                },
                %{"kind" => "sandbox_repo", "repo" => %{"owner" => "acme", "name" => "app"}},
                %{
                  "kind" => "sandbox_repo",
                  "runs_on" => %{"kind" => "sandbox"},
                  "repo" => %{"owner" => "acme", "name" => ""}
                },
                %{"kind" => "new_station_task", "station" => "Mac-Mini"},
                %{
                  "kind" => "new_station_task",
                  "station" => "Mac-Mini",
                  "runs_on" => %{"kind" => "station", "device_id" => "   "}
                }
              ]
            }
          },
          profile: %{locale: "en", timezone: "Asia/Singapore"},
          read_recipe: %{"tool" => "recommendation.read", "arguments" => %{}},
          channel: nil,
          continues: nil,
          snapshot_tail_seq: 9
        })

      assert is_nil(ConversationQuestion.question_block(malformed_payload["content"]))

      # Plain/signal alerts and restricted items (code, prep, untrusted, mentions_your_work, non-act roles)
      # remain cardless even when evidence carries valid grounded reply or execution actions.
      grounded_draft_evidence = %{
        "execution" => %{
          "actionable" => true,
          "suggested_actions" => [
            %{
              "kind" => "draft_gmail",
              "to" => "alice@acme.com",
              "subject" => "Re: Alert",
              "body" => "Thanks, looking into this now."
            },
            %{
              "kind" => "sandbox_pr",
              "runs_on" => %{"kind" => "sandbox"},
              "repo" => %{"owner" => "acme", "name" => "app", "pull_request" => 42}
            },
            %{
              "kind" => "new_station_task",
              "station" => "Mac-Mini",
              "runs_on" => %{"kind" => "station", "device_id" => "dev_station_1"}
            }
          ]
        }
      }

      for restricted_item <- [
            Map.put(alert_item, "decision", "signal"),
            Map.put(alert_item, "pool", "code"),
            Map.put(alert_item, "pool", "prep"),
            Map.put(alert_item, "facts", %{"trust" => "untrusted"}),
            Map.put(alert_item, "relationship", "mentions_your_work"),
            Map.put(alert_item, "assessment", %{"role" => "reference"}),
            Map.put(alert_item, "assessment", %{"role" => "someday"}),
            Map.put(alert_item, "assessment", %{"role" => "calendar"}),
            Map.put(alert_item, "assessment", %{"role" => "waiting"})
          ] do
        restricted_payload =
          ProactiveDirectHome.build(%{
            home: "cnv1_home",
            item: restricted_item,
            message: "Restricted item.",
            evidence: grounded_draft_evidence,
            profile: %{locale: "en", timezone: "Asia/Singapore"},
            read_recipe: %{"tool" => "recommendation.read", "arguments" => %{}},
            channel: nil,
            continues: nil,
            snapshot_tail_seq: 9
          })

        assert is_nil(ConversationQuestion.question_block(restricted_payload["content"]))
      end

      slack_title =
        "已定位并修复 Windows 更新卡死 / 更新不上去的 4 个根因，PR #871 (<https://github.com/AFK-surf/zan/pull/871|github.com/AFK-surf/zan/pull/871>)"

      slack_url = "https://afk-ai.slack.com/archives/C0FARVIEW/p1797697387000100"

      slack_item = %{
        "sourceId" => "src_slack",
        "toolkit" => "slack",
        "app" => "Slack",
        "pool" => "signal",
        "decision" => "signal",
        "title" => slack_title,
        "url" => slack_url,
        "facts" => %{"channelName" => "farview"},
        "assessment" => %{"role" => "reference", "link" => "portrait", "signal" => true}
      }

      uninlined_slack =
        ProactiveDirectHome.build(%{
          home: "cnv1_home",
          item: slack_item,
          message:
            "[PR #871](https://github.com/AFK-surf/zan/pull/871) merged a Windows updater fix.",
          evidence: %{},
          profile: %{locale: "en", timezone: "Asia/Singapore"},
          read_recipe: %{"tool" => "recommendation.read", "arguments" => %{}},
          channel: "farview",
          continues: nil,
          snapshot_tail_seq: 9
        })

      [%{"text" => uninlined_text} | _] = uninlined_slack["content"]

      assert uninlined_text ==
               "[PR #871](https://github.com/AFK-surf/zan/pull/871) merged a Windows updater fix. [#farview](#{slack_url})"

      refute uninlined_text =~ "<h"

      inlined_slack =
        ProactiveDirectHome.build(%{
          home: "cnv1_home",
          item: slack_item,
          message:
            "[PR #871](https://github.com/AFK-surf/zan/pull/871) merged a fix for the Windows update failures reported in [#farview](#{slack_url}).",
          evidence: %{},
          profile: %{locale: "en", timezone: "Asia/Singapore"},
          read_recipe: %{"tool" => "recommendation.read", "arguments" => %{}},
          channel: "farview",
          continues: nil,
          snapshot_tail_seq: 9
        })

      [%{"text" => inlined_text} | _] = inlined_slack["content"]
      refute inlined_text =~ "\n\n["
      assert inlined_text =~ "[#farview](#{slack_url})"
      assert is_nil(ConversationQuestion.question_block(inlined_slack["content"]))

      # A Slack title pre-truncated to 120 chars mid-link with no channelName (e.g. DM) strips
      # the unclosed `<https://…` tag instead of leaking `<h…`.
      truncated_dm_title =
        String.slice("PR #871 (<https://e.test/" <> String.duplicate("a", 150) <> ">)", 0, 120)

      dm_item = %{
        "sourceId" => "src_slack",
        "toolkit" => "slack",
        "app" => "Slack",
        "pool" => "signal",
        "decision" => "signal",
        "title" => truncated_dm_title,
        "url" => "https://afk-ai.slack.com/archives/D01234567/p1797697387000200",
        "facts" => %{},
        "assessment" => %{"role" => "reference", "link" => "portrait", "signal" => true}
      }

      dm_payload =
        ProactiveDirectHome.build(%{
          home: "cnv1_home",
          item: dm_item,
          message: "PR #871 merged a Windows updater fix.",
          evidence: %{},
          profile: %{locale: "en", timezone: "Asia/Singapore"},
          read_recipe: %{"tool" => "recommendation.read", "arguments" => %{}},
          channel: nil,
          continues: nil,
          snapshot_tail_seq: 9
        })

      [%{"text" => dm_text} | _] = dm_payload["content"]

      assert dm_text =~
               "PR #871 merged a Windows updater fix. [Slack](#{dm_item["url"]})"

      refute dm_text =~ "<http"
      refute dm_text =~ "<h"

      # Proactive.message/3 matches complete URL targets (no prefix/extension collision on
      # /pull/87 vs /pull/871 or /pull/87.patch, no duplicate on CJK colon prefix `原文：https://…`,
      # and symmetric encoding of `(` / `)` to `%28` / `%29`).
      prefix_msg =
        CommaWeb.Proactive.message(
          "See [PR #871](https://github.com/AFK-surf/zan/pull/871) for details.",
          "PR #87",
          "https://github.com/AFK-surf/zan/pull/87"
        )

      assert prefix_msg ==
               "See [PR #871](https://github.com/AFK-surf/zan/pull/871) for details. [PR #87](https://github.com/AFK-surf/zan/pull/87)"

      patch_msg =
        CommaWeb.Proactive.message(
          "See [patch](https://github.com/AFK-surf/zan/pull/87.patch) for details.",
          "PR #87",
          "https://github.com/AFK-surf/zan/pull/87"
        )

      assert patch_msg ==
               "See [patch](https://github.com/AFK-surf/zan/pull/87.patch) for details. [PR #87](https://github.com/AFK-surf/zan/pull/87)"

      cjk_colon_msg =
        CommaWeb.Proactive.message("原文：https://e.test/a", "Source", "https://e.test/a")

      assert cjk_colon_msg == "原文：https://e.test/a"
      refute cjk_colon_msg =~ "\n\n["

      encoded_msg =
        CommaWeb.Proactive.message(
          "Update on #{CommaWeb.Proactive.link("Build", "https://e.test/a(b)c")} is done.",
          "Build",
          "https://e.test/a(b)c"
        )

      assert encoded_msg =~ "[Build](https://e.test/a%28b%29c)"
      refute encoded_msg =~ "\n\n["
      assert length(String.split(encoded_msg, "https://e.test/a%28b%29c")) == 2
    end
  end

  describe "primary source links" do
    test "a short source link follows the original wording in any language" do
      for {url, label} <- [
            {"https://github.com/org/repo/pull/87", "PR #87"},
            {"https://github.com/org/repo/issues/87", "Issue #87"},
            {"https://linear.app/team/issue/APP-17", "Linear"},
            {"https://calendar.google.com/event?eid=abc", "Meeting"},
            {"https://mail.google.com/mail/u/0/#inbox/abc", "Email"},
            {"https://team.slack.com/archives/D123", "Slack"}
          ],
          body <- [
            "团队站会将在 12 分钟后开始，看看 PR #871。",
            "Team sync starts in 5 min. Issue **#87** or PR #87?",
            "À vérifier 👋🏽 `APP-17` [diff](https://example.com/diff)"
          ] do
        linked = Proactive.message(body, "Issue #123 (old)", url)
        assert linked == body <> " [#{label}](#{url})"
        assert Proactive.message(linked, "Another title", url) == linked
      end
    end

    test "keeps the source separate from Markdown blocks and escapes brackets once" do
      assert Proactive.message("# Alert", "[CI]: failed", "https://s") ==
               ~S|[\[CI\]\: failed](https://s)| <> "\n\n# Alert"

      assert Proactive.message("Ready.", "Build (CI) [stage]", "https://s") ==
               ~S|Ready. [Build (CI) \[stage\]](https://s)|

      for body <- ["# Build", "- Build", "~~~\nBuild", "    Build", "X | Y\n---|---\na|b"] do
        assert Proactive.message(body, "Build", "https://s") == "[Build](https://s)\n\n" <> body
      end

      assert Proactive.message("Ready.", "```comma:meta", "https://s") ==
               "Ready. [Source](https://s)"
    end

    test "subject links keep comparisons in the original title" do
      assert Proactive.link("Version (a < b)", "https://s/a") ==
               "[Version (a < b)](https://s/a)"
    end

    test "reuses complete targets with punctuation or encoded parentheses" do
      for body <- [
            "<https://s/a>",
            "https://s/a。后续",
            "https://s/a！",
            "[other](https://s/a)",
            "https://s/a!"
          ] do
        assert Proactive.message(body, "Build", "https://s/a") == body
        assert Proactive.message(body, "Build", "https://s/b") == body <> " [Build](https://s/b)"
      end

      assert Proactive.message("更新", "文档", "https://s/文档") == "更新 [文档](https://s/文档)"

      existing = "See [Build](https://e.test/a(b)c)"
      assert Proactive.message(existing, "Build", "https://e.test/a%28b%29c") == existing
    end

    test "rejects unsafe source links for ordinary and code reminders" do
      for url <- [
            "javascript:alert(1)",
            "data:text/plain,secret",
            "http://s/a",
            "https://bad host/",
            "https://alice:secret@s/a",
            "https://s/a?token=secret",
            "https://s/owner's?token=secret",
            "https://s/a?access%5Ftoken=secret",
            "https://s/a#token=secret",
            "https://s/a#/login?token=secret",
            "https://s/a?x=a&amp;token=secret",
            "https://s/a#/login?code=123456",
            "https://s/a?otp=123456"
          ] do
        assert Proactive.message("Build", "Build", url) == "Build"
        assert Proactive.inline_source_link("code", url, "en") == "code"
        assert Proactive.link("Build", url) == "Build"
      end

      for mark <- ["\r", "\n", "\t", <<0>>, "<", ">"] do
        assert Proactive.message("Build", "Build", "https://s/a" <> mark) == "Build"
        assert Proactive.inline_source_link("code", "https://s/a" <> mark, "en") == "code"
      end
    end

    test "screening removes credential URLs even when the source supplied them" do
      url = "https://s/a?token=secret"

      for body <- ["[See](#{url})", "See <#{url}>", "See #{url}"] do
        assert ProactiveCheck.sanitize_message_links(body, %{"url" => url}) == "See"
      end
    end

    test "screening checks the visible URL when it removes a Markdown target" do
      url = "https://s/a?token=secret"
      assert ProactiveCheck.sanitize_message_links("[#{url}](#{url})", %{"url" => url}) == ""

      assert ProactiveCheck.sanitize_message_links("See [#{url}](https://s/a)", %{
               "url" => "https://s/a"
             }) == ""

      assert ProactiveCheck.sanitize_message_links("[See https://s/a](#{url})", %{
               "url" => "https://s/a"
             }) == "See https://s/a"
    end

    test "an apostrophe inside the path never hides credential parameters" do
      path = "https://s/owner's"
      url = path <> "?token=secret"
      assert ProactiveCheck.sanitize_message_links("See #{url}", %{"url" => url}) == "See"
      assert ProactiveCheck.sanitize_message_links("See #{url}", %{"excerpt" => url}) == "See"
      assert ProactiveCheck.sanitize_message_links(path, %{"excerpt" => path}) == path
    end

    test "a longer Unicode target cannot stand in for its prefix" do
      for body <- ["https://s/a中文", "[other](https://s/a中文)"] do
        assert Proactive.message(body, "Source", "https://s/a") ==
                 body <> " [Source](https://s/a)"
      end
    end

    test "a URL inside a code fence does not replace a clickable source" do
      for body <- ["~~~\nhttps://s/a", "```txt\n[code](https://s/a)\n```"] do
        linked = Proactive.message(body, "Source", "https://s/a")
        assert linked == "[Source](https://s/a)\n\n" <> body
        assert Proactive.message(linked, "Source", "https://s/a") == linked
      end
    end

    @tag timeout: 2_000
    test "trims thousands of unmatched closing parentheses without removing a balanced pair" do
      for url <- ["https://x.test/", "https://x.test/a(b)"] do
        body = url <> String.duplicate(")", 4000)
        for _ <- 1..20, do: assert(Proactive.message(body, "Build", url) == body)
      end
    end

    test "the Router never copies a code from the subject into a source label" do
      item = %{
        "pool" => "code",
        "decision" => "ask",
        "title" => "Your code is 482910",
        "url" => "https://s"
      }

      assert ProactiveDirectHome.source_message(item, "Check your inbox.", "en") ==
               "Check your inbox. [Original email](https://s)"

      assert ProactiveDirectHome.source_message(item, "请查收。", "zh-CN") ==
               "请查收。 [原邮件](https://s)"
    end
  end

  describe "unit: delivery_mode/1 escalation gates" do
    test "routes safe routine items directly and escalates every safety/dynamic gate to Router",
         c do
      group = c.workspace["default_group_id"]
      {:ok, _hist, snap_seq} = ProactiveDirectHome.snapshot_history(group, c.home)
      {:ok, conv} = Conversations.get_group_conversation_record(group, c.home)

      base = %{
        direct_code?: false,
        item: %{
          "pool" => "ordinary",
          "relationship" => "review_requested",
          "assessment" => %{"role" => "act", "reversible" => true}
        },
        message: "Please review PR #7650.",
        evidence: %{"linked" => []},
        conversation: conv,
        current: nil,
        continues: nil,
        group_id: group,
        home: c.home,
        snapshot_tail_seq: snap_seq
      }

      assert ProactiveDirectHome.delivery_mode(base) == :direct

      # direct_code? bypasses even when kill switch is off
      SystemsRuntime.put_env(:comma_web, :proactive_direct_home_enabled, false)
      assert ProactiveDirectHome.delivery_mode(%{base | direct_code?: true}) == :direct_code
      assert ProactiveDirectHome.delivery_mode(base) == {:router, :disabled}
      SystemsRuntime.delete_env(:comma_web, :proactive_direct_home_enabled)

      # Non-fast-pass code escalates
      assert ProactiveDirectHome.delivery_mode(put_in(base, [:item, "pool"], "code")) ==
               {:router, :code_unverified}

      # Untrusted junk escalates
      assert ProactiveDirectHome.delivery_mode(
               put_in(base, [:item, "relationship"], "in_your_junk_folder")
             ) == {:router, :untrusted_junk}

      # Empty message escalates
      assert ProactiveDirectHome.delivery_mode(%{base | message: "   "}) ==
               {:router, :empty_message}

      # Gate 2: non-empty linked_after_screening escalates; empty [] stays direct
      assert ProactiveDirectHome.delivery_mode(%{
               base
               | evidence: %{"linked_after_screening" => []}
             }) == :direct

      assert ProactiveDirectHome.delivery_mode(%{
               base
               | evidence: %{"linked_after_screening" => [%{"kind" => "github_pull_request"}]}
             }) == {:router, :linked_after_screening}

      # Gate 3: active task or schedule on current matter escalates
      assert ProactiveDirectHome.delivery_mode(%{base | current: %{"task_id" => "cnv1_task"}}) ==
               {:router, :active_task_or_schedule}

      assert ProactiveDirectHome.delivery_mode(%{
               base
               | current: %{"schedule_id" => "sch1_snooze"}
             }) == {:router, :active_task_or_schedule}

      # Continues: plain active prior matter stays direct; missing/handled/task-linked escalates
      conv_with_prev = fn state, extra ->
        Map.put(
          conv,
          "metadata",
          Map.put(conv["metadata"] || %{}, "mail_interactions", %{
            "prev_key" => Map.merge(%{"state" => state}, extra)
          })
        )
      end

      assert ProactiveDirectHome.delivery_mode(%{
               base
               | continues: %{"key" => "prev_key"},
                 conversation: conv_with_prev.("active", %{})
             }) == :direct

      assert ProactiveDirectHome.delivery_mode(%{
               base
               | continues: %{"key" => "prev_key"},
                 conversation: conv_with_prev.("handled", %{})
             }) == {:router, :continues_changed}

      assert ProactiveDirectHome.delivery_mode(%{
               base
               | continues: %{"key" => "prev_key"},
                 conversation: conv_with_prev.("active", %{"task_id" => "cnv1_task"})
             }) == {:router, :continues_changed}

      assert ProactiveDirectHome.delivery_mode(%{
               base
               | continues: %{"key" => "missing_key"}
             }) == {:router, :continues_changed}

      # Missing snapshot fails open to Router
      assert ProactiveDirectHome.delivery_mode(%{base | snapshot_tail_seq: nil}) ==
               {:router, :missing_snapshot}

      # Gate 1: non-owner agent message stays direct; owner message escalates
      assert {:ok, _} =
               ConversationServer.append_group_conversation_message(group, c.home, %{
                 "actor_type" => "agent",
                 "agent_id" => c.workspace["router_agent_id"],
                 "content" => [%{"type" => "text", "text" => "Prior direct note"}],
                 "delivery_filter" => %{"participant_ids" => []}
               })

      assert ProactiveDirectHome.delivery_mode(base) == :direct

      assert {:ok, _} =
               RouterConversationInput.append_user_message(group, %{
                 "content" => "PR #7650 我刚合了"
               })

      assert ProactiveDirectHome.delivery_mode(base) == {:router, :home_user_activity}
    end
  end

  describe "integration: ProactiveCheck.route_screened + HomeMail + ProactiveUnreadFallback" do
    test "default-ON online ordinary alert posts directly with card + silent context, schedules 180s fallback, and folds close tap with zero wake",
         c do
      group = c.workspace["default_group_id"]
      now_ms = SystemsClock.system_time(:millisecond)
      {:ok, _hist, snap_seq} = ProactiveDirectHome.snapshot_history(group, c.home)
      {:ok, conv} = Conversations.get_group_conversation_record(group, c.home)

      item =
        insert_pending_item!(c.profile, "github", "https://github.com/AFK-surf/Cue/pull/7680", %{
          "title" => "Fix proactive latency",
          "relationship" => "review_requested",
          "decision" => "ask",
          "urgency" => "ask",
          "role" => "act",
          "reason" => "zanwei requested review",
          "facts" => %{"author" => "zanwei", "repo" => "AFK-surf/Cue"},
          "linked" => [
            %{
              "kind" => "github_pull_request",
              "url" => "https://github.com/AFK-surf/Cue/pull/7680",
              "state" => "open",
              "merged" => false
            }
          ],
          "assessment" => %{
            "role" => "act",
            "link" => "review_requested",
            "cost" => "PR blocked",
            "reversible" => true
          }
        })

      assert {:ok, :routed} =
               ProactiveCheck.route_screened(
                 c.workspace,
                 c.ctx,
                 c.home,
                 c.profile,
                 conv,
                 [{item, {:ok, {:handoff, item, "zanwei 请你评审 PR #7680。"}}}],
                 now_ms,
                 3,
                 snapshot_tail_seq: snap_seq
               )

      {:ok, messages} = Conversations.list_group_conversation_messages(group, c.home)

      # Visible Router reply posted directly with combined ask + grounded sandbox_pr card.
      agent_msg =
        Enum.find(messages, &(&1["kind"] == "message" and &1["actor_type"] == "agent"))

      assert is_map(agent_msg)
      question = ConversationQuestion.question_block(agent_msg["content"])
      assert is_map(question)
      assert question["independent"] == true
      assert question["prompt"] == "这件事归你跟进吗？"

      assert Enum.map(question["choices"], & &1["label"]) == [
               "是我的，在沙箱排查 AFK-surf/Cue #7680",
               "不是我的"
             ]

      refute Enum.any?(question["choices"], &(&1["recommended"] == true))

      # Silent no_wake context note carries key/generation/timezone/locale/facts without waking Router.
      ctx_msg =
        Enum.find(
          messages,
          &(get_in(&1, ["metadata", "event_type"]) == "proactive_direct_notified")
        )

      assert is_map(ctx_msg)
      assert length(get_in(ctx_msg, ["delivery_filter", "participant_ids"]) || []) == 1
      assert ctx_msg["agent_input"][:no_wake] == true or ctx_msg["agent_input"]["no_wake"] == true

      ctx_json =
        Jason.decode!(ctx_msg["agent_input"][:content] || ctx_msg["agent_input"]["content"])

      assert is_binary(ctx_json["key"])
      assert is_integer(ctx_json["generation"])
      assert ctx_json["timezone"] == c.daytime_tz
      assert ctx_json["locale"] == "zh-CN"
      assert ctx_json["subject"] == "Fix proactive latency"
      assert ctx_json["facts"]["author"] == "zanwei"

      # Online (app_active: true) schedules 180s unread fallback.
      assert [job] = fallback_jobs()
      assert job.state == "scheduled"
      diff = DateTime.diff(job.scheduled_at, job.inserted_at, :second)
      assert diff >= 175 and diff <= 300

      # Tapping close choice folds card without waking Router.
      dismiss_choice = Enum.find(question["choices"], &(&1["id"] == "dismiss"))

      assert {:ok, close_res} =
               RouterConversationInput.append_user_message(group, %{
                 "reply_to_message_id" => agent_msg["message_id"],
                 "content" => [
                   %{"type" => "text", "text" => dismiss_choice["label"]},
                   %{
                     "type" => "question_answer",
                     "question_message_id" => agent_msg["message_id"],
                     "choice_ids" => ["dismiss"]
                   }
                 ]
               })

      {:ok, close_msg} =
        Conversations.get_group_conversation_message(group, c.home, close_res["message_id"])

      assert get_in(close_msg, ["delivery_filter", "participant_ids"]) == []
    end

    test "default-ON offline ordinary alert enqueues immediate 0s Telegram forward with clean text",
         c do
      group = c.workspace["default_group_id"]
      assert :ok = Accounts.revoke_session(c.user["id"], c.session["id"])
      refute Accounts.present?(c.user["id"])

      now_ms = SystemsClock.system_time(:millisecond)
      {:ok, _hist, snap_seq} = ProactiveDirectHome.snapshot_history(group, c.home)
      {:ok, conv} = Conversations.get_group_conversation_record(group, c.home)

      item =
        insert_pending_item!(c.profile, "slack", "https://team.slack.com/archives/C1/p1", %{
          "title" => "Deploy freeze sign-off",
          "relationship" => "mentioned_you",
          "decision" => "interrupt",
          "urgency" => "high",
          "role" => "act",
          "reason" => "Teammate asked for approval",
          "linked" => [],
          "assessment" => %{
            "role" => "act",
            "link" => "named",
            "cost" => "Release waits",
            "reversible" => true
          }
        })

      assert {:ok, :routed} =
               ProactiveCheck.route_screened(
                 c.workspace,
                 c.ctx,
                 c.home,
                 c.profile,
                 conv,
                 [{item, {:ok, {:handoff, item, "Alex 在 #release 请你确认发版。"}}}],
                 now_ms,
                 3,
                 snapshot_tail_seq: snap_seq
               )

      assert [job] = fallback_jobs()
      assert job.state == "available"
      assert abs(DateTime.diff(job.scheduled_at, job.inserted_at, :second)) <= 2

      assert :ok = ProactiveUnreadFallback.perform(job)
      settle_receive({:telegram_sent, %{"chat_id" => "43001", "text" => sent_text}})
      assert sent_text =~ "Alex 在 #release 请你确认发版。"
      assert sent_text =~ ~s|<a href="#{item["url"]}">Slack</a>|
      refute sent_text =~ "Notebook.md"
      refute sent_text =~ "先不用"
    end

    test "meeting_prep routes directly to Home with zero card and zero personal IM fallback", c do
      group = c.workspace["default_group_id"]
      assert :ok = Accounts.revoke_session(c.user["id"], c.session["id"])

      now_ms = SystemsClock.system_time(:millisecond)
      {:ok, _hist, snap_seq} = ProactiveDirectHome.snapshot_history(group, c.home)
      {:ok, conv} = Conversations.get_group_conversation_record(group, c.home)

      prep_item = %{
        "id" => "prep-1",
        "meeting_prep" => true,
        "prep_start_ms" => now_ms + 15 * 60_000,
        "sourceId" => "src_cal",
        "sourceVersion" => "prep:v1",
        "toolkit" => "googlecalendar",
        "app" => "Calendar",
        "url" => "https://calendar.google.com/event/prep1",
        "title" => "Design Review",
        "relationship" => "upcoming_meeting_prep",
        "decision" => "signal",
        "urgency" => "normal",
        "role" => "calendar",
        "reason" => "Meeting in 15m",
        "linked" => [],
        "assessment" => %{
          "role" => "calendar",
          "link" => "named",
          "prep" => true,
          "signal" => true
        }
      }

      assert {:ok, :routed} =
               ProactiveCheck.route_screened(
                 c.workspace,
                 c.ctx,
                 c.home,
                 c.profile,
                 conv,
                 [{prep_item, {:ok, {:handoff, prep_item, "15 分钟后开 Design Review。"}}}],
                 now_ms,
                 3,
                 snapshot_tail_seq: snap_seq
               )

      {:ok, messages} = Conversations.list_group_conversation_messages(group, c.home)
      agent_msg = Enum.find(messages, &(&1["kind"] == "message" and &1["actor_type"] == "agent"))
      assert is_map(agent_msg)
      assert is_nil(ConversationQuestion.question_block(agent_msg["content"]))
      assert fallback_jobs() == []
    end

    test "Gate 1 owner activity after snapshot escalates cleanly to Router handoff with zero visible direct post",
         c do
      group = c.workspace["default_group_id"]
      now_ms = SystemsClock.system_time(:millisecond)
      {:ok, _hist, snap_seq} = ProactiveDirectHome.snapshot_history(group, c.home)
      {:ok, conv} = Conversations.get_group_conversation_record(group, c.home)

      # Owner replies in Home after screening snapshot.
      assert {:ok, _} =
               RouterConversationInput.append_user_message(group, %{
                 "content" => "PR #7681 我已经自己处理了"
               })

      item =
        insert_pending_item!(c.profile, "github", "https://github.com/AFK-surf/Cue/pull/7681", %{
          "title" => "PR #7681",
          "relationship" => "review_requested",
          "decision" => "interrupt",
          "urgency" => "high",
          "role" => "act",
          "reason" => "Review requested",
          "linked" => [],
          "assessment" => %{"role" => "act", "link" => "review_requested", "reversible" => true}
        })

      assert {:ok, :routed} =
               ProactiveCheck.route_screened(
                 c.workspace,
                 c.ctx,
                 c.home,
                 c.profile,
                 conv,
                 [{item, {:ok, {:handoff, item, "请审 PR #7681。"}}}],
                 now_ms,
                 3,
                 snapshot_tail_seq: snap_seq
               )

      {:ok, messages} = Conversations.list_group_conversation_messages(group, c.home)
      refute Enum.any?(messages, &(&1["kind"] == "message" and &1["actor_type"] == "agent"))

      handoff =
        Enum.find(
          messages,
          &(is_map(&1["agent_input"]) and
              &1["agent_input"][:no_wake] != true and &1["agent_input"]["no_wake"] != true)
        )

      assert is_map(handoff)
      assert fallback_jobs() == []

      # An ordinary signal cannot bypass screening via Router escalation.
      signal_item =
        insert_pending_item!(c.profile, "github", "https://github.com/AFK-surf/Cue/pull/8409", %{
          "title" => "Customer deletion PR #8409",
          "relationship" => "authored",
          "decision" => "signal",
          "urgency" => "normal",
          "role" => "reference",
          "reason" => "PR #8409 status update",
          "linked" => [],
          "assessment" => %{
            "role" => "reference",
            "link" => "authored",
            "signal" => true,
            "cost" => "Blocks customer deletion deadline"
          }
        })

      {:ok, conv2} = Conversations.get_group_conversation_record(group, c.home)

      assert {:ok, :quiet} =
               ProactiveCheck.route_screened(
                 c.workspace,
                 c.ctx,
                 c.home,
                 c.profile,
                 conv2,
                 [{signal_item, {:ok, {:handoff, signal_item, "PR #8409 有进展。"}}}],
                 now_ms + 1_000,
                 3,
                 snapshot_tail_seq: snap_seq
               )

      {:ok, messages2} = Conversations.list_group_conversation_messages(group, c.home)

      signal_handoff =
        Enum.find(
          messages2,
          &(is_map(&1["agent_input"]) and
              &1["agent_input"][:no_wake] != true and
              &1["agent_input"]["no_wake"] != true and
              String.contains?(to_string(&1["agent_input"].content), "pull/8409"))
        )

      refute signal_handoff
    end

    defp github_profile(c) do
      Req.Test.set_req_test_to_shared()
      prev_http = SystemsRuntime.get_env(:comma_web, :recommendation_oauth_http_options)

      SystemsRuntime.put_env(:comma_web, :recommendation_oauth_http_options,
        plug: {Req.Test, __MODULE__}
      )

      on_exit(fn ->
        if is_nil(prev_http),
          do: SystemsRuntime.delete_env(:comma_web, :recommendation_oauth_http_options),
          else: SystemsRuntime.put_env(:comma_web, :recommendation_oauth_http_options, prev_http)
      end)

      tenant = c.workspace["salix_tenant_id"]
      group = c.workspace["default_group_id"]

      :ok =
        SalixStore.OAuth.put("gh-recheck-1", %{
          "connection_id" => "gh-recheck-1",
          "tenant" => tenant,
          "provider" => "github",
          "status" => "active",
          "access_token" => "member-token",
          "scopes" => ["read"],
          "comma_member" => %{"user_id" => c.user["id"], "workspace_id" => c.workspace["id"]},
          "metadata" => %{"metadata" => %{"user_id" => 42, "login" => "member"}}
        })

      {:ok, binding, nil} =
        Salix.Control.OAuthBindings.put(tenant, group, "github", "github", "gh-recheck-1")

      gh_source = %{
        "appId" => "github",
        "kind" => "managed_oauth",
        "connectionId" => binding["binding_id"],
        "enabled" => true
      }

      %{c.profile | sources: [gh_source]}
    end

    test "delivery reads only the missing issue when the first two excerpts have been removed",
         c do
      profile = github_profile(c)
      parent = self()

      Req.Test.stub(__MODULE__, fn conn ->
        send(parent, {:request, conn.request_path})

        case conn.request_path do
          "/repos/acme/api/issues/44" ->
            Req.Test.json(conn, %{
              "title" => "Ready",
              "number" => 44,
              "html_url" => "https://github.com/acme/api/issues/44",
              "state" => "open",
              "comments" => 0
            })

          "/repos/acme/api/issues/44/comments" ->
            Req.Test.json(conn, [])

          _ ->
            Plug.Conn.send_resp(conn, 403, "")
        end
      end)

      prior = [%{"source" => "memory", "query" => "other", "matches" => []}]

      item = %{
        "toolkit" => "github",
        "decision" => "interrupt",
        "role" => "act",
        "url" => "https://github.com/acme/api/issues/42",
        "title" => "Release",
        "research" => prior,
        "queryOutcomes" => [
          ["github_issue", "acme/api#42", "ok"],
          ["github_issue", "acme/api#43", "ok"]
        ]
      }

      evidence = %{
        "research" => prior,
        "linked" => [
          %{"url" => "https://github.com/acme/api/issues/43"},
          %{"url" => "https://github.com/acme/api/issues/44"}
        ]
      }

      snap = %{memory_docs: [], pool_docs: [], station_docs: [], slack_grant: nil}

      assert :unverified =
               CommaWeb.ProactiveBriefing.verify_prior(
                 c.workspace,
                 %{},
                 profile,
                 item,
                 "Ready?",
                 evidence,
                 owner_ctx: %{research_snapshot: snap},
                 brief_fn: fn input, _, _ ->
                   assert Enum.any?(input["research"], &(&1["query"] == "acme/api#44"))
                   {:error, :skip}
                 end
               )

      assert_received {:request, "/repos/acme/api/issues/44"}
      refute_received {:request, "/repos/acme/api/issues/42" <> _}
      refute_received {:request, "/repos/acme/api/issues/43" <> _}
    end

    test "missing pull details or discussion makes GitHub research partial", c do
      profile = github_profile(c)

      Req.Test.stub(__MODULE__, fn conn ->
        case conn.request_path do
          "/repos/acme/api/issues/" <> id when id in ["41", "42", "43"] ->
            Req.Test.json(conn, %{
              "html_url" => "https://github.com/acme/api/pull/#{id}",
              "number" => String.to_integer(id),
              "title" => "Review",
              "state" => "open",
              "pull_request" => %{},
              "comments" => 1
            })

          "/repos/acme/api/issues/41/comments" ->
            Req.Test.json(conn, [%{"body" => "Needs review"}])

          "/repos/acme/api/issues/43/comments" ->
            Req.Test.json(conn, [])

          "/repos/acme/api/pulls/43" ->
            Req.Test.json(conn, %{
              "html_url" => "https://github.com/acme/api/pull/43",
              "merged" => false,
              "state" => "open",
              "comments" => 1
            })

          "/repos/acme/api/pulls/42" ->
            Req.Test.json(conn, %{
              "html_url" => "https://github.com/acme/api/pull/42",
              "state" => "open",
              "comments" => 1
            })

          _ ->
            Plug.Conn.send_resp(conn, 403, "")
        end
      end)

      snap = %{memory_docs: [], pool_docs: [], station_docs: [], slack_grant: nil}
      env = CommaWeb.ProactiveResearch.from_runtime(c.workspace, %{}, profile, nil, snap)

      for number <- [41, 42, 43] do
        queries = [%{"source" => "github_issue", "query" => "acme/api##{number}"}]

        assert [%{"matches" => [match], "status" => "partial"}] =
                 CommaWeb.ProactiveResearch.run(queries, env)

        if number == 41, do: assert(is_nil(match["merged"]))
      end
    end

    test "pre-handoff live re-check escalates when a screened PR merges, stays direct when unchanged, and tolerates transient errors",
         c do
      profile = github_profile(c)
      group = c.workspace["default_group_id"]
      now_ms = SystemsClock.system_time(:millisecond)

      pr_url = fn n -> "https://github.com/AFK-surf/zan/pull/#{n}" end

      open_entry = fn n ->
        %{
          "kind" => "github_pull_request",
          "url" => pr_url.(n),
          "title" => "PR ##{n}",
          "state" => "open",
          "merged" => false
        }
      end

      make_item = fn n ->
        insert_pending_item!(c.profile, "github", pr_url.(n), %{
          "title" => "PR ##{n}",
          "relationship" => "review_requested",
          "decision" => "interrupt",
          "urgency" => "high",
          "role" => "act",
          "reason" => "Review requested",
          "linked" => [open_entry.(n)],
          "assessment" => %{"role" => "act", "link" => "review_requested", "reversible" => true}
        })
      end

      hits = :atomics.new(3, signed: false)

      Req.Test.stub(__MODULE__, fn conn ->
        case conn.request_path do
          "/repos/AFK-surf/zan/pulls/680" ->
            :atomics.add(hits, 1, 1)

            Req.Test.json(conn, %{
              "html_url" => pr_url.(680),
              "title" => "PR #680",
              "state" => "closed",
              "merged" => true,
              "merged_at" => "2026-12-17T10:40:51Z"
            })

          "/repos/AFK-surf/zan/pulls/681" ->
            :atomics.add(hits, 2, 1)

            Req.Test.json(conn, %{
              "html_url" => pr_url.(681),
              "title" => "PR #681",
              "state" => "open",
              "merged" => false,
              "updated_at" => "2026-12-17T10:41:00Z"
            })

          "/repos/AFK-surf/zan/pulls/682" ->
            :atomics.add(hits, 3, 1)
            Plug.Conn.send_resp(conn, 503, "unavailable")
        end
      end)

      # 1. PR merged mid-screening -> escalates to Router with changed entry in linked_after_screening.
      {:ok, _hist, snap_seq} = ProactiveDirectHome.snapshot_history(group, c.home)
      {:ok, conv} = Conversations.get_group_conversation_record(group, c.home)
      merged_item = make_item.(680)

      assert {:ok, :routed} =
               ProactiveCheck.route_screened(
                 c.workspace,
                 c.ctx,
                 c.home,
                 profile,
                 conv,
                 [{merged_item, {:ok, {:handoff, merged_item, "请审 PR #680。"}}}],
                 now_ms,
                 3,
                 snapshot_tail_seq: snap_seq
               )

      {:ok, messages} = Conversations.list_group_conversation_messages(group, c.home)
      refute Enum.any?(messages, &(&1["kind"] == "message" and &1["actor_type"] == "agent"))

      handoff =
        Enum.find(
          messages,
          &(is_map(&1["agent_input"]) and
              &1["agent_input"][:no_wake] != true and &1["agent_input"]["no_wake"] != true)
        )

      [_, json] = String.split(handoff["agent_input"].content, "\n", parts: 2)
      payload = Jason.decode!(json)
      assert [%{"state" => "open", "merged" => false}] = payload["linked"]
      assert [%{"state" => "closed", "merged" => true}] = payload["linked_after_screening"]
      refute Map.has_key?(payload["execution"] || %{}, "github_repo")

      refute Enum.any?(
               get_in(payload, ["execution", "suggested_actions"]) || [],
               &(&1["kind"] == "sandbox_pr")
             )

      # 2. Unchanged PR (only updated_at bumped) -> stays direct_home.
      {:ok, _hist, snap_seq} = ProactiveDirectHome.snapshot_history(group, c.home)
      {:ok, conv} = Conversations.get_group_conversation_record(group, c.home)
      open_item = make_item.(681)

      assert {:ok, :routed} =
               ProactiveCheck.route_screened(
                 c.workspace,
                 c.ctx,
                 c.home,
                 profile,
                 conv,
                 [{open_item, {:ok, {:handoff, open_item, "请审 PR #681。"}}}],
                 now_ms,
                 3,
                 snapshot_tail_seq: snap_seq
               )

      {:ok, messages} = Conversations.list_group_conversation_messages(group, c.home)

      pr_681_msg =
        Enum.find(
          messages,
          &(&1["kind"] == "message" and &1["actor_type"] == "agent" and
              String.contains?(Jason.encode!(&1["content"]), "PR #681"))
        )

      assert is_map(pr_681_msg)
      pr_681_q = ConversationQuestion.question_block(pr_681_msg["content"])
      assert is_map(pr_681_q)

      assert Enum.map(pr_681_q["choices"], & &1["label"]) == [
               "在沙箱排查 AFK-surf/zan #681",
               "先不用"
             ]

      pr_681_ctx =
        Enum.find(
          messages,
          &(get_in(&1, ["metadata", "event_type"]) == "proactive_direct_notified" and
              String.contains?(
                to_string(&1["agent_input"][:content] || &1["agent_input"]["content"]),
                "pull/681"
              ))
        )

      assert is_map(pr_681_ctx)

      assert pr_681_ctx["agent_input"][:no_wake] == true or
               pr_681_ctx["agent_input"]["no_wake"] == true

      pr_681_ctx_json =
        Jason.decode!(pr_681_ctx["agent_input"][:content] || pr_681_ctx["agent_input"]["content"])

      assert pr_681_ctx_json["execution"]["actionable"] == true

      assert pr_681_ctx_json["execution"]["github_repo"] == %{
               "owner" => "AFK-surf",
               "name" => "zan",
               "pull_request" => 681
             }

      assert Enum.any?(
               pr_681_ctx_json["execution"]["suggested_actions"] || [],
               &(&1["kind"] == "sandbox_pr")
             )

      # 3. Transient 503 during re-check -> stays direct_home without spurious escalation.
      {:ok, _hist, snap_seq} = ProactiveDirectHome.snapshot_history(group, c.home)
      {:ok, conv} = Conversations.get_group_conversation_record(group, c.home)
      err_item = make_item.(682)

      assert {:ok, :routed} =
               ProactiveCheck.route_screened(
                 c.workspace,
                 c.ctx,
                 c.home,
                 profile,
                 conv,
                 [{err_item, {:ok, {:handoff, err_item, "请审 PR #682。"}}}],
                 now_ms,
                 3,
                 snapshot_tail_seq: snap_seq
               )

      {:ok, messages} = Conversations.list_group_conversation_messages(group, c.home)

      assert Enum.any?(
               messages,
               &(&1["kind"] == "message" and &1["actor_type"] == "agent" and
                   String.contains?(Jason.encode!(&1["content"]), "PR #682"))
             )

      assert {:atomics.get(hits, 1), :atomics.get(hits, 2), :atomics.get(hits, 3)} == {1, 1, 1}
    end

    test "HomeMail pending resume of direct_home present finishes delivery and enqueues offline IM fallback",
         c do
      group = c.workspace["default_group_id"]
      router = c.workspace["router_agent_id"]
      assert :ok = Accounts.revoke_session(c.user["id"], c.session["id"])
      refute Accounts.present?(c.user["id"])

      assert :ok = ProactiveUnreadFallback.ensure_read_baseline(c.workspace)

      key = MailInteraction.key("slack", "pending-direct-recovery-1")
      req_id = "check:pending-direct-recovery-1"

      pending_cmd = %{
        "action" => "present",
        "automatic" => true,
        "pool" => "reserve",
        "assessment" => %{"role" => "act", "reversible" => false, "cost" => "Urgent"},
        "key" => key,
        "request_id" => req_id,
        "account_id" => "slack",
        "thread_id" => "pending-direct-recovery-1",
        "message_id" => "m1",
        "subject" => "Pending Direct",
        "text" => "崩溃恢复后的直发提醒。",
        "direct_home" => %{
          "content" => [%{"type" => "text", "text" => "崩溃恢复后的直发提醒。"}],
          "metadata" => %{"proactive_direct" => true, "proactive_pool" => "reserve"},
          "kind" => "reserve",
          "reason" => "Urgent",
          "client_request_prefix" => "proactive-direct:",
          "context_key_prefix" => "proactive-direct-ctx:",
          "event_type" => "proactive_direct_notified",
          "advise_router" => false,
          "router_context" => %{}
        }
      }

      {:ok, conv} = Conversations.get_group_conversation_record(group, c.home)
      existing = Map.get(conv["metadata"] || %{}, "mail_interactions") || %{}

      pending_entry = %{
        "owner_id" => c.user["id"],
        "account_id" => "slack",
        "thread_id" => "pending-direct-recovery-1",
        "message_id" => "m1",
        "subject" => "Pending Direct",
        "generation" => 1,
        "state" => "active",
        "automatic" => true,
        "pool" => "reserve",
        "assessment" => %{"role" => "act", "reversible" => false, "cost" => "Urgent"},
        "decision" => %{"decision" => "notify", "reason" => "Urgent"},
        "request_id" => req_id,
        "pending" => %{"command" => pending_cmd}
      }

      assert {:ok, _} =
               ConversationServer.update_group_conversation_metadata_key(
                 group,
                 c.home,
                 "mail_interactions",
                 Map.put(existing, key, pending_entry)
               )

      assert {:ok, resumed} =
               HomeMail.action(c.user, %{}, group, %{
                 "action" => "resume",
                 "key" => key,
                 "generation" => 1,
                 "request_id" => "resume-direct-recovery-1"
               })

      assert is_binary(resumed["home_message_id"])
      assert [job] = fallback_jobs()
      assert job.state == "available"
      assert :ok = ProactiveUnreadFallback.perform(job)
      settle_receive({:telegram_sent, %{"chat_id" => "43001", "text" => "崩溃恢复后的直发提醒。"}})

      # Verify router agent id matches visible message.
      {:ok, msg} =
        Conversations.get_group_conversation_message(group, c.home, resumed["home_message_id"])

      assert msg["agent_id"] == router
    end

    test "same-batch resolved matter closes A so sibling B continuing A escalates to Router instead of direct",
         c do
      group = c.workspace["default_group_id"]
      now_ms = SystemsClock.system_time(:millisecond)

      # Seed active matter A in Home.
      item_a =
        insert_pending_item!(c.profile, "github", "https://github.com/AFK-surf/Cue/pull/7701", %{
          "title" => "PR #7701",
          "relationship" => "review_requested",
          "linked" => []
        })

      {:ok, _hist, snap_seq0} = ProactiveDirectHome.snapshot_history(group, c.home)
      {:ok, conv0} = Conversations.get_group_conversation_record(group, c.home)

      assert {:ok, :routed} =
               ProactiveCheck.route_screened(
                 c.workspace,
                 c.ctx,
                 c.home,
                 c.profile,
                 conv0,
                 [
                   {item_a,
                    {:ok,
                     {:handoff,
                      Map.merge(item_a, %{
                        "decision" => "interrupt",
                        "urgency" => "high",
                        "role" => "act",
                        "reason" => "Initial review request",
                        "assessment" => %{
                          "role" => "act",
                          "link" => "review_requested",
                          "reversible" => false,
                          "cost" => "Blocking release"
                        }
                      }), "请评审 PR #7701。"}}}
                 ],
                 now_ms,
                 3,
                 snapshot_tail_seq: snap_seq0
               )

      {:ok, conv1} = Conversations.get_group_conversation_record(group, c.home)
      [key_a] = Map.keys(MailInteraction.entries(conv1))
      {:ok, _hist, snap_seq1} = ProactiveDirectHome.snapshot_history(group, c.home)
      Repo.delete_all(from(j in Oban.Job, where: j.worker == "CommaWeb.ProactiveUnreadFallback"))

      # Now batch has: item_a2 resolved (which settles A -> handled) AND item_b continuing A.
      item_a2 =
        insert_pending_item!(c.profile, "github", "https://github.com/AFK-surf/Cue/pull/7701", %{
          "title" => "PR #7701 merged",
          "excerpt" => "Merged",
          "relationship" => "review_requested",
          "linked" => []
        })

      item_b =
        insert_pending_item!(c.profile, "slack", "https://team.slack.com/archives/C9/p7701", %{
          "title" => "Follow-up on PR #7701",
          "relationship" => "mentioned_you",
          "decision" => "interrupt",
          "urgency" => "high",
          "role" => "act",
          "reason" => "Continues PR #7701",
          "linked" => [],
          "assessment" => %{
            "role" => "act",
            "link" => "named",
            "reversible" => false,
            "cost" => "Needs verification",
            "continues" => %{"key" => key_a, "subject" => "PR #7701"}
          }
        })

      {:ok, msgs_before} = Conversations.list_group_conversation_messages(group, c.home)

      agent_count_before =
        Enum.count(msgs_before, &(&1["kind"] == "message" and &1["actor_type"] == "agent"))

      assert {:ok, :routed} =
               ProactiveCheck.route_screened(
                 c.workspace,
                 c.ctx,
                 c.home,
                 c.profile,
                 conv1,
                 [
                   {item_a2,
                    {:ok,
                     {:settle, "resolved",
                      %{"role" => "act", "reason" => "PR #7701 already merged"}}}},
                   {item_b, {:ok, {:handoff, item_b, "关于 PR #7701 的跟进消息。"}}}
                 ],
                 now_ms + 1_000,
                 3,
                 snapshot_tail_seq: snap_seq1
               )

      {:ok, msgs_after} = Conversations.list_group_conversation_messages(group, c.home)

      assert Enum.count(msgs_after, &(&1["kind"] == "message" and &1["actor_type"] == "agent")) ==
               agent_count_before

      assert Enum.any?(msgs_after, fn m ->
               is_map(m["agent_input"]) and
                 m["agent_input"][:no_wake] != true and m["agent_input"]["no_wake"] != true and
                 String.contains?(
                   m["agent_input"][:content] || m["agent_input"]["content"] || "",
                   "Follow-up on PR #7701"
                 )
             end)

      assert fallback_jobs() == []
    end

    test "lock-held atomic retry escalates to Router when hot window is archived or content is invalid",
         c do
      group = c.workspace["default_group_id"]
      router = c.workspace["router_agent_id"]
      now_ms = SystemsClock.system_time(:millisecond)
      {:ok, _hist, snap_seq} = ProactiveDirectHome.snapshot_history(group, c.home)

      assert {:ok, _} =
               ConversationServer.append_group_conversation_message(group, c.home, %{
                 "actor_type" => "agent",
                 "agent_id" => router,
                 "content" => [%{"type" => "text", "text" => "Prior archived notice"}],
                 "delivery_filter" => %{"participant_ids" => []}
               })

      assert {:ok, archive} = ConversationServer.archive_messages(group, c.home)
      assert is_integer(archive.first_seq) and is_integer(archive.last_seq)
      assert archive.last_seq >= snap_seq + 1

      {:ok, conv} = Conversations.get_group_conversation_record(group, c.home)

      item =
        insert_pending_item!(c.profile, "github", "https://github.com/AFK-surf/Cue/pull/7702", %{
          "title" => "PR #7702 atomic race",
          "relationship" => "review_requested",
          "decision" => "interrupt",
          "urgency" => "high",
          "role" => "act",
          "reason" => "Blocking release",
          "linked" => [],
          "assessment" => %{
            "role" => "act",
            "link" => "review_requested",
            "reversible" => false,
            "cost" => "Release blocked"
          }
        })

      assert {:ok, :routed} =
               ProactiveCheck.route_screened(
                 c.workspace,
                 c.ctx,
                 c.home,
                 c.profile,
                 conv,
                 [{item, {:ok, {:handoff, item, "请审 PR #7702。"}}}],
                 now_ms,
                 3,
                 snapshot_tail_seq: snap_seq
               )

      assert fallback_jobs() == []

      {:ok, msgs} = Conversations.list_group_conversation_messages(group, c.home)

      refute Enum.any?(msgs, fn m ->
               m["kind"] == "message" and m["actor_type"] == "agent" and
                 Enum.any?(
                   List.wrap(m["content"]),
                   &String.contains?(&1["text"] || "", "PR #7702")
                 )
             end)

      assert Enum.any?(msgs, fn m ->
               is_map(m["agent_input"]) and
                 m["agent_input"][:no_wake] != true and m["agent_input"]["no_wake"] != true and
                 String.contains?(
                   m["agent_input"][:content] || m["agent_input"]["content"] || "",
                   "PR #7702"
                 )
             end)

      # Invalid agent content ({comma:task/...}) atomically falls back to Router without posting directly.
      {:ok, _hist2, snap_seq2} = ProactiveDirectHome.snapshot_history(group, c.home)
      {:ok, conv2} = Conversations.get_group_conversation_record(group, c.home)

      item_bad =
        insert_pending_item!(c.profile, "slack", "https://team.slack.com/archives/C9/p7703", %{
          "title" => "Task marker text",
          "relationship" => "mentioned_you",
          "decision" => "interrupt",
          "urgency" => "high",
          "role" => "act",
          "reason" => "Blocking release",
          "linked" => [],
          "assessment" => %{
            "role" => "act",
            "link" => "named",
            "reversible" => false,
            "cost" => "Blocked"
          }
        })

      assert {:ok, :routed} =
               ProactiveCheck.route_screened(
                 c.workspace,
                 c.ctx,
                 c.home,
                 c.profile,
                 conv2,
                 [{item_bad, {:ok, {:handoff, item_bad, "请看任务\n{comma:task/cnv1_xyz}"}}}],
                 now_ms + 1_000,
                 3,
                 snapshot_tail_seq: snap_seq2
               )

      assert fallback_jobs() == []

      {:ok, msgs2} = Conversations.list_group_conversation_messages(group, c.home)

      assert Enum.any?(msgs2, fn m ->
               is_map(m["agent_input"]) and
                 m["agent_input"][:no_wake] != true and m["agent_input"]["no_wake"] != true and
                 String.contains?(
                   m["agent_input"][:content] || m["agent_input"]["content"] || "",
                   "Task marker text"
                 )
             end)
    end

    @tag :boundary
    test "muted unposted recovery retires the reservation and clear cannot replay it", c do
      recover_crash(c, true)
    end

    test "ProactiveCheck.consume recovers crashed pending and post-commit direct_home without duplicate Home posts or lost fallback",
         c do
      recover_crash(c, false)
    end

    @tag :slice2_r2
    test "a delayed recovery enqueue cannot replay a notification from before clear", c do
      recover_crash(c, false, true)
    end

    defp recover_crash(c, muted?, clear_before_recovery? \\ false) do
      group = c.workspace["default_group_id"]
      assert :ok = Accounts.revoke_session(c.user["id"], c.session["id"])
      assert :ok = ProactiveUnreadFallback.ensure_read_baseline(c.workspace)

      # 1) Crash after reserve (pending command saved, Home message not yet posted).
      item1 =
        insert_pending_item!(
          c.profile,
          "slack",
          "https://team.slack.com/archives/C00999999/p8001",
          %{
            "title" => "Crash point 1",
            "relationship" => "mentioned_you"
          }
        )

      ref1 =
        CommaWeb.ProactiveRoutine.reference(
          item1["sourceId"],
          item1["url"],
          item1["promptContext"],
          nil,
          nil,
          item1["sourceVersion"],
          "slack"
        )

      key1 = MailInteraction.key(item1["sourceId"], ref1["source_ref"])

      req1 =
        "check:" <>
          Base.encode16(:crypto.hash(:sha256, key1 <> ref1["observation_id"]), case: :lower)

      pending_cmd1 = %{
        "action" => "present",
        "automatic" => true,
        "pool" => "reserve",
        "assessment" => %{"role" => "act", "reversible" => false, "cost" => "Urgent"},
        "key" => key1,
        "request_id" => req1,
        "account_id" => item1["sourceId"],
        "thread_id" => ref1["source_ref"],
        "message_id" => ref1["observation_id"],
        "source_url" => item1["url"],
        "subject" => "Crash point 1",
        "text" => "断点一恢复直发。",
        "direct_home" => %{
          "content" => [%{"type" => "text", "text" => "断点一恢复直发。"}],
          "metadata" => %{"proactive_direct" => true, "proactive_pool" => "reserve"},
          "kind" => "reserve",
          "reason" => "Urgent",
          "client_request_prefix" => "proactive-direct:",
          "context_key_prefix" => "proactive-direct-ctx:",
          "event_type" => "proactive_direct_notified",
          "advise_router" => false,
          "router_context" => %{}
        }
      }

      {:ok, conv0} = Conversations.get_group_conversation_record(group, c.home)
      existing0 = Map.get(conv0["metadata"] || %{}, "mail_interactions") || %{}

      pending_entry1 = %{
        "owner_id" => c.user["id"],
        "account_id" => item1["sourceId"],
        "thread_id" => ref1["source_ref"],
        "message_id" => ref1["observation_id"],
        "source_url" => item1["url"],
        "subject" => "Crash point 1",
        "generation" => 1,
        "state" => "active",
        "automatic" => true,
        "pool" => "reserve",
        "assessment" => %{"role" => "act", "reversible" => false, "cost" => "Urgent"},
        "decision" => %{"decision" => "notify", "reason" => "Urgent"},
        "request_id" => req1,
        "pending" => %{"command" => pending_cmd1}
      }

      assert {:ok, _} =
               ConversationServer.update_group_conversation_metadata_key(
                 group,
                 c.home,
                 "mail_interactions",
                 Map.put(existing0, key1, pending_entry1)
               )

      rule = fn mode ->
        Proactive.act(
          %{
            "action" => "scope_rule",
            "scope_mode" => mode,
            "key" => "slack_channel:C00999999",
            "request_id" => "recovery-" <> mode
          },
          c.ctx
        )
      end

      if muted? do
        assert {:ok, _} = rule.("muted")
        assert {:ok, _} = ProactiveCheck.consume(c.workspace, c.ctx, c.home, c.profile)
        assert fallback_jobs() == []
        {:ok, held} = Conversations.get_group_conversation_record(group, c.home)
        assert %{"state" => "quiet"} = entry = MailInteraction.entries(held)[key1]
        refute entry["pending"]
        refute entry["home_message_id"]
        assert Repo.get!(MemberSourceItem, item1["id"]).attention["outcome"] == "quiet"
        assert {:ok, _} = rule.("clear")
        assert {:ok, :idle} = ProactiveCheck.consume(c.workspace, c.ctx, c.home, c.profile)
        assert fallback_jobs() == []
        {:ok, messages} = Conversations.list_group_conversation_messages(group, c.home)
        refute Enum.any?(messages, &(get_in(&1, ["metadata", "mail_source"]) == key1))
        SystemsClock.advance(1)
      else
        assert {:ok, :routed} = ProactiveCheck.consume(c.workspace, c.ctx, c.home, c.profile)
        assert [job1] = fallback_jobs()
        assert job1.state == "available"
        assert :ok = ProactiveUnreadFallback.perform(job1)
        settle_receive({:telegram_sent, %{"chat_id" => "43001", "text" => "断点一恢复直发。"}})

        assert Repo.get!(MemberSourceItem, item1["id"]).attention["outcome"] == "routed"
      end

      # 2) Crash AFTER finalize cleared pending, BEFORE fallback enqueue & BEFORE source settle:
      Repo.delete_all(from(j in Oban.Job, where: j.worker == "CommaWeb.ProactiveUnreadFallback"))

      item2 =
        insert_pending_item!(
          c.profile,
          "slack",
          "https://team.slack.com/archives/C00999999/p8002",
          %{
            "title" => "Crash point 2",
            "relationship" => "mentioned_you"
          }
        )

      ref2 =
        CommaWeb.ProactiveRoutine.reference(
          item2["sourceId"],
          item2["url"],
          item2["promptContext"],
          nil,
          nil,
          item2["sourceVersion"],
          "slack"
        )

      key2 = MailInteraction.key(item2["sourceId"], ref2["source_ref"])

      req2 =
        "check:" <>
          Base.encode16(:crypto.hash(:sha256, key2 <> ref2["observation_id"]), case: :lower)

      assert {:ok, _committed2} =
               ConversationServer.mail_interaction(
                 group,
                 c.home,
                 c.user["id"],
                 c.workspace["router_agent_id"],
                 %{
                   "action" => "present",
                   "automatic" => true,
                   "pool" => "reserve",
                   "assessment" => %{"role" => "act", "reversible" => false, "cost" => "Urgent"},
                   "key" => key2,
                   "request_id" => req2,
                   "account_id" => item2["sourceId"],
                   "thread_id" => ref2["source_ref"],
                   "message_id" => ref2["observation_id"],
                   "source_url" => item2["url"],
                   "subject" => "Crash point 2",
                   "text" => "断点二补队直发。",
                   "direct_home" => %{
                     "content" => [%{"type" => "text", "text" => "断点二补队直发。"}],
                     "metadata" => %{"proactive_direct" => true, "proactive_pool" => "reserve"},
                     "kind" => "reserve",
                     "reason" => "Urgent",
                     "client_request_prefix" => "proactive-direct:",
                     "context_key_prefix" => "proactive-direct-ctx:",
                     "event_type" => "proactive_direct_notified",
                     "advise_router" => false,
                     "router_context" => %{}
                   }
                 }
               )

      if clear_before_recovery? do
        assert {:ok, _} = rule.("muted")
        SystemsClock.advance(1)
        assert {:ok, _} = rule.("clear")
        SystemsClock.advance(1)
      end

      assert fallback_jobs() == []
      assert {:ok, :idle} = ProactiveCheck.consume(c.workspace, c.ctx, c.home, c.profile)
      assert [job2] = fallback_jobs()
      assert job2.state == "available"
      assert :ok = ProactiveUnreadFallback.perform(job2)

      if clear_before_recovery? do
        settle()
        refute_received {:telegram_sent, _}
      else
        settle_receive({:telegram_sent, %{"chat_id" => "43001", "text" => "断点二补队直发。"}})
      end

      assert Repo.get!(MemberSourceItem, item2["id"]).attention["outcome"] == "routed_earlier"
    end

    test "HomeMail invalid past snooze on pending direct_home fails before resuming without dropping pending recovery",
         c do
      group = c.workspace["default_group_id"]
      assert :ok = Accounts.revoke_session(c.user["id"], c.session["id"])
      assert :ok = ProactiveUnreadFallback.ensure_read_baseline(c.workspace)

      key = MailInteraction.key("slack", "invalid-snooze-pending-1")
      req_id = "check:invalid-snooze-pending-1"

      pending_cmd = %{
        "action" => "present",
        "automatic" => true,
        "pool" => "reserve",
        "assessment" => %{"role" => "act", "reversible" => false, "cost" => "Urgent"},
        "key" => key,
        "request_id" => req_id,
        "account_id" => "slack",
        "thread_id" => "invalid-snooze-pending-1",
        "message_id" => "m1",
        "subject" => "Invalid Snooze",
        "text" => "过期延后不能丢兜底。",
        "direct_home" => %{
          "content" => [%{"type" => "text", "text" => "过期延后不能丢兜底。"}],
          "reason" => "Urgent"
        }
      }

      {:ok, conv} = Conversations.get_group_conversation_record(group, c.home)
      existing = Map.get(conv["metadata"] || %{}, "mail_interactions") || %{}

      pending_entry = %{
        "owner_id" => c.user["id"],
        "account_id" => "slack",
        "thread_id" => "invalid-snooze-pending-1",
        "message_id" => "m1",
        "subject" => "Invalid Snooze",
        "generation" => 1,
        "state" => "active",
        "automatic" => true,
        "pool" => "reserve",
        "assessment" => %{"role" => "act", "reversible" => false, "cost" => "Urgent"},
        "decision" => %{"decision" => "notify", "reason" => "Urgent"},
        "request_id" => req_id,
        "pending" => %{"command" => pending_cmd}
      }

      assert {:ok, _} =
               ConversationServer.update_group_conversation_metadata_key(
                 group,
                 c.home,
                 "mail_interactions",
                 Map.put(existing, key, pending_entry)
               )

      past_ms = SystemsClock.system_time(:millisecond) - 60_000

      assert {:error, :future_mail_reminder_required} =
               HomeMail.action(c.user, %{}, group, %{
                 "action" => "snooze",
                 "key" => key,
                 "generation" => 1,
                 "request_id" => "snooze-past-1",
                 "run_at" => past_ms
               })

      assert {:ok, resumed} =
               HomeMail.action(c.user, %{}, group, %{
                 "action" => "resume",
                 "key" => key,
                 "generation" => 1,
                 "request_id" => "resume-after-invalid-snooze"
               })

      assert is_binary(resumed["home_message_id"])
      assert [job] = fallback_jobs()
      assert job.state == "available"
    end

    test "failed pending direct_home replay keeps the source item pending out of normal queue while healthy items still recover",
         c do
      group = c.workspace["default_group_id"]
      assert :ok = Accounts.revoke_session(c.user["id"], c.session["id"])
      assert :ok = ProactiveUnreadFallback.ensure_read_baseline(c.workspace)

      bad_url = "https://github.com/AFK-surf/Cue/pull/7720"
      good_url = "https://afk-ai.slack.com/archives/C123/p1797000001"

      bad_item =
        insert_pending_item!(c.profile, "github", bad_url, %{"title" => "Replay failure item"})

      profile = Repo.get!(Comma.Data.RecommendationProfile, c.profile.id)

      good_item =
        insert_pending_item!(profile, "slack", good_url, %{"title" => "Healthy replay sibling"})

      bad_ref =
        CommaWeb.ProactiveRoutine.reference(
          bad_item["sourceId"],
          bad_item["url"],
          "",
          nil,
          nil,
          bad_item["sourceVersion"],
          "github"
        )

      good_ref =
        CommaWeb.ProactiveRoutine.reference(
          good_item["sourceId"],
          good_item["url"],
          "",
          nil,
          nil,
          good_item["sourceVersion"],
          "slack"
        )

      bad_key = MailInteraction.key(bad_item["sourceId"], bad_ref["source_ref"])
      good_key = MailInteraction.key(good_item["sourceId"], good_ref["source_ref"])

      bad_cmd = %{
        "action" => "present",
        "automatic" => true,
        "pool" => "reserve",
        "assessment" => %{"role" => "act", "reversible" => false, "cost" => "Urgent"},
        "key" => bad_key,
        "request_id" => "check:replay-fail-1",
        "account_id" => bad_item["sourceId"],
        "thread_id" => bad_ref["source_ref"],
        "message_id" => bad_ref["observation_id"],
        "subject" => bad_item["title"],
        "text" => "{comma:task/tsk_invalid_replay}",
        "direct_home" => %{
          "content" => [%{"type" => "text", "text" => "{comma:task/tsk_invalid_replay}"}],
          "reason" => "Trigger deterministic append error on replay"
        }
      }

      good_cmd = %{
        "action" => "present",
        "automatic" => true,
        "pool" => "reserve",
        "assessment" => %{"role" => "act", "reversible" => false, "cost" => "Urgent"},
        "key" => good_key,
        "request_id" => "check:replay-good-1",
        "account_id" => good_item["sourceId"],
        "thread_id" => good_ref["source_ref"],
        "message_id" => good_ref["observation_id"],
        "subject" => good_item["title"],
        "text" => "健康项正常恢复。",
        "direct_home" => %{
          "content" => [%{"type" => "text", "text" => "健康项正常恢复。"}],
          "reason" => "Healthy sibling recovery"
        }
      }

      {:ok, conv} = Conversations.get_group_conversation_record(group, c.home)
      existing = Map.get(conv["metadata"] || %{}, "mail_interactions") || %{}

      seeded =
        existing
        |> Map.put(bad_key, %{
          "owner_id" => c.user["id"],
          "account_id" => bad_item["sourceId"],
          "thread_id" => bad_ref["source_ref"],
          "message_id" => bad_ref["observation_id"],
          "subject" => bad_item["title"],
          "generation" => 1,
          "state" => "active",
          "automatic" => true,
          "pool" => "reserve",
          "assessment" => %{"role" => "act", "reversible" => false, "cost" => "Urgent"},
          "decision" => %{"decision" => "notify", "reason" => "Urgent"},
          "request_id" => "check:replay-fail-1",
          "pending" => %{"command" => bad_cmd}
        })
        |> Map.put(good_key, %{
          "owner_id" => c.user["id"],
          "account_id" => good_item["sourceId"],
          "thread_id" => good_ref["source_ref"],
          "message_id" => good_ref["observation_id"],
          "subject" => good_item["title"],
          "generation" => 1,
          "state" => "active",
          "automatic" => true,
          "pool" => "reserve",
          "assessment" => %{"role" => "act", "reversible" => false, "cost" => "Urgent"},
          "decision" => %{"decision" => "notify", "reason" => "Healthy sibling recovery"},
          "request_id" => "check:replay-good-1",
          "pending" => %{"command" => good_cmd}
        })

      assert {:ok, _} =
               ConversationServer.update_group_conversation_metadata_key(
                 group,
                 c.home,
                 "mail_interactions",
                 seeded
               )

      assert {:error, {:direct_home_recovery_failed, {^bad_key, _reason}}} =
               ProactiveCheck.consume(c.workspace, c.ctx, c.home, c.profile)

      # Healthy sibling recovered and settled cleanly; failed item remains pending (never settled).
      assert Repo.get!(MemberSourceItem, good_item["id"]).attention["outcome"] == "routed"
      assert is_nil(Repo.get!(MemberSourceItem, bad_item["id"]).attention["outcome"])
      assert [job] = fallback_jobs()
      assert job.args["key"] == good_key
    end

    test "meeting_prep crash recovery replays reserved pending and settles committed entries without double spend",
         c do
      group = c.workspace["default_group_id"]
      router = c.workspace["router_agent_id"]
      assert :ok = Accounts.revoke_session(c.user["id"], c.session["id"])
      assert :ok = ProactiveUnreadFallback.ensure_read_baseline(c.workspace)

      now_ms = SystemsClock.system_time(:millisecond)
      start_1 = DateTime.from_unix!(now_ms + 15 * 60_000, :millisecond) |> DateTime.to_iso8601()
      end_1 = DateTime.from_unix!(now_ms + 45 * 60_000, :millisecond) |> DateTime.to_iso8601()
      start_2 = DateTime.from_unix!(now_ms + 20 * 60_000, :millisecond) |> DateTime.to_iso8601()
      end_2 = DateTime.from_unix!(now_ms + 50 * 60_000, :millisecond) |> DateTime.to_iso8601()

      cal_source_id = "src_googlecalendar"
      now_dt = SystemsClock.utc_now()

      sources =
        [
          %{"connectionId" => cal_source_id, "toolkit" => "googlecalendar", "enabled" => true}
          | Enum.reject(c.profile.sources || [], &(&1["connectionId"] == cal_source_id))
        ]

      _profile =
        Repo.update!(Ecto.Changeset.change(c.profile, sources: sources, relevance_mode: "member"))

      events = [
        %{
          "item_key" => "cal:prep-recover-1",
          "toolkit" => "googlecalendar",
          "app" => "Google Calendar",
          "url" => "https://calendar.google.com/event/prep-recover-1",
          "title" => "Design Sync 1",
          "excerpt" => "Review API contract",
          "relationship" => "calendar_event",
          "facts" => %{
            "start" => start_1,
            "end" => end_1,
            "status" => "confirmed",
            "attendeeCount" => 3,
            "attendees" => ["alice@example.com", "bob@example.com", "peng@example.com"]
          },
          "context" => %{}
        },
        %{
          "item_key" => "cal:prep-recover-2",
          "toolkit" => "googlecalendar",
          "app" => "Google Calendar",
          "url" => "https://calendar.google.com/event/prep-recover-2",
          "title" => "Release Sync 2",
          "excerpt" => "Go/No-Go checklist",
          "relationship" => "calendar_event",
          "facts" => %{
            "start" => start_2,
            "end" => end_2,
            "status" => "confirmed",
            "attendeeCount" => 2,
            "attendees" => ["carol@example.com", "peng@example.com"]
          },
          "context" => %{}
        }
      ]

      assert {:ok, _} =
               MemberSourceItems.record(
                 c.profile.id,
                 %{
                   collected: %{
                     cal_source_id => %{
                       "toolkit" => "googlecalendar",
                       "app" => "Google Calendar",
                       "items" => events
                     }
                   }
                 },
                 [cal_source_id],
                 now_dt
               )

      # Settle raw calendar items so only meeting_prep synthetic candidates remain due.
      cal_records =
        Repo.all(from(i in MemberSourceItem, where: i.profile_id == ^c.profile.id))

      assert length(cal_records) == 2

      assert :ok =
               MemberSourceItems.settle(cal_records, %{
                 "outcome" => "quiet",
                 "urgency" => "normal",
                 "assessment" => %{"role" => "calendar"},
                 "decision" => "briefing"
               })

      candidates = CommaWeb.ProactiveMeetingPrep.candidates(c.profile.id, now_ms)
      assert length(candidates) == 2

      cand1 =
        Enum.find(candidates, &(&1["url"] == "https://calendar.google.com/event/prep-recover-1"))

      cand2 =
        Enum.find(candidates, &(&1["url"] == "https://calendar.google.com/event/prep-recover-2"))

      assert is_map(cand1) and is_map(cand2)

      prep_ref1 =
        "meeting_prep:" <>
          Base.encode16(
            :crypto.hash(
              :sha256,
              "#{cand1["sourceId"]}:#{cand1["url"]}:#{cand1["prep_start_ms"]}"
            ),
            case: :lower
          )

      prep_ref2 =
        "meeting_prep:" <>
          Base.encode16(
            :crypto.hash(
              :sha256,
              "#{cand2["sourceId"]}:#{cand2["url"]}:#{cand2["prep_start_ms"]}"
            ),
            case: :lower
          )

      prep_obs1 = cand1["sourceVersion"] || "prep:#{cand1["prep_start_ms"]}"
      prep_obs2 = cand2["sourceVersion"] || "prep:#{cand2["prep_start_ms"]}"
      prep_key1 = MailInteraction.key(cand1["sourceId"], prep_ref1)
      prep_key2 = MailInteraction.key(cand2["sourceId"], prep_ref2)

      # Candidate 1: crash point after reserve (pending direct_home command).
      prep1_cmd = %{
        "action" => "present",
        "automatic" => true,
        "pool" => "prep",
        "assessment" => %{"role" => "act", "reversible" => true, "prep" => true, "signal" => true},
        "key" => prep_key1,
        "request_id" => "check:prep-recover-1",
        "account_id" => cand1["sourceId"],
        "thread_id" => prep_ref1,
        "message_id" => prep_obs1,
        "subject" => cand1["title"],
        "text" => "Design Sync 1 准备材料恢复。",
        "direct_home" => %{
          "content" => [%{"type" => "text", "text" => "Design Sync 1 准备材料恢复。"}],
          "reason" => "Upcoming meeting prep"
        }
      }

      # Candidate 2: crash point after commit (home_message_id written, before mark_checked/fallback).
      assert {:ok, committed_prep2} =
               ConversationServer.mail_interaction(group, c.home, c.user["id"], router, %{
                 "action" => "present",
                 "automatic" => true,
                 "pool" => "prep",
                 "assessment" => %{
                   "role" => "act",
                   "reversible" => true,
                   "prep" => true,
                   "signal" => true
                 },
                 "key" => prep_key2,
                 "request_id" => "check:prep-recover-2",
                 "account_id" => cand2["sourceId"],
                 "thread_id" => prep_ref2,
                 "message_id" => prep_obs2,
                 "subject" => cand2["title"],
                 "text" => "Release Sync 2 补队恢复。",
                 "direct_home" => %{
                   "content" => [%{"type" => "text", "text" => "Release Sync 2 补队恢复。"}],
                   "reason" => "Upcoming meeting prep"
                 }
               })

      assert committed_prep2["generation"] == 1
      assert is_binary(committed_prep2["home_message_id"])

      {:ok, conv} = Conversations.get_group_conversation_record(group, c.home)
      existing = Map.get(conv["metadata"] || %{}, "mail_interactions") || %{}

      assert {:ok, _} =
               ConversationServer.update_group_conversation_metadata_key(
                 group,
                 c.home,
                 "mail_interactions",
                 Map.put(existing, prep_key1, %{
                   "owner_id" => c.user["id"],
                   "account_id" => cand1["sourceId"],
                   "thread_id" => prep_ref1,
                   "message_id" => prep_obs1,
                   "subject" => cand1["title"],
                   "generation" => 1,
                   "state" => "active",
                   "automatic" => true,
                   "pool" => "prep",
                   "assessment" => %{
                     "role" => "act",
                     "reversible" => true,
                     "prep" => true,
                     "signal" => true
                   },
                   "decision" => %{"decision" => "notify", "reason" => "Upcoming meeting prep"},
                   "request_id" => "check:prep-recover-1",
                   "pending" => %{"command" => prep1_cmd}
                 })
               )

      assert fallback_jobs() == []
      assert {:ok, :routed} = ProactiveCheck.consume(c.workspace, c.ctx, c.home, c.profile)

      # Both prep candidates recovered cleanly, marked checked, and queued deduped fallbacks.
      assert CommaWeb.ProactiveMeetingPrep.candidates(c.profile.id, now_ms) == []
      {:ok, conv_after} = Conversations.get_group_conversation_record(group, c.home)
      entries = MailInteraction.entries(conv_after)
      assert entries[prep_key1]["generation"] == 1
      assert is_binary(entries[prep_key1]["home_message_id"])
      assert is_nil(entries[prep_key1]["pending"])
      assert entries[prep_key2]["generation"] == 1
      assert entries[prep_key2]["home_message_id"] == committed_prep2["home_message_id"]

      # Prep is Home-only and must not leak into external IM unread fallback.
      assert fallback_jobs() == []

      # Second consume is an exact no-op (no re-screening or duplicate Home messages).
      assert {:ok, :idle} = ProactiveCheck.consume(c.workspace, c.ctx, c.home, c.profile)
    end

    test "turning automatic notifications off before consume skips reserved direct_home replay and returns :off",
         c do
      group = c.workspace["default_group_id"]
      assert :ok = Accounts.revoke_session(c.user["id"], c.session["id"])
      assert :ok = ProactiveUnreadFallback.ensure_read_baseline(c.workspace)

      url = "https://github.com/AFK-surf/Cue/pull/7725"
      item = insert_pending_item!(c.profile, "github", url, %{"title" => "Disabled off test"})

      ref =
        CommaWeb.ProactiveRoutine.reference(
          item["sourceId"],
          item["url"],
          "",
          nil,
          nil,
          item["sourceVersion"],
          "github"
        )

      key = MailInteraction.key(item["sourceId"], ref["source_ref"])

      pending_cmd = %{
        "action" => "present",
        "automatic" => true,
        "pool" => "reserve",
        "assessment" => %{"role" => "act", "reversible" => false, "cost" => "Blocking release"},
        "key" => key,
        "request_id" => "check:disabled-off-1",
        "account_id" => item["sourceId"],
        "thread_id" => ref["source_ref"],
        "message_id" => ref["observation_id"],
        "subject" => item["title"],
        "text" => "关闭自动消息后不应发送。",
        "direct_home" => %{
          "content" => [%{"type" => "text", "text" => "关闭自动消息后不应发送。"}],
          "reason" => "Should not emit when disabled"
        }
      }

      {:ok, conv} = Conversations.get_group_conversation_record(group, c.home)
      existing = Map.get(conv["metadata"] || %{}, "mail_interactions") || %{}

      assert {:ok, _} =
               ConversationServer.update_group_conversation_metadata_key(
                 group,
                 c.home,
                 "mail_interactions",
                 Map.put(existing, key, %{
                   "owner_id" => c.user["id"],
                   "account_id" => item["sourceId"],
                   "thread_id" => ref["source_ref"],
                   "message_id" => ref["observation_id"],
                   "subject" => item["title"],
                   "generation" => 1,
                   "state" => "active",
                   "automatic" => true,
                   "pool" => "reserve",
                   "assessment" => %{
                     "role" => "act",
                     "reversible" => false,
                     "cost" => "Blocking release"
                   },
                   "decision" => %{"decision" => "notify", "reason" => "Should not emit"},
                   "request_id" => "check:disabled-off-1",
                   "pending" => %{"command" => pending_cmd}
                 })
               )

      assert {:ok, %{"enabled" => false}} =
               ConversationServer.configure_proactive(
                 group,
                 c.home,
                 c.user["id"],
                 false,
                 "disable-auto-off-1"
               )

      {:ok, %{"messages" => msgs_before}} =
        Conversations.list_group_conversation_message_page(group, c.home, limit: 20)

      assert {:ok, :off} = ProactiveCheck.consume(c.workspace, c.ctx, c.home, c.profile)

      {:ok, %{"messages" => msgs_after}} =
        Conversations.list_group_conversation_message_page(group, c.home, limit: 20)

      assert length(msgs_after) == length(msgs_before)
      assert fallback_jobs() == []

      {:ok, conv_after} = Conversations.get_group_conversation_record(group, c.home)
      assert is_map(MailInteraction.raw_entry(conv_after, key)["pending"])
      assert is_nil(Repo.get!(MemberSourceItem, item["id"]).attention["outcome"])
    end
  end

  defp pick_daytime_timezone(now) do
    zones = ~w(
      Pacific/Honolulu
      America/Anchorage
      America/Los_Angeles
      America/Denver
      America/Chicago
      America/New_York
      America/Sao_Paulo
      Europe/London
      Europe/Paris
      Europe/Athens
      Asia/Dubai
      Asia/Karachi
      Asia/Bangkok
      Asia/Shanghai
      Asia/Tokyo
      Australia/Sydney
      Pacific/Auckland
    )

    Enum.find(zones, "Etc/UTC", fn tz ->
      case DateTime.shift_zone(now, tz) do
        {:ok, local} -> local.hour >= 10 and local.hour <= 18
        _ -> false
      end
    end)
  end

  describe "pending Router present" do
    setup c do
      item =
        insert_pending_item!(c.profile, "github", "https://github.com/example/project/pull/42", %{
          "title" => "Review"
        })

      target = reservation(c, item)
      Map.put(target, :snapshot, put_reservation(c, target.key, target.entry))
    end

    defp reservation(c, item, extra \\ %{}) do
      ref = ProactiveCheck.Closure.reference(item)
      key = ProactiveCheck.Closure.item_key(item)

      cmd = %{
        "action" => "present",
        "automatic" => true,
        "key" => key,
        "request_id" =>
          "check:" <>
            Base.encode16(:crypto.hash(:sha256, key <> ref["observation_id"]), case: :lower),
        "account_id" => item["sourceId"],
        "source_url" => item["url"],
        "thread_id" => ref["source_ref"],
        "message_id" => ref["observation_id"],
        "text" => "Review requested"
      }

      now = SystemsClock.system_time(:millisecond)
      {:ok, conv} = Conversations.get_group_conversation_record(c.ctx.group_id, c.home)
      cmd = Map.merge(cmd, extra)
      reserved = MailInteraction.reserve(conv, c.user["id"], cmd, now, now)
      entry = MailInteraction.raw_entry(reserved, key)
      Map.merge(c, %{item: item, cmd: cmd, key: key, entry: entry})
    end

    @tag :router_pending
    test "retry sends the reserved command once without a second judgment", c do
      assert {:ok, :routed} = ProactiveCheck.consume(c.workspace, c.ctx, c.home, c.profile)
      assert [%{"seq" => seq}] = presentations(c)
      assert %{"generation" => 1, "presented_seq" => ^seq} = current_entry(c)
      assert current_entry(c)["pending"] == nil
      assert outcome(c) == "routed"
    end

    @tag :router_pending
    test "retry commits the original sequence after an append without a final commit", c do
      assert {:ok, _} = send_command(c, c.cmd)
      [event] = presentations(c)
      put_reservation(c, c.key, c.entry)
      assert {:ok, :routed} = ProactiveCheck.consume(c.workspace, c.ctx, c.home, c.profile)
      assert current_entry(c)["presented_seq"] == event["seq"]
      assert current_entry(c)["pending"] == nil
      assert presentations(c) == [event]
    end

    @tag :router_pending
    test "a durable Home message precludes a Router wake", c do
      message = append_direct(c)
      assert {:ok, :routed} = ProactiveCheck.consume(c.workspace, c.ctx, c.home, c.profile)
      assert current_entry(c)["home_message_id"] == message["message_id"]
      assert current_entry(c)["pending"] == nil
      assert presentations(c) == []
    end

    defp append_direct(c) do
      assert {:ok, message} =
               ConversationServer.append_group_conversation_agent_message(
                 c.ctx.group_id,
                 c.home,
                 c.ctx.agent_id,
                 %{
                   "client_request_id" => "proactive-direct:" <> c.cmd["request_id"],
                   "metadata" => %{
                     "mail_source" => c.key,
                     "proactive_owner" => c.user["id"],
                     "proactive_direct" => true
                   },
                   "content" => [%{"type" => "text", "text" => "Review requested"}]
                 }
               )

      message
    end

    @tag :router_r1
    test "manual resume claims the existing Home message without a Router wake", c do
      message = append_direct(c)

      assert {:ok, entry} =
               HomeMail.action(c.user, %{}, c.ctx.group_id, %{
                 "action" => "resume",
                 "key" => c.key,
                 "generation" => 1,
                 "request_id" => "resume"
               })

      assert entry["home_message_id"] == message["message_id"]
      assert presentations(c) == []
    end

    @tag :router_r1
    test "both receipts finish one reservation", c do
      assert {:ok, _} = send_command(c, c.cmd)
      [event] = presentations(c)
      message = append_direct(c)
      put_reservation(c, c.key, c.entry)
      assert {:ok, :routed} = ProactiveCheck.consume(c.workspace, c.ctx, c.home, c.profile)
      entry = current_entry(c)
      assert entry["pending"] == nil
      assert entry["presented_seq"] == event["seq"]
      assert entry["home_message_id"] == message["message_id"]
      assert presentations(c) == [event]
    end

    @tag :router_r1
    test "a close can follow completion of the same command after the snapshot", c do
      assert {:ok, _} = send_command(c, c.cmd)
      assert {:ok, :quiet} = resolve_item(c)
      assert outcome(c) == "resolved"
      assert current_entry(c)["state"] == "handled"
      assert [_] = presentations(c)
    end

    @tag :router_r1
    test "retry closes the remaining linked target after the primary closes", c do
      key = MailInteraction.key("src_slack", "other")

      cmd =
        Map.merge(c.cmd, %{
          "key" => key,
          "account_id" => "src_slack",
          "thread_id" => "other",
          "request_id" => "external"
        })

      now = SystemsClock.system_time(:millisecond)
      conv = MailInteraction.reserve(c.snapshot, c.user["id"], cmd, now, now)
      snapshot = put_entries(c, MailInteraction.entries(conv))

      result =
        {:ok, {:settle, "resolved", %{"reason" => "Merged", "continues" => %{"key" => key}}}}

      assert {:error, :mail_operation_pending} =
               ProactiveCheck.route_screened(
                 c.workspace,
                 c.ctx,
                 c.home,
                 c.profile,
                 snapshot,
                 [{c.item, result}],
                 now
               )

      assert current_entry(c)["state"] == "handled"
      assert {:error, _} = ProactiveCheck.consume(c.workspace, c.ctx, c.home, c.profile)
      refute outcome(c) == "resolved"
      assert {:ok, _} = send_command(c, cmd)
      assert {:ok, _} = ProactiveCheck.consume(c.workspace, c.ctx, c.home, c.profile)
      assert current_entry(%{c | key: key})["state"] == "handled"
      assert outcome(c) == "resolved"
    end

    @tag :router_r1
    test "a group member does not inherit another reservation on a failed close", c do
      other =
        insert_pending_item!(
          Repo.reload!(c.profile),
          "slack",
          "https://team.slack.com/archives/C9/p9001",
          %{}
        )

      c = external_pending(c)
      grouped = Map.put(c.item, "members", [c.item, other])
      assert {:error, :mail_operation_pending} = resolve_item(%{c | item: grouped})
      assert outcome(%{c | item: other}) == "resolved"
      assert {:ok, _} = send_command(c, c.cmd)
      assert {:ok, _} = ProactiveCheck.consume(c.workspace, c.ctx, c.home, c.profile)
      assert outcome(c) == "resolved"
      assert outcome(%{c | item: other}) == "resolved"
      assert [_] = presentations(c)
    end

    @tag :router_r1
    test "two pending mail copies produce one wake and no stranded reservation", c do
      {first, second} = copies(c)
      put_entries(c, Map.new([first, second], &{&1.key, &1.entry}))

      assert {:ok, :routed} =
               ProactiveCheck.consume(c.workspace, c.ctx, c.home, Repo.reload!(c.profile))

      assert [_] = presentations(c)
      assert Enum.sort([outcome(first), outcome(second)]) == ["duplicate", "routed"]
      for target <- [first, second], do: assert(current_entry(target)["pending"] == nil)
    end

    @tag :router_r1
    test "a later pending copy with a receipt wins before any replay", c do
      {first, second} = copies(c)
      [_, last] = MemberSourceItems.pending(c.profile.id, 24)
      winner = if first.item["record"].id == last.id, do: first, else: second
      assert {:ok, _} = send_command(c, winner.cmd)
      [event] = presentations(c)
      put_entries(c, Map.new([first, second], &{&1.key, &1.entry}))

      assert {:ok, :routed} =
               ProactiveCheck.consume(c.workspace, c.ctx, c.home, Repo.reload!(c.profile))

      assert presentations(c) == [event]
      assert outcome(winner) == "routed"
      assert Enum.sort([outcome(first), outcome(second)]) == ["duplicate", "routed"]
    end

    @tag :router_r1
    test "a recovered delivery counts when routing a fresh handoff", c do
      {first, second} = copies(c)
      assert {:ok, _} = send_command(c, first.cmd)
      {:ok, conv} = Conversations.get_group_conversation_record(c.ctx.group_id, c.home)

      item =
        Map.merge(second.item, %{
          "decision" => "interrupt",
          "urgency" => "high",
          "role" => "act",
          "assessment" => %{"role" => "act", "link" => "named"}
        })

      screened = [{item, {:ok, {:handoff, item, "Review the offer."}}}]

      assert {:ok, _} =
               ProactiveCheck.route_screened(
                 c.workspace,
                 c.ctx,
                 c.home,
                 Repo.reload!(c.profile),
                 conv,
                 screened,
                 SystemsClock.system_time(:millisecond),
                 1,
                 recovered: [first.item]
               )

      assert outcome(second) == "duplicate"
      assert [_] = presentations(c)
    end

    @tag :router_r1
    test "history lookup covers every indexed reservation beyond the judgment batch", c do
      items =
        insert_pending_items!(
          c.profile,
          "github",
          for(n <- 101..125, do: {"https://github.com/example/project/pull/#{n}", %{}})
        )

      MemberSourceItems.settle(Enum.map(items, & &1["record"]), %{"outcome" => "resolved"})

      entries =
        Map.new(items, fn item ->
          reserved = reservation(c, item)
          {reserved.key, reserved.entry}
        end)

      put_entries(c, entries)
      assert {:ok, _} = ProactiveCheck.consume(c.workspace, c.ctx, c.home, c.profile)
      {:ok, conv} = Conversations.get_group_conversation_record(c.ctx.group_id, c.home)

      assert Enum.count(MailInteraction.entries(conv), fn {_, entry} ->
               entry["state"] == "handled"
             end) == 25

      assert presentations(c) == []
    end

    for position <- [0, 1] do
      @tag :router_r2
      test "mixed reservations deliver once with direct Home at index #{position}", c do
        [a, b] = ordered_copies(c)
        pair = List.update_at([a, b], unquote(position), &direct_reservation/1)
        put_entries(c, Map.new(pair, &{&1.key, &1.entry}))
        assert {:ok, :routed} = consume_copies(c)
        assert [_] = deliveries(c)
        assert Enum.sort([outcome(a), outcome(b)]) == ["duplicate", "routed"]
        for item <- pair, do: assert(current_entry(item)["pending"] == nil)
      end
    end

    @tag :router_r2
    test "a committed Router copy also blocks a pending direct Home delivery", c do
      [first, second] = ordered_copies(c)
      second = direct_reservation(second)
      assert {:ok, _} = send_command(c, first.cmd)
      [sent] = deliveries(c)
      put_entries(c, %{first.key => current_entry(first), second.key => second.entry})
      assert {:ok, _} = consume_copies(c)
      assert deliveries(c) == [sent]
      assert outcome(second) == "duplicate"
      assert current_entry(second)["pending"] == nil
    end

    @tag :router_r2
    test "a Router receipt takes precedence over an earlier pending direct Home copy", c do
      [first, second] = ordered_copies(c)
      first = direct_reservation(first)
      assert {:ok, _} = send_command(c, second.cmd)
      [sent] = deliveries(c)
      put_entries(c, %{first.key => first.entry, second.key => second.entry})
      assert {:ok, :routed} = consume_copies(c)
      assert deliveries(c) == [sent]
      assert outcome(first) == "duplicate"
      assert current_entry(first)["pending"] == nil
    end

    @tag :router_r2
    test "a later direct Home receipt wins over the first Router reservation", c do
      [first, second] = ordered_copies(c)
      second = direct_reservation(second)
      assert {:ok, _} = send_command(c, second.cmd)
      [sent] = deliveries(c)
      put_entries(c, Map.new([first, second], &{&1.key, &1.entry}))
      assert {:ok, :routed} = consume_copies(c)
      assert deliveries(c) == [sent]
      assert outcome(first) == "duplicate"
      assert outcome(second) == "routed"
    end

    @tag :router_r2
    test "an append with a failed commit blocks another copy until the receipt is recovered", c do
      [first, second] = ordered_copies(c)
      put_entries(c, Map.new([first, second], &{&1.key, &1.entry}))
      assert {:error, _} = fail_commit(c, fn -> consume_copies(c) end)
      assert current_entry(first)["pending"]
      assert {:ok, :routed} = consume_copies(c)
      assert [_] = deliveries(c)
      assert outcome(first) == "routed"
      assert outcome(second) == "duplicate"
    end

    @tag :slice2_r1
    test "replaying reserved close advice after mute finishes resolution without a Router wake",
         c do
      put_entries(c, %{})
      assert {:ok, _} = send_command(c, direct_reservation(c).cmd)
      {:ok, conv} = Conversations.get_group_conversation_record(c.ctx.group_id, c.home)

      cmd = %{
        "action" => "close_advice",
        "key" => c.key,
        "generation" => 1,
        "request_id" => "resolved",
        "text" => "Merged",
        "resolution" => %{"kind" => "resolved"}
      }

      now = SystemsClock.system_time(:millisecond)
      reserved = MailInteraction.reserve(conv, c.user["id"], cmd, now, now)
      put_reservation(c, c.key, MailInteraction.raw_entry(reserved, c.key))

      mute_pending(c)

      assert {:ok, _} = send_command(c, cmd)
      entry = current_entry(c)
      assert entry["state"] == "handled"
      assert entry["generation"] == 2
      refute entry["pending"]
      {:ok, messages} = Conversations.list_group_conversation_messages(c.ctx.group_id, c.home)
      refute Enum.any?(messages, &(&1["metadata"]["event_type"] == "mail.close_advice"))
    end

    for action <- ~w(handled close_advice) do
      @tag :pending_close
      test "retry finishes a reserved #{action} after the final write fails", c do
        action = unquote(action)
        put_entries(c, %{})
        cmd = if action == "handled", do: c.cmd, else: direct_reservation(c).cmd
        assert {:ok, _} = send_command(c, cmd)
        {:ok, snapshot} = Conversations.get_group_conversation_record(c.ctx.group_id, c.home)

        assert {:error, :unavailable} =
                 fail_commit(c, fn -> resolve_item(%{c | snapshot: snapshot}) end)

        assert outcome(c) == "retry"

        assert %{"generation" => 2, "pending" => %{"command" => %{"action" => ^action}}} =
                 current_entry(c)

        assert {:ok, _} = consume_copies(c)
        assert_resolved(c)
        entry = current_entry(c)
        assert entry["pending"] == nil
        assert entry["state"] == "handled"
        assert entry["generation"] == 2
        {:ok, messages} = Conversations.list_group_conversation_messages(c.ctx.group_id, c.home)
        assert [_] = Enum.filter(messages, &(&1["metadata"]["event_type"] == "mail." <> action))
      end
    end

    @tag :router_r2
    test "a lost handled reply leaves a verifiable close for retry", c do
      assert {:ok, _} = send_command(c, c.cmd)
      {:ok, snapshot} = Conversations.get_group_conversation_record(c.ctx.group_id, c.home)
      {:ok, actor} = SalixIM.ConversationPlacement.ensure_started(c.ctx.group_id, c.home)

      :ok =
        :sys.install(
          actor,
          {fn
             _,
             {:in, {:"$gen_call", from, {:mail_interaction, _, _, %{"action" => "handled"}}}},
             _ ->
               SystemsRuntime.Server.reply(from, {:error, {:owner_unreachable, "home", :timeout}})
               :done

             state, _, _ ->
               state
           end, nil}
        )

      assert {:error, {:owner_unreachable, _, :timeout}} = resolve_item(%{c | snapshot: snapshot})
      _ = :sys.get_state(actor)
      assert outcome(c) == "retry"
      assert %{"state" => "handled", "generation" => 2} = current_entry(c)
      assert {:ok, _} = consume_copies(c)
      assert outcome(c) == "resolved"
      assert current_entry(c)["generation"] == 2
    end

    @tag :router_r3
    test "direct recovery rejects a wrong request, a different observation or no observation",
         c do
      put_entries(c, %{})
      %{entry: entry, cmd: cmd} = direct_reservation(c)
      legacy = Map.delete(cmd, "message_id")

      for {saved, command} <- [
            {entry, Map.put(legacy, "request_id", "check:wrong")},
            {entry, Map.put(cmd, "message_id", "different")},
            {Map.delete(entry, "message_id"), legacy}
          ] do
        pending =
          saved
          |> Map.put("request_id", command["request_id"])
          |> put_in(["pending", "command"], command)

        put_reservation(c, c.key, pending)
        assert {:error, :mail_source_changed} = send_command(c, command)
        assert current_entry(c)["pending"]["command"] == command
      end

      assert deliveries(c) == []
    end

    @tag :router_r2
    test "a linked pending reservation may close under its own observation", c do
      {a, b} = copies(c)
      snapshot = put_entries(c, Map.new([a, b], &{&1.key, &1.entry}))
      result = {:ok, {:settle, "resolved", %{"continues" => %{"key" => b.key}}}}

      assert {:error, :mail_operation_pending} =
               ProactiveCheck.route_screened(
                 c.workspace,
                 c.ctx,
                 c.home,
                 Repo.reload!(c.profile),
                 snapshot,
                 [{a.item, result}],
                 SystemsClock.system_time(:millisecond)
               )

      assert outcome(a) == "retry"
      assert {:ok, :quiet} = resolve_item(%{b | snapshot: snapshot})
      assert {:ok, _} = consume_copies(c)
      assert outcome(a) == "resolved"
      assert outcome(b) == "resolved"
      assert deliveries(c) == []
    end

    @tag :router_r2
    test "historical lookup binds only the profile and exact source key pair", c do
      MemberSourceItems.settle([c.item["record"]], %{"outcome" => "resolved"})
      id = {__MODULE__, :historical_lookup}
      parent = self()
      digest = c.item["record"].item_key

      :ok =
        :telemetry.attach(
          id,
          [:comma, :repo, :query],
          fn _, _, meta, _ ->
            if self() == parent and digest in (meta.params || []) do
              send(parent, {:lookup, meta.params})
            end
          end,
          nil
        )

      on_exit(fn -> :telemetry.detach(id) end)
      assert {:ok, _} = consume_copies(c)
      assert_received {:lookup, params}
      assert [_, source, ^digest] = params
      assert source == c.item["sourceId"]
    end

    defp ordered_copies(c) do
      {a, b} = copies(c)

      for item <- MemberSourceItems.pending(c.profile.id, 24),
          do: if(item.id == a.item["record"].id, do: a, else: b)
    end

    defp direct_reservation(c) do
      direct = %{
        "content" => [%{"type" => "text", "text" => "Review requested"}],
        "metadata" => %{"proactive_direct" => true},
        "client_request_prefix" => "proactive-direct:",
        "event_type" => "proactive_direct_notified",
        "context_key_prefix" => "proactive-direct-ctx:"
      }

      reservation(c, c.item, %{"direct_home" => direct})
    end

    defp check_item(c, code \\ false) do
      Map.merge(c.item, %{
        "decision" => "interrupt",
        "urgency" => "high",
        "role" => "act",
        "reason" => "Action required",
        "assessment" => %{"role" => "act", "cost" => "Review blocked", "code" => code}
      })
    end

    defp dispose_check(c, item) do
      {:ok, conv} = Conversations.get_group_conversation_record(c.ctx.group_id, c.home)

      ProactiveCheck.Delivery.dispose(
        c.workspace,
        c.ctx,
        c.home,
        c.profile,
        conv,
        item,
        "Review requested again.",
        SystemsClock.system_time(:millisecond),
        :free,
        snapshot_tail_seq: conv["message_tail_seq"] || 0
      )
    end

    defp history(c) do
      {:ok, messages} = Conversations.list_group_conversation_messages(c.ctx.group_id, c.home)
      {messages, fallback_jobs()}
    end

    defp advance_to_b(c, generation) do
      other = Map.put(c.item, "sourceVersion", "observation-b")

      b =
        reservation(c, other, %{"generation" => generation, "direct_home" => c.cmd["direct_home"]})

      assert {:ok, _} = send_command(c, b.cmd)
      current_entry(c)
    end

    defp legacy_history(c) do
      put_entries(c, %{})
      a = direct_reservation(c)

      entry =
        a.entry
        |> Map.delete("pending")
        |> Map.merge(%{"generation" => 101, "request_id" => "before", "message_id" => "before"})

      put_reservation(c, c.key, entry)
      assert {:ok, _} = send_command(c, Map.put(a.cmd, "generation", 101))
      {a, advance_to_b(a, 102)}
    end

    defp stuck_check(c, text \\ "Different review") do
      {a, _} = legacy_history(c)
      direct = Map.put(a.cmd["direct_home"], "content", [%{"type" => "text", "text" => text}])

      pending =
        reservation(c, c.item, %{
          "generation" => 103,
          "direct_home" => direct,
          "assessment" => check_item(c)["assessment"],
          "decision" => "interrupt"
        })

      put_reservation(c, c.key, pending.entry)
      pending
    end

    defp reconcile(c, mode) do
      ConversationServer.reconcile_pending_present(
        {c.ctx.group_id, c.home, c.user["id"], c.ctx.agent_id},
        c.entry,
        mode
      )
    end

    defp mute_pending(c, key \\ "github_repo:example/project") do
      assert {:ok, _} =
               Proactive.act(
                 %{
                   "action" => "scope_rule",
                   "key" => key,
                   "scope_mode" => "muted",
                   "request_id" => "mute"
                 },
                 c.ctx
               )
    end

    defp pending_check(c, path, earlier?) do
      put_entries(c, %{})
      a = if path == :home, do: direct_reservation(c), else: c

      pending =
        if earlier? do
          assert {:ok, _} = send_command(a, a.cmd)
          advance_to_b(a, 1)
          reservation(a, a.item, %{"generation" => 2, "direct_home" => a.cmd["direct_home"]})
        else
          a
        end

      put_reservation(c, pending.key, pending.entry)
      pending
    end

    for path <- [:home, :router], caller <- [:check, :legacy] do
      @tag :mixed_recovery
      test "a #{caller} retry leaves an unsent muted #{path} for a quiet-aware worker", c do
        a = pending_check(c, unquote(path), false)
        mute_pending(a)
        before = history(a)

        request =
          case unquote(caller) do
            :check -> %{internal_check_entry: a.entry, mode: :retry}
            :legacy -> %{internal_pending_present: {a.entry, :retry}}
          end

        assert {:error, :delivery_state_unknown} = send_command(a, request)
        assert current_entry(a) == a.entry
        assert outcome(a) == nil
        assert history(a) == before

        assert {[], [], [], _} = recover_views(a, [check_item(a)])
        assert current_entry(a)["state"] == "quiet"
        refute current_entry(a)["pending"]
        assert outcome(a) == "quiet"
        assert history(a) == before
      end
    end

    for path <- [:home, :router], earlier? <- [false, true] do
      @tag :scope_recovery
      test "a #{path} retry sends only without earlier evidence (earlier #{earlier?})", c do
        a = pending_check(c, unquote(path), unquote(earlier?))
        before = history(a)
        assert {[_], [], [], _} = recover_views(a, [check_item(a)])
        refute current_entry(a)["pending"]

        if unquote(earlier?) do
          assert outcome(a) == "routed_earlier"
          assert history(a) == before
        else
          assert outcome(a) == "routed"
          assert [_] = deliveries(a)
        end
      end

      @tag :scope_recovery
      test "mute respects #{path} evidence from an earlier generation (#{earlier?})", c do
        a = pending_check(c, unquote(path), unquote(earlier?))
        mute_pending(a)
        before = history(a)
        assert {:ok, unquote(earlier?)} = reconcile(a, :probe)
        assert current_entry(a) == a.entry

        if unquote(earlier?) do
          assert {:error, :delivery_state_unknown} =
                   send_command(a, %{internal_pending_present: {a.entry, :retry}})

          assert current_entry(a) == a.entry
          assert {[_], [], [], _} = recover_views(a, [check_item(a)])
          assert outcome(a) == "routed_earlier"
          assert current_entry(a)["covered_by"]["generation"] == 1
        else
          assert {:ok, false} = reconcile(a, :cover_only)
          assert current_entry(a) == a.entry
          assert {[], [], [], _} = recover_views(a, [check_item(a)])
          assert outcome(a) == "quiet"

          assert current_entry(a)["decision"] == %{
                   "decision" => "quiet",
                   "reason" => "scope_rule"
                 }
        end

        refute current_entry(a)["pending"]
        assert history(a) == before
      end

      @tag :scope_recovery
      test "global off preserves #{path} delivery evidence (earlier #{earlier?})", c do
        a = pending_check(c, unquote(path), unquote(earlier?))

        assert {:ok, _} =
                 ConversationServer.configure_proactive(
                   a.ctx.group_id,
                   a.home,
                   a.user["id"],
                   false,
                   "disable-recovery"
                 )

        before = history(a)
        assert {:ok, :off} = consume_copies(a)
        assert current_entry(a) == a.entry

        if unquote(earlier?) do
          assert {:error, {:already_presented, %{"generation" => 1}}} =
                   reconcile(a, :retry_with_quiet)

          refute current_entry(a)["pending"]
        else
          assert {:error, :proactive_disabled} = reconcile(a, :retry_with_quiet)
          assert current_entry(a) == a.entry
        end

        assert history(a) == before
      end

      @tag :scope_recovery
      test "explicit resolution closes a muted #{path} reservation (earlier #{earlier?})", c do
        a = pending_check(c, unquote(path), unquote(earlier?))
        mute_pending(a)
        before = history(a)
        {:ok, conv} = Conversations.get_group_conversation_record(a.ctx.group_id, a.home)
        assert {:ok, :quiet} = resolve_item(%{a | snapshot: conv})
        assert_resolved(a)
        assert_closed_check(a)
        assert history(a) == before
      end
    end

    defp assert_closed_check(a) do
      entry = current_entry(a)
      assert entry["state"] == "handled"
      assert entry["resolution"]["kind"] == "resolved"
      assert entry["generation"] == a.entry["generation"] + 1
      refute entry["pending"]
      refute entry["home_message_id"]
      refute entry["covered_by"]
    end

    for path <- [:home, :router] do
      @tag :scope_recovery
      test "handling a covered #{path} check clears its earlier delivery reference", c do
        a = pending_check(c, unquote(path), true)
        mute_pending(a)
        assert {:error, {:already_presented, _}} = reconcile(a, :retry_with_quiet)
        assert current_entry(a)["covered_by"]["generation"] == 1
        {before, []} = history(a)

        assert {:ok, _} =
                 send_command(a, %{
                   "action" => "handled",
                   "key" => a.key,
                   "request_id" => "resolve-covered",
                   "generation" => a.entry["generation"],
                   "resolution" => %{"kind" => "resolved"}
                 })

        assert_closed_check(a)
        {messages, []} = history(a)
        assert Enum.drop(messages, -1) == before
        event = List.last(messages)
        assert event["metadata"]["event_type"] == "mail.handled"
        refute event["agent_input"]
      end
    end

    for earlier? <- [true, false], close? <- [true, false] do
      @tag :scope_recovery
      test "mute repairs partial Home context (earlier Router #{earlier?}, close #{close?})", c do
        {a, msg} = if unquote(earlier?), do: partial_after_router(c), else: partial_home(c)
        mute_pending(a)
        {before, []} = history(a)

        if unquote(close?) do
          assert {:ok, _} = reconcile(a, %{"kind" => "resolved"})
          assert_closed_check(a)
        else
          assert {[_], [], [], _} = recover_views(a, [check_item(a)])
          assert outcome(a) == unquote(if earlier?, do: "routed_earlier", else: "routed")
        end

        refute current_entry(a)["pending"]
        {messages, jobs} = history(a)

        if unquote(earlier? or close?) do
          assert jobs == []
        else
          assert [job] = jobs
          assert job.args["notify_request_id"] == "direct:" <> msg["message_id"]

          assert :ok =
                   ProactiveUnreadFallback.deliver(job.args,
                     dispatch: fn _, _, _, _ -> flunk("muted fallback") end
                   )
        end

        assert Enum.drop(messages, -1) == before
        assert List.last(messages)["metadata"]["home_message_id"] == msg["message_id"]
      end
    end

    @tag :scope_recovery
    test "quiet copies do not count as sent or suppress each other as duplicates", c do
      {a, b} = copies(c)
      scope = %{"key" => "mail_sender:sales@example.org", "label" => "sales@example.org"}

      a =
        reservation(c, a.item, %{
          "scope" => scope,
          "direct_home" => direct_reservation(a).cmd["direct_home"]
        })

      b = reservation(c, b.item, %{"scope" => scope})
      put_entries(c, %{a.key => a.entry, b.key => b.entry})
      mute_pending(c, scope["key"])
      before = history(c)
      assert {[], [], [], _} = recover_views(c, [check_item(a), check_item(b)])

      for copy <- [a, b] do
        assert outcome(copy) == "quiet"
        assert current_entry(copy)["state"] == "quiet"
        refute current_entry(copy)["pending"]
      end

      assert history(c) == before
    end

    for pool <- ~w(code prep) do
      @tag :scope_recovery
      test "mute still permits a reserved #{pool} retry", c do
        put_entries(c, %{})
        a = reservation(c, c.item, %{"pool" => unquote(pool)})
        put_reservation(a, a.key, a.entry)
        mute_pending(a)
        assert {[_], [], [], _} = recover_views(a, [check_item(a)])
        assert outcome(a) == "routed"
        assert [_] = presentations(a)
      end
    end

    defp append_reserved_home(c) do
      direct = c.cmd["direct_home"]

      assert {:ok, msg} =
               ConversationServer.append_group_conversation_agent_message(
                 c.ctx.group_id,
                 c.home,
                 c.ctx.agent_id,
                 %{
                   "client_request_id" => "proactive-direct:" <> c.cmd["request_id"],
                   "metadata" =>
                     Map.merge(direct["metadata"], %{
                       "mail_source" => c.key,
                       "proactive_owner" => c.user["id"],
                       "proactive_automatic" => true
                     }),
                   "delivery_filter" => %{"participant_ids" => []},
                   "content" => direct["content"]
                 }
               )

      msg
    end

    for stage <- [:probe, :pending, :earlier] do
      @tag :receipt_r2
      test "a failed duplicate close keeps the #{stage} witness eligible for retry", c do
        {a, x} = copies(c)

        if unquote(stage == :probe) do
          legacy_history(a)
        else
          pending = stuck_check(a)

          if unquote(stage == :earlier),
            do: assert({:error, {:already_presented, _}} = reconcile(pending, :retry))
        end

        put_entries(c, %{a.key => current_entry(a), x.key => x.entry})
        before = history(c)

        assert {:error, _} =
                 fail_commit(
                   c,
                   fn -> consume_copies(c) end,
                   unquote(if stage == :pending, do: 2, else: 1)
                 )

        assert current_entry(x)["pending"]
        assert outcome(a) == nil
        assert outcome(x) == nil
        assert {:ok, _} = consume_copies(c)
        assert outcome(x) == "duplicate"
        assert outcome(a) == "routed_earlier"
        assert history(c) == before
      end
    end

    @tag :receipt_r2
    test "a stale duplicate cannot consume the source that proves coverage", c do
      {a, x} = copies(c)
      a = stuck_check(a)
      Repo.update!(Ecto.Changeset.change(x.item["record"], fingerprint: "version-c"))
      before = history(c)
      recover_views(c, [a.item, x.item])
      assert outcome(a) == nil
      assert outcome(x) == nil
      assert history(c) == before
    end

    @tag :receipt_r2
    test "a recovered witness closes a fresh copy before it leaves the pending queue", c do
      {a, x} = copies(c)
      a = stuck_check(a)
      assert {:error, {:already_presented, _}} = reconcile(a, :retry)
      before = history(c)
      assert {_, [], [], _} = recover_views(c, [a.item, x.item])
      assert outcome(x) == "duplicate"
      assert outcome(a) == "routed_earlier"
      assert history(c) == before
    end

    for path <- [:direct, :router] do
      @tag :receipt_r2
      test "a new version finishes a complete current #{path} receipt without replay", c do
        put_entries(c, %{})
        c = if unquote(path) == :direct, do: direct_reservation(c), else: c
        assert {:ok, _} = send_command(c, c.cmd)
        sent = current_entry(c)
        put_reservation(c, c.key, c.entry)
        before = history(c)
        record = Repo.update!(Ecto.Changeset.change(c.item["record"], fingerprint: "version-c"))

        item =
          Map.merge(check_item(c), %{"sourceVersion" => record.fingerprint, "record" => record})

        assert {[], [], [^item], conv} = recover_views(c, [item])
        entry = MailInteraction.raw_entry(conv, c.key)
        assert is_nil(entry["pending"])
        assert entry["presented_seq"] == sent["presented_seq"]
        assert entry["home_message_id"] == sent["home_message_id"]
        assert is_nil(entry["covered_by"])
        assert outcome(c) == nil
        assert history(c) == before
        assert {:ok, :routed} = dispose_check(c, item)
        assert current_entry(c)["message_id"] == "version-c"
      end
    end

    defp partial_after_router(c) do
      put_entries(c, %{})
      direct = direct_reservation(c).cmd["direct_home"]
      assert {:ok, _} = send_command(c, c.cmd)
      advance_to_b(c, 1)
      a = reservation(c, c.item, %{"generation" => 2, "direct_home" => direct})
      put_reservation(c, c.key, a.entry)
      {a, append_reserved_home(a)}
    end

    defp partial_home(c) do
      put_entries(c, %{})
      a = direct_reservation(c)
      put_reservation(c, c.key, a.entry)
      {a, append_reserved_home(a)}
    end

    for kind <- ["resolved", "duplicate"], prior <- [false, true] do
      @tag :receipt_r3
      test "a #{kind} close repairs Home context first (earlier Router #{prior})", c do
        {a, msg} = if unquote(prior), do: partial_after_router(c), else: partial_home(c)
        {before, []} = history(a)
        kind = unquote(kind)
        generation = a.entry["generation"] + 1

        assert {:ok, %{"state" => "handled", "generation" => ^generation}} =
                 reconcile(a, %{"kind" => kind})

        closed = current_entry(a)
        assert closed["resolution"]["kind"] == kind
        assert closed["pending"] == nil
        assert closed["home_message_id"] == nil
        {messages, []} = history(a)
        assert Enum.drop(messages, -1) == before
        assert List.last(messages)["metadata"]["home_message_id"] == msg["message_id"]

        other = Map.put(a.item, "sourceVersion", "observation-c")
        next = reservation(a, other, %{"generation" => generation})
        assert {:ok, _} = send_command(a, next.cmd)
        after_c = history(a)

        assert {:error, {:already_presented, _}} =
                 send_command(a, Map.put(a.cmd, "generation", generation + 1))

        assert history(a) == after_c
      end
    end

    @tag :receipt_r3
    test "a failed context write or close keeps the reservation until both succeed", c do
      {a, msg} = partial_after_router(c)
      before = history(a)
      close = fn -> reconcile(a, %{"kind" => "duplicate"}) end
      assert {:error, :unavailable} = fail_commit(a, close, :context)
      assert current_entry(a) == a.entry
      assert history(a) == before

      assert {:error, :unavailable} = fail_commit(a, close)
      assert current_entry(a) == a.entry
      {messages, []} = history(a)
      assert Enum.drop(messages, -1) == elem(before, 0)
      assert List.last(messages)["metadata"]["home_message_id"] == msg["message_id"]

      assert {:ok, %{"state" => "handled"}} = fail_commit(a, close, :context)
      assert current_entry(a)["pending"] == nil
      assert history(a) == {messages, []}
    end

    @tag :receipt_r3
    test "a close cannot repair a partial Home without the direct command", c do
      append_direct(c)
      before = history(c)
      assert {:error, :delivery_state_unknown} = reconcile(c, %{"kind" => "resolved"})
      assert current_entry(c) == c.entry
      assert history(c) == before
    end

    @tag :receipt_r2
    test "a historical Router receipt cannot mask an incomplete current Home context", c do
      {a, msg} = partial_after_router(c)
      before = history(c)
      assert {:ok, true} = reconcile(a, :probe)
      assert {:ok, false} = reconcile(a, :cover_only)
      assert current_entry(a) == a.entry
      assert history(c) == before
      assert {:ok, _} = consume_copies(c)
      {messages, []} = history(c)
      assert Enum.drop(messages, -1) == elem(before, 0)
      assert List.last(messages)["metadata"]["home_message_id"] == msg["message_id"]
      assert current_entry(a)["covered_by"]["generation"] == 1
      assert current_entry(a)["pending"] == nil
      assert outcome(a) == "routed_earlier"
    end

    @tag :receipt_r2
    test "a failed context repair keeps both the original reservation and the source", c do
      {a, _} = partial_after_router(c)
      before = history(c)
      assert {:error, :unavailable} = fail_commit(a, fn -> reconcile(a, :retry) end, :context)
      assert current_entry(a) == a.entry
      assert outcome(a) == nil
      assert history(c) == before
      assert {:error, {:already_presented, _}} = reconcile(a, :retry)
      assert current_entry(a)["pending"] == nil
    end

    @tag :receipt_r2
    test "a legacy recovery worker leaves historical coverage for a compatible worker", c do
      a = stuck_check(c)
      before = history(c)

      assert {:error, :delivery_state_unknown} =
               send_command(a, %{internal_pending_present: {a.entry, :retry}})

      assert current_entry(a) == a.entry
      assert {:error, {:already_presented, _}} = reconcile(a, :retry)
      assert history(c) == before
    end

    @tag :receipt_r1
    test "a grouped historical check settles only its primary source", c do
      [a, x] =
        insert_pending_items!(Repo.reload!(c.profile), "github", [
          {c.item["url"], %{"title" => "Review"}},
          {c.item["url"] <> "#issuecomment-7", %{"title" => "New comment"}}
        ])

      put_entries(c, %{})
      c = reservation(c, a)
      legacy_history(c)
      item = Map.put(check_item(c), "members", [c.item, x])
      assert {:ok, :quiet} = dispose_check(c, item)
      assert outcome(c) == "routed_earlier"
      assert outcome(%{c | item: x}) == nil
    end

    for path <- [:router, :direct] do
      @tag :receipt_r1
      test "complete #{path} history survives eviction and a generation reset", c do
        put_entries(c, %{})
        first = if unquote(path) == :direct, do: direct_reservation(c), else: c
        assert {:ok, _} = send_command(c, first.cmd)
        put_entries(c, %{})
        before = history(c)
        assert {:ok, :quiet} = dispose_check(c, check_item(c))
        assert outcome(c) == "routed_earlier"
        assert current_entry(c) == nil
        assert history(c) == before
      end
    end

    defp recover_views(c, items) do
      {:ok, conv} = Conversations.get_group_conversation_record(c.ctx.group_id, c.home)

      ProactiveCheck.Delivery.recover_pending_present(
        c.workspace,
        c.ctx,
        c.home,
        c.profile,
        conv,
        items
      )
    end

    @tag :receipt_r1
    test "a newer source can deliver after recovery without replaying or settling the old check",
         c do
      c = stuck_check(c)
      before = history(c)
      record = Repo.update!(Ecto.Changeset.change(c.item["record"], fingerprint: "version-c"))

      item =
        Map.merge(check_item(c), %{"sourceVersion" => record.fingerprint, "record" => record})

      assert {[], [], [^item], conv} = recover_views(c, [item])

      assert %{"generation" => 104, "covered_by" => %{"generation" => 102}} =
               MailInteraction.raw_entry(conv, c.key)

      assert outcome(c) == nil
      assert history(c) == before
      assert {:ok, :routed} = dispose_check(c, item)
      assert current_entry(c)["message_id"] == "version-c"
    end

    @tag :receipt_r1
    test "a newer source never replays an unsent reservation", c do
      item = Map.put(c.item, "sourceVersion", "version-c")
      assert {[], [], [^item], _} = recover_views(c, [item])
      assert current_entry(c) == c.entry
      assert deliveries(c) == []
    end

    for first <- [true, false] do
      @tag :receipt_r1
      test "a historical handoff suppresses another mailbox copy (first #{first})", c do
        {a, x} = copies(c)
        legacy_history(a)
        before = history(c)
        {:ok, conv} = Conversations.get_group_conversation_record(c.ctx.group_id, c.home)
        order = if unquote(first), do: [a, x], else: [x, a]

        screened =
          for copy <- order do
            item = Map.put(check_item(copy), "arrivedAt", a.item["arrivedAt"])
            {item, {:ok, {:handoff, item, "Review requested."}}}
          end

        assert {:ok, :quiet} =
                 ProactiveCheck.route_screened(
                   c.workspace,
                   c.ctx,
                   c.home,
                   Repo.reload!(c.profile),
                   conv,
                   screened,
                   SystemsClock.system_time(:millisecond)
                 )

        assert outcome(a) == "routed_earlier"
        assert outcome(x) == "duplicate"
        assert history(c) == before
      end
    end

    @tag :receipt_r1
    test "a historical observation blocks replay of another mailbox reservation", c do
      {a, x} = copies(c)
      {_, b} = legacy_history(a)
      put_entries(c, %{a.key => b, x.key => x.entry})
      before = history(c)
      recover_views(c, [x.item, a.item])
      assert history(c) == before
      assert outcome(a) == "routed_earlier"
      assert outcome(x) == "duplicate"
      assert current_entry(x)["pending"] == nil
    end

    @tag :receipt_r1
    test "eviction cannot turn a partial Home append into coverage", c do
      append_direct(c)
      put_entries(c, %{})
      assert {:error, :delivery_state_unknown} = dispose_check(c, check_item(c))
      assert outcome(c) == nil
      assert current_entry(c) == nil
    end

    @tag :receipt_r1
    test "a lost coverage reply still blocks a fresh copy on the next pass", c do
      {a, x} = copies(c)
      a = stuck_check(a)
      assert {:error, {:already_presented, _}} = reconcile(a, :retry)
      before = history(c)
      {recovered, [], _, conv} = recover_views(c, [a.item, x.item])
      item = check_item(x)

      assert {:ok, :quiet} =
               ProactiveCheck.route_screened(
                 c.workspace,
                 c.ctx,
                 c.home,
                 Repo.reload!(c.profile),
                 conv,
                 [{item, {:ok, {:handoff, item, "Review requested."}}}],
                 SystemsClock.system_time(:millisecond),
                 3,
                 recovered: recovered
               )

      assert outcome(x) == "duplicate"
      assert history(c) == before
    end

    @tag :receipt_r1
    test "complete Router and Home receipts for one observation settle together", c do
      assert {:ok, _} = send_command(c, c.cmd)
      put_entries(c, %{})
      a = direct_reservation(c)
      # Reproduce a second writer with the same wire identity and a different command.
      cmd =
        a.cmd
        |> Map.update!("request_id", &String.replace_prefix(&1, "check:", ""))
        |> put_in(["direct_home", "client_request_prefix"], "proactive-direct:check:")

      assert {:ok, _} = send_command(c, cmd)
      advance_to_b(a, 1)

      pending =
        reservation(c, c.item, %{"generation" => 2, "direct_home" => a.cmd["direct_home"]})

      put_reservation(c, c.key, pending.entry)
      before = history(c)
      assert {:error, {:already_presented, _}} = reconcile(pending, :retry)
      assert current_entry(c)["pending"] == nil
      assert history(c) == before
    end

    for {action, state} <- [{"handled", "handled"}, {"snooze", "snoozed"}] do
      @tag :receipt_r1
      test "historical recovery lets the owner action #{action} proceed", c do
        c = stuck_check(c)
        before = deliveries(c)

        assert {:ok, %{"generation" => 105, "state" => unquote(state)}} =
                 HomeMail.action(c.user, %{}, c.ctx.group_id, %{
                   "key" => c.key,
                   "generation" => 104,
                   "action" => unquote(action),
                   "request_id" => "owner-action",
                   "run_at" => SystemsClock.system_time(:millisecond) + 300_000
                 })

        assert deliveries(c) == before
        assert fallback_jobs() == []
      end
    end

    @tag :historical_check
    test "a returning observation settles without replacing B or sending another notification",
         c do
      {_, b} = legacy_history(c)
      before = history(c)
      assert {:ok, :quiet} = dispose_check(c, check_item(c))
      assert outcome(c) == "routed_earlier"
      assert current_entry(c) == b
      assert history(c) == before
    end

    @tag :historical_check
    test "an earlier Router event covers the same check across delivery modes", c do
      assert {:ok, _} = send_command(c, c.cmd)
      b = advance_to_b(c, 1)
      before = history(c)
      assert {:ok, :quiet} = dispose_check(c, check_item(c))
      assert outcome(c) == "routed_earlier"
      assert current_entry(c) == b
      assert history(c) == before
    end

    @tag :historical_check
    test "a later copy with complete historical delivery wins the probe before an unsent copy",
         c do
      [unsent, covered] = ordered_copies(c)
      covered = stuck_check(covered)
      put_entries(c, %{unsent.key => unsent.entry, covered.key => covered.entry})
      before = history(c)
      assert {:ok, _} = consume_copies(c)
      assert outcome(covered) == "routed_earlier"
      assert outcome(unsent) == "duplicate"
      assert current_entry(unsent)["pending"] == nil
      assert history(c) == before
    end

    @tag :historical_check
    test "coverage cannot bypass another reservation or clear a changed snapshot", c do
      c = stuck_check(c)
      before = history(c)
      changed = put_in(c.entry, ["changed_at"], c.entry["changed_at"] + 1)
      put_reservation(c, c.key, changed)
      assert {:error, :mail_source_changed} = reconcile(c, :retry)
      assert {:error, :mail_operation_pending} = send_command(c, Map.delete(c.cmd, "direct_home"))
      assert current_entry(c) == changed
      assert history(c) == before
    end

    @tag :historical_check
    test "a failed coverage commit leaves the reservation and source available for retry", c do
      c = stuck_check(c)
      before = history(c)
      assert {:error, :unavailable} = fail_commit(c, fn -> reconcile(c, :retry) end)
      assert current_entry(c) == c.entry
      assert outcome(c) == nil
      assert {:ok, _} = consume_copies(c)
      assert outcome(c) == "routed_earlier"
      assert history(c) == before
    end

    @tag :historical_check
    test "a context for a different observation cannot prove coverage", c do
      c = stuck_check(c)
      before = history(c)

      changed =
        c.entry
        |> Map.put("message_id", "another")
        |> put_in(["pending", "command", "message_id"], "another")

      put_reservation(c, c.key, changed)

      for mode <- [:probe, :retry, %{"kind" => "duplicate"}] do
        assert {:error, :delivery_state_unknown} = reconcile(%{c | entry: changed}, mode)
      end

      assert current_entry(c) == changed
      assert history(c) == before
    end

    for code <- [true, false] do
      @tag :historical_check
      test "direct delivery freezes its generation and recognizes its context (code #{code})",
           c do
        put_entries(c, %{})
        item = check_item(c, unquote(code))
        assert {:ok, :routed} = dispose_check(c, item)
        assert [message] = deliveries(c)
        prefix = if unquote(code), do: "proactive-code:", else: "proactive-direct:"
        assert message["client_request_id"] == prefix <> c.cmd["request_id"]
        assert message["metadata"]["generation"] == 1
        b = advance_to_b(c, 1)
        before = history(c)
        Repo.update!(Ecto.Changeset.change(Repo.reload!(c.item["record"]), attention: nil))
        assert {:ok, :quiet} = dispose_check(c, item)
        assert outcome(c) == "routed_earlier"
        assert current_entry(c) == b
        assert history(c) == before
      end
    end

    for text <- ["Different review", "Review requested"] do
      @tag :historical_check
      test "a stuck legacy reservation settles from complete history with #{text}", c do
        c = stuck_check(c, unquote(text))
        before = history(c)
        assert {:ok, true} = reconcile(c, :probe)
        assert current_entry(c) == c.entry
        assert {:ok, _} = consume_copies(c)
        assert outcome(c) == "routed_earlier"
        entry = current_entry(c)
        assert %{"generation" => 104, "covered_by" => %{"generation" => 102}} = entry

        assert Map.take(entry, ~w(request_id last_command assessment)) ==
                 Map.take(c.entry, ~w(request_id last_command assessment))

        assert entry["assessment"]["cost"] == "Review blocked"

        for field <- ~w(pending home_message_id presented_seq advised_text),
            do: assert(is_nil(entry[field]))

        refute Map.has_key?(MailInteraction.public(entry), "covered_by")
        assert {:error, :mail_source_changed} = reconcile(c, :retry)
        assert history(c) == before
      end
    end

    @tag :historical_check
    test "a lost coverage reply settles on the next check and leaves a new version deliverable",
         c do
      c = stuck_check(c)
      before = history(c)
      assert {:error, {:already_presented, _}} = reconcile(c, :retry)
      assert {:error, {:already_presented, _}} = send_command(c, c.cmd)
      assert outcome(c) == nil
      assert {:ok, _} = consume_copies(c)
      assert outcome(c) == "routed_earlier"
      assert history(c) == before

      record =
        Repo.update!(
          Ecto.Changeset.change(Repo.reload!(c.item["record"]),
            fingerprint: "observation-c",
            attention: nil
          )
        )

      assert {:ok, :quiet} = dispose_check(c, check_item(c))
      assert outcome(c) == nil

      item =
        Map.merge(check_item(c), %{"sourceVersion" => record.fingerprint, "record" => record})

      assert {:ok, :routed} = dispose_check(c, item)
      assert %{"generation" => 105, "message_id" => "observation-c"} = current_entry(c)
      assert current_entry(c)["covered_by"] == nil
      assert length(deliveries(c)) == 3
    end

    for kind <- ["resolved", "duplicate"] do
      @tag :historical_check
      test "a #{kind} close cancels a covered pending check", c do
        c = stuck_check(c)
        before = history(c)

        assert {:ok, %{"state" => "handled", "generation" => 105}} =
                 reconcile(c, %{"kind" => unquote(kind)})

        assert current_entry(c)["pending"] == nil
        assert current_entry(c)["home_message_id"] == nil
        assert history(c) == before
      end
    end

    for generation <- [nil, 1] do
      @tag :historical_check
      test "a Home append before context requires the original fingerprint (generation #{inspect(generation)})",
           c do
        put_entries(c, %{})
        original = direct_reservation(c)
        direct = original.cmd["direct_home"]

        direct =
          if unquote(generation) == 1,
            do: put_in(direct, ["metadata", "generation"], 1),
            else: direct

        c = reservation(c, c.item, %{"direct_home" => direct})
        put_reservation(c, c.key, c.entry)

        msg = append_reserved_home(c)

        changed =
          put_in(c.entry, ["pending", "command", "direct_home", "content"], [
            %{"type" => "text", "text" => "Changed"}
          ])

        put_reservation(c, c.key, changed)

        for mode <- [:probe, :retry, %{"kind" => "resolved"}] do
          assert {:error, :delivery_state_unknown} = reconcile(%{c | entry: changed}, mode)
        end

        assert current_entry(c) == changed
        put_reservation(c, c.key, c.entry)
        assert {:ok, _} = reconcile(c, :retry)
        assert current_entry(c)["home_message_id"] == msg["message_id"]
        assert current_entry(c)["pending"] == nil
        {messages, _} = history(c)
        assert [_, _] = messages
        assert length(deliveries(c)) == 1
        assert List.last(messages)["metadata"]["home_message_id"] == msg["message_id"]
        put_reservation(c, c.key, c.entry)
        assert {:ok, _} = reconcile(c, :retry)
        assert {^messages, _} = history(c)
      end
    end

    defp deliveries(c) do
      {:ok, messages} = Conversations.list_group_conversation_messages(c.ctx.group_id, c.home)

      Enum.filter(
        messages,
        &(&1["metadata"]["event_type"] == "mail.present" or
            (&1["metadata"]["proactive_direct"] == true and &1["actor_type"] == "agent"))
      )
    end

    defp consume_copies(c),
      do: ProactiveCheck.consume(c.workspace, c.ctx, c.home, Repo.reload!(c.profile))

    # Forward the owner's calls unchanged except for the first final write after append.
    defp fail_commit(c, run, failure \\ 1) do
      {:ok, actor} = SalixIM.ConversationPlacement.ensure_started(c.ctx.group_id, c.home)
      store = :sys.get_state(actor).store_pid
      proxy = SystemsRuntime.Proc.spawn_link(fn -> forward_store(store, failure) end)
      :sys.replace_state(actor, &%{&1 | store_pid: proxy})

      try do
        run.()
      after
        :sys.replace_state(actor, &%{&1 | store_pid: store})
        SystemsRuntime.Proc.send(proxy, :stop)
      end
    end

    defp forward_store(store, failure) do
      receive do
        :stop ->
          :ok

        {:"$gen_call", _, {:update, _}} = request when failure == 2 ->
          SystemsRuntime.Proc.send(store, request)
          forward_store(store, 1)

        {:"$gen_call", from, {:update, _}} when failure == 1 ->
          SystemsRuntime.Server.reply(from, {:error, :unavailable})
          forward_store(store, nil)

        {:"$gen_call", from, {:append_message, %{"actor_type" => "system"}, _}}
        when failure == :context ->
          SystemsRuntime.Server.reply(from, {:error, :unavailable})
          forward_store(store, nil)

        request ->
          SystemsRuntime.Proc.send(store, request)
          forward_store(store, failure)
      end
    end

    defp copies(c) do
      MemberSourceItems.settle([c.item["record"]], %{"outcome" => "quiet"})

      attrs = %{
        "title" => "Offer",
        "facts" => %{"sender" => "sales@example.org"},
        "context" => %{"text" => "body: Review contract before Friday"}
      }

      first =
        insert_pending_item!(
          Repo.reload!(c.profile),
          "gmail",
          "https://mail.google.com/mail/#inbox/1",
          attrs
        )

      second =
        insert_pending_item!(
          Repo.reload!(c.profile),
          "outlook",
          "https://outlook.office.com/mail/id/2",
          attrs
        )

      {reservation(c, first), reservation(c, second)}
    end

    @tag :router_pending
    test "resolution cancels an unsent reservation and permits the next observation", c do
      assert {:ok, :quiet} = resolve_item(c)
      assert outcome(c) == "resolved"
      entry = current_entry(c)
      assert entry["pending"] == nil
      assert entry["state"] == "handled"
      assert presentations(c) == []

      assert {:ok, _} =
               send_command(
                 c,
                 Map.merge(c.cmd, %{
                   "request_id" => "check:next",
                   "generation" => entry["generation"],
                   "message_id" => "next"
                 })
               )

      assert [_] = presentations(c)
    end

    @tag :router_pending
    test "a retry also reconciles a previously resolved source outside the pending queue", c do
      MemberSourceItems.settle([c.item["record"]], %{"outcome" => "resolved"})
      assert {:ok, _} = ProactiveCheck.consume(c.workspace, c.ctx, c.home, c.profile)
      assert current_entry(c)["pending"] == nil
      assert current_entry(c)["state"] == "handled"
      assert outcome(c) == "resolved"
      assert presentations(c) == []
    end

    @tag :router_pending
    test "a conflicting pending command keeps the source recoverable", c do
      c = external_pending(c)
      assert {:error, :mail_operation_pending} = resolve_item(c)
      assert outcome(c) == "retry"
      assert current_entry(c) == c.entry
      assert presentations(c) == []

      assert {:ok, _} = send_command(c, c.cmd)
      assert {:ok, _} = consume_copies(c)
      assert_resolved(c)
      assert current_entry(c)["state"] == "handled"
      assert [_] = presentations(c)
    end

    defp external_pending(c) do
      put_entries(c, %{})
      target = reservation(c, c.item, %{"request_id" => "external"})
      %{target | snapshot: put_reservation(c, target.key, target.entry)}
    end

    @tag :router_pending
    test "a command replaced after screening is left alone", c do
      put_entries(c, %{})
      other = reservation(c, c.item, %{"request_id" => "external", "message_id" => "other"})
      put_reservation(c, c.key, other.entry)
      assert {:ok, :quiet} = resolve_item(c)
      assert_resolved(c)
      assert current_entry(c) == other.entry
      assert {:ok, _} = consume_copies(c)
      assert current_entry(c) == other.entry
      assert presentations(c) == []
    end

    @tag :router_pending
    test "resolution retains a committed Router receipt without sending again", c do
      assert {:ok, _} = send_command(c, c.cmd)
      [event] = presentations(c)
      put_reservation(c, c.key, c.entry)
      assert {:ok, :quiet} = resolve_item(c)
      assert outcome(c) == "resolved"
      assert current_entry(c)["presented_seq"] == event["seq"]
      assert current_entry(c)["state"] == "handled"
      assert current_entry(c)["pending"] == nil
      assert presentations(c) == [event]
    end

    @tag :router_pending
    test "a stale resolution leaves a newer active generation unchanged", c do
      assert {:ok, _} = send_command(c, c.cmd)
      newer = advance_generation(c)
      assert {:ok, :quiet} = resolve_item(c)
      assert current_entry(c) == newer
      assert_resolved(c)
    end

    @tag :router_pending
    test "resolution skips a Home entry evicted after screening", c do
      put_entries(c, %{})
      assert {:ok, :quiet} = resolve_item(c)
      assert_resolved(c)
      assert current_entry(c) == nil
      assert presentations(c) == []
    end

    for state <- [:evicted, :advanced] do
      @tag :router_pending
      test "recovery retires a persisted close after the entry is #{state}", c do
        assert {:ok, _} = send_command(c, c.cmd)
        entry = current_entry(c)

        target = %{
          "key" => c.key,
          "generation" => entry["generation"],
          "command" => MailInteraction.command_witness(entry),
          "cancel" => false
        }

        MemberSourceItems.settle([c.item["record"]], %{
          "outcome" => "retry",
          "decision" => "resolved",
          "close_targets" => [target]
        })

        if unquote(state) == :evicted, do: put_entries(c, %{}), else: advance_generation(c)
        before = current_entry(c)
        events = presentations(c)
        assert outcome(c) == "retry"
        assert {:ok, _} = consume_copies(c)
        assert_resolved(c)
        assert current_entry(c) == before
        assert presentations(c) == events
      end
    end

    @tag :router_pending
    test "an evicted primary does not block closing the linked active matter", c do
      key = MailInteraction.key("src_slack", "other")
      cmd = Map.merge(c.cmd, %{"key" => key, "account_id" => "src_slack", "thread_id" => "other"})
      assert {:ok, _} = send_command(c, cmd)
      {:ok, snapshot} = Conversations.get_group_conversation_record(c.ctx.group_id, c.home)
      put_entries(c, Map.delete(MailInteraction.entries(snapshot), c.key))

      assert {:ok, :quiet} =
               resolve_item(%{c | snapshot: snapshot}, %{"continues" => %{"key" => key}})

      assert current_entry(c) == nil
      assert current_entry(%{c | key: key})["state"] == "handled"
      assert_resolved(c)
    end

    defp assert_resolved(c) do
      attention = Repo.get!(MemberSourceItem, c.item["id"]).attention
      assert attention["outcome"] == "resolved"
      refute Map.has_key?(attention, "close_targets")
    end

    defp advance_generation(c) do
      assert {:ok, _} =
               send_command(
                 c,
                 Map.merge(c.cmd, %{
                   "generation" => 1,
                   "request_id" => "check:new",
                   "message_id" => "new"
                 })
               )

      newer = current_entry(c)
      assert newer["generation"] == 2
      newer
    end

    defp put_reservation(c, key, entry), do: put_entries(c, %{key => entry})

    defp put_entries(c, entries) do
      {:ok, _} =
        ConversationServer.update_group_conversation_metadata_key(
          c.ctx.group_id,
          c.home,
          "mail_interactions",
          entries
        )

      {:ok, conv} = Conversations.get_group_conversation_record(c.ctx.group_id, c.home)
      conv
    end

    defp send_command(c, cmd),
      do:
        ConversationServer.mail_interaction(
          c.ctx.group_id,
          c.home,
          c.user["id"],
          c.ctx.agent_id,
          cmd
        )

    defp current_entry(c) do
      {:ok, conv} = Conversations.get_group_conversation_record(c.ctx.group_id, c.home)
      MailInteraction.raw_entry(conv, c.key)
    end

    defp presentations(c) do
      {:ok, messages} = Conversations.list_group_conversation_messages(c.ctx.group_id, c.home)
      Enum.filter(messages, &(get_in(&1, ["metadata", "event_type"]) == "mail.present"))
    end

    defp resolve_item(c, extra \\ %{}) do
      result = {:ok, {:settle, "resolved", Map.put(extra, "reason", "Merged")}}

      ProactiveCheck.route_screened(
        c.workspace,
        c.ctx,
        c.home,
        c.profile,
        c.snapshot,
        [{c.item, result}],
        SystemsClock.system_time(:millisecond)
      )
    end

    defp outcome(c), do: (Repo.get!(MemberSourceItem, c.item["id"]).attention || %{})["outcome"]
  end

  describe "concurrency serialization and non-regressive deferral" do
    test "a pending mail leaves the retry queue only after another copy commits", c do
      group = c.workspace["default_group_id"]

      attrs = %{
        "title" => "Quarterly renewal notice",
        "facts" => %{"sender" => "billing@a.test"},
        "context" => %{"text" => "body: Renew contract A"},
        "decision" => "interrupt",
        "urgency" => "high",
        "role" => "act",
        "reason" => "Renewal required",
        "assessment" => %{"role" => "act", "link" => "named", "reversible" => true}
      }

      first =
        insert_pending_item!(c.profile, "gmail", "https://mail.google.com/mail/#inbox/1", attrs)

      [second, third, later] =
        insert_pending_items!(
          Repo.reload!(c.profile),
          "outlook",
          for(n <- 2..4, do: {"https://outlook.office.com/mail/id/#{n}", attrs})
        )

      pending = fn item ->
        key = CommaWeb.ProactiveCheck.Closure.item_key(item)
        ref = CommaWeb.ProactiveCheck.Closure.reference(item)

        {key,
         %{
           "owner_id" => c.profile.user_id,
           "key" => key,
           "account_id" => item["sourceId"],
           "source_ref" => ref["source_ref"],
           "message_id" => ref["observation_id"],
           "generation" => 1,
           "state" => "presented",
           "pending" => %{"command" => %{"action" => "present", "request_id" => "other-req"}}
         }}
      end

      set_entries = fn entries ->
        {:ok, _} =
          ConversationServer.update_group_conversation_metadata_key(
            group,
            c.home,
            "mail_interactions",
            entries
          )
      end

      route = fn items ->
        {:ok, conv} = Conversations.get_group_conversation_record(group, c.home)

        screened =
          for item <- items, do: {item, {:ok, {:handoff, item, "Renew contract A."}}}

        ProactiveCheck.route_screened(
          c.workspace,
          c.ctx,
          c.home,
          Repo.reload!(c.profile),
          conv,
          screened,
          SystemsClock.system_time(:millisecond),
          1
        )
      end

      set_entries.(Map.new([first, second], pending))
      assert {:error, :mail_operation_pending} = route.([first, second])
      assert is_nil(Repo.reload!(first["record"]).attention)
      assert is_nil(Repo.reload!(second["record"]).attention)

      set_entries.(Map.new([first], pending))
      assert {:ok, :routed} = route.([first, second, third])
      assert Repo.reload!(second["record"]).attention["outcome"] == "routed"
      winner = CommaWeb.ProactiveCheck.Closure.item_key(second)

      for item <- [first, third] do
        assert %{"outcome" => "duplicate", "of" => ^winner} =
                 Repo.reload!(item["record"]).attention
      end

      assert {:ok, :quiet} = route.([second, later])

      assert %{"outcome" => "duplicate", "of" => ^winner} =
               Repo.reload!(later["record"]).attention

      assert [] == MemberSourceItems.pending(c.profile.id, 10)

      key = CommaWeb.ProactiveCheck.Closure.item_key(first)
      {:ok, latest} = Conversations.get_group_conversation_record(group, c.home)
      set_entries.(Map.delete(MailInteraction.entries(latest), key))
      assert {:ok, :withdrawn} = route.([first])
      {:ok, after_retry} = Conversations.get_group_conversation_record(group, c.home)
      refute Map.has_key?(MailInteraction.entries(after_retry), key)
    end

    test "two fresh executing jobs serialize without mutual livelock, enforce token-scoped release, and allow expired lease takeover",
         c do
      now_dt = SystemsClock.utc_now()
      now_ms = DateTime.to_unix(now_dt, :millisecond)

      regular_job =
        Repo.insert!(%Oban.Job{
          queue: "comma_external",
          worker: "CommaWeb.ProactiveCheck",
          state: "executing",
          args: %{"profile_id" => c.profile.id},
          meta: %{},
          attempted_at: now_dt,
          scheduled_at: now_dt,
          attempt: 1,
          max_attempts: 3
        })

      wakeup_job =
        Repo.insert!(%Oban.Job{
          queue: "comma_external",
          worker: "CommaWeb.ProactiveCheck",
          state: "executing",
          args: %{"profile_id" => c.profile.id, "wakeup" => true},
          meta: %{},
          attempted_at: now_dt,
          scheduled_at: now_dt,
          attempt: 1,
          max_attempts: 3
        })

      # Both rows stay `executing` with empty meta (simultaneous fetch race):
      # A sees B as uninitialized/legacy and yields while stamping `0` and incrementing
      # `proactive_lock_snoozes`; B then sees A's explicit `0` and claims the lock.
      assert :busy = ProactiveCheck.claim_profile_execution(regular_job, c.profile.id)

      reloaded_regular = Repo.get!(Oban.Job, regular_job.id)
      assert reloaded_regular.meta["proactive_lock_until_ms"] == 0
      assert reloaded_regular.meta["proactive_lock_snoozes"] == 1

      assert {:ok, token_b, 0} = ProactiveCheck.claim_profile_execution(wakeup_job, c.profile.id)
      assert is_binary(token_b)

      reloaded_wakeup = Repo.get!(Oban.Job, wakeup_job.id)
      assert reloaded_wakeup.meta["proactive_lock_until_ms"] > now_ms
      assert reloaded_wakeup.meta["proactive_lock_token"] == token_b

      # While B holds the active lease, A's next attempt snoozes and increments snooze count.
      regular_attempt_2 =
        Repo.update!(Ecto.Changeset.change(reloaded_regular, attempt: 2, max_attempts: 4))

      assert {:snooze, 5} = ProactiveCheck.perform(regular_attempt_2)
      assert Repo.get!(Oban.Job, regular_job.id).meta["proactive_lock_snoozes"] == 2

      # Stale attempt or wrong token cannot release B's active lease.
      assert :ok = ProactiveCheck.release_profile_execution(wakeup_job.id, 99, token_b)
      assert :ok = ProactiveCheck.release_profile_execution(wakeup_job.id, 1, "wrong-token")
      assert Repo.get!(Oban.Job, wakeup_job.id).meta["proactive_lock_until_ms"] > now_ms

      # Releasing with matching {job_id, attempt, token} clears the lease so A runs.
      assert :ok = ProactiveCheck.release_profile_execution(wakeup_job.id, 1, token_b)
      assert Repo.get!(Oban.Job, wakeup_job.id).meta["proactive_lock_until_ms"] == 0

      regular_attempt_3 =
        Repo.update!(
          Ecto.Changeset.change(Repo.get!(Oban.Job, regular_job.id), attempt: 3, max_attempts: 5)
        )

      assert :ok = ProactiveCheck.perform(regular_attempt_3)
      assert Repo.get!(Oban.Job, regular_job.id).meta["proactive_lock_until_ms"] == 0

      # An expired positive lease (crashed pod) yields to a fresh competitor.
      stale_holder =
        Repo.update!(
          Ecto.Changeset.change(Repo.get!(Oban.Job, wakeup_job.id),
            meta: %{"proactive_lock_until_ms" => now_ms - 1_000}
          )
        )

      assert {:ok, token_takeover, 2} =
               ProactiveCheck.claim_profile_execution(
                 Repo.get!(Oban.Job, regular_job.id),
                 c.profile.id
               )

      assert is_binary(token_takeover)
      assert :ok = ProactiveCheck.release_profile_execution(regular_job.id, 3, token_takeover)

      # A cancelled or missing executing row fails claim instead of entering business logic.
      cancelled_job =
        Repo.update!(Ecto.Changeset.change(stale_holder, state: "cancelled"))

      assert {:cancel, :execution_claim_lost} =
               ProactiveCheck.perform(%{cancelled_job | state: "executing"})

      assert {:cancel, :execution_claim_lost} =
               ProactiveCheck.perform(%Oban.Job{
                 id: nil,
                 state: "executing",
                 attempt: 1,
                 args: %{"profile_id" => c.profile.id},
                 meta: %{}
               })

      Repo.delete!(regular_job)
      Repo.delete!(cancelled_job)
    end

    test "lock contention snoozes do not consume provider retry allowance or inflate Oban backoff" do
      # After 6 lock-contention snoozes, the first real attempt is still effective attempt 1.
      eff = ProactiveCheck.effective_attempt(7, 6)
      assert eff == 1

      assert {:snooze, _seconds} =
               ProactiveCheck.job_error_disposition({:model_error, "transport_error"}, eff)

      # After 16 lock-contention snoozes (attempt 17, max_attempts 19), backoff stays in
      # attempt-1 range (~15-30s) instead of jumping to 2^17 (~36h).
      contended_job = %Oban.Job{
        attempt: 17,
        max_attempts: 19,
        meta: %{"proactive_lock_snoozes" => 16}
      }

      assert ProactiveCheck.backoff(contended_job) <= 60
    end

    test "schedule_wakeup/2 preserves due wakeups on nil, never pushes earlier wakeups later, and still pulls later wakeups earlier",
         c do
      now_dt = SystemsClock.utc_now()
      now_ms = DateTime.to_unix(now_dt, :millisecond)
      early_at = DateTime.add(now_dt, 5, :second)

      due_wakeup =
        Repo.insert!(%Oban.Job{
          queue: "comma_external",
          worker: "CommaWeb.ProactiveCheck",
          state: "scheduled",
          args: %{"profile_id" => c.profile.id, "wakeup" => true},
          scheduled_at: early_at,
          attempt: 0,
          max_attempts: 3
        })

      # 1) next_wakeup_at == nil preserves the scheduled wakeup.
      assert :ok = ProactiveCheck.schedule_wakeup(c.profile.id, now_ms)
      assert Repo.get!(Oban.Job, due_wakeup.id).scheduled_at == early_at

      # 2) A later future candidate (+3600s) MUST NOT push the earlier (+5s) wakeup forward.
      later_item =
        insert_pending_item!(
          c.profile,
          "gmail",
          "https://mail.google.com/mail/#inbox/wake-late",
          %{
            "title" => "Later deferred item"
          }
        )

      :ok =
        MemberSourceItems.settle([later_item["record"]], %{
          "outcome" => "deferred",
          "at" => now_ms,
          "next_at" => now_ms + 3_600_000,
          "rechecks" => 1
        })

      assert :ok = ProactiveCheck.schedule_wakeup(c.profile.id, now_ms)
      assert Repo.get!(Oban.Job, due_wakeup.id).scheduled_at == early_at

      # 3) Conversely, when the existing wakeup is late (+3600s) and a nearer candidate (+300s)
      # arrives, schedule_wakeup pulls the existing scheduled wakeup earlier.
      late_at = DateTime.add(now_dt, 3_600, :second)
      Repo.update!(Ecto.Changeset.change(due_wakeup, scheduled_at: late_at))

      :ok =
        MemberSourceItems.settle([later_item["record"]], %{
          "outcome" => "deferred",
          "at" => now_ms,
          "next_at" => now_ms + 300_000,
          "rechecks" => 1
        })

      assert :ok = ProactiveCheck.schedule_wakeup(c.profile.id, now_ms)
      pulled_at = Repo.get!(Oban.Job, due_wakeup.id).scheduled_at
      assert DateTime.compare(pulled_at, late_at) == :lt
      assert DateTime.diff(pulled_at, now_dt, :second) in 300..305
    end

    test "late deferral on a budget-closed race never overwrites an already routed or resolved item",
         c do
      group = c.workspace["default_group_id"]
      now_ms = SystemsClock.system_time(:millisecond)
      {:ok, _hist, snap_seq} = ProactiveDirectHome.snapshot_history(group, c.home)
      {:ok, conv_before} = Conversations.get_group_conversation_record(group, c.home)

      item =
        insert_pending_item!(
          c.profile,
          "gmail",
          "https://mail.google.com/mail/#inbox/1a273cd399a1f082",
          %{
            "title" => "[ALERT - Error] [P2][PROD] DeepSeek low balance",
            "excerpt" => "DeepSeek balance 994.8 CNY",
            "relationship" => "awaiting_your_reply",
            "decision" => "interrupt",
            "urgency" => "high",
            "role" => "act",
            "reason" => "Balance below 1000 CNY",
            "facts" => %{"sender" => "Google Cloud Alerting <developer@cue.surf>"},
            "assessment" => %{
              "role" => "act",
              "link" => "portrait",
              "cost" => "Platform models stop",
              "reversible" => true
            }
          }
        )

      # Winner delivers the alert directly to Home and marks the item routed.
      assert {:ok, :routed} =
               ProactiveCheck.route_screened(
                 c.workspace,
                 c.ctx,
                 c.home,
                 c.profile,
                 conv_before,
                 [{item, {:ok, {:handoff, item, "DeepSeek balance is 994.8 CNY."}}}],
                 now_ms,
                 3,
                 snapshot_tail_seq: snap_seq
               )

      assert Repo.get!(MemberSourceItem, item["id"]).attention["outcome"] == "routed"

      # A stale second runner finishing 1.5s later sees the refreshed Home conversation
      # (where ordinary spacing is now closed AND the item is already routed) and must
      # neither duplicate the message nor overwrite `routed` back to `deferred`.
      assert {:ok, :quiet} =
               ProactiveCheck.route_screened(
                 c.workspace,
                 c.ctx,
                 c.home,
                 c.profile,
                 conv_before,
                 [{item, {:ok, {:handoff, item, "DeepSeek balance is 994.8 CNY."}}}],
                 now_ms + 1_500,
                 3,
                 snapshot_tail_seq: snap_seq
               )

      reloaded = Repo.get!(MemberSourceItem, item["id"])
      assert reloaded.attention["outcome"] == "routed"

      # If an item with tracked due_at is concurrently resolved via clear_due_by_url
      # while ordinary budget is closed, late defer_handoff skips settlement and preserves
      # `resolved` (and late unclear/retry never overwrites it either).
      item2 =
        insert_pending_item!(
          c.profile,
          "gmail",
          "https://mail.google.com/mail/#inbox/1a273cd999999999",
          %{
            "title" => "Another alert",
            "excerpt" => "Needs attention",
            "relationship" => "awaiting_your_reply",
            "decision" => "interrupt",
            "urgency" => "high",
            "role" => "act",
            "reason" => "Action needed",
            "assessment" => %{
              "role" => "act",
              "link" => "portrait",
              "cost" => "Degraded",
              "reversible" => true
            }
          }
        )

      :ok =
        MemberSourceItems.settle([item2["record"]], %{
          "outcome" => "quiet",
          "at" => now_ms,
          "due_at" => now_ms + 3_600_000
        })

      assert 1 ==
               MemberSourceItems.clear_due_by_url(
                 c.profile.id,
                 item2["url"],
                 DateTime.from_unix!(now_ms + 1_000, :millisecond)
               )

      assert {:ok, :withdrawn} =
               ProactiveCheck.route_screened(
                 c.workspace,
                 c.ctx,
                 c.home,
                 c.profile,
                 conv_before,
                 [{item2, {:ok, {:handoff, item2, "Another alert."}}}],
                 now_ms + 2_000,
                 3,
                 snapshot_tail_seq: snap_seq
               )

      assert Repo.get!(MemberSourceItem, item2["id"]).attention["outcome"] == "resolved"

      assert {:ok, :quiet} =
               ProactiveCheck.route_screened(
                 c.workspace,
                 c.ctx,
                 c.home,
                 c.profile,
                 conv_before,
                 [{item2, {:ok, :unclear}}],
                 now_ms + 2_500,
                 3,
                 snapshot_tail_seq: snap_seq
               )

      assert Repo.get!(MemberSourceItem, item2["id"]).attention["outcome"] == "resolved"
    end

    test "refreshed already_routed branch in route_screened enqueues missing unread IM fallback before settling routed_earlier",
         c do
      group = c.workspace["default_group_id"]
      assert :ok = Accounts.revoke_session(c.user["id"], c.session["id"])
      assert :ok = ProactiveUnreadFallback.ensure_read_baseline(c.workspace)
      now_ms = SystemsClock.system_time(:millisecond)

      {:ok, _hist, snap_seq} = ProactiveDirectHome.snapshot_history(group, c.home)
      {:ok, stale_conv} = Conversations.get_group_conversation_record(group, c.home)

      item =
        insert_pending_item!(c.profile, "slack", "https://team.slack.com/archives/C9/p8999", %{
          "title" => "Refreshed already_routed fallback recovery",
          "relationship" => "mentioned_you",
          "decision" => "interrupt",
          "urgency" => "high",
          "role" => "act",
          "reason" => "Urgent",
          "assessment" => %{
            "role" => "act",
            "reversible" => false,
            "cost" => "Urgent",
            "repeats" => true
          }
        })

      ref =
        CommaWeb.ProactiveRoutine.reference(
          item["sourceId"],
          item["url"],
          item["promptContext"],
          nil,
          nil,
          item["sourceVersion"],
          "slack"
        )

      key = MailInteraction.key(item["sourceId"], ref["source_ref"])

      req_id =
        "check:" <>
          Base.encode16(:crypto.hash(:sha256, key <> ref["observation_id"]), case: :lower)

      # Simulate Pod A committing Home message (with urgency recorded on present) and crashing
      # before enqueueing unread fallback and before settling the source item.
      assert {:ok, _committed} =
               ConversationServer.mail_interaction(
                 group,
                 c.home,
                 c.user["id"],
                 c.workspace["router_agent_id"],
                 %{
                   "action" => "present",
                   "automatic" => true,
                   "pool" => "reserve",
                   "urgency" => "high",
                   "assessment" => %{"role" => "act", "reversible" => false, "cost" => "Urgent"},
                   "key" => key,
                   "request_id" => req_id,
                   "account_id" => item["sourceId"],
                   "thread_id" => ref["source_ref"],
                   "message_id" => ref["observation_id"],
                   "subject" => "Refreshed already_routed fallback recovery",
                   "text" => "跨节点已写 Home 但补发未入队。",
                   "direct_home" => %{
                     "content" => [
                       %{"type" => "text", "text" => "跨节点已写 Home 但补发未入队。"}
                     ],
                     "metadata" => %{"proactive_direct" => true, "proactive_pool" => "reserve"},
                     "kind" => "reserve",
                     "reason" => "Urgent",
                     "client_request_prefix" => "proactive-direct:",
                     "context_key_prefix" => "proactive-direct-ctx:",
                     "event_type" => "proactive_direct_notified",
                     "advise_router" => false,
                     "router_context" => %{}
                   }
                 }
               )

      assert fallback_jobs() == []

      {:ok, %{"messages" => before_msgs}} =
        Conversations.list_group_conversation_message_page(group, c.home, limit: 20)

      # Pod B enters route_screened holding the stale pre-delivery conversation snapshot
      # with `repeats: true`: exact `already_routed?` MUST fire before `repeated/5`,
      # enqueue the missing unread fallback, post no duplicate Home message, and settle
      # `routed_earlier` (not `duplicate`).
      assert {:ok, :quiet} =
               ProactiveCheck.route_screened(
                 c.workspace,
                 c.ctx,
                 c.home,
                 c.profile,
                 stale_conv,
                 [{item, {:ok, {:handoff, item, "跨节点已写 Home 但补发未入队。"}}}],
                 now_ms + 1_000,
                 3,
                 snapshot_tail_seq: snap_seq
               )

      {:ok, %{"messages" => after_msgs}} =
        Conversations.list_group_conversation_message_page(group, c.home, limit: 20)

      assert length(after_msgs) == length(before_msgs)
      assert [job] = fallback_jobs()
      assert job.state == "available"
      assert :ok = ProactiveUnreadFallback.perform(job)
      settle_receive({:telegram_sent, %{"chat_id" => "43001", "text" => "跨节点已写 Home 但补发未入队。"}})
      assert Repo.get!(MemberSourceItem, item["id"]).attention["outcome"] == "routed_earlier"
    end

    test "grouped matter does not create assigned obligation when primary record is already resolved even if secondary member settles",
         c do
      group = c.workspace["default_group_id"]
      now_dt = SystemsClock.utc_now()
      now_ms = DateTime.to_unix(now_dt, :millisecond)
      future_due = now_dt |> DateTime.add(48 * 3_600, :second) |> DateTime.to_iso8601()

      {:ok, _hist, snap_seq} = ProactiveDirectHome.snapshot_history(group, c.home)
      {:ok, conv} = Conversations.get_group_conversation_record(group, c.home)

      primary =
        insert_pending_item!(
          c.profile,
          "gmail",
          "https://mail.google.com/mail/#inbox/grouped-primary",
          %{"title" => "Compliance task due in 2 days"}
        )

      secondary =
        insert_pending_item!(
          c.profile,
          "gmail",
          "https://mail.google.com/mail/#inbox/grouped-secondary",
          %{"title" => "Re: Compliance task due in 2 days"}
        )

      # Primary record was concurrently marked resolved; secondary is still pending.
      :ok =
        MemberSourceItems.settle([primary["record"]], %{
          "outcome" => "resolved",
          "at" => now_ms - 1_000
        })

      grouped = Map.put(primary, "members", [primary, secondary])

      assessment = %{
        "role" => "act",
        "link" => "account",
        "cost" => "Compliance deadline",
        "due" => future_due,
        "reversible" => true,
        "reason" => "Tracked future due"
      }

      assert {:ok, :quiet} =
               ProactiveCheck.route_screened(
                 c.workspace,
                 c.ctx,
                 c.home,
                 c.profile,
                 conv,
                 [{grouped, {:ok, {:settle, "briefing", assessment}}}],
                 now_ms,
                 3,
                 snapshot_tail_seq: snap_seq
               )

      assert Repo.get!(MemberSourceItem, primary["id"]).attention["outcome"] == "resolved"
      assert Repo.get!(MemberSourceItem, secondary["id"]).attention["outcome"] == "quiet"
      assert Comma.OpenThreads.list(c.profile.id, now_dt) == []

      # Night quiet-hours deferral on a grouped matter: stale primary must NOT create an
      # assigned obligation, while a still-pending primary records exactly one.
      profile_tz =
        Repo.update!(Ecto.Changeset.change(Repo.reload!(c.profile), timezone: "Asia/Shanghai"))

      # 23:00 Asia/Shanghai (local night quiet hours).
      night_dt = ~U[2026-12-14 15:00:00Z]
      night_ms = DateTime.to_unix(night_dt, :millisecond)
      night_future_due = night_dt |> DateTime.add(48 * 3_600, :second) |> DateTime.to_iso8601()
      night_assessment = Map.put(assessment, "due", night_future_due)

      [primary_stale, secondary_live] =
        insert_pending_items!(profile_tz, "gmail", [
          {"https://mail.google.com/mail/#inbox/grouped-defer-stale-primary",
           %{
             "title" => "Stale grouped defer",
             "decision" => "interrupt",
             "urgency" => "high",
             "role" => "act",
             "reason" => "Due in 2 days",
             "assessment" => night_assessment
           }},
          {"https://mail.google.com/mail/#inbox/grouped-defer-live-secondary",
           %{"title" => "Re: Stale grouped defer"}}
        ])

      :ok =
        MemberSourceItems.settle([primary_stale["record"]], %{
          "outcome" => "resolved",
          "at" => night_ms - 500
        })

      grouped_stale = Map.put(primary_stale, "members", [primary_stale, secondary_live])

      assert {:ok, :deferred} =
               ProactiveCheck.route_screened(
                 c.workspace,
                 c.ctx,
                 c.home,
                 profile_tz,
                 conv,
                 [{grouped_stale, {:ok, {:handoff, grouped_stale, "Stale defer."}}}],
                 night_ms,
                 3,
                 snapshot_tail_seq: snap_seq
               )

      assert Repo.get!(MemberSourceItem, primary_stale["id"]).attention["outcome"] == "resolved"
      assert Repo.get!(MemberSourceItem, secondary_live["id"]).attention["outcome"] == "deferred"

      assert Repo.get!(MemberSourceItem, secondary_live["id"]).attention["reason"] ==
               "quiet_hours"

      assert Comma.OpenThreads.list(profile_tz.id, night_dt) == []

      # When the primary record IS still pending, quiet-hours deferral records 1 obligation.
      [primary_valid, secondary_valid] =
        insert_pending_items!(profile_tz, "gmail", [
          {"https://mail.google.com/mail/#inbox/grouped-defer-valid-primary",
           %{
             "title" => "Valid grouped defer",
             "decision" => "interrupt",
             "urgency" => "high",
             "role" => "act",
             "reason" => "Due in 2 days",
             "assessment" => night_assessment
           }},
          {"https://mail.google.com/mail/#inbox/grouped-defer-valid-secondary",
           %{"title" => "Re: Valid grouped defer"}}
        ])

      grouped_valid = Map.put(primary_valid, "members", [primary_valid, secondary_valid])

      assert {:ok, :deferred} =
               ProactiveCheck.route_screened(
                 c.workspace,
                 c.ctx,
                 c.home,
                 profile_tz,
                 conv,
                 [{grouped_valid, {:ok, {:handoff, grouped_valid, "Valid defer."}}}],
                 night_ms + 1_000,
                 3,
                 snapshot_tail_seq: snap_seq
               )

      assert Repo.get!(MemberSourceItem, primary_valid["id"]).attention["outcome"] == "deferred"
      assert Repo.get!(MemberSourceItem, secondary_valid["id"]).attention["outcome"] == "deferred"
      assert [obligation] = Comma.OpenThreads.list(profile_tz.id, night_dt)
      assert obligation.url == primary_valid["url"]
    end
  end

  describe "direct-home grounded question cards" do
    defp build_card(item, execution, locale) do
      ProactiveDirectHome.build(%{
        home: "cnv1_home",
        item:
          Map.merge(
            %{"sourceId" => "s1", "title" => "Alert", "url" => "https://example.test/1"},
            item
          ),
        message: "DeepSeek 余额低于 1000。",
        evidence: %{"execution" => execution},
        profile: %{locale: locale, timezone: "Asia/Shanghai"},
        read_recipe: %{"tool" => "recommendation.read", "arguments" => %{}},
        channel: nil,
        continues: nil,
        snapshot_tail_seq: 1
      })
    end

    defp reply_question(action, locale) do
      item = %{
        "toolkit" => if(action["kind"] == "draft_gmail", do: "gmail", else: "slack"),
        "decision" => "interrupt",
        "role" => "act"
      }

      execution = %{"actionable" => true, "suggested_actions" => [action]}
      payload = build_card(item, execution, locale)
      assert payload["router_context"]["execution"] == execution
      assert :ok = ConversationQuestion.validate_blocks(payload["content"])
      ConversationQuestion.question_block(payload["content"])
    end

    defp gmail(body) do
      %{
        "kind" => "draft_gmail",
        "to" => "alex@example.com",
        "subject" => "Re: Alert",
        "body" => body
      }
    end

    defp assert_preview(body, locale, expected) do
      question = reply_question(gmail(body), locale)

      assert [
               %{"id" => "action_1", "recommended" => true, "description" => description},
               %{"id" => "dismiss", "action" => "close"}
             ] = question["choices"]

      assert String.valid?(description)
      assert byte_size(description) <= 1000
      assert description == expected
    end

    test "Gmail previews show the full trimmed draft through the 1000-byte description limit" do
      for length <- [141, 241, 500, 983] do
        body = String.duplicate("a", length - 3) <> "End"
        assert_preview("  #{body}\n", "en", ~s(Draft preview: "#{body}"))
      end

      body = String.duplicate("好", 300)
      assert_preview(body, "zh-CN", "草稿预览：「#{body}」")
    end

    test "Gmail excerpts reserve space for the marker and closing quote without splitting graphemes" do
      for length <- [350, 400] do
        assert_preview(
          String.duplicate("好", length),
          "zh-CN",
          "草稿节选：「#{String.duplicate("好", 325)}…」"
        )
      end

      for length <- [984, 2000] do
        assert_preview(
          String.duplicate("a", length),
          "en",
          ~s(Draft excerpt: "#{String.duplicate("a", 980)}…")
        )
      end

      for {grapheme, count} <- [{"👨‍👩‍👧‍👦", 39}, {"e" <> <<0x301::utf8>>, 326}] do
        body = String.duplicate(grapheme, 400)
        kept = String.duplicate(grapheme, count)
        assert_preview(body, "en", ~s(Draft excerpt: "#{kept}…"))
      end
    end

    test "Gmail omits drafts without a body, recipient or subject" do
      for action <- [
            gmail(" \n "),
            gmail(nil),
            Map.delete(gmail("ok"), "to"),
            Map.delete(gmail("ok"), "subject")
          ] do
        assert is_nil(reply_question(action, "en"))
      end
    end

    test "Slack offers only a verbatim reply of at most 180 characters" do
      body = String.duplicate("好", 180)

      slack = %{
        "kind" => "reply_slack",
        "channel_id" => "C01234567",
        "thread_ts" => "1795000000.000100",
        "body" => body
      }

      assert [choice, %{"id" => "dismiss"}] = reply_question(slack, "en")["choices"]
      assert choice["id"] == "action_1"
      assert choice["label"] == "Send draft reply on Slack"
      assert choice["description"] == ~s("#{body}")
      refute choice["recommended"]
      assert is_nil(reply_question(%{slack | "body" => body <> "!"}, "en"))
      assert is_nil(reply_question(%{slack | "body" => String.duplicate("👨‍👩‍👧‍👦", 41)}, "en"))
    end

    test "card_allowed?/1 and build/1 enforce containment, ignore unsolicited model cards, and render grounded execution targets cleanly" do
      base = %{
        "toolkit" => "gmail",
        "pool" => "ordinary",
        "decision" => "interrupt",
        "role" => "act"
      }

      unsolicited_card = %{
        "prompt" => "怎么处理这张告警？",
        "choices" => [%{"label" => "先查 Slack 进展"}]
      }

      assert ProactiveDirectHome.card_allowed?(base)
      assert ProactiveDirectHome.card_allowed?(Map.put(base, "decision", nil))
      assert ProactiveDirectHome.card_allowed?(Map.put(base, "decision", "ask"))
      refute ProactiveDirectHome.card_allowed?(Map.put(base, "decision", "signal"))

      grounded_reply_exec = %{
        "actionable" => true,
        "suggested_actions" => [
          %{
            "kind" => "draft_gmail",
            "to" => "alex@example.com",
            "subject" => "Re: Alert",
            "body" => "Confirmed, looking into it now."
          },
          %{
            "kind" => "sandbox_pr",
            "runs_on" => %{"kind" => "sandbox"},
            "repo" => %{"owner" => "AFK-surf", "name" => "Cue", "pull_request" => 7730}
          }
        ]
      }

      grounded_slack_exec = %{
        "actionable" => true,
        "suggested_actions" => [
          %{
            "kind" => "reply_slack",
            "channel_id" => "C01234567",
            "thread_ts" => "1795000000.000100",
            "channel_name" => "release-ops",
            "body" => "收到，我马上跟进。"
          },
          %{
            "kind" => "sandbox_pr",
            "runs_on" => %{"kind" => "sandbox"},
            "repo" => %{"owner" => "AFK-surf", "name" => "Cue", "pull_request" => 7730}
          }
        ]
      }

      coding_only_exec = %{
        "actionable" => true,
        "suggested_actions" => [
          %{
            "kind" => "sandbox_pr",
            "runs_on" => %{"kind" => "sandbox"},
            "repo" => %{"owner" => "AFK-surf", "name" => "Cue", "pull_request" => 7730}
          }
        ]
      }

      build_with = &build_card/3

      blocked = [
        Map.put(base, "decision", "signal"),
        %{
          "toolkit" => "github",
          "pool" => "signal",
          "decision" => "signal",
          "role" => "reference",
          "url" => "https://github.com/AFK-surf/Cue/pull/8409",
          "assessment" => %{
            "role" => "reference",
            "signal" => true,
            "cost" => "Blocks customer deletion deadline"
          }
        },
        Map.put(base, "relationship", "in_your_junk_folder"),
        Map.put(base, "facts", %{"trust" => "untrusted"}),
        Map.put(base, "members", [%{"relationship" => "in_your_junk_folder"}]),
        Map.put(base, "pool", "code"),
        Map.put(base, "assessment", %{"code" => true}),
        Map.put(base, "members", [%{"pool" => "code"}]),
        Map.put(base, "members", [%{"assessment" => %{"code" => true}}]),
        Map.put(base, "pool", "prep"),
        Map.put(base, "meeting_prep", true),
        Map.put(base, "relationship", "upcoming_meeting_prep"),
        Map.put(base, "members", [%{"meeting_prep" => true}]),
        Map.put(base, "relationship", "mentions_your_work"),
        Map.put(base, "members", [%{"relationship" => "mentions_your_work"}]),
        Map.put(base, "role", "reference"),
        Map.put(base, "role", "someday"),
        Map.put(base, "role", "calendar"),
        Map.put(base, "role", "waiting"),
        Map.put(base, "decision", "briefing"),
        Map.put(base, "decision", "resolved"),
        Map.put(base, "decision", "unclear")
      ]

      for item <- blocked do
        refute ProactiveDirectHome.card_allowed?(item), inspect(item)

        blocked_built =
          build_with.(Map.put(item, "card", unsolicited_card), grounded_reply_exec, "en")

        assert is_nil(ConversationQuestion.question_block(blocked_built["content"])),
               inspect(item)
      end

      # Any unsolicited model-authored card is ignored in favor of server-grounded actions
      # (`draft_gmail` / `sandbox_pr` recommended in slot 1, `reply_slack` never recommended).
      grounded_zh =
        build_with.(Map.put(base, "card", unsolicited_card), grounded_reply_exec, "zh-CN")

      q_zh = ConversationQuestion.question_block(grounded_zh["content"])
      assert q_zh["prompt"] == "需要我怎么跟进？"

      assert Enum.map(q_zh["choices"], &{&1["id"], &1["label"], &1["action"]}) == [
               {"action_1", "存为 Gmail 回复草稿", nil},
               {"action_2", "在沙箱排查 AFK-surf/Cue #7730", nil},
               {"dismiss", "先不用", "close"}
             ]

      assert hd(q_zh["choices"])["recommended"] == true

      slack_zh = build_with.(base, grounded_slack_exec, "zh-CN")
      q_slack = ConversationQuestion.question_block(slack_zh["content"])

      assert Enum.map(q_slack["choices"], &{&1["id"], &1["label"], &1["action"]}) == [
               {"action_1", "发这版回复到 #release-ops", nil},
               {"action_2", "在沙箱排查 AFK-surf/Cue #7730", nil},
               {"dismiss", "先不用", "close"}
             ]

      refute hd(q_slack["choices"])["recommended"] == true

      grounded_en = build_with.(base, grounded_reply_exec, "en")
      q_en = ConversationQuestion.question_block(grounded_en["content"])
      assert q_en["prompt"] == "How would you like to proceed?"
      assert Enum.any?(q_en["choices"], &(&1["label"] == "Save Gmail reply draft"))

      assert Enum.any?(
               q_en["choices"],
               &(&1["label"] == "Investigate AFK-surf/Cue #7730 in sandbox")
             )

      assert Enum.any?(
               q_en["choices"],
               &(&1["id"] == "dismiss" and &1["label"] == "Dismiss" and &1["action"] == "close")
             )

      # Coding-only `interrupt` renders a 1-tap grounded card and keeps execution in router_context.
      coding_only = build_with.(Map.put(base, "card", unsolicited_card), coding_only_exec, "en")
      q_coding = ConversationQuestion.question_block(coding_only["content"])
      assert is_map(q_coding)

      assert Enum.map(q_coding["choices"], &{&1["id"], &1["label"], &1["action"]}) == [
               {"action_1", "Investigate AFK-surf/Cue #7730 in sandbox", nil},
               {"dismiss", "Dismiss", "close"}
             ]

      assert hd(q_coding["choices"])["recommended"] == true
      assert coding_only["router_context"]["execution"] == coding_only_exec

      # `ask` with grounded actions keeps ownership prompt + combined affirmative labels + "Not mine" close,
      # with zero `recommended` flags.
      ask_item = Map.put(base, "decision", "ask")

      ask_pr_zh = build_with.(ask_item, coding_only_exec, "zh-CN")
      q_ask_pr_zh = ConversationQuestion.question_block(ask_pr_zh["content"])
      assert q_ask_pr_zh["prompt"] == "这件事归你跟进吗？"

      assert Enum.map(q_ask_pr_zh["choices"], &{&1["id"], &1["label"], &1["action"]}) == [
               {"action_1", "是我的，在沙箱排查 AFK-surf/Cue #7730", nil},
               {"dismiss", "不是我的", "close"}
             ]

      refute Enum.any?(q_ask_pr_zh["choices"], &(&1["recommended"] == true))

      ask_pr_en = build_with.(ask_item, coding_only_exec, "en")
      q_ask_pr_en = ConversationQuestion.question_block(ask_pr_en["content"])
      assert q_ask_pr_en["prompt"] == "Is this yours to handle?"

      assert Enum.map(q_ask_pr_en["choices"], &{&1["id"], &1["label"], &1["action"]}) == [
               {"action_1", "Yes, investigate AFK-surf/Cue #7730 in sandbox", nil},
               {"dismiss", "Not mine", "close"}
             ]

      refute Enum.any?(q_ask_pr_en["choices"], &(&1["recommended"] == true))

      ask_gmail_zh = build_with.(ask_item, grounded_reply_exec, "zh-CN")
      q_ask_gmail_zh = ConversationQuestion.question_block(ask_gmail_zh["content"])
      assert q_ask_gmail_zh["prompt"] == "这件事归你跟进吗？"

      assert Enum.map(q_ask_gmail_zh["choices"], &{&1["id"], &1["label"], &1["action"]}) == [
               {"action_1", "是我的，存为 Gmail 回复草稿", nil},
               {"action_2", "是我的，在沙箱排查 AFK-surf/Cue #7730", nil},
               {"dismiss", "不是我的", "close"}
             ]

      refute Enum.any?(q_ask_gmail_zh["choices"], &(&1["recommended"] == true))

      ask_slack_en = build_with.(ask_item, grounded_slack_exec, "en")
      q_ask_slack_en = ConversationQuestion.question_block(ask_slack_en["content"])
      assert q_ask_slack_en["prompt"] == "Is this yours to handle?"

      assert Enum.map(q_ask_slack_en["choices"], &{&1["id"], &1["label"], &1["action"]}) == [
               {"action_1", "Yes, send draft reply to #release-ops", nil},
               {"action_2", "Yes, investigate AFK-surf/Cue #7730 in sandbox", nil},
               {"dismiss", "Not mine", "close"}
             ]

      refute Enum.any?(q_ask_slack_en["choices"], &(&1["recommended"] == true))

      # `ask` without a concrete grounded action (`nil` or `draft_task`-only) emits the 2-choice ownership card.
      for empty_exec <- [
            nil,
            %{"actionable" => true, "suggested_actions" => [%{"kind" => "draft_task"}]}
          ] do
        ask_zh = build_with.(ask_item, empty_exec, "zh-CN")
        q_ask_zh = ConversationQuestion.question_block(ask_zh["content"])
        assert q_ask_zh["prompt"] == "这件事归你跟进吗？"

        assert Enum.map(q_ask_zh["choices"], &{&1["id"], &1["label"], &1["action"]}) == [
                 {"action_1", "是我的，帮我跟进", nil},
                 {"dismiss", "不是我的", "close"}
               ]

        refute Enum.any?(q_ask_zh["choices"], &(&1["recommended"] == true))
      end

      ask_en = build_with.(ask_item, nil, "en")
      q_ask_en = ConversationQuestion.question_block(ask_en["content"])
      assert q_ask_en["prompt"] == "Is this yours to handle?"

      assert Enum.map(q_ask_en["choices"], &{&1["id"], &1["label"], &1["action"]}) == [
               {"action_1", "Yes, help me follow up", nil},
               {"dismiss", "Not mine", "close"}
             ]

      refute Enum.any?(q_ask_en["choices"], &(&1["recommended"] == true))

      # Restricted `ask` (untrusted / code / prep) still emits zero card.
      for bad_ask <- [
            Map.put(ask_item, "relationship", "in_your_junk_folder"),
            Map.put(ask_item, "pool", "code"),
            Map.put(ask_item, "pool", "prep")
          ] do
        assert is_nil(
                 ConversationQuestion.question_block(build_with.(bad_ask, nil, "en")["content"])
               )
      end

      # When no grounded target applies, ignores any legacy model-authored card and emits
      # plain text without attaching a redundant dismiss-only question card.
      plain =
        build_with.(
          Map.put(base, "card", unsolicited_card),
          %{"actionable" => true, "suggested_actions" => [%{"kind" => "draft_task"}]},
          "en"
        )

      assert is_nil(ConversationQuestion.question_block(plain["content"]))
    end

    test "decide/5 -> route_screened ignores unsolicited model card, commits grounded card, strips card from Telegram fallback, and dismiss folds without waking",
         c do
      group = c.workspace["default_group_id"]
      now_dt = SystemsClock.utc_now()
      now_ms = DateTime.to_unix(now_dt, :millisecond)
      {:ok, _, snap_seq} = ProactiveDirectHome.snapshot_history(group, c.home)
      {:ok, conv} = Conversations.get_group_conversation_record(group, c.home)

      raw_item =
        insert_pending_item!(
          c.profile,
          "github",
          "https://github.com/AFK-surf/Cue/pull/7731",
          %{
            "title" => "Fix DeepSeek balance alert threshold",
            "excerpt" => "Balance 994.8 CNY",
            "relationship" => "review_requested"
          }
        )

      answer = %{
        "id" => raw_item["id"],
        "repeats" => false,
        "code" => false,
        "role" => "act",
        "link" => "named",
        "cost" => "API balance alert PR waiting on review",
        "due" => nil,
        "reversible" => true,
        "decision" => "ask",
        "reason" => "Balance alert PR still open",
        "message" => "PR #7731 修复 DeepSeek 余额 994.8 元告警阈值，等你评审。",
        "card" => %{
          "prompt" => "这条余额告警怎么跟进？",
          "choices" => [
            %{"label" => "去 #comma-app-alerts 核对 https://evil.test"},
            %{"label" => "晚点 2 小时再提醒"},
            %{"label" => "忽略"}
          ]
        }
      }

      assert {:ok, {:handoff, decided_item, cleaned_msg}} =
               ProactiveCheck.decide(answer, raw_item, now_dt)

      refute Map.has_key?(decided_item, "card")

      # Malformed unsolicited card also degrades gracefully without failing :invalid_attention_decision.
      assert {:ok, {:handoff, degraded_item, _}} =
               ProactiveCheck.decide(Map.put(answer, "card", "bad-shape"), raw_item, now_dt)

      refute Map.has_key?(degraded_item, "card")

      assert {:ok, :routed} =
               ProactiveCheck.route_screened(
                 c.workspace,
                 c.ctx,
                 c.home,
                 c.profile,
                 conv,
                 [{decided_item, {:ok, {:handoff, decided_item, cleaned_msg}}}],
                 now_ms,
                 3,
                 snapshot_tail_seq: snap_seq
               )

      {:ok, messages} = Conversations.list_group_conversation_messages(group, c.home)
      agent_msg = Enum.find(messages, &(&1["kind"] == "message" and &1["actor_type"] == "agent"))
      q = ConversationQuestion.question_block(agent_msg["content"])
      assert q["prompt"] == "这件事归你跟进吗？"

      assert Enum.map(q["choices"], & &1["label"]) == [
               "是我的，在沙箱排查 AFK-surf/Cue #7731",
               "不是我的"
             ]

      refute Enum.any?(q["choices"], &(&1["recommended"] == true))

      # Telegram fallback forwards clean text only without leaking question card options.
      assert [job] = fallback_jobs()
      assert :ok = ProactiveUnreadFallback.perform(job)
      assert_received {:telegram_sent, %{"text" => tg_text}}
      assert tg_text =~ "994.8"
      refute tg_text =~ "这件事归你跟进吗"
      refute tg_text =~ "是我的，在沙箱排查 AFK-surf/Cue #7731"

      # Tapping dismiss folds silently (empty participant_ids); tapping action_1 on a second card wakes Router.
      dismiss_choice = Enum.find(q["choices"], &(&1["id"] == "dismiss"))

      assert {:ok, close_res} =
               RouterConversationInput.append_user_message(group, %{
                 "reply_to_message_id" => agent_msg["message_id"],
                 "content" => [
                   %{"type" => "text", "text" => dismiss_choice["label"]},
                   %{
                     "type" => "question_answer",
                     "question_message_id" => agent_msg["message_id"],
                     "choice_ids" => ["dismiss"]
                   }
                 ]
               })

      {:ok, close_msg} =
        Conversations.get_group_conversation_message(group, c.home, close_res["message_id"])

      assert get_in(close_msg, ["delivery_filter", "participant_ids"]) == []

      raw_item_2 =
        insert_pending_item!(
          c.profile,
          "github",
          "https://github.com/AFK-surf/Cue/pull/7732",
          %{
            "title" => "Fix DeepSeek balance alert threshold 2",
            "excerpt" => "Balance 800 CNY",
            "relationship" => "review_requested"
          }
        )

      {:ok, {:handoff, decided_2, msg_2}} =
        ProactiveCheck.decide(
          answer |> Map.put("id", raw_item_2["id"]) |> Map.put("reversible", false),
          raw_item_2,
          now_dt
        )

      {:ok, _, snap_seq_2} = ProactiveDirectHome.snapshot_history(group, c.home)
      {:ok, conv_2} = Conversations.get_group_conversation_record(group, c.home)

      assert {:ok, :routed} =
               ProactiveCheck.route_screened(
                 c.workspace,
                 c.ctx,
                 c.home,
                 c.profile,
                 conv_2,
                 [{decided_2, {:ok, {:handoff, decided_2, msg_2}}}],
                 now_ms + 15 * 60_000,
                 3,
                 snapshot_tail_seq: snap_seq_2
               )

      {:ok, msgs_2} = Conversations.list_group_conversation_messages(group, c.home)

      agent_msgs_after =
        Enum.filter(msgs_2, &(&1["kind"] == "message" and &1["actor_type"] == "agent"))

      agent_msg_2 =
        Enum.find(
          agent_msgs_after,
          &(&1["message_id"] != agent_msg["message_id"] and &1["seq"] > agent_msg["seq"])
        )

      assert is_map(agent_msg_2)
      assert agent_msg_2["message_id"] != agent_msg["message_id"]
      assert agent_msg_2["seq"] > agent_msg["seq"]

      q2 = ConversationQuestion.question_block(agent_msg_2["content"])
      close_choices = Enum.filter(q2["choices"], &(&1["action"] == "close"))
      assert length(close_choices) == 1
      action_1_choice = Enum.find(q2["choices"], &(&1["id"] == "action_1"))
      assert action_1_choice["label"] == "是我的，在沙箱排查 AFK-surf/Cue #7732"

      assert {:ok, pick_res} =
               RouterConversationInput.append_user_message(group, %{
                 "user_id" => c.user["id"],
                 "reply_to_message_id" => agent_msg_2["message_id"],
                 "content" => [
                   %{"type" => "text", "text" => action_1_choice["label"]},
                   %{
                     "type" => "question_answer",
                     "question_message_id" => agent_msg_2["message_id"],
                     "choice_ids" => ["action_1"]
                   }
                 ]
               })

      {:ok, pick_msg} =
        Conversations.get_group_conversation_message(group, c.home, pick_res["message_id"])

      assert pick_msg["reply_to_message_id"] == agent_msg_2["message_id"]
      assert pick_msg["actor_type"] == "user"
      assert pick_msg["user_id"] == c.user["id"]
      {:ok, router_conv} = RouterConversationInput.ensure(group)
      router_pid = router_conv["router_participant_id"]
      assert is_binary(router_pid)
      assert get_in(pick_msg, ["delivery_filter", "participant_ids"]) == [router_pid]

      # Direct-home delivery writes a no_wake background note (not a proactive_handoff origin),
      # so an ordinary tap on a direct-home card is a regular user reply. Here we verify a mixed
      # activation that pairs a Router proactive_handoff system origin with the encoded delivery
      # source identity of this tap: naming the tap's sid succeeds and binds the owner, omitting
      # it fails with proactive_handoff_not_delegation, and a mismatched id fails with
      # task_source_unknown.
      assert {:ok, sid} =
               SalixIM.ConversationSourceIdentity.encode(
                 c.home,
                 pick_msg["message_id"],
                 router_pid
               )

      handoff_origin = %{
        "provider" => "internal",
        "conversation_kind" => "user_chat",
        "conversation_id" => c.home,
        "agent_group_id" => group,
        "source_actor_type" => "system",
        "proactive_handoff" => true
      }

      user_origin = %{
        "provider" => "internal",
        "conversation_kind" => "user_chat",
        "conversation_id" => c.home,
        "agent_group_id" => group,
        "participant_id" => router_pid,
        "source_participant_id" => pick_msg["participant_id"],
        "source_actor_type" => pick_msg["actor_type"],
        "message_id" => pick_msg["message_id"],
        "message_seq" => pick_msg["seq"],
        "source_message_id" => sid
      }

      prov_ctx = %{
        group_id: group,
        trusted_origins: [handoff_origin, user_origin],
        source_message_ids: [sid]
      }

      assert {:ok, selected_ctx} =
               SalixAgent.ToolCallProvenance.select(
                 %{
                   name: "im_api.internal.task.create",
                   args: %{"content" => "Check balance", "source_message_id" => sid}
                 },
                 prov_ctx
               )

      assert {:person, ^user_origin, ^sid} = selected_ctx.acting
      assert selected_ctx.trusted_origins == [user_origin]
      assert selected_ctx.source_message_ids == [sid]

      assert {:error, "proactive_handoff_not_delegation"} =
               SalixAgent.ToolCallProvenance.select(
                 %{name: "im_api.internal.task.create", args: %{"content" => "Check balance"}},
                 prov_ctx
               )

      assert {:error, "task_source_unknown"} =
               SalixAgent.ToolCallProvenance.select(
                 %{
                   name: "im_api.internal.task.create",
                   args: %{
                     "content" => "Check balance",
                     "source_message_id" => "msg_wrong_source"
                   }
                 },
                 prov_ctx
               )

      # Pure question_answer choice tap containing a <salix-command>help</salix-command> block
      # routes to Router instead of intercepting and posting a control-command reply.
      raw_item_3 =
        insert_pending_item!(
          c.profile,
          "github",
          "https://github.com/AFK-surf/Cue/pull/7733",
          %{
            "title" => "Fix DeepSeek balance alert threshold 3",
            "excerpt" => "Balance 700 CNY",
            "relationship" => "review_requested"
          }
        )

      {:ok, {:handoff, decided_3, msg_3}} =
        ProactiveCheck.decide(
          answer |> Map.put("id", raw_item_3["id"]) |> Map.put("reversible", false),
          raw_item_3,
          now_dt
        )

      {:ok, _, snap_seq_3} = ProactiveDirectHome.snapshot_history(group, c.home)
      {:ok, conv_3} = Conversations.get_group_conversation_record(group, c.home)

      assert {:ok, :routed} =
               ProactiveCheck.route_screened(
                 c.workspace,
                 c.ctx,
                 c.home,
                 c.profile,
                 conv_3,
                 [{decided_3, {:ok, {:handoff, decided_3, msg_3}}}],
                 now_ms + 30 * 60_000,
                 3,
                 snapshot_tail_seq: snap_seq_3
               )

      {:ok, msgs_3} = Conversations.list_group_conversation_messages(group, c.home)

      agent_msg_3 =
        Enum.find(
          msgs_3,
          &(&1["kind"] == "message" and &1["actor_type"] == "agent" and
              &1["seq"] > agent_msg_2["seq"])
        )

      assert is_map(agent_msg_3)
      before_cmd_count = length(msgs_3)

      assert {:ok, tap_cmd_res} =
               RouterConversationInput.append_user_message(group, %{
                 "reply_to_message_id" => agent_msg_3["message_id"],
                 "content" => [
                   %{"type" => "text", "text" => "<salix-command>help</salix-command>"},
                   %{
                     "type" => "question_answer",
                     "question_message_id" => agent_msg_3["message_id"],
                     "choice_ids" => ["action_1"]
                   }
                 ]
               })

      {:ok, tap_cmd_msg} =
        Conversations.get_group_conversation_message(group, c.home, tap_cmd_res["message_id"])

      assert get_in(tap_cmd_msg, ["delivery_filter", "participant_ids"]) == [router_pid]

      {:ok, msgs_after_tap} = Conversations.list_group_conversation_messages(group, c.home)
      assert length(msgs_after_tap) == before_cmd_count + 1

      # By contrast, a normal typed control command (no question_answer) sets empty delivery_filter and intercepts.
      assert {:ok, typed_cmd_res} =
               RouterConversationInput.append_user_message(group, %{
                 "content" => [
                   %{"type" => "text", "text" => "<salix-command>help</salix-command>"}
                 ]
               })

      {:ok, typed_cmd_msg} =
        Conversations.get_group_conversation_message(group, c.home, typed_cmd_res["message_id"])

      assert get_in(typed_cmd_msg, ["delivery_filter", "participant_ids"]) == []
    end

    test "owner card dismiss and skip atomically mark active automatic direct-home matter handled with auth, staleness, and retry guards",
         c do
      group = c.workspace["default_group_id"]
      now_dt = SystemsClock.utc_now()
      now_ms = DateTime.to_unix(now_dt, :millisecond)

      route_card = fn suffix, title, at_ms ->
        pr_num = :erlang.phash2(suffix, 89_000) + 1_000

        raw_item =
          insert_pending_item!(
            c.profile,
            "github",
            "https://github.com/AFK-surf/Cue/pull/#{pr_num}",
            %{
              "title" => title,
              "excerpt" => "Routine follow-up #{suffix}",
              "relationship" => "review_requested"
            }
          )

        answer = %{
          "id" => raw_item["id"],
          "repeats" => false,
          "code" => false,
          "role" => "act",
          "link" => "named",
          "cost" => "Minor delay",
          "due" => nil,
          "reversible" => true,
          "decision" => "ask",
          "reason" => "Needs quick check #{suffix}",
          "message" => "Check #{title} when convenient."
        }

        {:ok, {:handoff, decided, cleaned_msg}} = ProactiveCheck.decide(answer, raw_item, now_dt)
        {:ok, _, snap_seq} = ProactiveDirectHome.snapshot_history(group, c.home)
        {:ok, conv} = Conversations.get_group_conversation_record(group, c.home)
        {:ok, before_msgs} = Conversations.list_group_conversation_messages(group, c.home)
        before_ids = MapSet.new(before_msgs, & &1["message_id"])

        assert {:ok, :routed} =
                 ProactiveCheck.route_screened(
                   c.workspace,
                   c.ctx,
                   c.home,
                   c.profile,
                   conv,
                   [{decided, {:ok, {:handoff, decided, cleaned_msg}}}],
                   at_ms,
                   3,
                   snapshot_tail_seq: snap_seq
                 )

        {:ok, after_msgs} = Conversations.list_group_conversation_messages(group, c.home)

        agent_msg =
          Enum.find(
            after_msgs,
            &(&1["kind"] == "message" and &1["actor_type"] == "agent" and
                not MapSet.member?(before_ids, &1["message_id"]))
          )

        assert is_map(agent_msg)
        key = get_in(agent_msg, ["metadata", "mail_source"])
        assert is_binary(key) and key != ""
        {agent_msg, key}
      end

      entry_of = fn key ->
        {:ok, conv} = Conversations.get_group_conversation_record(group, c.home)
        MailInteraction.entries(conv)[key]
      end

      {card_1, key_1} = route_card.("c1", "Weekly digest approval", now_ms)
      qid_1 = card_1["message_id"]

      # 1. Missing comma_owner_interaction (runtime/untrusted caller) folds silently without mutating matter.
      assert {:ok, _} =
               RouterConversationInput.append_user_message(group, %{
                 "user_id" => c.user["id"],
                 "reply_to_message_id" => qid_1,
                 "client_request_id" => "req-untrusted-1",
                 "content" => [
                   %{"type" => "text", "text" => "Not now"},
                   %{
                     "type" => "question_answer",
                     "question_message_id" => qid_1,
                     "choice_ids" => ["dismiss"]
                   }
                 ]
               })

      assert entry_of.(key_1)["state"] == "active"

      # An untrusted dismiss with a distinct client_request_id does not claim the owner's
      # canonical `client_request:question-answer:<qid>` slot.
      # 2. Wrong user_id, "current", and restricted_session do not dismiss even with comma_owner_interaction: true.
      for {bad_attrs, req_id} <- [
            {%{"user_id" => "usr_other"}, "req-wrong-user"},
            {%{"user_id" => "current"}, "req-current"},
            {%{"user_id" => c.user["id"], "metadata" => %{"restricted_session" => true}},
             "req-restricted"}
          ] do
        assert {:ok, _} =
                 RouterConversationInput.append_user_message(
                   group,
                   Map.merge(bad_attrs, %{
                     "reply_to_message_id" => qid_1,
                     "client_request_id" => req_id,
                     "content" => [
                       %{"type" => "text", "text" => "Not now"},
                       %{
                         "type" => "question_answer",
                         "question_message_id" => qid_1,
                         "choice_ids" => ["dismiss"]
                       }
                     ]
                   }),
                   comma_owner_interaction: true
                 )

        assert entry_of.(key_1)["state"] == "active"
      end

      {:ok, untrusted} = Conversations.get_group_conversation_record(group, c.home)

      assert MailInteraction.card_feedback(
               untrusted,
               c.user["id"],
               SystemsClock.system_time(:millisecond)
             ) == []

      # 3. Disabling the automatic-message switch still allows the owner to dismiss an existing card.
      assert {:ok, _} =
               ConversationServer.configure_proactive(
                 group,
                 c.home,
                 c.user["id"],
                 false,
                 "cfg-off-dismiss"
               )

      assert {:ok, dismiss_res} =
               RouterConversationInput.append_user_message(
                 group,
                 %{
                   "user_id" => c.user["id"],
                   "reply_to_message_id" => qid_1,
                   "client_request_id" => "req-owner-dismiss-1",
                   "content" => [
                     %{"type" => "text", "text" => "Not now"},
                     %{
                       "type" => "question_answer",
                       "question_message_id" => qid_1,
                       "choice_ids" => ["dismiss"]
                     }
                   ]
                 },
                 comma_owner_interaction: true
               )

      {:ok, dismiss_msg} =
        Conversations.get_group_conversation_message(group, c.home, dismiss_res["message_id"])

      assert get_in(dismiss_msg, ["delivery_filter", "participant_ids"]) == []
      assert dismiss_msg["client_request_id"] == "req-owner-dismiss-1"
      assert is_nil(dismiss_msg["idempotency_key"])

      assert {:ok, dismiss_res_id} =
               Conversations.get_group_conversation_message_id_by_client_request_id(
                 group,
                 c.home,
                 "question-answer:" <> qid_1
               )

      assert dismiss_res_id == dismiss_res["message_id"]

      handled_1 = entry_of.(key_1)
      assert handled_1["state"] == "handled"
      assert is_nil(handled_1["home_message_id"])
      assert handled_1["resolution"]["dismissed"] == true
      assert handled_1["resolution"]["kind"] == "card_dismissed"
      assert is_integer(handled_1["resolution"]["closed_at"])
      refute ProactiveUnreadFallback.eligible?(handled_1)

      # Re-submitting with the same client_request_id (inserted: false) is idempotent.
      assert {:ok, replay_res} =
               RouterConversationInput.append_user_message(
                 group,
                 %{
                   "user_id" => c.user["id"],
                   "reply_to_message_id" => qid_1,
                   "client_request_id" => "req-owner-dismiss-1",
                   "content" => [
                     %{"type" => "text", "text" => "Not now"},
                     %{
                       "type" => "question_answer",
                       "question_message_id" => qid_1,
                       "choice_ids" => ["dismiss"]
                     }
                   ]
                 },
                 comma_owner_interaction: true
               )

      assert replay_res["inserted"] == false
      assert entry_of.(key_1)["generation"] == handled_1["generation"]

      # 4. MemberPortrait recovers persisted dismissal even when Home transcript is empty.
      {:ok, conv_after_1} = Conversations.get_group_conversation_record(group, c.home)

      signals =
        CommaWeb.MemberPortrait.feedback_signals(
          c.profile,
          [],
          MailInteraction.entries(conv_after_1),
          [],
          now_ms + 1_000
        )

      assert Enum.any?(signals, fn s ->
               s["signal"] == "dismissed_card" and s["subject"] =~ "Weekly digest approval"
             end)

      # ProactiveCheck.attention_input preserves resolution.dismissed in model matters.
      known = ProactiveCheck.matters(conv_after_1, c.user["id"], now_dt)
      model_input = ProactiveCheck.attention_input([], [], [], now_dt, known)

      dismissed_view =
        Enum.find(model_input["matters"], &(&1["subject"] =~ "Weekly digest approval"))

      assert dismissed_view["state"] == "handled"
      assert dismissed_view["resolution"] == %{"dismissed" => true}

      # 5. ProactiveNotebook renders dismissed matter in Recently done with the dismissed label.
      {:ok, notebook_zh} =
        CommaWeb.ProactiveNotebook.render_for(c.workspace, c.user["id"], %{
          ctx: c.ctx,
          home: c.home,
          conversation: conv_after_1,
          profile: c.profile
        })

      assert notebook_zh =~ "## 最近完成"
      assert notebook_zh =~ "Weekly digest approval"
      assert notebook_zh =~ "已忽略"

      # Re-enable proactive for remaining checks.
      assert {:ok, _} =
               ConversationServer.configure_proactive(
                 group,
                 c.home,
                 c.user["id"],
                 true,
                 "cfg-on-dismiss"
               )

      # 6. skip_behavior: "dismiss" with skipped: true records kind "card_skipped".
      {card_2, key_2} = route_card.("c2", "Partner newsletter", now_ms + 60_000)

      assert {:ok, _} =
               RouterConversationInput.append_user_message(
                 group,
                 %{
                   "user_id" => c.user["id"],
                   "reply_to_message_id" => card_2["message_id"],
                   "client_request_id" => "req-owner-skip-2",
                   "content" => [
                     %{
                       "type" => "question_answer",
                       "question_message_id" => card_2["message_id"],
                       "choice_ids" => [],
                       "skipped" => true
                     }
                   ]
                 },
                 comma_owner_interaction: true
               )

      handled_2 = entry_of.(key_2)
      assert handled_2["state"] == "handled"
      assert handled_2["resolution"]["dismissed"] == true
      assert handled_2["resolution"]["kind"] == "card_skipped"

      {:ok, home} = Conversations.get_group_conversation_record(group, c.home)
      assert_evicted_feedback(c, home, key_1, key_2, handled_2)

      # 7. Action choice tap (action_1) keeps matter active, and task-linked / stale-qid / station_task calls are no-ops.
      {card_3, key_3} = route_card.("c3", "Vendor renewal quote", now_ms + 120_000)

      assert {:ok, _} =
               RouterConversationInput.append_user_message(
                 group,
                 %{
                   "user_id" => c.user["id"],
                   "reply_to_message_id" => card_3["message_id"],
                   "client_request_id" => "req-owner-act-3",
                   "content" => [
                     %{"type" => "text", "text" => "Open item"},
                     %{
                       "type" => "question_answer",
                       "question_message_id" => card_3["message_id"],
                       "choice_ids" => ["action_1"]
                     }
                   ]
                 },
                 comma_owner_interaction: true
               )

      assert entry_of.(key_3)["state"] == "active"

      # Both same-key and different-client_request_id dismiss after action_1 conflict (first-answer-wins).
      for req_id <- ["req-owner-act-3", "req-owner-dismiss-3-different"] do
        assert {:error, {:conflict, _}} =
                 RouterConversationInput.append_user_message(
                   group,
                   %{
                     "user_id" => c.user["id"],
                     "reply_to_message_id" => card_3["message_id"],
                     "client_request_id" => req_id,
                     "content" => [
                       %{"type" => "text", "text" => "Not now"},
                       %{
                         "type" => "question_answer",
                         "question_message_id" => card_3["message_id"],
                         "choice_ids" => ["dismiss"]
                       }
                     ]
                   },
                   comma_owner_interaction: true
                 )

        assert entry_of.(key_3)["state"] == "active"
      end

      # Mismatched request_id (not "card-dismiss:<qid>") is a no-op.
      assert {:ok, :noop} =
               ConversationServer.dismiss_mail_interaction_for_question(
                 group,
                 c.home,
                 c.user["id"],
                 key_3,
                 card_3["message_id"],
                 "card_dismissed",
                 "card-dismiss:wrong"
               )

      assert entry_of.(key_3)["state"] == "active"

      assert entry_of.(key_3)["state"] == "active"

      # Stale question_message_id does not dismiss current card_3.
      assert {:ok, :noop} =
               ConversationServer.dismiss_mail_interaction_for_question(
                 group,
                 c.home,
                 c.user["id"],
                 key_3,
                 "msg1_stale_question",
                 "card_dismissed",
                 "card-dismiss:msg1_stale_question"
               )

      assert entry_of.(key_3)["state"] == "active"

      # Linking a task prevents dismiss from closing the active matter.
      {:ok, router_conv} = RouterConversationInput.ensure(group)

      assert {:ok, _} =
               ConversationServer.mail_interaction(
                 group,
                 c.home,
                 c.user["id"],
                 router_conv["router_agent_id"],
                 %{
                   "action" => "link_task",
                   "key" => key_3,
                   "generation" => entry_of.(key_3)["generation"],
                   "request_id" => "link-task-3",
                   "task_id" => "tsk_linked_3"
                 }
               )

      assert {:ok, :noop} =
               ConversationServer.dismiss_mail_interaction_for_question(
                 group,
                 c.home,
                 c.user["id"],
                 key_3,
                 card_3["message_id"],
                 "card_dismissed",
                 "card-dismiss:" <> card_3["message_id"]
               )

      assert entry_of.(key_3)["state"] == "active"

      # station_task direct-home entries are never dismissed by dismiss_mail_interaction_for_question.
      st_key = MailInteraction.key("station_task", "ref_st_1")

      assert {:ok, st_entry} =
               ConversationServer.mail_interaction(
                 group,
                 c.home,
                 c.user["id"],
                 router_conv["router_agent_id"],
                 %{
                   "action" => "present",
                   "key" => st_key,
                   "account_id" => "station_task",
                   "thread_id" => "ref_st_1",
                   "message_id" => "obs_st_1",
                   "subject" => "Station task waiting",
                   "automatic" => true,
                   "request_id" => "present-st-1",
                   "direct_home" => %{
                     "content" => [%{"type" => "text", "text" => "Task needs input"}]
                   }
                 }
               )

      assert is_binary(st_entry["home_message_id"])

      assert {:ok, :noop} =
               ConversationServer.dismiss_mail_interaction_for_question(
                 group,
                 c.home,
                 c.user["id"],
                 st_key,
                 st_entry["home_message_id"],
                 "card_dismissed",
                 "card-dismiss:" <> st_entry["home_message_id"]
               )

      assert entry_of.(st_key)["state"] == "active"
      {:ok, after_task} = Conversations.get_group_conversation_record(group, c.home)

      assert MapSet.new(
               MailInteraction.card_feedback(
                 after_task,
                 c.user["id"],
                 SystemsClock.system_time(:millisecond)
               ),
               & &1["key"]
             ) == MapSet.new([key_1, key_2])

      # 8. Unverified callers cannot occupy the canonical `client_request:question-answer:<qid>`
      # slot for a non-station-task proactive card (neither question_answer nor plain text),
      # and the verified owner can still dismiss afterward.
      {card_un, key_un} = route_card.("cun", "Untrusted slot test", now_ms + 180_000)
      qid_un = card_un["message_id"]
      std_req_un = "question-answer:" <> qid_un

      assert {:error, {:conflict, _}} =
               RouterConversationInput.append_user_message(group, %{
                 "user_id" => c.user["id"],
                 "reply_to_message_id" => qid_un,
                 "client_request_id" => std_req_un,
                 "content" => [
                   %{"type" => "text", "text" => "Not now"},
                   %{
                     "type" => "question_answer",
                     "question_message_id" => qid_un,
                     "choice_ids" => ["dismiss"]
                   }
                 ]
               })

      assert {:error, {:conflict, _}} =
               ConversationServer.append_group_conversation_message(group, c.home, %{
                 "participant_id" => router_conv["user_participant_id"],
                 "actor_type" => "user",
                 "user_id" => c.user["id"],
                 "client_request_id" => std_req_un,
                 "delivery_filter" => %{"participant_ids" => []},
                 "metadata" => %{"source" => "group_router"},
                 "content" => [%{"type" => "text", "text" => "Plain-text squat attempt"}]
               })

      for bad_attrs <- [
            %{"user_id" => "usr_other"},
            %{"user_id" => c.user["id"], "metadata" => %{"restricted_session" => true}}
          ] do
        assert {:error, {:conflict, _}} =
                 RouterConversationInput.append_user_message(
                   group,
                   Map.merge(bad_attrs, %{
                     "reply_to_message_id" => qid_un,
                     "client_request_id" => std_req_un,
                     "content" => [
                       %{"type" => "text", "text" => "Not now"},
                       %{
                         "type" => "question_answer",
                         "question_message_id" => qid_un,
                         "choice_ids" => ["dismiss"]
                       }
                     ]
                   }),
                   comma_owner_interaction: true
                 )
      end

      assert {:error,
              {:conflict, "question-answer request identity is reserved for the verified owner"}} =
               ConversationServer.reserve_group_conversation_message(group, c.home, %{
                 "participant_id" => router_conv["user_participant_id"],
                 "actor_type" => "user",
                 "user_id" => c.user["id"],
                 "client_request_id" => std_req_un,
                 "delivery_filter" => %{"participant_ids" => []},
                 "metadata" => %{"source" => "group_router"},
                 "content" => [%{"type" => "text", "text" => "Reserve squat attempt"}]
               })

      {:ok, conv_un} = Conversations.get_group_conversation_record(group, c.home)

      seed_conv =
        conv_un
        |> Map.take(~w(kind title status created_by_agent_id owner_user_id source_refs schedule))
        |> Map.put("participants", [
          %{"actor_type" => "user", "user_id" => "current", "role_label" => "user"},
          %{
            "actor_type" => "agent",
            "agent_id" => router_conv["router_agent_id"],
            "role_label" => "router"
          }
        ])

      {:ok, seed_un} =
        SalixIM.ConversationSeedInput.prepare(group, c.home, %{
          "created_at" => "2026-07-01T00:00:00Z",
          "conversation" => seed_conv,
          "messages" => [
            %{
              "client_request_id" => std_req_un,
              "actor_type" => "user",
              "user_id" => "current",
              "content" => [%{"type" => "text", "text" => "Seed squat attempt"}],
              "created_at" => "2026-07-01T00:00:01Z"
            }
          ]
        })

      assert {:error,
              {:conflict, "question-answer request identity is reserved for the verified owner"}} =
               ConversationServer.seed_group_conversation_transcript(group, c.home, seed_un)

      assert entry_of.(key_un)["state"] == "active"

      assert {:error, :not_found} =
               Conversations.get_group_conversation_message_id_by_client_request_id(
                 group,
                 c.home,
                 std_req_un
               )

      assert {:ok, %{"inserted" => true}} =
               RouterConversationInput.append_user_message(
                 group,
                 %{
                   "user_id" => c.user["id"],
                   "reply_to_message_id" => qid_un,
                   "client_request_id" => std_req_un,
                   "content" => [
                     %{"type" => "text", "text" => "Not now"},
                     %{
                       "type" => "question_answer",
                       "question_message_id" => qid_un,
                       "choice_ids" => ["dismiss"]
                     }
                   ]
                 },
                 comma_owner_interaction: true
               )

      assert entry_of.(key_un)["state"] == "handled"

      # Re-seeding a different payload against the committed slot returns :idempotency_conflict.
      assert {:error, {:conflict, "idempotency identity was already used for different content"}} =
               ConversationServer.seed_group_conversation_transcript(group, c.home, seed_un)

      # 9a. Rolling-upgrade identity: a pre-upgrade owner action_1 written with only the standard
      # `client_request_id = "question-answer:<qid>"` (no idempotency_key) deduplicates on retry
      # and blocks a later dismiss under a different client_request_id or custom idempotency_key.
      {card_old, key_old} = route_card.("cold", "Pre-upgrade action test", now_ms + 210_000)
      qid_old = card_old["message_id"]

      assert {:ok, %{"message_id" => old_act_id}} =
               ConversationServer.append_group_conversation_message(group, c.home, %{
                 :comma_owner_interaction => true,
                 "participant_id" => router_conv["user_participant_id"],
                 "actor_type" => "user",
                 "user_id" => c.user["id"],
                 "reply_to_message_id" => qid_old,
                 "client_request_id" => "question-answer:" <> qid_old,
                 "delivery_filter" => %{
                   "participant_ids" => [router_conv["router_participant_id"]]
                 },
                 "metadata" => %{"source" => "group_router"},
                 "content" => [
                   %{"type" => "text", "text" => "Open item"},
                   %{
                     "type" => "question_answer",
                     "question_message_id" => qid_old,
                     "choice_ids" => ["action_1"]
                   }
                 ]
               })

      assert {:ok, %{"inserted" => false, "message_id" => ^old_act_id}} =
               RouterConversationInput.append_user_message(
                 group,
                 %{
                   "user_id" => c.user["id"],
                   "reply_to_message_id" => qid_old,
                   "client_request_id" => "question-answer:" <> qid_old,
                   "content" => [
                     %{"type" => "text", "text" => "Open item"},
                     %{
                       "type" => "question_answer",
                       "question_message_id" => qid_old,
                       "choice_ids" => ["action_1"]
                     }
                   ]
                 },
                 comma_owner_interaction: true
               )

      for extra <- [
            %{"client_request_id" => "req-post-upgrade-dismiss"},
            %{
              "client_request_id" => "req-post-upgrade-dismiss-2",
              "idempotency_key" => "custom-idem-1"
            }
          ] do
        assert {:error, {:conflict, _}} =
                 RouterConversationInput.append_user_message(
                   group,
                   Map.merge(extra, %{
                     "user_id" => c.user["id"],
                     "reply_to_message_id" => qid_old,
                     "content" => [
                       %{"type" => "text", "text" => "Not now"},
                       %{
                         "type" => "question_answer",
                         "question_message_id" => qid_old,
                         "choice_ids" => ["dismiss"]
                       }
                     ]
                   }),
                   comma_owner_interaction: true
                 )

        assert entry_of.(key_old)["state"] == "active"
      end

      # 9b. Pre-reserve retry recovery using only legacy `client_request_id = "question-answer:<qid>"`,
      # plus transient question-lookup failure failing before append without duplicating.
      {card_rec, key_rec} = route_card.("crec", "Pre-reserve recovery test", now_ms + 240_000)
      qid_rec = card_rec["message_id"]

      assert {:ok, %{"message_id" => pre_msg_id}} =
               ConversationServer.append_group_conversation_message(group, c.home, %{
                 :comma_owner_interaction => true,
                 "participant_id" => router_conv["user_participant_id"],
                 "actor_type" => "user",
                 "user_id" => c.user["id"],
                 "reply_to_message_id" => qid_rec,
                 "client_request_id" => "question-answer:" <> qid_rec,
                 "delivery_filter" => %{"participant_ids" => []},
                 "metadata" => %{"source" => "group_router"},
                 "content" => [
                   %{"type" => "text", "text" => "Not now"},
                   %{
                     "type" => "question_answer",
                     "question_message_id" => qid_rec,
                     "choice_ids" => ["dismiss"]
                   }
                 ]
               })

      assert entry_of.(key_rec)["state"] == "active"
      {:ok, msgs_before_rec_fail} = Conversations.list_group_conversation_messages(group, c.home)

      assert {:error, :unavailable} =
               RouterConversationInput.append_user_message(
                 group,
                 %{
                   "user_id" => c.user["id"],
                   "client_request_id" => "req-rec-retry-different-id",
                   "reply_to_message_id" => qid_rec,
                   "content" => [
                     %{"type" => "text", "text" => "Not now"},
                     %{
                       "type" => "question_answer",
                       "question_message_id" => qid_rec,
                       "choice_ids" => ["dismiss"]
                     }
                   ]
                 },
                 comma_owner_interaction: true,
                 get_question_message: fn _, _, _ -> {:error, :unavailable} end
               )

      {:ok, msgs_after_rec_fail} = Conversations.list_group_conversation_messages(group, c.home)
      assert length(msgs_after_rec_fail) == length(msgs_before_rec_fail)
      assert entry_of.(key_rec)["state"] == "active"

      assert {:ok, %{"inserted" => false, "message_id" => ^pre_msg_id}} =
               RouterConversationInput.append_user_message(
                 group,
                 %{
                   "user_id" => c.user["id"],
                   "client_request_id" => "req-rec-retry-different-id",
                   "reply_to_message_id" => qid_rec,
                   "content" => [
                     %{"type" => "text", "text" => "Not now"},
                     %{
                       "type" => "question_answer",
                       "question_message_id" => qid_rec,
                       "choice_ids" => ["dismiss"]
                     }
                   ]
                 },
                 comma_owner_interaction: true
               )

      assert entry_of.(key_rec)["state"] == "handled"
      assert entry_of.(key_rec)["resolution"]["dismissed"] == true

      # 9c. First-attempt transient question-read failure inserts nothing and does not wake Router;
      # retrying preserves the caller's custom client_request_id while indexing under the canonical key.
      {card_flaky, key_flaky} = route_card.("cflk", "Transient read test", now_ms + 255_000)
      qid_flaky = card_flaky["message_id"]
      {:ok, msgs_before_flaky} = Conversations.list_group_conversation_messages(group, c.home)

      flaky_attrs = %{
        "user_id" => c.user["id"],
        "client_request_id" => "req-flaky-custom",
        "reply_to_message_id" => qid_flaky,
        "content" => [
          %{"type" => "text", "text" => "Not now"},
          %{
            "type" => "question_answer",
            "question_message_id" => qid_flaky,
            "choice_ids" => ["dismiss"]
          }
        ]
      }

      assert {:error, :unavailable} =
               RouterConversationInput.append_user_message(
                 group,
                 flaky_attrs,
                 comma_owner_interaction: true,
                 get_question_message: fn _, _, _ -> {:error, :unavailable} end
               )

      {:ok, msgs_after_flaky} = Conversations.list_group_conversation_messages(group, c.home)
      assert length(msgs_after_flaky) == length(msgs_before_flaky)
      assert entry_of.(key_flaky)["state"] == "active"

      assert {:ok, %{"inserted" => true, "message_id" => flaky_msg_id}} =
               RouterConversationInput.append_user_message(
                 group,
                 flaky_attrs,
                 comma_owner_interaction: true
               )

      {:ok, flaky_msg} = Conversations.get_group_conversation_message(group, c.home, flaky_msg_id)
      assert get_in(flaky_msg, ["delivery_filter", "participant_ids"]) == []
      assert flaky_msg["client_request_id"] == "req-flaky-custom"

      assert {:ok, ^flaky_msg_id} =
               Conversations.get_group_conversation_message_id_by_client_request_id(
                 group,
                 c.home,
                 "question-answer:" <> qid_flaky
               )

      assert entry_of.(key_flaky)["state"] == "handled"

      # 9d. On inserted: false retry, an existing committed record without the verified owner stamp
      # returns :conflict (never silent :ok), and a transient read failure propagates for retry.
      {card_pre_un, key_pre_un} =
        route_card.("cpun", "Unstamped retry conflict", now_ms + 270_000)

      qid_pre_un = card_pre_un["message_id"]

      assert {:ok, %{"message_id" => pre_un_msg_id}} =
               ConversationServer.append_group_conversation_message(group, c.home, %{
                 :comma_owner_interaction => true,
                 "participant_id" => router_conv["user_participant_id"],
                 "actor_type" => "user",
                 "user_id" => c.user["id"],
                 "reply_to_message_id" => qid_pre_un,
                 "client_request_id" => "question-answer:" <> qid_pre_un,
                 "delivery_filter" => %{"participant_ids" => []},
                 "metadata" => %{"source" => "group_router"},
                 "content" => [
                   %{"type" => "text", "text" => "Not now"},
                   %{
                     "type" => "question_answer",
                     "question_message_id" => qid_pre_un,
                     "choice_ids" => ["dismiss"]
                   }
                 ]
               })

      pre_un_attrs = %{
        "user_id" => c.user["id"],
        "client_request_id" => "question-answer:" <> qid_pre_un,
        "reply_to_message_id" => qid_pre_un,
        "content" => [
          %{"type" => "text", "text" => "Not now"},
          %{
            "type" => "question_answer",
            "question_message_id" => qid_pre_un,
            "choice_ids" => ["dismiss"]
          }
        ]
      }

      assert {:error, {:conflict, _}} =
               RouterConversationInput.append_user_message(
                 group,
                 pre_un_attrs,
                 comma_owner_interaction: true,
                 get_question_message: fn g, cid, mid ->
                   case Conversations.get_group_conversation_message(g, cid, mid) do
                     {:ok, msg} when mid == pre_un_msg_id ->
                       {:ok, Map.delete(msg, "owner_comma_interaction_v1")}

                     other ->
                       other
                   end
                 end
               )

      assert entry_of.(key_pre_un)["state"] == "active"

      assert {:error, :unavailable} =
               RouterConversationInput.append_user_message(
                 group,
                 pre_un_attrs,
                 comma_owner_interaction: true,
                 get_question_message: fn g, cid, mid ->
                   if mid == pre_un_msg_id,
                     do: {:error, :unavailable},
                     else: Conversations.get_group_conversation_message(g, cid, mid)
                 end
               )

      assert entry_of.(key_pre_un)["state"] == "active"

      assert {:ok, %{"inserted" => false, "message_id" => ^pre_un_msg_id}} =
               RouterConversationInput.append_user_message(
                 group,
                 pre_un_attrs,
                 comma_owner_interaction: true
               )

      assert entry_of.(key_pre_un)["state"] == "handled"

      # 9e. A verified owner's free-text `other` answer accompanied by a control command still
      # binds the canonical first-answer-wins identity (keeping command delivery silent), so a
      # later dismiss under a different client_request_id conflicts and leaves the matter active.
      {card_cmd, key_cmd} = route_card.("ccmd", "Command other answer test", now_ms + 285_000)
      qid_cmd = card_cmd["message_id"]

      assert {:ok, %{"inserted" => true, "message_id" => cmd_msg_id}} =
               RouterConversationInput.append_user_message(
                 group,
                 %{
                   "user_id" => c.user["id"],
                   "client_request_id" => "req-cmd-other-custom",
                   "reply_to_message_id" => qid_cmd,
                   "content" => [
                     %{"type" => "text", "text" => "<salix-command>help</salix-command>"},
                     %{
                       "type" => "question_answer",
                       "question_message_id" => qid_cmd,
                       "choice_ids" => [],
                       "other" => "Need help first"
                     }
                   ]
                 },
                 comma_owner_interaction: true
               )

      {:ok, cmd_msg} = Conversations.get_group_conversation_message(group, c.home, cmd_msg_id)
      assert get_in(cmd_msg, ["delivery_filter", "participant_ids"]) == []
      assert cmd_msg["client_request_id"] == "req-cmd-other-custom"

      assert {:ok, ^cmd_msg_id} =
               Conversations.get_group_conversation_message_id_by_client_request_id(
                 group,
                 c.home,
                 "question-answer:" <> qid_cmd
               )

      assert {:error, {:conflict, _}} =
               RouterConversationInput.append_user_message(
                 group,
                 %{
                   "user_id" => c.user["id"],
                   "client_request_id" => "req-cmd-dismiss-later",
                   "reply_to_message_id" => qid_cmd,
                   "content" => [
                     %{"type" => "text", "text" => "Not now"},
                     %{
                       "type" => "question_answer",
                       "question_message_id" => qid_cmd,
                       "choice_ids" => ["dismiss"]
                     }
                   ]
                 },
                 comma_owner_interaction: true
               )

      assert entry_of.(key_cmd)["state"] == "active"

      # 10. Post-reserve / pre-commit interrupted dismiss (home_message_id already nil, state handled,
      # pending present) replays cleanly via dismiss_mail_interaction_for_question, clears pending,
      # keeps generation and closed_at unchanged, and emits exactly one mail.handled app_event.
      {card_p, key_p} = route_card.("cpend", "Interrupted reserve test", now_ms + 300_000)
      qid_p = card_p["message_id"]
      req_p = "card-dismiss:" <> qid_p
      active_p = entry_of.(key_p)

      {:ok, conv_p} = Conversations.get_group_conversation_record(group, c.home)

      pending_cmd = %{
        "action" => "handled",
        "key" => key_p,
        "request_id" => req_p,
        "generation" => active_p["generation"],
        "resolution" => %{"dismissed" => true, "kind" => "card_dismissed"}
      }

      reserved_conv =
        MailInteraction.reserve(conv_p, c.user["id"], pending_cmd, now_ms + 301_000, "t-res")

      reserved_entry = MailInteraction.raw_entry(reserved_conv, key_p)
      assert reserved_entry["state"] == "handled"
      assert is_nil(reserved_entry["home_message_id"])
      assert is_map(reserved_entry["pending"])

      assert {:ok, _} =
               ConversationServer.update_group_conversation_metadata_key(
                 group,
                 c.home,
                 "mail_interactions",
                 get_in(reserved_conv, ["metadata", "mail_interactions"])
               )

      assert {:ok, finalized_p} =
               ConversationServer.dismiss_mail_interaction_for_question(
                 group,
                 c.home,
                 c.user["id"],
                 key_p,
                 qid_p,
                 "card_dismissed",
                 req_p,
                 router_conv["router_agent_id"]
               )

      assert finalized_p["state"] == "handled"
      assert finalized_p["generation"] == reserved_entry["generation"]
      assert finalized_p["resolution"]["closed_at"] == reserved_entry["resolution"]["closed_at"]

      {:ok, conv_after_p} = Conversations.get_group_conversation_record(group, c.home)
      assert is_nil(MailInteraction.raw_entry(conv_after_p, key_p)["pending"])

      assert {:ok, :noop} =
               ConversationServer.dismiss_mail_interaction_for_question(
                 group,
                 c.home,
                 c.user["id"],
                 key_p,
                 qid_p,
                 "card_dismissed",
                 req_p,
                 router_conv["router_agent_id"]
               )

      {:ok, all_msgs_p} = Conversations.list_group_conversation_messages(group, c.home)

      handled_events_p =
        Enum.filter(all_msgs_p, fn m ->
          m["kind"] == "app_event" and get_in(m, ["metadata", "event_type"]) == "mail.handled" and
            get_in(m, ["metadata", "mail_source"]) == key_p
        end)

      assert length(handled_events_p) == 1

      # 11. Rolling-deploy compatibility: an older actor passing `dismiss_for_question` without
      # `generation` straight to `MailInteraction.plan/4` rejects cleanly without mutating state,
      # and `MailInteraction.dismissed_resolution?/1` recovers `kind` if `dismissed` was stripped.
      assert {:error, :mail_source_changed} =
               MailInteraction.plan(
                 conv_after_p,
                 c.user["id"],
                 %{
                   "action" => "dismiss_for_question",
                   "key" => key_3,
                   "request_id" => "card-dismiss:" <> card_3["message_id"]
                 },
                 now_ms + 302_000
               )

      assert MailInteraction.dismissed_resolution?(%{"kind" => "card_dismissed"})
      assert MailInteraction.dismissed_resolution?(%{"kind" => "card_skipped"})

      refute MailInteraction.dismissed_resolution?(%{
               "advice_closed" => true,
               "kind" => "card_dismissed"
             })

      refute MailInteraction.dismissed_resolution?(%{"kind" => "resolved"})

      # 12. MemberPortrait.preload_missing_questions/3 loads scrolled-off agent cards so a dismiss
      # reply inside the 24-message tail is excluded from conversation and emitted as feedback.
      {card_pre, key_pre} = route_card.("cpre", "Scrolled card digest", now_ms + 360_000)
      qid_pre = card_pre["message_id"]
      active_pre = entry_of.(key_pre)

      for i <- 1..25 do
        assert {:ok, _} =
                 ConversationServer.append_group_conversation_message(group, c.home, %{
                   :comma_owner_interaction => true,
                   "participant_id" => router_conv["user_participant_id"],
                   "actor_type" => "user",
                   "user_id" => c.user["id"],
                   "client_request_id" => "req-filler-#{i}",
                   "delivery_filter" => %{"participant_ids" => []},
                   "metadata" => %{"source" => "group_router"},
                   "content" => [%{"type" => "text", "text" => "Filler note #{i}"}]
                 })
      end

      assert {:ok, _} =
               RouterConversationInput.append_user_message(
                 group,
                 %{
                   "user_id" => c.user["id"],
                   "reply_to_message_id" => qid_pre,
                   "client_request_id" => "question-answer:" <> qid_pre,
                   "content" => [
                     %{"type" => "text", "text" => "SkipScrolledCardUnique"},
                     %{
                       "type" => "question_answer",
                       "question_message_id" => qid_pre,
                       "choice_ids" => ["dismiss"]
                     }
                   ]
                 },
                 comma_owner_interaction: true
               )

      {:ok, tail_24} =
        Conversations.list_group_conversation_messages(group, c.home, tail: 24, limit: 24)

      refute Enum.any?(tail_24, &(&1["message_id"] == qid_pre))

      preloaded = CommaWeb.MemberPortrait.preload_missing_questions(group, c.home, tail_24)
      assert Enum.any?(preloaded, &(&1["message_id"] == qid_pre))

      assert [] ==
               CommaWeb.MemberPortrait.feedback_signals(
                 c.profile,
                 [],
                 %{key_pre => active_pre},
                 tail_24,
                 now_ms + 361_000
               )

      with_preload_signals =
        CommaWeb.MemberPortrait.feedback_signals(
          c.profile,
          [],
          %{key_pre => active_pre},
          preloaded ++ tail_24,
          now_ms + 361_000
        )

      assert Enum.any?(with_preload_signals, fn s ->
               s["signal"] == "dismissed_card" and s["subject"] =~ "Scrolled card digest"
             end)

      without_preload_conv =
        CommaWeb.MemberPortrait.input([], tail_24, [], "peng", [], %{})
        |> Map.get("conversation", [])

      with_preload_conv =
        CommaWeb.MemberPortrait.input([], preloaded ++ tail_24, [], "peng", [], %{})
        |> Map.get("conversation", [])

      assert inspect(without_preload_conv) =~ "SkipScrolledCardUnique"
      refute inspect(with_preload_conv) =~ "SkipScrolledCardUnique"
    end

    @tag :router_r3
    test "Slack thread identity converges root and replies onto one MailInteraction key and absorbs only repeats unless escalating",
         c do
      group = c.workspace["default_group_id"]
      now_dt = SystemsClock.utc_now()
      now_ms = DateTime.to_unix(now_dt, :millisecond)

      root_url = "https://acme.slack.com/archives/C0BEVT4QPC7/p1795000000000100"

      reply_1_url =
        "https://acme.slack.com/archives/C0BEVT4QPC7/p1795000005000200?thread_ts=1795000000.000100&cid=C0BEVT4QPC7"

      reply_2_url =
        "https://acme.slack.com/archives/C0BEVT4QPC7/p1795000009000300?cid=C0BEVT4QPC7&thread_ts=1795000000.000100"

      other_root_url = "https://acme.slack.com/archives/C0BEVT4QPC7/p1795000099000400"

      ref_root =
        CommaWeb.ProactiveRoutine.reference("src_slack", root_url, "", nil, nil, "v4:a", "slack")

      ref_r1 =
        CommaWeb.ProactiveRoutine.reference(
          "src_slack",
          reply_1_url,
          "",
          nil,
          nil,
          "v4:b",
          "slack"
        )

      ref_r2 =
        CommaWeb.ProactiveRoutine.reference(
          "src_slack",
          reply_2_url,
          "",
          nil,
          nil,
          "v4:c",
          "slack"
        )

      ref_other =
        CommaWeb.ProactiveRoutine.reference(
          "src_slack",
          other_root_url,
          "",
          nil,
          nil,
          "v4:d",
          "slack"
        )

      assert ref_root["source_ref"] == "slack:C0BEVT4QPC7/1795000000.000100"
      assert ref_r1["source_ref"] == ref_root["source_ref"]
      assert ref_r2["source_ref"] == ref_root["source_ref"]
      assert ref_other["source_ref"] == "slack:C0BEVT4QPC7/1795000099.000400"

      assert ref_root["observation_id"] == "v4:a"
      assert ref_r1["observation_id"] == "v4:b"
      assert ref_r2["observation_id"] == "v4:c"

      ref_no_version =
        CommaWeb.ProactiveRoutine.reference("src_slack", reply_1_url, "", nil, nil, nil, "slack")

      assert ref_no_version["source_ref"] == ref_root["source_ref"]
      assert ref_no_version["observation_id"] == "1795000005.000200"

      fallback_ref =
        CommaWeb.ProactiveRoutine.reference(
          "src_slack",
          "https://acme.slack.com/files/U1/F1",
          "",
          nil,
          nil,
          "v4:e",
          "slack"
        )

      assert String.starts_with?(fallback_ref["source_ref"], "routine:")

      # 1. Route root Slack post -> creates active automatic Home entry keyed by thread.
      root_item =
        insert_pending_item!(c.profile, "slack", root_url, %{
          "title" => "Deploy blocker",
          "excerpt" => "@peng please check deploy",
          "relationship" => "mentioned_you"
        })

      base_answer = %{
        "repeats" => false,
        "code" => false,
        "role" => "act",
        "link" => "named",
        "cost" => "Release blocked",
        "due" => nil,
        "reversible" => true,
        "decision" => "interrupt",
        "reason" => "Owner requested to check deploy",
        "message" => "Deploy 需要你确认。"
      }

      {:ok, {:handoff, d_root, msg_root}} =
        ProactiveCheck.decide(Map.put(base_answer, "id", root_item["id"]), root_item, now_dt)

      {:ok, _, snap_0} = ProactiveDirectHome.snapshot_history(group, c.home)
      {:ok, conv_0} = Conversations.get_group_conversation_record(group, c.home)

      assert {:ok, :routed} =
               ProactiveCheck.route_screened(
                 c.workspace,
                 c.ctx,
                 c.home,
                 c.profile,
                 conv_0,
                 [{d_root, {:ok, {:handoff, d_root, msg_root}}}],
                 now_ms,
                 3,
                 snapshot_tail_seq: snap_0
               )

      thread_key = MailInteraction.key("src_slack", "slack:C0BEVT4QPC7/1795000000.000100")
      {:ok, conv_1} = Conversations.get_group_conversation_record(group, c.home)

      assert conv_1 |> MailInteraction.entries() |> Map.fetch!(thread_key) |> Map.get("state") ==
               "active"

      {:ok, msgs_after_root} = Conversations.list_group_conversation_messages(group, c.home)

      # 2a. Non-duplicate reply in same active unacted thread (repeats: false) is NOT absorbed
      # and routes onto the same thread key in place (bumping generation).
      reply_1 =
        insert_pending_item!(c.profile, "slack", reply_1_url, %{
          "title" => "New certificate expiry in same thread",
          "excerpt" => "Separate request: TLS cert expires tonight, please renew",
          "relationship" => "replied_in_your_thread"
        })

      {:ok, {:handoff, d_r1, msg_r1}} =
        ProactiveCheck.decide(
          base_answer
          |> Map.put("id", reply_1["id"])
          |> Map.put("message", "同线程新请求：TLS 证书今晚过期，请续签。"),
          reply_1,
          now_dt
        )

      {:ok, _, snap_1} = ProactiveDirectHome.snapshot_history(group, c.home)

      assert {:ok, :routed} =
               ProactiveCheck.route_screened(
                 c.workspace,
                 c.ctx,
                 c.home,
                 c.profile,
                 conv_1,
                 [{d_r1, {:ok, {:handoff, d_r1, msg_r1}}}],
                 now_ms + 60_000,
                 3,
                 snapshot_tail_seq: snap_1
               )

      {:ok, conv_1b} = Conversations.get_group_conversation_record(group, c.home)
      entries_1b = MailInteraction.entries(conv_1b)
      assert map_size(entries_1b) == 1
      assert entries_1b[thread_key]["generation"] == 2
      assert Repo.get!(MemberSourceItem, reply_1["id"]).attention["outcome"] == "routed"

      {:ok, msgs_after_r1} = Conversations.list_group_conversation_messages(group, c.home)
      assert length(msgs_after_r1) > length(msgs_after_root)

      # 2b. Non-escalating repeat (repeats: true) on the same active unacted key IS absorbed.
      reply_repeat_url =
        "https://acme.slack.com/archives/C0BEVT4QPC7/p1795000007000250?thread_ts=1795000000.000100&cid=C0BEVT4QPC7"

      reply_repeat =
        insert_pending_item!(c.profile, "slack", reply_repeat_url, %{
          "title" => "Deploy blocker follow-up",
          "excerpt" => "+1 @lin",
          "relationship" => "replied_in_your_thread"
        })

      {:ok, {:handoff, d_rep, msg_rep}} =
        ProactiveCheck.decide(
          base_answer
          |> Map.put("id", reply_repeat["id"])
          |> Map.put("repeats", true),
          reply_repeat,
          now_dt
        )

      {:ok, _, snap_rep} = ProactiveDirectHome.snapshot_history(group, c.home)

      assert {:ok, :quiet} =
               ProactiveCheck.route_screened(
                 c.workspace,
                 c.ctx,
                 c.home,
                 c.profile,
                 conv_1b,
                 [{d_rep, {:ok, {:handoff, d_rep, msg_rep}}}],
                 now_ms + 90_000,
                 3,
                 snapshot_tail_seq: snap_rep
               )

      {:ok, msgs_after_rep} = Conversations.list_group_conversation_messages(group, c.home)
      assert length(msgs_after_rep) == length(msgs_after_r1)
      assert Repo.get!(MemberSourceItem, reply_repeat["id"]).attention["outcome"] == "duplicate"
      assert Repo.get!(MemberSourceItem, reply_repeat["id"]).attention["of"] == thread_key

      # 3. Escalating repeat (repeats: true, irreversible -> reserve, earlier due) in same thread
      # penetrates absorption and updates the SAME key in place.
      reply_2 =
        insert_pending_item!(c.profile, "slack", reply_2_url, %{
          "title" => "Deploy blocker urgent",
          "excerpt" => "Production outage if unfixed in 30m",
          "relationship" => "replied_in_your_thread"
        })

      escalated_answer =
        base_answer
        |> Map.put("id", reply_2["id"])
        |> Map.put("repeats", true)
        |> Map.put("reversible", false)
        |> Map.put("due", DateTime.to_iso8601(DateTime.add(now_dt, 1_800, :second)))
        |> Map.put("message", "Deploy 升级为紧急故障，30 分钟内需处理。")

      {:ok, {:handoff, d_r2, msg_r2}} =
        ProactiveCheck.decide(escalated_answer, reply_2, now_dt)

      {:ok, _, snap_2} = ProactiveDirectHome.snapshot_history(group, c.home)
      {:ok, conv_2} = Conversations.get_group_conversation_record(group, c.home)

      assert {:ok, :routed} =
               ProactiveCheck.route_screened(
                 c.workspace,
                 c.ctx,
                 c.home,
                 c.profile,
                 conv_2,
                 [{d_r2, {:ok, {:handoff, d_r2, msg_r2}}}],
                 now_ms + 120_000,
                 3,
                 snapshot_tail_seq: snap_2
               )

      {:ok, conv_3} = Conversations.get_group_conversation_record(group, c.home)
      entries_3 = MailInteraction.entries(conv_3)
      assert map_size(entries_3) == 1
      assert entries_3[thread_key]["generation"] == 3
      assert entries_3[thread_key]["pool"] == "reserve"

      # 4. Resent verification code in the same Gmail thread while first code is still active is NEVER absorbed.
      code_1 =
        insert_pending_item!(
          c.profile,
          "gmail",
          "https://mail.google.com/mail/u/0/#inbox/otp-1",
          %{
            "title" => "Your sign-in code",
            "excerpt" => "Code 111111",
            "relationship" => "awaiting_your_reply",
            "threadId" => "th_otp_shared",
            "messageId" => "msg_otp_1"
          }
        )

      code_answer_1 = %{
        "id" => code_1["id"],
        "repeats" => false,
        "code" => true,
        "role" => "act",
        "link" => "account",
        "cost" => "Sign-in expires",
        "due" => nil,
        "reversible" => true,
        "decision" => "interrupt",
        "reason" => "Fresh login code",
        "message" => "登录验证码：111111"
      }

      {:ok, {:handoff, d_c1, msg_c1}} = ProactiveCheck.decide(code_answer_1, code_1, now_dt)
      {:ok, _, snap_c1} = ProactiveDirectHome.snapshot_history(group, c.home)
      {:ok, conv_c1} = Conversations.get_group_conversation_record(group, c.home)

      assert {:ok, :routed} =
               ProactiveCheck.route_screened(
                 c.workspace,
                 c.ctx,
                 c.home,
                 c.profile,
                 conv_c1,
                 [{d_c1, {:ok, {:handoff, d_c1, msg_c1}}}],
                 now_ms + 180_000,
                 3,
                 snapshot_tail_seq: snap_c1
               )

      code_2 =
        insert_pending_item!(
          c.profile,
          "gmail",
          "https://mail.google.com/mail/u/0/#inbox/otp-2",
          %{
            "title" => "Your sign-in code",
            "excerpt" => "Code 222222",
            "relationship" => "awaiting_your_reply",
            "threadId" => "th_otp_shared",
            "messageId" => "msg_otp_2"
          }
        )

      code_answer_2 =
        code_answer_1
        |> Map.put("id", code_2["id"])
        |> Map.put("message", "登录验证码：222222")

      {:ok, {:handoff, d_c2, msg_c2}} = ProactiveCheck.decide(code_answer_2, code_2, now_dt)
      {:ok, _, snap_c2} = ProactiveDirectHome.snapshot_history(group, c.home)
      {:ok, conv_c2} = Conversations.get_group_conversation_record(group, c.home)

      assert {:ok, :routed} =
               ProactiveCheck.route_screened(
                 c.workspace,
                 c.ctx,
                 c.home,
                 c.profile,
                 conv_c2,
                 [{d_c2, {:ok, {:handoff, d_c2, msg_c2}}}],
                 now_ms + 240_000,
                 3,
                 snapshot_tail_seq: snap_c2
               )

      assert Repo.get!(MemberSourceItem, code_2["id"]).attention["outcome"] == "routed"

      # 5. Editing the same Slack message (identical URL/ts, new pool version) is NOT
      # swallowed by already_routed? and escalates onto the same thread key with a new request_id.
      edit_url = "https://acme.slack.com/archives/C0BEVT4QPC7/p1795000150000450"

      edit_item_v1 =
        insert_pending_item!(c.profile, "slack", edit_url, %{
          "title" => "Tomorrow check",
          "excerpt" => "明天看",
          "relationship" => "mentioned_you"
        })

      {:ok, {:handoff, d_edit1, msg_edit1}} =
        ProactiveCheck.decide(
          Map.put(base_answer, "id", edit_item_v1["id"]),
          edit_item_v1,
          now_dt
        )

      {:ok, _, snap_edit1} = ProactiveDirectHome.snapshot_history(group, c.home)
      {:ok, conv_edit1} = Conversations.get_group_conversation_record(group, c.home)

      assert {:ok, :routed} =
               ProactiveCheck.route_screened(
                 c.workspace,
                 c.ctx,
                 c.home,
                 c.profile,
                 conv_edit1,
                 [{d_edit1, {:ok, {:handoff, d_edit1, msg_edit1}}}],
                 now_ms + 300_000,
                 3,
                 snapshot_tail_seq: snap_edit1
               )

      edit_key = MailInteraction.key("src_slack", "slack:C0BEVT4QPC7/1795000150.000450")
      {:ok, conv_edit_mid} = Conversations.get_group_conversation_record(group, c.home)
      orig_edit_entry = conv_edit_mid |> MailInteraction.entries() |> Map.fetch!(edit_key)
      {:ok, msgs_before_edit} = Conversations.list_group_conversation_messages(group, c.home)

      assert {:ok, %{new: 0, changed: 1}} =
               MemberSourceItems.record(
                 c.profile.id,
                 %{
                   collected: %{
                     "src_slack" => %{
                       "toolkit" => "slack",
                       "app" => "Slack",
                       "items" => [
                         %{
                           "item_key" => edit_item_v1["record"].item_key,
                           "toolkit" => "slack",
                           "app" => "Slack",
                           "url" => edit_url,
                           "title" => "Tomorrow check",
                           "excerpt" => "线上故障，请立即回滚",
                           "relationship" => "mentioned_you"
                         }
                       ]
                     }
                   }
                 },
                 ["src_slack"],
                 DateTime.add(now_dt, 310, :second)
               )

      edit_rec_v2 = Repo.get!(MemberSourceItem, edit_item_v1["id"])

      edit_item_v2 =
        edit_item_v1
        |> Map.put("record", edit_rec_v2)
        |> Map.put("sourceVersion", edit_rec_v2.fingerprint)
        |> Map.put("excerpt", edit_rec_v2.excerpt)
        |> Map.put("arrivedAt", edit_rec_v2.changed_at)

      assert edit_item_v2["sourceVersion"] != edit_item_v1["sourceVersion"]

      refute ProactiveCheck.already_routed?(
               MailInteraction.entries(conv_edit_mid),
               MapSet.new(),
               edit_item_v2
             )

      escalated_edit_answer =
        Map.merge(base_answer, %{
          "id" => edit_item_v2["id"],
          "reversible" => false,
          "cost" => "Prod outage rollback needed now",
          "message" => "已编辑为线上故障，请立即回滚。"
        })

      {:ok, {:handoff, d_edit2, msg_edit2}} =
        ProactiveCheck.decide(escalated_edit_answer, edit_item_v2, now_dt)

      {:ok, _, snap_edit2} = ProactiveDirectHome.snapshot_history(group, c.home)

      assert {:ok, :routed} =
               ProactiveCheck.route_screened(
                 c.workspace,
                 c.ctx,
                 c.home,
                 c.profile,
                 conv_edit_mid,
                 [{d_edit2, {:ok, {:handoff, d_edit2, msg_edit2}}}],
                 now_ms + 320_000,
                 3,
                 snapshot_tail_seq: snap_edit2
               )

      {:ok, conv_edit_after} = Conversations.get_group_conversation_record(group, c.home)
      after_edit_entry = conv_edit_after |> MailInteraction.entries() |> Map.fetch!(edit_key)
      assert after_edit_entry["request_id"] != orig_edit_entry["request_id"]
      assert after_edit_entry["pool"] == "reserve"

      {:ok, msgs_after_edit} = Conversations.list_group_conversation_messages(group, c.home)

      direct_count = fn msgs ->
        Enum.count(msgs, &(get_in(&1, ["metadata", "proactive_direct"]) == true))
      end

      assert direct_count.(msgs_after_edit) == direct_count.(msgs_before_edit) + 1

      # 6. Rolling-deploy recovery: pre-deploy legacy `routine:<hash>` pending direct_home
      # entry is recovered under its legacy key (including when matched via `_prior_fps`)
      # without posting a duplicate Home message under the new `slack:` key.
      legacy_url = "https://acme.slack.com/archives/C0BEVT4QPC7/p1795000200000500"

      legacy_item =
        insert_pending_item!(c.profile, "slack", legacy_url, %{
          "title" => "Pre-deploy legacy pending",
          "excerpt" => "@peng legacy crash",
          "relationship" => "mentioned_you"
        })

      legacy_fp = "v3:pre-deploy-slack-fp"

      Repo.update_all(
        from(i in MemberSourceItem, where: i.id == ^legacy_item["id"]),
        set: [provider_ids: %{"_prior_fps" => [legacy_fp]}]
      )

      legacy_ref_str = CommaWeb.ProactiveRoutine.legacy_slack_source_ref("src_slack", legacy_url)
      legacy_key = MailInteraction.key("src_slack", legacy_ref_str)

      legacy_req =
        "check:" <>
          Base.encode16(:crypto.hash(:sha256, legacy_key <> legacy_fp), case: :lower)

      legacy_pending_cmd = %{
        "action" => "present",
        "automatic" => true,
        "pool" => "reserve",
        "urgency" => "high",
        "assessment" => %{"role" => "act", "reversible" => false, "cost" => "Urgent"},
        "key" => legacy_key,
        "request_id" => legacy_req,
        "account_id" => "src_slack",
        "thread_id" => legacy_ref_str,
        "subject" => "Pre-deploy legacy pending",
        "source_url" => legacy_url,
        "text" => "旧版本中断的直发提醒。",
        "direct_home" => %{
          "content" => [%{"type" => "text", "text" => "旧版本中断的直发提醒。"}],
          "metadata" => %{"proactive_direct" => true, "proactive_pool" => "reserve"},
          "kind" => "reserve",
          "reason" => "Urgent",
          "client_request_prefix" => "proactive-direct:",
          "context_key_prefix" => "proactive-direct-ctx:",
          "event_type" => "proactive_direct_notified",
          "advise_router" => false,
          "router_context" => %{}
        }
      }

      {:ok, conv_before_legacy} = Conversations.get_group_conversation_record(group, c.home)
      existing_entries = MailInteraction.entries(conv_before_legacy)
      {:ok, msgs_before_legacy} = Conversations.list_group_conversation_messages(group, c.home)

      pending_legacy_entry = %{
        "owner_id" => c.user["id"],
        "account_id" => "src_slack",
        "thread_id" => legacy_ref_str,
        "message_id" => legacy_fp,
        "source_url" => legacy_url,
        "subject" => "Pre-deploy legacy pending",
        "automatic" => true,
        "pool" => "reserve",
        "assessment" => %{"role" => "act", "reversible" => false, "cost" => "Urgent"},
        "decision" => %{"decision" => "notify", "reason" => "Urgent"},
        "request_id" => legacy_req,
        "generation" => 1,
        "state" => "active",
        "pending" => %{"command" => legacy_pending_cmd}
      }

      assert {:ok, _} =
               ConversationServer.update_group_conversation_metadata_key(
                 group,
                 c.home,
                 "mail_interactions",
                 Map.put(existing_entries, legacy_key, pending_legacy_entry)
               )

      # Older direct commands kept the observation only on the reservation.
      owner = c.user["id"]

      assert {:ok, _} =
               ConversationServer.configure_proactive(group, c.home, owner, false, "legacy-off")

      assert {:ok, :off} = ProactiveCheck.consume(c.workspace, c.ctx, c.home, c.profile)

      assert current_entry(%{ctx: c.ctx, home: c.home, key: legacy_key})["pending"]["command"] ==
               legacy_pending_cmd

      assert {:ok, _} =
               ConversationServer.configure_proactive(group, c.home, owner, true, "legacy-on")

      assert {:ok, :routed} = ProactiveCheck.consume(c.workspace, c.ctx, c.home, c.profile)

      {:ok, conv_after_legacy} = Conversations.get_group_conversation_record(group, c.home)
      entries_after_legacy = MailInteraction.entries(conv_after_legacy)
      assert entries_after_legacy[legacy_key]["state"] == "active"
      assert is_nil(entries_after_legacy[legacy_key]["pending"])

      new_slack_key = MailInteraction.key("src_slack", "slack:C0BEVT4QPC7/1795000200.000500")
      refute Map.has_key?(entries_after_legacy, new_slack_key)
      assert Repo.get!(MemberSourceItem, legacy_item["id"]).attention["outcome"] == "routed"

      {:ok, msgs_after_legacy} = Conversations.list_group_conversation_messages(group, c.home)
      assert direct_count.(msgs_after_legacy) == direct_count.(msgs_before_legacy) + 1

      # Re-checking the same item after commit sees already_routed? via legacy_key + _prior_fps.
      reloaded_legacy =
        Map.put(legacy_item, "record", Repo.get!(MemberSourceItem, legacy_item["id"]))

      assert ProactiveCheck.already_routed?(entries_after_legacy, MapSet.new(), reloaded_legacy)

      # 6b. New `slack:` key F -> G silent rebase after crash recovers the original pending
      # command under the same `slack:` key once and settles the pool item.
      rebased_url = "https://acme.slack.com/archives/C0BEVT4QPC7/p1795000250000510"

      rebased_item =
        insert_pending_item!(c.profile, "slack", rebased_url, %{
          "title" => "Rebased slack pending",
          "excerpt" => "@peng please review",
          "relationship" => "mentioned_you"
        })

      old_fp = "v3:pre-rebase-slack-fp-F"

      Repo.update_all(
        from(i in MemberSourceItem, where: i.id == ^rebased_item["id"]),
        set: [provider_ids: %{"_prior_fps" => [old_fp]}]
      )

      rebased_thread_ref = "slack:C0BEVT4QPC7/1795000250.000510"
      rebased_key = MailInteraction.key("src_slack", rebased_thread_ref)

      rebased_req =
        "check:" <>
          Base.encode16(:crypto.hash(:sha256, rebased_key <> old_fp), case: :lower)

      rebased_cmd = %{
        "action" => "present",
        "automatic" => true,
        "pool" => "reserve",
        "urgency" => "high",
        "assessment" => %{"role" => "act", "reversible" => false, "cost" => "Urgent"},
        "key" => rebased_key,
        "request_id" => rebased_req,
        "account_id" => "src_slack",
        "thread_id" => rebased_thread_ref,
        "message_id" => old_fp,
        "source_url" => rebased_url,
        "subject" => "Rebased slack pending",
        "text" => "静默重算指纹后恢复原待发命令。",
        "direct_home" => %{
          "content" => [%{"type" => "text", "text" => "静默重算指纹后恢复原待发命令。"}],
          "metadata" => %{"proactive_direct" => true, "proactive_pool" => "reserve"},
          "kind" => "reserve",
          "reason" => "Urgent",
          "client_request_prefix" => "proactive-direct:",
          "context_key_prefix" => "proactive-direct-ctx:",
          "event_type" => "proactive_direct_notified",
          "advise_router" => false,
          "router_context" => %{}
        }
      }

      {:ok, conv_before_rebased} = Conversations.get_group_conversation_record(group, c.home)
      {:ok, msgs_before_rebased} = Conversations.list_group_conversation_messages(group, c.home)

      pending_rebased_entry = %{
        "owner_id" => c.user["id"],
        "account_id" => "src_slack",
        "thread_id" => rebased_thread_ref,
        "message_id" => old_fp,
        "source_url" => rebased_url,
        "subject" => "Rebased slack pending",
        "automatic" => true,
        "pool" => "reserve",
        "assessment" => %{"role" => "act", "reversible" => false, "cost" => "Urgent"},
        "decision" => %{"decision" => "notify", "reason" => "Urgent"},
        "request_id" => rebased_req,
        "generation" => 1,
        "state" => "active",
        "pending" => %{"command" => rebased_cmd}
      }

      assert {:ok, _} =
               ConversationServer.update_group_conversation_metadata_key(
                 group,
                 c.home,
                 "mail_interactions",
                 Map.put(
                   MailInteraction.entries(conv_before_rebased),
                   rebased_key,
                   pending_rebased_entry
                 )
               )

      assert {:ok, :routed} = ProactiveCheck.consume(c.workspace, c.ctx, c.home, c.profile)

      {:ok, conv_after_rebased} = Conversations.get_group_conversation_record(group, c.home)
      entries_after_rebased = MailInteraction.entries(conv_after_rebased)
      assert entries_after_rebased[rebased_key]["state"] == "active"
      assert is_nil(entries_after_rebased[rebased_key]["pending"])
      assert entries_after_rebased[rebased_key]["message_id"] == old_fp
      assert Repo.get!(MemberSourceItem, rebased_item["id"]).attention["outcome"] == "routed"

      {:ok, msgs_after_rebased} = Conversations.list_group_conversation_messages(group, c.home)
      assert direct_count.(msgs_after_rebased) == direct_count.(msgs_before_rebased) + 1

      reloaded_rebased =
        Map.put(rebased_item, "record", Repo.get!(MemberSourceItem, rebased_item["id"]))

      assert ProactiveCheck.already_routed?(entries_after_rebased, MapSet.new(), reloaded_rebased)

      # 6c. Coexisting legacy `routine:` pending for A and active `slack:` entry for B
      # in the same thread recovers A under its legacy key without touching B.
      co_root_ts = "1795000260.000520"
      co_url_a = "https://acme.slack.com/archives/C0BEVT4QPC7/p1795000260000520"

      co_url_b =
        "https://acme.slack.com/archives/C0BEVT4QPC7/p1795000265000521?thread_ts=#{co_root_ts}&cid=C0BEVT4QPC7"

      co_item_a =
        insert_pending_item!(c.profile, "slack", co_url_a, %{
          "title" => "Coexisting legacy A",
          "excerpt" => "@peng legacy A",
          "relationship" => "mentioned_you"
        })

      co_fp_a = "v3:coexist-legacy-a"

      Repo.update_all(
        from(i in MemberSourceItem, where: i.id == ^co_item_a["id"]),
        set: [provider_ids: %{"_prior_fps" => [co_fp_a]}]
      )

      co_legacy_ref_a = CommaWeb.ProactiveRoutine.legacy_slack_source_ref("src_slack", co_url_a)
      co_legacy_key_a = MailInteraction.key("src_slack", co_legacy_ref_a)
      co_thread_ref = "slack:C0BEVT4QPC7/#{co_root_ts}"
      co_new_key = MailInteraction.key("src_slack", co_thread_ref)

      co_req_a =
        "check:" <>
          Base.encode16(:crypto.hash(:sha256, co_legacy_key_a <> co_fp_a), case: :lower)

      co_cmd_a = %{
        "action" => "present",
        "automatic" => true,
        "pool" => "reserve",
        "urgency" => "high",
        "assessment" => %{"role" => "act", "reversible" => false, "cost" => "Urgent"},
        "key" => co_legacy_key_a,
        "request_id" => co_req_a,
        "account_id" => "src_slack",
        "thread_id" => co_legacy_ref_a,
        "message_id" => co_fp_a,
        "source_url" => co_url_a,
        "subject" => "Coexisting legacy A",
        "text" => "共存线程中恢复旧键 A。",
        "direct_home" => %{
          "content" => [%{"type" => "text", "text" => "共存线程中恢复旧键 A。"}],
          "metadata" => %{"proactive_direct" => true, "proactive_pool" => "reserve"},
          "kind" => "reserve",
          "reason" => "Urgent",
          "client_request_prefix" => "proactive-direct:",
          "context_key_prefix" => "proactive-direct-ctx:",
          "event_type" => "proactive_direct_notified",
          "advise_router" => false,
          "router_context" => %{}
        }
      }

      co_entry_a = %{
        "owner_id" => c.user["id"],
        "account_id" => "src_slack",
        "thread_id" => co_legacy_ref_a,
        "message_id" => co_fp_a,
        "source_url" => co_url_a,
        "subject" => "Coexisting legacy A",
        "automatic" => true,
        "pool" => "reserve",
        "assessment" => %{"role" => "act", "reversible" => false, "cost" => "Urgent"},
        "decision" => %{"decision" => "notify", "reason" => "Urgent"},
        "request_id" => co_req_a,
        "generation" => 1,
        "state" => "active",
        "pending" => %{"command" => co_cmd_a}
      }

      co_entry_b = %{
        "owner_id" => c.user["id"],
        "account_id" => "src_slack",
        "thread_id" => co_thread_ref,
        "message_id" => "v3:coexist-new-b",
        "source_url" => co_url_b,
        "subject" => "Coexisting new B",
        "automatic" => true,
        "pool" => "ordinary",
        "decision" => %{"decision" => "notify", "reason" => "Reply B"},
        "request_id" => "req:coexist-b",
        "generation" => 1,
        "state" => "active"
      }

      {:ok, conv_before_co} = Conversations.get_group_conversation_record(group, c.home)
      {:ok, msgs_before_co} = Conversations.list_group_conversation_messages(group, c.home)

      assert {:ok, _} =
               ConversationServer.update_group_conversation_metadata_key(
                 group,
                 c.home,
                 "mail_interactions",
                 conv_before_co
                 |> MailInteraction.entries()
                 |> Map.put(co_legacy_key_a, co_entry_a)
                 |> Map.put(co_new_key, co_entry_b)
               )

      assert {:ok, :routed} = ProactiveCheck.consume(c.workspace, c.ctx, c.home, c.profile)

      {:ok, conv_after_co} = Conversations.get_group_conversation_record(group, c.home)
      entries_after_co = MailInteraction.entries(conv_after_co)
      assert entries_after_co[co_legacy_key_a]["state"] == "active"
      assert is_nil(entries_after_co[co_legacy_key_a]["pending"])
      assert entries_after_co[co_new_key] == co_entry_b
      assert Repo.get!(MemberSourceItem, co_item_a["id"]).attention["outcome"] == "routed"

      {:ok, msgs_after_co} = Conversations.list_group_conversation_messages(group, c.home)
      assert direct_count.(msgs_after_co) == direct_count.(msgs_before_co) + 1

      # 6d. When automatic messages are turned off, a legacy `routine:` pending direct_home
      # item is NOT settled as `off` and its pending entry stays intact without replay.
      off_url = "https://acme.slack.com/archives/C0BEVT4QPC7/p1795000270000530"

      off_item =
        insert_pending_item!(c.profile, "slack", off_url, %{
          "title" => "Legacy pending while off",
          "excerpt" => "@peng while off",
          "relationship" => "mentioned_you"
        })

      off_fp = "v3:legacy-off-fp"

      Repo.update_all(
        from(i in MemberSourceItem, where: i.id == ^off_item["id"]),
        set: [provider_ids: %{"_prior_fps" => [off_fp]}]
      )

      off_legacy_ref = CommaWeb.ProactiveRoutine.legacy_slack_source_ref("src_slack", off_url)
      off_legacy_key = MailInteraction.key("src_slack", off_legacy_ref)

      off_pending_entry = %{
        "owner_id" => c.user["id"],
        "account_id" => "src_slack",
        "thread_id" => off_legacy_ref,
        "message_id" => off_fp,
        "source_url" => off_url,
        "subject" => "Legacy pending while off",
        "automatic" => true,
        "pool" => "reserve",
        "generation" => 1,
        "state" => "active",
        "pending" => %{
          "command" => %{
            "action" => "present",
            "automatic" => true,
            "key" => off_legacy_key,
            "direct_home" => %{"content" => [%{"type" => "text", "text" => "不应重放"}]}
          }
        }
      }

      {:ok, conv_before_off} = Conversations.get_group_conversation_record(group, c.home)
      {:ok, msgs_before_off} = Conversations.list_group_conversation_messages(group, c.home)

      assert {:ok, _} =
               ConversationServer.update_group_conversation_metadata_key(
                 group,
                 c.home,
                 "mail_interactions",
                 Map.put(
                   MailInteraction.entries(conv_before_off),
                   off_legacy_key,
                   off_pending_entry
                 )
               )

      assert {:ok, %{"enabled" => false}} =
               ConversationServer.configure_proactive(
                 group,
                 c.home,
                 c.user["id"],
                 false,
                 "disable-auto-legacy-off"
               )

      assert {:ok, :off} = ProactiveCheck.consume(c.workspace, c.ctx, c.home, c.profile)

      assert is_nil(Repo.get!(MemberSourceItem, off_item["id"]).attention["outcome"])
      {:ok, conv_after_off} = Conversations.get_group_conversation_record(group, c.home)
      assert is_map(MailInteraction.raw_entry(conv_after_off, off_legacy_key)["pending"])
      {:ok, msgs_after_off} = Conversations.list_group_conversation_messages(group, c.home)
      assert direct_count.(msgs_after_off) == direct_count.(msgs_before_off)

      # Re-enable automatic messages so subsequent assertions run normally.
      assert {:ok, %{"enabled" => true}} =
               ConversationServer.configure_proactive(
                 group,
                 c.home,
                 c.user["id"],
                 true,
                 "reenable-auto-legacy-off"
               )

      # 7. Real RecommendationSourceContext.attach near the 1,200-byte cutoff produces
      # truncated `next` fragments (`\nnex`) that still keep the Slack fingerprint stable.
      long_prev = %{"text" => String.duplicate("a", 1_126), "ts" => "1795000001.000100"}

      ctx_without_next =
        %{"sender" => "alice", "previous" => long_prev}
        |> CommaWeb.RecommendationSourceContext.attach(
          ~w(sender previous_2 previous next next_2),
          "search_neighbors"
        )
        |> Map.fetch!("context")

      ctx_with_next =
        %{
          "sender" => "alice",
          "previous" => long_prev,
          "next" => %{"text" => "chatter", "ts" => "1795000009.000100"}
        }
        |> CommaWeb.RecommendationSourceContext.attach(
          ~w(sender previous_2 previous next next_2),
          "search_neighbors"
        )
        |> Map.fetch!("context")

      assert ctx_without_next["truncated"] == false
      assert ctx_with_next["truncated"] == true
      assert ctx_with_next["text"] != ctx_without_next["text"]
      assert String.ends_with?(ctx_with_next["text"], "\nnex")
      refute ctx_with_next["text"] =~ "next: "

      trunc_item = fn ctx_map ->
        %{
          "item_key" => "sl-trunc-boundary",
          "toolkit" => "slack",
          "app" => "Slack",
          "url" => "https://acme.slack.com/archives/C0BEVT4QPC7/p1795000300000600",
          "title" => "Need sign-off",
          "excerpt" => "Need sign-off",
          "relationship" => "mentioned_you",
          "context" => ctx_map,
          "facts" => %{"ts" => "1795000300.000600"}
        }
      end

      assert {:ok, %{new: 1, changed: 0}} =
               MemberSourceItems.record(
                 c.profile.id,
                 %{
                   collected: %{
                     "src_slack" => %{
                       "toolkit" => "slack",
                       "app" => "Slack",
                       "items" => [trunc_item.(ctx_without_next)]
                     }
                   }
                 },
                 ["src_slack"],
                 DateTime.add(now_dt, 60, :second)
               )

      assert {:ok, %{new: 0, changed: 0}} =
               MemberSourceItems.record(
                 c.profile.id,
                 %{
                   collected: %{
                     "src_slack" => %{
                       "toolkit" => "slack",
                       "app" => "Slack",
                       "items" => [trunc_item.(ctx_with_next)]
                     }
                   }
                 },
                 ["src_slack"],
                 DateTime.add(now_dt, 120, :second)
               )
    end
  end

  test "a verified skip checks the full sensitive subject before and after Home eviction", c do
    for prefix <- [116, 125] do
      {home, item, at} = skipped_slack_card(c, String.duplicate("a", prefix) <> "银行账单已生成")
      ms = DateTime.to_unix(at, :millisecond)
      full = evict_cards(c, home, ms)
      assert map_size(MailInteraction.entries(full)) == 128
      refute MailInteraction.raw_entry(full, ProactiveCheck.Closure.item_key(item))

      signals = fn conversation ->
        CommaWeb.MemberPortrait.feedback_signals(
          c.profile,
          [],
          MailInteraction.entries(conversation),
          [],
          ms,
          conversation: conversation
        )
        |> CommaWeb.MemberPortrait.filter_feedback_signals_with_jev(%{})
      end

      assert {signals.(home), signals.(full)} == {[], []}
      assert [] == signals.(update_in(home, ["metadata"], &Map.delete(&1, "proactive")))

      assert [%{"action" => "skipped"} = receipt] =
               MailInteraction.card_feedback(full, c.user["id"], ms)

      refute Map.has_key?(receipt, "subject")
      refute Map.has_key?(receipt, "source_url")
      refute Map.has_key?(receipt, "channel")
    end
  end

  test "screening recognizes a migrated Slack observation after Home eviction", c do
    {home, item, at} = skipped_slack_card(c, "Review request")
    full = evict_cards(c, home, DateTime.to_unix(at, :millisecond))
    refute MailInteraction.raw_entry(full, ProactiveCheck.Closure.item_key(item))
    assert ProactiveCheck.already_routed?(MailInteraction.entries(home), MapSet.new(), item)

    context =
      CommaWeb.ProactiveOwnerContext.load(c.workspace, c.ctx, c.home, c.profile, full, at)
      |> CommaWeb.ProactiveOwnerContext.to_pipeline_ctx([])

    screen = feedback_screen(at)
    {system, prefix, prior} = screen.(item, Map.delete(context, :card_feedback))
    assert {^system, ^prefix, ^prior} = screen.(%{item | "sourceId" => "another"}, context)

    changed = %{
      item
      | "excerpt" => "The deadline moved to today.",
        "sourceVersion" => "v4:changed",
        "record" => %MemberSourceItem{provider_ids: %{}}
    }

    refute ProactiveCheck.already_routed?(MailInteraction.entries(home), MapSet.new(), changed)
    assert {^system, ^prefix, newer} = screen.(changed, context)
    assert newer["homeCard"]["sameObservation"] == false

    reply = %{
      item
      | "url" =>
          "https://acme.slack.com/archives/C0BEVT4QPC7/p1795000005000200?thread_ts=1795000000.000100&cid=C0BEVT4QPC7"
    }

    assert ProactiveCheck.Closure.item_key(reply) == ProactiveCheck.Closure.item_key(item)
    refute ProactiveCheck.already_routed?(MailInteraction.entries(home), MapSet.new(), reply)
    assert {^system, ^prefix, other} = screen.(reply, context)
    assert other["homeCard"]["sameObservation"] == false

    assert {^system, ^prefix, migrated} = screen.(item, context)
    assert migrated["homeCard"]["sameObservation"] == true
  end

  defp skipped_slack_card(c, subject) do
    at = SystemsClock.utc_now()
    ms = DateTime.to_unix(at, :millisecond)

    item = %{
      "id" => "mention",
      "toolkit" => "slack",
      "sourceId" => "src_slack",
      "url" => "https://acme.slack.com/archives/C0BEVT4QPC7/p1795000000000100",
      "sourceVersion" => "v3:sample",
      "record" => %MemberSourceItem{provider_ids: %{"_prior_fps" => ["v2:sample"]}},
      "relationship" => "mentioned_you",
      "title" => subject,
      "excerpt" => "Please approve the release.",
      "arrivedAt" => at
    }

    key = ProactiveCheck.Closure.item_key(item)

    active = %{
      "owner_id" => c.user["id"],
      "state" => "active",
      "automatic" => true,
      "account_id" => item["sourceId"],
      "message_id" => "v2:sample",
      "source_url" => item["url"],
      "subject" => subject,
      "channel" => "review",
      "generation" => 1,
      "home_message_id" => "q1",
      "assessment" => %{"reversible" => true},
      "pool" => "ordinary"
    }

    command = %{
      "action" => "handled",
      "key" => key,
      "request_id" => "card-dismiss:q1",
      "generation" => 1,
      "resolution" => %{"kind" => "card_skipped", "dismissed" => true}
    }

    home = MailInteraction.commit(%{}, key, active, "t", ms)
    pending = MailInteraction.reserve(home, c.user["id"], command, ms, "t", verified_card: true)
    final = MailInteraction.raw_entry(pending, key) |> Map.delete("pending")
    {MailInteraction.commit(pending, key, final, "t", ms), item, at}
  end

  defp evict_cards(c, home, ms) do
    Enum.reduce(1..128, home, fn n, conv ->
      key = MailInteraction.key("other", "thread-#{n}")
      active = %{"owner_id" => c.user["id"], "state" => "active", "changed_at" => ms}
      MailInteraction.commit(conv, key, active, "t", ms)
    end)
  end

  defp feedback_screen(at) do
    ms = DateTime.to_unix(at, :millisecond)
    parent = self()

    ports = %{
      clock: %{now_ms: ms, at: at, monotonic_ms: fn -> 1_000 end},
      llm: fn input, _opts ->
        [system, prefix, %{runtime_trailing: true, content: tail}] =
          CommaWeb.RecommendationRenderer.attention_messages(input, "en", "UTC", at)

        [candidate] = Jason.decode!(tail)["candidates"]
        send(parent, {:screen, system, prefix, candidate["priorAttention"]})

        {:ok,
         %{
           "id" => candidate["id"],
           "decision" => "interrupt",
           "role" => "act",
           "link" => "named",
           "code" => false,
           "cost" => "Release blocked",
           "due" => nil,
           "reversible" => false,
           "repeats" => false,
           "reason" => "New risk",
           "message" => "Please approve now."
         }}
      end
    }

    fn candidate, ctx ->
      result = ProactiveCheck.Pipeline.run([candidate], ctx, ports)
      assert [{_, {:ok, {:handoff, _, _}}}] = result.screened
      assert_received {:screen, system, prefix, prior}
      {system, prefix, prior}
    end
  end

  defp assert_evicted_feedback(c, home, closed_key, skipped_key, skipped) do
    at = DateTime.add(SystemsClock.utc_now(), 60, :second)
    ms = DateTime.to_unix(at, :millisecond)

    full = evict_cards(c, home, ms)
    entries = MailInteraction.entries(full)
    assert MailInteraction.interaction_receipts(full, c.user["id"], ms) == []
    assert MailInteraction.active_scope_rules(full, c.user["id"]) == %{}
    assert map_size(entries) == 128
    refute entries[closed_key] || entries[skipped_key]

    subjects = fn conversation ->
      CommaWeb.MemberPortrait.feedback_signals(
        c.profile,
        [],
        MailInteraction.entries(conversation),
        [],
        ms,
        conversation: conversation
      )
      |> Enum.filter(&(&1["signal"] == "dismissed_card"))
      |> Enum.map(& &1["subject"])
      |> Enum.sort()
    end

    feedback = subjects.(full)

    context =
      CommaWeb.ProactiveOwnerContext.load(c.workspace, c.ctx, c.home, c.profile, full, at)
      |> CommaWeb.ProactiveOwnerContext.to_pipeline_ctx([])

    item = %{
      "id" => "review",
      "toolkit" => "github",
      "sourceId" => skipped["account_id"],
      "url" => skipped["source_url"],
      "sourceVersion" => "new-risk",
      "relationship" => "mentioned_you",
      "title" => "Approval needed now",
      "excerpt" => "Release blocked. Please approve.",
      "priorAttention" => %{"wakeReason" => "due_wakeup"},
      "arrivedAt" => at
    }

    assert ProactiveCheck.Closure.item_key(item) == skipped_key
    screen = feedback_screen(at)
    {system, prefix, prior} = screen.(item, Map.delete(context, :card_feedback))
    assert {^system, ^prefix, ^prior} = screen.(%{item | "sourceId" => "other"}, context)
    assert {^system, ^prefix, ^prior} = screen.(%{item | "url" => item["url"] <> "0"}, context)
    assert {^system, ^prefix, matched} = screen.(item, context)
    assert Map.delete(matched, "homeCard") == prior

    assert {^system, ^prefix, repeat} =
             screen.(%{item | "sourceVersion" => skipped["message_id"]}, context)

    assert repeat["homeCard"]["sameObservation"] == true

    assert {feedback, matched["homeCard"]} ==
             {["Partner newsletter", "Weekly digest approval"],
              %{
                "action" => "skipped",
                "at" => skipped["changed_at"],
                "sameObservation" => false,
                "appliesTo" => "repeat_only"
              }}

    assert subjects.(home) == feedback
  end

  defp insert_pending_item!(profile, toolkit, url, attrs) do
    [item] = insert_pending_items!(profile, toolkit, [{url, attrs}])
    item
  end

  defp insert_pending_items!(profile, toolkit, specs) do
    source_id = "src_#{toolkit}"
    now = SystemsClock.utc_now()

    sources =
      [
        %{"connectionId" => source_id, "toolkit" => toolkit, "enabled" => true}
        | Enum.reject(profile.sources || [], &(&1["connectionId"] == source_id))
      ]

    _profile =
      Repo.update!(Ecto.Changeset.change(profile, sources: sources, relevance_mode: "member"))

    assert {:ok, _} =
             MemberSourceItems.record(
               profile.id,
               %{
                 collected: %{
                   source_id => %{
                     "toolkit" => toolkit,
                     "app" => String.capitalize(toolkit),
                     "items" => []
                   }
                 }
               },
               [source_id],
               now
             )

    raw_items =
      Enum.map(specs, fn {url, attrs} ->
        %{
          "item_key" => Base.encode16(:crypto.hash(:sha256, url), case: :lower),
          "toolkit" => toolkit,
          "app" => String.capitalize(toolkit),
          "url" => url,
          "title" => attrs["title"] || "Item",
          "excerpt" => attrs["excerpt"] || "Needs attention",
          "relationship" => attrs["relationship"] || "mentioned_you",
          "facts" => attrs["facts"] || %{},
          "context" => attrs["context"] || %{}
        }
      end)

    assert {:ok, _} =
             MemberSourceItems.record(
               profile.id,
               %{
                 collected: %{
                   source_id => %{
                     "toolkit" => toolkit,
                     "app" => String.capitalize(toolkit),
                     "items" => raw_items
                   }
                 }
               },
               [source_id],
               DateTime.add(now, 1, :second)
             )

    Enum.map(specs, fn {url, attrs} ->
      record =
        Repo.one!(
          from(i in MemberSourceItem,
            where: i.profile_id == ^profile.id and i.url == ^url
          )
        )

      Map.merge(
        %{
          "id" => record.id,
          "record" => record,
          "sourceId" => source_id,
          "sourceVersion" => record.fingerprint,
          "toolkit" => toolkit,
          "app" => String.capitalize(toolkit),
          "url" => url,
          "arrivedAt" => record.changed_at,
          "promptContext" => record.prompt_context || ""
        },
        attrs
      )
    end)
  end

  defp bind_telegram!(workspace, owner_id, telegram_user_id) do
    assert {:ok, connect} =
             ProviderConnects.ensure_managed_telegram_im_connect(
               workspace["salix_tenant_id"],
               workspace["default_group_id"],
               %{"bot_token" => "test-telegram-token", "telegram_user_id" => telegram_user_id}
             )

    assert {:ok, _} =
             TelegramLinks.put_managed_link(
               owner_id,
               workspace["id"],
               %{"id" => telegram_user_id, "username" => "peng"},
               connect["connect_id"]
             )

    assert :ok =
             ProviderConnects.activate_managed_telegram_im_connect(
               workspace["salix_tenant_id"],
               workspace["default_group_id"],
               connect["connect_id"]
             )

    connect["connect_id"]
  end

  defp fallback_jobs do
    Repo.all(
      from(j in Oban.Job,
        where: j.worker == "CommaWeb.ProactiveUnreadFallback",
        order_by: [asc: j.id]
      )
    )
  end
end
