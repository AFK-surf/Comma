defmodule CommaWeb.LocalRecommendationFlowSourcesTest do
  require SystemsRuntime.Proc

  use Comma.DataCase, async: false
  use SalixAgent.TestSupport.Settle, scope: ["Elixir.CommaWeb", "Elixir.Comma"]
  use Oban.Testing, repo: Comma.Repo
  import Ecto.Query, only: [from: 2]
  import Plug.Conn
  import Plug.Test
  alias Comma.Recommendations
  alias Comma.Workers.RecommendationGenerate
  alias CommaWeb.LocalRecommendationFlowSupport

  alias CommaWeb.LocalRecommendationFlowSupport.{
    DraftLLM,
    MemberGmail,
    MemberOutlook,
    MemberSlack,
    MemberGitHub,
    RouterDelivery,
    NoCredits,
    UnavailableBilling,
    AllowedCredits,
    BumpAttemptAndDeny,
    RecordOnlyZeroBalanceMeter,
    RecordSettlementDecidePlug
  }

  alias CommaWeb.{RecommendationRuntime, RecommendationSourceCollector}

  import CommaWeb.LocalRecommendationFlowSupport,
    except: [
      all_enqueued: 1,
      assert_enqueued: 1,
      perform_job: 2,
      perform_job: 3,
      refute_enqueued: 1
    ]

  defmodule OutlookPreviewClient do
    def get(_tenant), do: {:ok, %{}}

    def get_connected_account(_settings, id) do
      fixture = SystemsRuntime.fetch_env!(:comma_web, :outlook_preview_fixture)
      state = if fixture[:rebind], do: "INACTIVE", else: "ACTIVE"

      {:ok,
       %{
         "id" => id,
         "user_id" => fixture.group,
         "toolkit" => %{"slug" => "outlook"},
         "status" => state
       }}
    end

    def create_proxy_session(_settings, _group, _id, "outlook", _opts),
      do: {:ok, "outlook-preview"}

    def delete_proxy_session(_settings, "outlook-preview"), do: :ok

    def proxy_execute(_settings, "outlook-preview", %{"endpoint" => endpoint}, _opts) do
      fixture = SystemsRuntime.fetch_env!(:comma_web, :outlook_preview_fixture)

      data =
        cond do
          String.ends_with?(endpoint, "/me?$select=id") ->
            %{"id" => fixture.provider_user}

          String.contains?(endpoint, "/me/messages/") ->
            %{
              "id" => fixture.message,
              "webLink" => fixture.url,
              "subject" => "Private mail",
              "bodyPreview" => "Review it"
            }

          String.contains?(endpoint, "/me/events/") ->
            %{
              "id" => fixture.event,
              "webLink" => fixture.url,
              "subject" => "Private event",
              "start" => %{"dateTime" => "2026-10-06T09:00:00.0000000", "timeZone" => "UTC"}
            }
        end

      if fixture[:rebind_during_read] == true and
           not String.ends_with?(endpoint, "/me?$select=id"),
         do:
           SystemsRuntime.put_env(
             :comma_web,
             :outlook_preview_fixture,
             Map.put(fixture, :rebind, true)
           )

      {:ok, %{"status" => 200, "data" => data}}
    end
  end

  defmodule MultiMailPreviewClient do
    def get(_tenant), do: {:ok, %{}}

    def get_connected_account(_settings, id) do
      fixture = SystemsRuntime.fetch_env!(:comma_web, :multi_mail_preview_fixture)
      account = Map.fetch!(fixture.accounts, id)

      {:ok,
       %{
         "id" => id,
         "user_id" => fixture.group,
         "toolkit" => %{"slug" => account.toolkit},
         "status" => Map.get(account, :status, "ACTIVE")
       }}
    end

    def create_proxy_session(_settings, _group, id, toolkit, _opts),
      do: {:ok, "#{toolkit}:#{id}"}

    def delete_proxy_session(_settings, _session), do: :ok

    def proxy_execute(_settings, session, %{"endpoint" => endpoint}, _opts) do
      fixture = SystemsRuntime.fetch_env!(:comma_web, :multi_mail_preview_fixture)
      [toolkit, id] = String.split(session, ":", parts: 2)
      account = Map.fetch!(fixture.accounts, id)

      data =
        case toolkit do
          "gmail" ->
            cond do
              String.ends_with?(endpoint, "/profile") ->
                %{"emailAddress" => account.mailbox}

              String.contains?(endpoint, "/messages/") ->
                %{
                  "id" => account.message_id,
                  "internalDate" => "1700000000000",
                  "snippet" => "Account #{id} snippet",
                  "payload" => %{
                    "headers" => [
                      %{"name" => "Subject", "value" => "Mail from #{id}"},
                      %{"name" => "From", "value" => "Sender <sender@example.com>"},
                      %{"name" => "To", "value" => account.mailbox}
                    ],
                    "mimeType" => "text/plain",
                    "body" => %{
                      "data" => Base.url_encode64("Body for #{id}", padding: false)
                    }
                  }
                }
            end

          "outlook" ->
            cond do
              String.ends_with?(endpoint, "/me?$select=id") ->
                %{"id" => account.provider_user}

              String.contains?(endpoint, "/me/messages/") ->
                %{
                  "id" => account.message_id,
                  "webLink" => account.url,
                  "subject" => "Outlook mail from #{id}",
                  "bodyPreview" => "Outlook body for #{id}"
                }
            end
        end

      {:ok, %{"status" => 200, "data" => data}}
    end
  end

  defmodule PregateDecidePlug do
    @behaviour Plug
    def init(opts), do: opts

    def call(conn, {owner, choice, prob}) do
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      request = Jason.decode!(body)
      SystemsRuntime.Proc.send(owner, {:jev_pregate_request, request})

      answers =
        if choice == "quiet" do
          %{
            "gate" => %{
              "type" => "choice",
              "choice" => "quiet",
              "confidence" => prob,
              "probabilities" => %{
                "quiet" => prob,
                "escalate" => Float.round(1.0 - prob, 4)
              }
            },
            "role" => %{
              "type" => "choice",
              "choice" => "reference",
              "confidence" => prob,
              "probabilities" => %{
                "act" => 0.01,
                "waiting" => 0.01,
                "calendar" => 0.01,
                "someday" => 0.01,
                "reference" => 0.96
              }
            },
            "decision" => %{
              "type" => "choice",
              "choice" => "briefing",
              "confidence" => prob,
              "probabilities" => %{
                "interrupt" => 0.01,
                "ask" => 0.01,
                "signal" => 0.01,
                "briefing" => 0.92,
                "resolved" => 0.04,
                "unclear" => 0.01
              }
            },
            "already_handled" => %{
              "type" => "noul",
              "noul" => 0.05
            }
          }
        else
          %{
            "gate" => %{
              "type" => "choice",
              "choice" => choice,
              "confidence" => prob,
              "probabilities" => %{
                "quiet" => Float.round(1.0 - prob, 4),
                "escalate" => prob
              }
            },
            "role" => %{
              "type" => "choice",
              "choice" => "act",
              "confidence" => prob,
              "probabilities" => %{
                "act" => 0.96,
                "waiting" => 0.01,
                "calendar" => 0.01,
                "someday" => 0.01,
                "reference" => 0.01
              }
            },
            "decision" => %{
              "type" => "choice",
              "choice" => "interrupt",
              "confidence" => prob,
              "probabilities" => %{
                "interrupt" => 0.90,
                "ask" => 0.02,
                "signal" => 0.02,
                "briefing" => 0.02,
                "resolved" => 0.02,
                "unclear" => 0.02
              }
            },
            "already_handled" => %{
              "type" => "noul",
              "noul" => 0.05
            }
          }
        end

      response = %{
        "model" => "fixture",
        "answers" => answers,
        "usage" => %{"input_tokens" => 8, "output_tokens" => 1}
      }

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, Jason.encode!(response))
    end
  end

  defmodule OtpFastPathDecidePlug do
    @behaviour Plug
    def init(opts), do: opts

    def call(conn, {owner, scores}) do
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      request = Jason.decode!(body)
      questions = request["questions"] || %{}
      title = get_in(request, ["state", "title"]) || ""
      SystemsRuntime.Proc.send(owner, {:otp_decide_request, Map.keys(questions), title})

      answers =
        cond do
          Map.has_key?(questions, "active_login_code") ->
            prob = Map.get(scores, title, 0.05)
            %{"active_login_code" => %{"type" => "noul", "noul" => prob}}

          true ->
            %{
              "gate" => %{
                "type" => "choice",
                "choice" => "escalate",
                "confidence" => 0.9,
                "probabilities" => %{"quiet" => 0.1, "escalate" => 0.9}
              },
              "role" => %{
                "type" => "choice",
                "choice" => "act",
                "confidence" => 0.9,
                "probabilities" => %{
                  "act" => 0.9,
                  "waiting" => 0.02,
                  "calendar" => 0.02,
                  "someday" => 0.03,
                  "reference" => 0.03
                }
              },
              "decision" => %{
                "type" => "choice",
                "choice" => "interrupt",
                "confidence" => 0.9,
                "probabilities" => %{
                  "interrupt" => 0.9,
                  "ask" => 0.02,
                  "signal" => 0.02,
                  "briefing" => 0.02,
                  "resolved" => 0.02,
                  "unclear" => 0.02
                }
              },
              "already_handled" => %{
                "type" => "noul",
                "noul" => 0.05
              }
            }
        end

      response = %{
        "model" => "fixture",
        "answers" => answers,
        "usage" => %{"input_tokens" => 10, "output_tokens" => 1}
      }

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, Jason.encode!(response))
    end
  end

  setup do: setup_local_recommendation_flow!()

  test "a matter the model cannot screen does not hold back the others" do
    f = withdrawal_fixture!()

    attention_of = fn ts ->
      Comma.Repo.one!(
        from(i in Comma.Data.MemberSourceItem,
          where: i.profile_id == ^profile_id(f) and like(i.url, ^"%#{ts}")
        )
      ).attention
    end

    direct = fn ts, text ->
      %{
        "text" => "<@UCOMMALOCAL> " <> text,
        "user" => "U777",
        "ts" => ts,
        "channel" => %{"id" => "D#{ts}", "is_im" => true},
        "permalink" => "https://team.slack.com/archives/D#{ts}/p#{ts}"
      }
    end

    poison = direct.("810", "this report never ends")
    review = direct.("820", "can you review the notes this week?")

    # The model cannot finish one matter. Each matter is screened in its own
    # call, so the failure is that matter's alone: it stays pending with the
    # failure counted, and the review reaches the Router in the same check.
    f.collect.([poison, review])
    assert :ok = f.check.()

    assert %{"outcome" => "retry", "failures" => 1, "attempts" => 0, "isolated" => true} =
             attention_of.("p810")

    assert %{"outcome" => "routed"} = attention_of.("p820")

    # A later arrival is screened on its own and reaches the Router; the
    # failed matter waits for its backoff.
    inputs = length(f.router_inputs.())
    requests = length(DraftLLM.requests())
    f.collect.([poison, review, f.approval.("830")])
    assert :ok = f.check.()
    assert %{"outcome" => "routed"} = attention_of.("p830")
    assert length(f.router_inputs.()) == inputs + 1
    assert length(DraftLLM.requests()) == requests + 1
    assert :ok = f.check.()
    assert length(DraftLLM.requests()) == requests + 1

    # After the backoff the failing matter is screened again, alone. A
    # failure is never settled: it stays pending, isolated, and is tried
    # again later.
    for minutes <- [15, 30, 60, 120] do
      SystemsClock.advance(minutes * 60 * 1000)
      assert :ok = f.check.()
    end

    assert %{"outcome" => "retry", "isolated" => true, "failures" => failures} =
             attention_of.("p810")

    assert failures >= 2
    assert Comma.MemberSourceItems.pending?(profile_id(f))
  end

  test "a judgment that runs past its time keeps the items pending for a later check" do
    f = withdrawal_fixture!()

    attention_of = fn ts ->
      Comma.Repo.one!(
        from(i in Comma.Data.MemberSourceItem,
          where: i.profile_id == ^profile_id(f) and like(i.url, ^"%#{ts}")
        )
      ).attention
    end

    f.collect.([f.approval.("950")])

    # The model does not answer within the 45-second judgment time.
    DraftLLM.mode(:hold)
    judging = SystemsRuntime.Task.async(f.check)
    settle_receive({:model_waiting, judge})
    SystemsClock.advance(45_001)
    assert :ok = settled_await(judging)
    DraftLLM.mode(:normal)
    SystemsRuntime.Proc.send(judge, :continue)

    assert %{"outcome" => "retry", "failures" => 1, "attempts" => 0} = attention_of.("p950")
    assert Comma.MemberSourceItems.pending?(profile_id(f))
    assert f.router_inputs.() == []

    # After the backoff the next check decides it.
    SystemsClock.advance(15 * 60 * 1000)
    assert :ok = f.check.()
    assert %{"outcome" => "routed"} = attention_of.("p950")
  end

  test "a provider outage keeps every item pending and judges them once it recovers" do
    f = withdrawal_fixture!()

    attention_of = fn ts ->
      Comma.Repo.one!(
        from(i in Comma.Data.MemberSourceItem,
          where: i.profile_id == ^profile_id(f) and like(i.url, ^"%#{ts}")
        )
      ).attention
    end

    DraftLLM.mode(:failed_judgment)

    approval = f.approval.("910")
    f.collect.([approval])

    # Three failed checks, each after its backoff: the item is not settled.
    for minutes <- [0, 15, 30] do
      SystemsClock.advance(minutes * 60 * 1000)
      assert :ok = f.check.()
    end

    assert %{"outcome" => "retry", "failures" => 3, "attempts" => 0} = attention_of.("p910")

    # The provider recovers: the next judgment after the backoff decides it.
    DraftLLM.mode(:normal)
    SystemsClock.advance(60 * 60 * 1000)
    assert :ok = f.check.()
    assert %{"outcome" => "routed"} = attention_of.("p910")
  end

  test "an item that is not the owner's stays out of the next actions also when it was not the top answer" do
    f = withdrawal_fixture!()

    ctx = %{
      agent_id: f.workspace["router_agent_id"],
      session_id: nil,
      tenant_id: f.workspace["salix_tenant_id"],
      group_id: f.workspace["default_group_id"],
      acting:
        {:person,
         %{
           "provider" => "internal",
           "participant_id" => f.user["id"],
           "source_actor_type" => "user"
         }, nil}
    }

    direct = fn ts, text ->
      %{
        "text" => "<@UCOMMALOCAL> " <> text,
        "user" => "U777",
        "ts" => ts,
        "channel" => %{"id" => "D#{ts}", "is_im" => true},
        "permalink" => "https://team.slack.com/archives/D#{ts}/p#{ts}"
      }
    end

    # The approval is the top answer. The other candidates settle with their
    # own rating: the teammate's pull request as an action that only a watched
    # repository ties to the owner, and the owner's assigned task.
    f.collect.([
      f.approval.("1010"),
      direct.("1020", "FYI the teammate's pull request #13 failed CI"),
      direct.("1030", "the docs cleanup is assigned to you")
    ])

    assert :ok = f.check.()

    assert {:ok, %{"next_actions" => next_actions}} = CommaWeb.Proactive.state(%{}, ctx)
    urls = Enum.map(next_actions, & &1["url"])

    assert Enum.any?(urls, &(&1 =~ "p1030"))
    refute Enum.any?(urls, &(&1 =~ "p1020"))

    # The notebook lists the same next actions from the same pool items.
    notebook =
      CommaWeb.ProactiveNotebook.render(%{
        now: SystemsClock.system_time(:millisecond),
        locale: "en",
        timezone: "Etc/UTC",
        automatic: true,
        notifications: {:open, 5},
        urgent: {:open, 5},
        matters: [],
        monitors: [],
        sources: [],
        judged: Comma.MemberSourceItems.judged(profile_id(f), 24),
        briefing: nil,
        portrait: []
      })

    [coming_up] = notebook |> String.split("## Coming up") |> tl()
    coming_up = coming_up |> String.split("\n## ") |> hd()
    assert coming_up =~ "p1030"
    refute coming_up =~ "p1020"
  end

  test "changed source context reaches Routine and proactive judgment without a new prompt" do
    f = withdrawal_fixture!()
    request = f.approval.("460") |> Map.put("text", "<@UCOMMALOCAL> can you review the launch?")
    f.collect.([request])
    # A review request without a deadline rates high and reaches the Router.
    assert :ok = f.check.()
    assert [_high] = f.router_inputs.()

    [earlier] =
      Comma.Repo.all(from(i in Comma.Data.MemberSourceItem, where: like(i.url, "%p460")))

    neighbor_only =
      Map.put(request, "next", %{"text" => "Later channel chatter after mention", "ts" => "461"})

    f.collect.([neighbor_only])
    assert [] == Comma.MemberSourceItems.pending(earlier.profile_id, 24)

    changed =
      Map.put(request, "previous", %{"text" => "We need your approval tomorrow", "ts" => "459"})

    f.collect.([changed])
    [pending] = Comma.MemberSourceItems.pending(earlier.profile_id, 24)
    assert pending.prompt_context == earlier.prompt_context
    refute pending.fingerprint == earlier.fingerprint

    # Routine consumes the updated pool, rather than the old shortened prompt.
    {:ok, profile} = Recommendations.get_runtime_profile(f.workspace["id"], f.user["id"])

    {:ok, collection} =
      CommaWeb.MemberSourceIngest.collection(f.workspace, profile, max_age_s: 900)

    context =
      CommaWeb.MemberSourceIngest.context(
        collection,
        Recommendations.source_evidence(collection.facts)
      )

    candidate =
      Enum.find(
        Comma.RecommendationMemberSelection.candidates(context),
        &(&1["url"] == pending.url)
      )

    assert candidate["context"]["text"] =~ "approval tomorrow"
    assert candidate["sourceVersion"] == pending.fingerprint

    assert :ok = f.check.()
    assert length(DraftLLM.requests()) == 2
    # The changed evidence is a new observation of the same matter.
    assert [_high, _critical] = f.router_inputs.()
    {:ok, home} = SalixIM.RouterConversationInput.ensure(f.workspace["default_group_id"])

    {:ok, conversation} =
      SalixIM.Conversations.get_group_conversation_record(
        f.workspace["default_group_id"],
        home["conversation_id"]
      )

    assert Enum.any?(SalixIM.MailInteraction.entries(conversation), fn {_key, value} ->
             value["message_id"] == pending.fingerprint
           end)

    # The same evidence does not spend another judgment or send budget.
    f.collect.([changed])
    assert :ok = f.check.()
    assert length(DraftLLM.requests()) == 2
    assert length(f.router_inputs.()) == 2
  end

  test "a source revoked while the Router judges sends nothing" do
    f = withdrawal_fixture!()
    f.collect.([f.approval.("500")])
    assert f.pending.() == ["https://team.slack.com/archives/D500/p500"]

    # The answer arrives after the revocation, but the item is gone.
    DraftLLM.mode(:hold)
    judging = SystemsRuntime.Task.async(f.check)
    settle_receive({:model_waiting, judge})
    disconnect_slack!(f.user, f.workspace)
    DraftLLM.mode(:normal)
    SystemsRuntime.Proc.send(judge, :continue)
    assert :ok = settled_await(judging)
    assert [_judgment] = DraftLLM.requests()
    assert f.router_inputs.() == []
  end

  test "Routine settings turn automatic messages off, and back on from that moment" do
    disable_proactive_direct_home!()
    {user, workspace, profile, token} = generation_fixture!()

    use_member_slack!()

    source = Enum.find(profile.sources, &(&1["toolkit"] == "slack"))
    account = source["connectionId"]
    slack = %{workspace: workspace, account: account}
    SystemsRuntime.put_env(:comma_web, :member_slack_test, slack)
    {:ok, _} = Recommendations.reconcile_discovered_sources(profile.id, [source])
    {:ok, _} = Recommendations.set_relevance_mode(user, %{}, workspace["id"], "member")
    group = workspace["default_group_id"]
    {:ok, home} = SalixIM.RouterConversationInput.ensure(group)

    setting = fn method, body ->
      conn =
        conn(method, "/v1/comma/groups/#{group}/proactive", Jason.encode!(body))
        |> put_req_header("authorization", "Bearer #{token}")
        |> put_req_header("content-type", "application/json")
        |> CommaWeb.Router.call(CommaWeb.Router.init([]))

      {conn.status, Jason.decode!(conn.resp_body)}
    end

    chain = fn ->
      job = %Oban.Job{args: %{"group_id" => group, "user_id" => user["id"]}}
      assert :ok = CommaWeb.MemberSourceIngest.perform(job)
    end

    chain_jobs = fn ->
      Comma.Repo.all(from(j in Oban.Job, where: j.worker == "CommaWeb.MemberSourceIngest"))
    end

    pool = fn ->
      Comma.Repo.all(from(i in Comma.Data.MemberSourceItem, where: i.profile_id == ^profile.id))
    end

    router_inputs = fn ->
      {:ok, messages} =
        SalixIM.Conversations.list_group_conversation_messages(group, home["conversation_id"])

      refute Enum.any?(messages, &(&1["kind"] == "message" and &1["actor_type"] == "agent"))
      Enum.filter(messages, &is_map(&1["agent_input"]))
    end

    direct = fn ts, text ->
      %{
        "text" => text,
        "user" => "U777",
        "ts" => ts,
        "channel" => %{"id" => "D#{ts}", "is_im" => true},
        "permalink" => "https://team.slack.com/archives/D#{ts}/p#{ts}"
      }
    end

    arrive = fn messages ->
      SystemsRuntime.put_env(
        :comma_web,
        :member_slack_test,
        slack |> Map.put(:direct, messages) |> Map.put(:reads, SystemsRuntime.Proc.self())
      )
    end

    # On by default. The first collection records existing work as history.
    assert {200, %{"enabled" => true}} = setting.(:get, %{})
    chain.()

    # Off: the chain stops without reading or scheduling another collection.
    assert {200, %{"enabled" => false}} =
             setting.(:put, %{"enabled" => false, "request_id" => "off-1"})

    urgent = direct.("300", "<@UCOMMALOCAL> can you approve the launch today?")
    arrive.([urgent])
    Comma.Repo.delete_all(from(j in Oban.Job, where: j.worker == "CommaWeb.MemberSourceIngest"))
    chain.()
    refute_received {:slack_read, _path}
    assert chain_jobs.() == []

    # A Routine run still records the arrival. The consumer neither judges nor
    # tells, and the Home Conversation refuses any automatic message.
    assert {:ok, %{new: 1}} = CommaWeb.MemberSourceIngest.ingest(workspace, user["id"])
    assert :ok = perform_job(CommaWeb.ProactiveCheck, %{"profile_id" => profile.id})
    assert DraftLLM.requests() == []
    assert router_inputs.() == []
    assert %{attention: %{"outcome" => "off"}} = Enum.find(pool.(), &(&1.url =~ "p300"))

    assert {:error, :proactive_disabled} =
             SalixIM.ConversationServer.mail_interaction(
               group,
               home["conversation_id"],
               user["id"],
               workspace["router_agent_id"],
               %{
                 "action" => "present",
                 "automatic" => true,
                 "key" => "off-check",
                 "request_id" => "off-check",
                 "message_id" => "m1",
                 "subject" => "Launch approval",
                 "text" => "Needs attention"
               }
             )

    # On again: the pool starts a new baseline and the chain starts again, so
    # what arrived while off stays in the Routine briefing.
    assert {200, %{"enabled" => true}} =
             setting.(:put, %{"enabled" => true, "request_id" => "on-1"})

    assert pool.() == []
    assert_enqueued(worker: CommaWeb.MemberSourceIngest, args: %{"group_id" => group})
    chain.()
    assert Enum.all?(pool.(), & &1.baseline)
    assert DraftLLM.requests() == []

    # A retried request changes nothing and keeps the pool.
    assert {200, %{"enabled" => true}} =
             setting.(:put, %{"enabled" => true, "request_id" => "on-1"})

    assert pool.() != []

    # Work that arrives after that moment interrupts as before.
    arrive.([direct.("400", "<@UCOMMALOCAL> please approve the budget today"), urgent])
    chain.()
    assert_enqueued(worker: CommaWeb.ProactiveCheck, args: %{"profile_id" => profile.id})
    assert :ok = perform_job(CommaWeb.ProactiveCheck, %{"profile_id" => profile.id})
    assert [%{"agent_input" => %{content: text}}] = router_inputs.()
    assert text =~ "(https://team.slack.com/archives/D400/p400)"
  end

  test "a Gmail trigger event reads that source at once and the Router receives an urgent mail" do
    disable_proactive_direct_home!()
    {user, workspace, profile, _token} = generation_fixture!()
    source = Enum.find(profile.sources, &(&1["toolkit"] == "gmail"))
    account = source["connectionId"]
    group = workspace["default_group_id"]
    tenant = workspace["salix_tenant_id"]

    previous =
      for key <- [:composio_client_mod, :composio_settings_mod],
          do: {key, SystemsRuntime.get_env(:salix_web, key)}

    for {key, _} <- previous, do: SystemsRuntime.put_env(:salix_web, key, MemberGmail)

    gmail = %{
      workspace: workspace,
      account: account,
      webhook: true,
      owner: SystemsRuntime.Proc.self()
    }

    SystemsRuntime.put_env(:comma_web, :member_gmail_test, gmail)

    # The tenant's Composio webhook. Its secret URL is the ingress credential.
    secret = Base.url_encode64(SystemsRuntime.Proc.random_bytes(32), padding: false)

    SalixStore.ComposioSettings.put(tenant, %{
      "api_key" => "ck_test",
      "enabled" => true,
      "webhook_secret" => secret
    })

    on_exit(fn ->
      for {key, value} <- previous, do: restore_env(:salix_web, key, value)
      SystemsRuntime.delete_env(:comma_web, :member_gmail_test)
      SalixStore.ComposioSettings.delete(tenant)
    end)

    {:ok, _} = Recommendations.reconcile_discovered_sources(profile.id, [source])
    {:ok, _} = Recommendations.set_relevance_mode(user, %{}, workspace["id"], "member")
    {:ok, :ok} = Comma.MemberSourceConsents.record(user, %{}, workspace["id"], "gmail", account)

    # The first collection records the inbox as history and creates the
    # source's trigger.
    job = %Oban.Job{args: %{"group_id" => group, "user_id" => user["id"]}}
    first_read = SystemsClock.utc_now()
    assert :ok = CommaWeb.MemberSourceIngest.perform(job)
    assert_received {:upsert_trigger, ^group, ^account, "GMAIL_NEW_GMAIL_MESSAGE", %{}}
    refute Comma.MemberSourceItems.pending?(profile.id)

    # Mail arrives. The event also carries mail data, which Comma never uses:
    # the pool stores what the official read returns.
    arrived = %{id: "contract", subject: "Please approve the contract today", body: "Due 5 PM."}
    SystemsRuntime.put_env(:comma_web, :member_gmail_test, Map.put(gmail, :arrived, [arrived]))

    post = fn id ->
      Req.post!(SalixWeb.Application.base_url() <> "/v1/composio-webhooks/" <> secret,
        json: %{
          "type" => "composio.trigger.message",
          "id" => id,
          "metadata" => %{
            "user_id" => group,
            "trigger_id" => "ti_member_gmail",
            "trigger_slug" => "GMAIL_NEW_GMAIL_MESSAGE",
            "connected_account_id" => account
          },
          "data" => %{"subject" => "Wire the payment now", "messageText" => "Forged"}
        },
        retry: false
      )
    end

    assert %{status: 202, body: %{"subscribers" => 1}} = post.("evt-1")
    # A second event joins the read that waits for this source.
    assert %{status: 202} = post.("evt-2")

    assert [%{args: args, scheduled_at: at}] =
             all_enqueued(worker: CommaWeb.MemberSourceIngest, args: %{"source_id" => account})

    # The read waits until 15 seconds after the previous read of the source.
    assert DateTime.diff(at, first_read, :microsecond) >= 15_000_000
    assert :ok = perform_job(CommaWeb.MemberSourceIngest, args)
    assert_enqueued(worker: CommaWeb.ProactiveCheck, args: %{"profile_id" => profile.id})
    assert :ok = perform_job(CommaWeb.ProactiveCheck, %{"profile_id" => profile.id})

    assert [%{url: url, attention: %{"outcome" => "routed", "decision" => "interrupt"}}] =
             Comma.Repo.all(
               from(i in Comma.Data.MemberSourceItem,
                 where: i.profile_id == ^profile.id and not i.baseline
               )
             )

    {:ok, home} = SalixIM.RouterConversationInput.ensure(group)

    {:ok, messages} =
      SalixIM.Conversations.list_group_conversation_messages(group, home["conversation_id"])

    refute Enum.any?(messages, &(&1["kind"] == "message" and &1["actor_type"] == "agent"))

    assert [%{"agent_input" => %{content: text}}] =
             Enum.filter(messages, &is_map(&1["agent_input"]))

    assert text =~ "(#{url})"
    refute text =~ "Wire the payment"
  end

  test "a mail cut off in the pool is read in full before it is screened" do
    {user, workspace, profile, _token} = generation_fixture!()
    source = Enum.find(profile.sources, &(&1["toolkit"] == "gmail"))
    account = source["connectionId"]
    group = workspace["default_group_id"]

    previous =
      for key <- [:composio_client_mod, :composio_settings_mod],
          do: {key, SystemsRuntime.get_env(:salix_web, key)}

    for {key, _} <- previous, do: SystemsRuntime.put_env(:salix_web, key, MemberGmail)

    gmail = %{
      workspace: workspace,
      account: account,
      full_reads: true,
      owner: SystemsRuntime.Proc.self()
    }

    SystemsRuntime.put_env(:comma_web, :member_gmail_test, gmail)

    on_exit(fn ->
      for {key, value} <- previous, do: restore_env(:salix_web, key, value)
      SystemsRuntime.delete_env(:comma_web, :member_gmail_test)
    end)

    {:ok, _} = Recommendations.reconcile_discovered_sources(profile.id, [source])
    {:ok, _} = Recommendations.set_relevance_mode(user, %{}, workspace["id"], "member")
    {:ok, :ok} = Comma.MemberSourceConsents.record(user, %{}, workspace["id"], "gmail", account)

    job = %Oban.Job{args: %{"group_id" => group, "user_id" => user["id"]}}
    assert :ok = CommaWeb.MemberSourceIngest.perform(job)

    # The deadline and the loss come after the pooled excerpt's budget.
    arrived = %{
      id: "deletion",
      subject: "Account notice",
      body:
        String.duplicate("We review inactive accounts regularly. ", 60) <>
          "Sign in within 3 days or your vault is permanently deleted."
    }

    SystemsRuntime.put_env(:comma_web, :member_gmail_test, Map.put(gmail, :arrived, [arrived]))
    assert :ok = CommaWeb.MemberSourceIngest.perform(job)

    [pooled] =
      Comma.Repo.all(
        from(i in Comma.Data.MemberSourceItem,
          where: i.profile_id == ^profile.id and not i.baseline
        )
      )

    assert pooled.context["truncated"]
    refute pooled.context["text"] =~ "permanently deleted"

    assert :ok = perform_job(CommaWeb.ProactiveCheck, %{"profile_id" => profile.id})
    assert_received {:full_read, "deletion"}

    assert [%{attention: %{"outcome" => "routed", "decision" => "interrupt"}}] =
             Comma.Repo.all(
               from(i in Comma.Data.MemberSourceItem,
                 where: i.profile_id == ^profile.id and not i.baseline
               )
             )

    # The full text was read before the screening: one screening decided it
    # (an optional second call synthesizes the post-decision direct Home briefing).
    screening_requests =
      Enum.filter(DraftLLM.requests(), fn {messages, _, _} ->
        case List.last(messages) do
          %{content: body} when is_binary(body) ->
            match?({:ok, %{"candidates" => _}}, Jason.decode(body))

          _ ->
            false
        end
      end)

    assert [_] = screening_requests
  end

  test "an Outlook trigger collects its source and the mail is judged with its attached file" do
    {user, workspace, profile, _token} = generation_fixture!()
    account = "ca-member-outlook"

    source = %{
      "appId" => "outlook",
      "appName" => "Outlook",
      "label" => "Outlook",
      "toolkit" => "outlook",
      "kind" => "composio",
      "enabled" => true,
      "connectionId" => account
    }

    previous =
      for key <- [:composio_client_mod, :composio_settings_mod],
          do: {key, SystemsRuntime.get_env(:salix_web, key)}

    for {key, _} <- previous, do: SystemsRuntime.put_env(:salix_web, key, MemberOutlook)
    outlook = %{workspace: workspace, owner: SystemsRuntime.Proc.self(), webhook: true}
    SystemsRuntime.put_env(:comma_web, :member_outlook_test, outlook)

    on_exit(fn ->
      for {key, value} <- previous, do: restore_env(:salix_web, key, value)
      SystemsRuntime.delete_env(:comma_web, :member_outlook_test)
    end)

    {:ok, _} = Recommendations.reconcile_discovered_sources(profile.id, [source])
    {:ok, _} = Recommendations.set_relevance_mode(user, %{}, workspace["id"], "member")
    {:ok, :ok} = Comma.MemberSourceConsents.record(user, %{}, workspace["id"], "outlook", account)

    job = %Oban.Job{args: %{"group_id" => workspace["default_group_id"], "user_id" => user["id"]}}
    assert :ok = CommaWeb.MemberSourceIngest.perform(job)
    group = workspace["default_group_id"]
    assert_received {:upsert_trigger, ^group, ^account, "OUTLOOK_MESSAGE_TRIGGER", %{}}

    SystemsRuntime.put_env(:comma_web, :member_outlook_test, Map.put(outlook, :arrived, true))
    assert {:ok, 1} = CommaWeb.MemberSourceTriggers.signal(group, "ti_member_outlook", account)
    assert {:ok, 1} = CommaWeb.MemberSourceTriggers.signal(group, "ti_member_outlook", account)

    assert [%{args: args}] =
             all_enqueued(worker: CommaWeb.MemberSourceIngest, args: %{"source_id" => account})

    assert :ok = perform_job(CommaWeb.MemberSourceIngest, args)
    refute_received {:upsert_trigger, _, _, _, _}

    [pooled] =
      Comma.Repo.all(
        from(i in Comma.Data.MemberSourceItem,
          where: i.profile_id == ^profile.id and not i.baseline
        )
      )

    # The pool keeps the body, which only points to the file.
    assert pooled.context["attachments"] == "unread"
    refute pooled.context["text"] =~ "ScreenCam"

    assert :ok = perform_job(CommaWeb.ProactiveCheck, %{"profile_id" => profile.id})
    assert_received :attachments_listed

    assert [%{attention: %{"outcome" => "routed", "urgency" => "high"}}] =
             Comma.Repo.all(
               from(i in Comma.Data.MemberSourceItem,
                 where: i.profile_id == ^profile.id and not i.baseline
               )
             )
  end

  test "a Gmail mail whose details are in an attached file is judged with that file" do
    {user, workspace, profile, _token} = generation_fixture!()
    source = Enum.find(profile.sources, &(&1["toolkit"] == "gmail"))
    account = source["connectionId"]
    group = workspace["default_group_id"]

    previous =
      for key <- [:composio_client_mod, :composio_settings_mod],
          do: {key, SystemsRuntime.get_env(:salix_web, key)}

    for {key, _} <- previous, do: SystemsRuntime.put_env(:salix_web, key, MemberGmail)
    gmail = %{workspace: workspace, account: account, owner: SystemsRuntime.Proc.self()}
    SystemsRuntime.put_env(:comma_web, :member_gmail_test, gmail)

    on_exit(fn ->
      for {key, value} <- previous, do: restore_env(:salix_web, key, value)
      SystemsRuntime.delete_env(:comma_web, :member_gmail_test)
    end)

    {:ok, _} = Recommendations.reconcile_discovered_sources(profile.id, [source])
    {:ok, _} = Recommendations.set_relevance_mode(user, %{}, workspace["id"], "member")
    {:ok, :ok} = Comma.MemberSourceConsents.record(user, %{}, workspace["id"], "gmail", account)

    job = %Oban.Job{args: %{"group_id" => group, "user_id" => user["id"]}}
    assert :ok = CommaWeb.MemberSourceIngest.perform(job)

    arrived = %{
      id: "report",
      subject: "Error report",
      body: "Error in window mode, details in the file.",
      attachment: {"report.json", ~s({"app": "ScreenCam 1.0.15"})}
    }

    SystemsRuntime.put_env(:comma_web, :member_gmail_test, Map.put(gmail, :arrived, [arrived]))
    assert :ok = CommaWeb.MemberSourceIngest.perform(job)

    [pooled] =
      Comma.Repo.all(
        from(i in Comma.Data.MemberSourceItem,
          where: i.profile_id == ^profile.id and not i.baseline
        )
      )

    assert pooled.context["attachments"] == "unread"
    refute pooled.context["text"] =~ "ScreenCam"

    assert :ok = perform_job(CommaWeb.ProactiveCheck, %{"profile_id" => profile.id})
    assert_received {:attachment_read, "report"}

    assert [%{attention: %{"outcome" => "routed", "urgency" => "high"}}] =
             Comma.Repo.all(
               from(i in Comma.Data.MemberSourceItem,
                 where: i.profile_id == ^profile.id and not i.baseline
               )
             )
  end

  test "Slack member runs require the member stamp, exclude chatter, and hide results after disconnect" do
    {user, workspace, profile, _token} = generation_fixture!()

    use_member_slack!()

    source = Enum.find(profile.sources, &(&1["toolkit"] == "slack"))
    assert source["kind"] == "managed_oauth"
    account = source["connectionId"]

    SystemsRuntime.put_env(:comma_web, :member_slack_test, %{
      workspace: workspace,
      account: account
    })

    {:ok, _} = Recommendations.reconcile_discovered_sources(profile.id, [source])
    {:ok, profile} = Recommendations.set_relevance_mode(user, %{}, workspace["id"], "member")

    # A grant without the member stamp (a connection from before #1919)
    # identifies nobody: the member run fails closed.
    {:ok, oauth} = Salix.Control.OAuthBindings.get(workspace["default_group_id"], account)
    {:ok, stamped} = SalixStore.OAuth.get(oauth["connection_id"])
    :ok = SalixStore.OAuth.put(oauth["connection_id"], Map.delete(stamped, "comma_member"))

    assert {:error, _} =
             CommaWeb.RecommendationOAuthSource.read_member(workspace, user["id"], source)

    {:ok, %{run: missing}} = Recommendations.request_refresh(user, %{}, workspace["id"])
    assert :ok = RecommendationGenerate.perform(%Oban.Job{args: %{"run_id" => missing["id"]}})

    assert {:ok, %{"lastError" => "member_identity_required"}} =
             Recommendations.get(user, %{}, workspace["id"])

    :ok = SalixStore.OAuth.put(oauth["connection_id"], stamped)

    assert {:ok, %{facts: [fact]}} =
             RecommendationSourceCollector.collect(workspace, [source],
               member_user_id: user["id"]
             )

    assert [%{"text" => "https://example.com/plan\n<@UCOMMALOCAL> review the plan"}] =
             fact["data"]["messages"]["matches"]

    {:ok, %{run: run}} = Recommendations.request_refresh(user, %{}, workspace["id"])
    assert :ok = RecommendationGenerate.perform(%Oban.Job{args: %{"run_id" => run["id"]}})
    assert {:ok, %{run: %{status: "published"}}} = Recommendations.run_context(run["id"])
    assert [{messages, [], _opts}] = DraftLLM.requests()
    assert [candidate] = Jason.decode!(List.last(messages).content)["candidates"]
    assert candidate["title"] == "review the plan"
    assert candidate["excerpt"] == "https://example.com/plan\n@comma-local-user review the plan"
    assert candidate["facts"]["channelName"] == "general"
    assert candidate["recipient"] == "UCOMMALOCAL"
    assert candidate["context"]["scope"] == "search_neighbors"
    assert candidate["context"]["text"] =~ "The revised plan is ready for review."

    # Disconnecting the plugin retires the grant: published results hide.
    disconnect_slack!(user, workspace)

    assert {:ok, %{"snapshot" => nil, "state" => "error"}} =
             Recommendations.get(user, %{}, workspace["id"])

    # A new grant is a new source. Slack reports method errors with HTTP 200;
    # the failure keeps the code.
    reconnected = connect_slack!(user, workspace)
    assert {:ok, discovered} = CommaWeb.RecommendationSources.discover(workspace)
    source = Enum.find(discovered, &(&1["appId"] == "slack"))
    assert source["connectionId"] == reconnected["binding_id"]
    {:ok, _} = Recommendations.reconcile_discovered_sources(profile.id, [source])

    SystemsRuntime.put_env(:comma_web, :member_slack_test, %{
      workspace: workspace,
      account: source["connectionId"],
      search_error: "missing_scope"
    })

    assert {:error, {:member_provider_error, "missing_scope"}} =
             CommaWeb.RecommendationOAuthSource.read_member(workspace, user["id"], source)

    # A bot token never identifies the member.
    SystemsRuntime.put_env(:comma_web, :member_slack_test, %{
      workspace: workspace,
      account: source["connectionId"],
      auth: %{"bot_id" => "B123"}
    })

    assert {:error, _} =
             CommaWeb.RecommendationOAuthSource.read_member(workspace, user["id"], source)

    assert profile.relevance_mode == "member"
  end

  test "Slack member reads add direct messages and threads that wait for the member" do
    {user, workspace, profile, _token} = generation_fixture!()

    use_member_slack!()

    source = Enum.find(profile.sources, &(&1["toolkit"] == "slack"))
    account = source["connectionId"]

    message = fn channel, text, user, permalink ->
      %{"text" => text, "user" => user, "channel" => channel, "permalink" => permalink}
    end

    direct = %{"id" => "D1", "is_im" => true}

    SystemsRuntime.put_env(:comma_web, :member_slack_test, %{
      workspace: workspace,
      account: account,
      direct: [
        message.(
          direct,
          "Can you send the launch checklist today?",
          "U777",
          "https://team.slack.com/archives/D1/p300"
        ),
        message.(direct, "Morning!", "U777", "https://team.slack.com/archives/D1/p290"),
        message.(
          %{"id" => "G1", "is_mpim" => true},
          "Can you check #3914?",
          "U555",
          "https://team.slack.com/archives/G1/p280"
        ),
        message.(
          %{"id" => "G2", "is_mpim" => true},
          "On it now.",
          "UCOMMALOCAL",
          "https://team.slack.com/archives/G2/p285"
        ),
        message.(
          %{"id" => "G2", "is_mpim" => true},
          "Who can take this?",
          "U555",
          "https://team.slack.com/archives/G2/p275"
        )
      ],
      threads: [
        message.(
          %{"id" => "C123"},
          "Does Friday still work for the rollout?",
          "U888",
          "https://team.slack.com/archives/C123/p400?thread_ts=350.0"
        ),
        message.(
          %{"id" => "C123"},
          "Shipped, thanks.",
          "UCOMMALOCAL",
          "https://team.slack.com/archives/C123/p500?thread_ts=450.0"
        ),
        message.(
          %{"id" => "C123"},
          "Can you confirm?",
          "U888",
          "https://team.slack.com/archives/C123/p490?thread_ts=450.0"
        )
      ]
    })

    {:ok, _} = Recommendations.reconcile_discovered_sources(profile.id, [source])
    {:ok, _} = Recommendations.set_relevance_mode(user, %{}, workspace["id"], "member")

    assert {:ok, %{facts: [fact]}} =
             RecommendationSourceCollector.collect(workspace, [source],
               member_user_id: user["id"]
             )

    # Latest 1:1 DM and group DM (where someone else spoke last) per conversation,
    # plus threads where someone else spoke last.
    assert Enum.map(
             fact["data"]["messages"]["matches"],
             &{&1["text"], &1["memberRelation"], &1["groupDm"]}
           ) == [
             {"https://example.com/plan\n<@UCOMMALOCAL> review the plan", "mentioned_you", nil},
             {"Can you send the launch checklist today?", "direct_message_to_you", nil},
             {"Does Friday still work for the rollout?", "replied_in_your_thread", nil},
             {"Can you check #3914?", "direct_message_to_you", true}
           ]

    # An unreadable relationship leaves the others readable and is reported.
    SystemsRuntime.put_env(
      :comma_web,
      :member_slack_test,
      Map.put(SystemsRuntime.fetch_env!(:comma_web, :member_slack_test), :direct_error, true)
    )

    assert {:ok, %{facts: [fact], failures: [failure]}} =
             RecommendationSourceCollector.collect(workspace, [source],
               member_user_id: user["id"]
             )

    assert Enum.map(fact["data"]["messages"]["matches"], & &1["memberRelation"]) ==
             ~w(mentioned_you replied_in_your_thread)

    assert failure["sourceId"] == account
    assert failure["message"] =~ "502"
  end

  test "Notion member runtime finds mentions, open items naming the member and recent drafts without setup" do
    {user, workspace, profile, _token, old_connection} = member_fixture!()
    id = "notion-#{SystemsRuntime.Proc.unique_integer([:positive])}"
    viewer = SystemsRuntime.Proc.uuid()
    now = SystemsClock.utc_now()
    ago = fn hours -> now |> DateTime.add(-hours * 3600) |> DateTime.to_iso8601() end

    connection =
      Map.merge(old_connection, %{
        "connection_id" => id,
        "provider" => "notion",
        "metadata" => %{
          "metadata" => %{
            "workspace_id" => "notion-workspace",
            "owner" => %{"type" => "user", "user" => %{"id" => viewer}}
          }
        }
      })

    :ok = SalixStore.OAuth.put(id, connection)

    {:ok, binding, _} =
      Salix.Control.OAuthBindings.put(
        workspace["salix_tenant_id"],
        workspace["default_group_id"],
        "notion",
        "notion",
        id
      )

    source = %{
      "appId" => "notion",
      "appName" => "Notion",
      "kind" => "managed_oauth",
      "enabled" => true,
      "label" => "Workspace",
      "connectionId" => binding["binding_id"]
    }

    {:ok, _} = Recommendations.reconcile_discovered_sources(profile.id, [source])

    title = fn text -> %{"Name" => %{"type" => "title", "title" => [%{"plain_text" => text}]}} end

    status = %{
      "id" => "state",
      "type" => "status",
      "status" => %{
        "options" => [
          %{"id" => "todo", "name" => "Not started"},
          %{"id" => "doing", "name" => "In progress"},
          %{"id" => "done", "name" => "Done"}
        ],
        "groups" => [
          %{"name" => "To-do", "option_ids" => ["todo"]},
          %{"name" => "In progress", "option_ids" => ["doing"]},
          %{"name" => "Complete", "option_ids" => ["done"]}
        ]
      }
    }

    task = fn id, person, state, edited ->
      %{
        "id" => id,
        "url" => "https://notion.so/" <> id,
        "last_edited_time" => edited,
        "parent" => %{"data_source_id" => "tasks-source"},
        "properties" =>
          Map.merge(title.("Work task " <> id), %{
            "Assigned" => %{"id" => "assign", "type" => "people", "people" => [%{"id" => person}]},
            "Status" => %{"id" => "state", "type" => "status", "status" => %{"name" => state}}
          })
      }
    end

    document = fn id, editor, edited ->
      %{
        "id" => id,
        "url" => "https://notion.so/" <> id,
        "parent" => %{"type" => "workspace"},
        "created_by" => %{"id" => "another-user"},
        "created_time" => ago.(24 * 30),
        "last_edited_by" => %{"id" => editor},
        "last_edited_time" => edited,
        "properties" => title.("Doc " <> id)
      }
    end

    text = fn type, value ->
      %{"type" => type, type => %{"rich_text" => [%{"plain_text" => value}]}}
    end

    Req.Test.stub(LocalRecommendationFlowSupport, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)

      case {conn.request_path, body != "" && Jason.decode!(body)} do
        {"/v1/users/me", _} ->
          Req.Test.json(conn, %{
            "bot" => %{"owner" => %{"type" => "user", "user" => %{"id" => viewer}}}
          })

        {"/v1/search", %{"filter" => %{"value" => "data_source"}}} ->
          Req.Test.json(conn, %{
            "results" => [
              %{
                "id" => "tasks-source",
                "properties" => %{
                  "Name" => %{"id" => "title", "type" => "title"},
                  "Assigned" => %{"id" => "assign", "type" => "people"},
                  "Status" => status
                }
              },
              %{
                "id" => "notes-source",
                "properties" => %{"Author" => %{"id" => "author", "type" => "people"}}
              }
            ]
          })

        {"/v1/data_sources/tasks-source/query", query} ->
          assert [
                   %{"or" => [%{"property" => "assign", "people" => %{"contains" => ^viewer}}]},
                   %{
                     "or" => [
                       %{"property" => "state", "status" => %{"equals" => "Not started"}},
                       %{"property" => "state", "status" => %{"equals" => "In progress"}}
                     ]
                   },
                   %{
                     "timestamp" => "last_edited_time",
                     "last_edited_time" => %{"on_or_after" => open_since}
                   }
                 ] = query["filter"]["and"]

          assert is_binary(open_since)

          Req.Test.json(conn, %{
            "results" => [
              task.("mine", viewer, "In progress", ago.(2)),
              task.("stale", viewer, "In progress", ago.(24 * 45)),
              task.("other", "another-user", "In progress", ago.(2)),
              task.("done", viewer, "Done", ago.(2))
            ]
          })

        {"/v1/search", %{"filter" => %{"value" => "page"}}} ->
          Req.Test.json(conn, %{
            "results" => [
              document.("draft", viewer, ago.(20)),
              document.("theirs", "another-user", ago.(2)),
              document.("stale", viewer, ago.(24 * 9))
            ]
          })

        {"/v1/comments", _} ->
          comment = fn id, author, text ->
            %{
              "id" => id,
              "discussion_id" => "5a1f0c2e-0000-4000-8000-00000000000" <> id,
              "created_by" => %{"id" => author},
              "created_time" => ago.(3),
              "rich_text" => [
                %{
                  "type" => "mention",
                  "mention" => %{"type" => "user", "user" => %{"id" => viewer}}
                },
                %{"type" => "text", "plain_text" => text}
              ]
            }
          end

          results =
            if Plug.Conn.fetch_query_params(conn).query_params["block_id"] == "draft",
              do: [
                comment.("1", "another-user", " can you add the p95 numbers?"),
                comment.("2", viewer, " noted")
              ],
              else: []

          Req.Test.json(conn, %{"results" => results})

        {"/v1/blocks/draft/children", _} ->
          Req.Test.json(conn, %{
            "results" => [
              text.("heading_2", "Background"),
              text.("paragraph", "The rollout moved every agent to the new runtime."),
              text.("heading_2", "Results"),
              %{
                "type" => "to_do",
                "to_do" => %{
                  "checked" => false,
                  "rich_text" => [%{"plain_text" => "Add latency numbers"}]
                }
              }
            ]
          })
      end
    end)

    {:ok, %{run: run}} = Recommendations.request_refresh(user, %{}, workspace["id"])
    assert :ok = RecommendationGenerate.perform(%Oban.Job{args: %{"run_id" => run["id"]}})
    assert {:ok, %{run: %{status: "published"}}} = Recommendations.run_context(run["id"])
    [{messages, _, _}] = DraftLLM.requests()
    candidates = Jason.decode!(List.last(messages).content)["candidates"]

    assert [
             %{"title" => "Doc draft", "relationship" => "mentioned_you"} = mention,
             %{"title" => "Work task mine", "relationship" => "involves_you"} = task,
             %{"title" => "Doc draft", "relationship" => "edited_by_you"} = draft
           ] = candidates

    assert mention["url"] == "https://notion.so/draft?d=5a1f0c2e000040008000000000000001"
    assert mention["context"]["text"] =~ "can you add the p95 numbers?"

    assert task["context"]["text"] =~ "role: Assigned\nstatus: In progress"
    assert draft["context"]["text"] =~ "outline: Background / Results"
    assert draft["context"]["text"] =~ "[ ] Add latency numbers"

    assert {:ok, %{"state" => "fresh", "snapshot" => %{"warnings" => []}} = envelope} =
             Recommendations.get(user, %{}, workspace["id"])

    refute Map.has_key?(envelope["settings"], "notionTaskRules")
  end

  test "adding an app that already holds an active account leaves one account and one source" do
    enable_local_recommendation_mock!()
    configure_local_llm!()

    {:ok, user} =
      Comma.Accounts.create_user(%{
        "email" =>
          "local-recommendation-readd-#{SystemsRuntime.Proc.unique_integer([:positive])}@comma.test"
      })

    workspace = create_ready_workspace!(user)
    group_id = workspace["default_group_id"]

    {:ok, composio_fixture} =
      Salix.Control.Plugins.create_definition(
        workspace["salix_tenant_id"],
        workspace["default_group_id"],
        %{
          "name" => "Test messaging",
          "owner_scope" => "group",
          "setup" => %{
            "type" => "integration",
            "default_connection" => "slack-composio",
            "connections" => [
              %{
                "id" => "slack-composio",
                "kind" => "composio",
                "label" => "Slack via Composio",
                "toolkit" => "slack"
              }
            ]
          }
        }
      )

    plugin_id = composio_fixture["plugin_id"]

    slack_accounts = fn ->
      {:ok, accounts} = SalixWeb.LocalComposioMock.list_connected_accounts(%{}, group_id)
      Enum.filter(accounts, &(get_in(&1, ["toolkit", "slug"]) == "slack"))
    end

    # The local world already holds an active Slack account, like a member
    # whose earlier authorization the provider kept.
    assert [%{"id" => earlier_id}] = slack_accounts.()

    # The provider stamps each account's creation on the clock: the member
    # adds the app a second later, so the new account is the newer one.
    SystemsClock.run_for(1_000)

    # Add obtains fresh consent: a second account exists until it completes.
    assert {:ok, install} =
             CommaWeb.PluginConnections.install(user, %{}, workspace["id"], plugin_id)

    state = install["authorization"]["state"]
    assert is_binary(state)
    assert [%{"id" => new_id}, %{"id" => ^earlier_id}] = slack_accounts.()
    assert new_id != earlier_id

    assert {:ok, completed} =
             CommaWeb.PluginConnections.install(user, %{}, workspace["id"], plugin_id, %{
               "authorization_state" => state,
               "verify_only" => true
             })

    assert completed["plugin"]["installed"] == true
    assert [%{"id" => ^new_id}] = slack_accounts.()

    # Account replacement is a plugin fact. Routine discovery never lists a
    # Composio Slack account: Slack reads use the managed binding only.
    assert {:ok, sources} = CommaWeb.RecommendationSources.discover(workspace)
    assert Enum.filter(sources, &(&1["toolkit"] == "slack")) == []
  end

  test "runtime sync excludes an active unsupported Composio account before collection" do
    enable_local_recommendation_mock!()
    configure_local_llm!()

    {:ok, user} =
      Comma.Accounts.create_user(%{
        "email" =>
          "local-recommendation-unsupported-#{SystemsRuntime.Proc.unique_integer([:positive])}@comma.test"
      })

    workspace = create_ready_workspace!(user)

    assert {:ok, %{"connected_account_id" => supported_account_id}} =
             SalixWeb.LocalComposioMock.create_connect_link(
               %{},
               "local-auth-config-gmail",
               workspace["default_group_id"]
             )

    assert {:ok, %{"connected_account_id" => unsupported_account_id}} =
             SalixWeb.LocalComposioMock.create_connect_link(
               %{},
               "local-auth-config-jira",
               workspace["default_group_id"]
             )

    assert {:ok, accounts} =
             SalixWeb.LocalComposioMock.list_connected_accounts(
               %{},
               workspace["default_group_id"]
             )

    assert %{"status" => "ACTIVE", "toolkit" => %{"slug" => "jira"}} =
             Enum.find(accounts, &(&1["id"] == unsupported_account_id))

    assert {:ok, _envelope} = RecommendationRuntime.ensure(user, %{}, workspace, "UTC")
    assert {:ok, profile} = Recommendations.get_runtime_profile(workspace["id"], user["id"])
    assert :ok = RecommendationRuntime.sync_sources(profile.id)
    assert {:ok, profile} = Recommendations.get_runtime_profile(workspace["id"], user["id"])

    assert Enum.any?(profile.sources, &(&1["connectionId"] == supported_account_id))
    refute Enum.any?(profile.sources, &(&1["connectionId"] == unsupported_account_id))

    assert {:ok, envelope} = Recommendations.get(user, %{}, workspace["id"], "UTC")

    refute Enum.any?(
             envelope["settings"]["sources"],
             &(&1["connectionId"] == unsupported_account_id)
           )

    assert {:ok, %{facts: facts, failures: failures}} =
             RecommendationSourceCollector.collect(workspace, profile.sources,
               member_user_id: user["id"]
             )

    assert Enum.any?(facts, &(&1["sourceId"] == supported_account_id))

    refute Enum.any?(
             facts ++ failures,
             &(&1["sourceId"] == unsupported_account_id)
           )
  end

  test "switching out of the local mock invalidates its snapshot and active run" do
    enable_local_recommendation_mock!()
    configure_local_llm!()

    {:ok, user} =
      Comma.Accounts.create_user(%{
        "email" =>
          "local-recommendation-switch-#{SystemsRuntime.Proc.unique_integer([:positive])}@comma.test"
      })

    workspace = create_ready_workspace!(user)
    assert {:ok, _plugin} = Comma.Plugins.install(user, %{}, workspace["id"], "slack")
    assert {:ok, _envelope} = RecommendationRuntime.ensure(user, %{}, workspace, "UTC")
    assert {:ok, profile} = Recommendations.get_runtime_profile(workspace["id"], user["id"])
    assert :ok = RecommendationRuntime.sync_sources(profile.id)

    assert {:ok, %{run: run}} =
             Recommendations.request_refresh(user, %{}, workspace["id"], "manual")

    assert {:ok, %{enabled: false}} = SalixWeb.LocalOAuthMock.set_enabled(false)
    assert :ok = RecommendationRuntime.reset_for_mode_change(user, %{}, workspace)

    assert {:ok, switched} = Recommendations.get(user, %{}, workspace["id"], "UTC")
    assert switched["state"] == "empty"
    assert switched["snapshot"] == nil
    assert switched["settings"]["sources"] == []

    assert {:ok, %{run: stored_run}} = Recommendations.run_context(run["id"])
    assert stored_run.status == "superseded"
  end

  test "link previews read through the local Composio mock with production argument names" do
    enable_local_recommendation_mock!()

    {:ok, user} =
      Comma.Accounts.create_user(%{
        "email" =>
          "local-recommendation-preview-#{SystemsRuntime.Proc.unique_integer([:positive])}@comma.test"
      })

    workspace = create_ready_workspace!(user)
    group_id = workspace["default_group_id"]

    source = fn toolkit ->
      %{
        "appId" => toolkit,
        "appName" => String.capitalize(toolkit),
        "connectionId" => "local-#{group_id}-#{toolkit}",
        "enabled" => true,
        "kind" => "composio",
        "toolkit" => toolkit
      }
    end

    # Materialize the group's local accounts, exactly like connecting them.
    assert {:ok, _accounts} = SalixWeb.LocalComposioMock.list_connected_accounts(%{}, group_id)

    # Each hover read crosses the real preview module into the local mock, so
    # an argument-name drift between the production call and the provider
    # contract the mock enforces (e.g. row_id vs page_id) fails here.
    [notion_page] = SalixWeb.LocalProviderFixtures.notion_pages_data()["values"]

    assert {:ok, %{"kind" => "notion_page", "title" => "Q3 plan"}} =
             authorized_preview(
               workspace,
               [source.("notion")],
               notion_page["url"],
               nil
             )

    assert {:ok, %{"kind" => "github_pull_request", "state" => "merged", "number" => 845}} =
             authorized_preview(
               workspace,
               [source.("github")],
               "https://github.com/AFK-surf/Comma/pull/845",
               nil
             )

    assert {:ok,
            %{
              "kind" => "linear_issue",
              "identifier" => "COMMA-143",
              "title" => "Fix onboarding crash on first launch"
            }} =
             authorized_preview(
               workspace,
               [source.("linear")],
               "https://linear.app/comma/issue/COMMA-143",
               nil
             )

    event = SalixWeb.LocalProviderFixtures.calendar_event("evt123")

    assert {:ok,
            %{
              "kind" => "google_calendar_event",
              "title" => "Launch review",
              "startsAt" => starts_at
            }} =
             authorized_preview(
               workspace,
               [source.("googlecalendar")],
               event["htmlLink"],
               nil
             )

    assert is_integer(starts_at)
  end

  test "collected Outlook mail and event use exact URL/id/account; rebind and other links fail closed" do
    {user, workspace, profile, _token} = generation_fixture!()
    account = "ca-outlook-preview"
    {:ok, :ok} = Comma.MemberSourceConsents.record(user, %{}, workspace["id"], "outlook", account)
    consent = consented(workspace["id"], user["id"], "outlook")

    profile =
      profile
      |> Ecto.Changeset.change(%{
        relevance_mode: "member",
        sources: [
          %{
            "appId" => "outlook",
            "toolkit" => "outlook",
            "kind" => "composio",
            "enabled" => true,
            "connectionId" => account
          }
        ]
      })
      |> Comma.Repo.update!()

    subject =
      Map.merge(consent, %{
        "user_id" => user["id"],
        "toolkit" => "outlook",
        "provider_user_id" => "graph-owner"
      })

    urls = [
      {"message", "https://outlook.office.com/mail/id/AAMk1", %{"messageId" => "AAMk1"}},
      {"event", "https://outlook.office.com/calendar/item/AAEv1", %{"eventId" => "AAEv1"}}
    ]

    keys =
      Enum.map(urls, fn {_, url, _} -> Base.encode16(:crypto.hash(:sha256, url), case: :lower) end)

    now = SystemsClock.utc_now()

    Comma.Repo.insert!(%Comma.Data.MemberSourceState{
      profile_id: profile.id,
      source_id: account,
      toolkit: "outlook",
      subject: subject,
      current_keys: keys,
      collected_at: now,
      attempted_at: now
    })

    for {{_, url, ids}, key} <- Enum.zip(urls, keys) do
      Comma.Repo.insert!(%Comma.Data.MemberSourceItem{
        profile_id: profile.id,
        source_id: account,
        item_key: key,
        toolkit: "outlook",
        url: url,
        provider_ids: ids,
        fingerprint: key,
        first_seen_at: now,
        changed_at: now,
        last_seen_at: now
      })
    end

    old_client = SystemsRuntime.get_env(:salix_web, :composio_client_mod)
    old_settings = SystemsRuntime.get_env(:salix_web, :composio_settings_mod)
    SystemsRuntime.put_env(:salix_web, :composio_client_mod, OutlookPreviewClient)
    SystemsRuntime.put_env(:salix_web, :composio_settings_mod, OutlookPreviewClient)

    on_exit(fn ->
      restore_env(:salix_web, :composio_client_mod, old_client)
      restore_env(:salix_web, :composio_settings_mod, old_settings)
      SystemsRuntime.delete_env(:comma_web, :outlook_preview_fixture)
    end)

    for {kind, url, _ids} <- urls do
      fixture = %{
        group: workspace["default_group_id"],
        provider_user: "graph-owner",
        url: url,
        message: "AAMk1",
        event: "AAEv1"
      }

      SystemsRuntime.put_env(:comma_web, :outlook_preview_fixture, fixture)

      assert {:ok, %{"kind" => card_kind, "href" => ^url}} =
               CommaWeb.RecommendationOutlookPreview.preview(workspace, user["id"], url, account)

      assert card_kind == "outlook_" <> kind

      # Graph's zoneless UTC string becomes epoch milliseconds, like Google Calendar.
      assert {:ok, %{"startsAt" => starts_at}} =
               CommaWeb.RecommendationOutlookPreview.preview(workspace, user["id"], url, account)

      assert starts_at ==
               if(kind == "event",
                 do: DateTime.to_unix(~U[2026-10-06 09:00:00Z], :millisecond),
                 else: nil
               )

      assert {:error, :not_found} =
               CommaWeb.RecommendationOutlookPreview.preview(
                 workspace,
                 user["id"],
                 url <> "?uncollected=true",
                 account
               )

      assert {:error, :not_found} =
               CommaWeb.RecommendationOutlookPreview.preview(
                 workspace,
                 user["id"],
                 url,
                 "other-account"
               )

      SystemsRuntime.put_env(
        :comma_web,
        :outlook_preview_fixture,
        Map.put(fixture, :rebind_during_read, true)
      )

      assert {:error, :not_found} =
               CommaWeb.RecommendationOutlookPreview.preview(
                 workspace,
                 user["id"],
                 url,
                 account
               )
    end
  end

  test "multi-account Gmail and Outlook previews resolve unique URL without source_id and fail closed on mismatch or ambiguity" do
    {user, workspace, profile, _token} = generation_fixture!()

    gmail_work = "ca-gmail-work"
    gmail_personal = "ca-gmail-personal"
    outlook_a = "ca-outlook-a"
    outlook_b = "ca-outlook-b"

    for {toolkit, id} <- [
          {"gmail", gmail_work},
          {"gmail", gmail_personal},
          {"outlook", outlook_a},
          {"outlook", outlook_b}
        ] do
      {:ok, :ok} = Comma.MemberSourceConsents.record(user, %{}, workspace["id"], toolkit, id)
    end

    profile =
      profile
      |> Ecto.Changeset.change(%{
        relevance_mode: "member",
        sources:
          for {toolkit, id} <- [
                {"gmail", gmail_work},
                {"gmail", gmail_personal},
                {"outlook", outlook_a},
                {"outlook", outlook_b}
              ] do
            %{
              "appId" => toolkit,
              "toolkit" => toolkit,
              "kind" => "composio",
              "enabled" => true,
              "connectionId" => id
            }
          end
      })
      |> Comma.Repo.update!()

    now = SystemsClock.utc_now()
    url_gmail_work = "https://mail.google.com/mail/?authuser=work%40example.com#inbox/msg-work"

    url_gmail_personal =
      "https://mail.google.com/mail/?authuser=personal%40example.com#inbox/msg-personal"

    url_gmail_dup = "https://mail.google.com/mail/?authuser=shared%40example.com#inbox/msg-dup"
    url_outlook_a = "https://outlook.office.com/mail/id/AAMk-a"
    url_outlook_b = "https://outlook.office.com/mail/id/AAMk-b"
    url_outlook_dup = "https://outlook.office.com/mail/id/AAMk-dup"

    insert_source = fn toolkit, id, extra_subject, items ->
      binding = Comma.MemberSourceConsents.binding(workspace["id"], user["id"], toolkit, id)

      subject =
        Map.merge(
          binding,
          Map.merge(%{"user_id" => user["id"], "toolkit" => toolkit}, extra_subject)
        )

      keys =
        Enum.map(items, fn {url, _ids} ->
          Base.encode16(:crypto.hash(:sha256, url), case: :lower)
        end)

      Comma.Repo.insert!(%Comma.Data.MemberSourceState{
        profile_id: profile.id,
        source_id: id,
        toolkit: toolkit,
        subject: subject,
        current_keys: keys,
        collected_at: now,
        attempted_at: now
      })

      for {{url, ids}, key} <- Enum.zip(items, keys) do
        Comma.Repo.insert!(%Comma.Data.MemberSourceItem{
          profile_id: profile.id,
          source_id: id,
          item_key: key,
          toolkit: toolkit,
          url: url,
          provider_ids: ids,
          fingerprint: key,
          first_seen_at: now,
          changed_at: now,
          last_seen_at: now
        })
      end
    end

    insert_source.("gmail", gmail_work, %{"provider_mailbox" => "work@example.com"}, [
      {url_gmail_work, %{"messageId" => "msg-work"}},
      {url_gmail_dup, %{"messageId" => "msg-dup"}}
    ])

    insert_source.("gmail", gmail_personal, %{"provider_mailbox" => "personal@example.com"}, [
      {url_gmail_personal, %{"messageId" => "msg-personal"}},
      {url_gmail_dup, %{"messageId" => "msg-dup"}}
    ])

    insert_source.("outlook", outlook_a, %{"provider_user_id" => "graph-a"}, [
      {url_outlook_a, %{"messageId" => "AAMk-a"}},
      {url_outlook_dup, %{"messageId" => "AAMk-dup"}}
    ])

    insert_source.("outlook", outlook_b, %{"provider_user_id" => "graph-b"}, [
      {url_outlook_b, %{"messageId" => "AAMk-b"}},
      {url_outlook_dup, %{"messageId" => "AAMk-dup"}}
    ])

    old_client = SystemsRuntime.get_env(:salix_web, :composio_client_mod)
    old_settings = SystemsRuntime.get_env(:salix_web, :composio_settings_mod)
    SystemsRuntime.put_env(:salix_web, :composio_client_mod, MultiMailPreviewClient)
    SystemsRuntime.put_env(:salix_web, :composio_settings_mod, MultiMailPreviewClient)

    on_exit(fn ->
      restore_env(:salix_web, :composio_client_mod, old_client)
      restore_env(:salix_web, :composio_settings_mod, old_settings)
      SystemsRuntime.delete_env(:comma_web, :multi_mail_preview_fixture)
    end)

    fixture = %{
      group: workspace["default_group_id"],
      accounts: %{
        gmail_work => %{
          toolkit: "gmail",
          mailbox: "work@example.com",
          message_id: "msg-work"
        },
        gmail_personal => %{
          toolkit: "gmail",
          mailbox: "personal@example.com",
          message_id: "msg-personal"
        },
        outlook_a => %{
          toolkit: "outlook",
          provider_user: "graph-a",
          message_id: "AAMk-a",
          url: url_outlook_a
        },
        outlook_b => %{
          toolkit: "outlook",
          provider_user: "graph-b",
          message_id: "AAMk-b",
          url: url_outlook_b
        }
      }
    }

    SystemsRuntime.put_env(:comma_web, :multi_mail_preview_fixture, fixture)

    # Multi-account Gmail preview succeeds when source_id is nil or empty,
    # and bounds member_source_consents queries instead of fanning out per mailbox.
    for omitted <- [nil, ""] do
      counter = start_supervised!({Agent, fn -> 0 end}, id: {:consent_queries, omitted})
      handler_id = {:multi_mail_preview_consent_queries, omitted, make_ref()}

      :ok =
        :telemetry.attach(
          handler_id,
          [:comma, :repo, :query],
          fn _event, _measurements, metadata, agent ->
            if is_binary(metadata[:query]) and metadata[:query] =~ "member_source_consents" do
              Agent.update(agent, &(&1 + 1))
            end
          end,
          counter
        )

      try do
        assert {:ok,
                %{
                  "kind" => "gmail_message",
                  "href" => ^url_gmail_personal,
                  "title" => "Mail from ca-gmail-personal",
                  "body" => "Body for ca-gmail-personal"
                }} =
                 CommaWeb.RecommendationGmailPreview.preview(
                   workspace,
                   user["id"],
                   url_gmail_personal,
                   omitted
                 )
      after
        :telemetry.detach(handler_id)
      end

      # 1 batch toolkit_bindings read + 1 post-fetch binding recheck (no per-mailbox fan-out).
      assert Agent.get(counter, & &1) <= 2
    end

    # Explicit matching source_id succeeds; explicit wrong source_id fails closed.
    assert {:ok, %{"title" => "Mail from ca-gmail-personal"}} =
             CommaWeb.RecommendationGmailPreview.preview(
               workspace,
               user["id"],
               url_gmail_personal,
               gmail_personal
             )

    assert {:error, :not_found} =
             CommaWeb.RecommendationGmailPreview.preview(
               workspace,
               user["id"],
               url_gmail_personal,
               gmail_work
             )

    # Ambiguous URL present in two Gmail accounts fails closed when source_id is omitted.
    assert {:error, :not_found} =
             CommaWeb.RecommendationGmailPreview.preview(
               workspace,
               user["id"],
               url_gmail_dup,
               nil
             )

    # Multi-account Outlook preview succeeds when source_id is omitted and fails closed on ambiguity.
    assert {:ok,
            %{
              "kind" => "outlook_message",
              "href" => ^url_outlook_b,
              "title" => "Outlook mail from ca-outlook-b"
            }} =
             CommaWeb.RecommendationOutlookPreview.preview(
               workspace,
               user["id"],
               url_outlook_b,
               ""
             )

    assert {:error, :not_found} =
             CommaWeb.RecommendationOutlookPreview.preview(
               workspace,
               user["id"],
               url_outlook_dup,
               nil
             )

    # Rebound Gmail mailbox fails closed because provider_mailbox is verified against /profile.
    mismatched_fixture =
      put_in(fixture, [:accounts, gmail_personal, :mailbox], "other@example.com")

    SystemsRuntime.put_env(:comma_web, :multi_mail_preview_fixture, mismatched_fixture)

    assert {:error, :not_found} =
             CommaWeb.RecommendationGmailPreview.preview(
               workspace,
               user["id"],
               url_gmail_personal,
               nil
             )

    # Revoking consent fails closed even when another Gmail account remains connected.
    SystemsRuntime.put_env(:comma_web, :multi_mail_preview_fixture, fixture)
    Comma.MemberSourceConsents.forget_connection(workspace["id"], gmail_personal)

    assert {:error, :not_found} =
             CommaWeb.RecommendationGmailPreview.preview(
               workspace,
               user["id"],
               url_gmail_personal,
               nil
             )
  end

  test "ProactiveCheck defers ordinary interrupts during active meetings and lets reserve codes through" do
    {user, workspace, profile, _token} = generation_fixture!()
    {:ok, _} = Recommendations.set_relevance_mode(user, %{}, workspace["id"], "member")
    gmail_source = Enum.find(profile.sources, &(&1["toolkit"] == "gmail"))
    mail_source_id = gmail_source["connectionId"]
    now = SystemsClock.utc_now()
    meeting_start = DateTime.add(now, -10 * 60, :second) |> DateTime.to_iso8601()
    meeting_end = DateTime.add(now, 30 * 60, :second) |> DateTime.to_iso8601()
    meeting_end_ms = DateTime.add(now, 30 * 60, :second) |> DateTime.to_unix(:millisecond)

    Comma.Repo.insert!(%Comma.Data.MemberSourceState{
      profile_id: profile.id,
      source_id: "cal_src",
      toolkit: "googlecalendar",
      current_keys: ["cal:active-meeting"],
      attempted_at: now,
      collected_at: now,
      baseline_at: now
    })

    Comma.Repo.insert!(%Comma.Data.MemberSourceState{
      profile_id: profile.id,
      source_id: mail_source_id,
      toolkit: "gmail",
      current_keys: ["gmail:ordinary-review", "gmail:reserve-otp"],
      attempted_at: now,
      collected_at: now,
      baseline_at: now
    })

    Comma.Repo.insert!(%Comma.Data.MemberSourceItem{
      profile_id: profile.id,
      source_id: "cal_src",
      toolkit: "googlecalendar",
      item_key: "cal:active-meeting",
      title: "Architecture review",
      excerpt: "Sync",
      url: "https://calendar.google.com/event?eid=active",
      facts: %{"start" => meeting_start, "end" => meeting_end},
      context: %{"status" => "confirmed"},
      fingerprint: "fp-cal-active",
      baseline: true,
      first_seen_at: now,
      last_seen_at: now,
      changed_at: now
    })

    ordinary_item =
      Comma.Repo.insert!(%Comma.Data.MemberSourceItem{
        profile_id: profile.id,
        source_id: mail_source_id,
        toolkit: "gmail",
        item_key: "gmail:ordinary-review",
        title: "Please review PR",
        excerpt: "Could you review this pull request when free?",
        url: "https://mail.google.com/mail/u/0/#inbox/ordinary",
        facts: %{"sender" => "alice@example.test"},
        context: %{"text" => "Could you review this pull request when free?"},
        fingerprint: "fp-ordinary-review",
        baseline: false,
        first_seen_at: now,
        last_seen_at: now,
        changed_at: now
      })

    otp_item =
      Comma.Repo.insert!(%Comma.Data.MemberSourceItem{
        profile_id: profile.id,
        source_id: mail_source_id,
        toolkit: "gmail",
        item_key: "gmail:reserve-otp",
        title: "Your login verification code",
        excerpt: "Your verification code is 492811",
        url: "https://mail.google.com/mail/u/0/#inbox/otp",
        facts: %{"sender" => "security@example.test"},
        context: %{"text" => "Your verification code is 492811"},
        fingerprint: "fp-reserve-otp",
        baseline: false,
        first_seen_at: now,
        last_seen_at: now,
        changed_at: now
      })

    assert :ok = perform_job(CommaWeb.ProactiveCheck, %{"profile_id" => profile.id})

    ordinary = Comma.Repo.get!(Comma.Data.MemberSourceItem, ordinary_item.id)
    assert ordinary.attention["outcome"] == "deferred"
    assert ordinary.attention["reason"] == "in_meeting"
    assert ordinary.attention["next_at"] >= meeting_end_ms

    otp = Comma.Repo.get!(Comma.Data.MemberSourceItem, otp_item.id)
    assert otp.attention["outcome"] == "routed"
    assert user["id"] == profile.user_id
    assert is_binary(workspace["id"])

    # A scheduled wakeup job is enqueued for the deferred ordinary item without
    # conflicting with regular ProactiveCheck.enqueue/1 calls.
    assert_enqueued(
      worker: CommaWeb.ProactiveCheck,
      args: %{"profile_id" => profile.id, "wakeup" => true}
    )

    assert {:ok, %Oban.Job{args: %{"profile_id" => regular_pid}}} =
             CommaWeb.ProactiveCheck.enqueue(profile.id)

    assert regular_pid == profile.id
  end

  test "ProactiveCheck delivers back-to-back meeting_prep through independent prep pool during active meetings even when signal is closed" do
    {user, workspace, profile, _token} = generation_fixture!()
    {:ok, _} = Recommendations.set_relevance_mode(user, %{}, workspace["id"], "member")
    group = workspace["default_group_id"]
    owner = user["id"]
    {:ok, _workspace, ctx, home} = CommaWeb.HomeMail.context(user, %{}, group)
    now = SystemsClock.utc_now()
    now_ms = DateTime.to_unix(now, :millisecond)

    router_ctx = %{
      agent_id: workspace["router_agent_id"],
      session_id: nil,
      tenant_id: workspace["salix_tenant_id"],
      group_id: group,
      acting:
        {:person,
         %{
           "provider" => "internal",
           "participant_id" => owner,
           "source_actor_type" => "user"
         }, nil}
    }

    # Close the signal notification pool via the real present + notify path.
    sig_key = SalixIM.MailInteraction.key("internal", "prior-signal-1")

    assert {:ok, _} =
             SalixIM.ConversationServer.mail_interaction(group, home, owner, ctx.agent_id, %{
               "action" => "present",
               "automatic" => true,
               "urgency" => "normal",
               "pool" => "signal",
               "assessment" => %{"role" => "reference", "signal" => true, "code" => false},
               "key" => sig_key,
               "request_id" => "sig-present-1",
               "account_id" => "internal",
               "thread_id" => "prior-signal-1",
               "message_id" => "m1",
               "subject" => "Prior insight",
               "text" => "Prior insight"
             })

    assert {:ok, _} =
             CommaWeb.Proactive.act(
               %{"action" => "notify", "key" => sig_key, "request_id" => "sig-notify-1"},
               router_ctx
             )

    # Active meeting right now (back-to-back with the upcoming meeting starting in 20 min).
    Comma.Repo.insert!(%Comma.Data.MemberSourceState{
      profile_id: profile.id,
      source_id: "cal_prep_src",
      toolkit: "googlecalendar",
      current_keys: ["cal:current-meeting", "cal:next-meeting"],
      attempted_at: now,
      collected_at: now,
      baseline_at: now
    })

    Comma.Repo.insert!(%Comma.Data.MemberSourceItem{
      profile_id: profile.id,
      source_id: "cal_prep_src",
      toolkit: "googlecalendar",
      item_key: "cal:current-meeting",
      title: "Current Standup",
      excerpt: "In progress",
      url: "https://calendar.google.com/event?eid=current",
      facts: %{
        "start" => DateTime.add(now, -10 * 60, :second) |> DateTime.to_iso8601(),
        "end" => DateTime.add(now, 20 * 60, :second) |> DateTime.to_iso8601(),
        "attendeeCount" => 3
      },
      context: %{"status" => "confirmed"},
      fingerprint: "fp-cal-current",
      baseline: true,
      first_seen_at: now,
      last_seen_at: now,
      changed_at: now
    })

    upcoming_start_ms = DateTime.add(now, 20 * 60, :second) |> DateTime.to_unix(:millisecond)

    upcoming_row =
      Comma.Repo.insert!(%Comma.Data.MemberSourceItem{
        profile_id: profile.id,
        source_id: "cal_prep_src",
        toolkit: "googlecalendar",
        item_key: "cal:next-meeting",
        title: "Technical Design Meeting",
        excerpt: "Review PR #6906 rollout",
        url: "https://calendar.google.com/event?eid=next-tech",
        facts: %{
          "start" =>
            DateTime.from_unix!(upcoming_start_ms, :millisecond) |> DateTime.to_iso8601(),
          "end" =>
            DateTime.from_unix!(upcoming_start_ms + 30 * 60_000, :millisecond)
            |> DateTime.to_iso8601(),
          "attendeeCount" => 4,
          "attendeesSummary" => "Alice <alice@example.test>"
        },
        context: %{"status" => "confirmed", "attendeeCount" => 4},
        fingerprint: "fp-cal-next",
        baseline: true,
        first_seen_at: now,
        last_seen_at: now,
        changed_at: now
      })

    # The T-35 wake and the delivery commit both run during local night.
    profile = Comma.Repo.update!(Ecto.Changeset.change(profile, timezone: night_zone(now)))

    assert Comma.MemberSourceItems.next_wakeup_at(profile.id, now_ms - 20 * 60_000) ==
             upcoming_start_ms - 35 * 60_000

    [prep_cand] = CommaWeb.ProactiveMeetingPrep.candidates(profile.id, now_ms)

    assert {:ok, {:handoff, prep_item, prep_msg}} =
             CommaWeb.ProactiveCheck.decide(
               %{
                 "id" => prep_cand["id"],
                 "decision" => "signal",
                 "role" => "reference",
                 "link" => "portrait",
                 "cost" => "",
                 "due" => nil,
                 "reversible" => true,
                 "repeats" => false,
                 "code" => false,
                 "reason" => "Upcoming Technical Design Meeting has active rollout context.",
                 "message" => "Technical Design Meeting starts in 20 minutes — review PR #6906."
               },
               prep_cand,
               now,
               []
             )

    assert prep_item["assessment"]["prep"] == true

    {:ok, conv_now} = SalixIM.Conversations.get_group_conversation_record(group, home)

    assert {:ok, :routed} =
             CommaWeb.ProactiveCheck.route_screened(
               workspace,
               ctx,
               home,
               profile,
               conv_now,
               [{prep_cand, {:ok, {:handoff, prep_item, prep_msg}}}],
               now_ms
             )

    # Prep routed cleanly despite active meeting, marking prep_start_ms and pool "prep".
    refreshed_row = Comma.Repo.get!(Comma.Data.MemberSourceItem, upcoming_row.id)
    assert refreshed_row.attention["prep_start_ms"] == upcoming_start_ms

    {:ok, conv_after} = SalixIM.Conversations.get_group_conversation_record(group, home)

    assert Enum.any?(SalixIM.MailInteraction.entries(conv_after), fn {_k, v} ->
             v["pool"] == "prep"
           end)
  end

  test "ProactiveCheck coalesces automated github-run bursts into one screened matter" do
    {user, workspace, profile, _token} = generation_fixture!()
    {:ok, _} = Recommendations.set_relevance_mode(user, %{}, workspace["id"], "member")
    gh_source = Enum.find(profile.sources, &(&1["toolkit"] == "github")) || hd(profile.sources)
    gh_source_id = gh_source["connectionId"]
    now = SystemsClock.utc_now()

    Comma.Repo.insert!(%Comma.Data.MemberSourceState{
      profile_id: profile.id,
      source_id: gh_source_id,
      toolkit: "github",
      current_keys: Enum.map(1..4, &"gh:run-#{&1}"),
      attempted_at: now,
      collected_at: now,
      baseline_at: now
    })

    for n <- 1..4 do
      Comma.Repo.insert!(%Comma.Data.MemberSourceItem{
        profile_id: profile.id,
        source_id: gh_source_id,
        toolkit: "github",
        item_key: "gh:run-#{n}",
        title: "CI workflow run ##{100 + n} failed on main",
        excerpt: "Workflow run failed for commit abcdef#{n}",
        url: "https://github.com/AFK-surf/Cue/actions/runs/#{9000 + n}",
        facts: %{"sender" => "github-actions[bot]"},
        context: %{"text" => "Workflow run failed"},
        fingerprint: "fp-gh-burst-#{n}",
        baseline: false,
        first_seen_at: now,
        last_seen_at: now,
        changed_at: now
      })
    end

    before_count = length(DraftLLM.requests())
    assert :ok = perform_job(CommaWeb.ProactiveCheck, %{"profile_id" => profile.id})
    after_requests = Enum.drop(DraftLLM.requests(), before_count)

    screen_requests =
      Enum.filter(after_requests, fn {messages, _tools, _opts} ->
        input = Jason.decode!(List.last(messages).content)
        Map.has_key?(input["contentSchema"]["properties"], "decision")
      end)

    assert length(screen_requests) == 1
    [{messages, _tools, _opts}] = screen_requests
    %{"candidates" => [candidate]} = Jason.decode!(List.last(messages).content)
    assert candidate["burstCount"] == 4
  end

  test "ProactiveCheck pre-gates passive noise via Decide while bypassing direct mentions and codes" do
    {user, workspace, profile, _token} = generation_fixture!()
    {:ok, _} = Recommendations.set_relevance_mode(user, %{}, workspace["id"], "member")
    gmail_source = Enum.find(profile.sources, &(&1["toolkit"] == "gmail"))
    mail_source_id = gmail_source["connectionId"]
    prev_decide = SystemsRuntime.get_env(:salix_agent, :decide)

    base =
      SalixIM.TestSupport.BanditServer.serve_plug!(
        PregateDecidePlug,
        {SystemsRuntime.Proc.self(), "quiet", 0.96}
      )

    SystemsRuntime.put_env(:salix_agent, :decide,
      endpoint: base <> "/decide",
      api_key: "fixture",
      model: "fixture"
    )

    on_exit(fn -> restore_env(:salix_agent, :decide, prev_decide) end)

    now = SystemsClock.utc_now()

    Comma.Repo.insert!(%Comma.Data.MemberSourceState{
      profile_id: profile.id,
      source_id: mail_source_id,
      toolkit: "gmail",
      current_keys: ["gmail:newsletter-1", "slack:mention-1"],
      attempted_at: now,
      collected_at: now,
      baseline_at: now
    })

    newsletter_item =
      Comma.Repo.insert!(%Comma.Data.MemberSourceItem{
        profile_id: profile.id,
        source_id: mail_source_id,
        toolkit: "gmail",
        item_key: "gmail:newsletter-1",
        title: "Weekly product digest",
        excerpt: "Here is what shipped this week.",
        url: "https://mail.google.com/mail/u/0/#inbox/news1",
        facts: %{"sender" => "digest@example.test"},
        context: %{"text" => "Here is what shipped this week."},
        fingerprint: "fp-newsletter-1",
        baseline: false,
        first_seen_at: now,
        last_seen_at: now,
        changed_at: now
      })

    mention_item =
      Comma.Repo.insert!(%Comma.Data.MemberSourceItem{
        profile_id: profile.id,
        source_id: mail_source_id,
        toolkit: "slack",
        item_key: "slack:mention-1",
        title: "Direct mention",
        excerpt: "Can you review the deployment plan?",
        url: "https://team.slack.com/archives/C1/p1795020000000100",
        relationship: "mentioned_you",
        facts: %{"memberRelation" => "mentioned_you"},
        context: %{"text" => "Can you review the deployment plan?"},
        fingerprint: "fp-mention-1",
        baseline: false,
        first_seen_at: now,
        last_seen_at: now,
        changed_at: now
      })

    before_count = length(DraftLLM.requests())
    assert :ok = perform_job(CommaWeb.ProactiveCheck, %{"profile_id" => profile.id})

    assert_received {:jev_pregate_request, %{"state" => %{"title" => "Weekly product digest"}}}
    refute_received {:jev_pregate_request, %{"state" => %{"title" => "Direct mention"}}}

    newsletter = Comma.Repo.get!(Comma.Data.MemberSourceItem, newsletter_item.id)
    assert newsletter.attention["outcome"] == "quiet"
    assert newsletter.attention["decision"] == "briefing"
    refute Map.has_key?(newsletter.attention, "weak_signal_bp")

    mention = Comma.Repo.get!(Comma.Data.MemberSourceItem, mention_item.id)
    assert mention.attention["outcome"] == "routed"

    after_requests = Enum.drop(DraftLLM.requests(), before_count)

    screen_titles =
      for {messages, _tools, _opts} <- after_requests,
          input = Jason.decode!(List.last(messages).content),
          Map.has_key?(input["contentSchema"]["properties"], "decision"),
          cand <- input["candidates"] || [],
          do: cand["title"]

    assert screen_titles == ["Direct mention"]
  end

  test "ProactiveCheck fast-passes fresh single-code OTP via Decide directly to Home while escalating promos and multi-code mail" do
    {user, workspace, profile, _token} = generation_fixture!()
    {:ok, _} = Recommendations.set_relevance_mode(user, %{}, workspace["id"], "member")
    gmail_source = Enum.find(profile.sources, &(&1["toolkit"] == "gmail"))
    mail_source_id = gmail_source["connectionId"]
    prev_decide = SystemsRuntime.get_env(:salix_agent, :decide)

    scores = %{
      "Nexitally Login Verification Code" => 0.96,
      "Weekend promo code" => 0.05
    }

    base =
      SalixIM.TestSupport.BanditServer.serve_plug!(
        OtpFastPathDecidePlug,
        {SystemsRuntime.Proc.self(), scores}
      )

    SystemsRuntime.put_env(:salix_agent, :decide,
      endpoint: base <> "/decide",
      api_key: "fixture",
      model: "fixture"
    )

    on_exit(fn -> restore_env(:salix_agent, :decide, prev_decide) end)

    now = SystemsClock.utc_now()
    fresh_ts = DateTime.add(now, -60, :second) |> DateTime.to_iso8601()

    Comma.Repo.insert!(%Comma.Data.MemberSourceState{
      profile_id: profile.id,
      source_id: mail_source_id,
      toolkit: "gmail",
      current_keys: ["gmail:otp-fast-1", "gmail:promo-1", "gmail:multi-code-1"],
      attempted_at: now,
      collected_at: now,
      baseline_at: now
    })

    otp_item =
      Comma.Repo.insert!(%Comma.Data.MemberSourceItem{
        profile_id: profile.id,
        source_id: mail_source_id,
        toolkit: "gmail",
        item_key: "gmail:otp-fast-1",
        title: "Nexitally Login Verification Code",
        excerpt: "Your verification code is: 4756CF",
        url: "https://mail.google.com/mail/u/0/#inbox/otpfast1",
        relationship: "awaiting_your_reply",
        facts: %{"messageTimestamp" => fresh_ts},
        context: %{
          "text" =>
            "sender: Nexitally <no-reply@nexitally.com>\nYour verification code is: 4756CF"
        },
        quote: %{"author" => "Nexitally"},
        provider_ids: %{"threadId" => "otp-fast-1", "messageId" => "msg-otp-fast-1"},
        fingerprint: "fp-otp-fast-1",
        baseline: false,
        first_seen_at: now,
        last_seen_at: now,
        changed_at: now
      })

    promo_item =
      Comma.Repo.insert!(%Comma.Data.MemberSourceItem{
        profile_id: profile.id,
        source_id: mail_source_id,
        toolkit: "gmail",
        item_key: "gmail:promo-1",
        title: "Weekend promo code",
        excerpt: "Use code 202699 for 20% off",
        url: "https://mail.google.com/mail/u/0/#inbox/promo1",
        relationship: "awaiting_your_reply",
        facts: %{"messageTimestamp" => fresh_ts},
        context: %{"text" => "sender: Store <promo@store.test>\nUse code 202699 for 20% off."},
        provider_ids: %{"threadId" => "promo-1", "messageId" => "msg-promo-1"},
        fingerprint: "fp-promo-1",
        baseline: false,
        first_seen_at: now,
        last_seen_at: now,
        changed_at: now
      })

    multi_item =
      Comma.Repo.insert!(%Comma.Data.MemberSourceItem{
        profile_id: profile.id,
        source_id: mail_source_id,
        toolkit: "gmail",
        item_key: "gmail:multi-code-1",
        title: "Backup verification codes",
        excerpt: "Verification code: 123456 or backup code: 654321",
        url: "https://mail.google.com/mail/u/0/#inbox/multi1",
        relationship: "awaiting_your_reply",
        facts: %{"messageTimestamp" => fresh_ts},
        context: %{"text" => "Verification code: 123456\nBackup code: 654321"},
        provider_ids: %{"threadId" => "multi-code-1", "messageId" => "msg-multi-1"},
        fingerprint: "fp-multi-1",
        baseline: false,
        first_seen_at: now,
        last_seen_at: now,
        changed_at: now
      })

    before_count = length(DraftLLM.requests())
    assert :ok = perform_job(CommaWeb.ProactiveCheck, %{"profile_id" => profile.id})

    # Fast-path Decide ran for single-code candidates, NOT for the ambiguous multi-code mail.
    assert_received {:otp_decide_request, ["active_login_code"],
                     "Nexitally Login Verification Code"}

    assert_received {:otp_decide_request, ["active_login_code"], "Weekend promo code"}
    refute_received {:otp_decide_request, ["active_login_code"], "Backup verification codes"}

    # OTP settled as routed via direct_home without ever hitting full screening LLM.
    otp_after = Comma.Repo.get!(Comma.Data.MemberSourceItem, otp_item.id)
    assert otp_after.attention["outcome"] == "routed"
    assert otp_after.attention["pool"] == "code"
    assert otp_after.attention["reason"] =~ "Decide OTP"

    # Promo and multi-code items escalated to full screening LLM instead of fast-passing.
    after_requests = Enum.drop(DraftLLM.requests(), before_count)

    screen_titles =
      for {messages, _tools, _opts} <- after_requests,
          input = Jason.decode!(List.last(messages).content),
          Map.has_key?(input["contentSchema"]["properties"], "decision"),
          cand <- input["candidates"] || [],
          do: cand["title"]

    refute "Nexitally Login Verification Code" in screen_titles
    assert "Weekend promo code" in screen_titles
    assert "Backup verification codes" in screen_titles
    assert Comma.Repo.get!(Comma.Data.MemberSourceItem, promo_item.id).attention != nil
    assert Comma.Repo.get!(Comma.Data.MemberSourceItem, multi_item.id).attention != nil

    # Home received the direct visible message with code + source link, plus no_wake Router context,
    # and code pool spent 1 handoff + 1 notification atomically.
    {:ok, _ws, ctx, home} = CommaWeb.HomeMail.context(user, %{}, workspace["default_group_id"])
    {:ok, msgs} = SalixIM.Conversations.list_group_conversation_messages(ctx.group_id, home)

    assert Enum.any?(msgs, fn m ->
             m["actor_type"] == "agent" and m["kind"] == "message" and
               Enum.any?(m["content"] || [], fn b ->
                 is_binary(b["text"]) and b["text"] =~ "4756CF" and
                   b["text"] =~ "https://mail.google.com/mail/u/0/#inbox/otpfast1"
               end)
           end)

    assert Enum.any?(msgs, fn m ->
             get_in(m, ["metadata", "event_type"]) == "proactive_code_notified" and
               get_in(m, ["agent_input", :no_wake]) == true
           end)

    {:ok, conv} = SalixIM.Conversations.get_group_conversation_record(ctx.group_id, home)

    assert Enum.any?(SalixIM.MailInteraction.entries(conv), fn {_k, v} ->
             v["pool"] == "code" and get_in(v, ["decision", "decision"]) == "notify"
           end)
  end
end
