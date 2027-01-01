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

    def get_connected_account(_settings, id, _opts \\ []) do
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

    def get_connected_account(_settings, id, _opts \\ []) do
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

    def call(conn, owner) do
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      request = Jason.decode!(body)
      SystemsRuntime.Proc.send(owner, {:jev_pregate_request, request})

      response = %{
        "model" => "fixture",
        "answers" => %{
          "decision" => %{
            "type" => "choice",
            "choice" => "briefing",
            "confidence" => 0.96,
            "probabilities" => %{
              "interrupt" => 0.01,
              "ask" => 0.01,
              "signal" => 0.01,
              "briefing" => 0.92,
              "resolved" => 0.04,
              "unclear" => 0.01
            }
          }
        },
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
               CommaWeb.ProactiveTurn.handoff(router_ctx, sig_key)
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
        SystemsRuntime.Proc.self()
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

    assert_received {:jev_pregate_request,
                     %{"state" => %{"title" => "Weekly product digest"}, "questions" => questions}}

    assert Map.keys(questions) == ["decision"]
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

  defmodule SignalRetryComposioStub do
    def get(_tenant), do: {:ok, %{}}

    def get_connected_account(_settings, id, opts) do
      fixture = SystemsRuntime.fetch_env!(:comma_web, :signal_retry_fixture)

      if counter = fixture[:calls_agent] do
        Agent.update(counter, fn
          n when is_integer(n) ->
            n + 1

          %{active: active, peak: peak, calls: calls} = stats ->
            next_active = active + 1
            %{stats | active: next_active, peak: max(peak, next_active), calls: calls + 1}
        end)
      end

      if barrier_pid = fixture[:winner_barrier_pid] do
        send(barrier_pid, {:winner_entered, self()})

        SystemsRuntime.Proc.receive do
          :release_winner -> :ok
        end
      end

      try do
        case fixture.mode do
          :rate_limited ->
            if opts[:error_mode] == :structured do
              case fixture[:retry_after_ms] do
                ms when is_integer(ms) and ms > 0 -> {:error, {:http, 429, ms}}
                _ -> {:error, {:http, 429}}
              end
            else
              {:error, "Composio API 429"}
            end

          :reauth ->
            {:ok,
             %{
               "id" => id,
               "user_id" => fixture.group,
               "toolkit" => %{"slug" => "gmail"},
               "status" => "EXPIRED"
             }}

          :boom ->
            SystemsRuntime.Proc.exit(SystemsRuntime.Proc.self(), :boom)

          :timeout ->
            SystemsClock.sleep(200)
            {:error, :member_read_deadline}

          mode when mode in [:mixed_otp_429, :mixed_otp_recovered] ->
            {:ok,
             %{
               "id" => id,
               "user_id" => fixture.group,
               "toolkit" => %{"slug" => "gmail"},
               "status" => "ACTIVE"
             }}
        end
      after
        if counter = fixture[:calls_agent] do
          Agent.update(counter, fn
            %{active: active} = stats -> %{stats | active: active - 1}
            n -> n
          end)
        end
      end
    end

    def create_proxy_session(_settings, _group, _id, "gmail", _opts), do: {:ok, "sess-signal"}
    def delete_proxy_session(_settings, _session), do: :ok
    def upsert_trigger(_settings, _group, _id, _slug, _cfg), do: {:ok, %{"trigger_id" => "ti_1"}}

    def proxy_execute(_settings, "sess-signal", %{"endpoint" => endpoint}, _opts) do
      fixture = SystemsRuntime.fetch_env!(:comma_web, :signal_retry_fixture)

      mail_a_ts_ms =
        fixture[:mail_a_ts_ms] || DateTime.to_unix(SystemsClock.utc_now(), :millisecond) - 30_000

      mail_b_ts_ms = fixture[:mail_b_ts_ms] || mail_a_ts_ms + 20_000

      cond do
        String.ends_with?(endpoint, "/profile") ->
          {:ok, %{"status" => 200, "data" => %{"emailAddress" => "alex@example.com"}}}

        String.contains?(endpoint, "/threads?") ->
          q = URI.decode_query(URI.parse(endpoint).query || "")["q"] || ""

          threads =
            if q =~ "in:inbox" and not String.contains?(q, " category:promotions ") do
              [%{"id" => "t_normal"}, %{"id" => "t_otp"}]
            else
              []
            end

          {:ok, %{"status" => 200, "data" => %{"threads" => threads}}}

        String.contains?(endpoint, "/threads/t_normal") ->
          {:ok,
           %{
             "status" => 200,
             "data" => %{
               "id" => "t_normal",
               "messages" => [
                 %{
                   "id" => "m_normal",
                   "threadId" => "t_normal",
                   "labelIds" => ["INBOX", "IMPORTANT"],
                   "internalDate" => Integer.to_string(mail_a_ts_ms),
                   "payload" => %{
                     "headers" => [
                       %{"name" => "From", "value" => "Sam <sam@example.com>"},
                       %{"name" => "To", "value" => "alex@example.com"},
                       %{"name" => "Subject", "value" => "Project sync"}
                     ],
                     "mimeType" => "text/plain",
                     "body" => %{
                       "data" => Base.url_encode64("Can we sync at 3pm?", padding: false)
                     }
                   }
                 }
               ]
             }
           }}

        String.contains?(endpoint, "/threads/t_otp") and fixture.mode == :mixed_otp_429 ->
          {:ok, %{"status" => 429}}

        String.contains?(endpoint, "/threads/t_otp") and fixture.mode == :mixed_otp_recovered ->
          {:ok,
           %{
             "status" => 200,
             "data" => %{
               "id" => "t_otp",
               "messages" => [
                 %{
                   "id" => "m_otp",
                   "threadId" => "t_otp",
                   "labelIds" => ["INBOX", "IMPORTANT"],
                   "internalDate" => Integer.to_string(mail_b_ts_ms),
                   "payload" => %{
                     "headers" => [
                       %{"name" => "From", "value" => "Auth <no-reply@example.com>"},
                       %{"name" => "To", "value" => "alex@example.com"},
                       %{"name" => "Subject", "value" => "Your login code"}
                     ],
                     "mimeType" => "text/plain",
                     "body" => %{
                       "data" =>
                         Base.url_encode64("Your verification code is 849201.", padding: false)
                     }
                   }
                 }
               ]
             }
           }}

        true ->
          {:ok, %{"status" => 200, "data" => %{}}}
      end
    end
  end

  defp pending_signal_jobs(profile_id, source_id) do
    args = %{"profile_id" => profile_id, "source_id" => source_id}

    from(j in Oban.Job,
      where:
        j.worker == "CommaWeb.MemberSourceIngest" and
          j.state in ["available", "scheduled", "retryable"] and
          fragment("? = ?", j.args, ^args),
      order_by: [asc: j.id]
    )
    |> Comma.Repo.all()
  end

  test "signal ingest schedules bounded retries on transient 429 and mixed partial 429 without re-notifying handled mail, and never retries permanent errors" do
    {user, workspace, profile, _token} = generation_fixture!()
    source = Enum.find(profile.sources, &(&1["toolkit"] == "gmail"))
    account = source["connectionId"]
    group = workspace["default_group_id"]
    now = SystemsClock.utc_now()
    mail_a_ts_ms = DateTime.to_unix(now, :millisecond) - 30_000
    mail_b_ts_ms = mail_a_ts_ms + 20_000

    previous =
      for key <- [:composio_client_mod, :composio_settings_mod],
          do: {key, SystemsRuntime.get_env(:salix_web, key)}

    on_exit(fn ->
      for {key, value} <- previous, do: restore_env(:salix_web, key, value)
      SystemsRuntime.delete_env(:comma_web, :signal_retry_fixture)
      SystemsRuntime.delete_env(:comma_web, :member_gmail_test)
    end)

    {:ok, _} = Recommendations.reconcile_discovered_sources(profile.id, [source])
    {:ok, _} = Recommendations.set_relevance_mode(user, %{}, workspace["id"], "member")
    {:ok, :ok} = Comma.MemberSourceConsents.record(user, %{}, workspace["id"], "gmail", account)

    signal_args = %{"profile_id" => profile.id, "source_id" => account}

    # 1. Whole-source 429 schedules bounded retries (10s / 25s / 45s) via meta["signal_retry_count"]
    #    even when job.attempt is already 3 (e.g. after earlier snoozes), and stops at 3 retries.
    for {key, _} <- previous, do: SystemsRuntime.put_env(:salix_web, key, SignalRetryComposioStub)

    SystemsRuntime.put_env(:comma_web, :signal_retry_fixture, %{
      mode: :rate_limited,
      group: group
    })

    before_r1 = SystemsClock.utc_now()

    assert :ok =
             CommaWeb.MemberSourceIngest.perform(%Oban.Job{
               args: signal_args,
               attempt: 3,
               meta: %{}
             })

    assert [retry_1] = pending_signal_jobs(profile.id, account)
    assert retry_1.state == "scheduled"
    assert retry_1.meta["signal_retry_count"] == 1
    assert DateTime.diff(retry_1.scheduled_at, before_r1, :second) in 10..11

    Comma.Repo.delete!(retry_1)

    before_r2 = SystemsClock.utc_now()

    assert :ok =
             CommaWeb.MemberSourceIngest.perform(%Oban.Job{
               args: signal_args,
               meta: %{"signal_retry_count" => 1}
             })

    assert [retry_2] = pending_signal_jobs(profile.id, account)
    assert retry_2.meta["signal_retry_count"] == 2
    assert DateTime.diff(retry_2.scheduled_at, before_r2, :second) in 25..26

    Comma.Repo.delete!(retry_2)

    before_r3 = SystemsClock.utc_now()

    assert :ok =
             CommaWeb.MemberSourceIngest.perform(%Oban.Job{
               args: signal_args,
               meta: %{"signal_retry_count" => 2}
             })

    assert [retry_3] = pending_signal_jobs(profile.id, account)
    assert retry_3.meta["signal_retry_count"] == 3
    assert DateTime.diff(retry_3.scheduled_at, before_r3, :second) in 45..46

    Comma.Repo.delete!(retry_3)

    # 4th failure (signal_retry_count == 3) exhausts retries and inserts no further job.
    assert :ok =
             CommaWeb.MemberSourceIngest.perform(%Oban.Job{
               args: signal_args,
               meta: %{"signal_retry_count" => 3}
             })

    assert pending_signal_jobs(profile.id, account) == []

    # 2. Permanent :reauthorization_required returns :ok and schedules 0 retries.
    SystemsRuntime.put_env(:comma_web, :signal_retry_fixture, %{
      mode: :reauth,
      group: group
    })

    assert :ok = CommaWeb.MemberSourceIngest.perform(%Oban.Job{args: signal_args})
    assert pending_signal_jobs(profile.id, account) == []

    # 3. Permanent blank body (:member_source_context_unavailable) returns :ok and schedules 0 retries.
    for {key, _} <- previous, do: SystemsRuntime.put_env(:salix_web, key, MemberGmail)

    SystemsRuntime.put_env(:comma_web, :member_gmail_test, %{
      workspace: workspace,
      account: account
    })

    assert {:ok, %{new: 0, changed: 0}} =
             CommaWeb.MemberSourceIngest.ingest(workspace, user["id"], source_ids: [account])

    assert :ok = CommaWeb.MemberSourceIngest.perform(%Oban.Job{args: signal_args})
    assert pending_signal_jobs(profile.id, account) == []

    # 4. Mixed result with fixed timestamps: ordinary mail A succeeds while OTP mail B hits 429 ->
    #    round 1 persists A and schedules 1 retry; marking A handled preserves its fingerprint
    #    and handled status on round 2 when B recovers 200 (only B is newly pending).
    for {key, _} <- previous, do: SystemsRuntime.put_env(:salix_web, key, SignalRetryComposioStub)

    SystemsRuntime.put_env(:comma_web, :signal_retry_fixture, %{
      mode: :mixed_otp_429,
      group: group,
      mail_a_ts_ms: mail_a_ts_ms,
      mail_b_ts_ms: mail_b_ts_ms
    })

    assert :ok = CommaWeb.MemberSourceIngest.perform(%Oban.Job{args: signal_args})
    assert [mixed_retry] = pending_signal_jobs(profile.id, account)
    assert mixed_retry.meta["signal_retry_count"] == 1

    [item_a] =
      Comma.Repo.all(
        from(i in Comma.Data.MemberSourceItem,
          where: i.profile_id == ^profile.id and i.source_id == ^account and not i.baseline
        )
      )

    assert item_a.provider_ids["messageId"] == "m_normal"
    orig_fingerprint = item_a.fingerprint
    handled_attention = %{"outcome" => "routed", "pool" => "ordinary"}

    item_a
    |> Ecto.Changeset.change(attention: handled_attention)
    |> Comma.Repo.update!()

    SystemsRuntime.put_env(:comma_web, :signal_retry_fixture, %{
      mode: :mixed_otp_recovered,
      group: group,
      mail_a_ts_ms: mail_a_ts_ms,
      mail_b_ts_ms: mail_b_ts_ms
    })

    Comma.Repo.delete!(mixed_retry)

    assert :ok =
             CommaWeb.MemberSourceIngest.perform(%Oban.Job{
               args: signal_args,
               meta: mixed_retry.meta
             })

    assert pending_signal_jobs(profile.id, account) == []

    items_after_r2 =
      Comma.Repo.all(
        from(i in Comma.Data.MemberSourceItem,
          where: i.profile_id == ^profile.id and i.source_id == ^account and not i.baseline,
          order_by: [asc: i.id]
        )
      )

    by_mid = Map.new(items_after_r2, &{&1.provider_ids["messageId"], &1})
    assert Map.keys(by_mid) |> Enum.sort() == ["m_normal", "m_otp"]
    assert by_mid["m_normal"].fingerprint == orig_fingerprint
    assert by_mid["m_normal"].attention == handled_attention
    assert by_mid["m_otp"].attention == nil

    # 5. Default timeout and saturation classify as transient, while unknown crashes do not.
    assert RecommendationSourceCollector.transient_failure?(:dependency_saturated)
    assert RecommendationSourceCollector.transient_failure?({:collector_exit, :timeout})

    assert RecommendationSourceCollector.transient_failure?(
             {:collector_exit, {:dependency_timeout, :tool}}
           )

    refute RecommendationSourceCollector.transient_failure?({:collector_exit, :boom})
    refute RecommendationSourceCollector.transient_failure?(:member_source_context_unavailable)

    SystemsRuntime.put_env(:comma_web, :signal_retry_fixture, %{mode: :boom, group: group})
    assert :ok = CommaWeb.MemberSourceIngest.perform(%Oban.Job{args: signal_args})
    assert pending_signal_jobs(profile.id, account) == []

    SystemsRuntime.put_env(:comma_web, :signal_retry_fixture, %{mode: :timeout, group: group})

    assert {:ok, %{failures: [timeout_failure]}} =
             RecommendationSourceCollector.collect(workspace, [source],
               member_user_id: user["id"],
               source_timeout_ms: 20,
               collection_timeout_ms: 1_000
             )

    assert timeout_failure["transient"] == true
    assert CommaWeb.MemberSourceIngest.backoff(%Oban.Job{args: %{"group_id" => group}}) == 60
  end

  test "signal ingest coalesces busy executions without snooze, guards backoff against grabbed jobs, and enforces attempt ownership and retryable dedup" do
    {user, workspace, profile, _token} = generation_fixture!()
    source = Enum.find(profile.sources, &(&1["toolkit"] == "gmail"))
    account = source["connectionId"]
    group = workspace["default_group_id"]
    now = SystemsClock.utc_now()
    args = %{"profile_id" => profile.id, "source_id" => account}
    {:ok, calls_agent} = Agent.start_link(fn -> 0 end)

    previous =
      for key <- [:composio_client_mod, :composio_settings_mod],
          do: {key, SystemsRuntime.get_env(:salix_web, key)}

    on_exit(fn ->
      for {key, value} <- previous, do: restore_env(:salix_web, key, value)
      SystemsRuntime.delete_env(:comma_web, :signal_retry_fixture)
    end)

    for {key, _} <- previous, do: SystemsRuntime.put_env(:salix_web, key, SignalRetryComposioStub)

    SystemsRuntime.put_env(:comma_web, :signal_retry_fixture, %{
      mode: :rate_limited,
      group: group,
      calls_agent: calls_agent
    })

    {:ok, _} = Recommendations.reconcile_discovered_sources(profile.id, [source])
    {:ok, _} = Recommendations.set_relevance_mode(user, %{}, workspace["id"], "member")
    {:ok, :ok} = Comma.MemberSourceConsents.record(user, %{}, workspace["id"], "gmail", account)

    # 1. Busy coalescing without snooze duplicates (R3 P1 #1):
    #    A holds active lease; B is executing; B's perform returns :ok (never {:snooze, _})
    #    and creates single scheduled C; before B is marked completed, A finishes with 429
    #    and a webhook calls enqueue_source -> DB still has exactly 1 pending job C (retry=1).
    {:ok, %Oban.Job{} = job_a} =
      CommaWeb.MemberSourceIngest.new(args, scheduled_at: now, unique: false)
      |> then(&Oban.insert(Comma.Oban, &1))

    {1, _} =
      from(j in Oban.Job, where: j.id == ^job_a.id)
      |> Comma.Repo.update_all(
        set: [state: "executing", attempt: 1, attempted_at: now, meta: %{}]
      )

    assert {:ok, token_a, 0} =
             CommaWeb.MemberSourceIngest.claim_signal_execution(
               Comma.Repo.get!(Oban.Job, job_a.id),
               profile.id,
               account
             )

    {:ok, %Oban.Job{} = job_b} =
      CommaWeb.MemberSourceIngest.new(args, scheduled_at: now, unique: false)
      |> then(&Oban.insert(Comma.Oban, &1))

    {1, _} =
      from(j in Oban.Job, where: j.id == ^job_b.id)
      |> Comma.Repo.update_all(
        set: [state: "executing", attempt: 1, attempted_at: now, meta: %{}]
      )

    Agent.update(calls_agent, fn _ -> 0 end)
    assert :ok = CommaWeb.MemberSourceIngest.perform(Comma.Repo.get!(Oban.Job, job_b.id))
    assert Agent.get(calls_agent, & &1) == 0
    assert [job_c] = pending_signal_jobs(profile.id, account)
    assert job_c.state == "scheduled"
    assert Comma.Repo.get!(Oban.Job, job_b.id).meta["signal_lock_until_ms"] == 0

    assert :ok =
             CommaWeb.MemberSourceIngest.finish_signal_execution(
               Comma.Repo.get!(Oban.Job, job_a.id),
               profile.id,
               account,
               token_a,
               0,
               "{:http, 429}"
             )

    assert {:ok, %Oban.Job{conflict?: true, id: conflict_id}} =
             CommaWeb.MemberSourceIngest.enqueue_source(profile.id, account, now)

    assert conflict_id == job_c.id
    assert [merged_c] = pending_signal_jobs(profile.id, account)
    assert merged_c.id == job_c.id
    assert merged_c.meta["signal_retry_count"] == 1
    assert Comma.Repo.get!(Oban.Job, job_a.id).meta["signal_lock_until_ms"] == 0

    Comma.Repo.delete!(merged_c)
    Comma.Repo.delete!(job_b)
    Comma.Repo.delete!(job_a)

    # 2. Oban grabs B as executing before A finishes with 429 (R3 P1 #2 scenario 1):
    #    A finishes with 429 -> cannot see B as pending -> inserts C (T+10s, retry=1).
    #    B then enters perform -> 0 provider calls, returns :ok, C stays unique with T+10s & retry=1.
    now2 = SystemsClock.utc_now()

    {:ok, %Oban.Job{} = a2} =
      CommaWeb.MemberSourceIngest.new(args, scheduled_at: now2, unique: false)
      |> then(&Oban.insert(Comma.Oban, &1))

    {1, _} =
      from(j in Oban.Job, where: j.id == ^a2.id)
      |> Comma.Repo.update_all(
        set: [state: "executing", attempt: 1, attempted_at: now2, meta: %{}]
      )

    assert {:ok, token_a2, 0} =
             CommaWeb.MemberSourceIngest.claim_signal_execution(
               Comma.Repo.get!(Oban.Job, a2.id),
               profile.id,
               account
             )

    {:ok, %Oban.Job{} = b2} =
      CommaWeb.MemberSourceIngest.new(args, scheduled_at: now2, unique: false)
      |> then(&Oban.insert(Comma.Oban, &1))

    {1, _} =
      from(j in Oban.Job, where: j.id == ^b2.id)
      |> Comma.Repo.update_all(
        set: [state: "executing", attempt: 1, attempted_at: now2, meta: %{}]
      )

    assert :ok =
             CommaWeb.MemberSourceIngest.finish_signal_execution(
               Comma.Repo.get!(Oban.Job, a2.id),
               profile.id,
               account,
               token_a2,
               0,
               "{:http, 429}"
             )

    assert [c2] = pending_signal_jobs(profile.id, account)
    assert c2.meta["signal_retry_count"] == 1
    assert DateTime.diff(c2.scheduled_at, now2, :second) in 10..11

    Agent.update(calls_agent, fn _ -> 0 end)
    assert :ok = CommaWeb.MemberSourceIngest.perform(Comma.Repo.get!(Oban.Job, b2.id))
    assert Agent.get(calls_agent, & &1) == 0
    assert [c2_after] = pending_signal_jobs(profile.id, account)
    assert c2_after.id == c2.id
    assert c2_after.meta["signal_retry_count"] == 1
    assert c2_after.scheduled_at == c2.scheduled_at

    Comma.Repo.delete!(c2_after)
    Comma.Repo.delete!(b2)
    Comma.Repo.delete!(a2)

    # 3. Ownership loss (attempt changed) refuses to schedule retries; retryable jobs coalesce.
    now3 = SystemsClock.utc_now()

    {:ok, %Oban.Job{} = a3} =
      CommaWeb.MemberSourceIngest.new(args, scheduled_at: now3, unique: false)
      |> then(&Oban.insert(Comma.Oban, &1))

    {1, _} =
      from(j in Oban.Job, where: j.id == ^a3.id)
      |> Comma.Repo.update_all(
        set: [state: "executing", attempt: 1, attempted_at: now3, meta: %{}]
      )

    claimed_a3 = Comma.Repo.get!(Oban.Job, a3.id)

    assert {:ok, token_a3, 0} =
             CommaWeb.MemberSourceIngest.claim_signal_execution(claimed_a3, profile.id, account)

    # Attempt increments in DB -> old worker lost ownership -> finish_signal_execution writes no retry.
    {1, _} =
      from(j in Oban.Job, where: j.id == ^a3.id)
      |> Comma.Repo.update_all(set: [attempt: 2])

    assert :ok =
             CommaWeb.MemberSourceIngest.finish_signal_execution(
               claimed_a3,
               profile.id,
               account,
               token_a3,
               0,
               "{:http, 429}"
             )

    assert pending_signal_jobs(profile.id, account) == []

    # Existing retryable job is deduplicated by enqueue_source and coalesced by 429 retry.
    {:ok, %Oban.Job{} = retryable_job} =
      CommaWeb.MemberSourceIngest.new(args, scheduled_at: now3, unique: false)
      |> then(&Oban.insert(Comma.Oban, &1))

    {1, _} =
      from(j in Oban.Job, where: j.id == ^retryable_job.id)
      |> Comma.Repo.update_all(set: [state: "retryable", meta: %{"signal_retry_count" => 1}])

    assert {:ok, %Oban.Job{conflict?: true, id: dup_retryable_id}} =
             CommaWeb.MemberSourceIngest.enqueue_source(profile.id, account, now3)

    assert dup_retryable_id == retryable_job.id

    {1, _} =
      from(j in Oban.Job, where: j.id == ^a3.id)
      |> Comma.Repo.update_all(
        set: [state: "executing", attempt: 2, attempted_at: now3, meta: %{}]
      )

    assert :ok =
             CommaWeb.MemberSourceIngest.finish_signal_execution(
               %Oban.Job{args: args, state: "available"},
               profile.id,
               account,
               nil,
               1,
               "{:http, 429}"
             )

    assert [coalesced_retryable] = pending_signal_jobs(profile.id, account)
    assert coalesced_retryable.id == retryable_job.id
    assert coalesced_retryable.state == "scheduled"
    assert coalesced_retryable.meta["signal_retry_count"] == 2

    # Exhausted retry (effective_retry_count == 3) preserves a newly arrived follow-up webhook.
    {1, _} =
      from(j in Oban.Job, where: j.id == ^retryable_job.id)
      |> Comma.Repo.update_all(set: [meta: %{"signal_retry_count" => 0}])

    assert :ok =
             CommaWeb.MemberSourceIngest.finish_signal_execution(
               %Oban.Job{args: args, state: "available"},
               profile.id,
               account,
               nil,
               3,
               "{:http, 429}"
             )

    assert [preserved] = pending_signal_jobs(profile.id, account)
    assert preserved.id == retryable_job.id
    assert preserved.meta["signal_retry_count"] == 0

    Comma.Repo.delete!(preserved)
    Comma.Repo.delete!(a3)

    # 4. Stager snapshot race (Oban Basic.stage_jobs stages a coalesced future-scheduled job B
    #    into available -> executing while no other pending rows exist): B's own future
    #    scheduled_at is respected -> 0 provider calls, returns :ok, and re-schedules 1 job.
    now4 = SystemsClock.utc_now()
    future_at = DateTime.add(now4, 10, :second)

    {:ok, %Oban.Job{} = staged_future} =
      CommaWeb.MemberSourceIngest.new(args, scheduled_at: future_at, unique: false)
      |> then(&Oban.insert(Comma.Oban, &1))

    {1, _} =
      from(j in Oban.Job, where: j.id == ^staged_future.id)
      |> Comma.Repo.update_all(
        set: [
          state: "executing",
          attempt: 1,
          attempted_at: now4,
          scheduled_at: future_at,
          meta: %{"signal_retry_count" => 1}
        ]
      )

    Agent.update(calls_agent, fn _ -> 0 end)
    assert :ok = CommaWeb.MemberSourceIngest.perform(Comma.Repo.get!(Oban.Job, staged_future.id))
    assert Agent.get(calls_agent, & &1) == 0

    assert [rescheduled] = pending_signal_jobs(profile.id, account)
    assert rescheduled.id != staged_future.id
    assert rescheduled.state == "scheduled"
    assert DateTime.compare(rescheduled.scheduled_at, future_at) == :eq
    assert rescheduled.meta["signal_retry_count"] == 1
  end

  test "two independent Postgres connections serialize concurrent executing signal jobs with peak concurrency 1 and FOR UPDATE blocks SKIP LOCKED" do
    alias Ecto.Adapters.SQL.Sandbox

    {profile_id, workspace_id, user_id, account, group, args, exec_a_id, exec_b_id, now} =
      Sandbox.unboxed_run(Comma.Repo, fn ->
        {user, workspace, profile, _token} = generation_fixture!()
        source = Enum.find(profile.sources, &(&1["toolkit"] == "gmail"))
        account = source["connectionId"]
        group = workspace["default_group_id"]
        now = SystemsClock.utc_now()
        args = %{"profile_id" => profile.id, "source_id" => account}

        {:ok, _} = Recommendations.reconcile_discovered_sources(profile.id, [source])
        {:ok, _} = Recommendations.set_relevance_mode(user, %{}, workspace["id"], "member")

        {:ok, :ok} =
          Comma.MemberSourceConsents.record(user, %{}, workspace["id"], "gmail", account)

        {:ok, %Oban.Job{} = exec_a} =
          CommaWeb.MemberSourceIngest.new(args, scheduled_at: now, unique: false)
          |> then(&Oban.insert(Comma.Oban, &1))

        {1, _} =
          from(j in Oban.Job, where: j.id == ^exec_a.id)
          |> Comma.Repo.update_all(
            set: [state: "executing", attempt: 1, attempted_at: now, meta: %{}]
          )

        {:ok, %Oban.Job{} = exec_b} =
          CommaWeb.MemberSourceIngest.new(args, scheduled_at: now, unique: false)
          |> then(&Oban.insert(Comma.Oban, &1))

        {1, _} =
          from(j in Oban.Job, where: j.id == ^exec_b.id)
          |> Comma.Repo.update_all(
            set: [state: "executing", attempt: 1, attempted_at: now, meta: %{}]
          )

        {profile.id, workspace["id"], user["id"], account, group, args, exec_a.id, exec_b.id, now}
      end)

    lock_key = "member_source_ingest_signal:" <> profile_id <> ":" <> account
    test_pid = self()

    {:ok, stats_agent} = Agent.start_link(fn -> %{active: 0, peak: 0, calls: 0} end)
    {:ok, done_agent} = Agent.start_link(fn -> [] end)

    previous =
      for key <- [:composio_client_mod, :composio_settings_mod],
          do: {key, SystemsRuntime.get_env(:salix_web, key)}

    on_exit(fn ->
      for {key, value} <- previous, do: restore_env(:salix_web, key, value)
      SystemsRuntime.delete_env(:comma_web, :signal_retry_fixture)

      Sandbox.unboxed_run(Comma.Repo, fn ->
        from(j in Oban.Job,
          where:
            fragment("?->>'profile_id' = ?", j.args, ^profile_id) or
              fragment("?->>'workspace_id' = ?", j.args, ^workspace_id) or
              fragment("?->>'user_id' = ?", j.args, ^user_id)
        )
        |> Comma.Repo.delete_all()

        from(i in Comma.Data.MemberSourceItem, where: i.profile_id == ^profile_id)
        |> Comma.Repo.delete_all()

        from(s in Comma.Data.MemberSourceState, where: s.profile_id == ^profile_id)
        |> Comma.Repo.delete_all()

        from(c in Comma.Data.MemberSourceConsent, where: c.workspace_id == ^workspace_id)
        |> Comma.Repo.delete_all()

        from(p in Comma.Data.RecommendationProfile, where: p.id == ^profile_id)
        |> Comma.Repo.delete_all()

        from(m in Comma.Data.WorkspaceMembership, where: m.workspace_id == ^workspace_id)
        |> Comma.Repo.delete_all()

        from(w in Comma.Data.Workspace, where: w.id == ^workspace_id)
        |> Comma.Repo.delete_all()

        from(u in Comma.Data.User, where: u.id == ^user_id)
        |> Comma.Repo.delete_all()
      end)
    end)

    for {key, _} <- previous, do: SystemsRuntime.put_env(:salix_web, key, SignalRetryComposioStub)

    SystemsRuntime.put_env(:comma_web, :signal_retry_fixture, %{
      mode: :reauth,
      group: group,
      calls_agent: stats_agent,
      winner_barrier_pid: test_pid
    })

    {job_a, job_b} =
      Sandbox.unboxed_run(Comma.Repo, fn ->
        {Comma.Repo.get!(Oban.Job, exec_a_id), Comma.Repo.get!(Oban.Job, exec_b_id)}
      end)

    # 1. Hold advisory lock until both independent Postgres connections queue on it, then release.
    {:ok, tasks} =
      Sandbox.unboxed_run(Comma.Repo, fn ->
        Comma.Repo.transaction(fn ->
          Ecto.Adapters.SQL.query!(
            Comma.Repo,
            "SELECT pg_advisory_xact_lock(hashtextextended($1, 0))",
            [lock_key]
          )

          tasks =
            for job <- [job_a, job_b] do
              SystemsRuntime.Task.async(fn ->
                Sandbox.unboxed_run(Comma.Repo, fn ->
                  res = CommaWeb.MemberSourceIngest.perform(job)
                  Agent.update(done_agent, &[%{id: job.id, res: res} | &1])
                  res
                end)
              end)
            end

          settle_until(fn ->
            Ecto.Adapters.SQL.query!(
              Comma.Repo,
              """
              SELECT count(*) FROM pg_locks
              WHERE locktype = 'advisory' AND NOT granted AND objsubid = 1
                AND (classid::bigint << 32 | objid::bigint) = hashtextextended($1, 0)
              """,
              [lock_key]
            ).rows == [[2]]
          end)

          tasks
        end)
      end)

    # Winner enters Composio stub and blocks until loser finishes and returns :ok.
    winner_pid =
      SystemsRuntime.Proc.receive do
        {:winner_entered, pid} -> pid
      end

    settle_until(fn -> length(Agent.get(done_agent, & &1)) == 1 end)
    send(winner_pid, :release_winner)

    assert Enum.map(tasks, &settled_await/1) == [:ok, :ok]
    assert %{active: 0, peak: 1, calls: 1} = Agent.get(stats_agent, & &1)

    Sandbox.unboxed_run(Comma.Repo, fn ->
      assert [deferred_job] = pending_signal_jobs(profile_id, account)
      assert deferred_job.state == "scheduled"
      Comma.Repo.delete!(deferred_job)
    end)

    # 2. FOR UPDATE inside coalesce_pending_signal_job makes a peer FOR UPDATE SKIP LOCKED skip the row.
    avail_job =
      Sandbox.unboxed_run(Comma.Repo, fn ->
        {:ok, %Oban.Job{} = j} =
          CommaWeb.MemberSourceIngest.new(args, scheduled_at: now, unique: false)
          |> then(&Oban.insert(Comma.Oban, &1))

        j
      end)

    lock_holder =
      SystemsRuntime.Task.async(fn ->
        Sandbox.unboxed_run(Comma.Repo, fn ->
          Comma.Repo.transaction(fn ->
            assert {:ok, id} =
                     CommaWeb.MemberSourceIngest.coalesce_pending_signal_job(
                       args,
                       DateTime.add(now, 10, :second),
                       1,
                       nil
                     )

            assert id == avail_job.id
            send(test_pid, {:for_update_held, self()})

            SystemsRuntime.Proc.receive do
              :commit_for_update -> :ok
            end
          end)
        end)
      end)

    holder_pid =
      SystemsRuntime.Proc.receive do
        {:for_update_held, pid} -> pid
      end

    # On a separate connection, FOR UPDATE SKIP LOCKED skips the locked row.
    assert %{rows: []} =
             Sandbox.unboxed_run(Comma.Repo, fn ->
               Ecto.Adapters.SQL.query!(
                 Comma.Repo,
                 "SELECT id FROM oban_jobs WHERE id = $1 AND state IN ('available', 'scheduled', 'retryable') FOR UPDATE SKIP LOCKED",
                 [avail_job.id]
               )
             end)

    send(holder_pid, :commit_for_update)
    assert {:ok, :ok} = settled_await(lock_holder)

    reloaded =
      Sandbox.unboxed_run(Comma.Repo, fn ->
        Comma.Repo.get!(Oban.Job, avail_job.id)
      end)

    assert reloaded.state == "scheduled"
    assert reloaded.meta["signal_retry_count"] == 1
  end

  test "signal ingest honors Retry-After hints on outer scheduling without leaking retryAfterMs or transient into DB failure" do
    {user, workspace, profile, _token} = generation_fixture!()
    source = Enum.find(profile.sources, &(&1["toolkit"] == "gmail"))
    account = source["connectionId"]
    group = workspace["default_group_id"]

    previous =
      for key <- [:composio_client_mod, :composio_settings_mod],
          do: {key, SystemsRuntime.get_env(:salix_web, key)}

    on_exit(fn ->
      for {key, value} <- previous, do: restore_env(:salix_web, key, value)
      SystemsRuntime.delete_env(:comma_web, :signal_retry_fixture)
    end)

    {:ok, _} = Recommendations.reconcile_discovered_sources(profile.id, [source])
    {:ok, _} = Recommendations.set_relevance_mode(user, %{}, workspace["id"], "member")
    {:ok, :ok} = Comma.MemberSourceConsents.record(user, %{}, workspace["id"], "gmail", account)

    for {key, _} <- previous, do: SystemsRuntime.put_env(:salix_web, key, SignalRetryComposioStub)
    signal_args = %{"profile_id" => profile.id, "source_id" => account}

    # 1. Retry-After: 35s on 1st failure schedules in 36s (not 10s), and DB failure has no retryAfterMs/transient.
    SystemsRuntime.put_env(:comma_web, :signal_retry_fixture, %{
      mode: :rate_limited,
      group: group,
      retry_after_ms: 35_000
    })

    t1 = SystemsClock.utc_now()
    assert :ok = CommaWeb.MemberSourceIngest.perform(%Oban.Job{args: signal_args, meta: %{}})
    assert [job_35] = pending_signal_jobs(profile.id, account)
    assert job_35.meta["signal_retry_count"] == 1
    assert DateTime.diff(job_35.scheduled_at, t1, :second) in 36..37
    Comma.Repo.delete!(job_35)

    [state] = Comma.MemberSourceItems.states(profile.id)
    assert is_map(state.failure)
    refute Map.has_key?(state.failure, "retryAfterMs")
    refute Map.has_key?(state.failure, "transient")

    # 2. Retry-After: 2s on 1st failure schedules in 3s.
    SystemsRuntime.put_env(:comma_web, :signal_retry_fixture, %{
      mode: :rate_limited,
      group: group,
      retry_after_ms: 2_000
    })

    t2 = SystemsClock.utc_now()
    assert :ok = CommaWeb.MemberSourceIngest.perform(%Oban.Job{args: signal_args, meta: %{}})
    after_t2 = SystemsClock.utc_now()
    assert [job_2] = pending_signal_jobs(profile.id, account)
    assert job_2.meta["signal_retry_count"] == 1
    assert DateTime.diff(after_t2, t2, :second) >= 2
    assert DateTime.diff(job_2.scheduled_at, after_t2, :second) in 2..3
    Comma.Repo.delete!(job_2)

    # 3. Retry-After: 2s on 2nd failure still obeys 25s exponential backoff.
    assert :ok =
             CommaWeb.MemberSourceIngest.perform(%Oban.Job{
               args: signal_args,
               meta: %{"signal_retry_count" => 1}
             })

    after_t3 = SystemsClock.utc_now()
    assert [job_r2] = pending_signal_jobs(profile.id, account)
    assert job_r2.meta["signal_retry_count"] == 2
    assert DateTime.diff(job_r2.scheduled_at, after_t3, :second) in 24..26
    Comma.Repo.delete!(job_r2)
  end

  defmodule GmailHistoryComposioStub do
    def get(_tenant), do: {:ok, %{}}

    def get_connected_account(_settings, id, _opts) do
      fixture = SystemsRuntime.fetch_env!(:comma_web, :gmail_history_fixture)

      {:ok,
       %{
         "id" => id,
         "user_id" => fixture.group,
         "toolkit" => %{"slug" => "gmail"},
         "status" => "ACTIVE"
       }}
    end

    def create_proxy_session(_settings, _group, _id, "gmail", _opts), do: {:ok, "sess-hist"}
    def delete_proxy_session(_settings, _session), do: :ok
    def upsert_trigger(_settings, _group, _id, _slug, _cfg), do: {:ok, %{"trigger_id" => "ti_h"}}

    def proxy_execute(_settings, "sess-hist", %{"endpoint" => endpoint}, _opts) do
      fixture = SystemsRuntime.fetch_env!(:comma_web, :gmail_history_fixture)
      Agent.update(fixture.calls_agent, &(&1 ++ [endpoint]))
      step = Agent.get(fixture.step_agent, & &1)
      now_ms = DateTime.to_unix(SystemsClock.utc_now(), :millisecond)

      msg = fn tid, mid, subj, body ->
        %{
          "id" => tid,
          "messages" => [
            %{
              "id" => mid,
              "threadId" => tid,
              "labelIds" => ["INBOX", "UNREAD"],
              "internalDate" => Integer.to_string(now_ms - 5_000),
              "payload" => %{
                "headers" => [
                  %{"name" => "From", "value" => "Sam <sam@example.com>"},
                  %{"name" => "To", "value" => "alex@example.com"},
                  %{"name" => "Subject", "value" => subj}
                ],
                "mimeType" => "text/plain",
                "body" => %{"data" => Base.url_encode64(body, padding: false)}
              }
            }
          ]
        }
      end

      cond do
        String.ends_with?(endpoint, "/profile") ->
          hid =
            case step do
              :full -> "100"
              :inc_new -> "110"
              :inc_empty -> "120"
              :inc_429 -> "130"
              :inc_429_recover -> "130"
            end

          {:ok,
           %{
             "status" => 200,
             "data" => %{"emailAddress" => "alex@example.com", "historyId" => hid}
           }}

        String.contains?(endpoint, "/history?") ->
          case step do
            :inc_new ->
              {:ok,
               %{
                 "status" => 200,
                 "data" => %{
                   "historyId" => "110",
                   "history" => [
                     %{
                       "messagesAdded" => [
                         %{"message" => %{"id" => "m_new", "threadId" => "t_new"}}
                       ]
                     }
                   ]
                 }
               }}

            :inc_empty ->
              {:ok, %{"status" => 200, "data" => %{"historyId" => "120"}}}

            step when step in [:inc_429, :inc_429_recover] ->
              {:ok,
               %{
                 "status" => 200,
                 "data" => %{
                   "historyId" => "130",
                   "history" => [
                     %{
                       "messagesAdded" => [
                         %{"message" => %{"id" => "m_retry", "threadId" => "t_retry"}}
                       ]
                     }
                   ]
                 }
               }}
          end

        String.contains?(endpoint, "/threads?") ->
          q = URI.decode_query(URI.parse(endpoint).query || "")["q"] || ""

          threads =
            if q =~ "in:inbox" and not String.contains?(q, " category:promotions "),
              do: [%{"id" => "t_a"}, %{"id" => "t_b"}],
              else: []

          {:ok, %{"status" => 200, "data" => %{"threads" => threads}}}

        String.contains?(endpoint, "/threads/t_a") ->
          {:ok, %{"status" => 200, "data" => msg.("t_a", "m_a", "Mail A", "Body A")}}

        String.contains?(endpoint, "/threads/t_b") ->
          {:ok, %{"status" => 200, "data" => msg.("t_b", "m_b", "Mail B", "Body B")}}

        String.contains?(endpoint, "/threads/t_new") ->
          {:ok, %{"status" => 200, "data" => msg.("t_new", "m_new", "Mail New", "Body New")}}

        String.contains?(endpoint, "/threads/t_retry") and step == :inc_429 ->
          {:ok, %{"status" => 429, "headers" => %{"Retry-After" => "4"}}}

        String.contains?(endpoint, "/threads/t_retry") and step == :inc_429_recover ->
          {:ok,
           %{"status" => 200, "data" => msg.("t_retry", "m_retry", "Mail Retry", "Code 123456")}}

        true ->
          {:ok, %{"status" => 200, "data" => %{}}}
      end
    end
  end

  test "Gmail historyId incremental ingest end-to-end preserves untouched items, bounds API calls, and freezes cursor on 429 until retry recovers" do
    {user, workspace, profile, _token} = generation_fixture!()
    source = Enum.find(profile.sources, &(&1["toolkit"] == "gmail"))
    account = source["connectionId"]
    group = workspace["default_group_id"]

    {:ok, calls_agent} = Agent.start_link(fn -> [] end)
    {:ok, step_agent} = Agent.start_link(fn -> :full end)

    previous =
      for key <- [:composio_client_mod, :composio_settings_mod],
          do: {key, SystemsRuntime.get_env(:salix_web, key)}

    on_exit(fn ->
      for {key, value} <- previous, do: restore_env(:salix_web, key, value)
      SystemsRuntime.delete_env(:comma_web, :gmail_history_fixture)
    end)

    {:ok, _} = Recommendations.reconcile_discovered_sources(profile.id, [source])
    {:ok, _} = Recommendations.set_relevance_mode(user, %{}, workspace["id"], "member")
    {:ok, :ok} = Comma.MemberSourceConsents.record(user, %{}, workspace["id"], "gmail", account)

    for {key, _} <- previous,
        do: SystemsRuntime.put_env(:salix_web, key, GmailHistoryComposioStub)

    SystemsRuntime.put_env(:comma_web, :gmail_history_fixture, %{
      group: group,
      calls_agent: calls_agent,
      step_agent: step_agent
    })

    # 1. Baseline full ingest stores syncCursor and 2 items.
    assert {:ok, %{new: 0, changed: 0}} =
             CommaWeb.MemberSourceIngest.ingest(workspace, user["id"], source_ids: [account])

    [state1] = Comma.MemberSourceItems.states(profile.id)
    assert length(state1.current_keys) == 2
    assert state1.bound["syncCursor"]["gmailHistoryId"] == "100"

    # Also verify collection/3 does not leak syncCursor into fact["bound"].
    assert {:ok, %{facts: [fact]}} =
             CommaWeb.MemberSourceIngest.collection(workspace, profile, max_age_s: 3_600)

    refute Map.has_key?(fact["bound"], "syncCursor")

    # 2. Incremental new mail: <= 3 Gmail API calls, new item enters pool, existing 2 remain intact.
    Agent.update(calls_agent, fn _ -> [] end)
    Agent.update(step_agent, fn _ -> :inc_new end)

    assert {:ok, %{new: 1, changed: 0}} =
             CommaWeb.MemberSourceIngest.ingest(workspace, user["id"], source_ids: [account])

    assert length(Agent.get(calls_agent, & &1)) <= 3
    [state2] = Comma.MemberSourceItems.states(profile.id)
    assert length(state2.current_keys) == 3
    assert state2.bound["syncCursor"]["gmailHistoryId"] == "110"

    # 3. Incremental empty history: exactly 2 Gmail API calls, keys preserved, historyId advances.
    Agent.update(calls_agent, fn _ -> [] end)
    Agent.update(step_agent, fn _ -> :inc_empty end)

    assert {:ok, %{new: 0, changed: 0}} =
             CommaWeb.MemberSourceIngest.ingest(workspace, user["id"], source_ids: [account])

    assert length(Agent.get(calls_agent, & &1)) == 2
    [state3] = Comma.MemberSourceItems.states(profile.id)
    assert state3.current_keys == state2.current_keys
    assert state3.bound["syncCursor"]["gmailHistoryId"] == "120"

    # 4. Incremental affected thread 429: historyId does NOT advance, signal retry scheduled with Retry-After,
    #    and retry recovery ingests the item and advances historyId to "130".
    Agent.update(calls_agent, fn _ -> [] end)
    Agent.update(step_agent, fn _ -> :inc_429 end)
    signal_args = %{"profile_id" => profile.id, "source_id" => account}
    t_429 = SystemsClock.utc_now()

    assert :ok = CommaWeb.MemberSourceIngest.perform(%Oban.Job{args: signal_args, meta: %{}})
    after_429 = SystemsClock.utc_now()

    [state4] = Comma.MemberSourceItems.states(profile.id)
    assert state4.bound["syncCursor"]["gmailHistoryId"] == "120"
    assert state4.current_keys == state3.current_keys

    assert [retry_job] = pending_signal_jobs(profile.id, account)
    assert retry_job.meta["signal_retry_count"] == 1
    assert DateTime.diff(after_429, t_429, :second) >= 4
    assert DateTime.diff(retry_job.scheduled_at, after_429, :second) in 4..5
    Comma.Repo.delete!(retry_job)

    Agent.update(step_agent, fn _ -> :inc_429_recover end)

    assert :ok =
             CommaWeb.MemberSourceIngest.perform(%Oban.Job{
               args: signal_args,
               meta: %{"signal_retry_count" => 1}
             })

    assert pending_signal_jobs(profile.id, account) == []
    [state5] = Comma.MemberSourceItems.states(profile.id)
    assert state5.bound["syncCursor"]["gmailHistoryId"] == "130"
    assert length(state5.current_keys) == 4
  end

  defmodule OutlookDeltaComposioStub do
    @delta_1 "https://graph.microsoft.com/v1.0/me/mailFolders/inbox/messages/delta?$deltatoken=od1"
    @delta_2 "https://graph.microsoft.com/v1.0/me/mailFolders/inbox/messages/delta?$deltatoken=od2"

    def delta_1, do: @delta_1
    def delta_2, do: @delta_2

    def get(_tenant), do: {:ok, %{}}

    def get_connected_account(_settings, id, _opts) do
      fixture = SystemsRuntime.fetch_env!(:comma_web, :outlook_delta_fixture)

      {:ok,
       %{
         "id" => id,
         "user_id" => fixture.group,
         "toolkit" => %{"slug" => "outlook"},
         "status" => "ACTIVE"
       }}
    end

    def create_proxy_session(_settings, _group, _id, "outlook", _opts), do: {:ok, "sess-od"}
    def delete_proxy_session(_settings, _session), do: :ok
    def upsert_trigger(_settings, _group, _id, _slug, _cfg), do: {:ok, %{"trigger_id" => "ti_od"}}

    def proxy_execute(_settings, "sess-od", %{"endpoint" => endpoint}, _opts) do
      fixture = SystemsRuntime.fetch_env!(:comma_web, :outlook_delta_fixture)
      Agent.update(fixture.calls_agent, &(&1 ++ [endpoint]))
      step = Agent.get(fixture.step_agent, & &1)
      now = SystemsClock.utc_now()
      ts = DateTime.to_iso8601(DateTime.add(now, -60, :second))

      mail = fn id, conv, subj ->
        %{
          "id" => id,
          "conversationId" => conv,
          "webLink" => "https://outlook.office.com/mail/id/" <> id,
          "subject" => subj,
          "from" => %{"emailAddress" => %{"address" => "person@example.com"}},
          "receivedDateTime" => ts,
          "bodyPreview" => subj
        }
      end

      cond do
        URI.parse(endpoint).path == "/v1.0/me" ->
          {:ok, %{"status" => 200, "data" => %{"id" => "graph-u1", "mail" => "me@example.com"}}}

        endpoint == @delta_1 and step == :signal_inc ->
          {:ok,
           %{
             "status" => 200,
             "data" => %{
               "value" => [
                 mail.("m3", "c3", "Urgent new arrival"),
                 %{"id" => "m1", "@removed" => %{"reason" => "deleted"}}
               ],
               "@odata.deltaLink" => @delta_2
             }
           }}

        URI.parse(endpoint).path == "/v1.0/me/mailFolders/inbox/messages/delta" and step == :full ->
          {:ok,
           %{
             "status" => 200,
             "data" => %{
               "value" => [mail.("m1", "c1", "First mail"), mail.("m2", "c2", "Second mail")],
               "@odata.deltaLink" => @delta_1
             }
           }}

        URI.parse(endpoint).path == "/v1.0/me/calendarView" ->
          {:ok,
           %{
             "status" => 200,
             "data" => %{
               "value" => [
                 %{
                   "id" => "ev1",
                   "subject" => "Team Sync",
                   "start" => %{
                     "dateTime" => DateTime.to_iso8601(DateTime.add(now, 3_600, :second)),
                     "timeZone" => "UTC"
                   },
                   "end" => %{
                     "dateTime" => DateTime.to_iso8601(DateTime.add(now, 5_400, :second)),
                     "timeZone" => "UTC"
                   },
                   "webLink" => "https://outlook.office.com/calendar/item/ev1",
                   "organizer" => %{"emailAddress" => %{"address" => "me@example.com"}}
                 }
               ]
             }
           }}

        true ->
          {:ok, %{"status" => 200, "data" => %{"value" => []}}}
      end
    end
  end

  test "Outlook OUTLOOK_MESSAGE_TRIGGER signal runs 2-call deltaLink incremental ingest, preserves calendar items, and withdraws removed mail" do
    {user, workspace, profile, _token} = generation_fixture!()
    account = "ca-outlook-delta-e2e"
    group = workspace["default_group_id"]

    source = %{
      "appId" => "outlook",
      "appName" => "Outlook",
      "label" => "Outlook",
      "toolkit" => "outlook",
      "kind" => "composio",
      "enabled" => true,
      "connectionId" => account
    }

    {:ok, calls_agent} = Agent.start_link(fn -> [] end)
    {:ok, step_agent} = Agent.start_link(fn -> :full end)

    previous =
      for key <- [:composio_client_mod, :composio_settings_mod],
          do: {key, SystemsRuntime.get_env(:salix_web, key)}

    on_exit(fn ->
      for {key, value} <- previous, do: restore_env(:salix_web, key, value)
      SystemsRuntime.delete_env(:comma_web, :outlook_delta_fixture)
    end)

    {:ok, _} = Recommendations.reconcile_discovered_sources(profile.id, [source])
    {:ok, _} = Recommendations.set_relevance_mode(user, %{}, workspace["id"], "member")
    {:ok, :ok} = Comma.MemberSourceConsents.record(user, %{}, workspace["id"], "outlook", account)

    for {key, _} <- previous,
        do: SystemsRuntime.put_env(:salix_web, key, OutlookDeltaComposioStub)

    SystemsRuntime.put_env(:comma_web, :outlook_delta_fixture, %{
      group: group,
      calls_agent: calls_agent,
      step_agent: step_agent
    })

    # 1. Full ingest seeds mail (m1, m2) + calendar event (ev1) + outlookDeltaLink.
    assert {:ok, %{new: 0, changed: 0}} =
             CommaWeb.MemberSourceIngest.ingest(workspace, user["id"], source_ids: [account])

    [state1] = Comma.MemberSourceItems.states(profile.id)
    assert length(state1.current_keys) == 3
    assert state1.bound["syncCursor"]["outlookDeltaLink"] == OutlookDeltaComposioStub.delta_1()
    full_sync_at = state1.bound["syncCursor"]["fullSyncAt"]

    # 2. Trigger OUTLOOK_MESSAGE_TRIGGER signal ingest: only 2 Graph calls, no calendarView,
    #    m3 added, ev1 preserved, m1 withdrawn, outlookDeltaLink advances.
    Agent.update(calls_agent, fn _ -> [] end)
    Agent.update(step_agent, fn _ -> :signal_inc end)

    signal_args = %{"profile_id" => profile.id, "source_id" => account}
    assert :ok = CommaWeb.MemberSourceIngest.perform(%Oban.Job{args: signal_args, meta: %{}})

    signal_calls = Agent.get(calls_agent, & &1)
    assert length(signal_calls) == 2
    refute Enum.any?(signal_calls, &String.contains?(&1, "calendarView"))
    refute Enum.any?(signal_calls, &String.contains?(&1, "junkemail"))
    refute Enum.any?(signal_calls, &String.contains?(&1, "SentItems"))

    [state2] = Comma.MemberSourceItems.states(profile.id)
    assert state2.bound["syncCursor"]["outlookDeltaLink"] == OutlookDeltaComposioStub.delta_2()
    assert state2.bound["syncCursor"]["fullSyncAt"] == full_sync_at

    [%{items: current_items}] = Comma.MemberSourceItems.current(profile.id)
    current_urls = Enum.map(current_items, & &1.url) |> Enum.sort()

    assert current_urls == [
             "https://outlook.office.com/calendar/item/ev1",
             "https://outlook.office.com/mail/id/m2",
             "https://outlook.office.com/mail/id/m3"
           ]
  end
end
